# Wave 27 Phase 27.1 Track 27.1B Closure Report

- **Track:** Wave 27 Phase 27.1 Track 27.1B (`P1-W4-CTRL-01`, `P0-POD-PACK-01`, `P1-PMU-01`)
- **Branch:** `w27-track-271b` (based on `c3fc7be5`)
- **Status:** **PASS — All 3 Deliverables, Formal Proofs, 5-Workload PMU Gate, Regressions, Lint, and Yosys Slang Gates Passed**
- **Machine-readable companion:** `results/reports/w27_closure/phase27_1b_report.json`

---

## 1. Executive Summary & Deliverables

| Deliverable | Summary of RTL & Verification Closure | Verification Result |
| :--- | :--- | :--- |
| **[P1-W4-CTRL-01]** W4 `chimera_cfg` / `chimera_xcmd` Handshake & Fault Export | Exported 8 backward-compatible outputs (`chimera_cfg_ready_o`, `chimera_cfg_reject_o`, `chimera_xcmd_ready_o`, `chimera_xcmd_ok_o`, `chimera_xcmd_reject_o`, `chimera_xcmd_fault_code_o[4:0]`, `chimera_pack_state_o[2:0]`, `chimera_pack_hash_o[63:0]`) on `mosaic_core` and `w4_chimera_mpu_top`, tied safely to `0` when `ENABLE_CHIMERA_VM_FETCH==0`. Zero `PINMISSING` breakage across all existing wrappers. | `tb_w27_271b_ctrl_handshake`: **33/33 PASS** (`VM_ON`, 0 contract violations / 1,685 cyc), **8/8 PASS** (`VM_OFF`).<br>SBY `w27_271b_ctrl_handshake.sby`: **3/3 PASS** (`bmc_single` d=20, `bmc_dual` d=20, `cover_dual` 4/4 traces). |
| **[P0-POD-PACK-01]** Pod External Pack-Load & Decoupled 4->8 Guest Feed | Decoupled `CVM_EMIT_W = min(CORE_DECODE_W, 4)` (`CVM_COLD_EMIT_W <= 2`) in `mosaic_core` with a 2-entry elastic feed/zero-pad adapter into `CORE_DECODE_W` (`0`-cycle pass-through on W4; live `cvm_feed_starve_pulse_c` telemetry on W8). Exposed per-hart `c0_chimera_*` / `c1_chimera_*` request + handshake/fault/status ports on `mosaic_fused_dualcore`, `w4_pod_top`, and `w8_pod_top` (SPLIT = independent dual-hart load; FUSED/LOCKSTEP = C0 single-point authority, C1 gated & rejected with `FAULT_CTRL_LOCKED=18`; uncommitted drain before mode switch). Wired `COLD_SHADOW_BANK_EN` to `u_c0`/`u_c1`. Fixed pre-existing SMC byte-queue flush hazard (`u_cvm_fetch.smc_inv_valid_i`) and `DCLS_FS_FUSED_RUN_C` state match. | `tb_w27_271b_pod_pack` (`W4_POD`): **31/31 PASS** (0 violations / 1,507 cyc, Hot 3.49x vs Cold).<br>`tb_w27_271b_pod_pack` (`W8_POD`): **31/31 PASS** (0 violations / 1,546 cyc, Hot 3.43x vs Cold, `cvm_feed_starve_cyc=327`).<br>Regressions: `tb_w22_core_fullstack` **95/95 PASS**, `tb_w26_pod_recovery` **PASS** (fused + dual), `run_w26_pod_dirty_origin.py` **PASS** (48/48 cases, 384/384 writes). |
| **[P1-PMU-01]** Orthogonal TMA PMU & Exact Timed-Window Probe | Kept legacy 28 `tma_ctr_q[0..27]` indices 100% backward compatible and added orthogonal 24-counter `tma_diag_pmu_flat_o[767:0]` separating (A) effective request blocked (`0..5`), (B) physical queue full incl. exact L1D MSHR shadow tracker (`6..11`), (C) strictly partitioned commit/retire head blocked (`12..14`), and (D) branch-type redirects / BTB miss / RAS overflow / FTQ empty / `cvm_feed_starve` / `br_rec_fire` (`15..23`). Added reusable `sim/tb/mosaic_timed_window.hpp` (`mcycle`-edge windowing) and fixed `MOSAIC_CORE_HAS_POD_DONOR` `ifdef` guarding `.ENABLE_TMA_PMU` in `mosaic_fused_dualcore`. | `tb_w27_271b_pmu_window`: **22/22 PASS** across all 5 canonical W4 workloads (`dmem_latency=18`). Exact 0-cycle regression & Spike 4-word golden match (`132,756 / 46,411 / 15,068 / 23,320 / 268,129`), exact L1 conservation, Astra SQ/MSHR confounds fully decomposed. |

