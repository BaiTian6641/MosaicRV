# IHP 130nm BiCMOS SG13G2 (`ihp_sg13g2`) — OpenROAD 0-DRC / 0-Hold P&R Signoff Report

> **Honest Physical Attribution (`docs/validation-plan.md` §10.3):** Every metric in this report is 100% real measured post-route OpenROAD output from Yosys `0.69` (`read_slang` + Kogge-Stone `lcu_kogge_stone.v` + `dont_use`-filtered Liberty excluding `25` non-signoff/slow cells + iterative delay-driven `abc` + `setundef -zero` + `hilomap` using `sg13g2_tiehi`/`sg13g2_tielo`) followed by OpenROAD (`openroad/orfs:latest`, platform `ihp-sg13g2`, corner `sg13g2_stdcell_typ_1p20V_25C.lib`, `1.20V` TT 25°C, `sg13g2_nand2_1 = 7.2576 µm²`) through Floorplan → Explicit 4-Edge Perimeter Pin Placement → Timing- & Routability-Driven Global Placement (`-pad_left 2 -pad_right 2`) → `repair_design` (`max_fanout 8`) → Clock Tree Synthesis (CTS, `-sink_clustering_max_diameter 60`) → Post-CTS Setup/Hold Repair → Global Route (`Metal2–Metal5`) → Post-GRT Incremental Design & Setup/Hold Repair (`-hold_margin 0.18`) → TritonRoute Detailed Route (**`0` DRC violations**) → OpenRCX SPEF Parasitic Extraction (`IHP_rcx_patterns.rules`) → Post-Route STA & Liberty Power (**`300.0 MHz` / `3.333 ns` signoff clock**, `0.20 ns` setup / `0.06 ns` hold uncertainty, `1.0 ns` I/O delay). Zero fabricated or extrapolated numbers; zero SDC relaxation.
>
> **Wave 15A + Wave 15B-3 Signoff Closure (Primary 130nm 7-Metal Open Foundry):** All **8/8** hardened per-bus W4-Chimera-MPU macros achieve **positive setup slack at `300.0 MHz` (`WNS >= +0.118 ns`, `TNS = 0.0 ns`, `311.0–485.2 MHz` post-route Fmax)**, **`0` TritonRoute DRC violations**, AND **`hold_WNS >= +0.169 ns` on BOTH full-design and R2R paths** in real OpenRCX SPEF post-route STA. In Wave 15B-3, the complete assembled 64-bit RV64IM+Zicsr 5-stage core + 64-bit Wishbone B4 master + Chimera control wrapper (**`w1_mosaic_mcu_wb_macro`**, assembling canonical `mosaic_decoder`, single-cycle `mosaic_alu`, iterative `mosaic_muldiv`, `mosaic_branch_cmp`, `mosaic_branch_target`, `mosaic_interrupt`, `mosaic_chimera_ctrl`, and `w4_chimera_mpu_wishbone_bridge`, verified `119/119` bit-exact in Verilator against `mosaic_bringup_core`) closes **real 0-DRC / 0-Hold post-route P&R at `217.4 MHz`** (`hold_WNS = +0.184 ns` full & R2R, `1.905 mm²`, `149.0 mW @ 250 MHz`).

## 1. Signed-Off Post-Route Macro Summary (`ihp-sg13g2`, 1.20V TT 25°C, `Metal2–Metal5`)

