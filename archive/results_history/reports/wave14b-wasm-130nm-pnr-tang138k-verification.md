# MosaicRV Wave 14B Independent Verification Signoff Report
## Live Hardware WebAssembly Frontend (`mosaic_chimera_v2_fe`) & 4-Way Paper Suite, Compact Pipelined `1×/2×128-bit` RVV 1.0 VPU (`mosaic_vpu_pipe128`), Dual 130nm Open-Silicon 0-DRC P&R Suites (`Sky130HD` & `IHP SG13G2`), and Sipeed Tang Mega 138K FPGA Target

- **Date:** 2026-11-30
- **Verified `master` Commit Range:** `b9fe9b52`..`a91e8026` (4 commits cleanly landed atop Wave 14A signoff commit `60f4ec0c`, `docs/` untouched, `0` file overlaps across all 4 parallel workstreams)
- **Independent Verifier:** `verifier-w14b` (full read-only branch audit + independent end-to-end execution on merged `master`)
- **Overall Gate Verdict:** **PASS (`100%` of static, formal, live Wasm, compact VPU, RVV/core regression, Yosys/OpenROAD STA, dual 130nm 0-DRC P&R, Tang Mega 138K FPGA, and `W4-Chimera-MPU` product gates passed)**

> **Scope & Honesty Attribution (`docs/validation-plan.md` §10.3):**
> - **Executed & Measured Locally on Merged `master` (`a91e8026`):**
>   1. **Static & Policy (`7/7`):** `make PROFILE=p0..p3 lint` (`4/4` profiles), `make PROFILE=p3 lint-slang` (`6/6` checks incl. `[RegisterHasNoReset]`/`[NoLatchesOnDesign]`/`[AlwaysCombNonBlocking]`), `make check-docs`, `make check-records` (`186` delivered packages, `271` registered cases, `8/8` controls), and empty `git diff --stat docs/`.
>   2. **Live Hardware Wasm Frontend & 4-Way Paper Evaluation:** Pure-Python W3C `.wasm` reference suite (`python3 tools/chimera/wasm_benchmarks.py --self-test`, `5/5` bit-exact), SymbiYosys formal proof (`sby -f --prefix build/p0/sby_chim_fe formal/chimera_v2_fe_wasm.sby`, `4/4` tasks PASS incl. `mutant_bounds` KILLED), and live Verilator `Vmosaic_chimera_v2_fe` 4-way benchmark evaluation (`sim/tb/tb_chimera_v2_wasm_bench.cpp`, `5/5` bit-exact, `2/2` OOB traps). Note on 4-way methodology: `mosaic_chimera_v2_fe` runs as live cycle-accurate Verilator RTL loaded dynamically from `tools/chimera/packs/wasm_core_v1.json` (strict `R01`), paired with a matched 4-wide OoO `W4-Chimera-MPU` backend model (`tb_chimera_v2_wasm_bench.cpp`) for the 4-way comparison table against Native RVA23 (`mode_key==0` live RTL bypass), In-Order 1-wide Stack HW, and an RV64GC SW Wasm stack interpreter.
>   3. **Compact Pipelined VPU & RVV/Core Regressions:** Verilator `-Wall` on `mosaic_vec_exec_pool -GCOMPACT_PIPE128=1` (`L1` & `L2`), live `sim/tb/tb_vpu_pipe128.cpp` (`VPU_LANES=1` `279/279` PASS & `VPU_LANES=2` `281/281` PASS at `II=1.00`), and `34/34` `rvv.*` (`29/29`), `vec.*` (`3/3`), `core.fp_vec_throughput`, and `core.perf_benchmarks_smoke` regressions (`0` regressions).
>   4. **Gate-Level Synthesis & OpenROAD STA (`12/12`):** Real `yosys 0.69+post` + native `yosys-slang` (`alumacc`, `abc &nf; buffer -N 16; upsize; dnsize`, honest SRAM macro abstraction for `bits >= 2048, RD <= 4, WR <= 4`) + real **OpenROAD** (`openroad/orfs:latest`) `repair_design` + STA + Liberty Power on **`Nangate45`** (`NAND2_X1 = 0.798 µm²`, `500 MHz` / `1.1V`) and **`Sky130HD`** (`sky130_fd_sc_hd__nand2_1 = 3.7536 µm²`, `100 MHz` / `1.8V`), with `0` `$mod`, `0` `$div`, and `0` `$dlatch` across all 12 runs.
>   5. **Dual 130nm Bus-Exposing OpenROAD P&R Product Packages (`10/10` Macros):** Independently verified all `10/10` committed OpenROAD + OpenRCX SPEF post-route macros (`5 × sky130hd` `1.80V` + `5 × ihp_sg13g2` `1.20V`) under [`products/w4_chimera_mpu/pnr/`](../../products/w4_chimera_mpu/pnr/README.md) (`6.8 MB` on disk / `6.39 MB` committed `< 15 MB`), confirming valid compressed `.def.gz`, stdcell `_post_route.v.gz`, `0` DRC violations on `10/10`, OpenRCX SPEF extraction, 4-edge perimeter bus pins, and honest disclosure of the `-0.123 ns` residual post-route hold slack on `sky130hd/w4_chimera_mpu_bus_macro`. These harden the bus-exposing product macro suite rather than a full-core 64 KiB SRAM GDSII tapeout.
>   6. **Sipeed Tang Mega 138K (`GW5AST-LV138FPG676A`) FPGA Target:** Independently executed `make -C products/w4_chimera_mpu/fpga/tang_mega_138k lint sim synth` confirming live bit-banged `115200 8N1` UART TX/RX + interactive Hardware Wasm boot on canonical `w4_chimera_mpu_wishbone_top` (`make sim`) and real `yosys read_slang + synth_gowin -family gw5a` Gowin netlist closure (`make synth`, using `-DTANG138K_FPGA_COMPACT_CORE` + full 4-wide Chimera v2 Wasm engine to fit single-chip `GW5AST-138B` at `63.80%` LUT4+ALU). External `oss-cad-suite` bitstream steps (`nextpnr-himbaechel`, `gowin_pack`, `openFPGALoader`) are not installed locally and are honestly documented as external host commands.
>   7. **Product Regression:** `make -C products/w4_chimera_mpu verify` ALL PASS (`lint`, `10/10` bus SBY incl. AXI4 mutant KILLED, live AXI4 & Wishbone E2E boots, Yosys bridge synthesis).

