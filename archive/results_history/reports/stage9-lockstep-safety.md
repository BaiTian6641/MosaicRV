# Stage 9 — Dual-Core Lockstep (DCLS), Comparator Containment & Shared-Domain Safety Evidence Report

## Scope & Work Packages Covered

This report documents the implementation and verification of the Stage 9 lockstep and safety subsystem (`I-088`..`I-091`, `V-081`..`V-084`), following `docs/stage-9-lockstep-safety.md` and `config/safety/lockstep.json`:

- **`I-088`** (`lockstep.shadow_delay_equivalence`): Delayed shadow replica pipeline (`rtl/core/mosaic_lockstep_pair.sv`) implementing a configurable `SHADOW_DELAY`-stage delay line (`default = 2` cycles) across all 15 canonical observation points (`pc-control-flow` through `architectural-output`), joint replica reset/drain sequencing, and debug-entry lockstep capability withdrawal.
- **`I-089`** (`lockstep.comparator_containment`): Fail-closed lockstep comparator (`rtl/core/mosaic_lockstep_checker.sv`) checking all 15 observation points between delayed primary bundles and shadow replica bundles, immediately asserting `o_store_release_block`, `o_mmio_block`, `o_coh_pub_block`, and `o_priv_commit_block` on the mismatch cycle and latching sticky fault telemetry (`o_mismatch_vec`, `o_first_fault_point`, `o_first_fault_pc`).
- **`I-090`** (`lockstep.ecc_and_watchdogs`): Shared-domain SECDED ECC (`(72,64)` Hamming + overall parity), end-to-end CRC-8/ATM interconnect frame checker, monotonic reset/clock/quiescence epoch sequence monitor, and forward-progress / drain-timeout watchdogs (`rtl/core/mosaic_lockstep_protect.sv`).
- **`I-091`** (`lockstep.i091_acceptance_gate`): Integrated Stage 9 safety acceptance gate (`sim/unit/tb_stage9_lockstep_checker.cpp`).
- **`V-081`** (`lockstep.v081_dcls_equivalence`): DCLS delayed-stream equivalence and joint drain verification (`sim/unit/tb_stage9_lockstep_pair.cpp`).
- **`V-082`** (`lockstep.v082_fault_injection_coverage`): Single-point fault injection campaign across all 15 canonical observation points (`0..14`), verifying 100% single-cycle detection and fail-closed containment (`sim/unit/tb_stage9_lockstep_checker.cpp`).
- **`V-083`** (`lockstep.v083_shared_domain_faults`): Exhaustive 64-bit single-bit flip SECDED correction (`64/64`), double-bit flip uncorrectable containment, link CRC corruption detection, epoch sequence violation detection, and watchdog timeout containment (`sim/unit/tb_stage9_lockstep_protect.cpp`).
- **`V-084`** (`lockstep.v084_common_mode_audit`): Common-mode diversity and debug-withdrawal audit (`sim/unit/tb_stage9_lockstep_pair.cpp`).

## Verification Summary (`p0` & `p3`)

| Package | Registered Case | RTL Module | Driver | `p0` / `p3` Verdict | Checks | Cycles | Negative Mutant Controls |
|---|---|---|---|---|---:|---:|---|
| `I-088` | `lockstep.shadow_delay_equivalence` | `rtl/core/mosaic_lockstep_pair.sv` | `sim/unit/tb_stage9_lockstep_pair.cpp` | `PASS` | 11 | 10 | `MOSAIC_LOCKSTEP_MUTANT_ZERO_DELAY`, `MOSAIC_LOCKSTEP_MUTANT_LEAK_SHADOW_BUS` |
| `I-089` | `lockstep.comparator_containment` | `rtl/core/mosaic_lockstep_checker.sv` | `sim/unit/tb_stage9_lockstep_checker.cpp` | `PASS` | 43 | 31 | `MOSAIC_CHECKER_MUTANT_MASK_MISMATCH`, `MOSAIC_CHECKER_MUTANT_STUCK_DUAL_RAIL`, `MOSAIC_CHECKER_MUTANT_NO_CONTAINMENT` |
| `I-090` | `lockstep.ecc_and_watchdogs` | `rtl/core/mosaic_lockstep_protect.sv` | `sim/unit/tb_stage9_lockstep_protect.cpp` | `PASS` | 72 | 430 | `MOSAIC_PROTECT_MUTANT_IGNORE_ECC`, `MOSAIC_PROTECT_MUTANT_IGNORE_PARITY`, `MOSAIC_PROTECT_MUTANT_DISABLE_WATCHDOG` |
| `I-091` | `lockstep.i091_acceptance_gate` | `rtl/core/mosaic_lockstep_checker.sv` | `sim/unit/tb_stage9_lockstep_checker.cpp` | `PASS` | 43 | 31 | Shared with `I-089` |
| `V-081` | `lockstep.v081_dcls_equivalence` | `rtl/core/mosaic_lockstep_pair.sv` | `sim/unit/tb_stage9_lockstep_pair.cpp` | `PASS` | 11 | 10 | Shared with `I-088` |
| `V-082` | `lockstep.v082_fault_injection_coverage` | `rtl/core/mosaic_lockstep_checker.sv` | `sim/unit/tb_stage9_lockstep_checker.cpp` | `PASS` | 43 | 31 | Shared with `I-089` |
| `V-083` | `lockstep.v083_shared_domain_faults` | `rtl/core/mosaic_lockstep_protect.sv` | `sim/unit/tb_stage9_lockstep_protect.cpp` | `PASS` | 72 | 430 | Shared with `I-090` |
| `V-084` | `lockstep.v084_common_mode_audit` | `rtl/core/mosaic_lockstep_pair.sv` | `sim/unit/tb_stage9_lockstep_pair.cpp` | `PASS` | 11 | 10 | Shared with `I-088` |
