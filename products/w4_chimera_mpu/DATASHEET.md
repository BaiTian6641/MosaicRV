# MosaicRV `W4-Chimera-MPU` (`MR-MPU-H`) Product Datasheet

> **Honesty & Physical Attribution Boundary (`docs/validation-plan.md` §10.3):**
> - **Measured RTL, Gate-Level, P&R & FPGA Evidence:** Verilator `5.052` `-Wall` lint, `slang-tidy` AST hygiene, SymbiYosys (`sby` + `z3`/`abc pdr`) BMC/k-induction/cover/mutant proofs (**`40/40` tasks** incl. `10/10` bus + `4/4` `pod_tile_l0_coherency` + `4/4` `chimera_pod_isolation` + `4/4` `chimera_v2_fe_wasm` + `4/4` `chimera_v2_wasm_sandbox` + `4/4` `tile_l0_security` + `4/4` `ztso_lq_snoop` + `4/4` `zacas_atomicity`, **`7/7` formal mutants + `13/13` rename mutants KILLED**), Spike-golden (`ZERO QEMU`) CoreMark/Dhrystone/FP/Vec sweeps (`42/42` W15A + `24/24` W15B regression PASS), live `W2 Pod`/`W4 Pod` fusion (`tb_pod_fusion_w2_w4` `10/10`) & symmetric swappable `1+1`/`2+2` Chimera Pod FE (`tb_chimera_pod_fe`) sims, live Verilator boot simulations over AXI4 & Wishbone B4 (`sim-axi4`, `sim-wb`, `tb_w1_mosaic_mcu_wb` `119/119` bit-exact RV64IM+Zicsr core boot, plus `3/3` compiled RVA23/RVV ELFs over AXI4), live `Vmosaic_chimera_v2_fe` 4-way Wasm evaluation, `mosaic_vpu_pipe128` `II=1` verification (`1,430/1,430`), `mosaic_fpu_zfh_bf16_tb` (`432/432`), Yosys `read_slang` + OpenROAD STA on **`IHP SG13G2`** (`7.2576 um^2`/GE), **`Nangate45`** (`0.798 um^2`/GE) and **`Sky130HD`** (`3.7536 um^2`/GE), **`25/25` 0-DRC & 0-Hold (`>= +0.164 ns` 130nm / `+0.061 ns` 45nm) OpenROAD + OpenRCX SPEF 4-PDK P&R macros** across **`IHP SG13G2` (`1.20V` 7M, `311.0–485.2 MHz` + full W1 core `217.4 MHz`)**, **`IHP SG13CMOS5L` (`1.20V` 5M `M1–M4+TM1`, `316.9–343.6 MHz` + full W1 core `216.3 MHz`)**, **`Nangate45` (`1.10V` 45nm, full W1 core `723.1 MHz`)**, and **`Sky130HD` (`1.80V`, `242.2–365.6 MHz` archive + `104.7 MHz` 1-pass W1 validation)**, and Sipeed Tang Mega 138K live UART+Wasm simulation (`74,068` cyc) + `yosys synth_gowin -family gw5a` netlist synthesis are directly measured on this repository.
> - **Engineering Targets & Projections:** Active 130nm physical optimization targets **`IHP SG13G2` (Primary 7M)** and **`IHP SG13CMOS5L` (Secondary 5M pure CMOS)** alongside **`Nangate45`** (45nm high-speed reference), while **`Sky130HD`** is retained strictly for `~100 MHz` sanity validation and reserved for a future low-power / low-frequency specialized derivative track. Hardened 4-PDK P&R packages cover the unified bus-exposing product subsystem (`w4_chimera_mpu_bus_macro`), standalone per-bus variants (`AXI4`/`TileLink`/`Wishbone`), 4 sub-macros, and the assembled 5-stage RV64IM+Zicsr full core `w1_mosaic_mcu_wb_macro` (`25/25` runs) — not a full 4-wide OoO `W4` 64 KiB SRAM GDSII tapeout (standalone `W4` OoO core blocks currently measure `~386–743 MHz` on `Nangate45` and `~80–170 MHz` on `Sky130HD` RT). Optional parameterized **`W4-Chimera-MPU-SMT` (`SMT_THREADS=2`)**, `W8 Pod` / `6×W4` cohort, staggered March IHP MPW schedules, and advanced-node analytical clocks (`1.5–2.2 GHz` 28nm/20nm, `2.8–3.5 GHz` 14nm–7nm) are engineering planning targets. No commercial foundry PDK signoff, GDSII tapeout, or functional-safety certification is claimed by this RTL product package alone.

![MosaicRV W4-Chimera-MPU Microarchitecture Block Diagram](diagrams/w4_chimera_mpu_architecture.svg)

---

## 1. Product Overview & SKU Matrix

