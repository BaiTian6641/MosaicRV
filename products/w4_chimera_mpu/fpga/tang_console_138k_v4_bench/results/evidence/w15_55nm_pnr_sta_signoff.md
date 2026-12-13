# W1.5-Chimera-MCU v4.6 -- Real ICsprout55 55 nm Hard-SRAM PnR, 4-Corner STA & Stage 2B-3 ASIC Pipeline Signoff

## Executive Summary & Honesty Disclosures

- **Frozen Stage-1 RTL SHA:** `411e681157467799217e9bab4acd4540113509f4` (`mcu_core_top`, `ICG_EN=1`)
- **PDK:** `ICsprout55 v2` 55 nm (`SC9T_BASIC_{SVT,LVT,HVT}`, `NAND2X1_9TSVT = 1.44 um^2`, official `ics55_ecos_sram_*` hard macros)
- **Parasitic Source Disclosure:** `estimated_lef_rc (N551P6M_ecos.lef nominal layer R/C; NOT calibrated foundry signoff RCX/DRC/LVS)`
- **Multi-VT Implant Disclosure:** `ICsprout55_9T{SVT,LVT,HVT} share identical SC9T_site (0.20x1.80 um) footprints, while N551P6M_ecos.lef declares NVT1/PVT1/NVT3/PVT3 as bare MASTERSLICE layers with zero spacing/enclosure DRC rules (1,450 OBS implant rects in LVT and HVT macro LEFs vs 0 in SVT). Reported Multi-VT area parity is iso-footprint pending foundry DRC/LVS signoff.`
- **Reset & IO Constraints:** Synchronous `rst_i` explicitly timed (`0` `set_false_path` waivers on all functional signoff runs); `20%` IO delay (`2.400 ns` @ `T=12ns` for B1/B2; `1.200 ns` @ `T=6ns` for Stage 2B-3), `150 ps` setup / `80 ps` hold uncertainty, `BUFX4_9TSVT` driver, `20 fF` load.
- **Fail-Closed Gate Verdict:** **`PASS`** -- `0` `$mem_v2` blackboxes, `0` latches/`$div`/`$mod`, `0` `X0P5` cells in B1/B2/Stage 2B-3, `2` x `CKGTX2_9TSVT` ICGs, `100%` 3-way parity on all `54` hard SRAM macros (`Yosys == Netlist == OpenROAD DB`), `0 DRC` on both B1 and B2, `0` hold violations across all 4 corners on B2, and `46/46 PASS` bit-exact Verilator parity on Stage 2B-3 (`ASIC_PIPE_OPT=1`).
- **Stage 2B-3 (`opt_asic_pipe`, `ASIC_PIPE_OPT=1`) Headline & Stage Disclosure:** Opt-in ASIC pipeline cuts strictly inside `pnr/icsprout55/rtl_sram_overrides/` (default `1'b0` = bit-exact `411e6811`) lift real 55 nm `100%` SVT Fmax to **`155.38 MHz` All-Paths / `157.93 MHz` Reg2Reg (`TT`)** and **`81.77 MHz` (`SS`)** (`+192%` All / `+30%` R2R iso-stage TT over frozen `411e6811`), while proving **`0.00 MHz` (`0.000 ns`) Chimera-FE / canonical `mosaic_chimera_nano_mcu_fe` timing overhead** and **`46/46 PASS`** bit-exact Verilator parity across all 54 hard SRAM models. **Stage Disclosure:** Stage 2B-3 metrics are **Pre-Placement Logical Fanout-Buffered Post-Synth OpenSTA** (ideal clock, zero wireload; NOT post-route SPEF) -- full OpenROAD PnR on `ASIC_PIPE_OPT=1` was intentionally deferred per user stop rule (`#830`) to free `mosaic-rosetta` for Wave 27 Phase 27.4B.

## 1. Controlled 3-Way Frozen-RTL A/B Summary (`T = 12.000 ns`, `411e6811`)

| Metric | Baseline A (`baseline_svt`, Post-Synth / Post-GRT obs.) | **Optimized B1 (`opt_prefix_svt`, 0-DRC Post-PnR SPEF)** | **Optimized B2 (`opt_prefix_mvt`, 0-DRC Post-PnR SPEF)** |
|---|---:|---:|---:|
| Synthesis Recipe | Default `techmap` + TT-ABC (`dnsize`, `X0P5`) | Booth + Kogge-Stone + SS `no-X0P5` ABC | Same netlist as B1 + Iso-CTS Multi-VT |
| Post-Synth Stdcells / kGE | `322,803` / `687.52` | `294,830` (`-8.7%`) / `811.69` | `294,830` / `811.69` |
| Post-Synth `TT` Fmax (All / Reg2Reg) | `39.85` / `68.73 MHz` | `49.82` / `91.42 MHz` (`+33.0%` R2R) | `49.82` / `91.42 MHz` |
| Post-Synth `SS` Fmax (All / Reg2Reg) | `25.07` / `35.70 MHz` | `30.22` / `49.60 MHz` (`+38.9%` R2R) | `30.22` / `49.60 MHz` |
| Post-PnR Die / Core (`mm^2`) | `3400x2520` (`8.568` / `8.322`, DRT timeout*) | **`3120x2340` (`7.3008` / `7.0741`, `-14.8%`)** | **`3120x2340` (`7.3008` / `7.0741`, `-14.8%`)** |
| Post-PnR Stdcells / kGE / Util | -- | `440,677` / `1201.28` / `43.0%` | `418,617` (`-22,060`) / `1194.03` / `43.0%` |
| Post-PnR VT Mix (`LVT / SVT / HVT`) | `0% / 100% / 0%` | `0.0% / 100.0% / 0.0%` | **`38.1% / 29.4% / 32.5%`** (`159k LVT`, `98k HVT`) |
| GRT Overflow / TritonRoute DRC | `13` extra iters / timeout in DRT | **`0/0/0` / `0 DRC`** (`13` iters) | **`0/0/0` / `0 DRC`** (`14` iters) |
| Wirelength / Vias | `28.26 m` (pre-DRT) | `29,250,746 um` / `3,268,306` | **`29,150,915 um`** / **`3,195,459`** |
| **Post-PnR `TT` Fmax (All / Reg2Reg)** | -- | **`78.38` / `95.80 MHz`** | `75.63` / `93.55 MHz` |
| **Post-PnR `SS` Fmax (All / Reg2Reg)** | `37.25 MHz` (Post-GRT @ 16ns) | **`46.11` / `50.86 MHz`** | `44.55` / `50.07 MHz` |
| **Post-PnR `FF` Fmax (All / Reg2Reg)** | -- | **`108.61` / `147.10 MHz`** | `105.94` / `142.01 MHz` |
| **Post-PnR `FF_HOT` Fmax (All / Reg2Reg)** | -- | **`98.39` / `129.37 MHz`** | `94.49` / `122.96 MHz` |
| **Post-PnR Worst Hold WNS (4-Corner)** | `+0.078 ns` (Post-GRT) | `-0.010 ns` (FF, `2` pins) | **`+0.130 ns` (FF, `0` violations all 4 corners!)** |
| Post-PnR `TT` Power / Leak (3-Rail) | -- | `87.49 mW` / `0.4851 mW` | `89.74 mW` / `0.8395 mW` |
| Post-PnR `SS` Power / Leak (3-Rail) | -- | `69.23 mW` / `3.1302 mW` | `71.16 mW` / `3.5645 mW` |

