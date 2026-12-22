# W4 Chimera-Omni v3.1 Real-Silicon Bring-Up Kit (`Xilinx VCU1525` / `xcvu9p` + `C2` `4 GiB @ 2400 MT/s` DDR4)

This directory contains the reproducible, text-only RTL wrappers, Vivado `2026.2` synthesis/implementation/JTAG-AXI scripts, golden `C2` DDR4 constraints, and bare-metal/OpenSBI firmware sources used to verify **W4 Chimera-Omni v3.1** live on **Xilinx VCU1525 (`xcvu9p-fsgd2104-2L-e`, JTAG `xcvu9p_0`, `IDCODE = 0x14B31093`)** silicon.

See [results/signoff/vcu1525_w4_v31_real_silicon_signoff.md](../../../results/signoff/vcu1525_w4_v31_real_silicon_signoff.md) and [results/signoff/vcu1525_w4_v31_real_silicon_signoff.json](../../../results/signoff/vcu1525_w4_v31_real_silicon_signoff.json) for full verbatim post-route and live-silicon signoff receipts.

---

## 1. Directory Layout (Text-Only, Zero Binary Artifacts)

```text
w4_v31_c2_ddr4_silicon/
├── README.md                          # This guide
├── c2_ddr4_kit/                       # Standalone golden C2 4 GiB @ 2400 MT/s DDR4 calibration kit
│   ├── build_c2_32b_2400.tcl          # Vivado 2026.2 BD + SYSMONE4 build script
│   ├── flash_c2_32b_2400_verify.tcl   # JTAG flash + 4 GiB anti-aliasing / walking / burst / DM verifier
│   ├── vcu1525_c2_32b_2400_top.sv     # Standalone C2 DDR4 + JTAG-AXI + SYSMONE4 top wrapper
│   └── vcu1525_c2_32b_2400.xdc        # Verified C2 Bank 46/47 pinout + OVERTEMPSHUTDOWN Enable
├── rtl/                               # W4_VU9P_4W bring-up wrappers (zero edits to canonical rtl/)
│   ├── vcu1525_w4_v31_c2_top.sv       # Top-level VCU1525 shell (BUFGCE pair + SYSMONE4 + W4 SoC + BD)
│   ├── w4_vcu1525_soc_shell.sv        # AXI4 fabric, ACLINT, PLIC, UART16550A, Control BAR & quiesce reset
│   └── w4_vu9p_mpu_top.sv             # Distinct-identity 4-wide VU9P wrapper (W4_VU9P_4W)
├── profile_W4_VU9P_4W/                # Distinct W4_VU9P_4W hardware identity & generated config headers
│   ├── sku_identity.json              # GEOM=0x80A04413, W4_CFG_HASH=0x1B1F5FBA237D471A
│   ├── mosaic_cfg_pkg.svh             # 4 GiB cacheable C2 DDR4 window (0x8000_0000..0x1_7FFF_FFFF)
│   ├── mosaic_csr_pkg.svh
│   └── mosaic_id_pkg.svh
├── xdc/
│   └── vcu1525_w4_v31_c2.xdc          # C2 DDR4 pinout + OVERTEMPSHUTDOWN + ASYNC_REG constraints
├── vivado/
│   ├── build_vcu1525_w4_v31_vu9p4w.tcl# Vivado 2026.2 synth script using canonical rtl/w4_v31_core.f
│   ├── impl_vu9p4w_6p25mhz.tcl        # Vivado 2026.2 PnR -> bitstream @ 6.25 MHz (fail-closed gates)
│   └── run_vcu1525_silicon_tests.tcl  # Live USB-JTAG + SYSMON4 <= 75.0 C 5-ELF silicon runner
└── fw/                                # Bare-metal & OpenSBI silicon firmware sources + JTAG chunk tool
    ├── gen_jtag_elf_data.py           # ELF64 -> 4 KiB-safe JTAG-AXI burst Tcl generator
    ├── w4_silicon.ld                  # Bare-metal 0x8000_0000 linker script
    ├── w4_silicon_start.S             # M-mode startup + U-mode guest trampoline
    ├── w4_smoke_silicon.c             # Test 1 smoke firmware
    ├── w4_v31_pack_v3_silicon.c       # Test 4 18-subtest Pack v3 + 16 KiB Millicode suite
    ├── w4_opensbi.ld                  # Test 5 OpenSBI + DTB + S-mode payload linker script
    ├── w4_opensbi_tramp.S             # Test 5 boot trampoline + S-mode SBI v3.0 Base/DBCN payload
    ├── w4_opensbi_blobs_noplic.S      # Parameterized .incbin wrapper for OpenSBI + DTB binaries
    └── w4_v31_vcu1525_c2_noplic.dts   # Verified OpenSBI v1.8.1 DTS for C2 4 GiB DDR4
```

---

## 2. Silicon-Proven VCU1525 Non-ECC `1Rx8` UDIMM Byte-Swap Law & Golden `C2` DDR4

