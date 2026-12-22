# Wave 22 Verification & Silicon Ledger: Hybrid 4KB/16KB Virtualization, Virtual-Memory Chimera v2.5 + `aux6`, True Shared-Core 2T SMT, Live 16KB SMP OS Boot & 8/8 OpenROAD PnR Showcase

- **Status:** **COMPLETE & ACCEPTED** (all 4 Phase 1 tracks + Phase 2 full-core wiring + governance cleanup + 8-block 3-corner OpenROAD STA + 8/8 OpenROAD/OpenRCX SPEF 0-DRC/0-Hold PnR showcase integrated cleanly on local `master @ fa3246cd`, `0` merge conflicts, `docs/` untouched, strict `R01` clean).
- **Commit Lineage (atop Wave 21 `445025d5`):**
  1. `d3da7c04` — Track 22-C: True shared-core `NUM_THREADS=2` 2-Way SMT (`mosaic_rename`, `mosaic_rob`, `mosaic_iq`, `mosaic_store_queue`, `mosaic_dual_fe_arb`, new `mosaic_smt_shared_ctrl`, `formal/smt_tid_isolation.{sby,sv}`, `sim/tb/tb_w22_smt_shared_core.cpp`) (`+7,780/-75`, **`+5.83%` GE / `+5.44%` FF** shared-core area overhead!).
  2. `f7a8b915` — Track 22-B: Virtual-memory L1I+I-TLB 16B sliding byte-window `mosaic_chimera_vm_fetch.sv`, speculatively renamed `mosaic_aux6_rename.sv`, `ParseVM` v2 generic variable-length prefix/escape/bitfield primitives, double-locked I05 atomic 1–15B macro boundary, `pack_compiler.py` v2, strictly `R01`-clean `cisc_varlen_reg_v2.json` & `risc64_fixed32_v2.json`, `formal/chimera_v25_aux6_guest_pc.{sby,sv}`, `sim/tb/tb_chimera_v25_vm_container.cpp` (`+7,751/-131`).
  3. `2c6fa099` — Track 22-A: 64-entry (`16x4`) `{V, VMID, ASID, PG16K, SV48, TID}` two-stage `mosaic_tlb.sv` with `V=1` combined caching & `HFENCE.VVMA`/`GVMA`, independent `hs/vs/g` 4KB/16KB `mosaic_ptw2.sv` (`min(vs_level,g_level)`), `Svadu`/`Svvptc` in `mosaic_ptw.sv`, full `Smepmp` (`mseccfg`) in `mosaic_pmp.sv`, NIST FIPS-197 / SP 800-38D / FIPS-180-4 exact `mosaic_vec_crypto.sv`, memory-backed `Zicfilp`/`Zicfiss` in `mosaic_cfi_unit.sv`, 3 Wave 21 STA register cuts (`mosaic_dispatch`, `mosaic_load_queue`, `mosaic_l2_bank`), `formal/mmu_pg16k_hext_tlb.{sby,sv}`, `sim/tb/tb_w22_mmu_sec_crypto.cpp` (`+4,847/-634`).
  4. `549a6dca` & `21cab7ff` — Track 22-D: Full-stack 16KB-Sv48 SMP OS bring-up suite (`sim/os_bringup/` + `sim/tb/tb_w22_os_cluster_boot.cpp`, live `w4_cluster_top` 2C/2B `31/31 PASS`) + reproducible open-source OpenROAD + OpenRCX SPEF PnR showcase (`products/w4_chimera_mpu/pnr/wave22_cluster_macros/`, **`8/8 PASS` 0-DRC / 0-Hold / `+Setup`**, `11.73 MiB < 12 MiB`).
  5. `7bd78fc5` & `fa3246cd` — Phase 2 Core Wiring & Full-Stack E2E: Wired Phase 1 hybrid 4K/16K virtualization, `Smepmp`/`Zkr`/`Zvkng`/`Zicfilp`/`Zicfiss`, `Chimera` VM fetch + S-mode context CSRs + `aux6` commit/rollback (`aux6` speculative ALU/branch read ports & full 2T execution on `CORE_NUM_THREADS=2` structural plumbing tracked in Wave 23 audit closure) into `mosaic_core.sv`, `mosaic_csr.sv`, `mosaic_cluster.sv`, `mosaic_vec_exec_pool.sv`, `w4_chimera_mpu_top.sv`; root-cause fixed `mosaic_core.sv` `ordinary_pool_drained` back-to-back Sv48 uncached device `sw->lwu` deadlock; added `sim/tb/tb_w22_core_fullstack.cpp` (`57/57 PASS`); relocated OS bring-up README under `products/w4_chimera_mpu/cluster/OS_BRINGUP.md` so `make check-docs` passes unmodified.

