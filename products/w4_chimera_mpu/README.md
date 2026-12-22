# MosaicRV `W4-Chimera-MPU` (`MR-MPU-H`) — First Formal Product Package

**`W4-Chimera-MPU`** is MosaicRV's **default flagship** standalone 4-wide full-RVA23U64 + RVA23S64 + **RV64 `H`-extension** + mandatory RVV 1.0 (`VLEN=128`, `ELEN=64`) OS-capable application and embedded MPU product package spanning **`W4_STD_PROD`**, **`W4_130NM`**, **`W4_STD`**, **`W4_N1`**, and **`W4_SMT` (`SMT_THREADS=2`)**, together with the unified **`1..8`-core `w4_cluster_top`** SoC cluster ([`cluster/README.md`](cluster/README.md)) and hardware-fused Dual-W2 **`W4 Pod` (`rtl/w4_pod_top.sv`)** / **`W2 Pod`** manifests under [`config/`](config/w2_pod_2xw1.json) and [`sku/`](sku/w4_chimera_mpu_std_prod.json). Beyond lightweight hardware WebAssembly (which serves MCU/IoT `W2 Pod` and OCI/WASI containers), `W4-Chimera-MPU` integrates canonical `rtl/core/backend/mosaic_core.sv` (`VEC_ENABLE=1`, zero duplicated core RTL, hybrid 4 KiB / 16 KiB `PG16K` `Sv48`/`Sv48x4` virtualization + `Svadu`/`Svvptc`, `Smepmp`, `Zkr` + NIST-exact `Zvkng`, memory-backed `Zicfilp`/`Zicfiss`, full 128-bit `Zacas` `amocas.q`, 2-stage `PIPE_RENAME` w/ RAT Zero/Move-Elimination, 256-entry Store-Set MDP, asymmetric `3 LSU (2L+1S)`, and 11-stage split scalar `mosaic_fpu`) together with the formally proved dynamic `Ztso` snoop-violation replay engine (`rtl/core/lsu_cache/mosaic_ztso_snoop.sv`) and **Project Chimera v2 / v2.5** (`R01`-clean virtual-memory fetch `mosaic_chimera_vm_fetch` + speculatively renamed `mosaic_aux6_rename` targeting **DBT**, **`H`-ext virtualization**, and **Docker/OCI `eBPF` + Wasm** workloads), three industry-standard 64-bit SoC bus tops (AMBA AXI4 w/ 8-beat 64B `INCR`, TileLink TL-UH/TL-C w/ 8-beat `size=6`, Wishbone B4 Pipelined), **eight foundry process-node integration packs** (`ihp_sg13g2`, `ihp_sg13cmos5l`, `nangate45`, `sky130hd`, `foundry_40nm`, `foundry_22nm`, `foundry_28nm_12nm`, `foundry_5nm_3nm`), **`33/33` 0-DRC & 0-Hold OpenROAD + OpenRCX SPEF post-route P&R macros** (**`25/25` Wave 15B** 4-PDK macros + **`8/8` Wave 22** cluster/SoC macros in [`pnr/wave22_cluster_macros/`](pnr/wave22_cluster_macros/PNR_SIGNOFF.md)), and a **Sipeed Tang Mega 138K (`GW5AST-LV138FPG676A`)** bare-metal FPGA SoC.

![MosaicRV W4-Chimera-MPU Microarchitecture Block Diagram](diagrams/w4_chimera_mpu_architecture.svg)

## Verified Waves 15A–23 Headline Telemetry (`docs/validation-plan.md` §10.3)

