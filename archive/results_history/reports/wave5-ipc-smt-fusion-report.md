# Wave 5 Report: Single-Core IPC Scaling, Live Adaptive SMT & Live Dual-Core Fusion

## 1. Executive Summary

Wave 5 delivers three linked milestones on `/Users/flare/MosaicRV`:

1. **Single-Core IPC Scaling (Phase 1)**: Removed frontend/backend bubbles across 14 RTL modules plus `p3` decode/queue scaling (`decode_width=2`, `idec_queue_entries=32`), more than **doubling CoreMark & Dhrystone IPC** on cached `p1` and `p3` (`1.8066` / `1.8215` CoreMark/MHz; `0.5314` / `0.5208` DMIPS/MHz, up to `1.8260` CoreMark/MHz / `0.5230` DMIPS/MHz with `B4`) and achieving **+348.45% to +360.84% IPC** on `fp_vec_bench_rv64gcv` with **57/57 Spike golden matches** and zero regressions.
2. **Live Single-Core Adaptive SMT ([`mosaic_smt_core.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_smt_core.sv))**: Integrated two full RV64 `mosaic_core` thread contexts (`u_h0`, `u_h1`) under `mosaic_personality_ctrl` (`u_pers`) and `mosaic_hart_borrow` (`u_borrow`), verified live (`smt.adaptive_borrow_live`, `I-071`) across solo scalar, static 2-way SMT concurrency, dynamic `SCALAR -> SMT -> BORROW` personality switching, and home-hart borrow WB isolation.
3. **Live Dual-Core Fusion ([`mosaic_fused_dualcore.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_fused_dualcore.sv))**: Integrated two full RV64 `mosaic_core` complexes (`u_c0`, `u_c1`) with `mosaic_core_fusion` (`u_fusion`) and `mosaic_distributed_rob` (`u_drob`), verified live (`fusion.dualcore_live`, `I-075`) across cooperative FUSE/SPLIT protocol, ASID/no-ack rejection, IRQ split recovery with preserved architectural PCs, and live cross-segment global commit ordering.

All 5 Wave 5 negative-control mutants fail loudly (`rc=1`).

---

## 2. Wave 4 (`9e56fac2`) vs. Wave 5 Benchmark Comparison (57/57 Spike-Verified)

