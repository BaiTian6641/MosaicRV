# MosaicRV Generic SRAM Wrappers & Foundry Macro Binders

This directory holds technology-independent RTL memory wrappers:
- `mosaic_sram_1rw.sv`: Parameterized single-port 1RW synchronous SRAM wrapper with ICG clock gating.
- `mosaic_sram_1r1w.sv`: Parameterized 1R1W synchronous SRAM wrapper with ICG clock gating.
- `mosaic_ram.sv`: Generic behavioral RAM primitive for simulation and FPGA inference.

Foundry-specific hard SRAM macro binders (ICsprout55 55 nm, Sky130HD, IHP SG13G2 / SG13CMOS5L, Nangate45, and advanced-node ECC templates) live under `products/w4_chimera_mpu/nodes/`, including the certified 152-macro ICsprout55 H1 wrappers (`products/w4_chimera_mpu/nodes/icsprout55/w4_sram_1rw_ics55.sv`, `w4_chimera_sram_ics55.sv`, and `w4_tile_l0_data_ics55.sv`).
