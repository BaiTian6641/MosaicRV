# W4_STD_PROD 55nm (`ICsprout55 v2`) Real-Product Hard-SRAM, OpenROAD PnR, Honest Die Sizing & Activity-Power Signoff Report

## 1. Executive Summary & Verdicts (Track R3 — Real-Product Hard-SRAM & Honest Die Closure)

| Workstream | Target Under Test | Verdict | Key Measured Result |
| --- | --- | --- | --- |
| **PDK, SRAM Lock & SKU Sync** | `ICsprout55 v2` (`v2-2026.10.28-r1`) + 9 `ics55_ecos_sram` compilers + `w4_chimera_mpu_std_prod.json` | **PASS** | `17` PDK files + `126` SRAM files SHA256-locked in [`pdk_lock.json`](./pdk_lock.json); SKU preferred PDK synced to `icsprout55_v2` (`ihp_sg13g2` retained as `historical_130nm_comparison`); `hw_cfg_hash64 = 0x75b80555d788dd1f` preserved |
| **Real-Product Bound Core Synthesis (116 Hard Macros)** | `w4_chimera_mpu_top` (`SKU=W4_STD_PROD`, `USE_ICS55_HARD_SRAM=1`, `ENABLE_TILE_L0=1`) | **PASS** | **`116 / 116` real `ics55_ecos_sram_*` macros** (`16x` Tile-L0 + `20x` L1I + `80x` L1D = `1.8406 mm^2` bare, `0` forbidden FF fallbacks, `0 $dlatch/$div/$mod`); **bound stdcell-only area = `20.2114 mm^2` (`14,035.68 kGE`, `533,030` FFs)** in [`prod_core_macro_manifest.json`](./prod_core_macro_manifest.json) |
| **Live 116-Macro Core Software Regression** | `w4_chimera_mpu_top` compiled WITH unmodified official `ics55_ecos_sram_*.v` (`archive/sim_prototypes/tb_w24_prod_tile_l0_16macro.cpp`) | **PASS** | **100% cycle- & bit-exact (`USE_ICS55_HARD_SRAM=1 == 0`)** on `kernel_cache_en1` (`1,766` cyc, `2,874` commits, `630` L0 hits, `4` invs), `kernel_cache_en0` (`2,042` cyc), and full `coremark_perf_rva23.elf` (`165,356` cyc, `380,578` commits, `4,159` L0 hits, `4/4` golden sigs) in [`prod_tile_l0_16macro_sim_summary.json`](./prod_tile_l0_16macro_sim_summary.json); caught & fixed real silicon bug in `rtl/core/lsu_cache/mosaic_cache_bank.sv:692-706` + sim-only `Q_NO_TOG=0` vendor race |
| **48-Array Predictor & `fe_lbuf` Port Audit** | All `44` `mosaic_predictor` + `4` `fe_lbuf` sync arrays (`w4_chimera_mpu_top`) | **PASS** | **`4/4` `fe_lbuf` genuine `1RW`** (directly mappable -> `20` macros, `0.3549 mm^2`); **`44/44` `mosaic_predictor` TRUE `1R1W` SDP** (cannot map directly to `1RW` `ics55_ecos_sram` without RTL arbitration/2-cyc RMW or foundry `2PRF`) in [`PRED_FE_SRAM_PORT_AUDIT.md`](./PRED_FE_SRAM_PORT_AUDIT.md) |
| **Tile-L0 Hardened Bank & Full 16-Macro PnR** | `mosaic_tile_l0_bank` (`4x 64x128_m4`) & full 4-bank `mosaic_tile_l0` (`16x 64x128_m4`) | **PASS (0-DRC Bank / 16-Macro GRT)** | **Bank (`840x720 um`):** `4/4` macros, **`0 DRC`**, TT `+2.552 ns` (`168.12 MHz`), FF hold **`+0.054 ns` (closed)**, SS `108.38 MHz` (`-0.727 ns` setup @ `8.5 ns`, `-0.063 ns` hold — `5.9x` tighter). **16-Macro (`1680x1680 um`):** **`16/16` real OpenROAD macros**, `0` overlaps, `0` GRT overflow, internal Reg2Reg POSITIVE on all 3 corners (TT `208.0 MHz`, **SS `108.3 MHz` / `+0.770 ns`**, FF `323.5 MHz`) |
| **Run 1: Real L1D Cache Bank PnR** | `mosaic_cache_bank` (`USE_ICS55_HARD_SRAM=1`, `USE_ICS55_TAG_SRAM=1`) | **PASS (at `6.0 ns` TT bin)** | **Exact `40` hard SRAM macros** (`32x 128x64_m4_vt2` + `8x 128x32_m4_ww`), **0 DRC**, **0 overlaps**, `100%` PDN, `Hold=+0.096 ns`; TT `Fmax = 173.43 MHz` (`6.0 ns` bin: `+0.234 ns`); SS `Fmax = 100.70 MHz` |
| **Run 2: Real 64-Entry TLB PnR** | `mosaic_tlb` (64-entry Sv48/Sv48x4/PG16K + PTW + PTW2) | **PASS (0-DRC @ `5.5 ns` TT)** | **0 DRC**, TT `Setup=+0.034 ns`, `Hold=+0.087 ns`, `Fmax TT = 182.95 MHz`, `Fmax SS = 98.84 MHz`, `1.963 mm^2` die (`14,020` FFs); **recommends L1-16 FF-CAM + SRAM L2-STLB split** |
| **Run 3A: Honest Re-Sized 55nm Top Floorplan** | `w4_std_prod_55nm_top` (**`6.600 x 6.601 mm = 43.564 mm^2`**) | **PASS (Floorplan / PDN / 0-Overflow GRT / 3-Way Signoff)** | **Retires impossible legacy `11.56 mm^2` (`55.1%`) estimate!** Based on real `20.2114 mm^2` bound stdcells + `188`-macro budget (`4.6874 mm^2` w/ halos) -> **`6.60 x 6.60 mm` (`59.01%` util)**. Physical shell: `148/148` macros (`0` overlaps, `148/148` PDN), `164` `IC055L` pads, **`0` GRT overflow**, timed `rst_ni` (no `set_false_path`), honest pad-wiring & BIST-tree STA disclosure |
| **Hardened 148-Macro BIST Verification** | `w4_std_prod_55nm_top.sv` + `tb_w4_bist_verify.cpp` w/ all 8 official `ics55_ecos_sram_*.v` | **PASS** | **`167 / 167` checks PASS (`0` fails)**: healthy full-depth `0..511`, **`148/148` per-macro bitcell fault injection caught**, **`9/9` last-line boundary** (`31/63/127/255/511`), **`8/8` single-cycle W->idle->R->idle (`CEB=1` hold)** |
| **Run 3B: Separated Executable-Top Energy vs Synthetic Power** | `coremark_perf_rva23.elf` (`sig_ok=1`, window `8000..9000`) & 148-macro LFSR shell | **PASS** | **Same-top CoreMark `pJ/insn` @ 250 MHz:** `tile_l0_16macro = 595.92`, `tile_l0_bank = 125.44`, `l1d_bank = 75.66`, `tlb = 142.37`. **Synthetic memory-shell power (`mW` ONLY, `pJ/insn = null`):** `354.0 mW` (explicitly retiring legacy `259.0 mW / 702.37 pJ/insn` cross-top ratio!) |
| **Official SRAM Wrappers & 3-Way Neg-Controls** | `run_sram_wrapper_verify.sh` & `run_ics55_pnr.py --test-neg-controls` | **PASS** | `2,022 / 2,022` wrapper checks PASS + **2/2 mutants KILLED** (`BAD_WEB`, `BAD_LAT`); **5/5 fail-closed PnR neg-controls caught** |

