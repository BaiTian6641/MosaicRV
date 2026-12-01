# MosaicRV `W4-Chimera-MPU` (`MR-MPU-H`) — First Formal Product Package

**`W4-Chimera-MPU`** is the canonical standalone full-RVA23U64 + RVA23S64 + mandatory RVV 1.0 (`VLEN=128`, `ELEN=64`) application and embedded MPU product package for MosaicRV. It wraps canonical `rtl/core/mosaic_core.sv` (`VEC_ENABLE=1`, zero duplicated core RTL, full 128-bit `Zacas` `amocas.q`, 2-stage `PIPE_RENAME` w/ RAT Zero/Move-Elimination, 256-entry Store-Set MDP, asymmetric `3 LSU (2L+1S)`, 11-stage split scalar `mosaic_fpu`) together with the formally proved dynamic `Ztso` snoop-violation replay engine (`rtl/core/mosaic_ztso_snoop.sv`), Wave 14A–15A silicon & high-Fmax closures (**Context Flash-Invalidate Zero-Wait `1RW` SRAM Tile-L0 + Hard-DTCM @ `494.6 MHz` R2R N45**, **Pipelined Inline Chimera v2 Hardware Wasm Frontend `mosaic_chimera_v2_fe` @ `289.9 MHz` N45**, and **No-FP64-Array `II=1` `1×/2×128b` Pipelined RVV 1.0 + Wasm `v128` VPU `mosaic_vpu_pipe128` @ `569.8 MHz` N45 / `-47.5%..-55.7%` area**), three industry-standard 64-bit SoC bus tops (AMBA AXI4, TileLink TL-UH/TL-C, Wishbone B4 Pipelined), five foundry/process-node optimization packs, **`16/16` 0-DRC & 0-Hold (`>= +0.169 ns`) 130nm OpenROAD P&R macros** (**`Sky130HD` `242.2–365.6 MHz`** & **`IHP SG13G2` `311.0–485.2 MHz`**, including standalone per-bus AXI4/TileLink/Wishbone variants in `11.6 MB`), and a **Sipeed Tang Mega 138K (`GW5AST-LV138FPG676A`)** bare-metal FPGA SoC.

![MosaicRV W4-Chimera-MPU Microarchitecture Block Diagram](diagrams/w4_chimera_mpu_architecture.svg)

## Verified Wave 15A Headline Telemetry (`docs/validation-plan.md` §10.3)

