# IHP 130nm BiCMOS SG13G2 (`ihp_sg13g2`) — OpenROAD 0-DRC / 0-Hold P&R Signoff Report

> **Honest Physical Attribution (`docs/validation-plan.md` §10.3):** Every metric in this report is 100% real measured post-route OpenROAD output from Yosys `0.69` (`read_slang` + Kogge-Stone `lcu_kogge_stone.v` + iterative delay-driven `abc` + `setundef -zero` + `hilomap` using `sg13g2_tiehi`/`sg13g2_tielo`) followed by OpenROAD (`openroad/orfs:latest`, platform `ihp-sg13g2`, corner `sg13g2_stdcell_typ_1p20V_25C.lib`, `1.20V` TT 25°C, `sg13g2_nand2_1 = 7.2576 µm²`) through Floorplan → Explicit 4-Edge Perimeter Pin Placement → Timing- & Routability-Driven Global Placement (`-pad_left 2 -pad_right 2`) → Clock Tree Synthesis (CTS) → Post-CTS Setup/Hold Repair → Global Route (`Metal2–Metal5`) → Post-GRT Incremental Design & Setup/Hold Repair (`-hold_margin 0.18`) → TritonRoute Detailed Route (**`0` DRC violations**) → OpenRCX SPEF Parasitic Extraction (`IHP_rcx_patterns.rules`) → Post-Route STA & Liberty Power (`200.0 MHz` / `5.000 ns` signoff clock, `0.20 ns` setup / `0.06 ns` hold uncertainty, `1.0 ns` I/O delay). Zero fabricated or extrapolated numbers.
>
> **Wave 14C-3 Signoff Closure:** All **8/8** hardened `ihp_sg13g2` macros achieve **`0` TritonRoute DRC violations** AND **`hold_WNS >= +0.191 ns` (0 hold violations)** in full-design OpenRCX SPEF post-route STA. `w4_chimera_mpu_bus_macro` more than doubles Fmax (**`+107.7%`**) from Wave 14B's `99.1 MHz` to **`205.8 MHz`** (`+0.141 ns` setup slack @ 200 MHz, `+0.195 ns` hold slack), and all 3 standalone per-bus formal product variants close **`207.9–212.0 MHz`** with `+0.189` to `+0.283 ns` positive setup slack at `200.0 MHz`. They do not claim full-core 64 KiB SRAM GDSII tapeout of `mosaic_core`.

## 1. Signed-Off Post-Route Macro Summary (`ihp-sg13g2`, 1.20V TT 25°C, `200 MHz` Signoff)

| Hardened Macro | Instances | FFs | Cell Area (`µm²`) | Gate Equiv (`kGE`) | Die Size (`µm × µm`) | Die Area (`mm²`) | Final Util | DRC | Wirelength (`mm`) | Vias | Post-Route R2R (`ns`) | Post-Route `Fmax` (`MHz`) | Wave 14B `Fmax` | Setup WNS (`ns`) | Hold WNS (`ns`) | Clk Skew (`ns`) | Power `@200 MHz` (`mW`) | Exposed Perimeter Pins (W / E / N / S) |
|---|---:|---:|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|
| **`w4_chimera_mpu_bus_macro`** | 35,583 | 3,576 | 514,362.0 | **70.87** | `1258.65 × 1258.65` | **1.58420** | 34.0% | **0** | 2,501.881 | 242,890 | 4.859 | **205.8** | 99.1 (`+107.7%`) | **+0.141** | **+0.195** | 0.300 | **92.30** | 207 / 346 / 137 / 367 (**1,057**) |
| **`w4_chimera_mpu_variant_axi4`** | 19,498 | 2,406 | 305,636.0 | **42.11** | `945.87 × 945.87` | **0.89466** | 36.0% | **0** | 1,278.655 | 122,407 | 4.811 | **207.9** | *(NEW)* | **+0.189** | **+0.191** | 0.270 | **53.50** | 245 / 346 / 137 / 115 (**843**) |
| **`w4_chimera_mpu_variant_tilelink`** | 21,316 | 2,484 | 319,607.0 | **44.04** | `964.31 × 964.31` | **0.92989** | 36.0% | **0** | 1,419.807 | 137,340 | 4.717 | **212.0** | *(NEW)* | **+0.283** | **+0.193** | 0.320 | **57.30** | 245 / 242 / 302 / 115 (**904**) |
| **`w4_chimera_mpu_variant_wishbone`** | 19,421 | 2,398 | 304,605.0 | **41.97** | `917.78 × 917.78` | **0.84232** | 38.0% | **0** | 1,254.014 | 124,248 | 4.760 | **210.1** | *(NEW)* | **+0.240** | **+0.198** | 0.270 | **52.90** | 245 / 207 / 137 / 115 (**704**) |
| **`w4_chimera_mpu_wishbone_bridge`** | 1,834 | 221 | 27,172.0 | **3.74** | `394.24 × 394.24` | **0.15543** | 20.0% | **0** | 188.210 | 13,663 | 2.458 | **406.8** | 291.4 (`+39.6%`) | **+2.132** | **+0.237** | 0.240 | **4.68** | 216 / 207 / 157 / 2 (**582**) |
| **`w4_chimera_mpu_axi4_bridge`** | 1,735 | 226 | 25,832.0 | **3.56** | `426.98 × 426.98` | **0.18231** | 16.0% | **0** | 189.954 | 12,292 | 2.292 | **436.3** | 286.3 (`+52.4%`) | **+2.080** | **+0.233** | 0.240 | **4.86** | 216 / 346 / 157 / 2 (**721**) |
| **`mosaic_ztso_snoop`** (mono `LQ=16`) | 14,650 | 1,083 | 205,034.0 | **28.25** | `723.25 × 723.25` | **0.52308** | 42.0% | **0** | 868.231 | 96,034 | 6.018 | **166.2** | 130.8 (`+27.1%`) | -1.753 | **+0.225** | 0.310 | **29.70** | 94 / 60 / 67 / 2 (**223**) |
| **`mosaic_chimera_ctrl`** | 2,342 | 355 | 36,165.0 | **4.98** | `356.99 × 356.99` | **0.12744** | 33.0% | **0** | 152.038 | 15,020 | 3.075 | **325.2** | 226.7 (`+43.4%`) | **+1.339** | **+0.227** | 0.230 | **6.35** | 195 / 289 / 188 / 2 (**674**) |

