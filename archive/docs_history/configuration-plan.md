# MosaicRV configuration family: safety, edge/control, balanced performance and explicit SIMT beast

**Status: configuration design plan; no new runnable profile, RTL capability, Fmax/area result, fault-coverage claim or certification.** These targets extend the ideal [core block diagram](core-block-diagram.md). They do not replace `p0`–`p3`, weaken existing package acceptance, or imply that today's generator can elaborate these geometries.

## 1. Decision: three objectives need different physical configurations

Recommended family:

| Requested objective | Candidate build | Main decision |
|---|---|---|
| Safety-first, lockstep | **MR-S-DCLS** | Two independent conservative replicas, one logical hart; detect disagreement and fail closed |
| Safety-first, TMR | **MR-S-TMR** | Three replicas plus protected pre-effect majority voting; mask a defined single independent replica fault, with explicit degradation/recovery |
| Microcontroller-oriented | **MR-MCU** | Small RV64 control core, TCM/PMP/interrupt focus; omit expensive speculative/vector machinery |
| Edge compute | **MR-EDGE** | Two-wide scalar control, small integer-vector fabric, bounded preview/local fusion; no large application-processor memory hierarchy |
| Balanced full-feature research | **MR-B4** | Four-wide control, 128 ROB, four 64-bit throughput lanes, limited local fusion and memory helpers; prioritize attainable clock and useful work per area |
| Explicit-SIMT performance beast | **MR-X** | Eight-wide CPU control plus eight SIMT-capable T tiles, 32-thread warps, resident warp state, shared memory and coalesced demand service; a separate high-budget execution-environment target (§10) |

**MR-B4 is the recommended next balanced implementation target; MR-X is the additional performance-beast target.** MosaicRV-K remains the six-wide CPU-oriented comparison point, while MR-X explicitly goes beyond “a CPU with a better vector unit.” MR-MCU is control-oriented, not the member expected to demonstrate every fabric mechanism. MR-EDGE is the intermediate deployment point. MR-X's kernel thread/warp semantics and cost must not be retroactively advertised as capabilities of MR-B4 or existing p0–p3.

All builds retain RV64; this plan does not silently switch to RV32 to meet a footprint. Reduced ISA subsets are separately named build contracts, not full RVA23 claims. If software or physical constraints eventually require RV32, that is a new ISA/toolchain project decision.

### 1.1 Source and authority

- [Architecture review](architecture-review.md) §§5, 7, 8, 11.1 and 15: ownership, progress, memory, RVV, lockstep and new pipeline boundaries.
- [Safety stage](stage-9-lockstep-safety.md) §8: DCLS versus runahead shadow, consequential state, pre-effect comparison and physical redundancy.
- [Implementation plan](implementation-plan.md) §§1.1, 3.2 and 13; [validation plan](validation-plan.md) §10; [scalability plan](scalability-plan.md) §§3 and 7.
- [Platform plan](platform-plan.md) §11, [FPGA guide](stage-7-fpga-hardware.md) §8 and [ASIC guide](stage-8-asic-release.md) §8: actual memory macros, clocks, replication, routed timing, DFT and claim gates.
- [Memory preview](stage-3-memory-system.md) §8, [execution/fusion](stage-2-execution-fabric.md) §8 and [vector/helper](stage-4-vector-locality.md) §8 contracts.

The current [implementation ledger](../config/status/implementation_status.json) and [progress reports](../results/PROGRESS.md) govern actual delivery. Existing second-insert/retirement, configuration-consumption, vector/reference and core-service/QoS gates remain in force. Candidate tables are not evidence that those gates have been resolved.

## 2. Common configuration table

Values are per **execution replica**, except explicitly shared memory/system resources. A redundancy group is one logical hart, not two/three independent programs. Optional external platform CPUs and accelerators are outside these counts.

This table compares the five compact control/edge/balanced builds. MR-X adds a separate explicit-SIMT domain and its high-budget sizing/occupancy model in §10; warp state is not another CPU replica or a wider architectural vector.

| Axis | MR-S-DCLS / MR-S-TMR | MR-MCU | MR-EDGE | MR-B4 |
|---|---:|---:|---:|---:|
| Logical harts | 1 / 1 | 1 | 1 | 1 initially |
| Execution replicas | 2 / 3 | 1 | 1 | 1 |
| Fetch-byte target/cycle | 8 | 8 | 16 | 32 |
| Decode / rename / dispatch / retire members | 1 / 1 / 1 / 1 | 1 / 1 / 1 / 1 | 2 / 2 / 2 / 2 | 4 / 4 / 4 / 4 |
| Decoded queue members | 8 | 8 | 16 | 24 |
| Architectural ROB entries | 32 | 16 | 64 | 128 |
| Integer PRF entries | 64 | 64 | 96 | 192 |
| Integer PRF banks | 2 | 2 | 4 | 4 |
| L-path clusters × ALUs | 1 × 1 | 1 × 1 | 2 × 1 | 2 × 1 |
| L-path IQ per cluster | 8 | 8 | 12 | 16 |
| T-path tiles × lanes/tile × lane bits | 0 | 0 | 1 × 2 × 64 | 2 × 2 × 64 |
| T-path packet queue entries/tile | 0 | 0 | 8 | 12 |
| Scalar load / store-address / store-data paths | 1 / 1 / 1, shared serialized service | 1 / 1 / 1, shared service | 1 / 1 / 1 | 2 / 1 / 1 |
| LQ / SQ | 8 / 8 | 4 / 4 | 16 / 16 | 32 / 24 |
| Integer MUL/DIV | 1 iterative shared engine | 1 iterative shared engine | 1 multiplier + 1 divider | 1 pipelined multiplier + 1 divider |
| Scalar F/D | Off in base build | Off | Off in E0; separate validated option | On target; arithmetic shares T-lane FP capacity |
| FP PRF | 0 | 0 | 0 in E0 | 64 candidate |
| Vector ISA target | None in safety base | None | Zve64x integer-vector target | Full V target |
| VLEN / ELEN | Not advertised | Not advertised | 128 / 64 | 256 / 64 |
| Vector backing | None | None | 32 architectural × 128 bits; no vector rename initially | 96 physical × 256 bits candidate |
| Vector descriptors | 0 | 0 | 1 | 4 |
| Privilege/translation | M/U + PMP; Bare | M/U + PMP; Bare | M/U + PMP; Bare in E0 | M/S/U + PMP + Sv39 initially |
| Critical program/data storage | Shared protected I/D TCM 64/64 KiB | I/D TCM 32/32 KiB | I/D TCM 32/32 KiB | Optional platform integration, not base footprint |
| L1I / L1D | Off on critical-control candidate path | Off | 16/16 KiB, 2-way | 32/64 KiB, 4-way |
| L2 | None | None | None in E0 | 512 KiB, 8-way |
| LLC | None | None | Platform-specific; not required | Optional system cache, not required for local experiment |
| Tile-L0 | Off | Off | 512 B/site × 3 sites = 1.5 KiB | 1 KiB/site × 4 sites = 4 KiB |
| Scalar/lane RC | Off; normal registered bypass retained | Off | 8 × 64-bit entries/site × 3 | 16 × 64-bit entries/site × 4 |
| L1D MSHRs / demand reserve / speculation cap | 0 / 0 / 0 | 0 / 0 / 0 | 8 / 6 / 2 | 16 / 12 / 4 |
| MPP/helper miss caps | 0 / 0 | 0 / 0 | 1 / 1, helper option gated | 2 / 2 |
| Preview queue / tokens | 0 / 0 | 0 / 0 | 8 / 16 | 16 / 32 |
| Shadow-window operations | 0 | 0 | 64, optional and initially off | 128 |
| Fusion members / scan window | 1 / 0; no multi-instruction fusion | 1 / 0 | 2 / 4 | 3 / 8 |
| Early consume / ownership preview | Off / off | Off / off | Off / off | Off / off |
| Broker policy | Static approved safety mode | Static | Static/manual budgets before adaptation | Hysteretic bounded adaptation after fixed-mode proof |

A 1/1/1 memory-path listing is not three concurrent transactions. Stores have separately tracked address/data readiness; arbitration, cache banks and response capacity determine throughput. Vector elements and helpers share the declared actual memory slots; they do not create unlimited additional AGUs or ports.

The TCM capacities for safety are **shared protected payload**, not implicitly replicated fault-tolerant SRAM. The TCM capacities for MR-EDGE are additional to its L1 storage. These builds do not assume one configuration simultaneously possesses every optional platform memory.

## 3. Safety-first configuration: MR-S-DCLS and MR-S-TMR

### 3.1 Scope and execution policy

Base ISA target: RV64IMAC with Zicsr/Zifencei and accepted counter/PMP support, M/U privilege, Bare addressing; exact advertised extensions follow the manifest and evidence. No F/D/V, S/H/VM, cohort, helpers or full RVA23 advertisement in the base safety build. A certified/qualified claim would need the applicable system standard, hazard analysis and independent assessment; **no SIL/ASIL level is assigned here**.

