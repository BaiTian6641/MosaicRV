# MosaicRV — architecture ownership, product family and delivery goal

## Decision and authority

The integration lead owns architecture, shared contracts, delivery decisions and local stage commits. Subagents own bounded implementation or verification lanes. `docs/` is the frozen specification; `config/status/implementation_status.json` is the delivery ledger. Candidate diagrams, profile JSON declarations, historical reports and a passing component case are not full-processor acceptance.

Ultimate software-visible target: **complete RVA23U64/RVA23S64**, with a configurable high-performance backend spanning low-latency scalar execution and distributed parallel throughput. The retained execution objective is every nonphysical I/V package: **98 implementation + 90 verification packages**. The **51 H-numbered physical FPGA/ASIC packages remain excluded from current execution**, not erased from the product/platform roadmap. The ISA H extension and mandatory Sha obligations are still in scope. No push, system installation or unauthorized corpus/golden change.

Native goal-controller recreation is unavailable: `xd://goal` returned `No such tool` and lists only ast_edit/debug/lsp devices. Tracking therefore uses this persistent roadmap, the active task list and the canonical ledger; no running native controller is claimed. The unchanged original objective is preserved at `local://UncappedGoalObjective.txt`. The user explicitly lifted acceptance-retry stops for I-026/I-050/I-055/I-093; failure evidence remains preserved. Other boundaries are unchanged.

## Architecture invariants

1. **Precise hart control:** independent PC, privilege/CSR, rename maps, ROB, LSQ ordering, exceptions and retirement for each architectural hart. Only this domain authorizes architectural register, CSR, store, MMIO and irreversible effects.
2. **Local L-path and distributed T-path:** keep short scalar dependencies local; distribute independent scalar, RVV and eligible cohort work over actual synthesized resources. Dynamic routing changes ownership, quota and placement, not hardware topology or pipeline registers.
3. **Durable completion:** accepted work retains identity and capacity until completion or acknowledged cancellation. PRF/VRF value visibility precedes wakeup; ROB/uOP/attempt/PRF/lease/translation generations retain separate meanings. Backpressure, wrap, replay and redirect must not lose, duplicate or misattribute effects.
4. **Memory authority:** demand, translation, permission, PMA/PMP, atomics, forwarding, fault and coherence rules remain binding under remote execution and aggregation. Preview/helper traffic cannot bypass permissions, consume protected demand capacity or authorize stores.
5. **RVV is architectural, lanes are physical:** physical engine/lane count must not change configured VLEN, logical vector state, restart prefix, mask/tail legality or architectural flags. Migration must drain/refuse when necessary.
6. **Distinct parallel environments:** transparent cohorts retain independent hart state; core fusion retains its separate distributed-state acceptance; MR-X explicit SIMT has a versioned kernel ABI and is neither ordinary RISC-V harts nor wider RVV.
7. **Research stays claim-scoped:** MPP/IMC, shadow/DVR, register-cache/Tile-L0, bounded execution fusion, exact compressed representations and adaptive control remain planned work. No speculative helper can commit. Defaults remain conservative until paired correctness/progress and matched-resource evidence passes.

Authority: `docs/architecture-review.md` §§1–3/9–11/15, `docs/core-block-diagram.md` §§1–5, stage-1 through stage-5 contracts.

## Five product destinations

All values below are **documented candidate sizing, not newly runnable configurations**. Existing executable geometry/profile names are p0–p3; they are internal bring-up/acceptance configurations, not the five finished products.

