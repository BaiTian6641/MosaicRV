# MosaicRV full-scale core: asymmetric, shape-adaptive dataflow architecture

**Status: ideal target architecture and proposed research sizing, not current RTL or a measured performance claim.** This document consolidates the updated pipeline contracts into a full core diagram. It does not replace the implementation ledger, change the external ISA, or declare the research mechanisms delivered.

MosaicRV should not be an OoO CPU with a GPU attached. Its defining structure is **a precise RISC-V control domain surrounded by a shape-adaptive execution fabric and speculative memory-preparation engines**. Keep short scalar dependencies local; move independent work toward its data; combine eligible instruction dataflow into execution operations; use spare throughput resources to discover future memory accesses.

## 1. Design basis and scope

Authoritative contracts and handoff cards:

- [Architecture review](architecture-review.md) §15: L-path/T-path, MPP/IMC, identities, freshness, fusion and speculative boundaries.
- [Implementation plan](implementation-plan.md) §13 and [validation plan](validation-plan.md) §10: dependency gates, acceptance and matched-resource experiments.
- [Scalar frontend](stage-1-scalar-control.md) §8 and [execution fabric](stage-2-execution-fabric.md) §8: EF-01–EF-06.
- [Memory system](stage-3-memory-system.md) §8: MP-01–MP-08.
- [Vector/locality](stage-4-vector-locality.md) §8 and [multihart aggregation](stage-5-multihart-aggregation.md) §8: VX-01–VX-04.
- [Scalability](scalability-plan.md) §7, [security](stage-10-rva23-security.md) §8, [platform plan](platform-plan.md) §11 and [lockstep safety](stage-9-lockstep-safety.md) §8.
- [Research inventory](source-inventory.md) §8 and [research evidence](references.md) §5, including the unchanged [new research source](../New%20document%282%29.txt).

The competitive experiment initially has **one primary architectural hart**. Helpers are microarchitectural contexts, not extra software-visible harts. Later multihart/cohort configurations retain independent per-hart architectural state and ordering. Explicit GPU warp semantics are a separate execution-environment branch, not a reinterpretation of standard RVV or transparent cohorts.

Complete RVA23S64 is the final external ISA target; current capability acceptance remains defined by [implementation status](../config/status/implementation_status.json) and its evidence. Sv48, selected cryptography/CFI, platform security and optional DCLS retain their own claim-scoped gates. This drawing is not evidence that they are implemented.

## 2. Full core block diagram

Solid edges carry work, data or architectural control; dotted edges carry hints, policies or speculative preparation. The shapes show logical responsibilities, not a floorplan or clock-cycle count. **Only the per-hart control domain authorizes architectural effects.** The banked PRF/VRF are shared backing structures, not an additional global scheduler or broadcast CDB.

**Compact overview:** use this first view at ordinary Markdown page width. The detailed graph below exposes interfaces and feedback; open its SVG at full size for readable labels.

```mermaid
flowchart TB
    F["Predict / fetch / instruction boundaries"]
    D["Decode / rename / precise architectural ROB"]
    P["Verified fusion + criticality / shape / placement"]
    L["L-path<br/>Local scalar IQ / ALU / bypass"]
    T["T-path<br/>Distributed scalar / RVV / cohort tiles"]
    S["Shadow / DVR<br/>Isolated address slices, no commit"]
    M["MPP<br/>Intent / prediction / permission probe"]
    I["IMC<br/>Bounded preview and demand ingress"]
    C["L1-backed Tile-L0 / banked L1D<br/>Private L2 / coherent system LLC"]
    V["Real AGU / MMU / LSQ<br/>Order / forwarding / freshness"]
    R["Durable backing + member completion"]
    K["Precise commit / trap / recovery<br/>Store and irreversible-effect authorization"]
    F --> D --> P
    F -. memory preview .-> M
    P --> L
    P --> T
    D -. validated source snapshots .-> S
    S -. spare tile work and permitted prefetch .-> I
    M -. permitted candidates .-> I
    L --> R
    T --> R
    T --> V
    L --> V
    V --> I --> C
    C --> V
    V --> R --> K
```

Resource broker, credit/lease accounting, PMU and optional security/safety mode controls apply across the overview; they appear explicitly in the detailed view. Helper results use isolated scratch, not the R→K architectural result path.

**Detailed full core view:**

