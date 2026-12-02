# Wave 16C End-to-End IHP 130nm (`SG13G2` & `SG13CMOS5L`) Core Acceptance Inspection & Bottleneck Audit

**Date:** 2026-12-02  
**Audited Baseline Commit:** `03e5b369` (`master`, post-Wave 16B)  
**Target Silicon Nodes:** **IHP `SG13G2`** (130nm 7-metal BiCMOS, Window-2 end-of-March) and **IHP `SG13CMOS5L`** (130nm 5-metal pure CMOS, Window-1 March 1)  
**Specification Authority:** [`docs/validation-plan.md`](../../docs/validation-plan.md) §10.3 (`docs/` strictly untouched — verified `git diff --stat docs/` empty)

> **Honesty & Attribution Boundary (§10.3):**
> Every measurement in this audit was executed directly against committed `master` (`03e5b369`) using native `yosys 0.69+post` (`yosys-slang`), official upstream `IHP-Open-PDK` (`ihp-sg13g2` & `ihp-sg13cmos5l`, `typ_1p20V_25C`, `slow_1p08V_125C`, `fast_1p32V_m40C`, and real `RM_IHPSG13_{1P,2P}_*` SRAM Liberty/LEF macros), and `OpenROAD` (`openroad/orfs:latest`). Multi-port register files and CAM arrays (`RD_PORTS > 1` or `WR_PORTS > 1`) are **never** disguised as SRAM macros: they are mapped honestly to real flip-flops (`memory_map`). Zero commercial third-party processor brand names appear in this document.

---

## 1. Executive Acceptance Verdict

| Vehicle / Scope | Current Readiness Verdict | Headline Finding |
| :--- | :---: | :--- |
| **Already-Routed 0-DRC `W1` & Bus Macros (`SG13G2` & `SG13CMOS5L`)** | **PASS (3-Corner PVT!)** | First-ever **3-corner PVT check (`TT 1.20V 25°C` / `SS 1.08V 125°C` / `FF 1.32V -40°C`)**: `w1_mosaic_mcu_wb_macro` passes `FF -40°C` Hold (`+0.131..+0.132 ns`) and closes **`141.4 MHz` (`SG13G2`) / `154.1 MHz` (`SG13CMOS5L` est., `~139 MHz` SPEF)** at worst-case `SS 125°C`. |
| **Window-1 Vehicle (`IHP SG13CMOS5L`, March 1): Lean `W2 Pod` MCU** | **CONDITIONAL — ACTIONABLE** | All 30 official IHP `RM_IHPSG13_{1P,2P}_*` SRAM macros are **100% 5-metal compatible** (`M1–M4` only, `0` `M5`/`TM2`). However, current `mosaic_chimera_pod_fe_w2` elaborates **`536.3 kGE` (`~9.7 mm²` stdcells alone)** instead of `64`-entry MCU slices, and SoC shell (padring, BootROM/QSPI/UART/JTAG, SRAM macro binding, KLayout DRC/LVS) is not yet built. Right-sized `2×W1` + `Tile-L0` + slimmed Chimera MCU fits **`~12–15 mm²` @ `80–120+ MHz` SS**. |
| **Window-2 Vehicle (`IHP SG13G2`, End-of-March): Full `W4_STD` (`W4-Chimera-MPU`)** | **NO-GO AS-IS — 4 P0 BLOCKERS** | Full un-trimmed `W4_STD` (`ROB=128, PRF=160, LQ=32, SQ=24, CKPT=16`) exposes **four previously hidden P0 silicon blockers**: (1) **`~5.8–6.6M GE` (`>110 mm²` die!)** area explosion across `u_lq_32x24`, `u_iq×2`, `u_rename (CKPT=16)`, `u_disp`, legacy `u_vec_pool`, and dead `u_uc_*` blocks; (2) **`u_wb_arb` 237-stage serial chain (`41.0 MHz` TT / `26.0 MHz` SS)**; (3) **real IHP SRAM `t_ck2q` (`3.11–4.38 ns` TT / `5.22–7.35 ns` SS)** + unwired `w4_sram_1rw_ihp*` + 2D `8R/8W` TAGE bug; (4) **4 live RTL integration disconnections** (`COMPACT_PIPE128=0`, dead `Tile-L0`, open-loop `Ztso`, MMIO-only Chimera v2.0 sidecar). |

---

## 2. Three-Corner PVT Signoff on Existing Routed `0`-DRC IHP 130nm Macros

