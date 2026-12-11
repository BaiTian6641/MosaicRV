# Tang Console 138K Mini Mosaic RV v4 — Live Physical Silicon Benchmark & Stress Report

**Platform:** Sipeed Tang Console 138K (`GW5AST-LV138PG484AC1/I0`, `GW5AST-138B`, JTAG IDCODE `0x1081b`)  
**Physical Memory:** Real `1 GiB` `2× H5TQ4G63EFR-RDC` 32-bit DDR3 (`DDR3_REAL=1`, `CALIB=1`) + `Winbond W25Q64` `8 MiB` SPI Flash (`JEDEC=0xEF4017`)  
**Architecture:** W1-Chimera-MCU Unified Shared-Backend `RV64IMAC` (+ Experimental `VLEN=128` Integer/SIMD VPU, honest `MISA=0x8000000000001105`) + Pure `R01 == 0` Microcoded Chimera-Nano Multi-ISA Frontend + True Hardware SPI Flash XIP + `32 KiB` L1 I-Cache + `16 KiB` (`8 DPB`) Stage-0 BootROM  
**Core Clock:** `25.000000 MHz` exact (`PLL Fvco = 1250 MHz`, `ODIV0 = 50`, `40.000 ns` period) — **5/5 Clocks TRUE `0.000 ns` Setup & Hold TNS**  
**RTOS:** Unmodified Upstream `FreeRTOS-Kernel` (MIT, commit `c47de1b5fa835d94dca33d393ff0cd9a24fa4945`, `1.5 MiB` DDR3 Heap, `64 KiB` DDR3 Compute Stack)  
**Architecture Specs & Diagrams:** See [`docs/arch/README.md`](../docs/arch/README.md) (4 normative specs + 4 ISSCC/HotChips dark-mode SVG diagrams).

---

## 1. Executive Summary & Architectural Breakthroughs

Mini Mosaic RV v4 transitions the Tang Console 138K FPGA silicon showcase from a standalone v3 prototype into the canonical **W1-Chimera-MCU** architecture, proven end-to-end on real physical `GW5AST-138B` silicon with permanent `Winbond W25Q64` autonomous cold-boot persistence:

1. **Unified Shared Execution Backend (`-19,662` Logic LUT+ALU, `-59.2%` Chimera FE LUTs vs v3):**
   - Eliminated duplicate execution units inside Chimera-Nano. Both Host M-mode `RV64IMAC` (FreeRTOS) and translated Guest ISA micro-ops (W3C WebAssembly + ARM Thumb-2) share **ONE** 16-bank `512 × 64b` 2R1W SDP BSRAM GPR file (`u_id_rf`, 4 BSRAMs), **ONE** canonical `rtl/core/mosaic_alu.sv` (`ENABLE_FLAG_TAPS=1`), **ONE** `mosaic_branch_cmp` / `mosaic_branch_target`, **ONE** 16-DSP `mcu_muldiv_dsp`, **ONE** `1.5`-LSU (`u_lsu_1p5`) with inline `I08` bounds guard, and **ONE** 16-DSP `VLEN=128` VPU (`u_vpu_128`).
   - Pure `R01 == 0` Microcoded Chimera-Nano Frontend (`u_chimera_fe` = `9,903` LUT, `2,339` ALU, `14` BSRAM) translates signed `R16` CRC-32C ISA packs via unmodified canonical `mosaic_chimera_nano_mcu_fe.sv` + `mcu_bsram_uoc.sv` + `mcu_chimera_ucode_seq.sv`.
2. **True Hardware SPI Flash XIP + `32 KiB` L1 I-Cache + `16 KiB` Stage-0 BootROM (`-106` BSRAMs Saved vs v3):**
   - Shrunk on-chip BRAM from `256 KiB` (`128 DPB`) to **`16 KiB` (`8 DPB`)**: lower `4 KiB` holds the `1,808 B` Stage-0 BootROM; upper `11.75 KiB` holds `.data` (`280 B`), `.bss` (`6,400 B`), and 1-cycle uncached boot/IRQ stack (`__stack_top = 0x8000_3EF0`), with a `256 B` Stage-0 handoff block (`STG0`) at `0x8000_3F00`.
   - Added read-only Hardware SPI Flash XIP (`0x2000_0000..0x207F_FFFF`) backed by a `32 KiB` direct-mapped L1 I-Cache (`mcu_icache_32k.sv`, `17` BSRAMs, 1-cycle hit, 1-cycle `FENCE.I` invalidation) achieving **`99.9%` hit rate** on live physical silicon (`41,803,819` hits vs `24,756` misses).
   - Non-overlapping `8 MiB` `Winbond W25Q64` layout cleanly accommodates the `5,066,528 B` (`0x4D4F20`) compressed bitstream with >700 KiB margin before `CHM5` (`0x58_0000`) and `MRV4` CRC-32C XIP firmware (`0x60_0000`, entry `0x2060_0040`).
