# Track W25-4 Phase 1 Forensic Audit & 55 nm Baseline Report (`ICsprout55 v2`)

- **Track / Lead:** W25-4 (`w25-pnr-carbon`) — 55 nm `ICsprout55 v2` OpenROAD Physical Design & Forensic PnR
- **Base Commit Audited:** Untrusted draft `wip/w25-4a-pnr-hydrogen @ b7378879` (off `742daf9e`, `mosaic_chimera_v25_fe` baseline `0aa384cc`)
- **PDK & Liberty Corners:** Official `icsprout55-pdk` (`N551P6M_ecos.lef`, 6M `1P6M`, `SC9T_site` `0.20 × 1.80 um`, `NAND2X1_9TSVT = 1.44 um²`):
  - **TT:** `1.20 V, 25 °C` (`ics55_LLSC_H9C_V1p10C100_tt_1p2_25` + `ics55_ecos_sram_*_tt_1p2_25_nldm.lib`)
  - **SS:** `1.08 V, 125 °C` (`ics55_LLSC_H9C_V1p10C100_ss_1p08_125` + `ics55_ecos_sram_*_ss_1p08_125_nldm.lib`)
  - **FF:** `1.32 V, -40 °C` (`ics55_LLSC_H9C_V1p10C100_ff_1p32_m40` + `ics55_ecos_sram_*_ff_1p32_m40_nldm.lib`)
  - **FF-Hot (Leakage Stress):** `1.32 V, 125 °C` (`ics55_LLSC_H9C_V1p10C100_ff_1p32_125`)
- **Mandatory Parasitic Disclosure:** **`estimated_lef_rc`** (`N551P6M_ecos.lef` nominal layer `RPERSQ` / `CPERSQDIST` / `EDGECAP` exported post-route via `estimate_parasitics -global_routing -spef_file` and annotated across `TT/SS/FF` via `read_spef`; **NOT** calibrated foundry signoff RCX).
- **Mandatory Multi-VT Implant Disclosure:** `ICsprout55_9T{SVT,LVT,HVT}` share identical `SC9T_site` (`0.20 × 1.80 um`) footprints, while `N551P6M_ecos.lef` declares `NVT1/PVT1/NVT3/PVT3` as bare `MASTERSLICE` layers with zero spacing/enclosure DRC rules (`1,450` `OBS` implant rectangles in LVT/HVT macro LEFs vs `0` in SVT). Reported Multi-VT area parity is iso-footprint pending foundry signoff DRC/LVS.

---

## 1. Forensic Audit of Untrusted Draft `b7378879`

### 1.1 Answers to Mandatory Audit Questions (1a–1e)

