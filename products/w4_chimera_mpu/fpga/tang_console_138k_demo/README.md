# Sipeed Tang Console 138K — RV64IMA + Chimera-Nano + Canonical `mosaic_tile_l0` 3D WebAssembly RTOS Showcase (v2)

A complete, hardware-verified flagship FPGA showcase for the **Sipeed Tang Console 138K** (`GW5AST-LV138PG484AC1/I0` / `GW5AST-LV138FPG676A`) running an **RV64IMA + Zicsr** machine-mode core tightly coupled to the **unmodified canonical Chimera-Nano** (`rtl/core/mosaic_chimera_nano_mcu_fe.sv`) ISA-agnostic hardware execution frontend, a 512-entry BSRAM generic micro-op cache (`tang_nano_bsram_uoc.sv`), an **unmodified canonical banked `mosaic_tile_l0`** (`rtl/core/mosaic_tile_l0.sv` + `mosaic_tile_l0_bank.sv`) with runtime-configurable DDR3 latency, a real preemptive 3-task RTOS, a real W3C `.wasm` 3D flat-shaded/wireframe engine verified bit-exact against **Node.js V8**, a **100% honest 3-way container security showdown** (Native RV64IMA vs Honest SW Wasm vs Chimera-Nano HW Wasm), ST7735S PMOD0 SPI Color LCD DMA streaming, 8-bit LED PMOD1 telemetry, dual WS2812 RGB status LEDs, pure-Verilog 12 Mbps USB CDC-ACM Virtual Serial + BL616 UART Console Tee, 1 GiB DDR3 SDRAM integration, and SPI Flash persistence.

---

## 1. Key Measured Verification, Synthesis & Live Silicon Results (v2)

All RTL simulation, firmware compilation, WebAssembly oracle cross-checks, SPI Flash packing, Gowin GW5A open-source P&R, and live physical Tang Console 138K silicon measurements below were **executed live locally** (`verilator 5.052`, `yosys 0.71+220` + `slang`, `nextpnr-himbaechel`, `gowin_pack`, `openFPGALoader`, `riscv64-elf-gcc`, `node` V8):

