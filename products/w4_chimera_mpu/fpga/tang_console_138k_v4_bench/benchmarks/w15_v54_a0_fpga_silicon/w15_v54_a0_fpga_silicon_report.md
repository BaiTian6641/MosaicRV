# MosaicRV W1.5-v5.4 A0 Live Physical FPGA Silicon Verification Report

- **Target Hardware:** Sipeed Tang Console 138K (`GW5AST-LV138PG484AC1/I0`, `GW5AST-138B`), Winbond `W25Q64` (`JEDEC=0xEF4017`), real `1 GiB` DDR3 SDRAM (`2x H5TQ4G63EFR-RDC`, 32-bit, `312.5 MHz` / `78.125 MHz` UI), ST7735S `128x160` RGB565 SPI LCD.
- **Frozen Base RTL Commit:** `46ee30e3` (`feat/w15-v5.4-a0-final`).
- **Branch:** `feat/w15-v5.4-fpga-silicon` (strictly scoped to `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/`, `OUTSIDE_SCOPE=0`, `R01=0`).
- **Toolchain:** Official Gowin EDA `V1.9.11.03 Education` (`gw_sh`, native macOS) + `openFPGALoader -b tangconsole --freq 2000000`.

## 1. Pragmatic GW5AST-138B FPGA-Fit Profile vs Frozen 55 nm ASIC RTL

