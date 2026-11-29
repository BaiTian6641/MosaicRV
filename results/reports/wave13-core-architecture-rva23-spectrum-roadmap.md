# MosaicRV Core Architecture Refinement & Full RVA23-Native Spectrum Roadmap (`MR-MCU` → `MR-S-DCLS` → `MR-B4` → `MR-S10` / `MR-X`)

> **Scope, Authority & Honesty Boundary (`docs/configuration-plan.md`, `docs/scalability-plan.md`, `docs/validation-plan.md` §10.3):**
> - This roadmap aligns 1-to-1 with MosaicRV's native configuration family defined in [`docs/configuration-plan.md`](../../docs/configuration-plan.md) (`MR-MCU`, `MR-EDGE`, `MR-S-DCLS`/`MR-S-TMR`, `MR-B4`, `MR-K`, `MR-X`) and extends it across embedded MCU, real-time functional-safety, application/efficiency, and server SoC classes — **strictly RVA23-native with zero third-party commercial branding**.
> - All Wave 12E/12F baseline metrics in §1 are **measured** from Verilator `5.052` Spike-golden (`ZERO QEMU`) sweeps, `yosys 0.69` (`yosys-slang`) synthesis, and real OpenROAD (`openroad/orfs:latest`) STA / P&R on **`Nangate45`** (45nm, `NAND2_X1 = 0.798 µm²`, power @ `500 MHz`, 1.1V typ) and **`Sky130HD`** (130nm, `sky130_fd_sc_hd__nand2_1 = 3.7536 µm²`, power @ `100 MHz`, 1.8V typ).
> - All Wave 13–16 post-refactor area/Fmax/IPC figures and `7nm`/`5nm`/`3nm` clock estimates are **engineering targets**, subject to the paired `B0..B4` discipline (`F_new/F_B0 ≥ 0.90`, `A_new/A_B0 ≤ 1.25`) of `docs/configuration-plan.md` §5.4 and full signoff gates of `docs/validation-plan.md` §10.3. No safety certification (SIL/ASIL) is claimed from DCLS/TMR RTL alone (`docs/configuration-plan.md` §3.1).

---

## 1. Detailed `W4-Chimera-MCU` (`MR-MCU-H`) Component-by-Component Report

**Current Verified Performance (Wave 12F, `ZERO QEMU`, Spike-Golden):**
- **`coremark_perf_rva23`**: **`8.4033 CM/MHz`** (`119,001` cyc, `2.5835 IPC`) | **`coremark_perf_rv64gc`**: **`8.4995 CM/MHz`** (`117,654` cyc, `2.8110 IPC`)
- **`dhrystone_rva23`**: **`2.9118 DMIPS/MHz`** (`39,093` cyc, `2.8092 IPC`) | **`fp_vec_bench`**: **`0.9051 IPC`** | **`general_stress`**: **`1.1872 IPC`** (tier) / **`1.1922 IPC`** (iso) | **Tier Geomean IPC**: **`1.9911`**
- **Geometry:** `4`-wide decode/rename/dispatch/commit (`FE_PREFUS_W = 8` Peek-8 → Emit-4), `ROB = 64`, `PRF = 128` (`8` banks, `2R/bank`), `2` clusters (`IQ = 16`/cl, `2` ALU/cl + dual `u_alu_fus`), `2` LSU (`LQ = 16`, `SQ = 16`), `1` FPU, `2` MulDiv, `32 KiB` 4-way L1I, `32 KiB` 4-way L1D, `8 KiB` DTCM-style Tile-L0, `Chimera CBC` (`32`-entry), `CORE_DUAL_DST = 1` (critical-path Patterns `16a`/`18`/dep `19`).

### 1.1 Per-Part Measured Area, Power Breakdown, Fmax & Flip-Flops (`Nangate45` 45nm @ 500 MHz)

*(Multi-instance rows report totals across all instances: `kGE_tot = inst × kGE_unit`, `P_tot = inst × P_unit`, `FF_tot = inst × FF_unit`. Real OpenROAD post-route P&R numbers are marked `PR`.)*

| Sub-Block (`W4-Chimera-MCU`) | Inst | Stdcell `kGE` | Cell Area (`µm²`) | FFs (`Seq%`) | Fmax (`MHz`) | Total P (`mW`) | Int / Sw / Lkg (`mW`) | SRAM (`KiB`) | Post-Wave-13/14 Target (`kGE` / `MHz` / `mW@500`) |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :--- |
| **`u_vec_pool` (`vec_fp` ×8 + `vec_lsu` + `vec_alu`)** | `×8+1` | **`4,700.8`** *(+`vec_alu`)* | `3,750,911` | `12,971` (`1.4%`) | `64.6` / `123.5` | **`194.8`** | `70.3 / 35.8 / 88.7` | `0.00` | **`0 kGE`** *(gated via `MOSAIC_VEC_ENABLE=0` on MCU; optional compact 1-lane `Zve64d` 128b = `~85 kGE`)* |
| **`mosaic_tile_l0` (`8 KiB` DTCM, `SYNC=0`)** *(2× W1)* | `×1` | **`~1,948.6`** | `1,554,976` | `86,976` (`25.3%`) | `525.2` | **`388.0`** | `324.0 / 34.4 / 29.4` | `0.00` *(FFs!)* | **`~38 kGE` + `8 KiB` 1RW SRAM** / `850+ MHz` / `~14 mW` |
| **`mosaic_load_queue` (`16×16` byte-CAM)** *(≥4× W1)* | `×1` | **`≥1,317.4`** | `≥1,051,221` | `≥13,400` (`5.8%`) | `110.7` | **`≥245.2`** | `134.4 / 88.0 / 22.7` | `0.00` | **`~32 kGE`** / `800+ MHz` / `~12 mW` |
| **`mosaic_dispatch` (`W4-MCU`)** | `×1` | **`833.0`** | `664,643` | `19,758` (`13.4%`) | `122.9` | **`95.6`** | `75.6 / 7.2 / 12.9` | `0.00` | **`~120 kGE`** / `850+ MHz` / `~22 mW` |
| **`mosaic_rename` (`8`-lane Dual-Dst)** *(≥2× W1)* | `×1` | **`≥633.6`** | `≥505,576` | `≥5,160` (`4.6%`) | **`51.2`** | **`≥39.6`** | `22.4 / 5.4 / 11.9` | `0.00` | **`~38 kGE`** / `850+ MHz` / `~10 mW` |
| **`mosaic_cluster` (`2`-ALU + `u_alu_fus` + `16`-IQ)** | `×2` | **`565.7`** | `451,401` | `17,832` (`17.9%`) | **`47.8`** | **`144.4`** | `103.2 / 31.8 / 9.2` | `0.00` | **`~135 kGE`** *(split tag-only IQ + shared ALUs)* / `850+ MHz` / `~34 mW` |
| **`mosaic_fpu` (`FAST_DIV_SQRT=1`, FP64/32/16)** | `×1` | **`562.6`** | `448,912` | `713` (`0.7%`) | `146.3` | **`27.8`** | `9.4 / 8.1 / 10.3` | `0.00` | **`~58 kGE`** *(unified 3-stage FMA)* / `850+ MHz` / `~9 mW` |
| **`mosaic_prf` (`128×8b`, `2R/bank`)** | `×1` | **`450.3`** | `359,314` | `9,504` (`12.0%`) | `746.8` | **`53.1`** | `43.6 / 3.6 / 5.9` | `0.00` | **`~95 kGE`** *(bank-local read slots)* / `950+ MHz` / `~18 mW` |
| **`mosaic_store_queue` (`16`-entry)** | `×1` | **`402.9`** | `321,521` | `4,927` (`6.9%`) | `166.3` | **`74.0`** | `50.1 / 18.1 / 5.8` | `0.00` | **`~24 kGE`** *(word-aligned CAM)* / `850+ MHz` / `~10 mW` |
| **`mosaic_cache_bank` (`L1I` + `L1D`, 32K 4-way)** | `×2` | **`369.5`** | `294,807` | `12,944` (`19.9%`) | `300.7` | **`73.8`** | `57.8 / 10.0 / 6.0` | **`70.25`** | **`~55 kGE` + `70.3 KiB` 1RW SRAM** / `850+ MHz` / `~16 mW` |
| **`mosaic_rob` (`64`-entry, `4`-retire)** | `×1` | **`189.6`** (`200.9` PR) | `151,288` (`160,329` PR) | `6,099` (`18.2%`) | **`305.2` PR** | **`25.8`** (`50.2` PR) | `22.0 / 1.1 / 2.7` (`31.0/16.1/3.1` PR) | `0.00` | **`~68 kGE`** *(FTQ-indexed PC)* / `850+ MHz` / `~14 mW` |
| **`mosaic_pmp` (`16`-entry)** | `×1` | **`173.4`** | `138,338` | `1,120` (`3.7%`) | `370.8` | **`35.2`** | `18.3 / 13.6 / 3.3` | `0.00` | **`~7 kGE`** *(pre-computed bounds)* / `950+ MHz` / `~1.5 mW` |
| **`mosaic_wb_arbiter` (`W4-MCU`)** | `×1` | **`140.9`** (`148.9` PR) | `112,408` (`118,817` PR) | `6,036` (`24.3%`) | **`274.7` PR** | **`25.4`** (`49.6` PR) | `21.7 / 1.6 / 2.1` (`30.5/16.7/2.4` PR) | `0.00` | **`~26 kGE`** *(no debug stash / 0 `$mod`)* / `850+ MHz` / `~8 mW` |
| **`mosaic_chimera_cbc` (`32`-ent template cache)** | `×1` | **`125.9`** (`133.6` PR) | `100,503` (`106,577` PR) | `6,225` (`28.0%`) | **`371.6` PR** | **`33.4`** (`61.1` PR) | `26.8 / 4.6 / 2.0` (`35.5/23.3/2.3` PR) | **`1.50`** | **`~45 kGE` + `4 KiB` SRAM** *(inline `Chimera-DµC`)* / `850+ MHz` / `~14 mW` |
| **`mosaic_preview_token`** | `×1` | `71.3` | `56,857` | `4,752` (`37.8%`) | `959.7` | `2.9` | `1.3 / 0.5 / 1.1` | `0.00` | **`0 kGE`** *(replaced by L0-µTag way predictor)* |
| **`mosaic_predictor` (`u_fe_pred` + `u_fetch` dup)** | `×2` | `68.9` | `55,012` | `4,884` (`40.1%`) | **`1,264.2` PR** | `19.2` (`32.2` PR) | `17.6 / 0.6 / 1.0` | **`4.50`** *(+TAGE)* | **`~28 kGE` + `12 KiB` SRAM** *(1 shared BPU)* / `1,100+ MHz` / `~12 mW` |
| **`mosaic_muldiv` (`radix-65536` DIEL)** | `×2` | `65.1` (`67.0` PR) | `51,947` | `1,734` (`15.1%`) | **`417.5` PR** | `16.0` (`22.6` PR) | `10.0 / 4.9 / 1.1` | `0.00` | **`~24 kGE`** *(`64×16` Booth-CSA)* / `850+ MHz` / `~8 mW` |
| **`mosaic_decoder` (`×8` lanes)** | `×8` | `7.4` | `5,930` | `0` (`0%`) | **`1,071.8`** | `1.1` | `0.4 / 0.5 / 0.2` | `0.00` | **`~7.4 kGE`** *(clock-gated on `DµC` hit!)* / `1,070 MHz` / `~0.5 mW` |
| **`mosaic_core` Top-Level Glue & Aux** *(CSR, TLB, PTW, fuser, FTQ, `idec_q`, `fe_lbuf`)* | `×1` | `~250+` *(245k RTLIL)* | — | — | — | — | — | *(in §1.3)* | **`~45 kGE` + `4 KiB` SRAM** *(gated `imc`/`shadow_dvr`/`mpp_gate`)* |
| **TOTAL (Scalar-Only, excl. `vec_pool` & glue)** | — | **`7,926.0 kGE`** | **`6.32 mm²`** *(cell)* | **`202,064`** | **`47.8 MHz`** | **`1,300.5 mW`** | `977.6 / 225.7 / 96.8` | **`76.25 KiB`** | **`~480–560 kGE` logic + `~96 KiB` 1RW SRAM**, **`820–1,000 MHz`**, **`~160–210 mW` @ 500 MHz** |
| **TOTAL AS-IS (incl. accidental `vec_pool`)** | — | **`12,626.8 kGE`** | **`10.08 mm²`** *(cell)* | **`215,035`** | **`47.8 MHz`** | **`1,495.3 mW`** | `1,047.9 / 261.5 / 185.5` | **`76.25 KiB`** | *(96% stdcell reduction, ~18× Fmax, ~7.5× lower power!)* |

