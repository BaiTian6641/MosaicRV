# I-026 — completion-source arity acceptance blocked

`wb.source_arity_3_to_6` reached three consecutive clean own-case rebuild failures.
No fourth attempt is authorized under the unchanged stop rule. I-026 is removed
from current delivery; historical default-source evidence is retained.

1. SV build: ten unused geometry outputs were unnamed; `o_sources_o` had both
   a child output and a duplicate constant driver. Fixed explicit disconnections
   and removed the duplicate driver without warning suppression.
2. C++ build: local arity phases were called in the wrong namespace, several
   assertions lacked the shared namespace, and a removed incidental collision
   assertion left its diagnostic baseline undefined. Fixed those compiler errors;
   strict C++ syntax subsequently passed.
3. Runtime: exit **1** at arity **6**: `all-banks-busy: tag 5 (bank 1) is not
   durable: holds 0x1111000000000011`. Arities 3, 4 and 5 completed their full
   directed suites, held bursts, stale cancellation and exactly-once phases.
   This does not turn the matrix into a PASS or close four-cluster topology.

The default `wb.same_bank_many_producers` case passed after the array-interface
cutover. It is not a substitute for the failed requested arity matrix. The cause
of the arity-6 failure is unresolved at this stop; do not silently alter expected
values or replace the matrix with a smaller case.

Reproduction: `results/replays/wb_source_arity_stop/third.json` contains the
attempt history, final result/log, build command and binary SHA-256.
Command: `python3 tools/run_unit.py --profile p0 --case wb.source_arity_3_to_6`.
Freeze arity RTL/driver repairs and acceptance rebuilds until the stop is
explicitly resolved. Independent H/MMU and other reachable work continues.

## User-authorized retry

The user explicitly lifted this retry stop; the three failures remain preserved.
The arity6 failure was a fixture identity error: a later burst reused physical
tag5 with a new generation/value while the oracle demanded the old value remain
in that same physical row. Unique burst tags preserve the intended durability
check without demanding mutually exclusive generations simultaneously.
Parent clean `wb.source_arity_3_to_6` now PASSes all3/4/5/6 source arities.

Generic1..4-cluster Core topology and final legacy controls remain in progress.
I-026 is not restored to delivery on the leaf matrix alone.

## Current acceptance restored

Parent ordinary own-case matrix PASS2006 comparisons across3/4/5/6 completion
sources. Default WB PASS481 cycle comparisons/525cycles,195published and189
durable writes/wakeups. All7 genuine controls have recorded `-D`, different
binaries, exit1 and their intended first semantic mismatch:
`results/controls/writeback_boundaries/summary.json`.

The old `EARLY_WAKE` control changed the PRF write decision rather than proving
early value visibility; that alias is removed. `WAKE_NO_WRITE` directly detects
a wakeup without durable value. Ordinary generated logical-p2 scalar/vector
FP Core consumers PASS at cluster counts1/2/3/4:
`results/controls/core_cluster_topology/summary.json`.

I-026 is restored for resource/visibility scope; the historical stop moves to
resolved_blocks. Frozen I-023/V-064 and whole-profile/product verification
remain unaccepted. No alias consumer was used to lift their retry stops.
