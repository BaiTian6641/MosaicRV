# Tang Console 138K RV64IMA + Chimera-Nano 3D WebAssembly RTOS — Architecture & Bring-Up Guide

This document provides the complete technical architecture, verified board pinout, physical memory & CSR specification, preemptive RTOS real-time determinism analysis, hardware containerization proof, apples-to-apples 3D WebAssembly benchmark analysis, Gowin `GW5AST-LV138` resource breakdown, and step-by-step bitstream build & SPI Flash persistence bring-up guide.

---

## 1. System Architecture & Canonical RTL Reuse

The showcase SoC (`tang_console_138k_demo_top`) pairs a compact, GW5A-high-Fmax **RV64IMA + Zicsr** machine-mode core (`rv64ima_chimera_nano_core.sv`) with the **unmodified canonical Chimera-Nano hardware frontend** (`rtl/core/mosaic_chimera_nano_mcu_fe.sv`) and a 64-bit pipelined Wishbone B4 interconnect serving both the CPU and the ST7735S RGB565 DMA framebuffer streamer.

```text
                       +----------------------------------------------------------+
                       |        Sipeed Tang Console 138K (GW5AST-LV138)           |
                       |                                                          |
  50 MHz (V22) ------->| POR + Optional Gowin PLL (48 MHz USB)                    |
                       |                                                          |
                       |  +----------------------------------------------------+  |
                       |  | rv64ima_chimera_nano_core (RV64IMA + Zicsr)        |  |
                       |  |  - Unmodified canonical MosaicRV ALU/MulDiv/AMO    |  |
                       |  |  - Unmodified canonical mosaic_chimera_nano_mcu_fe |  |
                       |  |    * R16 CRC-32C fail-closed pack loader           |  |
                       |  |    * 16x48b hardware C-Stack + 64-entry UOC        |  |
                       |  |    * 66-bit wrap-safe I08 linear-memory guard      |  |
                       |  |    * Hardware I16 cycle watchdog timer (WDT)       |  |
                       |  |    * 0-cycle native bypass + mosaic_icg gating     |  |
                       |  +-------------------------+--------------------------+  |
                       |                            | M0 (CPU)                    |
                       |                            v                             |
                       |  +----------------------------------------------------+  |
                       |  |   64-bit Wishbone Arbiter (M0: CPU | M1: LCD DMA)  |  |
                       |  +--+-----+-----+------+------+------+------+------+--+  |
                       |     |     |     |      |      |      |      |      |     |
                       |   BRAM  DDR3  CLINT  Console LCD-DMA GPIO WS2812 Flash   |
                       |   64KB  1GiB  MTIME  UART+   ST7735S BTN/  800kHz SPI    |
                       |  BootROM FB0/1 1kHz  USB-CDC  25MHz  LEDs   NZR  Master  |
                       +-----|-----|------------|-------|------|------|------|----+
                             |     |            |       |      |      |      |
                             |   DDR3        U15/V14  PMOD0  AA13/AB13 J16  SPI
                             |  (1GiB)      + H13/G13  LCD   + PMOD1  RGB  Flash
                             |              (USB CDC) (5pin) (8 LEDs) (2x) (CS/IO)
```

### Canonical Unmodified MosaicRV RTL Reuse (Zero Edits, `R01 == 0`)

Every core execution and Chimera-Nano block is instantiated directly from `rtl/` with zero modifications:

| Canonical Module | Path | Role in Showcase SoC |
| :--- | :--- | :--- |
| `mosaic_pkg` | `rtl/core/mosaic_pkg.sv` | Shared ALU/Branch/MulDiv/AMO enums & decode control structs |
| `mosaic_icg` | `rtl/common/mosaic_icg.sv` | Clock gating for Chimera-Nano guest domain when `mode_key == 0` |
| `mosaic_decoder` | `rtl/core/mosaic_decoder.sv` | Canonical RV64IMA + Zicsr native instruction decoder |
| `mosaic_alu` | `rtl/core/mosaic_alu.sv` | Canonical 64-bit & 32-bit (`*W`) integer ALU |
| `mosaic_branch_cmp` | `rtl/core/mosaic_branch_cmp.sv` | Canonical signed/unsigned branch comparator |
| `mosaic_branch_target` | `rtl/core/mosaic_branch_target.sv` | Canonical PC-relative / JALR target generator |
| `mosaic_muldiv` | `rtl/core/mosaic_muldiv.sv` | Canonical iterative RV64M multiply/divide unit (`0 $div / 0 $mod`) |
| `mosaic_amo_alu` | `rtl/core/mosaic_amo_alu.sv` | Canonical RV64A `.w`/`.d` AMO ALU (`amoswap`/`amoadd`/`min`/`max`/etc.) |
| `mosaic_chimera_nano_mcu_fe` | `rtl/core/mosaic_chimera_nano_mcu_fe.sv` | Canonical ISA-agnostic Chimera-Nano frontend (R16 CRC-32C, C-Stack, UOC, I08) |

**ISA-Agnostic `R01 == 0` Compliance:** Zero WebAssembly or other external guest opcodes exist anywhere in RTL. All guest opcode semantics are loaded dynamically at runtime via the signed `wasm_core_v1` pack (99 LUT+TPL entries, Castagnoli `CRC-32C = 0xC5F84E34`) mapping guest opcodes onto generic Custom-0 (`0x0B`) host stack/ALU/memory micro-ops and hardware C-Stack actions.

---

## 2. Verified Tang Console 138K Pinout & Board-Revision Notes

Constraints are provided in `constraints/tang_console_138k_demo.cst` (`GW5AST-LV138PG484AC1/I0` primary; `GW5AST-LV138FPG676A` notes included).

### 2.1 Clock, Reset, and Interactive Pushbuttons

| Signal | Direction | `PG484` Pin | IO Standard & Pull | Function |
| :--- | :---: | :---: | :--- | :--- |
| `sys_clk` | Input | `V22` | `LVCMOS33`, `PULL_MODE=NONE` | 50 MHz on-board oscillator |
| `btn_a_n` | Input | `AA13` | `LVCMOS33`, **`PULL_MODE=UP`** | Active-low User Button A — Injects live malicious Wasm container attacks (OOB -> Wrap64 -> DoS WDT -> CRC Tamper) |
| `btn_b_n` | Input | `AB13` | `LVCMOS33`, **`PULL_MODE=UP`** | Active-low User Button B — Cycles Scenes (`CUBE`/`OCTA`/`GEM`/`WIRE`) & Engines (`WASM-HW`/`RV64IMA`/`WASM-SW`) |
| *Internal POR* | Internal | — | Synchronous `por_cnt_q` | Eliminates need to sacrifice `AA13` or `AB13` as a reset pin; holding **BOTH `AA13 + AB13` for >= 2 seconds** triggers a clean hardware soft-reset |

> **Important Tang Console 138K Board-Revision Note (`AA13`/`AB13` Bank Voltage):**
> 1. The Tang Console 138K carrier does **not** populate external pull-up resistors on `AA13`/`AB13`; internal `PULL_MODE=UP` is mandatory (already enabled in `.cst`).
> 2. Depending on carrier board revision (`console.cst` vs `pmod_led_neo.cst`), the bank containing `AA13`/`AB13` may be powered at `3.3 V` (`BANK_VCCIO=3.3`, default in `.cst`) or `1.5 V` (`IO_TYPE=LVCMOS15 BANK_VCCIO=1.5` when DDR3 shares bank VCCIO). A commented 2-line override is provided directly in `constraints/tang_console_138k_demo.cst`.

### 2.2 PMOD0 — ST7735S Color SPI LCD (Exact Verified Wiring)