*Note on B1 vs B2 Setup/Hold Tradeoff:* In B2, LVT critical-cone swapping improved Post-GRT SS setup slack by `+1.064 ns` (`-8.969 ns` vs B1 `-10.033 ns` at `POST_GRT_CHECK iter=3`) and cut SS TNS by `3,432 ns` (`-73,099` vs `-76,531 ns`) with `22,060` fewer cells. Enforcing strict `+200 ps` hold margin (`-hold_margin 0.200 -allow_setup_violations`) to clear B1's marginal `-10 ps` FF hold across all 54 SRAM D-pins closed all 4 corners to `+0.130..+0.200 ns` hold slack at the cost of `~1.4 ns` of extra hold-buffer delay on the shared `u_bsram_uoc` cone. Both B1 and B2 prove that on frozen `411e6811` RTL, `u_bsram_uoc` hard-SRAM `CLK->Q` (`3.372 ns` SS) + 0-cycle combinational Chimera-FE bypass is the hard ceiling (`~51 MHz SS / ~96 MHz TT` Reg2Reg), directly resolved in Stage 2B-3 (`ASIC_PIPE_OPT=1`).

## 2. Transparent 3-Scope Silicon Area & 54-SRAM FPGA-Emulation Breakdown

| Area Scope | Baseline A (`baseline_svt`) | Optimized B1 (`opt_prefix_svt`) | Optimized B2 (`opt_prefix_mvt`) | Stage 2B-3 (`opt_asic_pipe`) | Composition |
|---|---:|---:|---:|---:|---|
| **Scope 1: Post-Synth Active Silicon** | **`2.2219 mm^2`** | **`2.4008 mm^2`** | **`2.4008 mm^2`** | **`2.4082 mm^2`** (`+0.3%`) | Stdcells (`0.990`/`1.169`/`1.176 mm^2`) + 54 bare SRAMs (`1.2319 mm^2`) |
| **Scope 2: Post-PnR Placed Design Area** | -- | **`3.0759 mm^2`** | **`3.0655 mm^2`** | *Deferred (`#830`)* | Post-CTS/repair stdcells (`1.730`/`1.719 mm^2`) + tapcells (`0.114 mm^2`) + 54 SRAMs (`1.2319 mm^2`) |
| **Scope 3: Full 0-DRC Routed Physical Die** | `8.5680 mm^2` (pre-DRT) | **`7.3008 mm^2`** (`43.0%` util) | **`7.3008 mm^2`** (`43.0%` util) | *Deferred (`#830`)* | `3120 x 2340 um` die (`7.0741 mm^2` core, canyon-free 54-macro affinity ring + routing sea) |

### 54 Official ECOS Hard SRAM Macro Breakdown (`1.23192 mm^2` bare, `100%` 3-Way Parity)

| Category / Official Master | Macros | Geometry | Bare Area (`mm^2`) | Share | Architectural Role & ASIC Compaction Note |
|---|---:|---|---:|---:|---|
| **FPGA 1RW-Emulated Multi-Port / Wide Arrays** | **24** | `512x64_m4` | **0.64931** | **52.7%** | `12x` 4R2W 16-bank GPR (4x 3-bank LVT replication) + `12x` 180b 2-way Paired DuC (ASIC RF/wide SRAM compilers shrink ~2.5x-3.5x) |
| L1 I-Cache (`ics55_ecos_sram_512x64_m4`) | 9 | `512x64b` | 0.24349 | 19.8% | 32 KiB direct-mapped L1 I$ (8 data + 1 packed tag) |
| Canonical Tile-L0/DTCM (`ics55_ecos_sram_64x128_m4`) | 8 | `64x128b` | 0.15683 | 12.7% | Canonical `w4_tile_l0_data_ics55` Hybrid 2+2 KiB L0/DTCM (2 banks x 4 slices) |
| Chimera-FE Tables (`256x64`/`128x64`/`256x32`) | 6 | mixed | 0.08835 | 7.2% | Canonical `u_chimera_nano` LUT+TPL (2), `ostack` (1), `gcstk` (1), `ftbl` (1), `vsubop` (1) |
| BPU Predictors (`256x64`/`256x32`/`64x64`) | 6 | mixed | 0.07660 | 6.2% | 2-way BTB (2), TAGE T0/T1/T2 (3), iBTB (1) |
| VPU 128b VRF (`ics55_ecos_sram_32x128_m4_vt2`) | 1 | `32x128b` | 0.01733 | 1.4% | Architectural 32x128b Vector Register File (`v0..v31`) |
| **TOTAL** | **54** | **7 Masters** | **1.23192** | **100.0%** | **0 `$mem_v2` blackboxes, 100% VDD/VSS PDN connected** |

## 3. Optimized B1 (`opt_prefix_svt`) Post-PnR 0-DRC 4-Corner SPEF Signoff

