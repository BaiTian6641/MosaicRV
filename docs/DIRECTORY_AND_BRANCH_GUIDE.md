# MosaicRV Directory Hierarchy & Branch Governance Guide

This guide defines the consolidated directory structure introduced on **`release/w4-v3.1-unified`** and extended by **Chimera v3.2** (`feat/chimera-v32-unified` and `feat/w15-v5.7-chimera-nano-v32`), the separation between active production assets and historical archives, canonical RTL filelists, and Git branch/tag lifecycle rules.

---

## 1. Active Production Tree vs. `archive/`

### Active Directories

| Path | Ownership & Contents |
| :--- | :--- |
| `rtl/common/` | Core SystemVerilog packages (`mosaic_pkg.sv`, `mosaic_uop_pkg.sv`, `mosaic_htlb_pkg.sv`) and shared primitives (`mosaic_icg.sv`, `mosaic_fifo.sv`, `mosaic_skid_buffer.sv`, `mosaic_arbiter.sv`, `mosaic_result_fifo.sv`). |
| `rtl/core/frontend/` | Native instruction fetch, BPU, RV64 decoder, ICache, decode queue, redirect arbiter, `mosaic_dual_fe_arb.sv`, and modularized `mosaic_core` frontend stages (`mosaic_core_decode_group.sv`, `mosaic_core_fe_fetch_ftq.sv`, `mosaic_core_fe_fusion_iq.sv`). |
| `rtl/core/chimera/` | **Unified Chimera v3.2 + Certified v3.1 Chimera RTL**: `mosaic_chimera_v32_pkg.sv`, `mosaic_chimera_bndry_predec_v32.sv`, `mosaic_chimera_d0_slicer_v32.sv`, `mosaic_chimera_d1_d2_pipe_v32.sv`, `mosaic_chimera_microstate_v32.sv`, `mosaic_chimera_dyn_engine_v32.sv`, `mosaic_chimera_elastic_q_v32.sv`, `mosaic_slot0_hook_cam_v32.sv`, `mosaic_chimera_ucode_patch_ctrl_v32.sv`, `mosaic_chimera_v32_fe_top.sv`, plus certified v3.1 modules (`mosaic_chimera_uop_cache.sv`, `mosaic_core_chimera_v31_fe.sv`, `mosaic_chimera_uop_bridge.sv`, etc.). Strictly `R01 == 0`. |
| `rtl/core/mmu/` | Hierarchical MMU (`mosaic_mmu_v31.sv`, `mosaic_hier_mmu.sv`, `mosaic_l1_tlb.sv`, `mosaic_l2_stlb.sv`, `mosaic_ptw2.sv`, `mosaic_ptw.sv`, `mosaic_tlb.sv`, `mosaic_pmp.sv`, `mosaic_pmask.sv`, `mosaic_core_mmu_pmp_subsys.sv`). |
| `rtl/core/backend/` | Slim structural `mosaic_core.sv` (`6,824` L, down from `47,313` L) + `mosaic_core_internal_pkg.sv`, `mosaic_core_exec_clusters.sv`, `mosaic_core_sys_commit_pmu.sv`, `mosaic_core_tma_pmu.sv`, modularized `mosaic_rename.sv` (`st_pipe0`/`st_pipe1`/`smt`), dispatch, IQ, ROB, retire, PRF, ALU, MDU, `mosaic_csa_agu.sv`, `mosaic_dual_flags_rename.sv`, `mosaic_aux6_rename.sv`, CSR/H-ext/interrupts/CFI, cluster/pod/SMT/lockstep modules (`mosaic_fused_dualcore.sv`). |
| `rtl/core/fpu_vpu/` | Modularized IEEE-754 + native FP80 FPU (`mosaic_fpu.sv`, `mosaic_fpu_pipe_deep.sv`, `mosaic_fpu_numeric.svh`, `mosaic_fpu_shared_funcs.svh`, `mosaic_fpu_deep_helpers.svh`, `mosaic_fp_unit.sv`), 4-lane sliced `mosaic_uvrf.sv`, `mosaic_core_uvrf_aux_omni.sv`, `mosaic_core_vec_subsys.sv`, and RVV 1.0 VPU + vector crypto units. |
| `rtl/core/lsu_cache/` | LQ/SQ, LSU pool, AMO, L1/L2 caches, `mosaic_tile_l0*`, `mosaic_core_prod_tile_l0.sv`, `mosaic_core_l1d_lsu_ctrl.sv`, `mosaic_l2_xor_comp.sv`, `mosaic_wcb.sv`, `mosaic_ztso_snoop.sv`, `mosaic_postdec_mpp.sv`, and coherence fabric blocks. |
| `rtl/core/sram/` | Generic SRAM/RAM wrappers (`mosaic_sram_1rw.sv`, `mosaic_sram_1r1w.sv`, `mosaic_ram.sv`). Foundry hard-macro binders live under `products/w4_chimera_mpu/nodes/`. |
| `rtl/soc/` | SoC peripherals (`mosaic_aclint.sv`, `mosaic_plic.sv`, `mosaic_aplic.sv`, `mosaic_imsic.sv`, `mosaic_jtag_dtm.sv`, `mosaic_debug_dm.sv`, `mosaic_uart16550.sv`, `mosaic_virtio_mmio.sv`, `mosaic_soc.sv`, `mosaic_system_top.sv`). |
| `products/w4_chimera_mpu/` | Product wrappers (`w4_chimera_mpu_top.sv`), AXI4/TileLink/Wishbone bridges & tops, multi-core `w4_cluster_top.sv`, SKU manifests, foundry node SRAM wrappers (`nodes/icsprout55/`), and physical-design scripts. |
| `sw/millicode/` | Certified `<= 16 KiB` CRC-32C signed Millicode ROM (`millicode_v31.bin`, `millicode_v31_rom.h`, `x87_transcendentals.c`, `rvv_string_ops.S`, `hs_idt_inject.S`, 160-digit oracle verifier). |
| `sw/packs_v32/` | Universal `"CP32"` CRC-32C signed Pack v3.2 & Post-Silicon Errata compiler (`pack_v32_compiler.py`), `8` definitions (`defs/*.json`: `mpy_v6_v32`, `quickjs_bc_v32`, `wasm2_v32`, `thumb2_v32`, `aarch64_v32`, `x86_64_v32`, `ebpf_v32`, `rv64_errata_patch_v32`), generated `.cp32`/`.hex` images, C header bundle, and manifest. |
| `sw/packs_v3/` | Certified W4 v3.1 Pack v3 compiler (`pack_v3_compiler.py`), `14` ISA definitions (`defs/*.json`), signed `.p3bin` artifacts, frozen-binary auditor, and signoff runner. |
| `sw/chimera_stack/` | Three-domain SW stack (`chimera_vm/`, `chimera_container/`, `thunklibs/`, `u200_ddr4_bringup/`, `run_sw_stack_verify.sh`). |
| `sim/tb/w4_v32/` | Chimera v3.2 unified frontend (`tb_v32_fe_unified.cpp`), post-silicon errata/microcode patching (`tb_v32_ucode_errata_patch.cpp`), eBPF stress (`tb_v32_ebpf_stress.cpp`), and extreme RFC 9669 eBPF differential-fuzz/XDP/sandbox suite (`tb_v32_ebpf_extreme.cpp`), plus `merge_v32_signoff.py`. |
| `sim/tb/w4_v31/` | Active W4 v3.1 full-core, SW stack, Pack v3, millicode, MMU/FP80, UVRF, cluster/OS boot (`tb_w22_os_cluster_boot.cpp`), and `w4_largeapp_nested_jit/` suites. |
| `sim/tb/common/` | Shared C++ TB helpers (`mosaic_timed_window.hpp`, `moxor_l2_writeback_cases.h`, etc.) and Python RVV oracles. |
| `sim/tb/unit_sv/` | Registered SV unit wrappers referenced by `tests/unit/registry.json`. |
| `formal/chimera_v32/` | SymbiYosys formal suites (`ucode_errata_patch_v32.sby`, `elastic_q_and_tos_v32.sby`, `decoder_regmap_varint_v32.sby`, `ebpf_bndry_safepoint_i08_v32.sby`), killed negative-control mutants, Yosys synthesis checks (`run_v32_formal_and_synth.py`), and `receipts.json`. |
| `tools/vcu1525_pcie_bench/` | Reusable Xilinx VCU1525 PCIe Gen3 x4 + JTAG-AXI + `SYSMONE4` verification platform (`vcu1525_ctl.py`, RTL, Vivado Tcl, XDC). |
| `results/signoff/` | Concise canonical signoff JSON/MD reports (`~928 KiB`, 16 files). |

