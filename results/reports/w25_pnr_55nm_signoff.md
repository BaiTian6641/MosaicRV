# Track W25-4 / Track E2 Final 55 nm `ICsprout55 v2` & Multi-PDK OpenROAD Signoff Report

- **Track / Lead:** W25-4 & Track E2 (`w25-pnr-carbon`) — 55 nm `ICsprout55 v2` & 130 nm `IHP SG13G2` OpenROAD Physical Design, Multi-VT, Real-Workload VCD Power & 4-Way Iso-PDK Whole-Core Sizing
- **Final Converged RTL Commit:** `625abf23` (Post-R16 `20/20` Chimera hard SRAMs, `136/136` whole-core hard SRAMs, `u_icg_warm_root` + `u_icg_cold` `CKGTX2_9TSVT` hard ICGs, dual-bank A/B shadow config, 32-entry hard-SRAM Tier-2 CAM, `CRC-32C` pre-validate, dual-slot 256b `DuC`, `W25-RTL-BUG-10/11` fixes; pre-R16 baseline: `61519a83`)
- **Machine-Readable Companion:** [`w25_pnr_55nm_signoff.json`](w25_pnr_55nm_signoff.json) | Phase 1 Baseline Audit: [`w25_pnr_phase1_audit.md`](w25_pnr_phase1_audit.md)
- **Committed PnR Tree:** `products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/` (`5.17 MiB` = `5,296 KiB`, strictly `< 6.0 MiB` budget; `18/18` fail-closed negative-control self-tests `PASS`)

> [!IMPORTANT]
> **Mandatory Parasitic, Multi-VT Implant & Leakage Disclosures (Pre-Foundry Signoff):**
> 1. **55 nm Parasitic Source (`estimated_lef_rc`):** All 55 nm `ICsprout55 v2` (`N551P6M_ecos.lef`, `1P6M`, `SC9T_site` `0.20 × 1.80 um`, `1 GE = 1.44 um²`) post-route timing and power results use **`estimated_lef_rc`** — nominal technology-LEF layer `RPERSQ`, `CPERSQDIST`, and `EDGECAP` parasitics exported after detailed routing (`estimate_parasitics -global_routing -spef_file`) and annotated across `TT (1.20 V, 25 °C)`, `SS (1.08 V, 125 °C)`, and `FF (1.32 V, -40 °C)` via `read_spef`. These are **NOT** calibrated foundry signoff RCX extractions.
> 2. **130 nm Parasitic Source (`OpenRCX SPEF`):** The iso-RTL 130 nm `IHP SG13G2` (`7M`, `1 GE = 7.2576 um²`) `Chimera-Nano` run uses OpenROAD `OpenRCX` pattern-based extraction (`IHP_rcx_patterns.rules`) with 3-corner `TT/SS/FF` `read_spef`.
> 3. **55 nm Multi-VT Implant Status:** `ICsprout55_9T{SVT,LVT,HVT}` share identical `SC9T_site` (`0.20 × 1.80 um`) cell footprints, while `N551P6M_ecos.lef` declares `NVT1/PVT1/NVT3/PVT3` as bare `MASTERSLICE` layers without spacing/enclosure rules (`1,450` `OBS` implant rectangles in `9TLVT`/`9THVT` LEFs vs `0` in `9TSVT`). Multi-VT area parity is iso-footprint pending foundry implant DRC/LVS signoff.
> 4. **3-Rail Leakage (`VDD + VNW + VPW`) & Honest SDCs:** Every 55 nm leakage figure sums all three Liberty `pg_pin` rails (`VDD + VNW + VPW`, capturing the `64.6%–82.0%` `VNW` share of SS stdcell leakage). Synchronous `rst_n_i` is fully timed with **zero** `set_false_path` anywhere; `COLD_MCP2_EN=1` `/2` multicycle (`2` setup / `1` hold) is applied strictly to `u_icg_cold`-clocked cells and buffer-invariant `ciso_*_q` isolation FFs (`LEAK 1 = 0, LEAK 2 = 0` proven), while `u_icg_warm_root` (`CKGTX2_9TSVT`) is timed synchronously at `1×` `core_clk`. Zero commercial EDA tool names appear anywhere in scripts, logs, or reports.

---

## 1. Five-Loop RTL↔PnR Silicon Co-Design Convergence (`0aa384cc` -> `61519a83` -> `625abf23`)

