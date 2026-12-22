# ICsprout55 v2 (55nm 9T Multi-VT) Cell-Level Micro-Circuit Library & XOR-Catalyst Frontend / IQ / ROB Audit Closure

**Track:** R5 (`p1-ics55-cell-audit-fix`, baseline `master @ cf1a5efa`, RTL `a2fff531`)
**Target PDK:** `ICsprout55 v2` (`55nm`, 9-Track `SC9T_site` `0.20 µm × 1.80 µm`, 719 pin- & footprint-compatible standard cells across `SVT`, `LVT`, and `HVT`)
**STA & Signoff Boundary (Strictly Honest):** All RTL, formal proofs, real-ELF Verilator benchmarks, and Yosys `read_slang` + ABC 2D NLDM Multi-VT evaluations in this report are **standalone module-level results on host EDA tools (`post_synth_2d_nldm_sta_not_pnr`)**. Host OpenSTA (`sta`) is not installed, **ZERO (`0`) blocks** in `products/w4_chimera_mpu/pnr/icsprout55_cell_opt/` have run Multi-VT OpenROAD PnR yet, and full core-top integration, post-route SPEF/OpenSTA signoff, and **foundry DRC/LVS signoff** (including mixed-VT implant abutment spacing) are **Phase 2** items explicitly not claimed here.

---

## 1. Executive Summary (Audited Closure of 3 P0 + 5 P1 + 2 P2 Findings)

1. **ICG Sync-Reset Lockup Fixed & `mosaic_icg.sv` PDK Binding (`P0-1`, `P2-1`):**
   - `rtl/common/mosaic_icg.sv` now provides a conditional `SYNTH_ICSPROUT55` / `USE_ICS55_ICG_CELL` branch instantiating `(* keep *) CKGTX2_9TSVT` (`1` cell, `7.2 µm²`, `0.263 ns` SS125C including `0.150 ns` clock uncertainty, `0 $dlatch/$div/$mod`) while preserving all legacy behavioral `always_latch` and FPGA/ASIC branches bit-exact.
   - `products/w4_chimera_mpu/nodes/icsprout55/cell_lib/ics55_multi_vt_icg.sv` fixes the silent `rst_ni` drop when `USE_ICS55_CELLS=1` by feeding `.E(en_i | ~rst_ni)` into `(* keep *) CKGTX{1,2,4}_9T{SVT,LVT,HVT}` (`2` cells: `CKGTX2 + NAND2BX0P5`, `9.4 µm²`, `0.417 ns` SS125C vs behavioral `3` cells / `12.6 µm²` / `0.556 ns`), matching behavioral active-low latch semantics identically across reset transitions. Unboundedly proven in `prove_icg_equiv` (`0.26 s`, un-tied `rst_ni`, SVT X2 + LVT X1 + HVT X4) and verified across `20,000` Verilator vectors (`179` reset-ungate checks, `0` skipped warmup).
2. **Honest `VDD + VNW + VPW` Leakage, 3-Corner Signoff & Real 2D NLDM STA (`P0-2`, `P1-1`):**
   - Upgraded `ics55_multi_vt_map.py` to parse all **9 PDK Liberty files** across **3 corners** (`ss_v1p08_125c`, `ff_v1p32_125c`, `tt_v1p2_25c` × `SVT/LVT/HVT`), summing **all** power-pin leakage rails (`VDD + VNW + VPW`) and reporting both `VDD`-only and true total (`VDD + VNW + VPW`).
   - **Critical Physics Correction (`VNW` Well-Bias Leakage):** At `ss_v1p08_125c`, `VNW` accounts for **`54.3%`** of average SVT cell leakage (`3.849 nW VDD + 4.568 nW VNW`) and **`92.4%`** of average HVT cell leakage (`0.378 nW VDD + 4.578 nW VNW`; `VPW = 0`) — representing **`67%–87%`** of module-level SS125C total leakage. Omitting `VNW` dramatically overstated SS125C Multi-VT savings. At **`ff_v1p32_125c`** (true worst-case static leakage corner, ~40× higher), `VNW` is only `5%–13%` of total leakage and HVT cuts average cell leakage by **`-91.3%`** (`368.4 nW → 31.9 nW`), yielding honest Mixed-VT total leakage reductions of **`-53.1%` to `-62.0%`** on storage/control flagship blocks (`mosaic_tile_l0_bank`: `-62.0%`, `22.77 mW → 8.65 mW`; `mosaic_chimera_vm_fetch`: `-55.5%`; `mosaic_rob`: `-53.1%`; `fe_iq_fair_basepc_32x4`: `-49.0%`; `fe_iq_xor_comp_32s`: `-28.0%`).
   - Upgraded STA from 1D mid-slew to **genuine 2D bilinear `(input_slew, output_load)` NLDM interpolation propagating actual output slews** (`cell_rise/fall` + `rise_transition/fall_transition`), removed the artificial `0.18 ns` `CK→Q` clamp, added FF `setup_rising` + `0.150 ns` clock uncertainty, characterized `CKGTX2` `E/TE` setup & hold hazards (`+0.1878 ns` worst-table SS125C hold on `E`, `+0.1784 ns` on `TE`), and charged real area & leakage for balanced `BUFX4` HFN buffer trees (`fanout > 16`).
3. **Honest Multi-VT Implant Legality Disclosure (`P0-3`):**
   - `N551P6M_ecos.lef` declares `NVT1`, `PVT1`, `NVT3`, and `PVT3` as bare `TYPE MASTERSLICE` layers with **zero spacing/width/enclosure DRC rules**. Macro LEFs contain **`1,450`** implant OBS rectangles per VT flavor (`725 NVT1 + 725 PVT1` in LVT; `725 NVT3 + 725 PVT3` in HVT; `0` in SVT — correcting the prior `1,438` undercount). Reported `0.000%` area deltas reflect **iso-footprint cell swaps only**, prior to VT-matched fillers, well-taps, and implant-spacing padding verified by **foundry DRC/LVS signoff**.