| User tier | Documented member and initial topology | ISA/product distinction | Product acceptance |
|---|---|---|---|
| 1. Lockstep | MR-S-DCLS: one logical hart, two independently computed replicas; 1-wide, ROB32, PRF64, one local cluster per replica. MR-S-TMR is a separately gated three-replica branch. | Base RV64IMAC/Zicsr/Zifencei, M/U Bare; no automatic F/D/V/RVA23 or SIL/ASIL claim. | First prove a single ordered replica. Then age-aligned consequential records, pre-effect compare/fail-closed authorization, exactly one external effect, synchronized inputs, independent fault response and defined fault model. I-087..I-091/V-081..V-084; physical/certification gates remain separate. |
| 2. Microcontroller | MR-MCU compact control member: 1-wide, ROB16, PRF64, one cluster, I/D TCM32/32KiB, simple serialized service. | Documented no-F/D/V base is **not RVA23U64**. The retained full-RVA23 MCU objective requires a separately named member with every mandatory F/D/V/Zvfhmin/Zkt/Zvkt/memory/discovery obligation and its resource cost. | Precise interrupts/timer/WFI, PMP, ROM/TCM capacity and DMA ownership, bounded service under contention. No deterministic-time claim from TCM alone. |
| 3. Edge | MR-EDGE E0: 2-wide, ROB64, PRF96; two L ALUs and one T tile with two 64-bit lanes; L1I/L1D16/16KiB. | E0 targets Zve64x, M/U Bare, not full V/RVA23. F/D/Zve64d and Linux/Sv39 are separately validated overlays. | Actual vector lanes, byte/state/restart equivalence, demand QoS, no-starvation and feature-off equivalence; useful work/bytes/cycles on edge workloads. |
| 4. Standard high-performance | MR-B4 balanced target: 4-wide, ROB128, PRF192; two latency islands plus two two-lane T tiles; full V target with VLEN256; L1I32KiB/L1D64KiB/L2 512KiB candidates. | Final application claim is a fully accepted RVA23S64 member, not merely RV64GCV. MosaicRV-K is the six-wide matched CPU comparison point. | Real frontend supply, precise multi-retirement, scalable operand/completion bandwidth, full ISA/VM/H/PMA/reference/discovery and fixed-mode correctness before adaptation. Cortex-A/X and Kunminghu comparison requires a reproducible matched workload/resource/measurement contract. |
| 5. Extreme performance | MR-X research destination: 8-wide CPU, ROB256, eight T tiles × eight 32-bit physical slices, resident 32-thread warps and workgroup memory. | A precise standard CPU hart plus a **separate explicit-SIMT kernel environment**. Physical aggregate bits are not VLEN; arbitrary RV64/Linux/CUDA/OpenCL kernel compatibility is not implied. | Launch/ABI/compiler/runtime, occupancy, divergence/reconvergence, register ownership, barriers/atomics, faults/preemption and independent kernel reference. Shared CPU/RVV/SIMT/helper resources require real quota/service accounting and measured roofline limits. |

Authority: `docs/configuration-plan.md` §§1–5/7–10, `docs/platform-plan.md`, `docs/stage-9-lockstep-safety.md`. Reduced compact/safety members remain separately named; none substitutes for the full standard-profile objective.

## Processor team and file ownership

| Lane | Responsibility | Current assignment / integration rule |
|---|---|---|
| Architecture / project lead | Product contracts, dependencies, shared interfaces, acceptance decisions and stage commits | Parent. Owns registry, delivery ledger, PROGRESS and final integration. |
| Product/system architect | Five product matrices, sizing versus runnable state, platform and safety boundaries | FiveProductComplianceReReview completed current-doc independent review; all five remain candidate products, with reduced members separately named. |
| Compliance/verification architect | Mandatory ISA, finite suites, reference/discovery and acceptance scope | BackendArchitectureReReview independently confirms I-080 overclaim; lead removes full-card acceptance while preserving bounded PASS. |
| Backend topology implementation | Configured1..4 arithmetic steering, dependency visibility, redirects/WB and reproducible isolated builds | ConfiguredTopologyConsumer owns `tb_core_fabric.cpp` and its topology runner. Shared Core/dispatch/config/registry ownership stays with Parent. |
| Mandatory vector RTL implementation | Widening wide-source decode, operand EEW/EMUL, legality and architectural effects | Parent owns Core/vector ALU/descriptor integration; existing family/op IDs stay stable. Carry/MACC/moves/extensions/gather16 remain separately tracked gaps. |
| Vector testbench / timing reference | Independent wide-source arithmetic, DATA-region sweeps and consumer-visible controls | WideSourceVectorReference owns `tb_vec.cpp`; implementation cannot self-accept. All builds/controls are deferred to the stable parent integration. |
| Independent verification / release | Real clean positives/controls, exact source/build identity and clause/reference/discovery boundaries | Parent performs actual consumers; independent reviewers audit contracts/evidence before promotion. No mock echo, absent probe or partial campaign closes a package. |
| H/interrupt, memory and subsequent integration | Guest/privilege/PMA/coherence boundaries and dependency-ready work | Parent owns the shared state; further implementation/testbench lanes receive exclusive files and frozen interfaces rather than competing Core editors. |

Implementation agents do not self-accept. Build/lint/test work is deferred until the integration boundary, then the lead runs actual consumer scenarios from clean build directories. Independent review verifies contracts and evidence before ledger promotion. Further memory/coherence, reference/runtime, safety and SIMT lanes are assigned after their shared prerequisites are locked, not by letting multiple agents rewrite shared Core state.