| Co-Design Loop | PnR Forensic Bottleneck Identified | RTL Architectural Fix Adopted | Measured 55 nm Physical Impact |
|---|---|---|---|
| **Loop 1 (`#645` -> `4bf56982`)** | Unregistered `mosaic_chimera_v25_fe` `285,548`-FF soft arrays (`3,283.1 kGE`, `4.728 mm²`); `aux6_rename` `+0.008 ns` SS margin; `uop_cache_512` `-2.925 ns` SS Stage-2 `CLK->Q` + OOB + `64b` adder cone. | `PIPE_ALIGN_OUT=1` (`vm_fetch`), `PIPE_FREE_HEAD=1` + hoisted PRF read (`aux6_rename`), `SYNC_UOC_RD=1`, `13× ics55_ecos_sram` hard-macro wrapper (`w4_chimera_sram_ics55.sv`), `CKGTX2_9TSVT` `/2` cold ICG. | `aux6_rename` `7.0 ns` SS slack `+0.008 -> +0.097 ns` (TT `220.90 -> 245.58 MHz`, R2R `280.43 MHz`); `vm_fetch` R2R TT `345.30 MHz` / SS `180.80 MHz`; whole-core bound hard SRAMs `116 -> 129`. |
| **Loop 2 (`#662` -> `55418555`)** | `uop_cache_512` `33b` linear-memory OOB adder and `4× 64b` EA ripple adders serialized after `ics55_ecos_sram_256x128_m4` `CLK->Q` (`3.53 ns` SS). | Precomputed bounds/offset checks and cut post-SRAM carry chains in `mosaic_chimera_uop_cache.sv`, plus canyon-free `1800.0 × 1296.0 um` 8-macro ring. | `uop_cache_512` achieved `0` DRT DRC, `0` GRT overflow (`17.06%`), `+0.150 ns` SS / `+0.267 ns` TT hold, `110.44 MHz` SS R2R / `207.56 MHz` TT R2R. |
| **Loop 3 (`#681` -> `0f768204`)** | Post-CTS STA on full 13-macro `mosaic_chimera_v25_fe` caught combinational single-cycle paths leaking across the `/2` `COLD_MCP2_EN=1` (`cold_clk_w <-> clk_i`) domain boundary. | Registered all cross-domain handshakes through `ciso_*_q` (`608` FFs) and proved `LEAK 1 = 0, LEAK 2 = 0` via pin-level BFS cone check; hardened PnR SDC to bind exact post-map `ciso_*_q` `DFF` cells. | Eliminated `100%` of cross-domain multicycle leaks invariant to `repair_design` buffer insertion. |
| **Loop 4 (`#688` -> `61519a83`)** | Post-CTS STA on `0f768204` isolated 3 warm-domain (`clk_i -> clk_i`) post-`u_sram_256x128/Q` cones (`trap_tval_o` `64b` adder, `blk_af_cap` `af_*_q`, `lk_sp_i`/`lk_ustate_i` -> 512-entry Tag CAM). | Cut all 3 post-SRAM warm cones in `61519a83` (`-76.8%` comb cone, `u_cvm_fe` `+strash;map` `854.77 -> 514.31 kGE`) and unstacked `cold_slots` with `>= 72 um` pin channels. | `13`-SRAM `top_mainline` closed with `0` GRT overflow (`23.03%`), `DRC = 0`, `TNS = 0.000` across `TT/SS/FF`, `TT R2R = 124.66 MHz`. |
| **Loop 5 — Track A/E2 (`#708/#710` -> `625abf23`)** | `OpenSTA read_vcd` on `61519a83` caught `103.700 mW` dynamic power in `native_idle` (`mode_key=0`) from ungated `i_uop_cache` + `/2` `cold_clk_w` clock trees (`59.4 mW` clock + `39.9 mW` FF internal); 16-entry Tier-2 CAM remained in soft FFs (`10,008` VU47P LUTRAM LUTs). | Added root warm `CKGTX2_9TSVT` hard ICG (`u_icg_warm_root`, `2` hard ICGs total), dual-bank A/B R16 shadow config + 32-entry hard-SRAM Tier-2 CAM (`13 -> 20` Chimera SRAMs, `129 -> 136` core SRAMs), `CRC-32C`, dual-slot 256b `DuC`, and `W25-RTL-BUG-10/11` fixes. | **`native_idle` dynamic power collapsed `103.700 -> 2.893 mW` (`-97.21%`, `35.85×` reduction; `0/399` `warm_clk_w` & `cold_clk_w` toggles)**; 20-macro `Chimera-Mainline` closed with **`DRC = 0`, `GRT overflow = 0` (`18.51%`)**, `TNS = 0.000` `TT/SS/FF`; VU47P LUTRAM dropped `24,152 -> 4,080` (`-83.11%`). |

---

## 2. Post-Cut 55 nm Sub-Macro 0-DRC PnR Summary (`estimated_lef_rc`)

Receipts: [`vm_fetch/metrics.json`](../../products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/vm_fetch/metrics.json), [`aux6_rename/metrics.json`](../../products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/aux6_rename/metrics.json), [`uop_cache_512/metrics.json`](../../products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/uop_cache_512/metrics.json), [`parsevm_p4/metrics.json`](../../products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/parsevm_p4/metrics.json).