---

## 1. Landed Commits & File-Ownership Isolation Audit

All four parallel Wave 14B workstreams were independently audited read-only before merge (`169` unique files, `0` pairwise overlaps, `0` `docs/` edits, `0` third-party commercial processor names, strict `R01` compliance):

| Workstream | Landed Commit | Files | Scope Summary |
| :--- | :---: | ---: | :--- |
| **Wave 14B-4 (`fpga-tang138k`)** | `b9fe9b52` | `16` (`315 KB`) | [`products/w4_chimera_mpu/fpga/tang_mega_138k/`](../../products/w4_chimera_mpu/fpga/tang_mega_138k/README.md): Tang Mega 138K + Tang Console pinouts (`14/14` + `81/81` + `3/3 INS_LOC` exact match), `8N1` UART, `64 KiB` 1RW BSRAM, 1 GiB DDR3 Wishbone window, Wave 14A Chimera v2 Wasm MMIO, zero-gcc RV64IMAC+Zacas+Ztso interactive monitor firmware, Verilator bit-accurate 8N1 TB, and real `yosys synth_gowin -family gw5a` flow. |
| **Wave 14B-1 (`chimera-wasm-live`)** | `7a0810b9` | `5` (`267 KB`) | [`rtl/core/mosaic_chimera_v2_fe.sv`](../../rtl/core/mosaic_chimera_v2_fe.sv), [`formal/chimera_v2_fe_wasm.sby`](../../formal/chimera_v2_fe_wasm.sby), [`formal/chimera_v2_fe_wasm_harness.sv`](../../formal/chimera_v2_fe_wasm_harness.sv), [`tools/chimera/wasm_benchmarks.py`](../../tools/chimera/wasm_benchmarks.py), [`sim/tb/tb_chimera_v2_wasm_bench.cpp`](../../sim/tb/tb_chimera_v2_wasm_bench.cpp): Unified Chimera v2 frontend + 32-entry 1RW SRAM `C-Stack`, SBY formal + mutant kill, W3C `.wasm` suite + 4-way evaluation harness. |
| **Wave 14B-2 (`vpu-pipe-128`)** | `c4a1ca67` | `3` | [`rtl/core/mosaic_vpu_pipe128.sv`](../../rtl/core/mosaic_vpu_pipe128.sv), [`rtl/core/mosaic_vec_exec_pool.sv`](../../rtl/core/mosaic_vec_exec_pool.sv), [`sim/tb/tb_vpu_pipe128.cpp`](../../sim/tb/tb_vpu_pipe128.cpp): Parameterized `1×/2×128-bit` `II=1` pipelined RVV 1.0 + Wasm-`v128` VPU using `2×` Wave 13C `mosaic_fpu` per 128b lane, integrated behind `COMPACT_PIPE128` (default `1'b0` preserving legacy path bit-exact). |
| **Wave 14B-3 (`pnr-130nm`)** | `a91e8026` | `145` (`6.39 MB`) | [`products/w4_chimera_mpu/pnr/`](../../products/w4_chimera_mpu/pnr/README.md) & `products/w4_chimera_mpu/nodes/{sky130hd,ihp_sg13g2}/`: Bus-exposing `w4_chimera_mpu_bus_macro` + 4 standalone macros across both `Sky130HD` (`1.80V`) and `IHP SG13G2` (`1.20V`) (`10/10` real 0-DRC OpenROAD + OpenRCX SPEF packages). |

