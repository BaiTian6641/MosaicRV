# MosaicRV Wave 23 Showcase (Wave 22 Flagship Macros) — OpenROAD + OpenRCX SPEF 0-DRC / 0-Hold Signoff Report

> **Honest Physical Attribution (`docs/validation-plan.md` §10.3 & Astra §5/§8):** Every number in this report is 100% real measured post-route output from native host Yosys `read_slang` (`Yosys 0.69+post`, git `143eb14f9`, `--single-unit -DSYNTHESIS`, `OMP_NUM_THREADS=1`, `0` `$dlatch`/`$mod`/`$div`, Kogge-Stone parallel-prefix `lcu_kogge_stone.v`, `dont_use`-filtered Liberty, delay-driven `abc`, `hilomap`) followed by OpenROAD (`openroad/orfs:latest` image `sha256:b7be8a1b7be7`, `THREADS=4`, sequential 1 macro at a time) through Floorplan → Explicit 4-Edge Perimeter Pin Placement (`0` unmatched port bits) → Timing- & Routability-Driven Global Placement → `repair_tie_fanout` → `repair_design` → Clock Tree Synthesis (CTS) → Post-CTS Setup/Hold Repair → Global Route → Post-GRT Incremental Repair → TritonRoute Detailed Route (**`0` DRC violations**) → OpenRCX SPEF Parasitic Extraction → Post-Route STA & Liberty Power (`0.20 ns`/`0.06 ns` IHP and `0.08 ns`/`0.03 ns` Nangate45 setup/hold clock uncertainty).
>
> **Reset Constraint Rigor:** Zero `set_false_path` constraints are applied on any data, configuration, or synchronous-reset path. All three synchronous-reset macros (`mosaic_chimera_vm_fetch`, `mosaic_aux6_rename`, `mosaic_smt_shared_ctrl`) fully time-constrain `rst_n_i` with `set_input_delay` (`0` `set_false_path` lines). Only `mosaic_cfi_unit` (asynchronous active-low `always_ff @(posedge clk or negedge rst_n)`) carries `set_false_path -from [get_ports rst_n]`.
>
> **Power Activity Disclosure:** All reported `Internal`, `Switching`, `Leakage`, and `Total` power values are measured by OpenSTA `report_power` against extracted OpenRCX SPEF parasitics using **OpenSTA default vectorless switching activity (`0.10` toggle/period, no VCD/SAIF waveform)**.
>
> **Wave 23 Track 23-C Cross-PDK Signoff Milestone:** All **8/8 runs** (`4` Wave 22 flagship macros × `2` open-source PDKs: **IHP 130nm BiCMOS SG13G2** and **Nangate45 45nm**) passed the hardened fail-closed Astra §5 signoff gate (`0` TritonRoute DRC violations, `setup_WNS > 0` with `setup_TNS = 0.0 ns`, `hold_WNS > 0` with `hold_TNS = 0.0 ns`, full OpenRCX SPEF extraction) within **`3.15 MiB`** total directory footprint (`2.85 MiB` `.xz`/`.gz` compressed archives, strictly `< 10 MiB`).

## 1. IHP 130nm BiCMOS SG13G2 (`ihp_sg13g2`, 1.20V TT 25°C, `Metal2–Metal5`, `sg13g2_nand2_1 = 7.2576 µm²`)

| Hardened Macro | Instances | FFs | Cell Area (`µm²`) | Gate Equiv (`kGE`) | Die Size (`µm × µm`) | Die Area (`mm²`) | Final Util | DRC | Wirelength (`mm`) | Vias | Signoff SDC (`MHz`) | Post-Route R2R (`ns`) | Post-Route `Fmax` (`MHz`) | Setup WNS / TNS (`ns`) | Hold WNS Full / R2R (`ns`) | Clk Skew (`ns`) | Power (`mW`, vectorless) | Perimeter Pins (W / E / N / S) |
|---|---:|---:|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---|---|---:|---:|---|
| **`mosaic_chimera_vm_fetch`** (`8B/32B`) | 10,391 | 796 | 145,384.0 | **20.03** | `607.49 × 607.49` | **0.36904** | 43.0% | **0** | 716.809 | 73,517 | 250.0 | 3.557 | **281.1** | **+0.393 / 0.0** | **+0.232 / +0.232** | 0.250 | **23.60** `@250.0` | 247 / 367 / 269 / 246 (**1,129**) |
| **`mosaic_aux6_rename`** (`2T/16P/8C`) | 8,962 | 428 | 105,979.0 | **14.60** | `534.34 × 534.34` | **0.28552** | 41.0% | **0** | 572.323 | 71,457 | 166.7 | 5.569 | **179.6** | **+0.202 / 0.0** | **+0.215 / +0.215** | 0.260 | **9.71** `@166.7` | 94 / 61 / 81 / 47 (**283**) |
| **`mosaic_smt_shared_ctrl`** (`2T`) | 648 | 26 | 7,555.0 | **1.04** | `161.68 × 161.68` | **0.02614** | 42.0% | **0** | 23.964 | 4,010 | 277.8 | 2.770 | **361.0** | **+0.169 / 0.0** | **+0.262 / +0.262** | 0.210 | **1.01** `@277.8` | 70 / 61 / 61 / 45 (**237**) |
| **`mosaic_cfi_unit`** (`64b/16D`) | 7,311 | 1,418 | 158,740.0 | **21.87** | `653.25 × 653.25` | **0.42673** | 40.0% | **0** | 646.236 | 57,079 | 217.4 | 3.736 | **267.7** | **+0.212 / 0.0** | **+0.249 / +0.249** | 0.270 | **37.60** `@217.4` | 285 / 202 / 260 / 145 (**892**) |

