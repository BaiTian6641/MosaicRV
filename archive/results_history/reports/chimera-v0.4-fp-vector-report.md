# Project Chimera v0.4 L1 Generic Programmable Frontend — FP, Vector & Performance Report

## 1. Executive Summary

Project Chimera v0.4 extends the `R01`-compliant (`0` hardcoded external ISA opcodes) L1 generic programmable frontend across [`rtl/core/mosaic_chimera_{parsevm,cbc,microvm,ctrl,top}.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_chimera_top.sv) (`5,730` RTL lines vs `3,634` in v0.3) and [`spec/chimera_idl.json`](file:///Users/flare/MosaicRV/spec/chimera_idl.json) (`version 0.4.0`), adding:
1. **IEEE-754 `f32`/`f64` Scalar Floating-Point** (`FP_IEEE754_F32_F64`, `HW_CAPS` bit 6): `32 x 64b` `GuestFPBank`, `fp_aux5`/`fp_rm`, `FP_DELTA_N=2` atomic delta log, `UOP_FP_OP`/`UOP_FLOAD`/`UOP_FSTORE`, reusing [`mosaic_fpu.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_fpu.sv).
2. **128-bit Vector / SIMD** (`VEC_SIMD_128B`, `HW_CAPS` bit 7): `32 x 128b` `GuestVecBank`, `vl`/`vsew`/`vmask`, `VEC_DELTA_N=2` + `DELTA_LOG_MAX_VSTORES=1`, `UOP_VSET_CFG`/`UOP_VINT_OP`/`UOP_VFP_OP`/`UOP_VREDUCE`/`UOP_VLOAD`/`UOP_VSTORE` (with lane-wise IEEE-754 `f32`/`f64` routed through shared `mosaic_fpu`).
3. **Frontend Streaming Optimizations**: `32B` 4-beat sequential Instruction Line Buffer (`IBUF_PREFETCH`, `HW_CAPS` bit 4) with `coh_inv_valid_i`/`coh_inv_addr_i` invalidation (`I10_IBUF`), plus zero-bubble `FAST_DONE_FOLD` (`HW_CAPS` bit 5).

