# MosaicRV Open-Silicon Post-Route P&R Deliverables (`IHP SG13G2` Primary · `IHP SG13CMOS5L` 5-Metal · `Nangate45` 45nm · `Sky130HD` Backup)

> **Honest Physical Attribution (`docs/validation-plan.md` §10.3):** Every die dimension, gate count, wirelength, DRC count, post-route `Fmax`, setup/hold slack, and power figure below is 100% measured directly from real end-to-end Yosys `0.69` (`read_slang` + Kogge-Stone parallel-prefix `lcu_kogge_stone.v` + `dont_use`-filtered Liberty + delay-driven `abc` + `setundef -zero` + `hilomap`, `0` `$dlatch`/`$mod`/`$div`/`$mul`) + OpenROAD (`openroad/orfs:latest`) Place & Route (Floorplan → Explicit 4-Edge Perimeter Pin Placement → Timing- & Routability-Driven Global Placement → `repair_design` → CTS → Post-CTS & Post-GRT Incremental Setup/Hold Repair → TritonRoute Detailed Route → OpenRCX SPEF Parasitic Extraction → Post-Route STA & Liberty Power). All **33/33** committed post-route layouts (**`25/25` Wave 15B 4-PDK core/bus macros** [`9` `ihp_sg13g2` + `6` `ihp_sg13cmos5l` + `1` `nangate45` + `9` `sky130hd`] + **`8/8` Wave 22 cluster & SoC macros** [`4` `ihp_sg13g2` + `4` `nangate45` under `wave22_cluster_macros/`]) achieve **`0` TritonRoute DRC violations** AND **`0` hold violations** (`hold_WNS >= +0.159 ns` across all 130nm runs and `>= +0.053 ns` on 45nm, checked on BOTH full-design and R2R paths) with conservative, un-relaxed SDC clock uncertainty (`0.20/0.06 ns` IHP, `0.08/0.03 ns` Nangate45, `0.25/0.08 ns` Sky130HD).
>
> **Strategic PDK Priority (Wave 15B-3):**
> 1. **Primary 130nm Open Foundry:** **`IHP SG13G2`** (`1.20V` TT 25°C, 7-metal BiCMOS `M1–M5+TM1–TM2`) — flagship 130nm silicon target.
> 2. **Secondary 130nm 5-Metal Open Foundry:** **`IHP SG13CMOS5L`** (`1.20V` TT 25°C, official `IHP-Open-PDK` commit `e73adb4045731ddec21634146d536380057f6a26`, strictly 5-metal pure CMOS `Metal1–Metal4 + TopMetal1`, ZERO `Metal5`/`TopMetal2`, zero PDK blobs committed to git).
> 3. **High-Speed 45nm Academic Silicon Reference:** **`Nangate45`** (`1.10V` TT 25°C, 10-metal `metal1–metal10`).
> 4. **Backup Validation & Future Low-Power Derivative Track:** **`Sky130HD`** (`1.80V` TT 25°C, 5-metal `met1–met5`) — Wave 15A per-bus suite preserved (`>= 240 MHz`, `0` `lpflow_*`/`*_0`), and new full-core `w1_mosaic_mcu_wb_macro` run strictly as a single-pass `>= 100 MHz` validation check (`104.7 MHz`, `0` DRC, `59.9 mW @ 100 MHz`) with zero extra frequency-chasing cycles spent.

---

## 1. FIRST Complete Assembled Full RV64IM Core + Bus Wrapper (`w1_mosaic_mcu_wb_macro`) — 4-PDK Post-Route Comparison

