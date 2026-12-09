# MosaicRV Wave 26 Mid-Wave Closure, Pure-Gemini Audit & Engineering Handoff Guide

- **Date:** `2026-12-09`
- **Repository:** `/Users/flare/MosaicRV` (`git@github.com:BaiTian6641/MosaicRV.git`)
- **Remote Frozen Release (`origin/master`):** `a401b040` (tagged `w25.5-freeze-a401b040` — **Wave 25 Track D + Wave 25.5 Tracks 1 & 2 + Refreshed `RVA23 60/60 RELEASE_CLAIM_ACCEPTED`**, pushed cleanly to GitHub).
- **Local `master` HEAD (Pre-Doc Commit):** `b4f1c3f1` (**100% Pure Gemini** — contains **Wave 26 Track B (`e67c807a`)** + **Wave 26 Track A (`065eb0d4`)**, both independently verified & merged cleanly, **not yet pushed** to `origin/master`).
- **Preserved WIP Branch (Unmerged):** `w26-track-c-wip @ 26d4a98c` (branched from `a401b040` — contains **Wave 26 Track C `W26-1` OoO AGU**, kept off `master` pending Dhrystone `early_lsq` fix + cleanup of 4 temporary ablation `ifdef` macros).
- **Active Swarm Workers:** `0` (all workers cleanly retired; `w26-track-c-wip` preserves Track C safely in Git).

---

## 1. Non-Negotiable Governance & Honesty Rules (Read Before Any Edit!)

Any agent (GPT or Gemini) continuing this repository **MUST** obey every rule below:
1. **`docs/` is strictly read-only (`DOCS_DIFF == 0`)** — checked by `make check-docs`.
2. **`R01 == 0` (Zero hardcoded external ISA opcodes in Chimera RTL)** — checked by `python3 -B tools/chimera/isa_oracles.py --check-r01`.
3. **Zero commercial ASIC EDA vendor tool names anywhere in repo docs/reports/comments** (keep strictly open-source Yosys / Verilator / OpenROAD / OpenSTA / OpenRCX / SymbiYosys / Lean 4 terminology).
4. **Zero synthesis hazards:** `0 $dlatch / $adlatch / $dlatchsr / $div / $mod` across all synthesized RTL (`0 $mul` in `mosaic_muldiv.sv`).
5. **No stray `.md` files** under `sim/` or `build/` (`STRAY_MD == 0`).
6. **Honest physical disclosures:** 55 nm `ICsprout55 v2` (`9T SVT`, `1.20 V` TT / `1.08 V` SS / `1.32 V` FF) MUST explicitly state `estimated_lef_rc` (pre-signoff, NOT foundry signoff RCX/DRC/LVS) and 3-rail static leakage (`VDD + VNW + VPW`).
7. **AWS EC2 F2 Budget:** `W4_POD_F2` (`POD_F2_LEAN=1`, `CL_PROFILE_ID=2`) MUST remain **`<= 65.0%` XCVU47P LUT6** (Wave 25.5 baseline: `844,077` CL LUT6 = `64.75%`).
8. **Strict `Zkt`/DIEL & RVA23 Provenance:** `python3 -B tools/run_scalar_diel_controls.py --profile p3` MUST keep catching `MOSAIC_MULDIV_MUTANT_DATA_EARLYOUT`, and final Wave 26 freeze MUST pass `python3 -B tools/check_rva23_acceptance.py --require-claim` (`60/60 RELEASE_CLAIM_ACCEPTED`) + `--negative` (`39/39`).
9. **Do NOT `git push`** without explicit user authorization.

---

## 2. Completed & Verified Wave 26 Deliverables (Merged on Local `master @ b4f1c3f1`)

### 2.1 Track B — `W26-3`: Standalone 4-Entry 64B Write-Combining Buffer (`e67c807a`)
- **Model Provenance:** **100% Pure Gemini** (`gemini-4-neon-xhigh`, `76/76` steps, `0` Claude steps).
- **Owned Files (5 files, zero conflicts):**
  - `rtl/core/mosaic_wcb.sv` (708 LOC)
  - `formal/wcb_coherence_ordering.sby` & `formal/wcb_coherence_ordering_harness.sv`
  - `sim/tb/tb_w26_wcb_unit.cpp`
  - `results/reports/w26_wcb_ppa.json`
