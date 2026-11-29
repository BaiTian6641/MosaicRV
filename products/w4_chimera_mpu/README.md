# MosaicRV `W4-Chimera-MPU` (`MR-MPU-H`) — First Formal Product Package

**`W4-Chimera-MPU`** is the canonical standalone full-RVA23U64 + RVA23S64 + mandatory RVV 1.0 (`VLEN=128`, `ELEN=64`) application and embedded MPU product package for MosaicRV. It wraps canonical `rtl/core/mosaic_core.sv` (`VEC_ENABLE=1`, zero duplicated core RTL) together with the formally proved dynamic `Ztso` snoop-violation replay engine (`rtl/core/mosaic_ztso_snoop.sv`), three industry-standard 64-bit SoC bus tops (AMBA AXI4, TileLink TL-UH/TL-C, Wishbone B4 Pipelined), five foundry/process-node optimization packs, formal SBY proofs, and live Verilator end-to-end boot verification.

## Directory Layout

```text
products/w4_chimera_mpu/
├── Makefile                        # One-command lint, formal, sim-axi4, sim-wb, synth-bridges, verify
├── README.md                       # Quickstart & package map
├── DATASHEET.md                    # Pinout, bus protocol specs, SKU/node matrix, §10.3 attribution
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
# Run complete verification gate (lint + formal + live AXI4/WB sims + Yosys synth)
make -C products/w4_chimera_mpu verify

# Or run individual gates:
make -C products/w4_chimera_mpu lint
make -C products/w4_chimera_mpu formal
make -C products/w4_chimera_mpu sim-axi4
make -C products/w4_chimera_mpu sim-wb
make -C products/w4_chimera_mpu synth-bridges
```

See [`DATASHEET.md`](DATASHEET.md) for the complete pinout, bus protocol specification, SKU and process-node matrix, measured synthesis telemetry, and `docs/validation-plan.md` §10.3 honesty boundaries.
