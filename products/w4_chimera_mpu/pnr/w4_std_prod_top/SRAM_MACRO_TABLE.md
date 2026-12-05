# MosaicRV `W4_STD_PROD` Hard-SRAM Macro Mapping Table

Grounded directly in host Yosys `read_slang` (`--keep-hierarchy --no-implicit-memories`, `opt_dff` + `memory_dff` + `memory_collect`, `workers=1`) on `w4_chimera_mpu_top` (`SKU=W4_STD_PROD`, `ENABLE_PG16K=1`, `PMM_PMLEN16_EN=1`, `ENABLE_CHIMERA_VM_FETCH=1`) and `mosaic_l2_bank`.

> **First-Silicon Tapeout Process Target (Dec 5-11 Strategic Pivot):**
> - **Primary Full-Function Tapeout PDK:** **`ICsprout55 v2`** (`55nm` open-source MPW, `openecos-projects/icsprout55-pdk @ v2-2026.10.28-r1`, 9-track, 1.2V core / 2.5V IO, official **`256x128`** & **`128x64`** hard SRAM macros).
> - **IHP SG13G2 (130nm):** Retained strictly for existing 41/41 Wave 22 macros & small iso-comparisons ONLY (no second full-flagship 130nm tapeout).

> **Radical Honesty Notice (RTL Wrapper vs Behavioral `$mem_v2` vs FF-Inferred Arrays):**
> - **Explicit `mosaic_sram_1rw` wrapper today:** ONLY `mosaic_l2_bank` data sub-banks (`8x mosaic_sram_1rw` with Hamming(72,64) SECDED + MBIST + ICG).
> - **Behavioral synchronous `$mem_v2` arrays today (`88` arrays = `150.97 KiB` in `w4_chimera_mpu_top`):** L1I Data (`64 KiB`), L1I Tag (`6.25 KiB`), L1D Data (`64 KiB`), L1D Tag (`6.25 KiB`), Chimera v2.5 ParseVM/Emitter (`10.47 KiB`), plus `mosaic_l2_bank` `tag_meta_mem_q`. These infer `RAMB36E2`/`RAMB18E2`/`URAM288` on UltraScale+ FPGAs and map directly to `ICsprout55 v2` `256x128` / `128x64` hard SRAMs via mechanical wrapper swap.
> - **Behavioral FF / LUTRAM bloat today (NOT hidden!):**
>   1. `fe_lbuf` (`mosaic_core.sv:5722`, 4x `64x564b` = `17.625 KiB`) lacks `(* ram_style="block" *)` and explicit `mosaic_sram_1rw` -> infers **`144,384` FFs** under `--no-implicit-memories`!
>   2. `mosaic_predictor` defaults to `SYNC_PRED_SRAM=0` (0-cycle combinational query, `RD_CLK_ENABLE=0`) -> BPU/BTB/TAGE/SC/ITTAGE (`28.5 KiB`) infer LUTRAM/FFs on FPGA & FFs in ASIC until `SYNC_PRED_SRAM=1` is enabled.
>   3. `mosaic_chimera_uop_cache` (`13.91 KiB`) & `mosaic_chimera_cbc` (`5.31 KiB`) default to `SYNC_UOC_RD=0` (`RD_CLK_ENABLE=0`) -> FFs/LUTRAM until switched to synchronous read.
>   4. `u_itlb` and `u_dtlb` (`mosaic_tlb.sv`) are currently flat 64-entry (16x4) FF-CAMs with ZERO SRAM arrays (`14,395` FFs each = `28,790` FFs combined); `L2-STLB` below is explicitly marked as a **Wave 25 target**.
>   5. `Tile-L0` (`mosaic_tile_l0_bank`) is **PRUNED (`0` instances)** in `W4_STD_PROD` because `GENERATE_UNCONV=0`.
>   6. Multi-ported OoO structures (`mosaic_rob`, `mosaic_prf`, `mosaic_vrf`, `mosaic_iq`, `mosaic_load_queue`, `mosaic_store_queue`, `mosaic_rename`) legitimately live in standard-cell FFs / register files.