| Metric (`estimated_lef_rc` + `read_spef`) | `vm_fetch` (`PIPE_ALIGN_OUT=1`) | `aux6_rename` (`PIPE_FREE_HEAD=1`) | `uop_cache_512` (`512e, 4w, OMNI_EN=1`) | `parsevm_p4` (`pkt_fast_en_i`, `/2` Cold) |
|---|---:|---:|---:|---:|
| **Die (`um × um` / `mm²`)** | `300.0 × 300.6` (`0.09018`) | `220.0 × 219.6` (`0.04831`) | `1800.0 × 1296.0` (`2.33280`) | `1020.0 × 900.0` (`0.91800`) |
| **Active Stdcells (`kGE` / `mm²`)** | `10,560` (`22.326` / `0.03215`) | `5,689` (`10.895` / `0.01569`) | `139,527` (`450.860` / `0.64924`) | `91,258` (`251.908` / `0.36275`) |
| **Flip-Flops (`DFF*`)** | `1,164` | `416` | `23,743` | `10,092` |
| **Hard `ics55_ecos_sram` Macros (`mm²`)** | `0` (`0.00000`) | `0` (`0.00000`) | `8× 256x128_m4` (`0.26581`) | `3× 256x64_m4_ww` (`0.05248`) |
| **Total Bare Silicon (`mm²`) / Util** | `0.03215 mm²` / `44.3%` | `0.01569 mm²` / `41.4%` | `0.91505 mm²` / `43.2%` | `0.41522 mm²` / `51.3%` |
| **GRT Usage / Overflow / DRT DRC** | `22.79%` / **`0`** / **`0` DRC** | `17.72%` / **`0`** / **`0` DRC** | `17.06%` / **`0`** / **`0` DRC** | `27.07%` / **`0`** / **`0` DRC** |
| **TT (`1.20V, 25C`) All-IO / R2R Fmax** | **`232.94` / `345.30 MHz`** | **`245.58` / `280.43 MHz`** | **`177.27` / `207.56 MHz`** | **`173.46` / `197.90 MHz`** (1-cyc)* |
| **SS (`1.08V, 125C`) All-IO / R2R Fmax** | **`153.35` / `180.80 MHz`** | **`144.86` / `147.97 MHz`** | **`101.29` / `110.44 MHz`** | **`97.56` / `101.08 MHz`** (1-cyc)* |
| **FF (`1.32V, -40C`) All-IO Fmax** | **`292.06 MHz`** | **`331.02 MHz`** | **`254.26 MHz`** | **`250.88 MHz`** (1-cyc)* |
| **3-Corner Hold WNS (`TT / SS / FF`)** | `+0.115 / +0.259 / +0.060 ns` | `+0.117 / +0.262 / +0.062 ns` | `+0.267 / +0.150 / +0.151 ns` | `+0.234 / +0.125 / +0.154 ns` |
| **TT / SS 3-Rail Leakage (`uW`)** | `3.708 / 41.861 uW` | `2.594 / 22.969 uW` | `143.817 / 924.179 uW` | `88.944 / 548.906 uW` |

*\*Under `COLD_MCP2_EN=1` (`/2` cold-domain clock), `parsevm_p4`'s `97.56 MHz SS / 173.46 MHz TT` single-cycle closure supports a **`195.12 MHz SS / 346.92 MHz TT`** main-core clock.*

---

## 3. Full-Frontend Converged 0-DRC PnR (`20`-SRAM Post-R16 `625abf23` vs `13`-SRAM `61519a83` vs Multi-PDK `Chimera-Nano`)

Receipts: [`top_mainline/metrics.json`](../../products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/top_mainline/metrics.json) (20-SRAM `625abf23`), [`top_nano_55nm/metrics.json`](../../products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/top_nano_55nm/metrics.json) (`61519a83`), [`top_nano_sg13g2/metrics.json`](../../products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/top_nano_sg13g2/metrics.json) (`61519a83`).

