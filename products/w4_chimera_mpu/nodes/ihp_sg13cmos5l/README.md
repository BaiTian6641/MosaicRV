# IHP 130nm 5-Metal Pure CMOS (`ihp_sg13cmos5l`) Node Optimization Pack

> **Strategic PDK Role:** Secondary 130nm open-foundry silicon target alongside **Primary `IHP SG13G2` (7-metal BiCMOS)**. `IHP SG13CMOS5L` uses the lower-cost **5-metal pure CMOS** mask set (**`Metal1–Metal4` + `TopMetal1`**, omitting `Metal5` and `TopMetal2` and SiGe HBT masks), proving MosaicRV's full per-bus macros and full W1 RV64IM core close **`0` DRC** and **`0` Hold** cleanly even under tight 4-thin-metal signal routing!
>
> **Honest Physical Attribution (`docs/validation-plan.md` §10.3):** Zero raw PDK Liberty/LEF/GDS blobs are committed to git. All P&R results in [`../../pnr/ihp_sg13cmos5l/PNR_SIGNOFF.md`](../../pnr/ihp_sg13cmos5l/PNR_SIGNOFF.md) are executed locally against the official upstream `IHP-GmbH/IHP-Open-PDK` `ihp-sg13cmos5l` release fetched via sparse-checkout below, with exact OpenRCX / wire-RC parasitic extraction methodology disclosed per run.

## 1. Official Upstream PDK Provenance & Reproducible Fetch

| Field | Verified Value |
|---|---|
| **Upstream Repository** | `https://github.com/IHP-GmbH/IHP-Open-PDK` |
| **Verified Commit SHA** | `e73adb4045731ddec21634146d536380057f6a26` |
| **Standard Cell Library** | `sg13cmos5l_stdcell` (`sg13cmos5l_stdcell_typ_1p20V_25C.lib`, `1.20V` TT `25°C`) |
| **Reference Gate (`NAND2`)** | `sg13cmos5l_nand2_1` (`7.2576 µm²`, site `CoreSite = 0.48 × 3.78 µm`) |
| **Clock-Gating Cell (ICG)** | `sg13cmos5l_lgcp_1` (`27.216 µm²`, pins `CLK`, `GATE`, `GCLK`) |
| **Tie Cells & Drive Buffer** | `sg13cmos5l_tiehi/L_HI`, `sg13cmos5l_tielo/L_LO`, `sg13cmos5l_buf_4/X` |
| **SRAM Macro Library** | `ihp-sg13cmos5l/libs.ref/sg13cmos5l_sram` → `../../ihp-sg13g2/libs.ref/sg13g2_sram` (`RM_IHPSG13_1P_{256,512,1024}x64_c2_bm_bist`) |
| **BEOL Metal Stack (5-Metal)** | `Metal1` (H, `0.42 µm`), `Metal2` (V, `0.48 µm`), `Metal3` (H, `0.42 µm`), `Metal4` (V, `0.48 µm`), `TopMetal1` (H, `2.0 µm` thick PDN) — **strictly NO `Metal5` / `TopMetal2`** |
| **Parasitic Stack / RCX Source** | `ihp-sg13cmos5l/libs.tech/parasitics/itf/sg13cmos5l_typ.itf` & `ihp-sg13cmos5l/libs.tech/librelane/IHP_rcx_patterns.rules` |

### Exact Sparse-Checkout Command (Zero PDK Blobs in Git)

```bash
rm -rf /tmp/ihp_sg13cmos5l_pdk
git clone --filter=blob:none --no-checkout --depth 1 \
  https://github.com/IHP-GmbH/IHP-Open-PDK.git /tmp/ihp_sg13cmos5l_pdk
cd /tmp/ihp_sg13cmos5l_pdk
git sparse-checkout init --cone
git sparse-checkout set \
  ihp-sg13cmos5l/libs.ref/sg13cmos5l_stdcell \
  ihp-sg13cmos5l/libs.ref/sg13cmos5l_sram \
  ihp-sg13cmos5l/libs.tech/librelane \
  ihp-sg13cmos5l/libs.tech/parasitics \
  ihp-sg13cmos5l/libs.tech/klayout \
  ihp-sg13g2/libs.ref/sg13g2_sram \
  ihp-sg13g2/libs.tech/librelane/openrcx
git checkout
```

## 2. 5-Metal BEOL Stack (`sg13cmos5l_typ.itf` & `sg13cmos5l_tech.lef`)

| Layer | Preferred Dir | Thickness (`µm`) | Min Width / Space (`µm`) | Track Pitch (`µm`) | Sheet R (`Ω/sq`, ITF typ) | Role in MosaicRV P&R |
|---|---:|---:|---:|---:|---:|---|
| **`Metal1`** | Horizontal | `0.420` | `0.16 / 0.18` | `0.48 × 0.42` | `0.110` | Standard-cell pins & power rails |
| **`Metal2`** | Vertical | `0.490` | `0.20 / 0.21` | `0.48 × 0.42` | `0.088` | Signal routing & vertical I/O pins |
| **`Metal3`** | Horizontal | `0.490` | `0.20 / 0.21` | `0.48 × 0.42` | `0.088` | Signal/clock routing & horizontal I/O pins |
| **`Metal4`** | Vertical | `0.490` | `0.20 / 0.21` | `0.48 × 0.42` | `0.088` | Signal/clock routing, vertical I/O & PDN stripes |
| **`TopMetal1`** | Horizontal | `2.000` | `1.64 / 1.64` | `3.28 × 3.28` | `0.018` | Dedicated thick PDN distribution (no signal routing) |

## 3. Contents

- [`w4_sram_1rw_ihp_cmos5l.sv`](w4_sram_1rw_ihp_cmos5l.sv): Single-port 1RW SRAM wrapper targeting official `RM_IHPSG13_1P_{256,512,1024}x64_c2_bm_bist` macros under `` `ifdef USE_IHP_CMOS5L_SRAM_MACROS `` with byte-to-bit `A_BM` expansion and synthesizable fallback.
- [`w4_icg_ihp_cmos5l.sv`](w4_icg_ihp_cmos5l.sv): Integrated clock-gating wrapper mapping onto `sg13cmos5l_lgcp_1` under `` `ifdef USE_IHP_CMOS5L_ICG_CELL `` with glitch-free, `$dlatch`-free behavioral fallback.
- [`constraints.sdc`](constraints.sdc): Conservative OpenSTA-native `300.0 MHz` (`3.333 ns`) constraints (`0.200 ns` setup / `0.060 ns` hold uncertainty, `1.000 ns` I/O delay, `sg13cmos5l_buf_4/X` drive).
- [`openroad_config.mk`](openroad_config.mk): Strict 5-metal (`Metal2–Metal4` routing, `TopMetal1` PDN) OpenROAD / LibreLane platform configuration.
- **Signed-Off 5-Metal 0-DRC P&R Deliverables:** [`../../pnr/ihp_sg13cmos5l/PNR_SIGNOFF.md`](../../pnr/ihp_sg13cmos5l/PNR_SIGNOFF.md).