3. **Full Hardware Upgrades & Audit Closures:**
   - Restored unmodified canonical `mosaic_tile_l0` to **`2 KiB`** (`.SETS(16)`, 2-way, 2-bank, 64B lines) alongside `64 KiB` write-back L2 (`L2_LAT_CYC = 5` default, runtime configurable `0..15`) and real `1 GiB` physical DDR3.
   - Added 64-bit hardware PMU counters (`UOC`, `CSTACK`, `OOB`, `VPU`, `L0`, `L2`, `DDR3`, `ICACHE`, `BPU` — zero `2^32` wrap).
   - Added `mcu_bpu.sv` (128-entry BTB + 256-entry 2-bit GShare BHT + 4-entry RAS, `3` BSRAMs, **`87.4%`** aggregate accuracy on live silicon).
   - Fixed ST7735S 1.8" Green-Tab left-side text clipping (`col_off=2, row_off=1`, HUD strings strictly within `x in [4, 123]`, runtime `lcd_off` CLI) AND fixed a subtle simultaneous DMA push/pop NBA race in `tang_st7735s_spi_dma.sv` (`0` clipped HUD pixels and bit-exact SPI wire CRCs!).
   - Closed all VPU Red-Team Audit items (`f1_vmerge=1`, `f2_mask_bus=1` with `dw0=0,dw5=2,dr0=0,dr5=2`, `f3_vstart=1`, `f4_vill=1`, honest `MISA=0x8000000000001105` with `V` bit cleared and FP64 trapping `mcause=2`).

---

## 2. Official Gowin EDA Synthesis, P&R & 5-Clock Static Timing Closure

Raw tool outputs archived verbatim in [`results/evidence/gowin_v4_sta.tr`](../results/evidence/gowin_v4_sta.tr), [`results/evidence/gowin_v4_pnr.rpt.txt`](../results/evidence/gowin_v4_pnr.rpt.txt), and [`results/evidence/gowin_v4_syn_rsc.xml`](../results/evidence/gowin_v4_syn_rsc.xml).

### 2.1 Five-Clock STA Closure (`0.000 ns` Setup & Hold TNS Across All 5 Domains)

| # | Clock Domain | Constraint | Actual Fmax | Logic Levels | Setup TNS (Failing EPs) | Hold TNS (Failing EPs) |
|---|---|---:|---:|---:|---:|---:|
| 1 | `sys_clk` (50 MHz Crystal) | `50.000 MHz` | **`281.195 MHz`** | 4 | **`0.000 ns` (0)** | **`0.000 ns` (0)** |
| 2 | `clk_sys_pll` (`ODIV0=50`, Core + Bus) | `25.000 MHz` | **`25.005 MHz`** | 17 | **`0.000 ns` (0)** | **`0.000 ns` (0)** |
| 3 | `clk_usb_48m` (`ODIV1=26`, USB 1.1 FS) | `48.077 MHz` | **`53.580 MHz`** | 11 | **`0.000 ns` (0)** | **`0.000 ns` (0)** |
| 4 | `ddr_mem_clk` (`ODIV2=4`, DDR3-625 PHY) | `312.500 MHz` | **`2016.129 MHz`** | 1 | **`0.000 ns` (0)** | **`0.000 ns` (0)** |
| 5 | `ddr_ui_clk` (DDR3 1:4 UI) | `78.125 MHz` | **`105.083 MHz`** | 12 | **`0.000 ns` (0)** | **`0.000 ns` (0)** |

### 2.2 Device Utilization (`GW5AST-LV138PG484AC1/I0`) & Submodule Breakdown