### 1.2 Per-Part Measured Summary on `Sky130HD` (130nm Open Foundry PDK @ 100 MHz, 1.8V)

| Sub-Block (`W4-Chimera-MCU`) | Inst | `Sky130HD` `kGE` | Cell Area (`mm²`) | Pre-Route Fmax (`MHz`) | Post-Route P&R Fmax (`MHz`) | Power @ 100 MHz (`mW`, Int / Sw) | Post-Wave-13/14 `Sky130` / `IHP SG13G2` Target |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :--- |
| **`u_vec_pool` (`vec_fp` ×8 + `vec_lsu`)** | `×8+1` | **`5,283.1`** | `19.83` | `14.9` / `65.2` | — | **`102.2`** (`72.1 / 30.0`) | `0 kGE` *(gated on MCU)* |
| **`mosaic_tile_l0` (`8 KiB` DTCM)** | `×1` | **`~1,974.7`** | `7.41` | `105.4` | — | **`470.0`** (`438.0 / 31.4`) | `~38 kGE` + `8 KiB` SRAM / `160` / `210 MHz` |
| **`mosaic_load_queue` (`16×16`)** | `×1` | **`≥1,409.2`** | `≥5.29` | `29.7` | — | **`≥194.8`** (`118.0 / 76.8`) | `~32 kGE` / `155` / `205 MHz` |
| **`mosaic_dispatch` (`W4-MCU`)** | `×1` | **`825.0`** | `3.09` | `19.3` | — | **`112.0`** (`105.0 / 6.6`) | `~120 kGE` / `155` / `205 MHz` |
| **`mosaic_fpu` (`FAST_DIV_SQRT=1`)** | `×1` | **`658.6`** | `2.47` | `38.4` | — | **`13.8`** (`7.4 / 6.4`) | `~58 kGE` / `165` / `215 MHz` |
| **`mosaic_cluster` (`2`-ALU)** | `×2` | **`586.1`** | `2.20` | **`10.1`** | — | **`111.8`** (`97.8 / 14.0`) | `~135 kGE` / `155` / `210 MHz` |
| **`mosaic_rename` (`8`-lane)** | `×1` | **`≥511.0`** | `≥1.92` | **`10.4`** | — | **`≥45.8`** (`33.2 / 12.6`) | `~38 kGE` / `165` / `220 MHz` |
| **`mosaic_store_queue` (`16`-ent)** | `×1` | **`425.7`** | `1.60` | `37.5` | — | **`48.9`** (`35.6 / 13.3`) | `~24 kGE` / `160` / `215 MHz` |
| **`mosaic_prf` (`128×8b`, `2R`)** | `×1` | **`402.8`** | `1.50` | `178.2` | — | **`77.2`** (`67.0 / 10.2`) | `~95 kGE` / `190` / `240 MHz` |
| **`mosaic_cache_bank` (`L1I` + `L1D`)** | `×2` | **`372.2`** | `1.40` | `15.2` | — | **`67.2`** (`63.8 / 3.4`) | `~55 kGE` + `70 KiB` SRAM / `155` / `210 MHz` |
| **`mosaic_pmp` (`16`-ent)** | `×1` | **`188.7`** | `0.71` | `68.9` | — | **`22.5`** (`11.5 / 11.0`) | `~7 kGE` / `190` / `240 MHz` |
| **`mosaic_rob` (`64`-ent)** | `×1` | **`178.7`** (`193.8` PR) | `0.67` (`2.25` die) | `94.8` | **`43.9` PR** | `30.1` (**`64.6` PR**) | `~68 kGE` / `155` / `210 MHz` |
| **`mosaic_wb_arbiter` (`W4-MCU`)** | `×1` | **`130.9`** (`142.4` PR) | `0.49` (`1.99` die) | `66.6` | **`49.3` PR** | `30.5` (**`61.3` PR**) | `~26 kGE` / `160` / `215 MHz` |
| **`mosaic_chimera_cbc`** | `×1` | **`119.0`** (`133.2` PR) | `0.45` (`1.29` die) | `115.4` | **`70.2` PR** | `36.4` (**`71.5` PR**) | `~45 kGE` + `4 KiB` SRAM / `165` / `220 MHz` |
| **`mosaic_preview_token`** | `×1` | `75.5` | `0.28` | `218.6` | — | `2.5` (`2.0 / 0.5`) | `0 kGE` |
| **`mosaic_muldiv`** | `×2` | `69.9` (`72.1` PR) | `0.26` (`0.77` die) | `108.9` | **`70.5` PR** | `8.6` (**`15.8` PR**) | `~24 kGE` / `165` / `220 MHz` |
| **`mosaic_predictor`** | `×2` | `65.6` (`71.3` PR) | `0.25` (`0.73` die) | `167.6` | **`219.5` PR** | `22.6` (**`40.6` PR**) | `~28 kGE` + `12 KiB` SRAM / `210` / `260 MHz` |
| **`mosaic_decoder` (`×8`)** | `×8` | `7.6` | `0.03` | `260.4` | — | `0.6` (`0.3 / 0.4`) | `~7.6 kGE` / `260` / `320 MHz` |
| **Subtotal (Scalar-Only, excl. `vec_pool`)** | — | **`8,004.2 kGE`** | **`30.04 mm²`** *(cell)* | **`10.1 MHz`** | **`~10–44 MHz`** | **`1,295.3 mW`** | **`~480–560 kGE` (`~1.8–2.1 mm²` cell) + `~96 KiB` SRAM**, **`145–175 MHz`** Sky130 / **`200–230 MHz`** IHP, **`~160–220 mW` @ 100 MHz** |