- **Verified Capabilities:**
  - Parameterized `WCB_ENTRIES=4`, `PA_W=56`, 64B cache lines, stationary reset-free payload (`data_q`/`tag_q`), compact `order_q` FIFO age vector, zero `ready_i->ready_o` feedthrough.
  - Byte-exact coalescing + unique-line invariant (stalls enqueue if matching a currently draining entry) + full-line `&be == 1` zero-read-allocate 64B drain flag.
  - Dual drain interface: 64B full-line port (`drain_line_*`) AND sparse 8B active-beat helper port (`BEAT_DRAIN_EN=1`, `drain_beat_*`).
  - Combinational younger-load byte-exact forwarding (`ld_snoop_full_fwd_o`, `ld_snoop_partial_hazard_o`), external snoop hit/urgent-drain (`ext_snoop_hit_o`), strict isolation for `Svpbmt NC/IO`, `aq_rl`, `Ztso`, and `drain_all_i`.
- **Independent Verification Results:**
  - **SBY (`formal/wcb_coherence_ordering.sby`):** **`9/9` PASS/KILLED** (`prove` unbounded k=4, `prove_2l_4w` unbounded 2L×4W, `bmc` depth 8, `bmc_64b_4e` 4×64B, `cover` 10/10, and **`4/4` RTL mutants KILLED**: `DROP_OLD_BYTE`, `STALE_FWD`, `COALESCE_NC_IO`, `IGNORE_EXT_SNOOP`). Coordinator re-verified `bmc_64b_4e` + mutants live on `master`.
  - **Verilator Unit TB (`tb_w26_wcb_unit.cpp`):** **`300,869` checks, `0` errors**, `60,036` enqueue ops (`13,484` 64B line drains, `37,787` 8B beat drains, `3,511` full fwd hits, `2,409` partial hazards, `753` ext snoops). Coordinator re-verified live on `master`.
  - **55 nm `ICsprout55 v2` Post-GRT (`estimated_lef_rc`, 3-rail leak, `0 $dlatch/$div/$mod`):**
    - `WCB_ENTRIES=2, BEAT=1`: **`21.011 kGE`** (`1,339` FFs), R2R Fmax **`389.39 / 203.30 / 601.94 MHz`** (TT/SS/FF), leak `3.59 / 35.00 uW` (TT/SS).
    - `WCB_ENTRIES=4, BEAT=1`: **`41.351 kGE`** (`2,611` FFs), R2R Fmax **`352.14 / 183.70 / 542.59 MHz`** (TT/SS/FF), leak `7.42 / 70.83 uW` (TT/SS).

### 2.2 Track A — `W26-2` (`II=1` 3-Stage 64×64 MUL) + `W26-4` (`512/1024`-Entry 2-Way SRAM BTB & `RAS=32`) (`065eb0d4 -> b4f1c3f1`)
- **Model Provenance:** **100% Pure Gemini** (`gemini-4-neon-xhigh`, `181/181` steps, `0` Claude steps).
- **Owned Files (7 files, zero conflicts):**
  - `rtl/core/mosaic_muldiv.sv` & `rtl/core/mosaic_md_unit.sv`
  - `rtl/core/mosaic_predictor.sv`
  - `formal/muldiv_pipe3_diel.sby` & `formal/muldiv_pipe3_diel_tb.sv`
  - `sim/tb/tb_w26_mul_bpu_unit.cpp`
  - `results/reports/w26_mul_bpu_ppa.json`
- **Verified Capabilities:**
  - **`W26-2` (`PIPE_MUL_EN=1`, active when `fast_mul_en_i==1`):** True **`II=1` 3-stage** Radix-4 Booth + 4× 64×16 CSA + 9->2 128b CSA + split 64b+64b CPA (`0 $mul / 0 $div / 0 $mod / 0 $dlatch`), strictly constant **3-cycle `Zkt`/DIEL latency**, per-stage `pipe_kill_i[2:0]` + `flush_i` + `mosaic_md_unit` 3-stage destination/MAC/`pflush` tracking, 100% bit-exact legacy `fast_mul_en_i==0` path, compact restoring divider with zero collision.
  - **`W26-4` (`mosaic_predictor.sv`):** True `1RW` `$mem_v2` (`RD_CLK_ENABLE=1'b1`) 2-way SRAM BTB (valid + PLRU folded into SRAM, 2-phase 1RW RMW, cold-reset scrub) + true `1RW` SRAM RAS (`45/45` sync 1RW SRAMs under `SYNC_PRED_SRAM=1`, only `+5/+6` FFs total going from `BTB=128/RAS=16` -> `BTB=512/1024, RAS=32`!), plus 4 predictor bug fixes (`g_wt_async u_kind`, LP 10b saturation + RMW hazard, TAGE alternating aging, ITTAGE useful-target preservation).
