// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_core_l1d_lsu_ctrl -- L1D/LSU Controller, NB-LD Tracker, Prefetcher, WCB, MDP, 3x CSA AGU & Store Auth
//
// Pure structural modularization (zero behavioral, cycle, or timing changes).
// ============================================================================

`default_nettype none

`include "mosaic_core_internal_pkg.sv"
`ifndef VERILATOR
`ifndef MOSAIC_ICG_SV_
`include "mosaic_icg.sv"
`endif
`ifndef MOSAIC_WCB_SV_
`include "mosaic_wcb.sv"
`default_nettype none
`endif
`endif

module mosaic_core_l1d_lsu_ctrl
  import mosaic_core_internal_pkg::*;
#(
    parameter bit                    CORE_ZTSO_SNOOP_EN = 1'b0,
    parameter bit                    ENABLE_W22_CSRS = 1'b0,
    parameter bit                    W27_CONFLICT_ST_ARB_EN = 1'b0,
    parameter bit                    HIER_MMU_V31_EN = 1'b0,
    parameter logic [CORE_HART_W-1:0] CORE_HART_ID = '0,
    parameter bit                    POD_F2_LEAN = 1'b0,
    parameter bit                    CORE_UVRF_EN = 1'b0,
    parameter bit                    CORE_WCB_ACT_EN = 1'b0,
    parameter bit                    CORE_LINMEM_IMM_PREFOLDED = 1'b0
) (
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                              br_rec_fire_c,
    input  logic [CORE_OCC_W-1:0]             br_rec_keep_cnt_c,
    input  logic [CORE_ROB_N-1:0]             br_rec_younger_mask_c,
    input  logic                              cache_en_i,
    input  logic [CORE_XLEN-1:0]              cas_exp_val_c,
    input  logic                              cas_hi_pmp_wait_c,
    input  logic                              cas_q_any_live_q,
    input  logic [CORE_RGEN_W-1:0]            cas_q_hi_rob_gen_q,
    input  logic [CORE_IDX_W-1:0]             cas_q_hi_rob_idx_q,
    input  mosaic_uop_pkg::wb_event_t         cas_q_hi_wb_ev,
    input  logic                              cas_q_hi_wb_pend_q,
    input  logic [4:0]                        cas_q_rs2_q,
    input  logic [63:0]                       cfi_dmem_req_addr_c,
    input  logic                              cfi_dmem_req_valid_c,
    input  logic [63:0]                       cfi_dmem_req_wdata_c,
    input  logic                              cfi_dmem_req_we_c,
    input  logic [5:0]                        cfi_exc_cause_w,
    input  logic                              cfi_exc_valid_w,
    input  logic [1:0]                        cfi_mem_pbmt_q,
    input  logic                              cfi_xl_req_kind_w_c,
    input  logic [63:0]                       cfi_xl_req_va_c,
    input  logic                              cfi_xl_req_valid_c,
    input  logic                              chimera_inj_en_i,
    input  logic                              clk,
    input  logic [CORE_EWU_N*CORE_IGEN_W-1:0] core_wux_gen,
    input  logic [CORE_EWU_N*CORE_TAG_W-1:0]  core_wux_tag,
    input  logic [CORE_EWU_N*CORE_XLEN-1:0]   core_wux_val,
    input  logic [CORE_EWU_N-1:0]             core_wux_valid,
    input  logic [63:0]                       csr_henvcfg,
    input  logic [63:0]                       csr_hgatp,
    input  logic [63:0]                       csr_hptw_cfg,
    input  logic [1:0]                        csr_hptw_guest_fmt,
    input  logic [63:0]                       csr_menvcfg,
    input  logic [63:0]                       csr_mseccfg,
    input  logic                              csr_pmp_or_sec_we_c,
    input  logic [1:0]                        csr_priv,
    input  logic [63:0]                       csr_satp,
    input  logic [63:0]                       csr_scfg_chimera,
    input  logic [63:0]                       csr_senvcfg,
    input  logic [63:0]                       csr_sguest_base0,
    input  logic [63:0]                       csr_sguest_base1,
    input  logic [63:0]                       csr_slinmem_base,
    input  logic [63:0]                       csr_slinmem_limit,
    input  logic                              csr_v,
    input  logic                              csr_v_xl,
    input  logic [63:0]                       csr_vsatp,
    input  logic [63:0]                       csr_vsstatus,
    input  logic                              cvm_active_c,
    input  logic                              cvm_active_lm_guard_w,
    input  logic [63:0]                       cvm_dc_inv_addr_w,
    input  logic                              cvm_dc_inv_valid_w,
    input  logic                              cvm_itlb_cancel_c,
    input  logic                              cvm_smc_drain_wcb_w,
    input  logic                              cvm_smc_replay_pend_w,
    input  logic                              data_v_xl,
    input  mosaic_pkg::decode_ctl_t           dbuf_ctl [0:CORE_ALLOC_N-1],
    input  logic [CORE_XLEN-1:0]              dbuf_pc [0:CORE_ALLOC_N-1],
    input  logic                              dc_cpu_req2_ready,
    input  logic                              dc_cpu_req_ready,
    input  mosaic_uop_pkg::mem_rsp_t          dc_cpu_rsp,
    input  mosaic_uop_pkg::mem_rsp_t          dc_cpu_rsp2,
    input  logic [CORE_DC_ID_W-1:0]           dc_cpu_rsp2_id,
    input  logic [63:0]                       dc_cpu_rsp2_line_pa,
    input  logic                              dc_cpu_rsp2_line_valid,
    input  logic                              dc_cpu_rsp2_valid,
    input  logic [CORE_DC_ID_W-1:0]           dc_cpu_rsp_id,
    input  logic [63:0]                       dc_cpu_rsp_line_pa,
    input  logic                              dc_cpu_rsp_line_valid,
    input  logic                              dc_cpu_rsp_valid,
    input  mosaic_uop_pkg::mem_req_t          dc_mem_req,
    input  logic                              dc_mem_req_cpu,
    input  logic [CORE_DC_ID_W-1:0]           dc_mem_req_id,
    input  logic [1:0]                        dc_mem_req_pbmt,
    input  logic                              dc_mem_req_valid,
    input  logic                              dc_mem_rsp_ready,
    input  logic                              dc_snoop_busy_w,
    input  logic                              dc_unused_cpu_rsp2_epoch,
    input  logic                              dc_unused_cpu_rsp_epoch,
    input  logic [2:0]                        dc_unused_cpu_rsp_len,
    input  logic                              dc_unused_dbg_dirty,
    input  logic                              dc_unused_dbg_valid,
    input  logic                              dc_unused_fault,
    input  logic                              dc_unused_mem_req_epoch,
    input  logic                              dc_unused_mem_req_pf,
    input  logic [7:0]                        dc_unused_mem_req_tag,
    input  logic                              dcache_flush,
    input  logic [31:0]                       desc_insn [0:CORE_RET_N-1],
    input  logic                              desc_is_store [0:CORE_RET_N-1],
    input  logic [4:0]                        desc_rd [0:CORE_RET_N-1],
    input  logic [CORE_IDX_W-1:0]             desc_wr_index [0:CORE_ALLOC_N-1],
    input  logic                              desc_wr_valid [0:CORE_ALLOC_N-1],
    input  logic [CORE_XLEN-1:0]              disp_mem2_agu_rs1,
    input  logic [CORE_XLEN-1:0]              disp_mem2_agu_rs2,
    input  logic [1:0]                        disp_mem2_agu_scale,
    input  logic [CORE_XLEN-1:0]              disp_mem2_base,
    input  logic [CORE_XLEN-1:0]              disp_mem2_data,
    input  logic [CORE_IGEN_W-1:0]            disp_mem2_data_gen,
    input  logic [CORE_TAG_W-1:0]             disp_mem2_data_tag,
    input  logic                              disp_mem2_data_valid,
    input  logic [CORE_IGEN_W-1:0]            disp_mem2_dst_gen,
    input  logic [CORE_TAG_W-1:0]             disp_mem2_dst_tag,
    input  logic                              disp_mem2_dst_x0,
    input  logic [CORE_UOP_ID_W-1:0]          disp_mem2_id,
    input  logic [CORE_XLEN-1:0]              disp_mem2_imm,
    input  logic                              disp_mem2_is_store,
    input  logic [2:0]                        disp_mem2_size,
    input  logic [CORE_XLEN-1:0]              disp_mem2_st_wb_val,
    input  logic                              disp_mem2_valid,
    input  logic [CORE_XLEN-1:0]              disp_mem3_agu_rs1,
    input  logic [CORE_XLEN-1:0]              disp_mem3_agu_rs2,
    input  logic [1:0]                        disp_mem3_agu_scale,
    input  logic [CORE_XLEN-1:0]              disp_mem3_base,
    input  logic [CORE_XLEN-1:0]              disp_mem3_data,
    input  logic [CORE_IGEN_W-1:0]            disp_mem3_data_gen,
    input  logic [CORE_TAG_W-1:0]             disp_mem3_data_tag,
    input  logic                              disp_mem3_data_valid,
    input  logic [CORE_IGEN_W-1:0]            disp_mem3_dst_gen,
    input  logic [CORE_TAG_W-1:0]             disp_mem3_dst_tag,
    input  logic                              disp_mem3_dst_x0,
    input  logic [CORE_UOP_ID_W-1:0]          disp_mem3_id,
    input  logic [CORE_XLEN-1:0]              disp_mem3_imm,
    input  logic                              disp_mem3_is_store,
    input  logic [2:0]                        disp_mem3_size,
    input  logic [CORE_XLEN-1:0]              disp_mem3_st_wb_val,
    input  logic                              disp_mem3_valid,
    input  logic [CORE_XLEN-1:0]              disp_mem_agu_rs1,
    input  logic [CORE_XLEN-1:0]              disp_mem_agu_rs2,
    input  logic [1:0]                        disp_mem_agu_scale,
    input  logic                              disp_mem_amo_aq,
    input  mosaic_pkg::amo_op_e               disp_mem_amo_op,
    input  logic                              disp_mem_amo_rl,
    input  logic [CORE_IGEN_W-1:0]            disp_mem_aux_wb_gen,
    input  logic [CORE_TAG_W-1:0]             disp_mem_aux_wb_tag,
    input  logic [CORE_XLEN-1:0]              disp_mem_aux_wb_val,
    input  logic                              disp_mem_aux_wb_valid,
    input  logic [CORE_XLEN-1:0]              disp_mem_base,
    input  logic [CORE_XLEN-1:0]              disp_mem_data,
    input  logic [CORE_IGEN_W-1:0]            disp_mem_data_gen,
    input  logic [CORE_TAG_W-1:0]             disp_mem_data_tag,
    input  logic                              disp_mem_data_valid,
    input  logic [CORE_IGEN_W-1:0]            disp_mem_dst_gen,
    input  logic [CORE_TAG_W-1:0]             disp_mem_dst_tag,
    input  logic                              disp_mem_dst_x0,
    input  logic [CORE_UOP_ID_W-1:0]          disp_mem_id,
    input  logic [CORE_XLEN-1:0]              disp_mem_imm,
    input  logic                              disp_mem_is_amo,
    input  logic                              disp_mem_is_lr,
    input  logic                              disp_mem_is_sc,
    input  logic                              disp_mem_is_store,
    input  logic [2:0]                        disp_mem_size,
    input  logic [CORE_XLEN-1:0]              disp_mem_st_wb_val,
    input  logic                              disp_mem_valid,
    input  logic                              dmem_req_ready,
    input  mosaic_uop_pkg::mem_rsp_t          dmem_rsp,
    input  logic                              dmem_rsp_valid,
    input  logic                              dtlb_busy,
    input  logic [3:0]                        dtlb_eff_pmp_c,
    input  logic [CORE_IGEN_W-1:0]            early_wu_c0_gen_c,
    input  logic [CORE_TAG_W-1:0]             early_wu_c0_tag_c,
    input  logic                              early_wu_c0_v_c,
    input  logic [CORE_XLEN-1:0]              early_wu_c0_val_c,
    input  logic [CORE_IGEN_W-1:0]            early_wu_c1_gen_c,
    input  logic [CORE_TAG_W-1:0]             early_wu_c1_tag_c,
    input  logic                              early_wu_c1_v_c,
    input  logic [CORE_XLEN-1:0]              early_wu_c1_val_c,
    input  logic [CORE_IGEN_W-1:0]            early_wu_lq_gen_c,
    input  logic [CORE_TAG_W-1:0]             early_wu_lq_tag_c,
    input  logic                              early_wu_lq_v_c,
    input  logic [CORE_XLEN-1:0]              early_wu_lq_val_c,
    input  logic [1:0]                        eff_priv_c,
    input  logic [31:0]                       ep_lr_ctr,
    input  logic [26:0]                       ep_mem_vpn,
    input  logic [CORE_LSU_N-1:0]             ep_pipe_txn_dev,
    input  mosaic_uop_pkg::uop_id_t           ep_pipe_txn_id [CORE_LSU_N],
    input  logic [1:0]                        ep_pipe_txn_kind [CORE_LSU_N],
    input  logic                              ep_pmp_deny_c,
    input  logic                              ep_pmp_wait_c,
    input  logic [31:0]                       ep_res_ext_inval_ctr,
    input  logic [CORE_XLEN-1:0]              ep_res_granule,
    input  logic                              ep_res_valid,
    input  logic [31:0]                       ep_sc_fail_ctr,
    input  logic [31:0]                       ep_sc_ok_ctr,
    input  logic                              ext_admit_hold_i,
    input  logic [63:0]                       ext_write_addr,
    input  logic                              ext_write_valid,
    input  logic                              fe_fast_fetch_en_i,
    input  logic                              fe_lbuf_pmp_any_en_c,
    input  logic                              fence_block_younger_c,
    input  logic                              fence_like_q,
    input  logic                              fence_pending,
    input  logic                              fetch_xl_cancel_c,
    input  mosaic_uop_pkg::wb_event_t         fp1_wb_ev,
    input  logic [15:0]                       fp1_wb_hi16_w,
    input  logic                              fp1_wb_is_fp80_w,
    input  logic                              fp1_wb_is_int_borrow_w,
    input  logic                              fp1_wb_ready,
    input  logic                              fp1_wb_valid,
    input  logic [1:0]                        fp_load_box_mem [0:CORE_ROB_N-1],
    input  logic                              fp_load_state_off_c,
    input  logic                              fp_state_dep_mem [0:CORE_ROB_N-1],
    input  mosaic_uop_pkg::wb_event_t         fp_wb_ev,
    input  logic [15:0]                       fp_wb_hi16_w,
    input  logic                              fp_wb_is_fp80_w,
    input  logic                              fp_wb_is_int_borrow_w,
    input  logic                              fp_wb_ready,
    input  logic                              fp_wb_valid,
    input  logic                              h_cbo_inval_flush,
    input  logic                              h_context_paged_c,
    input  logic                              h_guest_exec_perm,
    input  logic                              h_guest_mem [0:CORE_ROB_N-1],
    input  logic                              h_guest_mxr,
    input  logic [1:0]                        h_guest_pmm,
    input  logic [1:0]                        h_guest_priv,
    input  logic                              h_guest_sum,
    input  logic                              h_guest_vs_active,
    input  logic                              h_guest_vs_mxr,
    input  logic                              h_guest_vs_sum,
    input  logic                              h_load_c,
    input  logic                              h_pbmte_s,
    input  logic                              h_pbmte_vs,
    input  logic                              h_store_c,
    input  logic [1:0]                        h_vm_verdict,
    input  logic [63:0]                       iptw_mem_addr,
    input  logic                              iptw_mem_req_valid,
    input  logic                              iptw_mem_rsp_ready,
    input  logic [63:0]                       iptw_mem_wdata,
    input  logic                              iptw_mem_we,
    input  logic [7:0]                        iptw_mem_wstrb,
    input  logic                              iptw_pmp_fault_rsp_q,
    input  logic                              itlb_busy,
    input  logic [2:0]                        itlb_unused_attr,
    input  logic                              itlb_xl_rsp_valid,
    input  logic [3:0]                        l0_eff_tlb_pmp_c,
    input  logic                              l8_inflight_busy_w,
    input  logic [63:0]                       l8_prev_req_pa_w,
    input  logic                              l8_prev_req_valid_w,
    input  logic                              loc_snoop_all_i,
    input  logic                              lq_alloc2_ready,
    input  logic [31:0]                       lq_alloc_ctr,
    input  logic                              lq_alloc_ready,
    input  logic [31:0]                       lq_blocked_ctr,
    input  logic [CORE_LQ_CNT_W-1:0]          lq_count,
    input  logic [31:0]                       lq_done_ctr,
    input  logic [31:0]                       lq_fault_ctr,
    input  logic [31:0]                       lq_fwd_byte_ctr,
    input  logic [$clog2(mosaic_cfg_pkg::MOSAIC_LQ_ENTRIES+1)-1:0] lq_inflight_count,
    input  logic [31:0]                       lq_issue_ctr,
    input  logic [31:0]                       lq_mem_byte_ctr,
    input  logic [31:0]                       lq_mismatch_ctr,
    input  mosaic_uop_pkg::uop_id_t           lq_replay_id,
    input  logic                              lq_replay_valid,
    input  mosaic_uop_pkg::lsu_req_t          lq_req,
    input  mosaic_uop_pkg::lsu_req_t          lq_req2,
    input  logic                              lq_req2_ready,
    input  logic                              lq_req2_valid,
    input  logic                              lq_req2_ztso_w,
    input  logic                              lq_req_valid,
    input  logic                              lq_req_ztso_w,
    input  logic [CORE_XLEN-1:0]              lq_result2_cause,
    input  logic [CORE_XLEN-1:0]              lq_result2_data,
    input  logic [CORE_IGEN_W-1:0]            lq_result2_dst_gen,
    input  logic [CORE_TAG_W-1:0]             lq_result2_dst_tag,
    input  logic                              lq_result2_dst_x0,
    input  logic                              lq_result2_fault,
    input  mosaic_uop_pkg::uop_id_t           lq_result2_id,
    input  logic                              lq_result2_ready,
    input  logic [CORE_XLEN-1:0]              lq_result2_tval,
    input  logic                              lq_result2_valid,
    input  logic [CORE_XLEN-1:0]              lq_result_cause,
    input  logic [CORE_XLEN-1:0]              lq_result_data,
    input  logic [CORE_IGEN_W-1:0]            lq_result_dst_gen,
    input  logic [CORE_TAG_W-1:0]             lq_result_dst_tag,
    input  logic                              lq_result_dst_x0,
    input  logic                              lq_result_fault,
    input  mosaic_uop_pkg::uop_id_t           lq_result_id,
    input  logic [CORE_XLEN-1:0]              lq_result_tval,
    input  logic                              lq_result_valid,
    input  logic                              lq_rsp2_ready,
    input  logic                              lq_rsp_ready,
    input  logic [CORE_LQ_N*LQ_UNUSED_ENTRY_W-1:0] lq_unused_entry_pay,
    input  logic [CORE_XLEN/8-1:0]            lq_unused_fwd_mask,
    input  logic [CORE_XLEN/8-1:0]            lq_unused_fwd_mask2,
    input  logic [CORE_XLEN-1:0]              lq_unused_last_fault_cause,
    input  logic [CORE_XLEN-1:0]              lq_unused_last_fault_tval,
    input  logic [CORE_LQ_N-1:0]              lq_unused_occ,
    input  logic [31:0]                       lq_unused_replay_ctr,
    input  logic [31:0]                       lq_unused_rsp_ctr,
    input  logic [31:0]                       lsu_access_fault_ctr,
    input  logic [31:0]                       lsu_misaligned_ctr,
    input  logic                              lsu_pool_busy,
    input  mosaic_uop_pkg::mem_req_t          lsu_pool_mem_req,
    input  logic [CORE_LSU_PIPE_W-1:0]        lsu_pool_mem_req_id,
    input  logic                              lsu_pool_mem_req_valid,
    input  logic                              lsu_pool_mem_rsp_ready,
    input  logic                              lsu_pool_owner,
    input  logic [1:0]                        lsu_pool_pbmt_q,
    input  logic                              lsu_pool_req_ready,
    input  logic [63:0]                       lsu_pool_res_own_wr_addr,
    input  logic [3:0]                        lsu_pool_res_own_wr_bytes,
    input  logic                              lsu_pool_res_own_wr_valid,
    input  mosaic_uop_pkg::lsu_rsp_t          lsu_pool_rsp,
    input  logic                              lsu_pool_rsp_valid,
    input  logic [31:0]                       lsu_txn_ctr,
    input  logic                              lsu_wb_ready,
    input  logic                              mem_path_idle,
    input  logic [63:0]                       mmu_d0_rsp_tval_c,
    input  logic [CORE_XLEN-1:0]              o_csr_mstatus,
    input  logic [3:0]                        pair_ld_allow_lane_c,
    input  logic                              pair_st_all_ready_c,
    input  logic                              pair_st_drain_hit_c,
    input  logic                              pair_st_head0_c,
    input  logic [2:0]                        pair_st_nst_c,
    input  logic                              pair_st_wait_alloc_c,
    input  logic                              pg16k_eff_c,
    input  logic                              pg16k_pmp_eff_c,
    input  logic                              pmp_gnt_lq_hi_c,
    input  logic                              pmp_shared_allow_w,
    input  logic                              pmp_smepmp_active_c,
    input  logic                              pmp_table_active_c,
    input  logic [63:0]                       ptw_mem_addr,
    input  logic                              ptw_mem_req_valid,
    input  logic                              ptw_mem_rsp_ready,
    input  logic [63:0]                       ptw_mem_wdata,
    input  logic                              ptw_mem_we,
    input  logic [7:0]                        ptw_mem_wstrb,
    input  logic                              ptw_pmp_fault_rsp_q,
    input  logic                              ptw_raw_dmem_want_c,
    input  logic                              ptw_st_draining_c,
    input  logic [3:0]                        ptw_xl_cause,
    input  logic                              ptw_xl_fault,
    input  logic                              ptw_xl_guest,
    input  logic [63:0]                       ptw_xl_htinst,
    input  logic [63:0]                       ptw_xl_htval,
    input  logic [63:0]                       ptw_xl_pa,
    input  logic [1:0]                        ptw_xl_pbmt,
    input  logic                              ptw_xl_req_ready,
    input  logic                              ptw_xl_rsp_valid,
    input  logic                              recovering,
    input  logic                              redirect_valid,
    input  logic                              ret_req [0:CORE_RET_N-1],
    input  logic [CORE_RGEN_W-1:0]            rh_gen_v [0:PAIR_ST_MAX-1],
    input  logic [CORE_IDX_W-1:0]             rh_idx_v [0:PAIR_ST_MAX-1],
    input  logic [CORE_ROB_N-1:0]             rob_agu_addr32_q,
    input  logic [CORE_ROB_N-1:0]             rob_agu_linmem_q,
    input  logic [1:0]                        rob_agu_seg_sel_q [0:CORE_ROB_N-1],
    input  logic [CORE_IDX_W-1:0]             rob_alloc_ptr,
    input  logic                              rob_flush_pulse,
    input  logic [7:0]                        rob_fp80_meta_q [0:CORE_ROB_N-1],
    input  logic [CORE_UVRF_TAG_W-1:0]        rob_fp_src2_ptag_q [0:CORE_ROB_N-1],
    input  logic [CORE_RGEN_W-1:0]            rob_head_gen [0:CORE_RET_N-1],
    input  logic [CORE_IDX_W-1:0]             rob_head_index [0:CORE_RET_N-1],
    input  logic                              rob_head_replay_c,
    input  logic                              rob_head_valid [0:CORE_RET_N-1],
    input  logic [CORE_OCC_W-1:0]             rob_occupied,
    input  logic                              rob_retire_ack [0:CORE_RET_N-1],
    input  logic [CORE_ROB_N-1:0]             rob_uop_ztso_q,
    input  logic                              rst,
    input  logic                              sq_alloc2_ready,
    input  logic [31:0]                       sq_alloc_ctr,
    input  logic                              sq_alloc_ready,
    input  logic [CORE_SQ_CNT_W-1:0]          sq_auth_cnt,
    input  logic [31:0]                       sq_commit_ctr,
    input  logic                              sq_commit_ok [0:CORE_RET_N-1],
    input  logic [31:0]                       sq_commit_stale_ctr,
    input  logic [CORE_SQ_CNT_W-1:0]          sq_count,
    input  logic [31:0]                       sq_drain_ctr,
    input  mosaic_uop_pkg::lsu_req_t          sq_drain_req,
    input  logic                              sq_drain_valid,
    input  logic [CORE_SQ_N*CORE_SQ_ENTRY_W-1:0] sq_entry_pay,
    input  logic [31:0]                       sq_fault_ctr,
    input  logic                              sq_inflight,
    input  logic [CORE_XLEN-1:0]              sq_pay0_addr,
    input  logic [CORE_MEM_ID_W-1:0]          sq_pay0_id,
    input  logic [CORE_SIZE_W-1:0]            sq_pay0_size,
    input  logic [CORE_XLEN-1:0]              sq_pay1_addr,
    input  logic [CORE_MEM_ID_W-1:0]          sq_pay1_id,
    input  logic [CORE_SIZE_W-1:0]            sq_pay1_size,
    input  logic                              sq_rsp_ready,
    input  logic [31:0]                       sq_spared_ctr,
    input  logic [31:0]                       sq_squash_ctr,
    input  logic                              sq_unused_commit_stale [0:CORE_RET_N-1],
    input  logic [CORE_SQ_N-1:0]              sq_unused_entry_authorised,
    input  logic                              sq_unused_fill2_hit,
    input  logic                              sq_unused_fill2_stale,
    input  logic [31:0]                       sq_unused_fill_ctr,
    input  logic                              sq_unused_fill_hit,
    input  logic                              sq_unused_fill_stale,
    input  logic [31:0]                       sq_unused_fill_stale_ctr,
    input  logic [CORE_XLEN-1:0]              sq_unused_last_fault_cause,
    input  mosaic_uop_pkg::uop_id_t           sq_unused_last_fault_id,
    input  logic [CORE_XLEN-1:0]              sq_unused_last_fault_tval,
    input  logic [CORE_SQ_N-1:0]              sq_unused_occ,
    input  logic                              st0_pmp_wait_c,
    input  logic [3:0]                        st_chk_bytes_c,
    input  logic                              st_chk_cross_c,
    input  logic                              st_chk_en_c,
    input  logic [3:0]                        st_chk_hi_bytes_c,
    input  logic [1:0]                        st_chk_lane_c,
    input  logic [3:0]                        st_chk_lo_bytes_c,
    input  logic [2:0]                        st_chk_size_c,
    input  logic [63:0]                       st_chk_va0_c,
    input  logic [63:0]                       st_chk_va1_c,
    input  logic                              st_chk_xl_en_c,
    input  logic                              st_cur_pass_c,
    input  logic                              st_xpg_match_c,
    input  logic                              store2_wb_ready_int,
    input  logic [1:0]                        store_env_verdict_c,
    input  logic                              store_wb_ready_int,
    input  logic                              sys_exc,
    input  logic                              sys_fence_i_q,
    input  logic                              sys_fence_q,
    input  logic                              sys_head,
    input  logic                              sys_priv_wr_q,
    input  logic                              sys_sfence_vma_q,
    input  logic                              sys_sinval_vma_q,
    input  logic [CORE_XLEN-1:0]              sys_src1_q,
    input  logic                              sys_wb_valid,
    input  logic                              tlb_satp_write,
    input  logic                              tlb_sfence_valid,
    input  logic [2:0]                        tlb_unused_attr,
    input  logic                              tlb_unused_bare,
    input  logic                              trap_decision,
    input  logic                              uc_b2_en_c,
    input  logic                              uc_imc_bus_active_q,
    input  logic                              uc_imc_bus_dirty_q,
    input  logic                              uc_imc_bus_inflight_q,
    input  mosaic_uop_pkg::mem_req_t          uc_imc_bus_req,
    input  logic                              uc_imc_bus_req_valid,
    input  logic                              uc_l0_fast2_fire_c,
    input  logic                              uc_l0_fast_fire_c,
    input  logic                              uc_l0_nat_aligned2_c,
    input  logic                              uc_l0_nat_aligned_c,
    input  logic [63:0]                       uc_l0_pa2_c,
    input  logic [63:0]                       uc_l0_pa_c,
    input  logic                              uc_l0_pmp_allow,
    input  mosaic_uop_pkg::lsu_rsp_t          uc_l0_rsp2_eff_c,
    input  logic                              uc_l0_rsp2_valid_q,
    input  mosaic_uop_pkg::lsu_rsp_t          uc_l0_rsp_eff_c,
    input  logic                              uc_l0_rsp_valid_q,
    input  logic [63:0]                       uc_l0_size2_bytes_c,
    input  logic [63:0]                       uc_l0_size_bytes_c,
    input  logic                              uc_pmp_allow_c,
    input  logic [15:0]                       uv_rd0_hi16_w,
    input  logic                              uv_rd0_pend_q,
    input  logic [CORE_UVRF_TAG_W-1:0]        uv_rd0_ptag_q,
    input  logic                              uv_rd0_rsp_valid_w,
    input  logic [15:0]                       uv_tag_hi16_q [0:CORE_UVRF_ENTRIES-1],
    input  logic                              uv_v31_part_en_c,
    input  logic                              uv_wbq_full_c,
    input  logic [63:0]                       vec_mem_req_addr,
    input  logic [3:0]                        vec_mem_req_size,
    input  logic                              vec_mem_req_valid,
    input  logic [63:0]                       vec_mem_req_wdata,
    input  logic                              vec_mem_req_we,
    input  logic [7:0]                        vec_mem_req_wmask,
    input  logic                              vec_q_has_mem_c,
    input  logic [1:0]                        vec_xl_kind_c,
    input  logic [1:0]                        vec_xl_pbmt_c,
    input  logic                              vec_xl_req_valid_c,
    input  logic [63:0]                       vec_xl_va_c,
    input  logic [CORE_IGEN_W-1:0]            wu1_gen,
    input  logic [CORE_TAG_W-1:0]             wu1_tag,
    input  logic [CORE_XLEN-1:0]              wu1_val,
    input  logic                              wu1_valid,
    input  logic [CORE_IGEN_W-1:0]            wu_gen,
    input  logic [CORE_TAG_W-1:0]             wu_tag,
    input  logic [CORE_XLEN-1:0]              wu_val,
    input  logic                              wu_valid,
    input  logic                              xlate_active_c,
    input  logic                              ztso_en_c,
    input  logic                              ztso_ep_ld0_blk_c,
    input  logic                              ztso_mid_macro_ld0_c,
    input  logic                              ztso_mid_macro_ld1_c,
    input  logic                              ztso_track_almost_full_eff_c,
    input  logic                              ztso_track_full_eff_c,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic                              amo_active_c,
    output logic [CORE_MEM_ID_W-1:0]          amo_atomic_id,
    output logic                              amo_atomic_valid,
    output logic                              amo_busy,
    output logic                              cas_exec_busy,
    output logic                              cas_mem_req_valid,
    output logic [1:0]                        cas_q_prep_q,
    output mosaic_uop_pkg::lsu_rsp_t          cas_rsp,
    output logic [CORE_XLEN-1:0]              cas_rsp_data_hi,
    output logic                              cas_rsp_is_q,
    output logic                              cas_rsp_ready,
    output logic                              cas_rsp_valid,
    output logic                              cas_take_c,
    output logic                              cfi_dmem_req_ready_c,
    output logic                              cfi_mem_access_is_ss_op_c,
    output logic                              cfi_mem_access_is_store_c,
    output logic                              cfi_mem_access_valid_c,
    output logic                              cfi_ord_store_ss_fault_c,
    output mosaic_uop_pkg::mem_req_t          dc_cpu_req,
    output mosaic_uop_pkg::mem_req_t          dc_cpu_req2,
    output logic                              dc_cpu_req2_hit_only_c,
    output logic [CORE_DC_ID_W-1:0]           dc_cpu_req2_id_c,
    output logic [1:0]                        dc_cpu_req2_pbmt_c,
    output logic                              dc_cpu_req2_valid,
    output logic [CORE_DC_ID_W-1:0]           dc_cpu_req_id_c,
    output logic [1:0]                        dc_cpu_req_pbmt_c,
    output logic                              dc_cpu_req_valid,
    output logic                              dc_cpu_rsp2_is_imc_c,
    output logic                              dc_cpu_rsp2_is_pf_c,
    output logic                              dc_cpu_rsp2_is_vec_c,
    output logic                              dc_cpu_rsp2_is_wcb_c,
    output logic                              dc_cpu_rsp2_l0_stale_c,
    output logic                              dc_cpu_rsp2_nb_killed_c,
    output logic                              dc_cpu_rsp2_ready,
    output logic                              dc_cpu_rsp_is_imc_c,
    output logic                              dc_cpu_rsp_is_pf_c,
    output logic                              dc_cpu_rsp_is_vec_c,
    output logic                              dc_cpu_rsp_is_wcb_c,
    output logic                              dc_cpu_rsp_l0_stale_c,
    output logic                              dc_cpu_rsp_nb_killed_c,
    output logic                              dc_cpu_rsp_ready,
    output logic                              dc_mem_req_ready,
    output mosaic_uop_pkg::mem_rsp_t          dc_mem_rsp,
    output logic                              dc_mem_rsp_valid,
    output logic                              dc_snoop_all_eff_c,
    output logic [63:0]                       dc_snoop_pa_eff_c,
    output logic                              dc_snoop_valid_eff_c,
    output logic [63:0]                       dcache_inv_addr,
    output logic                              dcache_inv_amo_c,
    output logic                              dcache_inv_valid,
    output logic                              disp_mem2_agu_oob_c,
    output logic [CORE_XLEN-1:0]              disp_mem2_base_pm,
    output logic [CORE_MEM_ID_W-1:0]          disp_mem2_full_id,
    output logic [CORE_XLEN-1:0]              disp_mem2_imm_pm,
    output logic                              disp_mem2_ready,
    output logic                              disp_mem3_agu_oob_c,
    output logic [CORE_XLEN-1:0]              disp_mem3_base_pm,
    output logic [CORE_MEM_ID_W-1:0]          disp_mem3_full_id,
    output logic [CORE_XLEN-1:0]              disp_mem3_imm_pm,
    output logic                              disp_mem3_ready,
    output logic                              disp_mem_agu_oob_c,
    output logic [CORE_XLEN-1:0]              disp_mem_base_pm,
    output logic [CORE_MEM_ID_W-1:0]          disp_mem_full_id,
    output logic [CORE_XLEN-1:0]              disp_mem_imm_pm,
    output logic                              disp_mem_is_atomic,
    output logic                              disp_mem_ready,
    output logic                              disp_store2_faults,
    output logic                              disp_store3_faults,
    output logic                              disp_store_faults,
    output logic                              dmem_cpu_owner,
    output logic [6:0]                        dmem_ep_inflight_q,
    output mosaic_uop_pkg::mem_req_t          dmem_req,
    output logic                              dmem_req_dirty_wb,
    output logic [1:0]                        dmem_req_pbmt_o,
    output logic                              dmem_req_valid,
    output logic                              dmem_rsp_ready,
    output logic                              eff_pmm_priv_c,
    output logic [1:0]                        eff_pmm_sel_c,
    output logic                              ep_busy,
    output mosaic_uop_pkg::mem_req_t          ep_mem_req,
    output logic [CORE_LSU_PIPE_W-1:0]        ep_mem_req_id,
    output logic                              ep_mem_req_ready,
    output logic                              ep_mem_req_valid,
    output mosaic_uop_pkg::mem_rsp_t          ep_mem_rsp,
    output logic [CORE_LSU_PIPE_W-1:0]        ep_mem_rsp_id,
    output logic                              ep_mem_rsp_ready,
    output logic                              ep_mem_rsp_valid,
    output logic [1:0]                        ep_pbmt_c,
    output mosaic_uop_pkg::lsu_rsp_t          ep_rsp,
    output logic [63:0]                       ep_tval_c,
    output logic                              fence_block_younger2_c,
    output logic                              fence_block_younger3_c,
    output logic                              iptw_cas_abort_rsp_q,
    output logic                              iptw_is_cas_c,
    output logic                              iptw_mem_fault,
    output logic [63:0]                       iptw_mem_rdata,
    output logic                              iptw_mem_req_ready,
    output logic                              iptw_mem_rsp_valid,
    output logic                              itlb_xl_rsp_ready,
    output logic                              l1d_pf_inflight_c,
    output logic                              l8_dc_rsp_line_valid_c,
    output logic                              l8_dc_rsp_valid_c,
    output logic                              l8_prev_req_ready_c,
    output logic [1:0]                        loc_fence_kind_c,
    output logic                              loc_fence_valid_c,
    output logic [26:0]                       loc_fence_vpn_c,
    output logic [63:0]                       loc_inv_store_pa_c,
    output logic                              loc_inv_store_valid_c,
    output logic [26:0]                       loc_vpn_c,
    output logic                              lq2_st_aq_block_c,
    output mosaic_uop_pkg::wb_event_t         lq2_wb_ev,
    output logic                              lq2_wb_uv_blk_c,
    output logic                              lq_alloc2_from3_c,
    output logic                              lq_alloc2_valid,
    output logic                              lq_alloc_from2_c,
    output logic                              lq_alloc_valid,
    output logic                              lq_bypass_c,
    output logic                              lq_exec_q,
    output logic                              lq_flush,
    output logic [CORE_IDX_W-1:0]             lq_head_rob_idx_c,
    output logic [63:0]                       lq_hold_pa_hi_q,
    output logic                              lq_hold_pflush_c,
    output logic [3:0]                        lq_hold_pmp_q,
    output mosaic_uop_pkg::lsu_req_t          lq_hold_q,
    output logic [63:0]                       lq_hold_tval_q,
    output logic [CORE_XLEN-1:0]              lq_issue0_pa_c,
    output logic                              lq_issue0_pa_valid_c,
    output logic [CORE_XLEN-1:0]              lq_issue1_pa_c,
    output logic                              lq_issue1_pa_valid_c,
    output logic [1:0]                        lq_priv_q,
    output logic [63:0]                       lq_req2_va_c,
    output logic                              lq_req_ready,
    output logic                              lq_result_ready,
    output mosaic_uop_pkg::lsu_rsp_t          lq_rsp0_mux_c,
    output mosaic_uop_pkg::lsu_rsp_t          lq_rsp1_mux_c,
    output logic                              lq_rsp2_valid,
    output logic                              lq_rsp_valid,
    output logic                              lq_st_aq_block_c,
    output logic [2:0]                        lq_stg_state_q,
    output logic [1:0]                        lq_tx_pbmt_c,
    output logic                              lq_tx_ready,
    output mosaic_uop_pkg::lsu_req_t          lq_tx_req,
    output logic                              lq_tx_valid,
    output logic                              lq_udtlb_hit_c,
    output logic                              lq_udtlb_ld1_ok_c,
    output logic                              lq_v_q,
    output logic [3:0]                        lq_vs_mode_q,
    output mosaic_uop_pkg::wb_event_t         lq_wb_ev,
    output logic                              lq_wb_uv_blk_c,
    output logic [63:0]                       lq_xl_htinst_q,
    output logic [CORE_RGEN_W-1:0]            lq_xl_htval_gen_q,
    output logic [CORE_IDX_W-1:0]             lq_xl_htval_idx_q,
    output logic [63:0]                       lq_xl_htval_q,
    output logic                              lq_xl_htval_valid_q,
    output logic                              lsu_pool_mem_req_ready,
    output logic                              lsu_pool_mem_rsp_valid,
    output logic                              lsu_pool_req_valid_c,
    output logic                              lsu_pool_rsp_ready,
    output mosaic_uop_pkg::wb_event_t         lsu_wb_ev,
    output logic                              lsu_wb_valid,
    output logic [CORE_ROB_N-1:0]             mdp_rob_wait_c,
    output logic                              mdp_spec_en_c,
    output logic [2:0]                        mem_owner_q,
    output logic                              nb_ld0_accept_c,
    output logic                              nb_ld0_elig_c,
    output logic                              nb_ld0_want_p0_w,
    output logic                              nb_ld0_want_p1_w,
    output logic                              nb_ld1_accept_c,
    output logic                              nb_ld1_want_p1_w,
    output logic                              nb_ld_any_valid_c,
    output logic                              o_coh_snoop_busy,
    output logic [31:0]                       o_dbg_mmio,
    output logic [31:0]                       o_mem_dev_hold,
    output logic [31:0]                       o_mem_dev_txn,
    output logic [31:0]                       o_mem_dev_wait,
    output logic                              o_mem_dmem_dev,
    output logic [CORE_MEM_ID_W-1:0]          o_mem_dmem_id,
    output logic [1:0]                        o_mem_dmem_kind,
    output logic [31:0]                       o_mem_ins_stall,
    output logic [31:0]                       o_mem_lq_alloc,
    output logic [31:0]                       o_mem_lq_blocked,
    output logic [31:0]                       o_mem_lq_done,
    output logic [31:0]                       o_mem_lq_fault,
    output logic [31:0]                       o_mem_lq_fwd_bytes,
    output logic [31:0]                       o_mem_lq_issue,
    output logic [31:0]                       o_mem_lq_mem_bytes,
    output logic [31:0]                       o_mem_lq_occupied,
    output logic [31:0]                       o_mem_lq_query_mismatch,
    output logic [31:0]                       o_mem_lr_ctr,
    output logic [31:0]                       o_mem_lsu_access_fault,
    output logic                              o_mem_lsu_busy,
    output logic [31:0]                       o_mem_lsu_misaligned,
    output logic [31:0]                       o_mem_lsu_txn,
    output logic [31:0]                       o_mem_ram_txn,
    output logic [2:0]                        o_mem_req_owner,
    output logic [31:0]                       o_mem_res_ext_inval_ctr,
    output logic [63:0]                       o_mem_res_granule,
    output logic                              o_mem_res_valid,
    output logic [31:0]                       o_mem_sc_fail_ctr,
    output logic [31:0]                       o_mem_sc_ok_ctr,
    output logic [31:0]                       o_mem_sq_alloc,
    output logic [31:0]                       o_mem_sq_auth,
    output logic [31:0]                       o_mem_sq_commit,
    output logic [31:0]                       o_mem_sq_commit_stale,
    output logic [31:0]                       o_mem_sq_drain,
    output logic [31:0]                       o_mem_sq_fault,
    output logic [31:0]                       o_mem_sq_occupied,
    output logic [31:0]                       o_mem_sq_spared,
    output logic [31:0]                       o_mem_sq_squash,
    output logic                              o_mem_squash_valid,
    output logic [2:0]                        pair_st_chk_cnt_q,
    output logic [1:0]                        pair_st_commit_pos_q,
    output logic [2:0]                        pair_st_commit_rem_q,
    output logic [CORE_RGEN_W-1:0]            pair_st_rgen_q [0:PAIR_ST_MAX-1],
    output logic [CORE_IDX_W-1:0]             pair_st_ridx_q [0:PAIR_ST_MAX-1],
    output logic                              pmm_virt_c,
    output logic [CORE_XLEN-1:0]              pmp_store_addr0_c,
    output logic                              ptw_busy_q,
    output logic                              ptw_cas_abort_rsp_q,
    output logic [1:0]                        ptw_cas_lock_q,
    output logic                              ptw_is_cas_c,
    output logic                              ptw_mem_fault,
    output logic [63:0]                       ptw_mem_rdata,
    output logic                              ptw_mem_req_ready,
    output logic                              ptw_mem_rsp_valid,
    output logic [1:0]                        ptw_owner_q,
    output logic                              ptw_sel_lq_c,
    output logic                              ptw_sel_st_c,
    output logic                              ptw_take_c,
    output logic                              ptw_xl_cancel,
    output logic [3:0]                        ptw_xl_hg_mode,
    output logic [43:0]                       ptw_xl_hg_ppn,
    output logic [1:0]                        ptw_xl_kind,
    output logic [3:0]                        ptw_xl_mode,
    output logic                              ptw_xl_mxr,
    output logic                              ptw_xl_pbmte_c,
    output logic [1:0]                        ptw_xl_perm_kind_c,
    output logic [43:0]                       ptw_xl_ppn,
    output logic [1:0]                        ptw_xl_priv,
    output logic                              ptw_xl_req_valid,
    output logic                              ptw_xl_rsp_ready,
    output logic                              ptw_xl_ss_op_c,
    output logic                              ptw_xl_sum,
    output logic                              ptw_xl_v,
    output logic [63:0]                       ptw_xl_va,
    output logic [3:0]                        ptw_xl_vs_mode,
    output logic                              ptw_xl_vs_mxr,
    output logic                              ptw_xl_vs_pbmte_c,
    output logic [43:0]                       ptw_xl_vs_ppn,
    output logic                              ptw_xl_vs_sum,
    output logic [63:0]                       res_own_write_addr,
    output logic [3:0]                        res_own_write_bytes,
    output logic                              res_own_write_valid,
    output logic [CORE_MEM_ID_W-1:0]          rob_head_id,
    output logic [CORE_ROB_N-1:0]             rob_st_aq_q,
    output logic [CORE_ROB_N-1:0]             rob_st_rl_q,
    output logic [CORE_XLEN-1:0]              ser_addr_c,
    output logic                              ser_dev_out_q,
    output logic [4:0]                        ser_hold_cas_rd_q,
    output logic [4:0]                        ser_hold_cas_rs2_q,
    output logic [1:0]                        ser_hold_pbmt_q,
    output logic [3:0]                        ser_hold_pmp_q,
    output mosaic_uop_pkg::lsu_req_t          ser_hold_q,
    output logic [63:0]                       ser_hold_tval_q,
    output logic                              ser_hold_valid_q,
    output logic                              ser_is_amo_c,
    output logic                              ser_out_dev_c,
    output logic [60:0]                       ser_out_pa_hi_dw_c,
    output logic                              ser_out_pa_hi_v_c,
    output logic                              ser_owner_c,
    output mosaic_uop_pkg::lsu_req_t          ser_req,
    output logic                              ser_req_valid,
    output logic                              ser_take_c,
    output logic                              sq_alloc2_from3_c,
    output logic                              sq_alloc2_valid,
    output logic                              sq_alloc_from2_c,
    output logic                              sq_alloc_from3_c,
    output logic [2:0]                        sq_alloc_size,
    output logic                              sq_alloc_valid,
    output mosaic_uop_pkg::uop_id_t           sq_commit_id [0:CORE_RET_N-1],
    output logic                              sq_commit_valid [0:CORE_RET_N-1],
    output logic [CORE_XLEN-1:0]              sq_disp_mem2_data_eff_c,
    output logic [CORE_XLEN-1:0]              sq_disp_mem3_data_eff_c,
    output logic [CORE_XLEN-1:0]              sq_disp_mem_data_eff_c,
    output logic [63:0]                       sq_drain_pa_c,
    output logic                              sq_drain_pa_hi_v_c,
    output logic                              sq_drain_ready,
    output logic                              sq_drain_sel_c,
    output logic                              sq_inflight_cmo_q,
    output logic                              sq_inflight_cross_q,
    output logic                              sq_inflight_eff_c,
    output logic [63:0]                       sq_inflight_pa_q,
    output logic [2:0]                        sq_inflight_size_q,
    output logic                              sq_rsp_valid,
    output logic                              sq_squash_all,
    output logic [CORE_IDX_W-1:0]             sq_squash_from,
    output logic [CORE_RGEN_W-1:0]            sq_squash_gen,
    output logic [CORE_IDX_W-1:0]             sq_squash_tail,
    output logic                              sq_squash_valid,
    output logic                              sq_want1_c,
    output logic                              sq_want2_c,
    output logic                              sq_want3_c,
    output logic [4:0]                        st_cause0_c,
    output logic [CORE_SQ_CNT_W-1:0]          st_fifo_cnt_q,
    output logic [ST_FIFO_PTR_W-1:0]          st_fifo_head_q,
    output logic                              st_fifo_ld_overlap_c,
    output logic [63:0]                       st_fifo_pa [0:CORE_SQ_N-1],
    output logic [CORE_SQ_N-1:0]              st_fifo_pa_hi_v_q,
    output logic [1:0]                        st_fifo_pbmt [0:CORE_SQ_N-1],
    output logic [2:0]                        st_fifo_size [0:CORE_SQ_N-1],
    output logic [CORE_XLEN-1:0]              st_fill2_data_c,
    output logic [CORE_MEM_ID_W-1:0]          st_fill2_id_c,
    output logic                              st_fill2_valid_eff_c,
    output logic [CORE_XLEN-1:0]              st_fill_data_c,
    output logic [CORE_MEM_ID_W-1:0]          st_fill_id_c,
    output logic                              st_fill_valid_eff_c,
    output logic                              st_hit_cur_c,
    output logic                              st_lane0_active_c,
    output logic                              st_lane0_blocks_c,
    output logic [63:0]                       st_pa_cur_c,
    output logic [3:0]                        st_pmp_bytes_cur_c,
    output logic                              st_pop_c,
    output logic                              st_push0_c,
    output logic                              st_push1_c,
    output logic [4:0]                        st_r0_cause_q,
    output logic                              st_r0_fault_q,
    output logic [63:0]                       st_r0_htinst_q,
    output logic [63:0]                       st_r0_htval_q,
    output logic                              st_r0_match_hi_c,
    output logic                              st_r0_match_lo_c,
    output logic [3:0]                        st_r0_pmp_q,
    output logic [63:0]                       st_r0_tval_q,
    output logic                              st_udtlb_hit_c,
    output logic                              st_want_cur_c,
    output logic                              st_xl_fault_cur_c,
    output logic                              st_xpg_p0_ok_q,
    output logic [CORE_RGEN_W-1:0]            st_xpg_rgen_q,
    output logic [CORE_IDX_W-1:0]             st_xpg_ridx_q,
    output logic                              store0_xl_fault_c,
    output logic                              store0_xl_fault_now,
    output logic                              store2_cmp_valid,
    output mosaic_uop_pkg::wb_event_t         store2_wb_ev,
    output logic                              store_cmp_valid,
    output mosaic_uop_pkg::wb_event_t         store_wb_ev,
    output logic                              sv_fast_fwd0_ok_c,
    output logic                              sv_fast_fwd1_ok_c,
    output logic                              uc_dc_imc_inflight_q,
    output logic                              uc_imc_bus_req_ready,
    output logic                              uc_imc_bus_rsp_fault,
    output logic [63:0]                       uc_imc_bus_rsp_rdata,
    output logic                              uc_imc_bus_rsp_valid,
    output logic                              uc_l0_rsp2_consumed_c,
    output logic                              uc_l0_rsp_consumed_c,
    output logic [3:0]                        udtlb_ld0_pmp_c,
    output logic [43:0]                       udtlb_ld1_ppn_c,
    output logic [3:0]                        udtlb_st0_pmp_c,
    output logic                              vec_dc_inflight_q,
    output logic                              vec_mem_req_ready,
    output logic                              vec_mem_rsp_fault_raw,
    output logic [63:0]                       vec_mem_rsp_rdata,
    output logic                              vec_mem_rsp_valid,
    output logic [1:0]                        vec_pmm_i,
    output logic                              vec_pmm_priv_c,
    output logic                              vec_xl_req_accepted_c,
    output logic                              w22_dmem_wr_fire_c,
    output logic                              w22_dmem_wr_inv_c,
    output logic [63:0]                       w22_dmem_wr_pa_c,
    output logic [63:0]                       w22_dmem_wr_pa_next_c,
    output mosaic_uop_pkg::lsu_rsp_t          wcb_ack_rsp_c,
    output logic                              wcb_ack_valid_q,
    output logic                              wcb_busy_c,
    output logic                              wcb_dc_beat_fire_c,
    output logic [63:0]                       wcb_dc_inflight_pa_q,
    output logic                              wcb_dc_inflight_q,
    output logic [63:0]                       wcb_drain_beat_pa_c,
    output logic                              wcb_empty_c,
    output logic                              wcb_ext_snoop_hit_c,
    output logic                              wcb_fwd0_valid_q,
    output logic                              wcb_fwd1_fire_c,
    output logic                              wcb_fwd1_valid_q,
    output logic                              wcb_ld0_block_c,
    output logic                              wcb_ld1_block_c,
    output logic [CORE_WCB_N*CORE_WCB_TAG_W-1:0] wcb_line_tag_flat_c,
    output logic [CORE_WCB_N-1:0]             wcb_line_valid_c,
    output logic                              wcb_st_strict_wait_c
);
  /* verilator lint_off UNUSEDPARAM */
  /* verilator lint_off PINCONNECTEMPTY */

  // Private internal signals moved from mosaic_core
  /* verilator lint_off UNUSEDSIGNAL */
  logic                              amo_alloc_c;
  logic                              amo_held_is_amo;
  logic                              amo_held_is_sc;
  logic                              amo_hit;
  logic                              amo_hit_aq;
  logic                              amo_hit_is_amo;
  logic                              amo_hit_is_cas;
  logic                              amo_hit_lr;
  mosaic_pkg::amo_op_e               amo_hit_op;
  logic [CORE_XLEN-1:0]              amo_hit_operand;
  logic                              amo_hit_rl;
  logic                              amo_hit_sc;
  logic                              amo_taken_c;
  mosaic_uop_pkg::uop_id_t           cas_id_w;
  logic                              cas_lock_w;
  mosaic_uop_pkg::mem_req_t          cas_mem_req;
  logic                              cas_mem_req_ready;
  logic                              cas_mem_rsp_ready;
  logic                              cas_mem_rsp_valid;
  logic                              cas_q_pmp_hi_deny_q;
  logic                              cas_req_ready;
  logic                              cas_req_valid_c;
  logic [31:0]                       dev_hold_ctr_q;
  logic [31:0]                       dev_txn_ctr_q;
  logic [31:0]                       dev_wait_ctr_q;
  logic [CORE_XLEN-1:0]              disp_mem2_agu_va_raw_c;
  logic [CORE_XLEN-1:0]              disp_mem3_agu_va_raw_c;
  logic [CORE_XLEN-1:0]              disp_mem_agu_va_raw_c;
  logic                              disp_mem_is_lasr_ld;
  logic                              dmem_ep_cpu_q;
  logic                              ep_owner_q;
  logic [60:0]                       ep_pa_hi_dw_c;
  logic                              ep_pa_hi_valid_c;
  logic [1:0]                        ep_pbmt_q;
  mosaic_uop_pkg::lsu_req_t          ep_req;
  logic                              ep_req_ready;
  logic                              ep_req_valid;
  logic                              ep_rsp_ready;
  logic                              ep_rsp_valid;
  logic                              h_pmm_virt_c;
  logic [1:0]                        h_store_physical_fault_c;
  logic                              iptw_cas_abort_fire_c;
  logic                              iptw_cas_cmp_abort_c;
  logic                              iptw_cas_wr_abort_c;
  logic                              iptw_inflight_cas_cmp_q;
  logic                              iptw_sel_c;
  logic                              lasr_ld_misalign_c;
  logic [3:0]                        lq_hg_mode_q;
  logic [43:0]                       lq_hg_ppn_q;
  logic                              lq_hold_cross_q;
  logic                              lq_hold_pa_hi_v_q;
  logic [63:0]                       lq_hold_pa_q;
  logic [1:0]                        lq_hold_pbmt_q;
  logic [3:0]                        lq_mode_q;
  logic                              lq_mxr_q;
  logic                              lq_pbmte_q;
  logic [43:0]                       lq_ppn_q;
  logic                              lq_prio_over_sq_c;
  logic [51:0]                       lq_req_vpn_q;
  logic                              lq_sum_q;
  logic                              lq_trap_flushed_q;
  logic [63:0]                       lq_tx_tval;
  logic                              lq_vs_mxr_q;
  logic                              lq_vs_pbmte_q;
  logic [43:0]                       lq_vs_ppn_q;
  logic                              lq_vs_sum_q;
  logic [4:0]                        lq_xl_cause_q;
  mosaic_uop_pkg::lsu_rsp_t          lq_xl_fault_rsp;
  logic                              lq_xl_fault_valid;
  logic                              lq_xl_req_accepted;
  logic                              lq_xl_req_valid;
  logic [63:0]                       lq_xl_va_c;
  logic                              lq_xl_wait_q;
  logic [31:0]                       mem_ins_stall_ctr;
  logic                              nb_ld1_elig_c;
  mosaic_uop_pkg::lsu_rsp_t          nb_rsp0_c;
  logic                              nb_rsp0_live_c;
  mosaic_uop_pkg::lsu_rsp_t          nb_rsp1_c;
  logic                              nb_rsp1_live_c;
  logic                              ordinary_pool_drained;
  logic                              pair_st0_ok_q;
  logic [63:0]                       pair_st_pa_hi_q [0:PAIR_ST_MAX-1];
  logic [PAIR_ST_MAX-1:0]            pair_st_pa_hi_v_q;
  logic [63:0]                       pair_st_pa_q [0:PAIR_ST_MAX-1];
  logic [1:0]                        pair_st_pbmt_q [0:PAIR_ST_MAX-1];
  logic                              ptw_cas_abort_fire_c;
  logic                              ptw_cas_cmp_abort_c;
  logic [63:0]                       ptw_cas_exp_q;
  logic [57:0]                       ptw_cas_line_q;
  logic                              ptw_cas_local_wr_c;
  logic                              ptw_cas_snoop_hit_c;
  logic                              ptw_cas_snooped_q;
  logic                              ptw_cas_wr_abort_c;
  logic                              ptw_inflight_cas_cmp_q;
  logic                              ptw_sel_c;
  logic                              ptw_sel_vec_c;
  logic [31:0]                       ram_txn_ctr_q;
  logic                              rob_boundary_ok;
  logic [CORE_MEM_ID_W-1:0]          rob_head_id_vec [0:PAIR_ST_MAX-1];
  logic                              ser_accept_c;
  logic                              ser_ep_req_ready;
  logic [CORE_XLEN-1:0]              ser_hold_cas_exp_hi_q;
  logic [CORE_XLEN-1:0]              ser_hold_cas_exp_q;
  logic [CORE_XLEN-1:0]              ser_hold_cas_swap_hi_q;
  logic                              ser_hold_dev_q;
  logic                              ser_hold_is_cas_q;
  logic [60:0]                       ser_hold_pa_hi_dw_q;
  logic                              ser_hold_pa_hi_v_q;
  logic                              ser_is_device_c;
  logic                              ser_nonspec_c;
  logic                              ser_owner_q;
  logic                              ser_serialize_c;
  logic                              slot0_is_ep_c;
  logic                              slot0_is_l0_c;
  logic                              slot0_is_nb0_c;
  logic                              slot0_is_nb1_c;
  logic                              slot0_is_xl_c;
  logic                              slot1_is_l02_c;
  logic                              slot1_is_l0_c;
  logic                              slot1_is_nb0_c;
  logic                              slot1_is_nb1_c;
  logic                              sq_drain_aq_c;
  logic [60:0]                       sq_drain_pa_hi_dw_c;
  logic                              sq_drain_rl_c;
  logic [3:0]                        sq_drain_starve_q;
  logic [63:0]                       sq_drain_tval_c;
  logic                              sq_drain_urgent_c;
  logic                              sq_drain_ztso_c;
  logic                              sq_inflight_aq_q;
  logic [ST_AQ_CNT_W-1:0]            st_aq_cnt_next_c;
  logic [ST_AQ_CNT_W-1:0]            st_aq_cnt_q;
  logic                              st_aq_fifo_upd_c;
  logic [CORE_IDX_W-1:0]             st_aq_idx_next_c [0:ST_AQ_FIFO_N-1];
  logic [CORE_IDX_W-1:0]             st_aq_idx_q [0:ST_AQ_FIFO_N-1];
  logic                              st_aq_ovf_next_c;
  logic                              st_aq_ovf_q;
  logic                              st_fault0_c;
  logic [CORE_SQ_CNT_W-1:0]          st_fifo_aq_cnt_q;
  logic [CORE_SQ_N-1:0]              st_fifo_aq_q;
  logic [CORE_SQ_CNT_W-1:0]          st_fifo_cnt_next_c;
  logic                              st_fifo_has_aq_c;
  logic                              st_fifo_inval_flush [0:CORE_SQ_N-1];
  logic                              st_fifo_ld2_overlap_c;
  logic [31:0]                       st_fifo_ovf_ctr_q;
  logic [60:0]                       st_fifo_pa_hi_dw [0:CORE_SQ_N-1];
  logic [CORE_SQ_N-1:0]              st_fifo_rl_q;
  logic [ST_FIFO_PTR_W-1:0]          st_fifo_tail_q;
  logic [CORE_SQ_N-1:0]              st_fifo_ztso_q;
  logic                              st_hit0_eff_c;
  logic [63:0]                       st_pa0_c;
  logic [1:0]                        st_pbmt_cur_c;
  logic                              st_push0_aq_c;
  logic                              st_push1_aq_c;
  logic [1:0]                        st_push_cnt_c;
  logic [CORE_RGEN_W-1:0]            st_r0_gen_q;
  logic                              st_r0_hi_q;
  logic [CORE_IDX_W-1:0]             st_r0_idx_q;
  logic [63:0]                       st_r0_pa_q;
  logic [1:0]                        st_r0_pbmt_q;
  logic                              st_r0_valid_q;
  logic [CORE_RGEN_W-1:0]            st_req_gen;
  logic [CORE_RGEN_W-1:0]            st_req_gen_q;
  logic                              st_req_hi_c;
  logic                              st_req_hi_q;
  logic [CORE_IDX_W-1:0]             st_req_idx;
  logic [CORE_IDX_W-1:0]             st_req_idx_q;
  logic                              st_req_v_q;
  logic [63:0]                       st_req_va;
  logic [63:0]                       st_req_va_q;
  logic                              st_req_valid;
  logic [51:0]                       st_req_vpn_q;
  logic                              st_want0_c;
  logic [31:0]                       st_xl_alloc_ctr_q;
  logic                              st_xl_fault_hi_c;
  logic                              st_xl_fault_lo_c;
  logic [31:0]                       st_xl_pop_ctr_q;
  logic [63:0]                       st_xpg_pa0_q;
  logic [1:0]                        st_xpg_pbmt0_q;
  logic                              uc_imc_dc_req_ready_c;
  logic                              uc_imc_dc_req_valid_c;
  logic                              uc_imc_dc_rsp_fault_c;
  logic [63:0]                       uc_imc_dc_rsp_rdata_c;
  logic                              uc_imc_dc_rsp_valid_c;
  logic                              uc_imc_dmem_req_ready_c;
  logic                              uc_imc_dmem_req_valid_c;
  logic                              uc_imc_prio_c;
  logic                              uc_imc_starve_q;
  logic [15:0]                       udtlb_asid_q;
  logic [7:0]                        udtlb_cache_q;
  logic [3:0]                        udtlb_ctx_q;
  logic                              udtlb_flush_c;
  logic                              udtlb_ld0_cache_c;
  logic                              udtlb_ld0_hit_c;
  logic [43:0]                       udtlb_ld0_ppn_c;
  logic                              udtlb_ld1_cache_c;
  logic                              udtlb_ld1_hit_c;
  logic [1:0]                        udtlb_ld1_pmp_hi_c;
  logic                              udtlb_lookup_blk_c;
  logic [3:0]                        udtlb_pmp_q [0:7];
  logic [43:0]                       udtlb_ppn_q [0:7];
  logic [1:0]                        udtlb_priv_q;
  logic [7:0]                        udtlb_r_q;
  logic [2:0]                        udtlb_repl_q;
  logic                              udtlb_st0_hit_c;
  logic [43:0]                       udtlb_st0_ppn_c;
  logic [7:0]                        udtlb_v_q;
  logic [51:0]                       udtlb_vpn_q [0:7];
  logic [7:0]                        udtlb_w_q;
  logic                              vec_dc_rsp_fault_c;
  logic [63:0]                       vec_dc_rsp_rdata_c;
  logic                              vec_dc_rsp_valid_c;
  logic                              vec_mem_dc_elig_c;
  logic                              vec_mem_dc_want_p0_c;
  logic                              vec_mem_dmem_req_ready_c;
  logic                              vec_mem_dmem_req_valid_c;
  mosaic_uop_pkg::uop_id_t           wcb_ack_id_q;
  logic [2:0]                        wcb_cnt_c;
  logic [7:0]                        wcb_dc_inflight_be_q;
  logic                              wcb_dc_rsp_valid_c;
  logic                              wcb_dc_want_p0_c;
  logic                              wcb_drain_all_c;
  logic [7:0]                        wcb_drain_beat_be_c;
  logic [63:0]                       wcb_drain_beat_data_c;
  logic                              wcb_drain_beat_ready_c;
  logic                              wcb_drain_beat_valid_c;
  logic                              wcb_drain_urgent_c;
  logic                              wcb_enq_elig_c;
  logic                              wcb_enq_fire_c;
  logic                              wcb_enq_ready_c;
  logic                              wcb_enq_valid_c;
  logic [63:0]                       wcb_ext_snoop_pa_q;
  logic                              wcb_ext_snoop_pend_q;
  logic                              wcb_full_c;
  logic                              wcb_fwd0_consumed_c;
  logic                              wcb_fwd0_fire_c;
  mosaic_uop_pkg::lsu_rsp_t          wcb_fwd0_rsp_q;
  logic                              wcb_fwd1_consumed_c;
  mosaic_uop_pkg::lsu_rsp_t          wcb_fwd1_rsp_q;
  logic                              wcb_inflight_ld0_ov_c;
  logic                              wcb_inflight_ld1_ov_c;
  logic                              wcb_ld0_full_fwd_c;
  logic [63:0]                       wcb_ld0_fwd_data_c;
  logic                              wcb_ld0_hit_line_c;
  logic                              wcb_ld0_hit_word_c;
  logic                              wcb_ld0_partial_haz_c;
  logic                              wcb_ld1_full_fwd_c;
  logic [63:0]                       wcb_ld1_fwd_data_c;
  logic                              wcb_ld1_hit_line_c;
  logic                              wcb_ld1_hit_word_c;
  logic                              wcb_ld1_partial_haz_c;
  logic [3:0]                        wcb_pf_inflight_cnt_q;
  logic [1:0]                        wcb_pf_pick_idx_c;
  logic                              wcb_pf_pick_valid_c;
  logic [63:0]                       wcb_pf_req_addr_c;
  logic [CORE_WCB_N-1:0]             wcb_pf_sent_q;
  logic                              wcb_pf_want_p1_c;
  logic                              wcb_snoop_all_pend_q;
  /* verilator lint_on UNUSEDSIGNAL */
  // W4 v3.1 Phase 3A/3B: Narrow 16-bit FP80 sideband helper with 0-cycle forwarding
  function automatic logic [15:0] uv_read_hi16(input logic [CORE_UVRF_TAG_W-1:0] pt);
    if (!CORE_UVRF_EN) begin
      uv_read_hi16 = 16'd0;
    end else if (uv_rd0_rsp_valid_w && uv_rd0_pend_q && (uv_rd0_ptag_q == pt)) begin
      uv_read_hi16 = uv_rd0_hi16_w;
    end else if (fp_wb_valid && fp_wb_ready && !fp_wb_is_int_borrow_w &&
                 (32'(fp_wb_ev.dst.tag) >= 32'(CORE_UVRF_TAG_BASE)) &&
                 (CORE_UVRF_TAG_W'(fp_wb_ev.dst.tag - CORE_TAG_W'(CORE_UVRF_TAG_BASE)) == pt)) begin
      uv_read_hi16 = rob_fp80_meta_q[fp_wb_ev.id.rob_index][3]
                     ? 16'hFFFF : (fp_wb_is_fp80_w ? fp_wb_hi16_w : 16'd0);
    end else if (CORE_DUAL_FPMD && fp1_wb_valid && fp1_wb_ready && !fp1_wb_is_int_borrow_w &&
                 (32'(fp1_wb_ev.dst.tag) >= 32'(CORE_UVRF_TAG_BASE)) &&
                 (CORE_UVRF_TAG_W'(fp1_wb_ev.dst.tag - CORE_TAG_W'(CORE_UVRF_TAG_BASE)) == pt)) begin
      uv_read_hi16 = rob_fp80_meta_q[fp1_wb_ev.id.rob_index][3]
                     ? 16'hFFFF : (fp1_wb_is_fp80_w ? fp1_wb_hi16_w : 16'd0);
    end else if (32'(pt) < 32'(CORE_UVRF_ENTRIES)) begin
      uv_read_hi16 = uv_tag_hi16_q[pt];
    end else begin
      uv_read_hi16 = 16'd0;
    end
  endfunction

  // --------------------------------------------------------- the PTE/dmem merge
  // One transaction outstanding on `dmem` at a time, owned by a register. The
  // walker has priority: its beat is short and it is on the critical path of
  // whatever the endpoint is waiting to translate, while the endpoint's data
  // beat has no translation left to do.
  // The walker's response is always taken (its `pte_rsp_ready_o` is tied high):
  // it owns the single outstanding beat and has nowhere else to put it.
`ifdef MOSAIC_PTW_MUTANT_SVADU_NONATOMIC
  // NEGATIVE CONTROL (P1-CORE-03a): disables atomic CAS signaling & snoop abort
  // on Svadu PTE beats, reverting to the old non-atomic plain write behavior.
  assign ptw_is_cas_c          = 1'b0;
  assign iptw_is_cas_c         = 1'b0;
  assign ptw_cas_snoop_hit_c   = 1'b0;
  assign ptw_cas_local_wr_c    = 1'b0;
  assign ptw_cas_cmp_abort_c   = 1'b0;
  assign iptw_cas_cmp_abort_c  = 1'b0;
  assign ptw_cas_wr_abort_c    = 1'b0;
  assign iptw_cas_wr_abort_c   = 1'b0;
`else
  assign ptw_is_cas_c          = (ptw_mem_wstrb == 8'hFF);
  assign iptw_is_cas_c         = (iptw_mem_wstrb == 8'hFF);
  assign ptw_cas_snoop_hit_c   = loc_snoop_all_i ||
                                 (ext_write_valid && (ext_write_addr[63:6] == ptw_cas_line_q));
  assign ptw_cas_local_wr_c    = (cache_en_i && dc_cpu_req_valid &&
                                  (dc_cpu_req.we || dc_cpu_req.amo || dc_cpu_req.size[2])) ||
                                 ptw_st_draining_c;
  assign ptw_cas_cmp_abort_c   = (ptw_cas_lock_q == 2'd1) &&
                                 (ptw_cas_snooped_q || ptw_cas_snoop_hit_c || ptw_cas_local_wr_c);
  assign iptw_cas_cmp_abort_c  = (ptw_cas_lock_q == 2'd2) &&
                                 (ptw_cas_snooped_q || ptw_cas_snoop_hit_c || ptw_cas_local_wr_c);
  assign ptw_cas_wr_abort_c    = ptw_mem_req_valid && ptw_is_cas_c && ptw_mem_we &&
                                 !ptw_cas_abort_rsp_q &&
                                 ((ptw_cas_lock_q != 2'd1) || ptw_cas_snooped_q ||
                                  ptw_cas_snoop_hit_c || ptw_cas_local_wr_c);
  assign iptw_cas_wr_abort_c   = iptw_mem_req_valid && iptw_is_cas_c && iptw_mem_we &&
                                 !iptw_cas_abort_rsp_q &&
                                 ((ptw_cas_lock_q != 2'd2) || ptw_cas_snooped_q ||
                                  ptw_cas_snoop_hit_c || ptw_cas_local_wr_c);
`endif
  assign ptw_cas_abort_fire_c  = ptw_cas_wr_abort_c  && (mem_owner_q != MEM_OWN_PTW);
  assign iptw_cas_abort_fire_c = iptw_cas_wr_abort_c && (mem_owner_q != MEM_OWN_IPTW);
  assign ptw_mem_rdata         = (ptw_inflight_cas_cmp_q && ptw_cas_cmp_abort_c)
                               ? ~ptw_cas_exp_q : dmem_rsp.rdata;
  assign ptw_mem_fault         = dmem_rsp.fault;
  assign ptw_mem_rsp_valid     = dmem_rsp_valid && (mem_owner_q == MEM_OWN_PTW);
  // The instruction-side walker's own beat, routed by the same owner register.
  assign iptw_mem_rdata        = (iptw_inflight_cas_cmp_q && iptw_cas_cmp_abort_c)
                               ? ~ptw_cas_exp_q : dmem_rsp.rdata;
  assign iptw_mem_fault        = dmem_rsp.fault;
  assign iptw_mem_rsp_valid    = dmem_rsp_valid && (mem_owner_q == MEM_OWN_IPTW);
  // The endpoint's slot on the arbiter is now the L1 data cache path's memory
  // side (`dc_mem_*`); the endpoint itself talks to that path's CPU side.
  assign dc_mem_rsp_valid  = dmem_rsp_valid && (mem_owner_q == MEM_OWN_EP);
  assign dc_mem_rsp        = dmem_rsp;
  // The vector engine's slot: Wave 12E-3 routes normal cacheable RAM beats
  // coherently through L1D (`vec_dc_*`); uncacheable/translated beats fall back to dmem.
  assign vec_mem_rsp_valid     = vec_dc_rsp_valid_c
                               ? 1'b1
                               : (dmem_rsp_valid && (mem_owner_q == MEM_OWN_VEC));
  assign vec_mem_rsp_rdata     = vec_dc_rsp_valid_c ? vec_dc_rsp_rdata_c : dmem_rsp.rdata;
  assign vec_mem_rsp_fault_raw = vec_dc_rsp_valid_c ? vec_dc_rsp_fault_c : dmem_rsp.fault;
  // Low-priority read-only IMC preview bus beat on spare dmem bandwidth (uncached)
  // or coherently through write-back L1D (when cache_en_i=1).
  assign uc_imc_bus_rsp_valid = uc_dc_imc_inflight_q ? uc_imc_dc_rsp_valid_c
                              : (dmem_rsp_valid && (mem_owner_q == MEM_OWN_IMC));
  assign uc_imc_bus_rsp_rdata = uc_dc_imc_inflight_q ? uc_imc_dc_rsp_rdata_c : dmem_rsp.rdata;
  assign uc_imc_bus_rsp_fault = uc_dc_imc_inflight_q ? uc_imc_dc_rsp_fault_c : dmem_rsp.fault;

  // The data-side walker keeps its priority unless I-PTW holds the 2-beat Svadu
  // atomic CAS lock (`ptw_cas_lock_q == 2'd2`). While either walker holds the
  // CAS lock, all other dmem masters wait so Beat 1 (compare-read) and Beat 2
  // (writeback) stay strictly atomic on the memory bus.
  assign ptw_sel_c                = ptw_mem_req_valid && !ptw_cas_wr_abort_c &&
                                    !ptw_cas_abort_rsp_q && (ptw_cas_lock_q != 2'd2);
  assign iptw_sel_c               = iptw_mem_req_valid && !iptw_cas_wr_abort_c &&
                                    !iptw_cas_abort_rsp_q && (ptw_cas_lock_q != 2'd1) &&
                                    ((ptw_cas_lock_q == 2'd2) || !ptw_mem_req_valid);
  assign ptw_mem_req_ready        = ptw_cas_wr_abort_c
                                  ? (mem_owner_q != MEM_OWN_PTW)
                                  : (dmem_req_ready && (mem_owner_q == MEM_OWN_NONE) &&
                                     !ptw_cas_abort_rsp_q && (ptw_cas_lock_q != 2'd2));
  assign iptw_mem_req_ready       = iptw_cas_wr_abort_c
                                  ? (mem_owner_q != MEM_OWN_IPTW)
                                  : (dmem_req_ready && (mem_owner_q == MEM_OWN_NONE) &&
                                     !iptw_cas_abort_rsp_q && (ptw_cas_lock_q != 2'd1) &&
                                     ((ptw_cas_lock_q == 2'd2) || !ptw_mem_req_valid));
  assign vec_mem_dmem_req_valid_c = vec_mem_req_valid && !vec_mem_dc_elig_c && !vec_dc_inflight_q;
  assign vec_mem_dmem_req_ready_c = dmem_req_ready && (mem_owner_q == MEM_OWN_NONE) &&
                                    (ptw_cas_lock_q == 2'd0) &&
                                    !ptw_mem_req_valid && !iptw_mem_req_valid;
  assign cfi_dmem_req_ready_c     = dmem_req_ready && (mem_owner_q == MEM_OWN_NONE) &&
                                    (ptw_cas_lock_q == 2'd0) &&
                                    !ptw_mem_req_valid && !iptw_mem_req_valid &&
                                    !vec_mem_dmem_req_valid_c;
  assign vec_mem_req_ready        = vec_mem_dc_elig_c
                                  ? (vec_mem_dc_want_p0_c && dc_cpu_req_ready)
                                  : (!vec_dc_inflight_q && vec_mem_dmem_req_ready_c);
  // Wave 22: Coherent L1D + Tile-L0 line invalidation whenever Svadu PTE A/D writeback
  // or Zicfiss shadow-stack write lands directly on dmem (bypassing L1D).
  // Registered by 1 cycle to break any combinational snoop -> L0-hit -> dmem-arb loop;
  // still strictly completes before the dmem write response can retire any younger op.
  logic                          w22_dmem_wr_inv_q;
  logic [63:0]                   w22_dmem_wr_pa_q;
  assign w22_dmem_wr_fire_c    = (ptw_sel_c && ptw_mem_req_ready && ptw_mem_we) ||
                                 (iptw_sel_c && iptw_mem_req_ready && iptw_mem_we) ||
                                 (cfi_dmem_req_valid_c && cfi_dmem_req_ready_c && cfi_dmem_req_we_c);
  assign w22_dmem_wr_pa_next_c = (ptw_sel_c && ptw_mem_req_ready && ptw_mem_we)
                               ? ptw_mem_addr
                               : ((iptw_sel_c && iptw_mem_req_ready && iptw_mem_we)
                                  ? iptw_mem_addr : cfi_dmem_req_addr_c);
  always_ff @(posedge clk) begin : w22_dmem_wr_inv_ff
    if (rst) begin
      w22_dmem_wr_inv_q <= 1'b0;
      w22_dmem_wr_pa_q  <= 64'd0;
    end else begin
      w22_dmem_wr_inv_q <= w22_dmem_wr_fire_c;
      if (w22_dmem_wr_fire_c) begin
        w22_dmem_wr_pa_q <= w22_dmem_wr_pa_next_c;
      end
    end
  end
  assign w22_dmem_wr_inv_c = w22_dmem_wr_inv_q;
  assign w22_dmem_wr_pa_c  = w22_dmem_wr_pa_q;
  // Limited anti-starvation priority for uncached IMC preview beats after at least
  // one back-to-back demand load blocks spare DMEM bandwidth under fast fetch.
  assign uc_imc_prio_c = fe_fast_fetch_en_i && !cache_en_i &&
                         uc_b2_en_c && uc_imc_bus_active_q &&
                         !uc_imc_bus_inflight_q && !uc_imc_bus_dirty_q &&
                         !ptw_mem_req_valid && !iptw_mem_req_valid &&
                         !vec_mem_dmem_req_valid_c && !cfi_dmem_req_valid_c &&
                         !(dc_mem_req_valid && (dc_mem_req.we || dc_mem_req.amo)) &&
                         uc_imc_starve_q;

  // Wave 10D-3: allow up to 16 pipelined cache-line refill/writeback beats
  // (`!dc_mem_req_cpu`) on MEM_OWN_EP when CORE_L1D_NB_EN=1 and no higher-priority
  // master (PTW/IPTW/uncached-VEC) is requesting dmem. CPU bypasses (`dc_mem_req_cpu=1`)
  // remain strictly single-outstanding.
  logic dmem_ep_pipe_ok_c;
  assign dmem_ep_pipe_ok_c  = CORE_L1D_NB_EN && (mem_owner_q == MEM_OWN_EP) &&
                              (dmem_ep_inflight_q < 7'(CORE_DMEM_PIPE_MAX_BEATS)) &&
                              !dc_mem_req_cpu && !dmem_ep_cpu_q &&
                              (ptw_cas_lock_q == 2'd0) &&
                              !ptw_mem_req_valid && !iptw_mem_req_valid &&
                              !vec_mem_dmem_req_valid_c && !cfi_dmem_req_valid_c &&
                              !uc_imc_prio_c;

  assign dc_mem_req_ready   = dmem_req_ready &&
                              ((mem_owner_q == MEM_OWN_NONE) || dmem_ep_pipe_ok_c) &&
                              (ptw_cas_lock_q == 2'd0) &&
                              !ptw_mem_req_valid && !iptw_mem_req_valid &&
                              !vec_mem_dmem_req_valid_c && !cfi_dmem_req_valid_c &&
                              !uc_imc_prio_c;
  assign uc_imc_dmem_req_valid_c = !cache_en_i && uc_imc_bus_req_valid &&
                                   (uc_imc_prio_c || (!dc_mem_req_valid && !ep_mem_req_valid));
  assign uc_imc_dmem_req_ready_c = dmem_req_ready && (mem_owner_q == MEM_OWN_NONE) &&
                                   (ptw_cas_lock_q == 2'd0) &&
                                   !ptw_mem_req_valid && !iptw_mem_req_valid &&
                                   !vec_mem_dmem_req_valid_c && !cfi_dmem_req_valid_c &&
                                   (uc_imc_prio_c || (!dc_mem_req_valid && !ep_mem_req_valid));
  assign dmem_req_valid    = ((mem_owner_q == MEM_OWN_NONE) &&
                              (ptw_sel_c || iptw_sel_c ||
                               ((ptw_cas_lock_q == 2'd0) &&
                                (vec_mem_dmem_req_valid_c || cfi_dmem_req_valid_c ||
                                 dc_mem_req_valid || uc_imc_dmem_req_valid_c)))) ||
                             (dmem_ep_pipe_ok_c && dc_mem_req_valid);
  assign o_mem_req_owner = ptw_sel_c ? MEM_OWN_PTW
                         : (iptw_sel_c ? MEM_OWN_IPTW
                         : (vec_mem_dmem_req_valid_c ? MEM_OWN_VEC
                         : (cfi_dmem_req_valid_c ? MEM_OWN_CFI
                         : ((dc_mem_req_valid && !uc_imc_prio_c) ? MEM_OWN_EP : MEM_OWN_IMC))));
  always_comb begin
    dmem_req_dirty_wb = 1'b0;
    dmem_req_pbmt_o = 2'd0;
    if (ptw_sel_c) begin
      // A PTE access is always an 8-byte access to the PTE's physical address.
      // Under Svadu (`ptw_is_cas_c`), Beat 1 (we=0) and Beat 2 (we=1) carry
      // `amo=1, amo_op=AMO_OP_CAS` for coherent multi-hart CAS serialization.
      dmem_req.we     = ptw_mem_we;
      dmem_req.addr   = ptw_mem_addr;
      dmem_req.size   = mosaic_pkg::SZ_DBL;
      dmem_req.wstrb  = ptw_mem_wstrb;
      dmem_req.wdata  = ptw_mem_wdata;
      dmem_req.amo    = ptw_is_cas_c;
      dmem_req.amo_op = ptw_is_cas_c ? mosaic_uop_pkg::AMO_OP_CAS : mosaic_pkg::AMO_ADD;
      dmem_req.aq     = ptw_is_cas_c;
      dmem_req.rl     = ptw_is_cas_c;
      dmem_req_pbmt_o = 2'd0;
    end else if (iptw_sel_c) begin
      // The instruction-side walker's PTE access: the same shape, its own port.
      dmem_req.we     = iptw_mem_we;
      dmem_req.addr   = iptw_mem_addr;
      dmem_req.size   = mosaic_pkg::SZ_DBL;
      dmem_req.wstrb  = iptw_mem_wstrb;
      dmem_req.wdata  = iptw_mem_wdata;
      dmem_req.amo    = iptw_is_cas_c;
      dmem_req.amo_op = iptw_is_cas_c ? mosaic_uop_pkg::AMO_OP_CAS : mosaic_pkg::AMO_ADD;
      dmem_req.aq     = iptw_is_cas_c;
      dmem_req.rl     = iptw_is_cas_c;
      dmem_req_pbmt_o = 2'd0;
    end else if (vec_mem_dmem_req_valid_c) begin
      // The packetizer's one request per element: the 8-byte-aligned beat, the
      // byte enables relative to it and the lane-positioned data. Never an
      // atomic, never ordered by aq/rl -- the packetizer orders its own stream.
      dmem_req.we     = vec_mem_req_we;
      dmem_req.addr   = vec_mem_req_addr;
      dmem_req.size   = vec_mem_req_size[2:0];
      dmem_req.wstrb  = vec_mem_req_wmask;
      dmem_req.wdata  = vec_mem_req_wdata;
      dmem_req.amo    = 1'b0;
      dmem_req.amo_op = mosaic_pkg::AMO_ADD;
      dmem_req.aq     = 1'b0;
      dmem_req.rl     = 1'b0;
      dmem_req_pbmt_o = vec_xl_pbmt_c;
    end else if (cfi_dmem_req_valid_c) begin
      // Wave 22: Zicfiss shadow-stack 8B read/write beat on MEM_OWN_CFI
      dmem_req.we     = cfi_dmem_req_we_c;
      dmem_req.addr   = cfi_dmem_req_addr_c;
      dmem_req.size   = mosaic_pkg::SZ_DBL;
      dmem_req.wstrb  = cfi_dmem_req_we_c ? 8'hFF : 8'h00;
      dmem_req.wdata  = cfi_dmem_req_wdata_c;
      dmem_req.amo    = 1'b0;
      dmem_req.amo_op = mosaic_pkg::AMO_ADD;
      dmem_req.aq     = 1'b0;
      dmem_req.rl     = 1'b0;
      dmem_req_pbmt_o = cfi_mem_pbmt_q;
    end else if (dc_mem_req_valid && !uc_imc_prio_c) begin
      dmem_req        = dc_mem_req;
      dmem_req_pbmt_o = dc_mem_req_pbmt;
      // Only the selected cache-generated write transfers dirty line ownership.
      dmem_req_dirty_wb = dmem_req_valid && !dc_mem_req_cpu && dc_mem_req.we;
    end else begin
      dmem_req        = uc_imc_bus_req;
      dmem_req_pbmt_o = 2'd0;
    end
  end
  assign dmem_rsp_ready = (mem_owner_q == MEM_OWN_PTW)  ? ptw_mem_rsp_ready
                        : (mem_owner_q == MEM_OWN_IPTW) ? iptw_mem_rsp_ready
                        : (mem_owner_q == MEM_OWN_EP)  ? dc_mem_rsp_ready
                        : (mem_owner_q == MEM_OWN_VEC) ? 1'b1
                        : 1'b1;

  always_ff @(posedge clk) begin
    if (rst) begin
      mem_owner_q        <= MEM_OWN_NONE;
      uc_imc_starve_q    <= 1'b0;
      dmem_ep_inflight_q <= 7'd0;
      dmem_ep_cpu_q      <= 1'b0;
      ptw_cas_lock_q          <= 2'd0;
      ptw_cas_line_q          <= 58'd0;
      ptw_cas_exp_q           <= 64'd0;
      ptw_cas_snooped_q       <= 1'b0;
      ptw_inflight_cas_cmp_q  <= 1'b0;
      iptw_inflight_cas_cmp_q <= 1'b0;
      ptw_cas_abort_rsp_q     <= 1'b0;
      iptw_cas_abort_rsp_q    <= 1'b0;
    end else begin
      // Wave 26 / W4 v4.0 (P0-6 + P0-7): Svadu 2-beat atomic CAS lock & snoop tracking.
      // Preserves CAS lock across V=1 G-stage walks between Phase 1 and Phase 2, and
      // aborts Phase-2 writes before hitting the bus if any snoop or local write arrived.
      ptw_cas_abort_rsp_q  <= ptw_cas_abort_fire_c;
      iptw_cas_abort_rsp_q <= iptw_cas_abort_fire_c;
      if (ptw_mem_rsp_valid)  ptw_inflight_cas_cmp_q  <= 1'b0;
      if (iptw_mem_rsp_valid) iptw_inflight_cas_cmp_q <= 1'b0;

      if (ptw_cas_abort_fire_c) begin
        if (ptw_cas_lock_q == 2'd1) begin
          ptw_cas_lock_q    <= 2'd0;
          ptw_cas_snooped_q <= 1'b0;
        end
      end else if (iptw_cas_abort_fire_c) begin
        if (ptw_cas_lock_q == 2'd2) begin
          ptw_cas_lock_q    <= 2'd0;
          ptw_cas_snooped_q <= 1'b0;
        end
      end else if (ptw_sel_c && ptw_mem_req_ready) begin
        if (ptw_is_cas_c && !ptw_mem_we) begin
          ptw_cas_lock_q         <= 2'd1;
          ptw_cas_line_q         <= ptw_mem_addr[63:6];
          ptw_cas_exp_q          <= ptw_mem_wdata;
          ptw_inflight_cas_cmp_q <= 1'b1;
          ptw_cas_snooped_q      <= loc_snoop_all_i ||
                                    (ext_write_valid && (ext_write_addr[63:6] == ptw_mem_addr[63:6])) ||
                                    ptw_cas_local_wr_c;
        end else if ((ptw_cas_lock_q == 2'd1) && ptw_is_cas_c && ptw_mem_we) begin
          ptw_cas_lock_q    <= 2'd0;
          ptw_cas_snooped_q <= 1'b0;
        end else if ((ptw_cas_lock_q == 2'd1) && (ptw_cas_snoop_hit_c || ptw_cas_local_wr_c)) begin
          ptw_cas_snooped_q <= 1'b1;
        end
      end else if (iptw_sel_c && iptw_mem_req_ready) begin
        if (iptw_is_cas_c && !iptw_mem_we) begin
          ptw_cas_lock_q          <= 2'd2;
          ptw_cas_line_q          <= iptw_mem_addr[63:6];
          ptw_cas_exp_q           <= iptw_mem_wdata;
          iptw_inflight_cas_cmp_q <= 1'b1;
          ptw_cas_snooped_q       <= loc_snoop_all_i ||
                                     (ext_write_valid && (ext_write_addr[63:6] == iptw_mem_addr[63:6])) ||
                                     ptw_cas_local_wr_c;
        end else if ((ptw_cas_lock_q == 2'd2) && iptw_is_cas_c && iptw_mem_we) begin
          ptw_cas_lock_q    <= 2'd0;
          ptw_cas_snooped_q <= 1'b0;
        end else if ((ptw_cas_lock_q == 2'd2) && (ptw_cas_snoop_hit_c || ptw_cas_local_wr_c)) begin
          ptw_cas_snooped_q <= 1'b1;
        end
      end else if (ptw_cas_lock_q == 2'd1) begin
        if (ptw_cas_snoop_hit_c || ptw_cas_local_wr_c) begin
          ptw_cas_snooped_q <= 1'b1;
        end
        if ((ptw_mem_rsp_valid &&
             (dmem_rsp.fault || (!HIER_MMU_V31_EN && ptw_xl_cancel) ||
              (ptw_inflight_cas_cmp_q && (ptw_mem_rdata != ptw_cas_exp_q)))) ||
            ((mem_owner_q == MEM_OWN_NONE) && (!dtlb_busy || ptw_pmp_fault_rsp_q || (!HIER_MMU_V31_EN && ptw_xl_cancel)))) begin
          ptw_cas_lock_q    <= 2'd0;
          ptw_cas_snooped_q <= 1'b0;
        end
      end else if (ptw_cas_lock_q == 2'd2) begin
        if (ptw_cas_snoop_hit_c || ptw_cas_local_wr_c) begin
          ptw_cas_snooped_q <= 1'b1;
        end
        if ((iptw_mem_rsp_valid &&
             (dmem_rsp.fault || (cvm_active_c ? cvm_itlb_cancel_c : fetch_xl_cancel_c) ||
              (iptw_inflight_cas_cmp_q && (iptw_mem_rdata != ptw_cas_exp_q)))) ||
            ((mem_owner_q == MEM_OWN_NONE) &&
             (!itlb_busy || iptw_pmp_fault_rsp_q || (cvm_active_c ? cvm_itlb_cancel_c : fetch_xl_cancel_c)))) begin
          ptw_cas_lock_q    <= 2'd0;
          ptw_cas_snooped_q <= 1'b0;
        end
      end
      if (CORE_L1D_NB_EN) begin
        logic ep_req_fire_v, ep_rsp_fire_v;
        logic [6:0] next_ep_cnt_v;
        ep_req_fire_v = dmem_req_valid && dmem_req_ready && (o_mem_req_owner == MEM_OWN_EP);
        ep_rsp_fire_v = dmem_rsp_valid && dmem_rsp_ready && (mem_owner_q == MEM_OWN_EP);
        next_ep_cnt_v = dmem_ep_inflight_q + 7'(ep_req_fire_v) - 7'(ep_rsp_fire_v);
        dmem_ep_inflight_q <= next_ep_cnt_v;
        if (ep_req_fire_v) begin
          mem_owner_q   <= MEM_OWN_EP;
          dmem_ep_cpu_q <= dc_mem_req_cpu;
        end else if (dmem_req_valid && dmem_req_ready) begin
          mem_owner_q   <= o_mem_req_owner;
          dmem_ep_cpu_q <= 1'b0;
        end else if (dmem_rsp_valid && dmem_rsp_ready) begin
          if ((mem_owner_q != MEM_OWN_EP) || (next_ep_cnt_v == 7'd0)) begin
            mem_owner_q   <= MEM_OWN_NONE;
            dmem_ep_cpu_q <= 1'b0;
          end
        end
      end else begin
        if (dmem_req_valid && dmem_req_ready) begin
          mem_owner_q <= o_mem_req_owner;
        end
        if (dmem_rsp_valid && dmem_rsp_ready) begin
          mem_owner_q <= MEM_OWN_NONE;
        end
      end
      if (cache_en_i || !fe_fast_fetch_en_i || !uc_b2_en_c ||
          !uc_imc_bus_active_q || uc_imc_bus_dirty_q ||
          (uc_imc_dmem_req_valid_c && uc_imc_dmem_req_ready_c)) begin
        uc_imc_starve_q <= 1'b0;
      end else if (dc_mem_req_valid && dc_mem_req_ready &&
                   !dc_mem_req.we && !dc_mem_req.amo && !uc_imc_bus_inflight_q) begin
        uc_imc_starve_q <= 1'b1;
      end
    end
  end

  // ===========================================================================
  // The L1 cache path (I-042) -- data side
  // ===========================================================================
  // The data cache sits between the LSU endpoint's memory port and the
  // endpoint's slot on the PTE/data arbiter. A cacheable access is served by the
  // cache (a miss refills a line, a store allocates and dirties a line, a dirty
  // eviction writes it back); a non-cacheable access -- MMIO, the boot ROM, any
  // atomic -- bypasses with its own size and strobes. The PTE walker is *not*
  // behind the cache: page tables are read directly, so a translation is never
  // served from a stale line (see the report's "not covered").
  // Diagnostic-only dcache-path observation outputs this path does not read:
  // the request/response identity copies (the core keys responses through the
  // endpoint's own id, above) and the txn counter surface. Named exact-width
  // wires (not empty pins) keep the build free of empty-pin warnings without
  // adding hardware. Widths mirror mosaic_l1_cache_path's ports as instantiated
  // (EPOCH_W=1 here).


  // --------------------------------------------------------------------------
  // The locality path's core-side wiring (I-060)
  // --------------------------------------------------------------------------
  // `loc_txn_pc` is the ROB PC of the load the endpoint is serving (the
  // prefetcher's control identity); `loc_vpn_c` is the served access's virtual
  // page; `loc_inv_store_*` is this hart's store/AMO commit, taken at the
  // endpoint's memory port -- the point at which the store has retired and is
  // reaching memory, which is exactly "the store committed". A line request the
  // cache makes for a *bypass* access is not a reuse and never reaches the
  // locality path, so no other store pulse is needed.
  assign loc_vpn_c = ep_mem_vpn;
  assign loc_inv_store_valid_c = (ep_mem_req_valid && ep_mem_req_ready &&
                                  (ep_mem_req.we || ep_mem_req.amo)) ||
                                 wcb_dc_beat_fire_c;
  assign loc_inv_store_pa_c = wcb_dc_beat_fire_c ? wcb_drain_beat_pa_c : ep_mem_req.addr;
  // The fence-like system instructions, each as the system unit's own writeback
  // pulse. A FENCE and a FENCE.I invalidate every entry; an SFENCE.VMA or
  // SINVAL.VMA invalidates the ASID and/or page it names (they have the same
  // invalidation semantics), and is never treated as a memory-data fence.
  assign loc_fence_valid_c = sys_wb_valid &&
                             (sys_fence_q || sys_fence_i_q || sys_sfence_vma_q ||
                              sys_sinval_vma_q) && !sys_exc;
  assign loc_fence_kind_c  = sys_fence_i_q ? 2'd1
                              : ((sys_sfence_vma_q || sys_sinval_vma_q) ? 2'd2 : 2'd0);
  assign loc_fence_vpn_c   = sys_src1_q[38:12];

  // Forward declaration for Wave 10D-3 non-blocking L1D generate block (Slang W4/W8 clean)

  // --------------------------------------------------------------------------
  // Wave 10D-3: Non-Blocking Load Tracker + 2-Port L1D Steering & Response Demux
  // --------------------------------------------------------------------------
  generate
    if (CORE_L1D_NB_EN) begin : g_nb_ld_trk
      logic                     nb_trk_valid_q    [CORE_NB_LD_N];
      logic                     nb_trk_killed_q   [CORE_NB_LD_N];
      logic                     nb_trk_l0_stale_q [CORE_NB_LD_N];
      mosaic_uop_pkg::uop_id_t  nb_trk_id_q       [CORE_NB_LD_N];
      logic [2:0]               nb_trk_off_q      [CORE_NB_LD_N];
      logic [1:0]               nb_trk_size_q     [CORE_NB_LD_N];
      logic                     nb_trk_signed_q   [CORE_NB_LD_N];
      logic [63:0]              nb_trk_tval_q     [CORE_NB_LD_N];
      logic [57:0]              nb_trk_line_q     [CORE_NB_LD_N];

      logic                     nb_trk_free0_v, nb_trk_free1_v;
      logic [CORE_NB_LD_W-1:0]  nb_trk_free0_idx, nb_trk_free1_idx;
      logic                     nb_ld0_want_p0_c, nb_ld0_want_p1_c;
      logic                     nb_ld1_slot_v_c, nb_ld1_want_p1_c;
      logic [CORE_NB_LD_W-1:0]  nb_ld1_slot_c;
      localparam int unsigned   NB_ID_PAD_W = (CORE_DC_ID_W > 1) ? (CORE_DC_ID_W - 1) : 1;
      logic                     uc_imc_st_conflict_c;
      logic                     uc_imc_dc_p1_want_c;
      logic [CORE_DC_ID_W-1:0]  rsp0_id_c, rsp1_id_c;
      logic                     dc_cpu_rsp_is_ep_c, dc_cpu_rsp2_is_ep_c;
      logic                     dc_cpu_rsp_is_nb_c, dc_cpu_rsp2_is_nb_c;
      logic [CORE_NB_LD_W-1:0]  rsp0_nb_idx_c, rsp1_nb_idx_c;
      logic                     nb_rsp0_accept_c, nb_rsp1_accept_c;

      // Free-slot scan + any-valid check
      always_comb begin
        nb_ld_any_valid_c = 1'b0;
        nb_trk_free0_v    = 1'b0;
        nb_trk_free1_v    = 1'b0;
        nb_trk_free0_idx  = '0;
        nb_trk_free1_idx  = '0;
        for (int unsigned k = 0; k < CORE_NB_LD_N; k++) begin
          if (nb_trk_valid_q[k]) begin
            nb_ld_any_valid_c = 1'b1;
          end else if (!nb_trk_free0_v) begin
            nb_trk_free0_v   = 1'b1;
            nb_trk_free0_idx = CORE_NB_LD_W'(k);
          end else if (!nb_trk_free1_v) begin
            nb_trk_free1_v   = 1'b1;
            nb_trk_free1_idx = CORE_NB_LD_W'(k);
          end
        end
      end

      // Eligibility of lq_tx (load 0) and lq_req2 (load 1) for direct non-blocking L1D issue
      // W4 v3.1 Phase 4B: Fine-grained per-uop uop.ztso gating (RVWMO loads stay 100% lockless!)
      assign nb_ld0_elig_c = cache_en_i && (!lq_req_ztso_w || CORE_ZTSO_SNOOP_EN) &&
                             !(lq_req_ztso_w && ztso_track_full_eff_c) && !ztso_ep_ld0_blk_c && !ztso_mid_macro_ld0_c && !lq_st_aq_block_c &&
                             lq_tx_valid && !uc_l0_fast_fire_c &&
                             !wcb_fwd0_fire_c && !wcb_ld0_block_c && !wcb_st_strict_wait_c &&
                             !lq_flush && !lq_hold_pflush_c &&
                             !lq_tx_req.we && !amo_active_c &&
                             !(amo_atomic_valid && mosaic_uop_pkg::uop_id_eq(lq_tx_req.id, amo_atomic_id)) &&
                             !lq_tx_req.is_amo && !lq_tx_req.is_lr && !lq_tx_req.is_sc &&
                             !lq_tx_req.aq && !lq_tx_req.rl && !lq_tx_req.size[2] &&
                             (lq_tx_pbmt_c == 2'd0) &&
                             !ser_hold_valid_q && !ser_dev_out_q &&
                             !dcache_flush &&
                             !(fp_state_dep_mem[lq_tx_req.id.rob_index] && fp_load_state_off_c) &&
                             uc_l0_pmp_allow &&
                             uc_l0_nat_aligned_c &&
                             !st_fifo_ld_overlap_c &&
                             !(sq_inflight_eff_c &&
                               (sq_inflight_cmo_q || sq_inflight_cross_q ||
                                pa_byte_overlap(sq_inflight_pa_q, sq_inflight_size_q,
                                                uc_l0_pa_c, lq_tx_req.size))) &&
                             mosaic_cfg_pkg::mosaic_pa_is_ram(uc_l0_pa_c) &&
                             mosaic_cfg_pkg::mosaic_pa_is_ram(uc_l0_pa_c + uc_l0_size_bytes_c - 64'd1) &&
                             mosaic_cfg_pkg::mosaic_pa_cacheable(uc_l0_pa_c) &&
                             mosaic_cfg_pkg::mosaic_pa_normal(uc_l0_pa_c) &&
                             !mosaic_uop_pkg::is_device_addr(uc_l0_pa_c);

      assign nb_ld1_elig_c = CORE_DUAL_MEM && CORE_L1D_DUAL_BANK && cache_en_i &&
                             (!lq_req2_ztso_w || CORE_ZTSO_SNOOP_EN) &&
                             !(lq_req2_ztso_w && ztso_track_almost_full_eff_c) && !ztso_mid_macro_ld1_c && !lq2_st_aq_block_c &&
                             lq_req2_valid && !uc_l0_fast2_fire_c &&
                             !wcb_fwd1_fire_c && !wcb_ld1_block_c && !wcb_st_strict_wait_c && !lq_flush &&
                             !csr_v && !csr_v_xl &&
`ifdef MOSAIC_PMP_MUTANT_M_MODE_ENFORCED
                             (!xlate_active_c && !CORE_HAS_PMP) &&
`else
                             ((!xlate_active_c && !fe_lbuf_pmp_any_en_c &&
                               (!CORE_HAS_PMP || (eff_priv_c == mosaic_csr_pkg::MOSAIC_PRIV_M))) ||
                              lq_udtlb_ld1_ok_c) &&
`endif
                             !h_guest_mem[lq_req2.id.rob_index] &&
                             !lq_req2.we && !amo_active_c &&
                             !(amo_atomic_valid && mosaic_uop_pkg::uop_id_eq(lq_req2.id, amo_atomic_id)) &&
                             !lq_req2.is_amo && !lq_req2.is_lr && !lq_req2.is_sc &&
                             !lq_req2.aq && !lq_req2.rl && !lq_req2.size[2] &&
                             !ser_hold_valid_q && !ser_dev_out_q &&
                             !dcache_flush &&
                             !(fp_state_dep_mem[lq_req2.id.rob_index] && fp_load_state_off_c) &&
                             uc_l0_nat_aligned2_c &&
                             !st_fifo_ld2_overlap_c &&
                             !(sq_inflight_eff_c &&
                               (sq_inflight_cmo_q || sq_inflight_cross_q ||
                                pa_byte_overlap(sq_inflight_pa_q, sq_inflight_size_q,
                                                uc_l0_pa2_c, lq_req2.size))) &&
                             mosaic_cfg_pkg::mosaic_pa_is_ram(uc_l0_pa2_c) &&
                             mosaic_cfg_pkg::mosaic_pa_is_ram(uc_l0_pa2_c + uc_l0_size2_bytes_c - 64'd1) &&
                             mosaic_cfg_pkg::mosaic_pa_cacheable(uc_l0_pa2_c) &&
                             mosaic_cfg_pkg::mosaic_pa_normal(uc_l0_pa2_c) &&
                             !mosaic_uop_pkg::is_device_addr(uc_l0_pa2_c);

      // IMC vs st_fifo/sq_inflight/WCB line conflict check
      always_comb begin
        logic [ST_FIFO_PTR_W-1:0] sf_idx_v;
        uc_imc_st_conflict_c = sq_inflight &&
                               (sq_inflight_cmo_q || sq_inflight_cross_q ||
                                (sq_inflight_pa_q[63:6] == uc_imc_bus_req.addr[63:6]));
        if (CORE_WCB_ACT_EN &&
            wcb_line_conflicts(uc_imc_bus_req.addr[63:6], wcb_line_valid_c,
                               wcb_line_tag_flat_c, wcb_dc_inflight_q, wcb_dc_inflight_pa_q[63:6])) begin
          uc_imc_st_conflict_c = 1'b1;
        end
        if (sq_drain_valid &&
            (sq_drain_req.size[2] || sq_drain_pa_hi_v_c ||
             (sq_drain_pa_c[63:6] == uc_imc_bus_req.addr[63:6]))) begin
          uc_imc_st_conflict_c = 1'b1;
        end
        sf_idx_v = {ST_FIFO_PTR_W{1'b0}};
        for (int unsigned k = 0; k < CORE_SQ_N; k++) begin
          if (CORE_SQ_CNT_W'(k) < st_fifo_cnt_q) begin
            sf_idx_v = st_fifo_ptr_add(st_fifo_head_q, ST_FIFO_PTR_W'(k));
            if (st_fifo_size[sf_idx_v][2] || st_fifo_pa_hi_v_q[sf_idx_v] ||
                (st_fifo_pa[sf_idx_v][63:6] == uc_imc_bus_req.addr[63:6])) begin
              uc_imc_st_conflict_c = 1'b1;
            end
          end
        end
      end

      // Wave 12E-3 / 20A (P0-NEW-1): Normal cacheable RAM vector accesses (both
      // Bare and Sv39/Sv48 translated with PBMT==0) go coherently through L1D Port 0.
      assign vec_mem_dc_elig_c = cache_en_i && vec_mem_req_valid &&
                                 (!CORE_WCB_ACT_EN || (wcb_empty_c && !wcb_dc_inflight_q)) &&
                                 (mem_owner_q != MEM_OWN_VEC) &&
                                 !dcache_flush && !dcache_inv_valid &&
                                 (vec_xl_pbmt_c == 2'd0) &&
                                 (vec_mem_req_addr[2:0] == 3'd0) &&
                                 mosaic_cfg_pkg::mosaic_pa_is_ram(vec_mem_req_addr) &&
                                 mosaic_cfg_pkg::mosaic_pa_is_ram(vec_mem_req_addr + 64'd7) &&
                                 mosaic_cfg_pkg::mosaic_pa_cacheable(vec_mem_req_addr) &&
                                 mosaic_cfg_pkg::mosaic_pa_normal(vec_mem_req_addr) &&
                                 !mosaic_uop_pkg::is_device_addr(vec_mem_req_addr);
      assign vec_mem_dc_want_p0_c = vec_mem_dc_elig_c &&
                                    (!vec_dc_inflight_q || (vec_dc_rsp_valid_c && !vec_dc_rsp_fault_c)) &&
                                    !ep_mem_req_valid;

      // Wave 12E-4: Adaptive 4-stream demand-miss-trained idle-port L1D prefetcher.
      logic        l1d_pf_dc_p1_want_c;
      logic [63:0] l1d_pf_req_addr_c;
      if (CORE_L1D_PF_EN) begin : g_l1d_pf
        logic [3:0]  pf_s_valid_q, pf_s_conf_q, pf_s_dir_q, pf_s_armed_q;
        logic [1:0]  pf_s_rr_q;
        logic        pf_pend_v_q, pf_inflight_q;
        logic [57:0] pf_s_line_q [0:3];
        logic [57:0] pf_pend_line_q, pf_inflight_line_q;
        logic        pf_miss_evt_c, pf_hit0_evt_c, pf_hit1_evt_c;
        logic [57:0] pf_miss_line_c, pf_hit0_line_c, pf_hit1_line_c;
        logic        pf_st_conflict_c, pf_addr_ok_c, pf_rsp_done_c, pf_accept_c;
        logic        pf_m_dup_c, pf_m_hit_c, pf_m_dir_c;
        logic [1:0]  pf_m_idx_c;
        logic [57:0] pf_m_next_c;
        logic        pf_m_same_pg_c;
        logic        pf_h_hit_c, pf_h_same_pg_c;
        logic [1:0]  pf_h_idx_c;
        logic [57:0] pf_h_next_c;

        assign l1d_pf_inflight_c = pf_inflight_q;
        assign l1d_pf_req_addr_c = {pf_pend_line_q, 6'd0};
        assign pf_rsp_done_c     = pf_inflight_q && (dc_cpu_rsp_is_pf_c || dc_cpu_rsp2_is_pf_c);
        assign pf_miss_evt_c     = cache_en_i && fe_fast_fetch_en_i &&
                                   !dcache_flush && !dcache_inv_valid &&
                                   !xlate_active_c && !csr_v && !csr_v_xl &&
                                   dc_mem_req_valid && dc_mem_req_ready &&
                                   !dc_mem_req_cpu && !dc_mem_req.we &&
                                   (dc_mem_req.addr[5:3] == 3'd0) &&
                                   !(pf_inflight_q && (dc_mem_req.addr[63:6] == pf_inflight_line_q));
        assign pf_miss_line_c    = dc_mem_req.addr[63:6];
        assign pf_hit0_evt_c     = cache_en_i && fe_fast_fetch_en_i &&
                                   dc_cpu_rsp_valid && dc_cpu_rsp_line_valid && !dc_cpu_rsp.fault &&
                                   (dc_cpu_rsp_is_nb_c || dc_cpu_rsp_is_vec_c) && !dc_cpu_rsp_nb_killed_c;
        assign pf_hit0_line_c    = dc_cpu_rsp_line_pa[63:6];
        assign pf_hit1_evt_c     = cache_en_i && fe_fast_fetch_en_i &&
                                   dc_cpu_rsp2_valid && dc_cpu_rsp2_line_valid && !dc_cpu_rsp2.fault &&
                                   (dc_cpu_rsp2_is_nb_c || dc_cpu_rsp2_is_vec_c) && !dc_cpu_rsp2_nb_killed_c;
        assign pf_hit1_line_c    = dc_cpu_rsp2_line_pa[63:6];

        always_comb begin
          logic [ST_FIFO_PTR_W-1:0] sf_idx_v;
          pf_st_conflict_c = sq_inflight &&
                             (sq_inflight_cmo_q || sq_inflight_cross_q ||
                              (sq_inflight_pa_q[63:6] == pf_pend_line_q));
          if (CORE_WCB_ACT_EN &&
              wcb_line_conflicts(pf_pend_line_q, wcb_line_valid_c,
                                 wcb_line_tag_flat_c, wcb_dc_inflight_q, wcb_dc_inflight_pa_q[63:6])) begin
            pf_st_conflict_c = 1'b1;
          end
          if (sq_drain_valid &&
              (sq_drain_req.size[2] || sq_drain_pa_hi_v_c ||
               (sq_drain_pa_c[63:6] == pf_pend_line_q))) begin
            pf_st_conflict_c = 1'b1;
          end
          sf_idx_v = {ST_FIFO_PTR_W{1'b0}};
          for (int unsigned k = 0; k < CORE_SQ_N; k++) begin
            if (CORE_SQ_CNT_W'(k) < st_fifo_cnt_q) begin
              sf_idx_v = st_fifo_ptr_add(st_fifo_head_q, ST_FIFO_PTR_W'(k));
              if (st_fifo_size[sf_idx_v][2] || st_fifo_pa_hi_v_q[sf_idx_v] ||
                  (st_fifo_pa[sf_idx_v][63:6] == pf_pend_line_q)) begin
                pf_st_conflict_c = 1'b1;
              end
            end
          end

          pf_m_dup_c     = 1'b0;
          pf_m_hit_c     = 1'b0;
          pf_m_dir_c     = 1'b0;
          pf_m_idx_c     = 2'd0;
          pf_m_next_c    = 58'd0;
          pf_m_same_pg_c = 1'b0;
          for (int unsigned k = 0; k < 4; k++) begin
            if (pf_s_valid_q[k]) begin
              if (pf_s_line_q[k] == pf_miss_line_c) begin
                pf_m_dup_c = 1'b1;
              end else if (!pf_m_hit_c && ((pf_s_line_q[k] + 58'd1) == pf_miss_line_c)) begin
                pf_m_hit_c     = 1'b1;
                pf_m_dir_c     = 1'b0;
                pf_m_idx_c     = k[1:0];
                pf_m_next_c    = pf_miss_line_c + 58'd1;
                pf_m_same_pg_c = (pf_m_next_c[57:6] == pf_miss_line_c[57:6]);
              end else if (!pf_m_hit_c && ((pf_s_line_q[k] - 58'd1) == pf_miss_line_c)) begin
                pf_m_hit_c     = 1'b1;
                pf_m_dir_c     = 1'b1;
                pf_m_idx_c     = k[1:0];
                pf_m_next_c    = pf_miss_line_c - 58'd1;
                pf_m_same_pg_c = (pf_m_next_c[57:6] == pf_miss_line_c[57:6]);
              end
            end
          end

          pf_h_hit_c     = 1'b0;
          pf_h_idx_c     = 2'd0;
          pf_h_next_c    = 58'd0;
          pf_h_same_pg_c = 1'b0;
          for (int unsigned k = 0; k < 4; k++) begin
            if (!pf_h_hit_c && pf_s_valid_q[k] && pf_s_armed_q[k]) begin
              if (pf_hit0_evt_c && (pf_s_line_q[k] == pf_hit0_line_c)) begin
                pf_h_hit_c     = 1'b1;
                pf_h_idx_c     = k[1:0];
                pf_h_next_c    = pf_s_dir_q[k] ? (pf_hit0_line_c - 58'd1) : (pf_hit0_line_c + 58'd1);
                pf_h_same_pg_c = (pf_h_next_c[57:6] == pf_hit0_line_c[57:6]);
              end else if (pf_hit1_evt_c && (pf_s_line_q[k] == pf_hit1_line_c)) begin
                pf_h_hit_c     = 1'b1;
                pf_h_idx_c     = k[1:0];
                pf_h_next_c    = pf_s_dir_q[k] ? (pf_hit1_line_c - 58'd1) : (pf_hit1_line_c + 58'd1);
                pf_h_same_pg_c = (pf_h_next_c[57:6] == pf_hit1_line_c[57:6]);
              end
            end
          end
        end

        assign pf_addr_ok_c = mosaic_cfg_pkg::mosaic_pa_is_ram(l1d_pf_req_addr_c) &&
                              mosaic_cfg_pkg::mosaic_pa_is_ram(l1d_pf_req_addr_c + 64'd63) &&
                              mosaic_cfg_pkg::mosaic_pa_cacheable(l1d_pf_req_addr_c) &&
                              mosaic_cfg_pkg::mosaic_pa_normal(l1d_pf_req_addr_c) &&
                              !mosaic_uop_pkg::is_device_addr(l1d_pf_req_addr_c);

        assign l1d_pf_dc_p1_want_c = cache_en_i && fe_fast_fetch_en_i &&
                                     pf_pend_v_q && !pf_inflight_q &&
                                     !(CORE_WCB_ACT_EN && (wcb_pf_inflight_cnt_q != 4'd0)) &&
                                     !nb_ld0_want_p1_c && !nb_ld1_want_p1_c &&
                                     !uc_imc_dc_p1_want_c &&
                                     !dcache_inv_valid && !dcache_flush &&
                                     !xlate_active_c && !csr_v && !csr_v_xl &&
                                     !pf_st_conflict_c && pf_addr_ok_c &&
                                     (dmem_ep_inflight_q < 7'(CORE_DMEM_PF_MAX_BEATS));
        assign pf_accept_c = l1d_pf_dc_p1_want_c && dc_cpu_req2_ready;

        // Clock-only bulk line addresses (slang-tidy [RegisterHasNoReset] compliant)
        always_ff @(posedge clk) begin : g_l1d_pf_addr_unreset
          if (pf_accept_c) begin
            pf_inflight_line_q <= pf_pend_line_q;
          end
          if (pf_miss_evt_c) begin
            if (pf_m_hit_c && !pf_m_dup_c) begin
              if (pf_s_conf_q[pf_m_idx_c] && (pf_s_dir_q[pf_m_idx_c] == pf_m_dir_c)) begin
                pf_s_line_q[pf_m_idx_c] <= pf_m_same_pg_c ? pf_m_next_c : pf_miss_line_c;
                if (pf_m_same_pg_c) begin
                  pf_pend_line_q <= pf_m_next_c;
                end
              end else begin
                pf_s_line_q[pf_m_idx_c] <= pf_miss_line_c;
              end
            end else if (!pf_m_dup_c) begin
              pf_s_line_q[pf_s_rr_q] <= pf_miss_line_c;
            end
          end else if (pf_h_hit_c && pf_h_same_pg_c) begin
            pf_s_line_q[pf_h_idx_c] <= pf_h_next_c;
            pf_pend_line_q          <= pf_h_next_c;
          end
        end

        // Resettable stream control flags (Wave 12F-1: 2-hit sequential confirmation)
        always_ff @(posedge clk) begin
          if (rst) begin
            pf_s_valid_q  <= 4'b0;
            pf_s_conf_q   <= 4'b0;
            pf_s_dir_q    <= 4'b0;
            pf_s_armed_q  <= 4'b0;
            pf_s_rr_q     <= 2'd0;
            pf_pend_v_q   <= 1'b0;
            pf_inflight_q <= 1'b0;
          end else begin
            if (pf_accept_c) begin
              pf_inflight_q <= 1'b1;
              pf_pend_v_q   <= 1'b0;
            end else if (pf_rsp_done_c) begin
              pf_inflight_q <= 1'b0;
            end
            if (dcache_flush || dcache_inv_valid || xlate_active_c || csr_v || csr_v_xl) begin
              pf_pend_v_q  <= 1'b0;
              pf_s_valid_q <= 4'b0;
              pf_s_conf_q  <= 4'b0;
              pf_s_armed_q <= 4'b0;
            end else begin
              if (pf_pend_v_q && (!pf_addr_ok_c || pf_st_conflict_c)) begin
                pf_pend_v_q <= 1'b0;
              end
              if (pf_miss_evt_c) begin
                if (pf_m_hit_c && !pf_m_dup_c) begin
                  if (pf_s_conf_q[pf_m_idx_c] && (pf_s_dir_q[pf_m_idx_c] == pf_m_dir_c)) begin
                    pf_s_armed_q[pf_m_idx_c] <= pf_m_same_pg_c;
                    if (pf_m_same_pg_c) pf_pend_v_q <= 1'b1;
                  end else begin
                    pf_s_conf_q[pf_m_idx_c]  <= 1'b1;
                    pf_s_dir_q[pf_m_idx_c]   <= pf_m_dir_c;
                    pf_s_armed_q[pf_m_idx_c] <= 1'b0;
                  end
                end else if (!pf_m_dup_c) begin
                  pf_s_valid_q[pf_s_rr_q] <= 1'b1;
                  pf_s_conf_q[pf_s_rr_q]  <= 1'b0;
                  pf_s_armed_q[pf_s_rr_q] <= 1'b0;
                  pf_s_rr_q               <= pf_s_rr_q + 2'd1;
                end
              end else if (pf_h_hit_c) begin
                pf_s_armed_q[pf_h_idx_c] <= pf_h_same_pg_c;
                if (pf_h_same_pg_c) pf_pend_v_q <= 1'b1;
              end
            end
          end
        end
      end else begin : g_no_l1d_pf
        assign l1d_pf_inflight_c   = 1'b0;
        assign l1d_pf_dc_p1_want_c = 1'b0;
        assign l1d_pf_req_addr_c   = 64'd0;
      end

      // 2-Port L1D Request Steering:
      //   Port 0: ep_mem_req (stores/AMOs/devices/misaligned) > vec_mem_dc (ID=5) > wcb_dc (ID=7) > nb_ld0 (lq_tx)
      //   Port 1: nb_ld0 (if ep/vec/wcb took Port 0) > nb_ld1 (lq_req2) > uc_imc (ID=4) > l1d_pf (ID=6) > wcb_pf (ID=6)
      assign nb_ld0_want_p0_c    = nb_ld0_elig_c && nb_trk_free0_v &&
                                   !ep_mem_req_valid && !vec_mem_dc_want_p0_c && !wcb_dc_want_p0_c;
      assign nb_ld0_want_p1_c    = CORE_L1D_DUAL_BANK && nb_ld0_elig_c && nb_trk_free0_v &&
                                   (ep_mem_req_valid || vec_mem_dc_want_p0_c || wcb_dc_want_p0_c);
      assign nb_ld1_slot_v_c     = nb_ld0_want_p0_c ? nb_trk_free1_v : nb_trk_free0_v;
      assign nb_ld1_slot_c       = nb_ld0_want_p0_c ? nb_trk_free1_idx : nb_trk_free0_idx;
      assign nb_ld1_want_p1_c    = CORE_L1D_DUAL_BANK && nb_ld1_elig_c && !nb_ld0_want_p1_c && nb_ld1_slot_v_c;
      assign nb_ld0_want_p0_w    = nb_ld0_want_p0_c;
      assign nb_ld0_want_p1_w    = nb_ld0_want_p1_c;
      assign nb_ld1_want_p1_w    = nb_ld1_want_p1_c;
      assign uc_imc_dc_p1_want_c = CORE_L1D_DUAL_BANK && cache_en_i && uc_imc_bus_req_valid &&
                                   !uc_dc_imc_inflight_q && !nb_ld0_want_p1_c && !nb_ld1_want_p1_c &&
                                   !dcache_inv_valid && !dcache_flush &&
                                   !xlate_active_c && !csr_v && !csr_v_xl &&
                                   !uc_imc_st_conflict_c;

      assign wcb_pf_want_p1_c    = CORE_WCB_ACT_EN && CORE_L1D_DUAL_BANK && cache_en_i &&
                                   wcb_pf_pick_valid_c &&
                                   (wcb_cnt_c >= 3'd2) && (st_fifo_cnt_q >= CORE_SQ_CNT_W'(4)) &&
                                   !l1d_pf_inflight_c && !l1d_pf_dc_p1_want_c &&
                                   !nb_ld0_want_p1_c && !nb_ld1_want_p1_c && !uc_imc_dc_p1_want_c &&
                                   !dcache_inv_valid && !dcache_flush &&
                                   !wcb_drain_all_c && !wcb_snoop_all_pend_q && !wcb_ext_snoop_pend_q &&
                                   !loc_snoop_all_i && !ext_write_valid && !w22_dmem_wr_inv_c &&
                                   (wcb_pf_inflight_cnt_q == 4'd0) &&
                                   (dmem_ep_inflight_q <= 7'd16);

      assign uc_imc_dc_req_valid_c = uc_imc_dc_p1_want_c;
      assign uc_imc_dc_req_ready_c = uc_imc_dc_p1_want_c && dc_cpu_req2_ready;
      assign uc_imc_bus_req_ready  = cache_en_i ? uc_imc_dc_req_ready_c : uc_imc_dmem_req_ready_c;

      // Wave 3.0 Lever L8: lowest-priority idle-Port-1 hit-only L1D -> Tile-L0 pre-fill probe
      logic l8_dc_p1_want_c;
      assign l8_dc_p1_want_c       = CORE_L1D_DUAL_BANK && cache_en_i && l8_prev_req_valid_w &&
                                     !l8_inflight_busy_w && !uc_dc_imc_inflight_q &&
                                     !nb_ld0_want_p1_c && !nb_ld1_want_p1_c &&
                                     !uc_imc_dc_p1_want_c && !l1d_pf_dc_p1_want_c && !wcb_pf_want_p1_c &&
                                     !dcache_inv_valid && !dcache_flush;
      assign l8_prev_req_ready_c   = l8_dc_p1_want_c && dc_cpu_req2_ready;

      assign dc_cpu_req_valid  = ep_mem_req_valid || vec_mem_dc_want_p0_c || wcb_dc_want_p0_c || nb_ld0_want_p0_c;
      always_comb begin
        if (ep_mem_req_valid) begin
          dc_cpu_req        = ep_mem_req;
          dc_cpu_req_pbmt_c = ep_pbmt_q;
          dc_cpu_req_id_c   = CORE_DC_ID_W'(ep_mem_req_id);
        end else if (vec_mem_dc_want_p0_c) begin
          dc_cpu_req        = '0;
          dc_cpu_req.we     = vec_mem_req_we;
          dc_cpu_req.addr   = vec_mem_req_addr;
          dc_cpu_req.size   = mosaic_pkg::SZ_DBL;
          dc_cpu_req.wstrb  = vec_mem_req_wmask;
          dc_cpu_req.wdata  = vec_mem_req_wdata;
          dc_cpu_req.amo_op = mosaic_pkg::AMO_ADD;
          dc_cpu_req_pbmt_c = 2'd0;
          dc_cpu_req_id_c   = CORE_DC_ID_VEC;
        end else if (wcb_dc_want_p0_c) begin
          dc_cpu_req        = '0;
          dc_cpu_req.we     = 1'b1;
          dc_cpu_req.addr   = wcb_drain_beat_pa_c;
          dc_cpu_req.size   = mosaic_pkg::SZ_DBL;
          dc_cpu_req.wstrb  = wcb_drain_beat_be_c;
          dc_cpu_req.wdata  = wcb_drain_beat_data_c;
          dc_cpu_req.amo_op = mosaic_pkg::AMO_ADD;
          dc_cpu_req_pbmt_c = 2'd0;
          dc_cpu_req_id_c   = CORE_DC_ID_WCB;
        end else begin
          dc_cpu_req        = '0;
          dc_cpu_req.we     = 1'b0;
          dc_cpu_req.addr   = uc_l0_pa_c;
          dc_cpu_req.size   = {1'b0, lq_tx_req.size[1:0]};
          dc_cpu_req.amo_op = mosaic_pkg::AMO_ADD;
          dc_cpu_req_pbmt_c = 2'd0;
          dc_cpu_req_id_c   = {1'b1, NB_ID_PAD_W'(nb_trk_free0_idx)};
        end
      end
      assign ep_mem_req_ready       = dc_cpu_req_ready;
      assign wcb_drain_beat_ready_c = wcb_dc_want_p0_c && dc_cpu_req_ready;
      assign wcb_dc_beat_fire_c     = wcb_drain_beat_ready_c;

      assign dc_cpu_req2_valid = nb_ld0_want_p1_c || nb_ld1_want_p1_c ||
                                 uc_imc_dc_p1_want_c || l1d_pf_dc_p1_want_c || wcb_pf_want_p1_c ||
                                 l8_dc_p1_want_c;
      assign dc_cpu_req2_hit_only_c = l8_dc_p1_want_c;
      assign dc_cpu_req2_pbmt_c = nb_ld0_want_p1_c ? lq_tx_pbmt_c : 2'd0;
      always_comb begin
        dc_cpu_req2        = '0;
        dc_cpu_req2.amo_op = mosaic_pkg::AMO_ADD;
        if (nb_ld0_want_p1_c) begin
          dc_cpu_req2.addr = uc_l0_pa_c;
          dc_cpu_req2.size = {1'b0, lq_tx_req.size[1:0]};
          dc_cpu_req2_id_c = {1'b1, NB_ID_PAD_W'(nb_trk_free0_idx)};
        end else if (nb_ld1_want_p1_c) begin
          dc_cpu_req2.addr = uc_l0_pa2_c;
          dc_cpu_req2.size = {1'b0, lq_req2.size[1:0]};
          dc_cpu_req2_id_c = {1'b1, NB_ID_PAD_W'(nb_ld1_slot_c)};
        end else if (uc_imc_dc_p1_want_c) begin
          dc_cpu_req2      = uc_imc_bus_req;
          dc_cpu_req2_id_c = CORE_DC_ID_IMC;
        end else if (l1d_pf_dc_p1_want_c) begin
          dc_cpu_req2.addr = l1d_pf_req_addr_c;
          dc_cpu_req2.size = mosaic_pkg::SZ_DBL;
          dc_cpu_req2_id_c = CORE_DC_ID_PF;
        end else if (wcb_pf_want_p1_c) begin
          dc_cpu_req2.addr = wcb_pf_req_addr_c;
          dc_cpu_req2.size = mosaic_pkg::SZ_DBL;
          dc_cpu_req2_id_c = CORE_DC_ID_PF;
        end else begin
          dc_cpu_req2.addr = l8_prev_req_pa_w;
          dc_cpu_req2.size = mosaic_pkg::SZ_DBL;
          dc_cpu_req2_id_c = CORE_DC_ID_IMC;
        end
      end

      assign nb_ld0_accept_c = (nb_ld0_want_p0_c && dc_cpu_req_ready) ||
                               (nb_ld0_want_p1_c && dc_cpu_req2_ready);
      assign nb_ld1_accept_c = nb_ld1_want_p1_c && dc_cpu_req2_ready;

      // 2-Port L1D Response Demux (id < 4 -> u_lsu; 4 -> uc_imc; 5 -> vec; 6 -> l1d_pf/wcb_pf; 7 -> wcb; MSB == 1 -> nb_ld_trk)
      assign rsp0_id_c              = dc_cpu_rsp_id;
      assign rsp1_id_c              = dc_cpu_rsp2_id;
      assign dc_cpu_rsp_is_nb_c     = dc_cpu_rsp_valid  && rsp0_id_c[CORE_DC_ID_W-1];
      assign dc_cpu_rsp2_is_nb_c    = dc_cpu_rsp2_valid && rsp1_id_c[CORE_DC_ID_W-1];
      assign dc_cpu_rsp_is_imc_c    = dc_cpu_rsp_valid  && !rsp0_id_c[CORE_DC_ID_W-1] && (rsp0_id_c == CORE_DC_ID_IMC);
      assign dc_cpu_rsp2_is_imc_c   = dc_cpu_rsp2_valid && !rsp1_id_c[CORE_DC_ID_W-1] && (rsp1_id_c == CORE_DC_ID_IMC);
      assign dc_cpu_rsp_is_vec_c    = dc_cpu_rsp_valid  && !rsp0_id_c[CORE_DC_ID_W-1] && (rsp0_id_c == CORE_DC_ID_VEC);
      assign dc_cpu_rsp2_is_vec_c   = dc_cpu_rsp2_valid && !rsp1_id_c[CORE_DC_ID_W-1] && (rsp1_id_c == CORE_DC_ID_VEC);
      assign dc_cpu_rsp_is_pf_c     = dc_cpu_rsp_valid  && !rsp0_id_c[CORE_DC_ID_W-1] && (rsp0_id_c == CORE_DC_ID_PF);
      assign dc_cpu_rsp2_is_pf_c    = dc_cpu_rsp2_valid && !rsp1_id_c[CORE_DC_ID_W-1] && (rsp1_id_c == CORE_DC_ID_PF);
      assign dc_cpu_rsp_is_wcb_c    = dc_cpu_rsp_valid  && !rsp0_id_c[CORE_DC_ID_W-1] && (rsp0_id_c == CORE_DC_ID_WCB);
      assign dc_cpu_rsp2_is_wcb_c   = dc_cpu_rsp2_valid && !rsp1_id_c[CORE_DC_ID_W-1] && (rsp1_id_c == CORE_DC_ID_WCB);
      assign dc_cpu_rsp_is_ep_c     = dc_cpu_rsp_valid  && !rsp0_id_c[CORE_DC_ID_W-1] && (rsp0_id_c < CORE_DC_ID_W'(4));
      assign dc_cpu_rsp2_is_ep_c    = dc_cpu_rsp2_valid && !rsp1_id_c[CORE_DC_ID_W-1] && (rsp1_id_c < CORE_DC_ID_W'(4));
      assign wcb_dc_rsp_valid_c     = wcb_dc_inflight_q && (dc_cpu_rsp_is_wcb_c || dc_cpu_rsp2_is_wcb_c);
      assign rsp0_nb_idx_c          = rsp0_id_c[CORE_NB_LD_W-1:0];
      assign rsp1_nb_idx_c          = rsp1_id_c[CORE_NB_LD_W-1:0];
      assign dc_cpu_rsp_nb_killed_c = dc_cpu_rsp_is_nb_c  && nb_trk_killed_q[rsp0_nb_idx_c];
      assign dc_cpu_rsp2_nb_killed_c= dc_cpu_rsp2_is_nb_c && nb_trk_killed_q[rsp1_nb_idx_c];
      assign dc_cpu_rsp_l0_stale_c  = dc_cpu_rsp_is_nb_c  && nb_trk_l0_stale_q[rsp0_nb_idx_c];
      assign dc_cpu_rsp2_l0_stale_c = dc_cpu_rsp2_is_nb_c && nb_trk_l0_stale_q[rsp1_nb_idx_c];

      assign ep_mem_rsp_valid = dc_cpu_rsp_is_ep_c || dc_cpu_rsp2_is_ep_c;
      assign ep_mem_rsp       = dc_cpu_rsp_is_ep_c ? dc_cpu_rsp : dc_cpu_rsp2;
      assign ep_mem_rsp_id    = dc_cpu_rsp_is_ep_c
                              ? dc_cpu_rsp_id[CORE_LSU_PIPE_W-1:0]
                              : dc_cpu_rsp2_id[CORE_LSU_PIPE_W-1:0];

      assign uc_imc_dc_rsp_valid_c = uc_dc_imc_inflight_q && (dc_cpu_rsp_is_imc_c || dc_cpu_rsp2_is_imc_c);
      assign uc_imc_dc_rsp_rdata_c = dc_cpu_rsp_is_imc_c ? dc_cpu_rsp.rdata : dc_cpu_rsp2.rdata;
      assign uc_imc_dc_rsp_fault_c = dc_cpu_rsp_is_imc_c ? dc_cpu_rsp.fault : dc_cpu_rsp2.fault;
      assign l8_dc_rsp_valid_c     = l8_inflight_busy_w && (dc_cpu_rsp_is_imc_c || dc_cpu_rsp2_is_imc_c);
      assign l8_dc_rsp_line_valid_c = l8_inflight_busy_w &&
                                      ((dc_cpu_rsp_is_imc_c  && dc_cpu_rsp_line_valid  && !dc_cpu_rsp.fault) ||
                                       (dc_cpu_rsp2_is_imc_c && dc_cpu_rsp2_line_valid && !dc_cpu_rsp2.fault));

      assign vec_dc_rsp_valid_c = vec_dc_inflight_q && (dc_cpu_rsp_is_vec_c || dc_cpu_rsp2_is_vec_c);
      assign vec_dc_rsp_rdata_c = dc_cpu_rsp_is_vec_c ? dc_cpu_rsp.rdata : dc_cpu_rsp2.rdata;
      assign vec_dc_rsp_fault_c = dc_cpu_rsp_is_vec_c ? dc_cpu_rsp.fault : dc_cpu_rsp2.fault;

      assign nb_rsp0_live_c = dc_cpu_rsp_is_nb_c  && !nb_trk_killed_q[rsp0_nb_idx_c] && !lq_flush;
      assign nb_rsp1_live_c = dc_cpu_rsp2_is_nb_c && !nb_trk_killed_q[rsp1_nb_idx_c] && !lq_flush;

      // Data lane shift + sign/zero extension for NB Port 0 and Port 1 load responses
      always_comb begin
        logic [63:0] sh0_v, sh1_v;
        sh0_v = dc_cpu_rsp.rdata  >> {nb_trk_off_q[rsp0_nb_idx_c], 3'b000};
        sh1_v = dc_cpu_rsp2.rdata >> {nb_trk_off_q[rsp1_nb_idx_c], 3'b000};
        nb_rsp0_c       = '0;
        nb_rsp0_c.id    = nb_trk_id_q[rsp0_nb_idx_c];
        nb_rsp0_c.fault = dc_cpu_rsp.fault;
        nb_rsp0_c.cause = dc_cpu_rsp.fault ? 64'd5 : 64'd0;
        nb_rsp0_c.tval  = dc_cpu_rsp.fault ? nb_trk_tval_q[rsp0_nb_idx_c] : 64'd0;
        if (!dc_cpu_rsp.fault) begin
          case (nb_trk_size_q[rsp0_nb_idx_c])
            2'd0:    nb_rsp0_c.data = nb_trk_signed_q[rsp0_nb_idx_c] ? {{56{sh0_v[7]}},  sh0_v[7:0]}  : {56'd0, sh0_v[7:0]};
            2'd1:    nb_rsp0_c.data = nb_trk_signed_q[rsp0_nb_idx_c] ? {{48{sh0_v[15]}}, sh0_v[15:0]} : {48'd0, sh0_v[15:0]};
            2'd2:    nb_rsp0_c.data = nb_trk_signed_q[rsp0_nb_idx_c] ? {{32{sh0_v[31]}}, sh0_v[31:0]} : {32'd0, sh0_v[31:0]};
            default: nb_rsp0_c.data = sh0_v;
          endcase
        end
        nb_rsp1_c       = '0;
        nb_rsp1_c.id    = nb_trk_id_q[rsp1_nb_idx_c];
        nb_rsp1_c.fault = dc_cpu_rsp2.fault;
        nb_rsp1_c.cause = dc_cpu_rsp2.fault ? 64'd5 : 64'd0;
        nb_rsp1_c.tval  = dc_cpu_rsp2.fault ? nb_trk_tval_q[rsp1_nb_idx_c] : 64'd0;
        if (!dc_cpu_rsp2.fault) begin
          case (nb_trk_size_q[rsp1_nb_idx_c])
            2'd0:    nb_rsp1_c.data = nb_trk_signed_q[rsp1_nb_idx_c] ? {{56{sh1_v[7]}},  sh1_v[7:0]}  : {56'd0, sh1_v[7:0]};
            2'd1:    nb_rsp1_c.data = nb_trk_signed_q[rsp1_nb_idx_c] ? {{48{sh1_v[15]}}, sh1_v[15:0]} : {48'd0, sh1_v[15:0]};
            2'd2:    nb_rsp1_c.data = nb_trk_signed_q[rsp1_nb_idx_c] ? {{32{sh1_v[31]}}, sh1_v[31:0]} : {32'd0, sh1_v[31:0]};
            default: nb_rsp1_c.data = sh1_v;
          endcase
        end
      end

      assign dc_cpu_rsp_ready  = dc_cpu_rsp_is_ep_c  ? ep_mem_rsp_ready
                               : dc_cpu_rsp_is_imc_c ? 1'b1
                               : dc_cpu_rsp_is_nb_c  ? ((nb_trk_killed_q[rsp0_nb_idx_c] || lq_flush)
                                                        ? 1'b1
                                                        : ((slot0_is_nb0_c && lq_rsp_ready) ||
                                                           (slot1_is_nb0_c && lq_rsp2_ready)))
                               : 1'b1;
      assign dc_cpu_rsp2_ready = dc_cpu_rsp2_is_ep_c  ? (ep_mem_rsp_ready && !dc_cpu_rsp_is_ep_c)
                               : dc_cpu_rsp2_is_imc_c ? 1'b1
                               : dc_cpu_rsp2_is_nb_c  ? ((nb_trk_killed_q[rsp1_nb_idx_c] || lq_flush)
                                                         ? 1'b1
                                                         : ((slot1_is_nb1_c && lq_rsp2_ready) ||
                                                            (slot0_is_nb1_c && lq_rsp_ready)))
                               : 1'b1;

      assign nb_rsp0_accept_c = dc_cpu_rsp_is_nb_c  && dc_cpu_rsp_ready;
      assign nb_rsp1_accept_c = dc_cpu_rsp2_is_nb_c && dc_cpu_rsp2_ready;

      // Dedicated unreset clock-only block for bulk 64-bit tval & 58-bit PA line arrays (Slang clean)
      always_ff @(posedge clk) begin : g_nb_trk_tval_unreset
        if (nb_ld0_accept_c) begin
          nb_trk_tval_q[nb_trk_free0_idx] <= lq_tx_tval;
          nb_trk_line_q[nb_trk_free0_idx] <= uc_l0_pa_c[63:6];
        end
        if (nb_ld1_accept_c) begin
          nb_trk_tval_q[nb_ld1_slot_c] <= lq_req2_va_c;
          nb_trk_line_q[nb_ld1_slot_c] <= uc_l0_pa2_c[63:6];
        end
      end

      // Resettable NB tracker control/metadata
      always_ff @(posedge clk) begin
        if (rst) begin
          for (int unsigned k = 0; k < CORE_NB_LD_N; k++) begin
            nb_trk_valid_q[k]    <= 1'b0;
            nb_trk_killed_q[k]   <= 1'b0;
            nb_trk_l0_stale_q[k] <= 1'b0;
            nb_trk_id_q[k]       <= '0;
            nb_trk_off_q[k]      <= 3'd0;
            nb_trk_size_q[k]     <= 2'd0;
            nb_trk_signed_q[k]   <= 1'b0;
          end
        end else begin
          logic        nb_st_ep_fire_v, nb_st_ep_all_v, nb_st_vec_fire_v, nb_st_vec_all_v, nb_st_global_v;
          nb_st_ep_fire_v  = ep_mem_req_valid && ep_mem_req_ready &&
                             (ep_mem_req.we || ep_mem_req.amo || ep_mem_req.size[2]);
          nb_st_ep_all_v   = ep_mem_req.size[2] ||
                             (({1'b0, ep_mem_req.addr[5:0]} + (7'd1 << ep_mem_req.size[1:0])) > 7'd64);
          nb_st_vec_fire_v = vec_mem_req_valid && vec_mem_req_ready && vec_mem_req_we;
          nb_st_vec_all_v  = (vec_mem_req_addr[5:0] > 6'd56);
          nb_st_global_v   = ext_write_valid || w22_dmem_wr_inv_c || loc_snoop_all_i ||
                             dcache_inv_valid || dcache_flush;
          // Registered kill on full flush / partial flush + Tile-L0 stale-line poison on concurrent store/snoop
          for (int unsigned k = 0; k < CORE_NB_LD_N; k++) begin
            if (nb_trk_valid_q[k]) begin
              if (lq_flush ||
                  (br_rec_fire_c &&
                   CoreRobIsYounger(nb_trk_id_q[k].rob_index, rob_head_index[0], br_rec_keep_cnt_c))) begin
                nb_trk_killed_q[k] <= 1'b1;
              end
              if (nb_st_global_v ||
                  (nb_st_ep_fire_v && (nb_st_ep_all_v || (ep_mem_req.addr[63:6] == nb_trk_line_q[k]))) ||
                  (wcb_dc_beat_fire_c && (wcb_drain_beat_pa_c[63:6] == nb_trk_line_q[k])) ||
                  (nb_st_vec_fire_v && (nb_st_vec_all_v || (vec_mem_req_addr[63:6] == nb_trk_line_q[k])))) begin
                nb_trk_l0_stale_q[k] <= 1'b1;
              end
            end
          end
          // Free slots strictly on response completion (never early on kill!)
          if (nb_rsp0_accept_c) begin
            nb_trk_valid_q[rsp0_nb_idx_c]    <= 1'b0;
            nb_trk_killed_q[rsp0_nb_idx_c]   <= 1'b0;
            nb_trk_l0_stale_q[rsp0_nb_idx_c] <= 1'b0;
          end
          if (nb_rsp1_accept_c) begin
            nb_trk_valid_q[rsp1_nb_idx_c]    <= 1'b0;
            nb_trk_killed_q[rsp1_nb_idx_c]   <= 1'b0;
            nb_trk_l0_stale_q[rsp1_nb_idx_c] <= 1'b0;
          end
          // Allocate on acceptance (poison immediately if concurrent store/snoop targets same line)
          if (nb_ld0_accept_c) begin
            nb_trk_valid_q[nb_trk_free0_idx]    <= 1'b1;
            nb_trk_killed_q[nb_trk_free0_idx]   <= 1'b0;
            nb_trk_l0_stale_q[nb_trk_free0_idx] <= nb_st_global_v ||
                (nb_st_ep_fire_v && (nb_st_ep_all_v || (ep_mem_req.addr[63:6] == uc_l0_pa_c[63:6]))) ||
                (wcb_dc_beat_fire_c && (wcb_drain_beat_pa_c[63:6] == uc_l0_pa_c[63:6])) ||
                (nb_st_vec_fire_v && (nb_st_vec_all_v || (vec_mem_req_addr[63:6] == uc_l0_pa_c[63:6])));
            nb_trk_id_q[nb_trk_free0_idx]       <= lq_tx_req.id;
            nb_trk_off_q[nb_trk_free0_idx]      <= uc_l0_pa_c[2:0];
            nb_trk_size_q[nb_trk_free0_idx]     <= lq_tx_req.size[1:0];
            nb_trk_signed_q[nb_trk_free0_idx]   <= lq_tx_req.signed_;
          end
          if (nb_ld1_accept_c) begin
            nb_trk_valid_q[nb_ld1_slot_c]    <= 1'b1;
            nb_trk_killed_q[nb_ld1_slot_c]   <= 1'b0;
            nb_trk_l0_stale_q[nb_ld1_slot_c] <= nb_st_global_v ||
                (nb_st_ep_fire_v && (nb_st_ep_all_v || (ep_mem_req.addr[63:6] == uc_l0_pa2_c[63:6]))) ||
                (wcb_dc_beat_fire_c && (wcb_drain_beat_pa_c[63:6] == uc_l0_pa2_c[63:6])) ||
                (nb_st_vec_fire_v && (nb_st_vec_all_v || (vec_mem_req_addr[63:6] == uc_l0_pa2_c[63:6])));
            nb_trk_id_q[nb_ld1_slot_c]       <= lq_req2.id;
            nb_trk_off_q[nb_ld1_slot_c]      <= uc_l0_pa2_c[2:0];
            nb_trk_size_q[nb_ld1_slot_c]     <= lq_req2.size[1:0];
            nb_trk_signed_q[nb_ld1_slot_c]   <= lq_req2.signed_;
          end
        end
      end
    end else begin : g_no_nb_ld_trk
      assign nb_ld_any_valid_c       = 1'b0;
      assign nb_ld0_elig_c           = 1'b0;
      assign nb_ld1_elig_c           = 1'b0;
      assign nb_ld0_accept_c         = 1'b0;
      assign nb_ld1_accept_c         = 1'b0;
      assign nb_ld0_want_p0_w        = 1'b0;
      assign nb_ld0_want_p1_w        = 1'b0;
      assign nb_ld1_want_p1_w        = 1'b0;
      assign dc_cpu_req2_valid       = 1'b0;
      assign dc_cpu_req2             = '0;
      assign dc_cpu_req2_id_c        = '0;
      assign dc_cpu_req2_hit_only_c  = 1'b0;
      assign l8_prev_req_ready_c     = 1'b0;
      assign l8_dc_rsp_valid_c       = 1'b0;
      assign l8_dc_rsp_line_valid_c  = 1'b0;
      assign dc_cpu_rsp2_ready       = 1'b1;
      assign dc_cpu_rsp_is_imc_c     = uc_dc_imc_inflight_q && dc_cpu_rsp_valid;
      assign dc_cpu_rsp2_is_imc_c    = 1'b0;
      assign dc_cpu_rsp_is_vec_c     = 1'b0;
      assign dc_cpu_rsp2_is_vec_c    = 1'b0;
      assign dc_cpu_rsp_is_pf_c      = 1'b0;
      assign dc_cpu_rsp2_is_pf_c     = 1'b0;
      assign dc_cpu_rsp_is_wcb_c     = 1'b0;
      assign dc_cpu_rsp2_is_wcb_c    = 1'b0;
      assign wcb_drain_beat_ready_c  = 1'b0;
      assign wcb_dc_beat_fire_c      = 1'b0;
      assign wcb_dc_rsp_valid_c      = 1'b0;
      assign wcb_pf_want_p1_c        = 1'b0;
      assign vec_mem_dc_elig_c       = 1'b0;
      assign vec_mem_dc_want_p0_c    = 1'b0;
      assign vec_dc_rsp_valid_c      = 1'b0;
      assign vec_dc_rsp_rdata_c      = 64'd0;
      assign vec_dc_rsp_fault_c      = 1'b0;
      assign l1d_pf_inflight_c       = 1'b0;
      assign dc_cpu_rsp_nb_killed_c  = 1'b0;
      assign dc_cpu_rsp2_nb_killed_c = 1'b0;
      assign dc_cpu_rsp_l0_stale_c   = 1'b0;
      assign dc_cpu_rsp2_l0_stale_c  = 1'b0;
      assign nb_rsp0_live_c          = 1'b0;
      assign nb_rsp1_live_c          = 1'b0;
      assign nb_rsp0_c               = '0;
      assign nb_rsp1_c               = '0;

      assign uc_imc_dc_req_valid_c = cache_en_i && uc_imc_bus_req_valid && !uc_dc_imc_inflight_q &&
                                     !ep_mem_req_valid && !ep_busy && !sq_drain_valid &&
                                     !sq_inflight && !lq_tx_valid && !dcache_inv_valid && !dcache_flush;
      assign uc_imc_dc_req_ready_c = !uc_dc_imc_inflight_q && !ep_mem_req_valid && !ep_busy &&
                                     !sq_drain_valid && !sq_inflight && !lq_tx_valid &&
                                     !dcache_inv_valid && !dcache_flush && dc_cpu_req_ready;
      assign uc_imc_bus_req_ready  = cache_en_i ? uc_imc_dc_req_ready_c : uc_imc_dmem_req_ready_c;

      assign dc_cpu_req_valid  = uc_dc_imc_inflight_q ? 1'b0
                               : (ep_mem_req_valid ? 1'b1 : uc_imc_dc_req_valid_c);
      assign dc_cpu_req        = (!uc_dc_imc_inflight_q && ep_mem_req_valid) ? ep_mem_req : uc_imc_bus_req;
      assign dc_cpu_req_pbmt_c  = (!uc_dc_imc_inflight_q && ep_mem_req_valid) ? ep_pbmt_q : 2'd0;
      assign dc_cpu_req2_pbmt_c = 2'd0;
      assign dc_cpu_req_id_c   = (!uc_dc_imc_inflight_q && ep_mem_req_valid) ? ep_mem_req_id : {CORE_DC_ID_W{1'b0}};
      assign ep_mem_req_ready  = !uc_dc_imc_inflight_q && dc_cpu_req_ready;
      assign ep_mem_rsp_valid  = dc_cpu_rsp_valid && !uc_dc_imc_inflight_q;
      assign ep_mem_rsp        = dc_cpu_rsp;
      assign ep_mem_rsp_id     = dc_cpu_rsp_id;
      assign dc_cpu_rsp_ready  = uc_dc_imc_inflight_q ? 1'b1 : ep_mem_rsp_ready;
      assign uc_imc_dc_rsp_valid_c = uc_dc_imc_inflight_q && dc_cpu_rsp_valid;
      assign uc_imc_dc_rsp_rdata_c = dc_cpu_rsp.rdata;
      assign uc_imc_dc_rsp_fault_c = dc_cpu_rsp.fault;
    end
  endgenerate

  // Start cache maintenance when the serialized atomic is taken, before the
  // endpoint can present its memory beat. The cache writes back dirty data and
  // invalidates the line before accepting the bypass. Deriving this pulse from
  // cache acceptance would both form a ready/invalidate loop and maintain too late.
  assign dcache_inv_amo_c = ser_take_c && ser_is_amo_c &&
                            mosaic_cfg_pkg::mosaic_pa_cacheable(ser_addr_c);
  assign dcache_inv_valid = dcache_inv_amo_c || cvm_dc_inv_valid_w;
  assign dcache_inv_addr  = dcache_inv_amo_c ? ser_addr_c : cvm_dc_inv_addr_w;

  always_ff @(posedge clk) begin
    if (rst) begin
      uc_dc_imc_inflight_q <= 1'b0;
      vec_dc_inflight_q    <= 1'b0;
    end else begin
      if (uc_imc_dc_req_valid_c && uc_imc_dc_req_ready_c) begin
        uc_dc_imc_inflight_q <= 1'b1;
      end else if (uc_imc_dc_rsp_valid_c) begin
        uc_dc_imc_inflight_q <= 1'b0;
      end
      if (vec_mem_dc_want_p0_c && dc_cpu_req_ready) begin
        vec_dc_inflight_q <= 1'b1;
      end else if (vec_dc_rsp_valid_c) begin
        vec_dc_inflight_q <= 1'b0;
      end
    end
  end

  // ===========================================================================
  // The load translation stage
  // ===========================================================================
  // In Bare it is transparent (`lq_bypass_c`), so a machine with no paging sees
  // exactly the wire it had. With paging it latches the offered load, walks, and
  // then either presents the physical request or returns the fault.
  assign lq_hold_pflush_c = br_rec_fire_c && (lq_stg_state_q != LS_EMPTY) &&
                            CoreRobIsYounger(lq_hold_q.id.rob_index, rob_head_index[0], br_rec_keep_cnt_c);
  logic [CORE_XLEN-1:0] lq_req_addr_c;
  assign lq_req_addr_c = lq_req.base + lq_req.imm;
  assign lasr_ld_misalign_c = amo_atomic_valid &&
                              mosaic_uop_pkg::uop_id_eq(lq_req.id, amo_atomic_id) &&
                              !amo_held_is_amo && !amo_held_is_sc && !amo_hit_lr &&
                              (((lq_req.size == mosaic_pkg::SZ_HALF) && lq_req_addr_c[0]) ||
                               ((lq_req.size == mosaic_pkg::SZ_WORD) && (|lq_req_addr_c[1:0])) ||
                               ((lq_req.size == mosaic_pkg::SZ_DBL)  && (|lq_req_addr_c[2:0])));
  assign lq_req2_va_c = lq_req2.base + lq_req2.imm;


  // P2-2: Same-cycle flush predicate gates sequential invalidation; pure-FF superset (via sys_head)
  // gates combinational udtlb lookup with zero 1-cycle PMP/TLB window and zero combinational loops.
  assign udtlb_flush_c = !xlate_active_c || pg16k_eff_c || tlb_sfence_valid || tlb_satp_write ||
                         csr_pmp_or_sec_we_c || csr_v || data_v_xl ||
                         (csr_hptw_guest_fmt != 2'b00) || (csr_hptw_cfg[2:0] != 3'd0) ||
                         (csr_hptw_cfg[9:8] != 2'b00) ||
                         (eff_priv_c != udtlb_priv_q) ||
                         ({o_csr_mstatus[19:18], h_pbmte_s, pg16k_eff_c} != udtlb_ctx_q) ||
                         (csr_satp[59:44] != udtlb_asid_q);
  assign udtlb_lookup_blk_c = !xlate_active_c || pg16k_eff_c || sys_head || tlb_satp_write ||
                              csr_v || data_v_xl ||
                              (csr_hptw_guest_fmt != 2'b00) || (csr_hptw_cfg[2:0] != 3'd0) ||
                              (csr_hptw_cfg[9:8] != 2'b00) ||
                              (eff_priv_c != udtlb_priv_q) ||
                              ({o_csr_mstatus[19:18], h_pbmte_s, pg16k_eff_c} != udtlb_ctx_q) ||
                              (csr_satp[59:44] != udtlb_asid_q);

  // 8-Entry 0-Cycle Sv39/Sv48/Sv57 Micro-DTLB combinational lookup (Ld0, Ld1, St0)
  always_comb begin : comb_udtlb_lookup
    logic [51:0] ld0_vp_v, ld1_vp_v, st0_vp_v;
    ld0_vp_v        = lq_req_addr_c[63:12];
    ld1_vp_v        = lq_req2_va_c[63:12];
    st0_vp_v        = st_chk_va0_c[63:12];
    udtlb_ld0_hit_c = 1'b0;
    udtlb_ld0_ppn_c = 44'd0;
    udtlb_ld0_pmp_c = 4'd0;
    udtlb_ld0_cache_c  = 1'b0;
    udtlb_ld1_hit_c    = 1'b0;
    udtlb_ld1_ppn_c    = 44'd0;
    udtlb_ld1_pmp_hi_c = 2'd0;
    udtlb_ld1_cache_c  = 1'b0;
    udtlb_st0_hit_c    = 1'b0;
    udtlb_st0_ppn_c    = 44'd0;
    udtlb_st0_pmp_c    = 4'd0;
    if (!udtlb_lookup_blk_c) begin
      for (int unsigned di = 0; di < 8; di++) begin
        if (udtlb_v_q[di] && udtlb_r_q[di] && (udtlb_vpn_q[di] == ld0_vp_v)) begin
          udtlb_ld0_hit_c   = 1'b1;
          udtlb_ld0_ppn_c   = udtlb_ppn_q[di];
          udtlb_ld0_pmp_c   = udtlb_pmp_q[di];
          udtlb_ld0_cache_c = udtlb_cache_q[di];
        end
        if (udtlb_v_q[di] && udtlb_r_q[di] && (udtlb_vpn_q[di] == ld1_vp_v)) begin
          udtlb_ld1_hit_c    = 1'b1;
          udtlb_ld1_ppn_c    = udtlb_ppn_q[di];
          udtlb_ld1_pmp_hi_c = udtlb_pmp_q[di][3:2];
          udtlb_ld1_cache_c  = udtlb_cache_q[di];
        end
        if (udtlb_v_q[di] && udtlb_w_q[di] && (udtlb_vpn_q[di] == st0_vp_v)) begin
          udtlb_st0_hit_c = 1'b1;
          udtlb_st0_ppn_c = udtlb_ppn_q[di];
          udtlb_st0_pmp_c = udtlb_pmp_q[di];
        end
      end
    end
  end

  assign sv_fast_fwd0_ok_c = fe_fast_fetch_en_i && xlate_active_c && !pg16k_eff_c &&
                             !csr_v && !data_v_xl && !csr_v_xl && !pmp_smepmp_active_c &&
                             !h_guest_mem[lq_req.id.rob_index] &&
                             udtlb_ld0_hit_c && udtlb_ld0_cache_c &&
                             (!CORE_HAS_PMP || !pmp_table_active_c ||
                              (udtlb_ld0_pmp_c[3] && udtlb_ld0_pmp_c[2]));
  assign sv_fast_fwd1_ok_c = fe_fast_fetch_en_i && xlate_active_c && !pg16k_eff_c &&
                             !csr_v && !data_v_xl && !csr_v_xl && !pmp_smepmp_active_c &&
                             !h_guest_mem[lq_req2.id.rob_index] &&
                             udtlb_ld1_hit_c && udtlb_ld1_cache_c &&
                             (!CORE_HAS_PMP || !pmp_table_active_c ||
                              (udtlb_ld1_pmp_hi_c[1] && udtlb_ld1_pmp_hi_c[0]));

  assign lq_udtlb_hit_c = xlate_active_c && !pg16k_eff_c && !csr_v && !data_v_xl &&
                          !h_load_c && !lasr_ld_misalign_c && (lq_stg_state_q == LS_EMPTY) &&
                          lq_req_valid && !lq_req.we && !lq_req.is_amo && !lq_req.is_lr &&
                          !lq_req.is_sc && !lq_req.size[2] &&
                          !(amo_atomic_valid && mosaic_uop_pkg::uop_id_eq(lq_req.id, amo_atomic_id)) &&
                          !core_pmp_cross_base_page(lq_req_addr_c, (4'd1 << lq_req.size[1:0]), 1'b0) &&
                          udtlb_ld0_hit_c;
  assign lq_udtlb_ld1_ok_c = xlate_active_c && !pg16k_eff_c && !csr_v && !data_v_xl && !csr_v_xl &&
                             !h_guest_mem[lq_req2.id.rob_index] && !lq_req2.we && !lq_req2.size[2] &&
                             !core_pmp_cross_base_page(lq_req2_va_c, (4'd1 << lq_req2.size[1:0]), 1'b0) &&
                             udtlb_ld1_hit_c &&
                             (!CORE_HAS_PMP || !pmp_table_active_c ||
                              (udtlb_ld1_pmp_hi_c[1] && udtlb_ld1_pmp_hi_c[0] && !pmp_smepmp_active_c));
  assign lq_bypass_c = (!xlate_active_c && !h_load_c && !lasr_ld_misalign_c && (lq_stg_state_q == LS_EMPTY)) ||
                       lq_udtlb_hit_c;

  assign lq_tx_valid = lq_bypass_c ? lq_req_valid
                     : ((lq_stg_state_q == LS_PRESENT) && !lq_hold_pflush_c);
  assign lq_tx_ready = uc_l0_fast_fire_c || wcb_fwd0_fire_c || nb_ld0_accept_c ||
                       (ep_req_ready && !sq_drain_sel_c && !nb_ld0_elig_c && !lq_st_aq_block_c &&
                        !wcb_ld0_block_c && !wcb_st_strict_wait_c);

  always_comb begin
    if (lq_udtlb_hit_c) begin
      lq_tx_req      = lq_req;
      lq_tx_req.base = {8'd0, udtlb_ld0_ppn_c, lq_req_addr_c[11:0]};
      lq_tx_req.imm  = {CORE_XLEN{1'b0}};
      lq_tx_tval     = lq_req_addr_c;
    end else if (lq_bypass_c) begin
      lq_tx_req  = lq_req;
      lq_tx_tval = lq_req_addr_c;
    end else begin
      lq_tx_req           = lq_hold_q;
      lq_tx_req.base      = lq_hold_pa_q;
      lq_tx_req.imm       = {CORE_XLEN{1'b0}};
      lq_tx_tval          = lq_hold_tval_q;
    end
  end

  // The walker request the stage drives. The class is the access's own: an SC
  // and an AMO (including Zabha/Zacas) are store-class (store page fault), while
  // an LR or Zalasr load-acquire is load-class (load page fault).
  logic lq_is_store_c;
  assign lq_is_store_c = lq_hold_q.we | lq_hold_q.is_amo | lq_hold_q.is_sc |
                         (amo_atomic_valid &&
                          mosaic_uop_pkg::uop_id_eq(lq_hold_q.id, amo_atomic_id) &&
                          (amo_held_is_amo || amo_held_is_sc));

  // Wave 23 (P0-2B): Live Zicfiss PTE shadow-stack (R=0, W=1, X=0) attribute enforcement
  // for BOTH shadow-stack ops (must hit SS page) and ordinary stores/AMOs/vector stores (must NOT write SS page).
  assign cfi_mem_access_valid_c    = ptw_xl_rsp_valid && ptw_xl_rsp_ready &&
                                     !ptw_xl_fault && !tlb_unused_bare;
  assign cfi_mem_access_is_ss_op_c = (ptw_owner_q == 2'd3);
  assign cfi_mem_access_is_store_c = (ptw_owner_q == 2'd1) ||
                                     ((ptw_owner_q == 2'd0) && lq_is_store_c) ||
                                     ((ptw_owner_q == 2'd2) && vec_mem_req_we) ||
                                     ((ptw_owner_q == 2'd3) && cfi_xl_req_kind_w_c);
  assign cfi_ord_store_ss_fault_c  = cfi_mem_access_valid_c && !cfi_mem_access_is_ss_op_c &&
                                     cfi_mem_access_is_store_c && cfi_exc_valid_w &&
                                     (cfi_exc_cause_w == 6'd15);
  assign lq_xl_va_c      = (lq_stg_state_q == LS_XL_HI)
                         ? core_next_base_page(lq_hold_tval_q, pg16k_pmp_eff_c)
                         : (lq_hold_q.base + lq_hold_q.imm);
  assign lq_xl_req_valid = ((lq_stg_state_q == LS_XL) || (lq_stg_state_q == LS_XL_HI)) &&
                           !lq_xl_wait_q && !st_req_valid;

  // The load queue's ready is the stage's, not the endpoint's: the queue is told
  // "taken" when the stage accepts it, and the stage owns it until its response.
  assign lq_req_ready = lq_bypass_c ? lq_tx_ready
                      : (lq_stg_state_q == LS_EMPTY);

  // The fault response the stage hands to the load queue. It is offered only
  // when the endpoint is not delivering a load-queue response in the same cycle,
  // so the queue never sees two in one cycle.
  assign lq_xl_fault_valid = (lq_stg_state_q == LS_FAULT) &&
                             !(ep_rsp_valid && !ep_owner_q);
  always_comb begin
    lq_xl_fault_rsp.id    = lq_hold_q.id;
    lq_xl_fault_rsp.fault = 1'b1;
    lq_xl_fault_rsp.cause = {59'd0, lq_xl_cause_q};
    lq_xl_fault_rsp.tval  = (lq_xl_cause_q == 2 || lq_xl_cause_q == 22)
                           ? 64'd0 : lq_hold_tval_q;
    lq_xl_fault_rsp.data  = {CORE_XLEN{1'b0}};
  end

  // ------------------------------------------------------------- the PTW arbiter
  // Store > Load > Vector LSU > Zicfiss CFI (`2'd1`=Store, `2'd0`=Load, `2'd2`=VecLSU, `2'd3`=CFI).
  assign ptw_sel_st_c       = st_req_valid;
  assign ptw_sel_lq_c       = !st_req_valid && lq_xl_req_valid;
  assign ptw_sel_vec_c      = !st_req_valid && !lq_xl_req_valid && vec_xl_req_valid_c;
  assign ptw_xl_ss_op_c     = !ptw_sel_st_c && !ptw_sel_lq_c && !ptw_sel_vec_c && cfi_xl_req_valid_c;
  assign ptw_xl_req_valid   = !ptw_busy_q && (st_req_valid || lq_xl_req_valid ||
                                              vec_xl_req_valid_c || cfi_xl_req_valid_c);
  assign ptw_xl_va          = ptw_sel_st_c ? st_req_va
                            : (ptw_sel_lq_c ? lq_xl_va_c
                            : (ptw_sel_vec_c ? vec_xl_va_c : cfi_xl_req_va_c));
  assign ptw_xl_kind        = ptw_sel_st_c ? 2'd1
                            : (ptw_sel_lq_c ? (lq_is_store_c ? 2'd1 : 2'd0)
                            : (ptw_sel_vec_c ? vec_xl_kind_c
                                             : (cfi_xl_req_kind_w_c ? 2'd1 : 2'd0)));
  assign ptw_xl_perm_kind_c = ptw_sel_st_c ? 2'd1
                            : (ptw_sel_lq_c ? (lq_exec_q ? 2'd2 : ptw_xl_kind) : ptw_xl_kind);
  assign ptw_xl_priv        = ptw_sel_st_c ? (h_store_c ? h_guest_priv : eff_priv_c)
                            : (ptw_sel_lq_c ? lq_priv_q : eff_priv_c);
  assign ptw_xl_mode        = (ptw_sel_st_c || !ptw_sel_lq_c) ? csr_satp[63:60] : lq_mode_q;
  assign ptw_xl_ppn         = (ptw_sel_st_c || !ptw_sel_lq_c) ? csr_satp[43:0]  : lq_ppn_q;
  assign ptw_xl_v           = ptw_sel_st_c ? (h_store_c || data_v_xl)
                            : (ptw_sel_lq_c ? lq_v_q : data_v_xl);
  assign ptw_xl_vs_mode     = ptw_sel_st_c
                            ? ((h_store_c && !h_guest_vs_active) ? 4'd0 : csr_vsatp[63:60])
                            : (ptw_sel_lq_c ? lq_vs_mode_q : csr_vsatp[63:60]);
  assign ptw_xl_vs_ppn      = (ptw_sel_st_c || !ptw_sel_lq_c) ? csr_vsatp[43:0]  : lq_vs_ppn_q;
  assign ptw_xl_hg_mode     = (ptw_sel_st_c || !ptw_sel_lq_c) ? csr_hgatp[63:60] : lq_hg_mode_q;
  assign ptw_xl_hg_ppn      = (ptw_sel_st_c || !ptw_sel_lq_c) ? csr_hgatp[43:0]  : lq_hg_ppn_q;
  assign ptw_xl_vs_sum      = ptw_sel_st_c ? (h_store_c ? h_guest_vs_sum : csr_vsstatus[18])
                            : (ptw_sel_lq_c ? lq_vs_sum_q : csr_vsstatus[18]);
  assign ptw_xl_vs_mxr      = ptw_sel_st_c ? (h_store_c ? h_guest_vs_mxr : csr_vsstatus[19])
                            : (ptw_sel_lq_c ? lq_vs_mxr_q : csr_vsstatus[19]);
  assign ptw_xl_sum         = ptw_sel_st_c ? (h_store_c ? h_guest_sum : o_csr_mstatus[18])
                            : (ptw_sel_lq_c ? lq_sum_q : o_csr_mstatus[18]);
  assign ptw_xl_mxr         = ptw_sel_lq_c ? lq_mxr_q : o_csr_mstatus[19];
  assign ptw_xl_pbmte_c     = ptw_sel_lq_c ? lq_pbmte_q    : h_pbmte_s;
  assign ptw_xl_vs_pbmte_c  = ptw_sel_lq_c ? lq_vs_pbmte_q : h_pbmte_vs;
  assign ptw_xl_rsp_ready   = !(CORE_HAS_PMP && fe_lbuf_pmp_any_en_c &&
                                ptw_xl_rsp_valid && tlb_unused_attr[2]);
  assign itlb_xl_rsp_ready  = !(CORE_HAS_PMP && fe_lbuf_pmp_any_en_c &&
                                itlb_xl_rsp_valid && itlb_unused_attr[2]);
  assign ptw_take_c            = ptw_xl_req_valid && ptw_xl_req_ready;
  assign lq_xl_req_accepted    = ptw_take_c && ptw_sel_lq_c;
  assign vec_xl_req_accepted_c = ptw_take_c && ptw_sel_vec_c;
  assign ptw_xl_cancel         = ptw_busy_q &&
                                 (((ptw_owner_q == 2'd0) && (lq_flush || lq_hold_pflush_c)) ||
                                  (((ptw_owner_q == 2'd2) || (ptw_owner_q == 2'd3)) && redirect_valid));

  // Store-fault classification shared by the head-store physical check below
  // and the early dispatch-time store check in section 14.

  function automatic logic [1:0] store_fault_kind(input logic [CORE_XLEN-1:0] addr,
                                                  input logic [2:0] size);
    logic [CORE_XLEN-1:0] bytes;
    logic covered;
    logic writable;
    logic in_region;
    begin
      bytes    = (CORE_XLEN'(1) << size);
      covered  = 1'b0;
      writable = 1'b0;
      in_region = 1'b0;
      // "the access lies inside this region, whole": the subtraction is the
      // containment test and it cannot be fooled by an address below the base,
      // because the wrapped difference is then far larger than any size.
      // boot_rom: readable and executable, not writable.
      if ((addr - mosaic_cfg_pkg::MOSAIC_BOOT_ROM_BASE) <
          mosaic_cfg_pkg::MOSAIC_BOOT_ROM_SIZE) begin
        covered   = 1'b1;
        writable  = 1'b0;
        in_region = (((addr - mosaic_cfg_pkg::MOSAIC_BOOT_ROM_BASE) + bytes) <=
                     mosaic_cfg_pkg::MOSAIC_BOOT_ROM_SIZE);
      end
      if ((addr - mosaic_cfg_pkg::MOSAIC_UART_BASE) <
          mosaic_cfg_pkg::MOSAIC_UART_SIZE) begin
        covered   = 1'b1;
        writable  = 1'b1;
        in_region = (((addr - mosaic_cfg_pkg::MOSAIC_UART_BASE) + bytes) <=
                     mosaic_cfg_pkg::MOSAIC_UART_SIZE);
      end
      // The test-harness window is mapped and defines no writable register; the
      // frozen protocol's TOHOST and FROMHOST live in RAM.
      if ((addr - mosaic_cfg_pkg::MOSAIC_TEST_HARNESS_BASE) <
          mosaic_cfg_pkg::MOSAIC_TEST_HARNESS_SIZE) begin
        covered   = 1'b1;
        writable  = 1'b0;
        in_region = (((addr - mosaic_cfg_pkg::MOSAIC_TEST_HARNESS_BASE) + bytes) <=
                     mosaic_cfg_pkg::MOSAIC_TEST_HARNESS_SIZE);
      end
      if ((addr - mosaic_cfg_pkg::MOSAIC_CLINT_BASE) <
          mosaic_cfg_pkg::MOSAIC_CLINT_SIZE) begin
        covered   = 1'b1;
        writable  = 1'b1;
        in_region = (((addr - mosaic_cfg_pkg::MOSAIC_CLINT_BASE) + bytes) <=
                     mosaic_cfg_pkg::MOSAIC_CLINT_SIZE);
      end
      if (mosaic_cfg_pkg::mosaic_pa_is_ram(addr)) begin
        covered   = 1'b1;
        writable  = 1'b1;
        in_region = mosaic_cfg_pkg::mosaic_pa_is_ram(addr + bytes - CORE_XLEN'(1));
      end
`ifdef MOSAIC_CLUSTER_SOC_MMIO
      // Wave 21-D Cluster SoC MMIO regions (ACLINT 64K, PLIC 64M,
      // UART16550/VirtIO/APLIC/Cluster-CSR 192K, AIA IMSIC 32M).
      if ((addr - CORE_XLEN'(64'h0000_0000_0200_0000)) < CORE_XLEN'(64'h0000_0000_0001_0000)) begin
        covered   = 1'b1;
        writable  = 1'b1;
        in_region = (((addr - CORE_XLEN'(64'h0000_0000_0200_0000)) + bytes) <=
                     CORE_XLEN'(64'h0000_0000_0001_0000));
      end
      if ((addr - CORE_XLEN'(64'h0000_0000_0C00_0000)) < CORE_XLEN'(64'h0000_0000_0400_0000)) begin
        covered   = 1'b1;
        writable  = 1'b1;
        in_region = (((addr - CORE_XLEN'(64'h0000_0000_0C00_0000)) + bytes) <=
                     CORE_XLEN'(64'h0000_0000_0400_0000));
      end
      if ((addr - CORE_XLEN'(64'h0000_0000_1000_0000)) < CORE_XLEN'(64'h0000_0000_0003_0000)) begin
        covered   = 1'b1;
        writable  = 1'b1;
        in_region = (((addr - CORE_XLEN'(64'h0000_0000_1000_0000)) + bytes) <=
                     CORE_XLEN'(64'h0000_0000_0003_0000));
      end
      if ((addr - CORE_XLEN'(64'h0000_0000_2400_0000)) < CORE_XLEN'(64'h0000_0000_0200_0000)) begin
        covered   = 1'b1;
        writable  = 1'b1;
        in_region = (((addr - CORE_XLEN'(64'h0000_0000_2400_0000)) + bytes) <=
                     CORE_XLEN'(64'h0000_0000_0200_0000));
      end
`endif

      if ((addr & (bytes - CORE_XLEN'(1))) != {CORE_XLEN{1'b0}}) begin
        store_fault_kind = STORE_MISALIGN;
      end else if (!covered || !in_region || !writable) begin
        store_fault_kind = STORE_ACCESS;
      end else begin
        store_fault_kind = STORE_OK;
      end
    end
  endfunction

  // A PBMT override can make cacheable physical RAM a device window. Trap
  // before the LSU can turn a misaligned access into aligned 8-byte beats.
  // Size encodings 4..7 denote cache-block operations, not scalar accesses.
  function automatic logic pbmt_misaligned(input logic [1:0] pbmt,
                                           input logic [2:0] size,
                                           input logic [2:0] low);
    return (pbmt != 2'd0) && (((size == 3'd1) && low[0]) ||
                              ((size == 3'd2) && (|low[1:0])) ||
                              ((size == 3'd3) && (|low)));
  endfunction

  // ------------------------------------------------------ the store translation
  // W4 v3.1 Phase 4B (R2-P0-1 + R2-P0-2): Unified 4-wide multi-store preflight &
  // 2-page Zicclsm cross-page store translation/PMP verification!
  assign st_r0_match_lo_c = st_r0_valid_q && !st_r0_hi_q && st_chk_en_c &&
                            (st_r0_idx_q == rh_idx_v[st_chk_lane_c]) &&
                            (st_r0_gen_q == rh_gen_v[st_chk_lane_c]);
  assign st_r0_match_hi_c = st_r0_valid_q && st_r0_hi_q && st_xpg_match_c &&
                            (st_r0_idx_q == rh_idx_v[st_chk_lane_c]) &&
                            (st_r0_gen_q == rh_gen_v[st_chk_lane_c]);
  assign st_udtlb_hit_c   = xlate_active_c && !pg16k_eff_c && !csr_v && !data_v_xl && !h_store_c &&
                            st_chk_en_c && ((st_chk_lane_c != 2'd0) || (store_env_verdict_c == 0)) &&
                            !st_chk_size_c[2] && !st_chk_cross_c &&
                            udtlb_st0_hit_c;
  assign st_hit_cur_c     = st_xpg_match_c ? st_r0_match_hi_c : (st_r0_match_lo_c || st_udtlb_hit_c);

  assign st_xl_fault_lo_c = st_r0_match_lo_c && (st_r0_fault_q ||
                            pbmt_misaligned(st_r0_pbmt_q, st_chk_size_c, st_r0_pa_q[2:0]) ||
                            (st_chk_cross_c &&
                             (!mosaic_cfg_pkg::mosaic_pa_cacheable(st_r0_pa_q) ||
                              !mosaic_cfg_pkg::mosaic_pa_is_ram(st_r0_pa_q))));
  assign st_xl_fault_hi_c = st_r0_match_hi_c && (st_r0_fault_q ||
                            (st_r0_pbmt_q != 2'd0) ||
                            !mosaic_cfg_pkg::mosaic_pa_cacheable(st_r0_pa_q) ||
                            !mosaic_cfg_pkg::mosaic_pa_is_ram(st_r0_pa_q));
  assign st_xl_fault_cur_c = st_chk_en_c && st_chk_xl_en_c &&
                             ((st_chk_lane_c != 2'd0) || (store_env_verdict_c == 0)) &&
                             (st_xpg_match_c ? st_xl_fault_hi_c : st_xl_fault_lo_c);

  assign st_pa_cur_c = st_xpg_match_c
                     ? (st_r0_match_hi_c ? st_r0_pa_q : st_chk_va1_c)
                     : (st_r0_match_lo_c ? st_r0_pa_q
                        : (st_udtlb_hit_c ? {8'd0, udtlb_st0_ppn_c, st_chk_va0_c[11:0]}
                                          : st_chk_va0_c));
  assign st_pbmt_cur_c = st_xpg_match_c
                       ? (st_r0_match_hi_c ? st_r0_pbmt_q : 2'd0)
                       : (st_r0_match_lo_c ? st_r0_pbmt_q : 2'd0);
  assign st_pmp_bytes_cur_c = st_chk_cross_c
                            ? (st_xpg_match_c ? st_chk_hi_bytes_c : st_chk_lo_bytes_c)
                            : st_chk_bytes_c;
  assign st_want_cur_c = st_chk_en_c && st_chk_xl_en_c &&
                         ((st_chk_lane_c != 2'd0) || (store_env_verdict_c == 0)) &&
                         !st_hit_cur_c;
  assign st_req_hi_c   = st_xpg_match_c;
  assign st_req_valid  = st_want_cur_c;
  assign st_req_va     = st_req_hi_c ? st_chk_va1_c : st_chk_va0_c;
  assign st_req_idx    = rh_idx_v[st_chk_lane_c];
  assign st_req_gen    = rh_gen_v[st_chk_lane_c];

  // Lane-0 views (active during single-store check or Store 0 of multi-store preflight)
  assign st_lane0_active_c = !pair_st_drain_hit_c &&
                             (!pair_st_head0_c || (!pair_st_wait_alloc_c && (pair_st_chk_cnt_q == 3'd0)));
  assign st_hit0_eff_c     = st_lane0_active_c && st_hit_cur_c;
  assign st_fault0_c       = st_lane0_active_c && (st_xpg_match_c ? st_xl_fault_hi_c : st_xl_fault_lo_c);
  always_comb begin
    h_store_physical_fault_c = store_fault_kind(pmp_store_addr0_c, sq_pay0_size);
    if (h_store_physical_fault_c == STORE_MISALIGN &&
        mosaic_cfg_pkg::mosaic_pa_cacheable(pmp_store_addr0_c))
      h_store_physical_fault_c = STORE_OK;
  end
  assign st_cause0_c = store_env_verdict_c == 2 ? 5'd22
                       : store_env_verdict_c == 1 ? 5'd2
                       : st_fault0_c ? (st_r0_fault_q ? st_r0_cause_q : 5'd6)
                       : h_store_physical_fault_c == STORE_MISALIGN ? 5'd6 : 5'd7;
  assign st_pa0_c    = st_pa_cur_c;
  // The attribute of the transaction the core offers the endpoint: a store drain
  // takes the FIFO head's, a load the held translation's. Bare/M loads never
  // held a translation, so `lq_hold_pbmt_q` is 0 for them.
  assign lq_tx_pbmt_c = lq_bypass_c ? 2'd0 : lq_hold_pbmt_q;

  assign st_want0_c        = st_lane0_active_c && st_want_cur_c;
  assign st_lane0_blocks_c = st_want0_c || st0_pmp_wait_c;

  // The commit-boundary fault, and the PMP address the commit check must use:
  // the translated physical address when the store has one, its effective
  // address otherwise (Bare, where they are the same value).
  assign store0_xl_fault_c = rob_head_valid[0] && desc_is_store[0] && ret_req[0] &&
                             st_lane0_active_c &&
                             (store_env_verdict_c != 0 ||
                              (st_chk_en_c && st_xl_fault_cur_c) ||
                              (h_store_c && (!h_context_paged_c || st_r0_match_lo_c) && !st_chk_cross_c &&
                               h_store_physical_fault_c != STORE_OK));
  assign store0_xl_fault_now = store0_xl_fault_c && !trap_decision;
  assign pmp_store_addr0_c = (st_hit0_eff_c && desc_is_store[0]) ? st_pa0_c : sq_pay0_addr;

  // ------------------------------------------------- the drain address FIFO
  // Every retiring store pushes the address its drain must use: the translated
  // physical address when it has one, its effective address otherwise. Pushes
  // are in retire order and pops in drain order -- both are program order -- so a
  // pop always names the store that was pushed first. The recorded address is
  // what makes a `satp` write after the store retire irrelevant to it.
  // The push conditions are the store queue's *authorisations*, not the ROB
  // retirements: `commit_ok` is the queue saying it accepted the authorisation
  // for the entry at its watermark, and the queue's watermark advances by
  // one per accepted head authorisation. Pushing on anything else would let
  // the FIFO and the queue's authorisation watermark drift apart.
  always_comb begin
    logic [1:0] cnt_v;
    cnt_v = 2'd0;
    for (int lane = 0; lane < CORE_RET_N; lane++) begin
      if (sq_commit_ok[lane] && (cnt_v < 2'd2)) cnt_v = cnt_v + 2'd1;
    end
    st_push_cnt_c = CORE_MULTI_ST_RET ? cnt_v : {1'b0, sq_commit_ok[0]};
    st_push0_c    = (st_push_cnt_c >= 2'd1);
    st_push1_c    = CORE_MULTI_ST_RET && (st_push_cnt_c >= 2'd2);
  end
  assign st_pop_c   = sq_drain_valid && sq_drain_ready;
  assign sq_drain_tval_c = sq_drain_req.base + sq_drain_req.imm;
  assign sq_drain_pa_c = (st_fifo_cnt_q != {CORE_SQ_CNT_W{1'b0}})
                       ? st_fifo_pa[st_fifo_head_q]
                       : sq_drain_tval_c;
  assign sq_drain_aq_c = (st_fifo_cnt_q != {CORE_SQ_CNT_W{1'b0}})
                       ? st_fifo_aq_q[st_fifo_head_q] : 1'b0;
  assign sq_drain_rl_c = (st_fifo_cnt_q != {CORE_SQ_CNT_W{1'b0}})
                       ? st_fifo_rl_q[st_fifo_head_q] : 1'b0;
  assign sq_drain_ztso_c = (st_fifo_cnt_q != {CORE_SQ_CNT_W{1'b0}})
                         ? st_fifo_ztso_q[st_fifo_head_q] : 1'b0;
  assign sq_drain_pa_hi_v_c  = (st_fifo_cnt_q != {CORE_SQ_CNT_W{1'b0}})
                             ? st_fifo_pa_hi_v_q[st_fifo_head_q] : 1'b0;
  assign sq_drain_pa_hi_dw_c = (st_fifo_cnt_q != {CORE_SQ_CNT_W{1'b0}})
                             ? st_fifo_pa_hi_dw[st_fifo_head_q] : 61'd0;
  assign st_push0_aq_c = st_push0_c && rob_st_aq_q[sq_pay0_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]];
  assign st_push1_aq_c = st_push1_c && rob_st_aq_q[sq_pay1_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]];
  assign st_fifo_cnt_next_c = st_fifo_cnt_q
                            + CORE_SQ_CNT_W'(st_push_cnt_c)
                            - CORE_SQ_CNT_W'(st_pop_c);
  // Wave 13C-3 (Zalasr O(1)): O(1) retired-store-acquire presence check
  // (replaces O(CORE_SQ_N) scan of `st_fifo_aq_q`).
  assign st_fifo_has_aq_c = (sq_inflight && sq_inflight_aq_q) ||
                            (st_fifo_aq_cnt_q != {CORE_SQ_CNT_W{1'b0}});

  // Wave 13C-3 (Zalasr O(1)): maintain the compact in-order FIFO of unretired
  // `st_aq` ROB indices across retire, partial branch squash, and allocation.
  // `st_aq_idx_q[0]` is always the oldest unretired `sd.aqrl` in the ROB when
  // `st_aq_cnt_q != 0`; `st_aq_ovf_q` handles the theoretical >8-in-flight case
  // conservatively while keeping ROB-head loads (`dist == 0`) deadlock-free.
  always_comb begin : p_st_aq_fifo_next
    logic [ST_AQ_CNT_W-1:0] ret_aq_n;
    logic [ST_AQ_CNT_W-1:0] pop_n;
    logic [ST_AQ_CNT_W-1:0] cnt_v;
    logic [ST_AQ_CNT_W-1:0] kept_v;
    logic                   ovf_v;
    logic                   alloc_any_v;
    ret_aq_n    = {ST_AQ_CNT_W{1'b0}};
    pop_n       = {ST_AQ_CNT_W{1'b0}};
    cnt_v       = st_aq_cnt_q;
    kept_v      = {ST_AQ_CNT_W{1'b0}};
    ovf_v       = (rob_occupied == {CORE_OCC_W{1'b0}}) ? 1'b0 : st_aq_ovf_q;
    alloc_any_v = 1'b0;
    if (rob_occupied == {CORE_OCC_W{1'b0}}) begin
      cnt_v = {ST_AQ_CNT_W{1'b0}};
    end
    for (int unsigned lane = 0; lane < CORE_RET_N; lane++) begin
      if (rob_retire_ack[lane] && rob_st_aq_q[rob_head_index[lane]]) begin
        ret_aq_n = ret_aq_n + ST_AQ_CNT_W'(1);
      end
    end
    pop_n = (ret_aq_n < cnt_v) ? ret_aq_n : cnt_v;
    cnt_v = cnt_v - pop_n;
    for (int unsigned k = 0; k < ST_AQ_FIFO_N; k++) begin
      logic [ST_AQ_CNT_W:0] src_k;
      src_k = (ST_AQ_CNT_W + 1)'(k) + {1'b0, pop_n};
      st_aq_idx_next_c[k] = (src_k < (ST_AQ_CNT_W + 1)'(ST_AQ_FIFO_N))
                          ? st_aq_idx_q[src_k[ST_AQ_IDX_W-1:0]]
                          : {CORE_IDX_W{1'b0}};
    end
    if (br_rec_fire_c) begin
      for (int unsigned k = 0; k < ST_AQ_FIFO_N; k++) begin
        if ((ST_AQ_CNT_W'(k) < cnt_v) && !br_rec_younger_mask_c[st_aq_idx_next_c[k]]) begin
          kept_v = kept_v + ST_AQ_CNT_W'(1);
        end
      end
      if (kept_v < cnt_v) begin
        ovf_v = 1'b0;
      end
      cnt_v = kept_v;
    end else begin
      for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
        if (desc_wr_valid[a] && dbuf_ctl[a].valid && !dbuf_ctl[a].illegal &&
            (dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_STORE) && dbuf_ctl[a].amo_aq) begin
          alloc_any_v = 1'b1;
          if (!ovf_v && (cnt_v < ST_AQ_CNT_W'(ST_AQ_FIFO_N))) begin
            st_aq_idx_next_c[cnt_v[ST_AQ_IDX_W-1:0]] = desc_wr_index[a];
            cnt_v                                    = cnt_v + ST_AQ_CNT_W'(1);
          end else begin
            ovf_v = 1'b1;
          end
        end
      end
    end
    st_aq_cnt_next_c = cnt_v;
    st_aq_ovf_next_c = ovf_v;
    st_aq_fifo_upd_c = !rst && !rob_flush_pulse &&
                       ((pop_n != {ST_AQ_CNT_W{1'b0}}) || alloc_any_v || br_rec_fire_c);
  end

  // Wave 13C-3 (Zalasr O(1)): age-aware store-acquire barrier using a single
  // O(1) distance comparison against `st_aq_idx_q[0]` (replaces O(CORE_ROB_N)
  // scan across up to 512 ROB entries; 100% exact Scenario 6 behavior).
  always_comb begin : p_zalasr_st_aq_block
    logic [CORE_IDX_W-1:0] lq_dist_v, lq2_dist_v, oldest_dist_v;
    lq_st_aq_block_c  = st_fifo_has_aq_c;
    lq2_st_aq_block_c = st_fifo_has_aq_c;
    lq_dist_v         = lq_tx_req.id.rob_index - rob_head_index[0];
    lq2_dist_v        = lq_req2.id.rob_index   - rob_head_index[0];
    oldest_dist_v     = st_aq_idx_q[0]         - rob_head_index[0];
    if (st_aq_cnt_q != {ST_AQ_CNT_W{1'b0}}) begin
      if (oldest_dist_v < lq_dist_v)  lq_st_aq_block_c  = 1'b1;
      if (oldest_dist_v < lq2_dist_v) lq2_st_aq_block_c = 1'b1;
    end else if (st_aq_ovf_q) begin
      if (lq_dist_v  != {CORE_IDX_W{1'b0}}) lq_st_aq_block_c  = 1'b1;
      if (lq2_dist_v != {CORE_IDX_W{1'b0}}) lq2_st_aq_block_c = 1'b1;
    end
    if (ztso_en_c && ztso_track_full_eff_c) begin
      if (lq_dist_v != {CORE_IDX_W{1'b0}}) lq_st_aq_block_c = 1'b1;
      lq2_st_aq_block_c = 1'b1;
    end else if (ztso_en_c && ztso_track_almost_full_eff_c) begin
      lq2_st_aq_block_c = 1'b1;
    end
  end
  // Svpbmt: the same selection as the physical address and the tval -- a drain
  // carries its FIFO entry's attribute, a load its held translation's.
  assign ep_pbmt_c = sq_drain_sel_c ? st_fifo_pbmt[st_fifo_head_q] : lq_tx_pbmt_c;

  assign ep_tval_c = sq_drain_sel_c ? sq_drain_tval_c : lq_tx_tval;

  // --------------------------------------------------------------------------
  // The stage and store-translation state
  // --------------------------------------------------------------------------
  always_ff @(posedge clk) begin
    if (rst) begin
      lq_stg_state_q   <= LS_EMPTY;
      lq_xl_wait_q     <= 1'b0;
      ptw_busy_q       <= 1'b0;
      ptw_owner_q      <= 2'd0;
      st_r0_valid_q    <= 1'b0;
      lq_hold_pmp_q    <= 4'd0;
      st_r0_pmp_q      <= 4'd0;
      st_fifo_cnt_q    <= {CORE_SQ_CNT_W{1'b0}};
      st_fifo_aq_cnt_q <= {CORE_SQ_CNT_W{1'b0}};
      st_fifo_head_q   <= {ST_FIFO_PTR_W{1'b0}};
      st_fifo_tail_q   <= {ST_FIFO_PTR_W{1'b0}};
      st_aq_cnt_q      <= {ST_AQ_CNT_W{1'b0}};
      st_aq_ovf_q      <= 1'b0;
      st_fifo_ovf_ctr_q <= 32'd0;
      st_xl_alloc_ctr_q <= 32'd0;
      st_xl_pop_ctr_q   <= 32'd0;
      lq_hold_pbmt_q    <= 2'd0;
      st_r0_pbmt_q      <= 2'd0;
      lq_v_q            <= 1'b0;
      lq_vs_mode_q      <= 4'd0;
      lq_vs_ppn_q       <= 44'd0;
      lq_hg_mode_q      <= 4'd0;
      lq_hg_ppn_q       <= 44'd0;
      lq_vs_sum_q       <= 1'b0;
      lq_vs_mxr_q       <= 1'b0;
      lq_xl_htval_q     <= 64'd0;
      lq_xl_htinst_q <= 64'd0;
      lq_xl_htval_valid_q <= 1'b0;
      lq_xl_htval_idx_q <= {CORE_IDX_W{1'b0}};
      lq_xl_htval_gen_q <= {CORE_RGEN_W{1'b0}};
      st_r0_htval_q     <= 64'd0;
      st_r0_htinst_q <= 64'd0;
      st_r0_tval_q   <= 64'd0;
      st_req_va_q       <= 64'd0;
      st_req_vpn_q      <= 52'd0;
      st_req_v_q        <= 1'b0;
      st_req_hi_q       <= 1'b0;
      st_r0_hi_q        <= 1'b0;
      lq_hold_cross_q   <= 1'b0;
      lq_hold_pa_hi_q   <= 64'd0;
      lq_hold_pa_hi_v_q <= 1'b0;
      lq_req_vpn_q      <= 52'd0;
      st_xpg_p0_ok_q    <= 1'b0;
      st_xpg_ridx_q     <= {CORE_IDX_W{1'b0}};
      st_xpg_rgen_q     <= {CORE_RGEN_W{1'b0}};
      st_xpg_pa0_q      <= 64'd0;
      st_xpg_pbmt0_q    <= 2'd0;
      pair_st0_ok_q     <= 1'b0;
      pair_st_chk_cnt_q    <= 3'd0;
      pair_st_commit_rem_q <= 3'd0;
      pair_st_commit_pos_q <= 2'd0;
      pair_st_pa_hi_v_q    <= {PAIR_ST_MAX{1'b0}};
      for (int unsigned pi = 0; pi < PAIR_ST_MAX; pi++) begin
        pair_st_ridx_q[pi]  <= {CORE_IDX_W{1'b0}};
        pair_st_rgen_q[pi]  <= {CORE_RGEN_W{1'b0}};
        pair_st_pa_q[pi]    <= 64'd0;
        pair_st_pbmt_q[pi]  <= 2'd0;
        pair_st_pa_hi_q[pi] <= 64'd0;
      end
      udtlb_v_q         <= 8'd0;
      udtlb_r_q         <= 8'd0;
      udtlb_w_q         <= 8'd0;
      udtlb_cache_q     <= 8'd0;
      udtlb_repl_q      <= 3'd0;
      udtlb_priv_q      <= 2'd0;
      udtlb_ctx_q       <= 4'd0;
      udtlb_asid_q      <= 16'd0;
      for (int unsigned di = 0; di < 8; di++) begin
        udtlb_vpn_q[di] <= 52'd0;
        udtlb_ppn_q[di] <= 44'd0;
        udtlb_pmp_q[di] <= 4'd0;
      end
    end else begin
      // ------------------------------------------------------- walker ownership
      if (rob_flush_pulse) begin
        st_req_v_q <= 1'b0;
      end
      if (ptw_take_c) begin
        ptw_busy_q   <= 1'b1;
        ptw_owner_q  <= ptw_sel_st_c ? 2'd1
                      : (ptw_sel_lq_c ? 2'd0 : (ptw_sel_vec_c ? 2'd2 : 2'd3));
        st_req_idx_q <= st_req_idx;
        st_req_gen_q <= st_req_gen;
        if (ptw_sel_st_c) begin
          st_req_va_q  <= st_req_va;
          st_req_vpn_q <= st_req_va[63:12];
          st_req_v_q   <= h_store_c || data_v_xl;
          st_req_hi_q  <= st_req_hi_c;
        end else if (ptw_sel_lq_c) begin
          lq_req_vpn_q <= lq_xl_va_c[63:12];
        end
      end
      // 8-Entry Micro-DTLB Shadow maintenance (flushed on any context/TLB/PMP/mode change)
      udtlb_priv_q <= eff_priv_c;
      udtlb_ctx_q  <= {o_csr_mstatus[19:18], h_pbmte_s, pg16k_eff_c};
      udtlb_asid_q <= csr_satp[59:44];
      if (udtlb_flush_c) begin
        udtlb_v_q     <= 8'd0;
        udtlb_r_q     <= 8'd0;
        udtlb_w_q     <= 8'd0;
        udtlb_cache_q <= 8'd0;
        udtlb_repl_q  <= 3'd0;
      end else if (ptw_xl_rsp_valid && ptw_xl_rsp_ready &&
                   !ptw_xl_fault && !cfi_ord_store_ss_fault_c && !ptw_xl_guest &&
                   (ptw_xl_pbmt == 2'd0) &&
                   (!fe_lbuf_pmp_any_en_c || (dtlb_eff_pmp_c[3] && dtlb_eff_pmp_c[2] && !pmp_smepmp_active_c)) &&
                   (((ptw_owner_q == 2'd0) && !lq_is_store_c && !lq_exec_q && !lq_v_q) ||
                    ((ptw_owner_q == 2'd1) && !st_req_v_q))) begin
        logic        ud_hit_v, ud_free_v, ud_is_st_v;
        logic [2:0]  ud_slot_v;
        logic [51:0] ud_vpn_v;
        ud_is_st_v = (ptw_owner_q == 2'd1);
        ud_vpn_v   = ud_is_st_v ? st_req_vpn_q : lq_req_vpn_q;
        ud_hit_v   = 1'b0;
        ud_free_v  = 1'b0;
        ud_slot_v  = udtlb_repl_q;
        for (int unsigned di = 0; di < 8; di++) begin
          if (!ud_hit_v && udtlb_v_q[di] && (udtlb_vpn_q[di] == ud_vpn_v)) begin
            ud_hit_v  = 1'b1;
            ud_slot_v = 3'(di);
          end else if (!ud_hit_v && !ud_free_v && !udtlb_v_q[di]) begin
            ud_free_v = 1'b1;
            ud_slot_v = 3'(di);
          end
        end
        udtlb_v_q[ud_slot_v]     <= 1'b1;
        udtlb_vpn_q[ud_slot_v]   <= ud_vpn_v;
        udtlb_ppn_q[ud_slot_v]   <= ptw_xl_pa[55:12];
        udtlb_pmp_q[ud_slot_v]   <= dtlb_eff_pmp_c;
        udtlb_cache_q[ud_slot_v] <= mosaic_cfg_pkg::mosaic_pa_cacheable({8'd0, ptw_xl_pa[55:12], 12'd0}) &&
                                    !mosaic_uop_pkg::is_device_addr({8'd0, ptw_xl_pa[55:12], 12'd0});
        if (ud_hit_v) begin
          if (ud_is_st_v) udtlb_w_q[ud_slot_v] <= 1'b1;
          else            udtlb_r_q[ud_slot_v] <= 1'b1;
        end else begin
          udtlb_w_q[ud_slot_v] <= ud_is_st_v;
          udtlb_r_q[ud_slot_v] <= !ud_is_st_v;
          if (!ud_free_v) udtlb_repl_q <= udtlb_repl_q + 3'd1;
        end
      end
      if (ptw_xl_rsp_valid && ptw_xl_rsp_ready) begin
        ptw_busy_q <= 1'b0;
      end
      // A cancellation has no response: clear the ownership directly.
      if (ptw_xl_cancel) begin
        ptw_busy_q <= 1'b0;
      end

      // ------------------------------------------------------ the load stage
      case (lq_stg_state_q)
        LS_EMPTY: begin
          lq_xl_wait_q      <= 1'b0;
          lq_hold_pa_hi_v_q <= 1'b0;
          if (!lq_bypass_c && lq_req_valid) begin
            lq_hold_q       <= lq_req;
            lq_hold_tval_q  <= lq_req.base + lq_req.imm;
            lq_hold_cross_q <= !lq_req.we && !lq_req.is_amo && !lq_req.is_lr &&
                               !lq_req.is_sc && !lq_req.size[2] &&
                               core_pmp_cross_base_page(lq_req_addr_c,
                                 4'(mosaic_uop_pkg::size_bytes(lq_req.size)), pg16k_pmp_eff_c);
            lq_priv_q      <= h_load_c ? h_guest_priv : eff_priv_c;
            lq_exec_q      <= h_load_c && h_guest_exec_perm;
            lq_mode_q      <= csr_satp[63:60];
            lq_ppn_q       <= csr_satp[43:0];
            lq_sum_q       <= h_load_c ? h_guest_sum : o_csr_mstatus[18];
            lq_mxr_q       <= h_load_c ? h_guest_mxr : o_csr_mstatus[19];
            lq_pbmte_q <= h_pbmte_s;
            lq_vs_pbmte_q <= h_pbmte_vs;
            // M53: the two-stage context is latched with the access, like the
            // satp context above, so a vsatp/hgatp write that follows cannot
            // retroactively change this load's translation.
            lq_v_q         <= h_load_c || data_v_xl;
            lq_vs_mode_q   <= (h_load_c && !h_guest_vs_active) ? 4'd0 : csr_vsatp[63:60];
            lq_vs_ppn_q    <= csr_vsatp[43:0];
            lq_hg_mode_q   <= csr_hgatp[63:60];
            lq_hg_ppn_q    <= csr_hgatp[43:0];
            lq_vs_sum_q    <= h_load_c ? h_guest_vs_sum : csr_vsstatus[18];
            lq_vs_mxr_q    <= h_load_c ? h_guest_vs_mxr : csr_vsstatus[19];
            if (h_load_c && h_vm_verdict != 0) begin
              lq_xl_cause_q <= h_vm_verdict == 2 ? 5'd22 : 5'd2;
              lq_xl_htval_valid_q <= 1'b0;
              lq_stg_state_q <= LS_FAULT;
            end else if (lasr_ld_misalign_c) begin
              // Wave 13B-5 (Zalasr): misaligned lb/lh/lw/ld.aq raises load
              // address-misaligned exception (cause 4) with zero memory beats.
              lq_xl_cause_q <= 5'd4;
              lq_xl_htval_valid_q <= 1'b0;
              lq_stg_state_q <= LS_FAULT;
            end else if (h_load_c ? h_context_paged_c : xlate_active_c)
              lq_stg_state_q <= LS_XL;
            else begin
              lq_hold_pa_q   <= lq_req.base + lq_req.imm;
              lq_hold_pbmt_q <= 2'd0;   // no translation: the platform PMA decides
              lq_hold_pmp_q  <= 4'd0;
              lq_stg_state_q <= LS_PRESENT;
            end
          end
        end
        LS_XL: begin
          if (lq_flush || lq_hold_pflush_c || csr_pmp_or_sec_we_c) begin
            lq_xl_wait_q      <= 1'b0;
            lq_hold_pa_hi_v_q <= 1'b0;
            lq_stg_state_q    <= LS_EMPTY;
          end else if (!lq_xl_wait_q) begin
            if (lq_xl_req_accepted) lq_xl_wait_q <= 1'b1;
          end else if (ptw_xl_rsp_valid && ptw_xl_rsp_ready && (ptw_owner_q == 2'd0)) begin
            lq_xl_wait_q <= 1'b0;
            if (ptw_xl_fault || cfi_ord_store_ss_fault_c) begin
              if (HIER_MMU_V31_EN && ptw_xl_fault) begin
                lq_hold_tval_q <= mmu_d0_rsp_tval_c;
              end
              lq_xl_cause_q       <= ptw_xl_fault ? (ptw_xl_cause + (ptw_xl_guest ? 5'd8 : 5'd0)) : 5'd15;
              lq_xl_htval_q       <= (ptw_xl_fault && ptw_xl_guest) ? ptw_xl_htval : 64'd0;
              lq_xl_htinst_q      <= (ptw_xl_fault && ptw_xl_guest) ? ptw_xl_htinst : 64'd0;
              lq_xl_htval_idx_q   <= lq_hold_q.id.rob_index;
              lq_xl_htval_gen_q   <= lq_hold_q.id.rob_gen;
              lq_xl_htval_valid_q <= ptw_xl_fault && ptw_xl_guest;
              lq_stg_state_q <= LS_FAULT;
            end else if (pbmt_misaligned(ptw_xl_pbmt, lq_hold_q.size, ptw_xl_pa[2:0])) begin
              lq_xl_cause_q       <= 5'd4;
              lq_xl_htval_valid_q <= 1'b0;
              lq_stg_state_q      <= LS_FAULT;
            end else begin
              lq_hold_pa_q   <= ptw_xl_pa;
              lq_hold_pbmt_q <= ptw_xl_pbmt;
              lq_hold_pmp_q  <= dtlb_eff_pmp_c;
              // W4 v3.1 Phase 4B (R2-P0-2): Cross-page misaligned loads MUST translate
              // and PMP-check Page 2 before issuing Beat 0!
              if (lq_hold_cross_q && mosaic_cfg_pkg::mosaic_pa_cacheable(ptw_xl_pa)) begin
                lq_stg_state_q <= LS_XL_HI;
              end else begin
                lq_stg_state_q <= LS_PRESENT;
              end
            end
          end
        end
        LS_XL_HI: begin
          if (lq_flush || lq_hold_pflush_c || csr_pmp_or_sec_we_c) begin
            lq_xl_wait_q      <= 1'b0;
            lq_hold_pa_hi_v_q <= 1'b0;
            lq_stg_state_q    <= LS_EMPTY;
          end else if (!lq_xl_wait_q) begin
            if (lq_xl_req_accepted) lq_xl_wait_q <= 1'b1;
          end else if (ptw_xl_rsp_valid && ptw_xl_rsp_ready && (ptw_owner_q == 2'd0)) begin
            lq_xl_wait_q <= 1'b0;
            if (ptw_xl_fault || cfi_ord_store_ss_fault_c) begin
              lq_hold_tval_q      <= (HIER_MMU_V31_EN && ptw_xl_fault)
                                   ? mmu_d0_rsp_tval_c
                                   : core_next_base_page(lq_hold_tval_q, pg16k_pmp_eff_c);
              lq_xl_cause_q       <= ptw_xl_fault ? (ptw_xl_cause + (ptw_xl_guest ? 5'd8 : 5'd0)) : 5'd15;
              lq_xl_htval_q       <= (ptw_xl_fault && ptw_xl_guest) ? ptw_xl_htval : 64'd0;
              lq_xl_htinst_q      <= (ptw_xl_fault && ptw_xl_guest) ? ptw_xl_htinst : 64'd0;
              lq_xl_htval_idx_q   <= lq_hold_q.id.rob_index;
              lq_xl_htval_gen_q   <= lq_hold_q.id.rob_gen;
              lq_xl_htval_valid_q <= ptw_xl_fault && ptw_xl_guest;
              lq_hold_pa_hi_v_q   <= 1'b0;
              lq_stg_state_q      <= LS_FAULT;
            end else if ((ptw_xl_pbmt != 2'd0) ||
                         !mosaic_cfg_pkg::mosaic_pa_cacheable(ptw_xl_pa) ||
                         !mosaic_cfg_pkg::mosaic_pa_is_ram(ptw_xl_pa)) begin
              lq_xl_cause_q       <= 5'd4;
              lq_xl_htval_valid_q <= 1'b0;
              lq_hold_pa_hi_v_q   <= 1'b0;
              lq_stg_state_q      <= LS_FAULT;
            end else begin
              lq_hold_pa_hi_q   <= ptw_xl_pa;
              lq_hold_pa_hi_v_q <= 1'b1;
              if (!CORE_HAS_PMP) begin
                lq_stg_state_q <= LS_PRESENT;
              end else if (!pmp_table_active_c) begin
                if (lq_priv_q == mosaic_csr_pkg::MOSAIC_PRIV_M) begin
                  lq_stg_state_q <= LS_PRESENT;
                end else begin
                  lq_hold_tval_q      <= core_next_base_page(lq_hold_tval_q, pg16k_pmp_eff_c);
                  lq_xl_cause_q       <= 5'd5;
                  lq_xl_htval_valid_q <= 1'b0;
                  lq_hold_pa_hi_v_q   <= 1'b0;
                  lq_stg_state_q      <= LS_FAULT;
                end
              end else if (dtlb_eff_pmp_c[3] && !pmp_smepmp_active_c) begin
                if (dtlb_eff_pmp_c[2]) begin
                  lq_stg_state_q <= LS_PRESENT;
                end else begin
                  lq_hold_tval_q      <= core_next_base_page(lq_hold_tval_q, pg16k_pmp_eff_c);
                  lq_xl_cause_q       <= 5'd5;
                  lq_xl_htval_valid_q <= 1'b0;
                  lq_hold_pa_hi_v_q   <= 1'b0;
                  lq_stg_state_q      <= LS_FAULT;
                end
              end else begin
                lq_stg_state_q <= LS_PMP_HI;
              end
            end
          end
        end
        LS_PMP_HI: begin
          if (lq_flush || lq_hold_pflush_c || csr_pmp_or_sec_we_c) begin
            lq_hold_pa_hi_v_q <= 1'b0;
            lq_stg_state_q    <= LS_EMPTY;
          end else if (pmp_gnt_lq_hi_c) begin
            if (pmp_shared_allow_w) begin
              lq_stg_state_q <= LS_PRESENT;
            end else begin
              lq_hold_tval_q      <= core_next_base_page(lq_hold_tval_q, pg16k_pmp_eff_c);
              lq_xl_cause_q       <= 5'd5;
              lq_xl_htval_valid_q <= 1'b0;
              lq_hold_pa_hi_v_q   <= 1'b0;
              lq_stg_state_q      <= LS_FAULT;
            end
          end
        end
        LS_PRESENT: begin
          if (lq_flush || lq_hold_pflush_c || csr_pmp_or_sec_we_c) begin
            lq_hold_pa_hi_v_q <= 1'b0;
            lq_stg_state_q    <= LS_EMPTY;
          end else if (lq_tx_valid && lq_tx_ready) begin
            lq_hold_pa_hi_v_q <= 1'b0;
            lq_stg_state_q    <= LS_EMPTY;
          end
        end
        LS_FAULT: begin
          if (lq_flush || lq_hold_pflush_c) begin
            lq_hold_pa_hi_v_q <= 1'b0;
            lq_stg_state_q    <= LS_EMPTY;
          end else if (lq_xl_fault_valid && lq_rsp_ready) begin
            lq_hold_pa_hi_v_q <= 1'b0;
            lq_stg_state_q    <= LS_EMPTY;
          end
        end
        default: lq_stg_state_q <= LS_EMPTY;
      endcase

      // ------------------------------------------------ the store result latch
      if (ptw_xl_rsp_valid && ptw_xl_rsp_ready && (ptw_owner_q == 2'd1)) begin
        st_r0_valid_q  <= 1'b1;
        st_r0_idx_q    <= st_req_idx_q;
        st_r0_gen_q    <= st_req_gen_q;
        st_r0_hi_q     <= st_req_hi_q;
        st_r0_pa_q     <= ptw_xl_pa;
        st_r0_pbmt_q   <= ptw_xl_pbmt;
        st_r0_pmp_q    <= dtlb_eff_pmp_c;
        st_r0_fault_q  <= ptw_xl_fault || cfi_ord_store_ss_fault_c;
        st_r0_cause_q  <= ptw_xl_fault ? (ptw_xl_cause + (ptw_xl_guest ? 5'd8 : 5'd0)) : 5'd15;
        st_r0_htval_q  <= (ptw_xl_fault && ptw_xl_guest) ? ptw_xl_htval : 64'd0;
        st_r0_htinst_q <= (ptw_xl_fault && ptw_xl_guest) ? ptw_xl_htinst : 64'd0;
        st_r0_tval_q   <= HIER_MMU_V31_EN ? mmu_d0_rsp_tval_c : st_req_va_q;
      end
      if (csr_pmp_or_sec_we_c) begin
        st_r0_valid_q        <= 1'b0;
        st_xpg_p0_ok_q       <= 1'b0;
        pair_st0_ok_q        <= 1'b0;
        pair_st_chk_cnt_q    <= 3'd0;
        pair_st_commit_rem_q <= 3'd0;
      end
      // A result is consumed by the retirement it authorised, and a redirect
      // discards anything it might still be used for.
      if (rob_flush_pulse) begin
        st_r0_valid_q        <= 1'b0;
        st_xpg_p0_ok_q       <= 1'b0;
        pair_st0_ok_q        <= 1'b0;
        pair_st_chk_cnt_q    <= 3'd0;
        pair_st_commit_rem_q <= 3'd0;
        // The load's guest-page-fault record belongs to a load the redirect
        // discards; clearing it here is what keeps a stale GPA out of a later
        // same-index trap.
        lq_xl_htval_valid_q <= 1'b0;
      end else if (br_rec_fire_c) begin
        if (st_r0_valid_q &&
            CoreRobIsYounger(st_r0_idx_q, rob_head_index[0], br_rec_keep_cnt_c)) begin
          st_r0_valid_q <= 1'b0;
        end
        if (st_xpg_p0_ok_q &&
            CoreRobIsYounger(st_xpg_ridx_q, rob_head_index[0], br_rec_keep_cnt_c)) begin
          st_xpg_p0_ok_q <= 1'b0;
        end
        if (lq_xl_htval_valid_q &&
            CoreRobIsYounger(lq_xl_htval_idx_q, rob_head_index[0], br_rec_keep_cnt_c)) begin
          lq_xl_htval_valid_q <= 1'b0;
        end
      end
      if (rob_retire_ack[0] && desc_is_store[0]) begin
        if (st_r0_idx_q == rob_head_index[0]) st_r0_valid_q <= 1'b0;
        st_xpg_p0_ok_q <= 1'b0;
        if (pair_st_head0_c && pair_st_all_ready_c) begin
          pair_st_chk_cnt_q    <= 3'd0;
          pair_st0_ok_q        <= 1'b0;
          pair_st_commit_rem_q <= pair_st_nst_c - 3'd1;
          pair_st_commit_pos_q <= 2'd1;
        end else if (pair_st_drain_hit_c) begin
          pair_st_commit_rem_q <= pair_st_commit_rem_q - 3'd1;
          pair_st_commit_pos_q <= pair_st_commit_pos_q + 2'd1;
        end
      end else if (st_cur_pass_c && !csr_pmp_or_sec_we_c && !rob_flush_pulse) begin
        if (st_chk_cross_c && !st_xpg_match_c) begin
          st_xpg_p0_ok_q <= 1'b1;
          st_xpg_ridx_q  <= rh_idx_v[st_chk_lane_c];
          st_xpg_rgen_q  <= rh_gen_v[st_chk_lane_c];
          st_xpg_pa0_q   <= st_pa_cur_c;
          st_xpg_pbmt0_q <= st_pbmt_cur_c;
        end else if (pair_st_head0_c && !pair_st_wait_alloc_c && (pair_st_chk_cnt_q < pair_st_nst_c)) begin
          pair_st_ridx_q[st_chk_lane_c]    <= rh_idx_v[st_chk_lane_c];
          pair_st_rgen_q[st_chk_lane_c]    <= rh_gen_v[st_chk_lane_c];
          pair_st_pa_q[st_chk_lane_c]      <= st_xpg_match_c ? st_xpg_pa0_q   : st_pa_cur_c;
          pair_st_pbmt_q[st_chk_lane_c]    <= st_xpg_match_c ? st_xpg_pbmt0_q : st_pbmt_cur_c;
          pair_st_pa_hi_q[st_chk_lane_c]   <= st_pa_cur_c;
          pair_st_pa_hi_v_q[st_chk_lane_c] <= st_xpg_match_c;
          pair_st_chk_cnt_q                <= pair_st_chk_cnt_q + 3'd1;
          if (pair_st_chk_cnt_q == 3'd0) pair_st0_ok_q <= 1'b1;
          st_xpg_p0_ok_q                   <= 1'b0;
        end
      end else if (!pair_st_head0_c && !pair_st_drain_hit_c) begin
        pair_st_chk_cnt_q <= 3'd0;
        pair_st0_ok_q     <= 1'b0;
      end

      // Wave 13C-3 (Zalasr O(1)): update O(1) unretired `st_aq` FIFO control
      // (payload arrays `rob_st_aq_q`/`rob_st_rl_q`/`st_aq_idx_q`/`st_fifo_*`
      // live in the clock-only unreset block below, eliminating bulk resets and
      // the CORE_ROB_N partial-flush loop).
      if (rob_flush_pulse) begin
        st_aq_cnt_q <= {ST_AQ_CNT_W{1'b0}};
        st_aq_ovf_q <= 1'b0;
      end else begin
        st_aq_cnt_q <= st_aq_cnt_next_c;
        st_aq_ovf_q <= st_aq_ovf_next_c;
      end

      // ------------------------------------------------------- the drain FIFO
      if (st_push0_c) st_xl_alloc_ctr_q <= st_xl_alloc_ctr_q + 32'(st_push_cnt_c);
      if (st_pop_c)   st_xl_pop_ctr_q   <= st_xl_pop_ctr_q + 32'd1;
      if ((st_fifo_cnt_q + CORE_SQ_CNT_W'(st_push_cnt_c)) >
          (CORE_SQ_CNT_W'(CORE_SQ_N) + CORE_SQ_CNT_W'(st_pop_c))) begin
        st_fifo_ovf_ctr_q <= st_fifo_ovf_ctr_q + 32'd1;
      end
      st_fifo_head_q <= st_fifo_ptr_add(st_fifo_head_q, ST_FIFO_PTR_W'(st_pop_c));
      st_fifo_tail_q <= st_fifo_ptr_add(st_fifo_tail_q, ST_FIFO_PTR_W'(st_push_cnt_c));
      st_fifo_cnt_q  <= st_fifo_cnt_next_c;
      if (st_fifo_cnt_next_c == {CORE_SQ_CNT_W{1'b0}}) begin
        st_fifo_aq_cnt_q <= {CORE_SQ_CNT_W{1'b0}};
      end else begin
        st_fifo_aq_cnt_q <= st_fifo_aq_cnt_q
                          + CORE_SQ_CNT_W'(st_push0_aq_c)
                          + CORE_SQ_CNT_W'(st_push1_aq_c)
                          - CORE_SQ_CNT_W'(st_pop_c && sq_drain_aq_c);
      end

    end
  end

  // Clock-only unreset Zalasr / store-drain FIFO payload arrays (guarded by
  // ROB allocation / `st_aq_cnt_q` / `st_fifo_cnt_q`; zero bulk reset muxes).
  always_ff @(posedge clk) begin : p_st_fifo_and_zalasr_pay_ff
    for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
      if (desc_wr_valid[a] && !br_rec_fire_c) begin
        rob_st_aq_q[desc_wr_index[a]] <= dbuf_ctl[a].valid && !dbuf_ctl[a].illegal &&
                                         (dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_STORE) &&
                                         dbuf_ctl[a].amo_aq;
        rob_st_rl_q[desc_wr_index[a]] <= dbuf_ctl[a].valid && !dbuf_ctl[a].illegal &&
                                         (dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_STORE) &&
                                         dbuf_ctl[a].amo_rl;
      end
    end
    if (st_aq_fifo_upd_c) begin
      for (int unsigned k = 0; k < ST_AQ_FIFO_N; k++) begin
        st_aq_idx_q[k] <= st_aq_idx_next_c[k];
      end
    end
    if (st_push0_c) begin
      logic        st_p0_use_pair_v;
      logic [1:0]  st_p0_pair_idx_v;
      st_p0_use_pair_v = pair_st_head0_c || pair_st_drain_hit_c;
      st_p0_pair_idx_v = pair_st_drain_hit_c ? pair_st_commit_pos_q : 2'd0;
      st_fifo_pa[st_fifo_tail_q]       <= sq_commit_ok[0]
                                        ? (st_p0_use_pair_v ? pair_st_pa_q[st_p0_pair_idx_v]
                                                            : (st_xpg_match_c ? st_xpg_pa0_q : st_pa_cur_c))
                                        : sq_pay0_addr;
      st_fifo_size[st_fifo_tail_q]     <= sq_pay0_size;
      st_fifo_pbmt[st_fifo_tail_q]     <= sq_commit_ok[0]
                                        ? (st_p0_use_pair_v ? pair_st_pbmt_q[st_p0_pair_idx_v]
                                                            : (st_xpg_match_c ? st_xpg_pbmt0_q : st_pbmt_cur_c))
                                        : 2'd0;
      st_fifo_pa_hi_v_q[st_fifo_tail_q] <= sq_commit_ok[0] &&
                                           (st_p0_use_pair_v ? pair_st_pa_hi_v_q[st_p0_pair_idx_v]
                                                             : st_xpg_match_c);
      st_fifo_pa_hi_dw[st_fifo_tail_q]  <= st_p0_use_pair_v ? pair_st_pa_hi_q[st_p0_pair_idx_v][63:3]
                                                            : st_pa_cur_c[63:3];
      st_fifo_aq_q[st_fifo_tail_q]     <= rob_st_aq_q[sq_pay0_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]];
      st_fifo_rl_q[st_fifo_tail_q]     <= rob_st_rl_q[sq_pay0_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]];
      st_fifo_ztso_q[st_fifo_tail_q]   <= rob_uop_ztso_q[sq_pay0_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]];
      st_fifo_inval_flush[st_fifo_tail_q] <= sq_commit_ok[0] && (sq_pay0_size == 4) &&
                                            (h_cbo_inval_flush ||
                                             (csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_U &&
                                              csr_senvcfg[5:4] == 1));
    end
    if (st_push1_c) begin
      logic [ST_FIFO_PTR_W-1:0] st_tail1_v;
      st_tail1_v = st_fifo_ptr_add(st_fifo_tail_q, ST_FIFO_PTR_W'(1));
      st_fifo_pa[st_tail1_v]          <= sq_pay1_addr;
      st_fifo_size[st_tail1_v]        <= sq_pay1_size;
      st_fifo_pbmt[st_tail1_v]        <= 2'd0;
      st_fifo_pa_hi_v_q[st_tail1_v]   <= 1'b0;
      st_fifo_pa_hi_dw[st_tail1_v]    <= 61'd0;
      st_fifo_aq_q[st_tail1_v]        <= rob_st_aq_q[sq_pay1_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]];
      st_fifo_rl_q[st_tail1_v]        <= rob_st_rl_q[sq_pay1_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]];
      st_fifo_ztso_q[st_tail1_v]      <= rob_uop_ztso_q[sq_pay1_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]];
      st_fifo_inval_flush[st_tail1_v] <= 1'b0;
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      sq_inflight_pa_q    <= 64'd0;
      sq_inflight_cmo_q   <= 1'b0;
      sq_inflight_cross_q <= 1'b0;
      sq_inflight_size_q  <= 3'd3;
      sq_inflight_aq_q    <= 1'b0;
      sq_drain_starve_q   <= 4'd0;
    end else begin
      if (st_pop_c) begin
        sq_inflight_pa_q    <= sq_drain_pa_c;
        sq_inflight_cmo_q   <= sq_drain_req.size[2];
        sq_inflight_cross_q <= (({1'b0, sq_drain_pa_c[5:0]} + (7'd1 << sq_drain_req.size[1:0])) > 7'd64) ||
                               sq_drain_pa_hi_v_c;
        sq_inflight_size_q  <= sq_drain_req.size;
        sq_inflight_aq_q    <= sq_drain_aq_c;
      end
      if (!sq_drain_valid || sq_drain_ready) begin
        sq_drain_starve_q <= 4'd0;
      end else if ((ep_req_ready || nb_ld0_accept_c || nb_ld1_accept_c) && (sq_drain_starve_q != 4'd15)) begin
        sq_drain_starve_q <= sq_drain_starve_q + 4'd1;
      end
    end
  end

  // Wave 10D-1 Pillar 2: Demand-Load-Priority L1D Arbiter with SQ high-watermark
  // and bounded anti-starvation. Allows non-overlapping RAM demand loads ahead
  // of non-urgent store drains on the single-port L1D endpoint.
  logic [63:0] lq_tx_pa_c;
  assign lq_tx_pa_c = lq_tx_req.base + lq_tx_req.imm;
  always_comb begin
    logic [ST_FIFO_PTR_W-1:0] sf_idx_v;
    logic                     lq_tx_xpg_v;
    lq_tx_xpg_v = !lq_bypass_c && (lq_stg_state_q == LS_PRESENT) && lq_hold_pa_hi_v_q;
    st_fifo_ld_overlap_c = sq_drain_valid &&
                           (sq_drain_pa_hi_v_c || lq_tx_xpg_v ||
                            pa_byte_overlap(sq_drain_pa_c, sq_drain_req.size,
                                            lq_tx_pa_c, lq_tx_req.size));
    st_fifo_ld2_overlap_c = sq_drain_valid &&
                            (sq_drain_pa_hi_v_c ||
                             pa_byte_overlap(sq_drain_pa_c, sq_drain_req.size,
                                             uc_l0_pa2_c, lq_req2.size));
    sf_idx_v = {ST_FIFO_PTR_W{1'b0}};
    for (int unsigned k = 0; k < CORE_SQ_N; k++) begin
      if (CORE_SQ_CNT_W'(k) < st_fifo_cnt_q) begin
        sf_idx_v = st_fifo_ptr_add(st_fifo_head_q, ST_FIFO_PTR_W'(k));
        if (st_fifo_pa_hi_v_q[sf_idx_v] || lq_tx_xpg_v ||
            pa_byte_overlap(st_fifo_pa[sf_idx_v], st_fifo_size[sf_idx_v],
                            lq_tx_pa_c, lq_tx_req.size)) begin
          st_fifo_ld_overlap_c = 1'b1;
        end
        if (st_fifo_pa_hi_v_q[sf_idx_v] ||
            pa_byte_overlap(st_fifo_pa[sf_idx_v], st_fifo_size[sf_idx_v],
                            uc_l0_pa2_c, lq_req2.size)) begin
          st_fifo_ld2_overlap_c = 1'b1;
        end
      end
    end
  end

  assign sq_drain_urgent_c = (st_fifo_cnt_q >= CORE_SQ_CNT_W'((CORE_SQ_N * 3) / 4)) ||
                             sq_drain_req.size[2] ||
                             sq_drain_req.aq || sq_drain_req.rl ||
                             (sq_drain_starve_q >= 4'd8) ||
                             mosaic_uop_pkg::is_device_addr(sq_drain_pa_c) ||
                             (st_fifo_pbmt[st_fifo_head_q] != 2'd0);

  /* verilator lint_off UNUSEDSIGNAL */
  logic lq_tx_is_near_head_c, lq_req2_is_near_head_c, sq_high_press_c;
  /* verilator lint_on UNUSEDSIGNAL */
  assign lq_tx_is_near_head_c   = rob_head_valid[0] &&
                                  ((lq_tx_req.id.rob_index - rob_head_index[0]) < CORE_IDX_W'(4));
  assign lq_req2_is_near_head_c = rob_head_valid[0] &&
                                  ((lq_req2.id.rob_index - rob_head_index[0]) < CORE_IDX_W'(4));
  assign sq_high_press_c        = (sq_count >= CORE_SQ_CNT_W'((CORE_SQ_N * 3) / 4));

  assign lq_prio_over_sq_c = CORE_LQ_PRIO_ARB && (!ztso_en_c || CORE_ZTSO_SNOOP_EN) && !lq_st_aq_block_c &&
                             !ptw_raw_dmem_want_c &&
                             sq_drain_valid && !sq_drain_urgent_c && !cvm_smc_drain_wcb_w && !sq_inflight &&
                             (((!nb_ld0_elig_c || (sq_drain_pa_c[6] == lq_tx_pa_c[6])) &&
                               lq_tx_valid && !uc_l0_fast_fire_c &&
                               !lq_tx_req.we &&
                               !(amo_atomic_valid && (lq_tx_req.id == amo_atomic_id)) &&
                               !lq_tx_req.is_amo && !lq_tx_req.is_lr && !lq_tx_req.is_sc &&
                               !lq_tx_req.aq && !lq_tx_req.rl && !lq_tx_req.size[2] &&
                               !mosaic_uop_pkg::is_device_addr(lq_tx_pa_c) &&
                               (lq_tx_pbmt_c == 2'd0) &&
                               !st_fifo_ld_overlap_c) ||
                              (CORE_L1D_NB_EN && nb_ld1_elig_c &&
                               (sq_drain_pa_c[6] == uc_l0_pa2_c[6]) &&
                               (!W27_CONFLICT_ST_ARB_EN ||
                                ((st_fifo_cnt_q < CORE_SQ_CNT_W'(8)) &&
                                 (!sq_high_press_c || (st_fifo_cnt_q < CORE_SQ_CNT_W'(4)))) ||
                                lq_req2_is_near_head_c)));

  assign sq_drain_sel_c = sq_drain_valid && !wcb_enq_elig_c && !wcb_st_strict_wait_c && !lq_prio_over_sq_c;

  assign ep_req_valid = sq_drain_sel_c ||
                        (lq_tx_valid && !sq_inflight_eff_c && !uc_l0_fast_fire_c &&
                         !wcb_fwd0_fire_c && !wcb_ld0_block_c && !wcb_st_strict_wait_c &&
                         !nb_ld0_elig_c && !lq_st_aq_block_c);

  // The AMO overlay (I-039). The operation and operand of the one atomic
  // read-modify-write the load queue is carrying live in mosaic_amo_unit; when
  // the load queue offers that macro (matched by its whole identity) they are
  // merged into the request here. A store drain, and any ordinary load, is
  // unchanged: `amo_active_c` is high only for the load-queue offer of the held
  // AMO.
  assign amo_active_c = amo_hit && !sq_drain_valid && lq_tx_valid;

  // I-040: the class of the held atomic macro. The load queue issues all three
  // as load class and carries none of these fields (see its atomic-head port),
  // so the integration states the class here from the record it matched.
  logic atomic_lr_c, atomic_sc_c;
  assign atomic_lr_c = amo_active_c && amo_hit_lr;
  assign atomic_sc_c = amo_active_c && amo_hit_sc;

  always_comb begin
    if (sq_drain_sel_c) begin
      // A store drains to the physical address its translation recorded; in
      // Bare that address is its effective address, so the expression is
      // uniform. `imm` is zero because the whole address is in `base`.
      ep_req      = sq_drain_req;
      ep_req.base = sq_drain_pa_c;
      ep_req.imm  = {CORE_XLEN{1'b0}};
      if (st_fifo_inval_flush[st_fifo_head_q] && ep_req.size == 4) ep_req.size = 3'd6;
      ep_req.is_amo = 1'b0;
      ep_req.amo_op = mosaic_pkg::AMO_ADD;
      ep_req.aq     = sq_drain_aq_c;
      // Wave 13B-5 / Wave 27 Fix 4: Under CORE_ZTSO_SNOOP_EN=1, WCB & store-pairing remain
      // disabled so stores drain strictly 1-by-1 in FIFO program order (100% TSO store order)
      // without forcing serializing device-fence stalls on every store.
      ep_req.rl     = sq_drain_rl_c || (!CORE_ZTSO_SNOOP_EN && ztso_en_c);
      ep_req.is_lr  = 1'b0;
      ep_req.is_sc  = 1'b0;
    end else begin
      // A load arrives already translated (the stage above), with the physical
      // address in `base` and `imm` zero.
      ep_req            = lq_tx_req;
      ep_req.store_data = amo_active_c ? amo_hit_operand : ep_req.store_data;
      ep_req.is_amo     = amo_active_c && amo_hit_is_amo;
      ep_req.amo_op     = amo_active_c ? amo_hit_op : mosaic_pkg::AMO_ADD;
      // Wave 13B-5 / Wave 27 Fix 4 / W4 v3.1 Phase 4B: Per-uop uop.ztso serialization only on
      // unaligned or non-idempotent mid-macro TSO loads; aligned TSO loads track in u_core_ztso_snoop.
      ep_req.aq         = (amo_active_c && amo_hit_aq) ||
                          (!CORE_ZTSO_SNOOP_EN && lq_req_ztso_w) ||
                          (CORE_ZTSO_SNOOP_EN && lq_req_ztso_w && (!uc_l0_nat_aligned_c || ztso_mid_macro_ld0_c));
      ep_req.rl         = amo_active_c && amo_hit_rl;
      ep_req.is_lr      = atomic_lr_c;
      ep_req.is_sc      = atomic_sc_c;
    end
  end

  assign sq_drain_ready = wcb_enq_fire_c || (sq_drain_sel_c && ep_req_ready);

  // --------------------------------------------------------------------------
  // The device serializer (I-038): non-speculative MMIO
  // --------------------------------------------------------------------------
  // Everything the queues offer goes through this point before the endpoint.
  // Its rule, in one paragraph:
  //
  //   **A device access is presented to the memory system exactly once, only
  //   when it is irreversible-safe.** For a *load* that means the access is the
  //   ROB head at a legal boundary: every older instruction has already
  //   committed, so nothing can squash it and no older access can be reordered
  //   after it. For a *store* it is the store queue's own contract -- a store is
  //   offered for drain only after the instruction that owns it has retired (the
  //   authorisation watermark), which is the same statement one step later.
  //
  //   An ordinary (idempotent) access is not serialized: it passes straight
  //   through, so speculative RAM loads keep their existing timing and the fast
  //   path this profile is built around is unchanged.
  //
  // Why a register rather than a combinational gate: the device transaction is
  // *owned* here from the cycle its requester is told "accepted" until its
  // response is consumed. That has two consequences the card asks for by name.
  // First, the requester cannot re-offer the transaction (it has been accepted),
  // so the access is presented once and a replay is impossible -- the store
  // queue's and the load queue's own exactly-once rules are not weakened, they
  // are extended. Second, the classification and the identity travel *with* the
  // held transaction, so the attribute the memory system sees cannot change
  // between the decision and the access, which is what makes "a device access is
  // not coalesced with RAM" a property of the access rather than of a cycle.
  //
  // A device access is also a barrier for the ordinary path: while one is held,
  // the endpoint port is not offered to anything else, so no younger RAM access
  // can overtake it. It is never the other way round -- the queue mux gives the
  // store drain priority, and every store older than the head has already
  // drained -- so the order the memory system sees is program order.

  assign ser_addr_c      = ep_req.base + ep_req.imm;
  assign ser_is_device_c = mosaic_uop_pkg::is_device_addr(ser_addr_c);
  // An atomic read-modify-write is non-idempotent for exactly the same reason a
  // device is: it has a side effect that a squashed or repeated instruction must
  // not perform. So it takes the *same* serialization path -- presented once,
  // only when it is the ROB head and cannot be squashed, and a barrier for
  // everything else while it is held -- and the only thing the memory system is
  // told differently is the atomic attribute itself. Keeping the device
  // attribute separate (`ser_hold_dev_q`) is what stops an AMO to RAM being
  // reported to the memory system as an MMIO access.
  assign ser_is_amo_c    = ep_req.is_amo || ep_req.is_lr || ep_req.is_sc;
  assign ser_serialize_c = ser_is_device_c || ser_is_amo_c ||
                           ep_req.aq || ep_req.rl || ep_req.size[2] ||
                           (!ep_req.we &&
                            (!mosaic_cfg_pkg::mosaic_pa_normal(ser_addr_c) ||
                             (CORE_WCB_ACT_EN && !mosaic_cfg_pkg::mosaic_pa_cacheable(ser_addr_c)) ||
                             (ep_pbmt_c != 2'b00)));

  // The identity of the ROB head, built exactly as every other identity in this
  // file is (one uop per macro, one hart), so the comparison below is a whole
  // identity and not a wrapping index.
  assign rob_head_id = {CORE_HART_ID, rob_head_index[0], rob_head_gen[0], {CORE_UOP_W{1'b0}}};
  always_comb begin : p_rob_head_id_vec
    for (int unsigned l = 0; l < PAIR_ST_MAX; l++) begin
      rob_head_id_vec[l] = {CORE_HART_ID, rh_idx_v[l], rh_gen_v[l], {CORE_UOP_W{1'b0}}};
    end
  end

  // A device is non-speculative when it cannot be squashed. `rob_boundary_ok` is
  // the same legal-boundary conjunction the system unit uses: not a redirect in
  // flight and not recovering.
  assign rob_boundary_ok = !redirect_valid && !recovering;

`ifdef MOSAIC_CORE_MUTANT_DEV_SPECULATIVE
  // NEGATIVE CONTROL: the non-speculation gate is removed, so a device load is
  // issued as soon as the load queue offers it -- while it is still speculative.
  // A load on a wrong path reaches the device and its side effect is performed
  // for an instruction that never retires; CASE=mmio.exactly_once's
  // "the device performed exactly the retired accesses" check names it.
  assign ser_nonspec_c = 1'b1;
`else
  assign ser_nonspec_c = ep_req.we ? 1'b1
                                   : (rob_head_valid[0] && rob_boundary_ok && !cvm_smc_replay_pend_w &&
                                      (mosaic_uop_pkg::uop_id_eq(ep_req.id, rob_head_id) ||
                                       (pair_ld_allow_lane_c[1] &&
                                        mosaic_uop_pkg::uop_id_eq(ep_req.id, rob_head_id_vec[1])) ||
                                       (pair_ld_allow_lane_c[2] &&
                                        mosaic_uop_pkg::uop_id_eq(ep_req.id, rob_head_id_vec[2])) ||
                                       (pair_ld_allow_lane_c[3] &&
                                        mosaic_uop_pkg::uop_id_eq(ep_req.id, rob_head_id_vec[3]))));
`endif

  // An FP load's device read is irreversible. The load reaches this window
  // only as the ROB head (`ser_nonspec_c` already requires the whole head
  // identity), so the FS verdict here is architectural: with FP state Off the
  // head trap (`fp_fs_trap_now`) fires in this same cycle, and holding the
  // presentation back keeps the device un-read while the trap's redirect
  // flushes the queued access. Nothing else is delayed: FS non-Off releases
  // the hold trivially, and the gate names loads only (`ep_req.we` stores
  // drain after retirement, where their own suppression applies).
  logic ser_fp_fs_hold_c;
  assign ser_fp_fs_hold_c = !ep_req.we &&
                            fp_state_dep_mem[ep_req.id.rob_index] &&
                            fp_load_state_off_c;

  // A translated load buffered in the load translation stage (LS_XL/LS_PRESENT/
  // LS_FAULT) already owns one issued LQ entry even though it has not yet
  // entered the memory endpoint or NB-L1D. Exclude that single pre-endpoint
  // entry for both draining serial stores (`sq_drain_sel_c`) and serial loads
  // so back-to-back paged uncached MMIO `sw -> lwu` never deadlocks; every
  // other ordinary owner in the memory pool must have drained.
  assign ordinary_pool_drained = !ep_busy && !sq_inflight &&
      (!CORE_WCB_ACT_EN || (!wcb_busy_c && !wcb_fwd0_valid_q && !wcb_fwd1_valid_q)) &&
      (!CORE_L1D_NB_EN || !nb_ld_any_valid_c) &&
      (lq_inflight_count == ((!lq_bypass_c && (lq_stg_state_q != LS_EMPTY))
                            ? $bits(lq_inflight_count)'(1) : '0));
  assign ep_req_ready = ser_hold_valid_q || ser_dev_out_q ? 1'b0
      : (ser_fp_fs_hold_c ? 1'b0
      : (ser_serialize_c ? (ser_nonspec_c && ordinary_pool_drained)
                         : (ser_ep_req_ready && (sq_drain_sel_c || !sq_inflight_eff_c))));
  // A device offer never passes through combinationally: it is always taken into
  // the hold first, so the access is presented to the endpoint in exactly one
  // cycle-window owned by this register -- the property the RETRY control below
  // removes.
  assign ser_req_valid = ser_hold_valid_q
      ? (!ep_busy && (ser_owner_q || !sq_inflight) && (cas_q_prep_q == 2'd0))
      : (ep_req_valid && !ser_serialize_c && !ser_dev_out_q && !ser_fp_fs_hold_c);
  assign ser_req       = ser_hold_valid_q ? ser_hold_q : ep_req;

`ifdef MOSAIC_CORE_MUTANT_DEV_AS_RAM
  // NEGATIVE CONTROL: the classification the memory system is told is cleared.
  // The access is still serialized correctly -- the gate below uses the real
  // predicate -- but it is presented as an ordinary access, which is exactly the
  // attribute a coalescer or a cache keys on when it refuses to merge MMIO with
  // RAM. CASE=mmio.exactly_once's "every access carries the attribute its
  // address's region demands" check names it, and the device/RAM transaction
  // counters disagree with the memory system's address-based classification.
  assign ser_out_dev_c = 1'b0;
`else
  // The PMA attribute of the transaction the endpoint is being offered. It is
  // the *held* transaction's attribute and nothing else: an AMO to RAM is held
  // too and must not be reported as a device, while an access that is not held
  // at all (only an ordinary, non-serialized one can be) is by construction not
  // a device. Reading the latch alone would report a stale attribute for that
  // direct access -- the previous held transaction's -- which is exactly the
  // misclassification CASE=mmio.exactly_once's "every access carries the device
  // attribute its region demands" check names.
  assign ser_out_dev_c = ser_hold_valid_q && ser_hold_dev_q;
`endif

  assign ep_pa_hi_valid_c   = sq_drain_sel_c
                            ? sq_drain_pa_hi_v_c
                            : (!lq_bypass_c && (lq_stg_state_q == LS_PRESENT) && lq_hold_pa_hi_v_q);
  assign ep_pa_hi_dw_c      = sq_drain_sel_c ? sq_drain_pa_hi_dw_c : lq_hold_pa_hi_q[63:3];
  assign ser_out_pa_hi_v_c  = ser_hold_valid_q ? ser_hold_pa_hi_v_q  : ep_pa_hi_valid_c;
  assign ser_out_pa_hi_dw_c = ser_hold_valid_q ? ser_hold_pa_hi_dw_q : ep_pa_hi_dw_c;

  assign ser_take_c = ep_req_valid && ep_req_ready && ser_serialize_c;
  assign cas_take_c = ser_take_c && amo_active_c && amo_hit_is_cas;
  assign ser_accept_c = ser_req_valid && ser_ep_req_ready;
  assign ser_owner_c  = ser_hold_valid_q ? ser_owner_q : sq_drain_sel_c;

  // The response being consumed is what ends the device transaction's life.
  logic ser_rsp_consumed;
  assign ser_rsp_consumed = ep_rsp_valid && ep_rsp_ready && ser_dev_out_q;

  always_ff @(posedge clk) begin
    if (rst) begin
      ser_hold_valid_q   <= 1'b0;
      ser_dev_out_q      <= 1'b0;
      ser_hold_dev_q     <= 1'b0;
      ser_hold_is_cas_q      <= 1'b0;
      ser_hold_cas_exp_q     <= {CORE_XLEN{1'b0}};
      ser_hold_cas_exp_hi_q  <= {CORE_XLEN{1'b0}};
      ser_hold_cas_swap_hi_q <= {CORE_XLEN{1'b0}};
      ser_hold_cas_rd_q      <= 5'd0;
      ser_hold_cas_rs2_q     <= 5'd0;
      cas_q_prep_q           <= 2'd0;
      cas_q_pmp_hi_deny_q    <= 1'b0;
      ser_hold_tval_q        <= 64'd0;
      ser_hold_pbmt_q        <= 2'd0;
      ser_hold_pmp_q         <= 4'd0;
      ser_hold_pa_hi_v_q     <= 1'b0;
      ser_hold_pa_hi_dw_q    <= 61'd0;
      dev_txn_ctr_q          <= 32'd0;
      ram_txn_ctr_q          <= 32'd0;
      dev_wait_ctr_q         <= 32'd0;
      dev_hold_ctr_q         <= 32'd0;
    end else begin
      if (ser_take_c) begin
        ser_hold_q          <= ep_req;
        ser_hold_valid_q    <= 1'b1;
        ser_dev_out_q       <= 1'b1;
        ser_hold_is_cas_q   <= cas_take_c;
        ser_hold_cas_exp_q  <= cas_exp_val_c;
        ser_hold_cas_rd_q   <= desc_rd[0];
        ser_hold_cas_rs2_q  <= (cas_q_any_live_q &&
                                (rob_head_index[0] == cas_q_hi_rob_idx_q) &&
                                (rob_head_gen[0] == cas_q_hi_rob_gen_q))
                               ? cas_q_rs2_q : desc_insn[0][24:20];
        cas_q_prep_q        <= (cas_take_c && (ep_req.size == 3'b100)) ? 2'd1 : 2'd0;
        cas_q_pmp_hi_deny_q <= 1'b0;
        // I-045: the architectural tval travels with the held transaction for
        // the same reason its identity and device attribute do -- the queue mux
        // may be presenting a different request by the time the endpoint takes
        // this one.
        ser_hold_tval_q     <= ep_tval_c;
        ser_hold_pbmt_q     <= ep_pbmt_c;
        ser_hold_pmp_q      <= sq_drain_sel_c ? 4'd0 : l0_eff_tlb_pmp_c;
        ser_hold_pa_hi_v_q  <= ep_pa_hi_valid_c;
        ser_hold_pa_hi_dw_q <= ep_pa_hi_dw_c;
        // The PMA attribute of *this* transaction, not of whatever the mux
        // happens to offer after it. An AMO (also serialized) latches 0.
        ser_hold_dev_q   <= ser_is_device_c;
        // The owner travels with the held transaction: the queue that offered
        // it may have moved on (its request was accepted), and by the time the
        // endpoint takes the transaction the mux may be presenting a different
        // request entirely. Recording the owner here and publishing it when the
        // *endpoint* accepts is what keeps a response with the queue it belongs
        // to.
        ser_owner_q      <= sq_drain_sel_c;
      end else if (cas_q_prep_q == 2'd1) begin
        ser_hold_cas_exp_hi_q <= cas_exp_val_c;
        cas_q_prep_q          <= 2'd2;
      end else if ((cas_q_prep_q == 2'd2) && !cas_hi_pmp_wait_c) begin
        ser_hold_cas_swap_hi_q <= cas_exp_val_c;
        cas_q_pmp_hi_deny_q    <= !uc_pmp_allow_c;
        cas_q_prep_q           <= 2'd0;
      end
      if (csr_pmp_or_sec_we_c) begin
        ser_hold_pmp_q <= 4'd0;
      end
      if (ser_hold_valid_q && ser_req_valid && ser_ep_req_ready) begin
`ifdef MOSAIC_CORE_MUTANT_DEV_RETRY
        // NEGATIVE CONTROL: the held device transaction is not released when the
        // endpoint takes it, so the same access is offered again as soon as the
        // endpoint is free -- a transport retry that repeats the side effect.
        // The identity probe then shows one identity twice, which is the
        // card's "a replayed transaction duplicates a side effect".
        ser_hold_valid_q <= 1'b1;
`else
        ser_hold_valid_q  <= 1'b0;
        ser_hold_is_cas_q <= 1'b0;
`endif
      end
      if (ser_dev_out_q && ser_rsp_consumed) begin
        ser_dev_out_q <= 1'b0;
      end
      if (ser_accept_c && ser_out_dev_c) dev_txn_ctr_q <= dev_txn_ctr_q + 32'd1;
      if ((ser_accept_c && !ser_out_dev_c) || nb_ld0_accept_c || nb_ld1_accept_c) begin
        ram_txn_ctr_q <= ram_txn_ctr_q +
                         32'(ser_accept_c && !ser_out_dev_c) +
                         32'(nb_ld0_accept_c) +
                         32'(nb_ld1_accept_c);
      end
      if (ep_req_valid && ser_is_device_c && !ser_nonspec_c && !ser_hold_valid_q &&
          !ser_dev_out_q) begin
        dev_wait_ctr_q <= dev_wait_ctr_q + 32'd1;
      end
      if (ser_hold_valid_q) begin
        dev_hold_ctr_q <= dev_hold_ctr_q + 32'd1;
      end
    end
  end

  assign o_mem_dev_txn  = dev_txn_ctr_q;
  assign o_mem_ram_txn  = ram_txn_ctr_q;
  assign o_mem_dev_wait = dev_wait_ctr_q;
  assign o_mem_dev_hold = dev_hold_ctr_q;
  assign dmem_cpu_owner = dc_mem_req_cpu && !ptw_mem_req_valid &&
                         !iptw_mem_req_valid && !vec_mem_dmem_req_valid_c;
  assign o_mem_dmem_dev = dmem_cpu_owner &&
                          (cas_exec_busy ? ser_hold_dev_q : ep_pipe_txn_dev[dc_mem_req_id[CORE_LSU_PIPE_W-1:0]]);
  assign o_mem_dmem_id = dmem_cpu_owner
                         ? (cas_exec_busy ? cas_id_w : ep_pipe_txn_id[dc_mem_req_id[CORE_LSU_PIPE_W-1:0]])
                         : {CORE_HART_ID, {CORE_UOP_ID_W{1'b0}}};
  assign o_mem_dmem_kind = dmem_cpu_owner
                           ? (cas_exec_busy ? 2'd1 : ep_pipe_txn_kind[dc_mem_req_id[CORE_LSU_PIPE_W-1:0]])
                           : 2'd0;
  assign o_mem_res_valid           = ep_res_valid;
  assign o_mem_res_granule         = ep_res_granule;
  assign o_mem_lr_ctr              = ep_lr_ctr;
  assign o_mem_sc_ok_ctr           = ep_sc_ok_ctr;
  assign o_mem_sc_fail_ctr         = ep_sc_fail_ctr;
  assign o_mem_res_ext_inval_ctr   = ep_res_ext_inval_ctr;
`ifndef SYNTHESIS
  // Debug bundle for CASE=mmio.exactly_once while the device path is brought up:
  //   {31 lq_rsp_valid, 30 sq_rsp_valid, 29 ser_dev_out_q, 28 ser_hold_valid_q,
  //    27 ep_busy, 26 ep_rsp_valid, 25 ep_owner_q, 24 sq_drain_valid,
  //    23 lq_req_valid, 22:0 lq_done_ctr}
  assign o_dbg_mmio = {lq_rsp_valid, sq_rsp_valid, ser_dev_out_q, ser_hold_valid_q,
                       ep_busy, ep_rsp_valid, ep_owner_q, sq_drain_valid, lq_req_valid,
                       lq_done_ctr[22:0]};
`else
  assign o_dbg_mmio = 32'd0;
`endif

  // --------------------------------------------------------------------------
  // The atomic read-modify-write's issue record (I-039)
  // --------------------------------------------------------------------------
  // The one AMO the load queue is carrying. It is written when the load queue
  // accepts the macro and read back, by identity, when the queue offers it; the
  // operation and operand are merged into the endpoint request in the queue mux
  // above. `amo_taken_c` is the cycle the serializer takes the transaction: from
  // then on the fields are latched in `ser_hold_q` and the endpoint, and a second
  // copy here would be a second thing to keep in step.
  assign amo_taken_c = (ser_take_c && amo_active_c) ||
                       (lq_xl_fault_valid && amo_atomic_valid &&
                        mosaic_uop_pkg::uop_id_eq(lq_hold_q.id, amo_atomic_id));

  // Wave 13B-5: Steer serialized Zacas `amocas.{b,h,w,d}` to u_amo's atomic CAS
  // engine while ordinary loads/stores/AMOs/LR/SC continue through u_lsu.
  assign cas_req_valid_c      = ser_req_valid && !ep_pmp_wait_c && ser_hold_valid_q && ser_hold_is_cas_q;
  assign lsu_pool_req_valid_c = ser_req_valid && !ep_pmp_wait_c && ! (ser_hold_valid_q && ser_hold_is_cas_q);
  assign ser_ep_req_ready     = !ep_pmp_wait_c &&
                                ((ser_hold_valid_q && ser_hold_is_cas_q) ? cas_req_ready : lsu_pool_req_ready);

  mosaic_amo_unit u_amo (
      .clk                 (clk),
      .rst                 (rst),
      .alloc_valid_i       (amo_alloc_c),
      .alloc_id_i          (disp_mem_full_id),
      .alloc_op_i          (disp_mem_amo_op),
      .alloc_aq_i          (disp_mem_amo_aq),
      .alloc_rl_i          (disp_mem_amo_rl),
      .alloc_is_amo_i      (disp_mem_is_amo),
      .alloc_is_lr_i       (disp_mem_is_lr),
      .alloc_is_sc_i       (disp_mem_is_sc),
      .alloc_operand_i     (disp_mem_data),
      .taken_i             (amo_taken_c),
      .flush_i             (lq_flush),
      .probe_id_i          ((!sq_drain_valid && lq_tx_valid) ? lq_tx_req.id : lq_req.id),
      .match_o             (amo_hit),
      .op_o                (amo_hit_op),
      .aq_o                (amo_hit_aq),
      .rl_o                (amo_hit_rl),
      .is_amo_o            (amo_hit_is_amo),
      .is_cas_o            (amo_hit_is_cas),
      .is_lr_o             (amo_hit_lr),
      .is_sc_o             (amo_hit_sc),
      .operand_o           (amo_hit_operand),
      .atomic_id_o         (amo_atomic_id),
      .atomic_valid_o      (amo_atomic_valid),
      .held_is_amo_o       (amo_held_is_amo),
      .held_is_sc_o        (amo_held_is_sc),
      .cas_req_valid_i     (cas_req_valid_c),
      .cas_req_ready_o     (cas_req_ready),
      .cas_req_id_i        (ser_req.id),
      .cas_req_addr_i      (ser_req.base + ser_req.imm),
      .cas_req_tval_i      (ser_hold_tval_q),
      .cas_req_size_i      (ser_req.size),
      .cas_req_swap_i      (ser_req.store_data),
      .cas_req_exp_i       (ser_hold_cas_exp_q),
      .cas_q_en_i          (1'b1),
      .cas_req_swap_hi_i   (ser_hold_cas_swap_hi_q),
      .cas_req_exp_hi_i    (ser_hold_cas_exp_hi_q),
      .cas_req_aq_i        (ser_req.aq),
      .cas_req_rl_i        (ser_req.rl),
      .cas_req_pmp_deny_i  (ep_pmp_deny_c || ((ser_req.size == 3'b100) && cas_q_pmp_hi_deny_q)),
      .cas_rsp_valid_o     (cas_rsp_valid),
      .cas_rsp_ready_i     (cas_rsp_ready),
      .cas_rsp_o           (cas_rsp),
      .cas_rsp_data_hi_o   (cas_rsp_data_hi),
      .cas_rsp_is_q_o      (cas_rsp_is_q),
      .cas_mem_req_valid_o (cas_mem_req_valid),
      .cas_mem_req_ready_i (cas_mem_req_ready),
      .cas_mem_req_o       (cas_mem_req),
      .cas_mem_rsp_valid_i (cas_mem_rsp_valid),
      .cas_mem_rsp_ready_o (cas_mem_rsp_ready),
      .cas_mem_rsp_i       (ep_mem_rsp),
      .cas_busy_o          (cas_exec_busy),
      .cas_lock_o          (cas_lock_w),
      .cas_id_o            (cas_id_w),
      .busy_o              (amo_busy)
  );




  // Wave 13B-5: Mux u_amo Zacas CAS engine cleanly with u_lsu (mutually exclusive:
  // Zacas only launches when ordinary_pool_drained && !lsu_pool_busy).
  assign ep_mem_req_valid        = cas_mem_req_valid ? 1'b1 : lsu_pool_mem_req_valid;
  assign ep_mem_req              = cas_mem_req_valid ? cas_mem_req : lsu_pool_mem_req;
  assign ep_mem_req_id           = cas_mem_req_valid ? {CORE_LSU_PIPE_W{1'b0}} : lsu_pool_mem_req_id;
  assign cas_mem_req_ready       = cas_mem_req_valid && ep_mem_req_ready;
  assign lsu_pool_mem_req_ready  = !cas_mem_req_valid && ep_mem_req_ready;
  assign cas_mem_rsp_valid       = cas_exec_busy && ep_mem_rsp_valid;
  assign lsu_pool_mem_rsp_valid  = !cas_exec_busy && ep_mem_rsp_valid;
  assign ep_mem_rsp_ready        = cas_exec_busy ? cas_mem_rsp_ready : lsu_pool_mem_rsp_ready;
  assign ep_rsp_valid            = cas_rsp_valid ? 1'b1 : lsu_pool_rsp_valid;
  assign ep_rsp                  = cas_rsp_valid ? cas_rsp : lsu_pool_rsp;
  assign ep_owner_q              = cas_rsp_valid ? 1'b0 : lsu_pool_owner;
  assign cas_rsp_ready           = cas_rsp_valid && ep_rsp_ready;
  assign lsu_pool_rsp_ready      = !cas_rsp_valid && ep_rsp_ready;
  assign ep_busy                 = lsu_pool_busy || cas_exec_busy || cas_lock_w;
  assign ep_pbmt_q               = cas_exec_busy ? ser_hold_pbmt_q : lsu_pool_pbmt_q;
  logic ptw_res_wr_fire_c;
  assign ptw_res_wr_fire_c       = (ptw_sel_c && ptw_mem_req_ready && ptw_mem_we) ||
                                   (iptw_sel_c && iptw_mem_req_ready && iptw_mem_we);
  // --------------------------------------------------------------------------
  // Wave 27 Phase 27.2 Track 27.2B (Candidate B): Core-Integrated mosaic_wcb
  // Coalesces committed normal cacheable 64B-line stores between st_fifo and
  // L1D Port 0 (CORE_DC_ID_WCB=7), with byte-exact 2-port STLF, strict drain
  // on AMO/LR/SC/fence/MMIO/PBMT!=0/Ztso/exceptions, and 2-stage WCB-first
  // external snoop / pod mode-switch coherence.
  // --------------------------------------------------------------------------
  generate
    if (CORE_WCB_ACT_EN) begin : g_core_wcb
      logic        wcb_st_within_8b_c, wcb_st_ram_ok_c, wcb_st_is_normal_c, wcb_st_is_strict_c;
      logic [63:0] wcb_enq_data_c;
      logic [7:0]  wcb_enq_be_c;
      logic        wcb_ld0_within_8b_c, wcb_ld1_within_8b_c;
      logic        wcb_ld0_snoop_v_c, wcb_ld1_snoop_v_c;
      logic [7:0]  wcb_ld0_be_c, wcb_ld1_be_c;
      logic        wcb_ld0_cross_blk_c, wcb_ld0_strict_c;
      logic        wcb_ld0_fwd_base_ok_c, wcb_ld1_fwd_base_ok_c;
      logic [63:0] wcb_fwd0_shift_c, wcb_fwd1_shift_c;
      logic [63:0] wcb_fwd0_ext_c, wcb_fwd1_ext_c;
      logic        wcb_has_dirty_c, wcb_drain_hint_c, wcb_drain_urgent_eff_c;
      logic        wcb_ld_prio_yield_c;
      logic        raw_ext_snoop_v_c, raw_snoop_all_c;
      logic [63:0] raw_ext_snoop_pa_c;
      logic        wcb_ext_snoop_in_v_c, wcb_raw_ext_hit_c, wcb_ext_pend_still_c;
      logic [63:0] wcb_ext_snoop_in_pa_c;
      logic        wcb_rel_snoop_all_c, wcb_rel_ext_snoop_c;
      logic        wcb_admit_hold_q;
      /* verilator lint_off UNUSEDSIGNAL */
      logic        wcb_unused_line_v, wcb_unused_line_full, wcb_unused_line_ncio, wcb_unused_line_aqrl;
      logic [57:0] wcb_unused_line_pa;
      logic [511:0] wcb_unused_line_data;
      logic [63:0] wcb_unused_line_be;
      logic        wcb_unused_beat_last, wcb_unused_beat_full, wcb_unused_beat_ncio, wcb_unused_beat_aqrl;
      logic [31:0] wcb_unused_coal_ctr, wcb_unused_full_ctr;
      /* verilator lint_on UNUSEDSIGNAL */

      assign sq_inflight_eff_c = sq_inflight && !wcb_ack_valid_q;
      assign wcb_has_dirty_c   = !wcb_empty_c || wcb_dc_inflight_q;
      assign wcb_busy_c        = !wcb_empty_c || wcb_dc_inflight_q || wcb_ack_valid_q ||
                                 (wcb_pf_inflight_cnt_q != 4'd0);

      assign wcb_st_within_8b_c = ({1'b0, sq_drain_pa_c[2:0]} + (4'd1 << sq_drain_req.size[1:0])) <= 4'd8;
      assign wcb_st_ram_ok_c    = mosaic_cfg_pkg::mosaic_pa_is_ram(sq_drain_pa_c) &&
                                  mosaic_cfg_pkg::mosaic_pa_is_ram(sq_drain_pa_c +
                                    (64'd1 << sq_drain_req.size[1:0]) - 64'd1) &&
                                  mosaic_cfg_pkg::mosaic_pa_cacheable(sq_drain_pa_c) &&
                                  mosaic_cfg_pkg::mosaic_pa_normal(sq_drain_pa_c) &&
                                  !mosaic_uop_pkg::is_device_addr(sq_drain_pa_c);
      assign wcb_st_is_normal_c = cache_en_i && !ztso_en_c && !sq_drain_ztso_c &&
                                  !sq_drain_pa_hi_v_c &&
                                  !sq_drain_req.size[2] &&
                                  !sq_drain_req.is_amo && !sq_drain_req.is_lr && !sq_drain_req.is_sc &&
                                  !sq_drain_aq_c && !sq_drain_rl_c &&
                                  !sq_drain_req.aq && !sq_drain_req.rl &&
                                  (st_fifo_pbmt[st_fifo_head_q] == 2'd0) &&
                                  wcb_st_within_8b_c && wcb_st_ram_ok_c &&
                                  !ser_hold_valid_q && !ser_dev_out_q &&
                                  !wcb_ack_valid_q;
      assign wcb_st_is_strict_c = sq_drain_valid && !wcb_st_is_normal_c;
      assign wcb_enq_elig_c     = wcb_st_is_normal_c &&
                                  !wcb_drain_all_c && !wcb_snoop_all_pend_q && !wcb_ext_snoop_pend_q;
      assign wcb_enq_data_c     = sq_drain_req.store_data << {sq_drain_pa_c[2:0], 3'b000};
      assign wcb_enq_be_c       = mosaic_uop_pkg::expected_wstrb(sq_drain_req.size, sq_drain_pa_c[2:0]);
      assign wcb_enq_valid_c    = sq_drain_valid && wcb_enq_elig_c;
      assign wcb_enq_fire_c     = wcb_enq_valid_c && wcb_enq_ready_c;
      assign wcb_st_strict_wait_c = sq_drain_valid && !wcb_enq_elig_c && wcb_has_dirty_c;

      // Younger-load snoop & byte-exact STLF (Port 0 = lq_tx, Port 1 = lq_req2)
      assign wcb_ld0_be_c        = mosaic_uop_pkg::expected_wstrb(lq_tx_req.size, uc_l0_pa_c[2:0]);
      assign wcb_ld0_within_8b_c = ({1'b0, uc_l0_pa_c[2:0]} + (4'd1 << lq_tx_req.size[1:0])) <= 4'd8;
      assign wcb_ld0_snoop_v_c   = lq_tx_valid && !lq_tx_req.we && !lq_tx_req.size[2] && wcb_ld0_within_8b_c;
      assign wcb_ld1_be_c        = mosaic_uop_pkg::expected_wstrb(lq_req2.size, uc_l0_pa2_c[2:0]);
      assign wcb_ld1_within_8b_c = ({1'b0, uc_l0_pa2_c[2:0]} + (4'd1 << lq_req2.size[1:0])) <= 4'd8;
      assign wcb_ld1_snoop_v_c   = CORE_DUAL_MEM && lq_req2_valid && !lq_req2.we &&
                                   !lq_req2.size[2] && wcb_ld1_within_8b_c;

      assign wcb_inflight_ld0_ov_c = wcb_dc_inflight_q && lq_tx_valid && !lq_tx_req.we &&
                                     (wcb_dc_inflight_pa_q[63:3] == uc_l0_pa_c[63:3]) &&
                                     ((wcb_dc_inflight_be_q & wcb_ld0_be_c) != 8'h00);
      assign wcb_inflight_ld1_ov_c = CORE_DUAL_MEM && wcb_dc_inflight_q && lq_req2_valid && !lq_req2.we &&
                                     (wcb_dc_inflight_pa_q[63:3] == uc_l0_pa2_c[63:3]) &&
                                     ((wcb_dc_inflight_be_q & wcb_ld1_be_c) != 8'h00);

      assign wcb_ld0_cross_blk_c = lq_tx_valid && !lq_tx_req.we && !lq_tx_req.size[2] &&
                                   !wcb_ld0_within_8b_c && wcb_has_dirty_c;
      assign wcb_ld0_strict_c    = lq_tx_valid && !lq_tx_req.we &&
                                   (amo_active_c ||
                                    (amo_atomic_valid && mosaic_uop_pkg::uop_id_eq(lq_tx_req.id, amo_atomic_id)) ||
                                    lq_tx_req.is_amo || lq_tx_req.is_lr || lq_tx_req.is_sc ||
                                    lq_tx_req.aq || lq_tx_req.rl || lq_req_ztso_w ||
                                    (lq_tx_pbmt_c != 2'd0) ||
                                    mosaic_uop_pkg::is_device_addr(lq_tx_pa_c));

      assign wcb_ld0_fwd_base_ok_c = wcb_ld0_snoop_v_c && wcb_ld0_full_fwd_c && !wcb_inflight_ld0_ov_c &&
                                     cache_en_i && !ztso_en_c && !lq_req_ztso_w && !lq_st_aq_block_c &&
                                     !(wcb_st_is_strict_c && wcb_has_dirty_c) &&
                                     !lq_flush && !lq_hold_pflush_c &&
                                     !(br_rec_fire_c && CoreRobIsYounger(lq_tx_req.id.rob_index, rob_head_index[0], br_rec_keep_cnt_c)) &&
                                     !amo_active_c &&
                                     !(amo_atomic_valid && mosaic_uop_pkg::uop_id_eq(lq_tx_req.id, amo_atomic_id)) &&
                                     !lq_tx_req.is_amo && !lq_tx_req.is_lr && !lq_tx_req.is_sc &&
                                     !lq_tx_req.aq && !lq_tx_req.rl &&
                                     (lq_tx_pbmt_c == 2'd0) &&
                                     !ser_hold_valid_q && !ser_dev_out_q && !dcache_flush &&
                                     !(fp_state_dep_mem[lq_tx_req.id.rob_index] && fp_load_state_off_c) &&
                                     uc_l0_pmp_allow &&
                                     !st_fifo_ld_overlap_c &&
                                     !(sq_inflight_eff_c &&
                                       (sq_inflight_cmo_q || sq_inflight_cross_q ||
                                        pa_byte_overlap(sq_inflight_pa_q, sq_inflight_size_q,
                                                        uc_l0_pa_c, lq_tx_req.size))) &&
                                     mosaic_cfg_pkg::mosaic_pa_is_ram(uc_l0_pa_c) &&
                                     mosaic_cfg_pkg::mosaic_pa_is_ram(uc_l0_pa_c + uc_l0_size_bytes_c - 64'd1) &&
                                     mosaic_cfg_pkg::mosaic_pa_cacheable(uc_l0_pa_c) &&
                                     mosaic_cfg_pkg::mosaic_pa_normal(uc_l0_pa_c) &&
                                     !mosaic_uop_pkg::is_device_addr(uc_l0_pa_c);

      assign wcb_ld1_fwd_base_ok_c = wcb_ld1_snoop_v_c && wcb_ld1_full_fwd_c && !wcb_inflight_ld1_ov_c &&
                                     cache_en_i && !ztso_en_c && !lq_req2_ztso_w && !lq2_st_aq_block_c &&
                                     !(wcb_st_is_strict_c && wcb_has_dirty_c) &&
                                     !lq_flush &&
                                     !(br_rec_fire_c && CoreRobIsYounger(lq_req2.id.rob_index, rob_head_index[0], br_rec_keep_cnt_c)) &&
                                     !csr_v && !csr_v_xl &&
`ifdef MOSAIC_PMP_MUTANT_M_MODE_ENFORCED
                                     (!xlate_active_c && !CORE_HAS_PMP) &&
`else
                                     ((!xlate_active_c && !fe_lbuf_pmp_any_en_c &&
                                       (!CORE_HAS_PMP || (eff_priv_c == mosaic_csr_pkg::MOSAIC_PRIV_M))) ||
                                      lq_udtlb_ld1_ok_c) &&
`endif
                                     !h_guest_mem[lq_req2.id.rob_index] &&
                                     !amo_active_c &&
                                     !(amo_atomic_valid && mosaic_uop_pkg::uop_id_eq(lq_req2.id, amo_atomic_id)) &&
                                     !lq_req2.is_amo && !lq_req2.is_lr && !lq_req2.is_sc &&
                                     !lq_req2.aq && !lq_req2.rl &&
                                     !ser_hold_valid_q && !ser_dev_out_q && !dcache_flush &&
                                     !(fp_state_dep_mem[lq_req2.id.rob_index] && fp_load_state_off_c) &&
                                     !st_fifo_ld2_overlap_c &&
                                     !(sq_inflight_eff_c &&
                                       (sq_inflight_cmo_q || sq_inflight_cross_q ||
                                        pa_byte_overlap(sq_inflight_pa_q, sq_inflight_size_q,
                                                        uc_l0_pa2_c, lq_req2.size))) &&
                                     mosaic_cfg_pkg::mosaic_pa_is_ram(uc_l0_pa2_c) &&
                                     mosaic_cfg_pkg::mosaic_pa_is_ram(uc_l0_pa2_c + uc_l0_size2_bytes_c - 64'd1) &&
                                     mosaic_cfg_pkg::mosaic_pa_cacheable(uc_l0_pa2_c) &&
                                     mosaic_cfg_pkg::mosaic_pa_normal(uc_l0_pa2_c) &&
                                     !mosaic_uop_pkg::is_device_addr(uc_l0_pa2_c);

      assign wcb_fwd0_fire_c = wcb_ld0_fwd_base_ok_c && (!wcb_fwd0_valid_q || wcb_fwd0_consumed_c);
      assign wcb_fwd1_fire_c = wcb_ld1_fwd_base_ok_c && (!wcb_fwd1_valid_q || wcb_fwd1_consumed_c);

      assign wcb_ld0_block_c = wcb_ld0_hit_word_c || wcb_inflight_ld0_ov_c ||
                               wcb_ld0_cross_blk_c || (wcb_has_dirty_c && wcb_ld0_strict_c);
      assign wcb_ld1_block_c = wcb_ld1_hit_word_c || wcb_inflight_ld1_ov_c ||
                               (wcb_has_dirty_c && lq_req2_ztso_w);

      // 2-Stage WCB-First External Snoop / Pod Mode-Switch Coherence
      assign raw_ext_snoop_v_c  = ext_write_valid || w22_dmem_wr_inv_c;
      assign raw_ext_snoop_pa_c = ext_write_valid ? ext_write_addr : w22_dmem_wr_pa_c;
      assign raw_snoop_all_c    = loc_snoop_all_i || (ext_write_valid && w22_dmem_wr_inv_c);
      assign wcb_ext_snoop_in_v_c  = raw_ext_snoop_v_c || wcb_ext_snoop_pend_q;
      assign wcb_ext_snoop_in_pa_c = wcb_ext_snoop_pend_q ? wcb_ext_snoop_pa_q : raw_ext_snoop_pa_c;

      assign wcb_raw_ext_hit_c = wcb_ext_snoop_hit_c ||
                                 (wcb_dc_inflight_q && (wcb_dc_inflight_pa_q[63:6] == raw_ext_snoop_pa_c[63:6]));
      assign wcb_ext_pend_still_c = wcb_ext_snoop_hit_c ||
                                    (wcb_dc_inflight_q && (wcb_dc_inflight_pa_q[63:6] == wcb_ext_snoop_pa_q[63:6]));

      assign wcb_rel_snoop_all_c  = wcb_snoop_all_pend_q && !wcb_has_dirty_c && !raw_snoop_all_c;
      assign wcb_rel_ext_snoop_c  = wcb_ext_snoop_pend_q && !wcb_ext_pend_still_c &&
                                    !raw_snoop_all_c && !wcb_snoop_all_pend_q;
      assign dc_snoop_all_eff_c   = wcb_rel_snoop_all_c ||
                                    (raw_snoop_all_c && !wcb_has_dirty_c && !wcb_snoop_all_pend_q && !wcb_ext_snoop_pend_q);
      assign dc_snoop_valid_eff_c = wcb_rel_ext_snoop_c ||
                                    (raw_ext_snoop_v_c && !raw_snoop_all_c && !wcb_snoop_all_pend_q &&
                                     !wcb_ext_snoop_pend_q && !wcb_raw_ext_hit_c);
      assign dc_snoop_pa_eff_c    = wcb_rel_ext_snoop_c ? wcb_ext_snoop_pa_q : raw_ext_snoop_pa_c;
      assign o_coh_snoop_busy     = dc_snoop_busy_w || wcb_snoop_all_pend_q || wcb_ext_snoop_pend_q;

      assign wcb_drain_all_c = fence_like_q || sys_priv_wr_q || csr_pmp_or_sec_we_c ||
                               dcache_flush || cvm_smc_drain_wcb_w ||
                               ptw_raw_dmem_want_c || ztso_en_c ||
                               wcb_admit_hold_q || !cache_en_i ||
                               wcb_snoop_all_pend_q || raw_snoop_all_c ||
                               ser_hold_valid_q || ser_dev_out_q ||
                               vec_mem_req_valid || amo_atomic_valid ||
                               wcb_st_is_strict_c ||
                               wcb_ld0_cross_blk_c || wcb_ld0_strict_c ||
                               (CORE_DUAL_MEM && lq_req2_valid && lq_req2_ztso_w) ||
                               (wcb_ld0_hit_word_c && wcb_ld0_full_fwd_c && !wcb_ld0_fwd_base_ok_c &&
                                !st_fifo_ld_overlap_c && !sq_inflight_eff_c && !wcb_inflight_ld0_ov_c &&
                                !lq_flush && !lq_hold_pflush_c) ||
                               trap_decision;
      assign wcb_drain_hint_c = (wcb_cnt_c >= 3'd2) || sq_drain_urgent_c;

      mosaic_wcb #(
          .WCB_ENTRIES   (CORE_WCB_N),
          .PA_W          (64),
          .BEAT_DRAIN_EN (1'b1),
          .LINE_WORDS    (8),
          .IDLE_THRESH   (4)
      ) u_core_wcb (
          .clk                       (clk),
          .rst                       (rst),
          .enq_valid_i               (wcb_enq_valid_c),
          .enq_ready_o               (wcb_enq_ready_c),
          .enq_pa_i                  (sq_drain_pa_c),
          .enq_data_i                (wcb_enq_data_c),
          .enq_be_i                  (wcb_enq_be_c),
          .enq_is_nc_io_i            (1'b0),
          .enq_is_aq_rl_i            (1'b0),
          .enq_ztso_i                (sq_drain_ztso_c || ztso_en_c),
          .idle_drain_en_i           (1'b1),
          .drain_hint_i              (wcb_drain_hint_c),
          .ld_snoop_valid_i          (wcb_ld0_snoop_v_c),
          .ld_snoop_pa_i             (uc_l0_pa_c),
          .ld_snoop_be_i             (wcb_ld0_be_c),
          .ld_snoop_hit_line_o       (wcb_ld0_hit_line_c),
          .ld_snoop_hit_word_o       (wcb_ld0_hit_word_c),
          .ld_snoop_full_fwd_o       (wcb_ld0_full_fwd_c),
          .ld_snoop_fwd_data_o       (wcb_ld0_fwd_data_c),
          .ld_snoop_partial_hazard_o (wcb_ld0_partial_haz_c),
          .ext_snoop_valid_i         (wcb_ext_snoop_in_v_c),
          .ext_snoop_pa_i            (wcb_ext_snoop_in_pa_c),
          .ext_snoop_hit_o           (wcb_ext_snoop_hit_c),
          .drain_all_i               (wcb_drain_all_c),
          .drain_line_valid_o        (wcb_unused_line_v),
          .drain_line_ready_i        (1'b0),
          .drain_line_pa_o           (wcb_unused_line_pa),
          .drain_line_data_o         (wcb_unused_line_data),
          .drain_line_be_o           (wcb_unused_line_be),
          .drain_line_full_o         (wcb_unused_line_full),
          .drain_line_nc_io_o        (wcb_unused_line_ncio),
          .drain_line_aq_rl_o        (wcb_unused_line_aqrl),
          .drain_beat_valid_o        (wcb_drain_beat_valid_c),
          .drain_beat_ready_i        (wcb_drain_beat_ready_c),
          .drain_beat_pa_o           (wcb_drain_beat_pa_c),
          .drain_beat_data_o         (wcb_drain_beat_data_c),
          .drain_beat_be_o           (wcb_drain_beat_be_c),
          .drain_beat_last_o         (wcb_unused_beat_last),
          .drain_beat_full_line_o    (wcb_unused_beat_full),
          .drain_beat_nc_io_o        (wcb_unused_beat_ncio),
          .drain_beat_aq_rl_o        (wcb_unused_beat_aqrl),
          .wcb_empty_o               (wcb_empty_c),
          .wcb_full_o                (wcb_full_c),
          .wcb_cnt_o                 (wcb_cnt_c),
          .o_coalesce_ctr            (wcb_unused_coal_ctr),
          .o_full_line_drain_ctr     (wcb_unused_full_ctr),
          .drain_beat_sel_i          (2'b11),
          .ld_snoop2_valid_i         (wcb_ld1_snoop_v_c),
          .ld_snoop2_pa_i            (uc_l0_pa2_c),
          .ld_snoop2_be_i            (wcb_ld1_be_c),
          .ld_snoop2_hit_line_o      (wcb_ld1_hit_line_c),
          .ld_snoop2_hit_word_o      (wcb_ld1_hit_word_c),
          .ld_snoop2_full_fwd_o      (wcb_ld1_full_fwd_c),
          .ld_snoop2_fwd_data_o      (wcb_ld1_fwd_data_c),
          .ld_snoop2_partial_hazard_o(wcb_ld1_partial_haz_c),
          .wcb_line_valid_o          (wcb_line_valid_c),
          .wcb_line_tag_flat_o       (wcb_line_tag_flat_c),
          .wcb_drain_urgent_o        (wcb_drain_urgent_c)
      );

      // Demand-load & conflict-aware Port 0 drain arbitration for WCB beats
      assign wcb_drain_urgent_eff_c = wcb_drain_urgent_c ||
                                      (wcb_full_c && (!lq_tx_is_near_head_c || (st_fifo_cnt_q >= CORE_SQ_CNT_W'(8)))) ||
                                      wcb_drain_all_c ||
                                      wcb_snoop_all_pend_q || wcb_ext_snoop_pend_q ||
                                      wcb_ext_snoop_hit_c || sq_drain_urgent_c;
      assign wcb_ld_prio_yield_c    = !wcb_drain_urgent_eff_c &&
                                      ((nb_ld0_elig_c &&
                                        ((wcb_drain_beat_pa_c[6] == uc_l0_pa_c[6]) ||
                                         (nb_ld1_elig_c &&
                                          (!W27_CONFLICT_ST_ARB_EN || lq_req2_is_near_head_c || (wcb_cnt_c < 3'd3))))) ||
                                       (!nb_ld0_elig_c && nb_ld1_elig_c &&
                                        (wcb_drain_beat_pa_c[6] == uc_l0_pa2_c[6]) &&
                                        (!W27_CONFLICT_ST_ARB_EN || lq_req2_is_near_head_c || (wcb_cnt_c < 3'd3))));
      assign wcb_dc_want_p0_c       = cache_en_i && wcb_drain_beat_valid_c &&
                                      !ep_mem_req_valid && !vec_mem_dc_want_p0_c &&
                                      !dcache_flush && !dcache_inv_valid &&
                                      (!wcb_dc_inflight_q || wcb_dc_rsp_valid_c) &&
                                      !wcb_ld_prio_yield_c;

      // Idle-Port-1 store-line prefetch picker for queued WCB lines (store-miss MLP)
      always_comb begin : comb_wcb_pf_pick
        wcb_pf_pick_valid_c = 1'b0;
        wcb_pf_pick_idx_c   = 2'd0;
        wcb_pf_req_addr_c   = 64'd0;
        for (int unsigned e = 0; e < CORE_WCB_N; e++) begin
          logic [57:0] e_tag_v;
          e_tag_v = wcb_line_tag_flat_c[e * CORE_WCB_TAG_W +: CORE_WCB_TAG_W];
          if (!wcb_pf_pick_valid_c && wcb_line_valid_c[e] && !wcb_pf_sent_q[e] &&
              !(wcb_drain_beat_valid_c && (e_tag_v == wcb_drain_beat_pa_c[63:6])) &&
              !(wcb_dc_inflight_q && (e_tag_v == wcb_dc_inflight_pa_q[63:6]))) begin
            wcb_pf_pick_valid_c = 1'b1;
            wcb_pf_pick_idx_c   = 2'(e);
            wcb_pf_req_addr_c   = {e_tag_v, 6'd0};
          end
        end
      end

      // Lane-0 shift + sign/zero extension for WCB byte-exact STLF responses
      always_comb begin : comb_wcb_fwd_ext
        wcb_fwd0_shift_c = wcb_ld0_fwd_data_c >> {uc_l0_pa_c[2:0], 3'b000};
        wcb_fwd1_shift_c = wcb_ld1_fwd_data_c >> {uc_l0_pa2_c[2:0], 3'b000};
        case (lq_tx_req.size[1:0])
          2'd0:    wcb_fwd0_ext_c = lq_tx_req.signed_ ? {{56{wcb_fwd0_shift_c[7]}},  wcb_fwd0_shift_c[7:0]}
                                                      : {56'd0, wcb_fwd0_shift_c[7:0]};
          2'd1:    wcb_fwd0_ext_c = lq_tx_req.signed_ ? {{48{wcb_fwd0_shift_c[15]}}, wcb_fwd0_shift_c[15:0]}
                                                      : {48'd0, wcb_fwd0_shift_c[15:0]};
          2'd2:    wcb_fwd0_ext_c = lq_tx_req.signed_ ? {{32{wcb_fwd0_shift_c[31]}}, wcb_fwd0_shift_c[31:0]}
                                                      : {32'd0, wcb_fwd0_shift_c[31:0]};
          default: wcb_fwd0_ext_c = wcb_fwd0_shift_c;
        endcase
        case (lq_req2.size[1:0])
          2'd0:    wcb_fwd1_ext_c = lq_req2.signed_ ? {{56{wcb_fwd1_shift_c[7]}},  wcb_fwd1_shift_c[7:0]}
                                                    : {56'd0, wcb_fwd1_shift_c[7:0]};
          2'd1:    wcb_fwd1_ext_c = lq_req2.signed_ ? {{48{wcb_fwd1_shift_c[15]}}, wcb_fwd1_shift_c[15:0]}
                                                    : {48'd0, wcb_fwd1_shift_c[15:0]};
          2'd2:    wcb_fwd1_ext_c = lq_req2.signed_ ? {{32{wcb_fwd1_shift_c[31]}}, wcb_fwd1_shift_c[31:0]}
                                                    : {32'd0, wcb_fwd1_shift_c[31:0]};
          default: wcb_fwd1_ext_c = wcb_fwd1_shift_c;
        endcase
        wcb_ack_rsp_c    = '0;
        wcb_ack_rsp_c.id = wcb_ack_id_q;
      end

      always_ff @(posedge clk) begin : ff_wcb_ctrl
        if (rst) begin
          wcb_ack_valid_q       <= 1'b0;
          wcb_ack_id_q          <= '0;
          wcb_dc_inflight_q     <= 1'b0;
          wcb_dc_inflight_pa_q  <= 64'd0;
          wcb_dc_inflight_be_q  <= 8'h00;
          wcb_snoop_all_pend_q  <= 1'b0;
          wcb_ext_snoop_pend_q  <= 1'b0;
          wcb_ext_snoop_pa_q    <= 64'd0;
          wcb_pf_sent_q         <= '0;
          wcb_pf_inflight_cnt_q <= 4'd0;
          wcb_admit_hold_q      <= 1'b0;
        end else begin
          wcb_admit_hold_q <= ext_admit_hold_i;
          if (wcb_enq_fire_c) begin
            wcb_ack_valid_q <= 1'b1;
            wcb_ack_id_q    <= sq_drain_req.id;
          end else if (wcb_ack_valid_q && sq_rsp_ready) begin
            wcb_ack_valid_q <= 1'b0;
          end

          if (wcb_dc_beat_fire_c) begin
            wcb_dc_inflight_q    <= 1'b1;
            wcb_dc_inflight_pa_q <= wcb_drain_beat_pa_c;
            wcb_dc_inflight_be_q <= wcb_drain_beat_be_c;
          end else if (wcb_dc_rsp_valid_c) begin
            wcb_dc_inflight_q    <= 1'b0;
            wcb_dc_inflight_be_q <= 8'h00;
          end

          // 2-Stage WCB-First Snoop FSM
          if (raw_snoop_all_c) begin
            if (wcb_has_dirty_c || wcb_snoop_all_pend_q || wcb_ext_snoop_pend_q) begin
              wcb_snoop_all_pend_q <= 1'b1;
              wcb_ext_snoop_pend_q <= 1'b0;
            end
          end else if (wcb_rel_snoop_all_c) begin
            wcb_snoop_all_pend_q <= 1'b0;
          end else if (raw_ext_snoop_v_c && !wcb_snoop_all_pend_q) begin
            if (wcb_ext_snoop_pend_q && (wcb_ext_snoop_pa_q[63:6] != raw_ext_snoop_pa_c[63:6])) begin
              wcb_snoop_all_pend_q <= 1'b1;
              wcb_ext_snoop_pend_q <= 1'b0;
            end else if (!wcb_ext_snoop_pend_q && wcb_raw_ext_hit_c) begin
              wcb_ext_snoop_pend_q <= 1'b1;
              wcb_ext_snoop_pa_q   <= raw_ext_snoop_pa_c;
            end else if (wcb_rel_ext_snoop_c) begin
              wcb_ext_snoop_pend_q <= 1'b0;
            end
          end else if (wcb_rel_ext_snoop_c) begin
            wcb_ext_snoop_pend_q <= 1'b0;
          end

          // WCB store-line prefetch tracking
          for (int unsigned e = 0; e < CORE_WCB_N; e++) begin
            if (!wcb_line_valid_c[e]) begin
              wcb_pf_sent_q[e] <= 1'b0;
            end else if ((wcb_pf_want_p1_c && dc_cpu_req2_ready && (wcb_pf_pick_idx_c == 2'(e))) ||
                         (wcb_dc_beat_fire_c &&
                          (wcb_line_tag_flat_c[e * CORE_WCB_TAG_W +: CORE_WCB_TAG_W] == wcb_drain_beat_pa_c[63:6]))) begin
              wcb_pf_sent_q[e] <= 1'b1;
            end
          end
          begin
            logic [3:0] pf_inc_v, pf_dec_v;
            pf_inc_v = 4'(wcb_pf_want_p1_c && dc_cpu_req2_ready);
            pf_dec_v = (wcb_pf_inflight_cnt_q != 4'd0)
                     ? (4'(dc_cpu_rsp_is_pf_c) + 4'(dc_cpu_rsp2_is_pf_c))
                     : 4'd0;
            if ((wcb_pf_inflight_cnt_q + pf_inc_v) >= pf_dec_v) begin
              wcb_pf_inflight_cnt_q <= wcb_pf_inflight_cnt_q + pf_inc_v - pf_dec_v;
            end else begin
              wcb_pf_inflight_cnt_q <= 4'd0;
            end
          end
        end
      end

      always_ff @(posedge clk) begin : ff_wcb_fwd0
        if (rst || lq_flush) begin
          wcb_fwd0_valid_q <= 1'b0;
          wcb_fwd0_rsp_q   <= '0;
        end else begin
          if (wcb_fwd0_valid_q &&
              (wcb_fwd0_consumed_c ||
               (br_rec_fire_c && CoreRobIsYounger(wcb_fwd0_rsp_q.id.rob_index, rob_head_index[0], br_rec_keep_cnt_c)))) begin
            wcb_fwd0_valid_q <= 1'b0;
          end
          if (wcb_fwd0_fire_c) begin
            wcb_fwd0_valid_q     <= 1'b1;
            wcb_fwd0_rsp_q.id    <= lq_tx_req.id;
            wcb_fwd0_rsp_q.fault <= 1'b0;
            wcb_fwd0_rsp_q.cause <= 64'd0;
            wcb_fwd0_rsp_q.tval  <= 64'd0;
            wcb_fwd0_rsp_q.data  <= wcb_fwd0_ext_c;
          end
        end
      end

      always_ff @(posedge clk) begin : ff_wcb_fwd1
        if (rst || lq_flush) begin
          wcb_fwd1_valid_q <= 1'b0;
          wcb_fwd1_rsp_q   <= '0;
        end else begin
          if (wcb_fwd1_valid_q &&
              (wcb_fwd1_consumed_c ||
               (br_rec_fire_c && CoreRobIsYounger(wcb_fwd1_rsp_q.id.rob_index, rob_head_index[0], br_rec_keep_cnt_c)))) begin
            wcb_fwd1_valid_q <= 1'b0;
          end
          if (wcb_fwd1_fire_c) begin
            wcb_fwd1_valid_q     <= 1'b1;
            wcb_fwd1_rsp_q.id    <= lq_req2.id;
            wcb_fwd1_rsp_q.fault <= 1'b0;
            wcb_fwd1_rsp_q.cause <= 64'd0;
            wcb_fwd1_rsp_q.tval  <= 64'd0;
            wcb_fwd1_rsp_q.data  <= wcb_fwd1_ext_c;
          end
        end
      end
    end else begin : g_no_core_wcb
      assign sq_inflight_eff_c      = sq_inflight;
      assign wcb_empty_c            = 1'b1;
      assign wcb_full_c             = 1'b0;
      assign wcb_drain_urgent_c     = 1'b0;
      assign wcb_cnt_c              = 3'd0;
      assign wcb_line_valid_c       = '0;
      assign wcb_line_tag_flat_c    = '0;
      assign wcb_enq_elig_c         = 1'b0;
      assign wcb_enq_valid_c        = 1'b0;
      assign wcb_enq_ready_c        = 1'b0;
      assign wcb_enq_fire_c         = 1'b0;
      assign wcb_ack_valid_q        = 1'b0;
      assign wcb_ack_id_q           = '0;
      assign wcb_ack_rsp_c          = '0;
      assign wcb_drain_beat_valid_c = 1'b0;
      assign wcb_drain_beat_pa_c    = 64'd0;
      assign wcb_drain_beat_data_c  = 64'd0;
      assign wcb_drain_beat_be_c    = 8'h00;
      assign wcb_dc_want_p0_c       = 1'b0;
      assign wcb_dc_inflight_q      = 1'b0;
      assign wcb_dc_inflight_pa_q   = 64'd0;
      assign wcb_dc_inflight_be_q   = 8'h00;
      assign wcb_ld0_hit_line_c     = 1'b0;
      assign wcb_ld0_hit_word_c     = 1'b0;
      assign wcb_ld0_full_fwd_c     = 1'b0;
      assign wcb_ld0_partial_haz_c  = 1'b0;
      assign wcb_ld0_fwd_data_c     = 64'd0;
      assign wcb_ld1_hit_line_c     = 1'b0;
      assign wcb_ld1_hit_word_c     = 1'b0;
      assign wcb_ld1_full_fwd_c     = 1'b0;
      assign wcb_ld1_partial_haz_c  = 1'b0;
      assign wcb_ld1_fwd_data_c     = 64'd0;
      assign wcb_inflight_ld0_ov_c  = 1'b0;
      assign wcb_inflight_ld1_ov_c  = 1'b0;
      assign wcb_ld0_block_c        = 1'b0;
      assign wcb_ld1_block_c        = 1'b0;
      assign wcb_fwd0_fire_c        = 1'b0;
      assign wcb_fwd1_fire_c        = 1'b0;
      assign wcb_fwd0_valid_q       = 1'b0;
      assign wcb_fwd1_valid_q       = 1'b0;
      assign wcb_fwd0_rsp_q         = '0;
      assign wcb_fwd1_rsp_q         = '0;
      assign wcb_snoop_all_pend_q   = 1'b0;
      assign wcb_ext_snoop_pend_q   = 1'b0;
      assign wcb_ext_snoop_pa_q     = 64'd0;
      assign wcb_ext_snoop_hit_c    = 1'b0;
      assign wcb_drain_all_c        = 1'b0;
      assign wcb_st_strict_wait_c   = 1'b0;
      assign wcb_busy_c             = 1'b0;
      assign wcb_pf_req_addr_c      = 64'd0;
      assign wcb_pf_inflight_cnt_q  = 4'd0;
      assign wcb_pf_sent_q          = '0;
      assign wcb_pf_pick_idx_c      = 2'd0;
      assign wcb_pf_pick_valid_c    = 1'b0;
      assign dc_snoop_valid_eff_c   = ext_write_valid || w22_dmem_wr_inv_c;
      assign dc_snoop_pa_eff_c      = ext_write_valid ? ext_write_addr : w22_dmem_wr_pa_c;
      assign dc_snoop_all_eff_c     = loc_snoop_all_i || (ext_write_valid && w22_dmem_wr_inv_c);
      assign o_coh_snoop_busy       = dc_snoop_busy_w;
    end
  endgenerate

  assign res_own_write_valid     = (cas_mem_req_valid && cas_mem_req.we) ||
                                   lsu_pool_res_own_wr_valid || ptw_res_wr_fire_c || wcb_enq_fire_c;
  assign res_own_write_addr      = ptw_res_wr_fire_c
                                   ? ((ptw_sel_c && ptw_mem_req_ready && ptw_mem_we) ? ptw_mem_addr : iptw_mem_addr)
                                   : ((cas_mem_req_valid && cas_mem_req.we)
                                      ? cas_mem_req.addr
                                      : (wcb_enq_fire_c ? sq_drain_pa_c : lsu_pool_res_own_wr_addr));
  assign res_own_write_bytes     = ptw_res_wr_fire_c
                                   ? 4'd8
                                   : ((cas_mem_req_valid && cas_mem_req.we)
                                      ? 4'(mosaic_uop_pkg::size_bytes(cas_mem_req.size))
                                      : (wcb_enq_fire_c
                                         ? 4'(mosaic_uop_pkg::size_bytes(sq_drain_req.size))
                                         : lsu_pool_res_own_wr_bytes));



  // The selected pipe retains its queue owner through actual response drain,
  // including cancelled transactions. No last-accepted scalar owner is used.
  // Wave 10D-3: collision-free 2-slot response mux into u_lq (`rsp_i` + `rsp2_i`).
  // When CORE_L1D_NB_EN==0, nb_rsp0_live_c/nb_rsp1_live_c are 0 and this reduces
  // bit-identically to the legacy mux.
  logic ep_rsp_load_c, uc_l0_rsp_live_c, uc_l0_rsp2_live_c;
  logic wcb_fwd0_live_c, wcb_fwd1_live_c;
  logic slot0_is_wcb0_c, slot0_is_wcb1_c, slot1_is_wcb1_c, slot1_is_wcb0_c;
  assign ep_rsp_load_c    = ep_rsp_valid && !ep_owner_q;
  assign uc_l0_rsp_live_c = uc_l0_rsp_valid_q && !lq_flush;
  assign uc_l0_rsp2_live_c= CORE_DUAL_MEM && uc_l0_rsp2_valid_q && !lq_flush;
  assign wcb_fwd0_live_c  = CORE_WCB_ACT_EN && wcb_fwd0_valid_q && !lq_flush;
  assign wcb_fwd1_live_c  = CORE_WCB_ACT_EN && CORE_DUAL_MEM && wcb_fwd1_valid_q && !lq_flush;

  assign slot0_is_xl_c    = lq_xl_fault_valid;
  assign slot0_is_ep_c    = !slot0_is_xl_c && ep_rsp_load_c;
  assign slot0_is_nb0_c   = CORE_L1D_NB_EN && !slot0_is_xl_c && !slot0_is_ep_c && nb_rsp0_live_c;
  assign slot0_is_l0_c    = !slot0_is_xl_c && !slot0_is_ep_c && !slot0_is_nb0_c && uc_l0_rsp_live_c;
  assign slot0_is_wcb0_c  = CORE_WCB_ACT_EN && !slot0_is_xl_c && !slot0_is_ep_c &&
                            !slot0_is_nb0_c && !slot0_is_l0_c && wcb_fwd0_live_c;
  assign slot0_is_nb1_c   = CORE_L1D_NB_EN && !slot0_is_xl_c && !slot0_is_ep_c &&
                            !slot0_is_nb0_c && !slot0_is_l0_c && !slot0_is_wcb0_c && nb_rsp1_live_c;
  assign slot0_is_wcb1_c  = CORE_WCB_ACT_EN && !slot0_is_xl_c && !slot0_is_ep_c &&
                            !slot0_is_nb0_c && !slot0_is_l0_c && !slot0_is_wcb0_c &&
                            !slot0_is_nb1_c && wcb_fwd1_live_c;

  assign slot1_is_nb1_c   = CORE_DUAL_MEM && CORE_L1D_NB_EN && !slot0_is_nb1_c && nb_rsp1_live_c;
  assign slot1_is_l02_c   = CORE_DUAL_MEM && !slot1_is_nb1_c && uc_l0_rsp2_live_c;
  assign slot1_is_wcb1_c  = CORE_DUAL_MEM && CORE_WCB_ACT_EN && !slot1_is_nb1_c &&
                            !slot1_is_l02_c && !slot0_is_wcb1_c && wcb_fwd1_live_c;
  assign slot1_is_nb0_c   = CORE_DUAL_MEM && CORE_L1D_NB_EN && !slot1_is_nb1_c && !slot1_is_l02_c &&
                            !slot1_is_wcb1_c && !slot0_is_nb0_c && nb_rsp0_live_c;
  assign slot1_is_l0_c    = CORE_DUAL_MEM && CORE_L1D_NB_EN && !slot1_is_nb1_c && !slot1_is_l02_c &&
                            !slot1_is_wcb1_c && !slot1_is_nb0_c && !slot0_is_l0_c && uc_l0_rsp_live_c;
  assign slot1_is_wcb0_c  = CORE_DUAL_MEM && CORE_WCB_ACT_EN && !slot1_is_nb1_c && !slot1_is_l02_c &&
                            !slot1_is_wcb1_c && !slot1_is_nb0_c && !slot1_is_l0_c &&
                            !slot0_is_wcb0_c && wcb_fwd0_live_c;

  assign lq_rsp_valid     = slot0_is_xl_c || slot0_is_ep_c || slot0_is_nb0_c ||
                            slot0_is_l0_c || slot0_is_wcb0_c || slot0_is_nb1_c || slot0_is_wcb1_c;
  assign lq_rsp2_valid    = slot1_is_nb1_c || slot1_is_l02_c || slot1_is_wcb1_c ||
                            slot1_is_nb0_c || slot1_is_l0_c || slot1_is_wcb0_c;
  assign lq_rsp0_mux_c    = slot0_is_xl_c   ? lq_xl_fault_rsp
                          : slot0_is_ep_c   ? ep_rsp
                          : slot0_is_nb0_c  ? nb_rsp0_c
                          : slot0_is_l0_c   ? uc_l0_rsp_eff_c
                          : slot0_is_wcb0_c ? wcb_fwd0_rsp_q
                          : slot0_is_nb1_c  ? nb_rsp1_c
                                            : wcb_fwd1_rsp_q;
  assign lq_rsp1_mux_c    = slot1_is_nb1_c  ? nb_rsp1_c
                          : slot1_is_l02_c  ? uc_l0_rsp2_eff_c
                          : slot1_is_wcb1_c ? wcb_fwd1_rsp_q
                          : slot1_is_nb0_c  ? nb_rsp0_c
                          : slot1_is_l0_c   ? uc_l0_rsp_eff_c
                                            : wcb_fwd0_rsp_q;
  assign sq_rsp_valid     = (ep_rsp_valid && ep_owner_q) || (CORE_WCB_ACT_EN && wcb_ack_valid_q);
  assign ep_rsp_ready     = ep_owner_q ? (sq_rsp_ready && !(CORE_WCB_ACT_EN && wcb_ack_valid_q))
                                       : (lq_rsp_ready && !lq_xl_fault_valid);
  assign uc_l0_rsp_consumed_c  = (slot0_is_l0_c && lq_rsp_ready) ||
                                 (slot1_is_l0_c && lq_rsp2_ready);
  assign uc_l0_rsp2_consumed_c = slot1_is_l02_c && lq_rsp2_ready;
  assign wcb_fwd0_consumed_c   = (slot0_is_wcb0_c && lq_rsp_ready) ||
                                 (slot1_is_wcb0_c && lq_rsp2_ready);
  assign wcb_fwd1_consumed_c   = (slot1_is_wcb1_c && lq_rsp2_ready) ||
                                 (slot0_is_wcb1_c && lq_rsp_ready);

  // Diagnostic-only load-queue observation outputs this path does not read:
  // the per-byte forwarding mask, the occupancy bitmap, the counter surface and
  // the whole-queue observation dump (the drain port is the interface). Named
  // exact-width wires (not empty pins) keep the build free of empty-pin
  // warnings without adding hardware. Widths mirror mosaic_load_queue's own
  // layout localparams (OFF_SIZE=0, OFF_SIGNED=3, OFF_IMM=4, then base/id);
  // the identity width is the same CORE_MEM_ID_W the SQ view names.
  // LQ_UNUSED_ENTRY_W / LQ_OFF_ROB_IDX imported from mosaic_core_internal_pkg
  /* verilator lint_off UNUSEDSIGNAL */
  /* verilator lint_on UNUSEDSIGNAL */
  localparam bit CORE_MDP_EN = (CORE_ALLOC_N >= 4) && !POD_F2_LEAN;
  /* verilator lint_off UNUSEDSIGNAL */
  /* verilator lint_on UNUSEDSIGNAL */
  assign lq_issue0_pa_valid_c = xlate_active_c && !pg16k_eff_c && !csr_v && !data_v_xl && !csr_v_xl &&
                                !h_guest_mem[lq_req.id.rob_index] && udtlb_ld0_hit_c;
  assign lq_issue0_pa_c       = {8'd0, udtlb_ld0_ppn_c, lq_req_addr_c[11:0]};
  assign lq_issue1_pa_valid_c = xlate_active_c && !pg16k_eff_c && !csr_v && !data_v_xl && !csr_v_xl &&
                                !h_guest_mem[lq_req2.id.rob_index] && udtlb_ld1_hit_c;
  assign lq_issue1_pa_c       = {8'd0, udtlb_ld1_ppn_c, lq_req2_va_c[11:0]};
  /* verilator lint_off UNUSEDSIGNAL */
  /* verilator lint_on UNUSEDSIGNAL */
  assign lq_head_rob_idx_c = lq_unused_entry_pay[LQ_OFF_ROB_IDX +: CORE_IDX_W];
  logic                       st_sel2_c, st_sel3_c, st2_use3_c;
  logic                       st1_sq_ok_c, st2_sq_ok_c, st3_sq_ok_c;
  logic                       st1_cmp_c, st2_cmp_c, st3_cmp_c;


  // One access class gets the wrong size: the store queue is always told the
  // access is a word, whatever the instruction asked for. The strobe mask and
  // the byte count then disagree with the ISA for every byte, half and double
  // store, and the bytes the program publishes differ from the reference's --
  // which is what makes this a control for "the size of one access class is
  // wrong" rather than a control for the drain.
`ifdef MOSAIC_CORE_MUTANT_STORE_SIZE_WORD
  assign sq_alloc_size = mosaic_pkg::SZ_WORD;
`else
  assign sq_alloc_size = sq_alloc_from3_c ? disp_mem3_size
                       : (sq_alloc_from2_c ? disp_mem2_size : disp_mem_size);
`endif

  // Diagnostic-only store-queue observation outputs this path does not read.
  // Pending-store-data tracker for early store allocation (when rs2 data is
  // not yet ready at SQ insert; snoops wu0/wu1/early_wu/wux and drives u_sq.fill_* / fill2_*).
  logic [CORE_SQ_N-1:0]     st_pend_v_q;
  logic [CORE_SQ_N-1:0]     st_pend_has_q;
  mosaic_uop_pkg::uop_id_t  st_pend_id_q   [0:CORE_SQ_N-1];
  logic [CORE_TAG_W-1:0]    st_pend_tag_q  [0:CORE_SQ_N-1];
  logic [CORE_IGEN_W-1:0]   st_pend_gen_q  [0:CORE_SQ_N-1];
  logic [CORE_XLEN-1:0]     st_pend_data_q [0:CORE_SQ_N-1];
  logic                     st_pend_alloc1_v_c, st_pend_alloc2_v_c;
  logic [$clog2(CORE_SQ_N)-1:0] st_pend_alloc1_idx_c, st_pend_alloc2_idx_c;

  logic                     st_pend_squashed_c  [0:CORE_SQ_N-1];
  logic                     st_pend_post_has_c  [0:CORE_SQ_N-1];
  logic [CORE_XLEN-1:0]     st_pend_post_data_c [0:CORE_SQ_N-1];
  logic                     st_pend_has_free_c, st_pend_has_2free_c;
  logic                     st_fill_valid_c, st_fill2_valid_c;
  logic [$clog2(CORE_SQ_N)-1:0] st_fill_idx_c, st_fill2_idx_c;

  // ==========================================================================
  // Wave 14C-2 + Wave 3.0 Lever L6A: 256-Entry Store-Set MDP (SSIT + LFST)
  // with Per-ROB/Per-LQ-Slot Gating, 3-Entry Alloc Skid Queue, and Race-Free
  // Store-Release Resolution (strict 1RW reset-free 256x6 SSIT, 0 extra SRAM).
  // ==========================================================================
  generate
    if (CORE_MDP_EN) begin : g_mdp_ssit_lfst
      logic [5:0]            mdp_ssit_mem [0:255];
      logic [255:0]          mdp_ssit_valid_q;
      logic [5:0]            mdp_ssit_rdata_q;
      logic [15:0]           mdp_decay_ctr_q;
      logic [5:0]            mdp_next_ssid_q;

      logic [63:0]           mdp_lfst_valid_q;
      logic [CORE_IDX_W-1:0] mdp_lfst_rob_q [0:63];

      logic [7:0]            mdp_rob_pchash_q  [0:CORE_ROB_N-1];
      logic [CORE_ROB_N-1:0] mdp_rob_ssid_v_q;
      logic [5:0]            mdp_rob_ssid_q    [0:CORE_ROB_N-1];
      logic [CORE_ROB_N-1:0] mdp_rob_st_live_q;
      logic [CORE_ROB_N-1:0] mdp_rob_ld_known_q;
      logic [CORE_ROB_N-1:0] mdp_rob_ld_wait_q;
      logic [CORE_IDX_W-1:0] mdp_rob_wait_st_q [0:CORE_ROB_N-1];

      logic [1:0]            mdp_train_st_q;
      logic [7:0]            mdp_train_ld_hash_q;
      logic [7:0]            mdp_train_st_hash_q;
      logic [5:0]            mdp_train_ssid_q;
      logic [7:0]            mdp_last_st_hash_q;
      logic                  mdp_lu_valid_q;
      logic                  mdp_lu_is_st_q;
      logic [CORE_IDX_W-1:0] mdp_lu_ridx_q;

      // 3-entry FF skid queue for multi-mem-op 4-wide allocation bundles (0 SRAM)
      localparam int unsigned MDP_SKID_N = 3;
      logic [MDP_SKID_N-1:0] mdp_skid_v_q;
      logic [MDP_SKID_N-1:0] mdp_skid_is_st_q;
      logic [7:0]            mdp_skid_hash_q [0:MDP_SKID_N-1];
      logic [CORE_IDX_W-1:0] mdp_skid_ridx_q [0:MDP_SKID_N-1];

      logic                  mdp_alloc_lu_v_c;
      logic                  mdp_alloc_lu_is_st_c;
      logic [7:0]            mdp_alloc_lu_hash_c;
      logic [CORE_IDX_W-1:0] mdp_alloc_lu_ridx_c;
      logic                  mdp_skid_pop_c;
      logic [CORE_ALLOC_N-1:0] mdp_alloc_enq_ok_c;
      logic                  mdp_ssit_we_c;
      logic [7:0]            mdp_ssit_addr_c;
      logic [MDP_SKID_N-1:0] mdp_skid_v_d, mdp_skid_is_st_d;
      logic [7:0]            mdp_skid_hash_d [0:MDP_SKID_N-1];
      logic [CORE_IDX_W-1:0] mdp_skid_ridx_d [0:MDP_SKID_N-1];

      /* verilator lint_off UNUSEDSIGNAL */
      logic [31:0]           mdp_l6a_per_entry_save_ctr_q;
      logic [31:0]           mdp_l6b_pa_disambig_ctr_q;
      /* verilator lint_on UNUSEDSIGNAL */

      always_comb begin : p_mdp_ssit_port
        logic [MDP_SKID_N-1:0] sk_v;
        logic [MDP_SKID_N-1:0] sk_st;
        logic [7:0]            sk_h [0:MDP_SKID_N-1];
        logic [CORE_IDX_W-1:0] sk_r [0:MDP_SKID_N-1];
        logic                  first_direct_v;
        logic [7:0]            h_v;
        logic                  pushed_v;

        mdp_ssit_we_c = (mdp_train_st_q == 2'd1) || (mdp_train_st_q == 2'd2);
        mdp_alloc_lu_v_c     = 1'b0;
        mdp_alloc_lu_is_st_c = 1'b0;
        mdp_alloc_lu_hash_c  = 8'd0;
        mdp_alloc_lu_ridx_c  = {CORE_IDX_W{1'b0}};
        mdp_skid_pop_c       = 1'b0;
        mdp_alloc_enq_ok_c   = {CORE_ALLOC_N{1'b0}};
        h_v                  = 8'd0;
        pushed_v             = 1'b0;

        sk_v  = mdp_skid_v_q;
        sk_st = mdp_skid_is_st_q;
        for (int unsigned k = 0; k < MDP_SKID_N; k++) begin
          sk_h[k] = mdp_skid_hash_q[k];
          sk_r[k] = mdp_skid_ridx_q[k];
        end

        // Prefer oldest skid entry in strict program order when SSIT read port is free
        if (!mdp_ssit_we_c && sk_v[0] && !rob_flush_pulse && !br_rec_fire_c) begin
          mdp_alloc_lu_v_c     = 1'b1;
          mdp_alloc_lu_is_st_c = sk_st[0];
          mdp_alloc_lu_hash_c  = sk_h[0];
          mdp_alloc_lu_ridx_c  = sk_r[0];
          mdp_skid_pop_c       = 1'b1;
          for (int unsigned k = 0; k < MDP_SKID_N - 1; k++) begin
            sk_v[k]  = sk_v[k + 1];
            sk_st[k] = sk_st[k + 1];
            sk_h[k]  = sk_h[k + 1];
            sk_r[k]  = sk_r[k + 1];
          end
          sk_v[MDP_SKID_N-1]  = 1'b0;
          sk_st[MDP_SKID_N-1] = 1'b0;
          sk_h[MDP_SKID_N-1]  = 8'd0;
          sk_r[MDP_SKID_N-1]  = {CORE_IDX_W{1'b0}};
        end

        first_direct_v = mdp_alloc_lu_v_c || mdp_ssit_we_c;
        for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
          h_v = dbuf_pc[a][9:2] ^ dbuf_pc[a][17:10];
          if (desc_wr_valid[a] && !rob_flush_pulse && !br_rec_fire_c &&
              mdp_ssit_valid_q[h_v] &&
              ((dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_LOAD) ||
               (dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_STORE))) begin
            if (!first_direct_v) begin
              first_direct_v       = 1'b1;
              mdp_alloc_lu_v_c     = 1'b1;
              mdp_alloc_lu_is_st_c = (dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_STORE);
              mdp_alloc_lu_hash_c  = h_v;
              mdp_alloc_lu_ridx_c  = desc_wr_index[a];
              mdp_alloc_enq_ok_c[a] = 1'b1;
            end else begin
              pushed_v = 1'b0;
              for (int unsigned k = 0; k < MDP_SKID_N; k++) begin
                if (!pushed_v && !sk_v[k]) begin
                  pushed_v              = 1'b1;
                  sk_v[k]               = 1'b1;
                  sk_st[k]              = (dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_STORE);
                  sk_h[k]               = h_v;
                  sk_r[k]               = desc_wr_index[a];
                  mdp_alloc_enq_ok_c[a] = 1'b1;
                end
              end
            end
          end
        end

        mdp_skid_v_d     = sk_v;
        mdp_skid_is_st_d = sk_st;
        for (int unsigned k = 0; k < MDP_SKID_N; k++) begin
          mdp_skid_hash_d[k] = sk_h[k];
          mdp_skid_ridx_d[k] = sk_r[k];
        end
        mdp_ssit_addr_c = (mdp_train_st_q == 2'd1) ? mdp_train_ld_hash_q
                        : ((mdp_train_st_q == 2'd2) ? mdp_train_st_hash_q : mdp_alloc_lu_hash_c);
      end

      // Strict synchronous 1RW reset-free 256x6 SSIT storage array ($mem_v2)
      always_ff @(posedge clk) begin : mdp_ssit_mem_ff
        if (!rst && mdp_ssit_we_c) begin
          mdp_ssit_mem[mdp_ssit_addr_c] <= mdp_train_ssid_q;
        end
      end

      always_ff @(posedge clk) begin : mdp_ssit_rd_ff
        mdp_ssit_rdata_q <= mdp_ssit_mem[mdp_ssit_addr_c];
      end

      // Same-cycle store address resolution / retire mask (prevents stale LFST/wait latch race)
      logic [CORE_ROB_N-1:0] mdp_st_rel_now_c;
      always_comb begin : p_mdp_st_rel_now
        mdp_st_rel_now_c = {CORE_ROB_N{1'b0}};
        if (st1_sq_ok_c) mdp_st_rel_now_c[disp_mem_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]]  = 1'b1;
        if (st2_sq_ok_c) mdp_st_rel_now_c[disp_mem2_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]] = 1'b1;
        if (st3_sq_ok_c) mdp_st_rel_now_c[disp_mem3_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]] = 1'b1;
        for (int unsigned l = 0; l < CORE_RET_N; l++) begin
          if (rob_retire_ack[l]) mdp_st_rel_now_c[rob_head_index[l]] = 1'b1;
        end
      end

      // Reset-free per-ROB & 64-entry LFST payload arrays
      always_ff @(posedge clk) begin : mdp_pay_arrays_ff
        if (!rst && !rob_flush_pulse && !br_rec_fire_c) begin
          for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
            if (desc_wr_valid[a] &&
                ((dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_LOAD) ||
                 (dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_STORE))) begin
              mdp_rob_pchash_q[desc_wr_index[a]] <= dbuf_pc[a][9:2] ^ dbuf_pc[a][17:10];
            end
          end
        end
        if (!rst && mdp_lu_valid_q && !rob_flush_pulse &&
            !(br_rec_fire_c && br_rec_younger_mask_c[mdp_lu_ridx_q])) begin
          mdp_rob_ssid_q[mdp_lu_ridx_q] <= mdp_ssit_rdata_q;
          if (mdp_lu_is_st_q && mdp_rob_st_live_q[mdp_lu_ridx_q] && !mdp_st_rel_now_c[mdp_lu_ridx_q]) begin
            mdp_lfst_rob_q[mdp_ssit_rdata_q] <= mdp_lu_ridx_q;
          end else if (!mdp_lu_is_st_q && mdp_lfst_valid_q[mdp_ssit_rdata_q] &&
                       mdp_rob_st_live_q[mdp_lfst_rob_q[mdp_ssit_rdata_q]] &&
                       !mdp_st_rel_now_c[mdp_lfst_rob_q[mdp_ssit_rdata_q]]) begin
            mdp_rob_wait_st_q[mdp_lu_ridx_q] <= mdp_lfst_rob_q[mdp_ssit_rdata_q];
          end
        end
      end

      // Reset-clean SSIT/LFST valid bits, ROB store liveness, skid queue, & 2-beat training FSM
      always_ff @(posedge clk) begin : mdp_ctrl_ff
        if (rst) begin
          mdp_ssit_valid_q    <= 256'd0;
          mdp_decay_ctr_q     <= 16'd0;
          mdp_next_ssid_q     <= 6'd0;
          mdp_lfst_valid_q    <= 64'd0;
          mdp_rob_ssid_v_q    <= {CORE_ROB_N{1'b0}};
          mdp_rob_st_live_q   <= {CORE_ROB_N{1'b0}};
          mdp_rob_ld_known_q  <= {CORE_ROB_N{1'b0}};
          mdp_rob_ld_wait_q   <= {CORE_ROB_N{1'b0}};
          mdp_train_st_q      <= 2'd0;
          mdp_train_ld_hash_q <= 8'd0;
          mdp_train_st_hash_q <= 8'd0;
          mdp_train_ssid_q    <= 6'd0;
          mdp_last_st_hash_q  <= 8'd0;
          mdp_lu_valid_q      <= 1'b0;
          mdp_lu_is_st_q      <= 1'b0;
          mdp_lu_ridx_q       <= {CORE_IDX_W{1'b0}};
          mdp_skid_v_q        <= {MDP_SKID_N{1'b0}};
          mdp_skid_is_st_q    <= {MDP_SKID_N{1'b0}};
          for (int unsigned k = 0; k < MDP_SKID_N; k++) begin
            mdp_skid_hash_q[k] <= 8'd0;
            mdp_skid_ridx_q[k] <= {CORE_IDX_W{1'b0}};
          end
          mdp_l6a_per_entry_save_ctr_q <= 32'd0;
          mdp_l6b_pa_disambig_ctr_q    <= 32'd0;
        end else begin
          mdp_decay_ctr_q <= mdp_decay_ctr_q + 16'd1;
          if (mdp_decay_ctr_q == 16'hFFFF) begin
            mdp_ssit_valid_q <= 256'd0;
          end

          // Telemetry: independent load issued while another ROB load waited in Store-Set
          if ((|mdp_rob_wait_c) &&
              ((lq_req_valid && lq_req_ready) || (CORE_DUAL_MEM && lq_req2_valid && lq_req2_ready))) begin
            mdp_l6a_per_entry_save_ctr_q <= mdp_l6a_per_entry_save_ctr_q + 32'd1;
          end
          // Telemetry: Sv39/Sv48 physical-PA store-drain disambiguation saved a false VA[11:3] stall
          if (sq_inflight_eff_c && xlate_active_c &&
              ((lq_req_valid && lq_req_ready && lq_issue0_pa_valid_c &&
                (lq_req_addr_c[11:3] == sq_inflight_pa_q[11:3]) &&
                (lq_issue0_pa_c[55:6] != sq_inflight_pa_q[55:6])) ||
               (CORE_DUAL_MEM && lq_req2_valid && lq_req2_ready && lq_issue1_pa_valid_c &&
                (lq_req2_va_c[11:3] == sq_inflight_pa_q[11:3]) &&
                (lq_issue1_pa_c[55:6] != sq_inflight_pa_q[55:6])))) begin
            mdp_l6b_pa_disambig_ctr_q <= mdp_l6b_pa_disambig_ctr_q + 32'd1;
          end

          if (st3_sq_ok_c) begin
            mdp_last_st_hash_q <= mdp_rob_pchash_q[disp_mem3_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]];
          end else if (st2_sq_ok_c) begin
            mdp_last_st_hash_q <= mdp_rob_pchash_q[disp_mem2_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]];
          end else if (st1_sq_ok_c) begin
            mdp_last_st_hash_q <= mdp_rob_pchash_q[disp_mem_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]];
          end

          case (mdp_train_st_q)
            2'd0: begin
              if (lq_replay_valid) begin
                mdp_train_ld_hash_q <= mdp_rob_pchash_q[lq_replay_id.rob_index];
                mdp_train_st_hash_q <= mdp_last_st_hash_q;
                mdp_train_ssid_q    <= mdp_rob_ssid_v_q[lq_replay_id.rob_index]
                                       ? mdp_rob_ssid_q[lq_replay_id.rob_index]
                                       : mdp_next_ssid_q;
                mdp_train_st_q      <= 2'd1;
              end
            end
            2'd1: begin
              mdp_ssit_valid_q[mdp_train_ld_hash_q] <= 1'b1;
              mdp_train_st_q                        <= 2'd2;
            end
            2'd2: begin
              mdp_ssit_valid_q[mdp_train_st_hash_q] <= 1'b1;
              mdp_next_ssid_q                       <= mdp_next_ssid_q + 6'd1;
              mdp_train_st_q                        <= 2'd0;
            end
            default: mdp_train_st_q <= 2'd0;
          endcase

          mdp_lu_valid_q <= !mdp_ssit_we_c && mdp_alloc_lu_v_c && !rob_flush_pulse && !br_rec_fire_c;
          mdp_lu_is_st_q <= mdp_alloc_lu_is_st_c;
          mdp_lu_ridx_q  <= mdp_alloc_lu_ridx_c;

          if (rob_flush_pulse) begin
            mdp_lfst_valid_q   <= 64'd0;
            mdp_rob_ssid_v_q   <= {CORE_ROB_N{1'b0}};
            mdp_rob_st_live_q  <= {CORE_ROB_N{1'b0}};
            mdp_rob_ld_known_q <= {CORE_ROB_N{1'b0}};
            mdp_rob_ld_wait_q  <= {CORE_ROB_N{1'b0}};
            mdp_skid_v_q       <= {MDP_SKID_N{1'b0}};
          end else begin
            // Release store liveness & LFST entry as soon as store address enters SQ
            if (st1_sq_ok_c) begin
              logic [CORE_IDX_W-1:0] sr1_v;
              sr1_v = disp_mem_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
              mdp_rob_st_live_q[sr1_v] <= 1'b0;
              if (mdp_rob_ssid_v_q[sr1_v] && (mdp_lfst_rob_q[mdp_rob_ssid_q[sr1_v]] == sr1_v)) begin
                mdp_lfst_valid_q[mdp_rob_ssid_q[sr1_v]] <= 1'b0;
              end
              for (int unsigned i = 0; i < CORE_ROB_N; i++) begin
                if (mdp_rob_ld_wait_q[i] && (mdp_rob_wait_st_q[i] == sr1_v)) begin
                  mdp_rob_ld_wait_q[i] <= 1'b0;
                end
              end
            end
            if (st2_sq_ok_c) begin
              logic [CORE_IDX_W-1:0] sr2_v;
              sr2_v = disp_mem2_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
              mdp_rob_st_live_q[sr2_v] <= 1'b0;
              if (mdp_rob_ssid_v_q[sr2_v] && (mdp_lfst_rob_q[mdp_rob_ssid_q[sr2_v]] == sr2_v)) begin
                mdp_lfst_valid_q[mdp_rob_ssid_q[sr2_v]] <= 1'b0;
              end
              for (int unsigned i = 0; i < CORE_ROB_N; i++) begin
                if (mdp_rob_ld_wait_q[i] && (mdp_rob_wait_st_q[i] == sr2_v)) begin
                  mdp_rob_ld_wait_q[i] <= 1'b0;
                end
              end
            end
            if (st3_sq_ok_c) begin
              logic [CORE_IDX_W-1:0] sr3_v;
              sr3_v = disp_mem3_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
              mdp_rob_st_live_q[sr3_v] <= 1'b0;
              if (mdp_rob_ssid_v_q[sr3_v] && (mdp_lfst_rob_q[mdp_rob_ssid_q[sr3_v]] == sr3_v)) begin
                mdp_lfst_valid_q[mdp_rob_ssid_q[sr3_v]] <= 1'b0;
              end
              for (int unsigned i = 0; i < CORE_ROB_N; i++) begin
                if (mdp_rob_ld_wait_q[i] && (mdp_rob_wait_st_q[i] == sr3_v)) begin
                  mdp_rob_ld_wait_q[i] <= 1'b0;
                end
              end
            end
            if (lq_result_valid && lq_result_ready) begin
              mdp_rob_ld_known_q[lq_result_id.rob_index] <= 1'b0;
              mdp_rob_ld_wait_q[lq_result_id.rob_index]  <= 1'b0;
            end
            if (CORE_DUAL_MEM && lq_result2_valid && lq_result2_ready) begin
              mdp_rob_ld_known_q[lq_result2_id.rob_index] <= 1'b0;
              mdp_rob_ld_wait_q[lq_result2_id.rob_index]  <= 1'b0;
            end
            for (int unsigned l = 0; l < CORE_RET_N; l++) begin
              if (rob_retire_ack[l]) begin
                logic [CORE_IDX_W-1:0] rr_v;
                rr_v = rob_head_index[l];
                mdp_rob_ssid_v_q[rr_v]   <= 1'b0;
                mdp_rob_st_live_q[rr_v]  <= 1'b0;
                mdp_rob_ld_known_q[rr_v] <= 1'b0;
                mdp_rob_ld_wait_q[rr_v]  <= 1'b0;
                if (mdp_rob_ssid_v_q[rr_v] && (mdp_lfst_rob_q[mdp_rob_ssid_q[rr_v]] == rr_v)) begin
                  mdp_lfst_valid_q[mdp_rob_ssid_q[rr_v]] <= 1'b0;
                end
              end
            end
            if (br_rec_fire_c) begin
              mdp_lfst_valid_q <= 64'd0;
              mdp_skid_v_q     <= {MDP_SKID_N{1'b0}};
              for (int unsigned i = 0; i < CORE_ROB_N; i++) begin
                if (br_rec_younger_mask_c[i]) begin
                  mdp_rob_ssid_v_q[i]   <= 1'b0;
                  mdp_rob_st_live_q[i]  <= 1'b0;
                  mdp_rob_ld_known_q[i] <= 1'b0;
                  mdp_rob_ld_wait_q[i]  <= 1'b0;
                end else if (mdp_rob_ld_known_q[i] && !mdp_rob_ssid_v_q[i]) begin
                  // Any older surviving load whose skid lookup was cleared becomes unblocked
                  mdp_rob_ld_known_q[i] <= 1'b0;
                end
              end
            end else begin
              mdp_skid_v_q     <= mdp_skid_v_d;
              mdp_skid_is_st_q <= mdp_skid_is_st_d;
              for (int unsigned k = 0; k < MDP_SKID_N; k++) begin
                mdp_skid_hash_q[k] <= mdp_skid_hash_d[k];
                mdp_skid_ridx_q[k] <= mdp_skid_ridx_d[k];
              end
              for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
                if (desc_wr_valid[a]) begin
                  mdp_rob_ssid_v_q[desc_wr_index[a]]   <= 1'b0;
                  mdp_rob_st_live_q[desc_wr_index[a]]  <= (dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_STORE);
                  // Only hold a known load while its SSIT lookup is actually launched or queued
                  mdp_rob_ld_known_q[desc_wr_index[a]] <= (dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_LOAD) &&
                                                          mdp_alloc_enq_ok_c[a];
                  mdp_rob_ld_wait_q[desc_wr_index[a]]  <= 1'b0;
                end
              end
              if (mdp_lu_valid_q) begin
                mdp_rob_ssid_v_q[mdp_lu_ridx_q]   <= 1'b1;
                mdp_rob_ld_known_q[mdp_lu_ridx_q] <= 1'b0;
                if (mdp_lu_is_st_q && mdp_rob_st_live_q[mdp_lu_ridx_q] && !mdp_st_rel_now_c[mdp_lu_ridx_q]) begin
                  mdp_lfst_valid_q[mdp_ssit_rdata_q] <= 1'b1;
                end else if (!mdp_lu_is_st_q && mdp_lfst_valid_q[mdp_ssit_rdata_q] &&
                             mdp_rob_st_live_q[mdp_lfst_rob_q[mdp_ssit_rdata_q]] &&
                             !mdp_st_rel_now_c[mdp_lfst_rob_q[mdp_ssit_rdata_q]]) begin
                  mdp_rob_ld_wait_q[mdp_lu_ridx_q] <= 1'b1;
                end
              end
            end
          end
        end
      end

      // Per-ROB wait vector (NEVER blocks unrelated independent loads; ROB head always unblocked!)
      always_comb begin : p_mdp_rob_wait
        for (int unsigned r = 0; r < CORE_ROB_N; r++) begin
          mdp_rob_wait_c[r] = ((mdp_rob_ld_wait_q[r] && mdp_rob_st_live_q[mdp_rob_wait_st_q[r]]) ||
                               (mdp_rob_ld_known_q[r] && !mdp_rob_ssid_v_q[r])) &&
                              !(rob_head_valid[0] && (CORE_IDX_W'(r) == rob_head_index[0]));
        end
      end
      // Keep global spec_en_i steady so per-load waits NEVER flush LQ Stage L1
      assign mdp_spec_en_c = fe_fast_fetch_en_i;
      /* verilator lint_off UNUSEDSIGNAL */
      logic mdp_unused_head_c;
      assign mdp_unused_head_c = (^lq_head_rob_idx_c) ^ mdp_skid_pop_c;
      /* verilator lint_on UNUSEDSIGNAL */
    end else begin : g_no_mdp_ssit_lfst
      assign mdp_spec_en_c  = 1'b0;
      assign mdp_rob_wait_c = {CORE_ROB_N{1'b0}};
    end
  endgenerate

  always_comb begin
    logic [CORE_IDX_W-1:0] sq_win_len_v;
    logic                  h0_v, h1_v, h2_v, h3_v, h4_v, hx_v;
    logic [CORE_XLEN-1:0]  hx_val_v;
    logic [CORE_IDX_W-1:0] sq_dist_v;
    logic [CORE_SQ_CNT_W-1:0] free_cnt_v;
    sq_win_len_v        = sq_squash_tail - sq_squash_from;
    h0_v                = 1'b0; h1_v = 1'b0; h2_v = 1'b0; h3_v = 1'b0; h4_v = 1'b0; hx_v = 1'b0;
    hx_val_v            = {CORE_XLEN{1'b0}};
    sq_dist_v           = {CORE_IDX_W{1'b0}};
    free_cnt_v          = {CORE_SQ_CNT_W{1'b0}};
    st_pend_has_free_c  = 1'b0;
    st_pend_has_2free_c = 1'b0;
    st_fill_valid_c     = 1'b0;
    st_fill_idx_c       = '0;
    st_fill_id_c        = '0;
    st_fill_data_c      = {CORE_XLEN{1'b0}};
    st_fill2_valid_c    = 1'b0;
    st_fill2_idx_c      = '0;
    st_fill2_id_c       = '0;
    st_fill2_data_c     = {CORE_XLEN{1'b0}};
    for (int unsigned i = 0; i < CORE_SQ_N; i++) begin
      sq_dist_v = st_pend_id_q[i].rob_index - sq_squash_from;
      st_pend_squashed_c[i] = st_pend_v_q[i] &&
                              ((sq_squash_valid &&
                                (sq_squash_all ||
                                 ((st_pend_id_q[i].rob_gen == sq_squash_gen) &&
                                  (sq_dist_v < sq_win_len_v)))) ||
                               (br_rec_fire_c &&
                                CoreRobIsYounger(st_pend_id_q[i].rob_index, rob_head_index[0], br_rec_keep_cnt_c)));
      h0_v = wu_valid  && (st_pend_tag_q[i] == wu_tag)  && (st_pend_gen_q[i] == wu_gen);
      h1_v = wu1_valid && (st_pend_tag_q[i] == wu1_tag) && (st_pend_gen_q[i] == wu1_gen);
      h2_v = early_wu_c0_v_c && (st_pend_tag_q[i] == early_wu_c0_tag_c) && (st_pend_gen_q[i] == early_wu_c0_gen_c);
      h3_v = early_wu_c1_v_c && (st_pend_tag_q[i] == early_wu_c1_tag_c) && (st_pend_gen_q[i] == early_wu_c1_gen_c);
      h4_v = early_wu_lq_v_c && (st_pend_tag_q[i] == early_wu_lq_tag_c) && (st_pend_gen_q[i] == early_wu_lq_gen_c);
      hx_v     = 1'b0;
      hx_val_v = {CORE_XLEN{1'b0}};
      if (CORE_EXTRA_WU > 0) begin
        for (int w = 0; w < int'(CORE_EXTRA_WU); w++) begin
          if (!hx_v && core_wux_valid[w] &&
              (st_pend_tag_q[i] == core_wux_tag[w*CORE_TAG_W +: CORE_TAG_W]) &&
              (st_pend_gen_q[i] == core_wux_gen[w*CORE_IGEN_W +: CORE_IGEN_W])) begin
            hx_v     = 1'b1;
            hx_val_v = core_wux_val[w*CORE_XLEN +: CORE_XLEN];
          end
        end
      end
      if (st_pend_v_q[i] && !st_pend_has_q[i] && (h0_v || h1_v || h2_v || h3_v || h4_v || hx_v)) begin
        st_pend_post_has_c[i]  = 1'b1;
        if (CORE_UVRF_EN && uv_v31_part_en_c && rob_fp80_meta_q[st_pend_id_q[i].rob_index][2] &&
            (32'(st_pend_tag_q[i]) >= 32'(CORE_UVRF_TAG_BASE))) begin
          st_pend_post_data_c[i] = {48'd0, uv_read_hi16(CORE_UVRF_TAG_W'(st_pend_tag_q[i] - CORE_TAG_W'(CORE_UVRF_TAG_BASE)))};
        end else begin
          st_pend_post_data_c[i] = h0_v ? wu_val
                                 : (h1_v ? wu1_val
                                 : (h2_v ? early_wu_c0_val_c
                                 : (h3_v ? early_wu_c1_val_c
                                 : (h4_v ? early_wu_lq_val_c : hx_val_v))));
        end
      end else begin
        st_pend_post_has_c[i]  = st_pend_has_q[i];
        st_pend_post_data_c[i] = st_pend_data_q[i];
      end
      if (!st_pend_v_q[i]) begin
        free_cnt_v          = free_cnt_v + CORE_SQ_CNT_W'(1);
        st_pend_has_free_c  = 1'b1;
        if (free_cnt_v >= CORE_SQ_CNT_W'(2)) st_pend_has_2free_c = 1'b1;
      end
      if (!sq_squash_valid && !br_rec_fire_c && st_pend_v_q[i] && !st_pend_squashed_c[i] && st_pend_post_has_c[i]) begin
        if (!st_fill_valid_c) begin
          st_fill_valid_c = 1'b1;
          st_fill_idx_c   = $clog2(CORE_SQ_N)'(i);
          st_fill_id_c    = CORE_MEM_ID_W'(st_pend_id_q[i]);
          st_fill_data_c  = st_pend_post_data_c[i];
        end else if (CORE_DUAL_MEM && !st_fill2_valid_c) begin
          st_fill2_valid_c = 1'b1;
          st_fill2_idx_c   = $clog2(CORE_SQ_N)'(i);
          st_fill2_id_c    = CORE_MEM_ID_W'(st_pend_id_q[i]);
          st_fill2_data_c  = st_pend_post_data_c[i];
        end
      end
    end
  end

`ifdef MOSAIC_CORE_MUTANT_EARLY_STORE_DROP_FILL
  // NEGATIVE CONTROL: early-allocated store data fills are dropped.
  assign st_fill_valid_eff_c  = 1'b0;
  assign st_fill2_valid_eff_c = 1'b0;
`else
  assign st_fill_valid_eff_c  = st_fill_valid_c;
  assign st_fill2_valid_eff_c = CORE_DUAL_MEM && st_fill2_valid_c;
`endif

  // Wave 13A-6 / 15A-3 / W4 v3.1 Phase 4B: Symmetric 2L2S pending-store-data slot selection.
  // Up to 2 stores among {st1, st2, st3} can allocate concurrently (including 1L+2S via st1+st3 or st2+st3).
  logic st_pend_a1_from3_c, st_pend_a2_from3_c;
  always_comb begin : st_pend_alloc_sel_comb
    logic need1_v, need2_v, need3_v;
    need1_v = st1_sq_ok_c && !disp_mem_data_valid;
    need2_v = CORE_DUAL_MEM && st2_sq_ok_c && !disp_mem2_data_valid;
    need3_v = CORE_LSU_2L1S && st3_sq_ok_c && !disp_mem3_data_valid;
    st_pend_alloc1_v_c   = 1'b0;
    st_pend_alloc1_idx_c = '0;
    st_pend_alloc2_v_c   = 1'b0;
    st_pend_alloc2_idx_c = '0;
    st_pend_a1_from3_c   = !need1_v && need3_v;
    st_pend_a2_from3_c   = need1_v && !need2_v && need3_v;
    if ((need1_v || st_pend_a1_from3_c) && !sq_squash_valid && !br_rec_fire_c) begin
      for (int unsigned i = 0; i < CORE_SQ_N; i++) begin
        if (!st_pend_alloc1_v_c && !st_pend_v_q[i]) begin
          st_pend_alloc1_v_c   = 1'b1;
          st_pend_alloc1_idx_c = $clog2(CORE_SQ_N)'(i);
        end
      end
    end
    if ((need2_v || st_pend_a2_from3_c) && !sq_squash_valid && !br_rec_fire_c) begin
      for (int unsigned i = 0; i < CORE_SQ_N; i++) begin
        if (!st_pend_alloc2_v_c && !st_pend_v_q[i] &&
            (!st_pend_alloc1_v_c || ($clog2(CORE_SQ_N)'(i) != st_pend_alloc1_idx_c))) begin
          st_pend_alloc2_v_c   = 1'b1;
          st_pend_alloc2_idx_c = $clog2(CORE_SQ_N)'(i);
        end
      end
    end
  end

  // Clock-only unreset pending-store payload arrays (guarded by st_pend_v_q / st_pend_has_q)
  always_ff @(posedge clk) begin : st_pend_pay_ff
    for (int unsigned i = 0; i < CORE_SQ_N; i++) begin
      if (!st_pend_squashed_c[i] && st_pend_v_q[i] && !st_pend_has_q[i] && st_pend_post_has_c[i]) begin
        st_pend_data_q[i] <= st_pend_post_data_c[i];
      end
    end
    if (st_pend_alloc1_v_c) begin
      st_pend_id_q[st_pend_alloc1_idx_c]  <= mosaic_uop_pkg::uop_id_t'(st_pend_a1_from3_c ? disp_mem3_full_id : disp_mem_full_id);
      st_pend_tag_q[st_pend_alloc1_idx_c] <= st_pend_a1_from3_c ? disp_mem3_data_tag : disp_mem_data_tag;
      st_pend_gen_q[st_pend_alloc1_idx_c] <= st_pend_a1_from3_c ? disp_mem3_data_gen : disp_mem_data_gen;
    end
    if (st_pend_alloc2_v_c) begin
      st_pend_id_q[st_pend_alloc2_idx_c]  <= mosaic_uop_pkg::uop_id_t'(st_pend_a2_from3_c ? disp_mem3_full_id : disp_mem2_full_id);
      st_pend_tag_q[st_pend_alloc2_idx_c] <= st_pend_a2_from3_c ? disp_mem3_data_tag : disp_mem2_data_tag;
      st_pend_gen_q[st_pend_alloc2_idx_c] <= st_pend_a2_from3_c ? disp_mem3_data_gen : disp_mem2_data_gen;
    end
  end

  always_ff @(posedge clk) begin
    if (rst || (sq_squash_valid && sq_squash_all)) begin
      st_pend_v_q   <= {CORE_SQ_N{1'b0}};
      st_pend_has_q <= {CORE_SQ_N{1'b0}};
    end else begin
      for (int unsigned i = 0; i < CORE_SQ_N; i++) begin
        if (st_pend_squashed_c[i]) begin
          st_pend_v_q[i]   <= 1'b0;
          st_pend_has_q[i] <= 1'b0;
        end else if (st_pend_v_q[i] && !st_pend_has_q[i] && st_pend_post_has_c[i]) begin
          st_pend_has_q[i] <= 1'b1;
        end
      end
      if (st_fill_valid_eff_c && (sq_unused_fill_hit || sq_unused_fill_stale)) begin
        st_pend_v_q[st_fill_idx_c]   <= 1'b0;
        st_pend_has_q[st_fill_idx_c] <= 1'b0;
      end
      if (st_fill2_valid_eff_c && (sq_unused_fill2_hit || sq_unused_fill2_stale)) begin
        st_pend_v_q[st_fill2_idx_c]   <= 1'b0;
        st_pend_has_q[st_fill2_idx_c] <= 1'b0;
      end
      if (st_pend_alloc1_v_c) begin
        st_pend_v_q[st_pend_alloc1_idx_c]   <= 1'b1;
        st_pend_has_q[st_pend_alloc1_idx_c] <= 1'b0;
      end
      if (st_pend_alloc2_v_c) begin
        st_pend_v_q[st_pend_alloc2_idx_c]   <= 1'b1;
        st_pend_has_q[st_pend_alloc2_idx_c] <= 1'b0;
      end
    end
  end

  // W4 v3.1 Phase 3A/3B: Narrow 16-bit FP80 hi16 store data mux (FSH_HI16)
  always_comb begin : comb_sq_fsh_hi16
    logic [CORE_IDX_W-1:0] r1_v, r2_v, r3_v;
    r1_v = disp_mem_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
    r2_v = disp_mem2_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
    r3_v = disp_mem3_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
    sq_disp_mem_data_eff_c  = (CORE_UVRF_EN && uv_v31_part_en_c && rob_fp80_meta_q[r1_v][2])
                            ? {48'd0, uv_read_hi16(rob_fp_src2_ptag_q[r1_v])} : disp_mem_data;
    sq_disp_mem2_data_eff_c = (CORE_UVRF_EN && uv_v31_part_en_c && rob_fp80_meta_q[r2_v][2])
                            ? {48'd0, uv_read_hi16(rob_fp_src2_ptag_q[r2_v])} : disp_mem2_data;
    sq_disp_mem3_data_eff_c = (CORE_UVRF_EN && uv_v31_part_en_c && rob_fp80_meta_q[r3_v][2])
                            ? {48'd0, uv_read_hi16(rob_fp_src2_ptag_q[r3_v])} : disp_mem3_data;
  end


  // ==========================================================================
  // 14a. The memory path's control: allocation, completion and authorisation
  // ==========================================================================
  // A load needs only its queue to have room. A store needs its queue to have
  // room *and* the completion path to be able to take its completion in the very
  // same cycle: the store's completion is offered as it is allocated and it has
  // no second one. A load result waiting in the writeback port takes precedence
  // over a store insert, because the load has already reached memory and its
  // completion is older work; the store simply waits a cycle, which costs
  // nothing but a stall the call site counts.
  // The insert bus carries the same identity width the cluster insert bus does
  // (the uop id without the hart field); p0 has one hart, so the full identity
  // is that field zero-extended -- the same rule every other producer in this
  // file uses.
  assign disp_mem_full_id  = {CORE_HART_ID, disp_mem_id};
  assign disp_mem2_full_id = {CORE_HART_ID, disp_mem2_id};
  assign disp_mem3_full_id = {CORE_HART_ID, disp_mem3_id};

  // ------------------------------------------------------ the store fault check
  //
  // A store's address is known before it is allocated -- dispatch holds the
  // macro until its base operand and its payload are readable, and the address
  // is `base + imm`, which this file computes once, the same way the endpoint
  // computes it. So the two faults a store can take are decidable *before* the
  // store retires, and a precise trap needs exactly that: the store must not
  // have retired when its trap is taken, or mepc would name an instruction that
  // had already committed.
  //
  // The store queue cannot supply this. Its contract is "a store may reach
  // memory only when it is authorised *and* non-faulting", and the endpoint --
  // which owns the fault boundary for the accesses it performs -- only learns
  // about an access fault when the store *drains*, which is after retirement. So
  // the decision this file needs is not the drain's: it is "may this store be
  // allocated at all", and it is made here, from the same address and the same
  // configuration the platform's own rules come from.
  //
  // The rules are the platform's, from `config/memory/p0.json` through the
  // generated `mosaic_cfg_pkg.svh`: an access must lie inside one region, and
  // the region must be writable. boot_rom is readable and executable but not
  // writable; the test-harness window defines no writable register (the frozen
  // protocol's TOHOST and FROMHOST live in RAM); uart, clint and ram are
  // writable. The precedence is the endpoint's: misalignment is decided from the
  // address alone, before the map is consulted, so a misaligned store to an
  // unmapped page reports a misaligned store and not an access fault.
  //
  // A faulting store is *not* allocated into the store queue: its completion is
  // the fault, delivered on the same writeback port a load's fault uses, so the
  // ROB marks the entry exceptional exactly as it does for a load and the trap
  // controller takes it with the store's PC in mepc.
  // (STORE_OK/STORE_MISALIGN/STORE_ACCESS and store_fault_kind live in section 13b
  // above so the head-store physical check can call them before this point.)

  logic [CORE_XLEN-1:0] disp_store_addr, disp_store2_addr, disp_store3_addr;
  logic [1:0]           disp_store_fault, disp_store2_fault, disp_store3_fault;

  // ------------------------------------------- pointer masking on data (I-094)
  //
  // Supm/Ssnpm: when senvcfg.PMM selects a non-zero PMLEN, the CPU ignores the
  // upper PMLEN bits of the *effective address* of every explicit data access
  // (Zpm 17.1.2.2, 17.1.2.6): the transform sign-extends bit XLEN-PMLEN-1 for a
  // virtual address and zero-extends it for a physical one. The transform is
  // applied here, at the one point where the data effective address is formed
  // and handed to both queues, so the transformed value is the single value that
  // goes on to every downstream use -- translation (ptw_xl_va), permission and
  // PMA checks, store-to-load forwarding, the physical-address FIFO, and the
  // architectural trap value. The spec requires the *transformed* address in a
  // hardware CSR write ("pointer masking ... is applied for hardware writes to a
  // CSR (e.g., ... the transformed address to stval)", 17.1.2.6), which falls
  // out of masking the operand rather than masking late: every tval copy is
  // taken from these operands (lq_hold_tval_q, sq_pay* addr, disp_store_addr).
  //
  // Apply the *settings of the effective privilege mode*: eff_priv_c already
  // folds MPRV/MPP, so an M-mode access with MPRV=1 and MPP=U is masked as the
  // U-mode access it is. This profile implements Supm/Ssnpm only -- the U-mode
  // control in senvcfg.PMM (PMLEN 0 and 7; 00 and 10) -- and does not claim
  // Smnpm (menvcfg.PMM, S/HS) or Smmpm (mseccfg.PMM, M), so a non-U effective
  // privilege gets no transform. MXR is not consulted: it is an S-mode
  // permission modifier and is not "in effect" for a U-mode access, so it does
  // not suppress Supm/Ssnpm masking (Zpm 17.1.2.6).
  //
  // Instruction fetch and page-table walks are implicit accesses and are NOT
  // masked (Zpm 17.1.2.2, 17.1.2.6); they never flow through this point --
  // fetch drives fetch_next_pc and the PTW drives ptw_mem_addr directly.
  // The field position and PMLEN constants are declared with the memory path.
  // First-stage-only virtual-address predicate for Zpm sign- vs zero-extension
  // (per RISC-V Zpm: V=1 with vsatp=Bare zero-extends even when hgatp!=Bare).
  assign pmm_virt_c   = (eff_priv_c != mosaic_csr_pkg::MOSAIC_PRIV_M) &&
                        (data_v_xl ? (csr_vsatp[63:60] != 4'd0) : (csr_satp[63:60] != 4'd0));
  assign h_pmm_virt_c = h_guest_vs_active && (csr_vsatp[63:60] != 4'd0);

  // Unified Smmpm/Smnpm/Ssnpm + guest 0x6C2[9:8] (incl. 8b TBI) effective PMM selection:
  //   - Uses data_v_xl (NOT csr_v) so M-mode MPRV=1,MPV=1,MPP=S uses henvcfg.PMM.
  //   - Honors guest csr_hptw_cfg[9:8] for S/U/VS/VU (bypassed at dispatch only when
  //     paged AND tval_preserve_tag==1 so u_mmu_v31 retains the raw upper tag for tval).
  assign eff_pmm_sel_c = (HIER_MMU_V31_EN && (csr_hptw_cfg[9:8] != 2'b00) &&
                          (eff_priv_c != mosaic_csr_pkg::MOSAIC_PRIV_M))
                         ? ((csr_hptw_cfg[10] && xlate_active_c) ? 2'b00 : csr_hptw_cfg[9:8])
                         : ((eff_priv_c == mosaic_csr_pkg::MOSAIC_PRIV_M)
                            ? (ENABLE_W22_CSRS ? csr_mseccfg[PMM_LSB +: 2] : 2'b00)
                            : ((eff_priv_c == mosaic_csr_pkg::MOSAIC_PRIV_S)
                               ? (data_v_xl ? csr_henvcfg[PMM_LSB +: 2] : csr_menvcfg[PMM_LSB +: 2])
                               : csr_senvcfg[PMM_LSB +: 2]));
  assign eff_pmm_priv_c = (eff_priv_c == mosaic_csr_pkg::MOSAIC_PRIV_U) ||
                          (eff_priv_c == mosaic_csr_pkg::MOSAIC_PRIV_S) ||
                          (ENABLE_W22_CSRS && (eff_priv_c == mosaic_csr_pkg::MOSAIC_PRIV_M) &&
                           (csr_mseccfg[PMM_LSB +: 2] != 2'b00));

`ifdef MOSAIC_CORE_MUTANT_PMM_VEC_IGNORE
  // NEGATIVE CONTROL (vector path only): the vector LSU is handed PMM=00, so
  // scalar masking still works and only the vector case fails. CASE=
  // pointer_mask.supm_ssnpm's vector scenario names it.
  assign vec_pmm_i = 2'b00;
`else
  assign vec_pmm_i = eff_pmm_sel_c;
`endif
  assign vec_pmm_priv_c = eff_pmm_priv_c;

  // W4 v3.1 Phase 4B: 3-Input 4:2 CSA AGU (`mosaic_csa_agu`) with integrated 66-bit I08
  // wrap-safe linear-memory bounds guard & unified 5-bit PMLEN pointer masking under CORE_W4_CHIMERA.
  // Legacy profiles (`p0..p3`) keep exact `mosaic_pkg::pmm_data_addr` unchanged.
  generate
    if (CORE_W4_CHIMERA) begin : g_csa_agu
      function automatic logic [4:0] agu_pmm_to_len(input logic [1:0] pmm_v);
        case (pmm_v)
          2'b01:   agu_pmm_to_len = 5'd8;   // ARMv8 TBI / 8-bit tag
          2'b10:   agu_pmm_to_len = 5'd7;   // RVA23 Supm/Ssnpm/Smnpm PMLEN=7
          2'b11:   agu_pmm_to_len = 5'd16;  // RVA23 PMLEN=16
          default: agu_pmm_to_len = 5'd0;
        endcase
      endfunction

      logic [CORE_IDX_W-1:0] agu0_ridx_c, agu1_ridx_c, agu2_ridx_c;
      logic [63:0]           agu0_seg_c, agu1_seg_c, agu2_seg_c;
      logic                  agu0_lm_en_c, agu1_lm_en_c, agu2_lm_en_c;
      logic [63:0]           agu0_disp_c, agu1_disp_c, agu2_disp_c;
      logic [4:0]            agu0_bytes_c, agu1_bytes_c, agu2_bytes_c;
      logic [4:0]            agu0_pmlen_c, agu1_pmlen_c, agu2_pmlen_c;
      logic                  agu0_pm_en_c, agu1_pm_en_c, agu2_pm_en_c;
      logic                  agu0_pm_virt_c, agu1_pm_virt_c, agu2_pm_virt_c;
      logic [63:0]           agu0_va_masked_w, agu1_va_masked_w, agu2_va_masked_w;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [63:0]           agu0_goff_unused_w, agu1_goff_unused_w, agu2_goff_unused_w;
      /* verilator lint_on UNUSEDSIGNAL */

      assign agu0_ridx_c    = disp_mem_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
      assign agu1_ridx_c    = disp_mem2_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
      assign agu2_ridx_c    = disp_mem3_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];

      assign agu0_seg_c     = (rob_agu_seg_sel_q[agu0_ridx_c] == 2'b10) ? csr_sguest_base1
                            : ((rob_agu_seg_sel_q[agu0_ridx_c] != 2'b00) ? csr_sguest_base0 : 64'd0);
      assign agu1_seg_c     = (rob_agu_seg_sel_q[agu1_ridx_c] == 2'b10) ? csr_sguest_base1
                            : ((rob_agu_seg_sel_q[agu1_ridx_c] != 2'b00) ? csr_sguest_base0 : 64'd0);
      assign agu2_seg_c     = (rob_agu_seg_sel_q[agu2_ridx_c] == 2'b10) ? csr_sguest_base1
                            : ((rob_agu_seg_sel_q[agu2_ridx_c] != 2'b00) ? csr_sguest_base0 : 64'd0);

      assign agu0_lm_en_c   = rob_agu_linmem_q[agu0_ridx_c] && csr_scfg_chimera[0] &&
                              (cvm_active_lm_guard_w || chimera_inj_en_i) &&
                              !(disp_mem_is_store && disp_mem_size[2]);
      assign agu1_lm_en_c   = rob_agu_linmem_q[agu1_ridx_c] && csr_scfg_chimera[0] &&
                              (cvm_active_lm_guard_w || chimera_inj_en_i) &&
                              !(disp_mem2_is_store && disp_mem2_size[2]);
      assign agu2_lm_en_c   = rob_agu_linmem_q[agu2_ridx_c] && csr_scfg_chimera[0] &&
                              (cvm_active_lm_guard_w || chimera_inj_en_i) &&
                              !(disp_mem3_is_store && disp_mem3_size[2]);

      // In legacy PVM FE mode (`LEGACY_PVM_FE_EN && !CHIMERA_V31_FE_EN`), mosaic_chimera_emitter
      // already folded linmem_base into disp_mem_imm; subtract linmem_base there so mosaic_csa_agu
      // performs exact 66b I08 wrap-safe check on guest_off without double-adding.
      // In W4 v3.1 FE mode (`CHIMERA_V31_FE_EN`) and external injection (`chimera_inj_en_i`),
      // disp_mem*_imm already carries the raw guest offset (zero pre-fold / zero subtract).
      assign agu0_disp_c    = (CORE_LINMEM_IMM_PREFOLDED && agu0_lm_en_c && cvm_active_c && !chimera_inj_en_i)
                            ? (disp_mem_imm  - csr_slinmem_base) : disp_mem_imm;
      assign agu1_disp_c    = (CORE_LINMEM_IMM_PREFOLDED && agu1_lm_en_c && cvm_active_c && !chimera_inj_en_i)
                            ? (disp_mem2_imm - csr_slinmem_base) : disp_mem2_imm;
      assign agu2_disp_c    = (CORE_LINMEM_IMM_PREFOLDED && agu2_lm_en_c && cvm_active_c && !chimera_inj_en_i)
                            ? (disp_mem3_imm - csr_slinmem_base) : disp_mem3_imm;

      assign agu0_bytes_c   = disp_mem_size[2]  ? (disp_mem_is_store  ? 5'd1 : 5'd16) : (5'd1 << disp_mem_size[1:0]);
      assign agu1_bytes_c   = disp_mem2_size[2] ? (disp_mem2_is_store ? 5'd1 : 5'd16) : (5'd1 << disp_mem2_size[1:0]);
      assign agu2_bytes_c   = disp_mem3_size[2] ? (disp_mem3_is_store ? 5'd1 : 5'd16) : (5'd1 << disp_mem3_size[1:0]);

      assign agu0_pm_en_c   = (h_guest_mem[agu0_ridx_c] || eff_pmm_priv_c)
`ifdef MOSAIC_CORE_MUTANT_CBO_IGNORE_PMM
                              && !disp_mem_size[2]
`endif
                              ;
      assign agu1_pm_en_c   = h_guest_mem[agu1_ridx_c] || eff_pmm_priv_c;
      assign agu2_pm_en_c   = h_guest_mem[agu2_ridx_c] || eff_pmm_priv_c;

      assign agu0_pm_virt_c = h_guest_mem[agu0_ridx_c] ? h_pmm_virt_c : pmm_virt_c;
      assign agu1_pm_virt_c = h_guest_mem[agu1_ridx_c] ? h_pmm_virt_c : pmm_virt_c;
      assign agu2_pm_virt_c = h_guest_mem[agu2_ridx_c] ? h_pmm_virt_c : pmm_virt_c;

      assign agu0_pmlen_c   = agu_pmm_to_len(h_guest_mem[agu0_ridx_c] ? h_guest_pmm : eff_pmm_sel_c);
      assign agu1_pmlen_c   = agu_pmm_to_len(h_guest_mem[agu1_ridx_c] ? h_guest_pmm : eff_pmm_sel_c);
      assign agu2_pmlen_c   = agu_pmm_to_len(h_guest_mem[agu2_ridx_c] ? h_guest_pmm : eff_pmm_sel_c);

      mosaic_csa_agu u_agu0 (
          .seg_base_i     (agu0_seg_c),
          .rs1_i          (disp_mem_agu_rs1),
          .rs2_i          (disp_mem_agu_rs2),
          .scale_i        (disp_mem_agu_scale),
          .disp_sext_i    (agu0_disp_c),
          .addr32_mask_i  (rob_agu_addr32_q[agu0_ridx_c]),
          .linmem_en_i    (agu0_lm_en_c),
          .linmem_base_i  (csr_slinmem_base),
          .linmem_limit_i (csr_slinmem_limit),
          .access_bytes_i (agu0_bytes_c),
          .pmask_en_i     (agu0_pm_en_c),
          .pmask_paged_i  (agu0_pm_virt_c),
          .pmlen_i        (agu0_pmlen_c),
          .guest_off_o    (agu0_goff_unused_w),
          .va_raw_o       (disp_mem_agu_va_raw_c),
          .va_masked_o    (agu0_va_masked_w),
          .oob_fault_o    (disp_mem_agu_oob_c)
      );

      mosaic_csa_agu u_agu1 (
          .seg_base_i     (agu1_seg_c),
          .rs1_i          (disp_mem2_agu_rs1),
          .rs2_i          (disp_mem2_agu_rs2),
          .scale_i        (disp_mem2_agu_scale),
          .disp_sext_i    (agu1_disp_c),
          .addr32_mask_i  (rob_agu_addr32_q[agu1_ridx_c]),
          .linmem_en_i    (agu1_lm_en_c),
          .linmem_base_i  (csr_slinmem_base),
          .linmem_limit_i (csr_slinmem_limit),
          .access_bytes_i (agu1_bytes_c),
          .pmask_en_i     (agu1_pm_en_c),
          .pmask_paged_i  (agu1_pm_virt_c),
          .pmlen_i        (agu1_pmlen_c),
          .guest_off_o    (agu1_goff_unused_w),
          .va_raw_o       (disp_mem2_agu_va_raw_c),
          .va_masked_o    (agu1_va_masked_w),
          .oob_fault_o    (disp_mem2_agu_oob_c)
      );

      mosaic_csa_agu u_agu2 (
          .seg_base_i     (agu2_seg_c),
          .rs1_i          (disp_mem3_agu_rs1),
          .rs2_i          (disp_mem3_agu_rs2),
          .scale_i        (disp_mem3_agu_scale),
          .disp_sext_i    (agu2_disp_c),
          .addr32_mask_i  (rob_agu_addr32_q[agu2_ridx_c]),
          .linmem_en_i    (agu2_lm_en_c),
          .linmem_base_i  (csr_slinmem_base),
          .linmem_limit_i (csr_slinmem_limit),
          .access_bytes_i (agu2_bytes_c),
          .pmask_en_i     (agu2_pm_en_c),
          .pmask_paged_i  (agu2_pm_virt_c),
          .pmlen_i        (agu2_pmlen_c),
          .guest_off_o    (agu2_goff_unused_w),
          .va_raw_o       (disp_mem3_agu_va_raw_c),
          .va_masked_o    (agu2_va_masked_w),
          .oob_fault_o    (disp_mem3_agu_oob_c)
      );

      assign disp_mem_base_pm  = agu0_va_masked_w;
      assign disp_mem_imm_pm   = {CORE_XLEN{1'b0}};
      assign disp_mem2_base_pm = agu1_va_masked_w;
      assign disp_mem2_imm_pm  = {CORE_XLEN{1'b0}};
      assign disp_mem3_base_pm = agu2_va_masked_w;
      assign disp_mem3_imm_pm  = {CORE_XLEN{1'b0}};
    end else begin : g_legacy_agu
      assign disp_mem_agu_va_raw_c  = disp_mem_base + disp_mem_imm;
      assign disp_mem2_agu_va_raw_c = disp_mem2_base + disp_mem2_imm;
      assign disp_mem3_agu_va_raw_c = disp_mem3_base + disp_mem3_imm;
      assign disp_mem_agu_oob_c     = 1'b0;
      assign disp_mem2_agu_oob_c    = 1'b0;
      assign disp_mem3_agu_oob_c    = 1'b0;
      always_comb begin
        disp_mem_base_pm = mosaic_pkg::pmm_data_addr(
            disp_mem_base + disp_mem_imm,
            h_guest_mem[disp_mem_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]]
              ? h_guest_pmm : eff_pmm_sel_c,
            h_guest_mem[disp_mem_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]] || eff_pmm_priv_c,
            h_guest_mem[disp_mem_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]]
              ? h_pmm_virt_c : pmm_virt_c);
`ifdef MOSAIC_CORE_MUTANT_CBO_IGNORE_PMM
        if (disp_mem_size[2]) disp_mem_base_pm = disp_mem_base + disp_mem_imm;
`endif
        disp_mem_imm_pm  = {CORE_XLEN{1'b0}};
        disp_mem2_base_pm = mosaic_pkg::pmm_data_addr(
            disp_mem2_base + disp_mem2_imm,
            h_guest_mem[disp_mem2_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]]
              ? h_guest_pmm : eff_pmm_sel_c,
            h_guest_mem[disp_mem2_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]] || eff_pmm_priv_c,
            h_guest_mem[disp_mem2_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]]
              ? h_pmm_virt_c : pmm_virt_c);
        disp_mem2_imm_pm = {CORE_XLEN{1'b0}};
        disp_mem3_base_pm = mosaic_pkg::pmm_data_addr(
            disp_mem3_base + disp_mem3_imm,
            h_guest_mem[disp_mem3_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]]
              ? h_guest_pmm : eff_pmm_sel_c,
            h_guest_mem[disp_mem3_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]] || eff_pmm_priv_c,
            h_guest_mem[disp_mem3_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]]
              ? h_pmm_virt_c : pmm_virt_c);
        disp_mem3_imm_pm = {CORE_XLEN{1'b0}};
      end
    end
  endgenerate

  assign disp_store_addr   = disp_mem_base_pm + disp_mem_imm_pm;
  assign disp_store2_addr  = disp_mem2_base_pm + disp_mem2_imm_pm;
  assign disp_store3_addr  = disp_mem3_base_pm + disp_mem3_imm_pm;
  // A cache-block operation is a store-class macro whose *size* field names the
  // operation (4..7), not a byte count, so `store_fault_kind`'s alignment test
  // (which is `1 << size`) must not be applied to it: cmo.adoc's
  // norm:no_addr_misaligned_excep says a CMO instruction never raises an
  // address-misaligned exception. What is still checked is the region of the
  // effective address: asking with a byte access gives `store_fault_kind`'s
  // region/writability answer with no alignment demand, so a CBO to an address
  // that lies in no region -- or in a region no store may write -- is a store
  // access fault here, at the same point and with the same precision as the
  // existing non-cacheable misaligned store, and never reaches the cache.
  //
  // The block's *uniformity* across the region is deliberately not tested: if
  // the PMP/PMA of a cache block differ across it the behaviour is UNSPECIFIED
  // (cmo.adoc norm:cbo_rsv), and the region of the effective address is the
  // permitted choice.
  assign disp_store_fault = disp_mem_size[2]
                            ? store_fault_kind(disp_store_addr, mosaic_pkg::SZ_BYTE)
                            : store_fault_kind(disp_store_addr, disp_mem_size);
  assign disp_store2_fault = disp_mem2_size[2]
                             ? store_fault_kind(disp_store2_addr, mosaic_pkg::SZ_BYTE)
                             : store_fault_kind(disp_store2_addr, disp_mem2_size);
  assign disp_store3_fault = disp_mem3_size[2]
                             ? store_fault_kind(disp_store3_addr, mosaic_pkg::SZ_BYTE)
                             : store_fault_kind(disp_store3_addr, disp_mem3_size);
  // The region check is a *physical* test, so with paging turned on it cannot be
  // made on the effective address: a valid Sv39 mapping may have a virtual
  // address that lands in no region at all. It is therefore made only when
  // translation is off; with translation on, misalignment is still decided here
  // (it is a property of the low offset bits and is unaffected by translation)
  // and the region/PMP decision moves to the store's commit boundary, where the
  // physical address is known.
  //
  // Zicclsm (RVA23U64): "misaligned loads and stores to main memory regions with
  // both the cacheability and coherence PMAs must be supported". A misaligned
  // non-atomic store to a cacheable region is therefore *performed* by the
  // endpoint below (split across the 8-byte window), not refused here. A
  // misaligned store to a non-cacheable region, and a misaligned atomic (which
  // Zicclsm does not cover -- its atomicity is the optional Zama16b), keep the
  // dispatch-time trap, so the precise-state trap the existing cases assert is
  // preserved. With translation on the physical address is not known here, so
  // the store is allowed to allocate and the endpoint decides on the translated
  // address -- the same deferral the region check above already makes for a
  // paged store.
  logic disp_store_misalign_ok, disp_store2_misalign_ok, disp_store3_misalign_ok;
`ifdef MOSAIC_CORE_MUTANT_TRAP_MISALIGN_STORE
  // NEGATIVE CONTROL: the Zicclsm exemption is removed, so a misaligned store
  // to cacheable main memory is refused at dispatch exactly as it was before
  // the clause was implemented. CASE=core.zicclsm_misaligned must fail on the
  // store's misaligned trap.
  assign disp_store_misalign_ok  = 1'b0;
  assign disp_store2_misalign_ok = 1'b0;
  assign disp_store3_misalign_ok = 1'b0;
`else
  assign disp_store_misalign_ok = (disp_store_fault == STORE_MISALIGN) &&
      !(disp_mem_is_amo || disp_mem_is_lr || disp_mem_is_sc || disp_mem_amo_aq || disp_mem_amo_rl) &&
      (xlate_active_c || mosaic_cfg_pkg::mosaic_pa_cacheable(disp_store_addr));
  assign disp_store2_misalign_ok = (disp_store2_fault == STORE_MISALIGN) &&
      (xlate_active_c || mosaic_cfg_pkg::mosaic_pa_cacheable(disp_store2_addr));
  assign disp_store3_misalign_ok = (disp_store3_fault == STORE_MISALIGN) &&
      (xlate_active_c || mosaic_cfg_pkg::mosaic_pa_cacheable(disp_store3_addr));
`endif

  // HSV's address is a guest VA even while the CPU remains in HS/M. Its
  // legality and physical PMP/PMA checks are resolved at the precise head,
  // after guest translation, not against this virtual address at dispatch.
  // W4 v3.1 Phase 4B: 66-bit I08 linear-memory OOB faults from mosaic_csa_agu
  // always trap EXC_STORE_ACCESS even when Sv39/Sv48/Sv57 translation is active.
  assign disp_store_faults = disp_mem_valid && disp_mem_is_store &&
                             !h_guest_mem[disp_mem_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]] &&
                             (disp_mem_agu_oob_c ||
                              ((disp_store_fault == STORE_MISALIGN) &&
                               !disp_store_misalign_ok) ||
                              ((disp_store_fault == STORE_ACCESS) && !xlate_active_c));
  assign disp_store2_faults = disp_mem2_valid && disp_mem2_is_store &&
                              !h_guest_mem[disp_mem2_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]] &&
                              (disp_mem2_agu_oob_c ||
                               ((disp_store2_fault == STORE_MISALIGN) &&
                                !disp_store2_misalign_ok) ||
                               ((disp_store2_fault == STORE_ACCESS) && !xlate_active_c));
  assign disp_store3_faults = CORE_LSU_2L1S && disp_mem3_valid && disp_mem3_is_store &&
                              !h_guest_mem[disp_mem3_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]] &&
                              (disp_mem3_agu_oob_c ||
                               ((disp_store3_fault == STORE_MISALIGN) &&
                                !disp_store3_misalign_ok) ||
                               ((disp_store3_fault == STORE_ACCESS) && !xlate_active_c));

  // A store that faults takes the *completion* path and not the queue's: it is
  // never allocated into the store queue (the queue's contract is that only a
  // non-faulting store may reach memory) and its completion is the fault. A
  // store that does not fault takes the queue exactly as before.
  //
  // `fence_block_younger_c` is the FENCE/FENCE.I rule's younger-access block
  // (I-037): while a fence is staged, no memory macro is handed to a queue, so a
  // load or store younger than the fence cannot allocate until the fence has
  // retired. The refusal is here, at the one port both queues are fed from, so
  // "younger than the fence" is the same predicate for both.
  //
  // `!rob_flush_pulse` is the same rule for a redirect, and it closes a window
  // the queues cannot close themselves: their squash removes the entries
  // resident when it is applied, not one *inserted in that same cycle*. A macro
  // at the dispatch head is always younger than the redirecting instruction, so
  // it is dead work either way -- refusing the insert here means the queue never
  // holds an entry whose ROB slot the flush has already freed. Without it a
  // store inserted on the flush edge survives, is never authorised (its ROB
  // entry is gone) and blocks the queue head for ever; CASE=fence.code_and_data_order's
  // FENCE.I redirect is what exposed it.
  // An AMO, LR or SC is also refused while the atomic issue record is occupied
  // (I-039/I-040): at most one atomic macro is resident in the load queue, so
  // the record that carries its operation, operand and class can be a single
  // entry. An ordinary load is not refused -- it simply queues behind the
  // atomic, which is exactly the ordering the atomic needs.
`ifdef MOSAIC_CORE_MUTANT_FENCE_ACCESS_PAST
  assign fence_block_younger2_c = fence_pending && disp_mem2_is_store;
  assign fence_block_younger3_c = fence_pending && disp_mem3_is_store;
`else
  assign fence_block_younger2_c = fence_pending || sys_priv_wr_q;
  assign fence_block_younger3_c = fence_pending || sys_priv_wr_q;
`endif

  assign disp_mem_is_lasr_ld = !disp_mem_is_store && !disp_mem_is_amo && !disp_mem_is_lr &&
                               !disp_mem_is_sc && (disp_mem_amo_aq || disp_mem_amo_rl);
  assign disp_mem_is_atomic  = disp_mem_is_amo || disp_mem_is_lr || disp_mem_is_sc ||
                               disp_mem_is_lasr_ld;
  assign amo_alloc_c = disp_mem_valid && disp_mem_is_atomic && disp_mem_ready && !disp_mem_agu_oob_c;
  assign disp_mem_ready = !fence_block_younger_c && !(CORE_VEC_VIQ && vec_q_has_mem_c) &&
      !rob_flush_pulse && !br_rec_fire_c &&
      (disp_mem_is_store
      ? (disp_store_faults ? (CORE_WB_HAS_ST_PORT ? store_wb_ready_int : (lsu_wb_ready && !lq_result_valid && !cas_q_hi_wb_pend_q))
                           : (sq_alloc_ready && (disp_mem_data_valid || st_pend_has_free_c) &&
                              (CORE_WB_HAS_ST_PORT ? store_wb_ready_int : (lsu_wb_ready && !lq_result_valid && !cas_q_hi_wb_pend_q))))
      : (lq_alloc_ready && (!disp_mem_is_atomic || !amo_busy) &&
         (!(CORE_DUAL_DST && disp_mem_aux_wb_valid) || store_wb_ready_int)));

  logic st1_wb_use_c;
  assign st1_wb_use_c = disp_mem_is_store || (CORE_DUAL_DST && disp_mem_aux_wb_valid);
  assign disp_mem2_ready = CORE_DUAL_MEM && disp_mem_valid && disp_mem_ready &&
      !fence_block_younger2_c && !(CORE_VEC_VIQ && vec_q_has_mem_c) && !rob_flush_pulse && !br_rec_fire_c &&
      (disp_mem2_is_store
      ? (disp_store2_faults
         ? (st1_wb_use_c ? store2_wb_ready_int : store_wb_ready_int)
         : ((disp_mem_is_store ? sq_alloc2_ready : sq_alloc_ready) &&
            (disp_mem2_data_valid ? 1'b1 :
             ((disp_mem_is_store && !disp_mem_data_valid) ? st_pend_has_2free_c : st_pend_has_free_c)) &&
            (st1_wb_use_c ? store2_wb_ready_int : store_wb_ready_int)))
      : (disp_mem_is_store ? lq_alloc_ready : lq_alloc2_ready));

  // W4 v3.1 Phase 4B: Symmetric 2L2S 3-LSU ready & routing (supports 2L+1S AND 1L+2S!).
  // When disp_mem3 fires, dispatch guarantees at most 2 loads and at most 2 stores across {0,1,2}:
  //   - if disp_mem3 is a load  -> slots 0..1 hold <=1 load -> route to u_lq.alloc2 (or alloc1)
  //   - if disp_mem3 is a store -> slots 0..1 hold <=1 store -> route to u_sq.alloc (0 prior) or u_sq.alloc2 (1 prior)
  logic st_prior_one_c, st_prior_pend_c, st_wb_prior_one_c;
  assign st_prior_one_c    = disp_mem_is_store ^ disp_mem2_is_store;
  assign st_prior_pend_c   = (disp_mem_is_store && !disp_store_faults && !disp_mem_data_valid) ||
                             (disp_mem2_is_store && !disp_store2_faults && !disp_mem2_data_valid);
  assign st_wb_prior_one_c = st1_wb_use_c || disp_mem2_is_store;
  assign disp_mem3_ready = CORE_LSU_2L1S && disp_mem2_valid && disp_mem2_ready &&
      !fence_block_younger3_c && !(CORE_VEC_VIQ && vec_q_has_mem_c) && !rob_flush_pulse && !br_rec_fire_c &&
      (disp_mem3_is_store
      ? (!(disp_mem_is_store && disp_mem2_is_store) &&
         !(st1_wb_use_c && disp_mem2_is_store) &&
         (disp_store3_faults
          ? (st_wb_prior_one_c ? store2_wb_ready_int : store_wb_ready_int)
          : ((st_prior_one_c ? sq_alloc2_ready : sq_alloc_ready) &&
             (disp_mem3_data_valid ? 1'b1 : (st_prior_pend_c ? st_pend_has_2free_c : st_pend_has_free_c)) &&
             (st_wb_prior_one_c ? store2_wb_ready_int : store_wb_ready_int))))
      : ((disp_mem_is_store ^ disp_mem2_is_store) && lq_alloc2_ready));

  assign lq_alloc_from2_c  = CORE_DUAL_MEM && disp_mem_valid && disp_mem_is_store &&
                             disp_mem2_valid && !disp_mem2_is_store && disp_mem2_ready;
  assign lq_alloc2_from3_c = CORE_LSU_2L1S && disp_mem3_valid && !disp_mem3_is_store && disp_mem3_ready;
  assign st1_sq_ok_c       = disp_mem_valid && disp_mem_is_store && !disp_store_faults && disp_mem_ready;
  assign st2_sq_ok_c       = CORE_DUAL_MEM && disp_mem2_valid && disp_mem2_is_store &&
                             !disp_store2_faults && disp_mem2_ready;
  assign st3_sq_ok_c       = CORE_LSU_2L1S && disp_mem3_valid && disp_mem3_is_store &&
                             !disp_store3_faults && disp_mem3_ready;
  // Decouple u_sq alloc_valid from u_sq alloc_ready (avoids false comb loop under NUM_THREADS==2)
  assign sq_want1_c        = disp_mem_valid && disp_mem_is_store && !disp_store_faults &&
                             !fence_block_younger_c && !(CORE_VEC_VIQ && vec_q_has_mem_c) &&
                             !rob_flush_pulse && !br_rec_fire_c &&
                             (disp_mem_data_valid || st_pend_has_free_c) &&
                             (CORE_WB_HAS_ST_PORT ? store_wb_ready_int
                                                  : (lsu_wb_ready && !lq_result_valid && !cas_q_hi_wb_pend_q));
  assign sq_want2_c        = CORE_DUAL_MEM && disp_mem_valid &&
                             ((disp_mem_is_store && !disp_store_faults) ? sq_want1_c : disp_mem_ready) &&
                             disp_mem2_valid && disp_mem2_is_store && !disp_store2_faults &&
                             !fence_block_younger2_c && !(CORE_VEC_VIQ && vec_q_has_mem_c) &&
                             !rob_flush_pulse && !br_rec_fire_c &&
                             (disp_mem2_data_valid ? 1'b1
                                                   : ((disp_mem_is_store && !disp_mem_data_valid)
                                                      ? st_pend_has_2free_c : st_pend_has_free_c)) &&
                             (st1_wb_use_c ? store2_wb_ready_int : store_wb_ready_int);
  assign sq_want3_c        = CORE_LSU_2L1S && disp_mem_valid && disp_mem2_valid &&
                             !(disp_mem_is_store && disp_mem2_is_store) &&
                             !(st1_wb_use_c && disp_mem2_is_store) &&
                             ((disp_mem2_is_store && !disp_store2_faults) ? sq_want2_c : disp_mem2_ready) &&
                             disp_mem3_valid && disp_mem3_is_store && !disp_store3_faults &&
                             !fence_block_younger3_c && !(CORE_VEC_VIQ && vec_q_has_mem_c) &&
                             !rob_flush_pulse && !br_rec_fire_c &&
                             (disp_mem3_data_valid ? 1'b1 : (st_prior_pend_c ? st_pend_has_2free_c : st_pend_has_free_c)) &&
                             (st_wb_prior_one_c ? store2_wb_ready_int : store_wb_ready_int);
  assign sq_alloc_from2_c  = !sq_want1_c && sq_want2_c;
  assign sq_alloc_from3_c  = !sq_want1_c && !sq_want2_c && sq_want3_c;
  assign sq_alloc2_from3_c = (sq_want1_c ^ sq_want2_c) && sq_want3_c;

  assign lq_alloc_valid   = (disp_mem_valid && !disp_mem_is_store && disp_mem_ready) ||
                            lq_alloc_from2_c;
  assign lq_alloc2_valid  = (CORE_DUAL_MEM && disp_mem_valid && !disp_mem_is_store &&
                             disp_mem_ready && disp_mem2_valid && !disp_mem2_is_store &&
                             disp_mem2_ready) || lq_alloc2_from3_c;
  assign sq_alloc_valid   = sq_want1_c || sq_want2_c || sq_want3_c;
  assign sq_alloc2_valid  = (sq_want1_c && sq_want2_c) || sq_alloc2_from3_c;

  logic ld_aux_cmp_c;
  assign ld_aux_cmp_c     = CORE_DUAL_DST && disp_mem_valid && !disp_mem_is_store &&
                            disp_mem_aux_wb_valid && disp_mem_ready;
  assign st1_cmp_c        = disp_mem_valid && disp_mem_is_store && disp_mem_ready;
  assign st2_cmp_c        = CORE_DUAL_MEM && disp_mem2_valid && disp_mem2_is_store && disp_mem2_ready;
  assign st3_cmp_c        = CORE_LSU_2L1S && disp_mem3_valid && disp_mem3_is_store && disp_mem3_ready;
  assign st_sel2_c        = !(st1_cmp_c || ld_aux_cmp_c) && st2_cmp_c;
  assign st_sel3_c        = !(st1_cmp_c || ld_aux_cmp_c || st2_cmp_c) && st3_cmp_c;
  assign st2_use3_c       = ((st1_cmp_c || ld_aux_cmp_c) ^ st2_cmp_c) && st3_cmp_c;
  assign store_cmp_valid  = st1_cmp_c || st2_cmp_c || st3_cmp_c || ld_aux_cmp_c;
  assign store2_cmp_valid = ((st1_cmp_c || ld_aux_cmp_c) && (st2_cmp_c || st3_cmp_c)) ||
                            (st2_cmp_c && st3_cmp_c);

  // A store is complete when both its address/op and writeback handshake finish.
  // Wave 11C/12C-2: fused store patterns publish disp_mem_st_wb_val; Pattern 16/17
  // dual-dest loads reuse the idle store WB port to publish rd2 (uop_index=1) at dispatch.
  always_comb begin
`ifndef MOSAIC_FUS2_MUTANT_ST_DROP_RD0
    logic                 st1_has_wb_v, st2_has_wb_v;
    st1_has_wb_v = st_sel3_c ? (!disp_mem3_dst_x0 && !disp_store3_faults)
                 : (st_sel2_c ? (!disp_mem2_dst_x0 && !disp_store2_faults)
                              : (!disp_mem_dst_x0  && !disp_store_faults));
    st2_has_wb_v = st2_use3_c ? (!disp_mem3_dst_x0 && !disp_store3_faults)
                              : (!disp_mem2_dst_x0 && !disp_store2_faults);
`endif

    if (ld_aux_cmp_c) begin
      store_wb_ev.id          = {CORE_HART_ID, disp_mem_id[CORE_UOP_ID_W-1:CORE_UOP_W], CORE_UOP_W'(1)};
      store_wb_ev.dst.tag     = disp_mem_aux_wb_tag;
      store_wb_ev.dst.gen     = {{(CORE_PGEN_W - CORE_IGEN_W){1'b0}}, disp_mem_aux_wb_gen};
      store_wb_ev.dst.x0      = (disp_mem_aux_wb_tag == {CORE_TAG_W{1'b0}});
      store_wb_ev.value_valid = (disp_mem_aux_wb_tag != {CORE_TAG_W{1'b0}});
      store_wb_ev.value       = disp_mem_aux_wb_val;
      store_wb_ev.is_store    = 1'b0;
      store_wb_ev.is_load     = 1'b0;
      store_wb_ev.exc.valid   = 1'b0;
      store_wb_ev.exc.cause   = {CORE_XLEN{1'b0}};
      store_wb_ev.exc.tval    = {CORE_XLEN{1'b0}};
    end else begin
      store_wb_ev.id          = st_sel3_c ? disp_mem3_full_id : (st_sel2_c ? disp_mem2_full_id : disp_mem_full_id);
`ifdef MOSAIC_FUS2_MUTANT_ST_DROP_RD0
      // NEGATIVE CONTROL: drop fused-store rd0 writeback so rd0 is never updated
      store_wb_ev.dst.tag     = {CORE_TAG_W{1'b0}};
      store_wb_ev.dst.gen     = {CORE_PGEN_W{1'b0}};
      store_wb_ev.dst.x0      = 1'b1;
      store_wb_ev.value_valid = 1'b0;
      store_wb_ev.value       = {CORE_XLEN{1'b0}};
`else
      store_wb_ev.dst.tag     = st_sel3_c ? disp_mem3_dst_tag : (st_sel2_c ? disp_mem2_dst_tag : disp_mem_dst_tag);
      store_wb_ev.dst.gen     = {{(CORE_PGEN_W - CORE_IGEN_W){1'b0}},
                                 (st_sel3_c ? disp_mem3_dst_gen : (st_sel2_c ? disp_mem2_dst_gen : disp_mem_dst_gen))};
      store_wb_ev.dst.x0      = st_sel3_c ? disp_mem3_dst_x0  : (st_sel2_c ? disp_mem2_dst_x0  : disp_mem_dst_x0);
      store_wb_ev.value_valid = st1_has_wb_v;
      store_wb_ev.value       = st1_has_wb_v
                                ? (st_sel3_c ? disp_mem3_st_wb_val : (st_sel2_c ? disp_mem2_st_wb_val : disp_mem_st_wb_val))
                                : {CORE_XLEN{1'b0}};
`endif
      store_wb_ev.is_store    = 1'b1;
      store_wb_ev.is_load     = 1'b0;
      store_wb_ev.exc.valid   = st_sel3_c ? disp_store3_faults : (st_sel2_c ? disp_store2_faults : disp_store_faults);
      store_wb_ev.exc.cause   = (st_sel3_c ? disp_mem3_agu_oob_c : (st_sel2_c ? disp_mem2_agu_oob_c : disp_mem_agu_oob_c))
                                ? mosaic_pkg::EXC_STORE_ACCESS
                                : (((st_sel3_c ? disp_store3_fault : (st_sel2_c ? disp_store2_fault : disp_store_fault)) == STORE_MISALIGN)
                                   ? mosaic_pkg::EXC_STORE_MISALIGNED
                                   : mosaic_pkg::EXC_STORE_ACCESS);
      store_wb_ev.exc.tval    = st_sel3_c ? disp_store3_addr
                                          : (st_sel2_c ? disp_store2_addr : disp_store_addr);
    end

    store2_wb_ev.id          = st2_use3_c ? disp_mem3_full_id : disp_mem2_full_id;
`ifdef MOSAIC_FUS2_MUTANT_ST_DROP_RD0
    store2_wb_ev.dst.tag     = {CORE_TAG_W{1'b0}};
    store2_wb_ev.dst.gen     = {CORE_PGEN_W{1'b0}};
    store2_wb_ev.dst.x0      = 1'b1;
    store2_wb_ev.value_valid = 1'b0;
    store2_wb_ev.value       = {CORE_XLEN{1'b0}};
`else
    store2_wb_ev.dst.tag     = st2_use3_c ? disp_mem3_dst_tag : disp_mem2_dst_tag;
    store2_wb_ev.dst.gen     = {{(CORE_PGEN_W - CORE_IGEN_W){1'b0}}, (st2_use3_c ? disp_mem3_dst_gen : disp_mem2_dst_gen)};
    store2_wb_ev.dst.x0      = st2_use3_c ? disp_mem3_dst_x0  : disp_mem2_dst_x0;
    store2_wb_ev.value_valid = st2_has_wb_v;
    store2_wb_ev.value       = st2_has_wb_v ? (st2_use3_c ? disp_mem3_st_wb_val : disp_mem2_st_wb_val) : {CORE_XLEN{1'b0}};
`endif
    store2_wb_ev.is_store    = 1'b1;
    store2_wb_ev.is_load     = 1'b0;
    store2_wb_ev.exc.valid   = st2_use3_c ? disp_store3_faults : disp_store2_faults;
    store2_wb_ev.exc.cause   = (st2_use3_c ? disp_mem3_agu_oob_c : disp_mem2_agu_oob_c)
                               ? mosaic_pkg::EXC_STORE_ACCESS
                               : (((st2_use3_c ? disp_store3_fault : disp_store2_fault) == STORE_MISALIGN)
                                  ? mosaic_pkg::EXC_STORE_MISALIGNED
                                  : mosaic_pkg::EXC_STORE_ACCESS);
    store2_wb_ev.exc.tval    = st2_use3_c ? disp_store3_addr : disp_store2_addr;
  end

  // A load's completion carries the merged, sign-extended value the load queue
  // produced and the destination the entry carried with it.
  always_comb begin
    lq_wb_ev.id          = lq_result_id;
    lq_wb_ev.dst.tag     = lq_result_dst_tag;
    lq_wb_ev.dst.gen     = {{(CORE_PGEN_W - CORE_IGEN_W){1'b0}}, lq_result_dst_gen};
    lq_wb_ev.dst.x0      = lq_result_dst_x0;
    lq_wb_ev.value_valid = !lq_result_dst_x0;
    // F/D (I-050) and Zfhmin (I-093): a narrow FP load's result is NaN-boxed on
    // the way into the f-register -- the load itself zero-extends, and the box
    // bits are set to all ones here (32 bits above an flw's word, 48 above an
    // flh's halfword). The predicate was recorded at the load's memory insert,
    // so a double load and an integer load are untouched.
`ifdef MOSAIC_CORE_MUTANT_FP_HALF_NOBOX
    // NEGATIVE CONTROL (I-093): an flh's 16-bit result is NOT NaN-boxed, so the
    // f-register holds a value the register-file rule itself would read back as
    // the canonical half NaN. CASE=core.zfhmin_program's "flh f1, 0(x9)" check
    // names it.
    lq_wb_ev.value       = (fp_load_box_mem[lq_result_id.rob_index] == 2'b01)
                           ? {32'hFFFF_FFFF, lq_result_data[31:0]}
                           : lq_result_data;
`else
    lq_wb_ev.value       = (fp_load_box_mem[lq_result_id.rob_index] == 2'b01)
                           ? {32'hFFFF_FFFF, lq_result_data[31:0]}
                           : (fp_load_box_mem[lq_result_id.rob_index] == 2'b10)
                           ? {48'hFFFF_FFFF_FFFF, lq_result_data[15:0]}
                           : lq_result_data;
`endif
    lq_wb_ev.exc.valid   = lq_result_fault;
    lq_wb_ev.exc.cause   = lq_result_cause;
    lq_wb_ev.exc.tval    = lq_result_tval;
    lq_wb_ev.is_store    = 1'b0;
    lq_wb_ev.is_load     = 1'b1;
  end

  assign lq_wb_uv_blk_c  = CORE_UVRF_EN && uv_wbq_full_c && lq_result_valid  &&
                           (32'(lq_result_dst_tag)  >= 32'(CORE_UVRF_TAG_BASE));
  assign lq2_wb_uv_blk_c = CORE_UVRF_EN && uv_wbq_full_c && lq_result2_valid &&
                           (32'(lq_result2_dst_tag) >= 32'(CORE_UVRF_TAG_BASE));

  assign lsu_wb_valid      = cas_q_hi_wb_pend_q ? 1'b1
                           : (CORE_WB_HAS_ST_PORT ? (lq_result_valid && !lq_wb_uv_blk_c)
                                                  : (store_cmp_valid | (lq_result_valid && !lq_wb_uv_blk_c)));
  assign lsu_wb_ev         = cas_q_hi_wb_pend_q ? cas_q_hi_wb_ev
                           : ((!CORE_WB_HAS_ST_PORT && store_cmp_valid) ? store_wb_ev : lq_wb_ev);
  assign lq_result_ready   = cas_q_hi_wb_pend_q ? 1'b0
                           : (CORE_WB_HAS_ST_PORT ? (lsu_wb_ready && !lq_wb_uv_blk_c)
                                                  : (lsu_wb_ready && !store_cmp_valid && !lq_wb_uv_blk_c));

  always_comb begin
    lq2_wb_ev.id          = lq_result2_id;
    lq2_wb_ev.dst.tag     = lq_result2_dst_tag;
    lq2_wb_ev.dst.gen     = {{(CORE_PGEN_W - CORE_IGEN_W){1'b0}}, lq_result2_dst_gen};
    lq2_wb_ev.dst.x0      = lq_result2_dst_x0;
    lq2_wb_ev.value_valid = !lq_result2_dst_x0;
`ifdef MOSAIC_CORE_MUTANT_FP_HALF_NOBOX
    lq2_wb_ev.value       = (fp_load_box_mem[lq_result2_id.rob_index] == 2'b01)
                            ? {32'hFFFF_FFFF, lq_result2_data[31:0]}
                            : lq_result2_data;
`else
    lq2_wb_ev.value       = (fp_load_box_mem[lq_result2_id.rob_index] == 2'b01)
                            ? {32'hFFFF_FFFF, lq_result2_data[31:0]}
                            : (fp_load_box_mem[lq_result2_id.rob_index] == 2'b10)
                            ? {48'hFFFF_FFFF_FFFF, lq_result2_data[15:0]}
                            : lq_result2_data;
`endif
    lq2_wb_ev.exc.valid   = lq_result2_fault;
    lq2_wb_ev.exc.cause   = lq_result2_cause;
    lq2_wb_ev.exc.tval    = lq_result2_tval;
    lq2_wb_ev.is_store    = 1'b0;
    lq2_wb_ev.is_load     = 1'b1;
  end

  // ---------------------------------------------- authorisation and squash
  // Only a preflighted head store is authorised. The generic SQ array interface
  // is independent of this conservative core rule; unit users may commit more.
  // This core allocates one uop per macro, so every authorisation names uop zero.
`ifdef MOSAIC_CORE_MUTANT_STORE_PRECOMMIT
  logic precommit_c;
  logic [CORE_MEM_ID_W-1:0] sq_first_unauth_id;
  assign sq_first_unauth_id =
      sq_entry_pay[32'(sq_auth_cnt) * CORE_SQ_ENTRY_W + CORE_SQ_OFF_ID +: CORE_MEM_ID_W];
  assign precommit_c = (sq_count != sq_auth_cnt);
`endif
  for (genvar lane = 0; lane < CORE_RET_N; lane++) begin : g_store_commit_id
`ifdef MOSAIC_CORE_MUTANT_STORE_PRECOMMIT
    if (lane == 0) begin : g_precommit_id
      assign sq_commit_id[lane] = precommit_c ? sq_first_unauth_id :
          {CORE_HART_ID, rob_head_index[lane], rob_head_gen[lane], {CORE_UOP_W{1'b0}}};
    end else begin : g_ordinary_id
      assign sq_commit_id[lane] = {CORE_HART_ID, rob_head_index[lane], rob_head_gen[lane], {CORE_UOP_W{1'b0}}};
    end
`else
    assign sq_commit_id[lane] = {CORE_HART_ID, rob_head_index[lane], rob_head_gen[lane], {CORE_UOP_W{1'b0}}};
`endif
    if (lane > 0) begin : g_store_held
      assign sq_commit_valid[lane] = CORE_MULTI_ST_RET ? (rob_retire_ack[lane] && desc_is_store[lane]) : 1'b0;
    end
  end
`ifndef MOSAIC_CORE_MUTANT_STORE_PRECOMMIT
  assign sq_commit_valid[0] = rob_retire_ack[0] && desc_is_store[0];
`else
  assign sq_commit_valid[0] = (rob_retire_ack[0] && desc_is_store[0]) || precommit_c;
`endif

  // A redirect withdraws everything the recovery decided is dead. The whole
  // queue is the correct region here and is what the store queue is built for:
  // an authorised store that has not drained is *spared* by the watermark rule,
  // and head retirement authorises its store in the same cycle, leaving no
  // retired-but-unauthorised store for a whole-queue flush to lose. The region
  // inputs are driven with the redirecting branch's own identity (it is the ROB
  // head in the cycle the redirect is issued) rather than left dangling, so the
  // narrower rule is a one-line change the day the conservative recovery is
  // replaced and younger work really does sit in these queues.
  assign sq_squash_valid = redirect_valid;
  assign sq_squash_all   = 1'b1;
  assign sq_squash_from  = rob_head_index[0];
  assign sq_squash_tail  = rob_alloc_ptr;
  assign sq_squash_gen   = rob_head_gen[0];
  // Flush the load path on trap_decision (cycle C) rather than redirect_valid
  // (cycle C+1) so speculative loads behind a trapping head cannot enter u_lsu
  // on C and issue to dmem on C+1. Keep the pulse strictly 1 cycle wide per
  // trap so mosaic_lsu_endpoint cancels any unaccepted beat on C+1 without
  // holding mem_req_valid_o via flush_i.
  always_ff @(posedge clk) begin
    if (rst) lq_trap_flushed_q <= 1'b0;
    else     lq_trap_flushed_q <= trap_decision || rob_head_replay_c;
  end
  assign lq_flush        = trap_decision || rob_head_replay_c || (redirect_valid && !lq_trap_flushed_q);

  // A memory insert that was offered and not taken. Counted, because a stall
  // here is the only thing that can hold a memory macro in dispatch and the
  // number is the evidence that the back-pressure path was exercised.
  always_ff @(posedge clk) begin
    if (rst) begin
      mem_ins_stall_ctr <= 32'd0;
    end else if (disp_mem_valid && !disp_mem_ready) begin
      mem_ins_stall_ctr <= mem_ins_stall_ctr + 32'd1;
    end
  end

  assign o_mem_lq_alloc       = lq_alloc_ctr;
  assign o_mem_lq_issue       = lq_issue_ctr;
  assign o_mem_lq_done        = lq_done_ctr;
  assign o_mem_lq_blocked     = lq_blocked_ctr;
  assign o_mem_lq_fwd_bytes   = lq_fwd_byte_ctr;
  assign o_mem_lq_mem_bytes   = lq_mem_byte_ctr;
  assign o_mem_lq_fault       = lq_fault_ctr;
  assign o_mem_lq_query_mismatch = lq_mismatch_ctr;
  assign o_mem_lq_occupied    = 32'(lq_count);
  assign o_mem_sq_alloc       = sq_alloc_ctr;
  assign o_mem_sq_commit      = sq_commit_ctr;
  assign o_mem_sq_commit_stale= sq_commit_stale_ctr;
  assign o_mem_sq_drain       = sq_drain_ctr;
  assign o_mem_sq_squash      = sq_squash_ctr;
  assign o_mem_sq_spared      = sq_spared_ctr;
  assign o_mem_sq_occupied    = 32'(sq_count);
  assign o_mem_sq_auth        = 32'(sq_auth_cnt);
  assign o_mem_sq_fault       = sq_fault_ctr;
  assign o_mem_lsu_txn        = lsu_txn_ctr;
  assign o_mem_lsu_misaligned = lsu_misaligned_ctr;
  assign o_mem_lsu_access_fault = lsu_access_fault_ctr;
  // "A transaction is outstanding" now means the whole path, not only the
  // endpoint (I-038): a device access taken into the serializer's register is
  // outstanding before the endpoint accepts it, and the FENCE/FENCE.I rule above
  // uses the same conjunction.
  assign o_mem_lsu_busy       = !mem_path_idle;
  assign o_mem_ins_stall      = mem_ins_stall_ctr;
  assign o_mem_squash_valid   = sq_squash_valid;




  /* verilator lint_on PINCONNECTEMPTY */
  /* verilator lint_on UNUSEDPARAM */
endmodule : mosaic_core_l1d_lsu_ctrl

`default_nettype wire