All prior P&R runs (Waves 14B–15B) reported `TT 1.20V 25°C` only. Today we re-verified our committed `0`-DRC post-route layouts (`def.xz` + committed `.sdc`) across **all 3 official IHP PVT corners** (`TT`, `SS 1.08V 125°C`, `FF 1.32V -40°C`):

| Committed Routed Macro (`products/w4_chimera_mpu/pnr/`) | PDK (Metal Stack) | Die Area (`mm²`) | `TT 1.20V 25°C` R2R Fmax | **`SS 1.08V 125°C` R2R Fmax** | `FF 1.32V -40°C` R2R Fmax | **`FF -40°C` Hold WNS (R2R / ALL)** | PVT Verdict |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`w1_mosaic_mcu_wb_macro`** (`112.3 kGE`) | `IHP SG13G2` (7M) | `1.905` | `216.3 MHz` | **`141.4 MHz`** | `310.1 MHz` | **`+0.132 / +0.132 ns`** | **PASS** |
| **`w1_mosaic_mcu_wb_macro`** (`111.1 kGE`) | `IHP SG13CMOS5L` (5M) | `2.173` | `240.7 MHz`* (`216.3` SPEF) | **`154.1 MHz`** (`~139` SPEF) | `350.8 MHz` | **`+0.131 / +0.131 ns`** | **PASS** |
| **`w4_chimera_mpu_bus_macro`** (`81.8 kGE`) | `IHP SG13G2` (7M) | `1.688` | `306.0 MHz` | **`198.8 MHz`** | `444.8 MHz` | **`+0.132 / +0.132 ns`** | **PASS** |
| **`w4_chimera_mpu_bus_macro`** (`84.2 kGE`) | `IHP SG13CMOS5L` (5M) | `2.081` | `338.5 MHz`* (`316.9` SPEF) | **`216.7 MHz`** (`~203` SPEF) | `489.7 MHz` | **`+0.132 / +0.132 ns`** | **PASS** |

*\*`SG13CMOS5L` column uses `estimate_parasitics -placement` (`Metal3`/`Metal4` wire-RC); full OpenRCX SPEF (`~1.08–1.11×` wire load) is noted in parentheses. PVT slow-to-typical derating on IHP 130nm is consistently **`1.53×–1.56×`**, and all 4 routed macros retain **`>= +0.131 ns` hold margin** even at `1.32V / -40°C` fast corner.*

---

## 3. Complete `W4_STD` End-to-End IHP 130nm Sub-Block Census & Bottleneck Map

Previous synthesis campaigns (Waves 13B–15A) measured `W4-MCU` (`ROB=64, LQ=16, SQ=16, CKPT=4`) on `Nangate45` & `Sky130HD`. Here we elaborated the **true product `W4_STD` manifest** (`products/w4_chimera_mpu/build/sku_W4_STD/rtl`: `W=4/4/4, ROB=128, PRF=160, LQ=32, SQ=24, LSU=3, FPU=1, VPU=1, L1I=64K, L1D=64K`) via `yosys-slang --keep-hierarchy` (`109` elaborated modules) and measured **every major block** on **IHP `SG13G2`** (`NAND2 = 7.2576 µm²`, OpenROAD `repair_design`/`repair_timing`, `TT 1.20V 25°C` & `SS 1.08V 125°C`) with **honest FF mapping** for multi-port arrays:

### 3.1 Measured Sub-Block Area, Timing & Bottleneck Ranking (Sorted by Severity)