### Canonical RTL Filelists (`rtl/*.f`)

| Filelist | Purpose |
| :--- | :--- |
| `rtl/w4_v32_core.f` | Ordered active W4 / Unified Chimera v3.2 `+incdir+` paths, core packages, all `rtl/core/chimera/*_v32.sv` modules, and core domains. |
| `rtl/w4_v31_core.f` | Ordered certified W4 v3.1 `+incdir+` paths, core packages, and all active `.sv` modules (for `slang`, `slang-tidy`, `yosys read_slang`, and full-list flows). |
| `rtl/w4_v31_legacy_compat.f` | Adds `+incdir+archive/rtl_legacy_chimera` and the `11` archived Gen-1/v2/v2.5 Chimera, legacy unconv, and legacy pod `.sv` files needed for `-GLEGACY_PVM_FE_EN=1`, `-GGENERATE_UNCONV=1`, or `-GTRUE_POD_EN=0` compatibility. |
| `rtl/w4_v31_vlib.f` | Pure `+incdir+` and `-y` library search directories for Verilator on-demand module resolution across active `rtl/` domains. |
| `rtl/w4_v31_legacy_vlib.f` | Adds `+incdir+archive/rtl_legacy_chimera` and `-y archive/rtl_legacy_chimera` for Verilator flows. |

