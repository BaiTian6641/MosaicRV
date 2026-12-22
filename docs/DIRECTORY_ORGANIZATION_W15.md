# MosaicRV W1.5 Lake Wingra v5.8 Directory Organization Guide

This guide documents the repository layout for **W1.5 `Lake Wingra` v5.8** (`feat/w15-v5.8-edge-hyperpio-linux`), providing a clear separation between synthesizable RTL domains, board-specific FPGA packages, ASIC PnR overrides, verification suites, dual `SymbiYosys` + `Lean 4` formal proofs, firmware/tooling, and canonical signoff receipts.

---

## 1. Top-Level W1.5 Asset Map

```text
.
├── docs/
│   ├── ARCHITECTURE_W15_V58.md                 # Full v5.8 SoC/Core/VPU/HyperPIO/Linux-RT architecture
│   ├── HYPERPIO_AND_EDGE_IOT_VERIFICATION.md   # HyperPIO v2.1 co-sim + Edge-IoT & Linux-RT receipts
│   ├── FORMAL_SBY_LEAN4_FRAMING_W15.md         # Dual SBY + Lean 4 pyramid, cutpoints & mutant-kill ledger
│   ├── DIRECTORY_ORGANIZATION_W15.md           # This directory map
│   └── ARCHITECTURE_W15_V57.md                 # Frozen v5.7 Chimera-Nano v3.2 baseline summary
├── formal/
│   └── lake_wingra_v58_lean/                   # Standalone zero-Mathlib Lean 4.19.0 unbounded proofs (51/51 PASS)
│       ├── lakefile.lean / lean-toolchain
│       ├── audit_axioms.py                     # Automated #print axioms CI gate (0 sorry, 0 ofReduceBool)
│       ├── FORMAL_FRAMING_LEDGER.md            # 4-Redline trust boundary & cutpoint correspondence ledger
│       └── LakeWingraV58/
│           ├── ChimeraRtAndStack.lean          # 24 theorems (K>=1 stack, upc exact-once, 2-part WCET)
│           ├── SandboxI08Sv39.lean             # 13 theorems (66b I08, 65b SP_BOUND, Sv39 + PMP P0-CORE-01)
│           ├── HyperPioRtContract.lean         # 14 theorems (open-drain, N-src PLIC, USB/Manchester/CRC)
│           └── AxiomAudit.lean                 # Automated axiom print target
├── tools/
│   ├── chimera/isa_oracles.py                  # R01 == 0 static governance scanner
│   └── vcu1525_pcie_bench/                     # Reusable VCU1525 PCIe Gen3 x4 + JTAG-AXI + SYSMONE4 bench
└── products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/
    ├── README.md                               # Quick-start index & reproducible commands
    ├── Makefile                                # Unified lint, sim, formal & synthesis targets
    ├── tang_console_138k_demo.gprj             # Gowin EDA project manifest
    ├── rtl/                                    # Synthesizable SystemVerilog RTL (strictly R01 == 0)
    ├── fpga/                                   # Board-specific FPGA wrappers, DTS, Tcl & XDC
    ├── pnr/                                    # 55 nm ICsprout55 ASIC overrides & PnR scripts
    ├── fw/                                     # BootROM, FreeRTOS 4-CSR extensions & SoC register headers
    ├── tools/                                  # Self-contained HyperPIO pioasm + .pio programs + bridges
    ├── verify/                                 # Verilator TBs & SymbiYosys formal suites
    └── results/                                # Canonical JSON signoff receipts, CSVs & charts
```

---

## 2. Detailed Domain Breakdown (`products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/`)

### 2.1 `rtl/` — Partitioned Synthesizable RTL (`R01 == 0`, `0` Latches, `0` `$div/$mod`)

| Subdirectory | Contents & Responsibility |
| :--- | :--- |
| `rtl/chimera_v32/` | `11` unified `Chimera v3.2` frontend modules (`mosaic_chimera_v32_pkg.sv`, `mosaic_chimera_v32_fe_top.sv`, `mosaic_slot0_hook_cam_v32.sv`, `mosaic_chimera_ucode_patch_ctrl_v32.sv`, `mosaic_chimera_dyn_engine_v32.sv`, `mosaic_chimera_elastic_q_v32.sv`, etc.), 0-byte synchronized with `feat/chimera-v32-unified`. |
| `rtl/mcu_core/` | `Lake Wingra` 1.5-issue core (`mcu_core_top.sv`, `mcu_if_stage.sv`, `mcu_id_rf_stage.sv`, `mcu_ex_stage.sv`, `mcu_lsu_1p5.sv`, `mcu_mmu_wrap.sv`, `mcu_csr_pmu_trap.sv`, `mcu_vpu_128.sv`, `mcu_fp_lane.sv`, `mcu_fp_divsqrt.sv`, `mcu_chimera_fe.sv`, `mcu_chimera_v32_nano_wrap.sv`, `mcu_l1d_cache_16k.sv`, `mcu_icache_32k.sv`, `mcu_bpu.sv`, `mcu_amo_alu.sv`). |
| `rtl/periph/hyperpio/` | Vendored Apache-2.0 `HyperPIO v2.1` core (`bus_pkg.sv`, `pio_core.sv`, `pio_fifo.sv`, `pio_sm.sv`, `tech_cdc_sync.sv`, `tech_icg.sv`, `NOTICE.md`), FPGA/ASIC portable `tech_sram_sp_portable.sv`, and native Wishbone bridge `tang_hyperpio_wb_bridge.sv`. |
| `rtl/linux_soc/` | Standard Linux / RT-Linux (`PREEMPT_RT`) peripherals: `w15_clint.sv` (`0x0200_0000`), `w15_plic.sv` (`0x0C00_0000`), and `w15_ns16550_wb.sv` (`0x1000_1000`). |
| `rtl/soc/` | SoC top-levels & interconnects (`tang_console_138k_soc_top.sv`, `tang_console_138k_v4_gowin_top.sv`, `tang_axi4_smart_hub.sv`, `tang_wb_interconnect.sv`) and legacy peripherals (`tang_uart_console.sv`, `tang_st7735s_spi_dma.sv`, `tang_ws2812_ctrl.sv`, `tang_gpio_btn_led.sv`, `tang_spi_flash.sv`, `tang_usb_cdc_soft.sv`). |
| `rtl/mem/` | Stage-0 BootROM, on-chip SRAM, XIP cache + stream prefetcher, L2 cache, and DDR3 CDC memory subsystem. |
| `rtl/rtl_sources.f` | Canonical ordered RTL filelist for `verilator`, `slang`, and `yosys read_slang`. |

