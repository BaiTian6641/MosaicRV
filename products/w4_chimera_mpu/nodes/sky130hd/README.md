# SkyWater 130nm HD (`sky130hd`) Node Optimization Pack

> **Attribution (`docs/validation-plan.md` §10.3):** `sky130_fd_sc_hd` standard-cell area reference is `sky130_fd_sc_hd__nand2_1 = 3.7536 um^2` (TT 25C, 1.80V). Bridge synthesis numbers are measured directly via Yosys `read_slang` + `sky130_fd_sc_hd__tt_025C_1v80.lib`; the `150 MHz` (`6.667 ns`) core clock constraint represents the post-Wave-13 24-FO4 engineering target, not a signed-off full-core GDSII tapeout claim.

## Contents

- [`w4_sram_1rw_sky130.sv`](w4_sram_1rw_sky130.sv): 1RW SRAM wrapper mapping `512x32` / `256x32` banks onto OpenRAM `sky130_sram_2kbyte_1rw1r_32x512_8` / `sky130_sram_1kbyte_1rw1r_32x256_8` under `` `ifdef USE_SKY130_SRAM_MACROS `` with a synthesizable synchronous 1RW fallback.
- [`w4_icg_sky130.sv`](w4_icg_sky130.sv): Integrated clock-gating cell wrapper targeting `sky130_fd_sc_hd__dlclkp_1` (`USE_SKY130_ICG_CELL`) with a glitch-free negedge-sampled fallback.
- [`constraints.sdc`](constraints.sdc): `150 MHz` (`6.667 ns`) SDC with 20% I/O budgets and `rst_ni` false path.
- [`openroad_config.mk`](openroad_config.mk): ORFS configuration for Caravel / OpenFrame / MPW integration (recommended with `w4_chimera_mpu_wishbone_top`).

## Open-Silicon Integration Notes

- Pair with `w4_chimera_mpu_wishbone_top` for direct 64-bit Wishbone B4 Caravel / OpenLane attachment.
- Ensure `hilomap` maps tie-high/tie-low constants to `sky130_fd_sc_hd__conb_1` prior to TritonRoute.
