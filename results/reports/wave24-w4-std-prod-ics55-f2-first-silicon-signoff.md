# Wave 24 — `W4_STD_PROD` First-Silicon Sprint & Unified Candidate Sign-Off Report

- **Report Date:** 2026-12-05
- **Frozen Unified RTL Candidate SHA:** `a2fff531f1e9be971e7134c3df51e02cdd496882` (`master @ a2fff531`)
- **Product SKU & Identity:** `W4_STD_PROD` (`SKU_STD_PROD = 4`), `cfg_hash64 = 0x1ba6065380eb144a`, `hw_cfg_hash64 = 0x75b80555d788dd1f`, live `MISA = 0x80000000003411ad` (`H/S/U/V`), `ENABLE_CHIMERA_VM_FETCH = 1`, `SYNC_PRED_SRAM = 1` (default on `SKU_STD_PROD`; legacy `0` preserved on `p0..p3` & `W4_STD`)
- **Provenance-Bound `p3` Design Identity:** `design_build_id = c55b330789d72d7461e95bf0f624952cbcb9d642e8cc05e3c3140ef539c7453b`
- **Primary First-Silicon Process:** `ICsprout55 v2` (`openecos-projects/icsprout55-pdk @ v2-2026.10.28-r1`, commit `b021e8329b29a8407550563ed769f7f7a15a8683`, 9-track `SVT/LVT/HVT`, `1.2 V` core / `2.5 V` I/O) + official `openecos-projects/ics55_ecos_sram` hard SRAM compilers
- **Cloud Verification Window:** Dec 12–17, 2026 (`AWS EC2 F2` / `XCVU47P`) | **Milestone Defense:** Dec 18, 2026

---

## 1. Executive Summary — Three Independent Verdicts

Per the Dec 5–11 First-Silicon Sprint contract, RTL/DV, Physical Implementation, and Cloud FPGA Readiness are adjudicated independently with strict evidence-grade boundaries and zero overclaiming:

| Independent Axis | Verdict (2026-12-05 on `a2fff531`) | Concise Rationale & Explicit Open Boundaries |
|---|---|---|
| **1. Full-Function `W4_STD_PROD` RTL & DV** | **PASS (WITH EXPLICITLY BOUNDED SCOPE)** | Single frozen SHA `a2fff531` passes `check_rva23_acceptance.py --require-claim` (**`60/60 RELEASE_CLAIM_ACCEPTED`**, `35/35` neg-controls), `W4_STD_PROD` product/cluster/UVM/RVV/Wasm/`risc64`/4K+16K C micro-kernel/RAS/55 nm model suites (`0` errors, `0 $dlatch/$div/$mod`, `R01=0`), and **`176/177`** full-repo SBY formal tasks (`66/66` mutants KILLED, `0` counterexamples). **Explicitly disclosed boundaries:** (a) unimplemented `pipe128` RVV forms safely trap `mcause=2` (`results/reports/rvv10_completeness_audit.json`); (b) upstream `Linux 6.x` `Image` + rootfs boot is scheduled for AWS F2 Dec 12–17 (local RTL proves `4 KiB` & `16 KiB` `Sv48` C supervisor micro-kernel + 7/7 OpenSBI v2.0 + dynamic SW VirtIO DMA); (c) `1/177` SBY task (`mmu_pg16k_hext_tlb:prove_tlb64`) hit Z3 k-induction solver timeout at `1800s` (`basecase`/`bmc_tlb64`/`cover_tlb64` and all 3 TLB mutants PASS/KILLED). |
| **2. Physical Implementation (`ICsprout55 v2` 55 nm Primary + 130/45 nm Baseline)** | **ENGINEERING PnR & HARD-SRAM CLOSURE PASS; SHUTTLE SIGN-OFF OPEN** | `ICsprout55 v2` hard SRAM mapping proven across 3-way gates + remove-macro negative controls (`0`-DRC `l1d_bank` 40 macros, `0`-DRC `mosaic_tlb`, `0`-DRC `mosaic_tile_l0_bank` 4 macros, `148`-macro + `164`-pad `11.56 mm²` top floorplan with fixed-ELF CoreMark VCD power), `ICsprout55_9T` cell library + ISCA '25 XOR-catalyst FE/IQ & ROB PC compression + `-63.1%` SS125C Multi-VT leakage, `fe_lbuf` + `SYNC_PRED_SRAM=1` cutting `-326,650` 55 nm FFs (`-38.91%`), plus Wave 22 `mosaic_l2_xor_comp` fixed-SDC re-signoff (`41/41` 130/45 nm macros). **Explicitly open shuttle gates:** `estimated_lef_rc` (no calibrated foundry RCX deck yet), foundry Calibre DRC/LVS/antenna/density, `NVT1/PVT1` multi-VT implant spacing signoff, and shuttle SRAM GDS/CDL merge owner confirmation. |
| **3. Cloud `AWS EC2 F2` (`VU47P`) Readiness** | **CL SHELL & 4/4 BENCHMARKS READY; FULL-WIDTH `VU47P` LUT6 ROUTABILITY OPEN** | `cl_mosaicrv` shell (`3,659` LUT6 = `0.28%` VU47P, `0` AXI LOCK, `<8 µs` OCL watchdog KILLED in `257` cyc) + `4/4` Spike-golden benchmarks PASS on `a2fff531`; `Vivado 2024.2` / `xcvu47p` HDK build scripts ready (`NOT_RUN_LOCAL`). **Explicitly open sizing gate:** `fe_lbuf` + `SYNC_PRED_SRAM=1` cut Yosys `synth_xilinx -family xcup -uram` from `2,003,585 (153.69%)` to **`1,688,784 (129.54%)` LUT6** (`-314,801` / `-15.71%`, FFs `-37.98%`), which still exceeds `<=65%` measured Yosys (`0` routable full-width cores; non-measured Vivado `LUT6_2` projection `~84.2%–101.0%`). Dec 12–17 cloud plan runs live Vivado sizing first and preserves itemized Phase 3 logic/CAM cuts (`vu47p_post_opt_sizing.json`) or an explicit FPGA-lean fallback geometry if Vivado exceeds `65%`. |