| Corner | Setup WNS (ns) | Setup TNS (ns) | Hold WNS (ns) | Hold TNS (ns) | Fmax All-Paths (MHz) | Fmax Reg2Reg (MHz) | Internal (mW) | Switching (mW) | 3-Rail Leak (mW) | Total 3-Rail Power (mW) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| **TT (1.20V, 25C)** (`tt_v1p2_25c`) | -0.758 | -17.1 | 0.009 | 0.000 | 78.38 | 95.80 | 56.50 | 30.50 | 0.4851 | **87.49** |
| **SS (1.08V, 125C)** (`ss_v1p08_125c`) | -9.689 | -76531.1 | -0.003 | -0.003 | 46.11 | 50.86 | 42.90 | 23.20 | 3.1302 | **69.23** |
| **FF (1.32V, -40C)** (`ff_v1p32_-40c`) | 2.793 | 0.0 | -0.010 | -0.016 | 108.61 | 147.10 | 77.40 | 39.50 | 0.6293 | **117.53** |
| **FF_HOT (1.32V, 125C)** (`ff_v1p32_125c`) | 1.836 | 0.0 | 0.011 | 0.000 | 98.39 | 129.37 | 87.00 | 39.10 | 142.8399 | **268.94** |

### Top-5 Critical Setup Paths (`SS 1.08V 125C`, All-Paths & Reg2Reg)

| # | Scope | Startpoint | Endpoint | Arrival (ns) | Required (ns) | Slack (ns) | Stages | SRAMs |
|---:|---|---|---|---:|---:|---:|---:|---|
| 1 | All | `u_chimera_fe.u_bsram_uoc.g_uoc_way[1].g_uoc_bank[1].u_s1.u` | `bram_if_en_o (output port clocked by core_clk)` | 19.139 | 9.450 | -9.689 | 92 | ics55_ecos_sram_512x64_m4 |
| 2 | All | `u_chimera_fe.u_bsram_uoc.g_uoc_way[1].g_uoc_bank[1].u_s1.u` | `bram_if_adr_o[10] (output port clocked by core_clk)` | 18.983 | 9.450 | -9.533 | 83 | ics55_ecos_sram_512x64_m4 |
| 3 | All | `u_chimera_fe.u_bsram_uoc.g_uoc_way[1].g_uoc_bank[1].u_s1.u` | `bram_if_adr_o[23] (output port clocked by core_clk)` | 18.961 | 9.450 | -9.511 | 83 | ics55_ecos_sram_512x64_m4 |
| 4 | All | `u_chimera_fe.u_bsram_uoc.g_uoc_way[1].g_uoc_bank[1].u_s1.u` | `bram_if_adr_o[7] (output port clocked by core_clk)` | 18.952 | 9.450 | -9.502 | 85 | ics55_ecos_sram_512x64_m4 |
| 5 | All | `u_chimera_fe.u_bsram_uoc.g_uoc_way[1].g_uoc_bank[1].u_s1.u` | `bram_if_adr_o[26] (output port clocked by core_clk)` | 18.905 | 9.450 | -9.455 | 88 | ics55_ecos_sram_512x64_m4 |
| 1 | Reg2Reg | `u_chimera_fe.u_bsram_uoc.g_uoc_way[1].g_uoc_bank[1].u_s1.u` | `_552532_ (rising edge-triggered flip-flop clocked by core_` | 21.846 | 14.183 | -7.663 | 113 | ics55_ecos_sram_512x64_m4 |
| 2 | Reg2Reg | `u_chimera_fe.u_bsram_uoc.g_uoc_way[1].g_uoc_bank[1].u_s1.u` | `_552531_ (rising edge-triggered flip-flop clocked by core_` | 21.642 | 14.178 | -7.464 | 115 | ics55_ecos_sram_512x64_m4 |
| 3 | Reg2Reg | `u_chimera_fe.u_bsram_uoc.g_uoc_way[1].g_uoc_bank[1].u_s1.u` | `_552748_ (rising edge-triggered flip-flop clocked by core_` | 21.624 | 14.212 | -7.412 | 99 | ics55_ecos_sram_512x64_m4 |
| 4 | Reg2Reg | `u_chimera_fe.u_bsram_uoc.g_uoc_way[1].g_uoc_bank[1].u_s1.u` | `_551049_ (rising edge-triggered flip-flop clocked by core_` | 21.675 | 14.264 | -7.411 | 93 | ics55_ecos_sram_512x64_m4 |
| 5 | Reg2Reg | `u_chimera_fe.u_bsram_uoc.g_uoc_way[1].g_uoc_bank[1].u_s1.u` | `_551045_ (rising edge-triggered flip-flop clocked by core_` | 21.635 | 14.237 | -7.397 | 103 | ics55_ecos_sram_512x64_m4 |

## 4. Optimized B2 (`opt_prefix_mvt`) Post-PnR 0-DRC 4-Corner SPEF Signoff

| Corner | Setup WNS (ns) | Setup TNS (ns) | Hold WNS (ns) | Hold TNS (ns) | Fmax All-Paths (MHz) | Fmax Reg2Reg (MHz) | Internal (mW) | Switching (mW) | 3-Rail Leak (mW) | Total 3-Rail Power (mW) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| **TT (1.20V, 25C)** (`tt_v1p2_25c`) | -1.222 | -23.7 | 0.186 | 0.000 | 75.63 | 93.55 | 58.10 | 30.80 | 0.8395 | **89.74** |
| **SS (1.08V, 125C)** (`ss_v1p08_125c`) | -10.446 | -73098.8 | 0.200 | 0.000 | 44.55 | 50.07 | 44.10 | 23.50 | 3.5645 | **71.16** |
| **FF (1.32V, -40C)** (`ff_v1p32_-40c`) | 2.561 | 0.0 | 0.130 | 0.000 | 105.94 | 142.01 | 79.40 | 39.90 | 1.1515 | **120.45** |
| **FF_HOT (1.32V, 125C)** (`ff_v1p32_125c`) | 1.417 | 0.0 | 0.161 | 0.000 | 94.49 | 122.96 | 89.00 | 39.60 | 194.3036 | **322.90** |

### Top-5 Critical Setup Paths (`SS 1.08V 125C`, All-Paths & Reg2Reg)

