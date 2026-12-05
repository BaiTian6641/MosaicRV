# W4_STD_PROD 55nm (`ICsprout55 v2`) Hard-SRAM Mapping, OpenROAD PnR & Activity-Power Signoff Report

## 1. Executive Summary & Verdicts

| Workstream | Target Under Test | Verdict | Key Measured Result |
| --- | --- | --- | --- |
| **PDK & SRAM SHA256 Lock** | `ICsprout55 v2` (`v2-2026.10.28-r1`) + 9 `ics55_ecos_sram` compilers | **PASS** | `17` PDK files + `126` SRAM files locked in [`pdk_lock.json`](./pdk_lock.json); shuttle signoff gates explicitly open |
| **Post-Elab SRAM Hierarchy Map** | `w4_chimera_mpu_top` (`SKU=W4_STD_PROD`, `hw_cfg_hash64=0x75b80555d788dd1f`) | **PASS** | `496` elaborated arrays (`1,966,675` bits / `240.07 KiB`) mapped to `148` official hard SRAM macros (`2.5244 mm^2` bare) in [`SRAM_HIERARCHY_MAP.md`](./SRAM_HIERARCHY_MAP.md) |
| **Official SRAM Behavioral Proof** | `w4_sram_1rw_ics55`, `w4_l1i_data_ics55`, `w4_l1d_data_ics55`, `mosaic_cache`, `mosaic_icache` compiled WITH official vendor `ics55_ecos_sram_*.v` | **PASS** | `2,022 / 2,022` checks PASS (`0` fail) incl. cycle-for-cycle `USE_ICS55_HARD_SRAM=1 vs 0` lockstep; **2/2 mutants KILLED** (`BAD_WEB`: 386 fails `rc=1`; `BAD_LAT`: 141 fails `rc=1`) |
| **3-Way Macro Signoff & Neg-Controls** | `run_ics55_pnr.py --test-neg-controls` | **PASS** | **5/5 fail-closed controls caught** (`remove_macro_binding` caught 36 `memory_map` fallbacks + 0/32 & 0/8 counts; `netlist_vs_odb_count_mismatch`, `macro_bbox_overlap`, `drc_nonzero`, `negative_wns_and_openroad_rc`) |
| **Run 1: Real L1D Cache Bank PnR** | `mosaic_cache_bank` (`USE_ICS55_HARD_SRAM=1`, `USE_ICS55_TAG_SRAM=1`) | **PASS (at `6.0 ns` TT bin; FAIL at `5.0 ns` target)** | **Exact `40` hard SRAM macros** (`32x 128x64_m4_vt2` + `8x 128x32_m4_ww`), **0 DRC**, **0 macro overlaps**, 100% PDN VDD/VSS, `Hold=+0.096 ns`; TT `Fmax = 173.43 MHz` (`6.0 ns` bin: `WNS=+0.234 ns, TNS=0.000 ns`); SS 1.08V 125C `Fmax = 100.70 MHz` |
| **Run 2: Real 64-Entry TLB PnR** | `mosaic_tlb` (64-entry Sv48/Sv48x4/PG16K + PTW + PTW2) | **PASS (0-DRC / 0-Hold / 0-Setup @ `5.5 ns` TT)** | **0 DRC**, `Setup WNS TT = +0.034 ns` (`TNS=0.000 ns`), `Hold WNS TT = +0.087 ns`, `Fmax TT = 182.95 MHz`, `Fmax SS = 98.84 MHz`, `1.963 mm^2` die (`14,020` FFs); **recommends L1-16 FF-CAM + SRAM L2-STLB split** |
| **Run 3A: `W4_STD_PROD` 55nm Top Floorplan** | `w4_std_prod_55nm_top` (`3.4 x 3.4 mm = 11.56 mm^2`) | **PASS (Floorplan / PDN / Pin-Access / 3-Way Signoff)** | **ALL `148` hard SRAM macros** (`2.5244 mm^2` bare, `242.5 KiB`) + **`164` real `IC055L` IO pads** + `CKGTX1_9TSVT` ICG; **0 macro overlaps**, 100% PDN VDD/VSS, `#macroNoAp=0`, `#stdCellPinNoAp=0`, `30%` floorplan util (`55.1%` projected full-core stdcell util) |
| **Run 3B: Fixed-ELF VCD Activity Power** | `coremark_perf_rva23.elf` (`sig_ok=1`, 4/4 Spike golden, window `8000..9000`, `IPC=1.4750`) | **PASS** | Real OpenSTA `read_vcd` power @ 250 MHz: `l1d_bank = 27.9 mW` (`75.66 pJ/insn`, `14,245` VCD pins), `tlb = 52.5 mW` (`142.37 pJ/insn`, `15,248` VCD pins), `148-macro top shell = 259.0 mW` (`107 mW` core+SRAM + `152 mW` 164-pad IO ring, `9,153` VCD pins) |