`W4-Chimera-MPU` is MosaicRV's **default flagship** 64-bit 4-wide out-of-order full-RVA23 application and embedded MPU IP core (`product_id_o = 32'h5734_4D50`; plus Wave 16A verified optional parameterized **`W4-Chimera-MPU-SMT` (`SKU_SMT`, `SMT_THREADS=2`)**, core-integrated **`w4_chimera_v2_complex_top`**, and recursive pairwise **`W2 Pod` (`config/w2_pod_2xw1.json`)** / **`W4 Pod` (`config/w4_pod_2xw2.json`)** manifests), integrating:

- **ISA Compliance:** Full `RVA23U64` + `RVA23S64` (`RV64IMAFDCBV` + `Zba`/`Zbb`/`Zbs`/`Zbc`/`Zbkb`/`Zbkx`/`Zicond`/`Zfa`/`Zfh`/`Zfbfmin`/`Zvfhmin`/`Zvbb`/`Zve64d`/`Zcb`/`Zcmop`/`Zimop`/`Zicbom`/`Zicbop`/`Zicboz`/`Zicclsm`/`Zawrs`/`Zkt`/`Zvkt` + `Sv39`/`Sv39x4`/`Svade`/`Svpbmt`/`Svinval`/`Svnapot` + `Supm`/`Ssnpm`/`Smnpm`), **mandatory RVV 1.0 (`VEC_ENABLE = 1`, `VLEN = 128`, `ELEN = 64`)**, complete native **`Zacas`** (`amocas.{b,h,w,d}` + **128-bit `amocas.q`**), **`Zabha`** (byte/halfword AMOs), **`Zalasr`** (load-acquire / store-release), and dynamic per-hart **`Ztso`** via M-mode WARL CSR `0x7C1` (`mcfg_ztso`, reset `0` = `0%` RVWMO overhead).
- **OS-Capable Virtualization, DBT & Container Hardware Support:** On OS-capable `W4-Chimera-MPU` / `W4-SMT` / `W4 Pod` / `W8 Pod` configurations, `mosaic_chimera_v2_fe` extends beyond MCU/IoT WebAssembly to support **QEMU-TCG DBT** (dynamic `Ztso` + `aux6` flags + `TPL_REG_DIRECT` + `DµC` superblocks), **KVM virtualization** (`H`-extension `Sv39x4` two-stage PTW + `VS`-mode + independent `MEIP/SEIP/VSEIP` + 1-cycle Flash-Invalidate `Tile-L0`), and **Docker/OCI containers** (register-direct `eBPF` XDP/seccomp-BPF + 66-bit bounds guard + Wasm/WASI), all strictly `R01`-compliant with zero hardcoded external ISA opcodes and `0%` overhead at `mode_key==0`.
- **Single-Source Core RTL & Wave 14A–15A Hardware Engines:** `w4_chimera_mpu_top.sv` instantiates canonical `rtl/core/mosaic_core.sv` (`VEC_ENABLE = 1'b1`, `u_fetch` `ENABLE_PRED = 1'b0`, 4-bank `16 KiB` Context Flash-Invalidate `1RW` SRAM Tile-L0 + Hard-DTCM, 2-stage `PIPE_RENAME` w/ true RAT Zero-Idiom & Move-Elimination, 256-entry Store-Set MDP, asymmetric `3 LSU (2L+1S)`, 11-stage split `mosaic_fpu` + `FP_SLOTS=16`) and live `rtl/core/mosaic_ztso_snoop.sv` with zero duplicated core RTL, alongside Wave 15A high-Fmax no-FP64-array **`mosaic_vpu_pipe128`** (`1×/2×128b` `II=1` INT + `24×24` FP32/FP16/BF16 + Wasm `v128` + `VEC_FP64_MODE=1` shared 2-phase split FP64 @ `569.8 MHz` N45 / `-47.5%..-55.7%` area) and **`mosaic_chimera_v2_fe`** (pipelined inline programmable frontend @ `289.9 MHz` N45, `0%` `mode_key==0` native RVA23 overhead).

| Parameter | `SKU_STANDARD` (`w4_chimera_mpu_std.json`) | `SKU_N1` (`w4_chimera_mpu_n1.json`) |
| :--- | :---: | :---: |
| **Product ID** | `0x57344D50` (`"W4MP"`) | `0x57344D50` (`"W4MP"`) |
| **Pipeline Width (Fetch/Dec/Ren/Disp/Ret)** | `4`-wide (`Peek-8 → Emit-4` Dual-Dest + 2-Stg Rename + Move/Zero-Elim) | `4`-wide (`Peek-8 → Emit-4` Dual-Dest + 2-Stg Rename + Move/Zero-Elim) |
| **ROB / PRF / IQ / LQ / SQ / LSU / MDP** | `128` ROB / `160` PRF (`8b`) / `2×16` IQ / `32` LQ / `24–32` SQ / **`3` LSU (`2L+1S`)** / `256`-MDP | `128` ROB / `192` PRF (`8b`) / `2×24` IQ / `32` LQ / `24–32` SQ / **`3` LSU (`2L+1S`)** / `256`-MDP |
| **L1I / L1D / Tile-L0 SRAM Geometry** | `64 KiB` `1RW` L1I / `64 KiB` `1RW` L1D / `16 KiB` 4-bank Flash-Inv `1RW` L0 (`8m`) | `64 KiB` `1RW` L1I / `64 KiB` `1RW` L1D / `16 KiB` 4-bank Flash-Inv `1RW` L0 (`8m`) |
| **Scalar Execution Units** | `4×` ALU, `2×` `64×16` Booth-CSA MulDiv, `1×` 11-stg Split `II=1` FPU (`645 MHz` N45) | `4×` ALU, `2×` `64×16` Booth-CSA MulDiv, `2×` 11-stg Split `II=1` FPU (`645 MHz` N45) |
| **RVV 1.0 + Wasm `v128` Vector Engine** | Mandatory (`1`), `VLEN=128`, **`1×128b` `mosaic_vpu_pipe128` (`175 kGE @ 570 MHz` N45)** | Mandatory (`1`), `VLEN=128`, **`2×128b` `mosaic_vpu_pipe128` (`307 kGE @ 510 MHz` N45)** |
| **Inline Chimera v2 Hardware Wasm** | `mosaic_chimera_v2_fe` (`256`-LUT, `32`-CAM, `256`-DµC, `32`-C-Stack, 66b Guard, `290 MHz` N45) | `mosaic_chimera_v2_fe` (`256`-LUT, `32`-CAM, `256`-DµC, `32`-C-Stack, 66b Guard, `290 MHz` N45) |
| **Dynamic `Ztso` Snoop Replay Engine** | Enabled (`ZTSO_SNOOP_EN = 1`, CSR `0x7C1`; 14-FO4 4-bank P&R `271/336 MHz`) | Enabled (`ZTSO_SNOOP_EN = 1`, CSR `0x7C1`; 14-FO4 4-bank P&R `271/336 MHz`) |
| **Measured Spike-Golden Performance (W15A)** | **`9.16–9.17 CM/MHz`** (`RVA23`) / **`3.39 DM/MHz`** / `0.83` `fp_vec` / `1.21` `stress` | **`9.17 CM/MHz`** (`RVA23`) / **`3.39 DM/MHz`** / **`0.92`** `fp_vec` / **`1.22`** `stress` |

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
| **Interrupts (CLINT/PLIC/IMSIC)** | `irq_msip_i`, `irq_mtip_i`, `irq_meip_i`, `irq_seip_i` | I | `1` × 4 | Machine software, timer, and **independent** M-mode (`MEIP`, `mip[11]`) / S-mode (`SEIP`, `mip[9]`, delegatable via `mideleg[9]`) external interrupts |
| | `mtime_i` | I | `64` | Platform 64-bit monotonic wall-clock timer |
| **SKU Identity & Geometry Lock** | `product_id_o`, `product_sku_o`, `product_node_o` | O | `32`, `2`, `3` | Static product ID (`0x57344D50`), selected SKU enum, and process-node tag |
| | `geom_decode_w_o`, `geom_rename_w_o`, `geom_retire_w_o`, `geom_rob_n_o`, `geom_prf_n_o`, `geom_lq_n_o`, `geom_sq_n_o`, `geom_lsu_n_o`, `geom_fpu_n_o`, `geom_vpu_lanes_o`, `geom_sku_match_o` | O | `8`..`16`, `1` | Live elaborated `mosaic_cfg_pkg` geometry observability + elaboration-time (`-DW4_ENFORCE_SKU_GEOM`) SKU lock flag |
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
  - **2-Beat Aligned Unaligned-Fetch Stitching (Wave 15C, SBY k-induction proved):** Narrow instruction fetches crossing an 8-byte boundary (notably 32-bit instructions at `PC % 8 == 6` under RVC, plus `SZ_WORD` at offsets `5..7` and `SZ_HALF` at offset `7`) split cleanly into two single-beat aligned 64-bit reads (`ARLEN=0, ARSIZE=3'd3`, never crossing an AMBA AXI4 4 KiB burst boundary) and stitch `{beat1[15:0], beat0[63:48]}` with exact RVC `imem_rsp_len_o` decoding. (Identical 2-beat unaligned fetch stitching is implemented and k-induction proved in both `w4_chimera_mpu_tilelink_bridge` and `w4_chimera_mpu_wishbone_bridge`, alongside intra-line 32-bit extraction & line-straddle bypass in `mosaic_l1_cache_path`.)

