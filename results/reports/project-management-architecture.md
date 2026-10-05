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
| Product/system architect | Five product matrices, sizing versus runnable state, platform and safety boundaries | ProductArchitectureReview: read-only review completed; lead corrected stale historical-block interpretation. |
| Compliance/verification architect | I-092..I-098/V-085..V-090 coverage, discovery/reference/negative requirements | ComplianceValidationReview: read-only review completed. Historical status contradictions are findings, not automatic ledger changes. |
| Backend topology implementation | Real 1..4 clusters, generic dispatch/result/redirect/wakeup and config rejection | ClusterTopologyImplementation owns Core/dispatch/topology/config/wrappers. Preserve H/FP/third-operand changes. No competing Core editor. |
| Vector implementation + testbench | Full FP families, pooled execution, legal agnostic comparator, aliases/flags/rounding and real controls | VectorFpAcceptanceImplementation owns vector FP/pool/tb_vec/controls. Core bindings are proposed to the integration owner. |
| Scalar FP testbench / state verification | Architectural wrong-path effects, genuine cancellation leaf proof, R4/sqrt/boxing/FS semantics and controls | ScalarFpAcceptanceImplementation owns scalar FP fixtures/runners; Core/CSR changes are proposals, not parallel edits. |
| Mandatory acceptance verification | Finite clause denominator, same-build implementation/discovery/reference binding and fail-closed release gate | Rva23AcceptanceGate owns the machine manifest/checker; no fake acceptance of missing rows. |
| H/interrupt and integration smoke | Actual guest instructions/traps, virtual interrupt boundaries, independent reruns and evidence capture | Parent while Core topology ownership is delegated; any RTL repair goes through the Core owner. |

Implementation agents do not self-accept. Build/lint/test work is deferred until the integration boundary, then the lead runs actual consumer scenarios from clean build directories. Independent review verifies contracts and evidence before ledger promotion. Further memory/coherence, reference/runtime, safety and SIMT lanes are assigned after their shared prerequisites are locked, not by letting multiple agents rewrite shared Core state.

## Stage goal and release gates

| Stage | Deliverable | Completion gate |
|---|---|---|
| G1: accepted resource/arithmetic base | Finish I-026/I-050/I-055 repairs and real cluster topology; preserve third operands, H context and tagged ownership. | Own registered clean-build cases, actual Core consumers at legal geometries, named biting controls, caller migration and strict diagnostics. |
| G2: full mandatory semantics | Close I-092 matrix and I-093/I-094 mandatory scalar/FP/vector/VM/H/PMA/pointer/timing clauses. | Each mandatory clause has architectural positive/boundary/negative proof; component-only or vacuous-profile checks do not qualify. |
| G3: independent verification | V-085/V-086/V-087, RVV-capable reference/corpus, real bank/transaction/response QoS and coherent external agent. | Same build binds implementation, finite corpus, comparator/reference, software discovery and named negative controls. |
| G4: profile sign-off | I-098 full RVA23U64/S64 and every selected option's independent acceptance. | Mandatory denominator closes; advertised ISA/compiler/device/reference capability intersection agrees. Selected CFI/crypto/security options have I/V acceptance, not inherited claims. |
| G5: five runnable products | Product-specific geometry, omitted blocks, memory/platform contracts and feature policy. | Schema → generator → actual RTL consumer → named rejection; same program/retirement/signature semantics at every legal supported configuration. |
| G6: massive-parallel research | Remaining multihart/coherence/cohort/pod/core-fusion and explicit-SIMT work; EF/MP/VX research handoffs retained. | Per-hart isolation/order, exact eligibility/state migration, bounded demand service, independent kernels and no irreversible speculative effects. |
| G7: competitive evidence / release quality | Matched-resource ablations, verification closure and local reproducible release stages. | Same ISA/workload/input/toolchain and actual resources; cycles/useful work/network/tail waits reported. No Fmax/area/power/ARM superiority without corresponding measurements. All emitted supported configurations pass S-7 gates; commits include observed evidence, not plans marked done. |

Global gates remain `make check`, records/coverage/capability/profile checks, event-contract negatives, documentation checks, manifest generation and Verilator/slang for every supported emitted configuration. They are rerun after integration, not repeatedly during sibling edits. Hardware sign-off is explicitly not simulated by software tests.

## Current evidence and risks

- Canonical ledger currently contains **63 I + 17 V = 80 delivered packages**, out of the retained 188. This is a package count, not a processor-completeness percentage. I-026/I-050/I-055 are not restored; I-093 is partial; I-092/I-094..I-098 and V-085..V-090 are not delivered.
- Latest expanded parent vector FP leaf proof: p2 PASS **17554 checks / 98960 cycles / 15 families**, all **11** controls independently rebuilt with different binaries, recorded `-D`, exit1 and named failure. Archived at `results/controls/vector_fp_full/expanded.json`. Full Core V is still unaccepted.
- Scalar Core FP had a historical p2 PASS212checks/8phases. New activation/Off-state and full scalar/vector namespace integration is under review; wrong vector-splat encoding and STOP-on-reserved behavior were explicitly rejected. No F/D/state/discovery delivery is inferred.
- Generic WB 3..6 source arity case passed after correcting a fixture that expected an overwritten physical tag to retain its old-generation value. This is not full 1..4-cluster Core acceptance.
- Bounded H guest-access and QoS leaf proofs are archived. Parent repaired delegated VU→VS privilege, derived SD, HS/guest dirty mirrors and FP CSR Off legality: CSR leaf PASS2056cycles with all19 controls. VS/G fault separation and HLVX SUM: PASS26scenarios/245comparisons with8 controls. Complete Core IRQ/H/Sha and real memory-fabric composition remain open.
- I-044 is present in delivered_tasks. Its resolved_blocks entry is historical reproduction, not a current PMP blocker. Dated PROGRESS counts 83→82→81 are stage history; the current 80 reflects later removals.
- ACT provenance is reconciled: the0/127 unit failure explicitly ran build/p0 against mosaic-p1 ELFs, whereas the preserved acceptedp1 machine run has127/127. Neither is current changed-Core acceptance. NEMU live reference identity is independently verified as the mosaic-x867418e2e... build,1400bytes/143fields; adapter comparison/capture remains under repair.
- Existing vector LSU receives pointer-mask parameters and vector fault-address masking; a raw stored base alone is not evidence of bypass. Full address-source/H-context/permission coverage still needs architectural acceptance.

## Commit and reporting policy

Commit locally at independently verified stage boundaries; do not push. Latest accepted resource commit: `69eb34da`. Latest finite QoS commit: `9be8f488`. Unaccepted changes remain candidates and cannot cause capability advertisement. Every stage report records exercised commands, binary/config/input identity, observed result and remaining scope; failures are preserved. The goal stops only at complete acceptance or genuinely unreachable, surfaced prerequisites—not at a green scaffold, a diagram or a component smoke.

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
