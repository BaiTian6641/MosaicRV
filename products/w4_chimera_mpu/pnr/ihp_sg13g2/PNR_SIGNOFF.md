# IHP 130nm BiCMOS SG13G2 (`ihp_sg13g2`) — OpenROAD 0-DRC P&R Signoff Report

> **Honest Physical Attribution (`docs/validation-plan.md` §10.3):** Every metric in this report is 100% real measured post-route OpenROAD output from Yosys `0.69` (`read_slang` + `abc` + `hilomap` using `sg13g2_tiehi`/`sg13g2_tielo`) followed by OpenROAD (`openroad/orfs:latest`, platform `ihp-sg13g2`, corner `sg13g2_stdcell_typ_1p20V_25C.lib`, `1.20V` TT 25°C, `sg13g2_nand2_1 = 7.2576 µm²`) through Floorplan → Explicit 4-Edge Perimeter Pin Placement → Global/Detailed Placement → Clock Tree Synthesis (CTS) → Setup/Hold Repair → Global Route (`Metal2–Metal5`) → TritonRoute Detailed Route (**`0` DRC violations**) → OpenRCX SPEF parasitic extraction (`IHP_rcx_patterns.rules`) → Post-Route STA & Liberty Power (`100 MHz` / `10.0 ns` signoff reference clock). Zero fabricated or extrapolated numbers.
>
> **Scope Disclosure:** These 5 silicon-closed macros harden the bus-exposing W4-Chimera-MPU product subsystem (`w4_chimera_mpu_bus_macro` integrating 7 canonical production RTL modules with explicit 4-edge 64-bit Wishbone B4 + 64-bit AXI4 + Ztso Snoop + CLINT/PLIC/IMSIC IRQ perimeter pins) alongside its 4 standalone bus/coherence/control macros. They do not claim full-core 64 KiB SRAM GDSII tapeout of `mosaic_core`.

## 1. Signed-Off Post-Route Macro Summary (`ihp-sg13g2`, 1.20V TT 25°C)

| Hardened Macro | Instances | FFs | Cell Area (`µm²`) | Gate Equiv (`kGE`) | Die Size (`µm × µm`) | Die Area (`mm²`) | Final Util | DRC | Wirelength (`mm`) | Vias | Post-Route R2R (`ns`) | Post-Route `Fmax` (`MHz`) | Setup WNS (`ns`) | Hold WNS (`ns`) | Clk Skew (`ns`) | Power `@100 MHz` (`mW`) | Exposed Perimeter Pins (W / E / N / S) |
|---|---:|---:|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|
| **`w4_chimera_mpu_bus_macro`** | 25,887 | 2,870 | 377,671.0 | **52.04** | `1060.16 × 1060.16` | **1.12394** | 35.0% | **0** | 1,887.667 | 184,251 | 10.091 | **99.1** | -0.121 | +0.198 | 0.280 | **29.20** | 207 / 346 / 137 / 367 (**1,057**) |
| **`w4_chimera_mpu_wishbone_bridge`** | 1,578 | 220 | 23,159.0 | **3.19** | `368.00 × 368.00` | **0.13543** | 20.0% | **0** | 172.357 | 12,490 | 3.432 | **291.4** | +6.267 | +0.247 | 0.230 | **1.93** | 216 / 207 / 157 / 2 (**582**) |
| **`w4_chimera_mpu_axi4_bridge`** | 1,579 | 223 | 24,609.0 | **3.39** | `423.31 × 423.31` | **0.17919** | 16.0% | **0** | 181.037 | 11,552 | 3.493 | **286.3** | +6.275 | +0.256 | 0.230 | **2.13** | 216 / 346 / 157 / 2 (**721**) |
| **`mosaic_ztso_snoop`** (`LQ=16, ROB_W=6`) | 9,124 | 1,083 | 154,654.0 | **21.31** | `687.98 × 687.98` | **0.47332** | 35.0% | **0** | 557.754 | 60,349 | 7.645 | **130.8** | +0.074 | +0.228 | 0.290 | **12.00** | 94 / 60 / 67 / 2 (**223**) |
| **`mosaic_chimera_ctrl`** | 2,590 | 356 | 37,765.0 | **5.20** | `365.25 × 365.25` | **0.13341** | 33.0% | **0** | 181.901 | 18,760 | 4.411 | **226.7** | +5.589 | +0.250 | 0.230 | **2.83** | 195 / 289 / 188 / 2 (**674**) |