```mermaid
flowchart TB
    subgraph FRONT["Frontend: predict control flow and identify future work"]
        BPU["TAGE-class BPU / BTB / RAS<br/>Confidence / fetch-target queue"]
        FETCH["Nonblocking L1I + ITLB<br/>Fetch / alignment / instruction boundaries"]
        UC["Decoded-template cache / loop buffer<br/>Code identity and generation"]
        DEC["RISC-V decode and bounded expansion<br/>Instruction-to-uOP mapping<br/>Pre-rename fusion candidates"]
        DQ["Decoded instruction and uOP queues<br/>Original PC / bits / length / occurrence"]
        BPU --> FETCH
        FETCH --> DEC
        FETCH --> UC
        UC --> DQ
        DEC --> DQ
    end

    subgraph PREVIEW["MPP: secondary memory preparation pipeline"]
        MID["Memory-intent detector<br/>Type / width / registers / immediate"]
        MIC["Memory Intent Cache and predictor chooser<br/>Last-address / stride / dependence hints<br/>Locality / fusion / confidence"]
        PROBE["Read-only translation and permission gate<br/>Context / PMP / PMA / memory type<br/>Baseline: TLB-hit-only / no A-D writes"]
        TOK["MemoryPreviewToken table<br/>Occurrence / generation / context<br/>Transaction / location / freshness"]
        MID --> MIC
        MIC --> PROBE
    end
    FETCH -. confirmed instruction occurrence .-> MID

    subgraph CONTROL["Architectural control: one precise program order per hart"]
        REN["Rename + atomic allocation<br/>INT / FP / vector mappings<br/>Physical tags and source lifetimes"]
        ROB["Architectural ROB / checkpoints<br/>Independent instruction identities<br/>Completion and oldest exception"]
        FUS["Post-rename dataflow fusion<br/>Verify members / edges / boundaries<br/>Build bounded ExecutionPackets"]
        PLACE["Criticality + shape + data-locality placement<br/>Capability and real-credit filters<br/>Age / fairness before performance score"]
        DQ --> REN
        REN --> ROB
        REN --> FUS
        FUS --> PLACE
        TOK -. optional occurrence-bound attachment .-> REN
        MIC -. candidate hint only .-> FUS
    end

    subgraph LATENCY["L-path: short scalar dependency islands"]
        LIQ["Local scalar IQs<br/>Oldest-ready / operand collectors"]
        LEX["Local INT ALUs and branch units<br/>Register-value caches<br/>Registered local bypass"]
        LFU["Capability-bound shared units<br/>Pipelined multiply / divide<br/>Scalar FP / conversion / crypto"]
        LIQ --> LEX
        LIQ --> LFU
        LEX --> LIQ
    end

    subgraph THROUGHPUT["T-path: distributed shape-adaptive execution"]
        TIQ["Distributed packet queues<br/>Operand collectors / lease credits"]
        SHAPE["Shape engine<br/>Scalar / RVV groups / cohort masks<br/>FULL / UNIFORM / AFFINE / SPARSE"]
        TILE["Throughput tiles and lane groups<br/>INT / FP / vector-capable slices<br/>Local forwarding / register caches"]
        VSTATE["Vector descriptors + banked VRF<br/>Mask / tail / vstart / partial progress<br/>Permutation / reduction / chaining"]
        COHORT["Optional transparent cohort manager<br/>Per-member identities and permissions<br/>Divergence / split / rejoin"]
        TIQ --> SHAPE
        SHAPE --> TILE
        VSTATE <--> TILE
        COHORT -. eligible member groups .-> SHAPE
    end
    PLACE --> LIQ
    PLACE --> TIQ

    subgraph SHADOW["Shadow engine: future address discovery, no commit"]
        SLICE["Bounded slice discovery and extraction<br/>Loop bounds / stride / dependency validity"]
        SWIN["Shadow window and isolated scratch map<br/>Poison bits / helper identity / cancellation"]
        DVR["Decoupled vector runahead<br/>Future indirect address chains<br/>No architectural stores or traps"]
        SLICE --> SWIN
        SWIN --> DVR
    end
    REN -. validated immutable source snapshots .-> SLICE
    DVR -. helper operations under spare-resource lease .-> TIQ

    subgraph MEMORY["Unified memory service: shared resources, separate ordering identities"]
        AGU["Real scalar and vector AGUs<br/>Actual address / byte-range generation"]
        MMU["Demand translation and protection<br/>DTLB / shared translation cache / PTWs<br/>Privilege / PMP / PMA / two-stage VM"]
        LSQ["Per-hart logical LQ and SQ<br/>Byte forwarding / dependence validation<br/>Replay / fences / store authorization"]
        COAL["Physical transaction coalescer<br/>Per-operation and per-element waiters<br/>Independent faults / permissions / cancel"]
        IMC["IMC and one ingress/service arbiter<br/>Resident / MSHR matching / placement<br/>Demand-PTW reserves / preview budgets"]
        L0["Tile-L0 / sectors / stream staging<br/>Clean L1-backed copies<br/>Domain / incarnation / version"]
        L1["Banked coherent L1D<br/>Freshness authority / MSHRs / atomics<br/>Store drain / invalidation ordering"]
        L2["Private L2<br/>Demand and conventional prefetch support"]
        LLC["Shared LLC / coherent interconnect<br/>Memory controller / coherent agents"]
        AGU --> MMU
        MMU --> LSQ
        LSQ --> COAL
        COAL --> IMC
        PROBE --> IMC
        TILE -. helper-only address and load requests .-> PROBE
        IMC --> L1
        IMC -. authorised placement .-> L0
        L1 <--> L0
        L1 <--> L2
        L2 <--> LLC
        IMC -. transaction and location updates .-> TOK
        L0 -. candidate bytes, not load completion .-> LSQ
        L1 --> LSQ
    end
    LEX --> AGU
    TILE --> AGU

    subgraph COMPLETION["Distributed completion and precise retirement"]
        CF["Local result queues + completion fabric<br/>Generation checks / terminal credits<br/>Values / faults / flags / member acks"]
        RF["Banked durable backing<br/>Integer PRF / FP PRF / vector state<br/>Recoverable architectural intermediates"]
        COMMIT["Per-hart precise commit / trap / recovery<br/>Maps / CSR / counters / interrupt / debug<br/>RVV restart and partial progress"]
        AUTH["Irreversible-effect authorization<br/>Committed stores / atomics / MMIO"]
        CF --> RF
        RF -. durable backing acknowledgement .-> ROB
        CF --> ROB
        ROB --> COMMIT
        COMMIT --> AUTH
        AUTH --> LSQ
    end
    LEX --> CF
    LFU --> CF
    TILE --> CF
    LSQ --> CF
    RF --> LIQ
    RF --> TIQ

    subgraph POLICY["Resource and observation plane"]
        PMU["Trace-accounted PMU<br/>Supply / dependencies / memory / traffic<br/>Pressure / useful work / fairness"]
        BROKER["Bottleneck controller + resource broker<br/>Quota / personality / lease policy<br/>Hysteresis / dwell / freeze-drain-install"]
        SAFE["Security and optional safety modes<br/>Speculation disable / domain isolation<br/>DCLS pre-effect comparison when selected"]
        PMU --> BROKER
        SAFE -. permitted mode set .-> BROKER
    end
    CF -. execution and traffic events .-> PMU
    IMC -. service and miss events .-> PMU
    COMMIT -. architectural accounting .-> PMU
    BROKER -. bounded routing policy .-> PLACE
    BROKER -. lane ownership .-> TIQ
    BROKER -. helper admission .-> SWIN
    BROKER -. memory budgets .-> IMC
    COMMIT -. younger-work recovery boundaries .-> TOK
    COMMIT -. cancel and drain .-> SWIN
    COMMIT -. redirect .-> BPU
```

