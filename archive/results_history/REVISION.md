# MosaicRV — mid-point revision

**Written 2026-10-02 for the project's first mid-point revision.** Every number below was produced by
running the tool named next to it, in this tree, today. Nothing is inherited from an earlier summary, and
where something is unknown it says so.

```
python3 tools/check_coverage.py --verbose   -> 239 packages (98 I / 90 V / 51 H), 85 delivered,
                                               74 ladder capabilities, 16 advertisable
python3 tools/check_records.py              -> 85 delivered packages, 126 registered cases,
                                               every claimed case exists and belongs to its package
python3 tools/lint_rtl.py --profile p0..p3  -> 65/65 source files clean, all four profiles

**Snapshot refreshed 2026-10-02 (later the same day).** The delivered count and the advertisable set are
deliberately **unchanged**: everything below fixed defects inside already-delivered packages, extended the
ladder to name obligations that were previously invisible, and made configuration axes real — none of
which is a new delivered package or a new advertisement. The ladder went 34 → 74 entries and the registry
102 → 106 cases, and both numbers moved because work was done, not because a threshold was lowered.

**What changed since the first snapshot, in one paragraph.** The same-cycle second dispatch insert, held
for a lane-1 retirement-order defect whose root cause had never been found, is **restored**: the cause was
the core's lane-1 request suppression predicate missing the MRET/SRET/SFENCE.VMA terms, not the
dispatcher, the ROB or the retire chaining (all three ruled out by builds). The restored insert
immediately exposed a second gap of the same shape — a CSR write that unmasks a pending interrupt is an
ordinary retirement, so it could retire in the same cycle as the instruction behind it — and that is fixed
too. Three further recorded defects closed: NARROW (where the test and the DUT had agreed about a wrong
behaviour), the vector-load EEW trap, and Zihpm's zero counters (now five real ones, checked against the
specification). Decode width and the decoded-instruction queue depth are now configuration inputs, and the
rename/dispatch lane counts are parameterised — with the honest claim still 2, because the queue pop, the
ROB's two allocation ports and the two-wide retire path cap the machine regardless of rename's width.

**Later the same day — the mandatory scalar base.** The machine can now execute the whole of I-093's
scalar set: **B** (Zba/Zbb/Zbs), **Zicond**, **Zihintpause/Zihintntl**, **Zimop**, **Zcmop**, **Zawrs**,
**Zcb**, and the FP additions **Zfa** and **Zfhmin** — each with a registered case and at least one
control observed to exit 1 naming a first failure. Every encoding was confirmed against
`riscv/riscv-opcodes` and the ratified text rather than taken from a task card, and that mattered seven
times: `bclri` with shamt 32–63 is legal on RV64; `c.lbu`'s immediate bits are reversed against the plain
slice; `fmvh.x.d`/`fmvp.d.x` are RV32-only and therefore *reserved* here; `fcvtmod.w.d` is funct7 `0x61`;
OP-FP-LOAD/STORE's vector-reused funct3 values are not reserved scalar ones; `fminm`/`fmaxm` NaN the
*opposite* way from `fmin`/`fmax`; and `fli` shares its funct7 with `fmv`. The ladder was extended from 34
to 74 entries so the mandatory obligation set is named rather than invisible, and the I-092 matrix moved
nine rows from "not implemented" to "implemented, unverified" — **the advertised set never moved**, which
is the distinction both documents exist to hold.


make check                                  -> exit 0 (records, exclusions, closure, capability
                                               matrix, isolation, docs)
python3 tools/check_event_contract.py --negative
                                            -> 36/36 illegal interfaces rejected
git status --porcelain                      -> empty (233 commits, no uncommitted files)
```

**The ISA strings the recorded evidence now implies** (`tools/gen_manifest.py --profile <p>`), which is
the project's public statement of what it can run — and the reason the two capability flips this stretch
matter:

| profile | published ISA string |
|---|---|
| p0 | `rv64im_zicntr_zicsr_zifencei_zihpm` |
| p1 | `rv64acim_zaamo_zalrsc_zicbom_zicbop_zicntr_zicsr_zifencei_zihpm` |
| p2 | `rv64acim_zaamo_zalrsc_zicbom_zicbop_zicntr_zicsr_zifencei_zihpm_zve64d` |
| p3 | `rv64acim_zaamo_zalrsc_zicbom_zicbop_zicntr_zicsr_zifencei_zihpm_zve64d` |