## Stage goal and release gates

| Stage | Deliverable | Completion gate |
|---|---|---|
| G1: accepted resource/arithmetic base | I-026/I-050/I-055 component acceptance is restored; finish independent configured-cluster and full p0 gate evidence while preserving H/FP/tagged ownership. | Real consumer positives/controls at legal geometries plus all four frozen I-080 suite manifests and V-039 reset/snapshot replay; smaller unit/corpus collections do not replace them. |
| G2: full mandatory semantics | Close I-092 matrix and I-093/I-094 mandatory scalar/FP/vector/VM/H/PMA/pointer/timing clauses. | Each mandatory clause has architectural positive/boundary/negative proof; component-only or vacuous-profile checks do not qualify. |
| G3: independent verification | V-085/V-086/V-087, RVV-capable reference/corpus, real bank/transaction/response QoS and coherent external agent. | Same build binds implementation, finite corpus, comparator/reference, software discovery and named negative controls. |
| G4: profile sign-off | I-098 full RVA23U64/S64 and every selected option's independent acceptance. | Mandatory denominator closes; advertised ISA/compiler/device/reference capability intersection agrees. Selected CFI/crypto/security options have I/V acceptance, not inherited claims. |
| G5: five runnable products | Product-specific geometry, omitted blocks, memory/platform contracts and feature policy. | Schema → generator → actual RTL consumer → named rejection; same program/retirement/signature semantics at every legal supported configuration. |
| G6: massive-parallel research | Remaining multihart/coherence/cohort/pod/core-fusion and explicit-SIMT work; EF/MP/VX research handoffs retained. | Per-hart isolation/order, exact eligibility/state migration, bounded demand service, independent kernels and no irreversible speculative effects. |
| G7: competitive evidence / release quality | Matched-resource ablations, verification closure and local reproducible release stages. | Same ISA/workload/input/toolchain and actual resources; cycles/useful work/network/tail waits reported. No Fmax/area/power/ARM superiority without corresponding measurements. All emitted supported configurations pass S-7 gates; commits include observed evidence, not plans marked done. |

Global gates remain `make check`, records/coverage/capability/profile checks, event-contract negatives, documentation checks, manifest generation and Verilator/slang for every supported emitted configuration. They are rerun after integration, not repeatedly during sibling edits. Hardware sign-off is explicitly not simulated by software tests.

## Retained component evidence and risk register

