# Nangate45 (`nangate45`, 45nm Academic PDK) Node Optimization Pack

> **Attribution (`docs/validation-plan.md` §10.3):** `NangateOpenCellLibrary_typical.lib` standard-cell area reference is `NAND2_X1 = 0.798 um^2` (TT 25C, 1.10V). Bus bridge & wrapper kGE/LTP figures are measured directly via Yosys `read_slang` + ABC; the `900 MHz` (`1.111 ns`) clock constraint is the post-Wave-13 24-FO4 academic benchmark target (`~40–46 ps/FO4`).

## Contents

- [`w4_sram_1rw_n45.sv`](w4_sram_1rw_n45.sv): Single-port 1RW SRAM wrapper targeting `fakeram45_512x64` / `fakeram45_256x64` / `fakeram45_128x64` under `` `ifdef USE_NANGATE45_SRAM_MACROS `` with a synthesizable behavioral fallback.
- [`w4_icg_n45.sv`](w4_icg_n45.sv): Integrated clock gate wrapper targeting `CLKGATETST_X1` (`USE_NANGATE45_ICG_CELL`) with a glitch-free behavioral fallback.
- [`constraints.sdc`](constraints.sdc): `900 MHz` (`1.111 ns`) SDC with `BUF_X4` drive assumptions.
- [`openroad_config.mk`](openroad_config.mk): ORFS configuration with `LOGIC1_X1`/`LOGIC0_X1` tie-cell mapping and `DONT_USE_CELLS`.
