# Tang Console 138K Mini Mosaic RV v4.3 — Live Physical Silicon Benchmark & Stress Report

**Platform:** Sipeed Tang Console 138K (`GW5AST-LV138PG484AC1/I0`, `GW5AST-138B`, JTAG IDCODE `0x1081b`)  
**Physical Memory:** Real `1 GiB` `2× H5TQ4G63EFR-RDC` 32-bit DDR3 (`DDR3_REAL=1`, `CALIB=1`) + `Winbond W25Q64` `8 MiB` SPI Flash (`JEDEC=0xEF4017`)  
**Architecture:** W1-Chimera-MCU v4.3 Dual-Issue Shared-Backend `RV64IMACB + Zicond + Zicsr/Zifencei/Zicntr` (`2×` unmodified canonical `mosaic_alu`, `1×` canonical `mosaic_branch_cmp`, zero-miss-overhead tightly-coupled EX→MEM canonical `2 KiB` `mosaic_tile_l0`) + Hardware IEEE-754 `FP32 / FP16 / BF16` `VLEN=128` VPU (`VEC_FP64_MODE=0`, honest `MISA=0x8000000000001107`) + Pure `R01 == 0` 2-Way `2048`-Entry Folded-Hash UOC & Streamed Pipelined Chimera-Nano Multi-ISA Frontend + Split-Channel `SoC_IPs` AXI4 Smart Hub + `32 KiB` Hardware XIP Cache & Next-Line Prefetcher + `32 KiB` L1 I-Cache + `64 KiB` WB L2 (Critical-Word-First)  
**Core Clock:** `20.833333 MHz` exact (`PLL Fvco = 1250 MHz`, `ODIV0 = 60`, `48.000 ns` period) — **5/5 Clocks TRUE `0.000 ns` Setup & Hold TNS**  
**RTOS:** Unmodified Upstream `FreeRTOS-Kernel` (MIT, commit `c47de1b5fa835d94dca33d393ff0cd9a24fa4945`, `1.5 MiB` DDR3 Heap, `64 KiB` DDR3 Compute Stack)  
**Architecture Specs & Diagrams:** See [`docs/arch/README.md`](../docs/arch/README.md) (4 normative specs + 4 ISSCC/HotChips dark-mode SVG diagrams).

---

## 1. Executive Summary & v4.3 Architectural Breakthroughs

Mini Mosaic RV **v4.3** builds directly on v4.1/v4.2's canonical shared-backend SoC with four surgical microarchitectural optimizations — closing **all 5/5 clocks at TRUE `0.000 ns` Setup & Hold TNS** on real physical `GW5AST-138B` silicon while boosting multi-ISA guest performance by **`1.24×–6.05×`** and completely eliminating L0+L2 miss overhead:

1. **Dual-Issue In-Order `CORE_NPIPE` + IF1 Zero-Bubble BPU + Full `RV64B` & `Zicond` (`4.272 CoreMark/MHz`, `IPC = 1.131`):**
   - Instantiates **two** unmodified canonical `rtl/core/mosaic_alu.sv` units (Pipe-0 `u_shared_alu` + Pipe-1 `u_p1_alu`) with full `RV64B` (`Zba/Zbb/Zbs`) and `Zicond`, paired with unmodified canonical `rtl/core/mosaic_branch_cmp.sv`, IF1 zero-bubble `MCU_PRED`-style BPU (`2W 512-BTB`, 3-Table `TAGE-Lite`, `64-iBTB`, `8-RAS`, **`96.8%` aggregate accuracy** on live silicon!), EX-stage 2-cycle branch resolution, and in-pipeline hard-DSP `MUL`/`DIV` (`16× MULTALU27X18`, zero pipeline exit/flush).
   - Achieves **`4.272 CoreMark/MHz`** (`IPC = 1.131`) on `-O3` (`RV64IMACB + Zicond`) and **`3.390 CoreMark/MHz`** (`IPC = 1.121`) on baseline `-O2` (`RV64IMAC`) — a **`5.2×–6.6×`** native CoreMark leap over v4.0 (`0.651 CM/MHz`)!
2. **v4.3 Target A — Zero-Overhead Core-Internal `2 KiB` Canonical `mosaic_tile_l0` (`1.12 / 12.12 / 21.33 cyc/op`):**
   - Prioritizes EX/MEM L0 demand lookups ahead of deferred `256-bit` sector fills (`ex_l0_likely_i` / `mem_l0_block_fill_c`), adds 0-stall fill-buffer word forwarding (`mem_l0_fill_hit_c`) with honest PMU accounting (`l0_fill_hits_q` / `l0_fill_overmiss_q`), and flattens STB byte-forwarding + bit-exact `ex_rs1_hi0` address checking for timing closure.
   - Completely eliminates v4.2's `+1.88 cyc/op` `T3` vs `T2` miss penalty: `<= 2 KiB` holds **`1.12 cyc/op`** (**`16.5×`** vs raw DDR3!), `3..64 KiB` `T3` drops `14.00 → 12.12–12.13 cyc/op` (**`0.00 cyc/op` overhead vs `T2 = 12.12`!**), `T1` (`3..64 KiB`) drops `20.18–22.06 → 18.46–20.00 cyc/op` (**`0.00 cyc/op` overhead vs `T0`!**), `128 KiB..1 MiB` `T3` drops `22.86 → 21.33 cyc/op` (**`0.00 cyc/op` overhead vs `T2 = 21.33`!**), and at `L2_LAT=0` `T3` now **beats** `T2` at every single working set (`2 KiB 1.26 vs 8.13`, `16 KiB 8.07 vs 8.42`, `256 KiB 24.15 vs 24.86`)!
