# MosaicRV Wave 15C Verification Report: Silicon-Correctness Hardening & Claim-Integrity Closure

**Date:** 2026-12-01  
**Baseline Commit:** `9198cc6e` (Wave 15B)  
**Target Scope:** Closure of all 4 P0 correctness defects, product-level regressions, and §10.3 claim-attribution hygiene items identified during independent external technical review prior to Wave 16A (`W4-Chimera-MPU-SMT` + core-integrated Chimera v2 Wasm + Window-1 `IHP SG13CMOS5L` lean `W2 Pod`).

> **Honesty & Attribution Boundary (`docs/validation-plan.md` §10.3):**
> Every measurement, formal proof, simulation trace, and Yosys synthesis count reported below was executed directly on this repository. CoreMark `CM/MHz` values reflect internal bare-metal `-DITERATIONS=1` microarchitectural throughput (`1,000,000 / timed_cyc`, exact frozen Spike `timed_instret`), not official EEMBC `>=10 s` two-seed certifications. Chimera v2 Wasm 4-way speedups (`14.01×` / `3.78×`) pair live cycle-accurate Verilator `Vmosaic_chimera_v2_fe` RTL with an analytical `W4OoOBackend`/SW-interpreter model in `tb_chimera_v2_wasm_bench.cpp` (core integration and compiled SW interpreter ELF baseline are scheduled for Wave 16A). `pack_compiler.py` performs deterministic `SHA-256` + `CRC32` digest integrity checks (not FIPS 186-5 asymmetric signing). `docs/` remains strictly byte-untouched (`git diff --stat docs/` empty).

---

## 1. Executive Summary of Closed P0 Defects

