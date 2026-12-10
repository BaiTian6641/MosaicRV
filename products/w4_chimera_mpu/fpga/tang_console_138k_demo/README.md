# Sipeed Tang Console 138K — RV64IMA + Chimera-Nano 3D WebAssembly RTOS Showcase

A complete, hardware-verified flagship FPGA showcase for the **Sipeed Tang Console 138K** (`GW5AST-LV138PG484AC1/I0` / `GW5AST-LV138FPG676A`) running an **RV64IMA + Zicsr** machine-mode core tightly coupled to the unmodified canonical **Chimera-Nano** (`rtl/core/mosaic_chimera_nano_mcu_fe.sv`) ISA-agnostic hardware execution frontend, a real preemptive 3-task RTOS, a real W3C `.wasm` 3D flat-shaded/wireframe engine verified bit-exact against **Node.js V8**, live hardware container security stress-testing, ST7735S PMOD0 SPI Color LCD DMA streaming, 8-bit LED PMOD1 telemetry, dual WS2812 RGB status LEDs, pure-Verilog 12 Mbps USB CDC-ACM Virtual Serial + BL616 UART Console Tee, 1 GiB DDR3 SDRAM integration, and SPI Flash persistence.

---

## 1. Key Measured Verification & Synthesis Results

All RTL simulation, firmware compilation, WebAssembly oracle cross-checks, SPI Flash packing, and Gowin GW5A gate-level synthesis results below were **executed live locally** on this host (`verilator 5.052`, `yosys 0.69+post` + `slang` + `synth_gowin -family gw5a`, `riscv64-elf-gcc 16.2.0`, `node v26.13.1` V8):