When populating a VCU1525 72-bit RDIMM socket with a 64-bit Non-ECC `1Rx8` UDIMM (verified with 1x 8 GiB Lexar DDR4-3200 Non-ECC `1Rx8` UDIMM `X005BA0VF9` in **Slot `C2`**, `SLR1`, Banks 46/47/48):

1. **PCB Byte-Lane Swapping:** The unpopulated ECC byte (`CB[0..7]`) on a 64-bit Non-ECC UDIMM maps to `C1 Byte 7`, `C2 Byte 3 (A27/A28)`, and `C3 Byte 2`. Meanwhile, `part0_pins.xml` `Byte 8 (dq[64..71])` is a real populated data byte.
2. **Board-Side `C2 Bank 48 Byte 1` Defect:** `C2 Bank 48 Byte 1` (`DQ[8]/DQ[12]`) exhibits a deterministic board-side write-leveling defect on this card.
3. **Golden Verified `C2` Profile (`4 GiB @ 2400 MT/s`, `CAL PASS`, `0` warnings, `WNS = +0.479 ns`):**
   - **Banks:** Bank 47 (`Ctrl + 300 MHz diff clk F32/E32`) + Bank 46 (4 healthy populated `x8` bytes `[C2 B6, B7, B4, B8]` + `reset_n = D36`).
   - **IP Parameters (`ddr4:2.2`):** `MemoryType = Components`, `MemoryPart = MT40A1G8WE-075E`, `DataWidth = 32` (`AxiAddressWidth = 32` = exact `4 GiB`), `AxiDataWidth = 256`, `TimePeriod = 833 ps` (`2400 MT/s`), `InputClockPeriod = 3332 ps` (`300 MHz`), `CL = 17`, `CWL = 12`, `DataMask = DM_NO_DBI`.
   - **Live Silicon Calibration & Data Proof:** `10/10` 4 GiB anti-aliasing, `256/256` walking-1/0, `3/3` 128B AXI4 bursts, `16/16` sub-BL8 `DM_n` masking, `Read Simple 87%-99% UI`, `Write Complex 46%-64% UI`, `1.41%` LUTs, `3.567 W`, `31.90 - 32.10 C`.

---

## 3. Honest Capacity Disclosure (`W4_STD_PROD` vs `W4_VU9P_4W`)

- **Full `W4_STD_PROD` (`2` clusters, `IQ=16/cluster`, `4` ALU, `2` LSU, `32 KiB` L1I/L1D, `16 KiB` Tile-L0, `HIER_MMU_V31_EN=1`):** Synthesizes cleanly in Vivado `2026.2`, measuring **`1,642,521` LUTs (`138.93%`)** post-synth and **`1,569,448` LUTs (`132.75%`)** post-`opt_design -directive ExploreWithRemap`, exceeding a single VU9P die (`1,182,240` LUTs).
- **Distinct-Identity 4-Wide VU9P Profile (`W4_VU9P_4W`, Zero Canonical RTL Edits):** Implemented via `rtl/w4_vu9p_mpu_top.sv` (`USE_F2_BRINGUP=1`, `SKU=SKU_130NM`):
  - **Preserves 100% of W4 Chimera-Omni v3.1 ISA & Programmable-Frontend semantics:** `W = 4/4/4`, `ROB = 128`, `PRF = 160`, `CHIMERA_V31_FE_EN = 1`, `LEGACY_PVM_FE_EN = 0`, `L2_UOC_EN = 0`, `1024x4` L1-UOC, `3x` CSA AGU, dual `CF+SPAZO` flags, Stack-RAT, 66-bit `I08`, native `FP80`, `UVRF`, `RVV 1.0` (`VLEN=128`), `ZTSO_SNOOP_EN = 1`, `WCB = 1`, `SYNC_PRED_SRAM = 1`.
  - **Trims backend FPGA structures to fit single VU9P cleanly:** `clusters = 1`, `IQ = 8`, `ALU = 2`, `MD = 1`, `LSU = 1`, `LQ = 8`, `SQ = 8`, `IDEC = 8`, `L1I/L1D = 16 KiB (64x4)`, `MSHR = 2`, `BR_CKPTS = 4`, `ENABLE_TILE_L0 = 0`, `HIER_MMU_V31_EN = 0`, `TLB = 4x2`.
  - **Never Aliases `W4_STD_PROD`:** Distinct hardware identity verified live on silicon (`PRODUCT_ID = 0x57344D50`, `GEOM = 0x80A04413` vs `W4_STD_PROD` `0x80A04414`, `W4_CFG_HASH = 0x1B1F5FBA237D471A` vs `0x75B80555D788DD1F`, `geom_sku_match = 1`, `cfg_hash_match = 1`).
  - **Routed Footprint:** `934,802 / 1,182,240` CLB LUTs (`79.07%`; Chimera-Omni v3.1 FE = `57,358` LUTs / `4.85%`), `253,228` FFs (`10.71%`, `0` latches), `207.5` BRAM36 (`9.61%`), `8` DSP48E2, `3.772 W`, `WNS = +0.007 ns` @ `6.25 MHz`.
  - **Post-Silicon Vivado `2026.2` Ring-Write Fix (`mosaic_core_fe_fusion_iq.sv`):** Forensic analysis of the `46a84965` bitstream (`3.4973 CM/MHz`, `0.8857 DMIPS/MHz`) revealed a Vivado `2026.2` `Synth 8-3333` mis-optimization that tied `45/64` `bot_*` registers to `0` on reverse-scan modular subtraction `(W'(s) - tail_q) < 4` for `N > 16`. `rtl/core/frontend/mosaic_core_fe_fusion_iq.sv` now uses flat one-hot write decode (`p_ring_wr_decode_comb`), verified across Slang `-Werror`, Yosys ASIC (`0` latches / `0` div/mod), Verilator 5-ELF (`186,648` CoreMark cyc / `5.3577 CM/MHz`), and Vivado `2026.2` OOC (`64/64` BOT & `32/32` PF/BPU FFs alive, `0` latches). Rebuilding the full PnR bitstream from this branch will pick up the fix automatically (the archived live-silicon numbers remain strictly from the `46a84965` bitstream).