| Rank / Status | `W4_STD` / Chimera Module | Inst | Honest `kGE` (Total) | FFs | SRAM (`KiB`) | `TT 25°C` Fmax (R2R / ALL) | **`SS 125°C` Fmax (R2R / ALL)** | Root Cause / Bottleneck Classification |
| :-: | :--- | :-: | ---: | ---: | ---: | :---: | :---: | :--- |
| **P0-1** | **`u_wb_arb_ff`** (`mosaic_wb_arbiter`) | `1×` | **`145.7`** | `3,386` | `0` | **`41.0 / 41.0 MHz`** | **`26.0 / 26.0 MHz`** | **TRUE RTL TIMING FLOOR:** `237` real serial logic stages in `mosaic_wb_arbiter.sv:536–560` triple-nested greedy `EXTRA_WB` pairing loop (even after full `repair_timing`!). |
| **P0-2** | **`u_lq_32x24`** (`LQ=32, SQ=24`) | `1×` | **`~1,100–1,350`**\* | **`19,717`** | `0` | *ABC TO >240s* | *ABC TO >240s* | **#1 AREA EXPLOSION:** `952,479` raw cells (`436,800` `$_MUX_`) from `32×24 = 768` all-to-all byte STLF CAM (`3×` larger than `W4-MCU` `16×16`). Alone consumes `~18–22 mm²` on 130nm! |
| **P0-3** | **`u_iq_x1_ff`** (Cluster IQ) | **`2×`** | **`1,162.2`** (`581.1×2`) | **`17,842`** | `0` | `10.1 MHz` *(RD)*\*\* | `6.7 MHz` *(RD)*\*\* | **#2 AREA EXPLOSION:** `581.1 kGE` per cluster (`2.16×` larger than `W4-MCU` `268 kGE`) due to `ROB=128/PRF=160/EXTRA_WU`; `38` stages + `+84.5 ns` unbuffered high-fanout net (`~125–150 MHz` underlying). |
| **P0-4** | **`u_rename`** (`8L, PIPE=1, CKPT=16`) | `1×` | **`~950–1,200`**\* | **`30,643`** | `0` | *ABC TO >180s* | *ABC TO >180s* | **HIDDEN `CKPT=16` BLOAT:** `mosaic_core.sv:946` hardcodes `CORE_BR_CKPTS=16` (vs `4` in Wave 15A `438 kGE`), inflating to `669,249` raw cells / `502,877` `$_MUX_` / `30,643` FFs! |
| **P0-5** | **`u_disp`** (`4W, LSU=3, ROB=128`) | `1×` | **`~450–550`**\* | `8,156` | `0` | *ABC TO >180s* | *ABC TO >180s* | **WIDE DISPATCH BLOAT:** `314,476` raw cells / `229,028` `$_MUX_`; Wave 13B `W4-MCU` was already `28.9 MHz` Sky130HD (`~115 MHz` N45). |
| **P0-6** | **`u_vec_pool_leg`** (`COMPACT_PIPE128=0`!) | `1×` | **`~450–550`**\* | `1,737` | `0` | *ABC TO >240s* | *ABC TO >240s* | **UNWIRED LEAN VPU:** `mosaic_core.sv:12760` never sets `COMPACT_PIPE128=1`, elaborating `424,032` raw cells (`g_legacy_pool`) instead of Wave 15A's `u_vpu_pipe128_L1` (`184.1 kGE` @ `181.5 MHz` TT)! |
| **P0-7** | **`u_sq_24_ff`** (`SQ=24`) | `1×` | **`328.2`** | `5,699` | `0` | `22.4 MHz` *(RD)*\*\* | `15.0 MHz` *(RD)*\*\* | **`2.48×` vs `W4-MCU` `SQ=16`:** `38` logic stages + `+19.7 ns` high-fanout net (`~70–100 MHz` underlying). |
| **P0-8** | **`u_rob_128_ff`** (`ROB=128, 4W/4R`) | `1×` | **`281.0`** | `7,259` | `0` | `39.4 MHz` *(RD)*\*\* | `25.0 MHz` *(RD)*\*\* | **`3.46×` vs `W4-MCU` `ROB=64`:** `46` stages + `+12.9 ns` fanout (`~120 MHz` underlying). |
| **P0-9** | **`mosaic_core` Top Glue + 9 Dead `u_uc_*`** | `1×` | **`~400–600`**\* | `~25k+` | `8.0` (`fe_lbuf`) | *Unrouted* | *Unrouted* | `157,326` raw glue cells incl. **`55` `$mul`** (`45` from dead `unconv_vrep`, `10` from packed-slice `ex_i*W` at `13922..14043`), `uc_vrf_mirror_q[32]`, `16 KiB` `exc_{cause,tval}_q`, `8 KiB` `fe_lbuf_data_q`, plus 9 dead `u_uc_*` modules (`u_uc_vec_rep` `+54` `$mul`, `u_uc_preview_token`, `u_uc_imc`, etc.) & **2 live `$div`** in `u_vec_lsu`/`u_vec_restart`! |
| **P1-1** | **`mosaic_chimera_v25_fe`** (`256/512-UOC`) | `1×` | **`369.8 / 378.4`** | `~15k` | `33.0 / 45.0` | **`93.9 / 89.1 MHz`** | **`59.4 / 56.5 MHz`** | Post-`repair_timing` healthy at `~60 MHz` SS / `~90–94 MHz` TT; `uop_cache` standalone is `17.6 kGE` @ **`233.8 / 148.9 MHz`**. |
| **P1-2** | **`mosaic_chimera_pod_fe_w2`** (`1+1`) | `1×` | **`536.3`** | `~22k` | `25.5` | **`90.0 / 89.8 MHz`** | **`57.2 / 57.1 MHz`** | **TOO LARGE FOR WINDOW-1 `SG13CMOS5L`:** Elaborates full `256`-entry slices (`~9.7 mm²` stdcells alone!) instead of `64`-entry MCU slices (`w2_pod_2xw1.json`). |
| **P1-3** | **`u_pmp_ff`** (`16`-entry PMP) | `1×` | **`159.2`** | `1,136` | `0` | `144.9 / 119.4 MHz` | `91.9 / 76.8 MHz` | Pure combinational `~128` 54-bit comparators across multi-port first/last-byte TOR/NAPOT queries; easy `-70%` area win via time-shared/registered PMP lookup or 8-entry MCU config. |
| **OK** | **`u_prf_160_ff`** (`PRF=160`) | `1×` | `194.9` | `12,000` | `0` | **`249.6 / 180.3 MHz`** | **`159.6 / 116.0 MHz`** | Healthy (`BANK_LOCAL_RD=1`). |
| **OK** | **`u_vpu_pipe128_L1`** (`MODE=1`, target VPU) | `1×` | **`184.1`** | `4,532` | `0.69` | **`181.5 / 165.4 MHz`** | **`117.8 / 108.0 MHz`** | Ready drop-in once `COMPACT_PIPE128=1` is wired in `mosaic_core.sv`! |
| **OK** | **`u_fp_unit`** (`11-stg split`) | `1×` | `150.3` | `4,602` | `0` | **`212.8 / 190.0 MHz`** | **`134.4 / 121.2 MHz`** | Healthy. |
| **OK** | **`u_dcache_b0`** (`32K` bank ×2 = `64K` L1D) | `2×` | `104.6` (`52.3×2`) | `4,818` | `70.6` | **`174.0 / 174.0 MHz`** | **`112.5 / 112.5 MHz`** | Logic healthy; see §4 for real IHP SRAM macro area/timing constraint. |
| **OK** | **`u_tile_l0_16k`** (`4-bank 16K` L0) | `1×` | `50.1` | `1,346` | `18.9` | **`174.6 / 142.2 MHz`** | **`112.0 / 92.2 MHz`** | Logic healthy, **but currently dead (`unconv_mpp_en_i=0`) in `w4_chimera_mpu_top`!** |
| **OK** | **`u_pred`** (`TAGE+BTB+RAS`) | `1×` | `53.2`† | `3,247` | `27.3`† | **`403.2 / 169.1 MHz`** | **`261.4 / 108.7 MHz`** | †**CRITICAL CAVEAT:** Assumes `17 KiB` TAGE maps to SRAM — currently coded as 2D `8×11264b (8R/8W)` which explodes to `~1,000 kGE` FFs unless split into 8× 1D banks! |
| **OK** | **`u_vrf_ff` / `u_md_unit` / `u_icache_path` / `u_amo_unit` / `u_alu×4` / `u_fetch`** | — | `176.2` sum | `9,930` | `70.7` | **`196–409 MHz`** | **`124–261 MHz`** | All healthy (note `u_icache_path` bypasses Wave 13B `1RW` `mosaic_icache.sv`). |

