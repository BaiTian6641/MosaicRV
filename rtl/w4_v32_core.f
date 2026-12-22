// Canonical W4 Chimera-Omni v3.2 Active Core RTL Filelist (Unified Nano/Omni R01 == 0)
// Usage from repository root:
//   slang --std 1800-2017 --single-unit -I<sku_rtl> -f rtl/w4_v32_core.f -f rtl/w4_v31_legacy_compat.f ...
//   yosys read_slang ... -f rtl/w4_v32_core.f -f rtl/w4_v31_legacy_compat.f ...
// Note: Pass `-f rtl/w4_v31_legacy_compat.f` alongside this filelist when
// elaborating `mosaic_core.sv` (for the gated legacy generate arms) or running
// `-GLEGACY_PVM_FE_EN=1`.

+incdir+rtl/common
+incdir+rtl/core/sram
+incdir+rtl/core/frontend
+incdir+rtl/core/chimera
+incdir+rtl/core/mmu
+incdir+rtl/core/backend
+incdir+rtl/core/fpu_vpu
+incdir+rtl/core/lsu_cache
+incdir+rtl/soc

// --- Core Packages ---
rtl/common/mosaic_pkg.sv
rtl/common/mosaic_uop_pkg.sv
rtl/common/mosaic_htlb_pkg.sv
rtl/core/backend/mosaic_core_internal_pkg.sv
rtl/core/chimera/mosaic_chimera_v32_pkg.sv

// --- Common Primitives & SRAM Wrappers ---
rtl/common/mosaic_icg.sv
rtl/common/mosaic_fifo.sv
rtl/common/mosaic_skid_buffer.sv
rtl/common/mosaic_arbiter.sv
rtl/common/mosaic_result_fifo.sv
rtl/core/sram/mosaic_ram.sv
rtl/core/sram/mosaic_sram_1rw.sv
rtl/core/sram/mosaic_sram_1r1w.sv

// --- Frontend (Fetch, BPU, Decode, Dual-FE Arbiter, ICache) ---
rtl/core/frontend/mosaic_branch_cmp.sv
rtl/core/frontend/mosaic_branch_target.sv
rtl/core/frontend/mosaic_decoder.sv
rtl/core/frontend/mosaic_dual_fe_arb.sv
rtl/core/frontend/mosaic_fetch.sv
rtl/core/frontend/mosaic_icache.sv
rtl/core/frontend/mosaic_idec_queue.sv
rtl/core/frontend/mosaic_predictor.sv
rtl/core/frontend/mosaic_redirect_arb.sv
rtl/core/frontend/mosaic_core_decode_group.sv
rtl/core/frontend/mosaic_core_fe_fetch_ftq.sv
rtl/core/frontend/mosaic_core_fe_fusion_iq.sv

// --- Chimera v3.2 Unified Parameterized Frontend & Programmable Microcode (R01 == 0) ---
rtl/core/chimera/mosaic_chimera_elastic_q_v32.sv
rtl/core/chimera/mosaic_chimera_bndry_predec_v32.sv
rtl/core/chimera/mosaic_chimera_d0_slicer_v32.sv
rtl/core/chimera/mosaic_chimera_d1_d2_pipe_v32.sv
rtl/core/chimera/mosaic_chimera_microstate_v32.sv
rtl/core/chimera/mosaic_chimera_dyn_engine_v32.sv
rtl/core/chimera/mosaic_slot0_hook_cam_v32.sv
rtl/core/chimera/mosaic_chimera_ucode_patch_ctrl_v32.sv
rtl/core/chimera/mosaic_chimera_d3_fuser.sv
rtl/core/chimera/mosaic_chimera_v32_fe_top.sv

// --- Chimera-Omni v3.1/v3.2 Core Integration, Bridge & L1/L2-UOC ---
rtl/core/chimera/mosaic_slot0_hook_cam.sv
rtl/core/chimera/mosaic_chimera_bndry_predec.sv
rtl/core/chimera/mosaic_chimera_d0_slicer.sv
rtl/core/chimera/mosaic_chimera_microstate.sv
rtl/core/chimera/mosaic_chimera_d1_d2_pipe.sv
rtl/core/chimera/mosaic_chimera_v31_fe_top.sv
rtl/core/chimera/mosaic_chimera_uop_bridge.sv
rtl/core/chimera/mosaic_chimera_uop_cache.sv
rtl/core/chimera/mosaic_chimera_l2_uoc.sv
rtl/core/chimera/mosaic_core_chimera_v31_fe.sv

// --- Hierarchical MMU (L1-I/D TLB, 512-entry L2-STLB, PTW2, PMP, PMASK) ---
rtl/core/mmu/mosaic_l1_tlb.sv
rtl/core/mmu/mosaic_l2_stlb.sv
rtl/core/mmu/mosaic_hier_mmu.sv
rtl/core/mmu/mosaic_ptw.sv
rtl/core/mmu/mosaic_ptw2.sv
rtl/core/mmu/mosaic_pmask.sv
rtl/core/mmu/mosaic_pmp.sv
rtl/core/mmu/mosaic_tlb.sv
rtl/core/mmu/mosaic_mmu_v31.sv
rtl/core/mmu/mosaic_core_mmu_pmp_subsys.sv

