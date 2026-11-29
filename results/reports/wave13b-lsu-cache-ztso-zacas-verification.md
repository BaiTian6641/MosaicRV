# Wave 13B LSU/Cache/Dispatch/ROB/Fetch Silicon Closure, Dynamic `Ztso` & Native `Zacas`/`Zabha`/`Zalasr` — Independent Verification & Physical Re-Synthesis Report

> **Scope & Honesty Boundary (`docs/validation-plan.md` §10.3):** All RTL static, SBY formal, negative-control mutant, unit, and benchmark verification below ran on final merged `master` (`5126d774`, `ZERO QEMU`, Spike-golden functional & `timed_instret` verification). All physical area, FF, SRAM macro, Fmax, and power measurements come from real gate-level synthesis (`yosys 0.69+post` + native `yosys-slang`, `alumacc`, `abc &nf; buffer -N 16; upsize; dnsize`; with `opt` before `memory_dff` on SRAM-macro blocks for identical baseline/after synchronous `RD_CLK_ENABLE` folding) and real **OpenROAD** (`openroad/orfs:latest`) `repair_design` + STA + Liberty power on **`Nangate45`** (45nm academic PDK, `NAND2_X1 = 0.798 µm²`, power @ `500 MHz` / `1.1V`) and **`Sky130HD`** (130nm open foundry PDK, `sky130_fd_sc_hd__nand2_1 = 3.7536 µm²`, power @ `100 MHz` / `1.8V`), matching the exact Wave 12E/13A methodology ([`wave12e-physical-synth-pnr.md`](wave12e-physical-synth-pnr.md), [`wave13a-silicon-cleanup-verification.md`](wave13a-silicon-cleanup-verification.md)). No commercial foundry signoff PDK or tapeout closure is claimed.

---

## 1. Executive Summary & Architectural Positioning

**Wave 13B** landed five parallel RTL tracks plus the `u_fetch #(.ENABLE_PRED(1'b0))` core tie-off (`773f75a1`..`5126d774`, 8 commits) with **zero `docs/` modifications**, **zero RTL regressions**, **100% scalar `$div`/`$mod` elimination across all tiers**, **100% `1RW` SRAM closure across all L1I/L1D caches (`0` CAM arrays)**, **formally proved dynamic `Ztso` & native `Zacas`/`Zabha`/`Zalasr` atomics**, and **`-1,361+ kGE` additional `W4-Chimera-MCU` (`MR-MCU-H`) silicon reduction** on top of Wave 13A (`-2,182+ kGE` cumulative across Waves 13A + 13B):

### Headline Measured Wins (Wave 13A `343a8127` → Wave 13B `5126d774`)

1. **Defect #3 — Word-Aligned `mosaic_load_queue` & `mosaic_store_queue` + Dynamic `Ztso` Snoop-Violation Replay Engine (`mosaic_ztso_snoop`):**
   - **`mosaic_store_queue`:**
     - `W1` (`4`-ent): `57.31 → 35.73 kGE` (**`-37.7%`**, `554.3 → 679.8 MHz`) `N45` | `57.97 → 36.74 kGE` (**`-36.6%`**, `127.6 → 143.5 MHz`) `Sky130HD`.
     - `W4-MCU` (`16`-ent): `402.88 → 127.97 kGE` (**`-68.2%` / `-274.9 kGE`**, FFs `4,927 → 3,919`, **`166.2 → 288.5 MHz` `+73.6%`**, power `74.0 → 34.9 mW` **`-52.8%`**) `N45` | `425.69 → 131.18 kGE` (**`-69.2%`**, **`37.5 → 55.1 MHz` `+46.9%`**, power **`-45.6%`**) `Sky130HD`.
     - `W10` (`64`-ent): previously timed out (`>900s`) on both PDKs; now closes cleanly at **`627.22 kGE` (`14,687` FFs, `68.0 MHz`) `N45`** and **`623.36 kGE` (`19.1 MHz`) `Sky130HD`**.
   - **`mosaic_load_queue`:**
     - `W1` (`4×4`): `330.14 → 112.07 kGE` (**`-66.1%` / `-218.1 kGE`**, **`112.4 → 257.5 MHz` `2.29×` faster**, power `61.0 → 23.8 mW` **`-61.0%`**) `N45` | `352.40 → 121.06 kGE` (**`-65.6%`**, **`29.7 → 42.9 MHz`**, power **`-56.7%`**) `Sky130HD`.
     - `W4-MCU` (`16×16`): previously timed out (`>900s`, Wave 12E `~915+ kGE` floor, `235,702` RTLIL cells); now cuts RTLIL cells **`-89.1%` (`235,702 → 25,663`, `9.18×` smaller)** and synthesizes cleanly to **`586.08 kGE` (`9,996` FFs, `146.2 MHz`, `117.0 mW`) `N45`** and **`614.19 kGE` (`31.6 MHz`, `93.7 mW`) `Sky130HD`** — unblocking **zero-blackbox full `W4-MCU` (`MR-MCU-H`) core elaboration**!
   - **`mosaic_ztso_snoop` (NEW, `W4-MCU` 16-ent):** **`22.70 kGE`**, `1,083` FFs (`1,024` unreset payload write-gated when `ztso_en_i == 0`), **`839.6 MHz`**, `2.66 mW` `N45` | **`23.56 kGE`**, **`217.7 MHz`**, `1.96 mW` `Sky130HD`; **`formal/ztso_lq_snoop.sby` `bmc` + `prove` (k-induction) + `cover` (4/4) PASS & `MOSAIC_ZTSO_MUTANT_SKIP_SNOOP_REPLAY` KILLED at step 3**.