---

## 2. File Ownership & Change Inventory

All edits are strictly inside the Track 27.1B exclusive file list:

### Modified RTL (5 files)
- `rtl/core/mosaic_core.sv` — Exported full `chimera_cfg` / `chimera_xcmd` handshake & fault outputs; decoupled `CVM_EMIT_W <= 4` with elastic widen-to-`CORE_DECODE_W` feed adapter (`g_cvm_widen_adapt` / `g_cvm_direct_adapt`) + `cvm_feed_starve_pulse_c`; wired PPN-filtered `cvm_uoc_coh_inv_c` to `u_cvm_fetch.smc_inv_valid_i`; added 24-counter orthogonal `tma_diag_pmu_flat_o` (with real L1D MSHR occupancy shadow ring); hoisted `cvm_tlb_or_all_inv_c` declaration for strict IEEE 1800-2017 `read_slang` compliance.
- `products/w4_chimera_mpu/rtl/w4_chimera_mpu_top.sv` — Exported backward-compatible `chimera_*` handshake/fault/status outputs and `tma_diag_pmu_flat_o`; fixed `CHIMERA_NANO_EN` parameter declaration order before `COLD_SHADOW_BANK_EN` for strict `read_slang` compliance.
- `rtl/core/mosaic_fused_dualcore.sv` — Added backward-compatible per-hart `c0_chimera_*` / `c1_chimera_*` request + handshake/fault/status ports and `c{0,1}_tma_diag_pmu_flat_o`; implemented SPLIT independent load vs FUSED/LOCKSTEP C0 single-point authority (C1 gated & rejected with `FAULT_CTRL_LOCKED=18`), uncommitted drain & mode-switch gating (using exact `DCLS_FS_FUSED_RUN_C = 7'b0011_110`); wired `COLD_SHADOW_BANK_EN` to `u_c0`/`u_c1`; moved `.CORE_TLB_SETS`, `.CORE_TLB_WAYS`, `.ENABLE_TMA_PMU` outside `` `ifdef MOSAIC_CORE_HAS_POD_DONOR ``.
- `products/w4_chimera_mpu/rtl/w4_pod_top.sv` — Exposed default-`'0` per-hart `c0_chimera_*` / `c1_chimera_*` request + handshake/fault/status ports and `c{0,1}_tma_diag_pmu_flat_o`.
- `products/w4_chimera_mpu/rtl/w8_pod_top.sv` — Exposed default-`'0` per-hart `c0_chimera_*` / `c1_chimera_*` request + handshake/fault/status ports and `c{0,1}_tma_diag_pmu_flat_o`.

