# Wave 26 Final Polish — Track 2B Closure Report (Core / W2 Pod / Chimera Contract / Provenance)

- **Worker:** `w26-core-pod-neon` (Swarm assignment `#800`)
- **Base Commit:** `df3175b925cf0388b100a739b1914064fb1a4529` (`codex/w26-final-polish`)
- **Worktree:** `swarm-w26-core-pod-neon-bd6a3641`
- **Status:** **ALL 6 HARD ACCEPTANCE GATES CLOSED** (`P1-CORE-03a`, `P0-CORE-01`, `P0-CORE-02`, `P0-POD-02`, `P0-POD-03`, `P0-CHIM-01`, `P1-VER-01`) with formal SBY proofs, live Verilator simulations, A/B negative-control mutant kills, `tb_w22_core_fullstack` `95/95 PASS`, Verilator `-Wall` `0` warnings, `R01 == 0`, and `tools/check_docs.py` `PASS`.

---

## 1. Executive Summary Matrix

| Gate ID | Finding Closed | RTL / Manifest Changes | Formal SBY Proof | Live Verilator / Script Proof | A/B Negative Control |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **`P1-CORE-03a`** | Svadu non-atomic PTE A/D read-modify-write hazard | `rtl/core/mosaic_ptw.sv` (`ST_AD_CMP` 2-beat CAS + `root_ppn_q` re-walk), `rtl/core/mosaic_core.sv` (`ptw_cas_lock_q`, `AMO_OP_CAS=9`, `aq/rl`, snoop abort, PMP W check, LR invalidation) | `formal/w26_core_svadu_cas.sby`: **4/4 PASS**; `formal/mmu_pg16k_hext_tlb.sby` Svadu: **4/4 PASS**; `formal/ptw_cancel.sby`: **PASS** | `sim/tb/tb_w26_core_svadu_cas.cpp` on live `Vw4_chimera_mpu_top`: **33/33 PASS** (T1–T6 incl. D-PTW + I-PTW peer remap/RSW/invalidate/mid-CAS snoop + mandatory `Svade`) | SBY `mutant_nonatomic`: **KILLED**; live core `-DMOSAIC_PTW_MUTANT_SVADU_NONATOMIC`: **KILLED** (`16 PASS, 17 FAIL`) |
| **`P0-CORE-01`** | Chimera-VM fetch bypassing final-PA PMP/PMA execute auth | `rtl/core/mosaic_core.sv` (`core_pma_fetch_exec_ok` on Legacy/Fast/CVM fetch + prefetcher PMP/PMA guard, `CVM_PMP_CHK` arbitrating `u_pmp` `x=1` before `CVM_IC_REQ`, `uoc_stream_en_q` gated on `cvm_pmp_page_uni_q`) | `formal/w26_core_fetch_pmp.sby`: **5/5 PASS** (`bmc`, `prove`, `cover`, 2 mutants KILLED) | `sim/tb/tb_w26_core_fetch_pmp.cpp` on live `Vw4_chimera_mpu_top` (`ENABLE_CHIMERA_VM_FETCH=1`): **32/32 PASS** (Legacy+Fast native, Bare pre-warmed L1I dynamic revoke, Sv48 PMP/256B sub-page/PMA device/PBMT=IO, `0` unauthorized IMEM reads, recovery) | SBY `mutant_cvm_skip_pmp` & `mutant_skip_pma`: **KILLED**; live core `-DMOSAIC_CORE_MUTANT_CVM_SKIP_FETCH_PMP`: **KILLED** (`23 PASS, 9 FAIL`) |
| **`P0-CORE-02`** | LSQ ROB-age STLF byte-forwarding cross-wrap lifetime | `rtl/core/mosaic_load_queue.sv` (extended `LANE_SRC_W` with `snap_auth_v` + post-capture retirement detection `snap_retired_v` in `p_late_alias_snoop`) | `formal/w26_core_lsq_wrap.sby`: **4/4 PASS** (`bmc` d12, `prove` k-induction, `cover` 5/5, mutant KILLED); `formal/w26_lq_ring.sby`: **7/7 PASS** | `sim/tb/tb_w26_core_lsq_wrap.cpp`: **6/6 PASS** (41 full 64-entry ROB wraps, 120/120 randomized loads exact vs monotonic reference model) | SBY `mutant_rob_age_wrap`: **KILLED**; Verilator `-DMOSAIC_LQ_MUTANT_ROB_AGE_WRAP`: **KILLED** (`1 PASS, 5 FAIL`, 22/120 mismatches) |
| **`P0-POD-02` & `P0-POD-03`** | W2 Pod raw DMEM store exposure in lockstep & tied-off `pending_obligations_i=0` / FUSED Slice-1 park | `products/w4_chimera_mpu/rtl/w2_pod_top.sv` (DCLS-gated 4-entry fault-clamped authorized side-effect port + raw lockstep write suppression; live `pending_obligations_c` + `pre_trans_hold_c` + `s1_fused_park_c`), `sim/tb/tb_w25_5_mcu_family.cpp` (T4.4 & T4.5) | `formal/pod_shared_vpu_isolation.sby`: **7/7 PASS**; `formal/trimode_dcls_safety.sby`: **4/4 PASS** | `scripts/run_w26_w2_lockstep.py`: `w2_pod_top` **26/26 PASS** (`0` raw escapes, `0` backpressure errors, clean 10-cycle Slice-1 `SPLIT->FUSED->SPLIT` drain/park/resume), `tb_w26_pod_vpu_delivery` **PASS** | `-DMOSAIC_W2_POD_MUTANT_RAW_STORE_ESCAPE`: **KILLED** (`20 PASS, 6 FAIL`) |
| **`P0-CHIM-01`** | Chimera Omni/Nano write-lock TOCTOU, CRC bypass, uninitialized SRAM fail-closed, abort recovery | `rtl/core/mosaic_chimera_ctrl.sv` (TOCTOU fix, subword-4 CRC fix, dual-bank scrub on failed validate/invalidate, `REQUIRE_CRC_EN`), `rtl/core/mosaic_chimera_nano_mcu_fe.sv` (`cfg_lock_i != 2'b00`, 256b `lut_written_q`/`tpl_written_q` fail-closed `FAULT_UNKNOWN_OP=21`, quiesce + non-empty manifest) | `formal/w26_core_chimera_pack_lock.sby`: **7/7 PASS** (`bmc` d14, `prove` unbounded k-induction, `cover` 5/5, 4/4 mutants KILLED); `formal/chimera_omni_primitives.sby`: **4/4 PASS** | `sim/tb/tb_w26_core_chimera_pack_lock.cpp`: **47/47 PASS**; `isa_oracles.check_r01('.')`: **`R01 == 0`** (14 files) | SBY 4/4 mutants (`omni_bypass_lock`, `omni_skip_crc`, `nano_bypass_lock`, `nano_skip_tbl_init` step 9): **KILLED**; Verilator mutant: **KILLED** (`26 PASS, 21 FAIL`) |
| **`P1-VER-01`** | `ELAB_CFG_HASH` missing `SYNC_PRED_SRAM`, `ENABLE_TILE_L0`, BTB, RAS | `products/w4_chimera_mpu/rtl/w4_chimera_mpu_pkg.sv`, `w4_chimera_mpu_top.sv`, `scripts/gen_product_manifest.py`, + 7 synchronized live F2/PnR hash expectations (`W4_STD_PROD` = `0x5bb15599ff778996`) | N/A (compile-time elaboration assertion `-DW4_ENFORCE_CFG_HASH`) | 7-case Verilator elaboration hash matrix: **7/7 PASS**; `tb_w26_core_cfg_hash`: **7/7 PASS**; `gen_product_manifest.py --check-cfg-hash`: **PASS**; `aws_f2/hdk/test_hdk_entrypoint.py`: **PASS** | Legacy hash `0x75b80555d788dd1f` rejected by both `--check-cfg-hash` (`rc=2`) and Verilator `-DW4_ENFORCE_CFG_HASH` elaboration |

