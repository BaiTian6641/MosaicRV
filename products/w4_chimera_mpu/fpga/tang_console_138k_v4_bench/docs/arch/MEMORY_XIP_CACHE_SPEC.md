# Split I-Side / D-Side Memory Hierarchy, Hardware XIP & Zero-Inversion L2 Specification (v4.6)

**Document ID:** `MOSAIC-W1-MEM-003`
**Applies To:** Tang Console 138K v4.6 Modular Framework (`GW5AST-LV138PG484AC1/I0` @ `10.000 MHz`) & `W1.5-Chimera-MCU` (`MR-MCU-1`) ASIC Memory Architecture
**Companion Specs:** [W1_MCU_FRAMEWORK_SPEC.md](./W1_MCU_FRAMEWORK_SPEC.md) · [CHIMERA_SHARED_BACKEND_MICROCODE_SPEC.md](./CHIMERA_SHARED_BACKEND_MICROCODE_SPEC.md)
**Key Diagram:** [04_memory_xip_l0_l2_ddr3_datapath.svg](./diagrams/04_memory_xip_l0_l2_ddr3_datapath.svg)

---

## 1. Architectural Rationale: Clean Split I-Side vs D-Side Design

Prior FPGA prototypes baked the entire `225–256 KiB` firmware payload directly into on-chip BRAM (`128` DPB BSRAMs = `37.6%` of all BSRAMs on `GW5AST-LV138`), causing severe routing congestion and requiring a full bitstream rebuild on every firmware edit.

The **v4.6 / W1.5-MCU Split Memory Architecture** delivers both clean GW5A routability and production MCU memory fidelity at a single consistent **`clk_sys_pll = 10.000 MHz` (`ODIV0=125`, `100.0 ns` period)**:

1. **Dedicated Instruction-Side (`I-Side`, `44` BSRAMs = `8 + 17 + 19`) + Hardware XIP Cache & Prefetcher:** Shrinks on-chip Stage-0 BootROM (`tang_bram_bootrom`) from `256 KiB` (`128` BSRAMs) → **`16 KiB` (`8` DPB BSRAMs)**, adds an **`8 MiB` Hardware SPI Flash XIP Controller** (`0x2000_0000..0x207F_FFFF`, `5.00 MHz` SCK), inserts a **`32 KiB` 2-Way Hardware XIP Cache + Autonomous Next-Line Stream Prefetcher** (`tang_xip_cache_prefetch.sv`, `19` BSRAMs, serving **both** I-Cache refills and D-Side `.rodata`/strings at **`98.8%` live hit rate** and **`79.4%` prefetcher hit rate**), and a **`32 KiB` Direct-Mapped L1 I-Cache** (`mcu_icache_32k`, `17` BSRAMs, **`99.7%` live hit rate**, `80 MB/s`).
2. **Split-Channel `3M × 4S` AXI4 Smart Hub, Core-Internal Hybrid `2+2 KiB` L0/DTCM & Zero-Inversion `64 KiB` L2 (`82` D-Side BSRAMs = `32 + 34 + 16`):**
   - `tang_axi4_smart_hub.sv` provides non-blocking decoupled `AR/R` and `AW/W/B` switch planes (`35,865,427` live silicon txns, `0` errors) across 3 masters (`M0` I$, `M1` Core LSU/STB, **`M2` ST7735S LCD DMA connecting directly to `u_l2_cache` via `u_axi_hub` without ever touching Core-Internal L0!**) and 4 slaves (`SLV0` L2/DDR3, `SLV1` XIP$, `SLV2` BRAM, `SLV3` MMIO/WB Sub-Bridge).
   - Unmodified canonical `mosaic_tile_l0` (`ENABLE_DTCM_MODE=1`, `SETS=16, WAYS=4, DTCM_WAYS=2, NUM_BANKS=2`, `64 B` line, **`32` BSRAMs**) is embedded **STRICTLY INSIDE Layer 1 `u_cpu → u_lsu_1p5`** (`2 KiB` 2-way L0 [`1.25 cyc/op` hit] + runtime `L0_CTRL[2]` `2 KiB` 0-miss deterministic Hard-RT DTCM @ `0x4003_F000..0x4003_F7FF`, verified `256/256` hits & `0` misses under 256-miss Way-0 thrash!).
   - **`64 KiB` Zero-Inversion Write-Back L2 (`tang_l2_cache_64k.sv`, `2048 lines × 32 B`, `34` BSRAMs)** introduces **direct `ST_TAG_CHK` miss launch**, a **1-entry non-blocking Victim Writeback Buffer (WBB, ~282 FFs)** that launches demand reads BEFORE background victim eviction, **single-beat read/write bypass** (skipping `ST_RSP_R`, `-1c`), and a **1-entry confidence-filtered stride prefetcher**—proving **`0.00 cyc/op` inversion (`T0 == T1 == T2 == T3 = 14.22 cyc/op`)** on random `ptr_chase > 64 KiB` AND **`1.265×` speedup over `T1`** on sequential `stream_128k` (`12.14` vs `15.36 cyc/op`) on live physical silicon!