- Canonical delivery remains **64 I +16 V =80/188**. I-080 is not delivered: the current full directed suite is255/256, the random suite is1000/1000, and the complete snapshot component does not replace V038 minimal-program/waveform evidence or the missing metamorphic/transition campaigns. I-026/I-050/I-055/I-087 component/definition evidence is retained. I-023/I-098/V-063/V-064/V-025 have active recorded retry stops. No full F/D/V/RVA23 or product claim. **Only51 H-numbered physical cards are excluded; physical-dependent I/V cards and ISA H/Sha obligations remain tracked.** Later sections supersede earlier component counts.
- Parent vector FP leaf: p0/p2 PASS **17554 checks / 98960 cycles / 15 families**, all11 distinct `-D`/exit1/named controls; real execution pool PASS. Parent Core six-phase vector FP consumer PASS173 behavioral checks plus3 biting controls. Evidence: `results/controls/precise_fp_integration/`.
- Scalar Core FP own case PASS allp0..p3,223 behavioral checks/8phases, all5 state controls;3 engine controls PASS on the actual two-FPU generated geometry. FS-Off MMIO proves zero accepted device reads, not merely destination survival. This restores I-050 state/component acceptance, not a complete numerical/reference/discovery claim.
- I-026 own arities3..6 PASS2006 comparisons; default WB PASS481 comparisons/525cycles/all7 real controls. Ordinary generated logical-p2 Core scalar/vector FP consumers PASS at clusters1/2/3/4 (8 runs), and allocation hints pass13 geometry/control cells. No warning suppression or frozen I-023 alias verdict was used as acceptance. Whole-profile/all-product topology gates remain separate.
- CSR leaf PASS2056cycles/all19 controls; VS/G faults/HLVX SUM PASS26scenarios/245comparisons/all8 controls. Actual Core virtual IRQ boundary PASS26698checks/10scenarios/all10 real source controls. Ordinary overflow prefix isolation remains independently controlled/all6 Sscofpmf controls bite. Full H/Sha/coherent PMA/reference/discovery remains open.
- I-044 is delivered; current privilege/PMP Core consumer PASS6518 behavioral checks/58comparisons. Its M-mode control hit a generic bound and is not counted as named permission proof. I-023, I-098, V-063 and V-064 are explicitly frozen. V-064's third failure reports12 packet-hart violations; no other check reported failure, and no fourth repair/run is authorized.
- ACT p0-versus-mosaic-p1 provenance is reconciled without erasing the0/127 failure or historical127/127 p1 acceptance. Real pinned NEMU ABI identity is7418e2e...,1400bytes/143fields. Parent scalar trace PASS71072 events and RVV trace PASS572 events/3 strict RAM windows/1664bytes, with actual vector-store bus-beat/reference-queue comparison. Per-instruction VRF/implicit flags/full H/VM remain outside this bounded proof.
- Existing vector LSU receives pointer-mask parameters and vector fault-address masking; a raw stored base alone is not evidence of bypass. Full address-source/H-context/permission coverage still needs architectural acceptance.
- Parent sanctioned `host_oracle.py --record --vector` emits the corrected64-program integer-vector corpus; host build/oracle/golden checks and actual p2 Core PASS64/64. Real widened-reduction seed truncation and Core immediate/permutation admission were corrected; scalar39/legacy vector19 goldens were not rewritten. `results/vector_corpus64/p2_corrected/result.json`.
- Parent owns acceptance, registry/status/reports and record flows. Workers supplied safety definitions and corpus tooling; their unauthorized self-tests are not acceptance. Parent's accidental I-023-owned corpus/memory runs are explicitly unauthorized evidence, not a lifted stop. Common CLI/build/cached-execution gates now refuse frozen owners/named cases; the release gate rejects unauthorized recorded PASS results.
- Parent independently proves strict reference boundaries: a contradictory duplicate RAM range formerly passed by dictionary overwrite; it now refuses `MEMORY_UNOBSERVED`. Wrong bytes, missing ranges and duplicate DUT/reference ranges bite. Real pinned NEMU also rejects a changed captured vector-store byte, missing bus beats, a wrong final post-PC and wrong end fcsr. `results/controls/nemu_dut_adapter/`. This remains bounded adapter evidence.
- I-087 is accepted as the optional definition/tool contract:15 real state classes include stored GPR/PRF/FPR/VRF and logical-age counter/time effects, including unadvertised but instantiated resources. All current profiles are `none`; shared protections/residual faults, policies and future obligations are explicit. Parent38 malformed-input controls bite, and even a consistent DCLS request produces no ordinary-core output. No actual replica/voting/correction/certification is accepted.
- Full V-074 corpus implementation is exercised: all12 algorithms×3 inputs, parent record/build/oracle,36 strict ISA-audited ELFs and actual Core36/36. Exact work/signatures/result bytes/straddling64-byte guards/passcode1 are checked;6 real manifest/binary-fault controls bite. V-025/V-036 prerequisite packages remain unaccepted; no V-074 delivery or ARM-comparison claim is inferred.
- Current wide-source cutover: all8 integer .wv/.wx add/subtract forms; corrected operand overlap/alignment and instruction-EEW memory groups. Actual unchanged-ELF Core/pinned NEMU PASS61events/4strictRAMwindows/824bytes. Current descriptor PASS354checks/9284combinations; memory modes PASS2350checks/61cells; FP Core regression PASS173behavioralchecks/6phases (174 runner checks); packet/fault wrappers PASS29/25checks. Three clean distinct RTL controls fail the intended first semantic check and pass canonical bindings. Executor DIEL PASS9545299checks/12005cells, not Core DIEL/fullV.
- Configured-topology component: real fresh p0 cluster counts1/2/3/4 PASS50/51/51/51checks using frozen branch/MUL images and independent signatures; the count2 fixed-as-dynamic control exits1 at the intended measurement check. Current default p0 case PASS51checks. Local bypass observations are not cross-cluster dependency proof; other profiles, remote-link integration and whole-product/S-7 topology acceptance remain open.
- After integration, `make check check-docs` passes and RVA23 gate negatives catch35/35. Affected Core/vector ALU/descriptor/LSU strict Verilator lint passes allp0..p3 (16cells); this is not all-RTL/slang/all-configuration S-7 closure. Preview manifests correctly say DRY-RUN, never PASS. Owned sandboxes/debug scaffolds are removed after preserving evidence.

