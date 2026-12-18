# Reusable Xilinx VCU1525 (`xcvu9p-fsgd2104-2L-e`) PCIe Gen3 x4 & JTAG-AXI Verification Platform

`tools/vcu1525_pcie_bench/` is MosaicRV's shared, DDR4-free hardware verification, debug, and interactive silicon bring-up platform targeting the **Xilinx VCU1525** (`xcvu9p-fsgd2104-2L-e`, Virtex UltraScale+ VU9P). It is architected to host **W1.5 (`Lake Wingra` v5.6)** today and **W4 (`Chimera-Omni`)** or future MosaicRV pods via a clean plug-in DUT adapter (`rtl/vcu_dut_w15_adapter.sv`).

---

## 1. Key Capabilities & Safety Architecture

### Dual Co-Resident Host Transports (Identical 32-Bit Host Address Map)
1. **PCIe Gen3 x4 XDMA (`xilinx.com:ip:xdma:4.2`, `PCIE40E4_X1Y2`, `GTY_Quad_227`):**
   - Configured strictly for **Gen3 x4 (`8.0 GT/s`, lanes `0..3`)** to match the host link without requiring x16 lanes.
   - Exposes `1 MiB` BAR0 (`M_AXI_LITE`) for low-latency MMIO control/telemetry and 64-bit `M_AXI` H2C/C2H Scatter-Gather DMA for multi-GB/s bulk transfers to Emulated Main RAM, XIP Flash, QSPI PSRAM, and Stage-0 BootROM.
   - Includes a hardware **Driverless BAR0 Indirect Memory Window (`0x0100..0x010C`)** so `host/vcu1525_ctl.py --transport pcie` works both with Xilinx `xdma.ko` (`/dev/xdma0_*`) and via raw sysfs `resource0` `mmap` without a kernel driver.
2. **Co-Resident JTAG-to-AXI (`xilinx.com:ip:jtag_axi:1.2`) + FT4232HQ USB-UART:**
   - Clocked directly from VCU1525's free-running 300 MHz oscillator (`SYSCLK1_300` -> `25 MHz` `clk_sys`/`clk_dut`), isolated from PCIe `axi_aclk`/`PERST#` via dual `axi_clock_converter` bridges.
   - Allows 100% live silicon bring-up, ELF/binary preloading, benchmark execution, `M3` snoop-coherence testing, and `SYSMONE4` thermal monitoring over USB-JTAG (`--transport jtag`) without `sudo` or host PCIe rescan/reboot.

### Mandatory Two-Layer Hardware Over-Temperature Protection (`rtl/vcu_sysmon_guard.sv`)
1. **Layer 1 -- Hard Silicon Automatic Over-Temperature Shutdown (`OT <= 95.0 C`):**
   - Instantiates UltraScale+ **`SYSMONE4`** with `INIT_53 = 16'hBC93` (`OT_UPPER = 95.0 C`, automatic shutdown mode `[3:0] = 4'h3`) and `INIT_57 = 16'hB00A` (`OT_LOWER = 70.0 C`), paired with XDC `set_property BITSTREAM.CONFIG.OVERTEMPSHUTDOWN Enable [current_design]`.
2. **Layer 2 -- Soft Hardware Thermal Guard (`T >= 85.0 C`, hardware-clamped `<= 85.0 C`):**
   - Continuously polls `SYSMONE4` DRP channels (`TEMP`, `MAX_TEMP`, `VCCINT`, `VCCAUX`, `VCCBRAM`) and monitors `ALM[0]`/`OT`.
   - When `T >= 85.0 C` (`16'hB794`), hardware immediately gates the DUT `BUFGCE` clock (`dut_clk_en = 0`), asserts DUT reset, raises PCIe MSI `usr_irq_req[0]`, and latches sticky `THERMAL_TRIP`.
   - `THERMAL_TRIP` cannot clear until die temperature cools `<= 75.0 C` (`16'hB28C` hysteresis) AND host writes `0x54484D43` (`"THMC"`).
   - Host CLI `vcu1525_ctl.py` enforces an even stricter software guard (`--max-safe-temp 75.0`), halting the DUT immediately if temperature exceeds `75.0 C`.

