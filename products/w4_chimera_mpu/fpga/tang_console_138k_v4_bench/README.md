# MosaicRV W1.5 Lake Wingra v5.8 Edge-IoT, HyperPIO v2.1 & Linux-RT SoC Bench

This directory hosts the canonical **W1.5 `Lake Wingra` v5.8** (`feat/w15-v5.8-edge-hyperpio-linux`) SoC RTL, FPGA board packages (`Sipeed Tang Console 138K` `GW5AST-LV138B` and `Xilinx VCU1525` `xcvu9p-fsgd2104-2L-e`), 55 nm `ICsprout55` ASIC overrides, self-contained `HyperPIO v2.1` toolchain, verification suites, and signoff receipts.

## 1. Lake Wingra v5.8 Engineering Documentation & Signoff Index

- **v5.8 Architecture & Optimization Specification:** [`../../../../docs/ARCHITECTURE_W15_V58.md`](../../../../docs/ARCHITECTURE_W15_V58.md)
- **HyperPIO v2.1, Edge-IoT & Linux-RT Verification Report:** [`../../../../docs/HYPERPIO_AND_EDGE_IOT_VERIFICATION.md`](../../../../docs/HYPERPIO_AND_EDGE_IOT_VERIFICATION.md)
- **Dual Formal Verification (`SymbiYosys` + `Lean 4`) Framing Guide:** [`../../../../docs/FORMAL_SBY_LEAN4_FRAMING_W15.md`](../../../../docs/FORMAL_SBY_LEAN4_FRAMING_W15.md) & [`../../../../formal/lake_wingra_v58_lean/FORMAL_FRAMING_LEDGER.md`](../../../../formal/lake_wingra_v58_lean/FORMAL_FRAMING_LEDGER.md)
- **Directory Organization Guide:** [`../../../../docs/DIRECTORY_ORGANIZATION_W15.md`](../../../../docs/DIRECTORY_ORGANIZATION_W15.md)
- **Prior v5.7 `Chimera-Nano v3.2` Baseline Summary:** [`../../../../docs/ARCHITECTURE_W15_V57.md`](../../../../docs/ARCHITECTURE_W15_V57.md)
- **Canonical Machine-Readable v5.8 Receipts:**
  - System Verification Signoff: [`results/signoff/v58/w15_v58_master_signoff.json`](results/signoff/v58/w15_v58_master_signoff.json) (`371/371 PASS`, `FP64_INSNS == 0`)
  - Dual Formal Signoff: [`verify/formal_w15_v58/receipts_w15_v58_formal.json`](verify/formal_w15_v58/receipts_w15_v58_formal.json) (`51/51` Lean 4 + `100/100` SBY, `39` mutants KILLED)

## 2. Lake Wingra v5.8 Key Highlights (Verbatim Measured Receipts)