## Commit and reporting policy

Commit locally at independently verified stage boundaries; do not push. The current wide-source/memory/topology component stage has actual parent consumer/control proof, recorded under `results/controls/vector_wide_source/` and `results/controls/cluster_topology/`, following `683267f7` (RV64 B conformance and bounded threaded verification) and `4d6e1e5f` (precise FP/trap components). Earlier resource/QoS commits remain historical. Every stage records exact source/config/input/binary identity, commands, observed results and remaining scope; failures are preserved. Completion means the full retained objective or genuinely unreachable, surfaced prerequisites—not a diagram or component smoke.

## Independent review handoffs

- Cluster topology review found mixed shared-FU/ALU cursor starvation and one
  scalar bank hint being applied to every allocation lane. Repair requires
  per-lane pre-allocation affinity/bank hints without a rename/steering
  combinational loop. No cluster-count completion is claimed before that proof.
- Release-gate review found stale/raw-positive acceptance, misattributed
  control exits, absent independent oracle and inadequate mutant binding.
  Build-time provenance, explicit software probes and reference identity now
  have executable fail-closed checks; the parent observed34/34 negatives caught.
  Missing mandatory probes/verification remain unaccepted, not backfilled.
- Reference review found last-PC, traced-tohost, FPR-class, AMO-classification
  and RVV prestart/masked/widened-tail comparison errors. The reference lane is
  reopened; library ABI PASS is not a DUT-differential PASS.
- QoS architecture is fixed to real scalar/prefetch/bulk origins plus bounded
  reserved WALK service, actual bank credit/service/return identity and safe
  cancellation/drain. No placeholder prefetch, unconditional walker bypass or
  bank labels over a flat test table may close V-063. A single external port
  retains its real serialized bandwidth limit unless a full protocol cutover
  and all callers are implemented and verified.

- Parent allocation-hint runner now passes all13 geometry/control cells after
  separating offered-work hint computation from accepted-work cursor updates.
  Two actual Core FP builds subsequently elaborate without the former rename
  combinational cycle. Full cluster-topology acceptance remains separate.
- Build-provenance real-Verilator smoke proves cache reuse, compile/run input
  drift reporting and corrupted-binary rebuild; gate negatives remain34/34.
  The registered188-observation p3 discovery case is not yet accepted.
- Four-class memory fabric reached its third clean shipping failure: SV
  widths/latches, C++ model members, then cancellation-phase counter alignment
  at cycle0. It is frozen under the retained retry rule. Read-only diagnosis
  identifies a pre-edge DUT counter versus post-admission driver tally;
  no fourth rebuild or Core integration is authorized. Exact evidence and
  candidate source snapshot: `results/replays/qos_fabric_stop/third.json`.

## programs-v1 implementation and independent proof

Canonical parent flow:

```text
python3 tools/host_oracle.py --record --programs
make -C tests/programs/prog/generated all
make -C tests/programs/prog/generated audit
python3 tools/host_oracle.py --all --programs
python3 tools/host_oracle.py --check-golden-only --programs
python3 tools/run_unit.py --profile p0 --case programs.selfcheck_corpus
```

The36 instances cover insertion sort, heapsort, CRC32, SHA256, linked-list
traversal, binary search, integer matmul, memcpy, overlapping memmove,
finite-state parsing, prime sieve and RLE. Independent double derivations
include sorted(), zlib, hashlib, slicing and trial division. Generated C
computes outputs; expected values are not executable answers.

Parent corrected two tooling defects before acceptance: combined RX/RW image
segments had been hidden by linker warning suppression; real guards both
followed the buffers. Separate RX/RW LOAD ranges now leave protocol RAM outside
every image segment, with fatal unsuppressed link diagnostics. Low/high guard
sections straddle the complete workload BSS. All36 images link/audit/pass on
Core. A binary multiply→add fault changes sig0; a doubled-step fault changes
sig3; an actual passcode3 store fails the exact protocol. Missing/foreign/stale
ELFs also fail before execution. Canonical sources/inputs/goldens were not
altered by these controls, and original scalar goldens remain unchanged.

Proof: `results/controls/programs_v1/acceptance.json` and `summary.json`.
V-025/V-036 and full ISA/performance gates remain distinct and required.

## Current-document reconciliation and executable goal tracking

