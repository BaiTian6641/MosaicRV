# MosaicRV Wave 23 Showcase (Wave 22 Flagship Macros) -- Open-Source PnR

Synchronous, reproducible open-source RTL-to-GDS-ready physical synthesis and OpenROAD + OpenRCX SPEF place-and-route showcase targeting four brand-new Wave 22 flagship RTL macros across **IHP 130nm BiCMOS SG13G2 (`ihp_sg13g2`)** and **Nangate45 (`nangate45`)**.

## 1. Target Wave 22 Flagship Macros

| Macro | RTL Source | Parameters | Clock / Reset | Architectural Role |
|---|---|---|---|---|
| `mosaic_chimera_vm_fetch` | `archive/rtl_legacy_chimera/mosaic_chimera_vm_fetch.sv` | Default (`BEAT_BYTES=8, QUEUE_BYTES=32`) | `clk_i` / `rst_n_i` (sync) | L1I + I-TLB 16B sliding byte-window virtual-memory Chimera bridge with 4KiB/16KiB cross-page split, strict `PTE.X` enforcement & 0-cycle native bypass |
| `mosaic_aux6_rename` | `rtl/core/backend/mosaic_aux6_rename.sv` | `NUM_THREADS=2, PHYS_AUX_N=16, BR_CKPTS=8` | `clk_i` / `rst_n_i` (sync) | 2-thread SMT 4-wide speculatively renamed `aux6` condition-flag register file with 1-cycle checkpoint rollback & `saux6` CSR |
| `mosaic_smt_shared_ctrl` | `rtl/core/backend/mosaic_smt_shared_ctrl.sv` | Default (`NUM_THREADS=2, OCC_W=8, STARVE_MAX=4, BPU_IDX_W=10`) | `clk_i` / `rst_n_i` (sync) | 2-way SMT ICOUNT scheduler, bounded anti-starvation guard, 0-cycle RT-borrow QoS, BPU `tid`-XOR perturbation & per-thread squash router |
| `mosaic_cfi_unit` | `rtl/core/backend/mosaic_cfi_unit.sv` | Default (`XLEN=64, SS_DEPTH=16`) | `clk` / `rst_n` (async) | Control-Flow Integrity security macro: forward-edge `Zicfilp` landing-pad (`ELP`/`LPAD`) & Wave 22 memory-backed `Zicfiss` shadow-stack bus FSM (`SSPUSH`/`SSPOPCHK`/`SSRDP`/`SSAMOSWAP.D`) |

> **Security Macro Selection Note (`mosaic_cfi_unit` vs. `mosaic_pmp`):** Both `rtl/core/mmu/mosaic_pmp.sv` and `rtl/core/backend/mosaic_cfi_unit.sv` were audited directly. `mosaic_pmp` is clocked (`clk_i`/`rst_i`, implementing 16-entry PMP + Wave 22 Smepmp `mseccfg_i`), but depends on generated profile headers (`mosaic_cfg_pkg.svh` and `mosaic_csr_pkg.svh` via `make PROFILE=p3 manifest`) and exposes 1,152 raw entry observability pins (`o_entry_cfg_o`, `o_entry_addr_o`) plus unused legacy query buses. `mosaic_cfi_unit` is a 100% standalone clocked Wave 22 security macro with clean architectural ports (including the Wave 22 memory-backed `Zicfiss` bus FSM `ss_bus_en_i`), zero generated-header dependencies, and compact routing footprint, so `mosaic_cfi_unit` is hardened here as Macro #4.

## 2. Flow Stages

1. **Part A -- Pre-PnR Host Synthesis Verification (`--stage synth-only`, zero Docker):**
   - Native host Yosys `read_slang` (`--single-unit -DSYNTHESIS`, strictly `OMP_NUM_THREADS=1` / `workers=1`)
   - Formal elaboration check (`hierarchy -check`, `check -assert`, `select -assert-none t:$dlatch t:$mod t:$div`)
   - Kogge-Stone parallel-prefix adder mapping (`lcu_kogge_stone.v`), `dont_use`-filtered PDK Liberty (`dfflibmap` + delay-driven `abc` + `hilomap`)
   - Exact OpenROAD BTerm scalar port expansion and 4-edge perimeter regex verification (**`0` unmatched**, **`0` multi-matched** port bits across all 4 macros)
   - Strict synchronous-reset SDC policy: **zero `set_false_path`** on `mosaic_chimera_vm_fetch`, `mosaic_aux6_rename`, and `mosaic_smt_shared_ctrl` (`rst_n_i` is constrained via `set_input_delay`); only asynchronous `rst_n` on `mosaic_cfi_unit` carries `set_false_path`
   - Emits per-macro `.sdc`, `pin_order.cfg`, and `synth_precheck.json`