3. **Production MCU Boot Fidelity:** Immutable Stage-0 BootROM (`1,808 B` @ `0x8000_0000..0x8000_0FFF`) verifies an integrity-checked `MRV4` image (**`270,048 B`**, payload `269,984 B`, CRC-32C **`0x7C394FCF`**) in external `W25Q64` Flash (`0x60_0000` → XIP `0x2060_0000`), initializes `.data` (**`568 B`** → `0x8000_1000`) & `.bss` (**`7,536 B`** → `0x8000_1240`) in fast on-chip BRAM RAM, records the `STG0` handoff struct at `0x8000_3F00`, provides an unbrickable UART rescue fallback on corruption, and jumps directly to XIP Flash (`0x2060_0040`).

---

## 2. Instruction-Side (`I-Side`) Hierarchy & Autonomous Stage-0 XIP Boot Flow

### 2.1 `16 KiB` Stage-0 BootROM & Fast On-Chip RAM (`tang_bram_bootrom.sv`, `0x8000_0000..0x8000_3FFF`)

- **Geometry:** `DEPTH_WORDS = 2048` (`2048 × 64b = 16,384 B`), mapped to **`8×` GW5A True Dual-Port `DPB` BSRAMs** (`10` LUT4, `1` Reg in GowinSynthesis — freeing `120` BSRAMs vs 256 KiB!).
- **Clean On-Chip Partition (`0x8000_0000 .. 0x8000_3FFF`):**
  - `0x8000_0000 .. 0x8000_0FFF` (`4 KiB`): Stage-0 BootROM (`1,808 B` actual, `RESET_PC = 0x8000_0000`, initialized via `$readmemh` / Gowin `INIT_RAM`).
  - `0x8000_1000 .. 0x8000_3EFF` (`11.75 KiB`): Zero-wait on-chip runtime RAM holding firmware `.data` (**`568 B`** @ `0x8000_1000`), `.bss` (**`7,536 B`** @ `0x8000_1240`), and FreeRTOS IRQ/boot stack (`__stack_top = 0x8000_3EF0`).
  - `0x8000_3F00 .. 0x8000_3FFF` (`256 B`): `STG0` boot handoff struct passing verified XIP CRC/status to main firmware.
- **True Dual-Port (`+0` extra BSRAMs vs 1RW):**
  - **Port A (`ifetch_en_i`, `ifetch_adr_i[13:3]` → `ifetch_dat_o[63:0]`):** Dedicated read-only 64-bit instruction fetch port feeding `mcu_if_stage` with **1-cycle synchronous latency** (`80 MB/s` @ `10.000 MHz`, 0-wait steady-state `CORE_NPIPE`).
  - **Port B (`SLV2` via `u_axi_hub`):** 64-bit slave serving `.data`, `.bss`, and IRQ stack at zero wait-state overhead.

### 2.2 `W25Q64` `8 MiB` Hardware XIP Controller (`tang_spi_flash.sv`)

`tang_spi_flash.sv` exposes **two mutually coordinated slave ports** sharing one Mode-0 (`CPOL=0, CPHA=0`) SPI shift engine wired to the onboard Winbond `W25Q64` (`JEDEC = 0xEF4017`, `8 MiB`):

| Port | Physical Address Window | Purpose & Protocol |
| :--- | :--- | :--- |
| **Port A — MMIO** | `0x1004_0000 .. 0x1004_00FF` | Software register access (`+0x00 TXRX`, `+0x08 CTRL`, `+0x10 STATUS`, `DEFAULT_HALF_DIV=2` → `2.50 MHz` SCK @ `10.000 MHz`). Used for JEDEC `0xEF4017` check, sector erase, and page programming. **Any Port A access automatically deasserts `xip_cs_active_q <= 0`** so MMIO and XIP never contend on `CS#`. |
| **Port B — Hardware XIP (via `32 KiB` XIP$ + Prefetcher)** | **`0x2000_0000 .. 0x207F_FFFF`** | **Read-Only 8 MiB XIP window** fronted by `tang_xip_cache_prefetch.sv` (`32 KiB` 2-way, `19` BSRAMs, 1-cyc hit, autonomous next-line `L+1` stream prefetcher keeping `CS#` asserted across consecutive `32 B` lines; `XIP_HALF_DIV=1` → **`SCK = clk_sys_pll / 2 = 5.00 MHz`**). Any write attempt immediately returns `SLVERR` (`mcause = 7`). |