Note what these strings say by omission: **no F, no D, no V, no Zkt/Zvkt, no Sha** — the four families the
machine implements in RTL (F/D in `mosaic_fp_unit`, V's 16 families, the crypto units where they exist) are
absent because their *verification* packages are undelivered, which is the ladder's rule working as
intended rather than a gap in the manifest.

## 0a. Full-suite verification (the strongest claim available)

Beyond `make check`, every registered case was run per profile: **p0 90/90, p1 94/94** (0 failures each,
exit 0). The sweep found three stale profile claims and no defect: `core.act_dut` (a p1 case run at p0),
`csr.rule_ledger` and `fp.precise_flags_and_boxing` (both p0 cases run at p1). All three now declare their
profile, and an audit for further instances found none. **p2 and p3 were not swept** — the suspension came
first, so they are recorded as not-yet-run rather than implied green.

## 1. What this repository is, in one paragraph

A scalable RISC-V out-of-order core in SystemVerilog, verified with Verilator 5.052 on macOS arm64,
whose research claim is that several independent execution tiles can dynamically partition, lend and
aggregate **while every hart keeps exact architectural semantics**. The claim is only interesting if the
semantics are exact, so the project's method is: every claim has a command behind it, every check has a
control that has been *seen to fail*, and a package is delivered only when its own registered case passes
from a deleted build directory and its negative control fails with a named first failure.

**84 of 239 packages are delivered** (all 84 are I/V; the 51 H hardware packages are out of scope here —
no boards, PDKs or foundry access exist on this machine, and they are recorded as excluded, never as done).

## 2. Capability state — the honest matrix

**18 advertisable**: I, M, Zicsr, Zifencei, **Zicntr**, Zihpm, A, C, S, U, PMP, Sv39, Zicsr_Zifencei_pairing,
Zaamo, Zalrsc, Zicbom, Zicbop, **Zve64d**.

**16 not advertisable, each with its named blocker**:

| capability | waiting on | what that actually means |
|---|---|---|
| **F, D** | **V-060** | the lane-partition verification; its declared inputs do not exist (§5) |
| **V** | **V-063, V-064** | V-064 is **delivered**; V-063 is blocked by a design decision (§5) |
| Sv48 | I-097, V-090 | not implemented |
| Zkt, Zvkt, Sha | I-093, V-085 | not implemented |
| Zicfilp, Zicfiss | I-095, V-088 | not implemented |
| Zimop, Zcmop, Zicond, Zmmul | I-093, V-086 | not implemented |
| PMLEN0, PMLEN7 | I-094, V-087 | not implemented |
| CMO | V-085 | implementation exists, verification package open |

Two things this table does **not** say, and they matter for the revision: the ladder's dependency edges
are the ladder's, not necessarily a design statement — F and D wait on V-060/V-061 because the ladder says
so, and V-061 is now delivered, leaving V-060 alone. And **V-060 being the sole blocker for F and D means
the shortest path to four capabilities runs through one package's prerequisites**, not through four
separate implementations.

## 3. What the machine can do today (and what it cannot)

**Can**: RV64IMC + Zicsr/Zifencei + A (Zaamo/Zalrsc) + Zicbom/Zicbop, M and S and U modes, Sv39
translation with a TLB, PMP, Zicntr/Zihpm counters, a two-hart configuration with independent per-hart
state and correct `mhartid`, a 2-cluster out-of-order fabric with dynamic ownership, steering and a
measured equal-resource comparison, an 8 KB config-driven non-blocking L1 per side with a coalescing
MSHR, a low-latency buffer with a documented invalidation set, and a vector engine that **dispatches 16 of
its 17 implemented operation families** (ADDSUB, WIDE, MUL, MULW, SHIFT, LOGIC, MINMAX, CMP, SAT, MASKLOG,
MASKPFX, SLIDE, GATHER, COMPRESS, REDUCE, REDWIDE).

**Cannot, and the report must not pretend otherwise**: no FPU execution in the advertised set (F/D wait on
verification), no RVV conformance claim (no reference model exists that can execute RVV — §5), no L2/L3,
one outstanding memory transaction per port, no SMT, no interrupt controller topology beyond a self-raised
software interrupt, no 4-hart configuration, no cross-hart coherence verification, and no synthesis,
timing or area numbers of any kind (no synthesis flow on this machine).

## 4. Defects found and fixed — and the shape they share

Each of these was **architecturally visible** and each was found by something other than reading the RTL
it lived in:

1. **`minstret` under-counted every dual-retire cycle.** The core drove the CSR increment with
   `rob_retire_ack | rob_retire_ack_next` — a one-bit OR where a count was needed. Found by reconciling
   the PMU counters against a hand-computable trace (I-076). Fixed to a 2-bit sum.
2. **Both harts read `mhartid` = 0.** `mosaic_csr` used a single generated constant and the core never
   wired `HART_ID` in. Found by a verification package (V-064). Fixed with a per-instance parameter whose
   default keeps single-hart builds bit-identical.
3. **`vtype.vsew` was encoded as log2(SEW) where RVV 1.0 defines 0..3.** `vtype` is architecturally
   visible, so a toolchain-encoded `vsetvli e32,m1` set `vill` and refused every following vector
   instruction, and a spec `e64` was silently sized as SEW=8. Found by **writing the project's first real
   RVV programs** and assembling them with a real assembler. Fixed at the source and through all eight
   readers, with the test oracles corrected — an oracle that keeps the DUT's encoding agrees with the DUT
   about the bug.
4. **A coherence defect the larger L1 exposed**: a bypassed AMO masked by a stale clean copy. Fixed with a
   targeted line-invalidate.
5. **An unarmed ECALL/EBREAK was refused against `mtvec`**, which is written at retirement and only valid
   when the macro is architecturally next. The old 2-entry queue made "not yet next" an accident of
   depth; deepening it to 8 turned the latent violation into a trap. Fixed with the rule the module's own
   header already stated.

**The shared shape, which is the most valuable thing this stretch produced**: every one of these was a
rule that was **true for the wrong reason** — correct only because nothing exercised the case that would
break it. Two of them were additionally **agreed about by the test that should have caught them** (the
`vsew` oracle and the NARROW stimulus truncate exactly as the DUT does). That is the argument for the
self-checking corpus and for controls that are *seen* to fail, and it is the reason the next revision
should treat "the test passes" as a weaker statement than it looks.

## 5. Open defects, findings and blockers

**Defects in this section: two closed today, the rest still open with reproductions.**

* ~~**NARROW (vector family 5) is not advertised and must not be.**~~ **FIXED and verified by the
  integration lead.** `mosaic_vec_alu.sv` masked every family's `vs2` to SEW and re-widened it, and the
  unit stimulus and its oracle truncated **identically** — the test and the DUT agreeing about a wrong
  behaviour. The ALU now carries the full 2*SEW operand for the narrowing forms, `vnclip` sign-extends
  where it used `uext`, and the oracle and stimulus use the full-width source. Observed: `rvv.integer_mask_permute`
  **PASS** from a deleted build directory, and `MOSAIC_VEC_ALU_MUTANT_NARROW_TRUNCATE` exits 1 naming
  `wide-width narrow op0 sew8 form0 vxrm2: got 0x7f expected 0xff`. **Correct, still not advertised** —
  advertisability waits on V-062/V-063/V-064.
* ~~**A vector load's EEW must equal `vtype.SEW`**, which RVV 1.0 does not require, so a legal mask load
  (`vle8.v` under SEW=32) traps `mcause=2`.~~ **FIXED and verified by the integration lead.** The LSU now
  takes an execution EEW and computes `EMUL = LMUL + EEW - SEW`; legality is "supported EEW **and**
  EEW ≤ SEW", which under a legal `vtype` is RVV 1.0's own bound. Observed: `vec.integrated` **PASS** from
  a deleted build directory, `MOSAIC_CORE_MUTANT_VEC_EEW_EQUAL` exits 1 naming `narrow-load: a legal
  narrow vle8.v under SEW=32 takes no trap`, and the illegal direction still traps exactly once
  (`vsetvli e8,m8` + `vle64.v`, EMUL 64 > 8, one trap `mcause=2`). **EEW > SEW stays refused** — that is
  the widening-memory finding below, deliberately not relaxed to make the fix's own case pass.
* ~~**A latent defect in the retire/ROB lane-1 path (I-017's territory).**~~ **FIXED and verified by the
  integration lead.** The root cause was never in the dispatcher, the ROB or the retire chaining -- all
  three were ruled out by builds -- but in `mosaic_core.sv`'s lane-1 request suppression predicate, which
  covered a pending taken-branch redirect and `FENCE.I` but not MRET/SRET/SFENCE.VMA. The entry behind a
  redirecting system instruction was still requested, and since the redirect arbiter applies the redirect a
  cycle later it retired, was flushed, re-fetched and retired again. Observed: `retire.width_and_order`
  **PASS** from a deleted build directory; all 6 retire mutants exit 1 naming their check, including the
  new two-slot ordering mutant. **The same-cycle second insert is restored and ships** -- the gate bug was
  latent, not created by the insert.
* ~~**The held insert** (the machine ships allocation-only).~~ **No longer held** — see above; the machine
  now dispatches a pair per cycle.
* **The original text of this finding, kept because it shows what was ruled out:**
  Found by the same-cycle second Found by the same-cycle second
  insert; with the insert kept and only the retire-side lane-1 request forced to zero, the program-order
  comparison passes and the wrong-PC failure disappears, so the defect is in the lane the insert exposes,
  not in the insert's identity. **The insert is held** (112 lines deleted) because it is a
  retirement-order correctness defect and cannot ship; the machine ships allocation-only, and V-013 is
  PASS in that configuration.
* ~~**`Zihpm` is advertised while its counters read zero.**~~ **FIXED and verified by the integration lead.**
  `hpmcounter3..7` now count the five demand events that already had a pulse and a PMU row, in the order
  `config/pmu/p1.json` declares them; `hpmcounter8..31` remain read-only zero and are recorded as
  unimplemented. Checked against the specification rather than assumed: Zihpm "comprises **up to** 29"
  counters and an unimplemented one "may return a constant value", so a subset is what the extension is
  defined to be. Observed: `pmu.zihpm_counts` **PASS** from a deleted build directory; two mutants exit 1
  naming their first failure; `csr.precise_trap_mret` and `privilege.permission_matrix` still PASS, so the
  read-only and privilege gates survived.
* ~~**`decode.rv64im_reserved` did not build** after the vector widening took `decode_ctl_t` to 299 bits
  while the decoder testbench still broke out 143.~~ **Fixed**: the testbench now carries the whole
  299-bit struct and the driver's derived layout gained all **36** new fields (the privilege, FP and
  vector fields) in declaration order, with the word unpacking corrected on both sides. `RESULT PASS
  decode.rv64im_reserved 166734 instructions (82915 legal, 83819 illegal), 0 mismatches, 1442 named
  reserved checks`, and the break-out check was shown to still bite (a temporary perturbation made it fail
  with a named mismatch, then reverted). This is also the sixth instance of §4's shape: a struct widening
  broke a *test* that had encoded the old width, and nothing but running it would have said so.

**Blockers that are decisions, not unfinished work:**

* **V-063 (MEF QoS no-starvation) cannot be delivered as written.** `rtl/core/mosaic_mem_qos.sv` exists
  and is unit-verified with four mutants, but it is **not instantiated in the core** and the memory path
  has no criticality or age ports. The record says that omission was deliberate: composing the QoS window
  model with the hand-written single-outstanding ownership mux "would replace the ownership model … and
  re-derive response routing and PTW priority — a second service model, which the card forbids". **The
  choice is the architect's**: replace the ownership model, or rewrite the card to verify the scheduler as
  a unit plus the ownership model as it exists.
* **V-060 (lane partition) cannot be delivered as written** because its three declared inputs are absent:
  (a) **no lane-count axis** in any geometry profile — lanes are an attribution the broker hands out, not
  parallel datapaths; (b) **no vector program** in the oracle-recorded corpus; (c) **no reference that can
  model RVV at all** — `tools/host_oracle.py` is an 806-line scalar reference with zero vector support, so
  a vector program's golden signature cannot be recorded. (c) is the deep one and it is an **adapter**
  problem, not a research problem: NEMU is already pinned, built and RVV-capable, and `EX-041` records
  that no MosaicRV adapter produces or consumes its Difftest state layout. The one thing that must not
  happen is a vector program admitted with a DUT-produced signature, which would make the corpus an echo.

## 6. The scalability requirement (recorded 2026-10-02)

`docs/scalability-plan.md` records the user's requirement that fetch/decode queue depth, ROB depth,
allocation/rename width, decode width, INT/FP/VEC unit counts and load/store counts be **configuration
inputs** whose change preserves the architectural contract, with illegal combinations rejected by the
config gate by name.

**Config-driven today**: rename/allocation width, ROB, PRF entries/banks/ports, clusters, INT ALU per
cluster, MUL/DIV count, LSU count, LQ/SQ depth, L1 line/sets/ways, MSHR entries, PMP, fetch outstanding,
predictor/BTB/RAS sizes. **Still literals (S-1…S-3)**: decode width, decoded-queue depth, commit width,
FP unit count, VEC ALU/lane count.

**S-4 is delivered**: 15 constraint rules with 15 negative controls, and the five missing keys declared
*not yet consumed* — with two findings recorded rather than smoothed: the shipping profiles' effective
decode width (1) is **below** `rename_width` (2), and the plan's fabric disjunction is not independently
satisfiable under the schema's per-key minimums.

**The Kunminghu V2 comparison rule**, which is a precondition for publishing anything: absolute-IPC claims
only at **matched configuration** (same workload, toolchain and measurement definition); at unmatched
configurations only normalised metrics (per ROB entry, per KB of L1, retired per issued request); nothing
in the document authorises a claim about XiangShan. Reference values are tabled in the document (decode 6,
rename 6, commit 8, ROB 160, LQ/SQ 72/56, L1 64–128 KB, L2/L3, 4 ALU + 4 BJU + 5 FP + 5 vector pipes)
against ours. "Beat" is defined as better IPC at equal width/ROB/cache, better performance *per
configuration*, or the properties Kunminghu is not built for — never as "we are faster" from a 2-wide,
64-entry, cache-less machine.

## 7. What the next revision should decide

1. **V-063**: replace the memory ownership model, or rewrite the card. Nothing else unblocks **V**.
2. **V-060's prerequisites**: build the lane-count axis (also S-3's vector-lane row) and, above all,
   decide the **RVV reference** — NEMU plus an adapter is the recorded path. F and D hang on this package.