| Metric | **Final `Chimera-Mainline` (`625abf23`, 55 nm, 20 Hard SRAMs, Post-R16)** | Pre-R16 `Chimera-Mainline` (`61519a83`, 55 nm, 13 Hard SRAMs) | `Chimera-Nano` (`61519a83`, 55 nm, Soft-FF Iso-RTL)* | `Chimera-Nano` (`61519a83`, 130 nm `IHP SG13G2`, Soft-FF Iso-RTL)* |
|---|---:|---:|---:|---:|
| **Key Configuration** | `EMIT_W=4, COLD_EMIT_W=2, UOC=512×4w, CAM=32 (SRAM), COLD_SHADOW_BANK_EN=1, OMNI_EN=1, USE_ICS55_HARD_SRAM=1` | `EMIT_W=4, COLD_EMIT_W=2, UOC=512×4w, CAM=16 (FF), single-bank, OMNI_EN=1, USE_ICS55_HARD_SRAM=1` | `CHIMERA_NANO_EN=1, EMIT_W=2, COLD_EMIT_W=1, LUT=128, UOC=64×2w, USE_ICS55_HARD_SRAM=0` | Iso-RTL `CHIMERA_NANO_EN=1, EMIT_W=2, COLD_EMIT_W=1, LUT=128, UOC=64×2w, USE_ICS55_HARD_SRAM=0` |
| **Parasitic Extraction** | `estimated_lef_rc` (routed `.spef`) | `estimated_lef_rc` (routed `.spef`) | `estimated_lef_rc` (routed `.spef`) | **`OpenRCX SPEF`** (`IHP_rcx_patterns.rules`) |
| **Die (`um × um` / `mm²`)** | **`3000.0 × 2250.0` (`6.75000 mm²`)** | `2440.0 × 1980.0` (`4.83120 mm²`) | `1795.2 × 1800.0` (`3.23136 mm²`) | `4711.7 × 4711.7` (`22.20049 mm²`) |
| **Post-Route Active Stdcells (`kGE` / `mm²`)** | **`371,278` (`994.471 kGE` / `1.43204 mm²`)** | `341,386` (`923.214 kGE` / `1.32943 mm²`) | `367,584` (`1,115.463 kGE` / `1.60627 mm²`) | `453,526` (`1,167.915 kGE` / `8.47626 mm²`) |
| **Flip-Flops / Hard ICGs** | **`44,891` `DFF*` / `2× CKGTX2_9TSVT`** (`u_icg_warm_root` + `u_icg_cold`) | `44,167` `DFF*` / `1× CKGTX2_9TSVT` (`u_icg_cold`) | `62,352` `DFF*` / `1× CKGTX2_9TSVT` | `62,352` `DFF*` / `1× sg13g2_lgcp_1` |
| **Hard SRAM Macros (`mm²`)** | **`20`** (`8× 256x128_m4 + 12× 256x64_m4_ww` = **`0.47571 mm²`**) | `13` (`8× 256x128_m4 + 5× 256x64_m4_ww` = `0.35327 mm²`) | `0` (`0.00000 mm²`; `P2` core Nano w/ `1× 256x64` = `445.28 kGE + 0.0175 mm²`) | `0` (`0.00000 mm²`, pure standard-cell portability proof) |
| **Total Active Bare Silicon (`mm²`)** | **`1.90775 mm²`** (**`4.380%`** of `43.56 mm²` `W4_STD_PROD` die) | `1.68270 mm²` (`3.863%` of `43.56 mm²` die) | **`1.60627 mm²`** (`3.687%` of `43.56 mm²` die) | **`8.47626 mm²`** (`5.28×` area scaling 130 nm vs 55 nm) |
| **Active Core Utilization** | **`31.0%`** (`15.496%` macro-box share of `43.56 mm²`) | `38.0%` (`11.091%` macro-box share) | `54.1%` (`7.418%` macro-box share) | `39.0%` |
| **Multi-VT Share (`LVT / SVT / HVT`)** | **`8.6% / 68.1% / 23.3%`** (`86,636` HVT cells) | `7.5% / 61.6% / 30.9%` (`105,540` HVT cells) | `6.2% / 59.9% / 33.8%` (`124,366` HVT cells) | `100%` single-VT `sg13g2_stdcell` |
| **GRT Usage / Overflow / DRT DRC** | **`18.51%` / `0` / `0` DRC** (`0` macro ovlp, `20/20` PDN OK) | `23.03%` / `0` / `0` DRC (`13/13` PDN OK) | `23.49%` / **`0`** / **`0` DRC** | `19.54%` / **`0`** / **`0` DRC** |
| **Signoff Clock Period (`0` false paths)** | **`16.600 ns`** (`60.24 MHz`, `3.320 ns` 20% IO delay) | `16.000 ns` (`62.50 MHz`, `3.200 ns` 20% IO delay) | `14.000 ns` (`71.43 MHz`, `2.800 ns` 20% IO delay) | `28.000 ns` (`35.71 MHz`, `5.600 ns` 20% IO delay) |
| **TT (`1.20V, 25C`) sWNS / All-IO / R2R Fmax** | **`+5.930 ns` (`TNS=0.0`) / `93.72` / `115.13 MHz`** | `+5.369 ns` (`TNS=0.0`) / `94.06` / `124.66 MHz` | `+4.216 ns` (`TNS=0.0`) / **`102.21` / `138.72 MHz`** | `+7.927 ns` (`TNS=0.0`) / **`49.82` / `75.90 MHz`** |
| **SS (`1.08V, 125C`) sWNS / All-IO / R2R Fmax** | **`+0.056 ns` (`TNS=0.0`) / `60.44` / `61.00 MHz`** | `+0.043 ns` (`TNS=0.0`) / `62.67` / `65.18 MHz` | `+0.055 ns` (`TNS=0.0`) / **`71.71` / `71.89 MHz`** | `+3.038 ns` (`TNS=0.0`) / **`40.06` / `48.06 MHz`** |
| **FF (`1.32V, -40C`) sWNS / All-IO Fmax** | **`+7.224 ns` (`TNS=0.0`) / `106.66 MHz`** | `+6.824 ns` (`TNS=0.0`) / `108.98 MHz` | `+5.587 ns` (`TNS=0.0`) / **`118.86 MHz`** | `+10.752 ns` (`TNS=0.0`) / **`57.98 MHz`** |
| **3-Corner Hold WNS (`TT / SS / FF`, `TNS=0.0`)** | **`+0.248 / +0.415 / +0.142 ns`** | `+0.205 / +0.186 / +0.160 ns` | **`+0.270 / +0.527 / +0.165 ns`** | **`+0.172 / +0.336 / +0.079 ns`** |
| **3-Rail Leakage (`TT / SS / FF`, `mW`)** | **`0.27457 / 2.00646 / 0.38402 mW`** | `0.21707 / 1.74922 / 0.30636 mW` | **`0.20593 / 1.85987 / 0.30474 mW`** | `0.914 / 0.726 / 3.190 mW` (`VDD`) |
| **3-Way Signoff Verdict** | **`PASS`** | **`PASS`** | **`PASS`** | **`PASS`** |

*\*Note on `Chimera-Nano`: On `625abf23`, `COLD_SHADOW_BANK_EN = !CHIMERA_NANO_EN` (`0` under `CHIMERA_NANO_EN=1`) preserves single-bank Nano geometry while adding `u_icg_warm_root` and `CRC-32C` pre-validate FSM gates (quantified on `625abf23` in Section 5 Profile `P2` at `445.28 kGE + 1× 256x64_m4_ww`); the standalone soft-FF multi-PDK `top_nano_55nm` and `top_nano_sg13g2` PnR receipts above were closed at `DRC = 0` on `61519a83`.*