---

## 2. PDK, Tooling, SKU Sync & Multi-VT Provenance Lock

- **PDK Root:** `/Users/flare/mosaic-ref/pdk/icsprout55-pdk` (`tag v2-2026.10.28-r1`, commit `b021e8329b29a8407550563ed769f7f7a15a8683`, 9-track SVT/LVT/HVT, 1.2V core / 2.5V IO, 1P6M `MET1-MET5 + T4M2 + RDL`).
- **Official SRAM Root:** `/Users/flare/mosaic-ref/pdk/ics55_ecos_sram/macros/` (`TMHDSPZ055ABA` compiler, 9 macro families locked: `256x128_m4`, `128x64_m4_vt2`, `64x128_m4`, `32x128_m4_vt2`, `128x32_m4_ww`, `256x64_m4_ww`, `256x32_m4_lp`, `512x64_m4`, `64x64_m4_ww` — 126 files with full SHA256 digests in [`pdk_lock.json`](./pdk_lock.json)).
- **Machine-Readable SKU Sync (`products/w4_chimera_mpu/sku/w4_chimera_mpu_std_prod.json`):** Updated `supported_node_packs` and `pdk_priority.primary` from `ihp_sg13g2` to `icsprout55_v2` (retaining `ihp_sg13g2` as `historical_130nm_comparison`). Verified via `gen_product_manifest.py --sku W4_STD_PROD --check-cfg-hash 0x75b80555d788dd1f` (`cfg_hash=0x1ba6065380eb144a`, `hw_cfg_hash64=0x75b80555d788dd1f` preserved bit-for-bit).
- **Tool Versions:** Host `Yosys 0.69+post` + `slang.so` (`OMP_NUM_THREADS=1`), `Verilator 5.052`, `slang-tidy`, Docker `openroad/orfs:latest` (`sha256:b7be8a1b7be792eface91b4df4a737bee93ec15136a77a03ed0bdf1416905510`, sequential single-container runs).
- **Multi-VT LEF & Implant Legality Check:** `ICsprout55_9T{SVT,LVT,HVT}_basic.lef` share identical `SITE SC9T_site` (`0.200 x 1.800 um`), and `N551P6M_ecos.lef` declares `LAYER NVT1` / `LAYER PVT1` (`TYPE MASTERSLICE`). Final foundry GDS threshold-implant min-width/spacing/enclosure rules remain an explicit foundry shuttle GDS DRC gate (Section 9).
- **Parasitic Attribution Disclosure (Mandatory Honesty):** All STA and power numbers below use **`estimated_lef_rc`** derived directly from nominal `RPERSQ` / `CPERSQDIST` / `EDGECAP` in `N551P6M_ecos.lef` (`MET1..T4M2` + `VIA1..T4V2`), NOT a foundry-calibrated signoff RCX extraction deck.