`rtl/w1_mosaic_mcu_wb_macro.sv` assembles a complete, textbook **5-stage (`IF → ID → EX → MEM → WB`, zero over-pipelining)** RV64IM+Zicsr in-order MCU core directly from canonical `rtl/core/` modules (`mosaic_decoder.sv`, single-cycle `mosaic_alu.sv`, iterative `mosaic_muldiv.sv`, `mosaic_branch_cmp.sv`, `mosaic_branch_target.sv`, `mosaic_interrupt.sv`, `mosaic_chimera_ctrl.sv`) plus `products/w4_chimera_mpu/bus/w4_chimera_mpu_wishbone_bridge.sv` (674 exposed 4-edge pins). Verified **100% bit-exact (`119/119` retired RV64IM+Zicsr insns, `0` mismatches, `161` stalled Wishbone B4 bus transactions, Chimera CHM4 + Ztso `epoch=1`, WFI + MTIP interrupt, `MULW`/`DIVW`/`REMW`)** against `rtl/core/backend/mosaic_bringup_core.sv` in Verilator (`make -C products/w4_chimera_mpu sim-w1-mcu`).

| PDK Platform (`TT 25°C`) | Strategic Role | Routing Layers Used | Instances | FFs | Gate Equiv (`kGE`) | Die Size (`µm × µm`) | Die Area (`mm²`) | Final Util | DRC | Wirelength (`mm`) | Post-Route R2R (`ns`) | Post-Route `Fmax` (`MHz`) | Hold WNS Full / R2R (`ns`) | Power (`mW`) |
|---|---|---|---:|---:|---:|---|---:|---:|---:|---:|---:|---:|---|---:|
| **`IHP SG13G2`** (`130nm 1.20V`) | **Primary 130nm (7-Metal)** | `Metal2–Metal5` (`TM1/TM2=0`) | 56,917 | 4,887 | **112.29** | `1380.36 × 1380.36` | **1.90538** | 45.0% | **0** | 3,315.68 | 4.600 | **217.4** | **+0.184 / +0.184** | **149.00** `@250` |
| **`IHP SG13CMOS5L`** (`130nm 1.20V`) | **Secondary 130nm (5-Metal)** | `Metal2–Metal4` (`TM1=0`, no `M5`) | 55,931 | 4,887 | **111.08** | `1474.01 × 1474.01` | **2.17269** | 39.0% | **0** | 3,324.78 | 4.623 | **216.3** (`-0.5%`) | **+0.194 / +0.194** | **139.00** `@220` |
| **`Nangate45`** (`45nm 1.10V`) | **45nm Max Speed** | `metal2–metal9` (`metal10=0`) | 49,817 | 4,887 | **98.18** | `427.71 × 427.71` | **0.18294** | 46.0% | **0** | 986.91 | 1.383 | **723.1** (`3.33×`) | **+0.061 / +0.061** | **88.00** `@730` |
| **`Sky130HD`** (`130nm 1.80V`) | **Backup / Low-Power Track** *(1-pass `>=100M` sanity)* | `met1–met5` | 39,239 | 4,887 | **97.14** | `1064.60 × 1064.60` | **1.13337** | 34.0% | **0** | 2,347.86 | 9.553 | **104.7** (`WNS +0.447`) | **+0.271 / +0.271** | **59.90** `@100` |

*Key Full-Core Silicon Findings:*
- **5-Metal Pure CMOS Parity:** Moving the complete 64-bit RV64IM core from 7-metal `IHP SG13G2` to lower-cost 5-metal `IHP SG13CMOS5L` (`Metal2–Metal4` only) loses just **`-0.5%` Fmax** (`217.4` → **`216.3 MHz`**) at `+14.0%` die area (`1.905` → `2.173 mm²`) and `0` DRC.
- **130nm → 45nm Scaling:** `Nangate45` scales the exact same un-modified RTL to **`723.1 MHz` (`3.33×` Fmax)**, **`0.183 mm²` (`10.4×` smaller area)**, and **`0.12 mW/MHz`** (`5×` lower dynamic energy/cycle vs 130nm IHP).
- **Backup Validation (`Sky130HD`):** Single-pass `100 MHz` signoff closes with `+0.447 ns` setup slack (`104.7 MHz`), `+0.271 ns` hold slack, `0` DRC, `0` `lpflow_*`/`*_0` cells, and `59.9 mW @ 100 MHz`.