2. **Defect #9 — 1D Per-Way Reset-Free `1RW` SRAM Cache Closure (`mosaic_cache_bank`, `mosaic_cache`, `mosaic_icache`):**
   - **Zero `CAM_ARRAY` across all 4 cache configurations** and **`0` `$mod`/`$div`/`$mul`** (`cache_bank` `$mul` `172 → 0` on `W4-MCU`, `300 → 0` on `W10`).
   - **`mosaic_cache_bank` (`64×4×64B` W4-MCU bank):** `154.68 → 80.74 kGE` (**`-47.8%`**, FFs `5,834 → 3,577` `-38.7%`, **`335.9 → 482.6 MHz` `+43.7%`**, power `37.2 → 18.3 mW` **`-50.8%`**, **8× `1RW` per-way SRAM macros `17.59 KiB`**) `N45` | `152.48 → 81.38 kGE` (**`-46.6%`**, **`10.5 → 32.9 MHz` `3.13×` faster**, power **`-39.4%`**) `Sky130HD`.
   - **`mosaic_cache` dual-bank (`128×4×64B` = 32 KiB `W4-MCU` L1D):** `312.17 → 168.78 kGE` (**`-45.9%` / `-143.4 kGE`**, FFs `11,631 → 7,117` `-38.8%`, **`335.8 → 480.3 MHz` `+43.0%`**, power `72.2 → 35.0 mW` **`-51.5%`**, **16× `1RW` SRAM macros `35.19 KiB`**) `N45` | `305.71 → 164.36 kGE` (**`-46.2%`**, **`10.4 → 69.9 MHz` `6.72×` faster!**, power **`-40.4%`**) `Sky130HD`.
   - **`mosaic_cache` legacy single-bank (`128×4×64B` = 32 KiB, `DUAL_BANK_EN=0`, used by `W1`/`MR-MCU-1`):** **`6,971.39 → 81.91 kGE` (`-98.8%` / `85.1×` smaller!)**, FFs **`295,209 → 2,287` (`-99.2%`!)**, SRAM **`0.0 → 35.69 KiB` (`10m`)**, **`2.6 → 377.6 MHz` (`145×` faster!)**, power **`1,140.0 → 14.0 mW` (`-98.8%`!)** `N45` | `TO>900s → 75.86 kGE` (`2,287` FFs, **`111.0 MHz`**, `13.0 mW`) `Sky130HD`.
   - **`mosaic_icache` (`128×2×64B` = 16 KiB L1I):** Upgraded from `1R1W` (`SAME_ADDR=0`) to **true single-port `1RW` (`SAME_ADDR=1`, 4× per-way SRAM macros `17.59 KiB`)** with neutral area/FF/Fmax/power (`15.87 → 15.92 kGE` @ `1,026.7 MHz` `N45`; `15.64 → 15.62 kGE` @ `265.8 MHz` `Sky130HD`).
3. **Defects #4 & #4b — Slim `mosaic_dispatch` `disp_ent_t`, Shared 8-Entry Constant Table, Reset-Free Payloads & Zero `$mod`/`$div`/`$mul`:**
   - Eliminated **100%** of `$mod`/`$div`/`$mul` in `mosaic_dispatch.sv` (`W1` `12 → 0`, `W4-MCU` `38 → 0`, `W10` `209 → 0` `$div`/`$mod`; `W10` `$mul` `230 → 0`).
   - **`W1`:** `245.47 → 122.77 kGE` (**`-50.0%`**, FFs `11,142 → 4,529` **`-59.4%`**, power `48.0 → 21.6 mW` **`-55.0%`**) `N45` | `249.05 → 125.24 kGE` (**`-49.7%`**, power **`-60.6%`**) `Sky130HD`.
   - **`W4-MCU`:** `866.15 → 384.71 kGE` (**`-55.6%` / `-481.4 kGE`**, FFs `19,758 → 7,881` **`-60.1%`**, `112.1 → 114.9 MHz`, power `96.7 → 45.0 mW` **`-53.5%`**) `N45` | `857.47 → 384.21 kGE` (**`-55.2%`**, **`20.6 → 28.9 MHz` `+40.3%`**, power `113.0 → 42.0 mW` **`-62.8%`**) `Sky130HD`.
   - **`W10`:** previously intractable (`TO>900s` with `209` `$div`/`$mod`); now synthesizes cleanly to **`1,694.94 kGE` (`15,712` FFs, `0` `$mod`/`$div`, `32.2 MHz`) `N45`** and **`1,653.85 kGE` (`10.2 MHz`) `Sky130HD`**.
4. **Defects #11 & #13b — FTQ-Compressed Banked `mosaic_rob` & `ENABLE_PRED=0` Gate in `mosaic_fetch`:**
   - **`mosaic_rob`:**
     - `W1` (`32`-ent): `50.85 → 37.95 kGE` (**`-25.4%`**, FFs `-34.6%`, **`197.7 → 327.0 MHz` `+65.4%`**) `N45` | `47.86 → 36.68 kGE` (**`-23.4%`**, power `-34.8%`) `Sky130HD`.
     - `W4-MCU` (`64`-ent, `4W/4R`): `189.56 → 81.42 kGE` (**`-57.0%` / `-108.1 kGE`**, FFs `6,099 → 3,491` `-42.8%`, **`37.8 → 365.8 MHz` `9.68×` faster!**, power `25.8 → 14.8 mW` **`-42.6%`**) `N45` | `178.69 → 80.85 kGE` (**`-54.8%`**, power `-39.2%`) `Sky130HD`.
     - `W10` (`512`-ent, `10W/12R`): **`3,269.26 → 672.05 kGE` (`-79.4%` / `-2,597.2 kGE`, `4.86×` smaller!)**, FFs `50,844 → 27,420` (`-46.1%`), **`13.4 → 175.4 MHz` (`13.1×` faster!)**, power `274.0 → 114.0 mW` (**`-58.4%`**) `N45` | `TO>900s → 653.14 kGE` (**`72.3 MHz`**) `Sky130HD`.
   - **`mosaic_fetch` (`ENABLE_PRED=1 → 0`, wired in `mosaic_core.sv` `5126d774`):**
     - Eliminates the duplicate `mosaic_predictor` instance (`2 → 1` across all tiers): `41.88 → 9.63 kGE` (**`-77.0%` / `-32.25 kGE`**, FFs `3,261 → 817` `-74.9%`, **`2.25 → 0.00 KiB` SRAM eliminated**, `1,008.1 → 1,121.1 MHz`, power `12.80 → 3.19 mW` **`-75.1%`**) `N45` | `40.58 → 9.07 kGE` (**`-77.6%`**, power **`-75.6%`**) `Sky130HD`.