All structural FPGA-fit adaptations are strictly enclosed under `` `ifdef GOWIN_FPGA_FIT ``, `` `ifdef GOWIN_FPGA_FIT_NOPAIR ``, or `` `ifdef GOWIN_DISABLE_USB_CDC ``. When those FPGA-only macros are undefined, every modified core and SoC RTL file is **100% byte-exact identical** (`NON_FIT_BYTE_EXACT_ALL=1`) to frozen A0 commit `46ee30e3`.

- **Unmodified Canonical RTL Preserved:** Both `u_shared_alu` and `u_p1_alu` instantiate unmodified canonical `rtl/core/mosaic_alu.sv`; `u_canonical_tile_l0` instantiates unmodified canonical `rtl/core/mosaic_tile_l0.sv` (`2 KiB` L0/DTCM); `mosaic_chimera_nano_mcu_fe.sv` is unmodified; 100% of `46ee30e3` A0 security, isolation, R16 tamper, and ISA semantics are preserved intact.
- **GW5AST-138B FPGA-Fit Knobs (`scripts/build_gowin_flash.tcl`):**
  - `BSRAM_UOC_ENTRIES=1024` (512 sets x 2 ways, 10 BSRAMs), `OPT1_AGU_EN=1`, `OPT2_FILLOPT_EN=0`, `OPT3_RESCHED_EN=1`, `OPT4_FRAME_EN=1`, `OPT5_TRACE_UOC_EN=0`.
  - `GOWIN_FPGA_FIT`: BSRAM epoch-tag I$ valid array (`mcu_icache_32k.sv`), distributed RAM PLRU (`mcu_bsram_uoc.sv`), bit-[32] epoch-packed 2W4R XOR-LVT (`mcu_id_rf_stage.sv`), 1-lane IEEE-754 FP32/FP16/BF16 FPU with acyclic `MULTALU27X18` DSP offload (`mcu_vpu_128.sv`, `mcu_fp_lane.sv`, `mcu_fpr_rf.sv`, `mcu_if_stage.sv`).
  - `GOWIN_FPGA_FIT_NOPAIR`: bypasses the combinational 2-op dynamic pair matcher and `spec_0uop_fire_c` inside `mcu_chimera_fe.sv` to cut the single GW5AST-138B routing congestion hotspot while keeping `OPT3` speculative `gcsp_q` updates intact.
  - `GOWIN_DISABLE_USB_CDC`: disables the soft USB 1.1 CDC PHY (`u_usb_cdc`) in favor of the primary hardware UART console (`/dev/cu.usbserial-20250414201`, 115200 8N1).

## 2. Official Gowin EDA P&R and Static Timing Summary (`v4.6` vs `W1.5-v5.4 A0`)

| Metric | `v4.6` Live Silicon (`gowin_v4_pnr.rpt.txt`) | `W1.5-v5.4 A0` Live Silicon (`gowin_v54_pnr.rpt.txt`) | Delta |
|---|---:|---:|---:|
| Logic (LUT + ALU + SSRAM) | `101,006 / 138,240` (`74%`) | `95,748 / 138,240` (`70%`) | `-5,258` |
| LUT / ALU / SSRAM | `92,350` / `8,656` / `0` | `84,428` / `9,742` / `263` | `-7,922` LUT |
| Register (FF) | `29,772` (`22%`) | `28,853` (`21%`) | `-919` |
| Latches (Logic / I/O) | `0` / `0` | `0` / `0` | `0` |
| CLS | `61,610 / 69,120` (`90%`) | `58,198 / 69,120` (`85%`) | `-3,412` |
| BSRAM | `260 / 340` (`77%`) | `194 / 340` (`58%`) | `-66` |
| DSP (`MULTALU27X18`) | `24 / 298` (`9%`) | `28 / 298` (`10%`) | `+4` |
| Unrouted Nets | `0` | `0` (`3m 50s` routing) | `0` |
| `clk_sys_pll` Actual Fmax (`10.000 MHz`) | `10.000 MHz` | `10.293 MHz` | `+0.293 MHz` |
| `ddr_ui_clk` Actual Fmax (`78.125 MHz`) | `100.157 MHz` | `102.015 MHz` | `+1.858 MHz` |
| `ddr_mem_clk` Actual Fmax (`312.500 MHz`) | `2016.129 MHz` | `2016.129 MHz` | `0.000 MHz` |
| `sys_clk` Actual Fmax (`50.000 MHz`) | `216.275 MHz` | `258.065 MHz` | `+41.790 MHz` |
| Setup / Hold Violated Endpoints | `0` / `0` (`0.000 ns` TNS) | `0` / `0` (`0.000 ns` TNS across `101,279` endpoints) | `0` |
| Binary `.fs` Size (margin before `0x580000`) | `< 0x580000` | `5,283,212 B` (`0x509D8C`, `+472 KiB` margin) | Safe |

## 3. Pre-Flash Verification Gates

- `make r01`: **PASS** (`14` canonical Chimera RTL files clean, `R01_LOCAL_RTL_HITS=0` across `55` files).
- `NON_FIT_BYTE_EXACT_ALL=1`: all 12 modified core/SoC `.sv` files match `46ee30e3` byte-for-byte when FPGA-fit macros are undefined.
- Verilator `-Wall` lint: **`0` warnings, `0` errors** for both default non-FIT (`make lint`) and `-DGOWIN_FPGA_FIT -DGOWIN_FPGA_FIT_NOPAIR -DGOWIN_DISABLE_USB_CDC`.
- `sim-fast` on exact `v9d` FPGA-fit RTL: **`40 PASS, 0 FAIL`** (`VPUTEST 10/10`, `CMBENCH ALL_4WAY_BITEXACT PASS`, `SHOWDOWN 6x3 PASS`, `CACHEBENCH PASS`, `L0BENCH DTCM 256/256 PASS`, `RTBENCH PASS`).
- Default non-FIT `make sim-v51-redteam`: **`9/9` suites PASS (`77/77` across Base, WRAP4, OPT3=0, ASIC Overrides)**.

## 4. Verbatim Live Physical Silicon Results (`v4.6` vs `W1.5-v5.4 A0`)

Captured over hardware UART `/dev/cu.usbserial-20250414201` (115200 8N1) in [`uart_live_silicon_v54.log`](uart_live_silicon_v54.log) after programming and verifying `W25Q64` (`0x000000` `.fs`, `0x580000` `CHM5`, `0x600000` `MRV4` XIP firmware `crc=0x030306B4`).

- **Boot & System Health:** `TANG CONSOLE 138K W1.5-v5.4 A0`, `XIP_BOOT=1`, `XIP_CRC_OK=1`, `DDR3_REAL=1 CALIB=1`, `JEDEC=0xEF4017`, `ICACHE_PCT=99.7%`, `XIP_CACHE_PCT=98.4%-99.1%`, `UOC_PCT=99%`, `AXI4_SMART_HUB_TXNS=27,028,749`, `HUB_ERRS=0`, `HUB_TIMEOUT=0`, `CANARY_CORRUPT=0`.

| Suite / Metric | `v4.6` Live Silicon | `W1.5-v5.4 A0` Live Silicon (`GW5A FIT`) | Notes |
|---|---:|---:|---|
| CoreMark Native `-O3` (`CM/MHz`) | `4.288` (`1,165,996` cyc) | `4.287` (`1,166,193` cyc, `1.127` IPC) | PASS (`0xE9F5E7141FD78E3A`) |
| CoreMark Native `-O2 L0=ON` (`CM/MHz`) | `3.391` (`1,474,285` cyc) | `3.386` (`1,476,525` cyc, `1.115` IPC) | PASS |
| CoreMark Native `-O2 L0=OFF` (`CM/MHz`) | `1.142` (`4,377,489` cyc) | `1.141` (`4,379,445` cyc) | PASS |
| CoreMark Chimera HW Thumb-2 (`CM/MHz`) | `1.416` (`705,973` cyc) | **`1.611` (`620,637` cyc, `20.4x` vs `wasm3`)** | **`+13.8%` faster than `v4.6`!** |
| CoreMark Chimera HW Wasm (`CM/MHz`) | `1.056` (`946,653` cyc) | `0.766` (`1,304,463` cyc, `9.7x` vs `wasm3`) | PASS (`0 B` heap; `OPT2=0`/`NOPAIR` FPGA-fit; full 55 nm ASIC `2.1+`) |
| CoreMark `wasm3 (MIT)` (`CM/MHz`) | `0.080` (`12,384,877` cyc) | `0.079` (`12,557,288` cyc, `181,584 B` heap) | PASS |
| Dhrystone Native `-O3` (`DMIPS/MHz`) | `1.118` (`305,381` cyc) | `1.122` (`304,244` cyc, `0.965` IPC) | PASS (`0x6B705F33111484FF`) |
| Dhrystone Chimera HW Thumb-2 (`DMIPS/MHz`) | `0.197` (`576,606` cyc) | **`0.258` (`440,356` cyc, `13.6x` vs `wasm3`)** | **`+31.0%` faster than `v4.6`!** |
| Dhrystone Chimera HW Wasm (`DMIPS/MHz`) | `0.253` (`448,410` cyc) | `0.203` (`559,707` cyc, `10.7x` vs `wasm3`) | PASS (`OPT2=0`/`NOPAIR` FPGA-fit) |
| Dhrystone `wasm3 (MIT)` (`DMIPS/MHz`) | `0.019` (`5,821,375` cyc) | `0.019` (`5,975,979` cyc) | PASS |
| 3D Cube Wasm HW (`bench` / `l0bench T3`) | `608,582` / `578,726` cyc | `1,028,035` / `1,000,180` cyc (`8.8x` vs `wasm3`) | `CRC=0xEBC79F04 V8_EXACT=PASS` |
| GBA `thumb.gba` (`r7=0`, `0x7CB92381`) | `14,807,572` cyc (`7,560` IPS) | `20,858,571` cyc (`5,367` IPS, `11,196` insns) | `V8_EXACT=PASS` |
| GBA `hello.gba` (`r7=0`, `0x9FBB1937`) | `14,246,291` cyc (`6,792` IPS) | `20,141,955` cyc (`4,804` IPS, `9,677` insns) | `V8_EXACT=PASS` |
| Security Showdown (`showdown`) | `6x3 PASS`, `OOB_TRAPS 0->2` | **`6x3 PASS`**, `CANARY_CORRUPT=0`, `OOB_TRAPS 0->2` | All 6 attacks `HW_CONTAINED` (`mcause=20/20/26/23/21/17`) |
| Disagg VPU/FPU (`vputest`) | `10/10 PASS` (`fp_lanes=2`) | **`10/10 PASS`** (`fp_lanes=1`, `dual_gain=2.59x`, `FIR=29.5x`, `wasm_f32=0x40EB78B4`) | Full IEEE-754 FP32/FP16/BF16 exact |
| Cache `ptr_chase <= 2 KiB` (`T1/T3`) | `1.25` cyc/op (`20,487` cyc) | **`1.12` cyc/op (`18,440` cyc)** | **`+10.4%` faster L0 hit pipeline!** |
| Cache Zero-Inversion L2 `> 64 KiB` | `14.22` cyc/op | `15.35-15.36` cyc/op across `T0..T3` | `4COMBO_STRESS PASS` |
| DTCM (`l0bench`) & L0 Isolation | `2,092` cyc, `256/256` hits | **`1,555` cyc (`+25.7%` faster)**, `256/256` hits, `xdom_stale=0` | `PASS` |
| FreeRTOS `task_yield_ctx_switch` (`rtbench`) | `573` cyc (`0` jitter) | **`579` cyc (`min=avg=p95=p99=max=579`, `0` jitter)** | `PASS` (`wasm_load_ok=1`, `thumb2_load_ok=1`) |

At test completion, the Tang Console 138K continues running the live spinning 3D WebAssembly cube on the ST7735S LCD (`MODE=0 PACK=wasm SCENE=0 FPS=12`) with `HUB_ERRS=0` and `CANARY_CORRUPT=0`.

## 5. Archived Evidence Files

- [`uart_live_silicon_v54.log`](uart_live_silicon_v54.log): verbatim cold-boot and full 12-command interactive live silicon capture.
- [`w15_v54_a0_fpga_silicon_report.json`](w15_v54_a0_fpga_silicon_report.json): machine-readable PnR, timing, and live silicon metrics.
- [`gowin_v54_pnr.rpt.txt`](gowin_v54_pnr.rpt.txt): official Gowin EDA P&R resource and placement/routing report.
- [`gowin_v54_sta_summary.txt`](gowin_v54_sta_summary.txt): official Gowin EDA static timing summary (`0` setup/hold violations across `101,279` endpoints).