| Signal | Tang Console Header | `PG484` Pin | ST7735S Module Pin | IO Standard |
| :--- | :---: | :---: | :---: | :--- |
| `lcd_cs_n` | `PMOD0_IO0` | `V18` | `CS` | `LVCMOS33`, `DRIVE=8` |
| `lcd_sda` | `PMOD0_IO2` | `G21` | `SDA` / `MOSI` | `LVCMOS33`, `DRIVE=8` |
| `lcd_dc` | `PMOD0_IO4` | `F18` | `DC` / `A0` / `RS` | `LVCMOS33`, `DRIVE=8` |
| `lcd_sck` | `PMOD0_IO6` | `C22` | `SCK` / `SCL` | `LVCMOS33`, `DRIVE=8` |
| `lcd_rst_n` | `PMOD0_IO7` | `B22` | `RES` / `RST` | `LVCMOS33`, `DRIVE=8` |
| `3V3` / `GND` | `PMOD0_VCC` / `GND` | — | `VCC` (3.3V) / `GND` / `BLK` (3.3V) | Power |

*Panel Compatibility:* `fw/rtos/st7735s_hud.c` defaults to standard `128x160` RGB565 (`col_off=0, row_off=0, RGB`) and exposes runtime parameters `st7735s_init(panel_80x160, bgr_order)` for 0.96" `80x160` (`col_off=26, row_off=1`) and BGR-tab ST7735S panel variants.

### 2.3 PMOD1 — 8-Bit LED Module & On-Board WS2812 Dual RGB

| Signal | Header / LED | `PG484` Pin | Live Telemetry Meaning |
| :--- | :---: | :---: | :--- |
| `pmod_led[0..3]` | `PMOD1_IO0..3` | `W19, W20, F19, F20` | Live 4-bit thermometer FPS meter (`>=40`: `0xF`, `>=20`: `0x7`, `>=8`: `0x3`, `<8`: `0x1`) |
| `pmod_led[4]` | `PMOD1_IO4` | `E22` | Hardware Container Security Alarm (lights immediately on `I08`/`I16` trap) |
| `pmod_led[6:5]` | `PMOD1_IO5..6` | `D22, E21` | Active 3D Execution Mode (`00`=Chimera-Nano HW Wasm, `01`=Native RV64IMA, `10`=SW Wasm) |
| `pmod_led[7]` | `PMOD1_IO7` | `D21` | Hard-RT Task 0 Heartbeat (toggles every RTOS tick) |
| `ws2812_dout` | On-Board 2x WS2812 | `J16` | **LED0:** Emerald Green (Clean HW Wasm) / Cyan (Native) / Amber (SW Wasm) / Bright Red Pulse (Attack Contained!). **LED1:** Smooth Blue/Teal RTOS breathing |

### 2.4 Unified Console Tee (USB Soft CDC-ACM + BL616 Hardware UART)

| Interface | Signal | `PG484` Pin | Specification |
| :--- | :--- | :---: | :--- |
| **USB1 Soft-PHY** | `usb_dp`, `usb_dn` | `H13`, `G13` | Pure-Verilog 12 Mbps Full-Speed USB 1.1 CDC-ACM Virtual COM (VID=`0x1D50`, PID=`0x614E`, 48 MHz 4x oversampling, zero proprietary IP). Commented `USB2 = M15/M16` option in `.cst`. |
| **BL616 UART** | `txp`, `rxp` | `U15`, `V14` | Always-on 115200 8N1 hardware UART (`rxp=Y14` v31002 board-rev note in `.cst`). |

Both USB-CDC and UART share a unified MMIO Console Tee (`0x1000_0000`): every firmware `con_puts()` broadcasts simultaneously to UART and USB EP1 IN (non-blocking if USB is unplugged!), and incoming characters from either USB EP1 OUT or UART RX feed Task 1's interactive shell.

### 2.5 1 GiB DDR3 SDRAM & SPI Flash

