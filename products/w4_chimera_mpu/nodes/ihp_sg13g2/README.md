# IHP 130nm SG13G2 (`ihp_sg13g2`) Node Optimization Pack

> **Attribution (`docs/validation-plan.md` §10.3):** The `200 MHz` (`5.000 ns`) timing target reflects IHP SG13G2's ~155–185 ps/FO4 130nm process envelope for a 24-FO4 post-Wave-13 pipeline. The IHP SG13G2 PDK Liberty is not bundled in this local workspace; macro/ICG behavioral fallbacks are linted and synthesized cleanly, and full P&R requires the external IHP Open PDK (`IHP-Open-PDK`).

## Contents

- [`w4_sram_1rw_ihp130.sv`](w4_sram_1rw_ihp130.sv): Single-port 1RW SRAM wrapper targeting `RM_IHPSG13_1P_256x64_c2_bm_bist` / `RM_IHPSG13_1P_512x64_c2_bm_bist` under `` `ifdef USE_IHP_SRAM_MACROS `` with automatic byte-to-bit write-mask expansion (`A_BM`) and a synthesizable behavioral fallback.
- [`w4_icg_ihp130.sv`](w4_icg_ihp130.sv): Clock-gating cell wrapper mapping onto `sg13g2_lgcp_1` (`USE_IHP_ICG_CELL`) with a glitch-free behavioral fallback.
- [`constraints.sdc`](constraints.sdc): `200 MHz` (`5.000 ns`) SDC with `sg13g2_buf_4` drive model.
- [`openroad_config.mk`](openroad_config.mk): ORFS platform settings with `sg13g2_tiehi`/`sg13g2_tielo`.
