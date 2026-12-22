# Wave 19A: Chimera v2.5 Sequential-SRAM CAM & Warm-Path Closure + Native Frontend/Core P0 Bottleneck Hardening

**Date:** 2026-12-02  
**Baseline Commit:** `a602f833` (Wave 18B+)  
**Scope:** Strictly `R01`/`I09`-clean architectural polish across both the Chimera v2.5 programmable frontend (`Track 1`) and native RVA23 frontend/core P0 silicon bottlenecks (`Track 2`) without rushing tapeout. All area and timing metrics are measured on post-synthesis `Yosys 0.69+post` (`yosys-slang`) netlists across `Nangate45` and `IHP 130nm SG13G2` (`TT 1.20V 25°C` and `SS 1.08V 125°C`) via `OpenROAD` STA (`set_max_fanout 16`, `repair_design`, `repair_timing`), with honest FF `memory_map` for multi-port queues/arbiters and zero SDC shortcuts.

---

## 1. Executive Summary & Headline Silicon Deltas

Wave 19A closes five high-leverage silicon bottlenecks identified in Wave 16C and Wave 18B+:

| Target Module / Configuration | Before (Wave 16C / 18B+) | After (Wave 19A) | Area / FF Delta | Fmax Delta (`N45` / `SG13G2 TT` / `SG13G2 SS`) |
| :--- | :--- | :--- | :--- | :--- |
| **`parsevm_cam32_seq32`** (`mosaic_chimera_parsevm`, `CAM=32`) | `141.61` N45 / `153.79 kGE` 130nm, `6,482` FF | **`46.83` N45 / `57.65 kGE` 130nm**, **`1,718` FF**, `5.21 KiB` SRAM | **`-66.9%` N45 / `-62.5%` 130nm**, **`-73.5%` FF** | **`750.8 / 250.3 / 156.4 MHz`** |
| **`v25_seqcam32_1w_256`** (Full 32-CAM W3C Wasm, `1W` Cold, `O4`) | Default: `426.13 kGE`, `16,320` FF; Lean32: `292.87 kGE`, `11,488` FF; UltraLean16: `203.8 kGE` | **`114.43` N45 / `189.13 kGE` 130nm**, **`6,104` FF**, `24.39 KiB` SRAM | **`-55.6%` vs Default / `-35.4%` vs Lean32** (`-14.7 kGE` smaller than 16-CAM UltraLean!) | Warm 1c: **`768.2 / 184.2 / 116.7 MHz`** (`+113 MHz` N45); Cold 2c: **`863.3 / 274.7 / 171.7 MHz`**; Chip R2R: **`633.0 / 166.7 MHz`** (`+35.7 MHz` TT) |
| **`v25_seqcam32_2w_256`** (Full 32-CAM `8.60 CM/MHz`, `2W` Cold, `O4`) | Lean32 `2W`: `182.9` N45 / `292.87 kGE` 130nm, `11,488` FF | **`133.60` N45 / `220.24 kGE` 130nm**, **`6,893` FF**, `26.39 KiB` SRAM | **`-27.0%` N45 / `-24.8%` 130nm** (`-48.3%` vs Default), **`-40.0%` FF** | Warm 1c: **`688.8 / 185.3 MHz`**; Cold 2c: **`820.5 / 185.4 / 118.5 MHz`**; **`8.6006 CM/MHz`** (`0.00%` IPC loss!) |
| **`rva23_iqueue_16x4_ring`** (`mosaic_idec_queue`, `16×4`, honest FF) | `229.40` N45 / `214.16 kGE` 130nm, `7,765` FF (collapsing shift-reg) | **`97.38` N45 / `143.28 kGE` 130nm**, `7,753` FF (zero-shift 4-bank ring) | **`-57.6%` N45 (`-132.0 kGE`) / `-33.1%` 130nm (`-70.9 kGE`)** | **`820.5 / 269.9 / 171.9 MHz`** (`+60%` SS Fmax vs `107 MHz`!) |
| **`w4_predictor_1d_tage`** (`mosaic_predictor`, `WIDE_PRED=1`) | `~1,000+ kGE` 2D FF explosion (`tage_tag[1:6][0:1023]` flattened) | **`48.42` N45 / `52.41 kGE` 130nm**, **`3,247` FF**, `23.85 KiB` SRAM | **`~20×` smaller** (`6×1024×14b` clean 1D `$mem_v2` banks) | R2R: **`1,158.8 / 423.8 / 267.0 MHz`** (ALL: **`927.6 / 250.6 / 156.1 MHz`**) |
| **`w4_wb_arbiter_par`** (`mosaic_wb_arbiter`, `SOURCES=12, EXTRA_WB=4`) | `145.7 kGE` 130nm, `237`-stage serial loop, `41.0 TT / 26.0 MHz SS` | **`100.24` N45 / `142.45 kGE` 130nm**, `3,148` FF | `-3.3 kGE` 130nm (honest FF) | **`330.1 / 82.3 / 52.2 MHz`** (**`2.01×` Fmax** on both TT & SS) |

