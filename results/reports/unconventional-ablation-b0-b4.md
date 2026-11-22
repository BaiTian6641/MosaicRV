# Equal-Resource B0–B4 Ablation Study (`unconv.core_ablation`)

## 1. Test Protocol & Equal-Resource Discipline

Measurements come from executing [`sim/unit/tb_unconv_ablation.cpp`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/sim/unit/tb_unconv_ablation.cpp) (`unconv.core_ablation`, task `V-076`) against `mosaic_core` wrapped in `mosaic_unconv_core_tb`. All five modes (`B0`..`B4`) run on the **identical compiled core geometry** reported by `ReadResources(dut)`:

- **Committed machine resources (unchanged across `B0`..`B4`)**: `rob=64`, `iq=8`, `prf=96`, `prf_banks=4`, `clusters=2`, `retire_width=2`, `vlenb=16`.
- **Canonical data receipt**: [`results/reports/ablation_b0_b4_data.json`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/results/reports/ablation_b0_b4_data.json) (`profile=p0`, `verdict=PASS`, `checks=120`, `failures=0`).
- **Additional RVV-enabled check (`profile=p2`)**: Executed via `python3 tools/run_unit.py --profile p2 --out build/p2_ablation --case unconv.core_ablation` (`PASS`) and `--ablation-json build/p2_ablation/ablation_p2.json`. Both `p0` and `p2` configure `vlenb=16` (`rvv=1`); all five scalar/memory workloads produce identical cycle/counter numbers across `p0` and `p2`, while `vec_uniform_and_nonuniform` drops from `1123` cycles (`p0`) to `680` cycles (`p2`).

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

## 2. Full Observed `B0..B4` Matrix (`p0`, `ablation_b0_b4_data.json`)

