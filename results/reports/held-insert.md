# V-013: the same-cycle second insert — root cause, fix, and restoration

**Verdict: the root cause is found and fixed; the same-cycle second insert is
restored and ships. Two-wide allocation and the depth-8 decoded queue ship with
it, and `retire.width_and_order` passes at p0 and p1.**

The root cause is **not** in the dispatcher's insert ordering, the ROB's two-slot
occupancy/head update, or the retire stage's acknowledgement chaining. It is one
line up from all three: the core's **lane-1 suppression predicate**
(`rob_retire_req_next`, `rtl/core/mosaic_core.sv:6898`). It suppressed lane 1
when the head was a taken branch whose redirect was pending, and when the head
was a FENCE.I — but not when the head was any *other* system instruction that
redirects: **MRET, SRET, SFENCE.VMA**. In the cycle such an instruction retires,
the entry behind it is wrong-path (MRET/SRET resume at mepc/sepc) or about to be
re-fetched after the teardown (SFENCE.VMA), and must not retire. It did retire,
and the redirect — which the arbiter registers and the machine applies one cycle
later (`rtl/core/mosaic_redirect_arb.sv:352`) — then flushed it and it was
re-fetched and retired again: **a duplicate retirement**, which is the
retirement-order break V-013 exists to catch.

The previous version of this report recorded the defect as localised to the
"retire/ROB lane-1 path" and the root cause as *not found*. The localisation was
correct in the sense that lane-1 retirement is necessary for the failure; the
missing line was the lane-1 *request* gate in the integration, not the retire or
ROB module. The rest of this file keeps the historical isolation evidence and
adds the resolution.

## 1. The failing configuration, reproduced

