# MosaicRV `W4-Chimera-MPU` (`MR-MPU-H`) — First Formal Product Package

**`W4-Chimera-MPU`** is MosaicRV's **default flagship** standalone 4-wide full-RVA23U64 + RVA23S64 + **RV64 `H`-extension** + mandatory RVV 1.0 (`VLEN=128`, `ELEN=64`) OS-capable application and embedded MPU product package (with optional parameterized **`W4-Chimera-MPU-SMT` (`SMT_THREADS=2`)** in Wave 16A, and recursive pairwise **`W2 Pod` (`2×W1↔W2`)** & **`W4 Pod` (`2×W2↔W4`)** manifests under [`config/`](config/w2_pod_2xw1.json)). Beyond lightweight hardware WebAssembly (which serves MCU/IoT `W2 Pod` and OCI/WASI containers), `W4-Chimera-MPU` integrates canonical `rtl/core/mosaic_core.sv` (`VEC_ENABLE=1`, zero duplicated core RTL, full 128-bit `Zacas` `amocas.q`, 2-stage `PIPE_RENAME` w/ RAT Zero/Move-Elimination, 256-entry Store-Set MDP, asymmetric `3 LSU (2L+1S)`, 11-stage split scalar `mosaic_fpu`, and two-stage `Sv39x4` Hypervisor MMU) together with the formally proved dynamic `Ztso` snoop-violation replay engine (`rtl/core/mosaic_ztso_snoop.sv`) and **Project Chimera v2** (`R01` multi-personality frontend targeting **QEMU-TCG DBT**, **KVM virtualization**, and **Docker/OCI `eBPF` + Wasm** workloads), alongside Wave 14A–15B silicon & high-Fmax closures (**Context Flash-Invalidate Zero-Wait `1RW` SRAM Tile-L0 + Hard-DTCM @ `494.6 MHz` R2R N45**, **Pipelined Inline Chimera v2 Frontend `mosaic_chimera_v2_fe` @ `289.9 MHz` N45** & symmetric swappable `1+1`/`2+2` **`mosaic_chimera_pod_fe`**, and **No-FP64-Array `II=1` `1×/2×128b` Pipelined RVV 1.0 + Wasm `v128` VPU `mosaic_vpu_pipe128` @ `569.8 MHz` N45 / `-47.5%..-55.7%` area**), three industry-standard 64-bit SoC bus tops (AMBA AXI4, TileLink TL-UH/TL-C, Wishbone B4 Pipelined), **six foundry/process-node optimization packs** (led by **`IHP SG13G2`** Primary 7-metal and **`IHP SG13CMOS5L`** Secondary 5-metal pure CMOS), **`25/25` 0-DRC & 0-Hold (`>= +0.164 ns` 130nm / `+0.061 ns` 45nm) 4-PDK OpenROAD P&R macros** (including **`IHP SG13G2` `311.0–485.2 MHz`**, 5-metal **`IHP SG13CMOS5L` `316.9–343.6 MHz`**, archived **`Sky130HD` `242.2–365.6 MHz`**, and the **first assembled full 5-stage RV64IM+Zicsr core + Wishbone B4 master `w1_mosaic_mcu_wb_macro`** at **`217.4 / 216.3 / 723.1 / 104.7 MHz`** across all 4 PDKs in `28.1 MB <= 29 MB`), and a **Sipeed Tang Mega 138K (`GW5AST-LV138FPG676A`)** bare-metal FPGA SoC.

![MosaicRV W4-Chimera-MPU Microarchitecture Block Diagram](diagrams/w4_chimera_mpu_architecture.svg)

## Verified Wave 16A Headline Telemetry (`docs/validation-plan.md` §10.3)

