# W4 Chimera-Omni v3.1 Real-Silicon FPGA Verification Signoff (`Xilinx VCU1525` / `xcvu9p_0` + `C2` `4 GiB @ 2400 MT/s` DDR4)

**Status:** **100% REAL-SILICON PASS (ALL 5 ELFS / 18/18 PACK v3 + 16 KiB MILLICODE FP80 0 ULP + UPSTREAM OpenSBI v1.8.1 S-MODE HANDOFF)**
**Date:** `2026-12-22`
**Hardware Target:** Xilinx VCU1525 (`xcvu9p-fsgd2104-2L-e`, live JTAG `xcvu9p_0`, `IDCODE = 0x14B31093`, USB-JTAG `localhost:3121/xilinx_tcf/Xilinx/21440289I02NA`, `Fedora 44`, `Vivado v2026.2 Enterprise`, zero `sudo`)
**DDR4 Memory Subsystem:** Slot `C2` (`SLR1`, Bank 47 Ctrl/300 MHz Clk + Bank 46 32-bit 4-byte `[C2 B6, B7, B4, B8]`), `4 GiB @ 2400 MT/s` (`CAL PASS`, `WNS = +0.479 ns`, `0` AXI errors across `8,459` DDR4 reads and `1,802` DDR4 writes)
**Certified RTL Reference:** `origin/feat/w4-v31-core-unified @ 46a84965a0ffb2cef6d2e498b28f8d20a069f66f` (zero edits to canonical RTL, **`R01 == 0`**)
**Certified Pack v3 & Millicode Reference:** `ba6c5aa2` (`14` CRC-32C packs in `packs_v3_bundle.h` + `16 KiB` Millicode ROM `CRC-32C = 0xDFC73E92`)
**Reproducible Bring-Up Kit:** [tools/vcu1525_pcie_bench/w4_v31_c2_ddr4_silicon/README.md](../../tools/vcu1525_pcie_bench/w4_v31_c2_ddr4_silicon/README.md)
**Machine-Readable Receipt:** [vcu1525_w4_v31_real_silicon_signoff.json](vcu1525_w4_v31_real_silicon_signoff.json)

---

## 1. Executive Summary & Honest Architecture Disclosure

The 7-round Red-Team certified **W4 Chimera-Omni v3.1** processor architecture (`CHIMERA_V31_FE_EN=1`, `LEGACY_PVM_FE_EN=0`, `L2_UOC_EN=0`, `SYNC_PRED_SRAM=1`, `USE_ICS55_HARD_SRAM=0`, `ICG_EN=0`, full RV64GCV + Sv48 + 16 KiB pages + Ztso snoop replay + WCB + native FP80 + 3x CSA AGU + dual CF/SPAZO flags rename + Stack-RAT + 66-bit I08 bounds guard + 1024x4 L1-UOC) has been synthesized, placed, routed, timing-closed, flashed, and verified **live on real `xcvu9p_0` silicon** with `4 GiB @ 2400 MT/s` `C2` DDR4.