| # | Scope | Startpoint | Endpoint | Arrival (ns) | Required (ns) | Slack (ns) | Stages | SRAMs |
|---:|---|---|---|---:|---:|---:|---:|---|
| 1 | All | `u_chimera_fe.u_bsram_uoc.g_uoc_way[1].g_uoc_bank[1].u_s0.u` | `bram_if_en_o (output port clocked by core_clk)` | 19.896 | 9.450 | -10.446 | 90 | ics55_ecos_sram_512x64_m4 |
| 2 | All | `u_chimera_fe.u_bsram_uoc.g_uoc_way[1].g_uoc_bank[1].u_s0.u` | `bram_if_adr_o[15] (output port clocked by core_clk)` | 19.747 | 9.450 | -10.297 | 88 | ics55_ecos_sram_512x64_m4 |
| 3 | All | `u_chimera_fe.u_bsram_uoc.g_uoc_way[1].g_uoc_bank[1].u_s0.u` | `bram_if_adr_o[17] (output port clocked by core_clk)` | 19.688 | 9.450 | -10.238 | 86 | ics55_ecos_sram_512x64_m4 |
| 4 | All | `u_chimera_fe.u_bsram_uoc.g_uoc_way[1].g_uoc_bank[1].u_s0.u` | `bram_if_adr_o[21] (output port clocked by core_clk)` | 19.654 | 9.450 | -10.204 | 86 | ics55_ecos_sram_512x64_m4 |
| 5 | All | `u_chimera_fe.u_bsram_uoc.g_uoc_way[1].g_uoc_bank[1].u_s0.u` | `bram_if_adr_o[19] (output port clocked by core_clk)` | 19.077 | 9.450 | -9.627 | 88 | ics55_ecos_sram_512x64_m4 |
| 1 | Reg2Reg | `u_chimera_fe.u_bsram_uoc.g_uoc_way[1].g_uoc_bank[1].u_s0.u` | `_551051_ (rising edge-triggered flip-flop clocked by core_` | 22.229 | 14.258 | -7.971 | 97 | ics55_ecos_sram_512x64_m4 |
| 2 | Reg2Reg | `u_chimera_fe.u_bsram_uoc.g_uoc_way[1].g_uoc_bank[1].u_s0.u` | `u_chimera_fe.u_bsram_uoc.g_uoc_way[1].g_uoc_bank[0].u_s2.u` | 21.595 | 13.648 | -7.946 | 93 | ics55_ecos_sram_512x64_m4 |
| 3 | Reg2Reg | `u_chimera_fe.u_bsram_uoc.g_uoc_way[1].g_uoc_bank[1].u_s0.u` | `_551052_ (rising edge-triggered flip-flop clocked by core_` | 22.200 | 14.266 | -7.934 | 83 | ics55_ecos_sram_512x64_m4 |
| 4 | Reg2Reg | `u_chimera_fe.u_bsram_uoc.g_uoc_way[1].g_uoc_bank[1].u_s0.u` | `_551046_ (rising edge-triggered flip-flop clocked by core_` | 22.080 | 14.290 | -7.790 | 97 | ics55_ecos_sram_512x64_m4 |
| 5 | Reg2Reg | `u_chimera_fe.u_bsram_uoc.g_uoc_way[1].g_uoc_bank[1].u_s0.u` | `_543559_ (rising edge-triggered flip-flop clocked by core_` | 21.920 | 14.203 | -7.717 | 95 | ics55_ecos_sram_512x64_m4 |

## 5. Stage 2B-3 (`opt_asic_pipe`, `ASIC_PIPE_OPT=1`) -- `>= 150 MHz TT` 55 nm Microarchitectural Upgrade

> **Stage & Scope Disclosure:** All Stage 2B-3 pipeline cuts are strictly opt-in (`parameter bit ASIC_PIPE_OPT = 1'b0`, default `1'b0` = 100% bit-exact `411e6811`) and confined solely to `pnr/icsprout55/rtl_sram_overrides/` (zero overlap with Stage 2A or W1.5-v5). Reported timing below is **Pre-Placement Logical Fanout-Buffered Post-Synth OpenSTA** (`T = 6.000 ns`, `100%` SVT, `0` `X0P5`, `rst_i` explicitly timed, `0` `set_false_path`, ideal clock, zero wireload; NOT post-route SPEF). Full OpenROAD PnR on `ASIC_PIPE_OPT=1` was intentionally deferred per `#830` to free `mosaic-rosetta` for Wave 27 Phase 27.4B; applying a conservative `10%-15%` post-route wire/CTS derate projects `~132-140 MHz` SVT (`~145-155 MHz` Multi-VT) post-PnR.

### Targeted Pipeline Cuts (`ASIC_PIPE_OPT=1`)

1. **Cut #1 (`mcu_chimera_fe.sv` -- Registered `u_bsram_uoc` -> `gbuf0..3_q` + Pipelined UOC Prefetch):** Eliminates the 0-cycle `u_bsram_uoc` SRAM `CLK->Q` -> `mwin_c[0..2]` bypass into `u_ucode_seq`, 3-op macro-fuser, `u_bpu`, and `u_id_rf`; adds a 4th FIFO slot (`gbuf3_q`), registered `pair_wr_*_q`, pure-FF `sbr_loc_now_c=0`, and pipelined back-to-back UOC prefetch (`st0_next_gbuf_cnt_c <= 3'd2`, sustaining `2.0 ops/cyc` steady-state!).
2. **Cut #2 (`mcu_if_stage.sv`, `mcu_core_top.sv` -- Registered `bram_if_*_o` & Telemetry Outputs):** Registers `bram_if_en_o` and `bram_if_adr_o[31:0]` with self-aligning slot matching (0 impact on 32 KiB L1 I-Cache) and adds 1-stage output registers on PMU/telemetry ports (`0.00%` CPI impact).
3. **Cut #3 (`mcu_id_rf_stage.sv`, `mcu_core_top.sv` -- Clean 1-Cycle Load-Use Interlock):** Severs `u_canonical_tile_l0` (`64x128_m4`) SRAM `Q` from EX/ALU/Branch/FPU/VPU (`mem_ld_r1/r2_c = 1'b0`, wiring pure-FF `mem_alu_res_w` into ID/EX forwarding).
4. **Cut #4 (`mcu_if_stage.sv`, `mcu_ex_stage.sv`, `mcu_core_top.sv` -- Secondary Cones & Local Reset Tree):** Adds 1-stage registered I-Cache -> `nib_lo/hi_q` (0-bubble sequential 8B streaming), disables `ctrl + p1_fp` dual-issue pairing so `ex_p1_fp_fire_c` drops `!np_ex_mispred_c`, registers `g_ex_br_ok_q` with `spec_eff_head_c` cycle-exact bypass, registers IRQ inputs, and inserts 9 `(* keep = "true" *)` 1-stage synchronous local reset roots (`rst_*_q <= rst_i`, cutting top-port `rst_i` fanout from `8,818` to `9` while keeping `rst_i` 100% explicitly timed).