### 3.2 TileLink TL-UH / TL-C Master (`w4_chimera_mpu_tilelink_top` / `w4_chimera_mpu_tilelink_bridge`)

- **Channels:** Full 64-bit TileLink 1.8.1 `A`, `B`, `C`, `D`, and `E` channels (`SRC_W = 4`, `SINK_W = 4`, `SIZE_W = 3`).
- **Channel A Opcodes:** `Get (4)`, `PutFullData (0)`, `PutPartialData (1)` (auto-selected on partial/split byte strobes), optional native TL-UH `ArithmeticData (2)` / `LogicalData (3)` (`TL_UH_NATIVE_AMO = 1`), and optional TL-C `AcquireBlock (6)` (`TL_C_ACQUIRE_EN = 1`).
- **Coherent B → Ztso → C Pipeline (Formally Proved):** Completely decoupled from Channel `A`/`D`/`E` to guarantee zero TL-C channel priority-inversion deadlock. Every accepted `ProbeBlock (6)` / `ProbePerm (7)` on Channel `B` emits strictly one 1-cycle `snoop_inv_valid_o` pulse with exact `snoop_inv_pa_o` into `mosaic_ztso_snoop`, waits cleanly for `ztso_snoop_busy_i == 0`, and returns a compliant Channel `C` `ProbeAck (4)`.
- **Channel E:** Automatically sends `GrantAck` with exact `e_sink_o` whenever Channel `D` returns `Grant (4)` or `GrantData (5)`.

