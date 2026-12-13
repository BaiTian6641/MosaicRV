# Wave 27 Phase 27.2 Track 27.2B Closure Report

- **Track:** Wave 27 Phase 27.2 Track 27.2B — Unified Phase 27.1 Cross-Compatibility Gate + Standalone W4 Write-Drain Root-Cause Decomposition & Toggled Conflict-Aware Arbitration / `mosaic_wcb.sv` Core Integration
- **Owner:** `w27-w4-drain-wcb-neon`
- **Branch:** `w27-track-272b` (based on `774d8acd`, unified Phase 27.1A + 27.1B)
- **Status:** **PASS** — Prerequisite Cross-Check (4/4), Exact Timed-Window `(a)–(f)` Store-Drain Decomposition (21/21 100% conservation), Two Independently Toggled A/B Candidates (`W27_CONFLICT_ST_ARB_EN` & `W27_CORE_WCB_EN`), 84-Run 4-Way A/B Matrix, Formal Proofs (14/14 SBY tasks), Adversarial TB (21/21), and All Regressions / Lint / Synthesis Gates Passed
- **Default Toggle Promotion Verdict:** Both `W27_CONFLICT_ST_ARB_EN = 1'b0` and `W27_CORE_WCB_EN = 1'b0` kept default-off (default urgent store-drain threshold strictly preserved at `18 = (CORE_SQ_N * 3) / 4`); `W27_CORE_WCB_EN=1` delivers **`+6.96% / +8.25% / +9.62%`** canonical 5-workload geomean speedup (**`+9.19% / +11.47% / +12.73%`** across all 7 workloads) with **`-17.92%` Dhrystone**, **`-11.16%..-17.67%` `general_stress`**, **`-24.79%..-31.97%` `w27_stream_write_burst`**, **`-1.43%..-6.26%` CoreMark**, and `0` LQ violations / `0` replays, held at default `0` strictly for a `+1..+2c` load p99 delta on `dhrystone` & `w27_ldst_mix_tail` under 1RW L1D bank physics (recommended for Phase 27.3 / Wave 28 default-on promotion).
- **Machine-readable companion:** `results/reports/w27_closure/phase27_2b_drain_wcb_report.json`

---

## 1. File Ownership & Change Inventory

All changes are strictly confined to the Track 27.2B exclusive file allow-list:

### Modified RTL (2 files)
- `rtl/core/mosaic_wcb.sv` — Added backward-compatible default-`'0` second younger-load STLF snoop port (`ld_snoop2_*`) for W4 dual-issue non-blocking loads (`nb_ld0` + `nb_ld1`) and exported lightweight line-tag/urgency telemetry (`wcb_line_valid_o`, `wcb_line_tag_flat_o`, `wcb_drain_urgent_o`). Zero behavioral change when `ld_snoop2_valid_i == 0`.
- `rtl/core/mosaic_core.sv` — Added independently toggled parameters `W27_CONFLICT_ST_ARB_EN` (default `1'b0`, macro-overridable via `W27_CONFLICT_ST_ARB_EN_OVERRIDE`) and `W27_CORE_WCB_EN` (default `1'b0`, macro-overridable via `W27_CORE_WCB_EN_OVERRIDE`); preserved default urgent store-drain threshold at `18` (`(CORE_SQ_N * 3) / 4`) and anti-starvation threshold at `8` cycles; implemented Candidate A (scoped non-near-head secondary `nb_ld1` bank-conflict relaxation) and Candidate B (full `mosaic_wcb` integration between `st_fifo` and L1D Port 0 `CORE_DC_ID_WCB=7`, dual-port byte-exact STLF, strict ordering/MMIO/PBMT/AMO/LR-SC/fence/Ztso drain barriers, 2-stage WCB-first external snoop & `snoop_all` coherence flush, store-burst-gated Port-1 WCB prefetch, and non-cacheable speculative load serialize guard under `CORE_WCB_ACT_EN`).

### New Formal, Verification, Profiling & Report Files (7 files)
- `formal/w27_272b_wcb_core.sv` & `formal/w27_272b_wcb_core.sby` — Core-integration SVA proof of WCB enqueue eligibility, strict-store/fence/AMO/PBMT/MMIO barrier drain, in-flight WCB beat ordering, and 2-stage external snoop / `snoop_all` coherence (plus 2 killed mutants).
- `sim/tb/tb_w27_272b_profile.cpp` — Exact `mcycle`-edge timed-window store-drain `(a)–(f)` decomposition, WCB-4 shadow locality, orthogonal TMA PMU, and per-load tail-latency (`mean/p50/p90/p99/max`, LQ violations, ROB-head replays) harness across all 5 canonical workloads + 2 new custom stress kernels (`w27_stream_write_burst`, `w27_ldst_mix_tail`) and arbitrary DMEM latencies.
- `sim/tb/tb_w27_272b_drain_wcb.cpp` — Targeted adversarial W4 RTL testbench (`T1..T7` × `{18, 40, 80}` cyc = 21 checks): byte/half/word/dword STLF, partial-hazard drain, overwrite coalescing, 6-line eviction, 8B-crossing misaligned loads/stores, AMO / LR-SC / Zalasr `sd.rl`/`ld.aq` / `fence.i` SMC, MMIO exact-once non-coalesced, Sv39 PBMT `NC`/`IO` non-coalesced & ordered, same-cycle `ext_snoop` + `snoop_all` collision on live WCB, and dynamic `Ztso 0->1->0` drain/replay.
- `scripts/run_w27_w4_drain_wcb.py` — Reproducible sharded 4-way A/B matrix orchestrator (`--configs`, `--latencies`, `--benches`, `--prep-only`, parallel Verilator builds & sim workers).
- `results/reports/w27_closure/phase27_2b_drain_wcb_report.md` & `results/reports/w27_closure/phase27_2b_drain_wcb_report.json` — This closure report and its machine-readable companion.