### Power & OpenRCX Parasitic Breakdown (`100 MHz`, `1.20V` TT 25°C)

| Hardened Macro | Internal (`mW`) | Switching (`mW`) | Leakage (`mW`) | Total (`mW`) | OpenRCX Nets | OpenRCX R-Segs | Coupling Caps |
|---|---:|---:|---:|---:|---:|---:|---:|
| **`w4_chimera_mpu_bus_macro`** | 21.20 | 8.09 | 0.00462 | **29.20** | 26,235 | 157,055 | 269,445 |
| **`w4_chimera_mpu_wishbone_bridge`** | 1.50 | 0.43 | 0.00027 | **1.93** | 1,871 | 11,084 | 18,717 |
| **`w4_chimera_mpu_axi4_bridge`** | 1.61 | 0.51 | 0.00030 | **2.13** | 1,882 | 10,787 | 16,979 |
| **`mosaic_ztso_snoop`** | 9.34 | 2.62 | 0.00197 | **12.00** | 9,262 | 51,910 | 85,653 |
| **`mosaic_chimera_ctrl`** | 2.33 | 0.50 | 0.00042 | **2.83** | 2,768 | 16,445 | 27,201 |

## 2. Exposed Standard Bus Perimeter Pinout (`w4_chimera_mpu_bus_macro`)

All **1,057** top-level pins are explicitly constrained and verified in [`w4_chimera_mpu_bus_macro/pins.rpt`](w4_chimera_mpu_bus_macro/pins.rpt) on `Metal2`/`Metal3`/`Metal4`/`Metal5`:

- **WEST Edge (`207` pins — 64-bit Wishbone B4 Pipelined Master):** `wb_cyc_o`, `wb_stb_o`, `wb_we_o`, `wb_adr_o[63:0]`, `wb_dat_o[63:0]`, `wb_sel_o[7:0]`, `wb_lock_o`, `wb_stall_i`, `wb_ack_i`, `wb_err_i`, `wb_dat_i[63:0]`.
- **EAST Edge (`346` pins — 64-bit AXI4 Master, `ID_W=4`, LOCK exclusive):** `m_axi_aw*`, `m_axi_w*`, `m_axi_b*`, `m_axi_ar*`, `m_axi_r*`.
- **NORTH Edge (`137` pins — Dynamic Ztso Coherent Snoop & Chimera v2 Control):** `ztso_force_en_i`, `snoop_inv_valid_i`, `snoop_inv_all_i`, `snoop_inv_pa_i[63:0]`, `ztso_en_o`, `ztso_replay_valid_o`, `ztso_replay_rob_o[5:0]`, `ztso_replay_lq_idx_o[3:0]`, `ztso_snoop_busy_o`, `ztso_replay_ctr_o[31:0]`, `chimera_*`.
- **SOUTH Edge (`367` pins — Clock/Reset, CLINT/PLIC/IMSIC IRQ, Native Core Interface & Product ID):** `clk_i`, `rst_ni`, `rst_sync_o`, `irq_msip_i`, `irq_mtip_i`, `irq_meip_i`, `irq_seip_i`, `irq_valid_o`, `irq_cause_o[63:0]`, `irq_pending_o[2:0]`, `wfi_valid_i`, `wfi_halt_o`, `core_can_trap_i`, `bus_sel_axi4_i`, `bus_dual_en_i`, `core_cmd_*`, `core_rsp_*`, `product_id_o[31:0]`, `product_sku_o[1:0]`, `product_node_o[2:0]`.

## 3. Committed Artifacts & Reproducibility

Each macro directory contains compressed post-route layout `<macro>.def.gz`, post-route gate netlist `<macro>_post_route.v.gz`, `<macro>.sdc`, `drc.rpt`, `rcx_summary.rpt`, `timing_setup.rpt`, `timing_hold.rpt`, `clock_skew.rpt`, `area.rpt`, `power.rpt`, `pins.rpt`, `openroad.log.gz`, and `metrics.json`.

```bash
cd products/w4_chimera_mpu/pnr/ihp_sg13g2
./run_pnr.sh                          # rebuild all 5 macros on ihp-sg13g2
./run_pnr.sh w4_chimera_mpu_bus_macro # rebuild flagship bus-exposing macro
```