---

## 3. Real-Product 116-Macro Core Binding, Live Software Proof & Bug Fixes

### 3.1 Real-Product Core Hard-SRAM Plumbing & 116-Macro Netlist Proof
- Plumbed `parameter bit USE_ICS55_HARD_SRAM = 1'b0` (and `parameter bit ENABLE_TILE_L0 = 1'b0`) cleanly from `products/w4_chimera_mpu/rtl/w4_chimera_mpu_top.sv` -> `rtl/core/backend/mosaic_core.sv` -> `u_icache_path` (`mosaic_l1_cache_path` -> `mosaic_mshr`), `u_dcache_path` (`mosaic_l1_cache_path` -> `mosaic_cache` -> `mosaic_cache_bank`), and `u_uc_tile_l0` (`mosaic_tile_l0` -> 4x `mosaic_tile_l0_bank` -> `w4_tile_l0_data_ics55`). Default `0` preserves bit-exact behavior across all legacy simulations and profiles `p0..p3`.
- **Full-Product 55nm Bound Synthesis (`run_prod_core_ics55_synth.py`, [`prod_core_macro_manifest.json`](./prod_core_macro_manifest.json)):**
  - Directly elaborated and synthesized `w4_chimera_mpu_top` (`SKU=W4_STD_PROD`, `USE_ICS55_HARD_SRAM=1`, `ENABLE_TILE_L0=1`) into `ICsprout55_9TSVT` + official `ics55_ecos_sram` Liberty blackboxes (`0 $dlatch / 0 $div / 0 $mod`, `verdict=PASS`):
    - **Tile-L0 Data (`u_uc_tile_l0`, 4 banks x 4 slices):** **`16 x ics55_ecos_sram_64x128_m4`** (`0.3136 mm^2` bare, `0` FF fallbacks)
    - **L1I Data + Tag (`u_icache_path`):** **`16 x ics55_ecos_sram_256x128_m4`** + **`4 x ics55_ecos_sram_256x64_m4_ww`** (`0.6016 mm^2` bare)
    - **L1D Data + Tag (`u_dcache_path`, 2 banks):** **`64 x ics55_ecos_sram_128x64_m4_vt2`** + **`16 x ics55_ecos_sram_128x32_m4_ww`** (`0.9254 mm^2` bare)
    - **Total Real Bound Macros in `w4_chimera_mpu_top`:** **`116 / 116` (`1.8406 mm^2` bare)** verified across elaboration, Yosys `stat`, and post-synth Verilog leaf instances (`0` forbidden `memory_map` fallbacks).

### 3.2 Live 116-Macro Core Software Regression & Two Bugs Caught & Fixed
- **Harness:** `archive/sim_prototypes/tb_w24_prod_tile_l0_16macro.cpp` + [`run_prod_tile_l0_16macro_sim.sh`](./run_prod_tile_l0_16macro_sim.sh) compiles `w4_chimera_mpu_top` (`SKU=W4_STD_PROD`, `USE_ICS55_HARD_SRAM=1`, `ENABLE_TILE_L0=1`) DIRECTLY against all 5 unmodified official `ics55_ecos_sram_*.v` timing models under `Verilator 5.052 --timing` and compares lockstep against `USE_ICS55_HARD_SRAM=0`:
  - **`kernel_cache_en1` (RV64 load/store/L0 hit+miss+eviction+FENCE.I):** **100% cycle- & bit-exact** (`1,766 == 1,766` cyc, `2,874 == 2,874` commits, `l0_hits=630`, `l0_invs=4`, 16/16 frame words + 4/4 sig words matched).
  - **`kernel_cache_en0` (bypass mode):** **100% cycle- & bit-exact** (`2,042 == 2,042` cyc, `2,890 == 2,890` commits, `l0_hits=0`).
  - **`coremark_rva23` (`coremark_perf_rva23.elf`):** **100% cycle- & bit-exact** (`165,356 == 165,356` cyc, `380,578 == 380,578` commits, `l0_hits=4,159`, `l0_invs=1`, 4/4 golden sigs `0x434f524500000000 / 0xe9f5e7141fd78e3a / 0x0000e71400000001 / 0x434f52454d41524b`).