---

## 2. Deliverable 0 — Unified Phase 27.1 Cross-Compatibility Gate (`774d8acd`)

Before modifying any RTL, Verilator `-Wall` lint was executed cleanly on base commit `774d8acd` (unified Phase 27.1A + 27.1B) across all four product top modules to confirm zero merge or interface regressions:

| Target Top | SKU / Profile | Verilator `-Wall` Warnings | Result |
| :--- | :--- | :---: | :---: |
| `w2_chimera_mcu_top` | `W2_CHIMERA_MCU` | `0` | **PASS** |
| `w4_chimera_mpu_top` | `W4_STD_PROD` | `0` | **PASS** |
| `w4_pod_top` | `W4_STD_PROD` | `0` | **PASS** |
| `w8_pod_top` | `W8_POD_F2` | `0` | **PASS** |

---

## 3. Deliverable 1 — Exact Timed-Window Store-Drain Root-Cause Decomposition (`A0_B0`)

### 3.1 Strictly Mutually Exclusive Cause Partition `(a)–(f)`

On every cycle within the exact `mcycle`-edge timed window (`sim/tb/mosaic_timed_window.hpp`) where the store queue is non-empty (`sq_nonempty_cyc`), the cycle is classified into **either** a committed store pop (`st_pop_cyc`) **or** exactly one of six mutually exclusive stall causes summing to `st_stall_total_cyc` (**100% conservation verified across all 21 baseline runs: `a + b + c + d + e + f == st_stall_total_cyc` and `st_pop + st_stall_total == sq_nonempty_cyc`**):

- **(a) Translation / TLB / PMP wait:** Store at ROB head blocked waiting on DTLB/PTW translation or PMP check (`st_lane0_blocks_c`).
- **(b) Address / data readiness wait:** Store at SQ head lacks resolved address or store data.
- **(c) Waiting for ROB commit:** Store at SQ head is address+data ready but not yet retired (`st_fifo_cnt_q == 0`).
- **(d) L1D bank conflict / R-W port contention & hit pipeline bubble:** Committed store ready in `st_fifo`, blocked by 1-cycle L1D store-hit turnaround (`d_hit_1cyc_bubble`), S0/S1/SWB pipeline busy (`d_st_req_s0s1_swb`), serializer/pool busy (`d_ser_or_pool_busy`), or completion handshake (`d_st_done_wait`).
- **(e) L1D store-miss / MSHR wait / outer DMEM backpressure:** Committed store stalled waiting on an in-flight L1D store miss / MSHR refill (`e_st_wait_miss_mshr`) or blocked at L1D request acceptance by MSHR/WBB/external-mem backpressure (`e_st_req_mshr_wbb_inst`).
- **(f) Arbitration preemption (`lq_prio_over_sq_c`):** Non-urgent committed store preempted by a demand load: primary non-blocking same-bank load (`f_preempt_nb0_same_bank`), endpoint load (`f_preempt_ep_ld0`), or secondary same-bank load (`f_preempt_nb1_only`).

### 3.2 Exact Timed-Window Decomposition Table (Baseline `A0_B0`, Latencies `{18, 40, 80}` cyc)

Note: On `general_stress_rv64gcv @18c`, `tb_w27_271b_pmu_window` (back-to-back single-DUT harness) reproduces bit-exact `phys_sq=89,176`, `phys_stf=75,736`, `cmt_st=83,242`; in isolated cold-DUT `tb_w27_272b_profile`, `timed_cycles=268,129`, `phys_sq=89,176`, and `phys_stf=75,736` are identical while `cmt_st=83,230` (`-12c` shifted to `cmt_oth=60,812` due to zero-initialized `lq_tx_pa_c` on idle cycles where `lq_tx_valid==0`).

