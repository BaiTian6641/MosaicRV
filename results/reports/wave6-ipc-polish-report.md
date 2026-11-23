# Wave 6 Report: Single-Core IPC Polish (`> 1.15` Cached IPC) & iBTB Hash Fix

## 1. Executive Summary

Wave 6 eliminates the remaining frontend, writeback, issue, and load/store latency bottlenecks identified after Wave 5 across three phases (`6A`, `6B`, `6C`) plus a targeted indirect-BTB (`iBTB`) hash fix (`6D`), pushing single-core cached IPC past **`1.18–1.20 IPC`** (`3.56–3.63 CoreMark/MHz`, `1.20–1.21 DMIPS/MHz`) with **57/57 exact Spike golden signature matches** ([`tests/benchmarks/golden_spike.json`](file:///Users/flare/MosaicRV/tests/benchmarks/golden_spike.json); **ZERO QEMU**) and zero regressions:

1. **`p3` CoreMark 1.0 (`rv64gc`, `FE_Opt + CacheOn`)**:
   - `B0`: `548,991` -> **`279,465` cycles** (`0.60243 -> 1.18344 IPC`, **+96.44%** vs Wave 5, **3.57827 CM/MHz**).
   - Peak (`B3`): **`275,742` cycles** (**`1.19942 IPC`**, **3.62658 CM/MHz**, **+98.62%** vs Wave 5); **`B4`**: **`275,926` cycles** (**`1.19862 IPC`**, **3.62416 CM/MHz**, **+98.48%** vs Wave 5).
2. **`p3` Dhrystone 2.2 (`rv64gc`, `FE_Opt + CacheOn`)**:
   - `B0`: `218,577` -> **`94,745` cycles** (`0.50426 -> 1.16333 IPC`, **+130.70%** vs Wave 5, **1.20144 DMIPS/MHz**).
   - `B1`: **`94,371` cycles** (**`1.16794 IPC`**, **1.20620 DMIPS/MHz**); **`B4`**: **`94,406` cycles** (**`1.16751 IPC`**, **1.20575 DMIPS/MHz**, **+130.56%** vs Wave 5).
3. **`p1` (`rv64im`, `FE_Opt + CacheOn`)**:
   - CoreMark 1.0: `553,540` -> **`280,532` cycles** (`0.59748 -> 1.17894 IPC`, **+97.32%** vs Wave 5, **3.56466 CM/MHz**).
   - Dhrystone 2.2: `214,226` -> **`94,939` cycles** (`0.51450 -> 1.16096 IPC`, **+125.65%** vs Wave 5, **1.19898 DMIPS/MHz**).
4. **`p3` `fp_vec_bench_rv64gcv` (`vlenb=16`)**:
   - Cached `B0`: `54,811` -> **`46,359` cycles** (`0.42185 -> 0.49876 IPC`, **+18.23%** vs Wave 5); **`B4`**: `54,034` -> **`45,945` cycles** (**`0.50325 IPC`**, **+17.61%** vs Wave 5); uncached `B0`: `52,272` -> **`43,345` cycles** (**`0.53344 IPC`**, **+20.60%** vs Wave 5).
5. **Dedicated Wave 6 Spec & Negative Controls**: [`core.ipc_wave6_spec`](file:///Users/flare/MosaicRV/sim/unit/tb_core_ipc_wave6.cpp) (`V-076`) passes on both `p3` and `p1`, and catches all **4 targeted negative-control mutants** (`rc=1` on `p3`).

---

## 2. Wave 4 -> Wave 5 -> Wave 6 Benchmark Progression (57/57 Spike-Verified)

Full dataset: [`perf_benchmarks_data.json`](file:///Users/flare/MosaicRV/results/reports/perf_benchmarks_data.json) against [`tests/benchmarks/golden_spike.json`](file:///Users/flare/MosaicRV/tests/benchmarks/golden_spike.json).

| Profile | Benchmark & Config | Wave 4 IPC | Wave 5 Cycles | Wave 5 IPC | Wave 6 Cycles | Wave 6 IPC | Wave 6 Score | Delta vs Wave 5 |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| `p0` | `coremark_perf_rv64im` (`FE_FBUF_Only`) | 0.15580 | 1,346,330 | 0.24565 | **1,103,699** | **0.29966** | 0.90604 CM/MHz | **+21.98%** |
| `p0` | `coremark_perf_rv64im` (`FE_Opt`, `cache=0`) | 0.24732 | 913,411 | 0.36208 | **697,924** | **0.47388** | 1.43282 CM/MHz | **+30.88%** |
| `p0` | `coremark_perf_rv64im` (`FE_Opt`, `lat=1`) | 0.32869 | 557,874 | 0.59284 | **367,622** | **0.89965** | 2.72018 CM/MHz | **+51.75%** |
| `p0` | `dhrystone_rv64im` (`FE_Opt`, `lat=1`) | 0.33391 | 229,598 | 0.48006 | **122,095** | **0.90274** | 0.93231 DMIPS/MHz | **+88.05%** |
| `p1` | `coremark_perf_rv64im` (`FE_Opt`, `cache=1`) | 0.28230 | 553,540 | 0.59748 | **280,532** | **1.17894** | **3.56466 CM/MHz** | **+97.32%** |
| `p1` | `dhrystone_rv64im` (`FE_Opt`, `cache=1`) | 0.26277 | 214,226 | 0.51450 | **94,939** | **1.16096** | **1.19898 DMIPS/MHz** | **+125.65%** |
| `p3` | `coremark_perf_rv64gc` (`FE_Opt`, `cache=1`, `B0`) | 0.27704 | 548,991 | 0.60243 | **279,465** | **1.18344** | **3.57827 CM/MHz** | **+96.44%** |
| `p3` | `coremark_perf_rv64gc` (`FE_Opt`, `cache=1`, `B3`) | — | 547,681 | 0.60387 | **275,742** | **1.19942** | **3.62658 CM/MHz** | **+98.62%** |
| `p3` | `coremark_perf_rv64gc` (`FE_Opt`, `cache=1`, `B4`) | 0.27709 | 547,648 | 0.60391 | **275,926** | **1.19862** | **3.62416 CM/MHz** | **+98.48%** |
| `p3` | `dhrystone_rv64im` (`FE_Opt`, `cache=1`, `B0`) | 0.25482 | 214,013 | 0.51502 | **94,734** | **1.16347** | **1.20158 DMIPS/MHz** | **+125.91%** |
| `p3` | `dhrystone_rv64gc` (`FE_Opt`, `cache=1`, `B1`) | — | 217,666 | 0.50637 | **94,371** | **1.16794** | **1.20620 DMIPS/MHz** | **+130.65%** |
| `p3` | `dhrystone_rv64gc` (`FE_Opt`, `cache=1`, `B4`) | 0.26265 | 217,666 | 0.50637 | **94,406** | **1.16751** | **1.20575 DMIPS/MHz** | **+130.56%** |
| `p3` | `fp_vec_bench_rv64gcv` (`FE_Opt`, `cache=0`) | 0.09599 | 52,272 | 0.44234 | **43,345** | **0.53344** | FP+RVV kernel 5/5 | **+20.60%** |
| `p3` | `fp_vec_bench_rv64gcv` (`FE_Opt`, `cache=1`, `B0`) | 0.09407 | 54,811 | 0.42185 | **46,359** | **0.49876** | FP+RVV kernel 5/5 | **+18.23%** |
| `p3` | `fp_vec_bench_rv64gcv` (`FE_Opt`, `cache=1`, `B4`) | 0.09453 | 54,034 | 0.42792 | **45,945** | **0.50325** | FP+RVV kernel 5/5 | **+17.61%** |

Frontend & pipeline counters on `p3` CoreMark `rv64gc` (`FE_Opt + CacheOn`, `B0`):
- `br_acc`: `95.66% -> 97.83%` (`MPKI`: `11.52 -> 5.75`)
- `fbuf_hit_rate`: `92.24% -> 99.90%`
- `dual_push`: `207,404` instructions pushed as dual pairs (`330,730` timed instret)
- `empty_cyc`: `94,511 -> 11,989` (**-87.3%**)

---

## 3. Microarchitectural Breakdown & iBTB Periodic-History Hash Fix

- **Phase 6A — Frontend Supply, Non-Blocking MSHR, TAGE & 64B `fe_lbuf` Prefill**:
  - Added 16-entry 64B instruction line buffer (`fe_lbuf`) with hardware prefill and coherency invalidation on `fence.i`, I-cache flush, D-cache invalidation, and external writes ([`rtl/core/mosaic_core.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_core.sv)), cutting `p0_FE_FBUF_Only` `imem_beats` on CoreMark from `250,993` to `32,094`.
  - Expanded TAGE/BTB (`24`-entry TAGE, `256`-entry iBTB) in [`rtl/core/mosaic_predictor.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_predictor.sv) and non-blocking MSHR handling ([`rtl/core/mosaic_mshr.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_mshr.sv)).
- **Phase 6B — Dual-Port PRF Writeback & Dual Retire**:
  - Enabled dual simultaneous WB selection across `u0` and `u1` with same-bank arbiter disambiguation ([`rtl/core/mosaic_wb_arbiter.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_wb_arbiter.sv), [`rtl/core/mosaic_prf.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_prf.sv)) and dual in-order retirement ([`rtl/core/mosaic_retire.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_retire.sv)) plus fast WB candidate paths.
- **Phase 6C — 2-Wide Alloc/Dispatch, `CLU+MEM`, `wu0`/`wu1` Forwarding & 3-Cycle LSU / Early Store Alloc**:
  - Upgraded rename/alloc/dispatch ([`rtl/core/mosaic_dispatch.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_dispatch.sv), [`rtl/core/mosaic_rename.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_rename.sv), [`rtl/core/mosaic_rob.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_rob.sv)) to 2-wide heterogeneous `(CLU + MEM)` issue, added dual `wu0`/`wu1` wake/bypass forwarding ([`rtl/core/mosaic_iq.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_iq.sv)), shortened cached load hit + LQ latency to 3 cycles with SQ-to-load forwarding bypass ([`rtl/core/mosaic_l1_cache_path.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_l1_cache_path.sv), [`rtl/core/mosaic_store_queue.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_store_queue.sv), [`rtl/core/mosaic_load_queue.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_load_queue.sv)), and fixed early store allocation (`st_pend`) under partial-squash/squash-cycle fill gating (`mosaic_core.sv`).
- **Phase 6D Bug Fixes — iBTB Periodic-History XOR Cancellation & Uncached IMC Anti-Starvation**:
  - **iBTB periodic-history fix ([`rtl/core/mosaic_predictor.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_predictor.sv#L667-L707))**: `core.ipc_wave6_spec` diagnosed a real RTL predictor flaw where an indirect `jalr x1, x6, 0` alternating targets with branch history period dividing 8 (`spec_ghr_q = 0xBBBB` vs `0xEEEE`) suffered **64/64 mispredictions** because `q_ibtb_idx` / `u_ibtb_idx` computed `pc[8:1] ^ ghr[7:0] ^ ghr[15:8]` — making `ghr[7:0] ^ ghr[15:8]` identically `0` for any history pattern of period 1, 2, 4, or 8, aliasing both targets to the same iBTB entry. Replacing both query and update index expressions with `pc[8:1] ^ ghr[7:0] ^ {ghr[12:8], ghr[15:13]} ^ {1'b0, ghr[14:8]}` cut total mispredictions across the test from `70` down to **`16`** (`PASS` on both `p3` and `p1`).
  - **Bounded uncached IMC anti-starvation ([`rtl/core/mosaic_core.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_core.sv#L11074-L11170))**: Because Wave 6 eliminated bubbles between back-to-back uncached demand loads under fast fetch (`fe_fast_fetch_en_i`), `dc_mem_req_valid`/`ep_mem_req_valid` continuously preempted low-priority uncached `IMC` preview beats (`uc_imc_bus_active_q`) until a store/AMO/`FENCE.I` aborted the pending fill (`unconv.core_safety` `S2` `l0_inv == 0`). Adding `uc_imc_starve_q` / `uc_imc_prio_c` (strictly scoped to `fe_fast_fetch_en_i && !cache_en_i && uc_b2_en_c`, never delaying stores, AMOs, walkers, vector, or cached traffic) restored `unconv.core_safety` (`PASS` on both `p0` and `p3`) and improved `dep_scalar_chain` `B4` under `fe_opt=1` to `691` (`-35.72%`, `p0`) / `682` (`-36.56%`, `p3`), with **zero change** on cached `p3` benchmarks.

---

## 4. `core.ipc_wave6_spec` & Negative-Control Mutant Verification

- **Unit Case**: [`sim/unit/tb_core_ipc_wave6.cpp`](file:///Users/flare/MosaicRV/sim/unit/tb_core_ipc_wave6.cpp) (registered under task `V-076` in [`tests/unit/registry.json`](file:///Users/flare/MosaicRV/tests/unit/registry.json)):
  - `p3`: `RESULT PASS core.ipc_wave6_spec profile=p3 ibtb_mispred=16 cyc=1885/3674 b4_cyc=1894`
  - `p1`: `RESULT PASS core.ipc_wave6_spec profile=p1 ibtb_mispred=16 cyc=734/2523 b4_cyc=743`

| Mutant Define | RTL Injection Point | Observed Exit (`p3`) | Observed First Failure |
|---|---|---:|---|
| `MOSAIC_WB_MUTANT_DUAL_BANK_CLOBBER` | [`rtl/core/mosaic_wb_arbiter.sv#L296`](file:///Users/flare/MosaicRV/rtl/core/mosaic_wb_arbiter.sv#L296) | `1` | `CHECK FAILED: wave6-same-bank-dual-wb: hash=0x0000000000000000/0x6bbe28fa81e28ed0` |
| `MOSAIC_PRED_MUTANT_NO_IBTB` | [`rtl/core/mosaic_predictor.sv#L676`](file:///Users/flare/MosaicRV/rtl/core/mosaic_predictor.sv#L676) | `1` | `CHECK FAILED: wave6-ibtb-accuracy: mispred=70/289 [0x0000000080001220:5,0x0000000080001230:64,0x000000008000123c:1]` |
| `MOSAIC_CORE_MUTANT_EARLY_STORE_DROP_FILL` | [`rtl/core/mosaic_core.sv#L12475`](file:///Users/flare/MosaicRV/rtl/core/mosaic_core.sv#L12475) | `1` | `CHECK FAILED: wave6-early-store: data0=0/87145979 watch=0` |
| `MOSAIC_FE_MUTANT_IBUF_STALE` | [`rtl/core/mosaic_core.sv#L2828`](file:///Users/flare/MosaicRV/rtl/core/mosaic_core.sv#L2828) | `1` | `CHECK FAILED: wave6-fencei-lbuf-coherency: post=11/77 pre=22/22` |

---

## 5. Full Sequential Validation Gate Summary

| Gate / Command | Scope | Result | Key Observed Details |
|---|---|---|---|
| `make PROFILE=$p manifest lint lint-slang` | `p0`, `p1`, `p2`, `p3` | **4/4 PASS** | `0` Verilator lint warnings across `110` files; `6/6` `slang-tidy` checks PASS per profile |
| `python3 tools/run_unit.py --profile p0 --all --jobs 4 --build-jobs 6` | `p0` unit suite | **PASS** | `196 pass, 0 fail, 64 skip` |
| `python3 tools/run_unit.py --profile p1 --all --jobs 4 --build-jobs 6` | `p1` unit suite | **PASS** | `213 pass, 0 fail, 47 skip` |
| `python3 tools/run_unit.py --profile p2 --all --jobs 4 --build-jobs 6` | `p2` unit suite | **PASS** | `212 pass, 0 fail, 48 skip` |
| `python3 tools/run_unit.py --profile p3 --all --jobs 4 --build-jobs 6` | `p3` unit suite | **PASS** | `225 pass, 0 fail, 35 skip` |
| `make PROFILE=$p lint-cpp` | `p0`, `p1`, `p3` | **3/3 PASS** | Clean C++ testbench lint |
| `tools/run_cache_ownership_controls.py --profile p1` | `p1` cache ownership | **PASS** | Shipping `exit=0`; `5/5` mutants caught (`exit=1`) |
| `tools/run_lsu_count_controls.py --profile axis_p1_lsu2` | `axis_p1_lsu2` LSU pipes | **PASS** | Shipping PASS; `6/6` mutants caught |
| `tools/run_scalar_diel_controls.py --profile p3` | `p3` scalar DIEL control | **PASS** | `caught: true` ([`results/controls/scalar_diel/p3/summary.json`](file:///Users/flare/MosaicRV/results/controls/scalar_diel/p3/summary.json)) |
| `tools/run_vs_timer_controls.py` | Hypervisor VS timer | **PASS** | `5/5` controls caught ([`results/controls/hypervisor_vs_timer/summary.json`](file:///Users/flare/MosaicRV/results/controls/hypervisor_vs_timer/summary.json)) |
| `tools/host_oracle.py --check-golden-only` | `p3` host oracle | **PASS** | [`results/reference/rva23_host_oracle_p3/result.json`](file:///Users/flare/MosaicRV/results/reference/rva23_host_oracle_p3/result.json) synced to `core.discovery` (`p3`) |
| Wave 6 negative-control mutants | `p3` (`core.ipc_wave6_spec`) | **4/4 CAUGHT** | All 4 mutants fail loudly (`rc=1`; §4 above) |
| `sby -f formal/*.sby` | `10` formal specs | **10/10 PASS** | `accel_guard`, `chimera_invariants`, `coherence_swmr`, `dataflow_fusion`, `imc_qos`, `mpp_security`, `owner_fsm`, `ptw_cancel`, `shadow_isolation`, `tile_rc` (`rc=0`) |
| `python3 tools/check_rva23_acceptance.py` | RVA23 acceptance + negative | **PASS** | `60/60` mandatory ACCEPTED (`0` missing), `verdict: RELEASE_CLAIM_ACCEPTED` (`exit=0`, `design_build_id=7bdefdff0a48d664b0ee7fead016c86be4879eebb96f24d941da55223878b3ff`, `input_hashes_rechecked=19`); `--negative`: `35/35` caught |
| `make PROFILE=p3 check check-docs` | Metadata, contracts, records, docs | **PASS** | `check-profile`, `check-contracts`, `check-event-contract` (`+36/36` neg), `check-records` (`186` delivered / `260` cases + `run_record_controls.py`), `check-exclusions` (`55` reg / `13/13` neg), `check-coverage` (`186` / `74` cap), `check-capability-matrix` (`+5/5` neg), `check-upstream`, `check-isolation` (`11/11`), `check-docs` |

---

## 6. Physical Attribution Disclaimer (`docs/validation-plan.md` §10.3)

All CoreMark/MHz, DMIPS/MHz, IPC, CPI, cycle, and bus-beat figures in this report are **functional RTL simulation counts** from Verilator (`5.052`) driving `mosaic_unconv_core_tb` under fixed testbench bus latency (`imem_lat=1`, `dmem_lat=8` or `1`). Per [`docs/validation-plan.md`](file:///Users/flare/MosaicRV/docs/validation-plan.md) §10.3:
- **Post-route FPGA/ASIC Fmax, WNS/TNS, FPGA LUT/FF/BRAM/URAM/DSP utilization, ASIC cell area, and PVT power are UNMEASURED** (Stage 7/8 physical synthesis, place-and-route, and timing closure flows have not been executed).
- Cycle-normalized metrics (`CoreMark/MHz`, `DMIPS/MHz`, `IPC`, `CPI`) cannot be substituted for physical wall-clock MHz, silicon area, or energy efficiency until Stage 7/8 physical closure.