| # | Defect Class | Root Cause (Pre-Wave 15C) | Wave 15C Engineering Closure | Independent Proof |
| :-: | :--- | :--- | :--- | :--- |
| **P0-1** | **Product SKU Geometry Drift** | `products/w4_chimera_mpu/Makefile` built against root `build/p3/rtl` (2-wide `ROB=64, PRF=96, LSU=2`) rather than SKU manifests (`W4_STD` / `W4_N1`). | Added [`scripts/gen_product_manifest.py`](../../products/w4_chimera_mpu/scripts/gen_product_manifest.py) (with `fcntl.flock` concurrency lock + sandboxed `cfg_overlay` -> canonical `tools/gen_manifest.py`), `SKU=W4_STD` (`default`) & `SKU=W4_N1` per-SKU build dirs, elaboration-time `-DW4_ENFORCE_SKU_GEOM` `$error` lock + 11 live `geom_*_o` observability pins on `w4_chimera_mpu_*_top`, and runtime C++ assertions via generated `w4_sku_expected.h`. | `W4_STD` (`cfg_hash=0x5199984f4dbc41e4`, `4/4/4, ROB=128, PRF=160, LSU=3, FPU=1, VPU=1`) & `W4_N1` (`cfg_hash=0x46699b692cce3e9e`, `PRF=192, FPU=2, VPU=2`) PASS `lint`, `sim-axi4`, `sim-wb`; negative-control mismatched SKU rejected at elaboration (`%Warning-USERERROR`). |
| **P0-2** | **Unaligned 8-Byte Fetch Drop (`PC % 8 == 6`) & RVC `imem_rsp_len_o`** | All 3 product bus bridges (`AXI4`, `TileLink`, `Wishbone`) shifted a single 64-bit beat by `addr[2:0]`, zeroing the upper 16 bits of 32-bit instructions at `PC % 8 == 6` under RVC (e.g. `coremark_perf_rva23.elf` `0x8000001e: csrs mstatus, t0`) and returned `imem_rsp_len_o=4` on 16-bit RVC ops; `mosaic_l1_cache_path.sv` also shifted single 64-bit `cache_cpu_resp_rdata`. Additionally, C++ TBs drove `fe_bpu_en_i`/`fe_fast_fetch_en_i` once before `eval()`, allowing Verilator 5.052 `___eval_initial()` port defaults to zero them. | Implemented 2-beat single-beat aligned read splitting (`ARLEN=0, ARSIZE=3'd3`, AMBA 4 KiB boundary safe) + exact `{beat1[15:0], beat0[63:48]}` stitching + RVC `imem_rsp_len_o` decode across **all 3 bridges** (`axi4`, `wishbone`, `tilelink`); fixed `cap_shifted` in [`mosaic_l1_cache_path.sv`](../../rtl/core/mosaic_l1_cache_path.sv) to extract 32 bits from full L1I `cache_cpu_resp_line` and bypass rare 1-in-32 line-straddling legacy fetches (`PC % 64 == 62`); drove runtime control pins inside the sim loop in `tb_w4_{axi4,wishbone}.cpp`. | **`10/10` SBY bus formal tasks PASS** (k-induction proves exact `PC % 8 == 6` stitching on AXI4/Wishbone/TileLink + `mutant_drop_valid` KILLED); `PC % 8 ∈ {0,2,4,6}` + `PC % 64 == 62` PASS in **`0/0/0`, `1/0/0`, and `1/1/1`** on AXI4 & Wishbone; **`3/3` real RVA23/RVV ELFs PASS** on `W4_STD` AXI4 matching Spike golden signatures. |
| **P0-3** | **External Interrupt Routing (`MEIP`/`SEIP`) & `mip` Read Mask** | `w4_chimera_mpu_top.sv` OR'd `irq_meip_i \|\| irq_seip_i` into `irq_ext_i`; `mosaic_csr.sv` masked `mip` reads with `MOSAIC_CSR_WMASK_MIP` instead of a read-visibility mask; `gen_manifest.py` omitted S-mode writable `mideleg.SEI(9)`, `mie.MEIE(11)/SEIE(9)`, `sie.SEIE(9)`, and `mip.SEIP(9)` in `p1..p3` (`p0` untouched). | Added dedicated `irq_seip_i` port through `mosaic_core.sv` -> `mosaic_interrupt.sv` (4-bit 2-FF sync + `sw_seip_q` latch + `mip_comb[9] = platform_seip \| sw_seip_q`); emitted separate `MOSAIC_CSR_RMASK_MIP` (`0x888` on `p0`, `0x2AAA` on `p3`/`W4`) vs. `MOSAIC_CSR_WMASK_MIP` in [`tools/gen_manifest.py`](../../tools/gen_manifest.py) and wired `mosaic_csr.sv` reads/`o_mip_o` to `RMASK_MIP`; removed OR gate in `w4_chimera_mpu_top.sv`. | `p0` `csr.precise_trap_mret`, `csr.rule_ledger`, `interrupt.boundary_replay` & `p1`/`p3` `privilege.{permission_matrix,v047_acceptance}` PASS (`0` regressions); live AXI4 & Wishbone IRQ regressions prove `irq_meip_i` -> `mip=0x800` (SW-RO) + `mcause=0x800000000000000b`, and `irq_seip_i` -> `mip=0x200` (independent of MEIP!) + `mideleg[9]` -> S-mode `scause=0x8000000000000009` + `sip=0x200` + S-mode `ecall` (`mcause=9`). |
| **P0-4** | **Chimera Wasm Narrow Signed/Unsigned Loads/Stores & `memory.size`/`memory.grow`** | `tools/chimera/wasm_benchmarks.py` omitted load signedness (`flag1`) on `linmem_load` and fell through to `TPL_NOP` on `UOP_SYSTEM`; `mosaic_chimera_emitter.sv` only mapped `is_sys` on `TPL_REG_DIRECT` (bypassing `Stack-RAT`); `tb_chimera_v2_wasm_bench.cpp` executed integer loads/stores via `Load32`/`Store32` only and omitted `0x2C..0x35`/`0x3A..0x3E` in `IsLinmemOpcode`. | Added strictly `R01`-compliant 2-line `p_is_sys_c` routing on `TPL_ALU` (excluding `p_imm_fold_c`) in [`mosaic_chimera_emitter.sv`](../../rtl/core/mosaic_chimera_emitter.sv); encoded `flag1=is_signed` + `RVA23_MEM_OPS` on `linmem_load`/`store` and `UOP_SYSTEM` (`RVA23_SYS_OPS`: `SYS_MEM_SIZE`/`SYS_MEM_GROW`) in [`wasm_benchmarks.py`](../../tools/chimera/wasm_benchmarks.py); implemented full `8b/16b/32b/64b` signed/unsigned loads, neighbor-preserving narrow stores, and dynamic `memory.grow` hardware `linmem_limit` updates in [`tb_chimera_v2_wasm_bench.cpp`](../../sim/tb/tb_chimera_v2_wasm_bench.cpp). | **`8/8` W3C spec short-function `.wasm` modules** (`i32.load8/16_{s,u}`, `i32.store8/16`, `i64.load{8,16,32}_{s,u}` + `i64.store{8,16,32}`, `memory.size`/`memory.grow` + Page-1 R/W + over-max `-1` + post-grow `192 KiB` OOB trap) + **`5/5` benchmarks PASS** live on `Vmosaic_chimera_v2_fe` (`errors=0`), with **`12/12` standard `.wasm` modules bit-exact vs. live Node.js `v26.13.1` (V8 WebAssembly)**; Chimera SBY formal suites PASS. |

---

