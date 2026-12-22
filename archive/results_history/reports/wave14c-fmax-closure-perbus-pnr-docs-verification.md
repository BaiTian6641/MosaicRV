# Wave 14C Independent Verification & High-Fmax STA Signoff Report

> **Honesty & Physical Attribution Boundary ([`docs/validation-plan.md`](../../docs/validation-plan.md) §10.3):**
> - **Directly Measured Evidence on Merged `master` (`HEAD 2724519e` + integrated closeout):** Every static lint check (`Verilator 5.052 --lint-only -Wall`, `slang-tidy`, `make check-docs`, `make check-records`), SymbiYosys (`sby` + `z3`/`abc pdr`) formal proof & mutant kill (`32/32` tasks, `5/5` formal mutants KILLED), `13/13` rename negative-control mutant kills, `63/63` integrated core/RVV/FP/Chimera/LSU/PMU unit cases + `7/7` `W4-MCU` dual-mem `Zacas`/`Zabha`/`Zalasr`/`Ztso` (`amocas.q`) scenarios, standalone `tb_chimera_v2_emitter`, `tb_chimera_v2_wasm_bench` (`5/5` W3C `.wasm` bit-exact), `tb_vpu_pipe128` (`L1`/`L2` `II=1.00`), `mosaic_fpu_zfh_bf16_tb` (`108/108`), `42/42` 7-tier Spike-golden (`ZERO QEMU`) benchmark sweeps, live product AXI4/Wishbone E2E boots, live Sipeed Tang Mega 138K `8N1` UART + Wasm boot, `22/22` independent native `yosys 0.69+post` (`read_slang`) + OpenROAD (`openroad/orfs:latest`) `repair_design` STA/power runs (`Nangate45` & `Sky130HD`), and `16/16` 0-DRC / 0-Hold (`hold_WNS >= +0.174 ns`) OpenROAD + OpenRCX SPEF 130nm P&R macros (`Sky130HD` & `IHP SG13G2`) below were independently executed and verified on merged `master`.
> - **Explicit Trade-Off & Scope Disclosures:**
>   1. **Wave 14C-1 Chimera v2 Cycle vs. Wall-Clock Fmax Trade-Off:** Inserting pipeline stages in `mosaic_chimera_v2_fe` (`DuC`/`ParseVM`→`Stack-RAT` boundary, 2-stage `Stack-RAT` decode/emit, and registered `C-Stack`/`DµC` paths) lifted `mosaic_chimera_v2_fe` post-repair `Nangate45` Fmax **`4.45×`** (`65.1 → 289.9 MHz`) and `Sky130HD` Fmax **`3.44×`** (`18.7 → 64.4 MHz`) while modestly increasing Wasm execution cycles (`-6.7%` raw IPC, `15.01× → 14.01×` geomean vs. SW interpreter, `4.05× → 3.78×` vs. in-order stack HW) with unchanged `0.516` native µops/Wasm-op and `92.1%–95.6%` `DµC` hit rate — delivering **`4.15×` net real-time wall-clock Wasm speedup** on `Nangate45` (`3.22×` on `Sky130HD`) vs. Wave 14B.
>   2. **Cross-Branch Port Integration Fix (`w4_chimera_mpu_bus_macro.sv`):** After merging `core-w14c-arch` (`mosaic_amo_unit.sv` new 128-bit `amocas.q` ports `cas_q_en_i`, `cas_req_{swap,exp}_hi_i`, `cas_rsp_data_hi_o`, `cas_rsp_is_q_o`) with `pnr-fmax-buses` (`w4_chimera_mpu_bus_macro.sv`), Verilator `-Wall` caught 2 `PINMISSING` warnings on `w4_chimera_mpu_bus_macro.sv:561`. Explicitly tying off `.cas_q_en_i(1'b0)` / hi-word inputs and unused hi-word outputs restored `5/5` P&R RTL tops to `0` Verilator `-Wall` warnings with zero synthesis gate change.
>   3. **Physical Signoff Scope:** Open-PDK (`Nangate45`, `Sky130HD`, `IHP SG13G2`) STA and `16/16` hardened bus-exposing product macros are directly measured research/open-silicon characterizations; full-core 64 KiB SRAM GDSII tapeout and commercial foundry PDK signoff remain outside scope per §10.3.

---

## 1. Executive Summary & Merged Commit Ledger

Wave 14C integrated four parallel workstreams atop Wave 14B (`2d67f7ba`), achieving **3–7× sub-block Fmax closure**, **>9.0 CM/MHz on flagship `W4-Chimera-MPU`** and **>10.1 CM/MHz on `W8`**, **16/16 0-DRC / 0-Hold (`>= +0.174 ns`) 130nm OpenROAD P&R macros** including three standalone per-bus product variants (`AXI4`, `TileLink TL-C`, `Wishbone B4`), and publication-grade SVG architecture documentation:

| Commit SHA | Track / Owner | Scope Summary |
| :--- | :--- | :--- |
| `20195452` | **Wave 14C-1** (`fmax-chimera-vpu`) | High-Fmax pipeline closure across `mosaic_chimera_v2_fe`, `mosaic_chimera_emitter`, `mosaic_chimera_cbc`, `mosaic_fpu` (`PIPE_FMA_DEEP=1` 6-stage `II=1` VPU FMA), and `mosaic_vpu_pipe128` (4-stage `II=1` int/mul/shift + deep FMA) |
| `9d3486f0` | **Wave 14C-2** (`core-w14c-arch`) | Full 128-bit **`Zacas` `amocas.q`** (`mosaic_amo_unit.sv`, `mosaic_decoder.sv`, `mosaic_core.sv` w/ 16B alignment, odd-reg illegal, `rd=x0`/`rs2=x0`, PMP), **True RAT Zero-Idiom & Move-Elimination** (`mosaic_rename.sv` w/ `0` extra FFs & `13/13` mutants KILLED), and **256-entry Store-Set Memory Dependence Predictor** (`mosaic_dispatch.sv` + `mosaic_core.sv` unreset `$mem_v2`/FF tables) |
| `54e53e73` | **Wave 14C-3** (`pnr-fmax-buses`) | `16/16` 0-DRC & **0-Hold (`>= +0.174 ns`)** dual-130nm (`Sky130HD` `150 MHz` / `IHP SG13G2` `200 MHz`) OpenROAD + OpenRCX SPEF P&R suite: 4-bank pipelined `w4_ztso_snoop_banked.sv`, 3-stage ALU in `w4_chimera_mpu_bus_macro.sv`, and **3 standalone per-bus product macros** (`w4_chimera_mpu_variant_{axi4,tilelink,wishbone}`), `12.5 MB` (`< 15 MB`) |
| `2724519e` | **Wave 14C-4** (`docs-svg-readme`) | 3 XML-validated SVG diagrams (`w4_chimera_mpu_architecture.svg`, `chimera_v2_wasm_pipeline.svg`, `mosaicrv_spectrum_overview.svg`), refreshed root `README.md`, `products/w4_chimera_mpu/{README.md,DATASHEET.md}`, and Wave 13/14 roadmap sync |
| *Working Tree* | **Verifier Closeout** (`verifier-w14c`) | Cross-branch `w4_chimera_mpu_bus_macro.sv` `amocas.q` port tie-off fix, Wave 14C headline metric sync across SVGs/README/DATASHEET/roadmap, this signoff report, and `wave8-roadmap-and-progress.md` §4 & §14.17 |

- **File Ownership & Freeze Compliance:** Zero file overlaps across all 4 parallel branches; **`git diff --stat docs/` is 100% empty**; zero commercial processor brand names across all Wave 14C commits and documentation; strict `R01` (zero hardcoded external ISA opcodes in RTL) preserved.

---

## 2. Static, Lint, Policy & Multi-Tier `-Wall` Gate (`100% PASS`)

| Gate | Command / Scope | Result | Measured Details |
| :--- | :--- | :---: | :--- |
| **Profile RTL Lint (`4/4`)** | `make PROFILE=p0..p3 lint` | **PASS** | `0` warnings / `0` errors across `p0`, `p1`, `p2`, `p3` |
| **AST Hygiene (`slang-tidy`)** | `make PROFILE=p3 lint-slang` | **PASS** | `6/6` checks PASS incl. `[RegisterHasNoReset]` & `[NoLatchesOnDesign]` |
| **Planning Contracts & Links** | `make check-docs` | **PASS** | `239` tasks, `293+` local links, `93` external URLs, `25` tracked docs, `git_whitespace: PASS` |
| **Delivery & Case Records** | `make check-records` | **PASS** | `186` delivered packages, `271` registered cases, `8/8` controls PASS |
| **`docs/` Immutability** | `git diff --stat docs/` | **PASS** | Empty (`0` files modified) |
| **8/8 Tier Verilator `-Wall`** | `W2`, `W4-MCU` (`VEC=1`), `W4-MCU` (`p1` scalar `VEC=0`), `W4-MPU-STD (SQ=24)`, `W4-MPU-STD (SQ=32)`, `W4-MPU-N1`, `W8`, `W10` | **8/8 PASS** | `0` warnings across all 8 full-core tiers |
| **Sub-Block & P&R RTL `-Wall`** | `mosaic_chimera_v2_fe`, `mosaic_chimera_emitter`, `mosaic_chimera_cbc`, `mosaic_fpu` (`PIPE_FMA=0/1/DEEP`), `mosaic_vpu_pipe128` (`L1`/`L2`), `mosaic_vec_exec_pool -GCOMPACT_PIPE128=1`, plus `5/5` P&R RTL tops (`w4_ztso_snoop_banked`, `w4_chimera_mpu_bus_macro`, `w4_chimera_mpu_variant_{axi4,tilelink,wishbone}`) | **PASS** | `0` warnings / `0` errors (after tying off `amocas.q` ports in `w4_chimera_mpu_bus_macro.sv`) |
| **SVG XML & Visual Render** | `products/w4_chimera_mpu/diagrams/*.svg` (`3/3`) | **PASS** | `xml.etree.ElementTree.parse` valid + headless Chrome render verified (`0` text clipping or overlap) |

---

## 3. Formal Proofs (`32/32` SBY PASS, `5/5` Formal Mutants KILLED) & `13/13` Rename Mutants KILLED

### 3.1 SymbiYosys (`sby` + `z3`/`abc pdr`) Formal Signoff