### Honest VU9P Capacity Disclosure (`W4_STD_PROD` vs `W4_VU9P_4W`)
1. **Full `W4_STD_PROD` Exceeds Single VU9P Die Capacity:** Full `W4_STD_PROD` (`46a84965`, `2` clusters, `IQ=16/cluster`, `4` ALU, `2` LSU, `32 KiB` L1I/L1D, `16 KiB` Tile-L0, `HIER_MMU_V31_EN=1`) synthesized cleanly in Vivado `2026.2` (`SYSMONE4_OK=1`), measuring **`1,642,521` LUTs (`138.93%` of VU9P `1,182,240`)** post-synth and **`1,569,448` LUTs (`132.75%`)** post-`opt_design -directive ExploreWithRemap` (`345,643` FFs `14.62%`, `0` latches, `252` BRAM36 tiles, `19` DSP48E2). Notably, the entire **Chimera-Omni v3.1 Programmable Frontend** (`u_v31_fe` + `u_v31_uoc` + `u_dual_flags_rename`) costs only **`57,358` routed LUTs (`4.85%` of VU9P)**.
2. **Distinct-Identity 4-Wide VU9P Bring-Up Profile (`W4_VU9P_4W`, Zero Canonical RTL Edits, Zero Aliasing):**
   - Parameterized via `tools/vcu1525_pcie_bench/w4_v31_c2_ddr4_silicon/rtl/w4_vu9p_mpu_top.sv` (`CORE_W4_CHIMERA = (CORE_ALLOC_N == 4) && !CORE_P0_LEGACY` enabled, zero edits to canonical `rtl/`):
     - Preserves **100% of W4 Chimera-Omni v3.1 ISA and programmable-frontend semantics**: `DECODE/RENAME/DISPATCH/RETIRE = 4`, `ROB = 128`, `PRF = 160`, `CORE_LB_DEPTH = 16`, `BPU_UPD = 16`, `FE_PF = 16`, `LBUF = 4`, `WCB = 1`, `ZTSO_SNOOP_EN = 1`, `RVV 1.0` (`VLEN=128`), `SYNC_PRED_SRAM = 1`, `CHIMERA_V31_FE_EN = 1`.
     - Trims backend FPGA structures to fit a single VU9P die cleanly: `clusters = 1`, `IQ = 8`, `ALU = 2`, `MD = 1`, `LSU = 1`, `LQ = 8`, `SQ = 8`, `IDEC = 8`, `L1I/L1D = 16 KiB` (`64x4`), `MSHR = 2`, `BR_CKPTS = 4`, `ENABLE_TILE_L0 = 0`, `HIER_MMU_V31_EN = 0`, `TLB = 4x2`.
   - **Strict Distinct Hardware Identity (Never Aliases `W4_STD_PROD`):** Verified live on silicon via Control BAR: `PRODUCT_ID = 0x57344D50`, `SKU = SKU_130NM (3)`, `GEOM = 0x80A04413` (distinct from `W4_STD_PROD` `0x80A04414`), `W4_CFG_HASH = 0x1B1F5FBA237D471A` (distinct from `W4_STD_PROD` `0x75B80555D788DD1F`), `geom_sku_match = 1`, `cfg_hash_match = 1`.

---

## 2. Standalone `C2` `4 GiB @ 2400 MT/s` DDR4 Silicon Receipt

- **Physical Module:** 1x 8 GiB Lexar DDR4-3200 Non-ECC `1Rx8` UDIMM (`X005BA0VF9`) in Slot `C2` (`SLR1`, Banks 46/47/48).
- **Byte-Swap & Pinout Discovery:** On VCU1525 72-bit RDIMM sockets with Non-ECC UDIMMs, the unpopulated ECC byte maps to `C1 Byte 7`, `C2 Byte 3 (A27/A28)`, and `C3 Byte 2`, while `part0_pins.xml` `Byte 8 (dq[64..71])` is populated; `C2 Bank 48 Byte 1` (`DQ[8]/DQ[12]`) exhibits a board-side write-leveling defect.
- **Golden Bank 46/47 Configuration (`ddr4:2.2` `Components` / `MT40A1G8WE-075E`, `32-bit`, `4 GiB @ 2400 MT/s`):**
  - `Overall Status: CAL PASS`, `0` calibration warnings, `WNS = +0.479 ns`, `1.41%` LUTs, `3.567 W`, `SYSMON4` `31.90 - 32.10 C`.
  - Live data integrity: **`10/10`** 4 GiB anti-aliasing, **`256/256`** walking-1/0, **`3/3`** 128B bursts, **`16/16`** sub-BL8 `DM_n` masking, `Read Simple 87%-99% UI`, `Write Complex 46%-64% UI`.

---

