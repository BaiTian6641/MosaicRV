# MosaicRV: Zero-Dark-Silicon Dual-Track Multi-ISA RISC-V Processor Family

MosaicRV is an open-source, silicon-oriented RISC-V processor repository uniting **RVA23S64 + RVV 1.0 + Hypervisor (H-extension)** execution with **Chimera-Omni** -- a hardware-accelerated, software-defined multi-ISA translation architecture with **zero hardcoded guest opcodes in RTL (`R01 == 0`)**. All guest ISA decode rules, micro-op templates, and sandbox constraints are loaded dynamically from CRC-32C signed software packs.

The repository maintains **cleanly separated production & active development tracks**:

| Track | Codename | Scope & Branch | Hardware Footprint | Verification & Silicon Status |
| :--- | :--- | :--- | :--- | :--- |
| **Chimera v3.2** (Active Unified Track) | **Nano v3.2 (W1.5 v5.7 MCU) + Omni v3.2 (W4 MPU / W8 Pod)** | Unified `R01 == 0` hierarchical programmable frontend (`feat/chimera-v32-unified` & `feat/w15-v5.7-chimera-nano-v32`), universal `"CP32"` Pack v3.2, upstream `.mpy` v6 / QuickJS `BC` / Wasm 2.0 / Thumb-2 / AArch64 / x86-64 / RFC 9669 eBPF, and M-mode Post-Silicon Errata Microcode Patching | Nano v3.2 (`W1.5 v5.7`): `32x64b` std GPRs (`0` RF BSRAMs, `-47.73 KiB` RF SRAM), `0/4/8/16 KiB` SKU UOC (`-47.74 KiB` / `-35.74%` core SRAM @ `8 KiB`), `16`-ent Hook CAM, `32 B` 4-CSR RTOS block; Omni v3.2: `4W II=1`, `64`-CAM, `16`-FMT, `2x32` REG_MAP, `64`-IC, `32`-ent Hook CAM, `152` hard SRAM macros (`+0` macros!) | WT1: **`1,053/1,053`** (`17` suites, `10/10` `H0==H1`, `26/26` SBY); WT2 W1.5 v5.7: **`267/267`** full-core+wrap (`58/58` x3 SKUs), **`66/66`** SBY, `FP64_INSNS==0`, `R01==0` (`38` WT1 + `66` WT2 clean) |
| **W4 v3.1** (Frozen Certified Baseline) | **Chimera-Omni v3.1** | Full 4-wide OoO RVA23S64 + RVV 1.0 + Shared-Track Multi-ISA MPU (`release/w4-v3.1-unified @ c671b821`, rooted at certified `46a84965`) | `W=4/4/4`, `ROB=128`, `PRF=160`, `152` ICsprout55 55 nm hard SRAM macros, `16 KiB` Millicode ROM, `14` signed Pack v3 ISAs | `528/528` unified `H0 == H1`, `148/148` SW stack `H0 == H1`, `189/189` Pack v3 `H0 == H1`, `sim-axi4` `7/7`, `w22_os_cluster_boot` `5/5`, `R01 == 0`, `slang -Werror` & `verilator -Wall` clean |
| **W1.5 v5.6** (Frozen Independent Track) | **Lake Wingra v5.6** | Compact 1.5-issue RV64IMACBF + Zba/Zbb/Zbc/Zbs + Zicond + Sv39 Micro-MMU + Chimera-Nano IoT MCU (`origin/feat/w15-v5.6-uoc-snoop @ df505c11`) | `24 KiB` `1024-UOC` (6 macros), `M3` HW write-DMA snoop coherence, `45` MBIST-verified SRAM macros (`63` in v5.5 full-MMU PnR) | `0-DRC` Pure-SVT 55 nm OpenROAD PnR (`83fed6e1`), live Sipeed Tang Console 138K (`GW5AST-LV138B`) silicon (`1d128d6d`), VCU1525 PCIe Gen3 x4 + JTAG-AXI harness (`tools/vcu1525_pcie_bench/`) |

> **Architecture Boundary:** Frozen certification branches (`master`, `origin/release/w4-v3.1-unified @ c671b821`, and `origin/feat/w15-v5.6-uoc-snoop @ df505c11`) remain untouched. Unified Chimera v3.2 development lives on `feat/chimera-v32-unified` (shared RTL + W4 Omni v3.2) and `feat/w15-v5.7-chimera-nano-v32` (W1.5 Nano v3.2 MCU integration). See [docs/ARCHITECTURE_CHIMERA_V32.md](docs/ARCHITECTURE_CHIMERA_V32.md), [docs/PROGRAMMABLE_MICROCODE_AND_ERRATA_PATCHING.md](docs/PROGRAMMABLE_MICROCODE_AND_ERRATA_PATCHING.md), and [docs/DIRECTORY_AND_BRANCH_GUIDE.md](docs/DIRECTORY_AND_BRANCH_GUIDE.md).

