# Project Chimera v0.3 L1 Generic Programmable Frontend — Architecture Evolution & Verification Report

## 1. Architectural Evolution: v0.2 -> v0.3

Project Chimera v0.3 transitions the programmable frontend from a sequential ParseVM-only prototype to a bounded, transactionally switchable L1 generic ISA frontend (`R01`: zero hardcoded external ISA opcodes in RTL) defined in [spec/chimera_idl.json](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w4-chimera-packs-354af273/spec/chimera_idl.json) and implemented across `rtl/core/mosaic_chimera_{parsevm,cbc,microvm,ctrl,top}.sv`.

| Evolution | Subsystem | v0.2 Baseline | v0.3 Architecture | Invariants / Enforcement |
| :--- | :--- | :--- | :--- | :--- |
| **Evo 1: Hybrid Parallel Masked-CAM** | [mosaic_chimera_parsevm.sv](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w4-chimera-packs-354af273/rtl/core/mosaic_chimera_parsevm.sv) | Sequential multi-cycle ParseVM only | 32-entry Parallel Masked-CAM SRAM (`(bytes & mask)==pattern && (mode_key & mode_mask)==mode_val`, lowest-index deterministic priority) + 4x16b generic field extractors + 64-entry ParseVM fallback (`MAX_STEPS=128`) | `R01`, `I16` bounded ParseVM termination watchdog (`FAULT_PARSE_STEP_LIMIT`) |
| **Evo 2: Dual-Layer `AtomicMacro` Delta Log** | [mosaic_chimera_microvm.sv](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w4-chimera-packs-354af273/rtl/core/mosaic_chimera_microvm.sv) | Direct register writes / non-atomic macro steps | Dual-layer speculative Delta Log (`DELTA_LOG_MAX_WRITES=4` slot deltas with combinational RAW bypass `slot_commit_val_c` + `DELTA_LOG_MAX_STORES=1` buffered store) committed atomically at `UOP_EXPANSION_DONE` | `I04`/`I05` (no store/MMIO emission before `EXPANSION_DONE`), `I06` (1-cycle full rollback on fault/trap/redirect) |
| **Evo 3: Universal `aux6` + `UOP_BIT_PERMUTE_PACK`** | [mosaic_chimera_microvm.sv](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w4-chimera-packs-354af273/rtl/core/mosaic_chimera_microvm.sv) | Fixed or ISA-coupled condition flags | Generic 6-bit arithmetic aux tuple `aux6 = {C, V, Z, S, even_low_byte, half_carry}` + 32-bit LUT-driven `UOP_BIT_PERMUTE_PACK` with selective bit-enable mask | `R01`: maps identically to Pack A `NZCV[31:28]` and Pack B `RFLAGS{OF@11, SF@7, ZF@6, AF@4, PF@2, CF@0}` |
| **Evo 4: MPP CBC Advisory Intent Hint** | [mosaic_chimera_cbc.sv](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w4-chimera-packs-354af273/rtl/core/mosaic_chimera_cbc.sv), [mosaic_chimera_top.sv](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w4-chimera-packs-354af273/rtl/core/mosaic_chimera_top.sv) | Decode cache stored template ID & fields only | Template descriptor `mem_intent` metadata (`is_store, size_log2, base_is_field/base_sel, disp_is_field/disp_sel/imm`) resolved at refill and exported on CBC hit via `mpp_hint_*_o` | Advisory hint only; cleared on `inv_all`, `coh_inv_valid_i`, `!exec_perm_ok_i`, `redirect_i` |
| **Evo 5: Coherence-Backed CBC & Transactional Switch** | [mosaic_chimera_cbc.sv](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w4-chimera-packs-354af273/rtl/core/mosaic_chimera_cbc.sv), [mosaic_chimera_ctrl.sv](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w4-chimera-packs-354af273/rtl/core/mosaic_chimera_ctrl.sv) | Static or unsynchronized decode cache | 32-entry (16-set x 2-way PLRU) unrenamed CBC keyed by `{va_pc, asid, pack_hash, decode_epoch, mode_key, phys_page, code_gen}`, live `exec_perm_ok_i` gate, `coh_inv` selective physical-page invalidation, and `STAGE->VALIDATE->ACTIVATE` quiesce barrier | `I09` (no PRF/ROB/SpecEpoch), `I10` (live exec perm), `I11` (drain + `cbc_inv_ack` before epoch increment), `I13`/`I15` (SMC page invalidation), `R16` (preserve active pack on failed validate) |

---

## 2. `P00-02` Minimal-Essential Footprint (MEF) Audit

