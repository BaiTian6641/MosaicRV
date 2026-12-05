# W4_STD_PROD Post-Elaboration SRAM Hierarchy Map (`ICsprout55 v2`, 55nm 9T)

- **Target Top / SKU:** `w4_chimera_mpu_top` / `W4_STD_PROD` (`SKU_STD_PROD=4`, `hw_cfg_hash64=0x75b80555d788dd1f`)
- **Elaboration Source:** Native Host `Yosys 0.69+post` + `read_slang --std 1800-2017 --single-unit --unroll-limit=65536 -DW4_ENFORCE_SKU_GEOM -DW4_DEFAULT_SKU_STD_PROD`
- **Total Elaborated Memory Arrays:** `496` declarations, `1,966,675` bits (`240.07 KiB`) across `w4_chimera_mpu_top`
- **PDK / SRAM Family:** `ICsprout55 v2` (`v2-2026.10.28-r1`, `b021e8329b29a8407550563ed769f7f7a15a8683`) + Official `ics55_ecos_sram` (`TMHDSPZ055ABA`) macros

## Target Memory Hierarchy & Hard-SRAM Mapping

| Subsystem | Elaborated Hierarchy Path | Capacity | Depth x Width | Banks / Topology | Ports & Latency | Write Mask | Official `ics55_ecos_sram` Mapping | Count | Bare Area (`mm^2`) | Status |
| --- | --- | ---: | --- | --- | --- | --- | --- | ---: | ---: | --- |
| **L1I Data** | `u_core.u_icache_path.g_icache.u_mshr.g_way[0..3].way_data_q` | 64.00 KiB | `256 x 512b` | 4 ways | 1RW sync, 1-cyc | Full-line (`WEB[127:0]` avail) | `ics55_ecos_sram_256x128_m4` (`567.63 x 58.535 um`) | **16** | **0.5316** | Hard-SRAM wrapper (`w4_l1i_data_ics55.sv`) + Top Floorplan |
| **L1I Tag** | `u_core.u_icache_path.g_icache.u_mshr.g_way[0..3].g_sync_tag_sram.way_tag_q` | 6.25 KiB | `256 x 50b` | 4 ways | 1RW sync, 1-cyc | Full-word (`GWEB`) | `ics55_ecos_sram_256x64_m4_ww` (`298.83 x 58.535 um`) | **4** | **0.0700** | Hard-SRAM wrapper (`w4_l1i_data_ics55.sv`) + Top Floorplan |
| **L1D Data** | `u_core.u_dcache_path.g_dcache.u_cache.g_dual_bank.g_bank[0..1].u_bank.g_way[0..3].g_word[0..7].word_data_q` | 64.00 KiB | `128 x 64b` | 2 banks x 4 ways x 8 words | 1RW sync, 1-cyc | Byte/bit via `WEB[63:0]` (bank pre-merges) | `ics55_ecos_sram_128x64_m4_vt2` (`298.83 x 42.535 um`) | **64** | **0.8135** | **Bound in `mosaic_cache_bank.sv` + Wrapper + Run 1 PnR + Top Floorplan** |
| **L1D Tag** | `u_core.u_dcache_path.g_dcache.u_cache.g_dual_bank.g_bank[0..1].u_bank.g_way[0..3].way_tag_q` | 6.25 KiB | `128 x 50b` | 2 banks x 4 ways (2x32b/tag) | 1RW sync, 1-cyc | Full-word (`GWEB`) | `ics55_ecos_sram_128x32_m4_ww` (`164.43 x 42.535 um`) | **16** | **0.1119** | **Bound in `mosaic_cache_bank.sv` + Wrapper + Run 1 PnR + Top Floorplan** |
| **Tile-L0 Data** | `u_core.u_tile_l0.g_banked.g_bank[0..3].u_bank.data_mem_q` | 16.00 KiB | `64 x 512b` | 4 banks x 4x128b slices | 1RW sync, 1-cyc (slice `CEB` gating) | Byte/bit (`WEB[127:0]`) | `ics55_ecos_sram_64x128_m4` (`567.63 x 34.535 um`) | **16** | **0.3136** | **Top Floorplan bound; RTL wrapper owned by Track B2 (`@tile-l0-ics55-opt`)** |
| **BPU / BTB / ITTAGE / STLB** | `u_core.u_fe_pred.{g_wide_tage,g_btb_w0_async,g_bpu_scrub}` + L2-STLB candidate | 20.00 KiB | `256x64` (8x), `256x32` (4x) | 12 tables | Currently async-read (needs sync pipe cut) | Entry / sub-field | `8x ics55_ecos_sram_256x64_m4_ww` + `4x ics55_ecos_sram_256x32_m4_lp` | **12** | **0.1817** | Bound in Run 3 Top Floorplan; Phase-2 RTL sync binding |
| **Chimera uOp-Cache / `fe_lbuf`** | `u_core.g_chimera_vm_fetch.u_cvm_fe.{i_uop_cache,i_base_fe}` & `u_core.g_fe_lbuf_sram` | 2.00 KiB (slice) | `32 x 128b` (4x) | 4 slices | 1RW sync, 1-cyc | Bit/byte (`WEB[127:0]`) | `ics55_ecos_sram_32x128_m4_vt2` (`567.63 x 30.535 um`) | **4** | **0.0693** | Bound in Run 3 Top Floorplan; full FE table hardening tracked for Phase-2 |
| **`MoXOR-L2` On-Die L2 Slice** | On-die L2 cache (`MoXOR-L2`, 64 KiB slice) | 64.00 KiB | `512 x 64b` (16x) | 16 banks/ways | 1RW sync, 1-cyc | Bit/byte (`WEB[63:0]`) | `ics55_ecos_sram_512x64_m4` (`298.83 x 90.535 um`) | **16** | **0.4328** | Bound in Run 3 Top Floorplan (`MoXOR-L2` integration) |
| **D-TLB + I-TLB** | `u_core.{u_tlb,u_itlb}.ent_*_q` | 2.60 KiB | `2 x 64 x 166b` | 2 x (16 sets x 4 ways) | Parallel 4-way CAM + 1-cyc SFENCE/HFENCE | Entry + masked flush | FF-CAM (evaluated in Run 2 PnR; L1-16 + SRAM L2-STLB assessed) | 0 | 0.0000 | **Evaluated in Run 2 OpenROAD PnR** |
| **PRF / VRF / Queues** | `u_core.{u_prf,u_vec_vrf,u_rob,u_lq,u_sq,u_iqueue,u_disp}` | 17.82 KiB | `4x40x64` PRF, `4x1024` VRF, queues | Multi-port | Multi-R / Multi-W + wakeup | Per-lane | Standard-cell DFF/latch by design | 0 | 0.0000 | Stays standard-cell |