### 3.3 Wishbone B4 Pipelined Master (`w4_chimera_mpu_wishbone_top` / `w4_chimera_mpu_wishbone_bridge`)

- **Signals:** 64-bit aligned `wb_adr_o`, 64-bit `wb_dat_o`/`wb_dat_i`, 8-bit `wb_sel_o`, `wb_cyc_o`, `wb_stb_o`, `wb_we_o`, `wb_lock_o`, `wb_stall_i`, `wb_ack_i`, `wb_err_i`.
- **Protocol Guarantees (Formally Proved):** `wb_stb_o -> wb_cyc_o`; `wb_lock_o -> wb_cyc_o`; all outputs hold strictly stable while `wb_cyc_o && wb_stb_o && wb_stall_i`; supports both 0-cycle combinational `ACK`/`ERR` on acceptance and multi-cycle deferred `ACK`/`ERR`; `wb_err_i` propagates exact faults to the core. Ideal for Sky130 / IHP SG13G2 / Caravel / OpenLane tapeout and Tang Mega 138K FPGA integration.

---

## 4. Process-Node Optimization Pack Matrix (IHP-First Multi-PDK Priority)

| Priority & Node Pack | SRAM Wrapper & Target Macro | ICG Cell | Clock Constraint | Power / Yield Features | Evidence Status (`§10.3`) |
| :--- | :--- | :--- | :---: | :--- | :--- |
| **1 — Primary 130nm (7M): `ihp_sg13g2`** | `w4_sram_1rw_ihp130.sv` (`RM_IHPSG13_1P_*`) | `sg13g2_lgcp_1` | `300 MHz` (`3.333 ns`) / `250 MHz` W1 | 7-metal (`M1–M5+TM1+TM2`), `1.20V TT`, bit-mask expansion (`A_BM`), `sg13g2` ORFS config | **Measured `9/9` 0-DRC & 0-Hold (`>= +0.169 ns`) OpenROAD + OpenRCX P&R macros:** `311.0–485.2 MHz` bus/Ztso suite + **`217.4 MHz` full 5-stage RV64IM core `w1_mosaic_mcu_wb_macro`** ([`pnr/ihp_sg13g2/`](pnr/ihp_sg13g2/PNR_SIGNOFF.md)) |
| **2 — Secondary 130nm (5M): `ihp_sg13cmos5l`** | `w4_sram_1rw_ihp_cmos5l.sv` (`sg13cmos5l_sram` / `RM_IHPSG13_1P_*`) | `sg13cmos5l_lgcp_1` | `300 MHz` (`3.333 ns`) / `220 MHz` W1 | Official `IHP-Open-PDK` 5-metal pure CMOS (`M1–M4+TM1`, `0` `M5`/`TM2`), `1.20V TT`, cost-optimized Window 1 MPW stack | **Measured `6/6` 0-DRC & 0-Hold (`>= +0.164 ns`) strictly 5-metal (`M2–M4`) OpenROAD + OpenRCX P&R macros:** **`316.9–343.6 MHz`** per-bus/Ztso suite + **`216.3 MHz` full W1 core** ([`pnr/ihp_sg13cmos5l/`](pnr/ihp_sg13cmos5l/PNR_SIGNOFF.md)) |
| **3 — High-Speed 45nm Ref: `nangate45`** | `w4_sram_1rw_n45.sv` (`fakeram45_*`) | `CLKGATETST_X1` | `730–900 MHz` | ORFS `LOGIC1_X1`/`LOGIC0_X1`, `DONT_USE_CELLS`, non-over-pipelined Fmax benchmark | **Measured `1/1` 0-DRC & 0-Hold (`+0.061 ns`) full W1 core P&R at `723.1 MHz`** ([`pnr/nangate45/`](pnr/nangate45/PNR_SIGNOFF.md)) + full OpenROAD STA across all W4/Pod/Chimera blocks |
| **4 — Backup Val / Future Low-Power: `sky130hd`** | `w4_sram_1rw_sky130.sv` (`sky130_sram_2kbyte`/`1kbyte`) | `sky130_fd_sc_hd__dlclkp_1` | `100 MHz` val (`240 MHz` W15A archive) | ORFS `conb_1` tie cells, `0` `lpflow_*`/`*_0`; reserved for `~100 MHz` sanity validation & future low-power/low-frequency derivative track | **Measured `9/9` 0-DRC & 0-Hold (`>= +0.199 ns`):** `8/8` archived W15A `242.2–365.6 MHz` macros + **`104.7 MHz` 1-pass W1 core validation** ([`pnr/sky130hd/`](pnr/sky130hd/PNR_SIGNOFF.md)) |
| **Commercial 28/12nm: `foundry_28nm_12nm`** | `w4_sram_1rw_foundry_ecc.sv` (`72b` SECDED) | `w4_icg_foundry.sv` | `1.2 GHz` / `2.0 GHz` | Hamming(72,64) SECDED, MBIST mux, `SLP`/`SD`, IEEE 1801 UPF | RTL lint & Yosys synth verified; 28/12nm targets analytical |
| **Commercial 5/3nm: `foundry_5nm_3nm`** | `w4_sram_1rw_adv_ecc.sv` (`72b` Dual-Rail) | `w4_icg_adv.sv` | `3.0 GHz` (`24 FO4`) | Dual-rail `VDD_CORE`/`VDD_SRAM`, SECDED, 2-row redundancy CAM, MBIST, UPF | RTL lint & Yosys synth verified; 5/3nm target analytical |