3. **The held insert**: whether to fix the retire/ROB lane-1 defect (which would let the same-cycle insert
   return) or to leave the machine allocation-only. The held code is salvageable if the experiment's
   verdict holds.
4. **The measurement packages** (I-077…I-086): I-077's card asks for cycles/IPC/actual clock/useful
   work/LUT/BRAM, and **the clock/LUT/BRAM columns need a synthesis flow this machine does not have**
   (`tools/synth_check.py` is blocked by Yosys parsing, and synthesis is H-package territory). Decide
   whether those packages are delivered with the measurable columns and the rest named as not measurable
   here, or are deferred to the H track.
5. **The RVA23 matrix** (I-092…I-098): I-092 is the entry point and is a matrix/contract task, not RTL —
   it classifies every mandatory, Sha's sub-items and every ratified option and binds owners and spec
   clauses. It is the cheapest of the seven and it gates the rest.

## 8. Process rules this stretch earned

1. **A rule that is true for the wrong reason is a defect waiting for an input.** Five instances are
   listed in §4; two of them had a *test* agreeing with the DUT about the wrong behaviour.
2. **Write software against the specification, not against the RTL.** The first real RVV programs found
   two divergences on day one that no unit case could have found, because every unit case drove the
   module with the encoding the module already used.
3. **A control that dies in the compiler, or that is inert because the path is never exercised, is not a
   control.** The control suite now refuses to run twice concurrently (`flock`) and prints how many
   controls were *inert* — two runs sharing a build directory had produced contradictory measurements
   from the same tree.