---

## Repository Layout

```text
MosaicRV/
├── README.md                        # Top-level overview, quickstart & verified signoff tables
├── Makefile                         # Core contract checks, manifest generation & lint entry points
├── docs/                            # Current publication-grade architecture & workflow guides
│   ├── ARCHITECTURE_CHIMERA_V32.md  # Unified Chimera v3.2 (Nano MCU vs Omni MPU vs W8 Pod) guide
│   ├── ARCHITECTURE_W15_V57.md      # Upgraded W1.5 Lake Wingra v5.7 (Chimera-Nano v3.2) architecture & receipts
│   ├── PROGRAMMABLE_MICROCODE_AND_ERRATA_PATCHING.md # Post-silicon errata & ISA-extension microcode guide
│   ├── ARCHITECTURE_W4_V31.md       # W4 Chimera-Omni v3.1 microarchitecture & Mermaid diagrams
│   ├── ARCHITECTURE_W15_V56.md      # Frozen W1.5 Lake Wingra v5.6 architecture & silicon summary
│   ├── DIRECTORY_AND_BRANCH_GUIDE.md# Active vs archive policy, filelists & Git tag governance
│   └── VERIFICATION_AND_FPGA_GUIDE.md # Reproducible verification gates, VCU1525 & Tang 138K guides
├── rtl/                             # Clean domain-organized SystemVerilog RTL + canonical filelists
│   ├── w4_v32_core.f                # Active W4/Unified Chimera v3.2 RTL ordered filelist
│   ├── w4_v31_core.f                # Certified W4 v3.1 RTL ordered filelist (zero duplication)
│   ├── w4_v31_legacy_compat.f       # Legacy Gen-1/v2/v2.5 Chimera compat filelist
│   ├── w4_v31_vlib.f                # Active W4 Verilator +incdir+ / -y search paths
│   ├── w4_v31_legacy_vlib.f         # Legacy compat Verilator +incdir+ / -y search paths
│   ├── common/                      # Core packages (mosaic_pkg, mosaic_uop_pkg, mosaic_htlb_pkg), FIFOs, ICG, arbiters
│   ├── core/
│   │   ├── frontend/                # Fetch, BPU, RV64 decoder, ICache, decode queue, dual-FE arbiter
│   │   ├── chimera/                 # Unified Chimera v3.2 (*_v32.sv, Slot-0 Hook CAM, Patch Ctrl) + v3.1 FE (R01==0)
│   │   ├── mmu/                     # Hierarchical MMU (L1-I/D TLB, 512-entry L2-STLB, PTW2, PMP, PMASK)
│   │   ├── backend/                 # mosaic_core, rename, dispatch, IQ, ROB, ALU/MDU/CSA-AGU, dual-flags, CSR, H-ext
│   │   ├── fpu_vpu/                 # IEEE-754 + native FP80 FPU, 4-lane sliced UVRF, RVV 1.0 VPU & vector crypto
│   │   ├── lsu_cache/               # LQ/SQ, L1 caches, Tile-L0, WCB, Ztso snoop, MoXOR-L2, post-decode MPP
│   │   └── sram/                    # Technology-independent 1RW/1R1W SRAM & RAM wrappers
│   └── soc/                         # ACLINT, PLIC, AIA (APLIC/IMSIC), JTAG DTM/DM, UART16550, VirtIO-MMIO
├── products/w4_chimera_mpu/         # Product tops (AXI4/TileLink/Wishbone), SKU configs, cluster top, foundry nodes & PnR
├── sw/                              # Certified software stack & Pack v3.2 / Pack v3 compilers
│   ├── millicode/                   # <= 16 KiB CRC-32C signed Millicode ROM (x87 FP80, RVV strings, HS IDT inject)
│   ├── packs_v32/                   # Universal "CP32" Pack v3.2 + Post-Silicon Errata compiler, 8 defs (incl. eBPF) & bundles
│   ├── packs_v3/                    # Certified W4 v3.1 Pack v3 compiler + 14 CRC-32C signed guest ISA packs
│   └── chimera_stack/               # Three-domain SW stack (ChimeraVM, ChimeraContainer, ThunkLibs, U200 DDR4 kit)
├── sim/                             # Active simulation & verification testbenches
│   ├── tb/w4_v32/                   # Chimera v3.2 unified FE, errata/microcode & extreme RFC 9669 eBPF suites
│   ├── tb/w4_v31/                   # W4 v3.1 unified, SW stack, Pack v3, millicode, MMU/FP80, cluster/OS & JIT TBs
│   ├── tb/common/                   # Shared C++ testbench headers & Python RVV oracles
│   ├── tb/unit_sv/                  # Registered SystemVerilog unit testbench wrappers
│   ├── common/                      # ELF loader, memory model, BusResetGate & event codec
│   ├── os_bringup/                  # Multi-core OpenSBI/Linux 4K & 16K Sv48 + VirtIO-MMIO bring-up builder
│   └── uvm/                         # IEEE 1800.2 Verilator UVM core & cluster environments
├── formal/                          # SymbiYosys (SBY) formal suites & mutation-tested properties
│   └── chimera_v32/                 # Chimera v3.2 errata/patch, elastic-Q/ToS, REG_MAP/VARINT proofs & mutants
├── tools/                           # Verification checkers, Chimera R01 oracle & VCU1525 PCIe verification bench
│   ├── chimera/isa_oracles.py       # Independent ISA oracle & recursive R01 zero-hardcoded-opcode checker
│   └── vcu1525_pcie_bench/          # Reusable Xilinx VCU1525 PCIe Gen3 x4 + JTAG-AXI + SYSMONE4 platform
├── results/signoff/                 # Concise canonical signoff JSON/MD receipts (~928 KiB)
└── archive/                         # Retired Gen-1 Chimera RTL, old sim prototypes, draft docs & tag script
```