3. **v4.3 Target B — 2-Way `2048`-Entry ISA-Agnostic Folded-Hash BSRAM UOC (`12× SDPX9B`, `R01 == 0`):**
   - Fixes v4.2's direct-mapped `pc[9:0]` half-capacity aliasing on 2-byte aligned instruction streams by upgrading `mcu_bsram_uoc.sv` to **2-way set-associative `2048`-entry** (`1024 sets × 2 ways`, bijective index `{pc[10]^pc[0], pc[9:1]}` + full 22-bit tag `{pc[31:11], pc[0]}` + 256-bit folded PLRU + cold-miss direct stream replay).
   - Rockets Thumb-2 Dhrystone UOC hit rate from **`82.54% → 99.63%`**, Wasm Dhrystone **`90.29% → 98.28%`**, CoreMark Thumb-2 **`96.61% → 98.24%`**, CoreMark Wasm **`96.15% → 98.15%`**, and real GBA emulator **`92.21% → 97.62%`** (`thumb.gba`) / **`92.62% → 97.69%`** (`hello.gba`)!
4. **v4.3 Targets C & D — Streamed `FE_STREAM` Multi-µop Pipeline & Reduced Guest Stalls (`3.50×` Thumb-2 Dhrystone, `6.05×` `fib25`, `1.77×` GBA!):**
   - Streams Thumb-2 `PUSH`/`POP`/`STMIA`/`LDMIA` (`FE_STREAM_PP`), `BX LR`/`BLX`/`MOV PC`/`ADD PC` & variable register shifts (`FE_STREAM_CAP` via pure-FF `pipe_cap_*`), Wasm `call` & UOC-cached HW-CFI `call_indirect` (`FE_STREAM_CALL_RD`/`SETUP`), `return`/unwind (`FE_STREAM_UNW`), and Stack-RAT spill/fill (`FE_STREAM_RAT_FILL`) directly down `CORE_NPIPE` at `1 µop/cyc` — eliminating 5-cycle `FE_PIPE_DRAIN + CORE_EXEC` bounces!
   - Restricts `mem_tos_busy_mask_o` strictly to `is_load || is_mul` (pure-FF MEM ALU/cmp forwarding) and enables EX→MEM L0 launch for non-linmem guest loads.
   - Delivers **`3.50×`** on Thumb-2 Dhrystone (`0.044 → 0.154 DMIPS/MHz`, `7.15×` vs `wasm3`), **`2.19×`** on Wasm Dhrystone (`0.084 → 0.185 DMIPS/MHz`, `8.57×` vs `wasm3`), **`1.36×`** on Thumb-2 CoreMark (`0.653 → 0.887 CM/MHz`, **`9.54×`** vs `wasm3`), **`1.24×`** on Wasm CoreMark (`0.439 → 0.545 CM/MHz`, **`5.86×`** exec / **`7.02×`** total vs `wasm3`), **`6.05×`** on Thumb-2 `fib25` (`19,909 → 3,289 cyc`), and **`1.77×`/`1.72×`** on real GBA emulation (**`8,167 IPS`** `thumb.gba` / **`7,391 IPS`** `hello.gba`, V8 bit-exact!).
5. **Split-Channel `SoC_IPs` AXI4 Smart Hub + `32 KiB` XIP Cache/Prefetcher + Hardware IEEE-754 `FP32 / FP16 / BF16` VPU (`vputest 6/6 PASS`):**
   - Split-channel `3M × 4S` AXI4 Smart Hub (`33,996,466` live silicon transactions, `0` errors, `0` timeouts) + `32 KiB` XIP Cache (`98.8%` hit rate, `81.1%` next-line prefetcher hit rate) + `32 KiB` L1 I-Cache (`99.8%` hit rate).
   - Full IEEE-754 `FP32`, `FP16`, and `BF16` (`vtype[8] altfmt=1`) VPU sharing just **`4× MULTALU27X18` DSPs** across Int/SIMD + FP (`20` total SoC DSPs), single-rounding `vfmacc` FMA, all 5 `frm` rounding modes, strict masked/`vstart`/tail `fflags` suppression, and clean `mcause=2` trapping on `FP64` (`VEC_FP64_MODE=0`, **`vputest 6/6 PASS`**).

### 1.1 v4.2 (`0f374055`) vs v4.3 Live Physical Silicon Delta Summary (`20.833 MHz`, `L2_LAT=5`)