| Audit Gate | Forensic Finding on `b7378879` | Hardened Phase 1 Status |
|---|---|---|
| **1a. SDC Honesty** | **Verified honest.** `core_clk` = `7.000 ns` (`142.86 MHz`), setup uncertainty `0.150 ns`, hold uncertainty `0.050 ns`, max transition `0.600 ns`, input/output external delay `0.875 ns` (`12.5%` period) on all non-clock ports **including synchronous `rst_ni`**, driving cell `BUFX4_9TSVT`, output load `0.015 pF`. **Zero** `set_false_path`, `set_multicycle_path`, or `set_clock_groups` anywhere. | **PASS** (preserved & verified across all sub-macro, synthesis, and Phase 2 top-level SDCs). |
| **1b. Physical DRC / Congestion / Hard SRAM Integrity** | `vm_fetch`, `aux6_rename`, and `uop_cache_512` genuinely achieved `0` TritonRoute DRCs, `0` GRT overflow, and `0` macro bbox overlap, with `8× ics55_ecos_sram_256x128_m4` (`188.62 × 176.16 um`) placed on legal grid with `12 um` halo and `8/8` `VDD/VSS` PDN connectivity. **HOWEVER**, `common_ics55.py` suffered a silent `[ERROR EST-0005]` post-route STA fallback to unrouted `-placement` parasitics (causing a false `-0.240 ns` SS hold violation on `uop_cache_512`), and `metrics.json` counted `157,903` `FILL*` + `10,023` `TAP*` cells as active stdcells (`+88.5%` area inflation). | **FIXED & RE-VERIFIED** — All 3 macros re-run cleanly (`-threads 4`, 1 container at a time) with routed `.spef` `read_spef` 3-corner STA, active-only cell/utilization accounting, and **3-corner hold closed (`hWNS >= +0.063 ns`, `hTNS = 0.0 ns`)** on all 3 macros. |
| **1c. 3-Rail Leakage (`VDD + VNW + VPW`) & `estimated_lef_rc`** | `compute_netlist_leakage_all_rails()` summed `VDD + VNW + VPW` in `post_route_physical.leakage_by_corner`, **but** `pnr_metrics.<corner>.power` only reported OpenSTA's single-rail `VDD` leakage (missing `62%–84%` of SS stdcell leakage on `VNW`!). `estimated_lef_rc` was disclosed at top level. | **FIXED** — Added `enrich_pnr_power_with_all_rails()` so every corner's `power` block in both synthesis and PnR JSONs explicitly reports `leakage_vdd_mw`, `leakage_vnw_mw`, `leakage_vpw_mw`, `leakage_all_rails_mw`, and `total_all_rails_mw`. |
| **1d. Fail-Closed Negative Controls** | Control #5 bundled negative setup, negative hold, PDN disconnect, and `openroad_rc=1` into one call (so a bug in hold checking would be masked by setup checking), and `run_chimera_omni_pnr.py` defaulted `--enforce-setup` to `False` (exiting `0` on negative setup slack). | **FIXED** — Expanded `run_negative_controls()` to **9 isolated controls** (`neg_controls_report.json`: `PASS`) and made `run_chimera_omni_pnr.py` fail-closed by default (`rc = 1` verified on negative setup WNS unless `--allow-unclosed-setup-diagnostic` is explicitly passed). |
| **1e. Artifact Budget (`< 6 MiB`) & Zero Commercial EDA Names** | `synth/` was completely missing (`0` files committed), while uncompressed `uop_cache_512/w4_chimera_uoc_ics55_macros_pdn.def` consumed `1.30 MiB` alone. Commercial EDA name scan was `0`. | **FIXED** — Generated full `synth/{A_baseline,B_mainline,C_nano}` + `synth_summary.json` (`1.0 MiB` `.xz`), compressed `_macros_pdn.def.xz` (`55 KiB`), keeping the entire committed PnR tree well under `< 6.0 MiB` with **zero** commercial EDA tool names across all plain and compressed files. |

### 1.2 Seven Concrete Defects Caught & Fixed vs `b7378879`