---

## Quickstart: Build & Verify W4 v3.1

All verification commands below run directly from the repository root with zero edits to RTL:

```bash
# 1. Verify R01 == 0 (zero hardcoded guest opcodes/ISA names across all 28 active & archived Chimera RTL files)
python3 tools/chimera/isa_oracles.py --check-r01

# 2. Generate canonical W4_STD_PROD SKU configuration header & verify hardware config hash
python3 products/w4_chimera_mpu/scripts/gen_product_manifest.py \
  --sku W4_STD_PROD --out build/sku_W4_STD_PROD

# 3. Compile & verify all 14 CRC-32C signed Pack v3 guest ISA binaries
python3 sw/packs_v3/pack_v3_compiler.py --verify

# 4. Run strict slang -Werror check via canonical filelists
slang --std 1800-2017 --single-unit -Werror \
  -DW4_ENFORCE_SKU_GEOM -DW4_DEFAULT_SKU_STD_PROD \
  -GUSE_ICS55_HARD_SRAM=0 -GENABLE_TILE_L0=1 \
  -Ibuild/sku_W4_STD_PROD/rtl -Iproducts/w4_chimera_mpu/rtl -Iproducts/w4_chimera_mpu/nodes/icsprout55 \
  -f rtl/w4_v31_core.f -f rtl/w4_v31_legacy_compat.f \
  products/w4_chimera_mpu/rtl/w4_chimera_mpu_pkg.sv \
  products/w4_chimera_mpu/nodes/icsprout55/w4_sram_1rw_ics55.sv \
  products/w4_chimera_mpu/nodes/icsprout55/w4_chimera_sram_ics55.sv \
  products/w4_chimera_mpu/nodes/icsprout55/w4_tile_l0_data_ics55.sv \
  products/w4_chimera_mpu/rtl/w4_chimera_mpu_top.sv --top w4_chimera_mpu_top

# 5. Run live AXI4 product regression (7/7 subtests incl. H-extension virtualization & Ztso replay)
make -C products/w4_chimera_mpu SKU=W4_STD_PROD sim-axi4

# 6. Run full Three-Domain SW Stack live verification (148/148 PASS, 0-byte H0 == H1 diff)
bash sw/chimera_stack/run_sw_stack_verify.sh
```

See [docs/VERIFICATION_AND_FPGA_GUIDE.md](docs/VERIFICATION_AND_FPGA_GUIDE.md) for the complete `H0` / `H1 --timing` unified suite, `w22_os_cluster_boot` 5-mode OS boot, Yosys 152-macro synthesis check, and VCU1525 / Tang 138K FPGA workflows.

---

## Verified Signoff & Measurement Summary (100% Measured, Zero Extrapolation)

### 1. W4 Chimera-Omni v3.1 Verification Matrix (`SKU=W4_STD_PROD`, `CHIMERA_V31_FE_EN=1`, `LEGACY_PVM_FE_EN=0`)