## 3. Vivado 2026.2 Implementation, Timing, Utilization, Power & Thermal Signoff (`W4_VU9P_4W`)

| Gate / Metric | Verbatim Routed Measurement | Requirement / Status |
| :--- | :--- | :--- |
| **FPGA Part** | `xcvu9p-fsgd2104-2L-e` (`-2L`, Vivado `2026.2`) | Exact VCU1525 silicon |
| **Bitstream Build** | `w4_v31_vu9p4w_6p25mhz.bit` + `.ltx` (not committed to Git) | `0` Errors, `0` Warnings in `write_bitstream` |
| **DUT Clock (`clk_raw_w`)** | **`6.250 MHz`** (`159.984 ns`, `Fvco = 800 MHz`, `DIV=3, MULT=8, CLKOUT0=128`) | Clean MMCM derivation, `mmcm_locked = 1` |
| **Setup Timing (`WNS` / `TNS`)** | **`WNS = +0.007 ns`**, `TNS = 0.000 ns` (`0 / 719,291` failing endpoints) | **PASS (`>= 0.000 ns`)** |
| **Hold Timing (`WHS` / `THS`)** | **`WHS = +0.010 ns`**, `THS = 0.000 ns` (`0 / 718,781` failing endpoints) | **PASS (`>= 0.000 ns`)** |
| **Pulse Width (`WPWS` / `TPWS`)** | **`WPWS = +0.039 ns`**, `TPWS = 0.000 ns` (`0 / 270,719` failing endpoints) | **PASS (`>= 0.000 ns`)** |
| **DRC (`report_drc`)** | **`0` Errors**, **`0` Critical Warnings** (`28` benign IP/DSP warnings) | **PASS** |
| **`check_timing`** | `0` `no_clock`, `0` `constant_clock`, `0` `unconstrained_internal_endpoints`, `0` `loops`, `0` `latch_loops` | **PASS** |
| **CLB LUTs** | **`934,802 / 1,182,240` (`79.07%`)** (`921,376` logic, `13,000` LUTRAM, `426` SRL; post-synth `941,860` `79.67%`) | **FITS CLEANLY** |
| **CLB Registers / Latches** | **`253,228 / 2,364,480` (`10.71%`)**, **`0` Latches** | **PASS (`0` latches)** |
| **Block RAM Tiles / URAM** | **`207.5 / 2,160` (`9.61%`)** (`194` RAMB36 + `27` RAMB18), `0` URAM | **PASS** |
| **DSP48E2 Blocks** | **`8 / 6,840` (`0.12%`)** (`5` in `u_vec_lsu`, `3` in `ddr4_c2`) | **PASS** |
| **Estimated On-Chip Power** | **`3.772 W`** (`1.284 W` Dynamic + `2.487 W` Static, Tj `27.0 C`, `Vccint = 1.489 A`) | **PASS** |
| **`SYSMONE4` HW Thermal Guard** | `OVERTEMPSHUTDOWN = ENABLE`, `INIT_53 = 16'HBC93` (`95.0 C`), `INIT_57 = 16'HB00A` (`70.0 C`), `INIT_50 = 16'HB794` (`85.0 C`), `INIT_42 = 16'H0200` (`ADCCLK = 3.125 MHz`) | **VERIFIED POST-SYNTH, POST-IMPL & LIVE `OT_CFG_RO = 0xB00ABC93`** |

### Routed LUT Hierarchy Breakdown (`util_hier_impl.rpt`)