| Metric Category | Measured Result (Directly Verified on Repository) | Report / Artifact |
| :--- | :--- | :--- |
| **Native RVA23 / RV64GC Performance** | **`W4-Chimera-MPU-STD`**: **`9.16–9.17 CM/MHz`** *(internal `-DITERATIONS=1`)*, **`3.39 DM/MHz`**, `0.83` `fp_vec`, `1.21` `stress`<br>**`W4-Chimera-MPU-N1`**: **`9.17 CM/MHz`**, **`3.39 DM/MHz`**, `0.92` `fp_vec`, `1.22` `stress` (`ZERO QEMU`, Spike-golden, `0` regressions) | [`Wave 15A`](../../results/reports/wave15a-sky130-240mhz-vpu-nofp64-rename2-lsu3-verification.md) & [`Wave 16A`](../../results/reports/wave16a-chimera-os-smt-verification.md) |
| **SKU-Locked Product Regressions, KVM `H`-Ext & 4-ELF Boots (Wave 16A)** | `scripts/gen_product_manifest.py` + `-DW4_ENFORCE_SKU_GEOM` elaborates true 4-wide `W4_STD`, `W4_N1` & **`W4_SMT` (`SMT_THREADS=2`)**; **`6/6` AXI4** (incl. live **KVM `H`-ext `M→HS→hsv.d/hlv.d→VS→VSEIP→VS ecall VM-Exit`**, `1,024c`, `proto_err=0`) + `5/5` Wishbone PASS on both `W4_STD` & `W4_N1`; **`4/4` real ELFs PASS vs. Spike on `W4_STD` AXI4** (`coremark_perf_rva23` `2.370`, `dhrystone_rva23` `1.833`, `fp_vec` `0.735`, **`wasm_sw_interp_rv64gc` `1.348` whole / `1.975` kernel IPC**); live **`W4_SMT`** passes `420c`, `1,214` agg commits (`542` H0 + `672` H1), `3` live `SCALAR→SMT→BORROW→SMT` switches, `0` traps | [`Wave 16A Report`](../../results/reports/wave16a-chimera-os-smt-verification.md) |
| **Wave 16B & Chimera v2.5 Horizontal Wasm + KVM/QEMU/Docker** | Live `Vmosaic_chimera_v25_fe` (`4W`, 4-way 1R1W `Peek-15->Emit-4` Uop-Cache + 8-gate bijective XOR hash + `p_cmp_br_fuse_c` + 8-Win stack): **`6.4530` (`512-UOC`) / `6.1999 CM/MHz` (`256-UOC`)** (**`70.4%` / `67.7%`** of bare Native RVA23, **`11.15×`** vs `Millillion/wasmetal` `0.5785`, **`70.6×`** vs compiled `-O3` SW interp `0.0914`) & **`2.1737 DMIPS/MHz`** (**`11.90×`** vs `wasmetal`) on identical frozen W3C `.wasm` binaries (`0.423` µops/Wasm); `71/71` `tb_chimera_v25_features` (KVM VMID/ASID, I10, SMC/`Ztso`, fail-closed live 66b I08) + `12/12` SBY PASS; `32/32` 4-PDK buffered synth (`228.2–233.6 kGE` N45 @ **`284.6–287.4 MHz`**, `61.1–71.9 MHz` 130nm SG13G2/5L, `33–45 KiB` SRAM vs `188.3 KiB` `wasmetal` = **`30.5×–43.0×`** real-time CM!) | [`Wave 16B Report`](../../results/reports/wave16b-wasm-hw-horizontal-comparison-verification.md) |
| **Two-Tier Chimera v2 (`Wasm`, `eBPF`, `QEMU-TCG DBT`) & Core Complex** | Live `Vmosaic_chimera_v2_fe`: `5/5` Wasm benchmarks + `8/8` W3C narrow/grow spec tests (`12/12` vs. Node.js V8), **`26.64×` geomean vs. real compiled `-O3` RV64GC+B SW Wasm ELF** (`14.01×` vs. W14C analytical SW model); live **`tb_chimera_v2_os_packs`** (`214/214` checks across `ebpf_core_v1` `61` ops & `dbt_tso_assist_v1` `32` ops, `R16` tamper rejected); core-integrated **`w4_chimera_v2_complex_top`** PASS (`412c`, `ztso_couple=0->3->0`, `duc_hits=1`, `smc_inv=5->7`, `oob_traps=1`) | [`Wave 16A Report`](../../results/reports/wave16a-chimera-os-smt-verification.md) |
| **Recursive Pairwise Pods (`W2 Pod` & `W4 Pod`)** | Live `tb_pod_fusion_w2_w4` (`10/10` PASS): **`W2 Pod` `1.877×`** (`1.64` IPC, `+15.5%` co-steer), **`W4 Pod` `1.595×`** (`2.34` IPC, `+54.0%` co-steer, `40` joint LSQ fwd, `39` dual-bank `pa[6]` L0 hits); symmetric **`tb_chimera_pod_fe`** PASS: live bidirectional `S0↔S1` RV↔Wasm role-swap (`0` stalls/`0` leaks, `2/2+2/2` OOB trapped) + `5/5` Fused Wasm (**`2.04×` W2 / `1.72×` W4**); **`8/8` new Pod SBY PASS (`2/2` mutants KILLED)** | [`Wave 15B Report`](../../results/reports/wave15b-w2-w4-pod-fusion-ihp-sg13cmos5l-fullcore-pnr-verification.md) |
| **Hardware WebAssembly (Chimera v2)** | Live `Vmosaic_chimera_v2_fe` (`5/5` W3C `.wasm` benchmarks + **`8/8` narrow load/store & `memory.size`/`memory.grow` W3C spec tests**, `12/12` standard `.wasm` bit-exact vs. **Node.js `v26.13.1` V8**; `2/2` + post-grow `192 KiB` OOB blocked; `4/4` SBY PASS + mutant KILLED); analytical W4OoO/SW-model 4-way: **`14.01×`** vs SW model / **`3.78×`** vs in-order model @ `289.9 MHz` N45 | [`Wave 14C`](../../results/reports/wave14c-fmax-closure-perbus-pnr-docs-verification.md) & [`Wave 15C`](../../results/reports/wave15c-silicon-hardening-verification.md) |
| **No-FP64-Array `1×/2×128b` VPU, Split FPU & Flash-Inv Tile-L0** | `mosaic_vpu_pipe128`: **`L1 175.3 kGE @ 569.8 MHz` (`MODE=1`, `-47.5%` area) / `148.8 kGE @ 547.0 MHz` (`MODE=0`, `-55.5%`) N45**, **`L2 307.5 / 281.1 kGE @ 509.7 / 549.1 MHz` N45 (`-51.6%..-55.7%`)**, **`1,430/1,430` PASS**; scalar `mosaic_fp_unit` **`645.2 MHz` N45 (`2.49×`)**, **`432/432` FPU PASS**; `4`-bank Flash-Inv Tile-L0 **`494.6 MHz` R2R N45 (`+65.7%`, `8` SRAMs, `4/4` SBY PASS)** | [`Wave 15A Report`](../../results/reports/wave15a-sky130-240mhz-vpu-nofp64-rename2-lsu3-verification.md) |
| **4-PDK `25/25` 0-DRC & 0-Hold P&R (incl. Full W1 Core)** | **`25/25` 0-DRC & 0-Hold** OpenROAD + OpenRCX SPEF post-route macros (`28.1 MB <= 29 MB`, zero SDC cheating): **`IHP SG13G2` (`9/9`, 7M):** `311.0–485.2 MHz` + W1 core **`217.4 MHz`**; **`IHP SG13CMOS5L` (`6/6`, strictly 5M `M1–M4+TM1`):** **`316.9–343.6 MHz`** + W1 core **`216.3 MHz`**; **`Nangate45` (`1/1`):** W1 core **`723.1 MHz`** (`+0.061 ns` hold); **`Sky130HD` (`9/9`, backup validation / future low-power track):** `242.2–365.6 MHz` archive + W1 core **`104.7 MHz`** (`tb_w1_mosaic_mcu_wb` `119/119` bit-exact) | [`pnr/README.md`](pnr/README.md) |
| **Sipeed Tang Mega 138K FPGA SoC** | Live `sim` on canonical `w4_chimera_mpu_wishbone_top` (`74,068` cyc, `6/6` commands, `0` framing errs) + real Gowin GW5A `synth` of compact `mosaic_bringup_core` + full 4-wide Chimera v2 Wasm MMIO (`63.80%` LUT4+ALU, `15.00%` BSRAM, `0%` DSP) | [`fpga/tang_mega_138k/README.md`](fpga/tang_mega_138k/README.md) |
| **Formal Proofs & Live AXI4 ELF Boots** | **`40/40` SBY tasks PASS (`7/7` formal + `13/13` rename mutants KILLED)** incl. `10/10` bus SBY (`W4_AXI4_MUTANT_DROP_VALID_HOLD` KILLED); `3/3` compiled RVA23/RVV ELFs (`coremark_perf_rva23.elf` `8.1551 CM/MHz`, `dhrystone_rva23.elf`, `fp_vec_bench_rv64gcv.elf`) boot over AXI4 (`proto_err=0`) | [`DATASHEET.md`](DATASHEET.md) |

