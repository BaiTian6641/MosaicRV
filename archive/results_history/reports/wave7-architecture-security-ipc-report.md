# Wave 7 Report: Security Hardening, Coherence, IPC Optimization & Project Chimera Integration

## 1. Executive Summary

Wave 7 closes three architectural tracks cleanly atop `859f4b49` without modifying [`docs/`](file:///Users/flare/MosaicRV/docs/validation-plan.md):

1. **Phase 7A — Strict Per-Pipeline-Thread 1-Line-Per-4KiB-Page Tile-L0 & L1D Coherence**:
   - Hardened [`mosaic_tile_l0.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_tile_l0.sv) with strict `page_mode_i=1` 1-line-per-4KiB-page mapping (`pa[15:12]`), domain isolation (`hart_id`, `priv`, `virt`, `vmid`, `asid`, `perm_gen`, `owner_gen`), speculative-vs-committed eviction refusal, PLRU pin protection, and zero-leak metadata/payload scrubbing on invalidation/eviction/speculative squash.
   - Wired L1D clean-line export, L1D eviction invalidation (`inv_l1_evict_i`), and registered L1D external-write snoop `CBO_FLUSH` coherence into [`mosaic_l1_cache_path.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_l1_cache_path.sv) and [`mosaic_core.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_core.sv), plus SMT/Fused peer snoops in [`mosaic_smt_core.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_smt_core.sv) and [`mosaic_fused_dualcore.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_fused_dualcore.sv).
2. **Phase 7B — Frontend & Backend IPC Refinements**:
   - Upgraded [`mosaic_predictor.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_predictor.sv) and [`mosaic_core.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_core.sv) with a 5-table `512`-entry TAGE-L-SC predictor indexed by 64-bit GHR and 16-bit PHR + 32-entry loop predictor, 0-cycle post-redirect frontend recovery, branch-1 dual-retire, registered wakeup bypasses, producer-consumer cluster co-steering (`co_steer_match_c`), `operand_held_q` readiness preservation in [`mosaic_dispatch.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_dispatch.sv), and `uc_imc_bus` / Shadow-DVR throttling (`uc_imc_bus_squashed_q`, `uc_imc_cancel_*`).
   - Cached Dhrystone surges to **`1.23747` IPC** (`p1`, `+6.59%`), **`1.24151` IPC** (`p3` `B0`, `+6.72%`), and **`1.37651` IPC** (`p3` `B2..B4`, **`+17.90%`** vs Wave 6), with CoreMark reaching **`1.21642` IPC** (`p1`) and **`1.23643` IPC** (`p3` `B3`).
3. **Phase 7C — Project Chimera Security Hardening & Coherent Core Complex**:
   - Added cross-page physical-page invalidation + full metadata/field0..3 zero-scrubbing in [`mosaic_chimera_cbc.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_chimera_cbc.sv), idle microprogram/template/temps scrubbing in [`mosaic_chimera_microvm.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_chimera_microvm.sv), 4-line IBUF with cross-page fill guard and `FAULT_PARSE_UNDEF` partial-window fetch retry in [`mosaic_chimera_top.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_chimera_top.sv), and the coherent Core+Chimera complex ([`mosaic_chimera_complex.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_chimera_complex.sv), `CHIMERA_MMIO_BASE = MOSAIC_CLINT_BASE`).

---

## 2. Benchmark & Ablation Verification (57/57 Spike-Matched, ZERO QEMU)