---

## 5. Verification & Gate-Level Synthesis Evidence

*(Measured directly from `make -C products/w4_chimera_mpu verify` on this repository.)*

- **Static Lint Gate (`make -C products/w4_chimera_mpu lint`):**
  - Verilator `5.052` `--lint-only -Wall`: **0 warnings, 0 errors** across all 3 bus bridges, all 12 node SRAM/ICG wrappers (incl. `ihp_sg13cmos5l`), canonical `w4_chimera_mpu_top`, all 3 bus product tops (`w4_chimera_mpu_axi4_top`, `w4_chimera_mpu_tilelink_top`, `w4_chimera_mpu_wishbone_top`), and assembled `w1_mosaic_mcu_wb_macro`.
  - `slang-tidy --std 1800-2017 --single-unit`: **PASS (`rc=0`)** across `[LoopBeforeResetCheck]`, `[UndrivenRange]`, `[RegisterHasNoReset]`, `[OnlyAssignedOnReset]`, `[XilinxDoNotCareValues]`, `[NoLatchesOnDesign]`, `[AlwaysCombNonBlocking]`, `[EnforcePortPrefix]`.
- **SBY Formal Proofs (`make -C products/w4_chimera_mpu formal`, `sby` + `z3`, 10/10 tasks PASS, `rc=0`):**
  - `verify/axi4_bridge.sby`: `bmc` (d12) PASS, `prove` (k-induction d10) PASS, `cover` (6/6) PASS, **`mutant_drop_valid` (`-DW4_AXI4_MUTANT_DROP_VALID_HOLD`, `expect fail`) KILLED at step 4 (`axi4_bridge_harness.sv:284`)**.
  - `verify/wishbone_bridge.sby`: `bmc` (d12) PASS, `prove` (k-induction d10) PASS, `cover` (4/4) PASS.
  - `verify/tilelink_bridge.sby`: `bmc` (d14) PASS, `prove` (k-induction d10) PASS, `cover` (4/4, proving B-Probe → 1-cycle `snoop_inv` → C-ProbeAck while Channel A is stalled) PASS.