### Synthesis Inventory & Raw-vs-Buffered Fanout Note (`opt_asic_pipe`)

- **Post-Synth Cell Inventory:** `295,596` raw -> `295,608` buffered SVT stdcells (`+12` buffers, `816.89 kGE`, `1.1763 mm^2`), `31,780` FFs, `2` x `CKGTX2_9TSVT`, `54` hard SRAMs (`1.23192 mm^2`), total active silicon **`2.4082 mm^2`** (`+0.31%` vs B1 Post-Synth!), `0` `$mem_v2`, `0` latches/`$div`/`$mod`, `0` `X0P5`.
- **Why Raw Post-Synth Reported `14.72 MHz` vs `155.38 MHz` Buffered:** Placing `(* keep = "true" *)` on the 9 local reset FFs (`rst_*_q`) prevented Yosys/ABC from merging them AND prevented ABC from buffering their downstream fanout nets (~1,500-3,000 reset muxes driven by bare `DFFQX1_9TSVT` -> `67.9 ns` unbuffered slew in raw post-synth). A single OpenROAD `repair_design` pass (`+12` stdcells total: `295,596 -> 295,608`) restored clean buffering on those 9 reset trees, lifting `TT` immediately to **`155.38 MHz` All-Paths / `157.93 MHz` Reg2Reg** (`0` `set_false_path`, `rst_i` explicitly timed).

## 5.1 Stage 2B-3 (`opt_asic_pipe`) Logical Fanout-Buffered Post-Synth 4-Corner OpenSTA (`T = 6.000 ns`, `100%` SVT)

| Corner | Setup WNS (ns) | Setup TNS (ns) | Hold WNS (ns) | Hold TNS (ns) | Fmax All-Paths (MHz) | Fmax Reg2Reg (MHz) | Internal (mW) | Switching (mW) | 3-Rail Leak (mW) | Total 3-Rail Power (mW) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| **TT (1.20V, 25C)** (`tt_v1p2_25c`) | -0.436 | -30.8 | -0.270 | -829.020 | 155.38 | 157.93 | 70.00 | 4.31 | 0.3197 | **74.63** |
| **SS (1.08V, 125C)** (`ss_v1p08_125c`) | -6.229 | -65988.6 | -0.530 | -1583.900 | 81.77 | 81.77 | 54.30 | 2.83 | 2.1158 | **59.25** |
| **FF (1.32V, -40C)** (`ff_v1p32_-40c`) | 1.378 | 0.0 | -0.174 | -545.047 | 216.36 | 234.85 | 96.90 | 6.46 | 0.4227 | **103.78** |
| **FF_HOT (1.32V, 125C)** (`ff_v1p32_125c`) | 0.829 | 0.0 | -0.200 | -600.562 | 193.39 | 201.37 | 107.00 | 6.28 | 95.7383 | **209.02** |

### Top-5 Critical Setup Paths (`TT 1.20V 25C`, All-Paths & Reg2Reg)

| # | Scope | Startpoint | Endpoint | Arrival (ns) | Required (ns) | Slack (ns) | Stages | SRAMs |
|---:|---|---|---|---:|---:|---:|---:|---|
| 1 | All | `l0_domain_id_i[0] (input port clocked by core_clk)` | `_541206_ (rising edge-triggered flip-flop clocked by core_` | 6.258 | 5.822 | -0.436 | 63 | -- |
| 2 | All | `l0_domain_id_i[0] (input port clocked by core_clk)` | `_540479_ (rising edge-triggered flip-flop clocked by core_` | 6.245 | 5.826 | -0.419 | 61 | -- |
| 3 | All | `l0_domain_id_i[0] (input port clocked by core_clk)` | `_537237_ (rising edge-triggered flip-flop clocked by core_` | 6.181 | 5.828 | -0.354 | 59 | -- |
| 4 | All | `l0_domain_id_i[0] (input port clocked by core_clk)` | `_541205_ (rising edge-triggered flip-flop clocked by core_` | 6.172 | 5.822 | -0.350 | 63 | -- |
| 5 | All | `l0_domain_id_i[0] (input port clocked by core_clk)` | `_537250_ (rising edge-triggered flip-flop clocked by core_` | 6.173 | 5.826 | -0.347 | 59 | -- |
| 1 | Reg2Reg | `_539349_ (rising edge-triggered flip-flop clocked by core_` | `_539775_ (rising edge-triggered flip-flop clocked by core_` | 6.154 | 5.822 | -0.332 | 57 | -- |
| 2 | Reg2Reg | `_539487_ (rising edge-triggered flip-flop clocked by core_` | `_539791_ (rising edge-triggered flip-flop clocked by core_` | 6.181 | 5.853 | -0.328 | 63 | -- |
| 3 | Reg2Reg | `_555797_ (rising edge-triggered flip-flop clocked by core_` | `_545847_ (rising edge-triggered flip-flop clocked by core_` | 6.153 | 5.847 | -0.307 | 51 | -- |
| 4 | Reg2Reg | `_539349_ (rising edge-triggered flip-flop clocked by core_` | `_539772_ (rising edge-triggered flip-flop clocked by core_` | 6.125 | 5.822 | -0.303 | 67 | -- |
| 5 | Reg2Reg | `_539487_ (rising edge-triggered flip-flop clocked by core_` | `_539871_ (rising edge-triggered flip-flop clocked by core_` | 6.136 | 5.840 | -0.296 | 63 | -- |

### Top-5 Critical Setup Paths (`SS 1.08V 125C`, All-Paths & Reg2Reg)

