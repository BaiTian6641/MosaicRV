# Tang Console 138K — Mini Mosaic RV v4 (W1-Chimera-MCU Silicon Showcase)

Full-featured **W1-Chimera-MCU** SoC running live on physical **Sipeed Tang Console 138K** (`GW5AST-LV138PG484AC1/I0`, `25.000 MHz` exact, **5/5 clocks `0.000 ns` Setup & Hold TNS**, real `1 GiB` physical DDR3, permanent `Winbond W25Q64` Hardware SPI Flash XIP + `32 KiB` L1 I-Cache, unmodified upstream **FreeRTOS-Kernel (MIT)**, **upstream `wasm3` (MIT)**, **Chimera-Nano HW Wasm & ARM Thumb-2 (`R01 == 0`)**, and a real **WebAssembly Game Boy Advance Emulator**).

## Key Documentation & Artifacts

- **Live Silicon Benchmark & Stress Report:** [`docs_demo/V4_BENCHMARK_REPORT.md`](docs_demo/V4_BENCHMARK_REPORT.md)
- **Complete W1-Chimera-MCU Architecture Specifications & 4 ISSCC/HotChips SVGs:** [`docs/arch/README.md`](docs/arch/README.md)
  - [`docs/arch/W1_MCU_FRAMEWORK_SPEC.md`](docs/arch/W1_MCU_FRAMEWORK_SPEC.md)
  - [`docs/arch/CHIMERA_SHARED_BACKEND_MICROCODE_SPEC.md`](docs/arch/CHIMERA_SHARED_BACKEND_MICROCODE_SPEC.md)
  - [`docs/arch/MEMORY_XIP_CACHE_SPEC.md`](docs/arch/MEMORY_XIP_CACHE_SPEC.md)
- **Raw Live Physical Silicon CSV Datasets (7 files):** [`results/csv/`](results/csv/)
  - `coremark_dhrystone_4way.csv`, `native_l0_ablation.csv`, `multi_isa_wasm_thumb2_native.csv`, `cache_stress_sweep.csv`, `freertos_realtime_bench.csv`, `security_injection_matrix.csv`, `gba_wasm_ultimate_stress.csv`
- **Publication-Grade SVG Charts (6 files):** [`results/charts/`](results/charts/)
  - `chart1_coremark_dhrystone_4way.svg` .. `chart6_security_and_gba_summary.svg`
- **Verbatim Evidence Logs & Gowin STA Reports:** [`results/evidence/`](results/evidence/)
  - `gowin_v4_sta.tr`, `gowin_v4_pnr.rpt.txt`, `gowin_v4_syn_rsc.xml`, `uart_live_silicon.log`

## Quick Highlights (Live Physical Tang Console 138K @ `25.000 MHz`)

- **Official Gowin EDA P&R:** `72,728 / 138,240` Logic (`53%`), `28,148` FFs (`21%`), **`0` latches**, **`0` unrouted nets**, `174 / 340` BSRAM (`52%`), `32 / 298` Hard DSP (`11%`), **5/5 clocks `0.000 ns` Setup & Hold TNS**.
- **Hardware XIP + `32 KiB` L1 I-Cache:** `16 KiB` (`8 DPB`) Stage-0 BootROM verifies `MRV4` Castagnoli CRC-32C at `0x2060_0000` and jumps to XIP entry `0x2060_0040` (`99.9%` L1 I-Cache hit rate on physical silicon).
- **4-Way CoreMark 1.0 (`0xE9F5E7141FD78E3A`, `L2_LAT=5`):** Native RV64IMAC `0.651` CM/MHz (`+12.4%` from `2 KiB` canonical `mosaic_tile_l0` vs `0.579` L0=OFF) | Chimera HW Thumb-2 `0.251` CM/MHz (`9.7×` vs `wasm3`) | Chimera HW Wasm `0.131` CM/MHz (`5.1×` exec / `9.4×` total vs `wasm3`, `0 B` heap) | `wasm3` MIT `0.026` CM/MHz (`181.6 KiB` heap).
- **Real-Time FreeRTOS-Kernel (MIT, `1 kHz`):** Idle ISR jitter avg `12.44 µs` / max `14.40 µs`; under live Wasm load avg `16.24 µs` / max `20.44 µs` (`128/128` hardware guest preemptions); `taskYIELD` exact deterministic `939` cycles (`37.56 µs`).
- **Ultimate Wasm Stress Test (`gba_emu.wasm`):** Executes unmodified `jsmolka/gba-tests` `thumb.gba` (`11,196` insns, `r7=0`, `0x7CB92381`) and `hello.gba` (`9,677` insns, `r7=0`, `0x9FBB1937`) bit-exact vs Node.js V8 with `0 B` canary corruption (`wasm3` marked `N/A — Too slow for real-time SW Wasm emulation`).

## Build, Verify, Flash & Re-Collect

```bash
# 1. Lint, Governance (R01 == 0), Firmware, XIP Image & Full 9-Phase Co-Sim
make lint && make r01 && make fw && make flash-img
make sim-ddr3-cdc && make sim && make synth

# 2. Official Gowin EDA Synthesis & P&R (25.000 MHz, 5/5 Clocks 0.000 ns TNS)
/Applications/GowinIDE.app/Contents/Resources/Gowin_EDA/IDE/bin/gw_sh scripts/build_gowin_flash.tcl

# 3. Permanent Triple-Region Winbond W25Q64 Burn & Autonomous Cold Boot
./scripts/burn_flash.sh --flash --with-payload impl/pnr/tang_console_138k_v4.fs

# 4. Live Physical Silicon Data Collection (7 CSVs + 6 SVG Charts)
python3 -B tools/uart_bridge.py --port /dev/cu.usbserial-20250414201 --collect-all
python3 -B tools/gen_charts.py
```

## Runtime UART Shell Commands (`115200 8N1`)

`stats` · `vputest` · `bench` · `vpubench` · `thumb2bench` · `cmbench` · `cachebench` · `rtbench` · `showdown` · `gbabench` · `l0 on|off` · `l2 on|off|flush` · `l2lat <0..15>` · `lcd_off <col> <row> [bgr]` · `help`