Current review covers all21Markdown plans in `docs/` and the block-diagram PDF:
Parent owns implementation/validation/verification/stage6 contracts;
BackendArchitectureReReview covers architecture, blocks, scalability and stages0–5;
FiveProductComplianceReReview covers configuration, platform, stages7–10 and
source/reference inventories. The PDF adds no material conflicting contract.
Historical document introductions and `Not started` tables are snapshots, not
current delivery counts; later appendices explicitly retain the full239-card
plan and all18 EF/MP/VX research subcards. The current execution denominator is
98I+90V=188 under the previously retained physical-work boundary.

The goal device is checked again and remains unavailable: `xd://goal` reports
`No such tool`, with only ast_edit/debug/lsp mounted. No native background goal
is claimed. Tracking is active through the task list, canonical delivery ledger,
this G1–G7 roadmap and append-only `results/PROGRESS.md`; the unchanged complete
objective/success/stop contract remains at `local://UncappedGoalObjective.txt`.
No new smaller “goal” replaces the standard-profile obligation.

Immediate integration order:

1. Preserve precise scalar/hart/retirement and stable accepted component behavior;
   finish configured topology and close I-080's real finite-suite/replay gaps.
2. Complete mandatory scalar/vector/FP/VM/H/Sha/PMA/masking/timing semantics and
   bind every I-092 clause to actual same-build positive/negative/discovery and
   independent reference evidence. Optional crypto/security stays separately
   selected and tracked, never a mandatory-ISA substitute.
3. Close coherent memory/load replay and protected service before resource
   borrowing/cohorts/pods/fusion/helpers/adaptation. Keep L-path dependencies local;
   T-path supplies bounded throughput without moving architectural authority.
4. Instantiate each product's actual configuration and platform obligations;
   compact MR-MCU/E0/safety subsets remain separately named and cannot satisfy a
   full RVA23U64/S64 product by omitting mandatory F/D/V/timing/memory requirements.
5. Compare standard/extreme products only with matched ISA/work/input/compiler/
   reference/physical-resource measurements. Cortex-A/X competitiveness is an
   objective, not an observed result. MR-X SIMT needs its own ABI/compiler/runtime/
   kernel reference; wider RVV or multiple normal harts is not that implementation.

Parent namespace-stage p3 `rvv.fp_core` PASS174checks/6phases with two
model threads: .vf/merge/splat sources use the FP namespace; scalar extraction
includes real f0, NaN boxing, vstart and FS-Off behavior. This confirms the
existing bounded routing path, not complete V/Sha/reference/discovery acceptance.
Threaded B/scalar DIEL positives and11 real B/timing negative bindings pass their
canonical consumers; complete issue/writeback/retire CSVs are byte-identical at
one/two model threads. Evidence: `results/controls/verification_threading/` and
`results/controls/core_vector_namespace/`.

## Current processor-team integration boundary

Latest local committed boundary is`d76c643a` (wide-source RVV/memoryEEW,
bounded configured topology and acceptance reconciliation); no push.
Current additional components have parent runtime proof:

- FPslide family13 ops7/8: actual leaf21141checks and Core287behavioralchecks/
  7phases (288runnerchecks), all3 clean/distinct/named-first RTL controls,
  canonical positive/negative bindings and strict affected RTL12/12cells.
- The same immutable FPslide ELF catches a selected-CSR event view defect,
  then NEMU's permitted arithmetic-restart refusal. No input is weakened.
  Matching pinned native Sail independently compares76instructions/
  4strictRAMwindows/948bytes/endfcsr0; all7 measured comparator calibrations
  bite. Its source/executable/config identity passes the canonical independent
  reference binding; historical Sail self-replay remains a different source.
- Permanent external checkpoint state consumer PASS24checks, including
  nonempty UART/device state, atomic malformed rejection and ready/inflight
  response data/delay/order. Full Core replay restores generated RTL plus
  external state; failed attempts remain. User authorizes snapshot-only retries.
  Version3 now also saves the completed fixed-run trace conditions, after an
  actual shipping-resume liveness failure exposed their omission.

Finite implementation/consumer and independent review lanes expose and repair
denominator260instead256, generator compound/jump accounting, CSR post-state,
real observed target/dependency/checkpoint bins and complete1320-instance
provenance. Parent independently corrects trap control-flow/raw-illegal and
RV64 upper-immediate semantics. Full sanctioned record/build/Core/reference
calibration is still in progress; no finite-suite or package acceptance inferred.
Core locality/remote/scalar-reconfiguration actuators and full transition/
cohort integration remain missing, not renamed fixed/dynamic passes.