4. **Honest Fair-Baseline Assessment of `mosaic_xor_fe_iq_comp.sv` (`P1-2`, `P1-5`):**
   - Fixed the `MODE_RAW` `slot_nmask_q` write bug, gated all simulation telemetry behind `parameter bit ENABLE_TELEMETRY = 1'b0` (synthesized area/FFs: `30,234` cells, `7,231` FFs, `129,742.6 µm²` pre-HFN / `141,619.0 µm²` w/ HFN), collapsed 4× duplicate `pack_nibs16` packers into a single post-select packer, and made `push_ready_o` strictly payload-independent.
   - Benchmarked fairly against an **iso-capacity base-PC + length pre-decode fetch queue** (`ics55_fair_basepc_fe_iq_ref`: `1×64b base_pc + 4×3b len + 128b insn`, distinct from post-decode `mosaic_idec_queue` and naive `4×64b` PC queues). **Honest Verdict at `NUM_SLOTS=32`:** `mosaic_xor_fe_iq_comp` does **not** reduce physical FFs or area vs `fe_iq_fair_basepc_32x4` (`7,231` vs `7,225` FFs; `141.6k` vs `106.2k µm²` w/ HFN; `0.744×–0.855×` physical-FF efficiency because the `2,048b` anchor table and `1,024b` nmask FFs offset slot compaction at 32 slots). Its verified advantage at `NUM_SLOTS=32` is **`-44.3%` to `-73.7%` write-port bit-toggle reduction** on real live **Spike dynamic execution traces** (`24,000` insns/ELF, zero synthetic loop splicing), while physical FF/area break-even requires deeper queues (`NUM_SLOTS >= 64..128`).
5. **`mosaic_rob_pc_comp.sv` Marked DO NOT INTEGRATE INTO `W4_STD_PROD` (`P1-3`):**
   - Fixed the same-tail checkpoint rollback bug using a wrap-free `NUM_CKPTS × NUM_CKPTS` age matrix (`ckpt_older_q`) and added elaboration guards (`NUM_PAGES >= NUM_FB_PAGES`, power-of-2 checks, `XLEN >= 16`).
   - **Integration Decision:** Explicitly marked **DO NOT INTEGRATE INTO `W4_STD_PROD` (Standalone Research Prototype)**. Production `rtl/core/backend/mosaic_rob.sv` already implements banked `FTQ_SLOTS` page-base compression (`3,508` FFs, `87.4k µm²` pre-HFN / `96.0k µm²` w/ HFN, `16.749 ns` SS125C, `-53.1%` FF125C MixVT leakage for the **entire** 64-entry ROB), strictly outperforming standalone `mosaic_rob_pc_comp` (`183.9k µm²` pre-HFN / `199.9k µm²` w/ HFN, `56.681 ns` SS125C, `+25.5%` FF125C MixVT leakage).
6. **Deepened Formal, Trace & Mutant Verification Closure (`P1-4`, `P1-5`, `P2-1`):**
   - **PDK Verilog Equivalence:** **`48/48`** combinational `ICsprout55_9T` simulation cells (`X1/X2/X4` across all 15 gate families + `MX2` 4-state fix) proven bit-exact against official PDK `ICsprout55_9TSVT_basic.v` via Yosys `equiv_simple -undef`.
   - **SymbiYosys (`formal/ics55_cell_and_xor_fe_equiv.sby`):** **`12/12` PASS** (`7/7` prove/BMC/cover PASS including deepened `bmc_rob_pc` at `depth 12`, `bmc_xor_fe_iq` at `depth 10`, un-tied `rst_ni` `prove_icg_equiv`, and **`5/5` compile-time RTL mutants KILLED**; `225.07 s` wall time at `--jobs 2`).
   - **Verilator Bench (`archive/sim_prototypes/tb_w24_ics55_cell_xor_bench.cpp`):** `20,000` cell-lib vectors (`0` skipped warmup, `179` ICG reset-ungate checks), `0/0` IQ/ROB mismatches across **10 workloads** (`4` live Spike dynamic traces + `4` separated cold static ELF scans + Chimera guest + adversarial 16-page stress), **`763` active ROB rollbacks (`207` same-tail)** verified bit-exact, and **`3/3` real compile-time `-DMUTANT_*` Verilator RTL binaries KILLED** (`exit != 0`).
   - **Synthesis Hygiene:** **`0 $dlatch`, `0 $div`, `0 $mod`** across all **26/26** Yosys `read_slang` syntheses (`OMP_NUM_THREADS=1`).

---

## 2. Locked ICsprout55 v2 PDK Provenance, Multi-VT Physics & Implant Legality

All Liberty timing, transition, setup/hold, and multi-rail leakage tables are locked to the **9 verified `ICsprout55 v2` NLDM Liberty files** on disk:

| File | Corner / Role | SHA-256 |
| --- | --- | --- |
| `ICsprout55_9TSVT_ss_v1p08_125c_basic_nldm.lib` | SVT Slow (`1.08 V`, `125 °C`, timing signoff) | `5514129f090ec6e6b20ec38e89e4b971db98184a796c0b2324dcffd8121d961c` |
| `ICsprout55_9TLVT_ss_v1p08_125c_basic_nldm.lib` | LVT Slow (`1.08 V`, `125 °C`) | `17967689fc0e80bd62c6f86174f741564c1a88bf0a0f5c0b7eb0d9d753660cc3` |
| `ICsprout55_9THVT_ss_v1p08_125c_basic_nldm.lib` | HVT Slow (`1.08 V`, `125 °C`) | `fc825a6aa0ebbad47b150d4a5ee781d905a98d3a97c28cf26fa7462ab5b6ddda` |
| `ICsprout55_9TSVT_ff_v1p32_125c_basic_nldm.lib` | SVT Fast-Hot (`1.32 V`, `125 °C`, leakage signoff) | `9c99c768d1253581cc4c453b5e3acb0e09a8eb655596d7e63df61b2d8e58c574` |
| `ICsprout55_9TLVT_ff_v1p32_125c_basic_nldm.lib` | LVT Fast-Hot (`1.32 V`, `125 °C`) | `34cf5b5b3cb03215beecfbd2229eeb1a4d0e95153ba7dd02beda3d1e5740ba18` |
| `ICsprout55_9THVT_ff_v1p32_125c_basic_nldm.lib` | HVT Fast-Hot (`1.32 V`, `125 °C`) | `d5533e76108112574733110d105f2fca62cf4734b7246f06396341f7ffc994df` |
| `ICsprout55_9TSVT_tt_v1p2_25c_basic_nldm.lib` | SVT Typical (`1.20 V`, `25 °C`) | `3b1f37c3a9f2a51bb88e9d89414605d3a52a7b0aec69971b57715cc404a4c08a` |
| `ICsprout55_9TLVT_tt_v1p2_25c_basic_nldm.lib` | LVT Typical (`1.20 V`, `25 °C`) | `8c92cd211f71acbab0fea5bf689b1e08e182f193ca54ac7a39fd5cf9bae2fbea` |
| `ICsprout55_9THVT_tt_v1p2_25c_basic_nldm.lib` | HVT Typical (`1.20 V`, `25 °C`) | `cba3fa94922851c0d245e799f827681a505388516768fd9efb466f6f8433e364` |
| `N551P6M_ecos.lef` | Tech LEF (`SITE SC9T_site`, `0.2×1.8 µm`) | `8fae4f13f733e77460cf79573df7ffbbd48ee73841d701792e4b7416c118b3ed` |

### 2.1 Honest `VDD + VNW + VPW` Multi-Rail Leakage Physics (719 Cells/VT)

| Corner | SVT Avg (`VDD` / `VNW` / **Total**) | LVT Avg (`VDD` / `VNW` / **Total**) | HVT Avg (`VDD` / `VNW` / **Total**) | HVT Total Δ vs SVT |
| --- | :---: | :---: | :---: | ---: |
| `ss_v1p08_125c` | `3.849 / 4.568 / 8.417 nW` (`54.3%` VNW) | `9.291 / 4.568 / 13.859 nW` | `0.378 / 4.578 / 4.956 nW` (`92.4%` VNW) | **`-41.1%`** (not `-90%`!) |
| `ff_v1p32_125c` | `351.7 / 16.7 / 368.4 nW` (`4.5%` VNW) | `934.1 / 16.7 / 950.8 nW` | `15.2 / 16.7 / 31.9 nW` (`52.4%` VNW) | **`-91.3%`** |
| `tt_v1p2_25c` | `1.07 / 0.002 / 1.07 nW` (`0.2%` VNW) | `4.19 / 0.0004 / 4.19 nW` | `0.064 / 0.014 / 0.078 nW` | **`-92.7%`** |

### 2.2 `CKGTX2_9T{SVT,LVT,HVT}` 2D NLDM Setup & Hold Hazard Characterization

| VT Flavor | Area (µm²) | SS125C `CK→Q` (`50ps/15fF`) | SS125C `E` Setup (`50ps`) | SS125C `E` Hold (`50ps`) | **SS125C `E` Hold Worst-Table** | **SS125C `TE` Hold Worst-Table** | FF125C Leak (`VDD` / **Total**) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | :---: |
| `CKGTX2_9TSVT` | `7.2` | `0.1443 ns` | `0.1067 ns` | `-0.0287 ns` | **`+0.1878 ns`** | **`+0.1784 ns`** | `325.8 / 343.2 nW` |
| `CKGTX2_9TLVT` | `7.2` | `0.1308 ns` | `0.0988 ns` | `-0.0268 ns` | `+0.0939 ns` | `+0.0841 ns` | `899.8 / 917.1 nW` |
| `CKGTX2_9THVT` | `7.2` | `0.2885 ns` | `0.2330 ns` | `-0.0639 ns` | **`+0.7206 ns`** | **`+0.6962 ns`** | `14.6 / 32.0 nW` |

*Signoff requirement:* At slow clock transitions (`0.866 ns`), `CKGTX2_9TSVT` exhibits `+0.1878 ns` positive hold on `E` (and `+0.7206 ns` on HVT). Phase 2 CTS MUST cap clock pin transition `<= 0.14 ns` and run explicit hold signoff on all `E`/`TE` pins (and avoid HVT ICGs on tight enable paths).

### 2.3 Multi-VT Implant Legality Boundary (`P0-3`)
- `N551P6M_ecos.lef` defines `NVT1`, `PVT1`, `NVT3`, and `PVT3` solely as bare `TYPE MASTERSLICE ;` declarations with **zero spacing, width, or enclosure DRC rules**.
- Direct parsing of the macro LEFs confirms **`1,450` implant OBS rectangles** in `ICsprout55_SC9T_BASIC_LVT` (`725 NVT1 + 725 PVT1`), **`1,450` implant OBS rectangles** in `ICsprout55_SC9T_BASIC_HVT` (`725 NVT3 + 725 PVT3`), and `0` in `SVT` (fixing the prior `1,438` undercount).
- Consequently, the `0.000%` area delta reported for Mixed-VT swaps reflects **identical `SC9T_site` footprints only**, before VT-matched filler cells, well-taps, and implant-spacing padding. OpenROAD alone cannot guarantee mixed-VT implant abutment legality from `N551P6M_ecos.lef`; **ZERO (`0`) blocks** in `icsprout55_cell_opt` have run Multi-VT OpenROAD PnR, and **foundry DRC/LVS signoff** is mandatory in Phase 2.

---

## 3. Architecture & Integration Status of Delivered Artifacts

### 3.1 ICsprout55 9T Primitive Library & ICG Binding (`P0-1`, `P2-1`)