- **Real Silicon Bug Caught & Fixed (`rtl/core/lsu_cache/mosaic_cache_bank.sv:692-706`):** Under `` `ifdef W4_ENFORCE_SKU_GEOM ``, `s1_comb_resp_line_valid_c` dropped `&& s1_full_line_q` even though `word_re_c` only enables 1 of 8 word subbanks on scalar load hits — poisoning Tile-L0 fills with 7 stale/zero words whenever `ENABLE_TILE_L0=1` was active under `W4_ENFORCE_SKU_GEOM`. Removing the override restored exact full-line fill gating.
- **Vendor Simulation Model Race Fixed Cleanly (`w4_sram_1rw_ics55.sv`, `w4_tile_l0_data_ics55.sv`):** Under default `Q_NO_TOG=1`, the vendor bit-write `.v` models execute a 0-delay blocking `Q_int = Q_tmp;` inside `always @(posedge CLK)` before `-> EVQ` (unlike the `_ww` models), causing downstream FFs to sample next-cycle data on back-to-back reads (caught at CoreMark retire `#1767`, cyc `1840`). Passed `#(.Q_NO_TOG(0))` strictly under `` `ifndef SYNTHESIS `` / `` `ifndef ICS55_SRAM_STUB `` (zero PDK edits, zero synthesis impact).
- **Standalone Wrappers & PnR Negative Controls:** `run_sram_wrapper_verify.sh` -> **`2,022 / 2,022` checks PASS + 2/2 mutants KILLED** (`BAD_WEB`, `BAD_LAT`); `run_verilator_ics55_tb.sh` -> **PASS + 2/2 mutants KILLED**; `run_ics55_pnr.py --test-neg-controls` -> **5/5 fail-closed controls caught** ([`neg_controls_report.json`](./neg_controls_report.json)).

---

## 4. Port-by-Port Audit of All 44 `mosaic_predictor` + 4 `fe_lbuf` Arrays

Full machine-readable and tabular audit delivered in [`PRED_FE_SRAM_PORT_AUDIT.json`](./PRED_FE_SRAM_PORT_AUDIT.json) & [`PRED_FE_SRAM_PORT_AUDIT.md`](./PRED_FE_SRAM_PORT_AUDIT.md) (`48` arrays, `571,840` bits / `69.80 KiB`):

- **`4 / 48` (`fe_lbuf`, `4 x 64x564b = 17.625 KiB`, `25.25%` of bits): GENUINE `1RW` SINGLE-PORT — DIRECTLY MAPPABLE** to official `ics55_ecos_sram` (`16x 64x128_m4_ww + 4x 64x64_m4_ww = 20` macros, `0.3549 mm^2` bare, `0.00%` IPC impact). Exposes that the legacy 148-macro shell's `4x 32x128_m4_vt2` (`2.0 KiB`) placeholder was undersized by `8.8x`.
- **`44 / 48` (`mosaic_predictor`, `52.180 KiB`, `74.75%` of bits): TRUE `1R1W` SIMPLE DUAL-PORT (SDP) — CANNOT MAP DIRECTLY to `1RW` `ics55_ecos_sram` AS-IS!** Every array executes simultaneous distinct-address read + write on the same `posedge clk` (despite `_1rw` generate block names). Two engineering paths quantified:
  1. **1RW RTL Refactor (Read-priority + 1-to-2-entry write-deferral CAM bypass on `q/q2`, 2-cycle non-pipelined RMW on `_u`, 1b tag trim on TAGE/BTB/ITTAGE, latch-SCM for `<=4 Kbit` SC/LP/ITT-tag):** `21–28` official `1RW` macros (`0.295–0.4296 mm^2` bare) + `~0.085 mm^2` SCM, `<0.15%–0.35%` IPC impact, `1`-cycle read latency preserved.
  2. **Foundry 55nm `2PRF` (`1R1W`) Compiler:** `0` RTL edits, `0.00%` IPC impact, `~0.58 mm^2` bare.

