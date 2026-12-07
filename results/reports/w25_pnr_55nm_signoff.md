# Track W25-4 Phase 2 Final 55 nm `ICsprout55 v2` & Multi-PDK OpenROAD Signoff Report

- **Track / Lead:** W25-4 (`w25-pnr-carbon`) — 55 nm `ICsprout55 v2` & 130 nm `IHP SG13G2` OpenROAD Physical Design, Multi-VT, Real-Workload VCD Power & Whole-Core Re-Sizing
- **Converged RTL Commit:** `61519a83` (`W25-Perf` `0f768204` + `#688` post-SRAM warm-cone timing cuts + `W25-RTL-BUG-09` fix)
- **Machine-Readable Companion:** [`w25_pnr_55nm_signoff.json`](w25_pnr_55nm_signoff.json) | Phase 1 Baseline Audit: [`w25_pnr_phase1_audit.md`](w25_pnr_phase1_audit.md)
- **Committed PnR Tree:** `products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/` (`5.00 MiB` = `5,124 KiB`, strictly `< 6.0 MiB` budget; `18/18` fail-closed negative-control self-tests `PASS`)

> [!IMPORTANT]
> **Mandatory Parasitic, Multi-VT Implant & Leakage Disclosures (Pre-Foundry Signoff):**
> 1. **55 nm Parasitic Source (`estimated_lef_rc`):** All 55 nm `ICsprout55 v2` (`N551P6M_ecos.lef`, `1P6M`, `SC9T_site` `0.20 × 1.80 um`, `1 GE = 1.44 um²`) post-route timing and power results use **`estimated_lef_rc`** — nominal technology-LEF layer `RPERSQ`, `CPERSQDIST`, and `EDGECAP` parasitics exported after detailed routing (`estimate_parasitics -global_routing -spef_file`) and annotated across `TT (1.20 V, 25 °C)`, `SS (1.08 V, 125 °C)`, and `FF (1.32 V, -40 °C)` via `read_spef`. These are **NOT** calibrated foundry signoff RCX extractions.
> 2. **130 nm Parasitic Source (`OpenRCX SPEF`):** The iso-RTL 130 nm `IHP SG13G2` (`7M`, `1 GE = 7.2576 um²`) `Chimera-Nano` run uses OpenROAD `OpenRCX` pattern-based extraction (`IHP_rcx_patterns.rules`) with 3-corner `TT/SS/FF` `read_spef`.
> 3. **55 nm Multi-VT Implant Status:** `ICsprout55_9T{SVT,LVT,HVT}` share identical `SC9T_site` (`0.20 × 1.80 um`) cell footprints, while `N551P6M_ecos.lef` declares `NVT1/PVT1/NVT3/PVT3` as bare `MASTERSLICE` layers without spacing/enclosure rules (`1,450` `OBS` implant rectangles in `9TLVT`/`9THVT` LEFs vs `0` in `9TSVT`). Multi-VT area parity is iso-footprint pending foundry implant DRC/LVS signoff.
> 4. **3-Rail Leakage (`VDD + VNW + VPW`) & Honest SDCs:** Every 55 nm leakage figure sums all three Liberty `pg_pin` rails (`VDD + VNW + VPW`, capturing the `67.7%–69.5%` `VNW` share of SS stdcell leakage). Synchronous `rst_n_i` is fully timed with **zero** `set_false_path` anywhere; `COLD_MCP2_EN=1` `/2` multicycle (`2` setup / `1` hold) is applied strictly to `u_icg_cold`-clocked cells and the `608` buffer-invariant `ciso_*_q` isolation FFs (`LEAK 1 = 0, LEAK 2 = 0` proven on `61519a83`). Zero commercial EDA tool names appear anywhere in scripts, logs, or reports.

---

## 1. Four-Loop RTL↔PnR Silicon Co-Design Convergence (`0aa384cc` -> `61519a83`)

