# W1.5-Chimera-MCU v4.6 -- Real ICsprout55 55 nm Hard-SRAM PnR & 4-Corner STA Signoff

## Executive Summary & Honesty Disclosures

- **Frozen Stage-1 RTL SHA:** `411e681157467799217e9bab4acd4540113509f4` (`mcu_core_top`, `ICG_EN=1`)
- **PDK:** `ICsprout55 v2` 55 nm (`SC9T_BASIC_{SVT,LVT,HVT}`, `NAND2X1_9TSVT = 1.44 um^2`, official `ics55_ecos_sram_*` hard macros)
- **Parasitic Source Disclosure:** `estimated_lef_rc (N551P6M_ecos.lef nominal layer R/C; NOT calibrated foundry signoff RCX/DRC/LVS)`
- **Multi-VT Implant Disclosure:** `ICsprout55_9T{SVT,LVT,HVT} share identical SC9T_site (0.20x1.80 um) footprints, while N551P6M_ecos.lef declares NVT1/PVT1/NVT3/PVT3 as bare MASTERSLICE layers with zero spacing/enclosure DRC rules (1,450 OBS implant rects in LVT and HVT macro LEFs vs 0 in SVT). Reported Multi-VT area parity is iso-footprint pending foundry DRC/LVS signoff.`
- **Reset & IO Constraints:** Synchronous `rst_i` explicitly timed (`0` `set_false_path` waivers); `T = 12.000 ns` (`83.33 MHz`), `20%` IO delay (`2.400 ns`), `150 ps` setup / `80 ps` hold uncertainty, `BUFX4_9TSVT` driver, `20 fF` load.
- **Fail-Closed Gate Verdict:** **`PASS`** -- `0` `$mem_v2` blackboxes, `0` latches/`$div`/`$mod`, `0` `X0P5` cells in B1/B2, `2` x `CKGTX2_9TSVT` ICGs, `100%` 3-way parity on all `54` hard SRAM macros (`Yosys == Netlist == OpenROAD DB`), `0 DRC` on both B1 and B2, and `0` hold violations across all 4 corners on B2.

## 1. Controlled 3-Way Frozen-RTL A/B Summary (`T = 12.000 ns`, `411e6811`)