| Metric Category | Measured Result (Directly Verified on Repository) | Report / Artifact |
| :--- | :--- | :--- |
| **Native RVA23 / RV64GC Performance** | **`W4-Chimera-MPU-STD`**: **`9.16–9.17 CM/MHz`** (`+2.0%` RVA23), **`3.39 DM/MHz`**, `0.83` `fp_vec`, `1.21` `stress`<br>**`W4-Chimera-MPU-N1`**: **`9.17 CM/MHz`** (`+2.0%` RVA23), **`3.39 DM/MHz`**, `0.92` `fp_vec`, `1.22` `stress` (`ZERO QEMU`, Spike-golden, 2-stage Rename + 11-stg split FPU + `3 LSU (2L+1S)`) | [`Wave 15A Report`](../../results/reports/wave15a-sky130-240mhz-vpu-nofp64-rename2-lsu3-verification.md) |
| **Hardware WebAssembly (Chimera v2)** | **`14.01×`** geomean vs SW interpreter / **`3.78×`** vs in-order stack HW @ **`4.45×` higher `289.9 MHz` N45 FE Fmax (`4.15×` net wall-clock gain vs W14B)** (`5/5` bit-exact W3C `.wasm`, `0.516` µops/Wasm-op, `92–96%` `DµC` hit, `<100 ns` cold start, `2/2` OOB attacks blocked, `4/4` SBY PASS + mutant KILLED) | [`Wave 14C`](../../results/reports/wave14c-fmax-closure-perbus-pnr-docs-verification.md) & [`Wave 15A`](../../results/reports/wave15a-sky130-240mhz-vpu-nofp64-rename2-lsu3-verification.md) |
| **No-FP64-Array `1×/2×128b` VPU, Split FPU & Flash-Inv Tile-L0** | `mosaic_vpu_pipe128`: **`L1 175.3 kGE @ 569.8 MHz` (`MODE=1`, `-47.5%` area) / `148.8 kGE @ 547.0 MHz` (`MODE=0`, `-55.5%`) N45** (`159.5 / 138.3 MHz` RT Sky130), **`L2 307.5 / 281.1 kGE @ 509.7 / 549.1 MHz` N45 (`-51.6%..-55.7%`)**, **`1,430/1,430` PASS**; scalar `mosaic_fp_unit` **`645.2 MHz` N45 (`2.49×`)**; `4`-bank Flash-Inv Tile-L0 **`494.6 MHz` R2R N45 (`+65.7%`, `8` SRAMs, `4/4` SBY PASS)** | [`Wave 15A Report`](../../results/reports/wave15a-sky130-240mhz-vpu-nofp64-rename2-lsu3-verification.md) |
| **Dual 130nm `240/300 MHz` 0-DRC & 0-Hold P&R** | **`16/16` 0-DRC & 0-Hold (`>= +0.169 ns`)** OpenROAD + OpenRCX SPEF post-route macros (**`8 × Sky130HD 1.80V`: `242.2–365.6 MHz`**; **`8 × IHP SG13G2 1.20V`: `311.0–485.2 MHz`**; unified `1,057`-pin bus macro + 3 standalone AXI4/TileLink/Wishbone variants + 14-FO4 `w4_ztso_snoop_banked`, `11.6 MB`, zero SDC relaxation) | [`pnr/README.md`](pnr/README.md) |
| **Sipeed Tang Mega 138K FPGA SoC** | Live canonical `w4_chimera_mpu_wishbone_top` `115200 8N1` UART + interactive Hardware Wasm boot (`74,068` cyc, `6/6` commands, `0` framing errs) + real Gowin GW5A synth (`63.80%` LUT4+ALU, `15.00%` BSRAM, `0%` DSP) | [`fpga/tang_mega_138k/README.md`](fpga/tang_mega_138k/README.md) |
| **Formal Bus & Live AXI4 ELF Boots** | `10/10` SBY bus tasks PASS (`W4_AXI4_MUTANT_DROP_VALID_HOLD` KILLED); `3/3` compiled RVA23/RVV ELFs (`coremark_perf_rva23.elf` `8.1551 CM/MHz`, `dhrystone_rva23.elf`, `fp_vec_bench_rv64gcv.elf`) boot over AXI4 (`proto_err=0`) | [`DATASHEET.md`](DATASHEET.md) |

![Project Chimera v2 Hardware WebAssembly Pipeline](diagrams/chimera_v2_wasm_pipeline.svg)

## Directory Layout

