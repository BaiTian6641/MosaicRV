# S-3 — real vector engines and physical lanes

## Contract

`fabric.vec_units` selects E=1..4 physical executor groups; `vector.lanes` selects L=1..8 independent sequencers/numeric datapaths per group, subject to E×L≤8. `mosaic_vec_exec_pool` instantiates those resources and connects them to the actual shared banked VRF. Architectural VLEN, registers and element semantics do not change with physical resource count. This acceptance uses fixed VLEN=128 and the otherwise ordinary p2 geometry, not a claim about every combination of all other configuration axes.

Index-local operations execute ascending read-before-write waves. Cross-element/packed-mask operations retain the ordered walker; a physical count does not justify violating their dependencies. Real source reads, numeric requests, tagged completions and destination writes use the active slots. A quota change is snapshotted for the macro and takes effect at the subsequent boundary; cancellation drops old-epoch responses and pending flags. Pending numeric exceptions become architectural only on commit.

The Core packet path and descriptor/restart consumers accept multiple simultaneous producer/fault lanes. The broker uses the generated physical slot capacity rather than a fixed eight-lane attribution model. A singleton is a valid resource configuration and does not manufacture resize activity.

## Parent clean consumer matrix

Every legal E/L pair passes both `rvv.exec_pool` and actual Core `vec.integrated`: 32 clean-build consumer runs.

| Engines E | Passing lanes L | Physical slots E×L |
|---:|---|---|
| 1 | 1,2,3,4,5,6,7,8 | 1..8 |
| 2 | 1,2,3,4 | 2,4,6,8 |
| 3 | 1,2 | 3,6 |
| 4 | 1,2 | 4,8 |

The leaf consumer compares every architectural destination byte and preserved source byte against an independent host model. It exercises aliased vd/source operands, integer byte/word execution, full/reduced/deferred quotas, prestart/masked/tail policy, packed mask destinations, actual shared-VRF concurrency, cancellation/relaunch with an observed stale response, numeric results and commit-only accrued flags. Core consumers preserve their architectural state and signatures at full/reduced quotas; all 32 elements remain covered. Singleton Core passes 125 checks; all other pairs pass 127 checks. Cycle differences across unequal resources are observations, not matched-resource performance claims.

Official p0 clean registered runs also pass `rvv.exec_pool`, `rvv.packet_width` (29 checks, four concurrent producers) and `rvv.fault_width` (25 checks, four fault lanes). The latter validates the minimum restart fault state, not merely a wider port declaration. Existing Core FP consumers previously passed at p2 and the four-slot axis fixture; full scalar/vector FP remains a separate ISA closure gate.

## Consumer correction and negative controls

The initial three-slot run exposed an incidental assertion: the four-element e32 scenario required all three internal read-done bits even in its final one-element wave. Architectural destination and preserved-source byte checks already passed. That internal full-wave mask assertion was deleted, not repinned; the byte, completion-identity, quota-boundary, cancellation and flag checks remain. `partial_wave_before.json` preserves the diagnosis. All 16 legal pairs pass afterward.

The latest `run_vector_resource_controls.py --profile axis_p2_vec2_l2` clean shipping build passes. Different binaries for lost physical-lane writes and aliased-lane clobber both exit 1 at explicit architectural-byte mismatches. The stale packet control also has preserved different-binary exit-1 forwarded-byte evidence. No counter-only or unchanged-binary failure is counted.

Evidence: `results/controls/vector_resources/all_legal_pairs.json`, `core_matrix.json`, pool and packet `summary.json` records, and per-profile `results/unit/` result/run logs. Commands and binary SHA-256 hashes are retained.

## Structural gates and bounds

Verilator and slang pass the 44 emitted configurations in `results/controls/resource_s7/catalogue.json`: four ordinary profiles and 40 explicit resource fixtures, including every legal E/L pair. There are 88 passing checks, each over the 70-source working-tree inventory. That inventory includes the prepared, unintegrated H helper; linting it does not constitute H delivery. It is excluded from the resource-stage source commit. Input geometry, provenance hashes and source inventories are preserved in `inputs.json`.

Nineteen changed C++ consumers pass `-Wall -Wextra -Wshadow -Werror` with external simulator headers treated as system dependencies. Singleton tail-retirement logic elaborates only for multiple heads; unused singleton producer observations are documented at their declarations, not artificially consumed. Actual singleton/wide retirement and memory-event consumers pass.

The matrix is not exhaustive Cartesian proof of every legal cache/MMU/width/resource combination. Full V/F/D, vector fused operations/sqrt, V-060 RVV reference/corpus, Zkt/Zvkt Core closure, mandatory RVA23 discovery and remaining package gates are still required. No new ISA/product advertisement, hardware timing/area, WCET, certification or absolute-IPC claim follows.