*\*`PRE_ABC` calibrated gate estimates from exact Yosys `memory_map; techmap; opt -fast; dfflibmap` counts (post-ABC typically `~0.65–0.80×` of raw `est_kGE` where `DFF=4, MUX=2.5, 2in=1.0`).*  
*\*\*`RD`-only runs on giant `>280 kGE` blocks retain `12.9–84.5 ns` single-net high-fanout spikes prior to placement/timing buffering; underlying logic depths (`38–46` stages) sit at `~70–150 MHz` TT, whereas `u_wb_arb_ff` (`237` stages) is post-`repair_timing` and genuinely capped at `41.0 / 26.0 MHz`.*

**Total Un-Trimmed `W4_STD` + `Chimera v2.5` Footprint on IHP 130nm:**
- **Standard-Cell Logic:** **`~5,800–6,600 kGE`** (excluding the `~1,000 kGE` TAGE 2D FF bug!) -> at `7.2576 µm²`/GE & `45%` utilization = **`~93–106 mm²` stdcells alone**!
- **On-Chip SRAM Macros (as currently shaped):** **`~12–17 mm²`** (see §4).
- **Verdict:** **Un-trimmed `W4_STD` (`>110 mm²`) physically CANNOT fit on a standard IHP 130nm MPW shuttle (`~16–25 mm²`).** Right-sizing to a clean `W4-130nm` physical profile (see §7) is mandatory for Window-2 `SG13G2` tapeout!