| Metric Category | Measured Result (Directly Verified on Repository) | Report / Artifact |
| :--- | :--- | :--- |
| **Native RVA23 / RV64GC Performance** | **`W4-Chimera-MPU-STD`**: **`9.16–9.17 CM/MHz`** *(internal `-DITERATIONS=1`)*, **`3.39 DM/MHz`**, `0.83` `fp_vec`, `1.21` `stress`<br>**`W4-Chimera-MPU-N1`**: **`9.17 CM/MHz`**, **`3.39 DM/MHz`**, `0.92` `fp_vec`, `1.22` `stress` (`ZERO QEMU`, Spike-golden, `0` regressions) | [`Wave 15A`](../../results/reports/wave15a-sky130-240mhz-vpu-nofp64-rename2-lsu3-verification.md) & [`Wave 20B`](../../results/reports/wave20b-multinode-ppa-and-year-end-rtl-freeze.md) |
| **SKU-Locked Product Regressions, `H`-Ext Virt & 4-ELF Boots** | `scripts/gen_product_manifest.py` + `-DW4_ENFORCE_SKU_GEOM` elaborates true 4-wide `W4_STD_PROD`, `W4_130NM`, `W4_STD`, `W4_N1` & `W4_SMT` (`SMT_THREADS=2`); **`6/6` AXI4** (incl. 8-beat 64B `INCR` bursts + live **`H`-ext virtualization `M→HS→hsv.d/hlv.d→VS→VSEIP→VS ecall VM-Exit`**, `proto_err=0`) + `5/5` Wishbone PASS; **`4/4` real ELFs PASS vs. Spike on `W4_STD_PROD` / `W4_130NM` / `W4_STD` AXI4** (`coremark_perf_rva23`, `dhrystone_rva23`, `fp_vec_bench_rv64gcv`, `wasm_sw_interp_rv64gc`) | [`Wave 20B`](../../results/reports/wave20b-multinode-ppa-and-year-end-rtl-freeze.md) & [`Wave 21`](../../results/reports/wave21-industrial-cluster-pod-moxor-l2-verification.md) |
| **Wave 21–23 `1..8`-Core Cluster, Dual-W2 `W4 Pod` & `MoXOR-L2`** | Unified **`w4_cluster_top`** (`1/2/4/6[3-Pod]/8` cores, `lint-cluster 6/6`, `2C/2B 38/38`, `6C/4B 52/52`) with `MoXOR-L2` (`Star-XOR` + `MoXOR-RAS` 256b MBU failover + `PRCT+SLO`), `ACLINT`/`PLIC`/`AIA APLIC+IMSIC`/`JTAG-DM`/`UART16550`/`VirtIO-MMIO v2`; Dual-W2 **`w4_pod_top`** (`tb_w4_pod_elf`: `11.61 CM/MHz` SPLIT, `7.85 CM/MHz` FUSED, `5/5` DCLS `D=2` `0` escaped stores); live **16KB-Sv48 SMP OS bring-up** (`tb_w22_os_cluster_boot` **`31/31 PASS`**, `172,503` cyc) | [`cluster/README.md`](cluster/README.md) & [`cluster/OS_BRINGUP.md`](cluster/OS_BRINGUP.md) |
| **Wave 22/23 Full-Stack Security, MMU, Crypto, CFI & Audit Closure** | Live **`tb_w22_core_fullstack` `95/95 PASS`** (`0` FAIL): hybrid 4KB/16KB `V=1` TLB64 (`hcfg_mmu`/`HFENCE`), dirty-L1D cached-PTE `sd→Svadu` + sibling-PTE coherence (no `cbo.flush`), `Smepmp` defense-in-depth, `Zkr` + NIST-exact `Zvkng` (AES/GCM/SHA-256), `Zicfiss` bare-mode PMP & real SS-PTE checks, `Zicfilp` sync-trap `MPELP`/`SPELP` + `medeleg[18]` delegation, speculative `mosaic_aux6_rename` chains + rollback, and Sv48/16KB uncached MMIO ordering; **`tb_mmu_sv48_pg16k_pmp` `9/9 PASS`** | [`Wave 22 Report`](../../results/reports/wave22-hybrid-16kb-virt-chimera-vm-smt-os-pnr-verification.md) |
| **Wave 23 Cluster UVM (`sim/uvm/cluster`) & Formal Signoff** | IEEE 1800.2 Verilator `5.052` Cluster UVM: **`108` seeds, `6,494` txns, `14,592` checks, `239/239 = 100.00%` coverage, `0` UVM_ERROR, `532,265` active SVA evals (`1,243,071` monitor ticks), `6/6` probes + `4/4` real compile-time RTL mutants KILLED**; cumulative Wave 21+22 SymbiYosys formal: **`105/105 PASS` w/ `44/44` mutants KILLED** | [`sim/uvm/cluster/`](../../sim/uvm/cluster/cluster_uvm_coverage.json) |
| **Wave 16B & Chimera v2.5 Horizontal Wasm + `H`-Ext/DBT/Docker** | Live `Vmosaic_chimera_v25_fe` (`4W`, 4-way 1R1W `Peek-15->Emit-4` Uop-Cache w/ 14-bit `VMID`, 8-gate bijective XOR hash, `p_cmp_br_fuse_c`, 8-Win stack): **`6.4530` (`512-UOC`) / `6.1999 CM/MHz` (`256-UOC`)** (`11.15×` vs `Millillion/wasmetal`, `70.6×` vs compiled `-O3` SW interp) & **`2.1737 DMIPS/MHz`**; `71/71` `tb_chimera_v25_features` + `tb_chimera_v25_vm_container` `7/7` (`137` checks) + `12/12` SBY PASS | [`Wave 16B Report`](../../results/reports/wave16b-wasm-hw-horizontal-comparison-verification.md) |
| **33/33 OpenROAD + OpenRCX SPEF 0-DRC/0-Hold P&R & Wave 22 3-Corner STA** | **`33/33` committed P&R macros**: **`25/25` W15B** (`IHP SG13G2` `9/9`, `IHP SG13CMOS5L` `6/6`, `Nangate45` `1/1`, `Sky130HD` `9/9`, incl. full W1 core `217.4/216.3/723.1/104.7 MHz`) + **`8/8` W22 cluster/SoC macros** (`mosaic_coh_sentinel` `421.4/1,228.5 MHz`, `mosaic_aclint` `361.7/1,109.9 MHz`, `mosaic_cluster_xver_ras` `232.3/754.1 MHz`, `mosaic_l2_xor_comp` `227.7/861.3 MHz`). Honest Wave 22 3-corner STA targets deferred to Wave 25: `mosaic_dispatch` (`38.5 MHz` SG13 SS), `mosaic_vec_crypto` (`279.3 MHz` N45 single-stage `in->reg`), flat 64-ent FF-CAM `mosaic_tlb`+`ptw2`+`ptw`+`pmp` (`21.1 MHz` SG13 SS -> L1+SRAM L2-STLB) | [`pnr/README.md`](pnr/README.md) & [`Wave 22 Report`](../../results/reports/wave22-hybrid-16kb-virt-chimera-vm-smt-os-pnr-verification.md) |
| **Sipeed Tang Mega 138K FPGA SoC** | Live `sim` on canonical `w4_chimera_mpu_wishbone_top` (`74,068` cyc, `6/6` commands, `0` framing errs) + real Gowin GW5A `synth` of compact `mosaic_bringup_core` + full 4-wide Chimera v2 Wasm MMIO (`63.80%` LUT4+ALU, `15.00%` BSRAM, `0%` DSP) | [`fpga/tang_mega_138k/README.md`](fpga/tang_mega_138k/README.md) |