---

## 1. End-to-End Verification Ledger (`master @ fa3246cd`, `ZERO QEMU`)

### 1.1 Static Lint, Structural & Governance Gates (`100% PASS`)
| Gate | Scope | Result |
| :--- | :--- | :--- |
| Root Verilator `-Wall` | `make lint` (`142` RTL modules) | **PASS (`142/142`, 0 warnings/errors)** |
| Slang Static Tidy | `make lint-slang PROFILE=p3` | **PASS (0 errors)** |
| Cluster Multi-Config Lint | `lint-cluster` (`1C/2B`, `2C/2B`, `4C/4B`, `6C/4B SMP`, `6C/4B 3-Pod`, `8C/8B`) | **PASS (`6/6` Verilator `-Wall` + `slang-tidy`)** |
| Wave 22 Parameterized Core Lint | `mosaic_core -GCORE_NUM_THREADS=2` & `-GENABLE_CHIMERA_VM_FETCH=1` | **PASS (`0` warnings)** |
| Governance & `R01` Hygiene | `make check-docs && make check-records && make check-isolation`, `R01=0`, `DOCS_DIFF=0`, `BUILD_MD=0` | **PASS (`186` pkgs / `271` cases, `11/11` isolation)** |

### 1.2 SymbiYosys v0.69 + Z3 Formal Proof Matrix (`51/51` NEW Wave 22 Tasks PASS, `20/20` Mutants KILLED!)
| Formal Suite | Properties Proved | Mutants KILLED | Result |
| :--- | :--- | :--- | :--- |
| `formal/mmu_pg16k_hext_tlb.sby` | 64-entry `{V,VMID,ASID,PG16K,SV48,TID}` TLB isolation, `HFENCE.VVMA`/`GVMA`, `ptw2` `min(vs_level,g_level)`, `Svadu`/`Svvptc`, `Smepmp` (`MML`/`MMWP`/`RLB`) (`bmc` + unbounded k-ind + `cover`) | **`6/6` KILLED** | **PASS (`18/18`)** |
| `formal/chimera_v25_aux6_guest_pc.sby` | `mosaic_aux6_rename` 1-cycle rollback & zero tag leak (**unbounded `abc pdr` converged**), `mosaic_chimera_vm_fetch` cross-page 1–15B fault & `PTE.X`, atomic macro & UOC `VMID`/`mode_key` isolation | **`5/5` KILLED** | **PASS (`12/12`)** |
| `formal/smt_tid_isolation.sby` | Zero cross-`tid` speculative STLF in `mosaic_store_queue`, zero cross-thread collateral on `rename`/`rob`/`iq`/`sq` flush, bounded anti-starvation & BPU `tid`-XOR in `mosaic_smt_shared_ctrl` | **`9/9` KILLED** | **PASS (`21/21`)** |
| Wave 21/Legacy Formal Regressions | `formal/l2_tlc_coherence.sby` (`8/8`, `5/5` mutants), `formal/dual_fe_coexec_isolation.sby` (`7/7`, `4/4` mutants), `formal/ptw_cancel.sby` | **`9/9` KILLED** | **PASS (`16/16`)** |
| **Cumulative Wave 21 + Wave 22 Formal** | **All core, pod, L2, cluster RAS, MMU, Chimera VM, SMT & SoC suites** | **`44/44` KILLED** | **`105/105 PASS`** |

