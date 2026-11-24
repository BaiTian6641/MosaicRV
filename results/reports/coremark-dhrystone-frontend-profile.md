# CoreMark 1.0, Dhrystone 2.2, FP/RVV & Frontend Microarchitecture Profile (Wave 7)

## 1. Executive Summary

- All **57 benchmark runs** across `p0`, `p1`, and `p3` pass with **57/57 exact Spike golden signature matches** ([`tests/benchmarks/golden_spike.json`](file:///Users/flare/MosaicRV/tests/benchmarks/golden_spike.json)) and zero safety invariant violations (`lq_mismatch=0`, `squash_nc=0`, `squash_under=0`, `journal_ovf=0`), stored in [`perf_benchmarks_data.json`](file:///Users/flare/MosaicRV/results/reports/perf_benchmarks_data.json) (ZERO QEMU used).
- Building atop Wave 6's >1.15 IPC baseline, Wave 7 delivers a **5-table TAGE-L-SC** predictor with **64-bit GHR / 16-bit PHR** ([`mosaic_predictor.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_predictor.sv)), **0-cycle post-redirect frontend recovery**, **branch-1 dual-retire**, **registered wakeup bypasses**, **producer-consumer cluster co-steering**, `operand_held_q` dispatch holding ([`mosaic_dispatch.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_dispatch.sv)), and **L1D clean-line export into strict 1-line-per-4KiB-page Tile-L0** ([`mosaic_l1_cache_path.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_l1_cache_path.sv), [`mosaic_tile_l0.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_tile_l0.sv)), with **zero regressions across all 37 `p1` and `p3` benchmark runs**:
  - **`p1` (`rv64im`, Cached + FE Opt, `B0`)**:
    - CoreMark 1.0: IPC `1.17894 ->` **`1.21642`** (**+3.18%** vs Wave 6; `+103.59%` vs Wave 5 `0.59748`; `+330.90%` vs Wave 4 `0.28230`), CoreMark/MHz `3.56466 ->` **`3.67797`**, cycles `280,532 -> 271,889`, `empty_cyc 13,341 -> 11,818`, `fbuf_hit_rate 99.51%`.
    - Dhrystone 2.2: IPC `1.16096 ->` **`1.23747`** (**+6.59%** vs Wave 6; `+140.52%` vs Wave 5 `0.51450`; `+370.93%` vs Wave 4 `0.26277`), DMIPS/MHz `1.19898 ->` **`1.27800`**, cycles `94,939 -> 89,069`, `br_acc 97.88% ->` **`99.24%`** (`MPKI 5.36 ->` **`1.93`**, `-64.0%`).
  - **`p3` (`rv64gc`, Cached + FE Opt)**:
    - CoreMark 1.0 (`B0`): IPC `1.18344 ->` **`1.22122`** (**+3.19%** vs Wave 6), CoreMark/MHz **`3.69250`**, cycles `279,465 -> 270,819`, `fbuf_hit_rate 99.89%`, `empty_cyc 11,989 -> 10,247`. Peaks at **`B3`: `267,488` cycles (`1.23643` IPC / `3.73848` CoreMark/MHz, +3.09% vs Wave 6)**, with `B2` at `267,514` cycles (`1.23631` IPC, `l0_hit=23,050`) and `B4` at `267,670` cycles (`1.23559` IPC / `3.73594` CoreMark/MHz).
    - Dhrystone 2.2 (`B0`): IPC `1.16333 ->` **`1.24151`** (**+6.72%** vs Wave 6), DMIPS/MHz **`1.28218`**, cycles `94,745 -> 88,779`, `br_acc 97.83% ->` **`99.22%`** (`MPKI 5.37 ->` **`1.94`**). With L1D clean-line export feeding strict per-page Tile-L0, **`B2`/`B3`/`B4` surge to `80,072` cycles (`1.37651` IPC / `1.42160` DMIPS/MHz, CPI `0.7265`, +17.90% vs Wave 6 `94,406` / +173.0% vs Wave 5 / +423.9% vs Wave 4 `0.26273`)** with `l0_hit=18,027..18,028` and `l0_inv=1,772..1,775`.
  - **`p3` (`rv64gcv`, FP + 8-lane RVV)**:
    - `fp_vec_bench_rv64gcv` (`CacheOn + FE Opt`): `B0` IPC `0.49876 -> 0.50175` (`46,359 -> 46,083` cycles, `+0.60%` vs Wave 6); **`B4` Peak**: `45,945 ->` **`45,728` cycles (`0.50564` IPC**, `+0.47%` vs Wave 6, `+434.90%` vs Wave 4 `0.09453`, `l0_hit=1,102`, `vrep_comp=32`); uncached `FE Opt` (`B0`): `43,345 -> 43,159` cycles (**`0.53574` IPC**, `+0.43%` vs Wave 6).
- **Uncached (`cache=0`) Strict Page-Line Tradeoff**: While `p0` uncached `FE Opt` `B0` improves CoreMark (`0.47388 -> 0.47602` IPC) and Dhrystone (`0.30705 -> 0.30927` IPC; `B4`: `0.31732` IPC, `+3.35%` vs Wave 6), enabling `B2..B4` on uncached multi-page CoreMark (`p0_FE_Opt_B1_B4`, `cache=0`) trades `-8.46%` (`B2`, `762,478` cyc) to `-16.55%` (`B4`, `836,262` cyc) because Wave 7A enforces **strict 1-line-per-4KiB-page** Tile-L0 replacement with zero-scrubbing (`l0_inv=289..457`) over a single uncached backing DMEM bus (`dmem_beats 88,242 -> 110,985`). When L1D is active (`p3`, `cache=1`), clean-line exports prevent uncached DMEM amplification and `B2..B4` cleanly beat `B0`.

---

## 2. Benchmark & Profiling Methodology

- **Harness & DUT**: Verilator simulation of `mosaic_core` inside `mosaic_unconv_core_tb` via [`sim/unit/tb_perf_benchmarks.cpp`](file:///Users/flare/MosaicRV/sim/unit/tb_perf_benchmarks.cpp) and [`tools/run_perf_benchmarks.py`](file:///Users/flare/MosaicRV/tools/run_perf_benchmarks.py).
- **Golden Verification**: All 7 ELFs (`coremark_perf_rv64im`, `coremark_val_rv64im`, `coremark_perf2_rv64im`, `dhrystone_rv64im`, `coremark_perf_rv64gc`, `dhrystone_rv64gc`, `fp_vec_bench_rv64gcv`) are cross-checked word-for-word against pre-recorded Spike signatures in [`tests/benchmarks/golden_spike.json`](file:///Users/flare/MosaicRV/tests/benchmarks/golden_spike.json). Zero QEMU binaries are invoked anywhere.
- **Bus Model**: Fixed testbench backing memory latency `imem_lat=1`, `dmem_lat=8` (plus `dmem_lat=1` ideal-memory sensitivity sweeps on `p0`/`p1`).

---

## 3. CoreMark & Dhrystone Progression Across `p0`, `p1`, and `p3`

### 3.1 CoreMark 1.0 (`coremark_perf`, `timed_instret=330,730`, `1` iteration)

| Config (`label` / `elf`) | Profile | Cache | FE Opt | Wave 6 IPC | Wave 7 Cycles | Wave 7 IPC | Wave 7 CPI | CoreMark/MHz | Br Acc % | MPKI | FBuf Hit % | IMEM Beats | DMEM Beats |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `p0_Base_Legacy` (`rv64im`) | `p0` | 0 | 0 | 0.15246 | 2,169,291 | 0.15246 | 6.5591 | 0.46098 | — | — | — | 858,361 | 87,353 |
| `p0_FE_FBUF_Only` (`rv64im`) | `p0` | 0 | `fbuf=1` | 0.29966 | 1,106,341 | 0.29894 | 3.3451 | 0.90388 | — | — | 99.26% | 32,127 | 87,353 |
| `p0_FE_Opt_NoCache` (`rv64im`) | `p0` | 0 | 1 | 0.47388 | 694,783 | 0.47602 | 2.1008 | 1.43930 | 97.66% | 6.20 | 98.98% | 20,962 | 88,247 |
| `p0_FE_Opt_B1` (`rv64im`) | `p0` | 0 | 1 (`B1`) | 0.47385 | 694,722 | 0.47606 | 2.1006 | 1.43942 | 97.66% | 6.20 | 98.97% | 20,969 | 88,242 |
| `p0_FE_Opt_B4` (`rv64im`) | `p0` | 0 | 1 (`B4`) | 0.47391 | 836,262 | 0.39549 | 2.5285 | 1.19580 | 97.66% | 6.19 | 98.98% | 21,064 | 110,985 |
| `p0_FE_Opt_IdealLat1` (`rv64im`) | `p0` | 0 | 1 | 0.89965 | 363,369 | 0.91018 | 1.0987 | 2.75202 | 97.66% | 6.21 | 98.98% | 19,718 | 87,843 |
| `p1_Base_CacheOn` (`rv64im`) | `p1` | 1 | 0 | 0.18534 | 1,784,479 | 0.18534 | 5.3956 | 0.56039 | — | — | — | 1,832 | 1,232 |
| `p1_FE_Opt_NoCache` (`rv64im`) | `p1` | 0 | 1 | 0.48855 | 673,761 | 0.49087 | 2.0372 | 1.48421 | 97.70% | 6.10 | 98.98% | 22,355 | 88,324 |
| `p1_FE_Opt_CacheOn` (`rv64im`) | `p1` | 1 | 1 | 1.17894 | 271,889 | **1.21642** | 0.8221 | **3.67797** | 97.70% | 6.15 | 99.51% | 1,872 | 1,295 |
| `p1_FE_Opt_CacheOn_IdealLat1` (`rv64im`) | `p1` | 1 | 1 | 1.18189 | 271,400 | 1.21861 | 0.8206 | 3.68460 | 97.70% | 6.14 | 99.51% | 1,864 | 1,296 |
| `p3_Base_CacheOn` (`rv64im`) | `p3` | 1 | 0 | 0.18535 | 1,784,399 | 0.18535 | 5.3953 | 0.56041 | — | — | — | 1,680 | 1,232 |
| `p3_FE_Opt_NoCache` (`rv64gc`) | `p3` | 0 | 1 | 0.48918 | 672,753 | 0.49161 | 2.0341 | 1.48643 | 97.75% | 5.96 | 99.53% | 7,536 | 88,336 |
| `p3_FE_Opt_CacheOn` (`rv64im`) | `p3` | 1 | 1 | 1.17867 | 272,008 | 1.21588 | 0.8224 | 3.67636 | 97.69% | 6.14 | 99.51% | 1,704 | 1,305 |
| `p3_FE_Opt_CacheOn` (`rv64gc`) | `p3` | 1 | 1 | 1.18344 | 270,819 | **1.22122** | 0.8189 | **3.69250** | 97.75% | 5.98 | 99.89% | 1,352 | 1,294 |
| `p3_FE_Opt_CacheOn_B1` (`rv64gc`) | `p3` | 1 | 1 (`B1`) | 1.19931 | 268,601 | 1.23131 | 0.8121 | 3.72299 | 97.75% | 5.98 | 99.89% | 1,352 | 1,303 |
| `p3_FE_Opt_CacheOn_B2` (`rv64gc`) | `p3` | 1 | 1 (`B2`) | 1.19812 | 267,514 | 1.23631 | 0.8089 | 3.73812 | 97.75% | 5.98 | 99.89% | 1,352 | 1,303 |
| `p3_FE_Opt_CacheOn_B3` (`rv64gc`) | `p3` | 1 | 1 (`B3`) | 1.19942 | **267,488** | **1.23643** | **0.8088** | **3.73848** | 97.75% | 5.98 | 99.88% | 1,352 | 1,342 |
| `p3_FE_Opt_CacheOn_B4` (`rv64gc`) | `p3` | 1 | 1 (`B4`) | 1.19862 | 267,670 | **1.23559** | 0.8093 | **3.73594** | 97.75% | 5.98 | 99.89% | 1,352 | 1,336 |

*Additional `rv64im` CoreMark checks at `p0_FE_Opt_NoCache`: `coremark_val_rv64im` (`699,118` cycles, `0.47343` IPC, `1.43037` CoreMark/MHz, `br_acc=97.54%`) and 2-iteration `coremark_perf2_rv64im` (`1,383,690` cycles, `0.47806` IPC, `1.44541` CoreMark/MHz, `br_acc=98.03%`, `MPKI=4.36`).*

### 3.2 Dhrystone 2.2 (`timed_instret=110,220`, `200` runs)

| Config (`label` / `elf`) | Profile | Cache | FE Opt | Wave 6 IPC | Wave 7 Cycles | Wave 7 IPC | Wave 7 CPI | DMIPS/MHz | Br Acc % | MPKI | FBuf Hit % | IMEM Beats | DMEM Beats |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `p0_Base_Legacy` (`rv64im`) | `p0` | 0 | 0 | 0.13755 | 801,327 | 0.13755 | 7.2702 | 0.14205 | — | — | — | 279,062 | 42,222 |
| `p0_FE_FBUF_Only` (`rv64im`) | `p0` | 0 | `fbuf=1` | 0.22022 | 500,497 | 0.22022 | 4.5409 | 0.22743 | — | — | 97.85% | 30,060 | 42,222 |
| `p0_FE_Opt_NoCache` (`rv64im`) | `p0` | 0 | 1 | 0.30705 | 356,388 | 0.30927 | 3.2334 | 0.31940 | 99.20% | 1.96 | 96.87% | 18,453 | 42,309 |
| `p0_FE_Opt_B4` (`rv64im`) | `p0` | 0 | 1 (`B4`) | 0.30702 | 347,352 | 0.31732 | 3.1514 | 0.32771 | 99.20% | 1.96 | 96.86% | 18,461 | 41,975 |
| `p0_FE_Opt_IdealLat1` (`rv64im`) | `p0` | 0 | 1 | 0.90274 | 119,114 | 0.92533 | 1.0807 | 0.95564 | 99.21% | 1.95 | 96.83% | 18,319 | 42,284 |
| `p1_Base_CacheOn` (`rv64im`) | `p1` | 1 | 0 | 0.18304 | 602,160 | 0.18304 | 5.4633 | 0.18904 | — | — | — | 928 | 2,976 |
| `p1_FE_Opt_CacheOn` (`rv64im`) | `p1` | 1 | 1 | 1.16096 | 89,069 | **1.23747** | 0.8081 | **1.27800** | 99.24% | 1.93 | 98.09% | 920 | 2,976 |
| `p3_Base_Legacy` (`rv64gc`) | `p3` | 0 | 0 | 0.13758 | 801,124 | 0.13758 | 7.2684 | 0.14209 | — | — | — | 341,777 | 42,222 |
| `p3_FE_Opt_NoCache` (`rv64gc`) | `p3` | 0 | 1 | 0.31035 | 352,953 | 0.31228 | 3.2023 | 0.32251 | 99.20% | 1.97 | 96.90% | 14,524 | 41,916 |
| `p3_FE_Opt_CacheOn` (`rv64im`) | `p3` | 1 | 1 | 1.16347 | 88,863 | 1.24034 | 0.8062 | 1.28096 | 99.22% | 1.93 | 98.08% | 904 | 2,912 |
| `p3_FE_Opt_CacheOn` (`rv64gc`) | `p3` | 1 | 1 | 1.16333 | 88,779 | **1.24151** | 0.8055 | **1.28218** | 99.22% | 1.94 | 99.17% | 752 | 2,912 |
| `p3_FE_Opt_CacheOn_B1` (`rv64gc`) | `p3` | 1 | 1 (`B1`) | 1.16794 | 88,629 | 1.24361 | 0.8041 | 1.28435 | 99.22% | 1.94 | 99.17% | 752 | 2,920 |
| `p3_FE_Opt_CacheOn_B2` (`rv64gc`) | `p3` | 1 | 1 (`B2`) | 1.16751 | **80,072** | **1.37651** | **0.7265** | **1.42160** | 99.22% | 1.94 | 99.17% | 752 | 2,928 |
| `p3_FE_Opt_CacheOn_B3` (`rv64gc`) | `p3` | 1 | 1 (`B3`) | 1.16751 | **80,072** | **1.37651** | **0.7265** | **1.42160** | 99.22% | 1.94 | 99.17% | 752 | 2,928 |
| `p3_FE_Opt_CacheOn_B4` (`rv64gc`) | `p3` | 1 | 1 (`B4`) | 1.16751 | **80,072** | **1.37651** | **0.7265** | **1.42160** | 99.22% | 1.94 | 99.17% | 752 | 2,928 |

---

## 4. Floating-Point (`F`/`D`) & Vector (`RVV`) Performance Profiling

`fp_vec_bench_rv64gcv` (`timed_instret=23,122`, `p3` with `vlenb=16`, `lanes=8`) continues scaling in Wave 7:

| Config | Cache | FE Opt | Mode | Wave 6 Cycles | Wave 6 IPC | Wave 7 Cycles | Wave 7 IPC | Wave 7 CPI | Gain vs Wave 6 | Br Acc % | MPKI | IMEM Beats | DMEM Beats |
|---|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `p3_Base_Legacy` | 0 | 0 | `B0` | 303,121 | 0.07628 | 303,121 | 0.07628 | 13.1096 | +0.00% | — | — | 173,324 | 6,529 |
| `p3_Base_CacheOn` | 1 | 0 | `B0` | 305,115 | 0.07578 | 305,115 | 0.07578 | 13.1959 | +0.00% | — | — | 800 | 1,720 |
| `p3_FE_Opt_NoCache` | 0 | 1 | `B0` | 43,345 | 0.53344 | **43,159** | **0.53574** | **1.8666** | **+0.43%** | 96.40% | 10.77 | 1,679 | 6,584 |
| `p3_FE_Opt_CacheOn` | 1 | 1 | `B0` | 46,359 | 0.49876 | 46,083 | 0.50175 | 1.9930 | **+0.60%** | 96.49% | 10.68 | 760 | 1,720 |
| `p3_FE_Opt_CacheOn` | 1 | 1 | `B1` | 46,203 | 0.50044 | 46,081 | 0.50177 | 1.9929 | +0.26% | 96.49% | 10.68 | 760 | 1,720 |
| `p3_FE_Opt_CacheOn` | 1 | 1 | `B2` | 46,175 | 0.50075 | 46,032 | 0.50230 | 1.9908 | +0.31% | 96.49% | 10.68 | 760 | 1,720 |
| `p3_FE_Opt_CacheOn` | 1 | 1 | `B3` | 46,249 | 0.49995 | 46,032 | 0.50230 | 1.9908 | +0.47% | 96.49% | 10.68 | 760 | 1,782 |
| `p3_FE_Opt_CacheOn` | 1 | 1 | `B4` | 45,945 | 0.50325 | **45,728** | **0.50564** | **1.9777** | **+0.47%** | 96.49% | 10.68 | 760 | 1,785 |

On `fp_vec_bench_rv64gcv` (`p3_FE_Opt_CacheOn`), enabling `B4` reduces cycles from `46,083` to **`45,728`** (`rc=8,471/5,621`, `fus=1,337`, `mpp=1,169/2,473`, `l0=1,102/504`, `shpf=431`, `vrep=32`, `bctrl=1/89,605`) while maintaining `fbuf_hit_rate=99.72%` and `dual_push=22,244`.

---

## 5. Wave 7 Improvements Summary

1. **Phase 7A — Strict Per-Thread 1-Line-Per-4KiB-Page Tile-L0 & L1D Coherence ([`mosaic_tile_l0.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_tile_l0.sv), [`mosaic_l1_cache_path.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_l1_cache_path.sv), [`mosaic_core.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_core.sv), [`mosaic_smt_core.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_smt_core.sv), [`mosaic_fused_dualcore.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_fused_dualcore.sv))**:
   - Strict `page_mode_i=1` 1-line-per-4KiB-page enforcement (`pa[15:12]`), domain isolation (`hart_id`, `priv`, `virt`, `vmid`, `asid`, `perm_gen`, `owner_gen`), speculative-vs-committed eviction protection, PLRU pin protection, zero-leak payload/metadata scrubbing (`inv_page_i`, `inv_l1_evict_i`, `spec_squash_i`), L1D clean-line export & eviction invalidation, and registered L1D external-write `CBO_FLUSH` snoop invalidation. Proven by [`formal/tile_l0_security.sby`](file:///Users/flare/MosaicRV/formal/tile_l0_security.sby) and [`sim/unit/tb_core_tile_l0_security.cpp`](file:///Users/flare/MosaicRV/sim/unit/tb_core_tile_l0_security.cpp) (`checks=8`, 4 negative security mutants killed).
2. **Phase 7B — Frontend & Backend IPC ([`mosaic_predictor.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_predictor.sv), [`mosaic_fetch.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_fetch.sv), [`mosaic_dispatch.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_dispatch.sv), [`mosaic_core.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_core.sv))**:
   - 5-table `512`-entry TAGE-L-SC with 64-bit GHR / 16-bit PHR and 32-entry loop predictor (`Dhrystone` `br_acc 97.83% -> 99.22%`, `MPKI 5.37 -> 1.94`), 0-cycle post-redirect recovery (`!(fe_fast_fetch_en_i && fe_bpu_en_i && !arb_sys_redirect && cluster_settled)`), branch-1 dual-retire, registered wakeup bypasses, producer-consumer cluster co-steering (`co_steer_match_c`), `operand_held_q` dispatch readiness hold, and `uc_imc_bus` / Shadow-DVR throttling (`uc_imc_bus_squashed_q`, `uc_imc_cancel_*`).
3. **Phase 7C — Project Chimera Security & Coherent Complex ([`mosaic_chimera_cbc.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_chimera_cbc.sv), [`mosaic_chimera_microvm.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_chimera_microvm.sv), [`mosaic_chimera_top.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_chimera_top.sv), [`mosaic_chimera_complex.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_chimera_complex.sv))**:
   - Cross-page physical-page CBC invalidation + zero-scrubbing (`MOSAIC_CHIMERA_MUTANT_CBC_NO_SCRUB` killed), MicroVM idle scrubbing, 4-line IBUF with cross-page fill guard and `FAULT_PARSE_UNDEF` retry for incomplete fetch windows, and coherent Core+Chimera complex (`CHIMERA_MMIO_BASE = MOSAIC_CLINT_BASE`).

*(See [`wave7-architecture-security-ipc-report.md`](file:///Users/flare/MosaicRV/results/reports/wave7-architecture-security-ipc-report.md) for the complete mutant, formal, and acceptance gate matrices.)*

---

## 6. Physical Attribution Disclaimer (`docs/validation-plan.md` §10.3)

All CoreMark/MHz, DMIPS/MHz, IPC, CPI, cycle, and bus-beat figures above are **functional RTL simulation results** from Verilator (`5.052`) driving `mosaic_unconv_core_tb` under fixed testbench bus latency (`imem_lat=1`, `dmem_lat=8` or `1`). Per [`docs/validation-plan.md`](file:///Users/flare/MosaicRV/docs/validation-plan.md) §10.3:
- **Post-route FPGA/ASIC Fmax, WNS/TNS, LUT/FF/BRAM/URAM/DSP utilization, ASIC cell area, and PVT switching power are UNMEASURED** (Stage 7/8 physical synthesis, place-and-route, and timing closure flows have not been executed).
- Cycle-normalized `*/MHz` metrics cannot be substituted for physical wall-clock MHz, silicon area, or energy efficiency until Stage 7/8 physical closure.
