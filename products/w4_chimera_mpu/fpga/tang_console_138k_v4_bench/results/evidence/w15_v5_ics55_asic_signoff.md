# W1.5-Chimera-MCU v5 -- Dedicated ICsprout55 55 nm ASIC Optimization, Physical Post-CTS 4-Corner STA & Throughput/Energy Signoff

## Executive Summary & Mandatory Honesty Disclosures

- **Branch & Base Commit:** `feat/w15-v5-ics55-asic` (branched from `d860264ec4fa545d8c9a5fcedd5ecf3b34e82a0f`, Phase 1 checkpoint `b0704bff80e07036bbdacdde727a7b1f449751a1`; unpushed, strictly scoped inside `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/`, leaving shared `rtl/` and `v4.6` `pnr/icsprout55/` 100% untouched).
- **PDK & Cell Library:** `ICsprout55 v2` 55 nm (`SC9T_BASIC_SVT`, `NAND2X1_9TSVT = 1.44 um^2`, official `ics55_ecos_sram_*` hard macros, `0` `X0P5` cells, `0` `$mem_v2`, `0` latches/`$div`/`$mod`, `2` x `CKGTX2_9TSVT` hard ICGs).
- **Parasitic Source Disclosure:** `estimated_lef_rc (N551P6M_ecos.lef nominal layer R/C; NOT calibrated foundry signoff RCX/DRC/LVS)`
- **Physical Stage & Wrap-Up Disclosure (`#843`):**
  - **Pre-Placement Logical Buffered Post-Synth 4-Corner STA (`T = 6.000 ns`, ideal clock, zero wireload):** `TT = 160.98 MHz` All / `163.16 MHz` R2R, `SS = 88.8 MHz`, `FF = 220.07 / 242.48 MHz`, `FF_HOT = 198.26 / 211.6 MHz`, `TT` 3-rail power = `68.88 mW` (`0.2517 mW` leak).
  - **Physical Post-CTS + Multi-Corner Repair Propagated-Clock 4-Corner STA (`T = 8.000 ns`, `100.0%` Pure SVT, `2900.0 x 2106.0 um = 6.1074 mm^2` die, `53.0%` util, `58/58` hard SRAMs `FIRM` + `VDD/VSS` PDN connected, `0` DPL violations, `0` hold violations across all 4 corners with `+60 ps` to `+90 ps` hold margin):**
    - **`TT (1.20V, 25C)`:** **`117.95 MHz`** All-Paths & Reg2Reg (`+50.5%` All / `+23.1%` R2R vs `v4.6 B1`), Hold = **`+0.090 ns`**, 3-rail Power = `127.17 mW` @ `125 MHz` SDC (`120.03 mW` scaled to `117.95 MHz`, `0.4747 mW` 3-rail leak).
    - **`SS (1.08V, 125C)`:** **`64.52 MHz`** All & R2R (`+39.9%` All / `+26.9%` R2R vs `v4.6 B1`), Hold = **`+0.069 ns`**.
    - **`FF (1.32V, -40C)`:** **`176.34 MHz`** All & R2R, Hold = **`+0.060 ns`** (`0` violations vs `v4.6 B1` `-0.010 ns`).
    - **`FF_HOT (1.32V, 125C)`:** **`154.89 MHz`** All & R2R, Hold = **`+0.080 ns`**.
  - **Pass-1 Global Route Observation & DRT Deferral:** 1-pass FastRoute on `6.1074 mm^2` completed with `37.35%` track usage (`11,510` overflow edges after 5 extra iterations, clock NDR disabled on `clknet_3_0_0_clk_i[_regs]`) and `POST_GRT_CHECK` `SS WNS = -8.056 ns` (`62.28 MHz` SS, `-3.5%` vs placement-estimated `64.52 MHz`). Detailed Route (`DRT`) and a separate Multi-VT PnR run were intentionally deferred per coordinator wrap-up directive `#843`; this physical checkpoint is **NOT** 0-DRC DRT signoff.
- **Pure `100%` SVT Implant Honesty:** All `536,056` active stdcells (`100.0%`) are `SC9T_BASIC_SVT` (`0` LVT, `0` HVT), eliminating `N551P6M_ecos.lef` `NVT1/PVT1/NVT3/PVT3` MASTERSLICE implant-spacing DRC ambiguity entirely.
- **Reset & IO Constraints:** Synchronous `rst_i` is explicitly constrained (`0` `set_false_path` waivers on all functional STA runs; `9` local `(* keep *)` `rst_*_q` pipeline roots cut `rst_i` fanout from `8,800+` to `9`). `20%` IO delay (`1.600 ns` @ `T=8.000 ns`, `1.200 ns` @ `T=6.000 ns`), `150 ps` setup / `80 ps` hold uncertainty, `BUFX4_9TSVT` driver, `20 fF` load.
- **SRAM Sleep Disclosure (`[P2-1]`):** `sram_sleep_en_o` asserts active-low `CEB=1` idle standby on ECOS SRAMs during idle/WFI (suppressing dynamic precharge switching), NOT power-gated array retention or supply collapse.
- **Shared-RTL Scope Disclosure:** Shared `rtl/` stays frozen at `d860264e` so GW5A FPGA stays 100% untouched. All 6 ASIC-edition red-team audit items from `#841`/`#842` (`P1-2`, `P1-3`, `P1-6`, `P2-1`, `P2-2`, `P2-3`, `P3-1`) are closed and verified here; shared-RTL items (`P0-1..P0-3`, `P1-1`, `P1-4`, `P1-5`) belong to the core RTL track outside this override directory.

