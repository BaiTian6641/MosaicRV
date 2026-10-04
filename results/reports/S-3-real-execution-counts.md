# S-3 — real FP engines and per-cluster integer ALUs

## Scope

`fabric.fp_units` now instantiates independent `mosaic_fpu` engines inside each
`mosaic_fp_unit`. `fabric.alu_per_cluster` now instantiates independent integer
ALUs, IQ grant lanes and pending result slots inside each `mosaic_cluster`.
These are physical execution resources, not attribution counters or duplicated
instances that never receive work. Counts are per core instance/per cluster;
p3's multiple core instances do not constitute one aggregate shared FP pool.

Supported FP input range is 1..4, also bounded by ROB capacity. ALU count must
be positive, no greater than IQ candidate capacity or configured result capacity.
The current result-capacity maximum limits legal ALU counts to 16. This report
records exercised configurations, not every combination of other sizing inputs.

## RTL contracts

FP admission and completion use separate round-robin cursors. Each engine owns
its destination, generation, format and boxing metadata until its actual WB
handshake. Stalled WB locks its winner. Flush clears every engine's ownership
and held result. The ownership-valid vector is separate from completion payload;
no unused valid-bit copy or artificial lint use remains. Ready is state-only;
valid routing is outside that combinational cone, avoiding the former core/IQ
ready/valid dependency without suppression.

IQ selection reserves held and newly selected identities across all grant lanes.
Lane zero supports the existing ALU/branch/FP/MUL routes; additional lanes accept
ALUs only. Each physical ALU owns a result slot. Fair, locked arbitration drains
the existing single cluster WB port; insertion and architectural event layouts
are unchanged. Purge cancels completed results and removes named queued work.

The IQ oracle now derives expected geometry from generated raw profile inputs
in `mosaic_platform.h`, not DUT geometry echoes. Absolute-age ordering remains
independent of the RTL's modular representation. Generated reference-member
ports use reference-stripped types; wide grant masks are not truncated to CData.
All configured lanes participate in ownership, operand, stability and conservation
checks. An allocation-pointer-wrap coverage assertion was removed as incidental
implementation coverage; full/reuse/age-order/kill/consumer checks remain.

## Parent clean-build verification

Six legal p0 sizing variations were generated through the ordinary configuration
checker/generator using preserved input snapshots. The `axis_*` build directories
are experiments with logical profile p0, not new published product profiles.

| FP engines | ALUs/cluster | IQ entries | Five registered consumer cases |
|---:|---:|---:|---|
| 1 | 1 | 8 | PASS |
| 2 | 1 | 8 | PASS |
| 1 | 2 | 8 | PASS |
| 2 | 2 | 8 | PASS |
| 3 | 3 | 8 | PASS |
| 4 | 4 | 8 | PASS |

The five cases are `fp.engine_arbitration`, `iq.wakeup_insert_select`,
`cluster.alu_parallel_completion`, `core.mem_program`, and
`fp.precise_flags_and_boxing`: 30 observed passes. Every core-memory run compares
against the same independent per-instruction reference and host signatures:
125 checks, 9381 comparisons, 306 retirements, 63 loads, 84 stores and 999 cycles.
Every integrated FP run has 106 checks over seven behavioral phases. No speedup
claim is made across unequal resource counts.

The dedicated FP consumer requires a short independent operation to be accepted
while an older division executes, younger completion first, correct distinct
identities/boxing/flags, held WB across the older completion, full-pool refusal,
reuse, cancellation, and generation recovery. The cluster consumer requires real
same-edge independent ALU executions and lossless distinct WB under stalls.

Further IQ boundaries PASS at depth/grants 2/2, 8/8, 16/9, 16/16 and 64/16.
The 64/16 case reports 117829542 checks over 199999 cycles. Full-depth 4/4 cluster
purge and physical 16-ALU consumers at IQ depth 16 and 64 PASS. The purge fixture
now inserts its blocked entry after the first batch frees IQ capacity, and its
bounded scan deadline derives from configured depth rather than the old 80-cycle
literal. All default p0/p1/p2/p3 FP-engine and cluster cases also PASS.

## Negative and structural controls

Count2 FP controls disable nonzero engines or attach engine-zero metadata to
another engine's result. Both binaries differ from shipping and exit 1 at named
consumer failures: independent overlap and completion identity, respectively.

Count2 ALU controls collapse extra physical execution or drop extra completions.
Both differ and exit 1 at `cluster.parallel_same_edge` and
`cluster.parallel_completion_lossless`. The old telemetry-only FP SECOND_UNIT
control and its incidental one-unit tests were removed, not repinned.

`run_cfg_axis_controls.py --profile p0` reports 13/13: supported ALU count2
elaborates; count0 and IQ-depth+1 fail the named owning contract. The obsolete
rejection of now-supported count2 is gone. Configuration negative gates report
116/116 p0, 93/93 p1, 85/85 p2 and 58/58 p3 rejected by name.

Preserved evidence: `results/controls/execution_counts/shipping.json`,
`fp_count2_controls.json`, `default_profiles.json`,
`results/controls/cluster_alus/`, and the generated input/manifest snapshots.
RTL and slang checks pass on p0..p3 and all six exercised count variations;
66 RTL files per configuration. Eight changed C++ consumers pass
`-Wall -Wextra -Wshadow -Werror` with simulator dependency headers treated as
system headers. Forward-declaration ordering in cache/dispatch was corrected;
actual CBO and core-memory consumers PASS afterward.

## Remaining goal work

This does not close full F/D, vector ISA, same-build RVA23 discovery/reference,
or physical timing/area acceptance. Pre-existing dynamic-frm ordering,
FMA/fsqrt/core FP conformance gaps remain separately tracked.
Generic allocation/retirement1..4 and independent MUL/DIV1..4 now have bounded
parent evidence in `S-3-scalar-widths.md` and `S-3-md-pool.md`. Configurable
cluster topology and cross-dimension invariance remain open. Physical LSU1/2
and all16 legal vector E/L pairs now have their own bounded parent evidence in
`S-3-LSU-pipes.md` and `S-3-vector-resources.md`.
No MR product profile, certification, silicon or absolute-IPC claim follows.
