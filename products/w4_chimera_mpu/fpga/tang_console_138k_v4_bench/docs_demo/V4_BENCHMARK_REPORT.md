# Tang Console 138K Mini Mosaic RV v4.5 (Wave B Zero-Dark-Silicon) — Live Physical Silicon Benchmark & Stress Report

**Platform:** Sipeed Tang Console 138K (`GW5AST-LV138PG484AC1/I0`, `GW5AST-138B`, JTAG IDCODE `0x1081b`)  
**Physical Memory:** Real `1 GiB` `2× H5TQ4G63EFR-RDC` 32-bit DDR3 (`DDR3_REAL=1`, `CALIB=1`) + `Winbond W25Q64` `8 MiB` SPI Flash (`JEDEC=0xEF4017`)  
**Architecture:** W1.5-Chimera-MCU v4.5 **Zero-Dark-Silicon Dual-Issue Shared-Backend** `RV64IMACBF + Zfh + Zfbfmin + Zicond + Zicsr/Zifencei/Zicntr` (**2×** unmodified canonical `mosaic_alu`, **1×** canonical `mosaic_branch_cmp`, **1×** shared canonical `mosaic_decoder`, **Hybrid `2+2 KiB` unmodified canonical `mosaic_tile_l0` (`ENABLE_DTCM_MODE=1`, `2 KiB` 2W L0 + `2 KiB` 0-miss Hard-RT DTCM)**, **shared Native+Guest 9-BSRAM `u_bpu`**, **unlocked Guest Pipe-1 + 4R2W LVT BSRAM RF**) + **Disaggregated Dual-Lane IEEE-754 VPU/FPU (`8× MULTALU27X18` DSPs, `2× FP32 FMA/cyc` + `FLW/Int+FP` overlap, Independent `32×64b` NaN-Boxed FPR + 32-bit In-Order FP Scoreboard + Shared Non-Blocking SRT-4 `FDIV/FSQRT`, honest `MISA=0x8000000000001127`, `vputest 10/10 PASS`)** + **Zero-Dark-Silicon Power Gating (`u_icg_warm_root` + `u_icg_vpu_fp` + SRAM Sleep)** + Pure `R01 == 0` **2-Way `2048`-Entry Paired `Chimera-DµC` (`20` BSRAMs)** & 2-Wide Streamed Chimera-Nano Frontend + Split-Channel `SoC_IPs` AXI4 Smart Hub + `32 KiB` Hardware XIP Cache & Next-Line Prefetcher + `32 KiB` L1 I-Cache + `64 KiB` WB L2 (Critical-Word-First)  
**Core Clock:** `10.000000 MHz` exact (`PLL Fvco = 1250 MHz`, `ODIV0 = 125`, `100.000 ns` exact period) — **5/5 Clocks TRUE `0.000 ns` Setup & Hold TNS**  
**RTOS:** Unmodified Upstream `FreeRTOS-Kernel` (MIT, commit `c47de1b5fa835d94dca33d393ff0cd9a24fa4945`, `1.5 MiB` DDR3 Heap, `64 KiB` DDR3 Compute Stack)  
**Architecture Specs & Diagrams:** See [`docs/arch/README.md`](../docs/arch/README.md) (4 normative specs + 4 ISSCC/HotChips dark-mode SVG diagrams).

---

## 1. Executive Summary & v4.5 Wave B Architectural Breakthroughs

Mini Mosaic RV **v4.5 (Wave B: Phase P2 + Phase P3)** completes the **W1.5-Chimera-MCU Mid-Performance IoT MCU Zero-Dark-Silicon Polish** on top of verified Wave A (`af1078d8`, Phases P0+P1), eliminating the remaining dark silicon gaps **D3 (guest load-use stall)**, **D4 (idle vector FP silicon during scalar workloads)**, and **D5 (always-on dark power + missing Hard-RT DTCM)** strictly inside the deterministic In-Order W1.5 pipeline (**ZERO OoO, ZERO ROB, ZERO register renaming**, 100% unmodified canonical `rtl/core/` IPs, and **5/5 clocks TRUE `0.000 ns` Setup & Hold TNS** on real physical `GW5AST-138B` silicon):

1. **Phase P2A (Eliminate D4) — Disaggregated Dual-Lane IEEE-754 VPU/FPU + Architectural Scalar FPU Shell (`RV64F + Zfh + Zfbfmin` + Wasm `f32.*`):**
   - Upgrades `mcu_vpu_128.sv` into a dual-mode disaggregated execution cluster built from **2× independent IEEE-754 `mcu_fp_lane.sv`** (`8× MULTALU27X18` DSPs total — only `24 / 298 = 9%` SoC DSPs!) plus **1× shared non-blocking SRT-4 `mcu_fp_divsqrt.sv`**, strictly following canonical `rtl/core/mosaic_fpu.sv`, `mosaic_fpu_numeric.svh`, and `mosaic_vec_fp.sv` (single-rounding FMA, exact IEEE-754 rounding for all 5 `frm` modes, canonical NaN-boxing, exact sticky `fflags`, `mstatus.FS/VS/SD`).
   - **Vector Lockstep Mode (`RVV 1.0` / Wasm `v128`):** Lane 0 + Lane 1 execute in 64-bit/beat SIMD lockstep (`2× FP32` or `4× FP16/BF16` per cycle); vector `SEW=64` FP64 cleanly traps `mcause=2` (`VEC_FP64_MODE=0`).
   - **Scalar Disaggregated Mode (`RV64F + Zfh + Zfbfmin`):** Pipe-0 and Pipe-1 dispatch independent scalar FP ops concurrently onto Lane 0 and Lane 1 (**`2× FP32 FMA/cyc = 4 FLOP/cyc`**) OR overlap `FLW/FSW/Int/Branch` on Pipe-0 with scalar FP on Pipe-1, governed purely by a **32-bit in-order FP scoreboard (`fp_busy_mask[31:0]`)** and independent `32×64b` NaN-boxed architectural FPR (`mcu_fpr_rf.sv`) — ZERO FPR/VRF clobber on seamless Scalar ↔ Vector mode switch!
   - **Live Physical Silicon Verification (`vputest 10/10 PASS` + `[FPUTEST_BENCH]`):**
     - Honest `MISA = 0x8000000000001127` (`F=1`, `B=1`, `V=0`).
     - **`f1..f10` ALL PASS:** `f1_vmerge`, `f2_mask_bus`, `f3_vstart`, `f4_vill`, `f5_vfp32_fma`, `f6_vfp16`, **`f7_scalar_f`** (IEEE-754 `FMADD.S`, `FADD/FSUB/FMUL/FDIV/FSQRT`, `FCVT`, `FEQ/FLT/FLE`, `FMIN/FMAX`, `FSGNJ`, `FCLASS`, NaN-boxing, `frm`, `fflags`, `mstatus.FS=Off` trap `mcause=2`), **`f8_zfh_bf16`** (`Zfh` FP16 + `Zfbfmin` BF16), **`f9_disagg_fp`** (dual-lane `2× FP32 FMA` + `FLW+FMADD` overlap + Scalar↔Vector non-clobber), and **`f10_wasm_f32`** (generic `R01==0` W3C Wasm `f32.*` HW path!).
     - Measured on live silicon: **`3.68×` disaggregated dual-lane speedup** (`dep32_cyc=140` vs `dual32_cyc=38`, `fp_dual2=20`, `fp_dual_mix=5`, `nb_div_cyc=49`), **`31.4×–31.9×` 64-tap FP32 FIR filter speedup** over soft-float (`107,118–108,760` vs **`3,407` cyc**), and W3C Wasm `f32.*` in `6,953` cyc (warm, bit-exact `0x40EB78B4`).