**Diagram qualifications:** TILE also executes helper work, but helper identity selects a separate response/scratch sink: helper results never use ordinary PRF/ROB completion. The TILE→CF and TILE→AGU edges describe architectural work; helper requests take the permission-checked dotted path. L0 candidate access represents local data delivery after demand eligibility; it cannot shortcut AGU/LSQ validation. The ROB requires both member completion and durable-value acknowledgement, not either alone. Shared FU and memory resources are reachable through capability-bound collectors; drawing one owner does not imply zero-cost remote access. MMU two-stage VM and other final ISA blocks are target obligations, not present capability advertisements.

### 2.1 Architectural responsibilities

| Domain | Owns | Must not do |
|---|---|---|
| Hart control | Program order, maps, traps, architectural state and effect authorization | Create a global instruction-retirement order across unrelated harts |
| L-path | Short local scalar dependencies and latency-sensitive branches | Independently retire or bypass result durability |
| T-path | Distributed packet execution, element groups, eligible cohort work | Change ISA semantics through packet shape |
| MPP / IMC | Earlier legal preparation, physical matching, placement and budget accounting | Approve architectural consumption from prediction confidence |
| Shadow / DVR | Future address discovery, private scratch and poison propagation | Update main RAT/PRF/VRF/CSR, commit, store or raise architectural traps |
| Resource broker | Reallocate existing physical capability with drain protocols | Synthesize new ALUs, ports or pipeline registers at runtime |

### 2.2 Pipeline paths and cycle semantics

| Path | Logical progression | Latency contract |
|---|---|---|
| Main control | Fetch → boundaries → decode → rename/ROB → fusion check → placement | Fixed implemented stages with queues/backpressure; not runtime-variable pipeline depth |
| Critical scalar | Local IQ → operands/bypass → local ALU/branch → durable result → member complete | One-cycle simple-ALU dependence is a target requiring actual timing proof, not a zero-cycle promise |
| Throughput | Packet queue → collection → shape/group → lane/FU → local result queue → completion | Transport/collection latency explicit; local dataflow chaining avoids unnecessary global round trips |
| Demand memory | Actual AGU → translation/protection → LSQ/order/forwarding → access/coalescing → validated result | Cache hit and preview hit alone do not authorize a load result |
| MPP | Fetch occurrence → intent → prediction → read-only permission probe → bounded IMC → candidate/token | Never a mandatory frontend stage; full queue, low confidence or TLB miss drops the hint |
| Shadow helper | Validated snapshot → slice → isolated scratch/lane execution → permitted prefetch → drain | Main never waits for helper completion; helper faults/unknown values terminate or poison the slice |
| Commit/recovery | Member completion + durable state → oldest permissible retirement/trap → authorize effects | Per-instruction boundaries persist through fusion; recovery respects age and outstanding obligations |

Do not promise an overall stage count or a 13-cycle misprediction penalty for MosaicRV before physical implementation. Critical selection, RC tag lookup, fused ALU chains and invalidate/validate paths can require pipeline cuts; cuts must preserve the protocols and be included in performance measurements.

## 3. Instruction → uOP → operation fusion

The external ISA and internal execution protocol are deliberately different layers:

1. **Architectural instruction / MacroTag:** independent PC, original bits/length, exception origin, mapping updates, counters and retirement boundary.
2. **Logical uOP / UopTag:** decoded computation or side-effect component. One instruction may produce several components or element groups.
3. **Execution operation / ExecutionPacket:** bounded physical work with member references and internal dataflow edges. It may carry components from several architectural instructions without collapsing their identities.
4. **Attempt / transaction:** concrete issue/replay/transport instance, distinguished from the persistent logical work.

```mermaid
flowchart LR
    INST["RISC-V instructions<br/>Independent PC / trap / retirement"]
    DEC["Decode and bounded expansion<br/>Logical uOP dependency graph"]
    HINT["Pre-rename pattern detection<br/>Candidates, not approved fusion"]
    REN["Rename and atomic allocation<br/>Physical dependencies / original mappings"]
    CHECK["Post-rename bounded matcher<br/>Lifetime / hazards / capabilities / credits"]
    PACK["ExecutionPacket<br/>Members + internal edges<br/>Recoverable intermediate values"]
    LOCAL["Tile-local execution and chaining<br/>Internal forwarding / per-child outcomes"]
    DONE["Per-member durable completion<br/>Independent precise retirement"]
    SPLIT["Ordinary independent uOP execution"]
    INST --> DEC --> HINT --> REN --> CHECK
    CHECK --> PACK --> LOCAL --> DONE
    CHECK -. ineligible or unavailable resources .-> SPLIT
    SPLIT --> DONE
```

### 3.1 Candidate operation forms

| Original work | Internal operation | Opportunity / required boundary |
|---|---|---|
| `slli` → `add` | `SHIFT_ADD` | Avoid intermediate global operand traffic; do not promise two serial ALUs fit one clock |
| `addi base` → `load` | `AGU_LOAD` | Fold address calculation into execution; architectural base-update value remains recoverable |
| `load` → `ALU` | `LOAD_ALU` | Feed real validated load bytes directly to the consumer |
| `ALU` → `store` | `ALU_STORE` | Feed the exact SQ identity without extra global RF round trips |
| `load` → `modify` → `store` | `LOAD_MODIFY_STORE` | Keep work local; preserve the non-atomic load/store sequence |
| Independent eligible same-code hart work | Masked cohort packet | Share physical work, not mappings/traps/retirement |
| Exact uniform vector operation | Scalar operation plus broadcast representation | Reduce lane/VRF traffic while preserving active-element semantics |
| Closed affine integer operation | Compressed affine operation | Avoid materialization only while exact element-width semantics hold |