## Complete Macro Enumeration (ICsprout55 v2 Primary + SG13G2 / N45 / Foundry)

| Subsystem | Macro Name | Cnt | Depth x Width | KiB | Ports | Lat | Current RTL Status | **ICsprout55 v2 (55nm Primary: `256x128` & `128x64`)** | IHP SG13G2 (`RM_IHPSG13_1P_*`, iso-compare) | Nangate45 View | Foundry Lib View (28/12/5nm) |
|---|---|---:|---|---:|---|---|---|---|---|---|---|
| L1I Cache Data (64 KiB) | `sram_l1i_data_256x128_1rw` | 16 | 256 x 128b (4 ways x 4x 128b slices = 4x 256x512b = 64 KiB; 1:1 native match to ICsprout55 v2 256x128!) | 64.00 | 1RW | 1 cycle | behavioral_sync_mem_v2 (4x 256x512b sync 1RW `RD_CLK_ENABLE=1`; NOT explicit mosaic_sram_1rw; maps to BRAM36/URAM on FPGA) | 16x `ics55_ecos_sram_256x128_m4` (567.6x58.5 um, ~0.532 mm^2 bare; 4 ways x 4x 128b, ZERO depth waste!) | 32x RM_IHPSG13_1P_256x64_c2_bm_bist (iso-compare only) | 16x fakeram45_256x128 or 32x fakeram45_256x64 (1RW) | 16x 256x128 1RW HS-SRAM + SECDED (`w4_sram_1rw_foundry_ecc`) |
| L1I Cache Tag (256 sets x 4 ways) | `sram_l1i_tag_256x50_1rw` | 4 | 256 x 50b (4 ways; packs cleanly as 4x 256x64 or 2x 256x128) | 6.25 | 1RW | 1 cycle | behavioral_sync_mem_v2 (4x 256x50b sync 1RW `RD_CLK_ENABLE=1`; valid/LRU in resettable FFs) | 4x `ics55_ecos_sram_256x64_m4_ww` (exact 256-deep + 14b parity/spare) or 2x `ics55_ecos_sram_256x128_m4` (2-way packed) | 4x RM_IHPSG13_1P_256x64_c2_bm_bist (14b unused/parity) | 4x fakeram45_256x64 (1RW) | 4x 256x56 1RW tag compiler macro (50b tag + parity) |
| L1D Cache Data (64 KiB, Dual-Bank) | `sram_l1d_data_128x64_1rw` | 64 | 128 x 64b (2 banks x 4 ways x 8x 64b sub-banks; 1:1 native match to `ics55_ecos_sram_128x64_m4_vt2`!) | 64.00 | 1RW (byte-WE) | 1 cycle | behavioral_sync_mem_v2 (64x 128x64b sync 1RW `RD_CLK_ENABLE=1`; NOT explicit mosaic_sram_1rw) | 64x `ics55_ecos_sram_128x64_m4_vt2` (298.8x42.5 um, ~0.813 mm^2 bare; exact 1:1 bank/way/word match!) | 64x RM_IHPSG13_1P_256x64_c2_bm_bist (1/2 depth) or 32x RM_IHPSG13_1P_256x64_c2_bm_bist | 64x fakeram45_128x64 (or 16x fakeram45_256x128) | 32x 128x128 or 64x 128x64 1RW byte-mask SRAM + SECDED |
| L1D Cache Tag (2x 128 sets x 4 ways) | `sram_l1d_tag_128x50_1rw` | 8 | 128 x 50b (2 banks x 4 ways; 1:1 native match to `ics55_ecos_sram_128x64_m4_vt2` w/ 14b ECC/spare) | 6.25 | 1RW | 1 cycle | behavioral_sync_mem_v2 (8x 128x50b sync 1RW `RD_CLK_ENABLE=1`; valid/dirty/LRU in resettable FFs) | 8x `ics55_ecos_sram_128x64_m4_vt2` (exact 128-deep match, 14b SECDED/spare per entry!) | 8x RM_IHPSG13_1P_256x64_c2_bm_bist (1/2 depth) | 8x fakeram45_128x64 (1RW) | 8x 128x56 1RW tag SRAM (50b tag + SECDED) |
| Frontend Line Buffer SRAM (`fe_lbuf`, W4_STD_PROD) | `sram_fe_lbuf_64x564_1rw` | 4 | 64 x 564b ({52b tag, 512b line}; 2 banks x 2 ways -> exact 64x128 tiling!) | 17.62 | 1RW | 1 cycle | UNANNOTATED BEHAVIORAL ARRAY (missing `(* ram_style="block" *)` & `mosaic_sram_1rw` -> infers 144,384 FFs under `--no-implicit-memories`! Plus 4-line 2,048-FF L0) | 16x `ics55_ecos_sram_64x128_m4` (line data) + 4x `ics55_ecos_sram_64x64_m4_ww` (52b tag) — exact 64-deep match, eliminates 144,384 FFs! | 36x RM_IHPSG13_1P_64x64_c2_bm_bist (or 18x 256x64 banked) | 36x fakeram45_64x64 (or 18x fakeram45_128x64) | 8x 64x288 1RW wide-fetch RF-SRAM compiler macro |
| BPU Bimodal + BTB (2-Way) + TAGE (6-Table) + SC + ITTAGE | `sram_bpu_btb_tage_suite` | 19 | 1x 128x24 Bimodal + 2x 128x115 BTB + 6x 256x68 TAGE + 3x 64x28 SC + 6x ITT tag/tgt + 1x 64x25 LP | 28.50 | 1R1W (1RW w/ bank-interleaving when SYNC_PRED_SRAM=1) | 0 cycle (current RTL) / 1 cycle (SYNC_PRED_SRAM=1) | CURRENT RTL WARNING: `SYNC_PRED_SRAM=0` (0-cycle combinational query, `RD_CLK_ENABLE=0`) -> infers 192,479 FFs (2,714.56 kGE) in ASIC & LUTRAM/FFs on FPGA! Enable `SYNC_PRED_SRAM=1` for 1RW/1R1W hard SRAM. | Requires `SYNC_PRED_SRAM=1`: 8x `ics55_ecos_sram_256x128_m4` (6x TAGE + 2x BTB) + 4x `ics55_ecos_sram_128x32_m4_ww` / `256x64_m4_ww` (Bimodal/SC/ITT/LP) | Requires SYNC_PRED_SRAM=1: 12x RM_IHPSG13_1P_256x64 + 7x RM_IHPSG13_1P_64x64 | 19x OpenRAM 1R1W / FakeRAM45 128x64 & 256x64 | Foundry 1R1W two-port RF-SRAM compiler (high-speed F0->F1) |
| Tile-L0 Locality Cache (PRUNED in W4_STD_PROD: GENERATE_UNCONV=0) | `sram_tile_l0_64x512_1rw (opt)` | 0 | 0 in W4_STD_PROD (4x 64x512b Data + 4x 32x180b Tag if GENERATE_UNCONV=1) | 0.00 | 1RW | 1 cycle | PRUNED (0 KiB instantiated in W4_STD_PROD; 16 KiB data + 2.8 KiB tag when enabled in W4_STD) | 0 in W4_STD_PROD (when enabled: 16x `ics55_ecos_sram_64x128_m4`, ~0.314 mm^2 bare) | 0 in W4_STD_PROD | 0 in W4_STD_PROD | 0 in W4_STD_PROD |
| Chimera v2.5 ParseVM + Emitter + U-op Cache (`ENABLE_CHIMERA_VM_FETCH=1`) | `sram_chimera_v25_suite` | 14 | 7x sync ParseVM/Emitter (10.47 KiB) + 5x UOC hdr/lane + 1x CBC pay + 4x UOC tag | 29.70 | 1RW | 1 cycle (ParseVM/Emitter); 0c->1c (UOC w/ SYNC_UOC_RD=1) | MIXED: ParseVM/Emitter `lut_desc`/`prog`/`tpl_mem_cmp` are sync 1RW (`10.47 KiB`, `RD_CLK_ENABLE=1`); UOC (`13.91 KiB`, 124,712 FFs) & CBC (`5.31 KiB`, 51,706 FFs) currently async (`RD_CLK_ENABLE=0`) -> FFs/LUTRAM unless `SYNC_UOC_RD=1`! | 4x `ics55_ecos_sram_256x128_m4` (sync ParseVM/Emitter) + 6x `ics55_ecos_sram_256x64_m4_ww` / `32x128_m4_vt2` once `SYNC_UOC_RD=1` | 14x RM_IHPSG13_1P_256x64_c2_bm_bist (once SYNC_UOC_RD=1) | 14x fakeram45_256x64 (1RW) | 10x 256x64 / 256x128 1RW compiler macros |
| MoXOR-L2 Data Bank (Per 256 KiB Bank; 4-Bank Cluster = 1 MiB Payload / ~2 MiB Effective) | `mosaic_sram_1rw_l2_data_512x72` | 8 | 8x (NUM_SETS*DATA_WAYS) x 72b per bank (512x72 = 36 KiB/sub-bank = 288 KiB raw / 256 KiB payload per bank; 64-set small config = 8x 128x72 = 9 KiB) | 288.00 | 1RW (ICG way-gated + MBIST collar) | 1 cycle (S3 phased) | EXPLICIT `mosaic_sram_1rw` WRAPPER (8x 64b+8b SECDED = 72b word sub-banks; `DATA_PACK_WAY_INTO_ADDR` mode 0/1) | For 256 KiB bank: 8x `ics55_ecos_sram_512x64_m4` (data) + 1x `ics55_ecos_sram_512x64_m4` (8x8b SECDED slice!) OR 16x `ics55_ecos_sram_256x128_m4`; for 64 KiB MPW slice: 4x `256x128_m4` + 1x `128x64_m4_vt2` ECC | 8x (RM_IHPSG13_1P_512x64_c2_bm_bist + 8b ECC slice) per 256 KiB bank | 8x fakeram45_512x72 (or 8x fakeram45_512x64 + ECC) | 8x 512x72 1RW HD-SRAM with native SECDED + MBIST (`w4_sram_1rw_foundry_ecc`) |
| MoXOR-L2 Tag & Metadata Bank (Per Bank) | `sram_l2_tag_meta_1024x56_1rw` | 1 | 1x (NUM_SETS*TAG_WAYS) x ~56b per bank (1024x56 for 256-set 4-way bank; 256x50 for 64-set bank) | 7.00 | 1RW | 1 cycle (S1 phased) | behavioral_sync_mem_v2 (1D reset-free array `NUM_SETS*TAG_WAYS x TAG_META_W`; valid/dom in FFs) | 2x `ics55_ecos_sram_512x64_m4` (or 2x `ics55_ecos_sram_256x128_m4` 4-way banked); 1x `ics55_ecos_sram_256x64_m4_ww` for 64-set MPW slice | 1x RM_IHPSG13_1P_1024x64_c2_bm_bist per bank | 1x fakeram45_1024x64 (1RW) | 1x 1024x64 1RW tag SRAM + parity per bank |
| L2-STLB (512-Entry 4-Way Shared TLB — WAVE 25 TARGET) | `sram_l2_stlb_128x128_1rw (Wave 25)` | 4 | 4 ways x 128 sets x 128b packed {vpn[37:0], asid[15:0], vmid[13:0], ppn[43:0], perms/pbmt/lvl/pmp[15:0]} | 8.00 | 1RW | 1 cycle (2-cycle L2-STLB hit) | WAVE 25 ARCHITECTURAL TARGET (NOT YET SRAM IN CURRENT RTL — current RTL FF bloat explicitly preserved in synthesis census!) | 2x `ics55_ecos_sram_256x128_m4` (or 8x `ics55_ecos_sram_128x64_m4_vt2` parallel 4-way lookup) | 8x RM_IHPSG13_1P_256x64_c2_bm_bist (1/2 depth; 2x 64b per 128b way) | 8x fakeram45_128x64 (1RW) | 4x 128x128 1RW HS-SRAM (eliminates ~24k+ FF-CAM FFs across u_itlb + u_dtlb) |

