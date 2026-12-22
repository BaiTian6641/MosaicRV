# MosaicRV Wave 22 Cluster Innovation & SoC Macros — OpenROAD + OpenRCX SPEF 0-DRC / 0-Hold Signoff Report

> **Honest Physical Attribution (`docs/validation-plan.md` §10.3):** Every number in this report is 100% real measured post-route output from native host Yosys `read_slang` (`--single-unit -DSYNTHESIS`, `OMP_NUM_THREADS=1`, `0` `$dlatch`/`$mod`/`$div`, Kogge-Stone parallel-prefix `lcu_kogge_stone.v`, `dont_use`-filtered Liberty, delay-driven `abc`, `hilomap`) followed by OpenROAD (`openroad/orfs:latest`, `THREADS=4`, 1 macro at a time) through Floorplan → Explicit 4-Edge Perimeter Pin Placement → Timing- & Routability-Driven Global Placement → `repair_tie_fanout` → `repair_design` → Clock Tree Synthesis (CTS) → Post-CTS Setup/Hold Repair → Global Route → Post-GRT Incremental Repair → TritonRoute Detailed Route (**`0` DRC violations**) → OpenRCX SPEF Parasitic Extraction → Post-Route STA & Liberty Power (`0.20 ns`/`0.06 ns` IHP and `0.08 ns`/`0.03 ns` Nangate45 setup/hold clock uncertainty; zero SDC false paths on data or configuration paths). Zero fabricated or extrapolated numbers.
>
> **Wave 22 Track 22-D Cross-PDK Signoff Milestone (Astra §5 Sync-Reset Re-Signoff Closed):** All **8/8 runs** (`4` Wave 21 cluster macros × `2` open-source PDKs: **IHP 130nm BiCMOS SG13G2** and **Nangate45 45nm**) closed to **`0` TritonRoute DRC violations**, **`setup_WNS > 0` (`setup_TNS = 0.0 ns`)**, **`hold_WNS > 0` (`hold_TNS = 0.0 ns`)**, and full **OpenRCX SPEF** extraction within **`11.74 MiB`** (`12,308,342` bytes) total compressed footprint (`11.53 MiB` `.xz`/`.gz` binaries). `mosaic_l2_xor_comp` was re-signed under the fail-closed `run_wave22_pnr.py` gate with synchronous reset `rst_i` (`rtl/core/lsu_cache/mosaic_l2_xor_comp.sv:326,455,1092`) explicitly timed (`0.800 ns` IHP SG13G2 / `0.250 ns` Nangate45, **zero `set_false_path`**).

## 1. IHP 130nm BiCMOS SG13G2 (`ihp_sg13g2`, 1.20V TT 25°C, `Metal2–Metal5`, `sg13g2_nand2_1 = 7.2576 µm²`)

| Hardened Macro | Instances | FFs | Cell Area (`µm²`) | Gate Equiv (`kGE`) | Die Size (`µm × µm`) | Die Area (`mm²`) | Final Util | DRC | Wirelength (`mm`) | Vias | Signoff SDC (`MHz`) | Post-Route R2R (`ns`) | Post-Route `Fmax` (`MHz`) | Setup WNS (`ns`) | Hold WNS Full / R2R (`ns`) | Clk Skew (`ns`) | Power (`mW`) | Perimeter Pins (W / E / N / S) |
|---|---:|---:|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---:|---:|---|
| **`mosaic_coh_sentinel`** (`4B/12b`) | 739 | 94 | 11,659.0 | **1.61** | `200.53 × 200.53` | **0.04021** | 39.0% | **0** | 26.678 | 4,828 | 300.0 | 2.373 | **421.4** | **+0.024** | **+0.219 / +0.219** | 0.210 | **2.80** `@300` | 24 / 48 / 5 / 15 (**92**) |
| **`mosaic_cluster_xver_ras`** (`6C/S4`) | 31,975 | 6,001 | 663,121.0 | **91.37** | `1240.48 × 1240.48` | **1.53880** | 45.0% | **0** | 3,223.546 | 204,944 | 166.7 | 4.304 | **232.3** | **+0.173** | **+0.159 / +0.159** | 0.310 | **123.00** `@167` | 768 / 604 / 858 / 163 (**2,393**) |
| **`mosaic_l2_xor_comp`** (`4D/8Q`, sync `rst_i` timed) | 80,027 | 5,722 | 1,174,203.0 | **161.79** | `2357.95 × 2357.95` | **5.55993** | 22.0% | **0** | 11,437.988 | 693,109 | 100.0 | 4.406 | **227.0** | **+0.105** | **+0.224 / +0.224** | 0.320 | **89.20** `@100` | 1,049 / 1,050 / 883 / 556 (**3,538**) |
| **`mosaic_aclint`** (`6H`) | 4,959 | 532 | 73,521.0 | **10.13** | `444.22 × 444.22` | **0.19733** | 42.0% | **0** | 253.244 | 34,336 | 300.0 | 2.765 | **361.7** | **+0.029** | **+0.232 / +0.232** | 0.250 | **18.90** `@300` | 91 / 67 / 94 / 5 (**257**) |