| Benchmark / Metric | v4.2 (`0f374055`) | v4.3 (Live Silicon) | Improvement |
|---|---:|---:|---:|
| **CoreMark Native `-O3` (`RV64IMACB+Zicond`)** | `4.268 CM/MHz` (`1,171,435` cyc) | **`4.272 CM/MHz`** (`1,170,148` cyc) | Maintained (`+0.1%`, IPC `1.131`) |
| **CoreMark Chimera HW Thumb-2 (`R01==0`)** | `0.653 CM/MHz` (`96.61%` UOC) | **`0.887 CM/MHz`** (**`98.24%`** UOC) | **`1.36×`** (`9.54×` vs `wasm3`) |
| **CoreMark Chimera HW Wasm (`R01==0`)** | `0.439 CM/MHz` (`96.15%` UOC) | **`0.545 CM/MHz`** (**`98.15%`** UOC) | **`1.24×`** (`5.86×` exec / `7.02×` tot) |
| **Dhrystone Chimera HW Thumb-2 (`R01==0`)** | `0.044 DMIPS/MHz` (`82.54%` UOC) | **`0.154 DMIPS/MHz`** (**`99.63%`** UOC) | **`3.50×`** (`7.15×` vs `wasm3`) |
| **Dhrystone Chimera HW Wasm (`R01==0`)** | `0.084 DMIPS/MHz` (`90.29%` UOC) | **`0.185 DMIPS/MHz`** (**`98.28%`** UOC) | **`2.19×`** (`8.57×` vs `wasm3`) |
| **GBA `thumb.gba` (`gba_emu.wasm`, `0x7CB92381`)** | `50.49M cyc` / `4,619 IPS` (`92.21%` UOC) | **`28.56M cyc` / `8,167 IPS`** (**`97.62%`** UOC) | **`1.77×`** (`r7=0`, V8 exact) |
| **GBA `hello.gba` (`gba_emu.wasm`, `0x9FBB1937`)** | `46.79M cyc` / `4,308 IPS` (`92.62%` UOC) | **`27.28M cyc` / `7,391 IPS`** (**`97.69%`** UOC) | **`1.72×`** (`r7=0`, V8 exact) |
| **Thumb-2 `fib25` / `bsort32`** | `19,909` / `16,505` cyc | **`3,289` / `13,186` cyc** | **`6.05×`** / **`1.25×`** |
| **`cachebench` `T3` `ptr_chase` (`3–64 KiB` / `128K–1M`)** | `14.00` / `22.86 cyc/op` (`+1.88`/`+1.53`) | **`12.12–12.13` / `21.33 cyc/op`** | **`0.00 cyc/op` overhead vs `T2`!** |
| **`cachebench` `T1` `ptr_chase` (`3–64 KiB`)** | `20.18–22.06 cyc/op` | **`18.46–20.00 cyc/op`** | **`0.00 cyc/op` overhead vs `T0`!** |

---

## 2. Official Gowin EDA Synthesis, P&R & 5-Clock Static Timing Closure

Raw tool outputs archived verbatim in [`results/evidence/gowin_v4_sta.tr`](../results/evidence/gowin_v4_sta.tr), [`results/evidence/gowin_v4_pnr.rpt.txt`](../results/evidence/gowin_v4_pnr.rpt.txt), and [`results/evidence/gowin_v4_syn_rsc.xml`](../results/evidence/gowin_v4_syn_rsc.xml).

### 2.1 Five-Clock STA Closure (`0.000 ns` Setup & Hold TNS Across All 5 Domains)

| # | Clock Domain | Constraint | Actual Fmax | Logic Levels | Setup TNS (Failing EPs) | Hold TNS (Failing EPs) |
|---|---|---:|---:|---:|---:|---:|
| 1 | `sys_clk` (50 MHz Crystal) | `50.000 MHz` | **`253.727 MHz`** | 5 | **`0.000 ns` (0)** | **`0.000 ns` (0)** |
| 2 | `clk_sys_pll` (`ODIV0=60`, Core + AXI4) | `20.833 MHz` | **`20.835 MHz`** | 46 | **`0.000 ns` (0)** | **`0.000 ns` (0)** |
| 3 | `clk_usb_48m` (`ODIV1=26`, USB 1.1 FS) | `48.077 MHz` | **`56.312 MHz`** | 7 | **`0.000 ns` (0)** | **`0.000 ns` (0)** |
| 4 | `ddr_mem_clk` (`ODIV2=4`, DDR3-625 PHY) | `312.500 MHz` | **`2016.129 MHz`** | 1 | **`0.000 ns` (0)** | **`0.000 ns` (0)** |
| 5 | `ddr_ui_clk` (DDR3 1:4 UI) | `78.125 MHz` | **`96.864 MHz`** | 10 | **`0.000 ns` (0)** | **`0.000 ns` (0)** |

*Clocking Note:* Keeping `PLL_L[0]` `ODIV0 = 60` (`20.833333 MHz`, `48.000 ns` period; `-0.086%` UART baud error at `115200` baud via `div=181`) preserves 100% of the canonical dual-issue Pipe-0/Pipe-1 `mosaic_alu`, zero-miss-overhead EX→MEM `mosaic_tile_l0`, 2-way `2048`-entry UOC + streamed Chimera FE, and hardware IEEE-754 `FP32/FP16/BF16` VPU while closing **5/5 clocks at TRUE `0.000 ns` Setup & Hold TNS** (`0` failing EPs out of `111,055` EPs / `97,878` paths, `0` unrouted nets, routed in `10m00s`, `-place_option 2 -route_option 0`).

### 2.2 Device Utilization (`GW5AST-LV138PG484AC1/I0`) & Submodule Breakdown

- **Logic:** **`95,671 / 138,240` (`70%`)** (`86,003` LUT + `9,668` ALU, `0` SSRAM; CLS `58,125 / 69,120` = `85%`)
- **Registers:** **`32,672 / 139,095` (`24%`)**, **Latches: `0 / 138,240` (`0%`)**, **Unrouted Nets: `0`**
- **BSRAM:** **`234 / 340` (`69%`)** physical PnR blocks (`36` SP, `149` SDPB, `33` SDPX9B, `8` DPB, `8` pROM; `187` logical BSRAMs in `syn_rsc.xml`)
- **Hard DSPs:** **`20 / 298` (`7%`)** (`20× MULTALU27X18`: 16 scalar `mcu_muldiv_dsp` + 4 shared Int/FP `mcu_vpu_128`)
- **Yosys Gate-Level Hygiene (`make synth`):** `130,904 / 138,240` (`94.69%`), `0 $dlatch / 0 $adlatch / 0 $dlatchsr / 0 $div / 0 $mod` — PASS
- **Compressed Bitstream Size:** **`5,238,358 B` (`0x4FEE56`, `5.00 MiB`, `516 KiB` margin before `0x58_0000`)**