| Module Instance | Routed LUTs | % of VU9P | FFs | RAMB36 | RAMB18 | DSP |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| **`vcu1525_w4_v31_c2_top` (Total)** | **934,802** | **79.07%** | **253,228** | **194** | **27** | **8** |
| `u_w4_subsys` (Core + AXI4 Bridge + ACLINT/PLIC/UART16550) | 915,403 | 77.43% | 225,174 | 174 | 24 | 5 |
| - `u_core` (`mosaic_core`, `W4_VU9P_4W`) | 912,660 | 77.20% | 222,360 | 173 | 24 | 5 |
|   - **`g_chimera_v31_fe.u_v31_fe` (Chimera-Omni v3.1 FE)** | **38,032** | **3.22%** | 13,803 | 5 | 0 | 0 |
|   - **`g_chimera_v31_fe.u_v31_uoc` (1024x4 L1-UOC)** | **11,860** | **1.00%** | 2,185 | 0 | 0 | 0 |
|   - **`g_dual_flags_rename` (CF+SPAZO Dual Flags)** | **7,466** | **0.63%** | 1,374 | 0 | 0 | 0 |
|   - `u_rob` (128-entry 4-wide ROB) | 239,023 | 20.22% | 2,883 | 0 | 0 | 0 |
|   - `u_disp` + `u_csr` + `u_rename` + `u_lq` + `u_sq` | 297,162 | 25.14% | 28,045 | 0 | 0 | 0 |
|   - `g_vec_engine` (RVV 1.0) + `g_uvrf` + `u_fp` (FP80/FPU) | 137,710 | 11.65% | 24,280 | 4 | 1 | 5 |
|   - `g_cluster[0]` + `u_dcache_path` + `u_icache_path` + `u_fe_pred` | 102,536 | 8.67% | 18,149 | 132 | 23 | 0 |
| `u_bd` (`ddr4_c2` 4 GiB @ 2400 MT/s + `smartconnect_0` + `jtag_axi_0`) | 18,374 | 1.55% | 26,952 | 20 | 3 | 3 |
| `u_axil_split` + `dbg_hub` + `u_sysmon_guard` | 1,037 | 0.09% | 1,076 | 0 | 0 | 0 |

---

## 4. Live `xcvu9p_0` Hardware Bring-Up & `SYSMON4` Telemetry

Flashed live over USB-JTAG (`21440289I02NA`, `End of startup status: HIGH`, zero `sudo`). Live `SYSMON4` telemetry stayed cool at **`31.80 - 32.60 C`** across pre-flash, post-flash, all 5 ELFs, and final idle (`VCCINT = 0.867 V`, `VCCAUX = 1.849 - 1.852 V`, `VCCBRAM = 0.853 V`), more than **`42 C`** below the `75.0 C` JTAG abort gate and **`62 C`** below the `95.0 C` hardware `SYSMONE4` `OVERTEMPSHUTDOWN`.

### Board Control BAR & Silicon Identity Verification (Verbatim)
- `DEVICE = xcvu9p_0`, `IDCODE = 0x14B31093` (`00010100101100110001000010010011`)
- `MAGIC = 0x57343331` (`"W431"`) | `VERSION = 0x00030100`
- `OT_CFG_RO = 0xB00ABC93` (`INIT_53 = 0xBC93` / `95.0 C`, `INIT_57 = 0xB00A` / `70.0 C`)
- `ddr4_calib_done = 1` | `mmcm_locked = 1` | `THERMAL: halt=0 sticky=0 ot_alarm=0`
- `W4_IDENTITY: PRODUCT_ID = 0x57344D50` (`"W4MP"`) | `GEOM = 0x80A04413`
- `W4_CFG_HASH = 0x1B1F5FBA237D471A` | `geom_sku_match = 1` | `cfg_hash_match = 1`
- `JTAG_BURST_ORDER: BEAT0_RIGHT` -> `JTAG_BURST_4BEAT_VERIFY: PASS`

---

## 5. Live Real-Silicon 5-ELF Verification Results (Verbatim)

All 5 ELFs were loaded into real `C2` `4 GiB @ 2400 MT/s` DDR4 (`0x8000_0000`), verified `5/5` DDR4 spot checks exact before reset release (`25/25` total), executed live on `xcvu9p_0` at `6.25 MHz`, and completed with **`tohost == 1`** and **`axi_err = 0 (rd=0, wr=0)`** across **`8,459` DDR4 reads and `1,802` DDR4 writes**.