| Workload | Lat | Timed Cyc | `phys_sq` / `phys_stf` | `sq_ne` / `st_pop` / `stall` | (a) Xlate | (b) Addr/Data | (c) ROB Cmt | (d) L1D Port/Hit | **(e) L1D Miss/MSHR** | **(f) Arb Preempt (`nb0`/`nb1`)** | `urg18` / `stv8` | WCB-4 Shadow Line / Word Hit |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| `general_stress_rv64gcv` | 18c | 268,129 | 89,176 / 75,736 | 154,313 / 21,037 / 133,276 | 0 (0.0%) | 10,655 (8.0%) | 7,127 (5.3%) | 15,077 (11.3%) | **97,918 (73.5%)** | 2,499 (1.9%; `2,469`/`30`) | 98,608 / 0 | **71.1%** / 28.7% |
| `general_stress_rv64gcv` | 40c | 340,896 | 139,192 / 127,731 | 216,966 / 21,037 / 195,929 | 0 (0.0%) | 10,628 (5.4%) | 6,912 (3.5%) | 16,307 (8.3%) | **158,738 (81.0%)** | 3,344 (1.7%; `3,316`/`28`) | 147,607 / 0 | **71.1%** / 28.7% |
| `general_stress_rv64gcv` | 80c | 476,055 | 233,574 / 221,975 | 331,512 / 21,037 / 310,475 | 0 (0.0%) | 10,544 (3.4%) | 6,707 (2.2%) | 16,476 (5.3%) | **273,335 (88.0%)** | 3,413 (1.1%; `3,383`/`30`) | 243,008 / 0 | **71.1%** / 28.7% |
| `w27_stream_write_burst` | 18c | 146,990 | 81,050 / 50,508 | 113,046 / 28,675 / 84,371 | 0 (0.0%) | 0 (0.0%) | 4 (0.0%) | 28,671 (34.0%) | **55,696 (66.0%)** | 0 (0.0%; `0`/`0`) | 112,937 / 0 | **93.5%** / 48.1% |
| `w27_stream_write_burst` | 40c | 190,594 | 120,562 / 90,018 | 152,555 / 28,675 / 123,880 | 0 (0.0%) | 0 (0.0%) | 4 (0.0%) | 28,673 (23.1%) | **95,203 (76.8%)** | 0 (0.0%; `0`/`0`) | 152,449 / 0 | **93.5%** / 48.1% |
| `w27_stream_write_burst` | 80c | 274,471 | 192,402 / 161,858 | 224,395 / 28,675 / 195,720 | 0 (0.0%) | 0 (0.0%) | 4 (0.0%) | 28,673 (14.7%) | **167,043 (85.3%)** | 0 (0.0%; `0`/`0`) | 224,289 / 0 | **93.5%** / 48.1% |
| `dhrystone_rva23` | 18c | 46,411 | 5,957 / 0 | 46,177 / 15,403 / 30,774 | 0 (0.0%) | 1,033 (3.4%) | 942 (3.1%) | 12,028 (39.1%) | **5,514 (17.9%)** | 11,257 (36.6%; `11,099`/`158`) | 6,120 / 998 | **83.1%** / 99.8% |
| `dhrystone_rva23` | 40c | 46,284 | 5,894 / 0 | 46,128 / 15,408 / 30,720 | 0 (0.0%) | 983 (3.2%) | 930 (3.0%) | 12,054 (39.2%) | **5,510 (17.9%)** | 11,243 (36.6%; `11,079`/`164`) | 6,033 / 999 | **83.1%** / 99.8% |
| `dhrystone_rva23` | 80c | 46,366 | 5,867 / 0 | 46,254 / 15,417 / 30,837 | 0 (0.0%) | 1,094 (3.5%) | 959 (3.1%) | 12,074 (39.1%) | **5,520 (17.9%)** | 11,190 (36.3%; `11,024`/`166`) | 5,965 / 998 | **83.1%** / 99.8% |
| `coremark_perf_rva23` | 18c | 132,756 | 809 / 0 | 75,257 / 16,941 / 58,316 | 0 (0.0%) | 20,730 (35.5%) | 25,864 (44.4%) | 2,827 (4.8%) | **1,316 (2.3%)** | 7,579 (13.0%; `7,206`/`294`) | 949 / 16 | **78.6%** / 91.5% |
| `coremark_perf_rva23` | 40c | 135,506 | 833 / 18 | 76,106 / 16,941 / 59,165 | 0 (0.0%) | 20,945 (35.4%) | 26,254 (44.4%) | 2,808 (4.8%) | **1,718 (2.9%)** | 7,440 (12.6%; `7,085`/`303`) | 995 / 13 | **78.6%** / 91.5% |
| `coremark_perf_rva23` | 80c | 140,007 | 917 / 70 | 77,511 / 16,941 / 60,570 | 0 (0.0%) | 21,011 (34.7%) | 26,677 (44.0%) | 2,799 (4.6%) | **2,614 (4.3%)** | 7,469 (12.3%; `7,076`/`302`) | 1,109 / 15 | **78.6%** / 91.5% |
| `w27_ldst_mix_tail` | 18c | 47,140 | 0 / 0 | 34,561 / 11,272 / 23,289 | 0 (0.0%) | 7 (0.0%) | 11,479 (49.3%) | 9,686 (41.6%) | **1,142 (4.9%)** | 975 (4.2%; `975`/`0`) | 0 / 0 | **86.4%** / 18.2% |
| `w27_ldst_mix_tail` | 40c | 47,140 | 0 / 0 | 34,582 / 11,272 / 23,310 | 0 (0.0%) | 7 (0.0%) | 11,479 (49.2%) | 9,686 (41.5%) | **1,164 (5.0%)** | 974 (4.2%; `974`/`0`) | 0 / 0 | **86.4%** / 18.2% |
| `w27_ldst_mix_tail` | 80c | 47,140 | 0 / 0 | 34,620 / 11,272 / 23,348 | 0 (0.0%) | 7 (0.0%) | 11,476 (49.1%) | 9,687 (41.5%) | **1,204 (5.2%)** | 974 (4.2%; `974`/`0`) | 0 / 0 | **86.4%** / 18.2% |
| `ilp4_matvec_rva23` | 18c | 15,068 | 0 / 0 | 6,142 / 215 / 5,927 | 0 (0.0%) | 3,506 (59.1%) | 1,746 (29.5%) | 10 (0.2%) | **5 (0.1%)** | 660 (11.1%; `640`/`20`) | 0 / 66 | **82.3%** / 0.0% |
| `ilp4_matvec_rva23` | 40c | 14,988 | 0 / 0 | 6,206 / 215 / 5,991 | 0 (0.0%) | 3,562 (59.5%) | 1,745 (29.1%) | 11 (0.2%) | **27 (0.5%)** | 646 (10.8%; `638`/`8`) | 0 / 65 | **82.3%** / 0.0% |
| `ilp4_matvec_rva23` | 80c | 15,050 | 0 / 0 | 6,327 / 215 / 6,112 | 0 (0.0%) | 3,586 (58.7%) | 1,755 (28.7%) | 14 (0.2%) | **67 (1.1%)** | 690 (11.3%; `674`/`16`) | 0 / 66 | **82.3%** / 0.0% |
| `fp_vec_bench_rv64gcv` | 18c | 23,320 | 0 / 0 | 6,771 / 142 / 6,629 | 0 (0.0%) | 6,371 (96.1%) | 244 (3.7%) | 13 (0.2%) | **0 (0.0%)** | 1 (0.0%; `0`/`1`) | 0 / 0 | **85.2%** / 49.3% |
| `fp_vec_bench_rv64gcv` | 40c | 24,374 | 0 / 0 | 6,770 / 142 / 6,628 | 0 (0.0%) | 6,370 (96.1%) | 244 (3.7%) | 13 (0.2%) | **0 (0.0%)** | 1 (0.0%; `0`/`1`) | 0 / 0 | **85.2%** / 49.3% |
| `fp_vec_bench_rv64gcv` | 80c | 26,687 | 0 / 0 | 6,775 / 149 / 6,626 | 0 (0.0%) | 6,358 (96.0%) | 246 (3.7%) | 21 (0.3%) | **0 (0.0%)** | 1 (0.0%; `0`/`1`) | 2 / 0 | **81.2%** / 51.0% |