Example:

```text
Architectural:  ld x5,0(x10) ; addi x5,x5,1 ; sd x5,0(x10)
Identities:     LOAD macro A  → ADD macro B   → STORE macro C
Physical:      validated load → local ALU    → C's SQ data slot
Retirement:    A boundary     → B boundary    → C authorization
Visibility:    load observation                 store drain/order point
```

A packet is **not one ROB entry or one `instret` event**. Another hart may legally write between that ordinary load and store. Do not lock the line or create AMO semantics. MMIO/device/non-idempotent accesses, AMO/LRSC and incompatible fence/CSR/branch boundaries are excluded from these ordinary fusion forms.

Initial fusion reduces routing/read traffic while retaining architectural intermediate values in durable PRF backing. Write elimination is a later optimization requiring pin/refcount/materialization and recovery proofs. The producer's value must remain observable if an interrupt or debug boundary occurs between members, a later member faults, a new consumer appears or only younger members are squashed. Non-adjacent fusion also preserves all intervening program-order boundaries. Resource or eligibility failure splits the candidate back into independent execution, not a stalled mandatory fusion path.

### 3.2 ExecutionPacket identity contract

| Record | Minimum identity or metadata |
|---|---|
| Packet | Packet slot/generation, owner domain, execution shape, permitted capability, terminal reservations |
| Each architectural member | Hart, MacroTag/ROB generation, sequence/age, PC/bits/length, destination and stale mappings, fault/flags/completion |
| Internal edge | Source PhysTag/allocation generation, producer/consumer member, value location and retention obligations |
| Memory member | Independent LQ/SQ and attempt identity, actual address/byte mask, permission/order/freshness state, optional preview handle |
| RVV/cohort group | Logical element/member mask, configuration/source generations, old destination, progress/restart state |
| Recovery | Per-member terminal/retirement state, branch/replay boundary and surviving older obligations |

Packet member limit is a sweep parameter, with 2–3 members as an initial compound candidate. A member count is not an issue width; one packet can occupy multiple physical stages/slots. All-or-none admission must reserve real terminal storage for every irreversible launch.

## 4. Shape-adaptive CPU / RVV / SIMT-like execution

| Personality | Work and granularity | Shared resource | Architectural constraint |
|---|---|---|---|
| Critical scalar OoO | Dependent scalar uOPs | L-path ALUs and local bypass | Keep consumers local unless legality/progress requires another route |
| Distributed scalar | Independent scalar/compound packets | Eligible T-path slices and collectors | Remote latency and completion storage are explicit |
| RVV lane groups | Descriptor → bounded element packets | Banked VRF, lane ALUs/FP, permutation/reduction | VLEN fixed; exact mask/tail/EEW/EMUL/vstart/flags and legal partial traps |
| Transparent cohort | Eligible member instruction instances | Masked execution and shared templates | Each hart independently checks code/permissions, owns state, faults and retires |
| Shadow/DVR | Future address slices and helper loads | Spare permitted lane/FU slots and isolated scratch | No architectural hart/commit/store; invalid source poisons dependent addresses |
| Compressed dataflow | FULL / UNIFORM / AFFINE / SPARSE | Representation-aware collectors and ALUs | Exact closure or materialize; no sampled uniformity or approximate FP equivalence |

This is GPU-like execution **without making the whole processor obey a single warp model**. Explicit SIMT runtime/warp/barrier semantics remain a separate branch with its own ABI, divergence, exception and memory-model contracts. Cohort participants cannot be stalled indefinitely waiting for partners; they can execute independently. A helper reconvergence stack is distinct from an architectural cohort's member state.

The broker selects existing legal modes using trace-accounted frontend starvation, critical-load stalls, MSHR/IQ/WB pressure, remote bytes and actual lane utilization. Policies use bounded windows, hysteresis/minimum dwell, quotas and `FREEZE_ADMISSION → DRAIN → INSTALL`. Lane reassignment drains scratch/VRF references, FU work, results, memory waiters and control messages before generation reuse. DCLS shadow and runahead shadow are different domains; unproven performance speculation can remain disabled in safety configurations.

## 5. Aggressive memory architecture

The objective is **earlier useful preparation, longer indirect-memory lookahead and less movement**, not simply adding caches. Architectural memory execution remains validated at the real AGU/MMU/LSQ and coherent observation point.

```mermaid
flowchart TB
    OCC["Confirmed fetched memory occurrence"] --> PRED["Intent / address / branch-confidence chooser"]
    PRED --> GATE["Read-only translation / permission / PMA gate"]
    GATE --> ELIG{"Ordinary permitted RAM<br/>and budget available?"}
    ELIG -- no --> DROP["Drop hint<br/>Main pipeline continues"]
    ELIG -- yes --> IMC["One IMC ingress model<br/>PA-compatible resident / MSHR matching"]
    HELPER["Isolated shadow/DVR address slice"] --> GATE
    IMC --> LINE["L1-backed clean line / sector placement"]
    LINE --> TOKEN["Occurrence-bound preview candidate<br/>Data location / version / transaction generation"]

    REAL["Actual renamed load<br/>Real AGU and current translation/permission"] --> VALID["LSQ ordering and byte forwarding<br/>Actual byte range / candidate freshness"]
    TOKEN -. optional hint .-> VALID
    VALID --> MATCH{"Candidate usable for this<br/>live demand attempt?"}
    MATCH -- yes --> VALUE["Validated demand value<br/>Normal durable completion"]
    MATCH -- no --> NORMAL["Ordinary demand cache/memory path"]
    NORMAL --> VALUE
    STORE["Real store address + data<br/>Independent SQ identity"] --> AUTH["Its own retirement / ordering authorization"]
    AUTH --> WRITE["Ordinary coherent store drain"]
```