Use a one-wide, **ordered-issue safety policy**: conservative scheduling, fixed routes, no memory disambiguation speculation, no branch prediction in the base timing mode, no cache replacement uncertainty in the critical TCM address ranges. Rename/ROB can remain for precise long-latency results and diagnostics, but younger work is not allowed to create an unbounded speculative backlog. This policy is a new implementation mode, not a claim that the current OoO RTL already implements an in-order safety core.

- Keep registered local bypass and ordinary precise completion.
- Disable MPP, Tile-L0, shadow/DVR, RC, multi-instruction fusion, compressed vector representations, alternate-path/value prediction and adaptive resource leasing.
- Do not let a broker/PMU/firmware toggle silently re-enable disabled modes. Freeze mode permissions in a protected build/configuration identity.
- Use ECC/parity on register/control storage as chosen by fault model, SECDED-capable TCM macros, address/control protection, error reporting and scrubbing. Raw payload budgets do not include these bits.
- Iterative division and memory arbitration still introduce latency. Ordered issue and TCM simplify WCET but do not prove constant time. Freeze worst-case divider/interrupt/bus/ECC/redundancy latencies and environment bounds.
- If a critical request cannot finish within its permitted response budget, an **independent fault controller/watchdog** must drive the safe-output path; a hung CPU cannot be required to execute its own emergency handler.

### 3.2 DCLS: detect, do not decide which replica is correct

```mermaid
flowchart TB
    INPUT["Synchronized external events<br/>Protected input sequence and response distribution"]
    A["Replica A<br/>Independent PC / maps / ROB / PRF / LSU / CSR"]
    DELAY["Configurable input alignment delay<br/>Candidate D = 2 cycles, not a coverage claim"]
    B["Replica B<br/>Independent architectural computation"]
    OBS["Age/sequence-aligned observation queues<br/>Compare requests, values, traps and effects"]
    CMP{"Complete records agree<br/>within the approved window?"}
    RELEASE["Protected authorization gate<br/>Exactly one external transaction or effect"]
    MEMORY["Shared ECC TCM / platform bus<br/>Read once; protected response to both replicas"]
    FAULT["Independent fault controller<br/>Block pending effects / safe halt or reset"]
    INPUT --> A
    INPUT --> DELAY --> B
    A --> OBS
    B --> OBS
    OBS --> CMP
    CMP -- yes --> RELEASE --> MEMORY
    MEMORY --> INPUT
    CMP -- mismatch or timeout --> FAULT
```

D=2 is an initial alignment sweep point, not an established detection latency or common-cause guarantee. D=0 spatial mode is another separately verified option. Architectural/transaction sequence keys, not raw cycle numbers alone, align observations under stalls. No finite buffer or timeout allows early release of an unmatched effect.

Compare independently computed load/store/AMO/MMIO request records **before bus acceptance**, not merely retirement. Issue one approved physical transaction and distribute its response with protected address/transaction binding. A device read must not be issued once per replica. The shadow must independently derive its address, permission verdict and data/control intent; it must not simply echo the main replica's computed permission or result.

Observation identity includes dynamic instruction/attempt, original PC/bits/length, current context/privilege, address/width/byte mask/request kind, architectural destination/value, CSR/flags/trap/interrupt decision, store authorization and response ownership. Completeness is access-specific. Do not replace full comparisons with an unchecked hash or compare only final application signatures.

Architectural retire and irreversible release are gated by agreement. Pending store/MMIO/atomic/input-ack effects remain buffered until checked. Accepted earlier obligations still drain exactly once after a later fault. On mismatch, DCLS cannot choose a correct result: stop new effects and enter the defined safe state, retaining first-divergence diagnostics.

### 3.3 TMR: whole-record majority before effects

```mermaid
flowchart TB
    INPUT["Protected sequenced external inputs"]
    A["Independent replica A"]
    B["Independent replica B"]
    C["Independent replica C"]
    ALIGN["Bounded sequence/age alignment<br/>Pending request and architectural records"]
    VOTE{"At least two complete<br/>matching records?"}
    GATE["Protected voter and authorization path<br/>Exactly one approved external effect"]
    SHARED["ECC/address-protected memory and bus<br/>Shared-domain residual risks explicit"]
    DEGRADED["Record dissent / diagnose / quarantine<br/>Bounded degraded-mode policy"]
    FAIL["No quorum, voter fault or shared fatal fault<br/>Independent safe-state controller"]
    INPUT --> A
    INPUT --> B
    INPUT --> C
    A --> ALIGN
    B --> ALIGN
    C --> ALIGN
    ALIGN --> VOTE
    VOTE -- matching majority --> GATE --> SHARED
    SHARED --> INPUT
    VOTE -. one dissenting or missing replica .-> DEGRADED
    VOTE -- no valid majority --> FAIL
    GATE -. protection failure .-> FAIL
```

Vote for a **complete matching canonical record**, including its identity, opcode/PC, context, address/mask and outcome. Bitwise voting across unrelated record fields could synthesize a request that no replica actually produced. Quorum means two independent matching records for the same event; a stalled third replica needs a separately bounded timeout/degradation policy, not an unbounded queue or a fresh identity.

TMR can mask a defined fault confined to **one independent execution replica**, provided voter/input/gate integrity and the system fault assumptions hold. It does not cover two faulty replicas, correlated clock/power/reset/software/design errors, unprotected common memory, a faulty shared address decoder or an unprotected voter. The voter is not magically trusted: use monitored/duplicated or suitably redundant voter/gate structures with a failure detector, no unsafe shared final mux, synthesis preservation and fault injection. The exact protected-voter implementation is a signoff input, not supplied by the numeral three.

A voted correct effect does not heal the faulty replica's internal maps/PRF/ROB/CSR. Record dissent; diagnose and quarantine or reintegrate only through a proven reset/checkpoint/state-transfer protocol. Never replay already accepted MMIO/stores during reintegration. Until three sound independently synchronized replicas exist again, the system **has not restored single-replica masking margin**. Default policy after quarantine is bounded controlled completion only if hazard analysis permits, otherwise transition to a safe state; a two-healthy-replica group behaves as fail-closed DCLS, not enduring TMR.

### 3.4 Redundancy and shared-domain ledger

| Structure | DCLS / TMR accounting and obligation |
|---|---|
| PC/decode/maps/free list/ROB/PRF/IQ/FU/LSQ/CSR/trap state | Independently replicated 2× / 3×; no synthesis merging of functionally equivalent replicas |
| INT PRF raw data | 64 × 8 B = 512 B/replica; 1024 B DCLS, 1536 B TMR, before tags/ECC/ports |
| Timing/observation buffers | Additional delay/alignment/pending-effect capacity; include worst permitted stalls and all live identities |
| I/D TCM raw data | Shared 64+64 KiB = 128 KiB in this candidate; ECC/address/control/common-mode analysis required |
| Comparator or voter / authorization gate | Explicit added area, timing and failure coverage; not inside the 2×/3× core shorthand |
| Input distribution / bus / interrupt/timer / clock/reset/power | Protected shared infrastructure or listed residual common-mode risk; lockstep alone is insufficient |
| DMA/debug/loader | Permission/ownership rules; debug/test cannot bypass live safety gate; ECC on payload alone is insufficient |
| Safe outputs | Independent monitored peripheral/actuator path, with explicit detection-to-safe-action budget |

Let `A_replica` be actual synthesized single-replica execution/control area, excluding chosen shared SRAM. Budget DCLS as `2*A_replica + A_compare + A_alignment + A_gate + A_shared_protected`; TMR as `3*A_replica + A_voter_protection + A_alignment + A_gate + A_shared_protected`. Do not claim exactly 2×/3× system area or divide execution time by replica count. There is still one logical program stream.

Physical acceptance requires actual separated replicas, preserved redundancy, correlated-fault assumptions, clock/reset/power protection, CDC/RDC coverage, voter/gate timing, ECC/error-path timing and no DFT/debug bypass. FPGA and ASIC safety evidence are separate; matching fault-free outputs is not a diagnostic-coverage measurement.

### 3.5 Safety acceptance and implementation order

1. Freeze fault model, safe state, allowable degraded behavior, diagnostic interval, FTTI and maximum environment/response bounds under I-087. TMR remains a later research mode under the existing safety tasks, not an already accepted variant.
2. Implement one replica's precise ordered mode, interrupt/WFI/reset/PMP/TCM behavior and conservative resource consumption; prove independent ISA correctness before replication.
3. Implement DCLS alignment/complete observation/pre-effect gate; inject active PC/address/permission/value/CSR/order/tag/credit faults and compare/gate/input-buffer faults. Require detected mismatch or valid protected failure before harmful external effects.
4. Add ECC/address/control, DMA/debug, stuck-response, clock/reset and physical-common-mode campaigns. Record corrected/detected/undetected faults and coverage exclusions separately.
5. Implement TMR protected whole-record quorum and dissent behavior only after DCLS evidence. Cover one transient, one persistent or hung replica, all three identity combinations, voter/gate corruption, no quorum and reintegration without duplicate effects.
6. Validate worst-case fault-detection plus safe-action time against FTTI, including output-gate queues and external acknowledgement; no unmeasured constant-time or availability claim.

Owners/gates: safety I-087–I-091, V-081–V-084 and H-048/H-049, plus relevant scalar/memory/platform package owners. These candidates are PROPOSED/BLOCKED on ordered-mode, redundancy, protection and physical evidence; no mandatory safety burden is added to non-safety p0 builds.