### 3.3 Key Root-Cause Findings

1. **`general_stress_rv64gcv` and `w27_stream_write_burst` are overwhelmingly L1D store-miss / MSHR-bound — NOT arbitration-bound:**
   - On `general_stress_rv64gcv`, **Cause `(e)` accounts for `73.5%` of all store-drain stalls at 18c (`97,918 / 133,276`), `81.0%` at 40c (`158,738 / 195,929`), and `88.0%` at 80c (`273,335 / 310,475`)**! Conditioned on `phys_sq_full` (`89,176` cycles @18c), `80,079` cycles (`89.8%`) are Cause `(e)`, `8,507` are `st_pop`, and only `590` (`0.66%`) are Cause `(f)`. Conditioned on `phys_st_fifo_full` (`75,736` cycles @18c), `73,389` (`96.9%`) are `e_st_wait_miss_mshr` and `0` (`0.0%`) are Cause `(f)` because `sq_drain_urgent_c` (`st_fifo >= 18`) is already asserted for `98,608` cycles.
   - On `w27_stream_write_burst`, **Cause `(e)` is `66.0%` @18c, `76.9%` @40c, and `85.3%` @80c**, with the remainder (`34.0%..14.7%`) being Cause `(d)` 1-cycle store-hit turnaround bubbles (`28,671` cycles) and **`0` cycles (`0.0%`) of Cause `(f)`**.
2. **Why Wave 26 naive urgent threshold `18 -> 12` regressed Dhrystone by `+10.38%` (`+4,816c`) — and why WCB coalescing wins massively:**
   - On `dhrystone_rva23 @18c`, `st_fifo` never saturates (`phys_stf = 0`), while `39.1%` (`12,026c`) of store-drain stalls are Cause `(d)` 1-cycle store-hit turnaround and `36.6%` (`11,257c`: `f_nb0 = 11,099c`, `f_nb1 = 158c`) are Cause `(f)` demand-load preemptions. Lowering the urgent threshold from `18 -> 12` preempts those `nb_ld0` loads feeding Dhrystone's tight string/struct copy loops.
   - Simultaneously, a 4-entry 64B WCB shadow tracker shows **`83.1%` line-hit / `99.9%` word-hit locality on Dhrystone**, **`71.1%` line-hit on `general_stress`**, **`78.6%` on CoreMark**, and **`93.5%` on `w27_stream_write_burst`** — proving that absorbing committed normal stores into a 4-entry write-combining buffer (`mosaic_wcb.sv`) eliminates both `(d)` per-store L1D Port-0 bubbles and `(f)` store-vs-load Port-0 conflicts while coalescing repeated misses into single line drains!
3. **Mandatory Guardrail Preserved:** Default `sq_drain_urgent_c` remains strictly at `(CORE_SQ_N * 3) / 4 = 18` (`rtl/core/mosaic_core.sv:23548`) with 8-cycle anti-starvation (`sq_drain_starve_q >= 4'd8`).

---

## 4. Deliverable 2 — Independently Toggled A/B Candidates & Honest Evaluation