1. **Defect D1 — Missing `synth/` Directory & Receipts:** Hydrogen terminated before producing `synth/A_baseline`, `synth/B_mainline`, `synth/C_nano`, or `synth/synth_summary.json`. Re-executed live host `yosys -m slang.so` + 3-corner `TT/SS/FF` OpenSTA (`SVT` + `Multi-VT`) across all 3 `mosaic_chimera_v25_fe` configurations.
2. **Defect D2 — Silent `[ERROR EST-0005]` Fallback to Unrouted `-placement` Parasitics in Standalone Post-Route STA (`common_ics55.py`):** Invoking `estimate_parasitics -global_routing` in a fresh `openroad` process after `read_db` fails with `EST-0005` because ephemeral GRT guides are not resident in `.odb`; Tcl `catch` silently fell back to unrouted `-placement` RC (and `GRT-0008` in `uop_cache_512` produced a bogus `-0.240 ns` SS hold violation). Fixed by exporting post-DRT `estimate_parasitics -global_routing -spef_file` during routing, archiving `.spef.gz` in `build/`, and reading exact routed parasitics via `read_spef` across `TT`, `SS`, `FF`, `4.5 ns` fast-TT, and VCD power scripts (`100%` routed net parasitic annotation verified via `report_parasitic_annotation`).
3. **Defect D3 — `FILL*` & `TAP*` Cells Counted as Active Stdcells (`run_chimera_omni_pnr.py`):** Moving `area.rpt` capture before `filler_placement` and filtering `FILL*`/`TAP*` in `compute_netlist_leakage_all_rails()` corrected `uop_cache_512` active stdcell count from `264,618` (`629.36 kGE`) to true **`95,282` (`337.565 kGE`)** (`-46.4%` bogus filler inflation removed) and true active utilization `62.4%`.
4. **Defect D4 — `lk_hold_i` SRAM `Q` Write-Clobber in Diagnostic Wrapper (`rtl/w4_chimera_uoc_ics55.sv`):** In single-port `1RW` SRAM mode (`Q` holds Stage-2 read data), an arriving refill write during `lk_hold_i && s2_hit_q` could overwrite `Q`. Fixed by gating `do_rf_we_c` with `!(lk_hold_i && s2_hit_q)` and documenting that `w4_chimera_uoc_ics55.sv` is strictly a Phase 1 physical-Characterization wrapper.
5. **Defect D5 — Broken Multi-VT Cell-Name Slice (`ctype[:-4] + vt` -> `_9HVT`) (`common_ics55.py`):** Slicing 4 chars off `_9TSVT` stripped the `T` (`BUFX1_9HVT` instead of `BUFX1_9THVT`), matching zero Liberty cells and leaving `Multi-VT` at `100% SVT`. Fixed to `ctype[:-3] + vt` with quantile LVT/HVT slack thresholds (`8.8% LVT / 88.4% SVT / 2.9% HVT` on `B_mainline`, `8.6% LVT / 86.3% SVT / 5.1% HVT` on `C_nano`, improving pre-PnR SS WNS by `+47.5 ns` and `+5.4 ns` respectively).
6. **Defect D6 — Single-Rail `VDD`-Only Power Summary in `pnr_metrics` (`common_ics55.py`):** Added `enrich_pnr_power_with_all_rails()` to inject `leakage_vnw_mw`, `leakage_vpw_mw`, `leakage_all_rails_mw`, and `total_all_rails_mw` directly into every corner's `power` dictionary.
7. **Defect D7 — Permissive CLI Default & Bundled Negative Control #5 (`run_chimera_omni_pnr.py`, `run_chimera_omni_top_pnr.py`):** Made `enforce_setup=True` the default CLI behavior (`--allow-unclosed-setup-diagnostic` required for pre-RTL-fix Macro 3 characterization), split negative controls into 9 isolated checks, and compressed `_macros_pdn.def.xz` (`1.30 MiB` -> `55 KiB`).

---

## 2. Whole-Frontend 55 nm Synthesis Comparison (`mosaic_chimera_v25_fe`)

Synthesized from `rtl/core/mosaic_chimera_v25_fe.sv` (`0aa384cc`) via `yosys -m slang.so` against `ics55_LLSC_H9C_V1p10C100_ss_1p08_125.lib` (`1 GE = 1.44 um²`). Zero `$dlatch`, zero `$div`/`$mod`, zero unmapped `$dff`/`$mem`.