- **Live Verilator E2E, SKU-Locked 6-Part AXI4 (incl. KVM `H`-Ext), `W4_SMT` Dual-Thread, Complex & 4-ELF Product Simulations (Wave 16A):**
  - `sim-axi4` (`w4_chimera_mpu_axi4_top`, `SKU=W4_STD` `cfg_hash=0x5199984f4dbc41e4` & `SKU=W4_N1` `cfg_hash=0x46699b692cce3e9e`): **ALL `6/6` subtests PASS on both SKUs** — SKU geometry lock, full ISA/RVV/Zacas/Ztso snoop boot (`1,448c`, `commits=237`, `ztso_replays=1`, `proto_err=0`), 4-offset `PC % 8 ∈ {0,2,4,6}` + `PC % 64 == 62` unaligned fetch (`0/0/0`, `1/0/0`, `1/1/1`), independent `MEIP`/`SEIP` + `mideleg[9]` S-mode delegation (`986c`, `traps=3`), and **Subtest #6 Live KVM `H`-Extension Virtualization (`AXI4_kvm_hext_virt`, `1,024c`, `commits=135`, `traps=2`, `proto_err=0`: `M→HS→hsv.d/hlv.d/hfence→VS→VSEIP(vscause=0x8000000000000009)→VS sret→VS ecall VM-Exit scause=10/SPV=1→sfence.vma`)**.
  - `sim-wb` (`w4_chimera_mpu_wishbone_top`, `SKU=W4_STD` & `SKU=W4_N1`): **ALL `5/5` subtests PASS on both SKUs** (`proto_err=0`).
  - `sim-chimera-complex` (`w4_chimera_v2_complex_top`, `SKU=W4_STD`): **PASS** — `cycles=412, commits=349, hash=0xf12bb9db, ztso_couple=0->3->0, duc_hits=1, smc_inv=5->7, emit_uops=2, oob_traps=1`.
  - `sim-smt` (`w4_chimera_mpu_smt_top`, `SKU=W4_SMT`, `SMT_THREADS=2`, `cfg_hash=0x5d46597c0a46f059`): **PASS** — `cycles=420, h0_commits=542, h1_commits=672, agg_commits=1,214 (2.89 agg IPC), pers_switches=3 (SCALAR->SMT->BORROW->SMT), concurrent_h0_h1=1, traps=0`.
  - `sim-w1-mcu` (`tb_w1_mosaic_mcu_wb`, `w1_mosaic_mcu_wb_macro`): **PASS** — **`119/119` retired RV64IM+Zicsr instructions BIT-EXACT vs `mosaic_bringup_core`**, `161` stalled Wishbone B4 transactions.
  - **Compiled ELF AXI4 Boots (`make sim-elf-axi4`, `SKU=W4_STD`, `4/4` PASS):** `coremark_perf_rva23.elf` (`160,613` cyc / `380,578` commits, `2.370` IPC; internal `-DITERATIONS=1` timed kernel `8.1551 CM/MHz`), `dhrystone_rva23.elf` (`65,215` cyc / `119,526` commits, `1.833` IPC), `fp_vec_bench_rv64gcv.elf` (`56,973` cyc / `41,862` commits, `0.735` IPC), and **`wasm_sw_interp_rv64gc.elf`** (`239,254` total cyc / `322,427` commits = `1.348` whole-ELF IPC; `117,472` kernel cyc = **`1.975` kernel IPC**, `5/5` Spike-exact, establishing **`26.64×`** real SW-ELF speedup for Chimera v2) — all `tohost == 1`, exact frozen Spike `.signature`, `proto_err=0`.
- **Native Yosys `0.69` + `read_slang` Gate-Level Synthesis (`make -C products/w4_chimera_mpu synth-bridges synth-ihp-cmos5l`, `0` errors, `0` `$dlatch`, `0` `$mod`/`$div`):**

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

## 6. Wave 14A–15B Hardware Wasm, Recursive Pairwise Pods, 4-PDK `25/25` P&R & Tang Mega 138K FPGA Summary

![Project Chimera v2 Hardware WebAssembly Pipeline](diagrams/chimera_v2_wasm_pipeline.svg)

- **Wave 15B Recursive Pairwise Pods (`W2 Pod` `2×W1↔W2` & `W4 Pod` `2×W2↔W4`, [`wave15b-w2-w4-pod-fusion-ihp-sg13cmos5l-fullcore-pnr-verification.md`](../../results/reports/wave15b-w2-w4-pod-fusion-ihp-sg13cmos5l-fullcore-pnr-verification.md)):**
  - Live `FS_FUSED_RUN` execution (`tb_pod_fusion_w2_w4`, `10/10` PASS bit-exact vs `RefHart`): `rd_slice_q` producer-consumer co-steering + `pod_lsq_bridge` joint cross-slice LSQ forwarding + `mosaic_tile_l0_pod_coh` (`4K+4K` SWMR ↔ `8K` `pa[6]`-interleaved 2-bank L0 + 1-cycle Flash-Invalidate, `4/4` `pod_tile_l0_coherency.sby` PASS incl. `mutant_no_snoop` KILLED) achieves **`1.877×`** (`1.64` IPC, `+15.5%` co-steer gain) on **`W2 Pod`** and **`1.595×`** (`2.34` IPC, `+54.0%` co-steer gain, `40` LSQ forwards, `39` dual-bank L0 hits) on **`W4 Pod`**.
  - Symmetric swappable `1+1`/`2+2` **`mosaic_chimera_pod_fe`** (`tb_chimera_pod_fe` PASS, `4/4` `chimera_pod_isolation.sby` PASS incl. `mutant_cross_bleed` KILLED): live bidirectional `S0↔S1` RV↔Wasm role swap across `FUSE→QUIESCE→SPLIT` without reset (`0` stalls, `0` corrupt, `2/2+2/2+1` OOB attacks trapped, `0` bytes leaked), plus `5/5` bit-exact Fused Wasm scaling (**`2.04×`** `W2 Pod` / **`1.72×`** `W4 Pod`).
