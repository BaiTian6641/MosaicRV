# MosaicRV W4-Chimera-MPU — 130nm Open-Silicon P&R Product Deliverables (`Sky130HD` & `IHP SG13G2`)

> **Honest Physical Attribution (`docs/validation-plan.md` §10.3):** Every die dimension, gate count, wirelength, DRC count, post-route `Fmax`, setup/hold slack, and power figure below is 100% measured directly from real end-to-end Yosys `0.69` (`read_slang` + Kogge-Stone parallel-prefix `lcu_kogge_stone.v` + `dont_use`-filtered Liberty excluding `lpflow_*`, `*_0`, `dl*`, `sdf*`, `bufbuf*`, and slow 4-stack cells + iterative delay-driven `abc` + `setundef -zero` + `hilomap`) + OpenROAD (`openroad/orfs:latest`) Place & Route (Floorplan → Explicit 4-Edge Perimeter Pin Placement → Timing- & Routability-Driven Global Placement → `repair_design` (`max_fanout 8`) → CTS → Post-CTS & Post-GRT Incremental Setup/Hold Repair → TritonRoute Detailed Route → OpenRCX SPEF Parasitic Extraction → Post-Route STA & Liberty Power at **`240.0 MHz`** Sky130HD / **`300.0 MHz`** IHP SG13G2). All **16/16** hardened macro runs (`8` on `sky130hd` + `8` on `ihp_sg13g2`) achieve **positive setup slack (`WNS >= +0.039 ns`)**, **`0` TritonRoute DRC violations**, AND **`hold_WNS >= +0.169 ns` on BOTH full-design and R2R paths (0 hold violations)**.
>
> **Scope Disclosure:** These deliverables harden the unified **bus-exposing W4-Chimera-MPU product subsystem (`w4_chimera_mpu_bus_macro`)**, all **3 standalone per-bus formal product variant macros** (`w4_chimera_mpu_variant_axi4`, `w4_chimera_mpu_variant_tilelink`, `w4_chimera_mpu_variant_wishbone` — each wrapping its canonical bus bridge, 14-FO4 4-bank 16-entry dynamic `w4_ztso_snoop_banked`, `mosaic_chimera_ctrl`, and `mosaic_interrupt` with explicit 4-edge perimeter bus pins), and 4 standalone hardened sub-macros (`w4_ztso_snoop_banked`, `w4_chimera_mpu_wishbone_bridge`, `w4_chimera_mpu_axi4_bridge`, `mosaic_chimera_ctrl`). All canonical `rtl/core/` sources remain untouched; the Wave 15A 14–15 FO4 pipelined physical microarchitecture (`w4_alu_pipe240.sv`, `w4_amo_unit_pipe240.sv`, `w4_ztso_snoop_banked.sv`) lives strictly under `products/w4_chimera_mpu/pnr/rtl/` with 100% bit-exact Verilator equivalence proofs against `rtl/core/`. They do not claim a full-core 64 KiB SRAM GDSII tapeout of `mosaic_core`.

## 1. Wave 14C-3 → Wave 15A `>= 240 MHz` Sky130HD / `>= 300 MHz` IHP SG13G2 Closure

Wave 15A eliminates the 25–28 logic-level bottlenecks diagnosed in Wave 14C-3 (`149.8 MHz` Sky130HD / `205.8 MHz` IHP SG13G2) while keeping **identical conservative SDC constraints** (`0.25 ns` setup / `0.08 ns` hold uncertainty on Sky130HD; `0.20 ns` setup / `0.06 ns` hold uncertainty on IHP SG13G2; `1.0 ns` I/O delay on all primary pins; zero SDC relaxation):

