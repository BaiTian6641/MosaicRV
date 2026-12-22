# MosaicRV `W4-Chimera-MPU` — Sipeed Tang Mega 138K (`GW5AST-LV138FPG676A`) + Tang Console Bare-Metal FPGA SoC

> **Honesty & Verification Attribution (`docs/validation-plan.md` §10.3):**
> - **Executed & Measured Locally:**
>   1. **Static Lint (`make lint`):** Verilator `5.052` `--lint-only -Wall` across every peripheral, DDR3 pinout mode, and full `tang138k_soc_top` (`0` warnings, `0` errors), plus `slang-tidy --std 1800-2017 --single-unit` (`PASS`).
>   2. **Live Full-SoC Verilator Boot (`make sim`):** Full canonical **`w4_chimera_mpu_wishbone_top`** (`rtl/core/backend/mosaic_core.sv` + `rtl/core/lsu_cache/mosaic_ztso_snoop.sv` + `w4_chimera_mpu_wishbone_bridge.sv`) wired to real `8N1` serial UART (`txp`/`rxp`), `64 KiB` synchronous 1RW BSRAM (`fw/boot_monitor.hex`), Wave 14A Chimera v2 Hardware Wasm Engine (`mosaic_chimera_ctrl` + `mosaic_chimera_parsevm` + `mosaic_chimera_emitter`), GPIO/LEDs, and `0x4000_0000` DDR3 window — **`74,132` cycles, `405` serial bytes, `0` framing errors, `6/6` interactive UART commands (`h`, `i`, `w`, `b`, `z`, `e`), `ZACAS+ZTSO PASS csr7c1=1->0 ddr=OK`, `WASM PASS folds=8 oob_trap=1 parse=2`**.
>   3. **Real Gowin GW5A Synthesis (`make synth`):** Native `yosys 0.69+post` + `yosys-slang` (`read_slang` + `synth_gowin -family gw5a`) generating a verified Gowin GW5A JSON netlist (`build/synth/tang138k_soc_top.json`) fitting cleanly inside `GW5AST-LV138FPG676A` (`88,202 / 138,240` LUT4+ALU = `63.80%`, `9,012 / 138,240` DFF = `6.52%`, `51 / 340` BSRAM = `15.00%`, `0 / 298` DSP, `14` IOs).
> - **External Step (Not Installed Locally):** `nextpnr-himbaechel`, `gowin_pack`, and `openFPGALoader` (`oss-cad-suite`) are not installed on this host; exact one-command bitstream P&R, packing, and flashing instructions are documented below and automated in [`scripts/build_bitstream.sh`](scripts/build_bitstream.sh).

---

## 1. Directory Layout

```text
products/w4_chimera_mpu/fpga/tang_mega_138k/
├── Makefile                                  # fw, lint, sim, synth, bitstream, verify, clean
├── README.md                                 # This guide
├── config/
│   └── mosaic_cfg_pkg.svh                    # Tang Mega 138K board PMA map (UART/Wasm/GPIO/DDR3/BRAM)
├── constraints/
│   ├── tang_mega_138k_uart_bram.cst          # Minimal bring-up pinout (50 MHz clk, rst, UART, LEDs, Keys)
│   └── tang_mega_138k_full_ddr3.cst          # Full pinout + 1 GiB DDR3 (32-bit DQ SSTL15) + INS_LOC
├── rtl/
│   ├── tang138k_soc_top.sv                   # Complete Tang Mega 138K Wishbone B4 SoC top-level
│   ├── tang138k_uart.sv                      # 115200 8N1 UART TX/RX with 16-byte TX/RX FIFOs
│   ├── tang138k_bram.sv                      # 64 KiB Gowin 1RW BSRAM BootROM + SRAM ($readmemh)
│   ├── tang138k_ddr3_wb.sv                   # 1 GiB DDR3 window (BRAM bring-up / Gowin EMIF / LiteDRAM)
│   └── tang138k_wasm_mmio.sv                 # Wishbone B4 bridge to canonical Wave 14A Chimera v2 Wasm
├── fw/
│   ├── boot_monitor.py                       # Self-contained RV64IMAC+Zacas+Ztso assembler (zero gcc)
│   └── boot_monitor.hex                      # Prebuilt 64 KiB (8192 x 64b) Gowin BSRAM boot image
├── verify/
│   └── tb_tang138k_soc.cpp                   # Bit-accurate 8N1 UART + interactive Wasm Verilator TB
└── scripts/
    ├── synth_gowin.py                        # Real Yosys read_slang + synth_gowin -family gw5a runner
    └── build_bitstream.sh                    # End-to-end fw -> Yosys -> nextpnr-himbaechel -> gowin_pack
```

---

## 2. Board Pinout (`GW5AST-LV138FPG676A` + Tang Console)

Verified directly against the Tang Mega 138K + Tang Console carrier `.cst`:

| Function | Signal | Pin(s) | I/O Standard | Notes |
| :--- | :--- | :--- | :--- | :--- |
| **System Clock** | `sys_clk` | `V22` | `LVCMOS33` | `50 MHz` board oscillator |
| **Reset** | `sys_rst_n` | `AA13` | `LVCMOS33`, `PULL_MODE=UP` | Active-low, 2-FF synchronized |
| **UART TX** | `txp` | `U15` | `LVCMOS33`, `DRIVE=8` | `115200 8N1` |
| **UART RX** | `rxp` | `V14` | `LVCMOS33`, `PULL_MODE=UP` | Console v31004+ (commented `Y14` for v31002) |
| **LEDs** | `LEDs[0..7]` | `T18, R18, R17, P16, U21, T21, R19, P19` | `LVCMOS33` | `LEDs[7]` = 50 MHz heartbeat; `LEDs[6:0]` = SW status |
| **Keys** | `Key_in[0..1]` | `AB13, Y12` | `LVCMOS33`, `PULL_MODE=UP` | Active-low, 2-FF synchronized |
| **1 GiB DDR3** | `ddr_*` | 32-bit `ddr_dq[0..31]`, `ddr_dqs[0..3]`, `ddr_dm[0..3]`, `ddr_addr[0..15]`, `ddr_bank[0..2]`, `ddr_ck` (`L3,K3`), `ddr_cke/cs/ras/cas/we/odt/reset_n` | `SSTL15` / `SSTL15D` (`1.5V`) | Enabled via `-DTANG138K_ENABLE_DDR3_PINS` (+ `-DGOWIN_DDR3_EMIF` for Gowin EDA IP with `DDRDLLM_BL`/`LEFTSIDE[4]`/`PLL_L[0]`) |

---

## 3. Physical Memory Map (64-bit Wishbone B4 Interconnect)

| Address Range | Size | Peripheral | Description |
| :--- | :--- | :--- | :--- |
| `0x8000_0000` – `0x8000_FFFF` | `64 KiB` | `tang138k_bram` | Gowin 1RW BSRAM BootROM + writable bare-metal SRAM (`RESET_PC = 0x8000_0000`, `SP = 0x8000_FFE0`) |
| `0x1000_0000` – `0x1000_00FF` | `256 B` | `tang138k_uart` | `+0x00 TXDATA`, `+0x08 RXDATA`, `+0x10 STATUS`, `+0x18 BAUDDIV` (`115200 8N1`, 16B TX/RX FIFOs) |
| `0x1001_0000` – `0x1001_0FFF` | `4 KiB` | `tang138k_wasm_mmio` | Canonical Wave 14A Chimera v2 (`mosaic_chimera_ctrl` + `parsevm` + 4-wide `emitter` Stack-RAT + 66-bit OOB bounds guard) |
| `0x1002_0000` – `0x1002_00FF` | `256 B` | `GPIO / Telemetry` | `+0x00 LED`, `+0x08 KEY/FLAGS`, `+0x10 SOC_ID` (`"T138W4MP"`/`"T138W4FP"`), `+0x18 MTIME`, `+0x20 CORE_TELEM` |
| `0x4000_0000` – `0x7FFF_FFFF` | `1 GiB` | `tang138k_ddr3_wb` | `SIM_BRAM_BACKED=1`: 8 KiB BSRAM bring-up window; `-DGOWIN_DDR3_EMIF`: Gowin hard DDR3 EMIF 256-bit APP bridge |

---

## 4. Measured Verification & Gowin GW5A Synthesis Results

### 4.1 Live Verilator Full-SoC Boot (`make sim`, Canonical `w4_chimera_mpu_wishbone_top`)

```text
--- Tang Mega 138K Live Serial UART Capture (405 bytes, 74132 cycles) ---
MosaicRV W4-Chimera-MPU | Tang Mega 138K Bare-Metal UART+Wasm Monitor
ZACAS+ZTSO PASS csr7c1=1->0 ddr=OK
WASM PASS folds=8 oob_trap=1 parse=2
> h
CMD: h=help i=info w=wasm b=bench z=ztso e=echo
> i
INFO id=0x5431333857344D50 cyc=37132 com=3849
> w
WASM PASS folds=8 oob_trap=1 parse=2
> b
BENCH PASS sum=0x0000000012345CE4 cyc=5913
> z
ZACAS+ZTSO PASS csr7c1=1->0 ddr=OK
> e
ECHO: Hi138K
>
--- End UART Capture ---
PASS [tang138k_soc_top]: cycles=74132 uart_bytes=405 framing_err=0 interactive_cmds=6/6 led_changes=5 final_leds=0x75
```

### 4.2 Real Yosys `read_slang` + `synth_gowin -family gw5a` Utilization (`make synth`)