2. **Phase P2B (Eliminate D3) — Tightened Guest Load-Use Bypass (`np_id_lu_c`) + Retired Dead Legacy Guest Glue:**
   - Tightened `np_id_lu_c` in `mcu_id_rf_stage.sv` for zero-cycle `mem_ld_fin_i` bypass on pure Guest Pipe-0 ALU and Guest Store-Data while keeping EX-stage `I08` bounds check, `u_br_cmp`, and FE NZCV timing paths 100% severed.
   - Retired unreachable legacy slow-path guest states (`FE_PP_SEQ`, `FE_CALL_SETUP`, `FE_BR_TBL`, normal `FE_GCALL_RD`, dead `FE_TOS_RD` cases) in `mcu_chimera_fe.sv` (`-296` lines) and unified mutually-exclusive LSU/VPU/CORE_EXEC barrel shifters to hold total SoC logic cleanly at **`73%`** (`100,767` LUT+ALU) even with full Dual-Lane FP + Scalar FPU + Hybrid DTCM!
3. **Phase P3 (Eliminate D5) — Hybrid Canonical `mosaic_tile_l0` (`2+2 KiB` L0/DTCM), Zero-Dark-Silicon Power Gating & 55 nm `ICsprout55` PPA:**
   - Enabled native `ENABLE_DTCM_MODE = 1` on unmodified canonical `rtl/core/mosaic_tile_l0.sv` (`SETS=16, WAYS=4, DTCM_WAYS=2`, `NUM_BANKS=2`): runtime `L0_CTRL[2]` partitions the `4 KiB` core-internal SRAM into **`2 KiB` 2-way L0 Cache + `2 KiB` 1-cycle zero-miss Hard-RT DTCM** mapped at `0x4003_F000`.
   - Live silicon `[L0BENCH DTCM]` proves **`256/256` DTCM hits and `0` DTCM misses** while simultaneously thrashing `256` Way-0 cache misses (`pwr_on=1 pwr_off=0 cyc_256w=2094 data_ok=1 PASS`), alongside `[L0BENCH ISOLATION] dom1_hit=32 xdom_stale_hits=0 auto_inv=1 scrubs=3 PASS`!
   - Zero-Dark-Silicon Power Gating exposed via `CSR_MCU_PWR_STAT` (`0x7DF`, `PWR_STAT` in `stats`), `CSR_FP_OPS64` (`0x7E0`), and `CSR_FP_DUAL64` (`0x7E1`): `u_icg_warm_root` (`WARM_CLKEN=0` in native mode), `u_icg_vpu_fp` (`VPU_FP_CLKEN` gated when `mstatus.FS == Off && mstatus.VS == Off`), and `SRAM_SLEEP=1` gating Chimera-DµC + internal guest SRAMs.
   - **55 nm `ICsprout55_9TSVT` Stdcell PPA Snapshot** (`results/evidence/w15_55nm_ppa.json`, synthesized on frozen `mcu_core_top` v4.5 with `-DSYNTH_ICSPROUT55`): **`555.04 kGE`** (`0.7993 mm²` stdcell area, `332,178` stdcells, `16,315` FFs, **`2` hard `CKGTX2_9TSVT` ICG cells**, `101` abstract `$mem_v2` SRAM macros, `0` latches/`$div`/`$mod`).

### 1.1 Wave A (`af1078d8` @ `12.500 MHz`) vs Wave B (`v4.5` @ `10.000 MHz`) Live Physical Silicon Delta

| Benchmark / Feature | Wave A (`af1078d8` @ `12.500 MHz`) | Wave B (`v4.5` @ `10.000 MHz`) | Wave B Engineering Result |
|---|---:|---:|---|
| **CoreMark Native `-O3` (`RV64IMACB+Zicond`)** | `4.263 CM/MHz` (`1,172,798` cyc) | **`4.283 CM/MHz`** (**`1,167,401` cyc**) | **`+0.5%` faster** (IPC `1.126`, beats `>= 4.25` floor!) |
| **CoreMark Native `-O2 L0=ON`** | `3.389 CM/MHz` (`1,474,990` cyc) | **`3.393 CM/MHz`** (**`1,473,452` cyc**) | **`+0.1%` faster** (`2.971×` vs L0=OFF, beats `>= 3.35`!) |
| **Dhrystone Native `-O3` / `-O2 L0=ON`** | `1.118` / `1.082 DMIPS/MHz` | **`1.118` / `1.084 DMIPS/MHz`** | **Preserved / improved** (`2.252×` L0 speedup!) |
| **CoreMark Chimera HW Wasm (`R01==0`)** | `0.866 CM/MHz` (`1,153,544` cyc) | **`0.849 CM/MHz`** (`1,177,720` cyc) | **`10.59×` exec / `10.10×` total** vs `wasm3` (`99.05%` UOC)* |
| **CoreMark Chimera HW Thumb-2 (`R01==0`)** | `1.230 CM/MHz` (`812,996` cyc) | **`1.181 CM/MHz`** (`846,652` cyc) | **`14.76×`** vs `wasm3` (`98.37%` UOC)* |
| **Dhrystone Chimera HW Wasm / Thumb-2** | `0.259` / `0.215 DMIPS/MHz` | **`0.259` / `0.209 DMIPS/MHz`** | **`13.63×` / `11.00×`** vs `wasm3` |
| **Disaggregated Dual-Lane Scalar FP (`RV64F+Zfh`)** | *Not implemented (VPU-only)* | **`3.68×` Dual-Lane · `31.4×–31.9×` FIR** | **NEW (`vputest 10/10 PASS`, `MISA=...1127`, `8` DSPs)** |
| **W3C Wasm `f32.*` HW Path (`R01==0`)** | *Not implemented* | **`6,953` cyc warm (`0x40EB78B4`)** | **NEW (zero guest FP opcodes in RTL!)** |
| **Hybrid Canonical `mosaic_tile_l0` DTCM** | `2 KiB` L0 cache only (`DTCM=0`) | **`2+2 KiB` L0 + DTCM (`0` miss / `256` hits)** | **NEW (unmodified `mosaic_tile_l0`, `L0_CTRL[2]`)** |
| **Zero-Dark-Silicon Power Gating (`0x7DF`)** | `u_icg_warm_root` only | **`u_icg_warm_root` + `u_icg_vpu_fp` + SRAM Sleep** | **NEW (`2× CKGTX2_9TSVT` in 55 nm, `555.04 kGE`)** |
| **3D Cube HW Wasm (`0xEBC79F04`, `bench` / `T3`)** | `619,520` / `562,433` cyc | **`635,737` / `585,152` cyc** | **`14.5×`** vs `wasm3` (`9.22M`), **`30.0×`** vs SW* |
| **GBA `thumb.gba` (`0x7CB92381`, `r7=0`)** | `19,235,409` cyc (`98.56%` UOC) | **`19,810,103` cyc** (`98.59%` UOC, `98.10%` BPU) | **V8 BIT-EXACT PASS** (`11,196/11,196`, `0 B` corrupt)* |
| **GBA `hello.gba` (`0x9FBB1937`, `r7=0`)** | `17,809,550` cyc (`98.71%` UOC) | **`18,401,217` cyc** (`98.71%` UOC, `98.26%` BPU) | **V8 BIT-EXACT PASS** (`9,677/9,677`, `0 B` corrupt)* |
| **`cachebench` `T3` (`<=2K` / `3–64K` / `128K–1M`)** | `1.12` / `12.12` / `17.14` cyc/op | **`1.25` / `12.12` / `16.17` cyc/op** | **`T3 == T2` (`0.00 cyc/op` L0 miss penalty; `-1c` DDR3!)** |