| Co-Design Loop | PnR Forensic Bottleneck Identified | RTL Architectural Fix Adopted | Measured 55 nm Physical Impact |
|---|---|---|---|
| **Loop 1 (`#645` -> `4bf56982`)** | Unregistered `mosaic_chimera_v25_fe` `285,548`-FF soft arrays (`3,283.1 kGE`, `4.728 mm²`); `aux6_rename` `+0.008 ns` SS margin; `uop_cache_512` `-2.925 ns` SS Stage-2 `CLK->Q` + OOB + `64b` adder cone. | `PIPE_ALIGN_OUT=1` (`vm_fetch`), `PIPE_FREE_HEAD=1` + hoisted PRF read (`aux6_rename`), `SYNC_UOC_RD=1`, `13× ics55_ecos_sram` hard-macro wrapper (`w4_chimera_sram_ics55.sv`), `CKGTX2_9TSVT` `/2` cold ICG. | `aux6_rename` `7.0 ns` SS slack `+0.008 -> +0.097 ns` (TT `220.90 -> 245.58 MHz`, R2R `280.43 MHz`); `vm_fetch` R2R TT `345.30 MHz` / SS `180.80 MHz`; whole-core bound hard SRAMs `116 -> 129`. |
| **Loop 2 (`#662` -> `55418555`)** | `uop_cache_512` `33b` linear-memory OOB adder and `4× 64b` EA ripple adders serialized after `ics55_ecos_sram_256x128_m4` `CLK->Q` (`3.53 ns` SS). | Precomputed bounds/offset checks and cut post-SRAM carry chains in `mosaic_chimera_uop_cache.sv`, plus canyon-free `1800.0 × 1296.0 um` 8-macro ring. | `uop_cache_512` achieved `0` DRT DRC, `0` GRT overflow (`17.06%`), `+0.150 ns` SS / `+0.267 ns` TT hold, `110.44 MHz` SS R2R / `207.56 MHz` TT R2R. |
| **Loop 3 (`#681` -> `0f768204`)** | Post-CTS STA on full 13-macro `mosaic_chimera_v25_fe` caught combinational single-cycle paths leaking across the `/2` `COLD_MCP2_EN=1` (`cold_clk_w <-> clk_i`) domain boundary. | Registered all cross-domain handshakes through `ciso_*_q` (`608` FFs) and proved `LEAK 1 = 0, LEAK 2 = 0` via pin-level BFS cone check; hardened PnR SDC to bind exact post-map `ciso_*_q` `DFF` cells (`build_cold_mcp2_sdc_block`). | Eliminated `100%` of cross-domain multicycle leaks invariant to `repair_design` buffer insertion. |
| **Loop 4 (`#688` -> `61519a83`)** | Post-CTS STA on `0f768204` (`-7.348 ns` at `10 ns`) isolated 3 warm-domain (`clk_i -> clk_i`) post-`u_sram_256x128/Q` cones (`trap_tval_o` `64b` adder, `blk_af_cap` `af_*_q`, `lk_sp_i`/`lk_ustate_i` -> 512-entry Tag CAM), plus a `cold_slots` face-to-face `MET1` pin slit in PnR. | Cut all 3 post-SRAM warm cones in `61519a83` (`-76.8%` comb cone, `u_cvm_fe` `+strash;map` `854.77 -> 514.31 kGE`) and unstacked `cold_slots` with `>= 72 um` (40-row) unobstructed pin channels. | `top_mainline` GRT overflow dropped to **`0 / 0 / 0` across `MET1..T4M2` (`23.03%`)**, `DRC = 0`, `TNS = 0.000` setup & hold across `TT/SS/FF`, `TT R2R = 124.66 MHz`. |

---

## 2. Post-Cut 55 nm Sub-Macro 0-DRC PnR Summary (`61519a83`, `estimated_lef_rc`)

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

## 3. Full-Frontend Converged PnR (`Chimera-Mainline` 13-SRAM 55 nm vs Multi-PDK `Chimera-Nano`)

Receipts: [`top_mainline/metrics.json`](../../products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/top_mainline/metrics.json), [`top_nano_55nm/metrics.json`](../../products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/top_nano_55nm/metrics.json), [`top_nano_sg13g2/metrics.json`](../../products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/top_nano_sg13g2/metrics.json).