### New Verification & Infrastructure Files (8 files)
- `sim/tb/mosaic_timed_window.hpp` — Reusable C++ `mcycle`-edge exact timed-window probe, legacy + orthogonal PMU snapshot/delta decoder, conservation & orthogonal invariant checker, and JSON emitter.
- `sim/tb/tb_w27_271b_ctrl_handshake.cpp` — Standalone W4 Chimera handshake & fault contract TB (`VM_ON` + `VM_OFF`).
- `sim/tb/tb_w27_271b_pod_pack.cpp` — Dual-hart W4 Pod & W8 Pod pack-load, authority, mode-switch, rollback, cold-vs-hot equivalence, and W8 4->8 feed starvation TB.
- `sim/tb/tb_w27_271b_pmu_window.cpp` — 5-workload canonical W4 exact timed-window & orthogonal PMU verifier.
- `formal/w27_271b_ctrl_handshake.sv` — Formal SVA harness proving `mosaic_chimera_ctrl` handshake & fault-outcome uniqueness in single-bank and dual-bank modes.
- `formal/w27_271b_ctrl_handshake.sby` — SymbiYosys config (`bmc_single`, `bmc_dual`, `cover_dual`).
- `results/reports/w27_closure/phase27_1b_report.md` — This report.
- `results/reports/w27_closure/phase27_1b_report.json` — Machine-readable closure summary & 5-workload PMU dataset.

---

## 3. Deliverable 1 (`[P1-W4-CTRL-01]`) Proof Summary

### 3.1 Verilator Handshake & Fault Contract TB (`tb_w27_271b_ctrl_handshake`)

| Variant | Checks | Contract Violations | Key Observed Counters | Result |
| :--- | :---: | :---: | :--- | :---: |
| `w4_chimera_mpu_top` (`W4_STD_PROD`, `VM=1`) | **33 / 33** | **0** | `1,685` cycles, `xcmd_acc=27`, `cfg_acc=1634`, `busy_wait_cyc=10` | **PASS** |
| `w4_chimera_mpu_top` (`W4_STD_PROD`, `VM=0`) | **8 / 8** | **0** | All 8 handshake/fault/status outputs tied to `0` under active reqs | **PASS** |

Scenarios verified on `VM_ON`:
1. 1-cycle valid pulse & sustained multi-cycle valid handshake for both `chimera_cfg` and `chimera_xcmd`.
2. Duplicate submit & protocol sequence rejection (`FAULT_BAD_ORDER` / `FAULT_BUSY`).
3. Busy quiet-switch & WB-busy backpressure (`xcmd_ready_o == 0` while busy, exact 1-cycle completion/reject after acceptance).
4. Mid-load switch interrupt (`FAULT_SWITCH_INTR=17`) and clean recovery.
5. Bad-pack hash rejection (`FAULT_BAD_HASH=13`), active pack hash preservation, and clean good-pack retry (`ebpf_pack` + `dbt_pack`).

### 3.2 SymbiYosys Formal Proof (`formal/w27_271b_ctrl_handshake.sby`)

| Task | Engine | Depth / Scope | Result |
| :--- | :--- | :--- | :---: |
| `bmc_single` | `smtbmc z3` | Depth 20, single-bank `mosaic_chimera_ctrl` | **PASS (`rc=0`)** |
| `bmc_dual` | `smtbmc z3` | Depth 20, dual-bank `mosaic_chimera_ctrl` | **PASS (`rc=0`)** |
| `cover_dual` | `smtbmc z3` | 4 reachability witnesses (`trace0..3`: steps 4, 10, 10, 12) | **PASS (`rc=0`)** |

---

## 4. Deliverable 2 (`[P0-POD-PACK-01]`) Proof Summary

### 4.1 W4 Pod & W8 Pod External Pack-Load Verification (`tb_w27_271b_pod_pack`)

| Pod Target | Checks | Contract Violations | Cycles | SPLIT Dual-Hart (`C0 eBPF` + `C1 DBT`) | FUSED Authority (`C0` ok, `C1` locked) | Mid-Load Mode Switch | Bad-Pack Rollback | Cold -> Fill -> Hot (Speedup) | `cvm_feed_starve_cyc` |
| :--- | :---: | :---: | :---: | :--- | :--- | :--- | :--- | :--- | :---: |
| `w4_pod_top` (`VM=1,PMU=1`) | **31 / 31** | **0** | `1,507` | C0 `x8=6593`; C1 `x8=412,x11=2260,x14=3708,mem=0` | C0 DBT exact; C1 rejected `FAULT_CTRL_LOCKED=18` | `settle_extra=62`, 4 eBPF passes exact | `FAULT_BAD_HASH=13`, prior active hash preserved | `220 -> 147 -> 63` cyc (**3.49x**) | `0` (direct 4-wide) |
| `w8_pod_top` (`VM=1,PMU=1`) | **31 / 31** | **0** | `1,546` | C0 `x8=6593`; C1 `x8=412,x11=2260,x14=3708,mem=0` | C0 4->8 DBT exact; C1 rejected `FAULT_CTRL_LOCKED=18` | `settle_extra=37`, 4 eBPF passes exact | `FAULT_BAD_HASH=13`, prior active hash preserved | `223 -> 150 -> 65` cyc (**3.43x**) | **`327`** (live 4->8 telemetry) |