*\*Clock-Rate Tick Density Note:* Because FreeRTOS runs at a fixed wall-clock `1,000 Hz` CLINT timer tick (`10,000` cycles/tick at `10.000 MHz` vs `12,500` cycles/tick at `12.500 MHz`), preempted FreeRTOS guest benchmarks (`cmbench` guest rows, `gbabench`) receive **+25% more 1 kHz timer ISR preemptions per million cycles** at `10.000 MHz` (`+19` ISRs during Thumb-2 CoreMark = `+33K` cycles; `+450` ISRs during `thumb.gba` = `+575K` cycles), accounting for 100% of the `+2.5–3%` cycle delta vs Wave A while non-preempted Native CoreMark `-O3` (`4.283` vs `4.263`) and `-O2` (`3.393` vs `3.389`) strictly improved!

---

## 2. Official Gowin EDA Synthesis, P&R & 5-Clock Static Timing Closure

Raw tool outputs archived verbatim in [`results/evidence/gowin_v4_sta.tr`](../results/evidence/gowin_v4_sta.tr), [`results/evidence/gowin_v4_pnr.rpt.txt`](../results/evidence/gowin_v4_pnr.rpt.txt), and [`results/evidence/gowin_v4_syn_rsc.xml`](../results/evidence/gowin_v4_syn_rsc.xml).

### 2.1 Five-Clock STA Closure (`0.000 ns` Setup & Hold TNS Across All 5 Domains)

| # | Clock Domain | Constraint | Actual Fmax | Logic Levels | Setup TNS (Failing EPs) | Hold TNS (Failing EPs) |
|---|---|---:|---:|---:|---:|---:|
| 1 | `sys_clk` (50 MHz Crystal) | `50.000 MHz` | **`221.117 MHz`** | 7 | **`0.000 ns` (0)** | **`0.000 ns` (0)** |
| 2 | `clk_sys_pll` (`ODIV0=125`, Core + AXI4) | `10.000 MHz` | **`10.754 MHz`** | 42 | **`0.000 ns` (0)** | **`0.000 ns` (0)** |
| 3 | `clk_usb_48m` (`ODIV1=26`, USB 1.1 FS) | `48.077 MHz` | **`97.632 MHz`** | 12 | **`0.000 ns` (0)** | **`0.000 ns` (0)** |
| 4 | `ddr_mem_clk` (`ODIV2=4`, DDR3-625 PHY) | `312.500 MHz` | **`2016.129 MHz`** | 1 | **`0.000 ns` (0)** | **`0.000 ns` (0)** |
| 5 | `ddr_ui_clk` (DDR3 1:4 UI) | `78.125 MHz` | **`104.719 MHz`** | 10 | **`0.000 ns` (0)** | **`0.000 ns` (0)** |

*Clocking Note:* Selecting clean integer `PLL_L[0]` `ODIV0 = 125` (`10.000000 MHz` exact, `100.000 ns` period; `-0.22%` UART baud error at `115200` baud via `div=87`; exact `10,000`-cycle `1 kHz` FreeRTOS CLINT tick; exact `400 / 800 / 1300 ns` WS2812B NZR timing) closes **5/5 clocks at TRUE `0.000 ns` Setup & Hold TNS** with **`+7.5%` (`+7.01 ns`) positive core setup margin** (`0` failing EPs out of `116,333` EPs / `101,563` paths, `0` unrouted nets, `-place_option 4 -route_option 0 -route_maxfan 100`) with zero feature or canonical-IP compromises.

### 2.2 Device Utilization (`GW5AST-LV138PG484AC1/I0`) & Submodule Breakdown

- **Logic:** **`100,767 / 138,240` (`73%`)** (`90,836` LUT + `9,931` ALU, `0` SSRAM; CLS **`61,293 / 69,120` = `89%`**)
- **Registers:** **`33,882 / 139,095` (`25%`)**, **Latches: `0 / 138,240` (`0%`)**, **Unrouted Nets: `0`**
- **BSRAM:** **`259 / 340` (`77%`)** physical PnR blocks (`36` SP, `177` SDPB, `37` SDPX9B, `8` DPB, `1` pROM; `200` logical BSRAMs in `syn_rsc.xml`)
- **Hard DSPs:** **`24 / 298` (`9%`)** (`24× MULTALU27X18`: `16` scalar `mcu_muldiv_dsp` + **`8` Disaggregated Dual-Lane Int+FP `mcu_vpu_128`** — `274` DSPs free!)
- **Yosys Gate-Level Hygiene (`make synth`):** `132,049 / 138,240` (`95.52%`), `0 $dlatch / 0 $adlatch / 0 $dlatchsr / 0 $div / 0 $mod` — PASS
- **Compressed Bitstream Size:** **`5,267,340 B` (`0x505F8C`, `5.02 MiB`, `488 KiB` margin before `0x58_0000`)**