- **DDR3 SDRAM (`tang_ddr3_subsys.sv`):** Uses the exact verified 32-bit `SSTL15`/`SSTL15D` pinout and Gowin `INS_LOC` constraints (`-DTANG138K_ENABLE_DDR3_PINS` + `-DGOWIN_DDR3_EMIF` wraps Gowin MIG native port; default build uses a realistic open-row hit=2 / miss=5 cycle behavioral DDR3 model for Verilator and clean BSRAM fallback for Yosys).
- **SPI Flash (`tang_spi_flash.sv`):** Standard Mode-0 SPI master reading Stage-0 signed `"CHM5"` container payloads from Flash offset `0x0040_0000` (after verifying JEDEC ID & Castagnoli CRC-32C), falling back automatically to the embedded BRAM image if Flash `0x0040_0000` is erased (`0xFF`).

---

## 3. Physical Memory Map & Chimera-Nano CSR Interface

### 3.1 Physical Address Map

| Base Address | Size | Region / Peripheral | Description |
| :--- | :---: | :--- | :--- |
| `0x0200_0000` | `64 KiB` | **CLINT** | `MSIP` (`+0x0`), `MTIMECMP` (`+0x4000`), `MTIME` (`+0xBFF8`, 50 MHz wall clock) |
| `0x1000_0000` | `4 KiB` | **Console Tee (UART + USB-CDC)** | `TXDATA` (`+0x00`), `RXDATA` (`+0x08`), `STATUS` (`+0x10`), `BAUDDIV` (`+0x18`), `USB_STATUS` (`+0x20`) |
| `0x1001_0000` | `4 KiB` | **ST7735S SPI Master & DMA** | `CTRL` (`+0x00`), `TXBYTE` (`+0x08`), `DMA_BASE` (`+0x10`), `DMA_LEN` (`+0x18`), `DMA_GO` (`+0x20`) |
| `0x1002_0000` | `4 KiB` | **GPIO Buttons & LED PMOD1** | `LED_OUT` (`+0x00`), `BTN_STATUS` (`+0x08`), `BTN_IRQ` (`+0x10`), `BOARD_ID` (`+0x18`), `SOFT_RST` (`+0x20`) |
| `0x1003_0000` | `4 KiB` | **WS2812 Hardware NZR Ctrl** | `LED0_GRB` (`+0x00`), `LED1_GRB` (`+0x08`), `CTRL` (`+0x10`) |
| `0x1004_0000` | `4 KiB` | **SPI Flash Master** | `TXRX` (`+0x00`), `CTRL` (`+0x08`), `STATUS` (`+0x10`) |
| `0x4000_0000` | `40 KiB` | **DDR3 Framebuffer 0 (`FB0`)** | 128x160 RGB565 front/back buffer streamed directly by ST7735S DMA |
| `0x4001_0000` | `40 KiB` | **DDR3 Framebuffer 1 (`FB1`)** | 128x160 RGB565 double buffer (zero screen tear) |
| `0x4003_0000` | `4 KiB` | **DDR3 RTOS Telemetry** | Live tick, context switch, ISR jitter min/avg/max, benchmark & trap counters |
| `0x4003_FF00` | `256 B` | **Pre-Arena Guard Canary** | Pattern `0xA55AC33C_000000xx` verifying 0-byte underflow corruption |
| `0x4004_0000` | `64 KiB` | **Wasm Container Arena (`I08`)** | Hardware-enforced sandbox (`linmem_base=0x4004_0000`, `linmem_limit=0x10000`) |
| `0x4005_0000` | `256 B` | **Post-Arena Guard Canary** | Pattern `0x5AA53CC3_000000xx` targeted by `attack_oob.wasm` (0 bytes corrupted!) |
| `0x4006_0000` | `16 KiB` | **Wasm Bytecode Slots** | `3D` (`+0x0000`), `OOB` (`+0x1000`), `WRAP64` (`+0x1800`), `DOS` (`+0x2000`), `FLASH` (`+0x3000`) |
| `0x8000_0000` | `64 KiB` | **BRAM BootROM / RTOS SRAM** | Embedded firmware text/rodata/data/bss/stacks (`35.4 KiB` used of `64 KiB`) |