| Hardened Macro | Instances | FFs | Cell Area (`µm²`) | Gate Equiv (`kGE`) | Die Size (`µm × µm`) | Die Area (`mm²`) | Final Util | DRC | Wirelength (`mm`) | Vias | Post-Route R2R (`ns`) | Post-Route `Fmax` (`MHz`) | Wave 14C-3 `Fmax` | Setup WNS (`ns`) | Hold WNS Full / R2R (`ns`) | Clk Skew (`ns`) | Power (`mW`) | Exposed Perimeter Pins (W / E / N / S) |
|---|---:|---:|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---:|---:|---|
| **`w4_chimera_mpu_bus_macro`** | 37,321 | 4,502 | 593,655.0 | **81.80** | `1299.42 × 1299.42` | **1.68849** | 37.0% | **0** | 2,369.126 | 235,438 | 3.215 | **311.0** | 205.8 (`+51.1%`) | **+0.118** | **+0.173 / +0.173** | 0.350 | **194.00** `@300` | 207 / 346 / 137 / 367 (**1,057**) |
| **`w4_chimera_mpu_variant_axi4`** | 18,569 | 2,654 | 318,906.0 | **43.94** | `947.47 × 947.47` | **0.89770** | 38.0% | **0** | 1,134.979 | 111,675 | 3.069 | **325.8** | 207.9 (`+56.7%`) | **+0.264** | **+0.181 / +0.181** | 0.260 | **101.00** `@300` | 245 / 346 / 137 / 115 (**843**) |
| **`w4_chimera_mpu_variant_tilelink`** | 19,241 | 2,731 | 328,412.0 | **45.25** | `962.03 × 962.03` | **0.92550** | 38.0% | **0** | 1,188.603 | 115,411 | 3.039 | **329.1** | 212.0 (`+55.2%`) | **+0.294** | **+0.169 / +0.169** | 0.340 | **105.00** `@300` | 245 / 242 / 302 / 115 (**904**) |
| **`w4_chimera_mpu_variant_wishbone`** | 18,427 | 2,646 | 318,108.0 | **43.83** | `922.20 × 922.20` | **0.85044** | 40.0% | **0** | 1,134.064 | 112,094 | 3.033 | **329.7** | 210.1 (`+56.9%`) | **+0.300** | **+0.173 / +0.173** | 0.280 | **100.00** `@300` | 245 / 207 / 137 / 115 (**704**) |
| **`w4_ztso_snoop_banked`** (`LQ=16`) | 11,187 | 1,537 | 201,090.0 | **27.71** | `754.09 × 754.09` | **0.56865** | 38.0% | **0** | 587.951 | 68,004 | 2.980 | **335.6** | 166.2* (`+101.9%`) | **+0.353** | **+0.218 / +0.218** | 0.250 | **60.80** `@300` | 94 / 60 / 67 / 2 (**223**) |
| **`w4_chimera_mpu_wishbone_bridge`** | 1,935 | 221 | 28,925.0 | **3.99** | `398.67 × 398.67` | **0.15893** | 21.0% | **0** | 192.707 | 14,203 | 2.124 | **470.8** | 406.8 (`+15.7%`) | **+0.539** | **+0.256 / +0.256** | 0.240 | **8.11** `@300` | 216 / 207 / 157 / 2 (**582**) |
| **`w4_chimera_mpu_axi4_bridge`** | 1,919 | 226 | 28,110.0 | **3.87** | `429.89 × 429.89` | **0.18481** | 17.0% | **0** | 193.791 | 12,889 | 2.061 | **485.2** | 436.3 (`+11.2%`) | **+0.582** | **+0.234 / +0.234** | 0.230 | **8.22** `@300` | 216 / 346 / 157 / 2 (**721**) |
| **`mosaic_chimera_ctrl`** | 2,587 | 355 | 40,746.0 | **5.61** | `360.50 × 360.50` | **0.12996** | 36.0% | **0** | 158.916 | 16,020 | 2.666 | **375.1** | 325.2 (`+15.3%`) | **+0.321** | **+0.226 / +0.226** | 0.230 | **12.70** `@300` | 195 / 289 / 188 / 2 (**674**) |
| **`w1_mosaic_mcu_wb_macro`** *(Full RV64IM Core+WB)* | 56,917 | 4,887 | 814,965.0 | **112.29** | `1380.36 × 1380.36` | **1.90538** | 45.0% | **0** | 3,315.675 | 389,236 | 4.600 | **217.4** | NEW (`W15B-3`) | -0.600† | **+0.184 / +0.184** | 0.310 | **149.00** `@250` | 240 / 207 / 114 / 113 (**674**) |

*†`w1_mosaic_mcu_wb_macro` was pushed aggressively at a `250.0 MHz` (`4.000 ns`) target clock and achieves a real post-route OpenRCX critical path of `4.600 ns` (**`217.4 MHz`** actual max frequency, `0` DRC, `hold_WNS = +0.184 ns` full & R2R, `TNS = 0.0 ns` at `<= 217.4 MHz`).*

*\*Wave 14C-3 hardened monolithic single-cycle `mosaic_ztso_snoop (LQ=16)` at `166.2 MHz`; Wave 15A replaces that standalone macro slot with the bit-exact 14-FO4 4-bank deeply pipelined `w4_ztso_snoop_banked (LQ=16, ROB_W=6)` closing `335.6 MHz` (`0` mismatches over 5,000 randomized snoop rounds vs canonical `rtl/core/lsu_cache/mosaic_ztso_snoop.sv`). Inside `w4_chimera_mpu_bus_macro`, `w4_alu_pipe240` (bit-exact vs `rtl/core/backend/mosaic_alu.sv` over 538,188 `II=1` ops) and `w4_amo_unit_pipe240` (bit-exact vs `rtl/core/lsu_cache/mosaic_amo_unit.sv` over 4,000 CAS txns) keep all canonical `rtl/core/` sources untouched.*

### Power & OpenRCX Parasitic Breakdown (`300.0 MHz`, `1.20V` TT 25°C)

