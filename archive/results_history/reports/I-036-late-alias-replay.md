# I-036 — Speculative memory disambiguation and late-alias replay

Work package I-036. Case `CASE=lsu.late_alias_replay`.

Under conservative memory disambiguation (`spec_en_i = 0`, delivered in I-035),
any resident older store whose address is still unknown blocks a younger load
from issuing to the memory endpoint. Speculative memory disambiguation
(`spec_en_i = 1`) lifts that block so a load can issue to memory and capture an
issue-time forwarding snapshot from already-resolved older stores while an older
store's address is still pending. When that older store later resolves its
address, the load queue must distinguish two outcomes:

1. **Non-aliasing late store** (`[store_addr, store_addr + store_size)` does not
   overlap any byte of the load's range): the speculative load's issue-time
   snapshot and memory response are valid and complete without replay.
2. **Aliasing late store** (`[store_addr, store_addr + store_size)` overlaps at
   least one byte of `[load_addr, load_addr + load_size)` for a younger load that
   already issued without capturing that store at issue time): the load queue
   raises `violation_valid_o` with the **oldest** violating load's `uop_ident_t`,
   invalidates the violating load's attempt and any **younger already-issued
   loads** in `ent_q`, rolls back their tentative forwarded/memory byte tallies,
   marks the violating load `spec_throttled = 1` so its next attempt waits
   conservatively until all older store addresses are known (preventing infinite
   replay loops), and increments `o_replay_ctr`.

Files delivered / updated:

| File | Role |
|---|---|
| `rtl/core/mosaic_load_queue.sv` | speculative bypass permission (`spec_en_i`), per-entry `spec_bypassed` / `spec_throttled` state, `head_older_addr_unknown_c` retirement gate, per-byte late-alias violation detector (`raw_violation_c`), cascading invalidation of younger issued loads (`violation_c`), byte-counter rollback, `violation_valid_o` / `violation_ident_o`, and 6 negative control defines |
| `sim/tb/mosaic_late_alias_replay_tb.sv` | simulation wrapper wiring `mosaic_load_queue`, `mosaic_store_queue`, and two `mosaic_lsu_endpoint` instances with `spec_en_i` and violation outputs exposed |
| `sim/unit/tb_late_alias_replay.cpp` | independent C++ shadow and 10-phase self-checking driver exercising non-aliasing late stores, in-flight and post-response late aliases, partial-byte aliases, superseded snapshots, replay-loop prevention, tainted younger work, `spec_en` on/off architectural equivalence, and multi-epoch random soak |
| `tools/run_late_alias_controls.py` | negative-control runner rebuilding all 6 RTL mutants from deleted build directories and verifying distinct binary SHA-256, `exit = 1`, and named failure substring |
| `results/reports/I-036-late-alias-replay.md` | this report |

---

## 1. Contract and Microarchitectural Rules

1. **Selective issue past unknown-address older stores (`spec_en_i = 1`).**
   For load entry `idx`, `older_addr_unknown_c[idx]` is true when at least one
   older resident store in `sq_entry_pay_i` has `addr_valid == 0`. When
   `spec_en_i == 1` and `!ent_q[idx].spec_throttled`, `older_addr_unknown_c[idx]`
   does **not** block issue (`block_c[idx]` remains gated on known-address older
   covering stores whose data is not yet valid). If the load issues while
   `older_addr_unknown_c[idx]` is high, `ent_q[idx].spec_bypassed` is latched.

2. **Holding retirement until older store addresses resolve
   (`head_older_addr_unknown_c`).**
   A speculative load may issue to the memory endpoint and buffer its response
   (`ent_q[i].done = 1`) early, hiding memory latency behind address calculation.
   However, `handoff_c` (which pops `ent_q[0]` into `result_valid_q`) is gated by
   `!(ent_q[0].spec_bypassed && head_older_addr_unknown_c)`. Consequently, a load
   that bypassed an unknown-address older store never retires before every older
   store's address is known, guaranteeing that a late alias is caught whether the
   store address resolves while the memory request is in flight or after the
   memory response has returned.

3. **Exact byte-range late-alias detection (`raw_violation_c`).**
   For every active load `i` that has already issued (`ent_q[i].issued`) and is
   not faults-only (`!ent_q[i].fault`), if any older resident store `s` has
   `addr_valid == 1`, overlaps at least one byte `b` in `0 .. load_size_bytes - 1`,
   and either was not captured for byte `b` at issue time or is younger than the
   store captured at issue time (`!ent_q[i].fwd_mask[b]` or
   `id_Precedes(ent_q[i].fwd_src_id[b], s.id)`), `raw_violation_c[i]` asserts.

4. **Cascading invalidation of younger issued loads (`violation_c`) and
   replay-loop prevention (`spec_throttled`).**
   When the oldest violating load `viol_idx` asserts `raw_violation_c[viol_idx]`:
   * `violation_valid_o` asserts with `violation_ident_o = ent_q[viol_idx].id`.
   * Every active issued load `k >= viol_idx` in `ent_q` asserts
     `violation_c[k] = 1`, resetting `issued = 0`, `done = 0`, `fwd_mask = 0`,
     and rolling back `o_fwd_byte_ctr` and `o_mem_byte_ctr` by the bytes credited
     at `k`'s issue. Invalidation of `k > viol_idx` ensures that a younger load
     that had already issued and forwarded tainted bytes from a dependent younger
     store cannot retain its stale snapshot after the younger store is squashed
     (closing the card's second Fail mode).
   * Every load with `raw_violation_c[i] == 1` sets `spec_throttled = 1` and
     clears `spec_bypassed = 0`, forcing its re-execution to wait conservatively
     until all older store addresses are known.

---

## 2. Phases and Verification Summary

Clean build and run command:

```
rm -rf build/p0/unit/lsu.late_alias_replay
python3 tools/run_unit.py --profile p0 --case lsu.late_alias_replay
```

Base run (`seed = 1`): **12,173 checks over 3,210 cycles**, `RESULT PASS`, exit 0.

| Phase | Checks | End Cycle | Loads | Stores | Replays | Fwd Bytes | Mem Bytes | Contract Exercised |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| `reset-state` | 24 | 8 | 0 | 0 | 0 | 0 | 0 | Cold reset state: queues empty, counters 0, `violation_valid_o = 0` |
| `non-aliasing-late` | 77 | 30 | 1 | 1 | 0 | 0 | 8 | Speculative load issues past unresolved older store; store resolves to disjoint address `0x8000_0108`; 0 replays, 8 memory bytes |
| `aliasing-inflight` | 118 | 64 | 1 | 1 | 1 | 8 | 0 | Speculative load issues while endpoint has multi-cycle latency; older store resolves to same address while load is in flight; violation fires, replay forwards `0xCAFE_BABE_1234_5678` |
| `aliasing-post-rsp` | 253 | 109 | 3 | 1 | 1 | 8 | 16 | Speculative load's memory response buffers (`done = 1`) before older store resolves onto same address; `head_older_addr_unknown_c` holds retirement until resolution triggers replay |
| `partial-byte-alias` | 109 | 141 | 1 | 1 | 1 | 2 | 6 | 8-byte speculative load at `0x8000_0300` overlapped on bytes `6..7` by late 2-byte store at `0x8000_0306`; replay merges 2 forwarded bytes (`mask = 0xC0`) and 6 memory bytes |
| `supersede-snapshot` | 111 | 174 | 1 | 2 | 1 | 8 | 0 | Older store `s1` (`0x11..11`) known at issue, newer older store `s2` (`0x22..22`) unresolved at issue then resolves to same address; `s2` supersedes `s1` snapshot via replay |
| `loop-prevention` | 143 | 216 | 1 | 3 | 1 | 8 | 0 | Three older unresolved stores `s1, s2, s3`; `s1` resolves and triggers 1 replay; throttled load waits for both `s2` and `s3` before re-issuing (1 replay total, `issue_ctr = 2`) |
| `tainted-younger-work` | 205 | 274 | 2 | 3 | 2 | 8 | 8 | Speculative `l1` feeds younger `s_tainted`, which forwards into younger `l2` while an older `s_committed` is authorised; when `s_older` resolves onto `l1`, `violation_valid_o` names `l1`, `s_tainted` is squashed, `s_committed` survives, and `l2` is invalidated and re-issued cleanly |
| `spec-on-off-equiv` | 351 | 371 | 3 | 3 | 0 | 12 | 8 | Identical mixed-overlap store/load sequence run with `spec_en = 0` and `spec_en = 1` produces bit-identical retired load values and forward masks |
| `soak` | 10,779 | 3,210 | 222 | 168 | 21 | 417 | 474 | Multi-epoch randomized stimulus with speculative bypasses, staggered late store address/data resolutions, partial overlaps, and endpoint backpressure/latency |
| **Total** | **12,173** | **3,210** | **235** | **183** | **28** | **471** | **520** | Plus 3 geometry checks in `ReadGeometry` |

---

## 3. Negative Controls (Mutant Campaign)

Command:

```
python3 tools/run_late_alias_controls.py --profile p0
```

Shipping binary SHA-256:
`801da686af79b0153cb059ffe2be20a4371abbf1f397ab66e48a84c8f37c05c1`

All 6 RTL mutants in `rtl/core/mosaic_load_queue.sv` were compiled from deleted
build directories (`build/p0/late_alias_controls/<mutant>`), produced distinct
binary hashes, exited with code `1`, and failed on the expected check:

| Mutant (`-D`) | Binary SHA-256 (first 16) | ≠ Base | Exit | Checks Before Abort | First Mismatch |
|---|---|---|---:|---:|---|
| `MOSAIC_LQ_MUTANT_NO_LATE_ALIAS_REPLAY` | `8fdb2066501e5a4a` | yes | 1 | 165 | `[aliasing-inflight] lq-result-mask: forward mask 0x00000000, expected 0x000000ff @ cycle 49` — speculative load retires stale memory bytes instead of replaying (Card Fail mode 1) |
| `MOSAIC_LQ_MUTANT_ALIAS_BYTE0_ONLY` | `e7f8e5a8fa2a72b0` | yes | 1 | 532 | `[partial-byte-alias] lq-result-mask: forward mask 0x00000000, expected 0x000000c0 @ cycle 127` — narrow store resolving onto bytes `6..7` of an 8-byte load is missed |
| `MOSAIC_LQ_MUTANT_ALWAYS_REPLAY_LATE` | `a7e6f39f00896096` | yes | 1 | 118 | `[non-aliasing-late] non-aliasing-no-replay: non-aliasing late store triggered an unnecessary replay (replays=1) @ cycle 35` |
| `MOSAIC_LQ_MUTANT_REPLAY_NO_THROTTLE` | `92c587308b213961` | yes | 1 | 765 | `[loop-prevention] loop-prev-throttled-on-s2: replayed load re-issued speculatively while s2/s3 were still unresolved (issue_ctr=2) @ cycle 196` |
| `MOSAIC_LQ_MUTANT_REPLAY_LOAD_ONLY` | `00d82d513d9ba072` | yes | 1 | 957 | `[tainted-younger-work] lq-result-mask: forward mask 0x000000ff, expected 0x00000000 @ cycle 249` — only the violating load is recomputed while younger load `l2` keeps tainted forwarded store bytes (Card Fail mode 2) |
| `MOSAIC_LQ_MUTANT_NO_REPLAY_CTR` | `00c1e7c457b099ab` | yes | 1 | 208 | `[aliasing-inflight] aliasing-inflight-replay-ctr: replay counter did not increment to 1 (got 0) @ cycle 61` |

---

## 4. Regression and Lint Gates

| Gate | Command | Verdict |
|---|---|---|
| `lsu.late_alias_replay` | `python3 tools/run_unit.py --profile p0 --case lsu.late_alias_replay` | PASS (12,173 checks) |
| `lsu.byte_forwarding` | `python3 tools/run_unit.py --profile p0 --case lsu.byte_forwarding` | PASS (107,414 checks) |
| `lsu.physical_count` | `python3 tools/run_unit.py --profile p0 --case lsu.physical_count` | PASS |
| Late-alias controls | `python3 tools/run_late_alias_controls.py --profile p0` | PASS (6/6 mutants caught) |
| RTL lint | `python3 tools/lint_rtl.py --profile p0` | PASS (clean) |