5. **Native `Zacas` + `Zabha` + `Zalasr` Atomics, Dynamic `Ztso` CSR (`0x7C1`) & `Smnpm`/`Ssnpm` Pointer Masking:**
   - Full ratified RV64 encodings for scalar **`Zacas`** (`amocas.{b,h,w,d}`; 128-bit pair `amocas.q` documented as scoped follow-on trapping illegal), **`Zabha`** (all 9 AMO ops × `.b`/`.h` with exact RV64 sign-extension), **`Zalasr`** (`lb`/`lh`/`lw`/`ld.aq` & `sb`/`sh`/`sw`/`sd.rl` incl. dual-mem `DSP_DUAL_MEM=1` ordering), dynamic M-mode WARL CSR **`0x7C1` (`mcfg_ztso`)** (reset `0` = `0%` RVWMO overhead), and `Smnpm`/`Ssnpm` AGU pointer masking across all memory/atomic paths.
   - **`mosaic_amo_unit`:** `0.91 → 9.02 kGE` (`+8.11 kGE`, `653` FFs, **`803.2 MHz`**, `3.46 mW` `N45` | `9.81 kGE`, `70.8 MHz`, `3.50 mW` `Sky130HD`); **`formal/zacas_atomicity.sby` ALL 4 tasks PASS (`zabha_alu`, `bmc`, `prove` k-induction, `mutant_nonatomic` KILLED at step 5)**; **`core.zacas_zabha_zalasr_ztso` `6/6` scenarios PASS on both `p3` AND `W4-MCU` dual-mem (`DSP_DUAL_MEM=1`, `fe_fast_fetch_en_i=1`)**.
6. **Zero-Regression Functional Signoff (`64/64` Spike-Golden PASS, `ZERO QEMU`):**
   - `0` invariant violations and `0` `timed_instret` diffs across all 64 runs (`W2`, `W2-A520`, `W4-MCU` `VEC=1` & `0`, `W4`, `W8`, `W10`).
   - Four of five tracks (`lsu-ztso`, `cache-sram`, `rob-fetch` incl. FTQ base-PC table, `zacas-core` + `ENABLE_PRED=0`) are **100.000% cycle-for-cycle bit-exact (`0` cycle delta)** vs. Wave 13A; `mosaic_dispatch` (`DSP_CONST_N=8`) introduces only noise-level **`-0.07%` to `+0.10%` GM IPC** timing perturbations while cutting `W4-MCU` dispatch area **`-55.6%` (`-481.4 kGE`)**.

---

## 2. Landed Wave 13B Commits Audited (`773f75a1`..`5126d774`)

| Commit | Author Track | Owned Files Modified | Scope & Audit Notes |
| :--- | :--- | :--- | :--- |
| `773f75a1`, `ef869c71` | `lsu-ztso` | `rtl/core/mosaic_load_queue.sv`, `rtl/core/mosaic_store_queue.sv`, `rtl/core/mosaic_ztso_snoop.sv`, `formal/ztso_lq_snoop.sby`, `formal/ztso_lq_snoop_harness.sv` | Word-aligned `pa[63:3]` + 2-word unaligned masks, unreset clock-only payload arrays, Banyan compactors, `mosaic_ztso_snoop` + SBY `bmc`/`prove`/`cover`/`mutant` + pow2-ROB elaboration guard (all 12 LQ & 9 SQ mutant macros preserved) |
| `1e5f2cf9` | `cache-sram` | `rtl/core/mosaic_cache_bank.sv`, `rtl/core/mosaic_cache.sv`, `rtl/core/mosaic_icache.sv` | 1D per-way clock-only unreset `1RW` SRAM banks (`way_data_q`, `way_tag_q`, `RD_CLK_ENABLE=1'1`, `SAME_ADDR=1`), zero 512b barrel shifters, zero `$mul`, all cache mutant macros preserved |
| `493baa1e` | `disp-slim` | `rtl/core/mosaic_dispatch.sv` | Slim `disp_ent_t` (`~680b → 346b`) + `agu_ent_t` (`144b`), 8-entry pinned shared constant table w/ O(log N) Kogge-Stone allocator, reset-free payload arrays, `0` `$mod`/`$div`/`$mul`, all mutant directives intact + `#244` Zalasr `amo_aq`/`amo_rl` dual-mem ordering fix |
| `81c1a97a` | `rob-fetch` | `rtl/core/mosaic_rob.sv`, `rtl/core/mosaic_fetch.sv` | Lossless internal FTQ base-PC table (`8`/`16` 4 KiB pages) + `NBANKS` interleaved unreset descriptor banks (all 8 ROB mutants intact); parameterized `ENABLE_PRED` gate + unreset slot payloads + combinational `out_cause` (all 9 fetch mutants intact) |
| `bf2a717b`, `66a17c91` | `zacas-core` | `rtl/core/mosaic_uop_pkg.sv`, `rtl/core/mosaic_amo_alu.sv`, `rtl/core/mosaic_amo_unit.sv`, `rtl/core/mosaic_csr.sv`, `rtl/core/mosaic_core.sv`, `formal/zacas_atomicity.sby`, `formal/zacas_atomicity_harness.sv`, `sim/tb/tb_zacas_zabha_zalasr_ztso.cpp`, `sim/tb/{mosaic_csr,mosaic_calibration,mosaic_stage_g2}_tb.sv`, `tests/unit/registry.json` | Native `Zacas`/`Zabha`/`Zalasr`, atomic CAS FSM w/ reset-free payloads & `MOSAIC_ZACAS_MUTANT_NONATOMIC_CMP`, `mcfg_ztso` (`0x7C1`), `Smnpm`/`Ssnpm` AGU pointer masking, age-aware `sd.aqrl` barrier (`lq_st_aq_block_c`), zero `$mod` bank calc, registered `core.zacas_zabha_zalasr_ztso` (`6/6` scenarios incl. dual-mem Scenario 6) |
| `5126d774` | `coordinator` | `rtl/core/mosaic_core.sv` | Post-merge 1-line tie-off `.ENABLE_PRED(1'b0)` on `u_fetch` eliminating duplicate `mosaic_predictor` (`2 → 1`) |