| Verification Gate | Mode / Scope | Measured Result |
| :--- | :--- | :--- |
| **R01 Cleanliness (`isa_oracles.py --check-r01`)** | All `28` Chimera RTL files (`rtl/core/chimera/` + `archive/rtl_legacy_chimera/`) | **`PASS` (`0` violations)** |
| **Static AST & Lint** | `slang -Werror` (`H0` & `H1`), `verilator --lint-only -Wall` (`H0`, `H1 --timing`, `AXI4`, `LEGACY_PVM_FE_EN=1`) | **`0` errors, `0` warnings** |
| **Yosys `read_slang` `H1` Elaboration** | `USE_ICS55_HARD_SRAM=1`, 12 official ICsprout55 `.lib` macros | **`0` latches, `0` `$div/$mod`, exact `152` hard SRAM macros** |
| **Unified Full-Core Suite (`tb_w4_v31_core_unified`)** | `H0` behavioral SRAM vs `H1` 12 official ICS55 `.v` models (`--timing`) | **`528/528 PASS`**, exact `H0 == H1` `PARITY_HASH = 0x1a29932cfc7dd78b` |
| **Three-Domain SW Stack (`run_sw_stack_verify.sh`)** | ThunkLibs + ChimeraVM + ChimeraContainer + U200 kit (`H0` & `H1 --timing`) | **`148/148 PASS`**, `0`-byte `H0 == H1` JSON diff |
| **Pack v3 Compiler & Bench (`pack_v3_compiler.py`, `tb_w4_v31_pack_v3_bench`)** | All `14` CRC-32C signed Pack v3 ISAs (`H0` & `H1 --timing`) | **`14/14` verify PASS**, `189/189 PASS` (`H0 == H1` `0x789dbb490d9e9b1b`) |
| **16 KiB Millicode ROM (`sw/millicode/`)** | `16,328 / 16,384 B` (`99.66%`, CRC-32C `0xDFC73E92`, `ff7579d7`) | **`385/385 PASS`**, `676/676` FP80 `<= 0.500 ULP`, `H0 == H1` exact |
| **Product AXI4 Bus Regression (`sim-axi4`)** | `w4_chimera_mpu_axi4_top` (`W4_STD_PROD`) | **`7/7 PASS`**, `proto_err = 0` |
| **Multi-Core SMP OS Boot (`w22_os_cluster_boot`)** | `w4_cluster_top` 2C/2B + MoXOR-L2 + VirtIO-MMIO + UART16550A | **`5/5` modes PASS** (16K Sv48 DMA, 2/2 negative controls, C preflight 4K & 16K) |

### 2. Measured Performance Reference (Strictly Separated by Generation & Track)

| Track & Commit | Workload | Engine / ISA | Measured Cycles (`H0` / `H1`) | IPC or Score/MHz | Notes |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **W4 v3.1** (`46a84965` / `HEAD`) | CoreMark 1.0 (RVA23 ELF) | Native RV64 OoO (`W4_STD_PROD`) | `136,514` (`H0`) / `137,134` (`H1`) | `2.252` IPC (`7.325 CM/MHz` `H0`, `7.292` `H1`) | Spike-golden signature `0xe9f5e7141fd78e3a` (`+0.45%` `H1` delta from 1RW Tile-L0 arbitration) |
| **W4 v3.1** (`46a84965` / `HEAD`) | Dhrystone 2.2 (RVA23 ELF) | Native RV64 OoO (`W4_STD_PROD`) | `40,654` (`H0 == H1`, `0`-cyc delta) | `2.701` IPC | Spike-golden signature `0x6b705f33111484ff` |
| **W4 v3.1** (`ba6c5aa2` / `HEAD`) | Tier-1 Pack v3 kernels & 19/52/96 KiB sweeps | AArch64, x86-64, Thumb-2, Wasm 2.0 (Pack v3) | `0`-cycle `H0 == H1` delta across all `14` packs | `0.570` cold IPC (`a64` 96 KiB), `0.407` warm IPC (`x64` 19 KiB) | See `sw/packs_v3/pack_v3_signoff_results.json` for full 14-pack disclosure & frozen-binary bounds |
| **W4 v3.0** (`f5d70422`, `LEGACY_PVM_FE_EN=1`) | Official 4-ISA CoreMark 1.0 (cold `H0`) | AArch64 / Thumb-2 / W3C Wasm / x86-64 (Pack v2) | `387,086` / `569,939` / `612,055` / `636,202` | `2.583` / `1.755` / `1.634` / `1.572` `CM/MHz` | Full-program unmodified Clang binaries under Gen-1/v3.0 ParseVM FE (`results/signoff/w4_v30_phase1_signoff.json`) |
| **W1.5 v5.6** (`df505c11`, frozen branch) | CoreMark 1.0 (Bare) | Native RV64 / Chimera Thumb-2 / Chimera Wasm | `476,648` / `417,977` / `523,709` | `4.196` / `2.393` / `1.910` `CM/MHz` | `1024-UOC` (`98.1%-98.2%` UOC hit), `M3` HW write-DMA snoop coherence (`0` stale reads across `4,991` snoops) |