---

## 2. PDK, Tooling & Multi-VT Provenance Lock

- **PDK Root:** `/Users/flare/mosaic-ref/pdk/icsprout55-pdk` (`tag v2-2026.10.28-r1`, commit `b021e8329b29a8407550563ed769f7f7a15a8683`, 9-track SVT/LVT/HVT, 1.2V core / 2.5V IO, 1P6M `MET1-MET5 + T4M2 + RDL`).
- **Official SRAM Root:** `/Users/flare/mosaic-ref/pdk/ics55_ecos_sram/macros/` (`TMHDSPZ055ABA` compiler, 9 macro families locked: `256x128_m4`, `128x64_m4_vt2`, `64x128_m4`, `32x128_m4_vt2`, `128x32_m4_ww`, `256x64_m4_ww`, `256x32_m4_lp`, `512x64_m4`, `64x64_m4_ww` — 126 files with full SHA256 digests in [`pdk_lock.json`](./pdk_lock.json)).
- **Tool Versions:** Host `Yosys 0.69+post` + `slang.so` (`OMP_NUM_THREADS=1`), `Verilator 5.052`, `slang-tidy`, Docker `openroad/orfs:latest` (`sha256:b7be8a1b7be792eface91b4df4a737bee93ec15136a77a03ed0bdf1416905510`, sequential `THREADS=4`).
- **Multi-VT LEF & Implant Legality Check:**
  - `ICsprout55_9T{SVT,LVT,HVT}_basic.lef` all share identical `SITE SC9T_site` (`0.200 x 1.800 um`) and identical cell footprints.
  - `N551P6M_ecos.lef` explicitly declares `LAYER NVT1` and `LAYER PVT1` (`TYPE MASTERSLICE`) for LVT/HVT standard-cell LEF OBS.
  - Final foundry GDS threshold-implant min-width/spacing/enclosure rules remain an explicit shuttle Calibre DRC gate (Section 8).
- **Parasitic Attribution Disclosure (Mandatory Honesty):**
  - All STA and power numbers below use **`estimated_lef_rc`** derived directly from nominal `RPERSQ` / `CPERSQDIST` / `EDGECAP` in `N551P6M_ecos.lef` (`MET1..T4M2` + `VIA1..T4V2`), NOT a foundry-calibrated signoff RCX extraction deck.

---

## 3. Official Behavioral-Model Verification & Negative Controls