## 2. SKU-Locked Product Verification Matrix (`W4_STD` & `W4_N1`)

| Target / Verification Gate | Elaborated SKU & Geometry | Measured Result | Verdict |
| :--- | :--- | :--- | :---: |
| **`make -C products/w4_chimera_mpu SKU=W4_STD verify`** | `W4_STD` (`cfg_hash=0x5199984f4dbc41e4`, `W=4/4/4`, `ROB=128`, `PRF=160`, `LQ=32`, `SQ=24`, `LSU=3`, `FPU=1`, `VPU=1`) | `lint` (Verilator `-Wall` + `slang-tidy`) + `10/10` SBY bus proofs + `5/5` `sim-axi4` + `3/3` `sim-elf-axi4` + `5/5` `sim-wb` + `sim-w1-mcu` (`119/119`) + `synth-bridges` (`N45` & `Sky130HD`) + `synth-ihp-cmos5l` (`sg13cmos5l_stdcell_typ_1p20V_25C.lib`) | **PASS** |
| **`make -C products/w4_chimera_mpu SKU=W4_N1 lint sim-axi4 sim-wb`** | `W4_N1` (`cfg_hash=0x46699b692cce3e9e`, `W=4/4/4`, `ROB=128`, `PRF=192`, `LQ=32`, `SQ=24`, `LSU=3`, `FPU=2`, `VPU=2`) | `lint` (`0` warnings) + `5/5` AXI4 (`boot 1448c`, `unaligned 622/670/521c`, `irq 986c/3 traps`) + `5/5` Wishbone (`proto_err=0`) | **PASS** |
| **Negative-Control SKU Geometry Mismatch** | `-DW4_ENFORCE_SKU_GEOM -DW4_DEFAULT_SKU_N1` vs `W4_STD` manifest | Elaboration immediately rejected with `%Warning-USERERROR: w4_chimera_mpu_top: elaborated mosaic_cfg_pkg geometry does not match selected SKU` | **KILLED** |
| **Real ELF: `coremark_perf_rva23.elf`** | `W4_STD` `w4_chimera_mpu_axi4_top` (`1/1/1`) | `tohost=1`, `cycles=160,613`, `commits=380,578` (`2.370` whole-program IPC), exact Spike sig `[0x434f524500000000, 0xe9f5e7141fd78e3a, 0x0000e71400000001, 0x434f52454d41524b]`, `proto_err=0` | **PASS** |
| **Real ELF: `dhrystone_rva23.elf`** | `W4_STD` `w4_chimera_mpu_axi4_top` (`1/1/1`) | `tohost=1`, `cycles=65,215`, `commits=119,526` (`1.833` whole-program IPC), exact Spike sig `[0x4448525900170000, 0x6b705f33111484ff, 0x000000c800000017, 0x4448525953544f4e]`, `proto_err=0` | **PASS** |
| **Real ELF: `fp_vec_bench_rv64gcv.elf`** | `W4_STD` `w4_chimera_mpu_axi4_top` (`1/1/1`) | `tohost=1`, `cycles=56,973`, `commits=41,862` (`0.735` whole-program IPC), exact Spike sig `[0x4650564300050000, 0x79706656cbb33240, 0x000000050000001f, 0x46505645434f4b31]`, `proto_err=0` | **PASS** |
| **Tang Mega 138K FPGA SoC (`lint sim`)** | `tang138k_soc_top` (`p3` canonical `w4_chimera_mpu_wishbone_top`) | Verilator `-Wall` + `slang-tidy` + live UART/Wasm boot (`ZACAS+ZTSO PASS csr7c1=1->0 ddr=OK`, `0` framing errs) | **PASS** |

---

## 3. Bus Bridge Formal & Gate-Level Synthesis Delta (2-Beat Unaligned Stitching)

All three bus bridges (`AXI4`, `TileLink`, `Wishbone`) pass full SBY BMC + k-induction + cover (`10/10` tasks, `W4_AXI4_MUTANT_DROP_VALID_HOLD` KILLED) including explicit k-inductive proofs of `PC % 8 == 6` `{beat1[15:0], beat0[63:48]}` assembly. Gate-level Yosys `read_slang` synthesis confirms tiny overhead (`+0.7–0.9 kGE`, `+2–5` FFs, `0` latches, `0` `$mod`/`$div`):