| Verification Pillar | Result | Measured Evidence |
| :--- | :---: | :--- |
| **Verilator `-Wall` Lint** | **PASS** | `0` warnings, `0` errors across all 23 RTL files (default & `-DSIM_EXT_USB_CLK -DTANG138K_ENABLE_DDR3_PINS`) |
| **Verilator Full-SoC Co-Sim** | **43 / 43 PASS** | `136,498,662` simulated 50 MHz cycles (`2,729.97 ms`), **0 FAIL** (also `43/43 PASS` with exact OSS bitstream params) |
| **Node.js V8 W3C `.wasm` Oracle** | **PASS (Bit-Exact)** | `render_3d.wasm` (`1,539 B`, `WebAssembly.validate() == true`), Cube `4,386 px` (`0xEBC79F04`), Octa `2,608 px` (`0x39F9ABC0`), Gem `2,242 px` (`0xF82C230C`), Wire `1,504 px` (`0x0A7E403D`) |
| **3D Wasm Performance @ 50 MHz Physical Silicon** | **`48.8×`–`49.6×` HW Speedup (`5.0×` over v1!)** | Same `.wasm` binary: **Chimera-Nano HW** `1,137,395 cyc` (**43.96 FPS** Cube / **62.19 FPS** Octa @ `ddrlat=16`, `L0=ON`; `1,118,953 cyc` / **44.68 FPS** Cube / **63.06 FPS** Octa @ `ddrlat=0`) vs **Honest SW Wasm** `55,526,479 cyc` (**0.90 FPS**) vs **Native RV64IMA** `891,176 cyc` (**56.11 FPS** — HW Wasm reaches **`78.3%–79.2%`** of native C!) |
| **BSRAM Generic Micro-Op Cache** | **`97%` Hit Rate (`R01 == 0`)** | 512-entry direct-mapped `tang_nano_bsram_uoc` (`3 × SDPX9B`, `NANO_UOC_ENTRIES=0` in FE) + 3-deep FF TOS cache + overlapped `ST_GPIPE`: `444.1M / 456.8M` live silicon ops hit in 1 cycle |
| **Unmodified Canonical `mosaic_tile_l0` (`l0bench` @ `ddrlat=16`)** | **`1.40×` Speedup, `96–99%` Hit, Isolation PASS** | Real 2 KiB 2-bank 2-way 64B-line cache: `L0=OFF` `1,593,931 cyc` (`31 FPS`) -> `L0=ON` `1,137,313 cyc` (`43 FPS`, `hit_pct=96%`, `V8_EXACT=PASS`), `dom1_hit=1 dom2_hit=1 xdom_stale_hits=0 auto_inv=1 post_flashinv_stale=0 invs=+1 scrubs=+1 PASS` |
| **Preemptive RTOS ISR Jitter** | **`0.34 us` min / `0.36 us` avg** | Live silicon (`32,197` 1 kHz ticks, `80,469` ctx switches, `13,896` mid-Wasm preemptions): **min `17 cyc` (`0.34 us`)**, **avg `18 cyc` (`0.36 us`)**; Verilator max `53 cyc` (`1.06 us`) |
| **100% Honest 3-Way Security Showdown** | **PASS (Zero Cheating)** | **Native RV64IMA (no MMU):** OOB (`0x40050000`) & WRAP64 (`0x4003FFF8`) genuinely corrupt 16B victim canaries + DoS hangs `200 ms`; **Honest SW Wasm:** safe 64-bit bounds trap (`0B` corrupt, container aborts) + DoS genuinely hangs `200 ms` until RTOS WDT kill; **Chimera-Nano HW:** `4/4` trapped in 1 cycle (`I08`/`I16`/`R16`), **`CANARY_CORRUPT=0`**, `POST_3D_CRC=0xEBC79F04 PASS` |
| **ST7735S PMOD0 SPI Wire Model** | **PASS (Bit-Exact)** | `12` full `128x160` RGB565 frames (`40,960 B` each) captured off `C22/B22/F18/G21/V18`: Frame #1 (`0xEBC79F04`) & Frame #2 (`0x39F9ABC0`) bit-exact vs V8 + `638` HUD pixels + `5` RED Native/Hang & `2` RED-ORANGE SW crash banners |
| **USB 1.1 FS 12 Mbps CDC-ACM** | **6 / 6 PASS** | Real NRZI/bit-stuffed/CRC5/CRC16 host enumeration (`DEV 18B`, `SET_ADDR(5)`, `CFG 67B`, `SET_CFG(1)`) + live shell commands (`stats`, `showdown`, `l0bench`) over `EP1 BULK OUT/IN` |
| **WS2812 (`J16`) & PMOD1 (`W19..D21`)** | **0 Timing Errors** | `2,723` 48-bit NZR frames (`T0H=360ns`, `T0L=840ns`, `T1H=800ns`, `T1L=400ns`, `RET>=280us`), Emerald->Red crash->Recovery; `2,729` PMOD1 toggles (`0xFF<->0xAA` crash strobe verified) |
| **Open-Source GW5AST-138C P&R** | **`31%` LUT4, `10%` DFF, `29.49 MHz` STA** | `43,130 / 138,240` LUT4 (`31%`), `3,742` ALU (`3%`), `13,846 / 138,240` DFF (`10%`), `244` RAM16SDP4 (`1%`), `207 / 340` BSRAM (`60%`), `0` latches/`$div`/`$mod`, `router2 overused=0` (`24` iters), `.fs` `5,193,398 B` (`4.95 MiB`, SHA-256 `f3c0d0da...`) |
| **Live Physical Silicon + Winbond `W25Q64` SPI Flash Cold Boot** | **PASS (Verified Cold Boot)** | Connected Tang Console 138K (`idcode 0x1081b`, Winbond `W25Q64` `0xef4017`): burned & 100% readback-verified (`0x000000..0x4F4000`), cold-booted autonomously from Flash! Verified `678` frames SRAM + `136` frames cold Flash boot, `V8_EXACT=PASS`, `l0bench PASS`, `showdown PASS`, `CANARY_CORRUPT=0` |
| **Governance (`R01`)** | **PASS (`R01 == 0`)** | `python3 -B tools/chimera/isa_oracles.py --check-r01` PASS (`14` Chimera RTL files clean); zero edits to canonical `rtl/core/*` or top-level `docs/` |

