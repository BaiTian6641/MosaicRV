// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_core_fe_fetch_ftq -- Frontend Fetch Control, LBUF, FTQ, Loop Buffer & Sync-Pred SRAM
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

module mosaic_core_fe_fetch_ftq
  import mosaic_core_internal_pkg::*;
#(
    parameter int unsigned           HART_ID = 1,
    parameter logic [63:0]           RESET_PC = '0,
    parameter bit                    SYNC_PRED_SRAM = 1'b0,
    parameter bit                    HIER_MMU_V31_EN = 1'b0,
    parameter bit                    POD_F2_LEAN = 1'b0,
    parameter bit                    CORE_BR_EXEC_RECOVER = 1'b0,
    parameter bit                    CORE_FTQ_LBUF = 1'b0,
    parameter bit                    CORE_FUSION_2TO1 = 1'b0,
    parameter int unsigned           FE_PREFUS_W = 1,
    parameter int unsigned           FE_PREFUS_CNT_W = 1,
    parameter int unsigned           FE_PREFUS_IDX_W = 1,
    parameter int unsigned           CORE_BR_CKPT_W = 1,
    parameter int unsigned           CORE_BR_CKPT_N = 1,
    parameter int unsigned           FE_LBUF_LINES_EFF = 1,
    parameter int unsigned           FE_LBUF_SETS = 1,
    parameter int unsigned           FE_LBUF_SET_W = 1,
    parameter int unsigned           FE_LBUF_TAG_W = 1,
    parameter int unsigned           FTQ_N = 1,
    parameter int unsigned           FTQ_PTR_W = 1,
    parameter int unsigned           FTQ_CNT_W = 1,
    parameter int unsigned           FTQ_NFTC_N = 1,
    parameter int unsigned           FTQ_NFTC_W = 1,
    parameter int unsigned           LB_ROWS = 1,
    parameter int unsigned           LB_ROW_W = 1,
    parameter int unsigned           FE_PFIFO_N = 1,
    parameter int unsigned           FE_PFIFO_CNT_W = 1,
    parameter int unsigned           CORE_BOT_N = 1,
    parameter int unsigned           CORE_BOT_W = 1,
    parameter int unsigned           BPU_UPDQ_N = 1,
    parameter int unsigned           BPU_UPDQ_PTR_W = 1,
    parameter int unsigned           BPU_UPDQ_CNT_W = 1
) (
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                              arb_sys_redirect,
    input  logic [CORE_BOT_N-1:0]             bot_bpu_trained_q,
    input  logic [63:0]                       bot_ghr_hi_q [0:CORE_BOT_N-1],
    input  logic [63:0]                       bot_ghr_q [0:CORE_BOT_N-1],
    input  logic [CORE_BOT_N-1:0]             bot_is_branch_q,
    input  logic [CORE_BOT_N-1:0]             bot_is_call_q,
    input  logic [CORE_BOT_N-1:0]             bot_is_jal_q,
    input  logic [CORE_BOT_N-1:0]             bot_is_jalr_q,
    input  logic [CORE_BOT_N-1:0]             bot_is_ret_q,
    input  logic [2:0]                        bot_len_q [0:CORE_BOT_N-1],
    input  logic [CORE_BOT_N-1:0]             bot_misp_q,
    input  logic [15:0]                       bot_phr_q [0:CORE_BOT_N-1],
    input  logic [CORE_BOT_N-1:0]             bot_recovered_q,
    input  logic [CORE_BOT_N-1:0]             bot_res_taken_q,
    input  logic [CORE_XLEN-1:0]              bot_target_q [0:CORE_BOT_N-1],
    input  logic [63:0]                       bpu_misp_upd_ghr64_q,
    input  logic [63:0]                       bpu_misp_upd_ghr_hi_q,
    input  logic                              bpu_misp_upd_is_br_q,
    input  logic                              bpu_misp_upd_is_cal_q,
    input  logic                              bpu_misp_upd_is_ind_q,
    input  logic                              bpu_misp_upd_is_jmp_q,
    input  logic                              bpu_misp_upd_is_ret_q,
    input  logic [2:0]                        bpu_misp_upd_len_q,
    input  logic [CORE_XLEN-1:0]              bpu_misp_upd_pc_q,
    input  logic [15:0]                       bpu_misp_upd_phr16_q,
    input  logic                              bpu_misp_upd_taken_q,
    input  logic [CORE_XLEN-1:0]              bpu_misp_upd_tgt_q,
    input  logic                              bpu_misp_upd_v_q,
    input  logic [BPU_UPDQ_CNT_W-1:0]         bpu_upd_cnt_q,
    input  logic [63:0]                       bpu_upd_ghr64_q [0:BPU_UPDQ_N-1],
    input  logic [63:0]                       bpu_upd_ghr_hi_q [0:BPU_UPDQ_N-1],
    input  logic [BPU_UPDQ_PTR_W-1:0]         bpu_upd_head_q,
    input  logic [BPU_UPDQ_N-1:0]             bpu_upd_is_br_q,
    input  logic [BPU_UPDQ_N-1:0]             bpu_upd_is_cal_q,
    input  logic [BPU_UPDQ_N-1:0]             bpu_upd_is_ind_q,
    input  logic [BPU_UPDQ_N-1:0]             bpu_upd_is_jmp_q,
    input  logic [BPU_UPDQ_N-1:0]             bpu_upd_is_ret_q,
    input  logic [2:0]                        bpu_upd_len_q [0:BPU_UPDQ_N-1],
    input  logic [BPU_UPDQ_N-1:0]             bpu_upd_lp_only_q,
    input  logic [BPU_UPDQ_N-1:0]             bpu_upd_misp_q,
    input  logic [CORE_XLEN-1:0]              bpu_upd_pc_q [0:BPU_UPDQ_N-1],
    input  logic [15:0]                       bpu_upd_phr16_q [0:BPU_UPDQ_N-1],
    input  logic [BPU_UPDQ_N-1:0]             bpu_upd_taken_q,
    input  logic [CORE_XLEN-1:0]              bpu_upd_tgt_q [0:BPU_UPDQ_N-1],
    input  logic [CORE_IDX_W-1:0]             br_ckpt_misp_dist_c,
    input  logic                              br_ckpt_misp_found_c,
    input  logic [CORE_IDX_W-1:0]             br_ckpt_misp_idx_c,
    input  logic [CORE_BR_CKPT_N-1:0]         br_ckpt_pc_bit_q,
    input  logic                              br_rec_fire_c,
    input  logic [CORE_BR_CKPT_W-1:0]         br_rec_id_c,
    input  logic [CORE_IDX_W-1:0]             br_rec_idx_c,
    input  logic [CORE_XLEN-1:0]              br_rec_tgt_c,
    input  logic                              cache_en_i,
    input  logic                              cache_fence_busy,
    input  logic                              chimera_inj_en_i,
    input  logic                              clk,
    input  logic [63:0]                       csr_hgatp,
    input  logic [63:0]                       csr_hgatp_prev_q,
    input  logic                              csr_mret_valid,
    input  logic [63:0]                       csr_mseccfg,
    input  logic                              csr_mseccfg_we,
    input  logic                              csr_pmp_we,
    input  logic [1:0]                        csr_priv,
    input  logic [63:0]                       csr_satp,
    input  logic                              csr_sret_commit,
    input  logic                              csr_v,
    input  logic                              csr_v_prev_q,
    input  logic [63:0]                       csr_vsatp,
    input  logic [63:0]                       csr_vsatp_prev_q,
    input  logic                              cvm_active_c,
    input  logic [CORE_XLEN-1:0]              cvm_bot_bpu_pc_w [0:CORE_BOT_N-1],
    input  logic [CORE_BOT_N-1:0]             cvm_bot_is_cvm_w,
    input  logic                              cvm_enter_pulse_w,
    input  logic                              cvm_exit_pulse_w,
    input  logic                              cvm_fus_no_mem_w,
    input  logic [63:0]                       cvm_ic_req_addr_c,
    input  logic                              cvm_ic_req_valid_c,
    input  logic [1:0]                        cvm_inj_bpu_pc21_w,
    input  logic [CORE_DECODE_W-1:0]          cvm_inj_is_call_w,
    input  logic [CORE_DECODE_W-1:0]          cvm_inj_is_ret_w,
    input  logic                              cvm_pred_q_is_jmp_w,
    input  logic [CORE_XLEN-1:0]              cvm_pred_q_pc_w,
    input  logic [CORE_XLEN-1:0]              cvm_pred_q_s2_pc_w,
    input  logic                              cvm_pred_q_s2_valid_w,
    input  logic                              cvm_pred_q_valid_w,
    input  logic                              cvm_spec_br_taken_w,
    input  logic                              cvm_spec_br_valid_w,
    input  logic [CORE_XLEN-1:0]              cvm_sras_link_w,
    input  logic                              cvm_sras_pop_w,
    input  logic                              cvm_sras_push_w,
    input  logic                              dbuf_hold,
    input  logic                              dbuf_purge,
    input  logic                              dbuf_room,
    input  mosaic_uop_pkg::mem_req_t          dc_cpu_req,
    input  logic                              dc_cpu_req_ready,
    input  logic                              dc_cpu_req_valid,
    input  mosaic_uop_pkg::mem_rsp_t          dc_cpu_rsp,
    input  logic                              dc_cpu_rsp_ready,
    input  logic                              dc_cpu_rsp_valid,
    input  mosaic_uop_pkg::mem_req_t          dc_mem_req,
    input  logic                              dc_mem_req_cpu,
    input  logic [CORE_DC_ID_W-1:0]           dc_mem_req_id,
    input  logic [1:0]                        dc_mem_req_pbmt,
    input  logic                              dc_mem_req_ready,
    input  logic                              dc_mem_req_valid,
    input  mosaic_uop_pkg::mem_rsp_t          dc_mem_rsp,
    input  logic                              dc_mem_rsp_ready,
    input  logic                              dc_mem_rsp_valid,
    input  logic                              dcache_flush,
    input  logic                              dcache_flush_done,
    input  logic [63:0]                       dcache_inv_addr,
    input  logic                              dcache_inv_valid,
    input  logic                              dmem_cpu_owner,
    input  logic [1:0]                        eff_priv_c,
    input  logic                              ext_admit_hold_i,
    input  logic                              ext_write_valid,
    input  logic [63:0]                       fe_arch_ghr_hi_q,
    input  logic [63:0]                       fe_arch_ghr_q,
    input  logic [15:0]                       fe_arch_phr_q,
    input  logic                              fe_bpu_en_i,
    input  logic [CORE_IDX_W-1:0]             fe_cmt_ctrl_idx_c,
    input  logic                              fe_cmt_ctrl_misp_c,
    input  logic [CORE_XLEN-1:0]              fe_cmt_ctrl_pc_c,
    input  logic                              fe_cmt_ctrl_valid_c,
    input  logic [FE_PREFUS_CNT_W-1:0]        fe_consumed_raw_cnt_c,
    input  logic [CORE_XLEN-1:0]              fe_eff_next_pc_c,
    input  logic                              fe_fast_fetch_en_i,
    input  logic [CORE_RET_N-1:0]             fe_head_is_ctrl_c,
    input  logic [CORE_RET_N-1:0]             fe_head_mispred_c,
    input  logic [CORE_RET_N-1:0]             fe_head_res_ready_c,
    input  logic [FE_PFIFO_CNT_W-1:0]         fe_pf_cnt_q,
    input  logic                              fe_pol_csr_we_c,
    input  logic [31:0]                       fe_policy_eff_c,
    input  logic                              fe_pred_bpu_valid_w,
    input  logic                              fe_pred_btb_hit_w,
    input  logic                              fe_pred_q2_taken_w,
    input  logic                              fe_pred_q2_valid_w,
    input  logic                              fe_pred_taken_w,
    input  logic [CORE_XLEN-1:0]              fe_pred_target_w,
    input  logic [CORE_BOT_W-1:0]             fe_rob_bot_idx_q [0:CORE_ROB_N-1],
    input  logic [CORE_XLEN-1:0]              fe_sras_mem_q [0:15],
    input  logic [4:0]                        fe_sras_sp_q,
    input  logic [CORE_IDX_W-1:0]             fe_unckpt_misp_idx_q,
    input  logic                              fe_unckpt_misp_valid_q,
    input  logic                              fetch_out_fault,
    input  logic                              fetch_out_illegal,
    input  logic                              fetch_out_valid,
    input  logic [CORE_FETCH_CNT_W-1:0]       fetch_outstanding,
    input  logic                              fetch_pmp_page_uni_c,
    input  logic                              fetch_pmp_wait_c,
    input  logic                              fetch_redir_valid,
    input  logic [2:0]                        fetch_rsp_len,
    input  logic                              fetch_rsp_live,
    input  logic                              fetch_slot_free,
    input  logic                              fetch_xlate_active_c,
    input  logic [1:0]                        fus_inhibit_cnt_q,
    input  logic                              grp_can_accept,
    input  logic                              ic_cpu_req_ready,
    input  mosaic_uop_pkg::mem_rsp_t          ic_cpu_rsp,
    input  logic [CORE_EPOCH_W-1:0]           ic_cpu_rsp_epoch,
    input  logic [CORE_REQ_ID_W-1:0]          ic_cpu_rsp_id,
    input  logic [2:0]                        ic_cpu_rsp_len,
    input  logic [CORE_CACHE_LINE_BYTES*8-1:0] ic_cpu_rsp_line,
    input  logic                              ic_cpu_rsp_line_valid,
    input  logic                              ic_cpu_rsp_valid,
    input  logic                              icache_flush,
    input  logic                              icache_flush_done,
    input  logic [3:0]                        itlb_eff_pmp_c,
    input  logic                              itlb_hit_c,
    input  logic [63:0]                       itlb_hit_pa,
    input  logic [1:0]                        itlb_hit_pbmt,
    input  logic [63:0]                       itlb_unused_tval,
    input  logic [3:0]                        itlb_xl_cause,
    input  logic                              itlb_xl_fault,
    input  logic                              itlb_xl_guest,
    input  logic [63:0]                       itlb_xl_htinst,
    input  logic [63:0]                       itlb_xl_htval,
    input  logic [63:0]                       itlb_xl_pa,
    input  logic [1:0]                        itlb_xl_pbmt,
    input  logic                              itlb_xl_req_ready,
    input  logic                              itlb_xl_rsp_ready,
    input  logic                              itlb_xl_rsp_valid,
    input  logic [CORE_EPOCH_W-1:0]           leg_fetch_req_epoch,
    input  logic [CORE_REQ_ID_W-1:0]          leg_fetch_req_id,
    input  logic                              leg_fetch_rsp_ready,
    input  logic                              loc_snoop_all_i,
    input  logic [mosaic_cfg_pkg::MOSAIC_PMP_ENTRY_CFG_W-1:0] o_pmp_cfg,
    input  logic                              pmp_f2_allow,
    input  logic                              pmp_f2_lane_allow_c,
    input  logic                              pmp_fetch_allow,
    input  logic                              recovering,
    input  logic [CORE_XLEN-1:0]              redirect_pc,
    input  logic                              redirect_valid,
    input  logic [CORE_ROB_N-1:0]             rob_cvm_gfirst_w,
    input  logic [CORE_ROB_N-1:0]             rob_cvm_glast_w,
    input  logic [CORE_ROB_N-1:0]             rob_cvm_mid_macro_w,
    input  logic [CORE_ROB_N-1:0]             rob_fus_flag_q,
    input  logic [2:0]                        rob_fus_len0_q [0:CORE_ROB_N-1],
    input  logic                              rob_head0_cvm_no_irq_w,
    input  logic [7:0]                        rob_head0_cvm_pc_adj_w,
    input  logic [CORE_XLEN-1:0]              rob_head0_true_pc_c,
    input  logic [CORE_IDX_W-1:0]             rob_head_index [0:CORE_RET_N-1],
    input  logic [CORE_XLEN-1:0]              rob_head_pc [0:CORE_RET_N-1],
    input  logic                              rob_retire_ack [0:CORE_RET_N-1],
    input  logic                              rst,
    input  logic                              sys_exc,
    input  logic                              sys_fence_i_q,
    input  logic                              sys_hfence_gvma_q,
    input  logic                              sys_hfence_vvma_q,
    input  logic                              sys_sfence_vma_q,
    input  logic                              sys_sinval_vma_q,
    input  logic                              sys_wb_valid,
    input  logic                              tlb_hfence_gvma_valid,
    input  logic                              tlb_hfence_vvma_valid,
    input  logic                              tlb_satp_write,
    input  logic                              tlb_sfence_valid,
    input  logic                              trap_decision,
    input  logic                              v31_br_rec_is_tb_w,
    input  logic [CORE_XLEN-1:0]              v31_br_rec_ta_pc_w,
    input  logic                              v31_s0_hk_hold_native_c,
    input  logic [CORE_XLEN-1:0]              v31_s0_hk_next_pc_c,
    input  logic                              v31_s0_hk_pc_set_c,
    input  logic                              v31_smt_hold_native_c,
    input  logic                              v31_smt_ic_pend_c,
    input  logic [63:0]                       v31_smt_ic_req_addr_c,
    input  logic                              v31_smt_ic_req_valid_c,
    input  logic                              v31_smt_itlb_owner_w,
    input  logic [CORE_XLEN-1:0]              v31_ta_arch_pc_w,
    input  logic                              v31_unckpt_redir_tb_w,
    input  logic                              wfi_halt,
    input  logic                              xlate_active_c,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [CORE_IDX_W-1:0]             bpu_bypass_idx_c,
    output logic                              bpu_upd_pop_c,
    output logic                              csr_pmp_or_sec_we_c,
    output logic                              fe_any_redir_c,
    output logic                              fe_cross_pg_q,
    output logic                              fe_early_misp_hold_c,
    output logic                              fe_lb_multibr_hit_c,
    output logic                              fe_lb_replay_active_c,
    output logic                              fe_lbuf_ic_req_valid_c,
    output logic                              fe_lbuf_pmp_any_en_c,
    output logic                              fe_lbuf_req_q,
    output logic [63:0]                       fe_next_arch_ghr_c,
    output logic [63:0]                       fe_next_arch_ghr_hi_c,
    output logic [15:0]                       fe_next_arch_phr_c,
    output logic                              fe_p_cur_hit_c,
    output logic [7:0]                        fe_p_cur_wmask_c,
    output logic                              fe_p_lo_rvc_c,
    output logic [5:0]                        fe_p_off0_c,
    output logic [2:0]                        fe_p_w0_c,
    output logic [31:0]                       fe_pkt_bits_c [0:FE_PREFUS_W-1],
    output logic [FE_PREFUS_W-1:0]            fe_pkt_fault_c,
    output logic [FE_PREFUS_W-1:0]            fe_pkt_illegal_c,
    output logic                              fe_pkt_lbuf_hit_c,
    output logic [2:0]                        fe_pkt_len_c [0:FE_PREFUS_W-1],
    output logic                              fe_pkt_miss_req_c,
    output logic [CORE_XLEN-1:0]              fe_pkt_next_pc_c,
    output logic [CORE_XLEN-1:0]              fe_pkt_pc_c [0:FE_PREFUS_W-1],
    output logic [FE_PREFUS_W-1:0]            fe_pkt_pmp_c,
    output logic [FE_PREFUS_CNT_W-1:0]        fe_pkt_push_count_c,
    output logic                              fe_pkt_push_fire_c,
    output logic [FE_PREFUS_W-1:0]            fe_pkt_push_is_branch,
    output logic [FE_PREFUS_W-1:0]            fe_pkt_push_is_call,
    output logic [FE_PREFUS_W-1:0]            fe_pkt_push_is_ctrl,
    output logic [FE_PREFUS_W-1:0]            fe_pkt_push_is_jal,
    output logic [FE_PREFUS_W-1:0]            fe_pkt_push_is_jalr,
    output logic [FE_PREFUS_W-1:0]            fe_pkt_push_is_ret,
    output logic [CORE_XLEN-1:0]              fe_pkt_push_link_pc [0:FE_PREFUS_W-1],
    output logic                              fe_pkt_push_pred_taken [0:FE_PREFUS_W-1],
    output logic [CORE_XLEN-1:0]              fe_pkt_push_pred_target [0:FE_PREFUS_W-1],
    output logic [FE_PREFUS_W-1:0]            fe_pkt_push_ras_pop,
    output logic [FE_PREFUS_W-1:0]            fe_pkt_push_ras_push,
    output logic                              fe_pkt_push_valid_c,
    output logic [4:0]                        fe_pkt_xcause_c [0:FE_PREFUS_W-1],
    output logic [3:0]                        fe_pmp_f1_bytes_c,
    output logic                              fe_pred_in_is_br_c,
    output logic                              fe_pred_in_is_ind_c,
    output logic                              fe_pred_in_is_jmp_c,
    output logic                              fe_pred_in_is_ret_c,
    output logic [CORE_XLEN-1:0]              fe_pred_in_pc_c,
    output logic                              fe_pred_in_q2_b1t_c,
    output logic [CORE_XLEN-1:0]              fe_pred_in_q2_pc_c,
    output logic                              fe_pred_in_q2_valid_c,
    output logic                              fe_pred_in_valid_c,
    output logic                              fe_pred_out_btb_hit_c,
    output logic                              fe_pred_q_valid,
    output logic                              fe_pred_upd_block_misp_c,
    output logic [63:0]                       fe_pred_upd_ghr64_c,
    output logic [63:0]                       fe_pred_upd_ghr_hi_c,
    output logic                              fe_pred_upd_is_br_c,
    output logic                              fe_pred_upd_is_cal_c,
    output logic                              fe_pred_upd_is_ind_c,
    output logic                              fe_pred_upd_is_jmp_c,
    output logic                              fe_pred_upd_is_ret_c,
    output logic [CORE_XLEN-1:0]              fe_pred_upd_link_c,
    output logic                              fe_pred_upd_lp_only_c,
    output logic                              fe_pred_upd_misp_c,
    output logic [CORE_XLEN-1:0]              fe_pred_upd_pc_c,
    output logic [15:0]                       fe_pred_upd_phr16_c,
    output logic                              fe_pred_upd_skip_lp_c,
    output logic                              fe_pred_upd_taken_c,
    output logic [CORE_XLEN-1:0]              fe_pred_upd_tgt_c,
    output logic                              fe_pred_upd_valid_c,
    output logic                              fe_q_is_jalr_c,
    output logic                              fe_q_is_ret_c,
    output logic                              fe_q_xl_fault_seen_c,
    output logic [31:0]                       fe_sec_dom_tag_c,
    output logic                              fe_spec_br2_taken_c,
    output logic                              fe_spec_br2_valid_c,
    output logic                              fe_spec_br_taken_c,
    output logic                              fe_spec_br_valid_c,
    output logic                              fe_sram_hold_miss_c,
    output logic [CORE_XLEN-1:0]              fe_ta_redir_pc_c,
    output logic [CORE_XLEN-1:0]              fetch_next_pc,
    output logic [CORE_XLEN-1:0]              fetch_pc_q,
    output logic                              fetch_pmp_deny_c,
    output logic                              fetch_req_valid_int,
    output logic                              fetch_xl_cancel_c,
    output logic                              fetch_xl_go_c,
    output logic [63:0]                       fetch_xl_htinst_q,
    output logic [63:0]                       fetch_xl_htval_q,
    output logic                              fetch_xl_match_c,
    output logic                              fetch_xl_offer_c,
    output logic [63:0]                       fetch_xl_pa_c,
    output logic [1:0]                        fetch_xl_pbmt_c,
    output logic [3:0]                        fetch_xl_pmp_q,
    output logic [1:0]                        fetch_xl_state_q,
    output logic [63:0]                       fetch_xl_tval_pc_q,
    output logic [63:0]                       fetch_xl_tval_q,
    output logic                              fetch_xl_tval_valid_q,
    output logic [63:0]                       fetch_xl_va_c,
    output logic                              fetch_xl_want_c,
    output logic [FTQ_CNT_W-1:0]              ftq_cnt_q,
    output logic [4:0]                        grp_in_xcause,
    output mosaic_uop_pkg::mem_req_t          ic_cpu_req,
    output logic [CORE_EPOCH_W-1:0]           ic_cpu_req_epoch,
    output logic [CORE_REQ_ID_W-1:0]          ic_cpu_req_id,
    output logic                              ic_cpu_req_valid,
    output logic                              ic_cpu_rsp_ready,
    output logic                              itlb_xl_req_valid,
    output logic                              leg_ic_rsp_valid,
    output logic                              pmp_any_locked_c,
    output logic [63:0]                       pmp_f2_req_addr_c,
    output logic [3:0]                        pmp_f2_req_bytes_c,
    output logic                              pmp_smepmp_active_c,
    output logic [CORE_XLEN-1:0]              rob_br_pc_c [0:CORE_RET_N-1],
    output logic                              want_imem_req
);
  /* verilator lint_off UNUSEDPARAM */
  /* verilator lint_off PINCONNECTEMPTY */

  // Private internal signals moved from mosaic_core
  /* verilator lint_off UNUSEDSIGNAL */
  logic [CORE_XLEN-1:0]              fe_br_rec_ta_tgt_c;
  logic                              fe_cmt_is_indir_c;
  logic [15:0]                       fe_cross_lo16_q;
  logic [CORE_XLEN-1:0]              fe_cross_pc0_q;
  logic                              fe_early_misp_hit_c;
  logic                              fe_early_misp_pf_want_c;
  logic [CORE_XLEN-1:0]              fe_early_misp_tgt_c;
  logic [CORE_EPOCH_W-1:0]           fe_epoch_q;
  logic                              fe_ftq_pf_hit_c;
  logic [CORE_XLEN-1:0]              fe_ftq_pf_pc_c;
  logic                              fe_ftq_pf_v_c;
  logic                              fe_ftq_pf_want_c;
  logic                              fe_l0_hit_c;
  logic                              fe_l0_is_rvc_c;
  logic                              fe_lb_br2_taken_c;
  logic                              fe_lb_br_taken_c;
  logic                              fe_lb_cap_bad_c;
  logic                              fe_lb_cap_hit_tail_c;
  logic                              fe_lb_enter_replay_c;
  logic                              fe_lb_exit_c;
  logic                              fe_lb_inv_c;
  logic [LB_ROW_W-1:0]               fe_lb_nxt_row_c;
  logic [FE_PREFUS_IDX_W-1:0]        fe_lb_nxt_start_lane_c;
  logic                              fe_lb_sec_match_c;
  logic                              fe_lb_unroll2_c;
  logic [511:0]                      fe_lbuf_data_q [0:FE_LBUF_SETS-1][0:FE_LBUF_WAYS-1];
  logic [CORE_XLEN-1:0]              fe_lbuf_fault_pc_q;
  logic                              fe_lbuf_fault_q;
  logic                              fe_lbuf_lookahead_want_c;
  logic                              fe_lbuf_nxt_pf_want_c;
  logic [FE_LBUF_SETS-1:0]           fe_lbuf_repl_q;
  logic [2:0]                        fe_lbuf_req_beat_q;
  logic [CORE_EPOCH_W-1:0]           fe_lbuf_req_epoch_q;
  logic [CORE_REQ_ID_W-1:0]          fe_lbuf_req_id_q;
  logic                              fe_lbuf_req_is_lookahead_q;
  logic [63:3]                       fe_lbuf_req_pa_q;
  logic [FE_LBUF_SET_W-1:0]          fe_lbuf_req_set_q;
  logic                              fe_lbuf_req_stale_q;
  logic [63:3]                       fe_lbuf_req_target_pa_c;
  logic                              fe_lbuf_req_way_q;
  logic [FE_LBUF_TAG_W-1:0]          fe_lbuf_tag_q [0:FE_LBUF_SETS-1][0:FE_LBUF_WAYS-1];
  logic [FE_LBUF_WAYS-1:0]           fe_lbuf_valid_q [0:FE_LBUF_SETS-1];
  logic [7:0]                        fe_lbuf_wmask_q [0:FE_LBUF_SETS-1][0:FE_LBUF_WAYS-1];
  logic [63:0]                       fe_pa0_c;
  logic                              fe_pred_out_bpu_valid_c;
  logic                              fe_pred_out_q2_taken_c;
  logic                              fe_pred_out_q2_valid_c;
  logic                              fe_pred_out_taken_c;
  logic [CORE_XLEN-1:0]              fe_pred_out_target_c;
  logic                              fe_pred_q2_br1_taken_c;
  logic [CORE_XLEN-1:0]              fe_pred_q2_pc;
  logic                              fe_pred_q2_valid;
  logic                              fe_pred_q_is_branch;
  logic                              fe_pred_q_is_indir;
  logic                              fe_pred_q_is_jump;
  logic                              fe_pred_q_is_return;
  logic [CORE_XLEN-1:0]              fe_pred_q_pc;
  logic                              fe_pred_sync_wait_c;
  logic                              fe_pred_upd_block_q_c;
  logic                              fe_rsp_byp_cur_hit_c;
  logic                              fe_rsp_byp_v_c;
  logic [63:0]                       fe_sram_b0_v_w;
  logic [63:0]                       fe_sram_b1_v_w;
  logic [511:0]                      fe_sram_cur_data_c;
  logic                              fe_sram_cur_hit_c;
  logic [563:0]                      fe_sram_dout0_w [0:1];
  logic [563:0]                      fe_sram_dout1_w [0:1];
  logic                              fe_sram_ff_hit_c;
  logic                              fe_sram_hold_nxt_c;
  logic                              fe_sram_nxt_hit_c;
  logic                              fe_sram_prom_way_c;
  logic                              fe_sram_prom_we_c;
  logic [1:0]                        fe_sram_rd_v0_w;
  logic [1:0]                        fe_sram_rd_v1_w;
  logic [5:0]                        fe_sram_ridx_w [0:1];
  logic [4:0]                        fe_st_avail_w [0:7][0:1];
  logic [127:0]                      fe_st_snip_w [0:7][0:1];
  logic [62:0]                       fe_st_tag_w [0:7][0:1];
  logic [1:0]                        fe_st_v_w [0:7];
  logic                              fe_xl_fault_consume_c;
  logic                              fetch_exec_auth_c;
  logic                              fetch_f2_exec_auth_c;
  logic [4:0]                        fetch_xl_cause_q;
  logic                              fetch_xl_deliv_pending_c;
  logic                              fetch_xl_deliver_c;
  logic [63:0]                       fetch_xl_pa_q;
  logic [1:0]                        fetch_xl_pbmt_q;
  logic                              fetch_xl_ready_c;
  logic [63:0]                       fetch_xl_va_q;
  logic [FTQ_PTR_W-1:0]              ftq_head_q;
  logic [57:0]                       ftq_nftc_tag_q [0:FTQ_NFTC_N-1];
  logic [CORE_XLEN-1:0]              ftq_nftc_tgt_q [0:FTQ_NFTC_N-1];
  logic [FTQ_NFTC_N-1:0]             ftq_nftc_valid_q;
  logic [CORE_XLEN-1:0]              ftq_pc_q [0:FTQ_N-1];
  logic [FTQ_PTR_W-1:0]              ftq_pf_ptr_q;
  logic [CORE_XLEN-1:0]              ftq_prod_pc_q;
  logic [FTQ_PTR_W-1:0]              ftq_tail_q;
  logic [FTQ_N-1:0]                  ftq_valid_q;
  logic [CORE_XLEN-1:0]              lb_head_pc_q;
  logic [1:0]                        lb_ibr_resolved_q;
  logic [FE_PREFUS_IDX_W-1:0]        lb_ibr_tgt_lane_q [0:1];
  logic [CORE_XLEN-1:0]              lb_ibr_tgt_pc_q [0:1];
  logic [LB_ROW_W-1:0]               lb_ibr_tgt_row_q [0:1];
  logic [1:0]                        lb_ibr_valid_q;
  logic [LB_ROW_W-1:0]               lb_last_row_q;
  logic [31:0]                       lb_mem_bits_q [0:LB_ROWS-1][0:FE_PREFUS_W-1];
  logic [FE_PREFUS_IDX_W-1:0]        lb_mem_br1_lane_q [0:LB_ROWS-1];
  logic [FE_PREFUS_IDX_W-1:0]        lb_mem_br_lane_q [0:LB_ROWS-1];
  logic [FE_PREFUS_CNT_W-1:0]        lb_mem_cnt_q [0:LB_ROWS-1];
  logic [LB_ROWS-1:0]                lb_mem_has_br1_q;
  logic [LB_ROWS-1:0]                lb_mem_has_br_q;
  logic [LB_ROWS-1:0]                lb_mem_is_tail_q;
  logic [CORE_XLEN-1:0]              lb_mem_pc0_q [0:LB_ROWS-1];
  logic [31:0]                       lb_rd_bits_q [0:FE_PREFUS_W-1];
  logic                              lb_rd_br1_bwd_c;
  logic [FE_PREFUS_IDX_W-1:0]        lb_rd_br1_lane_q;
  logic [CORE_XLEN-1:0]              lb_rd_br1_link_c;
  logic [CORE_XLEN-1:0]              lb_rd_br1_tgt_c;
  logic                              lb_rd_br_bwd_c;
  logic [FE_PREFUS_IDX_W-1:0]        lb_rd_br_lane_q;
  logic [CORE_XLEN-1:0]              lb_rd_br_link_c;
  logic [CORE_XLEN-1:0]              lb_rd_br_tgt_c;
  logic [FE_PREFUS_CNT_W-1:0]        lb_rd_cnt_q;
  logic                              lb_rd_has_br1_q;
  logic                              lb_rd_has_br_q;
  logic                              lb_rd_is_tail_q;
  logic [2:0]                        lb_rd_len_c [0:FE_PREFUS_W-1];
  logic [CORE_XLEN-1:0]              lb_rd_next_pc_c;
  logic [CORE_XLEN-1:0]              lb_rd_pc0_q;
  logic [CORE_XLEN-1:0]              lb_rd_pc_c [0:FE_PREFUS_W-1];
  logic [LB_ROW_W-1:0]               lb_rd_row_q;
  logic [FE_PREFUS_IDX_W-1:0]        lb_rd_start_lane_q;
  logic [31:0]                       lb_row0_bits_q [0:FE_PREFUS_W-1];
  logic [FE_PREFUS_IDX_W-1:0]        lb_row0_br1_lane_q;
  logic [FE_PREFUS_IDX_W-1:0]        lb_row0_br_lane_q;
  logic [FE_PREFUS_CNT_W-1:0]        lb_row0_cnt_q;
  logic                              lb_row0_has_br1_q;
  logic                              lb_row0_has_br_q;
  logic                              lb_row0_is_tail_q;
  logic [CORE_XLEN-1:0]              lb_row0_pc0_q;
  logic [31:0]                       lb_sec_tag_q;
  logic [1:0]                        lb_state_q;
  logic [2:0]                        lb_tail_len_q;
  logic [CORE_XLEN-1:0]              lb_tail_pc_q;
  logic                              lb_valid_q;
  logic [LB_ROW_W-1:0]               lb_wr_row_q;
  /* verilator lint_on UNUSEDSIGNAL */

  // ==========================================================================
  // 1. Fetch
  // ==========================================================================
  // The request side: a request is issued whenever the frontend may run.
  // `pred_valid` is tied low, so the predictor offers no next PC and the
  // generator takes its fall-through arm -- the documented
  // `pred_next_valid ? pred_next_pc : last_pc + 4`, with the prediction side
  // disabled because this package cannot classify an instruction before it has
  // been fetched and decoded. Every taken branch therefore redirects; that is a
  // deliberate correctness-first choice, and recovery is what the case exercises.
  // Composition of the two readinesses, and they are different things:
  // `fetch_slot_free` is the fetch unit's credit for an outstanding request, and
  // `imem_req_ready` is the memory endpoint accepting one. The request is
  // offered to the memory whenever fetch has a credit, and is handed to fetch
  // only in the cycle the memory took it, so exactly one request is issued and
  // one slot is spent.
  // The WFI halt stops the front end the same way a recovery does: there is no
  // instruction to fetch until the wake event, and fetching ahead of it would
  // execute past the halt.
  // The front end is also held off while the cache fence (below) is writing the
  // data cache back and invalidating the instruction cache: a fetch issued in
  // that window would race the two steps it is ordering. The declaration sits
  // here rather than with the rest of the cache-path signals below, because
  // `want_imem_req` reads it and slang rejects a use that precedes its
  // declaration (Verilator accepts either order, so only the second tool sees it).
  logic                     leg_fetch_req_valid_int;
  logic                     leg_ic_cpu_req_valid;
  mosaic_uop_pkg::mem_req_t fe_lbuf_ic_req_c;
  logic [CORE_REQ_ID_W-1:0] fe_lbuf_req_id_c;
  logic [63:0]              fe_xl_va_req_c;
  logic                     fe_xl_ok0_c;
  logic                     fe_lbuf_inv_c;
  logic                     leg_fetch_fault_hold_q;
  logic                     leg_fetch_fault_block_c;

  assign fe_any_redir_c = fetch_redir_valid || br_rec_fire_c;

  always_ff @(posedge clk) begin
    if (rst || fe_any_redir_c) begin
      leg_fetch_fault_hold_q <= 1'b0;
    end else if (!fe_fast_fetch_en_i &&
                 ((leg_ic_rsp_valid && ic_cpu_rsp.fault && fetch_rsp_live) ||
                  fetch_out_fault)) begin
      leg_fetch_fault_hold_q <= 1'b1;
    end
  end

  assign leg_fetch_fault_block_c = !fe_fast_fetch_en_i &&
                                   (leg_fetch_fault_hold_q || fetch_out_fault ||
                                    (leg_ic_rsp_valid && ic_cpu_rsp.fault && fetch_rsp_live));

  assign want_imem_req      = !recovering && !wfi_halt && !cache_fence_busy &&
                              !leg_fetch_fault_block_c && !ext_admit_hold_i &&
                              !cvm_active_c && !chimera_inj_en_i;
  assign fetch_next_pc      = fetch_rsp_live
                              ? (fetch_pc_q + CORE_XLEN'(fetch_rsp_len))
                              : fetch_pc_q;

  assign fe_xl_va_req_c   = fe_fast_fetch_en_i
                            ? (fe_cross_pg_q ? (fetch_pc_q + CORE_XLEN'(2)) : fetch_pc_q)
                            : fetch_next_pc;
  assign fetch_xl_va_c    = (fetch_xl_state_q == FX_IDLE) ? fe_xl_va_req_c
                                                          : fetch_xl_va_q;
  assign fetch_xl_match_c = (fe_xl_va_req_c == fetch_xl_va_q);
  assign fetch_xl_deliv_pending_c = fe_fast_fetch_en_i
                                    ? 1'b0
                                    : (fetch_out_valid || fetch_out_illegal || fetch_out_fault);
  assign fetch_xl_want_c  = fe_fast_fetch_en_i
                            ? (want_imem_req && !fe_any_redir_c && !fe_lbuf_fault_q)
                            : (want_imem_req && fetch_slot_free && !fetch_xl_deliv_pending_c);
`ifdef MOSAIC_CORE_MUTANT_FETCH_XLATE_OFF
  assign fetch_xl_ready_c = !fetch_pmp_wait_c;
`else
  assign fetch_xl_ready_c = !fetch_pmp_wait_c &&
                            ((!fetch_xlate_active_c && (fetch_xl_state_q == FX_IDLE)) ||
                             ( fetch_xlate_active_c &&
                               (((fetch_xl_state_q == FX_READY) && fetch_xl_match_c) ||
                                ((fetch_xl_state_q == FX_IDLE) && itlb_hit_c))));
`endif
  assign fe_xl_ok0_c      = fetch_xl_ready_c;
  always_comb begin
    fetch_xl_pbmt_c = 2'd0;
`ifdef MOSAIC_CORE_MUTANT_FETCH_XLATE_OFF
    fetch_xl_pa_c = fe_xl_va_req_c;
`else
    fetch_xl_pa_c = fe_xl_va_req_c;
    if (fetch_xl_state_q == FX_READY) begin
      fetch_xl_pa_c   = fetch_xl_pa_q;
      fetch_xl_pbmt_c = fetch_xl_pbmt_q;
    end else if (fetch_xlate_active_c && (fetch_xl_state_q == FX_IDLE) && itlb_hit_c) begin
      fetch_xl_pa_c   = itlb_hit_pa;
      fetch_xl_pbmt_c = itlb_hit_pbmt;
    end
`endif
  end
  assign fe_pa0_c         = fetch_xl_pa_c;
  assign fetch_xl_go_c    = (fetch_xl_state_q == FX_IDLE) && !v31_smt_itlb_owner_w &&
                            fetch_xlate_active_c && !itlb_hit_c && fetch_xl_want_c &&
                            itlb_xl_req_ready;
  assign itlb_xl_req_valid = (fetch_xl_state_q == FX_WALK) ||
                             ((fetch_xl_state_q == FX_IDLE) && !v31_smt_itlb_owner_w &&
                              fetch_xlate_active_c && !itlb_hit_c && fetch_xl_want_c);
  assign fetch_xl_cancel_c = fe_any_redir_c || !fetch_xlate_active_c ||
                             ((fetch_xl_state_q == FX_WALK) && !fetch_xl_match_c &&
                              !itlb_xl_rsp_valid);
  assign fetch_xl_offer_c = !fe_fast_fetch_en_i && (fetch_xl_state_q == FX_FAULT) &&
                            fetch_xl_match_c && !fetch_xl_deliv_pending_c && !fetch_pmp_deny_c;
  assign fetch_xl_deliver_c = fetch_xl_offer_c && grp_can_accept && !dbuf_purge;
  assign grp_in_xcause = ((fetch_xl_state_q == FX_FAULT) && fetch_xl_match_c)
                         ? fetch_xl_cause_q
                         : mosaic_pkg::EXC_INSN_ACCESS[4:0];

  // ---------------------------------------------------- the fetch permission
  //
  // The physical memory protection check on an instruction access is made
  // *before* the request leaves, so a denied address is never presented to the
  // memory system at all -- the same structural statement the data path makes by
  // refusing in ST_IDLE. It is gated to the cycle in which no request is in
  // flight and none is being answered, because a denied fetch is delivered to
  // the front end as a fault macro rather than as a response, and one delivery
  // per cycle is all the decode buffer has room for. The cost is that a deny is
  // noticed one cycle later than it could be; the alternative is a second
  // delivery port.
  //
  // Instruction address translation exists now (I-046, the fetch side), so the
  // protection check is made on the *translated* physical address
  // (`fetch_xl_pa_c`), exactly as the store-commit PMP check uses the translated
  // address; PMP protects physical addresses. The check is only meaningful once
  // the translation has resolved, so it is gated on `fetch_xl_ready_c`. MPRV
  // still does not apply to fetch ("Instruction address-translation and
  // protection are unaffected by the setting of MPRV"), so the privilege is the
  // current one.
  assign fetch_exec_auth_c    = pmp_fetch_allow &&
                                core_pma_fetch_exec_ok(fetch_xl_pa_c, fetch_xl_pbmt_c);
  assign fetch_f2_exec_auth_c = pmp_f2_allow &&
                                core_pma_fetch_exec_ok(pmp_f2_req_addr_c, fetch_xl_pbmt_c);
  assign fetch_pmp_deny_c = !fe_fast_fetch_en_i && want_imem_req && fetch_slot_free &&
                            fetch_xl_ready_c &&
                            (fetch_outstanding == {CORE_FETCH_CNT_W{1'b0}}) &&
                            !fetch_rsp_live && !fetch_out_valid && !fetch_exec_auth_c;

  // ------------------------------------------------------- the L1 cache path
  /* verilator lint_off UNUSEDSIGNAL */
  /* verilator lint_on UNUSEDSIGNAL */

  /* verilator lint_off UNUSEDSIGNAL */
  /* verilator lint_on UNUSEDSIGNAL */

  assign leg_ic_cpu_req_valid   = !fe_fast_fetch_en_i && want_imem_req && fetch_slot_free &&
                                  fetch_xl_ready_c && !fetch_pmp_deny_c &&
                                  ((fetch_outstanding == {CORE_FETCH_CNT_W{1'b0}}) ||
                                   fetch_rsp_live);
  assign leg_fetch_req_valid_int= leg_ic_cpu_req_valid && ic_cpu_req_ready;
  assign leg_ic_rsp_valid       = !fe_fast_fetch_en_i && ic_cpu_rsp_valid;
  assign ic_cpu_req_valid       = chimera_inj_en_i ? 1'b0
                                : (cvm_active_c ? cvm_ic_req_valid_c
                                                : (v31_smt_ic_req_valid_c ? 1'b1
                                                                          : (fe_fast_fetch_en_i ? fe_lbuf_ic_req_valid_c : leg_ic_cpu_req_valid)));
  assign ic_cpu_req_id          = (cvm_active_c || v31_smt_ic_req_valid_c) ? {CORE_REQ_ID_W{1'b0}}
                                : (fe_fast_fetch_en_i ? fe_lbuf_req_id_c : leg_fetch_req_id);
  assign ic_cpu_req_epoch       = (cvm_active_c || v31_smt_ic_req_valid_c) ? fe_epoch_q
                                : (fe_fast_fetch_en_i ? fe_epoch_q : leg_fetch_req_epoch);
  assign ic_cpu_rsp_ready       = (cvm_active_c || v31_smt_ic_pend_c) ? 1'b1
                                : (fe_fast_fetch_en_i ? 1'b1 : leg_fetch_rsp_ready);
  assign fetch_req_valid_int    = leg_fetch_req_valid_int;

  always_comb begin
    if (cvm_active_c) begin
      ic_cpu_req        = '0;
      ic_cpu_req.we     = 1'b0;
      ic_cpu_req.addr   = cvm_ic_req_addr_c;
      ic_cpu_req.size   = mosaic_pkg::SZ_DBL;
      ic_cpu_req.wstrb  = {(CORE_XLEN/8){1'b0}};
      ic_cpu_req.wdata  = {CORE_XLEN{1'b0}};
      ic_cpu_req.amo    = 1'b0;
      ic_cpu_req.amo_op = mosaic_pkg::AMO_ADD;
      ic_cpu_req.aq     = 1'b0;
      ic_cpu_req.rl     = 1'b0;
    end else if (v31_smt_ic_req_valid_c) begin
      ic_cpu_req        = '0;
      ic_cpu_req.we     = 1'b0;
      ic_cpu_req.addr   = v31_smt_ic_req_addr_c;
      ic_cpu_req.size   = mosaic_pkg::SZ_DBL;
      ic_cpu_req.wstrb  = {(CORE_XLEN/8){1'b0}};
      ic_cpu_req.wdata  = {CORE_XLEN{1'b0}};
      ic_cpu_req.amo    = 1'b0;
      ic_cpu_req.amo_op = mosaic_pkg::AMO_ADD;
      ic_cpu_req.aq     = 1'b0;
      ic_cpu_req.rl     = 1'b0;
    end else if (fe_fast_fetch_en_i) begin
      ic_cpu_req = fe_lbuf_ic_req_c;
    end else begin
      ic_cpu_req        = '0;
      ic_cpu_req.we     = 1'b0;
      ic_cpu_req.addr   = fetch_xl_pa_c;
      ic_cpu_req.size   = mosaic_pkg::SZ_WORD;
      ic_cpu_req.wstrb  = {(CORE_XLEN/8){1'b0}};
      ic_cpu_req.wdata  = {CORE_XLEN{1'b0}};
      ic_cpu_req.amo    = 1'b0;
      ic_cpu_req.amo_op = mosaic_pkg::AMO_ADD;
      ic_cpu_req.aq     = 1'b0;
      ic_cpu_req.rl     = 1'b0;
    end
  end

  // =========================================================================
  // 1c. Wave 6 16-Entry 64B Fetch Line Buffer + Predecoder + 4-Table TAGE/iBTB
  // =========================================================================
`ifdef MOSAIC_FE_MUTANT_IBUF_STALE
  assign fe_lbuf_inv_c = rst || !fe_fast_fetch_en_i || tlb_satp_write || tlb_sfence_valid;
`else
  assign fe_lbuf_inv_c = rst || !fe_fast_fetch_en_i || cvm_active_c ||
                         icache_flush || (sys_wb_valid && !sys_exc && sys_fence_i_q) ||
                         tlb_satp_write || tlb_sfence_valid ||
                         tlb_hfence_vvma_valid || tlb_hfence_gvma_valid ||
                         (csr_v != csr_v_prev_q) ||
                         (csr_vsatp != csr_vsatp_prev_q) || (csr_hgatp != csr_hgatp_prev_q) ||
                         csr_pmp_or_sec_we_c ||
                         dcache_inv_valid || ext_write_valid;
`endif

  for (genvar lane = 0; lane < CORE_RET_N; lane++) begin : g_rob_br_pc
    assign rob_br_pc_c[lane] = rob_head_pc[lane] +
                               ((CORE_FUSION_2TO1 && rob_fus_flag_q[rob_head_index[lane]])
                                ? CORE_XLEN'(rob_fus_len0_q[rob_head_index[lane]])
                                : {CORE_XLEN{1'b0}});
  end

  // Wave 27 Phase 1B: CVM -> core BPU/RAS/BOT cross-section wires (0 overhead when cvm_active_c == 0)
  /* verilator lint_off UNUSEDSIGNAL */
  /* verilator lint_on UNUSEDSIGNAL */

  always_comb begin
    logic [63:0] ghr_v, ghr_hi_v;
    logic [15:0] phr_v;
    ghr_v    = fe_arch_ghr_q;
    ghr_hi_v = fe_arch_ghr_hi_q;
    phr_v    = fe_arch_phr_q;
    for (int unsigned l = 0; l < CORE_RET_N; l++) begin
      logic [CORE_BOT_W-1:0] bidx_v;
      logic [1:0]            phr_pc21_v;
      bidx_v     = fe_rob_bot_idx_q[rob_head_index[l]];
      phr_pc21_v = cvm_bot_is_cvm_w[bidx_v] ? cvm_bot_bpu_pc_w[bidx_v][2:1] : rob_br_pc_c[l][2:1];
      if (fe_head_is_ctrl_c[l] && fe_head_res_ready_c[l] &&
          rob_retire_ack[l] && !trap_decision && !redirect_valid &&
          bot_is_branch_q[bidx_v]) begin
        ghr_hi_v = {ghr_hi_v[62:0], ghr_v[63]};
        ghr_v    = {ghr_v[62:0], bot_res_taken_q[bidx_v]};
        if (bot_res_taken_q[bidx_v]) begin
          phr_v = {phr_v[14:0], phr_pc21_v[1] ^ phr_pc21_v[0]};
        end
      end
    end
    fe_next_arch_ghr_c    = ghr_v;
    fe_next_arch_ghr_hi_c = ghr_hi_v;
    fe_next_arch_phr_c    = phr_v;
  end

  assign fe_cmt_is_indir_c = fe_cmt_ctrl_valid_c &&
                             bot_is_jalr_q[fe_rob_bot_idx_q[fe_cmt_ctrl_idx_c]] &&
                             !bot_is_ret_q[fe_rob_bot_idx_q[fe_cmt_ctrl_idx_c]];

  logic                       bpu_bypass_valid_c, bpu_bypass_misp_c, bpu_bypass_lp_only_c;
  logic [CORE_XLEN-1:0]       bpu_bypass_pc_c;

  always_comb begin
    logic [CORE_BOT_W-1:0] cmt_bidx_v, rec_bidx_v, byp_bidx_v;
    cmt_bidx_v           = fe_rob_bot_idx_q[fe_cmt_ctrl_idx_c];
    rec_bidx_v           = fe_rob_bot_idx_q[br_rec_idx_c];
    bpu_bypass_valid_c   = 1'b0;
    bpu_bypass_idx_c     = rob_head_index[0];
    bpu_bypass_pc_c      = rob_br_pc_c[0];
    bpu_bypass_misp_c    = 1'b0;
    bpu_bypass_lp_only_c = 1'b0;
    fe_pred_upd_skip_lp_c = 1'b0;
    fe_pred_upd_lp_only_c = 1'b0;
    for (int unsigned l = 0; l < CORE_RET_N; l++) begin
      logic trained_v, need_upd_v;
      logic [CORE_BOT_W-1:0] hb_v;
      hb_v       = fe_rob_bot_idx_q[rob_head_index[l]];
      trained_v  = CORE_BR_EXEC_RECOVER && CORE_BPU_UPD_Q &&
                   bot_bpu_trained_q[hb_v];
      need_upd_v = !trained_v || bot_is_branch_q[hb_v];
      if (!bpu_bypass_valid_c &&
          fe_head_is_ctrl_c[l] && fe_head_res_ready_c[l] && need_upd_v &&
          rob_retire_ack[l] && !trap_decision && !redirect_valid) begin
        bpu_bypass_valid_c   = 1'b1;
        bpu_bypass_idx_c     = rob_head_index[l];
        bpu_bypass_pc_c      = cvm_bot_is_cvm_w[hb_v] ? cvm_bot_bpu_pc_w[hb_v] : rob_br_pc_c[l];
        bpu_bypass_misp_c    = fe_head_mispred_c[l];
        bpu_bypass_lp_only_c = trained_v;
      end
    end
    byp_bidx_v = fe_rob_bot_idx_q[bpu_bypass_idx_c];

    if (!CORE_BPU_UPD_Q) begin
      bpu_upd_pop_c        = 1'b0;
      fe_pred_upd_valid_c  = fe_cmt_ctrl_valid_c;
      fe_pred_upd_pc_c     = cvm_bot_is_cvm_w[cmt_bidx_v] ? cvm_bot_bpu_pc_w[cmt_bidx_v] : fe_cmt_ctrl_pc_c;
      fe_pred_upd_is_br_c  = bot_is_branch_q[cmt_bidx_v];
      fe_pred_upd_is_jmp_c = bot_is_jal_q[cmt_bidx_v] || bot_is_jalr_q[cmt_bidx_v];
      fe_pred_upd_is_cal_c = bot_is_call_q[cmt_bidx_v];
      fe_pred_upd_is_ret_c = bot_is_ret_q[cmt_bidx_v];
      fe_pred_upd_taken_c  = bot_res_taken_q[cmt_bidx_v];
      fe_pred_upd_tgt_c    = bot_target_q[cmt_bidx_v];
      fe_pred_upd_link_c   = fe_cmt_ctrl_pc_c + CORE_XLEN'(bot_len_q[cmt_bidx_v]);
      fe_pred_upd_misp_c   = fe_cmt_ctrl_misp_c;
      fe_pred_upd_is_ind_c = fe_cmt_is_indir_c;
      fe_pred_upd_ghr64_c  = fe_bpu_en_i
                           ? (fe_cmt_ctrl_valid_c ? bot_ghr_q[cmt_bidx_v] : fe_next_arch_ghr_c)
                           : 64'd0;
      fe_pred_upd_ghr_hi_c = 64'd0;
      fe_pred_upd_phr16_c  = fe_bpu_en_i
                           ? (fe_cmt_ctrl_valid_c ? bot_phr_q[cmt_bidx_v] : fe_next_arch_phr_c)
                           : 16'd0;
    end else if (br_rec_fire_c) begin
      bpu_upd_pop_c        = 1'b0;
      fe_pred_upd_valid_c  = 1'b0;
      fe_pred_upd_pc_c     = {CORE_XLEN{1'b0}};
      fe_pred_upd_is_br_c  = 1'b0;
      fe_pred_upd_is_jmp_c = 1'b0;
      fe_pred_upd_is_cal_c = 1'b0;
      fe_pred_upd_is_ret_c = 1'b0;
      fe_pred_upd_taken_c  = 1'b0;
      fe_pred_upd_tgt_c    = {CORE_XLEN{1'b0}};
      fe_pred_upd_link_c   = {CORE_XLEN{1'b0}};
      fe_pred_upd_misp_c   = 1'b0;
      fe_pred_upd_is_ind_c = 1'b0;
      if (bot_is_branch_q[rec_bidx_v]) begin
        fe_pred_upd_ghr64_c  = {bot_ghr_q[rec_bidx_v][62:0], bot_res_taken_q[rec_bidx_v]};
        fe_pred_upd_ghr_hi_c = {bot_ghr_hi_q[rec_bidx_v][62:0], bot_ghr_q[rec_bidx_v][63]};
        fe_pred_upd_phr16_c  = bot_res_taken_q[rec_bidx_v]
                             ? {bot_phr_q[rec_bidx_v][14:0], br_ckpt_pc_bit_q[br_rec_id_c]}
                             : bot_phr_q[rec_bidx_v];
      end else begin
        fe_pred_upd_ghr64_c  = bot_ghr_q[rec_bidx_v];
        fe_pred_upd_ghr_hi_c = bot_ghr_hi_q[rec_bidx_v];
        fe_pred_upd_phr16_c  = bot_phr_q[rec_bidx_v];
      end
    end else if (fetch_redir_valid || redirect_valid || !fe_bpu_en_i) begin
      bpu_upd_pop_c        = 1'b0;
      fe_pred_upd_valid_c  = 1'b0;
      fe_pred_upd_pc_c     = {CORE_XLEN{1'b0}};
      fe_pred_upd_is_br_c  = 1'b0;
      fe_pred_upd_is_jmp_c = 1'b0;
      fe_pred_upd_is_cal_c = 1'b0;
      fe_pred_upd_is_ret_c = 1'b0;
      fe_pred_upd_taken_c  = 1'b0;
      fe_pred_upd_tgt_c    = {CORE_XLEN{1'b0}};
      fe_pred_upd_link_c   = {CORE_XLEN{1'b0}};
      fe_pred_upd_misp_c   = 1'b0;
      fe_pred_upd_is_ind_c = 1'b0;
      fe_pred_upd_ghr64_c  = fe_bpu_en_i ? fe_next_arch_ghr_c    : 64'd0;
      fe_pred_upd_ghr_hi_c = fe_bpu_en_i ? fe_next_arch_ghr_hi_c : 64'd0;
      fe_pred_upd_phr16_c  = fe_bpu_en_i ? fe_next_arch_phr_c    : 16'd0;
    end else if (CORE_BR_EXEC_RECOVER && bpu_misp_upd_v_q && !fe_pred_upd_block_misp_c) begin
      bpu_upd_pop_c         = 1'b0;
      fe_pred_upd_valid_c   = 1'b1;
      fe_pred_upd_skip_lp_c = 1'b1;
      fe_pred_upd_pc_c      = bpu_misp_upd_pc_q;
      fe_pred_upd_is_br_c   = bpu_misp_upd_is_br_q;
      fe_pred_upd_is_jmp_c  = bpu_misp_upd_is_jmp_q;
      fe_pred_upd_is_cal_c  = bpu_misp_upd_is_cal_q;
      fe_pred_upd_is_ret_c  = bpu_misp_upd_is_ret_q;
      fe_pred_upd_taken_c   = bpu_misp_upd_taken_q;
      fe_pred_upd_tgt_c     = bpu_misp_upd_tgt_q;
      fe_pred_upd_link_c    = bpu_misp_upd_pc_q + CORE_XLEN'(bpu_misp_upd_len_q);
      fe_pred_upd_misp_c    = 1'b1;
      fe_pred_upd_is_ind_c  = bpu_misp_upd_is_ind_q;
      fe_pred_upd_ghr64_c   = bpu_misp_upd_ghr64_q;
      fe_pred_upd_ghr_hi_c  = bpu_misp_upd_ghr_hi_q;
      fe_pred_upd_phr16_c   = bpu_misp_upd_phr16_q;
    end else if (bpu_upd_cnt_q == {BPU_UPDQ_CNT_W{1'b0}}) begin
      bpu_upd_pop_c         = 1'b0;
      fe_pred_upd_valid_c   = bpu_bypass_valid_c && !fe_pred_upd_block_q_c;
      fe_pred_upd_lp_only_c = bpu_bypass_lp_only_c;
      fe_pred_upd_pc_c      = bpu_bypass_pc_c;
      fe_pred_upd_is_br_c   = bot_is_branch_q[byp_bidx_v];
      fe_pred_upd_is_jmp_c  = bot_is_jal_q[byp_bidx_v] || bot_is_jalr_q[byp_bidx_v];
      fe_pred_upd_is_cal_c  = bot_is_call_q[byp_bidx_v];
      fe_pred_upd_is_ret_c  = bot_is_ret_q[byp_bidx_v];
      fe_pred_upd_taken_c   = bot_res_taken_q[byp_bidx_v];
      fe_pred_upd_tgt_c     = bot_target_q[byp_bidx_v];
      fe_pred_upd_link_c    = bpu_bypass_pc_c + CORE_XLEN'(bot_len_q[byp_bidx_v]);
      fe_pred_upd_misp_c    = bpu_bypass_misp_c;
      fe_pred_upd_is_ind_c  = bpu_bypass_valid_c && bot_is_jalr_q[byp_bidx_v] && !bot_is_ret_q[byp_bidx_v];
      fe_pred_upd_ghr64_c   = bpu_bypass_valid_c ? bot_ghr_q[byp_bidx_v]    : fe_next_arch_ghr_c;
      fe_pred_upd_ghr_hi_c  = bpu_bypass_valid_c ? bot_ghr_hi_q[byp_bidx_v] : fe_next_arch_ghr_hi_c;
      fe_pred_upd_phr16_c   = bpu_bypass_valid_c ? bot_phr_q[byp_bidx_v]    : fe_next_arch_phr_c;
    end else begin
      bpu_upd_pop_c         = !fe_pred_upd_block_q_c;
      fe_pred_upd_valid_c   = !fe_pred_upd_block_q_c;
      fe_pred_upd_lp_only_c = bpu_upd_lp_only_q[bpu_upd_head_q];
      fe_pred_upd_pc_c      = bpu_upd_pc_q[bpu_upd_head_q];
      fe_pred_upd_is_br_c   = bpu_upd_is_br_q[bpu_upd_head_q];
      fe_pred_upd_is_jmp_c  = bpu_upd_is_jmp_q[bpu_upd_head_q];
      fe_pred_upd_is_cal_c  = bpu_upd_is_cal_q[bpu_upd_head_q];
      fe_pred_upd_is_ret_c  = bpu_upd_is_ret_q[bpu_upd_head_q];
      fe_pred_upd_taken_c   = bpu_upd_taken_q[bpu_upd_head_q];
      fe_pred_upd_tgt_c     = bpu_upd_tgt_q[bpu_upd_head_q];
      fe_pred_upd_link_c    = bpu_upd_pc_q[bpu_upd_head_q] + CORE_XLEN'(bpu_upd_len_q[bpu_upd_head_q]);
      fe_pred_upd_misp_c    = bpu_upd_misp_q[bpu_upd_head_q];
      fe_pred_upd_is_ind_c  = bpu_upd_is_ind_q[bpu_upd_head_q];
      fe_pred_upd_ghr64_c   = bpu_upd_ghr64_q[bpu_upd_head_q];
      fe_pred_upd_ghr_hi_c  = bpu_upd_ghr_hi_q[bpu_upd_head_q];
      fe_pred_upd_phr16_c   = bpu_upd_phr16_q[bpu_upd_head_q];
    end
  end

  always_comb begin
    fe_early_misp_hold_c = 1'b0;
    fe_early_misp_tgt_c  = {CORE_XLEN{1'b0}};
    if (fe_bpu_en_i && fe_fast_fetch_en_i) begin
      fe_early_misp_hold_c = |(bot_misp_q & ~bot_recovered_q);
      // Wave 11A: O(CORE_BR_CKPT_N) oldest-mispredict target selection using the
      // checkpoint age tree + single oldest-uncheckpointed-mispredict tracker.
      if (br_ckpt_misp_found_c && fe_unckpt_misp_valid_q) begin
        if (CoreRobDist(fe_unckpt_misp_idx_q, rob_head_index[0]) < br_ckpt_misp_dist_c) begin
          fe_early_misp_tgt_c = bot_target_q[fe_rob_bot_idx_q[fe_unckpt_misp_idx_q]];
        end else begin
          fe_early_misp_tgt_c = bot_target_q[fe_rob_bot_idx_q[br_ckpt_misp_idx_c]];
        end
      end else if (br_ckpt_misp_found_c) begin
        fe_early_misp_tgt_c = bot_target_q[fe_rob_bot_idx_q[br_ckpt_misp_idx_c]];
      end else if (fe_unckpt_misp_valid_q) begin
        fe_early_misp_tgt_c = bot_target_q[fe_rob_bot_idx_q[fe_unckpt_misp_idx_q]];
      end
    end
  end

  always_comb begin
    fe_spec_br_valid_c  = 1'b0;
    fe_spec_br_taken_c  = 1'b0;
    fe_spec_br2_valid_c = 1'b0;
    fe_spec_br2_taken_c = 1'b0;
    if (fe_fast_fetch_en_i && fe_bpu_en_i && fe_pkt_push_fire_c &&
        !fe_pkt_pmp_c[0] && !fe_pkt_fault_c[0]) begin
      for (int unsigned l = 0; l < FE_PREFUS_W; l++) begin
        if ((l < int'(fe_consumed_raw_cnt_c)) && fe_pkt_push_is_branch[l]) begin
          if (!fe_spec_br_valid_c) begin
            fe_spec_br_valid_c = 1'b1;
            fe_spec_br_taken_c = fe_pkt_push_pred_taken[l];
          end else if (!fe_spec_br2_valid_c) begin
            fe_spec_br2_valid_c = 1'b1;
            fe_spec_br2_taken_c = fe_pkt_push_pred_taken[l];
          end
        end
      end
    end else if (fe_bpu_en_i && cvm_active_c && cvm_spec_br_valid_w) begin
      fe_spec_br_valid_c = 1'b1;
      fe_spec_br_taken_c = cvm_spec_br_taken_w;
    end
  end



  logic        fe_miss_way_sel_c;
  logic        fe_p_cur_hit_way_c;
  logic        fe_cross_step_start_c;
  logic        fe_just_filled_q;
  logic [63:3] fe_just_filled_pa_q;

  // Probe -> PMP -> Query -> BPU -> Pack acyclic pipeline split
  // Wave 21 Track 21-A: Shared coarse 64b-doubleword fetch alignment window
  // eliminates 544b/640b/1056b byte-level barrel shifters across probe/query/stitch/snip.
  localparam int unsigned FE_SPAN_WIN_DW  = ((2 * FE_PREFUS_W + 3) + 3) / 4;
  localparam int unsigned FE_SPAN_WIN_HW  = FE_SPAN_WIN_DW * 4;
  localparam int unsigned FE_SPAN_HW_W    = $clog2(FE_SPAN_WIN_HW);
  localparam int unsigned FE_SPAN_WIN_PAD = 1 << FE_SPAN_HW_W;
  logic                          fe_p_nxt_hit_c, fe_p_nxt_w0_valid_c;
  logic [7:0]                    fe_p_nxt_wmask_c;
  logic [511:0]         fe_p_cur_data_c, fe_p_nxt_data_c;
  logic [63:0]          fe_p_cur_dw0_c, fe_p_cur_dw1_c, fe_p_cur_dw2_c;
  logic [2:0]                    fe_p_w0_p1_c;
  logic [15:0]          fe_p_lo16_c, fe_p_nxt_lo16_c;
  logic [31:0]          fe_p_l0_raw32_c;
  logic [63:0]          fe_p_nxt_pa_c;

  logic                          fe_q_push_valid_c;
  logic                 fe_q_l0_have_c, fe_q_l0_pmp_c, fe_q_l0_fault_c, fe_q_nxt_pmp_c;
  logic [4:0]           fe_q_l0_xcause_c;
  logic [CORE_XLEN-1:0] fe_q_l0_pc_c;
  logic [31:0]          fe_q_l0_raw_c;
  logic [FE_PREFUS_W-1:0] fe_q_lane_can_c;
  logic [CORE_XLEN-1:0]   fe_q_lane_pc_c  [0:FE_PREFUS_W-1];
  logic [31:0]            fe_q_lane_raw_c [0:FE_PREFUS_W-1];
  /* verilator lint_off UNUSEDSIGNAL */
  fe_predec_t             fe_q_l0_pre_c;
  fe_predec_t             fe_q_lane_pre_c [0:FE_PREFUS_W-1];
  /* verilator lint_on UNUSEDSIGNAL */
  logic                          fe_q_is_br_c, fe_q_is_jal_c, fe_q_is_bwd_c;
  logic [CORE_XLEN-1:0]   fe_q_imm_tgt_c, fe_q_link_pc_c;
  logic                   fe_q_miss_want_c;
  logic [63:3]            fe_q_miss_pa_63_3_c;

  // Wave 10D-4: Security domain tag & Loop Buffer invalidation / replay gating
  logic [15:0] fe_active_asid_c;
  logic [10:0] fe_active_vmid_c;
  assign fe_active_asid_c = csr_v ? csr_vsatp[59:44] : csr_satp[59:44];
  assign fe_active_vmid_c = csr_v ? (csr_hgatp[54:44] ^ {8'd0, csr_hgatp[57:55]}) : 11'd0;
  assign fe_sec_dom_tag_c = {2'(HART_ID), eff_priv_c, csr_v, fe_active_vmid_c, fe_active_asid_c};
  assign fe_lb_sec_match_c = lb_valid_q && (lb_sec_tag_q == fe_sec_dom_tag_c);
`ifdef MOSAIC_FE_MUTANT_LBUF_STALE
  assign fe_lb_inv_c = rst || !CORE_FTQ_LBUF || !fe_fast_fetch_en_i || !fe_bpu_en_i ||
                       !fe_policy_eff_c[9];
`else
  assign fe_lb_inv_c = rst || !CORE_FTQ_LBUF || !fe_fast_fetch_en_i || !fe_bpu_en_i ||
                       !fe_policy_eff_c[9] || fe_pol_csr_we_c ||
                       fe_lbuf_inv_c || icache_flush || loc_snoop_all_i || ext_write_valid ||
                       tlb_satp_write || tlb_sfence_valid || dcache_inv_valid ||
                       (sys_wb_valid && !sys_exc &&
                        (sys_fence_i_q || sys_sfence_vma_q || sys_sinval_vma_q ||
                         sys_hfence_vvma_q || sys_hfence_gvma_q)) ||
                       trap_decision || csr_mret_valid || csr_sret_commit || arb_sys_redirect ||
                       (lb_valid_q && !fe_lb_sec_match_c);
`endif
  assign fe_lb_replay_active_c = CORE_FTQ_LBUF && fe_policy_eff_c[9] && fe_fast_fetch_en_i && fe_bpu_en_i &&
                                 (lb_state_q == LB_REPLAY) && fe_lb_sec_match_c && !fe_lb_inv_c &&
                                 want_imem_req && !fe_any_redir_c && !fe_early_misp_hold_c &&
                                 !fe_lbuf_pmp_any_en_c && !xlate_active_c &&
                                 (fus_inhibit_cnt_q == 2'd0);
  assign fe_lb_enter_replay_c  = CORE_FTQ_LBUF && fe_policy_eff_c[9] && fe_fast_fetch_en_i && fe_bpu_en_i &&
                                 (lb_state_q == LB_LOCKED) && fe_lb_sec_match_c && !fe_lb_inv_c &&
                                 !fe_any_redir_c && !fe_lbuf_pmp_any_en_c && !xlate_active_c &&
                                 (fus_inhibit_cnt_q == 2'd0) &&
                                 fe_pkt_push_fire_c && (fe_eff_next_pc_c == lb_head_pc_q);

  // Single rotating FTQ prefetch probe address (1 probe/cycle into fe_lbuf_tag_q)
  assign fe_ftq_pf_v_c  = CORE_FTQ_LBUF && (ftq_cnt_q != {FTQ_CNT_W{1'b0}}) &&
                          ftq_valid_q[ftq_pf_ptr_q];
  assign fe_ftq_pf_pc_c = ftq_pc_q[ftq_pf_ptr_q];

  // Reconstruct sequential lane PCs, lengths, and branch targets/links from lb_rd
  always_comb begin : fe_lb_rd_unpack_comb
    logic [6:0] run_off_v;
    /* verilator lint_off UNUSEDSIGNAL */
    fe_predec_t br0_pre_v, br1_pre_v;
    /* verilator lint_on UNUSEDSIGNAL */
    run_off_v = 7'd0;
    for (int unsigned l = 0; l < FE_PREFUS_W; l++) begin
      lb_rd_len_c[l] = (lb_rd_bits_q[l][1:0] != 2'b11) ? 3'd2 : 3'd4;
      lb_rd_pc_c[l]  = lb_rd_pc0_q + {57'd0, run_off_v};
      if (l < int'(lb_rd_cnt_q)) begin
        run_off_v = run_off_v + {4'd0, lb_rd_len_c[l]};
      end
    end
    lb_rd_next_pc_c  = lb_rd_pc0_q + {57'd0, run_off_v};
    br0_pre_v        = fe_predec(lb_rd_pc_c[lb_rd_br_lane_q],  lb_rd_bits_q[lb_rd_br_lane_q]);
    br1_pre_v        = fe_predec(lb_rd_pc_c[lb_rd_br1_lane_q], lb_rd_bits_q[lb_rd_br1_lane_q]);
    lb_rd_br_tgt_c   = br0_pre_v.imm_target;
    lb_rd_br_link_c  = br0_pre_v.link_pc;
    lb_rd_br_bwd_c   = br0_pre_v.is_bwd;
    lb_rd_br1_tgt_c  = br1_pre_v.imm_target;
    lb_rd_br1_link_c = br1_pre_v.link_pc;
    lb_rd_br1_bwd_c  = br1_pre_v.is_bwd;
  end

  always_comb begin : fe_lbuf_probe_comb
    logic                       s0_hit, s1_hit;
    logic                       n0_hit, n1_hit;
    logic                       m0_hit, m1_hit;
    logic                       cur_bk_v, nxt_bk_v, aux_bk_v;
    logic [5:0]                 cur_sidx_v, nxt_sidx_v, aux_sidx_v;
    logic                       sr0_cur_h, sr1_cur_h, sr0_nxt_h, sr1_nxt_h;
    logic [511:0]               sr_nxt_data_v;
    logic                       nxt_byp_hit;
    logic [FE_LBUF_SET_W-1:0]   cur_set, nxt_set, misp_set;
    logic [FE_LBUF_TAG_W-1:0]   cur_tag, nxt_tag, misp_tag;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [CORE_XLEN-1:0]       aux_probe_pa_v;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [63:0]                cur_dws_v [0:7];
    logic [15:0]                cur_pair_hw_v [0:7];
    /* verilator lint_off UNUSEDSIGNAL */
    logic [6:0]                 l1_off_ext;
    logic [15:0]                l1_lo16;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [5:0]                 l1_off;
    logic [2:0]                 l1_rel_hw;
    logic                       l1_rvc;

    fe_p_off0_c  = fe_pa0_c[5:0];
    fe_p_w0_c    = fe_p_off0_c[5:3];
    fe_p_w0_p1_c = fe_p_w0_c + 3'd1;

    fe_rsp_byp_v_c       = (FE_LBUF_LINES_EFF < 64) && (CORE_CACHE_LINE_BYTES == 64) &&
                           fe_fast_fetch_en_i && fe_lbuf_req_q && !v31_smt_ic_pend_c &&
                           ic_cpu_rsp_valid && ic_cpu_rsp_line_valid && !ic_cpu_rsp.fault &&
                           !fe_lbuf_inv_c && !fe_any_redir_c && !fe_lbuf_req_stale_q &&
                           !fe_lbuf_pmp_any_en_c &&
                           (ic_cpu_rsp_epoch == fe_epoch_q) &&
                           (ic_cpu_rsp_epoch == fe_lbuf_req_epoch_q);
    fe_rsp_byp_cur_hit_c = fe_rsp_byp_v_c && (fe_pa0_c[63:6] == fe_lbuf_req_pa_q[63:6]);

    cur_set          = fe_pa0_c[6 +: FE_LBUF_SET_W];
    cur_tag          = fe_pa0_c[6 + FE_LBUF_SET_W +: FE_LBUF_TAG_W];
    s0_hit           = !fe_lbuf_inv_c && fe_lbuf_valid_q[cur_set][0] && (fe_lbuf_tag_q[cur_set][0] == cur_tag);
    s1_hit           = !fe_lbuf_inv_c && fe_lbuf_valid_q[cur_set][1] && (fe_lbuf_tag_q[cur_set][1] == cur_tag);
    fe_sram_ff_hit_c = s0_hit || s1_hit;
    cur_bk_v         = fe_pa0_c[6];
    cur_sidx_v       = {(!xlate_active_c && fe_pa0_c[12]), fe_pa0_c[11:7]};
    sr0_cur_h        = fe_sram_rd_v0_w[cur_bk_v] && (cur_sidx_v == fe_sram_ridx_w[cur_bk_v]) &&
                       (fe_pa0_c[63:12] == fe_sram_dout0_w[cur_bk_v][563:512]);
    sr1_cur_h        = fe_sram_rd_v1_w[cur_bk_v] && (cur_sidx_v == fe_sram_ridx_w[cur_bk_v]) &&
                       (fe_pa0_c[63:12] == fe_sram_dout1_w[cur_bk_v][563:512]);
    fe_sram_cur_hit_c  = (FE_LBUF_LINES_EFF < 64) && !fe_lbuf_inv_c && !fe_lbuf_pmp_any_en_c &&
                         (sr0_cur_h || sr1_cur_h);
    fe_sram_cur_data_c = sr0_cur_h ? fe_sram_dout0_w[cur_bk_v][511:0] : fe_sram_dout1_w[cur_bk_v][511:0];
    fe_sram_prom_way_c = !fe_lbuf_valid_q[cur_set][0] ? 1'b0
                       : (!fe_lbuf_valid_q[cur_set][1] ? 1'b1 : fe_lbuf_repl_q[cur_set]);
    fe_p_cur_hit_c   = s0_hit || s1_hit || fe_sram_cur_hit_c || fe_rsp_byp_cur_hit_c;
    fe_p_cur_hit_way_c = s0_hit ? 1'b0
                       : (s1_hit ? 1'b1
                                 : (fe_sram_cur_hit_c ? fe_sram_prom_way_c : fe_lbuf_req_way_q));
    fe_p_cur_wmask_c = s0_hit ? fe_lbuf_wmask_q[cur_set][0]
                     : (s1_hit ? fe_lbuf_wmask_q[cur_set][1]
                               : ((fe_sram_cur_hit_c || fe_rsp_byp_cur_hit_c) ? 8'hFF : 8'd0));
    fe_p_cur_data_c  = s0_hit ? fe_lbuf_data_q[cur_set][0]
                     : (s1_hit ? fe_lbuf_data_q[cur_set][1]
                               : (fe_sram_cur_hit_c ? fe_sram_cur_data_c
                                                    : (fe_rsp_byp_cur_hit_c ? 512'(ic_cpu_rsp_line)
                                                                            : fe_lbuf_data_q[cur_set][1])));
    for (int unsigned d = 0; d < 8; d++) begin
      cur_dws_v[d] = fe_p_cur_data_c[d*64 +: 64];
    end
    fe_p_cur_dw0_c   = cur_dws_v[fe_p_w0_c];
    fe_p_cur_dw1_c   = (fe_p_w0_c < 3'd7) ? cur_dws_v[fe_p_w0_p1_c] : 64'd0;
    fe_p_cur_dw2_c   = (fe_p_w0_c < 3'd6) ? cur_dws_v[fe_p_w0_c + 3'd2] : 64'd0;
    for (int unsigned h = 0; h < 4; h++) begin
      cur_pair_hw_v[h]     = fe_p_cur_dw0_c[h*16 +: 16];
      cur_pair_hw_v[h + 4] = fe_p_cur_dw1_c[h*16 +: 16];
    end
    fe_p_lo16_c      = cur_pair_hw_v[{1'b0, fe_p_off0_c[2:1]}];
    fe_p_l0_raw32_c  = {cur_pair_hw_v[{1'b0, fe_p_off0_c[2:1]} + 3'd1], fe_p_lo16_c};
    fe_p_lo_rvc_c    = (fe_p_lo16_c[1:0] != 2'b11);

    fe_p_nxt_pa_c       = {fe_pa0_c[63:6] + 58'd1, 6'd0};
    nxt_bk_v            = fe_p_nxt_pa_c[6];
    nxt_sidx_v          = {(!xlate_active_c && fe_p_nxt_pa_c[12]), fe_p_nxt_pa_c[11:7]};
    sr0_nxt_h           = fe_sram_rd_v0_w[nxt_bk_v] && (nxt_sidx_v == fe_sram_ridx_w[nxt_bk_v]) &&
                          (fe_p_nxt_pa_c[63:12] == fe_sram_dout0_w[nxt_bk_v][563:512]);
    sr1_nxt_h           = fe_sram_rd_v1_w[nxt_bk_v] && (nxt_sidx_v == fe_sram_ridx_w[nxt_bk_v]) &&
                          (fe_p_nxt_pa_c[63:12] == fe_sram_dout1_w[nxt_bk_v][563:512]);
    fe_sram_nxt_hit_c   = (FE_LBUF_LINES_EFF < 64) && !fe_lbuf_inv_c && !fe_lbuf_pmp_any_en_c &&
                          (sr0_nxt_h || sr1_nxt_h);
    sr_nxt_data_v       = sr0_nxt_h ? fe_sram_dout0_w[nxt_bk_v][511:0] : fe_sram_dout1_w[nxt_bk_v][511:0];
    nxt_byp_hit         = fe_rsp_byp_v_c && (fe_p_nxt_pa_c[63:6] == fe_lbuf_req_pa_q[63:6]);
    nxt_set             = fe_p_nxt_pa_c[6 +: FE_LBUF_SET_W];
    nxt_tag             = fe_p_nxt_pa_c[6 + FE_LBUF_SET_W +: FE_LBUF_TAG_W];
    n0_hit              = !fe_lbuf_inv_c && fe_lbuf_valid_q[nxt_set][0] && (fe_lbuf_tag_q[nxt_set][0] == nxt_tag);
    n1_hit              = !fe_lbuf_inv_c && fe_lbuf_valid_q[nxt_set][1] && (fe_lbuf_tag_q[nxt_set][1] == nxt_tag);
    fe_p_nxt_hit_c      = n0_hit || n1_hit || fe_sram_nxt_hit_c || nxt_byp_hit;
    fe_p_nxt_w0_valid_c = n0_hit ? fe_lbuf_wmask_q[nxt_set][0][0]
                        : (n1_hit ? fe_lbuf_wmask_q[nxt_set][1][0]
                                  : (fe_sram_nxt_hit_c || nxt_byp_hit));
    fe_p_nxt_lo16_c     = n0_hit ? fe_lbuf_data_q[nxt_set][0][15:0]
                        : (n1_hit ? fe_lbuf_data_q[nxt_set][1][15:0]
                                  : (fe_sram_nxt_hit_c ? sr_nxt_data_v[15:0]
                                                       : (nxt_byp_hit ? ic_cpu_rsp_line[15:0]
                                                                      : fe_lbuf_data_q[nxt_set][1][15:0])));
    fe_p_nxt_wmask_c    = n0_hit ? fe_lbuf_wmask_q[nxt_set][0]
                        : (n1_hit ? fe_lbuf_wmask_q[nxt_set][1]
                                  : ((fe_sram_nxt_hit_c || nxt_byp_hit) ? 8'hFF : 8'd0));
    fe_p_nxt_data_c     = n0_hit ? fe_lbuf_data_q[nxt_set][0]
                        : (n1_hit ? fe_lbuf_data_q[nxt_set][1]
                                  : (fe_sram_nxt_hit_c ? sr_nxt_data_v
                                                       : (nxt_byp_hit ? 512'(ic_cpu_rsp_line)
                                                                      : fe_lbuf_data_q[nxt_set][1])));

    // Shared auxiliary tag probe: early-mispred target when held, else rotating FTQ prefetch entry
    aux_probe_pa_v      = (CORE_FTQ_LBUF && !fe_early_misp_hold_c && fe_ftq_pf_v_c)
                        ? fe_ftq_pf_pc_c : fe_early_misp_tgt_c;
    aux_bk_v            = aux_probe_pa_v[6];
    aux_sidx_v          = {(!xlate_active_c && aux_probe_pa_v[12]), aux_probe_pa_v[11:7]};
    misp_set            = aux_probe_pa_v[6 +: FE_LBUF_SET_W];
    misp_tag            = aux_probe_pa_v[6 + FE_LBUF_SET_W +: FE_LBUF_TAG_W];
    m0_hit              = !fe_lbuf_inv_c && fe_lbuf_valid_q[misp_set][0] &&
                          (fe_lbuf_tag_q[misp_set][0] == misp_tag) &&
                          fe_lbuf_wmask_q[misp_set][0][aux_probe_pa_v[5:3]];
    m1_hit              = !fe_lbuf_inv_c && fe_lbuf_valid_q[misp_set][1] &&
                          (fe_lbuf_tag_q[misp_set][1] == misp_tag) &&
                          fe_lbuf_wmask_q[misp_set][1][aux_probe_pa_v[5:3]];
    fe_early_misp_hit_c = m0_hit || m1_hit ||
                          ((FE_LBUF_LINES_EFF < 64) &&
                           (aux_bk_v ? fe_sram_b1_v_w[aux_sidx_v] : fe_sram_b0_v_w[aux_sidx_v]));
    fe_ftq_pf_hit_c     = m0_hit || m1_hit ||
                          ((FE_LBUF_LINES_EFF < 64) &&
                           (aux_bk_v ? fe_sram_b1_v_w[aux_sidx_v] : fe_sram_b0_v_w[aux_sidx_v]));

    fe_l0_hit_c    = fe_p_cur_hit_c && fe_p_cur_wmask_c[fe_p_w0_c];
    fe_l0_is_rvc_c = fe_l0_hit_c && fe_p_lo_rvc_c;

    if (fe_cross_pg_q) begin
      fe_pmp_f1_bytes_c = 4'd2;
    end else if (fe_l0_is_rvc_c || (fe_p_off0_c == 6'd62)) begin
      fe_pmp_f1_bytes_c = 4'd2;
    end else begin
      fe_pmp_f1_bytes_c = 4'd4;
    end

    // Lane 1 PMP probe setup (also reused for cross-64B-line same-page PMP probe)
    l1_off_ext = {1'b0, fe_p_off0_c} + (fe_p_lo_rvc_c ? 7'd2 : 7'd4);
    l1_off     = l1_off_ext[5:0];
    l1_rel_hw  = {1'b0, fe_p_off0_c[2:1]} + (fe_p_lo_rvc_c ? 3'd1 : 3'd2);
    l1_lo16    = l1_off_ext[6]
               ? (l1_off[1] ? fe_p_cur_data_c[31:16] : fe_p_cur_data_c[15:0])
               : cur_pair_hw_v[l1_rel_hw];
    l1_rvc     = (l1_lo16[1:0] != 2'b11);

    if (fe_fast_fetch_en_i && !fe_cross_pg_q && (fe_p_off0_c == 6'd62) && !fe_p_lo_rvc_c) begin
      pmp_f2_req_addr_c  = fe_p_nxt_pa_c;
      pmp_f2_req_bytes_c = 4'd2;
    end else begin
      pmp_f2_req_addr_c  = {fe_pa0_c[63:6], l1_off};
      pmp_f2_req_bytes_c = l1_rvc ? 4'd2 : 4'd4;
    end
  end

  always_comb begin : fe_lbuf_query_comb
    logic        l0_have_bits;
    logic        nxt_pmp_deny;
    logic [31:0] l0_raw;
    logic        l0_is_fault, l0_is_pmp;
    logic [4:0]  l0_xcause;
    logic [CORE_XLEN-1:0] l0_pc;
    fe_predec_t  l0_pre;
    logic        fe_active;
    logic        rd_br0_act_v, rd_br1_act_v;
    /* verilator lint_off UNUSEDSIGNAL */
    logic        chain_ok, ctrl_found_v;
    logic [6:0]  cur_off_ext;
    logic [CORE_XLEN-1:0] cur_pc;
    /* verilator lint_on UNUSEDSIGNAL */

    rd_br0_act_v          = 1'b0;
    rd_br1_act_v          = 1'b0;
    fe_q_push_valid_c     = 1'b0;
    fe_q_xl_fault_seen_c  = 1'b0;
    fe_q_miss_want_c      = 1'b0;
    fe_q_miss_pa_63_3_c   = fe_pa0_c[63:3];
    fe_cross_step_start_c = 1'b0;
    fe_sram_hold_miss_c   = 1'b0;
    fe_sram_hold_nxt_c    = 1'b0;

    // Evaluate Lane 0 ready/fault status
    l0_pc        = fe_cross_pg_q ? fe_cross_pc0_q : fetch_pc_q;
    l0_have_bits = 1'b0;
    nxt_pmp_deny = 1'b0;
    l0_raw       = 32'd0;
    l0_is_fault  = 1'b0;
    l0_is_pmp    = 1'b0;
    l0_xcause    = mosaic_pkg::EXC_INSN_ACCESS[4:0];
    fe_active    = fe_fast_fetch_en_i && want_imem_req && !fe_any_redir_c &&
                   !fe_lbuf_inv_c && !fe_early_misp_hold_c && !fe_lb_replay_active_c;

    if (fe_active) begin
      if ((fetch_xl_state_q == FX_FAULT) && fetch_xl_match_c) begin
        l0_is_pmp            = 1'b1;
        l0_xcause            = fetch_xl_cause_q;
        fe_q_push_valid_c    = 1'b1;
        fe_q_xl_fault_seen_c = 1'b1;
      end else if (fe_lbuf_fault_q && (fe_lbuf_fault_pc_q == fetch_pc_q)) begin
        l0_is_fault       = 1'b1;
        fe_q_push_valid_c = 1'b1;
      end else if (fe_xl_ok0_c) begin
        if (!fetch_exec_auth_c) begin
          l0_is_pmp         = 1'b1;
          fe_q_push_valid_c = 1'b1;
        end else if (fe_cross_pg_q) begin
          if (fe_p_cur_hit_c && fe_p_cur_wmask_c[0]) begin
            l0_have_bits = 1'b1;
            l0_raw       = {fe_p_cur_data_c[15:0], fe_cross_lo16_q};
          end else begin
            fe_q_miss_want_c    = 1'b1;
            fe_q_miss_pa_63_3_c = fe_pa0_c[63:3];
          end
        end else if (!(fe_p_cur_hit_c && fe_p_cur_wmask_c[fe_p_w0_c])) begin
          if ((FE_LBUF_LINES_EFF < 64) && (CORE_CACHE_LINE_BYTES == 64) &&
              !fe_lbuf_pmp_any_en_c && !fe_rsp_byp_v_c &&
              (fe_pa0_c[6] ? fe_sram_b1_v_w[{(!xlate_active_c && fe_pa0_c[12]), fe_pa0_c[11:7]}]
                           : fe_sram_b0_v_w[{(!xlate_active_c && fe_pa0_c[12]), fe_pa0_c[11:7]}]) &&
              !((fe_sram_rd_v0_w[fe_pa0_c[6]] || fe_sram_rd_v1_w[fe_pa0_c[6]]) &&
                (fe_sram_ridx_w[fe_pa0_c[6]] == {(!xlate_active_c && fe_pa0_c[12]), fe_pa0_c[11:7]}))) begin
            fe_sram_hold_miss_c = 1'b1;
          end else begin
            fe_q_miss_want_c    = 1'b1;
            fe_q_miss_pa_63_3_c = fe_pa0_c[63:3];
          end
        end else if (fe_p_lo_rvc_c) begin
          l0_have_bits = 1'b1;
          l0_raw       = {16'd0, fe_p_lo16_c};
        end else if (fe_p_off0_c < 6'd62) begin
          if ((fe_p_off0_c[2:0] != 3'd6) || fe_p_cur_wmask_c[fe_p_w0_p1_c]) begin
            l0_have_bits = 1'b1;
            l0_raw       = fe_p_l0_raw32_c;
          end else begin
            fe_q_miss_want_c    = 1'b1;
            fe_q_miss_pa_63_3_c = {fe_pa0_c[63:6], fe_p_w0_p1_c};
          end
        end else begin
          // off0 == 62 and 32-bit instruction spanning 64B cache-line boundary
          if (fetch_pc_q[11:0] >= 12'hFFE) begin
            fe_cross_step_start_c = 1'b1;
          end else if (!fetch_f2_exec_auth_c) begin
            nxt_pmp_deny      = 1'b1;
            l0_is_pmp         = 1'b1;
            fe_q_push_valid_c = 1'b1;
          end else if (fe_p_nxt_hit_c && fe_p_nxt_w0_valid_c) begin
            l0_have_bits = 1'b1;
            l0_raw       = {fe_p_nxt_lo16_c, fe_p_cur_data_c[511:496]};
          end else if ((FE_LBUF_LINES_EFF < 64) && (CORE_CACHE_LINE_BYTES == 64) &&
                       !fe_lbuf_pmp_any_en_c && !fe_rsp_byp_v_c &&
                       (fe_sram_ff_hit_c || (!fe_lbuf_req_q && !ic_cpu_rsp_valid)) &&
                       (fe_p_nxt_pa_c[6] ? fe_sram_b1_v_w[{(!xlate_active_c && fe_p_nxt_pa_c[12]), fe_p_nxt_pa_c[11:7]}]
                                         : fe_sram_b0_v_w[{(!xlate_active_c && fe_p_nxt_pa_c[12]), fe_p_nxt_pa_c[11:7]}]) &&
                       !((fe_sram_rd_v0_w[fe_p_nxt_pa_c[6]] || fe_sram_rd_v1_w[fe_p_nxt_pa_c[6]]) &&
                         (fe_sram_ridx_w[fe_p_nxt_pa_c[6]] == {(!xlate_active_c && fe_p_nxt_pa_c[12]), fe_p_nxt_pa_c[11:7]}))) begin
            fe_sram_hold_nxt_c = 1'b1;
          end else begin
            fe_q_miss_want_c    = 1'b1;
            fe_q_miss_pa_63_3_c = fe_p_nxt_pa_c[63:3];
          end
        end
      end
    end

    if (l0_have_bits) begin
      fe_q_push_valid_c = 1'b1;
    end

    l0_pre = fe_predec(l0_pc, l0_raw);

    fe_q_lane_can_c    = '0;
    for (int unsigned l = 0; l < FE_PREFUS_W; l++) begin
      fe_q_lane_pc_c[l]  = {CORE_XLEN{1'b0}};
      fe_q_lane_raw_c[l] = 32'd0;
      fe_q_lane_pre_c[l] = '0;
    end
    fe_q_lane_can_c[0] = fe_active && l0_have_bits;
    fe_q_lane_pc_c[0]  = l0_pc;
    fe_q_lane_raw_c[0] = l0_raw;
    fe_q_lane_pre_c[0] = l0_pre;

    cur_off_ext = {1'b0, fe_p_off0_c} + (fe_p_lo_rvc_c ? 7'd2 : 7'd4);
    cur_pc      = fetch_pc_q + CORE_XLEN'(l0_pre.len);
    chain_ok    = fe_active && l0_have_bits && !fe_cross_pg_q && !l0_is_pmp &&
                  !l0_is_fault && fe_p_cur_hit_c;
    begin : fe_span_blk
      /* verilator lint_off UNUSEDSIGNAL */
      logic          cross_line_ok;
      logic [63:0]   span_dws_v  [0:15];
      logic [15:0]   span_win_hw [0:FE_SPAN_WIN_PAD-1];
      logic [15:0]   span_wmask;
      /* verilator lint_on UNUSEDSIGNAL */
      cross_line_ok = fe_p_nxt_hit_c && !fe_cross_pg_q && !fe_lbuf_pmp_any_en_c &&
                      (fe_pa0_c[11:6] != 6'h3F);
      for (int unsigned d = 0; d < 8; d++) begin
        span_dws_v[d]     = fe_p_cur_data_c[d*64 +: 64];
        span_dws_v[d + 8] = fe_p_nxt_data_c[d*64 +: 64];
      end
      for (int unsigned h = 0; h < FE_SPAN_WIN_PAD; h++) begin
        span_win_hw[h] = 16'd0;
      end
      for (int unsigned d = 0; d < FE_SPAN_WIN_DW; d++) begin
        logic [63:0] dw_sel_v;
        if (d == 0) begin
          dw_sel_v = fe_p_cur_dw0_c;
        end else if ((d == 1) && (fe_p_w0_c < 3'd7)) begin
          dw_sel_v = fe_p_cur_dw1_c;
        end else if ((d == 2) && (fe_p_w0_c < 3'd6)) begin
          dw_sel_v = fe_p_cur_dw2_c;
        end else begin
          dw_sel_v = span_dws_v[{1'b0, fe_p_w0_c} + 4'(d)];
        end
        for (int unsigned h = 0; h < 4; h++) begin
          span_win_hw[d*4 + h] = dw_sel_v[h*16 +: 16];
        end
      end
      span_wmask    = {cross_line_ok ? fe_p_nxt_wmask_c : 8'd0, fe_p_cur_wmask_c};
      for (int unsigned l = 1; l < FE_PREFUS_W; l++) begin
        logic [6:0]  l_off7;
        logic [3:0]  l_w0_4, l_w0_p1_4;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [5:0]  l_rel_hw_full;
        /* verilator lint_on UNUSEDSIGNAL */
        logic [FE_SPAN_HW_W-1:0] l_rel_hw;
        logic [15:0] l_lo16, l_hi16;
        logic        l_rvc, l_fits, l_pmp_ok;
        logic [6:0]  l_len_b;
        logic [7:0]  l_max_b;
        l_off7        = cur_off_ext[6:0];
        l_w0_4        = l_off7[6:3];
        l_w0_p1_4     = l_w0_4 + 4'd1;
        l_rel_hw_full = l_off7[6:1] - {1'b0, fe_p_w0_c, 2'b00};
        l_rel_hw      = l_rel_hw_full[FE_SPAN_HW_W-1:0];
        l_lo16        = span_win_hw[l_rel_hw];
        l_hi16        = span_win_hw[l_rel_hw + FE_SPAN_HW_W'(1)];
        l_rvc         = (l_lo16[1:0] != 2'b11);
        l_len_b       = l_rvc ? 7'd2 : 7'd4;
        l_max_b       = cross_line_ok ? 8'd128 : 8'd64;
        l_fits        = ({1'b0, cur_off_ext} < l_max_b) && span_wmask[l_w0_4] &&
                        (l_rvc || ((({1'b0, cur_off_ext} + 8'd4) <= l_max_b) &&
                                   ((l_off7[2:0] != 3'd6) || span_wmask[l_w0_p1_4])));
        l_pmp_ok      = (l == 1)
                        ? ((cur_off_ext < 7'd64)
                           ? (pmp_f2_lane_allow_c && core_pma_fetch_exec_ok({fe_pa0_c[63:6], l_off7[5:0]}, fetch_xl_pbmt_c))
                           : (!fe_lbuf_pmp_any_en_c && (!CORE_HAS_PMP || (csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_M)) &&
                              core_pma_fetch_exec_ok(fe_p_nxt_pa_c, fetch_xl_pbmt_c)))
                        : ((!fe_lbuf_pmp_any_en_c && (!CORE_HAS_PMP || (csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_M))) ||
                           (fetch_pmp_page_uni_c && fetch_exec_auth_c));
        if (chain_ok && l_fits && l_pmp_ok) begin
          fe_q_lane_can_c[l] = 1'b1;
          fe_q_lane_pc_c[l]  = cur_pc;
          fe_q_lane_raw_c[l] = l_rvc ? {16'd0, l_lo16} : {l_hi16, l_lo16};
          fe_q_lane_pre_c[l] = fe_predec(cur_pc, fe_q_lane_raw_c[l]);
          cur_off_ext        = cur_off_ext + l_len_b;
          cur_pc             = cur_pc + CORE_XLEN'(l_len_b);
        end else begin
          chain_ok = 1'b0;
        end
      end
    end

    // Query predictor cleanly on first ctrl instruction (plus 2nd cond branch or LB 2x unroll)
    begin
      logic ctrl2_found_v;
      ctrl_found_v          = 1'b0;
      ctrl2_found_v         = 1'b0;
      fe_pred_q_valid       = 1'b0;
      fe_pred_q_pc          = l0_pc;
      fe_pred_q2_valid      = 1'b0;
      fe_pred_q2_pc         = l0_pc;
      fe_pred_q2_br1_taken_c= 1'b0;
      fe_pred_q_is_branch   = 1'b0;
      fe_pred_q_is_jump     = 1'b0;
      fe_pred_q_is_return   = 1'b0;
      fe_pred_q_is_indir    = 1'b0;
      fe_q_is_br_c          = 1'b0;
      fe_q_is_jal_c         = 1'b0;
      fe_q_is_jalr_c        = 1'b0;
      fe_q_is_ret_c         = 1'b0;
      fe_q_is_bwd_c         = 1'b0;
      fe_q_imm_tgt_c        = {CORE_XLEN{1'b0}};
      fe_q_link_pc_c        = {CORE_XLEN{1'b0}};
      if (fe_lb_replay_active_c) begin
        rd_br0_act_v = lb_rd_has_br_q && (lb_rd_br_lane_q >= lb_rd_start_lane_q);
        rd_br1_act_v = fe_policy_eff_c[10] && lb_rd_has_br1_q &&
                       (lb_rd_br1_lane_q >= lb_rd_start_lane_q);
        if (rd_br0_act_v) begin
          fe_pred_q_valid     = 1'b1;
          fe_pred_q_pc        = lb_rd_pc_c[lb_rd_br_lane_q];
          fe_pred_q_is_branch = 1'b1;
          fe_q_is_br_c        = 1'b1;
          fe_q_is_bwd_c       = lb_rd_br_bwd_c;
          fe_q_imm_tgt_c      = lb_rd_br_tgt_c;
          fe_q_link_pc_c      = lb_rd_br_link_c;
          if (rd_br1_act_v) begin
            fe_pred_q2_valid       = 1'b1;
            fe_pred_q2_pc          = lb_rd_pc_c[lb_rd_br1_lane_q];
            fe_pred_q2_br1_taken_c = 1'b0;
          end else if (fe_policy_eff_c[11] && !lb_rd_has_br1_q &&
                       (lb_rd_start_lane_q == {FE_PREFUS_IDX_W{1'b0}}) &&
                       (CORE_DECODE_W >= 4) && (lb_last_row_q == {LB_ROW_W{1'b0}}) &&
                       lb_rd_is_tail_q &&
                       (({1'b0, lb_rd_cnt_q} << 1) <= (FE_PREFUS_CNT_W+1)'(CORE_DECODE_W)) &&
                       (fe_pf_cnt_q <= FE_PFIFO_CNT_W'(FE_PFIFO_N - 2))) begin
            fe_pred_q2_valid       = 1'b1;
            fe_pred_q2_pc          = lb_rd_pc_c[lb_rd_br_lane_q];
            fe_pred_q2_br1_taken_c = 1'b1;
          end
        end else if (rd_br1_act_v) begin
          fe_pred_q_valid     = 1'b1;
          fe_pred_q_pc        = lb_rd_pc_c[lb_rd_br1_lane_q];
          fe_pred_q_is_branch = 1'b1;
          fe_q_is_br_c        = 1'b1;
          fe_q_is_bwd_c       = lb_rd_br1_bwd_c;
          fe_q_imm_tgt_c      = lb_rd_br1_tgt_c;
          fe_q_link_pc_c      = lb_rd_br1_link_c;
        end
      end else begin
        for (int unsigned l = 0; l < FE_PREFUS_W; l++) begin
          if (fe_bpu_en_i && fe_fast_fetch_en_i && fe_q_lane_can_c[l] && fe_q_lane_pre_c[l].is_ctrl) begin
            if (!ctrl_found_v) begin
              ctrl_found_v        = 1'b1;
              fe_pred_q_valid     = 1'b1;
              fe_pred_q_pc        = fe_q_lane_pc_c[l];
              fe_pred_q_is_branch = fe_q_lane_pre_c[l].is_branch;
              fe_pred_q_is_jump   = fe_q_lane_pre_c[l].is_jal || fe_q_lane_pre_c[l].is_jalr;
              fe_pred_q_is_return = fe_q_lane_pre_c[l].is_return;
              fe_pred_q_is_indir  = fe_q_lane_pre_c[l].is_jalr && !fe_q_lane_pre_c[l].is_return;
              fe_q_is_br_c        = fe_q_lane_pre_c[l].is_branch;
              fe_q_is_jal_c       = fe_q_lane_pre_c[l].is_jal;
              fe_q_is_jalr_c      = fe_q_lane_pre_c[l].is_jalr;
              fe_q_is_ret_c       = fe_q_lane_pre_c[l].is_return;
              fe_q_is_bwd_c       = fe_q_lane_pre_c[l].is_bwd;
              fe_q_imm_tgt_c      = fe_q_lane_pre_c[l].imm_target;
              fe_q_link_pc_c      = fe_q_lane_pre_c[l].link_pc;
            end else if ((CORE_DECODE_W > 2) && !ctrl2_found_v && fe_q_is_br_c &&
                         fe_q_lane_pre_c[l].is_branch) begin
              ctrl2_found_v    = 1'b1;
              fe_pred_q2_valid = 1'b1;
              fe_pred_q2_pc    = fe_q_lane_pc_c[l];
            end
          end
        end
      end
    end

    fe_q_l0_have_c   = l0_have_bits;
    fe_q_l0_pmp_c    = l0_is_pmp;
    fe_q_l0_fault_c  = l0_is_fault;
    fe_q_nxt_pmp_c   = nxt_pmp_deny;
    fe_q_l0_xcause_c = l0_xcause;
    fe_q_l0_pc_c     = l0_pc;
    fe_q_l0_raw_c    = l0_raw;
    fe_q_l0_pre_c    = l0_pre;
  end

  assign fe_xl_fault_consume_c = fe_q_xl_fault_seen_c && dbuf_room && !dbuf_hold && !dbuf_purge;

  always_comb begin : fe_lbuf_pack_comb
    logic                      q_pred_taken;
    logic [CORE_XLEN-1:0]      q_pred_target;
    logic                      l0_pred_t;
    logic [CORE_XLEN-1:0]      l0_pred_tgt;
    logic                      pack_open, seen_ctrl, seen_br_nt, seen_ctrl2;
    logic [FE_PREFUS_IDX_W-1:0] last_packed_l, src_l_v;
    logic                      l_is_ctrl, l_pred_t, l_is_tail_jal, l_is_tail_ret, l_is_tail_br2, l_allow_ctrl2;
    logic [CORE_XLEN-1:0]      l_pred_tgt;
    logic [FE_LBUF_SET_W-1:0]  tset_v;
    logic [FE_LBUF_TAG_W-1:0]  ttag_v;
    logic [CORE_XLEN-1:0]      st_tgt_v, st_pc_v;
    logic [FE_LBUF_SET_W-1:0]  st_set_v;
    logic [FE_LBUF_TAG_W-1:0]  st_tag_v;
    logic                      st_h0_v, st_h1_v, st_sram0_h_v, st_sram1_h_v, st_sram_h_v;
    logic                      st_sh0_v, st_sh1_v, st_snip_h_v, st_full_h_v, st_hit_v, st_open_v;
    logic [2:0]                st_rset_v, st_base_dw_v;
    logic [3:0]                st_dw_idx_v;
    logic [63:0]               st_dw_v;
    logic [7:0]                st_wmask_v, st_max_b_v;
    logic [511:0]              st_line_v;
    logic [63:0]               st_dws_v [0:7];
    logic [15:0]               st_win_hw [0:FE_SPAN_WIN_PAD-1];
    logic [127:0]              st_snip_v;
    logic [6:0]                st_off_v;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [4:0]                sl_rel_hw_full_v;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [FE_SPAN_HW_W-1:0]   sl_rel_hw_v;
    logic [15:0]               sl_lo16_v, sl_hi16_v;
    logic                      st_a_ras_v;
    logic                      sl_rvc_v, sl_fits_v, sl_tail_jal_v, sl_tail_ret_v, sl_tail_ctrl_v;
    logic [31:0]               sl_raw_v;
    /* verilator lint_off UNUSEDSIGNAL */
    fe_predec_t                sl_pre_v;
    /* verilator lint_on UNUSEDSIGNAL */
    logic                      rd_br0_act_v, rd_br1_act_v;
    logic                      br0_is_tail_v, br1_is_tail_v;
    logic                      br0_taken_v, br1_taken_v;
    logic                      int_take_v;
    logic [FE_PREFUS_IDX_W-1:0] int_lane_v, start_l_v, out_l_v;
    logic [CORE_XLEN-1:0]      int_tgt_v;
    logic                      ibr_hit_v;
    logic [LB_ROW_W-1:0]       ibr_row_v;
    logic [FE_PREFUS_IDX_W-1:0] ibr_lane_v;
    logic                      tail_taken_v;

    rd_br0_act_v          = 1'b0;
    rd_br1_act_v          = 1'b0;
    br0_is_tail_v         = 1'b0;
    br1_is_tail_v         = 1'b0;
    br0_taken_v           = 1'b0;
    br1_taken_v           = 1'b0;
    int_take_v            = 1'b0;
    int_lane_v            = {FE_PREFUS_IDX_W{1'b0}};
    start_l_v             = {FE_PREFUS_IDX_W{1'b0}};
    out_l_v               = {FE_PREFUS_IDX_W{1'b0}};
    int_tgt_v             = {CORE_XLEN{1'b0}};
    ibr_hit_v             = 1'b0;
    ibr_row_v             = {LB_ROW_W{1'b0}};
    ibr_lane_v            = {FE_PREFUS_IDX_W{1'b0}};
    tail_taken_v          = 1'b0;
    src_l_v               = {FE_PREFUS_IDX_W{1'b0}};
    seen_ctrl2            = 1'b0;
    l_is_ctrl             = 1'b0;
    l_pred_t              = 1'b0;
    l_is_tail_jal         = 1'b0;
    l_is_tail_ret         = 1'b0;
    l_is_tail_br2         = 1'b0;
    l_allow_ctrl2         = 1'b0;
    l_pred_tgt            = {CORE_XLEN{1'b0}};
    tset_v                = {FE_LBUF_SET_W{1'b0}};
    ttag_v                = {FE_LBUF_TAG_W{1'b0}};
    st_tgt_v              = {CORE_XLEN{1'b0}};
    st_pc_v               = {CORE_XLEN{1'b0}};
    st_set_v              = {FE_LBUF_SET_W{1'b0}};
    st_tag_v              = {FE_LBUF_TAG_W{1'b0}};
    st_h0_v               = 1'b0;
    st_h1_v               = 1'b0;
    st_sram0_h_v          = 1'b0;
    st_sram1_h_v          = 1'b0;
    st_sram_h_v           = 1'b0;
    st_sh0_v              = 1'b0;
    st_sh1_v              = 1'b0;
    st_snip_h_v           = 1'b0;
    st_full_h_v           = 1'b0;
    st_rset_v             = 3'd0;
    st_base_dw_v          = 3'd0;
    st_dw_idx_v           = 4'd0;
    st_dw_v               = 64'd0;
    st_hit_v              = 1'b0;
    st_open_v             = 1'b0;
    st_wmask_v            = 8'd0;
    st_max_b_v            = 8'd64;
    st_line_v             = 512'd0;
    for (int unsigned d = 0; d < 8; d++) st_dws_v[d] = 64'd0;
    for (int unsigned h = 0; h < FE_SPAN_WIN_PAD; h++) st_win_hw[h] = 16'd0;
    st_snip_v             = 128'd0;
    st_off_v              = 7'd0;
    sl_rel_hw_full_v      = 5'd0;
    sl_rel_hw_v           = {FE_SPAN_HW_W{1'b0}};
    sl_lo16_v             = 16'd0;
    sl_hi16_v             = 16'd0;
    st_a_ras_v            = 1'b0;
    sl_rvc_v              = 1'b0;
    sl_fits_v             = 1'b0;
    sl_tail_jal_v         = 1'b0;
    sl_tail_ret_v         = 1'b0;
    sl_tail_ctrl_v        = 1'b0;
    sl_raw_v              = 32'd0;
    sl_pre_v              = '0;
    fe_pkt_push_valid_c   = fe_pred_sync_wait_c ? 1'b0
                          : (fe_lb_replay_active_c ? 1'b1 : fe_q_push_valid_c);
    fe_pkt_push_count_c   = FE_PREFUS_CNT_W'(1);
    fe_pkt_lbuf_hit_c     = 1'b0;
    fe_pkt_miss_req_c     = 1'b0;
    fe_pkt_illegal_c      = '0;
    fe_pkt_fault_c        = '0;
    fe_pkt_pmp_c          = '0;
    fe_pkt_next_pc_c      = fetch_pc_q + CORE_XLEN'(4);
    fe_lb_br_taken_c      = 1'b0;
    fe_lb_br2_taken_c     = 1'b0;
    fe_lb_unroll2_c       = 1'b0;
    fe_lb_exit_c          = 1'b0;
    for (int i = 0; i < FE_PREFUS_W; i++) begin
      fe_pkt_pc_c[i]             = {CORE_XLEN{1'b0}};
      fe_pkt_bits_c[i]           = 32'd0;
      fe_pkt_len_c[i]            = 3'd4;
      fe_pkt_xcause_c[i]         = mosaic_pkg::EXC_INSN_ACCESS[4:0];
      fe_pkt_push_pred_taken[i]  = 1'b0;
      fe_pkt_push_pred_target[i] = {CORE_XLEN{1'b0}};
      fe_pkt_push_is_ctrl[i]     = 1'b0;
      fe_pkt_push_is_branch[i]   = 1'b0;
      fe_pkt_push_is_jal[i]      = 1'b0;
      fe_pkt_push_is_jalr[i]     = 1'b0;
      fe_pkt_push_is_call[i]     = 1'b0;
      fe_pkt_push_is_ret[i]      = 1'b0;
      fe_pkt_push_ras_pop[i]     = 1'b0;
      fe_pkt_push_ras_push[i]    = 1'b0;
      fe_pkt_push_link_pc[i]     = {CORE_XLEN{1'b0}};
    end

    fe_lbuf_ic_req_valid_c = 1'b0;
    fe_lbuf_ic_req_c       = '0;
    fe_lbuf_ic_req_c.size  = mosaic_pkg::SZ_DBL;
    fe_lbuf_req_id_c       = fe_lbuf_req_id_q;
    fe_miss_way_sel_c      = 1'b0;
    fe_ftq_pf_want_c       = 1'b0;

    q_pred_taken  = 1'b0;
    q_pred_target = fe_q_link_pc_c;
    if (fe_pred_q_valid) begin
      if (fe_q_is_jal_c) begin
        q_pred_taken  = 1'b1;
        q_pred_target = fe_q_imm_tgt_c;
      end else if (fe_q_is_br_c) begin
        q_pred_taken  = fe_pred_out_bpu_valid_c ? fe_pred_out_taken_c : fe_q_is_bwd_c;
        q_pred_target = q_pred_taken ? fe_q_imm_tgt_c : fe_q_link_pc_c;
      end else if (fe_q_is_jalr_c) begin
        if (fe_q_is_ret_c && (fe_sras_sp_q != 5'd0)) begin
          q_pred_taken  = 1'b1;
          q_pred_target = fe_sras_mem_q[fe_sras_sp_q[3:0] - 4'd1];
        end else if (fe_pred_out_btb_hit_c) begin
          q_pred_taken  = 1'b1;
          q_pred_target = fe_pred_out_target_c;
        end else begin
          q_pred_taken  = 1'b0;
          q_pred_target = fe_q_link_pc_c;
        end
      end
    end

    l0_pred_t     = fe_q_l0_pre_c.is_ctrl ? q_pred_taken  : 1'b0;
    l0_pred_tgt   = fe_q_l0_pre_c.is_ctrl ? q_pred_target : fe_q_l0_pre_c.link_pc;
    last_packed_l = FE_PREFUS_IDX_W'(0);
    seen_ctrl     = 1'b0;
    seen_br_nt    = 1'b0;
    pack_open     = 1'b0;

    fe_lb_nxt_row_c        = {LB_ROW_W{1'b0}};
    fe_lb_nxt_start_lane_c = {FE_PREFUS_IDX_W{1'b0}};
    fe_lb_multibr_hit_c    = 1'b0;

    if (fe_lb_replay_active_c) begin
      // Wave 10D-4 + Wave 11C: 1R1W Multi-Branch Row-Packet Loop Buffer Replay
`ifdef MOSAIC_FE_MUTANT_LBUF_MULTIBR_BAD_LANE
      // NEGATIVE CONTROL: ignore mid-row start lane on internal forward skip
      start_l_v = {FE_PREFUS_IDX_W{1'b0}};
`else
      start_l_v = lb_rd_start_lane_q;
`endif
      rd_br0_act_v  = lb_rd_has_br_q && (lb_rd_br_lane_q >= start_l_v);
      rd_br1_act_v  = fe_policy_eff_c[10] && lb_rd_has_br1_q && (lb_rd_br1_lane_q >= start_l_v);
      br1_is_tail_v = lb_rd_is_tail_q && rd_br1_act_v;
      br0_is_tail_v = lb_rd_is_tail_q && rd_br0_act_v && !rd_br1_act_v;
      br0_taken_v   = rd_br0_act_v ? q_pred_taken : 1'b0;
      br1_taken_v   = rd_br1_act_v
                    ? (rd_br0_act_v ? (fe_pred_out_q2_valid_c ? fe_pred_out_q2_taken_c : lb_rd_br1_bwd_c)
                                    : q_pred_taken)
                    : 1'b0;
      fe_lb_br_taken_c  = br1_is_tail_v ? br1_taken_v : br0_taken_v;
      fe_lb_br2_taken_c = fe_pred_out_q2_valid_c ? fe_pred_out_q2_taken_c : lb_rd_br_bwd_c;
      fe_lb_unroll2_c   = fe_policy_eff_c[11] && !lb_rd_has_br1_q &&
                          (start_l_v == {FE_PREFUS_IDX_W{1'b0}}) &&
                          (CORE_DECODE_W >= 4) && (lb_last_row_q == {LB_ROW_W{1'b0}}) &&
                          lb_rd_is_tail_q && lb_rd_has_br_q && fe_lb_br_taken_c &&
                          (({1'b0, lb_rd_cnt_q} << 1) <= (FE_PREFUS_CNT_W+1)'(CORE_DECODE_W)) &&
                          (fe_pf_cnt_q <= FE_PFIFO_CNT_W'(FE_PFIFO_N - 2));

      fe_pkt_push_count_c = (int'(lb_rd_cnt_q) > int'(start_l_v))
                          ? FE_PREFUS_CNT_W'(int'(lb_rd_cnt_q) - int'(start_l_v))
                          : FE_PREFUS_CNT_W'(1);
      for (int unsigned l = 0; l < FE_PREFUS_W; l++) begin
        if ((l >= int'(start_l_v)) && (l < int'(lb_rd_cnt_q))) begin
          out_l_v = FE_PREFUS_IDX_W'(l - int'(start_l_v));
          fe_pkt_pc_c[out_l_v]         = lb_rd_pc_c[l];
          fe_pkt_bits_c[out_l_v]       = lb_rd_bits_q[l];
          fe_pkt_len_c[out_l_v]        = lb_rd_len_c[l];
          fe_pkt_push_link_pc[out_l_v] = lb_rd_pc_c[l] + CORE_XLEN'(lb_rd_len_c[l]);
        end
      end
      if (rd_br0_act_v) begin
        out_l_v = FE_PREFUS_IDX_W'(int'(lb_rd_br_lane_q) - int'(start_l_v));
        fe_pkt_push_is_ctrl[out_l_v]     = 1'b1;
        fe_pkt_push_is_branch[out_l_v]   = 1'b1;
        fe_pkt_push_pred_taken[out_l_v]  = br0_taken_v;
        fe_pkt_push_pred_target[out_l_v] = br0_taken_v ? lb_rd_br_tgt_c : lb_rd_br_link_c;
        fe_pkt_push_link_pc[out_l_v]     = lb_rd_br_link_c;
      end
      if (rd_br1_act_v && !(rd_br0_act_v && br0_taken_v)) begin
        out_l_v = FE_PREFUS_IDX_W'(int'(lb_rd_br1_lane_q) - int'(start_l_v));
        fe_pkt_push_is_ctrl[out_l_v]     = 1'b1;
        fe_pkt_push_is_branch[out_l_v]   = 1'b1;
        fe_pkt_push_pred_taken[out_l_v]  = br1_taken_v;
        fe_pkt_push_pred_target[out_l_v] = br1_taken_v ? lb_rd_br1_tgt_c : lb_rd_br1_link_c;
        fe_pkt_push_link_pc[out_l_v]     = lb_rd_br1_link_c;
      end

      int_take_v = 1'b0;
      int_lane_v = {FE_PREFUS_IDX_W{1'b0}};
      int_tgt_v  = {CORE_XLEN{1'b0}};
      if (rd_br0_act_v && br0_taken_v && !br0_is_tail_v) begin
        int_take_v = 1'b1;
        int_lane_v = lb_rd_br_lane_q;
        int_tgt_v  = lb_rd_br_tgt_c;
      end else if (rd_br1_act_v && br1_taken_v && !br1_is_tail_v) begin
        int_take_v = 1'b1;
        int_lane_v = lb_rd_br1_lane_q;
        int_tgt_v  = lb_rd_br1_tgt_c;
      end

      ibr_hit_v  = 1'b0;
      ibr_row_v  = {LB_ROW_W{1'b0}};
      ibr_lane_v = {FE_PREFUS_IDX_W{1'b0}};
      if (int_take_v && fe_policy_eff_c[10]) begin
        for (int m = 0; m < 2; m++) begin
          if (!ibr_hit_v && lb_ibr_valid_q[m] && lb_ibr_resolved_q[m] &&
              (lb_ibr_tgt_pc_q[m] == int_tgt_v)) begin
            ibr_hit_v  = 1'b1;
            ibr_row_v  = lb_ibr_tgt_row_q[m];
            ibr_lane_v = lb_ibr_tgt_lane_q[m];
          end
        end
      end

      tail_taken_v = br1_is_tail_v ? br1_taken_v : (br0_is_tail_v ? br0_taken_v : 1'b0);

      if (int_take_v) begin
        // Inner conditional branch predicted taken -> internal LBUF skip if resolved, else clean exit
        fe_pkt_push_count_c = FE_PREFUS_CNT_W'(int'(int_lane_v) - int'(start_l_v) + 1);
        fe_pkt_next_pc_c    = int_tgt_v;
        if (ibr_hit_v) begin
          fe_lb_exit_c           = 1'b0;
          fe_lb_nxt_row_c        = ibr_row_v;
          fe_lb_nxt_start_lane_c = ibr_lane_v;
          fe_lb_multibr_hit_c    = 1'b1;
        end else begin
          fe_lb_exit_c           = 1'b1;
        end
      end else if (fe_lb_unroll2_c) begin
        // 2x tight-loop unroll in 1 cycle
        fe_pkt_push_count_c = FE_PREFUS_CNT_W'(int'(lb_rd_cnt_q) * 2);
        for (int unsigned l = 0; l < FE_PREFUS_W; l++) begin
          if ((l >= int'(lb_rd_cnt_q)) && (l < (int'(lb_rd_cnt_q) * 2))) begin
            src_l_v = FE_PREFUS_IDX_W'(l - int'(lb_rd_cnt_q));
            fe_pkt_pc_c[l]         = lb_rd_pc_c[src_l_v];
            fe_pkt_bits_c[l]       = lb_rd_bits_q[src_l_v];
            fe_pkt_len_c[l]        = lb_rd_len_c[src_l_v];
            fe_pkt_push_link_pc[l] = lb_rd_pc_c[src_l_v] + CORE_XLEN'(lb_rd_len_c[src_l_v]);
            if (src_l_v == lb_rd_br_lane_q) begin
              fe_pkt_push_is_ctrl[l]     = 1'b1;
              fe_pkt_push_is_branch[l]   = 1'b1;
              fe_pkt_push_pred_taken[l]  = fe_lb_br2_taken_c;
              fe_pkt_push_pred_target[l] = fe_lb_br2_taken_c ? lb_rd_br_tgt_c : lb_rd_br_link_c;
              fe_pkt_push_link_pc[l]     = lb_rd_br_link_c;
            end
          end
        end
        fe_pkt_next_pc_c       = fe_lb_br2_taken_c ? lb_head_pc_q
                                                   : (lb_tail_pc_q + CORE_XLEN'(lb_tail_len_q));
        fe_lb_exit_c           = !fe_lb_br2_taken_c;
        fe_lb_nxt_row_c        = {LB_ROW_W{1'b0}};
        fe_lb_nxt_start_lane_c = {FE_PREFUS_IDX_W{1'b0}};
      end else if (lb_rd_is_tail_q) begin
        fe_pkt_next_pc_c       = tail_taken_v ? lb_head_pc_q
                                              : (lb_tail_pc_q + CORE_XLEN'(lb_tail_len_q));
        fe_lb_exit_c           = !tail_taken_v;
        fe_lb_nxt_row_c        = {LB_ROW_W{1'b0}};
        fe_lb_nxt_start_lane_c = {FE_PREFUS_IDX_W{1'b0}};
      end else begin
        fe_pkt_next_pc_c       = lb_rd_next_pc_c;
        fe_lb_exit_c           = 1'b0;
        fe_lb_nxt_row_c        = lb_rd_row_q + LB_ROW_W'(1);
        fe_lb_nxt_start_lane_c = {FE_PREFUS_IDX_W{1'b0}};
      end
      fe_pkt_lbuf_hit_c = 1'b1;
    end else begin
      // Populate Packetizer outputs (Lane 0..FE_PREFUS_W-1)
      fe_pkt_pc_c[0]             = fe_q_l0_pc_c;
      fe_pkt_bits_c[0]           = (fe_q_l0_pmp_c || fe_q_l0_fault_c) ? 32'd0 : fe_q_l0_raw_c;
      fe_pkt_len_c[0]            = (fe_q_l0_pmp_c || fe_q_l0_fault_c) ? 3'd4  : fe_q_l0_pre_c.len;
      fe_pkt_pmp_c[0]            = fe_q_l0_pmp_c;
      fe_pkt_fault_c[0]          = fe_q_l0_fault_c;
      fe_pkt_xcause_c[0]         = fe_q_l0_xcause_c;
      fe_pkt_push_is_ctrl[0]     = fe_q_l0_have_c && fe_q_l0_pre_c.is_ctrl;
      fe_pkt_push_is_branch[0]   = fe_q_l0_have_c && fe_q_l0_pre_c.is_branch;
      fe_pkt_push_is_jal[0]      = fe_q_l0_have_c && fe_q_l0_pre_c.is_jal;
      fe_pkt_push_is_jalr[0]     = fe_q_l0_have_c && fe_q_l0_pre_c.is_jalr;
      fe_pkt_push_is_call[0]     = fe_q_l0_have_c && fe_q_l0_pre_c.is_call;
      fe_pkt_push_is_ret[0]      = fe_q_l0_have_c && fe_q_l0_pre_c.is_return;
      fe_pkt_push_ras_pop[0]     = fe_q_l0_have_c && fe_q_l0_pre_c.is_return && fe_bpu_en_i;
      fe_pkt_push_ras_push[0]    = fe_q_l0_have_c && fe_q_l0_pre_c.is_call && fe_bpu_en_i;
      fe_pkt_push_link_pc[0]     = fe_q_l0_pre_c.link_pc;
      fe_pkt_push_pred_taken[0]  = l0_pred_t;
      fe_pkt_push_pred_target[0] = l0_pred_tgt;

      last_packed_l = FE_PREFUS_IDX_W'(0);
      seen_ctrl     = fe_q_l0_have_c && fe_q_l0_pre_c.is_ctrl;
      seen_br_nt    = fe_q_l0_have_c && fe_q_l0_pre_c.is_branch && !l0_pred_t;
      pack_open     = fe_q_l0_have_c && !fe_q_l0_pmp_c && !fe_q_l0_fault_c &&
                      !(fe_q_l0_pre_c.is_ctrl && l0_pred_t);
      seen_ctrl2 = 1'b0;
      for (int unsigned l = 1; l < FE_PREFUS_W; l++) begin
          l_is_ctrl     = fe_q_lane_pre_c[l].is_ctrl;
          l_is_tail_jal = (CORE_DECODE_W > 2) && seen_ctrl && seen_br_nt && !seen_ctrl2 &&
                          fe_q_lane_pre_c[l].is_jal &&
                          (fe_pf_cnt_q <= FE_PFIFO_CNT_W'(FE_PFIFO_N - 2));
          l_is_tail_ret = (CORE_DECODE_W > 2) && seen_ctrl && seen_br_nt && !seen_ctrl2 &&
                          fe_q_lane_pre_c[l].is_return && fe_bpu_en_i &&
                          (fe_sras_sp_q != 5'd0) &&
                          (fe_pf_cnt_q <= FE_PFIFO_CNT_W'(FE_PFIFO_N - 2));
          l_is_tail_br2 = (CORE_DECODE_W > 2) && seen_ctrl && seen_br_nt && !seen_ctrl2 &&
                          fe_q_lane_pre_c[l].is_branch &&
                          (fe_pf_cnt_q <= FE_PFIFO_CNT_W'(FE_PFIFO_N - 2));
          l_allow_ctrl2 = l_is_tail_jal || l_is_tail_ret || l_is_tail_br2;
          if (!seen_ctrl) begin
            l_pred_t   = l_is_ctrl ? q_pred_taken  : 1'b0;
            l_pred_tgt = l_is_ctrl ? q_pred_target : fe_q_lane_pre_c[l].link_pc;
          end else if (l_is_tail_br2) begin
            l_pred_t   = fe_pred_out_q2_valid_c ? fe_pred_out_q2_taken_c : fe_q_lane_pre_c[l].is_bwd;
            l_pred_tgt = l_pred_t ? fe_q_lane_pre_c[l].imm_target : fe_q_lane_pre_c[l].link_pc;
          end else begin
            l_pred_t   = l_allow_ctrl2;
            l_pred_tgt = l_is_tail_jal ? fe_q_lane_pre_c[l].imm_target
                       : (l_is_tail_ret ? fe_sras_mem_q[fe_sras_sp_q[3:0] - 4'd1]
                                        : fe_q_lane_pre_c[l].link_pc);
          end
          if (pack_open && fe_q_lane_can_c[l] && (!(seen_ctrl && l_is_ctrl) || l_allow_ctrl2)) begin
            fe_pkt_push_count_c        = FE_PREFUS_CNT_W'(l + 1);
            fe_pkt_pc_c[l]             = fe_q_lane_pc_c[l];
            fe_pkt_bits_c[l]           = fe_q_lane_raw_c[l];
            fe_pkt_len_c[l]            = fe_q_lane_pre_c[l].len;
            fe_pkt_pmp_c[l]            = 1'b0;
            fe_pkt_fault_c[l]          = 1'b0;
            fe_pkt_xcause_c[l]         = mosaic_pkg::EXC_INSN_ACCESS[4:0];
            fe_pkt_push_is_ctrl[l]     = l_is_ctrl;
            fe_pkt_push_is_branch[l]   = fe_q_lane_pre_c[l].is_branch;
            fe_pkt_push_is_jal[l]      = fe_q_lane_pre_c[l].is_jal;
            fe_pkt_push_is_jalr[l]     = fe_q_lane_pre_c[l].is_jalr;
            fe_pkt_push_is_call[l]     = fe_q_lane_pre_c[l].is_call;
            fe_pkt_push_is_ret[l]      = fe_q_lane_pre_c[l].is_return;
            fe_pkt_push_ras_pop[l]     = fe_q_lane_pre_c[l].is_return && fe_bpu_en_i;
            fe_pkt_push_ras_push[l]    = fe_q_lane_pre_c[l].is_call && fe_bpu_en_i;
            fe_pkt_push_link_pc[l]     = fe_q_lane_pre_c[l].link_pc;
            fe_pkt_push_pred_taken[l]  = l_pred_t;
            fe_pkt_push_pred_target[l] = l_pred_tgt;
            last_packed_l              = FE_PREFUS_IDX_W'(l);
            if (l_is_ctrl) begin
              if (!seen_ctrl) begin
                seen_br_nt = fe_q_lane_pre_c[l].is_branch && !l_pred_t;
              end else begin
                seen_ctrl2 = 1'b1;
              end
              seen_ctrl = 1'b1;
              if (l_pred_t) pack_open = 1'b0;
            end
          end else begin
            pack_open = 1'b0;
          end
      end

      // Wave 10D-4: Dual-Block Taken-Target Stitching (W4..W10)
      // When Block A terminates on a predicted-taken control transfer before CORE_DECODE_W-1
      // and the taken target hits fe_lbuf (same 4KiB page, no PMP/xlate), stitch straight-line
      // instructions from Block B into the remaining lanes (stopping before any 2nd ctrl op so
      // FE_PFIFO / u_fe_pred GHR/SRAS invariants stay 100% exact).
      if (CORE_FTQ_LBUF && (CORE_DECODE_W >= 4) && fe_bpu_en_i && fe_q_l0_have_c &&
          !fe_q_l0_pmp_c && !fe_q_l0_fault_c && !fe_cross_pg_q &&
          !xlate_active_c && !fe_lbuf_pmp_any_en_c && (lb_state_q != LB_CAPTURE) &&
          fe_pkt_push_is_ctrl[last_packed_l] && fe_pkt_push_pred_taken[last_packed_l] &&
          !(fe_pkt_push_is_branch[last_packed_l] && fe_q_is_bwd_c && (lb_state_q == LB_IDLE)) &&
          ((int'(last_packed_l) + 1) < FE_PREFUS_W)) begin : fe_stitch_blk
        st_tgt_v     = fe_pkt_push_pred_target[last_packed_l];
        st_set_v     = st_tgt_v[6 +: FE_LBUF_SET_W];
        st_tag_v     = st_tgt_v[6 + FE_LBUF_SET_W +: FE_LBUF_TAG_W];
        st_h0_v      = !fe_lbuf_inv_c && fe_lbuf_valid_q[st_set_v][0] && (fe_lbuf_tag_q[st_set_v][0] == st_tag_v);
        st_h1_v      = !fe_lbuf_inv_c && fe_lbuf_valid_q[st_set_v][1] && (fe_lbuf_tag_q[st_set_v][1] == st_tag_v);
        st_sram0_h_v = (FE_LBUF_LINES_EFF < 64) && !fe_lbuf_inv_c && !fe_lbuf_pmp_any_en_c &&
                       fe_sram_rd_v0_w[st_tgt_v[6]] &&
                       ({(!xlate_active_c && st_tgt_v[12]), st_tgt_v[11:7]} == fe_sram_ridx_w[st_tgt_v[6]]) &&
                       (st_tgt_v[63:12] == fe_sram_dout0_w[st_tgt_v[6]][563:512]);
        st_sram1_h_v = (FE_LBUF_LINES_EFF < 64) && !fe_lbuf_inv_c && !fe_lbuf_pmp_any_en_c &&
                       fe_sram_rd_v1_w[st_tgt_v[6]] &&
                       ({(!xlate_active_c && st_tgt_v[12]), st_tgt_v[11:7]} == fe_sram_ridx_w[st_tgt_v[6]]) &&
                       (st_tgt_v[63:12] == fe_sram_dout1_w[st_tgt_v[6]][563:512]);
        st_sram_h_v  = st_sram0_h_v || st_sram1_h_v;
        st_full_h_v  = st_h0_v || st_h1_v || st_sram_h_v;
        st_rset_v    = st_tgt_v[4:2] ^ st_tgt_v[7:5];
        st_sh0_v     = (FE_LBUF_LINES_EFF < 64) && !fe_lbuf_inv_c && !fe_lbuf_pmp_any_en_c &&
                       fe_st_v_w[st_rset_v][0] && (fe_st_tag_w[st_rset_v][0] == st_tgt_v[63:1]);
        st_sh1_v     = (FE_LBUF_LINES_EFF < 64) && !fe_lbuf_inv_c && !fe_lbuf_pmp_any_en_c &&
                       fe_st_v_w[st_rset_v][1] && (fe_st_tag_w[st_rset_v][1] == st_tgt_v[63:1]);
        st_snip_h_v  = st_sh0_v || st_sh1_v;
        st_hit_v     = (st_full_h_v || st_snip_h_v) && (st_tgt_v[63:12] == fe_pa0_c[63:12]) &&
                       (st_tgt_v[0] == 1'b0) &&
                       !(CORE_FTQ_LBUF && (lb_state_q == LB_LOCKED) && (st_tgt_v == lb_head_pc_q));
        if (st_full_h_v) begin
          st_wmask_v   = st_h0_v ? fe_lbuf_wmask_q[st_set_v][0]
                       : (st_h1_v ? fe_lbuf_wmask_q[st_set_v][1] : 8'hFF);
          st_line_v    = st_h0_v ? fe_lbuf_data_q[st_set_v][0]
                       : (st_h1_v ? fe_lbuf_data_q[st_set_v][1]
                                  : (st_sram0_h_v ? fe_sram_dout0_w[st_tgt_v[6]][511:0]
                                                  : fe_sram_dout1_w[st_tgt_v[6]][511:0]));
          for (int unsigned d = 0; d < 8; d++) begin
            st_dws_v[d] = st_line_v[d*64 +: 64];
          end
          st_base_dw_v = st_tgt_v[5:3];
          for (int unsigned d = 0; d < FE_SPAN_WIN_DW; d++) begin
            st_dw_idx_v = {1'b0, st_base_dw_v} + 4'(d);
            st_dw_v     = (st_dw_idx_v < 4'd8) ? st_dws_v[st_dw_idx_v[2:0]] : 64'd0;
            for (int unsigned h = 0; h < 4; h++) begin
              st_win_hw[d*4 + h] = st_dw_v[h*16 +: 16];
            end
          end
          st_off_v     = {1'b0, st_tgt_v[5:0]};
          st_max_b_v   = 8'd64;
        end else begin
          st_wmask_v   = 8'hFF;
          st_snip_v    = st_sh0_v ? fe_st_snip_w[st_rset_v][0]
                                  : fe_st_snip_w[st_rset_v][1];
          st_base_dw_v = 3'd0;
          for (int unsigned h = 0; h < 8; h++) begin
            st_win_hw[h] = st_snip_v[h*16 +: 16];
          end
          st_off_v     = 7'd0;
          st_max_b_v   = {3'd0, st_sh0_v ? fe_st_avail_w[st_rset_v][0]
                                         : fe_st_avail_w[st_rset_v][1]};
        end
        st_pc_v    = st_tgt_v;
        st_open_v  = st_hit_v;
        st_a_ras_v = fe_pkt_push_ras_push[last_packed_l] || fe_pkt_push_ras_pop[last_packed_l];
        for (int unsigned l = 1; l < FE_PREFUS_W; l++) begin
          if (st_open_v && (l > int'(last_packed_l))) begin
            sl_rel_hw_full_v = st_off_v[5:1] - {st_base_dw_v, 2'b00};
            sl_rel_hw_v      = sl_rel_hw_full_v[FE_SPAN_HW_W-1:0];
            sl_lo16_v        = st_win_hw[sl_rel_hw_v];
            sl_hi16_v        = st_win_hw[sl_rel_hw_v + FE_SPAN_HW_W'(1)];
            sl_rvc_v         = (sl_lo16_v[1:0] != 2'b11);
            sl_fits_v        = ({1'b0, st_off_v} < st_max_b_v) && st_wmask_v[st_off_v[5:3]] &&
                               (sl_rvc_v || ((({1'b0, st_off_v} + 8'd4) <= st_max_b_v) &&
                                             ((st_off_v[2:0] != 3'd6) || st_wmask_v[st_off_v[5:3] + 3'd1])));
            sl_raw_v         = sl_rvc_v ? {16'd0, sl_lo16_v} : {sl_hi16_v, sl_lo16_v};
            sl_pre_v  = fe_predec(st_pc_v, sl_raw_v);
            sl_tail_jal_v  = !seen_ctrl2 && sl_pre_v.is_jal && (!sl_pre_v.is_call || !st_a_ras_v) &&
                             (fe_pf_cnt_q <= FE_PFIFO_CNT_W'(FE_PFIFO_N - 2));
            sl_tail_ret_v  = !seen_ctrl2 && !st_a_ras_v && sl_pre_v.is_return && fe_bpu_en_i &&
                             (fe_sras_sp_q != 5'd0) &&
                             (fe_pf_cnt_q <= FE_PFIFO_CNT_W'(FE_PFIFO_N - 2));
            sl_tail_ctrl_v = sl_tail_jal_v || sl_tail_ret_v;
            if (sl_fits_v && (!sl_pre_v.is_ctrl || sl_tail_ctrl_v)) begin
              fe_pkt_push_count_c        = FE_PREFUS_CNT_W'(l + 1);
              fe_pkt_pc_c[l]             = st_pc_v;
              fe_pkt_bits_c[l]           = sl_raw_v;
              fe_pkt_len_c[l]            = sl_pre_v.len;
              fe_pkt_pmp_c[l]            = 1'b0;
              fe_pkt_fault_c[l]          = 1'b0;
              fe_pkt_xcause_c[l]         = mosaic_pkg::EXC_INSN_ACCESS[4:0];
              fe_pkt_push_is_ctrl[l]     = sl_tail_ctrl_v;
              fe_pkt_push_is_branch[l]   = 1'b0;
              fe_pkt_push_is_jal[l]      = sl_tail_jal_v;
              fe_pkt_push_is_jalr[l]     = sl_tail_ret_v;
              fe_pkt_push_is_call[l]     = sl_tail_jal_v && sl_pre_v.is_call;
              fe_pkt_push_is_ret[l]      = sl_tail_ret_v;
              fe_pkt_push_ras_pop[l]     = sl_tail_ret_v && fe_bpu_en_i;
              fe_pkt_push_ras_push[l]    = sl_tail_jal_v && sl_pre_v.is_call && fe_bpu_en_i;
              fe_pkt_push_link_pc[l]     = sl_pre_v.link_pc;
              fe_pkt_push_pred_taken[l]  = sl_tail_ctrl_v;
              fe_pkt_push_pred_target[l] = sl_tail_jal_v ? sl_pre_v.imm_target
                                         : (sl_tail_ret_v ? fe_sras_mem_q[fe_sras_sp_q[3:0] - 4'd1]
                                                          : sl_pre_v.link_pc);
              last_packed_l              = FE_PREFUS_IDX_W'(l);
              st_off_v                   = st_off_v + (sl_rvc_v ? 7'd2 : 7'd4);
              st_pc_v                    = sl_pre_v.link_pc;
              if (sl_tail_ctrl_v) st_open_v = 1'b0;
            end else begin
              st_open_v = 1'b0;
            end
          end
        end
      end

      if (fe_q_l0_pmp_c || fe_q_l0_fault_c || fe_q_nxt_pmp_c) begin
        fe_pkt_next_pc_c = fe_q_l0_pc_c + CORE_XLEN'(4);
      end else if (fe_q_l0_have_c) begin
        fe_pkt_next_pc_c = (fe_pkt_push_is_ctrl[last_packed_l] &&
                            fe_pkt_push_pred_taken[last_packed_l])
                           ? fe_pkt_push_pred_target[last_packed_l]
                           : fe_pkt_push_link_pc[last_packed_l];
      end

      fe_pkt_lbuf_hit_c = fe_q_l0_have_c &&
                          !(fe_just_filled_q && (fe_just_filled_pa_q == fe_pa0_c[63:3])) &&
                          !(fe_rsp_byp_cur_hit_c && !fe_lbuf_req_is_lookahead_q &&
                            (fe_lbuf_req_pa_q == fe_pa0_c[63:3]));
    end

    fe_early_misp_pf_want_c  = fe_early_misp_hold_c && !fe_q_miss_want_c && !fe_lbuf_req_q &&
                               cache_en_i && want_imem_req &&
                               !fe_any_redir_c && !fe_lbuf_inv_c &&
                               !fe_lbuf_pmp_any_en_c && !fetch_xlate_active_c &&
                               (!CORE_HAS_PMP || (csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_M)) &&
                               !fe_early_misp_hit_c &&
                               core_pma_fetch_exec_ok(fe_early_misp_tgt_c, 2'd0) &&
                               mosaic_cfg_pkg::mosaic_pa_cacheable(fe_early_misp_tgt_c);

    fe_lbuf_lookahead_want_c = !fe_q_miss_want_c && !fe_early_misp_pf_want_c && !fe_lbuf_req_q &&
                               !fe_lb_replay_active_c &&
                               fe_fast_fetch_en_i && want_imem_req && !fe_early_misp_hold_c &&
                               !fe_any_redir_c && !fe_lbuf_inv_c &&
                               fe_xl_ok0_c && fetch_exec_auth_c && (fetch_xl_pbmt_c == 2'd0) &&
                               fe_p_cur_hit_c && !fe_cross_pg_q &&
                               !fe_lbuf_pmp_any_en_c &&
                               (!CORE_HAS_PMP || (csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_M)) &&
                               !(fe_lbuf_fault_q && (fe_lbuf_fault_pc_q == fetch_pc_q)) &&
                               (fe_pa0_c[5:3] < 3'd7) &&
                               core_pma_fetch_exec_ok({fe_pa0_c[63:6], fe_pa0_c[5:3] + 3'd1, 3'b000}, 2'd0) &&
                               !fe_p_cur_wmask_c[fe_pa0_c[5:3] + 3'd1];

    fe_ftq_pf_want_c         = CORE_FTQ_LBUF && fe_policy_eff_c[13] &&
                               !fe_q_miss_want_c && !fe_early_misp_pf_want_c &&
                               !fe_sram_hold_miss_c && !fe_sram_hold_nxt_c &&
                               !fe_lbuf_lookahead_want_c && !fe_lbuf_req_q && !fe_lb_replay_active_c &&
                               fe_fast_fetch_en_i && fe_bpu_en_i && cache_en_i && want_imem_req &&
                               !fe_early_misp_hold_c && !fe_any_redir_c && !fe_lbuf_inv_c &&
                               !fe_lbuf_pmp_any_en_c && !fetch_xlate_active_c &&
                               (!CORE_HAS_PMP || (csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_M)) &&
                               fe_ftq_pf_v_c && !fe_ftq_pf_hit_c &&
                               core_pma_fetch_exec_ok(fe_ftq_pf_pc_c, 2'd0) &&
                               mosaic_cfg_pkg::mosaic_pa_is_ram(fe_ftq_pf_pc_c) &&
                               mosaic_cfg_pkg::mosaic_pa_cacheable(fe_ftq_pf_pc_c);

    fe_lbuf_nxt_pf_want_c    = !fe_q_miss_want_c && !fe_early_misp_pf_want_c &&
                               !fe_sram_hold_miss_c && !fe_sram_hold_nxt_c &&
                               !fe_lbuf_lookahead_want_c && !fe_ftq_pf_want_c && !fe_lbuf_req_q &&
                               !fe_lb_replay_active_c &&
                               fe_fast_fetch_en_i && cache_en_i && want_imem_req &&
                               !fe_early_misp_hold_c &&
                               !fe_any_redir_c && !fe_lbuf_inv_c &&
                               fe_xl_ok0_c && fetch_exec_auth_c &&
                               fe_p_cur_hit_c && !fe_cross_pg_q &&
                               !fe_lbuf_pmp_any_en_c && !fetch_xlate_active_c &&
                               (!CORE_HAS_PMP || (csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_M)) &&
                               !(fe_lbuf_fault_q && (fe_lbuf_fault_pc_q == fetch_pc_q)) &&
                               (fe_pa0_c[11:6] != 6'h3F) &&
                               !fe_p_nxt_hit_c &&
                               !((FE_LBUF_LINES_EFF < 64) &&
                                 (fe_p_nxt_pa_c[6] ? fe_sram_b1_v_w[{(!xlate_active_c && fe_p_nxt_pa_c[12]), fe_p_nxt_pa_c[11:7]}]
                                                   : fe_sram_b0_v_w[{(!xlate_active_c && fe_p_nxt_pa_c[12]), fe_p_nxt_pa_c[11:7]}])) &&
                               (fe_p_off0_c >= 6'd32) &&
                               core_pma_fetch_exec_ok(fe_p_nxt_pa_c, 2'd0) &&
                               mosaic_cfg_pkg::mosaic_pa_cacheable(fe_p_nxt_pa_c) &&
                               !(fe_q_push_valid_c &&
                                 (fe_pkt_next_pc_c[63:6] != fe_pa0_c[63:6]) &&
                                 (fe_pkt_next_pc_c[63:6] != fe_p_nxt_pa_c[63:6]));

    fe_lbuf_req_target_pa_c  = fe_early_misp_pf_want_c ? fe_early_misp_tgt_c[63:3]
                             : fe_lbuf_lookahead_want_c ? {fe_pa0_c[63:6], fe_pa0_c[5:3] + 3'd1}
                             : fe_ftq_pf_want_c ? fe_ftq_pf_pc_c[63:3]
                             : fe_lbuf_nxt_pf_want_c ? fe_p_nxt_pa_c[63:3]
                             : fe_q_miss_pa_63_3_c;

    // Miss / lookahead / prefill way selection within indexed set
    tset_v = fe_lbuf_req_target_pa_c[6 +: FE_LBUF_SET_W];
    ttag_v = fe_lbuf_req_target_pa_c[6 + FE_LBUF_SET_W +: FE_LBUF_TAG_W];
    if (fe_lbuf_valid_q[tset_v][0] && (fe_lbuf_tag_q[tset_v][0] == ttag_v)) begin
      fe_miss_way_sel_c = 1'b0;
    end else if (fe_lbuf_valid_q[tset_v][1] && (fe_lbuf_tag_q[tset_v][1] == ttag_v)) begin
      fe_miss_way_sel_c = 1'b1;
    end else if (!fe_lbuf_valid_q[tset_v][0]) begin
      fe_miss_way_sel_c = 1'b0;
    end else if (!fe_lbuf_valid_q[tset_v][1]) begin
      fe_miss_way_sel_c = 1'b1;
    end else if ((fe_pa0_c[6 +: FE_LBUF_SET_W] == tset_v) &&
                 fe_lbuf_valid_q[tset_v][0] &&
                 (fe_lbuf_tag_q[tset_v][0] == fe_pa0_c[6 + FE_LBUF_SET_W +: FE_LBUF_TAG_W])) begin
      fe_miss_way_sel_c = 1'b1;
    end else if ((fe_pa0_c[6 +: FE_LBUF_SET_W] == tset_v) &&
                 fe_lbuf_valid_q[tset_v][1] &&
                 (fe_lbuf_tag_q[tset_v][1] == fe_pa0_c[6 + FE_LBUF_SET_W +: FE_LBUF_TAG_W])) begin
      fe_miss_way_sel_c = 1'b0;
    end else begin
      fe_miss_way_sel_c = fe_lbuf_repl_q[tset_v];
    end

    if ((fe_q_miss_want_c || fe_early_misp_pf_want_c ||
         fe_lbuf_lookahead_want_c || fe_ftq_pf_want_c || fe_lbuf_nxt_pf_want_c) &&
        !fe_lbuf_req_q && !v31_smt_ic_pend_c) begin
      fe_lbuf_ic_req_valid_c = 1'b1;
      fe_lbuf_ic_req_c.addr  = {fe_lbuf_req_target_pa_c, 3'b000};
      fe_lbuf_ic_req_c.size  = mosaic_pkg::SZ_DBL;
      fe_pkt_miss_req_c      = fe_q_miss_want_c;
    end
  end

  assign csr_pmp_or_sec_we_c  = csr_pmp_we || csr_mseccfg_we;
  assign pmp_smepmp_active_c  = (csr_mseccfg[1:0] != 2'b00);
  generate
    if (CORE_HAS_PMP) begin : g_pmp_lock_scan
      always_comb begin : p_pmp_lock_scan
        pmp_any_locked_c = 1'b0;
        for (int unsigned pi = 0; pi < mosaic_cfg_pkg::MOSAIC_PMP_ENTRIES; pi++) begin
          if (o_pmp_cfg[pi*8 + 7]) pmp_any_locked_c = 1'b1;
        end
      end
    end else begin : g_no_pmp_lock_scan
      assign pmp_any_locked_c = 1'b0;
    end
  endgenerate
  assign fe_lbuf_pmp_any_en_c = (o_pmp_cfg != {mosaic_cfg_pkg::MOSAIC_PMP_ENTRY_CFG_W{1'b0}}) ||
                                pmp_smepmp_active_c;
  assign fe_pkt_push_fire_c = fe_fast_fetch_en_i && !cvm_active_c &&
                              !v31_s0_hk_hold_native_c && !v31_smt_hold_native_c &&
                              fe_pkt_push_valid_c && dbuf_room && !dbuf_hold && !dbuf_purge;

  always_ff @(posedge clk) begin
    if (rst) begin
      fetch_xl_state_q <= FX_IDLE;
      fetch_xl_va_q    <= {CORE_XLEN{1'b0}};
      fetch_xl_pa_q    <= {CORE_XLEN{1'b0}};
      fetch_xl_pbmt_q  <= 2'd0;
      fetch_xl_pmp_q   <= 4'd0;
      fetch_xl_cause_q <= mosaic_pkg::EXC_INSN_ACCESS[4:0];
      fetch_xl_htval_q <= 64'd0;
      fetch_xl_htinst_q <= 64'd0;
      fetch_xl_tval_q  <= 64'd0;
      fetch_xl_tval_pc_q <= 64'd0;
      fetch_xl_tval_valid_q <= 1'b0;
    end else if (fe_any_redir_c || !fetch_xlate_active_c || csr_pmp_or_sec_we_c || cvm_active_c) begin
      fetch_xl_state_q <= FX_IDLE;
      fetch_xl_tval_valid_q <= 1'b0;
    end else begin
      unique case (fetch_xl_state_q)
        FX_IDLE: begin
          if (fetch_xl_go_c) begin
            fetch_xl_va_q    <= fe_xl_va_req_c;
            fetch_xl_state_q <= FX_WALK;
          end
        end
        FX_WALK: begin
          if (itlb_xl_rsp_valid && itlb_xl_rsp_ready) begin
            if (itlb_xl_fault) begin
              fetch_xl_cause_q <= itlb_xl_cause + (itlb_xl_guest ? 5'd8 : 5'd0);
              fetch_xl_htval_q <= itlb_xl_guest ? itlb_xl_htval : 64'd0;
              fetch_xl_htinst_q <= itlb_xl_guest ? itlb_xl_htinst : 64'd0;
              if (!fetch_xl_tval_valid_q) begin
                fetch_xl_tval_q       <= HIER_MMU_V31_EN ? itlb_unused_tval : fetch_xl_va_q;
                fetch_xl_tval_pc_q    <= fetch_xl_va_q;
                fetch_xl_tval_valid_q <= HIER_MMU_V31_EN;
              end
              fetch_xl_state_q <= FX_FAULT;
            end else begin
              fetch_xl_pa_q    <= itlb_xl_pa;
              fetch_xl_pbmt_q  <= itlb_xl_pbmt;
              fetch_xl_pmp_q   <= itlb_eff_pmp_c;
              fetch_xl_state_q <= FX_READY;
            end
          end else if (!fetch_xl_match_c) begin
            fetch_xl_state_q <= FX_IDLE;
          end
        end
        FX_READY: begin
          if ((ic_cpu_req_valid && ic_cpu_req_ready) || fe_pkt_push_fire_c || fe_cross_step_start_c) begin
            fetch_xl_state_q <= FX_IDLE;
          end else if (!fetch_xl_match_c || fetch_pmp_deny_c) begin
            fetch_xl_state_q <= FX_IDLE;
          end
        end
        FX_FAULT: begin
          if (fe_fast_fetch_en_i ? fe_xl_fault_consume_c : fetch_xl_deliver_c) begin
            fetch_xl_state_q <= FX_IDLE;
          end
        end
        default: fetch_xl_state_q <= FX_IDLE;
      endcase
    end
  end

  assign fe_ta_redir_pc_c   = (!arb_sys_redirect && v31_unckpt_redir_tb_w)
                            ? v31_ta_arch_pc_w : redirect_pc;
  assign fe_br_rec_ta_tgt_c = v31_br_rec_is_tb_w ? v31_br_rec_ta_pc_w : br_rec_tgt_c;

  always_ff @(posedge clk) begin
    if (rst) begin
      fetch_pc_q <= RESET_PC;
    end else if (fetch_redir_valid) begin
`ifdef MOSAIC_CORE_MUTANT_REDIRECT_NEXT
      fetch_pc_q <= fe_ta_redir_pc_c + CORE_XLEN'(4);
`else
      fetch_pc_q <= fe_ta_redir_pc_c;
`endif
    end else if (br_rec_fire_c) begin
      fetch_pc_q <= fe_br_rec_ta_tgt_c;
    end else if (v31_s0_hk_pc_set_c) begin
      fetch_pc_q <= v31_s0_hk_next_pc_c;
    end else if (fe_fast_fetch_en_i) begin
      if (fe_pkt_push_fire_c) begin
        fetch_pc_q <= fe_eff_next_pc_c;
      end
    end else if (fetch_pmp_deny_c || fetch_xl_deliver_c) begin
      fetch_pc_q <= fetch_pc_q + CORE_XLEN'(4);
    end else if (fetch_rsp_live) begin
`ifdef MOSAIC_CORE_MUTANT_FETCH_PC_PLUS4
      fetch_pc_q <= fetch_pc_q + CORE_XLEN'(4);
`else
      fetch_pc_q <= fetch_pc_q + CORE_XLEN'(fetch_rsp_len);
`endif
    end
  end

  assign fe_sram_prom_we_c = (FE_LBUF_LINES_EFF < 64) && fe_fast_fetch_en_i &&
                             !fe_lbuf_inv_c && !fe_any_redir_c &&
                             !fe_lbuf_req_q && !ic_cpu_rsp_valid && !fe_lbuf_ic_req_valid_c &&
                             !fe_sram_ff_hit_c && fe_sram_cur_hit_c &&
                             (fe_pkt_push_fire_c || (fe_xl_ok0_c && fetch_exec_auth_c));

  // SRAM-friendly Line Buffer tag/data arrays (no global reset; gated by valid_q)
  always_ff @(posedge clk) begin
    if (fe_fast_fetch_en_i && fe_lbuf_req_q && !v31_smt_ic_pend_c && !cvm_active_c &&
        ic_cpu_rsp_valid && !fe_lbuf_inv_c && !fe_any_redir_c && !fe_lbuf_req_stale_q &&
        (ic_cpu_rsp_epoch == fe_epoch_q) && (ic_cpu_rsp_epoch == fe_lbuf_req_epoch_q) &&
        !ic_cpu_rsp.fault) begin
      fe_lbuf_tag_q[fe_lbuf_req_set_q][fe_lbuf_req_way_q] <=
          fe_lbuf_req_pa_q[6 + FE_LBUF_SET_W +: FE_LBUF_TAG_W];
      if (ic_cpu_rsp_line_valid && !fe_lbuf_pmp_any_en_c) begin
        if (CORE_CACHE_LINE_BYTES == 64) begin
          fe_lbuf_data_q[fe_lbuf_req_set_q][fe_lbuf_req_way_q] <= 512'(ic_cpu_rsp_line);
        end else if (fe_lbuf_req_pa_q[5]) begin
          fe_lbuf_data_q[fe_lbuf_req_set_q][fe_lbuf_req_way_q][511:256] <= 256'(ic_cpu_rsp_line);
        end else begin
          fe_lbuf_data_q[fe_lbuf_req_set_q][fe_lbuf_req_way_q][255:0] <= 256'(ic_cpu_rsp_line);
        end
      end else begin
        fe_lbuf_data_q[fe_lbuf_req_set_q][fe_lbuf_req_way_q][fe_lbuf_req_beat_q*64 +: 64] <=
            ic_cpu_rsp.rdata;
      end
    end else if (fe_sram_prom_we_c) begin
      fe_lbuf_tag_q[fe_pa0_c[6 +: FE_LBUF_SET_W]][fe_sram_prom_way_c] <=
          fe_pa0_c[6 + FE_LBUF_SET_W +: FE_LBUF_TAG_W];
      fe_lbuf_data_q[fe_pa0_c[6 +: FE_LBUF_SET_W]][fe_sram_prom_way_c] <=
          fe_sram_cur_data_c;
    end
  end

  // Line buffer + request + cross-page state machine
  always_ff @(posedge clk) begin
    if (rst) begin
      for (int s = 0; s < FE_LBUF_SETS; s++) begin
        fe_lbuf_valid_q[s]    <= {FE_LBUF_WAYS{1'b0}};
        fe_lbuf_repl_q[s]     <= 1'b0;
        for (int w = 0; w < FE_LBUF_WAYS; w++) begin
          fe_lbuf_wmask_q[s][w] <= 8'd0;
        end
      end
      fe_epoch_q          <= {CORE_EPOCH_W{1'b0}};
      fe_lbuf_req_q       <= 1'b0;
      fe_lbuf_req_way_q   <= 1'b0;
      fe_lbuf_req_set_q   <= {FE_LBUF_SET_W{1'b0}};
      fe_lbuf_req_beat_q  <= 3'd0;
      fe_lbuf_req_pa_q    <= 61'd0;
      fe_lbuf_req_epoch_q <= {CORE_EPOCH_W{1'b0}};
      fe_lbuf_req_id_q    <= {CORE_REQ_ID_W{1'b0}};
      fe_lbuf_req_stale_q <= 1'b0;
      fe_lbuf_req_is_lookahead_q <= 1'b0;
      fe_lbuf_fault_q     <= 1'b0;
      fe_lbuf_fault_pc_q  <= {CORE_XLEN{1'b0}};
      fe_cross_pg_q       <= 1'b0;
      fe_cross_lo16_q     <= 16'd0;
      fe_cross_pc0_q      <= {CORE_XLEN{1'b0}};
      fe_just_filled_q    <= 1'b0;
      fe_just_filled_pa_q <= 61'd0;
    end else begin
      fe_just_filled_q <= 1'b0;
      if (fe_lbuf_inv_c) begin
        for (int s = 0; s < FE_LBUF_SETS; s++) begin
          fe_lbuf_valid_q[s]    <= {FE_LBUF_WAYS{1'b0}};
          fe_lbuf_wmask_q[s][0] <= 8'd0;
          fe_lbuf_wmask_q[s][1] <= 8'd0;
        end
        if (fe_lbuf_req_q) fe_lbuf_req_stale_q <= 1'b1;
      end
      if (fe_any_redir_c || !fe_fast_fetch_en_i) begin
        fe_epoch_q      <= fe_epoch_q + CORE_EPOCH_W'(1);
        fe_lbuf_fault_q <= 1'b0;
        fe_cross_pg_q   <= 1'b0;
        if (fe_lbuf_req_q) fe_lbuf_req_stale_q <= 1'b1;
      end else begin
        if (fe_sram_prom_we_c) begin
          fe_lbuf_valid_q[fe_pa0_c[6 +: FE_LBUF_SET_W]][fe_sram_prom_way_c] <= 1'b1;
          fe_lbuf_wmask_q[fe_pa0_c[6 +: FE_LBUF_SET_W]][fe_sram_prom_way_c] <= 8'hFF;
          fe_lbuf_repl_q[fe_pa0_c[6 +: FE_LBUF_SET_W]]                      <= ~fe_sram_prom_way_c;
        end
        if (fe_cross_step_start_c && !fe_cross_pg_q) begin
          logic [15:0] sp_lo16;
          sp_lo16 = fe_p_cur_data_c[511:496];
          fe_cross_pg_q     <= 1'b1;
          fe_cross_lo16_q   <= sp_lo16;
          fe_cross_pc0_q    <= fetch_pc_q;
        end else if (fe_pkt_push_fire_c) begin
          fe_cross_pg_q   <= 1'b0;
          fe_lbuf_fault_q <= 1'b0;
          if (fe_p_cur_hit_c) begin
            fe_lbuf_repl_q[fe_pa0_c[6 +: FE_LBUF_SET_W]] <= ~fe_p_cur_hit_way_c;
          end
        end
      end

      if (fe_fast_fetch_en_i && ic_cpu_rsp_valid && !v31_smt_ic_pend_c) begin
        fe_lbuf_req_q <= 1'b0;
        if (!fe_lbuf_inv_c && !fe_any_redir_c && !fe_lbuf_req_stale_q &&
            (ic_cpu_rsp_epoch == fe_epoch_q) && (ic_cpu_rsp_epoch == fe_lbuf_req_epoch_q)) begin
          if (ic_cpu_rsp.fault) begin
            if (!fe_lbuf_req_is_lookahead_q) begin
              fe_lbuf_fault_q    <= 1'b1;
              fe_lbuf_fault_pc_q <= fetch_pc_q;
            end
          end else begin
            logic same_pa_v;
            same_pa_v = fe_lbuf_valid_q[fe_lbuf_req_set_q][fe_lbuf_req_way_q] &&
                        (fe_lbuf_tag_q[fe_lbuf_req_set_q][fe_lbuf_req_way_q] ==
                         fe_lbuf_req_pa_q[6 + FE_LBUF_SET_W +: FE_LBUF_TAG_W]);
            fe_lbuf_valid_q[fe_lbuf_req_set_q][fe_lbuf_req_way_q] <= 1'b1;
            if (ic_cpu_rsp_line_valid && !fe_lbuf_pmp_any_en_c) begin
              if (CORE_CACHE_LINE_BYTES == 64) begin
                fe_lbuf_wmask_q[fe_lbuf_req_set_q][fe_lbuf_req_way_q] <= 8'hFF;
              end else begin
                fe_lbuf_wmask_q[fe_lbuf_req_set_q][fe_lbuf_req_way_q] <=
                    (same_pa_v ? fe_lbuf_wmask_q[fe_lbuf_req_set_q][fe_lbuf_req_way_q] : 8'd0) |
                    (fe_lbuf_req_pa_q[5] ? 8'hF0 : 8'h0F);
              end
            end else begin
              fe_lbuf_wmask_q[fe_lbuf_req_set_q][fe_lbuf_req_way_q] <=
                  (same_pa_v ? fe_lbuf_wmask_q[fe_lbuf_req_set_q][fe_lbuf_req_way_q] : 8'd0) |
                  (8'd1 << fe_lbuf_req_beat_q);
            end
            fe_just_filled_q    <= !fe_lbuf_req_is_lookahead_q &&
                                   !(fe_rsp_byp_cur_hit_c && fe_pkt_push_fire_c &&
                                     (fe_lbuf_req_pa_q == fe_pa0_c[63:3]));
            fe_just_filled_pa_q <= fe_lbuf_req_pa_q;
          end
        end
      end

      if (fe_fast_fetch_en_i && fe_lbuf_ic_req_valid_c && ic_cpu_req_ready) begin
        logic [FE_LBUF_SET_W-1:0] req_set_v;
        req_set_v           = fe_lbuf_req_target_pa_c[6 +: FE_LBUF_SET_W];
        fe_lbuf_req_q       <= 1'b1;
        fe_lbuf_req_way_q   <= fe_miss_way_sel_c;
        fe_lbuf_req_set_q   <= req_set_v;
        fe_lbuf_req_beat_q  <= fe_lbuf_req_target_pa_c[5:3];
        fe_lbuf_req_pa_q    <= fe_lbuf_req_target_pa_c;
        fe_lbuf_req_epoch_q <= fe_epoch_q;
        fe_lbuf_req_id_q    <= fe_lbuf_req_id_q + CORE_REQ_ID_W'(1);
        fe_lbuf_req_stale_q <= 1'b0;
        fe_lbuf_req_is_lookahead_q <= fe_early_misp_pf_want_c ||
                                      fe_lbuf_lookahead_want_c ||
                                      fe_ftq_pf_want_c ||
                                      fe_lbuf_nxt_pf_want_c;
        if (!(fe_lbuf_valid_q[req_set_v][fe_miss_way_sel_c] &&
              (fe_lbuf_tag_q[req_set_v][fe_miss_way_sel_c] ==
               fe_lbuf_req_target_pa_c[6 + FE_LBUF_SET_W +: FE_LBUF_TAG_W]))) begin
          fe_lbuf_repl_q[req_set_v] <= ~fe_miss_way_sel_c;
        end
      end
    end
  end

  // Wave 20B Track 3: Clean unreset Even/Odd (`pa[6]`) x 2-Way 1RW synchronous
  // `$mem_v2` 16 KiB (`4 x 64x564b`) L0.5 backing SRAM + 16-entry Taken-Target
  // Stitch Snippet Cache for compact (`FE_LBUF_LINES_EFF < 64`) configurations.
  // Simultaneously pre-reads BOTH `cur` and `nxt` (`cur + 64B`) on every cycle
  // across the opposite-parity banks (`SIZE=64`, `RD_PORTS=1`, `WR_PORTS=1`,
  // `RD_CLK_ENABLE=1`), shedding ~67.5k inline FFs on W4_130NM with zero cross-line stalls.
  generate
    if (FE_LBUF_LINES_EFF < 64) begin : g_fe_lbuf_sram
      logic         fe_sram_prev_xl_q;
      logic         fe_sram_inv_all_c;
      logic         fe_sram_we_c, fe_sram_wr_bk_c;
      logic [5:0]   fe_sram_wr_idx_c;
      logic [563:0] fe_sram_wdata_c;
      logic [5:0]   fe_sram_rd_idx_c [0:1];

      logic         fe_landed_tgt_q;
      logic [1:0]   fe_st_v_q     [0:7];
      logic [7:0]   fe_st_repl_q;
      logic [62:0]  fe_st_tag_q   [0:7][0:1];
      logic [4:0]   fe_st_avail_q [0:7][0:1];
      logic [127:0] fe_st_snip_q  [0:7][0:1];

      assign fe_sram_inv_all_c = fe_lbuf_inv_c || (xlate_active_c != fe_sram_prev_xl_q);

      always_comb begin : p_fe_lbuf_sram_addr
        /* verilator lint_off UNUSEDSIGNAL */
        logic [CORE_XLEN-1:0] nxt_fpc_v, nxt_fpc_p1_v;
        /* verilator lint_on UNUSEDSIGNAL */
        logic [5:0]           cur_idx_v, nxt_idx_v;

        if (fetch_redir_valid) begin
          nxt_fpc_v = fe_ta_redir_pc_c;
        end else if (br_rec_fire_c) begin
          nxt_fpc_v = fe_br_rec_ta_tgt_c;
        end else if (fe_fast_fetch_en_i && fe_pkt_push_fire_c) begin
          nxt_fpc_v = fe_eff_next_pc_c;
        end else begin
          nxt_fpc_v = fetch_pc_q;
        end

        if (fe_sram_hold_miss_c) begin
          nxt_fpc_v = fe_pa0_c;
        end

        nxt_fpc_p1_v = fe_sram_hold_nxt_c ? fe_p_nxt_pa_c
                                          : {nxt_fpc_v[63:6] + 58'd1, 6'd0};
        cur_idx_v    = {(!xlate_active_c && nxt_fpc_v[12]),    nxt_fpc_v[11:7]};
        nxt_idx_v    = {(!xlate_active_c && nxt_fpc_p1_v[12]), nxt_fpc_p1_v[11:7]};

        if (fe_sram_hold_nxt_c) begin
          fe_sram_rd_idx_c[0] = nxt_fpc_p1_v[6] ? cur_idx_v : nxt_idx_v;
          fe_sram_rd_idx_c[1] = nxt_fpc_p1_v[6] ? nxt_idx_v : cur_idx_v;
        end else begin
          fe_sram_rd_idx_c[0] = nxt_fpc_v[6] ? nxt_idx_v : cur_idx_v;
          fe_sram_rd_idx_c[1] = nxt_fpc_v[6] ? cur_idx_v : nxt_idx_v;
        end

        fe_sram_we_c     = fe_rsp_byp_v_c && !fe_sram_inv_all_c;
        fe_sram_wr_bk_c  = fe_lbuf_req_pa_q[6];
        fe_sram_wr_idx_c = {(!xlate_active_c && fe_lbuf_req_pa_q[12]), fe_lbuf_req_pa_q[11:7]};
        fe_sram_wdata_c  = {fe_lbuf_req_pa_q[63:12], 512'(ic_cpu_rsp_line)};
      end

      for (genvar gbk = 0; gbk < 2; gbk++) begin : g_sram_bk
        (* ram_style = "block" *) logic [563:0] bk_mem0 [0:63];
        (* ram_style = "block" *) logic [563:0] bk_mem1 [0:63];
        logic [563:0] bk_dout0_q, bk_dout1_q;
        logic [63:0]  bk_v0_q, bk_v1_q, bk_repl_q;
        logic [5:0]   bk_ridx_q;
        logic         bk_rd_v0_q, bk_rd_v1_q;
        logic         bk_we_c, bk_wr_way_c, bk_re_c;
        logic         bk_we0_c, bk_we1_c;
        logic         bk_sram_we0_c, bk_sram_re0_c, bk_sram_we1_c, bk_sram_re1_c;
        logic [5:0]   bk_addr_c;

        always_comb begin : p_bk_ctrl
          bk_we_c       = fe_sram_we_c && (fe_sram_wr_bk_c == 1'(gbk));
          bk_wr_way_c   = !bk_v0_q[fe_sram_wr_idx_c] ? 1'b0
                        : (!bk_v1_q[fe_sram_wr_idx_c] ? 1'b1 : bk_repl_q[fe_sram_wr_idx_c]);
          bk_we0_c      = bk_we_c && !bk_wr_way_c;
          bk_we1_c      = bk_we_c &&  bk_wr_way_c;
          bk_re_c       = !bk_we_c && fe_fast_fetch_en_i && !fe_sram_inv_all_c &&
                          (bk_v0_q[fe_sram_rd_idx_c[gbk]] || bk_v1_q[fe_sram_rd_idx_c[gbk]]) &&
                          (!(bk_rd_v0_q || bk_rd_v1_q) || (bk_ridx_q != fe_sram_rd_idx_c[gbk]));
          bk_sram_we0_c = !rst && bk_we0_c;
          bk_sram_re0_c = !rst && bk_re_c && bk_v0_q[fe_sram_rd_idx_c[gbk]];
          bk_sram_we1_c = !rst && bk_we1_c;
          bk_sram_re1_c = !rst && bk_re_c && bk_v1_q[fe_sram_rd_idx_c[gbk]];
          bk_addr_c     = bk_we_c ? fe_sram_wr_idx_c : fe_sram_rd_idx_c[gbk];
        end

        always_ff @(posedge clk) begin : ff_bk_sram0_1rw
          if (bk_sram_we0_c) begin
            bk_mem0[bk_addr_c] <= fe_sram_wdata_c;
          end else if (bk_sram_re0_c) begin
            bk_dout0_q <= bk_mem0[bk_addr_c];
          end
        end

        always_ff @(posedge clk) begin : ff_bk_sram1_1rw
          if (bk_sram_we1_c) begin
            bk_mem1[bk_addr_c] <= fe_sram_wdata_c;
          end else if (bk_sram_re1_c) begin
            bk_dout1_q <= bk_mem1[bk_addr_c];
          end
        end

        always_ff @(posedge clk) begin : ff_bk_meta
          if (rst || fe_sram_inv_all_c) begin
            bk_v0_q    <= 64'd0;
            bk_v1_q    <= 64'd0;
            bk_repl_q  <= 64'd0;
            bk_rd_v0_q <= 1'b0;
            bk_rd_v1_q <= 1'b0;
            bk_ridx_q  <= 6'd0;
          end else if (bk_we_c) begin
            if (!bk_wr_way_c) begin
              bk_v0_q[fe_sram_wr_idx_c] <= 1'b1;
              if (bk_rd_v0_q && (bk_ridx_q == fe_sram_wr_idx_c)) bk_rd_v0_q <= 1'b0;
            end else begin
              bk_v1_q[fe_sram_wr_idx_c] <= 1'b1;
              if (bk_rd_v1_q && (bk_ridx_q == fe_sram_wr_idx_c)) bk_rd_v1_q <= 1'b0;
            end
            bk_repl_q[fe_sram_wr_idx_c] <= ~bk_wr_way_c;
          end else if (bk_re_c) begin
            bk_rd_v0_q <= bk_v0_q[bk_addr_c];
            bk_rd_v1_q <= bk_v1_q[bk_addr_c];
            bk_ridx_q  <= bk_addr_c;
          end
        end

        if (gbk == 0) begin : g_bk0_v
          assign fe_sram_b0_v_w = bk_v0_q | bk_v1_q;
        end else begin : g_bk1_v
          assign fe_sram_b1_v_w = bk_v0_q | bk_v1_q;
        end
        assign fe_sram_rd_v0_w[gbk] = bk_rd_v0_q;
        assign fe_sram_rd_v1_w[gbk] = bk_rd_v1_q;
        assign fe_sram_ridx_w[gbk]  = bk_ridx_q;
        assign fe_sram_dout0_w[gbk] = bk_dout0_q;
        assign fe_sram_dout1_w[gbk] = bk_dout1_q;
      end

      always_ff @(posedge clk) begin : ff_fe_st_meta
        if (rst) begin
          fe_sram_prev_xl_q <= 1'b0;
          fe_landed_tgt_q   <= 1'b0;
          fe_st_repl_q      <= 8'd0;
          for (int s = 0; s < 8; s++) fe_st_v_q[s] <= 2'b00;
        end else begin
          fe_sram_prev_xl_q <= xlate_active_c;
          if (fe_sram_inv_all_c) begin
            fe_landed_tgt_q <= 1'b0;
            fe_st_repl_q    <= 8'd0;
            for (int s = 0; s < 8; s++) fe_st_v_q[s] <= 2'b00;
          end else if (fetch_redir_valid || br_rec_fire_c) begin
            fe_landed_tgt_q <= 1'b1;
          end else if (fe_fast_fetch_en_i && fe_pkt_push_fire_c) begin
            logic [FE_PREFUS_IDX_W-1:0] last_c_idx_v;
            last_c_idx_v = (fe_consumed_raw_cnt_c != {FE_PREFUS_CNT_W{1'b0}})
                         ? FE_PREFUS_IDX_W'(int'(fe_consumed_raw_cnt_c) - 1)
                         : {FE_PREFUS_IDX_W{1'b0}};
            fe_landed_tgt_q <= (fe_eff_next_pc_c != fe_pkt_push_link_pc[last_c_idx_v]);
            if (fe_landed_tgt_q && !fe_lb_replay_active_c && !fe_cross_pg_q &&
                !xlate_active_c && !fe_lbuf_pmp_any_en_c &&
                fe_p_cur_hit_c && (fe_p_cur_wmask_c == 8'hFF) && (fe_pa0_c[0] == 1'b0)) begin
              logic [2:0] wset_v;
              logic       wh0_v, wh1_v, wway_v;
              wset_v = fe_pa0_c[4:2] ^ fe_pa0_c[7:5];
              wh0_v  = fe_st_v_q[wset_v][0] && (fe_st_tag_q[wset_v][0] == fe_pa0_c[63:1]);
              wh1_v  = fe_st_v_q[wset_v][1] && (fe_st_tag_q[wset_v][1] == fe_pa0_c[63:1]);
              if (wh0_v) begin
                fe_st_repl_q[wset_v] <= 1'b1;
              end else if (wh1_v) begin
                fe_st_repl_q[wset_v] <= 1'b0;
              end else begin
                wway_v = !fe_st_v_q[wset_v][0] ? 1'b0
                       : (!fe_st_v_q[wset_v][1] ? 1'b1 : fe_st_repl_q[wset_v]);
                fe_st_v_q[wset_v][wway_v] <= 1'b1;
                fe_st_repl_q[wset_v]      <= ~wway_v;
              end
            end
          end
        end
      end

      always_ff @(posedge clk) begin : ff_fe_st_snip_pay
        if (fe_fast_fetch_en_i && fe_pkt_push_fire_c && !fe_sram_inv_all_c && !fe_any_redir_c &&
            fe_landed_tgt_q && !fe_lb_replay_active_c && !fe_cross_pg_q &&
            !xlate_active_c && !fe_lbuf_pmp_any_en_c &&
            fe_p_cur_hit_c && (fe_p_cur_wmask_c == 8'hFF) && (fe_pa0_c[0] == 1'b0)) begin
          logic [2:0]   wset_v;
          logic         wh0_v, wh1_v, wway_v;
          logic [6:0]   rem_b_v;
          /* verilator lint_off UNUSEDSIGNAL */
          logic [191:0] snip_dw3_v;
          /* verilator lint_on UNUSEDSIGNAL */
          logic [127:0] snip_aligned_v;
          wset_v     = fe_pa0_c[4:2] ^ fe_pa0_c[7:5];
          wh0_v      = fe_st_v_q[wset_v][0] && (fe_st_tag_q[wset_v][0] == fe_pa0_c[63:1]);
          wh1_v      = fe_st_v_q[wset_v][1] && (fe_st_tag_q[wset_v][1] == fe_pa0_c[63:1]);
          rem_b_v    = 7'd64 - {1'b0, fe_pa0_c[5:0]};
          snip_dw3_v = {fe_p_cur_dw2_c, fe_p_cur_dw1_c, fe_p_cur_dw0_c};
          unique case (fe_p_off0_c[2:1])
            2'd0:    snip_aligned_v = snip_dw3_v[127:0];
            2'd1:    snip_aligned_v = snip_dw3_v[143:16];
            2'd2:    snip_aligned_v = snip_dw3_v[159:32];
            default: snip_aligned_v = snip_dw3_v[175:48];
          endcase
          if (!(wh0_v || wh1_v)) begin
            wway_v = !fe_st_v_q[wset_v][0] ? 1'b0
                   : (!fe_st_v_q[wset_v][1] ? 1'b1 : fe_st_repl_q[wset_v]);
            fe_st_tag_q[wset_v][wway_v]   <= fe_pa0_c[63:1];
            fe_st_avail_q[wset_v][wway_v] <= (rem_b_v >= 7'd16) ? 5'd16 : rem_b_v[4:0];
            fe_st_snip_q[wset_v][wway_v]  <= snip_aligned_v;
          end
        end
      end

      for (genvar gs = 0; gs < 8; gs++) begin : g_fe_st_wire
        assign fe_st_v_w[gs] = fe_st_v_q[gs];
        for (genvar gw = 0; gw < 2; gw++) begin : g_fe_st_way_wire
          assign fe_st_tag_w[gs][gw]   = fe_st_tag_q[gs][gw];
          assign fe_st_avail_w[gs][gw] = fe_st_avail_q[gs][gw];
          assign fe_st_snip_w[gs][gw]  = fe_st_snip_q[gs][gw];
        end
      end
    end else begin : g_no_fe_lbuf_sram
      assign fe_sram_b0_v_w  = 64'd0;
      assign fe_sram_b1_v_w  = 64'd0;
      assign fe_sram_rd_v0_w = 2'b00;
      assign fe_sram_rd_v1_w = 2'b00;
      for (genvar gbk = 0; gbk < 2; gbk++) begin : g_no_bk_wire
        assign fe_sram_ridx_w[gbk]  = 6'd0;
        assign fe_sram_dout0_w[gbk] = 564'd0;
        assign fe_sram_dout1_w[gbk] = 564'd0;
      end
      for (genvar gs = 0; gs < 8; gs++) begin : g_no_fe_st_wire
        assign fe_st_v_w[gs] = 2'b00;
        for (genvar gw = 0; gw < 2; gw++) begin : g_no_fe_st_way_wire
          assign fe_st_tag_w[gs][gw]   = 63'd0;
          assign fe_st_avail_w[gs][gw] = 5'd0;
          assign fe_st_snip_w[gs][gw]  = 128'd0;
        end
      end
    end
  endgenerate

  // =========================================================================
  // 1d. Wave 10D-4: Decoupled FTQ + 1R1W Row-Packet Loop Buffer (CORE_FTQ_LBUF)
  // =========================================================================
  // Loop-buffer capture helper combinational scan of current consumed packet
  logic                       fe_lb_cap_has_br_c,  fe_lb_cap_br_bwd_c,  fe_lb_cap_br_taken_c;
  logic [FE_PREFUS_IDX_W-1:0] fe_lb_cap_br_lane_c;
  logic [CORE_XLEN-1:0]       fe_lb_cap_br_tgt_c;
  logic                       fe_lb_cap_has_br1_c, fe_lb_cap_br1_bwd_c, fe_lb_cap_br1_taken_c;
  logic [FE_PREFUS_IDX_W-1:0] fe_lb_cap_br1_lane_c;
  logic [CORE_XLEN-1:0]       fe_lb_cap_br1_tgt_c;
  logic                       fe_lb_start_cap_c,   fe_lb_relock_cap_c;
  logic [CORE_XLEN-1:0]       fe_lb_start_head_c,  fe_lb_start_tail_c;
  logic [2:0]                 fe_lb_start_tlen_c;

  always_comb begin : fe_lb_cap_scan_comb
    logic [3:0] ctrl_cnt_v, max_ctrl_v;
    logic       any_bad_v;
    logic       tail0_ok_v, tail1_ok_v;
    logic       bwd_tail_cand_v;
    logic [CORE_XLEN-1:0] bwd_tail_tgt_v;
    logic [FE_PREFUS_IDX_W-1:0] last_l_v;
    ctrl_cnt_v            = 4'd0;
    max_ctrl_v            = fe_policy_eff_c[10] ? 4'd2 : 4'd1;
    any_bad_v             = fe_cross_pg_q || xlate_active_c || fe_lbuf_pmp_any_en_c ||
                            (fus_inhibit_cnt_q != 2'd0);
    fe_lb_cap_has_br_c    = 1'b0;
    fe_lb_cap_br_bwd_c    = 1'b0;
    fe_lb_cap_br_taken_c  = 1'b0;
    fe_lb_cap_br_lane_c   = {FE_PREFUS_IDX_W{1'b0}};
    fe_lb_cap_br_tgt_c    = {CORE_XLEN{1'b0}};
    fe_lb_cap_has_br1_c   = 1'b0;
    fe_lb_cap_br1_bwd_c   = 1'b0;
    fe_lb_cap_br1_taken_c = 1'b0;
    fe_lb_cap_br1_lane_c  = {FE_PREFUS_IDX_W{1'b0}};
    fe_lb_cap_br1_tgt_c   = {CORE_XLEN{1'b0}};
    last_l_v              = (fe_consumed_raw_cnt_c != {FE_PREFUS_CNT_W{1'b0}})
                          ? FE_PREFUS_IDX_W'(int'(fe_consumed_raw_cnt_c) - 1)
                          : {FE_PREFUS_IDX_W{1'b0}};
    for (int unsigned l = 0; l < FE_PREFUS_W; l++) begin
      if (l < int'(fe_consumed_raw_cnt_c)) begin
        if (fe_pkt_pmp_c[l] || fe_pkt_fault_c[l] || fe_pkt_illegal_c[l]) begin
          any_bad_v = 1'b1;
        end
        if (fe_pkt_push_is_ctrl[l]) begin
          ctrl_cnt_v = ctrl_cnt_v + 4'd1;
          if (!fe_pkt_push_is_branch[l]) begin
            any_bad_v = 1'b1;
          end else if (!fe_lb_cap_has_br_c) begin
            fe_lb_cap_has_br_c    = 1'b1;
            fe_lb_cap_br_lane_c   = FE_PREFUS_IDX_W'(l);
            fe_lb_cap_br_taken_c  = fe_pkt_push_pred_taken[l];
            fe_lb_cap_br_tgt_c    = fe_pkt_push_pred_taken[l]
                                  ? fe_pkt_push_pred_target[l]
                                  : fe_q_lane_pre_c[l].imm_target;
            fe_lb_cap_br_bwd_c    = fe_q_lane_pre_c[l].is_bwd;
          end else if (fe_policy_eff_c[10] && !fe_lb_cap_has_br1_c) begin
            fe_lb_cap_has_br1_c   = 1'b1;
            fe_lb_cap_br1_lane_c  = FE_PREFUS_IDX_W'(l);
            fe_lb_cap_br1_taken_c = fe_pkt_push_pred_taken[l];
            fe_lb_cap_br1_tgt_c   = fe_pkt_push_pred_taken[l]
                                  ? fe_pkt_push_pred_target[l]
                                  : fe_q_lane_pre_c[l].imm_target;
            fe_lb_cap_br1_bwd_c   = fe_q_lane_pre_c[l].is_bwd;
          end
        end
      end
    end
    tail0_ok_v           = fe_lb_cap_has_br_c && (ctrl_cnt_v == 4'd1) &&
                           (fe_pkt_pc_c[fe_lb_cap_br_lane_c] == lb_tail_pc_q) &&
                           fe_lb_cap_br_taken_c && (fe_lb_cap_br_tgt_c == lb_head_pc_q) &&
                           (fe_lb_cap_br_lane_c == last_l_v);
    tail1_ok_v           = fe_policy_eff_c[10] && fe_lb_cap_has_br1_c && (ctrl_cnt_v == 4'd2) &&
                           !fe_lb_cap_br_taken_c &&
                           (fe_pkt_pc_c[fe_lb_cap_br1_lane_c] == lb_tail_pc_q) &&
                           fe_lb_cap_br1_taken_c && (fe_lb_cap_br1_tgt_c == lb_head_pc_q) &&
                           (fe_lb_cap_br1_lane_c == last_l_v);
    fe_lb_cap_hit_tail_c = tail0_ok_v || tail1_ok_v;
    fe_lb_cap_bad_c      = any_bad_v || (ctrl_cnt_v > max_ctrl_v) ||
                           ((lb_wr_row_q == {LB_ROW_W{1'b0}}) && (fe_pkt_pc_c[0] != lb_head_pc_q)) ||
                           (fe_lb_cap_has_br_c && fe_lb_cap_br_taken_c && !tail0_ok_v) ||
                           (fe_lb_cap_has_br1_c && fe_lb_cap_br1_taken_c && !tail1_ok_v) ||
                           (!fe_lb_cap_hit_tail_c && (lb_wr_row_q == LB_ROW_W'(LB_ROWS - 1)));

    bwd_tail_cand_v = 1'b0;
    bwd_tail_tgt_v  = {CORE_XLEN{1'b0}};
    if ((ctrl_cnt_v == 4'd1) && fe_lb_cap_has_br_c &&
        (fe_lb_cap_br_lane_c == last_l_v) && fe_lb_cap_br_taken_c) begin
      bwd_tail_cand_v = 1'b1;
      bwd_tail_tgt_v  = fe_lb_cap_br_tgt_c;
    end else if (fe_policy_eff_c[10] && (ctrl_cnt_v == 4'd2) &&
                 fe_lb_cap_has_br1_c && !fe_lb_cap_br_taken_c &&
                 (fe_lb_cap_br1_lane_c == last_l_v) && fe_lb_cap_br1_taken_c) begin
      bwd_tail_cand_v = 1'b1;
      bwd_tail_tgt_v  = fe_lb_cap_br1_tgt_c;
    end

    fe_lb_start_cap_c  = CORE_FTQ_LBUF && fe_policy_eff_c[9] && (lb_state_q == LB_IDLE) &&
                         !fe_lb_inv_c && !fe_any_redir_c && !any_bad_v && fe_pkt_push_fire_c &&
                         bwd_tail_cand_v &&
                         (bwd_tail_tgt_v < fe_pkt_pc_c[last_l_v]) &&
                         ((fe_pkt_pc_c[last_l_v] - bwd_tail_tgt_v) <= 64'd256);
    fe_lb_relock_cap_c = CORE_FTQ_LBUF && fe_policy_eff_c[9] && (lb_state_q == LB_LOCKED) &&
                         !fe_lb_inv_c && !fe_any_redir_c && !any_bad_v && fe_pkt_push_fire_c &&
                         bwd_tail_cand_v &&
                         (bwd_tail_tgt_v != lb_head_pc_q) &&
                         (bwd_tail_tgt_v < fe_pkt_pc_c[last_l_v]) &&
                         ((fe_pkt_pc_c[last_l_v] - bwd_tail_tgt_v) <= 64'd256);
    fe_lb_start_head_c = bwd_tail_tgt_v;
    fe_lb_start_tail_c = fe_pkt_pc_c[last_l_v];
    fe_lb_start_tlen_c = fe_pkt_len_c[last_l_v];
  end

  // FTQ producer next-PC combinational lookup
  logic                 ftq_nftc_hit_c;
  logic [FTQ_NFTC_W-1:0] ftq_nftc_rd_idx_c;
  logic [CORE_XLEN-1:0] ftq_prod_nxt_pc_c;
  logic                 ftq_push_en_c;
  logic                 ftq_pop_en_c;
  logic                 ftq_resync_c;
  always_comb begin : fe_ftq_comb
    ftq_nftc_rd_idx_c = ftq_prod_pc_q[6 +: FTQ_NFTC_W];
    ftq_nftc_hit_c    = ftq_nftc_valid_q[ftq_nftc_rd_idx_c] &&
                        (ftq_nftc_tag_q[ftq_nftc_rd_idx_c] == ftq_prod_pc_q[63:6]);
    ftq_prod_nxt_pc_c = ftq_nftc_hit_c
                      ? ftq_nftc_tgt_q[ftq_nftc_rd_idx_c]
                      : ({ftq_prod_pc_q[63:6], 6'd0} + 64'd64);
    ftq_pop_en_c      = CORE_FTQ_LBUF && fe_pkt_push_fire_c && !fe_lb_replay_active_c &&
                        (ftq_cnt_q != {FTQ_CNT_W{1'b0}}) &&
                        ((ftq_pc_q[ftq_head_q][63:6] == fe_eff_next_pc_c[63:6]) ||
                         ((ftq_pc_q[ftq_head_q][63:6] == fe_pkt_pc_c[0][63:6]) &&
                          (fe_eff_next_pc_c[63:6] != fe_pkt_pc_c[0][63:6])));
    ftq_resync_c      = CORE_FTQ_LBUF && fe_pkt_push_fire_c && !fe_lb_replay_active_c &&
                        (fe_eff_next_pc_c[63:6] != fe_pkt_pc_c[0][63:6]) &&
                        (fe_eff_next_pc_c[63:6] != (fe_pkt_pc_c[0][63:6] + 58'd1)) &&
                        !((ftq_cnt_q != {FTQ_CNT_W{1'b0}}) &&
                          (ftq_pc_q[ftq_head_q][63:6] == fe_eff_next_pc_c[63:6]));
    ftq_push_en_c     = CORE_FTQ_LBUF && fe_fast_fetch_en_i && fe_bpu_en_i &&
                        !fe_lbuf_inv_c && !fe_any_redir_c && !ftq_resync_c &&
                        !fe_lb_replay_active_c && (ftq_cnt_q < FTQ_CNT_W'(FTQ_N));
  end

  // Unreset FTQ + NFTC + 1R1W Row-Packet Loop Buffer bulk SRAMs (clock-only for Slang)
  always_ff @(posedge clk) begin : fe_ftq_lb_sram_ff
    if (CORE_FTQ_LBUF) begin
      if (fe_cmt_ctrl_valid_c && bot_res_taken_q[fe_rob_bot_idx_q[fe_cmt_ctrl_idx_c]]) begin
        ftq_nftc_tag_q[fe_cmt_ctrl_pc_c[6 +: FTQ_NFTC_W]] <= fe_cmt_ctrl_pc_c[63:6];
        ftq_nftc_tgt_q[fe_cmt_ctrl_pc_c[6 +: FTQ_NFTC_W]] <= bot_target_q[fe_rob_bot_idx_q[fe_cmt_ctrl_idx_c]];
      end
      if (ftq_push_en_c) begin
        ftq_pc_q[ftq_tail_q]     <= ftq_prod_pc_q;
      end
      // Loop buffer SRAM write during LB_CAPTURE
      if ((lb_state_q == LB_CAPTURE) && !fe_lb_inv_c && !fe_any_redir_c &&
          fe_pkt_push_fire_c && !fe_lb_cap_bad_c) begin
        lb_mem_cnt_q[lb_wr_row_q]      <= fe_consumed_raw_cnt_c;
        lb_mem_pc0_q[lb_wr_row_q]      <= fe_pkt_pc_c[0];
        lb_mem_has_br_q[lb_wr_row_q]   <= fe_lb_cap_has_br_c;
        lb_mem_br_lane_q[lb_wr_row_q]  <= fe_lb_cap_br_lane_c;
        lb_mem_has_br1_q[lb_wr_row_q]  <= fe_lb_cap_has_br1_c;
        lb_mem_br1_lane_q[lb_wr_row_q] <= fe_lb_cap_br1_lane_c;
        lb_mem_is_tail_q[lb_wr_row_q]  <= fe_lb_cap_hit_tail_c;
        for (int unsigned l = 0; l < FE_PREFUS_W; l++) begin
          lb_mem_bits_q[lb_wr_row_q][l] <= fe_pkt_bits_c[l];
        end
        if (lb_wr_row_q == {LB_ROW_W{1'b0}}) begin
          lb_row0_cnt_q      <= fe_consumed_raw_cnt_c;
          lb_row0_pc0_q      <= fe_pkt_pc_c[0];
          lb_row0_has_br_q   <= fe_lb_cap_has_br_c;
          lb_row0_br_lane_q  <= fe_lb_cap_br_lane_c;
          lb_row0_has_br1_q  <= fe_lb_cap_has_br1_c;
          lb_row0_br1_lane_q <= fe_lb_cap_br1_lane_c;
          lb_row0_is_tail_q  <= fe_lb_cap_hit_tail_c;
          for (int unsigned l = 0; l < FE_PREFUS_W; l++) begin
            lb_row0_bits_q[l] <= fe_pkt_bits_c[l];
          end
        end
        if (fe_lb_cap_hit_tail_c) begin
          // Preload row 0 into rd buffer for immediate 0-bubble LB_REPLAY next cycle
          if (lb_wr_row_q == {LB_ROW_W{1'b0}}) begin
            lb_rd_cnt_q      <= fe_consumed_raw_cnt_c;
            lb_rd_pc0_q      <= fe_pkt_pc_c[0];
            lb_rd_has_br_q   <= fe_lb_cap_has_br_c;
            lb_rd_br_lane_q  <= fe_lb_cap_br_lane_c;
            lb_rd_has_br1_q  <= fe_lb_cap_has_br1_c;
            lb_rd_br1_lane_q <= fe_lb_cap_br1_lane_c;
            lb_rd_is_tail_q  <= 1'b1;
            for (int unsigned l = 0; l < FE_PREFUS_W; l++) begin
              lb_rd_bits_q[l] <= fe_pkt_bits_c[l];
            end
          end else begin
            lb_rd_cnt_q      <= lb_row0_cnt_q;
            lb_rd_pc0_q      <= lb_row0_pc0_q;
            lb_rd_has_br_q   <= lb_row0_has_br_q;
            lb_rd_br_lane_q  <= lb_row0_br_lane_q;
            lb_rd_has_br1_q  <= lb_row0_has_br1_q;
            lb_rd_br1_lane_q <= lb_row0_br1_lane_q;
            lb_rd_is_tail_q  <= lb_row0_is_tail_q;
            for (int unsigned l = 0; l < FE_PREFUS_W; l++) begin
              lb_rd_bits_q[l] <= lb_row0_bits_q[l];
            end
          end
        end
      end else if (fe_lb_enter_replay_c) begin
        lb_rd_cnt_q      <= lb_row0_cnt_q;
        lb_rd_pc0_q      <= lb_row0_pc0_q;
        lb_rd_has_br_q   <= lb_row0_has_br_q;
        lb_rd_br_lane_q  <= lb_row0_br_lane_q;
        lb_rd_has_br1_q  <= lb_row0_has_br1_q;
        lb_rd_br1_lane_q <= lb_row0_br1_lane_q;
        lb_rd_is_tail_q  <= lb_row0_is_tail_q;
        for (int unsigned l = 0; l < FE_PREFUS_W; l++) begin
          lb_rd_bits_q[l] <= lb_row0_bits_q[l];
        end
      end else if (fe_lb_replay_active_c && fe_pkt_push_fire_c && !fe_lb_exit_c &&
                   (fe_consumed_raw_cnt_c == fe_pkt_push_count_c)) begin
        if (fe_lb_nxt_row_c == {LB_ROW_W{1'b0}}) begin
          lb_rd_cnt_q      <= lb_row0_cnt_q;
          lb_rd_pc0_q      <= lb_row0_pc0_q;
          lb_rd_has_br_q   <= lb_row0_has_br_q;
          lb_rd_br_lane_q  <= lb_row0_br_lane_q;
          lb_rd_has_br1_q  <= lb_row0_has_br1_q;
          lb_rd_br1_lane_q <= lb_row0_br1_lane_q;
          lb_rd_is_tail_q  <= lb_row0_is_tail_q;
          for (int unsigned l = 0; l < FE_PREFUS_W; l++) begin
            lb_rd_bits_q[l] <= lb_row0_bits_q[l];
          end
        end else begin
          lb_rd_cnt_q      <= lb_mem_cnt_q[fe_lb_nxt_row_c];
          lb_rd_pc0_q      <= lb_mem_pc0_q[fe_lb_nxt_row_c];
          lb_rd_has_br_q   <= lb_mem_has_br_q[fe_lb_nxt_row_c];
          lb_rd_br_lane_q  <= lb_mem_br_lane_q[fe_lb_nxt_row_c];
          lb_rd_has_br1_q  <= lb_mem_has_br1_q[fe_lb_nxt_row_c];
          lb_rd_br1_lane_q <= lb_mem_br1_lane_q[fe_lb_nxt_row_c];
          lb_rd_is_tail_q  <= lb_mem_is_tail_q[fe_lb_nxt_row_c];
          for (int unsigned l = 0; l < FE_PREFUS_W; l++) begin
            lb_rd_bits_q[l] <= lb_mem_bits_q[fe_lb_nxt_row_c][l];
          end
        end
      end
    end
  end

  // =========================================================================
  // 1e. Phase 2 Synchronous 1RW Predictor SRAM Alignment (`SYNC_PRED_SRAM`)
  // =========================================================================
  // When SYNC_PRED_SRAM == 0: direct combinational wire-through (0 logic/FFs,
  // 100% bit-exact p0..p3 & W4_STD).
  // When SYNC_PRED_SRAM == 1 (W4_STD_PROD default): zero-bubble F0 pre-query
  // across Loop Buffer replay (100% exact via per-row 5b branch offsets) and
  // normal fetch (64-entry fetch-block branch-offset cache), plus 1-entry
  // backpressure hold latch and 1RW RMW-safe BPU update scheduling.
  generate
    if (SYNC_PRED_SRAM) begin : g_sync_pred_sram
      localparam int unsigned BPC_SETS  = POD_F2_LEAN ? 16 : 128;
      localparam int unsigned BPC_W     = $clog2(BPC_SETS);
      localparam int unsigned BPC_TAG_W = 11;
      localparam int unsigned BPC_PAY_W = BPC_TAG_W + 5 + 4 + 1 + 5; // 26b

      // Per-LB-row 5-bit halfword offsets for zero-bubble LB_REPLAY F0 pre-query
      logic [4:0] lb_mem_br_off_q  [0:LB_ROWS-1];
      logic [4:0] lb_mem_br1_off_q [0:LB_ROWS-1];
      logic [4:0] lb_row0_br_off_q, lb_row0_br1_off_q;

      // 256-entry 2-way set-associative Fetch-Block Control-Offset Cache (`fe_f0_bpc`)
      // Eliminates direct-mapped ping-pong conflicts while keeping total storage compact (2x128x26b).
      logic [BPC_SETS-1:0]  bpc_v0_q, bpc_v1_q, bpc_lru_q;
      logic [BPC_PAY_W-1:0] bpc_pay0_q [0:BPC_SETS-1];
      logic [BPC_PAY_W-1:0] bpc_pay1_q [0:BPC_SETS-1];

      // Registered F1 query identity (tracks exact query launched into u_fe_pred at F0)
      logic                 f1_pred_valid_q;
      logic [CORE_XLEN-1:0] f1_pred_pc_q;
      logic                 f1_pred_is_br_q, f1_pred_is_ind_q;
      logic                 f1_pred_q2_v_q, f1_pred_q2_b1t_q;
      logic [CORE_XLEN-1:0] f1_pred_q2_pc_q;

      // 1-entry F1 prediction hold latch (survives decode-queue stalls while bpu_upd drains)
      logic                 hold_pred_v_q;
      logic [CORE_XLEN-1:0] hold_pred_pc_q;
      logic                 hold_pred_is_br_q, hold_pred_is_ind_q;
      logic                 hold_pred_q2_v_q, hold_pred_q2_b1t_q;
      logic [CORE_XLEN-1:0] hold_pred_q2_pc_q;
      logic                 hold_taken_q, hold_bpu_v_q, hold_btb_h_q;
      logic [CORE_XLEN-1:0] hold_tgt_q;
      logic                 hold_q2_v_q, hold_q2_t_q;

      logic pred_need_sram_c;
      logic pred_active_pkt_c;
      logic hold_hit_c;
      logic f1_hit_c;
      logic f1_src_hit_c;

      assign pred_need_sram_c  = fe_pred_q_valid &&
                                 (fe_q_is_br_c ||
                                  (fe_q_is_jalr_c && !(fe_q_is_ret_c && (fe_sras_sp_q != 5'd0))));
      assign pred_active_pkt_c = fe_lb_replay_active_c || fe_q_push_valid_c;

      assign hold_hit_c = hold_pred_v_q &&
                          (hold_pred_pc_q == fe_pred_q_pc) &&
                          (hold_pred_is_br_q == fe_pred_q_is_branch) &&
                          (hold_pred_is_ind_q == fe_pred_q_is_indir) &&
                          (!fe_pred_q2_valid ||
                           (hold_pred_q2_v_q &&
                            (hold_pred_q2_pc_q == fe_pred_q2_pc) &&
                            (hold_pred_q2_b1t_q == fe_pred_q2_br1_taken_c)));

      assign f1_hit_c   = f1_pred_valid_q &&
                          (f1_pred_pc_q == fe_pred_q_pc) &&
                          (f1_pred_is_br_q == fe_pred_q_is_branch) &&
                          (f1_pred_is_ind_q == fe_pred_q_is_indir) &&
                          (!fe_pred_q2_valid ||
                           (f1_pred_q2_v_q &&
                            (f1_pred_q2_pc_q == fe_pred_q2_pc) &&
                            (f1_pred_q2_b1t_q == fe_pred_q2_br1_taken_c)));

      assign f1_src_hit_c = hold_hit_c || f1_hit_c;

      assign fe_pred_sync_wait_c = fe_fast_fetch_en_i && fe_bpu_en_i && !cvm_active_c &&
                                   !fe_any_redir_c && !fe_lbuf_inv_c &&
                                   pred_active_pkt_c && pred_need_sram_c && !f1_src_hit_c;

      assign fe_pred_out_taken_c     = hold_hit_c ? hold_taken_q : fe_pred_taken_w;
      assign fe_pred_out_bpu_valid_c = hold_hit_c ? hold_bpu_v_q : fe_pred_bpu_valid_w;
      assign fe_pred_out_btb_hit_c   = hold_hit_c ? hold_btb_h_q : fe_pred_btb_hit_w;
      assign fe_pred_out_target_c    = hold_hit_c ? hold_tgt_q   : fe_pred_target_w;
      assign fe_pred_out_q2_valid_c  = hold_hit_c ? hold_q2_v_q  : fe_pred_q2_valid_w;
      assign fe_pred_out_q2_taken_c  = hold_hit_c ? hold_q2_t_q  : fe_pred_q2_taken_w;

      // Zero-bubble F0 pre-query address generator (acyclic: reads F1/pack -> drives F0 SRAM regs)
      always_comb begin : p_sync_pred_f0_gen
        /* verilator lint_off UNUSEDSIGNAL */
        logic [CORE_XLEN-1:0]       nxt_fpc_v;
        /* verilator lint_on UNUSEDSIGNAL */
        logic                       nxt_is_lb_v;
        logic                       nxt_lb_has_br_v, nxt_lb_has_br1_v, nxt_lb_is_tail_v;
        logic [FE_PREFUS_IDX_W-1:0] nxt_lb_br_lane_v, nxt_lb_br1_lane_v, nxt_lb_start_v;
        logic [FE_PREFUS_CNT_W-1:0] nxt_lb_cnt_v;
        logic [LB_ROW_W-1:0]        nxt_lb_last_row_v;
        logic [CORE_XLEN-1:0]       nxt_lb_br0_pc_v, nxt_lb_br1_pc_v;
        logic                       nxt_rd_br0_v, nxt_rd_br1_v;
        logic [BPC_W-1:0]           bpc_ridx_v;
        logic [BPC_TAG_W-1:0]       bpc_rtag_v;
        logic [BPC_PAY_W-1:0]       bpc_rpay0_v, bpc_rpay1_v;
        logic [14:0]                bpc_rpay_v;
        logic                       bpc_rh0_v, bpc_rh1_v;
        logic                       stall_hold_v;

        fe_pred_in_valid_c    = 1'b0;
        fe_pred_in_pc_c       = {CORE_XLEN{1'b0}};
        fe_pred_in_is_br_c    = 1'b0;
        fe_pred_in_is_jmp_c   = 1'b0;
        fe_pred_in_is_ret_c   = 1'b0;
        fe_pred_in_is_ind_c   = 1'b0;
        fe_pred_in_q2_valid_c = 1'b0;
        fe_pred_in_q2_pc_c    = {CORE_XLEN{1'b0}};
        fe_pred_in_q2_b1t_c   = 1'b0;

        nxt_fpc_v         = fetch_pc_q;
        nxt_is_lb_v       = 1'b0;
        nxt_lb_has_br_v   = 1'b0;
        nxt_lb_has_br1_v  = 1'b0;
        nxt_lb_is_tail_v  = 1'b0;
        nxt_lb_br_lane_v  = {FE_PREFUS_IDX_W{1'b0}};
        nxt_lb_br1_lane_v = {FE_PREFUS_IDX_W{1'b0}};
        nxt_lb_start_v    = {FE_PREFUS_IDX_W{1'b0}};
        nxt_lb_cnt_v      = {FE_PREFUS_CNT_W{1'b0}};
        nxt_lb_last_row_v = lb_last_row_q;
        nxt_lb_br0_pc_v   = {CORE_XLEN{1'b0}};
        nxt_lb_br1_pc_v   = {CORE_XLEN{1'b0}};
        nxt_rd_br0_v      = 1'b0;
        nxt_rd_br1_v      = 1'b0;
        bpc_ridx_v        = {BPC_W{1'b0}};
        bpc_rtag_v        = {BPC_TAG_W{1'b0}};
        bpc_rpay0_v       = {BPC_PAY_W{1'b0}};
        bpc_rpay1_v       = {BPC_PAY_W{1'b0}};
        bpc_rpay_v        = 15'd0;
        bpc_rh0_v         = 1'b0;
        bpc_rh1_v         = 1'b0;
        stall_hold_v      = !fe_any_redir_c && !fe_pkt_push_fire_c &&
                            (hold_pred_v_q || (pred_active_pkt_c && pred_need_sram_c && f1_src_hit_c));

        if (!rst && fe_fast_fetch_en_i && fe_bpu_en_i && !cvm_active_c && !fe_lbuf_inv_c) begin
          if (fe_pred_sync_wait_c) begin
            // Priority 1: F1 miss recovery — launch exact current packet query into F0
            fe_pred_in_valid_c    = 1'b1;
            fe_pred_in_pc_c       = fe_pred_q_pc;
            fe_pred_in_is_br_c    = fe_pred_q_is_branch;
            fe_pred_in_is_jmp_c   = fe_pred_q_is_jump;
            fe_pred_in_is_ret_c   = fe_pred_q_is_return;
            fe_pred_in_is_ind_c   = fe_pred_q_is_indir;
            fe_pred_in_q2_valid_c = fe_pred_q2_valid;
            fe_pred_in_q2_pc_c    = fe_pred_q2_pc;
            fe_pred_in_q2_b1t_c   = fe_pred_q2_br1_taken_c;
          end else begin
            // Determine if next cycle executes from Loop Buffer replay
            if (CORE_FTQ_LBUF && !fe_lb_inv_c && !fe_any_redir_c) begin
              if ((lb_state_q == LB_CAPTURE) && fe_pkt_push_fire_c &&
                  !fe_lb_cap_bad_c && fe_lb_cap_hit_tail_c) begin
                nxt_is_lb_v       = 1'b1;
                nxt_lb_start_v    = {FE_PREFUS_IDX_W{1'b0}};
                nxt_lb_last_row_v = lb_wr_row_q;
                if (lb_wr_row_q == {LB_ROW_W{1'b0}}) begin
                  nxt_lb_has_br_v   = fe_lb_cap_has_br_c;
                  nxt_lb_br_lane_v  = fe_lb_cap_br_lane_c;
                  nxt_lb_has_br1_v  = fe_lb_cap_has_br1_c;
                  nxt_lb_br1_lane_v = fe_lb_cap_br1_lane_c;
                  nxt_lb_is_tail_v  = 1'b1;
                  nxt_lb_cnt_v      = fe_consumed_raw_cnt_c;
                  nxt_lb_br0_pc_v   = fe_pkt_pc_c[fe_lb_cap_br_lane_c];
                  nxt_lb_br1_pc_v   = fe_pkt_pc_c[fe_lb_cap_br1_lane_c];
                end else begin
                  nxt_lb_has_br_v   = lb_row0_has_br_q;
                  nxt_lb_br_lane_v  = lb_row0_br_lane_q;
                  nxt_lb_has_br1_v  = lb_row0_has_br1_q;
                  nxt_lb_br1_lane_v = lb_row0_br1_lane_q;
                  nxt_lb_is_tail_v  = lb_row0_is_tail_q;
                  nxt_lb_cnt_v      = lb_row0_cnt_q;
                  nxt_lb_br0_pc_v   = lb_row0_pc0_q + {58'd0, lb_row0_br_off_q, 1'b0};
                  nxt_lb_br1_pc_v   = lb_row0_pc0_q + {58'd0, lb_row0_br1_off_q, 1'b0};
                end
              end else if (fe_lb_enter_replay_c) begin
                nxt_is_lb_v       = 1'b1;
                nxt_lb_start_v    = {FE_PREFUS_IDX_W{1'b0}};
                nxt_lb_last_row_v = lb_last_row_q;
                nxt_lb_has_br_v   = lb_row0_has_br_q;
                nxt_lb_br_lane_v  = lb_row0_br_lane_q;
                nxt_lb_has_br1_v  = lb_row0_has_br1_q;
                nxt_lb_br1_lane_v = lb_row0_br1_lane_q;
                nxt_lb_is_tail_v  = lb_row0_is_tail_q;
                nxt_lb_cnt_v      = lb_row0_cnt_q;
                nxt_lb_br0_pc_v   = lb_row0_pc0_q + {58'd0, lb_row0_br_off_q, 1'b0};
                nxt_lb_br1_pc_v   = lb_row0_pc0_q + {58'd0, lb_row0_br1_off_q, 1'b0};
              end else if (fe_lb_replay_active_c && fe_pkt_push_fire_c && !fe_lb_exit_c &&
                           (fe_consumed_raw_cnt_c == fe_pkt_push_count_c)) begin
                nxt_is_lb_v       = 1'b1;
                nxt_lb_start_v    = fe_lb_nxt_start_lane_c;
                nxt_lb_last_row_v = lb_last_row_q;
                if (fe_lb_nxt_row_c == {LB_ROW_W{1'b0}}) begin
                  nxt_lb_has_br_v   = lb_row0_has_br_q;
                  nxt_lb_br_lane_v  = lb_row0_br_lane_q;
                  nxt_lb_has_br1_v  = lb_row0_has_br1_q;
                  nxt_lb_br1_lane_v = lb_row0_br1_lane_q;
                  nxt_lb_is_tail_v  = lb_row0_is_tail_q;
                  nxt_lb_cnt_v      = lb_row0_cnt_q;
                  nxt_lb_br0_pc_v   = lb_row0_pc0_q + {58'd0, lb_row0_br_off_q, 1'b0};
                  nxt_lb_br1_pc_v   = lb_row0_pc0_q + {58'd0, lb_row0_br1_off_q, 1'b0};
                end else begin
                  nxt_lb_has_br_v   = lb_mem_has_br_q[fe_lb_nxt_row_c];
                  nxt_lb_br_lane_v  = lb_mem_br_lane_q[fe_lb_nxt_row_c];
                  nxt_lb_has_br1_v  = lb_mem_has_br1_q[fe_lb_nxt_row_c];
                  nxt_lb_br1_lane_v = lb_mem_br1_lane_q[fe_lb_nxt_row_c];
                  nxt_lb_is_tail_v  = lb_mem_is_tail_q[fe_lb_nxt_row_c];
                  nxt_lb_cnt_v      = lb_mem_cnt_q[fe_lb_nxt_row_c];
                  nxt_lb_br0_pc_v   = lb_mem_pc0_q[fe_lb_nxt_row_c] +
                                      {58'd0, lb_mem_br_off_q[fe_lb_nxt_row_c], 1'b0};
                  nxt_lb_br1_pc_v   = lb_mem_pc0_q[fe_lb_nxt_row_c] +
                                      {58'd0, lb_mem_br1_off_q[fe_lb_nxt_row_c], 1'b0};
                end
              end
            end

            if (nxt_is_lb_v) begin
              // Priority 2: Loop Buffer exact next-row F0 pre-query (0 stall cycles)
              nxt_rd_br0_v = nxt_lb_has_br_v && (nxt_lb_br_lane_v >= nxt_lb_start_v);
              nxt_rd_br1_v = fe_policy_eff_c[10] && nxt_lb_has_br1_v &&
                             (nxt_lb_br1_lane_v >= nxt_lb_start_v);
              if (nxt_rd_br0_v) begin
                fe_pred_in_valid_c = 1'b1;
                fe_pred_in_pc_c    = nxt_lb_br0_pc_v;
                fe_pred_in_is_br_c = 1'b1;
                if (nxt_rd_br1_v) begin
                  fe_pred_in_q2_valid_c = 1'b1;
                  fe_pred_in_q2_pc_c    = nxt_lb_br1_pc_v;
                  fe_pred_in_q2_b1t_c   = 1'b0;
                end else if (fe_policy_eff_c[11] && !nxt_lb_has_br1_v &&
                             (nxt_lb_start_v == {FE_PREFUS_IDX_W{1'b0}}) &&
                             (CORE_DECODE_W >= 4) &&
                             (nxt_lb_last_row_v == {LB_ROW_W{1'b0}}) &&
                             nxt_lb_is_tail_v &&
                             (({1'b0, nxt_lb_cnt_v} << 1) <= (FE_PREFUS_CNT_W+1)'(CORE_DECODE_W))) begin
                  fe_pred_in_q2_valid_c = 1'b1;
                  fe_pred_in_q2_pc_c    = nxt_lb_br0_pc_v;
                  fe_pred_in_q2_b1t_c   = 1'b1;
                end
              end else if (nxt_rd_br1_v) begin
                fe_pred_in_valid_c = 1'b1;
                fe_pred_in_pc_c    = nxt_lb_br1_pc_v;
                fe_pred_in_is_br_c = 1'b1;
              end
            end else if (!stall_hold_v) begin
              // Priority 4: Normal fetch next-PC F0 pre-query via 256-entry BPC table
              if (fetch_redir_valid) begin
                nxt_fpc_v = fe_ta_redir_pc_c;
              end else if (br_rec_fire_c) begin
                nxt_fpc_v = fe_br_rec_ta_tgt_c;
              end else if (fe_pkt_push_fire_c) begin
                nxt_fpc_v = fe_eff_next_pc_c;
              end else begin
                nxt_fpc_v = fetch_pc_q;
              end

              bpc_ridx_v  = nxt_fpc_v[1 +: BPC_W] ^ nxt_fpc_v[1 + BPC_W +: BPC_W];
              bpc_rtag_v  = nxt_fpc_v[1 + BPC_W +: BPC_TAG_W];
              bpc_rpay0_v = bpc_pay0_q[bpc_ridx_v];
              bpc_rpay1_v = bpc_pay1_q[bpc_ridx_v];
              bpc_rh0_v   = bpc_v0_q[bpc_ridx_v] && (bpc_rpay0_v[25:15] == bpc_rtag_v);
              bpc_rh1_v   = bpc_v1_q[bpc_ridx_v] && (bpc_rpay1_v[25:15] == bpc_rtag_v);
              bpc_rpay_v  = bpc_rh0_v ? bpc_rpay0_v[14:0] : bpc_rpay1_v[14:0];
              if (bpc_rh0_v || bpc_rh1_v) begin
                fe_pred_in_valid_c    = 1'b1;
                fe_pred_in_pc_c       = nxt_fpc_v + {58'd0, bpc_rpay_v[14:10], 1'b0};
                fe_pred_in_is_br_c    = bpc_rpay_v[9];
                fe_pred_in_is_jmp_c   = bpc_rpay_v[8];
                fe_pred_in_is_ret_c   = bpc_rpay_v[7];
                fe_pred_in_is_ind_c   = bpc_rpay_v[6];
                fe_pred_in_q2_valid_c = bpc_rpay_v[5];
                fe_pred_in_q2_pc_c    = nxt_fpc_v + {58'd0, bpc_rpay_v[4:0], 1'b0};
                fe_pred_in_q2_b1t_c   = 1'b0;
              end
            end
          end
        end else if (!rst && fe_bpu_en_i && cvm_active_c && cvm_pred_q_valid_w) begin
          // Wave 27 Phase 1B/2C: Reuse idle u_fe_pred (TAGE-L-SC + 2-way BTB + 3-table ITTAGE)
          // in exact 1-cycle lockstep with uoc_s1 -> uoc_s2 (0% overhead when cvm_active_c == 0).
          // Use KIND_JUMP on known indirect JALR blocks (s1_nbtb_tk in {4, 6}) so 2-way BTB
          // provides a valid fallback whenever ITTAGE misses on a new GHR!
          fe_pred_in_valid_c  = 1'b1;
          fe_pred_in_pc_c     = cvm_pred_q_pc_w;
          fe_pred_in_is_br_c  = !cvm_pred_q_is_jmp_w;
          fe_pred_in_is_jmp_c =  cvm_pred_q_is_jmp_w;
          fe_pred_in_is_ind_c = 1'b1;
        end
      end

      // Replicated 1R1W SDP predictor tables sustain 1 update/cycle with zero RMW bubbles!
      assign fe_pred_upd_block_misp_c = 1'b0;
      assign fe_pred_upd_block_q_c    = 1'b0;

      // 2-way BPC write-way selection (shared by payload RAM and valid/LRU FFs)
      logic [BPC_W-1:0]     bpc_widx_c;
      logic [BPC_TAG_W-1:0] bpc_wtag_c;
      logic                 bpc_wh0_c, bpc_wh1_c, bpc_wsel_w1_c;
      assign bpc_widx_c    = fetch_pc_q[1 +: BPC_W] ^ fetch_pc_q[1 + BPC_W +: BPC_W];
      assign bpc_wtag_c    = fetch_pc_q[1 + BPC_W +: BPC_TAG_W];
      assign bpc_wh0_c     = bpc_v0_q[bpc_widx_c] && (bpc_pay0_q[bpc_widx_c][25:15] == bpc_wtag_c);
      assign bpc_wh1_c     = bpc_v1_q[bpc_widx_c] && (bpc_pay1_q[bpc_widx_c][25:15] == bpc_wtag_c);
      assign bpc_wsel_w1_c = bpc_wh1_c ? 1'b1
                           : (bpc_wh0_c ? 1'b0
                                        : (!bpc_v0_q[bpc_widx_c] ? 1'b0
                                                                 : (!bpc_v1_q[bpc_widx_c] ? 1'b1 : bpc_lru_q[bpc_widx_c])));

      // Unreset Loop Buffer branch-offset & BPC payload storage
      always_ff @(posedge clk) begin : ff_sync_pred_tables
        /* verilator lint_off UNUSEDSIGNAL */
        logic [CORE_XLEN-1:0] lb_br0_diff_v, lb_br1_diff_v;
        logic [CORE_XLEN-1:0] bpc_off0_diff_v, bpc_off2_diff_v;
        /* verilator lint_on UNUSEDSIGNAL */
        logic [BPC_PAY_W-1:0] bpc_wpay_v;

        if (CORE_FTQ_LBUF && (lb_state_q == LB_CAPTURE) && !fe_lb_inv_c && !fe_any_redir_c &&
            fe_pkt_push_fire_c && !fe_lb_cap_bad_c) begin
          lb_br0_diff_v = fe_pkt_pc_c[fe_lb_cap_br_lane_c]  - fe_pkt_pc_c[0];
          lb_br1_diff_v = fe_pkt_pc_c[fe_lb_cap_br1_lane_c] - fe_pkt_pc_c[0];
          lb_mem_br_off_q[lb_wr_row_q]  <= lb_br0_diff_v[5:1];
          lb_mem_br1_off_q[lb_wr_row_q] <= lb_br1_diff_v[5:1];
          if (lb_wr_row_q == {LB_ROW_W{1'b0}}) begin
            lb_row0_br_off_q  <= lb_br0_diff_v[5:1];
            lb_row0_br1_off_q <= lb_br1_diff_v[5:1];
          end
        end

        if (!rst && fe_fast_fetch_en_i && fe_bpu_en_i && !cvm_active_c &&
            !fe_lbuf_inv_c && !fe_any_redir_c && fe_pkt_push_fire_c &&
            !fe_lb_replay_active_c && !fe_cross_pg_q && pred_need_sram_c) begin
          bpc_off0_diff_v = fe_pred_q_pc  - fetch_pc_q;
          bpc_off2_diff_v = fe_pred_q2_pc - fetch_pc_q;
          bpc_wpay_v      = {bpc_wtag_c,
                             bpc_off0_diff_v[5:1],
                             fe_pred_q_is_branch,
                             fe_pred_q_is_jump,
                             fe_pred_q_is_return,
                             fe_pred_q_is_indir,
                             fe_pred_q2_valid,
                             bpc_off2_diff_v[5:1]};
          if (bpc_wsel_w1_c) bpc_pay1_q[bpc_widx_c] <= bpc_wpay_v;
          else               bpc_pay0_q[bpc_widx_c] <= bpc_wpay_v;
        end
      end

      // Resettable F1 tracking, hold latch, and 2-way BPC valid/LRU vectors
      always_ff @(posedge clk) begin : ff_sync_pred_ctrl
        if (rst) begin
          bpc_v0_q           <= {BPC_SETS{1'b0}};
          bpc_v1_q           <= {BPC_SETS{1'b0}};
          bpc_lru_q          <= {BPC_SETS{1'b0}};
          f1_pred_valid_q    <= 1'b0;
          f1_pred_pc_q       <= {CORE_XLEN{1'b0}};
          f1_pred_is_br_q    <= 1'b0;
          f1_pred_is_ind_q   <= 1'b0;
          f1_pred_q2_v_q     <= 1'b0;
          f1_pred_q2_pc_q    <= {CORE_XLEN{1'b0}};
          f1_pred_q2_b1t_q   <= 1'b0;
          hold_pred_v_q      <= 1'b0;
          hold_pred_pc_q     <= {CORE_XLEN{1'b0}};
          hold_pred_is_br_q  <= 1'b0;
          hold_pred_is_ind_q <= 1'b0;
          hold_pred_q2_v_q   <= 1'b0;
          hold_pred_q2_pc_q  <= {CORE_XLEN{1'b0}};
          hold_pred_q2_b1t_q <= 1'b0;
          hold_taken_q       <= 1'b0;
          hold_bpu_v_q       <= 1'b0;
          hold_btb_h_q       <= 1'b0;
          hold_tgt_q         <= {CORE_XLEN{1'b0}};
          hold_q2_v_q        <= 1'b0;
          hold_q2_t_q        <= 1'b0;
        end else begin
          // 2-way BPC valid & LRU maintenance
          if (fe_lbuf_inv_c) begin
            bpc_v0_q  <= {BPC_SETS{1'b0}};
            bpc_v1_q  <= {BPC_SETS{1'b0}};
            bpc_lru_q <= {BPC_SETS{1'b0}};
          end else if (fe_fast_fetch_en_i && fe_bpu_en_i && !cvm_active_c &&
                       !fe_any_redir_c && fe_pkt_push_fire_c &&
                       !fe_lb_replay_active_c && !fe_cross_pg_q) begin
            if (pred_need_sram_c) begin
              if (bpc_wsel_w1_c) begin
                bpc_v1_q[bpc_widx_c]  <= 1'b1;
                bpc_lru_q[bpc_widx_c] <= 1'b0;
              end else begin
                bpc_v0_q[bpc_widx_c]  <= 1'b1;
                bpc_lru_q[bpc_widx_c] <= 1'b1;
              end
            end else begin
              if (bpc_wh0_c) bpc_v0_q[bpc_widx_c] <= 1'b0;
              if (bpc_wh1_c) bpc_v1_q[bpc_widx_c] <= 1'b0;
            end
          end

          // Dedicated Port-A F0 launch always succeeds (zero Port-B conflict)
          if (!fe_fast_fetch_en_i || !fe_bpu_en_i || cvm_active_c || fe_lbuf_inv_c) begin
            f1_pred_valid_q <= 1'b0;
          end else if (fe_pred_in_valid_c) begin
            f1_pred_valid_q  <= 1'b1;
            f1_pred_pc_q     <= fe_pred_in_pc_c;
            f1_pred_is_br_q  <= fe_pred_in_is_br_c;
            f1_pred_is_ind_q <= fe_pred_in_is_ind_c;
            f1_pred_q2_v_q   <= fe_pred_in_q2_valid_c;
            f1_pred_q2_pc_q  <= fe_pred_in_q2_pc_c;
            f1_pred_q2_b1t_q <= fe_pred_in_q2_b1t_c;
          end else begin
            f1_pred_valid_q  <= 1'b0;
          end

          // Backpressure hold latch for valid F1 prediction across stall cycles
          if (!fe_fast_fetch_en_i || !fe_bpu_en_i || cvm_active_c ||
              fe_lbuf_inv_c || fe_any_redir_c || fe_pkt_push_fire_c) begin
            hold_pred_v_q <= 1'b0;
          end else if (!hold_pred_v_q && pred_active_pkt_c && pred_need_sram_c && f1_hit_c) begin
            hold_pred_v_q      <= 1'b1;
            hold_pred_pc_q     <= fe_pred_q_pc;
            hold_pred_is_br_q  <= fe_pred_q_is_branch;
            hold_pred_is_ind_q <= fe_pred_q_is_indir;
            hold_pred_q2_v_q   <= fe_pred_q2_valid;
            hold_pred_q2_pc_q  <= fe_pred_q2_pc;
            hold_pred_q2_b1t_q <= fe_pred_q2_br1_taken_c;
            hold_taken_q       <= fe_pred_taken_w;
            hold_bpu_v_q       <= fe_pred_bpu_valid_w;
            hold_btb_h_q       <= fe_pred_btb_hit_w;
            hold_tgt_q         <= fe_pred_target_w;
            hold_q2_v_q        <= fe_pred_q2_valid_w;
            hold_q2_t_q        <= fe_pred_q2_taken_w;
          end
        end
      end
    end else begin : g_async_pred_sram
      assign fe_pred_in_valid_c       = (fe_bpu_en_i && cvm_active_c) ? cvm_pred_q_s2_valid_w : fe_pred_q_valid;
      assign fe_pred_in_pc_c          = (fe_bpu_en_i && cvm_active_c) ? cvm_pred_q_s2_pc_w    : fe_pred_q_pc;
      assign fe_pred_in_is_br_c       = (fe_bpu_en_i && cvm_active_c) ? 1'b1                  : fe_pred_q_is_branch;
      assign fe_pred_in_is_jmp_c      = (fe_bpu_en_i && cvm_active_c) ? 1'b0                  : fe_pred_q_is_jump;
      assign fe_pred_in_is_ret_c      = (fe_bpu_en_i && cvm_active_c) ? 1'b0                  : fe_pred_q_is_return;
      assign fe_pred_in_is_ind_c      = (fe_bpu_en_i && cvm_active_c) ? 1'b1                  : fe_pred_q_is_indir;
      assign fe_pred_in_q2_valid_c    = fe_pred_q2_valid;
      assign fe_pred_in_q2_pc_c       = fe_pred_q2_pc;
      assign fe_pred_in_q2_b1t_c      = fe_pred_q2_br1_taken_c;
      assign fe_pred_out_taken_c      = fe_pred_taken_w;
      assign fe_pred_out_bpu_valid_c  = fe_pred_bpu_valid_w;
      assign fe_pred_out_btb_hit_c    = fe_pred_btb_hit_w;
      assign fe_pred_out_target_c     = fe_pred_target_w;
      assign fe_pred_out_q2_valid_c   = fe_pred_q2_valid_w;
      assign fe_pred_out_q2_taken_c   = fe_pred_q2_taken_w;
      assign fe_pred_sync_wait_c      = 1'b0;
      assign fe_pred_upd_block_misp_c = 1'b0;
      assign fe_pred_upd_block_q_c    = 1'b0;
    end
  endgenerate

  // Compact reset control FSM for FTQ + Loop Buffer
  always_ff @(posedge clk) begin : fe_ftq_lb_ctl_ff
    if (rst || !CORE_FTQ_LBUF) begin
      ftq_valid_q      <= {FTQ_N{1'b0}};
      ftq_head_q       <= {FTQ_PTR_W{1'b0}};
      ftq_tail_q       <= {FTQ_PTR_W{1'b0}};
      ftq_pf_ptr_q     <= {FTQ_PTR_W{1'b0}};
      ftq_cnt_q        <= {FTQ_CNT_W{1'b0}};
      ftq_prod_pc_q    <= RESET_PC;
      ftq_nftc_valid_q <= {FTQ_NFTC_N{1'b0}};
      lb_state_q       <= LB_IDLE;
      lb_valid_q       <= 1'b0;
      lb_head_pc_q     <= {CORE_XLEN{1'b0}};
      lb_tail_pc_q     <= {CORE_XLEN{1'b0}};
      lb_tail_len_q    <= 3'd4;
      lb_last_row_q      <= {LB_ROW_W{1'b0}};
      lb_wr_row_q        <= {LB_ROW_W{1'b0}};
      lb_rd_row_q        <= {LB_ROW_W{1'b0}};
      lb_rd_start_lane_q <= {FE_PREFUS_IDX_W{1'b0}};
      lb_ibr_valid_q     <= 2'b00;
      lb_ibr_resolved_q  <= 2'b00;
      for (int m = 0; m < 2; m++) begin
        lb_ibr_tgt_pc_q[m]   <= {CORE_XLEN{1'b0}};
        lb_ibr_tgt_row_q[m]  <= {LB_ROW_W{1'b0}};
        lb_ibr_tgt_lane_q[m] <= {FE_PREFUS_IDX_W{1'b0}};
      end
      lb_sec_tag_q       <= 32'd0;
    end else begin
      // NFTC training validity
      if (fe_lbuf_inv_c) begin
        ftq_nftc_valid_q <= {FTQ_NFTC_N{1'b0}};
      end else if (fe_cmt_ctrl_valid_c && bot_res_taken_q[fe_rob_bot_idx_q[fe_cmt_ctrl_idx_c]]) begin
        ftq_nftc_valid_q[fe_cmt_ctrl_pc_c[6 +: FTQ_NFTC_W]] <= 1'b1;
      end

      // FTQ control FSM
      if (fe_lbuf_inv_c) begin
        ftq_valid_q   <= {FTQ_N{1'b0}};
        ftq_head_q    <= {FTQ_PTR_W{1'b0}};
        ftq_tail_q    <= {FTQ_PTR_W{1'b0}};
        ftq_pf_ptr_q  <= {FTQ_PTR_W{1'b0}};
        ftq_cnt_q     <= {FTQ_CNT_W{1'b0}};
        ftq_prod_pc_q <= fetch_pc_q;
      end else if (fetch_redir_valid) begin
        ftq_valid_q   <= {FTQ_N{1'b0}};
        ftq_head_q    <= {FTQ_PTR_W{1'b0}};
        ftq_tail_q    <= {FTQ_PTR_W{1'b0}};
        ftq_pf_ptr_q  <= {FTQ_PTR_W{1'b0}};
        ftq_cnt_q     <= {FTQ_CNT_W{1'b0}};
        ftq_prod_pc_q <= fe_ta_redir_pc_c;
      end else if (br_rec_fire_c) begin
`ifdef MOSAIC_FE_MUTANT_FTQ_NO_RECOVER
        // NEGATIVE CONTROL: fail to squash FTQ on execute-time branch recovery
`else
        ftq_valid_q   <= {FTQ_N{1'b0}};
        ftq_head_q    <= {FTQ_PTR_W{1'b0}};
        ftq_tail_q    <= {FTQ_PTR_W{1'b0}};
        ftq_pf_ptr_q  <= {FTQ_PTR_W{1'b0}};
        ftq_cnt_q     <= {FTQ_CNT_W{1'b0}};
        ftq_prod_pc_q <= fe_br_rec_ta_tgt_c;
`endif
      end else if (ftq_resync_c) begin
        ftq_valid_q   <= {FTQ_N{1'b0}};
        ftq_head_q    <= {FTQ_PTR_W{1'b0}};
        ftq_tail_q    <= {FTQ_PTR_W{1'b0}};
        ftq_pf_ptr_q  <= {FTQ_PTR_W{1'b0}};
        ftq_cnt_q     <= {FTQ_CNT_W{1'b0}};
        ftq_prod_pc_q <= fe_eff_next_pc_c;
      end else begin
        logic [FTQ_PTR_W-1:0] nh_v, nt_v, np_v;
        logic [FTQ_CNT_W-1:0] nc_v;
        nh_v = ftq_head_q;
        nt_v = ftq_tail_q;
        np_v = ftq_pf_ptr_q;
        nc_v = ftq_cnt_q;
        if (ftq_pop_en_c) begin
          ftq_valid_q[nh_v] <= 1'b0;
          nh_v = nh_v + FTQ_PTR_W'(1);
          nc_v = nc_v - FTQ_CNT_W'(1);
        end
        if (ftq_push_en_c) begin
          ftq_valid_q[nt_v] <= 1'b1;
          nt_v = nt_v + FTQ_PTR_W'(1);
          nc_v = nc_v + FTQ_CNT_W'(1);
          ftq_prod_pc_q <= ftq_prod_nxt_pc_c;
        end
        if (nc_v == {FTQ_CNT_W{1'b0}}) begin
          np_v = nh_v;
        end else if ((ftq_pop_en_c && (np_v == ftq_head_q)) ||
                     !ftq_valid_q[np_v]) begin
          np_v = nh_v;
        end else if (fe_ftq_pf_v_c && (fe_ftq_pf_hit_c || (fe_ftq_pf_want_c && ic_cpu_req_ready))) begin
          logic [FTQ_PTR_W-1:0] cand_p_v;
          cand_p_v = np_v + FTQ_PTR_W'(1);
          np_v     = (cand_p_v == nt_v) ? nh_v : cand_p_v;
        end
        ftq_head_q   <= nh_v;
        ftq_tail_q   <= nt_v;
        ftq_pf_ptr_q <= np_v;
        ftq_cnt_q    <= nc_v;
      end

      // Loop Buffer control FSM
      if (fe_lb_inv_c) begin
        lb_state_q         <= LB_IDLE;
        lb_valid_q         <= 1'b0;
        lb_rd_start_lane_q <= {FE_PREFUS_IDX_W{1'b0}};
        lb_ibr_valid_q     <= 2'b00;
        lb_ibr_resolved_q  <= 2'b00;
      end else if (fe_any_redir_c) begin
        lb_rd_start_lane_q <= {FE_PREFUS_IDX_W{1'b0}};
        if (lb_state_q == LB_CAPTURE) begin
          lb_state_q        <= LB_IDLE;
          lb_valid_q        <= 1'b0;
          lb_ibr_valid_q    <= 2'b00;
          lb_ibr_resolved_q <= 2'b00;
        end else if (lb_state_q == LB_REPLAY) begin
          lb_state_q <= LB_LOCKED;
        end
      end else begin
        case (lb_state_q)
          LB_IDLE: begin
            if (fe_lb_start_cap_c) begin
              lb_state_q         <= LB_CAPTURE;
              lb_valid_q         <= 1'b0;
              lb_head_pc_q       <= fe_lb_start_head_c;
              lb_tail_pc_q       <= fe_lb_start_tail_c;
              lb_tail_len_q      <= fe_lb_start_tlen_c;
              lb_wr_row_q        <= {LB_ROW_W{1'b0}};
              lb_rd_start_lane_q <= {FE_PREFUS_IDX_W{1'b0}};
              lb_ibr_valid_q     <= 2'b00;
              lb_ibr_resolved_q  <= 2'b00;
              lb_sec_tag_q       <= fe_sec_dom_tag_c;
            end
          end
          LB_CAPTURE: begin
            if (fe_pkt_push_fire_c) begin
              if (fe_lb_cap_bad_c) begin
                lb_state_q        <= LB_IDLE;
                lb_valid_q        <= 1'b0;
                lb_ibr_valid_q    <= 2'b00;
                lb_ibr_resolved_q <= 2'b00;
              end else begin
                // Track & resolve up to 2 internal forward branch targets inside the captured loop
                if (fe_policy_eff_c[10]) begin
                  logic [1:0]                 iv_v, ir_v;
                  logic [CORE_XLEN-1:0]       it_v [0:1];
                  logic [LB_ROW_W-1:0]        irow_v [0:1];
                  logic [FE_PREFUS_IDX_W-1:0] iln_v [0:1];
                  logic                       add0_v, add1_v, dup_v;
                  iv_v = lb_ibr_valid_q;
                  ir_v = lb_ibr_resolved_q;
                  for (int m = 0; m < 2; m++) begin
                    it_v[m]   = lb_ibr_tgt_pc_q[m];
                    irow_v[m] = lb_ibr_tgt_row_q[m];
                    iln_v[m]  = lb_ibr_tgt_lane_q[m];
                  end
                  // First resolve any previously recorded targets against lanes of this row
                  for (int m = 0; m < 2; m++) begin
                    if (iv_v[m] && !ir_v[m]) begin
                      for (int unsigned l = 0; l < FE_PREFUS_W; l++) begin
                        if ((l < int'(fe_consumed_raw_cnt_c)) && (fe_pkt_pc_c[l] == it_v[m])) begin
                          ir_v[m]   = 1'b1;
                          irow_v[m] = lb_wr_row_q;
                          iln_v[m]  = FE_PREFUS_IDX_W'(l);
                        end
                      end
                    end
                  end
                  // Register non-taken internal forward branch slot 0 (if target inside (head, tail])
                  add0_v = fe_lb_cap_has_br_c && !fe_lb_cap_br_taken_c && !fe_lb_cap_br_bwd_c &&
                           (fe_lb_cap_br_tgt_c > lb_head_pc_q) && (fe_lb_cap_br_tgt_c <= lb_tail_pc_q);
                  if (add0_v) begin
                    dup_v = (iv_v[0] && (it_v[0] == fe_lb_cap_br_tgt_c)) ||
                            (iv_v[1] && (it_v[1] == fe_lb_cap_br_tgt_c));
                    if (!dup_v) begin
                      if (!iv_v[0]) begin
                        iv_v[0] = 1'b1; ir_v[0] = 1'b0; it_v[0] = fe_lb_cap_br_tgt_c;
                        for (int unsigned l = 0; l < FE_PREFUS_W; l++) begin
                          if ((l < int'(fe_consumed_raw_cnt_c)) && (l > int'(fe_lb_cap_br_lane_c)) &&
                              (fe_pkt_pc_c[l] == fe_lb_cap_br_tgt_c)) begin
                            ir_v[0] = 1'b1; irow_v[0] = lb_wr_row_q; iln_v[0] = FE_PREFUS_IDX_W'(l);
                          end
                        end
                      end else if (!iv_v[1]) begin
                        iv_v[1] = 1'b1; ir_v[1] = 1'b0; it_v[1] = fe_lb_cap_br_tgt_c;
                        for (int unsigned l = 0; l < FE_PREFUS_W; l++) begin
                          if ((l < int'(fe_consumed_raw_cnt_c)) && (l > int'(fe_lb_cap_br_lane_c)) &&
                              (fe_pkt_pc_c[l] == fe_lb_cap_br_tgt_c)) begin
                            ir_v[1] = 1'b1; irow_v[1] = lb_wr_row_q; iln_v[1] = FE_PREFUS_IDX_W'(l);
                          end
                        end
                      end
                    end
                  end
                  // Register non-taken internal forward branch slot 1 (if target inside (head, tail])
                  add1_v = fe_lb_cap_has_br1_c && !fe_lb_cap_br1_taken_c && !fe_lb_cap_br1_bwd_c &&
                           (fe_lb_cap_br1_tgt_c > lb_head_pc_q) && (fe_lb_cap_br1_tgt_c <= lb_tail_pc_q);
                  if (add1_v) begin
                    dup_v = (iv_v[0] && (it_v[0] == fe_lb_cap_br1_tgt_c)) ||
                            (iv_v[1] && (it_v[1] == fe_lb_cap_br1_tgt_c));
                    if (!dup_v) begin
                      if (!iv_v[0]) begin
                        iv_v[0] = 1'b1; ir_v[0] = 1'b0; it_v[0] = fe_lb_cap_br1_tgt_c;
                        for (int unsigned l = 0; l < FE_PREFUS_W; l++) begin
                          if ((l < int'(fe_consumed_raw_cnt_c)) && (l > int'(fe_lb_cap_br1_lane_c)) &&
                              (fe_pkt_pc_c[l] == fe_lb_cap_br1_tgt_c)) begin
                            ir_v[0] = 1'b1; irow_v[0] = lb_wr_row_q; iln_v[0] = FE_PREFUS_IDX_W'(l);
                          end
                        end
                      end else if (!iv_v[1]) begin
                        iv_v[1] = 1'b1; ir_v[1] = 1'b0; it_v[1] = fe_lb_cap_br1_tgt_c;
                        for (int unsigned l = 0; l < FE_PREFUS_W; l++) begin
                          if ((l < int'(fe_consumed_raw_cnt_c)) && (l > int'(fe_lb_cap_br1_lane_c)) &&
                              (fe_pkt_pc_c[l] == fe_lb_cap_br1_tgt_c)) begin
                            ir_v[1] = 1'b1; irow_v[1] = lb_wr_row_q; iln_v[1] = FE_PREFUS_IDX_W'(l);
                          end
                        end
                      end
                    end
                  end
                  lb_ibr_valid_q    <= iv_v;
                  lb_ibr_resolved_q <= ir_v;
                  for (int m = 0; m < 2; m++) begin
                    lb_ibr_tgt_pc_q[m]   <= it_v[m];
                    lb_ibr_tgt_row_q[m]  <= irow_v[m];
                    lb_ibr_tgt_lane_q[m] <= iln_v[m];
                  end
                end
                if (fe_lb_cap_hit_tail_c) begin
                  lb_last_row_q      <= lb_wr_row_q;
                  lb_valid_q         <= 1'b1;
                  lb_rd_row_q        <= {LB_ROW_W{1'b0}};
                  lb_rd_start_lane_q <= {FE_PREFUS_IDX_W{1'b0}};
                  lb_state_q         <= LB_REPLAY;
                end else begin
                  lb_wr_row_q <= lb_wr_row_q + LB_ROW_W'(1);
                end
              end
            end
          end
          LB_LOCKED: begin
            if (fe_lb_enter_replay_c) begin
              lb_rd_row_q        <= {LB_ROW_W{1'b0}};
              lb_rd_start_lane_q <= {FE_PREFUS_IDX_W{1'b0}};
              lb_state_q         <= LB_REPLAY;
            end else if (fe_lb_relock_cap_c) begin
              // Allow capturing a different hot loop if a different backward branch fires
              lb_state_q         <= LB_CAPTURE;
              lb_valid_q         <= 1'b0;
              lb_head_pc_q       <= fe_lb_start_head_c;
              lb_tail_pc_q       <= fe_lb_start_tail_c;
              lb_tail_len_q      <= fe_lb_start_tlen_c;
              lb_wr_row_q        <= {LB_ROW_W{1'b0}};
              lb_rd_start_lane_q <= {FE_PREFUS_IDX_W{1'b0}};
              lb_ibr_valid_q     <= 2'b00;
              lb_ibr_resolved_q  <= 2'b00;
              lb_sec_tag_q       <= fe_sec_dom_tag_c;
            end
          end
          LB_REPLAY: begin
            if (!fe_lb_replay_active_c) begin
              lb_state_q         <= LB_LOCKED;
              lb_rd_start_lane_q <= {FE_PREFUS_IDX_W{1'b0}};
            end else if (fe_pkt_push_fire_c) begin
              if (fe_lb_exit_c || (fe_consumed_raw_cnt_c < fe_pkt_push_count_c)) begin
                lb_state_q         <= LB_LOCKED;
                lb_rd_start_lane_q <= {FE_PREFUS_IDX_W{1'b0}};
              end else begin
                lb_rd_row_q        <= fe_lb_nxt_row_c;
                lb_rd_start_lane_q <= fe_lb_nxt_start_lane_c;
              end
            end
          end
          default: lb_state_q <= LB_IDLE;
        endcase
      end
    end
  end



  /* verilator lint_on PINCONNECTEMPTY */
  /* verilator lint_on UNUSEDPARAM */
endmodule : mosaic_core_fe_fetch_ftq

`default_nettype wire