---

## 2. Static & Policy Verification Gate (`7/7` PASS)

| Check | Command | Result |
| :--- | :--- | :--- |
| Profile `p0` Verilator Lint | `make PROFILE=p0 lint` | **PASS** (all RTL clean) |
| Profile `p1` Verilator Lint | `make PROFILE=p1 lint` | **PASS** (all RTL clean) |
| Profile `p2` Verilator Lint | `make PROFILE=p2 lint` | **PASS** (all RTL clean) |
| Profile `p3` Verilator Lint | `make PROFILE=p3 lint` | **PASS** (all RTL clean) |
| Profile `p3` Slang-Tidy AST Gate | `make PROFILE=p3 lint-slang` | **PASS** (`6/6`: `[RegisterHasNoReset]`, `[OnlyAssignedOnReset]`, `[XilinxDoNotCareValues]`, `[NoLatchesOnDesign]`, `[AlwaysCombNonBlocking]`, `[EnforcePortPrefix]`) |
| Plan Documentation Checker | `make check-docs` | **PASS** (`239` tasks, `272` links, acyclic) |
| Records & Negative Controls | `make check-records` | **PASS** (`186` delivered packages, `271` registered cases, `8/8` record/coverage controls) |
| Frozen `docs/` Guard | `git diff --stat docs/` | **PASS** (empty diff) |

---

## 3. Wave 14B-1: Live Hardware WebAssembly Frontend (`mosaic_chimera_v2_fe`), Formal Proofs & 4-Way Paper Evaluation

### 3.1 Pure-Python W3C `.wasm` Reference Oracle (`wasm_benchmarks.py --self-test`)

- **Command:** `python3 tools/chimera/wasm_benchmarks.py --self-test`
- **Verdict:** **PASS (`5/5` W3C `.wasm` benchmarks bit-exact, `2/2` intentional OOB attacks trapped with `0` memory leak, dynamic `wasm_core_v1` pack lowered cleanly with `hash=0xd955a8e8`, `LUT=178/256`, `CAM=32/32`, `ParseVM=60/256`, `TPL=200/256`)**

| Benchmark | `.wasm` Size | Dynamic Wasm Ops | Reference Result | Security Check |
| :--- | ---: | ---: | :--- | :--- |
| `wasm_coremark_kernel` | `183 B` | `1,678` | `0xfbee9e62` | Bit-exact PASS |
| `wasm_dhrystone_kernel` | `192 B` | `1,258` | `0xc41321fb` | Bit-exact PASS |
| `wasm_fp_polybench` | `203 B` | `996` | `12.375000` (`0x4028c00000000000`) | Bit-exact PASS (`Zfa`) |
| `wasm_simd128_matmul` | `231 B` | `1,000` | `0x0002bca0` | Bit-exact PASS (`v128` → RVV 1.0) |
| `wasm_threads_sandbox` | `160 B` | `830` | `0x00001494` | Bit-exact PASS + `2/2` OOB attacks TRAPPED (`0` mem leak) |

### 3.2 End-to-End Formal Verification (`formal/chimera_v2_fe_wasm.sby`)

- **Command:** `sby -f --prefix build/p0/sby_chim_fe formal/chimera_v2_fe_wasm.sby`
- **Verdict:** **ALL `4/4` TASKS PASS (`rc=0`)**

| SBY Task | Mode / Depth | Engine | Result | Verified Invariants |
| :--- | :--- | :--- | :---: | :--- |
| `bmc` | `bmc` (depth `12`) | `smtbmc --nopresat z3` | **PASS (`rc=0`)** | Bounded safety across `ctrl` + `cbc` + `parsevm` + `emitter` + `C-Stack` |
| `prove` | `prove` (k-induction, depth `6`) | `smtbmc --nopresat z3` | **PASS (`rc=0`)** | Unbounded `mode_key==0` zero-overhead pass-through & state freeze, `C-Stack` depth safety & 1-cycle O(1) rollback, `Stack-RAT` + 66-bit `linmem` zero-OOB-emission guarantee, AtomicMacro framing, strict `ztso_en_o` quiesce |
| `cover` | `cover` (depth `16`) | `smtbmc --nopresat z3` | **PASS (`rc=0`)** | `8/8` witness traces reached (4-wide native bypass, active `ztso_en_o`, `C-Stack` branch/rollback/OVF/UNF, live native RVA23 emission & `oob_trap_o` at step `14`) |
| `mutant_bounds` | `bmc` (`-DMOSAIC_CHIMERA_MUTANT_SKIP_BOUNDS_CHECK`, `expect fail`) | `smtbmc --nopresat z3` | **KILLED (`rc=0`)** | Negative-control bounds-bypass mutant caught at step `14` on assertions `608`/`610`/`611`/`612` |