---

## 2. Detailed Verification Evidence & Commands

### 2.1 `P1-CORE-03a` — Svadu Atomic PTE A/D Compare-and-Swap
- **Mechanism:**
  - `rtl/core/mosaic_ptw.sv`: Added `ST_AD_CMP` (3'd4) and `root_ppn_q`. When `adue_en_i == 1` and leaf PTE requires `A`/`D` update, the walker enters `ST_AD_CMP` and emits an atomic compare-read (`we=0, wstrb=8'hFF, wdata=pte_q`). On exact match (`pte_rsp_rdata_i == pte_q`), it proceeds under the held bus lock to `ST_AD_UPD` (`we=1, wstrb=8'hFF, wdata=pte_ad_wdata_c`). On mismatch, it issues **zero writes** and restarts from `root_ppn_q` (`ST_READ`). When `adue_en_i == 0`, mandatory `Svade` raises page faults identically to baseline.
  - `rtl/core/mosaic_core.sv`: Drives `dmem_req.{amo,amo_op,aq,rl} = {1'b1, AMO_OP_CAS(9), 1'b1, 1'b1}` on both CAS beats for D-PTW and I-PTW, serializes other dmem masters while `ptw_cas_lock_q != 0`, aborts the compare beat (`~ptw_cas_exp_q`) on concurrent `ext_write_valid` snoop hits (`ptw_cas_snoop_hit_c`) or local store drains, enforces PMP `W` permission during `ST_AD_CMP`, and notifies the local LR/SC reservation monitor on PTE writebacks.
- **Commands & Results:**
  - `sby -f formal/w26_core_svadu_cas.sby`: **4/4 PASS** (`bmc_cas`, `prove_cas`, `cover_cas`, `mutant_nonatomic` KILLED).
  - `sby -f formal/mmu_pg16k_hext_tlb.sby bmc_svadu prove_svadu cover_svadu mutant_ptw_svadu_no_write`: **4/4 PASS**.
  - `sby -f formal/ptw_cancel.sby`: **PASS**.
  - Live `Vw4_chimera_mpu_top` (`W4_STD_PROD`):
    - Fixed (`build/w26_core_top_fixed/Vw4_svadu_cas`): **`33 PASS, 0 FAIL`** (T1 positive load/store 2-beat CAS, T2 peer remap `PA_A->PA_B` + `RSW=2'b11`, T3 peer invalidate `V=1->0` + `RSW=2'b10`, T4 mid-`ST_AD_CMP` snoop invalidation abort + re-walk to `PA_C | RSW=2'b01`, T5 mandatory `Svade` `cause=13` with 0 writes, T6 I-PTW Svadu atomic CAS + peer code remap).
    - Mutant (`-DMOSAIC_PTW_MUTANT_SVADU_NONATOMIC`): **`16 PASS, 17 FAIL`** (**KILLED**, demonstrating old blind write clobbers peer remap/RSW and resurrects `V=1`).

### 2.2 `P0-CORE-01` — Fetch Final-PA PMP/PMA Execution Authorization
- **Mechanism:**
  - `rtl/core/mosaic_core.sv`: Added shared `core_pma_fetch_exec_ok(pa, pbmt)` rejecting device physical addresses (`mosaic_pa_device` / `is_device_addr`) and `Svpbmt` IO (`pbmt == 2'd2`) on all three fetch engines (Legacy, Fast line-buffer + prefetcher guard, and Chimera-VM).
  - Added `CVM_PMP_CHK` (3'd5) in `g_chimera_vm_fetch` between bare/ITLB PA resolution and `CVM_IC_REQ`, arbitrating `u_pmp` with `x=1, priv=csr_priv`. On PMP/PMA denial or in-flight invalidation (`cvm_tlb_or_all_inv_c`, which includes `csr_pmp_or_sec_we_c`), emits exact `EXC_INSN_ACCESS` (`mcause=1`) with zero L1I/IMEM traffic. Gated `uoc_stream_en_q` on `cvm_pmp_page_uni_q` so sub-page PMP boundaries never skip per-beat PMP checks.
- **Commands & Results:**
  - `sby -f formal/w26_core_fetch_pmp.sby`: **5/5 PASS** (`bmc_fetch_pmp`, `prove_fetch_pmp`, `cover_fetch_pmp`, `mutant_cvm_skip_pmp` KILLED, `mutant_skip_pma` KILLED).
  - Live `Vw4_chimera_mpu_top` (`W4_STD_PROD`, `ENABLE_CHIMERA_VM_FETCH=1`):
    - Fixed (`build/w26_core_top_fixed/Vw4_fetch_pmp`): **`32 PASS, 0 FAIL`** (T1a Legacy & T1b Fast native PMP/PMA/PBMT=IO, T2 Bare Chimera-VM pre-warmed L1I + dynamic PMP `X=1->0` revoke without `fence.i`, T3 Sv48 ITLB->PA PMP deny, 256B sub-page PMP split inside one 4KB page, PMA device UART deny, `menvcfg.PBMTE=1` PBMT=IO deny, `0` unauthorized IMEM bus reads, clean trap recovery).
    - Mutant (`-DMOSAIC_CORE_MUTANT_CVM_SKIP_FETCH_PMP`): **`23 PASS, 9 FAIL`** (**KILLED**, catching unauthorized execution of pre-warmed/denied guest bytecode + 8 PMP-denied & 5 UART IMEM bus fetches).

### 2.3 `P0-CORE-02` — LSQ ROB-Age STLF Cross-Wrap Lifetime
- **Mechanism:**
  - `rtl/core/mosaic_load_queue.sv`: Extended per-byte STLF snapshot metadata (`LANE_SRC_W`) with `snap_auth_v` (recording whether the forwarding store was already retired at snapshot capture) and tracked post-capture retirement (`snap_retired_v = snap_auth_v || snap_post_ret_v`) in `p_late_alias_snoop`, eliminating cross-wrap ROB-index reuse mis-forwarding and false match bugs.
- **Commands & Results:**
  - `sby -f formal/w26_core_lsq_wrap.sby`: **4/4 PASS** (`bmc_lsq_wrap` depth 12, `prove_lsq_wrap` unbounded k-induction, `cover_lsq_wrap` 5/5, `mutant_rob_age_wrap` KILLED).
  - `sby -f formal/w26_lq_ring.sby`: **7/7 PASS**.
  - `sim/tb/tb_w26_core_lsq_wrap.cpp`: Fixed **`6 PASS, 0 FAIL`** (41 full 64-entry ROB wraps, 120/120 randomized loads exact vs monotonic byte-generation reference model); Mutant (`-DMOSAIC_LQ_MUTANT_ROB_AGE_WRAP`) **`1 PASS, 5 FAIL`** (**KILLED**, 22/120 mismatches).

### 2.4 `P0-POD-02` & `P0-POD-03` — W2 Pod Authorized Side-Effect Port & FUSED Slice-1 Park/Drain
- **Mechanism:**
  - `products/w4_chimera_mpu/rtl/w2_pod_top.sv`:
    - `P0-POD-02`: Added `ext_store_ready_i`, `ext_store_auth_active_o`, `dcls_raw_store_escape_o`, and a 4-entry fault-clamped DCLS-authorized side-effect FIFO (`auth_st_*_q`). Suppressed raw Slice-0/Slice-1 DMEM writes on `s0_dmem_req_*_o`/`s1_dmem_req_*_o` during `in_lockstep_c || auth_st_clamped_c`, providing local `D=2`-staggered store acks and load-after-store drain ordering.
    - `P0-POD-03`: Replaced tied-off `pending_obligations_i = 8'd0` with real `pending_obligations_c` (covering Slice-0/Slice-1 IMEM, DMEM, VPU, `inflight_busy`, `u_shared_vpu.o_busy_o`, and authorized store queue/inflight counts), exposed `pending_obligations_o` and `s1_fused_parked_o`, added `pre_trans_hold_c` for pre-transition fetch halt, and parked Slice-1 admission (`s1_fused_park_c`) throughout `FS_FUSED_RUN`.
  - `sim/tb/tb_w25_5_mcu_family.cpp`: Updated `W2PodHarness` to commit external lockstep RAM/device writes exclusively from `ext_store_valid_o && ext_store_ready_i`, verify `raw_lockstep_store_escapes == 0` and backpressure payload stability (`bp_stability_errs == 0`), and added T4.4 (POD-02 normal + 4x backpressure w/ 12-cycle stall burst + fault-under-backpressure) and T4.5 (POD-03 mid-loop active Slice-1 scalar+DMEM+VPU `SPLIT -> FUSED -> SPLIT` drain/park/resume).
- **Commands & Results:**
  - `python3 scripts/run_w26_w2_lockstep.py --jobs 2 --out build/w26_w2_lockstep --report build/w26_w2_lockstep/receipt.json`:
    - `w2_pod_top`: **`26 PASS, 0 FAIL`** (T4.4: `raw_esc=0, bp_errs=0, sum=0xaaa`; T4.5: `drain_cycs=10, oblig_at_req=2, s1_vpu=2->8, s1_sum=36, s1_v3=[8,16,24,32], done=0xbeef`).
    - `tb_w26_pod_vpu_delivery`: **PASS**.
    - `formal/pod_shared_vpu_isolation.sby`: **7/7 PASS**.
    - `formal/trimode_dcls_safety.sby`: **4/4 PASS**.
  - Mutant (`-DMOSAIC_W2_POD_MUTANT_RAW_STORE_ESCAPE`): **`20 PASS, 6 FAIL`** (**KILLED**).

### 2.5 `P0-CHIM-01` — Chimera Omni & Nano Trusted Pack-Load & Write-Lock Contract
- **Mechanism:**
  - `rtl/core/mosaic_chimera_ctrl.sv`: Eliminated simultaneous `cfg_valid_i && xcmd_valid_i` TOCTOU race, closed zero-subword-4 silent CRC bypass (`staged_crc_en_q <= 1'b1`), enforced clean staged-state reset and dual-bank shadow scrub on failed `VALIDATE`/`PREVALIDATE` and `INVALIDATE` without corrupting the active bank, and added `REQUIRE_CRC_EN` + negative-control mutants.
  - `rtl/core/mosaic_chimera_nano_mcu_fe.sv`: Enforced full 2-bit write lock (`cfg_locked_c = (cfg_lock_i != 2'b00)`) across config writes and all mutating XCMDs (`STAGE`, `PREVALIDATE`, `BEGIN_LOAD`, `VALIDATE`, `ACTIVATE`, `INVALIDATE`), closed `cfg_valid_i && xcmd_valid_i` TOCTOU race, added 256-bit `lut_written_q` and `tpl_written_q` initialization bitmaps failing closed with `FAULT_UNKNOWN_OP (21)` on uninitialized/aborted entries, and enforced quiesce + non-empty manifest validation. Strictly `R01 == 0`.
- **Commands & Results:**
  - `sby -f formal/w26_core_chimera_pack_lock.sby`: **7/7 PASS** (`bmc_pack_lock` depth 14 PASS, `prove_pack_lock` unbounded k-induction PASS, `cover_pack_lock` 5/5 PASS, `mutant_omni_bypass_lock` KILLED, `mutant_omni_skip_crc` KILLED, `mutant_nano_bypass_lock` KILLED, `mutant_nano_skip_tbl_init` KILLED at step 9).
  - `sby -f formal/chimera_omni_primitives.sby`: **4/4 PASS**.
  - `sim/tb/tb_w26_core_chimera_pack_lock.cpp`: Fixed **`47 PASS, 0 FAIL`**; Mutant **`26 PASS, 21 FAIL`** (**KILLED**).
  - `tools/chimera/isa_oracles.py::check_r01(".")`: **`R01 == 0`** across all 14 `rtl/core/mosaic_chimera_*.sv` files.

### 2.6 `P1-VER-01` — `ELAB_CFG_HASH` Completeness
- **Mechanism:**
  - `products/w4_chimera_mpu/rtl/w4_chimera_mpu_pkg.sv`: Extended `w4_compute_cfg_hash64` with 4 defaulted trailing arguments (`sync_pred_sram_cfg=2'd2`, `enable_tile_l0_cfg=2'd2`, `btb_entries=16'd128`, `ras_entries=8'd16`), mixing `w4 = {btb_entries, ras_entries, 38'd0, eff_tile_l0, eff_sync_pred}` via `w4_mix64`.
  - `products/w4_chimera_mpu/rtl/w4_chimera_mpu_top.sv`: Passes `{1'b0, SYNC_PRED_SRAM}`, `{1'b0, ENABLE_TILE_L0}`, `16'(MOSAIC_BTB_ENTRIES)`, and `8'(MOSAIC_RAS_ENTRIES)` into `ELAB_CFG_HASH`.
  - `products/w4_chimera_mpu/scripts/gen_product_manifest.py`: Bit-identical `w4` fold, CLI overrides (`--sync-pred-sram`, `--enable-tile-l0`, `--btb-entries`, `--ras-entries`), and header/JSON export of `kSyncPredSram`, `kEnableTileL0`, `kBtbEntries`, `kRasEntries`.
  - Canonical SKU hashes: `W4_STD=0xb2113c9f3f0dc8f0`, `W4_STD_SQ32=0x7a873d73f99aad4e`, `W4_N1=0x7d61e8c4d635b071`, `W4_SMT=0xaed9b25a51484e80`, `W4_130NM=0x67441b173e78f065`, **`W4_STD_PROD=0x5bb15599ff778996`** (replaces legacy `0x75b80555d788dd1f`).
  - Synchronized 7 live F2/PnR hash-expectation scripts/tests (zero historical reports altered; zero forbidden files touched):
    - `products/w4_chimera_mpu/fpga/aws_f2/hdk/test_hdk_entrypoint.py`
    - `products/w4_chimera_mpu/fpga/aws_f2/scripts/gen_f2_bringup_manifest.py`
    - `products/w4_chimera_mpu/fpga/aws_f2/scripts/gen_f2_pod_manifest.py`
    - `products/w4_chimera_mpu/fpga/aws_f2/tb_aws_f2_cl_cosim.cpp`
    - `products/w4_chimera_mpu/pnr/icsprout55_w4_prod/run_prod_core_ics55_synth.py`
    - `products/w4_chimera_mpu/pnr/icsprout55_w4_prod/run_prod_tile_l0_16macro_sim.sh`
    - `products/w4_chimera_mpu/pnr/icsprout55_w4_prod/run_top_floorplan.py`
- **Commands & Results:**
  - `gen_product_manifest.py --sku W4_STD_PROD --check-cfg-hash 0x5bb15599ff778996`: **PASS**; `--check-cfg-hash 0x75b80555d788dd1f`: **REJECTED (`rc=2`)**.
  - 7-case Verilator elaboration hash matrix (`-DW4_ENFORCE_CFG_HASH`): **7/7 PASS** (`W4_STD_PROD` PASS, legacy `0x75b80555d788dd1f` REJECTED, `SYNC_PRED_SRAM=0`=`0x9bc04e1e477971fa`, `ENABLE_TILE_L0=0`=`0xdbc34f664f7919f5`, `BTB=256`=`0x591156196b7389e2`, `RAS=32`=`0x2531619a0f660916`, `w4_chimera_mpu_axi4_top`=`0x5bb15599ff778996`).
  - `sim/tb/tb_w26_core_cfg_hash.cpp` on live `Vw4_chimera_mpu_top`: **`7 PASS, 0 FAIL`**.
  - `python3 -B products/w4_chimera_mpu/fpga/aws_f2/hdk/test_hdk_entrypoint.py`: **PASS**.

### 2.7 Cross-Cutting Regressions & Hygiene
- `sim/tb/tb_w22_core_fullstack.cpp` on live `Vw4_chimera_mpu_top` (`W4_STD_PROD`, `ELAB_CFG_HASH=0x5bb15599ff778996`): **`95 PASS, 0 FAIL`** (zero regressions across all 11 full-stack suites).
- Verilator `-Wall` lint on `w4_chimera_mpu_top`, `w2_pod_top`, and `mosaic_chimera_nano_mcu_fe`: **`0` warnings, `0` errors**.
- `python3 tools/check_docs.py`: **`PASS`** (`git_whitespace: PASS`, `claim_gate_checks: 12`).
- `tools/chimera/isa_oracles.py::check_r01(".")`: **`R01 == 0`** across all 14 `rtl/core/mosaic_chimera_*.sv` files.
- **Exclusive Ownership Audit:** `0` forbidden files touched (zero edits under `products/w4_chimera_mpu/cluster/*`, `rtl/core/mosaic_coh_sentinel.sv`, `rtl/core/mosaic_l2_*`, `products/w4_chimera_mpu/bus/w4_chimera_mpu_axi4_bridge.sv`, `formal/w26_nc_axi.sby`, `scripts/run_w26_moxor_cluster.py`, `scripts/run_w26_nc_*.py`, or `products/w4_chimera_mpu/fpga/tang_console_138k_*/`).

---

## 3. Residual Boundaries & Honesty Notes
- **Historical Frozen Receipts:** Frozen pre-Wave-26 audit/signoff artifacts (e.g., historical `results/reports/*`, `PNR_SIGNOFF.md`, `vu47p_*capacity_plan.json`) intentionally retain the historical pre-`P1-VER-01` hash `0x75b80555d788dd1f` as recorded at their respective archival commits; all live RTL, manifest generators, F2 bringup/HDK tests, and PnR launcher scripts now enforce `0x5bb15599ff778996`.
- **Two-Stage `mosaic_ptw2.sv` Scope:** `P1-CORE-03a` closes single-stage `Svadu` CAS in `rtl/core/mosaic_ptw.sv` and its bus/coherence/PMP arbitration in `rtl/core/mosaic_core.sv` (both D-PTW and I-PTW). Two-stage VS/G-stage hypervisor walks in `mosaic_ptw2.sv` remain governed by `Svade` (`hstatus`/guest page faults when `A/D=0`).
- **Simulation / Formal Attribution:** All claims in this report are verified via SymbiYosys (Z3/slang) formal proofs and Verilator 5.052 RTL simulation; no FPGA bitstream or silicon hardware run was performed by Track 2B.
