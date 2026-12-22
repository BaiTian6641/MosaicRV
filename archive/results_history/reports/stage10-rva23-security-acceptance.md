# Stage 10 — RVA23 Mandatory & Optional Security Extensions (`Zicfilp`/`Zicfiss`, `Zvkng`/`Zvksg`/`Zvbc`, `Sv48`/`Svvptc`/`Zabha`/`Zacas`) Evidence Report

## Scope & Work Packages Covered

This report documents the implementation and verification of the Stage 10 RVA23 mandatory and optional security / platform extensions (`I-095`..`I-097`, `V-085`..`V-090`):

- **`I-095`** (`cfi.zicfilp_zicfiss`) & **`V-088`** (`cfi.v088_forward_backward_edge`): Forward-edge Landing Pad (`Zicfilp`, `ELP` state tracking on indirect `JALR`/call transitions, `LPAD` 20-bit label matching against `x7[31:12]`, software-check exception `cause = 18` with `tval = 2`) and Backward-edge Shadow Stack (`Zicfiss`, `ssp` CSR, `SSPUSH`/`C.SSPUSH`, `SSPOPCHK`/`C.SSPOPCHK` with `tval = 3` on return-address mismatch, `SSRDP`, and MOP pass-through when `*envcfg.SSE == 0`) in `rtl/core/mosaic_cfi_unit.sv`.
- **`I-096`** (`vcrypto.zvkng_zvksg_zvbc`) & **`V-089`** (`vcrypto.v089_kat_and_diel`): Vector cryptography and carryless multiply engine (`rtl/core/mosaic_vec_crypto.sv`) implementing `Zvbc` (`vclmul`, `vclmulh` over GF(2)), `Zvknhb`/`Zvkng` (`vsha2ms`, `vsha2ch`, `vsha2cl`, `vaesdf`, `vaesef`, `vghsh`, `vgmul`), and `Zvksed`/`Zvksg` (`vsm4k`, `vsm4r`, `vsm3me`, `vsm3c`) with constant-time 1-cycle data-independent execution latency (`Zvkt` compliance) and `vstart != 0` illegal-instruction trapping.
- **`I-097`** (`security.rva23_optional_platform`) & **`V-090`** (`security.v090_optional_acceptance`): RVA23 optional platform extensions (`rtl/core/mosaic_rva23_opt_unit.sv`) implementing `Sv48` 4-level canonical VA check and VPN[3..0] extraction, `Svvptc` invalid-to-valid PTE transition visibility without explicit `SFENCE.VMA`, `Zabha` byte/halfword AMO operations (`AMOSWAP`/`AMOADD`/`AMOXOR`/`AMOAND`/`AMOOR`/`AMOMIN`/`AMOMAX`/`AMOMINU`/`AMOMAXU`), `Zacas` 64-bit and 128-bit (`AMOCAS.D`/`AMOCAS.Q`), `Zkr` `seed` privilege gating, `Sdtrig`, and `Ssstrict`.
- **`V-085`** (`rva23.v085_mandatory_isa_diel`): RVA23 mandatory ISA and Data-Independent Execution Latency (`Zkt`/`Zvkt`) verification (`sim/unit/tb_stage10_vcrypto.cpp`).
- **`V-086`** (`rva23.v086_cmo_mop_zicond_pma`): RVA23 mandatory CMO, MOP (`Zimop`/`Zcmop`), `Zicond`, and PMA atomicity verification (`sim/unit/tb_stage10_rva23_opt.cpp`).
- **`V-087`** (`rva23.v087_pointer_masking_vm`): RVA23 mandatory pointer masking (`Supm`/`Ssnpm`) and virtual memory (`Sv39`/`Svade`/`Svpbmt`/`Svinval`/`Svnapot`/`Ssccptr`) verification (`sim/unit/tb_stage10_rva23_opt.cpp`).

## Verification Summary (`p0` & `p3`)

| Package | Registered Case | RTL Module | Driver | `p0` / `p3` Verdict | Checks | Cycles | Negative Mutant Controls |
|---|---|---|---|---|---:|---:|---|
| `I-095` | `cfi.zicfilp_zicfiss` | `rtl/core/mosaic_cfi_unit.sv` | `sim/unit/tb_stage10_cfi.cpp` | `PASS` | 12 | 14 | `MOSAIC_CFI_MUTANT_IGNORE_LPAD`, `MOSAIC_CFI_MUTANT_IGNORE_SSPOPCHK`, `MOSAIC_CFI_MUTANT_ALLOW_RAW_SS_WRITE` |
| `I-096` | `vcrypto.zvkng_zvksg_zvbc` | `rtl/core/mosaic_vec_crypto.sv` | `sim/unit/tb_stage10_vcrypto.cpp` | `PASS` | 21 | 43 | `MOSAIC_VCRYPTO_MUTANT_BAD_CLMUL`, `MOSAIC_VCRYPTO_MUTANT_VARIABLE_LATENCY` |
| `I-097` | `security.rva23_optional_platform` | `rtl/core/mosaic_rva23_opt_unit.sv` | `sim/unit/tb_stage10_rva23_opt.cpp` | `PASS` | 11 | 9 | `MOSAIC_OPT_MUTANT_ALLOW_UNPRIV_SEED`, `MOSAIC_OPT_MUTANT_IGNORE_SSSTRICT` |
| `V-085` | `rva23.v085_mandatory_isa_diel` | `rtl/core/mosaic_vec_crypto.sv` | `sim/unit/tb_stage10_vcrypto.cpp` | `PASS` | 21 | 43 | Shared with `I-096` |
| `V-086` | `rva23.v086_cmo_mop_zicond_pma` | `rtl/core/mosaic_rva23_opt_unit.sv` | `sim/unit/tb_stage10_rva23_opt.cpp` | `PASS` | 11 | 9 | Shared with `I-097` |
| `V-087` | `rva23.v087_pointer_masking_vm` | `rtl/core/mosaic_rva23_opt_unit.sv` | `sim/unit/tb_stage10_rva23_opt.cpp` | `PASS` | 11 | 9 | Shared with `I-097` |
| `V-088` | `cfi.v088_forward_backward_edge` | `rtl/core/mosaic_cfi_unit.sv` | `sim/unit/tb_stage10_cfi.cpp` | `PASS` | 12 | 14 | Shared with `I-095` |
| `V-089` | `vcrypto.v089_kat_and_diel` | `rtl/core/mosaic_vec_crypto.sv` | `sim/unit/tb_stage10_vcrypto.cpp` | `PASS` | 21 | 43 | Shared with `I-096` |
| `V-090` | `security.v090_optional_acceptance` | `rtl/core/mosaic_rva23_opt_unit.sv` | `sim/unit/tb_stage10_rva23_opt.cpp` | `PASS` | 11 | 9 | Shared with `I-097` |