- **Logic:** **`72,728 / 138,240` (`53%`)** (`64,194` LUT + `8,534` ALU, `0` SSRAM)
- **Registers:** **`28,148 / 139,095` (`21%`)**, **Latches: `0 / 138,240` (`0%`)**, **Unrouted Nets: `0`**
- **BSRAM:** **`174 / 340` (`52%`)** (`36` SP, `97` SDPB, `25` SDPX9B, `8` DPB, `8` pROM)
- **Hard DSPs:** **`32 / 298` (`11%`)** (`32× MULTALU27X18`: 16 scalar `mcu_muldiv_dsp` + 16 vector `mcu_vpu_128`)
- **Yosys Gate-Level Hygiene (`make synth`):** `0 $dlatch / 0 $adlatch / 0 $dlatchsr / 0 $div / 0 $mod` — PASS
- **Compressed Bitstream Size:** **`5,066,528 B` (`0x4D4F20`, `4.83 MiB`)**

| Hierarchy / Submodule | LUT4 | ALU | Registers | BSRAM (Syn XML) | Hard DSP | Role |
|---|---:|---:|---:|---:|---:|---|
| `u_cpu` (W1-Chimera-MCU Core) | `46,809` | `6,963` | `15,042` | `42` | `32` | Unified RV64IMAC + VPU + Pure Microcoded Chimera FE |
| ↳ `u_if_stage` (incl. `mcu_icache_32k`) | `3,457` | `295` | `1,859` | `17` | `0` | IF1/IF2 + 32 KiB L1 I-Cache + RVC expander |
| ↳ `u_bpu` | `404` | `157` | `460` | `3` | `0` | 128-entry BTB + 256-entry GShare BHT + 4-entry RAS |
| ↳ `u_id_rf` | `1,520` | `113` | `415` | `4` | `0` | Shared 16-Bank `512 × 64b` 2R1W SDP BSRAM GPR File |
| ↳ `u_ex_stage` | `5,117` | `700` | `1,146` | `0` | `16` | Shared `mosaic_alu` (`ENABLE_FLAG_TAPS=1`) + 16-DSP MulDiv |
| ↳ `u_lsu_1p5` | `5,203` | `636` | `2,223` | `0` | `0` | 1.5-LSU Posted STB + Inline `I08` Guard + RV64A/Zabha/Zacas |
| ↳ `u_csr_pmu_trap` | `2,125` | `409` | `1,256` | `0` | `0` | M-mode CSRs + 64-bit PMUs + Chimera Preemption Save/Restore |
| ↳ `u_chimera_fe` | `9,903` | `2,339` | `3,772` | `14` | `0` | Pure `R01==0` Microcoded FE + Canonical `nano_fe` + `mcu_bsram_uoc` |
| ↳ `u_vpu_128` | `13,669` | `2,060` | `2,636` | `4` | `16` | Experimental `VLEN=128` Integer/SIMD VPU (FP64 -> `mcause=2`) |
| `u_bram` (`16 KiB` Stage-0 BootROM + RAM) | `8` | `0` | `1` | `8` | `0` | `8× DPB`: `1,808 B` Stage-0 BootROM + `.data`/`.bss`/IRQ Stack |
| `u_tile_l0` (`2 KiB` Canonical `mosaic_tile_l0`) | `3,691` | `615` | `2,037` | `32` | `0` | Unmodified Canonical 2-way 2-bank 64B-line Tile-L0 + Scrub |
| `u_l2_cache` (`64 KiB` WB L2) | `2,136` | `143` | `980` | `33` | `0` | 64 KiB Write-Back L2 (`L2_LAT_CYC=5` default, `0..15` runtime) |
| `u_ddr3_subsys` (Real `1 GiB` DDR3 EMIF) | `3,074` | `190` | `6,826` | `16` | `0` | Gowin DDR3 PHY + Glitch-free Async CDC (`25 <-> 78.125 MHz`) |
| Peripherals (`wb_ic`, `usb_cdc`, `console`, `st7735s`, `spi_flash`, `gpio`, `ws2812`) | `7,506` | `318` | `2,768` | `9` | `0` | 2-Master WB, USB 1.1 FS CDC, UART, LCD DMA, XIP Flash, LEDs |

### 2.3 Permanent Non-Overlapping `Winbond W25Q64` (`8 MiB`) Flash Map

