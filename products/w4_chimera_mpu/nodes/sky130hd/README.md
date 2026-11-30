# SkyWater 130nm HD (`sky130hd`) Node Optimization Pack

> **Attribution (`docs/validation-plan.md` §10.3):** `sky130_fd_sc_hd` standard-cell area reference is `sky130_fd_sc_hd__nand2_1 = 3.7536 µm²` (TT 25°C, 1.80V). Real post-route OpenROAD P&R + OpenRCX SPEF (`sky130hd/rcx_patterns.rules`) results are signed off in [`../../pnr/sky130hd/PNR_SIGNOFF.md`](../../pnr/sky130hd/PNR_SIGNOFF.md): all 5 bus-exposing product macros achieve **`0` DRC violations** and full OpenRCX extraction (flagship 53.18 kGE `w4_chimera_mpu_bus_macro`: `0.757 mm²`, `1,057` 4-edge bus pins, `87.4 MHz`, `33.7 mW @ 100 MHz`; standalone `w4_chimera_mpu_wishbone_bridge`: `227.7 MHz`, `2.51 mW`; standalone `w4_chimera_mpu_axi4_bridge`: `192.8 MHz`, `2.45 mW`). The `150 MHz` (`6.667 ns`) core clock constraint in `constraints.sdc` represents the post-Wave-13 24-FO4 engineering target and does not claim a signed-off full-core SRAM GDSII tapeout.

## Contents

- [`w4_sram_1rw_sky130.sv`](w4_sram_1rw_sky130.sv): 1RW SRAM wrapper mapping `512x32` / `256x32` banks onto OpenRAM `sky130_sram_2kbyte_1rw1r_32x512_8` / `sky130_sram_1kbyte_1rw1r_32x256_8` under `` `ifdef USE_SKY130_SRAM_MACROS `` with a synthesizable synchronous 1RW fallback.
- [`w4_icg_sky130.sv`](w4_icg_sky130.sv): Integrated clock-gating cell wrapper targeting `sky130_fd_sc_hd__dlclkp_1` (`USE_SKY130_ICG_CELL`) with a glitch-free negedge-sampled fallback.
- [`constraints.sdc`](constraints.sdc): OpenSTA-native (`[all_inputs -no_clocks]`) `150 MHz` (`6.667 ns`) SDC with 20% I/O budgets and `rst_ni` false path.
- [`openroad_config.mk`](openroad_config.mk): ORFS configuration for Caravel / OpenFrame / MPW integration (recommended with `w4_chimera_mpu_wishbone_top`).
- **Signed-off 0-DRC P&R Deliverables:** [`../../pnr/sky130hd/`](../../pnr/sky130hd/PNR_SIGNOFF.md) (`run_pnr.sh`, `.def.gz`, `_post_route.v.gz`, `.sdc`, `.rpt`, `metrics.json`).

## Open-Silicon Integration Notes

- Pair with `w4_chimera_mpu_wishbone_top` (or hardened `w4_chimera_mpu_bus_macro`) for direct 64-bit Wishbone B4 / AXI4 open-silicon attachment.
- Ensure `hilomap` maps tie-high/tie-low constants to `sky130_fd_sc_hd__conb_1` prior to TritonRoute, and apply `met1` GRT blockage (`0.85`) so signal trunks route cleanly on `met2–met5` with `0` DRC violations.
