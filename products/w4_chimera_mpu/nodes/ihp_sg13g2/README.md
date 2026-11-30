# IHP 130nm SG13G2 (`ihp_sg13g2`) Node Optimization Pack

> **Attribution (`docs/validation-plan.md` §10.3):** Real post-route OpenROAD P&R + OpenRCX SPEF (`IHP_rcx_patterns.rules`) results are signed off in [`../../pnr/ihp_sg13g2/PNR_SIGNOFF.md`](../../pnr/ihp_sg13g2/PNR_SIGNOFF.md) using the official ORFS `ihp-sg13g2` platform (`sg13g2_stdcell_typ_1p20V_25C.lib`, `1.20V` TT 25°C, `sg13g2_nand2_1 = 7.2576 µm²`). All 5 bus-exposing product macros achieve **`0` DRC violations**, `0` hold violations, and full OpenRCX SPEF extraction (flagship 52.04 kGE `w4_chimera_mpu_bus_macro`: `1.124 mm²`, `1,057` 4-edge bus pins, `99.1 MHz`, `29.2 mW @ 100 MHz`; standalone `w4_chimera_mpu_wishbone_bridge`: `291.4 MHz`, `1.93 mW`; standalone `w4_chimera_mpu_axi4_bridge`: `286.3 MHz`, `2.13 mW`). The `200 MHz` (`5.000 ns`) target in `constraints.sdc` remains the full-core post-Wave-13 pipeline engineering envelope and does not claim a full-core SRAM GDSII tapeout.

## Contents

- [`w4_sram_1rw_ihp130.sv`](w4_sram_1rw_ihp130.sv): Single-port 1RW SRAM wrapper targeting `RM_IHPSG13_1P_256x64_c2_bm_bist` / `RM_IHPSG13_1P_512x64_c2_bm_bist` under `` `ifdef USE_IHP_SRAM_MACROS `` with automatic byte-to-bit write-mask expansion (`A_BM`) and a synthesizable behavioral fallback.
- [`w4_icg_ihp130.sv`](w4_icg_ihp130.sv): Clock-gating cell wrapper mapping onto `sg13g2_lgcp_1` (`USE_IHP_ICG_CELL`) with a glitch-free behavioral fallback.
- [`constraints.sdc`](constraints.sdc): OpenSTA-native (`[all_inputs -no_clocks]`) `200 MHz` (`5.000 ns`) SDC with `sg13g2_buf_4` drive model.
- [`openroad_config.mk`](openroad_config.mk): ORFS platform settings with `sg13g2_tiehi`/`sg13g2_tielo` tie-cell mapping (`Metal2–Metal5` signal routing).
- **Signed-off 0-DRC P&R Deliverables:** [`../../pnr/ihp_sg13g2/`](../../pnr/ihp_sg13g2/PNR_SIGNOFF.md) (`run_pnr.sh`, `.def.gz`, `_post_route.v.gz`, `.sdc`, `.rpt`, `metrics.json`).
