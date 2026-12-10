# Mini Mosaic RV Prototype v3 — Sipeed Tang Console 138K (`GW5AST-LV138PG484AC1/I0`)

Self-contained, live-silicon-proven FPGA prototype demonstrating a **6-stage overlapped `RV64IMACV` core + 1.5-LSU Posted Store Buffer + 32-DSP Hard-Accelerated `VLEN=128` VPU + Unmodified Canonical `Chimera-Nano` Multi-ISA Frontend (`R01 == 0`: WebAssembly + `v128` SIMD + ARMv7-M Thumb-2 with zero-reset pack hot-swap) + 3-Tier Physical Memory Hierarchy (`1 KiB` canonical `mosaic_tile_l0` -> `64 KiB` BSRAM L2 -> Real `1 GiB` Physical DDR3 SDRAM) + Real Unmodified Upstream `wasm3` (MIT) + CRC-32C Framed UART Dynamic Loader** permanently burned into the board's `Winbond W25Q64` (`0xEF4017`) SPI Flash.

> **Full Verbatim Live Silicon Bring-Up & Stress Report:** [`docs_demo/V3_BRINGUP_REPORT.md`](docs_demo/V3_BRINGUP_REPORT.md)

---

## Live Physical Silicon Highlights (`30.488 MHz` Core + Real `1 GiB` DDR3-625)

| Metric | Live Tang Console 138K Silicon Result |
| :--- | :--- |
| **Core ISA & Pipeline** | `RV64IMACV` (`MISA=0x8000000000201105`), 6-stage overlapped `ST_NPIPE` + 4-entry 1.5-LSU STB, `RV64A` + `Zabha` + `Zacas`, HW unaligned scalar loads/stores |
| **3-Tier Physical Memory** | `1 KiB` canonical `mosaic_tile_l0` (`96%` hit) -> `64 KiB` BSRAM WB L2 (`97–98%` hit) -> **Real `1 GiB` DDR3 SDRAM** (`2× H5TQ4G63EFR-RDC`, uncached 1024 MiB memtest **PASS**, `l0bench` **`1.47×`** over raw DDR3, `ISOLATION PASS`) |
| **Hard-DSP `VLEN=128` VPU** | `32 / 298 MULTALU27X18` DSPs (`16×` scalar MUL + `16×` VPU); Native RVV 1.0 **`1.17×`** vs scalar; Chimera-Nano Wasm `v128` **`1.46×`** vs HW scalar & **`23.22×`** vs `wasm3` (all `V8_EXACT=PASS`, FP64 trap `mcause=2` verified) |
| **4-Way 3D Wasm (`render_3d.wasm`)** | Native `468,299 cyc` (`65 FPS`) \| **Chimera-Nano HW `1,123,141–1,133,005 cyc` (`26–29 FPS`, `14.8×` vs `wasm3`, `42.8–44.4×` vs SW-Ref)** \| Real `wasm3` (MIT) `16,655,520–16,741,878 cyc` (`1.8 FPS`) \| SW-Ref `48,536,025 cyc` (`0.6 FPS`) — all `0xEBC79F04` `V8_EXACT=PASS` |
| **Dynamic W3C Integer Compute** | `w3c_sieve_crc.wasm` (`0xAF27F089`): HW `469,861 cyc` (**`11.42×`** vs `wasm3` `5,365,109`, **`44.91×`** vs SW `21,099,804`) \| `w3c_matmul_int.wasm` (`0xE12803B8`): HW `314,160 cyc` (**`10.38×`** vs `wasm3` `3,260,842`, **`29.14×`** vs SW `9,153,593`) |
| **Multi-ISA ARM Thumb-2 (`R01 == 0`)** | Runtime zero-reset pack hot-swap (`wasm_core_v1` <-> `thumb2_nano_v1`, R16 CRC-32C `0x742B6429` <-> `0xD722192D`): `FIB(25)=75025`, `DOT64=0x001A93E0`, `CRC32C=0x0D505D78`, `BSORT32=0x00004713` — all **ARMv7M_EXACT PASS** (built-in & dynamically uploaded) |
| **4-Way Honest Security Showdown** | Native breaches `16 B` victim memory; `wasm3` & SW-Ref trap OOB safely (`0 B` bad) but hang on unmetered DoS (`200 ms` RTOS WDT kill); **Chimera-Nano HW** traps OOB/Wrap64 (`mcause=20`), DoS (`mcause=26`), and R16 tamper (`fault=17`) in hardware with **`CANARY_CORRUPT=0`** & max RTOS ISR jitter `543 cyc` (`17.8 µs`) |
| **Gowin EDA Post-Route STA** | `4/5` clocks **`0.000` TNS** (`sys_clk=201.7 MHz`, `clk_usb_48m=49.5 MHz`, `ddr_mem_clk=2016.1 MHz`, `ddr_ui_clk=82.8 MHz`), `clk_sys_pll=29.977 MHz` (Slow 0.855V 0C), **`0` hold violations**, **`0` latches**, **`0` unrouted nets**, `483.3 mW` (`Tj=33.3 °C`) |
| **Non-Volatile Flash & Stress Suite** | Permanently burned & verified into `Winbond W25Q64` (`0xEF4017`, `.fs` SHA-256 `368d59e8...`); autonomous cold-boot **`tools/uart_bridge.py --stress-suite`: `7 PASS, 0 FAIL`** |