The insert was deleted (not ifdef'd) before this work, so it was first
reconstructed in full (`rtl/core/mosaic_dispatch.sv`, 2143 lines, 39
`head1_fire`/`c0_from_h1`/`c1_from_h1` tokens — the count the earlier report
recorded for the pre-deletion file). With the reconstruction in place and the
core **unfixed**, the registered case reproduces the recorded signature exactly,
from a deleted build directory:

```
$ rm -rf build/p0/unit/retire.width_and_order
$ python3 tools/run_unit.py --profile p0 --case retire.width_and_order
FAIL retire.width_and_order       verdict=FAIL exit=1
$ cat results/unit/retire.width_and_order/run.log
CHECK FAILED: the retirement stream follows the program-order model: event 110 pc -- expected pc 0x00000000800001c0 (retire), got 0x0000000080000014 (pc 0x0000000080000014 id 0x0000000000003bcc seq 110 lane 1 at cycle 527)
RESULT FAIL retire.width_and_order contract violated: cycle 527: the retirement stream follows the program-order model: event 110 pc: expected pc 0x00000000800001c0 (retire), got 0x0000000080000014 (pc 0x0000000080000014 id 0x0000000000003bcc seq 110 lane 1 at cycle 527)
```

`0x800001c0` is word 112 of the case's program — `addi s1, x0, 0x777`, the
instruction the trap handler resumes at. `0x80000014` is word 5 — the MRET's
fall-through, a wrong-path instruction already retired once at the start of the
program. So the machine retired an instruction that the redirect it was
generating in that very cycle was about to discard.

The isolation table from the earlier report is unchanged and still holds: the
depth-8 decoded queue and two-wide **allocation** do not break V-013
(`-DMOSAIC_DISPATCH_MUTANT_NO_INSERT` and the extended `NO_PAIR` pass); the
same-cycle second insert is the trigger; and forcing the retire-side lane-1
request low makes the program-order comparison pass. What that classification
could not name was *which* condition in the lane-1 path breaks.

## 2. Root cause: instrumented to a named condition, signal and cycle

The failure is a lane-1 event in the cycle a system instruction at the head
retires. Instrumenting `rob_retire_ack_next` (a temporary `$display` in
`mosaic_core.sv`, since removed) with the gate restored to FENCE.I-only gives,
on p0 / seed 1:

```
V13DIAG comb cycle=523 head_pc=0000000080000010 head1_pc=0000000080000014 ack1=1 ack0=1 req_next=1 sys_head=1 mret=1 sret=0 sfence=0 fence_i=0 redir_pend=0 occupied=11
```

Read out: at core cycle 523 (testbench cycle 527), the head is the MRET at
`0x80000010` (`sys_head=1`, `sys_mret_q=1`), the entry behind it is the
wrong-path fall-through at `0x80000014`, `rob_retire_req_next` is **1** (lane 1
is requested), `rob_retire_ack` is 1, and `rob_retire_ack_next` is 1 — so lane 1
leaves the ROB. `head_sys_redirect_pending` is **0**: the bug, since the only
term in the gate was `sys_head && sys_fence_i_q`.

With the fix applied and the same instrumentation, the case passes and there is
**no lane-1 acknowledgement in any cycle whose head is an MRET** (the grep for
`ack1` lines with `mret=1` is empty). That is the before/after pair.

Why the insert exposes it: the failure needs the wrong-path instruction behind
the MRET to be *complete* in the MRET's retirement cycle. With the insert held,
dispatch is one macro per cycle and that entry is not ready in time, so the
redirect flushes it before it can retire; with the insert present, the pair
enters the issue queues together and the entry is ready — the latent gate bug
becomes visible. The bug is latent, not created by the insert.

## 3. The fix

`rtl/core/mosaic_core.sv`, the lane-1 request gate (line 6895):

```systemverilog
  assign head_sys_redirect_pending = sys_head &&
                                     (sys_mret_q || sys_sret_q ||
                                      sys_fence_i_q || sys_sfence_vma_q);
  assign rob_retire_req_next = ret_req[1] && !head_pending_taken &&
                               !head_sys_redirect_pending &&
                               !store1_pmp_deny_c && !st_lane1_blocks_c && !st_fault1_c;
```

This is the FENCE.I rule (I-037) generalised to every system instruction that
redirects, which is exactly the set `sys_redir_req_valid` names. A trap needs no
term here: `trap_decision` already asserts `rob_flush_pulse` in its own cycle, so
lane 1 cannot retire in it. The signal `head_fence_i_pending` is renamed
`head_sys_redirect_pending` (declaration at `mosaic_core.sv:1217`).

## 4. What was restored in `mosaic_dispatch.sv`

The full same-cycle second insert, reconstructed from the deletion and verified
against the failing build's generated model:

* `head1_valid`/`head1` (`q_mem[1]`), the lane-1 operand fetch (`bank_of_src1`,
  `h1_need_s1/s2`, `h1_b1/b2_free`, `h1_rd1/rd2`, `h1_s1/s2_ok`, `h1_s1/s2_rdy`,
  `h1_s1/s2_val`) and the lane-1 eligibility `h1_ins_ok`;
* `head1_fire = head_fire && h1_ins_ok`, `pop_n = head_fire + head1_fire`, the
  shift-by-2 queue update, and `push_at1`;
* the `c0_from_h1`/`c1_from_h1` operand muxing of the two cluster insert buses;
* the `ins_ctr` second term and the `pair_ctr` increment;
* the `MOSAIC_DISPATCH_MUTANT_NO_INSERT`, `NO_PAIR`, `H1_NO_CTRL` and
  `H1_ALWAYS_NOTREADY` diagnostic arms, live again.

One lint issue surfaced and was resolved: `head1_is_ctrl` is read only by the
`H1_NO_CTRL` diagnostic (a lane-1 entry can never be a control transfer —
`l1_eligible` excludes one — so the shipping guard has no control-class term),
so its declaration and assignment are now inside the `H1_NO_CTRL` `ifdef` rather
than unconditional. `python3 tools/lint_rtl.py --profile p1` is clean.

## 5. Re-verification

Every build below is from a deleted directory, on this tree, with the fix in
place.

| Item | Command | Observed |
|---|---|---|
| `retire.width_and_order` p0 | `run_unit.py --profile p0 --case retire.width_and_order` | **PASS** `checks=1211 events=119 retires=118 comparisons=967 dual=39 single=41 same_rd=1 trap_blocked=1 store_load=1 cycles=567 seed=1` |
| `retire.width_and_order` p1 | `run_unit.py --profile p1 --case retire.width_and_order` | **PASS** `checks=1221 events=119 retires=118 comparisons=973 dual=41 single=37 same_rd=1 trap_blocked=1 store_load=1 cycles=573 seed=1` |
| `core.corpus_sweep` p1 | `run_unit.py --profile p1 --case core.corpus_sweep` | **PASS** `programs=13 inputs=3 runs=39 pass=39 fail=0` |
| `csr.precise_trap_mret` p0 | `run_unit.py --profile p0 --case csr.precise_trap_mret` | **PASS** (MRET regression for the new gate) |
| `core.corpus_branch` p0 | `run_unit.py --profile p0 --case core.corpus_branch` | **PASS** |
| lint p1 | `python3 tools/lint_rtl.py --profile p1` | `lint: 65 source file(s) clean` |
| frontend controls p1 | `python3 tools/run_frontend_controls.py` | exit 0 — `required=3 caught=3 inert=0 (pair path exercised, alloc2_total=35, pairs_total=100)` |
| retire controls p0 | `python3 tools/run_retire_controls.py` | all 6 mutants caught, exit 1 each; 3 invisible probes unchanged |
| `-DMOSAIC_DISPATCH_MUTANT_NO_INSERT` (insert held) | retire-controls build harness, deleted dir | **PASS** `checks=1195 events=119 retires=118 comparisons=973 dual=28 single=63 cycles=573` |
| `-DMOSAIC_DISPATCH_MUTANT_NO_PAIR` (allocation and insert held) | retire-controls build harness, deleted dir | **PASS** same counters |

The frontend controls' pair-order mutant is **re-armed by the insert returning**:
the suite conditions it on the shipping run's own `pairs_total`, which is now
100, and it is CAUGHT (`MISMATCH +steering on stream retirement 313`).
`MOSAIC_DISPATCH_MUTANT_DROP_PAIR_TAIL` and `MOSAIC_RENAME_MUTANT_NO_BYPASS` are
still CAUGHT. The dual-slot retirement coverage the case requires is produced
(`dual=39` at p0, `dual=41` at p1).

## 6. The negative control for two-slot retirement ordering

`MOSAIC_ROB_MUTANT_SWAP_PAIR_ORDER` is registered in
`tools/run_retire_controls.py` as an RTL control. It places a two-wide group's
two macros in the wrong ROB slots, so the younger of the pair sits at the head
and retires first — program order inverted across the two-slot retirement. The
control harness deletes the build directory, builds with the `-D` in that
build's own command line, and requires exit 1 with the named check. Observed,
from a deleted directory:

```
MOSAIC_ROB_MUTANT_SWAP_PAIR_ORDER              rtl     1     OK
    sha256:  643cc1ad42f0f86883891701475c6daad118c4e6bb6adf63e25b3d57331150ed
    RESULT FAIL retire.width_and_order contract violated: cycle 413: the retirement stream follows the program-order model: event 71 pc: expected pc 0x0000000080000134 (retire), got 0x0000000080000138 (pc 0x0000000080000138 id 0x0000000000002437 seq 71 lane 0 at cycle 413)
```

Its observability is exactly the insert's: with the insert held the mutant was
inert (`pairs_total=0`), and it is caught now because the pair path runs.

## 7. Not covered

* **No synthesis, no formal proof, no waveform.** The claims are about the finite
  stimuli above, on this revision.
* **The pair path's throughput is not re-measured here.** `perf.equal_resource_compare`
  and the other performance cases are the integration lead's to re-run; the
  `pairs_total=100` in the frontend controls run is the same-tree evidence that
  the path engages.
* **The gate covers the redirecting system instructions, not "anything that
  redirects".** A future instruction that redirects without one of
  `sys_mret_q`/`sys_sret_q`/`sys_fence_i_q`/`sys_sfence_vma_q` would need a term
  here; the smallest next experiment if such a case appears is to add the
  instruction's class to `head_sys_redirect_pending` and re-run
  `retire.width_and_order`.
* **`results/reports/frontend-width.md`** still describes the held state and
  should be updated by its owner.
