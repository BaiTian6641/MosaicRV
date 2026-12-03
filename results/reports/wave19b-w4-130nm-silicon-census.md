# Wave 19B Honest Silicon Census: `W4_130NM` vs `W4_STD`

Measured via Yosys (`read_slang` + honest FF `memory_map`, `sram_cut` ONLY on genuine compiled SRAM macros) + 3-corner OpenROAD STA (`n45_tt`, `sg13g2_tt`, `sg13g2_ss`, no fake SDC).

## 1. Block-Level Synthesis & Multi-Corner STA Table

| Block ID | Group | Mode | Mult (STD/130) | N45 kGE | SG13G2 kGE | FFs | SRAM KiB | R2R Fmax N45/TT/SS (MHz) |
| :--- | :--- | :--- | :---: | ---: | ---: | ---: | ---: | :---: |
| `rename_std_ck16` | prune_hook | ff_honest | 1/0 | 1002.50 | 966.32 | 30,643 | 0.00 | - |
| `rename_std_ck8` | prune_hook | ff_honest | 0/0 | 721.80 | 676.95 | 19,811 | 0.00 | - |
| `rename_std_ck4` | prune_hook | ff_honest | 0/0 | 596.04 | 818.12 | 14,395 | 0.00 | 298.4 / 86.6 / 55.4 |
| `rename_130nm_ck4` | prune_hook | ff_honest | 0/1 | 480.43 | 662.66 | 11,146 | 0.00 | 371.1 / 104.1 / 66.0 |
| `vec_pool_legacy` | prune_hook | ff_honest | 1/0 | 511.49 | 445.76 | 1,765 | 0.00 | - |
| `vec_pool_compact` | prune_hook | ff_honest | 0/1 | 176.30 | 281.92 | 7,636 | 0.00 | 742.8 / 186.9 / 117.5 |
| `idec_q_32_obs8` | prune_hook | ff_honest | 1/0 | 303.98 | 399.97 | 15,499 | 0.00 | 845.2 / 250.7 / 159.7 |
| `idec_q_16_obs0` | prune_hook | ff_honest | 0/1 | 97.38 | 143.28 | 7,753 | 0.00 | 820.5 / 269.9 / 171.9 |
| `rob_128` | geom_prune | ff_honest | 1/0 | 236.77 | 306.56 | 7,259 | 0.00 | - |
| `rob_64` | geom_prune | ff_honest | 0/1 | 92.03 | 138.06 | 3,495 | 0.00 | 570.0 / 150.5 / 94.5 |
| `prf_160` | geom_prune | ff_honest | 1/0 | 156.78 | 196.22 | 12,000 | 0.00 | - |
| `prf_128` | geom_prune | ff_honest | 0/1 | 118.78 | 145.86 | 9,504 | 0.00 | 1005.3 / 282.2 / 177.7 |
| `iq_std_16` | geom_prune | ff_honest | 2/0 | 388.74 | 576.03 | 8,921 | 0.00 | - |
| `iq_130nm_8` | geom_prune | ff_honest | 0/2 | 208.19 | 314.44 | 4,444 | 0.00 | 437.8 / 120.8 / 76.0 |
| `lq_std_32x24` | geom_prune | ff_honest | 1/0 | 1400.32 | 1323.44 | 19,717 | 0.00 | - |
| `lq_130nm_16x16` | geom_prune | ff_honest | 0/1 | 616.19 | 1078.30 | 9,996 | 0.00 | 163.8 / 41.4 / 26.4 |
| `sq_std_24` | geom_prune | ff_honest | 1/0 | 199.01 | 323.10 | 5,699 | 0.00 | - |
| `sq_130nm_16` | geom_prune | ff_honest | 0/1 | 127.03 | 211.93 | 3,919 | 0.00 | 274.8 / 84.5 / 53.2 |
| `disp_std` | geom_prune | ff_honest | 1/0 | 496.04 | 792.92 | 8,158 | 0.00 | - |
| `disp_130nm` | geom_prune | ff_honest | 0/1 | 478.81 | 762.73 | 7,882 | 0.00 | 102.8 / 31.2 / 19.5 |
| `uc_lt_classifier` | unconv_pruned | ff_honest | 1/0 | 43.29 | 42.60 | 2,944 | 0.00 | - |
| `uc_tile_rc` | unconv_pruned | ff_honest | 1/0 | 30.14 | 30.85 | 1,706 | 0.00 | - |
| `uc_fusion` | unconv_pruned | ff_honest | 1/0 | 40.04 | 41.32 | 3,013 | 0.00 | - |
| `uc_mpp_gate` | unconv_pruned | ff_honest | 1/0 | 124.84 | 154.52 | 9,481 | 0.00 | - |
| `uc_preview_token` | unconv_pruned | ff_honest | 1/0 | 78.29 | 85.61 | 4,752 | 0.00 | - |
| `uc_imc` | unconv_pruned | ff_honest | 1/0 | 121.44 | 167.74 | 6,008 | 0.00 | - |
| `uc_tile_l0` | unconv_pruned | sram_cut | 1/0 | 51.32 | 52.89 | 1,346 | 18.96 | - |
| `uc_shadow_dvr` | unconv_pruned | ff_honest | 1/0 | 87.97 | 120.57 | 5,417 | 0.00 | - |
| `uc_vec_rep` | unconv_pruned | ff_honest | 1/0 | 523.29 | 851.75 | 1,284 | 0.00 | - |
| `uc_bctrl` | unconv_pruned | ff_honest | 1/0 | 17.18 | 17.12 | 417 | 0.00 | - |
| `wb_arb_w4` | core_shared | ff_honest | 1/1 | 74.89 | 102.87 | 2,886 | 0.00 | 309.1 / 77.3 / 49.1 |
| `pmp_16` | core_shared | ff_honest | 1/1 | 97.78 | 162.16 | 1,136 | 0.00 | - |
| `csr_rva23` | core_shared | ff_honest | 1/1 | 40.53 | 43.54 | 2,851 | 0.00 | 479.8 / 126.7 / 79.5 |
| `decoder_x1` | core_shared | ff_honest | 4/4 | 1.09 | 0.99 | 0 | 0.00 | - |
| `alu_x1` | core_shared | ff_honest | 4/4 | 7.01 | 7.18 | 0 | 0.00 | - |
| `md_unit_x1` | core_shared | ff_honest | 2/2 | 36.13 | 35.28 | 1,200 | 0.00 | - |
| `fp_unit_x1` | core_shared | ff_honest | 1/1 | 138.90 | 219.48 | 4,978 | 0.00 | 361.6 / 99.8 / 63.8 |
| `amo_unit` | core_shared | ff_honest | 1/1 | 10.44 | 11.13 | 847 | 0.00 | - |
| `fetch_w4` | core_shared | ff_honest | 1/1 | 8.81 | 9.21 | 817 | 0.00 | - |
| `predictor_w4` | core_shared | sram_cut | 1/1 | 48.42 | 52.41 | 3,247 | 23.85 | 1158.8 / 423.8 / 267.0 |
| `vrf_128` | core_shared | ff_honest | 1/1 | 67.80 | 78.75 | 4,401 | 0.00 | - |
| `vec_lsu_128` | core_shared | ff_honest | 1/1 | 34.36 | 34.96 | 1,664 | 0.00 | - |
| `tlb_ptw_x1` | core_shared | ff_honest | 2/2 | 49.12 | 51.38 | 3,669 | 0.00 | - |
| `l1i_64k` | l1_cache | sram_cut | 1/0 | 30.05 | 33.14 | 3,217 | 70.74 | - |
| `l1i_32k` | l1_cache | sram_cut | 0/1 | 22.83 | 25.22 | 2,449 | 35.68 | - |
| `l1d_64k` | l1_cache | sram_cut | 1/0 | 115.99 | 166.77 | 6,348 | 71.88 | - |
| `l1d_32k` | l1_cache | sram_cut | 0/1 | 89.97 | 126.18 | 5,064 | 36.82 | 578.1 / 152.9 / 97.0 |
| `ztso_snoop` | core_shared | ff_honest | 1/1 | 18.36 | 18.69 | 1,083 | 0.00 | - |
| `v25_seqcam32_1w_256` | chimera_fe | sram_cut | 1/1 | 114.43 | 189.13 | 6,104 | 24.39 | 633.0 / 166.7 / 85.9 |

