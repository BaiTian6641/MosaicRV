# CoreMark 1.0, Dhrystone 2.2, FP/RVV & Frontend Microarchitecture Profile

## 1. Executive Summary

- **Frontend bottlenecks diagnosed & resolved**: In legacy `B0` baseline (`fe_bpu=0, fe_fbuf=0`), `mosaic_core` suffered `54,083` branch redirects and `858,361` single-beat `imem` fetches on uncached CoreMark 1.0 (`p0`, `0.4610 CoreMark/MHz`) and `20,466` redirects / `279,062` `imem` beats on uncached Dhrystone 2.2 (`0.1421 DMIPS/MHz`), with `empty_cyc = 1,905,763` (`p1` cached `Base_CacheOn`) to `1,906,883` (`p3` cached `Base_CacheOn`).
- **Combined FE + Cache Optimization Gain**: Activating the Wave 1 64-entry BPU/BTB + 16-entry RAS ([`mosaic_predictor.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_predictor.sv)) + 2-entry 64B fetch line buffer + predecoder ([`mosaic_core.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_core.sv#L2762-L2910)) cuts CoreMark branch redirects by **88.1%** (`54,083 -> 6,460`, `92.6%` accuracy, `19.53 MPKI`) and Dhrystone redirects by **83.2%** (`20,466 -> 3,441`, `87.3%` accuracy, `31.20 MPKI`):
  - **Uncached `p0`**: CoreMark rises **+62.2%** (`0.4610 -> 0.7478 CoreMark/MHz`, `2,169,291 -> 1,337,235` cycles); Dhrystone rises **+38.9%** (`0.1421 -> 0.1974 DMIPS/MHz`, `801,327 -> 576,646` cycles).
  - **Cached `p3` (`64 KB` L1I/L1D, `rv64im`)**: CoreMark rises **+84.7%** vs cached baseline (`0.4413 -> 0.8149 CoreMark/MHz`, `2,266,067 -> 1,227,085` cycles) and Dhrystone rises **+78.1%** (`0.1478 -> 0.2632 DMIPS/MHz`, `770,133 -> 432,533` cycles).
  - **Cached `p3` (`64 KB` L1I/L1D, `rv64gc` + compressed `C`)**: CoreMark reaches **`0.8377 CoreMark/MHz`** at `B0` (`1,193,794` cyc, `IPC=0.2770`, **`0.8391`** at `B1/B2`) and Dhrystone reaches **`0.2713 DMIPS/MHz`** (`419,520` cyc, `IPC=0.2627`).
  - **Cached `p1` (2-wide decode `decode_width=2`, `idec_queue_entries=32`, `8 KB` L1I/L1D, `rv64im`)**: Enables `dual_push=235,272` on CoreMark (`1,171,573` cyc, `IPC=0.2823`, **`0.8536 CoreMark/MHz`**, **+93.4%** vs `p1_Base_CacheOn`) and `dual_push=79,954` on Dhrystone (`419,454` cyc, `IPC=0.2628`, **`0.2714 DMIPS/MHz`**, **+83.6%** vs `p1_Base_CacheOn`).
- **57/57 Spike-Verified Benchmark Matrix**: All 57 runs in [`perf_benchmarks_data.json`](file:///Users/flare/MosaicRV/results/reports/perf_benchmarks_data.json) exited cleanly (`tohost=1`, functional CRCs/checks PASS, zero `lq_mismatch`/`squash_nc`/`squash_under`/`journal_ovf` violations, and exact signature parity with [`golden_spike.json`](file:///Users/flare/MosaicRV/tests/benchmarks/golden_spike.json)).

---

## 2. Benchmark & Profiling Methodology

1. **Unmodified Bare-Metal Sources**:
   - **CoreMark 1.0** ([`tests/benchmarks/vendor/coremark/source.json`](file:///Users/flare/MosaicRV/tests/benchmarks/vendor/coremark/source.json)): Unmodified EEMBC `coremark` revision `1f483d5b8316753a742cbf5590caf5bd0a4e4777` (`core_main.c`, `core_list_join.c`, `core_matrix.c`, `core_state.c`, `core_util.c`), compiled bare-metal (`GCC 16.2.0`, `-O2 -mcmodel=medany -mno-relax -ffreestanding -fno-builtin -nostdlib`) across `coremark_perf` (`seedcrc=0xe9f5`, `crclist=0xe714`, `crcmatrix=0x1fd7`, `crcstate=0x8e3a`, `iters=1`), `coremark_val` (`seedcrc=0x18f2`, `crclist=0xe3c1`, `crcmatrix=0x0747`, `crcstate=0x8d84`, `iters=1`), and `coremark_perf2` (`iters=2`). *(Bare-metal `ITERATIONS=1` prints EEMBC's expected `<10s` warning because RTL simulation intentionally runs fixed iteration counts rather than 10s wall-clock batches.)*
   - **Dhrystone 2.2** ([`tests/benchmarks/vendor/dhrystone/source.json`](file:///Users/flare/MosaicRV/tests/benchmarks/vendor/dhrystone/source.json)): Unmodified `riscv-tests` `benchmarks/dhrystone` (version `C, Version 2.2`, revision `3df703cd52d5f0d8224e3c50bf03c6cb70efff98`), verified for 200 runs (`checks=23 runs=200`).
   - **FP + RVV Suite** ([`tests/benchmarks/port/fp_vec_bench.c`](file:///Users/flare/MosaicRV/tests/benchmarks/port/fp_vec_bench.c)): Five bare-metal RV64GCV kernels (`fp_dgemm_fma`, `fp_div_sqrt_mix`, `vec_uniform_vadd_i32`, `vec_saxpy_f32`, `vec_widen_mul_i16`, `comb=0x79706656cbb33240`) with golden FNV-1a hashes cross-checked against native `spike`.
2. **Metric Formulas** ([`sim/unit/tb_perf_benchmarks.cpp`](file:///Users/flare/MosaicRV/sim/unit/tb_perf_benchmarks.cpp#L543-L568)):
   - `CoreMark/MHz = (1,000,000 * timed_iters) / timed_cycles`
   - `DMIPS/MHz = ((1,000,000 * timed_runs) / timed_cycles) / 1757.0`
   - `IPC = timed_instret / timed_cycles`, `CPI = timed_cycles / timed_instret`, `MPKI = (1000 * br_mispred) / timed_instret`

---

## 3. CoreMark & Dhrystone Progression Across `p0`, `p1`, and `p3`

Data extracted directly from [`perf_benchmarks_data.json`](file:///Users/flare/MosaicRV/results/reports/perf_benchmarks_data.json) (`imem_lat=1`, `dmem_lat=8` unless noted as `lat=1`):

### 3.1 CoreMark 1.0 (`coremark_perf`, `timed_instret=330,730`, `1` iteration)

| Profile | Configuration Stage | ISA | Mode | Timed Cycles | IPC | CPI | CoreMark/MHz | Br Acc / MPKI | FBuf Hit% | Dual Push | Empty Cyc | IMEM Beats | DMEM Beats | Redir |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `p0` | `p0_Base_Legacy` (`fe=0/0, ca=0`) | `rv64im` | `B0` | 2,169,291 | 0.1525 | 6.559 | **0.4610** | `n/a` | 0.0% | 0 | 989,344 | 858,361 | 87,353 | 54,083 |
| `p0` | `p0_FE_FBUF_Only` (`fe=0/1, ca=0`) | `rv64im` | `B0` | 2,122,775 | 0.1558 | 6.418 | **0.4711** | `n/a` | 71.1% | 0 | 800,591 | 234,648 | 87,353 | 54,083 |
| `p0` | `p0_FE_Opt_NoCache` (`fe=1/1, ca=0`) | `rv64im` | `B0` | 1,337,235 | 0.2473 | 4.043 | **0.7478** | 92.6% / 19.53 | 78.1% | 0 | 282,012 | 121,009 | 93,345 | 6,460 |
| `p0` | `p0_FE_Opt_B1_B4` (`fe=1/1, ca=0`) | `rv64im` | `B1` | 1,342,453 | 0.2464 | 4.059 | 0.7449 | 92.6% / 19.53 | 78.4% | 0 | 282,275 | 120,878 | 94,375 | 6,460 |
| `p0` | `p0_FE_Opt_B1_B4` (`fe=1/1, ca=0`) | `rv64im` | `B2` | 1,343,257 | 0.2462 | 4.061 | 0.7445 | 92.6% / 19.53 | 78.4% | 0 | 282,693 | 120,875 | 94,422 | 6,460 |
| `p0` | `p0_FE_Opt_B1_B4` (`fe=1/1, ca=0`) | `rv64im` | `B3` | 1,343,257 | 0.2462 | 4.061 | 0.7445 | 92.6% / 19.53 | 78.4% | 0 | 282,693 | 120,875 | 94,423 | 6,460 |
| `p0` | `p0_FE_Opt_B1_B4` (`fe=1/1, ca=0`) | `rv64im` | `B4` | 1,341,262 | 0.2466 | 4.055 | 0.7456 | 92.6% / 19.53 | 78.2% | 0 | 280,959 | 120,789 | 94,281 | 6,460 |
| `p0` | `p0_FE_Opt_IdealLat1` (`dmem_lat=1`) | `rv64im` | `B0` | 1,006,216 | 0.3287 | 3.042 | **0.9938** | 92.6% / 19.53 | 79.9% | 0 | 280,324 | 101,337 | 92,342 | 6,460 |
| `p1` | `p1_Base_CacheOn` (`fe=0/0, ca=1`) | `rv64im` | `B0` | 2,266,121 | 0.1459 | 6.852 | **0.4413** | `n/a` | 0.0% | 2 | 1,905,763 | 1,776 | 1,232 | 54,121 |
| `p1` | `p1_FE_Opt_NoCache` (`fe=1/1, ca=0`) | `rv64im` | `B0` | 1,304,367 | 0.2536 | 3.944 | **0.7667** | 92.6% / 19.53 | 78.3% | 268,965 | 246,624 | 138,086 | 93,288 | 6,460 |
| `p1` | `p1_FE_Opt_CacheOn` (`fe=1/1, ca=1`) | `rv64im` | `B0` | 1,171,573 | 0.2823 | 3.542 | **0.8536** | 92.7% / 19.53 | 82.1% | 235,272 | 445,070 | 1,752 | 1,443 | 6,460 |
| `p1` | `p1_FE_Opt_CacheOn_IdealLat1` (`lat=1`) | `rv64im` | `B0` | 1,171,580 | 0.2823 | 3.542 | 0.8535 | 92.7% / 19.53 | 82.1% | 234,768 | 441,687 | 1,752 | 1,443 | 6,460 |
| `p3` | `p3_Base_Legacy` (`fe=0/0, ca=0`) | `rv64im` | `B0` | 2,169,291 | 0.1525 | 6.559 | 0.4610 | `n/a` | 0.0% | 0 | 989,344 | 858,361 | 87,353 | 54,083 |
| `p3` | `p3_Base_CacheOn` (`fe=0/0, ca=1`) | `rv64im` | `B0` | 2,266,067 | 0.1459 | 6.852 | 0.4413 | `n/a` | 0.0% | 0 | 1,906,883 | 1,640 | 1,232 | 54,089 |
| `p3` | `p3_FE_Opt_CacheOn` (`fe=1/1, ca=1`) | `rv64im` | `B0` | 1,227,085 | 0.2695 | 3.710 | **0.8149** | 92.7% / 19.53 | 80.4% | 0 | 471,707 | 1,648 | 1,440 | 6,460 |
| `p3` | `p3_Base_Legacy` (`fe=0/0, ca=0`) | `rv64gc` | `B0` | 2,169,265 | 0.1525 | 6.559 | 0.4610 | `n/a` | 0.0% | 0 | 989,355 | 858,413 | 87,353 | 54,083 |
| `p3` | `p3_FE_Opt_NoCache` (`fe=1/1, ca=0`) | `rv64gc` | `B0` | 1,335,104 | 0.2477 | 4.037 | 0.7490 | 92.4% / 20.26 | 82.7% | 0 | 250,515 | 101,694 | 93,256 | 6,702 |
| `p3` | `p3_FE_Opt_CacheOn` (`fe=1/1, ca=1`) | `rv64gc` | `B0` | 1,193,794 | 0.2770 | 3.610 | **0.8377** | 92.3% / 20.40 | 84.2% | 0 | 421,642 | 1,328 | 1,439 | 6,750 |
| `p3` | `p3_FE_Opt_CacheOn_B1_B4` | `rv64gc` | `B2` | 1,191,683 | 0.2775 | 3.603 | **0.8391** | 92.3% / 20.40 | 84.2% | 0 | 420,055 | 1,328 | 1,439 | 6,750 |
| `p3` | `p3_FE_Opt_CacheOn_B1_B4` | `rv64gc` | `B4` | 1,193,576 | 0.2771 | 3.609 | 0.8378 | 92.3% / 20.40 | 84.2% | 0 | 420,344 | 1,328 | 1,439 | 6,750 |

*(Additional CoreMark validation/scaling checks on `p0`: `coremark_val_rv64im` `2,174,198 -> 1,346,556` cyc [`0.4599 -> 0.7426 CoreMark/MHz`]; 2-iteration `coremark_perf2_rv64im` `4,338,891 -> 2,671,307` cyc [`0.4609 -> 0.7487 CoreMark/MHz`, linear scaling].)*

### 3.2 Dhrystone 2.2 (`timed_instret=110,220`, `200` runs)

| Profile | Configuration Stage | ISA | Mode | Timed Cycles | IPC | CPI | DMIPS/MHz | Br Acc / MPKI | FBuf Hit% | Dual Push | Empty Cyc | IMEM Beats | DMEM Beats | Redir |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `p0` | `p0_Base_Legacy` (`fe=0/0, ca=0`) | `rv64im` | `B0` | 801,327 | 0.1375 | 7.270 | **0.1421** | `n/a` | 0.0% | 0 | 341,827 | 279,062 | 42,222 | 20,466 |
| `p0` | `p0_FE_FBUF_Only` (`fe=0/1, ca=0`) | `rv64im` | `B0` | 778,604 | 0.1416 | 7.064 | 0.1462 | `n/a` | 77.9% | 0 | 265,411 | 59,388 | 42,222 | 20,466 |
| `p0` | `p0_FE_Opt_NoCache` (`fe=1/1, ca=0`) | `rv64im` | `B0` | 576,646 | 0.1911 | 5.232 | **0.1974** | 87.3% / 31.20 | 71.2% | 0 | 125,387 | 55,336 | 43,888 | 3,441 |
| `p0` | `p0_FE_Opt_B1_B4` (`fe=1/1, ca=0`) | `rv64im` | `B4` | 575,389 | 0.1916 | 5.220 | 0.1978 | 87.3% / 31.20 | 71.2% | 0 | 123,656 | 55,147 | 43,988 | 3,441 |
| `p0` | `p0_FE_Opt_IdealLat1` (`dmem_lat=1`) | `rv64im` | `B0` | 330,086 | 0.3339 | 2.995 | **0.3449** | 87.3% / 31.20 | 72.1% | 0 | 119,636 | 45,569 | 44,136 | 3,441 |
| `p1` | `p1_Base_CacheOn` (`fe=0/0, ca=1`) | `rv64im` | `B0` | 770,192 | 0.1431 | 6.988 | 0.1478 | `n/a` | 0.0% | 8 | 636,448 | 920 | 2,976 | 20,504 |
| `p1` | `p1_FE_Opt_NoCache` (`fe=1/1, ca=0`) | `rv64im` | `B0` | 577,176 | 0.1910 | 5.237 | 0.1972 | 87.3% / 31.20 | 71.1% | 108,866 | 105,201 | 70,377 | 43,913 | 3,441 |
| `p1` | `p1_FE_Opt_CacheOn` (`fe=1/1, ca=1`) | `rv64im` | `B0` | 419,454 | 0.2628 | 3.806 | **0.2714** | 87.7% / 31.20 | 73.9% | 79,954 | 182,850 | 928 | 2,976 | 3,441 |
| `p3` | `p3_Base_CacheOn` (`fe=0/0, ca=1`) | `rv64im` | `B0` | 770,133 | 0.1431 | 6.987 | 0.1478 | `n/a` | 0.0% | 0 | 641,742 | 896 | 2,912 | 20,472 |
| `p3` | `p3_FE_Opt_CacheOn` (`fe=1/1, ca=1`) | `rv64im` | `B0` | 432,533 | 0.2548 | 3.924 | 0.2632 | 87.4% / 31.20 | 72.8% | 0 | 206,499 | 912 | 2,912 | 3,441 |
| `p3` | `p3_FE_Opt_CacheOn` (`fe=1/1, ca=1`) | `rv64gc` | `B0` | 419,520 | 0.2627 | 3.806 | **0.2713** | 88.8% / 27.61 | 78.9% | 0 | 170,524 | 736 | 2,912 | 3,045 |
| `p3` | `p3_FE_Opt_CacheOn_B1_B4` | `rv64gc` | `B2`/`B3` | 419,623 | 0.2627 | 3.807 | 0.2713 | 88.8% / 27.61 | 79.0% | 0 | 170,446 | 736 | 2,912 | 3,045 |

---

## 4. Floating-Point (`F`/`D`) & Vector (`RVV`) Performance Profiling

1. **5-Kernel Bare-Metal `fp_vec_bench_rv64gcv` (`p3`, `timed_instret=23,122`, `vec_macros=216`, `vec_elems=832`, `vlenb=16`)**:
   - `p3_Base_Legacy` (`fe=0/0, ca=0`): `303,214` cyc, `IPC=0.0763`, `imem=91,187`, `dmem=6,529`, `redir=5,028`
   - `p3_Base_CacheOn` (`fe=0/0, ca=1`): `340,422` cyc, `IPC=0.0679`, `imem=672`, `dmem=1,720`, `empty_cyc=201,090`
   - `p3_FE_Opt_NoCache` (`fe=1/1, ca=0`): `240,889` cyc (**-20.6%** vs `Base_Legacy`), `IPC=0.0960`, `br_acc=89.5%`, `fbuf_hit=89.7%`
   - `p3_FE_Opt_CacheOn` (`fe=1/1, ca=1`): `245,799` cyc (**-27.8%** vs `Base_CacheOn`), `IPC=0.0941`, `br_acc=89.7%`, `fbuf_hit=90.7%`, `imem=664`, `dmem=1,720`
   - `p3_FE_Opt_CacheOn_B4` (`fe=1/1, ca=1, mode=B4`): `244,609` cyc (**-28.1%** vs `Base_CacheOn`), `IPC=0.0945`, `fbuf_hit=91.3%`, `vrep_comp=32`, `bctrl_mode=5`, `bctrl_nonzero_samples=324,473`.
   - *Diagnosis*: `fp_vec_bench` IPC remains `~0.094` because `kernel_fp_div_sqrt_mix` executes dependent iterative `FDIV`/`FSQRT` chains back-to-back, whereas the non-dividing vector/FP datapaths run much faster in isolation below.
2. **Targeted FP & RVV Micro-Kernels (`core.fp_vec_throughput`, [`sim/unit/tb_fp_vec_perf.cpp`](file:///Users/flare/MosaicRV/sim/unit/tb_fp_vec_perf.cpp))**:
   - **Scalar `FADD.D` & `FMADD.D` Sustained Rate (`160` committed ops delta)**: `fadd_delta=150` cycles, `fma_delta=150` cycles (`>= 1.0` sustained FP op/cycle in steady-state unblocked bursts).
   - **8-Lane RVV Parallel Widening (`vwadd.vv` + `vwmul.vv`) on `p2`/`p3` (`lanes=8`, `vlen=128`)**: `lane_quota=1` executes in **`1,824` cycles**; `lane_quota=8` executes in **`732` cycles** (**2.49x** speedup, bit-exact across 16 `int32_t` outputs).
   - **Uniform Vector Representation Compression (`mosaic_vec_rep`, `B4`)**: Disabling `unconv_vrep_en` takes **`581` cycles**; enabling `unconv_vrep_en` takes **`401` cycles** (**1.45x** speedup, `vrep_comp=18`).

---

## 5. Frontend Diagnostic Findings, Coherency Fix & Verification Coverage

1. **Why `fe_fbuf=1` Alone (`fe_bpu=0`) Is Insufficient**: On CoreMark (`p0_FE_FBUF_Only`), the 64B line buffer cuts `imem` beats by **72.7%** (`858,361 -> 234,648`), and lowers `empty_cyc` (`989,344 -> 800,591`) and cycles modestly (`2,169,291 -> 2,122,775`, `-2.1%`), whereas unpredicted taken branches still cause `54,083` pipeline redirects/flushes that discard prefetched fallthrough bytes. Pairing `fe_bpu=1 + fe_fbuf=1` cuts redirects by **88.1%** and drops `empty_cyc` to `282,012` (`1,337,235` cycles).
2. **Write-Back L1D Coherency Fix for `uc_imc_bus_req` (`p3` `rv64gc` `B2..B4`)**: During Wave 4 profiling, enabling `B2..B4` with `cache=1` exposed a store-access fault (`mcause=7`) when `uc_imc_bus_req` bypassed the write-back `u_dcache_path` (`MEM_OWN_IMC`) and filled from stale/zero backing RAM before dirty L1D eviction. Routing `uc_imc_bus_req` through `u_dcache_path` under `cache_en_i == 1` (`uc_dc_imc_inflight_q` lockstep in [`mosaic_core.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_core.sv)) resolved the race and is locked down by check `S6` in [`sim/unit/tb_unconv_core_safety.cpp`](file:///Users/flare/MosaicRV/sim/unit/tb_unconv_core_safety.cpp).
3. **Why `p3` Reports `dual_push=0` While `p1` Reports `dual_push=235,272`**: [`config/geometry/p1.json`](file:///Users/flare/MosaicRV/config/geometry/p1.json) sets `decode_width=2, idec_queue_entries=32` (`MOSAIC_DECODE_WIDTH=2`), whereas [`config/geometry/p0.json`](file:///Users/flare/MosaicRV/config/geometry/p0.json), [`p2.json`](file:///Users/flare/MosaicRV/config/geometry/p2.json), and [`p3.json`](file:///Users/flare/MosaicRV/config/geometry/p3.json) keep `MOSAIC_DECODE_WIDTH=1` frozen. On `p1`, enabling 2-wide decode gains an additional `-55,512` cycles vs single-issue `p3` (`rv64im` cached CoreMark: `1,171,573` vs `1,227,085` cyc) and absorbs `dmem_lat=8` vs `1` identically (`1,171,573` vs `1,171,580` cyc).
4. **Remaining Frontend Opportunity**: Even with `fe_opt=1` and `cache=1`, `empty_cyc` remains `421,642` (`p3` CoreMark `rv64gc`) to `445,070` (`p1` CoreMark `rv64im`), driven primarily by the remaining `6,460–6,750` branch mispredictions (`19.5–20.4 MPKI`, `92.3–92.7%` bimodal accuracy with 64-entry predictor/BTB) and single-issue `p3` decode width.
5. **FE Unit & Mutant Verification**:
   - [`core.fe_bpu_spec`](file:///Users/flare/MosaicRV/sim/unit/tb_core_fe_bpu_spec.cpp): `PASS` on `p0`, `p1`, `p2`, `p3` (`acc=99% cyc=348/3205 fbuf_hit=398 mispred=51 coh=77/132` on `p0`); catches `2/2` FE mutants (`MOSAIC_FE_MUTANT_NO_MISPRED_RECOVER` -> `exit=1, acc=100% cyc=0/3205 fbuf_hit=250076`; `MOSAIC_FE_MUTANT_IBUF_STALE` -> `exit=1, acc=99% cyc=348/3205 fbuf_hit=398`).
   - [`core.fp_vec_throughput`](file:///Users/flare/MosaicRV/sim/unit/tb_fp_vec_perf.cpp): `PASS` on `p2` and `p3`.
   - [`core.perf_benchmarks_smoke`](file:///Users/flare/MosaicRV/sim/unit/tb_perf_benchmarks.cpp): `PASS` on `p0` and `p3`.

---

## 6. Physical Attribution Disclaimer (`docs/validation-plan.md` §10.3)

All CoreMark/MHz, DMIPS/MHz, IPC, CPI, cycle, and bus-beat figures above are **functional RTL simulation results** from Verilator (`5.052`) driving `mosaic_unconv_core_tb` under fixed testbench bus latency (`imem_lat=1`, `dmem_lat=8` or `1`). **Post-route FPGA/ASIC Fmax, WNS/TNS, LUT/FF/BRAM/URAM/DSP utilization, ASIC cell area, and PVT power are UNMEASURED** (Stage 7/8 physical implementation flows have not been run yet); cycle-normalized `*/MHz` numbers cannot be substituted for physical wall-clock MHz until timing closure.