### IHP SG13G2 Power, OpenRCX Parasitics & Metal Stack Usage

| Hardened Macro | Internal (`mW`) | Switching (`mW`) | Leakage (`mW`) | Total (`mW`) | OpenRCX Nets | OpenRCX R-Segs | Coupling Caps | Wirelength by Layer (`Metal2` / `Metal3` / `Metal4` / `Metal5`, `µm`) |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| **`mosaic_coh_sentinel`** | 2.310 | 0.493 | 0.00015 | **2.80** | 781 | 4,206 | 5,924 | `13,320` / `12,156` / `1,201` / `0` |
| **`mosaic_cluster_xver_ras`** | 98.600 | 24.200 | 0.01010 | **123.00** | 33,094 | 182,880 | 306,915 | `1,149,641` / `1,338,271` / `420,616` / `315,015` |
| **`mosaic_l2_xor_comp`** | 61.800 | 27.400 | 0.01720 | **89.20** | 81,294 | 595,087 | 1,118,802 | `4,345,338` / `4,732,395` / `1,821,683` / `538,570` |
| **`mosaic_aclint`** | 15.600 | 3.330 | 0.00104 | **18.90** | 4,973 | 29,751 | 47,551 | `115,198` / `119,979` / `15,388` / `2,678` |

## 2. Nangate45 45nm Open Cell Library (`nangate45`, 1.10V TT 25°C, `metal2–metal10`, `NAND2_X1 = 0.798 µm²`)

| Hardened Macro | Instances | FFs | Cell Area (`µm²`) | Gate Equiv (`kGE`) | Die Size (`µm × µm`) | Die Area (`mm²`) | Final Util | DRC | Wirelength (`mm`) | Vias | Signoff SDC (`MHz`) | Post-Route R2R (`ns`) | Post-Route `Fmax` (`MHz`) | Setup WNS (`ns`) | Hold WNS Full / R2R (`ns`) | Clk Skew (`ns`) | Power (`mW`) | Perimeter Pins (W / E / N / S) |
|---|---:|---:|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---:|---:|---|
| **`mosaic_coh_sentinel`** (`4B/12b`) | 698 | 94 | 1,245.0 | **1.56** | `96.03 × 96.03` | **0.00922** | 20.0% | **0** | 9.998 | 4,691 | 800.0 | 0.814 | **1,228.5** | **+0.173** | **+0.062 / +0.062** | 0.100 | **1.97** `@800` | 24 / 48 / 5 / 15 (**92**) |
| **`mosaic_cluster_xver_ras`** (`6C/S4`) | 23,966 | 6,001 | 52,378.0 | **65.64** | `549.97 × 549.97` | **0.30246** | 18.0% | **0** | 1,068.772 | 152,900 | 450.0 | 1.326 | **754.1** | **+0.221** | **+0.053 / +0.057** | 0.170 | **45.30** `@450` | 768 / 604 / 858 / 163 (**2,393**) |
| **`mosaic_l2_xor_comp`** (`4D/8Q`, sync `rst_i` timed) | 58,363 | 5,722 | 98,313.0 | **123.20** | `789.72 × 789.72` | **0.62365** | 16.0% | **0** | 3,561.169 | 498,469 | 333.3 | 1.173 | **852.5** | **+0.213** | **+0.061 / +0.061** | 0.140 | **44.60** `@333` | 1,049 / 1,050 / 883 / 556 (**3,538**) |
| **`mosaic_aclint`** (`6H`) | 3,824 | 532 | 7,383.0 | **9.25** | `143.25 × 143.25` | **0.02052** | 46.0% | **0** | 76.454 | 31,014 | 800.0 | 0.901 | **1,109.9** | **+0.105** | **+0.064 / +0.089** | 0.090 | **9.84** `@800` | 91 / 67 / 94 / 5 (**257**) |