- **Independent Verification Results:**
  - **SBY (`formal/muldiv_pipe3_diel.sby`):** **`11/11` PASS/KILLED (8s)** — unbounded `abc pdr` 2-copy DIEL non-interference, unbounded `z3` 128b CSA/CPA algebra, 4/4 slice BMCs, `cover`, **`3/3` RTL mutants KILLED** (`DATA_EARLYOUT`, `FLUSH_IGNORED`, `IGNORE_W`). Coordinator re-verified live on `master`.
  - **Verilator Unit TB (`tb_w26_mul_bpu_unit.cpp`):** **`1,049,794` checks, `0` errors** across 7 suites (`muldiv`, `md_unit`, `predictor` `BTB=128/512/1024` × `SYNC=0/1`).
  - **Repo Gates (`p3`):** `make PROFILE=p3 lint` (`150/150` files clean incl. `mosaic_wcb.sv`), `lint-slang`, **`tools/run_scalar_diel_controls.py --profile p3` PASS**, `muldiv.kill_and_edges` & `predictor.btb_aliasing` re-verified live on `master`.
  - **55 nm `ICsprout55 v2` (`estimated_lef_rc`, 3-rail leak, `0 $mul/$div/$mod/$dlatch`):**
    - `mosaic_md_unit`: `17.60 -> 47.58 kGE` (`+29.98 kGE`), buffered R2R Fmax **`138.8/72.4 -> 139.0/72.7 MHz`** (TT/SS).
    - `mosaic_predictor` (`SYNC_PRED_SRAM=1`):
      - `BTB=128, RAS=16`: `69.78 -> 58.90 kGE` (`-15.6%`, `-1,263` FFs), **`249.4 / 129.9 MHz`** (TT/SS).
      - `BTB=512, RAS=32`: `92.54 -> 58.89 kGE` (**`-36.4%`**, `-3,436` FFs), **`231.9 / 119.5 MHz`** (TT/SS; `+61.4%` TT!).
      - `BTB=1024, RAS=32`: `109.01 -> 60.29 kGE` (**`-44.7%`**, `-4,971` FFs), **`220.9 / 116.6 MHz`** (TT/SS; `+46.0%` TT!).
      - Hard SRAM bare macro delta (2-way BTB + 1RW RAS): `0.0611 mm²` (`128/16`) -> `0.1185 mm²` (`512/32`) -> `0.2267 mm²` (`1024/32`).

---

## 3. Forensic Audit of Track C (`w26-track-c-wip @ 26d4a98c`) & Claude Fallback Verdict

### 3.1 Exact Model & Code Audit (`7221b05b-b77a-448d-83c5-96e1b8c5bac6`)
- **Steps 1–983 (`342` model turns):** **100% Pure `gemini-4-carbon-high`**. Completed:
  1. Exact 5-benchmark cycle-level decomposition of `tma_ctr_q[20]` (`diff = 0` cycles): proved `82.5%–99.1%` came from Stage-R2 partial `q_mem` (`DSP_DEPTH=8` blocking 4-wide `atomic_bundle_i`), in-order `agu_q` head-of-line blocking (`37,519` cyc / `22.3%` of CoreMark), and `A4` (`D1` stalling instead of spilling into free `agu_q`: `67,595` cyc on `general_stress`).
  2. Implemented `W26-1` across 6 exclusive files (`rtl/core/mosaic_dispatch.sv`, `rtl/core/mosaic_load_queue.sv`, `rtl/core/mosaic_store_queue.sv`, `rtl/core/mosaic_core.sv`, `rtl/core/mosaic_l1_cache_path.sv`, `sim/tb/tb_w25_5_perf_profiler.cpp`): deepened `DSP_DEPTH/DSP_D1_N/DSP_AGU_N` (16 on `!LEAN_DISP` `W4+`), decoupled OoO `agu_q` + early in-order LQ/SQ allocation (`early_lsq_en_i`), `A4` spill-to-`agu_q` fix, and split `tma_ctr_q[26]` into true `l1d_miss_inflight_cyc`.
  3. Verified **18/18** core/LSU/recovery/RVA23 unit tests PASS (`core.cbo_program`, `core.discovery`, `core.zacas_zabha_zalasr_ztso`, `lrsc.reservation_progress`, `lsu.{byte_forwarding,late_alias_replay,misaligned_access,physical_count,size_fault_boundaries}`, `recovery.{checkpoint_exact_restore,nested_branch_full_queues}` [p1+default], `rva23.{v085,v086,v087}`, `soc.system_coherence_smp`, `store.wrong_path_visibility`), **6/6** static lint checks PASS (`ALL_6_STATIC_LINTS_PASSED`), and full 5-benchmark Spike-exact TMA sweeps (`ALL_W4_STD_PROD_TMA_SWEEPS_PASSED`).
