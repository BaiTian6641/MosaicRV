# Wave 19B: Per-Bank Writeback Arbiter (`5.25×` Fmax), Tri-Mode `MR-S-DCLS` Lockstep, `W4_130NM` Pruning Census (`-52.8%` Logic) & Anti-Dark-Silicon Dual-Frontend Co-Execution

**Date:** 2026-12-03  
**Baseline Commit:** `51f819f4` (Wave 19A)  
**Scope:** Four parallel, strictly `R01`/`I09`-compliant architectural tracks integrated and post-merge verified on `master` without modifying frozen `docs/` (`DOCS_DIFF=0`). All silicon metrics come from post-synthesis `Yosys 0.69+post` (`yosys-slang`, honest FF `memory_map`, `0` `$dlatch`/`$mod`/`$div`) + 3-corner `OpenROAD` STA (`Nangate45` `45nm TT`, `IHP SG13G2` `130nm TT 1.20V 25°C` & `SS 1.08V 125°C`, zero fake SDC). All core benchmarks run live Verilated AXI4 RTL against Spike-golden signatures (`ZERO QEMU`).

---

## 1. Executive Summary & Headline Silicon Deltas

| Track | Primary RTL Deliverables | Area / FF / SRAM (Honest STA) | Fmax (`N45` / `SG13G2 TT` / `SG13G2 SS`) | Functional & Formal Verification |
| :--- | :--- | :--- | :--- | :--- |
| **Track A — Per-Bank WB Arbiter** (`7ae86a4a`) | [`rtl/core/mosaic_wb_arbiter.sv`](../../rtl/core/mosaic_wb_arbiter.sv) | **`83.16 kGE`** N45 / **`115.41 kGE`** SG13G2 (`-27.04 kGE` vs Wave 19A), `3,242` FF | **`769.47 / 215.52 / 136.56 MHz`** (**`5.25×`** vs Wave 16C `26.0 MHz SS`, **`2.62×`** vs Wave 19A) | `W4_STD` CoreMark **`2.374` IPC (`160,282` cyc)** (new record, beats Wave 15C `2.370` & 19A `2.332`); `4/4` ELFs PASS; `DUAL_BANK_CLOBBER` mutant KILLED |
| **Track B — Tri-Mode `MR-S-DCLS` & Pod L0** (`77fe8b7b`) | [`mosaic_trimode_dcls_ctrl.sv`](../../rtl/core/mosaic_trimode_dcls_ctrl.sv), [`mosaic_tile_l0_pod_coh.sv`](../../rtl/core/mosaic_tile_l0_pod_coh.sv), [`trimode_dcls_safety.sby`](../../formal/trimode_dcls_safety.sby), [`tb_trimode_dcls.cpp`](../../sim/tb/tb_trimode_dcls.cpp) | **`11.96`** N45 / **`11.98 kGE`** SG13G2 (`1,227` FF, all `14` dual-rail Hamming(7,4) FSM FFs preserved) | **`1,164.69 / 377.27 / 244.33 MHz`** R2R | `tb_trimode_dcls` `1,640/1,640 PASS` (`escaped=0`); `trimode_dcls_safety.sby` **`4/4` PASS** (`mutant_bypass_gate` KILLED); `pod_tile_l0_coherency.sby` **`4/4` PASS** (`P0-POD-1`, `P0-POD-2`, `lockstep_mode_i=1`, `mutant_no_snoop` KILLED) |
| **Track C — `W4_130NM` Pruning & 49-Block Census** (`8d699f90`) | [`mosaic_core.sv`](../../rtl/core/mosaic_core.sv), [`mosaic_csr.sv`](../../rtl/core/mosaic_csr.sv), [`mosaic_vec_exec_pool.sv`](../../rtl/core/mosaic_vec_exec_pool.sv), [`w4_chimera_mpu_130nm.json`](../../products/w4_chimera_mpu/sku/w4_chimera_mpu_130nm.json), [`wave19b_w4_130nm_census.py`](../../scripts/wave19b_w4_130nm_census.py) | `W4_STD -> W4_130NM`: **`7,574 -> 3,574 kGE` N45 (`-52.8%`)** / **`9,222 -> 5,333 kGE` SG13G2 (`-42.2%`)**, FFs **`-56.4%`**, SRAM **`-42.5%`** | `vec_pool_compact` **`742.8 / 186.9 / 117.5 MHz`**; `idec_q_16` **`820.5 / 269.9 / 171.9 MHz`**; `rename_130nm_ck4` **`371.1 / 104.1 / 66.0 MHz`** | `W4_STD` hash `0x5199984f4dbc41e4` unchanged (`0` regressions); **`W4_130NM` (`0x33b7fd84c8fb2f01`) `6/6` AXI4 + `4/4` ELFs PASS** (`2.315` IPC CoreMark merged, `-2.49%` vs `W4_STD`!); `7/7` units + `4/4` PMM mutants KILLED |
| **Track D — Anti-Dark-Silicon Dual-FE & Virt/CFI Bridge** (`6137e147`) | [`mosaic_dual_fe_arb.sv`](../../rtl/core/mosaic_dual_fe_arb.sv), [`mosaic_chimera_v25_fe.sv`](../../rtl/core/mosaic_chimera_v25_fe.sv), [`mosaic_chimera_uop_bridge.sv`](../../rtl/core/mosaic_chimera_uop_bridge.sv), [`mosaic_smt_core.sv`](../../rtl/core/mosaic_smt_core.sv), [`dual_fe_coexec_isolation.sby`](../../formal/dual_fe_coexec_isolation.sby), [`tb_dual_fe_coexec.cpp`](../../sim/tb/tb_dual_fe_coexec.cpp) | `mosaic_dual_fe_arb`: **`15.25`** N45 / **`16.34 kGE`** SG13G2 (`440` FF, `0` SRAM); `v25_seqcam32_1w_256` delta **`+0 FF`**, **`+0.00 KiB` SRAM**, `+2.49/+4.74 kGE` | `mosaic_dual_fe_arb` **`1,078.98 / 358.56 / 222.93 MHz`** R2R | `tb_dual_fe_coexec` **`101/101 PASS`**; `dual_fe_coexec_isolation.sby` **`7/7 PASS` (`4/4` mutants KILLED)**; `v25_features` `114/114 ×2`, `v25_std` **`8.6006 CM/MHz`**, `v25_core_inline` `10/10`, `17/17` Chimera SBY zero regressions |

