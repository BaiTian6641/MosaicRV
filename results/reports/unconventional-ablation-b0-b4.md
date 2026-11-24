# Equal-Resource B0–B4 Ablation Study (`unconv.core_ablation`, Wave 7)

## 1. Test Protocol & Equal-Resource Discipline

Measurements come from executing [`sim/unit/tb_unconv_ablation.cpp`](file:///Users/flare/MosaicRV/sim/unit/tb_unconv_ablation.cpp) (`unconv.core_ablation`, task `V-076`) against `mosaic_core` wrapped in `mosaic_unconv_core_tb` (`dut_->cache_en_i = 0`, fixed uncached backing memory). All five modes (`B0`..`B4`) run on the **identical compiled core geometry** reported by `ReadResources(dut)`:

- **Committed machine resources (unchanged across `B0`..`B4`)**: `rob=64`, `iq=8`, `prf=96`, `prf_banks=4`, `clusters=2`, `retire_width=2`, `vlenb=16`.
- **Measured datasets (Wave 7)**:
  - `p0`, `fe_opt=0`: [`ablation_b0_b4_data.json`](file:///Users/flare/MosaicRV/results/reports/ablation_b0_b4_data.json)
  - `p3`, `fe_opt=0` (`8-lane RVV`): [`ablation_b0_b4_p3_data.json`](file:///Users/flare/MosaicRV/results/reports/ablation_b0_b4_p3_data.json)
  - `p0`, `fe_opt=1` (TAGE-L-SC/64b GHR/16b PHR/iBTB/RAS + 64B fetch buffer + fast path): [`ablation_b0_b4_feopt_p0_data.json`](file:///Users/flare/MosaicRV/results/reports/ablation_b0_b4_feopt_p0_data.json)
  - `p3`, `fe_opt=1` (`8-lane RVV` + FE Opt): [`ablation_b0_b4_feopt_p3_data.json`](file:///Users/flare/MosaicRV/results/reports/ablation_b0_b4_feopt_p3_data.json)

### Modes Swept
- `B0_baseline`: All unconventional engines disabled (`lt=0, mpp=0, shadow=0, vrep=0, bctrl=0, spec_off=1`).
- `B1_lt_rc_fus`: Execution fabric (`mosaic_lt_classifier`, `mosaic_tile_rc`, `mosaic_dataflow_fusion`) enabled (`unconv_lt_en_i=1`).
- `B2_mpp_imc_l0`: `B1` + Memory Preview Pipeline (`mosaic_mpp_gate`, `mosaic_preview_token`, `mosaic_imc`, strict per-page `mosaic_tile_l0`).
- `B3_shadow_dvr`: `B2` + bounded non-committing decoupled runahead (`mosaic_shadow_dvr`).
- `B4_vrep_bctrl`: `B3` + exact vector representation + bottleneck controller (`mosaic_vec_rep`, `mosaic_bottleneck_ctrl`).

### Correctness & Bit-Identical Checksums (`RESULT PASS` on all 4 sweeps)
Every `B1..B4` mode matches `B0_baseline` in architectural `sig0`, final data buffer bytes, full committed instruction stream (`pre_park_retires`), and zero runtime safety violations (`lq_mismatch=0`, `squash_nc=0`, `squash_under=0`, `journal_ovf=0`):
- `stride_stream`: `sig0=0x00000000000050d0`, `pre_park_retires=308`
- `indirect_gather`: `sig0=0x0000000000008378`, `pre_park_retires=670`
- `dep_scalar_chain`: `sig0=0xcda7240f9bf7fd45`, `pre_park_retires=452`
- `indep_ilp_mix`: `sig0=0x00000000000038d5`, `pre_park_retires=379`
- `adverse_random_chase`: `sig0=0x000000000000cd64`, `pre_park_retires=379`
- `vec_uniform_and_nonuniform`: `sig0=0x0000000000000008`, `pre_park_retires=35`

---

## 2. Historical, Wave 6 & Wave 7 Comparison (`p0` & `p3`)

| Workload | Legacy `01984226` (`B0 -> B4`, `p0`) | Wave 7 (`B0 -> B4`, `p0`, `fe_opt=0`) | Wave 6 (`B0 -> B4`, `p0`, `fe_opt=1`) | Wave 7 (`B0 -> B4`, `p0`, `fe_opt=1`) |
|---|---:|---:|---:|---:|
| `stride_stream` | `2301 -> 2478` (`+177`, `+7.69%`) | `2301 -> 2478` (`+177`, `+7.69%`) | `1048 -> 1669` (`+621`, `+59.26%`) | `1047 -> 1529` (`+482`, `+46.04%`) |
| `indirect_gather` | `4457 -> 4745` (`+288`, `+6.46%`) | `4457 -> 4602` (`+145`, `+3.25%`) | `1893 -> 2293` (`+400`, `+21.13%`) | `1890 -> 2641` (`+751`, `+39.74%`) |
| `dep_scalar_chain` | `5682 -> 4909` (`-773`, `-13.60%`) | `5682 ->` **`4915`** (`-767`, **`-13.50%`**) | `1075 -> 691` (`-384`, `-35.72%`) | `1075 ->` **`770`** (`-305`, **`-28.37%`**) |
| `indep_ilp_mix` | `1671 -> 3224` (`+1553`, `+92.94%`) | `1671 -> 1779` (`+108`, `+6.46%`) | `770 -> 1004` (`+234`, `+30.39%`) | `769 -> 1039` (`+270`, `+35.11%`) |
| `adverse_random_chase` | `2886 -> 3512` (`+626`, `+21.69%`) | `2886 -> 3104` (`+218`, `+7.55%`) | `1030 -> 1524` (`+494`, `+47.96%`) | `1016 -> 1377` (`+361`, `+35.53%`) |
| `vec_uniform_and_nonuniform` | `1123 -> 1123` (`0`) | `1123 ->` **`661`** (`-462`, **`-41.14%`**) | `1093 -> 631` (`-462`, `-42.27%`) | `1093 ->` **`631`** (`-462`, **`-42.27%`**) |

Notice how Wave 7B further lowers `B0_baseline` cycles under `fe_opt=1` across scalar kernels (`stride_stream 1,048 -> 1,047`, `indirect_gather 1,893 -> 1,890` on `p0` / `1,889 -> 1,886` on `p3`, `indep_ilp_mix 770 -> 769` on `p0` / `769 -> 768` on `p3`, `adverse_random_chase 1,030 -> 1,016` on `p0` / `1,004 -> 990` on `p3`), while Wave 7's `B3`/`B4` throttling cuts uncached `fe_opt=1` `B4` overhead on `stride_stream` (`1,669 -> 1,529` on `p0`, `1,646 -> 1,497` on `p3`) and `adverse_random_chase` (`1,524 -> 1,377` on `p0`, `1,524 -> 1,412` on `p3`). Meanwhile, enabling Wave 7A's strict 1-line-per-4KiB-page Tile-L0 replacement (`page_mode_i=1`) adds explicit page-conflict evictions on uncached (`cache_en_i=0`) multi-page loops (`indirect_gather` / `dep_scalar_chain` `B2`), whereas cached execution ([`perf_benchmarks_data.json`](file:///Users/flare/MosaicRV/results/reports/perf_benchmarks_data.json)) sees strong `B2..B4` gains.

---

## 3. Full Wave 7 `B0..B4` Matrices (`p0` & `p3`, `fe_opt=0` and `fe_opt=1`)

### 3.1 `p0` with `fe_opt=0` ([`ablation_b0_b4_data.json`](file:///Users/flare/MosaicRV/results/reports/ablation_b0_b4_data.json))

| Workload | Mode | Cycles | Delta vs B0 | IMEM Beats | DMEM Beats | LT (L/T) | RC (H/M) | Fusion | MPP (Iss/Drop) | Tok (H/Fb) | L0 (H/Inv) | Shadow PF | VRep Comp | BCtrl (M/NZ) |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `stride_stream` | `B0_baseline` | 2301 | +0 | 864 | 99 | 0/0 | 0/0 | 0 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `stride_stream` | `B1_lt_rc_fus` | 2301 | +0 | 864 | 99 | 1/310 | 9/235 | 2 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `stride_stream` | `B2_mpp_imc_l0` | 2479 | +178 (+7.74%) | 848 | 163 | 1/310 | 9/235 | 2 | 19/191 | 0/19 | 4/1 | 0 | 0 | 0 / 0 |
| `stride_stream` | `B3_shadow_dvr` | 2467 | +166 (+7.21%) | 848 | 163 | 1/310 | 9/235 | 2 | 19/121 | 0/19 | 4/1 | 18 | 0 | 0 / 0 |
| `stride_stream` | `B4_vrep_bctrl` | 2478 | +177 (+7.69%) | 848 | 167 | 234/78 | 9/235 | 2 | 16/120 | 0/16 | 4/1 | 19 | 0 | 3 / 1855 |
| `indirect_gather` | `B0_baseline` | 4457 | +0 | 1578 | 163 | 0/0 | 0/0 | 0 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `indirect_gather` | `B1_lt_rc_fus` | 4457 | +0 | 1578 | 163 | 0/560 | 91/280 | 3 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `indirect_gather` | `B2_mpp_imc_l0` | 4707 | +250 (+5.61%) | 1563 | 279 | 0/567 | 91/287 | 3 | 41/301 | 0/41 | 12/1 | 0 | 0 | 0 / 0 |
| `indirect_gather` | `B3_shadow_dvr` | 4602 | +145 (+3.25%) | 1562 | 280 | 0/567 | 91/287 | 3 | 40/185 | 0/40 | 13/1 | 42 | 0 | 0 / 0 |
| `indirect_gather` | `B4_vrep_bctrl` | 4602 | +145 (+3.25%) | 1562 | 280 | 488/79 | 91/287 | 3 | 40/185 | 0/40 | 13/1 | 42 | 0 | 3 / 4052 |
| `dep_scalar_chain` | `B0_baseline` | 5682 | +0 | 1008 | 101 | 0/0 | 0/0 | 0 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `dep_scalar_chain` | `B1_lt_rc_fus` | 5682 | +0 | 1008 | 101 | 50/405 | 8/189 | 2 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `dep_scalar_chain` | `B2_mpp_imc_l0` | 4932 | -750 (-13.20%) | 1008 | 379 | 50/405 | 8/189 | 2 | 92/171 | 0/92 | 90/1 | 0 | 0 | 0 / 0 |
| `dep_scalar_chain` | `B3_shadow_dvr` | 4916 | -766 (-13.48%) | 1008 | 454 | 50/405 | 8/189 | 2 | 74/162 | 0/74 | 92/2 | 127 | 0 | 0 / 0 |
| `dep_scalar_chain` | `B4_vrep_bctrl` | **4915** | **-767 (-13.50%)** | 1008 | 507 | 377/78 | 8/189 | 2 | 85/168 | 0/85 | 92/2 | 150 | 0 | 3 / 3938 |
| `indep_ilp_mix` | `B0_baseline` | 1671 | +0 | 635 | 67 | 0/0 | 0/0 | 0 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `indep_ilp_mix` | `B1_lt_rc_fus` | 1671 | +0 | 635 | 67 | 0/381 | 15/310 | 0 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `indep_ilp_mix` | `B2_mpp_imc_l0` | 1793 | +122 (+7.30%) | 675 | 111 | 0/381 | 18/307 | 0 | 14/86 | 0/14 | 4/1 | 0 | 0 | 0 / 0 |
| `indep_ilp_mix` | `B3_shadow_dvr` | 1779 | +108 (+6.46%) | 683 | 115 | 0/381 | 15/310 | 0 | 14/77 | 0/14 | 0/1 | 23 | 0 | 0 / 0 |
| `indep_ilp_mix` | `B4_vrep_bctrl` | 1779 | +108 (+6.46%) | 683 | 115 | 0/381 | 15/310 | 0 | 14/77 | 0/14 | 0/1 | 23 | 0 | 0 / 0 |
| `adverse_random_chase` | `B0_baseline` | 2886 | +0 | 919 | 75 | 0/0 | 0/0 | 0 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `adverse_random_chase` | `B1_lt_rc_fus` | 2885 | -1 (-0.03%) | 919 | 75 | 1/382 | 78/141 | 1 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `adverse_random_chase` | `B2_mpp_imc_l0` | 3091 | +205 (+7.10%) | 919 | 163 | 1/382 | 78/141 | 1 | 34/98 | 0/34 | 0/1 | 0 | 0 | 0 / 0 |
| `adverse_random_chase` | `B3_shadow_dvr` | 3104 | +218 (+7.55%) | 919 | 198 | 1/382 | 78/141 | 1 | 29/85 | 0/29 | 0/1 | 51 | 0 | 0 / 0 |
| `adverse_random_chase` | `B4_vrep_bctrl` | 3104 | +218 (+7.55%) | 919 | 198 | 312/72 | 78/141 | 1 | 27/87 | 0/27 | 0/1 | 49 | 0 | 3 / 2508 |
| `vec_uniform_and_nonuniform` | `B0`..`B3` | 1123 | +0 | 74 | 12 | `0/39` (`B1..B3`) | `9/0` (`B1..B3`) | 2 (`B1..B3`) | `0/28` (`B2..B3`) | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `vec_uniform_and_nonuniform` | `B4_vrep_bctrl` | **661** | **-462 (-41.14%)** | 74 | 12 | 8/31 | 9/0 | 2 | 0/28 | 0/0 | 0/0 | 0 | **5** | 3 / 117 |

*Under `p3` with `fe_opt=0` ([`ablation_b0_b4_p3_data.json`](file:///Users/flare/MosaicRV/results/reports/ablation_b0_b4_p3_data.json)), all five scalar workloads preserve identical cycle counts, `dmem_beats`, `L0` hits/invalidations, and `shadow_pf` counts to `p0` (`fe_opt=0`), while `vec_uniform_and_nonuniform` (8-lane RVV) executes in **680 cycles** (`B0..B3`) and **631 cycles** at `B4` (**-49 cycles / -7.21%**, `vrep_comp=5`, `lt_l=6/lt_t=33`, `bctrl_mode=3 / bctrl_nonzero_samples=107`).*

### 3.2 `fe_opt=1` Summary (`p0` & `p3`: [`ablation_b0_b4_feopt_p0_data.json`](file:///Users/flare/MosaicRV/results/reports/ablation_b0_b4_feopt_p0_data.json), [`ablation_b0_b4_feopt_p3_data.json`](file:///Users/flare/MosaicRV/results/reports/ablation_b0_b4_feopt_p3_data.json))

Under Wave 7's `fe_opt=1` (5-table TAGE-L-SC + 64b GHR/16b PHR + 256-entry iBTB + 64B `fe_lbuf` prefill + 2-wide alloc/dispatch + 3-cycle LSU/SQ bypass):

- **`p0` (`fe_opt=1`)**:

| Workload | `B0` | `B1` (`delta`) | `B2` (`delta`) | `B3` (`delta`) | `B4` (`delta`) | Key Mechanism |
|---|---:|---:|---:|---:|---:|---|
| `stride_stream` | 1,047 | 1,047 (+0) | 1,299 (+252) | 1,524 (+477) | 1,529 (+482) | `l0=1/1`, `shpf=27..37`; uncached `dmem 100->154` contention |
| `indirect_gather` | 1,890 | 1,890 (+0) | 2,328 (+438) | 2,737 (+847) | 2,641 (+751) | Multi-page LPP-L0 (`1/2`) + `shpf` (`28..44`) vs uncached `dmem 165->279` |
| `dep_scalar_chain` | 1,075 | 1,075 (+0) | 777 (-298) | **770 (-305, -28.37%)** | **770 (-305, -28.37%)** | Uncached IMC anti-starvation fills LPP-L0 (`l0=86/1`, `dmem 103->67`) + `shpf=13` |
| `indep_ilp_mix` | 769 | 769 (+0) | 985 (+216) | 1,147 (+378) | 1,039 (+270) | High native ILP; `MPP`/`ShadowDVR` DMEM (`68->111`) contends with demand loads |
| `adverse_random_chase` | 1,016 | 1,016 (+0) | 1,413 (+397) | 1,377 (+361) | 1,377 (+361) | Random pointers bypass LPP-L0 (`l0=0/1..2`, `dmem 89->139`) |
| `vec_uniform_and_nonuniform` (`p0`) | 1,093 | 1,093 (+0) | 1,093 (+0) | 1,093 (+0) | **631 (-462, -42.27%)** | `mosaic_vec_rep` compresses 5 uniform segments (`vrep_comp=5`, `bctrl=3/107`) |

- **`p3` (`fe_opt=1`)**:

| Workload | `B0` | `B1` (`delta`) | `B2` (`delta`) | `B3` (`delta`) | `B4` (`delta`) | Key Mechanism |
|---|---:|---:|---:|---:|---:|---|
| `stride_stream` | 1,047 | 1,047 (+0) | 1,263 (+216) | 1,470 (+423) | 1,497 (+450) | Uncached DMEM saturation (`100->150`) under `MPP`/`ShadowDVR` |
| `indirect_gather` | 1,886 | 1,886 (+0) | 2,220 (+334) | 2,737 (+851) | 2,641 (+755) | Multi-page LPP-L0 (`l0_inv=2`) + `shpf` (`24..39`) vs uncached `dmem 165->279` |
| `dep_scalar_chain` | 1,075 | 1,075 (+0) | 779 (-296) | **761 (-314, -29.21%)** | **761 (-314, -29.21%)** | Uncached IMC anti-starvation fills LPP-L0 (`l0=84..85/1`, `dmem 103->65`) + `shpf=15` |
| `indep_ilp_mix` | 768 | 768 (+0) | 984 (+216) | 1,146 (+378) | 1,038 (+270) | High native ILP (`dmem 68->111`) |
| `adverse_random_chase` | 990 | 990 (+0) | 1,331 (+341) | 1,420 (+430) | 1,412 (+422) | Random pointers fail prefetch (`l0=0/1`, `dmem 89->140`) |
| `vec_uniform_and_nonuniform` (`p3`) | 650 | 650 (+0) | 650 (+0) | 650 (+0) | **601 (-49, -7.54%)** | `vrep_comp=5` compresses 8-lane RVV execution (`bctrl=3/77`) |

---

## 4. Honest Causal Attribution & Cached Coherency

1. **Clear Wins**:
   - Under `fe_opt=0`, `B2..B4` deliver `-767` cycles (`-13.50%`) on `dep_scalar_chain`, and `B4` compresses `vec_uniform_and_nonuniform` by `-462` cycles (`-41.14%`) on `p0` and `-49` cycles (`-7.21%`) on `p3`.
   - Under `fe_opt=1`, bounded uncached IMC anti-starvation restores LPP-L0 fill on single-page tight loops (`dep_scalar_chain` **`1,075 -> 770` / `-28.37%`** on `p0` and **`1,075 -> 761` / `-29.21%`** on `p3`, `l0_inv=1`), while `mosaic_vec_rep` retains **`-462` cycles (`-42.27%`)** on `p0` and **`-49` cycles (`-7.54%`)** on `p3`.
2. **Honest Uncached Strict-Page Speculation Cost (`B2..B4`, `cache_en_i = 0`)**:
   - Because `unconv.core_ablation` forces `cache_en_i = 0` (`8`-cycle backing `DMEM`) AND Wave 7A enforces **strict 1-line-per-4KiB-page** LPP-L0 indexing (`page_mode_i=1`) with security zero-scrubbing, multi-page scalar kernels (`stride_stream`, `indirect_gather`, `indep_ilp_mix`, `adverse_random_chase`) trigger uncached 64B line fills (`dmem_beats` `+44%..+169%`) that contend directly with demand loads. When L1D is active (`cache_en_i = 1`, [`perf_benchmarks_data.json`](file:///Users/flare/MosaicRV/results/reports/perf_benchmarks_data.json)), L1D clean-line export supplies LPP-L0 without extra off-core DMEM bursts and `B1..B4` beat `B0` across all 3 cached `p3` workloads (`CoreMark` `270,819 -> 267,488` at `B3`, `Dhrystone` `88,779 -> 80,072` at `B2..B4`, `FP/Vec` `46,083 -> 45,728` at `B4`).

---

## 5. Physical Attribution Disclaimer (`docs/validation-plan.md` §10.3)

All results above are **functional cycle, memory-beat, and microarchitectural event counts** from Verilator (`5.052`) simulation of `mosaic_unconv_core_tb` with fixed testbench bus latency. Per [`docs/validation-plan.md`](file:///Users/flare/MosaicRV/docs/validation-plan.md) §10.3:
- **Post-route FPGA/ASIC Fmax, WNS/TNS, FPGA LUT/FF/BRAM/URAM utilization, ASIC cell area, and PVT switching power are UNMEASURED here** (no Stage 7/8 FPGA or ASIC physical flow was executed).
- Cycle deltas on an equal-resource RTL simulator cannot be substituted for Fmax-adjusted wall-clock speedup or energy efficiency without Stage 7/8 physical implementation closure.
