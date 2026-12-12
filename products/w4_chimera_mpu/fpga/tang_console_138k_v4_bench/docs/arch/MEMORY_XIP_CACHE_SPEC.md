# Split I-Side / D-Side Memory Hierarchy, Hardware XIP & Boot Architecture Specification

**Document ID:** `MOSAIC-W1-MEM-003`
**Applies To:** Tang Console 138K v4.5 Wave B Modular Framework (`GW5AST-LV138PG484AC1/I0`) & `W1.5-Chimera-MCU` (`MR-MCU-1`) ASIC Memory Architecture
**Companion Specs:** [W1_MCU_FRAMEWORK_SPEC.md](./W1_MCU_FRAMEWORK_SPEC.md) · [CHIMERA_SHARED_BACKEND_MICROCODE_SPEC.md](./CHIMERA_SHARED_BACKEND_MICROCODE_SPEC.md)
**Key Diagram:** [04_memory_xip_l0_l2_ddr3_datapath.svg](./diagrams/04_memory_xip_l0_l2_ddr3_datapath.svg)

---

## 1. Architectural Rationale: Clean Split I-Side vs D-Side Design

Prior FPGA prototypes baked the entire `225–256 KiB` firmware payload (FreeRTOS + `wasm3` + CoreMark + Dhrystone + 3D + Thumb-2 + GBA `.wasm`/`.gba`) directly into on-chip BRAM (`128` DPB BSRAMs = `37.6%` of all BSRAMs on `GW5AST-LV138`), pushing total BSRAM utilization to `72%` (`245/340`), inducing heavy PnR routing congestion, and forcing a full FPGA bitstream rebuild on every firmware edit.

The **v4 / W1-MCU Split Memory Architecture** solves both FPGA routability and product realism in a single clean architectural stroke:

1. **Dedicated Instruction-Side (`I-Side`) + Hardware XIP Cache & Prefetcher:** Shrinks on-chip Stage-0 BootROM (`tang_bram_bootrom`) from `256 KiB` (`128` BSRAMs) → **`16 KiB` (`8` DPB BSRAMs)**, adds an **`8 MiB` Hardware SPI Flash XIP Controller** (`0x2000_0000..0x207F_FFFF`), inserts a **`32 KiB` 2-Way Hardware XIP Cache + Autonomous Next-Line Stream Prefetcher** (`tang_xip_cache_prefetch.sv`, `19` BSRAMs, serving **both** I-Cache refills and D-Side `.rodata`/strings at **`99.0%` hit rate** and **`82.4%` prefetcher hit rate**!), and a **`32 KiB` Direct-Mapped L1 I-Cache** (`mcu_icache_32k`, `17` BSRAMs, **`99.7%` hit rate**).
2. **Split-Channel `SoC_IPs` AXI4 Smart Hub & Hybrid Core-Internal `2+2 KiB` L0/DTCM Data Hierarchy:** Replaces blocking single-transaction Wishbone with a **3-Master × 4-Slave Split-Channel AXI4 Smart Hub** (`tang_axi4_smart_hub.sv`, independent `AR/R` and `AW/W/B` channels, `26.2M` live silicon transactions, `0` errors), embeds unmodified canonical `mosaic_tile_l0` (`ENABLE_DTCM_MODE=1`, `SETS=16, WAYS=4, DTCM_WAYS=2`) directly inside `u_lsu_1p5` (**`2 KiB` 2-way L0 Cache [`1.25 cyc/op` hit, `0.00 cyc/op` miss penalty vs L2] + runtime `L0_CTRL[2]` `2 KiB` 0-miss deterministic Hard-RT DTCM @ `0x4003_F000`, verified `256/256` hits & `0` misses under 256-miss Way-0 thrash!**), and couples `64 KiB` Write-Back L2 (`tang_l2_cache_64k`, `256b` wide L0 fill + **Critical-Word-First** DDR3 miss delivery) to `1 GiB` physical DDR3.
3. **Production MCU Boot Fidelity:** Mirrors real embedded silicon (`W1.5-Chimera-MCU`): immutable Stage-0 BootROM (`0x8000_0000..0x8000_0FFF`) verifies an integrity-checked `MRV4` image (`269,504 B`, CRC-32C `0x85DB8704`) in external SPI NOR Flash (`0x60_0000` → XIP `0x2060_0000`), initializes `.data` (`568 B` → `0x8000_1000`) & `.bss` (`7,536 B` → `0x8000_1240`) in fast on-chip BRAM RAM, records the `STG0` handoff struct at `0x8000_3F00`, provides an unbrickable UART rescue fallback on corruption, and jumps directly to XIP Flash (`0x2060_0040`).