---

## 2. Per-Bus Product Suite — `IHP SG13G2` (7-Metal) vs `IHP SG13CMOS5L` (5-Metal) vs `Sky130HD` (Backup)

All per-bus macros achieve **`0` DRC**, **`0` Hold** (`hold_WNS >= +0.164 ns` full & R2R), and **positive setup slack (`TNS = 0.0 ns`)** at **`300.0 MHz`** (both IHP PDKs) and **`240.0 MHz`** (`Sky130HD`):

| Hardened Macro | PDK (`TT 25°C`) | Routing Layers | Gate Equiv (`kGE`) | Die Size (`µm × µm`) | Die Area (`mm²`) | Final Util | Wirelength (`mm`) | DRC | Post-Route `Fmax` (`MHz`) | Setup WNS (`ns`) | Hold WNS Full / R2R (`ns`) | Power (`mW`) | Exposed Pins (W / E / N / S) |
|---|---|---|---:|---|---:|---:|---:|---:|---:|---:|---|---:|---|
| **`w4_chimera_mpu_bus_macro`** | **IHP SG13G2** (7M) | `M2–M5` | 81.80 | `1299.42 × 1299.42` | **1.68849** | 37.0% | 2,369.13 | **0** | **311.0** | **+0.118** | **+0.173 / +0.173** | **194.00** `@300` | 207 / 346 / 137 / 367 (`1,057`) |
| **`w4_chimera_mpu_bus_macro`** | **IHP SG13CMOS5L** (5M) | `M2–M4` | 84.20 | `1442.66 × 1442.66` | **2.08128** | 30.0% | 2,704.80 | **0** | **316.9** | **+0.177** | **+0.191 / +0.191** | **206.00** `@300` | 207 / 346 / 137 / 367 (`1,057`) |
| **`w4_chimera_mpu_bus_macro`** | **Sky130HD** *(Backup)* | `met1–met5` | 75.25 | `981.74 × 981.74` | **0.96381** | 31.0% | 1,772.00 | **0** | **242.2** | **+0.039** | **+0.199 / +0.273** | **153.00** `@240` | 207 / 346 / 137 / 367 (`1,057`) |
| **`w4_chimera_mpu_variant_axi4`** | **IHP SG13G2** (7M) | `M2–M5` | 43.94 | `947.47 × 947.47` | **0.89770** | 38.0% | 1,134.98 | **0** | **325.8** | **+0.264** | **+0.181 / +0.181** | **101.00** `@300` | 245 / 346 / 137 / 115 (`843`) |
| **`w4_chimera_mpu_variant_axi4`** | **IHP SG13CMOS5L** (5M) | `M2–M4` | 44.29 | `1011.02 × 1011.02` | **1.02217** | 33.0% | 1,192.92 | **0** | **343.6** | **+0.423** | **+0.164 / +0.164** | **101.00** `@300` | 245 / 346 / 137 / 115 (`843`) |
| **`w4_chimera_mpu_variant_axi4`** | **Sky130HD** *(Backup)* | `met1–met5` | 39.26 | `700.91 × 700.91` | **0.49128** | 32.0% | 748.95 | **0** | **260.2** | **+0.317** | **+0.216 / +0.268** | **75.40** `@240` | 245 / 346 / 137 / 115 (`843`) |
| **`w4_chimera_mpu_variant_tilelink`** | **IHP SG13G2** (7M) | `M2–M5` | 45.25 | `962.03 × 962.03` | **0.92550** | 38.0% | 1,188.60 | **0** | **329.1** | **+0.294** | **+0.169 / +0.169** | **105.00** `@300` | 245 / 242 / 302 / 115 (`904`) |
| **`w4_chimera_mpu_variant_tilelink`** | **IHP SG13CMOS5L** (5M) | `M2–M4` | 45.78 | `1026.39 × 1026.39` | **1.05348** | 33.0% | 1,258.77 | **0** | **336.1** | **+0.358** | **+0.179 / +0.179** | **110.00** `@300` | 245 / 242 / 302 / 115 (`904`) |
| **`w4_chimera_mpu_variant_tilelink`** | **Sky130HD** *(Backup)* | `met1–met5` | 39.65 | `709.43 × 709.43` | **0.50329** | 31.0% | 785.49 | **0** | **267.1** | **+0.409** | **+0.251 / +0.260** | **77.90** `@240` | 245 / 242 / 302 / 115 (`904`) |
| **`w4_chimera_mpu_variant_wishbone`** | **IHP SG13G2** (7M) | `M2–M5` | 43.83 | `922.20 × 922.20` | **0.85044** | 40.0% | 1,134.06 | **0** | **329.7** | **+0.300** | **+0.173 / +0.173** | **100.00** `@300` | 245 / 207 / 137 / 115 (`704`) |
| **`w4_chimera_mpu_variant_wishbone`** | **IHP SG13CMOS5L** (5M) | `M2–M4` | 44.05 | `979.29 × 979.29` | **0.95902** | 35.0% | 1,167.97 | **0** | **335.6** | **+0.353** | **+0.192 / +0.192** | **100.00** `@300` | 245 / 207 / 137 / 115 (`704`) |
| **`w4_chimera_mpu_variant_wishbone`** | **Sky130HD** *(Backup)* | `met1–met5` | 39.08 | `676.04 × 676.04` | **0.45703** | 34.0% | 767.17 | **0** | **264.0** | **+0.317** | **+0.227 / +0.277** | **73.40** `@240` | 245 / 207 / 137 / 115 (`704`) |
| **`w4_ztso_snoop_banked`** (`LQ=16`) | **IHP SG13G2** (7M) | `M2–M5` | 27.71 | `754.09 × 754.09` | **0.56865** | 38.0% | 587.95 | **0** | **335.6** | **+0.353** | **+0.218 / +0.218** | **60.80** `@300` | 94 / 60 / 67 / 2 (`223`) |
| **`w4_ztso_snoop_banked`** (`LQ=16`) | **IHP SG13CMOS5L** (5M) | `M2–M4` | 27.61 | `778.03 × 778.03` | **0.60534** | 36.0% | 597.98 | **0** | **333.4** | **+0.334** | **+0.215 / +0.215** | **61.00** `@300` | 94 / 60 / 67 / 2 (`223`) |
| **`w4_ztso_snoop_banked`** (`LQ=16`) | **Sky130HD** *(Backup)* | `met1–met5` | 24.43 | `544.89 × 544.89` | **0.29691** | 33.0% | 400.49 | **0** | **271.1** | **+0.479** | **+0.298 / +0.361** | **38.20** `@240` | 94 / 60 / 67 / 2 (`223`) |