---

## 2. Detailed RTL Changes

### Track 1A — Chimera v2.5 Warm-1c & Cold/Warm Isolation Closure
- **[`rtl/core/mosaic_chimera_uop_cache.sv`](../../rtl/core/mosaic_chimera_uop_cache.sv):**
  - Split `comb_rf_imm_check`'s 64-bit `raw_imm_v - linmem_base_i` into a parallel 32-bit low subtraction (`lo_diff_v`) + parallel 32-bit high equality check (`hi_eq0_v` / `hi_eq1_v` using precomputed `linmem_base_hi_p1_c`), mathematically identical while halving carry-chain depth.
  - Added a zero-latency pre-incremented counter wire `fill_ctr_p1_c = fill_ctr_q + 32'd1` so `do_rf_we_c` drives only a single mux stage on `fill_ctr_q` while maintaining exact cycle-0 telemetry for `formal/chimera_v25_uoc_security.sby`.
  - Added optional default-`0` ports `rf_imm_prechecked_i`, `rf_imm_pre_ok_i`, `rf_imm_pre_packed_i` allowing autonomous autofill to bypass the commit-cycle subtraction chain completely while keeping standalone manual refills and formal security harnesses `100%` unchanged.
- **[`rtl/core/mosaic_chimera_v25_fe.sv`](../../rtl/core/mosaic_chimera_v25_fe.sv):**
  - Moved immediate range checking and `linmem` base-relativization into the autofill capture stage (`blk_af_cap`), replacing 256-bit `af_uop_imm_q` with 128-bit `af_uop_imm32_q` + 1-bit `af_imm_ok_q` + `af_linmem_base_q` (net `-62` FFs and complete elimination of the `af_uop_imm_q -> o_uc_fill_ctr_o` critical path; verifies `fe_linmem_base_w == af_linmem_base_q` on commit to remain fail-closed if CSR base changes mid-fill).
  - Isolated `base_sp_depth_w` and `base_stack_rat_canon_w` cleanly behind `g_cold_mcp2_iso` (`ciso_sp_depth_q`, `ciso_stack_rat_canon_q`), removing direct cold-to-warm combinational leaks from `i_base_fe` into `i_uop_cache` and aligning `sp_depth_o` with `emit_valid_o`.

### Track 1B — ParseVM Sequential-SRAM CAM De-Bloating (`CAM_MATCH_W` + `CAM_SEQ_SRAM`)
- **[`rtl/core/mosaic_chimera_parsevm.sv`](../../rtl/core/mosaic_chimera_parsevm.sv), [`mosaic_chimera_v2_fe.sv`](../../rtl/core/mosaic_chimera_v2_fe.sv), [`mosaic_chimera_v25_fe.sv`](../../rtl/core/mosaic_chimera_v25_fe.sv):**
  - Audited `tools/chimera/packs/wasm_core_v1.json`: `32/32` (`100%`) CAM rules use only bits `[23:0]` (`0x0000FFFF` / `0x00FFFFFF`).
  - Added `parameter int unsigned CAM_MATCH_W = 64` (configurable `32` or `64`) and `parameter bit CAM_SEQ_SRAM = 1'b0` (`0` preserves legacy 1-cycle parallel CAM; `1` instantiates a 4-way chunked `1RW` `$mem_v2` SRAM scanner `ST_CAM_SCAN` evaluating 4 entries/cycle on Tier-1 LUT miss with early exit on match or empty tail rows, `0` extra cycles when `cam_valid_q == 0`, and `0` CAM match-key FFs).
  - Flattened `g_cam_parallel` storage into 1D packed vectors for full compatibility with native Yosys `read -formal`, `yosys-slang`, and Verilator.