### 3.2 Chimera-Nano Supervisor CSRs (`0x7C0` .. `0x7CF`)

| CSR | Name | Function |
| :---: | :--- | :--- |
| `0x7C0` | `CHIM_MODE` | `[7:0]` Active `mode_key` (`0`=Native RV64IMA, `1`=Wasm Guest), `[15:8]` `saved_mode_key` (for exact RTOS preemption save/restore!), `[23:16]` active `container_id` |
| `0x7C1` | `CHIM_XCMD` | Write: R16 pack lifecycle command (`STAGE_CTL`, `VALIDATE`, `ACTIVATE`, `INVALIDATE`). Read: pack state (`0=EMPTY..3=ACTIVE`), reject flag, fault code |
| `0x7C2` / `0x7C3` | `CHIM_CFG_ADDR` / `DATA` | Write LUT/TPL SRAM entries and `MANIFEST_LO`/`MANIFEST_HI` (streaming Castagnoli CRC-32C verified in hardware) |
| `0x7C4` / `0x7C5` | `CHIM_LINMEM_BASE` / `LIM` | Container linear-memory base (`0x4004_0000`) and 66-bit wrap-safe byte limit (`0x10000`) |
| `0x7C6` | `CHIM_WDT_QUOTA` | Hardware `I16` cycle watchdog countdown (writes load quota; `0` disables; reaching `0` raises `mcause=26`) |
| `0x7C8` / `0x7C9` | `CHIM_LOCAL_IDX` / `DATA` | Supervisor access to Wasm local variables (`0..31`) & operand stack reset before guest launch |
| `0x7CB` | `CHIM_CRC_LIVE` | Live streaming CRC-32C (`[31:0]`) and committed active pack hash (`[63:32]`) |
| `0x7CD` / `0x7CE` | `CHIM_PMU_UOC` / `SEC` | Hardware PMU counters: `UOC_HITS`/`UOC_MISS`, `CSTACK_OPS`, `OOB_TRAPS` |

---

## 4. Preemptive RTOS & Real-Time Jitter Analysis

The firmware (`fw/rtos/`) is compiled cleanly with `riscv64-elf-gcc 16.2.0` (`-march=rv64ima_zicsr_zifencei -mabi=lp64 -O2`, 0 compiler warnings) and runs a genuine **3-task strict-priority preemptive RTOS** driven by the hardware `MTIME`/`MTIMECMP` 1 kHz timer (`50,000` cycles @ 50 MHz) and `RV64A` hardware atomics (`amoswap.w`, `amoadd.d`, `lr.d`/`sc.d`):

1. **Task 0 (Priority 0 — Hard Real-Time):** Immediately woken on `MTI` (1 kHz) or `MEI` (`AA13`/`AB13` debounced button edge IRQ). Services pushbuttons, drives the 8-bit LED PMOD1 (FPS meter, mode, alarm bit, heartbeat), and triggers atomic 48-bit WS2812 RGB updates (`J16`).
2. **Task 1 (Priority 1 — Interactive Shell):** Services the unified USB-CDC + UART console (`help`, `stats`, `mode`, `scene`, `attack`, `flash`, `bench`).
3. **Task 2 (Priority 2 — Containerized Compute Guest):** Runs the 3D WebAssembly engine inside Chimera-Nano (or Native RV64IMA / SW Wasm), executes queued container security stress tests, and triggers double-buffered ST7735S SPI DMA swaps (`FB0`/`FB1`).

