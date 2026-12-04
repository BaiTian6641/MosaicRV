# MosaicRV Wave 22 Cluster Innovation & SoC Macros -- Open-Source PnR Showcase

Synchronous, reproducible open-source RTL-to-GDS-ready physical synthesis and OpenROAD + OpenRCX SPEF place-and-route showcase targeting four flagship Wave 21 cluster safety, compression, and SoC infrastructure macros across **IHP 130nm BiCMOS SG13G2 (`ihp_sg13g2`)** and **Nangate45 (`nangate45`)**.

## 1. Target Macros

| Macro | RTL Source | Parameters | Architectural Role |
|---|---|---|---|
| `mosaic_coh_sentinel` | `rtl/core/mosaic_coh_sentinel.sv` | `NUM_BANKS=4, WDG_W=12` | Dual-rail live coherence invariant monitor, MSHR watchdog & same-cycle external bus clamp |
| `mosaic_cluster_xver_ras` | `rtl/core/mosaic_cluster_xver_ras.sv` | `NUM_CORES=6, MAX_SKEW=4` | 4-tier cluster cross-verification, 2-of-3 temporal-skew TMR voter, rolling MISR-64 peer audit & dynamic core fencing |
| `mosaic_l2_xor_comp` | `rtl/core/mosaic_l2_xor_comp.sv` | `NUM_DOMAINS=4, QUANTA_PER_SET=8, STRICT_DOM_ISO=1, CONST_LAT_EN=1` | 16B-quantum zero-adder MoXOR compression, immutable domain-private templates & MoXOR-RAS mirror self-healing |
| `mosaic_aclint` | `rtl/soc/mosaic_aclint.sv` | `NUM_HARTS=6, ASYNC_RTC=0` | Multi-hart RISC-V ACLINT v1.0 MSWI/MTIMER/SSWI interrupt controller |

## 2. Flow Stages

1. **Pre-PnR Host Synthesis Verification (`--stage synth-only`, zero Docker):**
   - Native host Yosys `read_slang` (`--single-unit -DSYNTHESIS`, strictly `OMP_NUM_THREADS=1` / `workers=1`)
   - Formal elaboration check (`hierarchy -check`, `check -assert`, `select -assert-none t:$dlatch t:$mod t:$div`)
   - Kogge-Stone parallel-prefix adder mapping (`lcu_kogge_stone.v`), `dont_use`-filtered PDK Liberty (`dfflibmap` + delay-driven `abc` + `hilomap`)
   - Emits per-macro `.sdc`, `pin_order.cfg`, and `synth_precheck.json`
2. **Full OpenROAD + OpenRCX SPEF Place-and-Route (`--stage full`, sequential 1 macro at a time):**
   - Reuses the canonical `openroad/orfs:latest` flow from `../scripts/run_130nm_pnr.py`:
     Floorplan (with automatic pin-perimeter die sizing) -> Explicit 4-Edge Perimeter Pin Placement -> Timing- & Routability-Driven Global Placement -> `repair_design` -> Detailed Placement -> CTS -> Post-CTS Setup/Hold Repair -> Global Route -> Post-GRT Incremental Repair -> TritonRoute Detailed Route (`0` DRC) -> OpenRCX SPEF Extraction -> Automatic Post-Route ECO Hold Closure -> Post-Route STA & Liberty Power
   - Packages compact lossless artifacts (`.def.xz`, `_post_route.v.xz`, `.sdc`, `pin_order.cfg`, `timing_setup.rpt`, `timing_hold.rpt`, `clock_skew.rpt`, `area.rpt`, `power.rpt`, `drc.rpt`, `pins.rpt`, `rcx_summary.rpt`, `openroad.log.gz`, `metrics.json`) keeping total binary footprint strictly `< 12 MB`.

## 3. Reproducible Commands

```bash
cd products/w4_chimera_mpu/pnr/wave22_cluster_macros

# Stage 1: Host-only Yosys pre-PnR check (all 4 macros x 2 PDKs, zero Docker)
make precheck

# Stage 2: Full sequential OpenROAD + OpenRCX SPEF PnR (low-RAM THREADS=4)
make pnr-ihp THREADS=4
make pnr-n45 THREADS=4

# Check compressed binary footprint (< 12 MB)
make footprint
```

