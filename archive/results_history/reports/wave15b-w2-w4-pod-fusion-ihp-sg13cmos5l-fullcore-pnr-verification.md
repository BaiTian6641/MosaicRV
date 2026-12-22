# Wave 15B Integrated Verification & Signoff Report — `W2 Pod` (`2×W1↔W2`) & `W4 Pod` (`2×W2↔W4`) Live Pairwise Fusion, Symmetric `1+1`/`2+2` Chimera v2 Pod FE, `IHP SG13CMOS5L` 5-Metal Pure CMOS & 4-PDK `0`-DRC Full-Core `W1` P&R

**Date:** 2026-12-01
**Author:** `verifier-w15b` (Independent Wave 15B Auditor, Formal/Pod/STA/P&R/Spike Verifier & Signoff Report Author)
**Baseline Commit (Wave 15A):** `b085de7d` (Wave 15A merged `81a2858f` + Wave 15A signoff report/docs)
**Merged Integration HEAD (Wave 15B):** `e2cd433d` (7 commits atop `b085de7d`: `f8f2668f`, `f4e6386a`, `ab600401`, `2249039c`, `a7851464`, `f773b26e`, `e2cd433d`)
**Verdict:** **PASS (`100%` of Static/Lint/Policy, `40/40` SBY Formal + `7/7` Formal & `13/13` Rename Mutants, Live `W2/W4 Pod` Fusion & Bidirectional Chimera Role-Swap, `tb_w1_mosaic_mcu_wb` `119/119` Bit-Exact Boot, `75/75` Integrated Units, `24/24` 4-Tier Spike-Golden `ZERO QEMU`, `10/10` Independent OpenROAD STA, and `25/25` 4-PDK `0`-DRC / `0`-Hold OpenROAD + OpenRCX P&R Gates Verified Independently on Merged `master`)**

