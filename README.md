# MosaicRV: Zero-Dark-Silicon Dual-Track Multi-ISA RISC-V Processor Family

MosaicRV is an open-source, silicon-oriented RISC-V processor repository uniting **RVA23S64 + RVV 1.0 + Hypervisor (H-extension)** execution with **Chimera-Omni** -- a hardware-accelerated, software-defined multi-ISA translation architecture with **zero hardcoded guest opcodes in RTL (`R01 == 0`)**. All guest ISA decode rules, micro-op templates, and sandbox constraints are loaded dynamically from CRC-32C signed software packs.

The repository maintains **two cleanly separated production tracks**:

| Track | Codename | Scope & Branch | Hardware Footprint | Verification & Silicon Status |
| :--- | :--- | :--- | :--- | :--- |
| **W4 v3.1** (Active Mainline) | **Chimera-Omni v3.1** | Full 4-wide OoO RVA23S64 + RVV 1.0 + Shared-Track Multi-ISA MPU (`release/w4-v3.1-unified`, rooted at certified `46a84965`) | `W=4/4/4`, `ROB=128`, `PRF=160`, `152` ICsprout55 55 nm hard SRAM macros, `16 KiB` Millicode ROM, `14` signed Pack v3 ISAs | `528/528` unified `H0 == H1`, `148/148` SW stack `H0 == H1`, `189/189` Pack v3 `H0 == H1`, `sim-axi4` `7/7`, `w22_os_cluster_boot` `5/5`, **live VCU1525 `xcvu9p_0` silicon `5/5` ELFs (`18/18` Pack v3 + OpenSBI v1.8.1)**, `R01 == 0`, `slang -Werror` & `verilator -Wall` clean |
| **W1.5 v5.6** (Frozen Independent Track) | **Lake Wingra v5.6** | Compact 1.5-issue RV64IMACBF + Zba/Zbb/Zbc/Zbs + Zicond + Sv39 Micro-MMU + Chimera-Nano IoT MCU (`origin/feat/w15-v5.6-uoc-snoop @ df505c11`) | `24 KiB` `1024-UOC` (6 macros), `M3` HW write-DMA snoop coherence, `45` MBIST-verified SRAM macros (`63` in v5.5 full-MMU PnR) | `0-DRC` Pure-SVT 55 nm OpenROAD PnR (`83fed6e1`), live Sipeed Tang Console 138K (`GW5AST-LV138B`) silicon (`1d128d6d`), VCU1525 PCIe Gen3 x4 + JTAG-AXI harness (`tools/vcu1525_pcie_bench/`) |

> **Architecture Boundary:** W1.5 `Lake Wingra` RTL lives strictly on its frozen independent branch (`origin/feat/w15-v5.6-uoc-snoop @ df505c11`) and is never mixed into W4 core RTL. See [docs/ARCHITECTURE_W15_V56.md](docs/ARCHITECTURE_W15_V56.md) and [docs/DIRECTORY_AND_BRANCH_GUIDE.md](docs/DIRECTORY_AND_BRANCH_GUIDE.md).

---

## Repository Layout