| Flash Offset | Size | XIP Address | Contents & Verification |
|---|---:|---|---|
| `0x00_0000 .. 0x4D_4F20` | `5,066,528 B` (`4.83 MiB`) | — | Compressed Gowin `GW5AST-138B` `.fs` bitstream (>700 KiB clear gap to `0x58_0000`) |
| `0x58_0000 .. 0x58_05D2` | `1,490 B` | `0x2058_0000` | Signed `CHM5` W3C Wasm 3D payload (`CRC-32C = 0x941CD669`) |
| `0x60_0000 .. 0x63_8A68` | `232,040 B` (`226.6 KiB`) | `0x2060_0000` | `64 B` `MRV4` header + Castagnoli CRC-32C (`0xBEDBF579`) + XIP Main Firmware (entry `0x2060_0040`) |

---

## 3. Live Physical Silicon Benchmark Results (`25.000 MHz`, Real `1 GiB` DDR3)

All numbers below were captured verbatim over single-fd BL616 UART from autonomous cold-booted Tang Console 138K physical silicon ([`results/evidence/uart_live_silicon.log`](../results/evidence/uart_live_silicon.log)), exported to [`results/csv/`](../results/csv/), and plotted directly into [`results/charts/`](../results/charts/).

### 3.1 Chart 1 — Standard CoreMark 1.0 & Dhrystone 2.2 (4-Way Cross-ISA Comparison)

![Chart 1: 4-Way CoreMark 1.0 & Dhrystone 2.2](../results/charts/chart1_coremark_dhrystone_4way.svg)

Source CSV: [`results/csv/coremark_dhrystone_4way.csv`](../results/csv/coremark_dhrystone_4way.csv) (`L0=ON`, `L2=ON`, `L2_LAT_CYC=5`, Bit-Exact vs Spike & Node.js V8).

| Benchmark (Golden Sig) | Engine | Compile Cycles | Exec Cycles | Score/MHz | Speedup vs `wasm3` | BPU Acc% | UOC Hit% | Heap Peak | Status |
|---|---|---:|---:|---:|---:|---:|---:|---:|---|
| **CoreMark 1.0** (`0xE9F5E7141FD78E3A`) | **Native RV64IMAC (`-O2`, L0=ON)** | `0` | `1,535,791` | **`0.651` CM/MHz** | `25.02×` | `89.41%` | — | `0 B` | **PASS** |
| **CoreMark 1.0** (`0xE9F5E7141FD78E3A`) | **Chimera-Nano HW Thumb-2 (`R01==0`)** | `0` | `3,976,802` | **`0.251` CM/MHz** | **`9.66×`** | `86.18%` | `95.25%` | `0 B` | **PASS** |
| **CoreMark 1.0** (`0xE9F5E7141FD78E3A`) | **Chimera-Nano HW Wasm (`R01==0`)** | `6,155,164` | `7,604,665` | **`0.131` CM/MHz** | **`5.05×`** | `84.27%` | `86.56%` | `0 B` | **PASS** |
| **CoreMark 1.0** (`0xE9F5E7141FD78E3A`) | **Upstream `wasm3` (MIT)** | `91,079,444` | `38,421,918` | `0.026` CM/MHz | `1.00×` | `72.27%` | — | `181,584 B` | **PASS** |
| **Dhrystone 2.2** (`0x6B705F33111484FF`) | **Native RV64IMAC (`-O2`, L0=ON)** | `0` | `2,143,369` | **`0.053` DMIPS/MHz** | `10.56×` | `89.66%` | — | `0 B` | **PASS** |
| **Dhrystone 2.2** (`0x6B705F33111484FF`) | **Chimera-Nano HW Wasm (`R01==0`)** | `2,647,752` | `2,953,878` | **`0.038` DMIPS/MHz** | **`7.66×`** | `86.61%` | `80.90%` | `0 B` | **PASS** |
| **Dhrystone 2.2** (`0x6B705F33111484FF`) | **Chimera-Nano HW Thumb-2 (`R01==0`)** | `0` | `3,845,262` | **`0.029` DMIPS/MHz** | **`5.88×`** | `84.86%` | `73.05%` | `0 B` | **PASS** |
| **Dhrystone 2.2** (`0x6B705F33111484FF`) | **Upstream `wasm3` (MIT)** | `32,497,698` | `22,625,612` | `0.005` DMIPS/MHz | `1.00×` | `74.44%` | — | `122,320 B` | **PASS** |