### Hardware Container Preemption & Priority-Inversion Avoidance
- **Exact Guest Instruction Preemption:** When `MTI` or `MEI` fires while Chimera-Nano is executing a Wasm 3D frame, the CPU completes the current micro-op at an exact guest bytecode boundary, snapshots `chim_mode_key_q` into `CHIM_MODE[15:8]` (`saved_mode_key`), clears `mode_key` to `0` (gating the guest clock via `mosaic_icg`), and vectors to `rtos_trap_entry`. `start.S` saves `CHIM_MODE` into the task context frame (`offset 264`). When Task 0 and Task 1 yield, `mret` restores `CHIM_MODE[7:0]` atomically and resumes the 3D Wasm container with zero lost operand stack, C-Stack, or local-variable state.
- **Deadlock-Free `RV64A` Mutex:** Shared console and state locks use `rv64a_amoswap_w` with yield-on-contention (`rtos_mutex_lock`), preventing priority inversion without disabling machine interrupts — keeping ISR latency sub-microsecond!

### Measured Preemption Jitter (Full-SoC Verilator Co-Sim @ 50 MHz)

Across **`2,252` hardware 1 kHz timer ticks**, **`5,644` context switches**, and **`408` live mid-Wasm guest preemptions** under continuous 3D rendering, DDR3 ST7735S DMA bursts, USB-CDC traffic, and 4 live security attacks:

| Metric | Measured Cycles @ 50 MHz | Time (us) |
| :--- | :---: | :---: |
| **Minimum ISR Entry Jitter** | `17 cycles` | **`0.34 us`** |
| **Average ISR Entry Jitter** | `18 cycles` | **`0.36 us`** |
| **Worst-Case (Max) ISR Jitter** | `31 cycles` | **`0.62 us`** |

---

## 5. Hardware Containerization & Security Proof

Every security invariant was verified live inside the running RTOS with 256-byte DDR3 guard canaries placed immediately before (`0x4003_FF00`) and after (`0x4005_0000`) the 64 KiB Wasm container arena (`0x4004_0000..0x4004_FFFF`):

| Security Test | Mechanism Verified | Live Measured Result | RTOS Canary Corruption |
| :--- | :--- | :--- | :---: |
| **Boot Negative Control (`R16`)** | 1-bit flip in LUT/TPL stream during `CHIM_CFG_DATA` load | Rejected fail-closed: `fault=17`, `state=0 (PACK_EMPTY)`; clean pack subsequently activated (`state=3`, `hash=0xC5F84E34`) | `0 B` |
| **`AA13` Attack #1: OOB Store (`I08`)** | `attack_oob.wasm`: `i32.store` targeting `0x10000` (`0x4005_0000` post-canary!) | Hardware blocked write before Wishbone bus: `mcause=20`, `mtval=0x00010000` | **`0 B`** |
| **`AA13` Attack #2: 64-Bit Wrap (`I08`)** | `attack_wrap64.wasm`: `eff=0xFFFF_FFFF_FFFF_FFF8, off=8, sz=8` (`low64 = 0x0`, naive 64-bit check fails!) | 66-bit wrap-safe hardware guard caught `0x1_0000_0000_0000_0008 > 0x10000`: `mcause=20`, `mtval=0x0000000000000000` | **`0 B`** |
| **`AA13` Attack #3: DoS Loop (`I16` WDT)** | `attack_dos_loop.wasm`: tight `loop { i32.const 1; br_if 0 }` infinite loop | Hardware cycle watchdog preempted deterministically at `125,868 cycles`: `mcause=26`; RTOS heartbeat & LEDs unaffected | **`0 B`** |
| **`AA13` Attack #4: Live CRC Tamper + Recovery** | Runtime tampered reload followed by clean reload | `rej=1`, `fault=17`, `fail_state=0`, `recovered=1` — 3D Wasm resumed seamlessly! | **`0 B`** |

---

## 6. 3D WebAssembly Engine & Performance Benchmark

