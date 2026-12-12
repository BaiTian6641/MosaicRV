# Tang Console 138K — Mini Mosaic RV v4.4 (W1.5-Chimera-MCU Wave A Zero-Dark-Silicon Showcase)

Full-featured **W1.5-Chimera-MCU v4.4 (Wave A: Phase P0 + Phase P1)** SoC running live on physical **Sipeed Tang Console 138K** (`GW5AST-LV138PG484AC1/I0`, **`12.500 MHz`** exact via `ODIV0=100`, **5/5 clocks TRUE `0.000 ns` Setup & Hold TNS**, real `1 GiB` physical DDR3, permanent `Winbond W25Q64` Hardware SPI Flash XIP + **`32 KiB` Hardware XIP Cache & Autonomous Next-Line Prefetcher** + `32 KiB` L1 I-Cache, **Split-Channel `SoC_IPs` AXI4 Smart Hub**, **Zero-Miss-Overhead Tightly-Coupled Core-Internal `2 KiB` Canonical `mosaic_tile_l0`**, **Shared Native+Guest 9-BSRAM `u_bpu`**, **Unlocked Guest Dual-Issue Pipe-0 + Pipe-1 Canonical `mosaic_alu` (`RV64IMACB + Zicond`) + 4R2W LVT BSRAM RF**, **Hardware IEEE-754 `FP32 / FP16 / BF16` VPU (`VEC_FP64_MODE=0`, `vputest 6/6 PASS`)**, unmodified upstream **FreeRTOS-Kernel (MIT)**, **upstream `wasm3` (MIT)**, **2-Way `2048`-Entry Paired `Chimera-DµC` (`20` BSRAMs) + 2-Wide Streamed Chimera-Nano HW Wasm & ARM Thumb-2 (`R01 == 0`)**, and a real **WebAssembly Game Boy Advance Emulator**).

## Key Documentation & Artifacts

- **Live Silicon Benchmark & Stress Report:** [`docs_demo/V4_BENCHMARK_REPORT.md`](docs_demo/V4_BENCHMARK_REPORT.md)
- **Complete W1.5-Chimera-MCU Architecture Specifications & 4 ISSCC/HotChips SVGs:** [`docs/arch/README.md`](docs/arch/README.md)
  - [`docs/arch/W1_MCU_FRAMEWORK_SPEC.md`](docs/arch/W1_MCU_FRAMEWORK_SPEC.md)
  - [`docs/arch/CHIMERA_SHARED_BACKEND_MICROCODE_SPEC.md`](docs/arch/CHIMERA_SHARED_BACKEND_MICROCODE_SPEC.md)
  - [`docs/arch/MEMORY_XIP_CACHE_SPEC.md`](docs/arch/MEMORY_XIP_CACHE_SPEC.md)
- **Raw Live Physical Silicon CSV Datasets (7 files):** [`results/csv/`](results/csv/)
  - `coremark_dhrystone_4way.csv`, `native_l0_ablation.csv`, `multi_isa_wasm_thumb2_native.csv`, `cache_stress_sweep.csv`, `freertos_realtime_bench.csv`, `security_injection_matrix.csv`, `gba_wasm_ultimate_stress.csv`
- **Publication-Grade SVG Charts (6 files, `0` OOB / `0` Overlaps):** [`results/charts/`](results/charts/)
  - `chart1_coremark_dhrystone_4way.svg` .. `chart6_security_and_gba_summary.svg`
- **Verbatim Evidence Logs & Gowin STA Reports:** [`results/evidence/`](results/evidence/)
  - `gowin_v4_sta.tr`, `gowin_v4_pnr.rpt.txt`, `gowin_v4_syn_rsc.xml`, `uart_live_silicon.log`

## Quick Highlights (Live Physical Tang Console 138K @ `12.500 MHz`, `ODIV0=100`, v4.4 Wave A)

- **Official Gowin EDA P&R:** `98,109 / 138,240` Logic (`71%`), CLS `60,099 / 69,120` (`87%`), `32,504` FFs (`24%`), **`0` latches**, **`0` unrouted nets**, `242 / 340` BSRAM (`72%`), **`20 / 298` Hard DSP (`7%`)**, **5/5 clocks TRUE `0.000 ns` Setup & Hold TNS** (`Actual Fmax = 13.055 MHz` vs `12.500 MHz` target; routed in `4m42s`, `5.04 MiB` compressed `.bin`).
- **Split-Channel AXI4 Smart Hub + Hardware XIP Cache & Prefetcher:** `26,069,112` AXI4 transactions (`0` errors, `0` timeouts); `32 KiB` L1 I-Cache (`99.8%` hit rate) + `32 KiB` Hardware XIP Cache (`98.7%` hit rate, `80.3%` autonomous next-line prefetcher hit rate) serving both I-Side and D-Side `.rodata` from external `Winbond W25Q64` (`0x2060_0000`).
- **EEMBC CoreMark 1.0 (`0xE9F5E7141FD78E3A`, `L2_LAT=5`):**
  - **W1.5-MCU Native (`RV64IMACB + Zicond`, `-O3`):** **`4.263 CoreMark/MHz`** (**`IPC = 1.128`**, `1,172,798` cyc)
  - **Baseline Native (`RV64IMAC`, `-O2`, `L0=ON`):** **`3.389 CoreMark/MHz`** (**`IPC = 1.121`**, **`2.98×`** speedup over `L0=OFF` `1.136 CM/MHz`!)
  - **Chimera HW Thumb-2 (`R01==0`):** **`1.230 CM/MHz`** (**`+38.7%`** vs v4.3, **`14.64×`** vs `wasm3`, **`98.37%`** UOC hit, `90.36%` shared guest BPU!) | **Chimera HW Wasm:** **`0.866 CM/MHz`** (**`+58.9%`** vs v4.3, **`10.31×`** exec / **`9.97×`** total vs `wasm3`, **`99.05%`** UOC hit, `94.87%` shared guest BPU, `0 B` heap) | **`wasm3` MIT:** `0.084 CM/MHz` (`181.6 KiB` heap).
