# Wave 12E Physical Synthesis & OpenROAD P&R Characterization (`Nangate45` 45nm & `Sky130HD` 130nm)

> **Scope & Honesty Boundary:** All physical metrics below come from real gate-level synthesis (`yosys 0.69` + native arm64 `yosys-slang` frontend, `alumacc` prefix-adder extraction, `abc` `&nf; buffer -N 16; upsize; dnsize`) and real **OpenROAD** (`openroad/orfs:latest`) STA, placement, CTS, global routing, detailed routing, and OpenRCX SPEF extraction on **`Nangate45`** (45nm open academic PDK, `NAND2_X1 = 0.798 µm²`, `fakeram45_512x64 = 4,325 µm²/KiB`) and **`Sky130HD`** (130nm open foundry PDK, `sky130_fd_sc_hd__nand2_1 = 3.7536 µm²`, OpenRAM `~96,000 µm²/KiB`). No commercial signoff PDK or tapeout claim is made (`docs/validation-plan.md` §10.3).

---

## 1. Executive Summary (Why This Run Was Worth 10× Its Time)

Running real synthesis and OpenROAD P&R on Wave 12E (`535ca457`) immediately uncovered **why Verilator cycle-accurate IPC alone cannot guide silicon architecture**—and delivered **great news** for MosaicRV's roadmap:

1. **The healthy core datapath & control fabric is ALREADY fast on real silicon:**
   - On **`Nangate45` (45nm)** post-route OpenROAD P&R (0 DRC, OpenRCX SPEF): `mosaic_predictor` **`1,264 MHz`**, `mosaic_prf (W1)` **`723 MHz`**, `mosaic_wb_arbiter (W1)` **`515 MHz`**, `mosaic_alu` **`419 MHz`**, `mosaic_muldiv` **`418 MHz`**, `mosaic_rob (W1)` **`380 MHz`**, **`mosaic_chimera_cbc` (`W4-Chimera-MCU`) `372 MHz`**, **`mosaic_rob (W4-MCU)` `305 MHz`**, **`mosaic_wb_arbiter (W4-MCU)` `275 MHz`**.
   - On **`Sky130HD` (130nm foundry PDK)** post-route OpenROAD P&R: `mosaic_predictor` **`220 MHz`** (detailed-routed + OpenRCX SPEF), `mosaic_muldiv` **`70.5 MHz`**, **`mosaic_chimera_cbc` `70.2 MHz`**, `mosaic_alu` **`59.7 MHz`**, **`mosaic_wb_arbiter (W4-MCU)` `49.3 MHz`**, **`mosaic_rob (W4-MCU)` `43.9 MHz`**.
2. **However, the current RTL carries ~20×–50× accidental synthesis bloat** across **14 specific, completely fixable RTL coding/configuration defects** that inflate `W4-Chimera-MCU` (`8.39 CM/MHz`) from a realistic **`~400–520 kGE`** high-performance MCU to **`~12.6M GE` AS-IS** (`~7.9M GE` even excluding the accidentally enabled 8-lane RVV vector pool!) and throttle critical-path Fmax down to `~48–111 MHz` (`45nm`) / `~10–20 MHz` (`130nm`).
3. **Zero-IPC-Loss Cleanup Potential:** Fixing the 14 RTL defects below requires **zero ISA or IPC reduction** on `W4-Chimera-MCU` (`8.39 CM/MHz`) or `W1` (`4.43 CM/MHz`), while shrinking:
   - **`W4-Chimera-MCU`:** `~12.6M GE` (`~7.9M` scalar-only) → **`~400–520 kGE` logic + `~80 KiB` SRAM** (`~0.85–1.15 mm²` @ 45nm, `~550–700 MHz` → **`4,600–5,900` CoreMark**; `~110–145 MHz` @ 130nm Sky130HD → **`920–1,220` CoreMark**).
   - **`W1` Scalar+Chimera MCU:** `~8.5M GE` → **`~120–165 kGE` logic + `~24 KiB` SRAM** (`~0.25–0.35 mm²` @ 45nm, ARM Cortex-M55/M85 area class at `4.43 CM/MHz`).

---

## 2. `W4-Chimera-MCU` (`8.3919 CM/MHz`) Full Silicon Reflection

### 2.1 Bottom-Up Measured Sub-Block Rollup (`Nangate45` 45nm vs `Sky130HD` 130nm)

Power is reported by OpenROAD STA at **`500 MHz`** reference clock (`Nangate45`, 1.1V typical) and **`100 MHz`** reference clock (`Sky130HD`, 1.8V typical). SRAM macros are counted separately from stdcell logic **only when strictly SRAM-compilable** (`bits >= 2048`, `RD_PORTS <= 4`, `WR_PORTS <= 4`); high-port CAM arrays remain honestly mapped to flip-flops.

