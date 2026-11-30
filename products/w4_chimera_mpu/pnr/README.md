# MosaicRV W4-Chimera-MPU — 130nm Open-Silicon P&R Product Deliverables (`Sky130HD` & `IHP SG13G2`)

> **Honest Physical Attribution (`docs/validation-plan.md` §10.3):** Every die dimension, gate count, wirelength, DRC count, post-route `Fmax`, and power figure below is 100% measured directly from real end-to-end Yosys `0.69` (`read_slang` + `abc` + `hilomap`) + OpenROAD (`openroad/orfs:latest`) Place & Route (Floorplan → Explicit 4-Edge Perimeter Pin Placement → Global/Detailed Placement → CTS → Global/Detailed Routing → OpenRCX SPEF Parasitic Extraction → Post-Route STA & Liberty Power at `100 MHz` / `10.0 ns`). All **10/10** hardened macro runs (`5` on `sky130hd` + `5` on `ihp_sg13g2`) achieve **`0` TritonRoute DRC violations**.
>
> **Scope Disclosure:** These deliverables harden the complete **bus-exposing W4-Chimera-MPU product subsystem (`w4_chimera_mpu_bus_macro`)** — instantiating 7 canonical RTL modules (`w4_chimera_mpu_wishbone_bridge`, `w4_chimera_mpu_axi4_bridge`, `mosaic_ztso_snoop`, `mosaic_interrupt`, `mosaic_amo_unit`, `mosaic_chimera_ctrl`, and pipelined 64-bit `mosaic_alu`) with all standard industry bus, coherence, and IRQ pins explicitly placed around the die perimeter — together with its 4 standalone hardened sub-macros. They do not claim a full-core 64 KiB SRAM GDSII tapeout of `mosaic_core`.

## 1. Side-by-Side 130nm Open-Silicon Comparison (`Sky130HD 1.80V` vs `IHP SG13G2 1.20V`)

| Hardened Macro | PDK (`TT 25°C`) | Gate Equiv (`kGE`) | Die Size (`µm × µm`) | Die Area (`mm²`) | Final Util | Wirelength (`mm`) | DRC | Post-Route `Fmax` (`MHz`) | Power `@100 MHz` (`mW`) | Exposed Pins (W / E / N / S) |
|---|---|---:|---|---:|---:|---:|---:|---:|---:|---|
| **`w4_chimera_mpu_bus_macro`** | **Sky130HD** (`1.80V`) | 53.18 | `870.33 × 870.33` | **0.75747** | 28.0% | 1,569.76 | **0** | **87.4** | **33.70** | 207 / 346 / 137 / 367 (`1,057`) |
| **`w4_chimera_mpu_bus_macro`** | **IHP SG13G2** (`1.20V`) | 52.04 | `1060.16 × 1060.16` | **1.12394** | 35.0% | 1,887.67 | **0** | **99.1** (`+13.4%`) | **29.20** (`-13.4%`) | 207 / 346 / 137 / 367 (`1,057`) |
| **`w4_chimera_mpu_wishbone_bridge`** | **Sky130HD** (`1.80V`) | 3.28 | `327.02 × 327.02` | **0.10695** | 13.0% | 138.04 | **0** | **227.7** | **2.51** | 216 / 207 / 157 / 2 (`582`) |
| **`w4_chimera_mpu_wishbone_bridge`** | **IHP SG13G2** (`1.20V`) | 3.19 | `368.00 × 368.00` | **0.13543** | 20.0% | 172.36 | **0** | **291.4** (`+28.0%`) | **1.93** (`-23.1%`) | 216 / 207 / 157 / 2 (`582`) |
| **`w4_chimera_mpu_axi4_bridge`** | **Sky130HD** (`1.80V`) | 3.22 | `544.25 × 544.25` | **0.29620** | 4.0% | 208.46 | **0** | **192.8** | **2.45** | 216 / 346 / 157 / 2 (`721`) |
| **`w4_chimera_mpu_axi4_bridge`** | **IHP SG13G2** (`1.20V`) | 3.39 | `423.31 × 423.31` | **0.17919** | 16.0% | 181.04 | **0** | **286.3** (`+48.5%`) | **2.13** (`-13.1%`) | 216 / 346 / 157 / 2 (`721`) |
| **`mosaic_ztso_snoop`** (`LQ=16`) | **Sky130HD** (`1.80V`) | 19.88 | `475.20 × 475.20` | **0.22581** | 36.0% | 388.63 | **0** | **102.1** | **10.40** | 94 / 60 / 67 / 2 (`223`) |
| **`mosaic_ztso_snoop`** (`LQ=16`) | **IHP SG13G2** (`1.20V`) | 21.31 | `687.98 × 687.98` | **0.47332** | 35.0% | 557.75 | **0** | **130.8** (`+28.1%`) | **12.00** (`+15.4%`) | 94 / 60 / 67 / 2 (`223`) |
| **`mosaic_chimera_ctrl`** | **Sky130HD** (`1.80V`) | 4.72 | `527.25 × 527.25` | **0.27800** | 7.0% | 165.35 | **0** | **158.1** | **2.99** | 195 / 289 / 188 / 2 (`674`) |
| **`mosaic_chimera_ctrl`** | **IHP SG13G2** (`1.20V`) | 5.20 | `365.25 × 365.25` | **0.13341** | 33.0% | 181.90 | **0** | **226.7** (`+43.4%`) | **2.83** (`-5.4%`) | 195 / 289 / 188 / 2 (`674`) |