| Metric | `Chimera-Mainline` (`55 nm ICsprout55 v2`, 13 Hard SRAMs) | `Chimera-Nano` (`55 nm ICsprout55 v2`, Soft-FF Iso-RTL) | `Chimera-Nano` (`130 nm IHP SG13G2`, Soft-FF Iso-RTL) |
|---|---:|---:|---:|
| **Top Module & Key Config** | `mosaic_chimera_v25_fe` (`EMIT_W=4, COLD_EMIT_W=2, UOC=512×4w, CAM=16, OMNI_EN=1, USE_ICS55_HARD_SRAM=1`) | `mosaic_chimera_v25_fe` (`CHIMERA_NANO_EN=1, EMIT_W=2, COLD_EMIT_W=1, LUT=128, UOC=64×2w, USE_ICS55_HARD_SRAM=0`) | Iso-RTL `mosaic_chimera_v25_fe` (`CHIMERA_NANO_EN=1, EMIT_W=2, COLD_EMIT_W=1, LUT=128, UOC=64×2w, USE_ICS55_HARD_SRAM=0`) |
| **Parasitic Extraction** | `estimated_lef_rc` (routed `.spef`) | `estimated_lef_rc` (routed `.spef`) | **`OpenRCX SPEF`** (`IHP_rcx_patterns.rules`) |
| **Die (`um × um` / `mm²`)** | `2440.0 × 1980.0` (`4.83120 mm²`) | `1795.2 × 1800.0` (`3.23136 mm²`) | `4711.7 × 4711.7` (`22.20049 mm²`) |
| **Post-Route Active Stdcells (`kGE` / `mm²`)** | `341,386` (`923.214 kGE` / `1.32943 mm²`) | `367,584` (`1,115.463 kGE` / `1.60627 mm²`) | `453,526` (`1,167.915 kGE` / `8.47626 mm²`)* |
| **Flip-Flops / Hard `/2` Cold ICG** | `44,167` FFs / `1× CKGTX2_9TSVT` | `62,352` FFs / `1× CKGTX2_9TSVT` | `62,352` FFs / `1× sg13g2_lgcp_1` |
| **Hard SRAM Macros (`mm²`)** | **`13`** (`8× 256x128_m4 + 5× 256x64_m4_ww` = `0.35327 mm²`) | `0` (`0.00000 mm²`; Phase-1 7-SRAM Nano = `245.93 kGE + 0.1099 mm²`) | `0` (`0.00000 mm²`, pure standard-cell portability proof) |
| **Total Active Bare Silicon (`mm²`)** | **`1.68270 mm²`** (`3.863%` of `43.56 mm²` `W4_STD_PROD` die) | **`1.60627 mm²`** (`3.687%` of `43.56 mm²` die) | **`8.47626 mm²`** (`5.28×` area scaling 130 nm vs 55 nm) |
| **Active Core Utilization** | `38.0%` (`11.091%` macro-box share of `43.56 mm²`) | `54.1%` (`7.418%` macro-box share of `43.56 mm²`) | `39.0%` |
| **Multi-VT Share (`LVT / SVT / HVT`)** | **`7.5% / 61.6% / 30.9%`** (`105,540` HVT cells) | **`6.2% / 59.9% / 33.8%`** (`124,366` HVT cells) | `100%` single-VT `sg13g2_stdcell` |
| **GRT Usage / Overflow / DRT DRC** | `23.03%` / **`0`** / **`0` DRC** (`0` macro ovlp, `13/13` PDN OK) | `23.49%` / **`0`** / **`0` DRC** | `19.54%` / **`0`** / **`0` DRC** |
| **Signoff Clock Period (`0` false paths)** | `16.000 ns` (`62.50 MHz`, `3.200 ns` 20% IO delay) | `14.000 ns` (`71.43 MHz`, `2.800 ns` 20% IO delay) | `28.000 ns` (`35.71 MHz`, `5.600 ns` 20% IO delay) |
| **TT (`1.20V, 25C`) sWNS / All-IO / R2R Fmax** | `+5.369 ns` (`TNS=0.0`) / **`94.06` / `124.66 MHz`** | `+4.216 ns` (`TNS=0.0`) / **`102.21` / `138.72 MHz`** | `+7.927 ns` (`TNS=0.0`) / **`49.82` / `75.90 MHz`** |
| **SS (`1.08V, 125C`) sWNS / All-IO / R2R Fmax** | `+0.043 ns` (`TNS=0.0`) / **`62.67` / `65.18 MHz`** | `+0.055 ns` (`TNS=0.0`) / **`71.71` / `71.89 MHz`** | `+3.038 ns` (`TNS=0.0`) / **`40.06` / `48.06 MHz`** |
| **FF (`1.32V, -40C`) sWNS / All-IO Fmax** | `+6.824 ns` (`TNS=0.0`) / **`108.98 MHz`** | `+5.587 ns` (`TNS=0.0`) / **`118.86 MHz`** | `+10.752 ns` (`TNS=0.0`) / **`57.98 MHz`** |
| **3-Corner Hold WNS (`TT / SS / FF`, `TNS=0.0`)** | **`+0.205 / +0.186 / +0.160 ns`** | **`+0.270 / +0.527 / +0.165 ns`** | **`+0.172 / +0.336 / +0.079 ns`** |
| **3-Rail Leakage (`TT / SS / FF`, `mW`)** | **`0.21707 / 1.74922 / 0.30636 mW`** | **`0.20593 / 1.85987 / 0.30474 mW`** | `0.914 / 0.726 / 3.190 mW` (`VDD`) |
| **3-Way Signoff Verdict** | **`PASS`** | **`PASS`** | **`PASS`** |

