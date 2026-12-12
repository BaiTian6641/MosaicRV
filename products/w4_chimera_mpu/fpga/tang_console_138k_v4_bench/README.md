# Tang Console 138K — Mini Mosaic RV v4.5 (W1.5-Chimera-MCU Wave A+B Zero-Dark-Silicon Showcase)

Full-featured **W1.5-Chimera-MCU v4.5 (Wave A + Wave B: Phases P0–P3)** Mid-Performance IoT MCU SoC running live on physical **Sipeed Tang Console 138K** (`GW5AST-LV138PG484AC1/I0`, **`10.000 MHz`** exact via `ODIV0=125`, **5/5 clocks TRUE `0.000 ns` Setup & Hold TNS**, real `1 GiB` physical DDR3, permanent `Winbond W25Q64` Hardware SPI Flash XIP + **`32 KiB` Hardware XIP Cache & Autonomous Next-Line Prefetcher** + `32 KiB` L1 I-Cache, **Split-Channel `SoC_IPs` AXI4 Smart Hub**, **Hybrid `2+2 KiB` Canonical `mosaic_tile_l0` (`ENABLE_DTCM_MODE=1`, 1-cyc L0 + 0-miss deterministic Hard-RT DTCM)**, **Shared Native+Guest 9-BSRAM `u_bpu`**, **Unlocked Guest Dual-Issue Pipe-0 + Pipe-1 Canonical `mosaic_alu` (`RV64IMACBF + Zfh + Zfbfmin + Zicond`) + 4R2W LVT BSRAM RF**, **Disaggregated Dual-Lane IEEE-754 `VPU/FPU` (`8` Shared Hard DSPs, `2× FP32 FMA/cyc`, Independent `32×64b` NaN-Boxed FPR + 32-bit In-Order Scoreboard + Non-Blocking SRT-4 `FDIV/FSQRT`, honest `MISA=0x8000000000001127`, `vputest 10/10 PASS`)**, **Zero-Dark-Silicon Power Gating (`u_icg_warm_root`, `u_icg_vpu_fp`, SRAM Sleep)**, unmodified upstream **FreeRTOS-Kernel (MIT)**, **upstream `wasm3` (MIT)**, **2-Way `2048`-Entry Paired `Chimera-DµC` (`20` BSRAMs) + 2-Wide Streamed Chimera-Nano HW Wasm (`i32/i64/f32/v128`) & ARM Thumb-2 (`R01 == 0`)**, and a real **WebAssembly Game Boy Advance Emulator**).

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
- **Verbatim Evidence Logs, 55 nm PPA & Gowin STA Reports:** [`results/evidence/`](results/evidence/)
  - `gowin_v4_sta.tr`, `gowin_v4_pnr.rpt.txt`, `gowin_v4_syn_rsc.xml`, `uart_live_silicon.log`, `w15_55nm_ppa.json`

## Quick Highlights (Live Physical Tang Console 138K @ `10.000 MHz`, `ODIV0=125`, v4.5 Wave B)

- **Official Gowin EDA P&R:** `100,767 / 138,240` Logic (`73%`), CLS `61,293 / 69,120` (`89%`), `33,882` FFs (`25%`), **`0` latches**, **`0` unrouted nets**, `259 / 340` BSRAM (`77%`), **`24 / 298` Hard DSP (`9%`, `274` DSPs free!)**, **5/5 clocks TRUE `0.000 ns` Setup & Hold TNS** (`Actual Fmax = 10.754 MHz` vs `10.000 MHz` target; `5.02 MiB` raw bitstream `< 5.50 MiB`).
- **Disaggregated Dual-Lane IEEE-754 VPU/FPU + Architectural Scalar FPU (`RV64F + Zfh + Zfbfmin` + Wasm `f32.*`, `vputest 10/10 PASS`):**
  - Eliminates Dark FP Silicon (D4): `2× mcu_fp_lane` (`8× MULTALU27X18` DSPs) + `1×` shared non-blocking SRT-4 `mcu_fp_divsqrt` + independent `32×64b` NaN-boxed FPR (`mcu_fpr_rf.sv`) + 32-bit in-order FP scoreboard (ZERO OoO!) + full `mstatus.FS/VS/SD` & `fcsr/frm/fflags` + honest `MISA=0x8000000000001127` (`F=1, B=1, V=0`).
  - Live silicon `[FPUTEST_BENCH]`: **`3.68×`** Disaggregated Dual-Lane FP speedup (`dep32_cyc=140` vs `dual32_cyc=38`, `fp_dual2=20` dual-FP32 FMA cycles + `fp_dual_mix=5` `FLW/Int + FP` overlap + `nb_div_cyc=49`), **`31.4×–31.9×`** 64-tap FP32 FIR speedup over soft-float (`107,118–108,760` vs **`3,407` cyc**), and hardware W3C Wasm `f32.*` (`R01==0`, `6,953` cyc warm, bit-exact `0x40EB78B4`).