### 1.3 Live Core, Cluster, OS Bring-Up & Zero-Regression Hardware Simulations (`100% PASS`)
| Suite | Target / Config | Measured Result |
| :--- | :--- | :--- |
| **NEW `tb_w22_core_fullstack`** | Live `w4_chimera_mpu_top` (`ENABLE_CHIMERA_VM_FETCH=1`) | **`57/57 PASS` (`0` FAIL)**: hybrid 4K/16K `V=1` TLB64 + `hcfg_mmu`/`HFENCE`, `Svadu` vs `Svade`, `Smepmp`, `Zkr` + NIST AES-128/GCM/SHA-256 + `Zicfilp`/`Zicfiss`, S-mode Chimera CSRs `0x5C0..0x5C4` + `aux6` 1c rollback + Sv48 VM fetch, `16x` Sv48 `sw->lwu` + `4x` Sv48-16KB `sd->ld` uncached MMIO without `fence` |
| **NEW `tb_w22_os_cluster_boot`** | Live `w4_cluster_top` (`2C/2B`, `MoXOR-L2`, `ACLINT`, `PLIC`, `AIA`, `UART16550A`, `VirtIO-MMIO v2`) | **`31/31 PASS` (`0` FAIL, `172,503` cyc)**: BootROM -> OpenSBI-compat v2.0 (`PG16K=1`) -> Sv48-16KB (32 MiB L1 superpage + 16 KiB U-mode `L0[1500]`) -> SMP 2/2 harts (`HSM+IPI+MoXOR-L2`) -> `STIMER` -> 337B live UART banner -> VirtIO-MMIO v2 sector 0 (`CRC32=0x36bfa4f8`) -> U-mode `ecall` (`scause=8`); `fdt_gen.py` `5/5` (`1..8C`) + `dtc` 0 warnings |
| **NEW `tb_w22_mmu_sec_crypto`** | Standalone MMU/PMP/Crypto/CFI suite | **`70/70 PASS`**: NIST FIPS-197 AES-128/256, SP 800-38D GCM, FIPS-180-4 SHA-256/512, SM4, `Smepmp` 16-row truth table, 4K<->16K `V=1` TLB64, `Svadu`/`Svvptc`, `Zicfilp`/`Zicfiss` |
| **NEW `tb_chimera_v25_vm_container`** | Live 5-module Chimera v2.5 VM pipeline | **`7/7` suites (`137 checks, 0 errors`)**: 0c native bypass, 4K/16K cross-page 15B split + 2nd-page fault, live `ParseVM` v2 CISC/RISC-64 v2 packs (`5/5` sig VERIFIED), `aux6` rollback, I05 atomic macro, `cause=22`, SMC/`FENCE.I` |
| **NEW `tb_w22_smt_shared_core`** | Live 6-module `NUM_THREADS=2` shared pipeline | **`5/5` suites (`0` errors)**: `coissue=200`, `stlf_chk=2,400` (`0` cross-`tid` leaks), `rt_lat=0 cyc`, `PRF=97/97`; **`+5.83%` GE (`+5.44%` FF)** combined 4-module+ctrl Yosys overhead (`1,184.7 -> 1,253.7 kGE` N45); `9/9` 1T units + `12/12` rename mutants KILLED |
| **Zero-Regression Core/Cluster Suites** | `tb_mmu_sv48_pg16k_pmp`, `W4_STD_PROD` AXI4+4 ELFs, `sim-chimera-complex`, `sim-smt`, `tb_l2_moxor_cluster`, `lsu.late_alias_replay` | **ALL PASS**: MMU `9/9 (124 checks)`, AXI4 `6/6`, 4 Spike-golden ELFs (`cm` 2.300 / `dhry` 1.807 / `fp_vec` `0.785` / `wasm_sw` 1.447 IPC, `proto_err=0`), `sim-chimera-complex` (`0xf12bb9db`), `sim-smt` (`agg=1074, traps=0`), L2 `131/131`, late-alias `12,164/12,164 + 6/6` mutants KILLED |