### 1.3 Complete `W4-Chimera-MCU` On-Chip Memory Inventory (`157.10 KiB` Measured RTLIL Census)

| Module | Inst | Memory Bits | Size (`KiB`) | Share | Exact Array Geometry & Current Status | Wave 13/14 Action |
| :--- | :---: | :---: | :---: | :---: | :--- | :--- |
| **`mosaic_cache_bank` (L1D)** | `×2` | `296,412` | **`36.18`** | `23.0%` | `data_mem` (`32 KiB`) + `tag_mem` (`3.12 KiB`) + `sram_rdata_q` (`2048b`, `5R4W` FF) | Split into 1D per-way `1RW` SRAM macros; drop `sram_rdata_q` dup |
| **`mosaic_mshr` (L1I)** | `×1` | `290,644` | **`35.48`** | `22.6%` | `32 KiB` 4-way L1I data + tag + `4` MSHR line buffers (`256B`) | Clean `1RW` per-way SRAM macros (`35.5 KiB`) |
| **`mosaic_core` Top-Level** | `×1` | `228,246` | **`27.86`** | `17.7%` | `uc_vrf_mirror_q` (`4.0 KiB`, `12R40W` FF!), `fe_lbuf_data_q` (`4.0 KiB`), `lb_mem_*` (`~8 KiB`), `fe_rob_*`/`fe_pf_*`/`bpu_upd_q` (`~11.8 KiB`) | Gate `uc_vrf_mirror_q` (`-4.0 KiB`); unify `lb_mem` into `Chimera-DµC` (`4 KiB` SRAM); FTQ-index `fe_rob` (`-6 KiB`) |
| **`mosaic_predictor` (`u_fe` + `u_fetch`)** | `×2` | `208,960` | **`25.51`** | `16.2%` | **Duplicated ×2!** (`6×512` TAGE + `256` SC + `128`-ent BTB + `128/64/64` ITTAGE + `32` LP) | Remove duplicate `u_fetch` predictor (`-12.75 KiB`!) → **`12.75 KiB` SRAM** |
| **`mosaic_tile_l0` (`8 KiB` DTCM)** | `×1` | `86,080` | **`10.51`** | `6.7%` | `8 KiB` `data_mem_q` (`RD=773, WR=520` **trapped in 87k FFs!**) + `pa_line_q` (`RD=78` CAM) | Convert to **`4×2 KiB` `1RW` sync SRAM** + 4-way tag SRAM (`~9.0 KiB` real SRAM, **`-1,910 kGE` FFs!**) |
| **`mosaic_dispatch`** | `×1` | `21,824` | `2.66` | `1.7%` | `q_mem` (`8×680b`), `agu_ent_q` (`8×680b`), `tag_const_val_q` (`128×64b` = `1 KiB`) | Slim entries + 8-ent const table → **`~0.6 KiB`** |
| **`mosaic_iq` (Clusters 0 & 1)** | `×2` | `17,424` | `2.13` | `1.4%` | `2×16` slots carrying `3×64b` operand values (`ent_meta` + payloads) | Tag-only split IQ → **`~0.7 KiB`** |
| **`mosaic_idec_queue`** | `×1` | `15,488` | `1.89` | `1.2%` | `32`-entry decoded instruction FIFO (`32×484b`) | Shrink to `16`-entry slim uop FIFO (`Chimera-DµC` buffers loops!) → **`~0.8 KiB`** |
| **`mosaic_prf` (`128×8b`)** | `×1` | `9,344` | `1.14` | `0.7%` | `128×64b` (`8,192b`) data + `128×9b` gen/valid | Keep `1.05 KiB` with bank-local `2R1W` register banks (trim `gen_q` to 6b) |
| **`mosaic_llb` + `l1_cache_path` + `prefetch`** | `×2` | `21,852` | `2.67` | `1.7%` | Line buffers + stream tables | Keep `~1.2 KiB` (prune legacy path duplicates) |
| **`mosaic_mpp_gate` + `imc` + `shadow_dvr` + `preview_token` + `dataflow_fusion`** | `×1` | `29,088` | `3.55` | `2.3%` | Auxiliary speculation / legacy preview tables | Gate off unused auxiliary structures on MCU (`-3.0 KiB`) |
| **`mosaic_vec_chain` + `mosaic_vrf` + `mosaic_vec_lsu`** | `×1` | `14,986` | `1.83` | `1.2%` | Accidental RVV state on MCU | Gate off via `MOSAIC_VEC_ENABLE=0` (`-1.83 KiB`) |
| **`mosaic_wb_arbiter` + `rob` + `sq` + `tlb` + `macro_desc` + misc** | — | `29,312` | `3.58` | `2.3%` | Includes debug `stash_value_q` (`4,096b`) + `slot_pc` (`4,096b`) | Drop `stash_value_q`, FTQ-index `slot_pc`, word-align SQ → **`~1.6 KiB`** |
| **External `mosaic_chimera_cbc`** | `×1` | `12,288` | `1.50` | `1.0%` | `32`-entry symbolic decoded template cache (`1.5 KiB` SRAM + `6.2k` FFs) | Unify with `uc_loop_buf` + `ParseVM` into `4 KiB` inline `Chimera-DµC` SRAM |
| **TOTAL ON-CHIP MEMORY** | — | **`1,286,963` b** | **`157.10 KiB`** | `100%` | Only `~76 KiB` currently SRAM-compilable; **`~81 KiB` trapped in FFs/duplicates!** | **Post-Refinement: `~96 KiB` clean `1RW` SRAM + `~7 KiB` compact control FFs (`-35%` total bits, `-88%` FF bits!)** |

---

## 2. Chimera v2: Unified Inline Programmable Frontend (Default RVA23-First, True Single-Backend)

### 2.1 Architectural Critique of Current Chimera v0.4 (Verified Against RTL & Synthesis)

Inspecting [`mosaic_chimera_top.sv`](../../rtl/core/mosaic_chimera_top.sv), [`mosaic_chimera_cbc.sv`](../../rtl/core/mosaic_chimera_cbc.sv), [`mosaic_chimera_parsevm.sv`](../../rtl/core/mosaic_chimera_parsevm.sv), and [`mosaic_chimera_microvm.sv`](../../rtl/core/mosaic_chimera_microvm.sv) alongside our Wave 12E synthesis runs confirms that Chimera v0.4 achieves **exceptional architectural cleanliness and formal discipline**—strict zero external-ISA hardcoding (`R01`), transactional `STAGE → VALIDATE → ACTIVATE` pack loading with `pack_compiler.py` static validation, generic `aux6` + `UOP_BIT_PERMUTE_PACK` flag mapping, symbolic non-renamed CBC security (`I09/I10/I13/I15`), and `57/57` `abc pdr` formal proofs + `10/10` mutants killed.

However, v0.4 behaves as a **hot-swappable single-issue micro-interpreter** rather than a high-throughput superscalar programmable frontend, hitting **four concrete hardware bottlenecks**:

1. **Serial MicroVM Throughput Wall & Datapath Duplication (`mosaic_chimera_microvm.sv:8-15`):** Even with 32B IBUF, Warm CBC hits, and `FAST_DONE_FOLD`, continuous Int+FP+Vec streams run at **`CPI = 22.0` (Pack A)** and **`14.17` (Pack B)** because `microvm` steps sequentially through its own duplicated `32×64b GuestStateBank`, `32×64b GuestFPBank`, `32×128b GuestVecBank`, `16×64b TempSSA`, and a duplicate `mosaic_fpu` (`>600 kGE` wasted!).
2. **Table-Capacity Ceiling (`mosaic_chimera_parsevm.sv:20-21`):** Demo packs already saturate `32/32` Masked-CAM entries (`100%`), `61–63/64` ParseVM entries (`95–98%`), and `253–256/256` MicroVM SRAM rows (`99–100%`). Scaling a full-parallel Masked-CAM to `128–256` entries explodes area, power, and timing on both `Sky130HD` and `Nangate45`.
3. **188-Bit Combinational CBC Tag Compare & Small 32-Entry Capacity (`mosaic_chimera_cbc.sv:198-207`):** Every cycle compares `va_pc(64) + asid(16) + pack_hash(32) + decode_epoch(8) + mode_key(8) + phys_page(44) + code_gen(16) = 188 bits` combinationally across 2 ways (plus a duplicate 188-bit compare on refill), costing **`125.9 kGE` (`6,225` FFs, `70.2 MHz` post-route Sky130)** for only **32 entries** that thrash on real loops.
4. **Split Frontend vs. Native `mosaic_core`:** Native RVA23 `u_fuser` + `uc_loop_buf` inside `mosaic_core.sv` cannot share `mosaic_chimera_cbc`'s decoded-uop caching, forcing `mosaic_decoder × FE_PREFUS_W` and `u_fuser` to re-decode raw bytes every cycle even inside hot RVA23 loops.

### 2.2 Chimera v2 Architecture: RVA23-Native Fast Path + Tag-Compressed `Chimera-DµC` + `SRAM-LUT/CAM` + Native `uop_t` Emitter

Chimera v2 preserves **default RVA23 as the zero-overhead first-class native ISA (`mode_key == 0`)** while evolving Chimera into a **true superscalar inline programmable frontend** feeding `mosaic_core`'s single O(1) Rename / Split-IQ / ROB backend:

```text
                       ┌──────────────────────────────────────────────────────────────┐
                       │ [F1] Next-PC + Shared BPU (TAGE/BTB/SRAS/FTQ)                │
                       │      + Parallel Chimera-DµC Lookup (128–256 ent MCU /        │
                       │        1K–4K ent Server, 1RW SRAM, ~40-bit compressed tag!)  │
                       └─────────────────────┬───────────────────────┬────────────────┘
                                             │                       │
             DµC HIT (1-Cycle Fast Path!)    │                       │ DµC MISS (Cold Code)
             • Delivers 4–10 native uop_t/c  │                       ▼
             • Clock-gates ALL of F2 (-40% P)│  ┌────────────────────────────────────────────────┐
             • Collapses F1+F2 → 1 cycle!    │  │ [F2] Dual-Mode Miss-Fill & Native Uop Emitter  │
             • Multi-branch trace row + C-LOB│  │                                                │
             • Advisory MPP memory hint      │  │  • DEFAULT RVA23 (mode_key == 0):              │
                                             │  │    Hardwired mosaic_decoder×N (0.93 kGE/lane)  │
                                             │  │    + RVA23 u_fuser (P1–P21: Pair LD/ST, PostInc)│
                                             │  │                                                │
                                             │  │  • PROGRAMMABLE PACK (mode_key != 0, R01):     │
                                             │  │    Tier 1: 256–1024-ent 1RW SRAM Primary-Opcode│
                                             │  │            LUT (pack-configured shift/mask)    │
                                             │  │    Tier 2: 16–32-ent Masked-CAM overflow       │
                                             │  │    Tier 3: Bounded ParseVM (256-ent SRAM, WDT) │
                                             │  │    ──► mosaic_chimera_emitter (NO dup RF/FPU!):│
                                             │  │        Maps Guest regs → RVA23 arch regs,      │
                                             │  │        TempSSA → transient PRF tags, aux6 →    │
                                             │  │        renamed 6b flag reg; emits native uop_t!│
                                             │  └────────────────────────┬───────────────────────┘
                                             │                           │ (Fill Chimera-DµC)
                                             ▼                           ▼
                       ┌──────────────────────────────────────────────────────────────┐
                       │         [u_iqueue] Compact Symbolic Uop FIFO (16-ent)        │
                       │   ──► [RN] O(1) Rename + True Move/Zero-Idiom Elimination    │
                       │   ──► [ROB/SQ] Native AtomicMacro Commit/Rollback (I04–I06!) │
                       └──────────────────────────────────────────────────────────────┘
```

**Seven Concrete Architectural Upgrades in Chimera v2:**

1. **Default RVA23 Zero-Overhead First-Class Path (`mode_key == 0`):** Native RVA23 code ALWAYS decodes through the ultra-lean `0.93 kGE`/lane hardwired `mosaic_decoder × N` (`1,072 MHz` N45 / `260 MHz` Sky130HD) + RVA23 macro-op fuser (`Patterns 1–21`) and caches decoded fused trace rows in `Chimera-DµC`. Default RVA23 pays **zero** ParseVM/CAM latency or power penalty!
2. **Refactor `MicroVM` → Native `uop_t` Macro-Emitter (`mosaic_chimera_emitter`, `-600+ kGE`, `15×–30×` Speedup on Translated Packs):**
   - **Delete** Chimera's standalone `GuestStateBank`, `GuestFPBank`, `GuestVecBank`, duplicate `mosaic_fpu`, and separate Delta Log RAM.
   - Templates directly map guest integer/FP/vector register slots onto `mosaic_core`'s native architectural registers (`x0–x31`, `f0–f31`, `v0–v31`) and emit **`2–4` native `uop_t`/cycle** straight into `Chimera-DµC` / `mosaic_rename`!
   - **Transient `TempSSA` via Native PRF:** Scratch temporaries (`TempSSA[0..7]`) allocate transient PRF tags at rename and auto-release on `macro_last` retire—zero architectural state pollution.
   - **Renamed Generic `aux6` + `UOP_BIT_PERMUTE_PACK`:** Preserves Chimera's elegant 6-bit condition/flag LUT abstraction as a single renamed 6-bit internal flag register inside `mosaic_rename`, letting flag-setting translated macros run fully out-of-order!
   - **ROB/SQ-Native AtomicMacro Precision (`I04/I05/I06`):** Macro uops carry `{macro_first, macro_last}` markers; `u_sq` holds stores/MMIO until `macro_last` reaches ROB head (exact `I04/I05`), and any intermediate fault (including beat-2 of a 128-bit vector load!) triggers `mosaic_core`'s standard precise rollback to `macro_first` (exact `I06` with zero duplicate Delta Log!).
   - **Expected Impact on Programmable Packs:** Warm `Chimera-DµC` hits drop translated hot-code CPI from **`14.2–22.0` → `~0.5–1.5`** while running out-of-order across `mosaic_core`'s ALUs, LSUs, FPU, and RVV!
3. **2-Tier `Primary-Opcode 1RW SRAM LUT` + `16–32` Entry Masked-CAM Overflow (Breaking the `32`-Rule Wall):**
   - **Tier 1 (`256–1,024` rules in `1RW` SRAM, `~2–8 KiB`, `<15 kGE`, 1 cycle):** Pack metadata provides a generic bit-slice descriptor `{op_shift, op_mask}` (zero hardcoded external ISA opcodes — **strict R01 compliance!**) to index a direct `1RW` SRAM opcode table covering `>90%` of full fixed-width and first-byte variable-length ISAs.
   - **Tier 2 (`16–32` entry Masked-CAM overflow):** Reserved strictly for complex multi-prefix, escape-byte, or overlapping bitmask rules (validated statically by `pack_compiler.py`!).
   - **Tier 3 (Bounded `ParseVM` in `256`-entry `1RW` SRAM + `MAX_STEPS=128` watchdog `I16`):** Handles complex multi-byte prefixes cleanly without FF explosion.