### 5.1 Complementary preparation engines

- **MPP:** predictable upcoming memory instructions are recognized from confirmed instruction boundaries; last-address/stride and later specialist predictors generate candidates before backend issue. It attaches optional dynamic-occurrence tokens, not PC-only associations.
- **Shadow/DVR:** slice discovery snapshots valid sources, infers bounded loop/stride opportunities and executes future indirect loads such as `B[i+N] → address calculation → A[B[i+N]] prefetch`. Helper values are private and never substitute for the main instruction's load result.
- **Data-centric placement:** legal consumers prefer where their producer or validated memory data resides. Wrong tile is a transport/fallback decision, not an architectural squash.
- **Conventional prefetching:** stays as a baseline and useful complementary source; MPP/DVR must demonstrate benefit over it rather than replacing the comparator with no prefetcher.

### 5.2 Memory invariants

1. Check permissions/type before speculative traffic leaves the core. Baseline preview permits only ordinary cacheable idempotent RAM, valid TLB hits or explicitly checked Bare physical accesses. Drop TLB misses; no preview PTW or PTE A/D updates. No MMIO/AMO/LRSC/special-page preview.
2. MPP is not in mandatory fetch/decode/rename ready chains. Queue/token/bandwidth exhaustion or low confidence drops hints. Helpers have separate scratch/terminal credits and cannot exhaust main forward-progress reserves.
3. Merge physical transactions only after each consumer's permission/context checks, using compatible PA line, attributes and domain. Keep each demand/preview/element waiter's generation, byte mask, fault and cancellation identity.
4. A token names the dynamic fetch occurrence, context/code generation and later MacroTag/AttemptTag. Transport/MSHR generation is separate. Cancel one preview waiter without cancelling a merged demand; accepted responses still drain/absorb after kill.
5. Real loads recheck actual EA/PA, size/mask, alignment, translation/protection, LSQ ordering, youngest-older-store byte forwarding and freshness. PredVA equality, confidence and DataReady are not approval.
6. Tile-L0 is a clean L1-backed copy, not an autonomous coherent private cache. Store/AMO/snoop/eviction/refill/permission changes and reassignment invalidate or update authority. Line incarnation plus version prevents same-PA eviction/refill ABA. Hit/invalidate and validation/use races are serialized or replayed.
7. Predicted stores never write data, dirty bytes, authorize SQ drain or create atomicity. Optional ownership acquisition has coherence/false-sharing/side-channel effects even without changing bytes.
8. Finite token, register, attempt, lease and line-version tags need drain/quarantine or a proven live-reference bound before reuse/wrap. Epoch changes cannot accidentally discard surviving older work.
9. Private L0 and preview-only do not prove side-channel immunity. Shared cache/TLB/MSHR/interconnect/DRAM competition remains observable. Provide stop/drain/clear and a complete speculation-off mode.

### 5.3 Aggressiveness levels

| Level | Behavior | Enablement gate |
|---|---|---|
| Feature-off | Ordinary demand LSU and conventional prefetchers | Existing ISA/order/cache acceptance |
| Preview-only | MPP/IMC hints, occurrence tokens, optional clean L0 staging | MP-01–MP-04; same architectural results, bounded traffic and original QoS obligations |
| Compound execution | Validated load-to-ALU and ALU-to-SQ chaining | EF-05/EF-06 and MP-05/MP-06; per-member boundaries/intermediate recovery |
| Shadow/DVR | Isolated future address execution and prefetch | VX-01/VX-02; true lane/reference and demand-progress gates |
| Ownership preparation | Optional early destination permission acquisition | MP-07; actual coherent protocol, interference and security evidence |
| Early consume | Predicted candidate drives speculative dependents | MP-08; transitive poison/checkpoint/replay, confirmation before irreversible effects |

Arbitrary load-value prediction and selective dual-path branch execution are separate late experiments under the VX-04/MP-08 recovery contracts. They are not prerequisites for a competitive preview-only core. Translation discovery/page-walk warming is also later research, not permission to violate the initial read-only probe contract.

## 6. Kunminghu-class candidate configuration

**Candidate name: MosaicRV-K research point.** These values are proposed sweep inputs, not new accepted `config/geometry` keys or defaults. The target is an ASIC-class comparative architecture; fitting this whole point into a particular FPGA is not assumed. Smaller FPGA profiles must retain semantics without being advertised as the same performance configuration.