All 15 gate families in `ics55_9t_primitives.sv` and `ics55_9t_sim_cells.sv` now support `parameter int unsigned DRIVE = 1` (`1/2/4 → X1/X2/X4`) and `VT_CLASS` (`0=SVT, 1=LVT, 2=HVT`) with elaboration `$error` guards on all width/drive/VT parameters.

| Module | File | Integration Status | Exact Instantiated `ICsprout55_9T` Cells (`USE_ICS55_CELLS=1`, verified in `ppa_summary.json`) |
| --- | --- | :---: | --- |
| `mosaic_icg` | `rtl/common/mosaic_icg.sv` | **Conditional PDK Binding** (`SYNTH_ICSPROUT55`) | `CKGTX2: 1` (`7.2 µm²`) |
| `ics55_multi_vt_icg` | `cell_lib/ics55_multi_vt_icg.sv` | Standalone / Unwired | `CKGTX2: 1, NAND2BX0P5: 1` (`9.4 µm²`, reset-ungated `.E(en_i \| ~rst_ni)`) |
| `ics55_csa42_vec` (64b) | `cell_lib/ics55_csa42_vec.sv` | Standalone / Unwired | `ADDFX1: 128, ADDHX1: 64, AOI21X1: 117, CLKXOR2X1: 63, INVX1: 62, NAND2X1: 75, NOR2X1: 54, OAI21X1: 75` (`638` cells) |
| `ics55_prefix_viota_popcnt` (16b) | `cell_lib/ics55_prefix_viota_popcnt.sv` | Standalone / Unwired | `ADDFX1: 16, ADDHX1: 54` (`70` cells; constant-`B=0` `ADDF`s replaced by `ADDH`, `-5.6%` area) |
| `ics55_aoi_picker_select` (16b FF2) | `cell_lib/ics55_aoi_picker_select.sv` | Standalone / Unwired | `INVX1: 30, NAND2X1: 16, NAND3X1: 2, NAND4X1: 2, NOR2X1: 30, NOR3X1: 14, NOR4X1: 32` (`126` cells; removed 16 constant-tied `AOI21` & duplicate `INVX1`, `-13.6%` area) |
| `ics55_xnor_tag_cmp` (64b / 90b) | `cell_lib/ics55_xnor_tag_cmp.sv` | Standalone / Unwired | 64b: `XNOR2X1: 64, NAND4X1: 17, NOR4X1: 4, NOR2X1: 1, INVX1: 1` (`87` cells); 90b: `XNOR2X1: 90, NAND4X1: 25, NOR4X1: 6, NOR3X1: 1, INVX1: 1` (`123` cells) |

### 3.2 XOR-Catalyst Compressed Frontend / IQ Buffer (`rtl/core/frontend/mosaic_xor_fe_iq_comp.sv`) — Standalone / Unwired
- **P1-2 Hardware Fixes Applied:**
  1. Fixed `slot_nmask_q` write bug: gated with `if (enc_is_comp_c && (enc_mode_c != MODE_TXOR_EXACT))` so `MODE_RAW` holds `slot_nmask_q` static (`0` mask toggles), and updated telemetry to count **all** metadata write-port toggles (`mode`, `anchor`, `cnt`, `lens`, `nmask`, `payload`).
  2. Guarded all simulation telemetry (`stat_*_q`, `prev_*_q`, `popcnt*`) behind `parameter bit ENABLE_TELEMETRY = 1'b0` (synthesized at `0`, eliminating `~481` telemetry FFs and 3× serial 64-step popcnt loops).
  3. Selected the winning XOR mode first and routed it through a **single** balanced Blelloch/Brent-Kung `pack_nibs16` packer (eliminating 4× duplicate packers).
  4. Made `push_ready_o` strictly payload-independent (`!hold_i && !flush_i && (free_slots_c >= 2) && raw_pc_has_free_c`), eliminating combinational timing loops from `push_insn_i`/`push_pc_i` to `push_ready_o`.

### 3.3 `rtl/core/backend/mosaic_rob_pc_comp.sv` — **DO NOT INTEGRATE INTO `W4_STD_PROD` (Standalone Research Prototype)**
- **P1-3 Bug Fixes Applied:** Added wrap-free `NUM_CKPTS × NUM_CKPTS` checkpoint age matrix `ckpt_older_q` so rolling back to an older checkpoint sharing the exact same `tail_ptr_q` cleanly squashes younger same-tail checkpoints; added elaboration `$error` guards (`NUM_PAGES >= NUM_FB_PAGES`, power-of-2 checks, `XLEN >= 16`).
- **Why DO NOT INTEGRATE INTO `W4_STD_PROD`:** Production `rtl/core/backend/mosaic_rob.sv` already implements banked `FTQ_SLOTS` page-base compression (`3,508` FFs, `87.4k µm²` pre-HFN / `96.0k µm²` w/ HFN, `16.749 ns` SS125C for the entire 64-entry ROB), which strictly beats standalone `mosaic_rob_pc_comp` (`183.9k µm²` pre-HFN / `199.9k µm²` w/ HFN, `56.681 ns` SS125C due to the O(128) 1-cycle rollback refcount recompute scan).

---

## 4. Host ICsprout55 9T 2D NLDM Multi-VT PPA Evaluation (`post_synth_2d_nldm_sta_not_pnr`)

All **26/26** modules were synthesized on host via `yosys -m slang.so` (`read_slang --std 1800-2017 -j 1 -DSYNTHESIS`, `OMP_NUM_THREADS=1`, `0 $dlatch / 0 $div / 0 $mod`) against real `ICsprout55_9TSVT_ss_v1p08_125c_basic_nldm.lib`, then evaluated with genuine 2D bilinear `(slew, load)` NLDM STA (`0.050 ns` primary/clock slew, `0.150 ns` clock uncertainty, FF `setup_rising`, `0.002 pF/fo` wire load, `0.015 pF` PO load, charged `BUFX4` HFN trees for `fo > 16`, `lvt_slack_frac = 0.15`, `hvt_margin_frac = 0.02`) across all **3 corners**. Full JSON: [ppa_summary.json](ppa_summary.json).