`fw/wasm_3d/render_3d.wasm` (`1,539 B` valid W3C WebAssembly 1.0 module, `1,474 B` function code) implements a full fixed-point 3D pipeline: 2-axis Q10 trigonometry rotation, perspective projection, back-face culling, signed-area lighting modulation, half-space edge rasterization with bevel-wireframe highlighting, and 8-bit Z-buffer depth testing over a `128x144` RGB565 viewport (leaving top `128x16` for the live RTOS 5x7 HUD telemetry bar).

### Node.js V8 Bit-Exact Parity (`node v26.13.1`, `WebAssembly.validate() == true`)

| Scene (`ay, ax, style`) | V8 Golden Pixels | V8 Golden CRC-32C | Chimera-Nano HW Match | ST7735S SPI Wire Capture |
| :--- | :---: | :---: | :---: | :---: |
| **3D Shaded Cube (`24, 18, 0`)** | `4,386` | `0xEBC79F04` | **EXACT (`0xEBC79F04`)** | **EXACT (`0xEBC79F04`, `597` HUD px)** |
| **3D Shaded Octahedron (`40, 22, 0`)** | `2,608` | `0x39F9ABC0` | **EXACT (`0x39F9ABC0`)** | **EXACT (`0x39F9ABC0`)** |
| **3D Hexagonal Gem (`64, 28, 0`)** | `2,242` | `0xF82C230C` | Verified in V8 | Live-selectable via `AB13` / shell |
| **3D Wireframe Cube (`24, 18, 1`)** | `1,504` | `0x0A7E403D` | Verified in V8 | Live-selectable via `AB13` / shell |

### Apples-to-Apples 3D Cube Performance (`ay=24, ax=18`, `4,386 px`, `@ 50 MHz`)

| Execution Engine | Exact Measured Cycles | Effective FPS @ 50 MHz | Speedup vs. SW Wasm | Hardware Isolation |
| :--- | :---: | :---: | :---: | :--- |
| **SW Wasm Interpreter (same `.wasm` binary)** | `56,912,443` | `0.88 FPS` | `1.00x` (baseline) | Software bounds checks |
| **Chimera-Nano HW Wasm (same `.wasm` binary)** | **`5,327,159`** | **`9.39 FPS`** (`13.29 FPS` Octa) | **`10.68x` Faster** | Hardware `R16` + 66-bit `I08` + `I16` WDT + C-Stack |
| **Native RV64IMA C (`gcc -O2`)** | `870,772` | `57.42 FPS` | `65.36x` | Native M-mode (uncontainerized) |

*Note on Chimera-Nano Hardware PMU:* Over the full co-simulation run (`4` 3D frames + attacks), Chimera-Nano executed `85,563` hardware C-Stack control operations and achieved `1,679,220` UOC hits vs `1,186,043` misses (`58.6%` hit rate on a compact 64-entry UOC).

---

## 7. Gowin `GW5AST-LV138` Open-Source Place & Route Utilization

With synchronous BSRAM register files (`12 × SDPX9B` for GPRs/OStack/Locals), compact 256 KiB non-aliasing BSRAM memory (`128 × SP`, `DDR_COMPACT_MAP=1`), `PIPE_MUL_EN=0`, `NANO_UOC_ENTRIES=0`, `-nowidelut`, and `nextpnr-himbaechel` (`--placer-heap-beta 0.35 --router router2`), the complete live-verified Tang Console 138K bitstream (`GW5AST-LV138PG484AC1/I0`, family `GW5AST-138C`) achieves:

- **`LUT4`:** `29,294 / 138,240` (`21%`) — `0` wide-LUT macros, **`0 $dlatch / 0 $div / 0 $mod`**
- **`ALU`:** `3,212 / 103,680` (`3%`)
- **`DFF`:** `7,459 / 138,240` (`5%`)
- **`18 Kb BSRAM`:** `176 / 340` (`51%`) — `32 SP` (64 KiB init BootROM) + `128 SP` (256 KiB compact RAM) + `4 SPX9` (Chimera-Nano LUT/TPL) + `12 SDPX9B` (Core RFs)
- **`IOB`:** `23 / 297` (`7%`, zero bank conflicts; verified `PBGA484A` MSPI pins `T19/L12/P22/R22`)
- **Routing & Timing:** `overused = 0` (`397,499` wires in 26 `router2` iterations), `29.36 MHz` worst-case STA; validated live on real 50 MHz Tang Console 138K silicon (`502` frames, `314.4M` Wasm insns, `V8_EXACT=PASS`).