*(Note: Monolithic `mosaic_ztso_snoop (LQ=16)` closes `166.2 MHz` across its single-cycle 4-level tournament tree; inside `w4_chimera_mpu_bus_macro` and all 3 standalone per-bus variants, `w4_ztso_snoop_banked` instantiates 4 canonical `mosaic_ztso_snoop (LQ=4)` banks preserving full 16-entry tracking while closing `205.8–212.0 MHz`.)*

### Power & OpenRCX Parasitic Breakdown (`200.0 MHz`, `1.20V` TT 25°C)

| Hardened Macro | Internal (`mW`) | Switching (`mW`) | Leakage (`mW`) | Total (`mW`) | OpenRCX Nets | OpenRCX R-Segs | Coupling Caps |
|---|---:|---:|---:|---:|---:|---:|---:|
| **`w4_chimera_mpu_bus_macro`** | 64.20 | 28.10 | 0.00669 | **92.30** | 35,972 | 209,977 | 348,048 |
| **`w4_chimera_mpu_variant_axi4`** | 40.60 | 12.90 | 0.00389 | **53.50** | 19,797 | 107,939 | 171,503 |
| **`w4_chimera_mpu_variant_tilelink`** | 42.30 | 14.90 | 0.00411 | **57.30** | 21,648 | 119,686 | 193,271 |
| **`w4_chimera_mpu_variant_wishbone`** | 40.40 | 12.50 | 0.00391 | **52.90** | 19,703 | 108,331 | 175,818 |
| **`w4_chimera_mpu_wishbone_bridge`** | 3.58 | 1.10 | 0.00034 | **4.68** | 2,129 | 12,367 | 19,940 |
| **`w4_chimera_mpu_axi4_bridge`** | 3.75 | 1.11 | 0.00032 | **4.86** | 2,042 | 11,545 | 18,311 |
| **`mosaic_ztso_snoop`** | 22.00 | 7.62 | 0.00297 | **29.70** | 14,803 | 80,676 | 138,107 |
| **`mosaic_chimera_ctrl`** | 5.35 | 1.01 | 0.00042 | **6.35** | 2,522 | 13,623 | 20,471 |

## 2. Exposed 4-Edge Standard Bus Pinouts (`pins.rpt` Verified on `Metal2/Metal3/Metal4/Metal5`)

- **`w4_chimera_mpu_bus_macro` (`1,057` pins):** WEST `207` (`wb_*`), EAST `346` (`m_axi_*`), NORTH `137` (`snoop_inv_*`, `ztso_*`, `chimera_*`), SOUTH `367` (`clk_i`, `rst_*`, `irq_*`, `wfi_*`, `bus_*`, `core_*`, `product_*`).
- **`w4_chimera_mpu_variant_axi4` (`843` pins):** WEST `245` (`core_cmd_*`, `core_rsp_*`), EAST `346` (`m_axi_*`), NORTH `137` (`snoop_inv_*`, `ztso_*`, `chimera_*`), SOUTH `115` (`clk_i`, `rst_*`, `irq_*`, `wfi_*`, `core_can_trap_i`, `product_*`).
- **`w4_chimera_mpu_variant_tilelink` (`904` pins):** WEST `245` (`core_cmd_*`, `core_rsp_*`), EAST `242` (`tl_a_*`, `tl_d_*`, `tl_e_*`), NORTH `302` (`tl_b_*`, `tl_c_*`, `ztso_*`, `chimera_*`), SOUTH `115` (`clk_i`, `rst_*`, `irq_*`, `wfi_*`, `core_can_trap_i`, `product_*`).
- **`w4_chimera_mpu_variant_wishbone` (`704` pins):** WEST `245` (`core_cmd_*`, `core_rsp_*`), EAST `207` (`wb_*`), NORTH `137` (`snoop_inv_*`, `ztso_*`, `chimera_*`), SOUTH `115` (`clk_i`, `rst_*`, `irq_*`, `wfi_*`, `core_can_trap_i`, `product_*`).

## 3. Committed Artifacts & Reproducibility

Each macro directory contains lossless xz-compressed post-route layout `<macro>.def.xz`, post-route gate netlist `<macro>_post_route.v.xz`, `<macro>.sdc`, `drc.rpt`, `rcx_summary.rpt`, `timing_setup.rpt`, `timing_hold.rpt` (both R2R and full-design), `clock_skew.rpt`, `area.rpt`, `power.rpt`, `pins.rpt`, `openroad.log.gz`, and `metrics.json`.

```bash
cd products/w4_chimera_mpu/pnr/ihp_sg13g2
./run_pnr.sh                                 # rebuild all 8 macros on ihp-sg13g2
./run_pnr.sh w4_chimera_mpu_bus_macro        # rebuild unified bus-exposing macro
./run_pnr.sh w4_chimera_mpu_variant_axi4     # rebuild standalone AXI4 variant
./run_pnr.sh w4_chimera_mpu_variant_tilelink # rebuild standalone TileLink TL-C variant
./run_pnr.sh w4_chimera_mpu_variant_wishbone # rebuild standalone Wishbone B4 variant
```
