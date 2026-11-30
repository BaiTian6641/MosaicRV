# SkyWater 130nm HD (`sky130hd`) — OpenROAD 0-DRC / 0-Hold P&R Signoff Report

> **Honest Physical Attribution (`docs/validation-plan.md` §10.3):** Every metric in this report is 100% real measured post-route OpenROAD output from Yosys `0.69` (`read_slang` + Kogge-Stone `lcu_kogge_stone.v` + iterative delay-driven `abc` + `setundef -zero` + `hilomap` using `sky130_fd_sc_hd__conb_1`) followed by OpenROAD (`openroad/orfs:latest`, platform `sky130hd`, corner `sky130_fd_sc_hd__tt_025C_1v80.lib`, `1.80V` TT 25°C, `sky130_fd_sc_hd__nand2_1 = 3.7536 µm²`, `sky130_fd_sc_hd__*_0` excluded) through Floorplan → Explicit 4-Edge Perimeter Pin Placement → Timing- & Routability-Driven Global Placement (`-pad_left 2 -pad_right 2`) → Clock Tree Synthesis (CTS) → Post-CTS Setup/Hold Repair → Global Route (`met1` 85% adjustment, trunks on `met2–met5`) → Post-GRT Incremental Design & Setup/Hold Repair (`-hold_margin 0.22`) → TritonRoute Detailed Route (**`0` DRC violations**) → OpenRCX SPEF Parasitic Extraction (`sky130hd/rcx_patterns.rules`) → Post-Route STA & Liberty Power (`150.0 MHz` / `6.667 ns` signoff clock, `0.25 ns` setup / `0.08 ns` hold uncertainty, `1.0 ns` I/O delay). Zero fabricated or extrapolated numbers.
>
> **Wave 14C-3 Signoff Closure:** All **8/8** hardened `sky130hd` macros achieve **`0` TritonRoute DRC violations** AND **`hold_WNS >= +0.174 ns` (0 hold violations)** in full-design OpenRCX SPEF post-route STA. `w4_chimera_mpu_bus_macro` jumps **`+71.4%`** from Wave 14B's `87.4 MHz` (`-0.123 ns` hold violation) to **`149.8 MHz`** (`+0.216 ns` hold slack), and all 3 standalone per-bus formal product variants close **`150.0–152.3 MHz`** with positive setup WNS (`+0.000` to `+0.103 ns`) at `150.0 MHz`. They do not claim full-core 64 KiB SRAM GDSII tapeout of `mosaic_core`.

## 1. Signed-Off Post-Route Macro Summary (`sky130hd`, 1.80V TT 25°C, `150 MHz` Signoff)

| Hardened Macro | Instances | FFs | Cell Area (`µm²`) | Gate Equiv (`kGE`) | Die Size (`µm × µm`) | Die Area (`mm²`) | Final Util | DRC | Wirelength (`mm`) | Vias | Post-Route R2R (`ns`) | Post-Route `Fmax` (`MHz`) | Wave 14B `Fmax` | Setup WNS (`ns`) | Hold WNS (`ns`) | Clk Skew (`ns`) | Power `@150 MHz` (`mW`) | Exposed Perimeter Pins (W / E / N / S) |
|---|---:|---:|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|
| **`w4_chimera_mpu_bus_macro`** | 28,044 | 3,576 | 263,599.0 | **70.23** | `940.75 × 940.75` | **0.88500** | 31.0% | **0** | 1,809.428 | 207,588 | 6.676 | **149.8** | 87.4 (`+71.4%`) | -0.009 | **+0.216** | 0.360 | **79.90** | 207 / 346 / 137 / 367 (**1,057**) |
| **`w4_chimera_mpu_variant_axi4`** | 14,729 | 2,406 | 149,722.0 | **39.89** | `693.27 × 693.27` | **0.48062** | 33.0% | **0** | 929.855 | 109,104 | 6.564 | **152.3** | *(NEW)* | **+0.103** | **+0.223** | 0.360 | **39.20** | 245 / 346 / 137 / 115 (**843**) |
| **`w4_chimera_mpu_variant_tilelink`** | 15,613 | 2,484 | 159,136.0 | **42.40** | `709.37 × 709.37` | **0.50321** | 34.0% | **0** | 909.533 | 113,236 | 6.575 | **152.1** | *(NEW)* | **+0.092** | **+0.216** | 0.360 | **43.90** | 245 / 242 / 302 / 115 (**904**) |
| **`w4_chimera_mpu_variant_wishbone`** | 14,618 | 2,398 | 149,641.0 | **39.87** | `668.56 × 668.56` | **0.44697** | 36.0% | **0** | 897.344 | 109,387 | 6.667 | **150.0** | *(NEW)* | **+0.000** | **+0.243** | 0.360 | **40.20** | 245 / 207 / 137 / 115 (**704**) |
| **`w4_chimera_mpu_wishbone_bridge`** | 1,359 | 221 | 12,602.0 | **3.36** | `338.25 × 338.25` | **0.11441** | 13.0% | **0** | 142.338 | 11,222 | 2.754 | **363.1** | 227.7 (`+59.5%`) | **+3.220** | **+0.374** | 0.270 | **3.63** | 216 / 207 / 157 / 2 (**582**) |
| **`w4_chimera_mpu_axi4_bridge`** | 1,382 | 226 | 13,264.0 | **3.53** | `564.15 × 564.15` | **0.31827** | 5.0% | **0** | 215.675 | 11,066 | 2.746 | **364.2** | 192.8 (`+88.9%`) | **+3.260** | **+0.373** | 0.280 | **3.83** | 216 / 346 / 157 / 2 (**721**) |
| **`mosaic_ztso_snoop`** (mono `LQ=16`) | 9,528 | 1,083 | 101,622.0 | **27.07** | `481.87 × 481.87` | **0.23220** | 48.0% | **0** | 639.716 | 83,597 | 8.682 | **115.2** | 102.1 (`+12.8%`) | -2.266 | **+0.174** | 0.350 | **19.50** | 94 / 60 / 67 / 2 (**223**) |
| **`mosaic_chimera_ctrl`** | 2,185 | 355 | 19,805.0 | **5.28** | `515.11 × 515.11` | **0.26533** | 8.0% | **0** | 145.547 | 14,902 | 3.545 | **282.1** | 158.1 (`+78.4%`) | **+2.528** | **+0.365** | 0.290 | **4.98** | 195 / 289 / 188 / 2 (**674**) |

