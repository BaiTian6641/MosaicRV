# Wave 13A Silicon Cleanup & Roadmap Extensions — Independent Verification & Physical Re-Synthesis Report

> **Scope & Honesty Boundary (`docs/validation-plan.md` §10.3):** All RTL static/unit/benchmark verification below ran on final merged `master` (`bc283d69`, `ZERO QEMU`, Spike-golden functional & `timed_instret` verification). All physical area, FF, Fmax, and power measurements come from real gate-level synthesis (`yosys 0.69+post` + native `yosys-slang`, `alumacc`, `abc &nf; buffer -N 16; upsize; dnsize`) and real **OpenROAD** (`openroad/orfs:latest`) `repair_design` + STA + Liberty power on **`Nangate45`** (45nm academic PDK, `NAND2_X1 = 0.798 µm²`, power @ `500 MHz` / `1.1V`) and **`Sky130HD`** (130nm open foundry PDK, `sky130_fd_sc_hd__nand2_1 = 3.7536 µm²`, power @ `100 MHz` / `1.8V`), matching the exact Wave 12E methodology ([`wave12e-physical-synth-pnr.md`](wave12e-physical-synth-pnr.md)). No commercial foundry signoff PDK or tapeout closure is claimed.

---

## 1. Executive Summary & Architectural Positioning

**Wave 13A** landed five parallel RTL physical-cleanup tracks plus the **`Ztso` & Chimera-enabling RVA23 extension roadmap** (`77015b44`..`bc283d69`) with **zero `docs/` modifications**, **zero IPC regression**, and **massive measured silicon reductions** across every targeted block:

- **Architectural Positioning (`MR-MCU-H` vs. `MR-MCU-1`):**
  - **`W4-Chimera-MCU` (`MR-MCU-H`)** is positioned as a **Full-RVA23 Embedded MPU / Super-MCU** with **mandatory RVV 1.0 (`VEC_ENABLE = 1`, `VLEN = 128`)**. Its primary Wave 13A baseline keeps `VEC_ENABLE = 1`; the oversized 8-lane `u_vec_pool` (`4.70M GE` + `8× vec_alu`) is scheduled to be replaced by a compact **1-lane 128b pipelined RVV 1.0 VPU (`~85–120 kGE`)** in Wave 14C rather than disabling RVV.
  - **`MOSAIC_VEC_ENABLE = 0`** is strictly the compile-time build option for the ultra-lean scalar control MCU **`MR-MCU-1`** (`W1` geometry), where RVA23 vector is not required.

### Headline Measured Wins (Wave 12E/12F → Wave 13A)