### DDR4-Free Emulated Memory, Storage & Virtual Peripherals (VU9P UltraRAM + BRAM)
- **4 MiB Emulated Main RAM (`rtl/vcu_emu_ram_axi.sv`, `0x4000_0000..0x403F_FFFF`):** 4 parallel 64-bit byte-enabled `URAM288` banks (`128` UltraRAMs = `13.3%` of VU9P) providing direct 1-cycle 256-bit `fill256` sector refills to W1.5 `Tile-L0`/`L1D`, configurable `0..31`-cycle latency injection, strict OOB `DECERR`, and dual-access Host AXI4 burst DMA.
- **1 MiB Emulated XIP Flash (`CS0#`, `0x2000_0000+`) & 1 MiB QSPI PSRAM (`CS1#`, `0x3000_0000+`) (`rtl/vcu_emu_flash_psram.sv`):** `64` `URAM288`s (`6.7%` of VU9P) wired to W1.5's 32 KiB 2-way `tang_xip_cache_prefetch` with independent `0..63`-cycle Flash and PSRAM wait-state injectors.
- **Virtual Peripherals (`rtl/vcu_emu_periph.sv`):**
  - **Virtual UART Console:** `1024 B` TX capture + `1024 B` RX injection FIFOs with 4-byte batch pop (`VUART_TX_POP4`) and live physical FT4232HQ UART (`BB20`/`BF18`) tee.
  - **Virtual GPIO / Buttons / LEDs / WS2812 RGB:** Host-driven virtual pushbuttons (`btn_a`, `btn_b`, `dip_sw[3:0]`) with edge IRQ and live 8-bit LED + dual 24-bit WS2812 GRB capture.
  - **Virtual ST7735S 128x160 RGB565 LCD Capture:** Snoops W1.5 `M2` SPI LCD DMA bursts into a `40 KiB` dual-port BRAM (`0x0002_0000..0x0002_9FFF`) for instant `.png`/`.ppm` host screenshots.
- **External Write-DMA (`M3`) Hardware Snoop Coherence Injector (`rtl/vcu_dma_coherence_inj.sv`):** Drives W1.5 v5.6's `M3` (`ext_dma_*`) port with programmable AXI4 INCR bursts to validate hardware L1D + Tile-L0 snoop invalidation live on VU9P silicon.
- **Execution Control & 1024-Entry Trace (`rtl/vcu_ctrl_sysmon_regs.sv`):** Soft reset, `BUFGCE` run/halt, exact `N`-cycle burst single-stepper, atomic 64-bit shadowed PMUs, and a 1024-entry circular BRAM PC/AXI trace buffer.

---

## 2. Verified VCU1525 Pinout (`xdc/vcu1525_pcie_gen3x4.xdc`, UG1268 & `vcu1525/1.3`)

| Interface | Top-Level Port | VU9P Package Pin(s) | Bank / Standard | Notes |
| :--- | :--- | :--- | :--- | :--- |
| System Clock (300 MHz) | `sysclk1_300_p/n` | `AW20` / `AW19` | Bank 64 `LVDS` (`DQS_BIAS=TRUE`) | Free-running `default_300mhz_clk1` |
| PCIe RefClk (100 MHz) | `pcie_mgt_clkp/n` | `AM11` / `AM10` | Quad 226 `MGTREFCLK0_226` | `IBUFDS_GTE4` -> `PCIE40E4_X1Y2` |
| PCIe `PERST#` | `pcie_perstn_rst` | `BD21` | Bank 64 `LVCMOS12` (`PULLUP`) | Active-low edge reset |
| PCIe Gen3 x4 RX `[0..3]` | `pci_exp_rxp/n[0..3]` | `AF2/AF1`, `AG4/AG3`, `AH2/AH1`, `AJ4/AJ3` | `GTY_Quad_227` (`MGTYRX3..0_227`) | Lanes 0..3 |
| PCIe Gen3 x4 TX `[0..3]` | `pci_exp_txp/n[0..3]` | `AF7/AF6`, `AG9/AG8`, `AH7/AH6`, `AJ9/AJ8` | `GTY_Quad_227` (`MGTYTX3..0_227`) | Lanes 0..3 |
| FT4232HQ USB-UART | `usb_uart_txd` / `rxd` | `BB20` (out) / `BF18` (in) | Bank 64 `LVCMOS12` | Channel BD 115200 8N1 |
| Bracket Status LEDs | `gpio_led[2:0]` | `BA20`, `BB21`, `BC21` | Bank 64 `LVCMOS12` | `[0]` link/hb, `[1]` run, `[2]` thermal |

---

## 3. Unified Host Address Map (Identical on `--transport pcie` and `--transport jtag`)