### 4.1 Group 1: ICsprout55 9T Primitives & `mosaic_icg` (`USE_ICS55_CELLS=0` vs `1`)

| Module | Mode | Cells (FF/ICG) | Area (µm²) | SS125C Delay SVT / MixVT (ns) | Delay Δ vs Behav (SS) | SS125C SVT Leak `VDD` / **Total** (µW) | FF125C Leak SVT / MixVT **Total** (µW) | MixVT Split (L/S/H) |
| --- | --- | ---: | ---: | :---: | ---: | :---: | :---: | :---: |
| `ics55_csa42_vec` (64b) | Behav (`=0`) | 664 (0/0) | 2,298.6 | 18.659 / 16.920 | — | 0.753 / **2.802** | 115.4 / **77.2** (`-33.1%`) | 21 / 8 / 71% |
| `ics55_csa42_vec` (64b) | **ICS55 (`=1`)** | **638** (0/0) | 2,552.4 | **2.885 / 2.655** | **`-84.5%`** | 1.020 / **3.150** | 132.2 / 344.5 (`+160.7%`) | 95 / 4 / 1% |
| `ics55_prefix_viota_popcnt` (16b) | Behav (`=0`) | 102 (0/0) | 273.2 | 8.299 / 7.301 | — | 0.081 / **0.358** | 13.7 / 34.8 (`+154.8%`) | 78 / 12 / 11% |
| `ics55_prefix_viota_popcnt` (16b) | **ICS55 (`=1`)** | **70** (0/0) | 466.6 | **3.126 / 2.835** | **`-62.3%`** | 0.218 / **0.540** | 28.5 / 38.9 (`+36.1%`) | 43 / 20 / 37% |
| `ics55_aoi_picker_select` (16b FF2) | Behav (`=0`) | 89 (0/0) | 193.7 | 7.054 / 6.690 | — | 0.032 / **0.253** | 6.2 / 7.2 (`+16.9%`) | 30 / 18 / 52% |
| `ics55_aoi_picker_select` (16b FF2) | **ICS55 (`=1`)** | 126 (0/0) | 218.9 | **4.715 / 4.571** | **`-33.2%`** | 0.048 / **0.334** | **5.8** / 6.8 (`+16.4%`) | 33 / 28 / 40% |
| `ics55_xnor_tag_cmp` (64b) | Behav (`=0`) | 145 (0/0) | 317.5 | 1.496 / 1.272 | — | 0.068 / **0.428** | 12.3 / 25.8 (`+109.9%`) | 77 / 19 / 4% |
| `ics55_xnor_tag_cmp` (64b) | **ICS55 (`=1`)** | **87** (0/0) | **308.9** | **1.108 / 0.973** | **`-25.9%`** | 0.132 / **0.405** | 18.4 / 48.4 (`+163.8%`) | 99 / 0 / 1% |
| `ics55_xnor_tag_cmp` (90b) | Behav (`=0`) | 239 (0/0) | 503.6 | 1.908 / 1.756 | — | 0.096 / **0.681** | 17.6 / 45.6 (`+159.1%`) | 84 / 16 / 0% |
| `ics55_xnor_tag_cmp` (90b) | **ICS55 (`=1`)** | **123** (0/0) | **437.8** | **1.220 / 1.074** | **`-36.1%`** | 0.186 / **0.571** | 25.8 / 68.2 (`+164.0%`) | 99 / 0 / 1% |
| `ics55_multi_vt_icg` (`DRIVE=2`) | Behav (`=0`) | 3 (1/0) | 12.6 | 0.556 / 0.500 | — | 0.003 / **0.013** | 0.50 / 1.10 (`+119.3%`) | 67 / 33 / 0% |
| `ics55_multi_vt_icg` (`DRIVE=2`) | **ICS55 (`=1`)** | **2** (1/1) | **9.4** | **0.417 / 0.387** | **`-25.0%`** | 0.004 / **0.011** | **0.44** / 0.61 (`+40.8%`) | 50 / 50 / 0% |
| `mosaic_icg` (`SYNTH_ICSPROUT55`) | **CKGTX2** | **1** (1/1) | **7.2** | **0.263 / 0.263** | — | 0.004 / **0.008** | **0.34 / 0.34** | 0 / 100 / 0% |

*Note on balanced combinational cones:* On balanced arithmetic/tag trees (`csa42`, `tag64/90`), uniform `15%`-slack LVT promotion promotes `95%–99%` of cells to LVT (`+160%` FF125C leakage) for an extra `8%–12%` speedup; keeping these primitives in **SVT** already captures `-25.9%` to `-84.5%` structural speedup without LVT leakage overhead.

### 4.2 Groups 2 & 3: Fair Pre-Decode Fetch Queue, XOR FE/IQ & Standalone ROB PC Prototype