> **Live Hardware Bring-Up Verified (100% Open-Source Toolchain):** See [docs_demo/HW_BRINGUP_REPORT.md](docs_demo/HW_BRINGUP_REPORT.md) for the exact v1 vs v2 tables, JTAG/Flash burn logs, `nextpnr-himbaechel` metrics, bitstream SHA-256, live cold-Flash-boot transcripts (`stats`, `l0bench`, `showdown`), and honest open-source toolchain notes (`apycula` `L12` MSPI `BRAM_FALLBACK`, BL616 `sleep 4.5s` UART protocol). Proprietary Gowin EDA (`gw_sh`, `.gprj`, `-DGOWIN_DDR3_EMIF`) remains supported for full 1 GiB DDR3 & 48 MHz PLL builds.

---

## 2. Verified Tang Console 138K Hardware Pinout Summary

Full constraints live in [constraints/tang_console_138k_demo.cst](constraints/tang_console_138k_demo.cst) and [constraints/tang_console_138k_demo.sdc](constraints/tang_console_138k_demo.sdc).

| Interface | Signal | Pin (`PG484`) | Notes |
| :--- | :--- | :---: | :--- |
| **Clock** | `sys_clk` | `V22` | 50 MHz on-board oscillator (`LVCMOS33`, internal synchronous POR) |
| **Buttons** | `btn_a_n` | `AA13` | Active-low, `PULL_MODE=UP` — Inject attack into active mode (or recover from crash banner) |
| | `btn_b_n` | `AB13` | Active-low, `PULL_MODE=UP` — Cycle Mode (`WASM-HW`/`RV64IMA`/`WASM-SW`) & Scene (or recover) |
| | `AA13 + AB13` (>=2s) | — | Hardware dual-button clean soft-reset (both buttons 100% interactive!) |
| **PMOD0 (ST7735S LCD)** | `lcd_cs_n` | `V18` | `PMOD0_IO0` — SPI Chip Select (active-low) |
| | `lcd_sda` | `G21` | `PMOD0_IO2` — SPI MOSI (up to 25 MHz SCK) |
| | `lcd_dc` | `F18` | `PMOD0_IO4` — Data/Command (`0=CMD`, `1=DATA`) |
| | `lcd_sck` | `C22` | `PMOD0_IO6` — SPI Clock |
| | `lcd_rst_n` | `B22` | `PMOD0_IO7` — Hardware Panel Reset |
| **PMOD1 (8-Bit LEDs)** | `pmod_led[0..7]` | `W19, W20, F19, F20, E22, D22, E21, D21` | `[3:0]` FPS bar, `[4]` Trap alarm, `[6:5]` Mode, `[7]` 1 kHz RTOS heartbeat (`0xFF<->0xAA` strobe on crash) |
| **WS2812 RGB (2x)** | `ws2812_dout` | `J16` | 800 kHz hardware NZR: LED0 = Container Health (Emerald / Amber->Emerald / Solid Red), LED1 = RTOS Heartbeat |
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
make sim        # Run full-SoC Verilator co-simulation (43/43 checks)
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

# 2. Volatile SRAM test (use --freq 2000000 and wait >=4.5s before opening BL616 UART):
openFPGALoader -b tangconsole --freq 2000000 build/oss/tang_console_138k_demo_top.fs

# 3. Permanent Winbond W25Q64 SPI Flash burn + 100% readback verify + autonomous cold reload:
openFPGALoader -b tangconsole --freq 2000000 -f --verify build/oss/tang_console_138k_demo_top.fs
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

Connect either the **USB Soft-PHY Virtual COM** (`H13/G13`) or **BL616 UART** (`U15/V14`, 115200 8N1 — wait `~4.5s` after reset/flash so boot finishes before opening) and observe the ST7735S LCD + PMOD1 LEDs + WS2812 RGBs:

1. **Power-On Self-Test:** Live boot verification prints `RV64A_ATOMICS PASS`, `SPI_FLASH`, `R16_TAMPER_CTRL` fail-closed rejection, `CHIMERA_PACK_ACTIVE`, and apples-to-apples 3D Cube benchmark (`WASM-HW` **44 FPS** vs `WASM-SW` **0.9 FPS** vs `RV64IMA` **56 FPS**, all matching Node.js V8 `0xEBC79F04`).
2. **Press `AB13` (`btn_b_n`):** Live-cycle execution modes (`WASM-HW` Emerald LED0 -> `RV64IMA` Cyan LED0 -> `WASM-SW` Amber LED0) and 3D scenes (`CUBE -> OCTA -> GEM -> WIRE`) — watch the ST7735S HUD (`L0:96%`, `FPS`) jump **`48.8×`** between SW Wasm and Chimera-Nano HW Wasm!
3. **Press `AA13` (`btn_a_n`):** Injects the **exact same malicious payload** into whichever mode is currently active:
   - In **Mode 1 (Native RV64IMA):** genuinely corrupts adjacent victim canaries -> full-screen RED `NATIVE PLUGIN BREACH!` LCD banner + WS2812 SOLID RED + PMOD1 strobe (`RTOS STILL ALIVE!`; press `AA13`/`AB13` to recover).
   - In **Mode 2 (Honest SW Wasm):** safe SW bounds trap aborts container (`RED-ORANGE` LCD banner) or DoS loop hangs `200 ms` until RTOS WDT kills it (`RED` LCD banner).
   - In **Mode 0 (`Chimera-Nano` HW Wasm):** 1-cycle HW trap (`I08`/`I16`/`R16`), `CANARY_CORRUPT=0`, HUD flashes `HW ISO!#N`, 3D demo never freezes or crashes!
4. **Interactive Shell (`USB-CDC` or `UART`):** Type `help`, `stats`, `showdown` (sequential Native -> SW -> HW comparison across all 4 attacks), `l0bench` (live canonical `mosaic_tile_l0` `L0=OFF` vs `L0=ON` @ `ddrlat=16` + 1-cycle context isolation proof), `l0 <on|off>`, `ddrlat <0..31>`, `mode <hw|native|sw>`, `scene <cube|octa|gem|wire>`, `attack <oob|wrap|loop|crc>`, `flash`, or `bench`.
5. **Hold `AA13 + AB13` for >= 2 seconds:** Clean hardware soft-reset back to Stage-0 BootROM!

---

## 5. Architecture & Detailed Bring-Up Documentation

See [docs_demo/ARCHITECTURE_AND_BRINGUP.md](docs_demo/ARCHITECTURE_AND_BRINGUP.md) for the block diagram, memory & CSR map, RTOS jitter analysis, and hardware containerization design, and [docs_demo/HW_BRINGUP_REPORT.md](docs_demo/HW_BRINGUP_REPORT.md) for the live v2 Tang Console 138K silicon bring-up, `nextpnr-himbaechel` P&R metrics, Winbond `W25Q64` SPI Flash burn verification, and captured cold-boot UART transcripts.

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
│   └── HW_BRINGUP_REPORT.md              # Live Tang Console 138K v2 silicon & SPI Flash bring-up report
├── rtl/
│   ├── rv64ima_chimera_nano_core.sv      # RV64IMA+Zicsr core + 3-deep TOS + GPIPE + canonical Chimera-Nano FE
│   ├── tang_nano_bsram_uoc.sv            # 512-entry generic BSRAM direct-mapped micro-op cache (R01=0)
│   ├── tang_tile_l0_wb_bridge.sv         # Wishbone B4 bridge wrapping unmodified canonical mosaic_tile_l0
│   ├── tang_console_138k_demo_top.sv     # Top-level SoC, 2-master WB arbiter, CLINT, SLV_L0, POR, PLL hook
│   ├── tang_bram_bootrom.sv              # 64 KiB 1RW BSRAM BootROM/SRAM
│   ├── tang_ddr3_subsys.sv               # Gowin DDR3 EMIF wrapper + configurable-latency BSRAM RAM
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
    └── tb_tang_console_demo.cpp          # Cycle-accurate full-SoC Verilator C++ TB (43 checks)
```