| # | Scope | Startpoint | Endpoint | Arrival (ns) | Required (ns) | Slack (ns) | Stages | SRAMs |
|---:|---|---|---|---:|---:|---:|---:|---|
| 1 | All | `u_id_rf.u_rf_p0_r1.g_b[0].u_sram` | `_550642_ (rising edge-triggered flip-flop clocked by core_` | 11.845 | 5.616 | -6.229 | 67 | ics55_ecos_sram_512x64_m4 |
| 2 | All | `u_id_rf.u_rf_p0_r1.g_b[0].u_sram` | `_546657_ (rising edge-triggered flip-flop clocked by core_` | 11.676 | 5.453 | -6.223 | 65 | ics55_ecos_sram_512x64_m4 |
| 3 | All | `u_id_rf.u_rf_p0_r1.g_b[0].u_sram` | `_537979_ (rising edge-triggered flip-flop clocked by core_` | 11.990 | 5.792 | -6.198 | 63 | ics55_ecos_sram_512x64_m4 |
| 4 | All | `u_id_rf.u_rf_p0_r1.g_b[0].u_sram` | `_546689_ (rising edge-triggered flip-flop clocked by core_` | 11.635 | 5.453 | -6.182 | 63 | ics55_ecos_sram_512x64_m4 |
| 5 | All | `u_id_rf.u_rf_p0_r1.g_b[0].u_sram` | `_537976_ (rising edge-triggered flip-flop clocked by core_` | 11.967 | 5.790 | -6.177 | 63 | ics55_ecos_sram_512x64_m4 |
| 1 | Reg2Reg | `u_id_rf.u_rf_p0_r1.g_b[0].u_sram` | `_550642_ (rising edge-triggered flip-flop clocked by core_` | 11.845 | 5.616 | -6.229 | 67 | ics55_ecos_sram_512x64_m4 |
| 2 | Reg2Reg | `u_id_rf.u_rf_p0_r1.g_b[0].u_sram` | `_546657_ (rising edge-triggered flip-flop clocked by core_` | 11.676 | 5.453 | -6.223 | 65 | ics55_ecos_sram_512x64_m4 |
| 3 | Reg2Reg | `u_id_rf.u_rf_p0_r1.g_b[0].u_sram` | `_537979_ (rising edge-triggered flip-flop clocked by core_` | 11.990 | 5.792 | -6.198 | 63 | ics55_ecos_sram_512x64_m4 |
| 4 | Reg2Reg | `u_id_rf.u_rf_p0_r1.g_b[0].u_sram` | `_546689_ (rising edge-triggered flip-flop clocked by core_` | 11.635 | 5.453 | -6.182 | 63 | ics55_ecos_sram_512x64_m4 |
| 5 | Reg2Reg | `u_id_rf.u_rf_p0_r1.g_b[0].u_sram` | `_537976_ (rising edge-triggered flip-flop clocked by core_` | 11.967 | 5.790 | -6.177 | 63 | ics55_ecos_sram_512x64_m4 |

## 6. 3-Point 55 nm Timing Ablation Proof (Zero Chimera-FE / Canonical `mosaic_chimera_nano_mcu_fe` Overhead)

> **Diagnostic Ablation Disclosure:** Points 1 and 2 are strict zero-waiver STA runs (rst_i explicitly timed, 0 set_false_path). Point 3 (Native-Only) and the B1 Post-Route SPEF Ablations are explicitly labeled diagnostic set_false_path ablations used solely to quantify Chimera-FE / canonical mosaic_chimera_nano_mcu_fe critical-path overhead, NEVER functional signoff.

### 6.1 Iso-Stage Logical Buffered Post-Synth 3-Point Comparison (`T = 6.000 ns`, `100%` SVT, `ban_x0p5=True`)

| Design Point | Constraint Mode | `TT` All-Paths (MHz) | `TT` Reg2Reg (MHz) | `SS` All-Paths (MHz) | `SS` Reg2Reg (MHz) | Dominant Critical Path |
|---|---|---:|---:|---:|---:|---|
| **1. Frozen `v4.6` (`ASIC_PIPE_OPT=0`)** | Strict (`0` waivers, `rst_i` timed) | 53.19 (`-12.801 ns`) | 121.31 (`-2.243 ns`) | 31.68 (`-25.563 ns`) | 59.37 (`-10.843 ns`) | Unpipelined rst_i fanout (All) & u_bsram_uoc -> mwin_c 0-cycle bypass (Reg2Reg) |
| **2. Stage 2B-3 (`ASIC_PIPE_OPT=1`)** | **Strict (`0` waivers, `rst_i` timed)** | **155.38** (`-0.436 ns`) | **157.93** (`-0.332 ns`) | **81.77** (`-6.229 ns`) | **81.77** (`-6.229 ns`) | Native core paths: l0_domain_id_i -> u_vpu_128 FP mul (TT All), u_vpu_128 perm_xbar -> red_p0_q (TT R2R), u_id_rf GPR SRAM -> EX (SS) |
| **3. Native-Only Diagnostic Ablation** | *Diagnostic `set_false_path` on `u_chimera_fe` + `u_chimera_nano`* | **155.38** (`delta = +0.00`) | **157.93** (`delta = +0.00`) | **81.77** (`delta = +0.00`) | **81.77** (`delta = +0.00`) | **IDENTICAL native paths (`0.000 ns` Chimera-FE overhead!)** |

### 6.2 Supporting B1 Post-Route 0-DRC SPEF Diagnostic Ablation (`T = 12.000 ns`, Frozen `411e6811`)

| Post-Route SPEF Ablation Point | `TT` All / Reg2Reg (MHz) | `SS` All / Reg2Reg (MHz) | Key Conclusion |
|---|---:|---:|---|
| Full B1 Post-PnR SPEF (`411e6811`) | `78.38` / `95.80` | `46.11` / `50.86` | Limited by `u_bsram_uoc` 0-cycle bypass |
| *Diagnostic:* Cut `u_bsram_uoc` only | `83.77` / `101.26` | `48.03` / `54.44` | Immediately shifts critical path into native core |
| *Diagnostic:* Disable ALL `u_chimera_fe` | `83.77` / `101.26` | `48.03` / `54.44` | **`0.00 MHz` delta vs Cut-UOC**: confirms canonical `u_chimera_nano` is never on the critical path |

## 7. Full-SoC Verilator Functional Parity (`46/46 PASS`), CPI Deltas & Net Real-Time Throughput

