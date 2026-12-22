// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_core_chimera_legacy_fe -- Retired Gen-1 Chimera VM Frontend + L2-UOC (LEGACY_PVM_FE_EN=1)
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

module mosaic_core_chimera_legacy_fe
  import mosaic_core_internal_pkg::*;
#(
    parameter bit                    USE_ICS55_HARD_SRAM = 1'b0,
    parameter bit                    OMNI_EN = 1'b0,
    parameter bit                    CHIMERA_NANO_EN = 1'b0,
    parameter bit                    WARM_ONLY_EN = 1'b0,
    parameter bit                    COLD_SHADOW_BANK_EN = 1'b0,
    parameter bit                    L2_UOC_EN = 1'b0,
    parameter int unsigned           FE_PREFUS_CNT_W = 1,
    parameter bit                    CORE_PIPE_RENAME = 1'b0,
    parameter bit                    CORE_WCB_ACT_EN = 1'b0,
    parameter int unsigned           FE_PFIFO_N = 1,
    parameter int unsigned           FE_PFIFO_PTR_W = 1,
    parameter int unsigned           FE_PFIFO_CNT_W = 1,
    parameter int unsigned           CORE_BOT_N = 1,
    parameter int unsigned           CORE_BOT_W = 1,
    parameter int unsigned           CORE_BOT_CNT_W = 1
) (
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                              arb_sys_redirect,
    input  logic [BOT_ENQ_CNT_W-1:0]          bot_alloc_n_c,
    input  logic [CORE_BOT_CNT_W-1:0]         bot_cnt_q,
    input  logic [CORE_BOT_W-1:0]             bot_head_q,
    input  logic [CORE_BOT_N-1:0]             bot_is_branch_q,
    input  logic [CORE_BOT_N-1:0]             bot_misp_q,
    input  logic [CORE_BOT_N-1:0]             bot_pred_taken_q,
    input  logic [CORE_BOT_N-1:0]             bot_recovered_q,
    input  logic [CORE_BOT_N-1:0]             bot_res_valid_q,
    input  logic [CORE_BOT_W-1:0]             bot_tail_q,
    input  logic                              br_rec_fire_c,
    input  logic [CORE_IDX_W-1:0]             br_rec_idx_c,
    input  logic [CORE_OCC_W-1:0]             br_rec_keep_cnt_c,
    input  logic [CORE_XLEN-1:0]              br_rec_tgt_c,
    input  logic [CORE_ROB_N-1:0]             br_rec_younger_mask_c,
    input  logic [CORE_RGEN_W-1:0]            c_redir_gen [0:CORE_CLUSTERS-1],
    input  logic [CORE_IDX_W-1:0]             c_redir_idx [0:CORE_CLUSTERS-1],
    input  logic                              c_redir_taken [0:CORE_CLUSTERS-1],
    input  logic                              c_redir_valid [0:CORE_CLUSTERS-1],
    input  logic                              cache_en_i,
    input  logic                              cache_fence_busy,
    input  logic [63:0]                       chimera_cfg_data_i,
    input  logic [9:0]                        chimera_cfg_idx_i,
    input  logic [2:0]                        chimera_cfg_op_i,
    input  logic [2:0]                        chimera_cfg_subword_i,
    input  logic                              chimera_cfg_valid_i,
    input  logic [CORE_DECODE_W*32-1:0]       chimera_inj_bits_i,
    input  logic [CORE_GRP_CNT_W-1:0]         chimera_inj_count_i,
    input  logic [CORE_DECODE_W*$bits(mosaic_pkg::decode_ctl_t)-1:0] chimera_inj_ctl_i,
    input  logic                              chimera_inj_en_i,
    input  logic [CORE_DECODE_W*3-1:0]        chimera_inj_len_i,
    input  logic [CORE_DECODE_W*CORE_XLEN-1:0] chimera_inj_pc_i,
    input  logic                              chimera_inj_valid_i,
    input  logic [63:0]                       chimera_xcmd_arg_i,
    input  logic [2:0]                        chimera_xcmd_op_i,
    input  logic                              chimera_xcmd_valid_i,
    input  logic                              clk,
    input  logic [63:0]                       coh_wr_addr_q,
    input  logic                              coh_wr_all_q,
    input  logic [3:0]                        coh_wr_bytes_q,
    input  logic                              coh_wr_pre_retire_q,
    input  logic                              coh_wr_valid_q,
    input  logic [63:0]                       csr_hgatp,
    input  logic [63:0]                       csr_hgatp_prev_q,
    input  logic [1:0]                        csr_mchimera_cfg_lock,
    input  logic [21:0]                       csr_mhook_ctrl,
    input  logic [63:0]                       csr_mhook_mask_match,
    input  logic [63:0]                       csr_mhook_target_pc,
    input  logic                              csr_mhook_we_pulse,
    input  logic [63:0]                       csr_ml2uoc_base,
    input  logic [1:0]                        csr_ml2uoc_cfg,
    input  logic [63:0]                       csr_ml2uoc_mask,
    input  logic                              csr_pmp_or_sec_we_c,
    input  logic [1:0]                        csr_priv,
    input  logic [63:0]                       csr_satp,
    input  logic [63:0]                       csr_scfg_chimera,
    input  logic [63:0]                       csr_slinmem_base,
    input  logic [63:0]                       csr_slinmem_limit,
    input  logic [63:0]                       csr_ssys_intercept,
    input  logic                              csr_v,
    input  logic [63:0]                       csr_v31_cfg,
    input  logic [63:0]                       csr_v31_cmd_data,
    input  logic                              csr_v31_cmd_valid,
    input  logic [63:0]                       csr_v31_data0,
    input  logic                              csr_v_prev_q,
    input  logic                              csr_v_xl,
    input  logic [63:0]                       csr_vsatp,
    input  logic [63:0]                       csr_vsatp_prev_q,
    input  logic                              csr_we,
    input  logic                              cvm_ext_rat_en_c,
    input  logic [1:0]                        cvm_omni_ext_ovl_prev_q,
    input  logic [1:0]                        cvm_scfg_ext_ovl_prev_q,
    input  logic [31:0]                       dbuf_bits [0:CORE_ALLOC_N-1],
    input  mosaic_pkg::decode_ctl_t           dbuf_ctl [0:CORE_ALLOC_N-1],
    input  logic                              dbuf_hold,
    input  logic [CORE_DBUF_CNT_W-1:0]        dbuf_occupancy,
    input  logic                              dbuf_purge,
    input  logic                              dbuf_room,
    input  mosaic_uop_pkg::mem_req_t          dc_cpu_req,
    input  logic                              dc_cpu_req_ready,
    input  logic                              dc_cpu_req_valid,
    input  logic                              dc_inv_busy_w,
    input  logic                              dcache_flush,
    input  logic                              dcache_flush_complete_c,
    input  logic                              dcache_flush_done,
    input  logic                              dcache_inv_amo_c,
    input  logic                              desc_is_store [0:CORE_RET_N-1],
    input  logic [CORE_IDX_W-1:0]             desc_wr_index [0:CORE_ALLOC_N-1],
    input  logic                              desc_wr_valid [0:CORE_ALLOC_N-1],
    input  logic [CORE_UOP_ID_W-1:0]          disp_mem2_id,
    input  logic [CORE_XLEN-1:0]              disp_mem2_imm_raw,
    input  logic                              disp_mem2_ready,
    input  logic                              disp_mem2_valid,
    input  logic [CORE_UOP_ID_W-1:0]          disp_mem3_id,
    input  logic [CORE_XLEN-1:0]              disp_mem3_imm_raw,
    input  logic                              disp_mem3_ready,
    input  logic                              disp_mem3_valid,
    input  logic [CORE_UOP_ID_W-1:0]          disp_mem_id,
    input  logic [CORE_XLEN-1:0]              disp_mem_imm_raw,
    input  logic                              disp_mem_ready,
    input  logic                              disp_mem_valid,
    input  logic [6:0]                        dmem_ep_inflight_q,
    input  logic [15:0]                       entropy_seed_i,
    input  logic                              ep_busy,
    input  logic                              ext_admit_hold_i,
    input  logic [63:0]                       ext_write_addr,
    input  logic                              ext_write_valid,
    input  logic                              fe_bpu_en_i,
    input  logic [FE_PFIFO_CNT_W-1:0]         fe_pf_cnt_q,
    input  logic [FE_PF_ENQ_CNT_W-1:0]        fe_pf_enq_n_c,
    input  logic [FE_PFIFO_PTR_W-1:0]         fe_pf_head_q,
    input  logic [FE_PFIFO_PTR_W-1:0]         fe_pf_tail_q,
    input  logic                              fe_pred_bpu_valid_w,
    input  logic                              fe_pred_btb_hit_w,
    input  logic                              fe_pred_taken_w,
    input  logic [CORE_XLEN-1:0]              fe_pred_target_w,
    input  logic [CORE_BOT_W-1:0]             fe_rob_bot_idx_q [0:CORE_ROB_N-1],
    input  logic [CORE_ROB_N-1:0]             fe_rob_is_ctrl_q,
    input  logic [CORE_XLEN-1:0]              fe_sras_mem_q [0:15],
    input  logic [4:0]                        fe_sras_sp_q,
    input  logic [CORE_XLEN-1:0]              fetch_pc_q,
    input  logic                              fetch_redir_valid,
    input  logic                              fetch_xlate_active_c,
    input  logic [31:0]                       fp_int_borrow_ctr_q,
    input  logic                              ic_cpu_req_ready,
    input  mosaic_uop_pkg::mem_rsp_t          ic_cpu_rsp,
    input  logic                              ic_cpu_rsp_valid,
    input  logic                              ic_inv_busy_w,
    input  logic                              ic_mem_req_cpu_w,
    input  logic                              ic_mem_req_valid_w,
    input  mosaic_uop_pkg::mem_req_t          ic_mem_req_w,
    input  logic                              icache_flush,
    input  logic                              icache_flush_done,
    input  logic                              imem_req_ready,
    input  mosaic_pkg::decode_ctl_t           iq_in_ctl [0:CORE_DECODE_W-1],
    input  logic [2:0]                        iq_in_len [0:CORE_DECODE_W-1],
    input  logic [CORE_XLEN-1:0]              iq_in_pc [0:CORE_DECODE_W-1],
    input  logic [CORE_POP_CNT_W-1:0]         iq_pop_count,
    input  logic [CORE_GRP_CNT_W-1:0]         iq_push_count,
    input  logic                              iq_push_ready_raw,
    input  logic                              iq_push_valid,
    input  logic [3:0]                        itlb_xl_cause,
    input  logic                              itlb_xl_fault,
    input  logic                              itlb_xl_guest,
    input  logic [63:0]                       itlb_xl_pa,
    input  logic [1:0]                        itlb_xl_pbmt,
    input  logic                              itlb_xl_req_ready,
    input  logic                              itlb_xl_rsp_ready,
    input  logic                              itlb_xl_rsp_valid,
    input  logic                              l2uoc_mem_req_ready_i,
    input  logic                              l2uoc_mem_rsp_err_i,
    input  logic [511:0]                      l2uoc_mem_rsp_rdata_i,
    input  logic                              l2uoc_mem_rsp_valid_i,
    input  logic                              loc_snoop_all_i,
    input  logic                              pg16k_pmp_eff_c,
    input  logic                              pmp_gnt_cvm_c,
    input  logic                              pmp_shared_allow_w,
    input  logic                              pmp_shared_base_uni_w,
    input  logic                              pmp_smepmp_active_c,
    input  logic [CORE_XLEN-1:0]              pmp_store_addr0_c,
    input  logic                              pmp_table_active_c,
    input  logic                              ptw_st_draining_c,
    input  logic                              r1_fire_c,
    input  logic                              r1_valid_q [0:CORE_ALLOC_N-1],
    input  logic                              recovering,
    input  logic [CORE_XLEN-1:0]              redirect_pc,
    input  logic                              redirect_valid,
    input  logic                              rob_flush_pulse,
    input  logic [CORE_IDX_W-1:0]             rob_head_index [0:CORE_RET_N-1],
    input  logic                              rob_head_replay_c,
    input  logic                              rob_head_valid [0:CORE_RET_N-1],
    input  logic                              rob_retire_ack [0:CORE_RET_N-1],
    input  logic [CORE_RGEN_W-1:0]            rob_slot_gen_q [0:CORE_ROB_N-1],
    input  logic                              rst,
    input  logic                              sq_drain_valid,
    input  logic                              sq_inflight,
    input  logic                              sq_pay0_ready,
    input  logic [CORE_SIZE_W-1:0]            sq_pay0_size,
    input  logic [CORE_XLEN-1:0]              sq_pay1_addr,
    input  logic [CORE_SQ_CNT_W-1:0]          st_fifo_cnt_q,
    input  logic                              st_lane0_blocks_c,
    input  logic                              st_push0_c,
    input  logic                              st_push1_c,
    input  logic                              store0_pmp_deny_c,
    input  logic                              store0_xl_fault_c,
    input  logic                              sys_exc,
    input  logic                              sys_fence_i_q,
    input  logic                              sys_wb_valid,
    input  logic                              tlb_hfence_gvma_valid,
    input  logic                              tlb_hfence_vvma_valid,
    input  logic                              tlb_satp_write,
    input  logic                              tlb_sfence_valid,
    input  logic                              trap_decision,
    input  logic                              uexit_hw_en_c,
    input  logic                              wcb_busy_c,
    input  logic                              wfi_halt,
    input  logic                              xlate_active_c,
    input  logic                              ztso_en_c,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic                              chimera_cfg_ready_o,
    output logic                              chimera_cfg_reject_o,
    output logic [31:0]                       chimera_pack_hash_o,
    output logic [2:0]                        chimera_pack_state_o,
    output logic [7:0]                        chimera_xcmd_fault_code_o,
    output logic                              chimera_xcmd_ok_o,
    output logic                              chimera_xcmd_ready_o,
    output logic                              chimera_xcmd_reject_o,
    output logic                              cvm_active_c,
    output logic                              cvm_active_lm_guard_w,
    output logic [31:0]                       cvm_active_omni_cfg_w,
    output logic [CORE_XLEN-1:0]              cvm_bot_bpu_pc_w [0:CORE_BOT_N-1],
    output logic [CORE_BOT_N-1:0]             cvm_bot_is_cvm_w,
    output logic [7:0]                        cvm_dbuf_fp80_meta_w [0:CORE_ALLOC_N-1],
    output logic [CORE_ALLOC_N-1:0]           cvm_dbuf_from_bridge_w,
    output logic [CORE_ALLOC_N-1:0]           cvm_dbuf_is_call_native_w,
    output logic [CORE_ALLOC_N-1:0]           cvm_dbuf_is_linmem_w,
    output logic [CORE_ALLOC_N-1:0]           cvm_dbuf_is_uexit_w,
    output logic [3:0]                        cvm_dbuf_reg_ext_w [0:CORE_ALLOC_N-1],
    output logic [31:0]                       cvm_dbuf_uexit_raw_w [0:CORE_ALLOC_N-1],
    output logic [7:0]                        cvm_dbuf_uexit_reason_w [0:CORE_ALLOC_N-1],
    output logic [1:0]                        cvm_dbuf_uv_up_w [0:CORE_ALLOC_N-1],
    output logic [CORE_ALLOC_N-1:0]           cvm_dbuf_ztso_w,
    output logic                              cvm_dc_flush_req_w,
    output logic [63:0]                       cvm_dc_inv_addr_w,
    output logic                              cvm_dc_inv_valid_w,
    output logic                              cvm_drain_for_hold_c,
    output logic                              cvm_enter_pulse_w,
    output logic                              cvm_exit_pulse_w,
    output logic                              cvm_feed_starve_pulse_c,
    output logic                              cvm_fus_no_mem_w,
    output logic                              cvm_ic_flush_req_w,
    output logic [63:0]                       cvm_ic_inv_addr_w,
    output logic                              cvm_ic_inv_valid_w,
    output logic [63:0]                       cvm_ic_req_addr_c,
    output logic [1:0]                        cvm_ic_req_pbmt_c,
    output logic                              cvm_ic_req_valid_c,
    output logic                              cvm_im_dclean_hold_w,
    output logic                              cvm_inflight_busy_c,
    output logic [1:0]                        cvm_inj_bpu_pc21_w,
    output logic                              cvm_inj_has_uexit_w,
    output logic [CORE_DECODE_W-1:0]          cvm_inj_is_call_w,
    output logic [CORE_DECODE_W-1:0]          cvm_inj_is_ret_w,
    output logic [CORE_DECODE_W-1:0]          cvm_inj_pred_taken_w,
    output logic [CORE_DECODE_W*CORE_XLEN-1:0] cvm_inj_pred_target_w,
    output logic [7:0]                        cvm_iq_out_fp80_meta_w [0:CORE_ALLOC_N-1],
    output logic [CORE_ALLOC_N-1:0]           cvm_iq_out_is_call_native_w,
    output logic [3:0]                        cvm_iq_out_reg_ext_w [0:CORE_ALLOC_N-1],
    output logic [1:0]                        cvm_iq_out_uv_up_w [0:CORE_ALLOC_N-1],
    output logic                              cvm_itlb_cancel_c,
    output logic [63:0]                       cvm_itlb_req_va_c,
    output logic                              cvm_itlb_req_valid_c,
    output logic [31:0]                       cvm_l2uoc_mac_err_ctr_w,
    output logic [63:0]                       cvm_pmp_addr_c,
    output logic [3:0]                        cvm_pmp_bytes_c,
    output logic                              cvm_pmp_need_c,
    output logic                              cvm_pred_q_is_jmp_w,
    output logic [CORE_XLEN-1:0]              cvm_pred_q_pc_w,
    output logic [CORE_XLEN-1:0]              cvm_pred_q_s2_pc_w,
    output logic                              cvm_pred_q_s2_valid_w,
    output logic                              cvm_pred_q_valid_w,
    output logic                              cvm_smc_busy_w,
    output logic                              cvm_smc_drain_wcb_w,
    output logic                              cvm_smc_pre_ret_hold_w,
    output logic                              cvm_smc_replay_pend_w,
    output logic                              cvm_smc_replay_redir_w,
    output logic                              cvm_spec_br_taken_w,
    output logic                              cvm_spec_br_valid_w,
    output logic [CORE_XLEN-1:0]              cvm_sras_link_w,
    output logic                              cvm_sras_pop_w,
    output logic                              cvm_sras_push_w,
    output logic                              cvm_st0_smc_hit_w,
    output logic [CORE_XLEN-1:0]              disp_mem2_imm,
    output logic [CORE_XLEN-1:0]              disp_mem3_imm,
    output logic [CORE_XLEN-1:0]              disp_mem_imm,
    output logic [CORE_DECODE_W*32-1:0]       eff_chimera_inj_bits_c,
    output logic [CORE_GRP_CNT_W-1:0]         eff_chimera_inj_count_c,
    output logic [CORE_DECODE_W*$bits(mosaic_pkg::decode_ctl_t)-1:0] eff_chimera_inj_ctl_c,
    output logic                              eff_chimera_inj_en_c,
    output logic [CORE_DECODE_W*3-1:0]        eff_chimera_inj_len_c,
    output logic [CORE_DECODE_W*CORE_XLEN-1:0] eff_chimera_inj_pc_c,
    output logic                              eff_chimera_inj_valid_c,
    output logic [63:0]                       l2uoc_mem_req_addr_o,
    output logic [3:0]                        l2uoc_mem_req_src_id_o,
    output logic                              l2uoc_mem_req_valid_o,
    output logic [511:0]                      l2uoc_mem_req_wdata_o,
    output logic                              l2uoc_mem_req_we_o,
    output logic                              l2uoc_mem_rsp_ready_o,
    output logic [31:0]                       o_cvm_beat_ctr_o,
    output logic [CORE_ROB_N-1:0]             rob_cvm_gfirst_w,
    output logic [CORE_ROB_N-1:0]             rob_cvm_glast_w,
    output logic [CORE_ROB_N-1:0]             rob_cvm_mid_macro_w,
    output logic                              rob_head0_cvm_no_irq_w,
    output logic [7:0]                        rob_head0_cvm_pc_adj_w,
    output logic                              v31_br_rec_is_tb_w,
    output logic [CORE_XLEN-1:0]              v31_br_rec_ta_pc_w,
    output logic [63:0]                       v31_csr_smt_t1_res_w,
    output logic [63:0]                       v31_csr_stat_w,
    output logic [63:0]                       v31_ft_fault_htinst_w,
    output logic [63:0]                       v31_ft_fault_htval_w,
    output logic [63:0]                       v31_ft_fault_pc_w,
    output logic                              v31_ft_fault_tval_v_w,
    output logic [63:0]                       v31_ft_fault_tval_w,
    output logic                              v31_s0_hk_hold_native_c,
    output logic [CORE_XLEN-1:0]              v31_s0_hk_next_pc_c,
    output logic                              v31_s0_hk_pc_set_c,
    output logic [FE_PREFUS_CNT_W-1:0]        v31_s0_hk_trim_cnt_c,
    output logic                              v31_s0_hk_trim_valid_c,
    output logic                              v31_s0_hook_en_w,
    output logic [31:0]                       v31_smt_coissue_bits_c [0:CORE_DECODE_W-1],
    output logic [CORE_GRP_CNT_W-1:0]         v31_smt_coissue_cnt_c,
    output mosaic_pkg::decode_ctl_t           v31_smt_coissue_ctl_c [0:CORE_DECODE_W-1],
    output logic [2:0]                        v31_smt_coissue_len_c [0:CORE_DECODE_W-1],
    output logic [CORE_XLEN-1:0]              v31_smt_coissue_pc_c [0:CORE_DECODE_W-1],
    output logic                              v31_smt_coissue_valid_c,
    output logic                              v31_smt_head0_is_tb_w,
    output logic                              v31_smt_hold_native_c,
    output logic                              v31_smt_ic_pend_c,
    output logic [63:0]                       v31_smt_ic_req_addr_c,
    output logic                              v31_smt_ic_req_valid_c,
    output logic                              v31_smt_itlb_owner_w,
    output logic [CORE_XLEN-1:0]              v31_ta_arch_pc_w,
    output logic                              v31_unckpt_redir_tb_w
);
  /* verilator lint_off UNUSEDPARAM */
  /* verilator lint_off PINCONNECTEMPTY */



      assign v31_csr_stat_w          = 64'd0;
      assign v31_csr_smt_t1_res_w    = {32'd0, fp_int_borrow_ctr_q};
      assign v31_s0_hook_en_w        = 1'b0;
      assign v31_s0_hk_trim_valid_c  = 1'b0;
      assign v31_s0_hk_trim_cnt_c    = {FE_PREFUS_CNT_W{1'b0}};
      assign v31_s0_hk_hold_native_c = 1'b0;
      assign v31_s0_hk_pc_set_c      = 1'b0;
      assign v31_s0_hk_next_pc_c     = {CORE_XLEN{1'b0}};
      assign v31_ft_fault_tval_v_w   = 1'b0;
      assign v31_ft_fault_pc_w       = 64'd0;
      assign v31_ft_fault_tval_w     = 64'd0;
      assign v31_ft_fault_htval_w    = 64'd0;
      assign v31_ft_fault_htinst_w   = 64'd0;
      assign v31_smt_itlb_owner_w    = 1'b0;
      assign v31_smt_head0_is_tb_w   = 1'b0;
      assign v31_br_rec_is_tb_w      = 1'b0;
      assign v31_br_rec_ta_pc_w      = {CORE_XLEN{1'b0}};
      assign v31_unckpt_redir_tb_w   = 1'b0;
      assign v31_ta_arch_pc_w        = {CORE_XLEN{1'b0}};
      assign v31_smt_ic_req_valid_c  = 1'b0;
      assign v31_smt_ic_req_addr_c   = 64'd0;
      assign v31_smt_ic_pend_c       = 1'b0;
      assign v31_smt_hold_native_c   = 1'b0;
      assign v31_smt_coissue_valid_c = 1'b0;
      assign v31_smt_coissue_cnt_c   = {CORE_GRP_CNT_W{1'b0}};
      for (genvar sj = 0; sj < CORE_DECODE_W; sj++) begin : g_leg_no_smt_co
        assign v31_smt_coissue_pc_c[sj]   = {CORE_XLEN{1'b0}};
        assign v31_smt_coissue_ctl_c[sj]  = '0;
        assign v31_smt_coissue_len_c[sj]  = 3'd4;
        assign v31_smt_coissue_bits_c[sj] = 32'd0;
      end
      /* verilator lint_off UNUSEDPARAM */
      /* verilator lint_off UNUSEDSIGNAL */
      logic _unused_leg_v31_cfg;
      assign _unused_leg_v31_cfg = L2_UOC_EN ^ (^csr_mhook_mask_match) ^ (^csr_mhook_ctrl) ^
                                   csr_mhook_we_pulse ^ (^csr_mhook_target_pc) ^ (^csr_v31_cfg) ^
                                   (^csr_v31_data0) ^ csr_v31_cmd_valid ^ (^csr_v31_cmd_data);
      /* verilator lint_on UNUSEDSIGNAL */
      /* verilator lint_on UNUSEDPARAM */
      localparam logic [2:0] CVM_IDLE      = 3'd0;
      localparam logic [2:0] CVM_ITLB_REQ  = 3'd1;
      localparam logic [2:0] CVM_ITLB_WAIT = 3'd2;
      localparam logic [2:0] CVM_IC_REQ    = 3'd3;
      localparam logic [2:0] CVM_IC_RSP    = 3'd4;
      localparam logic [2:0] CVM_PMP_CHK   = 3'd5;

      logic [2:0]  cvm_st_q;
      logic        cvm_active_prev_q;
      logic        cvm_fault_sent_q;
      logic        cvm_pmp_page_uni_q;
      logic [43:0] cvm_pmp_uni_ppn_q;
      logic        cvm_win_pmp_uni_c;
      logic [63:0] cvm_va_q;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [63:0] cvm_pa_q;
      /* verilator lint_on UNUSEDSIGNAL */
      logic [1:0]  cvm_pbmt_q;
      logic        cvm_pma_exec_ok_c;
      logic        cvm_pmp_deny_rsp_c;
      logic        cvm_ic_abort_rsp_c;

      logic [7:0]  cvm_mode_key_c;
      logic        cvm_enter_pulse_c;
      logic        cvm_redir_valid_c;
      logic [63:0] cvm_redir_pc_c;
      logic        cvm_l1i_req_valid_w;
      logic        cvm_l1i_req_ready_c;
      logic [63:0] cvm_l1i_req_va_w;
      logic        cvm_rsp_valid_c;
      logic [63:0] cvm_rsp_data_c;
      logic [43:0] cvm_rsp_ppn_c;
      logic        cvm_rsp_fault_c;
      logic        cvm_rsp_x_ok_c;
      logic [4:0]  cvm_rsp_cause_c;
      logic [63:0] cvm_rsp_vaddr_c;

      logic        cvm_win_valid_w;
      logic [127:0] cvm_win_bytes_w;
      logic [4:0]  cvm_win_valid_bytes_w;
      logic [63:0] cvm_win_pc_w;
      logic [43:0] cvm_win_phys_page_w;
      logic [43:0] cvm_win_phys_page_hi_w;
      logic        cvm_win_phys_page_hi_valid_w;
      logic        cvm_win_exec_perm_ok_w;
      logic        cvm_win_fault_w;
      logic [4:0]  cvm_win_fault_cause_w;
      logic [63:0] cvm_win_fault_vaddr_w;
      logic [31:0] cvm_beat_ctr_w;

      localparam int unsigned CVM_EMIT_W      = (CORE_DECODE_W > 4) ? 4 : CORE_DECODE_W;
      localparam int unsigned CVM_COLD_EMIT_W = (CVM_EMIT_W < 2) ? CVM_EMIT_W : 2;
      localparam int unsigned CVM_CNT_W       = $clog2(CVM_EMIT_W + 1);
      localparam bit          CVM_WIDE_ADAPT  = (CORE_DECODE_W > CVM_EMIT_W);
      logic        cvm_fe_cfg_ready_w, cvm_fe_cfg_reject_w;
      logic        cvm_fe_xcmd_ready_w, cvm_fe_xcmd_ok_w, cvm_fe_xcmd_reject_w;
      logic [7:0]  cvm_fe_xcmd_fault_code_w;
      logic [31:0] cvm_fe_pack_hash_w;
      logic        cvm_cfg_fire_c, cvm_xcmd_fire_c;
      logic        cvm_fq_nonempty_c, cvm_fq_enq_ready_c;
      logic        cvm_adapt_valid_c;
      logic [CVM_CNT_W-1:0]                              cvm_adapt_count_c;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [CVM_EMIT_W*CORE_XLEN-1:0]                   cvm_adapt_pc_c;
      logic [CVM_EMIT_W*CORE_CTL_BITS-1:0]               cvm_adapt_ctl_c;
      logic [CVM_EMIT_W*3-1:0]                           cvm_adapt_len_c;
      logic [CVM_EMIT_W*32-1:0]                          cvm_adapt_bits_c;
      /* verilator lint_on UNUSEDSIGNAL */
      logic                                              cvm_adapt_has_br_c, cvm_adapt_pred_t_c;
      logic                                              cvm_adapt_is_call_c, cvm_adapt_is_ret_c;
      logic [CORE_XLEN-1:0]                              cvm_adapt_pred_pc_c;
      logic [CORE_XLEN-1:0]                              cvm_adapt_bpu_pc_c;
      logic [18:0]                                       cvm_adapt_pf_meta_c;
      logic        cvm_fe_cons_valid_w;
      logic [4:0]  cvm_fe_cons_bytes_w;
      logic [CVM_EMIT_W-1:0]      cvm_emit_valid_w;
      logic [CVM_EMIT_W*3-1:0]    cvm_emit_class_w;
      logic [CVM_EMIT_W*2-1:0]    cvm_emit_domain_w;
      logic [CVM_EMIT_W*6-1:0]    cvm_emit_rd_w;
      logic [CVM_EMIT_W*6-1:0]    cvm_emit_rs1_w;
      logic [CVM_EMIT_W*6-1:0]    cvm_emit_rs2_w;
      logic [CVM_EMIT_W*6-1:0]    cvm_emit_rs3_w;
      logic [CVM_EMIT_W*64-1:0]   cvm_emit_imm_w;
      logic [CVM_EMIT_W*64-1:0]   cvm_emit_pc_w;
      logic [CVM_EMIT_W*6-1:0]    cvm_emit_op_w;
      logic [CVM_EMIT_W*3-1:0]    cvm_emit_msz_w;
      logic [CVM_EMIT_W*3-1:0]    cvm_emit_aux_w;
      logic [CVM_EMIT_W-1:0]      cvm_emit_use_imm_w;
      logic [CVM_EMIT_W-1:0]      cvm_emit_is_amo_w;
      logic [CVM_EMIT_W-1:0]      cvm_emit_amo_aq_w;
      logic [CVM_EMIT_W-1:0]      cvm_emit_amo_rl_w;
      logic [CVM_EMIT_W-1:0]      cvm_emit_is_ext_alu_w;
      logic [CVM_EMIT_W-1:0]      cvm_emit_flag0_w;
      logic [CVM_EMIT_W-1:0]      cvm_emit_flag1_w;
      logic [CVM_EMIT_W-1:0]      cvm_emit_sys_int_w;
      logic [CVM_EMIT_W-1:0]      cvm_emit_wr_aux6_w;
      logic [CVM_EMIT_W-1:0]      cvm_emit_rd_aux6_w;
      logic [CVM_EMIT_W-1:0]      cvm_emit_no_irq_w;
      logic [CVM_EMIT_W-1:0]      cvm_emit_is_linmem_w;
      logic [CVM_EMIT_W-1:0]      cvm_emit_ztso_w;
      logic                       cvm_fe_ztso_en_w;
      logic [CVM_EMIT_W-1:0]      cvm_emit_macro_first_w;
      logic [CVM_EMIT_W-1:0]      cvm_emit_macro_last_w;
      logic [CVM_EMIT_W*4-1:0]    cvm_emit_glen_w;
      logic                       cvm_fe_trap_valid_w;
      logic                       cvm_fe_oob_trap_w;
      logic [63:0]                cvm_fe_trap_pc_w;
      logic                       cvm_fe_need_more_w;
      logic                       cvm_fe_in_prog_w;
      logic [63:0]                cvm_fe_start_pc_w;
      logic                       cvm_fe_drain_busy_w;
      logic [63:0]                cvm_fault_pc_c;

      logic                                              cvm_br_inj_valid_w;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [CVM_CNT_W-1:0]                              cvm_br_inj_count_w;
      logic [CVM_EMIT_W*CORE_XLEN-1:0]                   cvm_br_inj_pc_w;
      logic [CVM_EMIT_W*CORE_CTL_BITS-1:0]               cvm_br_inj_ctl_w;
      logic [CVM_EMIT_W*3-1:0]                           cvm_br_inj_len_w;
      logic [CVM_EMIT_W*32-1:0]                          cvm_br_inj_bits_w;
      /* verilator lint_on UNUSEDSIGNAL */
      logic                                              cvm_br_emit_ready_w;
      logic                                              cvm_iq_ready_c;
      logic                                              cvm_send_fault_c;
      mosaic_pkg::decode_ctl_t                           cvm_fault_ctl_c;
      logic                                              cvm_tlb_or_all_inv_c;
      logic [63:0]                                       cvm_smc_inv_addr_c;
      logic                                              cvm_uoc_coh_inv_c;
      logic                                              cvm_smc_hold_fe_c;
      logic [CORE_ROB_N-1:0]                             rob_cvm_no_irq_q;
      logic [CORE_ROB_N-1:0]                             rob_cvm_gfirst_q;
      logic [CORE_ROB_N-1:0]                             rob_cvm_glast_q;
      logic [7:0]                                        rob_cvm_pc_adj_q [0:CORE_ROB_N-1];
      logic [CVM_EMIT_W*8-1:0]                           cvm_br_pc_adj_c;
      logic [CVM_EMIT_W*8-1:0]                           cvm_adapt_pc_adj_c;
      logic [CORE_DECODE_W*8-1:0]                        cvm_inj_pc_adj_pad_c;
      logic [CVM_EMIT_W-1:0]                             cvm_br_linmem_c;
      logic [CVM_EMIT_W-1:0]                             cvm_adapt_linmem_c;
      logic [CORE_DECODE_W-1:0]                          cvm_inj_linmem_pad_c;
      logic [CVM_EMIT_W-1:0]                             cvm_br_ztso_c;
      logic [CVM_EMIT_W-1:0]                             cvm_adapt_ztso_c;
      logic [CORE_DECODE_W-1:0]                          cvm_inj_ztso_pad_c;
      logic [CVM_EMIT_W-1:0]                             cvm_br_is_call_native_w;
      logic [CVM_EMIT_W-1:0]                             cvm_adapt_is_call_native_c;
      logic [CORE_DECODE_W-1:0]                          cvm_inj_is_call_native_pad_c;

      assign cvm_active_c      = !chimera_inj_en_i &&
                                 (csr_scfg_chimera[10:3] != 8'd0) &&
                                 (csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_U);
      assign cvm_mode_key_c    = cvm_active_c ? csr_scfg_chimera[10:3] : 8'd0;
      assign cvm_enter_pulse_c = cvm_active_c && !cvm_active_prev_q;
      assign cvm_redir_valid_c = fetch_redir_valid || br_rec_fire_c || cvm_enter_pulse_c;
      assign cvm_redir_pc_c    = fetch_redir_valid ? redirect_pc
                               : (br_rec_fire_c ? br_rec_tgt_c : fetch_pc_q);

      assign cvm_l1i_req_ready_c  = cvm_active_c && (cvm_st_q == CVM_IDLE) && !cvm_redir_valid_c && !cvm_smc_hold_fe_c;
      assign cvm_itlb_req_valid_c = cvm_active_c && (cvm_st_q == CVM_ITLB_REQ);
      assign cvm_itlb_req_va_c    = cvm_va_q;
      assign cvm_itlb_cancel_c    = !cvm_active_c && (cvm_st_q == CVM_ITLB_WAIT);
      assign cvm_pma_exec_ok_c    = core_pma_fetch_exec_ok(cvm_pa_q, cvm_pbmt_q);
      assign cvm_pmp_addr_c       = cvm_pa_q;
      assign cvm_pmp_bytes_c      = 4'd8 - {1'b0, cvm_pa_q[2:0]};
      assign cvm_pmp_need_c       = CORE_HAS_PMP && cvm_active_c && (cvm_st_q == CVM_PMP_CHK) &&
                                    cvm_pma_exec_ok_c &&
                                    !(cvm_redir_valid_c || rob_flush_pulse || cvm_tlb_or_all_inv_c ||
                                      cvm_ic_flush_req_w || cvm_uoc_coh_inv_c || cvm_smc_hold_fe_c);
      assign cvm_pmp_deny_rsp_c   = cvm_active_c && (cvm_st_q == CVM_PMP_CHK) &&
                                    ((!cvm_pma_exec_ok_c && !cvm_smc_hold_fe_c &&
                                      !(cvm_redir_valid_c || rob_flush_pulse || cvm_tlb_or_all_inv_c ||
                                        cvm_ic_flush_req_w || cvm_uoc_coh_inv_c)) ||
                                     (CORE_HAS_PMP && pmp_gnt_cvm_c && !pmp_shared_allow_w));
      assign cvm_ic_abort_rsp_c   = cvm_active_c &&
                                    ((cvm_st_q == CVM_PMP_CHK) || (cvm_st_q == CVM_IC_REQ)) &&
                                    (cvm_redir_valid_c || rob_flush_pulse || cvm_tlb_or_all_inv_c ||
                                     cvm_ic_flush_req_w || cvm_uoc_coh_inv_c);
      assign cvm_ic_req_valid_c   = cvm_active_c && (cvm_st_q == CVM_IC_REQ) &&
                                    !cvm_redir_valid_c && !rob_flush_pulse &&
                                    !cvm_tlb_or_all_inv_c && !cvm_ic_flush_req_w &&
                                    !cvm_uoc_coh_inv_c && !cvm_smc_hold_fe_c;
      assign cvm_ic_req_addr_c    = {cvm_pa_q[63:3], 3'b000};
      assign cvm_ic_req_pbmt_c    = cvm_pbmt_q;

      always_comb begin : p_cvm_rsp
        cvm_rsp_valid_c = 1'b0;
        cvm_rsp_data_c  = 64'd0;
        cvm_rsp_ppn_c   = cvm_pa_q[55:12];
        cvm_rsp_fault_c = 1'b0;
        cvm_rsp_x_ok_c  = 1'b1;
        cvm_rsp_cause_c = 5'd12;
        cvm_rsp_vaddr_c = cvm_va_q;
        if (cvm_active_c && (cvm_st_q == CVM_ITLB_WAIT) && itlb_xl_rsp_valid && itlb_xl_rsp_ready && itlb_xl_fault) begin
          cvm_rsp_valid_c = 1'b1;
          cvm_rsp_fault_c = 1'b1;
          cvm_rsp_x_ok_c  = 1'b0;
          cvm_rsp_cause_c = {1'b0, itlb_xl_cause} + (itlb_xl_guest ? 5'd8 : 5'd0);
          cvm_rsp_vaddr_c = cvm_va_q;
        end else if (cvm_pmp_deny_rsp_c) begin
          // Wave 26 (P0-CORE-01): Final-PA PMP/PMA execute denial raises exact
          // instruction access fault (mcause=1) with zero L1I/IMEM traffic.
          cvm_rsp_valid_c = 1'b1;
          cvm_rsp_fault_c = 1'b1;
          cvm_rsp_x_ok_c  = 1'b0;
          cvm_rsp_cause_c = mosaic_pkg::EXC_INSN_ACCESS[4:0];
          cvm_rsp_vaddr_c = cvm_va_q;
        end else if (cvm_ic_abort_rsp_c) begin
          // R2-P1-1: Non-faulting slot pop during redirect/flush/TLB/SMC invalidation
          // (never fabricates mcause=1; cvm_smc_hold_fe_c cleanly stalls instead).
          cvm_rsp_valid_c = 1'b1;
          cvm_rsp_fault_c = 1'b0;
          cvm_rsp_x_ok_c  = 1'b1;
          cvm_rsp_cause_c = 5'd0;
          cvm_rsp_vaddr_c = cvm_va_q;
        end else if (cvm_active_c && (cvm_st_q == CVM_IC_RSP) && ic_cpu_rsp_valid) begin
          cvm_rsp_valid_c = 1'b1;
          cvm_rsp_data_c  = ic_cpu_rsp.rdata;
          cvm_rsp_ppn_c   = cvm_pa_q[55:12];
          cvm_rsp_fault_c = ic_cpu_rsp.fault;
          cvm_rsp_x_ok_c  = !ic_cpu_rsp.fault;
          cvm_rsp_cause_c = ic_cpu_rsp.fault ? mosaic_pkg::EXC_INSN_ACCESS[4:0] : 5'd0;
          cvm_rsp_vaddr_c = cvm_va_q;
        end
      end

      always_ff @(posedge clk) begin : cvm_fsm_ff
        if (rst) begin
          cvm_st_q           <= CVM_IDLE;
          cvm_active_prev_q  <= 1'b0;
          cvm_fault_sent_q   <= 1'b0;
          cvm_pmp_page_uni_q <= 1'b0;
          cvm_pmp_uni_ppn_q  <= 44'd0;
          cvm_va_q           <= 64'd0;
          cvm_pa_q           <= 64'd0;
          cvm_pbmt_q         <= 2'd0;
        end else begin
          cvm_active_prev_q <= cvm_active_c;
          if (!cvm_active_c || cvm_redir_valid_c || rob_flush_pulse) begin
            cvm_fault_sent_q <= 1'b0;
          end else if (cvm_send_fault_c && cvm_iq_ready_c) begin
            cvm_fault_sent_q <= 1'b1;
          end

          if (!cvm_active_c || cvm_tlb_or_all_inv_c) begin
            cvm_pmp_page_uni_q <= 1'b0;
            cvm_pmp_uni_ppn_q  <= 44'd0;
          end

          if (!cvm_active_c) begin
            if (cvm_st_q == CVM_IC_RSP) begin
              if (ic_cpu_rsp_valid) cvm_st_q <= CVM_IDLE;
            end else begin
              cvm_st_q <= CVM_IDLE;
            end
          end else begin
            unique case (cvm_st_q)
              CVM_IDLE: begin
                if (cvm_l1i_req_valid_w && cvm_l1i_req_ready_c) begin
                  cvm_va_q <= cvm_l1i_req_va_w;
                  if (fetch_xlate_active_c) begin
                    cvm_st_q <= CVM_ITLB_REQ;
                  end else begin
                    cvm_pa_q   <= cvm_l1i_req_va_w;
                    cvm_pbmt_q <= 2'd0;
`ifdef MOSAIC_CORE_MUTANT_CVM_SKIP_FETCH_PMP
                    cvm_st_q   <= CVM_IC_REQ;
`else
                    cvm_st_q   <= CVM_PMP_CHK;
`endif
                  end
                end
              end
              CVM_ITLB_REQ: begin
                if (itlb_xl_req_ready) begin
                  cvm_st_q <= CVM_ITLB_WAIT;
                end
              end
              CVM_ITLB_WAIT: begin
                if (itlb_xl_rsp_valid && itlb_xl_rsp_ready) begin
                  if (itlb_xl_fault) begin
                    cvm_st_q <= CVM_IDLE;
                  end else begin
                    cvm_pa_q   <= itlb_xl_pa;
                    cvm_pbmt_q <= itlb_xl_pbmt;
`ifdef MOSAIC_CORE_MUTANT_CVM_SKIP_FETCH_PMP
                    cvm_st_q   <= CVM_IC_REQ;
`else
                    cvm_st_q   <= CVM_PMP_CHK;
`endif
                  end
                end
              end
              CVM_PMP_CHK: begin
                if (cvm_pmp_deny_rsp_c || cvm_ic_abort_rsp_c) begin
                  cvm_pmp_page_uni_q <= 1'b0;
                  cvm_pmp_uni_ppn_q  <= 44'd0;
                  cvm_st_q           <= CVM_IDLE;
                end else if (!CORE_HAS_PMP && !cvm_smc_hold_fe_c) begin
                  cvm_pmp_page_uni_q <= 1'b1;
                  cvm_pmp_uni_ppn_q  <= cvm_pa_q[55:12];
                  cvm_st_q           <= CVM_IC_REQ;
                end else if (pmp_gnt_cvm_c) begin
                  // `pmp_shared_allow_w` is guaranteed 1 here (`!cvm_pmp_deny_rsp_c`)
                  cvm_pmp_page_uni_q <= !pmp_table_active_c ||
                                        (!pmp_smepmp_active_c && pmp_shared_base_uni_w);
                  cvm_pmp_uni_ppn_q  <= cvm_pa_q[55:12];
                  cvm_st_q           <= CVM_IC_REQ;
                end
              end
              CVM_IC_REQ: begin
                if (cvm_ic_abort_rsp_c) begin
                  cvm_st_q <= CVM_IDLE;
                end else if (cvm_ic_req_valid_c && ic_cpu_req_ready) begin
                  cvm_st_q <= CVM_IC_RSP;
                end
              end
              CVM_IC_RSP: begin
                if (ic_cpu_rsp_valid) begin
                  cvm_st_q <= CVM_IDLE;
                end
              end
              default: cvm_st_q <= CVM_IDLE;
            endcase
          end
        end
      end

      assign cvm_tlb_or_all_inv_c = (sys_wb_valid && !sys_exc && sys_fence_i_q) ||
                                    loc_snoop_all_i || icache_flush ||
                                    (coh_wr_valid_q && ext_write_valid) ||
                                    tlb_sfence_valid || tlb_hfence_vvma_valid ||
                                    tlb_hfence_gvma_valid || tlb_satp_write ||
                                    (csr_v != csr_v_prev_q) ||
                                    (csr_vsatp != csr_vsatp_prev_q) ||
                                    (csr_hgatp != csr_hgatp_prev_q) ||
                                    (csr_scfg_chimera[13:12] != cvm_scfg_ext_ovl_prev_q) ||
                                    (cvm_active_omni_cfg_w[24:23] != cvm_omni_ext_ovl_prev_q) ||
                                    csr_pmp_or_sec_we_c;
      assign cvm_smc_inv_addr_c   = ext_write_valid ? ext_write_addr : coh_wr_addr_q;

      // Wave 25 Chimera-Omni + W25-Perf + R16 Staged Per-Bank Pack Control Shadow
      localparam bit          CVM_SHADOW_BANK = COLD_SHADOW_BANK_EN && !CHIMERA_NANO_EN;
      localparam int unsigned CVM_NBANKS      = CVM_SHADOW_BANK ? 2 : 1;
      logic [31:0] cvm_staged_omni_cfg_q;
      logic [15:0] cvm_staged_pkt_len_q;
      logic [63:0] cvm_staged_vreg_base_pa_q;
      logic        cvm_staged_lm_guard_sw3_q;
      logic        cvm_staged_lm_guard_cap_q;
      logic [31:0] cvm_b_active_omni_cfg_q [0:CVM_NBANKS-1];
      logic [15:0] cvm_b_pkt_len_q         [0:CVM_NBANKS-1];
      logic [63:0] cvm_b_vreg_base_pa_q    [0:CVM_NBANKS-1];
      logic [CVM_NBANKS-1:0] cvm_b_lm_guard_q;
      logic        cvm_active_lm_guard_c;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [31:0] cvm_active_omni_cfg_q;
      logic [63:0] cvm_uoc_alt_meta_w;
      /* verilator lint_on UNUSEDSIGNAL */
      logic [15:0] cvm_pkt_len_q;
      logic [63:0] cvm_vreg_base_pa_q;
      logic [15:0] cvm_pkt_len_eff_c;
      logic [63:0] cvm_vreg_base_pa_eff_c;
      logic        cvm_pg16k_eff_c;
      logic [15:0]  cvm_uoc_ppn_v_q;
      logic [43:0]  cvm_uoc_ppn_q   [0:15];
      logic [63:0]  cvm_uoc_cline_q [0:15];
      logic [511:0] cvm_uoc_ppn_bloom_q;
      logic         cvm_hi_ppn_pend_q;
      logic [43:0]  cvm_hi_ppn_q;
      logic         cvm_ic_ppn_pend_q;
      logic [43:0]  cvm_ic_ppn_q;
      logic [63:0]  cvm_ic_cl_mask_q;
      logic         cvm_ppn_hit_c;
      logic         cvm_ppn_bloom_hit_c;
      logic         cvm_hi_ppn_pend_hit_c;
      logic         cvm_ic_ppn_pend_hit_c;
      logic         cvm_uoc_scrub_busy_w;
      logic         cvm_uoc_coh_all_c;
      logic         cvm_uoc_coh_has_cl1_c;
      logic [5:0]   cvm_uoc_coh_cl1_c;

      logic        cvm_uoc_hit_w;
      logic [6:0]  cvm_uoc_guest_bytes_w;
      logic [4:0]  cvm_uoc_sp_exit_w;
      logic [2:0]  cvm_uoc_tail_kind_w;
      logic [63:0] cvm_uoc_fallthrough_pc_w;
      logic [63:0] cvm_uoc_branch_tgt_pc_w;
      logic [7:0]  cvm_uoc_ustate_exit_w;
      logic        cvm_uoc_auto_rf_fired_w;
      logic        cvm_fe_stack_rat_en_w;
      logic [4:0]  cvm_fe_sp_depth_w;
      logic        cvm_fe_macro_inflight_w;
      logic [7:0]  cvm_fe_trap_code_w;
      logic        cvm_fe_sys_int_hit_w;
      logic [2:0]  cvm_fe_pack_state_w;
      logic [2:0]  cvm_fe_staged_state_w;
      logic        cvm_fe_active_bank_w;
      logic        cvm_fe_switch_bank_w;
      logic        cvm_act_bank_c;
      logic [7:0]  cvm_fe_decode_epoch_w;
      logic [7:0]  cvm_prev_epoch_q;

      assign cvm_act_bank_c        = CVM_SHADOW_BANK ? cvm_fe_active_bank_w : 1'b0;
      assign cvm_active_omni_cfg_q = ((cvm_fe_pack_state_w == 3'd3) || (cvm_fe_pack_state_w == 3'd4))
                                   ? cvm_b_active_omni_cfg_q[cvm_act_bank_c] : 32'd0;
      assign cvm_active_omni_cfg_w = cvm_active_omni_cfg_q;
      assign cvm_active_lm_guard_c = ((cvm_fe_pack_state_w == 3'd3) || (cvm_fe_pack_state_w == 3'd4))
                                   ? cvm_b_lm_guard_q[cvm_act_bank_c] : 1'b0;
      assign cvm_active_lm_guard_w = cvm_active_lm_guard_c;
      assign cvm_pkt_len_q         = cvm_b_pkt_len_q[cvm_act_bank_c];
      assign cvm_vreg_base_pa_q    = cvm_b_vreg_base_pa_q[cvm_act_bank_c];

      // Speculative guest frontend state & cold-path sync
      logic [4:0]  cvm_spec_sp_q;
      logic [7:0]  cvm_spec_ustate_q;
      logic        cvm_spec_canon_q;
      logic        cvm_cold_sync_pend_q;
      logic        cvm_ext_sync_we_c;

      // 64-entry 2-bit saturating Guest BHT + FE_PFIFO / BOT branch checkpoint sidecars
      logic [63:0]          cvm_bht_valid_q;
      logic [63:0][1:0]     cvm_bht_cnt_q;
      logic [FE_PFIFO_N-1:0]       cvm_pf_is_cvm_q;
      logic [FE_PFIFO_N-1:0][18:0] cvm_pf_meta_q;
      logic [CORE_XLEN-1:0]        cvm_pf_bpu_pc_q  [0:FE_PFIFO_N-1];
      logic [CORE_BOT_N-1:0]       cvm_bot_is_cvm_q;
      logic [CORE_BOT_N-1:0][18:0] cvm_bot_meta_q;
      logic [CORE_XLEN-1:0]        cvm_bot_bpu_pc_q [0:CORE_BOT_N-1];
      logic                 cvm_ret_misp_v_q;
      logic [12:0]          cvm_ret_misp_meta_q;
      logic                 cvm_replay_pend_q;
      logic [12:0]          cvm_replay_meta_q;
      logic [12:0]          cvm_adapt_ent_meta_c;
      logic                 cvm_adapt_canon_c;
      logic [12:0]          cvm_rob_ent_meta_q [0:CORE_ROB_N-1];

      // W4 v3.0: 64-entry 4-way set-associative Micro-ITLB Streaming Shadow
      // (16 sets x 4 ways, set = vp[3:0]; 256 KiB 4K / 1 MiB 16K reach; half comparators of 8-CAM!)
      logic [63:0]          cvm_sitlb_v_q;
      logic [47:0]          cvm_sitlb_vpn_q       [0:63];
      logic [43:0]          cvm_sitlb_ppn_q       [0:63];
      logic [63:0]          cvm_sitlb_pmp_uni_q;
      logic [15:0][1:0]     cvm_sitlb_repl_q;
      logic [31:0]          cvm_sitlb_evict_ctr_q /* verilator public_flat_rd */;

      // 64-entry page-slot-tagged self-verifying Next-Block Target Buffer (Chimera-NBTB v3.0)
      logic [63:0]          cvm_nbtb_valid_q;
      logic [63:0][32:0]    cvm_nbtb_tag_q;
      logic [63:0][2:0]     cvm_nbtb_tkind_q;
      logic [63:0][5:0]     cvm_nbtb_fall_slot_q;
      logic [63:0][13:0]    cvm_nbtb_fall_lo_q;
      logic [63:0][5:0]     cvm_nbtb_taken_slot_q;
      logic [63:0][13:0]    cvm_nbtb_taken_lo_q;
      logic [63:0]          cvm_nbtb_fall_ok_q;
      logic [63:0]          cvm_nbtb_taken_ok_q;
      logic [63:0][4:0]     cvm_nbtb_sp_exit_q;
      logic [63:0][7:0]     cvm_nbtb_us_exit_q;

      // II=1 Streaming & 2-Stage SYNC_UOC_RD + Lockstep u_fe_pred Pipeline State
      logic        uoc_stream_en_q;
      logic        uoc_s1_valid_q;
      logic [63:0] uoc_s1_pc_q;
      logic [4:0]  uoc_s1_sp_q;
      logic [7:0]  uoc_s1_ustate_q;
      logic        uoc_s2_valid_q;
      logic        uoc_s2_squashed_q;
      logic        cvm_uoc_probing_q /* verilator public_flat_rd */;
      logic        uoc_s2_from_stream_q;
      logic [63:0] uoc_s2_pc_q;
      logic [4:0]  uoc_s2_sp_q;
      logic [7:0]  uoc_s2_ustate_q;
      logic [5:0]  uoc_s2_page_slot_q;
      logic [43:0] uoc_s2_ppn_q;
      logic        uoc_s2_nbtb_hit_q;
      logic [63:0] uoc_s2_nbtb_next_pc_q;
      logic [4:0]  uoc_s2_nbtb_next_sp_q;
      logic [7:0]  uoc_s2_nbtb_next_ustate_q;
      logic        cvm_s2_pred_held_q;
      logic        cvm_s2_pred_taken_q;
      logic        cvm_s2_pred_bpu_v_q;
      logic        cvm_s2_pred_btb_hit_q;
      logic [63:0] cvm_s2_pred_target_q;
      logic        cvm_stream_exit_redir_q;
      logic [63:0] cvm_stream_exit_pc_q;
      logic        cvm_cold_jal_rf_q;
      logic        cvm_cold_jal_flush_q;
      logic [63:0] cvm_cold_jal_tgt_q;
      logic        cvm_cold_jal_redir_sent_q;
      logic        cvm_skip_probe_once_q;

      // W4 v3.0: Hardware-Secured L2-UOC Miss-Lookup FSM (0-cycle delta when ml2uoc_cfg != 2'b11)
      typedef enum logic [1:0] {
        CL2_IDLE     = 2'd0,
        CL2_SEND_REQ = 2'd1,
        CL2_WAIT_RSP = 2'd2
      } cl2_st_e;
      cl2_st_e     cl2_st_q;
      logic        cl2_from_stream_q;
      logic [63:0] cl2_pc_q;
      logic [43:0] cl2_ppn_q;
      logic [4:0]  cl2_sp_q;
      logic [7:0]  cl2_ustate_q;
      logic        cl2_en_c;
      logic        cl2_active_c;
      logic        cl2_abort_c;
      logic        cl2_lk_ready_w, cl2_lk_rsp_valid_w, cl2_lk_rsp_hit_w;
      logic [43:0] s2_eff_ppn_c;

      assign cl2_en_c     = (OMNI_EN && !CHIMERA_NANO_EN && !WARM_ONLY_EN) &&
                            csr_ml2uoc_cfg[0] && csr_ml2uoc_cfg[1] && !csr_scfg_chimera[11];
      assign cl2_active_c = (cl2_st_q != CL2_IDLE);
      assign cl2_abort_c  = cl2_active_c &&
                            (!cvm_active_c || cvm_redir_valid_c || rob_flush_pulse ||
                             cvm_tlb_or_all_inv_c || cvm_uoc_coh_inv_c || cvm_smc_hold_fe_c ||
                             (cvm_fe_decode_epoch_w != cvm_prev_epoch_q) ||
                             cvm_uoc_scrub_busy_w || !cl2_en_c || ext_admit_hold_i);
      assign s2_eff_ppn_c = cvm_pg16k_eff_c ? {uoc_s2_ppn_q[43:2], uoc_s2_pc_q[13:12]} : uoc_s2_ppn_q;

      logic        cvm_uoc_miss_v_q;
      logic        cvm_uoc_oob_sent_q;
      logic        cvm_cold_sb_done_q;
      logic [3:0]  cvm_cold_cons_cnt_q;
      logic        cvm_uoc_need_more_q;
      logic        cvm_cold_br_pend_q;
      logic        cvm_cold_br_set_c;
      logic        cvm_indir_hold_q;
      logic        cvm_indir_set_c;
      logic        cvm_wcf_emit_br_c;
      logic        cvm_cold_has_jal_c;
      logic [63:0] cvm_cold_jal_tgt_c;
      logic        cvm_cold_is_call_c;
      logic        cvm_cold_is_ret_c;
      logic        cvm_cold_ret_pred_ok_c;
      logic        cvm_cold_zero_drain_fire_c;
      logic [63:0] cvm_cold_zero_drain_pc_c;
      logic        cvm_bot_unres_or_misp_c;
      logic        cvm_wcf_br_pend_c;

      logic        cvm_cold_idle_c;
      logic        cvm_anchor_can_probe_c;
      logic        cvm_uoc_lk_valid_c;
      logic [63:0] cvm_uoc_lk_pc_c;
      logic [4:0]  cvm_uoc_lk_sp_c;
      logic [7:0]  cvm_uoc_lk_ustate_c;
      logic        cvm_uoc_lk_hold_c;
      logic        cvm_fe_out_ready_c;
      logic        cvm_af_hold_open_c;
      logic        cvm_uoc_wait_bytes_c;
      logic        cvm_uoc_need_more_c;
      logic        cvm_uoc_cons_valid_c;
      logic [4:0]  cvm_uoc_cons_bytes_c;
      logic        cvm_eff_cons_valid_c;
      logic [4:0]  cvm_eff_cons_bytes_c;
      logic        cvm_fe_fetch_valid_c;
      logic [CVM_EMIT_W-1:0]    cvm_eff_emit_valid_c;
      logic [CVM_EMIT_W-1:0]    cvm_eff_sys_int_c;
      logic                     cvm_eff_trap_valid_c;
      logic [CVM_EMIT_W*64-1:0] cvm_bridge_pc_c;

      assign cvm_enter_pulse_w = cvm_enter_pulse_c;
      assign cvm_exit_pulse_w  = !cvm_active_c && cvm_active_prev_q;
      assign cvm_win_pmp_uni_c = cvm_pmp_page_uni_q && (cvm_win_phys_page_w == cvm_pmp_uni_ppn_q);
      assign cvm_fus_no_mem_w  = cvm_fe_stack_rat_en_w && !cvm_adapt_canon_c;
      assign cvm_bot_is_cvm_w  = cvm_bot_is_cvm_q;
      for (genvar cbi = 0; cbi < CORE_BOT_N; cbi++) begin : g_cvm_bot_bpu_pc_out
        assign cvm_bot_bpu_pc_w[cbi] = cvm_bot_bpu_pc_q[cbi];
      end

      function automatic logic [63:0] cvm_fold_pc(input logic [63:0] pc);
        return {pc[63:2], pc[1] ^ pc[0], 1'b0};
      endfunction

      function automatic logic [8:0] cvm_ppn_bloom_idx(input logic [17:0] ppn_lo);
        return ppn_lo[8:0] ^ ppn_lo[17:9];
      endfunction

      function automatic logic [5:0] cvm_bht_hash(input logic [11:0] pc12);
        return pc12[5:0] ^ pc12[11:6];
      endfunction

      function automatic logic [5:0] cvm_nbtb_hash(
          input logic [11:0] pc12,
          input logic [4:0]  sp,
          input logic [7:0]  us8,
          input logic [5:0]  slot
      );
        return pc12[5:0] ^ pc12[11:6] ^ {1'b0, sp} ^ us8[5:0] ^ {4'd0, us8[7:6]} ^ slot;
      endfunction

      function automatic logic [51:0] cvm_vpage52(
          input logic [51:0] va_hi52,
          input logic        pg16k
      );
        return pg16k ? {2'b00, va_hi52[51:2]} : va_hi52;
      endfunction

      assign cvm_pg16k_eff_c        = pg16k_pmp_eff_c;
      assign cvm_pkt_len_eff_c      = (cvm_pkt_len_q != 16'd0) ? cvm_pkt_len_q : csr_slinmem_limit[15:0];
      assign cvm_vreg_base_pa_eff_c = (cvm_vreg_base_pa_q != 64'd0) ? cvm_vreg_base_pa_q : csr_slinmem_base;
      assign cvm_uoc_ustate_exit_w  = cvm_uoc_alt_meta_w[7:0];

      logic        cvm_coh_cl_cross_c;
      logic [5:0]  cvm_coh_cl0_c;
      logic [5:0]  cvm_coh_cl1_c;
      logic        cvm_coh_page_cross_c;
      assign cvm_coh_cl_cross_c   = (({1'b0, coh_wr_addr_q[5:0]} +
                                      {3'd0, (coh_wr_bytes_q != 4'd0) ? (coh_wr_bytes_q - 4'd1) : 4'd7}) >= 7'd64);
      assign cvm_coh_cl0_c        = coh_wr_addr_q[11:6];
      assign cvm_coh_cl1_c        = coh_wr_addr_q[11:6] + {5'd0, cvm_coh_cl_cross_c};
      assign cvm_coh_page_cross_c = cvm_coh_cl_cross_c && (coh_wr_addr_q[11:6] == 6'h3F);

      // Fix 1: 16-PPN x 64-CL Exact SMC Filter + 512-bit Folded Physical-Page Bloom Filter + Pending Hi-PPN Check
      // Handles single-CL, 2-CL crossing, CL63->(PPN+1):CL0 page-crossing, and multi-source coh_wr_all_q stores.
      always_comb begin : comb_cvm_ppn_smc
        cvm_ppn_hit_c = 1'b0;
        if (coh_wr_all_q) begin
          cvm_ppn_hit_c = (|cvm_uoc_ppn_v_q);
        end else begin
          for (int unsigned pi = 0; pi < 16; pi++) begin
            if (cvm_uoc_ppn_v_q[pi] && (coh_wr_addr_q[55:12] == cvm_uoc_ppn_q[pi]) &&
                (cvm_uoc_cline_q[pi][cvm_coh_cl0_c] ||
                 (!cvm_coh_page_cross_c && cvm_uoc_cline_q[pi][cvm_coh_cl1_c]))) begin
              cvm_ppn_hit_c = 1'b1;
            end
            if (cvm_uoc_ppn_v_q[pi] && cvm_coh_page_cross_c &&
                ((coh_wr_addr_q[55:12] + 44'd1) == cvm_uoc_ppn_q[pi]) &&
                cvm_uoc_cline_q[pi][6'd0]) begin
              cvm_ppn_hit_c = 1'b1;
            end
          end
        end
        cvm_ppn_bloom_hit_c   = cvm_uoc_ppn_bloom_q[cvm_ppn_bloom_idx(coh_wr_addr_q[29:12])] ||
                                (cvm_coh_page_cross_c &&
                                 cvm_uoc_ppn_bloom_q[cvm_ppn_bloom_idx(coh_wr_addr_q[29:12] + 18'd1)]) ||
                                (coh_wr_all_q && (|cvm_uoc_ppn_bloom_q));
        cvm_hi_ppn_pend_hit_c = cvm_hi_ppn_pend_q &&
                                (coh_wr_all_q ||
                                 ((coh_wr_addr_q[55:12] == cvm_hi_ppn_q) &&
                                  ((cvm_coh_cl0_c == 6'd0) || (!cvm_coh_page_cross_c && (cvm_coh_cl1_c == 6'd0)))) ||
                                 (cvm_coh_page_cross_c && ((coh_wr_addr_q[55:12] + 44'd1) == cvm_hi_ppn_q)));
        cvm_ic_ppn_pend_hit_c = cvm_ic_ppn_pend_q &&
                                (coh_wr_all_q ||
                                 ((coh_wr_addr_q[55:12] == cvm_ic_ppn_q) &&
                                  (cvm_ic_cl_mask_q[cvm_coh_cl0_c] ||
                                   (!cvm_coh_page_cross_c && cvm_ic_cl_mask_q[cvm_coh_cl1_c]))) ||
                                 (cvm_coh_page_cross_c && ((coh_wr_addr_q[55:12] + 44'd1) == cvm_ic_ppn_q) &&
                                  cvm_ic_cl_mask_q[6'd0]));
      end
      assign cvm_uoc_coh_inv_c = ext_write_valid ||
                                 (coh_wr_valid_q &&
                                  (cvm_ppn_bloom_hit_c || cvm_ppn_hit_c || cvm_hi_ppn_pend_hit_c ||
                                   cvm_ic_ppn_pend_hit_c ||
                                   (cvm_win_valid_w &&
                                    (coh_wr_all_q ||
                                     ((coh_wr_addr_q[55:12] == cvm_win_phys_page_w) &&
                                      ((cvm_coh_cl0_c == cvm_win_pc_w[11:6]) ||
                                       (!cvm_coh_page_cross_c && (cvm_coh_cl1_c == cvm_win_pc_w[11:6])) ||
                                       (cvm_coh_cl0_c == (cvm_win_pc_w[11:6] + 6'd1)) ||
                                       (!cvm_coh_page_cross_c && (cvm_coh_cl1_c == (cvm_win_pc_w[11:6] + 6'd1))))) ||
                                     (cvm_coh_page_cross_c && ((coh_wr_addr_q[55:12] + 44'd1) == cvm_win_phys_page_w) &&
                                      (cvm_win_pc_w[11:6] == 6'd0)))) ||
                                   (cvm_win_valid_w && cvm_win_phys_page_hi_valid_w &&
                                    (coh_wr_all_q ||
                                     ((coh_wr_addr_q[55:12] == cvm_win_phys_page_hi_w) &&
                                      ((cvm_coh_cl0_c == 6'd0) || (!cvm_coh_page_cross_c && (cvm_coh_cl1_c == 6'd0)))) ||
                                     (cvm_coh_page_cross_c && ((coh_wr_addr_q[55:12] + 44'd1) == cvm_win_phys_page_hi_w)))) ||
                                   ((cvm_st_q != CVM_IDLE) &&
                                    (coh_wr_all_q ||
                                     ((coh_wr_addr_q[55:12] == cvm_pa_q[55:12]) &&
                                      ((cvm_coh_cl0_c == cvm_pa_q[11:6]) ||
                                       (!cvm_coh_page_cross_c && (cvm_coh_cl1_c == cvm_pa_q[11:6])))) ||
                                     (cvm_coh_page_cross_c && ((coh_wr_addr_q[55:12] + 44'd1) == cvm_pa_q[55:12]) &&
                                      (cvm_pa_q[11:6] == 6'd0))))));

      // W4 v2.7.1: Ordered PBMT=0 Cacheable SMC Coherence FSM (L1D clean -> L1I inv -> UOC selective scrub),
      // L1I-Miss Dirty-L1D Coherence (cold JIT codegen + multi-store patch), and ROB-Head Adjacent-SMC Replay.
      typedef enum logic [3:0] {
        CSMC_IDLE         = 4'd0,
        CSMC_WAIT_ST      = 4'd1,
        CSMC_DCLEAN_PA0   = 4'd2,
        CSMC_DCLEAN_PA0_W = 4'd3,
        CSMC_DCLEAN_PA1   = 4'd4,
        CSMC_DCLEAN_PA1_W = 4'd5,
        CSMC_DCLEAN_ALL   = 4'd6,
        CSMC_IINV_PA0     = 4'd7,
        CSMC_IINV_PA0_W   = 4'd8,
        CSMC_IINV_PA1     = 4'd9,
        CSMC_IINV_PA1_W   = 4'd10,
        CSMC_IINV_ALL     = 4'd11,
        CSMC_WAIT_UOC     = 4'd12,
        CSMC_IM_WAIT_ST   = 4'd13,
        CSMC_IM_DCLEAN    = 4'd14,
        CSMC_IM_DCLEAN_W  = 4'd15
      } cvm_smc_st_e;

      cvm_smc_st_e  cvm_smc_st_q;
      logic         cvm_smc_all_q;
      logic [63:0]  cvm_smc_pa0_q, cvm_smc_pa1_q;
      logic         cvm_smc_has_cl1_q;
      logic         cvm_smc_pend_q, cvm_smc_pend_all_q, cvm_smc_pend_has_cl1_q;
      logic [63:0]  cvm_smc_pend_pa0_q, cvm_smc_pend_pa1_q;
      logic [63:0]  cvm_im_pa_q;
      logic         cvm_im_dclean_done_q;
      logic [511:0] dcache_dirty_cl_bloom_q;
      logic [63:0]  dcache_dirty_ppn_bloom_q;
      logic         cvm_smc_replay_pend_q;
      logic         cvm_smc_replay_after_head_q;

      function automatic logic [8:0] cvm_dcl_bloom_idx(input logic [17:0] pa_cl_bits);
        return pa_cl_bits[8:0] ^ pa_cl_bits[17:9];
      endfunction

      function automatic logic [5:0] cvm_dppn_bloom_idx(input logic [11:0] pa_ppn_bits);
        return pa_ppn_bits[5:0] ^ pa_ppn_bits[11:6];
      endfunction

      logic cvm_smc_any_state_c, cvm_smc_trig_c, cvm_st_draining_c;
      logic cvm_smc_coh_active_c, cvm_smc_im_active_c;
      logic cvm_im_dirty_hit_c, cvm_im_need_dclean_c, cvm_im_dirty_race_c;
      logic cvm_smc_pre_ret_trig_c, cvm_smc_head_ret_last_c;
      logic cvm_st0_valid_c, cvm_st0_cl_cross_c, cvm_st0_pg_cross_c, cvm_st0_smc_hit_c;
      logic [3:0] cvm_st0_bytes_c;
      logic [5:0] cvm_st0_cl0_c, cvm_st0_cl1_c;
      logic cvm_smc_replay_ready_c, cvm_smc_replay_redir_c, cvm_head0_mid_guest_c;

      assign cvm_uoc_coh_all_c     = ext_write_valid || coh_wr_all_q ||
                                     (cvm_coh_page_cross_c && xlate_active_c);
      assign cvm_uoc_coh_has_cl1_c = !cvm_uoc_coh_all_c && cvm_coh_cl_cross_c;
      assign cvm_uoc_coh_cl1_c     = cvm_coh_cl1_c;

      assign cvm_smc_any_state_c   = cvm_active_c || (|cvm_uoc_ppn_v_q) || (|cvm_uoc_ppn_bloom_q) ||
                                     cvm_hi_ppn_pend_q || cvm_ic_ppn_pend_q ||
                                     cvm_win_valid_w || (cvm_st_q != CVM_IDLE);
      assign cvm_smc_trig_c        = cvm_uoc_coh_inv_c && cvm_smc_any_state_c;
      assign cvm_smc_pre_ret_trig_c = cvm_active_c && cvm_smc_trig_c &&
                                      !ext_write_valid && coh_wr_pre_retire_q;
      assign cvm_head0_mid_guest_c  = cvm_active_c && rob_head_valid[0] &&
                                      (!rob_cvm_gfirst_q[rob_head_index[0]] ||
                                       rob_cvm_no_irq_q[rob_head_index[0]]);
      assign cvm_smc_head_ret_last_c = rob_retire_ack[0] && rob_cvm_glast_q[rob_head_index[0]];
      assign cvm_smc_pre_ret_hold_w  = cvm_active_c &&
                                       (cvm_smc_replay_after_head_q || cvm_smc_pre_ret_trig_c ||
                                        cvm_smc_replay_pend_q);
      assign cvm_st_draining_c     = sq_drain_valid || sq_inflight ||
                                     (st_fifo_cnt_q != {CORE_SQ_CNT_W{1'b0}}) ||
                                     (CORE_WCB_ACT_EN && wcb_busy_c);
      assign cvm_smc_im_active_c   = (cvm_smc_st_q == CSMC_IM_WAIT_ST) ||
                                     (cvm_smc_st_q == CSMC_IM_DCLEAN)  ||
                                     (cvm_smc_st_q == CSMC_IM_DCLEAN_W);
      assign cvm_smc_coh_active_c  = (cvm_smc_st_q != CSMC_IDLE) && !cvm_smc_im_active_c;
      assign cvm_smc_hold_fe_c     = cvm_smc_coh_active_c || cvm_uoc_scrub_busy_w || cvm_smc_pend_q ||
                                     (cvm_active_c && cvm_smc_replay_after_head_q) ||
                                     (cvm_active_c && cvm_smc_replay_pend_q && !cvm_smc_replay_ready_c);
      assign cvm_smc_busy_w        = (cvm_smc_st_q != CSMC_IDLE) || cvm_uoc_scrub_busy_w || cvm_smc_pend_q ||
                                     (cvm_active_c && cvm_smc_replay_after_head_q);

      assign cvm_im_dirty_hit_c    = dcache_dirty_ppn_bloom_q[cvm_dppn_bloom_idx(ic_mem_req_w.addr[23:12])] &&
                                     dcache_dirty_cl_bloom_q[cvm_dcl_bloom_idx(ic_mem_req_w.addr[23:6])];
      assign cvm_im_need_dclean_c  = (cvm_active_c || (cvm_st_q == CVM_IC_RSP)) && cache_en_i &&
                                     ic_mem_req_valid_w && !ic_mem_req_cpu_w &&
                                     (ic_mem_req_w.addr[5:3] == 3'b000) &&
                                     mosaic_cfg_pkg::mosaic_pa_cacheable(ic_mem_req_w.addr) &&
                                     cvm_im_dirty_hit_c && !cvm_im_dclean_done_q;
      assign cvm_im_dclean_hold_w  = (cvm_active_c || (cvm_st_q == CVM_IC_RSP)) && cache_en_i &&
                                     (cvm_smc_im_active_c ||
                                      ((cvm_smc_st_q == CSMC_IDLE) && !cvm_smc_trig_c &&
                                       !cvm_smc_pend_q && cvm_im_need_dclean_c));
      assign cvm_im_dirty_race_c   = cvm_im_need_dclean_c &&
                                     (cvm_smc_coh_active_c || cvm_smc_trig_c || cvm_smc_pend_q);

      // ROB-head SMC store filter (intercepts adjacent-instruction SMC before I1 can pair-retire or trap)
      assign cvm_st0_valid_c    = cvm_active_c && rob_head_valid[0] && desc_is_store[0] &&
                                  sq_pay0_ready && !st_lane0_blocks_c &&
                                  !store0_xl_fault_c && !store0_pmp_deny_c;
      assign cvm_st0_bytes_c    = sq_pay0_size[2] ? 4'd8 : (4'd1 << sq_pay0_size[1:0]);
      assign cvm_st0_cl_cross_c = (({1'b0, pmp_store_addr0_c[5:0]} +
                                    {3'd0, (cvm_st0_bytes_c != 4'd0) ? (cvm_st0_bytes_c - 4'd1) : 4'd7}) >= 7'd64);
      assign cvm_st0_cl0_c      = pmp_store_addr0_c[11:6];
      assign cvm_st0_cl1_c      = pmp_store_addr0_c[11:6] + {5'd0, cvm_st0_cl_cross_c};
      assign cvm_st0_pg_cross_c = cvm_st0_cl_cross_c && (cvm_st0_cl0_c == 6'h3F);

      always_comb begin : comb_cvm_st0_smc_hit
        logic st0_hit_v;
        st0_hit_v = 1'b0;
        if (cvm_st0_valid_c) begin
          for (int unsigned pi = 0; pi < 16; pi++) begin
            if (cvm_uoc_ppn_v_q[pi] && (pmp_store_addr0_c[55:12] == cvm_uoc_ppn_q[pi]) &&
                (cvm_uoc_cline_q[pi][cvm_st0_cl0_c] ||
                 (!cvm_st0_pg_cross_c && cvm_uoc_cline_q[pi][cvm_st0_cl1_c]))) begin
              st0_hit_v = 1'b1;
            end
            if (cvm_uoc_ppn_v_q[pi] && cvm_st0_pg_cross_c &&
                ((pmp_store_addr0_c[55:12] + 44'd1) == cvm_uoc_ppn_q[pi]) &&
                cvm_uoc_cline_q[pi][6'd0]) begin
              st0_hit_v = 1'b1;
            end
          end
          if (cvm_uoc_ppn_bloom_q[cvm_ppn_bloom_idx(pmp_store_addr0_c[29:12])] ||
              (cvm_st0_pg_cross_c &&
               cvm_uoc_ppn_bloom_q[cvm_ppn_bloom_idx(pmp_store_addr0_c[29:12] + 18'd1)])) begin
            st0_hit_v = 1'b1;
          end
          if (cvm_hi_ppn_pend_q &&
              (((pmp_store_addr0_c[55:12] == cvm_hi_ppn_q) &&
                ((cvm_st0_cl0_c == 6'd0) || (!cvm_st0_pg_cross_c && (cvm_st0_cl1_c == 6'd0)))) ||
               (cvm_st0_pg_cross_c && ((pmp_store_addr0_c[55:12] + 44'd1) == cvm_hi_ppn_q)))) begin
            st0_hit_v = 1'b1;
          end
          if (cvm_ic_ppn_pend_q &&
              (((pmp_store_addr0_c[55:12] == cvm_ic_ppn_q) &&
                (cvm_ic_cl_mask_q[cvm_st0_cl0_c] ||
                 (!cvm_st0_pg_cross_c && cvm_ic_cl_mask_q[cvm_st0_cl1_c]))) ||
               (cvm_st0_pg_cross_c && ((pmp_store_addr0_c[55:12] + 44'd1) == cvm_ic_ppn_q) &&
                cvm_ic_cl_mask_q[6'd0]))) begin
            st0_hit_v = 1'b1;
          end
          if (cvm_win_valid_w &&
              (((pmp_store_addr0_c[55:12] == cvm_win_phys_page_w) &&
                ((cvm_st0_cl0_c == cvm_win_pc_w[11:6]) ||
                 (!cvm_st0_pg_cross_c && (cvm_st0_cl1_c == cvm_win_pc_w[11:6])) ||
                 (cvm_st0_cl0_c == (cvm_win_pc_w[11:6] + 6'd1)) ||
                 (!cvm_st0_pg_cross_c && (cvm_st0_cl1_c == (cvm_win_pc_w[11:6] + 6'd1))))) ||
               (cvm_st0_pg_cross_c && ((pmp_store_addr0_c[55:12] + 44'd1) == cvm_win_phys_page_w) &&
                (cvm_win_pc_w[11:6] == 6'd0)))) begin
            st0_hit_v = 1'b1;
          end
          if (cvm_win_valid_w && cvm_win_phys_page_hi_valid_w &&
              (((pmp_store_addr0_c[55:12] == cvm_win_phys_page_hi_w) &&
                ((cvm_st0_cl0_c == 6'd0) || (!cvm_st0_pg_cross_c && (cvm_st0_cl1_c == 6'd0)))) ||
               (cvm_st0_pg_cross_c && ((pmp_store_addr0_c[55:12] + 44'd1) == cvm_win_phys_page_hi_w)))) begin
            st0_hit_v = 1'b1;
          end
          if ((cvm_st_q != CVM_IDLE) &&
              (((pmp_store_addr0_c[55:12] == cvm_pa_q[55:12]) &&
                ((cvm_st0_cl0_c == cvm_pa_q[11:6]) ||
                 (!cvm_st0_pg_cross_c && (cvm_st0_cl1_c == cvm_pa_q[11:6])))) ||
               (cvm_st0_pg_cross_c && ((pmp_store_addr0_c[55:12] + 44'd1) == cvm_pa_q[55:12]) &&
                (cvm_pa_q[11:6] == 6'd0)))) begin
            st0_hit_v = 1'b1;
          end
        end
        cvm_st0_smc_hit_c = st0_hit_v;
      end

      assign cvm_st0_smc_hit_w      = cvm_st0_smc_hit_c;
      assign cvm_smc_drain_wcb_w    = (cvm_active_c && cvm_smc_replay_pend_q) ||
                                      (cvm_smc_st_q == CSMC_WAIT_ST) ||
                                      (cvm_smc_st_q == CSMC_IM_WAIT_ST);
      assign cvm_smc_replay_ready_c = (st_fifo_cnt_q == {CORE_SQ_CNT_W{1'b0}}) && !sq_inflight &&
                                      (!CORE_WCB_ACT_EN || !wcb_busy_c) && !ep_busy &&
                                      !coh_wr_valid_q && !cvm_uoc_coh_inv_c &&
                                      !cvm_smc_replay_after_head_q &&
                                      (cvm_smc_st_q == CSMC_IDLE) &&
                                      !cvm_uoc_scrub_busy_w && !cvm_smc_pend_q;
      assign cvm_smc_replay_redir_c = cvm_active_c && cvm_smc_replay_pend_q &&
                                      cvm_smc_replay_ready_c && rob_head_valid[0] &&
                                      !cvm_head0_mid_guest_c &&
                                      !redirect_valid && !recovering;
      assign cvm_smc_replay_pend_w  = cvm_active_c && cvm_smc_replay_pend_q &&
                                      !cvm_head0_mid_guest_c;
      assign cvm_smc_replay_redir_w = cvm_smc_replay_redir_c;

      assign cvm_dc_inv_valid_w = ((cvm_smc_st_q == CSMC_DCLEAN_PA0) ||
                                   (cvm_smc_st_q == CSMC_DCLEAN_PA1) ||
                                   (cvm_smc_st_q == CSMC_IM_DCLEAN)) &&
                                  !dc_inv_busy_w && !dcache_inv_amo_c && !dcache_flush;
      assign cvm_dc_inv_addr_w  = (cvm_smc_st_q == CSMC_IM_DCLEAN)  ? cvm_im_pa_q
                                : (cvm_smc_st_q == CSMC_DCLEAN_PA1) ? cvm_smc_pa1_q
                                                                    : cvm_smc_pa0_q;
      assign cvm_dc_flush_req_w = (cvm_smc_st_q == CSMC_DCLEAN_ALL);

      assign cvm_ic_inv_valid_w = (((cvm_smc_st_q == CSMC_IINV_PA0) && !cvm_smc_all_q &&
                                    mosaic_cfg_pkg::mosaic_pa_cacheable(cvm_smc_pa0_q)) ||
                                   ((cvm_smc_st_q == CSMC_IINV_PA1) && !cvm_smc_all_q &&
                                    mosaic_cfg_pkg::mosaic_pa_cacheable(cvm_smc_pa1_q))) &&
                                  !ic_inv_busy_w && !icache_flush;
      assign cvm_ic_inv_addr_w  = (cvm_smc_st_q == CSMC_IINV_PA1) ? cvm_smc_pa1_q : cvm_smc_pa0_q;
      assign cvm_ic_flush_req_w = (cvm_smc_st_q == CSMC_IINV_ALL) && !icache_flush;

      always_ff @(posedge clk) begin : ff_cvm_smc_coh
        if (rst) begin
          cvm_smc_st_q             <= CSMC_IDLE;
          cvm_smc_all_q            <= 1'b0;
          cvm_smc_pa0_q            <= 64'd0;
          cvm_smc_pa1_q            <= 64'd0;
          cvm_smc_has_cl1_q        <= 1'b0;
          cvm_smc_pend_q           <= 1'b0;
          cvm_smc_pend_all_q       <= 1'b0;
          cvm_smc_pend_has_cl1_q   <= 1'b0;
          cvm_smc_pend_pa0_q       <= 64'd0;
          cvm_smc_pend_pa1_q       <= 64'd0;
          cvm_im_pa_q              <= 64'd0;
          cvm_im_dclean_done_q     <= 1'b0;
          dcache_dirty_cl_bloom_q     <= 512'd0;
          dcache_dirty_ppn_bloom_q    <= 64'd0;
          cvm_smc_replay_pend_q       <= 1'b0;
          cvm_smc_replay_after_head_q <= 1'b0;
        end else begin
          // Sound 2-level Dirty-L1D Bloom (64b PPN + 512b CL): set on every store/write, cleared only on full L1D flush.
          logic dbloom_any_set_v;
          dbloom_any_set_v = st_push0_c || st_push1_c ||
                             (dc_cpu_req_valid && dc_cpu_req_ready &&
                              (dc_cpu_req.we || dc_cpu_req.amo || dc_cpu_req.size[2])) ||
                             coh_wr_valid_q;
          if (dcache_flush_complete_c && !ptw_st_draining_c && !wcb_busy_c && !dbloom_any_set_v) begin
            dcache_dirty_cl_bloom_q  <= 512'd0;
            dcache_dirty_ppn_bloom_q <= 64'd0;
          end else begin
            if (st_push0_c) begin
              logic [17:0] p0_hi_cl_v;
              p0_hi_cl_v = pmp_store_addr0_c[23:6] + {17'd0, (pmp_store_addr0_c[5:0] >= 6'd57)};
              dcache_dirty_cl_bloom_q[cvm_dcl_bloom_idx(pmp_store_addr0_c[23:6])]   <= 1'b1;
              dcache_dirty_cl_bloom_q[cvm_dcl_bloom_idx(p0_hi_cl_v)]                <= 1'b1;
              dcache_dirty_ppn_bloom_q[cvm_dppn_bloom_idx(pmp_store_addr0_c[23:12])]<= 1'b1;
              dcache_dirty_ppn_bloom_q[cvm_dppn_bloom_idx(p0_hi_cl_v[17:6])]        <= 1'b1;
            end
            if (st_push1_c) begin
              logic [17:0] p1_hi_cl_v;
              p1_hi_cl_v = sq_pay1_addr[23:6] + {17'd0, (sq_pay1_addr[5:0] >= 6'd57)};
              dcache_dirty_cl_bloom_q[cvm_dcl_bloom_idx(sq_pay1_addr[23:6])]        <= 1'b1;
              dcache_dirty_cl_bloom_q[cvm_dcl_bloom_idx(p1_hi_cl_v)]                <= 1'b1;
              dcache_dirty_ppn_bloom_q[cvm_dppn_bloom_idx(sq_pay1_addr[23:12])]     <= 1'b1;
              dcache_dirty_ppn_bloom_q[cvm_dppn_bloom_idx(p1_hi_cl_v[17:6])]        <= 1'b1;
            end
            if (dc_cpu_req_valid && dc_cpu_req_ready &&
                (dc_cpu_req.we || dc_cpu_req.amo || dc_cpu_req.size[2])) begin
              logic [17:0] dc_hi_cl_v;
              dc_hi_cl_v = dc_cpu_req.addr[23:6] + {17'd0, (dc_cpu_req.addr[5:0] >= 6'd57)};
              dcache_dirty_cl_bloom_q[cvm_dcl_bloom_idx(dc_cpu_req.addr[23:6])]     <= 1'b1;
              dcache_dirty_cl_bloom_q[cvm_dcl_bloom_idx(dc_hi_cl_v)]                <= 1'b1;
              dcache_dirty_ppn_bloom_q[cvm_dppn_bloom_idx(dc_cpu_req.addr[23:12])]  <= 1'b1;
              dcache_dirty_ppn_bloom_q[cvm_dppn_bloom_idx(dc_hi_cl_v[17:6])]        <= 1'b1;
            end
            if (coh_wr_valid_q) begin
              if (coh_wr_all_q) begin
                dcache_dirty_cl_bloom_q  <= {512{1'b1}};
                dcache_dirty_ppn_bloom_q <= {64{1'b1}};
              end else begin
                logic [17:0] cw_hi_cl_v;
                cw_hi_cl_v = coh_wr_addr_q[23:6] + {17'd0, (coh_wr_addr_q[5:0] >= 6'd57)};
                dcache_dirty_cl_bloom_q[cvm_dcl_bloom_idx(coh_wr_addr_q[23:6])]     <= 1'b1;
                dcache_dirty_cl_bloom_q[cvm_dcl_bloom_idx(cw_hi_cl_v)]              <= 1'b1;
                dcache_dirty_ppn_bloom_q[cvm_dppn_bloom_idx(coh_wr_addr_q[23:12])]  <= 1'b1;
                dcache_dirty_ppn_bloom_q[cvm_dppn_bloom_idx(cw_hi_cl_v[17:6])]      <= 1'b1;
              end
            end
          end

          // ROB-head adjacent-SMC & pre-retire writer (Vec/AMO/SC/CAS/Zicfiss) replay latches (RTL-P0-3/P0-4, R2-P0-1, R2-P1-1)
          if (!cvm_active_c || trap_decision) begin
            cvm_smc_replay_pend_q       <= 1'b0;
            cvm_smc_replay_after_head_q <= 1'b0;
          end else if (cvm_smc_replay_after_head_q) begin
            if (cvm_smc_head_ret_last_c) begin
              cvm_smc_replay_after_head_q <= 1'b0;
              cvm_smc_replay_pend_q       <= !(redirect_valid && cvm_smc_replay_ready_c);
            end else if (rob_flush_pulse) begin
              cvm_smc_replay_after_head_q <= 1'b0;
            end
          end else if (cvm_smc_replay_redir_c || (redirect_valid && cvm_smc_replay_ready_c)) begin
            cvm_smc_replay_pend_q       <= 1'b0;
            cvm_smc_replay_after_head_q <= 1'b0;
          end else if (cvm_smc_pre_ret_trig_c && !cvm_smc_replay_pend_q) begin
            if (cvm_smc_head_ret_last_c) begin
              cvm_smc_replay_pend_q <= !(redirect_valid && cvm_smc_replay_ready_c);
            end else begin
              cvm_smc_replay_after_head_q <= 1'b1;
            end
          end else if (rob_retire_ack[0] && desc_is_store[0] && cvm_st0_smc_hit_c) begin
            if (cvm_smc_head_ret_last_c) begin
              cvm_smc_replay_pend_q <= !(redirect_valid && cvm_smc_replay_ready_c);
            end else begin
              cvm_smc_replay_after_head_q <= 1'b1;
            end
          end else if (cvm_active_c &&
                       ((cvm_smc_trig_c && !cvm_smc_pre_ret_trig_c) || cvm_im_dirty_race_c)) begin
            cvm_smc_replay_pend_q <= 1'b1;
          end else if (cvm_smc_replay_pend_q && cvm_smc_replay_ready_c &&
                       !rob_head_valid[0] &&
                       (dbuf_occupancy == {CORE_DBUF_CNT_W{1'b0}}) &&
                       !(CORE_PIPE_RENAME && r1_valid_q[0]) &&
                       !cvm_fq_nonempty_c && !cvm_br_inj_valid_w &&
                       !(|cvm_eff_emit_valid_c) && cvm_cold_idle_c &&
                       !cvm_win_fault_w &&
                       !redirect_valid && !recovering) begin
            cvm_smc_replay_pend_q <= 1'b0;
          end

          // Clear L1I-miss D-clean done latch once beat 0 fires or aborts
          if (!(cvm_active_c || (cvm_st_q == CVM_IC_RSP)) || !cache_en_i || !ic_mem_req_valid_w ||
              (ic_mem_req_valid_w && imem_req_ready && !cvm_im_dclean_hold_w)) begin
            cvm_im_dclean_done_q <= 1'b0;
          end

          // Record nested SMC triggers arriving while FSM is busy
          if ((cvm_smc_st_q != CSMC_IDLE) && cvm_smc_trig_c) begin
            if (cvm_smc_im_active_c) begin
              if (cvm_smc_pend_q) begin
                cvm_smc_pend_all_q <= 1'b1;
              end else begin
                cvm_smc_pend_q         <= 1'b1;
                cvm_smc_pend_all_q     <= cvm_uoc_coh_all_c || cvm_tlb_or_all_inv_c || cvm_uoc_scrub_busy_w;
                cvm_smc_pend_pa0_q     <= {cvm_smc_inv_addr_c[63:6], 6'd0};
                cvm_smc_pend_has_cl1_q <= cvm_uoc_coh_has_cl1_c;
                cvm_smc_pend_pa1_q     <= {cvm_smc_inv_addr_c[63:6], 6'd0} + 64'd64;
              end
            end else if (cvm_smc_st_q == CSMC_WAIT_ST) begin
              if (cvm_uoc_coh_all_c || cvm_uoc_coh_has_cl1_c ||
                  ({cvm_smc_inv_addr_c[63:6], 6'd0} != cvm_smc_pa0_q)) begin
                cvm_smc_all_q <= 1'b1;
              end
            end else begin
              cvm_smc_pend_q     <= 1'b1;
              cvm_smc_pend_all_q <= 1'b1;
            end
          end

          // RTL-P0-3: Escalate to full L1D+L1I/UOC flush if a dirty-L1D L1I refill cannot be held
          if (cvm_im_dirty_race_c) begin
            if (cvm_smc_st_q == CSMC_WAIT_ST) begin
              cvm_smc_all_q <= 1'b1;
            end else if (cvm_smc_st_q != CSMC_IDLE) begin
              cvm_smc_pend_q     <= 1'b1;
              cvm_smc_pend_all_q <= 1'b1;
            end
          end

          unique case (cvm_smc_st_q)
            CSMC_IDLE: begin
              if (cvm_smc_trig_c || cvm_smc_pend_q) begin
                logic both_v, use_pend_v, nxt_all_v;
                both_v     = cvm_smc_trig_c && cvm_smc_pend_q;
                use_pend_v = cvm_smc_pend_q && !cvm_smc_trig_c;
                nxt_all_v  = both_v || cvm_im_dirty_race_c ||
                             (cvm_smc_trig_c && (cvm_uoc_coh_all_c || cvm_tlb_or_all_inv_c || cvm_uoc_scrub_busy_w)) ||
                             (cvm_smc_pend_q && cvm_smc_pend_all_q);
                cvm_smc_all_q      <= nxt_all_v;
                cvm_smc_pa0_q      <= use_pend_v ? cvm_smc_pend_pa0_q : {cvm_smc_inv_addr_c[63:6], 6'd0};
                cvm_smc_has_cl1_q  <= !nxt_all_v && (use_pend_v ? cvm_smc_pend_has_cl1_q : cvm_uoc_coh_has_cl1_c);
                cvm_smc_pa1_q      <= use_pend_v ? cvm_smc_pend_pa1_q : ({cvm_smc_inv_addr_c[63:6], 6'd0} + 64'd64);
                cvm_smc_pend_q     <= 1'b0;
                cvm_smc_pend_all_q <= 1'b0;
                cvm_smc_st_q       <= cache_en_i ? CSMC_WAIT_ST : CSMC_WAIT_UOC;
              end else if (cvm_im_need_dclean_c) begin
                cvm_im_pa_q  <= {ic_mem_req_w.addr[63:6], 6'd0};
                cvm_smc_st_q <= CSMC_IM_WAIT_ST;
              end
            end
            CSMC_WAIT_ST: begin
              if (!cvm_smc_replay_after_head_q && !cvm_st_draining_c && !ep_busy &&
                  !dc_inv_busy_w && !dcache_inv_amo_c && !dcache_flush) begin
                if (cvm_smc_all_q) begin
                  cvm_smc_st_q <= CSMC_DCLEAN_ALL;
                end else if (mosaic_cfg_pkg::mosaic_pa_cacheable(cvm_smc_pa0_q)) begin
                  cvm_smc_st_q <= CSMC_DCLEAN_PA0;
                end else if (cvm_smc_has_cl1_q && mosaic_cfg_pkg::mosaic_pa_cacheable(cvm_smc_pa1_q)) begin
                  cvm_smc_st_q <= CSMC_DCLEAN_PA1;
                end else if (!CORE_L1D_NB_EN || (dmem_ep_inflight_q == 7'd0)) begin
                  cvm_smc_st_q <= CSMC_IINV_PA0;
                end
              end
            end
            CSMC_DCLEAN_PA0: begin
              if (!dc_inv_busy_w && !dcache_inv_amo_c && !dcache_flush) begin
                cvm_smc_st_q <= CSMC_DCLEAN_PA0_W;
              end
            end
            CSMC_DCLEAN_PA0_W: begin
              if (!dc_inv_busy_w && (!CORE_L1D_NB_EN || (dmem_ep_inflight_q == 7'd0))) begin
                if (cvm_smc_all_q) begin
                  cvm_smc_st_q <= CSMC_WAIT_ST;
                end else if (cvm_smc_has_cl1_q && mosaic_cfg_pkg::mosaic_pa_cacheable(cvm_smc_pa1_q)) begin
                  cvm_smc_st_q <= CSMC_DCLEAN_PA1;
                end else begin
                  cvm_smc_st_q <= CSMC_IINV_PA0;
                end
              end
            end
            CSMC_DCLEAN_PA1: begin
              if (!dc_inv_busy_w && !dcache_inv_amo_c && !dcache_flush) begin
                cvm_smc_st_q <= CSMC_DCLEAN_PA1_W;
              end
            end
            CSMC_DCLEAN_PA1_W: begin
              if (!dc_inv_busy_w && (!CORE_L1D_NB_EN || (dmem_ep_inflight_q == 7'd0))) begin
                cvm_smc_st_q <= cvm_smc_all_q ? CSMC_WAIT_ST : CSMC_IINV_PA0;
              end
            end
            CSMC_DCLEAN_ALL: begin
              if (dcache_flush_done && (!CORE_L1D_NB_EN || (dmem_ep_inflight_q == 7'd0))) begin
                cvm_smc_st_q <= CSMC_IINV_ALL;
              end
            end
            CSMC_IINV_PA0: begin
              if (!ic_inv_busy_w && !icache_flush) begin
                if (cvm_smc_all_q) begin
                  cvm_smc_st_q <= CSMC_IINV_ALL;
                end else if (mosaic_cfg_pkg::mosaic_pa_cacheable(cvm_smc_pa0_q)) begin
                  cvm_smc_st_q <= CSMC_IINV_PA0_W;
                end else if (cvm_smc_has_cl1_q && mosaic_cfg_pkg::mosaic_pa_cacheable(cvm_smc_pa1_q)) begin
                  cvm_smc_st_q <= CSMC_IINV_PA1;
                end else begin
                  cvm_smc_st_q <= CSMC_WAIT_UOC;
                end
              end
            end
            CSMC_IINV_PA0_W: begin
              if (!ic_inv_busy_w) begin
                if (cvm_smc_all_q) begin
                  cvm_smc_st_q <= CSMC_IINV_ALL;
                end else if (cvm_smc_has_cl1_q && mosaic_cfg_pkg::mosaic_pa_cacheable(cvm_smc_pa1_q)) begin
                  cvm_smc_st_q <= CSMC_IINV_PA1;
                end else begin
                  cvm_smc_st_q <= CSMC_WAIT_UOC;
                end
              end
            end
            CSMC_IINV_PA1: begin
              if (!ic_inv_busy_w && !icache_flush) begin
                if (cvm_smc_all_q) begin
                  cvm_smc_st_q <= CSMC_IINV_ALL;
                end else if (mosaic_cfg_pkg::mosaic_pa_cacheable(cvm_smc_pa1_q)) begin
                  cvm_smc_st_q <= CSMC_IINV_PA1_W;
                end else begin
                  cvm_smc_st_q <= CSMC_WAIT_UOC;
                end
              end
            end
            CSMC_IINV_PA1_W: begin
              if (!ic_inv_busy_w) begin
                cvm_smc_st_q <= cvm_smc_all_q ? CSMC_IINV_ALL : CSMC_WAIT_UOC;
              end
            end
            CSMC_IINV_ALL: begin
              if (!icache_flush && icache_flush_done) begin
                cvm_smc_st_q <= CSMC_WAIT_UOC;
              end
            end
            CSMC_WAIT_UOC: begin
              if (!cvm_uoc_scrub_busy_w && !cvm_uoc_coh_inv_c) begin
                cvm_smc_st_q <= CSMC_IDLE;
              end
            end
            CSMC_IM_WAIT_ST: begin
              if (!(cvm_active_c || (cvm_st_q == CVM_IC_RSP)) || !cache_en_i) begin
                cvm_smc_st_q <= CSMC_IDLE;
              end else if (!cvm_st_draining_c && !ep_busy && !dc_inv_busy_w && !dcache_inv_amo_c && !dcache_flush) begin
                cvm_smc_st_q <= CSMC_IM_DCLEAN;
              end
            end
            CSMC_IM_DCLEAN: begin
              if (!dc_inv_busy_w && !dcache_inv_amo_c && !dcache_flush) begin
                cvm_smc_st_q <= CSMC_IM_DCLEAN_W;
              end
            end
            CSMC_IM_DCLEAN_W: begin
              if (!dc_inv_busy_w && (!CORE_L1D_NB_EN || (dmem_ep_inflight_q == 7'd0))) begin
                cvm_im_dclean_done_q <= 1'b1;
                cvm_smc_st_q         <= CSMC_IDLE;
              end
            end
            default: cvm_smc_st_q <= CSMC_IDLE;
          endcase
        end
      end

      assign cvm_cold_idle_c = !cvm_fe_in_prog_w && !cvm_fe_drain_busy_w && !cvm_fe_macro_inflight_w;

      // 64-Entry 4-Way Micro-ITLB Combinational Lookups (Stage-1, Anchor Window, RAS Target)
      logic        s1_sitlb_hit_c, s1_sitlb_pmp_c;
      logic [5:0]  s1_sitlb_slot_c;
      logic [43:0] s1_sitlb_ppn_c;
      logic [43:0] s1_eff_ppn_c;
      assign s1_eff_ppn_c = cvm_pg16k_eff_c ? {s1_sitlb_ppn_c[43:2], uoc_s1_pc_q[13:12]} : s1_sitlb_ppn_c;
      logic        win_sitlb_hit_c, win_sitlb_free_c;
      logic [5:0]  win_sitlb_slot_c, win_sitlb_free_slot_c, win_sitlb_repl_slot_c, win_sitlb_eff_slot_c;
      logic [51:0] win_vpage_c;
      assign win_vpage_c = cvm_vpage52(cvm_win_pc_w[63:12], cvm_pg16k_eff_c);

      always_comb begin : comb_cvm_sitlb_s1_win
        logic [51:0] s1_vp_v;
        logic [3:0]  s1_set_v, win_set_v;
        s1_vp_v               = cvm_vpage52(uoc_s1_pc_q[63:12], cvm_pg16k_eff_c);
        s1_set_v              = s1_vp_v[3:0];
        win_set_v             = win_vpage_c[3:0];
        s1_sitlb_hit_c        = 1'b0;
        s1_sitlb_slot_c       = 6'd0;
        s1_sitlb_ppn_c        = 44'd0;
        s1_sitlb_pmp_c        = 1'b0;
        win_sitlb_hit_c       = 1'b0;
        win_sitlb_slot_c      = 6'd0;
        win_sitlb_free_c      = 1'b0;
        win_sitlb_free_slot_c = 6'd0;
        for (int unsigned sw = 0; sw < 4; sw++) begin
          logic [5:0] s1_idx_v, win_idx_v;
          s1_idx_v  = {s1_set_v, 2'(sw)};
          win_idx_v = {win_set_v, 2'(sw)};
          if (cvm_sitlb_v_q[s1_idx_v] && (cvm_sitlb_vpn_q[s1_idx_v] == s1_vp_v[51:4])) begin
            s1_sitlb_hit_c  = 1'b1;
            s1_sitlb_slot_c = s1_idx_v;
            s1_sitlb_ppn_c  = cvm_sitlb_ppn_q[s1_idx_v];
            s1_sitlb_pmp_c  = cvm_sitlb_pmp_uni_q[s1_idx_v];
          end
          if (cvm_sitlb_v_q[win_idx_v] && (cvm_sitlb_vpn_q[win_idx_v] == win_vpage_c[51:4])) begin
            win_sitlb_hit_c  = 1'b1;
            win_sitlb_slot_c = win_idx_v;
          end
          if (!win_sitlb_free_c && !cvm_sitlb_v_q[win_idx_v]) begin
            win_sitlb_free_c      = 1'b1;
            win_sitlb_free_slot_c = win_idx_v;
          end
        end
        win_sitlb_repl_slot_c = {win_set_v, cvm_sitlb_repl_q[win_set_v]};
        win_sitlb_eff_slot_c  = win_sitlb_hit_c ? win_sitlb_slot_c
                              : (win_sitlb_free_c ? win_sitlb_free_slot_c : win_sitlb_repl_slot_c);
      end

      // Stage-2 Authoritative Prediction Signals (declared ahead of S1 RAS bypass)
      logic        s2_live_c;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [63:0] s2_end_last_byte_c;
      /* verilator lint_on UNUSEDSIGNAL */
      logic [51:0] s2_cur_vpage_c;
      logic [5:0]  s2_cur_slot_c;
      logic        s2_span_valid_c;
      logic        s2_same_page_c;
      logic        s2_end_sitlb_hit_c, s2_end_sitlb_pmp_c;
      logic        s2_pages_ok_c;
      logic        s2_pkt_ok_c;
      logic        s2_xpage_16b_ok_c;
      logic        s2_anchor_short_c;
      logic        s2_hit_usable_c;
      logic        s2_trap_or_sys_c;
      logic        s2_hit_good_c;
      logic        s2_is_cond_c, s2_is_uncond_c, s2_is_call_c;
      logic        s2_is_ind_br_c, s2_is_ret_c, s2_is_ind_call_c;
      logic        s2_is_jal_c, s2_is_jalr_c, s2_has_br_c;
      logic        s2_pred_taken_c, s2_pred_bpu_v_c, s2_pred_btb_hit_c;
      logic [63:0] s2_pred_target_c;
      logic [5:0]  s2_bht_idx_c;
      logic        s2_cond_taken_c;
      logic        s2_ret_pred_ok_c, s2_ind_pred_ok_c, s2_jalr_pred_ok_c;
      logic        s2_br_pred_taken_c;
      logic [63:0] s2_true_next_pc_c;
      logic        s2_nxt_sitlb_hit_c, s2_nxt_sitlb_pmp_c;
      logic        s2_fall_sitlb_hit_c, s2_tkn_sitlb_hit_c;
      logic [5:0]  s2_fall_sitlb_slot_c, s2_tkn_sitlb_slot_c;
      logic        s2_next_same_page_c;
      logic        s2_nbtb_exact_c;
      logic        s2_hold_c;

      // Stage-1 RAS top peek (with same-cycle S2 CALL/RET bypass for 0-bubble leaf CALL->RET!)
      logic        s1_ras_v_c;
      logic [63:0] s1_ras_top_pc_c;
      logic        s1_ras_sitlb_hit_c;
      always_comb begin : comb_cvm_s1_ras_peek
        logic        s2_push_v, s2_pop_v;
        logic [4:0]  sp_eff_v;
        logic [51:0] ras_vp_v;
        logic [3:0]  ras_set_v;
        s2_push_v = uoc_s2_valid_q && !uoc_s2_squashed_q && s2_hit_good_c && !s2_hold_c &&
                    (s2_is_call_c || s2_is_ind_call_c);
        s2_pop_v  = uoc_s2_valid_q && !uoc_s2_squashed_q && s2_hit_good_c && !s2_hold_c &&
                    s2_is_ret_c;
        sp_eff_v  = 5'd0;
        if (fe_bpu_en_i && s2_push_v) begin
          s1_ras_v_c      = 1'b1;
          s1_ras_top_pc_c = cvm_uoc_fallthrough_pc_w;
        end else if (fe_bpu_en_i && s2_pop_v) begin
          sp_eff_v        = (fe_sras_sp_q != 5'd0) ? (fe_sras_sp_q - 5'd1) : 5'd0;
          s1_ras_v_c      = (sp_eff_v != 5'd0);
          s1_ras_top_pc_c = (sp_eff_v != 5'd0) ? fe_sras_mem_q[sp_eff_v[3:0] - 4'd1] : 64'd0;
        end else begin
          s1_ras_v_c      = fe_bpu_en_i && (fe_sras_sp_q != 5'd0);
          s1_ras_top_pc_c = (fe_bpu_en_i && (fe_sras_sp_q != 5'd0))
                          ? fe_sras_mem_q[fe_sras_sp_q[3:0] - 4'd1] : 64'd0;
        end
        ras_vp_v           = cvm_vpage52(s1_ras_top_pc_c[63:12], cvm_pg16k_eff_c);
        ras_set_v          = ras_vp_v[3:0];
        s1_ras_sitlb_hit_c = 1'b0;
        for (int unsigned sw = 0; sw < 4; sw++) begin
          logic [5:0] ras_idx_v;
          ras_idx_v = {ras_set_v, 2'(sw)};
          if (cvm_sitlb_v_q[ras_idx_v] && cvm_sitlb_pmp_uni_q[ras_idx_v] &&
              (cvm_sitlb_vpn_q[ras_idx_v] == ras_vp_v[51:4])) begin
            s1_ras_sitlb_hit_c = 1'b1;
          end
        end
      end

      // Stage-1 64-Entry Page-Slot Chimera-NBTB + Guest BHT + RAS Lookup (0 Q-to-A cone!)
      logic [5:0]  s1_nbtb_idx_c;
      logic        s1_nbtb_tag_hit_c;
      logic [2:0]  s1_nbtb_tk_c;
      logic [5:0]  s1_bht_idx_c;
      logic        s1_bht_taken_c;
      logic        s1_nbtb_use_taken_c;
      logic        s1_nbtb_use_ras_c;
      logic        s1_nbtb_dir_ok_c;
      logic        s1_nbtb_hit_c;
      logic [5:0]  s1_nbtb_sel_slot_c;
      logic [13:0] s1_nbtb_sel_lo_c;
      logic [51:0] s1_nbtb_sel_vp_c;
      logic [63:0] s1_nbtb_next_pc_c;
      logic [4:0]  s1_nbtb_next_sp_c;
      logic [7:0]  s1_nbtb_next_us_c;

      assign s1_nbtb_idx_c       = cvm_nbtb_hash(uoc_s1_pc_q[11:0], uoc_s1_sp_q, uoc_s1_ustate_q, s1_sitlb_slot_c);
      assign s1_nbtb_tag_hit_c   = s1_sitlb_hit_c && s1_sitlb_pmp_c && cvm_nbtb_valid_q[s1_nbtb_idx_c] &&
                                   (cvm_nbtb_tag_q[s1_nbtb_idx_c] == {s1_sitlb_slot_c, uoc_s1_pc_q[13:0], uoc_s1_sp_q, uoc_s1_ustate_q});
      assign s1_nbtb_tk_c        = cvm_nbtb_tkind_q[s1_nbtb_idx_c];
      assign s1_bht_idx_c        = cvm_bht_hash(uoc_s1_pc_q[11:0]);
      assign s1_bht_taken_c      = cvm_bht_valid_q[s1_bht_idx_c] ? cvm_bht_cnt_q[s1_bht_idx_c][1] : 1'b0;
      assign s1_nbtb_use_ras_c   = (s1_nbtb_tk_c == 3'd5) && s1_ras_v_c && s1_ras_sitlb_hit_c &&
                                   (!cvm_active_omni_cfg_q[1] || (s1_ras_top_pc_c[15:0] < cvm_pkt_len_eff_c));
      assign s1_nbtb_use_taken_c = (s1_nbtb_tk_c == 3'd2) || (s1_nbtb_tk_c == 3'd3) ||
                                   (s1_nbtb_tk_c == 3'd4) || (s1_nbtb_tk_c == 3'd6) ||
                                   ((s1_nbtb_tk_c == 3'd1) && s1_bht_taken_c);
      assign s1_nbtb_sel_slot_c  = s1_nbtb_use_taken_c ? cvm_nbtb_taken_slot_q[s1_nbtb_idx_c]
                                                       : cvm_nbtb_fall_slot_q[s1_nbtb_idx_c];
      assign s1_nbtb_sel_lo_c    = s1_nbtb_use_taken_c ? cvm_nbtb_taken_lo_q[s1_nbtb_idx_c]
                                                       : cvm_nbtb_fall_lo_q[s1_nbtb_idx_c];
      assign s1_nbtb_sel_vp_c    = {cvm_sitlb_vpn_q[s1_nbtb_sel_slot_c], s1_nbtb_sel_slot_c[5:2]};
      assign s1_nbtb_dir_ok_c    = s1_nbtb_use_ras_c
                                 ? 1'b1
                                 : ((s1_nbtb_tk_c == 3'd5)
                                    ? 1'b0
                                    : (cvm_sitlb_v_q[s1_nbtb_sel_slot_c] && cvm_sitlb_pmp_uni_q[s1_nbtb_sel_slot_c] &&
                                       (s1_nbtb_use_taken_c ? cvm_nbtb_taken_ok_q[s1_nbtb_idx_c]
                                                            : cvm_nbtb_fall_ok_q[s1_nbtb_idx_c])));
      assign s1_nbtb_hit_c       = uoc_stream_en_q && uoc_s1_valid_q && s1_nbtb_tag_hit_c && s1_nbtb_dir_ok_c;
      assign s1_nbtb_next_pc_c   = s1_nbtb_use_ras_c
                                 ? s1_ras_top_pc_c
                                 : (cvm_pg16k_eff_c ? {s1_nbtb_sel_vp_c[49:0], s1_nbtb_sel_lo_c[13:0]}
                                                    : {s1_nbtb_sel_vp_c[51:0], s1_nbtb_sel_lo_c[11:0]});
      assign s1_nbtb_next_sp_c   = cvm_nbtb_sp_exit_q[s1_nbtb_idx_c];
      assign s1_nbtb_next_us_c   = cvm_nbtb_us_exit_q[s1_nbtb_idx_c];

      // Stage-1 UOC + u_fe_pred Lockstep Lookup Mux: Stream Mode vs Initial Cold-to-Warm Anchor Probe
      logic cvm_pipe_live_c;
      assign cvm_pipe_live_c = cvm_active_c && !cvm_redir_valid_c && !rob_flush_pulse &&
                               !cvm_tlb_or_all_inv_c && !cvm_uoc_coh_inv_c && !cvm_smc_hold_fe_c &&
                               !cvm_fault_sent_q && !cvm_uoc_oob_sent_q;

      assign cvm_ext_sync_we_c = cvm_pipe_live_c && !cl2_active_c && !uoc_stream_en_q && !uoc_s2_valid_q &&
                                 !cvm_uoc_miss_v_q && cvm_cold_sync_pend_q && cvm_cold_idle_c;

      assign cvm_anchor_can_probe_c = cvm_pipe_live_c && !ext_admit_hold_i && !cl2_active_c &&
                                      !uoc_stream_en_q && !cvm_stream_exit_redir_q &&
                                      !cvm_cold_jal_rf_q && !cvm_cold_jal_flush_q &&
                                      !uoc_s2_valid_q && (!cvm_uoc_miss_v_q || WARM_ONLY_EN) &&
                                      !cvm_cold_sync_pend_q && !cvm_skip_probe_once_q &&
                                      !cvm_indir_hold_q &&
                                      !(cvm_active_omni_cfg_q[9] && cvm_cold_br_pend_q) &&
                                      (WARM_ONLY_EN || !cvm_fe_stack_rat_en_w || cvm_spec_canon_q) &&
                                      cvm_win_valid_w && !cvm_win_fault_w && cvm_cold_idle_c;

      assign cvm_uoc_lk_valid_c    = uoc_stream_en_q ? (cvm_pipe_live_c && uoc_s1_valid_q) : cvm_anchor_can_probe_c;
      assign cvm_uoc_lk_pc_c       = uoc_stream_en_q ? uoc_s1_pc_q     : cvm_win_pc_w;
      assign cvm_uoc_lk_sp_c       = uoc_stream_en_q ? uoc_s1_sp_q     : cvm_spec_sp_q;
      assign cvm_uoc_lk_ustate_c   = uoc_stream_en_q ? uoc_s1_ustate_q : cvm_spec_ustate_q;
      assign cvm_pred_q_valid_w    = cvm_uoc_lk_valid_c && !s2_hold_c;
      assign cvm_pred_q_pc_w       = cvm_fold_pc(cvm_uoc_lk_pc_c);
      assign cvm_pred_q_is_jmp_w   = uoc_stream_en_q && uoc_s1_valid_q && s1_nbtb_tag_hit_c &&
                                     ((s1_nbtb_tk_c == 3'd4) || (s1_nbtb_tk_c == 3'd6));
      assign cvm_pred_q_s2_valid_w = s2_live_c;
      assign cvm_pred_q_s2_pc_w    = cvm_fold_pc(uoc_s2_pc_q);

      // Stage-2 Verification, Page/Packet Safety, & Authoritative TAGE-L-SC / RAS / iBTB Decision
      assign cvm_uoc_probing_q  = uoc_s2_valid_q && !uoc_s2_squashed_q;
      assign s2_live_c          = cvm_pipe_live_c && cvm_uoc_probing_q;
      assign s2_span_valid_c    = (cvm_uoc_guest_bytes_w != 7'd0) && (cvm_uoc_guest_bytes_w <= 7'd64);
      assign s2_end_last_byte_c = uoc_s2_pc_q + {57'd0, cvm_uoc_guest_bytes_w} - 64'd1;
      assign s2_cur_vpage_c     = uoc_s2_from_stream_q ? cvm_vpage52(uoc_s2_pc_q[63:12], cvm_pg16k_eff_c)
                                                       : win_vpage_c;
      assign s2_cur_slot_c      = uoc_s2_from_stream_q ? uoc_s2_page_slot_q : win_sitlb_eff_slot_c;
      assign s2_same_page_c     = s2_span_valid_c &&
                                  (cvm_vpage52(uoc_s2_pc_q[63:12], cvm_pg16k_eff_c) == s2_cur_vpage_c) &&
                                  (cvm_vpage52(s2_end_last_byte_c[63:12], cvm_pg16k_eff_c) == s2_cur_vpage_c);
      always_comb begin : comb_cvm_sitlb_end_page
        logic [51:0] end_vp_v;
        logic [3:0]  end_set_v;
        end_vp_v           = cvm_vpage52(s2_end_last_byte_c[63:12], cvm_pg16k_eff_c);
        end_set_v          = end_vp_v[3:0];
        s2_end_sitlb_hit_c = 1'b0;
        s2_end_sitlb_pmp_c = 1'b0;
        for (int unsigned sw = 0; sw < 4; sw++) begin
          logic [5:0] end_idx_v;
          end_idx_v = {end_set_v, 2'(sw)};
          if (cvm_sitlb_v_q[end_idx_v] && (cvm_sitlb_vpn_q[end_idx_v] == end_vp_v[51:4])) begin
            s2_end_sitlb_hit_c = 1'b1;
            s2_end_sitlb_pmp_c = cvm_sitlb_pmp_uni_q[end_idx_v];
          end
        end
      end
      assign s2_pages_ok_c      = s2_same_page_c ||
                                  (s2_span_valid_c &&
                                   (cvm_vpage52(uoc_s2_pc_q[63:12], cvm_pg16k_eff_c) == s2_cur_vpage_c) &&
                                   (uoc_s2_from_stream_q || cvm_win_pmp_uni_c) &&
                                   s2_end_sitlb_hit_c && s2_end_sitlb_pmp_c);
      assign s2_pkt_ok_c        = !cvm_active_omni_cfg_q[1] ||
                                  (({1'b0, uoc_s2_pc_q[15:0]} + {10'd0, cvm_uoc_guest_bytes_w}) <=
                                   {1'b0, cvm_pkt_len_eff_c});
      assign s2_xpage_16b_ok_c  = !uoc_s2_from_stream_q && !s2_pages_ok_c && s2_pkt_ok_c &&
                                  (cvm_uoc_guest_bytes_w != 7'd0) && (cvm_uoc_guest_bytes_w <= 7'd16);
      assign s2_anchor_short_c  = s2_xpage_16b_ok_c &&
                                  (!cvm_win_valid_w || ({2'd0, cvm_win_valid_bytes_w} < cvm_uoc_guest_bytes_w));
      assign s2_hit_usable_c    = s2_live_c && cvm_uoc_hit_w && s2_pkt_ok_c &&
                                  (s2_pages_ok_c || (s2_xpage_16b_ok_c && !cvm_win_fault_w));
      assign s2_trap_or_sys_c   = cvm_fe_oob_trap_w || cvm_fe_sys_int_hit_w;
      assign s2_hit_good_c      = s2_hit_usable_c && !s2_anchor_short_c && !s2_trap_or_sys_c;

      assign s2_pred_taken_c    = cvm_s2_pred_held_q ? cvm_s2_pred_taken_q   : fe_pred_taken_w;
      assign s2_pred_bpu_v_c    = cvm_s2_pred_held_q ? cvm_s2_pred_bpu_v_q   : fe_pred_bpu_valid_w;
      assign s2_pred_btb_hit_c  = cvm_s2_pred_held_q ? cvm_s2_pred_btb_hit_q : fe_pred_btb_hit_w;
      assign s2_pred_target_c   = cvm_s2_pred_held_q ? cvm_s2_pred_target_q  : fe_pred_target_w;

      assign s2_is_cond_c       = (cvm_uoc_tail_kind_w == 3'd1);
      assign s2_is_uncond_c     = (cvm_uoc_tail_kind_w == 3'd2);
      assign s2_is_call_c       = (cvm_uoc_tail_kind_w == 3'd3);
      assign s2_is_ind_br_c     = (cvm_uoc_tail_kind_w == 3'd4);
      assign s2_is_ret_c        = (cvm_uoc_tail_kind_w == 3'd5);
      assign s2_is_ind_call_c   = (cvm_uoc_tail_kind_w == 3'd6);
      assign s2_is_jal_c        = s2_is_uncond_c || s2_is_call_c;
      assign s2_is_jalr_c       = s2_is_ind_br_c || s2_is_ret_c || s2_is_ind_call_c;
      assign s2_has_br_c        = s2_is_cond_c || s2_is_jal_c || s2_is_jalr_c;

      assign s2_bht_idx_c       = cvm_bht_hash(uoc_s2_pc_q[11:0]);
      assign s2_cond_taken_c    = (fe_bpu_en_i && s2_pred_bpu_v_c)
                                ? s2_pred_taken_c
                                : (cvm_bht_valid_q[s2_bht_idx_c]
                                   ? cvm_bht_cnt_q[s2_bht_idx_c][1]
                                   : (cvm_uoc_branch_tgt_pc_w <= uoc_s2_pc_q));
      assign s2_ret_pred_ok_c   = fe_bpu_en_i && ((fe_sras_sp_q != 5'd0) || s2_pred_btb_hit_c);
      assign s2_ind_pred_ok_c   = fe_bpu_en_i && s2_pred_btb_hit_c;
      assign s2_jalr_pred_ok_c  = s2_is_ret_c ? s2_ret_pred_ok_c
                                : ((s2_is_ind_br_c || s2_is_ind_call_c) ? s2_ind_pred_ok_c : 1'b0);
      assign s2_br_pred_taken_c = s2_is_jal_c ? 1'b1
                                : (s2_is_cond_c ? s2_cond_taken_c : s2_jalr_pred_ok_c);
      assign s2_true_next_pc_c  = s2_br_pred_taken_c
                                ? (s2_is_jalr_c
                                   ? ((s2_is_ret_c && (fe_sras_sp_q != 5'd0))
                                      ? fe_sras_mem_q[fe_sras_sp_q[3:0] - 4'd1]
                                      : s2_pred_target_c)
                                   : cvm_uoc_branch_tgt_pc_w)
                                : cvm_uoc_fallthrough_pc_w;

      // 64-entry 4-way Micro-ITLB lookup for next-PC, fallthrough-PC, and taken-PC (cross-page II=1 streaming!)
      always_comb begin : comb_cvm_sitlb_s2
        logic [51:0] nxt_vp_v, fall_vp_v, tkn_vp_v, tkn_hi52_v;
        logic [3:0]  nxt_set_v, fall_set_v, tkn_set_v;
        logic        win_ins_ok_v, win_evict_v;
        nxt_vp_v             = cvm_vpage52(s2_true_next_pc_c[63:12], cvm_pg16k_eff_c);
        fall_vp_v            = cvm_vpage52(cvm_uoc_fallthrough_pc_w[63:12], cvm_pg16k_eff_c);
        tkn_hi52_v           = s2_is_jalr_c ? s2_true_next_pc_c[63:12] : cvm_uoc_branch_tgt_pc_w[63:12];
        tkn_vp_v             = cvm_vpage52(tkn_hi52_v, cvm_pg16k_eff_c);
        nxt_set_v            = nxt_vp_v[3:0];
        fall_set_v           = fall_vp_v[3:0];
        tkn_set_v            = tkn_vp_v[3:0];
        win_ins_ok_v         = !uoc_s2_from_stream_q && s2_pages_ok_c;
        win_evict_v          = win_ins_ok_v && !win_sitlb_hit_c && !win_sitlb_free_c;
        s2_nxt_sitlb_hit_c   = 1'b0;
        s2_nxt_sitlb_pmp_c   = 1'b0;
        s2_fall_sitlb_hit_c  = 1'b0;
        s2_fall_sitlb_slot_c = 6'd0;
        s2_tkn_sitlb_hit_c   = 1'b0;
        s2_tkn_sitlb_slot_c  = 6'd0;
        for (int unsigned sw = 0; sw < 4; sw++) begin
          logic [5:0] nxt_idx_v, fall_idx_v, tkn_idx_v;
          nxt_idx_v  = {nxt_set_v, 2'(sw)};
          fall_idx_v = {fall_set_v, 2'(sw)};
          tkn_idx_v  = {tkn_set_v, 2'(sw)};
          if (!(win_evict_v && (nxt_idx_v == win_sitlb_repl_slot_c)) &&
              cvm_sitlb_v_q[nxt_idx_v] && (cvm_sitlb_vpn_q[nxt_idx_v] == nxt_vp_v[51:4])) begin
            s2_nxt_sitlb_hit_c = 1'b1;
            s2_nxt_sitlb_pmp_c = cvm_sitlb_pmp_uni_q[nxt_idx_v];
          end
          if (!(win_evict_v && (fall_idx_v == win_sitlb_repl_slot_c)) &&
              cvm_sitlb_v_q[fall_idx_v] && cvm_sitlb_pmp_uni_q[fall_idx_v] &&
              (cvm_sitlb_vpn_q[fall_idx_v] == fall_vp_v[51:4])) begin
            s2_fall_sitlb_hit_c  = 1'b1;
            s2_fall_sitlb_slot_c = fall_idx_v;
          end
          if (!(win_evict_v && (tkn_idx_v == win_sitlb_repl_slot_c)) &&
              cvm_sitlb_v_q[tkn_idx_v] && cvm_sitlb_pmp_uni_q[tkn_idx_v] &&
              (cvm_sitlb_vpn_q[tkn_idx_v] == tkn_vp_v[51:4])) begin
            s2_tkn_sitlb_hit_c  = 1'b1;
            s2_tkn_sitlb_slot_c = tkn_idx_v;
          end
        end
        if (win_ins_ok_v && (nxt_vp_v == s2_cur_vpage_c)) begin
          s2_nxt_sitlb_hit_c = 1'b1;
          s2_nxt_sitlb_pmp_c = cvm_win_pmp_uni_c;
        end
        if (win_ins_ok_v && cvm_win_pmp_uni_c && (fall_vp_v == s2_cur_vpage_c)) begin
          s2_fall_sitlb_hit_c  = 1'b1;
          s2_fall_sitlb_slot_c = s2_cur_slot_c;
        end
        if (win_ins_ok_v && cvm_win_pmp_uni_c && (tkn_vp_v == s2_cur_vpage_c)) begin
          s2_tkn_sitlb_hit_c  = 1'b1;
          s2_tkn_sitlb_slot_c = s2_cur_slot_c;
        end
      end

      assign s2_next_same_page_c = (!s2_is_jalr_c || s2_jalr_pred_ok_c) &&
                                   s2_nxt_sitlb_hit_c && s2_nxt_sitlb_pmp_c &&
                                   (!cvm_active_omni_cfg_q[1] || (s2_true_next_pc_c[15:0] < cvm_pkt_len_eff_c));
      assign s2_nbtb_exact_c    = uoc_s2_nbtb_hit_q &&
                                  (uoc_s2_nbtb_next_pc_q     == s2_true_next_pc_c) &&
                                  (uoc_s2_nbtb_next_sp_q     == cvm_uoc_sp_exit_w) &&
                                  (uoc_s2_nbtb_next_ustate_q == cvm_uoc_ustate_exit_w);

      assign cvm_uoc_need_more_c  = cvm_uoc_need_more_q;
      assign cvm_uoc_wait_bytes_c = uoc_s2_valid_q &&
                                    (uoc_s2_squashed_q ||
                                     (cvm_uoc_hit_w && (!s2_hit_usable_c || s2_anchor_short_c)));
      assign s2_hold_c            = s2_hit_usable_c && (s2_anchor_short_c || !cvm_br_emit_ready_w);
      assign cvm_uoc_lk_hold_c    = s2_hold_c;
      assign cvm_fe_out_ready_c   = (cvm_cold_jal_rf_q || cvm_cold_jal_flush_q)
                                  ? 1'b0
                                  : ((uoc_s2_valid_q && (uoc_s2_squashed_q || (cvm_uoc_hit_w && !s2_hit_usable_c)))
                                     ? 1'b1
                                     : (cvm_br_emit_ready_w && !cvm_uoc_wait_bytes_c &&
                                        (uoc_stream_en_q || !cvm_win_fault_w || cvm_fe_drain_busy_w)));

      // Consume raw bytes from u_cvm_fetch ONLY on cross-page <=16B anchor hits (same-page enters stream mode!)
      assign cvm_uoc_cons_valid_c = s2_hit_usable_c && s2_xpage_16b_ok_c && !s2_anchor_short_c &&
                                    cvm_br_emit_ready_w && !cvm_fe_oob_trap_w;
      assign cvm_uoc_cons_bytes_c = cvm_uoc_cons_valid_c ? cvm_uoc_guest_bytes_w[4:0] : 5'd0;

      assign cvm_eff_cons_valid_c = cvm_uoc_cons_valid_c || cvm_fe_cons_valid_w;
      assign cvm_eff_cons_bytes_c = cvm_uoc_cons_valid_c ? cvm_uoc_cons_bytes_c : cvm_fe_cons_bytes_w;

      // Exact Wasm wcf branch-fence detector (stalls ONLY cold wcf_kind>=5 while an older branch is unresolved/misp)
      always_comb begin : comb_cvm_bot_unres_or_misp
        cvm_bot_unres_or_misp_c = 1'b0;
        if (bot_cnt_q != {CORE_BOT_CNT_W{1'b0}}) begin
          for (int unsigned bi = 0; bi < CORE_BOT_N; bi++) begin
            if (({1'b0, CORE_BOT_W'(CORE_BOT_W'(bi) - bot_head_q)} < bot_cnt_q) &&
                (!bot_res_valid_q[bi] || (bot_misp_q[bi] && !bot_recovered_q[bi]))) begin
              cvm_bot_unres_or_misp_c = 1'b1;
            end
          end
        end
      end

      always_comb begin : comb_cvm_cold_br_set
        logic [5:0] el_op_v;
        logic       el_rd_nz_v, el_f1_v;
        el_op_v            = 6'd0;
        el_rd_nz_v         = 1'b0;
        el_f1_v            = 1'b0;
        cvm_cold_br_set_c  = 1'b0;
        cvm_indir_set_c    = 1'b0;
        cvm_wcf_emit_br_c  = 1'b0;
        cvm_cold_has_jal_c = 1'b0;
        cvm_cold_jal_tgt_c = 64'd0;
        cvm_cold_is_call_c = 1'b0;
        cvm_cold_is_ret_c  = 1'b0;
        for (int unsigned el = 0; el < CVM_EMIT_W; el++) begin
          if (cvm_eff_emit_valid_c[el] && (cvm_emit_class_w[el*3 +: 3] == 3'd1)) begin
            el_op_v    = cvm_emit_op_w[el*6 +: 6];
            el_rd_nz_v = (cvm_emit_rd_w[el*6 +: 6] != 6'd0);
            el_f1_v    = cvm_emit_flag1_w[el];
            cvm_wcf_emit_br_c = 1'b1;
            if (cvm_active_omni_cfg_q[9] && !s2_hit_good_c) begin
              cvm_cold_br_set_c = 1'b1;
            end
            if (!s2_hit_good_c) begin
              if (el_op_v == 6'd4) begin
                cvm_cold_has_jal_c = 1'b1;
                cvm_cold_jal_tgt_c = cvm_emit_imm_w[el*64 +: 64];
                if (el_rd_nz_v || el_f1_v) cvm_cold_is_call_c = 1'b1;
              end else if (el_op_v == 6'd5) begin
                if (el_rd_nz_v)    cvm_cold_is_call_c = 1'b1;
                else if (el_f1_v)  cvm_cold_is_ret_c  = 1'b1;
              end
            end
          end
        end
        // Zero-drain on warm predicted JALR (RAS/ITTAGE) AND on cold JAL / cold RAS-predicted RET!
        if (s2_hit_good_c) begin
          if (s2_is_jalr_c && !s2_jalr_pred_ok_c) begin
            cvm_indir_set_c = 1'b1;
          end
        end else begin
          for (int unsigned el = 0; el < CVM_EMIT_W; el++) begin
            if (cvm_eff_emit_valid_c[el] && (cvm_emit_class_w[el*3 +: 3] == 3'd1) &&
                (cvm_emit_op_w[el*6 +: 6] == 6'd5) &&
                !(cvm_cold_is_ret_c && !cvm_active_omni_cfg_q[9] && fe_bpu_en_i && (fe_sras_sp_q != 5'd0))) begin
              cvm_indir_set_c = 1'b1;
            end
          end
          if (cvm_active_omni_cfg_q[9] && cvm_cold_has_jal_c) begin
            cvm_indir_set_c = 1'b1;
          end
        end
      end

      assign cvm_cold_ret_pred_ok_c     = !s2_hit_good_c && cvm_cold_is_ret_c &&
                                          !cvm_active_omni_cfg_q[9] && fe_bpu_en_i && (fe_sras_sp_q != 5'd0);
      assign cvm_cold_zero_drain_fire_c = !uoc_stream_en_q && !s2_hit_good_c && !cvm_active_omni_cfg_q[9] &&
                                          (cvm_cold_has_jal_c || cvm_cold_ret_pred_ok_c) &&
                                          cvm_br_emit_ready_w && !cvm_uoc_wait_bytes_c;
      assign cvm_cold_zero_drain_pc_c   = cvm_cold_has_jal_c
                                        ? cvm_cold_jal_tgt_c
                                        : fe_sras_mem_q[fe_sras_sp_q[3:0] - 4'd1];
      assign cvm_wcf_br_pend_c          = cvm_active_omni_cfg_q[10] &&
                                          (cvm_wcf_emit_br_c || cvm_br_inj_valid_w || cvm_fq_nonempty_c ||
                                           (fe_pf_cnt_q != {FE_PFIFO_CNT_W{1'b0}}) || cvm_bot_unres_or_misp_c);

      assign cvm_fe_fetch_valid_c = !WARM_ONLY_EN && cvm_uoc_miss_v_q && !cl2_active_c && !uoc_stream_en_q && !uoc_s2_valid_q &&
                                    !cvm_stream_exit_redir_q && !cvm_cold_jal_rf_q && !cvm_cold_jal_flush_q &&
                                    !cvm_uoc_auto_rf_fired_w && (!cvm_fe_drain_busy_w || cvm_fe_in_prog_w) &&
                                    (!ext_admit_hold_i || cvm_fe_macro_inflight_w) &&
                                    cvm_win_valid_w && !cvm_win_fault_w &&
                                    !cvm_redir_valid_c && !rob_flush_pulse && !cvm_smc_hold_fe_c &&
                                    !cvm_fault_sent_q && !cvm_uoc_oob_sent_q &&
                                    !cvm_fe_trap_valid_w && !cvm_indir_hold_q &&
                                    !(cvm_active_omni_cfg_q[9] && cvm_cold_br_pend_q) &&
                                    !(cvm_cold_sb_done_q && (cvm_cold_idle_c || !cvm_fe_in_prog_w));
      assign cvm_af_hold_open_c   = cvm_uoc_miss_v_q && !cvm_cold_sb_done_q && !cvm_win_fault_w &&
                                    (cvm_win_valid_w || (cvm_st_q != CVM_IDLE) || cvm_l1i_req_valid_w);

      assign cvm_eff_emit_valid_c = (cvm_uoc_wait_bytes_c || cvm_cold_jal_rf_q || cvm_cold_jal_flush_q)
                                  ? {CVM_EMIT_W{1'b0}} : cvm_emit_valid_w;
      assign cvm_eff_sys_int_c    = (cvm_uoc_wait_bytes_c || cvm_cold_jal_rf_q || cvm_cold_jal_flush_q)
                                  ? {CVM_EMIT_W{1'b0}} : cvm_emit_sys_int_w;
      assign cvm_eff_trap_valid_c = !(cvm_uoc_wait_bytes_c || cvm_cold_jal_rf_q || cvm_cold_jal_flush_q) &&
                                    !(uoc_s2_valid_q && uoc_s2_squashed_q) &&
                                    !(uoc_s2_valid_q && !s2_hit_usable_c && cvm_fe_oob_trap_w) &&
                                    cvm_fe_trap_valid_w;

      // Exact warm/cold branch PC adjustment (`end_pc - 4`) + BPU/RAS/iBTB prediction injection
      always_comb begin : comb_cvm_bridge_pc_and_pred
        for (int unsigned el = 0; el < CVM_EMIT_W; el++) begin
          logic [3:0] el_glen_v;
          el_glen_v = (cvm_emit_glen_w[el*4 +: 4] != 4'd0) ? cvm_emit_glen_w[el*4 +: 4] : 4'd4;
          if (s2_hit_good_c && cvm_eff_emit_valid_c[el] && (cvm_emit_class_w[el*3 +: 3] == 3'd1)) begin
            cvm_bridge_pc_c[el*64 +: 64] = cvm_uoc_fallthrough_pc_w - 64'd4;
          end else if (!s2_hit_good_c && cvm_eff_emit_valid_c[el] && (cvm_emit_class_w[el*3 +: 3] == 3'd1)) begin
            cvm_bridge_pc_c[el*64 +: 64] = cvm_emit_pc_w[el*64 +: 64] + {60'd0, el_glen_v} - 64'd4;
          end else begin
            cvm_bridge_pc_c[el*64 +: 64] = cvm_emit_pc_w[el*64 +: 64];
          end
        end
        cvm_inj_pred_taken_w  = {CORE_DECODE_W{1'b0}};
        cvm_inj_pred_target_w = {(CORE_DECODE_W*CORE_XLEN){1'b0}};
        cvm_inj_is_call_w     = {CORE_DECODE_W{1'b0}};
        cvm_inj_is_ret_w      = {CORE_DECODE_W{1'b0}};
        cvm_inj_bpu_pc21_w    = cvm_adapt_bpu_pc_c[2:1];
        cvm_spec_br_valid_w   = 1'b0;
        cvm_spec_br_taken_w   = 1'b0;
        cvm_sras_push_w       = 1'b0;
        cvm_sras_pop_w        = 1'b0;
        cvm_sras_link_w       = {CORE_XLEN{1'b0}};
        if (cvm_active_c && !chimera_inj_en_i && !cvm_send_fault_c) begin
          for (int unsigned gl = 0; gl < CORE_DECODE_W; gl++) begin
            if ((gl < int'(iq_push_count)) && iq_in_ctl[gl].valid && !iq_in_ctl[gl].illegal &&
                (iq_in_ctl[gl].is_branch || iq_in_ctl[gl].is_jal || iq_in_ctl[gl].is_jalr)) begin
              if (cvm_adapt_has_br_c) begin
                cvm_inj_pred_taken_w[gl]                         = cvm_adapt_pred_t_c;
                cvm_inj_pred_target_w[gl*CORE_XLEN +: CORE_XLEN] = cvm_adapt_pred_pc_c;
              end
              cvm_inj_is_call_w[gl] = cvm_adapt_is_call_c;
              cvm_inj_is_ret_w[gl]  = cvm_adapt_is_ret_c;
              if (!dbuf_purge && iq_push_valid) begin
                if (iq_in_ctl[gl].is_branch && !cvm_spec_br_valid_w) begin
                  cvm_spec_br_valid_w = 1'b1;
                  cvm_spec_br_taken_w = cvm_adapt_has_br_c ? cvm_adapt_pred_t_c : 1'b0;
                end
                if (cvm_adapt_is_call_c && !cvm_sras_push_w && !cvm_sras_pop_w) begin
                  cvm_sras_push_w = 1'b1;
                  cvm_sras_link_w = iq_in_pc[gl] + CORE_XLEN'(iq_in_len[gl]);
                end else if (cvm_adapt_is_ret_c && !cvm_sras_push_w && !cvm_sras_pop_w) begin
                  cvm_sras_pop_w  = 1'b1;
                end
              end
            end
          end
        end
      end

      // Guest branch FE_PFIFO -> BOT checkpoint sidecar & 64-entry Guest BHT training
      logic [5:0]  cvm_enq_bht_idx_c;
      logic [4:0]  cvm_enq_post_sp_c;
      logic [7:0]  cvm_enq_post_us_c;
      logic [63:0] cvm_enq_bpu_pc_c;
      logic [12:0] cvm_enq_ent_meta_c;
      logic        cvm_enq_canon_c;
      assign cvm_enq_bht_idx_c  = s2_hit_good_c ? s2_bht_idx_c          : cvm_bht_hash(cvm_emit_pc_w[11:0]);
      assign cvm_enq_post_sp_c  = s2_hit_good_c ? cvm_uoc_sp_exit_w     : cvm_fe_sp_depth_w;
      assign cvm_enq_post_us_c  = s2_hit_good_c ? cvm_uoc_ustate_exit_w : cvm_uoc_alt_meta_w[36:29];
      assign cvm_enq_bpu_pc_c   = cvm_fold_pc(s2_hit_good_c ? uoc_s2_pc_q : cvm_emit_pc_w[63:0]);
      assign cvm_enq_ent_meta_c = s2_hit_good_c
                                ? {uoc_s2_ustate_q, uoc_s2_sp_q}
                                : {cvm_uoc_alt_meta_w[50:43], cvm_uoc_alt_meta_w[42:38]};
      assign cvm_enq_canon_c    = s2_hit_good_c || cvm_spec_canon_q;

      // Direct-stream 64-entry 4-way Micro-ITLB hit checks for br_rec_tgt_c, cvm_cold_zero_drain_pc_c, and cvm_cold_jal_tgt_q
      logic cvm_br_rec_sitlb_ok_c, cvm_czd_sitlb_ok_c, cvm_cjal_sitlb_ok_c;
      always_comb begin : comb_cvm_reentry_sitlb
        logic [51:0] br_vp_v, czd_vp_v, cjal_vp_v;
        logic [3:0]  br_set_v, czd_set_v, cjal_set_v;
        br_vp_v   = cvm_vpage52(br_rec_tgt_c[63:12], cvm_pg16k_eff_c);
        czd_vp_v  = cvm_vpage52(cvm_cold_zero_drain_pc_c[63:12], cvm_pg16k_eff_c);
        cjal_vp_v = cvm_vpage52(cvm_cold_jal_tgt_q[63:12], cvm_pg16k_eff_c);
        br_set_v   = br_vp_v[3:0];
        czd_set_v  = czd_vp_v[3:0];
        cjal_set_v = cjal_vp_v[3:0];
        cvm_br_rec_sitlb_ok_c = 1'b0;
        cvm_czd_sitlb_ok_c    = 1'b0;
        cvm_cjal_sitlb_ok_c   = 1'b0;
        for (int unsigned sw = 0; sw < 4; sw++) begin
          logic [5:0] br_idx_v, czd_idx_v, cjal_idx_v;
          br_idx_v   = {br_set_v, 2'(sw)};
          czd_idx_v  = {czd_set_v, 2'(sw)};
          cjal_idx_v = {cjal_set_v, 2'(sw)};
          if (cvm_sitlb_v_q[br_idx_v] && cvm_sitlb_pmp_uni_q[br_idx_v] &&
              (cvm_sitlb_vpn_q[br_idx_v] == br_vp_v[51:4]))   cvm_br_rec_sitlb_ok_c = 1'b1;
          if (cvm_sitlb_v_q[czd_idx_v] && cvm_sitlb_pmp_uni_q[czd_idx_v] &&
              (cvm_sitlb_vpn_q[czd_idx_v] == czd_vp_v[51:4]))  cvm_czd_sitlb_ok_c    = 1'b1;
          if (cvm_sitlb_v_q[cjal_idx_v] && cvm_sitlb_pmp_uni_q[cjal_idx_v] &&
              (cvm_sitlb_vpn_q[cjal_idx_v] == cjal_vp_v[51:4])) cvm_cjal_sitlb_ok_c   = 1'b1;
        end
      end

      always_ff @(posedge clk) begin : ff_cvm_bht_and_bot_meta
        if (rst || !fe_bpu_en_i) begin
          cvm_bht_valid_q     <= 64'd0;
          cvm_bht_cnt_q       <= '0;
          cvm_pf_is_cvm_q     <= {FE_PFIFO_N{1'b0}};
          cvm_pf_meta_q       <= '0;
          cvm_bot_is_cvm_q    <= {CORE_BOT_N{1'b0}};
          cvm_bot_meta_q      <= '0;
          for (int unsigned pi = 0; pi < FE_PFIFO_N; pi++) begin
            cvm_pf_bpu_pc_q[pi] <= {CORE_XLEN{1'b0}};
          end
          for (int unsigned bi = 0; bi < CORE_BOT_N; bi++) begin
            cvm_bot_bpu_pc_q[bi] <= {CORE_XLEN{1'b0}};
          end
          cvm_ret_misp_v_q    <= 1'b0;
          cvm_ret_misp_meta_q <= 13'd0;
        end else begin
          if (cvm_fe_decode_epoch_w != cvm_prev_epoch_q) begin
            cvm_bht_valid_q <= 64'd0;
            cvm_bht_cnt_q   <= '0;
          end else begin
            if (cvm_uoc_auto_rf_fired_w && cvm_uoc_alt_meta_w[15]) begin
              logic [5:0] rf_bidx_v;
              rf_bidx_v = cvm_uoc_alt_meta_w[13:8];
              if (!cvm_bht_valid_q[rf_bidx_v]) begin
                cvm_bht_valid_q[rf_bidx_v] <= 1'b1;
                cvm_bht_cnt_q[rf_bidx_v]   <= cvm_uoc_alt_meta_w[14] ? 2'b10 : 2'b01;
              end
            end
            // Sync fast S1 BHT toward authoritative S2 TAGE-L-SC prediction when TAGE overrides
            if (uoc_s2_valid_q && !uoc_s2_squashed_q && s2_hit_good_c && !s2_hold_c &&
                s2_is_cond_c && s2_pred_bpu_v_c &&
                (!cvm_bht_valid_q[s2_bht_idx_c] || (cvm_bht_cnt_q[s2_bht_idx_c][1] != s2_pred_taken_c))) begin
              cvm_bht_valid_q[s2_bht_idx_c] <= 1'b1;
              cvm_bht_cnt_q[s2_bht_idx_c]   <= s2_pred_taken_c ? 2'b10 : 2'b01;
            end
            if (!rob_flush_pulse) begin
              for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
                logic [CORE_BOT_W-1:0] cb_t_v;
                cb_t_v = fe_rob_bot_idx_q[c_redir_idx[c]];
                if (c_redir_valid[c] && !redirect_valid &&
                    !(br_rec_fire_c && CoreRobIsYounger(c_redir_idx[c], rob_head_index[0], br_rec_keep_cnt_c)) &&
                    fe_rob_is_ctrl_q[c_redir_idx[c]] &&
                    (rob_slot_gen_q[c_redir_idx[c]] == c_redir_gen[c]) &&
                    !bot_res_valid_q[cb_t_v] && cvm_bot_is_cvm_q[cb_t_v] && bot_is_branch_q[cb_t_v]) begin
                  logic [5:0] tb_idx_v;
                  logic [1:0] tb_old_v;
                  tb_idx_v = cvm_bot_meta_q[cb_t_v][18:13];
                  tb_old_v = cvm_bht_valid_q[tb_idx_v]
                           ? cvm_bht_cnt_q[tb_idx_v]
                           : (bot_pred_taken_q[cb_t_v] ? 2'b10 : 2'b01);
                  cvm_bht_valid_q[tb_idx_v] <= 1'b1;
                  if (c_redir_taken[c]) begin
                    cvm_bht_cnt_q[tb_idx_v] <= (tb_old_v == 2'b11) ? 2'b11 : (tb_old_v + 2'b01);
                  end else begin
                    cvm_bht_cnt_q[tb_idx_v] <= (tb_old_v == 2'b00) ? 2'b00 : (tb_old_v - 2'b01);
                  end
                end
              end
            end
          end

          if (rob_flush_pulse) begin
            cvm_bot_is_cvm_q <= {CORE_BOT_N{1'b0}};
            cvm_ret_misp_v_q <= 1'b0;
          end else begin
            for (int unsigned l = 0; l < CORE_RET_N; l++) begin
              if (rob_retire_ack[l] && !trap_decision) begin
                logic [CORE_IDX_W-1:0] rslot_m_v;
                logic [CORE_BOT_W-1:0] rb_m_v;
                rslot_m_v = rob_head_index[l];
                rb_m_v    = fe_rob_bot_idx_q[rslot_m_v];
                if (fe_rob_is_ctrl_q[rslot_m_v] && bot_misp_q[rb_m_v] && !bot_recovered_q[rb_m_v] &&
                    cvm_bot_is_cvm_q[rb_m_v]) begin
                  cvm_ret_misp_v_q    <= 1'b1;
                  cvm_ret_misp_meta_q <= cvm_bot_meta_q[rb_m_v][12:0];
                end
                if (fe_rob_is_ctrl_q[rslot_m_v]) begin
                  cvm_bot_is_cvm_q[rb_m_v] <= 1'b0;
                end
              end
            end
          end

          for (int unsigned s = 0; s < CORE_BOT_N; s++) begin
            logic [CORE_BOT_W-1:0] bw_off_m_v;
            bw_off_m_v = CORE_BOT_W'(s) - bot_tail_q;
            if ((int'(bw_off_m_v) < int'(bot_alloc_n_c)) && (int'(bw_off_m_v) < CORE_ALLOC_N)) begin
              logic [BOT_ENQ_W-1:0]      bi_m_v;
              logic [FE_PFIFO_PTR_W-1:0] rp_m_v;
              bi_m_v = (CORE_ALLOC_N > 1) ? bw_off_m_v[BOT_ENQ_W-1:0] : {BOT_ENQ_W{1'b0}};
              rp_m_v = (fe_pf_head_q + FE_PFIFO_PTR_W'(bi_m_v)) & FE_PFIFO_PTR_W'(FE_PFIFO_N - 1);
              cvm_bot_is_cvm_q[s] <= cvm_pf_is_cvm_q[rp_m_v];
              cvm_bot_meta_q[s]   <= cvm_pf_meta_q[rp_m_v];
              cvm_bot_bpu_pc_q[s] <= cvm_pf_bpu_pc_q[rp_m_v];
            end
          end

          if (!dbuf_purge && iq_push_valid) begin
            for (int unsigned s = 0; s < FE_PFIFO_N; s++) begin
              logic [FE_PFIFO_PTR_W-1:0] pf_woff_m_v;
              pf_woff_m_v = (FE_PFIFO_PTR_W'(s) - fe_pf_tail_q) & FE_PFIFO_PTR_W'(FE_PFIFO_N - 1);
              if ((int'(pf_woff_m_v) < int'(fe_pf_enq_n_c)) && (int'(pf_woff_m_v) < FE_PF_WR_MAX)) begin
                cvm_pf_is_cvm_q[s] <= cvm_active_c && !chimera_inj_en_i;
                cvm_pf_meta_q[s]   <= cvm_adapt_pf_meta_c;
                cvm_pf_bpu_pc_q[s] <= cvm_adapt_bpu_pc_c;
              end
            end
          end
        end
      end

      always_ff @(posedge clk) begin : ff_cvm_omni_and_uoc
        if (rst) begin
          cvm_staged_omni_cfg_q     <= 32'd0;
          cvm_staged_pkt_len_q      <= 16'd0;
          cvm_staged_vreg_base_pa_q <= 64'd0;
          cvm_staged_lm_guard_sw3_q <= 1'b0;
          cvm_staged_lm_guard_cap_q <= 1'b0;
          cvm_b_lm_guard_q          <= {CVM_NBANKS{1'b0}};
          for (int unsigned bi = 0; bi < CVM_NBANKS; bi++) begin
            cvm_b_active_omni_cfg_q[bi] <= 32'd0;
            cvm_b_pkt_len_q[bi]         <= 16'd0;
            cvm_b_vreg_base_pa_q[bi]    <= 64'd0;
          end
          cvm_prev_epoch_q          <= 8'd0;
          cvm_uoc_ppn_v_q           <= 16'd0;
          cvm_uoc_ppn_bloom_q       <= 512'd0;
          cvm_hi_ppn_pend_q         <= 1'b0;
          cvm_hi_ppn_q              <= 44'd0;
          cvm_ic_ppn_pend_q         <= 1'b0;
          cvm_ic_ppn_q              <= 44'd0;
          cvm_ic_cl_mask_q          <= 64'd0;
          for (int unsigned pi = 0; pi < 16; pi++) begin
            cvm_uoc_ppn_q[pi]   <= 44'd0;
            cvm_uoc_cline_q[pi] <= 64'd0;
          end
          cvm_sitlb_v_q             <= 64'd0;
          cvm_sitlb_pmp_uni_q       <= 64'd0;
          cvm_sitlb_repl_q          <= '0;
          cvm_sitlb_evict_ctr_q     <= 32'd0;
          for (int unsigned si = 0; si < 64; si++) begin
            cvm_sitlb_vpn_q[si] <= 48'd0;
            cvm_sitlb_ppn_q[si] <= 44'd0;
          end
          cvm_spec_sp_q             <= 5'd0;
          cvm_spec_ustate_q         <= 8'd0;
          cvm_spec_canon_q          <= 1'b1;
          cvm_cold_sync_pend_q      <= 1'b0;
          cvm_nbtb_valid_q          <= 64'd0;
          cvm_nbtb_tag_q            <= '0;
          cvm_nbtb_tkind_q          <= '0;
          cvm_nbtb_fall_slot_q      <= '0;
          cvm_nbtb_fall_lo_q        <= '0;
          cvm_nbtb_taken_slot_q     <= '0;
          cvm_nbtb_taken_lo_q       <= '0;
          cvm_nbtb_fall_ok_q        <= 64'd0;
          cvm_nbtb_taken_ok_q       <= 64'd0;
          cvm_nbtb_sp_exit_q        <= '0;
          cvm_nbtb_us_exit_q        <= '0;
          uoc_stream_en_q           <= 1'b0;
          uoc_s1_valid_q            <= 1'b0;
          uoc_s1_pc_q               <= 64'd0;
          uoc_s1_sp_q               <= 5'd0;
          uoc_s1_ustate_q           <= 8'd0;
          uoc_s2_valid_q            <= 1'b0;
          uoc_s2_squashed_q         <= 1'b0;
          uoc_s2_from_stream_q      <= 1'b0;
          uoc_s2_pc_q               <= 64'd0;
          uoc_s2_sp_q               <= 5'd0;
          uoc_s2_ustate_q           <= 8'd0;
          uoc_s2_page_slot_q        <= 6'd0;
          uoc_s2_ppn_q              <= 44'd0;
          uoc_s2_nbtb_hit_q         <= 1'b0;
          uoc_s2_nbtb_next_pc_q     <= 64'd0;
          uoc_s2_nbtb_next_sp_q     <= 5'd0;
          uoc_s2_nbtb_next_ustate_q <= 8'd0;
          cvm_s2_pred_held_q        <= 1'b0;
          cvm_s2_pred_taken_q       <= 1'b0;
          cvm_s2_pred_bpu_v_q       <= 1'b0;
          cvm_s2_pred_btb_hit_q     <= 1'b0;
          cvm_s2_pred_target_q      <= 64'd0;
          cl2_st_q                  <= CL2_IDLE;
          cl2_from_stream_q         <= 1'b0;
          cl2_pc_q                  <= 64'd0;
          cl2_ppn_q                 <= 44'd0;
          cl2_sp_q                  <= 5'd0;
          cl2_ustate_q              <= 8'd0;
          cvm_stream_exit_redir_q   <= 1'b0;
          cvm_stream_exit_pc_q      <= 64'd0;
          cvm_cold_jal_rf_q         <= 1'b0;
          cvm_cold_jal_flush_q      <= 1'b0;
          cvm_cold_jal_tgt_q        <= 64'd0;
          cvm_cold_jal_redir_sent_q <= 1'b0;
          cvm_skip_probe_once_q     <= 1'b0;
          cvm_uoc_need_more_q       <= 1'b0;
          cvm_uoc_miss_v_q          <= 1'b0;
          cvm_uoc_oob_sent_q        <= 1'b0;
          cvm_cold_sb_done_q        <= 1'b0;
          cvm_cold_cons_cnt_q       <= 4'd0;
          cvm_cold_br_pend_q        <= 1'b0;
          cvm_indir_hold_q          <= 1'b0;
          cvm_replay_pend_q         <= 1'b0;
          cvm_replay_meta_q         <= 13'd0;
        end else begin
          cvm_stream_exit_redir_q <= 1'b0;
          cvm_cold_jal_rf_q       <= 1'b0;
          cvm_cold_jal_flush_q    <= 1'b0;
          cvm_prev_epoch_q        <= cvm_fe_decode_epoch_w;
          if (cvm_xcmd_fire_c && (chimera_xcmd_op_i == 3'd1) &&
              (cvm_fe_pack_state_w != 3'd4) && (csr_mchimera_cfg_lock == 2'b00)) begin
            cvm_staged_omni_cfg_q     <= 32'd0;
            cvm_staged_pkt_len_q      <= 16'd0;
            cvm_staged_vreg_base_pa_q <= 64'd0;
            cvm_staged_lm_guard_sw3_q <= 1'b0;
            cvm_staged_lm_guard_cap_q <= 1'b0;
          end else if (cvm_cfg_fire_c && !cvm_xcmd_fire_c && (cvm_fe_staged_state_w == 3'd1) &&
                       (cvm_fe_pack_state_w != 3'd4) && (csr_mchimera_cfg_lock == 2'b00)) begin
            if ((chimera_cfg_op_i == 3'd3) && (chimera_cfg_subword_i == 3'd1)) begin
              cvm_staged_lm_guard_cap_q <= chimera_cfg_data_i[47];
            end else if ((chimera_cfg_op_i == 3'd3) && (chimera_cfg_subword_i == 3'd3)) begin
              if (chimera_cfg_data_i[63:32] != 32'd0) begin
                cvm_staged_omni_cfg_q   <= chimera_cfg_data_i[63:32];
              end
              cvm_staged_lm_guard_sw3_q <= chimera_cfg_data_i[2];
            end else if ((chimera_cfg_op_i == 3'd6) && (chimera_cfg_subword_i == 3'd0)) begin
              cvm_staged_omni_cfg_q     <= chimera_cfg_data_i[31:0];
              cvm_staged_pkt_len_q      <= chimera_cfg_data_i[47:32];
            end else if ((chimera_cfg_op_i == 3'd6) && (chimera_cfg_subword_i == 3'd1)) begin
              cvm_staged_vreg_base_pa_q <= chimera_cfg_data_i;
            end
          end

          if ((cvm_fe_pack_state_w == 3'd5) ||
              (!CVM_SHADOW_BANK && (cvm_fe_pack_state_w != 3'd3) && (cvm_fe_pack_state_w != 3'd4))) begin
            cvm_b_lm_guard_q <= {CVM_NBANKS{1'b0}};
            for (int unsigned bi = 0; bi < CVM_NBANKS; bi++) begin
              cvm_b_active_omni_cfg_q[bi] <= 32'd0;
              cvm_b_pkt_len_q[bi]         <= 16'd0;
              cvm_b_vreg_base_pa_q[bi]    <= 64'd0;
            end
          end else if ((cvm_fe_decode_epoch_w != cvm_prev_epoch_q) &&
                       ((cvm_fe_pack_state_w == 3'd3) || (cvm_fe_pack_state_w == 3'd4)) &&
                       !cvm_fe_switch_bank_w) begin
            cvm_b_active_omni_cfg_q[cvm_act_bank_c] <= cvm_staged_omni_cfg_q;
            cvm_b_pkt_len_q[cvm_act_bank_c]         <= cvm_staged_pkt_len_q;
            cvm_b_vreg_base_pa_q[cvm_act_bank_c]    <= cvm_staged_vreg_base_pa_q;
            cvm_b_lm_guard_q[cvm_act_bank_c]        <= cvm_staged_lm_guard_sw3_q || cvm_staged_lm_guard_cap_q;
          end

          // Fix 1 + W4 v2.7.1 + RTL-P0-1/RTL-P0-2: 16-PPN x 64-CL PIPT L1I/UOC SMC filter + 512b Bloom
          // RTL-P0-1: Clear PIPT L1I tracker ONLY when PIPT L1I itself completes a full flush
          // (or caches are disabled). SFENCE.VMA / SATP / PMP / decode_epoch flush UOC/sITLB/window
          // but leave PIPT L1I intact, so the PIPT L1I tracker MUST remain live!
          // RTL-P0-2: Capture completed Chimera L1I refills orthogonally even when !cvm_active_c,
          // cvm_smc_hold_fe_c, or cvm_uoc_coh_inv_c is high so no in-flight refill goes untracked.
          begin
            logic        cvm_pipt_l1i_clear_v;
            logic        cvm_ic_rsp_track_v;
            logic        cvm_ic_rsp_merged_v;
            logic        ic_pend_next_v;
            logic [43:0] ic_ppn_next_v;
            logic [63:0] ic_mask_next_v;

            cvm_pipt_l1i_clear_v = (icache_flush_done && (icache_flush || cvm_ic_flush_req_w)) ||
                                   (!cache_en_i &&
                                    (cvm_tlb_or_all_inv_c ||
                                     (cvm_uoc_coh_inv_c && (cvm_uoc_coh_all_c || cvm_uoc_scrub_busy_w)) ||
                                     (cvm_fe_decode_epoch_w != cvm_prev_epoch_q)));
            cvm_ic_rsp_track_v   = (cvm_st_q == CVM_IC_RSP) && ic_cpu_rsp_valid && !ic_cpu_rsp.fault;
            cvm_ic_rsp_merged_v  = 1'b0;
            ic_pend_next_v       = cvm_ic_ppn_pend_q;
            ic_ppn_next_v        = cvm_ic_ppn_q;
            ic_mask_next_v       = cvm_ic_cl_mask_q;

            if (cvm_pipt_l1i_clear_v) begin
              cvm_uoc_ppn_v_q     <= 16'd0;
              cvm_uoc_ppn_bloom_q <= 512'd0;
              cvm_hi_ppn_pend_q   <= 1'b0;
              ic_pend_next_v      = 1'b0;
              ic_mask_next_v      = 64'd0;
              for (int unsigned pi = 0; pi < 16; pi++) begin
                cvm_uoc_cline_q[pi] <= 64'd0;
              end
            end else if (cvm_uoc_coh_inv_c && !(cvm_uoc_coh_all_c || cvm_uoc_scrub_busy_w)) begin
              // Selective 64B-CL scrub: clear ONLY the scrubbed CL bit(s); keep all untouched PPNs/CLs & Bloom intact!
              for (int unsigned pi = 0; pi < 16; pi++) begin
                if (cvm_uoc_ppn_v_q[pi] && (cvm_uoc_ppn_q[pi] == coh_wr_addr_q[55:12])) begin
                  logic [63:0] cl_clr_v, cl_rem_v;
                  cl_clr_v = (64'd1 << cvm_coh_cl0_c) |
                             ((cvm_coh_cl_cross_c && !cvm_coh_page_cross_c) ? (64'd1 << cvm_coh_cl1_c) : 64'd0);
                  cl_rem_v = cvm_uoc_cline_q[pi] & ~cl_clr_v;
                  cvm_uoc_cline_q[pi] <= cl_rem_v;
                  if (cl_rem_v == 64'd0) cvm_uoc_ppn_v_q[pi] <= 1'b0;
                end else if (cvm_uoc_ppn_v_q[pi] && cvm_coh_page_cross_c &&
                             (cvm_uoc_ppn_q[pi] == (coh_wr_addr_q[55:12] + 44'd1))) begin
                  logic [63:0] cl_rem_hi_v;
                  cl_rem_hi_v = cvm_uoc_cline_q[pi] & ~64'd1;
                  cvm_uoc_cline_q[pi] <= cl_rem_hi_v;
                  if (cl_rem_hi_v == 64'd0) cvm_uoc_ppn_v_q[pi] <= 1'b0;
                end
              end
              if (cvm_hi_ppn_pend_q &&
                  (((coh_wr_addr_q[55:12] == cvm_hi_ppn_q) &&
                    ((cvm_coh_cl0_c == 6'd0) || (!cvm_coh_page_cross_c && (cvm_coh_cl1_c == 6'd0)))) ||
                   (cvm_coh_page_cross_c && ((coh_wr_addr_q[55:12] + 44'd1) == cvm_hi_ppn_q)))) begin
                cvm_hi_ppn_pend_q <= 1'b0;
              end
              if (ic_pend_next_v && (coh_wr_addr_q[55:12] == ic_ppn_next_v)) begin
                logic [63:0] ic_clr_v;
                ic_clr_v = (64'd1 << cvm_coh_cl0_c) |
                           ((cvm_coh_cl_cross_c && !cvm_coh_page_cross_c) ? (64'd1 << cvm_coh_cl1_c) : 64'd0);
                ic_mask_next_v = ic_mask_next_v & ~ic_clr_v;
                if (ic_mask_next_v == 64'd0) ic_pend_next_v = 1'b0;
              end else if (ic_pend_next_v && cvm_coh_page_cross_c &&
                           ((coh_wr_addr_q[55:12] + 44'd1) == ic_ppn_next_v)) begin
                ic_mask_next_v = ic_mask_next_v & ~64'd1;
                if (ic_mask_next_v == 64'd0) ic_pend_next_v = 1'b0;
              end
            end else if (!cvm_uoc_coh_inv_c) begin
              if ((cvm_fe_fetch_valid_c && cvm_win_valid_w) ||
                  (cvm_uoc_auto_rf_fired_w && cvm_win_valid_w) ||
                  (s2_hit_good_c && cvm_br_emit_ready_w && !cvm_hi_ppn_pend_q && !ic_pend_next_v)) begin
                logic        seen_ppn_v, placed_ppn_v, has_hi_v;
                logic [43:0] rec_ppn_v;
                logic [63:0] rec_cl_mask_v;
                logic [5:0]  cl_a_v, cl_b_v;
                has_hi_v = 1'b0;
                if (s2_hit_good_c && cvm_br_emit_ready_w && !cvm_hi_ppn_pend_q && !ic_pend_next_v) begin
                  rec_ppn_v     = uoc_s2_from_stream_q ? s2_eff_ppn_c : cvm_win_phys_page_w;
                  cl_a_v        = uoc_s2_pc_q[11:6];
                  cl_b_v        = (s2_end_last_byte_c[63:12] == uoc_s2_pc_q[63:12]) ? s2_end_last_byte_c[11:6] : cl_a_v;
                  rec_cl_mask_v = (64'd1 << cl_a_v) | (64'd1 << cl_b_v);
                  has_hi_v      = !uoc_s2_from_stream_q && cvm_win_valid_w && cvm_win_phys_page_hi_valid_w;
                end else begin
                  logic win_cl_cross_v;
                  rec_ppn_v      = cvm_win_phys_page_w;
                  win_cl_cross_v = (&cvm_win_pc_w[5:4]) && (|cvm_win_pc_w[3:0]);
                  cl_a_v         = cvm_win_pc_w[11:6];
                  cl_b_v         = (win_cl_cross_v && (cl_a_v != 6'h3F)) ? (cl_a_v + 6'd1) : cl_a_v;
                  rec_cl_mask_v  = (64'd1 << cl_a_v) | (64'd1 << cl_b_v);
                  if (cvm_uoc_auto_rf_fired_w && (cl_a_v != 6'd0)) begin
                    rec_cl_mask_v = rec_cl_mask_v | (64'd1 << (cl_a_v - 6'd1));
                  end
                  has_hi_v       = cvm_win_phys_page_hi_valid_w;
                end
                if (ic_pend_next_v && (ic_ppn_next_v == rec_ppn_v)) begin
                  rec_cl_mask_v  = rec_cl_mask_v | ic_mask_next_v;
                  ic_pend_next_v = 1'b0;
                  ic_mask_next_v = 64'd0;
                end
                if (cvm_ic_rsp_track_v && (cvm_pa_q[55:12] == rec_ppn_v)) begin
                  rec_cl_mask_v       = rec_cl_mask_v | (64'd1 << cvm_pa_q[11:6]);
                  cvm_ic_rsp_merged_v = 1'b1;
                end
                seen_ppn_v   = 1'b0;
                placed_ppn_v = 1'b0;
                for (int unsigned pi = 0; pi < 16; pi++) begin
                  if (cvm_uoc_ppn_v_q[pi] && (cvm_uoc_ppn_q[pi] == rec_ppn_v)) begin
                    seen_ppn_v          = 1'b1;
                    cvm_uoc_cline_q[pi] <= cvm_uoc_cline_q[pi] | rec_cl_mask_v;
                  end
                end
                if (!seen_ppn_v) begin
                  for (int unsigned pi = 0; pi < 16; pi++) begin
                    if (!placed_ppn_v && !cvm_uoc_ppn_v_q[pi]) begin
                      cvm_uoc_ppn_v_q[pi] <= 1'b1;
                      cvm_uoc_ppn_q[pi]   <= rec_ppn_v;
                      cvm_uoc_cline_q[pi] <= rec_cl_mask_v;
                      placed_ppn_v        = 1'b1;
                    end
                  end
                  if (!placed_ppn_v) begin
                    cvm_uoc_ppn_bloom_q[cvm_ppn_bloom_idx(rec_ppn_v[17:0])] <= 1'b1;
                  end
                end
                if (has_hi_v) begin
                  if (cvm_hi_ppn_pend_q && (cvm_hi_ppn_q != cvm_win_phys_page_hi_w)) begin
                    cvm_uoc_ppn_bloom_q[cvm_ppn_bloom_idx(cvm_hi_ppn_q[17:0])] <= 1'b1;
                  end
                  cvm_hi_ppn_pend_q <= 1'b1;
                  cvm_hi_ppn_q      <= cvm_win_phys_page_hi_w;
                end
              end else if (cvm_hi_ppn_pend_q) begin
                logic seen_hi_v, placed_hi_v;
                logic [63:0] hi_mask_v;
                seen_hi_v   = 1'b0;
                placed_hi_v = 1'b0;
                hi_mask_v   = 64'd1;
                if (ic_pend_next_v && (ic_ppn_next_v == cvm_hi_ppn_q)) begin
                  hi_mask_v      = hi_mask_v | ic_mask_next_v;
                  ic_pend_next_v = 1'b0;
                  ic_mask_next_v = 64'd0;
                end
                if (cvm_ic_rsp_track_v && (cvm_pa_q[55:12] == cvm_hi_ppn_q)) begin
                  hi_mask_v           = hi_mask_v | (64'd1 << cvm_pa_q[11:6]);
                  cvm_ic_rsp_merged_v = 1'b1;
                end
                for (int unsigned pi = 0; pi < 16; pi++) begin
                  if (cvm_uoc_ppn_v_q[pi] && (cvm_uoc_ppn_q[pi] == cvm_hi_ppn_q)) begin
                    seen_hi_v           = 1'b1;
                    cvm_uoc_cline_q[pi] <= cvm_uoc_cline_q[pi] | hi_mask_v;
                  end
                end
                if (!seen_hi_v) begin
                  for (int unsigned pi = 0; pi < 16; pi++) begin
                    if (!placed_hi_v && !cvm_uoc_ppn_v_q[pi]) begin
                      cvm_uoc_ppn_v_q[pi] <= 1'b1;
                      cvm_uoc_ppn_q[pi]   <= cvm_hi_ppn_q;
                      cvm_uoc_cline_q[pi] <= hi_mask_v;
                      placed_hi_v         = 1'b1;
                    end
                  end
                  if (!placed_hi_v) begin
                    cvm_uoc_ppn_bloom_q[cvm_ppn_bloom_idx(cvm_hi_ppn_q[17:0])] <= 1'b1;
                  end
                end
                cvm_hi_ppn_pend_q <= 1'b0;
              end else if (ic_pend_next_v) begin
                logic seen_ic_v, placed_ic_v;
                logic [63:0] ic_mask_v;
                seen_ic_v      = 1'b0;
                placed_ic_v    = 1'b0;
                ic_mask_v      = ic_mask_next_v;
                ic_pend_next_v = 1'b0;
                ic_mask_next_v = 64'd0;
                if (cvm_ic_rsp_track_v && (cvm_pa_q[55:12] == ic_ppn_next_v)) begin
                  ic_mask_v           = ic_mask_v | (64'd1 << cvm_pa_q[11:6]);
                  cvm_ic_rsp_merged_v = 1'b1;
                end
                for (int unsigned pi = 0; pi < 16; pi++) begin
                  if (cvm_uoc_ppn_v_q[pi] && (cvm_uoc_ppn_q[pi] == ic_ppn_next_v)) begin
                    seen_ic_v           = 1'b1;
                    cvm_uoc_cline_q[pi] <= cvm_uoc_cline_q[pi] | ic_mask_v;
                  end
                end
                if (!seen_ic_v) begin
                  for (int unsigned pi = 0; pi < 16; pi++) begin
                    if (!placed_ic_v && !cvm_uoc_ppn_v_q[pi]) begin
                      cvm_uoc_ppn_v_q[pi] <= 1'b1;
                      cvm_uoc_ppn_q[pi]   <= ic_ppn_next_v;
                      cvm_uoc_cline_q[pi] <= ic_mask_v;
                      placed_ic_v         = 1'b1;
                    end
                  end
                  if (!placed_ic_v) begin
                    cvm_uoc_ppn_bloom_q[cvm_ppn_bloom_idx(ic_ppn_next_v[17:0])] <= 1'b1;
                  end
                end
              end
            end

            // Orthogonal RTL-P0-2 capture: record completed Chimera L1I refills even across
            // cvm_smc_hold_fe_c, cvm_uoc_coh_inv_c, or !cvm_active_c trap exits.
            if (cvm_ic_rsp_track_v && !cvm_ic_rsp_merged_v && !cvm_pipt_l1i_clear_v) begin
              if (ic_pend_next_v && (ic_ppn_next_v == cvm_pa_q[55:12])) begin
                ic_mask_next_v = ic_mask_next_v | (64'd1 << cvm_pa_q[11:6]);
              end else begin
                if (ic_pend_next_v) begin
                  cvm_uoc_ppn_bloom_q[cvm_ppn_bloom_idx(ic_ppn_next_v[17:0])] <= 1'b1;
                end
                ic_pend_next_v = 1'b1;
                ic_ppn_next_v  = cvm_pa_q[55:12];
                ic_mask_next_v = (64'd1 << cvm_pa_q[11:6]);
              end
            end

            cvm_ic_ppn_pend_q <= ic_pend_next_v;
            cvm_ic_ppn_q      <= ic_ppn_next_v;
            cvm_ic_cl_mask_q  <= ic_mask_next_v;
          end

          // W4 v3.0: 64-Entry 4-Way Micro-ITLB Streaming Shadow maintenance (1-cycle flash-clear on TLB/PMP/mode/epoch change)
          if (!cvm_active_c || cvm_tlb_or_all_inv_c ||
              (cvm_fe_decode_epoch_w != cvm_prev_epoch_q)) begin
            cvm_sitlb_v_q    <= 64'd0;
            cvm_sitlb_repl_q <= '0;
          end else if (cvm_pipe_live_c && !uoc_stream_en_q && cvm_win_valid_w &&
                       !cvm_win_fault_w && cvm_win_exec_perm_ok_w &&
                       (cvm_fe_fetch_valid_c || (uoc_s2_valid_q && s2_hit_good_c && !s2_hold_c && s2_pages_ok_c))) begin
            if (!win_sitlb_hit_c && !win_sitlb_free_c) begin
              // Evicting win_sitlb_repl_slot_c: invalidate any NBTB entries referencing this slot
              for (int unsigned ni = 0; ni < 64; ni++) begin
                if ((cvm_nbtb_tag_q[ni][32:27] == win_sitlb_repl_slot_c) ||
                    (cvm_nbtb_fall_ok_q[ni] && (cvm_nbtb_fall_slot_q[ni] == win_sitlb_repl_slot_c)) ||
                    (cvm_nbtb_taken_ok_q[ni] && (cvm_nbtb_taken_slot_q[ni] == win_sitlb_repl_slot_c))) begin
                  cvm_nbtb_valid_q[ni] <= 1'b0;
                end
              end
              cvm_sitlb_repl_q[win_vpage_c[3:0]] <= cvm_sitlb_repl_q[win_vpage_c[3:0]] + 2'd1;
              cvm_sitlb_evict_ctr_q              <= cvm_sitlb_evict_ctr_q + 32'd1;
            end
            cvm_sitlb_v_q[win_sitlb_eff_slot_c]       <= 1'b1;
            cvm_sitlb_vpn_q[win_sitlb_eff_slot_c]     <= win_vpage_c[51:4];
            cvm_sitlb_ppn_q[win_sitlb_eff_slot_c]     <= cvm_win_phys_page_w;
            cvm_sitlb_pmp_uni_q[win_sitlb_eff_slot_c] <= cvm_win_pmp_uni_c;
          end

          // Chimera-NBTB invalidation on context/coherence change (NEVER wiped on cross-page jump!)
          if (!cvm_active_c || cvm_tlb_or_all_inv_c || cvm_uoc_coh_inv_c || cvm_ic_flush_req_w ||
              (cvm_fe_decode_epoch_w != cvm_prev_epoch_q)) begin
            cvm_nbtb_valid_q <= 64'd0;
          end

          // Lockstep u_fe_pred S2 hold latch across backpressure stall cycles
          if (!cvm_active_c || cvm_redir_valid_c || rob_flush_pulse ||
              cvm_tlb_or_all_inv_c || cvm_uoc_coh_inv_c || cvm_smc_hold_fe_c || !s2_hold_c) begin
            cvm_s2_pred_held_q <= 1'b0;
          end else if (s2_hold_c && !cvm_s2_pred_held_q) begin
            cvm_s2_pred_held_q    <= 1'b1;
            cvm_s2_pred_taken_q   <= fe_pred_taken_w;
            cvm_s2_pred_bpu_v_q   <= fe_pred_bpu_valid_w;
            cvm_s2_pred_btb_hit_q <= fe_pred_btb_hit_w;
            cvm_s2_pred_target_q  <= fe_pred_target_w;
          end

          if (!cvm_active_c || cvm_redir_valid_c || rob_flush_pulse ||
              cvm_tlb_or_all_inv_c || cvm_uoc_coh_inv_c || cvm_smc_hold_fe_c) begin
            if (uoc_stream_en_q && !cvm_redir_valid_c && !rob_flush_pulse && cvm_active_c) begin
              // Live P0-7 coherence / fence invalidation while streaming: reposition u_cvm_fetch to exact un-emitted PC!
              cvm_stream_exit_redir_q <= 1'b1;
              cvm_stream_exit_pc_q    <= (uoc_s2_valid_q && !uoc_s2_squashed_q) ? uoc_s2_pc_q : uoc_s1_pc_q;
              cvm_spec_sp_q           <= (uoc_s2_valid_q && !uoc_s2_squashed_q) ? uoc_s2_sp_q : uoc_s1_sp_q;
              cvm_spec_ustate_q       <= (uoc_s2_valid_q && !uoc_s2_squashed_q) ? uoc_s2_ustate_q : uoc_s1_ustate_q;
              cvm_spec_canon_q        <= 1'b1;
              cvm_cold_sync_pend_q    <= 1'b1;
            end else if (cl2_active_c && cl2_from_stream_q && !cvm_redir_valid_c && !rob_flush_pulse && cvm_active_c) begin
              // Live coherence / fence invalidation during L2-UOC probe from streaming: reposition u_cvm_fetch to cl2_pc_q!
              cvm_stream_exit_redir_q <= 1'b1;
              cvm_stream_exit_pc_q    <= cl2_pc_q;
              cvm_spec_sp_q           <= cl2_sp_q;
              cvm_spec_ustate_q       <= cl2_ustate_q;
              cvm_spec_canon_q        <= 1'b1;
              cvm_cold_sync_pend_q    <= 1'b1;
            end else if ((cvm_cold_jal_rf_q || cvm_cold_jal_flush_q) && !cvm_redir_valid_c && !rob_flush_pulse && cvm_active_c) begin
              // P0-6: Coherence / TLB invalidation interrupted cold zero-drain JAL/RET -> redirect u_cvm_fetch & sync post-JAL state!
              cvm_stream_exit_redir_q <= 1'b1;
              cvm_stream_exit_pc_q    <= cvm_cold_jal_tgt_q;
              cvm_spec_sp_q           <= cvm_fe_sp_depth_w;
              cvm_spec_ustate_q       <= cvm_uoc_alt_meta_w[36:29];
              cvm_spec_canon_q        <= !cvm_fe_stack_rat_en_w || (cvm_fe_sp_depth_w == 5'd0) || cvm_uoc_alt_meta_w[37];
              cvm_cold_sync_pend_q    <= 1'b1;
            end
            if (!cvm_active_c || trap_decision || (arb_sys_redirect && !cvm_replay_pend_q) || cvm_enter_pulse_c) begin
              cvm_spec_sp_q        <= 5'd0;
              cvm_spec_ustate_q    <= 8'd0;
              cvm_spec_canon_q     <= 1'b1;
              cvm_cold_sync_pend_q <= 1'b0;
              cvm_replay_pend_q    <= 1'b0;
            end else if (rob_head_replay_c) begin
              // P0-7B (Cycle T): Preserve exact entry (sp, ustate) of replayed ROB head across 2-cycle redirect!
              cvm_replay_pend_q    <= 1'b1;
              cvm_replay_meta_q    <= cvm_rob_ent_meta_q[rob_head_index[0]];
              cvm_spec_sp_q        <= cvm_rob_ent_meta_q[rob_head_index[0]][4:0];
              cvm_spec_ustate_q    <= cvm_rob_ent_meta_q[rob_head_index[0]][12:5];
              cvm_spec_canon_q     <= 1'b1;
              cvm_cold_sync_pend_q <= 1'b1;
            end else if (arb_sys_redirect && cvm_replay_pend_q) begin
              // P0-7B (Cycle T+1): Complete replay redirect with preserved entry (sp, ustate) intact!
              cvm_spec_sp_q        <= cvm_replay_meta_q[4:0];
              cvm_spec_ustate_q    <= cvm_replay_meta_q[12:5];
              cvm_spec_canon_q     <= 1'b1;
              cvm_cold_sync_pend_q <= 1'b1;
              cvm_replay_pend_q    <= 1'b0;
            end else if (br_rec_fire_c) begin
              logic [CORE_BOT_W-1:0] rec_bot_v;
              rec_bot_v = fe_rob_bot_idx_q[br_rec_idx_c];
              if (cvm_bot_is_cvm_q[rec_bot_v]) begin
                cvm_spec_sp_q        <= cvm_bot_meta_q[rec_bot_v][4:0];
                cvm_spec_ustate_q    <= cvm_bot_meta_q[rec_bot_v][12:5];
                cvm_spec_canon_q     <= 1'b1;
              end
              cvm_cold_sync_pend_q <= 1'b1;
            end else if (fetch_redir_valid && !arb_sys_redirect && cvm_ret_misp_v_q) begin
              cvm_spec_sp_q        <= cvm_ret_misp_meta_q[4:0];
              cvm_spec_ustate_q    <= cvm_ret_misp_meta_q[12:5];
              cvm_spec_canon_q     <= 1'b1;
              cvm_cold_sync_pend_q <= 1'b1;
            end else if (!cvm_redir_valid_c && !rob_flush_pulse && cvm_uoc_miss_v_q) begin
              if (cvm_cold_idle_c) begin
                cvm_spec_sp_q        <= cvm_fe_sp_depth_w;
                cvm_spec_ustate_q    <= cvm_uoc_alt_meta_w[36:29];
                cvm_spec_canon_q     <= !cvm_fe_stack_rat_en_w || (cvm_fe_sp_depth_w == 5'd0) || cvm_uoc_alt_meta_w[37];
              end
              cvm_cold_sync_pend_q <= 1'b0;
            end else begin
              cvm_cold_sync_pend_q <= 1'b1;
            end
            uoc_stream_en_q       <= 1'b0;
            uoc_s1_valid_q        <= 1'b0;
            uoc_s2_valid_q        <= 1'b0;
            uoc_s2_squashed_q     <= 1'b0;
            uoc_s2_from_stream_q  <= 1'b0;
            cl2_st_q              <= CL2_IDLE;
            cvm_skip_probe_once_q <= 1'b0;
            cvm_uoc_need_more_q   <= 1'b0;
            cvm_uoc_miss_v_q      <= (!cvm_redir_valid_c && !rob_flush_pulse && cvm_active_c &&
                                      cvm_uoc_miss_v_q && !cvm_cold_idle_c);
            cvm_uoc_oob_sent_q    <= 1'b0;
            cvm_cold_sb_done_q    <= (!cvm_redir_valid_c && !rob_flush_pulse && cvm_active_c &&
                                      cvm_uoc_miss_v_q && !cvm_cold_idle_c);
            cvm_cold_cons_cnt_q   <= 4'd0;
            cvm_cold_br_pend_q    <= 1'b0;
            cvm_indir_hold_q      <= 1'b0;
            cvm_cold_jal_redir_sent_q <= 1'b0;
            // Direct UOC stream re-entry on branch-mispredict recovery when target page is already in sitlb!
            if (cvm_active_c && br_rec_fire_c && !fetch_redir_valid && !rob_flush_pulse &&
                !cvm_tlb_or_all_inv_c && !cvm_uoc_coh_inv_c && !cvm_smc_hold_fe_c && !trap_decision && !arb_sys_redirect &&
                !cvm_enter_pulse_c && !ext_admit_hold_i && (cvm_fe_decode_epoch_w == cvm_prev_epoch_q) &&
                cvm_br_rec_sitlb_ok_c &&
                (!cvm_active_omni_cfg_q[1] || (br_rec_tgt_c[15:0] < cvm_pkt_len_eff_c))) begin
              logic [CORE_BOT_W-1:0] rec_b2_v;
              rec_b2_v = fe_rob_bot_idx_q[br_rec_idx_c];
              if (cvm_bot_is_cvm_q[rec_b2_v]) begin
                uoc_stream_en_q <= 1'b1;
                uoc_s1_valid_q  <= 1'b1;
                uoc_s1_pc_q     <= br_rec_tgt_c;
                uoc_s1_sp_q     <= cvm_bot_meta_q[rec_b2_v][4:0];
                uoc_s1_ustate_q <= cvm_bot_meta_q[rec_b2_v][12:5];
              end
            end
          end else begin
            if (cvm_indir_set_c && cvm_fe_out_ready_c) begin
              cvm_indir_hold_q <= 1'b1;
            end else if (!cvm_indir_set_c && !(|cvm_eff_emit_valid_c) && !cvm_br_inj_valid_w &&
                         !cvm_fq_nonempty_c && (fe_pf_cnt_q == '0) && (dbuf_occupancy == '0) && !rob_head_valid[0]) begin
              cvm_indir_hold_q <= 1'b0;
            end
            if (!cvm_active_omni_cfg_q[9]) begin
              cvm_cold_br_pend_q <= 1'b0;
            end else if (cvm_cold_br_set_c && cvm_fe_out_ready_c) begin
              cvm_cold_br_pend_q <= 1'b1;
            end else if (!cvm_cold_br_set_c && !(|cvm_eff_emit_valid_c) && !cvm_br_inj_valid_w &&
                         !cvm_fq_nonempty_c && (fe_pf_cnt_q == '0) && (dbuf_occupancy == '0) && !rob_head_valid[0]) begin
              cvm_cold_br_pend_q <= 1'b0;
            end
            if ((cvm_eff_trap_valid_c || (|cvm_eff_sys_int_c)) && cvm_br_emit_ready_w) begin
              cvm_uoc_oob_sent_q <= 1'b1;
            end

            if (cvm_ext_sync_we_c) begin
              cvm_cold_sync_pend_q <= 1'b0;
            end

            if (cl2_active_c) begin
              // ---------------- Hardware-Secured L2-UOC Lookup Service ----------------
              cvm_uoc_need_more_q <= 1'b0;
              if (cvm_uoc_scrub_busy_w || !cl2_en_c || ext_admit_hold_i ||
                  (cvm_fe_decode_epoch_w != cvm_prev_epoch_q)) begin
                cl2_st_q <= CL2_IDLE;
                if (cl2_from_stream_q) begin
                  cvm_stream_exit_redir_q <= 1'b1;
                  cvm_stream_exit_pc_q    <= cl2_pc_q;
                  cvm_spec_sp_q           <= cl2_sp_q;
                  cvm_spec_ustate_q       <= cl2_ustate_q;
                  cvm_spec_canon_q        <= 1'b1;
                  cvm_cold_sync_pend_q    <= 1'b1;
                end
              end else if (cl2_st_q == CL2_SEND_REQ) begin
                if (cl2_lk_ready_w) begin
                  cl2_st_q <= CL2_WAIT_RSP;
                end
              end else if (cl2_lk_rsp_valid_w) begin
                cl2_st_q <= CL2_IDLE;
                if (cl2_lk_rsp_hit_w) begin
                  // MAC-verified L2 hit written directly into L1-UOC on this edge -> re-probe L1 immediately!
                  if (cl2_from_stream_q) begin
                    uoc_stream_en_q <= 1'b1;
                    uoc_s1_valid_q  <= 1'b1;
                    uoc_s1_pc_q     <= cl2_pc_q;
                    uoc_s1_sp_q     <= cl2_sp_q;
                    uoc_s1_ustate_q <= cl2_ustate_q;
                  end
                end else begin
                  // L2 miss or tampered line dropped -> fall back cleanly to cold ParseVM!
                  if (cl2_from_stream_q) begin
                    cvm_spec_sp_q           <= cl2_sp_q;
                    cvm_spec_ustate_q       <= cl2_ustate_q;
                    cvm_spec_canon_q        <= 1'b1;
                    cvm_cold_sync_pend_q    <= 1'b1;
                    cvm_skip_probe_once_q   <= !WARM_ONLY_EN;
                    cvm_stream_exit_redir_q <= 1'b1;
                    cvm_stream_exit_pc_q    <= cl2_pc_q;
                  end else begin
                    cvm_uoc_miss_v_q    <= !WARM_ONLY_EN;
                    cvm_cold_sb_done_q  <= 1'b0;
                    cvm_cold_cons_cnt_q <= 4'd0;
                  end
                end
              end
            end else if (uoc_stream_en_q) begin
              // ---------------- True II=1 Streaming Mode ----------------
              cvm_uoc_need_more_q <= 1'b0;
              if (ext_admit_hold_i && s2_hold_c) begin
                // Mode-switch admit-hold while streaming stalled: exit stream cleanly at un-emitted PC!
                uoc_stream_en_q         <= 1'b0;
                uoc_s1_valid_q          <= 1'b0;
                uoc_s2_valid_q          <= 1'b0;
                uoc_s2_squashed_q       <= 1'b0;
                uoc_s2_from_stream_q    <= 1'b0;
                cvm_stream_exit_redir_q <= 1'b1;
                cvm_stream_exit_pc_q    <= (uoc_s2_valid_q && !uoc_s2_squashed_q) ? uoc_s2_pc_q : uoc_s1_pc_q;
                cvm_spec_sp_q           <= (uoc_s2_valid_q && !uoc_s2_squashed_q) ? uoc_s2_sp_q : uoc_s1_sp_q;
                cvm_spec_ustate_q       <= (uoc_s2_valid_q && !uoc_s2_squashed_q) ? uoc_s2_ustate_q : uoc_s1_ustate_q;
                cvm_spec_canon_q        <= 1'b1;
                cvm_cold_sync_pend_q    <= 1'b1;
              end else if (!s2_hold_c) begin
                if (uoc_s2_valid_q && !uoc_s2_squashed_q) begin
                  if (s2_hit_good_c) begin
                    // Valid warm superblock hit emitted at II=1!
                    logic [5:0]  nidx_v;
                    logic [15:0] ntkn_lo16_v;
                    nidx_v      = cvm_nbtb_hash(uoc_s2_pc_q[11:0], uoc_s2_sp_q, uoc_s2_ustate_q, s2_cur_slot_c);
                    ntkn_lo16_v = s2_is_jalr_c ? s2_true_next_pc_c[15:0] : cvm_uoc_branch_tgt_pc_w[15:0];
                    cvm_nbtb_valid_q[nidx_v]      <= 1'b1;
                    cvm_nbtb_tag_q[nidx_v]        <= {s2_cur_slot_c, uoc_s2_pc_q[13:0], uoc_s2_sp_q, uoc_s2_ustate_q};
                    cvm_nbtb_tkind_q[nidx_v]      <= cvm_uoc_tail_kind_w;
                    cvm_nbtb_fall_slot_q[nidx_v]  <= s2_fall_sitlb_slot_c;
                    cvm_nbtb_fall_lo_q[nidx_v]    <= cvm_uoc_fallthrough_pc_w[13:0];
                    cvm_nbtb_taken_slot_q[nidx_v] <= s2_tkn_sitlb_slot_c;
                    cvm_nbtb_taken_lo_q[nidx_v]   <= ntkn_lo16_v[13:0];
                    cvm_nbtb_fall_ok_q[nidx_v]    <= !s2_is_jal_c && !s2_is_jalr_c && s2_fall_sitlb_hit_c &&
                                                     (!cvm_active_omni_cfg_q[1] || (cvm_uoc_fallthrough_pc_w[15:0] < cvm_pkt_len_eff_c));
                    cvm_nbtb_taken_ok_q[nidx_v]   <= (s2_is_cond_c || s2_is_jal_c ||
                                                      ((s2_is_ind_br_c || s2_is_ind_call_c) && s2_ind_pred_ok_c)) &&
                                                     s2_tkn_sitlb_hit_c &&
                                                     (!cvm_active_omni_cfg_q[1] || (ntkn_lo16_v < cvm_pkt_len_eff_c));
                    cvm_nbtb_sp_exit_q[nidx_v]    <= cvm_uoc_sp_exit_w;
                    cvm_nbtb_us_exit_q[nidx_v]    <= cvm_uoc_ustate_exit_w;

                    cvm_spec_sp_q        <= cvm_uoc_sp_exit_w;
                    cvm_spec_ustate_q    <= cvm_uoc_ustate_exit_w;
                    cvm_spec_canon_q     <= 1'b1;
                    cvm_cold_sync_pend_q <= 1'b1;

                    if (!s2_next_same_page_c || ext_admit_hold_i) begin
                      // Next block exits cached 8-page Micro-ITLB / packet bound, unpredicted indirect jump, or admit-hold!
                      uoc_stream_en_q         <= 1'b0;
                      uoc_s1_valid_q          <= 1'b0;
                      uoc_s2_valid_q          <= 1'b0;
                      uoc_s2_squashed_q       <= 1'b1;
                      if (!s2_is_jalr_c || s2_jalr_pred_ok_c) begin
                        cvm_stream_exit_redir_q <= 1'b1;
                        cvm_stream_exit_pc_q    <= s2_true_next_pc_c;
                      end
                    end else if (s2_nbtb_exact_c) begin
                      // Stage-1 NBTB/RAS predicted exact next (PC, sp, ustate) -> ZERO-BUBBLE II=1!
                      uoc_s2_valid_q            <= uoc_s1_valid_q;
                      uoc_s2_squashed_q         <= 1'b0;
                      uoc_s2_from_stream_q      <= 1'b1;
                      uoc_s2_pc_q               <= uoc_s1_pc_q;
                      uoc_s2_sp_q               <= uoc_s1_sp_q;
                      uoc_s2_ustate_q           <= uoc_s1_ustate_q;
                      uoc_s2_page_slot_q        <= s1_sitlb_slot_c;
                      uoc_s2_ppn_q              <= s1_sitlb_ppn_c;
                      uoc_s2_nbtb_hit_q         <= s1_nbtb_hit_c;
                      uoc_s2_nbtb_next_pc_q     <= s1_nbtb_next_pc_c;
                      uoc_s2_nbtb_next_sp_q     <= s1_nbtb_next_sp_c;
                      uoc_s2_nbtb_next_ustate_q <= s1_nbtb_next_us_c;
                      uoc_s1_valid_q            <= s1_nbtb_hit_c;
                      if (s1_nbtb_hit_c) begin
                        uoc_s1_pc_q     <= s1_nbtb_next_pc_c;
                        uoc_s1_sp_q     <= s1_nbtb_next_sp_c;
                        uoc_s1_ustate_q <= s1_nbtb_next_us_c;
                      end
                    end else begin
                      // NBTB miss or TAGE/ITTAGE override: squash 1 speculative Stage-1 cycle & re-probe true next PC!
                      uoc_s2_valid_q    <= uoc_s1_valid_q;
                      uoc_s2_squashed_q <= 1'b1;
                      uoc_s1_valid_q    <= 1'b1;
                      uoc_s1_pc_q       <= s2_true_next_pc_c;
                      uoc_s1_sp_q       <= cvm_uoc_sp_exit_w;
                      uoc_s1_ustate_q   <= cvm_uoc_ustate_exit_w;
                    end
                  end else if (s2_hit_usable_c && s2_trap_or_sys_c) begin
                    // OOB trap or lane-0 UOP_SYSTEM intercept emitted to u_cvm_bridge -> stop streaming!
                    uoc_stream_en_q         <= 1'b0;
                    uoc_s1_valid_q          <= 1'b0;
                    uoc_s2_valid_q          <= 1'b0;
                    uoc_s2_squashed_q       <= 1'b1;
                    cvm_spec_sp_q           <= uoc_s2_sp_q;
                    cvm_spec_ustate_q       <= uoc_s2_ustate_q;
                    cvm_spec_canon_q        <= 1'b1;
                    cvm_cold_sync_pend_q    <= 1'b1;
                    cvm_stream_exit_redir_q <= 1'b1;
                    cvm_stream_exit_pc_q    <= uoc_s2_pc_q;
                  end else begin
                    // UOC miss, cross-page straddle, or packet truncation:
                    // On true L1 miss (!cvm_uoc_hit_w) with L2-UOC enabled, probe L2-UOC before cold exit!
                    uoc_stream_en_q         <= 1'b0;
                    uoc_s1_valid_q          <= 1'b0;
                    uoc_s2_valid_q          <= 1'b0;
                    uoc_s2_squashed_q       <= 1'b1;
                    if (cl2_en_c && !cvm_uoc_hit_w && !cvm_uoc_scrub_busy_w && !ext_admit_hold_i) begin
                      cl2_st_q          <= CL2_SEND_REQ;
                      cl2_from_stream_q <= 1'b1;
                      cl2_pc_q          <= uoc_s2_pc_q;
                      cl2_ppn_q         <= s2_eff_ppn_c;
                      cl2_sp_q          <= uoc_s2_sp_q;
                      cl2_ustate_q      <= uoc_s2_ustate_q;
                    end else begin
                      cvm_spec_sp_q           <= uoc_s2_sp_q;
                      cvm_spec_ustate_q       <= uoc_s2_ustate_q;
                      cvm_spec_canon_q        <= 1'b1;
                      cvm_cold_sync_pend_q    <= 1'b1;
                      cvm_skip_probe_once_q   <= !WARM_ONLY_EN && !cvm_uoc_hit_w;
                      cvm_stream_exit_redir_q <= 1'b1;
                      cvm_stream_exit_pc_q    <= uoc_s2_pc_q;
                    end
                  end
                end else begin
                  // Stage-2 was empty or squashed: advance Stage-1 probe into Stage-2 (or exit on admit-hold)!
                  if (ext_admit_hold_i) begin
                    uoc_stream_en_q         <= 1'b0;
                    uoc_s1_valid_q          <= 1'b0;
                    uoc_s2_valid_q          <= 1'b0;
                    uoc_s2_squashed_q       <= 1'b0;
                    uoc_s2_from_stream_q    <= 1'b0;
                    cvm_spec_sp_q           <= uoc_s1_sp_q;
                    cvm_spec_ustate_q       <= uoc_s1_ustate_q;
                    cvm_spec_canon_q        <= 1'b1;
                    cvm_stream_exit_redir_q <= 1'b1;
                    cvm_stream_exit_pc_q    <= uoc_s1_pc_q;
                    cvm_cold_sync_pend_q    <= 1'b1;
                  end else begin
                    uoc_s2_valid_q            <= uoc_s1_valid_q;
                    uoc_s2_squashed_q         <= 1'b0;
                    uoc_s2_from_stream_q      <= 1'b1;
                    uoc_s2_pc_q               <= uoc_s1_pc_q;
                    uoc_s2_sp_q               <= uoc_s1_sp_q;
                    uoc_s2_ustate_q           <= uoc_s1_ustate_q;
                    uoc_s2_page_slot_q        <= s1_sitlb_slot_c;
                    uoc_s2_ppn_q              <= s1_sitlb_ppn_c;
                    uoc_s2_nbtb_hit_q         <= s1_nbtb_hit_c;
                    uoc_s2_nbtb_next_pc_q     <= s1_nbtb_next_pc_c;
                    uoc_s2_nbtb_next_sp_q     <= s1_nbtb_next_sp_c;
                    uoc_s2_nbtb_next_ustate_q <= s1_nbtb_next_us_c;
                    uoc_s1_valid_q            <= s1_nbtb_hit_c;
                    if (s1_nbtb_hit_c) begin
                      uoc_s1_pc_q     <= s1_nbtb_next_pc_c;
                      uoc_s1_sp_q     <= s1_nbtb_next_sp_c;
                      uoc_s1_ustate_q <= s1_nbtb_next_us_c;
                    end
                  end
                end
              end
            end else begin
              // ---------------- Anchor Probe & Cold Superblock Mode ----------------
              if (cvm_cold_jal_rf_q) begin
                // Cycle T+1 after cold zero-drain JAL/RET: let af_commit_q commit into UOC with flush_i==0,
                // then fire cvm_cold_jal_flush_q on T+2 (100% hidden under target L1I fetch latency!).
                cvm_cold_jal_flush_q <= 1'b1;
                cvm_uoc_miss_v_q     <= 1'b0;
                cvm_cold_sb_done_q   <= 1'b0;
                cvm_cold_cons_cnt_q  <= 4'd0;
              end else if (cvm_cold_jal_flush_q) begin
                // Cycle T+2: flush_i clears stale cold decoded insns & wcf_wait_redir_q; sync live cold sp/ustate!
                // If target page is already in sitlb, enter UOC streaming directly (0 L1I latency!).
                logic cjal_canon_v;
                cjal_canon_v         = !cvm_fe_stack_rat_en_w || (cvm_fe_sp_depth_w == 5'd0) || cvm_uoc_alt_meta_w[37];
                cvm_spec_sp_q        <= cvm_fe_sp_depth_w;
                cvm_spec_ustate_q    <= cvm_uoc_alt_meta_w[36:29];
                cvm_spec_canon_q     <= cjal_canon_v;
                cvm_uoc_miss_v_q     <= 1'b0;
                cvm_cold_sb_done_q   <= 1'b0;
                cvm_cold_cons_cnt_q  <= 4'd0;
                cvm_cold_jal_redir_sent_q <= 1'b0;
                if (cvm_cjal_sitlb_ok_c && cjal_canon_v && !ext_admit_hold_i &&
                    (!cvm_active_omni_cfg_q[1] || (cvm_cold_jal_tgt_q[15:0] < cvm_pkt_len_eff_c))) begin
                  uoc_stream_en_q      <= 1'b1;
                  uoc_s1_valid_q       <= 1'b1;
                  uoc_s1_pc_q          <= cvm_cold_jal_tgt_q;
                  uoc_s1_sp_q          <= cvm_fe_sp_depth_w;
                  uoc_s1_ustate_q      <= cvm_uoc_alt_meta_w[36:29];
                  cvm_cold_sync_pend_q <= 1'b1;
                end else begin
                  cvm_cold_sync_pend_q <= 1'b0;
                  if (!cvm_cold_jal_redir_sent_q) begin
                    cvm_stream_exit_redir_q <= 1'b1;
                    cvm_stream_exit_pc_q    <= cvm_cold_jal_tgt_q;
                  end
                end
              end else if (cvm_cold_zero_drain_fire_c) begin
                // Zero-drain immediate redirect on cold JAL (all ISAs + Wasm call/ret) or cold RAS RET!
                // Checked ABOVE uoc_s2_valid_q / cvm_uoc_miss_v_q so ROB pred_target injection and
                // u_cvm_fetch redirect can NEVER desynchronize. Delay u_cvm_fe.flush_i by 1 cycle
                // (cvm_cold_jal_rf_q -> cvm_cold_jal_flush_q) so af_commit_q commits into UOC on T+1!
                uoc_s2_valid_q            <= 1'b0;
                uoc_s2_squashed_q         <= 1'b1;
                cvm_cold_jal_tgt_q        <= cvm_cold_zero_drain_pc_c;
                cvm_cold_jal_rf_q         <= 1'b1;
                cvm_uoc_miss_v_q          <= 1'b0;
                cvm_cold_sb_done_q        <= 1'b0;
                cvm_cold_cons_cnt_q       <= 4'd0;
                if (!cvm_czd_sitlb_ok_c) begin
                  cvm_stream_exit_redir_q   <= 1'b1;
                  cvm_stream_exit_pc_q      <= cvm_cold_zero_drain_pc_c;
                  cvm_cold_jal_redir_sent_q <= 1'b1;
                end else begin
                  cvm_cold_jal_redir_sent_q <= 1'b0;
                end
              end else if (uoc_s2_valid_q) begin
                if (s2_hit_usable_c) begin
                  if (s2_anchor_short_c) begin
                    cvm_uoc_need_more_q <= 1'b1;
                  end else if (ext_admit_hold_i && s2_hold_c) begin
                    uoc_s2_valid_q      <= 1'b0;
                    cvm_uoc_need_more_q <= 1'b0;
                  end else begin
                    cvm_uoc_need_more_q <= 1'b0;
                    if (!s2_hold_c) begin
                      uoc_s2_valid_q <= 1'b0;
                      if (!s2_trap_or_sys_c) begin
                        cvm_spec_sp_q        <= cvm_uoc_sp_exit_w;
                        cvm_spec_ustate_q    <= cvm_uoc_ustate_exit_w;
                        cvm_spec_canon_q     <= 1'b1;
                        cvm_cold_sync_pend_q <= 1'b1;
                        if (s2_pages_ok_c) begin
                          logic [5:0]  an_idx_v;
                          logic [15:0] antkn_lo16_v;
                          an_idx_v     = cvm_nbtb_hash(uoc_s2_pc_q[11:0], uoc_s2_sp_q, uoc_s2_ustate_q, s2_cur_slot_c);
                          antkn_lo16_v = s2_is_jalr_c ? s2_true_next_pc_c[15:0] : cvm_uoc_branch_tgt_pc_w[15:0];
                          cvm_nbtb_valid_q[an_idx_v]      <= 1'b1;
                          cvm_nbtb_tag_q[an_idx_v]        <= {s2_cur_slot_c, uoc_s2_pc_q[13:0], uoc_s2_sp_q, uoc_s2_ustate_q};
                          cvm_nbtb_tkind_q[an_idx_v]      <= cvm_uoc_tail_kind_w;
                          cvm_nbtb_fall_slot_q[an_idx_v]  <= s2_fall_sitlb_slot_c;
                          cvm_nbtb_fall_lo_q[an_idx_v]    <= cvm_uoc_fallthrough_pc_w[13:0];
                          cvm_nbtb_taken_slot_q[an_idx_v] <= s2_tkn_sitlb_slot_c;
                          cvm_nbtb_taken_lo_q[an_idx_v]   <= antkn_lo16_v[13:0];
                          cvm_nbtb_fall_ok_q[an_idx_v]    <= !s2_is_jal_c && !s2_is_jalr_c && s2_fall_sitlb_hit_c &&
                                                             (!cvm_active_omni_cfg_q[1] || (cvm_uoc_fallthrough_pc_w[15:0] < cvm_pkt_len_eff_c));
                          cvm_nbtb_taken_ok_q[an_idx_v]   <= (s2_is_cond_c || s2_is_jal_c ||
                                                              ((s2_is_ind_br_c || s2_is_ind_call_c) && s2_ind_pred_ok_c)) &&
                                                             s2_tkn_sitlb_hit_c &&
                                                             (!cvm_active_omni_cfg_q[1] || (antkn_lo16_v < cvm_pkt_len_eff_c));
                          cvm_nbtb_sp_exit_q[an_idx_v]    <= cvm_uoc_sp_exit_w;
                          cvm_nbtb_us_exit_q[an_idx_v]    <= cvm_uoc_ustate_exit_w;

                          if (s2_next_same_page_c && !ext_admit_hold_i) begin
                            uoc_stream_en_q <= 1'b1;
                            uoc_s1_valid_q  <= 1'b1;
                            uoc_s1_pc_q     <= s2_true_next_pc_c;
                            uoc_s1_sp_q     <= cvm_uoc_sp_exit_w;
                            uoc_s1_ustate_q <= cvm_uoc_ustate_exit_w;
                          end else if (!s2_is_jalr_c || s2_jalr_pred_ok_c) begin
                            cvm_stream_exit_redir_q <= 1'b1;
                            cvm_stream_exit_pc_q    <= s2_true_next_pc_c;
                          end
                        end else if ((!s2_is_jalr_c || s2_jalr_pred_ok_c) && s2_br_pred_taken_c) begin
                          cvm_stream_exit_redir_q <= 1'b1;
                          cvm_stream_exit_pc_q    <= s2_true_next_pc_c;
                        end
                      end
                    end
                  end
                end else if (cvm_uoc_hit_w && s2_xpage_16b_ok_c && cvm_win_fault_w) begin
                  uoc_s2_valid_q      <= 1'b0;
                  cvm_uoc_need_more_q <= 1'b0;
                end else begin
                  uoc_s2_valid_q      <= 1'b0;
                  cvm_uoc_need_more_q <= 1'b0;
                  if (cl2_en_c && !cvm_uoc_hit_w && !cvm_uoc_scrub_busy_w &&
                      !ext_admit_hold_i && cvm_win_exec_perm_ok_w) begin
                    cl2_st_q          <= CL2_SEND_REQ;
                    cl2_from_stream_q <= 1'b0;
                    cl2_pc_q          <= uoc_s2_pc_q;
                    cl2_ppn_q         <= s2_eff_ppn_c;
                    cl2_sp_q          <= uoc_s2_sp_q;
                    cl2_ustate_q      <= uoc_s2_ustate_q;
                  end else begin
                    cvm_uoc_miss_v_q    <= !WARM_ONLY_EN;
                    cvm_cold_sb_done_q  <= 1'b0;
                    cvm_cold_cons_cnt_q <= 4'd0;
                  end
                end
              end else begin
                cvm_uoc_need_more_q <= 1'b0;
                if (cvm_anchor_can_probe_c) begin
                  uoc_s2_valid_q       <= 1'b1;
                  uoc_s2_squashed_q    <= 1'b0;
                  uoc_s2_from_stream_q <= 1'b0;
                  uoc_s2_pc_q          <= cvm_win_pc_w;
                  uoc_s2_sp_q          <= cvm_spec_sp_q;
                  uoc_s2_ustate_q      <= cvm_spec_ustate_q;
                  uoc_s2_page_slot_q   <= win_sitlb_eff_slot_c;
                  uoc_s2_ppn_q         <= cvm_win_phys_page_w;
                  uoc_s2_nbtb_hit_q    <= 1'b0;
                end else if (!cvm_uoc_miss_v_q && !WARM_ONLY_EN && cvm_pipe_live_c &&
                             !cvm_stream_exit_redir_q && !cvm_cold_sync_pend_q &&
                             cvm_win_valid_w && !cvm_win_fault_w && cvm_cold_idle_c &&
                             (cvm_skip_probe_once_q ||
                              (cvm_fe_stack_rat_en_w && !cvm_spec_canon_q))) begin
                  cvm_skip_probe_once_q <= 1'b0;
                  cvm_uoc_miss_v_q      <= 1'b1;
                  cvm_cold_sb_done_q    <= 1'b0;
                  cvm_cold_cons_cnt_q   <= 4'd0;
                end else if (cvm_uoc_miss_v_q) begin
                  logic sb_done_now_v;
                  sb_done_now_v = cvm_cold_sb_done_q || cvm_uoc_auto_rf_fired_w ||
                                  (cvm_indir_set_c && cvm_fe_out_ready_c) ||
                                  (cvm_fe_cons_valid_w && (cvm_cold_cons_cnt_q >= 4'd14));
                  if (cvm_fe_cons_valid_w && (cvm_cold_cons_cnt_q < 4'd15)) begin
                    cvm_cold_cons_cnt_q <= cvm_cold_cons_cnt_q + 4'd1;
                  end
                  cvm_cold_sb_done_q <= sb_done_now_v;
                  if (sb_done_now_v && cvm_cold_idle_c && !cvm_fe_cons_valid_w) begin
                    cvm_uoc_miss_v_q     <= 1'b0;
                    cvm_cold_sb_done_q   <= 1'b0;
                    cvm_spec_sp_q        <= cvm_fe_sp_depth_w;
                    cvm_spec_ustate_q    <= cvm_uoc_alt_meta_w[36:29];
                    cvm_spec_canon_q     <= !cvm_fe_stack_rat_en_w || (cvm_fe_sp_depth_w == 5'd0) || cvm_uoc_alt_meta_w[37];
                    cvm_cold_sync_pend_q <= 1'b0;
                  end
                end
              end
            end
          end
        end
      end

      mosaic_chimera_vm_fetch #(
          .BEAT_BYTES     (8),
          .QUEUE_BYTES    (32),
          .PIPE_ALIGN_OUT (1'b1)
      ) u_cvm_fetch (
          .clk_i                    (clk),
          .rst_n_i                  (!rst),
          .mode_key_i               (cvm_mode_key_c),
          .fetch_en_i               (cvm_active_c && (!ext_admit_hold_i || cvm_fe_macro_inflight_w) && !uoc_stream_en_q && !recovering && !wfi_halt && !cache_fence_busy && !cvm_smc_hold_fe_c && !cvm_fault_sent_q && !cvm_uoc_oob_sent_q),
          .pg16k_en_i               (cvm_pg16k_eff_c),
          .endian_be_en_i           (cvm_active_omni_cfg_q[0] && !cvm_active_omni_cfg_q[3]),
          .pkt_buf_mode_en_i        (cvm_active_omni_cfg_q[1]),
          .pkt_len_i                (cvm_pkt_len_eff_c),
          .flush_i                  (rob_flush_pulse),
          .redirect_valid_i         (cvm_redir_valid_c),
          .redirect_pc_i            (cvm_redir_pc_c),
          .bpu_pred_taken_i         (cvm_stream_exit_redir_q),
          .bpu_pred_target_i        (cvm_stream_exit_pc_q),
          .fence_i_i                (cvm_tlb_or_all_inv_c || cvm_ic_flush_req_w),
          .smc_inv_valid_i          (cvm_uoc_coh_inv_c),
          .smc_inv_addr_i           (cvm_smc_inv_addr_c),
          .nat_req_valid_i          (1'b0),
          .nat_req_va_i             (64'd0),
          .nat_req_ready_o          (),
          .nat_rsp_valid_o          (),
          .nat_rsp_ready_i          (1'b1),
          .nat_rsp_data_o           (),
          .nat_rsp_fault_o          (),
          .nat_rsp_fault_cause_o    (),
          .nat_rsp_fault_vaddr_o    (),
          .l1i_req_valid_o          (cvm_l1i_req_valid_w),
          .l1i_req_ready_i          (cvm_l1i_req_ready_c),
          .l1i_req_va_o             (cvm_l1i_req_va_w),
          .rsp_valid_i              (cvm_rsp_valid_c),
          .rsp_ready_o              (),
          .rsp_data_i               (cvm_rsp_data_c),
          .rsp_phys_page_i          (cvm_rsp_ppn_c),
          .page_fault_i             (cvm_rsp_fault_c),
          .pte_x_ok_i               (cvm_rsp_x_ok_c),
          .fault_cause_i            (cvm_rsp_cause_c),
          .fault_vaddr_i            (cvm_rsp_vaddr_c),
          .native_bypass_o          (),
          .win_valid_o              (cvm_win_valid_w),
          .win_bytes_o              (cvm_win_bytes_w),
          .win_valid_bytes_o        (cvm_win_valid_bytes_w),
          .win_pc_o                 (cvm_win_pc_w),
          .win_cross_page_o         (),
          .win_phys_page_o          (cvm_win_phys_page_w),
          .win_phys_page_hi_o       (cvm_win_phys_page_hi_w),
          .win_phys_page_hi_valid_o (cvm_win_phys_page_hi_valid_w),
          .win_exec_perm_ok_o       (cvm_win_exec_perm_ok_w),
          .win_tail_fault_o         (),
          .win_fault_o              (cvm_win_fault_w),
          .win_fault_cause_o        (cvm_win_fault_cause_w),
          .win_fault_vaddr_o        (cvm_win_fault_vaddr_w),
          .consume_valid_i          (cvm_eff_cons_valid_c),
          .consume_len_i            (cvm_eff_cons_bytes_c),
          .need_more_bytes_i        (cvm_fe_need_more_w || cvm_uoc_need_more_c),
          .q_count_o                (),
          .inflight_cnt_o           (),
          .o_beat_accept_ctr_o      (cvm_beat_ctr_w),
          .o_flush_ctr_o            (),
          .o_fault_ctr_o            ()
      );

      logic cvm_arch_commit_c;
      always_comb begin : p_cvm_arch_commit
        cvm_arch_commit_c = 1'b0;
        for (int unsigned rl = 0; rl < CORE_RET_N; rl++) begin
          cvm_arch_commit_c = cvm_arch_commit_c | rob_retire_ack[rl];
        end
      end

      logic cvm_linmem_we_q;
      always_ff @(posedge clk) begin : ff_cvm_linmem_we
        if (rst) cvm_linmem_we_q <= 1'b1;
        else     cvm_linmem_we_q <= csr_we;
      end

      // Wave 27 (P1-W4-CTRL-01): Strict valid && ready handshake gating prevents
      // spurious rejects or duplicate executions under QUIESCING / WB-busy backpressure.
      assign cvm_cfg_fire_c             = chimera_cfg_valid_i  && cvm_fe_cfg_ready_w;
      assign cvm_xcmd_fire_c            = chimera_xcmd_valid_i && cvm_fe_xcmd_ready_w;
      assign chimera_cfg_ready_o        = cvm_fe_cfg_ready_w;
      assign chimera_cfg_reject_o       = cvm_fe_cfg_reject_w;
      assign chimera_xcmd_ready_o       = cvm_fe_xcmd_ready_w;
      assign chimera_xcmd_ok_o          = cvm_fe_xcmd_ok_w;
      assign chimera_xcmd_reject_o      = cvm_fe_xcmd_reject_w;
      assign chimera_xcmd_fault_code_o  = cvm_fe_xcmd_fault_code_w;
      assign chimera_pack_state_o       = cvm_fe_pack_state_w;
      assign chimera_pack_hash_o        = cvm_fe_pack_hash_w;

      mosaic_chimera_v25_fe #(
          .EMIT_W              (CVM_EMIT_W),
          .VMID_W              (14),
          .SYNC_UOC_RD         (1'b1),
          .DUC_EN              (1'b0),
          .COLD_EMIT_W         (CVM_COLD_EMIT_W),
          .COLD_MCP2_EN        (1'b1),
          .CAM_SEQ_SRAM        (1'b1),
          .CAM_ENTRIES         (32),
          .PROG_ENTRIES        (1024),
          .TPL_DEPTH           (512),
          .TPL_XOR_COMPACT     (1'b0),
          .UOC_ENTRIES         (1024),
          .UOC_WAYS            (4),
          .UOC_WAY4_HI_XOR_EN  (1'b1),
          .USTATE_TAG_EN       (1'b1),
          .OMNI_EN             (OMNI_EN),
          .USE_ICS55_HARD_SRAM (USE_ICS55_HARD_SRAM),
          .CHIMERA_NANO_EN     (CHIMERA_NANO_EN),
          .WARM_ONLY_EN        (WARM_ONLY_EN),
          .COLD_SHADOW_BANK_EN    (CVM_SHADOW_BANK),
          .CALL_STACK_EN          (1'b0),
          .EXT_DISJOINT_SCRATCH_EN(CORE_EXT_ARCH_REGS == 16)
      ) u_cvm_fe (
          .clk_i                    (clk),
          .rst_n_i                  (!rst),
          .mode_key_i               (cvm_mode_key_c),
          .ext_rat_en_i             (cvm_ext_rat_en_c),
          .vmid_i                   (csr_hgatp[57:44]),
          .hw_caps_i                (OMNI_EN ? 32'h03FF_FFFF : 32'h000F_FFFF),
          .flush_i                  (cvm_redir_valid_c || rob_flush_pulse || cvm_cold_jal_flush_q ||
                                     (cvm_cold_jal_rf_q && (cvm_tlb_or_all_inv_c || cvm_uoc_coh_inv_c || cvm_ic_flush_req_w))),
          .out_ready_i              (cvm_fe_out_ready_c),
          .omni_cfg_i               (cvm_active_omni_cfg_q),
          .vreg_base_pa_i           (cvm_vreg_base_pa_eff_c),
          .cfg_lock_i               (csr_mchimera_cfg_lock),
          .uoc_lk_hold_i            (cvm_uoc_lk_hold_c),
          .uoc_auto_rf_sp0_only_i   (1'b0),
          .uoc_canon_rat_en_i       (1'b1),
          .uoc_lk_canon_rat_ok_i    (uoc_stream_en_q ? 1'b1 : cvm_spec_canon_q),
          .uoc_lk_sp_ovr_i          (1'b1),
          .uoc_lk_ustate_ovr_i      (1'b1),
          .uoc_lk_ustate_i          (cvm_uoc_lk_ustate_c),
          .ext_state_sync_we_i      (cvm_ext_sync_we_c),
          .ext_sp_sync_wdata_i      (cvm_spec_sp_q),
          .ext_ustate_sync_wdata_i  (cvm_spec_ustate_q),
          .af_hold_open_i           (cvm_af_hold_open_c),
          .uoc_s2_squash_i          (!s2_live_c),
          .native_valid_i           ({CVM_EMIT_W{1'b0}}),
          .native_pc_i              ({(CVM_EMIT_W*64){1'b0}}),
          .native_insn_i            ({(CVM_EMIT_W*32){1'b0}}),
          .cfg_valid_i              (cvm_cfg_fire_c),
          .cfg_ready_o              (cvm_fe_cfg_ready_w),
          .cfg_op_i                 (chimera_cfg_op_i),
          .cfg_idx_i                (chimera_cfg_idx_i),
          .cfg_subword_i            (chimera_cfg_subword_i),
          .cfg_data_i               (chimera_cfg_data_i),
          .cfg_reject_o             (cvm_fe_cfg_reject_w),
          .xcmd_valid_i             (cvm_xcmd_fire_c),
          .xcmd_ready_o             (cvm_fe_xcmd_ready_w),
          .xcmd_op_i                (chimera_xcmd_op_i),
          .xcmd_arg_i               (chimera_xcmd_arg_i),
          .xcmd_reject_o            (cvm_fe_xcmd_reject_w),
          .xcmd_fault_code_o        (cvm_fe_xcmd_fault_code_w),
          .linmem_cfg_we_i          (cvm_linmem_we_q),
          .linmem_cfg_en_i          (csr_scfg_chimera[0]),
          .linmem_base_i            (csr_slinmem_base),
          .linmem_limit_i           (csr_slinmem_limit),
          .fence_i_i                (cvm_tlb_or_all_inv_c || cvm_ic_flush_req_w),
          .uoc_inv_all_i            (cvm_tlb_or_all_inv_c || cvm_ic_flush_req_w),
          .coh_inv_valid_i          (cvm_uoc_coh_inv_c),
          .coh_inv_addr_i           (cvm_smc_inv_addr_c),
          .coh_inv_all_i            (cvm_uoc_coh_all_c),
          .coh_inv_has_cl1_i        (cvm_uoc_coh_has_cl1_c),
          .coh_inv_cl1_i            (cvm_uoc_coh_cl1_c),
          .ckpt_save_i              (1'b0),
          .ckpt_save_id_i           (2'd0),
          .arch_commit_i            (cvm_arch_commit_c),
          .rollback_valid_i         (br_rec_fire_c || rob_flush_pulse),
          .rollback_to_arch_i       (1'b1),
          .rollback_ckpt_id_i       (2'd0),
          .fetch_valid_i            (cvm_fe_fetch_valid_c),
          .fetch_pc_i               (cvm_win_pc_w),
          .fetch_bytes_i            (cvm_win_bytes_w),
          .fetch_valid_bytes_i      (cvm_win_valid_bytes_w),
          .fetch_asid_i             (csr_v_xl ? csr_vsatp[59:44] : csr_satp[59:44]),
          .fetch_phys_page_i        (uoc_stream_en_q ? s1_eff_ppn_c : cvm_win_phys_page_w),
          .fetch_code_gen_i         (16'd0),
          .fetch_exec_perm_ok_i     ((cl2_active_c && cl2_from_stream_q) ? 1'b1
                                     : (uoc_stream_en_q ? s1_sitlb_hit_c : cvm_win_exec_perm_ok_w)),
          .fetch_bundle_flush_i     (1'b0),
          .fetch_linmem_addr_i      (64'd0),
          .cstack_cmd_valid_i       (1'b0),
          .cstack_cmd_op_i          (3'd0),
          .cstack_cmd_depth_i       (5'd0),
          .cstack_cmd_cond_i        (1'b0),
          .cstack_cmd_taken_i       (1'b0),
          .cstack_cmd_arity_i       (2'd0),
          .cstack_cmd_cont_pc_i     (64'd0),
          .cstack_cmd_end_pc_i      (64'd0),
          .cstack_br_fence_en_i     (cvm_active_omni_cfg_q[9]),
          .cstack_br_pend_i         (cvm_cold_br_pend_q || cvm_cold_br_set_c),
          .wcf_br_pend_i            (cvm_wcf_br_pend_c),
          .ztso_force_i             (ztso_en_c),
          .uoc_en_i                 (!csr_scfg_chimera[11]),
          .uoc_lk_valid_i           (cvm_uoc_lk_valid_c),
          .uoc_lk_pc_i              (cvm_uoc_lk_pc_c),
          .uoc_lk_sp_i              (cvm_uoc_lk_sp_c),
          .uoc_rf_valid_i           (1'b0),
          .uoc_rf_pc_i              (64'd0),
          .uoc_rf_sp_entry_i        (5'd0),
          .uoc_rf_sp_exit_i         (5'd0),
          .uoc_rf_guest_bytes_i     (7'd0),
          .uoc_rf_guest_ops_i       (4'd0),
          .uoc_rf_tail_kind_i       (3'd0),
          .uoc_rf_branch_tgt_pc_i   (64'd0),
          .uoc_rf_uop_valid_i       ('0),
          .uoc_rf_uop_cls_i         ('0),
          .uoc_rf_uop_dom_i         ('0),
          .uoc_rf_uop_rd_i          ('0),
          .uoc_rf_uop_rs1_i         ('0),
          .uoc_rf_uop_rs2_i         ('0),
          .uoc_rf_uop_op_i          ('0),
          .uoc_rf_uop_msz_i         ('0),
          .uoc_rf_uop_aux_i         ('0),
          .uoc_rf_uop_use_imm_i     ('0),
          .uoc_rf_uop_is_linmem_i   ('0),
          .uoc_rf_uop_flag0_i       ('0),
          .uoc_rf_uop_flag1_i       ('0),
          .uoc_rf_uop_ztso_i        ('0),
          .uoc_rf_uop_wr_aux6_i     ('0),
          .uoc_rf_uop_rd_aux6_i     ('0),
          .uoc_rf_uop_ext_alu_i     ('0),
          .uoc_rf_uop_imm_i         ('0),
          .uoc_auto_rf_en_i         (1'b1),
          .sys_intercept_mask_i     (csr_ssys_intercept[31:0]),
          .call_push_i              (1'b0),
          .call_pop_i               (1'b0),
          .call_ret_pc_i            (64'd0),
          .call_caller_sp_i         (5'd0),
          .call_ret_pc_o            (),
          .call_caller_sp_o         (),
          .call_win_id_o            (),
          .call_depth_o             (),
          .frame_spill_req_o        (),
          .frame_fill_req_o         (),
          .uoc_hit_o                (cvm_uoc_hit_w),
          .uoc_guest_bytes_o        (cvm_uoc_guest_bytes_w),
          .uoc_guest_ops_o          (),
          .uoc_sp_exit_o            (cvm_uoc_sp_exit_w),
          .uoc_tail_kind_o          (cvm_uoc_tail_kind_w),
          .uoc_fallthrough_pc_o     (cvm_uoc_fallthrough_pc_w),
          .uoc_branch_tgt_pc_o      (cvm_uoc_branch_tgt_pc_w),
          .uoc_canon_rat_o          (),
          .uoc_trace_has_br0_o      (),
          .uoc_trace_br0_slot_o     (),
          .uoc_trace_br0_pred_taken_o(),
          .uoc_trace_br0_alt_pc_o   (cvm_uoc_alt_meta_w),
          .uoc_trace_br0_alt_sp_o   (),
          .uoc_auto_rf_fired_o      (cvm_uoc_auto_rf_fired_w),
          .native_bypass_o          (),
          .native_ready_o           (),
          .native_uoc_hit_o         (),
          .native_uoc_miss_o        (),
          .native_out_valid_o       (),
          .native_out_pc_o          (),
          .native_out_insn_o        (),
          .fetch_ready_o            (),
          .fetch_consumed_valid_o   (cvm_fe_cons_valid_w),
          .fetch_consumed_bytes_o   (cvm_fe_cons_bytes_w),
          .fetch_consumed_ops_o     (),
          .emit_valid_o             (cvm_emit_valid_w),
          .emit_class_o             (cvm_emit_class_w),
          .emit_domain_o            (cvm_emit_domain_w),
          .emit_rd_o                (cvm_emit_rd_w),
          .emit_rs1_o               (cvm_emit_rs1_w),
          .emit_rs2_o               (cvm_emit_rs2_w),
          .emit_rs3_o               (cvm_emit_rs3_w),
          .emit_imm_o               (cvm_emit_imm_w),
          .emit_pc_o                (cvm_emit_pc_w),
          .emit_op_o                (cvm_emit_op_w),
          .emit_mem_size_o          (cvm_emit_msz_w),
          .emit_aux_ctrl_o          (cvm_emit_aux_w),
          .emit_use_imm_o           (cvm_emit_use_imm_w),
          .emit_is_amo_o            (cvm_emit_is_amo_w),
          .emit_amo_aq_o            (cvm_emit_amo_aq_w),
          .emit_amo_rl_o            (cvm_emit_amo_rl_w),
          .emit_ztso_o              (cvm_emit_ztso_w),
          .emit_is_mmio_o           (),
          .emit_is_linmem_o         (cvm_emit_is_linmem_w),
          .emit_bounds_ok_o         (),
          .emit_is_ext_alu_o        (cvm_emit_is_ext_alu_w),
          .emit_wr_aux6_o           (cvm_emit_wr_aux6_w),
          .emit_rd_aux6_o           (cvm_emit_rd_aux6_w),
          .emit_no_irq_o            (cvm_emit_no_irq_w),
          .emit_op_flag0_o          (cvm_emit_flag0_w),
          .emit_op_flag1_o          (cvm_emit_flag1_w),
          .emit_macro_first_o       (cvm_emit_macro_first_w),
          .emit_macro_last_o        (cvm_emit_macro_last_w),
          .emit_store_auth_o        (),
          .cstack_br_valid_o        (),
          .cstack_br_target_o       (),
          .cstack_sp_o              (),
          .xcmd_ok_o                (cvm_fe_xcmd_ok_w),
          .pack_state_o             (cvm_fe_pack_state_w),
          .chimera_entered_o        (),
          .pack_hash_o              (cvm_fe_pack_hash_w),
          .decode_epoch_o           (cvm_fe_decode_epoch_w),
          .ztso_en_o                (cvm_fe_ztso_en_w),
          .chimera_ztso_req_o       (),
          .sys_intercept_hit_o      (cvm_fe_sys_int_hit_w),
          .emit_sys_intercept_o     (cvm_emit_sys_int_w),
          .sys_intercept_op_o       (),
          .sys_intercept_pc_o       (),
          .stack_rat_en_o           (cvm_fe_stack_rat_en_w),
          .sp_depth_o               (cvm_fe_sp_depth_w),
          .f_emit_stack_rat_o       (),
          .macro_inflight_o         (cvm_fe_macro_inflight_w),
          .trap_valid_o             (cvm_fe_trap_valid_w),
          .oob_trap_o               (cvm_fe_oob_trap_w),
          .trap_code_o              (cvm_fe_trap_code_w),
          .trap_pc_o                (cvm_fe_trap_pc_w),
          .trap_tval_o              (),
          .o_duc_hit_ctr_o          (),
          .o_duc_miss_ctr_o         (),
          .o_guest_op_ctr_o         (),
          .o_emit_uop_ctr_o         (),
          .o_fold_ctr_o             (),
          .o_uc_hit_ctr_o           (),
          .o_uc_miss_ctr_o          (),
          .o_uc_fill_ctr_o          (),
          .need_more_bytes_o        (cvm_fe_need_more_w),
          .in_prog_valid_o          (cvm_fe_in_prog_w),
          .in_prog_pc_o             (cvm_fe_start_pc_w),
          .emit_drain_busy_o        (cvm_fe_drain_busy_w),
          .active_bank_o            (cvm_fe_active_bank_w),
          .staged_state_o           (cvm_fe_staged_state_w),
          .uoc_switch_bank_v_o      (cvm_fe_switch_bank_w),
          .emit_guest_len_o         (cvm_emit_glen_w),
          .uoc_scrub_busy_o         (cvm_uoc_scrub_busy_w),
          // W4 v3.0: Hardware-Secured L2-UOC CSR, Lookup, & 512b Master Wiring
          .peep_sp_reg_id_i         (cvm_active_omni_cfg_q[21:16]),
          .l2uoc_en_i               (csr_ml2uoc_cfg[0]),
          .l2uoc_lock_i             (csr_ml2uoc_cfg[1]),
          .l2uoc_base_i             (csr_ml2uoc_base),
          .l2uoc_size_mask_i        (csr_ml2uoc_mask),
          .l2uoc_trng_seed_i        ({8{entropy_seed_i}} ^ 128'h9E3779B97F4A7C15_F39CC0605CEDC834),
          .l2uoc_trng_seed_valid_i  (|entropy_seed_i),
          .l2uoc_lk_valid_i         ((cl2_st_q == CL2_SEND_REQ) && !cl2_abort_c),
          .l2uoc_lk_pc_i            (cl2_pc_q),
          .l2uoc_lk_ppn_i           (cl2_ppn_q),
          .l2uoc_lk_sp_i            (cl2_sp_q),
          .l2uoc_lk_ustate_i        (cl2_ustate_q),
          .l2uoc_lk_abort_i         (cl2_abort_c),
          .l2uoc_lk_ready_o         (cl2_lk_ready_w),
          .l2uoc_lk_rsp_valid_o     (cl2_lk_rsp_valid_w),
          .l2uoc_lk_rsp_hit_o       (cl2_lk_rsp_hit_w),
          .l2uoc_mem_req_valid_o    (l2uoc_mem_req_valid_o),
          .l2uoc_mem_req_ready_i    (l2uoc_mem_req_ready_i),
          .l2uoc_mem_req_we_o       (l2uoc_mem_req_we_o),
          .l2uoc_mem_req_addr_o     (l2uoc_mem_req_addr_o),
          .l2uoc_mem_req_wdata_o    (l2uoc_mem_req_wdata_o),
          .l2uoc_mem_req_src_id_o   (l2uoc_mem_req_src_id_o),
          .l2uoc_mem_rsp_valid_i    (l2uoc_mem_rsp_valid_i),
          .l2uoc_mem_rsp_ready_o    (l2uoc_mem_rsp_ready_o),
          .l2uoc_mem_rsp_rdata_i    (l2uoc_mem_rsp_rdata_i),
          .l2uoc_mem_rsp_err_i      (l2uoc_mem_rsp_err_i),
          .o_l2uoc_mac_err_ctr_o    (cvm_l2uoc_mac_err_ctr_w)
      );

      // -----------------------------------------------------------------------
      // W25-Perf: Zero-Loss 64-bit Chimera Memory-Immediate Sideband
      // Preserves upper 48 bits `imm[63:16]` across `u_disp`'s slim 16-bit AGU
      // reservation queue (`agu_ent_q.imm16`) for 64-bit `linmem_base + off32`,
      // `vreg_base_pa + off`, and 32/64-bit displacements (0 impact on RVA23!).
      // -----------------------------------------------------------------------
      logic [CORE_ROB_N-1:0] rob_cvm_imode_en_q;
      logic [CORE_ROB_N-1:0] rob_cvm_dict_live_q;
      logic [3:0]            rob_cvm_imode_q [0:CORE_ROB_N-1];
      logic [7:0]            cvm_hi_dict_v_q;
      logic [47:0]           cvm_hi_dict_q   [0:7];
      logic [3:0]            cvm_hi_dict_used_cnt_c;
      logic                  cvm_hi_dict_room_c;

      always_comb begin : p_cvm_hi_dict_room
        cvm_hi_dict_used_cnt_c = 4'd0;
        for (int unsigned d = 0; d < 8; d++) begin
          cvm_hi_dict_used_cnt_c = cvm_hi_dict_used_cnt_c + {3'd0, cvm_hi_dict_v_q[d]};
        end
        cvm_hi_dict_room_c = (cvm_hi_dict_used_cnt_c <= 4'd4);
      end

      always_ff @(posedge clk) begin : ff_cvm_mem_hi_sideband
        if (rst || rob_flush_pulse) begin
          rob_cvm_imode_en_q  <= {CORE_ROB_N{1'b0}};
          rob_cvm_dict_live_q <= {CORE_ROB_N{1'b0}};
          cvm_hi_dict_v_q     <= 8'd0;
        end else begin
          logic [CORE_ROB_N-1:0] next_en_v;
          logic [CORE_ROB_N-1:0] next_dlive_v;
          logic [7:0]            next_dv_v;
          logic [47:0]           cur_dict_v [0:7];

          next_en_v    = rob_cvm_imode_en_q;
          next_dlive_v = rob_cvm_dict_live_q;
          for (int unsigned d = 0; d < 8; d++) begin
            cur_dict_v[d] = cvm_hi_dict_q[d];
          end

          if (disp_mem_valid && disp_mem_ready) begin
            logic [CORE_IDX_W-1:0] m0_ridx_v;
            m0_ridx_v               = disp_mem_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
            next_en_v[m0_ridx_v]    = 1'b0;
            next_dlive_v[m0_ridx_v] = 1'b0;
          end
          if (CORE_DUAL_MEM && disp_mem2_valid && disp_mem2_ready) begin
            logic [CORE_IDX_W-1:0] m1_ridx_v;
            m1_ridx_v               = disp_mem2_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
            next_en_v[m1_ridx_v]    = 1'b0;
            next_dlive_v[m1_ridx_v] = 1'b0;
          end
          if (CORE_LSU_2L1S && disp_mem3_valid && disp_mem3_ready) begin
            logic [CORE_IDX_W-1:0] m2_ridx_v;
            m2_ridx_v               = disp_mem3_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
            next_en_v[m2_ridx_v]    = 1'b0;
            next_dlive_v[m2_ridx_v] = 1'b0;
          end
          for (int unsigned l = 0; l < CORE_RET_N; l++) begin
            if (rob_retire_ack[l]) begin
              next_en_v[rob_head_index[l]]    = 1'b0;
              next_dlive_v[rob_head_index[l]] = 1'b0;
            end
          end
          if (br_rec_fire_c) begin
            for (int unsigned ri = 0; ri < CORE_ROB_N; ri++) begin
              if (br_rec_younger_mask_c[ri]) begin
                next_en_v[ri]    = 1'b0;
                next_dlive_v[ri] = 1'b0;
              end
            end
          end

          next_dv_v = 8'd0;
          for (int unsigned ri = 0; ri < CORE_ROB_N; ri++) begin
            if (next_dlive_v[ri] && (rob_cvm_imode_q[ri] >= 4'd4) && (rob_cvm_imode_q[ri] < 4'd12)) begin
              logic [2:0] didx_v;
              didx_v = 3'(rob_cvm_imode_q[ri] - 4'd4);
              next_dv_v[didx_v] = 1'b1;
            end
          end

          if (!br_rec_fire_c) begin
            for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
              if (desc_wr_valid[a]) begin
                logic [47:0] hi48_v;
                logic        need_hi_v;
                hi48_v    = dbuf_ctl[a].imm[63:16];
                need_hi_v = (cvm_active_c || chimera_inj_en_i) &&
                            dbuf_ctl[a].valid &&
                            (dbuf_ctl[a].mem_kind != mosaic_pkg::MEM_NONE) &&
                            (hi48_v != {48{dbuf_ctl[a].imm[15]}});
                if (!need_hi_v) begin
                  next_en_v[desc_wr_index[a]]    = 1'b0;
                  next_dlive_v[desc_wr_index[a]] = 1'b0;
                end else if (hi48_v == csr_slinmem_base[63:16]) begin
                  next_en_v[desc_wr_index[a]]     = 1'b1;
                  next_dlive_v[desc_wr_index[a]]  = 1'b0;
                  rob_cvm_imode_q[desc_wr_index[a]] <= 4'd1;
                end else if (hi48_v == (csr_slinmem_base[63:16] + 48'd1)) begin
                  next_en_v[desc_wr_index[a]]     = 1'b1;
                  next_dlive_v[desc_wr_index[a]]  = 1'b0;
                  rob_cvm_imode_q[desc_wr_index[a]] <= 4'd2;
                end else if (hi48_v == cvm_vreg_base_pa_eff_c[63:16]) begin
                  next_en_v[desc_wr_index[a]]     = 1'b1;
                  next_dlive_v[desc_wr_index[a]]  = 1'b0;
                  rob_cvm_imode_q[desc_wr_index[a]] <= 4'd3;
                end else begin
                  logic       hit_d_v, free_d_v;
                  logic [2:0] sel_d_v;
                  hit_d_v  = 1'b0;
                  free_d_v = 1'b0;
                  sel_d_v  = 3'd0;
                  for (int unsigned d = 0; d < 8; d++) begin
                    if (!hit_d_v && next_dv_v[d] && (cur_dict_v[d] == hi48_v)) begin
                      hit_d_v = 1'b1;
                      sel_d_v = 3'(d);
                    end
                  end
                  if (!hit_d_v) begin
                    for (int unsigned d = 0; d < 8; d++) begin
                      if (!free_d_v && !next_dv_v[d]) begin
                        free_d_v = 1'b1;
                        sel_d_v  = 3'(d);
                      end
                    end
                    next_dv_v[sel_d_v]    = 1'b1;
                    cur_dict_v[sel_d_v]   = hi48_v;
                    cvm_hi_dict_q[sel_d_v]<= hi48_v;
                  end
                  next_en_v[desc_wr_index[a]]     = 1'b1;
                  next_dlive_v[desc_wr_index[a]]  = 1'b1;
                  rob_cvm_imode_q[desc_wr_index[a]] <= 4'd4 + {1'b0, sel_d_v};
                end
              end
            end
          end

          rob_cvm_imode_en_q  <= next_en_v;
          rob_cvm_dict_live_q <= next_dlive_v;
          cvm_hi_dict_v_q     <= next_dv_v;
        end
      end

      // P1-3 & P0-R2-1 & W4 v3.1 Phase 4B: Per-ROB `no_irq` & fine-grained `mid_macro` sidebands.
      // Track whether the current macro's mfirst uop only wrote an ephemeral scratch register
      // (e8..e15 with no memory/store side effect) so idempotent scaled-index address-calc+load chains
      // execute speculatively out-of-order under Ztso=1 instead of serializing at ROB head!
      logic [12:0]           cvm_dbuf_ent_meta_c[0:CORE_ALLOC_N-1];
      logic [CORE_ROB_N-1:0] rob_cvm_mid_macro_q;
      logic                  cvm_mfirst_idemp_q;
      logic [7:0]            cvm_macro_rd_e8_q;
      logic [7:0]            cvm_macro_wr_e8_q;
      always_ff @(posedge clk) begin : ff_cvm_rob_no_irq
        if (rst || rob_flush_pulse) begin
          rob_cvm_no_irq_q    <= {CORE_ROB_N{1'b0}};
          rob_cvm_gfirst_q    <= {CORE_ROB_N{1'b1}};
          rob_cvm_glast_q     <= {CORE_ROB_N{1'b1}};
          rob_cvm_mid_macro_q <= {CORE_ROB_N{1'b0}};
          cvm_mfirst_idemp_q  <= 1'b0;
          cvm_macro_rd_e8_q   <= 8'd0;
          cvm_macro_wr_e8_q   <= 8'd0;
        end else begin
          logic [CORE_ROB_N-1:0] nxt_no_irq_v;
          logic [CORE_ROB_N-1:0] nxt_gfirst_v;
          logic [CORE_ROB_N-1:0] nxt_glast_v;
          logic [CORE_ROB_N-1:0] nxt_mm_v;
          logic                  mfirst_idemp_v;
          logic [7:0]            macro_rd_e8_v, macro_wr_e8_v;
          nxt_no_irq_v   = rob_cvm_no_irq_q;
          nxt_gfirst_v   = rob_cvm_gfirst_q;
          nxt_glast_v    = rob_cvm_glast_q;
          nxt_mm_v       = rob_cvm_mid_macro_q;
          mfirst_idemp_v = cvm_mfirst_idemp_q;
          macro_rd_e8_v  = cvm_macro_rd_e8_q;
          macro_wr_e8_v  = cvm_macro_wr_e8_q;
          for (int unsigned l = 0; l < CORE_RET_N; l++) begin
            if (rob_retire_ack[l]) begin
              nxt_no_irq_v[rob_head_index[l]] = 1'b0;
              nxt_gfirst_v[rob_head_index[l]] = 1'b1;
              nxt_glast_v[rob_head_index[l]]  = 1'b1;
              nxt_mm_v[rob_head_index[l]]     = 1'b0;
            end
          end
          if (br_rec_fire_c) begin
            mfirst_idemp_v = 1'b0;
            macro_rd_e8_v  = 8'd0;
            macro_wr_e8_v  = 8'd0;
            for (int unsigned ri = 0; ri < CORE_ROB_N; ri++) begin
              if (br_rec_younger_mask_c[ri]) begin
                nxt_no_irq_v[ri] = 1'b0;
                nxt_gfirst_v[ri] = 1'b1;
                nxt_glast_v[ri]  = 1'b1;
                nxt_mm_v[ri]     = 1'b0;
              end
            end
          end else begin
            for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
              if (desc_wr_valid[a]) begin
                logic is_cvm_hdr_v, is_rmw_v, is_scratch_only_v;
                logic [7:0] cur_rd_e8_v, cur_wr_e8_v;
                is_cvm_hdr_v = cvm_active_c && (dbuf_bits[a][31:16] == 16'h4348);
                // P0-5: Strictly forbid RMW (rd == rs1/rs2/rs3) and any non-ALU/FP/Vec/CSR/Mem/Ctrl uop!
                is_rmw_v = dbuf_ctl[a].reg_write && !dbuf_ctl[a].fp_dst_fp && (
                           (dbuf_ctl[a].uses_rs1 && !dbuf_ctl[a].fp_src1_fp &&
                            (cvm_dbuf_reg_ext_w[a][1] == cvm_dbuf_reg_ext_w[a][0]) &&
                            (dbuf_ctl[a].rs1 == dbuf_ctl[a].rd)) ||
                           (dbuf_ctl[a].uses_rs2 && !dbuf_ctl[a].fp_src2_fp &&
                            (cvm_dbuf_reg_ext_w[a][2] == cvm_dbuf_reg_ext_w[a][0]) &&
                            (dbuf_ctl[a].rs2 == dbuf_ctl[a].rd)) ||
                           (dbuf_ctl[a].uses_rs3 && !dbuf_ctl[a].is_fp &&
                            (cvm_dbuf_reg_ext_w[a][3] == cvm_dbuf_reg_ext_w[a][0]) &&
                            (dbuf_ctl[a].rs3 == dbuf_ctl[a].rd)));
                cur_rd_e8_v = 8'd0;
                if (dbuf_ctl[a].uses_rs1 && !dbuf_ctl[a].fp_src1_fp && cvm_dbuf_reg_ext_w[a][1] && dbuf_ctl[a].rs1[3])
                  cur_rd_e8_v[dbuf_ctl[a].rs1[2:0]] = 1'b1;
                if (dbuf_ctl[a].uses_rs2 && !dbuf_ctl[a].fp_src2_fp && cvm_dbuf_reg_ext_w[a][2] && dbuf_ctl[a].rs2[3])
                  cur_rd_e8_v[dbuf_ctl[a].rs2[2:0]] = 1'b1;
                if (dbuf_ctl[a].uses_rs3 && !dbuf_ctl[a].is_fp && cvm_dbuf_reg_ext_w[a][3] && dbuf_ctl[a].rs3[3])
                  cur_rd_e8_v[dbuf_ctl[a].rs3[2:0]] = 1'b1;
                cur_wr_e8_v = 8'd0;
                if (dbuf_ctl[a].reg_write && !dbuf_ctl[a].fp_dst_fp && cvm_dbuf_reg_ext_w[a][0] && dbuf_ctl[a].rd[3])
                  cur_wr_e8_v[dbuf_ctl[a].rd[2:0]] = 1'b1;
                is_scratch_only_v = is_cvm_hdr_v && dbuf_ctl[a].valid && !dbuf_ctl[a].illegal &&
                                    dbuf_ctl[a].uses_alu && !dbuf_ctl[a].is_muldiv &&
                                    (dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_NONE) &&
                                    !dbuf_ctl[a].is_system && !dbuf_ctl[a].is_miscmem &&
                                    !dbuf_ctl[a].is_branch && !dbuf_ctl[a].is_jal && !dbuf_ctl[a].is_jalr &&
                                    !dbuf_ctl[a].is_vec && !dbuf_ctl[a].is_fp && !dbuf_ctl[a].fp_modifies_state &&
                                    !dbuf_ctl[a].csr_reads && !dbuf_ctl[a].csr_writes &&
                                    !dbuf_bits[a][10] && !is_rmw_v &&
                                    (!dbuf_ctl[a].reg_write ||
                                     (!dbuf_ctl[a].fp_dst_fp && cvm_dbuf_reg_ext_w[a][0] && dbuf_ctl[a].rd[3]));
                if (is_cvm_hdr_v && dbuf_bits[a][8]) begin
                  mfirst_idemp_v = is_scratch_only_v;
                  macro_rd_e8_v  = is_scratch_only_v ? cur_rd_e8_v : 8'd0;
                  macro_wr_e8_v  = is_scratch_only_v ? cur_wr_e8_v : 8'd0;
                end else if (!is_cvm_hdr_v) begin
                  mfirst_idemp_v = 1'b0;
                  macro_rd_e8_v  = 8'd0;
                  macro_wr_e8_v  = 8'd0;
                end
                nxt_no_irq_v[desc_wr_index[a]] = is_cvm_hdr_v && dbuf_bits[a][12];
                nxt_gfirst_v[desc_wr_index[a]] = !is_cvm_hdr_v || dbuf_bits[a][4];
                nxt_glast_v[desc_wr_index[a]]  = !is_cvm_hdr_v || dbuf_bits[a][5];
                // Lift coarse ROB-head serialization for strictly idempotent pure-ALU non-RMW
                // scratch-only address-calc+load chains under CORE_W4_CHIMERA while preserving
                // strict head-ordering for RMW/non-idempotent macros, Stack-RAT, and ustate transitions!
                nxt_mm_v[desc_wr_index[a]]     = cvm_active_c &&
                                                 ((is_cvm_hdr_v && !dbuf_bits[a][8] &&
                                                   !(CORE_W4_CHIMERA && mfirst_idemp_v)) ||
                                                  cvm_fe_stack_rat_en_w ||
                                                  (cvm_dbuf_ent_meta_c[a][12:5] != 8'd0));
                if (is_cvm_hdr_v && !dbuf_bits[a][8]) begin
                  if (!is_scratch_only_v || (|(cur_wr_e8_v & macro_rd_e8_v))) begin
                    mfirst_idemp_v = 1'b0;
                  end else begin
                    macro_rd_e8_v = macro_rd_e8_v | (cur_rd_e8_v & ~macro_wr_e8_v);
                    macro_wr_e8_v = macro_wr_e8_v | cur_wr_e8_v;
                  end
                end
              end
            end
          end
          rob_cvm_no_irq_q    <= nxt_no_irq_v;
          rob_cvm_gfirst_q    <= nxt_gfirst_v;
          rob_cvm_glast_q     <= nxt_glast_v;
          rob_cvm_mid_macro_q <= nxt_mm_v;
          cvm_mfirst_idemp_q  <= mfirst_idemp_v;
          cvm_macro_rd_e8_q   <= macro_rd_e8_v;
          cvm_macro_wr_e8_q   <= macro_wr_e8_v;
        end
      end
      assign rob_head0_cvm_no_irq_w = cvm_active_c && rob_head_valid[0] &&
                                      (rob_cvm_no_irq_q[rob_head_index[0]] ||
                                       !rob_cvm_gfirst_q[rob_head_index[0]]);
      assign rob_head0_cvm_pc_adj_w = rob_cvm_pc_adj_q[rob_head_index[0]];
      assign rob_cvm_mid_macro_w    = rob_cvm_mid_macro_q;
      assign rob_cvm_gfirst_w       = rob_cvm_gfirst_q;
      assign rob_cvm_glast_w        = rob_cvm_glast_q;

      // P0-7B + R2-P0-2: Exact per-ROB entry (ustate, sp) and signed 8-bit branch PC delta shadow ring
      localparam int unsigned CVM_IQ_IDX_W = (CORE_DBUF_DEPTH <= 1) ? 1 : $clog2(CORE_DBUF_DEPTH);
      function automatic logic [CVM_IQ_IDX_W-1:0] cvm_iq_wrap(input logic [CVM_IQ_IDX_W:0] sum_in);
        return (sum_in >= (CVM_IQ_IDX_W+1)'(CORE_DBUF_DEPTH))
             ? CVM_IQ_IDX_W'(sum_in - (CVM_IQ_IDX_W+1)'(CORE_DBUF_DEPTH))
             : sum_in[CVM_IQ_IDX_W-1:0];
      endfunction

      logic [CVM_IQ_IDX_W-1:0]    cvm_iq_head_q;
      logic [CORE_DBUF_CNT_W-1:0] cvm_iq_occ_q;
      logic [12:0]                cvm_iq_meta_mem_q    [0:CORE_DBUF_DEPTH-1];
      logic [12:0]                cvm_iq_out_meta_c    [0:CORE_ALLOC_N-1];
      logic [12:0]                cvm_r1_meta_q        [0:CORE_ALLOC_N-1];
      logic [7:0]                 cvm_iq_pc_adj_mem_q  [0:CORE_DBUF_DEPTH-1];
      logic [7:0]                 cvm_iq_out_pc_adj_c  [0:CORE_ALLOC_N-1];
      logic [7:0]                 cvm_r1_pc_adj_q      [0:CORE_ALLOC_N-1];
      logic [7:0]                 cvm_dbuf_pc_adj_c    [0:CORE_ALLOC_N-1];
      logic [CORE_DBUF_DEPTH-1:0] cvm_iq_linmem_mem_q;
      logic [CORE_ALLOC_N-1:0]    cvm_iq_out_linmem_c;
      logic [CORE_ALLOC_N-1:0]    cvm_r1_linmem_q;
      logic [CORE_DBUF_DEPTH-1:0] cvm_iq_ztso_mem_q;
      logic [CORE_ALLOC_N-1:0]    cvm_iq_out_ztso_c;
      logic [CORE_ALLOC_N-1:0]    cvm_r1_ztso_q;
      logic [CORE_DBUF_DEPTH-1:0] cvm_iq_is_call_native_mem_q;
      logic [CORE_ALLOC_N-1:0]    cvm_r1_is_call_native_q;
      logic [CVM_EMIT_W*4-1:0]    cvm_br_reg_ext_w, cvm_adapt_reg_ext_c;
      logic [CORE_DECODE_W*4-1:0] cvm_inj_reg_ext_pad_c;
      logic [CVM_EMIT_W*2-1:0]    cvm_br_uv_up_w, cvm_adapt_uv_up_c;
      logic [CORE_DECODE_W*2-1:0] cvm_inj_uv_up_pad_c;
      logic [CVM_EMIT_W-1:0]      cvm_br_is_uexit_w, cvm_adapt_is_uexit_c;
      logic [CORE_DECODE_W-1:0]   cvm_inj_is_uexit_pad_c;
      logic [7:0]                 cvm_br_uexit_reason_w, cvm_adapt_uexit_reason_c;
      logic [31:0]                cvm_br_uexit_raw_w, cvm_adapt_uexit_raw_c;
      logic [3:0]                 cvm_iq_reg_ext_mem_q      [0:CORE_DBUF_DEPTH-1];
      logic [3:0]                 cvm_r1_reg_ext_q          [0:CORE_ALLOC_N-1];
      logic [1:0]                 cvm_iq_uv_up_mem_q        [0:CORE_DBUF_DEPTH-1];
      logic [1:0]                 cvm_r1_uv_up_q            [0:CORE_ALLOC_N-1];
      logic [CORE_DBUF_DEPTH-1:0] cvm_iq_is_uexit_mem_q;
      logic [CORE_ALLOC_N-1:0]    cvm_iq_out_is_uexit_c, cvm_r1_is_uexit_q;
      logic [7:0]                 cvm_iq_uexit_reason_mem_q [0:CORE_DBUF_DEPTH-1];
      logic [7:0]                 cvm_iq_out_uexit_reason_c [0:CORE_ALLOC_N-1];
      logic [7:0]                 cvm_r1_uexit_reason_q     [0:CORE_ALLOC_N-1];
      logic [31:0]                cvm_iq_uexit_raw_mem_q    [0:CORE_DBUF_DEPTH-1];
      logic [31:0]                cvm_iq_out_uexit_raw_c    [0:CORE_ALLOC_N-1];
      logic [31:0]                cvm_r1_uexit_raw_q        [0:CORE_ALLOC_N-1];

      assign cvm_inj_has_uexit_w = |cvm_inj_is_uexit_pad_c;

      always_comb begin : comb_cvm_iq_meta_rd
        for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
          logic [CVM_IQ_IDX_W-1:0] ridx_v;
          ridx_v = cvm_iq_wrap({1'b0, cvm_iq_head_q} + (CVM_IQ_IDX_W+1)'(a));
          cvm_iq_out_meta_c[a]         = cvm_iq_meta_mem_q[ridx_v];
          cvm_dbuf_ent_meta_c[a]       = CORE_PIPE_RENAME ? cvm_r1_meta_q[a] : cvm_iq_out_meta_c[a];
          cvm_iq_out_pc_adj_c[a]       = cvm_iq_pc_adj_mem_q[ridx_v];
          cvm_dbuf_pc_adj_c[a]         = CORE_PIPE_RENAME ? cvm_r1_pc_adj_q[a] : cvm_iq_out_pc_adj_c[a];
          cvm_iq_out_linmem_c[a]       = cvm_iq_linmem_mem_q[ridx_v];
          cvm_dbuf_is_linmem_w[a]      = CORE_PIPE_RENAME ? cvm_r1_linmem_q[a] : cvm_iq_out_linmem_c[a];
          cvm_dbuf_from_bridge_w[a]    = cvm_active_c || chimera_inj_en_i;
          cvm_iq_out_ztso_c[a]         = cvm_iq_ztso_mem_q[ridx_v];
          cvm_dbuf_ztso_w[a]           = CORE_PIPE_RENAME ? cvm_r1_ztso_q[a] : cvm_iq_out_ztso_c[a];
          cvm_iq_out_is_call_native_w[a] = cvm_iq_is_call_native_mem_q[ridx_v];
          cvm_dbuf_is_call_native_w[a]   = CORE_PIPE_RENAME ? cvm_r1_is_call_native_q[a] : cvm_iq_out_is_call_native_w[a];
          cvm_iq_out_reg_ext_w[a]      = cvm_iq_reg_ext_mem_q[ridx_v];
          cvm_dbuf_reg_ext_w[a]        = CORE_PIPE_RENAME ? cvm_r1_reg_ext_q[a] : cvm_iq_out_reg_ext_w[a];
          cvm_iq_out_uv_up_w[a]        = cvm_iq_uv_up_mem_q[ridx_v];
          cvm_dbuf_uv_up_w[a]          = CORE_PIPE_RENAME ? cvm_r1_uv_up_q[a] : cvm_iq_out_uv_up_w[a];
          cvm_iq_out_fp80_meta_w[a]    = 8'd0;
          cvm_dbuf_fp80_meta_w[a]      = 8'd0;
          cvm_iq_out_is_uexit_c[a]     = cvm_iq_is_uexit_mem_q[ridx_v];
          cvm_dbuf_is_uexit_w[a]       = CORE_PIPE_RENAME ? cvm_r1_is_uexit_q[a] : cvm_iq_out_is_uexit_c[a];
          cvm_iq_out_uexit_reason_c[a] = cvm_iq_uexit_reason_mem_q[ridx_v];
          cvm_dbuf_uexit_reason_w[a]   = CORE_PIPE_RENAME ? cvm_r1_uexit_reason_q[a] : cvm_iq_out_uexit_reason_c[a];
          cvm_iq_out_uexit_raw_c[a]    = cvm_iq_uexit_raw_mem_q[ridx_v];
          cvm_dbuf_uexit_raw_w[a]      = CORE_PIPE_RENAME ? cvm_r1_uexit_raw_q[a] : cvm_iq_out_uexit_raw_c[a];
        end
      end

      always_ff @(posedge clk) begin : ff_cvm_rob_ent_meta
        if (rst) begin
          cvm_iq_head_q <= {CVM_IQ_IDX_W{1'b0}};
          cvm_iq_occ_q  <= {CORE_DBUF_CNT_W{1'b0}};
          cvm_iq_linmem_mem_q         <= {CORE_DBUF_DEPTH{1'b0}};
          cvm_r1_linmem_q             <= {CORE_ALLOC_N{1'b0}};
          cvm_iq_ztso_mem_q           <= {CORE_DBUF_DEPTH{1'b0}};
          cvm_r1_ztso_q               <= {CORE_ALLOC_N{1'b0}};
          cvm_iq_is_call_native_mem_q <= {CORE_DBUF_DEPTH{1'b0}};
          cvm_r1_is_call_native_q     <= {CORE_ALLOC_N{1'b0}};
          cvm_iq_is_uexit_mem_q       <= {CORE_DBUF_DEPTH{1'b0}};
          cvm_r1_is_uexit_q     <= {CORE_ALLOC_N{1'b0}};
          for (int unsigned qi = 0; qi < CORE_DBUF_DEPTH; qi++) begin
            cvm_iq_meta_mem_q[qi]         <= 13'd0;
            cvm_iq_pc_adj_mem_q[qi]       <= 8'd0;
            cvm_iq_reg_ext_mem_q[qi]      <= 4'd0;
            cvm_iq_uv_up_mem_q[qi]        <= 2'd0;
            cvm_iq_uexit_reason_mem_q[qi] <= 8'd0;
            cvm_iq_uexit_raw_mem_q[qi]    <= 32'd0;
          end
          for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
            cvm_r1_meta_q[a]         <= 13'd0;
            cvm_r1_pc_adj_q[a]       <= 8'd0;
            cvm_r1_reg_ext_q[a]      <= 4'd0;
            cvm_r1_uv_up_q[a]        <= 2'd0;
            cvm_r1_uexit_reason_q[a] <= 8'd0;
            cvm_r1_uexit_raw_q[a]    <= 32'd0;
          end
          for (int unsigned ri = 0; ri < CORE_ROB_N; ri++) begin
            cvm_rob_ent_meta_q[ri] <= 13'd0;
            rob_cvm_pc_adj_q[ri]   <= 8'd0;
          end
        end else begin
          if (dbuf_purge) begin
            cvm_iq_head_q <= {CVM_IQ_IDX_W{1'b0}};
            cvm_iq_occ_q  <= {CORE_DBUF_CNT_W{1'b0}};
          end else if (!dbuf_hold) begin
            logic [CORE_DBUF_CNT_W-1:0] pop_eff_v;
            logic                       do_push_v;
            logic [CVM_IQ_IDX_W-1:0]    tail_v;
            pop_eff_v = CORE_DBUF_CNT_W'(iq_pop_count);
            if (pop_eff_v > CORE_DBUF_CNT_W'(CORE_ALLOC_N)) pop_eff_v = CORE_DBUF_CNT_W'(CORE_ALLOC_N);
            if (pop_eff_v > cvm_iq_occ_q)                   pop_eff_v = cvm_iq_occ_q;
            do_push_v = iq_push_valid && iq_push_ready_raw && (iq_push_count != {CORE_GRP_CNT_W{1'b0}});
            tail_v    = cvm_iq_wrap({1'b0, cvm_iq_head_q} + (CVM_IQ_IDX_W+1)'(cvm_iq_occ_q));
            if (do_push_v) begin
              for (int unsigned k = 0; k < CORE_DECODE_W; k++) begin
                if (CORE_GRP_CNT_W'(k) < iq_push_count) begin
                  logic [CVM_IQ_IDX_W-1:0] widx_v;
                  logic cvm_meta_live_v;
                  widx_v          = cvm_iq_wrap({1'b0, tail_v} + (CVM_IQ_IDX_W+1)'(k));
                  cvm_meta_live_v = cvm_active_c && !chimera_inj_en_i && !cvm_send_fault_c;
                  cvm_iq_meta_mem_q[widx_v]         <= (cvm_active_c && !chimera_inj_en_i) ? cvm_adapt_ent_meta_c : 13'd0;
                  cvm_iq_pc_adj_mem_q[widx_v]       <= cvm_meta_live_v ? cvm_inj_pc_adj_pad_c[k*8 +: 8] : 8'd0;
                  cvm_iq_linmem_mem_q[widx_v]         <= cvm_meta_live_v ? cvm_inj_linmem_pad_c[k] : 1'b0;
                  cvm_iq_ztso_mem_q[widx_v]           <= cvm_meta_live_v ? cvm_inj_ztso_pad_c[k] : 1'b0;
                  cvm_iq_is_call_native_mem_q[widx_v] <= cvm_meta_live_v ? cvm_inj_is_call_native_pad_c[k] : 1'b0;
                  cvm_iq_reg_ext_mem_q[widx_v]      <= cvm_meta_live_v ? cvm_inj_reg_ext_pad_c[k*4 +: 4] : 4'd0;
                  cvm_iq_uv_up_mem_q[widx_v]        <= cvm_meta_live_v ? cvm_inj_uv_up_pad_c[k*2 +: 2] : 2'd0;
                  cvm_iq_is_uexit_mem_q[widx_v]     <= cvm_meta_live_v ? cvm_inj_is_uexit_pad_c[k] : 1'b0;
                  cvm_iq_uexit_reason_mem_q[widx_v] <= (cvm_meta_live_v && cvm_inj_is_uexit_pad_c[k])
                                                       ? cvm_adapt_uexit_reason_c : 8'd0;
                  cvm_iq_uexit_raw_mem_q[widx_v]    <= (cvm_meta_live_v && cvm_inj_is_uexit_pad_c[k])
                                                       ? cvm_adapt_uexit_raw_c : 32'd0;
                end
              end
            end
            cvm_iq_head_q <= cvm_iq_wrap({1'b0, cvm_iq_head_q} + (CVM_IQ_IDX_W+1)'(pop_eff_v));
            cvm_iq_occ_q  <= cvm_iq_occ_q - pop_eff_v +
                             (do_push_v ? CORE_DBUF_CNT_W'(iq_push_count) : {CORE_DBUF_CNT_W{1'b0}});
          end
          if (CORE_PIPE_RENAME && r1_fire_c) begin
            for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
              cvm_r1_meta_q[a]         <= cvm_iq_out_meta_c[a];
              cvm_r1_pc_adj_q[a]       <= cvm_iq_out_pc_adj_c[a];
              cvm_r1_linmem_q[a]         <= cvm_iq_out_linmem_c[a];
              cvm_r1_ztso_q[a]           <= cvm_iq_out_ztso_c[a];
              cvm_r1_is_call_native_q[a] <= cvm_iq_out_is_call_native_w[a];
              cvm_r1_reg_ext_q[a]      <= cvm_iq_out_reg_ext_w[a];
              cvm_r1_uv_up_q[a]        <= cvm_iq_out_uv_up_w[a];
              cvm_r1_is_uexit_q[a]     <= cvm_iq_out_is_uexit_c[a];
              cvm_r1_uexit_reason_q[a] <= cvm_iq_out_uexit_reason_c[a];
              cvm_r1_uexit_raw_q[a]    <= cvm_iq_out_uexit_raw_c[a];
            end
          end
          if (!rob_flush_pulse && !br_rec_fire_c) begin
            for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
              if (desc_wr_valid[a]) begin
                cvm_rob_ent_meta_q[desc_wr_index[a]] <= cvm_dbuf_ent_meta_c[a];
                rob_cvm_pc_adj_q[desc_wr_index[a]]   <= (cvm_active_c && (dbuf_bits[a][31:16] == 16'h4348))
                                                      ? cvm_dbuf_pc_adj_c[a] : 8'd0;
              end
            end
          end
        end
      end

      function automatic logic [CORE_XLEN-1:0] cvm_expand_mem_imm(
          input logic [CORE_IDX_W-1:0]  ridx,
          input logic [CORE_XLEN-1:0]   raw_imm
      );
        logic [3:0]  im_v;
        logic [47:0] hi_v;
        begin
          if (!rob_cvm_imode_en_q[ridx]) begin
            cvm_expand_mem_imm = raw_imm;
          end else begin
            im_v = rob_cvm_imode_q[ridx];
            case (im_v)
              4'd1:    hi_v = csr_slinmem_base[63:16];
              4'd2:    hi_v = csr_slinmem_base[63:16] + 48'd1;
              4'd3:    hi_v = cvm_vreg_base_pa_eff_c[63:16];
              4'd4, 4'd5, 4'd6, 4'd7,
              4'd8, 4'd9, 4'd10, 4'd11: begin
                logic [2:0] didx_f_v;
                didx_f_v = 3'(im_v - 4'd4);
                hi_v     = cvm_hi_dict_q[didx_f_v];
              end
              default: hi_v = raw_imm[63:16];
            endcase
            cvm_expand_mem_imm = {hi_v, raw_imm[15:0]};
          end
        end
      endfunction

      assign disp_mem_imm  = disp_mem_valid  ? cvm_expand_mem_imm(disp_mem_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W],  disp_mem_imm_raw)  : disp_mem_imm_raw;
      assign disp_mem2_imm = disp_mem2_valid ? cvm_expand_mem_imm(disp_mem2_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W], disp_mem2_imm_raw) : disp_mem2_imm_raw;
      assign disp_mem3_imm = disp_mem3_valid ? cvm_expand_mem_imm(disp_mem3_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W], disp_mem3_imm_raw) : disp_mem3_imm_raw;

      assign cvm_drain_for_hold_c = cvm_active_c && ext_admit_hold_i &&
                                    (cvm_fe_macro_inflight_w || cvm_fe_drain_busy_w || cvm_fq_nonempty_c);
      assign cvm_inflight_busy_c  = (cvm_st_q != CVM_IDLE) || (cvm_fe_pack_state_w == 3'd4) ||
                                    !cvm_fe_xcmd_ready_w || cvm_fe_macro_inflight_w ||
                                    cvm_fe_drain_busy_w || cvm_fq_nonempty_c ||
                                    uoc_stream_en_q || cl2_active_c || cvm_stream_exit_redir_q ||
                                    cvm_smc_busy_w || cvm_smc_replay_pend_q;
      assign cvm_iq_ready_c = cvm_active_c && dbuf_room && !dbuf_hold && !dbuf_purge &&
                              (!ext_admit_hold_i || cvm_drain_for_hold_c) && cvm_hi_dict_room_c;

      mosaic_chimera_uop_bridge #(
          .EMIT_W     (CVM_EMIT_W),
          .XLEN       (CORE_XLEN),
          .REG_OUT_EN (1'b0)
      ) u_cvm_bridge (
          .chimera_active_i      (cvm_active_c),
          .emit_valid_i          (cvm_eff_emit_valid_c),
          .emit_class_i          (cvm_emit_class_w),
          .emit_domain_i         (cvm_emit_domain_w),
          .emit_rd_i             (cvm_emit_rd_w),
          .emit_rs1_i            (cvm_emit_rs1_w),
          .emit_rs2_i            (cvm_emit_rs2_w),
          .emit_rs3_i            (cvm_emit_rs3_w),
          .emit_imm_i            (cvm_emit_imm_w),
          .emit_pc_i             (cvm_bridge_pc_c),
          .emit_op_i             (cvm_emit_op_w),
          .emit_mem_size_i       (cvm_emit_msz_w),
          .emit_aux_ctrl_i       (cvm_emit_aux_w),
          .emit_use_imm_i        (cvm_emit_use_imm_w),
          .emit_is_amo_i         (cvm_emit_is_amo_w),
          .emit_amo_aq_i         (cvm_emit_amo_aq_w),
          .emit_amo_rl_i         (cvm_emit_amo_rl_w),
          .emit_is_ext_alu_i     (cvm_emit_is_ext_alu_w),
          .emit_op_flag0_i       (cvm_emit_flag0_w),
          .emit_op_flag1_i       (cvm_emit_flag1_w),
          .trap_valid_i          (cvm_eff_trap_valid_c),
          .oob_trap_i            (cvm_fe_oob_trap_w),
          .trap_pc_i             (cvm_fe_trap_pc_w),
          .virtual_trap_i        ((cvm_fe_trap_code_w == 8'd28) || (cvm_fe_trap_code_w == 8'd29)),
          .sys_intercept_mask_i  (csr_ssys_intercept[31:0]),
          .emit_sys_intercept_i  (cvm_eff_sys_int_c),
          .emit_macro_first_i    (cvm_emit_macro_first_w),
          .emit_macro_last_i     (cvm_emit_macro_last_w),
          .emit_guest_len_i      (cvm_emit_glen_w),
          .emit_wr_aux6_i        (cvm_emit_wr_aux6_w),
          .emit_rd_aux6_i        (cvm_emit_rd_aux6_w),
          .emit_no_irq_i         (cvm_emit_no_irq_w),
          .guest_meta_pack_en_i  (1'b1),
          .vec_vlen256_en_i      (cvm_active_omni_cfg_q[8]),
          .ext_rat_en_i          (cvm_ext_rat_en_c),
          .uexit_en_i            (uexit_hw_en_c),
          .trap_code_i           (cvm_fe_trap_code_w),
          .clk_i                 (clk),
          .rst_n_i               (!rst),
          .flush_i               (cvm_redir_valid_c || rob_flush_pulse),
          .inj_ready_i           (CVM_WIDE_ADAPT ? cvm_fq_enq_ready_c : (cvm_iq_ready_c && !cvm_send_fault_c)),
          .inj_en_o              (),
          .inj_valid_o           (cvm_br_inj_valid_w),
          .inj_count_o           (cvm_br_inj_count_w),
          .inj_pc_o              (cvm_br_inj_pc_w),
          .inj_ctl_o             (cvm_br_inj_ctl_w),
          .inj_len_o             (cvm_br_inj_len_w),
          .inj_bits_o            (cvm_br_inj_bits_w),
          .inj_sys_intercept_o   (),
          .inj_cfi_trap_o        (),
          .inj_cfi_kind_o        (),
          .inj_tag_valid_o       (),
          .inj_tag_pmm_o         (),
          .inj_tag_meta_o        (),
          .inj_reg_ext_o         (cvm_br_reg_ext_w),
          .inj_uv_upper_mode_o   (cvm_br_uv_up_w),
          .inj_is_uexit_o        (cvm_br_is_uexit_w),
          .inj_uexit_reason_o    (cvm_br_uexit_reason_w),
          .inj_uexit_raw_o       (cvm_br_uexit_raw_w),
          .inj_is_call_native_o  (cvm_br_is_call_native_w),
          .emit_ready_o          (cvm_br_emit_ready_w)
      );

      /* verilator lint_off UNUSEDSIGNAL */
      logic [CVM_EMIT_W*32-1:0] cvm_br_inj_bits_aug_c;
      /* verilator lint_on UNUSEDSIGNAL */
      always_comb begin : p_cvm_aug_vfix_bits
        localparam int unsigned CVM_LANE_W = (CVM_EMIT_W <= 1) ? 1 : $clog2(CVM_EMIT_W);
        int unsigned               slot_v;
        logic [CVM_EMIT_W-1:0]     gfirst_v, glast_v;
        logic                      seen_first_v, cold_cont_v, cold_more_v, same_prev_v;
        logic [63:0]               prev_pc_v;
        logic [CVM_LANE_W-1:0]     last_k_v;
        slot_v                = 0;
        cvm_br_inj_bits_aug_c = cvm_br_inj_bits_w;
        cvm_br_pc_adj_c       = {(CVM_EMIT_W*8){1'b0}};
        cvm_br_linmem_c       = {CVM_EMIT_W{1'b0}};
        cvm_br_ztso_c         = {CVM_EMIT_W{1'b0}};
        cold_cont_v           = !s2_hit_good_c && (cvm_uoc_alt_meta_w[52] || cvm_uoc_alt_meta_w[54]);
        cold_more_v           = !s2_hit_good_c && (cvm_uoc_alt_meta_w[51] || cvm_uoc_alt_meta_w[53]);
        gfirst_v              = {CVM_EMIT_W{1'b1}};
        glast_v               = {CVM_EMIT_W{1'b1}};
        seen_first_v          = 1'b0;
        same_prev_v           = 1'b0;
        prev_pc_v             = 64'd0;
        last_k_v              = {CVM_LANE_W{1'b0}};
        for (int unsigned k = 0; k < CVM_EMIT_W; k++) begin
          if (cvm_eff_emit_valid_c[k]) begin
            same_prev_v = seen_first_v && (cvm_emit_pc_w[k*64 +: 64] == prev_pc_v);
            gfirst_v[k] = cvm_emit_macro_first_w[k] && !same_prev_v && !(!seen_first_v && cold_cont_v);
            glast_v[k]  = cvm_emit_macro_last_w[k];
            if (same_prev_v) begin
              glast_v[last_k_v] = 1'b0;
            end
            seen_first_v = 1'b1;
            prev_pc_v    = cvm_emit_pc_w[k*64 +: 64];
            last_k_v     = CVM_LANE_W'(k);
          end
        end
        if (seen_first_v && cold_more_v) begin
          glast_v[last_k_v] = 1'b0;
        end
        for (int unsigned k = 0; k < CVM_EMIT_W; k++) begin
          if (cvm_eff_emit_valid_c[k] && (slot_v < CVM_EMIT_W)) begin
            if (cvm_br_inj_bits_w[slot_v*32 + 16 +: 16] == 16'h4348) begin
              cvm_br_inj_bits_aug_c[slot_v*32 + 4] = gfirst_v[k];
              cvm_br_inj_bits_aug_c[slot_v*32 + 5] = glast_v[k];
              cvm_br_pc_adj_c[slot_v*8 +: 8]       = cvm_emit_pc_w[k*64 +: 8] - cvm_bridge_pc_c[k*64 +: 8];
              cvm_br_linmem_c[slot_v]              = cvm_emit_is_linmem_w[k];
              cvm_br_ztso_c[slot_v]                = (cvm_emit_ztso_w[k] || cvm_fe_ztso_en_w) &&
                                                     (ztso_en_c || !cvm_fe_stack_rat_en_w);
              if (!cvm_active_omni_cfg_q[8] &&
                  (cvm_emit_class_w[k*3 +: 3] == 3'd7) &&
                  cvm_emit_aux_w[k*3 + 2]) begin
                cvm_br_inj_bits_aug_c[slot_v*32 + 6] = !cvm_emit_flag0_w[k];
                cvm_br_inj_bits_aug_c[slot_v*32 + 7] =  cvm_emit_flag0_w[k];
              end
            end
            slot_v = slot_v + 1;
          end
        end
      end

      assign cvm_send_fault_c = cvm_active_c && !uoc_stream_en_q && !cvm_stream_exit_redir_q &&
                                cvm_win_fault_w && !cvm_fq_nonempty_c &&
                                !cvm_fe_drain_busy_w && !(|cvm_eff_emit_valid_c) &&
                                !cvm_eff_trap_valid_c && !cvm_br_inj_valid_w &&
                                !cvm_fault_sent_q && !cvm_redir_valid_c;
      assign cvm_fault_pc_c   = cvm_fe_in_prog_w ? cvm_fe_start_pc_w
                                                 : (cvm_win_valid_w ? cvm_win_pc_w : cvm_win_fault_vaddr_w);
      always_comb begin : p_cvm_fault_ctl
        cvm_fault_ctl_c                   = '0;
        cvm_fault_ctl_c.valid             = 1'b1;
        cvm_fault_ctl_c.illegal           = 1'b0;
        cvm_fault_ctl_c.is_system         = 1'b1;
        cvm_fault_ctl_c.is_fetch_fault    = 1'b1;
        cvm_fault_ctl_c.fetch_fault_cause = cvm_win_fault_cause_w;
      end

      // Wave 27 (P0-POD-PACK-01): Decoupled 4-wide guest -> CORE_DECODE_W native injection adapter.
      // When CORE_DECODE_W <= CVM_EMIT_W (W4/W2/W1): literal 0-cycle direct pass-through (0 behavior change!).
      // When CORE_DECODE_W >  CVM_EMIT_W (W8): 2-entry elastic feed queue with 0-cycle empty bypass,
      // zero-padded upper lanes, preserved branch/PFIFO metadata, and starvation telemetry.
      logic [CORE_DECODE_W*CORE_XLEN-1:0]     cvm_inj_pc_pad_c;
      logic [CORE_DECODE_W*CORE_CTL_BITS-1:0] cvm_inj_ctl_pad_c;
      logic [CORE_DECODE_W*3-1:0]             cvm_inj_len_pad_c;
      logic [CORE_DECODE_W*32-1:0]            cvm_inj_bits_pad_c;

      logic                 cvm_src_has_br_c, cvm_src_pred_t_c, cvm_src_is_call_c, cvm_src_is_ret_c;
      logic [CORE_XLEN-1:0] cvm_src_pred_pc_c;
      assign cvm_src_has_br_c  = (s2_hit_good_c && s2_has_br_c) ||
                                 (!uoc_stream_en_q && !s2_hit_good_c && !cvm_active_omni_cfg_q[9] && (cvm_cold_has_jal_c || cvm_cold_ret_pred_ok_c));
      assign cvm_src_pred_t_c  = s2_hit_good_c ? s2_br_pred_taken_c : (cvm_cold_has_jal_c || cvm_cold_ret_pred_ok_c);
      assign cvm_src_pred_pc_c = s2_hit_good_c ? s2_true_next_pc_c : cvm_cold_zero_drain_pc_c;
      assign cvm_src_is_call_c = s2_hit_good_c ? (s2_is_call_c || s2_is_ind_call_c) : cvm_cold_is_call_c;
      assign cvm_src_is_ret_c  = s2_hit_good_c ? s2_is_ret_c : cvm_cold_is_ret_c;

      if (CVM_WIDE_ADAPT) begin : g_cvm_wide_adapt
        localparam int unsigned CVM_PAD_LANES = CORE_DECODE_W - CVM_EMIT_W;
        logic [1:0]                          cvm_fq_cnt_q;
        logic                                cvm_fq_head_q, cvm_fq_tail_q;
        logic [CVM_CNT_W-1:0]                cvm_fq_count_q   [0:1];
        logic [CVM_EMIT_W*CORE_XLEN-1:0]     cvm_fq_pc_q      [0:1];
        logic [CVM_EMIT_W*CORE_CTL_BITS-1:0] cvm_fq_ctl_q     [0:1];
        logic [CVM_EMIT_W*3-1:0]             cvm_fq_len_q     [0:1];
        logic [CVM_EMIT_W*32-1:0]            cvm_fq_bits_q    [0:1];
        logic [CVM_EMIT_W*8-1:0]             cvm_fq_pc_adj_q  [0:1];
        logic [CVM_EMIT_W-1:0]               cvm_fq_linmem_q  [0:1];
        logic [CVM_EMIT_W-1:0]               cvm_fq_ztso_q    [0:1];
        logic [CVM_EMIT_W-1:0]               cvm_fq_call_nat_q[0:1];
        logic [CVM_EMIT_W*4-1:0]             cvm_fq_reg_ext_q [0:1];
        logic [CVM_EMIT_W*2-1:0]             cvm_fq_uv_up_q   [0:1];
        logic [CVM_EMIT_W-1:0]               cvm_fq_is_uexit_q[0:1];
        logic [7:0]                          cvm_fq_uexit_r_q [0:1];
        logic [31:0]                         cvm_fq_uexit_w_q [0:1];
        logic                                cvm_fq_has_br_q  [0:1];
        logic                                cvm_fq_pred_t_q  [0:1];
        logic                                cvm_fq_is_call_q [0:1];
        logic                                cvm_fq_is_ret_q  [0:1];
        logic [CORE_XLEN-1:0]                cvm_fq_pred_pc_q [0:1];
        logic [CORE_XLEN-1:0]                cvm_fq_bpu_pc_q  [0:1];
        logic [18:0]                         cvm_fq_pf_meta_q [0:1];
        logic [12:0]                         cvm_fq_ent_meta_q[0:1];
        logic                                cvm_fq_canon_q   [0:1];

        logic cvm_fq_flush_c, cvm_fq_bypass_c, cvm_fq_in_fire_c, cvm_fq_enq_c, cvm_fq_pop_c;

        assign cvm_fq_nonempty_c  = (cvm_fq_cnt_q != 2'd0);
        assign cvm_fq_flush_c     = !cvm_active_c || cvm_redir_valid_c || rob_flush_pulse;
        assign cvm_fq_enq_ready_c = cvm_active_c && !cvm_send_fault_c && (cvm_fq_cnt_q < 2'd2);
        assign cvm_fq_bypass_c    = !cvm_fq_nonempty_c && cvm_iq_ready_c && !cvm_send_fault_c;
        assign cvm_fq_in_fire_c   = cvm_br_inj_valid_w && cvm_fq_enq_ready_c && !cvm_fq_flush_c;
        assign cvm_fq_enq_c       = cvm_fq_in_fire_c && !cvm_fq_bypass_c;
        assign cvm_fq_pop_c       = cvm_fq_nonempty_c && cvm_iq_ready_c && !cvm_send_fault_c && !cvm_fq_flush_c;

        // Clock-only unreset payload array (guarded by cvm_fq_cnt_q)
        always_ff @(posedge clk) begin : ff_cvm_fq_pay
          if (cvm_fq_enq_c) begin
            cvm_fq_count_q[cvm_fq_tail_q]   <= cvm_br_inj_count_w;
            cvm_fq_pc_q[cvm_fq_tail_q]      <= cvm_br_inj_pc_w;
            cvm_fq_ctl_q[cvm_fq_tail_q]     <= cvm_br_inj_ctl_w;
            cvm_fq_len_q[cvm_fq_tail_q]     <= cvm_br_inj_len_w;
            cvm_fq_bits_q[cvm_fq_tail_q]    <= cvm_br_inj_bits_aug_c;
            cvm_fq_pc_adj_q[cvm_fq_tail_q]  <= cvm_br_pc_adj_c;
            cvm_fq_linmem_q[cvm_fq_tail_q]  <= cvm_br_linmem_c;
            cvm_fq_ztso_q[cvm_fq_tail_q]    <= cvm_br_ztso_c;
            cvm_fq_call_nat_q[cvm_fq_tail_q]<= cvm_br_is_call_native_w;
            cvm_fq_reg_ext_q[cvm_fq_tail_q] <= cvm_br_reg_ext_w;
            cvm_fq_uv_up_q[cvm_fq_tail_q]   <= cvm_br_uv_up_w;
            cvm_fq_is_uexit_q[cvm_fq_tail_q]<= cvm_br_is_uexit_w;
            cvm_fq_uexit_r_q[cvm_fq_tail_q] <= cvm_br_uexit_reason_w;
            cvm_fq_uexit_w_q[cvm_fq_tail_q] <= cvm_br_uexit_raw_w;
            cvm_fq_has_br_q[cvm_fq_tail_q]  <= cvm_src_has_br_c;
            cvm_fq_pred_t_q[cvm_fq_tail_q]  <= cvm_src_pred_t_c;
            cvm_fq_is_call_q[cvm_fq_tail_q] <= cvm_src_is_call_c;
            cvm_fq_is_ret_q[cvm_fq_tail_q]  <= cvm_src_is_ret_c;
            cvm_fq_pred_pc_q[cvm_fq_tail_q] <= cvm_src_pred_pc_c;
            cvm_fq_bpu_pc_q[cvm_fq_tail_q]  <= cvm_enq_bpu_pc_c;
            cvm_fq_pf_meta_q[cvm_fq_tail_q] <= {cvm_enq_bht_idx_c, cvm_enq_post_us_c, cvm_enq_post_sp_c};
            cvm_fq_ent_meta_q[cvm_fq_tail_q]<= cvm_enq_ent_meta_c;
            cvm_fq_canon_q[cvm_fq_tail_q]   <= cvm_enq_canon_c;
          end
        end

        always_ff @(posedge clk) begin : ff_cvm_fq_ctl
          if (rst || cvm_fq_flush_c) begin
            cvm_fq_cnt_q  <= 2'd0;
            cvm_fq_head_q <= 1'b0;
            cvm_fq_tail_q <= 1'b0;
          end else begin
            if (cvm_fq_enq_c) cvm_fq_tail_q <= ~cvm_fq_tail_q;
            if (cvm_fq_pop_c) cvm_fq_head_q <= ~cvm_fq_head_q;
            cvm_fq_cnt_q <= cvm_fq_cnt_q + {1'b0, cvm_fq_enq_c} - {1'b0, cvm_fq_pop_c};
          end
        end

        assign cvm_adapt_valid_c   = cvm_fq_nonempty_c ? 1'b1 : cvm_br_inj_valid_w;
        assign cvm_adapt_count_c   = cvm_fq_nonempty_c ? cvm_fq_count_q[cvm_fq_head_q]   : cvm_br_inj_count_w;
        assign cvm_adapt_pc_c      = cvm_fq_nonempty_c ? cvm_fq_pc_q[cvm_fq_head_q]      : cvm_br_inj_pc_w;
        assign cvm_adapt_ctl_c     = cvm_fq_nonempty_c ? cvm_fq_ctl_q[cvm_fq_head_q]     : cvm_br_inj_ctl_w;
        assign cvm_adapt_len_c     = cvm_fq_nonempty_c ? cvm_fq_len_q[cvm_fq_head_q]     : cvm_br_inj_len_w;
        assign cvm_adapt_bits_c    = cvm_fq_nonempty_c ? cvm_fq_bits_q[cvm_fq_head_q]    : cvm_br_inj_bits_aug_c;
        assign cvm_adapt_pc_adj_c      = cvm_fq_nonempty_c ? cvm_fq_pc_adj_q[cvm_fq_head_q]   : cvm_br_pc_adj_c;
        assign cvm_adapt_linmem_c      = cvm_fq_nonempty_c ? cvm_fq_linmem_q[cvm_fq_head_q]   : cvm_br_linmem_c;
        assign cvm_adapt_ztso_c        = cvm_fq_nonempty_c ? cvm_fq_ztso_q[cvm_fq_head_q]     : cvm_br_ztso_c;
        assign cvm_adapt_is_call_native_c = cvm_fq_nonempty_c ? cvm_fq_call_nat_q[cvm_fq_head_q] : cvm_br_is_call_native_w;
        assign cvm_adapt_reg_ext_c     = cvm_fq_nonempty_c ? cvm_fq_reg_ext_q[cvm_fq_head_q]  : cvm_br_reg_ext_w;
        assign cvm_adapt_uv_up_c       = cvm_fq_nonempty_c ? cvm_fq_uv_up_q[cvm_fq_head_q]    : cvm_br_uv_up_w;
        assign cvm_adapt_is_uexit_c    = cvm_fq_nonempty_c ? cvm_fq_is_uexit_q[cvm_fq_head_q] : cvm_br_is_uexit_w;
        assign cvm_adapt_uexit_reason_c= cvm_fq_nonempty_c ? cvm_fq_uexit_r_q[cvm_fq_head_q]  : cvm_br_uexit_reason_w;
        assign cvm_adapt_uexit_raw_c   = cvm_fq_nonempty_c ? cvm_fq_uexit_w_q[cvm_fq_head_q]  : cvm_br_uexit_raw_w;
        assign cvm_adapt_has_br_c  = cvm_fq_nonempty_c ? cvm_fq_has_br_q[cvm_fq_head_q]  : cvm_src_has_br_c;
        assign cvm_adapt_pred_t_c  = cvm_fq_nonempty_c ? cvm_fq_pred_t_q[cvm_fq_head_q]  : cvm_src_pred_t_c;
        assign cvm_adapt_is_call_c = cvm_fq_nonempty_c ? cvm_fq_is_call_q[cvm_fq_head_q] : cvm_src_is_call_c;
        assign cvm_adapt_is_ret_c  = cvm_fq_nonempty_c ? cvm_fq_is_ret_q[cvm_fq_head_q]  : cvm_src_is_ret_c;
        assign cvm_adapt_pred_pc_c = cvm_fq_nonempty_c ? cvm_fq_pred_pc_q[cvm_fq_head_q] : cvm_src_pred_pc_c;
        assign cvm_adapt_bpu_pc_c  = cvm_fq_nonempty_c ? cvm_fq_bpu_pc_q[cvm_fq_head_q]  : cvm_enq_bpu_pc_c;
        assign cvm_adapt_pf_meta_c = cvm_fq_nonempty_c ? cvm_fq_pf_meta_q[cvm_fq_head_q] : {cvm_enq_bht_idx_c, cvm_enq_post_us_c, cvm_enq_post_sp_c};
        assign cvm_adapt_ent_meta_c= cvm_fq_nonempty_c ? cvm_fq_ent_meta_q[cvm_fq_head_q]: cvm_enq_ent_meta_c;
        assign cvm_adapt_canon_c   = cvm_fq_nonempty_c ? cvm_fq_canon_q[cvm_fq_head_q]   : cvm_enq_canon_c;

        assign cvm_inj_pc_pad_c    = {{(CVM_PAD_LANES*CORE_XLEN){1'b0}},     cvm_adapt_pc_c};
        assign cvm_inj_ctl_pad_c   = {{(CVM_PAD_LANES*CORE_CTL_BITS){1'b0}}, cvm_adapt_ctl_c};
        assign cvm_inj_len_pad_c   = {{(CVM_PAD_LANES*3){1'b0}},             cvm_adapt_len_c};
        assign cvm_inj_bits_pad_c   = {{(CVM_PAD_LANES*32){1'b0}},            cvm_adapt_bits_c};
        assign cvm_inj_pc_adj_pad_c   = {{(CVM_PAD_LANES*8){1'b0}},             cvm_adapt_pc_adj_c};
        assign cvm_inj_linmem_pad_c   = {{(CVM_PAD_LANES){1'b0}},               cvm_adapt_linmem_c};
        assign cvm_inj_ztso_pad_c     = {{(CVM_PAD_LANES){1'b0}},               cvm_adapt_ztso_c};
        assign cvm_inj_is_call_native_pad_c = {{(CVM_PAD_LANES){1'b0}},         cvm_adapt_is_call_native_c};
        assign cvm_inj_reg_ext_pad_c  = {{(CVM_PAD_LANES*4){1'b0}},             cvm_adapt_reg_ext_c};
        assign cvm_inj_uv_up_pad_c    = {{(CVM_PAD_LANES*2){1'b0}},             cvm_adapt_uv_up_c};
        assign cvm_inj_is_uexit_pad_c = {{(CVM_PAD_LANES){1'b0}},               cvm_adapt_is_uexit_c};

        assign cvm_feed_starve_pulse_c = cvm_active_c && !chimera_inj_en_i && !wfi_halt &&
                                         !recovering && !redirect_valid && !br_rec_fire_c && !rob_flush_pulse &&
                                         cvm_iq_ready_c && !cvm_adapt_valid_c && !cvm_send_fault_c &&
                                         (dbuf_occupancy < CORE_DBUF_CNT_W'(CORE_ALLOC_N));
      end else begin : g_cvm_direct_adapt
        assign cvm_fq_nonempty_c       = 1'b0;
        assign cvm_fq_enq_ready_c      = cvm_iq_ready_c && !cvm_send_fault_c;
        assign cvm_adapt_valid_c       = cvm_br_inj_valid_w;
        assign cvm_adapt_count_c       = cvm_br_inj_count_w;
        assign cvm_adapt_pc_c          = cvm_br_inj_pc_w;
        assign cvm_adapt_ctl_c         = cvm_br_inj_ctl_w;
        assign cvm_adapt_len_c         = cvm_br_inj_len_w;
        assign cvm_adapt_bits_c        = cvm_br_inj_bits_aug_c;
        assign cvm_adapt_pc_adj_c      = cvm_br_pc_adj_c;
        assign cvm_adapt_linmem_c      = cvm_br_linmem_c;
        assign cvm_adapt_ztso_c        = cvm_br_ztso_c;
        assign cvm_adapt_is_call_native_c = cvm_br_is_call_native_w;
        assign cvm_adapt_reg_ext_c     = cvm_br_reg_ext_w;
        assign cvm_adapt_uv_up_c       = cvm_br_uv_up_w;
        assign cvm_adapt_is_uexit_c    = cvm_br_is_uexit_w;
        assign cvm_adapt_uexit_reason_c= cvm_br_uexit_reason_w;
        assign cvm_adapt_uexit_raw_c   = cvm_br_uexit_raw_w;
        assign cvm_adapt_has_br_c      = cvm_src_has_br_c;
        assign cvm_adapt_pred_t_c      = cvm_src_pred_t_c;
        assign cvm_adapt_is_call_c     = cvm_src_is_call_c;
        assign cvm_adapt_is_ret_c      = cvm_src_is_ret_c;
        assign cvm_adapt_pred_pc_c     = cvm_src_pred_pc_c;
        assign cvm_adapt_bpu_pc_c      = cvm_enq_bpu_pc_c;
        assign cvm_adapt_pf_meta_c     = {cvm_enq_bht_idx_c, cvm_enq_post_us_c, cvm_enq_post_sp_c};
        assign cvm_adapt_ent_meta_c    = cvm_enq_ent_meta_c;
        assign cvm_adapt_canon_c       = cvm_enq_canon_c;
        assign cvm_inj_pc_pad_c        = cvm_adapt_pc_c[0 +: CORE_DECODE_W*CORE_XLEN];
        assign cvm_inj_ctl_pad_c       = cvm_adapt_ctl_c[0 +: CORE_DECODE_W*CORE_CTL_BITS];
        assign cvm_inj_len_pad_c       = cvm_adapt_len_c[0 +: CORE_DECODE_W*3];
        assign cvm_inj_bits_pad_c      = cvm_adapt_bits_c[0 +: CORE_DECODE_W*32];
        assign cvm_inj_pc_adj_pad_c    = cvm_adapt_pc_adj_c[0 +: CORE_DECODE_W*8];
        assign cvm_inj_linmem_pad_c    = cvm_adapt_linmem_c[0 +: CORE_DECODE_W];
        assign cvm_inj_ztso_pad_c      = cvm_adapt_ztso_c[0 +: CORE_DECODE_W];
        assign cvm_inj_is_call_native_pad_c = cvm_adapt_is_call_native_c[0 +: CORE_DECODE_W];
        assign cvm_inj_reg_ext_pad_c   = cvm_adapt_reg_ext_c[0 +: CORE_DECODE_W*4];
        assign cvm_inj_uv_up_pad_c     = cvm_adapt_uv_up_c[0 +: CORE_DECODE_W*2];
        assign cvm_inj_is_uexit_pad_c  = cvm_adapt_is_uexit_c[0 +: CORE_DECODE_W];
        assign cvm_feed_starve_pulse_c = 1'b0;
      end

      logic [CORE_GRP_CNT_W-1:0] cvm_clamped_cnt_c;
      assign cvm_clamped_cnt_c = (CORE_GRP_CNT_W'(cvm_adapt_count_c) > CORE_GRP_CNT_W'(CORE_DECODE_W))
                               ? CORE_GRP_CNT_W'(CORE_DECODE_W)
                               : CORE_GRP_CNT_W'(cvm_adapt_count_c);

      assign eff_chimera_inj_en_c    = chimera_inj_en_i || cvm_active_c;
      assign eff_chimera_inj_valid_c = chimera_inj_en_i ? chimera_inj_valid_i
                                     : (cvm_send_fault_c ? 1'b1 : cvm_adapt_valid_c);
      assign eff_chimera_inj_count_c = chimera_inj_en_i ? chimera_inj_count_i
                                     : (cvm_send_fault_c ? CORE_GRP_CNT_W'(1) : cvm_clamped_cnt_c);
      assign eff_chimera_inj_pc_c    = chimera_inj_en_i ? chimera_inj_pc_i
                                     : (cvm_send_fault_c ? {{((CORE_DECODE_W-1)*CORE_XLEN){1'b0}}, cvm_fault_pc_c}
                                                         : cvm_inj_pc_pad_c);
      assign eff_chimera_inj_ctl_c   = chimera_inj_en_i ? chimera_inj_ctl_i
                                     : (cvm_send_fault_c ? {{((CORE_DECODE_W-1)*CORE_CTL_BITS){1'b0}}, cvm_fault_ctl_c}
                                                         : cvm_inj_ctl_pad_c);
      assign eff_chimera_inj_len_c   = chimera_inj_en_i ? chimera_inj_len_i
                                     : (cvm_send_fault_c ? {{((CORE_DECODE_W-1)*3){1'b0}}, 3'd4}
                                                         : cvm_inj_len_pad_c);
      assign eff_chimera_inj_bits_c  = chimera_inj_en_i ? chimera_inj_bits_i
                                     : (cvm_send_fault_c ? {(CORE_DECODE_W*32){1'b0}}
                                                         : cvm_inj_bits_pad_c);
      assign o_cvm_beat_ctr_o        = cvm_beat_ctr_w;


  /* verilator lint_on PINCONNECTEMPTY */
  /* verilator lint_on UNUSEDPARAM */
endmodule : mosaic_core_chimera_legacy_fe

`default_nettype wire