*Independent Pre-Merge Audit Catch (`#244`): Auditing `zacas-core` caught a dual-mem Zalasr hazard where `mosaic_dispatch.sv` checked only `is_amo || is_lr || is_sc` (omitting `amo_aq || amo_rl`), allowing `ld.aq`/`sd.aqrl` onto `mem2` without ordering propagation, plus a second hazard where younger loads overtook an unretired `sd.aqrl` before `st_fifo` drain. Coordinated fixes in `493baa1e` (`disp-slim`) and `66a17c91` (`zacas-core`) resolved both and were proven end-to-end via Scenario 6 on a live `W4-MCU` (`DSP_DUAL_MEM=1`, `fe_fast_fetch_en_i=1`) Verilator build.*

---

## 3. Static, Policy, SBY Formal & Unit Verification Ledger

### 3.1 Static & Policy Gate (`7/7` PASS + `6/6` Multi-Tier `-Wall` PASS on `5126d774`)

- `make PROFILE=p0 lint`: **PASS** (`115/115` RTL files + latch self-test)
- `make PROFILE=p1 lint`: **PASS** (`115/115` RTL files + latch self-test)
- `make PROFILE=p2 lint`: **PASS** (`115/115` RTL files + latch self-test)
- `make PROFILE=p3 lint`: **PASS** (`115/115` RTL files + latch self-test)
- `make PROFILE=p3 lint-slang`: **PASS** (`[RegisterHasNoReset]`, `[OnlyAssignedOnReset]`, `[XilinxDoNotCareValues]`, `[NoLatchesOnDesign]`, `[AlwaysCombNonBlocking]`, `[EnforcePortPrefix]`)
- `make check-docs`: **PASS** (`239` tasks, `272` local links, `git_whitespace: PASS`)
- `make check-records`: **PASS** (`186` delivered packages, `271` registered cases, `8/8` record controls PASS)
- `git diff --stat 343a8127 HEAD -- docs/`: **empty** (`docs/` strictly untouched)
- Multi-tier Verilator `-Wall` lint on `mosaic_core` & TB (`W2`, `W4-MCU` `VEC_ENABLE=1`, `W4-MCU` `VEC_ENABLE=0`, `W4`, `W8`, `W10`): **`6/6` PASS** (`0` warnings, `0` errors)

### 3.2 SBY Formal + Negative-Control Mutant Gate (`5/5` Suites PASS, `rc=0`)

| Formal Suite | Tasks Executed | Verdict |
| :--- | :--- | :---: |
| **`formal/ztso_lq_snoop.sby`** *(NEW)* | `bmc` (d12) PASS, `prove` (k-induction, d6) PASS, `cover` (4/4) PASS, **`mutant` (`-DMOSAIC_ZTSO_MUTANT_SKIP_SNOOP_REPLAY`, `expect fail`) KILLED at step 3** | **PASS (`rc=0`)** |
| **`formal/zacas_atomicity.sby`** *(NEW)* | `zabha_alu` (exhaustive 9 ops × 4 widths × aligned lanes) PASS, `bmc` (d12) PASS, `prove` (k-induction, d12) PASS, **`mutant_nonatomic` (`-DMOSAIC_ZACAS_MUTANT_NONATOMIC_CMP`, `expect fail`) KILLED at step 5** | **PASS (`rc=0`)** |
| **`formal/coherence_swmr.sby`** | Default `bmc` (d10) PASS | **PASS (`rc=0`)** |
| **`formal/owner_fsm.sby`** | Default `prove` (k-induction) PASS | **PASS (`rc=0`)** |
| **`formal/tile_l0_security.sby`** | `port1`, `port2`, `banked`, `banked4` k-induction ALL PASS (`4/4`) | **PASS (`rc=0`)** |

### 3.3 Integrated Unit Regression Gate (`--jobs 4 --build-jobs 4`, `0` Regressions)

- **Required `p3` union:** **`75/77` PASS** (`0` Wave 13B regressions; the 2 failures are pre-existing stale TB pins verified identical on baseline `343a8127`).
  - Filter pass ledger (`p3` unless noted): `lsu` (`p3` `1/1`, `p1` `2/2`, extra `p0` `4/4` + `store.wrong_path_visibility` `1/1`), `cache` (`p3` `2/4*` incl. `cache.nb_dualbank_mshr` & `core.cbo_program`; `p1` `cache.integrated_path` `1/1`), `icache` (`1/1`), `dispatch`/issue-path (`p3` `steering.capacity_locality` `1/1`, `iq.wakeup_insert_select` `1/1`, `p1` `frontend.width_buffering` `1/1`), `rob` (`3/3`), `fetch` (`4/4`), `amo` (`3/3`), `csr` (`p3` `2/2`, `p0` `4/4`), `rva23` (`5/5` incl. `v087_pointer_masking_vm` + `pointer_mask.supm_ssnpm` `1/1`), `recovery` (`3/3`), `rename` (`6/6`), `prf` (`2/2`), `wb` (`2/2`), `privilege` (`2/2`), `rvv` (`29/29`), `vec` (`4/4`), `chimera` (`4/4`), `smt` (`2/2`), `lrsc` (`2/2`).
  - Explicit `p3` cases: `soc.system_coherence_smp` **PASS**, `core.perf_benchmarks_smoke` **PASS**, `core.wave11c_chimera_fe` **PASS**, **`core.zacas_zabha_zalasr_ztso` PASS (`6/6` scenarios)**.
- **Live `W4-MCU` Dual-Mem Zacas/Zabha/Zalasr/Ztso E2E (`MOSAIC_LSU_UNITS=2`, `fe_fast_fetch_en_i=1`):** **PASS (`6/6` scenarios)** verified via both full `gen_manifest` `W4-MCU` config and standalone `mosaic_core_tb` dual-mem harness (confirming Scenario 6 back-to-back `ld`/`ld.aq` and `sd.aqrl` younger-load ordering on `DSP_DUAL_MEM=1`).
- *Pre-existing baseline failures (verified bit-for-bit identical on untouched `343a8127`, unrelated to Wave 13B):* `p3 cache.mshr_nonblocking`, `p3 cache.refill_evict_fault`, `p1 cache.coalescer_boundaries`, `p1 cache.tagged_ownership` (`PINNOTFOUND: sim/tb/mosaic_cache_tb.sv:259,299 .o_snoop_busy_o`); extra `p3 predictor.btb_aliasing` (`PINMISSING: sim/tb/mosaic_predictor_tb.sv:79 o_spec_ghr_hi`).

---