| Metric (`estimated_lef_rc` wireload / OpenSTA) | `A_baseline` (`0aa384cc` Default) | `B_mainline` (13-SRAM Anti-Bloat) | `C_nano` (7-SRAM W1/W2 Embedded) | Delta (`B` vs `A`) | Delta (`C` vs `A`) |
|---|---:|---:|---:|---:|---:|
| **Key Parameters** | `SYNC_UOC_RD=0, DUC_EN=1, COLD_EMIT_W=4, CAM_SEQ_SRAM=0, UOC=256×4w` | `SYNC_UOC_RD=1, DUC_EN=0, COLD_EMIT_W=2, COLD_MCP2_EN=1, CAM_SEQ_SRAM=1, CAM=16, UOC=512×4w` | `EMIT_W=2, COLD_EMIT_W=1, SYNC_UOC_RD=1, DUC_EN=0, CAM_SEQ_SRAM=1, CAM=8, LUT=128, UOC=64×2w` | — | — |
| **Active Stdcells** | `1,648,203` | `238,834` | `130,153` | `-85.5%` | `-92.1%` |
| **Flip-Flops (`DFF*`)** | `285,548` | `36,704` | `18,899` | **`-87.1%` (`-248,844`)** | **`-93.4%` (`-266,649`)** |
| **Stdcell Area (`kGE` / `mm²`)** | `3,283.139 kGE` (`4.72772 mm²`) | `460.322 kGE` (`0.66286 mm²`) | `245.930 kGE` (`0.35414 mm²`) | **`-86.0%` (`-2,822.8 kGE`)** | **`-92.5%` (`-3,037.2 kGE`)** |
| **Hard `ics55_ecos_sram` Macros** | `0` (`0.00000 mm²`) | **`13`** (`8× 256x128_m4 + 5× 256x64_m4_ww` = `0.35327 mm²`) | **`7`** (`2× 64x128_m4 + 1× 64x64_m4_ww + 2× 128x64_m4_vt2 + 2× 256x64_m4_ww` = `0.10993 mm²`) | `+13 macros` | `+7 macros` |
| **Total Bare Silicon (`mm²` / equiv `kGE`)** | `4.72772 mm²` (`3,283.1 kGE`) | **`1.01613 mm²`** (`705.65 kGE`) | **`0.46407 mm²`** (`322.27 kGE`) | **`-78.5%` (`4.65×` smaller)** | **`-90.2%` (`10.19×` smaller)** |
| **Elaborated `$mem_v2` -> Remaining FF Bits** | `268,256 b` -> `268,256 b` | `321,312 b` -> **`26,656 b`** (`15,360 b` in `way_tag_mem_q`) | `69,808 b` -> **`10,992 b`** | `-90.1%` FF-array bits | `-95.9%` FF-array bits |
| **SS `1.08V/125C` 3-Rail Leakage (`SVT`)** | `5,544.325 uW` (`VDD=920.7, VNW=4,623.7`) | **`871.346 uW`** (`VDD=211.8, VNW=659.5`) | **`469.363 uW`** (`VDD=113.3, VNW=356.0`) | **`-84.3%`** | **`-91.5%`** |
| **TT `1.20V/25C` 3-Rail Leakage (`SVT`)** | `329.494 uW` | `66.025 uW` (`MVT: 83.516 uW`) | `37.148 uW` (`MVT: 45.919 uW`) | `-80.0%` | `-88.7%` |
| **FF-Hot `1.32V/125C` 3-Rail Leakage (`SVT`)** | `165,475.897 uW` | `27,797.611 uW` (`MVT: 31,910.584 uW`) | `14,996.376 uW` (`MVT: 16,980.092 uW`) | `-83.2%` | `-90.9%` |
| **Pre-PnR Unbuffered SS WNS (`SVT` -> `MVT`)** | `-43,005.8 ns` (unbuffered `0P5` reset/mode fanout >10k) | `-353.277 ns` -> `-305.741 ns` (unbuffered fanout ~1.1k before `repair_design`) | `-95.767 ns` -> `-90.344 ns` (unbuffered fanout before `repair_design`) | *Pre-PnR artifact; solved in PnR CTS/`repair_design`* | *Pre-PnR artifact; solved in PnR CTS/`repair_design`* |

---

## 3. Verified Post-Route 55 nm Sub-Macro PnR (`estimated_lef_rc` + Routed `.spef`)

All 3 sub-macros were placed, CTS-synthesized, global/detailed-routed (`TritonRoute`), and signed off across `TT`, `SS`, and `FF` using exported post-route `.spef` (`100%` net annotation) under honest `7.000 ns` (`142.86 MHz`) SDC constraints (`0` false paths).