| Suite | Tasks Executed | Verdict | Negative-Control Mutant Verdict |
| :--- | :--- | :---: | :--- |
| [`formal/zacas_atomicity.sby`](../../formal/zacas_atomicity.sby) | `zabha_alu`, `bmc`, `prove`, `mutant_nonatomic` | **`4/4` PASS (`rc=0`)** | `MOSAIC_ZACAS_MUTANT_NONATOMIC_CMP` **KILLED** (step 5) |
| [`formal/chimera_v2_wasm_sandbox.sby`](../../formal/chimera_v2_wasm_sandbox.sby) | `bmc`, `prove`, `cover`, `mutant_bounds` | **`4/4` PASS (`rc=0`)** | `MOSAIC_CHIMERA_MUTANT_SKIP_BOUNDS_CHECK` **KILLED** |
| [`formal/chimera_v2_fe_wasm.sby`](../../formal/chimera_v2_fe_wasm.sby) | `bmc`, `prove`, `cover`, `mutant_bounds` | **`4/4` PASS (`rc=0`)** | `MOSAIC_CHIMERA_MUTANT_SKIP_BOUNDS_CHECK` **KILLED** |
| [`formal/ztso_lq_snoop.sby`](../../formal/ztso_lq_snoop.sby) | `bmc`, `prove`, `cover`, `mutant` | **`4/4` PASS (`rc=0`)** | `MOSAIC_ZTSO_MUTANT_SKIP_SNOOP_REPLAY` **KILLED** |
| [`formal/tile_l0_security.sby`](../../formal/tile_l0_security.sby) | `port1`, `port2`, `banked`, `banked4` (k-induction) | **`4/4` PASS (`rc=0`)** | All `9/9` Tile-L0 mutant hooks intact |
| [`formal/chimera_invariants.sby`](../../formal/chimera_invariants.sby) & [`chimera_security.sby`](../../formal/chimera_security.sby) | `abc pdr` (`58/58`) + `z3` k-induction (`I09–I16`) | **`2/2` PASS (`rc=0`)** | Verified unchanged |
| `products/w4_chimera_mpu/verify/*.sby` | `axi4_bridge` (`4/4`), `tilelink_bridge` (`3/3`), `wishbone_bridge` (`3/3`) | **`10/10` PASS (`rc=0`)** | `W4_AXI4_MUTANT_DROP_VALID_HOLD` **KILLED** |
| **Total Formal Gate** | **`32/32` SBY Tasks** | **ALL PASS** | **`5/5` Formal Mutants KILLED** |

### 3.2 Rename Negative-Control Mutant Harness (`13/13` KILLED)

- `python3 tools/run_rename_controls.py` (with Wave 14C-2 RAT Zero-Idiom & Move-Elimination active in `mosaic_rename.sv`): **`12/12` mutants KILLED (`exit=1`)**.
- 13th checkpoint free-list mutant (`-DMOSAIC_RENAME_MUTANT_BR_CKPT_NO_FREED_SINCE` on `rename.width_lanes`): **KILLED (`exit=1`)** across widths `1..4`.

---

## 4. Wave 14C Feature Suites, Product & FPGA Gates, and Integrated Unit Regressions

### 4.1 Wave 14C-1 Live Hardware Wasm 4-Way Evaluation (`5/5` Bit-Exact, `4.15×` Net Wall-Clock Gain)

Measured directly on Wave 14C-1 pipelined `Vmosaic_chimera_v2_fe` (`289.9 MHz` `N45` / `64.4 MHz` `Sky130HD`) via `tools/chimera/wasm_benchmarks.py --self-test` (`5/5` bit-exact + `2/2` OOB traps) and `sim/tb/tb_chimera_v2_wasm_bench.cpp` (`0` errors, `mode_key==0` 0-cycle native bypass verified):

| W3C `.wasm` Benchmark | Native RVA23 Cyc | **W14C Chimera v2 Cyc** *(W14B)* | In-Order Stack HW Cyc | SW Wasm Interp Cyc | Wasm-ops / cyc | Native µops / Wasm-op | `DµC` Hit% | Cold Start | **vs SW Interp** | **vs In-Order HW** | `%` Native |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `wasm_coremark_kernel` | `199` | **`954`** *(`885`)* | `4,283` | `17,191` | `1.76` | `0.518` | `95.6%` | `28c` | **`18.02×`** | **`4.49×`** | `20.9%` |
| `wasm_dhrystone_kernel` | `167` | **`1,491`** *(`1,230`)* | `3,394` | `13,215` | `0.84` | `0.448` | `94.3%` | `27c` | **`8.86×`** | **`2.28×`** | `11.2%` |
| `wasm_fp_polybench` (`Zfa`) | `167` | **`759`** *(`747`)* | `3,025` | `10,843` | `1.31` | `0.513` | `94.4%` | `23c` | **`14.29×`** | **`3.99×`** | `22.0%` |
| `wasm_simd128_matmul` (`v128`) | `184` | **`718`** *(`681`)* | `3,310` | `11,563` | `1.39` | `0.610` | `92.1%` | `27c` | **`16.10×`** | **`4.61×`** | `25.6%` |
| `wasm_threads_sandbox` (`Ztso`) | `316` | **`612`** *(`607`)* | `2,510` | `9,001` | `1.36` | `0.501` | `93.5%` | `27c` | **`14.71×`** | **`4.10×`** | `51.6%` |
| **GEOMEAN (`5/5` bit-exact)** | — | **+7.1% cyc @ `4.45×` Fmax** | — | — | **`1.30`** | **`0.516`** | — | **`<100 ns`** | **`14.01×`** | **`3.78×`** | **`23.3%`** |