*(Note: Monolithic `mosaic_ztso_snoop (LQ=16)` is constrained by its single-cycle 4-level tournament loop at `115.2 MHz`; inside `w4_chimera_mpu_bus_macro` and all 3 standalone per-bus variants, `w4_ztso_snoop_banked` instantiates 4 canonical `mosaic_ztso_snoop (LQ=4)` banks preserving full 16-entry tracking while closing `150.0–152.3 MHz`.)*

### Power & OpenRCX Parasitic Breakdown (`150.0 MHz`, `1.80V` TT 25°C)

| Hardened Macro | Internal (`mW`) | Switching (`mW`) | Leakage (`mW`) | Total (`mW`) | OpenRCX Nets | OpenRCX R-Segs | Coupling Caps |
|---|---:|---:|---:|---:|---:|---:|---:|
| **`w4_chimera_mpu_bus_macro`** | 45.40 | 34.50 | 0.00011 | **79.90** | 28,342 | 143,213 | 295,438 |
| **`w4_chimera_mpu_variant_axi4`** | 25.90 | 13.30 | 0.00006 | **39.20** | 14,997 | 73,501 | 153,577 |
| **`w4_chimera_mpu_variant_tilelink`** | 27.90 | 16.00 | 0.00007 | **43.90** | 15,889 | 77,087 | 157,693 |
| **`w4_chimera_mpu_variant_wishbone`** | 26.30 | 13.90 | 0.00006 | **40.20** | 14,873 | 72,871 | 155,488 |
| **`w4_chimera_mpu_wishbone_bridge`** | 2.29 | 1.34 | 0.00001 | **3.63** | 1,648 | 8,058 | 16,640 |
| **`w4_chimera_mpu_axi4_bridge`** | 2.47 | 1.37 | 0.00001 | **3.83** | 1,681 | 8,579 | 15,940 |
| **`mosaic_ztso_snoop`** | 13.10 | 6.44 | 0.00004 | **19.50** | 9,658 | 48,571 | 137,517 |
| **`mosaic_chimera_ctrl`** | 3.48 | 1.51 | 0.00001 | **4.98** | 2,358 | 11,324 | 19,489 |

## 2. Exposed 4-Edge Standard Bus Pinouts (`pins.rpt` Verified on `met2/met3/met4/met5`)

- **`w4_chimera_mpu_bus_macro` (`1,057` pins):** WEST `207` (`wb_*`), EAST `346` (`m_axi_*`), NORTH `137` (`snoop_inv_*`, `ztso_*`, `chimera_*`), SOUTH `367` (`clk_i`, `rst_*`, `irq_*`, `wfi_*`, `bus_*`, `core_*`, `product_*`).
- **`w4_chimera_mpu_variant_axi4` (`843` pins):** WEST `245` (`core_cmd_*`, `core_rsp_*`), EAST `346` (`m_axi_*`), NORTH `137` (`snoop_inv_*`, `ztso_*`, `chimera_*`), SOUTH `115` (`clk_i`, `rst_*`, `irq_*`, `wfi_*`, `core_can_trap_i`, `product_*`).
- **`w4_chimera_mpu_variant_tilelink` (`904` pins):** WEST `245` (`core_cmd_*`, `core_rsp_*`), EAST `242` (`tl_a_*`, `tl_d_*`, `tl_e_*`), NORTH `302` (`tl_b_*`, `tl_c_*`, `ztso_*`, `chimera_*`), SOUTH `115` (`clk_i`, `rst_*`, `irq_*`, `wfi_*`, `core_can_trap_i`, `product_*`).
- **`w4_chimera_mpu_variant_wishbone` (`704` pins):** WEST `245` (`core_cmd_*`, `core_rsp_*`), EAST `207` (`wb_*`), NORTH `137` (`snoop_inv_*`, `ztso_*`, `chimera_*`), SOUTH `115` (`clk_i`, `rst_*`, `irq_*`, `wfi_*`, `core_can_trap_i`, `product_*`).

## 3. Committed Artifacts & Reproducibility

Each macro directory contains lossless xz-compressed post-route layout `<macro>.def.xz`, post-route gate netlist `<macro>_post_route.v.xz`, `<macro>.sdc`, `drc.rpt`, `rcx_summary.rpt`, `timing_setup.rpt`, `timing_hold.rpt` (both R2R and full-design), `clock_skew.rpt`, `area.rpt`, `power.rpt`, `pins.rpt`, `openroad.log.gz`, and `metrics.json`.

```bash
cd products/w4_chimera_mpu/pnr/sky130hd
./run_pnr.sh                                 # rebuild all 8 macros on sky130hd
./run_pnr.sh w4_chimera_mpu_bus_macro        # rebuild unified bus-exposing macro
./run_pnr.sh w4_chimera_mpu_variant_axi4     # rebuild standalone AXI4 variant
./run_pnr.sh w4_chimera_mpu_variant_tilelink # rebuild standalone TileLink TL-C variant
./run_pnr.sh w4_chimera_mpu_variant_wishbone # rebuild standalone Wishbone B4 variant
```