### 4.1 Candidate A (`W27_CONFLICT_ST_ARB_EN`, default `1'b0`)
- **Design:** Keeps the urgent threshold strictly at `18` and preserves primary `nb_ld0` priority untouched; relaxes same-bank preemption ONLY for non-near-head (`(rob_idx - rob_head) >= 4`) secondary `nb_ld1` loads when `st_fifo_cnt_q >= 8` (or `sq_high_press_c && st_fifo_cnt_q >= 4`), and correspondingly relaxes non-near-head `nb_ld1` WCB yield when `wcb_cnt >= 3` under `A1_B1`.
- **Empirical Outcome (`A1_B0` vs `A0_B0`):**
  - **`general_stress_rv64gcv` & `w27_stream_write_burst`:** **`+0` cycles (`0.00%`)** across all three latencies `{18, 40, 80}` cyc (confirming Section 3.3: `sq_drain_urgent_c` is already asserted during store saturation and Cause `(e)` L1D store misses dominate).
  - **`dhrystone_rva23`:** Regresses **`+2,381c (+5.13%)` @18c**, **`+2,492c (+5.38%)` @40c**, and **`+2,516c (+5.43%)` @80c**! Even delaying just `69` cycles of non-near-head `nb_ld1` (`f_nb1: 158 -> 89`) in Dhrystone's tight copy loops delays load-dependent store address/data producers (`b_addr_data_wait` jumps `1,033 -> 3,376`, `+2,343c`; `cmt_st` jumps `4,541 -> 6,342`).
  - **Verdict:** **FAILS promotion gate -> keep default `= 1'b0`.** Arbitration-only preemption cannot solve W4's store-miss-dominated drain bottleneck.

### 4.2 Candidate B (`W27_CORE_WCB_EN`, default `1'b0`)
- **Architecture (`rtl/core/mosaic_core.sv` + `rtl/core/mosaic_wcb.sv`):**
  - Instantiates 4-entry 64B `mosaic_wcb` between committed `st_fifo` head and L1D Port 0 (`CORE_DC_ID_WCB = 7`) when `CORE_WCB_ACT_EN` is active.
  - **Deadlock-Free Normal vs Strict Store Split:** Normal cacheable committed stores (`!size[2]`, `!aq`, `!rl`, `!is_device_addr`, `pbmt == 0`, `mosaic_pa_cacheable`, `!ztso_en_c`, `!amo_atomic_valid`) enqueue in 1 cycle into `mosaic_wcb` with same-line coalescing (`wcb_enq_elig_c`). Strict stores (MMIO, `PBMT != 0` `NC`/`IO`, `aq`/`rl`, CBO, `Ztso`) plus `fence`, `fence.i`, AMO, LR/SC, `dcache_flush`, and `sfence.vma`/`hfence` assert `wcb_drain_all_c` and stall issue until `wcb_empty_c && !wcb_dc_inflight_q`.
  - **Dual-Port Exact Byte-Level STLF:** Both `nb_ld0` (`ld_snoop_*`) and `nb_ld1` (`ld_snoop2_*`) query `mosaic_wcb` in parallel; full-byte coverage forwards in 1 cycle without touching L1D, while partial-byte overlap asserts `partial_hazard` (blocking that load and flagging ONLY the single conflicting WCB line urgent for immediate beat drain — never triggering spurious whole-WCB flushes).
  - **2-Stage WCB-First External Coherence (`ext_write_valid` & `loc_snoop_all_i`):** Same-cycle external snoop hitting a live WCB line (`wcb_ext_snoop_hit_c`) or `loc_snoop_all_i` latches `wcb_ext_snoop_pend_q` / `wcb_snoop_all_pend_q`, freezes new WCB enqueues, drains the conflicting/all WCB lines into L1D first (waiting for `!wcb_dc_inflight_q`), and only then forwards the deferred L1D invalidation pulse.
  - **Store-Burst-Gated Port-1 WCB Prefetch (`wcb_pf_want_p1_c`):** Issues speculative L1D Port-1 line prefetches for queued WCB tags only during true store bursts (`wcb_cnt >= 2 && st_fifo_cnt_q >= 4 && wcb_pf_inflight_cnt_q == 0 && dmem_ep_inflight_q <= 16`) to unlock store-miss MLP without wasting Port-1 bandwidth on light store mixes.
  - **CoreMark Wrong-Path Boot-ROM Speculative Bypass Fix:** Investigation of an early `+4.15%` CoreMark @80c regression uncovered that `0x0000_0000..0x0000_0FFF` (`MOSAIC_BOOT_ROM`) is marked `normal=1, cacheable=0`, allowing wrong-path speculative `NULL->next` loads in CoreMark's linked-list traversal to issue uncached 1-beat DMEM reads (`120` beats baseline -> `204` beats under early WCB) that serialized L1D (`serial_live_c=1`) for `dmem_latency` cycles each. Guarding non-cacheable speculative loads inside `ser_serialize_c` under `CORE_WCB_ACT_EN` (`!mosaic_pa_cacheable(ser_addr_c)`) eliminated all 204 wrong-path Boot-ROM bypasses (`dmem_rd_beats`: `224 -> 104`), flipping CoreMark from `+4.15%` regression @80c to **`-1.43%` @18c / `-3.44%` @40c / `-6.26%` @80c speedup** with zero change to `A0_B0`.

### 4.3 Complete 84-Run 4-Way A/B Matrix (`{A0_B0, A1_B0, A0_B1, A1_B1}` × `{18, 40, 80}` cyc × 7 Workloads)