| Module (Role) | Cells | FFs | HFN `BUFX4` | Pre-HFN / **Tot Area** (µm²) | SS125C Delay SVT / MixVT (ns) | SS125C Total Leak SVT / MixVT (µW) | **FF125C Total Leak SVT / MixVT (µW)** | FF125C Leak Δ | MixVT (L/S/H) |
| --- | ---: | ---: | ---: | :---: | :---: | :---: | :---: | ---: | :---: |
| `ics55_fair_basepc_fe_iq_ref` (`16×4` fair base-PC) | 8,869 | 3,877 | 930 | 55,853 / **59,201** | 23.139 / 20.511 | 59.96 / 51.53 (`-14.1%`) | 2,659 / **1,304** | **`-50.9%`** | 13 / 7 / 81% |
| **`ics55_fair_basepc_fe_iq_ref` (`32×4` fair base-PC)** | **15,026** | **7,225** | 1,908 | 99,285 / **106,154** | 24.232 / 21.347 | 107.38 / 93.41 (`-13.0%`) | 4,819 / **2,458** | **`-49.0%`** | 12 / 7 / 82% |
| `ics55_uncomp_fe_iq_ref` (`32×4` naive 4×64b PC) | 23,530 | 12,791 | 3,219 | 168,061 / **179,649** | 7.394 / 6.561 | 178.83 / 150.67 (`-15.7%`) | 8,142 / **2,761** | **`-66.1%`** | 1 / 2 / 98% |
| `mosaic_idec_queue` (`32×4` post-decode IQ, distinct) | 43,947 | 15,499 | 4,162 | 224,294 / **239,277** | 8.098 / 7.397 | 253.78 / 244.86 (`-3.5%`) | 10,682 / **9,064** | **`-15.1%`** | 0 / 45 / 54% |
| **`mosaic_xor_fe_iq_comp` (`32` half-slots, `TELEM=0`)** | 30,234 | **7,231** | 3,299 | 129,743 / **141,619** | 23.722 / 21.303 | 159.94 / 147.20 (`-8.0%`) | 6,341 / **4,564** | **`-28.0%`** | 13 / 23 / 64% |
| `ics55_uncomp_rob_pc_ref` (`128×64b` + 8 ckpt) | 85,346 | 8,927 | 12,474 | 283,813 / **328,719** | 9.210 / 8.611 | 414.11 / 396.15 (`-4.3%`) | 15,204 / **12,099** | **`-20.4%`** | 24 / 21 / 55% |
| `mosaic_rob_pc_comp` *(DO NOT INTEGRATE)* | 59,692 | 3,205 | 4,427 | 183,925 / **199,862** | 56.681 / 51.899 | 251.21 / 261.71 (`+4.2%`) | 9,127 / 11,452 | `+25.5%` | 40 / 20 / 40% |

### 4.3 Group 4: Multi-VT (`SVT` vs `LVT+SVT+HVT`) on Existing Flagship MosaicRV Modules (Iso-Footprint Only)

| Flagship Module | Cells (FFs) | HFN `BUFX4` | Pre-HFN / **Tot Area** (µm²) | SS125C Delay SVT / MixVT (ns) | Delay Δ (SS) | SS125C Leak SVT / MixVT (`VDD` → **Total** µW) | **FF125C Total Leak SVT / MixVT (µW)** | **FF125C Leak Δ** | TT25C Total Δ | MixVT (L/S/H) |
| --- | ---: | ---: | :---: | :---: | ---: | :---: | :---: | ---: | ---: | :---: |
| `mosaic_chimera_vm_fetch` | 6,948 (796) | 565 | 19,191 / **21,225** | 19.097 / **16.594** | **`-13.1%`** | `6.50→3.07` / **`27.43→24.02`** (`-12.4%`) | `907.5` / **`404.2`** | **`-55.5%`** | `-43.9%` | 5 / 1 / 94% |
| `mosaic_aux6_rename` | 3,819 (390) | 132 | 10,859 / **11,335** | 13.278 / **11.781** | **`-11.3%`** | `2.87→2.32` / **`13.96→13.42`** (`-3.9%`) | `420.7` / **`355.4`** | **`-15.5%`** | `+10.6%` | 23 / 23 / 54% |
| `mosaic_l2_xor_comp` | 42,803 (5,722) | 4,289 | 148,504 / **163,944** | 12.100 / **11.010** | **`-9.0%`** | `53.31→54.62` / **`199.12→200.51`** (`+0.7%`) | `7,294.5` / `8,637.0` | `+18.4%` | `+53.0%` | 30 / 16 / 54% |
| `mosaic_tile_l0_bank` | 89,587 (39,534) | 9,059 | 507,315 / **539,927** | 19.021 / **17.915** | **`-5.8%`** | `154.37→67.58` / **`552.38→466.04`** (`-15.6%`) | `22,766.8` / **`8,647.8`** | **`-62.0%`** | `-52.8%` | 12 / 10 / 78% |
| `mosaic_rob` (`p3`, 64-entry) | 23,595 (3,508) | 2,410 | 87,358 / **96,034** | 16.749 / **15.610** | **`-6.8%`** | `29.95→14.74` / **`113.04→97.89`** (`-13.4%`) | `4,188.1` / **`1,964.7`** | **`-53.1%`** | `-51.6%` | 1 / 33 / 66% |
| **Subtotal (5 storage/ctrl)** | **166,752 (49,950)** | **16,455** | **773,227 / 832,465** | — | **`-5.8%` to `-13.1%`** | `247.0→142.3` / **`905.9→801.9`** (`-11.5%`) | **`35,577.6 → 20,009.1`** | **`-43.8%`** | `-29.7%` | **15 / 14 / 71%** |
| `mosaic_vec_alu`\* (21 `$mul`) | 120,672 (472) | 6,997 | 423,282 / **448,471** | 62.238 / **56.830** | **`-8.7%`** | `166.67→250.03` / **`563.79→647.35`** (`+14.8%`) | `23,454.0` / `37,523.1` | `+60.0%` | `+126.2%` | 54 / 5 / 42% |

*\*Honest Multi-VT takeaway:* Including `VNW` reveals why `ss_v1p08_125c` total leakage drops only `-11.5%` across the 5 storage/control blocks (`VNW` is VT-invariant!), whereas at true worst-case leakage corner **`ff_v1p32_125c`** (39× higher static power), Mixed-VT slashes total leakage by **`-43.8%` (`35.58 mW → 20.01 mW`)** — and by **`-59.1%`** across the 4 register-dominant blocks (`tile_l0_bank`, `rob`, `chimera_vm_fetch`, `aux6_rename`), while balanced wide combinational cones (`mosaic_l2_xor_comp`, `mosaic_vec_alu`) require tighter LVT slack thresholds (`<= 5%`) and structural CSA depth reduction first.

---