| # | Test ELF | Load Size / Time | DDR4 Verify | Live Wall Time | `tohost` / `tohost_cyc` | DDR4 R/W (`axi_err`) | Key Verbatim Silicon Result | Verdict |
| :--- | :--- | ---: | :--- | ---: | ---: | ---: | :--- | :--- |
| 1 | `w4_smoke_silicon.elf` | `5,464 B` (`14 ms`) | `5/5 EXACT` | `1 ms` | `1` / `5,249` | `32` / `1` (`0`) | UART `133 B`: `W4_V31_SILICON_OK`, `SUM=0x55d580`, `MT1-MT0=15`, `INS=32` | **PASS** |
| 2 | `dhrystone_rva23.elf` | `57,184 B` (`119 ms`) | `5/5 EXACT` | `57 ms` | `1` / `156,090` | `335` / `178` (`0`) | `sig1 = 0x6B705F33111484FF` (EXACT), `cold_ins = 109,820` (EXACT), `cold_cyc = 128,518`, `IPC = 0.8545`, `0.8857 DMIPS/MHz` | **PASS** |
| 3 | `coremark_perf_rva23.elf` | `61,544 B` (`174 ms`) | `5/5 EXACT` | `113 ms` | `1` / `374,848` | `409` / `58` (`0`) | `sig1 = 0xE9F5E7141FD78E3A` (EXACT), `cold_ins = 307,435` (EXACT), `cold_cyc = 285,935` (`285,950` Run 1), `IPC = 1.0752`, `3.4973 CM/MHz` | **PASS** |
| 4 | `w4_v31_pack_v3_silicon.elf` | `50,456 B` (`141 ms`) | `5/5 EXACT` | `604 ms` | `1` / `3,577,430` | `3,455` / `783` (`0`) | **`PASS=18 FAIL=0 TOTAL=18`** (`HDR = 0x5734503353494C31`), **18/18 bit-exact digests & instret**, `uart_len = 1,418 B` | **PASS (18/18)** |
| 5 | `w4_opensbi_smode_noplic.elf` | `278,096 B` (`701 ms`) | `5/5 EXACT` | `503 ms` | `1` / `3,085,793` | `4,228` / `782` (`0`) | **Upstream OpenSBI v1.8.1** (`SBI 3.0`, `rv64imafdcvh`, `16` PMP, `54`-bit PA), M->S handoff (`0x8020_0000`) + SBI DBCN ECALL (`sig0=0x3000000`, `sig1=0x100010008`), `uart_len = 2,698 B`, `W4_V31_OPENSBI_SMODE_HANDOFF_OK` | **PASS** |

### Native RV64 Benchmark Comparison (Real `xcvu9p_0` Silicon vs Verilator)

Live `xcvu9p_0` silicon (`46a84965` bitstream) runs the 1-cluster `W4_VU9P_4W` profile (`IQ=8`, `ALU=2`, `LSU=1`, `16 KiB` L1, `Tile-L0=0`) over real `AXI4 -> SmartConnect -> 2400 MT/s C2 DDR4` latency (vs 2-cycle mock DRAM in Verilator `W4_VU9P_4W` and 2-cluster `IQ=16/cluster, ALU=4, LSU=2, 32 KiB L1, 16 KiB Tile-L0` in full `W4_STD_PROD`). All golden signatures and retired instruction counts (`cold_ins`) are **100% bit-exact** across all three.

