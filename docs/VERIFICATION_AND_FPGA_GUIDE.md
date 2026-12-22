# MosaicRV Verification & FPGA Bring-Up Guide

This guide provides reproducible, single-command workflows for all mandatory RTL/SW verification gates on **W4 Chimera-Omni v3.1** (`release/w4-v3.1-unified`) as well as live FPGA silicon workflows on **Xilinx VCU1525 (`xcvu9p`)** and **Sipeed Tang Console 138K (`GW5AST-LV138B`)**.

---

## 1. Mandatory W4 v3.1 Verification Gates

Set the official ICsprout55 hard SRAM macro directory (`SRAM`) once in your shell for all `H1` (`USE_ICS55_HARD_SRAM=1`) gates:

```bash
export SRAM=/path/to/pdk/ics55_ecos_sram/macros
export YOSYS_SLANG_SO=/path/to/yosys-slang/build/slang.so
```

### Gate 1: R01 Zero-Hardcoded-Guest-Opcodes & Typography Hygiene
```bash
# Must report PASS across all 28 active & archived Chimera RTL files (never 0 files!)
python3 tools/chimera/isa_oracles.py --check-r01

# Verify 0 U+00B7 (middle dot) characters across docs, rtl, sw, and active TBs
python3 -c '
import glob, sys
bad = []
for pat in ["README.md", "docs/**/*.md", "archive/README.md", "archive/tag_historical_milestones.sh", "rtl/**/*.sv", "rtl/**/*.svh", "rtl/*.f", "sw/**/*", "sim/tb/w4_v31/**/*"]:
    for p in sorted(glob.glob(pat, recursive=True)):
        try:
            c = open(p, encoding="utf-8").read().count("\u00b7")
            if c: bad.append((p, c))
        except Exception:
            pass
assert not bad, f"U+00B7 found: {bad}"
print("U+00B7 CHECK PASS: 0 occurrences")
'
```

### Gate 2: `slang -Werror` (`H0` & `H1`) and `verilator --lint-only -Wall` (`H0`, `H1 --timing`, `AXI4`, `Legacy`)
```bash
SKU_DIR=build/verify_w4_v31/sku_W4_STD_PROD
python3 products/w4_chimera_mpu/scripts/gen_product_manifest.py --sku W4_STD_PROD --out "$SKU_DIR"

# slang -Werror H0 using canonical filelists
slang --std 1800-2017 --single-unit -Werror \
  -DW4_ENFORCE_SKU_GEOM -DW4_DEFAULT_SKU_STD_PROD \
  -GUSE_ICS55_HARD_SRAM=0 -GENABLE_TILE_L0=1 \
  -I"$SKU_DIR/rtl" -Iproducts/w4_chimera_mpu/rtl -Iproducts/w4_chimera_mpu/nodes/icsprout55 \
  -f rtl/w4_v31_core.f -f rtl/w4_v31_legacy_compat.f \
  products/w4_chimera_mpu/rtl/w4_chimera_mpu_pkg.sv \
  products/w4_chimera_mpu/nodes/icsprout55/w4_sram_1rw_ics55.sv \
  products/w4_chimera_mpu/nodes/icsprout55/w4_chimera_sram_ics55.sv \
  products/w4_chimera_mpu/nodes/icsprout55/w4_tile_l0_data_ics55.sv \
  products/w4_chimera_mpu/rtl/w4_chimera_mpu_top.sv --top w4_chimera_mpu_top

# Verilator --lint-only -Wall H0 (and repeat with -GLEGACY_PVM_FE_EN=1 -GCHIMERA_V31_FE_EN=0)
verilator --lint-only -Wall -Wno-DECLFILENAME \
  -DW4_ENFORCE_SKU_GEOM -DW4_DEFAULT_SKU_STD_PROD \
  -GUSE_ICS55_HARD_SRAM=0 -GENABLE_TILE_L0=1 \
  -I"$SKU_DIR/rtl" -Iproducts/w4_chimera_mpu/rtl -Iproducts/w4_chimera_mpu/nodes/icsprout55 \
  -f rtl/w4_v31_vlib.f -f rtl/w4_v31_legacy_vlib.f \
  -y products/w4_chimera_mpu/nodes/icsprout55 \
  products/w4_chimera_mpu/verify/mosaic_core_lint.vlt \
  --top-module w4_chimera_mpu_top \
  rtl/common/mosaic_pkg.sv rtl/common/mosaic_uop_pkg.sv rtl/common/mosaic_htlb_pkg.sv \
  rtl/core/backend/mosaic_core_internal_pkg.sv \
  products/w4_chimera_mpu/rtl/w4_chimera_mpu_pkg.sv \
  products/w4_chimera_mpu/nodes/icsprout55/w4_sram_1rw_ics55.sv \
  products/w4_chimera_mpu/nodes/icsprout55/w4_chimera_sram_ics55.sv \
  products/w4_chimera_mpu/nodes/icsprout55/w4_tile_l0_data_ics55.sv \
  rtl/core/lsu_cache/mosaic_ztso_snoop.sv rtl/core/backend/mosaic_core.sv \
  products/w4_chimera_mpu/rtl/w4_chimera_mpu_top.sv
```