- **Steps 986–1019 (`15` model turns):** Platform switched to `claude-opus-5-5-high` due to `7%` Gemini quota warning, then stopped on `429`.
  - **Audit Verdict (Line-by-Line Verified):** Claude made **ZERO substantive RTL logic changes**! Its ONLY file edits in `26d4a98c` were **4 temporary diagnostic ablation `` `ifdef `` macros** (`L997`, `L1014`) used to isolate the Dhrystone regression:
    1. `rtl/core/mosaic_core.sv` (`git show 26d4a98c` hunk line 73): `` `ifdef MOSAIC_W26_EXP_NO_EARLY_LSQ ``
    2. `rtl/core/mosaic_dispatch.sv` (hunk line 610): `` `ifdef MOSAIC_W26_EXP_DEPTH8 ``
    3. `rtl/core/mosaic_dispatch.sv` (hunk line 661): `` `ifdef MOSAIC_W26_EXP_AGU8 ``
    4. `rtl/core/mosaic_dispatch.sv` (hunk line 676): `` `ifdef MOSAIC_W26_EXP_D1_8 ``
  - **Action Required on `w26-track-c-wip`:** Strip all 4 temporary `MOSAIC_W26_EXP_*` macros immediately when resuming Track C!

### 3.2 Track C Measured TMA Results (`W4_STD_PROD`, `dmem_latency=18`, Before Track A/B Integration!)
| Benchmark | `master @ a401b040` Baseline | Track C `W26-1` (`m8_W26`, `early_lsq=1`) | Track C `d8d1_8` (`early_lsq=1`) | Track C `NOEARLY` (`early_lsq=0`) | Exact Diagnostic Finding |
| :--- | :---: | :---: | :---: | :---: | :--- |
| **`coremark_perf_rva23`** | `131,102c` (`2.345` IPC, `TMA20=44.7k`) | **`126,349c` (`2.433` IPC, `+3.8%`, `TMA20=8,592`)** | **`123,039c` (`2.499` IPC, `+6.6%`, `TMA20=5,234`)** | `133,694c` (`2.300`) | **HUGE WIN (`-88.3%` `TMA20`, `+6.6%` IPC!)** before adding `II=1` MUL (`MD=30.5k`) or `1024`-BTB! |
| **`dhrystone_rva23`** | `45,997c` (`2.388` IPC, `BS=1.3%`) | `52,796c` (`2.080` IPC, `-12.9%`, **`BS=6.6%`**, `ROB=2,502`) | `53,652c` (`2.047`, **`BS=10.2%`**) | **`46,089c` (`2.383` IPC, `-0.2%`)** | **ONLY remaining Track C bug!** `agu8` drops `BS=1.4%` (`52,510c`); `Proc_1` struct copy suffers early-LQ late-alias replay & unready-older-store stall! |
| **`ilp4_matvec_rva23`** | `23,216c` (`2.012` IPC, `TMA20=31.1k`) | `23,568c` (`1.982`, **`TMA20=538` [`-98.3%`]**, `MSHRf=0`) | `23,365c` (`1.999`, **`TMA20=282` [`-99.1%`]**) | `23,588c` (`1.980`) | `TMA20` is GONE (`-99.1%`)! Remaining ceiling is `100%` **`MD=22,320` (`W26-2`) + `SQ=24,689` (`W26-3` WCB)**! |
| **`fp_vec_bench_rv64gcv`** | `28,789c` (`0.803` IPC) | `28,758c` (`0.804` IPC, `TMA20=6,355`) | — | — | Neutral; `MD=29,232` now unlocked by `W26-2`! |
| **`general_stress_rv64gcv`** | `283,463c` (`1.056` IPC) | `284,056c` (`1.054` IPC, `TMA20=25.3k`) | — | — | `SQ=185,276` & `MD=76,020` now unlocked by `W26-3` WCB + `W26-2` MUL! |

---

## 4. Exact Step-by-Step Continuation Playbook (For GPT or Next Gemini Session)

### Step 1 — Clean & Finish Track C (`W26-1`) on Branch `w26-track-c-wip` (Rebased onto `master @ b4f1c3f1`)
1. Checkout / rebase `w26-track-c-wip` (`26d4a98c`) onto `master @ b4f1c3f1` (ZERO merge conflicts — Track A & Track B touched completely disjoint files!).
2. **Delete all 4 temporary Claude ablation macros** (`MOSAIC_W26_EXP_NO_EARLY_LSQ`, `MOSAIC_W26_EXP_DEPTH8`, `MOSAIC_W26_EXP_AGU8`, `MOSAIC_W26_EXP_D1_8`) from `rtl/core/mosaic_core.sv` and `rtl/core/mosaic_dispatch.sv`.
3. **Fix the Dhrystone `early_lsq` regression (`45,997 -> 52,796 cyc`) — Two Root-Cause Targets:**
   - **Check (a) Why `BadSpec` jumped `1.3% -> 6.6%` (`10.2%` on `d8d1_8`) while `agu8` had `1.4%`:** Inspect `mosaic_load_queue.sv` late-alias replay (`p_late_alias_snoop`) and `mosaic_dispatch.sv` Store-Set MDP (`mdp_st_wait`) on Dhrystone `Proc_1` struct copy. When a load enters `LQ` early with `addr_valid==0` (or fires before an older early-allocated store fills its address), if `LQ` speculatively fires and then replays via full pipeline flush instead of stalling/forwarding on an unknown older SQ address (or if `Store-Set` isn't stamped/checked at early-alloc time), Dhrystone pays a massive `BadSpec` flush penalty!
   - **Check (b) Why `agu8` (`BS=1.4%`) was still `52,510c` vs `45,997c` (`+6,513c`) even with low BadSpec:** Inspect `mosaic_load_queue.sv` STLF / store-wait logic when an older store in `SQ` has `addr_valid==0` or `data_valid==0`, AND check whether `d8d1_8` (`DSP_DEPTH=8, DSP_D1_N=8, DSP_AGU_N=16`) vs `16/16/16` actually saves area AND wins `+2.7%` more on CoreMark (`2.499` vs `2.433` IPC!) while keeping `mosaic_dispatch` 55 nm Fmax clean!
   - **Target Gate:** `CoreMark >= 2.45+ IPC`, `Dhrystone >= 2.39+ IPC` (ZERO regression!), `18/18` unit tests PASS, `6/6` static lints PASS.

### Step 2 — Phase 2 Integration: Wire `W26-3` (`mosaic_wcb.sv`) + Enable `W26-4` (`BTB=512/1024, RAS=32, BR_CKPTS=16`)
1. **Wire `rtl/core/mosaic_wcb.sv` into `rtl/core/mosaic_core.sv` (`st_fifo` drain -> WCB -> L1D/uncore store drain):**
   - Gate behind `parameter bit CORE_WCB_EN = (CORE_DECODE_W >= 4) && !POD_F2_LEAN` (so `p0..p3` legacy paths AND `W4_POD_F2` LUT6 `<= 65.0%` remain 100% protected!).
   - Connect:
     - `enq_*` from committed `st_fifo` head (passing `enq_is_nc_io_i` from `Svpbmt NC/IO`/uncached PMA, `enq_is_aq_rl_i` from `sq_drain_aq_c || sq_drain_rl_c`, `enq_ztso_i` from `ztso_en_c`).
     - `ld_snoop_*` from L1D/Tile-L0 load lookup (`ld_snoop_full_fwd_o` feeds byte-exact data; `ld_snoop_partial_hazard_o` stalls load & triggers urgent WCB drain).
     - `ext_snoop_valid_i`/`ext_snoop_pa_i` from external coherence snoop (hold snoop ack until `!ext_snoop_hit_o`) and `drain_all_i` from `fence`/`fence.i`/`AMO`/`LR/SC`/`CBO`/trap/Pod mode switch (and include `!wcb_empty_o` in `st_fifo` drain-empty barrier checks!).
     - Drain output: feed `drain_line_*` (`64B` full-line zero-read-allocate write when `drain_line_full_o==1`) or `drain_beat_*` (`8B` sparse beats) into `mosaic_l1_cache_path.sv` / non-blocking store-miss MSHRs so `ILP4`'s `24,689` `SQ_full` cycles and `general_stress`'s `185,276` `SQ_full` cycles collapse!
   - Verify **ZERO coherence regressions:** `top0_sys_coherence` (`7/7`), `top0_l1d_pbmt_cbo` (`7/7`), `top0_cluster_dma_coh` (`80/80`), `core.zacas_zabha_zalasr_ztso`, `soc.system_coherence_smp`, `tb_w22_core_fullstack` (`95/95`), and `W4/W8 Pod` `6/6` Tri-Mode + `5/5` DCLS (`escaped_stores == 0`).
2. **Enable `W26-4` Geometry Parameters on `W4_STD_PROD` / `W4_P2` / `W8P_P2`:**
   - Update `products/w4_chimera_mpu/scripts/gen_product_manifest.py` so `btb_entries` and `ras_entries` read from SKU JSON (currently hardcoded `128`/`16` at lines `211`/`213`!) instead of ignoring SKU overrides; keep `p0..p3` baseline JSONs (`config/geometry/p*.json`) untouched.
   - Sweep `BTB_ENTRIES ∈ {512, 1024}`, `RAS_ENTRIES = 32`, `BR_CKPTS = 16`, `MSHR = 8` on `W4_STD_PROD` & `W8P_P2` with ALL FOUR levers (`W26-1 + W26-2 + W26-3 + W26-4`) active simultaneously!

### Step 3 — Full Wave 26 Verification, N100/Cortex-A76 Benchmark Table, 55 nm PPA & `RVA23 60/60` Freeze
1. **5-Benchmark Spike-Exact TMA Sweep (`sim/tb/tb_w25_5_perf_profiler.cpp`, `dmem_latency=18`):** Measure Before (`a401b040`) vs After (all 4 Wave 26 levers) on `W4_STD_PROD` (`1×W4`), `W4 Pod` (`2×W2↔1×W4`), `W8 Pod` (`2×W4↔1×W8`, `W8P_P2`), and `W4/W8 Pod + 256 KiB MoXOR-L2`, comparing directly against Intel N100 (Gracemont) & Raspberry Pi 5 (Cortex-A76) IPC/PPA baselines.
2. **55 nm `ICsprout55 v2` (`estimated_lef_rc`, 3-rail leak, `0 $dlatch/$div/$mod`) Whole-Core Delta + AWS F2 `W4_POD_F2` Check (`<= 65.0%` XCVU47P LUT6).**
3. **Full Repo Gates & `RVA23 60/60` Refresh:**
   - `make check-docs check-records check-isolation`
   - `python3 -B tools/chimera/isa_oracles.py --check-r01`
   - `make PROFILE=p0..p3 lint` + `make PROFILE=p3 lint-slang` + `make -C products/w4_chimera_mpu SKU=W4_STD_PROD lint lint-cluster`
   - `sby -f formal/muldiv_pipe3_diel.sby` (`11/11`) + `sby -f formal/wcb_coherence_ordering.sby` (`9/9`)
   - Rebuild `p1`/`p3` manifests -> re-run `9/9` provenance unit cases + `scripts/gen_rva23_clause_reference.py --profile p3` + `tools/run_scalar_diel_controls.py --profile p3` + `tools/run_vs_timer_controls.py` -> refresh `M25`/`M53` summaries -> verify **`python3 -B tools/check_rva23_acceptance.py --require-claim` (`60/60 RELEASE_CLAIM_ACCEPTED`)** + **`--negative` (`39/39`)**!
4. Publish final Wave 26 report (`results/reports/w26_n100_a76_ipc_and_ppa_closure.md`), update `README.md` / `results/PROGRESS.md` / `results/reports/wave8-roadmap-and-progress.md`, commit locally, and ask user before `git push`.

---

## 5. Quick Verification Commands Cheat Sheet

```bash
# Inspect current Git topology (master has Track A+B; w26-track-c-wip has Track C WIP)
git log --oneline --decorate -n 5
git rev-parse --short w26-track-c-wip

# Re-verify Track A + Track B SBY proofs on master
sby -f --prefix build/w26_sby_a formal/muldiv_pipe3_diel.sby
sby -f --prefix build/w26_sby_b formal/wcb_coherence_ordering.sby

# Verify DIEL M25 control still catches zero-operand early-out on new II=1 3-stage MUL
python3 -B tools/run_scalar_diel_controls.py --profile p3

# Governance & lint sanity
make check-docs check-records check-isolation
python3 -B tools/chimera/isa_oracles.py --check-r01
make PROFILE=p3 lint && make PROFILE=p3 lint-slang
```