## 2. Inline `mosaic_core` `GENERATE_UNCONV=1 -> 0` State Pruning (Non-Submodule)

- Eliminated inline register/memory state bits (`uc_vrf_mirror_q`, `uc_arch_regs_q`, `uc_rob_*_mem`, etc.): **64,984 FFs**
- Eliminated inline `$mul` operators in `mosaic_core`: **13**
- FF-only area lower bound (excluding combinational muxes): **368.46 kGE** (N45) / **422.40 kGE** (SG13G2)

## 3. Bottom-Up `W4_130NM` vs `W4_STD` Area & Chimera Frontend Share Ledger

| Metric | Nangate45 (45nm TT) | IHP SG13G2 (130nm TT) |
| :--- | ---: | ---: |
| `W4_STD` Core+FE Logic (incl. inline UC FF LB) | 7574.29 kGE | 9221.96 kGE |
| `W4_STD` Total FFs (submodules + inline UC) | 269,251 | 269,251 |
| `W4_STD` Compiled SRAM Macros | 209.82 KiB (~1289.2 kGE) | 209.82 KiB (~1461.0 kGE) |
| `W4_130NM` Core+FE Logic (honest FF) | 3573.75 kGE | 5333.35 kGE |
| `W4_130NM` Total FFs | 117,484 | 117,484 |
| `W4_130NM` Compiled SRAM Macros | 120.74 KiB (~741.8 kGE) | 120.74 KiB (~840.7 kGE) |
| **Total Logic Reduction (`W4_STD -> W4_130NM`)** | **-4000.54 kGE (-52.8%)** | **-3888.61 kGE (-42.2%)** |
| `GENERATE_UNCONV=0` Total Pruned (10 submods + inline FFs) | -1486.26 kGE (101,352 FF, 19.0 KiB) | -1987.37 kGE (101,352 FF, 19.0 KiB) |
| Chimera `v25_seqcam32_1w_256` Frontend Logic | 114.43 kGE (6,104 FF, 24.39 KiB) | 189.13 kGE (6,104 FF, 24.39 KiB) |
| **Chimera Frontend Share of `W4_130NM` Logic** | **3.20%** | **3.55%** |
| **Chimera Frontend Share of `W4_130NM` Total (Logic+SRAM)** | **6.12%** | **5.81%** |
