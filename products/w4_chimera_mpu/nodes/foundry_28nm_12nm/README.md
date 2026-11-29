# Generic 28nm / 12nm Foundry Node Optimization Pack (`foundry_28nm_12nm`)

> **Attribution (`docs/validation-plan.md` §10.3):** `1.2 GHz` (`28nm`) and `2.0 GHz` (`12nm`) are analytical ~24-FO4 engineering clock targets for commercial foundry deployment. No commercial foundry PDK is bundled or signed off in this repository; the SECDED ECC SRAM and ICG RTL wrappers are verified for lint cleanliness and generic Yosys/Nangate45/Sky130HD synthesizability.

## Contents

- [`w4_sram_1rw_foundry_ecc.sv`](w4_sram_1rw_foundry_ecc.sv): 72-bit (`64b + 8b` Hamming SECDED) 1RW SRAM wrapper with in-flight 1-bit error correction (`ecc_sbe_o`), 2-bit error detection (`ecc_dbe_o`), MBIST port mux, and `SLP`/`SD` retention/shutdown clamping.
- [`w4_icg_foundry.sv`](w4_icg_foundry.sv): Foundry ICG wrapper with scan `test_en_i` bypass.
- [`constraints_28nm.sdc`](constraints_28nm.sdc): `1.2 GHz` (`0.833 ns`) SDC template.
- [`constraints_12nm.sdc`](constraints_12nm.sdc): `2.0 GHz` (`0.500 ns`) SDC template.
- [`power_intent.upf`](power_intent.upf): IEEE 1801 UPF 2.1 power intent (`PD_TOP`, `PD_CORE`, `PD_SRAM_RET`).