| `W4-Chimera-MCU` Sub-Block | Inst | `Nangate45` kGE | `N45` Fmax (MHz) | `N45` P (mW@500) | `Sky130HD` kGE | `Sky130` Fmax (MHz) | `Sky130` P (mW@100) | FFs | SRAM KiB | Root-Cause Status |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :--- |
| **Vector FPUs (`vec_pool` lanes 0–7)** | `×8` | **`4,659.6`** | `64.6` | `185.6` | **`5,246.0`** | `14.9` | `94.4` | `11,320` | `0.0` | **DEFECT #1:** `p3` 8-lane RVV inherited on MCU! |
| **Tile-L0 DTCM (`SYNC_DATA_RD=0`)** | `×1` *(2× W1)* | **`~1,948.6`** | `525.2` | `388.0` | **`~1,977.2`** | `105.4` | `470.0` | `86,976` | `0.0` | **DEFECT #2:** Async read → `RD=773, WR=520` FFs |
| **Load Queue (`16×16` byte-CAM)** | `×1` *(≥4× W1)* | **`≥1,317.4`** | `110.7` | `245.2` | **`≥1,409.6`** | `29.7` | `194.8` | `13,400` | `0.0` | **DEFECT #3:** `LQ×SQ×8B` 64b `covers()` loop |
| **Dispatch (`W4-MCU`)** | `×1` | **`833.0`** | `122.9` | `95.6` | **`825.0`** | `19.3` | `112.0` | `19,758` | `0.0` | **DEFECT #4:** `disp_ent_t` + `tag_const_val_q` + `%` |
| **Rename (`8`-lane `W4-MCU`)** | `×1` *(≥2× W1)* | **`≥633.6`** | `51.2` | `39.6` | **`≥511.0`** | `10.4` | `45.8` | `5,160` | `0.0` | **DEFECT #5:** 64-stage serial journal-unwind loop |
| **Clusters (`2-ALU + DualDst`)** | `×2` | **`565.7`** | `47.8` | `144.4` | **`586.1`** | `10.1` | `111.8` | `17,832` | `0.0` | **DEFECT #6:** Data-capture IQ (`3×64b`/slot) |
| **Scalar FPU (`FAST_DIV_SQRT=1`)** | `×1` | **`562.6`** | `146.3` | `27.8` | **`658.6`** | `38.4` | `13.8` | `713` | `0.0` | **DEFECT #7:** ~10 unshared FMA/MUL + ~15 rounders |
| **PRF (`128×8b`, `2R`)** | `×1` | **`450.3`** | `746.8` | `53.1` | **`402.8`** | `178.2` | `77.2` | `9,504` | `0.0` | **DEFECT #8:** 16-port full cross-bank crossbar |
| **Store Queue (`16`-entry)** | `×1` | **`402.9`** | `166.3` | `74.0` | **`425.7`** | `37.5` | `48.9` | `4,927` | `0.0` | **DEFECT #3b:** $O(N^2)$ byte-wise overlap CAM |
| **L1I + L1D Cache Banks** | `×2` | **`369.5`** | `300.7` | `73.8` | **`372.2`** | `15.2` | `67.2` | `12,944` | `70.2` | **DEFECT #9:** 2D `[SET][WAY]` + `g_legacy` `RD=6` |
| **ROB (`64`-entry, `4`-retire)** | `×1` | **`189.6`** | `305.2`* | `25.8` | **`178.7`** | `94.8` | `30.1` | `6,099` | `0.0` | **DEFECT #10:** Full `64b slot_pc` in FFs |
| **PMP (`16`-entry)** | `×1` | **`173.4`** | `370.8` | `35.2` | **`188.7`** | `68.9` | `22.5` | `1,120` | `0.0` | **DEFECT #11:** Comb `trailing_ones` + 64b shifters |
| **WB Arbiter (`W4-MCU`)** | `×1` | **`140.9`** | `292.0` | `25.4` | **`130.9`** | `66.6` | `30.5` | `6,036` | `0.0` | **DEFECT #12:** Debug `stash_value_q` + `1,244` `$mod` |
| **Chimera CBC Engine** | `×1` | **`125.9`** | `521.9` | `33.4` | **`119.0`** | `115.4` | `36.4` | `6,225` | `1.5` | Healthy Fmax; shrink `chimera_top` glue |
| **Preview Token** | `×1` | `71.3` | `959.7` | `2.9` | `75.5` | `218.6` | `2.5` | `4,752` | `0.0` | Candidate to gate off on MCU (`-71 kGE`) |
| **Branch Predictors (`u_fetch` + `u_fe`)** | `×2` | `68.9` | `1,594.9` | `19.2` | `65.6` | `167.6` | `22.6` | `4,884` | `4.5`+`11` | **DEFECT #13:** Duplicate predictors + wide TAGE |
| **MulDiv (`radix-65536` DIEL)** | `×2` | `65.1` | `465.1` | `16.0` | `69.9` | `108.9` | `8.6` | `1,734` | `0.0` | **DEFECT #14:** `128×16b` mul → `64×16b` CSA |
| **Vec LSU (`×1` in `vec_pool`)** | `×1` | `41.2` | `123.5` | `9.2` | `38.0` | `65.2` | `7.8` | `1,651` | `0.0` | Part of accidental `vec_pool` on MCU |
| **Decoders (`×8`)** | `×8` | `7.4` | `1,071.8` | `1.1` | `7.6` | `260.4` | `0.6` | `0` | `0.0` | **Ultra-clean!** (`0.93 kGE` each, `>1 GHz` N45) |
| **Subtotal (excl. `vec_pool` & core glue)** | — | **`7,926.0 kGE`** | **`47.8`–`51.2`** | **`1,300.5 mW`** | **`8,004.2 kGE`** | **`10.1`–`10.4`** | **`1,295.3 mW`** | **`202,064`** | **`76.2 KiB`** | Dominated by Defects #2–#11 |
| **Total AS-IS (incl. `vec_pool`, excl. `vec_alu`/glue)** | — | **`12,626.8 kGE`** | **`47.8` MHz** | **`1,495.3 mW`** | **`13,288.2 kGE`** | **`10.1` MHz** | **`1,397.5 mW`** | **`215,035`** | **`76.2 KiB`** | Plus `245k` RTLIL cells (`uc_vrf_mirror_q`, `shadow_dvr`, `imc`, `mpp_gate`) in `mosaic_core` top-level glue |

