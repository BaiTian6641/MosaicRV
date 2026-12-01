# MosaicRV `W4-Chimera-MPU` (`MR-MPU-H`) — First Formal Product Package

**`W4-Chimera-MPU`** is the canonical standalone full-RVA23U64 + RVA23S64 + mandatory RVV 1.0 (`VLEN=128`, `ELEN=64`) application and embedded MPU product package for MosaicRV. It wraps canonical `rtl/core/mosaic_core.sv` (`VEC_ENABLE=1`, zero duplicated core RTL, full 128-bit `Zacas` `amocas.q`, RAT Zero/Move-Elimination, 256-entry Store-Set MDP) together with the formally proved dynamic `Ztso` snoop-violation replay engine (`rtl/core/mosaic_ztso_snoop.sv`), Wave 14A–14C silicon & high-Fmax closures (**Zero-Wait `1RW` SRAM Tile-L0 + Hard-DTCM**, **Pipelined Inline Chimera v2 Hardware Wasm Frontend `mosaic_chimera_v2_fe` @ `289.9 MHz` N45**, and **High-Fmax `II=1` `1×/2×128b` Pipelined RVV 1.0 + Wasm `v128` VPU `mosaic_vpu_pipe128` @ `408.3 MHz` N45**), three industry-standard 64-bit SoC bus tops (AMBA AXI4, TileLink TL-UH/TL-C, Wishbone B4 Pipelined), five foundry/process-node optimization packs, **`16/16` 0-DRC & 0-Hold (`>= +0.174 ns`) 130nm OpenROAD P&R macros** (`Sky130HD` `149.8–152.3 MHz` & `IHP SG13G2` `205.8–212.0 MHz`, including standalone per-bus AXI4/TileLink/Wishbone variants), and a **Sipeed Tang Mega 138K (`GW5AST-LV138FPG676A`)** bare-metal FPGA SoC.

![MosaicRV W4-Chimera-MPU Microarchitecture Block Diagram](diagrams/w4_chimera_mpu_architecture.svg)

## Verified Wave 14C Headline Telemetry (`docs/validation-plan.md` §10.3)

| Metric Category | Measured Result (Directly Verified on Repository) | Report / Artifact |
| :--- | :--- | :--- |
| **Native RVA23 / RV64GC Performance** | **`W4-Chimera-MPU-STD`**: **`8.98–9.04 CM/MHz`**, **`3.39 DM/MHz`**, `0.86` `fp_vec`, `1.23` `stress`<br>**`W4-Chimera-MPU-N1`**: **`8.99–9.07 CM/MHz`**, **`3.39 DM/MHz`**, `0.94` `fp_vec`, `1.25` `stress` (`ZERO QEMU`, Spike-golden, full `amocas.q` + Move-Elim + Store-Set MDP) | [`Wave 14C Report`](../../results/reports/wave14c-fmax-closure-perbus-pnr-docs-verification.md) |
| **Hardware WebAssembly (Chimera v2)** | **`14.01×`** geomean vs SW interpreter / **`3.78×`** vs in-order stack HW @ **`4.45×` higher `289.9 MHz` N45 FE Fmax (`4.15×` net wall-clock gain vs W14B)** (`5/5` bit-exact W3C `.wasm`, `0.516` µops/Wasm-op, `92–96%` `DµC` hit, `<100 ns` cold start, `2/2` OOB attacks blocked, `4/4` SBY PASS + mutant KILLED) | [`Wave 14C Report`](../../results/reports/wave14c-fmax-closure-perbus-pnr-docs-verification.md) |
| **Compact `1×/2×128b` VPU & `1RW` Tile-L0** | `mosaic_vpu_pipe128`: **`408.3 / 398.6 MHz` N45 (`2.55×–2.64×`) & `86.2 / 87.4 MHz` Sky130 (`6.83×` L2!)**, `-92.0%` vs legacy 8-slot (`279/279` L1 & `281/281` L2 PASS at `II=1.00`); `4`-bank `16 KiB` `1RW` Tile-L0: **`-87.2%`** (`133.0 kGE`, `0` CAM, `4/4` SBY security PASS) | [`Wave 14A`](../../results/reports/wave14a-chimera-v2-wasm-tile-l0-verification.md) & [`Wave 14C`](../../results/reports/wave14c-fmax-closure-perbus-pnr-docs-verification.md) |
| **Dual 130nm 0-DRC & 0-Hold P&R** | **`16/16` 0-DRC & 0-Hold (`>= +0.174 ns`)** OpenROAD + OpenRCX SPEF post-route macros (`8 × Sky130HD 1.80V`: `149.8–152.3 MHz` product macros; `8 × IHP SG13G2 1.20V`: `205.8–212.0 MHz` product macros; unified `1,057`-pin bus macro + 3 standalone AXI4/TileLink/Wishbone variants, `12.5 MB`) | [`pnr/README.md`](pnr/README.md) |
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
│   ├── sky130hd/                   # SkyWater 130nm HD (1.80V, 150 MHz) 8/8 0-DRC/0-Hold OpenROAD + OpenRCX
│   └── ihp_sg13g2/                 # IHP 130nm BiCMOS SG13G2 (1.20V, 200 MHz) 8/8 0-DRC/0-Hold OpenROAD + OpenRCX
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