![Project Chimera v2 Hardware WebAssembly Pipeline](diagrams/chimera_v2_wasm_pipeline.svg)

## Directory Layout

```text
products/w4_chimera_mpu/
├── Makefile                        # One-command lint, formal, sim-axi4, sim-wb, synth-bridges, verify
├── README.md                       # Quickstart, verified Wave 15B summary & package map
├── DATASHEET.md                    # Pinout, bus protocol specs, SKU/node matrix, §10.3 attribution
├── diagrams/
│   ├── w4_chimera_mpu_architecture.svg   # Full W4-Chimera-MPU microarchitecture & SoC bus block diagram
│   ├── chimera_v2_wasm_pipeline.svg      # Chimera v2 hardware WebAssembly pipeline & 4-way evaluation
│   ├── chimera_v2_wasm_coremark_dhrystone_comparison.svg # Wave 16B/v2.5 same-binary W3C CoreMark/Dhrystone chart
│   ├── chimera_v2_wasm_silicon_pareto.svg # Wave 16B/v2.5 same-PDK 4-target silicon & literature Pareto chart
│   └── mosaicrv_spectrum_overview.svg    # Full Power-of-2 MosaicRV product spectrum & IHP-first scaling curve
├── config/
│   ├── w4_chimera_mpu_std.json     # SKU_STANDARD (1-lane 128b VPU, ROB=128, LQ=32, SQ=24, 64K/64K L1)
│   ├── w4_chimera_mpu_n1.json      # SKU_N1 (2-lane 128b VPU, ROB=128, LQ=32, SQ=24, 64K/64K L1)
│   ├── w4_chimera_mpu_smt.json     # SKU_SMT (Optional 2-Thread Adaptive SMT, PRF=192, 2xFPU, SMT_THREADS=2)
│   ├── w2_pod_2xw1.json            # MCU-Trimmed Lean W2 Pod (2xW1 <-> W2, 1+1 Chimera Wasm, Window 1 MPW)
│   └── w4_pod_2xw2.json            # W4 Pod (2xW2 <-> W4, 2+2 Chimera Wasm, Window 2 MPW)
├── rtl/
│   ├── w4_chimera_mpu_pkg.sv       # Product ID, SKU (STD/N1/SMT)/Node enums, bus types & constants
│   ├── w4_chimera_mpu_top.sv       # Canonical core top (mosaic_core VEC_ENABLE=1 + live mosaic_ztso_snoop)
│   ├── w4_chimera_v2_complex_top.sv # Core-integrated W4 + Chimera v2 FE (MMIO, Ztso coupling, SMC snoop)
│   └── w4_chimera_mpu_smt_top.sv   # Optional 2-Thread Adaptive SMT top (wraps canonical mosaic_smt_core)
├── bus/
│   ├── w4_chimera_mpu_axi4_bridge.sv      # 64-bit AMBA AXI4 Master bridge (ID_W=4, LOCK, WSTRB, RESP)
│   ├── w4_chimera_mpu_axi4_top.sv         # Full AXI4 product top + snoop sideband + IRQ + RVFI
│   ├── w4_chimera_mpu_tilelink_bridge.sv  # 64-bit TileLink TL-UH/TL-C bridge (A/B/C/D/E, B-Probe->Ztso)
│   ├── w4_chimera_mpu_tilelink_top.sv     # Full TileLink TL-C product top
│   ├── w4_chimera_mpu_wishbone_bridge.sv  # 64-bit Wishbone B4 Pipelined Master bridge
│   └── w4_chimera_mpu_wishbone_top.sv     # Full Wishbone B4 product top (open-silicon Caravel/OpenLane ready)
├── nodes/
│   ├── ihp_sg13g2/                 # Primary 130nm 7M IHP SG13G2 SRAM/ICG wrappers, 300 MHz SDC, ORFS config
│   ├── ihp_sg13cmos5l/             # Secondary 130nm 5M pure CMOS IHP SG13CMOS5L SRAM/ICG wrappers & ORFS config
│   ├── nangate45/                  # Nangate45 45nm SRAM/ICG wrappers, 900 MHz SDC, ORFS config
│   ├── sky130hd/                   # SkyWater 130nm HD SRAM/ICG wrappers (backup ~100 MHz val / future low-power)
│   ├── foundry_28nm_12nm/          # 28nm/12nm SECDED ECC+MBIST+SLP/SD SRAM, ICG, SDCs, UPF
│   └── foundry_5nm_3nm/            # 5nm/3nm dual-rail SECDED+redundancy SRAM, ICG, 3.0 GHz SDC, UPF
├── pnr/
│   ├── README.md                   # 4-PDK 0-DRC/0-Hold P&R report (25/25 macros incl. full W1 RV64IM core)
│   ├── ihp_sg13g2/                 # IHP 130nm 7M SG13G2 (1.20V) 9/9 0-DRC/0-Hold OpenROAD + OpenRCX
│   ├── ihp_sg13cmos5l/             # IHP 130nm 5M SG13CMOS5L (1.20V, M1-M4+TM1) 6/6 0-DRC/0-Hold OpenROAD + OpenRCX
│   ├── nangate45/                  # Nangate45 45nm (1.10V) 1/1 0-DRC/0-Hold full W1 core (723.1 MHz)
│   ├── sky130hd/                   # SkyWater 130nm HD (1.80V) 9/9 0-DRC/0-Hold (8 W15A archive + 104.7 MHz W1 val)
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

See [`DATASHEET.md`](DATASHEET.md) for the complete pinout, bus protocol specification, SKU and process-node matrix, measured synthesis/P&R/FPGA telemetry, and `docs/validation-plan.md` §10.3 honesty boundaries, [`pnr/README.md`](pnr/README.md) for the 4-PDK `25/25` 0-DRC P&R deliverables, and [`fpga/tang_mega_138k/README.md`](fpga/tang_mega_138k/README.md) for the Tang Mega 138K FPGA target.