### Remaining Soft-FF Array Census in 20-SRAM `Chimera-Mainline @ 625abf23` (`44,891` `DFF*` FFs)
All 20 bulk storage and dual-bank A/B shadow arrays (`8× 256x128_m4` `UOC/DuC` data + `10× 256x64_m4_ww` Bank-A/Bank-B `lut_meta`, `lut_desc`, `lut_imm_cmp`, `prog`, `tpl` + **`2× 256x64_m4_ww` 32-entry Bank-A/Bank-B Tier-2 CAM**) are physically bound to official `ics55_ecos_sram` hard macros (`0` forbidden `memory_map` fallbacks). **All 15 Tier-2 CAM FF arrays (`cam_*_mem_q` and `g_cam_scan_bank[0..3].sb_*_mem_q`) present in `61519a83` are completely eliminated.** Only small single-cycle associative/control register structures remain in FFs:
- `i_uop_cache.{g_uoc_tag_way[0..3].way_tag_mem_q, cframe_mem_q, ctx_*_q}` (4-way Stage-1 parallel lookup tags + 16-entry context table);
- `i_base_fe.cstack_mem_q` (`32 × 98b` structured control-flow stack);
- `i_base_fe.i_parsevm.g_lut_imm_pal_on.{lut_hi_pal_q, lut_hi_pal_cnt_q}` (16-entry upper-immediate palette) and 2-entry Bank-A/Bank-B descriptor/CSR state (`b_*_q`, `bank_*_q`).

---

## 4. Six-Workload Real-RTL VCD Switching-Power Suite (`OpenSTA read_vcd`, `625abf23` vs `61519a83`)

Evaluated on the 0-DRC routed **20-SRAM `Chimera-Mainline @ 625abf23`** OpenDB + routed `.spef.gz` (`TT 1.20 V, 25 °C`, `estimated_lef_rc`) across 6 steady-state Verilator VCD traces regenerated on `625abf23` (`200` cycles at `T_clk = 7.000 ns` = `142.86 MHz`, `1,396.5 ns` window, scope `TOP/w4_chimera_mpu_top/u_core/g_chimera_vm_fetch/u_cvm_fe`, `16,836` directly VCD-annotated port/CTS/macro/ICG pins + `1,209,254` OpenSTA-propagated internal gate pins). Full receipts: [`top_mainline/vcd_power_suite.json`](../../products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/top_mainline/vcd_power_suite.json).

| Workload (`7.0 ns` = `142.86 MHz`, `200` cyc) | `warm_clk_w` / `cold_clk_w` Toggles (`/ 399` `clk_i`) | Guest Ops / Uops | Clock (`mW`) | Comb (`mW`) | Seq (`mW`) | Macro (`mW`) | **Post-R16 Dynamic (`mW`)** | 3-Rail Leak (`mW`) | **Post-R16 Total (`mW`)** | Pre-Track-A `61519a83` Dynamic (`mW`) | **Delta vs `61519a83`** | Dynamic `pJ / guest_op` (`pJ / uop`) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| **`native_idle`** (`mode_key=0`, `u_icg_warm_root` gated) | **`0` (`0.0%`) / `0` (`0.0%`)** | `0` / `0` (native) | **`0.133`** | `1.73` | **`0.0294`** | `1.25` | **`2.893`** | `0.275` | **`3.168`** | `103.700` | **`-100.807 mW` (`-97.21%`, `35.85×`)** | **`20.25 pJ/cyc`** (`-97.21%`) |
| **`p4_pkt`** (UOC-warm P4 packet burst, T14) | `399` (`100%`) / **`130` (`32.6%`)** | `345` / `346` | `58.7` | `6.05` | `37.0` | `1.25` | **`102.700`** | `0.275` | **`102.975`** | `95.900` | `+6.800 mW` (`+7.09%`, `+7` SRAMs) | **`415.71` (`414.51`)** |
| **`jvm_hot`** (JVM SE 21 hot loop, T08) | `399` (`100%`) / **`134` (`33.6%`)** | `475` / `300` | `59.0` | `6.16` | `37.2` | `1.25` | **`103.400`** | `0.275` | **`103.675`** | `96.400` | `+7.000 mW` (`+7.26%`, `+7` SRAMs) | **`304.00` (`481.33`)** |
| **`wasm_hot`** (Wasm 2.0 hot superblock, T06) | `399` (`100%`) / **`140` (`35.1%`)** | `494` / `312` | `59.6` | `6.37` | `37.5` | `1.25` | **`104.500`** | `0.275` | **`104.775`** | `97.200` | `+7.300 mW` (`+7.51%`, `+7` SRAMs) | **`295.41` (`467.74`)** |
| **`python_hot`** (CPython 3.14 PEP 659 loop, T10) | `399` (`100%`) / `164` (`41.1%`) | `833` / `520` | `61.7` | `7.98` | `38.9` | `1.25` | **`109.600`** | `0.275` | **`109.875`** | `108.500` | `+1.100 mW` (`+1.01%`, `+7` SRAMs) | **`183.74` (`294.34`)** |
| **`x86_avx2_hot`** (x86-64 + 256b 8-lane AVX2 `VEX.L=1`, T07) | `399` (`100%`) / `200` (`50.1%`) | `2` / `2` (cold) | `65.0` | `9.13` | `40.8` | `1.25` | **`115.900`** | `0.275` | **`116.175`** | `110.700` | `+5.200 mW` (`+4.70%`, `+7` SRAMs + `DuC`) | `811.30 pJ/cyc` |