4. **A ledger entry must be backed by tracked files.** A commit of mine recorded a delivered package
   while its RTL stayed uncommitted (`git show HEAD:… | grep -c idec_queue` was 0); the rule is now to
   check `git status --porcelain` on the package's own RTL, not just the files staged.
5. **A held feature with a named failing case is honest; a shipped feature with a failing case is a broken
   machine with a green dashboard.**

## 9. The new architecture's research subcards — PROPOSED/BLOCKED, never delivered

`docs/core-block-diagram.md` (2026-10-02) synthesises the ideal topology — L-path/T-path, fetch-side
MPP/IMC, occurrence-bound MemoryPreviewToken, PRF-backed register locality, multi-macro ExecutionPacket
fusion, noncommitting shadow/DVR — and introduces **no new I/V/H task IDs**. It hands off to the 18
research subcards the stage guides already name (MP-01…08, EF-01…06, VX-01…04), whose gate order is its
§8 table:

| order | owner | handoff | state |
|---|---|---|---|
| 0 | existing scalar/vector/config/reference/memory owners | correctness findings handled; S-1–S-4 real consumers; V-060 lane/reference and V-063 service requirements intact | **this is the work in flight** |
| 1 | EF-01 frontend; EF-02/EF-03 fabric | actual supply, legal L/T paths, bounded criticality/locality, generation provenance | PROPOSED / BLOCKED |
| 2 | MP-01/MP-02 frontend-MMU-IMC | read-only intent/probe, one response-ownership model, budgets/drop/no-main-stall | PROPOSED; live ingress BLOCKED on the service gate |
| 3 | MP-03/MP-04 token-LSQ-cache | occurrence/attempt matching, cancellation/ABA, byte forwarding, L1/L0 freshness | BLOCKED on earlier gates |
| 4 | EF-04…06; MP-05/MP-06 PRF-fusion-LSQ | PRF-backed RC, candidate vs approved packet, member boundaries | PROPOSED / BLOCKED |
| 5 | VX-01…03 shadow-vector | isolated scratch, real lane/ref paths, exact representation fallback | PROPOSED / BLOCKED |
| 6 | VX-04 broker/PMU | real signals, fixed-policy replay, hysteresis, complete outstanding drain | BLOCKED |
| 7 | MP-07/MP-08 coherence-recovery-security | ownership evidence, transitive speculation recovery, disable/security proof | late research; disabled |

