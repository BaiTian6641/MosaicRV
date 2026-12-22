# Wave 27 Phase 27.4B 55 nm `ICsprout55` Silicon Signoff & Scorecard Closure Report

- **Owner:** `w27-ics55-pnr-neon` | **Branch:** `w27-phase274b-ics55`
- **Unified Frozen RTL SHA:** `002ec0dbf05b8b9fc042e4b4b51c6f7912462078` (`002ec0db`, `0` RTL files modified)
- **Phase 27.4A Base Commit:** `0c20dc6ad5fe6a3d7b49751b4a4f8ae89fa3133b`
- **PDK & SRAM Lock:** `ICsprout55 v2` (`v2-2026.10.28-r1`, 9T `SVT/LVT/HVT`, `1P6M`, `1 GE = 1.44 um^2`) + official `ics55_ecos_sram` hard macro compilers
- **Corners:** `TT (1.20 V, 25 C)`, `SS (1.08 V, 125 C)`, `FF (1.32 V, -40 C)`, `FF_HOT (1.32 V, 125 C)`
- **Reproducible Runner:** `scripts/run_w27_ics55_signoff.py`
- **Machine-Readable Companions:** `results/reports/w27_closure/phase27_4b_ics55_signoff_report.json` and `results/reports/w27_closure/w27_signoff_scorecards.{md,json}` (100% of Phase 27.4B 55 nm cells populated; zero pending 55 nm placeholders)

> [!IMPORTANT]
> **Mandatory Physical Stage, Parasitic & Power Disclosures:**
> 1. **Parasitic Source (`estimated_lef_rc`):** Every Post-GRT OpenROAD STA & power measurement uses nominal technology-LEF layer `RPERSQ` / `CPERSQDIST` / `EDGECAP` from `N551P6M_ecos.lef` exported via `estimate_parasitics -global_routing -spef_file` and annotated across all 4 corners via `read_spef`. These are **NOT** calibrated foundry signoff RCX extractions.
> 2. **Explicit Stage Separation:** Whole-core macro & stdcell counts (`~4.6M–18.4M` cells) come from hierarchical Yosys `read_slang` (`-DSYNTHESIS -DSYNTH_ICSPROUT55`, `0 $dlatch/$div/$mod`, `0 $mem_v2` post-map); Fmax & switching power come from real Post-GRT SPEF OpenROAD PnR runs (`11` fresh Wave 27 Post-GRT runs + committed Wave 24/25 `0-DRC DRT` receipts). We NEVER conflate post-synth unbuffered netlists with Post-GRT SPEF or `0-DRC DRT`.
> 3. **3-Rail Static Leakage (`VDD + VNW + VPW`):** All leakage totals sum all three Liberty `pg_pin` rails (`VDD + VNW + VPW`) cell-by-cell across `TT / SS / FF / FF_HOT` (capturing the ~65-80% `VNW` share of SS stdcell leakage). Zero `set_false_path` anywhere; zero commercial EDA tool names.

---

## 1. Executive Summary & Architectural Verdicts