| Hierarchy / Submodule (`syn_rsc.xml`) | LUT4 | ALU | Registers | BSRAM (Syn XML) | Hard DSP | Role |
|---|---:|---:|---:|---:|---:|---|
| `u_cpu` (W1-Chimera-MCU v4.3 Core) | `69,979` | `8,104` | `19,174` | `101` | `20` | Dual-Issue RV64IMACB + IEEE-754 VPU + Streamed 2W-UOC Chimera FE |
| ↳ `u_if_stage` (incl. `mcu_icache_32k`) | `3,876` | `290` | `1,844` | `17` | `0` | Dual-fetch IF1/IF2 + 32 KiB L1 I-Cache + dual RVC expander |
| ↳ `u_bpu` | `1,658` | `217` | `861` | `9` | `0` | IF1 Zero-Bubble `2W 512-BTB` + 3-Table `TAGE-Lite` + `64-iBTB` + `8-RAS` |
| ↳ `u_id_rf` | `7,786` | `248` | `890` | `16` | `0` | Dual-Issue Decoder + 16-Bank `512×64b` 4R2W BSRAM GPR File |
| ↳ `u_ex_stage` | `9,781` | `965` | `1,707` | `0` | `16` | **2×** Canonical `mosaic_alu` (`RV64B+Zicond`) + `mosaic_branch_cmp` + 16-DSP MulDiv |
| ↳ `u_lsu_1p5` (incl. `u_tile_l0`) | `12,009` | `1,786` | `4,370` | `32` | `0` | Zero-Overhead EX→MEM `2 KiB` Canonical `mosaic_tile_l0` + Flat STB + Inline `I08` |
| ↳ `u_csr_pmu_trap` | `1,391` | `283` | `1,307` | `0` | `0` | M-mode CSRs (`frm`/`fflags`) + 64-bit PMUs + Guest Preemption |
| ↳ `u_chimera_fe` | `15,031` | `2,707` | `4,595` | `23` | `0` | Pure `R01==0` Streamed FE + Canonical `nano_fe` (`4`B) + 2W `2048`-ent `mcu_bsram_uoc` (`12`B) |
| ↳ `u_vpu_128` | `12,259` | `1,354` | `2,181` | `4` | `4` | `VLEN=128` Int/SIMD + IEEE-754 **FP32/FP16/BF16** Engine (`4` Shared DSPs, FP64 traps) |
| `u_axi_hub` (`tang_axi4_smart_hub`) | `2,970` | `409` | `1,936` | `0` | `0` | Split-Channel `3M × 4S` AXI4 Smart Hub + Registered Slices |
| `u_bram` (`16 KiB` Stage-0 BootROM + RAM) | `9` | `0` | `1` | `8` | `0` | `8× DPB`: Stage-0 BootROM + `.data` (`472 B`) / `.bss` (`7,472 B`) / IRQ Stack |
| `u_xip_cache` (`32 KiB` XIP$ + Prefetcher) | `1,176` | `105` | `588` | `19` | `0` | `32 KiB` 1-cyc XIP Cache + Autonomous Next-Line Stream Prefetcher |
| `u_l2_cache` (`64 KiB` WB L2 + CWF) | `2,178` | `140` | `891` | `34` | `0` | `64 KiB` Write-Back L2 (`L2_LAT=5`, `256b` wide L0 fill + Critical-Word-First) |
| `u_ddr3_subsys` (Real `1 GiB` DDR3 EMIF) | `3,099` | `190` | `6,826` | `16` | `0` | Gowin DDR3 PHY + Glitch-Free Async CDC (`20.833 <-> 78.125 MHz`) |
| Peripherals (`usb_cdc`, `console`, `st7735s`, `spi_flash`, `gpio`, `ws2812`) | `5,288` | `294` | `2,920` | `9` | `0` | USB 1.1 FS CDC, UART (`115200`, `-0.086%`), AXI4 LCD DMA, W25Q64, LEDs |

### 2.3 Permanent Non-Overlapping `Winbond W25Q64` (`8 MiB`) Flash Map

| Flash Offset | Size | XIP Address | Contents & Verification |
|---|---:|---|---|
| `0x00_0000 .. 0x4F_EE56` | `5,238,358 B` (`5.00 MiB`) | — | Compressed Gowin `GW5AST-138B` `.fs` bitstream (`516 KiB` clear gap to `0x58_0000`) |
| `0x58_0000 .. 0x58_05D2` | `1,490 B` | `0x2058_0000` | Signed `CHM5` W3C Wasm 3D payload (`CRC-32C = 0x941CD669`) |
| `0x60_0000 .. 0x63_FF90` | `262,032 B` (`255.9 KiB`) | `0x2060_0000` | `64 B` `MRV4` header + Castagnoli CRC-32C (`0x6D350E9A`) + XIP Main Firmware (entry `0x2060_0040`) |

---

## 3. Live Physical Silicon Benchmark Results (`20.833 MHz`, Real `1 GiB` DDR3)

All numbers below were captured verbatim over single-fd BL616 UART from autonomous cold-booted Tang Console 138K physical silicon ([`results/evidence/uart_live_silicon.log`](../results/evidence/uart_live_silicon.log), `DDR3_REAL=1 CALIB=1`, `XIP_BOOT=1 XIP_CRC_OK=1`), exported to [`results/csv/`](../results/csv/), and plotted directly into [`results/charts/`](../results/charts/).