---

## 2. Integrated Post-Merge Performance (`W4_STD` vs `W4_130NM` on `master @ 6137e147`)

Both SKUs were rebuilt and executed end-to-end on the merged `master` tree (`make -C products/w4_chimera_mpu SKU=<SKU> sim-axi4 sim-elf-axi4`, `proto_err=0`, exact Spike-golden signatures):

| Real Compiled ELF (`mode=1/1/1`, AXI4) | `W4_STD` Wave 19A (`51f819f4`) | **Integrated `W4_STD` Wave 19B** (`ROB=128, PRF=160, 64K/64K`) | **Integrated `W4_130NM` Wave 19B** (`ROB=64, PRF=128, 32K/32K, -52.8% N45 / -42.2% 130nm`) | `W4_130NM` vs `W4_STD` Delta |
| :--- | :---: | :---: | :---: | :---: |
| **`coremark_perf_rva23.elf`** (`380,578` commits) | `163,215` cyc (`2.332` IPC) | **`160,282` cyc (`2.374` IPC)** | **`164,421` cyc (`2.315` IPC)** | **`-2.49%`** *(for `-42.2%..-52.8%` area!)* |
| **`dhrystone_rva23.elf`** (`119,526` commits) | `65,215` cyc (`1.833` IPC) | **`65,216` cyc (`1.833` IPC)** | **`67,886` cyc (`1.761` IPC)** | `-3.93%` |
| **`fp_vec_bench_rv64gcv.elf`** (`41,862` commits, `5/5` kernels) | `56,956` cyc (`0.735` IPC) | **`56,954` cyc (`0.735` IPC)** | **`57,096` cyc (`0.733` IPC)** | **`-0.27%`** *(on `COMPACT_PIPE128=1`!)* |
| **`wasm_sw_interp_rv64gc.elf`** (`322,427` commits) | `239,579` cyc (`1.346` IPC) | **`239,136` cyc (`1.348` IPC)** | **`236,580` cyc (`1.363` IPC)** | **`+1.11%` faster** |
| **Product AXI4 Regression Suite** (`boot`, 3× unaligned, `MEIP/SEIP`, `KVM H-ext`) | `6/6 PASS` | **`6/6 PASS`** (`0` proto errs) | **`6/6 PASS`** (`0` proto errs) | Parity |