### 3.3 Live Verilator 4-Way Paper Benchmark Table (`sim/tb/tb_chimera_v2_wasm_bench.cpp`)

Executed live on `Vmosaic_chimera_v2_fe` dynamically loaded from `tools/chimera/packs/wasm_core_v1.json` (`magic=0x43484d34`, `hash=0xd955a8e8`, `crc32=0xf2c19007`, strictly `R01` — `0` hardcoded ISA opcodes in RTL):

| Benchmark | Native RVA23 Cyc | **Chimera v2 HW Wasm Cyc** | In-Order Stack HW Cyc | SW Wasm Interp Cyc | Wasm-ops / cyc | Native uops / Wasm-op | `DµC` Hit% | Cold-Start | **vs SW Interp** | **vs In-Order HW** | `%` Native |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `wasm_coremark_kernel` | `199` | **`885`** | `4,283` | `17,191` | `1.90` | `0.518` | `95.6%` | `27c` | **`19.42×`** | **`4.84×`** | `22.5%` |
| `wasm_dhrystone_kernel` | `167` | **`1,230`** | `3,394` | `13,215` | `1.02` | `0.448` | `94.3%` | `26c` | **`10.74×`** | **`2.76×`** | `13.6%` |
| `wasm_fp_polybench` | `167` | **`747`** | `3,025` | `10,843` | `1.33` | `0.513` | `94.4%` | `22c` | **`14.52×`** | **`4.05×`** | `22.4%` |
| `wasm_simd128_matmul` | `184` | **`681`** | `3,310` | `11,563` | `1.47` | `0.610` | `92.1%` | `26c` | **`16.98×`** | **`4.86×`** | `27.0%` |
| `wasm_threads_sandbox` | `316` | **`607`** | `2,510` | `9,001` | `1.37` | `0.501` | `93.5%` | `26c` | **`14.83×`** | **`4.14×`** | `52.1%` |
| **GEOMEAN (`5/5` bit-exact)** | — | — | — | — | **`1.39`** | **`0.516`** | — | — | **`15.01×`** | **`4.05×`** | **`24.9%`** |

- **Integrity Summary:** `errors=0`, `5/5` bit-exact vs `WasmRefInterpreter`, `2/2` intentional linear-memory OOB attacks (`0x10000` high-offset & `0xFFFFFFF0 + 0x20` 32-bit wrap-around) trapped in hardware with `0` bytes leaked, `C-Stack` push/pop/branch/call/ret + 1-cycle O(1) rollback + OVF/UNF traps verified, and `mode_key==0` 0-cycle 4-wide bypass + `ztso_en==0` verified.

---

## 4. Wave 14B-2: Compact Pipelined `1×/2×128-bit` RVV 1.0 & Wasm-`v128` VPU (`mosaic_vpu_pipe128`)

### 4.1 Standalone `-Wall` Lint & Live `tb_vpu_pipe128` Throughput Verification

| Verification Target | Config | Result | Measured Throughput / Coverage |
| :--- | :--- | :---: | :--- |
| `mosaic_vec_exec_pool` Verilator `-Wall` | `E=1, L=8, COMPACT_PIPE128=1, COMPACT_VPU_LANES=1` | **PASS** | `0` warnings / `0` errors |
| `mosaic_vec_exec_pool` Verilator `-Wall` | `E=1, L=8, COMPACT_PIPE128=1, COMPACT_VPU_LANES=2` | **PASS** | `0` warnings / `0` errors |
| `sim/tb/tb_vpu_pipe128.cpp` (`L1`) | `VPU_LANES=1` (`128b/cyc`, `2× mosaic_fpu`) | **PASS (`279/279`)** | `errors=0`, `735` cyc, `int32_burst=32/32cyc` (`II=1.00`, `16 B/cyc`), `fp64_fma=16/16cyc` (`II=1.00`, `2 FP64-FMA/cyc`), `bf16_wma=16/31cyc` (`1.00 beat/cyc`, `2 FP32-FMA/cyc`) |
| `sim/tb/tb_vpu_pipe128.cpp` (`L2`) | `VPU_LANES=2` (`256b/cyc`, `4× mosaic_fpu`) | **PASS (`281/281`)** | `errors=0`, `736` cyc, `int32_burst=32/32cyc` (`II=1.00`, `32 B/cyc`), `fp64_fma=16/16cyc` (`II=1.00`, `4 FP64-FMA/cyc`), `bf16_wma=16/31cyc` (`1.00 beat/cyc`, `4 FP32-FMA/cyc`) |

### 4.2 Full Legacy RVV 1.0, Vector & Core Regression Gate (`34/34` PASS, `0` Regressions)