### 3.1 Chart 1 — Standard CoreMark 1.0 & Dhrystone 2.2 (Multi-ISA & W1-MCU Comparison)

![Chart 1: 4-Way CoreMark 1.0 & Dhrystone 2.2](../results/charts/chart1_coremark_dhrystone_4way.svg)

Source CSV: [`results/csv/coremark_dhrystone_4way.csv`](../results/csv/coremark_dhrystone_4way.csv) (`L0=ON`, `L2=ON`, `L2_LAT_CYC=5`, Bit-Exact vs Spike & Node.js V8; 1 untimed warm-up pass followed by timed steady-state execution with exact `minstret` & `mcycle`).

| Benchmark (Golden Sig) | Engine | Compile Cycles | Exec Cycles | `minstret` | IPC | Score/MHz | Speedup vs `wasm3` | BPU Acc% | UOC Hit% | Heap Peak | Status |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|
| **CoreMark 1.0** (`0xE9F5E7141FD78E3A`) | **W1 Native (`RV64IMACB+Zicond -O3`)** | `0` | `1,170,148` | `1,323,641` | **`1.131`** | **`4.272` CM/MHz** | `45.93×` | `95.80%` | — | `0 B` | **PASS** |
| **CoreMark 1.0** (`0xE9F5E7141FD78E3A`) | **Baseline Native (`RV64IMAC -O2`)** | `0` | `1,474,862` | `1,653,587` | **`1.121`** | **`3.390` CM/MHz** | `36.44×` | `97.12%` | — | `0 B` | **PASS** |
| **CoreMark 1.0** (`0xE9F5E7141FD78E3A`) | **Chimera-Nano HW Thumb-2 (`R01==0`)** | `0` | `1,127,069` | `452,081` | `0.401` | **`0.887` CM/MHz** | **`9.54×`** | `96.85%` | **`98.24%`** | `0 B` | **PASS** |
| **CoreMark 1.0** (`0xE9F5E7141FD78E3A`) | **Chimera-Nano HW Wasm (`R01==0`)** | `852,331` | `1,832,894` | `880,555` | `0.480` | **`0.545` CM/MHz** | **`5.86×`** | `97.76%` | **`98.15%`** | `0 B` | **PASS** |
| **CoreMark 1.0** (`0xE9F5E7141FD78E3A`) | **Upstream `wasm3` (MIT)** | `8,114,741` | `10,747,868` | `8,685,202` | `0.808` | `0.093` CM/MHz | `1.00×` | `90.42%` | — | `181,584 B` | **PASS** |
| **Dhrystone 2.2** (`0x6B705F33111484FF`) | **W1 Native (`RV64IMACB+Zicond -O3`)** | `0` | `304,030` | `293,691` | **`0.965`** | **`1.123` DMIPS/MHz** | `51.91×` | `99.96%` | — | `0 B` | **PASS** |
| **Dhrystone 2.2** (`0x6B705F33111484FF`) | **Baseline Native (`RV64IMAC -O2`)** | `0` | `314,086` | `294,891` | **`0.938`** | **`1.087` DMIPS/MHz** | `50.25×` | `99.93%` | — | `0 B` | **PASS** |
| **Dhrystone 2.2** (`0x6B705F33111484FF`) | **Chimera-Nano HW Wasm (`R01==0`)** | `417,493` | `614,027` | `293,294` | `0.477` | **`0.185` DMIPS/MHz** | **`8.57×`** | `97.87%` | **`98.28%`** | `0 B` | **PASS** |
| **Dhrystone 2.2** (`0x6B705F33111484FF`) | **Chimera-Nano HW Thumb-2 (`R01==0`)** | `0` | `735,504` | `308,067` | `0.418` | **`0.154` DMIPS/MHz** | **`7.15×`** | `95.93%` | **`99.63%`** | `0 B` | **PASS** |
| **Dhrystone 2.2** (`0x6B705F33111484FF`) | **Upstream `wasm3` (MIT)** | `3,756,653` | `5,261,023` | `3,765,101` | `0.715` | `0.021` DMIPS/MHz | `1.00×` | `90.56%` | — | `122,320 B` | **PASS** |

*Methodology & Honesty Note:* Native CoreMark runs 5 steady-state iterations (`5,000,000 / exec_cyc` CoreMark/MHz, EEMBC-legal flags on unmodified upstream `tests/benchmarks/vendor/coremark/*.c`), and native Dhrystone runs 600 steady-state runs (`600 / 1757 × 1e6 / exec_cyc` DMIPS/MHz, unmodified `dhrystone.c`). Including compilation/load overhead, Chimera-Nano HW Wasm completes end-to-end CoreMark in `2.69M` total cycles vs `18.86M` for `wasm3` (**`7.02×`** total speedup) and Dhrystone in `1.03M` vs `9.02M` (**`8.74×`** total speedup) with **zero dynamic heap allocation** (`0 B` vs `181.6 KiB`).

---

### 3.2 Chart 2 — Native RV64IMAC `2 KiB` Canonical `mosaic_tile_l0` Ablation (`L0=ON` vs `L0=OFF`)

![Chart 2: Native L0 ON vs OFF Ablation](../results/charts/chart2_native_l0_on_off.svg)

Source CSV: [`results/csv/native_l0_ablation.csv`](../results/csv/native_l0_ablation.csv) (holding `64 KiB` L2 @ `L2_LAT_CYC = 5` constant on `-O2` `RV64IMAC`).

