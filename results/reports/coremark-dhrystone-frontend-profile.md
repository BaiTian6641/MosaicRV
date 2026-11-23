# CoreMark 1.0, Dhrystone 2.2, FP/RVV & Frontend Microarchitecture Profile (Wave 6)

## 1. Executive Summary

- All **57 benchmark runs** across `p0`, `p1`, and `p3` pass with **57/57 exact Spike golden signature matches** ([`tests/benchmarks/golden_spike.json`](file:///Users/flare/MosaicRV/tests/benchmarks/golden_spike.json)) and zero safety invariant violations (`lq_mismatch=0`, `squash_nc=0`, `squash_under=0`, `journal_ovf=0`), stored in [`perf_benchmarks_data.json`](file:///Users/flare/MosaicRV/results/reports/perf_benchmarks_data.json) (ZERO QEMU used).
- Compared to the Wave 5 baseline, Wave 6 single-core IPC optimizations (6A: non-blocking MSHR + 24-entry TAGE + 256-entry iBTB with non-cancelling periodic GHR hash + 16-entry 64B `fe_lbuf` with prefill; 6B: dual-port bank-conflict-free PRF WB + dual-retire + fast WB candidates; 6C: 3-cycle LSU/LQ + SQ-fwd bypass + 2-wide alloc/dispatch + `CLU+MEM` + `wu0`/`wu1` forwarding + early store allocation with partial-squash fill gating) roughly **double cached single-core CoreMark and Dhrystone IPC** well past `1.15 IPC` across both `p1` and `p3` with **zero IPC regressions across all 57 runs**:
  - **`p1` (`rv64im`, Cached + FE Opt)**:
    - CoreMark 1.0: IPC `0.59748 -> 1.17894` (**+97.32%** vs Wave 5; **+317.62%** vs Wave 4 `0.28230`), CoreMark/MHz `1.80655 -> 3.56466`, cycles `553,540 -> 280,532`, `br_acc` `95.54% -> 97.81%` (`MPKI 11.92 -> 5.84`), `fbuf_hit_rate 93.49% -> 99.53%`, `empty_cyc -> 13,341`.
    - Dhrystone 2.2: IPC `0.51450 -> 1.16096` (**+125.65%** vs Wave 5; **+341.82%** vs Wave 4 `0.26277`), DMIPS/MHz `0.53136 -> 1.19898`, cycles `214,226 -> 94,939`, `br_acc` `94.28% -> 97.88%` (`MPKI 14.47 -> 5.36`).
  - **`p3` (`rv64gc`, Cached + FE Opt)**:
    - CoreMark 1.0 (`B0`): IPC `0.60243 -> 1.18344` (**+96.44%** vs Wave 5; **+327.17%** vs Wave 4 `0.27704`), CoreMark/MHz `1.82152 -> 3.57827`, cycles `548,991 -> 279,465`, `br_acc` `95.66% -> 97.83%` (`MPKI 11.52 -> 5.75`), `fbuf_hit_rate 92.24% -> 99.90%`, `empty_cyc 94,511 -> 11,989`. Peaks at **`B3`: `275,742` cycles (`1.19942` IPC / `3.62658` CoreMark/MHz, +98.62% vs Wave 5)**, with `B4`: `275,926` cycles (`1.19862` IPC / `3.62416` CoreMark/MHz, +98.48% vs Wave 5).
    - Dhrystone 2.2 (`B0`): IPC `0.50426 -> 1.16333` (**+130.70%** vs Wave 5; **+342.79%** vs Wave 4 `0.26273`), DMIPS/MHz `0.52078 -> 1.20144`, cycles `218,577 -> 94,745`, `br_acc` `94.15% -> 97.83%` (`MPKI 14.48 -> 5.37`). Peaks at **`B1`: `94,371` cycles (`1.16794` IPC / `1.20620` DMIPS/MHz)**, with `B2..B4`: `94,406` cycles (`1.16751` IPC / `1.20575` DMIPS/MHz, **+130.56%** vs Wave 5).
  - **`p3` (`rv64gcv`, FP + 8-lane RVV)**:
    - `fp_vec_bench_rv64gcv` (`CacheOn + FE Opt`, `B0`): IPC `0.42185 -> 0.49876` (**+18.23%** vs Wave 5; **+430.20%** vs Wave 4 `0.09407`), cycles `54,811 -> 46,359`; **`B4`**: `54,034 -> 45,945` cycles (**`0.50325` IPC**, **+17.61%** vs Wave 5, **+432.37%** vs Wave 4 `0.09453`); uncached `FE Opt` (`B0`): IPC `0.44234 -> 0.53344` (**+20.60%** vs Wave 5, **+455.72%** vs Wave 4 `0.09599`, `43,345` cycles).

---

## 2. Benchmark & Profiling Methodology

- **Harness & DUT**: Verilator simulation of `mosaic_core` inside `mosaic_unconv_core_tb` via [`sim/unit/tb_perf_benchmarks.cpp`](file:///Users/flare/MosaicRV/sim/unit/tb_perf_benchmarks.cpp) and [`tools/run_perf_benchmarks.py`](file:///Users/flare/MosaicRV/tools/run_perf_benchmarks.py).
- **Golden Verification**: All 7 ELFs (`coremark_perf_rv64im`, `coremark_val_rv64im`, `coremark_perf2_rv64im`, `dhrystone_rv64im`, `coremark_perf_rv64gc`, `dhrystone_rv64gc`, `fp_vec_bench_rv64gcv`) are cross-checked word-for-word against pre-recorded Spike signatures in [`tests/benchmarks/golden_spike.json`](file:///Users/flare/MosaicRV/tests/benchmarks/golden_spike.json). Zero QEMU binaries are invoked anywhere.
- **Bus Model**: Fixed testbench backing memory latency `imem_lat=1`, `dmem_lat=8` (plus `dmem_lat=1` ideal-memory sensitivity sweeps on `p0`/`p1`).

---

## 3. CoreMark & Dhrystone Progression Across `p0`, `p1`, and `p3`

### 3.1 CoreMark 1.0 (`coremark_perf`, `timed_instret=330,730`, `1` iteration)

| Config (`label` / `elf`) | Profile | Cache | FE Opt | Wave 5 IPC | Wave 6 Cycles | Wave 6 IPC | Wave 6 CPI | CoreMark/MHz | Br Acc % | MPKI | FBuf Hit % | IMEM Beats | DMEM Beats |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `p0_Base_Legacy` (`rv64im`) | `p0` | 0 | 0 | 0.15246 | 2,169,291 | 0.15246 | 6.5591 | 0.46098 | — | — | — | 858,361 | 87,353 |
| `p0_FE_FBUF_Only` (`rv64im`) | `p0` | 0 | `fbuf=1` | 0.24565 | 1,103,699 | 0.29966 | 3.3372 | 0.90604 | — | — | 99.26% | 32,094 | 87,353 |
| `p0_FE_Opt_NoCache` (`rv64im`) | `p0` | 0 | 1 | 0.36208 | 697,924 | 0.47388 | 2.1103 | 1.43282 | 97.76% | 5.94 | 98.99% | 20,675 | 88,456 |
| `p0_FE_Opt_B4` (`rv64im`) | `p0` | 0 | 1 (`B4`) | 0.36224 | 697,871 | 0.47391 | 2.1101 | 1.43293 | 97.76% | 5.94 | 98.99% | 20,681 | 88,558 |
| `p0_FE_Opt_IdealLat1` (`rv64im`) | `p0` | 0 | 1 | 0.59284 | 367,622 | 0.89965 | 1.1115 | 2.72018 | 97.76% | 5.94 | 99.01% | 19,482 | 88,016 |
| `p1_Base_CacheOn` (`rv64im`) | `p1` | 1 | 0 | 0.18534 | 1,784,479 | 0.18534 | 5.3956 | 0.56039 | — | — | — | 1,832 | 1,232 |
| `p1_FE_Opt_NoCache` (`rv64im`) | `p1` | 0 | 1 | 0.36326 | 676,957 | 0.48855 | 2.0469 | 1.47720 | 97.79% | 5.85 | 99.00% | 21,995 | 88,507 |
| `p1_FE_Opt_CacheOn` (`rv64im`) | `p1` | 1 | 1 | 0.59748 | 280,532 | **1.17894** | 0.8482 | **3.56466** | 97.81% | 5.84 | 99.53% | 1,824 | 1,465 |
| `p1_FE_Opt_CacheOn_IdealLat1` (`rv64im`) | `p1` | 1 | 1 | 0.59845 | 279,831 | 1.18189 | 0.8461 | 3.57359 | 97.81% | 5.84 | 99.53% | 1,824 | 1,479 |
| `p3_Base_CacheOn` (`rv64im`) | `p3` | 1 | 0 | 0.18535 | 1,784,399 | 0.18535 | 5.3953 | 0.56041 | — | — | — | 1,680 | 1,232 |
| `p3_FE_Opt_NoCache` (`rv64gc`) | `p3` | 0 | 1 | 0.36447 | 676,090 | 0.48918 | 2.0442 | 1.47909 | 97.83% | 5.74 | 99.61% | 6,473 | 88,482 |
| `p3_FE_Opt_CacheOn` (`rv64im`) | `p3` | 1 | 1 | 0.59763 | 280,597 | 1.17867 | 0.8484 | 3.56383 | 97.80% | 5.84 | 99.53% | 1,664 | 1,467 |
| `p3_FE_Opt_CacheOn` (`rv64gc`) | `p3` | 1 | 1 | 0.60243 | 279,465 | **1.18344** | 0.8450 | **3.57827** | 97.83% | 5.75 | 99.90% | 1,328 | 1,468 |
| `p3_FE_Opt_CacheOn_B3` (`rv64gc`) | `p3` | 1 | 1 (`B3`) | 0.60387 | **275,742** | **1.19942** | **0.8337** | **3.62658** | 97.83% | 5.75 | 99.91% | 1,328 | 1,476 |
| `p3_FE_Opt_CacheOn_B4` (`rv64gc`) | `p3` | 1 | 1 (`B4`) | 0.60391 | 275,926 | **1.19862** | 0.8343 | **3.62416** | 97.83% | 5.75 | 99.90% | 1,328 | 1,474 |

*Additional `rv64im` CoreMark checks at `p0_FE_Opt_NoCache`: `coremark_val_rv64im` (`702,011` cycles, `0.47148` IPC, `1.42448` CoreMark/MHz, `br_acc=97.64%`) and 2-iteration `coremark_perf2_rv64im` (`1,391,368` cycles, `0.47542` IPC, `1.43743` CoreMark/MHz, `br_acc=97.95%`).*

### 3.2 Dhrystone 2.2 (`timed_instret=110,220`, `200` runs)

| Config (`label` / `elf`) | Profile | Cache | FE Opt | Wave 5 IPC | Wave 6 Cycles | Wave 6 IPC | Wave 6 CPI | DMIPS/MHz | Br Acc % | MPKI | FBuf Hit % | IMEM Beats | DMEM Beats |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `p0_Base_Legacy` (`rv64im`) | `p0` | 0 | 0 | 0.13755 | 801,327 | 0.13755 | 7.2702 | 0.14205 | — | — | — | 279,062 | 42,222 |
| `p0_FE_FBUF_Only` (`rv64im`) | `p0` | 0 | `fbuf=1` | 0.18576 | 500,497 | 0.22022 | 4.5409 | 0.22743 | — | — | 97.85% | 30,058 | 42,222 |
| `p0_FE_Opt_NoCache` (`rv64im`) | `p0` | 0 | 1 | 0.23054 | 358,970 | 0.30705 | 3.2569 | 0.31710 | 97.83% | 5.35 | 97.24% | 18,366 | 42,498 |
| `p0_FE_Opt_IdealLat1` (`rv64im`) | `p0` | 0 | 1 | 0.48006 | 122,095 | 0.90274 | 1.1077 | 0.93231 | 97.83% | 5.35 | 96.87% | 18,314 | 42,755 |
| `p1_Base_CacheOn` (`rv64im`) | `p1` | 1 | 0 | 0.18304 | 602,160 | 0.18304 | 5.4633 | 0.18904 | — | — | — | 928 | 2,976 |
| `p1_FE_Opt_CacheOn` (`rv64im`) | `p1` | 1 | 1 | 0.51450 | 94,939 | **1.16096** | 0.8614 | **1.19898** | 97.88% | 5.36 | 98.41% | 920 | 2,976 |
| `p3_Base_Legacy` (`rv64gc`) | `p3` | 0 | 0 | 0.13758 | 801,124 | 0.13758 | 7.2684 | 0.14209 | — | — | — | 341,777 | 42,222 |
| `p3_FE_Opt_NoCache` (`rv64gc`) | `p3` | 0 | 1 | 0.23694 | 355,147 | 0.31035 | 3.2222 | 0.32052 | 97.82% | 5.38 | 97.18% | 14,434 | 42,097 |
| `p3_FE_Opt_CacheOn` (`rv64im`) | `p3` | 1 | 1 | 0.51502 | 94,734 | 1.16347 | 0.8595 | 1.20158 | 97.83% | 5.36 | 98.40% | 904 | 2,912 |
| `p3_FE_Opt_CacheOn` (`rv64gc`) | `p3` | 1 | 1 | 0.50426 | 94,745 | 1.16333 | 0.8596 | 1.20144 | 97.83% | 5.37 | 99.31% | 752 | 2,912 |
| `p3_FE_Opt_CacheOn_B1` (`rv64gc`) | `p3` | 1 | 1 (`B1`) | 0.50637 | **94,371** | **1.16794** | **0.8562** | **1.20620** | 97.83% | 5.37 | 99.31% | 752 | 2,920 |
| `p3_FE_Opt_CacheOn_B4` (`rv64gc`) | `p3` | 1 | 1 (`B4`) | 0.50637 | 94,406 | 1.16751 | 0.8565 | 1.20575 | 97.82% | 5.38 | 99.31% | 752 | 2,920 |

---

## 4. Floating-Point (`F`/`D`) & Vector (`RVV`) Performance Profiling

`fp_vec_bench_rv64gcv` (`timed_instret=23,122`, `p3` with `vlenb=16`, `lanes=8`) continues scaling in Wave 6:

| Config | Cache | FE Opt | Mode | Wave 5 Cycles | Wave 5 IPC | Wave 6 Cycles | Wave 6 IPC | Wave 6 CPI | Gain vs Wave 5 | Br Acc % | MPKI | IMEM Beats | DMEM Beats |
|---|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `p3_Base_Legacy` | 0 | 0 | `B0` | 303,121 | 0.07628 | 303,121 | 0.07628 | 13.1096 | +0.00% | — | — | 173,324 | 6,529 |
| `p3_Base_CacheOn` | 1 | 0 | `B0` | 305,115 | 0.07578 | 305,115 | 0.07578 | 13.1959 | +0.00% | — | — | 800 | 1,720 |
| `p3_FE_Opt_NoCache` | 0 | 1 | `B0` | 52,272 | 0.44234 | **43,345** | **0.53344** | **1.8746** | **+20.60%** | 96.98% | 9.04 | 1,296 | 6,569 |
| `p3_FE_Opt_CacheOn` | 1 | 1 | `B0` | 54,811 | 0.42185 | 46,359 | 0.49876 | 2.0050 | **+18.23%** | 97.03% | 9.04 | 744 | 1,720 |
| `p3_FE_Opt_CacheOn` | 1 | 1 | `B1` | 54,313 | 0.42572 | 46,203 | 0.50044 | 1.9982 | **+17.55%** | 97.03% | 9.04 | 744 | 1,720 |
| `p3_FE_Opt_CacheOn` | 1 | 1 | `B2` | 54,491 | 0.42433 | 46,175 | 0.50075 | 1.9970 | **+18.01%** | 97.03% | 9.04 | 744 | 1,720 |
| `p3_FE_Opt_CacheOn` | 1 | 1 | `B3` | 54,338 | 0.42552 | 46,249 | 0.49995 | 2.0002 | **+17.49%** | 97.03% | 9.04 | 744 | 1,720 |
| `p3_FE_Opt_CacheOn` | 1 | 1 | `B4` | 54,034 | 0.42792 | **45,945** | **0.50325** | **1.9871** | **+17.61%** | 97.03% | 9.04 | 744 | 1,720 |

On `fp_vec_bench_rv64gcv` (`p3_FE_Opt_CacheOn`), enabling `B4` improves cycles from `46,359` to `45,945` (`rc=8,425/5,678`, `fus=1,157`, `mpp=2,223`, `shpf=7`, `vrep=32`) while maintaining `br_acc=97.03%`, `MPKI=9.04`, `fbuf_hit_rate=99.78%`, and `dual_push=22,064`.

---

## 5. Wave 6 Frontend & Single-Core IPC Improvements + Verification

1. **Wave 6A — Frontend & Fetch Supply ([`mosaic_predictor.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_predictor.sv), [`mosaic_fetch.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_fetch.sv), [`mosaic_core.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_core.sv))**:
   - Expanded TAGE/BTB capacity (24-entry TAGE + 256-entry indirect BTB) and fixed a periodic-history XOR cancellation bug in `q_ibtb_idx`/`u_ibtb_idx` (`ghr[7:0] ^ ghr[15:8]` collapsed to `0` on branch history periods dividing 8; replaced with a non-cancelling 3-term hash). Combined with the 16-entry 64B `fe_lbuf` with prefill, `br_acc` rose to **`97.83%`** (`MPKI=5.75`), `fbuf_hit_rate` reached **`99.90%`**, and `empty_cyc` on `p3` CoreMark `rv64gc` dropped from `94,511` to **`11,989` (-87.3%)**.
2. **Wave 6B — Dual-Port PRF Writeback & Dual Retire ([`mosaic_wb_arbiter.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_wb_arbiter.sv), [`mosaic_prf.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_prf.sv), [`mosaic_retire.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_retire.sv))**:
   - Concurrent 2-writeback commit per cycle (`u0` + `u1`) without single-port structural stalls, paired with 2-wide in-order retirement and fast WB candidate bypass.
3. **Wave 6C — 2-Wide Alloc/Dispatch & Low-Latency LSU/SQ Bypass ([`mosaic_dispatch.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_dispatch.sv), [`mosaic_rename.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_rename.sv), [`mosaic_rob.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_rob.sv), [`mosaic_iq.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_iq.sv), [`mosaic_l1_cache_path.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_l1_cache_path.sv), [`mosaic_store_queue.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_store_queue.sv), [`mosaic_load_queue.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_load_queue.sv))**:
   - 2-wide rename/alloc/dispatch with `CLU+MEM` heterogeneity, `wu0`/`wu1` result forwarding, 3-cycle L1D load/LQ path + SQ-to-load bypass, and early store allocation (`st_pend`) with partial-squash/squash-cycle fill gating.
4. **Live Wave 6 Spec & Negative Controls ([`core.ipc_wave6_spec`](file:///Users/flare/MosaicRV/sim/unit/tb_core_ipc_wave6.cpp))**:
   - `RESULT PASS` on both `p3` (`ibtb_mispred=16 cyc=1885/3674 b4_cyc=1894`) and `p1` (`ibtb_mispred=16 cyc=734/2523 b4_cyc=743`).
   - Catches all 4 targeted negative-control mutants on `p3` (`rc=1`): `MOSAIC_WB_MUTANT_DUAL_BANK_CLOBBER`, `MOSAIC_PRED_MUTANT_NO_IBTB`, `MOSAIC_CORE_MUTANT_EARLY_STORE_DROP_FILL`, and `MOSAIC_FE_MUTANT_IBUF_STALE`.

---

## 6. Physical Attribution Disclaimer (`docs/validation-plan.md` §10.3)

All CoreMark/MHz, DMIPS/MHz, IPC, CPI, cycle, and bus-beat figures above are **functional RTL simulation results** from Verilator (`5.052`) driving `mosaic_unconv_core_tb` under fixed testbench bus latency (`imem_lat=1`, `dmem_lat=8` or `1`). Per [`docs/validation-plan.md`](file:///Users/flare/MosaicRV/docs/validation-plan.md) §10.3:
- **Post-route FPGA/ASIC Fmax, WNS/TNS, LUT/FF/BRAM/URAM/DSP utilization, ASIC cell area, and PVT power are UNMEASURED** (Stage 7/8 physical synthesis, place-and-route, and timing closure flows have not been executed).
- Cycle-normalized `*/MHz` metrics cannot be substituted for physical wall-clock MHz, silicon area, or energy efficiency until Stage 7/8 physical closure.