| Metric (`estimated_lef_rc` + `read_spef`) | Macro 1: `vm_fetch` (`mosaic_chimera_vm_fetch`) | Macro 2: `aux6_rename` (`mosaic_aux6_rename`) | Macro 3: `uop_cache_512` (`w4_chimera_uoc_ics55`, Pre-Cut Diagnostic) |
|---|---:|---:|---:|
| **RTL Parameters** | `BEAT_BYTES=8, QUEUE_BYTES=32` | `PHYS_AUX_N=16, BR_CKPTS=8, ALLOC_W=4, RET_W=4` | `ENTRIES=512, WAYS=4, SYNC_UOC_RD=1` |
| **Die Size (`um × um` / `mm²`)** | `300.0 × 300.6` (`0.09018 mm²`) | `220.0 × 219.6` (`0.04831 mm²`) | `1480.0 × 900.0` (`1.33200 mm²`) |
| **Active Stdcells (`kGE` / `mm²`)** | `8,194` (`17.409 kGE` / `0.02507 mm²`) | `6,102` (`11.353 kGE` / `0.01635 mm²`) | `95,282` (`337.565 kGE` / `0.48609 mm²`) |
| **Hard SRAM Macros (`mm²`)** | `0` (`0.00000 mm²`) | `0` (`0.00000 mm²`) | **`8× ics55_ecos_sram_256x128_m4`** (`0.26581 mm²`) |
| **Total Active Silicon (`mm²`)** | `0.02507 mm²` (`800` FFs) | `0.01635 mm²` (`395` FFs) | `0.75190 mm²` (`18,665` FFs) |
| **Active Stdcell Utilization** | `35.0%` | `43.1%` | `62.4%` |
| **GRT Max Usage / Overflow** | `21.05%` / **`0`** | `21.73%` / **`0`** | `22.48%` / **`0`** |
| **TritonRoute DRC / Overlap / PDN** | **`0` DRC** / `0` ovlp / PDN OK | **`0` DRC** / `0` ovlp / PDN OK | **`0` DRC** / `0` ovlp / `8/8` SRAM PDN OK |
| **TT (`1.20V, 25C`) `7.0 ns` Setup / Hold WNS** | **`+3.799 ns`** / **`+0.119 ns`** (`312.40 MHz`) | **`+2.473 ns`** / **`+0.119 ns`** (`220.90 MHz`) | **`+1.454 ns`** / **`+0.262 ns`** (`180.31 MHz`, R2R `220.60 MHz`) |
| **SS (`1.08V, 125C`) `7.0 ns` Setup / Hold WNS** | **`+1.724 ns`** / **`+0.261 ns`** (`189.54 MHz`) | **`+0.008 ns`** / **`+0.262 ns`** (`143.02 MHz`) | **`-2.925 ns`** / **`+0.127 ns`** (`100.76 MHz`)* |
| **SS (`1.08V, 125C`) Reg2Reg WNS / Fmax** | **`+1.950 ns`** (`198.02 MHz`) | **`+0.479 ns`** (`153.35 MHz`) | **`-1.970 ns`** (`111.48 MHz`)* |
| **FF (`1.32V, -40C`) `7.0 ns` Setup / Hold WNS** | **`+4.234 ns`** / **`+0.063 ns`** (`361.53 MHz`) | **`+3.414 ns`** / **`+0.063 ns`** (`278.86 MHz`) | **`+3.152 ns`** / **`+0.151 ns`** (`259.88 MHz`) |
| **TT `4.500 ns` (`222.22 MHz`) Fast-Bin WNS** | **`+1.613 ns`** (`PASS`, `346.38 MHz`) | **`+0.599 ns`** (`PASS`, `256.34 MHz`) | `-0.733 ns` (`191.09 MHz` pre-RTL cut) |
| **SS 3-Rail Leakage (`VDD + VNW + VPW`)** | `32.952 uW` (`VNW = 23.737 uW`, `72.0%`) | `22.355 uW` (`VNW = 16.578 uW`, `74.2%`) | `652.694 uW` (`stdcell 590.58 + SRAM 62.11 uW`) |
| **Phase 1 Physical / `7 ns` SS Timing Verdict** | `PASS` / **`PASS`** | `PASS` / **`PASS`** | `PASS` (0-DRC, 3-corner Hold PASS) / **`FAIL` (`-2.925 ns` pre-cut)** |

*\*Note on `uop_cache_512` SS Setup (`-2.925 ns` I/O, `-1.970 ns` R2R): This pre-cut run directly exposed the real 55 nm Stage-2 `SRAM CLK->Q (3.004 ns)` + combinational `linmem` OOB + `64b` `lk_fallthrough_pc_o` adder + `32b` hit/miss counter bottleneck reported to `@w25-omni-rtl-carbon` in swarm board `#645`.*

---

## 4. Critical-Path Forensics & RTL↔PnR Co-Design Feedback Delivered (`#645`)

Immediately upon verifying the post-route SPEF timing reports, exact Top-5 SS/TT setup paths, cell-stage breakdowns, and RTL line-level bottlenecks were delivered to `@w25-omni-rtl-carbon` (`#645`, endorsed by `@coordinator` in `#646`):