---

## 4. Mandatory `SYSMONE4` Three-Layer Thermal Protection

Every bitstream emitted by `c2_ddr4_kit/build_c2_32b_2400.tcl`, `vivado/build_vcu1525_w4_v31_vu9p4w.tcl`, and `vivado/impl_vu9p4w_6p25mhz.tcl` enforces fail-closed checks on:

1. **Hardware Automatic Silicon Shutdown (`OT <= 95.0 C`):** UltraScale+ `SYSMONE4` `INIT_53 = 16'hBC93` (`95.0 C`), `INIT_57 = 16'hB00A` (`70.0 C`), `INIT_42 = 16'h0200` (`ADCCLK = 3.125 MHz` @ `6.25 MHz`), and `BITSTREAM.CONFIG.OVERTEMPSHUTDOWN = Enable`.
2. **Hardware Soft Thermal Guard (`>= 85.0 C`):** `INIT_50 = 16'hB794` (`85.0 C`) gates the DUT `BUFGCE` clock (`u_bufgce_dut`), asserts DUT reset, and latches sticky thermal trip status in `u200_sysmon_guard` (`sw/chimera_stack/u200_ddr4_bringup/u200_sysmon_guard.sv`).
3. **Live Host JTAG Watchdog (`<= 75.0 C`):** `flash_c2_32b_2400_verify.tcl` and `run_vcu1525_silicon_tests.tcl` abort immediately if live `SYSMON4` die temperature exceeds `MAX_SAFE_TEMP_C` (`75.0 C`).

---

## 5. Reproducible Build, Flash & Live Silicon Commands

All scripts derive `REPO_ROOT` from their own path and accept `REPO_ROOT`, `BUILD_DIR`, `BIT_FILE`, `LTX_FILE`, `ELF_DIR`, and `HW_SERVER_URL` environment overrides (no hardcoded user paths, no `sudo` required):

```bash
# Source Vivado 2026.2 Enterprise environment (license supporting xcvu9p-fsgd2104-2L-e)
source /opt/AMD/2026.2/Vivado/settings64.sh

# 1. Optional standalone C2 4 GiB @ 2400 MT/s DDR4 bring-up & verification
vivado -mode batch -nojournal -source tools/vcu1525_pcie_bench/w4_v31_c2_ddr4_silicon/c2_ddr4_kit/build_c2_32b_2400.tcl
vivado -mode batch -nojournal -source tools/vcu1525_pcie_bench/w4_v31_c2_ddr4_silicon/c2_ddr4_kit/flash_c2_32b_2400_verify.tcl

# 2. Synthesize W4_VU9P_4W + C2 DDR4 + SYSMONE4 from canonical rtl/w4_v31_core.f
vivado -mode batch -nojournal -source tools/vcu1525_pcie_bench/w4_v31_c2_ddr4_silicon/vivado/build_vcu1525_w4_v31_vu9p4w.tcl

# 3. Optimize, place, route, timing-close & write bitstream @ 6.25 MHz
#    (Run opt_design -> post_opt.dcp or set OPT_DCP=$BUILD_DIR/backup_post_synth.dcp)
vivado -mode batch -nojournal -source tools/vcu1525_pcie_bench/w4_v31_c2_ddr4_silicon/vivado/impl_vu9p4w_6p25mhz.tcl

# 4. Convert compiled RV64 ELFs to 4 KiB-safe JTAG-AXI Tcl chunks
python3 tools/vcu1525_pcie_bench/w4_v31_c2_ddr4_silicon/fw/gen_jtag_elf_data.py \
  build/w4_smoke_silicon.elf --name smoke -o build/vcu1525_w4_v31_silicon/jtag_elfs/smoke.jtag.tcl

# 5. Flash xcvu9p_0 and run live 5-ELF silicon suite with live SYSMON4 thermal checks
vivado -mode batch -nojournal -source tools/vcu1525_pcie_bench/w4_v31_c2_ddr4_silicon/vivado/run_vcu1525_silicon_tests.tcl
```