### Gate 3: Yosys `read_slang` `H1` (`0` Latches, `0` `$div/$mod`, Exact `152` ICS55 Macros)
Run `yosys -m "$YOSYS_SLANG_SO"` reading all 12 official `ics55_ecos_sram_*_tt1p2v25cctyp.lib` Liberty blackboxes, elaborating `w4_chimera_mpu_top` with `-f rtl/w4_v31_core.f -f rtl/w4_v31_legacy_compat.f -GUSE_ICS55_HARD_SRAM=1 -GENABLE_TILE_L0=1 -GSYNC_PRED_SRAM=1 -GICG_EN=0`, asserting `select -assert-none t:$dlatch t:$adlatch t:$dlatchsr t:$div t:$mod t:$divfloor t:$modfloor`, and verifying exact macro totals:
- `16 x ics55_ecos_sram_128x32_m4_ww`
- `76 x ics55_ecos_sram_128x64_m4_vt2`
- `32 x ics55_ecos_sram_256x128_m4`
- `4 x ics55_ecos_sram_256x64_m4_ww`
- `6 x ics55_ecos_sram_512x64_m4`
- `18 x ics55_ecos_sram_64x128_m4`
- **Total = `152` hard SRAM macros**.

### Gate 4: Live `H0 == H1 --timing` Simulation Suites
- **Unified Full-Core Suite (`sim/tb/w4_v31/tb_w4_v31_core_unified.cpp`):** Builds `w4_chimera_mpu_top` for both `H0` (`USE_ICS55_HARD_SRAM=0`) and `H1` (`USE_ICS55_HARD_SRAM=1` with 12 official `.v` models under `--timing --timescale 1ns/1ps`), verifying **`528/528 PASS`** and exact **`PARITY_HASH = 0x1a29932cfc7dd78b`** plus CoreMark (`136,514c` `H0` / `137,134c` `H1`) & Dhrystone (`40,654c` `H0 == H1`).
- **Three-Domain SW Stack (`bash sw/chimera_stack/run_sw_stack_verify.sh`):** Builds real RV64 ThunkLibs, runs Python/Bash/JSON/DTC/Tcl checks, and runs `sim/tb/w4_v31/tb_w4_v31_sw_stack.cpp` across `H0` & `H1` (**`148/148 PASS`**, `0`-byte JSON diff).
- **14-ISA Pack v3 Suite (`python3 sw/packs_v3/pack_v3_compiler.py --verify` & `bash sw/packs_v3/run_pack_v3_bench.sh`):** Verifies all `14` CRC-32C signed Pack v3 binaries and runs live `sim/tb/w4_v31/tb_w4_v31_pack_v3_bench.cpp` on `H0` & `H1` (**`189/189 PASS`**, `H0 == H1` `0x789dbb490d9e9b1b`).
- **16 KiB Millicode ROM (`bash sw/millicode/run_millicode_verify.sh`):** Rebuilds `millicode_v31.bin` (`16,328 / 16,384 B`, CRC-32C `0xDFC73E92`) and verifies `385/385` live checks + `676/676` FP80 outputs (`<= 0.500 ULP`) against the 160-digit Decimal oracle across `H0` & `H1`.
- **Product AXI4 Regression (`make -C products/w4_chimera_mpu SKU=W4_STD_PROD sim-axi4`):** **`7/7 PASS`**, `proto_err = 0`.
- **Multi-Core SMP OS Boot (`sim/tb/w4_v31/tb_w22_os_cluster_boot.cpp`):** Builds `w4_cluster_top` (`2C/2B`, `MoXOR-L2`, `VirtIO-MMIO`, `UART16550A`) and verifies all **`5/5` modes** (16K Sv48 SMP + VirtIO DMA, 2/2 negative controls, real C supervisor preflight 4K & 16K).