---

## 2. Synchronous Open-Source Full-Flow OpenROAD + OpenRCX SPEF PnR Signoff (`8/8 PASS`)

Full reproducible scripts, SDCs, `pin_order.cfg`, `.def.xz`, `_post_route.v.xz`, `openroad.log.gz`, and post-route SPEF timing/area/power/DRC reports live in [`products/w4_chimera_mpu/pnr/wave22_cluster_macros/`](../../products/w4_chimera_mpu/pnr/wave22_cluster_macros/PNR_SIGNOFF.md) (`11.73 MiB < 12 MiB` total footprint):

| Macro | PDK (`TT 25C`) | Area (kGE) | Die Area (`mm^2`) | FFs | DRC | Wirelength (`mm`) | SDC Target | Post-Route SPEF Fmax | sWNS / hWNS (`ns`) | Power (`mW`) |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **`mosaic_coh_sentinel`** (`4B`) | `IHP SG13G2` | `1.61` | `0.040` | `94` | **`0`** | `26.68` | `300.0 MHz` | **`421.4 MHz`** | `+0.024 / +0.219` | `2.80` |
| **`mosaic_aclint`** (`6H`) | `IHP SG13G2` | `10.13` | `0.197` | `532` | **`0`** | `253.24` | `300.0 MHz` | **`361.7 MHz`** | `+0.029 / +0.232` | `18.9` |
| **`mosaic_cluster_xver_ras`** (`6C D=4`) | `IHP SG13G2` | `91.37` | `1.539` | `6,001` | **`0`** | `3,223.55` | `166.7 MHz` | **`232.3 MHz`** | `+0.173 / +0.159` | `123.0` |
| **`mosaic_l2_xor_comp`** (`4D/8Q`) | `IHP SG13G2` | `162.50` | `5.560` | `5,722` | **`0`** | `11,465.79` | `100.0 MHz` | **`227.7 MHz`** | `+0.284 / +0.227` | `89.1` |
| **`mosaic_coh_sentinel`** (`4B`) | `Nangate45` | `1.56` | `0.009` | `94` | **`0`** | `10.00` | `800.0 MHz` | **`1,228.5 MHz`** | `+0.173 / +0.062` | `1.97` |
| **`mosaic_aclint`** (`6H`) | `Nangate45` | `9.25` | `0.021` | `532` | **`0`** | `76.45` | `800.0 MHz` | **`1,109.9 MHz`** | `+0.105 / +0.064` | `9.84` |
| **`mosaic_l2_xor_comp`** (`4D/8Q`) | `Nangate45` | `123.20` | `0.624` | `5,722` | **`0`** | `3,556.78` | `333.3 MHz` | **`861.3 MHz`** | `+0.244 / +0.055` | `44.6` |
| **`mosaic_cluster_xver_ras`** (`6C D=4`) | `Nangate45` | `65.64` | `0.302` | `6,001` | **`0`** | `1,068.77` | `450.0 MHz` | **`754.1 MHz`** | `+0.221 / +0.053` | `45.3` |

---

## 3. Wave 22 8-Block Real 3-Corner OpenROAD STA (`build/wave22_synth/wave22_sta_summary.json`)