Both [`fixed32_isa.json`](file:///Users/flare/MosaicRV/packs/chimera/fixed32_isa.json) (`Pack A v0.4.0`, `hash=0xd4e2d2ae`) and [`varlen_cisc_isa.json`](file:///Users/flare/MosaicRV/packs/chimera/varlen_cisc_isa.json) (`Pack B v0.4.0`, `hash=0xc36c5d90`) compile cleanly with [`pack_compiler.py`](file:///Users/flare/MosaicRV/tools/chimera/pack_compiler.py), pass **`12/12`** compiler negative controls, pass **`95`** checks in `chimera.core_units` + **`81`** checks (`1,216` dynamic golden commits) in `chimera.dual_isa_mvp`, prove **`57/57`** `abc pdr` invariants in [`formal/chimera_invariants.sby`](file:///Users/flare/MosaicRV/formal/chimera_invariants.sby), and catch **`10/10`** Chimera RTL negative-control mutants.

---

## 2. Architectural Evolution: v0.3 -> v0.4

| Area | v0.3 Baseline | v0.4 Upgrade | Key Invariants / Hardware Limits |
|---|---|---|---|
| **Scalar FP State & Math** | Integer/flags only | `32 x 64b` `GuestFPBank`, `fp_aux5`, `fp_rm`, `FP_DELTA_N=2`, `UOP_{FP_OP,FLOAD,FSTORE}`, NaN-boxing support | `R01`, `I06_FP_VEC` atomic rollback (`FP_PARTIAL_COMMIT` blocked) |
| **128b Vector / SIMD** | Not implemented | `32 x 128b` `GuestVecBank`, `vl`/`vsew`/`vmask`, `VEC_DELTA_N=2`, `DELTA_LOG_MAX_VSTORES=1`, `UOP_{VSET_CFG,VINT_OP,VFP_OP,VREDUCE,VLOAD,VSTORE}` | `R01`, `I06_FP_VEC` 2-beat fault rollback (`VEC_NO_ROLLBACK` blocked) |
| **Shared FPU Reuse** | N/A | Single read-only `mosaic_fpu u_fpu` inside `mosaic_chimera_microvm` serves scalar & lane-wise `f32`/`f64` (`UOP_FP_OP`, `UOP_VFP_OP`, `UOP_VREDUCE`) | Zero duplicated IEEE-754 datapath |
| **32B Line IBUF (`IBUF_PREFETCH`)** | Per-instruction unbuffered fetch | `32B` 4-beat sequential line buffer in `mosaic_chimera_top` + coherence invalidation (`coh_inv_valid_i`) | `I10_IBUF` (`IBUF_STALE_COH` blocked), eliminates redundant warm IMEM reads |
| **Zero-Bubble Fold (`FAST_DONE_FOLD`)** | Extra turnaround cycle on `EXPANSION_DONE` | Folds `EXPANSION_DONE` completion into immediate next-PC issue (`o_fast_fold_ctr_o`) | Reduces warm continuous-stream CPI (`Pack B`: `23.92 -> 14.17`) |

---

## 3. Compiled Dual-ISA v0.4 Pack Utilization

From [`sim/unit/chimera_compiled_packs.h`](file:///Users/flare/MosaicRV/sim/unit/chimera_compiled_packs.h) (`req_caps = 0x000000ff`, `magic = 0x43484d33`):

| Pack | `pack_hash` | CAM Used | ParseVM Used (Worst / Budget) | Templates | MicroVM Used (Worst / Budget) | v0.4 FP/Vec Rules Highlight |
|---|---|---:|---:|---:|---:|---|
| **Pack A (`fixed32_isa v0.4.0`)** | `0xd4e2d2ae` | `32 / 32` | `61 / 64` (`28 <= 32`) | `50 / 64` | `253 / 256` (`64 <= 64`) | `FADD_S`, `FADD_D`, `FMUL_D`, `FMADD_D`, `FCMP_D`, `FLDR_D`, `FSTR_D`, `VADD_32`, `VMUL_32`, `VFADD_S`, `VREDSUM_32`, `VLD_128`, `VST_128` |
| **Pack B (`varlen_cisc_isa v0.4.0`)** | `0xc36c5d90` | `32 / 32` | `63 / 64` (`47 <= 48`) | `30 / 64` | `256 / 256` (`60 <= 64`) | `FPV_FP_ALU`, `FPV_VEC_ALU`, `FMADD_D`, `FPV_MEM_M0`, `FPV_MEM_M1` (3B/4B variable-length FP/SIMD encodings) |

---

## 4. Verification, Formal Proofs & Performance Metrics

### 4.1 Compiler, Oracle, R01, Unit & Formal Summary

| Check / Tool | Observed Result | Scope Verified |
|---|---|---|
| `python3 tools/chimera/isa_oracles.py --self-test --check-r01` | **PASS** (`r01_files=5`) | Zero hardcoded external ISA tokens in 5 Chimera RTL files; independent Python oracles verified (`PackA dir=31, rand=266`; `PackB dir=34, rand=260`) |
| `python3 tools/chimera/pack_compiler.py --self-test --verify` | **PASS** | `12/12` static negative controls rejected; deterministic C++ header byte-match |
| `chimera.core_units` ([`tb_chimera_core.cpp`](file:///Users/flare/MosaicRV/sim/unit/tb_chimera_core.cpp)) | **PASS** `checks=95 cycles=1062` | ParseVM watchdog, CBC auth/coh, MicroVM FP/Vec & delta-log units, ctrl lifecycle |
| `chimera.dual_isa_mvp` ([`tb_chimera_dual_isa.cpp`](file:///Users/flare/MosaicRV/sim/unit/tb_chimera_dual_isa.cpp)) | **PASS** `checks=81 cycles=59986` | `1,216` dynamic golden commits across Pack A (`(31+266)*2`), Pack B (`(34+260)*2`), and `PackB_CleanReset_Directed` (`34`), plus live `Pack A <-> Pack B` switch & `I06_FP_VEC` 2nd-beat fault rollback on `VLD.128` |
| `sby -f formal/chimera_invariants.sby` | **PASS** (`abc pdr`, `PRV=57`, `rc=0`) | Formal property proof covering MicroVM commit auth / rollback, CBC isolation, ctrl quiesce, ParseVM bounded steps |

### 4.2 Cold vs. Warm CBC & Continuous Int+FP+Vec Stream Performance (`CHIMERA_DUAL_ISA_METRICS`)

| Metric Group | Pack A (`fixed32_isa`) | Pack B (`varlen_cisc_isa`) | Observation |
|---|---:|---:|---|
| **Single-Insn Cold PVM -> Warm CBC** | `88 -> 60` cyc (`-31.8%`) | `101 -> 63` cyc (`-37.6%`) | CBC bypasses ParseVM parse loop on repeated PCs |
| **Single-Insn Cold CAM -> Warm CBC** | `38 -> 36` cyc (`-5.3%`) | `66 -> 62` cyc (`-6.1%`) | 1-cycle CAM already skips ParseVM |
| **Dynamic Corpus Avg (PVM / CAM / Warm CBC)** | `64@77.78c` / `177@32.72c` / `56@35.45c` | `82@74.70c` / `170@26.17c` / `42@28.62c` | Loop-heavy macros hit Warm CBC vs uncached ParseVM |
| **Continuous Int+FP+Vec Stream (Cold -> Warm)** | `22.25 -> 22.00` CPI (`c_imem=8`, `w_imem=0`, `ibuf=8`, `fold=8`, `w_cbc=17`) | `23.92 -> 14.17` CPI (**-40.8%**, `c_imem=5`, `w_imem=0`, `ibuf=11`, `fold=6`, `w_cbc=13`) | Warm stream achieves `0` IMEM reads via 32B IBUF; Pack B sees large CPI drop from `FAST_DONE_FOLD` + CBC, whereas Pack A stream CPI stays macro-bound (`~22c`) due to multi-cycle `FMADD_D`/Vec micro-ops |

### 4.3 Chimera RTL Negative-Control Mutant Matrix (`10/10` Caught)

Every mutant rebuilt and executed against `chimera.core_units` (`shipping`: `PASS checks=95 cycles=1062`), exiting `1` with differing failure signature:

| Mutant Define | Target Invariant | Observed Outcome |
|---|---|---|
| `MOSAIC_CHIMERA_MUTANT_NO_STEP_CAP` | `I16` (ParseVM `MAX_STEPS` watchdog) | `exit=1` (`RESULT FAIL ... checks=95 cycles=1427`) |
| `MOSAIC_CHIMERA_MUTANT_IGNORE_MODE` | `ModeKey` isolation | `exit=1` (`RESULT FAIL ... checks=95 cycles=1049`) |
| `MOSAIC_CHIMERA_MUTANT_CBC_SKIP_PERM` | `I10` (live `exec_perm_ok_i`) | `exit=1` (`RESULT FAIL ... checks=95 cycles=1062`) |
| `MOSAIC_CHIMERA_MUTANT_CBC_STALE_PAGE` | `I13`/`I15` (SMC page invalidation) | `exit=1` (`RESULT FAIL ... checks=95 cycles=1054`) |
| `MOSAIC_CHIMERA_MUTANT_PARTIAL_COMMIT` | `I06` (integer AtomicMacro rollback) | `exit=1` (`RESULT FAIL ... checks=95 cycles=1062`) |
| `MOSAIC_CHIMERA_MUTANT_SPEC_MMIO` | `I04`/`I05` (no speculative store/MMIO) | `exit=1` (`RESULT FAIL ... checks=102 cycles=1062`) |
| `MOSAIC_CHIMERA_MUTANT_BAD_ACTIVATE` | `I11` (`macro_inflight` & `cbc_inv_ack` barrier) | `exit=1` (`RESULT FAIL ... checks=95 cycles=1058`) |
| `MOSAIC_CHIMERA_MUTANT_IBUF_STALE_COH` | `I10_IBUF` (`coh_inv_valid_i` invalidation) | `exit=1` (`RESULT FAIL ... checks=95 cycles=1060`) |
| `MOSAIC_CHIMERA_MUTANT_FP_PARTIAL_COMMIT` | `I06_FP_VEC` (`GuestFPBank`/`fp_aux5` rollback) | `exit=1` (`RESULT FAIL ... checks=95 cycles=1062`) |
| `MOSAIC_CHIMERA_MUTANT_VEC_NO_ROLLBACK` | `I06_FP_VEC` (`GuestVecBank`/`vcfg` rollback) | `exit=1` (`RESULT FAIL ... checks=95 cycles=1062`) |

---

## 5. Scope Boundaries & Physical Disclaimer

- **Explicit v0.4 Boundaries**: Chimera v0.4 is verified as an isolated L1 frontend subsystem (`mosaic_chimera_top`) rather than wired inline into `mosaic_core`'s native RV64GCV fetch pipeline; single-issue macro execution saturates near `32/32` CAM and `253..256/256` MicroVM SRAM capacity on the dual-ISA sample packs; OS page-table walking, multi-hart intra-frontend coherence, and full Linux/SPEC ISA completeness remain outside L1 scope.
- **Physical Disclaimer ([`docs/validation-plan.md`](file:///Users/flare/MosaicRV/docs/validation-plan.md) §10.3)**: All cycle and CPI measurements are functional Verilator (`5.052`) counts; post-route FPGA/ASIC Fmax, area, and power remain unmeasured.