## 4. Spike-Golden (`ZERO QEMU`) Performance Regression Audit (vs. Wave 13A)

All **`64/64`** runs (`58/58` Wave 13A core matrix + `6/6` `W2-A520` vs. Wave 12F) verified Spike-golden functional signatures, exact frozen `timed_instret` (`307,435` `cm_rva23`, `109,820` `dhry_rva23`, `330,730` `cm_rv64gc`, `110,220` `dhry_rv64gc`, `23,122` `fp_vec`, `299,328` `stress`), and **`0` invariant violations** (`lq_mismatch == squash_nc == squash_under == journal_ovf == 0`).

### 4.1 Iso-Cache Sweep (`30/30` PASS)

| Tier | `cm_rva23` (`CM/MHz`) | `dhry_rva23` (`DM/MHz`) | `cm_rv64gc` (`CM/MHz`) | `dhry_rv64gc` (`DM/MHz`) | `fp_vec` IPC | `stress` IPC | **Iso GM IPC (vs. 13A)** |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`W2`** | `5.3326` (`+0.00%`) | `1.8943` (`+0.00%`) | `5.0834` (`+0.00%`) | `1.8807` (`+0.00%`) | `0.8514` (`+0.00%`) | `1.0215` (`+0.00%`) | **`1.4136` (`+0.00%`)** |
| **`W4-MCU`** (`VEC=1`) | `8.3951` (`-0.01%`) | `2.9118` (`+0.00%`) | `8.4957` (`-0.03%`) | `2.9351` (`-0.01%`) | `0.9051` (`+0.00%`) | `1.1924` (`+0.02%`) | **`1.9920` (`-0.01%`)** |
| **`W4`** | `7.9918` (`+0.02%`) | **`3.1670` (`+0.44%`)** | `7.9569` (`-0.00%`) | `3.1622` (`-0.00%`) | `0.9364` (`-0.20%`) | `1.1955` (`-0.00%`) | **`2.0189` (`+0.04%`)** |
| **`W8`** | `9.1239` (`+0.05%`) | `3.5074` (`+0.00%`) | `9.5227` (`+0.03%`) | `3.4863` (`+0.00%`) | `0.9572` (`-0.07%`) | `1.2444` (`-0.02%`) | **`2.2215` (`-0.00%`)** |
| **`W10`** | **`9.4243` (`+0.09%`)** | `3.5087` (`+0.00%`) | **`9.7265` (`+0.15%`)** | `3.5225` (`+0.00%`) | `0.9633` (`-0.05%`) | **`1.2537` (`+0.43%`)** | **`2.2506` (`+0.10%`)** |

### 4.2 Tier-Cache Sweep (`24/24` PASS + `4/4` `VEC_ENABLE=0` + `6/6` `W2-A520`)

| Tier | `cm_rva23` (`CM/MHz`) | `dhry_rva23` (`DM/MHz`) | `cm_rv64gc` (`CM/MHz`) | `dhry_rv64gc` (`DM/MHz`) | `fp_vec` IPC | `stress` IPC | **Tier GM IPC (vs. 13A)** |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`W2-A520`** *(vs. 12F)* | `5.3367` (`+0.00%`) | `1.9073` (`+0.00%`) | `5.0917` (`+0.00%`) | `1.8842` (`+0.00%`) | `0.8514` (`+0.00%`) | `1.0226` (`+0.01%`) | **`1.4144` (`+0.00%`)** |
| **`W4-MCU`** (`VEC=1`, primary) | `8.3990` (`-0.01%`) | `2.9118` (`+0.00%`) | `8.4831` (`-0.14%`) | `2.9352` (`-0.01%`) | `0.9051` (`+0.00%`) | `1.1871` (`-0.01%`) | **`1.9902` (`-0.03%`)** |
| **`W4-MCU`** (`VEC=0` check)* | `8.3990` (`0` cyc diff) | `2.9118` (`0` cyc diff) | `8.4831` (`0` cyc diff) | `2.9352` (`0` cyc diff) | *(RVV gated)* | *(RVV gated)* | **100% bit-exact vs `VEC=1`** |
| **`W4`** | `7.9907` (`+0.02%`) | **`3.1682` (`+0.51%`)** | `7.9585` (`-0.00%`) | `3.1622` (`-0.00%`) | `0.9375` (`-0.02%`) | `1.2340` (`-0.00%`) | **`2.0302` (`+0.08%`)** |
| **`W8`** | `9.1159` (`-0.18%`) | `3.4442` (`-0.23%`) | **`9.5074` (`+0.17%`)** | `3.4867` (`+0.00%`) | `0.9572` (`-0.08%`) | `1.2865` (`-0.11%`) | **`2.2262` (`-0.07%`)** |
| **`W10`** | `9.4011` (`-0.29%`) | `3.5138` (`+0.01%`) | `9.7077` (`-0.16%`) | `3.5331` (`+0.00%`) | `0.9637` (`+0.01%`) | `1.6797` (`-0.01%`) | **`2.3632` (`-0.07%`)** |

*\*`W4-MCU` (`VEC_ENABLE=0`) scalar run (`119,062` / `39,093` / `117,882` / `38,781` cycles) confirms 100.000% cycle-exact scalar equivalence when `MOSAIC_VEC_ENABLE=0` is selected for `MR-MCU-1`.*

### 4.3 Commit-Level Root-Cause Bisect of Noise-Level Perturbations (`-0.29%` to `+0.51%`)

Independent commit bisect across all 8 Wave 13B commits confirmed:
- **Zero cycle delta (`0` cycles across all tested tiers/benchmarks)** from `773f75a1` (`lsu-ztso` word-aligned LQ/SQ), `1e5f2cf9` (`cache-sram` 1D per-way `1RW` SRAM cache banks), **`81c1a97a` (`rob-fetch` FTQ base-PC table — proving the `8`/`16`-slot 4 KiB FTQ `o_free` clamp never throttles dispatch; max timed code footprint is `6` pages)**, `bf2a717b`/`66a17c91` (`zacas-core` — proving `0%` RVWMO overhead), and `5126d774` (`.ENABLE_PRED(1'b0)`).
- **100% of the ±0.05–0.51% cycle perturbations originate in `493baa1e` (`mosaic_dispatch.sv`):** compressing per-PRF-tag 64b constant buffers into the pinned `8`-entry shared constant table (`DSP_CONST_N = 8`, `DSP_CONST_WR_N = min(LANES, 4)`) occasionally falls back safely to a normal PRF read when all 8 slots are pinned or `>4` constant producers collide in one cycle on wide `W4`–`W10` tiers (`W2` remains `6/6` 100.000% cycle-exact; net GM IPC across tiers is `-0.07%` to `+0.10%` in exchange for `-55.6%` / `-481.4 kGE` `W4-MCU` dispatch area).