| Hierarchy / Submodule (`syn_rsc.xml`) | LUT4 | ALU | Registers | BSRAM (Syn XML) | Hard DSP | Role |
|---|---:|---:|---:|---:|---:|---|
| `u_cpu` (W1.5-Chimera-MCU v4.5 Core) | `77,259` | `8,340` | `20,454` | `121` | `24` | Zero-Dark-Silicon Dual-Issue RV64IMACBF + Disagg VPU/FPU + Hybrid L0/DTCM |
| ↳ `u_if_stage` (incl. `mcu_icache_32k`) | `3,909` | `310` | `1,858` | `17` | `0` | Dual-fetch IF1/IF2 + 32 KiB L1 I-Cache + dual RVC expander |
| ↳ `u_bpu` (**Shared Native + Guest**) | `1,959` | `226` | `908` | `9` | `0` | Shared `2W 512-BTB` + 3-Table `TAGE-Lite` + `64-iBTB` + `8-RAS` |
| ↳ `u_id_rf` (**Unlocked Guest P1 + FP SB**) | `8,351` | `347` | `973` | `16` | `0` | Shared `mosaic_decoder` + 32b FP Scoreboard + 16-Bank `512×64b` 4R2W LVT RF |
| ↳ `u_fpr_rf` (**Architectural Scalar FPR**) | `303` | `54` | `152` | `12` | `0` | Independent `32×64b` 6R3W NaN-Boxed FPR (`f0..f31`, strictly separate from VRF!) |
| ↳ `u_ex_stage` | `9,749` | `1,093` | `1,832` | `0` | `16` | **2×** Canonical `mosaic_alu` (Pipe-0 + Pipe-1) + `mosaic_branch_cmp` + 16-DSP MulDiv |
| ↳ `u_lsu_1p5` (incl. **Hybrid `2+2K` L0/DTCM**) | `13,213` | `2,108` | `5,398` | `32` | `0` | Canonical `mosaic_tile_l0` (`ENABLE_DTCM_MODE=1`, 2K L0 + 2K DTCM) + Flat STB + `I08` |
| ↳ `u_csr_pmu_trap` | `2,716` | `409` | `1,386` | `0` | `0` | M-mode CSRs (`mstatus.FS/VS`, `fcsr`, `PWR_STAT 0x7DF`, `FP_OPS/DUAL 0x7E0..1`) + PMUs |
| ↳ `u_chimera_fe` (**2-Wide DµC + Retired Legacy**) | `16,368` | `2,520` | `4,312` | `31` | `0` | Pure `R01==0` 2-Wide FE + Canonical `nano_fe` + 2W Paired `Chimera-DµC` (`20`B) + Wasm `f32` |
| ↳ `u_vpu_128` (**Disagg Dual-Lane VPU/FPU**) | `16,119` | `1,018` | `2,188` | `4` | `8` | `2× mcu_fp_lane` (`4,482`+`3,169`) + SRT-4 `mcu_fp_divsqrt` (`1,379`) + `VRF` (`4`B) |
| `u_axi_hub` (`tang_axi4_smart_hub`) | `2,893` | `411` | `1,936` | `0` | `0` | Split-Channel `3M × 4S` AXI4 Smart Hub + Registered Slices |
| `u_bram` (`16 KiB` Stage-0 BootROM + RAM) | `9` | `0` | `1` | `8` | `0` | `8× DPB`: Stage-0 BootROM + `.data` (`568 B`) / `.bss` (`7,536 B`) / IRQ Stack |
| `u_xip_cache` (`32 KiB` XIP$ + Prefetcher) | `1,175` | `105` | `588` | `19` | `0` | `32 KiB` 1-cyc XIP Cache + Autonomous Next-Line Stream Prefetcher |
| `u_l2_cache` (`64 KiB` WB L2 + CWF) | `2,187` | `140` | `891` | `34` | `0` | `64 KiB` Write-Back L2 (`L2_LAT=5`, `256b` wide L0 fill + Critical-Word-First) |
| `u_ddr3_subsys` (Real `1 GiB` DDR3 EMIF) | `3,068` | `190` | `6,826` | `16` | `0` | Gowin DDR3 PHY + Glitch-Free Async CDC (`10.000 <-> 78.125 MHz`) |
| Peripherals (`usb_cdc`, `console`, `st7735s`, `spi_flash`, `gpio`, `ws2812`) | `2,958` | `261` | `2,849` | `2` | `0` | USB 1.1 FS CDC, UART (`115200`, `-0.22%`), AXI4 LCD DMA, W25Q64, LEDs |

### 2.3 Permanent Non-Overlapping `Winbond W25Q64` (`8 MiB`) Flash Map

| Flash Offset | Size | XIP Address | Contents & Verification |
|---|---:|---|---|
| `0x00_0000 .. 0x50_5F8C` | `5,267,340 B` (`5.02 MiB`) | — | Compressed Gowin `GW5AST-138B` `.fs` bitstream (`488 KiB` clear gap to `0x58_0000`) |
| `0x58_0000 .. 0x58_05D2` | `1,490 B` | `0x2058_0000` | Signed `CHM5` W3C Wasm 3D payload (`CRC-32C = 0x941CD669`) |
| `0x60_0000 .. 0x64_1CC0` | `269,504 B` (`263.2 KiB`) | `0x2060_0000` | `64 B` `MRV4` header + Castagnoli CRC-32C (`0x85DB8704`) + XIP Main Firmware (entry `0x2060_0040`) |

### 2.4 55 nm `ICsprout55_9TSVT` Mid-Performance IoT MCU PPA Snapshot (`mcu_core_top` v4.5)

Synthesized directly from the frozen v4.5 RTL (`results/evidence/w15_55nm_ppa.json`) using `Yosys read_slang (-DSYNTH_ICSPROUT55)` + `memory_collect` (abstract hard SRAM macros) + `dfflibmap` + `abc` against `ICsprout55_9TSVT_tt_v1p2_25c_basic_nldm.lib` (`NAND2X1_9TSVT = 1.44 µm²`, target `200 MHz` / `5.0 ns`):

| Metric | Value | Notes |
|---|---:|---|
| **Stdcell Gate Count (`kGE`)** | **`555.04 kGE`** | Complete W1.5-Chimera-MCU v4.5 core (Dual-Issue + Disagg Dual-Lane VPU/FPU + SRT-4 + 2W Chimera-FE + Hybrid L0/DTCM + 32K I$) |
| **Stdcell Silicon Area** | **`0.7993 mm²`** (`799,258.68 µm²`) | `122,744.88 µm²` (`15.36%`) sequential + `676,513.80 µm²` (`84.64%`) combinational |
| **Stdcell Instances & FFs** | **`332,178`** cells / **`16,315`** FFs | `14,221` `DFFQX0P5_9TSVT` + `2,094` `EDFFQX0P5_9TSVT`, **`0` latches / `0` `$div`/`$mod`** |
| **Hard Clock-Gating Cells** | **`2` × `CKGTX2_9TSVT`** | `u_icg_warm_root` (gates Chimera-FE in native mode) + `u_icg_vpu_fp` (gates Disagg VPU/FPU when `FS=VS=Off`) |
| **Abstract Hard SRAM Macros** | **`101` `$mem_v2` banks** | Directly mappable to `ics55_ecos_sram_*` macros; Chimera SRAMs wired to `sram_sleep_en` |

---

## 3. Live Physical Silicon Benchmark Results (`10.000 MHz`, Real `1 GiB` DDR3)