| Verification Pillar | Result | Measured Evidence |
| :--- | :---: | :--- |
| **Verilator `-Wall` Lint** | **PASS** | `0` warnings, `0` errors across all 19 RTL files (both default & `-DSIM_EXT_USB_CLK -DTANG138K_ENABLE_DDR3_PINS`) |
| **Verilator Full-SoC Co-Sim** | **28 / 28 PASS** | `113,268,508` simulated 50 MHz cycles (`2,265.37 ms` real time), **0 FAIL** |
| **Node.js V8 W3C `.wasm` Oracle** | **PASS (Bit-Exact)** | `render_3d.wasm` (`1,539 B`, `WebAssembly.validate() == true`), Cube `4,386 px` (`0xEBC79F04`), Octa `2,608 px` (`0x39F9ABC0`), Gem `2,242 px` (`0xF82C230C`), Wire `1,504 px` (`0x0A7E403D`) |
| **3D Wasm Performance @ 50 MHz** | **10.68x HW Speedup** | Same `.wasm` binary: **Chimera-Nano HW** `5,327,159 cyc` (**9.39 FPS** Cube / **13.29 FPS** Octa) vs **SW Wasm Interp** `56,912,443 cyc` (**0.88 FPS**) vs **Native RV64IMA** `870,772 cyc` (**57.42 FPS**) |
| **Preemptive RTOS ISR Jitter** | **0.62 us Max** | `2,252` 1 kHz ticks, `5,644` context switches, `408` live mid-Wasm guest preemptions: **min `17 cyc` (`0.34 us`)**, **avg `18 cyc` (`0.36 us`)**, **max `31 cyc` (`0.62 us`)** |
| **Hardware Container Security** | **4 / 4 Contained** | `R16` CRC-32C tamper fail-closed (`fault=17`, `PACK_EMPTY=0`), `I08` OOB (`0x10000`, `mcause=20`), `I08` 64-bit wrap (`0xFFFF_FFFF_FFFF_FFF8+8`, `mcause=20`), `I16` DoS WDT (`125,868 cyc`, `mcause=26`) — **`0` RTOS canary bytes corrupted** |
| **ST7735S PMOD0 SPI Wire Model** | **PASS (Bit-Exact)** | `3` full `128x160` RGB565 frames (`40,960 B` each) captured directly off `C22/B22/F18/G21/V18`; Frame #1 (`0xEBC79F04`) & Frame #2 (`0x39F9ABC0`) bit-exact vs V8 + `597` HUD pixels |
| **USB 1.1 FS 12 Mbps CDC-ACM** | **6 / 6 PASS** | Real NRZI/bit-stuffed/CRC5/CRC16 host enumeration (`DEV 18B`, `SET_ADDR(5)`, `CFG 67B`, `SET_CFG(1)`) + `EP1 BULK OUT "stats\n"` -> `EP1 BULK IN` (`USB_CFG=1 USB_ADDR=5`) |
| **WS2812 (`J16`) Hardware NZR** | **0 Timing Errors** | `2,254` 48-bit frames decoded: `T0H=360ns`, `T0L=840ns`, `T1H=800ns`, `T1L=400ns`, `RET>=280us`; LED0 Emerald -> Red Alarm -> Recovery, LED1 breathing |
| **8-Bit LED PMOD1 (`W19..D21`)** | **PASS** | `2,260` toggles, `2,259` RTOS heartbeat toggles, hardware alarm bit `4` verified on trap |
| **SPI Flash Boot & Packing** | **PASS** | JEDEC `0xEF4018` verified, `"CHM5"` signed payload (`1,490 B`, `CRC-32C=0x941CD669`) verified on boot (`BOOT=FLASH_VERIFIED`) with automatic BRAM fallback |
| **Yosys + `nextpnr-himbaechel` + `gowin_pack` (Open-Source GW5AST-138C)** | **21% LUT4, `overused=0`** | `GW5AST-LV138PG484AC1/I0` (`GW5AST-138C`): **`29,294 / 138,240` LUT4 (21%)**, **`3,212` ALU (3%)**, **`7,459 / 138,240` DFF (5%)**, **`176 / 340` BSRAM (51%)** (`64 KiB` init BootROM + `256 KiB` non-aliasing RAM + `12 SDPX9B` core RFs + `4 SPX9` Chimera tables), **`0` latches, `0 $div/$mod`**, **`29.36 MHz` STA**, `.fs` `5,158,892 B` (`4.92 MiB`) |
| **Live Physical Silicon + Winbond W25Q64 SPI Flash Boot** | **PASS (Verified Cold Boot)** | Connected Tang Console 138K (`idcode 0x1081b`, Winbond `W25Q64` `JEDEC=0xef4017` `8 MiB`): burned & 100% readback-verified (`0x000000..0x4EC000`), cold-booted via `openFPGALoader -b tangconsole -r`! Live UART (`/dev/cu.usbserial-20250414201`): **`V8_EXACT=PASS`** (`0xEBC79F04` Cube `10.10x` HW speedup, `0x39F9ABC0` Octa `12.4 FPS`), **`502` frames / `314.4M` Wasm insns**, **`4/4` live attacks PASS (`canary_corrupt=0`)** |
| **Governance (`R01`)** | **PASS (`R01 == 0`)** | `python3 -B tools/chimera/isa_oracles.py --check-r01` PASS; zero edits to canonical RTL or top-level `docs/` |

> **Live Hardware Bring-Up Verified (100% Open-Source Toolchain):** The complete open-source `oss-cad-suite` flow (`yosys + slang.so -> nextpnr-himbaechel -> gowin_pack -> openFPGALoader`) has been executed end-to-end on a physically connected **Sipeed Tang Console 138K**, verified across 502+ live 3D frames in SRAM, permanently burned & readback-verified into its Winbond `W25Q64` (`0xef4017`) SPI Flash, and verified on cold reload (`openFPGALoader -r`). See [docs_demo/HW_BRINGUP_REPORT.md](docs_demo/HW_BRINGUP_REPORT.md) for the exact JTAG/Flash logs, P&R utilization, SHA-256, and live captured UART transcripts! Proprietary Gowin EDA (`gw_sh`, `.gprj`, `-DGOWIN_DDR3_EMIF`) remains supported for full 1 GiB DDR3 & 48 MHz PLL builds.