---

## Third-Party Attribution

- **`wasm3` (MIT License):** Unmodified C interpreter core (`fw/third_party/wasm3/`, including upstream `LICENSE`) pinned at commit **`28ecb9af6d2040e474a70f7cb7f43666740141fb`** (`https://github.com/wasm3/wasm3`), compiled cleanly with bare-metal `riscv64-elf-gcc -march=rv64imac_zicsr_zifencei -mabi=lp64` and zero modification to interpreter semantics.

---

## Quick Start: Build, Verify, Synthesize, Flash & Stress-Test

### 1. Firmware, Verilator `-Wall` Lint, `R01 == 0` Check & Full-SoC Co-Simulation (`57 PASS, 0 FAIL`)

```bash
make -C products/w4_chimera_mpu/fpga/tang_console_138k_v3_proto fw lint r01 sim
```

### 2. Official Gowin EDA Synthesis, P&R & Compressed `.fs` Bitstream (`GW5AST-LV138PG484AC1/I0`)

```bash
cd products/w4_chimera_mpu/fpga/tang_console_138k_v3_proto
/Applications/GowinIDE.app/Contents/Resources/Gowin_EDA/IDE/bin/gw_sh scripts/build_gowin_flash.tcl
```

### 3. Permanent `Winbond W25Q64` Flash Burn & BL616-Safe Live Silicon Stress Suite

> **BL616-Safe Serial Rule:** Always flash at `--freq 2000000`, wait `sleep 5.0` after `openFPGALoader -r` exits before opening `/dev/cu.usbserial-20250414201`, and keep one persistent serial fd (`tools/uart_bridge.py` enforces this automatically).

```bash
openFPGALoader -b tangconsole --freq 2000000 -f --verify impl/pnr/tang_console_138k_v3.fs
openFPGALoader -b tangconsole --freq 2000000 -r
sleep 5.0
python3 tools/uart_bridge.py --port /dev/cu.usbserial-20250414201 --capture-boot 22 --stress-suite --log build/live_silicon_v3.log
```

### 4. Interactive Dynamic Upload & Multi-ISA Commands (`tools/uart_bridge.py`)

```bash
python3 tools/uart_bridge.py --port /dev/cu.usbserial-20250414201 load_wasm fw/wasm_3d/render_3d.wasm
python3 tools/uart_bridge.py --port /dev/cu.usbserial-20250414201 run_wasm all render_frame 24 18 0 0
python3 tools/uart_bridge.py --port /dev/cu.usbserial-20250414201 pack thumb2
python3 tools/uart_bridge.py --port /dev/cu.usbserial-20250414201 load_thumb2 fw/thumb2/t2_fib.bin
python3 tools/uart_bridge.py --port /dev/cu.usbserial-20250414201 run_thumb2 24
python3 tools/uart_bridge.py --port /dev/cu.usbserial-20250414201 pack wasm
```

---

## Directory Layout (100% Isolated from v2 `tang_console_138k_demo/`)

- `rtl/`: 6-stage `RV64IMACV` core (`rv64imacv_chimera_nano_core.sv`), `VLEN=128` 16-DSP VPU (`tang_vpu_128_fpga.sv`), 16-DSP scalar MUL (`tang_muldiv_dsp.sv`), 64 KiB BSRAM L2 (`tang_l2_cache_64k.sv`), real 1 GiB DDR3 EMIF CDC subsystem (`tang_ddr3_subsys.sv`), canonical `mosaic_tile_l0` bridge (`tang_tile_l0_wb_bridge.sv`), 512-entry BSRAM-UOC (`tang_nano_bsram_uoc.sv`), 128 KiB Dual-Port BRAM (`tang_bram_bootrom.sv`), unified UART+USB-CDC console, ST7735S DMA, MSPI Flash, WS2812, GPIO, and Gowin PLL top (`tang_console_138k_v3_gowin_top.sv`).
- `fw/`: Preemptive RV64IMACV RTOS (`fw/rtos/`), unmodified upstream `wasm3` MIT (`fw/third_party/wasm3/`), W3C `.wasm` generators & binaries (`fw/wasm_3d/`), and ARMv7-M Thumb-2 pack + binaries (`fw/thumb2/`).
- `tools/uart_bridge.py`: BL616-safe CRC-32C framed UART uploader & automated 7-check live silicon stress suite.
- `scripts/`: `build_gowin_flash.tcl`, `gen_gowin_dpb_bootrom.py`, `burn_flash.sh`.
- `constraints/`: Physical SSTL-15 DDR3 + Tang Console 138K pinout (`.cst`) and 5-clock SDC timing constraints (`.sdc`).
- `docs_demo/V3_BRINGUP_REPORT.md`: Complete verbatim hardware bring-up & stress report.
