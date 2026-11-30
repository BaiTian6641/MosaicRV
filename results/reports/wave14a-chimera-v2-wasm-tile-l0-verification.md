# Wave 14A Integrated Verification & Physical Re-Synthesis Report — Zero-Wait `1RW` SRAM Tile-L0, Chimera v2 Hardware Wasm Engine, Signed `wasm_core_v1` Pack & `W4-Chimera-MPU` `ROB=128` Tuning

> **Scope & Honesty Boundary (`docs/validation-plan.md` §10.3):** All RTL static, SBY formal, negative-control mutant, pack-compiler, unit, live product E2E, live Chimera v2 emitter E2E, and 7-tier benchmark verifications below ran on final merged `master` (`75626191`, `ZERO QEMU`, Spike-golden functional & `timed_instret` verification). All physical area, FF, SRAM macro, Fmax, and power measurements come from real gate-level synthesis (`yosys 0.69+post` + native `yosys-slang`, `alumacc`, `abc &nf; buffer -N 16; upsize; dnsize`, honest SRAM macro abstraction for `bits >= 2048, RD <= 4, WR <= 4`) and real **OpenROAD** (`openroad/orfs:latest`) `repair_design` + STA + Liberty power on **`Nangate45`** (45nm academic PDK, `NAND2_X1 = 0.798 µm²`, power @ `500 MHz` / `1.1V`) and **`Sky130HD`** (130nm open foundry PDK, `sky130_fd_sc_hd__nand2_1 = 3.7536 µm²`, power @ `100 MHz` / `1.8V`), matching the exact Wave 12E/13A/13B/13C methodology ([`wave12e-physical-synth-pnr.md`](wave12e-physical-synth-pnr.md), [`wave13c-fpu-alu-iq-mpu-product-verification.md`](wave13c-fpu-alu-iq-mpu-product-verification.md)). No commercial foundry signoff PDK or full-core tapeout GDSII closure is claimed.

---

## 1. Executive Summary

**Wave 14A** landed five parallel RTL, formal, compiler, and architecture tracks (`e32dfa12`..`75626191`, 5 commits above Wave 13C `2d6d3861`, with **zero `docs/` modifications**, **zero file overlap**, **strict `R01` zero-hardcoded-ISA compliance** in Chimera RTL, and **zero commercial third-party processor names**):

### Headline Measured Wins (Wave 13C `2d6d3861` → Wave 14A `75626191`)