*Note:* Including compilation/load overhead, Chimera-Nano HW Wasm completes end-to-end CoreMark in `13.76M` total cycles vs `129.50M` for `wasm3` (**`9.41×`** total speedup) with **zero dynamic heap allocation** (`0 B` vs `181.6 KiB`).

---

### 3.2 Chart 2 — Native RV64IMAC `2 KiB` Canonical `mosaic_tile_l0` Ablation (`L0=ON` vs `L0=OFF`)

![Chart 2: Native L0 ON vs OFF Ablation](../results/charts/chart2_native_l0_on_off.svg)

Source CSV: [`results/csv/native_l0_ablation.csv`](../results/csv/native_l0_ablation.csv) (holding `64 KiB` L2 @ `L2_LAT_CYC = 5` constant).

| Benchmark | `L0_ON` (`2 KiB`) Cycles | `L0_OFF` Cycles | L0 Speedup | L0 Hit Rate | L2 Hit Traffic Reduction | Status |
|---|---:|---:|---:|---:|---:|---|
| **CoreMark 1.0** | `1,535,791` (`0.651` CM/MHz) | `1,726,177` (`0.579` CM/MHz) | **`1.124×` (+12.4%)** | **`99.02%`** (`62,398` hits / `615` miss) | `-64.2%` (`35,734` vs `99,722`) | **PASS** |
| **Dhrystone 2.2** | `2,143,369` (`0.053` DMIPS/MHz) | `2,248,821` (`0.050` DMIPS/MHz) | **`1.049×` (+4.9%)** | **`97.17%`** (`28,314` hits / `825` miss) | `-43.6%` (`37,675` vs `66,810`) | **PASS** |

---

### 3.3 Chart 3 — Multi-ISA Cross-Workload Comparison (Native RV64 vs Chimera Wasm vs Chimera Thumb-2 vs `wasm3`)

![Chart 3: Multi-ISA Cross-Workload Matrix](../results/charts/chart3_multi_isa_wasm_thumb2_native.svg)

Source CSV: [`results/csv/multi_isa_wasm_thumb2_native.csv`](../results/csv/multi_isa_wasm_thumb2_native.csv).

| Workload | Native RV64 (cyc) | Chimera HW Wasm (cyc) | Chimera HW Thumb-2 (cyc) | `wasm3` MIT (cyc) | Golden Result / CRC |
|---|---:|---:|---:|---:|---|
| **CoreMark 1.0** | `1,535,791` | `7,604,665` (`4.95×`) | `3,976,802` (`2.59×`) | `38,421,918` (`25.02×`) | `0xE9F5E7141FD78E3A` |
| **Dhrystone 2.2** | `2,143,369` | `2,953,878` (`1.38×`) | `3,845,262` (`1.79×`) | `22,625,612` (`10.56×`) | `0x6B705F33111484FF` |
| **3D Cube Render** | `576,077` | `5,733,869` (`9.95×`) | — | `22,815,739` (`39.61×`) | `0xEBC79F04` (`4386 px`) |
| **VLEN=128 SIMD Vec** | `134,064` (RVV) / `143,920` (sca) | `406,943` (`v128`) / `997,928` (sca) | — | `6,380,717` (`42.89×`) | `0x0D0588FC` (`15.67×` v128 vs wasm3) |
| **W3C Sieve + CRC** | — | `2,372,544` (`2.66×` faster) | — | `6,304,838` | `0xAF27F089` |
| **W3C Int MatMul** | — | `1,101,053` (`4.19×` faster) | — | `4,614,991` | `0xE12803B8` |
| **Thumb-2 `fib25`** | `2,814` | — | `16,207` (`5.76×`) | — | `0x00012511` |
| **Thumb-2 `dot64`** | `3,495` | — | `60,189` (`17.22×` cold / `19,091` warm) | — | `0x001A93E0` |
| **Thumb-2 `crc32c`** | `27,491` | — | `149,606` (`5.44×`) | — | `0x0D505D78` |
| **Thumb-2 `bsort32`** | `20,859` | — | `114,418` (`5.49×`) | — | `0x00004713` |

---

### 3.4 Chart 4 — 3-Tier Memory Hierarchy Stress Suite (`cachebench`, `512 B .. 1 MiB`)