All 84 runs achieved **`tohost==1`, exact 4-word Spike golden signature MATCH, `win_ok==true`, `0` LQ violations, and `0` ROB-head replays**.

#### DMEM Latency = 18 cycles

| Config | Canon-5 Geomean | All-7 Geomean | `coremark` (Δ% / `p99`) | `dhrystone` (Δ% / `p99`) | `ilp4_matvec` (Δ% / `p99`) | `fp_vec` (Δ% / `p99`) | `general_stress` (Δ% / `p99`) | `stream_write_burst` (Δ% / `p99`) | `ldst_mix_tail` (Δ% / `p99`) | Sig / Viol / Repl |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| `A0_B0` | 1.0000x (+0.00%) | 1.0000x (+0.00%) | 132,756 (`p99=15`) | 46,411 (`p99=36`) | 15,068 (`p99=26`) | 23,320 (`p99=130`) | 268,129 (`p99=69`) | 146,990 (`p99=40`) | 47,140 (`p99=12`) | 7/7 OK / 0 / 0 |
| `A1_B0` | 0.9902x (-0.98%) | 0.9930x (-0.70%) | 132,637 (-0.09% / `15`[+0]) | 48,792 (+5.13% / `37`[+1]) | 15,068 (+0.00% / `26`[+0]) | 23,320 (+0.00% / `130`[+0]) | 268,129 (+0.00% / `69`[+0]) | 146,990 (+0.00% / `40`[+0]) | 47,140 (+0.00% / `12`[+0]) | 7/7 OK / 0 / 0 |
| `A0_B1` | **1.0696x (+6.96%)** | **1.0919x (+9.19%)** | 130,855 (**-1.43%** / `13`[-2]) | 38,092 (**-17.92%** / `37`[+1]) | 14,978 (-0.60% / `25`[-1]) | 23,319 (-0.00% / `130`[+0]) | 238,200 (**-11.16%** / `59`[-10]) | 110,545 (**-24.79%** / `40`[+0]) | 47,407 (+0.57% / `14`[+2]) | 7/7 OK / 0 / 0 |
| `A1_B1` | **1.0691x (+6.91%)** | **1.0916x (+9.16%)** | 130,934 (**-1.37%** / `13`[-2]) | 38,154 (**-17.79%** / `37`[+1]) | 14,978 (-0.60% / `25`[-1]) | 23,319 (-0.00% / `130`[+0]) | 238,153 (**-11.18%** / `59`[-10]) | 110,545 (**-24.79%** / `40`[+0]) | 47,407 (+0.57% / `14`[+2]) | 7/7 OK / 0 / 0 |

#### DMEM Latency = 40 cycles

| Config | Canon-5 Geomean | All-7 Geomean | `coremark` (Δ% / `p99`) | `dhrystone` (Δ% / `p99`) | `ilp4_matvec` (Δ% / `p99`) | `fp_vec` (Δ% / `p99`) | `general_stress` (Δ% / `p99`) | `stream_write_burst` (Δ% / `p99`) | `ldst_mix_tail` (Δ% / `p99`) | Sig / Viol / Repl |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| `A0_B0` | 1.0000x (+0.00%) | 1.0000x (+0.00%) | 135,506 (`p99=15`) | 46,284 (`p99=36`) | 14,988 (`p99=26`) | 24,374 (`p99=130`) | 340,896 (`p99=70`) | 190,594 (`p99=56`) | 47,140 (`p99=12`) | 7/7 OK / 0 / 0 |
| `A1_B0` | 0.9903x (-0.97%) | 0.9931x (-0.69%) | 134,984 (-0.39% / `15`[+0]) | 48,776 (+5.38% / `37`[+1]) | 14,988 (+0.00% / `26`[+0]) | 24,374 (+0.00% / `130`[+0]) | 340,896 (+0.00% / `70`[+0]) | 190,594 (+0.00% / `56`[+0]) | 47,140 (+0.00% / `12`[+0]) | 7/7 OK / 0 / 0 |
| `A0_B1` | **1.0825x (+8.25%)** | **1.1147x (+11.47%)** | 130,839 (**-3.44%** / `13`[-2]) | 38,065 (**-17.76%** / `38`[+2]) | 14,892 (-0.64% / `25`[-1]) | 24,370 (-0.02% / `130`[+0]) | 290,723 (**-14.72%** / `62`[-8]) | 131,745 (**-30.88%** / `56`[+0]) | 47,407 (+0.57% / `14`[+2]) | 7/7 OK / 0 / 0 |
| `A1_B1` | **1.0818x (+8.18%)** | **1.1142x (+11.42%)** | 130,846 (**-3.44%** / `13`[-2]) | 38,154 (**-17.57%** / `37`[+1]) | 14,886 (-0.68% / `25`[-1]) | 24,370 (-0.02% / `130`[+0]) | 291,037 (**-14.63%** / `63`[-7]) | 131,745 (**-30.88%** / `56`[+0]) | 47,407 (+0.57% / `14`[+2]) | 7/7 OK / 0 / 0 |

#### DMEM Latency = 80 cycles

