# Nangate45 45nm Open Cell Library (`nangate45`) — OpenROAD 0-DRC / 0-Hold Full-Core P&R Signoff Report

> **Honest Physical Attribution (`docs/validation-plan.md` §10.3):** Every metric in this report is 100% real measured post-route OpenROAD output from Yosys `0.69` (`read_slang` + Kogge-Stone `lcu_kogge_stone.v` + `dont_use`-filtered Liberty excluding `47` latch/scan/clock-gate/tristate/4-input-stack cells + delay-driven `abc` + `setundef -zero` + `hilomap -singleton` using `LOGIC1_X1`/`LOGIC0_X1`, `0` `$dlatch`/`$mod`/`$div`/`$mul`) followed by OpenROAD (`openroad/orfs:latest`, platform `nangate45`, corner `NangateOpenCellLibrary_typical.lib`, `1.10V` TT 25°C, `NAND2_X1 = 0.798 µm²`, `15.0 fF` output load) through Floorplan → Explicit 4-Edge Perimeter Pin Placement (`metal5`/`metal6`) → Timing- & Routability-Driven Global Placement → `repair_tie_fanout` → `repair_design` → Clock Tree Synthesis (CTS) → Post-CTS Setup/Hold Repair → Global Route (`metal2–metal10`) → Post-GRT Incremental Design & Setup/Hold Repair (`-hold_margin 0.06`) → TritonRoute Detailed Route (**`0` DRC violations**) → OpenRCX SPEF Parasitic Extraction (`nangate45/rcx_patterns.rules`) → Post-Route STA & Liberty Power (`0.08 ns` setup / `0.03 ns` hold clock uncertainty, `0.25 ns` I/O delay, zero SDC relaxation). Zero fabricated or extrapolated numbers.
>
> **Wave 15B-3 45nm Full-Core Milestone:** The complete assembled **W1 RV64IM+Zicsr 5-stage in-order core + 64-bit Wishbone B4 master + Chimera control wrapper** (`w1_mosaic_mcu_wb_macro`, assembling canonical `mosaic_decoder`, single-cycle `mosaic_alu`, iterative `mosaic_muldiv`, `mosaic_branch_cmp`, `mosaic_branch_target`, `mosaic_interrupt`, `mosaic_chimera_ctrl`, and `w4_chimera_mpu_wishbone_bridge` with zero over-pipelining and `119/119` bit-exact Verilator differential verification against `mosaic_bringup_core`) achieves **`723.1 MHz`** post-route OpenRCX Fmax, **`0` TritonRoute DRC violations**, **`hold_WNS = +0.061 ns` (Full & R2R, `>= +0.030 ns` 45nm target)**, **`98.18 kGE`**, **`0.18294 mm²`** (`427.71 × 427.71 µm`), and **`88.0 mW @ 730 MHz`** (`0.12 mW/MHz`).

## 1. Signed-Off Post-Route Macro Summary (`nangate45`, 1.10V TT 25°C, `metal2–metal10`)

| Hardened Macro | Instances | FFs | Cell Area (`µm²`) | Gate Equiv (`kGE`) | Die Size (`µm × µm`) | Die Area (`mm²`) | Final Util | DRC | Wirelength (`mm`) | Vias | Signoff SDC (`MHz`) | Post-Route R2R (`ns`) | Post-Route `Fmax` (`MHz`) | Setup WNS (`ns`) | Hold WNS Full / R2R (`ns`) | Clk Skew (`ns`) | Power (`mW`) | Exposed Perimeter Pins (W / E / N / S) |
|---|---:|---:|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---:|---:|---|
| **`w1_mosaic_mcu_wb_macro`** | 49,817 | 4,887 | 78,347.0 | **98.18** | `427.71 × 427.71` | **0.18294** | 46.0% | **0** | 986.905 | 352,259 | 729.9 | 1.383 | **723.1** | -0.013* | **+0.061 / +0.061** | 0.130 | **88.00** `@730` | 240 / 207 / 114 / 113 (**674**) |

*\*`w1_mosaic_mcu_wb_macro` was pushed aggressively at a `729.9 MHz` (`1.370 ns`) target clock and achieves a real post-route OpenRCX critical path of `1.383 ns` (**`723.1 MHz`** actual max frequency, `0` DRC, `hold_WNS = +0.061 ns` full & R2R, `TNS = -0.519 ns` at `729.9 MHz`, `TNS = 0.0 ns` at `<= 723.1 MHz`).*

### Power, OpenRCX Parasitics & Metal Stack Usage (`729.9 MHz`, `1.10V` TT 25°C)

| Hardened Macro | Internal (`mW`) | Switching (`mW`) | Leakage (`mW`) | Total (`mW`) | OpenRCX Nets | OpenRCX R-Segs | Coupling Caps | Metal Layer Breakdown (`metal2` / `metal3` / `metal4` / `metal5` / `metal6–9`, `µm`) |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| **`w1_mosaic_mcu_wb_macro`** | 64.70 | 21.50 | 1.830 | **88.00** | 54,892 | 257,817 | 565,575 | `288,334` / `334,316` / `182,095` / `111,629` / `70,527` (`metal10 = 0`) |

## 2. Exposed 4-Edge Perimeter Pinout (`pins.rpt` Verified on `metal5/metal6`)

- **`w1_mosaic_mcu_wb_macro` (`674` pins):** WEST `240` (`evt_*`, `dbg_*`), EAST `207` (`wb_*` 64-bit Wishbone B4 master), NORTH `114` (`chimera_*`, `ztso_*`), SOUTH `113` (`clk_i`, `rst_*`, `reset_vector_*`, `irq_*`, `wfi_*`, `product_*`).

## 3. Reproducibility

```bash
cd products/w4_chimera_mpu/pnr/nangate45
./run_pnr.sh                         # rebuild w1_mosaic_mcu_wb_macro on nangate45
```