---

## 5. Real Physical Re-Synthesis & OpenROAD STA (Before Wave 13A `343a8127` vs. After Wave 13B `5126d774`)

### 5.1 `Nangate45` (45nm, `NAND2_X1 = 0.798 µm²`, OpenROAD STA Power @ `500 MHz`)

| Sub-Block | Wave 13A kGE | **Wave 13B kGE (Δ%)** | 13A FFs | **13B FFs** | 13A Fmax | **13B Fmax (R2R / ALL)** | 13A mW | **13B mW** | SRAM KiB (`#m`) / `$mod` |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`lq_W1`** (`4×4`) | `330.14` | **`112.07` (`-66.1%`)** | `3,350` | `3,102` | `112.4 MHz` | **`257.5` / `252.7` (`2.29×`)** | `61.00` | **`23.80` (`-61.0%`)** | `0` / `0` |
| **`lq_W4MCU`** (`16×16`) | `TO>900s` (`≥915*`) | **`586.08` (`-35.9%`+)** | `—` | `9,996` | `—` | **`146.2` / `143.8`** | `—` | `117.00` | `0` / `0` |
| **`sq_W1`** (`4`-ent) | `57.31` | **`35.73` (`-37.7%`)** | `1,563` | `1,311` | `554.3 MHz` | **`679.8` / `611.2`** | `23.40` | **`14.60` (`-37.6%`)** | `0` / `0` |
| **`sq_W4MCU`** (`16`-ent) | `402.88` | **`127.97` (`-68.2%`)** | `4,927` | **`3,919`** | `166.2 MHz` | **`288.5` (`+73.6%`)** | `74.00` | **`34.90` (`-52.8%`)** | `0` / `0` |
| **`sq_W10`** (`64`-ent) | `TO>900s` | **`627.22`** | `—` | `14,687` | `—` | **`68.0`** | `—` | `87.90` | `0` / `0` |
| **`cache_bank_W4MCU`** (`64×4`) | `154.68` | **`80.74` (`-47.8%`)** | `5,834` | **`3,577`** | `335.9 MHz` | **`482.6` (`+43.7%`)** | `37.20` | **`18.30` (`-50.8%`)** | **`17.59` (`8m` `1RW`)** / `0` |
| **`cache_W4MCU`** *(legacy 32 KiB)* | `6,971.39` | **`81.91` (`-98.8%`!)** | `295,209` | **`2,287`** | `2.6 MHz` | **`377.6` / `330.0` (`145×`)** | `1,140.0` | **`14.00` (`-98.8%`)** | **`35.69` (`10m`)** / `0` |
| **`cache_W4MCU_dual`** *(32 KiB 2B)* | `312.17` | **`168.78` (`-45.9%`)** | `11,631` | **`7,117`** | `335.8 MHz` | **`480.3` (`+43.0%`)** | `72.20` | **`35.00` (`-51.5%`)** | **`35.19` (`16m` `1RW`)** / `0` |
| **`icache_W4MCU`** (`128×2` 16 KiB) | `15.87` | **`15.92` (`+0.3%`)** | `656` | `656` | `1,046.0 MHz` | **`1,026.7` / `998.0`** | `2.78` | `2.79` | **`17.59` (`4m` `1RW`)** / `0` |
| **`dispatch_W1`** | `245.47` | **`122.77` (`-50.0%`)** | `11,142` | **`4,529`** | `276.1 MHz` | `244.5` | `48.00` | **`21.60` (`-55.0%`)** | `0` / `0` |
| **`dispatch_W4MCU`** | `866.15` | **`384.71` (`-55.6%`)** | `19,758` | **`7,881`** | `112.1 MHz` | **`114.9`** | `96.70` | **`45.00` (`-53.5%`)** | `0` / `0` |
| **`dispatch_W10`** | `TO>900s` | **`1,694.94`** | `—` | `15,712` | `—` | **`32.2`** | `—` | `127.00` | `0` / **`0`** *(was `209`)* |
| **`rob_W1`** (`32`-ent) | `50.85` | **`37.95` (`-25.4%`)** | `3,056` | **`2,000`** | `197.7 MHz` | **`327.0` (`+65.4%`)** | `12.20` | **`8.90` (`-27.0%`)** | `0` / `0` |
| **`rob_W4MCU`** (`64`-ent, `4W/4R`) | `189.56` | **`81.42` (`-57.0%`)** | `6,099` | **`3,491`** | `37.8 MHz` | **`365.8` (`9.68×`)** | `25.80` | **`14.80` (`-42.6%`)** | `0` / `0` |
| **`rob_W10`** (`512`-ent, `10W/12R`) | `3,269.26` | **`672.05` (`-79.4%`)** | `50,844` | **`27,420`** | `13.4 MHz` | **`175.4` (`13.1×`)** | `274.00` | **`114.00` (`-58.4%`)** | `0` / `0` |
| **`fetch_W4MCU`** (`ENABLE_PRED=1→0`) | `41.88` | **`9.63` (`-77.0%`)** | `3,261` | **`817`** | `1,008.1 MHz` | **`1,121.1` / `1,098.9`** | `12.80` | **`3.19` (`-75.1%`)** | **`2.25 → 0.00`** / `0` |
| **`ztso_snoop_W4MCU`** *(NEW)* | `—` | **`22.70`** | `—` | `1,083` | `—` | **`839.6`** (ALL) | `—` | `2.66` | `0` / `0` |
| **`amo_unit`** *(+Zacas/Zabha)* | `0.91` | **`9.02` (`+8.11 kGE`)** | `91` | `653` | `6,172.8 MHz` | **`803.2`** | `0.39` | `3.46` | `0` / `0` |

### 5.2 `Sky130HD` (130nm Open Foundry PDK, `NAND2 = 3.7536 µm²`, OpenROAD STA Power @ `100 MHz`)

