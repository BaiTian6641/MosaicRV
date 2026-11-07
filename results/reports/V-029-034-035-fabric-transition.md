# V-029, V-034, V-035 — `fabric-transition-v1` Verification Report

## 1. Scope and Frozen Specification Contract

This report documents the delivery of verification work packages **V-029**, **V-034**, and **V-035** (`docs/validation-plan.md` §4 `fabric-transition-v1` and §5 cards V-029, V-034, V-035), closing the three frozen transition matrices in `tests/suites/registry.json` (`fabric-transition-v1`):

1. **V-029 (`CASE=fabric.stale_completion_rollback`)**: **32 rollback points × 4 delay permutations = 128 cells** verifying that delayed completions across all four functional unit classes (`0=ALU`, `1=LOAD`, `2=DIV`, `3=REMOTE_VEC`) arriving after branch rollback, ownership reconfiguration, and physical destination tag reuse (`old_tag_gen != new_tag_gen`) cannot corrupt the Physical Register File (`mosaic_prf`), Rename Ready Table (`mosaic_recovery`), Issue Queue (`mosaic_iq`), or Reorder Buffer (`mosaic_rob`), while still properly releasing in-flight remote link and recovery credits (`mosaic_remote_link`, `mosaic_recovery`).
2. **V-034 (`CASE=fabric.reconfig_drain_publish`)**: **16 drain states (`S00`..`S15`) × 8 transition stimuli (`M0`..`M7`) = 128 cells** verifying the resource reconfiguration protocol (`STOP_ADMIT -> DRAIN -> ACK -> PUBLISH -> RESUME`) across `mosaic_owner_fsm`, `mosaic_lease_alloc`, `mosaic_lane_broker`, `mosaic_iq`, and `mosaic_result_fifo`. Proves that `cnt_uop == 0` ("IQ empty") never triggers an early transition out of `S_DRAIN` while result-buffer (`cnt_res > 0`) or credit/lease (`cnt_crd > 0`) obligations remain in flight, that vector lane-quota resizes requested mid-macro are held until macro drain + ack, and that post-publish stale-generation lease releases are rejected.
3. **V-035 (`CASE=fabric.reconfig_exception_cancel_races`)**: **16 reconfiguration modes (4 boundaries `PREPARE/S_STOP`, `DRAIN/S_DRAIN`, `ACK/S_ACK`, `PUBLISH/S_PUBLISH` × 4 targets) × 8 race stimuli (`R0`..`R7`: precise older exception, wrong-path younger exception, async interrupt, masked interrupt, explicit lease cancel, watchdog drain timeout abort, simultaneous precise trap + lease cancel, warm reset) = 128 cells** verifying zero half-published configurations, zero leaked leases/credits/PRF free-list entries, and full post-race operational recovery.

---

## 2. Composite RTL Testbench Architecture (`mosaic_fabric_transition_tb.sv`)

All three unit drivers instantiate the composite RTL harness `sim/tb/mosaic_fabric_transition_tb.sv`, which wires all 10 shipping fabric and recovery RTL modules into a single cycle-accurate, loop-free combinational DAG:

- `mosaic_wb_arbiter` (`u_wb`)
- `mosaic_rob` (`u_rob`)
- `mosaic_recovery` (`u_recovery`)
- `mosaic_prf` (`u_prf`)
- `mosaic_iq` (`u_iq`)
- `mosaic_remote_link` (`u_rlink`)
- `mosaic_owner_fsm` (`u_owner`)
- `mosaic_lease_alloc` (`u_lease`)
- `mosaic_lane_broker` (`u_lane`)
- `mosaic_result_fifo` (`u_rfifo`)

Specifically, `u_wb`'s pending candidate query ports (`pend_v`, `pend_rob_idx`, `pend_rob_gen`, `pend_uop_idx`) feed `u_rob`'s `cmp_*` liveness check ports; `u_rob`'s `cmp_live_o` gates `u_wb.rob_live`; `u_wb`'s rename writeback query (`ren_wb_valid`, `ren_wb_tag`, `ren_wb_gen`) feeds `u_recovery`'s generation/owner check; and `u_recovery.wb_accept_o` gates `u_wb.write_ok`, which drives both `u_prf` write ports and `u_iq` same-cycle wakeup ports.

---

## 3. Verification Execution Summary Across All Profiles (`p0`, `p1`, `p2`, `p3`)

All three cases and the `fabric-transition-v1` suite were built and executed from clean build directories across all four profiles (`p0`, `p1`, `p2`, `p3`):

| Case / Suite | Task | Matrix | Checks (`p0`) | Failures | Profiles Verified | Verdict |
|---|---|---|---:|---:|---|---|
| `fabric.stale_completion_rollback` | `V-029` | 32 rollback points × 4 delay permutations (128 cells) | 4,448 | 0 | `p0`, `p1`, `p2`, `p3` | **PASS** |
| `fabric.reconfig_drain_publish` | `V-034` | 16 drain states × 8 transition stimuli (128 cells) | 2,796 | 0 | `p0`, `p1`, `p2`, `p3` | **PASS** |
| `fabric.reconfig_exception_cancel_races` | `V-035` | 16 reconfig modes × 8 race stimuli (128 cells) | 2,424 | 0 | `p0`, `p1`, `p2`, `p3` | **PASS** |
| `fabric-transition-v1` | `V-029`, `V-034`, `V-035` | All 384 matrix cells (3 cases) | 9,668 | 0 | `p0` | **PASS** |