*(Note: Individual `Clock`/`Comb`/`Seq`/`Macro` group columns above report OpenSTA's `VDD`-rail group totals incl. `0.250–0.255 mW` `VDD` leakage; **Post-R16 Dynamic** is exact `Internal + Switching`, and **Post-R16 Total** adds full 3-rail `VDD + VNW + VPW` TT leakage `0.27457 mW`.)*

### Key Physical Power Forensics (`625abf23`)
1. **`u_icg_warm_root` Validated on Routed 20-Macro Silicon (`-97.21%` Native-Idle Dynamic Power Reduction):** In pure native RVA23 execution (`native_idle.vcd`, `mode_key_i == 0`), `u_icg_warm_root` and `u_icg_cold` hold **`warm_clk_w = 0 / 399` (`0.0%`)** and **`cold_clk_w = 0 / 399` (`0.0%`)** toggles (down from `399/399` and `182/399` on `61519a83`). Clock-tree power drops **`59.4 -> 0.133 mW` (`-99.78%`)** and sequential FF power drops **`39.9 -> 0.0294 mW` (`-99.93%`)**, cutting total `u_cvm_fe` dynamic power from **`103.700 mW` -> `2.893 mW` (`-97.21%` vs `61519a83`, `-97.30%` vs active guest mean `107.22 mW`)**.
2. **Modest Active Power Cost of Full Dual-Bank R16 + Hard-SRAM CAM (`+1.0%` to `+7.5%`):** Expanding from `13` to `20` hard SRAMs (`+7× 256x64_m4_ww` for Bank-B hitless pack swap and 32-entry Tier-2 CAM) plus `CRC-32C` and dual-slot `DuC` adds only `+1.1 to +7.3 mW` (`+1.01%` to `+7.51%`) during active guest VM execution, while `u_icg_cold` continues to gate `cold_clk_w` down to `32.6%–35.1%` on UOC-warm loops (`183.7–415.7 pJ/guest_op`).

---

## 5. Strict 4-Way Iso-PDK Whole-Core `W4_STD_PROD` (`w4_chimera_mpu_top @ 625abf23`) Comparison & `XCVU47P` Refresh

Receipts: [`core_resizing/core_resizing_summary.json`](../../products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/core_resizing/core_resizing_summary.json).

### 5.1 Four-Way Iso-PDK 55 nm `ICsprout55 v2` (`P0 / P1 / P2 / P3` on `625abf23`, `0` `$dlatch/$div/$mod`)

| 55 nm Whole-Core Metric (`w4_chimera_mpu_top @ 625abf23`) | **`P0`: No-Chimera Native RVA23** (`VM_FETCH=0, OMNI=0, AUX6=0`) | **`P1`: Chimera-v2.5 Base** (`20`-SRAM A/B, `OMNI_EN=0`) | **`P2`: Chimera-Nano** (`NANO=1, SHADOW_BANK=0, OMNI=1`) | **`P3`: Chimera-Omni Full** (`20`-SRAM A/B, `OMNI_EN=1`) | **Marginal Omni Cost (`P3` vs `P1`)** |
|---|---:|---:|---:|---:|---:|
| **Total Bound `ics55_ecos_sram` Hard Macros (`u_cvm_fe`)** | **`116`** (`0` Chimera) | **`136`** (`+20` Chimera) | **`117`** (`+1` Chimera `256x64`) | **`136`** (`+20` Chimera) | **`+0` macros** |
| **Hard `CKGTX2_9TSVT` ICGs (`u_cvm_fe`)** | `12` (`0` Chimera) | `14` (`+2` Chimera) | `14` (`+2` Chimera) | `14` (`+2` Chimera) | `+0` ICGs |
| **`u_cvm_fe` Hierarchical Stdcells / FFs** | `0` / `0` FFs | `573,506` / `45,869` FFs | `256,934` / `17,973` FFs | **`577,097` / `46,080` FFs** | **`+3,591` / `+211` FFs** |
| **`u_cvm_fe` Stdcell `kGE` (`mm²` stdcell + `mm²` SRAM)** | `0.00 kGE` (`0.0000 mm²`) | `990.15 kGE` (`1.4258 + 0.4757 = 1.9015 mm²`) | `445.28 kGE` (`0.6412 + 0.0175 = 0.6587 mm²`) | **`995.89 kGE` (`1.4341 + 0.4757 = 1.9098 mm²`)** | **`+5.74 kGE` (`+0.0083 mm²`)** |
| **Whole-Core Active Stdcells (`Delta vs P0`)** | **`7,197,168`** (baseline) | `8,262,684` (`+1,065,516`, `+14.80%`) | `7,944,791` (`+747,623`, `+10.39%`) | **`8,266,275` (`+1,069,107`, `+14.85%`)** | **`+3,591` (`+0.043%`)** |
| **Whole-Core Flip-Flops (`Delta vs P0`)** | **`332,958`** (baseline) | `389,539` (`+56,581`, `+16.99%`) | `361,531` (`+28,573`, `+8.58%`) | **`389,750` (`+56,792`, `+17.06%`)** | **`+211` (`+0.054%`)** |
| **Whole-Core Stdcell Area (`kGE` / `mm²`, `Delta vs P0`)** | **`11,508.74 kGE`** (`16.5726 mm²`) | `13,241.54 kGE` (`19.0678 mm²`, `+15.06%`) | `12,692.26 kGE` (`18.2768 mm²`, `+10.28%`) | **`13,247.28 kGE` (`19.0761 mm²`, `+15.11%`)** | **`+5.74 kGE` (`+0.043%`)** |
| **Bound Hard-SRAM Bare Area (`mm²`)** | `1.8406 mm²` | `2.3163 mm²` (`+0.4757 mm²`) | `1.8581 mm²` (`+0.0175 mm²`) | **`2.3163 mm²` (`+0.4757 mm²`)** | `+0.0000 mm²` |
| **Total Active Bare Silicon (`mm²`, `Delta vs P0`)** | **`18.4132 mm²`** | `21.3841 mm²` (`+2.9709 mm²`, `+16.13%`) | `20.1349 mm²` (`+1.7217 mm²`, `+9.35%`) | **`21.3924 mm²` (`+2.9792 mm²`, `+16.18%`)** | **`+0.0083 mm²` (`+0.039%`)** |
| **Resized Die @ 60% Stdcell Util (+180 um IO ring)** | `6.05 × 6.05 mm` (`36.6025 mm²`) | `6.45 × 6.45 mm` (`41.6025 mm²`, `+13.66%`) | `6.30 × 6.30 mm` (`39.6900 mm²`, `+8.44%`) | **`6.45 × 6.45 mm` (`41.6025 mm²`, `+13.66%`)** | **`0.0000 mm²` (`0.00%`)** |
| **Stdcell Util on Reference `43.56 mm²` `W4_STD_PROD` Die** | `48.12%` | `56.49%` (`u_cvm_fe` = `4.365%` die) | `53.10%` (`u_cvm_fe` = `1.512%` die) | **`56.52%` (`u_cvm_fe` = `4.384%` die)** | `+0.03` pct pts |
| **Whole-Core TT (`1.20V, 25C`) 3-Rail Leakage (`Delta vs P0`)** | **`1.4019 mW`** | `1.5701 mW` (`+0.1682 mW`, `+12.00%`) | `1.4928 mW` (`+0.0909 mW`, `+6.48%`) | **`1.5705 mW` (`+0.1686 mW`, `+12.03%`)** | **`+0.0004 mW` (`+0.4 uW`)** |
| **Whole-Core SS (`1.08V, 125C`) 3-Rail Leakage (`Delta vs P0`)** | **`22.2841 mW`** | `25.5139 mW` (`+3.2298 mW`, `+14.49%`) | `24.4265 mW` (`+2.1424 mW`, `+9.61%`) | **`25.5240 mW` (`+3.2399 mW`, `+14.54%`)** | **`+0.0101 mW` (`+10.1 uW`)** |
| **Whole-Core Longest Comb Depth (`Yosys ltp` levels)** | **`489` levels** | **`489` levels (`+0`)** | **`489` levels (`+0`)** | **`489` levels (`+0`)** | **`0` levels** |
| **Native RVA23 Mode Total Power Delta vs `P0` (`TT`)** | `0.0000 mW` (ref) | `+3.0612 mW` (`+2.893` dyn + `+0.1682` leak) | `<= +2.98 mW` (`u_icg_warm_root` gated) | **`+3.0616 mW` (`+2.893` dyn + `+0.1686` leak)** | **`+0.0004 mW`** |
| **Routed Chimera Block Fmax (`TT R2R / SS R2R`, `.spef`)** | N/A (native only) | `115.13 / 61.00 MHz` (`u_cvm_fe` 20-SRAM)* | `138.72 / 71.89 MHz` (`top_nano_55nm`) | **`115.13 / 61.00 MHz`** (`vm_fetch`: `345/181`, `aux6`: `280/148`) | `0.00 MHz` penalty |

*\*Timing & Power Accounting Note: Full `~8.27M`-stdcell hierarchical whole-core PnR/CTS is outside W25 scope (raw pre-CTS OpenSTA on unbuffered post-Yosys netlists is dominated by unbuffered `X0P5` cells driving `>300k` FF loads prior to `repair_design`). Exact `Yosys ltp` topological depth across all four profiles is **`489` levels (`delta = 0`)**, proving the whole-core longest combinational cone resides in the untouched native RVA23 backend/FPU/RVV execution cluster, while post-route `.spef.gz` PnR closes `vm_fetch` (`345.30 MHz TT R2R`), `aux6_rename` (`280.43 MHz TT R2R`), `Chimera-Nano` (`138.72 MHz TT R2R`), and 20-SRAM `Chimera-Mainline` (`115.13 MHz TT R2R / 61.00 MHz SS R2R`).*

### 5.2 Historical Wave 24 (`0aa384cc`) -> Post-R16 Wave 25 (`P3 @ 625abf23`) Whole-Core 55 nm Net Shrink
Compared against the Wave 24 soft-FF baseline (`0aa384cc`: `116` hard SRAMs, `8,570,369` stdcells, `533,030` FFs, `14,035.68 kGE` = `20.2114 mm²` stdcell, `6.60 × 6.60 mm` = `43.56 mm²` die), final post-R16 `P3 @ 625abf23` (**including** `20` Chimera hard SRAMs, dual-bank A/B R16, 32-entry hard-SRAM CAM, `CRC-32C`, dual-slot 256b `DuC`, and `mosaic_core` `Chimera-NBTB`/BHT!) delivers:
- **Bound Hard SRAMs:** `116 -> 136` (**`+20` official `ics55_ecos_sram` hard macros**, `1.8406 -> 2.3163 mm²`);
- **Whole-Core Active Stdcells & FFs:** **`-304,094` stdcells (`-3.55%`)** and **`-143,280` FFs (`-26.88%`)** (`u_cvm_fe` alone shrank **`1,184,355 -> 577,097` stdcells = `-51.27%`** and **`197,603 -> 46,080` FFs = `-76.68%`**);
- **Whole-Core Stdcell Area & Die:** **`-788.40 kGE` (`-1.1353 mm²`, `-5.62%`)**, shrinking the 60%-util die from `43.5600 mm²` (`6.60 × 6.60 mm`) to **`41.6025 mm²` (`6.45 × 6.45 mm`, `-4.49%`)**.

### 5.3 Refreshed AWS EC2 F2 `XCVU47P` (`yosys synth_xilinx -family xcup -uram` on `625abf23`, `0` `$dlatch/$div/$mod`)

| `XCVU47P` Resource (`1,303,680` LUT6, `2,016` BRAM36) | Wave 24 (`0aa384cc`) | Pre-R16 (`61519a83`) | **Final Post-R16 (`625abf23`)** | **`u_cvm_fe` Cumulative (`625abf23`)** | **Net Delta (`625abf23` vs `0aa384cc`)** |
|---|---:|---:|---:|---:|---:|
| **Core Total LUT6 (`% VU47P`)** | `1,688,784` (`129.54%`) | `1,718,694` (`131.83%`) | **`1,727,522` (`132.51%`)** | **`67,767` (`5.20%` VU47P)** | `+38,738` (`+2.29%`, incl. `NBTB`/BHT + dual-bank R16) |
| **Core + CL Shell (`4,773` LUT6) (`% VU47P`)** | `1,693,557` (`129.91%`) | `1,723,467` (`132.20%`) | **`1,732,295` (`132.88%`)** | — | `+2.97` pct pts (F2 lean `W4PD` profile used for 1-die fit) |
| **Distributed LUTRAM LUTs** | `24,152` | `10,008` | **`4,080`** | **`4,080`** | **`-20,072` (`-83.11%` LUTRAM reclaimed!)** |
| **Core Flip-Flops (`FD*`, `% VU47P`)** | `330,555` (`12.68%`) | `333,664` (`12.80%`) | **`337,418` (`12.94%`)** | **`15,207` (`0.58%` VU47P)** | `+6,863` (`+2.08%`) |
| **Block RAM (`BRAM36_equiv`, `% VU47P`)** | `1,468` (`72.82%`) | `1,515` (`75.15%`) | **`1,565` (`77.63%`)** | **`141` (`6.99%` VU47P)** | **`+97` BRAM36** (converting soft LUTRAM + A/B CAM/banks to BRAM) |

---

## 6. Fail-Closed Negative-Control Verification & Hygiene Audit

Receipt: [`neg_controls_report.json`](../../products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/neg_controls_report.json).

- **`18/18` Isolated Fail-Closed Negative Controls (`9/9` in `run_chimera_omni_pnr.py --test-neg-controls` + `9/9` in `run_chimera_omni_top_pnr.py --test-neg-controls`) — `PASS`:**
  1. `positive_clean_baseline_passes` (`errors = []`);
  2. `remove_macro_memory_map_fallback` (live Yosys synthesis without SRAM wrapper catches all 5 forbidden `g_behav_uoc_mem.*` FF fallbacks and macro count mismatch `0 != 8`);
  3. `netlist_vs_odb_macro_count_mismatch` (`7 != 8` caught);
  4. `macro_bbox_overlap` (`1` overlapping macro pair caught);
  5. `tritonroute_drc_nonzero` (`DRC = 3 != 0` caught);
  6. `negative_setup_wns_isolated` (`sWNS = -0.250 ns` isolated failure caught);
  7. `negative_hold_wns_isolated` (`hWNS = -0.050 ns` isolated failure caught);
  8. `macro_pdn_disconnected_isolated` (`VDD/VSS` PDN disconnect caught);
  9. `openroad_nonzero_rc_isolated` (`openroad_rc = 1` caught).
- **Governance & Archive Footprint Gates:**
  - Committed `products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/` footprint: **`5,296 KiB` (`5.17 MiB` < `6.00 MiB` cap)**; heavy `.odb` / raw `.def` / `.spef.gz` / whole-core `.v` scratch files stay strictly under gitignored `build/icsprout55_chimera_omni/`.
  - Commercial EDA tool-name scan across all plain, `.gz`, and `.xz` files: **`0` hits**.
  - `R01=0`, `DOCS_DIFF=0`, `0` `.md` files in `sim/` or `build/`, `make check-docs check-records check-isolation` **`PASS`**.