```text
products/w4_chimera_mpu/
├── Makefile                        # One-command lint, formal, sim-axi4, sim-wb, synth-bridges, verify
├── README.md                       # Quickstart, verified Wave 14C summary & package map
├── DATASHEET.md                    # Pinout, bus protocol specs, SKU/node matrix, §10.3 attribution
├── diagrams/
│   ├── w4_chimera_mpu_architecture.svg   # Full W4-Chimera-MPU microarchitecture & SoC bus block diagram
│   ├── chimera_v2_wasm_pipeline.svg      # Chimera v2 hardware WebAssembly pipeline & 4-way evaluation
│   └── mosaicrv_spectrum_overview.svg    # Full RVA23-native MosaicRV product spectrum & scaling curve
├── config/
│   ├── w4_chimera_mpu_std.json     # SKU_STANDARD (1-lane 128b VPU, ROB=128, LQ=32, SQ=24, 64K/64K L1)
│   └── w4_chimera_mpu_n1.json      # SKU_N1 (2-lane 128b VPU, ROB=128, LQ=32, SQ=24, 64K/64K L1)
├── rtl/
│   ├── w4_chimera_mpu_pkg.sv       # Product ID, SKU/Node enums, bus types & constants
│   └── w4_chimera_mpu_top.sv       # Canonical core top (mosaic_core VEC_ENABLE=1 + live mosaic_ztso_snoop)
├── bus/
│   ├── w4_chimera_mpu_axi4_bridge.sv      # 64-bit AMBA AXI4 Master bridge (ID_W=4, LOCK, WSTRB, RESP)
│   ├── w4_chimera_mpu_axi4_top.sv         # Full AXI4 product top + snoop sideband + IRQ + RVFI
│   ├── w4_chimera_mpu_tilelink_bridge.sv  # 64-bit TileLink TL-UH/TL-C bridge (A/B/C/D/E, B-Probe->Ztso)
│   ├── w4_chimera_mpu_tilelink_top.sv     # Full TileLink TL-C product top
│   ├── w4_chimera_mpu_wishbone_bridge.sv  # 64-bit Wishbone B4 Pipelined Master bridge
│   └── w4_chimera_mpu_wishbone_top.sv     # Full Wishbone B4 product top (open-silicon Caravel/OpenLane ready)
├── nodes/
│   ├── sky130hd/                   # SkyWater 130nm HD SRAM/ICG wrappers, 150 MHz SDC, ORFS config
│   ├── ihp_sg13g2/                 # IHP 130nm SG13G2 SRAM/ICG wrappers, 200 MHz SDC, ORFS config
│   ├── nangate45/                  # Nangate45 45nm SRAM/ICG wrappers, 900 MHz SDC, ORFS config
│   ├── foundry_28nm_12nm/          # 28nm/12nm SECDED ECC+MBIST+SLP/SD SRAM, ICG, SDCs, UPF
│   └── foundry_5nm_3nm/            # 5nm/3nm dual-rail SECDED+redundancy SRAM, ICG, 3.0 GHz SDC, UPF
├── pnr/
│   ├── README.md                   # Side-by-side Sky130HD vs IHP SG13G2 0-DRC/0-Hold P&R report (16/16 macros)
│   ├── sky130hd/                   # SkyWater 130nm HD (1.80V, 240 MHz) 8/8 0-DRC/0-Hold OpenROAD + OpenRCX
│   └── ihp_sg13g2/                 # IHP 130nm BiCMOS SG13G2 (1.20V, 300 MHz) 8/8 0-DRC/0-Hold OpenROAD + OpenRCX
├── fpga/
│   └── tang_mega_138k/             # Sipeed Tang Mega 138K (GW5AST-LV138FPG676A) UART+DDR3+Wasm SoC
└── verify/
    ├── axi4_bridge.sby             # SBY BMC + prove + cover + negative-control mutant_drop_valid
    ├── axi4_bridge_harness.sv
    ├── wishbone_bridge.sby         # SBY BMC + prove + cover
    ├── wishbone_bridge_harness.sv
    ├── tilelink_bridge.sby         # SBY BMC + prove + cover (B-Probe->snoop_inv->C-ProbeAck)
    ├── tilelink_bridge_harness.sv
    ├── tb_w4_common.h              # Shared RV64GC+RVA23+RVV 1.0+Zacas/Zabha/Zalasr/Ztso boot image
    ├── tb_w4_axi4.cpp              # Live Verilator product boot over AXI4 + snoop injection
    ├── tb_w4_wishbone.cpp          # Live Verilator product boot over Wishbone B4 + snoop injection
    └── synth_bridges.py            # Native Yosys read_slang synthesis (Nangate45 & Sky130HD)
```

## Quickstart

```bash
# Run complete product verification gate (lint + formal + live AXI4/WB sims + Yosys synth)
make -C products/w4_chimera_mpu verify

# Or run individual product gates:
make -C products/w4_chimera_mpu lint
make -C products/w4_chimera_mpu formal
make -C products/w4_chimera_mpu sim-axi4
make -C products/w4_chimera_mpu sim-wb
make -C products/w4_chimera_mpu synth-bridges

# Simulate & synthesize the Sipeed Tang Mega 138K bare-metal UART + Wasm FPGA SoC:
make -C products/w4_chimera_mpu/fpga/tang_mega_138k lint sim synth

# Re-run dual 130nm OpenROAD P&R suites (requires yosys+slang & openroad/orfs:latest):
./products/w4_chimera_mpu/pnr/sky130hd/run_pnr.sh
./products/w4_chimera_mpu/pnr/ihp_sg13g2/run_pnr.sh
```

See [`DATASHEET.md`](DATASHEET.md) for the complete pinout, bus protocol specification, SKU and process-node matrix, measured synthesis/P&R/FPGA telemetry, and `docs/validation-plan.md` §10.3 honesty boundaries, [`pnr/README.md`](pnr/README.md) for the 130nm 0-DRC P&R deliverables, and [`fpga/tang_mega_138k/README.md`](fpga/tang_mega_138k/README.md) for the Tang Mega 138K FPGA target.