### Gate 5: SymbiYosys Formal Verification (`formal/`)
All W4 v3.1 formal `.sby` suites (`formal/w4_v31_*.sby` and `products/w4_chimera_mpu/verify/*.sby`) reference the domain-organized `rtl/` paths directly:
```bash
# Product bus bridge formal suites (AXI4 + mutant KILLED, Wishbone, TileLink)
make -C products/w4_chimera_mpu formal

# W4 v3.1 core subsystem formal suites (run from repo root)
sby -f formal/w4_v31_hier_mmu.sby
sby -f formal/w4_v31_p2b_fe_pipe.sby
sby -f formal/w4_v31_p4b_swap_ztso.sby
```

---

## 2. Xilinx VCU1525 (`xcvu9p-fsgd2104-2L-e`) FPGA Bring-Up & Safety Policy

### Hardware Configuration & Mandatory Thermal Guard
Every VCU1525 bitstream MUST enforce hardware thermal safety using UltraScale+ **`SYSMONE4`** (`tools/vcu1525_pcie_bench/rtl/vcu_sysmon_guard.sv` and `sw/chimera_stack/u200_ddr4_bringup/u200_sysmon_guard.sv`):

1. **Layer 1 -- Hard Automatic Silicon Shutdown (`OT <= 95.0 C`):** `SYSMONE4` `INIT_53 = 16'hBC93` (`OT_UPPER = 95.0 C`, automatic shutdown mode), `INIT_57 = 16'hB00A` (`OT_LOWER = 70.0 C`), and XDC `set_property BITSTREAM.CONFIG.OVERTEMPSHUTDOWN Enable [current_design]`.
2. **Layer 2 -- Soft Hardware Thermal Guard (`T >= 85.0 C`):** `INIT_50 = 16'hB794` (`85.0 C`) immediately gates the DUT `BUFGCE` clock, holds DUT reset, raises PCIe MSI `usr_irq_req[0]`, and latches sticky `THERMAL_TRIP` until die temperature cools `<= 75.0 C` and host explicitly clears it.
3. **Device IDCODE & PCIe Link:** Target strictly **`xcvu9p-fsgd2104-2L-e`** (`IDCODE = 0x14B31093`, NOT `xcu200` `0x04B37093`) and configure Xilinx XDMA strictly for **PCIe Gen3 x4** (`PCIE40E4_X1Y2`, `GTY_Quad_227`, lanes `0..3`), co-resident with `jtag_axi` over the FT4232H USB-JTAG bridge.