```text
MosaicRV/
├── README.md                        # Top-level overview, quickstart & verified signoff tables
├── Makefile                         # Core contract checks, manifest generation & lint entry points
├── docs/                            # Current publication-grade architecture & workflow guides
│   ├── ARCHITECTURE_W4_V31.md       # W4 Chimera-Omni v3.1 microarchitecture & Mermaid diagrams
│   ├── ARCHITECTURE_W15_V56.md      # Frozen W1.5 Lake Wingra v5.6 architecture & silicon summary
│   ├── DIRECTORY_AND_BRANCH_GUIDE.md# Active vs archive policy, filelists & Git tag governance
│   └── VERIFICATION_AND_FPGA_GUIDE.md # Reproducible verification gates, VCU1525 & Tang 138K guides
├── rtl/                             # Clean domain-organized SystemVerilog RTL + canonical filelists
│   ├── w4_v31_core.f                # Active W4 v3.1 RTL ordered filelist (zero duplication)
│   ├── w4_v31_legacy_compat.f       # Legacy Gen-1/v2/v2.5 Chimera compat filelist
│   ├── w4_v31_vlib.f                # Active W4 v3.1 Verilator +incdir+ / -y search paths
│   ├── w4_v31_legacy_vlib.f         # Legacy compat Verilator +incdir+ / -y search paths
│   ├── common/                      # Core packages (mosaic_pkg, mosaic_uop_pkg, mosaic_htlb_pkg), FIFOs, ICG, arbiters
│   ├── core/
│   │   ├── frontend/                # Fetch, BPU, RV64 decoder, ICache, decode queue, dual-FE arbiter
│   │   ├── chimera/                 # Active W4 v3.1 Chimera FE (Slot-0 CAM, D0-D3, L1-UOC, bridge, R01==0)
│   │   ├── mmu/                     # Hierarchical MMU (L1-I/D TLB, 512-entry L2-STLB, PTW2, PMP, PMASK)
│   │   ├── backend/                 # mosaic_core, rename, dispatch, IQ, ROB, ALU/MDU/CSA-AGU, dual-flags, CSR, H-ext
│   │   ├── fpu_vpu/                 # IEEE-754 + native FP80 FPU, 4-lane sliced UVRF, RVV 1.0 VPU & vector crypto
│   │   ├── lsu_cache/               # LQ/SQ, L1 caches, Tile-L0, WCB, Ztso snoop, MoXOR-L2, post-decode MPP
│   │   └── sram/                    # Technology-independent 1RW/1R1W SRAM & RAM wrappers
│   └── soc/                         # ACLINT, PLIC, AIA (APLIC/IMSIC), JTAG DTM/DM, UART16550, VirtIO-MMIO
├── products/w4_chimera_mpu/         # Product tops (AXI4/TileLink/Wishbone), SKU configs, cluster top, foundry nodes & PnR
├── sw/                              # W4 v3.1 certified software stack
│   ├── millicode/                   # <= 16 KiB CRC-32C signed Millicode ROM (x87 FP80, RVV strings, HS IDT inject)
│   ├── packs_v3/                    # Pack v3 compiler + 14 CRC-32C signed guest ISA packs (Tier-1 + Tier-2)
│   └── chimera_stack/               # Three-domain SW stack (ChimeraVM, ChimeraContainer, ThunkLibs, U200 DDR4 kit)
├── sim/                             # Active simulation & verification testbenches
│   ├── tb/w4_v31/                   # W4 v3.1 unified, SW stack, Pack v3, millicode, MMU/FP80, cluster/OS & JIT TBs
│   ├── tb/common/                   # Shared C++ testbench headers & Python RVV oracles
│   ├── tb/unit_sv/                  # Registered SystemVerilog unit testbench wrappers
│   ├── common/                      # ELF loader, memory model, BusResetGate & event codec
│   ├── os_bringup/                  # Multi-core OpenSBI/Linux 4K & 16K Sv48 + VirtIO-MMIO bring-up builder
│   └── uvm/                         # IEEE 1800.2 Verilator UVM core & cluster environments
├── formal/                          # SymbiYosys (SBY) formal suites & mutation-tested properties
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
| **Live VCU1525 `xcvu9p_0` Real-Silicon Signoff (`W4_VU9P_4W`)** | `xcvu9p-fsgd2104-2L-e` + `C2` `4 GiB @ 2400 MT/s` DDR4 (`CAL PASS`) + `SYSMONE4` (`95/70/85 C`) @ `6.25 MHz` | **`5/5` ELFs PASS** (`18/18` Pack v3 + `16 KiB` Millicode FP80 `0 ULP` + upstream OpenSBI v1.8.1 M->S), `934,802` LUTs (`79.07%`, Chimera FE `57,358` `4.85%`), `WNS = +0.007 ns`, `3.772 W`, `31.8-32.6 C`, `0` AXI errs across `8,459` R / `1,802` W ([signoff](results/signoff/vcu1525_w4_v31_real_silicon_signoff.md), [kit](tools/vcu1525_pcie_bench/w4_v31_c2_ddr4_silicon/README.md)) |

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

- **[docs/ARCHITECTURE_W4_V31.md](docs/ARCHITECTURE_W4_V31.md)** -- Deep microarchitecture specification of W4 Chimera-Omni v3.1 with end-to-end Mermaid diagrams, 152-macro SRAM census, and Three-Domain SW Stack.
- **[docs/ARCHITECTURE_W15_V56.md](docs/ARCHITECTURE_W15_V56.md)** -- Architecture, 55 nm 0-DRC PnR, Tang Console 138K silicon, and `M3` DMA snoop summary of frozen W1.5 Lake Wingra v5.6.
- **[docs/DIRECTORY_AND_BRANCH_GUIDE.md](docs/DIRECTORY_AND_BRANCH_GUIDE.md)** -- Repository taxonomy, canonical `.f` filelists, Option A archive recovery, and historical branch/tag governance.
- **[docs/VERIFICATION_AND_FPGA_GUIDE.md](docs/VERIFICATION_AND_FPGA_GUIDE.md)** -- Reproducible simulation, formal, Yosys, and live Xilinx VCU1525 (`xcvu9p`, `C2` `4 GiB @ 2400 MT/s` + `SYSMONE4`) / Tang 138K bring-up workflows.
- **[results/signoff/vcu1525_w4_v31_real_silicon_signoff.md](results/signoff/vcu1525_w4_v31_real_silicon_signoff.md)** -- Live `xcvu9p_0` `W4_VU9P_4W` real-silicon verification signoff (`5/5` ELFs, `18/18` Pack v3 + Millicode FP80 `0 ULP`, OpenSBI v1.8.1, `C2` `4 GiB @ 2400 MT/s` DDR4) and reproducible kit at [tools/vcu1525_pcie_bench/w4_v31_c2_ddr4_silicon/README.md](tools/vcu1525_pcie_bench/w4_v31_c2_ddr4_silicon/README.md).