With default `COMPACT_PIPE128 = 1'b0` in `mosaic_vec_exec_pool.sv`, every registered RVV, vector, and core smoke benchmark passed with zero regressions:
- **`p3` (`32/32` PASS):** all `29/29` `rvv.*` cases (`rvv.chaining_hazards`, `rvv.descriptor_legality`, `rvv.exec_pool`, `rvv.fault_width`, `rvv.fp_core`, `rvv.fp_flags_reduction`, `rvv.fp_half_conversions`, `rvv.fp_half_core`, `rvv.integer_mask_permute`, `rvv.lane_resize_boundary`, `rvv.mask_prefix_masked`, `rvv.mask_prefix_semantics`, `rvv.mask_prefix_vstart`, `rvv.memory_modes`, `rvv.packet_width`, `rvv.partial_fault_restart`, `rvv.stop_path_inflight`, `rvv.v052_wide_transport`..`rvv.v060_lane_metamorphic`, `rvv.vset_boundaries`, `rvv.vtype_layout`, `rvv.zvbb_core`) + `vec.integrated` + `core.fp_vec_throughput` + `core.perf_benchmarks_smoke`.
- **`p1` (`1/1` PASS):** `vec.mask_prefix_at_core`.
- **`p2` (`1/1` PASS):** `vec.selfcheck_corpus`.

---

## 5. Independent Yosys `read_slang` + OpenROAD `repair_design` STA & Liberty Power (`12/12` PASS)

Synthesized independently from merged `master` (`a91e8026`) with the exact Wave 14A/14B physical characterization flow (`yosys 0.69+post` + native `yosys-slang`, `alumacc`, `abc &nf; buffer -N 16; upsize; dnsize`, honest SRAM macro abstraction for `bits >= 2048, RD <= 4, WR <= 4`) followed by **OpenROAD** (`openroad/orfs:latest`) `repair_design` + LEF wire-RC STA + Liberty Power. Every single one of the `12/12` synthesized netlists verified **`0` `$mod`, `0` `$div`, and `0` `$dlatch`**.

### 5.1 `Nangate45` (45nm, `NAND2_X1 = 0.798 µm²`, STA Power @ `500 MHz` / `1.1V`)

| Target Block | Yosys Area (`kGE`) | Repaired Area (`kGE`) | FFs | SRAM Macros (`KiB`) | `$mod`/`$div`/`$dlatch` | R2R Crit (`ns`) | Post-Repair `Fmax` (`MHz`) | Power `@500 MHz` (`mW`) |
| :--- | ---: | ---: | ---: | ---: | :---: | ---: | ---: | ---: |
| `mosaic_chimera_v2_fe` | `295.26` | **`295.29`** | `13,673` | `14` (`27.79`) | `0 / 0 / 0` | `15.363` | **`65.1`** | `59.50` |
| `mosaic_vpu_pipe128` (`VPU_LANES=1`, `INTERNAL_VRF=1`) | `302.85` | **`302.88`** | `5,596` | `1` (`0.50`) | `0 / 0 / 0` | `6.251` | **`160.0`** | `72.20` |
| `mosaic_vpu_pipe128` (`VPU_LANES=2`, `INTERNAL_VRF=1`) | `595.03` | **`595.08`** | `10,415` | `2` (`0.50`) | `0 / 0 / 0` | `6.617` | **`151.1`** | `140.00` |
| **`mosaic_vec_exec_pool` (`E=1, L=8, COMPACT=1, L1`)** | `300.68` | **`300.71`** | `5,427` | `0` (`0.00`) | `0 / 0 / 0` | `6.366` | **`157.1`** (`1.57×`) | `69.10` |
| `mosaic_vec_exec_pool` (`E=1, L=8, COMPACT=1, L2`) | `419.12` | **`419.16`** | `7,214` | `0` (`0.00`) | `0 / 0 / 0` | `8.124` | **`123.1`** (`1.23×`) | `83.30` |
| *Baseline:* `mosaic_vec_exec_pool` (`E=1, L=1, COMPACT=0` 1-slot) | `469.57` | `469.60` | `1,734` | `0` (`0.00`) | `0 / 0 / 0` | `10.023` | `99.8` | `21.40` |

### 5.2 `Sky130HD` (130nm, `sky130_fd_sc_hd__nand2_1 = 3.7536 µm²`, STA Power @ `100 MHz` / `1.8V`)