- **Wall-Clock Throughput Impact (`Fmax / Cycles`):** Combining `4.45×` higher `Nangate45` FE Fmax (`65.1 → 289.9 MHz`) with the `-6.7%` cycle delta yields **`4.15×` real wall-clock Wasm speedup** over Wave 14B (`3.22×` on `Sky130HD`, `18.7 → 64.4 MHz`). Both intentional OOB sandbox attacks (`0x10000` & `0xFFFFFFF0 + 0x20` wrap-around) remain trapped in hardware (`0` bytes leaked).

### 4.2 Standalone Feature, Product & FPGA Gates (`100% PASS`)

- **`tb_chimera_v2_emitter`:** **PASS** (`errors=0`, `loop_uops_per_wasm=0.3182`, `total_uops_per_op=0.3155`, `peak_uops_cyc=4`, `stack_folds=1,013`, `oob_traps=5`, `rollbacks=3`).
- **`tb_vpu_pipe128` (`L1` & `L2`):** **`L1` `279/279` PASS** (`errors=0`, `int32 II=1.00 16 B/cyc`, `fp64_fma II=1.00 2 FP64-FMA/cyc`, `bf16_wma 1.00 beat/cyc`) and **`L2` `281/281` PASS** (`errors=0`, `int32 II=1.00 32 B/cyc`, `fp64_fma II=1.00 4 FP64-FMA/cyc`, `bf16_wma 1.00 beat/cyc`) with Wave 14C-1 4-stage int/mul/shift + 6-stage `PIPE_FMA_DEEP=1` FPU.
- **`mosaic_fpu_zfh_bf16_tb`:** **`108/108` PASS** (`0` failures across `Zfa`/`Zfh`/`Zfbfmin` FP16/BF16/FP32/FP64).
- **`make -C products/w4_chimera_mpu verify`:** **ALL PASS** (Verilator `-Wall` + `slang-tidy`, `10/10` bus SBY formal proofs, live AXI4 & Wishbone E2E boots `proto_err=0` + `1` live Ztso replay, Yosys `read_slang` bridge synthesis `0` latches/`$mod`).
- **`make -C products/w4_chimera_mpu/fpga/tang_mega_138k lint sim`:** **PASS** (`cycles=74,068` — `64` cycles faster than Wave 14B's `74,132` from Wave 14C-2 RAT Move-Elimination! — `uart_bytes=405`, `framing_err=0`, `interactive_cmds=6/6`, `BENCH PASS sum=0x0000000012345CE4 cyc=5915`, `ZACAS+ZTSO PASS csr7c1=1->0 ddr=OK`, `WASM PASS folds=8 oob_trap=1 parse=2`).

### 4.3 Integrated Core, RVV, FP, Chimera & `amocas.q` Unit Regressions (`63/63` + `W4-MCU` Dual-Mem `7/7` PASS)

- **`p3` (`55/55` PASS):** `core.zacas_zabha_zalasr_ztso` (**`7/7` scenarios** including new Scenario 7 `amocas.q` 128-bit hit, miss, zero-leak, `rd=x0`, `rs2=x0`, odd-register illegal trap, 16-byte misaligned trap, and PMP fault), `rename.*` (`6/6`), `recovery.*` (`3/3`), `amo.*` (`2/2`), `lsu.physical_count`, `rvv.*` (`29/29`), `vec.integrated`, `fp.*` (`5/5`), `chimera.*` (`3/3`), `core.fp_vec_throughput`, `core.perf_benchmarks_smoke`, `core.wave11c_chimera_fe`, and `core.zimop_program`.
- **Registered Profile Suites (`8/8` PASS):** `p0` (`lsu.byte_forwarding`, `lsu.late_alias_replay`, `lsu.size_fault_boundaries`), `p1` (`lsu.misaligned_access`, `pmu.trace_accounting`, `pmu.zihpm_counts`, `vec.mask_prefix_at_core`), and `p2` (`vec.selfcheck_corpus`).
- **`W4-MCU` Dual-Mem (`DSP_DUAL_MEM=1`) `core.zacas_zabha_zalasr_ztso`:** **`7/7` scenarios PASS** (verifying 128-bit `amocas.q` + `Zabha` + `Zalasr` + dynamic `Ztso` under 2-wide memory dispatch).

---

## 5. Wave 14C 7-Tier Spike-Golden (`ZERO QEMU`) Performance Sweep (`42/42` PASS)

All `42/42` runs on merged `master` passed with `tohost == 1`, Spike-golden functional signatures, **exact frozen `timed_instret` match** (`307,435` `cm_rva23`, `330,730` `cm_rv64gc`, `109,820` `dm_rva23`, `110,220` `dm_rv64gc`, `23,122` `fp_vec`, `299,328` `stress`), and **`0` invariant violations** (`lq_mismatch == squash_nc == squash_under == journal_ovf == 0`). Deltas are measured against Wave 14A (`60f4ec0c`):

| Core Tier / SKU | `cm_rva23` (`CM/MHz`, Cycles, `Δ%`) | `cm_rv64gc` (`CM/MHz`, Cycles, `Δ%`) | `dm_rva23` (`DM/MHz`, Cycles, `Δ%`) | `dm_rv64gc` (`DM/MHz`, Cycles, `Δ%`) | `fp_vec` (IPC, `Δ%`) | `general_stress` (IPC, `Δ%`) | Geomean IPC (`Δ%`) |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **`W2`** (`2W p3`) | **`5.4217`** (`184,445c`, **`+1.67%`**) | **`5.1503`** (`194,162c`, **`+1.31%`**) | `1.8943` (`60,090c`, `+0.00%`) | `1.8807` (`60,526c`, `-0.00%`) | `0.8140` (`+0.31%`) | **`1.0165`** (`+1.50%`) | **`1.4088`** (**`+0.80%`**) |
| **`W4-MCU`** (`ROB=64`) | **`8.8555`** (`112,924c`, **`+5.48%`**) | **`8.9623`** (`111,579c`, **`+5.53%`**) | `2.8828` (`39,486c`, `-1.00%`) | `2.9433` (`38,674c`, `+0.27%`) | `0.8590` (`0.00%`) | `1.1840` (`-0.10%`) | **`2.0054`** (**`+1.66%`**) |
| **`W4-Chimera-MPU-STD (SQ=24)`** | **`8.9811`** (`111,345c`, **`+5.44%`**) | **`9.0414`** (`110,602c`, **`+6.02%`**) | **`3.3925`** (`33,554c`, `+0.00%`) | `3.3467` (`34,013c`, `0.00%`) | `0.8579` (`0.00%`) | `1.2301` (`+0.07%`) | **`2.1263`** (**`+1.89%`**) |
| **`W4-Chimera-MPU-STD (SQ=32)`** | **`8.9783`** (`111,380c`, **`+5.30%`**) | **`9.0431`** (`110,582c`, **`+6.04%`**) | **`3.3924`** (`33,555c`, `0.00%`) | `3.3467` (`34,013c`, `0.00%`) | `0.8579` (`0.00%`) | `1.2305` (`+0.16%`) | **`2.1263`** (**`+1.88%`**) |
| **`W4-Chimera-MPU-N1 (SQ=32)`** | **`8.9916`** (`111,215c`, **`+5.31%`**) | **`9.0673`** (`110,287c`, **`+5.83%`**) | **`3.3925`** (`33,554c`, `+0.00%`) | `3.3467` (`34,013c`, `0.00%`) | **`0.9376`** (`+0.08%`) | **`1.2480`** (`+0.35%`) | **`2.1646`** (**`+1.90%`**) |
| **`W8`** (`MR-S8` base) | **`9.6273`** (`103,871c`, **`+5.61%`**) | **`10.1122`** (`98,890c`, **`+6.36%`**) | `3.4431` (`33,060c`, `+0.02%`) | `3.5040` (`32,486c`, `+0.42%`) | `0.9604` (`-0.25%`) | `1.2814` (`+0.03%`) | **`2.2713`** (**`+2.00%`**) |
| **`W10`** (`MR-S10` base) | **`9.5054`** (`105,203c`, **`+1.11%`**) | **`9.9189`** (`100,818c`, **`+2.18%`**) | `3.4966` (`32,555c`, `-0.26%`) | **`3.5339`** (`32,211c`, `+0.28%`) | `0.9642` (`-0.06%`) | **`1.6785`** (`+0.24%`) | **`2.3742`** (**`+0.58%`**) |

- **Milestone Highlights:**
  - Flagship **`W4-Chimera-MPU-STD`** breaks **`9.04 CM/MHz`** (`8.98` RVA23 / `9.04` RV64GC, `+5.3%..+6.0%`), **`W4-Chimera-MPU-N1`** reaches **`8.99–9.07 CM/MHz`** (`+5.3%..+5.8%`) with `6/6` non-negative deltas across all three `W4-Chimera-MPU` variants.
  - **`W8` (`MR-S8` base)** becomes the first MosaicRV tier to break **`10.0 CM/MHz`**, reaching **`10.1122 CM/MHz`** (`98,890` cycles, **`3.344 IPC`** on `coremark_perf_rv64gc`) and **`9.6273 CM/MHz`** RVA23 (`+2.00%` Geomean IPC).
  - All **`7/7`** tiers achieve strictly positive Geomean IPC gains (`+0.58%` to `+2.00%`) driven by zero-FF-cost RAT Move/Zero-Idiom Elimination and the 256-entry Store-Set MDP.

---

## 6. Independent Native `Yosys 0.69` + `OpenROAD` High-Fmax STA & Power Audit (`22/22` Corners PASS)

Every block below was independently synthesized from merged `master` (`HEAD 2724519e`) with native `yosys 0.69+post` + `yosys-slang` (`alumacc`, timing-driven `abc`, SRAM macro abstraction for `bits >= 2048, RD <= 4, WR <= 4`) and analyzed in **OpenROAD** (`openroad/orfs:latest`) `repair_design` + LEF wire-RC STA + Liberty Power. Every one of the `22/22` netlists verified **`0` `$mod`, `0` `$div`, `0` `$dlatch`, and `LTP = 0`** (no combinational loops).

### 6.1 `Nangate45` (45nm, `NAND2_X1 = 0.798 µm²`, Power @ `500 MHz` / `1.1V`)

| Target Block | Wave 14B/13 `kGE` → **Wave 14C `kGE`** | FFs | SRAM (`KiB`) | Wave 14B/13 R2R `Fmax` → **Wave 14C R2R `Fmax` (Jump)** | W14C ALL `Fmax` | Power `@500 MHz` |
| :--- | :---: | ---: | ---: | :---: | ---: | ---: |
| **`mosaic_chimera_v2_fe`** | `295.29` → **`274.89`** (`-6.9%`) | `14,477` | `14` (`27.79`) | `65.1` → **`289.9 MHz` (`4.45×`!)** | `262.4 MHz` | `61.00 mW` |
| **`mosaic_chimera_emitter`** | `90.72` → **`73.94`** (`-18.5%`) | `2,436` | `4` (`8.00`) | `122.6` → **`303.8 MHz` (`2.48×`!)** | `256.3 MHz` | `15.70 mW` |
| **`mosaic_chimera_cbc` (`256×2w`)** | `96.94` → **`91.49`** (`-5.6%`) | `3,642` | `3` (`12.03`) | `125.2` → **`549.1 MHz` (`4.39×`!)** | `483.3 MHz` | `17.10 mW` |
| **`mosaic_fpu` (`PIPE_FMA=0`)** | `63.47` *(comb ref)* | `451` | `0` | `229.6 MHz` | `107.6 MHz` | `19.40 mW` |
| **`mosaic_fpu` (`PIPE_FMA=1`, 3-stg scalar)** | `64.33` → **`64.52`** (`+0.3%`) | `957` | `0` | `267.9` → **`267.9 MHz`** | `258.7 MHz` | `16.40 mW` |
| **`mosaic_fpu` (`PIPE_FMA_DEEP=1`, 6-stg VPU)** | *(NEW)* **`73.90`** | `2,198` | `0` | `267.9` → **`451.1 MHz` (`1.68×`!)** | `403.6 MHz` | `20.80 mW` |
| **`mosaic_vpu_pipe128` (`L1`, 128b)** | `302.88` → **`334.11`** (`+10.3%`) | `10,829` | `1` (`0.50`) | `160.0` → **`408.3 MHz` (`2.55×`!)** | **`408.3 MHz`** | `85.40 mW` |
| **`mosaic_vpu_pipe128` (`L2`, 256b)** | `595.08` → **`635.12`** (`+6.7%`) | `17,871` | `3` (`0.81`) | `151.1` → **`398.6 MHz` (`2.64×`!)** | **`398.6 MHz`** | `162.00 mW` |
| **`mosaic_rename` (`W1` + Move/Zero-Elim)** | `56.60` → **`58.04`** (`+2.5%`) | `3,155` (`+0`) | `0` | **`526.0 MHz`** (`>= 500 MHz` PASS) | **`526.0 MHz`** | `13.30 mW` |
| **`mosaic_rename` (`W4-MCU 8-lane`)** | `278.4` → **`283.03`** (`+1.7%`) | `5,398` (`+0`) | `0` | `166.9` → **`168.3 MHz`** (`+0.8%`) | **`168.3 MHz`** | `43.30 mW` |
| **`mosaic_amo_unit` (`+128b amocas.q`)** | `9.02` → **`10.43`** (`+1.41 kGE`) | `847` | `0` | **`744.0 MHz`** (`>= 700 MHz` PASS) | **`744.0 MHz`** | `4.49 mW` |

### 6.2 `Sky130HD` (130nm, `sky130_fd_sc_hd__nand2_1 = 3.7536 µm²`, Power @ `100 MHz` / `1.8V`)

| Target Block | Wave 14B/13 `kGE` → **Wave 14C `kGE`** | FFs | SRAM (`KiB`) | Wave 14B/13 R2R `Fmax` → **Wave 14C R2R `Fmax` (Jump)** | W14C ALL `Fmax` | Power `@100 MHz` |
| :--- | :---: | ---: | ---: | :---: | ---: | ---: |
| **`mosaic_chimera_v2_fe`** | `295.37` → **`277.89`** (`-5.9%`) | `14,477` | `14` (`27.79`) | `18.7` → **`64.4 MHz` (`3.44×`!)** | `61.4 MHz` | `68.70 mW` |
| **`mosaic_chimera_emitter`** | `92.83` → **`75.11`** (`-19.1%`) | `2,436` | `4` (`8.00`) | `27.6` → **`66.2 MHz` (`2.40×`!)** | `60.4 MHz` | `11.40 mW` |
| **`mosaic_chimera_cbc` (`256×2w`)** | `101.77` → **`87.45`** (`-14.1%`) | `3,642` | `3` (`12.03`) | `48.4` → **`123.0 MHz` (`2.54×`!)** | `113.0 MHz` | `19.10 mW` |
| **`mosaic_fpu` (`PIPE_FMA=0`)** | `69.70` *(comb ref)* | `451` | `0` | `50.4 MHz` | `25.2 MHz` | `14.50 mW` |
| **`mosaic_fpu` (`PIPE_FMA=1`, 3-stg scalar)** | `69.14` → **`69.33`** (`+0.3%`) | `957` | `0` | `57.8` → **`57.8 MHz`** | `57.8 MHz` | `13.20 mW` |
| **`mosaic_fpu` (`PIPE_FMA_DEEP=1`, 6-stg VPU)** | *(NEW)* **`79.47`** | `2,198` | `0` | `57.8` → **`100.4 MHz` (`1.74×`!)** | `92.8 MHz` | `20.60 mW` |
| **`mosaic_vpu_pipe128` (`L1`, 128b)** | `322.30` → **`357.23`** (`+10.8%`) | `10,829` | `1` (`0.50`) | `34.4` → **`86.2 MHz` (`2.51×`!)** | **`86.2 MHz`** | `80.90 mW` |
| **`mosaic_vpu_pipe128` (`L2`, 256b)** | `635.28` → **`681.22`** (`+7.2%`) | `17,871` | `3` (`0.81`) | `12.8` → **`87.4 MHz` (`6.83×`!)** | **`87.4 MHz`** | `145.00 mW` |
| **`mosaic_rename` (`W1` + Move/Zero-Elim)** | `55.9` → **`57.25`** | `3,155` (`+0`) | `0` | **`128.7 MHz`** | `121.3 MHz` | `15.50 mW` |
| **`mosaic_rename` (`W4-MCU 8-lane`)** | `272.7` → **`277.19`** | `5,398` (`+0`) | `0` | **`41.0 MHz`** | **`41.0 MHz`** | `43.70 mW` |
| **`mosaic_amo_unit` (`+128b amocas.q`)** | `9.82` → **`11.51`** (`+1.69 kGE`) | `847` | `0` | `70.8` → **`114.4 MHz`** (`+61.6%`) | **`114.4 MHz`** | `4.30 mW` |

- **STA Highlights:** `mosaic_chimera_emitter` simultaneously shrank **`-18.5%` / `-19.1%`** while jumping **`2.48×` / `2.40×`** in Fmax (now **`-90.2%` area and `7.6×` Fmax** vs. legacy v0.4 `microvm`!); `mosaic_vpu_pipe128` (`L1`/`L2`) broke **`408.3 / 398.6 MHz`** on `N45` (`2.55×–2.64×`) and **`86.2 / 87.4 MHz`** on `Sky130HD` (**`6.83×`** on `L2`!); `mosaic_rename` added Zero-Idiom & Move-Elimination with **`0` extra FFs** and **`526.0 MHz`** (`W1`); and `mosaic_amo_unit` added full 128-bit `amocas.q` for only **`+1.41 kGE`** at **`744.0 MHz` (`N45`) / `114.4 MHz` (`Sky130HD`)**.

---

## 7. Independent 16/16 Dual-130nm 0-DRC / 0-Hold OpenROAD P&R Audit (`PASS`, `0` Errors)

Independently audited every committed artifact across [`products/w4_chimera_mpu/pnr/sky130hd/`](../../products/w4_chimera_mpu/pnr/sky130hd/PNR_SIGNOFF.md) (`8/8`) and [`products/w4_chimera_mpu/pnr/ihp_sg13g2/`](../../products/w4_chimera_mpu/pnr/ihp_sg13g2/PNR_SIGNOFF.md) (`8/8`):

- **Footprint & Artifact Integrity:** `du -sh products/w4_chimera_mpu/pnr` = **`12.5 MB`** (`12,804 KB < 15 MB` budget). All `16/16` `.def.xz` layouts and `_post_route.v.xz` gate netlists decompress cleanly with valid `DESIGN`/`DIEAREA`/`COMPONENTS`/`PINS`/`NETS`/`END DESIGN` and PDK stdcells (`sky130_fd_sc_hd__*` / `sg13g2_*`), real OpenRCX SPEF extractions (`rcx_summary.rpt`), **`0` TritonRoute DRC violations**, and **`hold_WNS >= +0.174 ns`** across BOTH register-to-register and full-design (including primary I/O) hold timing reports!

| Hardened Macro | PDK (`TT 25°C`) | `kGE` | Die (`µm × µm`) | Area (`mm²`) | WL (`mm`) | DRC | W14B → **W14C `Fmax` (`MHz`)** | **Hold WNS (`ns`)** | Power (`mW`) | 4-Edge Pins (W/E/N/S) |
| :--- | :--- | ---: | :--- | ---: | ---: | ---: | :---: | ---: | ---: | :--- |
| **`w4_chimera_mpu_bus_macro`** | **Sky130HD** (`1.80V`) | `70.23` | `940.75²` | `0.885` | `1,809.4` | **`0`** | `87.4` → **`149.8`** (`+71.4%`) | **`+0.216`** *(was -0.123)* | `79.90` `@150` | `207/346/137/367` (`1,057`) |
| **`w4_chimera_mpu_bus_macro`** | **IHP SG13G2** (`1.20V`) | `70.87` | `1258.65²` | `1.584` | `2,501.9` | **`0`** | `99.1` → **`205.8`** (`+107.7%`) | **`+0.195`** | `92.30` `@200` | `207/346/137/367` (`1,057`) |
| **`w4_chimera_mpu_variant_axi4`** | **Sky130HD** (`1.80V`) | `39.89` | `693.27²` | `0.481` | `929.9` | **`0`** | *(NEW)* **`152.3`** | **`+0.223`** | `39.20` `@150` | `245/346/137/115` (`843`) |
| **`w4_chimera_mpu_variant_axi4`** | **IHP SG13G2** (`1.20V`) | `42.11` | `945.87²` | `0.895` | `1,278.7` | **`0`** | *(NEW)* **`207.9`** | **`+0.191`** | `53.50` `@200` | `245/346/137/115` (`843`) |
| **`w4_chimera_mpu_variant_tilelink`** | **Sky130HD** (`1.80V`) | `42.40` | `709.37²` | `0.503` | `909.5` | **`0`** | *(NEW)* **`152.1`** | **`+0.216`** | `43.90` `@150` | `245/242/302/115` (`904`) |
| **`w4_chimera_mpu_variant_tilelink`** | **IHP SG13G2** (`1.20V`) | `44.04` | `964.31²` | `0.930` | `1,419.8` | **`0`** | *(NEW)* **`212.0`** | **`+0.193`** | `57.30` `@200` | `245/242/302/115` (`904`) |
| **`w4_chimera_mpu_variant_wishbone`** | **Sky130HD** (`1.80V`) | `39.87` | `668.56²` | `0.447` | `897.3` | **`0`** | *(NEW)* **`150.0`** | **`+0.243`** | `40.20` `@150` | `245/207/137/115` (`704`) |
| **`w4_chimera_mpu_variant_wishbone`** | **IHP SG13G2** (`1.20V`) | `41.97` | `917.78²` | `0.842` | `1,254.0` | **`0`** | *(NEW)* **`210.1`** | **`+0.198`** | `52.90` `@200` | `245/207/137/115` (`704`) |
| `w4_chimera_mpu_wishbone_bridge` | Sky130HD / IHP SG13G2 | `3.36` / `3.74` | `338²` / `394²` | `0.114` / `0.155` | `142` / `188` | **`0`** | **`363.1`** / **`406.8`** | **`+0.374`** / **`+0.237`** | `3.63` / `4.68` | `216/207/157/2` (`582`) |
| `w4_chimera_mpu_axi4_bridge` | Sky130HD / IHP SG13G2 | `3.53` / `3.56` | `564²` / `427²` | `0.318` / `0.182` | `216` / `190` | **`0`** | **`364.2`** / **`436.3`** | **`+0.373`** / **`+0.233`** | `3.83` / `4.86` | `216/346/157/2` (`721`) |
| `mosaic_ztso_snoop` (mono `LQ=16`) | Sky130HD / IHP SG13G2 | `27.07` / `28.25` | `482²` / `723²` | `0.232` / `0.523` | `640` / `868` | **`0`** | **`115.2`** / **`166.2`** | **`+0.174`** / **`+0.225`** | `19.50` / `29.70` | `94/60/67/2` (`223`) |
| `mosaic_chimera_ctrl` | Sky130HD / IHP SG13G2 | `5.28` / `4.98` | `515²` / `357²` | `0.265` / `0.127` | `146` / `152` | **`0`** | **`282.1`** / **`325.2`** | **`+0.365`** / **`+0.227`** | `4.98` / `6.35` | `195/289/188/2` (`674`) |

---

## 8. Final Signoff Verdict

**WAVE 14C VERIFICATION & HIGH-FMAX STA SIGNOFF: PASS (`100%` Gate Closure).**
- **Static & Docs:** `4/4` profile lint + `p3 lint-slang` + `8/8` tier `-Wall` + `5/5` P&R RTL `-Wall` + `3/3` SVG XML & Chrome render check + `make check-docs` + `make check-records` + `docs/` 100% untouched.
- **Formal & Mutants:** `32/32` SBY formal tasks PASS (`5/5` formal mutants KILLED) + `13/13` rename mutants KILLED.
- **Functional & Perf (`ZERO QEMU`):** `63/63` integrated unit cases + `7/7` `W4-MCU` dual-mem `amocas.q` + `tb_chimera_v2_emitter` + `5/5` live `tb_chimera_v2_wasm_bench` (`14.01×` vs SW @ `4.45×` FE Fmax = **`4.15×` net wall-clock gain**) + `tb_vpu_pipe128` (`L1` `279/279`, `L2` `281/281`, `II=1.00`) + `108/108` `Zfh`/`BF16` TB + `make -C products/w4_chimera_mpu verify` + Tang Mega 138K (`74,068` cyc) + **`42/42` 7-tier Spike-golden PASS** (`W4-Chimera-MPU` **`8.98–9.07 CM/MHz`**, `W8` **`10.11 CM/MHz`**, `W10` **`9.51–9.92 CM/MHz`**).
- **Physical Silicon:** `22/22` OpenROAD STA corners (`0` `$mod`/`$div`/`$dlatch`, `LTP=0`) + **`16/16` 0-DRC / 0-Hold (`>= +0.174 ns`) dual-130nm P&R macros** (`Sky130HD` `149.8–152.3 MHz` / `IHP SG13G2` `205.8–212.0 MHz`, `12.5 MB < 15 MB`).