- **Hybrid Canonical `mosaic_tile_l0` (`2 KiB` L0 + `2 KiB` Hard-RT DTCM) & Zero-Dark-Silicon Power Gating:**
  - Unmodified canonical `rtl/core/mosaic_tile_l0.sv` (`ENABLE_DTCM_MODE=1`, `SETS=16, WAYS=4, DTCM_WAYS=2`, runtime `L0_CTRL[2]`): live silicon `[L0BENCH DTCM]` proves **`256/256` DTCM hits, `0` DTCM misses** under `256` Way-0 cache thrash misses (`data_ok=1 PASS`), alongside `[L0BENCH ISOLATION] dom1_hit=32 xdom_stale_hits=0 auto_inv=1 scrubs=3 PASS`!
  - `PWR_STAT` (`CSR 0x7DF`): `u_icg_warm_root` (`WARM_CLKEN=0` in native mode), `u_icg_vpu_fp` (`VPU_FP_CLKEN` gated when `FS=VS=Off`), and `SRAM_SLEEP=1` gating Chimera-DµC + internal guest SRAMs.
  - **55 nm `ICsprout55_9TSVT` PPA Snapshot (`mcu_core_top` v4.5):** **`555.04 kGE`** (`0.7993 mm²`, `332,178` stdcells, `16,315` FFs, **`2` hard `CKGTX2_9TSVT` ICGs**, `101` abstract SRAM `$mem_v2` macros, `0` latches/`$div`/`$mod`).
- **EEMBC CoreMark 1.0 (`0xE9F5E7141FD78E3A`, `L2_LAT=5`):**
  - **W1.5-MCU Native (`RV64IMACB + Zicond`, `-O3`):** **`4.283 CoreMark/MHz`** (**`IPC = 1.126`**, `1,167,401` cyc — faster than Wave A!)
  - **Baseline Native (`RV64IMAC`, `-O2`, `L0=ON`):** **`3.393 CoreMark/MHz`** (**`IPC = 1.118`**, **`2.971×`** speedup over `L0=OFF` `1.142 CM/MHz`!)
  - **Chimera HW Thumb-2 (`R01==0`):** **`1.181 CM/MHz`** (`846,652` cyc, **`14.76×`** vs `wasm3`, `98.37%` UOC hit) | **Chimera HW Wasm:** **`0.849 CM/MHz`** (`1,177,720` cyc, **`10.59×`** exec / **`10.10×`** total vs `wasm3`, **`99.05%`** UOC hit, `94.98%` shared guest BPU, `0 B` heap) | **`wasm3` MIT:** `0.080 CM/MHz` (`181.6 KiB` heap).
- **Dhrystone 2.2 (`0x6B705F33111484FF`):** **`1.118 DMIPS/MHz`** (`-O3`, `IPC = 0.961`) / **`1.084 DMIPS/MHz`** (`-O2`, `IPC = 0.934`, **`2.252×`** L0 speedup) | **Chimera HW Wasm:** **`0.259 DMIPS/MHz`** (**`13.63×`** vs `wasm3`) | **Chimera HW Thumb-2:** **`0.209 DMIPS/MHz`** (**`11.00×`** vs `wasm3`).
- **Zero-Overhead 3-Tier Memory Hierarchy (`cachebench` & `l0bench`):** `<= 2 KiB` = **`1.25 cyc/op`**, `3–64 KiB` `T3 == T2 ==` **`12.12 cyc/op`**, `128 KiB–1 MiB` `T3 == T2 ==` **`16.17 cyc/op`** (`0.00 cyc/op` L0 miss penalty everywhere!), `AXI4_SMART_HUB_TXNS=26,188,666` (`0` errs, `0` timeouts), `32 KiB` L1 I$ `99.7%` hit, `32 KiB` XIP$ `99.0%` hit (`82.4%` prefetcher hit).
- **3D Cube, Multi-ISA Thumb-2, Security `6×3` & Real GBA Emulator (`gba_emu.wasm`):** 3D Cube HW Wasm `635,737` cyc (`585,152` cyc `l0bench T3`, **`14.5×`** vs `wasm3`, `0xEBC79F04` V8-exact); GBA `thumb.gba` (`11,196` insns, `r7=0`, `0x7CB92381`, `19.81M` cyc, `98.59%` UOC, `98.10%` BPU) and `hello.gba` (`9,677` insns, `r7=0`, `0x9FBB1937`, `18.40M` cyc, `98.71%` UOC, `98.26%` BPU) run V8 bit-exact with `0 B` canary corruption; `showdown 6×3 PASS` (`6/6` `HW_CONTAINED`); FreeRTOS `taskYIELD` exact deterministic **`577` cycles (`57.7 µs`, 0-cycle spread)**.

## Build, Verify, Flash & Re-Collect

```bash
# 1. Lint, Governance (R01 == 0), Firmware, XIP Image & Full 9-Phase Co-Sim (46/46 PASS)
make lint && make r01 && make fw && make flash-img
make sim-ddr3-cdc && make sim && make synth

# 2. Official Gowin EDA Synthesis & P&R (10.000 MHz, 5/5 Clocks 0.000 ns TNS)
/Applications/GowinIDE.app/Contents/Resources/Gowin_EDA/IDE/bin/gw_sh scripts/build_gowin_flash.tcl

# 3. Permanent Triple-Region Winbond W25Q64 Burn & Autonomous Cold Boot
./scripts/burn_flash.sh --flash --with-payload impl/pnr/tang_console_138k_v4.fs

# 4. Live Physical Silicon Data Collection (7 CSVs + 6 SVG Charts)
python3 -B tools/uart_bridge.py --port /dev/cu.usbserial-20250414201 --wait-boot --collect-all
python3 -B tools/gen_charts.py
```

## Runtime UART Shell Commands (`115200 8N1`)

`stats` · `vputest` · `bench` · `vpubench` · `thumb2bench` · `cmbench` · `cachebench` · `rtbench` · `showdown` · `gbabench` · `l0bench` · `l0 on|off` · `l2 on|off|flush` · `l2lat <0..15>` · `lcd_off <col> <row> [bgr]` · `help`