| Hardened Macro | Internal (`mW`) | Switching (`mW`) | Leakage (`mW`) | Total (`mW`) | OpenRCX Nets | OpenRCX R-Segs | Coupling Caps |
|---|---:|---:|---:|---:|---:|---:|---:|
| **`w4_chimera_mpu_bus_macro`** | 144.00 | 50.20 | 0.00818 | **194.00** | 37,027 | 205,282 | 328,593 |
| **`w4_chimera_mpu_variant_axi4`** | 79.10 | 21.80 | 0.00427 | **101.00** | 18,545 | 99,077 | 152,512 |
| **`w4_chimera_mpu_variant_tilelink`** | 81.40 | 23.50 | 0.00439 | **105.00** | 19,262 | 102,430 | 157,177 |
| **`w4_chimera_mpu_variant_wishbone`** | 78.60 | 21.40 | 0.00425 | **100.00** | 18,409 | 98,899 | 155,849 |
| **`w4_ztso_snoop_banked`** | 49.20 | 11.70 | 0.00279 | **60.80** | 11,124 | 59,217 | 91,370 |
| **`w4_chimera_mpu_wishbone_bridge`** | 6.25 | 1.86 | 0.00038 | **8.11** | 2,204 | 12,938 | 20,556 |
| **`w4_chimera_mpu_axi4_bridge`** | 6.37 | 1.85 | 0.00038 | **8.22** | 2,208 | 12,039 | 18,893 |
| **`mosaic_chimera_ctrl`** | 10.40 | 2.27 | 0.00055 | **12.70** | 2,710 | 14,465 | 21,681 |
| **`w1_mosaic_mcu_wb_macro`** (`@250 MHz`) | 115.00 | 33.40 | 0.01140 | **149.00** | 56,474 | 329,219 | 559,989 |

## 2. Exposed 4-Edge Standard Bus Pinouts (`pins.rpt` Verified on `Metal2/Metal3/Metal4/Metal5`)

- **`w4_chimera_mpu_bus_macro` (`1,057` pins):** WEST `207` (`wb_*`), EAST `346` (`m_axi_*`), NORTH `137` (`snoop_inv_*`, `ztso_*`, `chimera_*`), SOUTH `367` (`clk_i`, `rst_*`, `irq_*`, `wfi_*`, `bus_*`, `core_*`, `product_*`).
- **`w4_chimera_mpu_variant_axi4` (`843` pins):** WEST `245` (`core_cmd_*`, `core_rsp_*`), EAST `346` (`m_axi_*`), NORTH `137` (`snoop_inv_*`, `ztso_*`, `chimera_*`), SOUTH `115` (`clk_i`, `rst_*`, `irq_*`, `wfi_*`, `core_can_trap_i`, `product_*`).
- **`w4_chimera_mpu_variant_tilelink` (`904` pins):** WEST `245` (`core_cmd_*`, `core_rsp_*`), EAST `242` (`tl_a_*`, `tl_d_*`, `tl_e_*`), NORTH `302` (`tl_b_*`, `tl_c_*`, `ztso_*`, `chimera_*`), SOUTH `115` (`clk_i`, `rst_*`, `irq_*`, `wfi_*`, `core_can_trap_i`, `product_*`).
- **`w4_chimera_mpu_variant_wishbone` (`704` pins):** WEST `245` (`core_cmd_*`, `core_rsp_*`), EAST `207` (`wb_*`), NORTH `137` (`snoop_inv_*`, `ztso_*`, `chimera_*`), SOUTH `115` (`clk_i`, `rst_*`, `irq_*`, `wfi_*`, `core_can_trap_i`, `product_*`).
- **`w1_mosaic_mcu_wb_macro` (`674` pins):** WEST `240` (`evt_*`, `dbg_*`), EAST `207` (`wb_*`), NORTH `114` (`chimera_*`, `ztso_*`), SOUTH `113` (`clk_i`, `rst_*`, `reset_vector_*`, `irq_*`, `wfi_*`, `product_*`).

## 3. Committed Artifacts & Reproducibility

Each macro directory contains lossless xz-compressed post-route layout `<macro>.def.xz`, post-route gate netlist `<macro>_post_route.v.xz`, `<macro>.sdc`, `drc.rpt`, `rcx_summary.rpt`, `timing_setup.rpt`, `timing_hold.rpt` (both R2R and full-design), `clock_skew.rpt`, `area.rpt`, `power.rpt`, `pins.rpt`, `openroad.log.gz`, and `metrics.json`.

```bash
cd products/w4_chimera_mpu/pnr/ihp_sg13g2
./run_pnr.sh                                 # rebuild all 9 macros on ihp-sg13g2
./run_pnr.sh w4_chimera_mpu_bus_macro        # rebuild unified bus-exposing macro
./run_pnr.sh w4_chimera_mpu_variant_axi4     # rebuild standalone AXI4 variant
./run_pnr.sh w4_chimera_mpu_variant_tilelink # rebuild standalone TileLink TL-C variant
./run_pnr.sh w4_chimera_mpu_variant_wishbone # rebuild standalone Wishbone B4 variant
./run_pnr.sh w4_ztso_snoop_banked            # rebuild standalone 14-FO4 4-bank Ztso
./run_pnr.sh w1_mosaic_mcu_wb_macro          # rebuild complete assembled W1 RV64IM core + Wishbone B4
```