> **Key Synergy Note:** Merging Track A's Per-Bank Writeback Arbiter with Track C's `W4_130NM` boosted `W4_130NM` CoreMark from `168,169` (`2.263` IPC pre-merge) to **`164,421` (`2.315` IPC)** — cutting **`> 52%`** of Nangate45 logic, **`42.2%`** of 130nm SG13G2 logic, **`56.4%`** of FFs, and **`42.5%`** of SRAM for only **`-2.49%`** CoreMark IPC!

---

## 3. Track-by-Track Engineering Summary

### Track A — Per-PRF-Bank Parallel Writeback Arbiter (`rtl/core/mosaic_wb_arbiter.sv`)
- Replaced the legacy serial cross-bank arbitration cascade with independent per-PRF-bank arbiters (`g_bank_arb`), pre-decoded registered bank/no-dest masks (`pend_bank_req_q`, `pend_nodst_v_q`), strict PRF-dest home-bank ownership with dynamic idle-bank routing for no-dest completions (`g_idle_bank_nodst`, preserving zero-crossbar `g_prf_wr_direct`), and parallel LSB/MSB dedicated no-dest arbiters (`g_ded_nodst`).
- Eliminated timing bottlenecks via O(log N) 2-level 4-way parallel prefix one-hot arbiters, balanced 4-way OR-tree muxes, Stage-1 fast-bypass duplicate pre-filtering (`fp_dup_fp_c`, `fp_rob_hits_pend_c`), draining-slot fast-bypass (`p_blocked_mask`), 1-write-port banked ready-table (`g_rt_bank_wr`), and 1-cycle pipelined PMU accumulation (`g_ctr_piped` under `USE_BANK_ARB=1`, keeping 0-cycle `g_ctr_direct` for `USE_BANK_ARB=0`).
- **Result (`w4_wb_arbiter_par`, `SOURCES=12, EXTRA_WB=4, EXTRA_RQ=10`):** `83.16 kGE` N45 @ `769.47 MHz` / `115.41 kGE` SG13G2 @ `215.52 MHz` TT / **`136.56 MHz` SS** (`5.25×` vs Wave 16C `26.0 MHz` SS).

### Track B — Tri-Mode Split / Fuse / Lockstep (`MR-S-DCLS`) & Pod L0 Coherency Fixes
- Implemented [`rtl/core/mosaic_trimode_dcls_ctrl.sv`](../../rtl/core/mosaic_trimode_dcls_ctrl.sv): runtime `SPLIT <-> FUSED <-> LOCKSTEP` controller with 7-bit systematic Hamming(7,4) 10-state dual-rail FSM (`45/45` codeword pairs verified `min d_H = 3`, all 14 physical dual-rail FFs preserved via `(* keep = "true", fsm_encoding = "none" *)`), $D=2$ temporal stagger pipelines, pre-publication external bus/MMIO clamp (`I-089`, `escaped_stores == 0`), Carter–Schneider TSC dual-rail heartbeat, sticky `lockstep_hard_lock_q`, and 8-channel online BIST/fault injection.
- Fixed `P0-POD-1` (`eff_mode_fused_c` keeps cross-slice snoops active across multi-cycle `FS_DRAIN_EXPORT`), `P0-POD-2` (`s*_rsp_valid_o` masked by `!do_flash_inv_c`), and added backwards-compatible `lockstep_mode_i = 1'b0` in [`rtl/core/mosaic_tile_l0_pod_coh.sv`](../../rtl/core/mosaic_tile_l0_pod_coh.sv) suppressing redundant cross-slice snoops in lockstep.