| Config | Canon-5 Geomean | All-7 Geomean | `coremark` (Δ% / `p99`) | `dhrystone` (Δ% / `p99`) | `ilp4_matvec` (Δ% / `p99`) | `fp_vec` (Δ% / `p99`) | `general_stress` (Δ% / `p99`) | `stream_write_burst` (Δ% / `p99`) | `ldst_mix_tail` (Δ% / `p99`) | Sig / Viol / Repl |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| `A0_B0` | 1.0000x (+0.00%) | 1.0000x (+0.00%) | 140,007 (`p99=15`) | 46,366 (`p99=37`) | 15,050 (`p99=26`) | 26,687 (`p99=130`) | 476,055 (`p99=101`) | 274,471 (`p99=96`) | 47,140 (`p99=12`) | 7/7 OK / 0 / 0 |
| `A1_B0` | 0.9893x (-1.07%) | 0.9924x (-0.76%) | 140,117 (+0.08% / `15`[+0]) | 48,882 (+5.43% / `37`[+0]) | 15,050 (+0.00% / `26`[+0]) | 26,687 (+0.00% / `130`[+0]) | 476,055 (+0.00% / `101`[+0]) | 274,471 (+0.00% / `96`[+0]) | 47,140 (+0.00% / `12`[+0]) | 7/7 OK / 0 / 0 |
| `A0_B1` | **1.0962x (+9.62%)** | **1.1273x (+12.73%)** | 131,242 (**-6.26%** / `13`[-2]) | 38,167 (**-17.68%** / `38`[+1]) | 14,961 (-0.59% / `26`[+0]) | 26,692 (+0.02% / `130`[+0]) | 391,922 (**-17.67%** / `101`[+0]) | 186,736 (**-31.97%** / `96`[+0]) | 47,407 (+0.57% / `14`[+2]) | 7/7 OK / 0 / 0 |
| `A1_B1` | **1.0967x (+9.67%)** | **1.1277x (+12.77%)** | 131,215 (**-6.28%** / `13`[-2]) | 38,104 (**-17.82%** / `37`[+0]) | 14,961 (-0.59% / `26`[+0]) | 26,692 (+0.02% / `130`[+0]) | 391,810 (**-17.70%** / `101`[+0]) | 186,736 (**-31.97%** / `96`[+0]) | 47,407 (+0.57% / `14`[+2]) | 7/7 OK / 0 / 0 |

### 4.4 Detailed Load-Latency Distribution (`A0_B0` vs `A0_B1`) & Honest Promotion Gate Verdict

| Workload (18c / 40c / 80c) | `A0_B0` `mean / p50 / p99 / max` | `A0_B1` `mean / p50 / p99 / max` | `Δp99` | Interpretation |
| :--- | :---: | :---: | :---: | :--- |
| `coremark_perf_rva23` | `2.86,2,15,43 / 2.94,2,15,67 / 3.04,2,15,105` | `2.79,2,13,43 / 2.79,2,13,65 / 2.76,2,13,105` | `-2c / -2c / -2c` | Strictly better (`mean`, `p99 -2c`, cycles `-1.4%..-6.3%`) |
| `dhrystone_rva23` | `10.38,7,36,60 / 10.24,7,36,98 / 10.33,7,37,178` | `8.86,3,37,53 / 8.88,3,38,97 / 9.00,3,38,177` | `+1c / +2c / +1c` | Massive cycle (`-17.9%`), `mean` (`10.38->8.86`), `p50` (`7->3`), and `max` (`60->53`) win; marginal `+1..+2c` `p99` tail shift |
| `ilp4_matvec_rva23` | `14.48,15,26,29 / 14.41,15,26,29 / 14.66,15,26,54` | `14.08,14,25,29 / 14.36,15,25,29 / 14.45,15,26,44` | `-1c / -1c / +0c` | Strictly better or equal (`p99 -1c/-1c/+0c`, cycles `-0.6%`) |
| `fp_vec_bench_rv64gcv` | `7.00,2,130,134 / 7.17,2,130,134 / 7.60,3,130,134` | `7.00,3,130,134 / 7.17,3,130,134 / 7.59,3,130,134` | `+0c / +0c / +0c` | Neutral (`Δp99 = +0c`, cycles within `±0.02%`) |
| `general_stress_rv64gcv` | `8.71,3,69,213 / 7.54,2,70,247 / 9.28,2,101,283` | `7.99,2,59,213 / 6.43,2,62,280 / 8.60,2,101,283` | `-10c / -8c / +0c` | Large cycle (`-11.2%..-17.7%`), `mean`, and `p99` (`-10c / -8c / +0c`) win |
| `w27_stream_write_burst` | `20.81,33,40,41 / 31.84,55,56,80 / 53.94,95,96,122` | `20.80,33,40,41 / 31.79,55,56,79 / 53.94,95,96,121` | `+0c / +0c / +0c` | Huge cycle (`-24.8%..-32.0%`) win with exact `Δp99 = +0c` |
| `w27_ldst_mix_tail` | `3.56,2,12,16 / 3.56,2,12,16 / 3.56,2,12,16` | `3.58,2,14,28 / 3.58,2,14,28 / 3.58,2,14,28` | `+2c / +2c / +2c` | Irreducible 1RW L1D bank S1 write-port collision (`+2c` `p99`, `mean 3.56->3.58`) |

