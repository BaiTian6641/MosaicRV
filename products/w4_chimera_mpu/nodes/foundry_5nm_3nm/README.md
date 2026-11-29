# Advanced 5nm / 3nm Dual-Rail Foundry Node Optimization Pack (`foundry_5nm_3nm`)

> **Attribution (`docs/validation-plan.md` §10.3):** The `3.0 GHz` (`0.333 ns`) constraint is an **analytical `24 FO4` projection** (`~11–13 ps/FO4` + CTS/flop overhead) for advanced-node commercial FinFET/GAA silicon. No commercial 5nm/3nm foundry PDK is present or claimed as signed off in this repository; the dual-rail SECDED + redundancy-repair SRAM wrapper and ICG wrapper are verified via Verilator `-Wall`, `slang-tidy`, and generic Yosys `read_slang` synthesis.

## Contents

- [`w4_sram_1rw_adv_ecc.sv`](w4_sram_1rw_adv_ecc.sv): Dual-rail (`VDD_CORE`/`VDD_SRAM`) 72-bit Hamming(72,64) SECDED 1RW SRAM wrapper with programmable 2-row spare-row redundancy repair CAM, isolation clamping, MBIST mux, and `SLP`/`SD` retention modes.
- [`w4_icg_adv.sv`](w4_icg_adv.sv): Advanced-node low-skew ICG wrapper with scan `test_en_i` bypass.
- [`constraints_5nm.sdc`](constraints_5nm.sdc): `3.0 GHz` (`0.333 ns`) analytical 24-FO4 SDC template.
- [`power_intent.upf`](power_intent.upf): IEEE 1801 UPF 2.1 dual-rail power intent (`VDD_CORE`/`VDD_SRAM` level shifters, power switch, isolation).