All numbers below were captured verbatim over single-fd BL616 UART from autonomous cold-booted Tang Console 138K physical silicon ([`results/evidence/uart_live_silicon.log`](../results/evidence/uart_live_silicon.log), `DDR3_REAL=1 CALIB=1`, `XIP_BOOT=1 XIP_CRC_OK=1`, `VPU_AUDIT=1 FPU_AUDIT=1 DTCM_OK=1`, `CLK_HZ=10000000`), exported to [`results/csv/`](../results/csv/), and plotted directly into [`results/charts/`](../results/charts/).

### 3.1 Disaggregated Dual-Lane VPU/FPU, Scalar `RV64F+Zfh+Zfbfmin` & Hybrid DTCM Live Silicon Verification

| Live Hardware Self-Test / Benchmark | Measured Physical Silicon Output (`10.000 MHz`) | Verdict |
|---|---|---|
| **`[VPUTEST]` 10/10 Full ISA & IEEE-754 Audit** | `misa=0x8000000000001127` · `f1_vmerge=1` `f2_mask_bus=1 (dw0=0,dw5=2,dr0=0,dr5=2)` `f3_vstart=1` `f4_vill=1` `f5_vfp32_fma=1` `f6_vfp16=1` `f7_scalar_f=1` `f8_zfh_bf16=1` `f9_disagg_fp=1` `f10_wasm_f32=1` | **10/10 PASS** |
| **Disaggregated Dual-Lane FP Throughput (`f9`)** | Dependent 32× `FMADD.S`: `140` cyc vs Independent Dual-Lane 32× `FMADD.S`: **`38` cyc (`3.68×` gain!)**, `fp_dual2=20` dual-FP32 FMA cycles, `fp_dual_mix=5` `FLW/Int+FP` cycles, non-blocking SRT-4 `FDIV/FSQRT` `nb_div_cyc=49` | **PASS** |
| **64-Tap FP32 FIR Filter (Soft-Float vs Disagg HW)** | Soft-Float: `107,118–108,760` cyc vs Disaggregated HW FP32: **`3,407` cyc (`31.4×–31.9×` speedup!)** | **PASS** |
| **W3C Wasm `f32.*` Hardware Path (`R01 == 0`)** | `wasm_f32_cyc=6,953` (warm) / `10,783` (cold), IEEE-754 result **`0x40EB78B4`** (`7.358484` bit-exact) | **PASS** |
| **Hybrid Canonical `mosaic_tile_l0` DTCM (`l0bench`)** | `[L0BENCH DTCM] pwr_on=1 pwr_off=0 way0_thrash_miss=256 dtcm_hits=256 dtcm_miss=0 cyc_256w=2094 data_ok=1` | **PASS** |
| **Zero-Dark-Silicon Power Gating (`CSR 0x7DF`)** | `PWR_STAT WARM_CLKEN=0 VPU_FP_CLKEN=1 SRAM_SLEEP=1 DTCM_EN=0 FS=1 VS=3 FP_OPS=12236 FP_DUAL2=86 FP_DUAL_MIX=5146` | **PASS** |

---

### 3.2 Chart 1 — Standard CoreMark 1.0 & Dhrystone 2.2 (Multi-ISA & W1.5-MCU Comparison)

![Chart 1: 4-Way CoreMark 1.0 & Dhrystone 2.2](../results/charts/chart1_coremark_dhrystone_4way.svg)

Source CSV: [`results/csv/coremark_dhrystone_4way.csv`](../results/csv/coremark_dhrystone_4way.csv) (`L0=ON`, `L2=ON`, `L2_LAT_CYC=5`, Bit-Exact vs Spike & Node.js V8; 1 untimed warm-up pass followed by timed steady-state execution with exact `minstret` & `mcycle`).

| Benchmark (Golden Sig) | Engine | Compile Cycles | Exec Cycles | `minstret` | IPC | Score/MHz | Speedup vs `wasm3` | BPU Acc% | UOC Hit% | Heap Peak | Status |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|
| **CoreMark 1.0** (`0xE9F5E7141FD78E3A`) | **W1.5 Native (`RV64IMACB+Zicond -O3`)** | `0` | `1,167,401` | `1,314,782` | **`1.126`** | **`4.283` CM/MHz** | `53.54×` | `95.70%` | — | `0 B` | **PASS** |
| **CoreMark 1.0** (`0xE9F5E7141FD78E3A`) | **Baseline Native (`RV64IMAC -O2`)** | `0` | `1,473,452` | `1,647,451` | **`1.118`** | **`3.393` CM/MHz** | `42.41×` | `97.20%` | — | `0 B` | **PASS** |
| **CoreMark 1.0** (`0xE9F5E7141FD78E3A`) | **Chimera-Nano HW Thumb-2 (`R01==0`)** | `0` | `846,652` | `473,419` | `0.559` | **`1.181` CM/MHz** | **`14.76×`** | **`90.54%`** | **`98.37%`** | `0 B` | **PASS** |
| **CoreMark 1.0** (`0xE9F5E7141FD78E3A`) | **Chimera-Nano HW Wasm (`R01==0`)** | `960,176` | `1,177,720` | `900,989` | **`0.765`** | **`0.849` CM/MHz** | **`10.59×`** | **`94.98%`** | **`99.05%`** | `0 B` | **PASS** |
| **CoreMark 1.0** (`0xE9F5E7141FD78E3A`) | **Upstream `wasm3` (MIT)** | `9,118,167` | `12,477,990` | `8,981,530` | `0.719` | `0.080` CM/MHz | `1.00×` | `90.74%` | — | `181,584 B` | **PASS** |
| **Dhrystone 2.2** (`0x6B705F33111484FF`) | **W1.5 Native (`RV64IMACB+Zicond -O3`)** | `0` | `305,341` | `293,691` | **`0.961`** | **`1.118` DMIPS/MHz** | `58.84×` | `99.94%` | — | `0 B` | **PASS** |
| **Dhrystone 2.2** (`0x6B705F33111484FF`) | **Baseline Native (`RV64IMAC -O2`)** | `0` | `315,009` | `294,291` | **`0.934`** | **`1.084` DMIPS/MHz** | `57.05×` | `99.92%` | — | `0 B` | **PASS** |
| **Dhrystone 2.2** (`0x6B705F33111484FF`) | **Chimera-Nano HW Wasm (`R01==0`)** | `444,619` | `437,891` | `302,601` | **`0.691`** | **`0.259` DMIPS/MHz** | **`13.63×`** | **`97.54%`** | **`98.43%`** | `0 B` | **PASS** |
| **Dhrystone 2.2** (`0x6B705F33111484FF`) | **Chimera-Nano HW Thumb-2 (`R01==0`)** | `0` | `544,016` | `321,158` | `0.590` | **`0.209` DMIPS/MHz** | **`11.00×`** | **`96.65%`** | **`99.63%`** | `0 B` | **PASS** |
| **Dhrystone 2.2** (`0x6B705F33111484FF`) | **Upstream `wasm3` (MIT)** | `4,234,040` | `5,940,223` | `3,932,681` | `0.662` | `0.019` DMIPS/MHz | `1.00×` | `90.66%` | — | `122,320 B` | **PASS** |