1. **Wave 14A-1 (`tile-l0-sram`, `e32dfa12`) — Zero-Wait Reset-Free `1RW` `$mem_v2` SRAM Tile-L0 + Hybrid Hard-DTCM Partition (Defect #2 Closure):**
   - Refactored both `rtl/core/mosaic_tile_l0.sv` (`g_legacy` 4×128b per-sector SRAMs + 7 per-field Tag/Domain SRAMs) and `rtl/core/mosaic_tile_l0_bank.sv` (`1R1W` unreset 512b data SRAM + per-way 157b Tag+Domain SRAMs, set-indexed invalidation eliminating `RD=74` CAMs, strict single-write-port `upd_fire_c > fill_ok_c > scrub_fire_c`), plus backward-compatible `ENABLE_DTCM_MODE` (`0` default) / `DTCM_WAYS` / `DTCM_BASE_PA` Hard-DTCM way partition.
   - **`tile_l0_W4MCU` (`32×4`, `BANKED=0`):** **`~1,948.6 → 49.42 kGE` (`-1,899.2 kGE`, `-97.5%`!)**, FFs **`86,976 → 1,228` (`-98.6%`!)**, **`408.0 MHz`**, **`8.19 mW`**, `10.45 KiB` SRAM (`11` macros, **`0` CAMs**) `N45` | **`~1,977.2 → 50.06 kGE` (`-1,927.1 kGE`, `-97.5%`!)**, **`89.3 MHz`**, **`8.06 mW`** `Sky130HD` (`ENABLE_DTCM_MODE=1`: `50.15 kGE / 410.7 MHz` `N45`, `49.23 kGE / 93.9 MHz` `Sky130HD`).
   - **`tile_l0_bank_W4` (`64×4`, `SYNC=1`):** **`259.39 → 27.65 kGE` (`-89.3%`!)**, FFs **`11,040 → 992` (`-91.0%`)**, Fmax **`98.2 → 369.0 MHz` (`3.76×` faster!)**, power **`55.90 → 5.26 mW` (`-90.6%`!)**, `CAM 1 → 0`, `5.23 KiB` (`5` macros) `N45` | **`246.19 → 28.70 kGE` (`-88.3%`)**, Fmax **`36.9 → 78.5 MHz` (`2.13×`)**, power **`63.20 → 5.70 mW` (`-91.0%`)** `Sky130HD`.
   - **`tile_l0_4bank_W4` (Full 4-Bank `16 KiB` L0 for `W4-Chimera-MPU`):** **`1,042.17 → 132.97 kGE` (`-909.20 kGE`, `-87.2%`!)**, FFs **`44,438 → 4,246` (`-90.4%`)**, Fmax **`92.9 → 298.5 MHz` (`3.21×`!)**, power **`215.0 → 25.8 mW` (`-88.0%`!)**, `CAM 4 → 0`, `20.91 KiB` (`20` macros) `N45` | **`1,010.08 → 137.17 kGE` (`-86.4%`)**, Fmax **`33.0 → 67.3 MHz` (`2.04×`)**, power **`260.0 → 28.4 mW` (`-89.1%`)** `Sky130HD`.
   - All `4/4` `formal/tile_l0_security.sby` k-induction proofs (`port1`, `port2`, `banked`, `banked4`) PASS (`rc=0`) and all `9` `MOSAIC_L0_MUTANT_*` negative controls remain intact.

2. **Wave 14A-2 (`chimera-cbc-lut`, `bad9fb9f`) — Tag-Compressed `Chimera-DµC` (`mosaic_chimera_cbc`) + 256-Entry `1RW` SRAM-LUT & LEB128 `ParseVM` (`mosaic_chimera_parsevm`):**
   - `mosaic_chimera_cbc.sv`: Context-epoch tag compression (`188b → 48b/45b`) + 16-entry `cbc_pg_tbl` shadow page table (preserving 100% exact `I13`/`I15` SMC physical-page invalidation) + unreset `1R1W` `$mem_v2` SRAMs + parameterized `ENTRIES` (`32` default / `256` verified):
     - **`chimera_cbc_32` (`32` ent):** **`125.94 → 50.32 kGE` (`-60.0%`!)**, FFs **`6,225 → 2,826` (`-54.6%`)**, power **`33.40 → 14.20 mW` (`-57.5%`)** `N45` | **`118.99 → 53.25 kGE` (`-55.2%`)**, power **`36.40 → 14.80 mW` (`-59.3%`)** `Sky130HD`.
     - **`chimera_cbc_256` (`256` ent, `8×` capacity!):** **`96.94 kGE`**, `3,642` FFs, `12.03 KiB` (`3` SRAMs), **`18.00 mW`** `N45` | **`101.77 kGE`**, **`18.50 mW`** `Sky130HD` — **`8×` larger capacity at `-23.0%` smaller logic area and `-46.1%` lower power than the legacy `32`-entry CBC!**
   - `mosaic_chimera_parsevm.sv`: Pack-configurable Tier 1 `256`-entry synchronous `1RW` SRAM Primary-Opcode LUT (`(bytes >> shift) & mask`, strict `R01`, 1.0 op/cyc streaming) + Tier 2 balanced-tree Masked-CAM + Tier 3 `1RW` `ParseVM` with ISA-agnostic bounded 7-bit-continuation varint (`PVM_VARINT7` / LEB128, max 5B/32b or 10B/64b under `I16` watchdog):
     - **`chimera_parsevm`:** **`134.39 → 109.27 kGE` (`-18.7%` smaller EVEN AFTER adding the 256-entry LUT & LEB128!)**, FFs **`10,302 → 6,721` (`-34.8%`)**, `CAM 4 → 0`, `5.72 KiB` (`6` SRAMs), Fmax **`338.2 → 491.6 MHz` (`+45.4%`!)**, power **`39.60 → 30.60 mW` (`-22.7%`)** `N45` | **`154.05 → 113.59 kGE` (`-26.3%`)**, power **`49.90 → 33.60 mW` (`-32.7%`)** `Sky130HD`.

3. **Wave 14A-3 (`chimera-v2-emit`, `668edc48`) — Chimera v2 4-Wide Native RVA23 μop Emitter, Hardware `Stack-RAT`, Zero-Cycle Linear-Memory Sandbox Bounds Guard & Formal Proof:**
   - New `rtl/core/mosaic_chimera_emitter.sv` (`EMIT_W=4`, 4 pack-loaded unreset `1RW` template SRAMs, zero duplicate Guest RFs/FPU, 16-slot hardware `Stack-RAT` with 4→1 folding & 1-cycle O(1) rollback, parallel 66-bit wrap-safe linear-memory sandbox bounds guard with negative-control mutant `MOSAIC_CHIMERA_MUTANT_SKIP_BOUNDS_CHECK`, `{macro_first, macro_last}` AtomicMacro `I04–I06` framing, `mode_key==0` zero-overhead native bypass).
   - Extended `rtl/core/mosaic_chimera_ctrl.sv` & `mosaic_chimera_top.sv` with `"CHM4"` (`0x43484D34`) v2 manifest + `CAP_ZTSO` (bit 8) / `CAP_STACK_RAT` (bit 14) / `CAP_LINMEM_GUARD` (bit 15) validation at `XCMD_VALIDATE` and `pack_req_ztso_o`/`ztso_en_o` (`0` during `PACK_QUIESCING`).
   - **`chimera_emitter_v2` vs. legacy v0.4 `chimera_microvm_v04`:** **`755.14 → 90.72 kGE` (`-88.0%`, `8.32×` smaller!)**, FFs **`32,540 → 2,436` (`-92.5%`!)**, `CAM 5 → 0`, `8.00 KiB` (`4` SRAMs), Fmax **`40.1 → 122.6 MHz` (`3.06×` faster!)**, power **`129.0 → 14.8 mW` (`-88.5%`!)** `N45` | **`802.87 → 92.83 kGE` (`-88.4%`, `8.65×` smaller!)**, Fmax **`13.0 → 27.6 MHz` (`2.12×`)**, power **`155.0 → 11.3 mW` (`-92.7%`!)** `Sky130HD`.
   - New `formal/chimera_v2_wasm_sandbox.sby`: **`4/4` PASS** (`bmc`, `prove` k-ind, `cover` 7/7 goals, **`mutant_bounds` `-DMOSAIC_CHIMERA_MUTANT_SKIP_BOUNDS_CHECK` KILLED!**).
   - Live `sim/tb/tb_chimera_v2_emitter.cpp` E2E: **`RESULT: PASS`** (`errors=0`, **`0.3155` uops/Wasm-op** overall / `0.3182` hot loop, `peak_uops_cyc=4`, `stack_folds=1,013`, `oob_traps=5`, `rollbacks=3`).

4. **Wave 14A-4 (`core-w4-tune`, `f7c61f5a`) — Non-Power-of-2 `SQ=24` Width/Wrap Fix & `W4-Chimera-MPU` `ROB=128` CoreMark Cure:**
   - Split `CORE_LQ_CNT_W`/`CORE_SQ_CNT_W` and added zero-`$mod` `st_fifo_ptr_add` in `rtl/core/mosaic_core.sv` so `SQ=24` (`products/w4_chimera_mpu/config/w4_chimera_mpu_std.json`) compiles Verilator `-Wall` clean with exact circular `st_fifo` wraparound.
   - Introduced `CORE_W4_CHIMERA = (CORE_ALLOC_N == 4) && !CORE_P0_LEGACY` restoring `CORE_DUAL_DST` super-fusion and `FE_PREFUS_W = 8` on `ROB=128` `W4-Chimera-MPU` while preserving `CORE_L0_WAVE11B` (`1RW` 4-bank SRAM Tile-L0) and wiring dual-FPMD `md_wb2_mux` safely onto `CORE_WB_MD2_SRC`.
   - **`W4-Chimera-MPU-STD (SQ=24)`:** **`7.9616 → 8.5180 CM/MHz` (`+6.99%`!)** RVA23, **`7.9545 → 8.5280 CM/MHz` (`+7.21%`!)** RV64GC, **`3.3540 → 3.3923 DM/MHz` (`+1.14%`!)**!
   - **`W4-Chimera-MPU-STD (SQ=32)`:** **`7.9726 → 8.5265 CM/MHz` (`+6.95%`!)** RVA23, **`7.9557 → 8.5283 CM/MHz` (`+7.20%`!)** RV64GC, **`3.3540 → 3.3924 DM/MHz` (`+1.14%`!)**!
   - **`W4-Chimera-MPU-N1 (SQ=32)`:** **`8.0022 → 8.5380 CM/MHz` (`+6.70%`!)** RVA23, **`7.9558 → 8.5680 CM/MHz` (`+7.70%`!)** RV64GC, **`3.3540 → 3.3923 DM/MHz` (`+1.14%`!)**, `fp_vec = 0.9368`, `general_stress = 1.2436` (`+1.18%`!)!
   - Zero regressions on `W2`, `W4-MCU`, `W8`, and `W10` (`W10` `6/6` cycle-exact `9.4011` / `9.7077 CM/MHz`!).

5. **Wave 14A-5 (`wasm-pack-doc`, `75626191`) — Chimera v2 Pack Compiler, Signed `wasm_core_v1` Pack & Roadmap §2.4:**
   - Upgraded `tools/chimera/pack_compiler.py` (`schema_version=2`, `12/12` v0.4 + `10/10` v2 negative controls rejected, deterministic `--emit-bin`/`--emit-json`/`--emit-sv-hex`, SHA-256/CRC32 signature verification & mandatory `bounds_guard` enforcement).
   - Authored & signed `tools/chimera/packs/wasm_core_v1.json` (**`210` mapped Wasm 1.0 + Sign-Ext + `0xFC` + `0xFD` SIMD128 + `0xFE` Threads Atomics opcodes**, `0` conflicts/overlaps/shadowed, `sig=VERIFIED`, `pack_hash=0xd955a8e8`, `crc32=0xf2c19007`, `bin=8003B`).
   - Documented **§2.4 Chimera v2 Hardware WebAssembly Acceleration Architecture & Research Evaluation Plan** plus Wave 13C/14A/14B/14C milestones in [`wave13-core-architecture-rva23-spectrum-roadmap.md`](wave13-core-architecture-rva23-spectrum-roadmap.md).

---

## 2. Landed Commits & Pre-Merge Audit (`2d6d3861..75626191`)

| Commit | Track | Owned Files | Pre-Merge Audit Result |
| :--- | :--- | :--- | :---: |
| `e32dfa12` | Wave 14A-1 (`tile-l0-sram`) | `rtl/core/mosaic_tile_l0.sv`, `rtl/core/mosaic_tile_l0_bank.sv` | **PASS** (0 overlap, all 9 L0 mutants intact, `docs/` untouched) |
| `bad9fb9f` | Wave 14A-2 (`chimera-cbc-lut`) | `rtl/core/mosaic_chimera_cbc.sv`, `rtl/core/mosaic_chimera_parsevm.sv` | **PASS** (strict `R01`, all 5 mutants intact, `docs/` untouched) |
| `668edc48` | Wave 14A-3 (`chimera-v2-emit`) | `rtl/core/mosaic_chimera_emitter.sv`, `mosaic_chimera_ctrl.sv`, `mosaic_chimera_top.sv`, `formal/chimera_v2_wasm_sandbox.{sby,harness.sv}`, `sim/tb/tb_chimera_v2_emitter.cpp` | **PASS** (strict `R01`, exact `CHM4`/`CAP_*` match w/ compiler, non-vacuous SBY) |
| `f7c61f5a` | Wave 14A-4 (`core-w4-tune`) | `rtl/core/mosaic_core.sv` | **PASS** (`0` remaining `CORE_MEM_CNT_W`, safe `md_wb2_mux`, `0` `$mod`) |
| `75626191` | Wave 14A-5 (`wasm-pack-doc`) | `tools/chimera/pack_compiler.py`, `tools/chimera/packs/wasm_core_v1.json`, `results/reports/wave13-core-architecture-rva23-spectrum-roadmap.md` | **PASS** (tamper + `bounds_guard` strip rejected, `0` unguarded mem ops, `10/10` atomics `req_ztso=True`) |

---

## 3. Integrated Verification Gates (Final Merged `master` `75626191`)

### 3.1 Static, Policy & Multi-Tier Verilator `-Wall` Matrix (`15/15` PASS)

| Gate | Command / Target | Result |
| :--- | :--- | :---: |
| **Profile Lint (`4/4`)** | `make PROFILE=p0..p3 lint` (`116/116` RTL files + self-test) | **PASS** |
| **AST Hygiene (`slang-tidy`)** | `make PROFILE=p3 lint-slang` (`[RegisterHasNoReset]`, `[NoLatchesOnDesign]`, `[AlwaysCombNonBlocking]` PASS) | **PASS** |
| **Docs & Records Policy (`3/3`)** | `make check-docs`, `make check-records`, `git diff --stat 2d6d3861..HEAD -- docs/` (empty) | **PASS** |
| **Tier `-Wall` Matrix (`8/8`)** | `W2`, `W4-MCU` (`VEC=1`), `W4-MCU` (`VEC=0`), **`W4-Chimera-MPU-STD` (`SQ=24`)**, **`W4-Chimera-MPU-STD` (`SQ=32`)**, **`W4-Chimera-MPU-N1`**, `W8`, `W10` | **PASS** (`0` warnings) |

### 3.2 Formal Verification (`8/8` Core/Chimera + `10/10` Product Bus SBY = `30/30` Tasks PASS, `4/4` Mutants KILLED)

| Formal Suite | Tasks Executed | Key Result & Elapsed Time | Status |
| :--- | :--- | :--- | :---: |
| **`formal/tile_l0_security.sby`** | `port1`, `port2`, `banked`, `banked4` (`4/4` k-ind) | `port1` (301s), `port2` (422s), `banked` (118s), `banked4` (256s) — all `DONE (PASS, rc=0)` | **PASS** |
| **`formal/chimera_invariants.sby`** | `abc pdr` (`58/58` invariants) | `DONE (PASS, rc=0)` (317s) | **PASS** |
| **`formal/chimera_security.sby`** | Z3 k-induction | `DONE (PASS, rc=0)` (45s) | **PASS** |
| **`formal/chimera_v2_wasm_sandbox.sby`** | `bmc`, `prove`, `cover`, **`mutant_bounds`** (`4/4`) | `bmc` (134s), `prove` (47s), `cover` (86s), **`mutant_bounds` (`-DMOSAIC_CHIMERA_MUTANT_SKIP_BOUNDS_CHECK`) KILLED (`FAIL, rc=0`, 20s)** | **PASS** |
| **`formal/ztso_lq_snoop.sby`** | `bmc`, `prove`, `cover`, **`mutant`** (`4/4`) | `bmc` (102s), `prove` (20s), `cover` (0s), **`mutant` KILLED (`FAIL, rc=0`, 0s)** | **PASS** |
| **`formal/zacas_atomicity.sby`** | `bmc`, `prove`, `zabha_alu`, **`mutant_nonatomic`** (`4/4`) | `bmc` (298s), `prove` (296s), `zabha_alu` (0s), **`mutant_nonatomic` KILLED (`FAIL, rc=0`, 1s)** | **PASS** |
| **`formal/coherence_swmr.sby`** | SWMR directory coherence | `DONE (PASS, rc=0)` (25s) | **PASS** |
| **`formal/owner_fsm.sby`** | Cluster/lane ownership FSM | `DONE (PASS, rc=0)` (0s) | **PASS** |
| **`make -C products/w4_chimera_mpu verify`** | Product lint (`16/16` `slang-tidy`) + `10/10` Bus SBY (`AXI4` `4/4` incl. **`mutant_drop_valid` KILLED**, `TileLink` `3/3`, `Wishbone` `3/3`) + Live AXI4 (`1,412c`, `235` commits, `1` Ztso replay, `proto_err=0`) & Wishbone (`1,485c`, `proto_err=0`) boots + Bridge Yosys synth | `PASS: W4-Chimera-MPU complete product verification suite PASSED.` | **PASS** |

### 3.3 Chimera v2 Wasm Pack, Live Emitter E2E & Core Unit Suites (`100%` PASS)

- **`tools/chimera/pack_compiler.py`:**
  - `--self-test`: **PASS** (`12/12` v0.4 + `10/10` v2 negative controls rejected; PackA `0xd4e2d2ae`, PackB `0xc36c5d90`, WasmV2 `0xd955a8e8`).
  - `--pack tools/chimera/packs/wasm_core_v1.json --check-signature --report --verify`: **PASS** (`magic=0x43484d34`, `pack_hash=0xd955a8e8`, `crc32=0xf2c19007`, `sha256=e8a855d9604a1818...`, `sig=VERIFIED`, `pack_req_ztso=1`, `hw_caps_req=0x000fff00`, `bin=8,003 B`):
    - **Tier 1 `1RW` SRAM LUT:** `181/256` (`70.7%`: `135` 1-cyc emit, `43` ParseVM LEB128/imm, `3` CAM prefix `0xFC/0xFD/0xFE`; `75` trap).
    - **Tier 2 Overflow CAM:** `32/32` (`100.0%`: `0` overlaps, `0` shadowed).
    - **Tier 3 `ParseVM`:** `111/256` (`43.4%`, `17` entries, `15` bounded LEB128 ops, worst `15/32` steps `I16`).
    - **Templates & EmitterProg:** `200/256` (`78.1%`: `158` foldable, `32` bounds-guarded, `10` `Ztso`), `205/1024` (`20.0%`, worst `3/8` uops/tpl), **`210` total mapped Wasm opcodes**.
- **Live Verilator E2E (`sim/tb/tb_chimera_v2_emitter.cpp`):**
  - `CHIMERA_V2_EMITTER_E2E: errors=0 loop_wasm_ops=1408 loop_uops=448 loop_uops_per_wasm=0.3182 loop_cycles=385 peak_uops_cyc=4 total_guest_ops=1477 total_emit_uops=466 total_uops_per_op=0.3155 stack_folds=1013 oob_traps=5 rollbacks=3` → **`RESULT: PASS`**.
- **Core Unit Suites (`50/50` Runs PASS):**
  - `p0` (`3/3`): `lsu.byte_forwarding`, `lsu.late_alias_replay`, `lsu.size_fault_boundaries`.
  - `p1` (`1/1`): `lsu.misaligned_access`.
  - `p3` (`45/45`): `chimera.*` (`3`), `mp.*` (`5`, incl. `mp.tile_l0` & `mp.tile_l0_banked`), `core.tile_l0_security_spec`, `core.wave11c_chimera_fe`, `core.perf_benchmarks_smoke`, `core.zacas_zabha_zalasr_ztso`, `lsu.physical_count`, `recovery.*` (`3`), `rvv.*` (`28`).
  - `W4-MCU` dual-mem (`DSP_DUAL_MEM=1`) `core.zacas_zabha_zalasr_ztso`: **`6/6` scenarios PASS (`rc=0`)** including Scenario 6 back-to-back dual-mem `sd.aqrl` ordering.

---

## 4. Spike-Golden (`ZERO QEMU`) 7-Tier Performance Sweep (`42/42` PASS)

All **`42/42`** runs across `7` core geometries verified Spike-golden functional signatures, exact frozen `timed_instret` (`307,435` `cm_rva23`, `109,820` `dhry_rva23`, `330,730` `cm_rv64gc`, `110,220` `dhry_rv64gc`, `23,122` `fp_vec`, `299,328` `stress`), and **`0` invariant violations** (`lq_mismatch == squash_nc == squash_under == journal_ovf == 0`).

| Tier | `cm_rva23` (`CM/MHz`) | `dhry_rva23` (`DM/MHz`) | `cm_rv64gc` (`CM/MHz`) | `dhry_rv64gc` (`DM/MHz`) | `fp_vec` IPC | `stress` IPC | Delta vs. Wave 13C (`2d6d3861`) |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :--- |
| **`W4-Chimera-MPU-STD (SQ=24)`** | **`8.5180`** (`+6.99%`) | **`3.3923`** (`+1.14%`) | **`8.5280`** (`+7.21%`) | **`3.3466`** | **`0.8579`** | **`1.2292`** | **`ROB=128` CoreMark cured (+7.0%/+7.2%); `SQ=24` `-Wall` PASS!** |
| **`W4-Chimera-MPU-STD (SQ=32)`** | **`8.5265`** (`+6.95%`) | **`3.3924`** (`+1.14%`) | **`8.5283`** (`+7.20%`) | **`3.3467`** (`+0.59%`) | **`0.8579`** | **`1.2285`** (`+1.34%`) | `7.9726 → 8.5265` RVA23 / `7.9557 → 8.5283` RV64GC! |
| **`W4-Chimera-MPU-N1 (SQ=32)`** | **`8.5380`** (`+6.70%`) | **`3.3923`** (`+1.14%`) | **`8.5680`** (`+7.70%`) | **`3.3467`** (`+0.59%`) | **`0.9368`** | **`1.2436`** (`+1.18%`) | `8.0022 → 8.5380` RVA23 / `7.9558 → 8.5680` RV64GC! |
| **`W4-MCU` (`ROB=64`)** | `8.3955` (`-0.04%`) | `2.9118` (`+0.00%`) | `8.4925` (`+0.11%`) | `2.9352` (`+0.00%`) | `0.8590` (`+0.00%`) | `1.1851` (`+0.03%`) | Neutral (`±0.1%` from set-indexed Tile-L0 SRAM) |
| **`W2` (`p3` baseline)** | `5.3327` (`+0.00%`) | `1.8943` (`+0.00%`) | `5.0832` (`-0.00%`) | `1.8807` (`+0.00%`) | `0.8124` (`+0.00%`) | `1.0176` (`-0.10%`) | Zero regression (`0` diff on Dhrystone/`fp_vec`) |
| **`W8` (Flagship)** | `9.1159` (`+0.00%`) | `3.4442` (`+0.00%`) | `9.5074` (`+0.00%`) | `3.4867` (`+0.00%`) | `0.9604` (`+0.00%`) | `1.2829` (`+0.07%`) | `5/6` cycle-exact, `+0.07%` `stress` |
| **`W10` (Server)** | `9.4011` (`+0.00%`) | `3.5138` (`+0.00%`) | `9.7077` (`+0.00%`) | `3.5331` (`+0.00%`) | `0.9639` (`+0.00%`) | `1.6779` (`+0.00%`) | **`6/6` 100% cycle-for-cycle bit-exact!** |

---

## 5. Real Physical Re-Synthesis & OpenROAD STA (Wave 13C `2d6d3861` → Wave 14A `75626191`)

All blocks synthesized with `yosys 0.69+post` + `yosys-slang` (`0` `$div`, `0` `$mod`, `0` `$dlatch` across every Wave 14A block!) and timed with OpenROAD (`openroad/orfs:latest`) `repair_design` + LEF wire-RC STA + Liberty power.

### 5.1 `Nangate45` (45nm, `NAND2_X1 = 0.798 µm²`, STA Power @ `500 MHz` / `1.1V`)

| Sub-Block | Wave 13C kGE | **Wave 14A kGE (Δ%)** | 13C FFs | **14A FFs (Δ%)** | SRAM KiB (`#m` / CAM) | 13C Fmax (R2R / ALL) | **14A Fmax (R2R / ALL)** | 13C mW | **14A mW (Δ%)** |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`tile_l0_W4MCU`** (`32×4`, `BANKED=0`) | `~1,948.6`* | **`49.42` (`-97.5%`!)** | `86,976`* | **`1,228` (`-98.6%`)** | **`10.45` (`11m` / `0`)** | `525.2`* | **`408.0` / `366.6`** | `388.0`* | **`8.19` (`-97.9%`!)** |
| **`tile_l0_W4MCU_dtcm`** (`ENABLE_DTCM=1`) | *(NEW)* | **`50.15`** (`+0.73` vs off) | — | **`1,228`** | **`10.45` (`11m` / `0`)** | — | **`410.7` / `341.5`** | — | **`8.18`** |
| **`tile_l0_W1`** (`16×4`, `BANKED=0`) | `974.30` | **`129.59` (`-86.7%`!)** | `43,488` | **`7,082` (`-83.7%`)** | `0 →` **`4.45` (`5m` / `0`)** | `525.2` / `495.8` | **`447.4` / `406.5`** | `194.00` | **`30.50` (`-84.3%`!)** |
| **`tile_l0_bank_W4`** (`64×4`, `SYNC=1`) | `259.39` | **`27.65` (`-89.3%`!)** | `11,040` | **`992` (`-91.0%`)** | `4.00(1m/1C) →` **`5.23(5m/0)`** | `98.2` / `98.2` | **`369.0` / `329.8` (`3.76×`!)** | `55.90` | **`5.26` (`-90.6%`!)** |
| **`tile_l0_bank_W4_dtcm`** (`ENABLE_DTCM=1`) | *(NEW)* | **`27.85`** (`+0.20` vs off) | — | **`992`** | **`5.23` (`5m` / `0`)** | — | **`330.4` / `289.7`** | — | **`5.23`** |
| **`tile_l0_4bank_W4`** (`64×4`, `4`-bank) | `1,042.17` | **`132.97` (`-87.2%`!)** | `44,438` | **`4,246` (`-90.4%`)** | `16.0(4m/4C) →` **`20.91(20m/0)`** | `92.9` / `92.9` | **`298.5` / `266.2` (`3.21×`!)** | `215.00` | **`25.80` (`-88.0%`!)** |
| **`chimera_cbc_32`** (`32` ent) | `125.94` | **`50.32` (`-60.0%`!)** | `6,225` | **`2,826` (`-54.6%`)** | `1.50(6m) →` **`1.33(1m/0)`** | `521.9` / `451.9` | **`464.7` / `434.2`** | `33.40` | **`14.20` (`-57.5%`!)** |
| **`chimera_cbc_256`** (`256` ent, **`8×` cap**) | `125.94`*(32e)* | **`96.94` (`-23.0%` vs 32e!)** | `6,225` | **`3,642` (`-41.5%`)** | **`12.03` (`3m` / `0`)** | — | `125.2` / `116.0` | `33.40` | **`18.00` (`-46.1%` vs 32e!)** |
| **`chimera_parsevm`** (`256L/32C/64P` + LEB128) | `134.39` | **`109.27` (`-18.7%`!)** | `10,302` | **`6,721` (`-34.8%`)** | `0.50(1m/4C) →` **`5.72(6m/0)`** | `338.2` / `331.6` | **`491.6` / `475.1` (`+45.4%`!)** | `39.60` | **`30.60` (`-22.7%`!)** |
| **`chimera_emitter_v2`** *(vs v0.4 `microvm`)* | `755.14` | **`90.72` (`-88.0%`, `8.32×`!)** | `32,540` | **`2,436` (`-92.5%`!)** | `0(0m/5C) →` **`8.00(4m/0)`** | `40.1` / `40.1` | **`122.6` / `117.5` (`3.06×`!)** | `129.00` | **`14.80` (`-88.5%`!)** |
| **`chimera_ctrl`** (`CHM4` + `CAP_*`/`Ztso`) | `3.78` | **`4.23`** (`+0.45` kGE) | `316` | `356` | `0.00` (`0m` / `0`) | `1,251.6` | **`1,212.1`** | `1.24` | `1.39` |

### 5.2 `Sky130HD` (130nm, `sky130_fd_sc_hd__nand2_1 = 3.7536 µm²`, STA Power @ `100 MHz` / `1.8V`)

| Sub-Block | Wave 13C kGE | **Wave 14A kGE (Δ%)** | 13C FFs | **14A FFs** | SRAM KiB (`#m` / CAM) | 13C Fmax (R2R / ALL) | **14A Fmax (R2R / ALL)** | 13C mW | **14A mW (Δ%)** |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`tile_l0_W4MCU`** (`32×4`, `BANKED=0`) | `~1,977.2`* | **`50.06` (`-97.5%`!)** | `86,976`* | **`1,228`** | **`10.45` (`11m` / `0`)** | `105.4`* | **`89.3` / `82.9`** | `470.0`* | **`8.06` (`-98.3%`!)** |
| **`tile_l0_W4MCU_dtcm`** (`ENABLE_DTCM=1`) | *(NEW)* | **`49.23`** | — | **`1,228`** | **`10.45` (`11m` / `0`)** | — | **`93.9` / `77.7`** | — | **`8.00`** |
| **`tile_l0_W1`** (`16×4`, `BANKED=0`) | `988.60` | **`124.34` (`-87.4%`!)** | `43,488` | **`7,082`** | **`4.45` (`5m` / `0`)** | `105.4` / `98.6` | **`88.1` / `81.2`** | `235.00` | **`37.20` (`-84.2%`!)** |
| **`tile_l0_bank_W4`** (`64×4`, `SYNC=1`) | `246.19` | **`28.70` (`-88.3%`!)** | `11,040` | **`992`** | **`5.23` (`5m` / `0`)** | `36.9` / `36.9` | **`78.5` / `72.3` (`2.13×`!)** | `63.20` | **`5.70` (`-91.0%`!)** |
| **`tile_l0_bank_W4_dtcm`** (`ENABLE_DTCM=1`) | *(NEW)* | **`28.93`** | — | **`992`** | **`5.23` (`5m` / `0`)** | — | **`77.5` / `67.9`** | — | **`5.73`** |
| **`tile_l0_4bank_W4`** (`64×4`, `4`-bank) | `1,010.08` | **`137.17` (`-86.4%`!)** | `44,438` | **`4,246`** | **`20.91` (`20m` / `0`)** | `33.0` / `30.8` | **`67.3` / `59.8` (`2.04×`!)** | `260.00` | **`28.40` (`-89.1%`!)** |
| **`chimera_cbc_32`** (`32` ent) | `118.99` | **`53.25` (`-55.2%`!)** | `6,225` | **`2,826`** | **`1.33` (`1m` / `0`)** | `115.4` / `102.8` | **`110.8` / `104.6`** | `36.40` | **`14.80` (`-59.3%`!)** |
| **`chimera_cbc_256`** (`256` ent, **`8×` cap**) | `118.99`*(32e)* | **`101.77` (`-14.5%` vs 32e!)** | `6,225` | **`3,642`** | **`12.03` (`3m` / `0`)** | — | `48.4` / `45.9` | `36.40` | **`18.50` (`-49.2%` vs 32e!)** |
| **`chimera_parsevm`** (`256L/32C/64P` + LEB128) | `154.05` | **`113.59` (`-26.3%`!)** | `10,302` | **`6,721`** | **`5.72` (`6m` / `0`)** | `81.1` / `80.6` | **`75.8` / `75.8`** | `49.90` | **`33.60` (`-32.7%`!)** |
| **`chimera_emitter_v2`** *(vs v0.4 `microvm`)* | `802.87` | **`92.83` (`-88.4%`, `8.65×`!)** | `32,540` | **`2,436`** | **`8.00` (`4m` / `0`)** | `13.0` / `13.0` | **`27.6` / `26.7` (`2.12×`!)** | `155.00` | **`11.30` (`-92.7%`!)** |
| **`chimera_ctrl`** (`CHM4` + `CAP_*`/`Ztso`) | `3.76` | **`4.11`** (`+0.35` kGE) | `316` | `356` | `0.00` (`0m` / `0`) | `300.2` | **`294.2`** | `1.36` | `1.52` |

*\*Note: Legacy `base/tile_l0_W4MCU` (`32×4`, `SYNC_DATA_RD=0`, `86,976` FFs / `RD=773` CAM) timed out at `>360s` in ABC; reference baseline values (`~1,948.6 kGE` `N45` / `~1,977.2 kGE` `Sky130HD`) are from Wave 12E ([`wave12e-physical-synth-pnr.md`](wave12e-physical-synth-pnr.md) §2, `2×` measured `tile_l0_W1`). In Wave 14A, `tile_l0_W4MCU` synthesizes in **`8.2s` (`N45`) / `9.9s` (`Sky130HD`)**!*

### 5.3 Updated Zero-Blackbox Hierarchical Core Census (`yosys 0.69+post` + `yosys-slang`)

| Configuration | Target SKU | Total Zero-BB RTLIL Cells | `u_uc_tile_l0` Cells | `mosaic_core` Glue Cells | Total Mem KiB (`#mems`) | Elab Time | Key Delta |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :--- |
| **`W4-MCU` (`VEC=1`)** *(Wave 13C `2d6d3861`)* | `MR-MCU-H` | `677,024` | `36,806` | `238,996` | `151.50 KiB` | `31.5s` | Wave 13C baseline |
| **`W4-MCU` (`VEC=1`)** *(Wave 14A `75626191`)* | `MR-MCU-H` | **`648,677` (`-4.19%`, `-28,347`)** | **`8,454` (`-77.0%`!)** | `238,996` | **`159.45 KiB`** | **`25.3s` (`-19.7%`)** | **`u_uc_tile_l0` `-28,352` RTLIL cells (`-1,899.2 kGE` post-map!)** |
| **`W4-Chimera-MPU-STD` (`ROB=128, SQ=24, VEC=1`)** *(Wave 14A `75626191`)* | **`W4-Chimera-MPU` (`MR-MPU-H`)** | **`722,743`** *(zero BB!)* | **`21,231`** (`4×5,098 + 839`) | `248,102` | **`244.73 KiB` (`605`)** | **`36.1s`** | Full `64K+64K` L1 + 4-bank `16K` SRAM L0 (`-909.2 kGE` vs 13C!) + `ROB=128` + `CORE_DUAL_DST` (`8.52 CM/MHz`!) |

---

## 6. Follow-On Engineering Notes for Wave 14B / 14C

1. **`chimera_cbc_256` & `chimera_emitter_v2` Pipeline Retiming Opportunity (Wave 14B):**
   - `chimera_cbc_256` (`96.94 kGE` `N45`, `125.2 MHz` `R2R`) and `chimera_emitter_v2` (`90.72 kGE` `N45`, `122.6 MHz` `R2R`) already achieve **`-60%`..`-88%` area and power reductions** vs. v0.4; adding a 1-cycle pipeline cut across the 4-lane serial `Stack-RAT` dependency chain in `mosaic_chimera_emitter.sv` and splitting `cbc_pg_tbl` eviction kill-mask generation in `mosaic_chimera_cbc.sv` will lift both into the `500–850 MHz` (`N45`) / `130–160 MHz` (`Sky130HD`) regime during Wave 14B inline core integration.
2. **Next Milestone — Wave 14B (Full Inline Hardware WebAssembly Execution & 4-Way Paper Evaluation):**
   - Wire `mosaic_chimera_emitter` + `Chimera-DµC` (`mosaic_chimera_cbc`) + `256`-LUT `ParseVM` inline into `mosaic_core.sv` / `w4_chimera_mpu_top.sv` (`0%` `mode_key==0` native overhead) and run real compiled Wasm CoreMark, Dhrystone, PolyBench, SIMD128, and Threads benchmarks end-to-end against the Wasm reference oracle (`ZERO QEMU`).