The [official Kunminghu V2 typical configuration](https://docs.xiangshan.cc/projects/user-guide/en/kunminghu-v2/typical-configuration/) supplies the baseline numbers below. It is a typical-configuration page, not a pinned runnable build or measured MosaicRV comparator. Its RAB=256 is not a RAS capacity. Match the chosen source/config/toolchain and all relevant memory/vector parameters before comparison.

### 6.1 Frontend, window and backing

| Component | Kunminghu V2 published baseline | MosaicRV-K candidate | Rationale / limitation |
|---|---|---|---|
| Architectural harts in experiment | Selected single-hart configuration | 1 primary hart | Helpers are not additional architectural throughput |
| Fetch bandwidth | Not specified by the cited configuration table | 32 B/cycle target | Must measure useful supply, branches/alignment and nonblocking misses |
| Decode / rename | 6 / 6 | 6 / 6 architectural instructions/cycle | Equal control admission width |
| Dispatch | Verify selected source | Up to 6 architectural members/cycle | Packet/uOP expansion admission separately bounded; not six arbitrary giant packets |
| Commit | 8 | Up to 8 instructions/cycle | Bursty completion drainage; steady input width remains six |
| Architectural ROB | 160 | 160 | Do not buy apparent advantage solely with a larger precise window |
| Integer PRF | 224 × 64-bit | 224 × 64-bit | Covers 32 architectural registers + 160-window demand with margin |
| FP PRF | 192 × 64-bit | 192 × 64-bit candidate | Actual bank/port/recoding costs included |
| Integer IQ | 4 × 24 = 96 | 2 × 24 L-path + 4 × 12 T-path = 96 | Illustrative distribution, not equivalent latency or free packet storage |
| FP/vector scheduling | FP 3 × 18; vector topology separately listed | FP 3 × 18 candidate; 16 vector descriptors plus bounded element queues | Additional descriptor/element metadata counted; do not equate descriptor count to scalar IQ capacity |
| BPU / decoded cache | Verify selected source | TAGE-class + BTB/RAS/confidence + optional decoded cache | Capacity, ports, prediction bandwidth and recovery must be frozen/characterized |
| VLEN | Verify selected source/configuration | 512-bit candidate, ELEN=64 target | Compare at the same supported VLEN/ISA; lane leasing never changes VLEN |
| Vector backing | 128 physical registers; exact layout needs source | 128 × 512-bit candidate = 8 KiB raw data | Candidate physical rename/partial-state design, not today's architectural VRF |
| Decoded architectural queue | Verify selected source | 32 members candidate | Length/bits/occurrence retained across width, redirect and compressed boundaries |

### 6.2 Physical execution and locality

| Component | MosaicRV-K candidate | Interpretation |
|---|---|---|
| L-path islands | 2 scalar clusters, 2 INT ALUs each | Four resident scalar ALUs; target one-cycle simple dependence with real registered bypass |
| Branch-capable paths | 4 candidate | Actual branch scheduling/update/redirect bandwidth needs measurement; paths are not necessarily four independent complete branch subsystems |
| Scalar multiply/divide | 2 pipelined multipliers + 1 iterative divider candidate | Shared capability-bound resources, initiation interval and timing explicit |
| Scalar FP | 3 arithmetic/FMA pipes + 2 divide/sqrt engines candidate | Numerical/flags/rounding correct; area and shared versus dedicated execution accounted |
| T-path | 4 tiles × 2 lanes × 64 bits | Eight lane slices, 512-bit aggregate provisioned width; achieved throughput depends on opcode and conflicts |
| T-path capabilities | Per-tile mask of implemented INT/FP/vector/memory-helper support | Capabilities are not all assumed free; scalar-on-lane issue requires real collectors and ports |
| Vector specials | Explicit permutation/gather/slide/reduction and divide resources | Bank access, routing and serialized operations can dominate; no implied full-width every-cycle arbitrary permutation |
| Register-value caches | 32 × 64-bit entries at each of 6 execution sites | 1.5 KiB raw data plus tags/metadata; write-through PRF backing initially |
| Tile-L0 | 2 KiB at each of 6 sites | 12 KiB extra raw data, plus version/domain/sector metadata; clean L1-backed |
| Completion | Per-site result FIFOs and bounded hierarchical routing | Depth/credits generated from actual FU concurrency; no global CDB or loss on WB contention |
| Remote route | Registered, finite-credit transport | Latency measured per hop; locality helps only when age/progress/legality permit |

**Resource accounting:** eight T lanes are additional physical resources relative to four resident L-path ALUs. A borrowed lane cannot execute scalar, vector and helper work simultaneously. Scalar FP and lane FP must specify whether hardware is shared or replicated. Local caches, extra queues, helpers, routing and fusion matchers all consume area/energy. The candidate is not an iso-area Kunminghu configuration just because width/ROB match.

### 6.3 Memory, translation and lookahead

| Component | Kunminghu V2 published baseline | MosaicRV-K candidate |
|---|---|---|
| Scalar load / store-address / store-data | 3 / 2 / 2 units | 3 / 2 / 2 demand paths |
| LQ / SQ | 72 / 56 | 72 / 56 architectural identities |
| L1I | 64/128 KiB configurable | 64 KiB, 4-way, 256 sets, nonblocking |
| L1D | 64/128 KiB configurable | 128 KiB, 8-way, 256 sets, 8 banks candidate |
| Coherence line / L0 sector | Verify source | 64 B / 16 B; four sectors per line |
| L2 | 512 KiB–1 MiB, 8-way inclusive | Private 1 MiB, 8-way candidate; inclusion policy frozen for comparison |
| LLC | 2–16 MiB, 16-way noninclusive | System-level 8 MiB candidate; equal topology/latency/bandwidth for experiments |
| L1D MSHRs | Verify selected source | 32 total; 24 demand/PTW-reserved, max 8 speculative |
| Speculative MSHR use | Verify prefetch implementation | At most 4 MPP + 4 helper; zero-budget disable supported |
| Translation | Sv39/Sv48 and virtualization listed | Full target obligations; 2 demand walkers candidate; TLB/STLB geometry/ports separately frozen |
| Preview translation | Not established by this table | Read-only valid-hit probe; TLB miss drop, no speculative PTW/A-D updates |
| Preview tokens | Not established by this table | 64 occurrence-bound candidates |
| Shadow window | Not established by this table | 256 address-slice operations, sweep 128–512 |
| Preview queue | Not established by this table | 32 candidates; pressure drops hints |
| L1 load-to-use | 4 cycles published | 4-cycle shared-L1 target; local L0 benefit measured, not assumed |

Demand/PTW may borrow unused speculative capacity; preview/helper traffic cannot allocate from the 24-entry reserve. PTW and aged noncritical architectural requests also need bounded service, not just critical-load preference. Helper memory responses have independent scratch sinks, so they cannot hold a demand terminal credit indefinitely. A single preview miss may still impose bounded non-preemptible service delay; priority is not a zero-interference claim.

Vector memory may expand into more element transactions than scalar issue widths. Coalesced requests share real AGU/TLB/cache-bank/return resources; the candidate does not promise three scalar loads plus an unlimited vector stream each cycle. MSHR count is not achieved MLP: lower-cache ports, bridge/interconnect IDs, miss latency and return bandwidth must support real concurrency.

### 6.4 Machine-readable candidate sizing (not a runnable profile)

This JSON uses descriptive names for checking the document's own arithmetic. It is **not** a drop-in manifest/schema and does not assert that current RTL consumes these parameters. No whole-core issue rate, clock, area or energy is implied.

```json
{
  "candidate": "MosaicRV-K",
  "architectural_harts": 1,
  "decode_width": 6,
  "rename_width": 6,
  "dispatch_members": 6,
  "retire_width": 8,
  "decoded_queue_members": 32,
  "rob_entries": 160,
  "integer_architectural_registers": 32,
  "integer_prf_entries": 224,
  "fp_prf_entries": 192,
  "latency_clusters": 2,
  "alu_per_latency_cluster": 2,
  "latency_iq_entries_per_cluster": 24,
  "throughput_tiles": 4,
  "throughput_iq_entries_per_tile": 12,
  "lanes_per_throughput_tile": 2,
  "lane_bits": 64,
  "vlen_bits": 512,
  "vector_prf_entries": 128,
  "vector_descriptors": 16,
  "register_cache_entries_per_site": 32,
  "register_cache_value_bits": 64,
  "tile_l0_bytes_per_site": 2048,
  "lq_entries": 72,
  "sq_entries": 56,
  "scalar_load_paths": 3,
  "store_address_paths": 2,
  "store_data_paths": 2,
  "cache_line_bytes": 64,
  "l0_sector_bytes": 16,
  "l1i_bytes": 65536,
  "l1i_ways": 4,
  "l1d_bytes": 131072,
  "l1d_ways": 8,
  "l1d_banks": 8,
  "l2_bytes": 1048576,
  "l2_ways": 8,
  "llc_bytes": 8388608,
  "llc_ways": 16,
  "l1d_mshrs": 32,
  "demand_ptw_reserved_mshrs": 24,
  "speculative_mshr_cap": 8,
  "mpp_mshr_cap": 4,
  "helper_mshr_cap": 4,
  "preview_queue_entries": 32,
  "preview_token_entries": 64,
  "shadow_window_operations": 256,
  "demand_page_walkers": 2,
  "preview_ptw_enabled": false,
  "early_consume_enabled": false,
  "ownership_preparation_enabled": false
}
```

Sizing checks: decode≥rename; ROB≥2×rename; integer PRF≥32+ROB; integer IQ total=96; lanes×64=512; sectors divide the line; cache sets/banks have integral power-of-two mappings; 24+8=32 MSHRs and 4+4≤8 speculative allocations. These are necessary sizing checks, **not a complete legality/configuration proof**. Real operand/result ports, same-cycle allocation/retirement, FU initiation intervals, vector rename/restart, transport wait graphs, tag wrap and physical clock constraints remain implementation gates. A 64-bit RC entry stores a scalar value or lane fragment, not a full 512-bit vector without additional entries and tags.

## 7. Competitive hypothesis and experiment design

MosaicRV-K is worth evaluating because it protects CPU-like dependence latency while using GPU-like machinery to attack irregular-memory stalls, movement and mismatched execution granularity. No defensible speedup percentage follows from the diagram or parameter table.

| Hypothesis | Positive workload / comparison | Failure or no-go observation |
|---|---|---|
| L-path protects critical scalar latency | Dependent chains and branch-heavy code, fixed versus L/T routing | Local path loses clock/latency or remote traffic stalls it |
| Fusion reduces backend movement | Fusion off/on, same binary/input and per-instruction state | Intermediate value loss, partial-member recovery error or matcher/compound timing outweighs traffic savings |
| MPP prepares useful data earlier | Conventional prefetch baseline versus MPP; repeated/stride/mixed patterns | Low accuracy/timeliness, pollution or worse demand tail latency |
| DVR exposes indirect MLP | Graph/index-chain workloads, equal miss/bandwidth budget | Helper consumes demand capacity, lacks valid future seeds or makes useless traffic |
| Exact representations save useful work | Uniform/affine and short mixed-vector workloads | Materialization/metadata cost dominates or RVV numerical/partial-state semantics differ |
| Dynamic ownership benefits phases | Fixed partition versus leases with phase changes | Switching/drain oscillation, unfairness or negative elapsed-time result |

Use two experiments with different claims:

1. **Policy ablation:** identical MosaicRV physical capacity, queues and ISA; disable one mechanism at a time. Account for storage/ports added by the mechanism even if its policy is off.
2. **Kunminghu comparison:** pin source/configuration/toolchain, use the same ISA subset, binary/input/workload definition, frontend/window/cache/vector settings and measurement interval. Reconcile execution resources, helper/local storage, network and physical area/frequency rather than treating matched ROB as matched hardware. Where resources are unmatched, follow the project's normalized-metric restrictions and do not claim absolute superiority.

Report architectural instructions/cycle separately from packet/uOP issue, RVV elements/cycle, effective bytes/cycle and completed application work. Fusion cannot inflate `instret`; RVV must not be judged solely by instruction IPC. Include warmup, discovery, freeze/drain/install, recovery, helper waste, pollution, traffic, per-hart slowdown and service tails. Verilator wall time is not target-core performance. Actual frequency, area and energy require real physical/tool/instrument evidence.

The [DVR primary paper](https://users.elis.ugent.be/~leeckhou/papers/MICRO2023.pdf) demonstrates a research opportunity, not this configuration's gain: its reported 2.4× harmonic mean is for selected graph/database/HPC workloads on an x86 Sniper 5-wide/350-ROB/24-MSHR baseline. Its 1139 bytes are incremental metadata while reusing substantial execution/register resources, not the total helper cost here. Mini-MDP and other unlocated numerical claims remain unverified as recorded in the reference ledger. Do not add percentage estimates from overlapping optimizations.

## 8. Current implementation gap and staged handoff

This document does not close existing findings. Current baseline observations are recorded in [PROGRESS](../results/PROGRESS.md), [REVISION](../results/REVISION.md) and the accepted ledger; latest per-item evidence supersedes older prose. Known research entry gates include the held retire/ROB second-insert path, actual width consumption, full RVV/NARROW/EEW/reference acceptance, true parallel lane configurations and core-integrated memory service/QoS. Existing local bypass, LLB, prefetch and unit-level lane/QoS modules are foundations, not proof of the target blocks.

| Order | Existing subcards / owner | Required handoff | Initial state |
|---|---|---|---|
| 0 | Existing scalar/vector/config/reference/memory owners | Correctness findings handled; S-1–S-4 real consumers; V-060 lane/reference and V-063 service requirements intact | Per existing ledger/report |
| 1 | EF-01 frontend; EF-02/EF-03 fabric | Actual supply, legal L/T paths, bounded criticality/locality and generation provenance | PROPOSED / BLOCKED by prerequisites |
| 2 | MP-01/MP-02 frontend-MMU-IMC | Read-only intent/probe, one response-ownership model, budgets/drop/no-main-stall | PROPOSED; live ingress BLOCKED on service gate |
| 3 | MP-03/MP-04 token-LSQ-cache | Occurrence/attempt matching, cancellation/ABA, byte forwarding and L1/L0 freshness | BLOCKED on earlier gates |
| 4 | EF-04–EF-06; MP-05/MP-06 PRF-fusion-LSQ | PRF-backed RC, candidate versus approved packet, member boundaries and intermediate materialization | PROPOSED / BLOCKED |
| 5 | VX-01–VX-03 shadow-vector owners | Isolated scratch, real lane/ref paths, permitted indirect prefetch, exact representation fallback | PROPOSED / BLOCKED |
| 6 | VX-04 broker/PMU owner | Real signals, fixed-policy replay, hysteresis and complete outstanding drain | BLOCKED |
| 7 | MP-07/MP-08 coherence-recovery-security | Optional ownership evidence; then full transitive speculation recovery and disable/security proof | Late research; disabled |

No new I/V/H task IDs are introduced. This synthesis references the existing 18 research subcards rather than duplicating their definitions or upgrading their status. For each enabled microstep, track owner, source/config/interface hash, predecessors, fields/lifecycle, real positive and negative cases, first-divergence replay, artifact identity, reviewer and next gate. Safety/FPGA/ASIC modes add their own proofs; they do not become unconditional prerequisites for feature-off p0.

## 9. Acceptance boundaries for this diagram document

- Markdown links and source/task references must pass the existing documentation checker, with this file added to the explicit inventory.
- All four Mermaid diagrams must parse/render; visual structure is not protocol or timing proof.
- The JSON candidate must parse and its stated sizing/budget equations must hold; it is not a runnable hardware configuration.
- No diagram edge grants prediction/helper/local-cache state architectural authority. Existing ISA/ordering/freshness/recovery contracts prevail if a block abbreviation is ambiguous.
- Future synthesis must explicitly characterize decoder/rename width, local bypass, fusion chains, RC comparison, coalescer/MSHR matching, validation/invalidation and completion fanout critical paths.
- Original research bytes, delivered ledger, capability advertisements and existing task acceptance remain unchanged.

**Recommended end state:** a conventional-strength precise control plane with an unconventional dataflow and memory plane. The L-path prevents ordinary scalar instructions from paying the full flexibility cost; the fabric changes operation granularity and placement; MPP/shadow prepare memory before normal issue; precise validation and retirement keep those freedoms invisible to RISC-V software.

### 9.1 Observed document verification

The integrated `make check-docs`, `tools/check_coverage.py` and `tools/check_records.py` passed: 24 planning documents, 254 local links, unchanged 239 I/V/H packages and 642 acyclic dependency edges; existing accepted records remain 85 packages and 102 registered cases. No processor cases were run for this document.

All four Mermaid blocks parsed and rendered in Chromium using Mermaid 11.12.0: compact overview 12 nodes/17 edges, detailed core 40/67, fusion 9/9, memory flow 17/16. Screenshots were inspected; the detailed graph requires full-size SVG/zoom, so the compact overview is provided for ordinary page width. Browser rendering does not prove microarchitectural correctness.

A throwaway check parsed the JSON directly from this file and validated the stated width/ROB/PRF/IQ/lane equations, cache set/bank integrality, L0/RC/vector raw backing sizes, token/queue sizing, 24+8 MSHR partition, 4+4 speculative cap and disabled late-speculation flags. L1I/L1D/L2/LLC sets were 256/256/2048/8192. No runnable geometry profile, RTL, capability advertisement, permanent test or generated image was added.

## 10. Configuration-family follow-on

The [configuration plan](configuration-plan.md) specializes this ideal topology into safety-first DCLS/TMR, RV64 microcontroller/edge builds and the recommended four-wide MR-B4 balanced performance point. MosaicRV-K remains the larger comparison ceiling. These are different named ISA/resource contracts, not runtime changes to VLEN, automatic safety certification or existing generated profiles. MR-B4 shares scalar-FP execution with its four T lanes and explicitly counts helper/local-storage/port costs; the safety base disables unproven speculation and gates effects before comparator/voter release.

The same plan §10 adds **MR-X**, an eight-wide CPU plus eight shared T tiles/64 physical 32-bit lane slices and an explicit 32-thread-warp kernel domain. Resident registers/scoreboards, divergence, workgroup-local SRAM, barriers, launch/runtime, occupancy and separate CPU/SIMT demand reserves make it different from wider RVV or transparent cohort. Its kernels are a versioned execution environment, not extra standard harts or arbitrary RV64 binaries; CPU/RVV/SIMT/helper sharing lowers each simultaneous peak. MR-X is the high-budget research destination, MR-B4 remains the balanced first physical target, and neither introduces a measured speedup or runnable profile.