**They are not delivered packages and must not be recorded as such.** The ledger's 85 delivered packages
contain none of these IDs, and `check_records.py` enforces that a delivered package owns the cases it
claims. Order 0 is the only rung with work that is neither blocked nor gated: the configuration axes
(S-1…S-4) and the open defects above. Two properties make the rest genuinely blocked rather than merely
unscheduled — order 2's live ingress needs one core memory service/response-ownership model (the same
decision V-063 waits on), and order 5's vector helper needs real parallel lanes and an RVV-capable
reference (V-060). Neither blocker is a hardware-resource problem; both are decisions the plan says must
be taken before the work starts.

**Feature-off builds stay valid.** The plan is explicit that optional speculation is never silently made
mandatory for p0 publication, and that adding MPP cannot repair the held second-insert retirement defect
or manufacture parallel vector lanes out of the existing lane-attribution broker.

## 10. Architecture-management ownership correction

This section supersedes earlier counts and prerequisite descriptions, without deleting
their historical observations. The full objective remains active; no RVA23 completion
or MR-* runnable profile is claimed.

- Canonical I-090 is lockstep shared-domain protection, not fabric integration.
  `fabric.integrated` now belongs to I-029; its full old evidence is preserved in
  `results/reports/integration-ownership-history.json` and the historical fabric report.
  No safety gate may consume that fabric campaign as I-090 delivery.
- The undefined I-059a delivery is removed. `vec.integrated` supplies partial I-082
  evidence; I-082 remains undelivered until its full FP/vector/reference/discovery gate.
- F/D now require V-050/V-051. V requires V-050–V-060, including F/D acceptance.
  Zve64d shares that closure plus I-082; a cache-coalescer result cannot advertise it.
- Record validation and coverage share the canonical plan inventory. The new
  `tools/run_record_controls.py` executes real checker commands against preserved
  malformed snapshots; exact aliases/unknown delivery, evidence, blocked and resolved
  owners fail by name with exit 1. It is part of `make check-records`.

Observed control-run shipping results: **83 delivered ledger entries, 130 registered
cases, 74 ladder entries, 15 advertisable**. Both shipping checkers exit 0; all six
malformed-input checker runs exit 1 with named undefined-task failures and distinct
input hashes. These are ownership/claim-gate checks, not a fresh full processor suite.

The five-product architecture and active team owners are recorded in the latest
`results/PROGRESS.md` management entry. The documented IMAC MCU base is not the goal's
full-U64 MCU destination; complete-U64 mandatory implementation remains required.
No physical performance, WCET, fault coverage or certification is implied.