| Workload | Mode | Cycles | Delta vs B0 | IMEM Beats | DMEM Beats | LT (L/T) | RC (H/M) | Fusion Pkt | MPP (Iss/Drop) | Tok (Hit/Fb) | L0 (Hit/Inv) | Shadow PF | VRep Comp | BCtrl (Mode/NZ) |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `stride_stream` | `B0_baseline` | 2301 | 0 | 864 | 99 | 0/0 | 0/0 | 0 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `stride_stream` | `B1_lt_rc_fus` | 2301 | 0 | 864 | 99 | 4/208 | 3/193 | 2 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `stride_stream` | `B2_mpp_imc_l0` | 2457 | +156 | 770 | 227 | 4/209 | 3/194 | 0 | 92/100 | 0/92 | 27/1 | 0 | 0 | 0 / 0 |
| `stride_stream` | `B3_shadow_dvr` | 2482 | +181 | 778 | 237 | 4/209 | 3/194 | 0 | 92/102 | 0/92 | 25/1 | 6 | 0 | 0 / 0 |
| `stride_stream` | `B4_vrep_bctrl` | 2478 | +177 | 755 | 238 | 186/27 | 3/194 | 0 | 91/97 | 0/91 | 27/1 | 8 | 0 | 3 / 2097 |
| `indirect_gather` | `B0_baseline` | 4457 | 0 | 1578 | 163 | 0/0 | 0/0 | 0 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `indirect_gather` | `B1_lt_rc_fus` | 4457 | 0 | 1578 | 163 | 6/425 | 6/404 | 3 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `indirect_gather` | `B2_mpp_imc_l0` | 4131 | -326 (-7.31%) | 1498 | 432 | 6/476 | 6/455 | 3 | 69/263 | 0/69 | 65/1 | 0 | 0 | 0 / 0 |
| `indirect_gather` | `B3_shadow_dvr` | 4158 | -299 (-6.71%) | 1503 | 446 | 6/475 | 6/454 | 3 | 49/240 | 0/49 | 63/1 | 21 | 0 | 0 / 0 |
| `indirect_gather` | `B4_vrep_bctrl` | 4745 | +288 (+6.46%) | 1409 | 509 | 8/474 | 8/453 | 3 | 77/227 | 0/77 | 71/1 | 5 | 0 | 0 / 0 |
| `dep_scalar_chain` | `B0_baseline` | 5682 | 0 | 1008 | 101 | 0/0 | 0/0 | 0 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `dep_scalar_chain` | `B1_lt_rc_fus` | 5682 | 0 | 1008 | 101 | 48/302 | 0/336 | 2 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `dep_scalar_chain` | `B2_mpp_imc_l0` | 4932 | -750 (-13.20%) | 1008 | 379 | 48/302 | 0/336 | 2 | 92/171 | 0/92 | 90/1 | 0 | 0 | 0 / 0 |
| `dep_scalar_chain` | `B3_shadow_dvr` | 4909 | -773 (-13.60%) | 1008 | 393 | 48/302 | 0/336 | 2 | 92/171 | 0/92 | 92/2 | 8 | 0 | 0 / 0 |
| `dep_scalar_chain` | `B4_vrep_bctrl` | 4909 | -773 (-13.60%) | 1008 | 393 | 334/16 | 0/336 | 2 | 92/171 | 0/92 | 92/2 | 8 | 0 | 3 / 4620 |
| `indep_ilp_mix` | `B0_baseline` | 1671 | 0 | 635 | 67 | 0/0 | 0/0 | 0 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `indep_ilp_mix` | `B1_lt_rc_fus` | 1671 | 0 | 635 | 67 | 10/303 | 10/285 | 0 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `indep_ilp_mix` | `B2_mpp_imc_l0` | 1746 | +75 (+4.49%) | 647 | 159 | 25/291 | 11/285 | 0 | 60/44 | 0/60 | 28/1 | 0 | 0 | 0 / 0 |
| `indep_ilp_mix` | `B3_shadow_dvr` | 1766 | +95 (+5.69%) | 663 | 163 | 23/293 | 11/285 | 0 | 60/46 | 0/60 | 24/1 | 8 | 0 | 0 / 0 |
| `indep_ilp_mix` | `B4_vrep_bctrl` | 3224 | +1553 (+92.94%) | 589 | 230 | 62/251 | 29/267 | 0 | 60/26 | 0/60 | 21/1 | 8 | 0 | 0 / 0 |
| `adverse_random_chase` | `B0_baseline` | 2886 | 0 | 919 | 75 | 0/0 | 0/0 | 0 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `adverse_random_chase` | `B1_lt_rc_fus` | 2886 | 0 | 919 | 75 | 18/290 | 2/274 | 1 | 0/0 | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `adverse_random_chase` | `B2_mpp_imc_l0` | 3190 | +304 (+10.53%) | 916 | 317 | 18/290 | 2/274 | 1 | 68/64 | 0/68 | 4/1 | 0 | 0 | 0 / 0 |
| `adverse_random_chase` | `B3_shadow_dvr` | 3221 | +335 (+11.61%) | 917 | 330 | 18/290 | 2/274 | 1 | 42/90 | 0/42 | 4/1 | 6 | 0 | 0 / 0 |
| `adverse_random_chase` | `B4_vrep_bctrl` | 3512 | +626 (+21.69%) | 867 | 362 | 21/287 | 5/271 | 1 | 65/59 | 0/65 | 12/1 | 16 | 0 | 0 / 0 |
| `vec_uniform_and_nonuniform` (`p0`) | `B0`..`B3` | 1123 | 0 | 74 | 12 | `0/23` (`B1..B3`) | `0/8` (`B1..B3`) | `2` (`B1..B3`) | `0/28` (`B2..B3`) | 0/0 | 0/0 | 0 | 0 | 0 / 0 |
| `vec_uniform_and_nonuniform` (`p0`) | `B4_vrep_bctrl` | 1123 | 0 | 74 | 12 | 9/14 | 0/8 | 2 | 0/28 | 0/0 | 0/0 | 0 | 5 | 3 / 143 |

*(Under `profile=p2`, `vec_uniform_and_nonuniform` executes in **680 cycles** across `B0..B4`, `delta_cycles_vs_b0=0`, with identical `pre_park_retires=35`, `imem_beats=74`, `dmem_beats=12`, `vrep_comp=5`, `fusion_pkt=2`, `lt_l=9/lt_t=14`, and `bctrl_mode=3 / bctrl_nonzero_samples=143` in `B4`.)*

