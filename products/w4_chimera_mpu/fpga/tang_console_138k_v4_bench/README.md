# Tang Console 138K — Mini Mosaic RV v4.3 (W1-Chimera-MCU Silicon Showcase)

Full-featured **W1-Chimera-MCU v4.3** SoC running live on physical **Sipeed Tang Console 138K** (`GW5AST-LV138PG484AC1/I0`, **`20.833 MHz`** exact via `ODIV0=60`, **5/5 clocks `0.000 ns` Setup & Hold TNS**, real `1 GiB` physical DDR3, permanent `Winbond W25Q64` Hardware SPI Flash XIP + **`32 KiB` Hardware XIP Cache & Autonomous Next-Line Prefetcher** + `32 KiB` L1 I-Cache, **Split-Channel `SoC_IPs` AXI4 Smart Hub**, **Zero-Miss-Overhead Tightly-Coupled Core-Internal `2 KiB` Canonical `mosaic_tile_l0`**, **Dual-Issue Pipe-0 + Pipe-1 Canonical `mosaic_alu` (`RV64IMACB + Zicond`)**, **Hardware IEEE-754 `FP32 / FP16 / BF16` VPU (`VEC_FP64_MODE=0`, `vputest 6/6 PASS`)**, unmodified upstream **FreeRTOS-Kernel (MIT)**, **upstream `wasm3` (MIT)**, **2-Way `2048`-Entry Folded-Hash UOC + Streamed Pipelined Chimera-Nano HW Wasm & ARM Thumb-2 (`R01 == 0`)**, and a real **WebAssembly Game Boy Advance Emulator**).

## Key Documentation & Artifacts

- **Live Silicon Benchmark & Stress Report:** [`docs_demo/V4_BENCHMARK_REPORT.md`](docs_demo/V4_BENCHMARK_REPORT.md)
- **Complete W1-Chimera-MCU Architecture Specifications & 4 ISSCC/HotChips SVGs:** [`docs/arch/README.md`](docs/arch/README.md)
  - [`docs/arch/W1_MCU_FRAMEWORK_SPEC.md`](docs/arch/W1_MCU_FRAMEWORK_SPEC.md)
  - [`docs/arch/CHIMERA_SHARED_BACKEND_MICROCODE_SPEC.md`](docs/arch/CHIMERA_SHARED_BACKEND_MICROCODE_SPEC.md)
  - [`docs/arch/MEMORY_XIP_CACHE_SPEC.md`](docs/arch/MEMORY_XIP_CACHE_SPEC.md)
- **Raw Live Physical Silicon CSV Datasets (7 files):** [`results/csv/`](results/csv/)
  - `coremark_dhrystone_4way.csv`, `native_l0_ablation.csv`, `multi_isa_wasm_thumb2_native.csv`, `cache_stress_sweep.csv`, `freertos_realtime_bench.csv`, `security_injection_matrix.csv`, `gba_wasm_ultimate_stress.csv`
- **Publication-Grade SVG Charts (6 files, `0` OOB / `0` Overlaps):** [`results/charts/`](results/charts/)
  - `chart1_coremark_dhrystone_4way.svg` .. `chart6_security_and_gba_summary.svg`
- **Verbatim Evidence Logs & Gowin STA Reports:** [`results/evidence/`](results/evidence/)
  - `gowin_v4_sta.tr`, `gowin_v4_pnr.rpt.txt`, `gowin_v4_syn_rsc.xml`, `uart_live_silicon.log`

## Quick Highlights (Live Physical Tang Console 138K @ `20.833 MHz`, `ODIV0=60`, v4.3)

- **Official Gowin EDA P&R:** `95,671 / 138,240` Logic (`70%`), `32,672` FFs (`24%`), **`0` latches**, **`0` unrouted nets**, `234 / 340` BSRAM (`69%`), **`20 / 298` Hard DSP (`7%`)**, **5/5 clocks TRUE `0.000 ns` Setup & Hold TNS** (`Actual Fmax = 20.835 MHz` vs `20.833 MHz` target; routed in 10m00s, `5.00 MiB` compressed `.bin`).
- **Split-Channel AXI4 Smart Hub + Hardware XIP Cache & Prefetcher:** `33,996,466` AXI4 transactions (`0` errors, `0` timeouts); `32 KiB` L1 I-Cache (`99.8%` hit rate) + `32 KiB` Hardware XIP Cache (`98.8%` hit rate, `81.1%` autonomous next-line prefetcher hit rate) serving both I-Side and D-Side `.rodata` from external `Winbond W25Q64` (`0x2060_0000`).
- **EEMBC CoreMark 1.0 (`0xE9F5E7141FD78E3A`, `L2_LAT=5`):**
  - **W1-MCU Native (`RV64IMACB + Zicond`, `-O3`):** **`4.272 CoreMark/MHz`** (**`IPC = 1.131`**, `1,170,148` cyc)
  - **Baseline Native (`RV64IMAC`, `-O2`, `L0=ON`):** **`3.390 CoreMark/MHz`** (**`IPC = 1.121`**, **`2.97×`** speedup over `L0=OFF` `1.142 CM/MHz`!)
  - **Chimera HW Thumb-2 (`R01==0`):** **`0.887 CM/MHz`** (**`9.54×`** vs `wasm3`, `1.36×` vs v4.2, **`98.24%`** UOC hit) | **Chimera HW Wasm:** **`0.545 CM/MHz`** (**`5.86×`** exec / **`7.02×`** total vs `wasm3`, `1.24×` vs v4.2, **`98.15%`** UOC hit, `0 B` heap) | **`wasm3` MIT:** `0.093 CM/MHz` (`181.6 KiB` heap).