*Methodology & Honesty Note:* Including compilation/load overhead, Chimera-Nano HW Wasm completes end-to-end CoreMark in `2.14M` total cycles vs `21.60M` for `wasm3` (**`10.10×`** total speedup) and Dhrystone in `0.88M` vs `10.17M` (**`11.53×`** total speedup) with **zero dynamic heap allocation** (`0 B` vs `181.6 KiB`).

---

### 3.3 Chart 2 — Native RV64IMAC Canonical `mosaic_tile_l0` Ablation (`L0=ON` vs `L0=OFF`)

![Chart 2: Native L0 ON vs OFF Ablation](../results/charts/chart2_native_l0_on_off.svg)

Source CSV: [`results/csv/native_l0_ablation.csv`](../results/csv/native_l0_ablation.csv) (holding `64 KiB` L2 @ `L2_LAT_CYC = 5` constant on `-O2` `RV64IMAC`).

| Benchmark | `L0_ON` (`2 KiB` L0 partition) Cycles | `L0_OFF` Cycles | L0 Speedup | L0 Hit Rate | L2 Hit Traffic Reduction | Status |
|---|---:|---:|---:|---:|---:|---|
| **CoreMark 1.0** | `1,473,452` (`3.393` CM/MHz) | `4,377,314` (`1.142` CM/MHz) | **`2.971×` (+197.1%)** | **`99.83%`** (`269,910` hits / `464` miss) | **`-78.8%`** (`71,068` vs `334,729`) | **PASS** |
| **Dhrystone 2.2** | `315,009` (`1.084` DMIPS/MHz) | `709,555` (`0.481` DMIPS/MHz) | **`2.252×` (+125.2%)** | **`98.37%`** (`37,776` hits / `627` miss) | **`-52.5%`** (`33,039` vs `69,614`) | **PASS** |

---

### 3.4 Chart 3 — Multi-ISA Cross-Workload Comparison (Native RV64 vs Chimera Wasm vs Chimera Thumb-2 vs `wasm3`)

![Chart 3: Multi-ISA Cross-Workload Matrix](../results/charts/chart3_multi_isa_wasm_thumb2_native.svg)

Source CSV: [`results/csv/multi_isa_wasm_thumb2_native.csv`](../results/csv/multi_isa_wasm_thumb2_native.csv).

| Workload | Native RV64 (cyc) | Chimera HW Wasm (cyc) | Chimera HW Thumb-2 (cyc) | `wasm3` MIT (cyc) | Golden Result / CRC |
|---|---:|---:|---:|---:|---|
| **CoreMark 1.0** (per 1 iter) | `294,690` (`-O2`, 5 iters = `1,473,452`) / `233,480` (`-O3`) | **`1,177,720`** (`4.00×` vs `-O2`) | **`846,652`** (`2.87×` vs `-O2`) | `12,477,990` (`42.34×`) | `0xE9F5E7141FD78E3A` |
| **Dhrystone 2.2** (per 200 runs) | `105,003` (`-O2`, 600 runs = `315,009`) / `101,780` (`-O3`) | **`437,891`** (`4.17×` vs `-O2`) | **`544,016`** (`5.18×` vs `-O2`) | `5,940,223` (`56.57×`) | `0x6B705F33111484FF` |
| **3D Cube Render** | `339,585` (`29 FPS`) | **`635,737`** (`15 FPS`, **`14.5×`** vs `wasm3`, **`1.87×`** nat!) | — | `9,219,975` (`1.0 FPS`) | `0xEBC79F04` (`4386 px`) |
| **VLEN=128 SIMD Vec** | `199,193` (RVV) / `49,664` (sca) | `611,266` (`v128`, **`2.45×`** vs `wasm3`) / **`93,718`** (sca, `1.89×` nat!) | — | `1,504,216` | `0x0D0588FC` |
| **W3C Sieve + CRC** | — | **`236,936`** (**`11.66×`** faster) | — | `2,762,840` | `0xAF27F089` |
| **W3C Int MatMul** | — | **`120,438`** (**`11.58×`** faster) | — | `1,394,263` | `0xE12803B8` |
| **Thumb-2 `fib25`** | `4,499` | — | **`13,130`** (`6,379` warm) | — | `0x00012511` |
| **Thumb-2 `dot64`** | `1,305` | — | **`2,447`** (`1.88×`) | — | `0x001A93E0` |
| **Thumb-2 `crc32c`** | `19,118` | — | **`22,784`** (**`1.19×`** of native!) | — | `0x0D505D78` |
| **Thumb-2 `bsort32`** | `8,019` | — | **`9,939`** (**`1.24×`** of native!) | — | `0x00004713` |
| **64-Tap FP32 FIR (Disagg HW)** | **`3,407`** (HW FP32) / `107,118` (soft-fp) | **`6,953`** (Wasm `f32.*` HW kernel) | — | — | `0x40EB78B4` (`31.4×–31.9×`) |

---

### 3.5 Chart 4 — 3-Tier Memory Hierarchy Stress Suite (`cachebench`, `512 B .. 1 MiB`) & Hybrid DTCM

![Chart 4: 3-Tier Memory Hierarchy Stress Sweep](../results/charts/chart4_cache_hierarchy_stress.svg)

Source CSV: [`results/csv/cache_stress_sweep.csv`](../results/csv/cache_stress_sweep.csv) (`L2_LAT_CYC = 5`, plus `L2_LAT_CYC = 0` ablation).

- **Pointer-Chasing Latency Knees (cycles / dependent 64B-line load — Strict Zero-Overhead Hierarchy!):**
  - **`512 B .. 2 KiB` (`T3 L0=ON + L2=ON` & `T1 L0=ON`):** **`1.25 cyc/op`** (`16,384` L0 hits) — **`11.5×` faster than raw DDR3 (`14.40 cyc/op`) and `9.7×` faster than L2 (`12.12 cyc/op`)!**
  - **`3 KiB .. 64 KiB` (`T2 L0=OFF + L2=ON` & `T3 L0=ON + L2=ON`):** **`12.12–12.13 cyc/op`** on `T3` vs `12.12–12.13 cyc/op` on `T2` (**`0.00 cyc/op` L0 miss penalty!**), while `T1` (`14.40–15.36`) identically matches `T0` (`14.40–15.36`)!
  - **`128 KiB .. 1 MiB` (Real `1 GiB` DDR3 Spill with L2 Critical-Word-First):** `T0` & `T1` = **`15.36 cyc/op`**, `T2` & `T3` = **`16.17 cyc/op`** (**`0.00 cyc/op` L0 overhead vs `T2`!**).
  - **`L2_LAT_CYC = 0` Zero-Wait-L2 Ablation:** `T3` strictly beats `T2` across **every** working set (`2 KiB`: **`1.64`** vs `9.75`; `16 KiB`: **`9.38`** vs `10.23`; `256 KiB`: **`20.95`** vs `22.25`)!