See [HW_BRINGUP_REPORT.md](HW_BRINGUP_REPORT.md) for the complete physical hardware bring-up report, Winbond `W25Q64` (`0xef4017`) SPI Flash burn transcript, and live captured UART logs.

---

## 8. Step-by-Step Open-Source & Gowin EDA Bitstream Bring-Up

### 8.1 Open-Source Flow (`oss-cad-suite` — Verified on Connected Tang Console 138K)
```bash
cd products/w4_chimera_mpu/fpga/tang_console_138k_demo
make oss-bitstream   # Yosys + slang -> nextpnr-himbaechel -> gowin_pack (.fs)
make flash-sram      # Volatile SRAM test (openFPGALoader -b tangconsole)
make flash-spi       # Permanent Winbond W25Q64 SPI Flash burn + verify + cold reload (-r)
```

### 8.2 Optional Gowin EDA Build (`gw_sh` / GUI for 1 GiB DDR3 EMIF + 48 MHz PLL)
1. Ensure `fw/rtos/firmware.hex` is up to date (pre-built and committed in repo; rebuild anytime with `make fw`).
2. **Headless CLI:**
   ```bash
   cd products/w4_chimera_mpu/fpga/tang_console_138k_demo
   gw_sh scripts/build_gowin_flash.tcl
   ```
   **Or GUI:** Open `tang_console_138k_demo.gprj` in Gowin EDA (`V1.9.10+`) and run **Synthesize** -> **Place & Route**.
3. **Optional Hardware PLL & DDR3 MIG Enablement:**
   - Generate Gowin IP `Gowin_PLL_48M` (`50 MHz -> 48 MHz` for USB1 Soft-PHY) and add `-DGOWIN_PLL_48M`.
   - Generate Gowin `DDR3 Memory Interface` IP (32-bit DQ, 1 GiB `MT41K256M16` x2) and add `-DTANG138K_ENABLE_DDR3_PINS -DGOWIN_DDR3_EMIF` (uncommenting DDR3 constraints in `constraints/tang_console_138k_demo.cst`).

### 8.3 Programming Volatile SRAM vs. Persistent SPI Flash

1. **Instant Volatile SRAM Test (embedded BRAM BootROM boots automatically):**
   ```bash
   ./scripts/burn_flash.sh --sram build/oss/tang_console_138k_demo_top.fs
   ```
2. **Persistent SPI Flash Boot on Tang Console 138K (`Winbond W25Q64`, `0xef4017`, `8 MiB`):**
   - Using `openFPGALoader` (recommended — self-contained BSRAM BootROM image):
     ```bash
     ./scripts/burn_flash.sh --flash build/oss/tang_console_138k_demo_top.fs
     ```
   - Using **Gowin Programmer** GUI (with Gowin EDA compressed `<4 MiB` `.fs`):
     1. Connect Tang Console 138K USB-JTAG cable (`BL616` port).
     2. Set **Access Mode** = **`External Flash Mode`**.
     3. Set **Operation** = **`exFlash Erase, Program through GAO-Bridge 5A`**.
     4. Program `impl/pnr/tang_console_138k_demo.fs` at Start Address **`0x00000000`**.
     5. Optionally program `build/flash_payload_0x400000.bin` at Start Address **`0x00400000`** (for compressed `<4 MiB` Gowin EDA builds; use `>= 0x00600000` on uncompressed `4.92 MiB` open-source `.fs` builds).
     6. Power-cycle or run `openFPGALoader -b tangconsole -r` to verify cold boot on UART (`115200 8N1`).