1. **Zero Hardcoded External ISA (`R01`)**: All 5 Chimera RTL modules contain zero RISC-V, ARM64, or x86 opcodes or register aliases; `fixed32_isa.json` (writable `R0`, `W`/`X` views, `NZCV`, `LDR_POST`) and `varlen_cisc_isa.json` (1..6B variable-length CISC, `0x66` prefix, `ModeKey`, partial 16b `UOP_MASK_MERGE`, `RFLAGS`, `REG += [BASE+DISP]`) compile purely into generic CAM, ParseVM, Template, and MicroVM tables.
2. **Bounded Hardware Table Footprint** (frozen in [spec/chimera_idl.json](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w4-chimera-packs-354af273/spec/chimera_idl.json)):
   - ParseVM CAM: `32` entries (`5 x 64b` words/entry); ParseVM SRAM: `64 x 64b`; `PARSEVM_MAX_STEPS = 128`.
   - CBC: `32` entries (`16 sets x 2 ways`); zero physical rename tags (`I09`).
   - MicroVM Template Table: `64 x 64b`; MicroVM SRAM: `256 x 64b`; `GuestStateBank`: `32 x 64b`; `TempSSA`: `16 x 64b`; Delta Log: `4` slot writes + `1` buffered store; `MICROVM_MAX_STEPS = 128`.
3. **Dual-Layer Compiler + Hardware Validation**: [pack_compiler.py](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w4-chimera-packs-354af273/tools/chimera/pack_compiler.py) statically rejects equal-priority CAM overlaps, shadowed CAM rules, undefined opcodes/caps, cyclic/unbounded ParseVM CFGs (`ParseStepBudget`), and cyclic/over-budget MicroVM paths (`ShortExpansionMax` & Delta Log limits) before emission into [chimera_compiled_packs.h](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w4-chimera-packs-354af273/sim/unit/chimera_compiled_packs.h). At runtime, `mosaic_chimera_ctrl` independently enforces manifest magic (`0x43484D33`), hash equality, `hw_caps_i` compatibility, and table budgets during `XCMD_VALIDATE`.

### Compiled Dual-ISA Pack Utilization

| Pack | `pack_hash` | CAM Used | ParseVM Used / Worst / Budget | Templates | MicroVM Used / Worst / Budget |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Pack A (`fixed32_isa`)** | `0xfffb8011` | `23 / 32` | `61 / 64` (worst `28 <= 32`) | `37 / 64` | `227 / 256` (worst `64 <= 64`) |
| **Pack B (`varlen_cisc_isa`)** | `0x7ab7fdfd` | `32 / 32` | `60 / 64` (worst `47 <= 48`) | `26 / 64` | `217 / 256` (worst `61 <= 64`) |

---

## 3. Verification Summary

### 3.1 Toolchain, Compiler, and Oracle Self-Tests
- `python3 tools/chimera/isa_oracles.py --self-test` (and `--seed 42`): **PASS (`rc=0`)** — independent Python decoders (`Fixed32Oracle`, `VarlenCiscOracle`) validated on directed streams, `>= 249` (Pack A) / `>= 267` (Pack B) randomized dynamic instructions, and fault/boundary cases.
- `python3 tools/chimera/pack_compiler.py --self-test`: **PASS (`rc=0`)** — `9/9` negative controls rejected (equal-priority CAM overlap, shadowed CAM rule, undefined cap/ParseVM/MicroVM opcodes, ParseVM CFG cycle, `ParseStepBudget` overflow, `ShortExpansionMax` overflow, Delta Log `> 4` writes, plus CLI subprocess returning `rc != 0` on ambiguous overlapping pack).
- `python3 tools/chimera/pack_compiler.py --verify`: **PASS (`rc=0`)** — deterministic regeneration matches [chimera_compiled_packs.h](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w4-chimera-packs-354af273/sim/unit/chimera_compiled_packs.h) byte-for-byte.
- Strict C++ syntax lint (`c++ -std=c++17 -Wall -Wextra -Wshadow -Werror -fsyntax-only`) on [tb_chimera_dual_isa.cpp](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w4-chimera-packs-354af273/sim/unit/tb_chimera_dual_isa.cpp): **PASS (`rc=0`)**.

### 3.2 Core Smoke, Formal k-Induction, and Dual-ISA Runtime Switch Results
- **Core Smoke ([tb_chimera_core.cpp](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w4-chimera-packs-354af273/sim/unit/tb_chimera_core.cpp))**: `RESULT PASS chimera.core_smoke checks=51 cycles=459` (Verilator 5.052 `--x-assign unique --x-initial unique`).
- **Formal k-Induction ([chimera_invariants.sby](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w4-chimera-packs-354af273/formal/chimera_invariants.sby))**: `sby -d build/w4_packs/formal -f formal/chimera_invariants.sby` (`mode prove`, `depth 16`, `smtbmc --nopresat z3`) -> **`DONE (PASS, rc=0)`** (`basecase: pass`, `induction: pass` in `431s`, proving `I04`/`I05`, `I06`, `I10`, `I11`, `I16`).
- **Dual-ISA Runtime Switch ([tb_chimera_dual_isa.cpp](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w4-chimera-packs-354af273/sim/unit/tb_chimera_dual_isa.cpp))**: `Vmosaic_chimera_top` compiled **once** ->
  - `--seed 1`: **`RESULT PASS chimera.dual_isa checks=69 cycles=62888`**
  - `--seed 42`: **`RESULT PASS chimera.dual_isa checks=69 cycles=62888`**
  - Dynamically verified **1,112 instruction commits** per run against independent Python oracle expectations (`(18 directed + 249 randomized) x 2` for Pack A CBC ON/OFF + `(21 directed + 268 randomized) x 2` for Pack B CBC ON/OFF), plus live `Xchimera` `R16` failure preservation, `I11` slow-macro drain barrier across `Pack A -> Pack B`, `I06` multi-write `LDR_POST` & `REG += [BASE+DISP]` fault rollback, `I10` permission revoke, `I13`/`I15` SMC page invalidation, `ModeKey` decode separation (`0x10` vs `0x11` vs `0x99`), and `I04`/`I05` non-speculative MMIO write gating.