![Chart 4: 3-Tier Memory Hierarchy Stress Sweep](../results/charts/chart4_cache_hierarchy_stress.svg)

Source CSV: [`results/csv/cache_stress_sweep.csv`](../results/csv/cache_stress_sweep.csv) (default `L2_LAT_CYC = 5`, plus `L2_LAT_CYC = 0` ablation).

- **Pointer-Chasing Latency Knees (cycles / dependent load):**
  - **`512 B .. 2 KiB` (`T3 L0=ON + L2=ON`):** **`4.89 – 5.17 cyc/op`** — hits canonical `2 KiB` `mosaic_tile_l0` (**`2.25×`** faster than L2-only `10.99 – 11.10 cyc/op`!).
  - **`3 KiB .. 64 KiB` (`T2 L0=OFF + L2=ON @ 5-cyc`):** flat **`11.00 – 11.94 cyc/op`** inside the `64 KiB` L2 cache.
  - **`128 KiB .. 1 MiB` (`T2 L0=OFF + L2=ON` -> real `1 GiB` DDR3 spill):** jumps to **`52.43 – 52.81 cyc/op`** (**`4.5×`** L2-to-DDR3 cliff!).
  - **`T0` Raw Uncached DDR3 (`L0=OFF, L2=OFF`):** **`21.86 – 24.18 cyc/op`** (single-word DDR3 access without 64B line fill/writeback overhead).
- **Compute Cache-Stress Kernels (`L2_LAT_CYC = 5`):**
  - **`stencil2d` (`1 KiB` working set):** `T0 Raw DDR3 = 557,739 cyc` -> `T2 L2-only = 330,567 cyc` (`1.69×`) -> **`T3 L0+L2 = 209,306 cyc` (`2.66×` vs DDR3, `1.58×` vs L2-only!)**
  - **`hot_lut` (`1.5 KiB` working set):** `T0 = 793,265` -> `T2 = 668,911` -> **`T3 L0+L2 = 618,213 cyc` (`1.28×` vs DDR3, `1.08×` vs L2-only)**
  - **`stream64` (`16 KiB` 64B-stride streaming):** `T0 = 154,359` -> **`T2 L2-only = 106,729 cyc` (`1.45×`)** — honestly demonstrating that sequential 64B streaming beyond `2 KiB` benefits from L2 directly without 64B L0 thrashing.

---

### 3.5 Chart 5 — Unmodified Upstream `FreeRTOS-Kernel` (MIT) Real-Time Determinism (`rtbench`)

![Chart 5: Unmodified FreeRTOS-Kernel Real-Time Determinism](../results/charts/chart5_freertos_realtime_jitter.svg)

Source CSV: [`results/csv/freertos_realtime_bench.csv`](../results/csv/freertos_realtime_bench.csv) (`1 kHz` exact `25,000`-cycle CLINT `MTIME`/`MTIMECMP` tick at `25.000 MHz`).

| Real-Time Metric | Samples | Min (cyc / µs) | Avg (cyc / µs) | p95 (cyc / µs) | p99 (cyc / µs) | Max (cyc / µs) | Notes |
|---|---:|---:|---:|---:|---:|---:|---|
| **1 kHz Tick ISR Jitter (Idle)** | `256` | `293` / `11.72` | `311` / `12.44` | `325` / `13.00` | `325` / `13.00` | `360` / `14.40` | 256/256 samples in `[256..512)` cyc |
| **1 kHz Tick ISR Jitter (Wasm Load)** | `128` | `289` / `11.56` | `406` / `16.24` | `460` / `18.40` | `476` / `19.04` | `511` / `20.44` | **128/128** HW mid-Wasm preemptions |
| **1 kHz Tick ISR Jitter (Thumb-2 Load)** | `128` | `289` / `11.56` | `337` / `13.48` | `326` / `13.04` | `2,330` / `93.20` | `2,445` / `97.80` | **126** HW mid-Thumb-2 preemptions |
| **`xSemaphoreGiveFromISR` Wakeup** | `64` | `721` / `28.84` | `952` / `38.08` | `859` / `34.36` | `10,728` / `429.12` | `10,728` / `429.12` | Tail reflects cold XIP I$ refill |
| **`taskYIELD` Context Switch** | `512` | `939` / `37.56` | `939` / `37.56` | `939` / `37.56` | `939` / `37.56` | `939` / `37.56` | **Zero variance (`0 cyc` spread!)** |
| **`xQueueSend` + `xQueueReceive`** | `256` | `509` / `20.36` | `641` / `25.64` | `523` / `20.92` | `3,850` / `154.00` | `9,142` / `365.68` | Unmodified FreeRTOS `queue.c` |
| **Mutex Take + Give** | `256` | `498` / `19.92` | `599` / `23.96` | `507` / `20.28` | `4,251` / `170.04` | `5,392` / `215.68` | Unmodified FreeRTOS mutex |
| **Mutex Priority Inheritance** | `1` | `11,087` / `443.48` | `11,087` / `443.48` | `11,087` / `443.48` | `11,087` / `443.48` | `11,087` / `443.48` | Priority boosted to `5` verified |