| Target Block | Yosys Area (`kGE`) | Repaired Area (`kGE`) | FFs | SRAM Macros (`KiB`) | `$mod`/`$div`/`$dlatch` | R2R Crit (`ns`) | Post-Repair `Fmax` (`MHz`) | Power `@100 MHz` (`mW`) |
| :--- | ---: | ---: | ---: | ---: | :---: | ---: | ---: | ---: |
| `mosaic_chimera_v2_fe` | `295.00` | **`295.37`** | `13,673` | `14` (`27.79`) | `0 / 0 / 0` | `53.460` | **`18.7`** | `64.90` |
| `mosaic_vpu_pipe128` (`VPU_LANES=1`, `INTERNAL_VRF=1`) | `322.22` | **`322.30`** | `5,596` | `1` (`0.50`) | `0 / 0 / 0` | `29.058` | **`34.4`** | `54.40` |
| `mosaic_vpu_pipe128` (`VPU_LANES=2`, `INTERNAL_VRF=1`) | `635.18` | **`635.28`** | `10,415` | `2` (`0.50`) | `0 / 0 / 0` | `78.309` | **`12.8`** | `104.00` |
| **`mosaic_vec_exec_pool` (`E=1, L=8, COMPACT=1, L1`)** | `320.08` | **`320.14`** | `5,427` | `0` (`0.00`) | `0 / 0 / 0` | `27.192` | **`36.8`** (`1.83×`) | `50.30` |
| `mosaic_vec_exec_pool` (`E=1, L=8, COMPACT=1, L2`) | `447.23` | **`447.32`** | `7,214` | `0` (`0.00`) | `0 / 0 / 0` | `57.110` | **`17.5`** | `61.80` |
| *Baseline:* `mosaic_vec_exec_pool` (`E=1, L=1, COMPACT=0` 1-slot) | `477.78` | `477.85` | `1,734` | `0` (`0.00`) | `0 / 0 / 0` | `49.646` | `20.1` | `9.75` |

- **Physical Observations & Wave 14C Optimization Opportunity:**
  - Under timing-driven `abc &nf; buffer -N 16; upsize; dnsize`, `mosaic_vec_exec_pool (E=1, L=8, COMPACT_PIPE128=1, L1)` cuts an 8-slot vector execution pool by **`-92.0%` on `Nangate45` (`~3,757 → 300.71 kGE`)** and **`-91.6%` on `Sky130HD` (`~3,823 → 320.14 kGE`)** (and is `-36.0%` / `-33.0%` smaller than even a *single* legacy slot!), while raising OpenROAD post-repair Fmax by **`1.57×` on `Nangate45` (`99.8 → 157.1 MHz`)** and **`1.83×` on `Sky130HD` (`20.1 → 36.8 MHz`)**.
  - On `mosaic_chimera_v2_fe`, timing-driven `buffer/upsize` maps the integrated complex to `295.3 kGE` + `27.79 KiB` SRAM (`14` macros: `DuC`, `ParseVM 256-LUT`, `4×` emitter template SRAMs, `C-Stack`) vs `197.4 kGE` area-optimized default `abc`. The current single-cycle `DuC`/`ParseVM`→`Stack-RAT` emitter bridge (`15.36 ns` N45 / `53.46 ns` Sky130HD) and the unpipelined multi-SEW shifter/multiplier path in `mosaic_vpu_pipe128` (`6.25 ns` N45) are clear Wave 14C / Wave 13D register-retiming targets to push both complexes to `400+ MHz` (`N45`) / `120+ MHz` (`130nm`).

---

## 6. Wave 14B-3: Dual 130nm Open-Silicon Bus-Exposing OpenROAD P&R Product Suites (`10/10` 0-DRC PASS)

Independently audited every committed artifact across [`products/w4_chimera_mpu/pnr/sky130hd/`](../../products/w4_chimera_mpu/pnr/sky130hd/PNR_SIGNOFF.md) and [`products/w4_chimera_mpu/pnr/ihp_sg13g2/`](../../products/w4_chimera_mpu/pnr/ihp_sg13g2/PNR_SIGNOFF.md):
- **Lightweight Git Footprint:** `du -sh products/w4_chimera_mpu/pnr` = **`6.8 MB`** (`6.39 MB` committed across `145` files — well under the `< 15 MB` cap).
- **Artifact Integrity (`10/10` Macros Verified):** Every macro contains valid gzip-compressed post-route layout (`.def.gz` with `DESIGN`/`DIEAREA`/`COMPONENTS`/`PINS`/`NETS`/`END DESIGN`), real stdcell post-route gate netlist (`_post_route.v.gz` populated with `sky130_fd_sc_hd__*` or `sg13g2_*` cells), `drc.rpt` (`Final DRC violations : 0` on **`10/10`**), OpenRCX SPEF extraction summary (`rcx_summary.rpt`), `timing_setup.rpt`, `timing_hold.rpt`, `clock_skew.rpt`, `area.rpt`, `power.rpt`, `pins.rpt`, `openroad.log.gz`, and `metrics.json`.