| Benchmark | `L0_ON` (`2 KiB`) Cycles | `L0_OFF` Cycles | L0 Speedup | L0 Hit Rate | L2 Hit Traffic Reduction | Status |
|---|---:|---:|---:|---:|---:|---|
| **CoreMark 1.0** | `1,474,862` (`3.390` CM/MHz) | `4,377,311` (`1.142` CM/MHz) | **`2.968×` (+196.8%)** | **`99.81%`** (`269,867` hits / `506` miss) | **`-78.8%`** (`71,104` vs `334,732`) | **PASS** |
| **Dhrystone 2.2** | `314,086` (`1.087` DMIPS/MHz) | `710,163` (`0.480` DMIPS/MHz) | **`2.261×` (+126.1%)** | **`98.38%`** (`37,782` hits / `621` miss) | **`-52.6%`** (`33,032` vs `69,616`) | **PASS** |

---

### 3.3 Chart 3 — Multi-ISA Cross-Workload Comparison (Native RV64 vs Chimera Wasm vs Chimera Thumb-2 vs `wasm3`)

![Chart 3: Multi-ISA Cross-Workload Matrix](../results/charts/chart3_multi_isa_wasm_thumb2_native.svg)

Source CSV: [`results/csv/multi_isa_wasm_thumb2_native.csv`](../results/csv/multi_isa_wasm_thumb2_native.csv).

| Workload | Native RV64 (cyc) | Chimera HW Wasm (cyc) | Chimera HW Thumb-2 (cyc) | `wasm3` MIT (cyc) | Golden Result / CRC |
|---|---:|---:|---:|---:|---|
| **CoreMark 1.0** (per 1 iter) | `294,972` (`-O2`, 5 iters = `1,474,862`) / `234,030` (`-O3`) | **`1,832,894`** (`6.21×` vs `-O2`) | **`1,127,069`** (`3.82×` vs `-O2`) | `10,747,868` (`36.44×`) | `0xE9F5E7141FD78E3A` |
| **Dhrystone 2.2** (per 200 runs) | `104,695` (`-O2`, 600 runs = `314,086`) / `101,343` (`-O3`) | **`614,027`** (`5.87×` vs `-O2`) | **`735,504`** (`7.03×` vs `-O2`) | `5,261,023` (`50.25×`) | `0x6B705F33111484FF` |
| **3D Cube Render** | `316,592` (`65 FPS`) | **`979,052`** (`21 FPS`, **`8.08×`** vs `wasm3`) | — | `7,909,202` (`2.6 FPS`) | `0xEBC79F04` (`4386 px`) |
| **VLEN=128 SIMD Vec** | `167,040` (RVV) / `42,444` (sca) | `532,465` (`v128`, **`2.48×`** vs `wasm3`) / `174,370` (sca) | — | `1,319,336` | `0x0D0588FC` |
| **W3C Sieve + CRC** | — | **`429,112`** (**`5.63×`** faster) | — | `2,417,656` | `0xAF27F089` |
| **W3C Int MatMul** | — | **`185,314`** (**`6.47×`** faster) | — | `1,199,194` | `0xE12803B8` |
| **Thumb-2 `fib25`** | `2,665` | — | **`3,289`** (**`1.23×`** of native!) | — | `0x00012511` |
| **Thumb-2 `dot64`** | `1,300` | — | **`2,931`** (`2.26×`) | — | `0x001A93E0` |
| **Thumb-2 `crc32c`** | `16,800` | — | **`35,984`** (`2.14×`) | — | `0x0D505D78` |
| **Thumb-2 `bsort32`** | `4,980` | — | **`13,186`** (`2.65×`) | — | `0x00004713` |

*Honest VPU Throughput Note:* In `v4.3`, `mcu_vpu_128.sv` trades raw integer SIMD width (4 shared `MULTALU27X18` DSPs, 2-beat 64-bit ALU/shifter, 4-beat permute) to integrate a complete hardware IEEE-754 **`FP32 / FP16 / BF16`** engine inside `70%` GW5AST-138 logic while native dual-issue scalar `RV64IMACB` runs at `IPC > 1.1`. On real 128-bit FP32/FP16/BF16 vector math (`vputest` 6/6 PASS), hardware VPU delivers native IEEE-754 single-rounding FMA and 8-lane FP16/BF16 execution with `0` extra DSPs!

---

### 3.4 Chart 4 — 3-Tier Memory Hierarchy Stress Suite (`cachebench`, `512 B .. 1 MiB`)

![Chart 4: 3-Tier Memory Hierarchy Stress Sweep](../results/charts/chart4_cache_hierarchy_stress.svg)

Source CSV: [`results/csv/cache_stress_sweep.csv`](../results/csv/cache_stress_sweep.csv) (`L2_LAT_CYC = 5`, plus `L2_LAT_CYC = 0` ablation).