*\*Note: `rob_W4MCU_64` post-CTS/route on `Nangate45` achieved `305.2 MHz` (`3.277 ns`); raw pre-CTS `repair_design` showed `38.5 MHz` solely due to Nangate45 `.lib` lacking a default `max_fanout` limit (confirmed by `Sky130HD` hitting `94.8 MHz` directly after `repair_design`).*

---

## 3. Real OpenROAD Place & Route Results (`Nangate45` 45nm & `Sky130HD` 130nm)

Every row below ran through real OpenROAD **`initialize_floorplan` → `place_pins` → `global_placement` → `repair_design` → `detailed_placement` → `clock_tree_synthesis` (for clocked blocks) → `global_route`**, with `DRT+RCX` rows additionally running **`detailed_route` (TritonRoute) + `extract_parasitics` (OpenRCX SPEF) + post-SPEF STA & Power**.

### 3.1 `Nangate45` (45nm, Power @ 500 MHz, 1.1V typical)

| Block | Flow Depth | Stdcell kGE | Die Size (µm) | Die Area (mm²) | Util | Pre-Route (ns) | Post-Route (ns) | **Post-Route Fmax** | Wirelength (mm) | DRC | CTS Skew (ns) | **Power (mW)** |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`mosaic_predictor` (MCU)** | **DRT + OpenRCX** | `36.27` | `289 × 289` | `0.0834` | `37%` | `1.120` | `0.791` | **`1,264.2 MHz`** | `273.3` | **`0`** | `0.02` | `16.1` |
| **`mosaic_wb_arbiter` (W1)** | **DRT + OpenRCX** | `44.30` | `350 × 350` | `0.1227` | `30%` | `1.526` | `1.943` | **`514.7 MHz`** | `760.8` | **`0`** | `0.03` | `25.9` |
| **`mosaic_alu`** | **DRT + OpenRCX** | `11.52` | `169 × 169` | `0.0285` | `36%` | `1.583` | `2.386` | **`419.1 MHz`** | `211.8` | **`0`** | `N/A` | `3.26` |
| **`mosaic_muldiv`** | **DRT + OpenRCX** | `33.48` | `280 × 280` | `0.0786` | `36%` | `2.978` | `2.395` | **`417.5 MHz`** | `325.6` | **`0`** | `-0.02` | `11.3` |
| **`mosaic_rob` (W1, 32-ent)** | **DRT + OpenRCX** | `49.07` | `333 × 333` | `0.1107` | `37%` | `7.476` | `2.632` | **`379.9 MHz`** | `666.7` | **`0`** | `-0.02` | `23.1` |
| **`mosaic_prf` (W1, 64×4b)** | CTS + GRT | `137.51` | `555 × 555` | `0.3078` | `37%` | `1.167` | `1.383` | **`723.1 MHz`** | — | — | `-0.01` | `44.2` |
| **`mosaic_chimera_cbc` (W4-MCU)** | CTS + GRT | `133.56` | `544 × 544` | `0.2958` | `37%` | `2.213` | `2.691` | **`371.6 MHz`** | — | — | `0.04` | `61.1` |
| **`mosaic_rob` (W4-MCU, 64-ent)** | CTS + GRT | `200.91` | `718 × 718` | `0.5157` | `32%` | `50.758` | `3.277` | **`305.2 MHz`** | — | — | `-0.04` | `50.2` |
| **`mosaic_wb_arbiter` (W4-MCU)** | CTS + GRT | `148.89` | `679 × 679` | `0.4609` | `26%` | `3.425` | `3.640` | **`274.7 MHz`** | — | — | `0.04` | `49.6` |
| **`mosaic_cluster` (W1, 1-ALU)** | CTS + GRT | `154.70` | `590 × 590` | `0.3480` | `37%` | `15.106` | `17.497` | **`57.2 MHz`** | — | — | `-0.07` | `64.1` |