- **Compute Cache-Stress Kernels (`L2_LAT_CYC = 5` — `T3` Wins Every Workload!):**
  - **`stencil2d` (`1 KiB`):** `T0 = 601,436` (`95.89`) -> `T2 = 442,143` (`70.49`) -> `T1 = 100,291` (`15.99`) -> **`T3 = 96,489 cyc` (`15.38 cyc/op`, `6.23×` vs DDR3, `4.58×` vs L2-only!)**
  - **`stream64` (`16 KiB`):** `T0 = 115,659` (`28.23`) -> `T1 = 101,257` (`24.72`) -> `T2 = 95,853` (`23.40`) -> **`T3 = 81,020 cyc` (`19.78 cyc/op`, `1.43×` vs DDR3!)**
  - **`hot_lut` (`1.5 KiB`):** `T0 = 762,372` (`93.06`) -> `T2 = 667,916` (`81.53`) -> `T1 = 520,508` (`63.53`) -> **`T3 = 490,869 cyc` (`59.92 cyc/op`, `1.55×` vs DDR3!)**
- **3D Cube 4-Combo Live Hierarchy, L0 Isolation & Hybrid DTCM (`l0bench`, `0xEBC79F04` V8-Exact):**
  - `T0 = 1,084,068` (`1.00×`) -> `T2 = 871,510` (`1.24×`) -> `T1 = 651,842` (`1.66×`) -> **`T3 = 585,152 cyc` (`17 FPS`, `1.85×`)**
  - **`[L0BENCH ISOLATION]`:** `dom1_hit=32 xdom_stale_hits=0 auto_inv=1 scrubs=3` — **PASS**
  - **`[L0BENCH DTCM]`:** `pwr_on=1 pwr_off=0 way0_thrash_miss=256 dtcm_hits=256 dtcm_miss=0 cyc_256w=2094 data_ok=1` — **PASS**

---

### 3.6 Chart 5 — Unmodified Upstream `FreeRTOS-Kernel` (MIT) Real-Time Determinism (`rtbench`)

![Chart 5: Unmodified FreeRTOS-Kernel Real-Time Determinism](../results/charts/chart5_freertos_realtime_jitter.svg)

Source CSV: [`results/csv/freertos_realtime_bench.csv`](../results/csv/freertos_realtime_bench.csv) (`1 kHz` exact `10,000`-cycle CLINT `MTIME`/`MTIMECMP` tick at `10.000 MHz`).

| Real-Time Metric | Samples | Min (cyc / µs) | Avg (cyc / µs) | p95 (cyc / µs) | p99 (cyc / µs) | Max (cyc / µs) | Notes |
|---|---:|---:|---:|---:|---:|---:|---|
| **1 kHz Tick ISR Jitter (Idle)** | `256` | `236` / `23.6` | **`249` / `24.9`** | `260` / `26.0` | `260` / `26.0` | **`422` / `42.2`** | Deterministic sub-26 µs p99 |
| **1 kHz Tick ISR Jitter (Wasm Load)** | `128` | `232` / `23.2` | **`272` / `27.2`** | `319` / `31.9` | `551` / `55.1` | **`878` / `87.8`** | `64` live HW mid-Wasm preemptions |
| **1 kHz Tick ISR Jitter (Thumb-2 Load)** | `128` | `229` / `22.9` | **`276` / `27.6`** | `422` / `42.2` | `783` / `78.3` | **`844` / `84.4`** | `101` HW mid-Thumb-2 preemptions |
| **`xSemaphoreGiveFromISR` Wakeup** | `64` | `555` / `55.5` | `814` / `81.4` | `687` / `68.7` | `8,309` / `830.9` | `8,309` / `830.9` | Tail reflects cold XIP I$ refill |
| **`taskYIELD` Context Switch** | `512` | `577` / `57.7` | **`577` / `57.7`** | `577` / `57.7` | `577` / `57.7` | **`577` / `57.7`** | **Zero variance (`0 cyc` spread!)** |
| **`xQueueSend` + `xQueueReceive`** | `256` | `314` / `31.4` | `456` / `45.6` | `340` / `34.0` | `3,516` / `351.6` | `9,603` / `960.3` | Unmodified FreeRTOS `queue.c` |
| **Mutex Take + Give** | `256` | `314` / `31.4` | `391` / `39.1` | `324` / `32.4` | `2,225` / `222.5` | `3,502` / `350.2` | Unmodified FreeRTOS mutex |
| **Mutex Priority Inheritance** | `1` | `7,833` / `783.3` | `7,833` / `783.3` | `7,833` / `783.3` | `7,833` / `783.3` | `7,833` / `783.3` | Priority boosted to `5` verified |

---

### 3.7 Chart 6 — Symmetric 6×3 Security Matrix (`showdown`) & Ultimate GBA Wasm Emulator (`gbabench`)

![Chart 6: Security Matrix and GBA Wasm Stress Summary](../results/charts/chart6_security_and_gba_summary.svg)

Source CSVs: [`results/csv/security_injection_matrix.csv`](../results/csv/security_injection_matrix.csv) & [`results/csv/gba_wasm_ultimate_stress.csv`](../results/csv/gba_wasm_ultimate_stress.csv).

#### Symmetric 6-Attack × 3-Engine Security & Injection Matrix (`FreeRTOS Alive = 100%`)

| Attack Vector | Native `RV64IMAC` | Upstream `wasm3` (MIT) | Chimera-Nano HW (`R01 == 0`) |
|---|---|---|---|
| **1. `OOB-STORE` (`off=0x10000`)** | **BREACHED** (`8 B` canary corrupt, `674 cyc`) | `SW_TRAPPED` (`0 B`, `15,326 cyc`) | **`HW_CONTAINED`** (`mcause=20` `I08`, `0 B`, `8,090 cyc`) |
| **2. `64-bit WRAPAROUND`** | **BREACHED** (`8 B` pre-canary corrupt, `772 cyc`) | `SW_TRAPPED` (`0 B`, `1,696 cyc`) | **`HW_CONTAINED`** (`mcause=20` `I08`, `0 B`, `2,066 cyc`) |
| **3. `DOS-INFINITE-LOOP`** | `HUNG_WDT_KILLED` (RTOS 250 ms kill, `2.50M cyc`) | `HUNG_WDT_KILLED` (RTOS 250 ms kill, `2.50M cyc`) | **`HW_CONTAINED`** (`mcause=26` `I16` WDT, **`8,849 cyc`, `283×` faster!**) |
| **4. `INJECT-CALL-INDIRECT` (`W^X` / CFI)** | **BREACHED** (R/W shellcode executed, `33 cyc`) | `SW_TRAPPED` (`0 B`, `11,699 cyc`) | **`HW_CONTAINED`** (`mcause=23` HW CFI, `0 B`, `7,115 cyc`) |
| **5. `INJECT-MALFORMED-BYTECODE`** | `CPU_FAULT` (`mcause=2`, no sandbox, `1,237 cyc`) | `SW_REJECTED` (`258,050 cyc`) | **`HW_CONTAINED`** (`mcause=21`, `0 B`, **`3,213 cyc`, `80.3×` faster**) |
| **6. `R16` Pack Tamper & L0 Cross-Domain** | `NO_HW_GATE` | `SW_ONLY` (no HW R16/L0 scrub) | **`HW_CONTAINED`** (`fault=17` fail-closed + `0` stale L0 hits + HW scrub) |