Full datasets: [`perf_benchmarks_data.json`](file:///Users/flare/MosaicRV/results/reports/perf_benchmarks_data.json), [`coremark-dhrystone-frontend-profile.md`](file:///Users/flare/MosaicRV/results/reports/coremark-dhrystone-frontend-profile.md), and [`unconventional-ablation-b0-b4.md`](file:///Users/flare/MosaicRV/results/reports/unconventional-ablation-b0-b4.md).

| Benchmark / Profile / Mode | Wave 6 Cycles | Wave 6 IPC | Wave 7 Cycles | Wave 7 IPC | Delta vs Wave 6 | Notes |
|---|---:|---:|---:|---:|---:|---|
| `p1_FE_Opt_CacheOn` CoreMark (`rv64im`, `B0`) | 280,532 | 1.17894 | 271,889 | **1.21642** | **+3.18%** | `CM/MHz=3.67797`, `empty_cyc=11,818` |
| `p1_FE_Opt_CacheOn` Dhrystone (`rv64im`, `B0`) | 94,939 | 1.16096 | 89,069 | **1.23747** | **+6.59%** | `br_acc=99.24%`, `MPKI=1.93` |
| `p3_FE_Opt_CacheOn` CoreMark (`rv64gc`, `B0`) | 279,465 | 1.18344 | 270,819 | **1.22122** | **+3.19%** | `CM/MHz=3.69250`, `fbuf_hit=99.89%` |
| `p3_FE_Opt_CacheOn` CoreMark (`rv64gc`, `B3`) | 275,742 | 1.19942 | **267,488** | **1.23643** | **+3.09%** | `CM/MHz=3.73848`, `l0_hit=23,040` |
| `p3_FE_Opt_CacheOn` CoreMark (`rv64gc`, `B4`) | 275,926 | 1.19862 | 267,670 | **1.23559** | **+3.08%** | `CM/MHz=3.73594`, `l0_hit=23,049` |
| `p3_FE_Opt_CacheOn` Dhrystone (`rv64gc`, `B0`) | 94,745 | 1.16333 | 88,779 | **1.24151** | **+6.72%** | `br_acc=99.22%`, `MPKI=1.94` |
| `p3_FE_Opt_CacheOn` Dhrystone (`rv64gc`, `B2..B4`) | 94,406 | 1.16751 | **80,072** | **1.37651** | **+17.90%** | `DMIPS/MHz=1.42160`, `l0_hit=18,027..18,028` |
| `p3_FE_Opt_CacheOn` `fp_vec_bench` (`rv64gcv`, `B4`) | 45,945 | 0.50325 | **45,728** | **0.50564** | **+0.47%** | `vrep_comp=32`, `l0_hit=1,102` |
| `p3_FE_Opt_NoCache` `fp_vec_bench` (`rv64gcv`, `B0`) | 43,345 | 0.53344 | **43,159** | **0.53574** | **+0.43%** | Peak uncached FP+RVV throughput |

- **Equal-Resource Ablation (`unconv.core_ablation`, `cache_en_i=0`)**:
  - `dep_scalar_chain` (`fe_opt=0`): `5,682 -> 4,915` (`-767` / `-13.50%`) on `p0` and `p3`.
  - `dep_scalar_chain` (`fe_opt=1`): `1,075 -> 770` (`-305` / `-28.37%`) on `p0`; `1,075 -> 761` (`-314` / `-29.21%`) on `p3`.
  - `vec_uniform_and_nonuniform` (`B4`): `1,123 -> 661` (`-41.14%`) / `1,093 -> 631` (`-42.27%`) on `p0`; `680 -> 631` (`-7.21%`) / `650 -> 601` (`-7.54%`) on `p3`.

---

## 3. Targeted Coherence/Security Tests & Negative Mutant Proving

### 3.1 Targeted Coherence & Security Suite (`p1` 9/9 PASS, `p3` 8/8 PASS)
Executed via [`tools/run_unit.py`](file:///Users/flare/MosaicRV/tools/run_unit.py) (note `cache.integrated_path` is registered for `p1` only):
- `mp.tile_l0` (`p1`, `p3`) — Tests 1–8 including LPP-L0 page replacement, domain isolation, zero-scrub, spec-eviction refusal, and pinned PLRU protection (`checks=55`, PASS).
- `core.tile_l0_security_spec` ([`tb_core_tile_l0_security.cpp`](file:///Users/flare/MosaicRV/sim/unit/tb_core_tile_l0_security.cpp), `p1`, `p3`) — `RESULT PASS core.tile_l0_security_spec checks=8`.
- `chimera.core_complex` ([`tb_chimera_complex.cpp`](file:///Users/flare/MosaicRV/sim/unit/tb_chimera_complex.cpp), `p1`, `p3`) — `RESULT PASS chimera.core_complex checks=7 mmio=148 c2ch=53 ch2c=2`.
- `chimera.core_units` (`p1`, `p3`), `chimera.dual_isa_mvp` (`p1`, `p3`), `cache.integrated_path` (`p1`), `core.cbo_program` (`p1`, `p3`), `smt.adaptive_borrow_live` (`p1`, `p3`), `fusion.dualcore_live` (`p1`, `p3`) — all PASS.

### 3.2 Negative Security Mutant Proving (5/5 KILLED on `p1`, Isolated Build)
Every mutant compiled cleanly with Verilator and failed with explicit security assertions (`rc=1`, isolated `build/p1/mutant_check/` deleted after verification):

| Mutant Define | Case | Exit | Observed Failure Checks |
|---|---|---:|---|
| `MOSAIC_L0_MUTANT_NO_SCRUB` | `mp.tile_l0` | `1` | `inv_page_i incremented scrub_ctr_o`; `inv_page_i zeroed data_mem_q`; `inv_l1_evict_i cleared and zero-scrubbed all data words`; `spec_squash_i zero-scrubbed speculative L0 entry` (`checks=55`) |
| `MOSAIC_L0_MUTANT_SPEC_EVICT_COMMITTED` | `mp.tile_l0` | `1` | `speculative fill refused when both ways hold committed lines`; `evict_refused_ctr_o incremented`; `committed lines preserved after speculative eviction refusal` (`checks=55`) |
| `MOSAIC_L0_MUTANT_IGNORE_PIN` | `mp.tile_l0` | `1` | `pinned lookup entry protected from PLRU victim selection`; `pinned entry pa_s2_w0 remained intact after concurrent fill` (`checks=55`) |
| `MOSAIC_L0_MUTANT_CROSS_PRIV_HIT` | `mp.tile_l0` | `1` | `mismatched hart_id misses`; `mismatched priv misses`; `mismatched virt bit misses`; `mismatched vmid misses` (`checks=55`) |
| `MOSAIC_CHIMERA_MUTANT_CBC_NO_SCRUB` | `chimera.core_units` | `1` | `phase3: CBC page invalidation zero-scrubbed metadata & field0` (`checks=97`) |

---

## 4. Formal Verification Summary (`formal/*.sby`, 12/12 PASS)

All 12 formal targets executed sequentially with `sby -f` and exited `DONE (PASS, rc=0)`, with all temporary `formal/*/` directories removed afterwards:

| SBY Target | Mode / Engine | Time (s) | Verdict |
|---|---|---:|---|
| [`formal/accel_guard.sby`](file:///Users/flare/MosaicRV/formal/accel_guard.sby) | `prove` / `smtbmc z3` (k-induction) | 0 | `DONE (PASS, rc=0)` |
| [`formal/chimera_invariants.sby`](file:///Users/flare/MosaicRV/formal/chimera_invariants.sby) | `prove` / `abc pdr` | 217 | `DONE (PASS, rc=0)` |
| [`formal/chimera_security.sby`](file:///Users/flare/MosaicRV/formal/chimera_security.sby) | `prove` / `smtbmc z3` (k-induction) | 41 | `DONE (PASS, rc=0)` |
| [`formal/coherence_swmr.sby`](file:///Users/flare/MosaicRV/formal/coherence_swmr.sby) | `bmc` / `smtbmc z3` | 19 | `DONE (PASS, rc=0)` |
| [`formal/dataflow_fusion.sby`](file:///Users/flare/MosaicRV/formal/dataflow_fusion.sby) | `prove` / `smtbmc z3` (k-induction) | 63 | `DONE (PASS, rc=0)` |
| [`formal/imc_qos.sby`](file:///Users/flare/MosaicRV/formal/imc_qos.sby) | `prove` / `smtbmc z3` (k-induction) | 55 | `DONE (PASS, rc=0)` |
| [`formal/mpp_security.sby`](file:///Users/flare/MosaicRV/formal/mpp_security.sby) | `prove` / `smtbmc z3` (k-induction) | 11 | `DONE (PASS, rc=0)` |
| [`formal/owner_fsm.sby`](file:///Users/flare/MosaicRV/formal/owner_fsm.sby) | `prove` / `smtbmc z3` (k-induction) | 0 | `DONE (PASS, rc=0)` |
| [`formal/ptw_cancel.sby`](file:///Users/flare/MosaicRV/formal/ptw_cancel.sby) | `bmc` / `smtbmc z3` | 5 | `DONE (PASS, rc=0)` |
| [`formal/shadow_isolation.sby`](file:///Users/flare/MosaicRV/formal/shadow_isolation.sby) | `prove` / `smtbmc z3` (k-induction) | 23 | `DONE (PASS, rc=0)` |
| [`formal/tile_l0_security.sby`](file:///Users/flare/MosaicRV/formal/tile_l0_security.sby) | `prove` / `smtbmc z3` (k-induction) | 122 | `DONE (PASS, rc=0)` |
| [`formal/tile_rc.sby`](file:///Users/flare/MosaicRV/formal/tile_rc.sby) | `prove` / `smtbmc z3` (k-induction) | 14 | `DONE (PASS, rc=0)` |

---

## 5. Full Sequential Acceptance Gate (`p0..p3`, ZERO QEMU)

All acceptance-gate stages executed sequentially (`--jobs 4 --build-jobs 6` for unit verification, `0` QEMU usage):

| Gate Stage / Command | Scope / Profiles | Exact Observed Result |
|---|---|---|
| `make PROFILE=$p manifest lint lint-slang` | `p0`, `p1`, `p2`, `p3` (4/4) | Exit `0`; 111 SystemVerilog files lint-clean and all 6 `slang-tidy` checks `PASS` per profile |
| [`tools/run_unit.py`](file:///Users/flare/MosaicRV/tools/run_unit.py) `--profile $p --all --jobs 4 --build-jobs 6` | `p0` | **`PASS=198`**, `skip=64`, **`FAIL=0`** (`total=262`, incl. `p0.finite_random` `1000/1000`, `core.tile_l0_security_spec`, `soc.system_coherence_smp`) |
| `tools/run_unit.py --profile $p --all --jobs 4 --build-jobs 6` | `p1` | **`PASS=215`**, `skip=47`, **`FAIL=0`** (`total=262`) |
| `tools/run_unit.py --profile $p --all --jobs 4 --build-jobs 6` | `p2` | **`PASS=214`**, `skip=48`, **`FAIL=0`** (`total=262`) |
| `tools/run_unit.py --profile $p --all --jobs 4 --build-jobs 6` | `p3` | **`PASS=227`**, `skip=35`, **`FAIL=0`** (`total=262`) |
| Unit Totals (`p0..p3`) | 4 profiles | **`854 PASS`**, `194` profile-gated `skip`, **`0 FAIL`** |
| `make PROFILE=$p lint-cpp` | `p0`, `p1`, `p3` | Exit `0` (`15`, `9`, `8` non-built/profile-excluded files skipped per profile) |
| [`tools/run_scalar_diel_controls.py`](file:///Users/flare/MosaicRV/tools/run_scalar_diel_controls.py) `--profile p3` | `p3` (`diel.scalar_core`) | Exit `0`; `shipping_pass=true`, `MOSAIC_MULDIV_MUTANT_DATA_EARLYOUT` `caught=true` (`exit=1`, [`scalar_diel/p3/summary.json`](file:///Users/flare/MosaicRV/results/controls/scalar_diel/p3/summary.json)) |
| [`tools/run_vs_timer_controls.py`](file:///Users/flare/MosaicRV/tools/run_vs_timer_controls.py) | `p3` (`hypervisor.csr_block`) | Exit `0`; shipping `PASS` (`1409` checks) + `5/5` controls caught (`exit=1`, [`hypervisor_vs_timer/summary.json`](file:///Users/flare/MosaicRV/results/controls/hypervisor_vs_timer/summary.json)) |
| [`tools/run_cache_ownership_controls.py`](file:///Users/flare/MosaicRV/tools/run_cache_ownership_controls.py) `--profile p1` | `p1` (`cache.tagged_ownership`) | Exit `0`; shipping `PASS` + `5/5` controls caught (`exit=1`, [`cache_ownership/p1/summary.json`](file:///Users/flare/MosaicRV/results/controls/cache_ownership/p1/summary.json)) |
| [`tools/host_oracle.py`](file:///Users/flare/MosaicRV/tools/host_oracle.py) `--check-golden-only` + [`rva23_host_oracle_p3/result.json`](file:///Users/flare/MosaicRV/results/reference/rva23_host_oracle_p3/result.json) | `p0` golden + `p3` reference (`design_build_id=5792338bc369ec0f8d0af231e427456ea4b6dd6ffc58a4064395e43b56a8c790`) | `oracle agrees with the golden file.` |
| [`tools/check_rva23_acceptance.py`](file:///Users/flare/MosaicRV/tools/check_rva23_acceptance.py) | `p3` (`RVA23S64`) | **`verdict: RELEASE_CLAIM_ACCEPTED (exit 0)`** (`mandatory: 60/60 accepted (0 missing)`); `--negative`: **`35/35 caught`** |
| [`tools/check_records.py`](file:///Users/flare/MosaicRV/tools/check_records.py) | Repository-wide | `ok records agree: 186 delivered package(s), 262 registered case(s)` |
| `make PROFILE=p3 check check-docs` | `p0..p3` + docs | Profile/contract/exclusion/coverage/matrix checks PASS (`74` capabilities), `11` isolation checks PASS, **`PASS plan document check`** (`git_whitespace: PASS`) |

- **Gate Testbench Refinements**: Updated [`tb_core_tile_l0_security.cpp`](file:///Users/flare/MosaicRV/sim/unit/tb_core_tile_l0_security.cpp) to drive `cache_en_i = MOSAIC_RAM_CACHEABLE` (`0` on `p0`, `1` on `p1..p3`) with `32`/`48`-iteration warm loops, and raised `h1_warm_loop` to `48` iterations in [`tb_system_coherence_smp.cpp`](file:///Users/flare/MosaicRV/sim/unit/tb_system_coherence_smp.cpp); both pass 4/4 on `p0..p3`.

---

## 6. Physical Attribution Disclaimer (`docs/validation-plan.md` §10.3)

All benchmark IPC, cycle, beat, and ablation measurements in this report are **functional RTL simulation counts** from Verilator (`5.052`) under fixed testbench bus latency (`imem_lat=1`, `dmem_lat=8` or `1`). Per [`docs/validation-plan.md`](file:///Users/flare/MosaicRV/docs/validation-plan.md) §10.3:
- **Post-route FPGA/ASIC Fmax, WNS/TNS, LUT/FF/BRAM/URAM/DSP utilization, ASIC cell area, and PVT switching power are UNMEASURED** (Stage 7/8 physical synthesis, place-and-route, and timing closure flows have not been executed).
- Cycle-normalized `*/MHz` metrics cannot be substituted for physical wall-clock MHz, silicon area, or energy efficiency until Stage 7/8 physical closure.