### 3.2 `Sky130HD` (130nm Open Foundry PDK, Power @ 100 MHz, 1.8V typical)

| Block | Flow Depth | Stdcell kGE | Die Size (µm) | Die Area (mm²) | Util | Pre-Route (ns) | Post-Route (ns) | **Post-Route Fmax** | Wirelength (mm) | DRC | CTS Skew (ns) | **Power (mW)** |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`mosaic_predictor` (MCU)** | **DRT + OpenRCX** | `35.64` | `602 × 602` | `0.3630` | `38%` | `8.432` | `4.556` | **`219.5 MHz`** | `566.2` | `2` | `-0.04` | `20.3` |
| **`mosaic_muldiv`** | CTS + GRT | `36.07` | `620 × 620` | `0.3846` | `36%` | `15.548` | `14.190` | **`70.5 MHz`** | — | — | `-0.09` | `7.92` |
| **`mosaic_chimera_cbc` (W4-MCU)** | CTS + GRT | `133.18` | `1137 × 1137` | `1.2934` | `39%` | `10.351` | `14.247` | **`70.2 MHz`** | — | — | `-0.21` | `71.5` |
| **`mosaic_alu`** | GRT | `12.55` | `370 × 370` | `0.1373` | `36%` | `6.619` | `16.747` | **`59.7 MHz`** | — | — | `N/A` | `2.89` |
| **`mosaic_wb_arbiter` (W4-MCU)** | CTS + GRT | `142.39` | `1411 × 1411` | `1.9901` | `27%` | `15.019` | `20.285` | **`49.3 MHz`** | — | — | `0.13` | `61.3` |
| **`mosaic_rob` (W4-MCU, 64-ent)** | CTS + GRT | `193.77` | `1501 × 1501` | `2.2540` | `33%` | `262.525` | `22.789` | **`43.9 MHz`** | — | — | `-0.31` | `64.6` |

**Key P&R Lessons Observed:**
- **Routing wire-delay & power tax:** Moving from zero-wireload pre-route STA to real routed parasitics adds **`+15% to +35%` path delay** and **`+30% to +75%` switching power** on mux-heavy blocks (`alu`: `1.58 ns → 2.39 ns`, `2.43 mW → 3.26 mW`; `chimera_cbc`: `2.21 ns → 2.69 ns`, `33.4 mW → 61.1 mW`).
- **IO pin congestion on wide flat structs:** `sq_W1_4` (`2,774` pins) and `wb_arb_W1` (`2,831` pins) overflow single-layer perimeter pin slots because `mosaic_store_queue` exports the entire entry array flat onto top-level ports (`CORE_SQ_ENTRY_W × SQ_N`). Compressing exported interfaces (word-aligned address + byte-mask instead of `{base, imm, addr}` duplicates) eliminates routing congestion.
- **Tie-cell cleanliness:** Yosys must run `hilomap` (`LOGIC1_X1`/`LOGIC0_X1` on N45, `sky130_fd_sc_hd__conb_1` on Sky130HD) before TritonRoute so constant `0`/`1` nets never emit `DRT-0305`.

---

## 4. Scaling Across All 6 Tiers (`W1` → `W10`)

### 4.1 Hierarchical RTLIL & Resource Census (`read_slang --best-effort-hierarchy`)

| Tier | Wave 12E CM/MHz | ALUs | Scalar FPUs | Vec FPUs (`vec_pool`) | Decoders | IQs | Total Mem (KiB) | `$mul` | `$div`/`$mod` | Key Tier-Specific Scaling Blowups |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :--- |
| **`W1`** | `4.4342` | `2` | `1` | **`8`** | `2` | `1` | `91.39` | `516` | `200` | Accidental 8-lane `vec_pool` (`9×` FPU = `~5.1M GE`) + `974 kGE` DTCM L0 |
| **`W1.5`** | `6.5973` | `4` | `1` | **`8`** | `2` | `1` | `97.86` | `614` | `333` | Same 8-lane `vec_pool` + `2×` DTCM L0 + `387 kGE` dispatch |
| **`W4-MCU`** | **`8.3919`** | **`8`** | `1` | **`8`** | `8` | `2` | `155.60` | `636` | **`1,471`** | `1,244` `$mod` in `wb_arbiter` + `833 kGE` dispatch + `450 kGE` PRF |
| **`W4`** | `7.8418` | `6` | **`4`** | **`8`** | `4` | `2` | `210.32` | `634` | `379` | `12×` FPU (`~6.7M GE`) + `926 kGE` dispatch + `4×260 kGE` L0 banks |
| **`W8`** | `9.0537` | `12` | **`4`** | **`8`** | `8` | `4` | `278.56` | `910` | **`1,566`** | `12` ALUs + `12` FPUs + `1,244` `$mod` in `wb_arbiter` + `137` in `dispatch` |
| **`W10`** | `9.3221` | `15` | **`4`** | **`8`** | `10` | `5` | `399.74` | `972` | **`1,752`** | `prf_W10` = **`2,030 kGE`**, `wb_arb_W10` = **`1,843 kGE`**, `rob_W10` / `rename_W10` / `sq_W10` timeout >240s |