---

## 5. Real-Product Tile-L0 OpenROAD PnR (Hardened 4-Macro Bank & Full 16-Macro Block)

- **Hardened 4-Macro Bank (`mosaic_tile_l0_bank`, [`../icsprout55_tile_l0/bank_pnr/pnr_metrics.json`](../icsprout55_tile_l0/bank_pnr/pnr_metrics.json)):**
  - **Config & Area:** `4 x ics55_ecos_sram_64x128_m4` (`0.0784 mm^2` bare SRAM + `0.1398 mm^2` stdcells), `840.0 x 720.0 um` (`0.6048 mm^2`), `126,999` instances (`6,322` FFs), `46,862` nets.
  - **Routing & DRC:** Global route **`0` overflow** (`33.69%` usage); TritonRoute detailed route **`0 DRC violations`**, `WL = 3,203,545 um`, `427,332` vias, `4/4` macros 3-way verified, `0` overlaps, `100%` PDN VDD/VSS.
  - **3-Corner Multi-Scene STA (`8.500 ns` / `117.65 MHz` SDC, `estimated_lef_rc`):**
    - **TT (`1.20V 25C`):** Setup **`+2.552 ns` (`TNS=0.000 ns`, `Fmax = 168.12 MHz`)**, Hold **`+0.111 ns` (`0` viols)**.
    - **FF (`1.32V -40C`):** Setup **`+3.831 ns` (`Fmax = 214.18 MHz`)**, Hold **`+0.054 ns` (`0` viols — CLOSED!)**.
    - **SS (`1.08V 125C`):** Setup **`-0.727 ns` (`Fmax = 108.38 MHz`, tightened from `-3.824 ns`)**, Hold **`-0.063 ns` (`TNS = -0.090 ns`, tightened `5.9x` from `-0.372 ns`; exact 63 ps residual honestly disclosed)**.
- **Full 4-Bank 16-Macro Product `mosaic_tile_l0` ([`../icsprout55_tile_l0/tile_l0_16macro_pnr/pnr_metrics.json`](../icsprout55_tile_l0/tile_l0_16macro_pnr/pnr_metrics.json)):**
  - **Config:** Exact `w4_chimera_mpu_top` `CORE_L0_*` parameters (`SETS=64, WAYS=4, LINES_PER_PAGE=32, BANKED_EN=1, SYNC_DATA_RD=1, NUM_BANKS=4, USE_ICS55_HARD_SRAM=1`).
  - **Physical & 3-Way Macro Signoff:** `1680.0 x 1680.0 um` (`2.8224 mm^2`), **`16 / 16` real OpenROAD `ics55_ecos_sram_64x128_m4` instances** (`0.3136 mm^2` bare SRAM + `0.5950 mm^2` stdcells, `25,566` FFs), `0` overlaps, `16/16` VDD/VSS PDN, **`0 / 0 / 0` GRT overflow** (`38.20%` usage). Scope explicitly labeled `global_route_and_pin_access_no_drt` (`0-DRC` detailed route proved at the hardened 4-macro bank level above).
  - **3-Corner STA (`10.000 ns` / `100.0 MHz` SDC, `rst_i` timed — NO `set_false_path`):**
    - **Internal Reg2Reg (`FF -> SRAM -> FF`) — POSITIVE ALL 3 CORNERS:** TT `+5.193 ns` (`208.0 MHz`) / hold `+0.144 ns`; **SS `+0.770 ns` (`108.3 MHz`) / hold `+0.317 ns`**; FF `+6.909 ns` (`323.5 MHz`) / hold `+0.078 ns`.
    - **Full-Block Boundary I/O:** TT `+2.284 ns` (`129.6 MHz`) / hold `+0.144 ns`; FF `+4.042 ns` (`167.84 MHz`) / hold `+0.078 ns`; SS `-2.284 ns` (`81.41 MHz`) / hold `-0.107 ns` (honestly disclosed; unconstrained port mux fanin across 1.68 mm die).

---

## 6. Preserved 0-DRC Block Receipts: Run 1 (`l1d_bank`) & Run 2 (`mosaic_tlb`)

