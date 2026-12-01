# MosaicRV `W4-Chimera-MPU` (`MR-MPU-H`) Product Datasheet

> **Honesty & Physical Attribution Boundary (`docs/validation-plan.md` §10.3):**
> - **Measured RTL, Gate-Level, P&R & FPGA Evidence:** Verilator `5.052` `-Wall` lint, `slang-tidy` AST hygiene, SymbiYosys (`sby` + `z3`/`abc pdr`) BMC/k-induction/cover/mutant proofs (`32/32` tasks incl. `10/10` bus + `4/4` `chimera_v2_fe_wasm` + `4/4` `chimera_v2_wasm_sandbox` + `4/4` `tile_l0_security` + `4/4` `ztso_lq_snoop` + `4/4` `zacas_atomicity`, `5/5` formal mutants + `13/13` rename mutants KILLED), Spike-golden (`ZERO QEMU`) CoreMark/Dhrystone/FP/Vec sweeps (`42/42`), live Verilator boot simulations over AXI4 & Wishbone B4 (plus `3/3` compiled RVA23/RVV ELFs over AXI4), live `Vmosaic_chimera_v2_fe` 4-way Wasm evaluation, `mosaic_vpu_pipe128` `II=1` verification, Yosys `read_slang` + OpenROAD STA on **`Nangate45`** (`0.798 um^2`/GE) and **`Sky130HD`** (`3.7536 um^2`/GE), **`16/16` 0-DRC & 0-Hold (`>= +0.174 ns`) OpenROAD + OpenRCX SPEF 130nm P&R bus-exposing macros** across **`Sky130HD` (`1.80V`, `149.8–152.3 MHz`)** and **`IHP SG13G2` (`1.20V`, `205.8–212.0 MHz`)**, and Sipeed Tang Mega 138K live UART+Wasm simulation (`74,068` cyc) + `yosys synth_gowin -family gw5a` netlist synthesis are directly measured on this repository.
> - **Engineering Targets & Projections:** Process-node core clock targets (`150 MHz` Sky130HD, `200 MHz` IHP SG13G2, `900 MHz` Nangate45, `1.2/2.0 GHz` 28nm/12nm, and `3.0 GHz` analytical `24 FO4` 5nm/3nm) are engineering targets aligned with MosaicRV's pipeline closure roadmap. Hardened 130nm P&R packages cover the unified bus-exposing product subsystem (`w4_chimera_mpu_bus_macro`), all 3 standalone per-bus product variants (`w4_chimera_mpu_variant_{axi4,tilelink,wishbone}`), and 4 standalone sub-macros (`16/16` runs), not a full-core 64 KiB SRAM GDSII tapeout. No commercial foundry PDK signoff, GDSII tapeout, or functional-safety certification is claimed by this RTL product package alone.

![MosaicRV W4-Chimera-MPU Microarchitecture Block Diagram](diagrams/w4_chimera_mpu_architecture.svg)

---

## 1. Product Overview & SKU Matrix

