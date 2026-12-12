# Wave 26 Final Polish — Track 2A Closure Report (Cluster / MoXOR-L2 / AXI4 P0+P1)

- **Base commit**: `df3175b925cf0388b100a739b1914064fb1a4529` (`codex/w26-final-polish`)
- **Historical A/B baseline**: `64980d82e2977e9d36cb69155e6a059e210c0848`
- **Branch**: `swarm-w26-clamp-cluster-neon-f5bce88c`
- **Tooling**: `Verilator 5.052 2026-09-05 rev vUNKNOWN-built20260905`, `SBY v0.69`
- **Status**: **ALL Track 2A P0 + P1 acceptance gates CLOSED (`0` open items)**

---

## 1. Executive Summary

Track 2A closes all assigned cluster, MoXOR-L2, AXI4 bridge, and provenance gates strictly within exclusive Track 2A file ownership:

| Item | Finding | Resolution | Proof / Regression Result |
| :--- | :--- | :--- | :--- |
| **P0** | `OPEN: clamp-flight` (combinatorial `AWVALID`/`WVALID` withdrawal on sentinel clamp) | Approved **Option 1 (Committed-Offer Drain Contract)** in `w4_cluster_top.sv`: `axw_allow_offer_c = axw_offered_q \|\| !cluster_bus_clamp_c`, plus `AXW_L2_ABORT` state for unoffered L2 writebacks under clamp (`AW/W/B = 0`, internal `SLVERR` quarantine handoff). | `formal/w26_nc_axi.sby` `flight` **PASS (k-induction)** + `flight_cover` 7/7 + `flight_mutant` **FAIL (expected)**; `run_w26_nc_io.py` **12/12 `--clamp-flight` PASS** (`open: []`), exit 0. |
| **P0 Ext** | L2 multi-beat dirty writeback burst clamp across all phases + 2nd dirty line `Y` | `AXW_L2_ABORT` + committed-offer drain for `AW`/`W0..W7`/`WLAST`/`wait-B`; directed live 2C/2B closure TB `sim/tb/tb_w26_nc_cluster_closure.cpp`. | **36/36 PASS** across all 12 phases (`before_offer`, `aw_held`, `w0..w6`, `w7_wlast`, `wait_b`, `wait_b_err`) same-bank & cross-bank on BOTH **4:4** and **4:2**; `drop_aw=0, drop_w=0, proto=0`, zero stale `OLD`, C8 **48/48**. |
| **P1-L2-03** | End-to-end Bank -> Directory -> NC/SBA quarantine verification | Added `formal/w26_cluster_quarantine.sby` (live 2-bank `mosaic_l2_coh_dir` + `mosaic_l2_bank`) and directed Suites 2-4 in `tb_w26_nc_cluster_closure.cpp`. | Formal k-induction **PASS** + 4/4 covers; live 2C/2B **PASS** on BOTH **4:4** and **4:2** for 2-line escalation to `wb_poison_all_q`, healthy peer bank `NEW` (0 collateral kills), concurrent NC+SBA lookup, mid-`wait-R` quarantine (NC & SBA), SBA MMIO/exceptions, and 5-channel finite stalls. |
| **P1-L2-05** | Dropped `RID`/`BID` and unchecked `RLAST` on cluster AXI master | Checked `m_axi_rid_i == axr_exp_id_c`, `m_axi_bid_i == axw_exp_id_c`, and `m_axi_rlast_i == (axr_beat_cnt_q == axr_len_c)` in `w4_cluster_top.sv`; separated slave `SLVERR`/`DECERR` (`CSR 9'h010` `+0x080`) from protocol `RID`/`BID`/`RLAST` (`CSR 9'h011` `+0x088`); forced L2 error response on protocol faults. | Formal `prove` + `cover` PASS; live SBA CSR readback confirmed `slv_csr=0x00010001` vs `proto_csr=0x0007000200010001` on BOTH **4:4** and **4:2**. |
| **P1-CORE-03b** | Standalone AXI4 bridge ignored `EXOKAY` vs `OKAY` on exclusive writes (`AWLOCK=1`) | Propagated `wr_rsp_exfail_q` in `w4_chimera_mpu_axi4_bridge.sv`: `EXOKAY` -> `rdata=0, fault=0`; `OKAY` on `AWLOCK=1` -> `rdata=1, fault=0` (contention fail != bus error); `SLVERR`/`DECERR`/bad-`BID` -> `rdata=0, fault=1`. Also aligned `f_dm_cache_match_o`/`f_wr_cache_match_o` to `<= CACHEABLE_END`. | `formal/w26_cluster_axi4_excl.sby` **PASS (k-induction)** + 5/5 covers + `mutant_ignore_excl` **FAIL (expected)**; `verify/axi4_bridge.sby` 4/4 PASS; `make sim-axi4` **7/7 PASS** (`AXI4_excl_okay_exokay_err`: `exok=1 ok_fail=1 slverr=1 decerr=1 traps=2 proto_err=0`). |
| **P1-VER-01** | Post-build source hashing race in `scripts/run_w26_moxor_cluster.py` | Added `snapshot_source_hashes()` before Verilator invocation and `verify_build_provenance()` post-build verification against `Vw4_cluster_top__verFiles.dat`, failing cleanly with `RuntimeError` on mid-build drift. | `pre_build_hash_verified: true` in both `4x4.json` and `4x2.json`; direct drift injection unit test raised `Provenance error: mid-build source drift detected`. |