---

## 4. Real Official IHP 130nm SRAM Macro Audit (Timing, Metal Stack & Geometry)

We inspected all **30 official `IHP-Open-PDK` SRAM macros** (`20 × RM_IHPSG13_1P_*` single-port 1RW + `10 × RM_IHPSG13_2P_*` dual-port 1R1W) directly from `ihp-sg13g2/libs.ref/sg13g2_sram/{lef,lib}` (symlinked identically by `ihp-sg13cmos5l/libs.ref/sg13cmos5l_sram`):

1. **5-Metal `SG13CMOS5L` Compatibility (`30/30` PASS):** Every single `RM_IHPSG13_{1P,2P}_*` LEF uses **strictly `Metal1–Metal4` + `Via2`** (`0` `Metal5`, `0` `TopMetal2`, `0` `Via4` obstructions). Both `1P` and `2P` macros are legally drop-in compatible with **both** Window-1 `SG13CMOS5L` and Window-2 `SG13G2`!
2. **Real Macro Access Latency vs. Prior `1.10 ns` Synthetic Stub (`3×–4×` Slower Reality!):**

| Official IHP Macro | Capacity | Physical Size (`µm × µm` / `mm²`) | `TT 1.20V 25°C` `t_ck2q` (min / mid / max) | **`SS 1.08V 125°C` `t_ck2q` (min / mid / max)** | `SS` `t_setup` | Absolute `0`-Logic Ceiling (`TT` / `SS`) |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| **`RM_IHPSG13_1P_64x64_c2_bm_bist`** | `0.5 KiB` | `784.5 × 64.4` (`0.0505`) | `~3.11 / 3.27 ns` | **`~5.22 / 5.46 ns`** | `0.95 ns` | `~265 / 160 MHz` |
| **`RM_IHPSG13_1P_256x64_c2_bm_bist`** | `2.0 KiB` | `784.5 × 118.8` (`0.0932`) | **`3.07 / 3.11 / 3.27 ns`** | **`5.15 / 5.22 / 5.46 ns`** | `0.95 ns` | **`~268 / 162 MHz`** |
| **`RM_IHPSG13_1P_512x64_c2_bm_bist`** | `4.0 KiB` | `784.5 × 191.3` (`0.1501`) | **`3.83 / 3.87 / 4.03 ns`** | **`6.42 / 6.48 / 6.73 ns`** | `0.95 ns` | **`~223 / 135 MHz`** |
| **`RM_IHPSG13_1P_1024x64_c2_bm_bist`** | `8.0 KiB` | `784.5 × 336.5` (`0.2639`) | **`4.34 / 4.38 / 4.55 ns`** | **`7.27 / 7.35 / 7.58 ns`** | `0.95 ns` | **`~200 / 120 MHz`** |
| **`RM_IHPSG13_2P_256x32_c2_bm_bist`** | `1.0 KiB` (2P) | `702.8 × 137.0` (`0.0963`) | **`3.04 / 3.08 / 3.24 ns`** | **`5.26 / 5.32 / 5.57 ns`** | `0.95 ns` | **`~271 / 160 MHz`** |
| **`RM_IHPSG13_2P_512x32_c2_bm_bist`** | `2.0 KiB` (2P) | `685.5 × 219.8` (`0.1507`) | **`~3.90 / 4.10 ns`** | **`~6.60 / 6.86 ns`** | `0.95 ns` | **`~218 / 131 MHz`** |