---

## 2. Verified Tang Console 138K Hardware Pinout Summary

Full constraints live in [constraints/tang_console_138k_demo.cst](constraints/tang_console_138k_demo.cst) and [constraints/tang_console_138k_demo.sdc](constraints/tang_console_138k_demo.sdc).

| Interface | Signal | Pin (`PG484`) | Notes |
| :--- | :--- | :---: | :--- |
| **Clock** | `sys_clk` | `V22` | 50 MHz on-board oscillator (`LVCMOS33`, internal synchronous POR) |
| **Buttons** | `btn_a_n` | `AA13` | Active-low, `PULL_MODE=UP` — Trigger live Wasm container security attacks |
| | `btn_b_n` | `AB13` | Active-low, `PULL_MODE=UP` — Cycle Mode (`WASM-HW`/`RV64IMA`/`WASM-SW`) & 3D Scene |
| | `AA13 + AB13` (>=2s) | — | Hardware dual-button clean soft-reset (both buttons 100% interactive!) |
| **PMOD0 (ST7735S LCD)** | `lcd_cs_n` | `V18` | `PMOD0_IO0` — SPI Chip Select (active-low) |
| | `lcd_sda` | `G21` | `PMOD0_IO2` — SPI MOSI (up to 25 MHz SCK) |
| | `lcd_dc` | `F18` | `PMOD0_IO4` — Data/Command (`0=CMD`, `1=DATA`) |
| | `lcd_sck` | `C22` | `PMOD0_IO6` — SPI Clock |
| | `lcd_rst_n` | `B22` | `PMOD0_IO7` — Hardware Panel Reset |
| **PMOD1 (8-Bit LEDs)** | `pmod_led[0..7]` | `W19, W20, F19, F20, E22, D22, E21, D21` | `[3:0]` FPS bar, `[4]` Trap alarm, `[6:5]` Mode, `[7]` 1 kHz RTOS heartbeat |
| **WS2812 RGB (2x)** | `ws2812_dout` | `J16` | 800 kHz hardware NZR: LED0 = Container Health, LED1 = RTOS Heartbeat |
| **USB Soft CDC-ACM** | `usb_dp`, `usb_dn` | `H13`, `G13` | USB1 Full-Speed 12 Mbps Virtual COM (`USB2 = M15/M16` 1-line option in `.cst`) |
| **BL616 UART** | `txp`, `rxp` | `U15`, `V14` | Always-on 115200 8N1 Console Tee (v31002 `rxp=Y14` documented in `.cst`) |
| **1 GiB DDR3 SDRAM** | `ddr3_*` | Verified `SSTL15`/`SSTL15D` | Enabled with `-DTANG138K_ENABLE_DDR3_PINS` + `-DGOWIN_DDR3_EMIF` |
| **SPI Flash** | `flash_cs_n/sck/mosi/miso` | `T19, L12, P22, R22` | Verified `PBGA484A` MSPI pins (Winbond `W25Q64`, `0xef4017`, `8 MiB`); automatic BSRAM BootROM boot |

---

## 3. Quick Start — Local Verification & Hardware Bring-Up

### A. Run Local End-to-End Verification (macOS / Linux)
```bash
cd products/w4_chimera_mpu/fpga/tang_console_138k_demo

make wasm       # Build W3C .wasm 3D & attack binaries + Node.js V8 bit-exact verification
make fw         # Compile RV64IMA Preemptive RTOS firmware (HW + Sim BRAM hex images)
make lint       # Verilator -Wall zero-warning lint across all SoC RTL
make sim        # Run full-SoC Verilator co-simulation (28/28 checks)
make synth      # Run Yosys (read_slang + synth_gowin -family gw5a) per-module + full SoC
make flash-img  # Pack signed SPI Flash Wasm container payload (0x00400000)
make r01        # Verify Project Chimera R01 ISA-agnostic RTL governance
make verify     # Execute all steps above end-to-end
```

