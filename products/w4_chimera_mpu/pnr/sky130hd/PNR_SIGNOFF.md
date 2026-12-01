# SkyWater 130nm HD (`sky130hd`) — OpenROAD 0-DRC / 0-Hold P&R Signoff Report

> **Honest Physical Attribution (`docs/validation-plan.md` §10.3):** Every metric in this report is 100% real measured post-route OpenROAD output from Yosys `0.69` (`read_slang` + Kogge-Stone `lcu_kogge_stone.v` + `dont_use`-filtered Liberty excluding `192` slow/`lpflow_*`/`*_0`/`dl*`/`sdf*`/`bufbuf*`/4-stack cells + iterative delay-driven `abc` + `setundef -zero` + `hilomap` using `sky130_fd_sc_hd__conb_1`) followed by OpenROAD (`openroad/orfs:latest`, platform `sky130hd`, corner `sky130_fd_sc_hd__tt_025C_1v80.lib`, `1.80V` TT 25°C, `sky130_fd_sc_hd__nand2_1 = 3.7536 µm²`, `0` `lpflow_*` and `0` `*_0` cells in all 8 post-route netlists) through Floorplan → Explicit 4-Edge Perimeter Pin Placement → Timing- & Routability-Driven Global Placement (`-pad_left 2 -pad_right 2`) → `repair_design` (`max_fanout 8`) → Clock Tree Synthesis (CTS, `-sink_clustering_max_diameter 60`) → Post-CTS Setup/Hold Repair → Global Route (`met1` 85% adjustment, trunks on `met2–met5`) → Post-GRT Incremental Design & Setup/Hold Repair (`-hold_margin 0.22`) → TritonRoute Detailed Route (**`0` DRC violations**) → OpenRCX SPEF Parasitic Extraction (`sky130hd/rcx_patterns.rules`) → Post-Route STA & Liberty Power (**`240.0 MHz` / `4.167 ns` signoff clock**, `0.25 ns` setup / `0.08 ns` hold uncertainty, `1.0 ns` I/O delay). Zero fabricated or extrapolated numbers; zero SDC relaxation.
>
> **Wave 15A Signoff Closure (`>= 240.0 MHz`):** All **8/8** hardened `sky130hd` macros achieve **positive setup slack at `240.0 MHz` (`WNS >= +0.039 ns`, `TNS = 0.0 ns`)**, **`0` TritonRoute DRC violations**, AND **`hold_WNS >= +0.199 ns` full-design / `>= +0.260 ns` R2R (0 hold violations)** in real OpenRCX SPEF post-route STA. `w4_chimera_mpu_bus_macro` jumps **`+61.7%`** over Wave 14C-3 (`149.8` → **`242.2 MHz`**, **`+177.1%`** over Wave 14B's `87.4 MHz`), all 3 standalone per-bus product variants close **`260.2–267.1 MHz`**, and standalone 14-FO4 4-bank `w4_ztso_snoop_banked` closes **`271.1 MHz`** (`+135.3%` over Wave 14C monolithic `mosaic_ztso_snoop` at `115.2 MHz`). They do not claim full-core 64 KiB SRAM GDSII tapeout of `mosaic_core`.

## 1. Signed-Off Post-Route Macro Summary (`sky130hd`, 1.80V TT 25°C, `240 MHz` Signoff)

| Hardened Macro | Instances | FFs | Cell Area (`µm²`) | Gate Equiv (`kGE`) | Die Size (`µm × µm`) | Die Area (`mm²`) | Final Util | DRC | Wirelength (`mm`) | Vias | Post-Route R2R (`ns`) | Post-Route `Fmax` (`MHz`) | Wave 14C-3 `Fmax` | Setup WNS (`ns`) | Hold WNS Full / R2R (`ns`) | Clk Skew (`ns`) | Power `@240 MHz` (`mW`) | Exposed Perimeter Pins (W / E / N / S) |
|---|---:|---:|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---:|---:|---|
| **`w4_chimera_mpu_bus_macro`** | 29,460 | 4,502 | 282,475.0 | **75.25** | `981.74 × 981.74` | **0.96381** | 31.0% | **0** | 1,772.004 | 207,537 | 4.128 | **242.2** | 149.8 (`+61.7%`) | **+0.039** | **+0.199 / +0.273** | 0.370 | **153.00** | 207 / 346 / 137 / 367 (**1,057**) |
| **`w4_chimera_mpu_variant_axi4`** | 14,470 | 2,654 | 147,351.0 | **39.26** | `700.91 × 700.91` | **0.49128** | 32.0% | **0** | 748.951 | 101,264 | 3.843 | **260.2** | 152.3 (`+70.8%`) | **+0.317** | **+0.216 / +0.268** | 0.310 | **75.40** | 245 / 346 / 137 / 115 (**843**) |
| **`w4_chimera_mpu_variant_tilelink`** | 14,684 | 2,731 | 148,840.0 | **39.65** | `709.43 × 709.43` | **0.50329** | 31.0% | **0** | 785.487 | 103,805 | 3.744 | **267.1** | 152.1 (`+75.6%`) | **+0.409** | **+0.251 / +0.260** | 0.330 | **77.90** | 245 / 242 / 302 / 115 (**904**) |
| **`w4_chimera_mpu_variant_wishbone`** | 14,362 | 2,646 | 146,689.0 | **39.08** | `676.04 × 676.04` | **0.45703** | 34.0% | **0** | 767.167 | 101,282 | 3.788 | **264.0** | 150.0 (`+76.0%`) | **+0.317** | **+0.227 / +0.277** | 0.320 | **73.40** | 245 / 207 / 137 / 115 (**704**) |
| **`w4_ztso_snoop_banked`** (`LQ=16`) | 8,162 | 1,537 | 91,703.0 | **24.43** | `544.89 × 544.89` | **0.29691** | 33.0% | **0** | 400.491 | 59,089 | 3.688 | **271.1** | 115.2* (`+135.3%`) | **+0.479** | **+0.298 / +0.361** | 0.320 | **38.20** | 94 / 60 / 67 / 2 (**223**) |
| **`w4_chimera_mpu_wishbone_bridge`** | 1,302 | 221 | 12,752.0 | **3.40** | `340.19 × 340.19` | **0.11573** | 13.0% | **0** | 142.533 | 10,747 | 2.735 | **365.6** | 363.1 (`+0.7%`) | **+0.735** | **+0.389 / +0.389** | 0.280 | **6.79** | 216 / 207 / 157 / 2 (**582**) |
| **`w4_chimera_mpu_axi4_bridge`** | 1,504 | 226 | 13,523.0 | **3.60** | `563.37 × 563.37` | **0.31738** | 5.0% | **0** | 216.363 | 11,632 | 2.812 | **355.6** | 364.2 (`-2.4%`) | **+0.747** | **+0.377 / +0.377** | 0.290 | **6.72** | 216 / 346 / 157 / 2 (**721**) |
| **`mosaic_chimera_ctrl`** | 2,289 | 355 | 19,654.0 | **5.24** | `515.76 × 515.76` | **0.26601** | 8.0% | **0** | 145.073 | 14,901 | 3.280 | **304.9** | 282.1 (`+8.1%`) | **+0.417** | **+0.364 / +0.364** | 0.330 | **8.86** | 195 / 289 / 188 / 2 (**674**) |

*\*Wave 14C-3 hardened monolithic single-cycle `mosaic_ztso_snoop (LQ=16)` at `115.2 MHz`; Wave 15A replaces that standalone macro slot with the bit-exact 14-FO4 4-bank deeply pipelined `w4_ztso_snoop_banked (LQ=16, ROB_W=6)` closing `271.1 MHz` (`0` mismatches over 5,000 randomized snoop rounds vs canonical `rtl/core/mosaic_ztso_snoop.sv`). Inside `w4_chimera_mpu_bus_macro`, `w4_alu_pipe240` (bit-exact vs `rtl/core/mosaic_alu.sv` over 538,188 `II=1` ops) and `w4_amo_unit_pipe240` (bit-exact vs `rtl/core/mosaic_amo_unit.sv` over 4,000 CAS txns) keep all canonical `rtl/core/` sources untouched.*

### Power & OpenRCX Parasitic Breakdown (`240.0 MHz`, `1.80V` TT 25°C)

| Hardened Macro | Internal (`mW`) | Switching (`mW`) | Leakage (`mW`) | Total (`mW`) | OpenRCX Nets | OpenRCX R-Segs | Coupling Caps |
|---|---:|---:|---:|---:|---:|---:|---:|
| **`w4_chimera_mpu_bus_macro`** | 93.80 | 59.20 | 0.00012 | **153.00** | 29,627 | 145,434 | 283,431 |
| **`w4_chimera_mpu_variant_axi4`** | 52.10 | 23.30 | 0.00007 | **75.40** | 14,639 | 69,613 | 133,562 |
| **`w4_chimera_mpu_variant_tilelink`** | 53.10 | 24.80 | 0.00007 | **77.90** | 14,887 | 71,414 | 139,312 |
| **`w4_chimera_mpu_variant_wishbone`** | 51.50 | 21.90 | 0.00007 | **73.40** | 14,527 | 69,372 | 137,280 |
| **`w4_ztso_snoop_banked`** | 28.70 | 9.49 | 0.00004 | **38.20** | 8,243 | 40,493 | 76,673 |
| **`w4_chimera_mpu_wishbone_bridge`** | 4.58 | 2.22 | 0.00001 | **6.79** | 1,574 | 7,671 | 16,074 |
| **`w4_chimera_mpu_axi4_bridge`** | 4.41 | 2.30 | 0.00001 | **6.72** | 1,798 | 8,871 | 16,774 |
| **`mosaic_chimera_ctrl`** | 6.30 | 2.56 | 0.00001 | **8.86** | 2,450 | 11,410 | 19,680 |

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
./run_pnr.sh w4_ztso_snoop_banked            # rebuild standalone 14-FO4 4-bank Ztso
```