### 4.2 Root-Cause Bug Fixes Discovered During Pod Bring-Up
1. **Pre-existing SMC byte-queue double-execution bug (`rtl/core/mosaic_core.sv`):** `u_cvm_fetch` flushes its byte queue on any `smc_inv_valid_i`, ignoring `smc_inv_addr_i`. Previously, `mosaic_core.sv` drove `u_cvm_fetch.smc_inv_valid_i` with unfiltered `coh_wr_valid_q || ext_write_valid`, causing data-page guest stores (`dbt_tso_st64`) to flush `u_cvm_fetch` mid-parse while `u_cvm_fe` was un-flushed, re-executing the in-flight instruction twice (`x14=4120` instead of `3708`). Wiring `u_cvm_fetch.smc_inv_valid_i` to PPN-filtered `cvm_uoc_coh_inv_c` (covering `cvm_win_phys_page_hi_w` and active `cvm_pa_q[55:12]`) eliminated the hazard cleanly on both W4 Pod and W8 Pod.
2. **Exact fused-run FSM encoding (`rtl/core/mosaic_fused_dualcore.sv`):** Used exact `DCLS_FS_FUSED_RUN_C = 7'b0011_110` for FUSED authority & mode-switch uncommitted-load drain gating.
3. **`MOSAIC_CORE_HAS_POD_DONOR` compile-order trap (`rtl/core/mosaic_fused_dualcore.sv`):** Moved `.CORE_TLB_SETS`, `.CORE_TLB_WAYS`, and `.ENABLE_TMA_PMU` outside `` `ifdef MOSAIC_CORE_HAS_POD_DONOR `` so pod builds never silently drop `ENABLE_TMA_PMU=1` to `0`.

### 4.3 Mandatory Regressions

| Regression Suite | Target | Result | Key Metrics |
| :--- | :--- | :---: | :--- |
| `tb_w22_core_fullstack` | `w4_chimera_mpu_top` (`W4_STD_PROD`) | **PASS** | **95 PASS, 0 FAIL** |
| `tb_w26_pod_recovery` | `w8_pod_top` (`LQ=32` recovery SKU) | **PASS** | `hole fused` PASS (`interior=1, 00780001`); `hole dual` PASS (`RING hart=0/1 recoveries=1`) |
| `scripts/run_w26_pod_dirty_origin.py` | `w4`, `w8`, `w8-cl` | **PASS (`rc=0`)** | 48/48 origin cases, 384/384 writes, 0 drops, 18/18 transitions, 195/195 dirty-line checks |

---

## 5. Deliverable 3 (`[P1-PMU-01]`) Proof Summary

### 5.1 Orthogonal 24-Counter Layout (`tma_diag_pmu_flat_o[767:0]`)

| Group | Indices | Counters (`tma_diag_ctr_q[idx]`) |
| :--- | :---: | :--- |
| **A: Effective Request Blocked** | `0..5` | `[0]` `eff_blk_rob_cyc`, `[1]` `eff_blk_sq_cyc`, `[2]` `eff_blk_st_fifo_cyc`, `[3]` `eff_blk_lq_cyc`, `[4]` `eff_blk_mshr_cyc`, `[5]` `eff_blk_dispq_cyc` |
| **B: Physical Queue Full** | `6..11` | `[6]` `phys_rob_full_cyc`, `[7]` `phys_sq_full_cyc`, `[8]` `phys_st_fifo_full_cyc`, `[9]` `phys_lq_full_cyc`, `[10]` `phys_mshr_bank_full_cyc`, `[11]` `phys_mshr_all_full_cyc` |
| **C: Commit / Retire Head Blocked** | `12..14` | `[12]` `cmt_blk_store_drain_cyc`, `[13]` `cmt_blk_load_miss_cyc`, `[14]` `cmt_blk_other_cyc` (strictly mutually exclusive partition) |
| **D: Redirects / Frontend / Guest Feed** | `15..23` | `[15]` `redir_cond_br_cnt`, `[16]` `redir_indir_jalr_cnt`, `[17]` `redir_ret_ras_cnt`, `[18]` `redir_jal_call_cnt`, `[19]` `btb_miss_cnt`, `[20]` `ras_overflow_cnt`, `[21]` `ftq_empty_cyc`, `[22]` `cvm_feed_starve_cyc`, `[23]` `br_rec_fire_cnt` |

Legacy `tma_pmu_flat_o` (`tma_ctr_q[0..27]`) is 100% preserved and backward compatible.

### 5.2 Five Canonical W4 Workloads (`tb_w27_271b_pmu_window`, `dmem_latency=18`) — **22/22 PASS**

Exact `mcycle`-edge timed windows extracted via `sim/tb/mosaic_timed_window.hpp`. Zero cycle or signature regression versus frozen `c3fc7be5`:

| Workload | Timed Cycles (vs `c3fc7be5`) | Timed Instret | Spike 4-Word Sig | Legacy `sq_full` vs `br_rec` | Ortho `phys_sq` / `eff_sq` | Ortho `phys_stf` / `eff_stf` | Legacy `mshr_full` vs Ortho `phys_mshr_b` / `eff_mshr` | Commit Head Blk (`st` / `ld` / `oth`) | Redirects (`br` / `jalr` / `ret` / `jal`) | `btb_miss` / `ras_ovf` / `ftq_empty` |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| `coremark_perf_rva23` | **132,756** (`+0`) | 307,435 | PASS | `2,483` / `1,677` | `809` / `637` | `0` / `0` | `551` vs `0` / `0` | `738` / `13,682` / `14,497` | `1,460` / `221` / `0` / `1` | `499` / `26` / `19,913` |
| `dhrystone_rva23` | **46,411** (`+0`) | 109,820 | PASS | `5,990` / `224` | `5,957` / `5,360` | `0` / `0` | `2,341` vs `0` / `0` | `4,541` / `1,941` / `7,587` | `205` / `19` / `0` / `0` | `133` / `0` / `9,461` |
| `ilp4_matvec_rva23` | **15,068** (`+0`) | 46,706 | PASS | **`145` == `145`** | **`0` / `0`** | `0` / `0` | `0` vs `0` / `0` | `0` / `4` / `2,985` | `144` / `1` / `0` / `0` | `0` / `0` / `774` |
| `fp_vec_bench_rv64gcv` | **23,320** (`+0`) | 23,122 | PASS | **`189` == `189`** | **`0` / `0`** | `0` / `0` | `0` vs `0` / `0` | `0` / `123` / `14,953` | `184` / `5` / `0` / `0` | `10` / `0` / `3,743` |
| `general_stress_rv64gcv` | **268,129** (`+0`) | 299,328 | PASS | `92,600` / `3,464` | **`89,176`** / `85,013` | **`75,736`** / `75,692` | `3,556` vs **`5,830` / `684`** | `83,242` / `25,804` / `60,800` | `1,555` / `1,555` / `354` / `0` | `1,945` / `257` / `61,817` |

**Astra Confound Closure Proof:**
- On `ilp4_matvec_rva23` and `fp_vec_bench_rv64gcv`, legacy `sq_full_cyc` (`145` and `189`) was **100% branch-recovery `!sq_alloc_ready` bleed** (`leg_sq == br_rec`, while `phys_sq == 0` and `eff_sq == 0`).
- On `coremark_perf_rva23` and `dhrystone_rva23`, legacy `mshr_full_cyc` (`551` and `2,341`) was **100% L1D port-busy contention**, with `phys_mshr_bank_full_cyc == 0` and `eff_blk_mshr_cyc == 0`.
- On `general_stress_rv64gcv`, genuine SQ/ST_FIFO drain pressure (`phys_sq=89,176`, `phys_stf=75,736`, `cmt_st=83,242`) and real per-bank MSHR saturation (`phys_mshr_bank=5,830`, `eff_mshr=684`, `phys_mshr_all=0`) are cleanly separated from redirect and port-busy artifacts.
- Exact L1 slot conservation (`total_slots == alloc_slots + flush_slots + fe_bound_slots + be_bound_slots`) and `eff_blk_* <= phys_*_full` hold identically on all 5 workloads.

---

## 6. Final Quality, Lint, Synthesis & Hygiene Gates

| Gate | Scope | Result |
| :--- | :--- | :---: |
| **R01 Oracle Check** (`tools/chimera/isa_oracles.py --check-r01`) | 14 Chimera RTL files | **PASS (`R01 == 0`)** |
| **Docs & Whitespace Check** (`tools/check_docs.py`) | Plan graph, 330 links, git whitespace | **PASS (`git_whitespace: PASS`)** |
| **Verilator `-Wall` Lint** | 9 targets: `w4_chimera_mpu_top` (VM=1/0), `w4_pod_top` (VM=1/0), `w8_pod_top` (VM=1), `w4_chimera_mpu_axi4_top`, `w4_cluster_top`, `w2_chimera_mcu_top`, `cl_mosaicrv` (AWS F2 `CL_PROFILE_ID=2`) | **9 / 9 PASS (0 warnings)** |
| **Yosys `read_slang` Gate** (`--std 1800-2017 -DSYNTHESIS`) | `w4_chimera_mpu_top` (VM=1,PMU=1), `w4_pod_top` (VM=1,PMU=1), `w8_pod_top` (VM=1,PMU=1) | **3 / 3 PASS (`0 $dlatch / $div / $mod`)** |
| **File Isolation Gate** (`git diff --stat`) | Strictly inside Track 27.1B allowed files | **PASS** |

---

## 7. Reproducible Commands

```bash
# 1. Hygiene & Docs
python3 -B tools/chimera/isa_oracles.py --check-r01
python3 -B tools/check_docs.py