> **Honest Architectural Envelope & `H0` vs `H1` Delta Disclosure:** Unmodified frozen v2.7 Clang binaries exceed `u_v31_fe`'s fixed hardware table and register-mapping bounds `C1..C5` (`FMT=4`, `CAM=16`, static `VAR_LUT` with no Register-Remap LUT, shared 256x6b `LenLUT` + 2B `SC_AUX` FSM, 8 byte0 SRAT rules / `CALL_STACK_EN=0`, and byte0 `is_br` matcher; see [sw/packs_v3/frozen_binary_audit.json](sw/packs_v3/frozen_binary_audit.json)), whereas the `+0.45%` (`+620c`) Native CoreMark `H0` vs `H1` cycle delta arises strictly from `1R1W` behavioral Tile-L0 (`H0`, `USE_ICS55_HARD_SRAM=0`) versus strict single-port `1RW` hard SRAM arbitration (`H1`, `ics55_ecos_sram_64x128_m4` in `rtl/core/lsu_cache/mosaic_tile_l0_bank.sv:844-947`, where contended lookups fall back to L1D while preserving 100% bit-exact `instret`, golden signatures, and `0`-cycle delta across all `14` Pack v3 workloads).

---

## Documentation Index

- **[docs/ARCHITECTURE_CHIMERA_V32.md](docs/ARCHITECTURE_CHIMERA_V32.md)** -- Unified Chimera v3.2 microarchitecture comparing Profile A (`Chimera-Nano v3.2` MCU) vs Profile B (`Chimera-Omni v3.2` MPU) vs W8 Pod, Pack v3.2 `"CP32"`, extreme RFC 9669 eBPF verification, and real upstream bytecode/ISA dataflows.
- **[docs/ARCHITECTURE_W15_V57.md](docs/ARCHITECTURE_W15_V57.md)** -- Upgraded W1.5 Lake Wingra v5.7 (`Chimera-Nano v3.2`) full-core `mcu_core_top` verification (`267/267 PASS`, `66/66` SBY formal, `0` RF BSRAMs, `-47.74 KiB` / `-35.74%` core SRAM at `UOC_KB=8`, `FP64_INSNS == 0`).
- **[docs/PROGRAMMABLE_MICROCODE_AND_ERRATA_PATCHING.md](docs/PROGRAMMABLE_MICROCODE_AND_ERRATA_PATCHING.md)** -- Deep dive into M-mode-locked post-silicon errata patching, inline `TPL_SRAM` vs Millicode ROM dispatch, `patch_epoch` UOC coherence, `D3` fusion suppression, and restartable `upc[3:0]` preemption.
- **[docs/ARCHITECTURE_W4_V31.md](docs/ARCHITECTURE_W4_V31.md)** -- Deep microarchitecture specification of W4 Chimera-Omni v3.1 with end-to-end Mermaid diagrams, 152-macro SRAM census, and Three-Domain SW Stack.
- **[docs/ARCHITECTURE_W15_V56.md](docs/ARCHITECTURE_W15_V56.md)** -- Architecture, 55 nm 0-DRC PnR, Tang Console 138K silicon, and `M3` DMA snoop summary of frozen W1.5 Lake Wingra v5.6.
- **[docs/DIRECTORY_AND_BRANCH_GUIDE.md](docs/DIRECTORY_AND_BRANCH_GUIDE.md)** -- Repository taxonomy, canonical `.f` filelists, Option A archive recovery, and historical branch/tag governance.
- **[docs/VERIFICATION_AND_FPGA_GUIDE.md](docs/VERIFICATION_AND_FPGA_GUIDE.md)** -- Reproducible simulation, formal, Yosys, and live Xilinx VCU1525 (`xcvu9p`, `C2` `4 GiB @ 2400 MT/s` + `SYSMONE4`) / Tang 138K bring-up workflows.
