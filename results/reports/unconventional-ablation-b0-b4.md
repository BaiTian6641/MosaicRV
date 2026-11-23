# Equal-Resource B0–B4 Ablation Study (`unconv.core_ablation`)

## 1. Test Protocol & Equal-Resource Discipline

Measurements come from executing [`sim/unit/tb_unconv_ablation.cpp`](file:///Users/flare/MosaicRV/sim/unit/tb_unconv_ablation.cpp) (`unconv.core_ablation`, task `V-076`) against `mosaic_core` wrapped in `mosaic_unconv_core_tb` (`dut_->cache_en_i = 0`, fixed uncached backing memory). All five modes (`B0`..`B4`) run on the **identical compiled core geometry** reported by `ReadResources(dut)`:

- **Committed machine resources (unchanged across `B0`..`B4`)**: `rob=64`, `iq=8`, `prf=96`, `prf_banks=4`, `clusters=2`, `retire_width=2`, `vlenb=16`.
- **Measured datasets (current `master`, post-Wave-1..4 & Option A coherent WB-L1D fix)**:
  - `p0`, `fe_opt=0`: [`ablation_b0_b4_data.json`](file:///Users/flare/MosaicRV/results/reports/ablation_b0_b4_data.json)
  - `p3`, `fe_opt=0` (`8-lane RVV`): [`ablation_b0_b4_p3_data.json`](file:///Users/flare/MosaicRV/results/reports/ablation_b0_b4_p3_data.json)
  - `p0`, `fe_opt=1` (BPU/BTB/RAS + 64B fetch buffer enabled): [`ablation_b0_b4_feopt_p0_data.json`](file:///Users/flare/MosaicRV/results/reports/ablation_b0_b4_feopt_p0_data.json)
  - `p3`, `fe_opt=1` (`8-lane RVV` + FE Opt): [`ablation_b0_b4_feopt_p3_data.json`](file:///Users/flare/MosaicRV/results/reports/ablation_b0_b4_feopt_p3_data.json)

### Modes Swept
- `B0_baseline`: All unconventional engines disabled (`lt=0, mpp=0, shadow=0, vrep=0, bctrl=0, spec_off=1`).
- `B1_lt_rc_fus`: Execution fabric (`mosaic_lt_classifier`, `mosaic_tile_rc`, `mosaic_dataflow_fusion`) enabled (`unconv_lt_en_i=1`).
- `B2_mpp_imc_l0`: `B1` + Memory Preview Pipeline (`mosaic_mpp_gate`, `mosaic_preview_token`, `mosaic_imc`, `mosaic_tile_l0`).
- `B3_shadow_dvr`: `B2` + bounded non-committing decoupled runahead (`mosaic_shadow_dvr`).
- `B4_vrep_bctrl`: `B3` + exact vector representation + bottleneck controller (`mosaic_vec_rep`, `mosaic_bottleneck_ctrl`).

### Correctness & Bit-Identical Checksums (`checks=120, failures=0`)
Every `B1..B4` mode matches `B0_baseline` in architectural `sig0`, final data buffer bytes, full committed instruction stream (`pre_park_retires`), and zero runtime safety violations (`lq_mismatch=0`, `squash_nc=0`, `squash_under=0`, `journal_ovf=0`):
- `stride_stream`: `sig0=0x00000000000050d0`, `pre_park_retires=308`
- `indirect_gather`: `sig0=0x0000000000008378`, `pre_park_retires=670`
- `dep_scalar_chain`: `sig0=0xcda7240f9bf7fd45`, `pre_park_retires=452`
- `indep_ilp_mix`: `sig0=0x00000000000038d5`, `pre_park_retires=379`
- `adverse_random_chase`: `sig0=0x000000000000cd64`, `pre_park_retires=379`
- `vec_uniform_and_nonuniform`: `sig0=0x0000000000000008`, `pre_park_retires=35`

---

## 2. Historical Comparison (`01984226` vs. Current `master` `p0`, `fe_opt=0`)

Before the Wave 1–4 fixes (`mosaic_l1_cache_path` / bypass, `vec_rep` wiring, and MSHR/IMC contention cleanup), commit `01984226` exhibited severe `B4` regressions and `0` vector speedup:

| Workload | Legacy `01984226` (`B0 -> B4`, `p0`) | Current `master` (`B0 -> B4`, `p0`, `fe_opt=0`) | Current `master` (`B0 -> B4`, `p0`, `fe_opt=1`) |
|---|---:|---:|---:|
| `stride_stream` | `2301 -> 2478` (`+177`, `+7.69%`) | `2301 -> 2302` (`+1`, `+0.04%`) | `1282 -> 1286` (`+4`, `+0.31%`) |
| `indirect_gather` | `4457 -> 4745` (`+288`, `+6.46%`) | `4457 -> 4391` (`-66`, `-1.48%`, `B3=-4.24%`) | `2672 -> 2467` (`-205`, **`-7.67%`**) |
| `dep_scalar_chain` | `5682 -> 4909` (`-773`, `-13.60%`) | `5682 -> 4917` (`-765`, **`-13.46%`**) | `3806 -> 3818` (`+12`, `+0.32%`) |
| `indep_ilp_mix` | `1671 -> 3224` (`+1553`, `+92.94%`) | `1671 -> 1675` (`+4`, `+0.24%`) | `944 -> 958` (`+14`, `+1.48%`) |
| `adverse_random_chase` | `2886 -> 3512` (`+626`, `+21.69%`) | `2886 -> 2911` (`+25`, `+0.87%`, `B2=-7`) | `1817 -> 1912` (`+95`, `+5.23%`) |
| `vec_uniform_and_nonuniform` | `1123 -> 1123` (`0`) | `1123 -> 661` (`-462`, **`-41.14%`**) | `1108 -> 646` (`-462`, **`-41.70%`**) |

---

## 3. Full Current `B0..B4` Matrices (`p0` & `p3`, `fe_opt=0` and `fe_opt=1`)

### 3.1 `p0` with `fe_opt=0` ([`ablation_b0_b4_data.json`](file:///Users/flare/MosaicRV/results/reports/ablation_b0_b4_data.json))

| Workload | Mode | Cycles | Delta vs B0 | IMEM Beats | DMEM Beats | LT (L/T) | RC (H/M) | Fusion | MPP (Iss/Drop) | Tok (H/Fb) | L0 (H/Inv) | Shadow PF | VRep Comp | BCtrl (M/NZ) |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `stride_stream` | `B0_baseline` | 2301 | 0 | 864 | 99 | 0/0 | 0/0 | 0 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `stride_stream` | `B1_lt_rc_fus` | 2301 | 0 | 864 | 99 | 1/310 | 9/235 | 2 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `stride_stream` | `B2_mpp_imc_l0` | 2301 | 0 | 864 | 115 | 1/310 | 9/235 | 2 | 16/198 | 0/16 | 0/1 | 0 | 0 | 0 / 0 |
| `stride_stream` | `B3_shadow_dvr` | 2301 | 0 | 864 | 195 | 1/310 | 9/235 | 2 | 10/204 | 0/10 | 0/1 | 95 | 0 | 0 / 0 |
| `stride_stream` | `B4_vrep_bctrl` | 2302 | +1 (+0.04%) | 864 | 195 | 239/73 | 9/235 | 2 | 10/204 | 0/10 | 0/1 | 95 | 0 | 3 / 1774 |
| `indirect_gather` | `B0_baseline` | 4457 | 0 | 1578 | 163 | 0/0 | 0/0 | 0 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `indirect_gather` | `B1_lt_rc_fus` | 4457 | 0 | 1578 | 163 | 0/560 | 91/280 | 3 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `indirect_gather` | `B2_mpp_imc_l0` | 4278 | -179 (-4.02%) | 1533 | 173 | 0/574 | 91/294 | 2 | 86/248 | 0/16 | 22/1 | 0 | 0 | 0 / 0 |
| `indirect_gather` | `B3_shadow_dvr` | 4268 | -189 (-4.24%) | 1517 | 213 | 0/576 | 91/296 | 3 | 95/236 | 0/16 | 26/1 | 5 | 0 | 0 / 0 |
| `indirect_gather` | `B4_vrep_bctrl` | 4391 | -66 (-1.48%) | 1556 | 236 | 0/563 | 91/283 | 3 | 29/311 | 0/18 | 13/1 | 8 | 0 | 0 / 0 |
| `dep_scalar_chain` | `B0_baseline` | 5682 | 0 | 1008 | 101 | 0/0 | 0/0 | 0 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `dep_scalar_chain` | `B1_lt_rc_fus` | 5682 | 0 | 1008 | 101 | 50/405 | 8/189 | 2 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `dep_scalar_chain` | `B2_mpp_imc_l0` | 4917 | -765 (-13.46%) | 1008 | 27 | 50/405 | 8/189 | 2 | 92/171 | 0/16 | 90/1 | 0 | 0 | 0 / 0 |
| `dep_scalar_chain` | `B3_shadow_dvr` | 4917 | -765 (-13.46%) | 1008 | 33 | 50/405 | 8/189 | 2 | 88/175 | 0/16 | 90/2 | 6 | 0 | 0 / 0 |
| `dep_scalar_chain` | `B4_vrep_bctrl` | 4917 | -765 (-13.46%) | 1008 | 39 | 50/405 | 8/189 | 2 | 20/243 | 0/18 | 90/2 | 6 | 0 | 0 / 0 |
| `indep_ilp_mix` | `B0_baseline` | 1671 | 0 | 635 | 67 | 0/0 | 0/0 | 0 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `indep_ilp_mix` | `B1_lt_rc_fus` | 1671 | 0 | 635 | 67 | 0/381 | 15/310 | 0 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `indep_ilp_mix` | `B2_mpp_imc_l0` | 1671 | 0 | 635 | 79 | 0/381 | 15/310 | 0 | 12/76 | 0/12 | 0/1 | 0 | 0 | 0 / 0 |
| `indep_ilp_mix` | `B3_shadow_dvr` | 1675 | +4 (+0.24%) | 635 | 130 | 0/381 | 15/310 | 0 | 12/76 | 0/12 | 0/1 | 64 | 0 | 0 / 0 |
| `indep_ilp_mix` | `B4_vrep_bctrl` | 1675 | +4 (+0.24%) | 635 | 130 | 0/381 | 15/310 | 0 | 12/76 | 0/12 | 0/1 | 64 | 0 | 0 / 0 |
| `adverse_random_chase` | `B0_baseline` | 2886 | 0 | 919 | 75 | 0/0 | 0/0 | 0 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `adverse_random_chase` | `B1_lt_rc_fus` | 2885 | -1 (-0.03%) | 919 | 75 | 1/382 | 78/141 | 1 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `adverse_random_chase` | `B2_mpp_imc_l0` | 2879 | -7 (-0.24%) | 899 | 87 | 1/382 | 78/141 | 1 | 46/82 | 0/20 | 8/1 | 0 | 0 | 0 / 0 |
| `adverse_random_chase` | `B3_shadow_dvr` | 2953 | +67 (+2.32%) | 919 | 153 | 1/382 | 78/141 | 1 | 26/106 | 0/26 | 0/1 | 9 | 0 | 0 / 0 |
| `adverse_random_chase` | `B4_vrep_bctrl` | 2911 | +25 (+0.87%) | 919 | 145 | 1/382 | 78/141 | 1 | 14/118 | 0/14 | 0/1 | 9 | 0 | 0 / 0 |
| `vec_uniform_and_nonuniform` | `B0`..`B3` | 1123 | 0 | 74 | 12 | `0/39` (`B1..B3`) | `9/0` (`B1..B3`) | 2 (`B1..B3`) | `0/28` (`B2..B3`) | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `vec_uniform_and_nonuniform` | `B4_vrep_bctrl` | **661** | **-462 (-41.14%)** | 74 | 12 | 8/31 | 9/0 | 2 | 0/28 | 0/0 | 0/0 | 0 | **5** | 3 / 117 |

*Under `p3` with `fe_opt=0` ([`ablation_b0_b4_p3_data.json`](file:///Users/flare/MosaicRV/results/reports/ablation_b0_b4_p3_data.json)), all five scalar/memory workloads (`stride_stream`..`adverse_random_chase`) are bit-for-bit identical in cycles/beats/counters to `p0`, while `vec_uniform_and_nonuniform` (8-lane RVV) runs in **680 cycles** (`B0..B3`) and **631 cycles** at `B4` (**-49 cycles / -7.21%**, `vrep_comp=5`, `lt_l=6/lt_t=33`, `bctrl_mode=3 / bctrl_nonzero_samples=107`).*

### 3.2 `fe_opt=1` Summary (`p0` & `p3`: [`ablation_b0_b4_feopt_p0_data.json`](file:///Users/flare/MosaicRV/results/reports/ablation_b0_b4_feopt_p0_data.json), [`ablation_b0_b4_feopt_p3_data.json`](file:///Users/flare/MosaicRV/results/reports/ablation_b0_b4_feopt_p3_data.json))

Enabling the BPU/BTB/RAS + 64B fetch line buffer reduces `imem_beats` by `97–99%` on loops and lowers `B0` baseline cycles by `33–44%`, shifting the bottleneck interaction with `B1..B4`:

| Workload | `B0` (`fe_opt=1`) | `B1` (`delta`) | `B2` (`delta`) | `B3` (`delta`) | `B4` (`delta`) | Key `fe_opt=1` Mechanism |
|---|---:|---:|---:|---:|---:|---|
| `stride_stream` | 1,282 (`imem=15`) | 1,272 (-10, -0.78%) | 1,287 (+5) | 1,286 (+4) | 1,286 (+4, +0.31%) | Fast fetch already keeps pipeline full; `B1` `RC` (`164/1`) trims 10c |
| `indirect_gather` | 2,672 (`imem=18`) | 2,689 (+17) | 2,575 (-97) | 2,479 (-193) | **2,467 (-205, -7.67%)** | `L0` hits (`30–36`) + `shadow_pf` (`16–17`) compound with faster FE |
| `dep_scalar_chain` | 3,806 (`imem=17`) | 3,818 (+12) | 3,818 (+12) | 3,818 (+12) | 3,818 (+12, +0.32%) | Faster FE overlaps stack-load latency; `tok=46`, `L0=91..94` saturate |
| `indep_ilp_mix` | 944 (`imem=21`) | 941 (-3) | 958 (+14) | 958 (+14) | 958 (+14, +1.48%) | High native ILP; `MPP` miss-fills (`dmem 68->75`) add slight stall |
| `adverse_random_chase` | 1,817 (`imem=18`) | 1,846 (+29) | 1,880 (+63) | 1,912 (+95) | 1,912 (+95, +5.23%) | Unpredictable pointer chase; `dmem 96->177` speculative traffic overhead |
| `vec_uniform_and_nonuniform` (`p0`) | 1,108 (`imem=20`) | 1,108 (0) | 1,108 (0) | 1,108 (0) | **646 (-462, -41.70%)** | `mosaic_vec_rep` compresses 5 uniform segments (`vrep_comp=5`) |
| `vec_uniform_and_nonuniform` (`p3`) | 665 (`imem=20`) | 665 (0) | 665 (0) | 665 (0) | **616 (-49, -7.37%)** | Same `vrep_comp=5` win atop 8-lane `p3` vector execution |

---

## 4. Honest Causal Attribution & Cached Coherency Integration (`S6`)

1. **Speedups (`dep_scalar_chain`, `indirect_gather`, `vec_uniform_and_nonuniform`)**:
   - Under `fe_opt=0`, Tile-L0 delivers `90` hits on `dep_scalar_chain` (cutting `dmem_beats` from `101` down to `27` at `B2` and saving **765 cycles / -13.46%**) and `13–26` hits on `indirect_gather` (`-179` / `-189` / `-66` cycles across `B2`/`B3`/`B4`).
   - Under `fe_opt=1`, `indirect_gather` retains and improves its relative win (**-205 cycles / -7.67%** at `B4`), and `mosaic_vec_rep` delivers **-462 cycles (-41.14% / -41.70%)** on `p0` and **-49 cycles (-7.21% / -7.37%)** on 8-lane `p3`.
2. **Remaining Neutral / Regressing Cases Reported Honestly**:
   - Under `fe_opt=1`, `dep_scalar_chain` becomes neutral/slightly `+12` cycles (`+0.32%`) despite `94` Tile-L0 hits and `46` token hits, because faster BPU-driven instruction supply overlaps the dependency chain while `B1` arbitration/fusion adds small overhead.
   - `adverse_random_chase` regresses by `+25` cycles (`+0.87%`, `fe_opt=0` `B4`) and `+95` cycles (`+5.23%`, `fe_opt=1` `B3/B4`) because `dmem_beats` nearly doubles (`75->145` / `96->177`) with only `0–2` Tile-L0 hits (`B2` slightly saves `-7` cycles at `fe_opt=0` with `8` `L0` hits). `unconv_spec_off_i` provides the single-switch fallback cleanly.
3. **Coherent Cached `B2..B4` Fix**:
   - Routing `uc_imc_bus_req` coherently through write-back `u_dcache_path` when `cache_en_i == 1` (`uc_dc_imc_inflight_q` lockstep in [`mosaic_core.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_core.sv)) eliminated stale backing-RAM reads on dirty L1D lines during `B2..B4` (`unconv.core_safety` `S6` on `p3`: `checks=20 failed=0`, and cached `p3` `B2..B4` CoreMark/Dhrystone/FP-Vec Spike parity confirmed).

---

## 5. Physical Attribution Disclaimer (`docs/validation-plan.md` §10.3)

All results above are **functional cycle, memory-beat, and microarchitectural event counts** from Verilator (`5.052`) simulation of `mosaic_unconv_core_tb` with fixed testbench bus latency. Per [`docs/validation-plan.md`](file:///Users/flare/MosaicRV/docs/validation-plan.md) §10.3:
- **Post-route Fmax, WNS/TNS, FPGA LUT/FF/BRAM/URAM utilization, ASIC cell area, and PVT switching power are UNMEASURED here** (no Stage 7/8 FPGA or ASIC physical flow was executed).
- Cycle deltas on an equal-resource RTL simulator cannot be substituted for Fmax-adjusted wall-clock speedup or energy efficiency without Stage 7/8 physical implementation closure.