# 2. Formal SBY (Deliverable 1)
sby -f -d build/w27_271b_sby/ctrl_handshake formal/w27_271b_ctrl_handshake.sby

# 3. Verilator TBs (Deliverables 1, 2, 3)
#   - sim/tb/tb_w27_271b_ctrl_handshake.cpp (VM=1 and -DVM_FETCH_DISABLED)
#   - sim/tb/tb_w27_271b_pod_pack.cpp (w4_pod_top and w8_pod_top with ENABLE_CHIMERA_VM_FETCH=1 ENABLE_TMA_PMU=1)
#   - sim/tb/tb_w27_271b_pmu_window.cpp (w4_pod_top canonical W4_STD_PROD, 5 workloads, dmem_latency=18)

# 4. Pod Dirty-Origin Regression
python3 -B scripts/run_w26_pod_dirty_origin.py --out build/w27_271b_sim/dirty_origin --jobs 2

# 5. Yosys read_slang 0-$dlatch/$div/$mod Gate
/opt/homebrew/bin/yosys -q -m /Users/flare/mosaic-ref/eda/yosys-slang/build/slang.so -p "
  read_slang --std 1800-2017 --single-unit --libraries-inherit-macros --keep-hierarchy \
    --no-implicit-memories --unroll-limit=65536 -DSYNTHESIS -Y .sv ...;
  hierarchy -check -top <TOP>; proc;
  select -assert-none t:\$dlatch t:\$adlatch t:\$dlatchsr t:\$div t:\$mod t:\$divfloor t:\$modfloor;
"
```