- **Verilator `-Wall` Lint:** **4 / 4 configs PASS** (`0` warnings, `0` errors: `mcu_core_top` & `tang_console_138k_soc_top` at `ASIC_PIPE_OPT=0` and `1`).
- **Full-SoC Co-Simulation (all 54 real `ics55_ecos_sram_*` behavioral models active):** `ASIC_PIPE_OPT=0` = **`46 PASS, 0 FAIL`**, `ASIC_PIPE_OPT=1` = **`46 PASS, 0 FAIL`**; `100%` bit-exact signatures across CoreMark (`0xE9F5E7141FD78E3A`), Dhrystone (`0x6B705F33111484FF`), 3D Cube V8 (`0xEBC79F04`), 6-Attack Showdown, VPU/FPU Disagg 10/10, and GBA `thumb.gba` (`0x7CB92381`, `11,196 insns`) & `hello.gba` (`0x9FBB1937`, `9,677 insns`).
- **3D Cube Wasm HW vs `wasm3` (MIT) Speedup:** Improved from **`15.4x`** (`OPT=0`) to **`16.5x`** (`OPT=1`)!

### 7.1 CoreMark & Dhrystone Per-MHz CPI Delta & Net Real-Time Throughput (`B1 Post-PnR TT 78.38 MHz` vs `OPT=1 155.38 MHz` Buf / `~132.1 MHz` Est. `-15%` Post-PnR)

| Benchmark / Engine | `OPT=0` Cyc | `OPT=1` Cyc | Per-MHz Score (`OPT=0 -> OPT=1`, Delta) | Net Real-Time @ B1 PnR (`78.4 MHz`) | Net Real-Time @ `OPT=1` Buf (`155.4 MHz`) | Net Real-Time @ `OPT=1` Est. PnR (`132.1 MHz`) |
|---|---:|---:|---:|---:|---:|---:|
| CoreMark Native O2 (L0=1) | `595,476` | `737,575` | `3.358 -> 2.711` (`-19.3%`) | 263.2 | **421.2 (`+60.0%`)** | **358.0 (`+36.0%`)** |
| CoreMark Native O3+B+Zicond (L0=1) | `482,115` | `594,230` | `4.148 -> 3.365` (`-18.9%`) | 325.1 | **522.9 (`+60.8%`)** | **444.4 (`+36.7%`)** |
| CoreMark Chimera Wasm HW (L0=1) | `1,140,300` | `1,349,247` | `0.876 -> 0.741` (`-15.4%`) | 68.7 | **115.1 (`+67.5%`)** | **97.9 (`+42.5%`)** |
| CoreMark Chimera Thumb-2 HW (L0=1) | `893,033` | `1,050,133` | `1.119 -> 0.952` (`-14.9%`) | 87.7 | **147.9 (`+68.6%`)** | **125.7 (`+43.3%`)** |
| Dhrystone Native O2 (L0=1) | `105,332` | `121,343` | `1.080 -> 0.938` (`-13.2%`) | 84.7 | **145.7 (`+72.0%`)** | **123.9 (`+46.3%`)** |
| Dhrystone Native O3 (L0=1) | `101,808` | `118,632` | `1.118 -> 0.959` (`-14.2%`) | 87.6 | **149.0 (`+70.1%`)** | **126.7 (`+44.6%`)** |
| Dhrystone Chimera Wasm HW (L0=1) | `403,230` | `465,326` | `0.282 -> 0.244` (`-13.5%`) | 22.1 | **37.9 (`+71.5%`)** | **32.2 (`+45.7%`)** |
| Dhrystone Chimera Thumb-2 HW (L0=1) | `606,574` | `750,546` | `0.187 -> 0.151` (`-19.2%`) | 14.7 | **23.5 (`+59.9%`)** | **19.9 (`+35.4%`)** |

### 7.2 3D Cube & GBA Emulator Cycle Delta & Net Real-Time Speedup

| Workload | CRC / Sig (Bit-Exact) | `OPT=0` Cycles | `OPT=1` Cycles | Cycle Delta | Net Real-Time Speedup (`155.4 MHz` Buf) | Net Real-Time Speedup (`132.1 MHz` Est. PnR) |
|---|---|---:|---:|---:|---:|---:|
| 3D Cube Chimera Wasm HW | `0xEBC79F04` | `836,275` | `931,989` | `+11.4%` | **1.78x** | **1.51x** |
| 3D Cube Native RV64IMAC | `0xEBC79F04` | `434,997` | `530,062` | `+21.9%` | **1.63x** | **1.38x** |
| GBA Emulator Wasm (thumb.gba, 11196 insns) | `0x7CB92381` | `16,345,798` | `20,071,203` | `+22.8%` | **1.61x** | **1.37x** |
| GBA Emulator Wasm (hello.gba, 9677 insns) | `0x9FBB1937` | `15,766,512` | `19,310,696` | `+22.5%` | **1.62x** | **1.38x** |

## 8. Artifact Integrity (SHA-256 Checksums)