*(Standalone bridges `w4_chimera_mpu_wishbone_bridge`, `w4_chimera_mpu_axi4_bridge`, and `mosaic_chimera_ctrl` are additionally signed off at `375.1–485.2 MHz` on `IHP SG13G2` and `304.9–365.6 MHz` on `Sky130HD`; see per-PDK `PNR_SIGNOFF.md` reports.)*

---

## 3. Wave 22 Cluster Innovation & SoC Macros (`8/8` 0-DRC / 0-Hold / `+Setup` SPEF Signoff — [`wave22_cluster_macros/PNR_SIGNOFF.md`](wave22_cluster_macros/PNR_SIGNOFF.md))

Wave 22 added **`8/8`** new OpenROAD + OpenRCX SPEF post-route macros (`4` Wave 21/22 cluster & SoC blocks × `2` PDKs: **`IHP SG13G2`** 130nm 7M and **`Nangate45`** 45nm, **`11.73 MiB < 12 MiB`** compressed footprint, `6,280` placed perimeter pins per PDK, **`0` DRC**, **`setup_WNS > 0`**, **`hold_WNS > 0`**), bringing the repository's committed post-route OpenROAD PnR catalog to **`33/33` total macros (`25/25` Wave 15B + `8/8` Wave 22)**:

| Hardened Macro | PDK (`TT 25°C`) | `kGE` | Die Area (`mm²`) | FFs | DRC | Wirelength (`mm`) | Signoff SDC (`MHz`) | Post-Route `Fmax` (`MHz`) | Setup / Hold WNS (`ns`) | Power (`mW`) | Pins |
|---|---|---:|---:|---:|---:|---:|---:|---:|---|---:|---:|
| **`mosaic_coh_sentinel`** (`4B/12b`) | **IHP SG13G2** | `1.61` | `0.040` | `94` | **`0`** | `26.68` | `300.0` | **`421.4`** | `+0.024 / +0.219` | `2.80` `@300` | `92` |
| **`mosaic_aclint`** (`6H`) | **IHP SG13G2** | `10.13` | `0.197` | `532` | **`0`** | `253.24` | `300.0` | **`361.7`** | `+0.029 / +0.232` | `18.90` `@300` | `257` |
| **`mosaic_cluster_xver_ras`** (`6C/S4`) | **IHP SG13G2** | `91.37` | `1.539` | `6,001` | **`0`** | `3,223.55` | `166.7` | **`232.3`** | `+0.173 / +0.159` | `123.00` `@167` | `2,393` |
| **`mosaic_l2_xor_comp`** (`4D/8Q`) | **IHP SG13G2** | `162.50` | `5.560` | `5,722` | **`0`** | `11,465.79` | `100.0` | **`227.7`** | `+0.284 / +0.227` | `89.10` `@100` | `3,538` |
| **`mosaic_coh_sentinel`** (`4B/12b`) | **Nangate45** | `1.56` | `0.009` | `94` | **`0`** | `10.00` | `800.0` | **`1,228.5`** | `+0.173 / +0.062` | `1.97` `@800` | `92` |
| **`mosaic_aclint`** (`6H`) | **Nangate45** | `9.25` | `0.021` | `532` | **`0`** | `76.45` | `800.0` | **`1,109.9`** | `+0.105 / +0.064` | `9.84` `@800` | `257` |
| **`mosaic_l2_xor_comp`** (`4D/8Q`) | **Nangate45** | `123.20` | `0.624` | `5,722` | **`0`** | `3,556.78` | `333.3` | **`861.3`** | `+0.244 / +0.055` | `44.60` `@333` | `3,538` |
| **`mosaic_cluster_xver_ras`** (`6C/S4`) | **Nangate45** | `65.64` | `0.302` | `6,001` | **`0`** | `1,068.77` | `450.0` | **`754.1`** | `+0.221 / +0.053` | `45.30` `@450` | `2,393` |