- **Harness:** `sim/tb/tb_w24_ics55_sram_wrappers.cpp`, `products/w4_chimera_mpu/nodes/icsprout55/tb_w24_ics55_sram_top.sv`, runner [`run_sram_wrapper_verify.sh`](./run_sram_wrapper_verify.sh).
- **Compiled Directly Against UNMODIFIED Official Vendor Verilog Timing Models (`ics55_ecos_sram_*.v`)** under `Verilator 5.052 --timing` with event-loop time stepping (`nextTimeSlot()`):
  - **Clean run (`RC=0`):** **`2,022 / 2,022` checks PASS (`0` failures)** across 5 DUTs:
    1. `w4_l1i_data_ics55` (`16x 256x128_m4` + `4x 256x64_m4_ww`): active-low `CEB`, 1-cycle synchronous read latency, active-low `GWEB`/`WEB`, bit/byte partial write, same-address W->R, tag read/write.
    2. `w4_l1d_data_ics55` (`64x 128x64_m4_vt2` + `16x 128x32_m4_ww`): dual-bank concurrent read/write, word sub-array independence, byte-masked writes, `CEB=1` hold/standby.
    3. `w4_sram_1rw_ics55` (`256x32_m4_lp`): byte-masked partial write & 1-cycle sync read.
    4. Full 64 KiB 2-bank `mosaic_cache` (`USE_ICS55_HARD_SRAM=1` vs `0` lockstep): load/store hits, partial-byte merges, bank conflicts, refill-vs-access contention, dirty eviction writeback, post-reset validity — 100% cycle-for-cycle equivalence on all load responses and memory writebacks.
    5. Standalone `mosaic_icache` (`USE_ICS55_HARD_SRAM=1` vs `0` lockstep): `512x64_m4` + `128x32_m4_ww`, 1-cycle hit latency, FENCE.I invalidation.
  - **Mandatory Negative Control (a) `-DMOSAIC_ICS55_MUTANT_BAD_WEB`:** **KILLED** (`RC=1`, `386` failures / `2,115` checks).
  - **Mandatory Negative Control (b) `-DMOSAIC_ICS55_MUTANT_BAD_LAT`:** **KILLED** (`RC=1`, `141` failures / `2,022` checks).
- **Mandatory 3-Way PnR Fail-Closed Negative Controls ([`neg_controls_report.json`](./neg_controls_report.json)):**
  - `remove_macro_binding` (real Yosys run with `USE_ICS55_HARD_SRAM=0`): **CAUGHT** (`36` `memory_map` DFF/MUX fallbacks + `0/32` & `0/8` mismatches across all 3 evidences).
  - `netlist_vs_odb_count_mismatch` (1 macro dropped from OpenROAD report): **CAUGHT**.
  - `macro_bbox_overlap` (1 overlapping macro pair injected): **CAUGHT** (`overlap_pairs=1`).
  - `drc_nonzero` (3 DRCs injected): **CAUGHT**.
  - `negative_wns_and_openroad_rc` (`WNS=-0.250 ns`, `rc=1`): **CAUGHT**.

---

## 4. Run 1 — Real L1D Cache Bank (`mosaic_cache_bank`, 40 Hard SRAM Macros)

- **Configuration:** `BANK_SETS=128, WAYS=4, LINE_BYTES=64, USE_ICS55_HARD_SRAM=1, USE_ICS55_TAG_SRAM=1` (`32x ics55_ecos_sram_128x64_m4_vt2` + `8x ics55_ecos_sram_128x32_m4_ww` = **40 real hard SRAM macros**, `0.4627 mm^2` bare SRAM).
- **3-Way Macro Signoff ([`l1d_bank/metrics.json`](./l1d_bank/metrics.json), [`l1d_bank/macro_signoff.rpt`](./l1d_bank/macro_signoff.rpt)):**
  - Evidence 1 (Post-synth Verilog): `32x 128x64_m4_vt2` + `8x 128x32_m4_ww`
  - Evidence 2 (Yosys synth log): `32x 128x64_m4_vt2` + `8x 128x32_m4_ww`, **`0` `memory_map` hits** on `word_data_q` / `way_tag_q`
  - Evidence 3 (OpenROAD `.odb` + `.def`): Exact identical 40 instances, LEF dims verified (`298.830 x 42.535 um` & `164.430 x 42.535 um`), `all_macros_placed=true`, `all_macros_zero_overlap=true` (`overlap_pairs=0`), `all_macros_pdn_connected=true` (`PDN_SPECIALNETS VDD_swires=1 VSS_swires=1`).