2. **Part B -- Full OpenROAD + OpenRCX SPEF Place-and-Route (`--stage full`, sequential 1 macro at a time):**
   - Reuses the canonical `openroad/orfs:latest` flow from `../scripts/run_130nm_pnr.py`:
     Floorplan (with automatic pin-perimeter die sizing) -> Explicit 4-Edge Perimeter Pin Placement (asserting `unmatched_ports == 0`) -> Timing- & Routability-Driven Global Placement -> `repair_tie_fanout` -> `repair_design` -> Detailed Placement -> CTS -> Post-CTS Setup/Hold Repair -> Global Route -> Post-GRT Incremental Repair -> TritonRoute Detailed Route (`0` DRC) -> OpenRCX SPEF Extraction -> Automatic Post-Route ECO Hold Closure -> Post-Route STA & Liberty Power (vectorless OpenSTA default activity `0.10` toggle/period)
   - Hardened fail-closed Astra §5 signoff gate exits non-zero whenever `drc_violations > 0`, `setup_wns_ns < 0`, `setup_tns_ns < 0`, `hold_wns_ns < 0`, `hold_tns_ns < 0`, or `rcx_nets <= 0` (self-tested via `make test-neg-controls`)
   - Packages compact lossless artifacts (`.def.xz`, `_post_route.v.xz`, `.sdc`, `pin_order.cfg`, `timing_setup.rpt`, `timing_hold.rpt`, `clock_skew.rpt`, `area.rpt`, `power.rpt`, `drc.rpt`, `pins.rpt.gz`, `rcx_summary.rpt`, `openroad.log.gz`, `metrics.json`) keeping total committed footprint strictly `< 10 MiB` (`3.15 MiB` actual).

## 3. Reproducible Commands

```bash
cd products/w4_chimera_mpu/pnr/wave23_w22_macros

# Verify fail-closed Astra §5 gate (1/1 pos + 4/4 neg controls) & 8/8 SDC reset audit
make test-neg-controls

# Stage 1: Host-only Yosys pre-PnR check (all 4 macros x 2 PDKs, zero Docker)
make precheck

# Stage 2: Full sequential OpenROAD + OpenRCX SPEF PnR (low-RAM THREADS=4)
make pnr-ihp THREADS=4
make pnr-n45 THREADS=4

# Check compressed binary footprint (< 10 MiB)
make footprint
```

## 4. Results Ledger

### 4.1 Host Yosys `read_slang` Pre-PnR Synthesis Signoff (`--stage synth-only`, `workers=1`, `0` `$dlatch`/`$mod`/`$div`, `0` Unmatched Pins)

#### IHP 130nm BiCMOS SG13G2 (`ihp_sg13g2`, TT 25C 1.20V, `sg13g2_nand2_1 = 7.2576 um^2`)

| Macro | Signoff SDC Clock | Mapped Cells | Cell Area (`um^2`) | Gate Equiv (`kGE`) | Seq Share | Scalar I/O Pins (W/E/N/S, Unmatched) | Recommended Util | Hygiene (`$dlatch`/`$mod`/`$div`) |
|---|---:|---:|---:|---:|---:|---|---:|---|
| `mosaic_chimera_vm_fetch` | `250.0 MHz` (`4.000 ns`) | `7,431` | `108,938.43` | `15.01 kGE` | `35.80%` | `1,129` (`247 / 367 / 269 / 246`, `0`) | `32.0%` | `0 / 0 / 0` PASS |
| `mosaic_aux6_rename` | `166.7 MHz` (`6.000 ns`) | `6,825` | `83,315.77` | `11.48 kGE` | `25.17%` | `283` (`94 / 61 / 81 / 47`, `0`) | `32.0%` | `0 / 0 / 0` PASS |
| `mosaic_smt_shared_ctrl` | `277.8 MHz` (`3.600 ns`) | `513` | `6,063.38` | `0.84 kGE` | `21.01%` | `237` (`70 / 61 / 61 / 45`, `0`) | `32.0%` | `0 / 0 / 0` PASS |
| `mosaic_cfi_unit` | `217.4 MHz` (`4.600 ns`) | `5,431` | `126,695.24` | `17.46 kGE` | `54.83%` | `892` (`285 / 202 / 260 / 145`, `0`) | `32.0%` | `0 / 0 / 0` PASS |

#### Nangate45 45nm Open Cell Library (`nangate45`, TT 25C 1.10V, `NAND2_X1 = 0.798 um^2`)