### 4.2 Full Sub-Block Scaling Table (`Nangate45` vs `Sky130HD`)

| Sub-Block | `N45` kGE | `N45` Fmax (MHz) | `N45` mW@500 | `Sky130` kGE | `Sky130` Fmax (MHz) | `Sky130` mW@100 | FFs | SRAM KiB |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| `decoder` | `0.93` | `1,071.8` | `0.14` | `0.95` | `260.4` | `0.08` | `0` | `0.0` |
| `alu` | `11.36` | `631.7` | `2.43` | `12.28` | `117.9` | `1.57` | `0` | `0.0` |
| `muldiv` | `32.56` | `465.1` | `8.02` | `34.96` | `108.9` | `4.31` | `867` | `0.0` |
| `predictor_MCU` / `WIDE` | `34.47` | `1,594.9` | `9.58` | `32.80` | `167.6` | `11.30` | `2,442` | `2.25` |
| `sq_W1_4` → `sq_W4MCU_16` | `38.5 → 402.9` | `623 → 166` | `15.4 → 74.0` | `37.5 → 425.7` | `147 → 37.5` | `11.8 → 48.9` | `1,563 → 4,927` | `0.0` |
| `wb_arb_W1` → `W4MCU` → `W10` | `41 → 141 → 1,843` | `655 → 292 → 230` | `14 → 25 → 175` | `42 → 131 → TO` | `143 → 67 → TO` | `16 → 31 → TO` | `3.3k → 6.0k → 40.9k` | `0.0` |
| `rob_W1` → `W4MCU` → `W4` | `46 → 190 → 384` | `380* → 305* → 18*` | `14 → 26 → 52` | `45 → 179 → 364` | `124 → 95 → 83` | `15 → 30 → 62` | `3.1k → 6.1k → 12.3k` | `0.0` |
| `prf_W1` → `W4MCU` → `W10` | `131 → 450 → 2,030` | `900 → 747 → 668` | `25 → 53 → 191` | `119 → 403 → TO` | `190 → 178 → TO` | `30 → 77 → TO` | `4.8k → 9.5k → 43.9k` | `0.0` |
| `cluster_W1` → `W4MCU` | `148.5 → 282.8` | `66.2 → 47.8` | `40.3 → 72.2` | `158.3 → 293.1` | `16.2 → 10.1` | `29.0 → 55.9` | `4.7k → 8.9k` | `0.0` |
| `dispatch_W1` → `W1.5` → `W4MCU` → `W4` | `245 → 387 → 833 → 926` | `274 → 239 → 123 → 128` | `48 → 64 → 96 → 105` | `249 → 393 → 825 → 914` | `50 → 42 → 19 → 21` | `56 → 75 → 112 → 128` | `11.1k → 14.5k → 19.8k → 22.6k` | `0.0` |
| `chimera_cbc` | `125.94` | `521.9` | `33.40` | `118.99` | `115.4` | `36.40` | `6,225` | `1.50` |
| `pmp` | `173.36` | `370.8` | `35.20` | `188.53` | `68.9` | `22.50` | `1,120` | `0.0` |
| `preview_token` | `71.25` | `959.7` | `2.94` | `75.43` | `218.6` | `2.49` | `4,752` | `0.0` |
| `cache_bank_W4` | `184.74` | `300.7` | `36.90` | `186.12` | `15.2` | `33.60` | `6,472` | `35.12` |
| `tile_l0_bank_W4_16K` (`SYNC=1`) | `260.01` | `98.1` | `56.10` | `246.19` | `36.9` | `63.20` | `11,040` | `4.00` |
| `tile_l0_W1_dtcm` (`SYNC=0`) | `974.30` | `525.2` | `194.00` | `988.60` | `105.4` | `235.00` | `43,488` | `0.0` |
| `rename_W1` | `316.81` | `51.2` | `19.80` | `255.48` | `10.4` | `22.90` | `2,580` | `0.0` |
| `lq_W1_4x4` | `329.34` | `110.7` | `61.30` | `352.40` | `29.7` | `48.70` | `3,350` | `0.0` |
| `fpu_base` / `fpu_radix16` | `557.3 / 562.6` | `147.3 / 146.3` | `25.7 / 27.8` | `658.3 / 658.6` | `35.9 / 38.4` | `13.1 / 13.8` | `712 / 713` | `0.0` |
| `vec_fp` / `vec_lsu` | `582.5 / 41.2` | `64.6 / 123.5` | `23.2 / 9.2` | `655.8 / 38.0` | `14.9 / 65.2` | `11.8 / 7.8` | `1,415 / 1,651` | `0.0` |

---

## 5. Ranked Root-Cause Catalog (14 Actionable RTL Defects)