#### Ultimate Wasm Stress Test — Real Game Boy Advance Emulator (`gba_emu.wasm`, `11.6 KiB`)

| Community ROM (`jsmolka/gba-tests`) | Engine | Emulated Insns | GBA `r7` Pass Reg | Framebuffer CRC-32C (vs V8) | Exec Cycles (Cyc/Frame) | Emulated IPS | UOC Hit% | BPU Acc% | Canary Corrupt | Verdict |
|---|---|---:|---:|---|---:|---:|---:|---:|---:|---|
| **`thumb.gba`** | **`wasm3` (MIT)** | — | — | — | — | — | — | — | — | **`N/A — Too slow for real-time SW Wasm emulation`** |
| **`thumb.gba`** | **Chimera-Nano HW Wasm** | **`11,196 / 11,196`** | **`0` (ALL PASS)** | **`0x7CB92381`** (EXACT V8!) | **`19,810,103`** (`9.91M`) | **`5,651`** | **`98.59%`** | **`98.10%`** | **`0 B`** | **PASS** |
| **`hello.gba`** | **Chimera-Nano HW Wasm** | **`9,677 / 9,677`** | **`0` (ALL PASS)** | **`0x9FBB1937`** (EXACT V8!) | **`18,401,217`** (`9.20M`) | **`5,258`** | **`98.71%`** | **`98.26%`** | **`0 B`** | **PASS** |

---

## 4. Canonical `rtl/core/` Contract Alignment & Upstream Provenance

### 4.1 Canonical `rtl/core/` Microarchitectural Alignment

Wave A + Wave B (`v4.5`) stays **100% aligned** with canonical MosaicRV `rtl/core/` IP contracts (zero canonical `rtl/` files modified, strictly In-Order W1.5 + 32-bit in-order FP scoreboard, zero OoO/ROB/IQ/renaming):
- **Disaggregated Dual-Lane IEEE-754 VPU/FPU (`mcu_vpu_128.sv`, `mcu_fp_lane.sv`, `mcu_fp_divsqrt.sv`, `mcu_fpr_rf.sv` ↔ canonical `rtl/core/mosaic_fpu.sv`, `mosaic_fp_unit.sv`, `mosaic_fpu_numeric.svh`, `mosaic_vpu_pipe128.sv`, `mosaic_vec_fp.sv`):** Single-rounding FMA, exact IEEE-754 NaN-boxing (`32'hFFFF_FFFF` / `48'hFFFF_FFFF_FFFF`), `frm`, sticky `fflags`, non-blocking SRT-4 `FDIV/FSQRT`, `mstatus.FS/VS/SD` semantics, and honest `MISA=0x8000000000001127`.
- **Hybrid L0/DTCM (`u_canonical_tile_l0`):** Unmodified canonical `rtl/core/mosaic_tile_l0.sv` + `mosaic_tile_l0_bank.sv` with native `ENABLE_DTCM_MODE = 1`, `SETS=16, WAYS=4, DTCM_WAYS=2` (`2 KiB` L0 + `2 KiB` deterministic Hard-RT DTCM @ `0x4003_F000`).
- **Zero-Dark-Silicon Power Gating (`u_icg_warm_root`, `u_icg_vpu_fp`):** Unmodified canonical `rtl/common/mosaic_icg.sv` mapping directly to `2× CKGTX2_9TSVT` in 55 nm `ICsprout55`.
- **Unmodified Canonical Core IPs Reused Verbatim:** `2× mosaic_alu.sv`, `1× mosaic_branch_cmp.sv`, `1×` shared `mosaic_decoder.sv`, `1× mosaic_tile_l0.sv` (+ `2× mosaic_tile_l0_bank.sv`), `1× mosaic_chimera_nano_mcu_fe.sv`, `2× mosaic_icg.sv`, `mosaic_pkg.sv`, `mosaic_branch_target.sv`, `mosaic_muldiv.sv`, `mosaic_amo_alu.sv`.

### 4.2 Upstream Provenance (SHA-256)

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

- **Verilator `-Wall` Lint (`make lint`):** `0` warnings across all 51 modules (both base and `-DSIM_EXT_USB_CLK -DTANG138K_ENABLE_DDR3_PINS`).
- **DDR3 Dual-Async-Clock CDC (`make sim-ddr3-cdc`):** `5 PASS, 0 FAIL` (`10.000 MHz <-> 78.125 MHz`).
- **Full 9-Phase Full-SoC Co-Sim (`make sim`):** **`46 PASS, 0 FAIL`** (Stage-0 XIP BootROM, honest `MISA=0x8000000000001127`, **`vputest 10/10 PASS`** + **`[FPUTEST_BENCH]`** dual-lane/FIR/Wasm `f32.*`, **`[L0BENCH DTCM]`** 0-miss under thrash, `[L0BENCH ISOLATION]`, 3D Cube/Octa V8 exact, V128, Thumb-2 hot-swap, ST7735S Green-Tab offset + `0` clipped HUD pixels + bit-exact DMA wire CRCs, USB 1.1 FS CDC-ACM, `cmbench`, 4-combo `cachebench`, `rtbench`, 6×3 `showdown`, `thumb.gba` + `hello.gba` V8 exact, WS2812B 100.0 ns/cyc NZR timing & PMOD1) + `test_parser_negctrl.py` **`5/5 PASS`**.
- **Yosys Gate-Level Hygiene (`make synth`) & 55 nm PPA:** `132,049 / 138,240` (`95.52%`), `0 $dlatch / 0 $adlatch / 0 $dlatchsr / 0 $div / 0 $mod`; `ICsprout55_9TSVT` `mcu_core_top` = `555.04 kGE` (`0.7993 mm²`, `2× CKGTX2_9TSVT`).
- **Governance:** `R01 == 0` (`R01_LOCAL_RTL_HITS=0`, `14 Chimera RTL files clean`), strictly scoped to `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/`.
- **Permanent Hardware Persistence:** Triple-region `Winbond W25Q64` burn + readback verify (`0x000000`, `0x580000`, `0x600000`) + autonomous cold-boot verified over BL616 UART (`[COLLECT] STRICT PER-ENGINE VALIDATION: ALL PASS!`, `DDR3_REAL=1 CALIB=1`, `XIP_BOOT=1 XIP_CRC_OK=1`, `VPU_AUDIT=1 FPU_AUDIT=1 DTCM_OK=1`, `CLK_HZ=10000000`).
