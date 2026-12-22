# I-055 — blocked after three clean registered-case rebuild failures

Parent acceptance, p2, `rvv.fp_flags_reduction`, seed1. This report supersedes the live delivery claim, not the preserved historical ten-family results.

| Attempt | Observed result | Preserved evidence |
|---:|---|---|
| 1 | Build FAIL: undeclared `fmt` in the new square-root oracle cross-check | `results/replays/vector_fp_full/compile_before.json`, artifact17951 |
| 2 | Exit -6, no RESULT: legacy single-precision VF inputs lacked FLEN64 NaN boxes; new fixture LMUL was uninitialized; a host-only discriminator incorrectly demanded an exact arithmetic pair differ | `results/replays/vector_fp_full/runtime_before.json`, `runtime_before.log` |
| 3 | Exit1, RESULT FAIL;16331 checks,53 failures,94767 cycles | `results/replays/vector_fp_full/third.json` |

The first third-attempt failure is `fpnew widearith op3.vv sew32 l0 rm0 vs0 vl4 e2 trace flags ----X expected -----`. Further failures include `.w` flag expectations, merge/tail state and move behavior. No complete accepted vector FP result follows from source implementation, worker smoke, lint, or the previously passing scalar arithmetic consumer.

The user-required stop condition is met: surface, record blocked, skip elsewhere. No fourth rebuild is permitted under the unchanged instruction. I-055 is removed from `delivered_tasks`; its old evidence remains historical. F/D/V/RVA full claims remain gated. The full objective is not narrowed or completed.

Reproduction, only after an explicit instruction resolving the stop condition:

```
python3 tools/run_unit.py --profile p2 --case rvv.fp_flags_reduction
```

Build provenance: `build/p2/unit/rvv.fp_flags_reduction/build_command.txt`; the parent deleted that case's build directory before each of the three attempts. `results/replays/vector_fp_full/third.json` preserves the final result, binary hash and command. Current source is retained for review; no warning/exception was suppressed and no failed check was repinned to force PASS.

## User-authorized retry and bounded leaf acceptance

The user explicitly lifted this retry stop for I-026/I-050/I-055/I-093;
`local://AcceptanceRetryAuthorization.txt` preserves the authorization.
The historical failure above is not deleted or relabeled PASS.

Parent corrected independent oracle errors (widened arithmetic NX, negative
finite REC7, move/merge/prestart semantics), drove real aliased source registers,
launched the held packet with exec_valid, and compared sticky flags by set union.
The full15-family p2 leaf now PASSes16336checks/94817cycles. All4 existing controls
rebuild independently, differ, carry their recorded -D, exit1 and name the failure.
Evidence: `results/controls/vector_fp_full/summary.json`.

This is bounded leaf acceptance, not full Core V. Pooled routing, Core selectors,
scalar-FP moves, normative agnostic alternatives and new-family controls remain
under integration. I-055 is not yet restored to delivery; full-profile claims stay gated.

## Expanded parent leaf verification

After the vector implementation lane finished its leaf/pool edits, the parent
independently reran the full leaf: p2 PASS **17554 checks / 98960 cycles**,
15 families. The old conversion sweep had skipped RTZ/ROD suboperations; the
expanded sweep and VL0/prestart/agnostic/alias consumers now exercise them.
Agnostic elements accept only retained-old or all-ones, not arbitrary data.

All **11** leaf controls rebuild independently, differ, record their -D,
exit1 and name the consumer failure. Added controls cover fused third-source/
sign roles, merge polarity, scalar boxing, reciprocal estimates, widened
subtraction and round-to-odd. Evidence:
`results/controls/vector_fp_full/expanded.json`.
Core selectors/state legality remain under independent integration/review,
and pooled new-family/Core acceptance is not inferred from this leaf result.
I-055 remains unaccepted; no full V/RVA advertisement.

## 2026-10-06 — vector packet/flag package acceptance restored

Parent p0/p2 leaf PASS: **17554 checks,15 families,98960 cycles**. All11 current
leaf controls rebuild independently and differ, exit1, and identify their first
consumer failure. Actual p2 Core PASS: **173 behavioral checks,six phases**;
all3 Core controls catch capability refusal, lost committed flags and FS-Off
bypass. Scalar moves use one exact vector register independently of LMUL.

The shared-VRF pool also PASSes the new fused/widening/scalar/sqrt/merge and
cancel/relaunch cells. Two fixture errors were corrected from the norm:
the .vf form was not driven, and the overlap FMA constants used the wrong old
element. A real RTL defect discarded NV when a narrow signalling NaN was
quietened during promotion. Per-element suboperation flags now survive through
the final flag trace and macro pending merge; flush discards them. The independent
widening-FMA model also retains the conversion's signalling-NaN NV.

Evidence: `results/controls/precise_fp_integration/vector_fp_leaf.json`,
`vector_fp_core.json`, and the registered pool/Core result records.
I-055 is restored as packet/precise-flag implementation acceptance. Whole V,
full reference state transfer, V-050..V-060, I-082/I-093 and mandatory same-build
RVA23 acceptance are not inferred. Historical failures remain under resolved_blocks.