| Macro | Signoff SDC Clock | Mapped Cells | Cell Area (`um^2`) | Gate Equiv (`kGE`) | Seq Share | Scalar I/O Pins (W/E/N/S, Unmatched) | Recommended Util | Hygiene (`$dlatch`/`$mod`/`$div`) |
|---|---:|---:|---:|---:|---:|---|---:|---|
| `mosaic_chimera_vm_fetch` | `700.3 MHz` (`1.428 ns`) | `7,230` | `11,418.85` | `14.31 kGE` | `31.52%` | `1,129` (`247 / 367 / 269 / 246`, `0`) | `20.9%` | `0 / 0 / 0` PASS |
| `mosaic_aux6_rename` | `500.0 MHz` (`2.000 ns`) | `6,185` | `8,704.85` | `10.91 kGE` | `22.23%` | `283` (`94 / 61 / 81 / 47`, `0`) | `38.0%` | `0 / 0 / 0` PASS |
| `mosaic_smt_shared_ctrl` | `800.0 MHz` (`1.250 ns`) | `490` | `653.03` | `0.82 kGE` | `18.00%` | `237` (`70 / 61 / 61 / 45`, `0`) | `10.2%` | `0 / 0 / 0` PASS |
| `mosaic_cfi_unit` | `666.7 MHz` (`1.500 ns`) | `5,903` | `14,289.79` | `17.91 kGE` | `52.79%` | `892` (`285 / 202 / 260 / 145`, `0`) | `36.0%` | `0 / 0 / 0` PASS |

### 4.2 Post-Route OpenROAD + OpenRCX SPEF Signoff (`--stage full`, 8/8 `0`-DRC / `0`-Hold / Positive-Setup)

Full per-layer wirelength, OpenRCX parasitic counts, and power breakdowns (OpenSTA default vectorless `0.10` toggle/period activity, no VCD/SAIF) are recorded in [PNR_SIGNOFF.md](PNR_SIGNOFF.md), [ihp_sg13g2/metrics.json](ihp_sg13g2/metrics.json), and [nangate45/metrics.json](nangate45/metrics.json).

#### IHP 130nm BiCMOS SG13G2 (`ihp_sg13g2`, TT 25C 1.20V, `Metal2-Metal5`)

| Macro | Instances / FFs | Post-Route `kGE` | Die (`mm^2`) / Util | DRC | WL (`mm`) / Vias | SDC (`MHz`) | R2R `Fmax` (`MHz`) | Setup / Hold WNS (`ns`) | Power (`mW`, vectorless) |
|---|---:|---:|---|---:|---:|---:|---:|---|---:|
| `mosaic_chimera_vm_fetch` | `10,391 / 796` | `20.03` | `0.36904` / `43.0%` | **`0`** | `716.81` / `73,517` | `250.0` | **`281.1`** | **`+0.393` / `+0.232`** | `23.60` |
| `mosaic_aux6_rename` | `8,962 / 428` | `14.60` | `0.28552` / `41.0%` | **`0`** | `572.32` / `71,457` | `166.7` | **`179.6`** | **`+0.202` / `+0.215`** | `9.71` |
| `mosaic_smt_shared_ctrl` | `648 / 26` | `1.04` | `0.02614` / `42.0%` | **`0`** | `23.96` / `4,010` | `277.8` | **`361.0`** | **`+0.169` / `+0.262`** | `1.01` |
| `mosaic_cfi_unit` | `7,311 / 1,418` | `21.87` | `0.42673` / `40.0%` | **`0`** | `646.24` / `57,079` | `217.4` | **`267.7`** | **`+0.212` / `+0.249`** | `37.60` |

#### Nangate45 45nm Open Cell Library (`nangate45`, TT 25C 1.10V, `metal2-metal10`)

| Macro | Instances / FFs | Post-Route `kGE` | Die (`mm^2`) / Util | DRC | WL (`mm`) / Vias | SDC (`MHz`) | R2R `Fmax` (`MHz`) | Setup / Hold WNS (`ns`) | Power (`mW`, vectorless) |
|---|---:|---:|---|---:|---:|---:|---:|---|---:|
| `mosaic_chimera_vm_fetch` | `7,832 / 796` | `15.45` | `0.06237` / `23.0%` | **`0`** | `247.86` / `59,953` | `700.3` | **`820.3`** | **`+0.190` / `+0.061`** | `10.10` |
| `mosaic_aux6_rename` | `6,689 / 428` | `11.81` | `0.02801` / `42.0%` | **`0`** | `162.33` / `58,906` | `500.0` | **`540.0`** | **`+0.082` / `+0.078`** | `4.75` |
| `mosaic_smt_shared_ctrl` | `531 / 26` | `0.89` | `0.00922` / `11.0%` | **`0`** | `10.67` / `4,089` | `800.0` | **`1,310.6`** | **`+0.165` / `+0.091`** | `0.766` |
| `mosaic_cfi_unit` | `6,758 / 1,418` | `19.67` | `0.04633` / `40.0%` | **`0`** | `213.95` / `54,252` | `666.7` | **`786.2`** | **`+0.089` / `+0.060`** | `19.70` |