### 3.3 Measured Cold-CAM / Cold-ParseVM vs. Warm-CBC Cycle Performance

| ISA Pack | Measurement Mode | Cold ParseVM (cycles) | Cold CAM (cycles) | Warm CBC Hit (cycles) | Warm Speedup vs. Cold ParseVM / Cold CAM |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Pack A (`fixed32_isa`)** | Single-Insn Apples-to-Apples (`EOR` PVM / `LDR` CAM) | `91` | `44` | `61` (`EOR`) / `36` (`LDR`) | `-30c` (`-33.0%`) / `-8c` (`-18.2%`) |
| **Pack A (`fixed32_isa`)** | Corpus Average (`n=71` PVM, `140` CAM, `56` CBC) | `80.38` | `56.18` | `45.70` | `-34.68c` vs. PVM |
| **Pack B (`varlen_cisc_isa`)** | Single-Insn Apples-to-Apples (`3B ADD_MEM` PVM / `6B ADD_MEM` CAM) | `106` | `70` | `64` (`3B`) / `64` (`6B`) | `-42c` (`-39.6%`) / `-6c` (`-8.6%`) |
| **Pack B (`varlen_cisc_isa`)** | Corpus Average (`n=65` PVM, `182` CAM, `42` CBC) | `93.23` | `23.25` | `42.79` | `-50.44c` vs. PVM |

*(Note: In Pack B corpus averages, `Cold CAM` averages `23.25` cycles because short-expansion `NOP`/`JMP`/`Jcc` instructions hit CAM, whereas loop-body `ADD_MEM`/`SUB`/`XOR` macros hit ParseVM cold and CBC warm.)*

### 3.4 Chimera RTL Negative-Control Mutant Verification (`tb_chimera_dual_isa.cpp`)

| Mutant Macro | Target Invariant | Observed Result |
| :--- | :--- | :--- |
| `-DMOSAIC_CHIMERA_MUTANT_PARTIAL_COMMIT` | `I06` (AtomicMacro rollback on faulting `LDR_POST`) | **`rc=1`** (`RESULT FAIL ... checks=69 cycles=62888`) |
| `-DMOSAIC_CHIMERA_MUTANT_CBC_SKIP_PERM` | `I10` (live `exec_perm_ok_i` CBC gate) | **`rc=1`** (`RESULT FAIL ... checks=69 cycles=62888`) |
| `-DMOSAIC_CHIMERA_MUTANT_BAD_ACTIVATE` | `I11` (`macro_inflight_i==0` & `cbc_inv_ack_i` barrier) | **`rc=1`** (`RESULT FAIL ... checks=86 cycles=37488`) |
| `-DMOSAIC_CHIMERA_MUTANT_SPEC_MMIO` | `I04`/`I05` (no store/MMIO prior to `EXPANSION_DONE`) | **`rc=1`** (`RESULT FAIL ... checks=163 cycles=62888`) |
| `-DMOSAIC_CHIMERA_MUTANT_CBC_STALE_PAGE` | `I13`/`I15` (SMC physical-page invalidation) | **`rc=1`** (`RESULT FAIL ... checks=69 cycles=62882`) |
| `-DMOSAIC_CHIMERA_MUTANT_IGNORE_MODE` | `ModeKey` isolation in CAM & ParseVM | **`rc=1`** (`RESULT FAIL ... checks=73 cycles=38005`) |

---

## 4. Explicit L1 MVP Compatibility & Claim Boundaries

- **Enforced (`R01`)**: Zero external ISA logic is hardcoded in Chimera RTL; all ISA semantics live in compiled packs loaded via `Xchimera`.
- **Verified L1 MVP Envelope**: Single-issue macro-step integer subsets (`<= 16B` fetch window, `<= 4` extracted fields, `<= 4` guest-slot writes and `<= 1` buffered store per macro, `32 x 64b` GuestStateBank, up to `128` steps/VM) demonstrated across two distinct ISAs (`fixed32_isa` and `varlen_cisc_isa`) switched live on identical RTL.
- **Explicit Non-Claims**: This L1 MVP does **not** claim or verify IEEE-754 floating-point (`F`/`D`/`x87`), SIMD/vector extensions (`RVV`/`AVX`), multi-hart hardware coherence inside the Chimera frontend itself, OS page-table walking / privilege-ring CSR/IDT trap execution, unverified `MOSAIC_CHIMERA_MUTANT_NO_STEP_CAP` under `tb_chimera_dual_isa` (covered separately by `tb_chimera_core` + `chimera_invariants.sby`), or full Linux/SPEC ISA completeness.
