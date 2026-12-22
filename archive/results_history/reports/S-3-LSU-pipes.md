# S-3 — physical LSU pipes and cache ownership

## Contract and supported axis

`lsu.units` instantiates one or two independent `mosaic_lsu_endpoint` state machines in `mosaic_lsu_pool`, not duplicate counters. Each pipe retains its request, architectural identity, forwarding snapshot, PBMT, virtual page, queue owner and response ownership. A cancelled accepted beat keeps its pipe until its late response is absorbed. Memory selection and completion selection lock independently under backpressure.

Ordinary loads can occupy both pipes. Stores remain ordered through acknowledgement; LR/SC, AMO, device and acquire/release requests drain ordinary pipes before admission. This is not two independent external memory buses. The cache path carries actual accepted CPU owner IDs, distinguishes cache-generated refill/writeback beats, and does not attribute those beats to an unrelated architectural transaction.

Queue completion payloads retain only fields needed at completion. Load destination/fault identities come from the matching live queue entry; forwarding bytes and masks are captured at issue, not looked up after a store disappears. The obsolete replay mechanism and scalar transaction-observer copies were removed and their callers migrated.

## Parent consumer proof

Both supported pipe counts pass clean `lsu.physical_count` builds after the final arbitration fix:

| Pipes | Checks | Cycles | Result |
|---:|---:|---:|---|
| 1 | 56 | 157 | PASS |
| 2 | 58 | 162 | PASS |

The consumer checks distinct overlapping requests, younger fault ordering, forwarding after store removal, final memory bytes after ordered stores, serial LR admission, killed LR reservation suppression, late response absorption without premature pipe reuse, and reissue after cancellation of an unaccepted stalled request.

Both pipe counts also pass `cache.integrated_path`, `amo.linearization`, `lrsc.reservation_progress` and `mmio.exactly_once`: eight actual Core consumer runs. Cache-on/off architectural streams and bytes agree; FENCE.I and MMIO bypass remain exercised. The cache consumer observes accepted CPU-cache owners before responding, rather than using a resource-count echo. Earlier cache-overlap runs observed one versus two accepted owners at physical counts one versus two; the final composition reruns preserve the same consumer assertion.

Evidence: `results/controls/lsu_pipes/physical_counts.json`, `core_composition.json`, and profile-specific `results/unit/` result/run logs.

## Reproduced cancellation defect and negative controls

Review identified a held memory selector that released only on a memory handshake. With memory stalled, flushing a speculative unaccepted load withdrew its valid signal. A different load allocated while the cancellation response drained could then remain blocked behind that invalid pipe indefinitely.

The new permanent `CancelStalledRequest()` consumer reproduced this before the fix: shipping exit 1 at `cancelled_stalled_request_releases_memory_selection`. The pool now releases a held selector when its selected endpoint withdraws valid; it does not clear accepted transaction ownership merely on flush. The same consumer passes afterward at both physical counts.

`run_lsu_count_controls.py --profile axis_p1_lsu2` independently rebuilds shipping and six mutants in deleted directories. Shipping passes; each different mutant binary exits 1 at its named behavioral failure:

| Mutation | Consumer failure |
|---|---|
| Completion-time forwarding lookup | `forwarding_snapshot_survives_store_removal_bytes` |
| Response attached to queue head | `younger_fault_cannot_retire_before_older_load` |
| Overlapping ordinary store drain | `ordinary_stores_keep_final_byte_order` |
| Killed LR establishes reservation | `killed_lr_cannot_resurrect_reservation` |
| Free physical owner on flush | `no_pipe_reuse_before_old_response_absorption` |
| Hold a withdrawn memory request | `cancelled_stalled_request_releases_memory_selection` |

Preserved failing-before evidence: `results/controls/lsu_pipes/cancel_stall_before.json` and its referenced immutable result directory. Full commands, SHA-256 hashes and passing-after/control verdicts are in `results/controls/lsu_pipes/axis_p1_lsu2/summary.json`.

## Bounds

This closes the bounded one/two-pipe implementation and listed consumer paths, not full mandatory ISA/profile acceptance, memory QoS/no-starvation, all cache/MMU dimension combinations, hardware timing, area or matched-resource performance. Counts are per Core; multiple harts do not form one shared pool. No absolute IPC or new product/ISA advertisement follows.