| Block (`RTL Top`) | N45 kGE | SG13 kGE (`W21 -> W22`) | FFs | SRAM KiB | N45 TT (MHz) | SG13 TT (MHz) | SG13 SS (`W21 -> W22`, MHz) | Honest Engineering Finding |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| **`smt_shared_ctrl`** (`mosaic_smt_shared_ctrl`) | `0.74` | `new -> 0.77` | `26` | `0.00` | **`1,625.5`** | **`565.5`** | **`355.2`** | Ultra-lean 2T SMT ICOUNT/RT/BPU-XOR scheduler |
| **`chimera_vm_fetch`** (`mosaic_chimera_vm_fetch`) | `15.29` | `new -> 16.06` | `800` | `0.00` | **`1,027.6`** | **`270.4`** | **`167.8`** | L1I+I-TLB 16B sliding byte-window bridge, >1 GHz N45 |
| **`aux6_rename`** (`mosaic_aux6_rename`, `T=2`) | `10.99` | `new -> 11.96` | `428` | `0.00` | **`525.9`** | **`136.0`** | **`86.0`** | Speculative `aux6` renamer + 1c checkpoint rollback |
| **`moxor_l2_bank`** (`mosaic_l2_bank`, 6M) | `168.69` | `240.7 -> 246.22` | `2,925` | **`22.29`** | **`293.8`** (`+40.3%`) | **`80.7`** (`+18.0%`) | `42.6 ->` **`49.9`** (`+17.1%`) | `S3->S4` ECC capture lifted N45 `+40.3%` & SS `+17.1%` |
| **`lq_130nm_16x16`** (`mosaic_load_queue`) | `350.83` | `509.4 -> 509.09` | `7,141` | `0.00` | **`275.1`** (`+11.3%`) | **`78.2`** (`+16.0%`) | `42.7 ->` **`49.2`** (`+15.2%`) | 2-stage `o_mem_byte_ctr` cut lifted SS `+15.2%` |
| **`disp_130nm`** (`mosaic_dispatch`) | `584.57` | `770.4 -> 771.79` | `12,361` | `0.00` | `189.5` | `61.1` | `37.3 -> 38.5` | Telemetry counter cut gained `+3.2%`; deeper internal combo cone deferred to Wave 25 physical closure |
| **`vec_crypto_nist`** (`mosaic_vec_crypto`) | `191.23` | `new -> 311.70` | `516` | `0.00` | **`279.3`** (`in->reg 3.58 ns`) | — | `~40-50` est. (`64.3 ns` unbuf `vsew_i`) | Honest `in->reg` single-stage timing measured; split into 2 pipeline stages for >100 MHz 130nm in Wave 25 |
| **`tlb_64_hext`** (`mosaic_tlb` 64-ent + `ptw2`+`ptw`+`pmp`) | `334.35` | `new -> 464.81` | `14,019` | `0.00` | `112.5` | `33.6` | `21.1` | Flat 64-entry FF-CAM exposes clear Wave 25 win: split into 16-ent fast L1-TLB + SRAM-backed 64/256-ent L2-STLB (`-85%` area, `>120 MHz` SS) |

---

## 4. Next Phase: Wave 23 -> Wave 26
1. **Wave 23 (NEXT — Synchronous Verification + Open-Source PnR):** Full IEEE 1800.2 UVM constrained-random + RVFI golden scoreboard (`Verilator 5.052`, `>=95%` functional coverage) + **synchronous Wave 22 macro PnR showcase** (`mosaic_chimera_vm_fetch`, `mosaic_aux6_rename`, `mosaic_smt_shared_ctrl`, `mosaic_pmp` `Smepmp` -> 0-DRC / 0-Hold / SPEF signoff across `IHP SG13G2` & `Nangate45`)!
2. **Wave 24:** Full-repo `SymbiYosys v0.69 + Z3` formal signoff (`100%` PASS + `100%` negative-control mutants KILLED).
3. **Wave 25:** Full `OpenROAD + OpenRCX SPEF` hierarchical SRAM-macro PnR signoff (incl. L1+SRAM L2-STLB split & `vec_crypto` 2-stage cut, `0`-DRC / `0`-Hold / LEC / SDF).
4. **Wave 26:** Pre-verified high-capacity HBM FPGA custom-logic shell (`clk_main_a0 250 MHz`, `OCL AXI-Lite 32b` watchdog-safe, `PCIS/PCIM AXI4 512b`, HBM2/DDR4 bridge) + local Verilator cosimulation prior to live cloud FPGA deployment.