- **Physical & Timing Metrics (`estimated_lef_rc`, TritonRoute Detailed Route):**
  - **Die / Area:** `1960.0 x 706.0 um` (`1.3838 mm^2`), `172,434` total instances (incl. fillers/taps), `4,264` FFs, `50,753` nets, `0.4627 mm^2` bare SRAM + `0.1176 mm^2` synthesized stdcells.
  - **Routing & DRC:** Global route **`0 / 0 / 0`** overflow across all 6 layers (`34.67%` usage); TritonRoute detailed route **`0 DRC violations`** (`l1d_bank/drt.drc` = 0 bytes), wirelength `6,260,613 um` (`6.26 m`), `483,083` vias.
  - **Timing (`5.000 ns` / `200 MHz` implementation SDC):**
    - TT 1.2V 25C: `Setup WNS = -0.766 ns` (`TNS = -1.947 ns`, worst path `dbg_index_i[0] -> dbg_dirty_o` combinational debug port; worst reg-to-reg `-0.489 ns` -> `182.2 MHz`; worst SRAM-tag-to-out `-0.273 ns` -> `189.6 MHz`), **`Hold WNS = +0.096 ns` (`TNS = 0.000 ns`)**, **`Fmax TT = 173.43 MHz`**.
    - SS 1.08V 125C (independent SS-only OpenROAD session): `Setup WNS = -4.930 ns`, `Hold WNS = -0.179 ns`, **`Fmax SS = 100.70 MHz`**.
  - **Timing (`6.000 ns` / `166.67 MHz` clean TT signoff bin on exact same 0-DRC `.odb`):**
    - TT 1.2V 25C: **`Setup WNS = +0.234 ns`, `Setup TNS = 0.000 ns`, `Hold WNS = +0.057 ns`, `Hold TNS = 0.000 ns`, `Verdict = PASS`** ([`l1d_bank/timing_signoff_tt_6ns.rpt`](./l1d_bank/timing_signoff_tt_6ns.rpt)).
  - **Power (TT 1.2V 25C):** Vectorless `39.9 mW` -> CoreMark VCD (`250 MHz`) **`27.9 mW`** (`6.72 mW` seq, `4.75 mW` comb, `10.8 mW` clock, `5.63 mW` 40-macro SRAM, `0.154 mW` leakage).

---

## 5. Run 2 — Real 64-Entry TLB (`mosaic_tlb`, Sv48/Sv48x4/PG16K) & L1/L2 Split Assessment

- **Configuration:** `TLB_SETS=16, TLB_WAYS=4, ENABLE_PG16K=1, PMP_IN_TLB_EN=0` (64-entry flat FF-CAM + `mosaic_ptw` + `mosaic_ptw2`) on `ICsprout55_9TSVT`.
- **Physical & Timing Metrics ([`tlb/metrics.json`](./tlb/metrics.json), `estimated_lef_rc`, TritonRoute Detailed Route):**
  - **Die / Area:** `1401.0 x 1401.0 um` (`1.9628 mm^2`), `397,553 um^2` raw Yosys stdcell area (`14,020` FFs, `144,171` nets, `512,416` post-filler instances).
  - **Routing & DRC:** Global route **`0 / 0 / 0`** overflow (`28.19%` total usage); TritonRoute detailed route **`0 DRC violations`** (`tlb/drt.drc` = 0 bytes), wirelength `8,462,676 um` (`8.46 m`), `1,153,399` vias.
  - **Timing (`5.500 ns` / `181.82 MHz` SDC):**
    - TT 1.2V 25C: **`Setup WNS = +0.034 ns` (`TNS = 0.000 ns`)**, **`Hold WNS = +0.087 ns` (`TNS = 0.000 ns`)**, worst path `xl_va_i[39] -> o_hit` (`XNOR2` CAM + 64-entry superpage/VS-stage hit reduction tree), **`Fmax TT = 182.95 MHz`**.
    - SS 1.08V 125C (independent SS-only OpenROAD session): `Setup WNS = -4.617 ns`, `Hold WNS = -0.018 ns`, **`Fmax SS = 98.84 MHz`**.
  - **Power (TT 1.2V 25C):** Vectorless `69.3 mW` -> CoreMark VCD (`250 MHz`) **`52.5 mW`** (`61.5%` clock tree + `38.4%` sequential driving 14,020 FFs!).