### Key 130nm Process Observations
- **Area vs Speed/Power Trade-off:** Sky130HD (`sky130_fd_sc_hd__nand2_1 = 3.7536 µm²`) yields **32.6% smaller die area** on core-limited `w4_chimera_mpu_bus_macro` (`0.757 mm²` vs `1.124 mm²`). IHP SG13G2 (`sg13g2_nand2_1 = 7.2576 µm²`, `1.20V` BiCMOS, finer `0.42 µm` `Metal3` horizontal pin pitch) delivers **+13.4% to +48.5% higher post-route Fmax** across every macro and **-13.4% lower total power** on `w4_chimera_mpu_bus_macro` (`29.20 mW` vs `33.70 mW @ 100 MHz`), while also shrinking pin-limited macros (`w4_chimera_mpu_axi4_bridge`, `mosaic_chimera_ctrl`) by `39–52%` thanks to its tighter horizontal pin track pitch.
- **Zero-DRC Routing Hygiene:** Both PDKs use Yosys `hilomap` tie-cell mapping (`sky130_fd_sc_hd__conb_1` and `sg13g2_tiehi`/`sg13g2_tielo`) eliminating DRT-0305 constant-net shorts, and keep signal trunks off `met1`/`Metal1` (`85%` `met1` GRT blockage on `sky130hd`, `Metal2–Metal5` on `ihp-sg13g2`).

## 2. Explicit 4-Edge Standard Industry Bus Pinout (`w4_chimera_mpu_bus_macro`)

| Die Edge | Pin Count | Standard Interface | Signal Groups (`pins.rpt`) |
|---|---:|---|---|
| **WEST (`left:*`)** | **207** | **64-bit Wishbone B4 Pipelined Master** | `wb_cyc_o`, `wb_stb_o`, `wb_we_o`, `wb_adr_o[63:0]`, `wb_dat_o[63:0]`, `wb_sel_o[7:0]`, `wb_lock_o`, `wb_stall_i`, `wb_ack_i`, `wb_err_i`, `wb_dat_i[63:0]` |
| **EAST (`right:*`)** | **346** | **64-bit AXI4 Master (`ID_W=4`, LOCK)** | `m_axi_aw*`, `m_axi_w*`, `m_axi_b*`, `m_axi_ar*`, `m_axi_r*` |
| **NORTH (`top:*`)** | **137** | **Coherent Ztso Snoop + Chimera v2 Ctrl** | `ztso_force_en_i`, `snoop_inv_valid_i`, `snoop_inv_all_i`, `snoop_inv_pa_i[63:0]`, `ztso_en_o`, `ztso_replay_*`, `ztso_snoop_busy_o`, `chimera_*` |
| **SOUTH (`bottom:*`)** | **367** | **Clock/Reset, IRQ, Core Port & Product ID** | `clk_i`, `rst_ni`, `rst_sync_o`, `irq_msip_i`, `irq_mtip_i`, `irq_meip_i`, `irq_seip_i`, `irq_valid_o`, `irq_cause_o[63:0]`, `irq_pending_o[2:0]`, `wfi_*`, `bus_*`, `core_*`, `product_*` |
| **TOTAL** | **1,057** | — | 100% explicitly constrained, 0 overflow, verified in `<pdk>/w4_chimera_mpu_bus_macro/pins.rpt` |

## 3. Directory Layout & Reproducibility

```text
products/w4_chimera_mpu/pnr/
├── README.md                          # This side-by-side 130nm summary
├── rtl/w4_chimera_mpu_bus_macro.sv    # 7-subsystem bus-exposing 130nm top RTL
├── scripts/run_130nm_pnr.py           # Unified Yosys read_slang + OpenROAD P&R driver
├── sky130hd/                          # SkyWater 130nm HD (1.80V) 0-DRC package (~3.1 MB)
│   ├── PNR_SIGNOFF.md
│   ├── metrics.json
│   ├── pin_order.cfg
│   ├── run_pnr.sh
│   └── <macro>/{*.def.gz,*_post_route.v.gz,*.sdc,*.rpt,openroad.log.gz,metrics.json}
└── ihp_sg13g2/                        # IHP 130nm BiCMOS SG13G2 (1.20V) 0-DRC package (~3.6 MB)
    ├── PNR_SIGNOFF.md
    ├── metrics.json
    ├── pin_order.cfg
    ├── run_pnr.sh
    └── <macro>/{*.def.gz,*_post_route.v.gz,*.sdc,*.rpt,openroad.log.gz,metrics.json}
```

Re-run either PDK cleanly in one command (requires native `yosys` + `slang.so` and `openroad/orfs:latest`):
```bash
./products/w4_chimera_mpu/pnr/sky130hd/run_pnr.sh
./products/w4_chimera_mpu/pnr/ihp_sg13g2/run_pnr.sh
```