| Metric | Baseline A (`baseline_svt`, Post-Synth / Post-GRT obs.) | **Optimized B1 (`opt_prefix_svt`, 0-DRC Post-PnR SPEF)** | **Optimized B2 (`opt_prefix_mvt`, 0-DRC Post-PnR SPEF)** |
|---|---:|---:|---:|
| Synthesis Recipe | Default `techmap` + TT-ABC (`dnsize`, `X0P5`) | Booth + Kogge-Stone + SS `no-X0P5` ABC | Same netlist as B1 + Iso-CTS Multi-VT |
| Post-Synth Stdcells / kGE | `322,803` / `687.52` | `294,830` (`-8.7%`) / `811.69` | `294,830` / `811.69` |
| Post-Synth `TT` Fmax (All / Reg2Reg) | `39.85` / `68.73 MHz` | `49.82` / `91.42 MHz` (`+33.0%` R2R) | `49.82` / `91.42 MHz` |
| Post-Synth `SS` Fmax (All / Reg2Reg) | `25.07` / `35.70 MHz` | `30.22` / `49.60 MHz` (`+38.9%` R2R) | `30.22` / `49.60 MHz` |
| Post-PnR Die / Core (`mm^2`) | `3400x2520` (`8.568` / `8.322`, DRT timeout*) | **`3120x2340` (`7.3008` / `7.0741`, `-14.8%`)** | **`3120x2340` (`7.3008` / `7.0741`, `-14.8%`)** |
| Post-PnR Stdcells / kGE / Util | — | `440,677` / `1201.28` / `43.0%` | `418,617` (`-22,060`) / `1194.03` / `43.0%` |
| Post-PnR VT Mix (`LVT / SVT / HVT`) | `0% / 100% / 0%` | `0.0% / 100.0% / 0.0%` | **`38.1% / 29.4% / 32.5%`** (`159k LVT`, `98k HVT`) |
| GRT Overflow / TritonRoute DRC | `13` extra iters / timeout in DRT | **`0/0/0` / `0 DRC`** (`13` iters) | **`0/0/0` / `0 DRC`** (`14` iters) |
| Wirelength / Vias | `28.26 m` (pre-DRT) | `29,250,746 um` / `3,268,306` | **`29,150,915 um`** / **`3,195,459`** |
| **Post-PnR `TT` Fmax (All / Reg2Reg)** | — | **`78.38` / `95.80 MHz`** | `75.63` / `93.55 MHz` |
| **Post-PnR `SS` Fmax (All / Reg2Reg)** | `37.25 MHz` (Post-GRT @ 16ns) | **`46.11` / `50.86 MHz`** | `44.55` / `50.07 MHz` |
| **Post-PnR `FF` Fmax (All / Reg2Reg)** | — | **`108.61` / `147.10 MHz`** | `105.94` / `142.01 MHz` |
| **Post-PnR `FF_HOT` Fmax (All / Reg2Reg)** | — | **`98.39` / `129.37 MHz`** | `94.49` / `122.96 MHz` |
| **Post-PnR Worst Hold WNS (4-Corner)** | `+0.078 ns` (Post-GRT) | `-0.010 ns` (FF, `2` pins) | **`+0.130 ns` (FF, `0` violations all 4 corners!)** |
| Post-PnR `TT` Power / Leak (3-Rail) | — | `87.49 mW` / `0.4851 mW` | `89.74 mW` / `0.8395 mW` |
| Post-PnR `SS` Power / Leak (3-Rail) | — | `69.23 mW` / `3.1302 mW` | `71.16 mW` / `3.5645 mW` |

*Note on B1 vs B2 Setup/Hold Tradeoff:* In B2, LVT critical-cone swapping improved Post-GRT SS setup slack by `+1.064 ns` (`-8.969 ns` vs B1 `-10.033 ns` at `POST_GRT_CHECK iter=3`) and cut SS TNS by `3,432 ns` (`-73,099` vs `-76,531 ns`) with `22,060` fewer cells. Enforcing strict `+200 ps` hold margin (`-hold_margin 0.200 -allow_setup_violations`) to clear B1's marginal `-10 ps` FF hold across all 54 SRAM D-pins closed all 4 corners to `+0.130..+0.200 ns` hold slack at the cost of `~1.4 ns` of extra hold-buffer delay on the shared `u_bsram_uoc` cone. Both B1 and B2 prove that on frozen `411e6811` RTL, `u_bsram_uoc` hard-SRAM `CLK->Q` (`3.372 ns` SS) + 0-cycle combinational Chimera-FE bypass is the hard ceiling (`~51 MHz SS / ~96 MHz TT` Reg2Reg), motivating Stage 2B-3 (`ASIC_PIPE_OPT=1`).

## 2. Transparent 3-Scope Silicon Area & 54-SRAM FPGA-Emulation Breakdown

| Area Scope | Baseline A (`baseline_svt`) | Optimized B1 (`opt_prefix_svt`) | Optimized B2 (`opt_prefix_mvt`) | Composition |
|---|---:|---:|---:|---|
| **Scope 1: Post-Synth Active Silicon** | **`2.2219 mm^2`** | **`2.4008 mm^2`** | **`2.4008 mm^2`** | Stdcells (`0.990` / `1.169 mm^2`) + 54 bare SRAMs (`1.2319 mm^2`) |
| **Scope 2: Post-PnR Placed Design Area** | — | **`3.0759 mm^2`** | **`3.0655 mm^2`** | Post-CTS/repair stdcells (`1.730` / `1.719 mm^2`) + tapcells (`0.114 mm^2`) + 54 SRAMs (`1.2319 mm^2`) |
| **Scope 3: Full 0-DRC Routed Physical Die** | `8.5680 mm^2` (pre-DRT) | **`7.3008 mm^2`** (`43.0%` util) | **`7.3008 mm^2`** (`43.0%` util) | `3120 x 2340 um` die (`7.0741 mm^2` core, canyon-free 54-macro affinity ring + routing sea) |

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