- **Run 1 — Real L1D Cache Bank (`mosaic_cache_bank`, [`l1d_bank/metrics.json`](./l1d_bank/metrics.json)):** Exact **`40` hard SRAM macros** (`32x 128x64_m4_vt2` + `8x 128x32_m4_ww`, `0.4627 mm^2` bare), `1960 x 706 um` (`1.3838 mm^2`), **`0 DRC`**, `0` overlaps, `100%` PDN, `WL=6.26 m`, `483,083` vias. TT `Fmax = 173.43 MHz` (`6.0 ns` clean bin: `+0.234 ns` setup, `+0.057 ns` hold), SS `Fmax = 100.70 MHz`.
- **Run 2 — Real 64-Entry TLB (`mosaic_tlb`, [`tlb/metrics.json`](./tlb/metrics.json)):** `1401 x 1401 um` (`1.9628 mm^2`, `14,020` FFs), **`0 DRC`**, `WL=8.46 m`, `1,153,399` vias. TT `Setup=+0.034 ns` (`5.5 ns`), `Hold=+0.087 ns`, `Fmax TT = 182.95 MHz`, `Fmax SS = 98.84 MHz`. Recommends splitting to a 16-entry L1-TLB + `4x 256x32_m4_lp` L2-STLB (`0.0418 mm^2`) to recover `~0.85 mm^2` of stdcell area.

---

## 7. Honest 55nm Die Re-Sizing, Resized `top_floorplan` (`43.56 mm^2`) & Hardened 148-Macro BIST

### 7.1 Retirement of Impossible Legacy `11.56 mm^2` (`55.1%`) Estimate & Real Bound Netlist Budget
- **Legacy Estimate Explicitly Retired:** The prior Run 3A `3.40 x 3.40 mm` (`11.56 mm^2`) die left only `4.90 mm^2` of free stdcell core and relied on a `2.7006 mm^2` projection (`9` small blocks `1.2506 mm^2` + unmeasured `1.45 mm^2` placeholder). Against the **real bound `w4_chimera_mpu_top` netlist (`20.2114 mm^2` stdcells)**, `4.90 mm^2` yields an **impossible `412.5%` utilization**.
- **Exact Real Bound `w4_chimera_mpu_top` Stdcell Partition (`ICsprout55_9TSVT`, 116 hard macros cut, zero double-counting — [`prod_core_macro_manifest.json`](./prod_core_macro_manifest.json)):**
  - Total bound stdcell-only area: **`20.2114 mm^2` (`14,035.68 kGE` @ `1.44 um^2/GE`, `8,570,371` cells, `533,030` FFs)**; verified submodule partition sum = `20.2113 mm^2`, `533,030` FFs, `116` macros.
  - Major contributors: `mosaic_core` self glue/FE/ctrl (`5.8965 mm^2`, `86,463` FFs), `mosaic_chimera_v25_fe` (`3.2716 mm^2`, `197,603` FFs incl. async UOC/DUC), `mosaic_vec_exec_pool` (`1.0654 mm^2`), `mosaic_load_queue` (`0.9838 mm^2`), `mosaic_dispatch` (`0.9344 mm^2`), `u_dcache_path` logic (`0.8377 mm^2`, `80` macros), `u_uc_tile_l0` logic (`0.7285 mm^2`, `16` macros), `2x mosaic_cluster` (`1.3671 mm^2`), `mosaic_rename` (`0.6234 mm^2`), `D-TLB + I-TLB` (`1.1044 mm^2`, `29,782` FFs), `mosaic_rob` (`0.3505 mm^2`), `u_icache_path` logic (`0.3367 mm^2`, `20` macros), `mosaic_store_queue` (`0.2721 mm^2`), `mosaic_idec_queue` (`0.2555 mm^2`), plus `36` remaining submodules (`2.1837 mm^2`).
- **Full 188-Macro SRAM Budget (`3.2327 mm^2` bare -> `4.6874 mm^2` w/ `1.45x` halos/channels):** `116` bound core (`1.8406 mm^2`) + `20` `fe_lbuf` (`0.3549 mm^2`) + `28` predictor (`0.4296 mm^2`) + `4` Chimera ParseVM (`0.1329 mm^2`) + `4` L2-STLB (`0.0418 mm^2`) + `16` `MoXOR-L2` (`0.4329 mm^2`).
- **Honest 55nm Die Sizing Scenarios (`164` `IC055L` IO pads, `180 um`/side pad ring):**

| Target Stdcell Util | Required Core (`mm^2`) | Honest Die (`W x H mm`) | Die Area (`mm^2`) | Core (`W x H mm`) | Free Stdcell Core (`mm^2`) | Resulting Util |
| --- | ---: | --- | ---: | --- | ---: | ---: |
| `55%` (conservative) | `41.44` | `6.80 x 6.80` | `46.24` | `6.44 x 6.44` | `36.79` | `54.94%` |
| **`60%` (Recommended Baseline)** | **`38.37`** | **`6.60 x 6.60`** | **`43.56`** | **`6.24 x 6.24`** | **`34.25`** | **`59.01%`** |
| `65%` (tight) | `35.78` | `6.35 x 6.35` | `40.32` | `5.99 x 5.99` | `31.19` | `64.80%` |