### Verified Live Silicon DDR4 Configuration (`C2`, `4 GiB @ 2400 MT/s`)
- **Physical DIMM:** 1x 8 GiB Lexar DDR4-3200 Non-ECC `1Rx8` UDIMM (`X005BA0VF9`) installed in **Slot `C2`** (`SLR1`, Banks 46/47/48).
- **VCU1525 Non-ECC UDIMM Byte-Swap Law (Silicon-Proven):** Because VCU1525 uses 72-bit RDIMM sockets with PCB byte-lane swapping, the unpopulated ECC byte on a 64-bit Non-ECC UDIMM maps to `C2 Byte 3 (A27/A28)` while `part0_pins.xml` `Byte 8 (dq[64..71])` is a real populated data byte, and `C2 Bank 48 Byte 1` exhibits a deterministic board-side write-leveling defect.
- **Golden Verified `C2` DDR4 Profile:** Bank 47 (`Ctrl + 300 MHz clk F32/E32`) + Bank 46 (`4` healthy populated `x8` bytes `[C2 B6, B7, B4, B8]` + `reset_n=D36`) configured in `ddr4:2.2` as `Components` / `MT40A1G8WE-075E` (`32-bit`, `AxiAddressWidth=32` = exact `4 GiB`, `AxiDataWidth=256`, `tCK=833 ps` = `2400 MT/s`, `CL=17`, `CWL=12`, `DM_NO_DBI`). Verified live on silicon (`CAL PASS`, `WNS = +0.479 ns`, `10/10` 4 GiB anti-aliasing, `256/256` walking-1/0, `16/16` sub-BL8 `DM_n` masking, `31.9-32.1 C`, `1.41%` LUTs, `3.567 W`).

### Live VCU1525 (`xcvu9p_0`) Real-Silicon Signoff (`W4_VU9P_4W` @ `6.25 MHz`)
Full verbatim receipts are archived in [results/signoff/vcu1525_w4_v31_real_silicon_signoff.md](../results/signoff/vcu1525_w4_v31_real_silicon_signoff.md) (JSON: [vcu1525_w4_v31_real_silicon_signoff.json](../results/signoff/vcu1525_w4_v31_real_silicon_signoff.json)), and the complete text-only bring-up kit is tracked in [tools/vcu1525_pcie_bench/w4_v31_c2_ddr4_silicon/README.md](../tools/vcu1525_pcie_bench/w4_v31_c2_ddr4_silicon/README.md):

- **Honest VU9P Capacity Disclosure:** Full `W4_STD_PROD` (`2` clusters, `32 KiB` L1, `16 KiB` Tile-L0, `HIER_MMU_V31_EN=1`) measured `1,642,521` LUTs (`138.93%`) post-synth and `1,569,448` LUTs (`132.75%`) post-opt, physically exceeding a single VU9P die (`1,182,240` LUTs). The distinct-identity 4-wide VU9P profile **`W4_VU9P_4W`** (`PRODUCT_ID = 0x57344D50`, `GEOM = 0x80A04413`, `W4_CFG_HASH = 0x1B1F5FBA237D471A`, zero edits to canonical `rtl/`) preserves 100% of W4 Chimera-Omni v3.1 ISA and programmable-frontend semantics while trimming backend FPGA structures (`1` cluster, `IQ=8`, `ALU=2`, `LSU=1`, `16 KiB` L1).
- **Routed Timing, Area, Power & Safety (`Vivado 2026.2`, `xcvu9p-fsgd2104-2L-e`):** `WNS = +0.007 ns` (`0 / 719,291`), `WHS = +0.010 ns` (`0 / 718,781`), `WPWS = +0.039 ns` (`0 / 270,719`), **`934,802 / 1,182,240` LUTs (`79.07%`; Chimera-Omni v3.1 FE = `57,358` LUTs `4.85%`)**, `253,228` FFs (`10.71%`, `0` latches), `207.5` BRAM36 (`9.61%`), `8` DSP48E2, **`3.772 W`**, `0` DRC errors, `SYSMONE4` `OVERTEMPSHUTDOWN = ENABLE` (`95/70/85 C`, live `OT_CFG_RO = 0xB00ABC93`, live die temp `31.80 - 32.60 C`).
- **Live Silicon Execution (`5/5` ELFs PASS, `0` AXI errors across `8,459` DDR4 reads / `1,802` DDR4 writes):**
  1. `w4_smoke_silicon.elf`: `W4_V31_SILICON_OK`, `tohost = 1` (`5,249` cyc), `SUM = 0x55d580`.
  2. `dhrystone_rva23.elf`: bit-exact `sig1 = 0x6B705F33111484FF`, `cold_ins = 109,820`, `cold_cyc = 128,518` (`0.8857 DMIPS/MHz`, `0.8545` IPC).
  3. `coremark_perf_rva23.elf`: bit-exact `sig1 = 0xE9F5E7141FD78E3A`, `cold_ins = 307,435`, `cold_cyc = 285,935` (`3.4973 CM/MHz`, `1.0752` IPC).
  4. `w4_v31_pack_v3_silicon.elf`: **`18/18 PASS`** (`HDR = 0x5734503353494C31`), 100% bit-exact digests & retired instruction counts including `16 KiB` Millicode ROM (`0xDFC73E92`) `FSIN`/`FPATAN` `0 ULP` and `46a84965` back-to-back I08 fix.
  5. `w4_opensbi_smode_noplic.elf`: upstream **OpenSBI v1.8.1** (`SBI 3.0`, `rv64imafdcvh`, `16` PMP) M->S handoff (`0x8020_0000`) + SBI `Base`/`DBCN` ECALLs (`sig0 = 0x3000000`, `sig1 = 0x100010008`, `uart_len = 2,698 B`, `W4_V31_OPENSBI_SMODE_HANDOFF_OK`).