![Project Chimera v2 Hardware WebAssembly Pipeline](diagrams/chimera_v2_wasm_pipeline.svg)

## Directory Layout

```text
products/w4_chimera_mpu/
├── Makefile                        # One-command lint, lint-cluster, formal, sim-axi4/wb/cluster, verify
├── README.md                       # Quickstart, verified Waves 15A-23 summary & package map
├── DATASHEET.md                    # Pinout, bus protocol specs, SKU/node matrix, §10.3 attribution
├── cluster/                        # Parameterized 1..8C w4_cluster_top, README.md & OS_BRINGUP.md
├── diagrams/
│   ├── w4_chimera_mpu_architecture.svg   # Full W4-Chimera-MPU microarchitecture & SoC bus block diagram
│   ├── chimera_v2_wasm_pipeline.svg      # Chimera v2 hardware WebAssembly pipeline & 4-way evaluation
│   ├── chimera_v2_wasm_coremark_dhrystone_comparison.svg # Wave 16B/v2.5 same-binary W3C CoreMark/Dhrystone chart
│   ├── chimera_v2_wasm_silicon_pareto.svg # Wave 16B/v2.5 same-PDK 4-target silicon & literature Pareto chart
│   └── mosaicrv_spectrum_overview.svg    # Full Power-of-2 MosaicRV product spectrum & IHP-first scaling curve
├── sku/
│   ├── w4_chimera_mpu_std_prod.json # W4_STD_PROD production-balanced flagship SKU (GENERATE_UNCONV=0, sync fe_lbuf)
│   └── w4_chimera_mpu_130nm.json   # W4_130NM 130nm silicon-budget SKU
├── config/
│   ├── w4_chimera_mpu_std.json     # SKU_STANDARD (1-lane 128b VPU, ROB=128, LQ=32, SQ=24, 64K/64K L1)
│   ├── w4_chimera_mpu_n1.json      # SKU_N1 (2-lane 128b VPU, ROB=128, LQ=32, SQ=24, 64K/64K L1)
│   ├── w4_chimera_mpu_smt.json     # SKU_SMT (Optional 2-Thread Adaptive SMT, PRF=192, 2xFPU, SMT_THREADS=2)
│   ├── w2_pod_2xw1.json            # MCU-Trimmed Lean W2 Pod (2xW1 <-> W2, 1+1 Chimera Wasm)
│   └── w4_pod_2xw2.json            # W4 Pod (2xW2 <-> W4, 2+2 Chimera Wasm)
├── rtl/
│   ├── w4_chimera_mpu_pkg.sv       # Product ID, SKU/Node enums, bus types & constants
│   ├── w4_chimera_mpu_top.sv       # Canonical core top (mosaic_core VEC_ENABLE=1 + live mosaic_ztso_snoop)
│   ├── w4_pod_top.sv               # True Dual-W2 W4 Pod (SPLIT / FUSED / LOCKSTEP D=2, 0 escaped stores)
│   ├── w4_chimera_v2_complex_top.sv # Core-integrated W4 + Chimera v2 FE (MMIO, Ztso coupling, SMC snoop)
│   └── w4_chimera_mpu_smt_top.sv   # Optional 2-Thread Adaptive SMT top (wraps canonical mosaic_smt_core)
├── bus/
│   ├── w4_chimera_mpu_axi4_bridge.sv      # 64-bit AMBA AXI4 Master bridge (ID_W=4, 8-beat INCR, LOCK, ARCACHE/ARPROT)
│   ├── w4_chimera_mpu_axi4_top.sv         # Full AXI4 product top + snoop sideband + IRQ + RVFI
│   ├── w4_chimera_mpu_tilelink_bridge.sv  # 64-bit TileLink TL-UH/TL-C bridge (A/B/C/D/E, 8-beat size=6, B-Probe->Ztso)
│   ├── w4_chimera_mpu_tilelink_top.sv     # Full TileLink TL-C product top
│   ├── w4_chimera_mpu_wishbone_bridge.sv  # 64-bit Wishbone B4 Pipelined Master bridge
│   └── w4_chimera_mpu_wishbone_top.sv     # Full Wishbone B4 product top (open-silicon Caravel/OpenLane ready)
├── nodes/                          # 8 foundry node packs (ihp_sg13g2, ihp_sg13cmos5l, nangate45, sky130hd,
│   ├── ihp_sg13g2/                 #   foundry_40nm, foundry_22nm, foundry_28nm_12nm, foundry_5nm_3nm)
│   ├── ihp_sg13cmos5l/             # Secondary 130nm 5M pure CMOS IHP SG13CMOS5L SRAM/ICG wrappers & ORFS config
│   ├── nangate45/                  # Nangate45 45nm SRAM/ICG wrappers, 900 MHz SDC, ORFS config
│   ├── sky130hd/                   # SkyWater 130nm HD SRAM/ICG wrappers (backup ~100 MHz val / future low-power)
│   ├── foundry_40nm/               # Neutral 40nm SRAM, ICG & SDC integration pack
│   ├── foundry_22nm/               # Neutral 22nm SRAM, ICG & SDC integration pack
│   ├── foundry_28nm_12nm/          # 28nm/12nm SECDED ECC+MBIST+SLP/SD SRAM, ICG, SDCs, UPF
│   └── foundry_5nm_3nm/            # 5nm/3nm dual-rail SECDED+redundancy SRAM, ICG, 3.0 GHz SDC, UPF
├── pnr/
│   ├── README.md                   # 33/33 0-DRC/0-Hold P&R report (25/25 W15B + 8/8 W22 cluster macros)
│   ├── ihp_sg13g2/                 # IHP 130nm 7M SG13G2 (1.20V) 9/9 0-DRC/0-Hold OpenROAD + OpenRCX
│   ├── ihp_sg13cmos5l/             # IHP 130nm 5M SG13CMOS5L (1.20V, M1-M4+TM1) 6/6 0-DRC/0-Hold OpenROAD + OpenRCX
│   ├── nangate45/                  # Nangate45 45nm (1.10V) 1/1 0-DRC/0-Hold full W1 core (723.1 MHz)
│   ├── sky130hd/                   # SkyWater 130nm HD (1.80V) 9/9 0-DRC/0-Hold (8 W15A archive + 104.7 MHz W1 val)
│   ├── wave22_cluster_macros/      # Wave 22 8/8 0-DRC/0-Hold/SPEF cluster & SoC macros (SG13G2 + Nangate45)
│   └── rtl/                        # w1_mosaic_mcu_wb_macro.sv (5-stg RV64IM+WB core) & tb_w1_mosaic_mcu_wb.cpp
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
# Run complete SKU-locked product verification gate (SKU=W4_STD default, W4_N1, or W4_SMT)
make -C products/w4_chimera_mpu SKU=W4_STD verify
make -C products/w4_chimera_mpu SKU=W4_STD sim-chimera-complex
make -C products/w4_chimera_mpu SKU=W4_N1 lint sim-axi4 sim-wb
make -C products/w4_chimera_mpu sim-smt

# Or run individual product gates:
make -C products/w4_chimera_mpu lint
make -C products/w4_chimera_mpu formal
make -C products/w4_chimera_mpu sim-axi4
make -C products/w4_chimera_mpu sim-elf-axi4
make -C products/w4_chimera_mpu sim-wb
make -C products/w4_chimera_mpu synth-bridges

# Simulate & synthesize the Sipeed Tang Mega 138K bare-metal UART + Wasm FPGA SoC:
make -C products/w4_chimera_mpu/fpga/tang_mega_138k lint sim synth

# Re-run 4-PDK OpenROAD P&R suites (requires yosys+slang & openroad/orfs:latest):
./products/w4_chimera_mpu/pnr/ihp_sg13g2/run_pnr.sh
./products/w4_chimera_mpu/pnr/ihp_sg13cmos5l/run_pnr.sh
./products/w4_chimera_mpu/pnr/nangate45/run_pnr.sh
./products/w4_chimera_mpu/pnr/sky130hd/run_pnr.sh
```

See [`DATASHEET.md`](DATASHEET.md) for the complete pinout, bus protocol specification, SKU and 8-node process matrix, measured synthesis/P&R/FPGA telemetry, and `docs/validation-plan.md` §10.3 honesty boundaries, [`cluster/README.md`](cluster/README.md) & [`cluster/OS_BRINGUP.md`](cluster/OS_BRINGUP.md) for the `1..8`-core `w4_cluster_top` and 16KB SMP OS bring-up flow, [`pnr/README.md`](pnr/README.md) for the `33/33` 0-DRC OpenROAD+SPEF P&R deliverables, and [`fpga/tang_mega_138k/README.md`](fpga/tang_mega_138k/README.md) for the Tang Mega 138K FPGA target.