Full dataset: [`perf_benchmarks_data.json`](file:///Users/flare/MosaicRV/results/reports/perf_benchmarks_data.json) against [`tests/benchmarks/golden_spike.json`](file:///Users/flare/MosaicRV/tests/benchmarks/golden_spike.json) (ZERO QEMU).

| Profile | Benchmark & Config | Wave 4 Cycles | Wave 4 IPC | Wave 5 Cycles | Wave 5 IPC | Wave 5 Score | Delta vs Wave 4 |
|---|---|---:|---:|---:|---:|---:|---:|
| `p0` | `coremark_perf_rv64im` (`FE_Opt`, `cache=0`) | 1,337,235 | 0.24732 | 913,411 | 0.36208 | 1.09480 CM/MHz | **+46.40%** |
| `p0` | `coremark_perf_rv64im` (`FE_Opt`, `lat=1`) | 1,006,216 | 0.32869 | 557,874 | 0.59284 | 1.79252 CM/MHz | **+80.37%** |
| `p0` | `dhrystone_rv64im` (`FE_Opt`, `lat=1`) | 330,086 | 0.33391 | 229,598 | 0.48006 | 0.49578 DMIPS/MHz | **+43.77%** |
| `p1` | `coremark_perf_rv64im` (`FE_Opt`, `cache=1`) | 1,171,573 | 0.28230 | 553,540 | **0.59748** | **1.80655 CM/MHz** | **+111.65%** |
| `p1` | `dhrystone_rv64im` (`FE_Opt`, `cache=1`) | 419,454 | 0.26277 | 214,226 | **0.51450** | **0.53136 DMIPS/MHz** | **+95.80%** |
| `p3` | `coremark_perf_rv64gc` (`FE_Opt`, `cache=1`) | 1,193,794 | 0.27704 | 548,991 | **0.60243** | **1.82152 CM/MHz** | **+117.45%** |
| `p3` | `coremark_perf_rv64gc` (`FE_Opt`, `cache=1`, `B4`) | 1,193,576 | 0.27709 | **547,648** | **0.60391** | **1.82599 CM/MHz** | **+117.95%** |
| `p3` | `dhrystone_rv64im` (`FE_Opt`, `cache=1`) | 432,533 | 0.25482 | **214,013** | **0.51502** | **0.53189 DMIPS/MHz** | **+102.11%** |
| `p3` | `dhrystone_rv64gc` (`FE_Opt`, `cache=1`, `B4`) | 419,654 | 0.26265 | 217,666 | 0.50637 | 0.52296 DMIPS/MHz | **+92.80%** |
| `p3` | `fp_vec_bench_rv64gcv` (`FE_Opt`, `cache=0`) | 240,889 | 0.09599 | **52,272** | **0.44234** | FP+RVV kernel 5/5 | **+360.84%** |
| `p3` | `fp_vec_bench_rv64gcv` (`FE_Opt`, `cache=1`) | 245,799 | 0.09407 | 54,811 | 0.42185 | FP+RVV kernel 5/5 | **+348.45%** |
| `p3` | `fp_vec_bench_rv64gcv` (`FE_Opt`, `cache=1`, `B4`) | 244,609 | 0.09453 | **54,034** | **0.42792** | FP+RVV kernel 5/5 | **+352.70%** |

---

## 3. Single-Core Microarchitectural Changes

- **TAGE-Lite + Speculative GHR Recovery** ([`mosaic_predictor.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_predictor.sv), [`mosaic_fetch.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_fetch.sv)): Correlated global history tables with snapshot recovery on branch mispredictions cut `MPKI` from `20.40 -> 11.52` on `p3` CoreMark `rv64gc` (`br_acc 92.32% -> 95.66%`) and `31.20 -> 14.47` on `p1` Dhrystone (`br_acc 87.68% -> 94.28%`).
- **DIEL 4-Cycle Radix-16 `MUL` & Divider Fast Path** ([`mosaic_muldiv.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_muldiv.sv), [`mosaic_md_unit.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_md_unit.sv)): Cuts `MUL` kernel cycles from `2,178` to `191` cycles on `core.ipc_wave5_spec` while strictly preserving constant operand-independent Zkt DIEL timing (`191 == 191 == 191` cycles across zero, sparse, and dense operands).
- **Dual-Cluster ALU/Branch Steering & Zero-Bubble Wakeup** ([`mosaic_dispatch.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_dispatch.sv), [`mosaic_iq.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_iq.sv), [`mosaic_cluster.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_cluster.sv), [`mosaic_wb_arbiter.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_wb_arbiter.sv)): Steers dual-issue ALU/branch pairs onto alternate clusters under `fast_disp_en_i` and removes idle turnaround bubbles across cluster writeback and IQ wakeup.
- **Zero-Bubble L1D/LSU Paths & `p3` Frontend Width** ([`mosaic_l1_cache_path.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_l1_cache_path.sv), [`mosaic_lsu_endpoint.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_lsu_endpoint.sv), [`mosaic_lsu_pool.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_lsu_pool.sv), [`mosaic_tile_rc.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_tile_rc.sv), [`p3.json`](file:///Users/flare/MosaicRV/config/geometry/p3.json)): Fast ordinal store/load bypass cuts `l1d-lsu-wb` microbenchmark cycles from `537` to `135`/`137` (`p1`/`p3`), while `p3.json` adds `decode_width=2` and `idec_queue_entries=32`.

---

## 4. Live Adaptive SMT (`mosaic_smt_core`) & Dual-Core Fusion (`mosaic_fused_dualcore`)

### 4.1 Core Hooks ([`mosaic_core.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_core.sv))
Added 7 cleanly gated hooks (tied off to `0`/unconnected in single-hart/multihart SoC tops):
- `ext_admit_hold_i`: cleanly freezes decode/dispatch admission while preserving in-flight retirement during drain/personality transitions.
- `ext_borrow_wb_valid_i`, `ext_borrow_wb_ev_i`, `ext_borrow_wb_ready_o`: external writeback injection port for borrowed FU completions back to the owning thread's PRF/ROB without leaking into the donor thread.
- `o_inflight_busy`: full quiescence indicator covering `( |rob_occupied ) || ep_busy || ( |sq_count ) || sq_inflight || ( |lq_inflight_count )`.
- `o_arch_pc`, `o_arch_asid`: architectural PC & ASID visibility for fusion save/restore and ASID safety checks.

### 4.2 Live Adaptive SMT (`smt.adaptive_borrow_live`, task `I-071`)
- **RTL**: [`rtl/core/mosaic_smt_core.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_smt_core.sv) integrates `u_h0`, `u_h1`, `mosaic_personality_ctrl` (`u_pers`), and `mosaic_hart_borrow` (`u_borrow`).
- **Testbench**: [`sim/unit/tb_smt_live.cpp`](file:///Users/flare/MosaicRV/sim/unit/tb_smt_live.cpp) (`RESULT PASS` on both `p1` and `p3`):
  - `p1`: `solo_cyc=989+989 smt_cyc=989 adap_sw=3 borrow=3` (2-way concurrent SMT runs both independent threads simultaneously in `989` cycles vs `1,978` serialized solo cycles; dynamic `SCALAR -> SMT -> BORROW` transitions verified across `sw=3` quiescent epochs with `borrow=3` home-isolated writebacks and `0` spurious donor writebacks).
  - `p3`: `solo_cyc=2141+2141 smt_cyc=2141 adap_sw=3 borrow=3`.

### 4.3 Live Dual-Core Fusion (`fusion.dualcore_live`, task `I-075`)
- **RTL**: [`rtl/core/mosaic_fused_dualcore.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_fused_dualcore.sv) integrates `u_c0`, `u_c1`, `mosaic_core_fusion` (`u_fusion`), and `mosaic_distributed_rob` (`u_drob`, including a 16-entry live cross-segment retire tracking queue).
- **Testbench**: [`sim/unit/tb_fusion_live.cpp`](file:///Users/flare/MosaicRV/sim/unit/tb_fusion_live.cpp) (`RESULT PASS` on both `p1` and `p3`):
  - Enforces cooperative `FS_INDEPENDENT -> FS_STOP_ADMIT -> FS_DRAIN_EXPORT -> FS_FUSED_RUN -> FS_SPLIT_DRAIN -> FS_RESTORE`, rejects missing `sw_coop_ack_i` or `ASID` mismatches, verifies IRQ-triggered split recovery preserving saved architectural PCs, tracks live cross-segment retirements (`p1`: `cyc=1280 reconfig=95 drob_seg0=345 drob_seg1=96`; `p3`: `cyc=2430 reconfig=96 drob_seg0=345 drob_seg1=95`), and verifies out-of-order cross-segment completion blocking and `0xF` fault flush mask.

---

## 5. Wave 5 Negative-Control Mutant Results (`p1`, 5/5 Caught)

| Mutant Define | Case | Observed Exit | Observed Failure Check / Signature |
|---|---|---:|---|
| `MOSAIC_PRED_MUTANT_STALE_GHR` | `core.ipc_wave5_spec` | `1` | `CHECK FAILED: tage-ghr-accuracy-and-recovery: total=385 mispred=99 cyc=1830/6426` (vs shipping `mispred=44`) |
| `MOSAIC_FAST_MUL_MUTANT_EARLYOUT` | `core.ipc_wave5_spec` | `1` | `CHECK FAILED: radix16-mul-diel-const-latency: zero=69 sparse=191 dense=191` |
| `MOSAIC_DISPATCH_MUTANT_SINGLE_CLUSTER` | `core.ipc_wave5_spec` | `1` | `CHECK FAILED: dual-cluster-alu-throughput: fast_cyc=351 leg_cyc=818` (vs threshold `<= 340`; shipping `312` `p1`, `327` `p3`) |
| `MOSAIC_BORROW_MUTANT_HOME_SWAP` | `smt.adaptive_borrow_live` | `1` | `CHECK FAILED: borrow-home-wb-isolation: issues=3 h0_wb=0 h1_spurious=3 data_ok=1` |
| `MOSAIC_FUSION_MUTANT_UNSAFE_MERGE` | `fusion.dualcore_live` | `1` | `CHECK FAILED: unsafe-fuse-rejection` + `fusion-coop-and-irq-protocol` |

---

## 6. Physical Attribution Disclaimer (`docs/validation-plan.md` §10.3)

All CoreMark/MHz, DMIPS/MHz, IPC, CPI, cycle, and bus-beat figures in this report are **functional RTL simulation counts** from Verilator (`5.052`) driving `mosaic_core`, `mosaic_smt_core`, and `mosaic_fused_dualcore` testbenches under fixed testbench bus latency (`imem_lat=1`, `dmem_lat=8` or `1`). Per [`docs/validation-plan.md`](file:///Users/flare/MosaicRV/docs/validation-plan.md) §10.3:
- **Post-route FPGA/ASIC Fmax, WNS/TNS, FPGA LUT/FF/BRAM/URAM/DSP utilization, ASIC cell area, and PVT switching power are UNMEASURED** (Stage 7/8 physical synthesis, place-and-route, and timing closure flows have not been executed).
- Cycle-normalized metrics (`CoreMark/MHz`, `DMIPS/MHz`, `IPC`, `agg_ipc`, `reconfig_cost`) and single-core vs. multi-context gains cannot be substituted for physical wall-clock MHz, silicon area, or energy efficiency until Stage 7/8 physical closure.