### B. Build Open-Source Bitstream & Flash Tang Console 138K (`oss-cad-suite` — Live-Verified!)
```bash
cd products/w4_chimera_mpu/fpga/tang_console_138k_demo

# 1. Build complete open-source GW5AST-138C bitstream (yosys + slang -> nextpnr-himbaechel -> gowin_pack):
make oss-bitstream

# 2. Volatile SRAM test (instant boot; UART on /dev/cu.usbserial-* @ 115200 8N1):
make flash-sram

# 3. Permanent Winbond W25Q64 SPI Flash burn + 100% readback verify + cold reload:
make flash-spi
```

### C. Optional Gowin EDA Build (Full 1 GiB DDR3 EMIF + 48 MHz PLL)
1. **Option 1 — Gowin EDA GUI:** Open [tang_console_138k_demo.gprj](tang_console_138k_demo.gprj) in Gowin EDA (`V1.9.10+`) and click **Synthesize -> Place & Route**. (Optionally attach Gowin `PLL_48M` + `DDR3 Memory Interface` IP with `-DGOWIN_USB_PLL -DGOWIN_DDR3_EMIF`.)
2. **Option 2 — Headless Tcl:**
   ```bash
   gw_sh scripts/build_gowin_flash.tcl
   ./scripts/burn_flash.sh --flash impl/pnr/tang_console_138k_demo.fs
   ```

---

## 4. Live Interactive Showcase Script

Connect either the **USB Soft-PHY Virtual COM** (`H13/G13`) or **BL616 UART** (`U15/V14`, 115200 8N1) and observe the ST7735S LCD + PMOD1 LEDs + WS2812 RGBs:

1. **Power-On Self-Test:** Watch live UART/USB boot verification: `RV64A_ATOMICS PASS`, `SPI_FLASH`, `R16_TAMPER_CTRL` fail-closed rejection, `CHIMERA_PACK_ACTIVE`, and apples-to-apples 3D Cube benchmark (`WASM-HW` **9.4 FPS** vs `WASM-SW` **0.9 FPS** vs `RV64IMA` **57.4 FPS**, all matching Node.js V8 `0xEBC79F04`).
2. **Press `AB13` (`btn_b_n`):** Live-cycle scenes (`CUBE -> OCTA -> GEM -> WIRE`) and execution engines (`WASM-HW` Emerald LED0 -> `RV64IMA` Cyan LED0 -> `WASM-SW` Amber LED0) — watch the ST7735S HUD FPS counter and PMOD1 LED bar jump ~10.7x between SW Wasm and Chimera-Nano HW Wasm!
3. **Press `AA13` (`btn_a_n`):** Live-inject all 4 real malicious Wasm container payloads (`OOB @ 0x10000`, `64-bit Wrap-Around`, `Infinite-Loop DoS WDT`, `R16 CRC-32C Tamper`) — watch WS2812 LED0 flash Red, PMOD1 alarm LED4 assert, `CANARY_CORRUPT=0`, and the 3D container auto-recover cleanly while the RTOS heartbeat never misses a beat!
4. **Interactive Shell (`USB-CDC` or `UART`):** Type `help`, `stats`, `mode <hw|native|sw>`, `scene <cube|octa|gem|wire>`, `attack <oob|wrap|loop|crc>`, `flash`, or `bench`.
5. **Hold `AA13 + AB13` for >= 2 seconds:** Clean hardware soft-reset back to Stage-0 BootROM!

---

## 5. Architecture & Detailed Bring-Up Documentation

See [docs_demo/ARCHITECTURE_AND_BRINGUP.md](docs_demo/ARCHITECTURE_AND_BRINGUP.md) for the complete block diagram, memory & CSR map, RTOS jitter analysis, hardware containerization proof, and board-revision notes, and [docs_demo/HW_BRINGUP_REPORT.md](docs_demo/HW_BRINGUP_REPORT.md) for the live physical Tang Console 138K silicon bring-up, `nextpnr-himbaechel` P&R metrics, Winbond `W25Q64` SPI Flash burn verification, and captured UART transcripts.