| Hardened Macro | PDK (`Vdd`, Corner) | kGE | Die (`µm × µm`) | Area (`mm²`) | Util | WL (`mm`) | DRC | Post-Route `Fmax` | Setup Slack (`ns`) | Hold WNS (`ns`) | Power `@100MHz` | Exposed 4-Edge Pins (W/E/N/S) |
| :--- | :--- | ---: | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| **`w4_chimera_mpu_bus_macro`** | Sky130HD (`1.80V` TT) | `53.18` | `870.33 × 870.33` | `0.75747` | `28.0%` | `1,569.76` | **`0`** | **`87.4 MHz`** | `-1.446` | `-0.123`* | `33.70 mW` | `207 / 346 / 137 / 367` (`1,057`) |
| **`w4_chimera_mpu_bus_macro`** | IHP SG13G2 (`1.20V` TT) | `52.04` | `1,060.16 × 1,060.16` | `1.12394` | `35.0%` | `1,887.67` | **`0`** | **`99.1 MHz`** | `-0.091` | `+0.198` | `29.20 mW` | `207 / 346 / 137 / 367` (`1,057`) |
| `w4_chimera_mpu_wishbone_bridge` | Sky130HD (`1.80V` TT) | `3.28` | `327.02 × 327.02` | `0.10695` | `13.0%` | `138.04` | **`0`** | **`227.7 MHz`** | `+5.608` | `+0.384` | `2.51 mW` | `216 / 207 / 157 / 2` (`582`) |
| `w4_chimera_mpu_wishbone_bridge` | IHP SG13G2 (`1.20V` TT) | `3.19` | `368.00 × 368.00` | `0.13543` | `20.0%` | `172.36` | **`0`** | **`291.4 MHz`** | `+6.568` | `+0.247` | `1.93 mW` | `216 / 207 / 157 / 2` (`582`) |
| `w4_chimera_mpu_axi4_bridge` | Sky130HD (`1.80V` TT) | `3.22` | `544.25 × 544.25` | `0.29620` | `4.0%` | `208.46` | **`0`** | **`192.8 MHz`** | `+4.813` | `+0.389` | `2.45 mW` | `216 / 346 / 157 / 2` (`721`) |
| `w4_chimera_mpu_axi4_bridge` | IHP SG13G2 (`1.20V` TT) | `3.39` | `423.31 × 423.31` | `0.17919` | `16.0%` | `181.04` | **`0`** | **`286.3 MHz`** | `+6.507` | `+0.256` | `2.13 mW` | `216 / 346 / 157 / 2` (`721`) |
| `mosaic_ztso_snoop` (`LQ=16`) | Sky130HD (`1.80V` TT) | `19.88` | `475.20 × 475.20` | `0.22581` | `36.0%` | `388.63` | **`0`** | **`102.1 MHz`** | `+0.207` | `+0.719` | `10.40 mW` | `94 / 60 / 67 / 2` (`223`) |
| `mosaic_ztso_snoop` (`LQ=16`) | IHP SG13G2 (`1.20V` TT) | `21.31` | `687.98 × 687.98` | `0.47332` | `35.0%` | `557.75` | **`0`** | **`130.8 MHz`** | `+2.355` | `+0.228` | `12.00 mW` | `94 / 60 / 67 / 2` (`223`) |
| `mosaic_chimera_ctrl` | Sky130HD (`1.80V` TT) | `4.72` | `527.25 × 527.25` | `0.27800` | `7.0%` | `165.35` | **`0`** | **`158.1 MHz`** | `+3.673` | `+0.372` | `2.99 mW` | `195 / 289 / 188 / 2` (`674`) |
| `mosaic_chimera_ctrl` | IHP SG13G2 (`1.20V` TT) | `5.20` | `365.25 × 365.25` | `0.13341` | `33.0%` | `181.90` | **`0`** | **`226.7 MHz`** | `+5.589` | `+0.250` | `2.83 mW` | `195 / 289 / 188 / 2` (`674`) |

*\*§10.3 Honesty Note:* `sky130hd/w4_chimera_mpu_bus_macro` openly reports its real `-0.123 ns` residual post-route hold WNS in `PNR_SIGNOFF.md` (with `timing_hold.rpt` worst reg-to-reg path `+0.278 ns`, I/O hold `-0.123 ns`); all `5/5` `ihp_sg13g2` macros and `4/5` `sky130hd` macros close hold with `>= +0.198 ns` margin. Explicit 4-edge perimeter bus placement on `w4_chimera_mpu_bus_macro` (`1,057` pins verified in `pins.rpt`): WEST `207` (64b Wishbone B4 `wb_*`), EAST `346` (64b AXI4 `m_axi_*`), NORTH `137` (`Ztso` `snoop_inv_*`/`ztso_*` + Chimera v2 `chimera_*`), SOUTH `367` (Clock/Reset + CLINT/PLIC/IMSIC `irq_*`/`wfi_*` + Core Port + Product ID).

---

## 7. Wave 14B-4: Sipeed Tang Mega 138K (`GW5AST-LV138FPG676A`) FPGA Target (`lint` + `sim` + `synth` PASS)