- **Unified `Chimera-Nano v3.2` Frontend (`R01 == 0`, `0` GW5A RF BSRAMs):** `11/11` shared RTL files under `rtl/chimera_v32/` synchronized with `feat/chimera-v32-unified`; Bank-0 `32 x 64b` GPR + `2 x 64b` `e8/e9` FFs (`0.266 KiB`, `-99.45%` RF SRAM vs legacy 16-bank `48.000 KiB`); `UOC_KB` in `{0, 4, 8, 16}` (default `8`) with `{asid, pack_id, patch_epoch}` retention; `Slot-0 Hook CAM v3.2` (`16` entries, `upc[3:0]` restartable); `4`-CSR (`32 B`) FreeRTOS context switch; `R01 == 0` across `66` Chimera + `82` local RTL files.
- **`128-bit` VPU (`Zve64f` + `Zvl128b`) + Native `Zbc` (`FP64_INSNS == 0`):** Honest `MISA = 0x8000000000141127` (`D == 0`, `V == 0`); integer `SEW=8/16/32` + widening `vwmacc*` + FP32 (`vfmv.v.f`, `vfadd/vfmul/vfmacc`); strict `SEW=64` FP64 trap (`mcause = 2`), RVV 1.0 Sec 13.1 `FS`/`VS` cross-gating, and native RV64 `Zbc` (`clmul/clmulh/clmulr`, `ENABLE_ZBC = 1`).
- **Native Wishbone `HyperPIO v2.1` + Linux-RT SoC (`rtl/periph/hyperpio/`, `rtl/linux_soc/`):** `3-SM` deterministic programmable I/O (`0x1006_0000`, `64x24b` IMEM, `1 KiB` portable DMEM, `SM0` 0-jitter arbitration, `(uio_oe & uio_out) == 0` open-drain clamp, `7/7` `.pio` `--verify-wcet` PASS) + `w15_clint` (`0x0200_0000`) + `w15_plic` (`0x0C00_0000`, `15` sources, Ctx0 M / Ctx1 S) + `w15_ns16550_wb` (`0x1000_1000`). Yosys `synth_gowin -family gw5a` new peripherals total **`17,320` LUT1..4 (`12.5%` GW5AST-138B), `2,502` DFFs (`1.8%`), `4` `SPX9` BSRAM (`1.2%`)** (`0` latches, `0` `$div/$mod`).
- **Measured Before/After Optimizations (v5.7 `a0a52c4b` -> v5.8):** `VPU_PARTIAL_VL_8B` **`-28.2%`**, `EBPF_HOT_LOOP` **`-18.6%`**, `SV39_TLB_STRIDE` **`-5.9%`**; Suite A identical-`instret` VPU kernels: INT16 16-tap FIR **`-11.41%`**, FP32 Softmax+Dot **`-8.24%`**, INT8 GEMV 64x32 **`-5.95%`** (`-8.91%` aggregate, `+9.78%` throughput); eBPF XDP 16-frame **`-1.60%`** (`307.25` cyc/frame, `1,230` UOC hits).
- **System Verification (`371 / 371 PASS`, `0 FAIL`, `FP64_INSNS == 0`):**
  - **Suite A (`verify/v58_edge_stress`):** `54/54 PASS` (`123,494` cyc, `0x091630d5cb6d487a`), Stage 4 IRQ storm `96` IRQs `min=2 / avg=4.79 / p99=8 / max=8` cyc, `64/64` M3 DMA+VPU snoops, `0` corruptions.
  - **Suite B (`verify/v58_hyperpio_co`):** `30/30 PASS` (`546,064` cyc), `10BASE-T` FCS `0x57edb2de` (`0` jitter), I2C `37c` SCL stretch (`0` OD violations), closed-loop UART -> PLIC -> eBPF (`0x102`) -> VPU (`668`) -> ST7735S (`64 B`) + WS2812 (`0` timing errs) + USB-LS + `PINMASK` conflict W1C.
  - **Suite C (`verify/v58_linux_rt`):** `20/20 PASS` (`2,002,576` cyc), high-half `Sv39` (`0xFFFFFFFF80000000`, 2M+4K+`Svpbmt=IO`), PLIC Ctx 1 nested preemption, PA-checked `LR/SC` cleared on live `M3` DMA snoop, lazy `VS` VPU (`16/16`) + `ebpf_v32` (`4,718` ASID UOC hits) + `wasm2_v32` (`700`); Timer wake `132/141/171/171` cyc (`min/avg/p99/max`), PLIC S-mode `44/50/62/62` cyc.
  - **Compliance & Regressions:** `42/42` DEFAULT + `42/42` `GOWIN_FPGA_FIT` compliance PASS; `v32_nano all` `267/267 PASS`; `v55` bare parity (`267/311c`, `10/10`) + IF (`4/4+4/4`) + `40/40` native MMU/L1D; `v56` M3 DMA (`300/300` rounds, `4,989/4,989` snoops, `0` stale reads).