```bash
# Reproducible W4_VU9P_4W synthesis, 6.25 MHz implementation & live 5-ELF JTAG test
vivado -mode batch -nojournal -source tools/vcu1525_pcie_bench/w4_v31_c2_ddr4_silicon/vivado/build_vcu1525_w4_v31_vu9p4w.tcl
vivado -mode batch -nojournal -source tools/vcu1525_pcie_bench/w4_v31_c2_ddr4_silicon/vivado/impl_vu9p4w_6p25mhz.tcl
vivado -mode batch -nojournal -source tools/vcu1525_pcie_bench/w4_v31_c2_ddr4_silicon/vivado/run_vcu1525_silicon_tests.tcl
```

### Reusable VCU1525 Verification Platform (`tools/vcu1525_pcie_bench/`)

> **Note:** Stage 1 W1.5 Lake Wingra harness builds require W1.5 MCU RTL from the frozen `origin/feat/w15-v5.6-uoc-snoop` branch (not duplicated on `release/w4-v3.1-unified`). Run either from a W1.5 worktree or override `W15_DIR` explicitly as shown below.

```bash
# Stage 1: Local Verilator lint + diagnostic & W1.5 v5.6 harness simulation
# (from a W1.5 worktree, or override W15_DIR on release/w4-v3.1-unified)
make -C tools/vcu1525_pcie_bench \
  W15_DIR=/path/to/wt_w15_v56/products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench all

# Stage 2: Remote Vivado 2026.2 synthesis, PnR, bitstream & USB-JTAG bring-up
make -C tools/vcu1525_pcie_bench \
  W15_DIR=/path/to/wt_w15_v56/products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench remote-bitstream
make -C tools/vcu1525_pcie_bench remote-program
python3 tools/vcu1525_pcie_bench/host/vcu1525_ctl.py --transport jtag --ssh-host <user>@<fpga-host> info
```

---

## 3. Sipeed Tang Console 138K (`GW5AST-LV138B`) Local FPGA Workflow

The local Sipeed Tang Console 138K bench (`products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/` on `origin/feat/w15-v5.6-uoc-snoop`) targets Gowin EDA `V1.9.11.03` with W1.5 Lake Wingra, `1 GiB` DDR3, Winbond W25Q64 SPI Flash XIP, and `ST7735S` SPI LCD. See [docs/ARCHITECTURE_W15_V56.md](ARCHITECTURE_W15_V56.md) for verified silicon metrics and checkout instructions.