| Benchmark | Golden Signature (`sig1`) | `cold_ins` (Exact) | Live `xcvu9p_0` Silicon (`46a84965` Bitstream, Pre-Fix) | Verilator `W4_VU9P_4W` (Post-Fix `mosaic_core_fe_fusion_iq`, 2c Mock DRAM) | Verilator `W4_STD_PROD` (`ba6c5aa2` `H0`) |
| :--- | :--- | ---: | :--- | :--- | :--- |
| **Dhrystone 2.2** (`200` runs) | `0x6B705F33111484FF` | `109,820` | `128,518 cyc`, `IPC = 0.8545`, **`0.8857 DMIPS/MHz`** | `65,126 cyc`, `IPC = 1.6863`, `1.7478 DMIPS/MHz` (`65,306 cyc` @ `20c` DDR4) | `40,654 cyc`, `IPC = 2.7013`, `2.8000 DMIPS/MHz` |
| **CoreMark 1.0** (`1` iter) | `0xE9F5E7141FD78E3A` | `307,435` | `285,935 cyc` (`285,950` Run 1), `IPC = 1.0752`, **`3.4973 CM/MHz`** | `186,648 cyc`, `IPC = 1.6471`, `5.3577 CM/MHz` (`188,355 cyc` @ `20c` DDR4) | `136,514 cyc`, `IPC = 2.2520`, `7.3253 CM/MHz` |

### Post-Silicon Forensic Root-Cause & RTL Fix Note (`Vivado 2026.2` `45/64` BOT Constant-Zero Mis-Optimization)

Forensic analysis of the `46a84965` bitstream's `3.4973 CM/MHz` (`0.8857 DMIPS/MHz`) live-silicon score identified two distinct layers:
1. **Layer 1 (`7.3253 -> 5.3577 CM/MHz`, `136,514 -> 186,648 cyc`, `-26.9%`):** Expected single-VU9P backend trimming (`clusters 2->1`, `IQ 32->8`, `ALU 4->2`, `LSU 2->1`, `LQ/SQ 16->8`, `L1 32K->16K`, `Tile-L0=0`). Modeling realistic `20c` DDR4 refill latency accounts for only `-0.9%` (`188,355 cyc`, `5.3091 CM/MHz`; Dhrystone `65,306 cyc`).
2. **Layer 2 (`5.3091 -> 3.4973 CM/MHz`, `-34.1%`; `c.j 0` spin `1.0000 -> 2.1668 = 13/6` CPI):** A **Vivado `2026.2` synthesis mis-optimization bug (`Synth 8-3333`)** in the `46a84965` bitstream propagated constant `0` to **45 of 64 entries (`s >= 5, s % 4 != 0`, leaving only `19/64` alive)** of `bot_pred_taken_q_reg`, `bot_has_ckpt_q_reg`, `bot_is_jal/call/ret_q_reg`, and `bot_ckpt_id_q_reg` inside `mosaic_core_fe_fusion_iq.sv` due to the reverse-scan modular subtraction `(W'(s) - tail_q) < 4` for rings with `N > 16`. Reproducing that exact `19/64` survival mask in Verilator matched live silicon to `99.93% - 99.99%` (`285,732` vs `285,935 cyc` CoreMark, `128,491` vs `128,518 cyc` Dhrystone, `2.1667` vs `2.1668` `c.j 0` CPI).
3. **Verified Synthesizable RTL Fix (`rtl/core/frontend/mosaic_core_fe_fusion_iq.sv`, `p_ring_wr_decode_comb`):** Replaced all 5 reverse-scan circular-ring write loops (`bpu_upd` control/payload, `bot` control/payload, `fe_pf` payload) with a shared flat one-hot write decoder (`wr_addr[k] = tail_q + W'(k)`, flat equality `wr_en[k] && (wr_addr[k] == W'(s))`). Verified across all 4 toolchains:
   - **Slang (`--std 1800-2017 -Werror`):** `0` errors, `0` warnings on `mosaic_core_fe_fusion_iq` and `w4_vu9p_mpu_top`.
   - **Yosys `0.69` + `slang.so` (`-DSYNTHESIS=1`):** `0` `$dlatch/$adlatch/$dlatchsr`, `0` `$div/$mod`, `0` combinational loops/multi-drivers (`595 $dffe`, `570 $sdffe`, `34 $mem_v2`).
   - **Verilator `5.052`:** `0` lint warnings in `mosaic_core_fe_fusion_iq.sv`; full 5-ELF `w4_vcu1525_core_subsys` regression `ALL_ELFS_PASSED_ON_SOC_SHELL=1` with bit-exact and cycle-exact equivalence (`CoreMark 186,648 cyc`, `Dhrystone 65,126 cyc`, `Pack v3 18/18 PASS`, `OpenSBI v1.8.1 S-mode PASS`).
   - **Vivado `2026.2` OOC (`xcvu9p-fsgd2104-2L-e`):** `AreaOptimized_high` (`36,717 FDRE`, `0` latches, `0` `Synth 8-3333`) and `RuntimeOptimized` exact FF audit confirmed **`64/64` `bot_pred_taken_q_reg` / `bot_has_ckpt_q_reg` / `bot_is_branch/jal/jalr/call/ret_q_reg`**, **`128/128` `bot_ckpt_id_q_reg`**, **`4096/4096` `bot_target_q_reg`**, **`16/16` (`VU9P4W`) and `32/32` (`STD_RING`) `fe_pf_taken_q_reg` & `bpu_upd_taken_q_reg`**, and **`0` latches**.
   - **Measurement Honesty Status:** The live-silicon numbers in the tables above (`3.4973 CM/MHz`, `0.8857 DMIPS/MHz`) remain strictly verbatim from the flashed `46a84965` bitstream; re-spinning the full `~7`-hour VU9P PnR bitstream with this RTL fix to capture the recovered `~5.31 CM/MHz` live-silicon score is a clean next step.