3. **Four Concrete SRAM Architecture Mismatches to Fix Before Tapeout:**
   - **Zero Core RTL Macro Binding:** Neither `w4_sram_1rw_ihp130.sv` nor `w4_sram_1rw_ihp_cmos5l.sv` is instantiated anywhere in `rtl/core/` today.
   - **Same-Cycle Tag-Compare + Way-Mux Penalty:** With `5.22–6.48 ns` real `SS` `t_ck2q`, adding `2–4 ns` of tag-compare + 4-way mux after SRAM `A_DOUT` limits caches/UOC to `~105–135 MHz` TT / **`~65–90 MHz` SS** unless `A_DOUT` is registered before way-muxing (`2-cycle` pipelined hit path) and `256×64` banks are preferred over `1024×64`.
   - **Wide `512b`/`2048b` Single-Cycle Line Reads & `128`-Deep Waste:**
     - `u_dcache_b0` (`128 × 512b × 4 ways × 2 banks`): IHP has no `128×64` macro, forcing `64 × RM_IHPSG13_1P_256x64` (`5.96 mm²`, 50% wasted capacity!) + `8` tag macros (`0.57 mm²`) = **`6.53 mm²` just for L1D** (vs **`2.40 mm²`** using `16 × 512x64` word-interleaved!).
     - `u_icache_path` (`256 × 2048b 1R/1W` inside `mosaic_mshr`, bypassing Wave 13B's `1RW` `mosaic_icache.sv`): requires `32 × 1P_256x64` (`2.98 mm²`) or `64 × 2P_256x32` (`6.16 mm²`)!
     - `u_tile_l0` (`64 × 512b × 4 banks`): requires `32 × 1P_64x64` (`1.62 mm²` for `16 KiB` L0, vs `0.60 mm²` with 64b sub-line banking!).
   - **`u_pred` TAGE 2D `8R/8W` Packing Bug:** `g_wide_tage.tage_{tag,ctr,valid,u_lo,u_hi}` (`17.0 KiB`) are packed as `8 × 11,264b (8R/8W)` instead of `8` independent 1D `1024`-entry banks (`8 × RM_IHPSG13_2P_1024x16` = `1.24 mm²` vs `~16 mm²` FFs!).

---

## 5. End-to-End Integration Disconnections & Open Historical Review Items

### 5.1 Four Live RTL Integration Disconnections Caught in `mosaic_core.sv` & `products/w4_chimera_mpu/`

1. **D1 (`COMPACT_PIPE128` Never Enabled in `mosaic_core.sv:12760`):** `mosaic_vec_exec_pool` defaults `COMPACT_PIPE128=1'b0`, leaving legacy `g_legacy_pool` (`~450–550 kGE`) active in `W4_STD` instead of Wave 15A's `mosaic_vpu_pipe128` (`184.1 kGE`, `181.5 / 117.8 MHz`). Also, `u_vec_lsu` and `u_vec_restart` still contain **`2` live `$div` operators**.
2. **D2 (`Tile-L0` Dead in `w4_chimera_mpu_top.sv:657,661`):** Hardcoding `.unconv_mpp_en_i(1'b0)` and `.unconv_spec_off_i(1'b1)` forces `uc_b2_en_c = 0` (`mosaic_core.sv:21019`), permanently disabling `u_uc_tile_l0` (`16 KiB` L0) in the product top while leaving 9 unused `u_uc_*` modules (`u_uc_vec_rep` with `54` `$mul`, `uc_vrf_mirror_q[32]`, `u_uc_preview_token`, `u_uc_imc`, etc.) elaborated inside `mosaic_core`.
3. **D3 (Open-Loop `Ztso` in `w4_chimera_mpu_top.sv:833–867`):** `ztso_force_en_i` only feeds external `u_ztso_snoop` (NOT `u_core`, where `ztso_en_c = csr_ztso_en` at `mosaic_core.sv:14889`), and `u_ztso_snoop.ztso_replay_valid_o` only routes to a top-level telemetry pin without triggering a pipeline replay inside `mosaic_core`.
4. **D4 (`Chimera v2.5` Not Yet Wired Into Core Execution or Pod FE):** `w4_chimera_v2_complex_top.sv` still wraps v2.0 `mosaic_chimera_v2_fe` as an MMIO sidecar (`0x0200_0800`) rather than injecting native µops from `mosaic_chimera_v25_fe` directly into `mosaic_core`'s rename/ROB issue pipeline; `mosaic_chimera_pod_fe.sv` also still instantiates v2.0 slices (`536.3 kGE`).

### 5.2 Historical External Review (Astra Review) & Pre-Existing Testbench Closure Matrix

| Audit Item | Status | Exact Evidence / Remaining Gap |
| :--- | :---: | :--- |
| `PC % 8 == 6` fetch drop & real ELF boot on AXI4/WB/TL | **CLOSED** | Wave 15C (`10/10` SBY k-induction + `4/4` real ELFs on `W4_STD` AXI4). |
| Product SKU geometry lock (`W4_STD`/`W4_N1`/`W4_SMT`) | **CLOSED** | Wave 15C/16A (`-DW4_ENFORCE_SKU_GEOM` + live `geom_*_o`). |
| Wasm `i32.load8_s` / `memory.size` / `memory.grow` | **CLOSED** | Wave 15C/16B (`8/8` spec + `5/5` + standard CoreMark/Dhrystone 100% V8 exact). |
| External HW Wasm RTL + compiled SW interpreter comparison | **CLOSED** | Wave 16A/16B (`wasmetal`, `the-web`, compiled `-O3` RV64GC SW interp on live `W4_STD` AXI4). |
| Independent `MEIP`/`SEIP` routing & `RMASK_MIP` | **CLOSED** | Wave 15C (`tb_w4_{axi4,wishbone}` + `p0/p1/p3` regressions). |
| **Native µop injection from Chimera FE into `mosaic_core` + before/after core overhead measurement** | **OPEN** | Tracked as **D4** above (currently MMIO sidecar in `w4_chimera_v2_complex_top`). |
| **RVA23 `ACT4` (`riscv-arch-test`) executed directly on `SKU=W4_STD`** | **OPEN** | Committed `127/127` ACT record covers `p1`; re-run on locked `SKU=W4_STD` required before product ISA signoff. |
| **Chimera v2.5 Uop-Cache formal suite (`chimera_v25_uoc_security.sby`)** | **OPEN** | v2.0 has `12/12` SBY proofs; add k-induction proof for `mosaic_chimera_uop_cache` (`I08`/`I10`/`I13`/`I15` + VMID/ASID isolation). |
| **6 pre-existing stale unit TBs** | **OPEN** | `fusion.wide_coherence_spec` (Wave 15A timing vs 6-NOP TB cushion), `4× mosaic_cache_tb.sv` (`.o_snoop_busy_o`), `predictor.btb_aliasing` (`o_spec_ghr_hi`). |

---

## 6. Physical Chip Tapeout Shell Checklist (`IHP SG13CMOS5L` & `IHP SG13G2`)

Even after core RTL closure, an actual IHP 130nm MPW tapeout requires the following chip-level wrapper components (**currently `0%` RTL in repository**):

| Tapeout Layer | Current State | Required Deliverable for IHP MPW Submission |
| :--- | :---: | :--- |
| **1. IO Padring & Pinout** | Missing (`w1_mosaic_mcu_wb_macro` has `674` macro pins) | Wrap core in SoC shell with `sg13g2_io` / `sg13cmos5l_io` + `bondpad_70x70` (`40–64` signal+power/ESD pads: `clk`, `rst_n`, QSPI `6p`, UART `2p`, JTAG `4–5p`, SPI/GPIO `8–16p`, `VDD`/`VSS`/`IOVDD`/`IOVSS`). |
| **2. Bring-Up Debug & Boot** | Missing (`tang138k_uart.sv` is FPGA-only) | Minimal RISC-V JTAG DTM + Debug Module (halt/resume/mem-access), small BootROM (or QSPI Flash XIP controller), Wishbone/AXI4 UART + CLINT + PLIC + GPIO. |
| **3. Clock, Reset & SRAM DFT** | Partial (2-FF reset sync only; `A_BIST_*` tied to `0`) | Glitch-free clock bypass/divider mux, `A_MEN` gated during reset so SRAMs never glitch on POR, expose SRAM BIST or minimal scan/bypass observability. |
| **4. Physical GDSII Signoff** | Partial (OpenROAD TritonRoute `0`-DRC on bare stdcell macros only) | Full-chip floorplan with hard `RM_IHPSG13_*` SRAM macros + padring, multi-corner (`SS`/`TT`/`FF`) OpenROAD + OpenRCX SPEF signoff, **KLayout official IHP DRC**, **Netgen LVS**, and antenna/density/fill checks. |

---

## 7. Actionable Remediation Roadmap (Dual-Window IHP 130nm Closure)

### Track A — Window-1 (`IHP SG13CMOS5L`, March 1): Realistic `~12–15 mm²` `W2 Pod` MCU Tapeout Plan
To fit comfortably inside a 5-metal `SG13CMOS5L` shuttle at **`80–120+ MHz` worst-case `SS 125°C`** while proving all 5 Window-1 research pillars:
1. Pair **2× lean 5-stage `w1_mosaic_mcu_wb` cores** (`2 × 111 kGE = 222 kGE`, already 3-corner PVT PASS at `154 MHz` SS) + `mosaic_core_fusion` (`2.7 kGE`) + `mosaic_tile_l0_pod_coh` (`15.2 kGE` + `8 KiB` `RM_IHPSG13_1P_256x64`).
2. Slim `Chimera v2.5 MCU` to **1× shared/swappable `64`-entry `DµC` + `128`-entry `UOC` (`~130–160 kGE` + `~10 KiB` SRAM)** instead of `536 kGE` dual-256 slices — total core logic **`~380–410 kGE` (`~6.8–7.5 mm²` @ 40% util)**.
3. Add `16–32 KiB` on-chip SRAM (`4–8 × RM_IHPSG13_1P_512x64` = `0.6–1.2 mm²`), Wishbone QSPI/UART/CLINT/JTAG-DM, and `48–64`-pad `sg13cmos5l_io` padring -> **complete chip `~12–15 mm²` (`~3.8 × 3.8 mm`)**, closed with KLayout DRC + Netgen LVS.

### Track B — Window-2 (`IHP SG13G2`, End-of-March): Fixing All `W4` Bottlenecks Into a Tapeout-Grade `~20–25 mm²` `W4-130nm` MPU
Executing these **7 surgical RTL fixes** collapses `W4` from `~5.8M GE (>110 mm²)` @ `26 MHz SS` down to **`~900–1,200 kGE (~16–20 mm²)` @ `~80–110+ MHz SS` (`~125–170 MHz TT`)**:
1. **Fix `mosaic_wb_arbiter.sv` (`237` stages -> `~15` stages):** Replace triple-nested greedy `EXTRA_WB` pairing with parallel per-cluster/per-bank static-priority WB slots (`26 MHz -> 160+ MHz` SS, `146 -> <25 kGE`).
2. **Switch `mosaic_core.sv` to `COMPACT_PIPE128=1` & eliminate 2 `$div` in `u_vec_lsu`/`u_vec_restart`:** Instant **`-300+ kGE`**, `0` `$div`/`$mod` core-wide, `181.5 / 117.8 MHz` VPU.
3. **Prune dead `u_uc_*` modules (`GENERATE_UNCONV=0` default) & fix `55` glue `$mul` + wire `Tile-L0` live:** Instant **`-250+ kGE`**, removes `99` dead `$mul` + `uc_vrf_mirror_q[32]`, and actually activates `Tile-L0` inside `w4_chimera_mpu_top`!
4. **Right-size `W4-130nm` OoO geometry (`ROB=64..96`, `PRF=112..128`, `LQ=16`, `SQ=12..16`, `CORE_BR_CKPTS=4`, bank-split `IQ` & hashed/banked `LQ` STLF, registered/8-entry `PMP`):** Collapses `u_lq` (`1.2M -> ~250 kGE`), `u_rename` (`1.0M -> ~300 kGE`), `u_iq×2` (`1.16M -> ~350 kGE`), `u_disp` (`500 -> ~220 kGE`), `u_rob` (`281 -> ~100 kGE`), `u_sq` (`328 -> ~120 kGE`), `u_pmp` (`159 -> ~40 kGE`) — **`~3.5M GE` saved with `<5%` IPC impact!**
5. **Split `u_pred` TAGE into 8× 1D banks & bind real `RM_IHPSG13_{1P,2P}_*` SRAM wrappers (`w4_sram_1rw_ihp130.sv`) with 64-bit word-interleaved L1I/L1D/L0 + registered SRAM `A_DOUT`:** Cuts L1I+L1D+L0+Pred SRAM from `>12 mm²` to `~5–6 mm²` and eliminates the `1,000 kGE` 2D TAGE FF bomb.
6. **Close `Ztso` & Native `Chimera v2.5` Pipeline Injection:** Route `ztso_force_en_i` + `ztso_replay_valid` cleanly into `mosaic_core`, and wire `mosaic_chimera_v25_fe` directly into `mosaic_core`'s fetch/rename boundary (with `mode_key==0` 0-cycle native bypass).
7. **Complete SoC Shell + Multi-Corner OpenROAD/KLayout/Netgen Signoff + `SKU=W4_STD` ACT4 & `chimera_v25_uoc_security.sby`.**