### Nangate45 Power, OpenRCX Parasitics & Metal Stack Usage

| Hardened Macro | Internal (`mW`) | Switching (`mW`) | Leakage (`mW`) | Total (`mW`) | OpenRCX Nets | OpenRCX R-Segs | Coupling Caps | Wirelength by Layer (`metal2` / `metal3` / `metal4` / `metal5` / `metal6–10`, `µm`) |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| **`mosaic_coh_sentinel`** | 1.510 | 0.438 | 0.0276 | **1.97** | 833 | 3,592 | 5,704 | `4,098` / `4,417` / `551` / `598` / `333` |
| **`mosaic_cluster_xver_ras`** | 31.300 | 12.900 | 1.1400 | **45.30** | 31,462 | 126,806 | 241,123 | `224,341` / `351,349` / `175,474` / `239,692` / `77,912` |
| **`mosaic_l2_xor_comp`** | 27.200 | 15.200 | 2.2200 | **44.60** | 66,185 | 408,211 | 887,431 | `785,049` / `1,060,239` / `678,621` / `522,643` / `514,614` |
| **`mosaic_aclint`** | 7.200 | 2.470 | 0.1720 | **9.84** | 4,444 | 22,518 | 48,867 | `24,200` / `29,657` / `9,700` / `9,376` / `3,518` |

## 3. Architectural Highlights & Artifact Integrity

- **Zero-DRC Wide-Bus Closure:** All `6,280` exposed scalar perimeter pins per PDK (`3,538` on `mosaic_l2_xor_comp`, `2,393` on `mosaic_cluster_xver_ras`, `257` on `mosaic_aclint`, `92` on `mosaic_coh_sentinel`) are placed deterministically on their assigned W/E/N/S edges (`0` unmatched pins) and routed with **`0` TritonRoute DRC violations** across both 4-layer 130nm (`Metal2–Metal5`) and 9-layer 45nm (`metal2–metal10`) metal stacks.
- **Zero-Adder MoXOR Datapath Scaling (With Timed Synchronous `rst_i`):** On Nangate45, the `123.20 kGE` 512-bit `mosaic_l2_xor_comp` macro closes internal reg-to-reg timing at **`852.5 MHz`** (`1.173 ns`) and full combinational `enc_line_i -> enc_payload_o` / `dec_stored_line_i -> dec_line_o` plus synchronous `rst_i` (`0.250 ns` input delay, zero `set_false_path`) boundary paths at **`333.3 MHz`** (`setup_WNS = +0.213 ns`, `hold_WNS = +0.061 ns`, `44.6 mW`). On 130nm IHP SG13G2, it routes **`11.44 m`** of wire and **`693,109` vias** with **`0` DRC**, **`227.0 MHz`** reg-to-reg Fmax, **`setup_WNS = +0.105 ns`**, and **`hold_WNS = +0.224 ns`** (with synchronous `rst_i` timed at `0.800 ns`, zero `set_false_path`).
- **Compact Lossless Packaging:** Every macro directory contains `.def.xz`, `_post_route.v.xz`, `openroad.log.gz`, `pins.rpt.gz`, `metrics.json`, `synth_precheck.json`, `.sdc`, `pin_order.cfg`, `area.rpt`, `timing_setup.rpt`, `timing_hold.rpt`, `clock_skew.rpt`, `power.rpt`, `drc.rpt`, and `rcx_summary.rpt` — verified with `xz -t` and `gzip -t`, occupying **`11.74 MiB`** total (`12,308,342` bytes; `11.53 MiB` compressed archives, strictly `< 12 MiB`).

## 4. Reproducibility

```bash
cd products/w4_chimera_mpu/pnr/wave22_cluster_macros
make precheck                  # Host Yosys read_slang check (8/8, workers=1, zero Docker)
make pnr-ihp THREADS=4         # Sequential IHP SG13G2 OpenROAD + OpenRCX SPEF signoff (4 macros)
make pnr-n45 THREADS=4         # Sequential Nangate45 OpenROAD + OpenRCX SPEF signoff (4 macros)
```