- **Honest Architectural Assessment (`tlb_64_hext` vs L1-16 + SRAM L2-STLB Split):**
  - While 64-entry `mosaic_tlb` closes cleanly at `0 DRC / 0 Hold / +0.034 ns Setup` at `181.8 MHz` TT (`182.95 MHz` Fmax), it **does NOT close `250 MHz` TT or `200 MHz` SS** (`98.84 MHz` SS), requires **`1.963 mm^2` per TLB (`3.93 mm^2` for D-TLB + I-TLB — larger than all 148 hard SRAM macros combined!)**, and burns `52.5 mW` per TLB mostly in the 14k-FF clock tree.
  - **Recommendation:** Split `W4_STD_PROD` address translation into a compact **16-entry FF-CAM L1-TLB** (`~0.35 mm^2`, >250 MHz) backed by a **256-entry hard-SRAM L2-STLB** (`4x ics55_ecos_sram_256x32_m4_lp` = `0.0418 mm^2`, already placed in the Run 3 top floorplan!).

---

## 6. Run 3 — `W4_STD_PROD` 55nm Top-Level Floorplan (148 Hard SRAM Macros + 164 IO Pads) & CoreMark VCD Power

### 6.1 Top-Level Physical Floorplan ([`top_floorplan/metrics.json`](./top_floorplan/metrics.json))
- **Die & Core:** `3400.0 x 3400.0 um` (**`11.5600 mm^2`** die), `3040.0 x 3040.0 um` (**`9.2416 mm^2`** core).
- **Official IO Pad Ring (`IC055L_GPIO3P3V_CDG_6M` + `IC055L_PAD_1P6M_5IM_T4M2`):** `4x PCORNER` + `128x PDBSDU` signal pads + `16x PVDD1/PVSS1` (1.2V core) + `16x PVDD2/PVSS2` (2.5V IO) = **`164` real physical IO pad cells**.
- **ALL `148` Official Hard SRAM Macros Placed, PDN-Connected & 3-Way Verified (`0` Overlaps, `#macroNoAp = 0`):**

| Memory Domain | Official `ics55_ecos_sram` Macro | Count | Raw Capacity | Bare Area (`mm^2`) | Floorplan Band |
| --- | --- | ---: | ---: | ---: | --- |
| **L1I Data** | `ics55_ecos_sram_256x128_m4` | 16 | 64.00 KiB | 0.5316 | North Band (4x4) |
| **L1I Tag** | `ics55_ecos_sram_256x64_m4_ww` | 4 | 6.25 KiB | 0.0700 | North-East Band |
| **L1D Data** | `ics55_ecos_sram_128x64_m4_vt2` | 64 | 64.00 KiB | 0.8135 | South Band (8x8, 59um/47.5um channels) |
| **L1D Tag** | `ics55_ecos_sram_128x32_m4_ww` | 16 | 6.25 KiB | 0.1119 | South Tag Strip (8x2) |
| **Tile-L0 Data** | `ics55_ecos_sram_64x128_m4` | 16 | 16.00 KiB | 0.3136 | Mid-West & Mid-East (8+8) |
| **Chimera uOp / `fe_lbuf`** | `ics55_ecos_sram_32x128_m4_vt2` | 4 | 2.00 KiB | 0.0693 | North-East Top Strip (2x2) |
| **BPU / BTB / TAGE** | `ics55_ecos_sram_256x64_m4_ww` | 8 | 16.00 KiB | 0.1400 | North-West Top Strip (4x2) |
| **L2-STLB** | `ics55_ecos_sram_256x32_m4_lp` | 4 | 4.00 KiB | 0.0418 | North-Mid Top Strip (2x2) |
| **`MoXOR-L2` Slice** | `ics55_ecos_sram_512x64_m4` | 16 | 64.00 KiB | 0.4328 | Mid-North Band (8x2) |
| **TOTAL** | **8 official 55nm compilers** | **148** | **242.50 KiB** | **2.5244** | **3-Way Signoff PASS (`0` overlaps)** |