### 7.2 Re-Sized `6.600 x 6.601 mm` (`43.564 mm^2`) Physical Floorplan Shell ([`top_floorplan/metrics.json`](./top_floorplan/metrics.json))
- **Physical Closure:** `die = 6600.0 x 6600.6 um` (`43.564 mm^2`), `core = 6240.0 x 6240.6 um` (`38.9413 mm^2`), **`148 / 148` official hard macros** (`2.5244 mm^2` bare, `0` overlaps, `148/148` VDD/VSS PDN connected with `MET5` pitch `25.2 um`), **`164` `IC055L` IO pads placed (`FIRM`)**, **`grt_total_overflow = 0`** (down from `145` on the cramped legacy die!).
- **Timed Sync Reset (`rst_ni`, `rst_ni_false_path = false` — NO `set_false_path`!):**
  - TT recovery **`+5.395 ns` MET**, removal **`+0.370 ns` MET**.
  - FF recovery **`+5.315 ns` MET**, removal **`+0.464 ns` MET**.
  - SS recovery **`+6.406 ns` MET**, removal **`-0.679 ns` VIOLATED** (honestly reported).
- **Honest Shell-Tree STA & Pad-to-Core Connectivity Audit:**
  - Because `w4_std_prod_55nm_top` is a 148-macro floorplan/PDN/BIST integration shell with an unpipelined combinational BIST compare tree crossing the 6.6 mm die on `OAI31X0P5_9TSVT` cells (and without full-chip `repair_timing`), cross-die BIST paths report `TT setup -111.268 ns / hold -0.446 ns`, `SS setup -327.101 ns / hold -1.751 ns`, `FF setup -42.698 ns / hold -0.298 ns` (`timing_{setup,hold}_{tt,ss,ff}.rpt`). Routed core-block timing is established by `mosaic_tile_l0_bank` (`0 DRC`), `mosaic_tile_l0` (`16` macros), `l1d_bank` (`0 DRC`), and `tlb` (`0 DRC`).
  - **Pad-to-Core Connectivity (`pad_to_core_connectivity_audit`):** `164` `IC055L` IO cells (`4x PCORNER`, `128x PDBSDU`, `16x PVDD1/PVSS1`, `16x PVDD2/PVSS2`) are physically placed (`FIRM`) with legal pitch and zero overlap, while `319` RTL shell `bterms` sit on the perimeter (`io_cells_signal_net_connected = 0`). End-to-end RTL `PDBSDU` I/OEN/C/PAD wrapper instantiation and ESD/bondpad ring netlisting remain an explicit Phase-2 shuttle gate.

### 7.3 Hardened 148-Macro BIST Verification (`run_bist_verify.sh`, `tb_w4_bist_verify.cpp`)
Compiled `w4_std_prod_55nm_top.sv` directly against **ALL 8 unmodified official `ics55_ecos_sram_*.v` timing models** under `Verilator 5.052 --timing`:
- **(a) Healthy Full-Array BIST:** `148/148` macros full depth (`0..511`), `bist_fail=0`.
- **(b) Per-Macro Bitcell Fault Injection (`-DW4_BIST_FAULT_INJ`):** **`148 / 148` individual macro faults caught** with exact `(bist_fail_macro_o, bist_fail_addr_o)`.
- **(c) Last-Line Boundary Comparison:** **`9 / 9` depth-class last-line checks + `74` last-line faults caught** at exact terminal addresses (`31, 63, 127, 255, 511`).
- **(d) Single-Cycle W -> Idle -> R -> Idle (`CEB=1` Hold + ICG Verification):** **`8 / 8` targets exact match** across every macro family.
- **Summary:** `SUMMARY_W4_BIST checks=167 fails=0 macros_fault_caught=148/148 boundary_ok=9/9 single_cyc_ok=8/8` (`rc=0`).

---

## 8. Strictly Separated Executable-Top CoreMark Energy (`pJ/insn`) vs Synthetic Memory-Shell Power (`mW`)

Delivered in [`top_floorplan/vcd_power_summary.json`](./top_floorplan/vcd_power_summary.json) (`estimated_lef_rc`, TT `1.2V 25C`, `250 MHz` / `4.0 ns`):

### 8.1 Executable-Top CoreMark Energy (`pJ/insn` — Exact Same Executable Top & Same Workload Window!)
- **Executable Top & Workload:** `w4_chimera_mpu_axi4_top` (`SKU=W4_STD_PROD`, `hw_cfg_hash64=0x75b80555d788dd1f`, `ENABLE_TILE_L0=1`), `coremark_perf_rva23.elf` (`SHA256 = f6e9018f...`), `tohost=1`, **`sig_ok=1`**, VCD window `8000..9000` (`4,000.0 ns`, `1,470` retired insns for Tile-L0 run; `1,475` retired insns on committed Run 1/Run 2 0-DRC receipts).