### Honest Wave 22 3-Corner OpenROAD STA Findings (Pre-PnR Architectural Handoff to Wave 25)

In addition to the `33/33` post-route PnR macros above, Wave 22 measured 8 standalone core/cluster blocks across `Nangate45` TT `1.10V 25°C`, `IHP SG13G2` TT `1.20V 25°C`, and `IHP SG13G2` SS `1.08V 125°C` ([`wave22-hybrid-16kb-virt-chimera-vm-smt-os-pnr-verification.md`](../../../results/reports/wave22-hybrid-16kb-virt-chimera-vm-smt-os-pnr-verification.md) §3):
- **Closing cleanly:** `mosaic_smt_shared_ctrl` (`0.77 kGE`, `1,625.5 MHz` N45 / `355.2 MHz` SG13 SS), `mosaic_chimera_vm_fetch` (`16.06 kGE`, `1,027.6 MHz` N45 / `167.8 MHz` SG13 SS), `mosaic_aux6_rename` (`11.96 kGE`, `525.9 MHz` N45 / `86.0 MHz` SG13 SS), `mosaic_l2_bank` (`246.2 kGE`, `22.29 KiB` SRAM, `293.8 MHz` N45 / `49.9 MHz` SG13 SS, `+17.1%` SS lift from `S3->S4` ECC capture), and `mosaic_load_queue` (`509.1 kGE`, `275.1 MHz` N45 / `49.2 MHz` SG13 SS, `+15.2%` SS lift).
- **Honest open physical-closure targets for Wave 25:** `mosaic_dispatch` (`771.8 kGE` SG13, `189.5 MHz` N45 / `38.5 MHz` SG13 SS — deeper internal combo cone), `mosaic_vec_crypto` (`311.7 kGE` SG13, `279.3 MHz` N45 single-stage `in->reg` — needs 2-stage pipeline cut for `>100 MHz` 130nm), and flat 64-entry FF-CAM `mosaic_tlb` + `ptw2` + `ptw` + `pmp` (`464.8 kGE` SG13, `112.5 MHz` N45 / `21.1 MHz` SG13 SS — split into 16-entry L1-TLB + SRAM-backed L2-STLB in Wave 25).

