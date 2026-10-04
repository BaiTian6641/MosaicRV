# S-3 — generic scalar allocation and independent retirement widths

## Contract and implementation

`rename.rename_width` and `rename.dispatch_width` accept 1..4; rename remains
bounded by dispatch. `rob.commit_width` independently accepts 1..4. Decoded
queue, dispatch, rename, ROB, retire and SQ commit ports use configured arrays;
obsolete second-lane allocation/commit aliases are removed. Event lane count
and the CSR instruction-count input derive from retirement width.

Rename preflights the complete accepted prefix before mutating free/journal
state. Same-group RAW/WAW selects the youngest older producer. Allocation
clips to actual queue/ROB/rename resources. Retirement accepts an ordered
ordinary prefix; CSR, branch, vector and memory-special heads retain their
existing precise singleton handling. Higher members do not cross a trap or
pending/imminent interrupt. FP flags fold in architectural order.

These are logical p0 sizing fixtures, not new published ISA/product profiles.
The ordinary memory consumer uses the same programs and independent host
oracle at each width. Its stream contains 306 retired instructions, 63 loads,
84 stores and 147 data transactions; 306 memory bytes and 96 forwarded bytes
are checked. Width-opportunity programs intentionally adapt pressure to
geometry, so their differing instruction totals are not an invariance claim.

## Parent clean-build proof

| Allocation / retirement | Width/order case | Memory | FP flags/boxing | CSR |
|---|---:|---|---|---|
| 1 / 1 | PASS, 513 retires | PASS | PASS, 106 checks | PASS, 6594 shadow comparisons |
| 2 / 2 | PASS, 514 retires | PASS | PASS, 106 checks | PASS, 6595 comparisons |
| 3 / 3 | PASS, 515 retires | PASS | PASS, 106 checks | PASS, 6596 comparisons |
| 4 / 4 | PASS, 516 retires | PASS | PASS, 106 checks | PASS, 6597 comparisons |
| 1 / 4 | PASS, 516 retires | PASS | PASS, 106 checks | PASS, 6597 comparisons |
| 4 / 1 | PASS, 513 retires | PASS | PASS, 106 checks | PASS, 6594 comparisons |

**24/24 parent runs PASS**, each built from a deleted case directory.
`results/controls/scalar_width/shipping.json` retains commands, hashes and
results. The four-wide shipping control run observes 17 four-member retirement
edges and six four-member allocations. Expectations come from raw generated
host geometry, not DUT width echoes. Packed payload extraction supports both
integral generated ports and `VlWide` containers.

The mixed 4/1 fixture initially failed twice because a full ROB prevented its
allocation opportunity. A CSR is not an allocation barrier. The final probe
uses a real not-taken branch dependent on a delayed load to accumulate decoded
ordinary work behind `br_inflight` while the ROB has room. The third rebuild
passes; no width assertion or hardware resource bound was weakened.

## Real negative controls

`python3 tools/run_frontend_controls.py --profile axis_p0_w4_c4`: shipping PASS;
**5/5 distinct binaries, exit 1, named failure**:

- Collapse allocation to one or two: lose the genuine four-wide opportunity.
- Drop a consumed tail: retired PC disagrees with the per-instruction oracle.
- Reverse allocation order: retired PC disagrees with program order.
- Disable same-group RAW bypass: retired x5 value disagrees with the oracle.

Exact logs/results are preserved in `results/controls/frontend_width/`.
The final shipping hash begins `a66c08014e690e78`.

## Boundaries

The wide cutover deliberately isolates CSR heads. Old dual-CSR Sstc controls
that became redundant are removed, not re-pinned or counted as new evidence.
Ordinary overflow boundaries retain a separate consumer requirement. Generic
cluster/LSU/vector topology, complete same-build RVA23 acceptance, all-config
structural checks and physical timing/area remain separate obligations. This
report makes no cross-resource IPC or complete-profile advertisement claim.
