# Generic 22nm Foundry Node Optimization Pack (`foundry_22nm`)

> **Attribution (`docs/validation-plan.md` §10.3):** `1.5 GHz` (`0.667 ns`) is an analytical ~24-FO4 engineering clock target for 22nm ultra-low-leakage planar / FD-SOI-class commercial foundry deployment. No commercial foundry PDK is bundled or signed off in this repository; the SECDED ECC SRAM and ICG RTL wrappers are verified for Verilator `-Wall` and `slang-tidy` lint cleanliness with synthesizable behavioral fallbacks.

## Contents

- [`w4_sram_1rw_foundry_22nm.sv`](w4_sram_1rw_foundry_22nm.sv): 72-bit (`64b + 8b` Hamming SECDED) 1RW SRAM wrapper with in-flight 1-bit error correction (`ecc_sbe_o`), 2-bit error detection (`ecc_dbe_o`), MBIST port mux, and `SLP`/`SD` retention/shutdown clamping.
- [`w4_icg_foundry_22nm.sv`](w4_icg_foundry_22nm.sv): Generic 22nm foundry ICG wrapper with scan `test_en_i` bypass.
- [`constraints.sdc`](constraints.sdc): `1.5 GHz` (`0.667 ns`) SDC template.
- [`power_intent.upf`](power_intent.upf): IEEE 1801 UPF 2.1 power intent (`PD_TOP`, `PD_CORE`, `PD_SRAM_RET`, `0.80 V` nominal / `0.65 V` retention) aligned to `w4_chimera_mpu_axi4_top`.