// --- FPU (IEEE-754 + Native FP80), 4-Lane UVRF & RVV 1.0 VPU ---
rtl/core/fpu_vpu/mosaic_fpu_pipe_deep.sv
rtl/core/fpu_vpu/mosaic_fpu.sv
rtl/core/fpu_vpu/mosaic_fp_unit.sv
rtl/core/fpu_vpu/mosaic_uvrf.sv
rtl/core/fpu_vpu/mosaic_vrf.sv
rtl/core/fpu_vpu/mosaic_vpu_pipe128.sv
rtl/core/fpu_vpu/mosaic_vec_alu.sv
rtl/core/fpu_vpu/mosaic_vec_cfg.sv
rtl/core/fpu_vpu/mosaic_vec_chain.sv
rtl/core/fpu_vpu/mosaic_vec_crypto.sv
rtl/core/fpu_vpu/mosaic_vec_desc.sv
rtl/core/fpu_vpu/mosaic_vec_exec_pool.sv
rtl/core/fpu_vpu/mosaic_vec_fp.sv
rtl/core/fpu_vpu/mosaic_vec_lsu.sv
rtl/core/fpu_vpu/mosaic_vec_rep.sv
rtl/core/fpu_vpu/mosaic_vec_restart.sv
rtl/core/fpu_vpu/mosaic_core_vec_subsys.sv
rtl/core/fpu_vpu/mosaic_core_uvrf_aux_omni.sv

// --- LSU, Caches, Tile-L0, WCB, Ztso Snoop & Post-Decode Prefetch ---
rtl/core/lsu_cache/mosaic_ztso_snoop.sv
rtl/core/lsu_cache/mosaic_amo_alu.sv
rtl/core/lsu_cache/mosaic_amo_unit.sv
rtl/core/lsu_cache/mosaic_cache_bank.sv
rtl/core/lsu_cache/mosaic_cache_line_bridge.sv
rtl/core/lsu_cache/mosaic_cache.sv
rtl/core/lsu_cache/mosaic_l1_cache_path.sv
rtl/core/lsu_cache/mosaic_llb.sv
rtl/core/lsu_cache/mosaic_load_queue.sv
rtl/core/lsu_cache/mosaic_locality_path.sv
rtl/core/lsu_cache/mosaic_lsu_endpoint.sv
rtl/core/lsu_cache/mosaic_lsu_pool.sv
rtl/core/lsu_cache/mosaic_lt_classifier.sv
rtl/core/lsu_cache/mosaic_mpp_gate.sv
rtl/core/lsu_cache/mosaic_mshr.sv
rtl/core/lsu_cache/mosaic_owner_fsm.sv
rtl/core/lsu_cache/mosaic_postdec_mpp.sv
rtl/core/lsu_cache/mosaic_prefetch.sv
rtl/core/lsu_cache/mosaic_reservation.sv
rtl/core/lsu_cache/mosaic_store_queue.sv
rtl/core/lsu_cache/mosaic_tile_l0_bank.sv
rtl/core/lsu_cache/mosaic_tile_l0.sv
rtl/core/lsu_cache/mosaic_tile_rc.sv
rtl/core/lsu_cache/mosaic_wcb.sv
rtl/core/lsu_cache/mosaic_core_prod_tile_l0.sv
rtl/core/lsu_cache/mosaic_core_l1d_lsu_ctrl.sv

// --- Backend (Rename, Dispatch, IQ, ROB, ALU/MDU/AGU, Flags, CSR, Core Top) ---
rtl/core/backend/mosaic_alu.sv
rtl/core/backend/mosaic_aux6_rename.sv
rtl/core/backend/mosaic_bottleneck_ctrl.sv
rtl/core/backend/mosaic_cfi_unit.sv
rtl/core/backend/mosaic_cluster_bypass.sv
rtl/core/backend/mosaic_cluster.sv
rtl/core/backend/mosaic_csa_agu.sv
rtl/core/backend/mosaic_csr.sv
rtl/core/backend/mosaic_dataflow_fusion.sv
rtl/core/backend/mosaic_dispatch.sv
rtl/core/backend/mosaic_dual_flags_rename.sv
rtl/core/backend/mosaic_h_exec.sv
rtl/core/backend/mosaic_imc.sv
rtl/core/backend/mosaic_interrupt.sv
rtl/core/backend/mosaic_iq.sv
rtl/core/backend/mosaic_lane_broker.sv
rtl/core/backend/mosaic_macro_desc.sv
rtl/core/backend/mosaic_md_unit.sv
rtl/core/backend/mosaic_muldiv.sv
rtl/core/backend/mosaic_preview_token.sv
rtl/core/backend/mosaic_prf.sv
rtl/core/backend/mosaic_rename_st_pipe0.sv
rtl/core/backend/mosaic_rename_st_pipe1.sv
rtl/core/backend/mosaic_rename_smt.sv
rtl/core/backend/mosaic_rename.sv
rtl/core/backend/mosaic_retire.sv
rtl/core/backend/mosaic_rob.sv
rtl/core/backend/mosaic_rva23_opt_unit.sv
rtl/core/backend/mosaic_shadow_dvr.sv
rtl/core/backend/mosaic_smt_shared_ctrl.sv
rtl/core/backend/mosaic_steering.sv
rtl/core/backend/mosaic_wb_arbiter.sv
rtl/core/backend/mosaic_core_tma_pmu.sv
rtl/core/backend/mosaic_core_exec_clusters.sv
rtl/core/backend/mosaic_core_sys_commit_pmu.sv
rtl/core/backend/mosaic_core.sv