---

## 4. Explicit 4-Edge Standard Industry Bus Pinouts

| Macro | WEST (`left:*`) | EAST (`right:*`) | NORTH (`top:*`) | SOUTH (`bottom:*`) | Total |
|---|---|---|---|---|---:|
| **`w1_mosaic_mcu_wb_macro`** | **240** — Retire/Debug Telemetry (`evt_*`, `dbg_*`) | **207** — 64b Wishbone B4 Master (`wb_*`) | **114** — Chimera Control + Ztso (`chimera_*`, `ztso_*`) | **113** — Clk/Rst, Reset Vec, IRQ, WFI, Product ID | **674** |
| **`w4_chimera_mpu_bus_macro`** | **207** — 64b Wishbone B4 (`wb_*`) | **346** — 64b AXI4 (`m_axi_*`) | **137** — Ztso Snoop + Chimera (`snoop_inv_*`, `ztso_*`, `chimera_*`) | **367** — Clk/Rst, IRQ, WFI, Core Port, Product ID | **1,057** |
| **`w4_chimera_mpu_variant_axi4`** | **245** — Core Cmd/Rsp (`core_cmd_*`, `core_rsp_*`) | **346** — Pure 64b AXI4 (`m_axi_*`) | **137** — Ztso Snoop + Chimera (`snoop_inv_*`, `ztso_*`, `chimera_*`) | **115** — Clk/Rst, CLINT/PLIC/IMSIC IRQ, WFI, Product ID | **843** |
| **`w4_chimera_mpu_variant_tilelink`** | **245** — Core Cmd/Rsp (`core_cmd_*`, `core_rsp_*`) | **242** — TileLink Master `A/D/E` (`tl_a_*`, `tl_d_*`, `tl_e_*`) | **302** — TileLink Probe `B/C` (`tl_b_*`, `tl_c_*`) + Ztso/Chimera | **115** — Clk/Rst, CLINT/PLIC/IMSIC IRQ, WFI, Product ID | **904** |
| **`w4_chimera_mpu_variant_wishbone`** | **245** — Core Cmd/Rsp (`core_cmd_*`, `core_rsp_*`) | **207** — Pure 64b Wishbone B4 (`wb_*`) | **137** — Ztso Snoop + Chimera (`snoop_inv_*`, `ztso_*`, `chimera_*`) | **115** — Clk/Rst, CLINT/PLIC/IMSIC IRQ, WFI, Product ID | **704** |
| **`mosaic_coh_sentinel`** *(W22)* | **24** — Bank Status | **48** — Fault/Clamp Telemetry | **5** — Clk/Rst/Mode | **15** — Watchdog & Control | **92** |
| **`mosaic_aclint`** *(W22)* | **91** — Bus Request | **67** — Bus Response | **94** — Hart MSIP/MTIP/SSIP | **5** — Clk/Rst/RTC | **257** |
| **`mosaic_cluster_xver_ras`** *(W22)* | **768** — Slice Commit Inputs | **604** — Voted / Audited Outputs | **858** — RAS/MISR/Fence Telemetry | **163** — Mode/Skew/Control | **2,393** |
| **`mosaic_l2_xor_comp`** *(W22)* | **1,049** — Encode Line & Meta | **1,050** — Decode Line & RAS | **883** — Compressed Payload | **556** — Domain/Template/Status | **3,538** |