## 4. Control and edge configurations: MR-MCU and MR-EDGE

### 4.1 MR-MCU: prioritize control latency, small state and integration

Base target: RV64IMAC/Zicsr/Zifencei with accepted counters/PMP, M/U privilege, Bare addressing. ROM/TCM boot, interrupt/timer/WFI, fault diagnostics, a simple ordered memory endpoint and explicit DMA/debug ownership. No Linux/full-RVA23 claim. C improves code density; removing A or other capabilities would be a separately named software-visible build, not a silent optimization.

- One-wide, 16-entry ROB, 64-entry INT PRF, one local cluster/ALU with 8 IQ entries, iterative MUL/DIV and 4/4 LQ/SQ.
- 32 KiB instruction + 32 KiB data TCM, no transparent cache in the initial critical address space. ECC is a selected implementation choice; without the safety redundancy/protection campaign it does not make this a Safety-certified processor.
- Static local routing, no global scheduling network, no speculative memory helper, no multi-instruction fusion hardware and no vector/FP storage. Compile omitted blocks out rather than merely clock-gating a large backend.
- Ordered memory, bounded bus arbitration and directly traceable interrupt latency. DMA access to TCM must obey ownership/slot rules. For A/LRSC-enabled RAM, the serialization/reservation path includes all writers; otherwise DMA writes to those ranges are excluded by platform ownership.
- Do not call TCM deterministic if DMA can monopolize ports or memory errors stall indefinitely. Bound those effects and define safe timeout/error behavior.

This is not the minimum conceivable MCU: maintaining the project's RV64/pipeline/state lineage costs more than a tiny RV32 in-order core. The tradeoff is software/common-interface reuse and a scalable path to MR-EDGE, not a claim to beat dedicated ultralow-power MCUs.

### 4.2 MR-EDGE E0: small fabric with useful unconventional behavior

Base E0 target: RV64IMAC/Zicsr/Zifencei + **Zve64x**, M/U/PMP, Bare addressing, VLEN=128/ELEN=64. Integer-vector capability is explicitly not full V or F/D. Optional E1 F/D/Zve64d and E-Linux S/U/Sv39 are distinct future overlays with their own register, memory and software evidence; their costs are not included in E0 numbers.

- Two-wide control, 64 ROB/96 INT PRF; two local ALUs and one two-lane T tile. IQ/packet capacity: `2*12 + 1*8 = 32` entries, with packet/member expansion metadata additionally accounted.
- One architectural vector descriptor in flight, unrenamed 32×128-bit vector state = 512 B raw data. Initially gate younger architectural progression around the descriptor as required by the existing conservative vector contract. This deliberately limits concurrent scalar/vector execution; it is **not** MR-B4's vector-rename model.
- Retain exact integer uniform/affine representation as a later optional acceleration; mask/tail/vstart/EEW/EMUL/restart and full claimed Zve64x coverage still need independent reference evidence.
- 16 KiB 2-way L1I/L1D with 64-byte lines and four D banks; 32/32 KiB TCM for explicitly mapped real-time/control regions. Cacheable versus TCM regions, DMA coherence or software maintenance and atomic PMAs are explicit.
- 8 D MSHRs with 6 reserved for demand (and future demand PTW if the overlay exists); maximum 1 MPP + 1 helper miss. Six demand reserves are not consumed by preview. One upstream external transaction would still serialize this configuration, so end-to-end IDs/return queues must match MSHR intent.
- 8 preview-queue/16 token entries, 512 B clean L0 at each of 3 sites, 8 scalar/lane RC entries per site. MPP uses permission-checked Bare or valid-TLB-hit ordinary RAM probes, not page walks or MMIO.
- Start with manual/static budgets and at most adjacent two-member integer/address fusion within a four-member scan window. No combinational arbitrary ALU chain; registered forwarding and independent retirement remain mandatory.
- A 64-operation address shadow and one helper lane are optional, initially off. Enable only with actual lane/ref/QoS and isolated scratch acceptance. The helper uses spare lanes, not permanent extra compute capacity; demand vector work can revoke admission, and already issued work drains safely.

### 4.3 Edge deployment and measurement gates

For MCU/control: measure interrupt entry/service and worst response time, code/TCM capacity, WFI residency, actual idle leakage/dynamic power and platform-I/O behavior. For E0 compute: measure cycles and useful elements/bytes on filtering, small matrix/integer inference kernels, sensor processing, streaming and indirect lookup; software library fixed-point behavior must be exact and not mistaken for approximate ISA arithmetic.

Compare MR-MCU with the same control ISA/workload and MR-EDGE with feature-off equal-resource variants. Publish F/D/Linux overlays separately and rerun current ISA/permission/cache/DMA tests. On FPGA record actual BRAM/FF/LUT/DSP and routed clock, not an ASIC energy estimate. On ASIC bind node/library/SRAM/PVT/package and instrumentation before publishing mm²/MHz/mW.

Admission gates: current scalar width/retirement and configuration consumption; memory single-service/routing and original V-063; actual Zve/lane and independent reference V-060; memory freshness/coalescing and PMA/DMA semantics. TCM interrupt determinism and root-of-trust/secure boot are platform responsibilities, not effects of reducing ROB size.

## 5. MR-B4: balanced area/Fmax target for the unconventional architecture

### 5.1 Recommended base configuration

**Choose four-wide control, 128 ROB and four physical throughput lanes rather than six-wide/160-ROB/eight-lane MosaicRV-K as the first balanced target.** The design still exposes every major performance thesis: local scalar latency, distributed independent execution, tile-local fusion, preview/token/locality, speculative address lookahead and exact vector representations. It does not require early predicted-value consumption to make the architecture interesting.

Base ISA target: RV64GC + complete V with M/S/U/PMP/Sv39 and a properly defined bare-metal/Linux platform as selected. This is an ISA/subsystem target, not a current acceptance claim. Full **RVA23S64** additionally requires all mandatory B/FP/vector/CMO/translation/virtualization/DIEL/etc. obligations from the existing matrix; add them as a separately costed/validated MR-B4-RVA overlay. Do not label base RV64GCV as already RVA23 or treat mandatory Sha/H as optional within a full RVA23 claim.

Compute organization:

- Two L islands, one resident integer ALU each; two two-lane T tiles = four INT/FP/vector-capable 64-bit slices. The scalar-on-lane path is real hardware, not a claim that any packet runs without new collector/port cost. Six total INT-capable slices exist when all T lanes support that class, but only four instructions/cycle enter the architectural window.
- VLEN=256/ELEN=64 fixed per build; 96×256-bit physical vector backing = 3 KiB raw data, with 32 architectural mappings plus free/restart/old-value lifetimes. Four descriptors in flight are candidate capacity, not guaranteed simultaneously allocatable LMUL groups.
- Scalar FP arithmetic shares the same T-lane FMA/conversion resources. An FP/vector issue arbiter reserves lane slots and bank/rounding/flags state; scalar and vector arithmetic cannot both claim the same FMA slot. One shared FP divide/sqrt engine is additional. No separate five-pipe scalar FPU is silently counted on top of four full FP lanes.
- One shared pipelined integer multiplier and one divider; per-lane vector multiply capability is a separately counted datapath. Widen/narrow, conversion, divide, permutation/reduction and crypto cases need a capability table, not an assumption all execute in one cycle.
- 192-entry integer PRF/64-entry FP PRF; initial INT bank target 4×(2R1W) = eight scalar-fragment reads/four writes before conflicts. Collectors and RC reduce demand; conflicts stall fairly. ASIC multiport RAM/flops or FPGA duplicated RAM for two reads must be counted, including duplicated write updates/ECC. A 2R1W label is not a free vendor memory primitive.
- Integer scheduling capacity `2*16 + 2*12 = 56` entries, plus four vector descriptors and bounded element/control queues. Keep local ready selection small; there is no 56-entry global age×capability×bank×route CAM.

Memory organization:

- 32 KiB 4-way L1I, 64 KiB 4-way/four-bank L1D, 512 KiB 8-way L2; no mandatory LLC. All use 64-byte lines; local sectors are 16 bytes. Bank ports/return width are measured rather than inferred from capacity.
- Two scalar load paths plus one store-address and one store-data path; one demand walker initially. Vector and helpers share real translation/cache/return bandwidth; bulk traffic has bounded service.
- 32/24 LQ/SQ; 16 D MSHRs, 12 demand/PTW-reserved, max 2 MPP + 2 helper. Correct response ownership and return credits are prerequisites for real MLP.
- 1 KiB clean L0 at four sites = 4 KiB, 16×64-bit RC entries at each = 512 B raw RC data; initially all architectural values have durable PRF backing. 16 preview-queue/32 token entries; 128-operation shadow window, with separate bounded scratch and no speculative architectural writes.
- Start with last/stride plus validated dependence/placement hints; small 128-entry intent/predictor candidate. Predictor alias/context/code validation and validated training matter more than simply adding entries. No region/pointer giant predictor or speculative PTW in the default point.

### 5.2 Physically boring implementation of unconventional behavior