## 5. Real Dynamic Spike Trace vs. Cold Static ELF Verilator Benchmark (`P1-5`)

Executed `archive/sim_prototypes/tb_w24_ics55_cell_xor_bench.cpp` under Verilator 5.052 (`-std=c++17 -Wall -Wextra -Werror` clean) with **zero synthetic `<256B` loop splicing**. Live **Spike dynamic execution traces** (`--log-commits`, `24,000` instructions skipping boot/BSS `< 0x80000100`) are cleanly separated from once-through **cold static ELF `.text` scans**. Full JSON: [trace_compression_metrics.json](trace_compression_metrics.json).

| Workload | Trace Kind | Insns (Uniq PCs) | Compressed Bundles | Effective IQ Cap | **Phys FF Eff vs Fair Base-PC** | **Write-Port Toggle Δ** | ROB Page Hit % | ROB FB / Stalls | **ROB Rollbacks (Same-Tail)** | IQ / ROB Mismatch |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | :---: | ---: | :---: |
| `coremark_perf_rva23` | **Spike dynamic** | 24,000 (876) | 5,108 / 7,717 (**66.2%**) | **1.49×** | `0.744×` | **`-44.80%`** | 99.98% | 0 / 0 | **133 (5)** | **0 / 0** |
| `dhrystone_rva23` | **Spike dynamic** | 24,000 (379) | 6,203 / 8,059 (**77.0%**) | **1.63×** | `0.803×` | **`-44.30%`** | 99.99% | 0 / 0 | **141 (5)** | **0 / 0** |
| `fp_vec_bench_rv64gcv` | **Spike dynamic** | 24,000 (445) | 6,264 / 7,350 (**85.2%**) | **1.74×** | `0.855×` | **`-73.66%`** | 100.00% | 0 / 0 | **129 (5)** | **0 / 0** |
| `wasm_sw_interp_rv64gc` | **Spike dynamic** | 24,000 (523) | 5,229 / 7,121 (**73.4%**) | **1.58×** | `0.782×` | **`-54.36%`** | 99.99% | 0 / 0 | **124 (5)** | **0 / 0** |
| `coremark_perf_rva23` | Cold static ELF | 6,906 (6,906) | 248 / 1,727 (14.4%) | 1.08× | `0.557×` | `+2.14%` | 99.90% | 0 / 0 | **26 (2)** | **0 / 0** |
| `dhrystone_rva23` | Cold static ELF | 3,368 (3,368) | 125 / 842 (14.9%) | 1.08× | `0.558×` | `+1.20%` | 99.88% | 0 / 0 | **12 (1)** | **0 / 0** |
| `fp_vec_bench_rv64gcv` | Cold static ELF | 1,147 (1,147) | 20 / 287 (7.0%) | 1.04× | `0.538×` | `+2.11%` | 99.74% | 0 / 0 | **4 (1)** | **0 / 0** |
| `wasm_sw_interp_rv64gc` | Cold static ELF | 2,622 (2,622) | 63 / 656 (9.6%) | 1.05× | `0.545×` | `+1.80%` | 99.84% | 0 / 0 | **10 (1)** | **0 / 0** |
| `risc64_fixed32_v2_guest` | Chimera guest | 684 (96) | 127 / 171 (**74.3%**) | **1.59×** | `0.787×` | **`-55.95%`** | 99.56% | 0 / 0 | **2 (0)** | **0 / 0** |
| `adversarial_max_entropy_16page` | Stress | 800 (—) | 48 / 189 (25.4%) | 1.15× | `0.587×` | `+1.80%` | 79.41% | **24 / 10,139** | **182 (182)** | **0 / 0** |

- **Cell-Library Equivalence (`tb_w24_ics55_cell_xor_bench`):** `20,000` vectors across all 5 primitives (`0` skipped warmup, `179` ICG reset-ungate checks): **`PASS (0 mismatches)`**.
- **Real Compile-Time Verilator RTL Mutants (`3/3` KILLED, zero host C++ fault faking):**
  - `-DMUTANT_CSA_DROP_CARRY` -> **KILLED** (`exit=1`, caught by cell-lib verifier)
  - `-DMUTANT_XOR_IQ_DROP_BIT` -> **KILLED** (`exit=1`, `iq_mismatches=48`)
  - `-DMUTANT_ROB_PC_BAD_PAGE_IDX` -> **KILLED** (`exit=1`, caught on exception PC readback)

---

## 6. Formal Verification & Mutant-Kill Closure (`P1-4`)

Executed via `python3 -B scripts/run_sby_parallel.py --suite ics55_cell_and_xor_fe_equiv --jobs 2 --timeout 360 --json build/sby_ics55_v2_summary.json` (**`12/12` PASS**: **`7/7` prove/BMC/cover PASS**, **`5/5` compile-time RTL mutants KILLED**, `0` failures, `225.07 s` wall time):