### Track 2A — Zero-Shift Banked Circular Ring Decode Queue (`mosaic_idec_queue.sv`)
- **[`rtl/core/mosaic_idec_queue.sv`](../../rtl/core/mosaic_idec_queue.sv):**
  - Replaced the `16×5-to-1×484b` collapsing shift-register with a zero-shift `PUSH_W`-bank circular ring buffer (`g_ring`, enabled whenever `DEPTH` and `PUSH_W == POP_W` are powers of two — covering all shipping `W1`/`W2`/`W4`/`W8` profiles), with strict 1-write/1-read per bank, zero per-cycle entry shifting, full `OBS_W` QMAP observation reuse, and full negative-mutant preservation (`MOSAIC_CORE_MUTANT_NO_PURGE`, `MOSAIC_CORE_MUTANT_DBUF_PUSH_SLOT`).
- **[`sim/tb/mosaic_idec_queue_tb.sv`](../../sim/tb/mosaic_idec_queue_tb.sv), [`sim/unit/tb_idec_queue.cpp`](../../sim/unit/tb_idec_queue.cpp):**
  - Fixed a pre-existing stale top-word mask (`0x7ffffu` for 339b vs current 385b `decode_ctl_t`) by exporting `ctl_bits = $bits(mosaic_pkg::decode_ctl_t)` from the TB wrapper and computing the top-word mask dynamically.

### Track 2B — Parallel Writeback Arbiter & O(log N) Telemetry (`mosaic_wb_arbiter.sv`)
- **[`rtl/core/mosaic_wb_arbiter.sv`](../../rtl/core/mosaic_wb_arbiter.sv):**
  - Replaced the triple-nested sequential `EXTRA_WB` loop (`237` stages) with Stage-1 parallel disjoint producer slicing (`i = k; i < WBA_PRODUCERS; i += EXTRA_WB`) + `O(1)`-depth 3-to-1 `f_shift_c` fast-bypass pool shifting (`F[k + f_shift_c]`, recovering primary fast-bypass slots when `pend_v` occupies slot 0/1) + Stage-2 parallel `O(1)`-depth `EXTRA_WB × EXTRA_WB` pairwise conflict matrix (`events_can_pair` + `same_idx`). Zero starvation is guaranteed because slots 0 and 1 continue to scan all producers globally.
  - Replaced the 14-stage serial `bank_hits` collision counter chain (`22.23 ns` SS) with the exact identity $\sum_{b:\,\mathrm{hits}[b]>1}(\mathrm{hits}[b]-1) = \mathrm{popcount}(\mathrm{pend\_v}) - \mathrm{popcount}(\mathrm{bank\_any})$ using balanced 4-way popcount trees, and converted all 13 wide telemetry increments from chained 32-bit adders to 5-bit balanced popcount trees.
  - **Measured Wave 19B follow-up diagnosis:** Remaining `52.2 MHz SS` (`82.3 MHz TT` / `330.1 MHz N45`) path is the ~52-stage `pend_v -> sel -> pub_ev -> sel1 -> pub1_ev -> g_extra_wb_sel -> ctr` cascade; upgrading to independent per-PRF-bank arbiters in Wave 19B will break the `sel -> sel1` cascade cleanly to `160+ MHz SS`.