**Why `w27_ldst_mix_tail` retains `p99 = 14` (`+2c`) under `A0_B1` (1RW L1D Bank Physics):**
A controlled RTL experiment (blanket WCB Port-0 yield to every active demand load whenever `st_fifo_cnt_q < 4`) confirmed that even with zero same-cycle Port-0 preemption, a WCB drain beat issued on an *idle* cycle `T` to bank `b` still occupies bank `b`'s single 1RW SRAM port during stage S1 (`s1_st_hit_wr_c`) on cycle `T+1`, delaying a demand load targeting bank `b` on cycle `T+1` by `+1..+2` cycles (while blanket yielding degraded `general_stress` `ld_mean` from `6.43 -> 16.36` @40c and `8.60 -> 21.30` @80c, so the cleaner `v3` arbitration was retained).

**Honest Promotion Gate Table:**

| Promotion Gate Criterion | Candidate A (`W27_CONFLICT_ST_ARB_EN`) | Candidate B (`W27_CORE_WCB_EN`) |
| :--- | :---: | :---: |
| Exact 4-word Spike signatures (all 84 runs) | PASS | **PASS** |
| Repeatable `general_stress` / write-burst / multi-lat gain | **FAIL** (`+0.00%`) | **PASS** (`-11.2%..-17.7%` GS, `-24.8%..-32.0%` burst, `+7.0%..+9.6%` canon GM) |
| `<= 0%` Dhrystone regression (`<= 46,411c` @18c) | **FAIL** (`+5.13%..+5.43%`) | **PASS** (`38,092c`, **`-17.92%`**) |
| Zero ROB-head replay / LQ violation regression | PASS (`0 / 0`) | **PASS** (`0 / 0`) |
| Zero load `p99` regression across all workloads & latencies | **FAIL** (`+1c` Dhrystone) | **MISS** (`+1..+2c` Dhrystone & `ldst_mix_tail`, 1RW bank S1 physics) |
| **Final Default Setting** | **`1'b0` (Do Not Promote)** | **`1'b0` (Opt-in Ready; Recommend Phase 27.3 / Wave 28 Promotion)** |

---

## 5. Final Signoff Verification Gates

| Gate | Scope / Command | Outcome | Key Result |
| :--- | :--- | :---: | :--- |
| **Prerequisite Lint (`774d8acd`)** | Verilator `-Wall` on `w2_chimera_mcu_top`, `w4_chimera_mpu_top`, `w4_pod_top`, `w8_pod_top` | **PASS** | **4/4 targets, 0 warnings** |
| **Final Verilator `-Wall`** | All 4 top modules × BOTH `A0B0` (defaults) and `A1B1` (both enabled) | **PASS** | **8/8 targets, 0 warnings** |
| **Yosys `read_slang` (`-DSYNTHESIS`)** | `mosaic_wcb` + `w4_chimera_mpu_top`, `w4_pod_top`, `w8_pod_top` × BOTH `A0B0` and `A1B1` | **PASS** | **7/7 targets, `0 $dlatch`, `0 $div`, `0 $mod`** |
| **SBY `wcb_coherence_ordering.sby`** | `bmc`, `prove`, `prove_2l_4w`, `cover`, `bmc_64b_4e` + 5 mutants | **PASS** | **10/10 tasks PASS** (5 proofs + 5 mutants killed) |
| **SBY `w27_272b_wcb_core.sby`** | `bmc` (depth 12), `cover` (5 traces steps 3–5), 2 mutants (`skip_inflight_guard`, `early_snoop_all`) | **PASS** | **4/4 tasks PASS** (2 proofs + 2 mutants killed) |
| **`tb_w26_wcb_unit`** | Standalone `mosaic_wcb` randomized unit TB | **PASS** | **`errors=0`** (80,000 randomized stores) |
| **`tb_w27_272b_drain_wcb`** | Adversarial W4 core+WCB TB (`A1B1`, `T1..T7` × `{18, 40, 80}` cyc) | **PASS** | **21/21 PASS** (`glitches=0`, `ztso_viol=0`, MMIO `4/4`, PBMT `NC=3/3, IO=3/3`) |
| **`tb_w22_core_fullstack`** | `w4_chimera_mpu_top` on BOTH `A0B0` and `A1B1` | **PASS** | **`95/95 PASS` (`A0B0`) + `95/95 PASS` (`A1B1`)** |
| **`tb_w27_271b_pmu_window`** | 5 canonical W4 workloads on default toggles (`A0B0`) | **PASS** | **22/22 PASS** (bit-exact `132,756 / 46,411 / 15,068 / 23,320 / 268,129`; `phys_sq=89,176`, `phys_stf=75,736`, `cmt_st=83,242`) |
| **`tb_w26_pod_recovery`** | `w8_pod_top` (`W8_POD_F2`, `LQ=32`) `hole fused` + `hole dual` | **PASS** | `hole fused` PASS (`interior=1`, `00780001`, `tohost=1/0`); `hole dual` PASS (`RING hart=0/1`, `tohost=1/1`) |
| **`sim-axi4`** | `make -C products/w4_chimera_mpu sim-axi4` (`SKU=W4_STD`) | **PASS** | **7/7 PASS**, `proto_err=0` |
| **ISA Oracle `R01` Check** | `python3 -B tools/chimera/isa_oracles.py --check-r01` | **PASS** | **`R01 == 0`** (14 files clean) |
| **Docs & Whitespace Hygiene** | `python3 -B tools/check_docs.py` | **PASS** | All docs & `git_whitespace` checks PASS |