| SBY Task | Mode / Depth / Engine | Scope Proven (Transparent Harness Parameters) | Runtime | Verdict |
| --- | --- | --- | ---: | :---: |
| `prove_cells_comb` | Unbounded `prove` (`smtbmc z3`) | Bit-exact equivalence (`USE_ICS55_CELLS=0` vs `1`) for `ics55_csa42_vec` (`W=16,64`), `ics55_prefix_viota_popcnt` (`W=16`), `ics55_aoi_picker_select` (`N=16`), `ics55_xnor_tag_cmp` (`64b,90b`) | 38.81 s | **PASS** |
| `prove_icg_equiv` | Unbounded `prove` (`abc pdr`) | Unbounded sequential glitch-free equivalence & anti-reset-lockup of `ics55_multi_vt_icg` with **un-tied arbitrary `rst_ni`** across SVT X2, LVT X1, and HVT X4 | 0.26 s | **PASS** |
| `bmc_xor_biject_128b` | Exhaustive `bmc` `d=4` (`abc bmc3`) | 100% lossless round-trip bijection across **unconstrained `2^128` payloads × `2^256` PCs** across all 32 nibbles & all 6 modes (`ZERO/STAR/CHAIN/TXOR/TXOR_EXACT/RAW`) | 55.07 s | **PASS** |
| `bmc_xor_fe_iq` | Deep `bmc` **`d=10`** (`abc dc2; bmc3 -c`) | `IQ_SLOTS=4, IQ_ANCHORS=2, IQ_PAGES=2, RAW_PC_SLOTS=2`, 14 strategic active nibbles (all 4 lanes, all 6 modes, bit 56 mutant target) + 4-page seq/non-seq PCs: proves FIFO order, partial pops, wrap-around, flush, and anchor/page refcount drain-to-0 & reuse | 131.17 s | **PASS** |
| `bmc_rob_pc` | Deep `bmc` **`d=12`** (`abc dc2; bmc3 -c`) | Scaled `R_ENTRIES=4, R_PAGES=2, R_FB_PAGES=1, R_CKPTS=2`, 4 distinct pages (`>3` slots), `0..2`-wide multi-page alloc/retire: proves 3× circular wrap-around, post-wrap readback/retire/rollback, same-tail checkpoint age ordering, fallback spill, and lossless table-full stall | 146.68 s | **PASS** |
| `cover_xor_fe_iq` | `cover` `d=12` (`smtbmc z3`) | Reachability on identical `bmc_xor_fe_iq` harness: all 6 modes (`ZERO/STAR/CHAIN/TXOR/TXOR_EXACT/RAW`), flush recovery, and anchor refcount drain-to-0 & post-drain reuse | 2.17 s | **PASS** |
| `cover_rob_pc` | `cover` `d=14` (`smtbmc z3`) | Reachability on identical `bmc_rob_pc` harness: fallback page spill, lossless table-full stall, 1-cycle rollback (`occ>2`), post-wrap live readback, and same-tail checkpoint rollback | 1.68 s | **PASS** |
| `mutant_csa_drop_carry` | `smtbmc z3` (`MUTANT_CSA_DROP_CARRY`) | Compile-time RTL fault on CSA carry propagation | 3.86 s | **KILLED** |
| `mutant_picker_wrong_prio` | `smtbmc z3` (`MUTANT_PICKER_WRONG_PRIO`) | Compile-time RTL fault inverting picker priority | 4.70 s | **KILLED** |
| `mutant_tag_mask_bit` | `smtbmc z3` (`MUTANT_TAG_MASK_BIT`) | Compile-time RTL fault masking tag comparator bit | 3.92 s | **KILLED** |
| `mutant_xor_iq_drop_bit` | `smtbmc z3` (`MUTANT_XOR_IQ_DROP_BIT`) | Compile-time RTL fault flipping `dec_unpacked[56]` | 1.84 s | **KILLED** |
| `mutant_rob_pc_bad_page_idx` | `smtbmc z3` (`MUTANT_ROB_PC_BAD_PAGE_IDX`) | Compile-time RTL fault flipping ROB exception page index | 1.30 s | **KILLED** |

Additionally, **`48/48`** combinational `ICsprout55_9T` simulation cells (`X1`, `X2`, `X4` across all 15 gate families + `MX2` 4-state `X`-propagation fix) in `ics55_9t_sim_cells.sv` were formally proven bit-exact against official PDK `ICsprout55_9TSVT_basic.v` via Yosys `equiv_simple -undef`.

---

## 7. Strictly Honest Status Boundary: Verified Now vs. Phase 2

| Dimension | Track R5 (Verified & Audited Now) | Phase 2 (Required Before Tapeout Signoff) |
| --- | --- | --- |
| **Cell Library (`cell_lib/`) & `mosaic_icg.sv`** | Dual-mode `DRIVE ∈ {1,2,4}` & `VT_CLASS` RTL, `mosaic_icg.sv` `SYNTH_ICSPROUT55` `CKGTX2_9TSVT` binding, reset-safe `ics55_multi_vt_icg`, `48/48` PDK Verilog `equiv_simple -undef`, unbounded SBY proofs, `5/5` mutants KILLED, real 2D NLDM synthesis | Instantiate standalone `cell_lib/` primitives inside `mosaic_vec_alu`, `mosaic_tile_l0_bank`, `mosaic_rob`, `mosaic_idec_queue` |
| **XOR FE/IQ (`mosaic_xor_fe_iq_comp`)** | Standalone lossless formal proofs (`d=10` + `2^128` bijection), real Spike dynamic + cold static Verilator benchmarks (`-44%` to `-74%` dynamic toggles), fair base-PC baseline comparison, `3/3` compile-time RTL mutants KILLED | Pipeline encoder across `F2→IQ` (`<6 ns`), evaluate `NUM_SLOTS >= 64` for physical-FF break-even, integrate into core frontend & close full-core differential regression |
| **ROB PC (`mosaic_rob_pc_comp`)** | Same-tail checkpoint fix proven (`d=12` BMC + `763` sim rollbacks), **explicitly marked DO NOT INTEGRATE INTO `W4_STD_PROD`** | Remain standalone research prototype; retain production `rtl/core/backend/mosaic_rob.sv` banked `FTQ_SLOTS` in `W4_STD_PROD` |
| **Physical / Multi-VT Signoff** | Host `post_synth_2d_nldm_sta_not_pnr` across `ss_v1p08_125c`, `ff_v1p32_125c`, `tt_v1p2_25c` with `VDD+VNW+VPW` leakage, FF/ICG setup & hold characterization, charged `BUFX4` HFN trees, `0 $dlatch/$div/$mod`, `0` PnR blocks | OpenROAD place-and-route with post-route SPEF/OpenSTA timing (including CTS transition cap `<= 0.14 ns` & `CKGTX2` `E/TE` hold signoff), VT-matched fillers/taps, and **foundry DRC/LVS signoff** for `NVT1/PVT1` & `NVT3/PVT3` implant abutment |