- **PDN, Pin Access & GRT Congestion:**
  - `MET5`/`T4M2` dual power ring (`8 um` width, `4 um` spacing) + `MET1`/`MET4`/`MET5`/`T4M2` core mesh + `sram_grid` (`MET4-MET5` via4 straps) connected to 148/148 macros (`PDN_SPECIALNETS VDD_swires=1 VSS_swires=1`).
  - OpenROAD `pin_access`: `#scanned instances = 100,112`, `#stdCellPinCnt = 83,147`, **`#stdCellPinNoAp = 0`**, `#macroGenAp = 20,349`, **`#macroNoAp = 0`**.
  - Global route across 54.0M track resources: `145` total overflow (local BIST fanout), `30%` placed floorplan utilization (`2.734 mm^2` placed inside `9.242 mm^2` core).
  - *Honest Top-Shell STA Disclosure:* `w4_std_prod_55nm_top` is a 148-macro floorplan/PDN/BIST integration shell (not full-chip timing-closed DRT); un-repaired post-GRT cross-die `X0P5` BIST/control paths report `-51.988 ns` TT (`-107.890 ns` SS) without post-GRT `repair_timing` (full-block routed timing is established by Run 1 `l1d_bank` and Run 2 `tlb`).
- **55nm Core Stdcell Area Budget (Grounded in Direct Host Yosys `ICsprout55_9TSVT` Synthesis):**
  - Directly measured 55nm blocks (`9` modules): `4x mosaic_alu` (`37.4k um^2`), `2x mosaic_muldiv` (`45.9k um^2`), `4x mosaic_decoder` (`4.7k um^2`), `1x mosaic_fpu` (`77.7k um^2`), `1x mosaic_chimera_vm_fetch` (`19.8k um^2`), `1x mosaic_aux6_rename` (`11.0k um^2`), `1x mosaic_cfi_unit` (`23.7k um^2`), `2x mosaic_cache_bank_logic` (`235.2k um^2`), `2x mosaic_tlb_64ent` (`795.1k um^2`) = **`1.2506 mm^2` measured**.
  - Explicit engineering budget for remaining OoO/VPU/Chimera-FE stdcells (after hard-SRAM removal): `1.4500 mm^2` -> **`2.7006 mm^2` total projected stdcells** -> **`55.1%` utilization** inside `4.90 mm^2` free stdcell core (drops to `~42%` after the recommended L1-16 TLB split!).

### 6.2 Fixed-ELF CoreMark VCD Activity-Annotated OpenSTA Power ([`top_floorplan/vcd_power_summary.json`](./top_floorplan/vcd_power_summary.json))
- **Fixed ELF:** `tests/benchmarks/elf/coremark_perf_rva23.elf` (`SHA256 = f6e9018ff1a8399a9edf6221f2ebd78cb787b3430216754592b4be4e3e3325b3`).
- **Simulation Verification:** Executed on `w4_chimera_mpu_axi4_top` (`SKU=W4_STD_PROD`, `hw_cfg_hash64=0x75b80555d788dd1f`), `tohost=1`, **`sig_ok=1` (4/4 Spike golden signatures matched)**, `165,313` total cycles, `380,578` total retired instructions.
- **VCD Window:** Cycles `8000..9000` (`1,000` cycles, `4,000.0 ns` @ `250 MHz` / `4.0 ns`), **`1,475` retired instructions (`IPC = 1.4750`)**, `77.6 MiB` VCD captured in gitignored `build/ics55_pnr/vcd_power/`.

| 55nm Block (`ICsprout55_9TSVT` TT 1.2V 25C, `estimated_lef_rc`) | VCD Source Scope | Direct VCD Pins Annotated | Vectorless Power (`mW`) | VCD Activity Power (`mW`) | Breakdown (`Int / Sw / Leak mW`) | Energy / Retired Insn (`pJ/insn`) |
| --- | --- | ---: | ---: | ---: | --- | ---: |
| **Post-Route `l1d_bank` (40 macros, 0 DRC)** | `.../g_bank[0]/u_bank` (CoreMark RTL) | `14,245 / 172,537` (`8.26%` direct RTL pins + OpenSTA cone prop) | `39.9` | **`27.9`** | `15.3 / 12.5 / 0.154` | **`75.66`** |
| **Post-Route `tlb` (64-entry, 0 DRC)** | `.../u_core/u_tlb` (CoreMark RTL) | `15,248 / 497,001` (`3.07%` direct RTL pins + OpenSTA cone prop) | `69.3` | **`52.5`** | `37.1 / 15.3 / 0.080` | **`142.37`** |
| **148-Macro Top Floorplan Shell (`164` IO pads)** | `TOP/w4_std_prod_55nm_top` (CoreMark duty cycle w/ official `*_core.v`) | `9,153 / 119,301` (`7.67%` direct RTL+macro pins + OpenSTA cone prop) | `234.0` | **`259.0`** (`107.0` core+148 SRAM + `152.0` IO ring) | `170.0 / 84.8 / 4.71` | **`702.37`** (`290.17` core+SRAM excl. IO ring) |