---

## 2. RTL & Verification Implementation Details

### 2.1 Option 1 Committed-Offer Drain Contract (`products/w4_chimera_mpu/cluster/w4_cluster_top.sv`)
- Replaced combinatorial `!cluster_bus_clamp_c` gating of `m_axi_awvalid_o`/`m_axi_wvalid_o` with:
  - `axw_allow_offer_c = axw_offered_q || !cluster_bus_clamp_c` (guarded by negative-control mutant `` `ifdef W26_MUTANT_WITHDRAW_OFFERED_VALID ``).
  - Once `axw_offered_q` latches on the first cycle an external `AW` or `W` channel is offered, a subsequent sticky sentinel clamp never withdraws `AWVALID`/`WVALID` or alters AXI payload (AMBA AXI4 A3.2.1). The in-flight transaction completes its external handshake and drains its genuine slave `B` response without fabricating `B` or duplicating writes.
  - All unoffered NC, SBA, and L2 writes (including newly arriving writes while clamped) remain blocked from external AXI (`AW=0, W=0, B=0`).
- Added `AXW_L2_ABORT = 2'd3` to `axi_wr_state_e`: when `cluster_bus_clamp_c` is active before an L2 writeback is offered (`l2_axi_abort_c` or `axw_l2_clamp_found_c`), `ff_axi_wr` drains the bank's 8-beat internal `AW`/`W` handshake without asserting external `m_axi_awvalid_o`/`m_axi_wvalid_o`, then returns internal `l2_axi_bresp = 2'b10` (`SLVERR`) so the L2 bank quarantines the line cleanly without deadlocking CMO or Channel A.
- `rtl/core/mosaic_coh_sentinel.sv` required no modification: keeping the drain boundary cleanly inside `w4_cluster_top.sv` preserves sticky sentinel semantics and keeps the A/B `HISTORICAL` file diff exact.

### 2.2 AXI Response Hygiene (`P1-L2-05`, `products/w4_chimera_mpu/cluster/w4_cluster_top.sv`)
- Removed `m_axi_rid_i` and `m_axi_bid_i` from `unused_axi_ids`.
- Added expected-ID derivation (`axr_exp_id_c`, `axw_exp_id_c`) and read beat counter (`axr_beat_cnt_q`) across L2 (`0..NUM_BANKS-1`), NC (`4'hE`), SBA (`4'hF`), and VirtIO DMA (`4'hD`).
- Classified errors distinctly:
  - **Normal slave errors**: `m_axi_rresp_i != 2'b00` (`axi_slv_rerr_cnt_q`) and `m_axi_bresp_i != 2'b00` (`axi_slv_berr_cnt_q`) exposed at Cluster CSR `9'h010` (`+0x080`, `AXI_SLV_ERR_CNT`).
  - **Protocol errors**: unexpected `RID` (`axr_rid_err_c`), unexpected `BID` (`axw_bid_err_c`), and missing/premature `RLAST` (`axr_rlast_err_c`, enforcing `m_axi_rlast_i == 1'b1` on single-beat NC/SBA/DMA reads and exact `axr_beat_cnt_q == axr_len_c` on 8-beat L2 refills) counted in `axi_proto_{rid,bid,rlast}_err_cnt_q` with sticky flags at Cluster CSR `9'h011` (`+0x088`, `AXI_PROTO_ERR_CNT`).
  - L2 `rresp`/`bresp` are forced to `2'b10` (`SLVERR`) whenever `axr_rid_err_c || axr_rlast_err_c` or `axw_bid_err_c` triggers so L2 banks never install misrouted data or drop dirty-line quarantine.

### 2.3 Standalone AXI4 Bridge Exclusive Write Semantics (`P1-CORE-03b`, `products/w4_chimera_mpu/bus/w4_chimera_mpu_axi4_bridge.sv`)
- In `WR_WAIT`, separated bus errors (`b_bus_err_v = SLVERR || DECERR || bad BID`) from AMBA AXI4 A7.2.4 exclusive write contention failure:
  - `wr_rsp_exfail_q <= wr_amo_q && !b_bus_err_v && (m_axi_bresp_i == AXI_RESP_OKAY) && (m_axi_bresp_i != AXI_RESP_EXOKAY)` (with negative-control hook `` `ifdef W4_AXI4_MUTANT_IGNORE_EXCL_OKAY ``).
- In `WR_RSP`, `dmem_rsp_rdata_o` drives `wr_rsp_exfail_q ? 64'd1 : 64'd0` while `dmem_rsp_fault_o` drives `wr_rsp_fault_q`:
  - `EXOKAY` -> `rdata = 0`, `fault = 0` (exclusive write succeeded)
  - `OKAY` (on `AWLOCK=1`) -> `rdata = 1`, `fault = 0` (exclusive contention fail; memory unmodified; NOT a bus error)
  - `SLVERR` / `DECERR` / bad `BID` -> `rdata = 0`, `fault = 1` (precise Store/AMO Access Fault trap `mcause=7`)
- Extended `products/w4_chimera_mpu/verify/tb_w4_axi4.cpp` with a real AXI4 exclusive monitor and Subtest 5 (`AXI4_excl_okay_exokay_err`) verifying all three response classes plus LR/SC snoop contention fail and uncontended win.

### 2.4 Pre-Build Source Hash Provenance (`P1-VER-01`, `scripts/run_w26_moxor_cluster.py`)
- Added `snapshot_source_hashes()` (invoked immediately after SKU generation and strictly BEFORE Verilator runs) and `verify_build_provenance()` (invoked after Verilator produces `Vw4_cluster_top__verFiles.dat`).
- Every elaborated RTL/header/lint/TB/runner file must exist in the pre-build snapshot and retain an identical SHA-256 post-build; any mid-build modification aborts cleanly with `RuntimeError("Provenance error: mid-build source drift detected ...")`. Reports record `"pre_build_hash_verified": true`.

---

## 3. Quantitative Verification Evidence

### 3.1 Two-Geometry A/B Cluster NC/IO + Clamp-Flight + C1-C8 Matrix (`scripts/run_w26_nc_io.py`)

Command:
```bash
CCACHE_DIR="$PWD/build/.ccache" OMP_NUM_THREADS=1 python3 -B scripts/run_w26_nc_io.py --jobs 2 --parallel 1
```
Exit code: **`0`**, `open: []`, `pre_build_hash_verified: true` on both 4:4 and 4:2.

| Suite | Before 4:4 (`64980d82`) | After 4:4 (Track 2A) | Before 4:2 (`64980d82`) | After 4:2 (Track 2A) |
| :--- | :--- | :--- | :--- | :--- |
| `--clamp-flight` (`held`, `after_aw`, `after_w` × `{NC, SBA}`) | `0/6` (`rc=1`) | **`6/6` (`rc=0`, `drop_aw=0, drop_w=0, proto=0`)** | `0/6` (`rc=1`) | **`6/6` (`rc=0`, `drop_aw=0, drop_w=0, proto=0`)** |
| `--clamp-local` | `11/18` (`rc=1`) | **`18/18` (`rc=0`)** | `11/18` (`rc=1`) | **`18/18` (`rc=0`)** |
| `--clamp-dirty` (dirty NC/SBA) | `1/2` (`rc=1`) | **`2/2` (`rc=0`)** | `1/2` (`rc=1`) | **`2/2` (`rc=0`)** |
| `--nc-lanes` (60 rows, 176 in/out) | `ar_bad=112, aw_bad=56` (`rc=1`) | **`ar_bad=0, aw_bad=0, proto=0` (`rc=0`)** | `ar_bad=112, aw_bad=56` (`rc=1`) | **`ar_bad=0, aw_bad=0, proto=0` (`rc=0`)** |
| `--nc-misaligned` | `in=112` (`rc=1`) | **`in=0` (`rc=0`)** | `in=112` (`rc=1`) | **`in=0` (`rc=0`)** |
| `--pbmt-width` (T9) | `7/9` (`rc=1`) | **`9/9` (`rc=0`)** | `7/9` (`rc=1`) | **`9/9` (`rc=0`)** |
| `--t4-t11` | `31/33` (`rc=1`) | **`33/33` (`rc=0`)** | `31/33` (`rc=1`) | **`33/33` (`rc=0`)** |
| `C8` (second-dirty clamped) | `48/48` (`rc=0`) | **`48/48` (`rc=0`, `c8_matched=True`)** | `48/48` (`rc=0`) | **`48/48` (`rc=0`, `c8_matched=True`)** |
| `C1-C8` full MoXOR-L2 cluster audit | `275/275` (`rc=0`) | **`275/275` (`rc=0`)** | `275/275` (`rc=0`) | **`275/275` (`rc=0`)** |

### 3.2 Formal Verification Matrix (4 SBY Suites, 20/20 Tasks Matched Expected)

| Suite | Task | Engine / Mode | Expected | Observed | Notes |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `formal/w26_nc_axi.sby` | `prove` | `smtbmc` k-induction | PASS | **PASS** | Unconditional AW/W stability, exact completion, RID/BID/RLAST checks |
| `formal/w26_nc_axi.sby` | `cover` | `smtbmc` cover | PASS | **PASS (77)** | All NC/SBA/L2 and error-hygiene cover points reached |
| `formal/w26_nc_axi.sby` | `lanes` | `smtbmc` k-induction | PASS | **PASS** | Byte-lane / strobe / size alignment |
| `formal/w26_nc_axi.sby` | `flight` | `smtbmc` k-induction | PASS | **PASS** | **Upgraded from `expect fail` -> genuine positive k-induction proof** |
| `formal/w26_nc_axi.sby` | `flight_cover` | `smtbmc` cover | PASS | **PASS (7)** | `held`, `after_aw`, `after_w`, L2 burst, `nc_axi_abort_c`, `AXW_L2_ABORT`, recovery |
| `formal/w26_nc_axi.sby` | `flight_mutant` | `smtbmc` bmc (neg-ctrl) | FAIL | **FAIL** | Caught `W26_MUTANT_WITHDRAW_OFFERED_VALID` on `aw_owed`, `l2_w_owed` |
| `formal/w26_nc_axi.sby` | `old_read` / `old_write` / `bridge_old` | `smtbmc` bmc (neg-ctrl) | FAIL | **FAIL (3/3)** | Historical regressions caught as expected |
| `formal/w26_nc_axi.sby` | `bridge` / `bridge_cover` | `smtbmc` k-ind / cover | PASS | **PASS (2/2)** | AWS/CL bridge proved + 4/4 covers |
| `formal/w26_cluster_quarantine.sby` | `prove` / `cover` | `smtbmc` k-ind / cover | PASS | **PASS (2/2)** | Live 2-bank `mosaic_l2_coh_dir` + `mosaic_l2_bank`: 2-line escalation, healthy peer bank zero collateral kills, concurrent NC+SBA verdicts, 4/4 covers |
| `formal/w26_cluster_axi4_excl.sby` | `prove` / `cover` | `smtbmc` k-ind / cover | PASS | **PASS (2/2)** | `EXOKAY` vs `OKAY` vs `SLVERR`/`DECERR`/bad-`BID`, 5/5 covers |
| `formal/w26_cluster_axi4_excl.sby` | `mutant_ignore_excl` | `smtbmc` bmc (neg-ctrl) | FAIL | **FAIL** | Caught `W4_AXI4_MUTANT_IGNORE_EXCL_OKAY` on `excl_fail_okay` |
| `products/w4_chimera_mpu/verify/axi4_bridge.sby` | `bmc` / `prove` / `cover` / `mutant_drop_valid` | `smtbmc` | 3 PASS / 1 FAIL | **3 PASS / 1 FAIL** | Zero regression on existing standalone AXI4 bridge proofs |

### 3.3 Directed Live 2C/2B Cluster Closure Suite (`sim/tb/tb_w26_nc_cluster_closure.cpp`)

Compiled cleanly with `-Wall -Werror` and linked against both `after/4x4` and `after/4x2` `Vw4_cluster_top__ALL.a`:
- **4:4 geometry**: **`30 passed, 0 failed`**
- **4:2 geometry**: **`30 passed, 0 failed`**
- Coverage highlights:
  - **Suite 1 (P0 Ext — L2 Multi-Beat Burst Clamp)**: 18/18 per geometry (`before_offer`, `aw_held`, `w0..w6`, `w7_wlast`, `wait_b`, `wait_b_err` same-bank + `before_offer`, `aw_held`, `w3`, `w7_wlast`, `wait_b`, `wait_b_err` cross-bank). `before_offer`: `x_aw=0, x_w=0, x_b=0`; all post-offer phases: `x_aw=1, x_w=8, x_b=1`; all 36 cases: `y_deny=8, y_aw=0, y_ar=0, drop_aw=0, drop_w=0, proto=0`, exact `mcause=5` at `y_load_pc`, zero stale `OLD`.
  - **Suite 2 (P1-L2-03a/b/c)**: `b0_all=1, b1_any=0, m1=0x202, z_ar=0, sba_z_err=2, sba_h_err=0, sba_h_ok=1, ok=1` on both 4:4 and 4:2.
  - **Suite 3 (P1-L2-03d Mid-`wait-R`)**:
    - `src=NC`: `p1=1, pre_esc=0, ar=1, esc=1, fault_ok=1, proto=0, ok=1` (pure `sentinel_en=0` 2-line `DECERR` via live `ext_snoop_inv_valid_i`).
    - `src=SBA`: `p1=1, pre_esc=0, ar=1, esc=1, busy=0, err=2, proto=0, ok=1` (live clamped dirty-Put `a_clamp_fail_c` via `cbo.flush`).
  - **Suite 4 (P1-L2-03e/f & P1-L2-05)**: `slv_csr=0x00010001`, `proto_csr=0x0007000200010001`, `stall_ok=1` (10–14 cycle finite stalls on all 5 AXI channels), `proto_err=0`.

### 3.4 Standalone AXI4 Bridge Regression (`products/w4_chimera_mpu/verify/tb_w4_axi4.cpp`)

Command:
```bash
CCACHE_DIR="$PWD/build/.ccache" OMP_NUM_THREADS=1 make -C products/w4_chimera_mpu BUILD_JOBS=2 sim-axi4
```
Result: **`ALL 7 product regression subtests PASSED (SKU=W4_STD)`**, including:
- `PASS [AXI4_excl_okay_exokay_err]: cycles=898 exok=1 ok_fail=1 slverr=1 decerr=1 traps=2 proto_err=0`
- Verilator `-Wall` lint on `products/w4_chimera_mpu/bus/w4_chimera_mpu_axi4_bridge.sv`: **0 warnings, 0 errors**.

---

## 4. Residual Boundaries & Non-Goals

1. **Core-side AMO retry policy for `AWLOCK=1` `OKAY` contention fail**: Track 2A owns only `w4_chimera_mpu_axi4_bridge.sv` and `tb_w4_axi4.cpp` (not `mosaic_core.sv` or `mosaic_amo_unit.sv`). The bridge now cleanly distinguishes `EXOKAY` (`rdata=0, fault=0`), `OKAY` (`rdata=1, fault=0`, non-faulting exclusive fail), and `SLVERR`/`DECERR` (`rdata=0, fault=1`, precise trap); any future core-side hardware retry loop for contended AMOs on standalone AXI4 would consume `dmem_rsp_rdata[0]` without changing the bridge contract.
2. **Formal quarantine harness observation ports**: `rtl/core/mosaic_l2_bank.sv` and `rtl/core/mosaic_l2_coh_dir.sv` only add read-only ports guarded strictly under `` `ifdef FORMAL_QUARANTINE_OBS ``; synthesis and simulation RTL behavior of both modules is bit-for-bit unchanged.
3. **Documentation hygiene**: `python3 tools/check_docs.py` passed (`PASS plan document check`, `git_whitespace: PASS`).