4. **CBC Tag Compression (`188 bits → ~40 bits`) & Capacity Expansion (`32 → 128–256` MCU / `1K–4K` Server):**
   - **Low-Frequency Context Folding:** Replace per-entry `pack_hash(32) + decode_epoch(8) + asid(16) + code_gen(16)` (`72` bits!) with **flash-invalidate on pack/epoch switch** + a compact **4-bit `ctx_epoch_q`** (wrap-clears `valid_q` every 16 switches).
   - **Page-Translation Shadow Table (`cbc_pg_tbl[0:15]`):** Replace `88` bits of `phys_page(44) + phys_page_hi(44)` per CBC entry with a **4-bit `pg_idx`** pointing into a tiny 16-entry physical-page table! Self-modifying code (`inv_page_valid_i`, `I13/I15`) matches the 16-entry shadow table and invalidates matching `pg_idx` lines cleanly in 1 cycle!
   - **Per-Cycle Tag Compare Shrinks `188 bits → ~40 bits`** (`va_pc` tag + `mode_key[3:0]` + `ctx_epoch[3:0]`), cutting comparator delay & area by **`~4×`** and funding a **`4×–8×` capacity expansion** (`32 → 128–256` entries in `4–8 KiB` `1RW` SRAM on MCU; `1K–4K` on Server) at **`~45–55 kGE`** logic (**<½** of today's `126 kGE` 32-entry FF CBC!) and **`>850 MHz` N45 / `>165 MHz` Sky130HD**!
   - **Symbolic Security Preserved (`I09/I10/I13/I15`):** `Chimera-DµC` NEVER caches PRF/ROB tags or SpecEpoch, enforces live `exec_perm_ok_i` on every lookup, preserves page-granular zero-scrub, exports advisory MPP hints, and **clock-gates all of `F2`** on hit (`-35–45%` FE dynamic power!).
5. **True Rename-Stage Zero-Cycle Move & Zero-Idiom Elimination:** Alias `RAT[rd] ← RAT[rs1]` (with 3-bit PRF refcount) and map zero-idioms (`li 0`, `xor x,x`, `sub x,x`) to `p0` inside `mosaic_rename.sv` — eliminates `8–14%` of dynamic integer ops with **0 IQ slots, 0 ALU cycles, 0 PRF writes**.
6. **RVA23-Native 128-Bit Contiguous Load/Store Pair Fusion (`Pattern 20`) & Post-Inc Fusion (`Pattern 21`):** Fuses contiguous `ld`/`ld` or `sd`/`sd` (`FUS_LD_PAIR`/`FUS_ST_PAIR`) and `ld/st + addi ptr` (`FUS_LDST_POSTINC`) into single dual-dest uops (`CORE_DUAL_DST` + dual-bank 128b L0 SRAM), halving ROB/IQ/LSU load on prologues, epilogues, struct copies, and pointer loops!
7. **Zero-Overhead Hardware Loop (`Chimera-LOB`) & Deterministic Safety Lock:** 2-entry hardware loop counter inside `Chimera-DµC` (0-cycle loop branch, 0% exit mispred on tight loops with zero ISA changes!), CSR `0x7C0` way-locking for real-time ISRs, and hard-locked `mode_key = 0` in `MR-S-DCLS`/`MR-S-TMR` safety builds (`docs/configuration-plan.md` §3.1). All `I04–I16` invariants re-proved with `sby`/`abc pdr` + negative-control mutant suite!

---

## 3. Zero-Wait `1RW` SRAM Tile-L0 & Hybrid DTCM Redesign

Our synthesis audit showed `mosaic_tile_l0` (`SYNC_DATA_RD=0`) consumes **`1,949 kGE` (`87k` FFs, `388 mW`)** and even `SYNC_DATA_RD=1` wastes **`260 kGE`/bank** on a 74-read-port `pa_line_q` CAM. We replace both with a **silicon-native Zero-Wait `1RW` SRAM L0** that keeps `1–2` cycle load-to-use latency at **50× less logic area and 28× less power**:

```text
  [RF / Early EX1]  Fast 12-bit Index Adder: va_idx[11:3] = rs1[11:3] + imm[11:3] (~5 FO4!)
         │          + 8-bit L0-µTag Way-Predictor (selects 1 of 4 SRAM ways per bank)
         ▼  ─── (Rising Clock Edge of EX1: 1RW SRAM Address & Bank-Enable Setup!) ───
  [EX1]   • 4–8 × 2 KiB 1RW Sync SRAM Sub-Banks read 64b/128b data (<0.8 ns N45 / <3.6 ns Sky130)
          • IN PARALLEL: Full 64-bit AGU (pa[63:12]) + µTLB + PMP + 4-Way Tag SRAM Check
          • IN PARALLEL: Word-Aligned SQ[15:0] STLF Match (pa[63:3] + 8b byte-mask)
          • Speculative Wakeup Broadcast to INT-IQ on L0-µTag Hit!
         ▼  ─── (Rising Clock Edge of EX2: Data Arrives Directly on Load-to-Use Bypass!) ───
  [EX2]   • Byte-Extract / Sign-Extend / SQ-STLF Mux → Direct EX2→EX1 Bypass to Dependent ALU!
          • Final Tag/PMP Check: rare (<2%) µTag false-hit replays only the single dependent chain.
```

- **Area & Power:** `1,949 kGE` / `388 mW` (`87k` FFs) → **`~38 kGE` / `~14 mW` + `4×2 KiB` (`8 KiB`) or `8×2 KiB` (`16 KiB`) real `1RW` SRAM macros** (`>850 MHz` N45 / `>160 MHz` Sky130 / `>210 MHz` IHP).
- **128-Bit Dual-Bank Interleaving (`pa[3]`):** Serves fused `FUS_LD_PAIR` / `FUS_ST_PAIR` AND RVV unit-stride beats at **`128 bits/cycle`** with one tag lookup and zero multi-ported SRAMs!
- **Hybrid Architectural DTCM + Hardware L0 Filter (`ml0_tcm_cfg` CSR):** Partitions the `4–8` `1RW` sub-banks at boot: e.g., **4–8 KiB pinned zero-miss DTCM** (hard-wired physical window, deterministic 1–2 cycle WCET for RTOS stacks/DSP taps) + **4–8 KiB hardware-coherent security-isolated L0 cache** (preserving our `4/4` `sby` formal `tile_l0_security.sby` non-interference proof & clean store-update-on-hit!).

---

## 4. MosaicRV Native Dynamic SMT & Tri-Mode Morphic Core Fusion (`W4-Chimera-MCU` → `MR-S10` Server!)

### 4.1 Honest Audit of Current `mosaic_smt_core.sv` & `mosaic_fused_dualcore.sv`
- **`mosaic_smt_core.sv` (today):** Instantiates **two complete `mosaic_core` replicas** (`+100%` area!) coordinated by `mosaic_personality_ctrl` + `mosaic_hart_borrow`. That proves the personality FSM and per-hart flush isolation, but it is *dual-core borrowing*, not area-efficient single-core SMT.
- **`mosaic_fused_dualcore.sv` (today):** Instantiates two `mosaic_core` slices + `mosaic_core_fusion` (OS-cooperative `FS_INDEPENDENT → FS_STOP_ADMIT → FS_DRAIN_EXPORT → FS_FUSED_RUN → FS_SPLIT_DRAIN → FS_RESTORE` + ASID check + fault/IRQ split) + `mosaic_distributed_rob` + `mosaic_dualcore_coh_xbar` (SWMR L1D coherence). However, during `FS_FUSED_RUN`, it does not yet perform true cross-slice single-thread instruction steering & operand forwarding across both slices' ALUs/LSUs.

### 4.2 Mechanism A: True Shared-Pipeline Dynamic 2-Thread SMT Inside `W4-Chimera-MCU` (`+18%` Area!)

Putting **true shared-pipeline Dynamic 2T SMT** natively inside a single `W4-Chimera-MCU` (`~+85 kGE`, total `~540–580 kGE`) creates a differentiated MCU/RT capability with zero second-core area cost:

- **Duplicated Per-Hart State Only (`~85 kGE`):** `2×` 32-entry Arch-RAT + `2×` Spec-RAT, `2×` PC/SRAS/CSR/CLIC interrupt context, and a `1-bit` `hart_id` tag on ROB/IQ/LQ/SQ/PRF-free-list/L0-tag.
- **100% Shared Execution & Memory Fabric:** Both harts share `Chimera-DµC`, `mosaic_decoder × 4`, `128–160` PRF (`8` banks), `64`-entry ROB, Split Tag-Only IQs, `4` ALUs, `2` LSUs, `1` unified FPU, `2` MulDiv, and the security-isolated `Tile-L0` (`tile_l0_security.sby` already enforces strict cross-hart non-interference!).
- **4 Live Personalities Driven by `mosaic_personality_ctrl` (Hysteresis + Dwell + `STOP_ADMIT → DRAIN → PUBLISH`):**
  1. **`PERS_SOLO_BURST` (`4:0`):** When Hart 1 executes `WFI`, Hart 0 claims **100% of ROB/IQ/PRF/L0/`DµC`** → full **`8.6–9.4 CM/MHz`** single-thread burst with **0% SMT overhead**.
  2. **`PERS_RT_PRIORITY` (`3:1` Real-Time Interrupt & Control Borrow):** Hart 0 runs hard real-time control/ISRs with **pinned DTCM banks, locked `Chimera-DµC` ways, `3/4` issue priority, and `<6`-cycle zero-stack-spill hardware thread wakeup**; Hart 1 harvests all remaining cycles for background comms, crypto, or AI inference!
  3. **`PERS_SMT_BAL` (`2:2` Throughput SMT):** Stall-aware ICOUNT fetch splits `2+2` across both harts → **`~1.40×–1.65×` aggregate IPC** in **`~1.18×`** single-core area!
  4. **`PERS_VEC_COHORT`:** Dedicated `T`-path / RVV ownership to the active vector hart while the scalar hart stays responsive on `L`-path latency islands.

### 4.3 Mechanism B: True Tri-Mode Morphic Core Fusion (`2×W2 ↔ W4-Chimera-MCU` AND `2×W4 ↔ W8` / `2×W8 ↔ W16` Server!)

Honoring `docs/architecture-review.md:324–330` (explicit OS/software-cooperative `FUSE`/`SPLIT`, credit-backpressured distributed commit with **no** fixed-latency assumptions, and real cross-slice communication cost!), we unify `mosaic_fused_dualcore`, `mosaic_dualcore_coh_xbar`, and `mosaic_lockstep_pair` into **one symmetric Tri-Mode Morphic Pod (`mosaic_morphic_pod`)**:

```text
  ┌─────────────────────────────────┐      1-Cycle Registered       ┌─────────────────────────────────┐
  │         Slice 0 (W2 / W4 / W8)  │◄──── Local Pod Bypass Ring ──►│         Slice 1 (W2 / W4 / W8)  │
  │  Even Cache-Line / Trace Fetch  │      + XCOPY Operand Queue    │  Odd Cache-Line / Trace Fetch   │
  │  Local Split-IQ / ALU / L0 / L1 │      + DROB Commit Handshake  │  Local Split-IQ / ALU / L0 / L1 │
  └───────────────┬─────────────────┘                               └─────────────────┬───────────────┘
                  └──────────────► mosaic_dualcore_coh_xbar (SWMR L1D) ◄──────────────┘
                                 + mosaic_lockstep_pair (D=2 DCLS Gate)
                                 + mosaic_core_fusion (OS FUSE/SPLIT FSM)
```

- **How True Single-Thread Steering Works in `FS_FUSED_RUN`:**
  1. **Interleaved Collective Fetch:** Slice 0 fetches even `Chimera-DµC`/cache blocks, Slice 1 fetches odd blocks under one shared BPU/FTQ — doubling effective fetch/decode width with **zero** extra decode fanout per slice!
  2. **Dependency-Chain Granule Steering + `XCOPY` Queue:** Instead of scattering adjacent dependent ops across slices, the collective rename assigns **`4–8`-uop dependency chains** locally to Slice 0 or Slice 1, emitting an explicit 1-cycle registered `XCOPY` transfer only for live-out registers (`<12%` of operands) — keeping **100% of intra-slice `EX1→EX1` bypass at full `850–1,000 MHz`!**
  3. **Credit-Backpressured Distributed Commit (`mosaic_distributed_rob`):** Monotonic `drob_seq` tokens commit strictly in program order via explicit handshake acks and cleanly drain/split back to `FS_INDEPENDENT` on traps/IRQs!
- **One Dual-Slice Silicon → Three Runtime-Switchable Hardware Personalities:**
  1. **Split SMP/AMP Mode (`2×W2` MCU or `2×W4`/`2×W8` Server):** 2 independent cores (or **4 hardware threads** with Dynamic 2T SMT per slice!) — `~11–12.4` combined CM/MHz on a `2×W2` MCU pod.
  2. **Fused Single-Thread Burst Mode (`1×W4-Chimera-MCU` or `1×W8`/`1×W16` Server):** Collective single-thread burst (**`~8.0–8.7 CM/MHz`** on `2×W2→W4`, **`~10.5–13.0+ CM/MHz`** on `2×W4→W8` / `2×W8→W16`!).
  3. **Fail-Closed Safety Mode (`MR-S-DCLS` via `mosaic_lockstep_pair`):** The exact same two symmetric slices lock into `D=2` time-diversity Dual-Core Lockstep with pre-effect comparator & fault halt!

### 4.4 `W4-Chimera-MCU` Architectural Options Comparison (Monolithic + SMT vs. Tri-Mode Morphic Pod)

| Axis | **Option A: Monolithic `W4-Chimera-MCU` + Dynamic 2T SMT** | **Option B: Tri-Mode Morphic `2×W2` Pod (`2×W2` / `W4` / `DCLS`)** |
| :--- | :---: | :---: |
| **Est. Post-Wave-14 Logic Area** | **`~520–570 kGE`** + `~96 KiB` SRAM | **`~580–640 kGE`** + `~128 KiB` SRAM (`+12%` logic) |
| **Peak Single-Thread `CM/MHz`** | **`8.6 – 9.4`** *(zero cross-slice hop!)* | **`8.0 – 8.7`** *(~5–8% `XCOPY` hop tax in Fused mode)* |
| **Multi-Thread Throughput (`CM/MHz`)** | **`~12.5 – 14.5`** (`2T` Dynamic SMT) | **`~11.2 – 12.4`** (`2×W2` split) / **`~15–17`** (`2×2T` SMT!) |
| **Hard Real-Time ISR Latency** | **`<6 cycles`** (`PERS_RT_PRIORITY` dedicated Hart 0!) | **`<6–10 cycles`** (dedicated RT Slice 0 / Hart 0!) |
| **Hardware Lockstep (`MR-S-DCLS`)** | External replica required (`2×` chip area) | **Built-in!** (Slice 0 + Slice 1 lock into `D=2` DCLS!) |
| **Recommended Role** | **Primary `MR-MCU-H` Flagship Single-Core MCU** | **Primary `MR-RT-POD` Morphic Automotive/Robotics MCU & Server Pod** |

---

## 5. Complete RVA23-Native MosaicRV Product Spectrum (`MR-MCU` → `MR-X`)

Every tier below uses **pure MosaicRV RVA23-native naming** (`docs/configuration-plan.md` & `docs/scalability-plan.md`), sharing the same verified ISA, **Chimera v2** inline frontend, **Zero-Wait `1RW` SRAM L0/DTCM**, shared `alu`/`muldiv`/`fpu`, **Dynamic 2T SMT**, and **Tri-Mode Morphic Pod**:

| Product Class | MosaicRV Profile | Pipeline Depth & Style | Width / ROB / PRF / LSU | Chimera v2 & Memory Stack | Safety / RT / Fusion / Server Features | Target Logic (`kGE`) + SRAM | Target `CM/MHz` | Target Fmax (`IHP 130nm` / `N45 45nm` / `Adv Node`*) |
| :--- | :--- | :---: | :---: | :--- | :--- | :---: | :---: | :---: |
| **Ultra-Lean Control MCU** *(IoT / Sensor / Bare-Metal)* | **`MR-MCU-1`** *(`W0.5`)* | **5-stage** Ordered In-Order + Forwarding | `1`-wide (`2`-peek Chimera), `0` ROB, `32` RF, `1` LSU | RV64IMAC+Zba/Zbb *(opt RV32IMC)*, Chimera 2-to-1 + `C-LOB`, `16–32K` ITCM/DTCM | **CLIC `10c` shadow-bank IRQ**, pre-computed 16-ent PMP, optional external DCLS | **`~35–55 kGE`** + `32–64K` TCM | **`4.2 – 4.6`** | `220 MHz` / `950 MHz` / `1.8 GHz` |
| **Compact DSP/AI MCU** *(Edge Control + 128b Vector)* | **`MR-MCU-2`** *(`W1`)* | **6-stage** Compact OoO + 1-Lane RVV | `1`-wide (`2`-peek Dual-Dst), `ROB=32`, `PRF=64(4b)`, `1` LSU | `Chimera-DµC` (`128` uop) + `C-LOB`, `16K` L1I/D + `8K` Hybrid L0/DTCM | **CLIC `10c` IRQ**, compact 1-lane `Zve64d` 128b RVV (`~65 kGE`), opt 2T SMT | **`~130–185 kGE`** + `40K` SRAM | **`4.8 – 5.4`** | `210 MHz` / `900 MHz` / `2.0 GHz` |
| **Flagship Super-MCU** *(High-Perf Embedded / Edge AI)* | **`MR-MCU-H`** *(`W4-Chimera-MCU`)* | **7–8 stage** 4-Wide OoO + **Dynamic 2T SMT** | `4`-wide (`8`-peek Dual-Dst), `ROB=64`, `PRF=128–160(8b)`, `2` LSU (`Pair`) | `Chimera-DµC` (`256` uop) + `Pair` + `C-LOB`, `32K` L1I/D + `8–16K` Hybrid L0/DTCM | **Dynamic 2T SMT (`<6c` RT borrow!)**, `1` unified 3-stage FPU, `2` MulDiv, opt 128b RVV (`+85 kGE`) | **`~480–560 kGE`** + `~96K` SRAM | **`8.6 – 9.4`** *(`12.5–14.5` 2T!)* | `200 MHz` / `850 MHz` / `2.4 GHz` |
| **Safety-First Real-Time** *(Deterministic Lockstep / TMR)* | **`MR-S-DCLS` / `MR-S-TMR`** *(`W1` / `W2`)* | **6–7 stage** Ordered / Bounded-WCET | `1`–`2`-wide (`2`–`4`-peek), `ROB=32–64`, `PRF=64–96`, `1–2` LSU | Locked `Chimera-DµC` (`mode_key=0` frozen) + **Protected ECC `64K+64K` ITCM/DTCM** | **`mosaic_lockstep_pair` (`D=2` DCLS / TMR)**, **SECDED ECC**, `H`-ext Hypervisor, `10c` FIQ, independent fault ctrl | **`~230–280 kGE`** *(×2 DCLS)* + `128K` ECC | **`5.5 – 6.2`** *(W2)* | `210 MHz` / `900 MHz` / `2.2 GHz` |
| **Morphic RT/MCU Pod** *(3-in-1 Split / Fused / Lockstep)* | **`MR-RT4-POD`** *(`2×W2 ↔ W4`)* | **7–8 stage** Dual-Slice Morphic Pod | `2×` (`2`-wide, `ROB=64`, `2`-ALU, `1`-LSU) → **`4`-wide Fused** | Shared `Chimera-DµC`, `32K` L1 ECC/slice + `16K` Hybrid L0/DTCM + `256K` L2 ECC | **Tri-Mode: Split `2×W2` (`4T` SMT) / Fused `W4` Burst / `D=2` DCLS**, SECDED ECC, `H`-ext + `S`-mode MMU/MPU | **`~580–640 kGE`** + `~384K` ECC | **`8.0 – 8.7`** *(Fused)* / **`11.2–12.4`** *(Split)* | `190 MHz` / `850 MHz` / `2.5 GHz` |
| **Efficiency App Core** *(Compact Full-RVA23 Linux)* | **`MR-EDGE`** *(`W2-Eff`)* | **8-stage** High-Eff 2-Wide RVA23 | `2`-wide (`4`-peek Dual-Dst), `ROB=128`, `PRF=160(8b)`, `2` LSU | `Chimera-DµC` (`256` uop), `32K` L1I/D + `8K` L0 + `256K` L2 | Full **RVA23S64** + `Sv39/48/57` + `H`-ext + 1-lane 128b pipelined RVV | **`~310–380 kGE`** + `~320K` SRAM | **`5.6 – 6.2`** | `200 MHz` / `950 MHz` / `2.6 GHz` |
| **Balanced Research / Mid Perf** *(L-Island + T-Tile)* | **`MR-B4`** *(`W4`)* | **8–9 stage** 4-Wide Balanced RVA23 | `4`-wide (`6`-peek), `ROB=128`, `PRF=192(8b)`, `2` LSU | `Chimera-DµC` (`512` uop), `32/64K` L1 + `16K` L0 + `512K` L2 | Full RVA23 + **2×128b Pipelined VPU (`VLEN=256`)** + Dynamic 2T SMT | **`~650–800 kGE`** + `~640K` SRAM | **`8.8 – 9.6`** | `185 MHz` / `900 MHz` / `2.8 GHz` |
| **Mainstream Server Core** *(Matched Open-RV Anchor)* | **`MR-K`** *(`W6`)* | **9–10 stage** 6-Wide Server RVA23 | `6`-wide (`8`-peek), `ROB=256`, `PRF=320(16b)`, `3` LSU | `Chimera-DµC` (`1.5K` uop) + Move-Elim + Store-Set, `64K` L1I/D + `16K` L0 + `1M` L2 | Full RVA23 + **2×128b Pipelined VPU** + Dynamic 2T SMT + Coherent Mesh | **`~1.1–1.4M GE`** + `~1.1 MiB` SRAM | **`9.5 – 10.4`** | `—` / `900 MHz` / `3.2 GHz` *(5nm)* |
| **Flagship Server / HPC SoC Core** *(Morphic Core Fusion)* | **`MR-S8` / `MR-S10`** *(`W8` / `W10`)* | **10–12 stage** 8–10W Server + **`2×` Fusion** | `8`–`10`-wide (`12`-peek), `ROB=384–512`, `PRF=384–576(16b)`, `3`–`4` LSU | `Chimera-DµC` (`2K`–`4K` uop) + `Pair` + Move-Elim + Spec-Load-WU + Store-Set, `64K` L1 + `16K` L0 + `1–2M` L2 | Full RVA23 + **2×256b / 4×128b Pipelined VPU**, **Live `2×W8` (`16`-wide!) Core Fusion**, **Dynamic 2T SMT**, Coherent Mesh + RAS/ECC/PMU | **`~1.8–2.6M GE`** + `~2.2 MiB` SRAM | **`10.5 – 12.0+`** *(`13+` fused!)* | `—` / `850–1,000 MHz` / **`3.4–4.0 GHz`** *(3nm/5nm)* |
| **Explicit-SIMT Beast** *(`docs/configuration-plan.md` §10)* | **`MR-X`** | **10–12 stage** 8W CPU + `8×` T-Tiles (`64` 32b lanes) | `8`-wide CPU (`ROB=256`) + `64` resident warps (`32`T/warp) | `128K/256K` L1 + `2 MiB` L2 + `512 KiB` workgroup SRAM + `256 KiB` SIMT/RVV RF | Dual-domain CPU + Versioned Explicit-SIMT ABI (`VLEN=512`), `64` MSHRs | High-budget ASIC/HPC SoC | `10.5+` CPU + `64` FP32 FMA/cyc | `—` / `—` / `2.5–3.5 GHz` *(3nm/5nm)* |

*\*Advanced-node frequencies (`7nm`/`5nm`/`3nm`) are analytical `22–26 FO4` projections per `docs/validation-plan.md` §10.3; `130nm` and `45nm` targets are directly verified by OpenROAD P&R at every wave gate.*

---

## 6. Sequenced Wave 13 → Wave 16 Execution Plan & Acceptance Gates

Every sub-wave must pass: (1) full `7/7` static gate (`p0`–`p3` Verilator lint + `slang-tidy` + `check-docs`/`check-records` + `docs/` untouched), (2) full unit + mutant + `sby` formal proofs, (3) `102/102` Spike-golden (`ZERO QEMU`) sweeps, AND (4) real OpenROAD P&R (`Nangate45` & `Sky130HD`) verifying paired `F_new/F_B0 ≥ 0.90` & `A_new/A_B0 ≤ 1.25` (`docs/configuration-plan.md` §5.4).

### Wave 13 — Silicon Bloat Elimination, Datapath Sharing & `8`-Stage Pipeline Closure
- **Wave 13A (Zero-Risk Structural Pruning, `0%` IPC loss):** `MOSAIC_VEC_ENABLE` profile gate + static `mosaic_vec_alu` loop bounds (**Defect #1**); delete serial `mosaic_rename` journal-unwind loop (**#5** → `rename` `51 → 650+ MHz` N45); gate `stash_value_q` & remove `1,244` `$mod` dividers in `wb_arbiter`/`dispatch` (**#10, #4b**); pre-compute `mosaic_pmp` bounds (**#12**); bank-local `mosaic_prf` reads (**#8**); remove duplicate `u_fetch` predictor & bulk reset loops (**#13**). *Exit Gate: `W4-MCU` `12.6M → ~4.8M GE`, `0%` IPC regression.*
- **Wave 13B (LSU, Cache & ROB Silicon Realism):** Word-aligned `pa[63:3]` + 8-bit byte-mask `mosaic_load_queue` & `mosaic_store_queue` (**#3**, `-1,660 kGE`); 1D per-way `1RW` SRAM `mosaic_cache_bank` (**#9**); slim `disp_ent_t` + 8-ent constant table in `mosaic_dispatch` (**#4**); FTQ-indexed PC in `mosaic_rob` (**#11**). *Exit Gate: `W4-MCU` `~4.8M → ~1.5M GE` (excl. L0), `100%` L1I/L1D `1RW` SRAM closure.*
- **Wave 13C (Datapath Sharing, Split Tag-Only IQ & `8`-Stage Pipeline Split):** Unified 3-stage FMA `mosaic_fpu` (**#7**, `-505 kGE`); shared 1-adder/1-shifter/tree-`cpop` `mosaic_alu` (`11.5 → 3.5 kGE`) & `64×16` Booth-CSA `mosaic_muldiv` (`33.5 → 12 kGE`, **#14**); **Split Tag-Only IQ (`INT-IQ` / `MEM-IQ` / `FP-IQ`) + Post-Issue `RF`** (**#6**) + `F1/F2` & `EX1/EX2` (`u_alu_fus` ALU2 in `EX2`) split. *Exit Gate: Full `W4-MCU` post-route Fmax **`≥800 MHz` (`N45`) / `≥145 MHz` (`Sky130HD`)**!*

### Wave 14 — Zero-Wait `1RW` SRAM Tile-L0 & Inline **Chimera v2** Frontend *(Core Innovation Wave!)*
- **Wave 14A (Zero-Wait `1RW` SRAM Tile-L0 + Hybrid DTCM):** Replace `mosaic_tile_l0` (`1,949 kGE` FFs!) and `RD=74` CAM with **4–8 × `2 KiB` `1RW` sync SRAM sub-banks + 4-way tag SRAM + `RF→EX1` fast 12-bit index + `L0-µTag` way-predictor + `ml0_tcm_cfg` hard-DTCM partition** (`-1,910 kGE`, `1–2c` load-to-use, `4/4` `sby` formal security proof preserved!).
- **Wave 14B (Chimera v2 Inline `Chimera-DµC` + `SRAM-LUT/CAM` + `Native Uop Emitter` + `C-LOB`):**
  - Compress `mosaic_chimera_cbc` tag compare from **`188b → ~40b`** (`va_pc` tag + `mode_key[3:0]` + `ctx_epoch[3:0]` + 16-entry `cbc_pg_tbl` shadow page table for `I13/I15` SMC invalidation) and expand capacity **`32 → 128–256` entries** (`4–8 KiB` `1RW` SRAM, `~45–55 kGE` logic, `F2` clock-gated on hit, `F1+F2 → 1c`!).
  - Replace pure 32-entry Masked-CAM with **2-Tier `256–1,024`-entry `1RW` SRAM Primary-Opcode LUT** (pack-configured `{op_shift, op_mask}`, strict `R01`) + **`16–32` Masked-CAM overflow** + `256`-entry SRAM `ParseVM` (`I16` watchdog).
  - Refactor `mosaic_chimera_microvm` into **`mosaic_chimera_emitter`** emitting `2–4` native `uop_t`/cycle directly into `Chimera-DµC` / `mosaic_rename` (deleting duplicate Int/FP/Vec RF + FPU `-600+ kGE`, keeping renamed `aux6` LUT, transient PRF `TempSSA`, and ROB/SQ-native AtomicMacro `I04–I06`), lifting translated hot-code CPI from **`14.2–22.0 → ~0.5–1.5`** while keeping **default RVA23 (`mode_key == 0`) 100% hardwired zero-overhead**! Re-prove all `I04–I16` invariants via `sby`/`abc pdr` + negative-control mutants.
- **Wave 14C (Rename Move-Elimination + 128-Bit Pair/Post-Inc Fusion + Speculative Load Wakeup + Store-Set MDP):** True RAT move/zero-idiom elimination, `FUS_LD_PAIR`/`FUS_ST_PAIR` & `FUS_LDST_POSTINC` (`Patterns 20–21`), `EX1` speculative load wakeup + selective replay queue, and 256-entry Store-Set MDP. *Exit Gate: `W4-Chimera-MCU` **`8.8–9.4 CM/MHz`** @ **`~480–540 kGE`** & **`850+ MHz` (`N45`)**; `W10` **`10.2–11.0+ CM/MHz`**!*

### Wave 15 — Native Dynamic 2T SMT, Tri-Mode Morphic Pod & Embedded/Safety Family (`MR-MCU-1` → `MR-RT4-POD`)
- **Wave 15A (Shared-Pipeline Dynamic 2T SMT Inside `mosaic_core.sv`):** Add `harts = 1 | 2` axis (`2×` Arch/Spec RAT + CSR/CLIC + `hart_id` tags on shared ROB/IQ/PRF/L0/`DµC`) governed by `mosaic_personality_ctrl` (`PERS_SOLO_BURST`, **`PERS_RT_PRIORITY` `<6c` RT preemption**, `PERS_SMT_BAL`, `PERS_VEC_COHORT`) — proving `+18%` area overhead and `1.45×–1.65×` 2T throughput on **`W4-Chimera-MCU`**!
- **Wave 15B (Tri-Mode Morphic Pod `mosaic_morphic_pod` + Safety/RT Closure):** Upgrade `mosaic_fused_dualcore` with real interleaved `DµC` fetch, dependency-chain granule steering + `XCOPY` queue, and credit-backpressured `DROB` commit; unify with `mosaic_lockstep_pair` (`D=2` DCLS + SECDED SRAM ECC + pre-effect comparator + fault injection) and add `10c` shadow-bank CLIC IRQ + lean `MR-MCU-1` (`~35–55 kGE`) & 1-lane 128b RVV `MR-MCU-2` (`~130–185 kGE`).
- **Wave 15C (Embedded/RT/Morphic Full Verification & P&R):** Spike `-p2` live Split/Fused/DCLS mode-switch + fault-injection + interrupt-latency + OpenROAD P&R across `MR-MCU-1`, `MR-MCU-2`, `MR-MCU-H` (2T SMT), `MR-S-DCLS`, and `MR-RT4-POD`.

### Wave 16 — Server SoC Core Closure (`MR-K`, `MR-S8`, `MR-S10` & `MR-X` Prep)
- **Wave 16A (10–12 Stage Server Pipeline, 3–4 LSUs & Shared Pipelined VPU):** Deepen `W6`/`W8`/`W10` to `10–12` stages (`IS1/IS2` speculative select, `2K–4K` `Chimera-DµC`), wire 3rd/4th scalar LSU pipes (`2–3` LD + `1–2` ST), and replace serial `vec_pool` with a **shared pipelined `256b–512b` VPU** built from Wave 13C unified 3-stage FMA lanes (`10×` smaller, `2.5×–3.5×` higher `fp_vec`/`general_stress` IPC!).
- **Wave 16B (Private `L2` + Coherent Mesh + `2×W8` / `2×W10` Server Core Fusion + RAS/PMU):** Add private **`512 KiB–2 MiB` ECC L2** + L2 spatial/stride prefetcher + coherent directory fabric bridging **`2×W8` (`16`-wide!) / `2×W10` (`20`-wide!) Live Core Fusion** + Dynamic 2T SMT + Top-Down PMU & RAS error reporting.
- **Wave 16C (Server SoC Verification & Matched Comparative Study):** Full Spike `-p2`/`-p4` coherence + Core Fusion + SMT + RVV verification (`MR-S10` target **`10.5–12.0+ CM/MHz`**, **`2.5+ IPC`** `general_stress`, **`2.0+ IPC`** `fp_vec_bench`) + matched `MR-K` (`W6`) open-RISC-V baseline table (`docs/scalability-plan.md` §4) + OpenROAD macro-hierarchical P&R on `Nangate45`.