---

## 6. Directory Inventory

```text
tang_console_138k_demo/
├── Makefile                              # Unified wasm/fw/lint/sim/synth/flash-img/r01/verify build
├── README.md                             # Flagship showcase overview & quick start
├── tang_console_138k_demo.gprj           # Turnkey Gowin EDA GW5AST-LV138 project file
├── config/
│   ├── mosaic_cfg_pkg.svh                # SoC-local Chimera-Nano & RV64IMA feature config
│   └── mosaic_id_pkg.svh                 # SoC-local hardware build ID metadata
├── constraints/
│   ├── tang_console_138k_demo.cst        # Complete verified Tang Console 138K pinout
│   └── tang_console_138k_demo.sdc        # 50 MHz sys_clk, 48 MHz USB PLL, 25 MHz SPI clocks
├── docs_demo/
│   ├── ARCHITECTURE_AND_BRINGUP.md       # Deep technical architecture, benchmarks & burn guide
│   └── HW_BRINGUP_REPORT.md              # Live Tang Console 138K silicon & SPI Flash bring-up report
├── rtl/
│   ├── rv64ima_chimera_nano_core.sv      # Compact RV64IMA+Zicsr core + canonical Chimera-Nano FE
│   ├── tang_console_138k_demo_top.sv     # Top-level SoC, 2-master WB arbiter, CLINT, POR, PLL hook
│   ├── tang_bram_bootrom.sv              # 64 KiB 1RW BSRAM BootROM/SRAM
│   ├── tang_ddr3_subsys.sv               # Gowin DDR3 EMIF wrapper + realistic burst sim model
│   ├── tang_st7735s_spi_dma.sv           # 25 MHz ST7735S SPI master + DDR3 RGB565 DMA streamer
│   ├── tang_ws2812_ctrl.sv               # Exact 800 kHz NZR dual-LED hardware generator
│   ├── tang_gpio_btn_led.sv              # Debounced AA13/AB13 IRQs, 2s soft-rst, 8-bit LED PMOD1
│   ├── tang_spi_flash.sv                 # Mode-0 SPI Flash master
│   ├── tang_usb_cdc_soft.sv              # Pure-Verilog 12 Mbps Full-Speed USB CDC-ACM core
│   └── tang_uart_console.sv              # 115200 8N1 UART + unified USB/UART Console Tee
├── fw/
│   ├── rtos/                             # Preemptive 3-task RV64IMA RTOS + firmware.hex (BRAM)
│   │   ├── linker.ld, start.S, soc_regs.h, rtos.h, rtos.c
│   │   ├── chimera_pack.c, st7735s_hud.c, renderer_native_sw.c, main.c
│   │   ├── elf2hex64.py, firmware.hex
│   └── wasm_3d/                          # W3C .wasm 3D engine, Node.js V8 oracle & attack payloads
│       ├── gen_wasm_3d.py, wasm_3d_golden.js, wasm_payloads.h
│       └── render_3d.wasm, attack_oob.wasm, attack_wrap64.wasm, attack_dos_loop.wasm, scene_tables.bin
├── scripts/
│   ├── build_oss_bitstream.sh            # Live-verified open-source oss-cad-suite GW5AST-138C .fs flow
│   ├── synth_gowin_demo.py               # Live Yosys (read_slang + synth_gowin -family gw5a) flow
│   ├── build_gowin_flash.tcl             # Headless Gowin EDA (gw_sh) P&R + bitstream Tcl script
│   ├── pack_flash_image.py               # Signed "CHM5" SPI Flash payload & combined image packer
│   └── burn_flash.sh                     # Turnkey openFPGALoader SRAM + W25Q64 SPI Flash programmer
└── verify/
    └── tb_tang_console_demo.cpp          # Cycle-accurate full-SoC Verilator C++ TB (28 checks)
```