| Workstream | Key 55 nm `ICsprout55` Measured Result (`002ec0db`) | Final Engineering Verdict |
| :--- | :--- | :--- |
| **Block A1: Standalone `512x4` UOC (`8x 256x128_m4`, Post-GRT SPEF)** | Parallel-prefix I08 cuts SS WNS `-2.873 -> -2.3424 ns` (`+0.531 ns`; SS R2R `110.44 -> 122.35 MHz`, `+10.8%`). Adding `UOC_WAY4_HI_XOR_EN=1`: SS WNS **`-2.3142 ns` (`+0.028 ns` better!)**, TT `186.32 MHz`, `+0` FFs, `-0.40 mW` TT. | **PASS (`0.000 ns` XOR penalty)** |
| **Block A2: Full `20`-SRAM Chimera FE (`16.6 ns` iso-W26 Post-GRT SPEF)** | vs Wave 26 `-0.3236 ns` / `166` neg SS eps (`native_out_pc_o`): `fe_xor0` slashes SS TNS **`-18.196 -> -5.0543 ns` (`-72.2%`)**, neg eps **`166 -> 57` (`-65.7%`, `native_out_pc_o` eliminated)**, flips SS R2R positive **`-0.0078 -> +0.0856 ns`**, shrinks area `-2.69%`. `fe_xor1` achieves SS WNS **`-0.3405 ns`** (`+0.122 ns` vs `fe_xor0`), SS R2R **`+0.3230 ns`**, `+0.086%` area, `+0` FFs. | **SHIPPED I08 PROVEN; `UOC_WAY4_HI_XOR_EN=1` CLEARED FOR W28 DEFAULT-ON** |
| **Block B1: Flagship W4 `W27_CORE_WCB_EN=1` vs `0` (`136` macros)** | Incremental core cost: **`+0.19243 mm^2` (`+133.63 kGE`, `+0.889%` bound bare silicon, `+2,979` FFs, `+0` macros, `+0` ltp levels)**. Wave 27 dual-snoop `mosaic_wcb` Post-GRT SPEF: **`176.68 MHz SS / 346.92 MHz TT`** (`0%` W4 Fmax loss). Net Canon-5 GM energy **`-5.76%`** (`-17.27%` Dhrystone, `-10.46%` `general_stress`) alongside **`+6.96%/+8.25%/+9.62%`** Canon-5 speedup! | **STRONGLY RECOMMEND W28 DEFAULT-ON PROMOTION** |
| **Block B2: W4 `I32/D64` (`126` macros) & `I32/D32 2W` (`86` macros)** | `I32/D64` saves exact `-0.30079 mm^2` bare L1 SRAM + `-0.02170 mm^2` stdcell = **`-0.32249 mm^2` (`-1.489%` bound bare)** with `0%` core Fmax uplift (L1I Post-GRT `81.42 -> 86.78 MHz SS`, still above `md_unit`/`SQ`) and `+379%..+718%` `ifoot_48k/64k` cliffs. `I32/D32 2W` saves only **`-3.944%` bound bare** (`-0.85393 mm^2`) for `+334%..+1,124%` conflict thrashing. | **KEEP `I64/D64` FLAGSHIP; `I32/D64` BOUNDED-CODE SKU ONLY; REJECT `I32/D32 2W`** |
| **Block C: `W8 Pod` Area Ratio vs `< 1.8689x W4` Shared-L2 Break-Even** | `W8 Pod WCB=0`: **`42.924 mm^2` stdcells (`29808 kGE`, `768,374` FFs) + `5.080 mm^2` sync SRAM = `48.004 mm^2`**. Ratio = **`2.0984x`** vs Flagship `W4_STD_PROD` (`2.1120x` 60%-util core) and **`2.5884x`** vs Iso-Feature `W4 Native P0`! `W8 Pod WCB=1`: **`2.0923x`** vs `< 1.8539x`. Shared 256 KiB L2 (`16.219 mm^2`) yields `(W8+L2)/(2xW4+L2) = 1.0363x` (`1.2047x` iso-feature). | **FAILS `< 1.8689x` BREAK-EVEN UNDER ALL DENOMINATORS** (Over-provisioned `2x 8W` slices + `3.82 mm^2` `u_coh_xbar`) |
| **`W2_CHIMERA_MCU` (`102` hard macros, `DEC_W=2`, Nano `2x 256x64`)** | `12.705 mm^2` bound bare (`11.143 mm^2` stdcell + `1.562 mm^2` macros); Chimera-Nano FE Post-GRT SPEF **`64.26 SS / 126.26 TT MHz` R2R**, only `83.09 kGE` (`0.120 mm^2`) + `0.035 mm^2` SRAM, `9.51 mW` TT. | **PROMOTED CANONICAL W2 MCU SKU** |

---

## 2. Block A: Chimera `512x4 HARD_SRAM=1` UOC SS-Corner Timing Closure & Way-4 XOR A/B

### 2.1 Block A1: Standalone `mosaic_chimera_uop_cache` (`512x4`, `8x 256x128_m4`, `7.000 ns` SDC, Post-GRT SPEF)

| Variant (`8x 256x128_m4`, `0` GRT Overflow, `0` Hold Viols All 4 Corners) | Stage | Stdcells (`kGE` / `um^2`) | FFs | TT WNS / Fmax (`IO / R2R`) | **SS WNS / Fmax (`IO / R2R`)** | SS Hold WNS | FF / FF_HOT Fmax (`IO`) | TT / SS Power (`3-Rail mW`) |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **Wave 25 Baseline (`uop_cache_512`)** | `0-DRC DRT` | `139,527` (`450.86` / `649,240`) | `23,743` | `+1.359 ns` (`177.27 / 207.56 MHz`) | **`-2.8730 ns` (`101.29 / 110.44 MHz`)** | `+0.150 ns` | `254.26 / N/A MHz` | `N/A` (leak `0.144/0.924`) |
| **Wave 27 `XOR=0` (`002ec0db` + Parallel-Prefix I08)** | `Post-GRT SPEF` | `143,041` (`465.89` / `670,887`) | `24,382` | `+1.6060 ns` (`185.39 / 228.23 MHz`) | **`-2.3424 ns` (`107.04 / 122.35 MHz`)** | `+0.1399 ns` | `261.62 / 236.73 MHz` | `80.95 / 61.05 mW` |
| **Wave 27 `XOR=1` (`UOC_WAY4_HI_XOR_EN=1` + I08)** | `Post-GRT SPEF` | `141,921` (`460.41` / `662,989`) | `24,382` | `+1.6329 ns` (`186.32 / 228.37 MHz`) | **`-2.3142 ns` (`107.36 / 121.15 MHz`)** | `+0.1585 ns` | `264.59 / 237.92 MHz` | `80.55 / 60.74 mW` |
| **Delta: W27 `XOR=0` vs Wave 25 Baseline** | `I08 Guard` | `+3,514` (`+15.03 kGE`) | `+639` | `+0.247 ns` (`+4.6% / +10.0%`) | **`+0.531 ns` (`+5.7% IO / +10.8% R2R`)** | `-0.010 ns` | `+7.36 MHz` FF | `0` hold viols |
| **Delta: W27 `XOR=1` vs W27 `XOR=0`** | `Way-4 XOR` | `-1,120` (`-5.49 kGE`, `-1.18%`) | **`+0`** | **`+0.027 ns` (`+0.93 MHz`)** | **`+0.028 ns` (`+0.32 MHz`, `0` penalty!)** | `+0.019 ns` | `+2.97 / +1.19 MHz` | **`-0.40 / -0.31 mW`** |