---

## 5. Directory Layout & Reproducibility (`33/33` 0-DRC Layouts: `25/25` W15B + `8/8` W22)

```text
products/w4_chimera_mpu/pnr/
├── README.md                                 # This 33/33 post-route signoff summary (W15B + W22)
├── rtl/
│   ├── w1_mosaic_mcu_wb_macro.sv             # Complete 5-stage RV64IM+Zicsr core + 64b Wishbone B4 + Chimera Ctrl
│   ├── tb_w1_mosaic_mcu_wb_{top.sv,.cpp}     # Verilator lockstep diff TB vs mosaic_bringup_core (119/119 bit-exact)
│   ├── w4_alu_pipe240.sv                     # 15-FO4 2-stage II=1 ALU (bit-exact vs mosaic_alu, 538,188 ops)
│   ├── w4_amo_unit_pipe240.sv                # 15-FO4 pipelined Zacas/Zabha AMO CAS FSM (4,000 CAS txns)
│   ├── w4_ztso_snoop_banked.sv               # 14-FO4 deeply pipelined 4-bank 16-entry Ztso (5,000 snoops)
│   ├── w4_chimera_mpu_bus_macro.sv           # Unified 7-subsystem bus-exposing product macro RTL
│   ├── w4_chimera_mpu_variant_axi4.sv        # Standalone 64-bit AXI4 product macro RTL
│   ├── w4_chimera_mpu_variant_tilelink.sv    # Standalone 64-bit TileLink TL-C A/B/C/D/E product macro RTL
│   └── w4_chimera_mpu_variant_wishbone.sv    # Standalone 64-bit Wishbone B4 product macro RTL
├── scripts/run_130nm_pnr.py                  # Unified 4-PDK Yosys read_slang + OpenROAD + OpenRCX driver
├── ihp_sg13g2/                               # Primary 130nm 7-Metal BiCMOS (9/9 0-DRC/0-Hold, 9.0 MB)
├── ihp_sg13cmos5l/                           # Secondary 130nm 5-Metal Pure CMOS (6/6 0-DRC/0-Hold, 8.3 MB)
├── nangate45/                                # 45nm Academic Reference (1/1 Full W1 MCU 723.1 MHz, 2.6 MB)
├── sky130hd/                                 # Backup Validation / Future Low-Power Track (9/9 0-DRC/0-Hold, 7.4 MB)
└── wave22_cluster_macros/                    # Wave 22 Cluster & SoC Macros (8/8 0-DRC/0-Hold/+Setup, 11.73 MiB)
```

Re-run any PDK cleanly in one command (requires native `yosys` + `slang.so`, `openroad/orfs:latest`, and for `ihp_sg13cmos5l` the sparse-checkout documented in [nodes/ihp_sg13cmos5l/README.md](../nodes/ihp_sg13cmos5l/README.md)):

```bash
./products/w4_chimera_mpu/pnr/ihp_sg13g2/run_pnr.sh
./products/w4_chimera_mpu/pnr/ihp_sg13cmos5l/run_pnr.sh
./products/w4_chimera_mpu/pnr/nangate45/run_pnr.sh
./products/w4_chimera_mpu/pnr/sky130hd/run_pnr.sh
make -C products/w4_chimera_mpu/pnr/wave22_cluster_macros precheck pnr-ihp pnr-n45
```