- **Wave 16B & Chimera v2.5 Near-Native Hardware Wasm & Horizontal Evaluation (`mosaic_chimera_v25_fe` + `mosaic_chimera_uop_cache`, [`wave16b-wasm-hw-horizontal-comparison-verification.md`](../../results/reports/wave16b-wasm-hw-horizontal-comparison-verification.md)):**
  - Strictly `R01`- & `I09`-compliant `mosaic_chimera_v25_fe.sv` (`Peek-15->Emit-4` 4-way 1R1W Post-Fold Superblock Cache, 8-gate bijective XOR set hash, `p_cmp_br_fuse_c` compare+branch macro-op fusion, 8-window Call-Frame Stack, KVM `VMID`/`ASID`/`I10` + QEMU-TCG SMC/`Ztso` + Docker/OCI fail-closed 66b live `I08` bounds checks): `71/71` `tb_chimera_v25_features` PASS, `12/12` Chimera SBY formal PASS.
  - Identical frozen standard W3C `.wasm` binaries (`coremark_w3c.wasm` `sig=0xe9f5e7141fd78e3a`, `dhrystone_w3c.wasm` `sig=0x6b705f33111484ff`, 100% bit-exact vs Spike & Node.js V8): **`6.4530 CM/MHz` (`512-UOC`) / `6.1999 CM/MHz` (`256-UOC`) / `5.3395 CM/MHz` (`W2-Pod 128-UOC`)** and **`2.1737 DMIPS/MHz`** (`0.423` native µops/Wasm-op, **`11.15×–11.90×`** vs external `Millillion/wasmetal` `0.5785`/`0.1826`, **`70.6×–73.4×`** vs live `-O3` RV64 SW interp `0.0914`/`0.0296`).
  - Same-flow buffered 4-PDK synthesis & OpenROAD STA (`32/32` synth + `24/24` STA PASS, `0` undriven nets): standalone `mosaic_chimera_uop_cache` `17.4 kGE` @ `775.9 MHz` N45 / `238.6 MHz` 130nm (`12.3 KiB` SRAM); integrated `mosaic_chimera_v25_fe` (`256/512-UOC`) `228.2–233.6 kGE` N45 @ `284.6–287.4 MHz` / `367.1–375.7 kGE` IHP 130nm @ `61.1–71.9 MHz` (`33.0–45.0 KiB` SRAM, `15` GW5A BSRAM) -> **`30.5×–32.1×` (N45)** and **`35.1×–43.0×` (130nm)** higher real-time CoreMark than `wasmetal_core`.
- **Chimera v2 Hardware WebAssembly (`mosaic_chimera_v2_fe`, [`wave14c-fmax-closure-perbus-pnr-docs-verification.md`](../../results/reports/wave14c-fmax-closure-perbus-pnr-docs-verification.md) & [`wave15c-silicon-hardening-verification.md`](../../results/reports/wave15c-silicon-hardening-verification.md)):**
  - Digest-verified `tools/chimera/packs/wasm_core_v1.json` (`210` opcodes, `SHA-256` + `CRC32` integrity digest verified — not FIPS 186-5 asymmetric signing; strict `R01` zero hardcoded external opcodes).
  - Live Verilator `Vmosaic_chimera_v2_fe` (`289.9 MHz` N45 / `64.4 MHz` Sky130HD) verified across **`5/5` W3C `.wasm` benchmarks + `8/8` W3C narrow signed/unsigned load/store & `memory.size`/`memory.grow` short-function spec tests** (`12/12` standard `.wasm` modules bit-exact vs. live **Node.js `v26.13.1` V8 WebAssembly**), `2/2` pre-grow + `1/1` post-grow `192 KiB` OOB attacks trapped (`0` bytes leaked), and `4/4` `formal/chimera_v2_fe_wasm.sby` tasks PASS (incl. `mutant_bounds` KILLED). Analytical `W4OoOBackend` / SW-interpreter 4-way model: **`14.01×`** vs SW model / **`3.78×`** vs in-order model (`0.516` µops/Wasm-op, `92.1%–95.6%` `DµC` hit, `23–28` cycle cold start; full `mosaic_core` integration & compiled SW interpreter ELF baseline scheduled for Wave 16A).