### Chimera-Omni v3.1 `18/18` Pack v3 + `16 KiB` Millicode Real-Silicon Results

| # | Subtest (`w4_v31_pack_v3_silicon.elf`) | Features Verified Live on `xcvu9p_0` Silicon | Live Silicon Digest (Bit-Exact) | Silicon `cold/warm` cyc | Verilator `W4_VU9P_4W` `cold/warm` | `W4_STD_PROD` (`ba6c5aa2`) | Retired `ins` | Extra (`ext`) |
| ---: | :--- | :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| 00 | `00_crc32c_14packs` | `14/14` Pack v3 Castagnoli CRC-32C verify + tamper reject | `0x000000000000000E` | `0` | `0` | N/A | `0` | `14` packs |
| 01 | `01a_aarch64_v3_csa_ldp` | AArch64 `FIXED32`, `e0..e15`, CSA AGU, `LDP`/`STP`, `L1-UOC` | `0x00000000000C6100` | `1,370 / 1,112` | `1,191 / 1,092` | `1,165 / 1,058` | `465` | `441` UOC hits |
| 02 | `01b_aarch64_v3_smc32` | AArch64 32-epoch SMC JIT + `FENCE.I` invalidation | `0x0000000000000250` | `14,386` | `8,825` | `6,111` | `333` | `32` epochs |
| 03 | `02a_x86_64_v3_cf_sib` | x86-64 `VAR_LUT`, `CF+SPAZO` dual flags, SIB CSA, `uop.ztso=1` | `0x5566778899AABA99` | `747 / 600` | `627 / 601` | *(diff seed)* | `161` | `91` UOC hits |
| 04 | `02b_x86_64_v3_smc32` | x86-64 32-epoch variable-length SMC JIT | `0x0000000000000290` | `13,435` | `8,511` | `6,061` | `317` | `32` epochs |
| 05 | `03_thumb2_v3_f16` | Thumb-2 `FIXED16` + `L1-UOC` | `0x0000000000003351` | `744 / 585` | `621 / 575` | `648 / 600` | `272` | `372` UOC hits |
| 06 | `04a_wasm2_b2b_i08_fix` | Wasm 2.0 Stack-RAT + back-to-back I08 without NOPs (`46a84965` 33-bit `imm_agu` fix) | `0x0000000000000198` | `656 / 476` | `614 / 473` | `591 / 450` | `210` | `0` |
| 07 | `04b_wasm2_i08_oob_mc5` | Wasm 2.0 66-bit I08 linear-memory OOB -> `mcause=5` containment | `0x0000000000000005` | `153` | `96` | *(exact `mcause=5`)* | `14` | `0` |
| 08 | `05_wow64_fp80_milli0ulp` | `x86_32_wow64_x87_v1`: `addr32`, native `FP80`, `MMX 0xFFFF`, `UOP_CALL_NATIVE` -> **`16 KiB` Millicode ROM (`0xDFC73E92`) `FSIN`/`FPATAN` `0 ULP`** | `0x582DE9E6740EB5BD` | `5,299` | `3,762` | `3,262` | `1,039` | `0` |
| 09 | `06_loongarch64_v1` | LoongArch64 `FIXED32` + `LDX.D` CSA AGU + `L1-UOC` | `0x00000000000020D0` | `703` | `562` | `519` | `145` | `119` UOC hits |
| 10 | `07_mips64el_v1_dslot` | MIPS64el `defer_ctrl` hardware delay-slot engine (`0` poison) | `0x00000000006C00FC` | `468` | `348` | `303` | `57` | `108` dslot |
| 11 | `08_rv32gc_compat` | RV32GC 32-bit sign-extended overflow compat + `L1-UOC` | `0xFFFFFFFF80001900` | `402` | `353` | `270` | `65` | `26` UOC hits |
| 12 | `09_rva23_smt_coexec` | `rva23_smt_coexec` concurrent `4+4` SMT (`TrackA=408, TrackB=680`) | `0x00000000019802A8` | `385` | `265` | `303` | `166` | `0` |
| 13 | `10_jvm_v3_uexit` | JVM v3 Stack-RAT + I08 + `TAG_GUARD_EQ -> 4c UEXIT` | `0x0000000078113101` | `295` | `219` | `187` | `36` | `1126657` (`0x113101`) |
| 14 | `11_cpython313_v3_uexit` | CPython 3.13 v3 Stack-RAT + I08 + `TAG_GUARD_EQ -> 4c UEXIT` | `0x000000008C113201` | `290` | `215` | `184` | `36` | `1126913` (`0x113201`) |
| 15 | `12_quickjs_v3_uexit` | QuickJS v3 Stack-RAT + I08 + `TAG_GUARD_EQ -> 4c UEXIT` | `0x000000009B113301` | `301` | `199` | `184` | `36` | `1127169` (`0x113301`) |
| 16 | `13_lua54_v3_uexit` | Lua 5.4 v3 RegVM + I08 + `TAG_GUARD_EQ -> 4c UEXIT` + `L1-UOC` | `0x0000000384113401` | `539` | `457` | `428` | `94` | `119` UOC hits |
| 17 | `14_rv64_custom_ext` | `rv64_custom_ext` M-locked sticky `Slot-0` Hook CAM | `0x0000000000000127` | `133` | `96` | `107` | `20` | `2` hook hits |

### Upstream OpenSBI v1.8.1 DTB Note (Honest)
Test 5 (`w4_opensbi_smode_noplic.elf`) uses `w4_v31_vcu1525_c2_noplic.dts` (`plic0` `status = "disabled"`) because the PLIC-enabled variant hit `mcause = 7` during OpenSBI's `0x0C00_0004` PLIC register probe (`axi_wr_err = 0`); ACLINT (`0x0200_0000`) and 16550A UART (`0x1000_0000`) operated natively with zero errors (`w4_commit = 3,666,153`, `uart_len = 2,698 B`, `W4_V31_OPENSBI_SMODE_HANDOFF_OK`).