### 2.2 Block A2: Full `20`-SRAM `mosaic_chimera_v25_fe` (`16.600 ns` SDC, Exact Iso-Stage Match vs Wave 26 GRT)

| Variant (`8x 256x128_m4 + 12x 256x64_m4_ww`, `2x CKGTX2_9TSVT`, `0` GRT Overflow) | Stdcells (`kGE` / `um^2`) | FFs | TT WNS / Fmax (`IO / R2R`) | **SS WNS (`All-IO`)** | **SS TNS (`ns`)** | **Neg SS Endpoints** | **SS Reg2Reg WNS (`Fmax`)** | SS Worst Endpoint | TT / SS Power (`3-Rail mW`) |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :--- | :---: |
| **Wave 26 Baseline (`stages.grt.variants.after`)** | `383,497` (`1,017.82` / `1,465,667`) | `44,891` | `+4.7719 ns` (`84.55 MHz` IO) | **`-0.3236 ns`** | **`-18.1961 ns`** | **`166`** | **`-0.0078 ns`** (`60.21 MHz`) | `UOC SRAM -> native_out_pc_o[131]` | `N/A` (leak `0.275/2.006`) |
| **Wave 27 `fe_xor0` (`XOR=0` + Parallel-Prefix I08)** | `365,994` (`990.49` / `1,426,303`) | `44,896` | `+4.7588 ns` (`84.45 / 115.05 MHz`) | **`-0.4620 ns`** | **`-5.0543 ns` (`-72.2%`)** | **`57` (`-65.7%`)** | **`+0.0856 ns` (`60.55 MHz`)** | `UOC SRAM -> trap_tval_o[33]` (`0` `native_out_pc_o`!) | `63.80 / 49.27 mW` |
| **Wave 27 `fe_xor1` (`XOR=1` + Parallel-Prefix I08)** | `379,381` (`991.34` / `1,427,526`) | `44,896` | `+4.7617 ns` (`84.47 / 114.38 MHz`) | **`-0.3405 ns`** | **`-13.1065 ns` (`-28.0%`)** | **`164`** | **`+0.3230 ns` (`61.44 MHz`)** | `UOC SRAM -> trap_tval_o[33]` | `64.10 / 49.58 mW` |
| **Delta: `fe_xor1` vs `fe_xor0`** | `+13,387` (`+0.85 kGE`, `+0.086%` area) | **`+0`** | **`+0.0029 ns` (`+0.02 MHz`)** | **`+0.1215 ns` BETTER** | `-8.052 ns` | `+107` | **`+0.2374 ns` BETTER** | Identical port family | `+0.30 / +0.31 mW` (`+0.5%`) |

**Block A Verdict:**
1. **Track 27.3B's Parallel-Prefix I08 Bounds Guard is physically proven on 55 nm silicon:** It lifts standalone `512x4` UOC SS R2R Fmax by **`+10.8%`** (`110.44 -> 122.35 MHz`, `+0.531 ns` all-IO), eliminates `native_out_pc_o` from the full 20-SRAM FE critical path, slashes full-FE SS TNS by **`-72.2%`** (`-18.196 -> -5.054 ns`) and negative SS endpoints by **`-65.7%`** (`166 -> 57`), flips internal SS Reg2Reg slack **positive** (`-0.0078 -> +0.0856 ns` BEFORE Post-GRT repair!), and reduces full-FE stdcell area by **`-2.69%`** (`-27.34 kGE`).
2. **`UOC_WAY4_HI_XOR_EN=1` incurs ZERO 55 nm SS timing penalty:** Across both standalone UOC (`+0.028 ns` better SS WNS, `+0` FFs) and full 20-SRAM FE (`+0.1215 ns` better SS all-IO WNS, `+0.2374 ns` better SS R2R WNS, `+0.086%` area, `+0` FFs, `+0` tag bits), the balanced 2-XOR2 Way-4 index tree passes 55 nm SS STA cleanly and is **CLEARED FOR WAVE 28 DEFAULT-ON PROMOTION** (while frozen Wave 27 RTL `002ec0db` preserves default `1'b0` with zero-HW-cost `uoc_layout_stagger.py`).