- **Pointer-Chasing Latency Knees (cycles / dependent 64B-line load — Strict Zero-Overhead Hierarchy!):**
  - **`512 B .. 2 KiB` (`T3 L0=ON + L2=ON` & `T1 L0=ON`):** **`1.12 cyc/op`** (`16,384` L0 hits, `1` cold miss) — **16.5× faster than raw DDR3 (`18.46 cyc/op`) and `10.8×` faster than L2 (`12.12 cyc/op`)!**
  - **`3 KiB .. 64 KiB` (`T2 L0=OFF + L2=ON` & `T3 L0=ON + L2=ON`):** **`12.12 – 12.13 cyc/op`** on BOTH `T2` and `T3` (**`0.00 cyc/op` L0 miss penalty**, eliminating v4.2's `+1.88 cyc/op` overhead!), while `T1` (`18.46–20.00`) identically matches `T0` (`18.46–20.00`)!
  - **`128 KiB .. 1 MiB` (Real `1 GiB` DDR3 Spill with L2 Critical-Word-First):** `T0` & `T1` = **`20.00 cyc/op`**, `T2` & `T3` = **`21.33 cyc/op`** (**`0.00 cyc/op` L0 overhead vs `T2`!**).
  - **`L2_LAT_CYC = 0` Zero-Wait-L2 Ablation:** `T3` strictly beats `T2` across **every** working set (`2 KiB`: **`1.26`** vs `8.13`; `16 KiB`: **`8.07`** vs `8.42`; `256 KiB`: **`24.15`** vs `24.86`)!
- **Compute Cache-Stress Kernels (`L2_LAT_CYC = 5` — `T3` Wins Every Workload!):**
  - **`stencil2d` (`1 KiB`):** `T0 = 593,794` (`94.67`) -> `T2 = 355,951` (`56.75`) -> `T1 = 85,100` (`13.56`) -> **`T3 = 82,427 cyc` (`13.14 cyc/op`, `7.20×` vs DDR3, `4.32×` vs L2-only!)**
  - **`stream64` (`16 KiB`):** `T0 = 124,404` (`30.37`) -> `T1 = 115,868` (`28.28`) -> `T2 = 80,615` (`19.68`) -> **`T3 = 74,420 cyc` (`18.16 cyc/op`, `1.67×` vs DDR3!)**
  - **`hot_lut` (`1.5 KiB`):** `T0 = 640,026` (`78.12`) -> `T2 = 536,746` (`65.52`) -> `T1 = 427,861` (`52.22`) -> **`T3 = 411,654 cyc` (`50.25 cyc/op`, `1.55×` vs DDR3!)**
- **3D Cube 4-Combo Live Hierarchy (`l0bench`, `0xEBC79F04` V8-Exact):** `T0 = 1,382,834` (`1.00×`) -> `T2 = 1,162,671` (`1.18×`) -> `T1 = 1,029,076` (`1.34×`) -> **`T3 = 964,213 cyc` (`1.43×`)**.

---

### 3.5 Chart 5 — Unmodified Upstream `FreeRTOS-Kernel` (MIT) Real-Time Determinism (`rtbench`)

![Chart 5: Unmodified FreeRTOS-Kernel Real-Time Determinism](../results/charts/chart5_freertos_realtime_jitter.svg)

Source CSV: [`results/csv/freertos_realtime_bench.csv`](../results/csv/freertos_realtime_bench.csv) (`1 kHz` exact `20,833`-cycle CLINT `MTIME`/`MTIMECMP` tick at `20.833 MHz`).

| Real-Time Metric | Samples | Min (cyc / µs) | Avg (cyc / µs) | p95 (cyc / µs) | p99 (cyc / µs) | Max (cyc / µs) | Notes |
|---|---:|---:|---:|---:|---:|---:|---|
| **1 kHz Tick ISR Jitter (Idle)** | `256` | `233` / `11.18` | **`242` / `11.62`** | `251` / `12.05` | `253` / `12.14` | **`266` / `12.77`** | Tight 33-cycle max spread |
| **1 kHz Tick ISR Jitter (Wasm Load)** | `128` | `232` / `11.14` | **`264` / `12.67`** | `316` / `15.17` | `391` / `18.77` | **`405` / `19.44`** | `49` live HW mid-Wasm preemptions |
| **1 kHz Tick ISR Jitter (Thumb-2 Load)** | `84` | `231` / `11.09` | **`268` / `12.86`** | `424` / `20.35` | `849` / `40.75` | **`849` / `40.75`** | `71` HW mid-Thumb-2 preemptions |
| **`xSemaphoreGiveFromISR` Wakeup** | `64` | `555` / `26.64` | `777` / `37.30` | `675` / `32.40` | `10,837` / `520.18` | `10,837` / `520.18` | Tail reflects cold XIP I$ refill |
| **`taskYIELD` Context Switch** | `512` | `515` / `24.72` | **`515` / `24.72`** | `515` / `24.72` | `515` / `24.72` | **`515` / `24.72`** | **Zero variance (`0 cyc` spread!)** |
| **`xQueueSend` + `xQueueReceive`** | `256` | `315` / `15.12` | `384` / `18.43` | `326` / `15.65` | `2,268` / `108.86` | `6,087` / `292.18` | Unmodified FreeRTOS `queue.c` |
| **Mutex Take + Give** | `256` | `313` / `15.02` | `343` / `16.46` | `313` / `15.02` | `2,230` / `107.04` | `3,561` / `170.93` | Unmodified FreeRTOS mutex |
| **Mutex Priority Inheritance** | `1` | `8,441` / `405.17` | `8,441` / `405.17` | `8,441` / `405.17` | `8,441` / `405.17` | `8,441` / `405.17` | Priority boosted to `5` verified |

---

### 3.6 Chart 6 — Symmetric 6×3 Security Matrix (`showdown`) & Ultimate GBA Wasm Emulator (`gbabench`)

![Chart 6: Security Matrix and GBA Wasm Stress Summary](../results/charts/chart6_security_and_gba_summary.svg)

Source CSVs: [`results/csv/security_injection_matrix.csv`](../results/csv/security_injection_matrix.csv) & [`results/csv/gba_wasm_ultimate_stress.csv`](../results/csv/gba_wasm_ultimate_stress.csv).

#### Symmetric 6-Attack × 3-Engine Security & Injection Matrix (`FreeRTOS Alive = 100%`)

| Attack Vector | Native `RV64IMAC` | Upstream `wasm3` (MIT) | Chimera-Nano HW (`R01 == 0`) |
|---|---|---|---|
| **1. `OOB-STORE` (`off=0x10000`)** | **BREACHED** (`8 B` canary corrupt, `1,862 cyc`) | `SW_TRAPPED` (`0 B`, `17,565 cyc`) | **`HW_CONTAINED`** (`mcause=20` `I08`, `0 B`, `5,576 cyc`) |
| **2. `64-bit WRAPAROUND`** | **BREACHED** (`8 B` pre-canary corrupt, `664 cyc`) | `SW_TRAPPED` (`0 B`, `513 cyc`) | **`HW_CONTAINED`** (`mcause=20` `I08`, `0 B`, `2,655 cyc`) |
| **3. `DOS-INFINITE-LOOP`** | `HUNG_WDT_KILLED` (RTOS 250 ms kill, `5.21M cyc`) | `HUNG_WDT_KILLED` (RTOS 250 ms kill, `5.19M cyc`) | **`HW_CONTAINED`** (`mcause=26` `I16` WDT, **`5,096 cyc`, `1,019×` faster!**) |
| **4. `INJECT-CALL-INDIRECT` (`W^X` / CFI)** | **BREACHED** (R/W shellcode executed, `514 cyc`) | `SW_TRAPPED` (`0 B`, `14,748 cyc`) | **`HW_CONTAINED`** (`mcause=23` HW CFI, `0 B`, `9,912 cyc`) |
| **5. `INJECT-MALFORMED-BYTECODE`** | `CPU_FAULT` (`mcause=2`, no sandbox, `477 cyc`) | `SW_REJECTED` (`251,439 cyc`) | **`HW_CONTAINED`** (`mcause=21`, `0 B`, **`3,180 cyc`, `79.1×` faster**) |
| **6. `R16` Pack Tamper & L0 Cross-Domain** | `NO_HW_GATE` | `SW_ONLY` (no HW R16/L0 scrub) | **`HW_CONTAINED`** (`fault=17` fail-closed + `0` stale L0 hits + HW scrub) |

#### Ultimate Wasm Stress Test — Real Game Boy Advance Emulator (`gba_emu.wasm`, `11.6 KiB`)

| Community ROM (`jsmolka/gba-tests`) | Engine | Emulated Insns | GBA `r7` Pass Reg | Framebuffer CRC-32C (vs V8) | Exec Cycles (Cyc/Frame) | Emulated IPS | UOC Hit% | Canary Corrupt | Verdict |
|---|---|---:|---:|---|---:|---:|---:|---:|---|
| **`thumb.gba`** | **`wasm3` (MIT)** | — | — | — | — | — | — | — | **`N/A — Too slow for real-time SW Wasm emulation`** |
| **`thumb.gba`** | **Chimera-Nano HW Wasm** | **`11,196 / 11,196`** | **`0` (ALL PASS)** | **`0x7CB92381`** (EXACT V8!) | `28,556,949` (`14.28M`) | **`8,167 IPS`** | **`97.62%`** | **`0 B`** | **PASS** |
| **`hello.gba`** | **Chimera-Nano HW Wasm** | **`9,677 / 9,677`** | **`0` (ALL PASS)** | **`0x9FBB1937`** (EXACT V8!) | `27,275,119` (`13.64M`) | **`7,391 IPS`** | **`97.69%`** | **`0 B`** | **PASS** |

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

- **Verilator `-Wall` Lint (`make lint`):** `0` warnings across all 48 modules (both base and `-DSIM_EXT_USB_CLK -DTANG138K_ENABLE_DDR3_PINS`).
- **DDR3 Dual-Async-Clock CDC (`make sim-ddr3-cdc`):** `5 PASS, 0 FAIL` (`20.833 MHz <-> 78.125 MHz`).
- **Full 9-Phase Full-SoC Co-Sim (`make sim`):** **`44 PASS, 0 FAIL`** (Stage-0 XIP BootROM, honest `MISA=0x8000000000001107`, **`vputest 6/6 PASS`** including IEEE-754 single-rounding FP32 FMA + masked sNaN `NV=0` + FP16 + BF16 + FP64 trap, 3D Cube/Octa V8 exact, V128, Thumb-2 hot-swap, ST7735S Green-Tab offset + `0` clipped HUD pixels + bit-exact DMA wire CRCs, USB 1.1 FS CDC-ACM, `cmbench`, 4-combo `cachebench`, `rtbench`, 6×3 `showdown`, `thumb.gba` + `hello.gba` V8 exact, WS2812B 48.00 ns/cyc NZR timing & PMOD1) + `uart_bridge.py --parse-log` **`[PARSE PASS]`** + `test_parser_negctrl.py` **`5/5 PASS`**.
- **Yosys Gate-Level Hygiene (`make synth`):** `130,904 / 138,240` (`94.69%`), `0 $dlatch / 0 $adlatch / 0 $dlatchsr / 0 $div / 0 $mod`.
- **Governance:** `R01 == 0` (`R01_LOCAL_RTL_HITS=0`, `14 Chimera RTL files clean`), strictly scoped to `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/`.
- **Permanent Hardware Persistence:** Triple-region `Winbond W25Q64` burn + readback verify (`0x000000`, `0x580000`, `0x600000`) + autonomous cold-boot verified over BL616 UART (`[COLLECT] STRICT PER-ENGINE VALIDATION: ALL PASS!`, `DDR3_REAL=1 CALIB=1`, `XIP_BOOT=1 XIP_CRC_OK=1`, `CLK_HZ=20833333`).