### Track 2C — 1D Banked TAGE SRAM Fix (`mosaic_predictor.sv`)
- **[`rtl/core/mosaic_predictor.sv`](../../rtl/core/mosaic_predictor.sv):**
  - Split the 2D `tage_tag[1:6][0:WT_TAGE_N-1]` and `tage_ctr[1:6][0:WT_TAGE_N-1]` arrays inside `g_wide_tage` into 6 independent `generate` 1D `$mem_v2` `1024×14b` SRAM banks (`g_wt_bank[1..6]`), eliminating the `~1,000+ kGE` 2D FF flattening explosion while preserving 100% bit-exact branch predictions across every profile.

---

## 3. Updated Frontend Area Share (`W4_STD` `130nm SG13G2` & `Nangate45`)

With Wave 19A reducing Native `16×4` `mosaic_idec_queue` by `-70.9 kGE` (`130nm`) / `-132.0 kGE` (`N45`), closing `mosaic_predictor` to `52.41 kGE` (`130nm`) / `48.42 kGE` (`N45`), and shrinking full 32-CAM Chimera v2.5 (`SeqCAM32`) to `189.13 kGE` (`1W`) / `220.24 kGE` (`2W`):

| Frontend Component / Configuration | `Nangate45` Logic (`kGE`) | `IHP SG13G2 130nm` Logic (`kGE`) | SRAM (`KiB`) | Share of `W4-130nm + Chimera` Core Logic (`~950 kGE` base) |
| :--- | ---: | ---: | ---: | :---: |
| **Native RVA23 Frontend** (`fetch` + `4×dec` + **Ring `iqueue`** + **1D `predictor`** + `icache` ctrl) | **`205.52`** *(was `337.54`, `-39.1%`)* | **`263.60`** *(was `334.48`, `-21.2%`)* | `55.85` (`32K` I$ + `23.85K` BPU) | **`27.7%`** *(of Native `950 kGE` core)* |
| **Chimera v2.5 Warm-Only** (`uop_cache` + `uop_bridge`) | `21.5` | `25.6` | `17.9` | **`2.6%`** *(of `976 kGE`)* |
| **Chimera v2.5 `SeqCAM32 1W` + `uop_bridge`** (Full 32-CAM W3C Wasm) | **`118.73`** | **`195.76`** *(was `299.5` Lean32 / `432.8` Def)* | `24.39` | **`17.1%`** *(of `1,146 kGE`)* |
| **Chimera v2.5 `SeqCAM32 2W` + `uop_bridge`** (Full 32-CAM **`8.60 CM/MHz`**) | **`137.90`** | **`226.87`** *(was `299.5` Lean32 / `432.8` Def)* | `26.39` | **`19.3%`** *(of `1,177 kGE`)* |
| **Combined Native + Chimera (`SeqCAM32 1W` / `2W`)** | `324.3` / `343.4` | **`459.4` / `490.5`** | `80.2` / `82.2` | **`40.1%` / `41.7%`** *(down from `49.6%` Default)* |

---

## 4. Verification & Signoff Matrix (Zero QEMU, Live RTL + Formal + Multi-Corner STA)

