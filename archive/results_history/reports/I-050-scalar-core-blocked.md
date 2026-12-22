# I-050 — scalar Core FP acceptance blocked

The parent reached the unchanged three-consecutive-rebuild stop condition for
`fp.precise_flags_and_boxing` under p2. No fourth attempt is authorized.
Historical p0/component evidence is retained, but I-050 is removed from current
delivery; no full F/D claim follows from the new arithmetic implementation.

## Rebuilds

1. SV build failed: the standalone TLB in `mosaic_core_tb` did not name the new
   `xl_htinst_o` output. The unused V=0 debug output was explicitly disconnected.
2. C++ build failed: the new fused scenario used a `const RunResult`, while its
   `Slot` accessor invokes the mutable memory model. The local result was made
   mutable; no accessor or memory contract was changed.
3. Clean build completed and the program exited **1**: **215 checks, 8 failures,
   8 phases**. First failure: `wrong-path: exactly the faulting load trapped at
   0x0000000080000044 (got 0 trap(s))`. Remaining failed checks concern in-flight
   squash, flags/destination invisibility, and FS-state observations.

The runtime report lists no failed fused/sqrt checks. This is not a PASS for the
registered case, cancellation contract, FS-state contract, full F/D, or RVA23.
The cause of the failing old scenarios has not been resolved under this stop.

## Reproduction

Command: `python3 tools/run_unit.py --profile p2 --case fp.precise_flags_and_boxing`.
The earlier p2 invocation was rejected by the case's p0-only registration and
never built; it is not counted as a rebuild. Registration was expanded to the
four implementation profiles before the three actual rebuild attempts.

`results/replays/scalar_core_fp_stop/third.json` preserves the final result,
full runtime log, exact build command, binary SHA-256 and the three-attempt
history. `results/unit/fp.precise_flags_and_boxing/p2/` retains the result and log.
Continue independent H/MMU, resource topology, QoS and reference work. Freeze
this acceptance case and its scalar FP repairs until the stop is explicitly
resolved; do not substitute a reduced PASS case.

## User-authorized retry

The user explicitly lifted this retry stop; failure evidence remains historical.
Parent replaced the obsolete RAM-misalignment trap stimulus with an aligned
out-of-RAM access fault (RAM misalignment is legally served under Zicclsm), and
removed whole-mstatus/default and optional read/store dirty-policy pins.
The actual FS field/destination-write consumer and full scalar program now pass
p2:212checks/8phases. Full F/D and I-050 delivery are not restored.

The control campaign exposed two acceptance defects: a post-handler FU counter
was incorrectly described as proof of in-flight state at the squash, and the
FS-dirty control expected obsolete wording. Cancellation proof is being placed
at the actual FP-unit boundary; Core retains architectural flags/destination
checks. No incidental counter failure is repinned as a semantic control PASS.

## 2026-10-06 — precise-state package acceptance restored

Parent clean registered Core runs PASS on p0/p1/p2/p3:
**223 behavioral checks, eight phases**. FS-Off proof now uses defined operands
and destinations, two exact illegal traps, preserved trap privilege, a rejected
CLINT load with **zero accepted MMIO reads**, and destination readback before
the arithmetic retry. FMV.X.W checks sign extension rather than the FPR's NaN box.
FMA/sqrt, dynamic rounding, boxing, committed flags and wrong-path invisibility
remain exercised.

Five Core state controls have recorded defines, distinct binaries, exit1 and
named consumer failures. Real FP2 engine controls independently catch executing/
held cancellation, missing parallel issue and wrong completion identity.
The singleton engine case cannot adjudicate the last two controls; its uncaught
campaign is not accepted. Registered p0 engine baseline also PASSes.
Evidence: `results/controls/precise_fp_integration/scalar_fp_state.json` and
`scalar_fp_engines.json`.

I-050 is restored to delivery. The original three failures remain historical
under `resolved_blocks`; this does not close V-050/V-051, external full F/D
conformance/ACT, I-093 or the same-build RVA23 release matrix.