```mermaid
flowchart TB
    FRONT["4-wide frontend / rename<br/>128 ROB / precise architectural identities"]
    ROUTE["Registered legal placement<br/>Bounded locality / age / credit decision"]
    L["2 local latency islands<br/>One resident ALU each / short bypass"]
    T["2 throughput tiles x 2 lanes<br/>Shared scalar-FP / RVV / helper slots"]
    LOCAL["Local RC / bounded packet fusion<br/>Registered internal edges / durable backing"]
    MEM["Real AGU / MMU / LSQ<br/>2 demand loads / 1 store pair"]
    PREV["MPP + 128-op isolated shadow<br/>Preview-only / demand-reserved budget"]
    CACHE["4-bank L1D / small clean Tile-L0<br/>512 KiB L2 / one coherent ingress"]
    DONE["Small result FIFOs / staged completion<br/>Durable values / independent member commit"]
    FRONT --> ROUTE
    ROUTE --> L
    ROUTE --> T
    L --> LOCAL
    T --> LOCAL
    LOCAL --> DONE
    LOCAL --> MEM
    FRONT -. optional memory intent .-> PREV
    PREV -. permitted candidates .-> CACHE
    MEM --> CACHE
    CACHE --> MEM
    MEM --> DONE
```

Choose a small fixed pod, staged operand/result links and **local** fast paths. Route scoring and predictor lookup do not sit combinationally on a dependent-ALU bypass. Use pipelined bounded candidate selection: legal credits/capability first, age/progress next, locality tie-break last. A wrong hint costs a permissible route/fallback, not correctness.

Keep fusion scan window at eight architectural members with maximum three per candidate packet. Accept adjacent/simple physical-tag forms first. Do not search the whole 128-entry ROB, perform arbitrary graph optimization or demand one-cycle execution of serial ALUs. Fuse execution/forwarding, not architectural retirement; pipeline cuts and ordinary unfused fallback are allowed.

Use banked rather than globally multiported data structures. A T tile has two 64-bit lane slices and local collection; cross-tile transfer is explicit. Permutation/reduction passes may take several cycles. One local RC cannot eliminate backing or external consumers. Metadata RAM reset uses valid/generation protocols compatible with the actual macro; do not force giant arrays into resettable FFs to clear every byte.

Implement the controller after manual budgets and fixed modes are proven. Sampling/dwell example candidates are 256/1024 cycles with hysteresis, but final thresholds depend on real PMU and switching costs. Ownership changes occur only after drain; clock gating uses proper platform cells/wrappers and never changes ISA state. Dynamic topology means resource purpose/allocation, not synthesized pipeline shape.

### 5.3 Default enabled mechanisms versus later options

| Mechanism | MR-B4 intended destination | First enablement gate |
|---|---|---|
| L/T and generation-aware locality | Core differentiator | EF-02/EF-03 path correctness, local timing and age fairness |
| RC | Small write-through performance cache | EF-04 eviction/reuse/late-result and durable-value proof |
| Fusion | Bounded local compounds with all member identities | EF-05/EF-06 and MP-05/MP-06 intermediate-state/recovery |
| MPP/token/L0 | Preview-only, optional hint drop and actual validation | MP-01–MP-04, unique ingress/response model and freshness |
| Shadow/DVR | Spare capacity only, isolated scratch | VX-01/VX-02 and true V-060/V-063 prerequisites |
| Uniform/affine | Exact integer closed forms first | VX-03; full RVV masks/tail/restart and FP numerical constraints |
| Adaptive broker | Bounded phase allocation after fixed-mode evidence | VX-04 actual PMU, stable dwell and complete drain |
| Store ownership preview | Off by default | MP-07 coherence interference/security evidence |
| Early consume / arbitrary values / dual-path | Off by default | MP-08/VX-04 complete transitive recovery and side-effect isolation |
| Distributed ROB/core fusion | Not needed for this point | Separate existing advanced gates; home precise control remains reference |

These are intended mechanisms, not claims that the current MR-B4 configuration runs. Until each gate passes, compile off or retain verified fixed paths. Full V is a target with every claimed family accepted; a subset cannot be marketed as V merely because the lanes exist.

### 5.4 Area and clock evaluation: targets, not invented physical numbers

No node, SRAM library, exact FPGA, PVT or floorplan is frozen for these new points. Therefore there is no defensible absolute mm²/MHz/mW budget. Use paired experiments under the **same actual flow**:

- `B0`: same ISA and main compute/cache resources, fixed routing; performance helper/RC/L0/fusion disabled. Report both reserved-hardware disabled and a compiled-out physical baseline; they answer different questions.
- `B1`: add/register locality and bounded fusion.
- `B2`: add preview-only MPP/token/L0.
- `B3`: add isolated address shadow/DVR.
- `B4`: add exact representations and bounded adaptation.

Provisional research stop/review thresholds, frozen before results: attainable routed `F_new/F_B0 >= 0.90`; total placed core+cache+metadata area `A_new/A_B0 <= 1.25`; no new ISA mismatch, unbounded demand starvation or unsafe effect at any point. These thresholds are design-management choices, not empirical predictions. A point outside them is reported with its real result and retuned, not falsely marked accepted. An inside-threshold point still needs a workload-level benefit to justify enabling it.

For equal application work, speedup is `(C_B0/C_new)*(F_new/F_B0)`, not just IPC gain. At a 0.90 frequency ratio, cycle reduction must exceed 10% for positive runtime speedup; to improve work/s/area at a 1.25 area ratio, the required cycle ratio is `C_new/C_B0 < 0.90/1.25 = 0.72`. Report throughput/area and energy/useful-work separately; clock alone is not power.

Critical paths to measure: local ALU/bypass, rename same-cycle map/allocator, IQ wakeup/select, RC full-tag comparison, packet matcher, staged route select, coalescer/MSHR lookup, L0 invalidation/validation, ECC timing, vector permutation/reduction and completion acknowledgement fanout. No blanket false/multicycle exceptions may hide a path whose functionality requires the ordinary cycle. On FPGA, port replication/FF/CAM cost and BRAM packing can reverse an ASIC-favorable choice.

Memory-bound, irregular and mixed scalar/vector workloads are the best opportunity to expose the architecture; scalar dependent chains and branch-heavy code are necessary adverse controls. Also include tiny working sets where MPP/helper discovery is overhead, nonuniform/short vectors, bandwidth-saturated streams, queue pressure and interrupt/debug boundaries. Do not cherry-pick only workloads supporting the thesis.

### 5.5 Comparison to MosaicRV-K and Kunminghu V2

MR-B4 reduces architectural control width from 6 to 4, ROB from 160 to 128, INT PRF from 224 to 192, T lanes from 8 to 4, VLEN candidate from 512 to 256, L2 from 1 MiB to 512 KiB, and speculation misses from 8 to 4. These are footprint/control-fanout reductions, not area/Fmax measurements. Smaller caches/window or fewer lanes can hurt, and scalar/FP capability differences must be reconciled.