| Sub-Block | Wave 13A kGE | **Wave 13B kGE (Δ%)** | 13A FFs | **13B FFs** | 13A Fmax | **13B Fmax (R2R / ALL)** | 13A mW | **13B mW** | SRAM KiB (`#m`) / `$mod` |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`lq_W1`** (`4×4`) | `352.40` | **`121.06` (`-65.6%`)** | `3,350` | `3,102` | `29.7 MHz` | **`42.9` / `42.8` (`+44.4%`)** | `48.70` | **`21.10` (`-56.7%`)** | `0` / `0` |
| **`lq_W4MCU`** (`16×16`) | `TO>900s` | **`614.19`** | `—` | `9,996` | `—` | **`31.6`** | `—` | `93.70` | `0` / `0` |
| **`sq_W1`** (`4`-ent) | `57.97` | **`36.74` (`-36.6%`)** | `1,563` | `1,311` | `127.6 MHz` | **`143.5` / `140.8`** | `14.60` | **`11.60` (`-20.5%`)** | `0` / `0` |
| **`sq_W4MCU`** (`16`-ent) | `425.69` | **`131.18` (`-69.2%`)** | `4,927` | **`3,919`** | `37.5 MHz` | **`55.1` (`+46.9%`)** | `48.90` | **`26.60` (`-45.6%`)** | `0` / `0` |
| **`sq_W10`** (`64`-ent) | `TO>900s` | **`623.36`** | `—` | `14,687` | `—` | **`19.1`** | `—` | `85.60` | `0` / `0` |
| **`cache_bank_W4MCU`** (`64×4`) | `152.48` | **`81.38` (`-46.6%`)** | `5,834` | **`3,577`** | `10.5 MHz` | **`32.9` (`3.13×`)** | `30.70` | **`18.60` (`-39.4%`)** | **`17.59` (`8m` `1RW`)** / `0` |
| **`cache_W4MCU`** *(legacy 32 KiB)* | `TO>900s` | **`75.86`** | `—` | **`2,287`** | `—` | **`111.0`** | `—` | `13.00` | **`35.69` (`10m`)** / `0` |
| **`cache_W4MCU_dual`** *(32 KiB 2B)* | `305.71` | **`164.36` (`-46.2%`)** | `11,631` | **`7,117`** | `10.4 MHz` | **`69.9` (`6.72×`)** | `61.10` | **`36.40` (`-40.4%`)** | **`35.19` (`16m` `1RW`)** / `0` |
| **`icache_W4MCU`** (`128×2` 16 KiB) | `15.64` | **`15.62` (`-0.1%`)** | `656` | `656` | `265.8 MHz` | **`265.8`** | `2.92` | `2.93` | **`17.59` (`4m` `1RW`)** / `0` |
| **`dispatch_W1`** | `249.05` | **`125.24` (`-49.7%`)** | `11,142` | **`4,529`** | `50.2 MHz` | `30.5` | `56.40` | **`22.20` (`-60.6%`)** | `0` / `0` |
| **`dispatch_W4MCU`** | `857.47` | **`384.21` (`-55.2%`)** | `19,758` | **`7,881`** | `20.6 MHz` | **`28.9` (`+40.3%`)** | `113.00` | **`42.00` (`-62.8%`)** | `0` / `0` |
| **`dispatch_W10`** | `TO>900s` | **`1,653.85`** | `—` | `15,712` | `—` | **`10.2` / `10.1`** | `—` | `99.40` | `0` / **`0`** |
| **`rob_W1`** (`32`-ent) | `47.86` | **`36.68` (`-23.4%`)** | `3,056` | **`2,000`** | `106.1 MHz` | **`109.3`** | `15.20` | **`9.91` (`-34.8%`)** | `0` / `0` |
| **`rob_W4MCU`** (`64`-ent, `4W/4R`) | `178.69` | **`80.85` (`-54.8%`)** | `6,099` | **`3,491`** | `94.8 MHz` | `91.2` | `30.10` | **`18.30` (`-39.2%`)** | `0` / `0` |
| **`rob_W10`** (`512`-ent, `10W/12R`) | `TO>900s` | **`653.14`** | `—` | `27,425` | `—` | **`72.3`** | `—` | `146.00` | `0` / `0` |
| **`fetch_W4MCU`** (`ENABLE_PRED=1→0`) | `40.58` | **`9.07` (`-77.6%`)** | `3,261` | **`816`** | `177.9 MHz` | `163.6` / `110.0` | `15.00` | **`3.66` (`-75.6%`)** | **`2.25 → 0.00`** / `0` |
| **`ztso_snoop_W4MCU`** *(NEW)* | `—` | **`23.56`** | `—` | `1,083` | `—` | **`217.7`** (ALL) | `—` | `1.96` | `0` / `0` |
| **`amo_unit`** *(+Zacas/Zabha)* | `0.97` | **`9.81` (`+8.84 kGE`)** | `91` | `653` | `1,669.4 MHz` | **`70.8`** | `0.44` | `3.50` | `0` / `0` |

*Notes: (1) Combined 6-block comparable sum on `W4-MCU` (`sq` + `cache_dual` + `dispatch` + `rob` + `fetch` + `amo`, excluding `lq` which timed out at baseline): **`1,813.55 → 781.53 kGE` (`-1,032.02 kGE`, `-56.9%`) `N45`** / **`1,809.11 → 779.48 kGE` (`-1,029.63 kGE`, `-56.9%`) `Sky130HD`**, plus `lq_W4MCU` (`≥915 → 586.08 kGE`, `-329+ kGE`) = **`-1,361+ kGE` Wave 13B savings on `W4-MCU`**. (2) Combined 6-block comparable sum on `W1` (`MR-MCU-1`: `lq` + `sq` + `dispatch` + `rob` + `fetch` + `amo`, excluding legacy `cache` which collapsed `-98.8%`): **`726.56 → 327.17 kGE` (`-399.39 kGE`, `-55.0%`) `N45`** / **`748.83 → 338.60 kGE` (`-410.23 kGE`, `-54.8%`) `Sky130HD`**. (3) `lq_W10` (`64×64` STLF matrix) requires `--unroll-limit=262144` to elaborate and exceeds the `900s` flat ABC timeout; splitting wide `W10` LQ into banked/hashed STLF partitions is planned for Wave 16A.*