1. **`mosaic_chimera_vm_fetch` (`SS WNS = +1.724 ns`, `189.54 MHz` standalone):**
   - **Worst SS Path:** `consume_len_i[1]` (`0.875 ns` in-delay) -> 22 stages (`4.629 ns`: queue compact/shift control -> `q_ppn0_q[37,42,40,3,28]`, arrival `5.504 ns`, slack `+1.724 ns`).
   - **Worst Reg2Reg SS Path:** `q_valid_q[24]` (`_11332_`) -> `q_bytes_q` / `l1i_req_valid_o` (`23` stages, slack `+1.950 ns`).
   - **RTL Co-Design Guidance:** Standalone `vm_fetch` closes `7.0 ns` SS easily, **but** when chained directly into `ParseVM` in `mosaic_chimera_v25_fe`, `win_bytes_o` + `ParseVM` combinational decode exceeds `7.0 ns` SS (`PIPE_ALIGN_OUT=1` cuts the `vm_fetch -> ParseVM` boundary cleanly).
2. **`mosaic_aux6_rename` (`SS WNS = +0.008 ns`, razor-thin `+8 ps` margin!):**
   - **Worst SS I/O Path:** `alloc_valid_i[0]` -> 27 stages (`5.092 ns`: 4-lane cascaded priority free-list scan `ffs_free(free_temp)` -> `read_prf_with_wb` mux -> `alloc_rd_val_o[19..22]`, arrival `5.967 ns`, required `5.975 ns`, slack **`+0.008 ns`**).
   - **Worst SS Reg2Reg Path:** `free_mask_q[0]` (`_9087_`) -> 4-lane cascaded `ffs_free` -> `prf_ready_q` / `free_mask_q` (`27–37` stages, arrival `6.649–6.691 ns`, slack **`+0.479 ns`**, `153.35 MHz`).
   - **RTL Co-Design Cut 1 (`PIPE_FREE_HEAD=1`):** Pre-computing the top-4 free physical tags in registers eliminates the 4-deep serial `ffs_free` priority cascade from both `alloc_wr_tag_o`/`alloc_rd_val_o` and `free_mask_q`, recovering `~1.8–2.2 ns` on SS.
3. **`mosaic_chimera_uop_cache` (`SYNC_UOC_RD=1`, `8× ics55_ecos_sram_256x128_m4`, `SS WNS = -2.925 ns`):**
   - **Worst SS I/O Path (`-2.925 ns`):** `g_bank[0].g_slice[3].u_sram_256x128` (`CLK->Q = 3.004 ns` in SS `1.08V/125C`, clock launch `0.625 ns` -> `Q` valid at `3.629 ns`!) -> 31 logic stages (`5.271 ns`: `s2_way_q` bank mux -> `4×66b` live `linmem_base_i`/`linmem_limit_i` subtractor OOB checks -> `uoc_s2_hit_w` -> **64-bit ripple/carry adder `s2_pc_q + s2_hdr_r.guest_bytes` on `lk_fallthrough_pc_o[61,35,63,20,15]`**) -> arrival `8.900 ns` vs required `5.975 ns` (`slack = -2.925 ns`).
   - **Worst SS Reg2Reg Path (`-1.970 ns`):** `g_bank[1].g_slice[1].u_sram_256x128` (`CLK->Q = 3.009 ns`) -> `uoc_s2_hit_w` -> **32-bit `o_uc_miss_ctr_o` / `o_uc_hit_ctr_o` incrementer FFs** (`41` stages, arrival `9.778 ns`, required `7.808 ns`, `slack = -1.970 ns`).
   - **RTL Co-Design Cuts 2–4:**
     - **Cut 2:** Precompute `s2_fallthrough_pc_q[8:0]` (`s1_pc[3:0] + guest_bytes` requires only a 5-bit/12-bit page-offset add or Stage-1/refill precompute, NOT a 64-bit carry chain after `3.004 ns` SRAM `CLK->Q`!).
     - **Cut 3:** Decouple `o_uc_hit_ctr_o` / `o_uc_miss_ctr_o` 32-bit incrementers by 1 flop (`uoc_s2_hit_d1_q` / `uoc_s2_miss_d1_q`), completely removing `1.97 ns` of counter adder delay from the `SRAM Q -> hit` cone.
     - **Cut 4:** Pre-encode/bound `linmem` check in Stage 1 (`s1_linmem_ok_q` for max `<= 60 B` block span) + map `4×128×30b` `way_tag_mem_q` (`15,360` FF bits in `B_mainline`) to synchronous `1RW` SRAM (`4× ics55_ecos_sram_128x32` / `256x64_m4_ww`) so tag `CLK->Q` runs in parallel with data `CLK->Q` in Stage 1->2 (`-15.4k` FFs & `-100+ kGE` muxes).