### IHP SG13G2 Power (Vectorless OpenSTA), OpenRCX Parasitics & Metal Stack Usage

| Hardened Macro | Internal (`mW`) | Switching (`mW`) | Leakage (`mW`) | Total (`mW`) | OpenRCX Nets | OpenRCX R-Segs | Coupling Caps | Wirelength by Layer (`Metal2` / `Metal3` / `Metal4` / `Metal5`, `µm`) |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| **`mosaic_chimera_vm_fetch`** | 18.900 | 4.730 | 0.00205 | **23.60** | 10,745 | 63,681 | 108,676 | `270,723` / `324,639` / `81,351` / `40,095` |
| **`mosaic_aux6_rename`** | 7.370 | 2.340 | 0.00142 | **9.71** | 8,983 | 58,993 | 105,630 | `221,427` / `242,980` / `82,514` / `25,401` |
| **`mosaic_smt_shared_ctrl`** | 0.642 | 0.364 | 0.00010 | **1.01** | 756 | 3,607 | 5,232 | `10,804` / `12,252` / `908` / `0` |
| **`mosaic_cfi_unit`** | 29.900 | 7.700 | 0.00222 | **37.60** | 7,647 | 49,925 | 84,326 | `266,010` / `308,261` / `50,932` / `21,032` |

## 2. Nangate45 45nm Open Cell Library (`nangate45`, 1.10V TT 25°C, `metal2–metal10`, `NAND2_X1 = 0.798 µm²`)

| Hardened Macro | Instances | FFs | Cell Area (`µm²`) | Gate Equiv (`kGE`) | Die Size (`µm × µm`) | Die Area (`mm²`) | Final Util | DRC | Wirelength (`mm`) | Vias | Signoff SDC (`MHz`) | Post-Route R2R (`ns`) | Post-Route `Fmax` (`MHz`) | Setup WNS / TNS (`ns`) | Hold WNS Full / R2R (`ns`) | Clk Skew (`ns`) | Power (`mW`, vectorless) | Perimeter Pins (W / E / N / S) |
|---|---:|---:|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---|---|---:|---:|---|
| **`mosaic_chimera_vm_fetch`** (`8B/32B`) | 7,832 | 796 | 12,328.0 | **15.45** | `249.75 × 249.75` | **0.06237** | 23.0% | **0** | 247.862 | 59,953 | 700.3 | 1.219 | **820.3** | **+0.190 / 0.0** | **+0.061 / +0.061** | 0.100 | **10.10** `@700.3` | 247 / 367 / 269 / 246 (**1,129**) |
| **`mosaic_aux6_rename`** (`2T/16P/8C`) | 6,689 | 428 | 9,422.0 | **11.81** | `167.35 × 167.35` | **0.02801** | 42.0% | **0** | 162.325 | 58,906 | 500.0 | 1.852 | **540.0** | **+0.082 / 0.0** | **+0.078 / +0.078** | 0.090 | **4.75** `@500.0` | 94 / 61 / 81 / 47 (**283**) |
| **`mosaic_smt_shared_ctrl`** (`2T`) | 531 | 26 | 714.0 | **0.89** | `96.02 × 96.02` | **0.00922** | 11.0% | **0** | 10.669 | 4,089 | 800.0 | 0.763 | **1,310.6** | **+0.165 / 0.0** | **+0.091 / +0.091** | 0.080 | **0.766** `@800.0` | 70 / 61 / 61 / 45 (**237**) |
| **`mosaic_cfi_unit`** (`64b/16D`) | 6,758 | 1,418 | 15,699.0 | **19.67** | `215.24 × 215.24` | **0.04633** | 40.0% | **0** | 213.947 | 54,252 | 666.7 | 1.272 | **786.2** | **+0.089 / 0.0** | **+0.060 / +0.084** | 0.110 | **19.70** `@666.7` | 285 / 202 / 260 / 145 (**892**) |

