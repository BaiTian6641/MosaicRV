# MosaicRV `W4-Chimera-MPU` (`MR-MPU-H`) Product Datasheet

> **Honesty & Physical Attribution Boundary (`docs/validation-plan.md` §10.3):**
> - **Measured RTL & Gate-Level Evidence:** Verilator `-Wall` lint, `slang-tidy` AST hygiene, SymbiYosys (`sby` + `z3`) BMC/k-induction/cover/mutant proofs, live Verilator boot simulations over AXI4 & Wishbone B4, and Yosys `read_slang` gate-level synthesis on **`Nangate45`** (`NAND2_X1 = 0.798 um^2`) and **`Sky130HD`** (`sky130_fd_sc_hd__nand2_1 = 3.7536 um^2`) are directly measured on this repository.
> - **Engineering Targets & Projections:** Process-node clock targets (`150 MHz` Sky130HD, `200 MHz` IHP SG13G2, `900 MHz` Nangate45, `1.2/2.0 GHz` 28nm/12nm, and `3.0 GHz` analytical `24 FO4` 5nm/3nm) are engineering targets aligned with MosaicRV's post-Wave-13 pipeline closure plan. No commercial foundry PDK signoff, GDSII tapeout, or functional-safety certification is claimed by this RTL product package alone.

---

## 1. Product Overview & SKU Matrix

`W4-Chimera-MPU` is MosaicRV's flagship 64-bit out-of-order full-RVA23 application and embedded MPU IP core (`product_id_o = 32'h5734_4D50`), integrating:

- **ISA Compliance:** Full `RVA23U64` + `RVA23S64` (`RV64IMAFDCBV` + `Zba`/`Zbb`/`Zbs`/`Zicond`/`Zfa`/`Zfhmin`/`Zvfhmin`/`Zvbb`/`Zve64d`/`Zcb`/`Zcmop`/`Zimop`/`Zicbom`/`Zicbop`/`Zicboz`/`Zicclsm`/`Zawrs`/`Zkt`/`Zvkt` + `Sv39`/`Sv39x4`/`Svade`/`Svpbmt`/`Svinval`/`Svnapot` + `Supm`/`Ssnpm`/`Smnpm`), **mandatory RVV 1.0 (`VEC_ENABLE = 1`, `VLEN = 128`, `ELEN = 64`)**, native **`Zacas`** (`amocas.{b,h,w,d}`; `amocas.q` documented follow-on trapping illegal), **`Zabha`** (byte/halfword AMOs), **`Zalasr`** (load-acquire / store-release), and dynamic per-hart **`Ztso`** via M-mode WARL CSR `0x7C1` (`mcfg_ztso`, reset `0` = `0%` RVWMO overhead).
- **Single-Source Core RTL:** `w4_chimera_mpu_top.sv` instantiates canonical `rtl/core/mosaic_core.sv` (`VEC_ENABLE = 1'b1`, `u_fetch` `ENABLE_PRED = 1'b0`) and live `rtl/core/mosaic_ztso_snoop.sv` with zero duplicated core RTL.

| Parameter | `SKU_STANDARD` (`w4_chimera_mpu_std.json`) | `SKU_N1` (`w4_chimera_mpu_n1.json`) |
| :--- | :---: | :---: |
| **Product ID** | `0x57344D50` (`"W4MP"`) | `0x57344D50` (`"W4MP"`) |
| **Pipeline Width (Fetch/Dec/Ren/Disp/Ret)** | `4`-wide (`Chimera 2-to-1` macro-op fusion) | `4`-wide (`Chimera 2-to-1` macro-op fusion) |
| **Target ROB / LQ / SQ Geometry** | `128` ROB / `32` LQ / `24` SQ | `128` ROB / `32` LQ / `24` SQ |
| **L1I / L1D Cache Geometry** | `64 KiB` 4-way (`1RW` SRAM) / `64 KiB` 4-way (`1RW` SRAM) | `64 KiB` 4-way (`1RW` SRAM) / `64 KiB` 4-way (`1RW` SRAM) |
| **RVV 1.0 Vector Engine (`VEC_ENABLE`)** | Mandatory (`1`), `VLEN=128`, **`1` VPU Lane** | Mandatory (`1`), `VLEN=128`, **`2` VPU Lanes** |
| **Fetch Predictor Gate (`ENABLE_PRED`)** | `0` (single shared BPU, no duplicate) | `0` (single shared BPU, no duplicate) |
| **Dynamic `Ztso` Snoop Replay Engine** | Enabled (`ZTSO_SNOOP_EN = 1`) | Enabled (`ZTSO_SNOOP_EN = 1`) |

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
- **Protocol Guarantees (Formally Proved):** `wb_stb_o -> wb_cyc_o`; `wb_lock_o -> wb_cyc_o`; all outputs hold strictly stable while `wb_cyc_o && wb_stb_o && wb_stall_i`; supports both 0-cycle combinational `ACK`/`ERR` on acceptance and multi-cycle deferred `ACK`/`ERR`; `wb_err_i` propagates exact faults to the core. Ideal for Sky130 / IHP SG13G2 / Caravel / OpenLane tapeout.

---

## 4. Process-Node Optimization Pack Matrix

| Node Pack | SRAM Wrapper & Target Macro | ICG Cell | Clock Constraint | Power / Yield Features | Evidence Status (`§10.3`) |
| :--- | :--- | :--- | :---: | :--- | :--- |
| **`sky130hd`** | `w4_sram_1rw_sky130.sv` (`sky130_sram_2kbyte`/`1kbyte`) | `sky130_fd_sc_hd__dlclkp_1` | `150 MHz` (`6.667 ns`) | ORFS `conb_1` tie cells, Wishbone B4 Caravel ready | Measured Yosys synthesis on `sky130_fd_sc_hd`; core clock is target |
| **`ihp_sg13g2`** | `w4_sram_1rw_ihp130.sv` (`RM_IHPSG13_1P_*`) | `sg13g2_lgcp_1` | `200 MHz` (`5.000 ns`) | Bit-mask expansion (`A_BM`), `sg13g2` ORFS config | Lint + generic/N45/Sky130 synth verified; IHP PDK external |
| **`nangate45`** | `w4_sram_1rw_n45.sv` (`fakeram45_*`) | `CLKGATETST_X1` | `900 MHz` (`1.111 ns`) | ORFS `LOGIC1_X1`/`LOGIC0_X1`, `DONT_USE_CELLS` | Measured Yosys synthesis on `Nangate45`; core clock is target |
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
- **Live Verilator E2E Product Boot Simulations (full RV64IM + Zba/Zbb/Zbs + Zicond + RV64D FP64 + mandatory RVV 1.0 + Zacas/Zabha/Zalasr + dynamic `Ztso` CSR `0x7C1` + live `snoop_inv` → `mosaic_ztso_snoop`):**
  - `sim-axi4` (`w4_chimera_mpu_axi4_top`): **PASS** — `cycles=1412`, `commits=235`, `vec_ret=5`, `vec_elem=16`, `axi_ar=251`, `axi_aw=25`, `axi_lock=13`, `ztso_replays=1`, `proto_err=0`.
  - `sim-wb` (`w4_chimera_mpu_wishbone_top`): **PASS** — `cycles=1485`, `commits=235`, `vec_ret=5`, `vec_elem=16`, `wb_txns=275`, `wb_lock=13`, `ztso_replays=1`, `proto_err=0`.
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