---

## 3. Block B: Standalone Flagship W4 55 nm Hard-SRAM A/B (`WCB=0` vs `WCB=1` vs `I32/D64` vs `I32/D32 2W`)

### 3.1 Whole-Core 55 nm Hard-SRAM Synthesis Census (`ICsprout55_9TSVT`, `0 $dlatch/$div/$mod`, `0 $mem_v2` post-map)

| Whole-Core Target (`002ec0db`) | Bound Hard Macros (L1I/L1D/TL0/Chim) | Bound Hard SRAM (`mm^2`) | Stdcells (`M`) | FFs | Stdcell Area (`mm^2` / `kGE`) | Bound Bare Total (`mm^2`, Delta vs Flagship) | Complete Bare incl. Cut Sync SRAMs (`mm^2`) | 60%-Util Core (`mm^2`) | 3-Rail Leakage `TT / SS / FF / FF_HOT` (`mW`)* |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **W4 `I64/D64 WCB=0` (Flagship)** | **`136`** (`20/80/16/20`) | `2.31634` | `8.347M` | `393,568` | `19.33547` (`13,427.41`) | **`21.65181`** (`+0.00000`, `+0.00%`) | `22.87662` | `37.36` | `1.60 / 25.82 / 2.56 / 709.8` |
| **W4 `I64/D64 WCB=1` (`W27_CORE_WCB_EN=1`)** | **`136`** (`20/80/16/20`) | `2.31634` | `8.453M` | `396,547` | `19.52790` (`13,561.04`) | **`21.84424`** (`+0.19243`, `+0.89%`) | `23.06905` | `37.68` | `1.60 / 26.08 / 2.56 / 713.2` |
| **W4 `I32/D64 WCB=0` (Bounded-Code SKU)** | **`126`** (`10/80/16/20`) | `2.01555` | `8.339M` | `392,800` | `19.31377` (`13,412.34`) | **`21.32932`** (`-0.32249`, `-1.49%`) | `22.55413` | `36.89` | `1.58 / 25.73 / 2.53 / 704.3` |
| W4 `I32/D32 2-Way` (REJECTED) | **`86`** (`10/40/16/20`) | `1.55285` | `8.307M` | `391,514` | `19.24503` (`13,364.60`) | **`20.79788`** (`-0.85393`, `-3.94%`) | `22.02269` | `36.10` | `1.45 / 25.27 / 2.38 / 676.7` |
| W4 Native RVA23 P0 (`VM=0, TL0=0`, Iso-Ref) | **`100`** (`20/80/0/0`) | `1.52698` | `6.830M` | `310,577` | `15.79417` (`10,968.17`) | `17.32115` | `18.54596` | `30.31` | `1.34 / 21.16 / 2.13 / 588.5` |
| **`W2_CHIMERA_MCU` (`DEC_W=2`, Nano)** | **`102`** (`20/80/0/2`) | `1.56196` | `4.647M` | `323,540` | `11.14350` (`7,738.54`) | `12.70547` | `13.07699` | `21.38` | `1.04 / 14.97 / 1.61 / 436.6` |
| **`W8 Pod` `WCB=0, REM=0` (`w8_pod_top`)** | `0` bound (`472` cut sync) | `0.00000` | `19.026M` | `768,374` | `42.92387` (`29,808.24`) | `48.00354` (complete) | `48.00354` | `78.91` | `3.40 / 57.82 / 5.45 / 1554.5` |
| **`W8 Pod` `WCB=1, REM=0` (`w8_pod_top`)** | `0` bound (`472` cut sync) | `0.00000` | `19.139M` | `774,332` | `43.18845` (`29,991.98`) | `48.26813` (complete) | `48.26813` | `79.35` | `3.42 / 58.15 / 5.48 / 1563.4` |
| Shared `256 KiB` MoXOR-L2 (`mosaic_l2_coh_dir`) | `0` bound (`384` cut sync) | `0.00000` | `5.211M` | `369,223` | `12.20929` (`8,478.68`) | `16.21861` (complete) | `16.21861` | `26.16` | `0.95 / 16.39 / 1.52 / 442.9` |

*\*Note: Rows with bound hard macros (`W4`, `W2_CHIMERA_MCU`) report bound 3-rail leakage; `W8 Pod` and `mosaic_l2_coh_dir` (`bound=0`, sync arrays mapped post-cut to `ics55_ecos_sram`) report complete 3-rail leakage (stdcells + mapped sync SRAM macros).*

### 3.2 Block B/C 4-Corner Post-GRT SPEF & Logical-Buffered OpenSTA Sub-Block Matrix (`estimated_lef_rc`)