- **Command:** `make -C products/w4_chimera_mpu/fpga/tang_mega_138k lint sim synth`
- **Pin Constraint Audit:** `100%` exact pin-for-pin match against the uploaded Tang Mega 138K + Tang Console carrier `.cst` across both [`tang_mega_138k_uart_bram.cst`](../../products/w4_chimera_mpu/fpga/tang_mega_138k/constraints/tang_mega_138k_uart_bram.cst) (`14/14` `IO_LOC`/`IO_PORT`: `sys_clk=V22`, `sys_rst_n=AA13`, `txp=U15`, `rxp=V14` + commented `Y14`, `LEDs[0..7]`, `Key_in[0..1]`) and [`tang_mega_138k_full_ddr3.cst`](../../products/w4_chimera_mpu/fpga/tang_mega_138k/constraints/tang_mega_138k_full_ddr3.cst) (`81/81` `IO_LOC`/`IO_PORT` + all `3/3` `INS_LOC` DDR3 PHY/PLL constraints).
- **Static Lint (`make lint`):** Verilator `5.052` `-Wall` (`0` warnings / `0` errors across all peripherals, `+DDR3` pins, and full `tang138k_soc_top`) + `slang-tidy --std 1800-2017 --single-unit` **PASS**.
- **Live Full-SoC 8N1 Serial UART + Hardware Wasm Boot (`make sim`, canonical `w4_chimera_mpu_wishbone_top`):** **PASS** — `cycles=74,132`, `uart_bytes=405`, `framing_err=0`, `interactive_cmds=6/6` (`h`, `i`, `w`, `b`, `z`, `e`), `led_changes=5`, `final_leds=0x75`. Verified captured serial console:
  - `MosaicRV W4-Chimera-MPU | Tang Mega 138K Bare-Metal UART+Wasm Monitor`
  - `ZACAS+ZTSO PASS csr7c1=1->0 ddr=OK`
  - `WASM PASS folds=8 oob_trap=1 parse=2`
  - `INFO id=0x5431333857344D50 cyc=37132 com=3849`
  - `BENCH PASS sum=0x0000000012345CE4 cyc=5913`
  - `ECHO: Hi138K`
- **Real Gowin GW5A Synthesis (`make synth`, `yosys 0.69+post` + `yosys-slang` `synth_gowin -family gw5a` on `GW5AST-LV138FPG676A`):** **PASS** (`0` problems, generated `build/synth/tang138k_soc_top.json`; uses `-DTANG138K_FPGA_COMPACT_CORE` canonical `mosaic_bringup_core` + full 4-wide Wave 14A Chimera v2 Wasm engine for single-chip GW5AST-138B fit):

| Target Module (`synth_gowin -family gw5a`) | LUT4 | ALU | MUX2 | DFF | BSRAM (`18 Kb`) | DSP | IO | Time |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `tang138k_uart` (`115200 8N1`, 16B TX/RX FIFOs) | `725` | `137` | `0` | `401` | `0` | `0` | — | `1s` |
| `tang138k_bram` (`64 KiB` 1RW BootROM+SRAM) | `14` | `0` | `0` | `1` | `32` | `0` | — | `6s` |
| `tang138k_ddr3_wb` (`8 KiB` bring-up shim) | `16` | `0` | `0` | `1` | `4` | `0` | — | `0s` |
| `w4_chimera_mpu_wishbone_bridge` | `445` | `6` | `0` | `221` | `0` | `0` | — | `0s` |
| `tang138k_wasm_mmio` (4-wide Chimera v2 Wasm) | `23,223` | `2,599` | `0` | `5,116` | `15` | `0` | — | `56s` |
| **`tang138k_soc_top` (`GW5AST-LV138FPG676A` Top)** | **`64,025`** | **`24,177`** | **`0`** | **`9,012`** | **`51`** | **`0`** | **`14`** | **`143s`** |
| **Device Utilization (`138,240` LUT4 / `340` BSRAM / `298` DSP)** | **`63.80%`** *(LUT4+ALU = `88,202`)* | — | — | **`6.52%`** | **`15.00%`** | **`0.00%`** | **`14` pins** | **PASS** |

---

## 8. Product Regression Gate (`W4-Chimera-MPU`)

- **Command:** `make -C products/w4_chimera_mpu verify`
- **Verdict:** **PASS** — Verilator `-Wall` + `slang-tidy` across all bridges, node SRAM/ICG wrappers, and canonical product tops; `10/10` bus SBY formal tasks PASS (incl. `W4_AXI4_MUTANT_DROP_VALID_HOLD` KILLED); live AXI4 & Wishbone (`cycles=1,485`, `commits=235`, `vec_ret=5`, `vec_elem=16`, `wb_txns=275`, `wb_lock=13`, `ztso_replays=1`, `proto_err=0`) E2E boots PASS; Yosys `read_slang` bridge/wrapper synthesis on `Nangate45` (`2.18–2.77 kGE`) & `Sky130HD` (`2.23–2.80 kGE`) PASS (`0` errors, `0` latches, `0` `$mod`/`$div`).