Current delivery stays80/188; five product contracts and G1–G7 gates remain
unchanged. Native goal device is unavailable; ledger/PROGRESS/active tasks
retain the complete objective. I023/I098/V063/V064 freezes are unchanged.

## Current finite and independent-reference observations

The sanctioned full finite corpus record and regeneration check now include
256directed cases (64integer and32each of the other six classes), all1000
seeds×2048targets and64metamorphic inputs. Manifest-derived build rules and
legal signed-12-bit declarations build/stamp all1320ELFs. Those are input and
oracle-integrity results, not actual-Core finite acceptance. The first real
random consumer times out at its unchanged5,000,000cycle budget; the seed and
failure remain. The full directed run is cancelled during shared-driver
diagnosis rather than relabelled PASS or omitted from its256denominator.

Actual native Sail finds a comparator gap through an18-instruction unchanged
mstatus write and a captured-CSR mutation. The old policy reports the control
as`CALIBRATION_NOT_BITING`; corrected operation/source/profile-derived writable
bit tracking detects stale MPP at event0/bit11. Corrected positives PASS18 and
the unchanged FPslide PASS76instructions. All8 current comparator controls
fail at their named intended comparisons. This preserves M-mode/bounded
store/RAM/end-fcsr scope; no H/VM/per-instruction VRF/full-RVA23 claim is added.

No delivery count or five-product/G1–G7 acceptance gate changes:80/188.


## Current complete finite retry and actuator boundary

The full authorized finite Core retry completes237/256directed PASS and
0/1000random PASS in1404.59s; no instance is silently skipped. The first random
failure requires two illegal traps but sees one: the catalog incorrectly
called legal SD/ADDIW encodings illegal. Corrected reserved encodings retain
the256/1000/64denominators and everyseed. The entire pre-change emitted corpus
and1320ELFs remain archived. New sanctioned record,`--all`and
`--check-golden-only`PASS; a deleted-build-directory make stamps1320newELFs.
The corresponding full Core campaigns are running, not yet accepted.

Scenario bins exclude input/handler/epilogue bookkeeping through expanded
PC bounds. Reset-time payloads cannot contaminate a subsequent run. Bus checks
retain exact independently ordered read/write streams and valid store bytes;
ISA-order read/write interleaving and prebus PMA refusals are not fabricated
bus transactions. Actual UART boundary smoke proves SB/SW device widths were
incorrectly widened to8bytes; corrected widths produce the oracle byte
sequences exactly. Existing UART scenarios now check the complete device
output, not merely a write count.

Static Core-control mapping finds only`fab_dyn_i`for fixed/dynamic strategy.
Scalar remote-link transport and scalar owner-change actuation are not
integrated; the only live ownership broker controls vector lane quota.
Steering locality inputs are tied off. These are concrete implementation
prerequisites for64×4metamorphic runs and the full rollback/drain/cohort
matrices, not permission to rename fixed/dynamic as four modes. The read-only
mapping is not runtime acceptance and does not broaden any old retry-stop lift.

V038 actual activated-fault reduction and waveform ROI are now being implemented
against the already verified complete snapshot path. Original snapshots remain;
minimal-image reset/restore and actual waveform proof are still required.
No package promotion:80/188; all five products and G1–G7 retain their gates.

## Complete finite suite result and retained stop

Canonical full suite run1522.81s:random1000/1000PASS, directed255/256FAIL.
The sole directed failure is the real fetch30000000 wrongcause2/tval0,
not instruction-access cause1/tval30000000. V025reaches its third clean
own-case failure after the finite lift and is BLOCKED; no further related
repairs/reruns without explicitauthorization. All256rows remain; exact
source/fullcorpus/binary/log reproduction is`results/replays/finite_directed_stop/`.
The four older freezes remain unchanged. No V037/I080promotion is inferred
from its full positive alone; independent calibration and controls still bind
the claim. Delivery80/188,151registeredcases.

Current V038 review rejects the handed-off original-DUT-stream oracle and
fixed-length NOP "deletion". Parent is replacing them with source deletion
and actual independently executed NEMU expectations, preserving the same
faultsite/seed/semantic-first-difference class. The original replay ELF is
now independently PASS71072events/3strictmemorywindows against pinnedNEMU.
Complete version3 snapshot component evidence remains retained; the new
minimal-image path and actual waveform ROI are not yet accepted.

## Processor RTL and simulation testbench execution plan