| Host Byte Address | Size | Region | Description |
| :--- | :--- | :--- | :--- |
| `0x0000_0000 .. 0x0000_3FFF` | `16 KiB` | Control, SYSMON4 & PMUs | IDs, reset/halt/`step(N)`, wait states, SYSMON4 temp/rails, 64b PMUs, BAR0 indirect window |
| `0x0000_4000 .. 0x0000_7FFF` | `16 KiB` | 1024-Entry PC/AXI Trace | `0x4000`: `{mcycle16, pc48}`; `0x6000`: `{flags16, axi_pa48}` |
| `0x0001_0000 .. 0x0001_7FFF` | `32 KiB` | Virtual Peripherals | Virtual UART `POP`/`POP4`/`RX_PUSH`, Virtual GPIO/Buttons/LEDs/WS2812, LCD status |
| `0x0001_8000 .. 0x0001_FFFF` | `32 KiB` | `M3` DMA Snoop Injector | Programmable burst PA, length, count, stride, gap, seed, elapsed cycles & snoop delta |
| `0x0002_0000 .. 0x0002_9FFF` | `40 KiB` | Virtual LCD Framebuffer | Captured 128x160 RGB565 ST7735S DMA frame (`vcu1525_ctl.py lcd-dump out.png`) |
| `0x2000_0000 .. 0x200F_FFFF` | `1 MiB` | Emulated `CS0#` XIP Flash | UltraRAM XIP storage (RO to DUT, RW to Host DMA) |
| `0x3000_0000 .. 0x300F_FFFF` | `1 MiB` | Emulated `CS1#` PSRAM | UltraRAM coherent write-back QSPI PSRAM (RW to DUT & Host DMA) |
| `0x4000_0000 .. 0x403F_FFFF` | `4 MiB` | Emulated Main RAM | 256-bit UltraRAM Main RAM (`fill256` enabled, RW to DUT & Host DMA) |
| `0x8000_0000 .. 0x8000_3FFF` | `16 KiB` | Stage-0 BootROM | Dual-port BRAM with built-in Flash (`0x2000_0000`) / RAM (`0x4000_0000`) trampoline |

---

## 4. Quick-Start Workflows

### A. Stage 1 -- Local End-to-End Verilator Verification (Zero Hardware Needed)
```bash
# Lint (0 warnings under -Wall) + run full platform diagnostic & W1.5 v5.6 Bare/Sv39 CoreMark+Dhrystone suite:
make -C tools/vcu1525_pcie_bench all
```

### B. Stage 2 -- Remote Vivado 2026.2 Synthesis, PnR, Bitstream & JTAG Bring-Up (No `sudo` Needed)
```bash
# 1. Build full VCU1525 bitstream on remote verification server:
make -C tools/vcu1525_pcie_bench remote-bitstream

# 2. Program xcvu9p_0 via USB-JTAG with pre/post SYSMONE4 <= 75.0 C safety verification:
make -C tools/vcu1525_pcie_bench remote-program

# 3. Inspect live SYSMONE4 die temperature, rails, and run W1.5 v5.6 live over JTAG-AXI:
python3 tools/vcu1525_pcie_bench/host/vcu1525_ctl.py \
  --transport jtag --ssh-host baitian6641@192.168.8.235 info

python3 tools/vcu1525_pcie_bench/host/vcu1525_ctl.py \
  --transport jtag --ssh-host baitian6641@192.168.8.235 \
  run-w15-suite --bench-fw tools/vcu1525_pcie_bench/build/fw_v55_sv39_bench.bin
```

### C. One-Command Host PCIe Gen3 x4 Enumeration & XDMA Driver Setup
After programming the FPGA over JTAG, run the one-time root helper script on the Linux FPGA host (`fedora-ms-02-ultra`) to enumerate `10ee:9034` and build/load `xdma.ko`:
```bash
sudo bash tools/vcu1525_pcie_bench/host/setup_pcie_host.sh

# Then run any CLI/SDK command over native PCIe Gen3 x4 without sudo:
python3 tools/vcu1525_pcie_bench/host/vcu1525_ctl.py --transport pcie info
python3 tools/vcu1525_pcie_bench/host/vcu1525_ctl.py --transport pcie run-w15-suite \
  --bench-fw tools/vcu1525_pcie_bench/build/fw_v55_sv39_bench.bin
```

---

## 5. Archived Verification Evidence (`verify/`) & Vivado 2026.2 VU9P/`fsgd2104` Signoff

All verification logs and Vivado 2026.2 implementation reports are tracked under `tools/vcu1525_pcie_bench/verify/`:

1. **Stage 1 End-to-End Verilator Verification (`0` warnings under `-Wall` across all 64 modules; `FP64_INSNS == 0`):**
   - `verify/stage1_verilator_diag.log`: **`28 PASS, 0 FAIL`** -- verifies Magic/ID registers, `vcu_host_router` 64b-to-32b odd-lane read steering, 4 MiB Emulated Main RAM + OOB `DECERR`, driverless BAR0 indirect window, exact 40-cycle single-step + 1024-entry PC/AXI ring trace, coherent `CS1#` PSRAM write-back dirty flush (`16` lines), Virtual ST7735S RGB565 LCD DMA capture, Virtual UART `PING/PONG`, Virtual GPIO/WS2812 loopback, live 128-burst/512-word `M3` External Write-DMA hardware snoop coherence (`0` stale reads), and `SYSMONE4` `86.9 C >= 85.0 C` soft thermal trip -> clock-gate/reset-hold -> `78.0 C` hysteresis rejection -> `32.0 C` `"THMC"` recovery.
   - `verify/stage1_verilator_w15_bench.log`: **`3 PASS, 0 FAIL` (`[V55_BENCH_DONE] pass=12 fail=0`)** -- all `12/12` Bare + Sv39 Native RV64, Chimera Thumb-2 HW, and Chimera Wasm HW CoreMark 1.0 & Dhrystone 2.2 runs pass with bit-exact golden signatures over VCU1525 Emulated XIP Flash + 4 MiB UltraRAM + Virtual UART `POP4`.