*\*Pre-CTS Yosys synthesis for `nano_sg13g2` is `5.66241 mm²` (`780.204 kGE`, `62,352` FFs) vs `727.352 kGE` (`250,645` stdcells) on 55 nm `nano_55nm`; post-route `kGE` includes all CTS clock buffers and FF recirculating-feedback hold buffers.*

### Remaining Soft-FF Array Census in 13-SRAM `Chimera-Mainline` (`44,167` Total FFs)
All 11 bulk data/LUT/program/template arrays (`hdr_mem_q`, `lane0..3_mem_q`, `lut_meta_mem_q`, `lut_desc_mem_q`, `lut_imm_cmp_mem_q`, `prog_mem_q`, `tpl_mem_q`, `tpl_mem_cmp_q`) are bound to the `13` official `ics55_ecos_sram` hard macros (`0` forbidden `memory_map` fallbacks). The remaining `21` small low-latency associative/control arrays mapped to FFs are:
- `i_uop_cache.g_uoc_tag_way[0..3].way_tag_mem_q` (4-way Stage-1 parallel lookup tags + `cframe_mem_q`);
- `i_base_fe.cstack_mem_q` (`32 × 98b` structured control-flow stack);
- `i_base_fe.i_parsevm.{cam_meta_mem_q, cam_desc_mem_q, cam_imm_mem_q}` + `g_cam_scan_bank[0..3].{sb_ctl_mem_q, sb_pat_mem_q, sb_mask_mem_q}` (16-entry Tier-2 CAM scanner, scheduled to move into dedicated `256x64` hard SRAMs in Track A `#699`).

---

## 4. Six-Workload Real-RTL VCD Switching-Power Analysis (`OpenSTA read_vcd`, `61519a83`)

Evaluated on the 0-DRC routed 13-SRAM `Chimera-Mainline` OpenDB + routed `.spef.gz` (`TT 1.20 V, 25 °C`, `estimated_lef_rc`) across 6 steady-state Verilator VCD traces (`200` cycles at `T_clk = 7.000 ns` = `142.86 MHz`, `1,396.5 ns` window, scope `TOP/w4_chimera_mpu_top/u_core/g_chimera_vm_fetch/u_cvm_fe`). Full receipts: [`top_mainline/vcd_power_suite.json`](../../products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/top_mainline/vcd_power_suite.json).

- **Annotation Accounting:** `16,735` top-level port, CTS clock-network (`clk_i`, `cold_clk_w`), and unflattened SRAM/ICG pins are directly annotated from VCD (`1,117,728` Yosys-flattened `_123456_` internal gate pins receive propagated switching activity from OpenSTA).