- **No-FP64-Array `II=1` Pipelined VPU (`mosaic_vpu_pipe128`), Split Scalar FPU, 2-Stg Rename & Flash-Invalidate `1RW` Tile-L0 ([`wave15a-sky130-240mhz-vpu-nofp64-rename2-lsu3-verification.md`](../../results/reports/wave15a-sky130-240mhz-vpu-nofp64-rename2-lsu3-verification.md)):**
  - `mosaic_vpu_pipe128` (`VEC_FP64_MODE=1` `SPLIT_2PHASE` default / `0` `TRAP`): removes `2×`/`4×` independent FP64 arrays in favor of native `II=1` INT + `24×24` FP32/FP16/BF16 + Wasm `v128` plus 1 shared 53-bit split FP64 engine (`MODE=1`): **`L1 175.27 kGE @ 569.8 MHz` (`MODE=1`, `-47.5%` area) / `148.79 kGE @ 547.0 MHz` (`MODE=0`, `-55.5%`) N45** (`159.5 / 138.3 MHz` RT Sky130HD), and **`L2 307.46 kGE @ 509.7 MHz` (`MODE=1`, `-51.6%`) / `281.13 kGE @ 549.1 MHz` (`MODE=0`, `-55.7%`) N45** (`138.4 / 131.9 MHz` RT Sky130HD); `tb_vpu_pipe128` passes **`1,430/1,430`** (`L=1/2 × MODE=0/1`, `II=1.00`, `0` errors).
  - Scalar `mosaic_fpu` (11-stage 2-phase split `53×53`) closes **`742.9 MHz` N45 / `170.0 MHz` RT Sky130HD** (`432/432` `mosaic_fpu_zfh_bf16_tb` PASS) and integrated `W4+` `mosaic_fp_unit` (`FP_SLOTS=16`) closes **`645.2 MHz` N45 (`2.49×` W14C) / `145.5 MHz` RT Sky130HD**; 2-stage `mosaic_rename` (`W4` 8-lane) closes **`386.4 MHz` R2R N45 (`2.30×`) / `94.2 MHz` RT Sky130HD (`13/13` mutants KILLED)**; 4-bank `16 KiB` Context Flash-Invalidate `mosaic_tile_l0` reduces SRAM macros `20m → 8m` and lifts R2R Fmax to **`494.6 MHz` N45 (`+65.7%`) / `111.8 MHz` RT Sky130HD (`4/4` SBY k-ind PASS)**.
- **4-PDK Open-Silicon `25/25` 0-DRC & 0-Hold OpenROAD P&R Suite (incl. Full W1 RV64IM Core, [`pnr/README.md`](pnr/README.md)):**
  - **`25/25` 0-DRC & 0-Hold (`>= +0.164 ns` 130nm / `+0.061 ns` 45nm)** post-route OpenRCX SPEF macros (`28.13 MB <= 29 MB`, zero SDC cheating):
    - **`IHP SG13G2` (Primary 7M `1.20V`, `9/9`):** `w4_chimera_mpu_bus_macro` **`311.0 MHz`**, 3 per-bus variants **`325.8–329.7 MHz`**, `w4_ztso_snoop_banked` **`335.6 MHz`**, standalone bridges/ctrl **`375.1–485.2 MHz`**, and assembled full 5-stage RV64IM+Zicsr core + Wishbone B4 master **`w1_mosaic_mcu_wb_macro`** at **`217.4 MHz`** (`112.29 kGE`, `1.905 mm²`, `hold +0.184 ns`, `149.0 mW @250M`, `0` DRC).
    - **`IHP SG13CMOS5L` (Secondary 5M pure CMOS `M1–M4+TM1` `1.20V`, `6/6`):** Official `IHP-Open-PDK` 5-metal flow achieving **`316.9 MHz`** (`bus_macro`), **`335.6–343.6 MHz`** (3 per-bus variants), **`333.4 MHz`** (`ztso_banked`), and **`216.3 MHz`** on **`w1_mosaic_mcu_wb_macro`** (`111.08 kGE`, `2.173 mm²`, `hold +0.194 ns`, `139.0 mW @220M`, `0` DRC, strictly `0` `Metal5`/`TopMetal2`).
    - **`Nangate45` (45nm `1.10V`, `1/1`):** Full-core **`w1_mosaic_mcu_wb_macro`** at **`723.1 MHz`** (`98.18 kGE`, `0.183 mm²`, `hold +0.061 ns`, `88.0 mW @730M`, `0` DRC).
    - **`Sky130HD` (Backup Validation / Future Low-Power `1.80V`, `9/9`):** `8/8` archived Wave 15A `242.2–365.6 MHz` macros + **`104.7 MHz`** 1-pass sanity validation on **`w1_mosaic_mcu_wb_macro`** (`97.14 kGE`, `1.133 mm²`, `hold +0.271 ns`, `59.9 mW @100M`, `0` DRC); `tb_w1_mosaic_mcu_wb` passes **`119/119`** bit-exact vs `mosaic_bringup_core` (`161` stalled Wishbone B4 txns).
- **Sipeed Tang Mega 138K (`GW5AST-LV138FPG676A`) Bare-Metal FPGA SoC ([`fpga/tang_mega_138k/README.md`](fpga/tang_mega_138k/README.md)):**
  - Live `sim` on canonical `w4_chimera_mpu_wishbone_top` (`74,068` cyc, `405` bytes, `6/6` commands, `0` framing errs) and real `yosys synth_gowin -family gw5a` netlist closure of the compact **`mosaic_bringup_core` + full 4-wide Chimera v2 Wasm MMIO engine** (`64,025` LUT4 + `24,177` ALU = **`63.80%`**, `9,012` DFF = `6.52%`, `51` BSRAM = `15.00%`, `0` DSP, `14` IOs).