1. **15-FO4 2-Stage `II=1` Split-Pipeline 64-bit ALU (`rtl/w4_alu_pipe240.sv`):** Replaces single-cycle `mosaic_alu` inside `w4_chimera_mpu_bus_macro` with a 2-stage `II=1` physical datapath featuring 4×16-bit shared-prefix Kogge-Stone dual carry-select adders (strictly 4 prefix levels), 3+3 split 127→64 funnel shifter, split LZC/CPOP trees, carry-free Cortadella adder zero-detect, and Stage-2 logic zero-detect + registered `zero_o`. Verified **100% bit-exact against `rtl/core/mosaic_alu.sv`** across **538,188 `II=1` operations** (both FULL `Zbc`/`Zbkx` and PROD configs, `0` mismatches).
2. **14-FO4 Deeply Pipelined 4-Bank 16-Entry Dynamic `Ztso` (`rtl/w4_ztso_snoop_banked.sv`):** Replaces the Wave 14C monolithic `mosaic_ztso_snoop` (`115.2 / 166.2 MHz`) and 2-stage wrapper with a 4-stage (`S0` bank-replicated control capture → `S1` split 29b+29b half-tag compare → `S2` per-bank 4-entry parallel 6-comparator oldest-age select → `S3` 4-way global parallel oldest-ROB select + registered self-clear feedback) engine preserving full 16-entry `Ztso` semantics. Verified **100% exact against `rtl/core/mosaic_ztso_snoop.sv`** across **5,000 randomized snoop rounds** (`2,423` replays, `0` mismatches).
3. **15-FO4 Pipelined Zacas/Zabha AMO CAS FSM (`rtl/w4_amo_unit_pipe240.sv`):** Inserts one registered `CAS_CMP` slice between `CAS_RD_WAIT` (byte-lane right shift) and `CAS_WR_REQ` (compare + parallel unconditional swap lane-merge) while holding `cas_lock_o == 1'b1` unbroken across read-compare-write. Verified **100% exact against `rtl/core/mosaic_amo_unit.sv`** across **4,000 randomized CAS transactions** (`B/H/W/D/Q`, `800` 128-bit quad ops, `0` lock drops, `0` mismatches).
4. **Strict Physical Flow (`scripts/run_130nm_pnr.py`):** Injects `dont_use : true;` into cached Liberty copies for Yosys `dfflibmap`/`abc` matching OpenROAD `set_dont_use` (`192` Sky130HD slow/lpflow/`*_0`/high-stack cells and `25` IHP SG13G2 cells excluded — **`0` `lpflow_*` and `0` `*_0` cells** in all 8 post-route Sky130HD netlists), tightens `max_fanout 8`, targets `240.0 MHz` (`4.167 ns`) Sky130HD and `300.0 MHz` (`3.333 ns`) IHP SG13G2, and checks both R2R and full-design OpenRCX hold slack (`>= +0.105 ns` ECO trigger).