| Workload (`7.0 ns` = `142.86 MHz`, `200` cyc) | `cold_clk_w` Toggles (`/ 399` `clk_i`) | Guest Ops / Uops in Window | Clock (`mW`) | Comb (`mW`) | Seq (`mW`) | Macro (`mW`) | Dynamic (`mW`) | 3-Rail Leak (`mW`) | Total (`mW`) | Dynamic `pJ / guest_op` (`pJ / uop`) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| **`p4_pkt`** (UOC-warm P4 burst) | **`130` (`32.6%`)** | `345` / `346` | `55.2` | `2.61` | `37.0` | `1.13` | **`95.9`** | `0.217` | **`96.12`** | **`388.19` (`387.07`)** |
| **`jvm_hot`** (JVM SE 21 hot loop) | **`134` (`33.6%`)** | `475` / `300` | `55.4` | `2.59` | `37.2` | `1.13` | **`96.4`** | `0.217` | **`96.62`** | **`283.42` (`448.74`)** |
| **`wasm_hot`** (Wasm hot superblock) | **`140` (`35.1%`)** | `494` / `312` | `55.9` | `2.63` | `37.5` | `1.13` | **`97.2`** | `0.217` | **`97.42`** | **`274.78` (`435.06`)** |
| **`native_idle`** (`mode_key=0` bypass, pre-Track-A) | `182` (`45.6%`) | `0` / `0` (native) | `59.4` | `3.32` | `39.9` | `1.13` | **`103.7`** | `0.217` | **`103.92`** | `725.90 pJ/cyc` (see note) |
| **`python_hot`** (CPython PEP 659 quickened) | `164` (`41.1%`) | `833` / `520` | `57.9` | **`10.55`** | `38.9` | `1.13` | **`108.5`** | `0.217` | **`108.72`** | **`181.90` (`291.39`)** |
| **`x86_avx2_hot`** (Cold `/2` AVX2 vector decode) | **`200` (`50.1%`)** | `2` / `2` (cold) | `60.9` | **`7.84`** | `40.8` | `1.14` | **`110.7`** | `0.217` | **`110.92`** | `774.90 pJ/cyc` |

### Key Physical Power Forensics
1. **Exact Monotonic `CKGTX2_9TSVT` Clock-Gating Correlation:** Measured clock-network dynamic power (`55.2 -> 55.4 -> 55.9 -> 57.9 -> 59.4 -> 60.9 mW`) tracks the exact physical `cold_clk_w` toggle count in the VCDs (`130 -> 134 -> 140 -> 164 -> 182 -> 200` out of `399` `clk_i` edges). When `Chimera-UOC` hits (`p4_pkt`, `jvm_hot`, `wasm_hot`), `u_icg_cold` gates `cold_clk_w` below even the `50%` `/2` divider (`32.6%–35.1%`) and cuts combinational decode power by **`-66.5%` to `-75.5%`** (`10.55 mW -> 2.59 mW`), delivering **`181.9–388.2 pJ/guest_op`**.
2. **Pre-Track-A `native_idle` Finding (Directly Motivating Track A Root Warm ICG):** On `61519a83`, `mode_key_i == 0` kept combinational decode quiet (`3.32 mW`, `-68.5%` vs `python_hot`), **but** `i_uop_cache/clk_i` (`399/399` toggles) and `cold_clk_w` (`182/399` `/2` toggles) remained clocked, drawing `59.4 mW` clock + `39.9 mW` FF internal clock-pin power (`103.7 mW` total dynamic). Adding a root `CKGTX2_9TSVT` warm-clock ICG gated on `!(mode_key_i == 8'd0 && !cfg_valid_i && !xcmd_valid_i)` (now scheduled in Track A `#699`) eliminates this idle clock tree switching in pure native RVA23 mode.

---

## 5. Whole-Core `W4_STD_PROD` (`w4_chimera_mpu_top @ 61519a83`) Live Re-Sizing

Receipts: [`core_resizing/core_resizing_summary.json`](../../products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/core_resizing/core_resizing_summary.json).

### 5.1 55 nm `ICsprout55 v2` (`116 -> 129` Official Hard SRAM Macros, `0` `$dlatch/$div/$mod`)