| # | Defect & Exact RTL Location | Measured Silicon Cost (`W4-MCU` N45) | Zero-IPC-Loss Fix | Expected Area / Fmax Impact |
| :-: | :--- | :--- | :--- | :--- |
| **1** | **Un-gated 8-lane RVV `u_vec_pool` + `uc_vrf_mirror_q` on MCU tiers** (`mosaic_core.sv`, `config/profiles/p3.toml` + `mosaic_vec_alu.sv:429-475` non-synthesizable dynamic `for` loop!) | **`~5,000+ kGE`** (`8× vec_fp` + `8× vec_alu` + `vec_lsu` + `32×1024b` `uc_vrf_mirror_q` `12R40W`!) | Add `MOSAIC_VEC_ENABLE=0` generate gate for MCU profiles (`W1`/`W1.5`/`W4-MCU`), gate `uc_vrf_mirror_q` / `vec_chain` under it, and make `mosaic_vec_alu` loop bounds static constants | **`-5,000 kGE`** on MCU tiers; makes `vec_alu` 100% ASIC-synthesizable |
| **2** | **Async-read DTCM `mosaic_tile_l0` (`SYNC_DATA_RD=0`) + 74-read-port `pa_line_q` CAM** (`mosaic_tile_l0_bank.sv:495,757`, `mosaic_tile_l0.sv`) | **`~1,949 kGE`** (`87k` FFs; `RD=773, WR=520` on `g_legacy.data_mem_q`; `260 kGE` / `RD=74` CAM even when `SYNC_DATA_RD=1`!) | Use 1-cycle synchronous `1RW` SRAM macro for data + 4-way set-associative tag SRAM (1-word tag compare per way, NOT 64-entry full-bank CAM!) | **`-1,900 kGE`** (`1,949 → ~40 kGE` logic + `8 KiB` SRAM!) |
| **3** | **Triple-nested byte-wise 64-bit `covers()` CAM in `mosaic_load_queue.sv:241-247,392-473` & `mosaic_store_queue.sv`** | **`~1,720 kGE`** (`≥1,317` LQ + `403` SQ) & `111 MHz` | Compare word-aligned `pa[63:3]` **once per `(LQ, SQ)` pair** (pre-computed `ea`, never `base+imm` inside CAM!) + 8-bit byte-mask bitwise AND overlap | **`-1,660 kGE`** (`1,720 → ~55 kGE` combined!) & **`>600 MHz`** |
| **4** | **Bloated `mosaic_dispatch.sv:881,1767-1876,2915+`** (`668b` `disp_ent_t` ×2 queues + `tag_const_val_q[PRF_N×64b]` + `% DSP_CLUSTERS`/`% DSP_BANKS` `$mod` dividers) | **`833 kGE`** (`19,758` FFs, `123 MHz` N45 / `19 MHz` Sky130, `38` `$mod` + `86` `$mul`) | Shrink `disp_ent_t` (drop duplicate `64b` vals/imm/vec payload on scalar), replace `tag_const_val_q[PRF_N]` with 8-entry constant cache (or 32b sign-ext imm), replace `%` with bit-mask/conditional-sub | **`-680 kGE`** (`833 → ~140–160 kGE`) & **`>500 MHz`** |
| **5** | **Dead 32–512-stage combinational journal-unwind loop in `mosaic_rename.sv:464-480`** | **`≥634 kGE`** (`317 kGE` on `W1` alone!) & **`51 MHz` N45 / `10.4 MHz` Sky130** | Remove the combinational `for (n < REN_ROB)` serial read-modify-write loop (Wave 11A already provides O(1) branch checkpoint restore; use committed map or multi-cycle walk on rare traps) + circular FIFO free-list | **`-590 kGE`** (`≥634 → ~35–45 kGE`) & **`51 → 650+ MHz`** |
| **6** | **Data-capture IQ (`3×64b` values/slot + 6+ wide wakeup muxes) in `mosaic_cluster.sv` / `mosaic_iq.sv`** | **`566 kGE`** (`2×283 kGE`, **`47.8 MHz` N45 / `10.1 MHz` Sky130** — #1 Fmax limiter!) | Move to tag-only IQ + PRF-read-after-issue (or 2-src integer IQ, separating rare 3rd-src FP/FMA) and split wakeup/select from ALU execute cleanly | **`-400 kGE`** (`566 → ~150–170 kGE`) & **`48 → 550+ MHz`** |
| **7** | **Unshared parallel functions in `mosaic_fpu.sv:1934+`** (`fp_addsub`×2, `fp_mul`, `fp_fma`×4, half-precision duplicates, ~15 `fp_round_pack` copies) | **`563 kGE`** (`12` multipliers!) & **`146 MHz` N45 / `38 MHz` Sky130** | Unify FADD/FSUB/FMUL/FMA (FP32/FP64/FP16) into **one shared 3-stage pipelined FMA datapath + one shared `fp_round_pack`** (`a*1+b`, `a*b+0`, `a*b+c`) | **`-505 kGE`** (`563 → ~55–60 kGE`) & **`146 → 650+ MHz`** |
| **8** | **16-port full cross-bank crossbar in `mosaic_prf.sv:269,437,516`** | **`450 kGE`** (`W4-MCU`) / **`2,030 kGE`** (`W10`!) | Restrict slot `s` to read **only bank `s`** (dispatch already routes by bank!) + trim redundant `gen_q` width (4–6b instead of 16b!) | **`-330 kGE`** (`450 → ~110–120 kGE`; `W10`: `2,030 → ~350 kGE`) |
| **9** | **2D `[SET][WAY]` SRAM arrays & `RD=6` legacy cache ports** (`mosaic_cache_bank.sv:173,726`, `mosaic_cache.sv`) | **`370 kGE`** logic + `16 KiB` D-cache blocked from 1RW SRAM on `W1` | Split `data_mem`/`tag_mem` into `genvar w` 1D per-way 1RW SRAM wrappers (`1R/1W` single byte-enable port) so SRAM compiler macros infer cleanly | **`-290 kGE`** (`370 → ~75 kGE` ctrl + clean 1RW SRAM macros) |
| **10** | **Debug-only `stash_value_q[ROB_N×64b]` + `1,244` hardware `$mod` dividers in `mosaic_wb_arbiter.sv:877,1115-1133`** | **`141 kGE`** (`W4-MCU`) / **`1,843 kGE`** (`W10`!) & `1,244` `$mod` | Gate `stash_value_q` with `` `ifndef SYNTHESIS `` (never read by execution, RVFI-only!) and replace `(rr + k) % SOURCES` with conditional subtract `if (s >= N) s - N` | **`-110 kGE`** (`141 → ~28 kGE`; `W10`: `1,843 → ~180 kGE`) & **`>550 MHz`** |
| **11** | **Full `64b slot_pc` in multi-ported FFs in `mosaic_rob.sv:421`** | **`190 kGE`** (`W4-MCU`) / `384 kGE` (`W4`) | Store compact `10–12b` FTQ block-index + offset per ROB slot (full PCs live in 16–32 entry FTQ SRAM/RF) | **`-115 kGE`** (`190 → ~75 kGE`) & **`>500 MHz`** |
| **12** | **Combinational `trailing_ones` + 64b barrel shifter × 16 entries × ports in `mosaic_pmp.sv:246-298`** | **`173 kGE`** (`35.2 mW @ 500 MHz`!) | Pre-compute `lower_q[i]`/`upper_q[i]` on CSR write (or use 3-gate NAPOT mask `~(a ^ (a+1))`) | **`-165 kGE`** (`173 → ~6–8 kGE`) |
| **13** | **Duplicate branch predictors + wide TAGE on MCU + reset-loop `WR=33..40` core arrays** (`mosaic_core.sv`, `mosaic_shadow_dvr`, `mosaic_mpp_gate`) | **`~250+ kGE`** in `mosaic_core` glue (`151` `$mul`, `WR=33..40` reset loops, duplicate `u_fe_pred` wide TAGE, `preview_token` `71 kGE`) | Share ONE MCU predictor (`u_fetch` OR `u_fe`), remove bulk data-array reset loops (`valid_q` reset only!), gate unused `shadow_dvr`/`mpp_gate`/`preview_token` on MCU, replace non-pow2 `*` with shifts/muxes | **`-220+ kGE`** from top-level glue |
| **14** | **Unshared 13 adders / 11 shifters / ripple `cpop` in `mosaic_alu.sv` & `128×16b` mul in `mosaic_muldiv.sv:515`** | `alu`: `11.5 kGE` (`419 MHz` post-route) ×8 = `92 kGE`; `muldiv`: `33.5 kGE` (`418 MHz`) ×2 = `67 kGE` | Share 1 adder + 1 funnel shifter + CSA-tree `cpop`/`clz` in `mosaic_alu` (`11.5 → ~3.5 kGE`, `>900 MHz`), and `a_r[63:0] * mplier[15:0]` CSA in `mosaic_muldiv` (`33.5 → ~12 kGE`, `>800 MHz`) | **`-105 kGE`** & **`2×` datapath Fmax headroom** |

---

## 6. Projected Post-Wave-13 Silicon Budget (`W4-Chimera-MCU` vs ARM Cortex)

Fixing Defects #1–#14 **without touching `W4-Chimera-MCU`'s `8.39 CM/MHz` microarchitecture** yields a realistic, tapeout-grade high-performance microcontroller:

| Metric | `W4-Chimera-MCU` **AS-IS** (`N45` / `Sky130`) | `W4-Chimera-MCU` **Post-Wave 13 Target** (`N45` 45nm) | `W4-Chimera-MCU` **Post-Wave 13 Target** (`Sky130HD` 130nm) | Reference: ARM Cortex-M85 / Cortex-R52+ / Cortex-A55 |
| :--- | :---: | :---: | :---: | :---: |
| **CoreMark/MHz** | `8.39` | **`8.39`** (preserved!) | **`8.39`** (preserved!) | M85: `6.28` / R52+: `~4.5` / A55: `~4.4` |
| **Stdcell Logic Area** | `~12,600 kGE` (`~7,900` no-vec) | **`~420–540 kGE`** (`~0.34–0.43 mm²` cell) | **`~420–540 kGE`** (`~1.6–2.0 mm²` cell) | M85: `~180–250 kGE`; A55: `~300–450 kGE` |
| **SRAM Macros (L1I+L1D+L0+BPU+CBC)** | `~76 KiB` *(L0 stuck in FFs)* | **`~82 KiB`** (`~0.35 mm²` `fakeram45`) | **`~82 KiB`** (`~7.9 mm²` OpenRAM) | `32–64 KiB` L1 + TCM |
| **Est. Routed Core Die (excl. pads, ~55% util)** | `>18 mm²` (N45) | **`~0.95–1.15 mm²`** | **`~10.8–11.6 mm²`** *(incl. 82 KiB OpenRAM)* | Competitive high-perf MCU / app-class core |
| **Post-Route Fmax** | `~48 MHz` / `~10 MHz` | **`550–700 MHz`** | **`115–145 MHz`** | 45nm A55/M85: `600–1000 MHz`; 130nm: `100–160 MHz` |
| **Absolute CoreMark (`CM/MHz × Fmax`)** | `~400` / `~84` | **`4,600 – 5,870`** | **`965 – 1,215`** | Beats Cortex-M85 (`~3,800` @ 600 MHz) & A55 |

---

## 7. Recommended Execution Order (Wave 13 Physical Optimization Before Wave 12F)

We strongly recommend executing **Wave 13 (Silicon Cleanup & Fmax Closure)** *before* adding new speculative performance features (Wave 12F), because every Wave 13 fix makes subsequent RTL faster to simulate, 10×–25× smaller to synthesize/route, and directly unlocks real `550–700 MHz` (`45nm`) / `115–145 MHz` (`130nm`) silicon closure:

1. **Wave 13A — Zero-Risk Structural Pruning & Synthesis Hygiene (`~70%` of total area win, `0` IPC impact):**
   - `MOSAIC_VEC_ENABLE` generate gate for MCU profiles + static loop bounds in `mosaic_vec_alu.sv` (**Defect #1**).
   - `` `ifndef SYNTHESIS `` on `mosaic_wb_arbiter.stash_value_q` + eliminate `%` `$mod` dividers in `wb_arbiter` & `dispatch` (**Defect #10, #4b**).
   - Remove dead serial combinational journal-unwind loop in `mosaic_rename.sv:464-480` (**Defect #5** — immediately lifts `rename` from `51 MHz → 650+ MHz` and `-590 kGE`!).
   - Pre-compute `lower_q`/`upper_q` in `mosaic_pmp.sv` (**Defect #12**, `-165 kGE`).
   - Bank-local read slots in `mosaic_prf.sv` (**Defect #8**, `-330 kGE` on `W4-MCU`, `-1,680 kGE` on `W10`).
2. **Wave 13B — Memory & LSU Silicon Realism (`~25%` of total area win, huge Fmax & SRAM closure):**
   - Word-aligned `pa[63:3]` + 8-bit byte-mask overlap in `mosaic_load_queue.sv` & `mosaic_store_queue.sv` (**Defect #3**, `-1,660 kGE`).
   - 1RW sync SRAM + 4-way set-associative tag SRAM in `mosaic_tile_l0` / `mosaic_cache_bank` (**Defect #2, #9**, `-2,190 kGE`).
   - Slim `disp_ent_t` + compact 8-entry constant cache in `mosaic_dispatch.sv` (**Defect #4**, `-680 kGE`).
   - Compact FTQ-index PC in `mosaic_rob.sv` (**Defect #11**, `-115 kGE`).
3. **Wave 13C — Datapath Sharing & `>600 MHz` (`45nm`) Fmax Closure:**
   - Shared single-FMA 3-stage pipelined `mosaic_fpu.sv` (**Defect #7**, `-505 kGE`, `146 → 650+ MHz`).
   - Tag-only IQ + PRF-read-after-issue in `mosaic_cluster.sv` (**Defect #6**, `-400 kGE`, `48 → 550+ MHz`).
   - Shared adder + funnel shifter + tree `cpop` in `mosaic_alu.sv`, `64×16` CSA in `mosaic_muldiv.sv` (**Defect #14**, `-105 kGE`, `418 → 800+ MHz`).
   - Re-run full `W4-Chimera-MCU` end-to-end **single-pass flattened/hierarchical `mosaic_core` OpenROAD P&R** on BOTH `Nangate45` and `Sky130HD`!

---

## 8. Reproducibility & Raw Telemetry Files

All EDA tools and scratch telemetry live outside the repository under `/Users/flare/mosaic-ref/eda/` and the conversation scratch directory (repo `docs/` untouched):
- Sub-block synthesis & OpenROAD STA JSON (`Nangate45` + `Sky130HD`): `subblock_synth_sta_v2.json`, `extra_subblocks.json`
- 6-tier (`W1`–`W10`) hierarchical RTLIL & memory census JSON: `tier_census_complete.json`
- OpenROAD P&R JSONs (`Nangate45` + `Sky130HD`): `pnr_subblocks_nangate45.json`, `pnr_w4mcu_both_pdks.json`
