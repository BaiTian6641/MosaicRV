# CoreMark 1.0, Dhrystone 2.2, FP/RVV & Frontend Microarchitecture Profile (Wave 5)

## 1. Executive Summary

- All **57 benchmark runs** across `p0`, `p1`, and `p3` pass with **57/57 exact Spike golden signature matches** ([`tests/benchmarks/golden_spike.json`](file:///Users/flare/MosaicRV/tests/benchmarks/golden_spike.json)) and zero safety invariant violations (`lq_mismatch=0`, `squash_nc=0`, `squash_under=0`, `journal_ovf=0`), stored in [`perf_benchmarks_data.json`](file:///Users/flare/MosaicRV/results/reports/perf_benchmarks_data.json) (ZERO QEMU used).
- Compared to the Wave 4 baseline (`9e56fac2`), Wave 5 Phase 1 single-core IPC optimizations (TAGE-Lite + speculative GHR recovery, non-blocking zero-bubble L1D/LSU/WB/IQ wakeup paths, 4-cycle DIEL radix-16 MUL, dual-cluster ALU/branch steering, and `p3` dual-width `decode_width=2`, `idec_queue_entries=32`) deliver major speedups across every cached and uncached `FE_Opt` workload with **zero IPC regressions across all 57 runs**:
  - **`p1` (`rv64im`, Cached + FE Opt)**:
    - CoreMark 1.0: IPC `0.28230 -> 0.59748` (**+111.65%**), CoreMark/MHz `0.85355 -> 1.80655`, cycles `1,171,573 -> 553,540`, `br_acc` `92.70% -> 95.54%` (`MPKI 19.53 -> 11.92`).
    - Dhrystone 2.2: IPC `0.26277 -> 0.51450` (**+95.80%**), DMIPS/MHz `0.27138 -> 0.53136`, cycles `419,454 -> 214,226`, `br_acc` `87.68% -> 94.28%` (`MPKI 31.20 -> 14.47`).
  - **`p3` (`rv64gc`, Cached + FE Opt)**:
    - CoreMark 1.0: IPC `0.27704 -> 0.60243` (**+117.45%**), CoreMark/MHz `0.83766 -> 1.82152` (up to `0.60391` IPC / `1.82599` CoreMark/MHz with `B4`), `br_acc` `92.32% -> 95.66%` (`MPKI 20.40 -> 11.52`).
    - Dhrystone 2.2: IPC `0.26273 -> 0.50426` (**+91.93%**), DMIPS/MHz `0.27133 -> 0.52078` (`0.50637` IPC / `0.52296` DMIPS/MHz across `B1..B4`), `br_acc` `88.84% -> 94.15%` (`MPKI 27.61 -> 14.48`).
  - **`p3` (`rv64gcv`, FP + 8-lane RVV)**:
    - `fp_vec_bench_rv64gcv` (`CacheOn + FE Opt`): IPC `0.09407 -> 0.42185` (**+348.45%**), cycles `245,799 -> 54,811` (`B4`: `54,034` cycles, **`0.42792` IPC**, **+352.70%** over Wave 4 `B4` `0.09453`); uncached `FE Opt`: IPC `0.09599 -> 0.44234` (**+360.84%**, `52,272` cycles).

---

## 2. Benchmark & Profiling Methodology

- **Harness & DUT**: Verilator simulation of `mosaic_core` inside `mosaic_unconv_core_tb` via [`sim/unit/tb_perf_benchmarks.cpp`](file:///Users/flare/MosaicRV/sim/unit/tb_perf_benchmarks.cpp) and [`tools/run_perf_benchmarks.py`](file:///Users/flare/MosaicRV/tools/run_perf_benchmarks.py).
- **Golden Verification**: All 7 ELFs (`coremark_perf_rv64im`, `coremark_val_rv64im`, `coremark_perf2_rv64im`, `dhrystone_rv64im`, `coremark_perf_rv64gc`, `dhrystone_rv64gc`, `fp_vec_bench_rv64gcv`) are cross-checked word-for-word against pre-recorded Spike signatures in [`tests/benchmarks/golden_spike.json`](file:///Users/flare/MosaicRV/tests/benchmarks/golden_spike.json). Zero QEMU binaries are invoked anywhere.
- **Bus Model**: Fixed testbench backing memory latency `imem_lat=1`, `dmem_lat=8` (plus `dmem_lat=1` ideal-memory sensitivity sweeps on `p0`/`p1`).

---

## 3. CoreMark & Dhrystone Progression Across `p0`, `p1`, and `p3`

### 3.1 CoreMark 1.0 (`coremark_perf`, `timed_instret=330,730`, `1` iteration)

| Config (`label` / `elf`) | Profile | Cache | FE Opt | Wave 4 IPC | Wave 5 Cycles | Wave 5 IPC | Wave 5 CPI | CoreMark/MHz | Br Acc % | MPKI | FBuf Hit % | IMEM Beats | DMEM Beats |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `p0_Base_Legacy` (`rv64im`) | `p0` | 0 | 0 | 0.15246 | 2,169,291 | 0.15246 | 6.5591 | 0.46098 | — | — | — | 858,361 | 87,353 |
| `p0_FE_FBUF_Only` (`rv64im`) | `p0` | 0 | `fbuf=1` | 0.15580 | 1,346,330 | 0.24565 | 4.0708 | 0.74276 | — | — | 93.74% | 250,993 | 87,353 |
| `p0_FE_Opt_NoCache` (`rv64im`) | `p0` | 0 | 1 | 0.24732 | 913,411 | 0.36208 | 2.7618 | 1.09480 | 95.46% | 12.04 | 92.62% | 137,438 | 89,883 |
| `p0_FE_Opt_B4` (`rv64im`) | `p0` | 0 | 1 (`B4`) | 0.24658 | 913,003 | 0.36224 | 2.7606 | 1.09529 | 95.46% | 12.04 | 92.61% | 137,313 | 90,080 |
| `p0_FE_Opt_IdealLat1` (`rv64im`) | `p0` | 0 | 1 | 0.32869 | 557,874 | 0.59284 | 1.6868 | 1.79252 | 95.46% | 12.03 | 93.31% | 119,562 | 89,772 |
| `p1_Base_CacheOn` (`rv64im`) | `p1` | 1 | 0 | 0.14594 | 1,784,479 | 0.18534 | 5.3956 | 0.56039 | — | — | — | 1,832 | 1,232 |
| `p1_FE_Opt_NoCache` (`rv64im`) | `p1` | 0 | 1 | 0.25356 | 910,456 | 0.36326 | 2.7529 | 1.09835 | 95.51% | 11.92 | — | 155,517 | 89,926 |
| `p1_FE_Opt_CacheOn` (`rv64im`) | `p1` | 1 | 1 | 0.28230 | 553,540 | **0.59748** | 1.6737 | **1.80655** | 95.54% | 11.92 | 93.49% | 1,760 | 1,445 |
| `p1_FE_Opt_CacheOn_IdealLat1` (`rv64im`) | `p1` | 1 | 1 | 0.28229 | 552,642 | 0.59845 | 1.6710 | 1.80949 | 95.54% | 11.92 | 93.50% | 1,760 | 1,453 |
| `p3_Base_CacheOn` (`rv64im`) | `p3` | 1 | 0 | 0.14595 | 1,784,399 | 0.18535 | 5.3953 | 0.56041 | — | — | — | 1,680 | 1,232 |
| `p3_FE_Opt_NoCache` (`rv64gc`) | `p3` | 0 | 1 | 0.24772 | 907,420 | 0.36447 | 2.7437 | 1.10203 | 95.67% | 11.48 | 91.37% | 126,495 | 90,045 |
| `p3_FE_Opt_CacheOn` (`rv64im`) | `p3` | 1 | 1 | 0.26953 | 553,399 | 0.59763 | 1.6733 | 1.80701 | 95.51% | 11.92 | 93.49% | 1,648 | 1,451 |
| `p3_FE_Opt_CacheOn` (`rv64gc`) | `p3` | 1 | 1 | 0.27704 | 548,991 | **0.60243** | 1.6599 | **1.82152** | 95.66% | 11.52 | 92.24% | 1,304 | 1,454 |
| `p3_FE_Opt_CacheOn_B4` (`rv64gc`) | `p3` | 1 | 1 (`B4`) | 0.27709 | **547,648** | **0.60391** | **1.6559** | **1.82599** | 95.66% | 11.52 | 92.26% | 1,304 | 1,452 |

*Additional `rv64im` CoreMark checks at `p0_FE_Opt_NoCache`: `coremark_val_rv64im` (`919,633` cycles, `0.35991` IPC, `1.08739` CoreMark/MHz, `br_acc=95.36%`) and 2-iteration `coremark_perf2_rv64im` (`1,824,700` cycles, `0.36251` IPC, `1.09607` CoreMark/MHz, `br_acc=95.10%`).*

### 3.2 Dhrystone 2.2 (`timed_instret=110,220`, `200` runs)

| Config (`label` / `elf`) | Profile | Cache | FE Opt | Wave 4 IPC | Wave 5 Cycles | Wave 5 IPC | Wave 5 CPI | DMIPS/MHz | Br Acc % | MPKI | FBuf Hit % | IMEM Beats | DMEM Beats |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `p0_Base_Legacy` (`rv64im`) | `p0` | 0 | 0 | 0.13755 | 801,327 | 0.13755 | 7.2702 | 0.14205 | — | — | — | 279,062 | 42,222 |
| `p0_FE_FBUF_Only` (`rv64im`) | `p0` | 0 | `fbuf=1` | 0.14156 | 593,348 | 0.18576 | 5.3833 | 0.19184 | — | — | 94.54% | 65,374 | 42,222 |
| `p0_FE_Opt_NoCache` (`rv64im`) | `p0` | 0 | 1 | 0.19114 | 478,086 | 0.23054 | 4.3376 | 0.23810 | 89.71% | 25.35 | 91.55% | 66,434 | 43,721 |
| `p0_FE_Opt_IdealLat1` (`rv64im`) | `p0` | 0 | 1 | 0.33391 | 229,598 | 0.48006 | 2.0831 | 0.49578 | 88.98% | 27.15 | 91.47% | 53,273 | 45,127 |
| `p1_Base_CacheOn` (`rv64im`) | `p1` | 1 | 0 | 0.14311 | 602,160 | 0.18304 | 5.4633 | 0.18904 | — | — | — | 928 | 2,976 |
| `p1_FE_Opt_CacheOn` (`rv64im`) | `p1` | 1 | 1 | 0.26277 | 214,226 | **0.51450** | 1.9436 | **0.53136** | 94.28% | 14.47 | 92.50% | 888 | 2,976 |
| `p3_Base_Legacy` (`rv64gc`) | `p3` | 0 | 0 | 0.13758 | 801,124 | 0.13758 | 7.2684 | 0.14209 | — | — | — | 341,777 | 42,222 |
| `p3_FE_Opt_NoCache` (`rv64gc`) | `p3` | 0 | 1 | 0.19273 | 465,177 | 0.23694 | 4.2204 | 0.24470 | 94.12% | 14.48 | 89.23% | 59,589 | 43,119 |
| `p3_FE_Opt_CacheOn` (`rv64im`) | `p3` | 1 | 1 | 0.25482 | **214,013** | **0.51502** | **1.9417** | **0.53189** | 94.15% | 14.47 | 92.48% | 880 | 2,912 |
| `p3_FE_Opt_CacheOn` (`rv64gc`) | `p3` | 1 | 1 | 0.26273 | 218,577 | 0.50426 | 1.9831 | 0.52078 | 94.15% | 14.48 | 90.34% | 728 | 2,912 |
| `p3_FE_Opt_CacheOn_B4` (`rv64gc`) | `p3` | 1 | 1 (`B4`) | 0.26265 | 217,666 | 0.50637 | 1.9748 | 0.52296 | 94.15% | 14.48 | 90.37% | 728 | 2,912 |

---

## 4. Floating-Point (`F`/`D`) & Vector (`RVV`) Performance Profiling

`fp_vec_bench_rv64gcv` (`timed_instret=23,122`, `p3` with `vlenb=16`, `lanes=8`) shows the largest relative gain from removing single-beat instruction stalls and serialization bottlenecks:

| Config | Cache | FE Opt | Mode | Wave 4 Cycles | Wave 4 IPC | Wave 5 Cycles | Wave 5 IPC | Wave 5 CPI | Gain vs Wave 4 | Br Acc % | MPKI | IMEM Beats | DMEM Beats |
|---|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `p3_Base_Legacy` | 0 | 0 | `B0` | 303,214 | 0.07626 | 303,121 | 0.07628 | 13.1096 | +0.03% | — | — | 173,324 | 6,529 |
| `p3_Base_CacheOn` | 1 | 0 | `B0` | 340,422 | 0.06792 | 305,115 | 0.07578 | 13.1959 | +11.57% | — | — | 800 | 1,720 |
| `p3_FE_Opt_NoCache` | 0 | 1 | `B0` | 240,889 | 0.09599 | **52,272** | **0.44234** | **2.2607** | **+360.84%** | 95.65% | 13.02 | 8,347 | 6,638 |
| `p3_FE_Opt_CacheOn` | 1 | 1 | `B0` | 245,799 | 0.09407 | 54,811 | 0.42185 | 2.3705 | **+348.45%** | 95.72% | 13.02 | 664 | 1,720 |
| `p3_FE_Opt_CacheOn` | 1 | 1 | `B1` | 244,896 | 0.09442 | 54,313 | 0.42572 | 2.3489 | **+350.90%** | 95.72% | 13.02 | 664 | 1,720 |
| `p3_FE_Opt_CacheOn` | 1 | 1 | `B2` | 244,900 | 0.09441 | 54,491 | 0.42433 | 2.3566 | **+349.43%** | 95.72% | 13.02 | 664 | 1,720 |
| `p3_FE_Opt_CacheOn` | 1 | 1 | `B3` | 244,913 | 0.09441 | 54,338 | 0.42552 | 2.3501 | **+350.72%** | 95.72% | 13.02 | 664 | 1,720 |
| `p3_FE_Opt_CacheOn` | 1 | 1 | `B4` | 244,609 | 0.09453 | **54,034** | **0.42792** | **2.3369** | **+352.70%** | 95.72% | 13.02 | 664 | 1,720 |

Notice that on `fp_vec_bench_rv64gcv` (`p3_FE_Opt_CacheOn`), enabling `B4` cuts cycles from `54,811` to `54,034` (`rc=15,177/4,661`, `mpp=2,120`, `shpf=16`) with zero branch/L1I regression (`br_acc=95.72%`, `MPKI=13.02`, `fbuf_hr=96.90%`).

---

## 5. Wave 5 Frontend & Single-Core IPC Improvements + Verification

1. **TAGE-Lite + Speculative GHR Recovery (`mosaic_predictor.sv`, `mosaic_fetch.sv`)**: Cut CoreMark `rv64gc` branch mispredictions (`MPKI 20.40 -> 11.52`, accuracy `92.32% -> 95.66%`) and Dhrystone `rv64im` mispredictions (`MPKI 31.20 -> 14.47`, accuracy `87.68% -> 94.28%` on `p1`).
2. **Backend Execution & Memory Path Overlap**: 4-cycle DIEL radix-16 `MUL` (`mosaic_muldiv.sv`), dual-cluster ALU/branch steering (`mosaic_dispatch.sv`), fast same-cycle IQ wakeup & cluster/WB forwarding (`mosaic_iq.sv`, `mosaic_cluster.sv`, `mosaic_wb_arbiter.sv`), zero-bubble L1D/LSU endpoint & pool paths (`mosaic_l1_cache_path.sv`, `mosaic_lsu_endpoint.sv`, `mosaic_lsu_pool.sv`), and `p3` `decode_width=2`, `idec_queue_entries=32` reduced `empty_cyc` on `p3` CoreMark `rv64gc` from `421,642` down to `94,511` (`-77.6%`).
3. **Live Wave 5 Spec & Negative Controls**:
   - [`core.ipc_wave5_spec`](file:///Users/flare/MosaicRV/sim/unit/tb_core_ipc_wave5.cpp): `PASS` on `p1` (`br_misp=44/385 mul_cyc=191/2178 alu_cyc=312 l1d_cyc=135/537`) and `p3` (`br_misp=37/385 mul_cyc=191/2178 alu_cyc=327 l1d_cyc=137/537`), preserving exact Zkt DIEL constant-time `MUL` latency (`191 == 191 == 191` cycles across zero/sparse/dense operands).
   - Catches all 3 single-core IPC negative-control mutants on `p1` (`exit=1`): `MOSAIC_PRED_MUTANT_STALE_GHR` (`mispred=99`), `MOSAIC_FAST_MUL_MUTANT_EARLYOUT` (`zero=69/sparse=191/dense=191`), `MOSAIC_DISPATCH_MUTANT_SINGLE_CLUSTER` (`alu_cyc=351 > 340`).

---

## 6. Physical Attribution Disclaimer (`docs/validation-plan.md` §10.3)

All CoreMark/MHz, DMIPS/MHz, IPC, CPI, cycle, and bus-beat figures above are **functional RTL simulation results** from Verilator (`5.052`) driving `mosaic_unconv_core_tb` under fixed testbench bus latency (`imem_lat=1`, `dmem_lat=8` or `1`). **Post-route FPGA/ASIC Fmax, WNS/TNS, LUT/FF/BRAM/URAM/DSP utilization, ASIC cell area, and PVT power are UNMEASURED** (Stage 7/8 physical implementation flows have not been run yet); cycle-normalized `*/MHz` numbers cannot be substituted for physical wall-clock MHz until timing closure.