---

## 2. Instruction-Side (`I-Side`) Hierarchy & Autonomous Stage-0 XIP Boot Flow

### 2.1 `16 KiB` Stage-0 BootROM & Fast On-Chip RAM (`tang_bram_bootrom.sv`, `0x8000_0000..0x8000_3FFF`)

- **Geometry:** `DEPTH_WORDS = 2048` (`2048 × 64b = 16,384 B`), mapped to **`8×` GW5A True Dual-Port `DPB` BSRAMs** (`8` LUT4, `1` Reg in Gowin P&R — freeing `120` BSRAMs vs 256 KiB!).
- **Clean On-Chip Partition (`0x8000_0000 .. 0x8000_3FFF`):**
  - `0x8000_0000 .. 0x8000_0FFF` (`4 KiB`): Stage-0 BootROM (`1,808 B` actual, `RESET_PC = 0x8000_0000`, initialized via `$readmemh` / Gowin `INIT_RAM`).
  - `0x8000_1000 .. 0x8000_3EFF` (`11.75 KiB`): Zero-wait on-chip runtime RAM holding firmware `.data` (`280 B` @ `0x8000_1000`), `.bss` (`6,400 B` @ `0x8000_1120`), and FreeRTOS IRQ/boot stack (`__stack_top = 0x8000_3EF0`).
  - `0x8000_3F00 .. 0x8000_3FFF` (`256 B`): `STG0` boot handoff struct passing verified XIP CRC/status to main firmware.
- **True Dual-Port (`+0` extra BSRAMs vs 1RW):**
  - **Port A (`ifetch_en_i`, `ifetch_adr_i[13:3]` → `ifetch_dat_o[63:0]`):** Dedicated read-only 64-bit instruction fetch port feeding `mcu_if_stage` with **1-cycle synchronous latency** (0-wait steady-state `CORE_NPIPE` delivery, zero structural conflict against Wishbone data accesses).
  - **Port B (`wb_*`):** 64-bit Wishbone B4 slave serving `.data`, `.bss`, and IRQ stack at zero wait-state overhead.

### 2.2 `W25Q64` `8 MiB` Hardware XIP Controller (`tang_spi_flash.sv`)

`tang_spi_flash.sv` exposes **two mutually coordinated Wishbone B4 slave ports** sharing one Mode-0 (`CPOL=0, CPHA=0`) SPI shift engine wired to the onboard Winbond `W25Q64` (`JEDEC = 0xEF4017`, `8 MiB`):

| Port | Physical Address Window | Purpose & Protocol |
| :--- | :--- | :--- |
| **Port A — MMIO** | `0x1004_0000 .. 0x1004_00FF` | Software register access (`+0x00 TXRX`, `+0x08 CTRL`, `+0x10 STATUS`, `DEFAULT_HALF_DIV=2` → `2.50 MHz` SCK @ `10.000 MHz`). Used for JEDEC `0xEF4017` check, sector erase, and page programming. **Any Port A access automatically deasserts `xip_cs_active_q <= 0`** so MMIO and XIP never contend on `CS#`. |
| **Port B — Hardware XIP (via `32 KiB` XIP$ + Prefetcher)** | **`0x2000_0000 .. 0x207F_FFFF`** | **Read-Only 8 MiB XIP window** fronted by `tang_xip_cache_prefetch.sv` (`32 KiB` 2-way, 1-cyc hit, autonomous next-line `L+1` stream prefetcher keeping `CS#` asserted across consecutive `32 B` lines; `XIP_HALF_DIV=1` → **`SCK = clk_sys_pll / 2 = 5.00 MHz`**). Any write attempt immediately returns `SLVERR` (`mcause = 7`). |

#### Continuous Sequential `CS#` Burst State Machine (`XIP_IDLE / CS_GAP / SEND_H / READ_B`)