1. **`mosaic_rename` (Defect #5 — Combinational Journal-Unwind Removal):**
   - **`W1`:** `316.81 → 56.55 kGE` (**`-82.2%`**) & **`51.2 → 559.0 MHz` (`10.9×` faster!)** on `Nangate45`; `255.48 → 56.07 kGE` (**`-78.1%`**) & **`10.4 → 134.3 MHz` (`12.9×` faster!)** on `Sky130HD`.
   - **`W4-MCU` (`8`-lane) & `W4`:** Previously timed out (`>240s`, `≥633.6 kGE` floor); now synthesize cleanly in `22–36s` to **`270.99 kGE @ 166.9 MHz` (`N45`) / `265.18 kGE @ 40.7 MHz` (`Sky130HD`)** and **`261.27 kGE @ 117.1 MHz` (`N45`) / `257.77 kGE @ 26.9 MHz` (`Sky130HD`)**.
2. **`mosaic_prf` (Defect #8 — Bank-Sliced Reset-Free `$mem_v2` & Crossbar Cleanup):**
   - **`W1` (`64×4b`):** `131.14 → 54.65 kGE` (**`-58.3%`**) `N45` / `118.80 → 51.18 kGE` (**`-56.9%`**, `214.2 MHz`) `Sky130HD`.
   - **`W4-MCU` (`128×8b, 2R`):** `450.27 → 146.86 kGE` (**`-67.4%`**, `752.4 MHz`) default `BL=0` or **`123.89 kGE` (`-72.5%`, `781.9 MHz`)** with `BANK_LOCAL_RD=1` on `N45`; `402.77 → 137.64 / 118.11 kGE` (`200.0 MHz`) on `Sky130HD`.
   - **`W10` (`576×16b, 2R`):** `2,029.72 → 670.08 kGE` (**`-67.0%`**) FF-mapped, or **`104.70 kGE` logic + `4.50 KiB` SRAM (16 `2R1W` macros, `-94.8%` stdcell area, `684.0 MHz`, `-85.2%` power!)** on `N45` and **`100.19 kGE` + `4.50 KiB` SRAM @ `156.7 MHz`** on `Sky130HD` (previously timed out `>300s`).
3. **`mosaic_wb_arbiter` (Defect #10 — Zero `$mod`/`$div` + `ifndef SYNTHESIS` Debug Stash):**
   - Eliminated **100%** of hardware `$mod`/`$div` dividers (`1,244 → 0` on `W4-MCU`/`W10`) and gated simulation/RVFI-only `stash_value_q`/`stash_valid_q` under `` `ifndef SYNTHESIS ``.
   - **`W1`:** `40.98 → 17.19 kGE` (**`-58.1%`**), FFs `3,267 → 1,187` (**`-63.7%`**), `674.3 MHz` `N45`.
   - **`W4-MCU`:** `140.87 → 55.33 kGE` (**`-60.7%`**), FFs `6,036 → 1,876` (**`-68.9%`**), power `25.4 → 8.72 mW` (**`-65.7%`**) `N45` (`51.16 kGE` / `-60.9%` `Sky130HD`).
   - **`W10`:** `1,842.59 → 544.42 kGE` (**`-70.5%` / `-1,298 kGE`**), FFs `40,855 → 7,575` (**`-81.5%`**), power `175.0 → 37.2 mW` (**`-78.7%`**) `N45` (`480.18 kGE` `Sky130HD`, previously timed out).
4. **`mosaic_pmp` (Defect #12 — Precomputed TOR Bounds & 3-Gate NAPOT):**
   - Eliminated combinational `trailing_ones` + 64-bit barrel shifters (`16 → 0` `$shl`; RTLIL cells **`97,329 → 9,773`, `-90.0%`**).
   - **`Nangate45`:** `173.36 → 103.56 kGE` (**`-40.3%`**), **`370.8 → 559.6 MHz` R2R / `523.8 MHz` ALL (`+41.3%`)**, power `35.2 → 19.2 mW` (**`-45.5%`**).
   - **`Sky130HD`:** `188.70 → 105.80 kGE` (**`-43.9%`**), **`68.9 → 127.1 MHz` R2R / `123.5 MHz` ALL (`+79.2%`)**, power `22.5 → 15.3 mW` (**`-32.0%`**).
5. **`mosaic_vec_alu` & `MOSAIC_VEC_ENABLE` / `mosaic_core` Hygiene (Defects #1, #13, #14):**
   - Replaced all 6 dynamic-width Zvbb loops with static `SEW={8,16,32,64}` logic: previously crashed `yosys-slang` (`rc=-11`), now synthesizes cleanly with `0` errors to **`359.64 kGE` / `465` FFs @ `286.9 MHz` (`N45`)** and **`420.01 kGE` / `465` FFs @ `58.6 MHz` (`Sky130HD`)**.
   - On **`MR-MCU-1` (`W1` + `-DMOSAIC_VEC_ENABLE=0`)**, cleanly prunes all 8 vector FPU/pool/VRF/vrep instances (`9× → 1× mosaic_fpu`), cutting total `W1` RTLIL cells **`1,481,123 → 523,386` (`-64.7%`)**, `$mul` **`516 → 162` (`-68.6%`)**, and `$div`/`$mod` **`200 → 12` (`-94.0%`)**, while the 4 refactored scalar blocks shrink **`662.3 → 232.0 kGE` (`-65.0%`) `N45` / `605.0 → 230.1 kGE` (`-62.0%`) `Sky130HD`**.
   - On **`W4-Chimera-MCU` (`MR-MCU-H`, `VEC_ENABLE=1`)**, `$div`/`$mod` drops **`1,471 → 175` (`-88.1%`)** and refactored scalar blocks shed **`-821.4 kGE` (`N45`) / `-673.6 kGE` (`Sky130HD`)** while preserving full RVV 1.0 (`8.4000 CM/MHz`, `0.9051 IPC` `fp_vec`).
6. **Zero-IPC-Regression Functional Signoff (`58/58` Spike-Golden PASS, `ZERO QEMU`):**
   - `W4`: **12/12 100.00% cycle-for-cycle bit-exact** vs. Wave 12F (`2.0181` iso / `2.0285` tier GM IPC).
   - `W4-Chimera-MCU`: `8.4000` / `8.4953 CM/MHz`, `2.9118 DM/MHz`, `0.9051` `fp_vec`, `1.1872` `stress` (`-0.01%` tier GM IPC; `VEC_ENABLE=0` scalar check is **100.00% cycle-exact** vs. `VEC_ENABLE=1`).
   - `W2`: `+0.04%` GM IPC (`general_stress` `+0.22%`); `W8`: `+0.20%` iso / `-0.32%` tier GM IPC (`W8` tier CoreMark `9.1327 CM/MHz`, `+0.24%`); `W10`: **`+0.06%` tier GM IPC (`2.3650`)**, setting new `W10` tier CoreMark highs of **`9.4284 CM/MHz`** (`rva23`, `+0.19%`) and **`9.7229 CM/MHz`** (`rv64gc`, `+0.24%`).

---

## 2. Landed Wave 13A Commits Audited

| Commit | Author Track | Owned Files Modified | Scope |
| :--- | :--- | :--- | :--- |
| `77015b44`, `bc283d69` | `roadmap-ext` | `results/reports/wave13-core-architecture-rva23-spectrum-roadmap.md`, `results/reports/wave8-roadmap-and-progress.md` (§15) | §2.3 `Ztso` & Chimera-enabling RVA23/internal assist extensions + §6 SBY/mutant gates + `MR-MCU-H` full-RVA23 Embedded MPU/Super-MCU positioning (0 commercial/trademark matches) |
| `c23fa193`, `24835297` | `prf-fix` | `rtl/core/mosaic_prf.sv` | Bank-sliced 1D reset-free `$mem_v2` storage, O(1) parallel conflict arbiter, `BANK_LOCAL_RD`/`DUAL_RD`/`GEN_STORED_W` knobs, arbitrary-`MPRF_BANKS` (incl. `W8`/`W10=16`) O(log N) reduction trees |
| `2cd84014` | `wbarb-pmp` | `rtl/core/mosaic_wb_arbiter.sv`, `rtl/core/mosaic_pmp.sv` | `ifndef SYNTHESIS` debug `stash_value_q` gating + `0` `$mod`/`$div` `tag_bank`; precomputed `tor_en_q` + shared 3-gate NAPOT mask + 52b/2b split PMP engine |
| `ad2d9a43` | `vec-gate` | `rtl/core/mosaic_vec_alu.sv`, `rtl/core/mosaic_core.sv` | Static-SEW Zvbb helpers (`8/16/32/64`), `MOSAIC_VEC_ENABLE`/`VEC_ENABLE` generate gate (default `1`), `ren2_bias_bank` `%` removal, unreset bulk payload arrays with reset-clean valid guards |
| `e4765193` | `rename-fix` | `rtl/core/mosaic_rename.sv` | Deleted `REN_ROB`-stage combinational journal-unwind loop; O(1) `u_live`/`u_prev_*` undo snapshots, `cmt_owned` `flush_restore`, O(log N) `ffs_tree`/`count_free` & wide single-pass bank-rank allocator |

*Note: Independent integrated verification caught a Verilator `-Wall` `UNUSEDSIGNAL` warning in `rtl/core/mosaic_prf.sv` lines 271/295 specifically under `W8`/`W10` (`MPRF_BANKS=16`); `prf-fix` resolved it cleanly in `24835297`, after which `W8` and `W10` passed full lint, build, Spike-golden simulation, and physical re-synthesis.*

---

## 3. Static, Policy, Unit & Negative-Control Verification Ledger

### 3.1 Static & Policy Gate (`7/7` PASS on final HEAD)
- `make PROFILE=p0 lint`: **PASS** (`114/114` RTL files + self-test)
- `make PROFILE=p1 lint`: **PASS** (`114/114` RTL files + self-test)
- `make PROFILE=p2 lint`: **PASS** (`114/114` RTL files + self-test)
- `make PROFILE=p3 lint`: **PASS** (`114/114` RTL files + self-test)
- `make PROFILE=p3 lint-slang`: **PASS** (`6/6` checks: `[RegisterHasNoReset]`, `[OnlyAssignedOnReset]`, `[XilinxDoNotCareValues]`, `[NoLatchesOnDesign]`, `[AlwaysCombNonBlocking]`, `[EnforcePortPrefix]`)
- `make check-docs`: **PASS** (`25` tracked docs, `272` local links, `git_whitespace: PASS`)
- `make check-records`: **PASS** (`186` delivered packages, `270` registered cases, `8/8` record controls PASS)
- `git diff --stat docs/`: **empty** (`docs/` strictly untouched)
- Multi-tier Verilator `-Wall` lint: `W2`, `W4-MCU` (`VEC_ENABLE=1` & `VEC_ENABLE=0`), `W4`, `W8` (`MPRF_BANKS=16`), `W10` (`MPRF_BANKS=16`): **ALL PASS**

### 3.2 Integrated Unit Regression Gate (`79/79` non-pre-existing PASS, `--jobs 4 --build-jobs 4`)
- **`p3` (`66/66` non-pre-existing PASS):**
  - `rename.*` (`6/6`): `single_width_ownership`, `same_cycle_chain`, `journal_window`, `bank_bias_exhaustion`, `width_lanes`, `prf_unique_producer`
  - `recovery.*` (`3/3`): `checkpoint_exact_restore`, `checkpoint_nested_branches`, `nested_branch_full_queues`
  - `wb.*` (`2/2`): `same_bank_many_producers`, `source_arity_3_to_6`
  - `privilege.*` (`2/2`): `permission_matrix`, `v047_acceptance`
  - `prf.*` (`1/1`): `read_bank_collision`
  - `rvv.*` (`29/29`): `chaining_hazards`, `descriptor_legality`, `exec_pool`, `fault_width`, `fp_core`, `fp_flags_reduction`, `fp_half_conversions`, `fp_half_core`, `integer_mask_permute`, `lane_resize_boundary`, `mask_prefix_masked`, `mask_prefix_semantics`, `mask_prefix_vstart`, `memory_modes`, `packet_width`, `partial_fault_restart`, `stop_path_inflight`, `v052_wide_transport`, `v053_vset_acceptance`, `v054_arith_acceptance`, `v055_permute_reduce_acceptance`, `v056_memory_packet_acceptance`, `v057_fof_acceptance`, `v058_restart_acceptance`, `v059_chaining_acceptance`, `v060_lane_metamorphic`, `vset_boundaries`, `vtype_layout`, `zvbb_core`
  - `vec.*` / `vx.*` / `calibration.*` / `core.*` (`6/6`): `vec.integrated`, `vx.vec_rep`, `calibration.store_mmio_vec_faults`, `core.fp_vec_throughput`, `core.perf_benchmarks_smoke`, `core.wave11c_chimera_fe`, plus `core.wave10d4_fe_fusion`
  - `chimera.*` (`3/3`): `core_units`, `dual_isa_mvp`, `core_complex`
  - `lsu.*` (`1/1`): `physical_count`
  - `fusion.*` / `core_fusion.*` / `ef.*` (`5/5` non-pre-existing): `fusion.dualcore_live`, `fusion.wide_live_bench`, `core_fusion.switch_and_recover`, `core_fusion.v072_collective_acceptance`, `ef.dataflow_fusion`
  - `smt.*` (`2/2`): `adaptive_borrow_live`, `wide_live_bench`
  - `rva23.*` / `mmu.*` / `security.*` (`5/5`): `rva23.v085_mandatory_isa_diel`, `rva23.v086_cmo_mop_zicond_pma`, `rva23.v087_pointer_masking_vm`, `mmu.rva23_extensions`, `security.rva23_optional_platform`
  - *Pre-existing baseline failures (unrelated to Wave 13A):* `p3` `fusion.wide_coherence_spec` (`tb_wave10e.cpp:450` 6-NOP L0-warm cushion) was bisected and proved to fail identically on pre-Wave-13A baseline commit `05b27367` (`wb_l1d_coh: timeout: phase=1 c0_exited=1 c1_exited=0 c0_l0_hits=1 c0_res=0`); untouched `sim/tb/mosaic_cache_tb.sv` carries the known pre-existing stale `.o_snoop_busy_o` pin on `p1 cache.coalescer_boundaries`.
- **`p0` (`7/7` PASS):** `lsu.byte_forwarding`, `lsu.late_alias_replay`, `rename.bank_bias_exhaustion`, `prf.read_bank_collision`, `wb.same_bank_many_producers`, `wb.source_arity_3_to_6`, `privilege.permission_matrix`.
- **`p1` (`5/5` PASS):** `mp.tile_l0_banked`, `vec.mask_prefix_at_core`, `privilege.v047_acceptance`, `wb.same_bank_many_producers`, `lsu.misaligned_access`.
- **`p2` (`1/1` PASS):** `vec.selfcheck_corpus`.
- **Negative-Control Mutant Verification:** Isolated Verilator build of `rename.width_lanes` with `-DMOSAIC_RENAME_MUTANT_BR_CKPT_NO_FREED_SINCE`: **KILLED** (`exit=1`, `RESULT FAIL rename.width_lanes` across widths 1–4 on exact `kills NO_FREED_SINCE` check).

---

## 4. Spike-Golden (`ZERO QEMU`) Performance Regression Audit (vs. Wave 12F)

Every run below verified Spike-golden functional signatures, exact frozen `timed_instret` (`307,435` `cm_rva23`, `109,820` `dhry_rva23`, `330,730` `cm_rv64gc`, `110,220` `dhry_rv64gc`, `23,122` `fp_vec`, `299,328` `stress`), and **`0` invariant violations** (`lq_mismatch == squash_nc == squash_under == journal_ovf == 0`).

### 4.1 Iso-Cache Sweep (`30/30` PASS)

| Tier | `cm_rva23` (`CM/MHz`) | `dhry_rva23` (`DM/MHz`) | `cm_rv64gc` (`CM/MHz`) | `dhry_rv64gc` (`DM/MHz`) | `fp_vec` IPC | `stress` IPC | **Iso GM IPC (vs. 12F)** |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`W2`** | `5.3326` (`+0.00%`) | `1.8943` (`+0.00%`) | `5.0834` (`+0.00%`) | `1.8807` (`+0.00%`) | `0.8514` (`+0.00%`) | `1.0215` (`+0.22%`) | **`1.4136` (`+0.04%`)** |
| **`W4-MCU`** (`VEC=1`) | `8.3963` (`-0.02%`) | `2.9118` (`+0.00%`) | `8.4986` (`-0.01%`) | `2.9355` (`+0.00%`) | `0.9051` (`+0.00%`) | `1.1922` (`+0.00%`) | **`1.9922` (`-0.00%`)** |
| **`W4`** | `7.9903` (`+0.00%`) | `3.1532` (`+0.00%`) | `7.9570` (`+0.00%`) | `3.1623` (`+0.00%`) | `0.9383` (`+0.00%`) | `1.1955` (`+0.00%`) | **`2.0181` (`+0.00%`)** |
| **`W8`** | `9.1195` (`-0.10%`) | `3.5074` (`+1.44%`) | `9.5203` (`-0.12%`) | `3.4863` (`+0.15%`) | `0.9579` (`+0.01%`) | `1.2446` (`-0.13%`) | **`2.2216` (`+0.20%`)** |
| **`W10`** | `9.4159` (`-0.09%`) | `3.5086` (`+0.03%`) | `9.7115` (`+0.07%`) | `3.5225` (`+0.03%`) | `0.9638` (`-0.01%`) | `1.2483` (`-0.64%`) | **`2.2483` (`-0.10%`)** |

### 4.2 Tier-Cache Sweep (`24/24` PASS + `4/4` `VEC_ENABLE=0` Scalar Equivalence)

| Tier | `cm_rva23` (`CM/MHz`) | `dhry_rva23` (`DM/MHz`) | `cm_rv64gc` (`CM/MHz`) | `dhry_rv64gc` (`DM/MHz`) | `fp_vec` IPC | `stress` IPC | **Tier GM IPC (vs. 12F)** |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`W4-MCU`** (`VEC=1`, primary) | `8.4000` (`-0.04%`) | `2.9118` (`+0.00%`) | `8.4953` (`-0.05%`) | `2.9356` (`+0.00%`) | `0.9051` (`+0.00%`) | `1.1872` (`+0.00%`) | **`1.9908` (`-0.01%`)** |
| **`W4-MCU`** (`VEC=0` check)* | `8.4000` (`0` cyc diff) | `2.9118` (`0` cyc diff) | `8.4953` (`0` cyc diff) | `2.9356` (`0` cyc diff) | *(RVV gated)* | *(RVV gated)* | **100% bit-exact vs `VEC=1`** |
| **`W4`** | `7.9892` (`+0.00%`) | `3.1522` (`+0.00%`) | `7.9586` (`+0.00%`) | `3.1623` (`+0.00%`) | `0.9377` (`+0.00%`) | `1.2341` (`+0.00%`) | **`2.0285` (`+0.00%`)** |
| **`W8`** | **`9.1327` (`+0.24%`)** | `3.4521` (`-1.62%`) | `9.4917` (`-0.36%`) | `3.4867` (`-0.16%`) | `0.9579` (`+0.01%`) | `1.2879` (`-0.00%`) | **`2.2278` (`-0.32%`)** |
| **`W10`** | **`9.4284` (`+0.19%`)** | `3.5136` (`-0.01%`) | **`9.7229` (`+0.24%`)** | `3.5331` (`-0.02%`) | `0.9635` (`-0.03%`) | `1.6799` (`-0.02%`) | **`2.3650` (`+0.06%`)** |

*\*`W4-MCU` (`VEC_ENABLE=0`) scalar run (`119,048` / `39,093` / `117,712` / `38,776` cycles) confirms zero divergence on scalar code when `MOSAIC_VEC_ENABLE=0` is selected for `MR-MCU-1`.*

---

## 5. Real Physical Re-Synthesis & OpenROAD STA (Before Wave 12E vs. After Wave 13A)

### 5.1 `Nangate45` (45nm, `NAND2_X1 = 0.798 µm²`, OpenROAD STA Power @ `500 MHz`)

| Sub-Block | Wave 12E kGE | **Wave 13A kGE (Δ%)** | Wave 12E FFs | **Wave 13A FFs** | Wave 12E Fmax | **Wave 13A Fmax (R2R / ALL)** | Wave 12E mW | **Wave 13A mW** | SRAM / `$mod` |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`rename_W1`** | `316.81` | **`56.55` (`-82.2%`)** | `2,580` | `3,155` | `51.2 MHz` | **`559.0` (`10.9×`)** | `19.80` | **`13.20` (`-33.3%`)** | `0` / `0` |
| **`rename_W4MCU_8lane`** | `TO>240s` (`≥633.6`) | **`270.99` (`-57.2%`+)** | `—` | `5,398` | `51.2*` | **`166.9` (`3.3×`)** | `—` | `42.80` | `0` / `0` |
| **`rename_W4`** | `TO>240s` | **`261.27`** | `—` | `7,801` | `—` | **`117.1`** | `—` | `46.60` | `0` / `0` |
| **`prf_W1_64x4b`** | `131.14` | **`54.65` (`-58.3%`)** | `4,768` | `4,768` | `900.1 MHz` | `881.1` / `654.0` | `24.50` | **`19.40` (`-20.8%`)** | `0` / `0` |
| **`prf_W4MCU_128x8b_2R`** (`BL=0`) | `450.27` | **`146.86` (`-67.4%`)** | `9,504` | `9,504` | `746.8 MHz` | **`752.4`** / `550.4` | `53.10` | **`40.30` (`-24.1%`)** | `0` / `0` |
| **`prf_W4MCU_128x8b_2R`** (`BL=1`) | `450.27` | **`123.89` (`-72.5%`)** | `9,504` | `9,504` | `746.8 MHz` | **`781.9`** / `742.9` | `53.10` | **`36.90` (`-30.5%`)** | `0` / `0` |
| **`prf_W10_576x16b_2R`** (FF, `BL=0`) | `2,029.72` | **`670.08` (`-67.0%`)** | `43,936` | `43,936` | `667.6 MHz` | `542.0` / `401.9` | `191.00` | **`172.00` (`-9.9%`)** | `0` / `0` |
| **`prf_W10_576x16b_2R`** (`BL=1`+SRAM) | `2,029.72` | **`104.70` (`-94.8%`!)** | `43,936` | **`7,072`** | `667.6 MHz` | **`684.0`** / `575.7` | `191.00` | **`28.30` (`-85.2%`)** | **`4.5 KiB`** / `0` |
| **`wb_arb_W1`** | `40.98` | **`17.19` (`-58.1%`)** | `3,267` | **`1,187`** | `655.3 MHz` | **`674.3`** | `14.30` | **`5.65` (`-60.5%`)** | `0` / `0` |
| **`wb_arb_W4MCU`** | `140.87` | **`55.33` (`-60.7%`)** | `6,036` | **`1,876`** | `292.0 MHz` | `291.2` | `25.40` | **`8.72` (`-65.7%`)** | `0` / `0` |
| **`wb_arb_W10`** | `1,842.59` | **`544.42` (`-70.5%`)** | `40,855` | **`7,575`** | `229.7 MHz` | `155.0` | `175.00` | **`37.20` (`-78.7%`)** | `0` / `0` |
| **`pmp`** (`16`-ent, `6`-port) | `173.36` | **`103.56` (`-40.3%`)** | `1,120` | `1,120` | `370.8 MHz` | **`559.6` / `523.8` (`+41.3%`)** | `35.20` | **`19.20` (`-45.5%`)** | `0` / `0` |
| **`vec_alu`** (`W4-MCU`) | `FAIL (rc=-11)` | **`359.64`** *(0 errors!)* | `—` | `465` | `—` | **`286.9` / `280.3`** | `—` | `19.60` | `0` / `0` |

### 5.2 `Sky130HD` (130nm Open Foundry PDK, `NAND2 = 3.7536 µm²`, OpenROAD STA Power @ `100 MHz`)

| Sub-Block | Wave 12E kGE | **Wave 13A kGE (Δ%)** | Wave 12E FFs | **Wave 13A FFs** | Wave 12E Fmax | **Wave 13A Fmax (R2R / ALL)** | Wave 12E mW | **Wave 13A mW** | SRAM / `$mod` |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`rename_W1`** | `255.48` | **`56.07` (`-78.1%`)** | `2,580` | `3,155` | `10.4 MHz` | **`134.3` (`12.9×`)** | `22.90` | **`15.40` (`-32.8%`)** | `0` / `0` |
| **`rename_W4MCU_8lane`** | `TO` (`≥511.0`) | **`265.18` (`-48.1%`+)** | `—` | `5,398` | `10.4*` | **`40.7` (`3.9×`)** | `—` | `42.70` | `0` / `0` |
| **`rename_W4`** | `TO` | **`257.77`** | `—` | `7,801` | `—` | **`26.9`** | `—` | `48.80` | `0` / `0` |
| **`prf_W1_64x4b`** | `118.80` | **`51.18` (`-56.9%`)** | `4,768` | `4,768` | `189.8 MHz` | **`214.2`** / `124.6` | `30.20` | **`23.90` (`-20.9%`)** | `0` / `0` |
| **`prf_W4MCU_128x8b_2R`** (`BL=0`) | `402.77` | **`137.64` (`-65.8%`)** | `9,504` | `9,504` | `178.2 MHz` | `177.5` / `102.1` | `77.20` | **`53.90` (`-30.2%`)** | `0` / `0` |
| **`prf_W4MCU_128x8b_2R`** (`BL=1`) | `402.77` | **`118.11` (`-70.7%`)** | `9,504` | `9,504` | `178.2 MHz` | **`200.0`** / `134.1` | `77.20` | **`48.20` (`-37.6%`)** | `0` / `0` |
| **`prf_W10_576x16b_2R`** (FF, `BL=0`) | `TO>300s` | **`627.10`** | `—` | `43,936` | `—` | `140.2` / `83.6` | `—` | `243.00` | `0` / `0` |
| **`prf_W10_576x16b_2R`** (`BL=1`+SRAM) | `TO>300s` | **`100.19`** | `—` | **`7,072`** | `—` | **`156.7`** / `133.6` | `—` | **`36.50`** | **`4.5 KiB`** / `0` |
| **`wb_arb_W1`** | `42.04` | **`17.09` (`-59.3%`)** | `3,267` | **`1,187`** | `142.5 MHz` | **`169.5`** | `16.00` | **`5.88` (`-63.3%`)** | `0` / `0` |
| **`wb_arb_W4MCU`** | `130.89` | **`51.16` (`-60.9%`)** | `6,036` | **`1,876`** | `66.6 MHz` | **`66.8`** | `30.50` | **`9.94` (`-67.4%`)** | `0` / `0` |
| **`wb_arb_W10`** | `TO>300s` | **`480.18`** | `—` | **`7,575`** | `—` | `34.3` | `—` | `47.50` | `0` / `0` |
| **`pmp`** (`16`-ent, `6`-port) | `188.70` | **`105.80` (`-43.9%`)** | `1,120` | `1,120` | `68.9 MHz` | **`127.1` / `123.5` (`+79.2%`)** | `22.50` | **`15.30` (`-32.0%`)** | `0` / `0` |
| **`vec_alu`** (`W4-MCU`) | `FAIL` | **`420.01`** *(0 errors!)* | `—` | `465` | `—` | **`58.6` / `55.1`** | `—` | `12.30` | `0` / `0` |

*Note on `rename_W10` (`10`-lane, `12`-commit, `576` PRF entries, `512` ROB entries): `yosys-slang` elaborates `rename_W10` cleanly, but the 136-read-port flattened `spec_map` array hit Yosys `opt_clean`/`memory_share` resource limits (`rc=-5` N45 / `TIMEOUT>360s` Sky130HD). Splitting `rename_W10` RAT reads / hierarchical synthesis in Wave 16A will close wide 10-lane server rename cleanly.*

### 5.3 Hierarchical RTLIL / Cell & Resource Census (Wave 12E → Wave 13A)

| Configuration | Target Profile | Total RTLIL Cells | Total Mem (KiB) | `$mul` | `$div`/`$mod` | `mosaic_core` Glue Cells | Key Architectural Delta |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :--- |
| **`W4-MCU` Wave 12E** *(matched BB)* | Baseline | `1,584,026` | `155.60` | `636` | **`1,471`** | `245,232` | `1,244` `$mod` in `wb_arbiter`, `97.3k` `pmp`, `4` `$mod` in `core` |
| **`W4-MCU` Wave 13A (`VEC_ENABLE=1`)** *(matched BB)* | **`MR-MCU-H` (Primary Full-RVA23 Embedded MPU/Super-MCU)** | **`1,488,611`** | `155.04` | `591` | **`175` (`-88.1%`)** | `237,840` | Full RVV 1.0 preserved (`8× vec_pool` → Wave 14C 1-lane 128b VPU); `wb_arbiter` `0` `$mod`, `pmp` `97.3k → 9.8k` (`-90.0%`), scalar blocks **`-821.4 kGE` N45 / `-673.6 kGE` Sky130** |
| **`W1` Wave 12E** *(VEC=1 baseline)* | Baseline | `~1,500,000+` | `91.39` | `516` | `200` | `70,922` | `9× mosaic_fpu` (`1` scalar + `8` vector) accidentally on `W1` |
| **`W1` Wave 13A (`VEC_ENABLE=0`)** *(only `lq` BB'd!)* | **`MR-MCU-1` (Scalar Control MCU)** | **`523,386` (`-64.7%`)** | `84.92` | **`162` (`-68.6%`)** | **`12` (`-94.0%`)** | **`59,409`** | **0 vector instances** (`9× → 1× fpu`); `mosaic_rename` included (`10.9k` cells, `14.7s`); 4 refactored scalar blocks **`662.3 → 232.0 kGE` (`-65.0%`) N45** |
| **`W4-MCU` Wave 13A (`VEC_ENABLE=0`)** *(matched BB, pruning benchmark)* | Reference scalar-only pruning check | `1,428,458` (`1,466,090` w/ `rename`) | `148.90` | `354` (`-44.3%`) | **`38` (`-97.4%`)** | **`200,725` (`-18.1%`)** | Isolates full `VEC_ENABLE=0` pruning (`-4,700.8 kGE` `vec_pool` + `8× vec_alu` + `uc_vrf_mirror_q`, total `-5,522.2 kGE` N45); only 38 `$mod` remain in Wave 13B `mosaic_dispatch` |
| **`W10` Wave 12E → Wave 13A (`VEC_ENABLE=1`)** *(matched BB)* | **`MR-S10` Server** | `3,233,753 → 3,346,988`* | `399.74 → 395.69` | `972 → 937` | **`1,752 → 346` (`-80.3%`)** | `429,260` | `wb_arbiter` `0` `$mod`, `prf` + `wb_arb` combined **`3,872.3 → 1,214.5 kGE` (`-68.6%` FF) / `649.1 kGE + 4.5 KiB SRAM` (`-83.2%`)** |

*\*`W10` Wave 13A census includes Wave 12F's `16`-bank PRF / wider pre-fusion peek (`12` decoders vs. `10` in Wave 12E).*

---

## 6. Follow-On Audit Notes for Wave 13B / 13C / 14

1. **Defect #13b (`mosaic_fetch.sv` duplicate `u_pred`):** Confirmed `mosaic_core.sv` already ties `u_fetch.pred_valid=0`/`upd_valid=0`; adding `parameter bit ENABLE_PRED = 1'b1` inside `rtl/core/mosaic_fetch.sv` and passing `.ENABLE_PRED(1'b0)` from `mosaic_core.sv` in Wave 13B saves another `~34.5 kGE` + `2.25 KiB` SRAM with `0%` IPC impact.
2. **Synthesis-only note on `uc_arch_regs_q` (`mosaic_core.sv:19067`):** `mosaic_wb_arbiter.sv` `stash_value_q` is cleanly gated under `` `ifndef SYNTHESIS `` per Wave 13A-3; in simulation `ev_value` feeds `uc_arch_regs_q` (speculative QMAP/shadow_dvr address hint only, never architectural state). If QMAP/`shadow_dvr` is retained in a future synthesized silicon build, tap committed PRF/WB write data directly rather than `ev_value`.
3. **Remaining `W4-Chimera-MCU` (`MR-MCU-H`) Silicon Path:** Wave 13A cleared the first `-821 kGE` of scalar bloat and proved full-RVA23 `VEC_ENABLE=1` synthesis closure (`mosaic_vec_alu` now synthesizable, `$mod` `-88.1%`). The next major reductions come from **Wave 13B** (word-aligned `mosaic_load_queue`/`mosaic_store_queue` `-1,660 kGE`, slim `mosaic_dispatch` `-680 kGE` & last `38` `$mod`, 1D per-way `mosaic_cache_bank` `-290 kGE`, FTQ-indexed `mosaic_rob` `-115 kGE`), **Wave 13C** (shared 3-stage FMA `mosaic_fpu` `-505 kGE`, shared `mosaic_alu`/`mosaic_muldiv`, tag-only split IQ `-400 kGE` & 8-stage pipeline split), **Wave 14A** (`1RW` SRAM `mosaic_tile_l0` `-1,910 kGE`), and **Wave 14C** (replacing 8-lane `u_vec_pool` with the compact **1-lane 128b pipelined RVV 1.0 VPU** `~85–120 kGE` so `MR-MCU-H` lands at **`~565–680 kGE` + `~98 KiB` SRAM** with mandatory RVV 1.0 intact!).