This work develops MosaicRV processor RTL, C++/Verilator simulation
testbenches, firmware test programs and independent architectural-model
comparisons. Controlled RTL error variants check whether the testbench detects
incorrect processor results. Saved-state integrity checks validate simulator
checkpoints. Architectural privilege/permission and ISA crypto/timing work are
processor requirements, not testing of unrelated systems.
Changing descriptive wording does not change source identifiers, permissions,
the188-package objective or any acceptance denominator.

| Workstream | Next engineering action | Required observation |
|---|---|---|
| V038 reduced-program replay | Delete genuinely unrelated assembly instructions, rebuild the ELF, generate expected effects by executing pinned NEMU independently of DUT output | Every candidate's normal RTL run passes; its controlled-error RTL run produces the same architectural first-difference class/related fields. Original inputs and all reduction decisions remain retained. |
| V039 saved-state replay | Run that reduced ELF from reset and from a complete saved state; capture a bounded real waveform | Same complete event prefix and first difference, normal variants pass, saved state includes all DUT/external/reference-cursor facts; waveform and input-rejection checks are observed. |
| V037 random-suite closure | Bind the full1000-seed positive to independent generator calibration and source-bound testbench-sensitivity checks | All1000seeds×2048targets and all canonical delay modes stay in the manifest; no skipped case, weakened bin or absent reference becomes PASS. |
| Full p0 scheduling and transition suites | Integrate actual scalar local/remote/ownership-change controls and then exercise64×4 scheduling plus the complete rollback/drain/cohort matrices | Real control/state transitions, unchanged architectural results and named lifecycle invariants; fixed/dynamic is not relabelled as four modes. Frozen dependencies are not edited or rerun without authorization. |
| Mandatory ISA and scalable products | Continue I092–I098 clause-by-clause evidence, FP/vector DATA timing, H/Sha state, address propagation and software discovery; preserve all five product destinations | Same-build positive/boundary/error-variant/reference/discovery evidence and schema→generated constants→actual RTL consumers. S1–S7 remain binding; physical frequency/area characterization stays unmeasured. |
| Integration sign-off | Update records and run the existing global/profile/RTL/style checks after stable integration | Only observed results may promote a package. Local verified-stage commits are allowed; no push or tool installation. |

Current observed components: the ordinary four-program`p0.prototype_gate`
contract PASS after the reduced-image CLI changes; current Sail FP-slide
comparison PASS76instructions/4RAMboundaries; fresh H environment leaf
PASS62checks and13source-bound named RTL error variants.

Real assembly deletion removes20main statements and retains independent NEMU
expectations: reduced ELF`73e0fe45e70a64cdc7fddb7bd38490247e9662559792b3f25e2de460138ca901`,
71039reference effects, no DUT-derived expected input. Three error resets and
normal/error fresh-process saved-state replay reproduce the same event17
first difference; all12input-rejection checks pass. The old constant-clock
VCD is retained as a failing-before diagnostic. Corrected two-edge sampling
PASS:162ticks/161clock transitions, actual failing retirement visible at159,
and traced/nontraced event streams identical.
Record:`results/replays/p0_reduced_program_clock_edges/p0.prototype_gate.minimize/minimize.json`.

Random calibration retains alltraps and cases. Pinned NEMU's
[ordinary-trap RNMI guard](https://github.com/OpenXiangShan/NEMU/blob/f39e3077d7bac3cd9a3a853a9300a5f8f0293a2c/src/isa/riscv64/system/intr.c)
explains its first-trap PC0: native`mnstatus.NMIE=0`leaves trap CSRs unchanged.
A diagnostic using its supported CSR-state API with explicit`NMIE=1`
produces real cause2/tval`0xb`and PC`0x80000200`; the unchanged comparator
then refuses the illegal encoding instead of comparing its trapped effects.
This is an adapter/reset-contract gap, not a passing random reference campaign.
The current Sail lane explicitly excludes trap-bearing traces and has a
different HTIF platform contract; neither boundary becomes a skip or PASS.

V060 has real physical engine×lane controls and2/4/8-slot research fixtures,
independent of fixed architectural VLEN. Its64vector-program denominator,
state-preserving reconfiguration observations and4-hart ownership remain open;
the existing64scalar inputs and2-hart-only wrapper are not substitutes.
An ISA reference does not need a physical-lane-count setting to compare
architectural results; missing state/oracle coverage must be identified per case.
V064context work stays frozen.

The active stops remain V025, I023, I098, V063 andV064; the unavailable native
goal-controller device limits tracking, not the188-package objective.