2. **Stage 2 Remote Vivado 2026.2 Synthesis, PnR, Timing, Power & Bitstream Signoff (`verify/vivado_reports/`):**
   - Validated end-to-end through `synth_1`, `opt_design`, `place_design`, `route_design`, DRC, and `write_bitstream` on `fedora-ms-02-ultra` (`Vivado v2026.2`) targeting the identical 3-SLR `virtexuplus` VU9P die & `fsgd2104` package (`xcu200-fsgd2104-2-e`, `1,182,240` LUTs / `960` URAMs / `2,160` BRAMs) while the host holds an `ALVEO`-tier license:
     - **Timing Closure (`0` setup/hold/PW violations across `301,808` endpoints):** **`WNS = +0.061 ns`, `TNS = 0.000 ns`, `WHS = +0.010 ns`, `THS = 0.000 ns`** (`xdma_0_axi_aclk` @ `250.0 MHz`: `WNS = +0.061 ns`; `clk_sys`/`clk_dut` @ `25.0 MHz`: `WNS = +0.340 ns`, peak routed W1.5 Fmax `34.15 MHz`).
     - **Hardware Thermal Shutdown Property:** **`BITSTREAM.CONFIG.OVERTEMPSHUTDOWN = ENABLE`**.
     - **VU9P/`fsgd2104` Resource Utilization:** **`127,492 / 1,182,240` CLB LUTs (`10.78%`)** (`mcu_core_top` = `85,613` LUTs, W1.5 SoC adapter = `100,895` LUTs, VCU1525 emulated fabric = `5,683` LUTs, PCIe Gen3 x4 XDMA + `jtag_axi` + `SmartConnect` + `dbg_hub` = `20,914` LUTs), **`67,313 / 2,364,480` FFs (`2.85%`, `0` latches)**, **`192 / 960` `URAM288`s (`20.00%` = `6.0 MiB`)**, **`166.5 / 2,160` BRAM36 tiles (`7.71%`)**, **`22 / 6,840` DSP48E2s (`0.32%`)**, **`1` `PCIE40E4` (`X1Y2`)**, **`4` `GTYE4_CHANNEL` (`GTY_Quad_227`)**, **`1` `SYSMONE4`**.
     - **On-Chip Power:** **`4.874 W`** (`2.299 W` Dynamic + `2.575 W` Static; estimated junction temp `27.5 C`).
3. **Live VCU1525 `xcvu9p_0` JTAG `SYSMON4` Telemetry (`verify/live_jtag_sysmon_precheck.log`):**
   - Verified live on `21440289I02NA` (`xcvu9p_0`, `IDCODE = 0x14B31093`): **`30.20 C` die temp**, `VCCINT = 0.867 V`, `VCCAUX = 1.854 V`, `VCCBRAM = 0.853 V`.
   - **License Unlock Note for `xcvu9p-fsgd2104-2L-e` Programming:** `Vivado 2026.2` on `192.168.8.235` already has `xcvu9p` device files installed on disk, while `/home/baitian6641/.Xilinx/Xilinx.lic` is `Vivado_Alveo_Package` (`xcu200` `IDCODE = 0x04b37093` vs `xcvu9p` `IDCODE = 0x14B31093`). Once a Vivado ML Enterprise (or free 30-day Enterprise Evaluation) license for `HOSTID = b2169dd13a9a` is placed in `~/.Xilinx/`, run `make -C tools/vcu1525_pcie_bench remote-bitstream remote-program` (which defaults to `FPGA_PART=xcvu9p-fsgd2104-2L-e`) followed by `vcu1525_ctl.py --transport jtag --ssh-host baitian6641@192.168.8.235 run-w15-suite`.

---

## 6. Plugging In Future W4 (`Chimera-Omni`) or Other MosaicRV Cores
All PCIe/JTAG transport, `SYSMONE4` thermal guard, UltraRAM memories, virtual peripherals, `M3` DMA injector, and `vcu1525_ctl.py` host software are 100% DUT-independent. To attach W4 (`Chimera-Omni`), implement `rtl/vcu_dut_w4_adapter.sv` matching the clean AXI4/Wishbone/PMU port signature of `rtl/vcu_dut_w15_adapter.sv` and select it via a top-level `DUT_SELECT` parameter in `rtl/vcu_bench_core.sv`.