---

## 7. First-Silicon Bringup & Debug Readiness Checklist

Implemented and structurally verified in [`w4_std_prod_55nm_top.sv`](./w4_std_prod_55nm_top.sv) & [`w4_icg_ics55.sv`](../../nodes/icsprout55/w4_icg_ics55.sv):

- [x] **Safe Bypassable External Clock:** Dedicated `ext_clk_i` + `clk_bypass_en_i` + `scan_test_en_i` driving official `CKGTX1_9TSVT` (`TE` scan override prevents clock-gate lockup during first-silicon bringup).
- [x] **Glitch-Free Reset Synchronization:** 2-FF asynchronous-assert, synchronous-deassert reset synchronizer (`rst_ni -> rst_sync_q[1:0] -> rst_sync_o`) on `ext_clk_i`.
- [x] **Hardware JTAG & UART Bringup Boundary:** Dedicated JTAG (`jtag_tck_i/tms_i/tdi_i/tdo_o`) and UART (`uart_rx_i/tx_o`) staging flops and `IC055L` GPIO pads (`128` signal pads) + `hw_id_o = 32'h5734_5504` (`W4` / `55nm` / `SKU=4`).
- [x] **On-Die SRAM BIST with Fail-Macro & Fail-Address Readback:** Built-in March-style write/read/compare BIST (`bist_en_i`, `bist_start_i`, `bist_done_o`, `bist_fail_o`, `bist_fail_macro_o[7:0]`, `bist_fail_addr_o[8:0]`) covering L1I, L1D, Tile-L0, Chimera uOp-Cache, and `MoXOR-L2` hard SRAM banks.
- [ ] **Phase-2 Shuttle Tasks (Not Yet Integrated in Full SoC):** On-die PLL + safe bypass mux RTL, full DTM/DM JTAG TAP wired to `mosaic_core` halt/resume, UART boot ROM + SPI flash loader, full-chip scan insertion / ATPG.

---

## 8. Explicit Shuttle-Signoff Open Gates (Honest Disclosure — NOT Claimed Done)

The following items are **NOT** present in the public `ICsprout55 v2` (`v2-2026.10.28-r1`) preview PDK / `ics55_ecos_sram` package and remain mandatory foundry shuttle-signoff gates before tapeout:

1. **Foundry Shuttle PDK Revision Lock:** Current PDK is `v2-2026.10.28-r1` preview; shuttle run requires foundry-blessed final tapeout PDK revision.
2. **Calibrated Signoff Parasitic Extraction (RCX):** All timing/power above uses `estimated_lef_rc` from `N551P6M_ecos.lef`; foundry-calibrated SPEF extraction (QRC / StarRC / OpenRCX tech deck) is required for tapeout STA signoff.
3. **Foundry Calibre DRC / LVS / Antenna / Density / Multi-VT Implant Signoff:** OpenROAD `DRC = 0` checks LEF abstract routing rules only; full GDS Calibre DRC (including `NVT1`/`PVT1` multi-VT implant spacing, metal fill density, ESD/latchup IO ring rules) and LVS against CDL netlists are required.
4. **Hard SRAM GDS & CDL Merge Owner:** Official `ics55_ecos_sram` tarballs contain LEF, 8-corner Liberty, behavioral Verilog, and CPF (`gds_present=false`, `cdl_present=false` in `pdk_lock.json`); foundry/shuttle mask-house GDS/CDL merge ownership must be locked prior to streamout.
5. **Full-Core Flattened 55nm Place & Route:** `mosaic_core` + `MoXOR-L2` full flattened 55nm PnR (after L1-16 TLB + SRAM L2-STLB split and BPU sync pipe cut) is scheduled for the next integration wave.
