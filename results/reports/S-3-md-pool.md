# S-3 — genuine per-core MUL/DIV engine count

`fabric.mul_div_units` accepts 1..4, bounded by ROB capacity. Generated
`MOSAIC_MULDIV_UNITS` instantiates that many independent `mosaic_muldiv`
datapaths inside `mosaic_md_unit`; this is not a result-port sizing knob.
The Core now binds that pool instead of the obsolete one-engine bridge and
single destination latch. Core request and existing FP-prioritized WB ports
remain shared; engines retain independent arithmetic and destination identity.

Admission and completion arbitrate independently. A stalled WB winner is
locked. Accepted requests retain hart/ROB/uop/PRF generations until consumption
or flush; all engines cancel on redirect. Readiness is state-only, not a
request-valid combinational feedback path. Aggregate counters count actual
leaf handshakes/cancellations, not configured capacity.

## Parent proof

Four logical p0 fixtures with counts1/2/3/4 each pass three clean consumers:
`muldiv.engine_arbitration`, `core.mem_program`, `retire.width_and_order`.
**12/12 PASS.** Memory streams retain 306 retirements, 63 loads, 84 stores,
147 data transactions, 306 checked bytes and 96 forwarded bytes. Core retirement
remains ordered and oracle-correct while multiple arithmetic engines operate.
These fixtures are not newly published ISA/product profiles.

The leaf consumer's expectation was then made independent of the DUT count
output: raw generated host `MOSAIC_CFG_MULDIV_UNITS` and
`MOSAIC_CFG_ROB_ENTRIES` drive its model; the unused count echo was removed.
Fresh deleted-directory builds pass counts1/2/3/4 plus default p0/p1/p2/p3:
**8/8 PASS**. It checks actual independent acceptance, younger 33-cycle MULW
completion ahead of an older 65-cycle DIV, held-WB identity, pool saturation,
reuse, concurrent admission/completion, flush/generation recovery, x0 and
arithmetic edge results. It does not infer resources from telemetry.

`python3 tools/run_md_controls.py --profile axis_p0_md2`: shipping PASS;
**2/2 different binaries, exit1, named consumer failure**:

- Disable extra engines: the second operation cannot overlap the division.
- Substitute engine0 destination: the younger result loses its owning identity.

Preserved commands/hashes/results:

- `results/controls/md_pool/shipping.json` — initial leaf plus Core matrix.
- `results/controls/md_pool/raw_geometry.json` — independent count-model reruns.
- `results/controls/md_engines/axis_p0_md2/summary.json` — final controls.

## Limits

One issue request and one shared WB result may transfer per cycle. More engines
increase independent in-flight arithmetic, not interface width. No vector,
cluster, LSU, full-profile or physical timing/area claim follows. Observed
cycle differences across counts are not a matched-resource IPC comparison.