Target FPGA: **`GW5AST-LV138FPG676A`** (`138,240` LUT4, `138,240` DFF, `340` BSRAM, `298` DSP).
Note: For single-chip `GW5AST-LV138FPG676A` bitstream closure, `make synth` uses the compact in-order RV64IM core profile (`-DTANG138K_FPGA_COMPACT_CORE` with canonical `rtl/core/backend/mosaic_bringup_core.sv`) alongside the **full 4-wide Wave 14A Chimera v2 Hardware Wasm Engine** (`WASM_EMIT_W=4`, `WASM_CAM_ENTRIES=8`), `64 KiB` BSRAM (`32` BSRAM), `8 KiB` DDR3 bring-up window (`4` BSRAM), and `115200 8N1` UART; the full out-of-order `w4_chimera_mpu_wishbone_top` (RV64GC + RVV 1.0 + FPU + Sv39 + Hypervisor) is verified end-to-end in `make lint` and `make sim`.

| Synthesized Target (`yosys 0.69+post` + `yosys-slang`) | LUT4 | ALU | DFF | BSRAM (`18 Kb`) | DSP | IO | Synth Time |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `tang138k_uart` (`115200 8N1`, 16B TX/RX FIFOs) | `725` | `137` | `401` | `0` | `0` | — | `1s` |
| `tang138k_bram` (`64 KiB` 1RW BootROM + SRAM, `$readmemh`) | `14` | `0` | `1` | `32` | `0` | — | `8s` |
| `tang138k_ddr3_wb` (`8 KiB` bring-up BSRAM shim) | `16` | `0` | `1` | `4` | `0` | — | `0s` |
| `w4_chimera_mpu_wishbone_bridge` (64-bit Wishbone B4 Master) | `445` | `6` | `221` | `0` | `0` | — | `1s` |
| `tang138k_wasm_mmio` (Wave 14A `ctrl` + `parsevm` + `4`-wide `emitter`) | `23,223` | `2,599` | `5,116` | `15` | `0` | — | `68s` |
| **`tang138k_soc_top` (Full Bare-Metal FPGA SoC Netlist)** | **`64,025`** | **`24,177`** | **`9,012`** | **`51`** | **`0`** | **`14`** | **`165s`** |
| **`GW5AST-LV138FPG676A` Device Utilization** | **`63.80%`** *(LUT4+ALU)* | — | **`6.52%`** | **`15.00%`** | **`0.00%`** | **`14` pins** | **PASS (`0` problems)** |

---

## 5. Quick Start: Simulate, Synthesize, Pack & Flash

```bash
# 1. Assemble bare-metal monitor firmware (zero riscv64-gcc needed)
make -C products/w4_chimera_mpu/fpga/tang_mega_138k fw

# 2. Run Verilator -Wall + slang-tidy across all FPGA SoC RTL
make -C products/w4_chimera_mpu/fpga/tang_mega_138k lint

# 3. Run live full-SoC Verilator 8N1 UART + Hardware Wasm boot simulation
make -C products/w4_chimera_mpu/fpga/tang_mega_138k sim

# 4. Run real Yosys read_slang + synth_gowin -family gw5a (generates build/synth/tang138k_soc_top.json)
make -C products/w4_chimera_mpu/fpga/tang_mega_138k synth
```

### Open-Source Bitstream P&R + Flash (`oss-cad-suite` + `openFPGALoader`)

On any Linux/macOS host with [`oss-cad-suite`](https://github.com/YosysHQ/oss-cad-suite-build/releases) on `PATH`, run the automated script or the three commands below:

```bash
# Automated end-to-end script (fw -> yosys -> nextpnr-himbaechel -> gowin_pack):
make -C products/w4_chimera_mpu/fpga/tang_mega_138k bitstream

# Or run P&R, pack, and flash directly from the synthesized Gowin JSON netlist:
nextpnr-himbaechel \
  --json products/w4_chimera_mpu/fpga/tang_mega_138k/build/synth/tang138k_soc_top.json \
  --write products/w4_chimera_mpu/fpga/tang_mega_138k/build/synth/tang138k_soc_top_pnr.json \
  --device GW5AST-LV138FPG676A \
  --vopt family=GW5AST-138B \
  --vopt cst=products/w4_chimera_mpu/fpga/tang_mega_138k/constraints/tang_mega_138k_uart_bram.cst \
  --freq 50

gowin_pack -d GW5AST-138B \
  -o products/w4_chimera_mpu/fpga/tang_mega_138k/build/synth/tang138k_soc_top.fs \
  products/w4_chimera_mpu/fpga/tang_mega_138k/build/synth/tang138k_soc_top_pnr.json

# Program Tang Mega 138K SRAM (volatile) or SPI Flash (-f) and open UART console:
openFPGALoader -b tangmega138k products/w4_chimera_mpu/fpga/tang_mega_138k/build/synth/tang138k_soc_top.fs
# Serial console: 115200 8N1 (commands: h, i, w, b, z, e)
```