| Macro | Sky130HD Wave 14C-3 → **Wave 15A `Fmax`** | Sky130HD Wave 15A Hold (Full / R2R) | IHP SG13G2 Wave 14C-3 → **Wave 15A `Fmax`** | IHP SG13G2 Wave 15A Hold (Full / R2R) |
|---|---|---|---|---|
| **`w4_chimera_mpu_bus_macro`** | `149.8` → **`242.2 MHz`** (**`+61.7%`**) | **`+0.199 / +0.273 ns`** (MET) | `205.8` → **`311.0 MHz`** (**`+51.1%`**) | **`+0.173 / +0.173 ns`** (MET) |
| **`w4_chimera_mpu_variant_axi4`** | `152.3` → **`260.2 MHz`** (**`+70.8%`**) | **`+0.216 / +0.268 ns`** (MET) | `207.9` → **`325.8 MHz`** (**`+56.7%`**) | **`+0.181 / +0.181 ns`** (MET) |
| **`w4_chimera_mpu_variant_tilelink`** | `152.1` → **`267.1 MHz`** (**`+75.6%`**) | **`+0.251 / +0.260 ns`** (MET) | `212.0` → **`329.1 MHz`** (**`+55.2%`**) | **`+0.169 / +0.169 ns`** (MET) |
| **`w4_chimera_mpu_variant_wishbone`** | `150.0` → **`264.0 MHz`** (**`+76.0%`**) | **`+0.227 / +0.277 ns`** (MET) | `210.1` → **`329.7 MHz`** (**`+56.9%`**) | **`+0.173 / +0.173 ns`** (MET) |
| **`w4_ztso_snoop_banked`** *(vs W14C mono `mosaic_ztso_snoop`)* | `115.2` → **`271.1 MHz`** (**`+135.3%`**) | **`+0.298 / +0.361 ns`** (MET) | `166.2` → **`335.6 MHz`** (**`+101.9%`**) | **`+0.218 / +0.218 ns`** (MET) |
| **`w4_chimera_mpu_wishbone_bridge`** | `363.1` → **`365.6 MHz`** (`+0.7%`) | **`+0.389 / +0.389 ns`** (MET) | `406.8` → **`470.8 MHz`** (`+15.7%`) | **`+0.256 / +0.256 ns`** (MET) |
| **`w4_chimera_mpu_axi4_bridge`** | `364.2` → **`355.6 MHz`** (`-2.4%`) | **`+0.377 / +0.377 ns`** (MET) | `436.3` → **`485.2 MHz`** (`+11.2%`) | **`+0.234 / +0.234 ns`** (MET) |
| **`mosaic_chimera_ctrl`** | `282.1` → **`304.9 MHz`** (`+8.1%`) | **`+0.364 / +0.364 ns`** (MET) | `325.2` → **`375.1 MHz`** (`+15.3%`) | **`+0.226 / +0.226 ns`** (MET) |

## 2. Side-by-Side 130nm Open-Silicon Matrix (`Sky130HD 1.80V` vs `IHP SG13G2 1.20V`)