### Standalone Unit Module Support
- **`rtl/core/mosaic_icache.sv` (`USE_ICS55_HARD_SRAM=1`, default `0`):** Default `SETS=64, WAYS=2, DATA_DEPTH=512, DATA_WIDTH=64` maps directly onto `2x ics55_ecos_sram_512x64_m4` (data) + `4x ics55_ecos_sram_128x32_m4_ww` (tags), preserving exact 1-cycle hit latency and FENCE.I poisoning.
- **`rtl/core/mosaic_cache.sv` (`USE_ICS55_HARD_SRAM=1`, default `0`):** In `DUAL_BANK_EN=1` mode, forwards `USE_ICS55_HARD_SRAM` & `USE_ICS55_TAG_SRAM` into both `mosaic_cache_bank` instances (`64x 128x64_m4_vt2` + `16x 128x32_m4_ww`); in `DUAL_BANK_EN=0` (`SETS=256, LINE_BYTES=64`) mode, maps `way_data_q` directly onto `4 * WAYS` instances of `ics55_ecos_sram_256x128_m4` (`16x` for 4-way).

### Floorplan Hard-Macro Summary (`W4_STD_PROD`, Addendum `#577`)
- **Core L1/L0 Data Hard-SRAM Macros (`96` total, `1.6587 mm^2` bare):** `16x 256x128_m4` L1I (`0.5316 mm^2`) + `64x 128x64_m4_vt2` L1D (`0.8135 mm^2`) + `16x 64x128_m4` Tile-L0 (`0.3136 mm^2`)
- **L1 Tag Hard-SRAM Macros (`20` total, `0.1819 mm^2` bare):** `4x 256x64_m4_ww` L1I tag (`0.0700 mm^2`) + `16x 128x32_m4_ww` L1D tag (`0.1119 mm^2`)
- **BPU / L2-STLB Hard-SRAM Macros (`12` total, `0.1817 mm^2` bare):** `8x 256x64_m4_ww` + `4x 256x32_m4_lp`
- **Chimera uOp-Cache / `fe_lbuf` Hard-SRAM Macros (`4` total, `0.0693 mm^2` bare):** `4x 32x128_m4_vt2`
- **`MoXOR-L2` 64 KiB Slice Hard-SRAM Macros (`16` total, `0.4328 mm^2` bare):** `16x 512x64_m4`
- **Total Top-Level Hard-SRAM Macros Placed in Floorplan:** **`148` macros across 8 official `ics55_ecos_sram_*` compilers (`2.5244 mm^2` bare SRAM, `242.5 KiB` raw hard-SRAM capacity)**
- **Multi-VT LEF/Implant Rule Check:** `ICsprout55_9T{SVT,LVT,HVT}_basic.lef` all share identical `SITE SC9T_site` (`0.200 x 1.800 um`), and `N551P6M_ecos.lef` explicitly declares `LAYER NVT1` and `LAYER PVT1` (`TYPE MASTERSLICE`) for LVT/HVT LEF OBS. Final GDS implant min-width/spacing signoff remains an explicit shuttle Calibre DRC gate.