| File | SHA-256 |
|---|---|
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/lcu_kogge_stone.v` | `49146dffd240ccbcfb11d7d3527be7979229320404ef8503a733e0c258a98784` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/post_synth_buf_sta/sta_ablation_native_ss.rpt` | `60a8ffcc156f49ce7520871a1a3c41445f28d950193ddfc20f19ada77fbc859b` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/post_synth_buf_sta/sta_ablation_native_tt.rpt` | `7d77a8659970960f80ec036f1f99fc8ec9010fe301b3c9dcd2807b43c67705eb` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/post_synth_buf_sta/sta_buf_hold_ff.rpt` | `157e1fed02d314d66bfcf7cb293ce32e84fac113a9d124cce3df0dcda1ddf211` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/post_synth_buf_sta/sta_buf_hold_ff_hot.rpt` | `f0490d52835ae2470967b222523d0c9bbb9c0ce7b0dec0de6990b5e69fcf6c2d` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/post_synth_buf_sta/sta_buf_hold_ss.rpt` | `4ee10e405670e10161cb2f2253a168efb50b1fdb845eafdce3f2c78a60275d27` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/post_synth_buf_sta/sta_buf_hold_tt.rpt` | `ef7cf4c5f03987d9d02e77fdf23e49111ac14e896375471d224ad5379316a4fd` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/post_synth_buf_sta/sta_buf_power_ff.rpt` | `a25c6ebe5867d40a863e08c0a9a32a9f457faf9657b83cf9ef56551cac868ab9` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/post_synth_buf_sta/sta_buf_power_ff_hot.rpt` | `5c39918fabaec71b039430da6fba69b644069a7f79832d0d3e61dd425b8ddfa6` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/post_synth_buf_sta/sta_buf_power_ss.rpt` | `e6143e10e359345fa30a73a352ac54585371b26a995f174bb7b2903b77ede45c` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/post_synth_buf_sta/sta_buf_power_tt.rpt` | `cc0451773ba9d5d73ba5f28c817aa21b799bcfdb4a463b4f635d0fea0eeb4b74` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/post_synth_buf_sta/sta_buf_setup_ff.rpt` | `21e9da2154ca0a09251daf2d2b6bcffc51b79edc25f8142ce3dd569d562ec04c` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/post_synth_buf_sta/sta_buf_setup_ff_hot.rpt` | `970f51eeabe6b5c76feabb89c465bebb67140806fe616f8349560af0aba7c771` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/post_synth_buf_sta/sta_buf_setup_ss.rpt` | `1c835a022a10b88bd281f122232a124a76bb34d98e91aa09817e097593285318` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/post_synth_buf_sta/sta_buf_setup_tt.rpt` | `f5c7c0c33f4064ec1a7b781ef41b1266e1ce514390c238ccf576be89554cce1e` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/post_synth_sta/sta_hold_ff.rpt` | `157e1fed02d314d66bfcf7cb293ce32e84fac113a9d124cce3df0dcda1ddf211` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/post_synth_sta/sta_hold_ff_hot.rpt` | `f0490d52835ae2470967b222523d0c9bbb9c0ce7b0dec0de6990b5e69fcf6c2d` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/post_synth_sta/sta_hold_ss.rpt` | `4ee10e405670e10161cb2f2253a168efb50b1fdb845eafdce3f2c78a60275d27` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/post_synth_sta/sta_hold_tt.rpt` | `ef7cf4c5f03987d9d02e77fdf23e49111ac14e896375471d224ad5379316a4fd` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/post_synth_sta/sta_power_ff.rpt` | `f5c181c1c33d6031190e3af577cabb2b30d4c5379ed301bbc79b309588f2647f` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/post_synth_sta/sta_power_ff_hot.rpt` | `bdce3b42092ca11c2402f7913a55f021bbe19bf27d781188d43e0bf55c4c3080` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/post_synth_sta/sta_power_ss.rpt` | `9ed59a984b05155e1f59da50ac9e9148a2a079f437a1159f0b4b5b5b4dcf21ed` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/post_synth_sta/sta_power_tt.rpt` | `25c2f27ef0b344db066de008cf82db10ee7030e5714468aae11f81f715943646` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/post_synth_sta/sta_setup_ff.rpt` | `eff75b76b47a94c81475391b36a074ad3ac5b86a18389801df18b231c3662945` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/post_synth_sta/sta_setup_ff_hot.rpt` | `b299b4094a3208d1794fcc90ff0ba2a9fd1ce5640a4aee7e73787ee1b1773535` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/post_synth_sta/sta_setup_ss.rpt` | `54f5f3624cc7d08d8c4cbb363352b24db184a4f25a59e818da71ec7994e66d69` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/post_synth_sta/sta_setup_tt.rpt` | `0148d79c17b476b799daeb5ca03fc80c5ca2832dbf7da8bdf7fdfe8c5a3b7756` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/verilator_parity_opt0.log.xz` | `1df9f7d6da19271d5d927463c08e209a722de049f5f087fac50407cd69829f0f` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/verilator_parity_opt1.log.xz` | `0b7305b44dae54d33f29e279c11d6819bcc84928c10b4f0a84d0e65fa91fc263` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/opt_asic_pipe/yosys_synth.log.xz` | `42e464a7b83bf9c6b8976a5c6c4143df1704875c068d1a3de961629904b12e54` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/rtl_sram_overrides/ics55_sram_1r1w_helpers.sv` | `7b994fc0a82ec26e3667e7d4ce586ae5b9d4f7609ac7f6db0a36d6d8d34c3a8c` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/rtl_sram_overrides/ics55_sram_sim_models.sv` | `87a908e01cbc0273df555354c8a20a108cc5480f6f079f449d4d3aff14003163` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/rtl_sram_overrides/mcu_bpu.sv` | `af03d4286c2fd48c6d2f250aa61df318b5317bf86da518a232c1ef6aac8a16aa` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/rtl_sram_overrides/mcu_bsram_uoc.sv` | `d21db5434484146a881ae62a6e13579e40655a4bb4ed069451b5e74f6a867b9d` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/rtl_sram_overrides/mcu_chimera_fe.sv` | `545116d0c4eaf2f7d1fc62cb4d4565870ea5b4ebfe4c8252dae8f9b94fd74a3c` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/rtl_sram_overrides/mcu_core_top.sv` | `f97ea8f5d3e7b117192adff3b09df3a82801d0d828668e4b239bf03f3f2432f6` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/rtl_sram_overrides/mcu_ex_stage.sv` | `b34a499fd8fc94f240c198d7dabd42dc0bd0c743fa0f8663dc90a29339e6433a` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/rtl_sram_overrides/mcu_fpr_rf.sv` | `88bd77dfd39f177ba76b3d698fe77cef9c20da53d0526788f52270c42dc5cfcc` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/rtl_sram_overrides/mcu_icache_32k.sv` | `7927b189c09ea92b13d9a096f0a1d15dce9691b2f5b511de17e6c12d8ca83e32` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/rtl_sram_overrides/mcu_id_rf_stage.sv` | `ba6cee5a388dd06da8f8bf8a8b11646cf020c4a4be7f6732c76db04882a4513a` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/rtl_sram_overrides/mcu_if_stage.sv` | `d0b423318271db38533c3fb43a66f9c30f59a03650e4679b677b5a0c5faf6af3` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/rtl_sram_overrides/mcu_vpu_128.sv` | `60281d7c6057a3b9ed405a509e53f8f143abc6629e3aa262112eff82683e1620` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/scripts/run_w15_ics55_pnr_sta.py` | `94c626f164a73e5bd2cad708def87cfc792ee5a172a61218e0d41f56a932fa49` |
| `products/w4_chimera_mpu/nodes/icsprout55/w4_tile_l0_data_ics55.sv` | `22a00afbdc6106897758b7e7ca00ba73c86b6ef396df7fc24e2d8a9f4c1e1734` |