| Hardened Macro | PDK (`TT 25°C`) | Gate Equiv (`kGE`) | Die Size (`µm × µm`) | Die Area (`mm²`) | Final Util | Wirelength (`mm`) | DRC | Post-Route `Fmax` (`MHz`) | Setup WNS (`ns`) | Hold WNS Full / R2R (`ns`) | Power (`mW`) | Exposed Pins (W / E / N / S) |
|---|---|---:|---|---:|---:|---:|---:|---:|---:|---|---:|---|
| **`w4_chimera_mpu_bus_macro`** | **Sky130HD** (`1.80V`) | 75.25 | `981.74 × 981.74` | **0.96381** | 31.0% | 1,772.00 | **0** | **242.2** | **+0.039** | **+0.199 / +0.273** | **153.00** `@240` | 207 / 346 / 137 / 367 (`1,057`) |
| **`w4_chimera_mpu_bus_macro`** | **IHP SG13G2** (`1.20V`) | 81.80 | `1299.42 × 1299.42` | **1.68849** | 37.0% | 2,369.13 | **0** | **311.0** (`+28.4%`) | **+0.118** | **+0.173 / +0.173** | **194.00** `@300` | 207 / 346 / 137 / 367 (`1,057`) |
| **`w4_chimera_mpu_variant_axi4`** | **Sky130HD** (`1.80V`) | 39.26 | `700.91 × 700.91` | **0.49128** | 32.0% | 748.95 | **0** | **260.2** | **+0.317** | **+0.216 / +0.268** | **75.40** `@240` | 245 / 346 / 137 / 115 (`843`) |
| **`w4_chimera_mpu_variant_axi4`** | **IHP SG13G2** (`1.20V`) | 43.94 | `947.47 × 947.47` | **0.89770** | 38.0% | 1,134.98 | **0** | **325.8** (`+25.2%`) | **+0.264** | **+0.181 / +0.181** | **101.00** `@300` | 245 / 346 / 137 / 115 (`843`) |
| **`w4_chimera_mpu_variant_tilelink`** | **Sky130HD** (`1.80V`) | 39.65 | `709.43 × 709.43` | **0.50329** | 31.0% | 785.49 | **0** | **267.1** | **+0.409** | **+0.251 / +0.260** | **77.90** `@240` | 245 / 242 / 302 / 115 (`904`) |
| **`w4_chimera_mpu_variant_tilelink`** | **IHP SG13G2** (`1.20V`) | 45.25 | `962.03 × 962.03` | **0.92550** | 38.0% | 1,188.60 | **0** | **329.1** (`+23.2%`) | **+0.294** | **+0.169 / +0.169** | **105.00** `@300` | 245 / 242 / 302 / 115 (`904`) |
| **`w4_chimera_mpu_variant_wishbone`** | **Sky130HD** (`1.80V`) | 39.08 | `676.04 × 676.04` | **0.45703** | 34.0% | 767.17 | **0** | **264.0** | **+0.317** | **+0.227 / +0.277** | **73.40** `@240` | 245 / 207 / 137 / 115 (`704`) |
| **`w4_chimera_mpu_variant_wishbone`** | **IHP SG13G2** (`1.20V`) | 43.83 | `922.20 × 922.20` | **0.85044** | 40.0% | 1,134.06 | **0** | **329.7** (`+24.9%`) | **+0.300** | **+0.173 / +0.173** | **100.00** `@300` | 245 / 207 / 137 / 115 (`704`) |
| **`w4_ztso_snoop_banked`** (`LQ=16`) | **Sky130HD** (`1.80V`) | 24.43 | `544.89 × 544.89` | **0.29691** | 33.0% | 400.49 | **0** | **271.1** | **+0.479** | **+0.298 / +0.361** | **38.20** `@240` | 94 / 60 / 67 / 2 (`223`) |
| **`w4_ztso_snoop_banked`** (`LQ=16`) | **IHP SG13G2** (`1.20V`) | 27.71 | `754.09 × 754.09` | **0.56865** | 38.0% | 587.95 | **0** | **335.6** (`+23.8%`) | **+0.353** | **+0.218 / +0.218** | **60.80** `@300` | 94 / 60 / 67 / 2 (`223`) |
| **`w4_chimera_mpu_wishbone_bridge`** | **Sky130HD** (`1.80V`) | 3.40 | `340.19 × 340.19` | **0.11573** | 13.0% | 142.53 | **0** | **365.6** | **+0.735** | **+0.389 / +0.389** | **6.79** `@240` | 216 / 207 / 157 / 2 (`582`) |
| **`w4_chimera_mpu_wishbone_bridge`** | **IHP SG13G2** (`1.20V`) | 3.99 | `398.67 × 398.67` | **0.15893** | 21.0% | 192.71 | **0** | **470.8** (`+28.8%`) | **+0.539** | **+0.256 / +0.256** | **8.11** `@300` | 216 / 207 / 157 / 2 (`582`) |
| **`w4_chimera_mpu_axi4_bridge`** | **Sky130HD** (`1.80V`) | 3.60 | `563.37 × 563.37` | **0.31738** | 5.0% | 216.36 | **0** | **355.6** | **+0.747** | **+0.377 / +0.377** | **6.72** `@240` | 216 / 346 / 157 / 2 (`721`) |
| **`w4_chimera_mpu_axi4_bridge`** | **IHP SG13G2** (`1.20V`) | 3.87 | `429.89 × 429.89` | **0.18481** | 17.0% | 193.79 | **0** | **485.2** (`+36.4%`) | **+0.582** | **+0.234 / +0.234** | **8.22** `@300` | 216 / 346 / 157 / 2 (`721`) |
| **`mosaic_chimera_ctrl`** | **Sky130HD** (`1.80V`) | 5.24 | `515.76 × 515.76` | **0.26601** | 8.0% | 145.07 | **0** | **304.9** | **+0.417** | **+0.364 / +0.364** | **8.86** `@240` | 195 / 289 / 188 / 2 (`674`) |
| **`mosaic_chimera_ctrl`** | **IHP SG13G2** (`1.20V`) | 5.61 | `360.50 × 360.50` | **0.12996** | 36.0% | 158.92 | **0** | **375.1** (`+23.0%`) | **+0.321** | **+0.226 / +0.226** | **12.70** `@300` | 195 / 289 / 188 / 2 (`674`) |