---

## 5. Fail-Closed Negative Controls & Phase 2 Top-Level PnR Readiness

### 5.1 Isolated Fail-Closed Negative Controls (`neg_controls_report.json`: `9/9 PASS` + CLI `rc=1`)

Verified via `python3 -B products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/run_chimera_omni_pnr.py --test-neg-controls`:

1. `positive_clean_baseline_passes`: Clean 8-SRAM `uop_cache_512` receipt with positive slacks -> **`PASS`** (`0` false alarms).
2. `remove_macro_memory_map_fallback`: Live Yosys run on `mosaic_chimera_uop_cache.sv` without hard SRAM wrapper -> **`CAUGHT`** (`Forbidden memory_map fallback: ['lane3_mem_q', 'lane2_mem_q', 'lane1_mem_q', 'lane0_mem_q', 'hdr_mem_q']` + macro count `0 != 8`).
3. `netlist_vs_odb_macro_count_mismatch`: `7` macros in OpenROAD DB vs `8` in netlist -> **`CAUGHT`** (`missing=[('g_bank[1].g_slice[3].u_sram_256x128', ...)]`).
4. `macro_bbox_overlap`: Co-located macro bounding boxes -> **`CAUGHT`** (`1 overlapping macro pair(s)`).
5. `tritonroute_drc_nonzero` (isolated): `drc_count = 3` with clean timing/macros -> **`CAUGHT`** (`TritonRoute DRC != 0 (got 3)`).
6. `negative_setup_wns_isolated` (isolated): `setup_wns_ns = -0.250 ns`, `hold_wns_ns = +0.100 ns`, `DRC = 0` -> **`CAUGHT`** (`Setup WNS negative or missing (-0.25)`).
7. `negative_hold_wns_isolated` (isolated): `setup_wns_ns = +0.500 ns`, `hold_wns_ns = -0.050 ns`, `DRC = 0` -> **`CAUGHT`** (`Hold WNS negative or missing (-0.05)`).
8. `macro_pdn_disconnected_isolated` (isolated): `1` macro missing `VDD` specialnet pin strap -> **`CAUGHT`** (`1 macro(s) missing VDD/VSS PDN connectivity`).
9. `openroad_nonzero_rc_isolated` (isolated): `openroad_rc = 1` with clean reports -> **`CAUGHT`** (`OpenROAD exited non-zero (rc=1)`).
10. **Live CLI Fail-Closed Subprocess Verification:** Running `run_chimera_omni_pnr.py --target uop_cache_512 --refresh-sta-from-odb` **without** `--allow-unclosed-setup-diagnostic` exits with **`rc = 1`** (`verdict_physical = FAIL` on `-2.925 ns` SS setup WNS).

### 5.2 Phase 2 Whole-Frontend PnR & VCD Power Readiness (`run_chimera_omni_top_pnr.py`)

Pre-validated and ready in `products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/top_templates/{mainline,nano}/` for immediate execution as soon as `@w25-omni-rtl-carbon` merges Track W25-1:
- **`Chimera-Mainline` (`mainline`):** `1750.0 × 1501.2 um` (`2.6271 mm²`) 0-overlap 13-SRAM floorplan + `M4/M5/M6` PDN + routed `.spef` 3-corner OpenSTA + `read_vcd` switching-power flow (`pJ / guest_op`).
- **`Chimera-Nano` (`nano`):** `1200.0 × 1000.8 um` (`1.2010 mm²`) 0-overlap 7-SRAM floorplan + `M4/M5/M6` PDN + routed `.spef` 3-corner OpenSTA + `read_vcd` switching-power flow.

---

## 6. Artifact Index

- Synthesis runner & summary: `products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/run_chimera_omni_synth.py`, `products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/synth/synth_summary.json`
- Sub-macro PnR runner & shared signoff library: `products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/run_chimera_omni_pnr.py`, `products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/common_ics55.py`
- Sub-macro metrics: `products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/vm_fetch/metrics.json`, `products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/aux6_rename/metrics.json`, `products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/uop_cache_512/metrics.json`
- Fail-closed negative controls & Phase 2 top runner: `products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/neg_controls_report.json`, `products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/run_chimera_omni_top_pnr.py`
- Phase 1 consolidated JSON metrics: `results/reports/w25_pnr_phase1_metrics.json`