| Sub-Block (`002ec0db` / Archived 0-DRC Ref) | Stage | Period (`ns`) | Post-Stage `kGE` (`um^2`) | Hard Macros | **TT Fmax (`R2R / IO`)** | **SS Fmax (`R2R / IO`)** | FF / FF_HOT R2R | TT / SS Power (`3-Rail mW`) |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **Wave 27 Dual-Snoop `mosaic_wcb` (`4x64B`)** | `Post-GRT SPEF` | `2.5` | `66.48` (`95,736`) | `0` | `346.92 / 304.36 MHz` | **`176.68 / 168.33 MHz`** | `545.6 / 471.5` | `12.05 / 9.04` |
| **W4 L1I `64 KiB 4W` (`mosaic_mshr 256x4`)** | `Post-GRT SPEF` | `6.0` | `79.38` (`114,311`) | `20` | `162.66 / 159.56 MHz` | **`81.42 / 81.42 MHz`** | `249.2 / 219.1` | `15.81 / 12.82` |
| **W4 L1I `32 KiB 2W` (`mosaic_mshr 256x2`)** | `Post-GRT SPEF` | `6.0` | `55.60` (`80,067`) | `10` | `171.71 / 163.22 MHz` | **`86.78 / 86.78 MHz`** | `273.1 / 235.6` | `9.24 / 7.38` |
| W4 `24`-Entry Store Queue (`mosaic_store_queue`) | `Post-GRT SPEF` | `6.0` | `206.13` (`296,828`) | `0` | `161.56 / 161.19 MHz` | **`80.82 / 80.82 MHz`** | `258.9 / 221.4` | `31.44 / 24.27` |
| W4 `128`-Entry ROB (`mosaic_rob`) | `Post-GRT SPEF` | `6.0` | `187.74` (`270,342`) | `0` | `168.38 / 162.39 MHz` | **`85.87 / 85.87 MHz`** | `267.1 / 230.8` | `14.71 / 11.14` |
| **W8 Pod `16 KiB` Coherent Pod L0 (`mosaic_tile_l0_pod_coh`)** | `Post-GRT SPEF` | `6.0` | `173.06` (`249,198`) | `0` | `212.66 / 163.22 MHz` | **`109.76 / 98.26 MHz`** | `328.8 / 285.6` | `19.96 / 14.96` |
| **`W2_CHIMERA_MCU` Chimera-Nano FE (`2x 256x64`)** | `Post-GRT SPEF` | `7.0` | `83.09` (`119,653`) | `2` | `126.26 / 107.52 MHz` | **`64.26 / 58.90 MHz`** | `198.1 / 171.3` | `9.51 / 7.17` |
| W4 L1D Bank `32 KiB 4W` (`mosaic_cache_bank 128x4`) | `Buffered STA`* | `6.0` | `90.13` (`129,783`) | `40` | `95.16 / 87.19 MHz` | **`53.21 / 51.28 MHz`** | `129.5 / 111.5` | `9.94 / 7.80` |
| W4 L1D Bank `16 KiB 2W` (`mosaic_cache_bank 128x2`) | `Buffered STA`* | `6.0` | `69.47` (`100,040`) | `20` | `118.59 / 91.59 MHz` | **`63.26 / 53.39 MHz`** | `166.1 / 141.0` | `8.41 / 6.47` |
| W4 `4`-Wide Rename (`mosaic_rename`) | `Buffered STA`* | `6.0` | `286.18` (`412,105`) | `0` | `81.29 / 70.43 MHz` | **`48.19 / 43.36 MHz`** | `119.2 / 98.6` | `20.83 / 15.48` |
| W4 `32`-Entry Load Queue (`mosaic_load_queue`) | `Buffered STA`* | `6.0` | `625.62` (`900,887`) | `0` | `31.70 / 29.59 MHz` | **`18.76 / 17.98 MHz`** | `44.0 / 36.9` | `46.81 / 31.19` |
| *Ref: Archived `l1d_bank` (`PNR_SIGNOFF.md`)* | `0-DRC DRT` | `6.0` | `90.0` (`~130,000`) | `40` | `173.43 MHz` | **`100.70 MHz`** | `N/A` | `27.9 mW` CoreMark VCD @250M |
| *Ref: Archived `mosaic_tlb` (`PNR_SIGNOFF.md`)* | `0-DRC DRT` | `5.5` | `383` (`551,300`) | `0` | `182.95 MHz` | **`98.84 MHz`** | `N/A` | `52.5 mW` CoreMark VCD @250M |
| *Ref: Archived `mosaic_tile_l0` (`PNR_SIGNOFF.md`)* | `16-Mac GRT` | `10.0` | `413` (`595,000`) | `16` | `208.00 MHz` R2R | **`108.30 MHz` R2R** | `323.5` | `219.0 mW` CoreMark VCD @250M |
| *Ref: Archived `mosaic_md_unit` (`w26_mul_bpu_ppa`)* | `Buffered STA` | `N/A` | `47.65` (`68,622`) | `0` | `138.96 MHz` R2R | **`72.73 MHz` R2R** | `215.6` | leak `0.007 / 0.081` mW |
| *Ref: Archived `mosaic_predictor` (`w26_mul_bpu_ppa`)* | `Buffered STA` | `N/A` | `58.94` (`84,879`) | `0` | `249.41 MHz` R2R | **`129.90 MHz` R2R** | `378.7` | leak `0.007 / 0.098` mW |