### 2.2 `fpga/` & `pnr/` — Target-Specific Physical Implementation Packages

| Directory | Target Platform & Key Files |
| :--- | :--- |
| `fpga/tang_console_138k/` | Sipeed Tang Console 138K (`GW5AST-LV138B`, Gowin EDA `V1.9.11.03`) board manifest (`manifest.json`), `w15_v58_tang138k_linux_rt.dts`, and `synth_gowin_check.ys`. |
| `fpga/vcu1525_w15/` | Xilinx VCU1525 (`xcvu9p-fsgd2104-2L-e`) Lake Wingra v5.8 wrapper (`top_vcu1525_w15_v58.sv`), verified `C2` `4 GiB @ 2400 MT/s` Bank 46/47 DDR4 integration, mandatory `SYSMONE4` (`95/70/85 C`, `OVERTEMPSHUTDOWN Enable`) Tcl/XDC (`build_vcu1525_w15_v58.tcl`, `vcu1525_w15_v58.xdc`), `w15_v58_linux_rt.dts`, and `manifest.json`. |
| `pnr/icsprout55_v5_asic/` | 55 nm `ICsprout55` OpenROAD PnR scripts and hard-SRAM overrides (`rtl_asic_overrides/`), kept synced with core port changes and `R01 == 0` verified. |

### 2.3 `verify/`, `tools/`, `fw/`, and `results/`

| Directory | Contents |
| :--- | :--- |
| `verify/v58_edge_stress/` | Suite A: `tb_w15_v58_edge_gateway.cpp` (Multi-ISA + 128b VPU TinyML/DSP + Hook CAM + Extreme Corner Storm). |
| `verify/v58_hyperpio_co/` | Suite B: `tb_w15_v58_soc_hyperpio.cpp` (Full `tang_console_138k_soc_top` + HyperPIO v2.1 wire-level BFM co-sim). |
| `verify/v58_linux_rt/` | Suite C: `tb_w15_v58_linux_rt.cpp` (OpenSBI + `Sv39` Linux/RT-Linux `PREEMPT_RT` + lazy `VS` + Chimera containers). |
| `verify/formal_w15_v58/` | Layer 2 SBY proofs (`hyperpio_wb_bridge_v58.sby`, `w15_clint_plic_rt_v58.sby`, `w15_vpu_linux_chimera_iso_v58.sby`, `hyperpio_vendored_4invariants.sby`), `13/13` killed real-RTL mutants, `run_w15_v58_formal.py`, and `receipts_w15_v58_formal.json` (`100/100` combined SBY PASS). |
| `verify/v32_nano/` & `verify/formal_w15_*` | Preserved v5.7 Nano v3.2 (`267/267`) and v5.5/v5.6 regression & SBY formal suites (`71/71` tasks across `11` `.sby` files). |
| `tools/hyperpio/` | Self-contained `pioasm.py` assembler and `programs/*.pio` microcode sources. |
| `fw/` | BootROM, `fw/rtos/freertos_risc_v_chip_specific_extensions.h` (`4`-CSR `32 B` context switch), `soc_regs.h`, and Linux-RT/OpenSBI-lite firmware headers. |
| `results/signoff/v58/` | Canonical consolidated v5.8 signoff receipt `w15_v58_master_signoff.json`. |

---

## 3. Governance & Clean-Tree Hygiene Rules

1. **Zero Hardcoded Guest Opcodes (`R01 == 0`):** Every `.sv` file across `rtl/` and `pnr/` must pass `python3 -B tools/chimera/isa_oracles.py --check-r01`.
2. **Strict `FP64_INSNS == 0`:** All W1.5 bare-metal/RTOS/Linux-RT test firmware must build with `-mabi=lp64` and verify `0` RV64D FP64 instructions.
3. **Zero Build-Artifact Pollution:** Verilator `obj_dir/`, SBY temporary workspaces, and Lean `.lake/` caches stay strictly out of tracked directories (placed in scratch build directories or gitignored).
4. **Typography & Link Integrity:** Strictly `0` middle-dot characters (`U+00B7`), `0` absolute local filesystem paths, and `0` broken relative Markdown links across all tracked files.