---

## 2. Historical Archive & Option A Checkout Compaction

| Archive Location | Contents |
| :--- | :--- |
| `archive/rtl_legacy_chimera/` | `16` retired Gen-1/v2/v2.5 Chimera, legacy unconv, and retired synthetic pod RTL files not active under default `CHIMERA_V31_FE_EN=1, LEGACY_PVM_FE_EN=0, GENERATE_UNCONV=0, TRUE_POD_EN=1`. Still checked by `--check-r01` (`R01 == 0`) and usable via `rtl/w4_v31_legacy_compat.f`. |
| `archive/sim_prototypes/` | 71 Wave 1..27 / v1 / v2 / v2.5 standalone prototype TBs and `wave17_stress/`. |
| `archive/docs_history/` | 21 early September 2026 planning drafts (`stage-0..10`, `architecture-review.md`, etc.) and 4 root research notes. |
| `archive/results_history/` | Compact historical wave reports, `PROGRESS.md`, `REVISION.md`, and early JSON artifacts (`~8.5 MiB`). |

### Option A Raw Trace Dump Compaction (`2.90 GiB` -> `~120 MiB`)
Prior to consolidation, `2.79 GiB` (`3,691` files) of duplicated raw v0.43 bring-up `events.txt`, `capture.json`, and `.elf` dumps under `results/unit/`, `results/suites/`, `results/reference/`, `results/replays/`, `results/controls/`, and `results/v043/` accounted for `96.5%` of every Git worktree checkout. Under Option A, those raw dumps were removed from `HEAD` on `release/w4-v3.1-unified` (shrinking a fresh checkout by **24x**) while remaining 100% preserved in Git object history at commit `46a84965` (`archive/w4-v3.1-core-unified`).

---

## 3. Consolidated Branch & Historical Tag Governance

```mermaid
flowchart TD
    M["master / c3fc7be5 (Legacy W26/W27 Baseline)"]
    W15["origin/feat/w15-v5.6-uoc-snoop (df505c11)\nFROZEN Independent W1.5 Lake Wingra Track"]
    VCU["origin/feat/vcu1525-pcie-bench (638c53ea)\nVCU1525 PCIe Gen3 x4 Platform"]
    CORE["origin/feat/w4-v31-core-unified (46a84965)\nCertified W4 v3.1 Core RTL"]
    P5A["origin/feat/w4-v31-p5a-millicode (ff7579d7)\n16 KiB Millicode ROM"]
    P5B["origin/feat/w4-v31-p5b-pack-v3 (ba6c5aa2)\n14-ISA Pack v3 Suite"]
    P6A["origin/feat/w4-v31-p6a-sw-stack (0e7b651a)\nThree-Domain SW Stack + U200 Kit"]
    REL["release/w4-v3.1-unified (c671b821)\nFrozen Certified W4 v3.1 Baseline"]
    V32["feat/chimera-v32-unified\nUnified Chimera v3.2 FE + Omni v3.2 + Pack v3.2"]
    W15V32["feat/w15-v5.7-chimera-nano-v32\nW1.5 Lake Wingra + Vendored Nano v3.2 FE (PROFILE_NANO=1)"]

    M --> W15
    W15 --> VCU
    W15 --> W15V32
    M --> CORE
    CORE --> P5A
    P5A --> P5B
    P5A --> P6A
    CORE --> REL
    P5B --> REL
    P6A --> REL
    VCU -->|"cherry-pick tools/vcu1525_pcie_bench/ only"| REL
    REL --> V32
    V32 -->|"sync rtl/core/chimera/*_v32.sv (PROFILE_NANO=1)"| W15V32
```

### Non-Destructive Historical Tagging (`archive/tag_historical_milestones.sh`)

To pin all 18 certified historical W4, W1.5, and VCU1525 milestone commits with annotated Git tags before retiring old remote feature branches:

```bash
# 1. Inspect exact commands without modifying refs (default --dry-run)
bash archive/tag_historical_milestones.sh --dry-run

# 2. Create local annotated tags under archive/* (never deletes branches or pushes)
bash archive/tag_historical_milestones.sh --apply

# 3. Review locally, then push only when ready
git tag -l 'archive/*' -n1
```