## 4. Results Ledger

### 4.1 Host Yosys `read_slang` Pre-PnR Synthesis Signoff (`--stage synth-only`, `workers=1`, `0` `$dlatch`/`$mod`/`$div`)

#### IHP 130nm BiCMOS SG13G2 (`ihp_sg13g2`, TT 25C 1.20V, `sg13g2_nand2_1 = 7.2576 um^2`)

| Macro | Target Clock | Mapped Cells | Cell Area (`um^2`) | Gate Equiv (`kGE`) | Seq Share | Scalar I/O Pins (W/E/N/S) | Recommended Util | Hygiene (`$dlatch`/`$mod`/`$div`) |
|---|---:|---:|---:|---:|---:|---|---:|---|
| `mosaic_coh_sentinel` | `300.0 MHz` (`3.333 ns`) | `634` | `9,971.53` | `1.37 kGE` | `46.18%` | `92` (`24 / 48 / 5 / 15`) | `32.0%` | `0 / 0 / 0` PASS |
| `mosaic_cluster_xver_ras` | `250.0 MHz` (`4.000 ns`) | `16,548` | `443,937.75` | `61.17 kGE` | `66.22%` | `2,393` (`768 / 604 / 858 / 163`) | `30.0%` | `0 / 0 / 0` PASS |
| `mosaic_l2_xor_comp` | `250.0 MHz` (`4.000 ns`) | `51,739` | `816,944.49` | `112.56 kGE` | `34.31%` | `3,538` (`1,049 / 1,050 / 883 / 556`) | `26.0%` | `0 / 0 / 0` PASS |
| `mosaic_aclint` | `300.0 MHz` (`3.333 ns`) | `4,205` | `60,029.92` | `8.27 kGE` | `43.42%` | `257` (`91 / 67 / 94 / 5`) | `34.0%` | `0 / 0 / 0` PASS |

#### Nangate45 45nm Open Cell Library (`nangate45`, TT 25C 1.10V, `NAND2_X1 = 0.798 um^2`)

| Macro | Target Clock | Mapped Cells | Cell Area (`um^2`) | Gate Equiv (`kGE`) | Seq Share | Scalar I/O Pins (W/E/N/S) | Recommended Util | Hygiene (`$dlatch`/`$mod`/`$div`) |
|---|---:|---:|---:|---:|---:|---|---:|---|
| `mosaic_coh_sentinel` | `800.0 MHz` (`1.250 ns`) | `652` | `1,114.27` | `1.40 kGE` | `44.88%` | `92` (`24 / 48 / 5 / 15`) | `17.4%` | `0 / 0 / 0` PASS |
| `mosaic_cluster_xver_ras` | `700.3 MHz` (`1.428 ns`) | `17,386` | `44,193.77` | `55.38 kGE` | `62.76%` | `2,393` (`768 / 604 / 858 / 163`) | `15.5%` | `0 / 0 / 0` PASS |
| `mosaic_l2_xor_comp` | `666.7 MHz` (`1.500 ns`) | `50,948` | `86,802.18` | `108.77 kGE` | `29.81%` | `3,538` (`1,049 / 1,050 / 883 / 556`) | `14.5%` | `0 / 0 / 0` PASS |
| `mosaic_aclint` | `800.0 MHz` (`1.250 ns`) | `3,367` | `6,476.83` | `8.12 kGE` | `43.70%` | `257` (`91 / 67 / 94 / 5`) | `40.0%` | `0 / 0 / 0` PASS |

### 4.2 Post-Route OpenROAD + OpenRCX SPEF Signoff (`--stage full`)

*Awaiting coordinated sequential OpenROAD + OpenRCX SPEF execution (`make pnr-ihp THREADS=4 && make pnr-n45 THREADS=4`); post-route `metrics.json` and 0-DRC / 0-Hold signoff numbers will be recorded here immediately after completion.*