- **Dhrystone 2.2 (`0x6B705F33111484FF`):** **`1.118 DMIPS/MHz`** (`-O3`, `IPC = 0.961`) / **`1.082 DMIPS/MHz`** (`-O2`, `IPC = 0.935`, **`2.25×`** L0 speedup) | **Chimera HW Wasm:** **`0.259 DMIPS/MHz`** (**`+40.0%`** vs v4.3, **`12.95×`** vs `wasm3`, `97.51%` guest BPU, `98.43%` UOC) | **Chimera HW Thumb-2:** **`0.215 DMIPS/MHz`** (**`+39.6%`** vs v4.3, **`10.75×`** vs `wasm3`, **`99.63%`** UOC!).
- **Zero-Overhead 3-Tier Memory Hierarchy (`cachebench` & `l0bench`):** Tightly-coupled EX→MEM canonical `2 KiB` `mosaic_tile_l0` achieves **`1.12 cyc/op`** (`<= 2 KiB`), **`12.12 cyc/op`** (`3–64 KiB` — **`0.00 cyc/op` overhead vs `T2`!**), and **`17.14 cyc/op`** (`128 KiB–1 MiB` — **`0.00 cyc/op` overhead vs `T2`!**), plus `[L0BENCH ISOLATION] dom1_hit=32 xdom_stale_hits=0 auto_inv=1 scrubs=4 PASS`!
- **Hardware IEEE-754 `FP32 / FP16 / BF16` VPU (`VEC_FP64_MODE=0`):** Shares `4× MULTALU27X18` DSPs (`+0` extra DSPs!), single-rounding `vfmacc` FMA, all 5 `frm` rounding modes, strict masked/`vstart`/tail `fflags` suppression, FP64 cleanly traps `mcause=2` — **`vputest` 6/6 PASS** (`f1_vmerge=1`, `f2_mask_bus=1`, `f3_vstart=1`, `f4_vill=1`, `f5_vfp32_fma=1`, `f6_vfp16=1`) on live silicon!
- **2-Wide Paired Chimera-Nano 3D Cube, Multi-ISA Thumb-2 & Real GBA Emulator (`gba_emu.wasm`):** 3D Cube HW Wasm drops **`1.58×–1.71×`** to **`619,520 cyc`** (`562,433 cyc` in `l0bench T3`, `20–22 FPS`, **`14.1×`** vs `wasm3`, **`29.1×`** vs SW interpreter, `0xEBC79F04` V8-exact); Thumb-2 `fib25` (`4,423 cyc`) beats native RV64 (`4,516 cyc`); GBA `thumb.gba` (`11,196` insns, `r7=0`, `0x7CB92381`, **`19.24M` cyc**, **`+48.5%`** fewer cycles vs v4.3, `98.56%` UOC, `97.98%` guest BPU) and `hello.gba` (`9,677` insns, `r7=0`, `0x9FBB1937`, **`17.81M` cyc**, **`+53.2%`** fewer cycles vs v4.3, `98.71%` UOC, `98.19%` guest BPU) run bit-exact vs Node.js V8 with `0 B` canary corruption.
- **Real-Time FreeRTOS-Kernel (MIT, `1 kHz`):** Idle ISR jitter avg `19.84 µs` / max `20.80 µs`; under live Wasm load avg `20.88 µs` / max `29.60 µs`; `taskYIELD` exact deterministic **`554` cycles (`44.32 µs`, 0-cycle spread)**.

## Build, Verify, Flash & Re-Collect

```bash
# 1. Lint, Governance (R01 == 0), Firmware, XIP Image & Full 9-Phase Co-Sim (44/44 PASS)
make lint && make r01 && make fw && make flash-img
make sim-ddr3-cdc && make sim && make synth

# 2. Official Gowin EDA Synthesis & P&R (12.500 MHz, 5/5 Clocks 0.000 ns TNS)
/Applications/GowinIDE.app/Contents/Resources/Gowin_EDA/IDE/bin/gw_sh scripts/build_gowin_flash.tcl

# 3. Permanent Triple-Region Winbond W25Q64 Burn & Autonomous Cold Boot
./scripts/burn_flash.sh --flash --with-payload impl/pnr/tang_console_138k_v4.fs

# 4. Live Physical Silicon Data Collection (7 CSVs + 6 SVG Charts)
python3 -B tools/uart_bridge.py --port /dev/cu.usbserial-20250414201 --collect-all
python3 -B tools/gen_charts.py
```

## Runtime UART Shell Commands (`115200 8N1`)

`stats` · `vputest` · `bench` · `vpubench` · `thumb2bench` · `cmbench` · `cachebench` · `rtbench` · `showdown` · `gbabench` · `l0bench` · `l0 on|off` · `l2 on|off|flush` · `l2lat <0..15>` · `lcd_off <col> <row> [bgr]` · `help`