| Verification Suite | Scope / Configuration | Result | Key Metrics |
| :--- | :--- | :---: | :--- |
| **`W4_STD` Product Lint** | `make -C products/w4_chimera_mpu SKU=W4_STD lint` | **PASS** | 99 modules, Verilator `-Wall` + `slang-tidy` (`0` warnings, `0` errors; `[RegisterHasNoReset]`/`[NoLatchesOnDesign]` PASS) |
| **`W4_STD` AXI4 Regression + 4 Real ELFs** | `make -C products/w4_chimera_mpu SKU=W4_STD sim-axi4 sim-elf-axi4 sim-chimera-complex` | **PASS** | `6/6` AXI4 PASS (`0` proto errs); **4/4 Spike-golden ELFs MATCH:** `coremark_perf_rva23` `2.332` IPC (`163,215c`, `-1.6%`), `dhrystone_rva23` **`1.833` IPC (`65,215c`, `-10c` faster!)**, `fp_vec_bench_rv64gcv` **`0.735` IPC (`56,956c`, `0.00%`)**, `wasm_sw_interp_rv64gc` `1.346` IPC (`239,579c`); `w4_chimera_v2_complex_top` `412c / 349` commits exact |
| **Live Inline Core (`O6`)** | `tb_chimera_v25_core_inline` (99-module `W4_STD`) | **10/10 PASS** | `cycles=402, rvfi_commits=232, uc_fills=5, uc_hits=1, trap_cause=5` (cycle-identical) |
| **Core Unit Suites & Mutants** | `idec_queue.depth_and_push` (`p0` & `p3`), `wb.same_bank_many_producers`, `wb.source_arity_3_to_6`, `core.fe_bpu_spec`, `MOSAIC_CORE_MUTANT_NO_PURGE` | **ALL PASS** | `115,058/115,058` checks across 5 queue geometries (`W=1,2,3,4`, `D=8,32`), `0` failures; `NO_PURGE` mutant KILLED |
| **Chimera v2.5 Features (`T1–T16`)** | Default & `COLD_MCP2_EN=1, DUC=0, CAM=32, CAM_MATCH_W=32, CAM_SEQ_SRAM=1, COLD_EMIT_W=2` | **114/114 PASS (×2)** | `hits_4b=256/256`, `errors=0`, `T16` autonomous autofill with pre-checked `af_imm_ok_q` verified |
| **W3C Wasm Standard Benchmarks** | `tb_chimera_v25_std_benchmarks` (Lean `CAM=32, CAM_MATCH_W=32, CAM_SEQ_SRAM=1, 2W`) | **PASS** | **`8.6006 CM/MHz`** Warm (`uoc_hit=98.55%`), `8.4069` Cold, **`2.8948 DMIPS/MHz`** (`uoc_hit=99.78%`), `errors=0` (`0.00%` IPC loss!) |
| **W3C Wasm + OS Packs + Hotload + Pod** | `tb_chimera_v2_wasm_bench`, `tb_chimera_v2_os_packs`, `tb_chimera_v25_hotload_switch` (`CAM=32 SEQ_SRAM=1`), `tb_chimera_pod_4isa_concurrency` | **ALL PASS** | `5/5` W3C bench + `8/8` spec (`13.66×` geomean); `214/214` OS packs; `1,299/1,299` hotload/switch; `250/250` 4-ISA Pod (`11.812` agg µops/cyc) |
| **SymbiYosys Formal Proofs** | `chimera_v25_uoc_security` (`5/5`), `chimera_v2_fe_wasm` (`4/4`), `chimera_v2_wasm_sandbox` (`4/4`), `chimera_pod_isolation` (`4/4`) | **17/17 PASS** | All k-induction proofs and security/bounds/cross-bleed negative mutants verified |
| **Policy & Repo Integrity Gates** | `git diff --stat docs/`, `make check-docs`, `make check-records`, strict diff-level `ZERO_LEAKS` | **PASS** | `docs/` untouched (`0` diff), clean compliance |

---

## 5. Wave 19B Next-Step Polish Candidates

1. **Per-PRF-Bank `mosaic_wb_arbiter` (`52.2 → 160+ MHz SS`):** Partition completion arbitration into `WBA_BANKS` independent bank arbiters (`4 × 1-port`) so bank-conflict exclusion holds by construction, eliminating the residual 52-stage `sel -> sel1 -> extra` cascade and recovering the `-1.6%` CoreMark delta simultaneously.
2. **Tri-Mode Split / Fuse / Lockstep (`MR-S-DCLS`) RTL Prototype:** Build `mosaic_trimode_dcls_ctrl.sv` + dual-core shadow comparator + lockstep fault-injection testbench on top of `mosaic_fused_dualcore.sv`.
3. **Full `W4-130nm` Trimmed Core Census & `150+ MHz` Pipeline Balancing:** Apply the Wave 19A `u_iqueue` / `u_pred` / `u_wb_arb` wins alongside Wave 16C `u_lq` / `u_iq` / `u_rename` budget trims before any physical tapeout signoff.