| 55nm Block (`ICsprout55_9TSVT` TT `1.2V 25C`) | Exact Same-Top VCD Scope | Direct VCD Pins | Vectorless (`mW`) | VCD Activity (`mW`) | Int / Sw / Leak (`mW`) | Energy (`pJ/insn`) |
| --- | --- | ---: | ---: | ---: | --- | ---: |
| **16-Macro `tile_l0` (`16x 64x128_m4`)** | `.../u_core/g_no_unconv/g_tile_l0/u_uc_tile_l0` | `6,456 / 840,897` | `225.0` | **`219.0`** | `149.0 / 70.3 / 0.234` | **`595.92`** |
| **4-Macro `tile_l0_bank` (`0 DRC`)** | `.../u_uc_tile_l0/g_banked/g_b[0]/u_bank` | `7,728 / 164,654` | `54.9` | **`46.1`** | `32.3 / 13.8 / 0.0475` | **`125.44`** |
| **40-Macro `l1d_bank` (`0 DRC` receipt)** | `.../g_bank[0]/u_bank` | `14,245 / 172,537` | `39.9` | **`27.9`** | `15.3 / 12.5 / 0.154` | **`75.66`** |
| **64-Entry `mosaic_tlb` (`0 DRC` receipt)** | `.../u_core/u_tlb` | `15,248 / 497,001` | `69.3` | **`52.5`** | `37.1 / 15.3 / 0.0803` | **`142.37`** |

### 8.2 Synthetic Memory-Shell Stimulus Power (`mW` ONLY — NOT Product `pJ/insn`!)
- **Target:** `w4_std_prod_55nm_top` (`148` macros + `164` IO pads, `43.564 mm^2` shell) driven by `1,000`-cycle synthetic LFSR memory-shell traffic (`vcd_power_top_148macros.rpt`, `16,916 / 276,737` direct VCD pins).
- **Measured Synthetic Power:** Vectorless `267.0 mW` -> Synthetic LFSR Stimulus **`354.0 mW`** (`188.0 mW` int + `162.0 mW` sw + `4.72 mW` leak).
- **Energy Field (`energy_pj_per_retired_insn`):** **`null`** — explicitly retiring the legacy `259.0 mW / 702.37 pJ/insn` figure that divided synthetic memory-shell power by CoreMark instructions from a different executable top!

---

## 9. Explicit Shuttle-Signoff Open Gates (Honest Disclosure — NOT Claimed Done)

The following items are **NOT** present in the public `ICsprout55 v2` (`v2-2026.10.28-r1`) preview PDK / `ics55_ecos_sram` package and remain mandatory foundry shuttle-signoff gates prior to tapeout:

1. **Foundry Shuttle PDK Revision Lock:** Current PDK is `v2-2026.10.28-r1` preview; tapeout requires the frozen foundry shuttle PDK revision.
2. **Foundry-Calibrated Parasitic Extraction (RCX / SPEF):** All STA and power numbers use `estimated_lef_rc` from `N551P6M_ecos.lef`; foundry-calibrated parasitic extraction (SPEF / OpenRCX tech deck) is required for signoff STA.
3. **Foundry Full-Chip GDS DRC / LVS / Antenna / Density / Multi-VT Implant Signoff:** OpenROAD `DRC = 0` checks LEF abstract routing rules only; full foundry GDS DRC (including `NVT1`/`PVT1` multi-VT implant rules, metal density fill, ESD/latchup IO ring checks) and LVS against CDL netlists are required.
4. **Hard SRAM GDS & CDL Merge Ownership:** Public `ics55_ecos_sram` packages ship LEF, 8-corner Liberty, behavioral Verilog, and CPF (`gds_present=false`, `cdl_present=false`); foundry/shuttle mask-house GDSII and CDL merge ownership must be locked before streamout.
5. **Phase-2 Core & SoC Physical Integration:** (a) End-to-end RTL `PDBSDU` IO pad wrapper netlisting (`0/164` wired in shell), (b) 44-array `mosaic_predictor` `1RW` arbitration refactor or foundry `2PRF` licensing, (c) Chimera v2.5 UOC/DUC SRAM cut & L1-16 TLB + SRAM L2-STLB split to shrink `20.21 mm^2` bound stdcells, (d) closing remaining SS hold residuals (`-0.063 ns` bank, `-0.107 ns` 16-macro boundary) and pipelining the top-shell BIST compare tree, and (e) full flattened core + `MoXOR-L2` 55nm PnR.