- **Dual Formal Verification (`51/51` Lean 4 + `100/100` SBY):** Lean 4.19.0 (`0` Mathlib, `0` `sorry`, `0` `ofReduceBool`, axioms strictly `{Classical.choice, Quot.sound, propext}`), `29/29` new v5.8 SBY (`21/21` covers, `13/13` mutants KILLED) + `71/71` existing W1.5 SBY regressions (`39` total mutants KILLED).
- **Board Packages (`fpga/`):** `fpga/tang_console_138k/` (`GW5AST-LV138B`, `w15_v58_tang138k_linux_rt.dts`, `synth_gowin_check.ys`) and `fpga/vcu1525_w15/` (`xcvu9p-fsgd2104-2L-e`, verified `C2` `4 GiB @ 2400 MT/s` DDR4 helper, 3-layer `SYSMONE4` `95/70/85 C` + 8-cycle sync-reset `BUFGCE` gate + MMIO `0x1005_0100..0x1005_0108` + PLIC ID `9`, `w15_v58_linux_rt.dts`; both `.dts` `dtc` `0` warnings).

## 3. Reproducible v5.8 Verification Commands

```bash
# Run from products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/

# 1. Lint (6/6 Verilator -Wall SoC configs) & R01 == 0 Governance
make lint && make r01

# 2. Suite A: Complex Multi-ISA + 128-bit VPU Edge-IoT Gateway & Corner Storm (54/54 PASS)
make -C verify/v58_edge_stress run

# 3. Suite B: Full SoC + HyperPIO v2.1 Wire-Level Co-Simulation (30/30 PASS)
make -C verify/v58_hyperpio_co run

# 4. Suite C: Sv39 Linux / RT-Linux (PREEMPT_RT) Boot, Preemption & Containers (20/20 PASS)
make -C verify/v58_linux_rt run

# 5. Chimera-Nano v3.2 Full Regression (267/267 PASS)
make -C verify/v32_nano BUILD_ROOT=/tmp/v58_verif_sys/reg_v32_nano all

# 6. Dual Formal Verification: Lean 4.19.0 (51/51) + SymbiYosys (100/100) + Governance
python3 -B verify/formal_w15_v58/run_w15_v58_formal.py

# 7. Static WCET check on all 7 HyperPIO .pio firmwares
for p in tools/hyperpio/programs/*.pio; do python3 -B tools/hyperpio/pioasm.py "$p" --verify-wcet "${p%.pio}.json"; done
```

## 4. Inherited Historical Tang Console 138K Physical Silicon & v4.5/v5.5 Baselines

The following artifacts document the frozen prior-generation live physical Tang Console 138K (`GW5AST-LV138PG484AC1/I0` @ `10.000 MHz`, `5/5` clocks `0.000 ns` Setup & Hold TNS, `0` unrouted nets) and 55 nm `ICsprout55` (`9.27 mm^2`, `0` DRC) physical baselines (preserved as historical references; v5.8 physical PnR/bitstream re-runs are scheduled in the next hardware bring-up wave):

- **Historical Silicon Benchmark & Stress Report:** [`docs_demo/V4_BENCHMARK_REPORT.md`](docs_demo/V4_BENCHMARK_REPORT.md)
- **Prior W1.5-MCU Architecture Specs & 4 SVGs:** [`docs/arch/README.md`](docs/arch/README.md) ([`W1_MCU_FRAMEWORK_SPEC.md`](docs/arch/W1_MCU_FRAMEWORK_SPEC.md), [`CHIMERA_SHARED_BACKEND_MICROCODE_SPEC.md`](docs/arch/CHIMERA_SHARED_BACKEND_MICROCODE_SPEC.md), [`MEMORY_XIP_CACHE_SPEC.md`](docs/arch/MEMORY_XIP_CACHE_SPEC.md))
- **Live Silicon CSV Datasets, SVG Charts & Evidence Logs:** [`results/csv/`](results/csv/), [`results/charts/`](results/charts/), [`results/evidence/`](results/evidence/)
- **Gowin EDA Build & Flash Commands (Tang Console 138K):**
  ```bash
  /Applications/GowinIDE.app/Contents/Resources/Gowin_EDA/IDE/bin/gw_sh scripts/build_gowin_flash.tcl
  ./scripts/burn_flash.sh --flash --with-payload impl/pnr/tang_console_138k_v4.fs
  ```