`W4-Chimera-MPU` is MosaicRV's flagship 64-bit out-of-order full-RVA23 application and embedded MPU IP core (`product_id_o = 32'h5734_4D50`), integrating:

- **ISA Compliance:** Full `RVA23U64` + `RVA23S64` (`RV64IMAFDCBV` + `Zba`/`Zbb`/`Zbs`/`Zbc`/`Zbkb`/`Zbkx`/`Zicond`/`Zfa`/`Zfh`/`Zfbfmin`/`Zvfhmin`/`Zvbb`/`Zve64d`/`Zcb`/`Zcmop`/`Zimop`/`Zicbom`/`Zicbop`/`Zicboz`/`Zicclsm`/`Zawrs`/`Zkt`/`Zvkt` + `Sv39`/`Sv39x4`/`Svade`/`Svpbmt`/`Svinval`/`Svnapot` + `Supm`/`Ssnpm`/`Smnpm`), **mandatory RVV 1.0 (`VEC_ENABLE = 1`, `VLEN = 128`, `ELEN = 64`)**, complete native **`Zacas`** (`amocas.{b,h,w,d}` + **128-bit `amocas.q`**), **`Zabha`** (byte/halfword AMOs), **`Zalasr`** (load-acquire / store-release), and dynamic per-hart **`Ztso`** via M-mode WARL CSR `0x7C1` (`mcfg_ztso`, reset `0` = `0%` RVWMO overhead).
- **Single-Source Core RTL & Wave 14A–14C Hardware Engines:** `w4_chimera_mpu_top.sv` instantiates canonical `rtl/core/mosaic_core.sv` (`VEC_ENABLE = 1'b1`, `u_fetch` `ENABLE_PRED = 1'b0`, 4-bank `16 KiB` reset-free `1RW` SRAM Tile-L0 + Hard-DTCM, true RAT Zero-Idiom & Move-Elimination, 256-entry Store-Set MDP) and live `rtl/core/mosaic_ztso_snoop.sv` with zero duplicated core RTL, alongside Wave 14C high-Fmax **`mosaic_vpu_pipe128`** (`1×/2×128b` 4-stage `II=1` + 6-stage Deep FMA RVV 1.0 + Wasm `v128` VPU @ `408.3 MHz` N45) and **`mosaic_chimera_v2_fe`** (pipelined inline programmable Hardware WebAssembly frontend @ `289.9 MHz` N45, `0%` `mode_key==0` native RVA23 overhead).

| Parameter | `SKU_STANDARD` (`w4_chimera_mpu_std.json`) | `SKU_N1` (`w4_chimera_mpu_n1.json`) |
| :--- | :---: | :---: |
| **Product ID** | `0x57344D50` (`"W4MP"`) | `0x57344D50` (`"W4MP"`) |
| **Pipeline Width (Fetch/Dec/Ren/Disp/Ret)** | `4`-wide (`Peek-8 → Emit-4` Dual-Dest + RAT Move/Zero-Elim) | `4`-wide (`Peek-8 → Emit-4` Dual-Dest + RAT Move/Zero-Elim) |
| **ROB / PRF / IQ / LQ / SQ / MDP Geometry** | `128` ROB / `160` PRF (`8b`) / `2×16` IQ / `32` LQ / `24–32` SQ / `256`-MDP | `128` ROB / `192` PRF (`8b`) / `2×24` IQ / `32` LQ / `24–32` SQ / `256`-MDP |
| **L1I / L1D / Tile-L0 SRAM Geometry** | `64 KiB` `1RW` L1I / `64 KiB` `1RW` L1D / `16 KiB` 4-bank `1RW` L0+DTCM | `64 KiB` `1RW` L1I / `64 KiB` `1RW` L1D / `16 KiB` 4-bank `1RW` L0+DTCM |
| **Scalar Execution Units** | `4×` ALU, `2×` `64×16` Booth-CSA MulDiv, `1×` 3-stg `II=1` FPU | `4×` ALU, `2×` `64×16` Booth-CSA MulDiv, `2×` 3-stg `II=1` FPU |
| **RVV 1.0 + Wasm `v128` Vector Engine** | Mandatory (`1`), `VLEN=128`, **`1×128b` `mosaic_vpu_pipe128` (`408 MHz` N45)** | Mandatory (`1`), `VLEN=128`, **`2×128b` `mosaic_vpu_pipe128` (`399 MHz` N45)** |
| **Inline Chimera v2 Hardware Wasm** | `mosaic_chimera_v2_fe` (`256`-LUT, `32`-CAM, `256`-DµC, `32`-C-Stack, 66b Guard, `290 MHz` N45) | `mosaic_chimera_v2_fe` (`256`-LUT, `32`-CAM, `256`-DµC, `32`-C-Stack, 66b Guard, `290 MHz` N45) |
| **Dynamic `Ztso` Snoop Replay Engine** | Enabled (`ZTSO_SNOOP_EN = 1`, CSR `0x7C1`) | Enabled (`ZTSO_SNOOP_EN = 1`, CSR `0x7C1`) |
| **Measured Spike-Golden Performance (W14C)** | **`8.98–9.04 CM/MHz`** / **`3.39 DM/MHz`** / `0.86` `fp_vec` / `1.23` `stress` | **`8.99–9.07 CM/MHz`** / **`3.39 DM/MHz`** / **`0.94`** `fp_vec` / **`1.25`** `stress` |

---

## 2. Top-Level Pinout Specification

### 2.1 Common Control, Snoop, Interrupt & Telemetry Pins (All Product Tops)

| Pin Group | Signal | Dir | Width | Description |
| :--- | :--- | :-: | :-: | :--- |
| **Clock & Reset** | `clk_i` | I | `1` | Core & bus synchronous rising-edge clock |
| | `rst_ni` | I | `1` | Active-low asynchronous-assert, synchronous-deassert reset (2-FF synchronizer inside `w4_chimera_mpu_top`) |
| **Runtime Controls** | `cache_en_i` | I | `1` | Runtime L1I/L1D cache enable (`0` = bypass, `1` = platform-PMA cached) |
| | `fab_dyn_i`, `fab_sched_mode_i` | I | `1`, `2` | Dynamic cluster steering enable & policy |
| | `fe_bpu_en_i`, `fe_fast_fetch_en_i` | I | `1`, `1` | Frontend BPU and fast-fetch loop-buffer controls |
| | `ztso_force_en_i` | I | `1` | External hardware Ztso enable (OR'd with software CSR `0x7C1` bit 0) |
| **Coherent Snoop & Ztso** | `snoop_inv_valid_i`, `snoop_inv_all_i`, `snoop_inv_pa_i` | I | `1`, `1`, `64` | Incoming cross-hart invalidation (AXI4/Wishbone tops; driven internally from Channel B Probe on TileLink top) |
| | `ztso_en_o`, `ztso_replay_valid_o`, `ztso_snoop_busy_o` | O | `1`, `1`, `1` | Live Ztso active status, oldest-violator replay pulse, and snoop busy |
| | `ztso_replay_rob_o`, `ztso_replay_lq_idx_o`, `ztso_replay_ctr_o` | O | `ROB_W`, `LQ_IDX_W`, `32` | Violating load ROB index, LQ slot, and cumulative replay counter |
| | `coh_wr_valid_o`, `coh_wr_addr_o`, `coh_wr_bytes_o`, `coh_wr_all_o` | O | `1`, `64`, `4`, `1` | Core store/AMO/CBO coherence broadcast |
| **Interrupts (CLINT/PLIC/IMSIC)** | `irq_msip_i`, `irq_mtip_i`, `irq_meip_i`, `irq_seip_i` | I | `1` × 4 | Machine software, timer, and M/S external interrupts |
| | `mtime_i` | I | `64` | Platform 64-bit monotonic wall-clock timer |
| **Status & RVFI** | `wfi_halt_o`, `inflight_busy_o`, `priv_mode_o`, `arch_pc_o` | O | `1`, `1`, `2`, `64` | Core sleep, pipeline activity, privilege level, architectural PC |
| | `commit_ctr_o`, `cycle_ctr_o`, `trap_valid_o`, `trap_cause_o`, `trap_tval_o`, `trap_epc_o` | O | `32`, `32`, `1`, `64`×3 | Architectural progress and precise trap observation |
| | `vec_macro_ctr_o`, `vec_elem_ctr_o`, `vec_retire_ctr_o`, `vec_vlenb_o`, `vec_vl_o` | O | `32`×3, `64`×2 | Mandatory RVV 1.0 telemetry |
| | `rvfi_*_o` | O | per-lane | Per-retire-lane PC, instruction, GPR write, store, and CSR write stream |

---

## 3. Industry Bus Wrapper Specifications

### 3.1 AMBA AXI4 Master (`w4_chimera_mpu_axi4_top` / `w4_chimera_mpu_axi4_bridge`)

- **Data / Address / ID:** 64-bit address, 64-bit data, 8-bit `WSTRB`, `ID_W = 4` (`ARID = 4'd0` for instruction fetch with `ARPROT[2] = 1'b1`; `ARID/AWID = 4'd1` for data/atomic with `PROT[2] = 1'b0`).
- **Protocol Guarantees (Formally Proved):**
  - Strictly registered `AW`, `W`, and `AR` channels: `VALID` and all payload fields remain 100% invariant while `!READY` (AMBA AXI4 A3.2.1).
  - Decoupled `AW` and `W` acceptance (supports AW-first, W-first, and simultaneous AW+W handshakes without deadlock).
  - Exclusive `ARLOCK`/`AWLOCK` asserted on `Zacas`/`Zabha`/`RV64A` atomic beats; `OKAY (00)` and `EXOKAY (01)` treated as non-fault, while `SLVERR (10)`, `DECERR (11)`, or unexpected `RID`/`BID` propagate precise bus faults.
  - Fair alternating round-robin arbitration between `imem` and `dmem`.

### 3.2 TileLink TL-UH / TL-C Master (`w4_chimera_mpu_tilelink_top` / `w4_chimera_mpu_tilelink_bridge`)

- **Channels:** Full 64-bit TileLink 1.8.1 `A`, `B`, `C`, `D`, and `E` channels (`SRC_W = 4`, `SINK_W = 4`, `SIZE_W = 3`).
- **Channel A Opcodes:** `Get (4)`, `PutFullData (0)`, `PutPartialData (1)` (auto-selected on partial/split byte strobes), optional native TL-UH `ArithmeticData (2)` / `LogicalData (3)` (`TL_UH_NATIVE_AMO = 1`), and optional TL-C `AcquireBlock (6)` (`TL_C_ACQUIRE_EN = 1`).
- **Coherent B → Ztso → C Pipeline (Formally Proved):** Completely decoupled from Channel `A`/`D`/`E` to guarantee zero TL-C channel priority-inversion deadlock. Every accepted `ProbeBlock (6)` / `ProbePerm (7)` on Channel `B` emits strictly one 1-cycle `snoop_inv_valid_o` pulse with exact `snoop_inv_pa_o` into `mosaic_ztso_snoop`, waits cleanly for `ztso_snoop_busy_i == 0`, and returns a compliant Channel `C` `ProbeAck (4)`.
- **Channel E:** Automatically sends `GrantAck` with exact `e_sink_o` whenever Channel `D` returns `Grant (4)` or `GrantData (5)`.

### 3.3 Wishbone B4 Pipelined Master (`w4_chimera_mpu_wishbone_top` / `w4_chimera_mpu_wishbone_bridge`)

- **Signals:** 64-bit aligned `wb_adr_o`, 64-bit `wb_dat_o`/`wb_dat_i`, 8-bit `wb_sel_o`, `wb_cyc_o`, `wb_stb_o`, `wb_we_o`, `wb_lock_o`, `wb_stall_i`, `wb_ack_i`, `wb_err_i`.
- **Protocol Guarantees (Formally Proved):** `wb_stb_o -> wb_cyc_o`; `wb_lock_o -> wb_cyc_o`; all outputs hold strictly stable while `wb_cyc_o && wb_stb_o && wb_stall_i`; supports both 0-cycle combinational `ACK`/`ERR` on acceptance and multi-cycle deferred `ACK`/`ERR`; `wb_err_i` propagates exact faults to the core. Ideal for Sky130 / IHP SG13G2 / Caravel / OpenLane tapeout and Tang Mega 138K FPGA integration.

---

## 4. Process-Node Optimization Pack Matrix

| Node Pack | SRAM Wrapper & Target Macro | ICG Cell | Clock Constraint | Power / Yield Features | Evidence Status (`§10.3`) |
| :--- | :--- | :--- | :---: | :--- | :--- |
| **`sky130hd`** | `w4_sram_1rw_sky130.sv` (`sky130_sram_2kbyte`/`1kbyte`) | `sky130_fd_sc_hd__dlclkp_1` | `150 MHz` (`6.667 ns`) | ORFS `conb_1` tie cells, Wishbone B4 Caravel ready | **Measured `8/8` 0-DRC & 0-Hold (`>= +0.174 ns`, `149.8–152.3 MHz`) OpenROAD + OpenRCX P&R macros** ([`pnr/sky130hd/`](pnr/sky130hd/PNR_SIGNOFF.md)); full-core clock is target |
| **`ihp_sg13g2`** | `w4_sram_1rw_ihp130.sv` (`RM_IHPSG13_1P_*`) | `sg13g2_lgcp_1` | `200 MHz` (`5.000 ns`) | Bit-mask expansion (`A_BM`), `sg13g2` ORFS config | **Measured `8/8` 0-DRC & 0-Hold (`>= +0.191 ns`, `205.8–212.0 MHz`) OpenROAD + OpenRCX P&R macros** ([`pnr/ihp_sg13g2/`](pnr/ihp_sg13g2/PNR_SIGNOFF.md)); full-core clock is target |
| **`nangate45`** | `w4_sram_1rw_n45.sv` (`fakeram45_*`) | `CLKGATETST_X1` | `900 MHz` (`1.111 ns`) | ORFS `LOGIC1_X1`/`LOGIC0_X1`, `DONT_USE_CELLS` | Measured Yosys + OpenROAD STA across all bridges & core blocks; core clock is target |
| **`foundry_28nm_12nm`** | `w4_sram_1rw_foundry_ecc.sv` (`72b` SECDED) | `w4_icg_foundry.sv` | `1.2 GHz` / `2.0 GHz` | Hamming(72,64) SECDED, MBIST mux, `SLP`/`SD`, IEEE 1801 UPF | RTL lint & Yosys synth verified; 28/12nm targets analytical |
| **`foundry_5nm_3nm`** | `w4_sram_1rw_adv_ecc.sv` (`72b` Dual-Rail) | `w4_icg_adv.sv` | `3.0 GHz` (`24 FO4`) | Dual-rail `VDD_CORE`/`VDD_SRAM`, SECDED, 2-row redundancy CAM, MBIST, UPF | RTL lint & Yosys synth verified; 5/3nm target analytical |

---

## 5. Verification & Gate-Level Synthesis Evidence

*(Measured directly from `make -C products/w4_chimera_mpu verify` on this repository.)*

- **Static Lint Gate (`make -C products/w4_chimera_mpu lint`):**
  - Verilator `5.052` `--lint-only -Wall`: **0 warnings, 0 errors** across all 3 bus bridges, all 10 node SRAM/ICG wrappers, canonical `w4_chimera_mpu_top`, and all 3 bus product tops (`w4_chimera_mpu_axi4_top`, `w4_chimera_mpu_tilelink_top`, `w4_chimera_mpu_wishbone_top`).
  - `slang-tidy --std 1800-2017 --single-unit`: **PASS (`rc=0`)** across `[LoopBeforeResetCheck]`, `[UndrivenRange]`, `[RegisterHasNoReset]`, `[OnlyAssignedOnReset]`, `[XilinxDoNotCareValues]`, `[NoLatchesOnDesign]`, `[AlwaysCombNonBlocking]`, `[EnforcePortPrefix]`.
- **SBY Formal Proofs (`make -C products/w4_chimera_mpu formal`, `sby` + `z3`, 10/10 tasks PASS, `rc=0`):**
  - `verify/axi4_bridge.sby`: `bmc` (d12) PASS, `prove` (k-induction d10) PASS, `cover` (6/6) PASS, **`mutant_drop_valid` (`-DW4_AXI4_MUTANT_DROP_VALID_HOLD`, `expect fail`) KILLED at step 4 (`axi4_bridge_harness.sv:284`)**.
  - `verify/wishbone_bridge.sby`: `bmc` (d12) PASS, `prove` (k-induction d10) PASS, `cover` (4/4) PASS.
  - `verify/tilelink_bridge.sby`: `bmc` (d14) PASS, `prove` (k-induction d10) PASS, `cover` (4/4, proving B-Probe → 1-cycle `snoop_inv` → C-ProbeAck while Channel A is stalled) PASS.
- **Live Verilator E2E & Compiled ELF Product Boot Simulations (full RV64IM + Zba/Zbb/Zbs + Zicond + RV64D FP64 + mandatory RVV 1.0 + Zacas/Zabha/Zalasr + dynamic `Ztso` CSR `0x7C1` + live `snoop_inv` → `mosaic_ztso_snoop`):**
  - `sim-axi4` (`w4_chimera_mpu_axi4_top`): **PASS** — `cycles=1,412`, `commits=235`, `vec_ret=5`, `vec_elem=16`, `axi_ar=251`, `axi_aw=25`, `axi_lock=13`, `ztso_replays=1`, `proto_err=0`.
  - `sim-wb` (`w4_chimera_mpu_wishbone_top`): **PASS** — `cycles=1,485`, `commits=235`, `vec_ret=5`, `vec_elem=16`, `wb_txns=275`, `wb_lock=13`, `ztso_replays=1`, `proto_err=0`.
  - **Compiled ELF AXI4 Boots (`3/3` PASS):** `dhrystone_rva23.elf` (`109,820` instret), `coremark_perf_rva23.elf` (`307,435` instret, **`8.1551 CM/MHz`** end-to-end over serialized 64-bit AXI4), and `fp_vec_bench_rv64gcv.elf` (`23,122` instret) — all `tohost == 1`, exact Spike `.signature`, `proto_err=0`.
- **Native Yosys `0.69` + `read_slang` Gate-Level Synthesis (`make -C products/w4_chimera_mpu synth-bridges`, 13/13 targets × 2 PDKs, `0` errors, `0` `$dlatch`, `0` `$mod`/`$div`):**

| Target Module | N45 Area (`um^2`) | N45 kGE (`0.798 um^2`) | N45 FFs / LTP | Sky130HD Area (`um^2`) | Sky130HD kGE (`3.7536 um^2`) | Sky130HD FFs / LTP | `$mod`/`$div` |
| :--- | ---: | ---: | :---: | ---: | ---: | :---: | :---: |
| `w4_chimera_mpu_axi4_bridge` | `1753.74` | `2.198` | `223` / `5` | `8370.53` | `2.230` | `223` / `5` | `0` / `0` |
| `w4_chimera_mpu_tilelink_bridge` | `2206.47` | `2.765` | `306` / `8` | `10501.32` | `2.798` | `306` / `7` | `0` / `0` |
| `w4_chimera_mpu_wishbone_bridge` | `1742.57` | `2.184` | `220` / `7` | `8369.28` | `2.230` | `220` / `8` | `0` / `0` |
| `w4_sram_1rw_{sky130,ihp130,n45}` (`DEPTH=32`, 1RW) | `10.91` | `0.014` | `0` / `2` | `56.30` | `0.015` | `0` / `1` | `0` / `0` |
| `w4_icg_{sky130,ihp130,n45,foundry,adv}` | `7.45` | `0.009` | `1` / `1` | `38.79` | `0.010` | `1` / `1` | `0` / `0` |
| `w4_sram_1rw_foundry_ecc` (`DEPTH=32`, 72b SECDED) | `1168.27` | `1.464` | `1` / `12` | `5993.25` | `1.597` | `1` / `10` | `0` / `0` |
| `w4_sram_1rw_adv_ecc` (`DEPTH=32`, Dual-Rail+CAM) | `1218.81` | `1.527` | `2` / `12` | `6642.62` | `1.770` | `2` / `12` | `0` / `0` |

---

## 6. Wave 14A–14C Hardware Wasm, Compact VPU, Dual 130nm Per-Bus P&R & Tang Mega 138K FPGA Summary

![Project Chimera v2 Hardware WebAssembly Pipeline](diagrams/chimera_v2_wasm_pipeline.svg)

- **Chimera v2 Hardware WebAssembly (`mosaic_chimera_v2_fe`, [`wave14c-fmax-closure-perbus-pnr-docs-verification.md`](../../results/reports/wave14c-fmax-closure-perbus-pnr-docs-verification.md)):**
  - Signed `tools/chimera/packs/wasm_core_v1.json` (`210` opcodes, `SHA-256` + `CRC32` verified, strict `R01` zero hardcoded external opcodes).
  - Live 4-way evaluation across `5/5` bit-exact W3C `.wasm` benchmarks (`wasm_coremark_kernel`, `wasm_dhrystone_kernel`, `wasm_fp_polybench`, `wasm_simd128_matmul`, `wasm_threads_sandbox`) on Wave 14C pipelined `mosaic_chimera_v2_fe` (`289.9 MHz` N45 = **`4.45×`** W14B Fmax; `64.4 MHz` Sky130HD = **`3.44×`**): **`14.01×`** geomean speedup vs SW interpreter, **`3.78×`** vs in-order stack HW (**`4.15×` net wall-clock speedup vs W14B!**), **`0.516`** native µops/Wasm-op, `92.1%–95.6%` `DµC` hit rate, `23–28` cycle (`<100 ns`) cold start, `2/2` intentional OOB attacks trapped (`0` bytes leaked), and `4/4` `formal/chimera_v2_fe_wasm.sby` tasks PASS (incl. `mutant_bounds` KILLED).
- **Compact High-Fmax `II=1` Pipelined RVV 1.0 + Wasm `v128` VPU (`mosaic_vpu_pipe128`) & `1RW` Tile-L0:**
  - `mosaic_vpu_pipe128` (4-stage `II=1` int/mul/shift + 6-stage `PIPE_FMA_DEEP=1` `451.1 MHz` FPU): **`334.11 kGE` @ `408.3 MHz` `N45` (`2.55×` W14B) / `357.23 kGE` @ `86.2 MHz` `Sky130HD` (`2.51×`)** for `L1`, and **`635.12 kGE` @ `398.6 MHz` `N45` (`2.64×`) / `681.22 kGE` @ `87.4 MHz` `Sky130HD` (`6.83×`!)** for `L2`; `tb_vpu_pipe128` passes `279/279` (`VPU_LANES=1`, `16 B/cyc`) and `281/281` (`VPU_LANES=2`, `32 B/cyc`) at `II=1.00`, with `34/34` legacy RVV/core regressions clean.
  - 4-bank `16 KiB` `1RW` Tile-L0 + Hard-DTCM (`mosaic_tile_l0_bank`): **`1,042.17 → 132.97 kGE` (`-87.2%`)** `N45` / **`1,010.08 → 137.17 kGE` (`-86.4%`)** `Sky130HD`, `0` CAM, `4/4` `formal/tile_l0_security.sby` k-induction PASS.
- **Dual 130nm Open-Silicon `16/16` 0-DRC & 0-Hold OpenROAD P&R Packages ([`pnr/README.md`](pnr/README.md)):**
  - **`16/16` 0-DRC & 0-Hold (`>= +0.174 ns`)** post-route OpenRCX SPEF macros (`8` × `Sky130HD` `1.80V` @ `150 MHz` + `8` × `IHP SG13G2` `1.20V` @ `200 MHz`, `12.5 MB`): `w4_chimera_mpu_bus_macro` closes at **`70.23 kGE` / `0.885 mm²` / `149.8 MHz` / `+0.216 ns` hold / `79.90 mW`** (`Sky130HD`) and **`70.87 kGE` / `1.584 mm²` / `205.8 MHz` / `+0.195 ns` hold / `92.30 mW`** (`IHP SG13G2`), alongside 3 standalone per-bus product variants: **`variant_axi4`** (`152.3 / 207.9 MHz`, `843` pins), **`variant_tilelink`** (`152.1 / 212.0 MHz`, `904` pins), and **`variant_wishbone`** (`150.0 / 210.1 MHz`, `704` pins).
- **Sipeed Tang Mega 138K (`GW5AST-LV138FPG676A`) Bare-Metal FPGA SoC ([`fpga/tang_mega_138k/README.md`](fpga/tang_mega_138k/README.md)):**
  - Live canonical `w4_chimera_mpu_wishbone_top` `8N1` UART + interactive Wasm boot (`74,068` cyc, `405` bytes, `6/6` commands, `0` framing errs) and real `yosys synth_gowin -family gw5a` netlist closure (`64,025` LUT4 + `24,177` ALU = **`63.80%`**, `9,012` DFF = `6.52%`, `51` BSRAM = `15.00%`, `0` DSP, `14` IOs).