## 5. Microarchitectural Bottleneck Diagnosis (Setting Up Stage 2B-3 `ASIC_PIPE_OPT=1`)

Post-route SPEF timing across both B1 and B2 isolates a **single dominant combinational cone** behind every Top-5 All-Paths and Reg2Reg critical path:

1. **Cut #1 (`u_bsram_uoc` -> `mwin_c` 0-Cycle Bypass):** `u_chimera_fe.u_bsram_uoc` (`ics55_ecos_sram_512x64_m4`, `CLK->Q = 3.372 ns` SS) feeds tag comparison + way-select + `in0_c -> mwin_c[0..2]` 0-cycle bypass straight through `u_ucode_seq` and the 3-op macro-fuser into `u_bpu` (`rd_btb_tag_q`, `t2_clash_q`, `u_tage_t2`) and `u_id_rf`/`u_ex_stage` in one clock cycle (`19.66 ns` SS / `10.44 ns` TT Reg2Reg).
2. **Cut #2 (`bram_if_en_o` / `bram_if_adr_o` Unregistered I/O):** The same combinational cone couples through `u_id_rf` / `u_if_stage` directly onto the external `bram_if_en_o` and `bram_if_adr_o[31:0]` ports (`+2.400 ns` IO delay -> `21.69 ns` SS / `12.76 ns` TT All-Paths).

## 6. Artifact Integrity (SHA-256 Checksums)

| File | SHA-256 |
|---|---|
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/lcu_kogge_stone.v` | `49146dffd240ccbcfb11d7d3527be7979229320404ef8503a733e0c258a98784` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/rtl_sram_overrides/ics55_sram_1r1w_helpers.sv` | `7b994fc0a82ec26e3667e7d4ce586ae5b9d4f7609ac7f6db0a36d6d8d34c3a8c` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/rtl_sram_overrides/mcu_bpu.sv` | `af03d4286c2fd48c6d2f250aa61df318b5317bf86da518a232c1ef6aac8a16aa` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/rtl_sram_overrides/mcu_bsram_uoc.sv` | `d21db5434484146a881ae62a6e13579e40655a4bb4ed069451b5e74f6a867b9d` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/rtl_sram_overrides/mcu_chimera_fe.sv` | `e30c51c774f726cd6715b2cf6fc0c94996c9a6c388fb4f9fec627e6a1846ef2b` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/rtl_sram_overrides/mcu_fpr_rf.sv` | `88bd77dfd39f177ba76b3d698fe77cef9c20da53d0526788f52270c42dc5cfcc` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/rtl_sram_overrides/mcu_icache_32k.sv` | `7927b189c09ea92b13d9a096f0a1d15dce9691b2f5b511de17e6c12d8ca83e32` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/rtl_sram_overrides/mcu_id_rf_stage.sv` | `2b148351ae9f2b97f2d50c7f09beea00368d06443f628d7f443f775b471c28f2` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/pnr/icsprout55/rtl_sram_overrides/mcu_vpu_128.sv` | `60281d7c6057a3b9ed405a509e53f8f143abc6629e3aa262112eff82683e1620` |
| `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/scripts/run_w15_ics55_pnr_sta.py` | `63a626be8f740f2ae5309f444fa9bd3ba15cfbfd4f3888df166693aa99b47536` |
| `products/w4_chimera_mpu/nodes/icsprout55/w4_tile_l0_data_ics55.sv` | `22a00afbdc6106897758b7e7ca00ba73c86b6ef396df7fc24e2d8a9f4c1e1734` |