#### Continuous Sequential `CS#` Burst State Machine (`XIP_IDLE / CS_GAP / SEND_H / READ_B`)

1. **Cold / Non-Sequential Read (`aligned_adr != xip_next_adr_q` or `!xip_cs_active_q`):**
   - `XIP_CS_GAP`: Deasserts `CS#` HIGH for **`4` core cycles (`400 ns` at `10.000 MHz`, strictly exceeding W25Q64's `50 ns` `tSHSL` spec)**.
   - `XIP_SEND_H`: Asserts `CS#` LOW and clocks out 4 header bytes: `{8'h03, 1'b0, addr[22:16], addr[15:8], addr[7:0]}` (`~68` core cycles).
   - `XIP_READ_B`: Clocks in 8 little-endian bytes (`byte 0 → [7:0]` .. `byte 7 → [63:56]`, `~136` core cycles), updates `xip_next_adr_q <= aligned_adr + 8`, asserts `xip_ack_q = 1`, and **keeps `xip_cs_active_q == 1` (`CS#` held LOW!)**.
   - Total cold 64-bit beat latency: **`~210` core cycles (`21.0 µs` @ `10.000 MHz`)**.
2. **Continuous Sequential Burst (`xip_cs_active_q && aligned_adr == xip_next_adr_q`):**
   - Immediately transitions `XIP_IDLE → XIP_READ_B` without releasing `CS#` or re-sending the 32-bit `0x03 + addr24` header!
   - Subsequent 64-bit beat latency drops to **`~137` core cycles (`13.7 µs`, `~0.58 MB/s` sustained 1-bit SPI @ `5.00 MHz`)** (`-35%` overhead).
   - A full **4-beat `32 B` XIP$/I$ line refill** executes as 1 cold beat + 3 continuous sequential beats = **`~621` core cycles (`62.1 µs`)**; autonomous next-line prefetching (`L+1`) overlaps background SPI transfer while the core executes from `32 KiB` L1 I$.

### 2.3 `MRV4` XIP Firmware Header & Fail-Safe Stage-0 Boot Sequence

Firmware linked for XIP execution (**`270,048 B` total**, payload `269,984 B`, CRC-32C **`0x7C394FCF`**) is packaged with a 64-byte **`MRV4`** header and flashed at `W25Q64` offset **`0x60_0000`** (XIP physical address **`0x2060_0000`**, cleanly non-overlapping with the **`5,283,840 B`** `.fs` bitstream at `0x00_0000..0x50_9FFF` and the **`1,490 B`** signed `CHM5` Wasm payload at `0x58_0000` / XIP `0x2058_0000`):

| Header Offset | Field (`uint32_t` / `uint64_t`) | Value / Semantics (v4.6 Locked Build) |
| :---: | :--- | :--- |
| `+0x00` | `magic` (`uint32_t`) | **`0x4D525634`** (`"MRV4"` ASCII) |
| `+0x04` | `version_flags` (`uint32_t`) | Header format version & flags |
| `+0x08` | `payload_len` (`uint32_t`) | Byte length of verified payload starting at `+0x40` (**`269,984 B`**; total image **`270,048 B`**) |
| `+0x0C` | `crc32c` (`uint32_t`) | Castagnoli CRC-32C (`0x82F63B78`) over `[0x2060_0040 .. +payload_len)` (**`0x7C394FCF`**) |
| `+0x10` | `entry_pc` (`uint64_t`) | Main firmware XIP entry point (**`0x2060_0040`**) |
| `+0x18` | `data_lma` (`uint64_t`) | `.data` load address inside XIP window (`0x206x_xxxx`) |
| `+0x20` | `data_vma` (`uint64_t`) | `.data` runtime destination address in on-chip BRAM (**`0x8000_1000`**) |
| `+0x28` | `data_len` (`uint64_t`) | Byte length of `.data` (**`568 B`**) copied from XIP → BRAM |
| `+0x30` | `bss_vma` (`uint64_t`) | `.bss` start address in on-chip BRAM (**`0x8000_1240`**) |
| `+0x38` | `bss_len` (`uint64_t`) | Byte length of `.bss` (**`7,536 B`**) zeroed in BRAM |

#### Deterministic Stage-0 Boot Flow (`RESET_PC = 0x8000_0000`)

1. Initialize boot stack (`__stack_top = 0x8000_3EF0`) in Stage-0 BRAM, configure UART (`115200 8N1`), and print `[STAGE0]` banner.
2. Probe `W25Q64` via Port A MMIO (`0x1004_0000`) command `0x9F` → verify `JEDEC == 0xEF4017` (automatically releases XIP `CS#`).
3. Wait for `l2_ddr3_calib_done() == 1` (`L2_CTRL[30]`) so `1 GiB` physical DDR3 is calibrated and ready.
4. Read 64-byte `MRV4` header directly through Hardware XIP (`0x2060_0000`), verify `magic == 0x4D525634` and bounds (`payload_len <= 2 MiB`), then stream-compute Castagnoli CRC-32C over `[0x2060_0040 .. +payload_len)` using continuous-burst XIP reads.
5. **Unbrickable UART Rescue Fallback:** If `magic` or `crc32c` fails, Stage-0 prints `[STAGE0] XIP_CRC_FAIL -> UART RESCUE` and enters a minimal UART loader prompt—the board can **never** brick!
6. On `XIP_CRC_OK == 1`: copy `.data` (`568 B`) from `data_lma` (XIP) → `0x8000_1000`, zero `.bss` (`7,536 B`) at `0x8000_1240`, populate the `STG0` handoff struct at `0x8000_3F00`, execute `FENCE.I` (1-cycle synchronous flush of `32 KiB` L1 I-Cache), and jump to `entry_pc` (**`0x2060_0040`**). Main firmware confirms `XIP_BOOT=1 XIP_BASE=0x20600000 XIP_CRC_OK=1 ICACHE_KB=32` in `status`.

### 2.4 `32 KiB` Direct-Mapped L1 Instruction Cache (`mcu_icache_32k.sv`)

- **Geometry:** `1024 lines × 32 B/line = 32,768 B` (`4096 × 64b` words), direct-mapped (`word_idx = pc[14:3]`, `line_idx = pc[14:5]`, `tag = pc[31:15]` — 17 bits unambiguously distinguishing `0x2000_*` XIP Flash from `0x4000_*` DDR3).
- **GW5AST-138B Hard BSRAM Packing (`17` BSRAMs total):** `4 × (4096 × 16b)` synchronous `SDPB` data banks (`16` BSRAMs) + `1024 × 17b` `SDPX9B` tag bank (`1` BSRAM) + pure-FF `valid_q[1023:0]` enabling **true 1-cycle synchronous reset & `FENCE.I` flush**.
- **Fairness for `wasm3` & Native C:** `32 KiB` holds hot CoreMark/Dhrystone loops, FreeRTOS scheduler, and unmodified upstream `wasm3`'s threaded-code interpreter loop at **`99.7%` live hit rate** (`128,269,929` hits / `297,488` misses via `ICACHE_HITS` `0x1005_0078` & `ICACHE_MISSES` `0x1005_0080`).

---

## 3. Data-Side (`D-Side`) 3-Tier Physical Memory Hierarchy (`82` BSRAMs = `32 + 34 + 16`)

Every CPU data access to DDR3 (`0x4000_0000..0x7FFF_FFFF`) from native RV64IMACBF, RVV 1.0 VMEM, or `I08`-guarded Chimera-Nano guests traverses a clean, strictly ordered 3-tier hardware hierarchy where **L0/DTCM lives strictly inside the CPU core** while **`M2 ST7735S LCD DMA` connects directly to `u_l2_cache` via `u_axi_hub` (bypassing Core L0!)**:

```text
  Unified Backend (u_ex_stage / u_vpu_128)
        │  (Guest accesses gated inline by I08 66-bit Wrap-Safe Bounds Guard!)
        ▼
  [Tier 0+1 — STRICTLY INSIDE u_cpu -> u_lsu_1p5]
             Core-Internal Hybrid Canonical mosaic_tile_l0 (ENABLE_DTCM_MODE=1, 32 SDPX9B BSRAMs)
             + 4-Entry Coalescing Posted STB with 0-Stall Byte-Exact Store-to-Load Forwarding!
             • 2 KiB 2-Way L0 (1.25 cyc/op hit) + 2 KiB Deterministic 0-Miss DTCM @ 0x4003_F000..0x4003_F7FF
             • active_ctx_q Domain Isolation + 1-Cycle Flash-Invalidate + Background Zero-Scrub
        │                                                       ┌─── ST7735S LCD DMA (M2, QoS=12)
        ▼  Split-Channel 3×4 AXI4 Smart Hub (AR/R || AW/W/B) ◄──┘    (Direct to L2 — NEVER touches Core L0!)
        │  + Direct 256-bit Wide L2 -> Core-L0 Line-Fill Fast-Path
        ▼
  [Tier 2 — Layer 2 rtl/mem/]
             tang_l2_cache_64k (64 KiB Direct-Mapped Zero-Inversion Write-Back L2, 34 BSRAMs)
             • 2048 lines × 32 B (matches 256-bit DDR3 BL8 burst 1:1!)
             • Direct ST_TAG_CHK Miss Launch (0-cyc hop -> T3 == T1 = 14.22 cyc/op on >64K rand!)
             • 1-Entry Non-Blocking Victim WBB (~282 FFs): Demand Read First, BG Dirty Eviction!
             • Single-Beat Read/Write Bypass (skips ST_RSP_R: -1c) + Confidence-Filtered Stride Prefetcher!
             • Configurable L2_LAT_CYC (0..15, default 5 -> 12.12 cyc/op hit) + 64b L2 & DDR3 Burst PMUs
        │  256-bit (32-Byte) Native BL8 Burst Master (1 Burst per 32B L2 Line!)
        ▼
  [Tier 3 — Layer 2 rtl/mem/]
             tang_ddr3_subsys -> Gowin DDR3_Memory_Interface_Top (EMIF v5.9, 16 BSRAMs)
             1 GiB Physical DDR3 SDRAM (2× SK hynix H5TQ4G63EFR-RDC, 32-bit DQ SSTL15)
             • 312.5 MHz DDR3-625 / 78.125 MHz ddr_ui_clk <-> 10.000 MHz clk_sys_pll (2-FF Toggle CDC)
```

### 3.1 `1.5-LSU` & 4-Entry Coalescing Posted Store Buffer (`mcu_lsu_1p5.sv`)

- **0.5-LSU (Coalescing Posted Store Buffer):** 4-entry FIFO absorbing cacheable DDR3 aligned stores in **1 cycle**, coalescing matching doublewords, and draining asynchronously over AXI4 `AW/W/B` while `AR/R` demand reads proceed concurrently!
- **0-Stall Byte-Exact Store-to-Load Forwarding:** Younger loads whose address hits a buffered STB entry forward data directly in **0 stall cycles** whenever all requested byte lanes are present in the STB (draining cleanly on partial coverage, MMIO, AMOs, LR/SC, `FENCE`/`FENCE.I`, VMEM, and traps).
- **1.0-LSU (Primary Engine):** Executes 2-beat unaligned split loads/stores, RV64A+Zabha+Zacas atomics (`mcu_amo_alu`), `vstart`/mask-exact VMEM (`vmem_elem_active_c` guarantees 0 stray bus cycles), and inline `I08` bounds-guarded guest scalar/vector accesses.

### 3.2 Core-Internal Hybrid `2+2 KiB` Canonical `mosaic_tile_l0` (`mcu_lsu_1p5.sv`, `32` BSRAMs)

- **Unmodified Canonical RTL Embedded Inside `u_lsu_1p5`:** Directly instantiates `rtl/core/mosaic_tile_l0.sv` + `rtl/core/mosaic_tile_l0_bank.sv` with `.SETS(16), .WAYS(4), .DTCM_WAYS(2), .NUM_BANKS(2), .ENABLE_DTCM_MODE(1), .BANKED_EN(1), .SYNC_DATA_RD(1)` across **`32` `SDPX9B` data BSRAMs** (via `w4_tile_l0_data_gw5a.sv`). There is **NO external L0 bridge** in Layer 2!
- **Runtime Hybrid Split (`L0_CTRL[2]`):**
  - Ways `0..1` (**`2 KiB` L0 Cache**): EX-stage tag/data launch → MEM-stage **1-cycle hit (`1.25 cyc/op` pointer-chase)** with write-through + store update-on-hit (`st_upd_en_i`, keeping L2 coherent for M2 LCD DMA) and direct `256b` wide line-fill from `u_l2_cache`.
  - Ways `2..3` (**`2 KiB` Hard-RT DTCM @ `0x4003_F000..0x4003_F7FF`**): When `L0_CTRL[2] == 1`, accesses to `0x4003_F000..0x4003_F7FF` hit deterministically with **`0` misses guaranteed** even under continuous Way-0 cache thrashing (live silicon `[L0BENCH DTCM]`: `256/256` DTCM hits, `0` DTCM misses under `256` Way-0 thrash misses, `data_ok=1 PASS`).
- **Hardware Security Isolation (`domain_id`, Flash-Invalidate & Zero-Scrub):** `L0_CTRL[19:16]` drives `req_asid_i`/`req_owner_gen_i` against `mosaic_tile_l0`'s factored per-bank `active_ctx_q` FF register. Any domain switch blocks cross-domain hits immediately (`xdom_stale_hits == 0`); writing `L0_CTRL[1] = 1` (or changing domain) fires a **1-cycle Flash-Invalidate** and queues background hardware **Zero-Scrub** (`[L0BENCH ISOLATION]`: `dom1_hit=32 xdom_stale_hits=0 auto_inv=1 scrubs=4 PASS`).

### 3.3 `64 KiB` Zero-Inversion Write-Back L2 with Victim WBB & Stride Prefetch (`tang_l2_cache_64k.sv`)

- **Organization:** **`2048 lines × 32 B = 64 KiB`** direct-mapped (`tag = adr[29:16]` [14b], `idx = adr[15:5]` [11b], `word = adr[4:3]` [2b]), matching the 256-bit (`32 B`) DDR3 BL8 burst **1:1** (1 DDR3 burst per L2 line!), across **`34` BSRAMs** (`32` Data + `2` Tag).
- **Four v4.6 Zero-Inversion & Throughput Upgrades:**
  1. **Zero-Cycle Direct Miss Launch in `ST_TAG_CHK`:** On clean or dirty miss (`!tag_hit_w`), asserts `mem_req_valid_o = 1` (demand read) **directly in `ST_TAG_CHK`** (transitioning straight to `ST_FILL_WAIT` when `mem_req_ready_i`, fallback `ST_FILL_REQ` only on backpressure). Completely eliminates the v4.5 `+1` cycle `ST_TAG_CHK → ST_FILL_REQ` hop (`+0.81 cyc/op` penalty), proving **`T0 == T1 == T2 == T3 = 14.22 cyc/op` (`0.00 cyc/op` inversion!)** on live silicon random `ptr_chase > 64 KiB`!
  2. **1-Entry Non-Blocking Victim Writeback Buffer (WBB, ~282 FFs):** On dirty miss in `ST_TAG_CHK`, latches victim `{tag_bits_w, req_idx_w, dat_rd_q}` into WBB (with 25-bit line-address hazard check & hit forwarding), launches the **demand read FIRST** directly in `ST_TAG_CHK`, returns `R` to CPU immediately, and drains the dirty victim to DDR3 in the background—cutting dirty-miss latency nearly in half!
  3. **Single-Beat Read/Write Bypass:** In `ST_FILL_WAIT`/`ST_BYP_WAIT`/`ST_BUF_HIT`, forwards single-beat (`req_len_q == 0`) `mem_rsp_rdata_i` straight onto `s_axi_rvalid_o`/`l2_fill256_valid_o` (skipping `ST_RSP_R`, saving `-1.0 cyc/op`).
  4. **1-Entry Confidence-Filtered Next-Line / Stride Prefetch Buffer:** Requires 2 consecutive matching small strides (`|delta| in 1..4` `32 B` lines) before launching background prefetches ONLY when L2 and DDR3 are idle (strictly invalidated on writes/flushes, with in-flight prefetch coalescing). Zero interference on random `ptr_chase`, while sequential `stream_128k` (`> 64 KiB`) runs **`1.265×` FASTER than `T1`** (`12.14` vs `15.36 cyc/op`) on live physical silicon!
- **Configurable Hit Latency (`L2_CTRL[11:8]`, default `5` cycles) & Clean 64-Bit PMUs (`0x1005_0048..0x1005_0070`):** Separates `L2_HITS`, `L2_MISSES`, `L2_WB_EVICTS`, `L2_WORD_TXNS`, `DDR3_RD_BURSTS`, and `DDR3_WR_BURSTS`; atomic `MIE`-masked `L2_FLUSH_WB` (`L2_CTRL[1]`) sweeps all `2048` lines + drains WBB cleanly.

### 3.4 `1 GiB` Physical DDR3 SDRAM & Dual-Clock CDC (`tang_ddr3_subsys.sv`)

- **Physical Chips:** `2× SK hynix H5TQ4G63EFR-RDC` (`2 × 4 Gbit = 1 GiB`), 32-bit DQ (`SSTL15`), `4×` differential DQS (`SSTL15D`), 15-bit Row `A[14:0]`, 8 banks `BA[2:0]`.
- **Gowin EMIF v5.9 (`DDR3_Memory_Interface_Top`, `16` BSRAMs):** Runs at `ddr_mem_clk = 312.500 MHz` (`DDR3-625`) with `1:4` PHY ratio → `ddr_ui_clk = 78.125 MHz` (`100.157 MHz` STA Fmax) and native **`256-bit` (`32 B`) BL8** user data bus (`1` burst per `32 B` L2 line!).
- **Glitch-Free 2-FF Req/Ack Toggle CDC Bridge:** Decouples `clk_sys_pll` (**`10.000 MHz`**) from asynchronous `ddr_ui_clk` (`78.125 MHz`), verified independently (`5/5 PASS`) under dual asynchronous clocks in `verify/tb_ddr3_emif_cdc.cpp`.

---

## 4. Latency / Bandwidth Ladder & 4-Combo `(00/10/01/11)` Zero-Inversion Ablation

### 4.1 Complete SoC Memory Latency & Bandwidth Ladder (`clk_sys_pll = 10.000 MHz`, Locked v4.6 Silicon)

| Memory Tier | Path | Capacity | Line / Width | Live Silicon Latency | Peak Bandwidth | BSRAMs (`260/340` PnR / `191` Syn) |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| **Stage-0 BootROM / RAM (`u_bram` Port-A)** | I-Side | `16 KiB` | `64 b` | **1 cyc** (`0`-wait NPIPE) | `80 MB/s` | `8` (`DPB`) |
| **`32 KiB` L1 I-Cache (`mcu_icache_32k`)** | I-Side | `32 KiB` | `32 B` / `64 b` | **1 cyc** (`99.7%` live hit) | `80 MB/s` | `17` (`16` SDPB + `1` Tag) |
| **`32 KiB` Hardware XIP$ + Prefetcher** | I+D XIP | `32 KiB` | `32 B` / `64 b` | **1 cyc** (`98.8%` hit, `79.4%` pref hit) | `80 MB/s` | `19` (`16` Data + `3` Tag/Pref) |
| **`W25Q64` HW XIP (`tang_spi_flash`)** | I+D XIP | `8 MiB` | `64 b` burst | `~210` cyc cold / `~137` cyc seq | `~0.52–0.58 MB/s` (`5.00 MHz` SPI) | `0` |
| **Coalescing Posted STB (`mcu_lsu_1p5`)** | D-Side | `4 × 64 b` | `64 b` | **0-stall** LD-fwd / **1-cyc** store | `80 MB/s` burst | `0` (FFs) |
| **Core-Internal Hybrid `2+2 KiB` L0/DTCM** | D-Side (Core) | `2+2 KiB` | `64 B` / `64 b` | **1.25 cyc/op** L0 / **0-miss** DTCM | `64 MB/s` pointer-chase | **`32`** (`SDPX9B`, inside `u_lsu_1p5`) |
| **`64 KiB` Zero-Inv WB L2 (`L2_LAT=5`, WBB+PF)** | D-Side | `64 KiB` | **`32 B`** / `256 b` | **12.12 cyc/op** hit · **14.22c** >64K rand (`0.00c` inv!) · **12.14c** `stream_128k` | `256b` wide L0 fill | `34` (`32` Data + `2` Tag) |
| **`1 GiB` Physical DDR3 (EMIF + CDC)** | D-Side | `1 GiB` | `32 B` / `256 b` | **`13.35–14.22 cyc/op`** real silicon | `256b` BL8 EMIF | `16` (EMIF PHY) |

### 4.2 Rigorous 4-Combo `(L0, L2)` Ablation Semantics (Live Silicon Proved)

v4.6 benchmarks (`l0bench`, `cachebench`, `native_l0_ablation.csv`, `cache_stress_sweep.csv`, with `ptr_chase_lat0` now properly masking `mstatus.MIE` matching `ptr_chase`) evaluate all four hardware cache states at runtime via `L0_CTRL[0]` and `L2_CTRL[0]`:

| Config ID | `(L0, L2)` | `L2_LAT` | Active Data Path | Live Silicon `ptr_chase` (`<=2K` / `3..64K` / `>64K`) & `stream_128k` |
| :---: | :---: | :---: | :--- | :--- |
| **`T0_RAW`** | `(0, 0)` | — | `LSU → 1 GiB Physical DDR3` (uncached bypass) | `13.35` / `13.35–14.22` / **`14.22 cyc/op`** · `stream_128k`: `15.36 cyc/op` |
| **`T1_L0ONLY`** | `(1, 0)` | — | `LSU → Core 2 KiB L0 → 1 GiB DDR3` | **`1.25`** / `13.35–14.22` / **`14.22 cyc/op`** · `stream_128k`: `15.36 cyc/op` |
| **`T2_L2ONLY`** | `(0, 1)` | `5` (and `0`) | `LSU → 64 KiB Zero-Inv L2 → 1 GiB DDR3` | `12.12` / **`12.12`** / **`14.22 cyc/op`** (`ptr_chase_lat0 256K = 14.22c`) |
| **`T3_FULL`** | `(1, 1)` | `5` (and `0`) | `LSU → Core 2 KiB L0 → 64 KiB Zero-Inv L2 → DDR3` | **`1.25` → `12.12` → `14.22 cyc/op` (`0.00c` inversion!)** · **`stream_128k`: `12.14 cyc/op` (`1.265×` faster than `T1`!)** |

---

## 5. FPGA-to-ASIC SRAM & TCM Mapping for `W1.5-Chimera-MCU`

Every memory array in the Tang Console 138K v4.6 framework is coded as clean reset-free synchronous `$mem_v2` arrays so it maps directly onto commercial foundry SRAM compilers in 55 nm (`ICsprout55` — **54 official `ics55_ecos_sram_*` hard macros, 0 blackboxes** in parallel Stage 2B) and 130 nm (`IHP SG13G2` / `SG13CMOS5L`) tapeouts:

| Framework Block | GW5AST-138B FPGA Mapping (Syn XML) | `W1.5-Chimera-MCU` 55 nm (`ICsprout55`) | `W1-Chimera-MCU` 130 nm (`IHP SG13G2`) | Notes |
| :--- | :--- | :--- | :--- | :--- |
| **Chimera-Nano LUT + TPL** (`2× 256×64`) | `4× SPX9` BSRAM | `2× ics55_ecos_sram_256x64_m4_ww` (`0.0350 mm²`) | `2× RM_IHPSG13_1P_256x64_c2_bm_bist` (`0.1864 mm²`) | Parameterized directly inside canonical `mosaic_chimera_nano_mcu_fe.sv` |
| **Banked `u_id_rf` (`512×64b`) + `u_fpr_rf` (`32×64b`)** | **`16× SDPX9B` + `12× SDPB` (`28` BSRAMs)** | Compact hard SRAM macros + clean FF RF (`0` blackboxes) | `RM_IHPSG13_1P_256x64` / stdcell RF | Host Bank `0` + Guest Banks `1..15` (Full 16-Bank Pipe-1!) |
| **Local D-TCM / Stage-0 ROM** | `8× DPB` (`16 KiB` Stage-0 BRAM) | `1× ics55_ecos_sram_512x64_m4` (`4 KiB` D-TCM, `0.0270 mm²`) + Mask ROM | `1× RM_IHPSG13_1P_512x64_c2_bm_bist` (`0.1501 mm²`) + Mask ROM | `w1_chimera_mcu_top.sv` binds `TCM_WORDS=512` natively |
| **L1 I-Cache (`32 KiB`) / ITCM** | `16` SDPB + `1` SDPX9B (`17` BSRAMs) | Hard `ics55_ecos_sram_*` 1RW macros + QSPI XIP | `8–16 KiB` 1RW ITCM / L1 I$ + QSPI XIP | Upgrades Mode-0 1-bit SPI XIP → Quad-SPI (`0xEB`, `4×` BW) on ASIC |
| **Core-Internal `mosaic_tile_l0` (`2+2 KiB`)** | **`32× SDPX9B`** (inside `u_lsu_1p5`) | `2×` 1RW Banked Hard SRAM (`4 KiB` = `0.0541 mm²`, Hybrid Hard-DTCM) | `2×` 1RW Banked Hard SRAM (`4 KiB` = `0.3002 mm²`) | `ENABLE_DTCM_MODE=1` fuses deterministic `2 KiB` Hard-DTCM + clean `2 KiB` L0 |
| **VRF (`32 × 128b`)** (`VPU_EN=1`) | `4× SDPX9B` BSRAM | Hard `ics55_ecos_sram_*` macros | `2×` 64b hard SRAM macros | Replaces `~55 kGE` soft-FF VRF for major ASIC area savings |