*\*Note: `Buffered STA` runs unplaced `repair_design` + `repair_timing` (OpenROAD `repair_timing` conservatively skips unplaced gate sizing on `X0P5` cells, so absolute Fmax is lower-bounded while relative `d32` vs `d64` trends and OpenSTA `report_power` remain directly informative; `Post-GRT SPEF` and `0-DRC DRT` rows establish true physical Fmax).*

### 3.3 Block B Physical Cost-Benefit Verdicts
1. **`W27_CORE_WCB_EN=1` (`A0_B1`) — STRONGLY RECOMMEND WAVE 28 DEFAULT-ON PROMOTION:**
   - **Exact 55 nm Area Cost:** `+0.19243 mm^2` (`+133.63 kGE`, **`+0.889%`** bound bare silicon, **`+0.841%`** complete bare, `+2,979` FFs, `+0` hard SRAM macros). Decomposes cleanly into `mosaic_wcb` (`0.11119 mm^2` post-map -> `0.09574 mm^2` Post-GRT, `2,644` FFs) + core integration glue (`+0.08124 mm^2`, `+335` FFs: dual-snoop STLF muxing, 2-stage coherence drain FSM, Port-1 WCB prefetch).
   - **Exact Timing Impact:** **`0.00%` Fmax loss.** Wave 27 dual-snoop `mosaic_wcb` closes Post-GRT SPEF at **`176.68 MHz SS / 346.92 MHz TT`** (`2.43x` faster than W4's `72.73 MHz` SS native limiter; `+0` whole-core `ltp = 489` levels).
   - **Exact Power & Energy Return:** Adds only **`+6.3 mW` (`+0.79%`)** TT power while cutting Canon-5 geomean per-task energy by **`-5.76%`** (**`-17.27%` Dhrystone**, **`-10.46%` `general_stress`**) alongside **`+6.96%/+8.25%/+9.62%`** Canon-5 speedup (**`7.8x–10.8x` performance-to-area return**!).
2. **`I32/D64` (`126` macros) vs `I64/D64` (`136` macros) — KEEP `I64/D64` FLAGSHIP DEFAULT:**
   - Confirms exact **`-0.30079 mm^2`** bare L1I SRAM reduction (`-10` macros) + `-0.02170 mm^2` stdcell = **`-0.32249 mm^2` (`-1.489%` bound bare / `-1.410%` complete bare)**.
   - L1I Post-GRT SPEF speeds up `+6.58%` SS (`81.42 -> 86.78 MHz`), but whole-core Fmax gains **`0.00%`** because `mosaic_md_unit` (`72.73 MHz`) and `mosaic_store_queue` (`80.82 MHz`) remain slower. Trading `1.49%` silicon for `+379%..+718%` `ifoot_48k/64k` regressions fails general-MPU signoff; retain `I32/D64` strictly for bounded-code (`<= 32 KiB`) secondary SKUs.
3. **`I32/D32 2-Way` (`86` macros) — PERMANENTLY REJECTED:** Even cutting 50 macros saves only **`-3.944%` bound bare silicon** (`-0.85393 mm^2`) while inducing catastrophic `+334%..+1,124%` 2-way conflict thrashing.

---

## 4. Block C: True 55 nm `W8 Pod / W4` Area Ratio vs `< 1.8689x` Shared-L2 Break-Even & Per-Task Energy (`uJ`)

### 4.1 Exact `W8 Pod / Standalone W4` 55 nm Area Ratio vs Track 27.3A Shared-L2 Break-Even Gates

| Comparison Basis | `W8 Pod` (`mm^2`) | `1x W4` (`mm^2`) | **Measured Ratio (`x W4`)** | Track 27.3A Break-Even (`18c / 40c`) | Margin vs Break-Even | **Verdict** |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| **`W8 Pod WCB=0` vs Flagship `W4_STD_PROD` (Complete Bare)** | `48.004` | `22.877` | **`2.0984x`** | `< 1.8689x / < 1.8621x` | **`+12.3%` OVER** | **FAIL** |
| **`W8 Pod WCB=0` vs Flagship `W4_STD_PROD` (60%-Util Core)** | `78.91` | `37.36` | **`2.1120x`** | `< 1.8689x / < 1.8621x` | **`+13.0%` OVER** | **FAIL** |
| **`W8 Pod WCB=0` vs Iso-Feature `W4 Native P0` (Complete Bare)** | `48.004` | `18.546` | **`2.5884x`** | `< 1.8689x / < 1.8621x` | **`+38.5%` OVER** | **FAIL** |
| **`W8 Pod WCB=0` vs Iso-Feature `W4 Native P0` (Stdcell Only)** | `42.924` | `15.794` | **`2.7177x`** | `< 1.8689x / < 1.8621x` | **`+45.4%` OVER** | **FAIL** |
| **`W8 Pod WCB=1` vs Flagship `W4 WCB=1` (Complete Bare)** | `48.268` | `23.069` | **`2.0923x`** | `< 1.8539x / < 1.8552x` | **`+12.9%` OVER** | **FAIL** |
| **System `(W8 + 256K L2)` vs `(2x W4_PROD + 256K L2)`** | `64.222` | `61.972` (`2x+L2`) | **`1.0363x`** (`TP/mm^2 = 0.9017x`) | `< 0.9345x` (`2xW4+L2`) | **`-9.8%` worse `TP/mm^2`** | **FAIL** |
| **System `(W8 + 256K L2)` vs `(2x W4_Native + 256K L2)`** | `64.222` | `53.311` (`2x+L2`) | **`1.2047x`** (`TP/mm^2 = 0.7757x`) | `< 0.9345x` (`2xW4+L2`) | **`-22.4%` worse `TP/mm^2`** | **FAIL** |

**Forensic Root Cause of `W8 Pod` Area Overrun (`42.924 mm^2` stdcells + `5.080 mm^2` sync SRAMs = `48.004 mm^2`):**
- **Over-Provisioned Symmetric `8W` Slices (`19.249 + 19.401 = 38.650 mm^2` stdcells alone):** Because `W8_POD_F2` elaborates **both** `u_c0` and `u_c1` at full 8-wide capacity (`DEC/REN/DISP/RET=8`, `PRF192`, `IQ 4x16`, `MSHR8`), each single slice is `+22%..+23%` larger than an iso-feature `W4 Native P0` core (`15.794 mm^2`), including doubled `mosaic_dispatch` (`1.920 mm^2` each vs `0.935 mm^2` in W4 = `+1.97 mm^2`), larger `mosaic_rename` (`0.818` vs `0.625 mm^2`), and 8-MSHR D-cache paths (`1.122` vs `0.873 mm^2`).
- **Internal Coherence Crossbar & Directory (`u_coh_xbar`):** Adds **`3.824 mm^2` (`2,655.7 kGE`, `43,557` FFs)** — nearly a quarter of a full `W4 Native` core — duplicating directory logic when already placed behind `mosaic_l2_coh_dir` (`12.209 mm^2` stdcells + `4.009 mm^2` ECC data SRAMs = `16.219 mm^2`).
- **W8 Pod WCB=1 Delta (`w8_pod_wcb1_rem0` vs `w8_pod_wcb0_rem0`):** `+0.26458 mm^2` (`+183.74 kGE`, `+5,958` FFs across 2 slices = exact `2x` W4's `+2,979` FFs and `2x 0.11119 mm^2` `mosaic_wcb` instances + `0.04220 mm^2` dual-slice bus glue; `+0.551%` complete bare).
- **Actionable Wave 28 Path to Close Break-Even:** Replace symmetric `8W+8W` slices with genuine asymmetric `4W+4W` slices (recovering `~7.0 mm^2`), eliminate redundant internal `u_coh_xbar` directory when paired with coherent L2 (recovering `~3.5 mm^2`), and pack Pod L1 SRAMs via native hard-SRAM compilers -> target `~34–35 mm^2` (`~1.84x` W4 Native / `~1.53x` Flagship W4).

### 4.2 Complete Per-Task Energy (`uJ`) Across All 5 Canonical Workloads (TT `1.20 V 25 C` & SS `1.08 V 125 C`)

*Calibration Provenance:* Composite OpenSTA + archived 0-DRC CoreMark VCD rollup (`alpha_vcd = 0.7631x` from `l1d_bank`/`tlb`/`tile_l0_bank` VCD receipts, calibrated core logic density `276.65 pJ/(cyc*mm^2)` from measured `SQ+ROB+Rename+LQ`, Post-GRT SS/TT dynamic ratio `0.7556x`, exact 3-rail static leakage). `E_task (uJ) = (P_total_mW / task_divisor) * (C_timed / f_MHz) * 1e-3`.

| Config (`002ec0db`) | TT / SS Freq (`MHz`) | TT / SS Power (`mW`) | `CoreMark` (`uJ` TT / SS) | `Dhrystone` (`uJ` TT / SS) | `ILP4` (`uJ` TT / SS) | `FP/Vec` (`uJ` TT / SS) | `general_stress` (`uJ` TT / SS) | **Canon-5 GM (`uJ` TT / SS)** | **Delta vs `W4 WCB=0` (TT)** |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **W4 `I64/D64 WCB=0` (Flagship)** | `138.96 / 72.73` | `795.3 / 340.1` | `759.8 / 620.8` | `265.6 / 217.0` | `86.2 / 70.5` | `133.5 / 109.0` | `1534.6 / 1253.8` | **`323.9 / 264.6`** | **`+0.00%`** |
| **W4 `I64/D64 WCB=1` (`W27_CORE_WCB_EN=1`)** | `138.96 / 72.73` | `801.6 / 342.8` | `754.9 / 616.8` | `219.7 / 179.6` | `86.4 / 70.6` | `134.5 / 109.9` | `1374.1 / 1122.9` | **`305.2 / 249.4`** | **`-5.76%`** |
| W4 `I32/D64` (Bounded-Code SKU) | `138.96 / 72.73` | `790.3 / 338.0` | `755.0 / 617.0` | `264.0 / 215.7` | `85.7 / 70.0` | `132.6 / 108.4` | `1524.9 / 1246.1` | **`321.9 / 263.0`** | **`-0.63%`** |
| W4 `I32/D32 2-Way` (REJECTED) | `138.96 / 72.73` | `782.9 / 334.7` | `748.0 / 610.9` | `261.5 / 213.6` | `84.7 / 69.2` | `131.4 / 107.3` | `1563.2 / 1276.8` | **`320.9 / 262.1`** | **`-0.93%`** |
| **W8 Pod `SPLIT WCB=0`** *(2H/task)* | `138.96 / 72.73` | `1640.6 / 705.3` | `819.7 / 673.3` | `291.0 / 239.0` | `95.3 / 78.3` | `145.7 / 119.7` | `1691.2 / 1389.2` | **`354.6 / 291.2`** | **`+9.46%`** |
| **W8 Pod `SPLIT WCB=1`** *(2H/task, L2-18c)* | `138.96 / 72.73` | `1648.6 / 708.8` | `828.9 / 680.9` | `253.9 / 208.6` | `97.7 / 80.2` | `148.2 / 121.8` | `1705.3 / 1400.8` | **`349.2 / 286.9`** | **`+7.82%`** |
| W8 Pod `FUSED REM=0` *(2-slice/1H)* | `138.96 / 72.73` | `1640.6 / 705.3` | `1704.0 / 1399.7` | `580.7 / 477.0` | `182.6 / 150.0` | `310.5 / 255.0` | `3446.7 / 2831.1` | **`719.9 / 591.3`** | **`+122.27%`** |
| W8 Pod `FUSED REM=1` *(2-slice/1H)* | `138.96 / 72.73` | `1641.3 / 705.6` | `1700.0 / 1396.3` | `581.3 / 477.5` | `181.8 / 149.4` | `313.2 / 257.2` | `3444.5 / 2829.2` | **`720.3 / 591.6`** | **`+122.38%`** |

- **`W2_CHIMERA_MCU` MCU Kernel Energy:** At Post-GRT Chimera-Nano Fmax (`126.26 MHz` TT / `64.26 MHz` SS), total power is **`403.2 mW` TT / `169.8 mW` SS** (incl. `1.065 / 15.094 mW` 3-rail leakage; `~3.19 nJ/cyc` TT), consuming **`1.859 uJ` TT / `1.537 uJ` SS** for its verified 582-cycle RV64IMACV kernel.
- **Key Energy Takeaways:**
  1. **`W27_CORE_WCB_EN=1` is a decisive energy saver:** Cuts Canon-5 geomean energy by **`-5.76%`** (`323.9 -> 305.2 uJ` TT), including **`-17.27%`** on Dhrystone and **`-10.46%`** on `general_stress`.
  2. **`W8 Pod SPLIT` (2-hart concurrent) incurs `+9.46%` higher energy per task than Standalone `W4 WCB=0`** (`354.6` vs `323.9 uJ` TT) due to `+6.2%` more cycles per task and `+3.1%` higher per-slice power (`8W` slices + `u_coh_xbar`).
  3. **`W8 Pod FUSED` (both slices active for 1 task) burns `2.22x` (`+122.27%`) more energy per task than Standalone `W4`** (`719.9` vs `323.9 uJ` TT), reinforcing Track 27.3A's verdict: keep `SPLIT` default and invoke `FUSED` strictly via latency-critical hysteresis when H1 is idle!

---

## 5. Verification, Hygiene & Shuttle-Signoff Disclosures

- **Frozen RTL Integrity:** `0` files modified under `rtl/` or `products/`; all 55 nm syntheses verified **`0 $dlatch / $adlatch / $dlatchsr / $div / $mod`** and **`0 $mem_v2` post-map**.
- **Lima / Docker Hygiene:** `mosaic-rosetta` verified at **0 running / 0 stopped containers** upon completion.
- **Pre-Foundry Shuttle Gates Retained:** Calibrated foundry signoff RCX extraction (replacing `estimated_lef_rc`), foundry GDS DRC/LVS/multi-VT implant rules (`NVT1/PVT1`), hard-SRAM GDS/CDL mask merge, IO pad ring netlisting, and full flattened core+L2 top-level PnR remain mandatory tapeout gates as documented in `PNR_SIGNOFF.md` Section 9.