1. **Cold / Non-Sequential Read (`aligned_adr != xip_next_adr_q` or `!xip_cs_active_q`):**
   - `XIP_CS_GAP`: Deasserts `CS#` HIGH for **`4` core cycles (`400 ns` at `10.000 MHz`, strictly exceeding W25Q64's `50 ns` `tSHSL` spec)**.
   - `XIP_SEND_H`: Asserts `CS#` LOW and clocks out 4 header bytes: `{8'h03, 1'b0, addr[22:16], addr[15:8], addr[7:0]}` (`~68` core cycles).
   - `XIP_READ_B`: Clocks in 8 little-endian bytes (`byte 0 → [7:0]` .. `byte 7 → [63:56]`, `~136` core cycles), updates `xip_next_adr_q <= aligned_adr + 8`, asserts `xip_ack_q = 1`, and **keeps `xip_cs_active_q == 1` (`CS#` held LOW!)**.
   - Total cold 64-bit beat latency: **`~210` core cycles (`~8.40 µs`)**.
2. **Continuous Sequential Burst (`xip_cs_active_q && aligned_adr == xip_next_adr_q`):**
   - Immediately transitions `XIP_IDLE → XIP_READ_B` without releasing `CS#` or re-sending the 32-bit `0x03 + addr24` header!
   - Subsequent 64-bit beat latency drops to **`~137` core cycles (`~5.48 µs`)** (`-35%` overhead).
   - A full **4-beat `32 B` L1 I-Cache line refill** executes as 1 cold beat + 3 continuous sequential beats = **`~621` core cycles (`~24.8 µs`)**, achieving `~1.29 MB/s` sustained 1-bit SPI read bandwidth (and Stage-0's linear CRC-32C verification streams the entire `232,040 B` `MRV4` firmware at continuous `CS#`-held speed in `~160 ms`!).

### 2.3 `MRV4` XIP Firmware Header & Fail-Safe Stage-0 Boot Sequence

Firmware linked for XIP execution (`269,504 B`, CRC-32C `0x85DB8704`) is packaged with a 64-byte **`MRV4`** header and flashed at `W25Q64` offset **`0x60_0000`** (XIP physical address **`0x2060_0000`**, cleanly non-overlapping with the `5,267,340 B` `.fs` bitstream at `0x00_0000..0x50_5F8C` and the `1,490 B` signed `CHM5` Wasm payload at `0x58_0000` / XIP `0x2058_0000`):

| Header Offset | Field (`uint32_t` / `uint64_t`) | Value / Semantics |
| :---: | :--- | :--- |
| `+0x00` | `magic` (`uint32_t`) | **`0x4D525634`** (`"MRV4"` ASCII) |
| `+0x04` | `version_flags` (`uint32_t`) | Header format version & flags |
| `+0x08` | `payload_len` (`uint32_t`) | Byte length of verified payload starting at `+0x40` (`232,040 B` total image) |
| `+0x0C` | `crc32c` (`uint32_t`) | Castagnoli CRC-32C (`0x82F63B78`) over `[0x2060_0040 .. +payload_len)` |
| `+0x10` | `entry_pc` (`uint64_t`) | Main firmware XIP entry point (**`0x2060_0040`**) |
| `+0x18` | `data_lma` (`uint64_t`) | `.data` load address inside XIP window (`0x2060_xxxx`) |
| `+0x20` | `data_vma` (`uint64_t`) | `.data` runtime destination address in on-chip BRAM (**`0x8000_1000`**) |
| `+0x28` | `data_len` (`uint64_t`) | Byte length of `.data` (`280 B`) copied from XIP → BRAM |
| `+0x30` | `bss_vma` (`uint64_t`) | `.bss` start address in on-chip BRAM (**`0x8000_1120`**) |
| `+0x38` | `bss_len` (`uint64_t`) | Byte length of `.bss` (`6,400 B`) zeroed in BRAM |

#### Deterministic Stage-0 Boot Flow (`RESET_PC = 0x8000_0000`)

1. Initialize boot stack (`__stack_top = 0x8000_3EF0`) in Stage-0 BRAM, configure UART (`115200 8N1`), and print `[STAGE0]` banner.
2. Probe `W25Q64` via Port A MMIO (`0x1004_0000`) command `0x9F` → verify `JEDEC == 0xEF4017` (automatically releases XIP `CS#`).
3. Wait for `l2_ddr3_calib_done() == 1` (`L2_CTRL[30]`) so `1 GiB` physical DDR3 is calibrated and ready.
4. Read 64-byte `MRV4` header directly through Hardware XIP (`0x2060_0000`), verify `magic == 0x4D525634` and bounds (`payload_len <= 2 MiB`), then stream-compute Castagnoli CRC-32C over `[0x2060_0040 .. +payload_len)` using continuous-burst XIP reads.
5. **Unbrickable UART Rescue Fallback:** If `magic` or `crc32c` fails (e.g., blank flash or interrupted firmware update), Stage-0 prints `[STAGE0] XIP_CRC_FAIL -> UART RESCUE` and enters a minimal UART loader prompt capable of booting/flashing recovery images—the board can **never** brick!
6. On `XIP_CRC_OK == 1`: copy `.data` (`280 B`) from `data_lma` (XIP) → `0x8000_1000` (fast on-chip BRAM), zero `.bss` (`6,400 B`) at `0x8000_1120`, populate the `STG0` handoff struct at `0x8000_3F00`, execute `FENCE.I` (1-cycle synchronous flush of `32 KiB` L1 I-Cache), and jump to `entry_pc` (**`0x2060_0040`**). Main firmware prints `XIP_BOOT=1 XIP_BASE=0x20600000 XIP_CRC_OK=1 ICACHE_KB=32` in `status`.

### 2.4 `32 KiB` Direct-Mapped L1 Instruction Cache (`mcu_icache_32k.sv`)

- **Geometry:** `1024 lines × 32 B/line = 32,768 B` (`4096 × 64b` words), direct-mapped:
  - `word_idx = pc[14:3]` (`12` bits), `line_idx = pc[14:5]` (`10` bits), `tag = pc[31:15]` (`17` bits, unambiguously distinguishing `0x2000_*` XIP Flash from `0x4000_*` DDR3!).
- **GW5AST-138B Hard BSRAM Packing (`17` BSRAMs total):**
  - **Data Array (`16` BSRAMs):** `4 × (4096 × 16b)` synchronous `SDPB` banks (`dat_h0_mem..dat_h3_mem`) — explicit 16-bit lane slicing prevents GowinSynthesis's `convert_sdp32_36_to_sdp16_18` doubling!
  - **Tag Array (`1` BSRAM):** `1024 × 17b` synchronous `SDPX9B` (`tag_mem`).
  - **Valid Vector (`1,024` FFs = `0.7%` chip FFs):** Pure-FF `valid_q[1023:0]` enables **true 1-cycle synchronous reset** and **true 1-cycle `FENCE.I` flash-invalidation** (`flush_i`).
- **Refill & Execution Fairness:** On an I-Cache miss in `mcu_if_stage`, `ic_fill_active_q` issues **4 sequential 64-bit Wishbone reads** aligned to `pc[31:5]` (exploiting `tang_spi_flash`'s continuous `CS#`-held burst on XIP and `u_l2_cache` on DDR3), commits `valid_q[lidx] <= 1` on beat 3, and feeds `CORE_NPIPE` + `mcu_bpu` at **1-cycle hit / 0-wait steady state**.
- **Fairness for `wasm3` & Native C:** `32 KiB` comfortably holds the entire hot CoreMark/Dhrystone loops, FreeRTOS scheduler, AND unmodified upstream `wasm3`'s hot threaded-code dispatch loop at **`< 1%` I-Cache miss rate**, guaranteeing that `wasm3` benchmarks measure true software interpreter overhead rather than 1-bit SPI Flash latency! Verified live via 64-bit MMIO PMUs **`ICACHE_HITS` (`0x1005_0078`)** and **`ICACHE_MISSES` (`0x1005_0080`)**.

---

## 3. Data-Side (`D-Side`) 3-Tier Physical Memory Hierarchy

Every data access to DDR3 (`0x4000_0000..0x7FFF_FFFF`) from native RV64IMAC, RVV 1.0 VMEM, or `I08`-guarded Chimera-Nano guests traverses a clean, strictly ordered 3-tier hardware hierarchy:

```text
  Unified Backend (u_ex_stage / u_vpu_128)
        │  (Guest accesses gated inline by I08 66-bit Wrap-Safe Bounds Guard!)
        ▼
  [Tier 0+1] mcu_lsu_1p5 (Core-Internal EX->MEM Unmodified Canonical 2 KiB mosaic_tile_l0
             + 4-Entry Coalescing Posted STB with 0-Stall Byte-Exact Store-to-Load Forwarding!)
             • 1.12 cyc/op Pointer-Chase Hit (SETS=16, WAYS=2, NUM_BANKS=2, 64B line, 32 SDPX9B)
             • active_ctx_q Domain Isolation + 1-Cycle Flash-Invalidate + Background Zero-Scrub
        │  Split-Channel 64-bit AXI4 Smart Hub (AR/R || AW/W/B) + Direct 256-bit Wide L0<-L2 Fill
        ▼
  [Tier 2] tang_l2_cache_64k (64 KiB Direct-Mapped Write-Back / Write-Allocate L2 + CWF)
           1024 lines × 64B, 34 BSRAMs (32 Data + 1 Tag + CWF buffer)
           • Configurable L2_LAT_CYC (0..15, default 5 -> 12.1 cyc/op pointer-chase)
           • Critical-Word-First: returns target 256b DDR3 half immediately on miss (21.3 cyc/op!)
           • Clean separated 64b PMUs: L2_HITS, L2_MISSES, L2_WB_EVICTS, L2_WORD_TXNS, DDR3_RD/WR_BURSTS
        │  256-bit (32-Byte) Native Burst Master (Critical Half First, 2 bursts per 64B line!)
        ▼
  [Tier 3] tang_ddr3_subsys -> Gowin DDR3_Memory_Interface_Top (EMIF v5.9)
           1 GiB Physical DDR3 SDRAM (2× SK hynix H5TQ4G63EFR-RDC, 32-bit DQ SSTL15)
           • 312.5 MHz DDR3-625 / 78.125 MHz ddr_ui_clk <-> 20.833 MHz clk_sys_pll (2-FF Toggle CDC)
```

### 3.1 `1.5-LSU` & 4-Entry Posted Store Buffer (`mcu_lsu_1p5.sv`)

- **0.5-LSU (Posted Store Buffer):** 4-entry FIFO (`stb_adr_q`, `stb_dat_q`, `stb_sel_q`) absorbing cacheable DDR3 aligned stores in **1 cycle** (`np_mem_post_st_c && !stb_full_w`), allowing the 6-stage pipeline to continue executing ALU/load instructions while stores drain autonomously over Wishbone.
- **Exact Ordering & Coherence:** Younger loads matching any buffered 64-bit word address (`stb_ld_hit_c`) stall cleanly until the store drains; non-cacheable MMIO writes, AMOs, LR/SC, `FENCE`/`FENCE.I`, VMEM, and traps enforce `stb_empty_w == 1`.
- **1.0-LSU (Primary Engine):** Executes 2-beat unaligned split loads/stores, RV64A+Zabha+Zacas atomics (`mcu_amo_alu`), `vstart`/mask-exact VMEM (`vmem_elem_active_c` prevents stray masked bus cycles), and inline `I08` bounds-guarded guest scalar/vector accesses.

### 3.2 `2 KiB` Unmodified Canonical `mosaic_tile_l0` (`tang_tile_l0_wb_bridge.sv`)

- **Unmodified Canonical RTL:** Directly instantiates `rtl/core/mosaic_tile_l0.sv` + `rtl/core/mosaic_tile_l0_bank.sv` with `.SETS(16), .WAYS(2), .NUM_BANKS(2), .LINES_PER_PAGE(16), .BANKED_EN(1), .SYNC_DATA_RD(1)` (`8 sets/bank × 2 ways × 2 banks × 64 B = 2,048 B` across `32` `SDPX9B` data BSRAMs via `w4_tile_l0_data_gw5a.sv`).
- **2-Cycle Warm Read Hit (Astra Pro Optimized):**
  - Cycle 0: `ST_IDLE` latches `req_adr_q`/`req_dom_q` → `ST_L0_LOOKUP`.
  - Cycle 1: `ST_L0_LOOKUP` evaluates tag match (`l0_req_hit_w == 1`) and clocks registered BSRAM read into `l0_req_rdata_q_w` → `ST_HIT_CAP`.
  - Cycle 2: `ST_HIT_CAP` drives `wb_ack_o = 1, wb_dat_o = l0_req_rdata_q_w` directly → **`2` cycles total** (`3.5×` faster than 5-cycle L2's `7`-cycle hit!).
- **8-Beat 64 B Line Refill:** On read miss, issues `ST_MISS_B0_REQ` (`is_dma_o = 0`, paying L2/DDR3 demand latency and counting exactly **1** L2 demand event), then streams beats `1..7` (`is_dma_o = 1`, skipping artificial L2 hit latency and bypassing L2 demand hit inflation), and installs a clean 64 B line (`fill_clean_ok_i = 1, fill_conf_i = 3`).
- **Write-Through + Registered Store Update-on-Hit (`upd_store_q`):** Stores propagate directly to `u_l2_cache` (keeping ST7735S LCD DMA coherent with framebuffer writes) while concurrently updating any resident L0 line on Cycle 1 in parallel (`0` extra write cycles!).
- **Hardware Security Isolation (`domain_id`, Flash-Invalidate & Zero-Scrub):** `L0_CTRL[19:16]` drives `req_asid_i`/`req_owner_gen_i` against `mosaic_tile_l0`'s factored per-bank `active_ctx_q` FF register. Any domain switch blocks cross-domain hits immediately (`xdom_stale_hits == 0`); writing `L0_CTRL[1] = 1` (or disabling L0) fires a **1-cycle Flash-Invalidate** and queues background hardware **Zero-Scrub** over every invalidated data entry (`L0_FLASH_INVS`, `L0_SCRUBS` 64-bit PMUs).

### 3.3 `64 KiB` Configurable-Latency Write-Back L2 (`tang_l2_cache_64k.sv`)

- **Organization:** `1024 lines × 64 B = 64 KiB` direct-mapped (`tag = adr[29:16]` [14b], `idx = adr[15:6]` [10b], `word = adr[5:3]` [3b]), using **`32` Data BSRAMs** (`8` independent byte-enable banks `dat_b0..dat_b7[0:8191]`) + **`1` Tag BSRAM** (`1024 × 16b = {valid, dirty, tag[13:0]}`) = **`33` BSRAMs total**.
- **Realistic Configurable Hit Latency (`L2_CTRL[11:8]`, default `5` cycles):**
  - On tag hit (`ST_TAG_CHK`), non-streaming demand accesses (`!req_dma_q`) wait `L2_LAT_CYC` cycles in `ST_HIT_LAT`, yielding **`7` cycles total** (`2` base + `5` configured) vs `2` cycles for `2 KiB` L0—faithfully modeling real on-chip L2 SRAM access + interconnect latency in silicon while still allowing runtime `l2lat 0` sweeps (`2` cycles) for full transparency.
- **Write-Back / Write-Allocate & Dirty Flush:** Clean victim misses issue `2 × 256-bit` (`32 B`) DDR3 read bursts; dirty victim misses first evict the victim line (`2 × 256-bit` DDR3 write bursts, incrementing `L2_WB_EVICTS`). Writing `L2_CTRL[1] = 1` (`L2_FLUSH_WB`) sweeps all 1024 lines, writes back every dirty line to physical DDR3, and invalidates all tags before disabling L2.
- **Clean Separated 64-Bit PMUs (`0x1005_0048 .. 0x1005_0070`):** Separates `L2_HITS` (demand hits only, `!req_dma_q`), `L2_MISSES`, `L2_WB_EVICTS`, `L2_WORD_TXNS` (all 64-bit word transactions including trailing L0 refill beats), `DDR3_RD_BURSTS` (256-bit off-chip read bursts), and `DDR3_WR_BURSTS` (256-bit off-chip write bursts).

### 3.4 `1 GiB` Physical DDR3 SDRAM & Dual-Clock CDC (`tang_ddr3_subsys.sv`)

- **Physical Chips:** `2× SK hynix H5TQ4G63EFR-RDC` (`2 × 4 Gbit = 1 GiB`), 32-bit DQ (`SSTL15`), `4×` differential DQS (`SSTL15D`), 15-bit Row `A[14:0]`, 8 banks `BA[2:0]`.
- **Gowin EMIF v5.9 (`DDR3_Memory_Interface_Top`):** Runs at `ddr_mem_clk = 312.500 MHz` (`DDR3-625`) with `1:4` PHY ratio → `ddr_ui_clk = 78.125 MHz` and native **`256-bit` (`32 B`) BL8** user data bus (`addr[28:0] = {1'b0, addr32[24:0], 3'b000}`, `app_wdf_mask = ~mem_req_wstrb_i`).
- **Glitch-Free 2-FF Req/Ack Toggle CDC Bridge:** Decouples `clk_sys_pll` (**`20.833 MHz`**) from asynchronous `ddr_ui_clk` (`78.125 MHz`). `cdc_req_tog_q` never resets on soft-reset (staying phase-locked with `req_seen_q` in `ddr_ui_clk`), while `ack_seen_q` resynchronizes to `ack_sync_q[1]` during `rst_i`—verified independently (`5/5 PASS`) under dual asynchronous clocks in `verify/tb_ddr3_emif_cdc.cpp`.

---

## 4. Latency / Bandwidth Ladder & 4-Combo `(00/10/01/11)` Ablation Semantics

### 4.1 Complete SoC Memory Latency & Bandwidth Ladder (`clk_sys_pll = 20.833 MHz`, Locked Gowin P&R)

| Memory Tier | Path | Capacity | Line / Width | Hit / Access Latency | Peak Bandwidth | BSRAMs (`234/340` PnR SoC) |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| **Stage-0 BootROM / RAM (`u_bram` Port-A)** | I-Side | `16 KiB` | `64 b` | **1 cyc** (`0`-wait NPIPE) | `167 MB/s` | `8` (`DPB`) |
| **`32 KiB` L1 I-Cache (`mcu_icache_32k`)** | I-Side | `32 KiB` | `32 B` / `64 b` | **1 cyc** (`99.8%` live hit) | `167 MB/s` | `17` (`16` SDPB + `1` Tag) |
| **`32 KiB` Hardware XIP$ + Prefetcher** | I+D XIP | `32 KiB` | `32 B` / `64 b` | **1 cyc** (`98.8%` hit, `81.1%` pref hit) | `167 MB/s` | `19` (`16` Data + `3` Tag/Pref) |
| **`W25Q64` HW XIP (`tang_spi_flash`)** | I+D XIP | `8 MiB` | `64 b` burst | `~210` cyc cold / `~137` cyc seq | `~1.08 MB/s` (`10.42 MHz` SPI) | `0` |
| **Coalescing Posted STB (`mcu_lsu_1p5`)** | D-Side | `4 × 64 b` | `64 b` | **0-stall** flat LD-fwd / **1-cyc** store | `167 MB/s` burst | `0` (FFs) |
| **Core-Internal `2 KiB` `mosaic_tile_l0`** | D-Side | `2 KiB` | `64 B` / `64 b` | **1.12 cyc/op** EX→MEM hit (**`0.00` miss OH!**) | `149 MB/s` pointer-chase | `32` (`SDPX9B`) |
| **`64 KiB` CWF Write-Back L2 (`L2_LAT=5`)** | D-Side | `64 KiB` | `64 B` / `256 b` | **12.12 cyc/op** hit / `21.33` CWF DDR3 | `256b` wide L0 fill | `34` (`32` Data + `2` Tag/CWF) |
| **`1 GiB` Physical DDR3 (EMIF + CDC)** | D-Side | `1 GiB` | `32 B` / `256 b` | `18.46–20.00 cyc/op` real silicon | `256b` BL8 EMIF | `16` (EMIF PHY) |

### 4.2 Rigorous 4-Combo `(L0, L2)` Ablation Semantics

To isolate the **exact incremental value** of both `2 KiB` canonical `mosaic_tile_l0` and `64 KiB` L2 without ambiguity, v4 benchmarks (`l0bench`, `cachebench`, `native_l0_ablation.csv`, `cache_stress_sweep.csv`) evaluate **all four hardware cache states** at runtime via `L0_CTRL[0]` and `L2_CTRL[0]` (flushing L2 dirty lines cleanly before any `L2=0` transition):

| Config ID | `(L0, L2)` | `L2_LAT` | Active Data Path | Scientific Measurement Purpose |
| :---: | :---: | :---: | :--- | :--- |
| **`T0_RAW`** | `(0, 0)` | — | `LSU → 1 GiB Physical DDR3` (uncached bypass) | True physical off-chip DDR3 baseline & honest uncached memtest |
| **`T1_L0ONLY`** | `(1, 0)` | — | `LSU → 2 KiB L0 (2-cyc) → 1 GiB DDR3` | Standalone benefit of `2 KiB` canonical `mosaic_tile_l0` directly over DDR3 |
| **`T2_L2ONLY`** | `(0, 1)` | `5` (and `0`) | `LSU → 64 KiB L2 (7-cyc) → 1 GiB DDR3` | Standalone benefit of `64 KiB` 5-cycle L2 without L0 (Astra Pro control!) |
| **`T3_FULL`** | `(1, 1)` | `5` (and `0`) | `LSU → 2 KiB L0 (2-cyc) → 64 KiB L2 (7-cyc) → DDR3` | **Proves exact incremental speedup of `2 KiB` L0 ON TOP OF `64 KiB` L2 (`T3` vs `T2`)!** |

---

## 5. FPGA-to-ASIC SRAM & TCM Mapping for `W1-Chimera-MCU`

Every memory array in the Tang Console 138K v4 framework is coded as clean reset-free 1RW/1R1W synchronous `$mem_v2` arrays so it maps directly onto commercial foundry SRAM compilers in 55 nm (`ICsprout55`) and 130 nm (`IHP SG13G2` / `SG13CMOS5L`) tapeouts:

| Framework Block | GW5AST-138B FPGA Mapping | `W1-Chimera-MCU` 55 nm (`ICsprout55`) | `W1-Chimera-MCU` 130 nm (`IHP SG13G2`) | Notes |
| :--- | :--- | :--- | :--- | :--- |
| **Chimera-Nano LUT + TPL** (`2× 256×64`) | `4× SPX9` BSRAM | `2× ics55_ecos_sram_256x64_m4_ww` (`0.0350 mm²`) | `2× RM_IHPSG13_1P_256x64_c2_bm_bist` (`0.1864 mm²`) | Already parameterized inside canonical `mosaic_chimera_nano_mcu_fe.sv`! |
| **Banked `u_id_rf`** (`512×64b` / `32×64b`) | `4× SDPX9B` BSRAM (`+0` extra!) | `2×` compact 1RW/2R1W RF macro or `512×64` banked SRAM | `2× RM_IHPSG13_1P_256x64` or stdcell RF (W1 scalar) | Host Bank `0` + Guest Banks `1..15` |
| **Local D-TCM / Stage-0 ROM** | `8× DPB` (`16 KiB` Stage-0 BRAM) | `1× ics55_ecos_sram_512x64_m4` (`4 KiB` D-TCM, `0.0270 mm²`) + Mask ROM | `1× RM_IHPSG13_1P_512x64_c2_bm_bist` (`0.1501 mm²`) + Mask ROM | `w1_chimera_mcu_top.sv` binds `TCM_WORDS=512` natively! |
| **L1 I-Cache (`32 KiB`) / ITCM** | `16` SDPB + `1` SDPX9B (`17` BSRAMs) | `4–16 KiB` 1RW ITCM or `16 KiB` 1RW L1 I$ + QSPI XIP | `8–16 KiB` 1RW ITCM / L1 I$ + QSPI XIP | Upgrades Mode-0 1-bit SPI XIP → Quad-SPI (`0xEB`) XIP on ASIC |
| **Canonical `mosaic_tile_l0` (`2–4 KiB`)** | `32× SDPX9B` (`2 KiB`, `SETS=16`) | `2×` 1RW Banked SRAM (`4 KiB` = `0.0541 mm²`, opt Hybrid Hard-DTCM) | `2×` 1RW Banked SRAM (`4 KiB` = `0.3002 mm²`) | `ENABLE_DTCM_MODE=1` fuses deterministic Hard-DTCM + clean L0 cache |
| **VRF (`32 × 128b`)** (`VPU_EN=1`) | `4× SDPX9B` BSRAM | `1×` 128b or `2×` 64b compact hard SRAM macro | `2×` 64b hard SRAM macro | Replaces `~55 kGE` soft-FF VRF for major ASIC area savings |