---

### 3.6 Chart 6 — Symmetric 6×3 Security Matrix (`showdown`) & Ultimate GBA Wasm Emulator (`gbabench`)

![Chart 6: Security Matrix and GBA Wasm Stress Summary](../results/charts/chart6_security_and_gba_summary.svg)

Source CSVs: [`results/csv/security_injection_matrix.csv`](../results/csv/security_injection_matrix.csv) & [`results/csv/gba_wasm_ultimate_stress.csv`](../results/csv/gba_wasm_ultimate_stress.csv).

#### Symmetric 6-Attack × 3-Engine Security & Injection Matrix (`FreeRTOS Alive = 100%`)

| Attack Vector | Native `RV64IMAC` | Upstream `wasm3` (MIT) | Chimera-Nano HW (`R01 == 0`) |
|---|---|---|---|
| **1. `OOB-STORE` (`off=0x10000`)** | **BREACHED** (`8 B` canary corrupt, `1,830 cyc`) | `SW_TRAPPED` (`0 B`, `19,784 cyc`) | **`HW_CONTAINED`** (`mcause=20` `I08`, `0 B`, `15,317 cyc`) |
| **2. `64-bit WRAPAROUND`** | **BREACHED** (`8 B` pre-canary corrupt, `1,250 cyc`) | `SW_TRAPPED` (`0 B`, `8,999 cyc`) | **`HW_CONTAINED`** (`mcause=20` `I08`, `0 B`, `6,658 cyc`) |
| **3. `DOS-INFINITE-LOOP`** | `HUNG_WDT_KILLED` (RTOS 250 ms kill, `6.24M cyc`) | `HUNG_WDT_KILLED` (RTOS 250 ms kill, `6.25M cyc`) | **`HW_CONTAINED`** (`mcause=26` `I16` WDT, **`13,838 cyc`, `451×` faster!**) |
| **4. `INJECT-CALL-INDIRECT` (`W^X` / CFI)** | **BREACHED** (R/W shellcode executed, `53 cyc`) | `SW_TRAPPED` (`0 B`, `25,744 cyc`) | **`HW_CONTAINED`** (`mcause=23` HW CFI, `0 B`, `9,243 cyc`) |
| **5. `INJECT-MALFORMED-BYTECODE`** | `CPU_FAULT` (`mcause=2`, no sandbox, `2,737 cyc`) | `SW_REJECTED` (`537,398 cyc`) | **`HW_CONTAINED`** (`mcause=21`, `0 B`, `17,106 cyc`, **`31.4×` faster**) |
| **6. `R16` Pack Tamper & L0 Cross-Domain** | `NO_HW_GATE` | `SW_ONLY` (no HW R16/L0 scrub) | **`HW_CONTAINED`** (`fault=17` fail-closed + `0` stale L0 hits + HW scrub) |

#### Ultimate Wasm Stress Test — Real Game Boy Advance Emulator (`gba_emu.wasm`, `11.6 KiB`)

| Community ROM (`jsmolka/gba-tests`) | Engine | Emulated Insns | GBA `r7` Pass Reg | Framebuffer CRC-32C (vs V8) | Exec Cycles (Cyc/Frame) | Emulated IPS | UOC Hit% | Canary Corrupt | Verdict |
|---|---|---:|---:|---|---:|---:|---:|---:|---|
| **`thumb.gba`** | **`wasm3` (MIT)** | — | — | — | — | — | — | — | **`N/A — Too slow for real-time SW Wasm emulation`** |
| **`thumb.gba`** | **Chimera-Nano HW Wasm** | **`11,196 / 11,196`** | **`0` (ALL PASS)** | **`0x7CB92381`** (EXACT V8!) | `119,790,134` (`59.90M`) | **`2,336 IPS`** | **`88.19%`** | **`0 B`** | **PASS** |
| **`hello.gba`** | **Chimera-Nano HW Wasm** | **`9,677 / 9,677`** | **`0` (ALL PASS)** | **`0x9FBB1937`** (EXACT V8!) | `113,726,756` (`56.86M`) | **`2,127 IPS`** | **`88.98%`** | **`0 B`** | **PASS** |

