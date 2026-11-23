# Equal-Resource B0–B4 Ablation Study (`unconv.core_ablation`, Wave 6)

## 1. Test Protocol & Equal-Resource Discipline

Measurements come from executing [`sim/unit/tb_unconv_ablation.cpp`](file:///Users/flare/MosaicRV/sim/unit/tb_unconv_ablation.cpp) (`unconv.core_ablation`, task `V-076`) against `mosaic_core` wrapped in `mosaic_unconv_core_tb` (`dut_->cache_en_i = 0`, fixed uncached backing memory). All five modes (`B0`..`B4`) run on the **identical compiled core geometry** reported by `ReadResources(dut)`:

- **Committed machine resources (unchanged across `B0`..`B4`)**: `rob=64`, `iq=8`, `prf=96`, `prf_banks=4`, `clusters=2`, `retire_width=2`, `vlenb=16`.
- **Measured datasets (Wave 6)**:
  - `p0`, `fe_opt=0`: [`ablation_b0_b4_data.json`](file:///Users/flare/MosaicRV/results/reports/ablation_b0_b4_data.json)
  - `p3`, `fe_opt=0` (`8-lane RVV`): [`ablation_b0_b4_p3_data.json`](file:///Users/flare/MosaicRV/results/reports/ablation_b0_b4_p3_data.json)
  - `p0`, `fe_opt=1` (TAGE-Lite/iBTB/RAS + 64B fetch buffer + fast path): [`ablation_b0_b4_feopt_p0_data.json`](file:///Users/flare/MosaicRV/results/reports/ablation_b0_b4_feopt_p0_data.json)
  - `p3`, `fe_opt=1` (`8-lane RVV` + FE Opt): [`ablation_b0_b4_feopt_p3_data.json`](file:///Users/flare/MosaicRV/results/reports/ablation_b0_b4_feopt_p3_data.json)

### Modes Swept
- `B0_baseline`: All unconventional engines disabled (`lt=0, mpp=0, shadow=0, vrep=0, bctrl=0, spec_off=1`).
- `B1_lt_rc_fus`: Execution fabric (`mosaic_lt_classifier`, `mosaic_tile_rc`, `mosaic_dataflow_fusion`) enabled (`unconv_lt_en_i=1`).
- `B2_mpp_imc_l0`: `B1` + Memory Preview Pipeline (`mosaic_mpp_gate`, `mosaic_preview_token`, `mosaic_imc`, `mosaic_tile_l0`).
- `B3_shadow_dvr`: `B2` + bounded non-committing decoupled runahead (`mosaic_shadow_dvr`).
- `B4_vrep_bctrl`: `B3` + exact vector representation + bottleneck controller (`mosaic_vec_rep`, `mosaic_bottleneck_ctrl`).

### Correctness & Bit-Identical Checksums (`RESULT PASS` on all 4 runs)
Every `B1..B4` mode matches `B0_baseline` in architectural `sig0`, final data buffer bytes, full committed instruction stream (`pre_park_retires`), and zero runtime safety violations (`lq_mismatch=0`, `squash_nc=0`, `squash_under=0`, `journal_ovf=0`):
- `stride_stream`: `sig0=0x00000000000050d0`, `pre_park_retires=308`
- `indirect_gather`: `sig0=0x0000000000008378`, `pre_park_retires=670`
- `dep_scalar_chain`: `sig0=0xcda7240f9bf7fd45`, `pre_park_retires=452`
- `indep_ilp_mix`: `sig0=0x00000000000038d5`, `pre_park_retires=379`
- `adverse_random_chase`: `sig0=0x000000000000cd64`, `pre_park_retires=379`
- `vec_uniform_and_nonuniform`: `sig0=0x0000000000000008`, `pre_park_retires=35`

---

## 2. Historical, Wave 5 & Wave 6 Comparison (`p0` & `p3`)

| Workload | Legacy `01984226` (`B0 -> B4`, `p0`) | Wave 6 (`B0 -> B4`, `p0`, `fe_opt=0`) | Wave 5 (`B0 -> B4`, `p0`, `fe_opt=1`) | Wave 6 (`B0 -> B4`, `p0`, `fe_opt=1`) |
|---|---:|---:|---:|---:|
| `stride_stream` | `2301 -> 2478` (`+177`, `+7.69%`) | `2301 -> 2307` (`+6`, `+0.26%`) | `1149 -> 1902` (`+753`) | **`1048 -> 1669`** (`+621`, `+59.26%`) |
| `indirect_gather` | `4457 -> 4745` (`+288`, `+6.46%`) | `4457 -> 4368` (`-89`, **`-2.00%`**, `B2=-136`) | `2312 -> 2494` (`+182`) | **`1893 -> 2293`** (`+400`, `+21.13%`) |
| `dep_scalar_chain` | `5682 -> 4909` (`-773`, `-13.60%`) | `5682 -> 4932` (`-750`, **`-13.20%`**) | `1177 -> 767` (`-410`) | **`1075 -> 691`** (`-384`, **`-35.72%`**) |
| `indep_ilp_mix` | `1671 -> 3224` (`+1553`, `+92.94%`) | `1671 -> 1765` (`+94`, `+5.63%`) | `839 -> 1127` (`+288`) | **`770 -> 1004`** (`+234`, `+30.39%`) |
| `adverse_random_chase` | `2886 -> 3512` (`+626`, `+21.69%`) | `2886 -> 2652` (`-234`, **`-8.11%`**) | `1218 -> 1724` (`+506`) | **`1030 -> 1524`** (`+494`, `+47.96%`) |
| `vec_uniform_and_nonuniform` | `1123 -> 1123` (`0`) | `1123 -> 661` (`-462`, **`-41.14%`**) | `1094 -> 632` (`-462`) | **`1093 -> 631`** (`-462`, **`-42.27%`**) |

Notice how Wave 6's frontend prefill, dual-WB, 3-cycle LSU/SQ bypass, and 2-wide alloc/dispatch lower `B0_baseline` cycles across scalar kernels (`indirect_gather` `2,312 -> 1,893`, `adverse_random_chase` `1,218 -> 1,030`) while bounded uncached IMC anti-starvation (`uc_imc_starve_q` / `uc_imc_prio_c`) ensures `dep_scalar_chain` reaches **`691` cycles (`-384`, `-35.72%`)** on `p0` and **`682` cycles (`-393`, `-36.56%`)** on `p3` (`-76` / `-82` cycles faster than Wave 5 `B4`).

---

## 3. Full Current `B0..B4` Matrices (`p0` & `p3`, `fe_opt=0` and `fe_opt=1`)

### 3.1 `p0` with `fe_opt=0` ([`ablation_b0_b4_data.json`](file:///Users/flare/MosaicRV/results/reports/ablation_b0_b4_data.json))

| Workload | Mode | Cycles | Delta vs B0 | IMEM Beats | DMEM Beats | LT (L/T) | RC (H/M) | Fusion | MPP (Iss/Drop) | Tok (H/Fb) | L0 (H/Inv) | Shadow PF | VRep Comp | BCtrl (M/NZ) |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `stride_stream` | `B0_baseline` | 2301 | +0 | 864 | 99 | 0/0 | 0/0 | 0 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `stride_stream` | `B1_lt_rc_fus` | 2301 | +0 | 864 | 99 | 1/310 | 9/235 | 2 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `stride_stream` | `B2_mpp_imc_l0` | 2421 | +120 (+5.22%) | 864 | 115 | 1/310 | 9/235 | 2 | 20/194 | 0/16 | 0/1 | 0 | 0 | 0 / 0 |
| `stride_stream` | `B3_shadow_dvr` | 2307 | +6 (+0.26%) | 808 | 195 | 1/312 | 9/235 | 0 | 9/191 | 0/9 | 16/1 | 103 | 0 | 0 / 0 |
| `stride_stream` | `B4_vrep_bctrl` | 2307 | +6 (+0.26%) | 808 | 195 | 239/73 | 9/235 | 0 | 9/191 | 0/9 | 16/1 | 103 | 0 | 3 / 1764 |
| `indirect_gather` | `B0_baseline` | 4457 | +0 | 1578 | 163 | 0/0 | 0/0 | 0 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `indirect_gather` | `B1_lt_rc_fus` | 4457 | +0 | 1578 | 163 | 0/560 | 91/280 | 3 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `indirect_gather` | `B2_mpp_imc_l0` | 4321 | -136 (-3.05%) | 1526 | 172 | 0/575 | 91/295 | 3 | 87/245 | 0/16 | 23/1 | 0 | 0 | 0 / 0 |
| `indirect_gather` | `B3_shadow_dvr` | 4350 | -107 (-2.40%) | 1512 | 214 | 0/577 | 91/297 | 3 | 98/230 | 0/16 | 27/1 | 5 | 0 | 0 / 0 |
| `indirect_gather` | `B4_vrep_bctrl` | 4368 | -89 (-2.00%) | 1519 | 217 | 0/575 | 91/295 | 3 | 44/288 | 0/17 | 26/1 | 5 | 0 | 0 / 0 |
| `dep_scalar_chain` | `B0_baseline` | 5682 | +0 | 1008 | 101 | 0/0 | 0/0 | 0 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `dep_scalar_chain` | `B1_lt_rc_fus` | 5682 | +0 | 1008 | 101 | 50/405 | 8/189 | 2 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `dep_scalar_chain` | `B2_mpp_imc_l0` | 4932 | -750 (-13.20%) | 1008 | 27 | 50/405 | 8/189 | 2 | 92/171 | 0/16 | 90/1 | 0 | 0 | 0 / 0 |
| `dep_scalar_chain` | `B3_shadow_dvr` | 4932 | -750 (-13.20%) | 1008 | 33 | 50/405 | 8/189 | 2 | 88/175 | 0/16 | 90/2 | 6 | 0 | 0 / 0 |
| `dep_scalar_chain` | `B4_vrep_bctrl` | 4932 | -750 (-13.20%) | 1008 | 35 | 50/405 | 8/189 | 2 | 20/243 | 0/16 | 90/2 | 6 | 0 | 0 / 0 |
| `indep_ilp_mix` | `B0_baseline` | 1671 | +0 | 635 | 67 | 0/0 | 0/0 | 0 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `indep_ilp_mix` | `B1_lt_rc_fus` | 1671 | +0 | 635 | 67 | 0/381 | 15/310 | 0 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `indep_ilp_mix` | `B2_mpp_imc_l0` | 1761 | +90 (+5.39%) | 659 | 79 | 0/381 | 15/310 | 0 | 12/82 | 0/12 | 0/1 | 0 | 0 | 0 / 0 |
| `indep_ilp_mix` | `B3_shadow_dvr` | 1765 | +94 (+5.63%) | 659 | 142 | 0/381 | 15/310 | 0 | 12/82 | 0/12 | 0/1 | 76 | 0 | 0 / 0 |
| `indep_ilp_mix` | `B4_vrep_bctrl` | 1765 | +94 (+5.63%) | 659 | 142 | 0/381 | 15/310 | 0 | 12/82 | 0/12 | 0/1 | 76 | 0 | 0 / 0 |
| `adverse_random_chase` | `B0_baseline` | 2886 | +0 | 919 | 75 | 0/0 | 0/0 | 0 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `adverse_random_chase` | `B1_lt_rc_fus` | 2885 | -1 (-0.03%) | 919 | 75 | 1/382 | 78/141 | 1 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `adverse_random_chase` | `B2_mpp_imc_l0` | 3061 | +175 (+6.06%) | 899 | 105 | 1/382 | 78/141 | 1 | 38/90 | 0/38 | 8/1 | 0 | 0 | 0 / 0 |
| `adverse_random_chase` | `B3_shadow_dvr` | 2653 | -233 (-8.07%) | 814 | 139 | 1/382 | 78/141 | 1 | 50/63 | 0/20 | 38/1 | 25 | 0 | 0 / 0 |
| `adverse_random_chase` | `B4_vrep_bctrl` | 2652 | -234 (-8.11%) | 814 | 139 | 281/103 | 78/141 | 1 | 48/65 | 0/20 | 38/1 | 25 | 0 | 3 / 1811 |
| `vec_uniform_and_nonuniform` | `B0`..`B3` | 1123 | +0 | 74 | 12 | `0/39` (`B1..B3`) | `9/0` (`B1..B3`) | 2 (`B1..B3`) | `0/28` (`B2..B3`) | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `vec_uniform_and_nonuniform` | `B4_vrep_bctrl` | **661** | **-462 (-41.14%)** | 74 | 12 | 8/31 | 9/0 | 2 | 0/28 | 0/0 | 0/0 | 0 | **5** | 3 / 117 |

*Under `p3` with `fe_opt=0` ([`ablation_b0_b4_p3_data.json`](file:///Users/flare/MosaicRV/results/reports/ablation_b0_b4_p3_data.json)), all five scalar workloads preserve identical cycle counts, `dmem_beats`, `L0` hits, and `shadow_pf` counts to `p0` (`fe_opt=0`), while `vec_uniform_and_nonuniform` (8-lane RVV) executes in **680 cycles** (`B0..B3`) and **631 cycles** at `B4` (**-49 cycles / -7.21%**, `vrep_comp=5`, `lt_l=6/lt_t=33`, `bctrl_mode=3 / bctrl_nonzero_samples=107`).*

### 3.2 `fe_opt=1` Summary (`p0` & `p3`: [`ablation_b0_b4_feopt_p0_data.json`](file:///Users/flare/MosaicRV/results/reports/ablation_b0_b4_feopt_p0_data.json), [`ablation_b0_b4_feopt_p3_data.json`](file:///Users/flare/MosaicRV/results/reports/ablation_b0_b4_feopt_p3_data.json))

Under Wave 6's `fe_opt=1` (24-entry TAGE + 256-entry iBTB + 64B `fe_lbuf` prefill + 2-wide alloc/dispatch + 3-cycle LSU/SQ bypass), `B0` baseline scalar cycles drop sharply and `imem_beats` fall to `18–24`:

- **`p0` (`fe_opt=1`)**:

| Workload | `B0` | `B1` (`delta`) | `B2` (`delta`) | `B3` (`delta`) | `B4` (`delta`) | Key Mechanism |
|---|---:|---:|---:|---:|---:|---|
| `stride_stream` | 1,048 | 1,048 (+0) | 1,246 (+198) | 1,674 (+626) | 1,669 (+621) | `l0_inv=1`, `shpf=29`; uncached `dmem 100->169` contention |
| `indirect_gather` | 1,893 | 1,893 (+0) | 2,072 (+179) | 2,390 (+497) | 2,293 (+400) | `L0` (`40/1`) + `shpf` (`33`), outweighed by `dmem 165->224` speculative traffic |
| `dep_scalar_chain` | 1,075 | 1,075 (+0) | 697 (-378) | **691 (-384, -35.72%)** | **691 (-384, -35.72%)** | Uncached IMC anti-starvation fills `L0` (`89/1`, `dmem 103->52`) + `shpf=37` |
| `indep_ilp_mix` | 770 | 770 (+0) | 896 (+126) | 1,004 (+234) | 1,004 (+234) | High native ILP; `MPP`/`ShadowDVR` DMEM (`68->94`) contends with demand loads |
| `adverse_random_chase` | 1,030 | 1,030 (+0) | 1,305 (+275) | 1,524 (+494) | 1,524 (+494) | Random pointers fail prefetch (`l0=0/1`, `dmem 89->153`) |
| `vec_uniform_and_nonuniform` (`p0`) | 1,093 | 1,093 (+0) | 1,093 (+0) | 1,093 (+0) | **631 (-462, -42.27%)** | `mosaic_vec_rep` compresses 5 uniform segments (`vrep_comp=5`, `bctrl=3/107`) |

- **`p3` (`fe_opt=1`)**:

| Workload | `B0` | `B1` (`delta`) | `B2` (`delta`) | `B3` (`delta`) | `B4` (`delta`) | Key Mechanism |
|---|---:|---:|---:|---:|---:|---|
| `stride_stream` | 1,048 | 1,048 (+0) | 1,174 (+126) | 1,638 (+590) | 1,646 (+598) | Uncached DMEM saturation (`100->167`) under `MPP`/`ShadowDVR` |
| `indirect_gather` | 1,889 | 1,889 (+0) | 2,023 (+134) | 2,375 (+486) | 2,288 (+399) | `L0` (`38/1`) + `shpf` (`34`) vs uncached `dmem 165->224` contention |
| `dep_scalar_chain` | 1,075 | 1,075 (+0) | 699 (-376) | **682 (-393, -36.56%)** | **682 (-393, -36.56%)** | Uncached IMC anti-starvation fills `L0` (`85/1`, `dmem 103->52`) + `shpf=33` |
| `indep_ilp_mix` | 769 | 769 (+0) | 895 (+126) | 1,003 (+234) | 1,003 (+234) | High native ILP (`dmem 68->94`) |
| `adverse_random_chase` | 1,004 | 1,004 (+0) | 1,255 (+251) | 1,524 (+520) | 1,524 (+520) | Random pointers bypass `L0` (`l0=0/1`, `dmem 89->154`) |
| `vec_uniform_and_nonuniform` (`p3`) | 650 | 650 (+0) | 650 (+0) | 650 (+0) | **601 (-49, -7.54%)** | `vrep_comp=5` compresses 8-lane RVV execution (`bctrl=3/77`) |

---

## 4. Honest Causal Attribution & Cached Coherency

1. **Clear Wins**:
   - Under `fe_opt=0`, `B2..B4` deliver strong reductions on `dep_scalar_chain` (`-750` cycles, `-13.20%`), `indirect_gather` (`-136` at `B2` / `-89` at `B4`), `adverse_random_chase` (`-234` at `B4` / `-8.11%`), and `vec_uniform_and_nonuniform` (`-462` / `-41.14%` on `p0`, `-49` / `-7.21%` on `p3`).
   - Under `fe_opt=1`, bounded uncached IMC anti-starvation (`uc_imc_starve_q` / `uc_imc_prio_c`) restores Tile-L0 fill on tight loops (`dep_scalar_chain` **`1,075 -> 691` / `-35.72%`** on `p0` and **`1,075 -> 682` / `-36.56%`** on `p3`, `l0_inv=1`), while `mosaic_vec_rep` retains **`-462` cycles (`-42.27%`)** on `p0` and **`-49` cycles (`-7.54%`)** on `p3`.
2. **Honest Uncached Speculation Overhead (`B2..B4`, `fe_opt=1`)**:
   - Because `unconv.core_ablation` forces `cache_en_i = 0` (`8`-cycle backing `DMEM`), speculative `MPP` and `ShadowDVR` prefetches (`dmem_beats +38–73%`) compete on the single uncached bus against fast 3-cycle-LSU demand loads (`+234` to `+626` cycles on `stride_stream`, `indirect_gather`, `indep_ilp_mix`, `adverse_random_chase`). In contrast, when `cache_en_i = 1` (see [`perf_benchmarks_data.json`](file:///Users/flare/MosaicRV/results/reports/perf_benchmarks_data.json)), `p3` `B1..B4` beat `B0` across all 3 cached application workloads (`CoreMark` `279,465 -> 275,742` at `B3` / `275,926` at `B4`, `Dhrystone` `94,745 -> 94,371` at `B1` / `94,406` at `B4`, `FP/Vec` `46,359 -> 45,945` at `B4`), and `unconv_spec_off_i` provides the single-switch disable when speculative DMEM traffic is unwanted.

---

## 5. Physical Attribution Disclaimer (`docs/validation-plan.md` §10.3)

All results above are **functional cycle, memory-beat, and microarchitectural event counts** from Verilator (`5.052`) simulation of `mosaic_unconv_core_tb` with fixed testbench bus latency. Per [`docs/validation-plan.md`](file:///Users/flare/MosaicRV/docs/validation-plan.md) §10.3:
- **Post-route FPGA/ASIC Fmax, WNS/TNS, FPGA LUT/FF/BRAM/URAM utilization, ASIC cell area, and PVT switching power are UNMEASURED here** (no Stage 7/8 FPGA or ASIC physical flow was executed).
- Cycle deltas on an equal-resource RTL simulator cannot be substituted for Fmax-adjusted wall-clock speedup or energy efficiency without Stage 7/8 physical implementation closure.