### Key 130nm Process & Product Observations
- **Shorter Routed Wirelength Alongside +51% to +135% Fmax Jump:** Thanks to 4-bank fanout-replicated `w4_ztso_snoop_banked` and Yosys `dont_use`-filtered Liberty synthesis, routed wirelength dropped `-14%` to `-19%` on all 3 per-bus product variants (`749–785 mm` vs Wave 14C's `897–930 mm` on Sky130HD; `1,134–1,189 mm` vs `1,254–1,420 mm` on IHP SG13G2) and `-5%` on `w4_chimera_mpu_bus_macro` (`1,772 / 2,369 mm` vs `1,809 / 2,502 mm`).
- **Compact Die Footprint:** Sky130HD (`3.7536 µm²` NAND2) delivers **`0.457–0.503 mm²`** per standalone per-bus product variant (`45–46%` smaller than IHP SG13G2's `0.850–0.926 mm²`) while closing **`260.2–267.1 MHz`** (`+0.317` to `+0.409 ns` setup slack @ `240 MHz`) with `0` DRC and `>= +0.216 ns` hold slack.
- **Standalone Per-Bus Variant Choice:**
  - **`w4_chimera_mpu_variant_wishbone`** (`0.457 mm²` Sky130HD / `0.850 mm²` IHP, `704` pins, **`264.0 / 329.7 MHz`**) is the smallest open-silicon Caravel/Wishbone B4 drop-in.
  - **`w4_chimera_mpu_variant_axi4`** (`0.491 mm²` Sky130HD / `0.898 mm²` IHP, `843` pins, **`260.2 / 325.8 MHz`**) exposes full 64-bit AMBA AXI4 (`AW/W/B/AR/R`, `ID_W=4`, `LOCK` exclusive) plus coherent Ztso snoop sideband.
  - **`w4_chimera_mpu_variant_tilelink`** (`0.503 mm²` Sky130HD / `0.926 mm²` IHP, `904` pins, **`267.1 / 329.1 MHz`**) exposes full 64-bit TileLink TL-UH/TL-C `A/B/C/D/E` with Channel B probes wired directly into the 14-FO4 4-bank dynamic Ztso engine and replying on Channel C (`ProbeAck`).

## 3. Explicit 4-Edge Standard Industry Bus Pinouts

| Macro | WEST (`left:*`) | EAST (`right:*`) | NORTH (`top:*`) | SOUTH (`bottom:*`) | Total |
|---|---|---|---|---|---:|
| **`w4_chimera_mpu_bus_macro`** | **207** — 64b Wishbone B4 (`wb_*`) | **346** — 64b AXI4 (`m_axi_*`) | **137** — Ztso Snoop + Chimera (`snoop_inv_*`, `ztso_*`, `chimera_*`) | **367** — Clk/Rst, IRQ, WFI, Core Port, Product ID | **1,057** |
| **`w4_chimera_mpu_variant_axi4`** | **245** — Core Cmd/Rsp (`core_cmd_*`, `core_rsp_*`) | **346** — Pure 64b AXI4 (`m_axi_*`) | **137** — Ztso Snoop + Chimera (`snoop_inv_*`, `ztso_*`, `chimera_*`) | **115** — Clk/Rst, CLINT/PLIC/IMSIC IRQ, WFI, Product ID | **843** |
| **`w4_chimera_mpu_variant_tilelink`** | **245** — Core Cmd/Rsp (`core_cmd_*`, `core_rsp_*`) | **242** — TileLink Master `A/D/E` (`tl_a_*`, `tl_d_*`, `tl_e_*`) | **302** — TileLink Probe `B/C` (`tl_b_*`, `tl_c_*`) + Ztso/Chimera | **115** — Clk/Rst, CLINT/PLIC/IMSIC IRQ, WFI, Product ID | **904** |
| **`w4_chimera_mpu_variant_wishbone`** | **245** — Core Cmd/Rsp (`core_cmd_*`, `core_rsp_*`) | **207** — Pure 64b Wishbone B4 (`wb_*`) | **137** — Ztso Snoop + Chimera (`snoop_inv_*`, `ztso_*`, `chimera_*`) | **115** — Clk/Rst, CLINT/PLIC/IMSIC IRQ, WFI, Product ID | **704** |

## 4. Directory Layout & Reproducibility (`12 MB` Total Compressed Footprint)

```text
products/w4_chimera_mpu/pnr/
├── README.md                                 # This side-by-side 130nm summary
├── rtl/
│   ├── w4_alu_pipe240.sv                     # 15-FO4 2-stage II=1 ALU (4x16b KS carry-select, bit-exact vs mosaic_alu)
│   ├── w4_amo_unit_pipe240.sv                # 15-FO4 pipelined Zacas/Zabha AMO CAS FSM (bit-exact vs mosaic_amo_unit)
│   ├── w4_ztso_snoop_banked.sv               # 14-FO4 deeply pipelined 4-bank 16-entry Ztso (bit-exact vs mosaic_ztso_snoop)
│   ├── tb_w4_alu_pipe240_{top.sv,.cpp}       # Verilator equivalence TB (538,188 II=1 ops, 0 mismatches)
│   ├── tb_w4_amo_unit_pipe240_{top.sv,.cpp}  # Verilator equivalence TB (4,000 CAS txns, 0 mismatches)
│   ├── tb_w4_ztso_snoop_banked_{top.sv,.cpp} # Verilator equivalence TB (5,000 snoops, 0 mismatches)
│   ├── w4_chimera_mpu_bus_macro.sv           # Unified 7-subsystem bus-exposing 130nm top RTL
│   ├── w4_chimera_mpu_variant_axi4.sv        # Standalone 64-bit AXI4 product macro RTL
│   ├── w4_chimera_mpu_variant_tilelink.sv    # Standalone 64-bit TileLink TL-C A/B/C/D/E product macro RTL
│   └── w4_chimera_mpu_variant_wishbone.sv    # Standalone 64-bit Wishbone B4 product macro RTL
├── scripts/run_130nm_pnr.py                  # Unified Yosys read_slang + OpenROAD + OpenRCX P&R driver
├── sky130hd/                                 # SkyWater 130nm HD (1.80V, 240 MHz signoff, 8/8 0-DRC/0-Hold, 5.2 MB)
│   ├── PNR_SIGNOFF.md
│   ├── metrics.json
│   ├── pin_order.cfg
│   ├── run_pnr.sh
│   └── <macro>/{*.def.xz,*_post_route.v.xz,*.sdc,*.rpt,openroad.log.gz,metrics.json}
└── ihp_sg13g2/                               # IHP 130nm BiCMOS SG13G2 (1.20V, 300 MHz signoff, 8/8 0-DRC/0-Hold, 6.0 MB)
    ├── PNR_SIGNOFF.md
    ├── metrics.json
    ├── pin_order.cfg
    ├── run_pnr.sh
    └── <macro>/{*.def.xz,*_post_route.v.xz,*.sdc,*.rpt,openroad.log.gz,metrics.json}
```

Re-run either PDK cleanly in one command (requires native `yosys` + `slang.so` and `openroad/orfs:latest`):
```bash
./products/w4_chimera_mpu/pnr/sky130hd/run_pnr.sh
./products/w4_chimera_mpu/pnr/ihp_sg13g2/run_pnr.sh
```