Compared with [Kunminghu V2 typical configuration](https://docs.xiangshan.cc/projects/user-guide/en/kunminghu-v2/typical-configuration/), this four-wide point is **not a matched configuration**. Follow the repository's normalized-metric restrictions, and use matched generator settings/ISA/vector/cache/FU/bandwidth or an independently established iso-area comparison before claiming absolute IPC superiority. For now the proposition is better useful work per physical budget on designated mixed/irregular workloads, not a universal scalar win.

## 6. Raw storage and physical resource accounting

| Payload subtotal | MR-S (per replica unless shared) | MR-MCU | MR-EDGE E0 | MR-B4 |
|---|---:|---:|---:|---:|
| INT PRF | 512 B | 512 B | 768 B | 1536 B |
| FP PRF | 0 | 0 | 0 | 512 B |
| Vector backing | 0 | 0 | 512 B | 3072 B |
| RC | 0 | 0 | 192 B | 512 B |
| Tile-L0 | 0 | 0 | 1536 B | 4096 B |
| L1I+L1D | 0 | 0 | 32 KiB | 96 KiB |
| TCM | Shared 128 KiB/group | 64 KiB | 64 KiB | 0 base |
| L2 | 0 | 0 | 0 | 512 KiB |

These are **raw data payload**, not synthesized area or total storage. Add ROB/IQ/LQ/SQ/descriptors/old-state, tags/generations, mask/permission/version/representations, predictor/token/waiter tables, helper scratch, completion/delay/vote queues, ECC/parity, SRAM peripheral area, duplicated read-port banks and clock/reset/routing logic. Structured payload arithmetic is useful for detecting hidden duplication, not for comparing FPGA LUTs to ASIC mm². DCLS/TMR multiply the independently replicated storage and logic but not shared memory by default.

No candidate promises complete SRAM coverage from these numbers. Helper scratch must be physically allocated and capped before enablement; it is not the DVR paper's incremental metadata footprint. A fixed shadow-operation cap cannot itself bound every live data value without a source/temporary-lifetime and transport-credit ledger.

## 7. Machine-readable plan points (not manifest input)

The following JSON is a compact checking model of the plan. It is **not** valid current profile-schema input, not a generated hardware artifact and not permission to advertise these configurations. The common modeled maximum logical uOPs per architectural macro is eight; fusion groups retain separate macro IDs. Some capacities are reserved candidates even while features are initially disabled.

```json
{
  "schema": "documentation-candidate-sizing-v1",
  "profiles": [
    {"name":"MR-S-DCLS","logical_harts":1,"replicas":2,"mode":"dcls","decode":1,"rename":1,"dispatch":1,"retire":1,"rob":32,"max_uops_per_macro":8,"int_prf":64,"int_banks":2,"l_clusters":1,"l_alu_per_cluster":1,"l_iq":8,"t_tiles":0,"lanes_per_tile":0,"lane_bits":64,"t_queue":0,"vlen":0,"vector_entries":0,"fp_entries":0,"lq":8,"sq":8,"load_paths":1,"store_address_paths":1,"store_data_paths":1,"line":64,"sector":16,"l1i":0,"l1d":0,"l1_ways":0,"d_banks":0,"l2":0,"l2_ways":0,"itcm":65536,"dtcm":65536,"tcm_scope":"shared_protected","l0_per_site":0,"rc_entries_per_site":0,"mshrs":0,"demand_reserve":0,"spec_cap":0,"mpp_cap":0,"helper_cap":0,"preview_queue":0,"tokens":0,"shadow_ops":0,"fusion_members":1,"fusion_scan":0,"ordered_issue":true,"preview_enabled":false,"helper_enabled":false,"early_consume":false,"ownership_preview":false},
    {"name":"MR-S-TMR","logical_harts":1,"replicas":3,"mode":"tmr","decode":1,"rename":1,"dispatch":1,"retire":1,"rob":32,"max_uops_per_macro":8,"int_prf":64,"int_banks":2,"l_clusters":1,"l_alu_per_cluster":1,"l_iq":8,"t_tiles":0,"lanes_per_tile":0,"lane_bits":64,"t_queue":0,"vlen":0,"vector_entries":0,"fp_entries":0,"lq":8,"sq":8,"load_paths":1,"store_address_paths":1,"store_data_paths":1,"line":64,"sector":16,"l1i":0,"l1d":0,"l1_ways":0,"d_banks":0,"l2":0,"l2_ways":0,"itcm":65536,"dtcm":65536,"tcm_scope":"shared_protected","l0_per_site":0,"rc_entries_per_site":0,"mshrs":0,"demand_reserve":0,"spec_cap":0,"mpp_cap":0,"helper_cap":0,"preview_queue":0,"tokens":0,"shadow_ops":0,"fusion_members":1,"fusion_scan":0,"ordered_issue":true,"preview_enabled":false,"helper_enabled":false,"early_consume":false,"ownership_preview":false},
    {"name":"MR-MCU","logical_harts":1,"replicas":1,"mode":"none","decode":1,"rename":1,"dispatch":1,"retire":1,"rob":16,"max_uops_per_macro":8,"int_prf":64,"int_banks":2,"l_clusters":1,"l_alu_per_cluster":1,"l_iq":8,"t_tiles":0,"lanes_per_tile":0,"lane_bits":64,"t_queue":0,"vlen":0,"vector_entries":0,"fp_entries":0,"lq":4,"sq":4,"load_paths":1,"store_address_paths":1,"store_data_paths":1,"line":64,"sector":16,"l1i":0,"l1d":0,"l1_ways":0,"d_banks":0,"l2":0,"l2_ways":0,"itcm":32768,"dtcm":32768,"tcm_scope":"single","l0_per_site":0,"rc_entries_per_site":0,"mshrs":0,"demand_reserve":0,"spec_cap":0,"mpp_cap":0,"helper_cap":0,"preview_queue":0,"tokens":0,"shadow_ops":0,"fusion_members":1,"fusion_scan":0,"ordered_issue":true,"preview_enabled":false,"helper_enabled":false,"early_consume":false,"ownership_preview":false},
    {"name":"MR-EDGE","logical_harts":1,"replicas":1,"mode":"none","decode":2,"rename":2,"dispatch":2,"retire":2,"rob":64,"max_uops_per_macro":8,"int_prf":96,"int_banks":4,"l_clusters":2,"l_alu_per_cluster":1,"l_iq":12,"t_tiles":1,"lanes_per_tile":2,"lane_bits":64,"t_queue":8,"vlen":128,"vector_entries":32,"fp_entries":0,"lq":16,"sq":16,"load_paths":1,"store_address_paths":1,"store_data_paths":1,"line":64,"sector":16,"l1i":16384,"l1d":16384,"l1_ways":2,"d_banks":4,"l2":0,"l2_ways":0,"itcm":32768,"dtcm":32768,"tcm_scope":"single","l0_per_site":512,"rc_entries_per_site":8,"mshrs":8,"demand_reserve":6,"spec_cap":2,"mpp_cap":1,"helper_cap":1,"preview_queue":8,"tokens":16,"shadow_ops":64,"fusion_members":2,"fusion_scan":4,"ordered_issue":false,"preview_enabled":true,"helper_enabled":false,"early_consume":false,"ownership_preview":false},
    {"name":"MR-B4","logical_harts":1,"replicas":1,"mode":"none","decode":4,"rename":4,"dispatch":4,"retire":4,"rob":128,"max_uops_per_macro":8,"int_prf":192,"int_banks":4,"l_clusters":2,"l_alu_per_cluster":1,"l_iq":16,"t_tiles":2,"lanes_per_tile":2,"lane_bits":64,"t_queue":12,"vlen":256,"vector_entries":96,"fp_entries":64,"lq":32,"sq":24,"load_paths":2,"store_address_paths":1,"store_data_paths":1,"line":64,"sector":16,"l1i":32768,"l1d":65536,"l1_ways":4,"d_banks":4,"l2":524288,"l2_ways":8,"itcm":0,"dtcm":0,"tcm_scope":"none","l0_per_site":1024,"rc_entries_per_site":16,"mshrs":16,"demand_reserve":12,"spec_cap":4,"mpp_cap":2,"helper_cap":2,"preview_queue":16,"tokens":32,"shadow_ops":128,"fusion_members":3,"fusion_scan":8,"ordered_issue":false,"preview_enabled":true,"helper_enabled":true,"early_consume":false,"ownership_preview":false}
  ]
}
```

Enabled fields describe the **intended accepted destination mode**, not power-on enablement in an unaccepted build. Runtime/boot defaults remain off for unverified mechanisms. MR-EDGE reserves optional helper capacity but `helper_enabled=false`; unused reservations may be borrowed by demand under the fixed resource contract. `sector`/`line` when caches are absent are comparison-model constants, not an allocation of invisible L0/cache hardware.

## 8. Generator integration, rejection rules and handoff

Do not add these names to the current capability ladder or publish `-march` strings from this document. First bind each axis to a real schema/generator/RTL consumer and deliver constraints under existing I-001/I-002/I-003, EF-01/S-1–S-4 and subsystem owners. The shipping `p0`–`p3` must not be silently renamed or have their original ISA/fabric requirements reduced to accommodate one-cluster control candidates.

Minimum proposed rejection matrix:

| Boundary | Required rejection/negative case |
|---|---|
| Width/window/PRF | Decode<rename, dispatch>approved atomic admission, ROB smaller than macro/window allocation group, PRF<32+ROB, incompatible bank divisibility |
| Optional hardware | V advertised with zero lanes/backing; feature enabled with omitted queues/terminal scratch; nonexistent FP units or VM mapped as accepted software capability |
| Ports and lifetimes | FU launches without terminal capacity; bank conflicts falsely treated as additional ports; RC/packet retains a freed allocation generation |
| Memory budgets | demand reserve+spec cap>MSHR pool, MPP+helper active use>spec cap, preview tokens unavailable, speculative admission stealing reserved demand/PTW |
| Cache geometry/attributes | Non-power-of-two or nonintegral sets/banks/sectors; clean L0 enabled without authority/invalidation; TCM/cache/MMIO/DMA ambiguities |
| Safety | DCLS replicas!=2 or TMR!=3; logical harts multiplied by replicas; missing protected gate/input/voter/shared-domain ledger; prohibited speculation enabled |
| Replication/physical proof | Synthesis merges replicas/voters; missing CDC/RDC/clock/IO coverage; debug/DFT gate bypass; correlated fault omitted from residual-risk model |
| Fusion/vector | Scan/member width pretends independent architectural instructions become one ROB identity; missing recoverable intermediate; VLEN changes with leases |

Current schema minima may not express zero-cache/zero-T/one-cluster/one-wide/ordered/replicated configurations, and retire/vector paths still have known consumer gaps. That is implementation work, not a reason to hand-edit generated constants or claim these profiles already build. Zero-valued optional structures must be cleanly omitted with honest software discovery, while accepting enabled empty-capacity modes remains illegal.

### 8.1 Fine-grained progress plan (within existing owners/packages)

| Family slice | Owner and parent work | Finite deliverable | Current status |
|---|---|---|---|
| Common schema/consumer ledger | Configuration/protocol I-001–I-003, EF-01/S-1–S-4 | Each proposed axis → schema path → generated constant → instance → rejection controls | PROPOSED; not generated |
| Safety ordered replica | Scalar/memory + I-087/I-088 | One-wide precise/ordered mode, protected TCM, bounded input/effect records and independent reference | BLOCKED on consumer/mode implementation |
| DCLS alignment/effect gate | I-088/I-089, V-081–V-083 | Same-input positive cases and active state/request/gate/timeout mutants before harmful effects | BLOCKED; no new fault evidence |
| TMR quorum/degradation | Safety owner I-087/I-089/I-091; separate scope within existing cards | Protected matching-record vote, one-fault masking, no-quorum safe action, reintegration side-effect ledger | LATE RESEARCH / BLOCKED; no new accepted TMR ID |
| Shared/physical safety | I-090, V-084, H-048/H-049 | Actual replicas, voter/gate/TCM/ECC/DMA/clock/reset/DFT coverage and residual risk | BLOCKED on actual platform/candidate |
| MCU control deployment | Scalar/SoC/platform owners | Exact ISA/PMP/TCM/interrupt/DMA/error/WFI corpus and real response bounds | PROPOSED; different named contract, not reduced p0 |
| E0 small vector/fabric | EF-02–EF-06, MP-01–MP-06, VX-03; V-060/V-063 | True two-lane axis, Zve64x reference, locality/fusion/preview feature-off equivalence and pressure controls | BLOCKED on current prerequisite gates |
| Edge helper option | VX-01/VX-02 plus memory service | Isolated 64-op shadow, one spare lane/capped miss, return/preemption/drain proof | OFF / BLOCKED |
| B4 compute and backing | Frontend/PRF/vector EF owners, VX-03 | Four-wide real supply/retire; measured 2R1W costs; shared FP/vector arbitration and exact restart | PROPOSED / BLOCKED |
| B4 MPP/shadow | MP-01–MP-06, VX-01/VX-02, original V-060/V-063 | Real concurrent return/service, 12+4 budget, freshness/ABA/permission/member recovery | BLOCKED |
| B4 physical ablations | I-076–I-079/I-084, V-076, applicable H measurement owners | B0…B4 at same exact flow/workload, useful-work/time/area/energy and no-go rows | BLOCKED on RTL/physical flow |
| Software/ISA overlays | Existing extension/profile/platform owners | Exact F/D/Linux/RVA23/Safety statements, references, discoverability and per-claim acceptance | NOT CLAIMED until accepted |
| MR-X explicit-SIMT domain | Existing explicit-SIMT branch, I-064–I-071/I-084 and compiler/runtime/system owners | Versioned kernel ABI/launch, warp registers/masks/scoreboards, divergence, barriers, memory/fault/preemption contracts and real kernel corpus/reference | PROPOSED / BLOCKED; not an accepted cohort or RVV variant |
| MR-X occupancy and physical fabric | Fabric/VRF/coalescer/physical owners; EF/MP/VX applicable gates | Whole-block register/shared admission, CPU/RVV/SIMT quotas, 16+32+16 misses, actual RF ports/warp select/return timing and measured roofline | BLOCKED on new domain/software and real lane/service/physical prerequisites |

For each slice record owner, input/source/config/interface versions, passed predecessors, enabled/omitted blocks, positive/negative case IDs, first divergence and replay, artifact identity, reviewer and next gate. Do not mark a whole family accepted because one toy program or one fault site worked. Do not add mandatory board/TMR/RVA23 dependencies to unrelated non-safety bring-up gates.

## 9. Verification scope for this planning delivery

The document is subject to local-link/source/task/inventory checks. The JSON provides direct sizing checks for all five candidates: architectural widths, ROB/max-uOP/PRF lower bounds, bank divisibility, cache sets/sectors, fixed lane width/VLEN, backing payload, memory-reserve partition, optional-capacity gates and 2/3 replica accounting. Safety feature-off fields must remain off, even when performance builds allow the same mechanisms.

All four Mermaid diagrams must render. The five compact JSON points and the additional MR-X sizing model must pass their stated arithmetic/occupancy checks. Those checks are document/sizing smoke, not RTL elaboration, timing, WCET, fault coverage, certification, kernel-runtime execution or performance results. No current profile, capability advertisement, delivered work-package record or user PDF is changed by the plan.

**Recommended implementation sequence:** deliver a correct configurable scalar/memory base; build DCLS before TMR for the safety branch; build MR-MCU before E0 vector/preview for the deployment branch; use MR-B4 fixed modes as the main unconventional-performance vehicle before adaptive/late speculation. Keep the larger MosaicRV-K point as a comparative ceiling and expand only where measured bottlenecks justify the extra hardware.

## 10. MR-X: explicit-SIMT performance beast

### 10.1 Not a vector CPU: two execution domains on one shared fabric

MR-X adds **a software-visible explicit SIMT kernel domain** beside the precise RV64 CPU domain. It is not merely VLEN=2048, a transparent cohort renamed as a GPU, or a claim that a scalar program becomes parallel automatically. Kernel programs have thread IDs, resident warp registers/PCs/masks, divergence/reconvergence, workgroup-local memory, barriers and independently scheduled memory-stalled warps. CPU/RVV and kernels use the same T tiles, operand/register transport and coherent ingress under separate identities and ownership.

The CPU still owns one standard RISC-V architectural hart. A kernel thread is **not a complete RISC-V hart**: it has no independent machine/supervisor privilege, CSR/trap/interrupt controller or OS state. Kernel arithmetic can reuse RISC-V decoder/lowering operations where specified, but kernel executable operations are a **versioned explicit-SIMT ABI**, not a promise that arbitrary RV64/Linux binaries execute as warps. The kernel-format specification, compiler/runtime and authorized launch path are required deliverables, not already existing components.

The CPU ISA destination is RV64GC + complete V with M/S/U/PMP/Sv39 as in MR-B4, with any complete RVA23S64/virtualization/security overlay accepted and costed through the original mandatory matrix. Kernel operations neither supply missing CPU ISA extensions nor upgrade the CPU capability manifest. The kernel ABI is an additional execution-environment contract.

Use typed kernel operations with compiler-allocated virtual registers: integer32, paired-word integer64, FP32/selected FP64, predicates/branches, global/shared loads/stores, acquire/release/fence, barriers and selected atomics. Integer64 and FP64 consume two 32-bit virtual words; execution may need multiple physical lane beats. Freeze encodings/legality/reference behavior before executable kernel claims. ExecutionPacket is the physical transaction representation; it cannot serve as an undocumented external opcode stream.

This is **ASIC-class/high-budget research**, not a promise to fit the whole machine in a small FPGA. Resident state, multiport RF, shared SRAM, warp scheduling, compiler/runtime and coherent bandwidth are real costs. The unusual opportunity is fine-grained shared execution and memory preparation under distinct precise domains, not attaching an unrelated GPU and assuming its software semantics.

```mermaid
flowchart TB
    CPU["8-wide RV64 CPU control<br/>256 ROB / precise maps / exceptions / commit"]
    LAUNCH["Authorized asynchronous kernel launch<br/>Validated descriptor / context / generation"]
    KCTRL["SIMT grid and workgroup controller<br/>32-thread warps / resident PCs and registers"]
    WARP["Per-tile ready-warp scheduler<br/>Active mask / divergence / barriers / scoreboard"]
    ROUTE["Shared capability and ownership broker<br/>CPU / RVV / SIMT / helper quotas and credits"]
    L["2 CPU latency islands x 2 ALUs<br/>Local critical scalar bypass"]
    T["8 T tiles x 8 physical 32-bit lanes<br/>FP32 / multi-beat INT64 / selected FP64<br/>Warp packet beats / local fusion"]
    RF["Distributed register pool and collectors<br/>SIMT vregs / reserved RVV backing / generations"]
    SMEM["Per-tile 64 KiB workgroup-local SRAM<br/>32 banks / barrier epoch / ownership"]
    MEM["CPU LSQ + per-warp memory order/scoreboards<br/>Permissions / coalescing / atomics / return waiters"]
    CACHE["Shared coherent L1D / private L2<br/>CPU and SIMT demand reserves / bounded previews"]
    HELPER["MPP + isolated 512-op address shadow<br/>Prefetch only / no CPU or kernel commit"]
    RET["CPU per-instruction retirement<br/>Separate kernel progress / fault / completion"]
    CPU --> ROUTE
    CPU --> LAUNCH --> KCTRL --> WARP --> ROUTE
    ROUTE --> L
    ROUTE --> T
    T <--> RF
    T <--> SMEM
    T --> MEM
    L --> MEM
    MEM --> CACHE
    CACHE --> MEM
    MEM --> RET
    L --> RET
    T --> RET
    HELPER -. permitted candidates .-> CACHE
    CPU -. validated address slice .-> HELPER
```

### 10.2 Concrete high-budget sizing

| Structure | MR-X candidate | Interpretation / paid-for resource |
|---|---:|---|
| Architectural CPU | 1 hart; 8-wide decode/rename/dispatch/retire; 256 ROB | Precise CPU, not thousands of independently renamed harts |
| CPU INT / FP PRF | 384 / 128 × 64-bit | 8 INT banks, candidate 2R1W; actual read-port implementation and conflicts counted |
| L-path islands | 2 × 2 resident 64-bit ALUs | Four CPU short-dependence ALUs separate from T lanes |
| L IQ / T packet queues | 2 × 24 / 8 × 24 | 240 aggregate scalar/packet slots before per-warp scoreboard/descriptor state |
| T tiles / physical lanes | 8 × 8 × 32-bit | 64 FP32/INT32 slices, not 64 complete OoO cores |
| Warp size | 32 logical threads | Full warp arithmetic takes at least four 8-lane beats on one tile |
| Warp slots | 8/tile, 64 machine-wide ceiling | Up to 2048 resident threads only when register/shared/block admission fits |
| Warp scheduling | One selected eligible 8-lane arithmetic beat/tile/cycle target | Independent ready warps hide latency; not two full warp issues into eight lanes each cycle |
| SIMT/RVV register pool | 32 KiB raw/tile, 256 KiB total | 16 banks/tile, candidate 2R1W; physical duplication, tags/ECC/metadata extra |
| Reserved RVV backing | 128 × 512-bit = 8 KiB **inside** that pool | 1 KiB/tile reserved; 31 KiB/tile remains for SIMT registers; no double counting |
| CPU RVV | Fixed VLEN512/ELEN64, 8 descriptors candidate | Compatible grouped tile/beat execution, not a SIMT warp or changing VLEN |
| Workgroup-local SRAM | 64 KiB/tile = 512 KiB total; 32 banks × 32-bit words | Separate from clean L0; bank conflicts/ownership/barrier epochs explicit |
| Block admission ceiling | 4 blocks/tile, 32–256 threads/block | Whole-block registers/shared/warp/barrier resources must all fit |
| FP32 arithmetic | 1 FMA/lane/cycle target = 64 FMAs/cycle | 128 FP operations/cycle mathematical datapath ceiling, not sustained measurement |
| FP64 arithmetic | Quarter-rate candidate, at most 16 FMAs/cycle aggregate | Explicitly costed shared/wider hardware, exact numerical behavior |
| CPU scalar FP | Shares reserved T-lane slots, plus shared divide/sqrt | Cannot simultaneously count the same T lanes as full SIMT peak |
| RC / Tile-L0 | 64×64-bit RC and 4 KiB L0/site, 10 sites | 5 KiB raw RC + 40 KiB raw L0; fragment caches, not resident warp backing |
| L1I / L1D | 128 KiB 4-way / 256 KiB 8-way; 8 D banks | Capacity does not imply eight conflict-free full-line data returns/cycle |
| L2 | 2 MiB 16-way | Optional system LLC e.g.16 MiB separately budgeted/topology-matched |
| CPU memory | 4 load / 2 store-address / 2 store-data; LQ96/SQ64 | Real CPU LSQ; warp/vector traffic shares actual service |
| SIMT memory instruction issue | At most 2 warp memory operations/cycle globally target | Expand active-thread waiters into multiple coalesced transactions, not unlimited ports |
| Aggregate line/sector admission | At most 8 compatible requests/cycle target | CPU/SIMT/preview arbitration, bank conflicts and data/return bandwidth still limit it |
| Data-return/link target | L1D 8 banks × 16 B/cycle = 128 B/cycle aggregate; L2-to-L1 64 B/cycle candidate | Shared read/write arbitration and CPU/SIMT competition reduce delivery; neither width is promised sustained DRAM bandwidth |
| D MSHRs | 64: CPU/PTW16 + SIMT-demand32 reserved + speculation16 maximum | Kernel loads are demand, not helpers; demand may borrow unused speculative slots |
| MPP/helper cap | 4 + 12 ≤ 16 speculative misses | Prefetch cannot consume either architectural-demand reserve |
| Preview queue / tokens / shadow | 64 / 128 / 512 operations | Separate helper scratch/terminal storage, identity and lease accounting |
| Fusion | Max4 members, scan16; bounded local templates | Independent CPU identities and kernel mask/order/fault boundaries |

Aggregate provisioned lane width is 2048 bits, **not architectural VLEN=2048**. CPU RVV512 groups span compatible tiles; kernel warp32 is a separate logical scheduling width. RV64 element operations can take multiple 32-bit beats with carry/dependency tracking; a 32-bit physical slice is not a one-cycle RV64 ALU.

The arbitrary FP32-FMA datapath ceiling needs 24 lane-source words/tile/cycle unless local reuse/bypass reduces reads. Candidate 16×2R banks provide at most 32 reads/tile/cycle before conflicts, CPU/RVV competition and metadata access. A one-read-port RF would not sustain the arbitrary-FMA ceiling. Multiport SRAM/flops or read-copy duplication and coherent writes are a substantial area/clock budget, not an incidental implementation detail.

### 10.3 Register occupancy and block admission

Let `R` be compiler-allocated **32-bit virtual words per kernel thread**, including integer64/FP64 pairs. A warp uses `32*R*4` raw bytes. SIMT RF budget per tile is `32768-1024 = 31744` bytes:

| R words/thread | Bytes/warp | Register-only warp ceiling/tile | Actual occupancy limitation |
|---:|---:|---:|---|
| 16 | 2048 | min(8, floor(31744/2048)) = 8 | Shared memory, whole-block admission and metadata may reduce it |
| 32 | 4096 | 7 | A four-warp 128-thread block admits only one block: 4 warps, not 7 |
| 64 | 8192 | 3 | A 128-thread/four-warp block does not fit; reject, change block size or explicitly cost spills |
| 128 | 16384 | 1 | Only a one-warp block fits raw register capacity; weak latency hiding |

For block threads B and shared bytes S, `Wb=ceil(B/32)`. Resident blocks are bounded by `min(4, floor(8/Wb), floor(31744/(B*R*4)), floor(65536/S))`, omitting the final bound when S=0. Round allocation granularity and include barriers/control/live-state overhead before final admission.

Examples: B64/R32/S16KiB permits at most 3 blocks = 6 warps/tile; B128/R16/S16KiB permits 2 = 8 warps. B128/R64 requires 32768 RF bytes and must be rejected against 31744 available. Sixty-four warp slots do not prove 2048-thread actual occupancy. Spill traffic consumes real global bandwidth and memory/fault semantics; no free spill fallback. Exact uniform/affine/predicate compression may save verified storage, with materialization and source lifetime, not sampled guesses.

### 10.4 Explicit SIMT software, memory, synchronization and fault contract

1. **Authorized launch:** versioned descriptor identifies executable/entry, grid/workgroup dimensions, R/shared allocations, argument/address ranges, context/root/security generation, submission sequence and completion record. An authorized CPU doorbell publishes it after validation. An accepted launch is an asynchronous external obligation, not CPU speculation to erase on a later branch flush; half-admitted descriptors are forbidden.
2. **CPU/kernel ordering:** release submission after code/argument/input writes and acquire completion before reading outputs. Coherent addresses alone do not establish these ordering edges. Completion requires all required blocks/warps and accepted memory obligations, not an empty queue or the first warp finishing.
3. **Operation environment:** typed virtual registers, independent logical thread program order and shared issue for threads at the same kernel operation. Privileged CPU CSR/page-root/device operations are illegal for kernels. Freeze the executable ABI, numerical behavior and lowering/fusion reference; do not claim arbitrary RV64 binaries, CUDA or OpenCL compatibility.
4. **Divergence/reconvergence:** independent active masks/PC continuation generations; candidate 16-entry reconvergence stack/warp with required thread dependency state. Structured compiler reconvergence points/predicates are an ABI contract. Overflow/invalid control yields a named kernel fault or a fully specified conservative fallback, never dropped lanes or lane0-only branch behavior. Every physical beat retains logical thread identity.
5. **Scoreboards and progress:** interleave ready warps subject to real arithmetic/operand/memory credits. Candidate max4 outstanding warp-memory operations per warp is additional scoreboard/waiter capacity, not 4×64 independent miss slots. CPU, SIMT bulk, atomics/PTW and previews get bounded service; terminal/cancel/drain must not depend on new work that cannot be admitted.
6. **Memory:** actual active-thread addresses, masks and permissions are checked independently. Architectural kernel demand may use normal authorized PTW; MPP/helper probes remain read-only/hit-only. Merge only compatible PA/attributes/domain, retaining each thread's permission/fault/result/ordering/waiter identity. Local shared SRAM is bounds-checked per-workgroup storage, not a clean cache renamed scratchpad.
7. **Memory model:** initial explicit-SIMT ABI requires per-thread preserved dependencies and a specified relaxed global model with acquire/release/fences/atomics at the coherent serialization point. Publish the actual kernel memory model/litmus/reference before acceptance; CPU RVWMO results do not automatically prove kernels. Loads/stores/scatters are not implicitly warp-atomic.
8. **Barriers:** all required live workgroup threads and specified preceding memory completion/visibility must arrive; divergent conditional barriers omitting required threads are a named programming error/unsupported construct, not silently completed. Initially a complete workgroup resides on one tile. Cross-tile barriers need a separate protocol; grid-wide spin barriers are not guaranteed unless cooperative whole-grid residency is proven. Kernel boundaries/runtime dependency queues provide the conservative global synchronization.
9. **Fault/preemption:** record kernel/warp/thread mask/operation/address/cause plus accepted-effect state. Stop unauthorized descendants and suspend/abort under the defined runtime protocol; already visible stores/atomics and CPU effects remain. Helper poison/fault is not a kernel trap. Preempt at a safe operation boundary or checkpoint complete live state and drain/quarantine requests; cost includes RF, masks, shared/barrier state and transaction generations.
10. **No transactional abort:** authorized thread stores may become visible independently. A late bus fault/abort retains accepted-effect bitmap/IDs and reports partial progress; never replay already accepted stores/atomics. Register completion/fault masks and any allowed partial-thread state must be frozen in the ABI. Instruction sharing does not make a scatter an atomic update.
11. **Protection and mode isolation:** kernel context/security bounds propagate through RF/shared/L0/coalescer/cache/waiters; stop/drain/clear prevents tenant reuse. CPU/SIMT/helper register/tag namespaces cannot alias. Full SIMT is off in safety builds by default; a shared warp result is not a DCLS replica, and coherence is not side-channel isolation.

Compiler, runtime, executable-format, launch/fault/preemption and kernel-reference work belongs to the existing explicit-SIMT research branch (architecture §9.2 and personality/system/fabric owners), separately tracked from transparent cohort and RVV. These are real missing prerequisites, not a fake launcher or current implementation claim. Internal kernel operation fusion must preserve the specified logical program semantics.

### 10.5 Why it can expose more than CPU/vector parallelism

- **Warp latency hiding:** switch among independent resident warp work when operands/memory block. The CPU ROB need not hold thousands of kernel instructions. Resident state and occupancy have explicitly paid-for budgets.
- **Kernel operation fusion:** mask-compatible address+load, validated load+ALU, ALU+store and bounded arithmetic templates can reduce operand/scoreboard/routing work. Preserve kernel operation order, fault/side-effect identity, barriers, fences and reconvergence masks. Do not silently change intermediate rounding or cross synchronization boundaries.
- **Uniform/control scalarization:** prove a common base/predicate and compute/broadcast once per warp. Divergent/nonuniform state materializes; this is separate from CPU architectural scalar registers.
- **Demand coalescing/shared staging:** kernel accesses generate real grouped transactions with lane outcomes. Software-controlled shared staging/reuse has load/store/barrier semantics, not speculative data made architectural without validation.
- **Memory discovery:** MPP and isolated shadow helpers use spare eligible T slots for future CPU/kernel addresses, with separate source/scratch/traffic budgets. Kernel demand owns its 32-entry reserve; “GPU traffic” is not automatically low-priority prefetch.
- **Phase allocation:** CPU/RVV/SIMT/helper split changes at safe ownership boundaries. A kernel using all eight tiles leaves no simultaneous CPU T-path/RVV/helper peak; reserved tiles lower kernel throughput. Nothing here parallelizes an inherently serial dependent scalar chain.

### 10.6 Throughput, roofline and physical validation

Arithmetic expression: `FP32_FLOPs/s <= 128 * actual_clock_Hz * achieved_active_issue_fraction`, counting FMA as two operations. Per-warp beats, operand-bank conflicts, register/shared occupancy, divergence, launch cost, CPU competition and operation mix reduce the fraction. No measured GHz/TFLOP/s follows from these lane counts.

Use `useful_ops/s <= min(attainable_compute_rate, achieved_memory_bytes/s * arithmetic_intensity)` with actual cache-level traffic and global bytes. Neither nominal DDR bus speed nor 64 MSHRs guarantees delivered bandwidth or latency hiding. Measure active misses and service tails; line-request ceiling and data-return widths are different capacities.

At the candidate L2 link roof of 64 B/cycle, a no-reuse SAXPY-like FP32 stream doing 2 operations per 12 bytes is limited to about 10.67 operations/cycle before misses/competition, far below the 128-operation arithmetic ceiling. Tiled shared/register reuse or a higher-intensity kernel is required to approach that ceiling. Freeze actual external-memory topology/rate/latency and achieved bandwidth before any compute-bound claim; more lanes do not fix a bandwidth-bound workload.

Required kernels: regular FP32/INT32 parallel work, tiled shared reuse, divergence, gathers/graph traversal, atomics/barriers, high register pressure, short launches, and simultaneous CPU-critical latency plus kernel bulk traffic. Verify outputs against an independent kernel reference; include compiler/runtime/discovery/launch/transfer costs. Compare to CPU/RVV implementations of the same work and separately cost the shared physical system. This is not a matched scalar Kunminghu point or “64× IPC.”

Hotspots: multiport warp RF, warp scoreboard/reconvergence select, shared-bank arbitration, coalescer/waiter fanout, multi-class cache service and eight-wide CPU rename/commit. Registered cuts/local tiles are allowed; no false timing exception may hide a functional path. MR-B4 remains the first balanced physical target; MR-X adds a genuine explicit SIMT software/hardware domain and must earn acceptance separately.

### 10.7 Additional machine-readable MR-X sizing model

This is another documentation model, not a runnable manifest or accepted kernel ISA. It supplements the five compact points in §7.

```json
{
  "name": "MR-X",
  "logical_cpu_harts": 1,
  "replicas": 1,
  "decode": 8,
  "rename": 8,
  "dispatch": 8,
  "retire": 8,
  "rob": 256,
  "int_prf": 384,
  "int_banks": 8,
  "fp_prf": 128,
  "latency_clusters": 2,
  "alu_per_latency_cluster": 2,
  "latency_iq_per_cluster": 24,
  "throughput_tiles": 8,
  "lanes_per_tile": 8,
  "lane_bits": 32,
  "packet_queue_per_tile": 24,
  "warp_threads": 32,
  "warp_slots_per_tile": 8,
  "block_slots_per_tile": 4,
  "max_block_threads": 256,
  "reconvergence_entries_per_warp": 16,
  "outstanding_memory_ops_per_warp_cap": 4,
  "register_pool_bytes_per_tile": 32768,
  "rvv_vlen_bits": 512,
  "rvv_physical_entries": 128,
  "rvv_reserved_bytes_per_tile": 1024,
  "workgroup_shared_bytes_per_tile": 65536,
  "shared_banks_per_tile": 32,
  "shared_bank_word_bytes": 4,
  "rc_entries_per_site": 64,
  "rc_value_bits": 64,
  "l0_bytes_per_site": 4096,
  "line_bytes": 64,
  "sector_bytes": 16,
  "l1i_bytes": 131072,
  "l1i_ways": 4,
  "l1d_bytes": 262144,
  "l1d_ways": 8,
  "l1d_banks": 8,
  "l2_bytes": 2097152,
  "l2_ways": 16,
  "l1d_bank_data_bytes_per_cycle": 16,
  "l2_to_l1_bytes_per_cycle": 64,
  "cpu_lq": 96,
  "cpu_sq": 64,
  "cpu_load_paths": 4,
  "cpu_store_address_paths": 2,
  "cpu_store_data_paths": 2,
  "global_warp_memory_issue_cap": 2,
  "aggregate_line_request_cap": 8,
  "mshrs": 64,
  "cpu_ptw_reserve": 16,
  "simt_demand_reserve": 32,
  "speculative_cap": 16,
  "mpp_cap": 4,
  "helper_cap": 12,
  "preview_queue": 64,
  "tokens": 128,
  "shadow_ops": 512,
  "fusion_members": 4,
  "fusion_scan": 16,
  "early_consume": false,
  "ownership_preview": false
}
```

Sizing/occupancy does not prove executable kernels, thread memory semantics, compiler/runtime, RF timing or full SIMT hardware. Explicit-SIMT admission/operations/barriers/fault/preemption and a real independent kernel corpus must pass before MR-X is called implemented. Its software model and physical costs are as essential as its 64 lane slices.

## 11. Observed planning verification

`make check-docs`, `python3 tools/check_coverage.py` and `python3 tools/check_records.py` passed after integration: 25 planning documents, 272 local links, unchanged 239 I/V/H tasks and 642 acyclic dependency edges; records remain 85 delivered packages/102 registered cases. No CPU or kernel cases, fault campaign, synthesis or timing flow was run.

Throwaway checks parsed the five compact candidates and verified widths/window/PRF, banks/cache geometry, lane/backing/RC/L0 payload, reserves/token capacities, safety disabled speculation and 2/3 replicas forming one logical hart. Seven intentionally invalid sizing/feature boundaries were rejected, including incorrect DCLS/TMR replica counts, preview in safety mode, excessive speculation, insufficient PRF and inconsistent edge lane/VLEN sizing. These are document-model controls, not RTL fault injection.

The additional MR-X model passed lane/warp-slot ceiling, RVV-within-register-pool accounting, shared-SRAM/RC/L0/cache geometry, 16+32+16 MSHRs, 4+12 speculation and data-link arithmetic. Register-only warp ceilings at R16/R32/R64/R128 were 8/7/3/1; whole-block examples returned 3/2/0 resident blocks, with the oversized R64/B128 block rejected. All occupancy values are raw-capacity bounds before allocation granularity/control metadata and actual runtime admission.

All four diagrams parsed/rendered in Chromium with Mermaid 11.12.0 and screenshots were inspected: DCLS 9 nodes/10 edges, TMR 10/13, MR-B4 9/12, MR-X 13/18. No generated image or throwaway script was added. The user's existing PDF was not modified; it does not automatically contain this new configuration family.

Sizing and rendering evidence establishes an internally checkable plan, not working hardware, guaranteed availability, safe WCET, executable SIMT kernels or an area/Fmax/performance result.