---

## 1. Architecture & Silicon Compaction: W1.5-v5 ICS55 ASIC vs v4.6 B1

### Key Dedicated 55 nm ASIC Optimizations (`pnr/icsprout55_v5_asic/rtl_asic_overrides/`)

1. **Eliminated FPGA 1RW SRAM-Emulated RF Bloat (`-11` GPR macros + `-12` FPR macros = `-23` RF macros removed!):**
   - Replaced `v4.6`'s `12x` `512x64` 1RW-replicated integer RF (`0.325 mm^2`) with a compact **Hybrid Split Hot-FF (`128x64b`: Banks `0, 1, 2..5[0..15]`) + Single `512x64` Backing Cold SRAM + 32-Entry Write-Allocate Cold Cache + 1-Entry Victim Bypass** (`mcu_id_rf_stage.sv`, `1x` `512x64_m4` = `0.0271 mm^2` — **`-91.7%` GPR macro area!**).
   - Replaced FPGA SDPB-emulated `32x32b` FPR RF with a compact ASIC clock-gated flop RF (`mcu_fpr_rf.sv`, `0` hard macros!).
   - Re-invested macro budget into **W1.5-v5's 2x-larger 4,096-entry BSRAM UOC (`24x` `512x64_m4` = `0.6493 mm^2` vs `v4.6`'s `12x` = `0.3247 mm^2`)**, dual-bank `gcstk`, `fe_aux`, and `itbl` — totaling **`58` official ECOS hard SRAMs (`1.2627 mm^2` bare, `+2.5%` macro area for `2x` UOC capacity!)**.
2. **W1.5-v5 ASIC Timing Cuts (`ASIC_PIPE_OPT=1`) & UOC `WEB` Path Severing:**
   - Ported Cuts #1-#4 (`u_bsram_uoc` 1-stage output register coordinated with `mcu_chimera_fillopt` + 4-entry `gbuf`, registered `bram_if_*` outputs, `(* keep *)` local `rst_*_q` roots) + Kogge-Stone prefix adder (`lcu_kogge_stone.v`) + Booth-CSA multiplier + `abc -D 7500ps + dnsize -c` (slashing post-synth stdcell area by **`-26.0%`** from `1.5247 mm^2` down to **`1.1291 mm^2` / `784.12 kGE`**, **`-3.4%` smaller than `v4.6 B1`'s `811.69 kGE` despite full W1.5-v5 + Hot-FF RF!**).
   - Muxed `u_bsram_uoc.sv` write way/addr/mask/data strictly on pure-FF `wb_v_q` (since `GWEB` already gates writes), completely severing `step_q[2]` / `rd_en_i` from all `1,440` `WEB` + `1,536` `D` + `216` `waddr` pins of the `24` UOC macros.