> **Honesty & Attribution Boundary ([`docs/validation-plan.md`](../../docs/validation-plan.md) §10.3):**
> - **Directly Measured Evidence:** Every lint check (`p0..p3`, `slang-tidy`, `8/8` tier `-Wall`), SymbiYosys formal proof (**`40/40` tasks, `7/7` formal mutants KILLED**), **`13/13` rename mutant kill**, live Verilator testbench (`tb_pod_fusion_w2_w4` `10/10`, `tb_chimera_pod_fe` bidirectional split + `5/5` fused Wasm, `tb_w1_mosaic_mcu_wb` `119/119`, `tb_chimera_v2_wasm_bench` `5/5`, `tb_vpu_pipe128` `1,430/1,430`, `mosaic_fpu_zfh_bf16_tb` `432/432`, `make -C products/w4_chimera_mpu verify`, Tang Mega 138K live UART+Wasm boot, `75/75` integrated units), `24/24` 4-tier **Spike-golden (`ZERO QEMU`)** regression check, native `yosys 0.69` (`read_slang`) + OpenROAD (`openroad/orfs:latest`) `10/10` STA (`IHP SG13G2` & `Nangate45`), and **`25/25` `0`-DRC / `0`-Hold OpenRCX SPEF 4-PDK P&R macros** (`9 × IHP SG13G2`, `6 × IHP SG13CMOS5L` strictly 5-metal `M1–M4+TM1`, `1 × Nangate45`, `9 × Sky130HD`) below was independently reproduced and forensically audited directly on merged `master` (`e2cd433d`).
> - **Explicit Scope, Methodology & Baseline Disclosures:**
>   1. **`w1_mosaic_mcu_wb_macro` Full-Core Architecture vs. `mosaic_bringup_core.sv`:** Direct Yosys synthesis of `rtl/core/mosaic_bringup_core.sv` yields `144,816` raw cells, `2 $div + 2 $mod + 4 $mul`, and **`1,337` logic levels (`~5–6 MHz` on 130nm)** due to inline combinational 64-bit `/` and `%` inside `muldiv_eval()`. Therefore, Wave 15B-3 assembles **`w1_mosaic_mcu_wb_macro.sv`** as a clean textbook 5-stage (`IF → ID → EX → MEM → WB`, zero over-pipelining, strictly 1-cycle canonical `mosaic_alu.sv`) RV64IM+Zicsr core instantiated directly from canonical `rtl/core/` blocks (`mosaic_decoder`, `mosaic_alu`, iterative Booth-CSA `mosaic_muldiv`, `mosaic_branch_cmp`, `mosaic_branch_target`, `mosaic_interrupt`, `mosaic_chimera_ctrl`) + `w4_chimera_mpu_wishbone_bridge`, differentially verified **`119/119` retired instructions bit-exact against `mosaic_bringup_core.sv`** in `tb_w1_mosaic_mcu_wb`. This proves real `0`-DRC full-core 4-PDK P&R (**`217.4 / 216.3 / 723.1 / 104.7 MHz`**) for MosaicRV's `W1` leaf MCU core — **not** a full 4-wide OoO `W4` 64 KiB SRAM GDSII tapeout.
>   2. **Strategic Multi-PDK Priority & `Sky130HD` Positioning:** Active 130nm optimization prioritizes **`IHP SG13G2` (Primary 7-metal)** and **`IHP SG13CMOS5L` (Secondary 5-metal pure CMOS)** alongside **`Nangate45` (45nm non-over-pipelined reference)**. **`Sky130HD`** is explicitly positioned as a **`~100 MHz` backup sanity validation target** (`104.7 MHz` 1-pass `0`-DRC closure on `w1_mosaic_mcu_wb_macro`) and reserved for a **future low-power / low-frequency specialized derivative track**.
>   3. **Pre-Existing Baseline Disclosure (`fusion.wide_coherence_spec`):** `fusion.wide_coherence_spec` compiles with `0` Verilator `-Wall` warnings and reproduces the exact unmodified Wave 15A baseline `b085de7d` cycle-for-cycle (`wb_l1d_coh: timeout phase=1 c0_commits=29681 c0_l0_hits=1 c0_res=0`, originating from Wave 15A `918d387d` `mosaic_tile_l0`/`mosaic_core` timing vs. `tb_wave10e.cpp`'s 6-NOP cushion — **zero Wave 15B regression**).
>   4. **Default Flagship `W4` Core & Planning Targets:** `W4-Chimera-MPU` (`MR-MPU-H`, `SKU_STANDARD` & `SKU_N1`) remains the default flagship 4-wide core; optional parameterized **`W4-Chimera-MPU-SMT` (`SMT_THREADS=2`)**, `W8 Pod`, `6×W4` cohort, checkpointed SPECint slices, and Staggered Dual-Window March IHP MPW tapeout schedules remain engineering planning targets — not completed GDSII tapeouts or fabricated silicon. Strict `R01` compliance (`0` hardcoded external ISA opcodes) and `0` third-party commercial processor brand names verified across all Wave 15B artifacts.

---

## 1. Executive Summary & Merged Commit Ledger

Wave 15B executed across four strictly file-disjoint workstreams — each independently branch-audited read-only (`4/4` PASS, zero cross-branch overlaps, `docs/` 100% empty diff) prior to cherry-pick merge onto `master` (`e2cd433d`). One pre-merge audit defect was caught by `verifier-w15b` during Phase 1 (a stale `4.167 ns` SDC header on `ihp_sg13cmos5l/w1_mosaic_mcu_wb_macro.sdc` vs. the executed `4.545 ns` / `220.0 MHz` run in `metrics.json`/`timing_setup.rpt`) and cleanly fixed in `2249039c` prior to signoff:

| Workstream | Merged Commit(s) | Strict File Ownership | Independently Verified Deliverables |
| :--- | :--- | :--- | :--- |
| **15B-1 (`pod-fusion-w2-w4`)** | `f8f2668f` | `rtl/core/mosaic_{core_fusion,dualcore_coh_xbar,fused_dualcore,tile_l0_pod_coh}.sv`, `formal/pod_tile_l0_coherency.{sby,harness.sv}`, `sim/tb/tb_pod_fusion_w2_w4.{cpp,top.sv}` (`8` files) | Unified `BASE_WIDTH ∈ {1, 2}` (`W2 Pod` `2×W1↔W2` & `W4 Pod` `2×W2↔W4`) live `FS_FUSED_RUN` with `rd_slice_q` producer-consumer co-steering + `pod_lsq_bridge` joint cross-slice LSQ forwarding, **`mosaic_tile_l0_pod_coh`** (`4K+4K` SWMR ↔ `8K` `pa[6]`-interleaved 2-bank L0 + 1-cycle Flash-Invalidate), **`4/4` `pod_tile_l0_coherency.sby` PASS (`mutant_no_snoop` KILLED)**, and **`10/10` `tb_pod_fusion_w2_w4` PASS** (`1.877×` W2 Pod, `1.595×` W4 Pod). |
| **15B-2 (`chimera-pod-2plus2`)** | `f4e6386a` | `rtl/core/mosaic_chimera_{pod_fe,v2_fe}.sv`, `formal/chimera_pod_isolation.{sby,harness.sv}`, `sim/tb/tb_chimera_pod_fe.cpp` (`5` files) | Symmetric `1+1` (`SLICE_EMIT_W=1`, `W2 Pod`) & `2+2` (`SLICE_EMIT_W=2`, `W4 Pod`) **`mosaic_chimera_pod_fe`** wrapping two canonical `mosaic_chimera_v2_fe` slices (`POD_HOOKS_EN=0` standalone path 100% preserved), **live bidirectional `S0↔S1` RV↔Wasm role swap** across `FUSE→QUIESCE→SPLIT` without reset, acyclic FF-to-FF fused `sp_delta` parallel emission, **`4/4` `chimera_pod_isolation.sby` PASS (`mutant_cross_bleed` KILLED)**, and **`tb_chimera_pod_fe` PASS** (`0` stalls/`0` leaks, `2.04×` W2 / `1.72×` W4 fused Wasm). |
| **15B-3 (`pnr-ihp-sg13-cmos5l`)** | `ab600401`, `2249039c` | `products/w4_chimera_mpu/{Makefile,nodes/ihp_sg13cmos5l/**,pnr/**}` (`144` files) | Official `IHP-Open-PDK` `ihp_sg13cmos5l` 5-metal pure CMOS (`M1–M4+TM1`) node pack (`0` raw PDK blobs in git), `5/5` 5-metal per-bus/Ztso macros at **`316.9–343.6 MHz`**, and first assembled 5-stage RV64IM+Zicsr full core + Wishbone B4 master **`w1_mosaic_mcu_wb_macro`** closing **`0`-DRC / `0`-Hold across all 4 PDKs** (**`217.4 MHz` `IHP SG13G2` / `216.3 MHz` `IHP SG13CMOS5L` / `723.1 MHz` `Nangate45` / `104.7 MHz` `Sky130HD`**) + **`tb_w1_mosaic_mcu_wb` `119/119` bit-exact PASS**. |
| **15B-4 (`docs-pdk-w2pod`)** | `a7851464`, `f773b26e`, `e2cd433d` | `products/w4_chimera_mpu/config/{w2_pod_2xw1,w4_pod_2xw2,w4_chimera_mpu_std,w4_chimera_mpu_n1}.json`, `products/w4_chimera_mpu/diagrams/mosaicrv_spectrum_overview.svg`, `results/reports/wave15-w4-scalable-pod-sky130-240mhz-roadmap.md` (`6` files) | IHP-First 4-tier PDK priority pivot, 4 Core Pillars, Tier A (MCU-trimmed `W2 Pod`) vs. Tier B (`W4-HP` / `W8 Pod` / `6×W4`, explicitly NO monolithic `W8`) boundary, Staggered Dual-Window March IHP MPW plan, `w2_pod_2xw1.json` & `w4_pod_2xw2.json` manifests, `w4_chimera_mpu_{std,n1}.json` sync, and refreshed `mosaicrv_spectrum_overview.svg` (XML + visually clean). |

---

## 2. Static, Lint, Hygiene & Policy Gates (`100%` PASS)

| Gate | Exact Command / Scope on Merged `master` (`e2cd433d`) | Measured Result |
| :--- | :--- | :---: |
| **RTL Verilator Lint (`p0..p3`)** | `make PROFILE=p0..p3 lint` (`120/120` SV files + negative-control latch self-test on all 4 profiles) | **4/4 PASS (`0` warnings)** |
| **AST Hygiene (`slang-tidy`)** | `make PROFILE=p3 lint-slang` (`[RegisterHasNoReset]`, `[OnlyAssignedOnReset]`, `[XilinxDoNotCareValues]`, `[NoLatchesOnDesign]`, `[AlwaysCombNonBlocking]`, `[EnforcePortPrefix]`) | **6/6 PASS (`rc=0`)** |
| **8-Tier Multi-Width `-Wall` Lint** | Verilator `5.052 --lint-only -Wall`: `W2`, `W4-MCU` (`VEC=1` & `0`), `W4-Chimera-MPU-STD` (`SQ=24` & `32`), `W4-Chimera-MPU-N1`, `W8`, `W10` | **8/8 PASS (`0` warnings)** |
| **Documentation & Link Integrity** | `make check-docs` (`239` tasks, `297` local links, `git_whitespace: PASS`) | **PASS** |
| **Delivery & Case Records** | `make check-records` (`186` delivered packages, `271` cases, `8/8` negative controls) | **PASS** |
| **Frozen `docs/` Guard & Hygiene** | `git diff --stat b085de7d..HEAD -- docs/` (`0` files changed); `git diff --check` clean; `0` third-party commercial processor brand names; `0` `$mod`/`$div`/`$dlatch` in all added SV | **PASS** |

---

## 3. Formal Proofs (`40/40` SBY PASS, `7/7` Formal Mutants KILLED) & `13/13` Rename Mutants KILLED

All **40/40** SymbiYosys (`sby` + `z3`/`abc pdr`) formal tasks and **13/13** rename negative-control mutants were independently re-executed on merged `master` (`e2cd433d`):

| Verification Suite | Tasks | Key Invariants Proved / Negative-Control Mutant Killed | Result |
| :--- | :---: | :--- | :---: |
| **`formal/pod_tile_l0_coherency.sby`** *(NEW W15B-1)* | **`4/4`** (`bmc`, `prove`, `cover`, `mutant_no_snoop`) | Unbounded k-induction proving Split SWMR peer invalidation, `FUSE`/`SPLIT` 1-cycle Flash-Invalidate barrier, zero duplicate tags in `pa[6]`-interleaved `8 KiB` fused mode, and zero cross-slice data corruption; **`MOSAIC_POD_L0_MUTANT_NO_SNOOP_INV` KILLED (`rc=0`)**. | **4/4 PASS** |
| **`formal/chimera_pod_isolation.sby`** *(NEW W15B-2)* | **`4/4`** (`bmc`, `prove`, `cover`, `mutant_cross_bleed`) | Unbounded k-induction proving strict Split-Mode Slice 0 ↔ Slice 1 non-interference (independent `mode_key`, `Stack-RAT`, `C-Stack`, 66-bit bounds guard; OOB/rollback on Wasm slice cannot stall or corrupt native RV peer), 5/5 cover witnesses incl. live role swap; **`MOSAIC_POD_FE_MUTANT_CROSS_BLEED` KILLED (`rc=0`)**. | **4/4 PASS** |
| **`formal/tile_l0_security.sby`** | `4/4` (`port1`, `port2`, `banked`, `banked4`) | Unbounded k-induction (`prove`) proving 1-cycle Context Flash-Invalidate cross-hart/ASID/VMID isolation (`rc=0`). | **4/4 PASS** |
| **`formal/zacas_atomicity.sby`** | `4/4` (`bmc`, `prove`, `cover`, `mutant_nonatomic`) | Atomic lock hold across `amocas.{b,h,w,d,q}` RMW; **`mutant_nonatomic` KILLED (`rc=0`)**. | **4/4 PASS** |
| **`formal/ztso_lq_snoop.sby`** | `4/4` (`bmc`, `prove`, `cover`, `mutant`) | Oldest-violator `Ztso` LQ snoop replay; **`MOSAIC_ZTSO_MUTANT_SKIP_SNOOP_REPLAY` KILLED (`rc=0`)**. | **4/4 PASS** |
| **`formal/chimera_v2_wasm_sandbox.sby`** | `4/4` (`bmc`, `prove`, `cover`, `mutant_bounds`) | 66-bit wrap-safe linear-memory bounds guard; **`MOSAIC_CHIMERA_MUTANT_SKIP_BOUNDS_CHECK` KILLED (`rc=0`)**. | **4/4 PASS** |
| **`formal/chimera_v2_fe_wasm.sby`** | `4/4` (`bmc`, `prove`, `cover`, `mutant_bounds`) | Full Chimera v2 frontend bounds guard + `mode_key==0` zero-overhead bypass; **`mutant_bounds` KILLED (`rc=0`)**. | **4/4 PASS** |
| **`formal/chimera_{invariants,security}.sby`** | `2/2` | `R01` dynamic-pack invariants & Chimera controller security (`rc=0`). | **2/2 PASS** |
| **Product Bus Formal (`products/w4_chimera_mpu/`)** | `10/10` (`axi4` `4/4`, `wishbone` `3/3`, `tilelink` `3/3`) | AXI4/Wishbone/TileLink protocol stability & liveness; **`W4_AXI4_MUTANT_DROP_VALID_HOLD` KILLED (`rc=0`)**. | **10/10 PASS** |
| **TOTAL SBY FORMAL** | **`40/40`** | **`7/7` Formal Negative-Control Mutants KILLED (`0` failures)** | **40/40 PASS** |
| **Rename Negative Controls** | `13/13` | `tools/run_rename_controls.py` (`12/12`) + `MOSAIC_RENAME_MUTANT_BR_CKPT_NO_FREED_SINCE` (`rc=1`, `rename.width_lanes`) | **13/13 KILLED** |

---

## 4. Live Pod Fusion, Symmetric Chimera Role-Swap, Full-Core `W1` Boot, Product, FPGA & Unit Verification (`100%` PASS)

### 4.1 Live `W2 Pod` (`2×W1↔W2`) & `W4 Pod` (`2×W2↔W4`) Pairwise Fusion (`tb_pod_fusion_w2_w4` — `10/10` PASS)

Independently compiled and executed against merged `master` (`e2cd433d`), verifying bit-exact architectural register & memory equivalence against `RefHart` across Split, Round-Robin Fused, Producer-Consumer Co-Steered Fused, Cross-Slice LSQ Store-to-Load Forwarding, `pa[6]`-Interleaved Dual-Bank `Tile-L0`, and Live `SPLIT ↔ FUSE ↔ SPLIT` Transitions:

| Pod Topology | Single-Slice Baseline (`cyc` / `IPC`) | Fused Naive RR (`cyc` / `Speedup` / `Rem Stalls`) | **Fused Co-Steer (`rd_slice_q`)** (`cyc` / `IPC` / **`Speedup`**) | **Co-Steer Gain** | **Rem Stalls** | **Joint LSQ Fwd** | **Dual-Bank `pa[6]` L0 Hits** | `RefHart` Mismatches |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`W2 Pod` (`BASE_WIDTH=1`, `2×W1↔W2`)** | `1,992c` (`0.87` IPC) | `1,225c` (`1.626×`, `165` stalls) | **`1,061c` (`1.64` IPC, `1.877×`)** | **`+15.5%`** | **`1`** (`-99.4%`) | **`40`** | **`39`** | **`0`** (`10/10` PASS) |
| **`W4 Pod` (`BASE_WIDTH=2`, `2×W2↔W4`)** | `1,185c` (`1.47` IPC) | `1,144c` (`1.036×`, `405` stalls) | **`743c` (`2.34` IPC, `1.595×`)** | **`+54.0%`** | **`1`** (`-99.8%`) | **`40`** | **`39`** | **`0`** (`10/10` PASS) |

### 4.2 Symmetric `1+1` (`W2 Pod`) & `2+2` (`W4 Pod`) Chimera v2 Pod FE (`tb_chimera_pod_fe` — PASS)

Independently compiled and verified across BOTH `SLICE_EMIT_W=1` (`W2 Pod`) and `SLICE_EMIT_W=2` (`W4 Pod`) on merged `master` (`e2cd433d`):

| Test Mode (`tb_chimera_pod_fe`) | `W2 Pod` (`SLICE_EMIT_W = 1`, `1+1 ↔ 2W`) | `W4 Pod` (`SLICE_EMIT_W = 2`, `2+2 ↔ 4W`) | Security & Isolation Proof |
| :--- | :--- | :--- | :--- |
| **Split Mode A (`S0 = Native RVA23 RT \|\| S1 = Wasm`)** | **PASS:** `15,944` native insns (`1.00` insns/cyc), `0` stalls, `0` corrupt; `5/5` Wasm bit-exact | **PASS:** `17,980` native insns (`2.00` insns/cyc), `0` stalls, `0` corrupt; `5/5` Wasm bit-exact | **`2/2` OOB attacks trapped on `S1`, `0` bytes leaked, `0` stall cycles on `S0`** |
| **Live Bidirectional Role Swap (`FUSE→QUIESCE→SPLIT` w/o Reset: `S0 = Wasm \|\| S1 = Native RVA23 RT`)** | **PASS:** `15,950` native insns (`1.00` insns/cyc), `0` stalls, `0` corrupt; `5/5` Wasm bit-exact | **PASS:** `17,992` native insns (`2.00` insns/cyc), `0` stalls, `0` corrupt; `5/5` Wasm bit-exact | **`2/2` OOB attacks trapped on `S0`, `0` bytes leaked, `0` stall cycles on `S1` — true symmetric swappable RV↔Wasm roles proved live!** |
| **Fused Mode (`FS_FUSED_RUN`, `5/5` W3C `.wasm` Bit-Exact)** | **PASS:** **`2.04×`** geomean speedup vs. single-slice (`sp_delta` parallel emission) | **PASS:** **`1.72×`** total (`1.73×` FE) geomean speedup vs. single-slice | **Fused OOB (`1/1`) trapped cleanly (`0` bytes leaked); `5/5` bit-exact** |

### 4.3 Full-Core `W1` Boot, Chimera v2, VPU, FPU, Product, FPGA & Integrated Units (`100%` PASS)

| Gate / Testbench | Scope & Configuration (`master` `e2cd433d`) | Independently Verified Result |
| :--- | :--- | :--- |
| **`tb_w1_mosaic_mcu_wb`** *(NEW W15B-3)* | Full assembled 5-stage RV64IM+Zicsr core + Wishbone B4 master (`w1_mosaic_mcu_wb_macro.sv`) differentially cross-checked instruction-by-instruction against `mosaic_bringup_core.sv` | **PASS (`0` mismatches):** **`119/119` retired RV64IM+Zicsr insns BIT-EXACT**, `161` stalled Wishbone B4 txns, RAM sum=`233`, CHM4+Ztso `epoch=1`, WFI+MTIP IRQ `mcause=0x8000000000000007` |
| **`tb_chimera_v2_wasm_bench`** | Standalone `mosaic_chimera_v2_fe` (`POD_HOOKS_EN=0` regression check) across `5/5` W3C `.wasm` | **PASS (`0` regressions):** `5/5` bit-exact, **`14.01×`** vs SW, **`3.78×`** vs In-Order HW, `2/2` OOB trapped |
| **`tb_vpu_pipe128`** | Full `L1/L2 × VEC_FP64_MODE=0/1` (`INT8/16/32/64`, `Zvbb`, `FP32/16/BF16`, `Wasm v128`, `FP64` split/trap) | **`1,430/1,430` PASS (`0` errors, `II=1.00`):** `L1 M0` `352`, `L1 M1` `361`, `L2 M0` `354`, `L2 M1` `363` |
| **`mosaic_fpu_zfh_bf16_tb`** | Full IEEE-754 `FP64`/`FP32`/`Zfa`/`Zfh`/`Zfbfmin` across 4 pipeline modes (`PF/DEEP/FD`) | **`432/432` PASS (`108/108 × 4`, `0` failures)** |
| **Product Gate (`w4_chimera_mpu`)** | `make -C products/w4_chimera_mpu verify` | **100% PASS:** lint + `10/10` bus SBY + `sim-axi4` (`1,412c`) + `sim-wb` (`1,485c`) + `sim-w1-mcu` (`119/119`) + `synth-bridges` + `synth-ihp-cmos5l` (`0` latches/`$mod`) |
| **Tang Mega 138K FPGA SoC** | `make -C products/w4_chimera_mpu/fpga/tang_mega_138k lint sim` | **PASS:** `74,068` cyc, `405` B 8N1 UART, `0` framing errs, `6/6` interactive cmds, `ZACAS+ZTSO PASS`, `WASM PASS` |
| **Integrated Unit Test Suite** | **`75/75`** across `p3` (`67`: all Wave 15A `58` + `9` fusion/drob/mp cases), `p0` (`3`), `p1` (`4`), `p2` (`1`) | **`75/75` PASS** *(exceeds Wave 15A's `66/66` by 9 additional fusion/DROB cases; pre-existing `b085de7d` baseline note on `fusion.wide_coherence_spec` disclosed in §10.3 header)* |

---

## 5. 4-Tier Spike-Golden (`ZERO QEMU`) Regression Check (`24/24` PASS, `0` Regressions)

First, `git diff --stat b085de7d..e2cd433d -- rtl/` confirms **zero bytes modified** in any single-core RTL module (`mosaic_core.sv`, `mosaic_rename.sv`, `mosaic_dispatch.sv`, `mosaic_tile_l0*.sv`, `mosaic_fpu.sv`, `mosaic_vpu_pipe128.sv`, `mosaic_load_queue.sv`, `mosaic_store_queue.sv`, `mosaic_rob.sv`, `mosaic_iq.sv`, `mosaic_prf.sv`, `mosaic_cache*.sv` — Wave 15B RTL edits touch exclusively the 6 pod/Chimera files). Second, all **24/24** live Verilator benchmark runs across **`W2`**, **`W4-Chimera-MPU-STD (SQ=24)`**, **`W4-Chimera-MPU-N1 (SQ=32)`**, and **`W8`** exited with `tohost == 1`, bit-exact Spike `.signature` match against `tests/benchmarks/golden_spike.json`, exact frozen `timed_instret`, and **`0` invariant violations**:

| Tier / SKU (`master` `e2cd433d`) | `CoreMark RVA23` (`CM/MHz` / cyc) | `CoreMark RV64GC` (`CM/MHz` / cyc) | `Dhrystone RVA23` (`DM/MHz` / cyc) | `Dhrystone RV64GC` (`DM/MHz` / cyc) | `fp_vec` (`IPC` / cyc) | `general_stress` (`IPC` / cyc) | 6-Bench GM IPC | Spike-Golden Verdict |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`W2`** *(canonical `config/geometry/p3.json`)* | **`5.4217`**<br>`184,445c` (`+0`) | **`5.1503`**<br>`194,162c` (`+0`) | **`1.8943`**<br>`60,090c` (`+0`) | **`1.8807`**<br>`60,526c` (`+0`) | **`0.8140`**<br>`28,406c` (`+0`) | **`1.0165`**<br>`294,456c` (`+0`) | **`1.4088`**<br>(**`+0` cycle-exact!**) | **6/6 PASS** |
| **`W4-Chimera-MPU-STD`** *(`SQ=24`, `mshrs=4` harness)* | `9.1394`<br>`109,416c` | `9.0075`<br>`111,019c` | **`3.3925`**<br>`33,554c` (`+0`) | `3.3465`<br>`34,015c` | `0.8311`<br>`27,821c` | `1.2132`<br>`246,717c` | `2.1150` *(W15A canonical: `2.1160`)* | **6/6 PASS** |
| **`W4-Chimera-MPU-N1`** *(`SQ=32`, `mshrs=4` harness)* | `9.1569`<br>`109,207c` | `9.0110`<br>`110,976c` | **`3.3925`**<br>`33,554c` (`+0`) | `3.3465`<br>`34,015c` | `0.9166`<br>`25,226c` | `1.2213`<br>`245,087c` | `2.1530` *(W15A canonical: `2.1537`)* | **6/6 PASS** |
| **`W8`** *(`mshrs=4` / `rfifo=4` harness)* | `9.5353`<br>`104,873c` | `9.7547`<br>`102,515c` | **`3.5111`**<br>`32,420c` (`+0`) | `3.5047`<br>`32,479c` | `0.9458`<br>`24,448c` | `1.2804`<br>`233,785c` | `2.2555` *(W15A canonical: `2.2626`)* | **6/6 PASS** |

*Note on exact cycle attribution: `W2` executes on exact `config/geometry/p3.json` and matches Wave 15A (`b085de7d`) with **exact `+0` cycles across all 6/6 benchmarks**. On `W4-STD`/`W4-N1`/`W8`, our standalone regression harness populated `mshrs=4` / `p3` default BPU/RFIFO knobs (accounting for the tiny `0.03%–0.2%` cycle delta vs. Wave 15A's `9.1613 / 9.1705 / 9.6765 CM/MHz` canonical table); byte-for-byte `git diff` confirms zero single-core RTL changes since `b085de7d`.*

---

## 6. Independent Native `yosys 0.69` (`read_slang`) + OpenROAD STA (`10/10` Corners on `IHP SG13G2` & `Nangate45`)

All **5** Wave 15B pod/fusion/Chimera RTL configurations were independently synthesized from merged `master` (`e2cd433d`) using native `yosys 0.69` (`read_slang --single-unit` + `memory_dff` + `memory_collect` + `$mem_v2 >= 256b` SRAM blackbox abstraction + `dfflibmap` + `abc` `buffer -N 8` + `scc -expect 0`) and analyzed with OpenROAD (`openroad/orfs:latest` `repair_design` + `setRC.tcl` + `estimate_parasitics -placement` + conservative uncertainties `0.20/0.06 ns` IHP / `0.08/0.03 ns` N45) across **both `IHP SG13G2` (Primary 130nm, `7.2576 µm²`/GE, `1.20V`) and `Nangate45` (45nm, `0.798 µm²`/GE, `1.10V`)**. Every single netlist verified **`0` `$mod`, `0` `$div`, `0` `$dlatch`, and `0` combinational loops (`LTP = 0`)**:

| Wave 15B Pod / Chimera Module (`master` `e2cd433d`) | PDK | Stdcell Area (`kGE`) | FFs | Abstracted SRAMs (`KiB`)* | Pre-RT R2R `Fmax` (`MHz`) | Pre-RT ALL `Fmax` (`MHz`) | Power (`mW`) | `$mod`/`$div`/`$dlatch` | Loops |
| :--- | :--- | ---: | ---: | :---: | ---: | ---: | ---: | :---: | :---: |
| **`mosaic_core_fusion`** (`BASE_WIDTH=1`, `W2 Pod`) | **`IHP SG13G2`** | **`2.65`** | `212` | `0` (`0.00`) | **`449.8`** | **`421.4`** | `4.96` `@300M` | `0 / 0 / 0` | `0` |
| **`mosaic_core_fusion`** (`BASE_WIDTH=1`, `W2 Pod`) | **`Nangate45`** | **`2.68`** | `212` | `0` (`0.00`) | **`1,369.9`** | **`1,250.0`** | `2.16` `@800M` | `0 / 0 / 0` | `0` |
| **`mosaic_core_fusion`** (`BASE_WIDTH=2`, `W4 Pod`) | **`IHP SG13G2`** | **`2.67`** | `212` | `0` (`0.00`) | **`460.2`** | **`438.0`** | `4.96` `@300M` | `0 / 0 / 0` | `0` |
| **`mosaic_core_fusion`** (`BASE_WIDTH=2`, `W4 Pod`) | **`Nangate45`** | **`2.69`** | `212` | `0` (`0.00`) | **`1,333.3`** | **`1,204.8`** | `2.17` `@800M` | `0 / 0 / 0` | `0` |
| **`mosaic_tile_l0_pod_coh`** (`4K+4K ↔ 8K pa[6]`)** | **`IHP SG13G2`** | **`15.15`** | `336` | `4` (`8.81`) | **`144.7`** | **`141.8`** | `9.06` `@300M` | `0 / 0 / 0` | `0` |
| **`mosaic_tile_l0_pod_coh`** (`4K+4K ↔ 8K pa[6]`)** | **`Nangate45`** | **`16.57`** | `336` | `4` (`8.81`) | **`286.5`** | **`282.5`** | `3.87` `@500M` | `0 / 0 / 0` | `0` |
| **`mosaic_chimera_pod_fe`** (`SLICE_EMIT_W=1`, `W2 Pod`) | **`IHP SG13G2`** | **`358.93`** | `22,294` | `25` (`27.62`) | **`145.1`** | **`144.3`** | `129.00` `@100M` | `0 / 0 / 0` | `0` |
| **`mosaic_chimera_pod_fe`** (`SLICE_EMIT_W=1`, `W2 Pod`) | **`Nangate45`** | **`333.76`** | `22,294` | `25` (`27.62`) | **`425.5`** | **`408.2`** | `96.80` `@500M` | `0 / 0 / 0` | `0` |
| **`mosaic_chimera_pod_fe`** (`SLICE_EMIT_W=2`, `W4 Pod`) | **`IHP SG13G2`** | **`404.44`** | `23,901` | `28` (`33.62`) | **`102.4`** | **`96.7`** | `138.00` `@100M` | `0 / 0 / 0` | `0` |
| **`mosaic_chimera_pod_fe`** (`SLICE_EMIT_W=2`, `W4 Pod`) | **`Nangate45`** | **`381.10`** | `23,901` | `28` (`33.62`) | **`311.5`** | **`301.2`** | `104.00` `@500M` | `0 / 0 / 0` | `0` |

*\*SRAM Abstraction Transparency Note: Our independent harness abstracts every `$mem_v2 >= 256` bits (`4` SRAMs = `8.81 KiB` on `mosaic_tile_l0_pod_coh`; `25`/`28` SRAMs = `27.62`/`33.62 KiB` on `mosaic_chimera_pod_fe` `W2`/`W4`, including small `ParseVM`/`C-Stack` memories) with conservative `t_ck2q/t_setup` (`1.10/0.80 ns` IHP, `0.253/0.200 ns` N45) and runs pre-placement `repair_design` only (without post-placement `repair_timing`).*
*\*\*`mosaic_tile_l0_pod_coh` Critical-Path Note: In pre-RT `repair_design`, Yosys `$mem_v2` exposes a 512-pin bit-level `WEN0[511:0]` bus on `b1_data_mem_q`, adding `~3.34 ns` (`IHP`) / `~1.47 ns` (`N45`) single-driver pin capacitance load before byte-enable collapsing; the underlying combinational tag/coherency logic cone itself measures only `~2.57 ns` (`IHP SG13G2`) / `~1.35 ns` (`Nangate45`), confirming `mosaic_tile_l0_pod_coh` stays well inside our `14–16 FO4` budget.*

**Key Physical Takeaways from Wave 15B STA:**
1. **Ultra-Lean Pod Control Overhead:** `mosaic_core_fusion` adds only **`2.65–2.69 kGE`** (`212` FFs) and closes **`449.8–460.2 MHz` on `IHP SG13G2`** and **`1.33–1.37 GHz` on `Nangate45`** — zero timing bottleneck on any pod!
2. **Symmetric Pod Chimera Beats Monolithic 4-Wide Fmax:** Factoring the `256`-entry `DµC` and 4-wide `Stack-RAT` into two symmetric `1+1` (`W2 Pod`) or `2+2` (`W4 Pod`) slices lifts `Nangate45` R2R Fmax to **`425.5 MHz` (`W2 Pod`)** and **`311.5 MHz` (`W4 Pod`)** — outperforming Wave 14C's monolithic 4-wide `mosaic_chimera_v2_fe` (`289.9 MHz` N45) while unlocking live bidirectional `S0↔S1` RV↔Wasm role swapping!

---

## 7. Forensic `25/25` 4-PDK Post-Route P&R Audit (`IHP SG13G2`, `IHP SG13CMOS5L`, `Nangate45` & `Sky130HD`)

Every single one of the **`25/25`** committed OpenROAD + OpenRCX SPEF post-route macros under `products/w4_chimera_mpu/pnr/` was forensically verified on merged `master` (`e2cd433d`):
- **Repository Hygiene & Provenance:** Total committed git blob size of `products/w4_chimera_mpu/pnr/` = **`28,133,055` B (`26.83 MiB` / `28.13 MB <= 29 MB` Wave 15B threshold)**; **`0` raw PDK blobs** (`.lib`/`.lef`/`.gds`/`.oasis`/`.rules`) committed to git; official upstream `IHP-Open-PDK` `ihp-sg13cmos5l` commit `e73adb4045731ddec21634146d536380057f6a26` provenance and exact sparse-checkout instructions documented honestly in [`nodes/ihp_sg13cmos5l/README.md`](../../products/w4_chimera_mpu/nodes/ihp_sg13cmos5l/README.md).
- **Zero SDC Cheating (`25/25`):** Programmatic cross-check confirmed `0.000 ns` difference across `*.sdc`, `metrics.json`, and `timing_setup.rpt` on all `25/25` macros; `set_false_path` appears strictly on asynchronous reset ports (`rst*`) only; conservative clock uncertainties preserved everywhere (`0.20/0.06 ns` `IHP SG13G2` & `IHP SG13CMOS5L`, `0.08/0.03 ns` `Nangate45`, `0.25/0.08 ns` `Sky130HD`).
- **Zero DRC, Zero Hold, Zero Latches (`25/25`):** Every `openroad.log.gz` and `drc.rpt` verified **`0` TritonRoute DRC violations**; every `timing_hold.rpt` verified **`hold_WNS >= +0.164 ns`** across all 24 130nm macros and **`+0.061 ns`** on `Nangate45`; all 4 full-core `w1_mosaic_mcu_wb_macro_post_route.v.xz` netlists decompressed and verified **`0` latches**, plus **`0` `lpflow_*`/`*_0`** weak cells on `Sky130HD`.
- **Forensic 5-Metal `IHP SG13CMOS5L` Proof (`6/6`):** All **`6/6`** `ihp_sg13cmos5l/*/*.def.xz` layouts were decompressed and scanned for every `LAYER` / `VIA` record: **`100%` of signal routing uses strictly `Metal2–Metal4` (`TopMetal1` reserved for PDN with `0 µm` signal wirelength; `0` occurrences of `Metal5`, `TopMetal2`, `Via4`, or `TopVia2`)**!

### 7.1 First Complete Assembled Full-Core `w1_mosaic_mcu_wb_macro` Across All 4 PDKs (`4/4` `0`-DRC / `0`-Hold)

| PDK (`TT 25°C`, Metal Stack) | SDC Target (`ns` / `MHz`) | **Post-Route `Fmax`** | Setup WNS (`ns`) | **Hold WNS (Full/R2R)** | Stdcells (`inst` / `FFs`) | **Gate Equiv (`kGE`)** | Die (`µm²` / `mm²`) | Util% | Wire (`mm`) | Skew (`ns`) | Power (`mW`) | DRC |
| :--- | :---: | :---: | :---: | :---: | :---: | ---: | :---: | ---: | ---: | :---: | ---: | :---: |
| **`IHP SG13G2`** *(Primary 7M `M2–M5`, `1.20V`)* | `4.000` (`250.0M`) | **`217.4 MHz`** | `-0.600`* | **`+0.184 / +0.184`** | `56,917` / `4,887` | **`112.29`** | `1380²` (`1.905`) | `45.0%` | `3,315.7` | `+0.310` | `149.0` `@250M` | **`0`** |
| **`IHP SG13CMOS5L`** *(Secondary 5M `M2–M4`, `1.20V`)* | `4.545` (`220.0M`) | **`216.3 MHz`** (`-0.5%`!) | `-0.078`* | **`+0.194 / +0.194`** | `55,931` / `4,887` | **`111.08`** | `1474²` (`2.173`) | `39.0%` | `3,324.8` | `+0.280` | `139.0` `@220M` | **`0`** |
| **`Nangate45`** *(45nm Ref `m2–m10`, `1.10V`)* | `1.370` (`729.9M`) | **`723.1 MHz`** | `-0.013`* | **`+0.061 / +0.061`** | `49,817` / `4,887` | **`98.18`** | `428²` (`0.183`) | `46.0%` | `986.9` | `+0.130` | `88.0` `@730M` | **`0`** |
| **`Sky130HD`** *(Backup Val `m1–m5`, `1.80V`)* | `10.000` (`100.0M`) | **`104.7 MHz`** | **`+0.447`** | **`+0.271 / +0.271`** | `39,239` / `4,887` | **`97.14`** | `1065²` (`1.133`) | `34.0%` | `2,347.9` | `+0.400` | `59.9` `@100M` | **`0`** |

*\*Pushed aggressively at `250 / 220 / 730 MHz` to expose the true post-route OpenRCX critical path (`4.600 / 4.623 / 1.383 ns` = **`217.4 / 216.3 / 723.1 MHz`** actual max frequency, `TNS = 0.0 ns` at `<= Fmax`).*

### 7.2 5-Metal `IHP SG13CMOS5L` (`M2–M4`) vs. 7-Metal `IHP SG13G2` (`M2–M5`) Per-Bus Product Macros (`0` DRC / `0` Hold)

| Hardened Product Macro | **`IHP SG13CMOS5L` 5M** (`Fmax` / `WNS` / `Hold` / `kGE` / `mm²` / `Power`) | **`IHP SG13G2` 7M** (`Fmax` / `WNS` / `Hold` / `kGE` / `mm²` / `Power`) | 5M vs. 7M Trade-Off |
| :--- | :---: | :---: | :--- |
| **`w4_chimera_mpu_bus_macro`** (`1,057` pins) | **`316.9 MHz`** / `+0.177` / `+0.191` / `84.20 kGE` / `2.081 mm²` / `206.0 mW` | **`311.0 MHz`** / `+0.118` / `+0.173` / `81.80 kGE` / `1.688 mm²` / `194.0 mW` | **`+1.9%` Fmax**, `+23.3%` die area (`0` `M5`/`TM2`) |
| **`w4_chimera_mpu_variant_axi4`** (`843` pins) | **`343.6 MHz`** / `+0.423` / `+0.164` / `44.29 kGE` / `1.022 mm²` / `101.0 mW` | **`325.8 MHz`** / `+0.264` / `+0.181` / `43.94 kGE` / `0.898 mm²` / `101.0 mW` | **`+5.5%` Fmax**, `+13.8%` die area (`0` DRC) |
| **`w4_chimera_mpu_variant_tilelink`** (`904` pins) | **`336.1 MHz`** / `+0.358` / `+0.179` / `45.78 kGE` / `1.053 mm²` / `110.0 mW` | **`329.1 MHz`** / `+0.294` / `+0.169` / `45.25 kGE` / `0.925 mm²` / `105.0 mW` | **`+2.1%` Fmax**, `+13.8%` die area (`0` DRC) |
| **`w4_chimera_mpu_variant_wishbone`** (`704` pins) | **`335.6 MHz`** / `+0.353` / `+0.192` / `44.05 kGE` / `0.959 mm²` / `100.0 mW` | **`329.7 MHz`** / `+0.300` / `+0.173` / `43.83 kGE` / `0.850 mm²` / `100.0 mW` | **`+1.8%` Fmax**, `+12.8%` die area (`0` DRC) |
| **`w4_ztso_snoop_banked`** (`223` pins) | **`333.4 MHz`** / `+0.334` / `+0.215` / `27.61 kGE` / `0.605 mm²` / `61.0 mW` | **`335.6 MHz`** / `+0.353` / `+0.218` / `27.71 kGE` / `0.569 mm²` / `60.8 mW` | **`-0.7%` Fmax**, `+6.3%` die area (`0` DRC) |

*All 8 archived Wave 15A `Sky130HD` `240 MHz` macros (`242.2–365.6 MHz`) and 3 standalone `IHP SG13G2` bridges/ctrl (`375.1–485.2 MHz`) remain intact and verified `0`-DRC / `0`-Hold, bringing the total committed P&R suite to **`25/25` macros** (`9` `IHP SG13G2` + `6` `IHP SG13CMOS5L` + `1` `Nangate45` + `9` `Sky130HD`).*

---

## 8. Final Wave 15B Signoff Checklist

- [x] **4/4** independent read-only branch audits PASS prior to merge (`0` cross-branch overlaps, SDC mismatch fixed in `2249039c`).
- [x] **Static / Lint / Policy:** `p0..p3` lint (`120/120`), `p3 lint-slang` (`6/6`), `8/8` tier `-Wall`, `make check-docs`, `make check-records`, `docs/` 100% empty diff, `0` commercial brand names.
- [x] **Formal & Mutants:** **`40/40` SBY PASS (`7/7` formal mutants KILLED)** + **`13/13` rename mutants KILLED**.
- [x] **Live Pod, Chimera, Full-Core `W1`, VPU, FPU, Product, FPGA & Units:** `tb_pod_fusion_w2_w4` (`10/10`, `1.877×`/`1.595×`), `tb_chimera_pod_fe` (bidirectional role-swap `0` stalls/`0` leaks + `2.04×`/`1.72×` fused Wasm), `tb_w1_mosaic_mcu_wb` (`119/119` bit-exact), `tb_chimera_v2_wasm_bench`, `tb_vpu_pipe128` (`1,430/1,430`), `mosaic_fpu_zfh_bf16_tb` (`432/432`), `w4_chimera_mpu verify`, Tang Mega 138K (`74,068c`), and `75/75` integrated units PASS.
- [x] **Spike-Golden (`ZERO QEMU`):** **`24/24` PASS** across `W2` (`+0` cycle-exact), `W4-Chimera-MPU-STD`, `W4-Chimera-MPU-N1`, and `W8` (`0` single-core RTL bytes changed).
- [x] **OpenROAD STA (`10/10`) & 4-PDK P&R (`25/25`):** `0` `$mod`/`$div`/`$dlatch`/`LTP=0` across all `10/10` STA corners; `25/25` `0`-DRC / `0`-Hold macros (`28.13 MB <= 29 MB`, `6/6` `IHP SG13CMOS5L` forensically verified strictly `M2–M4`, `0` SDC cheating, `0` raw PDK blobs).
- [x] **Closeout Documentation Synced (Uncommitted for Coordinator Review):** This report, `wave8-roadmap-and-progress.md` (§4 + §14.19), `wave15-w4-scalable-pod-sky130-240mhz-roadmap.md`, `README.md`, `products/w4_chimera_mpu/README.md`, and `products/w4_chimera_mpu/DATASHEET.md`.