Reproduction commands:
```sh
python3 tools/run_unit.py --profile p0 --case fabric.stale_completion_rollback --case fabric.reconfig_drain_publish --case fabric.reconfig_exception_cancel_races
python3 tools/verify.py --profile p0 --suite fabric-transition-v1 --seed 1
python3 tools/run_fabric_transition_controls.py --profile p0
```

---

## 4. Positive and Negative Mutant Control Campaign (`tools/run_fabric_transition_controls.py`)

To prove that every invariant check across V-029, V-034, and V-035 has teeth against real RTL defects, `tools/run_fabric_transition_controls.py` compiles 3 shipping positive controls and 15 single-define negative RTL mutants in freshly deleted build directories (`build/p0/controls/fabric_transition/<name>`). All 3 positive controls **PASS** (`exit=0`) and all 15 negative controls **FAIL** (`exit=1`) naming the exact check they violate:

| Control | Case | `-D` | Verdict | Checks | Failures | First Failure |
|---------|------|------|---------|-------:|---------:|---------------|
| V-029_shipping (positive) | `fabric.stale_completion_rollback` | `(none -- shipping)` | PASS | 4448 | 0 | `-` |
| V-034_shipping (positive) | `fabric.reconfig_drain_publish` | `(none -- shipping)` | PASS | 2796 | 0 | `-` |
| V-035_shipping (positive) | `fabric.reconfig_exception_cancel_races` | `(none -- shipping)` | PASS | 2424 | 0 | `-` |
| V-029_wb_stale_writes (negative) | `fabric.stale_completion_rollback` | `MOSAIC_WB_MUTANT_STALE_WRITES` | FAIL | 4448 | 192 | `RP00_D0: WB blocked stale tag-gen completion from writing PRF` |
| V-029_wb_rob_stale_writes (negative) | `fabric.stale_completion_rollback` | `MOSAIC_WB_MUTANT_ROB_STALE_WRITES` | FAIL | 4448 | 480 | `RP00_D0: WB blocked killed-ROB completion from writing PRF` |
| V-029_iq_no_gen_check (negative) | `fabric.stale_completion_rollback` | `MOSAIC_IQ_MUTANT_NO_GEN_CHECK` | FAIL | 4448 | 288 | `RP00_D0: IQ refused same-cycle grant on stale wakeup gen` |
| V-029_rlink_no_credit_on_kill (negative) | `fabric.stale_completion_rollback` | `MOSAIC_REMOTE_LINK_MUTANT_NO_CREDIT_ON_KILL` | FAIL | 4448 | 64 | `RP01_D0: remote link freed credit on kill` |
| V-029_recovery_apply_stale_rsp (negative) | `fabric.stale_completion_rollback` | `MOSAIC_RECOVERY_MUTANT_APPLY_STALE_RSP` | FAIL | 4448 | 256 | `RP00_D0: recovery dropped stale epoch response` |
| V-034_owner_publish_early (negative) | `fabric.reconfig_drain_publish` | `MOSAIC_OWNER_MUTANT_PUBLISH_EARLY` | FAIL | 2796 | 172 | `S00_M1: FSM stays in S_DRAIN while res/crd still outstanding` |
| V-034_owner_no_ack (negative) | `fabric.reconfig_drain_publish` | `MOSAIC_OWNER_MUTANT_NO_ACK` | FAIL | 2796 | 432 | `S00_M0: FSM entered S_ACK and waits for ack_valid` |
| V-034_owner_repeat_ctrl (negative) | `fabric.reconfig_drain_publish` | `MOSAIC_OWNER_MUTANT_REPEAT_CTRL` | FAIL | 2796 | 256 | `S00_M0: repeating accepted ctrl_seq in S_IDLE is a no-op duplicate` |
| V-034_owner_drop_admit_after_stop (negative) | `fabric.reconfig_drain_publish` | `MOSAIC_OWNER_MUTANT_DROP_ADMIT_AFTER_STOP` | FAIL | 2796 | 16 | `S00_M5: admit after stop_admit counted and tracked` |
| V-034_lane_mid_macro (negative) | `fabric.reconfig_drain_publish` | `MOSAIC_LANE_MUTANT_MID_MACRO` | FAIL | 2796 | 72 | `S00_M6: lane broker holds committed quota=8 while request arrives mid-macro` |
| V-034_lease_stale_accept (negative) | `fabric.reconfig_drain_publish` | `MOSAIC_LEASE_MUTANT_STALE_ACCEPT` | FAIL | 2796 | 216 | `S00_M1: old-generation lease release rejected as stale` |
| V-035_lease_cancel_leak (negative) | `fabric.reconfig_exception_cancel_races` | `MOSAIC_LEASE_MUTANT_CANCEL_LEAK` | FAIL | 2424 | 96 | `M00_R0: zero leaked leases after race recovery` |
| V-035_rlink_no_credit_on_kill (negative) | `fabric.reconfig_exception_cancel_races` | `MOSAIC_REMOTE_LINK_MUTANT_NO_CREDIT_ON_KILL` | FAIL | 2424 | 112 | `M00_R0: zero leaked remote link credits after race recovery` |
| V-035_recovery_no_free_restore (negative) | `fabric.reconfig_exception_cancel_races` | `MOSAIC_RECOVERY_MUTANT_NO_FREE_RESTORE` | FAIL | 2424 | 112 | `M00_R0: rename free-list count restored to exact baseline` |
| V-035_recovery_wrong_ckpt (negative) | `fabric.reconfig_exception_cancel_races` | `MOSAIC_RECOVERY_MUTANT_WRONG_CHECKPOINT` | FAIL | 2424 | 112 | `M00_R0: rename free-list count restored to exact baseline` |