| 55 nm Whole-Core Metric (`W4_STD_PROD`) | Wave 24 Baseline (`0aa384cc`) | Wave 25 Converged (`61519a83`) | Net Delta (`61519a83` vs `0aa384cc`) |
|---|---:|---:|---:|
| **Bound `ics55_ecos_sram` Hard Macros** | `116` (`1.8406 mm²` bare) | **`129`** (`16× 64x128 + 24× 256x128 + 9× 256x64 + 64× 128x64 + 16× 128x32` = `2.1939 mm²` bare) | **`+13` hard macros (`+0.3533 mm²`)** |
| **`u_cvm_fe` Hierarchical Stdcells / FFs** | `1,184,355` / `197,603` FFs | **`474,973` / `42,770` FFs** (`+ 13` hard SRAMs) | **`-709,382` stdcells (`-59.90%`) / `-154,833` FFs (`-78.36%`)** |
| **`u_cvm_fe` Hierarchical Area (`kGE` / `mm²`)** | `2,271.97 kGE` (`3.2716 mm²`) | **`835.12 kGE` (`1.2026 mm²` stdcell + `0.3533 mm²` SRAM = `1.5558 mm²`)** | **`-1,436.85 kGE` (`-63.24%` stdcell; `3.572%` of `43.56 mm²` die)** |
| **Whole-Core Active Stdcells** | `8,570,369` | **`8,139,863`** (incl. new `W25-Perf` `Chimera-NBTB`/BHT!) | **`-430,506` (`-5.02%`)** |
| **Whole-Core Flip-Flops (`DFF*`)** | `533,030` | **`385,986`** | **`-147,044` (`-27.59%`)** |
| **Whole-Core Stdcell Area (`kGE` / `mm²`)** | `14,035.68 kGE` (`20.2114 mm²`) | **`13,063.24 kGE` (`18.8111 mm²`)** | **`-972.44 kGE` (`-1.4003 mm²`, `-6.93%`)** |
| **Resized Die @ 60% Stdcell Util (+180 um IO ring)** | `6.60 × 6.60 mm` (`43.5600 mm²`) | **`6.40 × 6.40 mm` (`40.9600 mm²`)** (`55.44%` util on `43.56 mm²`) | **`-2.6000 mm²` (`-5.97%` die shrink)** |

### 5.2 AWS EC2 F2 `XCVU47P` (`yosys synth_xilinx -family xcup -uram`, `0` `$dlatch/$div/$mod`)

| `XCVU47P` Resource (`1,303,680` LUT6, `2,016` BRAM36) | Wave 24 (`0aa384cc`) | Phase 2A (`4bf56982`, Pre-NBTB) | Final `W25-Perf` (`61519a83`) | `u_cvm_fe` Cumulative (`61519a83`) | Net Delta (`61519a83` vs `0aa384cc`) |
|---|---:|---:|---:|---:|---:|
| **Core Total LUT6 (`% VU47P`)** | `1,688,784` (`129.54%`) | `1,683,842` (`129.16%`) | `1,718,694` (`131.83%`) | **`62,188`** (`4.77%` VU47P) | `+29,910` (`+1.77%`, due to `mosaic_core` `NBTB`/BHT) |
| **Core + CL Shell (`4,773` LUT6) (`% VU47P`)** | `1,693,557` (`129.91%`) | `1,688,615` (`129.53%`) | `1,723,467` (`132.20%`) | — | `+2.29` pct pts (requires F2 lean profile for 1-die fit) |
| **Distributed LUTRAM LUTs** | `24,152` | `10,008` | **`10,008`** | `10,008` | **`-14,144` (`-58.56%`)** |
| **Core Flip-Flops (`FD*`, `% VU47P`)** | `330,555` (`12.68%`) | `327,227` (`12.55%`) | `333,664` (`12.80%`) | **`11,904`** (`0.46%` VU47P) | `+3,109` (`+0.94%`) |
| **Block RAM (`BRAM36_equiv`, `% VU47P`)** | `1,468` (`72.82%`) | `1,515` (`75.15%`) | **`1,515` (`75.15%`)** | **`91`** (`4.51%` VU47P) | **`+47` BRAM36** (reclaiming `14,144` LUTRAM LUTs) |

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
  - Committed `products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/` footprint: **`5,124 KiB` (`5.00 MiB` < `6.00 MiB` cap)**; heavy `.odb` / raw `.def` / `.spef.gz` scratch files stay strictly under gitignored `build/icsprout55_chimera_omni/`.
  - Commercial EDA tool-name scan across all plain, `.gz`, and `.xz` files: **`0` hits**.
  - `R01=0`, `DOCS_DIFF=0`, `0` `.md` files in `sim/` or `build/`, `make check-docs check-records check-isolation` **`PASS`**.