### Nangate45 Power (Vectorless OpenSTA), OpenRCX Parasitics & Metal Stack Usage

| Hardened Macro | Internal (`mW`) | Switching (`mW`) | Leakage (`mW`) | Total (`mW`) | OpenRCX Nets | OpenRCX R-Segs | Coupling Caps | Wirelength by Layer (`metal2` / `metal3` / `metal4` / `metal5` / `metal6–10`, `µm`) |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| **`mosaic_chimera_vm_fetch`** | 7.310 | 2.560 | 0.269 | **10.10** | 9,076 | 47,777 | 96,235 | `71,178` / `91,064` / `34,721` / `37,947` / `12,949` |
| **`mosaic_aux6_rename`** | 3.070 | 1.470 | 0.205 | **4.75** | 7,200 | 41,406 | 101,978 | `44,769` / `57,863` / `29,511` / `19,918` / `10,260` |
| **`mosaic_smt_shared_ctrl`** | 0.418 | 0.330 | 0.017 | **0.766** | 665 | 3,105 | 5,231 | `2,823` / `4,299` / `1,371` / `1,524` / `650` |
| **`mosaic_cfi_unit`** | 13.800 | 5.600 | 0.310 | **19.70** | 8,656 | 42,623 | 88,243 | `62,279` / `74,995` / `37,750` / `31,536` / `7,386` |

## 3. Fail-Closed Signoff Gate, Negative Controls & Artifact Integrity

- **Hardened Astra §5 Auto-Fail Gate (`--test-neg-controls`):** `run_wave23_pnr.py` enforces `drc_violations == 0`, `setup_wns_ns >= 0`, `setup_tns_ns >= 0`, `hold_wns_ns >= 0`, `hold_tns_ns >= 0`, and `rcx_nets > 0` before printing `P&R OK` or returning exit code `0`. `make test-neg-controls` verified **1/1 positive control PASS** + **4/4 failure injections caught with exit code `1`** (`NEG_DRC_GT_0`, `NEG_SETUP_WNS_LT_0`, `NEG_HOLD_WNS_LT_0`, `NEG_RCX_NETS_EQ_0`) + **8/8 SDC reset constraint audits clean** (`0` `set_false_path` on all 3 synchronous-reset macros).
- **Zero-Unmatched Deterministic Perimeter Pinning:** All `2,541` exposed scalar perimeter pins per PDK (`1,129` on `mosaic_chimera_vm_fetch`, `283` on `mosaic_aux6_rename`, `237` on `mosaic_smt_shared_ctrl`, `892` on `mosaic_cfi_unit`) are verified at both Yosys netlist export and OpenROAD `place_pins` with **`0` unmatched** and **`0` multi-matched** port bits, routing to **`0` DRC violations** on both 130nm (`Metal2–Metal5`) and 45nm (`metal2–metal10`).
- **Security Macro Selection (`mosaic_cfi_unit` vs. `mosaic_pmp`):** Both `rtl/core/mmu/mosaic_pmp.sv` (`clk_i`/`rst_i`, Smepmp `mseccfg_i`, depends on generated `mosaic_cfg_pkg.svh`/`mosaic_csr_pkg.svh` and exposes 1,152b raw entry observability + unused legacy query ports) and `rtl/core/backend/mosaic_cfi_unit.sv` (`clk`/`rst_n`, standalone Wave 22 `Zicfilp` + memory-backed `Zicfiss` shadow-stack bus FSM) were audited; `mosaic_cfi_unit` was selected as the cleaner standalone clocked Wave 22 security macro.
- **Compact Lossless Packaging:** Every macro directory contains `.def.xz`, `_post_route.v.xz`, `openroad.log.gz`, `pins.rpt.gz`, `metrics.json`, `synth_precheck.json`, `.sdc`, `pin_order.cfg`, `area.rpt`, `timing_setup.rpt`, `timing_hold.rpt`, `clock_skew.rpt`, `power.rpt`, `drc.rpt`, and `rcx_summary.rpt` — all `16` `.xz` archives verified with `xz -t` and all `16` `.gz` archives verified with `gzip -t`, occupying **`3.15 MiB`** total (`2.85 MiB` compressed archives, strictly `< 10 MiB`).

## 4. Reproducibility

```bash
cd products/w4_chimera_mpu/pnr/wave23_w22_macros
make test-neg-controls         # Astra §5 fail-closed gate (1/1 pos + 4/4 neg) + 8/8 SDC reset audit
make precheck                  # Host Yosys read_slang check (8/8, workers=1, zero Docker)
make pnr-ihp THREADS=4         # Sequential IHP SG13G2 OpenROAD + OpenRCX SPEF signoff (4 macros)
make pnr-n45 THREADS=4         # Sequential Nangate45 OpenROAD + OpenRCX SPEF signoff (4 macros)
```