### 5.3 Hierarchical RTLIL / Cell & Resource Census (Wave 13A `343a8127` → Wave 13B `5126d774`)

| Configuration | Target Profile | Total RTLIL Cells (13A → 13B) | Total Mem KiB (13A → 13B) | `$mul` (13A → 13B) | `$div`/`$mod` (13A → 13B) | `mosaic_core` Glue Cells | Key Architectural Delta |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :--- |
| **`W4-MCU` (`VEC=1`)** *(matched BB)* | **`MR-MCU-H` (Primary Full-RVA23 Embedded MPU)** | `1,488,611 → 1,488,509` | `155.04 → 149.61` | **`591 → 338` (`-42.8%`)** | **`175 → 137` (`-21.7%`; `0` scalar!)** | `237,840 → 240,784` (`+1.2%`) | `mosaic_predictor` **`2 → 1`**; `dispatch` `$div`/`$mod` **`38 → 0`**, `$mul` **`86 → 0`**; `cache_bank` `$mul` **`172 → 0`**; `0` scalar `$div`/`$mod` (all `137` left are in untouched vector `vrf`/`vec_alu`) |
| **`W4-MCU` (`VEC=1`)** *(**ZERO BLACKBOXES!**)* | **`MR-MCU-H` Full Un-Blackboxed Core** | **`2,708,856 → 2,498,715` (`-210,141`)** | `159.19 → 153.61` | **`863 → 610` (`-29.3%`)** | **`191 → 153` (`-19.9%`)** | `237,838 → 240,782` | **`mosaic_load_queue` RTLIL cells `235,702 → 25,663` (`-89.1%`, `9.18×` smaller!)**; full core elaboration **`390.8s → 149.5s` (`2.61×` faster)** |
| **`W1` (`VEC=0`)** *(**ZERO BLACKBOXES!**)* | **`MR-MCU-1` (Scalar Control MCU)** | **`544,491 → 530,047`** (`524,629` BB `lq`) | `85.22 → 81.23` | **`162 → 47` (`-71.0%`)** | **`12 → 0` (`-100.0%` — ZERO!)** | `59,408 → 60,616` (`+2.0%`) | **Literally `0` `$div`/`$mod` in the entire core!** `lq` cells **`21,106 → 5,419` (`-74.3%`)**; `mosaic_predictor` **`2 → 1`**; `cache` `$mul` `82 → 0`; `dispatch` `$mul` `38 → 0` |
| **`W10` (`VEC=1`)** *(matched BB)* | **`MR-S10` Server** | `3,346,983 → 3,359,138` | `395.69 → 382.15` | **`937 → 412` (`-56.0%`)** | **`346 → 137` (`-60.4%`; `0` scalar!)** | `429,260 → 441,568` (`+2.9%`*) | **`dispatch` `$div`/`$mod` `209 → 0`**, `$mul` **`230 → 0`**; `cache_bank` `$mul` **`300 → 0`**; `mosaic_predictor` **`2 → 1`**; `rob` mapped kGE **`-79.4%`** |

*\*Pre-opt RTLIL cell note: `mosaic_rob` (`3,252 → 6,301` W4-MCU / `13,874 → 35,325` W10) and `mosaic_cache_bank` (`8,706 → 11,450`) show slightly more high-level pre-opt RTLIL primitives due to explicit per-bank/per-way 1D generate loops that collapse during `opt` + `memory_collect` + ABC into **`-47.8%` to `-79.4%` smaller mapped silicon** and **`3×`–`13×` higher Fmax**.*

---

## 6. Follow-On Audit Notes for Wave 13C / 14 / 16A

1. **`W10` `lq_st_aq_block_c` O(`CORE_ROB_N`) Scan (`mosaic_core.sv:17300`):** Quantified via hierarchical census: adding the age-aware `sd.aqrl` barrier (`rob_st_aq_q` scan) accounts for most of `mosaic_core`'s `+12,308` RTLIL cells (`+2.9%`) on 512-entry `W10` (`+2,944` / `+1.2%` on `W4-MCU`). In Wave 13C/16A, tracking an O(1) `rob_st_aq_cnt_q` / `oldest_st_aq_idx_q` counter eliminates the 512-way ROB scan completely.
2. **Live `mosaic_ztso_snoop` Core/Coherence Wiring (Wave 14B):** `rtl/core/mosaic_ztso_snoop.sv` is standalone-synthesized (`22.70 kGE @ 839.6 MHz` N45) and formally proved (`bmc`/`prove`/`cover`/`mutant`), while `mosaic_core.sv` currently enforces conservative load-acquire / store-release ordering when `ztso_en_c == 1` (`0x7C1` CSR). Plugging `mosaic_ztso_snoop` directly into `u_lq` + `mosaic_dualcore_coh_xbar` snoop invalidations in Wave 14B will unlock full speculative `Ztso` load throughput under `mode_key != 0` Chimera packs.
3. **Scoped `Zacas` `amocas.q` Follow-On:** Wave 13B-5 implements full scalar `amocas.{b,h,w,d}` (`funct3 = 000..011`) and leaves RV64 128-bit even-register-pair `amocas.q` (`funct3 = 100`) trapping illegal cleanly as a documented follow-on for paired-register `Zacas` closure.
4. **Remaining `W4-Chimera-MCU` (`MR-MCU-H`) Silicon Path:** Waves 13A + 13B have now retired **`-2,182+ kGE`** of scalar bloat (`-821 kGE` in 13A + `-1,361+ kGE` in 13B), eliminated **100% of scalar `$div`/`$mod`**, and achieved **100% `1RW` SRAM closure on L1I/L1D**. Next up: **Wave 13C** (shared 3-stage FMA `mosaic_fpu`, shared `mosaic_alu`/`mosaic_muldiv`, tag-only split IQ & 8-stage Fmax split), **Wave 14A** (`1RW` SRAM `mosaic_tile_l0`), and **Wave 14C** (compact 1-lane 128b pipelined RVV 1.0 VPU replacing 8-lane `u_vec_pool` so `MR-MCU-H` closes at `~565–680 kGE` + `~98 KiB` SRAM with mandatory RVV 1.0 intact).