### Track C — `W4_130NM` Core Pruning, Shared Core Hooks & 49-Block Honest Silicon Census
- Parameterized [`rtl/core/mosaic_core.sv`](../../rtl/core/mosaic_core.sv) with `BR_CKPTS = 16` (tested `4/8/16`), `VEC_COMPACT_PIPE128 = 1'b0`, and `GENERATE_UNCONV = 1'b1` (`g_unconv`/`g_no_unconv`), preserving `W4_STD` (`cfg_hash = 0x5199984f4dbc41e4`) bit-exact while adding the trimmed **`W4_130NM`** SKU (`cfg_hash = 0x33b7fd84c8fb2f01`).
- Closed shared core hooks: `P0-POD-3` complete `o_inflight_busy` (L1D MSHRs/WBs/snoop/flush, D/I-PTW, `u_vec_lsu`, `u_iqueue`, `r1_valid_q`, active fetches) + `ext_admit_hold_i` drain deadlock fix; `chimera_ztso_en_i = 1'b0` OR'd into `ztso_en_c`; vector `Smnpm`/`Ssnpm` `vec_pmm_i`/`vec_pmm_priv_c` privilege alignment; `PMM_PMLEN16_EN = 1'b0` in [`rtl/core/mosaic_csr.sv`](../../rtl/core/mosaic_csr.sv); and 2-pass `VOP_MUL`+`VOP_MULH*` widening multiply (`F_MULW`) in [`rtl/core/mosaic_vec_exec_pool.sv`](../../rtl/core/mosaic_vec_exec_pool.sv) (`0` extra multipliers).
- Full 49-block synthesis & 3-corner OpenROAD STA ledger published in [`results/reports/wave19b-w4-130nm-silicon-census.md`](wave19b-w4-130nm-silicon-census.md):
  - **`W4_130NM` Bottom-Up Logic:** **`3,573.75 kGE`** N45 (`-52.8%`) / **`5,333.35 kGE`** SG13G2 (`-42.2%`), **`117,484` FFs (`-56.4%`)**, **`120.74 KiB` SRAM (`-42.5%`)**. *(Note: `wb_arb_w4` in the standalone Track C census reflects pre-merge `49.1 MHz` SS; after merging Track A, `w4_wb_arbiter_par` closes at `136.56 MHz` SS!)*
  - **Chimera `v25_seqcam32_1w_256` Area Share on `W4_130NM`:** **`3.20%` (N45) / `3.55%` (SG13G2)** of core logic, and **`6.12%` (N45) / `5.81%` (SG13G2)** of total silicon (logic + compiled SRAM).
  - **Remaining Top Core Fmax Bottlenecks Identified for Wave 20:** `disp_130nm` (`19.5 MHz` SS / `102.8 MHz` N45) and `lq_130nm_16x16` (`26.4 MHz` SS / `163.8 MHz` N45).

### Track D — Anti-Dark-Silicon Dual-Frontend Co-Execution & Generic Virt/CFI Bridge
- **D1 (`native_uoc_en_i = 1'b0` in `mosaic_chimera_v25_fe.sv`):** Repurposes the existing `17.9 KiB` `i_uop_cache` SRAM under `mode_key == 0` for Native RVA23 decoded/fused uop caching (`+0 FF`, `+0.00 KiB` extra SRAM, full `vmid`/`asid`/`code_gen`/`exec_perm`/`coh_inv` isolation) and exposes `chimera_ztso_req_o`.
- **D2 (`mosaic_dual_fe_arb.sv` + `mosaic_smt_core.sv` `ENABLE_DUAL_FE_HOOK = 1'b0`):** Simultaneous same-cycle Native Host + Chimera Guest co-issue with 4 QoS modes (`RR`, `HOST_PRIO` for 0-cycle VM-Exit readiness, `WEIGHTED`, `PRESSURE`), bounded anti-starvation, strict `{fe_src, hart_id, vmid, asid}` domain tagging, and non-blocking cross-hart SMC `coh_inv` FIFO with 0-cycle bypass and fail-closed overflow escalation (`15.25` N45 / `16.34 kGE` SG13G2, `440` FF, `1,078.98 / 358.56 / 222.93 MHz`).
- **D3 (`mosaic_chimera_v25_fe.sv` + `mosaic_chimera_uop_bridge.sv`):** Added 32-bit `sys_intercept_mask_i` converting masked guest `UOP_SYSTEM` lane `k` in-place to precise `EXC_VIRTUAL_INSN` (`cause = 5'd22`, preserving lanes `0..k-1` and squashing `k+1..W-1`), fixed `mem_size` clamp `3'd3 -> 3'd4` for 16B quadword `amocas.q`, and added generic CFI trap (`CAUSE_SW_CHECK = 5'd18`) & pointer-masking `TAG_META` passthrough.