## Measured Host Yosys `$mem_v2` Audit (`w4_chimera_mpu_top`, `W4_STD_PROD`)

Total `$mem_v2` cells discovered before `memory_map`: **237** in `w4_chimera_mpu_top` and **40** in `mosaic_l2_bank`.

| Module | Cell (`MEMID`) | Depth x Width | Total KiB | RD / WR Ports | Sync Read (`RD_CLK_ENABLE`) | Explicit `mosaic_sram_1rw`? |
|---|---|---|---:|---|---|---|
| `mosaic_mshr` | `\\g_way[0].way_data_q` (x1) | `256 x 512` | 16.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_mshr` | `\\g_way[1].way_data_q` (x1) | `256 x 512` | 16.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_mshr` | `\\g_way[2].way_data_q` (x1) | `256 x 512` | 16.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_mshr` | `\\g_way[3].way_data_q` (x1) | `256 x 512` | 16.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_chimera_cbc` | `\\pay_mem_q` (x1) | `128 x 340` | 5.31 | 1R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_sram_1rw` | `\\g_way_gated_sram.g_way[0].way_mem_q` (x8) | `64 x 72` | 4.50 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | YES |
| `mosaic_sram_1rw` | `\\g_way_gated_sram.g_way[1].way_mem_q` (x8) | `64 x 72` | 4.50 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | YES |
| `mosaic_chimera_uop_cache` | `\\hdr_mem_q` (x1) | `256 x 97` | 3.03 | 1R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_chimera_uop_cache` | `\\lane0_mem_q` (x1) | `256 x 87` | 2.72 | 1R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_chimera_uop_cache` | `\\lane1_mem_q` (x1) | `256 x 87` | 2.72 | 1R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_chimera_uop_cache` | `\\lane2_mem_q` (x1) | `256 x 87` | 2.72 | 1R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_chimera_uop_cache` | `\\lane3_mem_q` (x1) | `256 x 87` | 2.72 | 1R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_predictor` | `\\g_wide_tage.g_wt_async.g_wt_bank[1].bank_mem_q` (x1) | `256 x 68` | 2.12 | 3R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_predictor` | `\\g_wide_tage.g_wt_async.g_wt_bank[2].bank_mem_q` (x1) | `256 x 68` | 2.12 | 3R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_predictor` | `\\g_wide_tage.g_wt_async.g_wt_bank[3].bank_mem_q` (x1) | `256 x 68` | 2.12 | 3R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_predictor` | `\\g_wide_tage.g_wt_async.g_wt_bank[4].bank_mem_q` (x1) | `256 x 68` | 2.12 | 3R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_predictor` | `\\g_wide_tage.g_wt_async.g_wt_bank[5].bank_mem_q` (x1) | `256 x 68` | 2.12 | 3R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_predictor` | `\\g_wide_tage.g_wt_async.g_wt_bank[6].bank_mem_q` (x1) | `256 x 68` | 2.12 | 3R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[0].g_word[0].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[0].g_word[1].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[0].g_word[2].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[0].g_word[3].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[0].g_word[4].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[0].g_word[5].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[0].g_word[6].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[0].g_word[7].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[1].g_word[0].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[1].g_word[1].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[1].g_word[2].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[1].g_word[3].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[1].g_word[4].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[1].g_word[5].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[1].g_word[6].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[1].g_word[7].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[2].g_word[0].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[2].g_word[1].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[2].g_word[2].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[2].g_word[3].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[2].g_word[4].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[2].g_word[5].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[2].g_word[6].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[2].g_word[7].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[3].g_word[0].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[3].g_word[1].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[3].g_word[2].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[3].g_word[3].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[3].g_word[4].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[3].g_word[5].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[3].g_word[6].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[3].g_word[7].word_data_q` (x2) | `128 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_chimera_parsevm` | `\\lut_desc_mem_q` (x1) | `256 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_chimera_parsevm` | `\\prog_mem_q` (x1) | `256 x 64` | 2.00 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_mshr` | `\\g_way[0].g_sync_tag_sram.way_tag_q` (x1) | `256 x 50` | 1.56 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_mshr` | `\\g_way[1].g_sync_tag_sram.way_tag_q` (x1) | `256 x 50` | 1.56 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_mshr` | `\\g_way[2].g_sync_tag_sram.way_tag_q` (x1) | `256 x 50` | 1.56 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_mshr` | `\\g_way[3].g_sync_tag_sram.way_tag_q` (x1) | `256 x 50` | 1.56 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[0].way_tag_q` (x2) | `128 x 50` | 1.56 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[1].way_tag_q` (x2) | `128 x 50` | 1.56 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[2].way_tag_q` (x2) | `128 x 50` | 1.56 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_cache_bank` | `\\g_way[3].way_tag_q` (x2) | `128 x 50` | 1.56 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_l2_bank` | `\\tag_meta_mem_q` (x1) | `256 x 50` | 1.56 | 4R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_chimera_emitter` | `\\g_tpl_bank[0].g_tpl_xor_cmp37.tpl_mem_cmp_q` (x1) | `256 x 37` | 1.16 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_chimera_emitter` | `\\g_tpl_bank[1].g_tpl_xor_cmp37.tpl_mem_cmp_q` (x1) | `256 x 37` | 1.16 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_chimera_emitter` | `\\g_tpl_bank[2].g_tpl_xor_cmp37.tpl_mem_cmp_q` (x1) | `256 x 37` | 1.16 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_chimera_emitter` | `\\g_tpl_bank[3].g_tpl_xor_cmp37.tpl_mem_cmp_q` (x1) | `256 x 37` | 1.16 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_chimera_parsevm` | `\\g_lut_imm_pal4.lut_imm_cmp_mem_q` (x1) | `256 x 36` | 1.12 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_chimera_parsevm` | `\\lut_meta_mem_q` (x1) | `256 x 23` | 0.72 | 1R / 1W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_chimera_v2_fe` | `\\cstack_mem_q` (x1) | `32 x 137` | 0.54 | 1R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_predictor` | `\\g_wide_tage.g_wt_async.itt_tag0` (x1) | `64 x 68` | 0.53 | 2R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_l2_xor_comp` | `\\t512_val_q` (x1) | `4 x 1024` | 0.50 | 16R / 20W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_predictor` | `\\g_bpu_scrub.g_bpu_pack8.g_bpu_pack8_async.bpu_mem_q` (x1) | `128 x 24` | 0.38 | 3R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_chimera_cbc` | `\\g_way_tag[0].tag_mem_q` (x1) | `64 x 46` | 0.36 | 1R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_chimera_cbc` | `\\g_way_tag[1].tag_mem_q` (x1) | `64 x 46` | 0.36 | 1R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_predictor` | `\\g_wide_tage.g_wt_async.itt_tag1` (x1) | `64 x 36` | 0.28 | 2R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_predictor` | `\\g_wide_tage.g_wt_async.itt_tag2` (x1) | `64 x 36` | 0.28 | 2R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_chimera_uop_cache` | `\\cframe_mem_q` (x1) | `32 x 69` | 0.27 | 1R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$2` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$6` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$10` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$14` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$18` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$22` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$26` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$30` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$34` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$38` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$42` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$46` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$50` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$54` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$58` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$62` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$66` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$70` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$74` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$78` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$82` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$86` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$90` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$94` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$98` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$102` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$106` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$110` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$114` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$118` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$122` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$126` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$130` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$134` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$138` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$142` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$146` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$150` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$154` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$158` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$162` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$166` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$170` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$174` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$178` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$182` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$186` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$190` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$194` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$198` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$202` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$206` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$210` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$214` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$218` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$222` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$226` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$230` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$234` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$238` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$242` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$246` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$250` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$254` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$258` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$262` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$266` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$270` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$278` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$282` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$286` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$290` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$298` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$302` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$306` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$310` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$314` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$318` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$322` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$326` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$330` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$334` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$338` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$342` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$346` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$350` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$354` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$358` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$362` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$366` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$370` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$374` (x1) | `256 x 8` | 0.25 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_chimera_parsevm` | `\\cam_desc_mem_q` (x1) | `32 x 64` | 0.25 | 1R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_chimera_parsevm` | `\\cam_imm_mem_q` (x1) | `32 x 64` | 0.25 | 1R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_chimera_uop_cache` | `\\g_uoc_tag_way[0].way_tag_mem_q` (x1) | `64 x 31` | 0.24 | 1R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_chimera_uop_cache` | `\\g_uoc_tag_way[1].way_tag_mem_q` (x1) | `64 x 31` | 0.24 | 1R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_chimera_uop_cache` | `\\g_uoc_tag_way[2].way_tag_mem_q` (x1) | `64 x 31` | 0.24 | 1R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_chimera_uop_cache` | `\\g_uoc_tag_way[3].way_tag_mem_q` (x1) | `64 x 31` | 0.24 | 1R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_predictor` | `\\g_wide_tage.g_wt_async.sc_mem0` (x1) | `64 x 28` | 0.22 | 3R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_predictor` | `\\g_wide_tage.g_wt_async.sc_mem1` (x1) | `64 x 28` | 0.22 | 3R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_predictor` | `\\g_wide_tage.g_wt_async.sc_mem2` (x1) | `64 x 28` | 0.22 | 3R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_predictor` | `\\g_wide_tage.g_wt_async.lp_meta_mem_q` (x1) | `64 x 25` | 0.20 | 3R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_l2_xor_comp` | `\\t64_val_q` (x1) | `4 x 256` | 0.12 | 48R / 36W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_fpu` | `$auto$memory_bmux2rom.cc:63:execute$1045915` (x1) | `128 x 7` | 0.11 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vpu_pipe128` | `$auto$memory_bmux2rom.cc:63:execute$1045906` (x1) | `128 x 7` | 0.11 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_l2_bank` | `\\tag_dom_q` (x1) | `64 x 8` | 0.06 | 256R / 257W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_fpu` | `$auto$memory_bmux2rom.cc:63:execute$1045912` (x1) | `64 x 7` | 0.05 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_fpu` | `$auto$memory_bmux2rom.cc:63:execute$1045909` (x1) | `64 x 7` | 0.05 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vpu_pipe128` | `$auto$memory_bmux2rom.cc:63:execute$1045903` (x1) | `64 x 7` | 0.05 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vpu_pipe128` | `$auto$memory_bmux2rom.cc:63:execute$1045900` (x1) | `64 x 7` | 0.05 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_l2_bank` | `\\slo_line_addr_q` (x1) | `8 x 42` | 0.04 | 4R / 9W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_chimera_parsevm` | `\\cam_meta_mem_q` (x1) | `32 x 9` | 0.04 | 1R / 1W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_l2_bank` | `\\prct_ppn_q` (x1) | `8 x 36` | 0.04 | 1R / 9W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_l2_bank` | `\\tag_valid_q` (x1) | `64 x 4` | 0.03 | 264R / 324W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_l2_bank` | `\\ph_last_pa_q` (x1) | `4 x 48` | 0.02 | 4R / 9W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_desc` | `$auto$memory_bmux2rom.cc:63:execute$1045942` (x1) | `128 x 1` | 0.02 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vrf` | `$auto$memory_bmux2rom.cc:63:execute$1045939` (x1) | `32 x 4` | 0.02 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vrf` | `$auto$memory_bmux2rom.cc:63:execute$1045936` (x1) | `32 x 4` | 0.02 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vrf` | `$auto$memory_bmux2rom.cc:63:execute$1045933` (x1) | `32 x 4` | 0.02 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vrf` | `$auto$memory_bmux2rom.cc:63:execute$1045930` (x1) | `32 x 4` | 0.02 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vrf` | `$auto$memory_bmux2rom.cc:63:execute$1045927` (x1) | `32 x 4` | 0.02 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vrf` | `$auto$memory_bmux2rom.cc:63:execute$1045924` (x1) | `32 x 4` | 0.02 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vrf` | `$auto$memory_bmux2rom.cc:63:execute$1045921` (x1) | `32 x 4` | 0.02 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vrf` | `$auto$memory_bmux2rom.cc:63:execute$1045918` (x1) | `32 x 4` | 0.02 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$274` (x1) | `16 x 8` | 0.02 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vec_crypto` | `$auto$proc_rom.cc:155:do_switch$294` (x1) | `16 x 8` | 0.02 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_l2_bank` | `\\repl_ptr_q` (x1) | `64 x 2` | 0.02 | 2R / 65W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_l2_bank` | `\\slo_version_q` (x1) | `8 x 16` | 0.02 | 2R / 9W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_l2_bank` | `\\prct_epoch_q` (x1) | `8 x 8` | 0.01 | 1R / 9W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_csr` | `$auto$proc_rom.cc:155:do_switch$410` (x1) | `32 x 1` | 0.00 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vpu_pipe128` | `$auto$proc_rom.cc:155:do_switch$378` (x1) | `16 x 2` | 0.00 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vpu_pipe128` | `$auto$proc_rom.cc:155:do_switch$382` (x1) | `16 x 2` | 0.00 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vpu_pipe128` | `$auto$proc_rom.cc:155:do_switch$386` (x1) | `16 x 2` | 0.00 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vpu_pipe128` | `$auto$proc_rom.cc:155:do_switch$390` (x1) | `16 x 2` | 0.00 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vpu_pipe128` | `$auto$proc_rom.cc:155:do_switch$394` (x1) | `16 x 2` | 0.00 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vpu_pipe128` | `$auto$proc_rom.cc:155:do_switch$398` (x1) | `16 x 2` | 0.00 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vpu_pipe128` | `$auto$proc_rom.cc:155:do_switch$402` (x1) | `16 x 2` | 0.00 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_vpu_pipe128` | `$auto$proc_rom.cc:155:do_switch$406` (x1) | `16 x 2` | 0.00 | 1R / 0W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_l2_bank` | `\\slo_sharers_q` (x1) | `8 x 4` | 0.00 | 9R / 15W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_l2_bank` | `\\prct_sharers_q` (x1) | `8 x 4` | 0.00 | 4R / 20W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_l2_xor_comp` | `\\dom_epoch_q` (x1) | `4 x 8` | 0.00 | 8R / 8W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_l2_bank` | `\\prct_state_q` (x1) | `8 x 2` | 0.00 | 9R / 11W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_l2_bank` | `\\prct_owner_q` (x1) | `8 x 2` | 0.00 | 1R / 17W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_l2_bank` | `\\slo_state_q` (x1) | `8 x 2` | 0.00 | 13R / 15W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_l2_bank` | `\\slo_owner_q` (x1) | `8 x 2` | 0.00 | 14R / 11W | YES (1RW/1R1W SRAM-eligible) | NO (behavioral) |
| `mosaic_l2_xor_comp` | `\\t64_valid_q` (x1) | `4 x 4` | 0.00 | 16R / 12W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_l2_xor_comp` | `\\q_owner_q` (x1) | `8 x 2` | 0.00 | 16R / 9W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_l2_bank` | `\\ph_dom_q` (x1) | `4 x 2` | 0.00 | 8R / 5W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_l2_bank` | `\\ph_conf_q` (x1) | `4 x 2` | 0.00 | 12R / 9W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_l2_xor_comp` | `\\t512_valid_q` (x1) | `4 x 2` | 0.00 | 12R / 12W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
| `mosaic_l2_bank` | `\\ph_stride_q` (x1) | `4 x 1` | 0.00 | 4R / 5W | NO (async read -> FF/LUTRAM) | NO (behavioral) |