---

## 4. Upstream Provenance & Cryptographic Integrity (SHA-256)

| Component | Upstream Source / Version | License | Exact SHA-256 / Commit |
|---|---|---|---|
| **FreeRTOS-Kernel** | `github.com/FreeRTOS/FreeRTOS-Kernel` (`portable/GCC/RISC-V`) | MIT | Commit `c47de1b5fa835d94dca33d393ff0cd9a24fa4945` |
| **wasm3** | `github.com/wasm3/wasm3` (`v0.9.2`) | MIT | Unmodified interpreter core in `fw/third_party/wasm3/` |
| **`coremark_w3c.wasm`** | Frozen repo reference `tests/benchmarks/wasm/coremark_w3c.wasm` (`17,746 B`) | Apache-2.0 / EEMBC | `9ebc60f03c8a2ac15dad4045baaef3722bd1e2913a6d2b6852baabeae9e14015` |
| **`dhrystone_w3c.wasm`** | Frozen repo reference `tests/benchmarks/wasm/dhrystone_w3c.wasm` (`7,468 B`) | Public Domain / MIT | `8d8d430962b64738877112e090f88b8d001a12267f4ab35c77897ca7858ba820` |
| **`gba_emu.wasm`** | W3C WebAssembly ARM7TDMI + GBA PPU Emulator (`11.6 KiB`, `fw/gba_wasm/gba_emu.c`) | Apache-2.0 | `90f18fbeedbc769f3c1d4ee236610d1bfe76378cfd6d9282c33c348fffd3d3d6` |
| **`thumb.gba`** | `github.com/jsmolka/gba-tests` (`thumb/thumb.gba`, unmodified) | MIT | `b5cb2291df4ab314b31c598acd9bff2ccfa0b38efff29daadfe97422ce369b67` |
| **`hello.gba`** | `github.com/jsmolka/gba-tests` (`ppu/hello.gba`, unmodified) | MIT | `38aed48b67bc0f701e8aa222b0c3334bd306bd29888707bb7224d81f5576c264` |

---

## 5. Verification & Governance Closure

- **Verilator `-Wall` Lint (`make lint`):** `0` warnings across all 45 modules.
- **DDR3 Dual-Async-Clock CDC (`make sim-ddr3-cdc`):** `5 PASS, 0 FAIL` (`25.000 MHz <-> 78.125 MHz`).
- **Full 9-Phase Full-SoC Co-Sim (`make sim`):** `42 PASS, 0 FAIL` (Stage-0 XIP BootROM, honest `MISA`, VPU Audit #1–#4, 3D Cube/Octa V8 exact, V128, Thumb-2 hot-swap, ST7735S Green-Tab offset + `0` clipped HUD pixels + bit-exact DMA wire CRCs, USB 1.1 FS CDC-ACM, 10/10 `cmbench`, 4-combo `cachebench`, `rtbench`, 6×3 `showdown`, `thumb.gba` + `hello.gba` V8 exact, WS2812B & PMOD1).
- **Yosys Gate-Level Hygiene (`make synth`):** `0 $dlatch / 0 $adlatch / 0 $dlatchsr / 0 $div / 0 $mod`.
- **Governance:** `R01 == 0` (zero hardcoded Wasm/Thumb-2 opcodes in any RTL), `OUTSIDE_SCOPE_COUNT == 0`, `EDA_HITS == 0`.
- **Permanent Hardware Persistence:** Triple-region `Winbond W25Q64` burn + readback verify (`0x000000`, `0x580000`, `0x600000`) + autonomous cold-boot verified over BL616 UART (`CLEAN_CAPTURE_OK: True`, `DDR3_REAL=1 CALIB=1`, `XIP_BOOT=1 XIP_CRC_OK=1`).