---

## 4. Final Integrated Post-Merge Verification Gate

- **Policy & Isolation:** `DOCS_DIFF=0`; `make check-docs` PASS; `make check-records` (`186` packages / `271` cases + negative controls) PASS; `make check-isolation` (`11/11`) PASS; strict diff-level `R01`/`I09` zero-leak scan = **`0` leaks**.
- **Integrated Dual-SKU Lint:** `make -C products/w4_chimera_mpu SKU=W4_STD lint` & `SKU=W4_130NM lint` **PASS** (`0` Verilator `-Wall` warnings, `slang-tidy` `0` errors).
- **Integrated Dual-SKU AXI4 + 4/4 Spike-Golden ELFs:** Both `W4_STD` and `W4_130NM` **PASS** (`6/6` regressions + `4/4` ELFs each, `0` AXI4 protocol errors).
- **Integrated Post-Merge Formal Proofs (`15/15` tasks, `6/6` mutants KILLED):**
  - `formal/trimode_dcls_safety.sby`: `4/4` PASS (`bmc`, `prove` k-ind, `cover`, `mutant_bypass_gate` KILLED).
  - `formal/pod_tile_l0_coherency.sby`: `4/4` PASS (`bmc`, `prove` k-ind, `cover`, `mutant_no_snoop` KILLED).
  - `formal/dual_fe_coexec_isolation.sby`: `7/7` PASS (`bmc`, `prove` k-ind, `cover`, `mutant_domain_alias` / `mutant_skip_sys_intercept` / `mutant_drop_smc_inv` / `mutant_starve_guest` all KILLED).
- **Pre-Merge Track Regression Evidence (Verified on Individual Commits):** `tb_trimode_dcls` (`1,640/1,640`), `tb_dual_fe_coexec` (`101/101`), `tb_chimera_v25_features` (`114/114 ×2`), `v25_std` (`8.6006 CM/MHz`), `v25_core_inline` (`10/10`), `17/17` existing Chimera SBY, `tb_chimera_pod_4isa_concurrency` (`250/250`), `tb_pod_fusion_w2_w4` (`10/10`), `7/7` core CSR/H-ext/PMM/RVV/Zacas units + `4/4` PMM mutants + `MOSAIC_WB_MUTANT_DUAL_BANK_CLOBBER` KILLED.