---

## 2. Approved First-Silicon Process Pivot (2026-12-05)

On 2026-12-05, full-function `W4_STD_PROD` first-silicon tapeout formally pivoted from `IHP SG13G2` (130 nm) to **`ICsprout55 v2`** (55 nm open-source MPW, `openecos-projects/icsprout55-pdk @ v2-2026.10.28-r1` + `openecos-projects/ics55_ecos_sram`):

- **Empirical Basis:** Full-core `W4_STD_PROD` synthesis on `62cb4357` against `IHP SG13G2` TT reported **`220.473 mm²`** standard-cell area and **`2,082,531` DFFs** (with `237/237` behavioral arrays falling into `memory_map`) against a `27.04 mm²` die outline (`products/w4_chimera_mpu/pnr/w4_std_prod_top/w4_std_prod_synth_and_fpga_budget.json`).
- **Historical Preservation Policy:** All `41/41` committed 130 nm (`IHP SG13G2` / `SG13CMOS5L`) and 45 nm (`Nangate45`) 0-DRC / 0-Hold / OpenRCX SPEF macro signoffs remain preserved with original dates, commits, and PDK tags as controlled iso-comparisons. Maintaining a second full-flagship 130 nm tapeout plan is formally retired.
- **Asset Lock:** `products/w4_chimera_mpu/pnr/icsprout55_w4_prod/pdk_lock.json` pins SHA-256 checksums for all `17` PDK files (`N551P6M_ecos.lef`, 9T `SVT/LVT/HVT` LEF/Liberty across 16 corners, `IC055L` I/O LEFs) and `126` official hard-SRAM compiler deliverables across 9 macro geometries.

---

## 3. Verdict 1 — Unified `W4_STD_PROD` RTL & DV Evidence (`master @ a2fff531`)

Every suite below was executed directly inside `/Users/flare/MosaicRV` on frozen candidate `a2fff531` with zero RTL edits between runs:

| Suite / Gate | Exact Target & Scope | Measured Result on `a2fff531` | Exit |
|---|---|---|---|
| **RVA23 Provenance Gate** | `tools/check_rva23_acceptance.py --require-claim --format json` (`p1`/`p3` live rebuild, ZERO hash-swapping) | **`RELEASE_CLAIM_ACCEPTED` (`60/60` mandatory, `0` integrity/adv defects)**, `design_build_id=c55b3307...`, **`35/35`** `--negative` CAUGHT (`results/reports/w24_rva23_and_prod_acceptance.json`) | `0` |
| **Product Lint & Cluster Lint** | `make -C products/w4_chimera_mpu SKU=W4_STD_PROD lint lint-cluster` | `Verilator -Wall` + `slang-tidy` `0` errors across single core, bridges, node wrappers & `1/2/4/6(3-Pod)/8`-core clusters | `0` |
| **Full-Core Yosys Hygiene** | `w4_chimera_mpu_axi4_top` (`W4_STD_PROD`, `read_slang`) | **`0 $dlatch / 0 $div / 0 $mod`** (`87.62s`, `vu47p_post_opt_sizing.json`) | `0` |
| **AXI4 Product & 4 Spike ELFs** | `sim-axi4` (`6/6`) + `sim-elf-axi4` (`4/4` Spike-golden) + `sim-chimera-complex` + `sim-cluster` | CoreMark `2.262` IPC (`380,578` insns), Dhrystone `1.880` (`+4.04%`), FP-Vec `0.785`, Wasm-SW `1.428` (**geomean `+0.18%`**); `2C/2B 38/38` & `6C/4B 52/52` PASS | `0` |
| **Core UVM (IEEE 1800.2 + RVFI)** | `make -C sim/uvm/core SIM_JOBS=10 run-regress` + explicit `+FAB_DYN=1` & `+CACHE_EN=0` | **`105/105` seeds (`556,739` commits, `64/64 = 100.0%` cov, `0` UVM/SVA errors)**, **`6/6` neg-controls KILLED**, CoreMark `+FAB_DYN=1` `335,755` commits `0` mismatches (`sim/uvm/core/coverage_summary.json`) | `0` |
| **Cluster UVM + RTL Mutants** | `make -C sim/uvm/cluster all mutant-check` | **`108/108` seeds (`6,494` txns, `14,592` checks, `239/239 = 100.0%` cov, `0` errors)**, non-vacuous neg-control PASS, **`4/4` real compile-time RTL mutants KILLED** | `0` |
| **RVV Div/Rem + Identity + BUG-UVM-1/2/3** | `tb_w24_rvv_div_and_identity --mode all` on `w4_chimera_mpu_axi4_top` | `SKU=4`, `hw_cfg_hash=0x75b80555d788dd1f`, `MISA=0x80000000003411ad`, **`81/81` (`10,783` elems) exact**, `bug_uvm_1/2/3` & `coremark_fab_dyn` (`2.262` IPC) PASS | `0` |
| **RVV `viota.m` & `vid.v` + Mutant** | `tb_w24_rvv_viota_vid --mode all` + `-DMOSAIC_VEC_MUTANT_BAD_VIOTA_VID` | **`157/157` functional (`18,609` elems, all `22/22` SEW×LMUL, `{0,2,3}->{0,1,2}/{0,2,3}`)** + **`17/17` illegal traps (`mcause=2`)** + mutant **KILLED (`rc=1`)** | `0` |
| **Wasm All-Green + `>=10k` Stress** | `tb_w24_wasm_stress` on `w4_chimera_v2_complex_top` | **`23,734/23,734` checks (`0` errors)**, `14,842` verified Wasm ops, **`3/3` R16 tamper KILLED**, 9 OOB traps (`0` leaks), `66,802` SMC invs, 3× hot mode switches | `0` |
| **`risc64_fixed32_v2` 16 KiB Container** | `tb_w24_risc64_container_pass` (`126` ops, `ENABLE_PG16K=1`, `PMLEN=16`, `RVV`, `aux6`) | **`90/90` checks (`0` errors)**, 16 KiB Sv48 demand paging + PLT/GOT lazy-bind (Call #2 = `0` traps) + **`4/4` mutants KILLED** | `0` |
| **Dynamic VirtIO DMA + 4K/16K C Micro-Kernel** | `tb_w22_os_cluster_boot` (`w4_cluster_top` 2C/2B, `-DMOSAIC_CLUSTER_SOC_MMIO -GRESET_PC=0`) | Zero-prepop dynamic SW VirtIO DMA **`31/31`** (`420,967` cyc, `AW=1,431`, `v_dma=1,086`), **`4 KiB Sv48` C kernel `33/33`** (`700,227` cyc), **`16 KiB Sv48` C kernel `33/33`** (`798,032` cyc), **`2/2` neg-controls KILLED** (fixed real `mosaic_l2_bank.sv` Ch-A WT + dirty eviction bug) | `0` |
| **Mosaic Anti-Thrash & Six-Nines RAS** | `tb_w24_mosaic_reliability_stress` (5 live Verilated RTL modules) | **`12,500` trials / `10,000` faults injected: `22/22` PASS**, covered-sphere `DC = 100.0000%`, `escaped_stores = 0`, `sw_escapes = 0`, `dwell_viol = 0`, `tmr_0stall = 2,800`, `MTTR avg = 4.03 cyc`, `thrash_blocked = 7,674` | `0` |
| **55 nm SRAM / Tile-L0 / Cell-XOR Models** | `run_sram_wrapper_verify.sh`, `run_verilator_ics55_tb.sh`, `tb_w24_ics55_cell_xor_bench` | Official SRAM `2,022/2,022` + `2/2` KILLED; Tile-L0 `7,172/7,172` + `2/2` KILLED; 9T Cell/XOR `20,000` vectors + 6 real workloads `0/0` mismatches + `3/3` KILLED | `0` |
| **Full-Repo Parallel SBY Formal** | `scripts/run_sby_parallel.py --jobs 6` (`35` suites / `177` tasks) + `make -C products/w4_chimera_mpu formal` | **`176/177` PASS/KILLED (`110/111` proof/bmc/cover PASS + `66/66` mutants KILLED, `0` counterexamples)**; `5.33×` parallel walltime speedup (`6,860.8s -> 1,287.2s`). **1/177 solver timeout:** `mmu_pg16k_hext_tlb:prove_tlb64` (`z3` k-induction timed out at `1800s`; `basecase`, `bmc_tlb64`, `cover_tlb64`, and all 3 TLB mutants PASS/KILLED). | `176/177` |
| **Repo Integrity & Hygiene Gates** | `make check-docs check-records check-isolation` + `isa_oracles.py --check-r01` | `PASS` (`186` packages, `271` cases, `11/11` isolation checks, **`R01 = 0`**, `DOCS_DIFF = 0`, `0` `.md` in `sim/`/`build/`) | `0` |

### Explicit Scope Boundaries (Verdict 1)
1. **RVV 1.0 Compact-Pipe Scope:** Mandatory `vdivu/vdiv/vremu/vrem` and `viota.m/vid.v` are closed and verified; remaining unimplemented RVV 1.0 forms on `COMPACT_PIPE128=1` cleanly trap `mcause=2` and are enumerated in `results/reports/rvv10_completeness_audit.json`.
2. **Upstream Linux Kernel Boot:** Local Verilator proves a real `riscv64-elf-gcc` C supervisor micro-kernel + all 7 OpenSBI v2.0 extensions + dynamic VirtIO-blk DMA in both `4 KiB` and `16 KiB` `Sv48`. Full upstream `Linux 6.x` `Image` + rootfs interactive shell boot is scheduled on `AWS EC2 F2` (Dec 12–17).
3. **Reliability Sphere Boundary:** Measured `DC = 100%` (`escaped_stores = 0`) covers the 10,000-fault RTL injection sphere; physical common-cause beta-factor faults (shared clock/PDN/reset) and silicon FIT/SER require physical layout diversity and beam testing.

---

## 4. Verdict 2 — Physical Implementation (`ICsprout55 v2` 55 nm Primary + 130/45 nm Baseline)

### 4.1 `ICsprout55 v2` (55 nm) Hard-SRAM, 0-DRC PnR & Full-Core Synthesis Gains
- **L1D Bank (`40` official hard macros, `0`-DRC OpenROAD):** `1.3838 mm²`, `0` macro overlaps, 100% PDN, `0` DRC, `6.0 ns` TT `Setup WNS = +0.234 ns / Hold = +0.057 ns (PASS)` (`Fmax TT = 173.43 MHz`, `SS = 100.70 MHz`), fixed-ELF CoreMark VCD power **`27.9 mW`** (`75.66 pJ/insn`). (`products/w4_chimera_mpu/pnr/icsprout55_w4_prod/`)
- **64-Entry `mosaic_tlb` (`0`-DRC OpenROAD):** `1.9628 mm²`, `0` DRC, `5.5 ns` TT `Setup WNS = +0.034 ns / Hold = +0.087 ns (PASS)` (`Fmax TT = 182.95 MHz`, `SS = 98.84 MHz`), CoreMark VCD power **`52.5 mW`** (`142.37 pJ/insn`).
- **Tile-L0 55 nm Hard-SRAM & `mosaic_tile_l0_bank` (`4` macros, `0`-DRC OpenROAD):** `16× ics55_ecos_sram_64x128_m4` (`0.314 mm²` bare) eliminates **`133,120` FFs (`-83.90%`)** and **`-60.51%` total area** (`2.150 -> 0.849 mm²`), with 1/4-slice `CEB` scalar hit energy **`11.09 pJ`** (`-75%` bank / `35.01×` lower than full L1D lookup). Single-bank OpenROAD PnR (`0.4147 mm²`, `4× 64x128_m4`) closed **`0` DRC**, GRT `0/0/0`, `6.250 ns` (`160 MHz`) TT `Setup WNS = +0.042 ns / Hold = +0.064 ns`, **`Reg2Reg TT = 202.88 MHz`**, `29.4 mW` (`29.0 µW` leakage), `6/6` synth+PnR neg-controls KILLED. (`products/w4_chimera_mpu/pnr/icsprout55_tile_l0/`)
- **`W4_STD_PROD` 55 nm Top Floorplan (`3.4 × 3.4 mm = 11.56 mm²`):** **`148` official hard SRAM macros (`2.5244 mm²`, `242.5 KiB`) + `164` `IC055L` I/O pads**, 3-way signoff PASS, `0` overlaps, 100% PDN, `#macroNoAp = 0`, `55.1%` projected stdcell utilization; fixed-ELF CoreMark OpenSTA `read_vcd` power **`107.0 mW`** (core + 148 SRAM, `290.17 pJ/insn`) + **`152.0 mW`** (164-pad I/O ring) = **`259.0 mW`**.
- **`fe_lbuf` + `SYNC_PRED_SRAM=1` Whole-Core 55 nm Cut (`5398efce -> a2fff531` iso-flow):** Sync `$mem_v2` arrays `88 -> 136` (`+48` arrays / `+69.80 KiB`), whole-core `ICsprout55_9TSVT` FFs **`839,451 -> 512,801` (`-326,650` / `-38.91%`)**, standard-cell area **`17,085.36 -> 12,909.96 kGE` (`-4,175.40 kGE` / `-24.44%`)** (`products/w4_chimera_mpu/fpga/aws_f2/vu47p_post_opt_sizing.json`).
- **`ICsprout55_9T` Standard-Cell Primitives, Multi-VT & ISCA '25 XOR-Catalyst FE/IQ/ROB:** 5 dual-mode primitives (`19/19` PDK Verilog `equiv_simple`, `12/12` SBY incl. `5/5` mutants KILLED: `csa42` `-81.1%` delay, `viota` `-51.0%`, `picker` `-37.5%`, `tag64/90` `-19.5%/-36.7%`, `CKGTX2` ICG `-71.9%`); extending Pan & San Miguel (ISCA '25, DOI `10.1145/3695053.3730995`) + CLASP (MICRO-53 '20) into `mosaic_xor_fe_iq_comp` (**`-51.1%` FFs / `-35.5%` area / `-47.7%` MixVT leakage**, real-ELF bit-toggle reduction `-20.0%` CoreMark to `-64.4%` FP/Vec) and `mosaic_rob_pc_comp` (**`-70.2%` core PC FFs / `-35.9%` area**); 5 flagship blocks Multi-VT (`LVT+SVT+HVT`, `0%` area) achieved `-8.2%..-11.6%` delay AND **`-63.1%` SS125C static leakage (`170.20 -> 62.86 µW`)**. (`products/w4_chimera_mpu/pnr/icsprout55_cell_opt/`)

### 4.2 Historical 130 nm / 45 nm Baseline Closure (`41/41` Committed Macros)
- **Wave 23 (`ff0a4c51`):** `8/8` Wave 22 flagship macros (`mosaic_chimera_vm_fetch`, `mosaic_aux6_rename`, `mosaic_smt_shared_ctrl`, `mosaic_cfi_unit` × `IHP SG13G2` & `Nangate45`) closed to `0`-DRC / `0`-Hold / `+Setup` OpenRCX SPEF (`4/4` neg-controls KILLED).
- **Wave 22 Fixed Synchronous-Reset SDC Re-Signoff (`f530f4df`):** Hardened `run_wave22_pnr.py` (`3/3` + `rcx_nets=0/None` fail-closed) and replaced `set_false_path` on synchronous `rst_i` in `mosaic_l2_xor_comp.sdc` with explicit timed `set_input_delay` (`0.800 ns` SG13G2 / `0.250 ns` N45): re-closed **`0` DRC / `0` Hold / `+Setup` OpenRCX SPEF** on **IHP SG13G2** (`161.79 kGE`, `setup_WNS = +0.105 ns`, `hold_WNS = +0.224 ns`, `Fmax = 227.0 MHz`, `rcx_nets = 81,294`) and **Nangate45** (`123.20 kGE`, `setup_WNS = +0.213 ns`, `hold_WNS = +0.061 ns`, `Fmax = 852.5 MHz`, `rcx_nets = 66,185`).

### 4.3 Open Shuttle Tape-Out Sign-Off Gates (Explicitly Not Claimed Closed)
1. `ICsprout55 v2` OpenROAD runs currently use `estimated_lef_rc` (calibrated foundry RCX/StarRC rules pending shuttle release).
2. Foundry physical signoff (Calibre DRC/LVS, antenna, metal density, `NVT1/PVT1` multi-VT implant spacing) and official SRAM GDS/CDL merge ownership remain open shuttle prerequisites.

---

## 5. Verdict 3 — Cloud `AWS EC2 F2` (`XCVU47P`) Readiness

- **`cl_mosaicrv` Shell & Canonical Benchmarks (`a2fff531`, PASS):** `3,659` LUT6 (`0.28%` VU47P), `0` AXI `AWLOCK`/`ARLOCK`, PCIe FLR `9` cyc, `<8 µs` OCL watchdog neg-control caught in `257/257` cyc (`2.056 µs @ 125 MHz`, `SLVERR` clean recovery), and **`4/4` Spike-golden benchmarks PASS** through `cl_mosaicrv` (CoreMark `2.398` IPC, Dhrystone `2.289`, FP-Vec `0.767`, Wasm `1.871`).
- **Honest `XCVU47P` Sizing (`synth_xilinx -family xcup -uram`, `vu47p_post_opt_sizing.json`):**
  - **Before (`62cb4357`):** `2,003,585` LUT6 (`153.69%`), `533,010` FFs (`20.44%`), `890` BRAM36 equiv (`44.15%`).
  - **After (`a2fff531`):** **`1,688,784` LUT6 (`129.54%`, `-314,801` / `-15.71%`)**, **`330,555` FFs (`12.68%`, `-37.98%`)**, **`1,468` BRAM36 equiv (`72.82%`, `~959` / `47.57%` native Vivado SDP projection)**, `38` DSP48E2 (`0.42%`).
  - **Honest Routability Verdict:** Measured Yosys `abc -lut 6` still reports **`0` routable full-width cores under `<=65%` LUT6** (non-measured Vivado `LUT6_2` packing projection: `~1.098M–1.317M` = `84.2%–101.0%` raw). Remaining Phase 3 LUT6 bottlenecks are itemized in `vu47p_post_opt_sizing.json` (`u_core` self `492k`, `u_lq/u_disp/2×u_iq/u_rename` `442k`, `u_itlb/u_tlb` `103k`, `u_cvm_bridge` `94k`).
- **Dec 12–17 Cloud Execution Plan (`Vivado 2024.2`, `NOT_RUN_LOCAL`):**
  1. Run `products/w4_chimera_mpu/fpga/aws_f2/hdk/aws_build_dcp_from_cl.sh` on `f2.6xlarge` to obtain real Vivado `LUT6_2` utilization & timing.
  2. If full-width `W4_STD_PROD` exceeds Vivado `65%` routability, deploy the itemized Phase 3 FPGA logic/CAM cuts (or an explicit FPGA-bringup profile) to build the AFI and boot full upstream `Linux 6.x` `Image` + rootfs, Wasm, and `risc64_fixed32_v2` containers live on hardware.