| Bridge Module | `Nangate45` (`kGE` / `FFs` / `LTP`) | `Sky130HD` (`kGE` / `FFs` / `LTP`) | `$mod`/`$div`/`$dlatch` | SBY Formal |
| :--- | :---: | :---: | :---: | :---: |
| `w4_chimera_mpu_axi4_bridge` | `3.058 kGE` / `228` / `25` | `3.113 kGE` / `228` / `24` | `0 / 0 / 0` | `4/4` PASS (mutant KILLED) |
| `w4_chimera_mpu_tilelink_bridge` | `3.542 kGE` / `308` / `14` | `3.610 kGE` / `308` / `13` | `0 / 0 / 0` | `3/3` PASS |
| `w4_chimera_mpu_wishbone_bridge` | `2.897 kGE` / `224` / `22` | `2.918 kGE` / `224` / `22` | `0 / 0 / 0` | `3/3` PASS |

---

## 4. Interrupt & Privilege Unit Regressions (`p0`/`p1`/`p3`)

- `p0`: `csr.precise_trap_mret` PASS, `csr.rule_ledger` PASS (`p0` writable CSR ledger untouched), `interrupt.boundary_replay` PASS.
- `p1`: `privilege.permission_matrix` PASS, `privilege.v047_acceptance` PASS.
- `p3`: `privilege.permission_matrix` PASS, `privilege.v047_acceptance` PASS.
- Root gates: `make check`, `make check-docs`, `make check-records` ALL PASS (`docs/` untouched).

---

## 5. Chimera v2 Wasm Spec Regression & Live Node.js (V8) Cross-Check

Every W3C short-function module below executes live through Verilator `Vmosaic_chimera_v2_fe` (`wasm_core_v1.json` dynamically loaded via `STAGE -> CFG -> VALIDATE -> ACTIVATE -> ENTER`, strictly `R01`), matches `WasmRefInterpreter` (`tools/chimera/wasm_benchmarks.py`), AND matches **live Node.js `v26.13.1` V8 WebAssembly (`12/12` standard `.wasm` modules bit-exact, `errors=0`)**:

| W3C Spec Test Module | Coverage | Verified Output (`Vmosaic_chimera_v2_fe` = `WasmRef` = `Node v26.13.1 V8`) | Verdict |
| :--- | :--- | :---: | :---: |
| `spec_i32_load8_s` | `0x2C` `i32.load8_s` (`0xFF -> -1`, `0x7F -> +127`) | `0xFFFF80FF` | **PASS** |
| `spec_i32_load8_u` | `0x2D` `i32.load8_u` (`0xFF -> 0xFF`, `0x80 -> 0x80`) | `0x000080FF` | **PASS** |
| `spec_i32_load16_s` | `0x2E` `i32.load16_s` (`0x8001 -> 0xFFFF8001`, `0x7FFF`) | `0xFFFFFFFE` | **PASS** |
| `spec_i32_load16_u` | `0x2F` `i32.load16_u` (`0x8001 -> 0x00008001`, `0x7FFF`) | `0x0000FFFE` | **PASS** |
| `spec_i32_store8` | `0x3A` `i32.store8` (1-byte write preserving neighbors) | `0x1122AA44` | **PASS** |
| `spec_i32_store16` | `0x3B` `i32.store16` (2-byte write preserving neighbors) | `0xBEEF3344` | **PASS** |
| `spec_i64_narrow_mem` | `0x30..0x35` `i64.load{8,16,32}_{s,u}` + `0x3C..0x3E` `i64.store{8,16,32}` + `0x29` `i64.load` | `0x789A3CDE428096DB` | **PASS** |
| `spec_mem_size_grow` | `0x3F` `memory.size` (`1->3`) + `0x40` `memory.grow(2)` + Page-1 (`0x10000`) `store8`/`load8_s`/`load8_u` + over-max `memory.grow(5) -> -1` + live HW `linmem_limit_o == 192 KiB` + post-grow `0x30000` OOB trap | `0xF5B3F311` + post-grow `192 KiB` OOB **TRAPPED** | **PASS** |
| **Main 5 W3C Benchmarks** | `coremark_kernel`, `dhrystone_kernel`, `fp_polybench`, `simd128_matmul` (all 4 V8-checked) + `threads_sandbox` (`2/2` OOB trapped) | `5/5` bit-exact (`14.01×` vs SW model / `3.78×` vs In-Order model, `0` regressions) | **PASS** |

---

## 6. Readiness for Wave 16A

With all 4 P0 silicon-correctness defects closed, regression-locked across both SKUs (`W4_STD` and `W4_N1`), cross-validated against Spike (`ZERO QEMU`) and live Node.js V8, and all top-level documentation calibrated to strict `§10.3` precision boundaries, the repository is cleanly hardened to proceed to **Wave 16A** (`W4-Chimera-MPU-SMT` optional `SMT_THREADS=2`, core-integrated Chimera v2 Wasm + standalone compiled RV64GC SW Wasm interpreter baseline, and Window-1 `IHP SG13CMOS5L` lean `W2 Pod`).