3. **Compact Single-Ring Perimeter Floorplan (`-16.3%` Die Area vs `v4.6 B1`):**
   - Tight `2900.0 x 2106.0 um = 6.1074 mm^2` die (`5.8914 mm^2` core, **`-16.3%`** vs `v4.6 B1`'s `7.3008 mm^2`), canyon-free Single-Ring 58-macro topology (`100%` `FIRM`, `100%` `VDD/VSS` PDN connected, `0` DPL violations, `29.25 m` HPWL, `53.0%` post-CTS+repair utilization).

### Head-to-Head Physical, Timing & Power Comparison (`100%` Pure SVT)

| Metric | `v4.6 B1` (`opt_prefix_svt`, 0-DRC Post-PnR SPEF, `T=12ns`) | **`W1.5-v5 ICS55` (Buffered Post-Synth, `T=6ns`)** | **`W1.5-v5 ICS55` (Physical Post-CTS+Repair, `T=8ns`)** | Delta (`W1.5-v5` Phys vs `v4.6 B1`) |
|---|---:|---:|---:|---:|
| Die Area (`mm^2`) / Core (`mm^2`) | `7.3008` / `7.0741` (`3120x2340`) | Pre-placement | **`6.1074` / `5.8914` (`2900x2106`)** | **`-16.3%` Die** |
| Hard ECOS SRAM Macros / Bare Area | `54` / `1.2319 mm^2` (`2K` UOC) | `58` / `1.2627 mm^2` (`4K` UOC) | **`58` / `1.2627 mm^2` (`4K` UOC, `2x` cap.)** | `+4` macros (`+2.5%` area, `2x` UOC) |
| Post-Synth Stdcells / kGE / `mm^2` | `294,830` / `811.69` / `1.1688` | `392,028` / `784.12` / `1.1291` | `392,028` / **`784.12`** / **`1.1291`** | **`-3.4%` logic kGE** |
| Physical Stdcells / kGE / Util | `440,677` / `1201.28` / `43.0%` | `392,118` / `786.64` / -- | `536,056` / `1212.69` / **`53.0%`** | `+10.0 pt` util (`-16.3%` die) |
| VT Mix (`LVT / SVT / HVT`) / `X0P5` | `0% / 100% / 0%` / `0` | `0% / 100% / 0%` / `0` | **`0% / 100% / 0%` / `0`** | Pure SVT (0 implant ambiguity) |
| **`TT` Fmax (All-Paths / Reg2Reg)** | `78.38` / `95.80 MHz` | `160.98` / `163.16 MHz` | **`117.95` / `117.95 MHz`** | **`+50.5%` All / `+23.1%` R2R** |
| **`SS` Fmax (All-Paths / Reg2Reg)** | `46.11` / `50.86 MHz` | `88.80` / `88.80 MHz` | **`64.52` / `64.52 MHz`** (`62.28` GRT P1) | **`+39.9%` All / `+26.9%` R2R** |
| **`FF` Fmax (All-Paths / Reg2Reg)** | `108.61` / `147.10 MHz` | `220.07` / `242.48 MHz` | **`176.34` / `176.34 MHz`** | **`+62.4%` All / `+19.9%` R2R** |
| **`FF_HOT` Fmax (All-Paths / Reg2Reg)** | `98.39` / `129.37 MHz` | `198.26` / `211.60 MHz` | **`154.89` / `154.89 MHz`** | **`+57.4%` All / `+19.7%` R2R** |
| **Worst 4-Corner Hold WNS** | `-0.010 ns` (FF, `2` pins) | `-0.483 ns` (pre-hold-fix) | **`+0.060 ns` (FF, `0` viols all 4 corners!)** | **`+70 ps` cleaner (`0` viols!)** |
| `TT` Dynamic Efficiency (`mW/MHz`) | `1.0440 mW/MHz` (`87.00 @ 83.33`) | `0.4118 mW/MHz` (ideal clk) | **`1.0136 mW/MHz`** (`126.70 @ 125.00`) | **`-2.9%` dynamic `mW/MHz`** |
| `TT` 3-Rail Static Leakage (`mW`) | `0.4851 mW` | `0.2517 mW` | **`0.4747 mW`** | **`-2.1%` static leakage** |
| `TT` 3-Rail Total @ Achieved Fmax | `82.31 mW` (All) / `100.50 mW` (R2R) | `66.52 mW` | **`120.03 mW` (@ `117.95 MHz`)** | `+19.4%` vs R2R for `+23.1%` MHz |

---

## 2. Complete 58-Macro ECOS Hard SRAM Breakdown (`1.26273 mm^2` Bare, `100%` VDD/VSS PDN)

| Official ECOS Master | Count | Geometry (`um`) | Bare Area (`mm^2`) | Share | Architectural Role in W1.5-v5 ASIC |
|---|---:|---|---:|---:|---|
| `ics55_ecos_sram_512x64_m4` | 34 | `298.83 x 90.535` | `0.91986` | `72.8%` | `24x` 4K BSRAM UOC (`2W x 4B x 3S`) + `9x` 32 KiB L1 I$ + `1x` Cold GPR Backing SRAM |
| `ics55_ecos_sram_32x128_m4_vt2` | 9 | `567.63 x 30.535` | `0.15599` | `12.4%` | `8x` Canonical Hybrid 2+2 KiB L0/DTCM (`2B x 4S`) + `1x` 32x128b VPU VRF |
| `ics55_ecos_sram_256x64_m4_ww` | 5 | `298.83 x 58.535` | `0.08746` | `6.9%` | `2x` Canonical `u_chimera_nano` LUT+TPL + `1x` `ostack` + `2x` BPU 2-way BTB |
| `ics55_ecos_sram_256x32_m4_lp` | 4 | `167.43 x 62.360` | `0.04176` | `3.3%` | `3x` BPU TAGE (`T0/T1/T2`) + `1x` `vsubop` |
| `ics55_ecos_sram_64x64_m4_ww` | 3 | `298.83 x 34.535` | `0.03096` | `2.5%` | `2x` Dual-Bank `gcstk` (even/odd) + `1x` BPU iBTB |
| `ics55_ecos_sram_128x32_m4_ww` | 2 | `164.43 x 42.535` | `0.01399` | `1.1%` | `1x` `fe_aux` (`br_table/ret_stk`) + `1x` `itbl` |
| `ics55_ecos_sram_128x64_m4_vt2` | 1 | `298.83 x 42.535` | `0.01271` | `1.0%` | `1x` `ftbl` |
| **TOTAL** | **58** | **7 Official Masters** | **`1.26273`** | **`100.0%`** | **`0` `$mem_v2`, `58/58` FIRM, `100%` VDD/VSS PDN (`VDD_swires=1, VSS_swires=1`)** |

---

## 3. Physical Post-CTS + Multi-Corner Repair 4-Corner STA & 3-Rail Power (`T = 8.000 ns`, Pure SVT)

| Corner | Setup WNS (ns) | Hold WNS (ns) | Hold TNS (ns) | Clock Skew (ns) | Fmax All/R2R (MHz) | Dynamic (mW @ 125 MHz) | 3-Rail Leak (mW) | VNW Share | Total 3-Rail (mW @ 125 MHz) | Critical Path (`Start -> End`) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|
| **TT (1.20V, 25C)** | `-0.478` | `+0.090` | `0.000` | `0.44` | **`117.95`** | `126.70` | `0.4747` | `0.1%` | **`127.17`** | `u_chimera_fe.fe_st_q[4] -> u_bsram_uoc[0][0].u_s2/CEB` (`arr=9.362 ns`) |
| **SS (1.08V, 125C)** | `-7.498` | `+0.069` | `0.000` | `0.75` | **`64.52`** | `95.40` | `3.2172` | `58.2%` | **`98.62`** | `u_chimera_fe.step_q[1] -> u_bsram_uoc[0][1].u_s0/CEB` (`arr=16.885 ns`) |
| **FF (1.32V, -40C)** | `+2.329` | `+0.060` | `0.000` | `0.30` | **`176.34`** | `171.10` | `0.6136` | `0.3%` | **`171.71`** | `u_chimera_fe.fe_st_q[4] -> u_bsram_uoc[0][0].u_s2/CEB` (`arr=6.314 ns`) |
| **FF_HOT (1.32V, 125C)** | `+1.544` | `+0.080` | `0.000` | `0.34` | **`154.89`** | `184.40` | `139.8377` | `6.8%` | **`324.24`** | `u_chimera_fe.step_q[1] -> u_bsram_uoc[0][0].u_s2/CEB` (`arr=7.174 ns`) |

---

## 4. Exact Native-Only Diagnostic Timing Ablation (`[P1-6]` Closed, `6,147` `u_chimera_fe` Sequential/Macro Elements Masked)

> **Diagnostic Disclosure:** Native-Only ablation applies `set_false_path -from/-to` on `6,147` exact `u_chimera_fe` FFs and hard SRAMs extracted from the synthesized netlist (`6,114` FFs + `33` hard SRAMs). It is a diagnostic overhead measurement ONLY, NEVER used for functional signoff. One boundary FF (`_728843_`, driving top-level wire `g_arch_pc_w[2]` into `u_bpu`) retained its promoted top-level net name and bounds physical Post-CTS ablation at `131.93 MHz` TT / `70.95 MHz` SS (so pure native physical Fmax is `>= 131.93 MHz` TT / `>= 70.95 MHz` SS).

| Stage / Corner | Full W1.5-v5 Fmax (All / R2R) | Native-Only Ablation (`fe_regs=6147`) | Chimera-v5 Timing Overhead | Native-Only Limiting Path |
|---|---:|---:|---:|---|
| Buffered Post-Synth `TT` (`T=6ns`) | `160.98` / `163.16 MHz` | `160.98` / **`164.88 MHz`** | **`-1.72 MHz` (`-1.04%` R2R)** | `dmem_bresp_i[1] -> u_vpu_128.u_fp_lane1` (All) |
| Buffered Post-Synth `SS` (`T=6ns`) | `88.80` / `88.80 MHz` | **`91.03 MHz`** | **`-2.23 MHz` (`-2.45%`)** | `u_id_rf.ex_held_q -> u_lsu_1p5.u_canonical_tile_l0` |
| Physical Post-CTS `TT` (`T=8ns`) | `117.95` / `117.95 MHz` | **`131.93 MHz`** | **`-13.98 MHz` (`-10.60%`)** | `g_arch_pc_w[2] -> u_bpu.t2_byp_v_q` |
| Physical Post-CTS `SS` (`T=8ns`) | `64.52` / `64.52 MHz` | **`70.95 MHz`** | **`-6.43 MHz` (`-9.06%`)** | `g_arch_pc_w[2] -> u_bpu.t2_byp_v_q` |

---

## 5. Net Real-Time Throughput (`Score/MHz * TT Fmax`) & Real Silicon Energy vs `v4.6 B1`

> **Apples-to-Apples Power Scaling:** Both `v4.6 B1` (`87.00 mW` dyn @ `83.33 MHz` = `1.0440 mW/MHz`, `0.4851 mW` 3-rail leak -> `82.31 mW` @ `78.38 MHz` All / `100.50 mW` @ `95.80 MHz` R2R) and `W1.5-v5 ICS55` (`126.70 mW` dyn @ `125.00 MHz` = `1.0136 mW/MHz`, `0.4747 mW` 3-rail leak -> `120.03 mW` @ `117.95 MHz` All & R2R) are scaled linearly in dynamic power to their achieved `TT` Fmax plus verbatim 3-rail static leakage. `W1.5-v5` IPC rows are measured verbatim from our full-SoC `-DW15_DEFAULT_ASIC_ICS55_OPT -DICS55_POISON_INIT` Verilator run (`46/46 PASS`).

### CoreMark 1.0 Real-Time Throughput & Silicon Energy

| Workload | `v4.6` CM/MHz | `v5` OPT=1 CM/MHz | `v4.6 B1` Real-Time (All / R2R) | **`W1.5-v5` Real-Time (`117.95 MHz`)** | Gain vs `v4.6 B1` (All / R2R) | `v4.6 B1` Energy (`uJ/iter`, All) | **`W1.5-v5` Energy (`uJ/iter`)** | Energy Delta vs `v4.6` All | **`W1.5-v5` CM/mW** |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| CoreMark Native RV64 O2 (L0+L2) | `3.358` | `2.882` | `263.2` / `321.7` | **`339.9`** | **`+29.2%` / `+5.7%`** | `312.7` | **`353.1`** | `+12.9%` | **`2.832`** |
| CoreMark Native RV64 O3+B+Zicond (L0+L2) | `4.148` | `3.612` | `325.1` / `397.4` | **`426.0`** | **`+31.0%` / `+7.2%`** | `253.2` | **`281.7`** | `+11.3%` | **`3.549`** |
| CoreMark Chimera Wasm HW (R01==0) | `0.876` | `0.953` | `68.7` / `83.9` | **`112.4`** | **`+63.7%` / `+33.9%`** | `1198.8` | **`1067.8`** | `-10.9%` | **`0.937`** |
| CoreMark Chimera Thumb-2 HW (Cortex-M3) | `1.119` | `1.245` | `87.7` / `107.2` | **`146.8`** | **`+67.4%` / `+37.0%`** | `938.4` | **`817.4`** | `-12.9%` | **`1.223`** |
| CoreMark wasm3 (MIT, 181.6 KB heap) | `0.046` | `0.046` | `3.6` / `4.4` | **`5.4`** | **`+50.4%` / `+23.1%`** | `22800.6` | **`22105.0`** | `-3.1%` | **`0.045`** |

- **Chimera Wasm HW vs `wasm3` (MIT) on the exact same `W1.5-v5` 55 nm silicon (`117.95 MHz`, `120.03 mW`):** **`112.4 CM` (`1,067.8 uJ/iter`, `0 B` heap)** vs **`5.4 CM` (`22,105.0 uJ/iter`, `181.6 KB` heap)** = **`20.7x` higher real-time throughput and `20.7x` lower energy per iteration!**
- **Chimera Wasm HW vs `v4.6 B1`:** **`+63.7%` higher real-time CoreMark vs `v4.6 B1` All-Paths (`+33.9%` vs R2R)** with **`-10.9%` lower energy per CoreMark iteration** (`1,067.8` vs `1,198.8 uJ/iter`)!
- **Chimera Thumb-2 HW vs `v4.6 B1`:** **`+67.4%` higher real-time CoreMark vs `v4.6 B1` All-Paths (`+37.0%` vs R2R)** with **`-12.9%` lower energy per iteration** (`817.4` vs `938.4 uJ/iter`)!

### Dhrystone 2.2 Real-Time Throughput

| Workload | `v4.6` DMIPS/MHz | `v5` OPT=1 DMIPS/MHz | `v4.6 B1` Real-Time (All / R2R) | **`W1.5-v5` Real-Time (`117.95 MHz`)** | Gain vs `v4.6 B1` (All / R2R) |
|---|---:|---:|---:|---:|---:|
| Dhrystone 2.2 Native O2 (L0+L2) | `1.080` | `0.959` | `84.7` / `103.5` | **`113.1`** | **`+33.6%` / `+9.3%`** |
| Dhrystone 2.2 Native O3+B (L0+L2) | `1.118` | `0.980` | `87.6` / `107.1` | **`115.6`** | **`+31.9%` / `+7.9%`** |
| Dhrystone 2.2 Chimera Wasm HW | `0.282` | `0.336` | `22.1` / `27.0` | **`39.6`** | **`+79.3%` / `+46.7%`** |
| Dhrystone 2.2 Chimera Thumb-2 HW | `0.187` | `0.253` | `14.7` / `17.9` | **`29.8`** | **`+103.5%` / `+66.6%`** |
| Dhrystone 2.2 wasm3 (MIT, 122.3 KB heap) | `0.012` | `0.012` | `0.9` / `1.1` | **`1.4`** | **`+51.1%` / `+23.5%`** |

### 3D Graphics & Real GBA Emulation Real-Time FPS & Energy per Frame

| Workload | `v4.6` Cycles | `v5` OPT=1 Cycles | `v4.6 B1` FPS (All / R2R) | **`W1.5-v5` FPS (`117.95 MHz`)** | Gain vs `v4.6 B1` (All / R2R) | `v4.6 B1` Energy (`mJ/frame`, All) | **`W1.5-v5` Energy (`mJ/frame`)** |
|---|---:|---:|---:|---:|---:|---:|---:|
| 3D Cube Chimera Wasm HW (4386 px, V8 exact) | `836,275` | `711,723` | `93.73` / `114.56` | **`165.72`** | **`+76.8%` / `+44.7%`** | `0.878` | **`0.724`** |
| 3D Cube Native RV64IMAC (4386 px, V8 exact) | `434,997` | `519,709` | `180.19` / `220.23` | **`226.95`** | **`+26.0%` / `+3.1%`** | `0.457` | **`0.529`** |
| 3D Cube wasm3 (MIT, 83.3 KB heap, V8 exact) | `15,300,682` | `15,300,682` | `5.12` / `6.26` | **`7.71`** | **`+50.6%` / `+23.2%`** | `16.076` | **`15.568`** |
| GBA thumb.gba (2 frames, 11196 insns, r7=0) | `16,345,798` | `15,322,515` | `9.59` / `11.72` | **`15.40`** | **`+60.6%` / `+31.4%`** | `8.583` | **`7.794`** |
| GBA hello.gba (2 frames, 9677 insns, r7=0) | `15,766,512` | `14,756,864` | `9.94` / `12.15` | **`15.99`** | **`+60.9%` / `+31.6%`** | `8.281` | **`7.507`** |

- **3D Cube Chimera Wasm HW (`V8_EXACT`):** **`165.72 FPS`** (`0.724 mJ/frame`) vs `v4.6 B1`'s `93.73 FPS` All (`+76.8%` FPS, `-17.5%` energy/frame) and **`21.5x` faster than `wasm3` (`7.71 FPS`, `15.57 mJ/frame`)**!
- **Real GBA Emulation (`gba_emu.wasm`, `thumb.gba` `0x7CB92381`, `hello.gba` `0x9FBB1937`, `99.89%` 4K UOC hit rate):** **`15.39 FPS` / `15.99 FPS`** (`+60.5%` / `+60.8%` faster than `v4.6 B1` All-Paths, `-9.2%` / `-9.3%` lower energy/frame)!

---

## 6. Verification Gates & Red-Team Audit Closure Matrix (`#841` / `#842`)

### Functional, Security & Hygiene Verification (`PASS` 100%)

- **R01 Cleanliness:** `make r01` = **`0` hits** (`14` canonical files + `0` local `rtl/` hits); `pnr/icsprout55_v5_asic/rtl_asic_overrides/*.sv` = **`0` hits**.
- **Zero Middle Dot (`U+00B7`):** **`0` hits** across all `.sv`, `.v`, `.py`, `.md`, and `.json` deliverables.
- **Verilator `-Wall` Lint:** **`0` warnings, `0` errors** on untouched GW5A (`make lint`), `ASIC_ICS55_OPT=0`, and `ASIC_ICS55_OPT=1` + `-DICS55_POISON_INIT`.
- **Full-SoC Verilator Co-Simulation (`-DW15_DEFAULT_ASIC_ICS55_OPT -DICS55_POISON_INIT`, ALL 58 ECOS hard SRAMs initialized to `0xDEAD_BEEF...` at power-on):**
  - **`SUMMARY: 46 PASS, 0 FAIL`** (`288,545,476` cycles): BootROM CRC-32C, RV64A+Zabha+Zacas, Disaggregated Dual-Lane VPU/FPU `10/10 PASS` (`dual_gain=3.32x`, `fir_speedup=43.1x`, `wasm_f32=0x40EB78B4`), 3D Cube/Octahedron `V8_EXACT=PASS`, 4-Way CoreMark + Dhrystone `ALL_4WAY_BITEXACT PASS`, 4-Combo CacheBench + L0/DTCM (`10.23x`), FreeRTOS `RTBENCH PASS`, **6x3 Security Showdown (`6/6 HW_CONTAINED`, `canary_corrupt=0`, `rtos_alive=1`)**, **GBA `thumb.gba 0x7CB92381` (`r7=0`) & `hello.gba 0x9FBB1937` (`r7=0`) `GBA_WASM_V8_EXACT PASS`**, ST7735S LCD wire CRC-32C, USB 1.1, WS2812B NZR!
- **Bare-Metal `fast_ab` CPI Impact of `ASIC_PIPE_OPT=1` vs `OPT=0` (`28 PASS, 0 FAIL` each):** Native O2 `-14.2%`, Native O3 `-13.8%`, Chimera Wasm `-11.8%`, Chimera Thumb-2 `-15.0%`, 3D Cube Wasm `+12.1%` cycles (`+50.5%` physical TT All-Paths Fmax gain easily overcompensates the `-12%` to `-15%` IPC cost -> **`+29%` to `+77%` net real-time throughput gain**!).

### Red-Team Audit Closure Matrix (`w15-v5-audit-carbon` `#841` / `#842`)

| Audit ID | Finding | Disposition & Concrete Proof |
|---|---|---|
| **`[P1-2]`** | Cross-guest cold-RF register leak & 4-state `X`-prop in `mcu_id_rf_stage.sv` | **CLOSED.** Added `guest_init_q[479:0]` + `host_preload_b1_q[7:0]` + `host_preload_b2_q[31:0]` + `rf_wb_host_preload_q` (1-FF exact M-mode CSR `0x7C9` tag in `mcu_core_top.sv`). On `rst_i`, all 480 guest regs clear to `0`; on `chim_guest_flush_i`, all nested call frames (`Banks 3..15`) and all un-preloaded `Bank 1/2` regs scrub to `0` in 1 cycle while preserving Host-preloaded globals/args. Proven `46/46 PASS` with **`-DICS55_POISON_INIT`** (`0xDEAD_BEEF...` in all 58 hard SRAMs). |
| **`[P1-3]`** | Cold-cache 2-port alias livelock & `$fatal` in `mcu_id_rf_stage.sv` | **CLOSED.** Added 1-entry `cold_victim_v_q` / `cold_victim_addr_q[8:0]` / `cold_victim_dat_q[63:0]` bypass register checked alongside `cold_cache_q` across all 4 read ports and kept coherent on writes; removed `$fatal`. Guarantees `<= 2`-cycle forward progress on any 2-port cross-bank cold-cache alias. |
| **`[P1-6]`** | Flattened `u_chimera_fe` FFs missed by Native-Only ablation | **CLOSED.** Added `extract_chimera_fe_seq_names()` directly parsing synthesized Q-pin hierarchical nets (`6,147` FFs + SRAMs matched verbatim in `POST_PNR_ABLATION_FE_MATCHED` and `BUF_ABLATION_FE_MATCHED`, disclosing boundary `g_arch_pc_w[2]`). |
| **`[P2-1]`** | `sram_sleep_en_o` telemetry accuracy | **CLOSED.** Explicitly disclosed as active-low `CEB=1` idle standby (zero precharge switching), NOT array power-gating/retention. |
| **`[P2-2]`** | Unpredicated `mem_mul_nz_v_q` in `mcu_ex_stage.sv` | **CLOSED.** Appended `&& ex_pred_pass_c` to `mem_mul_nz_v_q` (`mcu_ex_stage.sv:754`). |
| **`[P2-3]`** | Hold repair safety margin across 4 corners | **CLOSED.** Two-tier hold repair (`0.075 / 0.065 ns` margins) achieved `0` hold violations across all 4 corners: `TT +0.090 ns`, `SS +0.069 ns`, `FF +0.060 ns`, `FF_HOT +0.080 ns` (`TNS = 0.000 ns`). |
| **`[P3-1]`** | Negative `arrival_ns` in parsed JSON paths | **CLOSED.** Fixed `parse_timing_paths()` (`elif "data arrival time" in ln and arr is None:`); all JSON setup paths record positive arrival times (e.g. `9.362 ns` TT, `16.885 ns` SS). |

---

## 7. SHA-256 Provenance Manifest

| File | SHA-256 |
|---|---|
| `pnr/icsprout55_v5_asic/rtl_asic_overrides/ics55_sram_1r1w_helpers.sv` | `2c7496bc4a691fa4d487d1b493ad166d2d05ac3956a9a5828102d05c3d185253` |
| `pnr/icsprout55_v5_asic/rtl_asic_overrides/ics55_sram_sim_models.sv` | `b3399f74ac42ab212199b3ed399055c700fde8356f9004e912b512be52a03891` |
| `pnr/icsprout55_v5_asic/rtl_asic_overrides/mcu_bpu.sv` | `af03d4286c2fd48c6d2f250aa61df318b5317bf86da518a232c1ef6aac8a16aa` |
| `pnr/icsprout55_v5_asic/rtl_asic_overrides/mcu_bsram_uoc.sv` | `e1e3100ecde9072697296e5a836c63e68ddb6285cdc6405a57197b3ad647871f` |
| `pnr/icsprout55_v5_asic/rtl_asic_overrides/mcu_chimera_fe.sv` | `fec0b495fb7454c3dec38f3e1896d8b30f7665903b9c2d592d53642519bbcfce` |
| `pnr/icsprout55_v5_asic/rtl_asic_overrides/mcu_core_top.sv` | `499404d67cb657bc364a1b0802670f0a9400d12eef691c818fbbf1c3dddcd4f8` |
| `pnr/icsprout55_v5_asic/rtl_asic_overrides/mcu_ex_stage.sv` | `89b889c686fd204fcbfd1013ec8aaea5704bc4b14c69f5347b77602df19ce569` |
| `pnr/icsprout55_v5_asic/rtl_asic_overrides/mcu_fpr_rf.sv` | `88bd77dfd39f177ba76b3d698fe77cef9c20da53d0526788f52270c42dc5cfcc` |
| `pnr/icsprout55_v5_asic/rtl_asic_overrides/mcu_icache_32k.sv` | `7927b189c09ea92b13d9a096f0a1d15dce9691b2f5b511de17e6c12d8ca83e32` |
| `pnr/icsprout55_v5_asic/rtl_asic_overrides/mcu_id_rf_stage.sv` | `1da49973e73f6ddd4be2b0c695258181a83e3568305343a2fa3e71424364868b` |
| `pnr/icsprout55_v5_asic/rtl_asic_overrides/mcu_if_stage.sv` | `bf2fd5f39e0db92f0528487f5b84d22401ca58018e84da04f3837ed149a0ee2d` |
| `pnr/icsprout55_v5_asic/rtl_asic_overrides/mcu_vpu_128.sv` | `60281d7c6057a3b9ed405a509e53f8f143abc6629e3aa262112eff82683e1620` |
| `pnr/icsprout55_v5_asic/rtl_asic_overrides/w4_tile_l0_data_ics55.sv` | `a8c5345b409cb2de7356bcdb8d878f78ab19053edefb253f7f91272f3d767c8e` |
| `pnr/icsprout55_v5_asic/lcu_kogge_stone.v` | `49146dffd240ccbcfb11d7d3527be7979229320404ef8503a733e0c258a98784` |
| `pnr/icsprout55_v5_asic/yosys_synth.log.xz` | `0583bd135bd01d5595c76fda0a16f498e67cd7566e225cd030923143c2d3279d` |
| `scripts/run_w15_v5_ics55_pnr_sta.py` | `1e9134ada71a91b29f5bbddd729290ecb24abec09b8ea0e920b88fab5124e329` |
| `pnr/icsprout55_v5_asic/svt_pnr/post_cts_sta/area.rpt` | `beafb3efbfb4c7ce87d2275bc056f6eb7ba59c1331387264c79427d0a04c0f95` |
| `pnr/icsprout55_v5_asic/svt_pnr/post_cts_sta/clock_skew_ff.rpt` | `b4934d2756784eed929513b218c5d08019918928ea3ac60787296aaa81e1a8ed` |
| `pnr/icsprout55_v5_asic/svt_pnr/post_cts_sta/clock_skew_ff_hot.rpt` | `c37aa3897c7219718f593fdb84639f98d214430a2cd3f0e7dfa7240391c810a7` |
| `pnr/icsprout55_v5_asic/svt_pnr/post_cts_sta/clock_skew_ss.rpt` | `cb2152f40148e6e2b5a16d31cf534458c44d7ddc0eedb54e5880a2087089dd87` |
| `pnr/icsprout55_v5_asic/svt_pnr/post_cts_sta/clock_skew_tt.rpt` | `becd4e1e727e8c87cd4ff3035ac5aad13413b59b1a002d0798dee1499840e456` |
| `pnr/icsprout55_v5_asic/svt_pnr/post_cts_sta/macro_signoff.rpt` | `88b4c3b154f7d8c88241e82670753540cabfa8b2c711d7ab02a2312415855a32` |
| `pnr/icsprout55_v5_asic/svt_pnr/post_cts_sta/mcu_core_top.sdc` | `9b38427c0f2eb7ca956530636959acee19f4cdac95d9511a13d819fc7a258069` |
| `pnr/icsprout55_v5_asic/svt_pnr/post_cts_sta/power_ff.rpt` | `dc0903dc1b0478d3370f28819b9cd5561db49affcdd11a33e5963615112415b9` |
| `pnr/icsprout55_v5_asic/svt_pnr/post_cts_sta/power_ff_hot.rpt` | `37498f45827315c8d516089bffae14a1e8e24d4811f0dc7d822211466a2cb452` |
| `pnr/icsprout55_v5_asic/svt_pnr/post_cts_sta/power_ss.rpt` | `bc24deeaf3b14daafbcea2c5789ccdeab71172063fcb37b7882993204ae03f66` |
| `pnr/icsprout55_v5_asic/svt_pnr/post_cts_sta/power_tt.rpt` | `32effad154c08acab5d9cb91c7028aa71689bb831d7d4dd1c454b4ccad87c45f` |
| `pnr/icsprout55_v5_asic/svt_pnr/post_cts_sta/timing_ablation_native_ss.rpt` | `55cbef320129f54999584750c137e799aa73131e20383166f504ab1b8a91ba54` |
| `pnr/icsprout55_v5_asic/svt_pnr/post_cts_sta/timing_ablation_native_tt.rpt` | `74c24663bc7e4f7130d6937d82a1befa1cfd671d31f3ed142810244a4e516ba1` |
| `pnr/icsprout55_v5_asic/svt_pnr/post_cts_sta/timing_hold_ff.rpt` | `77f877d38cdfb4dfa44b11d60c2ca93173cd201a833749fdf80f66a69585c23d` |
| `pnr/icsprout55_v5_asic/svt_pnr/post_cts_sta/timing_hold_ff_hot.rpt` | `5b47c99fe7740e0a0225ce094cc9fa9af62dd1ea31be7d372dd808dea4573d67` |
| `pnr/icsprout55_v5_asic/svt_pnr/post_cts_sta/timing_hold_ss.rpt` | `a7309487e4f942ee98fb9eabce5b8bc1c2d65e3dff86fdcef3b4cdf15c9e40a0` |
| `pnr/icsprout55_v5_asic/svt_pnr/post_cts_sta/timing_hold_tt.rpt` | `c7bdc661218271814591370ec7a7ce917abf04020b3ccb15af9371f7e1fb41eb` |
| `pnr/icsprout55_v5_asic/svt_pnr/post_cts_sta/timing_setup_ff.rpt` | `998ab7267976b1fa8d0de2b3946f373d95b7412f165ce28558c0c466cbc0387d` |
| `pnr/icsprout55_v5_asic/svt_pnr/post_cts_sta/timing_setup_ff_hot.rpt` | `9bf44a0c4e95a32cc360e1b971ab555842fef703ef35c89d2150d5d9e9ade9a4` |
| `pnr/icsprout55_v5_asic/svt_pnr/post_cts_sta/timing_setup_ss.rpt` | `f75a40ab52599be4a7c7d1060c2b2ad92564905e0123275e8f6de88087935214` |
| `pnr/icsprout55_v5_asic/svt_pnr/post_cts_sta/timing_setup_tt.rpt` | `175315d579171a9c0dbd39db5ba53c9ee727b99251ae22d1ee558fff4084621f` |
| `pnr/icsprout55_v5_asic/post_synth_buf_sta/sta_ablation_native_ss.rpt` | `95fad9944ab1380426b56b83a3a8bf8c4c1863563defeda5179400e599de251d` |
| `pnr/icsprout55_v5_asic/post_synth_buf_sta/sta_ablation_native_tt.rpt` | `1132830cfd5eda20d5aad7f189ac44633ea261ee0f9ca1141dd350287ea60d41` |
| `pnr/icsprout55_v5_asic/post_synth_buf_sta/sta_buf_hold_ff.rpt` | `d79732a0b10da9b0a10aa70af4719f3a5f8fce7d47f544783b9b7b908eacaa81` |
| `pnr/icsprout55_v5_asic/post_synth_buf_sta/sta_buf_hold_ff_hot.rpt` | `583b7567d48914fd7440a1f3e7a371825011f5799343c89acfdac8529a785171` |
| `pnr/icsprout55_v5_asic/post_synth_buf_sta/sta_buf_hold_ss.rpt` | `68feec46ebaeca1c0cfe38bb3272b655427cd1891fbf4bc623b5709099d2a932` |
| `pnr/icsprout55_v5_asic/post_synth_buf_sta/sta_buf_hold_tt.rpt` | `5a2670c2bc0c0efeabdcc6390f5c9489b1d5a13eb07e50feb7c767761c1be496` |
| `pnr/icsprout55_v5_asic/post_synth_buf_sta/sta_buf_power_ff.rpt` | `d478b2a56d0f7359f857942b94fde0dd869e5f6297ea6cc6521f0a48863469e5` |
| `pnr/icsprout55_v5_asic/post_synth_buf_sta/sta_buf_power_ff_hot.rpt` | `91545c4235ea36e65a761e23dadd8ea2530aea90d9606bfa58222d09830cf11f` |
| `pnr/icsprout55_v5_asic/post_synth_buf_sta/sta_buf_power_ss.rpt` | `511bd2721adb986d56022dfb517ead7510aeb1729e4474789485c4bc30852765` |
| `pnr/icsprout55_v5_asic/post_synth_buf_sta/sta_buf_power_tt.rpt` | `2e53cb6d952497c66bc93831251ed4e34d0a824f0a2ab6511090fac60d4a4406` |
| `pnr/icsprout55_v5_asic/post_synth_buf_sta/sta_buf_setup_ff.rpt` | `cca62ac67bda6dc5ba4aa65fdabeaf4ef29b060409d751c6379492325e0adbf4` |
| `pnr/icsprout55_v5_asic/post_synth_buf_sta/sta_buf_setup_ff_hot.rpt` | `a963d34643ac40cfbab4f35c628c5a2e111af48c51d2723b2f6cf4da29e567bb` |
| `pnr/icsprout55_v5_asic/post_synth_buf_sta/sta_buf_setup_ss.rpt` | `1f0e006e15b8356e496eabf7443f459075e62f9c16b0804e9993b5c68bf439e7` |
| `pnr/icsprout55_v5_asic/post_synth_buf_sta/sta_buf_setup_tt.rpt` | `2957b75cd555ed7088bcb0a036bb28097704217f2f0403fa7f14c9d1dbd3a3bf` |