- **Dhrystone 2.2 (`0x6B705F33111484FF`):** **`1.123 DMIPS/MHz`** (`-O3`, `IPC = 0.965`) / **`1.087 DMIPS/MHz`** (`-O2`, `IPC = 0.938`, **`2.26×`** L0 speedup) | **Chimera HW Wasm:** **`0.185 DMIPS/MHz`** (**`8.57×`** vs `wasm3`, **`2.19×`** vs v4.2, `98.28%` UOC hit) | **Chimera HW Thumb-2:** **`0.154 DMIPS/MHz`** (**`7.15×`** vs `wasm3`, **`3.50×`** vs v4.2, **`99.63%`** UOC hit!).
- **Zero-Overhead 3-Tier Memory Hierarchy (`cachebench`):** Tightly-coupled EX→MEM canonical `2 KiB` `mosaic_tile_l0` (now prioritizing EX/MEM lookups over deferred fills + 0-stall fill-hit forwarding) achieves **`1.12 cyc/op`** (`<= 2 KiB`), **`12.12–12.13 cyc/op`** (`3–64 KiB` — **`0.00 cyc/op` overhead vs `T2 = 12.12`!**), and **`21.33 cyc/op`** (`128 KiB–1 MiB` — **`0.00 cyc/op` overhead vs `T2 = 21.33`!**).
- **Hardware IEEE-754 `FP32 / FP16 / BF16` VPU (`VEC_FP64_MODE=0`):** Shares `4× MULTALU27X18` DSPs (zero extra DSPs!), single-rounding `vfmacc` FMA, all 5 `frm` rounding modes, strict masked/`vstart`/tail `fflags` suppression, FP64 cleanly traps `mcause=2` — **`vputest` 6/6 PASS** (`f1_vmerge=1`, `f2_mask_bus=1`, `f3_vstart=1`, `f4_vill=1`, `f5_vfp32_fma=1`, `f6_vfp16=1`) on live silicon!
- **Streamed Chimera-Nano 3D Cube, Multi-ISA Thumb-2 & Real GBA Emulator (`gba_emu.wasm`):** 3D Cube HW Wasm completes in **`979,052 cyc`** (`21 FPS`, **`8.08×`** vs `wasm3`, **`16.85×`** vs SW interpreter, `0xEBC79F04` V8-exact); Thumb-2 `fib25` leaps **`6.05×`** (`19,909 → 3,289 cyc`, just `1.23×` of native RV64!); GBA `thumb.gba` (`11,196` insns, `r7=0`, `0x7CB92381`, **`8,167 IPS`**, **`1.77×`** vs v4.2, `97.62%` UOC hit) and `hello.gba` (`9,677` insns, `r7=0`, `0x9FBB1937`, **`7,391 IPS`**, **`1.72×`** vs v4.2, `97.69%` UOC hit) run bit-exact vs Node.js V8 with `0 B` canary corruption.
- **Real-Time FreeRTOS-Kernel (MIT, `1 kHz`):** Idle ISR jitter avg `11.62 µs` / max `12.77 µs`; under live Wasm load avg `12.67 µs` / max `19.44 µs`; `taskYIELD` exact deterministic **`515` cycles (`24.72 µs`, 0-cycle spread)**.

## Build, Verify, Flash & Re-Collect

```bash
# 1. Lint, Governance (R01 == 0), Firmware, XIP Image & Full 9-Phase Co-Sim (44/44 PASS)
make lint && make r01 && make fw && make flash-img
make sim-ddr3-cdc && make sim && make synth

# 2. Official Gowin EDA Synthesis & P&R (20.833 MHz, 5/5 Clocks 0.000 ns TNS)
/Applications/GowinIDE.app/Contents/Resources/Gowin_EDA/IDE/bin/gw_sh scripts/build_gowin_flash.tcl

# 3. Permanent Triple-Region Winbond W25Q64 Burn & Autonomous Cold Boot
./scripts/burn_flash.sh --flash --with-payload impl/pnr/tang_console_138k_v4.fs

# 4. Live Physical Silicon Data Collection (7 CSVs + 6 SVG Charts)
python3 -B tools/uart_bridge.py --port /dev/cu.usbserial-20250414201 --collect-all
python3 -B tools/gen_charts.py
```

## Runtime UART Shell Commands (`115200 8N1`)

`stats` · `vputest` · `bench` · `vpubench` · `thumb2bench` · `cmbench` · `cachebench` · `rtbench` · `showdown` · `gbabench` · `l0bench` · `l0 on|off` · `l2 on|off|flush` · `l2lat <0..15>` · `lcd_off <col> <row> [bgr]` · `help`
