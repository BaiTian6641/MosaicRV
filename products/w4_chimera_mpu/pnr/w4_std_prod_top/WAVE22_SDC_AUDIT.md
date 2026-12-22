# Wave 22 Cluster Macros — SDC Reset Audit & Fail-Closed PnR Runner Closure

This audit closes Astra §5 defects on the Wave 22 cluster macro PnR runner and signoff SDC constraints (`products/w4_chimera_mpu/pnr/wave22_cluster_macros/`).

## 1. Fail-Closed PnR Runner Fix (`run_wave22_pnr.py`)

- **Previous defect:** `run_one()` unconditionally printed `P&R OK` and returned exit code `0` even if TritonRoute reported `drc_violations > 0`, OpenSTA reported `setup_wns_ns < 0` or `hold_wns_ns < 0`, or OpenRCX extracted `rcx_nets == 0` / missing parasitics.
- **Fix applied:** Added `evaluate_pnr_signoff()`, `finalize_pnr_metrics()`, and `PnRSignoffError` in `products/w4_chimera_mpu/pnr/wave22_cluster_macros/run_wave22_pnr.py`. Any violation of `drc_violations == 0`, `setup_wns_ns >= 0.0`, `hold_wns_ns >= 0.0`, `hold_r2r_wns_ns >= 0.0`, or `rcx_nets > 0`:
  - Records `"signoff_pass": false` and `"signoff_failures": [...]` in `metrics.json`;
  - Prints `P&R FAIL (...) | SIGNOFF_FAILURES: ...` (NEVER `P&R OK`);
  - Raises `PnRSignoffError`, rebuilds the PDK summary in `finally`, and exits non-zero (`1`).
- **Live Negative-Control Verification (`--test-neg-controls`):**
  - Command: `python3 products/w4_chimera_mpu/pnr/wave22_cluster_macros/run_wave22_pnr.py --test-neg-controls` (exit code `0`)
  - `healthy_control` (`DRC=0, sWNS=+0.284, hWNS=+0.227, rcx_nets=81511`): **PASS (`P&R OK`)**
  - `neg1_drc_gt_0` (`DRC=3`): **CAUGHT 1/3 (`P&R FAIL`, no `P&R OK`)**
  - `neg2_setup_wns_lt_0` (`setup_wns_ns=-0.145`): **CAUGHT 2/3 (`P&R FAIL`, no `P&R OK`)**
  - `neg3_hold_wns_lt_0_and_rcx_0` (`hold_wns_ns=-0.042, rcx_nets=0`): **CAUGHT 3/3 (`P&R FAIL`, no `P&R OK`)**
  - Isolated `rcx_nets=0` and `rcx_nets=None` controls: **CAUGHT (no `P&R OK`)**

## 2. Complete Wave 22 SDC Synchronous-Reset Audit (All 4 Macros x 2 PDKs)

Every `always_ff` block and reset port across all four Wave 22 cluster macros was audited directly against canonical RTL:

| Macro | RTL Source & `always_ff` Lines | Reset Port & RTL Style | Previous SDC | Audit Finding & Action |
|---|---|---|---|---|
| `mosaic_l2_xor_comp` | `rtl/core/lsu_cache/mosaic_l2_xor_comp.sv:326,455,1092` | `rst_i` — **SYNCHRONOUS active-high** (`always_ff @(posedge clk_i) if (rst_i)`) | `set_false_path -from [get_ports rst_i]` | **DEFECT FIXED:** Removed `set_false_path` in both `ihp_sg13g2` and `nangate45` SDCs and `run_wave22_pnr.py:make_sdc_text()`. Replaced with explicit synchronous `set_input_delay` matching clock budget (`0.800 ns` on `10.000 ns` IHP SG13G2 clk; `0.250 ns` on `3.000 ns` Nangate45 clk). Queued for Part 2 OpenROAD re-signoff after `@coordinator [pnr-go]`. |
| `mosaic_coh_sentinel` | `rtl/core/lsu_cache/mosaic_coh_sentinel.sv:138` | `safety_rst_n_i` — **ASYNCHRONOUS active-low** (`always_ff @(posedge clk_i or negedge safety_rst_n_i)`) | `set_false_path -from [get_ports safety_rst_n_i]` | **CLEAN (Valid async reset):** All registers use asynchronous `negedge safety_rst_n_i`; no synchronous-reset usage found. |
| `mosaic_cluster_xver_ras` | `rtl/core/backend/mosaic_cluster_xver_ras.sv:172,389` | `safety_rst_n_i` — **ASYNCHRONOUS active-low** (`ff_xver_ras:389` uses `negedge safety_rst_n_i`; `ff_skew_pipe:172` is unreset bulk shift pipe that does not reference `safety_rst_n_i`) | `set_false_path -from [get_ports safety_rst_n_i]` | **CLEAN (Valid async reset):** Verified zero synchronous usage of `safety_rst_n_i`. |
| `mosaic_aclint` | `rtl/soc/mosaic_aclint.sv:113,123,135,152,280` | `rst_ni` (and `rtc_rst_n_i`) — **ASYNCHRONOUS active-low** (`always_ff @(posedge clk_i or negedge rst_ni)`) | `set_false_path -from [get_ports rst_ni]` | **CLEAN (Valid async reset):** All five `always_ff` blocks use asynchronous active-low reset; no synchronous-reset usage found. |