---

## 3. Honest Causal Attribution: Speedups vs. Regressions

1. **Where speedups happen (`dep_scalar_chain`, `indirect_gather`)**:
   - In `dep_scalar_chain`, `mosaic_tile_l0` supplies `90` (`B2`) and `92` (`B3/B4`) clean fast-path hits on the two reused stack loads per iteration, avoiding backing-bus stalls and cutting total cycles by **-750 (`-13.20%`)** at `B2` and **-773 (`-13.60%`)** at `B3/B4`.
   - In `indirect_gather`, Tile-L0 supplies `63–65` hits across the two outer passes of `A[B[i]]`, cutting cycles by **-326 (`-7.31%`)** at `B2` and **-299 (`-6.71%`)** at `B3`, while `mosaic_shadow_dvr` triggers `21` shadow prefetches (`B3`).
2. **Why `B1` is cycle-neutral (`delta=0`) across all workloads**:
   - In `mosaic_core`, `B1` activates `mosaic_lt_classifier` (`1637` grants aggregate across the suite), `mosaic_tile_rc`, and `mosaic_dataflow_fusion` (`10` packets aggregate), collecting classification, locality-cache, and two-pass packet identities while leaving scalar PRF writeback/retire latency unmodified.
3. **Why `B2/B3` regress on `stride_stream`, `indep_ilp_mix`, and `adverse_random_chase`**:
   - Each IMC MSHR fill triggered by a predicted preview or shadow prefetch issues an **8-beat (`64B`) burst** (`uc_imc_bus_active_q`) over `mosaic_core`'s **single shared 64-bit `dmem` port**.
   - On `stride_stream` (`dmem_beats` rises `99 -> 227/237`), `indep_ilp_mix` (`67 -> 159/163`), and `adverse_random_chase` (`75 -> 317/330`), those speculative 64B fills consume memory bus service cycles ahead of low-reuse demand accesses (`tok_hit=0`, `l0_hit=4..28`), yielding **`+156/+181` cycles**, **`+75/+95` cycles**, and **`+304/+335` cycles**, respectively.
4. **Why `B4` regresses further on `indirect_gather`, `indep_ilp_mix`, and `adverse_random_chase`**:
   - On `indep_ilp_mix` (`+1553` cycles vs `B0`) and `indirect_gather` (`+288` cycles vs `B0`, `dmem_beats=509`), enabling `B4` alters bottleneck/lane steering and `L/T` grant mix (`lt_l` rises `23 -> 62` on `indep_ilp_mix`, `bctrl_mode=0` at exit), increasing memory/MSHR bus contention (`dmem_beats` `163 -> 230` on `indep_ilp_mix`, `446 -> 509` on `indirect_gather`, `330 -> 362` on `adverse_random_chase`) without a matching Tile-L0 hit payoff.
   - This directly validates the engineering discipline in `docs/stage-5-multihart-aggregation.md` §8 and `docs/validation-plan.md` §10.3: adverse workloads (`adverse_random_chase`) and bus-contended loops **must be reported verbatim**, and architectural speculation (`unconv_spec_off_i`) provides a single-switch fallback to baseline.

---

## 4. Physical Attribution Disclaimer (`docs/validation-plan.md` §10.3)

All results above are **functional cycle, memory-beat, and microarchitectural event counts** from Verilator (`5.052`) simulation of `mosaic_unconv_core_tb` with fixed testbench bus latency. Per `docs/validation-plan.md` §10.3:
- **Post-route Fmax, WNS/TNS, FPGA LUT/FF/BRAM/URAM utilization, ASIC cell area, and PVT switching power are UNMEASURED here** (no Stage 7/8 FPGA or ASIC physical flow was executed).
- Cycle deltas on an equal-resource RTL simulator cannot be substituted for Fmax-adjusted wall-clock speedup or energy efficiency without Stage 7/8 physical implementation closure.
