// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_core_chimera_v31_fe -- Active W4 v3.1 Unified Shared-Track II=1 Chimera Frontend (R01 == 0)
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

module mosaic_core_chimera_v31_fe
  import mosaic_core_internal_pkg::*;
#(
    parameter logic [63:0]           RESET_PC = '0,
    parameter bit                    USE_ICS55_HARD_SRAM = 1'b0,
    parameter bit                    COLD_SHADOW_BANK_EN = 1'b0,
    parameter bit                    HIER_MMU_V31_EN = 1'b0,
    parameter bit                    LEGACY_PVM_FE_EN = 1'b0,
    parameter bit                    L2_UOC_EN = 1'b0,
    parameter bit                    CORE_BR_EXEC_RECOVER = 1'b0,
    parameter bit                    CORE_FUSION_2TO1 = 1'b0,
    parameter int unsigned           FE_PREFUS_W = 1,
    parameter int unsigned           FE_PREFUS_CNT_W = 1,
    parameter int unsigned           CORE_BR_CKPT_W = 1,
    parameter int unsigned           CORE_BR_CKPT_N = 1,
    parameter bit                    CORE_PIPE_RENAME = 1'b0,
    parameter int unsigned           FE_PFIFO_N = 1,
    parameter int unsigned           FE_PFIFO_CNT_W = 1,
    parameter int unsigned           CORE_BOT_N = 1,
    parameter int unsigned           CORE_BOT_W = 1
) (
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                              arb_sys_redirect,
    input  logic [CORE_ALLOC_N-1:0]           bot_alloc_take_c,
    input  logic [CORE_BOT_N-1:0]             bot_res_taken_q,
    input  logic [CORE_XLEN-1:0]              bot_target_q [0:CORE_BOT_N-1],
    input  logic [CORE_ALLOC_N*CORE_BR_CKPT_W-1:0] br_ckpt_id_flat_c,
    input  logic [CORE_ALLOC_N-1:0]           br_ckpt_take_c,
    input  logic                              br_rec_fire_c,
    input  logic [CORE_BR_CKPT_W-1:0]         br_rec_id_c,
    input  logic [CORE_IDX_W-1:0]             br_rec_idx_c,
    input  logic [CORE_XLEN-1:0]              br_rec_tgt_c,
    input  logic [CORE_ROB_N-1:0]             br_rec_younger_mask_c,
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
    input  logic                              coh_wr_pre_retire_q,
    input  logic [63:0]                       csr_hgatp,
    input  logic [63:0]                       csr_hgatp_prev_q,
    input  logic [21:0]                       csr_mhook_ctrl,
    input  logic [63:0]                       csr_mhook_mask_match,
    input  logic [63:0]                       csr_mhook_target_pc,
    input  logic                              csr_mhook_we_pulse,
    input  logic                              csr_pmp_or_sec_we_c,
    input  logic [1:0]                        csr_priv,
    input  logic [63:0]                       csr_satp,
    input  logic [63:0]                       csr_scfg_chimera,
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
    input  logic                              cvm_ext_rat_en_c,
    input  logic [31:0]                       dbuf_bits [0:CORE_ALLOC_N-1],
    input  mosaic_pkg::decode_ctl_t           dbuf_ctl [0:CORE_ALLOC_N-1],
    input  logic                              dbuf_hold,
    input  logic [2:0]                        dbuf_len [0:CORE_ALLOC_N-1],
    input  logic [CORE_DBUF_CNT_W-1:0]        dbuf_occupancy,
    input  logic [CORE_XLEN-1:0]              dbuf_pc [0:CORE_ALLOC_N-1],
    input  logic                              dbuf_purge,
    input  logic                              dc_inv_busy_w,
    input  logic [CORE_IDX_W-1:0]             desc_wr_index [0:CORE_ALLOC_N-1],
    input  logic                              desc_wr_valid [0:CORE_ALLOC_N-1],
    input  logic [CORE_XLEN-1:0]              disp_mem2_imm_raw,
    input  logic [CORE_XLEN-1:0]              disp_mem3_imm_raw,
    input  logic [CORE_XLEN-1:0]              disp_mem_imm_raw,
    input  logic                              ext_admit_hold_i,
    input  logic [63:0]                       ext_write_addr,
    input  logic                              ext_write_valid,
    input  logic                              fe_any_redir_c,
    input  logic                              fe_bpu_en_i,
    input  logic                              fe_fast_fetch_en_i,
    input  logic [CORE_RET_N-1:0]             fe_head_unrec_misp_c,
    input  logic                              fe_lbuf_ic_req_valid_c,
    input  logic                              fe_lbuf_req_q,
    input  logic [FE_PFIFO_CNT_W-1:0]         fe_pf_cnt_q,
    input  logic [CORE_ALLOC_N-1:0]           fe_pf_rd_taken_c,
    input  logic [CORE_XLEN-1:0]              fe_pf_rd_target_c [0:CORE_ALLOC_N-1],
    input  logic [31:0]                       fe_pkt_bits_c [0:FE_PREFUS_W-1],
    input  logic [FE_PREFUS_W-1:0]            fe_pkt_fault_c,
    input  logic [2:0]                        fe_pkt_len_c [0:FE_PREFUS_W-1],
    input  logic [CORE_XLEN-1:0]              fe_pkt_pc_c [0:FE_PREFUS_W-1],
    input  logic [FE_PREFUS_W-1:0]            fe_pkt_pmp_c,
    input  logic [FE_PREFUS_CNT_W-1:0]        fe_pkt_push_count_c,
    input  logic                              fe_pkt_push_fire_c,
    input  logic                              fe_pkt_push_valid_c,
    input  logic [CORE_BOT_W-1:0]             fe_rob_bot_idx_q [0:CORE_ROB_N-1],
    input  logic [CORE_ROB_N-1:0]             fe_rob_is_ctrl_q,
    input  logic [CORE_XLEN-1:0]              fe_ta_redir_pc_c,
    input  logic [CORE_XLEN-1:0]              fetch_pc_q,
    input  logic                              fetch_redir_valid,
    input  logic                              fetch_xl_go_c,
    input  logic [1:0]                        fetch_xl_state_q,
    input  logic                              fetch_xlate_active_c,
    input  logic [31:0]                       fp_int_borrow_ctr_q,
    input  logic [CORE_GRP_CNT_W-1:0]         fus_iq_push_count,
    input  logic                              ic_cpu_req_ready,
    input  mosaic_uop_pkg::mem_rsp_t          ic_cpu_rsp,
    input  logic [CORE_CACHE_LINE_BYTES*8-1:0] ic_cpu_rsp_line,
    input  logic [CORE_L1I_WAY_W-1:0]         ic_cpu_rsp_line_way_w,
    input  logic                              ic_cpu_rsp_valid,
    input  logic                              ic_inv_busy_w,
    input  logic [CORE_L1I_LINE_IDX_W-1:0]    ic_inv_hit_line_idx_w,
    input  logic                              ic_inv_hit_valid_w,
    input  logic                              ic_mem_req_cpu_w,
    input  logic                              ic_mem_req_valid_w,
    input  mosaic_uop_pkg::mem_req_t          ic_mem_req_w,
    input  logic [127:0]                      ic_refill_beat_data_w,
    input  logic [1:0]                        ic_refill_beat_idx_w,
    input  logic                              ic_refill_beat_valid_w,
    input  logic [CORE_L1I_LINE_IDX_W-1:0]    ic_refill_line_idx_w,
    input  logic                              icache_flush,
    input  logic [CORE_POP_CNT_W-1:0]         iq_pop_count,
    input  logic [CORE_GRP_CNT_W-1:0]         iq_push_count,
    input  logic                              iq_push_ready_raw,
    input  logic                              iq_push_valid,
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
    input  logic                              loc_snoop_all_i,
    input  logic                              pmp_gnt_cvm_c,
    input  logic                              pmp_shared_allow_w,
    input  logic                              pmp_shared_base_uni_w,
    input  logic                              pmp_smepmp_active_c,
    input  logic                              pmp_table_active_c,
    input  logic                              r1_fire_c,
    input  logic [CORE_XLEN-1:0]              redirect_pc,
    input  logic                              redirect_valid,
    input  logic [CORE_XLEN-1:0]              rob_br_pc_c [0:CORE_RET_N-1],
    input  logic                              rob_flush_pulse,
    input  logic [CORE_IDX_W-1:0]             rob_head_index [0:CORE_RET_N-1],
    input  logic [CORE_XLEN-1:0]              rob_head_pc [0:CORE_RET_N-1],
    input  logic                              rob_head_replay_c,
    input  logic                              rob_head_valid [0:CORE_RET_N-1],
    input  logic                              rob_retire_ack [0:CORE_RET_N-1],
    input  logic                              rst,
    input  logic                              sys_exc,
    input  logic                              sys_fence_i_q,
    input  logic                              sys_redir_req_valid,
    input  logic                              sys_wb_valid,
    input  logic                              tlb_hfence_gvma_valid,
    input  logic                              tlb_hfence_vvma_valid,
    input  logic                              tlb_satp_write,
    input  logic                              tlb_sfence_valid,
    input  logic                              trap_decision,
    input  logic                              trap_is_irq,
    input  logic                              uexit_hw_en_c,
    input  logic                              v31_smt_tb_fault_contain_c,
    input  logic                              w22_dmem_wr_inv_c,
    input  logic [63:0]                       w22_dmem_wr_pa_c,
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



      // =====================================================================
      // W4 Chimera-Omni v3.1 Unified Shared-Track II=1 Frontend
      //   - Zero ParseVM dark silicon (6x 512x64 + 16x 256x128 = 22 macros vs 32)
      //   - Track A: 0-bubble Native-ISA Slot 0 + M-locked Escapement Hook CAM
      //              + Shared D3 Macro-Fusion Telemetry
      //   - Track B: L2->L1I bndry_predec + 2-Line Prefetch II=1 D0->D1/D2->D3
      //              + Shared 1024x4 L1-UOC + SW-loaded Stack-RAT (R01 == 0)
      //   - Dual-Track Pure-Native SMT 4+4 Co-Execution via mosaic_dual_fe_arb
      // =====================================================================
      localparam int unsigned V31_EMIT_W = (CORE_DECODE_W > 4) ? 4 : CORE_DECODE_W;
      localparam int unsigned V31_CNT_W  = $clog2(V31_EMIT_W + 1);

      localparam logic [2:0] V31_FT_IDLE      = 3'd0;
      localparam logic [2:0] V31_FT_ITLB_REQ  = 3'd1;
      localparam logic [2:0] V31_FT_ITLB_WAIT = 3'd2;
      localparam logic [2:0] V31_FT_PMP_CHK   = 3'd3;
      localparam logic [2:0] V31_FT_IC_REQ    = 3'd4;
      localparam logic [2:0] V31_FT_IC_RSP    = 3'd5;

      localparam logic [1:0] V31_HK_IDLE      = 2'd0;
      localparam logic [1:0] V31_HK_INJECT    = 2'd1;
      localparam logic [1:0] V31_HK_WAIT_OUT  = 2'd2;
      localparam logic [1:0] V31_HK_TRAP_WAIT = 2'd3;

      // ----------------------------------- 1. Mode, CSR Config & Flush State
      logic        v31_active_prev_q;
      logic        v31_enter_pulse_c;
      logic        v31_exit_pulse_c;
      logic [7:0]  v31_mode_key_c;
      logic [2:0]  v31_cfg_slot_id_c;
      logic        v31_slot_switch_c;
      logic [1:0]  v31_bp_mode_c;
      logic        v31_srat_en_c;
      logic        v31_smt_coexec_en_c;
      logic        v31_uoc_dis_c;
      logic        v31_uoc_en_c;
      logic        v31_ztso_guest_en_c;
      logic        v31_tb_endian_swap_c;
      logic        v31_has_delay_slot_c;
      logic [5:0]  v31_d3_sp_reg_id_c;
      logic        v31_hook_en_c;
      logic        v31_d3_fuse_en_c;

      logic [31:0] v31_pack_hash_q;
      logic [7:0]  v32_patch_epoch_q;
      logic [2:0]  v31_srat_entry_top_q;
      logic [31:0] v31_beat_ctr_q;
      logic [15:0] v31_uoc_hit_ctr_q;
      logic [15:0] v31_hook_hit_ctr_q;
      logic [15:0] v31_d3_fused_ctr_q;
      logic [15:0] v31_d3_elided_ctr_q;
      logic [15:0] v31_smt_t1_issue_ctr_q;
      logic [15:0] v31_smt_coissue_ctr_q;
      logic        v31_s0_d3_counted_q;

      assign cvm_active_c        = !chimera_inj_en_i &&
                                   (csr_scfg_chimera[10:3] != 8'd0) &&
                                   (csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_U);
      assign v31_mode_key_c      = cvm_active_c ? csr_scfg_chimera[10:3] : 8'd0;
      assign v31_enter_pulse_c   = cvm_active_c && !v31_active_prev_q;
      assign v31_exit_pulse_c    = !cvm_active_c && v31_active_prev_q;
      assign v31_cfg_slot_id_c   = (csr_v31_cfg[2:0] == 3'd0) ? 3'd1 : csr_v31_cfg[2:0];
      assign v31_bp_mode_c       = csr_v31_cfg[4:3];
      assign v31_srat_en_c       = csr_v31_cfg[5];
      assign v31_smt_coexec_en_c = csr_v31_cfg[6] && !cvm_active_c && !chimera_inj_en_i && fe_fast_fetch_en_i;
      assign v31_uoc_dis_c       = csr_scfg_chimera[11] || csr_v31_cfg[7];
      // Chimera v3.2 (CO-P0-04): L1-UOC enabled with srat_en==1 (ToS-balanced & ToS-resolved!)
      assign v31_uoc_en_c        = cvm_active_c && !v31_uoc_dis_c;
      assign v31_ztso_guest_en_c = csr_v31_cfg[8];
      assign v31_tb_endian_swap_c = csr_v31_cfg[9];
      assign v31_has_delay_slot_c = csr_v31_cfg[10];
      assign v31_d3_sp_reg_id_c  = csr_v31_cfg[16:11];
      assign v31_hook_en_c       = csr_mhook_ctrl[21] && !cvm_active_c && !chimera_inj_en_i && fe_fast_fetch_en_i;
      assign v31_d3_fuse_en_c    = !csr_scfg_chimera[15];

      // Coherence / TLB / SMC invalidation conditions
      logic v31_tlb_or_all_inv_c;
      logic v31_smc_store_hit_c;
      logic [63:0] v31_smc_store_pa_c;
      assign v31_tlb_or_all_inv_c = icache_flush || (sys_wb_valid && !sys_exc && sys_fence_i_q) ||
                                    tlb_satp_write || tlb_sfence_valid ||
                                    tlb_hfence_vvma_valid || tlb_hfence_gvma_valid ||
                                    (csr_v != csr_v_prev_q) ||
                                    (csr_vsatp != csr_vsatp_prev_q) || (csr_hgatp != csr_hgatp_prev_q) ||
                                    csr_pmp_or_sec_we_c || loc_snoop_all_i;
      assign v31_smc_store_hit_c  = cvm_active_c && (w22_dmem_wr_inv_c || ext_write_valid);
      assign v31_smc_store_pa_c   = ext_write_valid ? ext_write_addr : w22_dmem_wr_pa_c;
      assign cvm_ic_inv_valid_w   = v31_smc_store_hit_c && !icache_flush && !ic_inv_busy_w;
      assign cvm_ic_inv_addr_w    = v31_smc_store_pa_c;
      assign cvm_ic_flush_req_w   = 1'b0;

      // Pack v3 CSR Command Decoder + Drain-Safe FMT_CFG_WE + 8-Entry Generic Stack-RAT Rule Table
      logic        v31_cmd_bp_lut_we_c;
      logic        v31_cmd_slot_we_c;
      logic        v31_cmd_l1_we_c;
      logic        v31_cmd_l1_clr_c;
      logic        v31_cmd_cam_we_c;
      logic        v31_cmd_tpl_we_c;
      logic        v31_cmd_fmt_req_c;
      logic        v31_cmd_bp_flush_c;
      logic        v31_cmd_srat_rule_we_c;
      logic        v31_cmd_smt_ctrl_c;
      logic        v31_cmd_srat_rst_c;
      logic        v31_tbl_mutated_c;

      logic        v31_fmt_pend_q;
      logic        v31_fmt_fire_q;
      logic [3:0]  v31_fmt_idx_q;
      logic [40:0] v31_fmt_data_q;

      // 8-entry SW-loaded generic Stack-RAT opcode-byte matcher (strictly R01 == 0!)
      // Entry bits: [31]=valid, [30:23]=mask, [22:15]=match, [14:12]=op, [11:9]=idx,
      //             [8:7]=tag, [6:4]=src0, [3:1]=src1, [0]=is_branch
      logic [31:0] v31_srat_rule_q [0:7];

      assign v31_cmd_bp_lut_we_c    = csr_v31_cmd_valid && (csr_v31_cmd_data[3:0] == 4'd1);
      assign v31_cmd_slot_we_c      = csr_v31_cmd_valid && (csr_v31_cmd_data[3:0] == 4'd2);
      assign v31_cmd_l1_we_c        = csr_v31_cmd_valid && (csr_v31_cmd_data[3:0] == 4'd3);
      assign v31_cmd_l1_clr_c       = csr_v31_cmd_valid && (csr_v31_cmd_data[3:0] == 4'd4);
      assign v31_cmd_cam_we_c       = csr_v31_cmd_valid && (csr_v31_cmd_data[3:0] == 4'd5);
      assign v31_cmd_tpl_we_c       = csr_v31_cmd_valid && (csr_v31_cmd_data[3:0] == 4'd6);
      assign v31_cmd_fmt_req_c      = csr_v31_cmd_valid && (csr_v31_cmd_data[3:0] == 4'd7);
      assign v31_cmd_bp_flush_c     = csr_v31_cmd_valid && (csr_v31_cmd_data[3:0] == 4'd8);
      assign v31_cmd_srat_rule_we_c = csr_v31_cmd_valid && (csr_v31_cmd_data[3:0] == 4'd9);
      assign v31_cmd_smt_ctrl_c     = csr_v31_cmd_valid && (csr_v31_cmd_data[3:0] == 4'd10);
      assign v31_cmd_srat_rst_c     = csr_v31_cmd_valid && (csr_v31_cmd_data[3:0] == 4'd11);
      assign v31_tbl_mutated_c      = v31_cmd_bp_lut_we_c || v31_cmd_slot_we_c || v31_cmd_l1_we_c ||
                                      v31_cmd_l1_clr_c || v31_cmd_cam_we_c || v31_cmd_tpl_we_c ||
                                      v31_cmd_fmt_req_c || v31_fmt_pend_q || v31_cmd_srat_rule_we_c;

      // ----------------------------------- 2. Forward Wire Declarations for u_v31_fe
      logic              v31_pipe_busy_w;
      logic              v31_hk_locked_w;
      logic              v31_s0_ready_w;
      logic [3:0]        v31_s0_hook_hit_w;
      logic [3:0][1:0]   v31_s0_hook_slot_w;
      logic [3:0][9:0]   v31_s0_hook_tag_w;
      logic              v31_s0_hook_redir_w;
      logic              v31_bp_refill_busy_w;
      logic              v31_bp_refill_ready_w;
      logic              v31_bp_refill_drop_w;
      logic              v31_bp_refill_commit_w;
      logic [2:0]        v31_bp_active_slot_w;
      assign v31_slot_switch_c   = (v31_cfg_slot_id_c != v31_bp_active_slot_w);
      logic [7:0]        v31_bp_active_epoch_w;
      logic              v31_tb_bndry_rd_ready_w;
      logic              v31_tb_bndry_rd_valid_w;
      logic [63:0]       v31_tb_bndry_rd_bits_w;
      logic [7:0]        v31_tb_bndry_rd_epoch_w;
      logic              v31_tb_d0_busy_w;
      logic              v31_tb_d0_resp_valid_w;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [6:0]        v31_tb_d0_next_off_w;
      /* verilator lint_on UNUSEDSIGNAL */
      logic              v31_tb_d0_line_done_w;
      logic              v31_tb_d0_strad_valid_w;
      logic [119:0]      v31_tb_d0_strad_bytes_w;
      logic [3:0]        v31_tb_d0_strad_len_w;
      logic [3:0]        v31_tb_d0_strad_need_w;
      logic              v31_tb_d0_repair_valid_w;
      logic [63:0]       v31_tb_d0_repair_bits_w;
      logic [3:0][7:0]   v31_tb_d0_lane_byte0_w;
      logic [2:0]        v31_ms_srat_top_w;
      logic [7:0]        v31_ms_pred_mask_w;
      logic [2:0]        v31_ms_pred_cnt_w;
      logic              v31_ms_defer_valid_w;
      logic [3:0]        v31_ms_bd_illegal_w;
      logic [3:0]        v31_fe_out_valid_w;
      logic [3:0][111:0] v31_fe_out_uop_w;
      logic [3:0][63:0]  v31_fe_out_pc_w;
      logic [3:0]        v31_fe_out_mfirst_w;
      logic [3:0]        v31_fe_out_mlast_w;
      logic [3:0]        v31_fe_out_fused_w;
      logic [3:0][3:0]   v31_fe_out_sec_delta_w;
      logic [2:0]        v31_fe_out_slot_id_w;
      logic [3:0]        v31_fe_out_trap_w;
      logic [1:0]        v31_fe_out_fused_cnt_w;
      logic [1:0]        v31_fe_out_elided_cnt_w;
      logic [3:0]        v31_smt_t1_out_valid_w;
      logic [3:0][111:0] v31_smt_t1_out_uop_w;
      logic [3:0][63:0]  v31_smt_t1_out_pc_w;
      logic [3:0]        v31_smt_t1_out_mfirst_w;
      logic [3:0]        v31_smt_t1_out_mlast_w;
      logic [2:0]        v31_smt_t1_out_slot_id_w;
      logic [3:0]        v31_smt_t1_out_trap_w;

      // Drain-safe FMT_CFG_WE: registered 1-cycle pulse strictly after u_v31_fe pipe_busy_o == 0!
      // (zero combinational loop between v31_pipe_busy_w and d1_fmt_cfg_we_i!)

      // ----------------------------------- 3. Slot-0 Hook CAM Sequencer (Track A)
      logic [1:0]  v31_hk_st_q;
      logic [63:0] v31_hk_pc_q;
      logic [31:0] v31_hk_insn_q;
      logic [3:0]  v31_hk_len_q;
      logic [1:0]  v31_hk_priv_q;
      logic        v31_hk_any_hit_c;
      logic        v31_hk_l0_hit_c;
      logic [1:0]  v31_hk_first_idx_c;
      logic        v31_hk_out_fire_c;
      logic        v31_hk_milli_c;
      logic        v31_hk_trap_c;
      logic        v31_hk_inj_valid_c;

      logic [3:0]        v31_s0_valid_c;
      logic [3:0][63:0]  v31_s0_pc_c;
      logic [3:0][31:0]  v31_s0_insn_c;
      logic [3:0][3:0]   v31_s0_len_c;
      logic [1:0]        v31_s0_priv_c;
      logic              v31_s0_flush_c;
      logic              v31_smt_auth_one_q;
      logic              v31_smt_ft_trap_pend_q;

      always_comb begin : comb_v31_s0_in
        v31_s0_valid_c = 4'b0000;
        v31_s0_pc_c    = '0;
        v31_s0_insn_c  = '0;
        v31_s0_len_c   = '0;
        v31_s0_priv_c  = csr_priv;
        if (v31_hk_st_q == V31_HK_INJECT) begin
          v31_s0_valid_c    = 4'b0001;
          v31_s0_pc_c[0]    = v31_hk_pc_q;
          v31_s0_insn_c[0]  = v31_hk_insn_q;
          v31_s0_len_c[0]   = v31_hk_len_q;
          v31_s0_priv_c     = v31_hk_priv_q;
        end else if ((v31_hk_st_q == V31_HK_IDLE) && !v31_fmt_pend_q && !cvm_active_c && !chimera_inj_en_i &&
                     !(!v31_hook_en_c && (v31_smt_ft_trap_pend_q || v31_smt_auth_one_q)) &&
                     fe_fast_fetch_en_i && fe_pkt_push_valid_c && !fe_any_redir_c && !dbuf_purge) begin
          for (int unsigned l = 0; l < 4; l++) begin
            if ((l < FE_PREFUS_W) && (l < int'(fe_pkt_push_count_c)) &&
                !fe_pkt_fault_c[l] && !fe_pkt_pmp_c[l]) begin
              v31_s0_valid_c[l] = 1'b1;
              v31_s0_pc_c[l]    = fe_pkt_pc_c[l];
              v31_s0_insn_c[l]  = fe_pkt_bits_c[l];
              v31_s0_len_c[l]   = {1'b0, fe_pkt_len_c[l]};
            end
          end
        end
      end

      always_comb begin : comb_v31_hk_scan
        v31_hk_any_hit_c   = v31_hook_en_c && (v31_hk_st_q == V31_HK_IDLE) && (|v31_s0_hook_hit_w);
        v31_hk_l0_hit_c    = v31_hk_any_hit_c && v31_s0_hook_hit_w[0];
        v31_hk_first_idx_c = 2'd0;
        if (v31_s0_hook_hit_w[0])      v31_hk_first_idx_c = 2'd0;
        else if (v31_s0_hook_hit_w[1]) v31_hk_first_idx_c = 2'd1;
        else if (v31_s0_hook_hit_w[2]) v31_hk_first_idx_c = 2'd2;
        else                           v31_hk_first_idx_c = 2'd3;
      end

      assign v31_s0_hook_en_w        = v31_hook_en_c;
      assign v31_s0_hk_trim_valid_c  = v31_hk_any_hit_c && !v31_hk_l0_hit_c;
      assign v31_s0_hk_trim_cnt_c    = FE_PREFUS_CNT_W'(v31_hk_first_idx_c);
      assign v31_s0_hk_hold_native_c = v31_hk_l0_hit_c || (v31_hk_st_q != V31_HK_IDLE);
      assign v31_hk_inj_valid_c      = (v31_hk_st_q == V31_HK_WAIT_OUT) && (|v31_fe_out_valid_w);
      assign v31_hk_milli_c          = v31_hk_inj_valid_c && v31_fe_out_trap_w[0] && (csr_mhook_target_pc != 64'd0);
      assign v31_hk_trap_c           = v31_hk_inj_valid_c && v31_fe_out_trap_w[0] && (csr_mhook_target_pc == 64'd0);
      assign v31_s0_flush_c          = fe_any_redir_c || rob_flush_pulse || dbuf_purge ||
                                       v31_hk_any_hit_c || v31_cmd_bp_flush_c;

      // ----------------------------------- 4. Track-B Fetch, Auth, 2-Line Prefetch & UOC
      logic [2:0]   v31_ft_st_q;
      logic         v31_ft_for_nxt_q;
      logic         v31_ft_ic_stale_q;
      logic [63:0]  v31_ft_va_q;
      logic [63:0]  v31_ft_pa_q;
      logic [1:0]   v31_ft_pbmt_q;
      logic         v31_ft_fault_v_q;
      logic         v31_ft_fault_sent_q;
      logic [4:0]   v31_ft_fault_cause_q;
      logic [63:0]  v31_ft_fault_pc_q;
      logic [63:0]  v31_ft_fault_tval_q;
      logic [63:0]  v31_ft_fault_htval_q;
      logic [63:0]  v31_ft_fault_htinst_q;

      // Single-page ITLB+PMP execute auth cache (eliminates per-line walks on 96 KiB!)
      logic         v31_auth_v_q;
      logic [51:0]  v31_auth_vpn_q;
      logic [51:0]  v31_auth_ppn_q;
      logic [1:0]   v31_auth_pbmt_q;
      logic         v31_auth_pmp_uni_q;

      // Guest fetch PC & 2-line ping-pong buffer (cur_buf + nxt_buf) + straddle handoff
      logic [63:0]  v31_tb_pc_q;
      logic         v31_cur_v_q;
      logic [57:0]  v31_cur_va_q;
      logic [9:0]   v31_cur_lidx_q;
      logic [511:0] v31_cur_data_q;
      logic [5:0]   v31_cur_off_q;
      logic         v31_cur_bndry_req_q;
      logic         v31_cur_bndry_wait_q;
      logic         v31_cur_bndry_v_q;
      logic [63:0]  v31_cur_bndry_bits_q;
      logic         v31_tb_wait_d0_q;

      logic         v31_nxt_v_q;
      logic [57:0]  v31_nxt_va_q;
      logic [9:0]   v31_nxt_lidx_q;
      logic [511:0] v31_nxt_data_q;

      logic         v31_strad_v_q;
      logic [119:0] v31_strad_bytes_q;
      logic [3:0]   v31_strad_len_q;
      logic [3:0]   v31_strad_need_q;
      logic [63:0]  v31_strad_pc_q;

      // Shared 1024x4 L1-UOC streaming control
      logic         v31_uoc_probe_need_q;
      logic         v31_uoc_s2_v_q;
      logic         v31_uoc_stream_q;
      logic [63:0]  v31_uoc_lk_pc_c;
      logic         v31_uoc_lk_valid_c;
      logic         v31_uoc_lk_hold_c;
      logic         v31_uoc_lk_hit_w;
      logic         v31_uoc_use_hit_c;
      logic [3:0]   v31_uoc_uop_valid_w;
      logic [11:0]  v31_uoc_uop_cls_w;
      logic [7:0]   v31_uoc_uop_dom_w;
      logic [23:0]  v31_uoc_uop_rd_w;
      logic [23:0]  v31_uoc_uop_rs1_w;
      logic [23:0]  v31_uoc_uop_rs2_w;
      logic [23:0]  v31_uoc_uop_rs3_w;
      logic [23:0]  v31_uoc_uop_op_w;
      logic [11:0]  v31_uoc_uop_msz_w;
      logic [11:0]  v31_uoc_uop_aux_w;
      logic [3:0]   v31_uoc_uop_uimm_w;
      logic [3:0]   v31_uoc_uop_amo_w;
      logic [3:0]   v31_uoc_uop_aq_w;
      logic [3:0]   v31_uoc_uop_rl_w;
      logic [3:0]   v31_uoc_uop_linmem_w;
      logic [3:0]   v31_uoc_uop_flag0_w;
      logic [3:0]   v31_uoc_uop_flag1_w;
      logic [3:0]   v31_uoc_uop_ztso_w;
      logic [3:0]   v31_uoc_uop_waux_w;
      logic [3:0]   v31_uoc_uop_raux_w;
      logic [3:0]   v31_uoc_uop_ext_w;
      logic [3:0]   v31_uoc_uop_mfirst_w;
      logic [3:0]   v31_uoc_uop_mlast_w;
      logic [3:0]   v31_uoc_uop_noirq_w;
      logic [23:0]  v31_uoc_uop_pcoff_w;
      logic [255:0] v31_uoc_uop_imm_w;
      logic [2:0]   v31_uoc_tail_kind_w;
      logic [63:0]  v31_uoc_fall_pc_w;
      logic [63:0]  v31_uoc_br_tgt_w;
      logic         v31_uoc_any_oob_w;
      logic         v31_uoc_scrub_busy_w;

      // Deferred mid-bundle trap latch (preserves exact program order if lane k>0 traps)
      logic         v31_defer_trap_q;
      logic [63:0]  v31_defer_trap_pc_q;

      // Pure-Native SMT 4+4 Track-B Fetcher, Auth (ITLB+PMP+PMA) & Thread-Isolation State
      logic         v31_smt_run_q;
      logic [63:0]  v31_smt_pc_q;
      logic [15:0]  v31_smt_rem_q;
      logic [15:0]  v31_smt_emit_rem_q;
      logic [63:0]  v31_smt_arch_pc_q;
      logic [15:0]  v31_smt_arch_rem_q;
      logic [63:0]  v31_ta_arch_pc_q;
      logic [63:0]  v31_ta_disp_pc_q;
      logic [63:0]  v31_tb_disp_pc_q;
      logic [15:0]  v31_tb_disp_rem_q;
      logic [63:0]  v31_ckpt_ta_pc_q  [0:CORE_BR_CKPT_N-1];
      logic [63:0]  v31_ckpt_tb_pc_q  [0:CORE_BR_CKPT_N-1];
      logic [15:0]  v31_ckpt_tb_rem_q [0:CORE_BR_CKPT_N-1];
      logic         v31_unckpt_redir_tb_q;
      logic [2:0]   v31_smt_ft_st_q;
      logic         v31_smt_ic_stale_q;
      logic [63:0]  v31_smt_ft_pa_q;
      logic [1:0]   v31_smt_ft_pbmt_q;
      logic         v31_smt_pmp_uni_q;
      logic [63:0]  v31_smt_auth_pc_q;
      logic         v31_smt_trap_pend_q;
      logic [63:0]  v31_smt_trap_pc_q;
      logic [63:0]  v31_smt_ft_trap_pc_q;
      logic [3:0]   v31_smt_pipe_drain_q;
      logic         v31_smt_tb_pipe_empty_c;
      logic         v31_smt_fault_q;
      logic [1:0]   v31_smt_start_priv_q;
      logic         v31_smt_start_v_q;
      logic         v31_smt_line_v_q;
      logic [57:0]  v31_smt_line_va_q;
      logic [511:0] v31_smt_line_data_q;
      logic [5:0]   v31_smt_off_q;
      logic         v31_smt_wait_d0_q;
      logic         v31_smt_flush_t1_c;
      logic         v31_smt_abort_c;
      logic         v31_smt_need_line_c;
      logic         v31_smt_pma_ok_c;
      logic         v31_smt_pmp_need_c;
      logic         v31_smt_pmp_deny_c;
      logic         v31_smt_pmp_pass_c;
      logic [63:0]  v31_smt_arch_pc_nxt_c;
      logic [15:0]  v31_smt_arch_rem_nxt_c;
      logic [63:0]  v31_ta_arch_pc_nxt_c;

      logic         v31_tb_redir_c;
      logic [63:0]  v31_tb_redir_pc_c;
      logic         v31_tb_flush_c;

      assign v31_tb_redir_c    = cvm_active_c && (fetch_redir_valid || br_rec_fire_c ||
                                                  v31_enter_pulse_c || v31_fmt_pend_q || v31_fmt_fire_q ||
                                                  v31_tlb_or_all_inv_c || v31_smc_store_hit_c);
      assign v31_tb_redir_pc_c = fetch_redir_valid ? redirect_pc
                               : (br_rec_fire_c ? br_rec_tgt_c
                               : (v31_enter_pulse_c ? fetch_pc_q : v31_tb_pc_q));
      assign v31_smt_flush_t1_c = v31_cmd_smt_ctrl_c && csr_v31_cmd_data[6];
      assign v31_tb_flush_c     = rob_flush_pulse || v31_tb_redir_c || v31_exit_pulse_c ||
                                  (v31_smt_coexec_en_c && br_rec_fire_c) ||
                                  v31_fmt_pend_q || v31_fmt_fire_q || v31_cmd_srat_rst_c || v31_cmd_bp_flush_c ||
                                  v31_smt_flush_t1_c || v31_slot_switch_c;

      assign v31_ft_fault_tval_v_w = v31_ft_fault_v_q;
      assign v31_ft_fault_pc_w     = v31_ft_fault_pc_q;
      assign v31_ft_fault_tval_w   = v31_ft_fault_tval_q;
      assign v31_ft_fault_htval_w  = v31_ft_fault_htval_q;
      assign v31_ft_fault_htinst_w = v31_ft_fault_htinst_q;
      assign v31_smt_itlb_owner_w  = !cvm_active_c &&
                                     ((v31_smt_ft_st_q == V31_FT_ITLB_REQ) ||
                                      (v31_smt_ft_st_q == V31_FT_ITLB_WAIT));
      assign v31_smt_abort_c       = rob_flush_pulse || br_rec_fire_c || v31_tlb_or_all_inv_c ||
                                     v31_smt_flush_t1_c || v31_cmd_smt_ctrl_c || cvm_active_c ||
                                     v31_smt_tb_fault_contain_c || v31_smt_fault_q ||
                                     !v31_smt_coexec_en_c ||
                                     (csr_priv != v31_smt_start_priv_q) || (csr_v != v31_smt_start_v_q);
      assign v31_smt_need_line_c   = v31_smt_coexec_en_c && v31_smt_run_q && (v31_smt_rem_q != 16'd0) &&
                                     !v31_smt_line_v_q && !v31_smt_auth_one_q &&
                                     !v31_smt_fault_q && !v31_smt_abort_c &&
                                     !fe_any_redir_c && !icache_flush;
      assign v31_smt_pma_ok_c      = core_pma_fetch_exec_ok(v31_smt_ft_pa_q, v31_smt_ft_pbmt_q);
      assign v31_smt_pmp_need_c    = CORE_HAS_PMP && !cvm_active_c &&
                                     (v31_smt_ft_st_q == V31_FT_PMP_CHK) &&
                                     v31_smt_pma_ok_c && !v31_smt_abort_c;
      assign v31_smt_pmp_deny_c    = !cvm_active_c && (v31_smt_ft_st_q == V31_FT_PMP_CHK) &&
                                     !v31_smt_abort_c &&
                                     (!v31_smt_pma_ok_c || (CORE_HAS_PMP && pmp_gnt_cvm_c && !pmp_shared_allow_w));
      assign v31_smt_pmp_pass_c    = !cvm_active_c && (v31_smt_ft_st_q == V31_FT_PMP_CHK) &&
                                     !v31_smt_abort_c && v31_smt_pma_ok_c &&
                                     (!CORE_HAS_PMP || (pmp_gnt_cvm_c && pmp_shared_allow_w));

      // Page-auth check for Track B demand & same-page prefetch
      logic v31_cur_auth_hit_c;
      logic v31_nxt_want_c;
      logic v31_cur_want_c;
      logic v31_pma_ok_c;
      logic v31_pmp_deny_c;
      logic v31_pmp_pass_c;

      assign v31_cur_auth_hit_c = v31_auth_v_q && (v31_auth_vpn_q == v31_tb_pc_q[63:12]) &&
                                  !v31_tlb_or_all_inv_c && !v31_smc_store_hit_c &&
                                  (!CORE_HAS_PMP || v31_auth_pmp_uni_q);
      assign v31_cur_want_c     = cvm_active_c && !v31_tb_redir_c && !v31_ft_fault_v_q &&
                                  !v31_uoc_s2_v_q && !v31_uoc_stream_q &&
                                  !(v31_uoc_en_c && v31_uoc_probe_need_q && v31_cur_auth_hit_c) &&
                                  !v31_cur_v_q;
      assign v31_nxt_want_c     = cvm_active_c && !v31_tb_redir_c && !v31_ft_fault_v_q &&
                                  !v31_uoc_s2_v_q && !v31_uoc_stream_q &&
                                  v31_cur_v_q && !v31_nxt_v_q &&
                                  (v31_cur_va_q[5:0] != 6'h3F) &&
                                  v31_auth_v_q && (v31_auth_vpn_q == v31_cur_va_q[57:6]) &&
                                  (!CORE_HAS_PMP || v31_auth_pmp_uni_q);

      // ITLB / PMP / L1I signals shared with outer mosaic_core (Guest Track B OR SMT Track B)
      assign cvm_itlb_req_valid_c = cvm_active_c
                                  ? (v31_ft_st_q == V31_FT_ITLB_REQ)
                                  : (v31_smt_ft_st_q == V31_FT_ITLB_REQ);
      assign cvm_itlb_req_va_c    = cvm_active_c ? v31_ft_va_q : {v31_smt_pc_q[63:6], 6'd0};
      assign cvm_itlb_cancel_c    = cvm_active_c
                                  ? ((v31_ft_st_q == V31_FT_ITLB_WAIT) && (v31_tb_redir_c || rob_flush_pulse))
                                  : ((v31_smt_ft_st_q == V31_FT_ITLB_WAIT) && v31_smt_abort_c);
      assign v31_pma_ok_c         = core_pma_fetch_exec_ok(v31_ft_pa_q, v31_ft_pbmt_q);
      assign cvm_pmp_addr_c       = cvm_active_c ? v31_ft_pa_q : {v31_smt_ft_pa_q[63:6], v31_smt_pc_q[5:0]};
      assign cvm_pmp_bytes_c      = cvm_active_c ? 4'd8 : 4'd4;
      assign cvm_pmp_need_c       = cvm_active_c
                                  ? (CORE_HAS_PMP && (v31_ft_st_q == V31_FT_PMP_CHK) &&
                                     v31_pma_ok_c && !v31_tb_redir_c && !rob_flush_pulse)
                                  : v31_smt_pmp_need_c;
      assign v31_pmp_deny_c       = cvm_active_c && (v31_ft_st_q == V31_FT_PMP_CHK) &&
                                    !v31_tb_redir_c && !rob_flush_pulse &&
                                    (!v31_pma_ok_c || (CORE_HAS_PMP && pmp_gnt_cvm_c && !pmp_shared_allow_w));
      assign v31_pmp_pass_c       = cvm_active_c && (v31_ft_st_q == V31_FT_PMP_CHK) &&
                                    !v31_tb_redir_c && !rob_flush_pulse && v31_pma_ok_c &&
                                    (!CORE_HAS_PMP || (pmp_gnt_cvm_c && pmp_shared_allow_w));
      assign cvm_ic_req_valid_c   = cvm_active_c && (v31_ft_st_q == V31_FT_IC_REQ) &&
                                    !v31_tb_redir_c && !rob_flush_pulse && !v31_tlb_or_all_inv_c;
      assign cvm_ic_req_addr_c    = {v31_ft_pa_q[63:6], 6'd0};
      assign cvm_ic_req_pbmt_c    = v31_ft_pbmt_q;

      // Pure-Native SMT Track-B ICache request (STRICTLY after ITLB+PMP+PMA auth, and only when fe_lbuf is idle!)
      assign v31_smt_ic_req_valid_c = !cvm_active_c && (v31_smt_ft_st_q == V31_FT_IC_REQ) &&
                                      v31_smt_coexec_en_c && v31_smt_run_q && !v31_smt_abort_c &&
                                      !fe_lbuf_ic_req_valid_c && !fe_lbuf_req_q &&
                                      !fe_any_redir_c && !icache_flush;
      assign v31_smt_ic_req_addr_c  = {v31_smt_ft_pa_q[63:6], 6'd0};
      assign v31_smt_ic_pend_c      = (v31_smt_ft_st_q == V31_FT_IC_RSP);

      // ----------------------------------- 5. Track-B D0 II=1 Fast-Advance Logic
      logic        v31_tb_bndry_rd_en_c;
      logic        v31_tb_cur_can_slice_c;
      logic        v31_tb_fast_adv_c;
      logic        v31_tb_fast_line_end_c;
      logic [5:0]  v31_tb_fast_next_off_c;
      logic        v31_tb_d0_done_pulse_c;
      logic        v31_smt_can_slice_c;
      logic        v31_tb_req_valid_c;
      logic [9:0]  v31_tb_line_idx_c;
      logic [63:0] v31_tb_line_pc_c;
      logic [5:0]  v31_tb_pc_off_c;
      logic [511:0] v31_tb_line_data_c;
      logic [2:0]  v31_tb_slot_id_c;
      logic        v31_tb_bndry_ready_ok_c;

      assign v31_tb_bndry_rd_en_c    = cvm_active_c && v31_cur_v_q && (v31_bp_mode_c == 2'd2) &&
                                       !v31_cur_bndry_req_q && !v31_tb_flush_c;
      assign v31_tb_bndry_ready_ok_c = (v31_bp_mode_c != 2'd2) || (v31_cur_bndry_req_q && !v31_cur_bndry_wait_q);
      assign v31_tb_cur_can_slice_c  = cvm_active_c && v31_cur_v_q && v31_tb_bndry_ready_ok_c &&
                                       !v31_tb_wait_d0_q && !v31_tb_flush_c && !v31_tb_d0_busy_w &&
                                       !v31_uoc_s2_v_q && !v31_uoc_stream_q;
      assign v31_smt_can_slice_c     = v31_smt_coexec_en_c && v31_smt_run_q && (v31_smt_rem_q != 16'd0) &&
                                       v31_smt_line_v_q && !v31_smt_wait_d0_q && !v31_tb_flush_c &&
                                       !v31_smt_abort_c && !v31_tb_d0_busy_w &&
                                       (v31_hk_st_q == V31_HK_IDLE);
      assign v31_tb_d0_done_pulse_c  = v31_tb_d0_resp_valid_w && !v31_tb_d0_busy_w && !v31_tb_flush_c;

      always_comb begin : comb_v31_fast_adv
        logic       found1_v, found2_v, found3_v, found4_v;
        logic [5:0] p1_v, p2_v, p3_v, p4_v;
        logic [5:0] d0_v, d1_v, d2_v, d3_v;
        v31_tb_fast_adv_c      = 1'b0;
        v31_tb_fast_line_end_c = 1'b0;
        v31_tb_fast_next_off_c = v31_cur_off_q;
        found1_v = 1'b0; found2_v = 1'b0; found3_v = 1'b0; found4_v = 1'b0;
        p1_v = 6'd0; p2_v = 6'd0; p3_v = 6'd0; p4_v = 6'd0;
        d0_v = 6'd0; d1_v = 6'd0; d2_v = 6'd0; d3_v = 6'd0;
        if (!v31_strad_v_q) begin
          if ((v31_bp_mode_c == 2'd0) || (v31_bp_mode_c == 2'd3)) begin
            if (v31_cur_off_q <= 6'd44) begin
              v31_tb_fast_adv_c      = 1'b1;
              v31_tb_fast_next_off_c = v31_cur_off_q + 6'd16;
            end else if (v31_cur_off_q == 6'd48) begin
              v31_tb_fast_adv_c      = 1'b1;
              v31_tb_fast_line_end_c = 1'b1;
              v31_tb_fast_next_off_c = 6'd0;
            end
          end else if (v31_bp_mode_c == 2'd1) begin
            if (v31_cur_off_q <= 6'd54) begin
              v31_tb_fast_adv_c      = 1'b1;
              v31_tb_fast_next_off_c = v31_cur_off_q + 6'd8;
            end else if (v31_cur_off_q == 6'd56) begin
              v31_tb_fast_adv_c      = 1'b1;
              v31_tb_fast_line_end_c = 1'b1;
              v31_tb_fast_next_off_c = 6'd0;
            end
          end else if (v31_cur_bndry_v_q && v31_cur_bndry_bits_q[v31_cur_off_q]) begin
            for (int unsigned b = 0; b < 64; b++) begin
              if ((6'(b) > v31_cur_off_q) && v31_cur_bndry_bits_q[b]) begin
                if (!found1_v) begin
                  found1_v = 1'b1; p1_v = 6'(b);
                end else if (!found2_v) begin
                  found2_v = 1'b1; p2_v = 6'(b);
                end else if (!found3_v) begin
                  found3_v = 1'b1; p3_v = 6'(b);
                end else if (!found4_v) begin
                  found4_v = 1'b1; p4_v = 6'(b);
                end
              end
            end
            d0_v = p1_v - v31_cur_off_q;
            d1_v = p2_v - p1_v;
            d2_v = p3_v - p2_v;
            d3_v = p4_v - p3_v;
            if (found4_v && (d0_v <= 6'd15) && (d1_v <= 6'd15) &&
                (d2_v <= 6'd15) && (d3_v <= 6'd15)) begin
              v31_tb_fast_adv_c      = 1'b1;
              v31_tb_fast_next_off_c = p4_v;
            end
          end
        end
      end

      assign v31_tb_req_valid_c = v31_tb_cur_can_slice_c || v31_smt_can_slice_c;
      assign v31_tb_line_idx_c  = cvm_active_c ? v31_cur_lidx_q : 10'd0;
      assign v31_tb_line_pc_c   = cvm_active_c ? {v31_cur_va_q, 6'd0} : {v31_smt_line_va_q, 6'd0};
      assign v31_tb_pc_off_c    = cvm_active_c ? v31_cur_off_q : v31_smt_off_q;
      assign v31_tb_line_data_c = cvm_active_c ? v31_cur_data_q : v31_smt_line_data_q;
      assign v31_tb_slot_id_c   = v31_cfg_slot_id_c;

      // Generic SW-loaded 8-entry Stack-RAT Rule Matcher (R01 == 0!)
      logic [3:0]      v31_ms_is_br_c;
      logic [3:0][2:0] v31_ms_srat_op_c;
      logic [3:0][2:0] v31_ms_srat_idx_c;
      logic [3:0][1:0] v31_ms_srat_tag_c;
      logic [3:0][2:0] v31_ms_srat_src0_c;
      logic [3:0][2:0] v31_ms_srat_src1_c;

      always_comb begin : comb_v31_srat_match
        logic matched_v;
        matched_v          = 1'b0;
        v31_ms_is_br_c     = 4'b0000;
        v31_ms_srat_op_c   = '0;
        v31_ms_srat_idx_c  = '0;
        v31_ms_srat_tag_c  = '0;
        v31_ms_srat_src0_c = '0;
        v31_ms_srat_src1_c = '0;
        if (cvm_active_c && v31_srat_en_c) begin
          for (int unsigned l = 0; l < 4; l++) begin
            matched_v = 1'b0;
            for (int unsigned r = 0; r < 8; r++) begin
              if (!matched_v && v31_srat_rule_q[r][31] &&
                  (((v31_tb_d0_lane_byte0_w[l] ^ v31_srat_rule_q[r][22:15]) & v31_srat_rule_q[r][30:23]) == 8'd0)) begin
                matched_v             = 1'b1;
                v31_ms_srat_op_c[l]   = v31_srat_rule_q[r][14:12];
                v31_ms_srat_idx_c[l]  = v31_srat_rule_q[r][11:9];
                v31_ms_srat_tag_c[l]  = v31_srat_rule_q[r][8:7];
                v31_ms_srat_src0_c[l] = v31_srat_rule_q[r][6:4];
                v31_ms_srat_src1_c[l] = v31_srat_rule_q[r][3:1];
                v31_ms_is_br_c[l]     = v31_srat_rule_q[r][0];
              end
            end
          end
        end
      end

      // ----------------------------------- 6. Certified Phase 2A+2B Shared-Track Frontend Top
      logic v31_fe_out_ready_c;
      logic v31_smt_t1_out_ready_c;

      mosaic_chimera_v31_fe_top #(
          .USE_HARD_SRAM (USE_ICS55_HARD_SRAM),
          .BNDRY_LINES   (1024),
          .D1D2_L0_WAYS  (2)
      ) u_v31_fe (
          .clk_i                 (clk),
          .rst_n_i               (!rst),
          .flush_i               (rob_flush_pulse),
          .s0_flush_i            (v31_s0_flush_c),
          .tb_flush_i            (v31_tb_flush_c),
          .smt_coexec_en_i       (v31_smt_coexec_en_c),
          .d3_fuse_en_i          (v31_d3_fuse_en_c),
          .d3_sp_reg_id_i        (v31_d3_sp_reg_id_c),
          .hk_cfg_we_i           (csr_mhook_we_pulse),
          .hk_cfg_idx_i          (csr_mhook_ctrl[3:0]),
          .hk_cfg_valid_i        (csr_mhook_ctrl[4]),
          .hk_cfg_mask_i         (csr_mhook_mask_match[31:0]),
          .hk_cfg_match_i        (csr_mhook_mask_match[63:32]),
          .hk_cfg_target_slot_i  (csr_mhook_ctrl[6:5]),
          .hk_cfg_rule_tag_i     (csr_mhook_ctrl[16:7]),
          .hk_cfg_allow_u_i      (csr_mhook_ctrl[17]),
          .hk_cfg_allow_s_i      (csr_mhook_ctrl[18]),
          .hk_cfg_lock_i         (csr_mhook_ctrl[20]),
          .hk_cfg_locked_o       (v31_hk_locked_w),
          .s0_valid_i            (v31_s0_valid_c),
          .s0_pc_i               (v31_s0_pc_c),
          .s0_insn_i             (v31_s0_insn_c),
          .s0_len_i              (v31_s0_len_c),
          .s0_priv_i             (v31_s0_priv_c),
          .s0_use_ext_uop_i      (1'b0),
          .s0_ext_uop_i          ('0),
          .s0_ready_o            (v31_s0_ready_w),
          .s0_hook_hit_o         (v31_s0_hook_hit_w),
          .s0_hook_target_slot_o (v31_s0_hook_slot_w),
          .s0_hook_rule_tag_o    (v31_s0_hook_tag_w),
          .s0_hook_redirect_o    (v31_s0_hook_redir_w),
          .bp_mode_i             (v31_bp_mode_c),
          .bp_lut_we_i           (v31_cmd_bp_lut_we_c),
          .bp_lut_addr_i         (csr_v31_cmd_data[11:4]),
          .bp_lut_wdata_i        (csr_v31_data0[5:0]),
          .bp_refill_valid_i     (ic_refill_beat_valid_w),
          .bp_refill_beat_i      (ic_refill_beat_idx_w),
          .bp_refill_line_idx_i  (10'(ic_refill_line_idx_w)),
          .bp_refill_data_i      (ic_refill_beat_data_w),
          .bp_refill_slot_id_i   (v31_cfg_slot_id_c),
          .bp_refill_busy_o      (v31_bp_refill_busy_w),
          .bp_refill_ready_o     (v31_bp_refill_ready_w),
          .bp_refill_drop_o      (v31_bp_refill_drop_w),
          .bp_refill_commit_o    (v31_bp_refill_commit_w),
          .bp_slot_switch_i      (v31_slot_switch_c),
          .bp_slot_switch_id_i   (v31_cfg_slot_id_c),
          .bp_flush_all_i        (v31_tlb_or_all_inv_c || v31_cmd_bp_flush_c || v31_cmd_bp_lut_we_c),
          .bp_smc_inv_valid_i    (ic_inv_hit_valid_w),
          .bp_smc_inv_line_idx_i (10'(ic_inv_hit_line_idx_w)),
          .bp_active_slot_id_o   (v31_bp_active_slot_w),
          .bp_active_epoch_o     (v31_bp_active_epoch_w),
          .tb_bndry_rd_en_i      (v31_tb_bndry_rd_en_c),
          .tb_bndry_rd_line_idx_i(v31_cur_lidx_q),
          .tb_bndry_rd_slot_id_i (v31_cfg_slot_id_c),
          .tb_bndry_rd_ready_o   (v31_tb_bndry_rd_ready_w),
          .tb_bndry_rd_valid_o   (v31_tb_bndry_rd_valid_w),
          .tb_bndry_rd_bits_o    (v31_tb_bndry_rd_bits_w),
          .tb_bndry_rd_epoch_o   (v31_tb_bndry_rd_epoch_w),
          .tb_req_valid_i        (v31_tb_req_valid_c),
          .tb_line_idx_i         (v31_tb_line_idx_c),
          .tb_line_pc_i          (v31_tb_line_pc_c),
          .tb_pc_off_i           (v31_tb_pc_off_c),
          .tb_line_data_i        (v31_tb_line_data_c),
          .tb_slot_id_i          (v31_tb_slot_id_c),
          .tb_endian_swap_i      (cvm_active_c ? v31_tb_endian_swap_c : 1'b0),
          .tb_use_ext_bndry_i    (1'b0),
          .tb_ext_bndry_valid_i  (1'b0),
          .tb_ext_bndry_bits_i   (64'd0),
          .tb_prev_strad_valid_i (cvm_active_c ? v31_strad_v_q : 1'b0),
          .tb_prev_strad_bytes_i (v31_strad_bytes_q),
          .tb_prev_strad_len_i   (v31_strad_len_q),
          .tb_prev_strad_need_i  (v31_strad_need_q),
          .tb_prev_strad_pc_i    (v31_strad_pc_q),
          .tb_d0_busy_o          (v31_tb_d0_busy_w),
          .tb_d0_resp_valid_o    (v31_tb_d0_resp_valid_w),
          .tb_d0_next_off_o      (v31_tb_d0_next_off_w),
          .tb_d0_line_done_o     (v31_tb_d0_line_done_w),
          .tb_d0_strad_valid_o   (v31_tb_d0_strad_valid_w),
          .tb_d0_strad_bytes_o   (v31_tb_d0_strad_bytes_w),
          .tb_d0_strad_len_o     (v31_tb_d0_strad_len_w),
          .tb_d0_strad_need_o    (v31_tb_d0_strad_need_w),
          .tb_d0_repair_valid_o  (v31_tb_d0_repair_valid_w),
          .tb_d0_repair_bits_o   (v31_tb_d0_repair_bits_w),
          .tb_d0_lane_byte0_o    (v31_tb_d0_lane_byte0_w),
          .ms_has_delay_slot_i   (cvm_active_c ? v31_has_delay_slot_c : 1'b0),
          .ms_in_is_branch_i     (v31_ms_is_br_c),
          .ms_srat_op_i          (v31_ms_srat_op_c),
          .ms_srat_idx_i         (v31_ms_srat_idx_c),
          .ms_srat_tag_i         (v31_ms_srat_tag_c),
          .ms_srat_src0_idx_i    (v31_ms_srat_src0_c),
          .ms_srat_src1_idx_i    (v31_ms_srat_src1_c),
          .ms_pred_load_i        (4'b0000),
          .ms_pred_load_cnt_i    ('0),
          .ms_pred_load_mask_i   ('0),
          .ms_pred_load_cond_i   ('0),
          .ms_ckpt_save_i        (1'b0),
          .ms_ckpt_save_id_i     (2'd0),
          .ms_ckpt_save_lane_en_i(1'b0),
          .ms_ckpt_save_lane_i   (2'd0),
          .ms_ckpt_restore_i     (1'b0),
          .ms_ckpt_restore_id_i  (2'd0),
          .ms_srat_top_o         (v31_ms_srat_top_w),
          .ms_pred_mask_o        (v31_ms_pred_mask_w),
          .ms_pred_cnt_o         (v31_ms_pred_cnt_w),
          .ms_defer_valid_o      (v31_ms_defer_valid_w),
          .ms_bd_illegal_slot_o  (v31_ms_bd_illegal_w),
          .d1_slot_cfg_we_i      (v31_cmd_slot_we_c),
          .d1_slot_cfg_id_i      (csr_v31_cmd_data[5:4]),
          .d1_slot_cfg_byte_sel_i(csr_v31_data0[1:0]),
          .d1_slot_cfg_shift_i   (csr_v31_data0[4:2]),
          .d1_slot_cfg_mask_i    (csr_v31_data0[12:5]),
          .d1_l1_cfg_clear_i     (v31_cmd_l1_clr_c),
          .d1_l1_cfg_we_i        (v31_cmd_l1_we_c),
          .d1_l1_cfg_addr_i      (csr_v31_cmd_data[11:4]),
          .d1_l1_cfg_valid_i     (csr_v31_data0[0]),
          .d1_l1_cfg_uop_cnt_i   (csr_v31_data0[3:1]),
          .d1_l1_cfg_tpl_page_i  (csr_v31_data0[6:4]),
          .d1_cam_cfg_we_i       (v31_cmd_cam_we_c),
          .d1_cam_cfg_idx_i      (csr_v31_cmd_data[7:4]),
          .d1_cam_cfg_valid_i    (csr_v31_cmd_data[8]),
          .d1_cam_cfg_mask_i     (csr_v31_data0[31:0]),
          .d1_cam_cfg_match_i    (csr_v31_data0[63:32]),
          .d1_cam_cfg_desc_idx_i (csr_v31_cmd_data[19:9]),
          .d1_cam_cfg_uop_cnt_i  (csr_v31_cmd_data[22:20]),
          .d1_tpl_cfg_we_i       (v31_cmd_tpl_we_c),
          .d1_tpl_cfg_addr_i     (csr_v31_cmd_data[14:4]),
          .d1_tpl_cfg_wdata_i    (csr_v31_data0),
          .d1_fmt_cfg_we_i       (v31_fmt_fire_q),
          .d1_fmt_cfg_idx_i      (v31_fmt_idx_q),
          .d1_fmt_cfg_data_i     (v31_fmt_data_q),
          .out_ready_i           (v31_fe_out_ready_c),
          .out_valid_o           (v31_fe_out_valid_w),
          .out_uop_o             (v31_fe_out_uop_w),
          .out_pc_o              (v31_fe_out_pc_w),
          .out_mfirst_o          (v31_fe_out_mfirst_w),
          .out_mlast_o           (v31_fe_out_mlast_w),
          .out_fused_o           (v31_fe_out_fused_w),
          .out_sec_pc_delta_o    (v31_fe_out_sec_delta_w),
          .out_slot_id_o         (v31_fe_out_slot_id_w),
          .out_trap_o            (v31_fe_out_trap_w),
          .out_fused_cnt_o       (v31_fe_out_fused_cnt_w),
          .out_elided_cnt_o      (v31_fe_out_elided_cnt_w),
          .smt_t1_out_ready_i    (v31_smt_t1_out_ready_c),
          .smt_t1_out_valid_o    (v31_smt_t1_out_valid_w),
          .smt_t1_out_uop_o      (v31_smt_t1_out_uop_w),
          .smt_t1_out_pc_o       (v31_smt_t1_out_pc_w),
          .smt_t1_out_mfirst_o   (v31_smt_t1_out_mfirst_w),
          .smt_t1_out_mlast_o    (v31_smt_t1_out_mlast_w),
          .smt_t1_out_slot_id_o  (v31_smt_t1_out_slot_id_w),
          .smt_t1_out_trap_o     (v31_smt_t1_out_trap_w),
          .pipe_busy_o           (v31_pipe_busy_w)
      );

      // ----------------------------------- 7. 112-bit Uop -> Bridge Unpacker & Shared L1-UOC
      logic                 v31_iq_ready_c;
      logic                 v31_cold_out_v_c;
      logic                 v31_cold_any_trap_c;
      logic                 v31_cold_l0_trap_c;
      logic [1:0]           v31_cold_trap_idx_c;
      logic [3:0]           v31_cold_emit_mask_c;
      logic                 v31_cold_has_fp80_c;
      logic [3:0]           v31_cold_uop_valid_c;
      logic [11:0]          v31_cold_uop_cls_c;
      logic [7:0]           v31_cold_uop_dom_c;
      logic [23:0]          v31_cold_uop_rd_c;
      logic [23:0]          v31_cold_uop_rs1_c;
      logic [23:0]          v31_cold_uop_rs2_c;
      logic [23:0]          v31_cold_uop_rs3_c;
      logic [23:0]          v31_cold_uop_op_c;
      logic [11:0]          v31_cold_uop_msz_c;
      logic [11:0]          v31_cold_uop_aux_c;
      logic [3:0]           v31_cold_uop_uimm_c;
      logic [3:0]           v31_cold_uop_amo_c;
      logic [3:0]           v31_cold_uop_aq_c;
      logic [3:0]           v31_cold_uop_rl_c;
      logic [3:0]           v31_cold_uop_ext_c;
      logic [3:0]           v31_cold_uop_f0_c;
      logic [3:0]           v31_cold_uop_f1_c;
      logic [3:0]           v31_cold_uop_waux_c;
      logic [3:0]           v31_cold_uop_raux_c;
      logic [3:0]           v31_cold_uop_noirq_c;
      logic [3:0]           v31_cold_uop_linmem_c;
      logic [3:0]           v31_cold_uop_ztso_c;
      logic [3:0]           v31_cold_uop_mfirst_c;
      logic [3:0]           v31_cold_uop_mlast_c;
      logic [15:0]          v31_cold_uop_glen_c;
      logic [31:0]          v31_cold_uop_fp80_c;
      logic [15:0]          v31_cold_uop_secdelta_c;
      logic [255:0]         v31_cold_uop_pc_c;
      logic [255:0]         v31_cold_uop_imm_c;
      logic [255:0]         v31_cold_uop_rf_imm_c;
      logic [6:0]           v31_cold_gbytes_c;
      logic [3:0]           v31_cold_gops_c;
      logic [2:0]           v31_cold_tail_kind_c;
      logic [63:0]          v31_cold_br_tgt_c;
      logic [23:0]          v31_cold_pcoff_c;
      logic                 v31_cold_can_rf_c;

      // Unpack either u_v31_fe primary output (Track B cold / Slot-0 Hook) OR SMT Track B output
      logic                 v31_use_smt_src_c;
      logic [3:0]           v31_src_valid_c;
      logic [3:0][111:0]    v31_src_uop_c;
      logic [3:0][63:0]     v31_src_pc_c;
      logic [3:0]           v31_src_mfirst_c;
      logic [3:0]           v31_src_mlast_c;
      logic [3:0]           v31_src_fused_c;
      logic [3:0][3:0]      v31_src_secdelta_c;
      logic [3:0]           v31_src_trap_c;

      // Dual-FE Arbiter wires (Pure-Native SMT 4+4 co-execution)
      logic                 v31_arb_host_rdy_w;
      logic                 v31_arb_guest_rdy_w;
      logic                 v31_arb_out_v_w;
      logic [3:0]           v31_arb_out_mask_w;
      logic [3:0]           v31_arb_out_src_w;
      logic                 v31_smt_guest_fire_c;
      logic                 v31_smt_solo_inj_c;
      logic                 v31_smt_co_inj_c;

      logic [3:0]           v31_smt_t1_valid_clamp_c;
      logic                 v31_smt_t1_has_ctrl_c;
      logic                 v31_smt_t1_any_trap_c;
      logic [63:0]          v31_smt_t1_trap_pc_c;
      logic                 v31_smt_t1_drop_c;
      logic [2:0]           v31_smt_t1_emit_cnt_c;
      logic                 v31_smt_trap_inj_c;

      always_comb begin : comb_v31_smt_clamp
        logic [15:0] r_v;
        logic        seen_tr_v;
        r_v                      = v31_smt_emit_rem_q;
        seen_tr_v                = 1'b0;
        v31_smt_t1_valid_clamp_c = 4'b0000;
        v31_smt_t1_has_ctrl_c    = 1'b0;
        v31_smt_t1_any_trap_c    = 1'b0;
        v31_smt_t1_trap_pc_c     = 64'd0;
        v31_smt_t1_emit_cnt_c    = 3'd0;
        for (int unsigned k = 0; k < 4; k++) begin
          if (v31_smt_t1_out_valid_w[k] && (r_v != 16'd0) &&
              (!v31_smt_auth_one_q || (v31_smt_t1_out_pc_w[k] == v31_smt_auth_pc_q))) begin
            if (!seen_tr_v && v31_smt_t1_out_trap_w[k]) begin
              seen_tr_v             = 1'b1;
              v31_smt_t1_any_trap_c = 1'b1;
              v31_smt_t1_trap_pc_c  = v31_smt_t1_out_pc_w[k];
            end else if (!seen_tr_v) begin
              v31_smt_t1_valid_clamp_c[k] = 1'b1;
              v31_smt_t1_emit_cnt_c       = v31_smt_t1_emit_cnt_c + 3'd1;
              if (v31_smt_t1_out_uop_w[k][2:0] == 3'd1) v31_smt_t1_has_ctrl_c = 1'b1;
              r_v = r_v - 16'd1;
            end
          end
        end
      end
      assign v31_smt_t1_drop_c = (|v31_smt_t1_out_valid_w) && (v31_smt_t1_valid_clamp_c == 4'b0000);

      // Allow Track B u_d1_d2 output to drain cleanly during V31_HK_INJECT (breaks P0-6 circular wait!)
      assign v31_use_smt_src_c = v31_smt_coexec_en_c &&
                                 ((v31_hk_st_q == V31_HK_IDLE) || (v31_hk_st_q == V31_HK_INJECT));
      assign v31_src_valid_c   = v31_use_smt_src_c ? v31_smt_t1_valid_clamp_c : v31_fe_out_valid_w;
      assign v31_src_uop_c     = v31_use_smt_src_c ? v31_smt_t1_out_uop_w     : v31_fe_out_uop_w;
      assign v31_src_pc_c      = v31_use_smt_src_c ? v31_smt_t1_out_pc_w      : v31_fe_out_pc_w;
      assign v31_src_mfirst_c  = v31_use_smt_src_c ? v31_smt_t1_out_mfirst_w  : v31_fe_out_mfirst_w;
      assign v31_src_mlast_c   = v31_use_smt_src_c ? v31_smt_t1_out_mlast_w   : v31_fe_out_mlast_w;
      assign v31_src_fused_c   = v31_use_smt_src_c ? 4'b0000                  : v31_fe_out_fused_w;
      assign v31_src_secdelta_c= v31_use_smt_src_c ? '0                       : v31_fe_out_sec_delta_w;
      assign v31_src_trap_c    = v31_use_smt_src_c ? 4'b0000                  : v31_fe_out_trap_w;

      always_comb begin : comb_v31_unpack_112
        logic        seen_trap_v;
        logic        seen_lane_v;
        logic [63:0] first_pc_v;
        logic [63:0] last_end_pc_v;
        logic [2:0]  last_cls_v;
        logic [5:0]  last_op_v;
        logic [63:0] last_imm_v;
        logic        last_mlast_v;
        logic        first_mfirst_v;
        logic [63:0] span_v;
        v31_cold_out_v_c       = |v31_src_valid_c;
        v31_cold_any_trap_c    = 1'b0;
        v31_cold_l0_trap_c     = 1'b0;
        v31_cold_trap_idx_c    = 2'd0;
        v31_cold_emit_mask_c   = 4'b0000;
        v31_cold_has_fp80_c    = 1'b0;
        v31_cold_uop_valid_c   = 4'b0000;
        v31_cold_uop_cls_c     = 12'd0;
        v31_cold_uop_dom_c     = 8'd0;
        v31_cold_uop_rd_c      = 24'd0;
        v31_cold_uop_rs1_c     = 24'd0;
        v31_cold_uop_rs2_c     = 24'd0;
        v31_cold_uop_rs3_c     = 24'd0;
        v31_cold_uop_op_c      = 24'd0;
        v31_cold_uop_msz_c     = 12'd0;
        v31_cold_uop_aux_c     = 12'd0;
        v31_cold_uop_uimm_c    = 4'd0;
        v31_cold_uop_amo_c     = 4'd0;
        v31_cold_uop_aq_c      = 4'd0;
        v31_cold_uop_rl_c      = 4'd0;
        v31_cold_uop_ext_c     = 4'd0;
        v31_cold_uop_f0_c      = 4'd0;
        v31_cold_uop_f1_c      = 4'd0;
        v31_cold_uop_waux_c    = 4'd0;
        v31_cold_uop_raux_c    = 4'd0;
        v31_cold_uop_noirq_c   = 4'd0;
        v31_cold_uop_linmem_c  = 4'd0;
        v31_cold_uop_ztso_c    = 4'd0;
        v31_cold_uop_mfirst_c  = 4'd0;
        v31_cold_uop_mlast_c   = 4'd0;
        v31_cold_uop_glen_c    = 16'd0;
        v31_cold_uop_fp80_c    = 32'd0;
        v31_cold_uop_secdelta_c= 16'd0;
        v31_cold_uop_pc_c      = 256'd0;
        v31_cold_uop_imm_c     = 256'd0;
        v31_cold_uop_rf_imm_c  = 256'd0;
        v31_cold_pcoff_c       = 24'd0;
        v31_cold_gbytes_c      = 7'd0;
        v31_cold_gops_c        = 4'd0;
        v31_cold_tail_kind_c   = 3'd0;
        v31_cold_br_tgt_c      = 64'd0;
        v31_cold_can_rf_c      = 1'b0;
        span_v                 = 64'd0;
        seen_trap_v            = 1'b0;
        seen_lane_v            = 1'b0;
        first_pc_v             = 64'd0;
        last_end_pc_v          = 64'd0;
        last_cls_v             = 3'd0;
        last_op_v              = 6'd0;
        last_imm_v             = 64'd0;
        last_mlast_v           = 1'b0;
        first_mfirst_v         = 1'b0;

        for (int unsigned k = 0; k < 4; k++) begin
          /* verilator lint_off UNUSEDSIGNAL */
          logic [111:0] u_v;
          logic [63:0]  pcoff_diff_v;
          /* verilator lint_on UNUSEDSIGNAL */
          logic [2:0]   cls_v;
          logic [5:0]   op_v;
          logic [1:0]   dom_v;
          logic [2:0]   msz_v;
          logic [2:0]   aux_v;
          logic         is_mem_v, is_fp_v, is_linmem_v, is_tag_guard_v;
          logic [63:0]  imm64_v;
          logic [7:0]   fp80_v;
          logic [3:0]   glen_v;
          logic [63:0]  pc_v;

          u_v          = v31_src_uop_c[k];
          pc_v         = v31_src_pc_c[k];
          cls_v        = u_v[2:0];
          op_v         = u_v[8:3];
          dom_v        = u_v[37:36];
          glen_v       = (u_v[57:54] != 4'd0) ? u_v[57:54] : 4'd4;
          msz_v        = 3'd0;
          aux_v        = 3'd0;
          fp80_v       = 8'd0;
          imm64_v      = 64'd0;
          pcoff_diff_v = 64'd0;
          is_mem_v       = (cls_v == 3'd3) || (cls_v == 3'd4);
          is_fp_v        = (cls_v == 3'd6);
          is_linmem_v    = is_mem_v && (dom_v == 2'd2) && csr_scfg_chimera[0];
          is_tag_guard_v = (cls_v == 3'd0) && u_v[38] && u_v[33] && (op_v == 6'd59) &&
                           (u_v[14:9] == 6'd0) && (u_v[26:21] == 6'd0);

          if (v31_src_valid_c[k]) begin
            if (!seen_trap_v && v31_src_trap_c[k]) begin
              seen_trap_v         = 1'b1;
              v31_cold_any_trap_c = 1'b1;
              v31_cold_trap_idx_c = 2'(k);
              if (!seen_lane_v) begin
                v31_cold_l0_trap_c = 1'b1;
              end
            end else if (!seen_trap_v) begin
              if (!seen_lane_v) begin
                first_pc_v     = pc_v;
                first_mfirst_v = v31_src_mfirst_c[k];
              end
              seen_lane_v = 1'b1;
              v31_cold_emit_mask_c[k] = 1'b1;
              v31_cold_uop_valid_c[k] = 1'b1;
              v31_cold_gops_c         = v31_cold_gops_c + 4'd1;

              msz_v  = u_v[60:58];
              aux_v  = is_fp_v ? {u_v[58], u_v[35:34]} : {u_v[44], u_v[35:34]};
              fp80_v = 8'd0;
              if (is_fp_v && u_v[46]) begin
                // {fp80_en, to_narrow, aux[1:0], mmx, fsh_hi16=0, pc[1:0]}
                fp80_v = {1'b1, u_v[41], u_v[45:44], u_v[42], 1'b0, u_v[60:59]};
                v31_cold_has_fp80_c = 1'b1;
              end else if ((cls_v == 3'd4) && (dom_v == 2'd1) && u_v[46]) begin
                // FP80 FSH_HI16 store
                fp80_v = 8'b0000_0100;
                v31_cold_has_fp80_c = 1'b1;
              end else if (is_fp_v && u_v[42]) begin
                // MMX write (0xFFFF upper tag)
                fp80_v = 8'b0000_1000;
                v31_cold_has_fp80_c = 1'b1;
              end

              // Immediate normalization for u_v31_bridge
              if (is_tag_guard_v) begin
                imm64_v = {15'd0, u_v[43], 16'd0, u_v[95:64]};
              end else if ((cls_v == 3'd1) && (op_v != 6'd5)) begin
                // PC-relative branch / JAL: pass absolute target so bridge computes tgt - pc
                imm64_v = pc_v + {{32{u_v[95]}}, u_v[95:64]};
              end else if (is_linmem_v) begin
                // I08 linear-memory sandbox: carry raw zero-extended 32-bit unsigned guest offset;
                // u_v31_uoc caches offset only (zero stale base) and mosaic_csa_agu enforces exact
                // 66-bit unsigned I08 bounds + folds live csr_slinmem_base in parallel.
                imm64_v = {32'd0, u_v[95:64]};
              end else begin
                imm64_v = {{32{u_v[95]}}, u_v[95:64]};
              end

              // D3-fused LOAD_CSA (scaled index + load)
              if (v31_src_fused_c[k] && (cls_v == 3'd3) && (op_v[5:4] == 2'b10)) begin
                op_v  = 6'd0;
                aux_v = {1'b0, u_v[45:44]};
              end

              v31_cold_uop_cls_c[k*3 +: 3]     = cls_v;
              v31_cold_uop_dom_c[k*2 +: 2]     = dom_v;
              v31_cold_uop_rd_c[k*6 +: 6]      = u_v[14:9];
              v31_cold_uop_rs1_c[k*6 +: 6]     = u_v[20:15];
              v31_cold_uop_rs2_c[k*6 +: 6]     = u_v[26:21];
              v31_cold_uop_rs3_c[k*6 +: 6]     = u_v[32:27];
              v31_cold_uop_op_c[k*6 +: 6]      = op_v;
              v31_cold_uop_msz_c[k*3 +: 3]     = msz_v;
              v31_cold_uop_aux_c[k*3 +: 3]     = aux_v;
              v31_cold_uop_uimm_c[k]           = u_v[33];
              v31_cold_uop_amo_c[k]            = is_fp_v ? 1'b0 : u_v[41];
              v31_cold_uop_aq_c[k]             = u_v[43];
              v31_cold_uop_rl_c[k]             = is_mem_v && u_v[41] && u_v[46];
              v31_cold_uop_ext_c[k]            = (v31_src_fused_c[k] && (cls_v == 3'd3) && (u_v[8:7] == 2'b10))
                                                 ? 1'b1 : u_v[38];
              v31_cold_uop_f0_c[k]             = u_v[61];
              v31_cold_uop_f1_c[k]             = u_v[43];
              v31_cold_uop_waux_c[k]           = u_v[39];
              v31_cold_uop_raux_c[k]           = u_v[40];
              v31_cold_uop_noirq_c[k]          = (!is_fp_v && !(cls_v == 3'd4 && dom_v == 2'd1) && !u_v[41])
                                                 ? u_v[46] : 1'b0;
              v31_cold_uop_linmem_c[k]         = is_linmem_v;
              v31_cold_uop_ztso_c[k]           = is_mem_v && (u_v[42] || v31_ztso_guest_en_c || ztso_en_c);
              v31_cold_uop_mfirst_c[k]         = v31_src_mfirst_c[k];
              v31_cold_uop_mlast_c[k]          = v31_src_mlast_c[k];
              v31_cold_uop_glen_c[k*4 +: 4]    = glen_v;
              v31_cold_uop_fp80_c[k*8 +: 8]    = fp80_v;
              v31_cold_uop_secdelta_c[k*4 +: 4]= v31_src_secdelta_c[k];
              v31_cold_uop_pc_c[k*64 +: 64]    = pc_v;
              v31_cold_uop_imm_c[k*64 +: 64]   = imm64_v;
              // L1-UOC stores signed 32-bit immediates; keep PC-rel branches as signed rel32
              // on refill and reconstruct (lane_pc + rel32) on UOC hit readout!
              v31_cold_uop_rf_imm_c[k*64 +: 64]= ((cls_v == 3'd1) && (op_v != 6'd5))
                                                 ? {{32{u_v[95]}}, u_v[95:64]}
                                                 : imm64_v;
              pcoff_diff_v                     = pc_v - first_pc_v;
              v31_cold_pcoff_c[k*6 +: 6]       = pcoff_diff_v[5:0];
              last_end_pc_v                    = pc_v + {60'd0, v31_src_secdelta_c[k]} + {60'd0, glen_v};
              last_cls_v                       = cls_v;
              last_op_v                        = op_v;
              last_imm_v                       = imm64_v;
              last_mlast_v                     = v31_src_mlast_c[k];
            end
          end
        end

        span_v            = seen_lane_v ? (last_end_pc_v - first_pc_v) : 64'd0;
        v31_cold_gbytes_c = (span_v[63:7] == 57'd0) ? span_v[6:0] : 7'd0;
        if (seen_lane_v && (last_cls_v == 3'd1)) begin
          v31_cold_tail_kind_c = (last_op_v == 6'd4) ? 3'd2
                               : ((last_op_v == 6'd5) ? 3'd5 : 3'd1);
          v31_cold_br_tgt_c    = last_imm_v;
        end
        v31_cold_can_rf_c = cvm_active_c && v31_uoc_en_c && seen_lane_v && !v31_cold_any_trap_c &&
                            !v31_cold_has_fp80_c && first_mfirst_v && last_mlast_v &&
                            (!v31_srat_en_c || (v31_srat_entry_top_q == v31_ms_srat_top_w)) &&
                            (span_v != 64'd0) && (span_v < 64'd64) &&
                            !(|v31_src_fused_c) && (v31_cold_tail_kind_c != 3'd5) &&
                            v31_auth_v_q && (v31_auth_vpn_q == first_pc_v[63:12]) &&
                            (!CORE_HAS_PMP || v31_auth_pmp_uni_q);
      end

      // Shared 1024x4 L1-UOC (`16x ics55_ecos_sram_256x128_m4` in H1, H0 == H1 bit-exact!)
      logic v31_uoc_rf_fire_c;
      assign v31_uoc_use_hit_c = cvm_active_c && v31_uoc_en_c && v31_uoc_s2_v_q && v31_uoc_lk_hit_w &&
                                 !v31_tb_redir_c && !rob_flush_pulse;
      assign v31_uoc_lk_hold_c = v31_uoc_use_hit_c && !v31_iq_ready_c;
      assign v31_uoc_rf_fire_c = v31_cold_can_rf_c && !v31_uoc_use_hit_c && !v31_uoc_s2_v_q &&
                                 v31_iq_ready_c && !v31_tb_redir_c && !rob_flush_pulse &&
                                 !v31_defer_trap_q && !v31_ft_fault_v_q;

      // Compute next UOC probe PC (supports II=1 back-to-back UOC hits on same page!)
      logic [63:0] v31_uoc_next_pc_c;
      logic        v31_uoc_chain_c;
      assign v31_uoc_next_pc_c = (v31_uoc_tail_kind_w == 3'd2) ? v31_uoc_br_tgt_w : v31_uoc_fall_pc_w;
      assign v31_uoc_chain_c   = v31_uoc_use_hit_c && !v31_uoc_any_oob_w && v31_iq_ready_c &&
                                 (v31_uoc_tail_kind_w != 3'd1) && (v31_uoc_tail_kind_w != 3'd5) &&
                                 (v31_uoc_next_pc_c[63:12] == v31_auth_vpn_q);
      assign v31_uoc_lk_valid_c = cvm_active_c && v31_uoc_en_c && !v31_tb_redir_c && !rob_flush_pulse &&
                                  !v31_uoc_scrub_busy_w && !v31_ft_fault_v_q &&
                                  ((v31_uoc_probe_need_q && v31_cur_auth_hit_c && !v31_uoc_s2_v_q && !v31_pipe_busy_w) ||
                                   v31_uoc_chain_c);
      assign v31_uoc_lk_pc_c    = v31_uoc_chain_c ? v31_uoc_next_pc_c : v31_tb_pc_q;

      mosaic_chimera_uop_cache #(
          .ENTRIES             (1024),
          .WAYS                (4),
          .EMIT_W              (4),
          .SYNC_UOC_RD         (1'b1),
          .VMID_W              (14),
          .USTATE_TAG_EN       (1'b1),
          .USE_ICS55_HARD_SRAM (USE_ICS55_HARD_SRAM),
          .COLD_SHADOW_BANK_EN (1'b0),
          .CALL_STACK_EN       (1'b0),
          .UOC_WAY4_HI_XOR_EN  (1'b1)
      ) u_v31_uoc (
          .clk_i                     (clk),
          .rst_n_i                   (!rst),
          .en_i                      (v31_uoc_en_c),
          .stack_rat_en_i            (v31_srat_en_c),
          .exec_perm_ok_i            (v31_auth_v_q),
          .linmem_guard_en_i         (1'b0),
          .mode_key_i                (v31_mode_key_c),
          .vmid_i                    (csr_hgatp[57:44]),
          .asid_i                    (csr_v_xl ? csr_vsatp[59:44] : csr_satp[59:44]),
          .pack_hash_i               (v31_pack_hash_q),
          .decode_epoch_i            (v31_bp_active_epoch_w),
          .patch_epoch_i             (v32_patch_epoch_q),
          .code_gen_i                ({12'd0, csr_scfg_chimera[0], v31_cfg_slot_id_c}),
          .ztso_en_i                 (ztso_en_c || v31_ztso_guest_en_c),
          .linmem_en_i               (csr_scfg_chimera[0]),
          .linmem_base_i             (64'd0),
          .linmem_limit_i            (csr_slinmem_limit),
          .inv_all_i                 (v31_tlb_or_all_inv_c || v31_cmd_bp_flush_c || v31_tbl_mutated_c || v31_slot_switch_c || csr_mhook_we_pulse),
          .coh_inv_valid_i           (v31_smc_store_hit_c),
          .coh_inv_pc_i              (v31_smc_store_pa_c),
          // Chimera v3.2 (CO-P2-01 & P2-CORE-1): Selective 64B-CL SMC scrub FSM (incl. up to 16B CL+1 span!)
          .coh_inv_all_i             (1'b0),
          .coh_inv_has_cl1_i         (v31_smc_store_pa_c[5:0] >= 6'd49),
          .coh_inv_cl1_i             (v31_smc_store_pa_c[11:6] + 6'd1),
          .uoc_scrub_busy_o          (v31_uoc_scrub_busy_w),
          .lk_valid_i                (v31_uoc_lk_valid_c),
          .lk_pc_i                   (v31_uoc_lk_pc_c),
          .lk_sp_i                   ({2'b00, v31_ms_srat_top_w}),
          .lk_hold_i                 (v31_uoc_lk_hold_c),
          .lk_tos_resolve_en_i       (v31_srat_en_c),
          .lk_tos_head_i             (v31_ms_srat_top_w),
          .lk_tos_nano_i             (1'b0),
          .lk_hit_o                  (v31_uoc_lk_hit_w),
          .lk_uop_valid_o            (v31_uoc_uop_valid_w),
          .lk_uop_cls_o              (v31_uoc_uop_cls_w),
          .lk_uop_dom_o              (v31_uoc_uop_dom_w),
          .lk_uop_rd_o               (v31_uoc_uop_rd_w),
          .lk_uop_rs1_o              (v31_uoc_uop_rs1_w),
          .lk_uop_rs2_o              (v31_uoc_uop_rs2_w),
          .lk_uop_rs3_o              (v31_uoc_uop_rs3_w),
          .lk_uop_op_o               (v31_uoc_uop_op_w),
          .lk_uop_msz_o              (v31_uoc_uop_msz_w),
          .lk_uop_aux_o              (v31_uoc_uop_aux_w),
          .lk_uop_use_imm_o          (v31_uoc_uop_uimm_w),
          .lk_uop_is_amo_o           (v31_uoc_uop_amo_w),
          .lk_uop_amo_aq_o           (v31_uoc_uop_aq_w),
          .lk_uop_amo_rl_o           (v31_uoc_uop_rl_w),
          .lk_uop_is_linmem_o        (v31_uoc_uop_linmem_w),
          .lk_uop_bounds_ok_o        (),
          .lk_uop_oob_o              (),
          .lk_uop_flag0_o            (v31_uoc_uop_flag0_w),
          .lk_uop_flag1_o            (v31_uoc_uop_flag1_w),
          .lk_uop_ztso_o             (v31_uoc_uop_ztso_w),
          .lk_uop_wr_aux6_o          (v31_uoc_uop_waux_w),
          .lk_uop_rd_aux6_o          (v31_uoc_uop_raux_w),
          .lk_uop_ext_alu_o          (v31_uoc_uop_ext_w),
          .lk_uop_macro_first_o      (v31_uoc_uop_mfirst_w),
          .lk_uop_macro_last_o       (v31_uoc_uop_mlast_w),
          .lk_uop_store_auth_o       (),
          .lk_uop_no_irq_o           (v31_uoc_uop_noirq_w),
          .lk_uop_pcoff_o            (v31_uoc_uop_pcoff_w),
          .lk_uop_imm_o              (v31_uoc_uop_imm_w),
          .lk_guest_bytes_o          (),
          .lk_guest_ops_o            (),
          .lk_sp_exit_o              (),
          .lk_tail_kind_o            (v31_uoc_tail_kind_w),
          .lk_fallthrough_pc_o       (v31_uoc_fall_pc_w),
          .lk_branch_tgt_pc_o        (v31_uoc_br_tgt_w),
          .lk_canon_rat_o            (),
          .lk_trace_has_br0_o        (),
          .lk_trace_br0_slot_o       (),
          .lk_trace_br0_pred_taken_o (),
          .lk_trace_br0_alt_pc_o     (),
          .lk_trace_br0_alt_sp_o     (),
          .lk_any_oob_o              (v31_uoc_any_oob_w),
          .lk_oob_off_o              (),
          .lk_ustate_exit_o          (),
          .lk_uop_is_guard_o         (),
          .lk_uop_is_fold_csum_o     (),
          .lk_raw_tag_hit_o          (),
          .lk_tos_hdr_o              (),
          .rf_valid_i                (v31_uoc_rf_fire_c),
          .rf_pc_i                   (v31_cold_uop_pc_c[63:0]),
          .rf_sp_entry_i             ({2'b00, v31_srat_entry_top_q}),
          .rf_sp_exit_i              ({2'b00, v31_ms_srat_top_w}),
          .rf_tos_hdr_i              (12'd0),
          .rf_guest_bytes_i          (v31_cold_gbytes_c),
          .rf_guest_ops_i            (v31_cold_gops_c),
          .rf_tail_kind_i            (v31_cold_tail_kind_c),
          .rf_branch_tgt_pc_i        (v31_cold_br_tgt_c),
          .rf_uop_valid_i            (v31_cold_uop_valid_c),
          .rf_uop_cls_i              (v31_cold_uop_cls_c),
          .rf_uop_dom_i              (v31_cold_uop_dom_c),
          .rf_uop_rd_i               (v31_cold_uop_rd_c),
          .rf_uop_rs1_i              (v31_cold_uop_rs1_c),
          .rf_uop_rs2_i              (v31_cold_uop_rs2_c),
          .rf_uop_rs3_i              (v31_cold_uop_rs3_c),
          .rf_uop_op_i               (v31_cold_uop_op_c),
          .rf_uop_msz_i              (v31_cold_uop_msz_c),
          .rf_uop_aux_i              (v31_cold_uop_aux_c),
          .rf_uop_use_imm_i          (v31_cold_uop_uimm_c),
          .rf_uop_is_amo_i           (v31_cold_uop_amo_c),
          .rf_uop_amo_aq_i           (v31_cold_uop_aq_c),
          .rf_uop_amo_rl_i           (v31_cold_uop_rl_c),
          .rf_uop_is_linmem_i        (v31_cold_uop_linmem_c),
          .rf_uop_flag0_i            (v31_cold_uop_f0_c),
          .rf_uop_flag1_i            (v31_cold_uop_f1_c),
          .rf_uop_ztso_i             (v31_cold_uop_ztso_c),
          .rf_uop_wr_aux6_i          (v31_cold_uop_waux_c),
          .rf_uop_rd_aux6_i          (v31_cold_uop_raux_c),
          .rf_uop_ext_alu_i          (v31_cold_uop_ext_c),
          .rf_uop_macro_cont_prev_i  (~v31_cold_uop_mfirst_c),
          .rf_uop_macro_cont_next_i  (~v31_cold_uop_mlast_c),
          .rf_uop_no_irq_i           (v31_cold_uop_noirq_c),
          .rf_uop_pcoff_i            (v31_cold_pcoff_c),
          .rf_uop_imm_i              (v31_cold_uop_rf_imm_c),
          .rf_commit_valid_o         (),
          .rf_commit_written_o       (),
          .rf_commit_lanes_o         (),
          .rf_commit_hdr_o           (),
          .rf_commit_cl_meta_o       (),
          .call_push_i               (1'b0),
          .call_pop_i                (1'b0),
          .call_ret_pc_i             (64'd0),
          .call_caller_sp_i          (5'd0),
          .call_ret_pc_o             (),
          .call_caller_sp_o          (),
          .call_win_id_o             (),
          .call_depth_o              (),
          .frame_spill_req_o         (),
          .frame_fill_req_o          (),
          .o_uc_hit_ctr_o            (),
          .o_uc_miss_ctr_o           (),
          .o_uc_fill_ctr_o           (),
          .o_uc_inv_ctr_o            ()
      );

      // ----------------------------------- 8. Pure-Native SMT 4+4 Dual-FE Arbiter
      logic [3:0]        v31_arb_host_mask_c;
      logic [255:0]      v31_arb_host_pc_c;
      logic [447:0]      v31_arb_host_pay_c;
      logic [255:0]      v31_arb_guest_pc_c;
      logic [447:0]      v31_arb_guest_pay_c;
      logic              v31_arb_host_v_c;
      logic              v31_arb_guest_v_c;

      always_comb begin : comb_v31_arb_pack
        v31_arb_host_mask_c = 4'b0000;
        v31_arb_host_pc_c   = 256'd0;
        v31_arb_host_pay_c  = 448'd0;
        v31_arb_guest_pc_c  = 256'd0;
        v31_arb_guest_pay_c = 448'd0;
        for (int unsigned l = 0; l < 4; l++) begin
          if (v31_smt_coexec_en_c && fe_pkt_push_valid_c && (l < FE_PREFUS_W) &&
              (l < int'(fe_pkt_push_count_c))) begin
            v31_arb_host_mask_c[l]         = 1'b1;
            v31_arb_host_pc_c[l*64 +: 64]  = fe_pkt_pc_c[l];
            v31_arb_host_pay_c[l*112 +: 32]= fe_pkt_bits_c[l];
          end
          v31_arb_guest_pc_c[l*64 +: 64]    = v31_smt_t1_out_pc_w[l];
          v31_arb_guest_pay_c[l*112 +: 112] = v31_smt_t1_out_uop_w[l];
        end
      end

      assign v31_smt_tb_pipe_empty_c = !v31_smt_can_slice_c && !v31_smt_wait_d0_q && !v31_tb_d0_busy_w &&
                                       !(|v31_smt_t1_out_valid_w) &&
                                       (!v31_pipe_busy_w || (v31_smt_pipe_drain_q == 4'd0));
      assign v31_arb_host_v_c  = v31_smt_coexec_en_c && (v31_hk_st_q == V31_HK_IDLE) &&
                                 !v31_hk_l0_hit_c && !v31_smt_t1_has_ctrl_c && !v31_smt_trap_pend_q &&
                                 fe_fast_fetch_en_i && fe_pkt_push_valid_c && (|v31_arb_host_mask_c);
      assign v31_arb_guest_v_c = v31_use_smt_src_c && !v31_smt_trap_pend_q && (|v31_smt_t1_valid_clamp_c);

      mosaic_dual_fe_arb #(
          .HOST_W    (4),
          .GUEST_W   (4),
          .OUT_W     (4),
          .PAYLOAD_W (112),
          .HART_W    (2),
          .VMID_W    (8),
          .ASID_W    (16)
      ) u_v31_dual_fe_arb (
          .clk_i                  (clk),
          .rst_n_i                (!rst),
          .qos_mode_i             (2'd0),
          .coexec_en_i            (v31_smt_coexec_en_c),
          .dual_backend_en_i      (1'b0),
          .host_valid_i           (v31_arb_host_v_c),
          .host_lane_mask_i       (v31_arb_host_mask_c),
          .host_pc_i              (v31_arb_host_pc_c),
          .host_payload_i         (v31_arb_host_pay_c),
          .host_hart_id_i         (2'd0),
          .host_vmid_i            (csr_hgatp[51:44]),
          .host_asid_i            (csr_satp[59:44]),
          .host_ready_o           (v31_arb_host_rdy_w),
          .guest_valid_i          (v31_arb_guest_v_c),
          .guest_lane_mask_i      (v31_smt_t1_valid_clamp_c),
          .guest_pc_i             (v31_arb_guest_pc_c),
          .guest_payload_i        (v31_arb_guest_pay_c),
          .guest_hart_id_i        (2'd1),
          .guest_vmid_i           (csr_hgatp[51:44]),
          .guest_asid_i           (csr_satp[59:44]),
          .guest_ready_o          (v31_arb_guest_rdy_w),
          .host_store_valid_i     (w22_dmem_wr_inv_c),
          .host_store_addr_i      (w22_dmem_wr_pa_c),
          .host_fence_i_i         (icache_flush),
          .guest_uoc_inv_ready_i  (1'b1),
          .guest_coh_inv_valid_o  (),
          .guest_coh_inv_addr_o   (),
          .guest_fence_i_o        (),
          .smc_inv_pending_o      (),
          .smc_fifo_full_o        (),
          .out_ready_i            (v31_iq_ready_c),
          .out_valid_o            (v31_arb_out_v_w),
          .out_lane_valid_o       (v31_arb_out_mask_w),
          .out_lane_pc_o          (),
          .out_lane_payload_o     (),
          .out_lane_fe_src_o      (v31_arb_out_src_w),
          .out_lane_hart_id_o     (),
          .out_lane_vmid_o        (),
          .out_lane_asid_o        (),
          .out_lane_tid_o         (),
          .out_lane_mode_key_o    (),
          .h0_issue_valid_o       (),
          .h0_issue_mask_o        (),
          .h0_issue_pc_o          (),
          .h0_issue_payload_o     (),
          .h0_issue_fe_src_o      (),
          .h0_issue_hart_id_o     (),
          .h0_issue_vmid_o        (),
          .h0_issue_asid_o        (),
          .h0_issue_tid_o         (),
          .h0_issue_mode_key_o    (),
          .h1_issue_valid_o       (),
          .h1_issue_mask_o        (),
          .h1_issue_pc_o          (),
          .h1_issue_payload_o     (),
          .h1_issue_fe_src_o      (),
          .h1_issue_hart_id_o     (),
          .h1_issue_vmid_o        (),
          .h1_issue_asid_o        (),
          .h1_issue_tid_o         (),
          .h1_issue_mode_key_o    (),
          .grant_host_o           (),
          .grant_guest_o          (),
          .coissue_same_cyc_o     (),
          .domain_alias_blocked_o (),
          .o_host_wait_o          (),
          .o_guest_wait_o         (),
          .o_host_grant_ctr_o     (),
          .o_guest_grant_ctr_o    (),
          .o_coissue_ctr_o        (),
          .o_smc_inv_ctr_o        (),
          .o_vmexit_preempt_ctr_o ()
      );

      assign v31_smt_guest_fire_c    = v31_arb_guest_v_c && v31_arb_guest_rdy_w && v31_iq_ready_c;
      assign v31_smt_co_inj_c        = v31_smt_guest_fire_c && v31_arb_host_v_c && v31_arb_host_rdy_w;
      assign v31_smt_solo_inj_c      = v31_smt_guest_fire_c && !(v31_arb_host_v_c && v31_arb_host_rdy_w);
      assign v31_smt_trap_inj_c      = v31_smt_coexec_en_c && v31_smt_trap_pend_q && !cvm_active_c &&
                                       (v31_hk_st_q == V31_HK_IDLE) && !v31_hk_l0_hit_c && !v31_smt_guest_fire_c;
      assign v31_smt_hold_native_c   = v31_smt_coexec_en_c &&
                                       ((v31_arb_host_v_c && !v31_arb_host_rdy_w) ||
                                        (v31_arb_guest_v_c && v31_smt_t1_has_ctrl_c) ||
                                        v31_smt_trap_inj_c);
      assign v31_smt_t1_out_ready_c  = v31_use_smt_src_c && !v31_smt_trap_pend_q &&
                                       (v31_smt_t1_drop_c || (v31_arb_guest_rdy_w && v31_iq_ready_c));

      // ----------------------------------- 9. Bridge Input Mux & u_v31_bridge
      logic              v31_br_active_c;
      logic [3:0]        v31_br_valid_c;
      logic [11:0]       v31_br_cls_c;
      logic [7:0]        v31_br_dom_c;
      logic [23:0]       v31_br_rd_c, v31_br_rs1_c, v31_br_rs2_c, v31_br_rs3_c;
      logic [255:0]      v31_br_imm_c, v31_br_pc_c;
      logic [23:0]       v31_br_op_c;
      logic [11:0]       v31_br_msz_c, v31_br_aux_c;
      logic [3:0]        v31_br_uimm_c, v31_br_amo_c, v31_br_aq_c, v31_br_rl_c;
      logic [3:0]        v31_br_ext_c, v31_br_f0_c, v31_br_f1_c;
      logic [3:0]        v31_br_waux_c, v31_br_raux_c, v31_br_noirq_c;
      logic [3:0]        v31_br_mfirst_c, v31_br_mlast_c;
      logic [15:0]       v31_br_glen_c;
      logic [31:0]       v31_br_fp80_c;
      logic [3:0]        v31_br_ztso_c;
      logic [3:0]        v31_br_linmem_c;
      logic [15:0]       v31_br_secdelta_c;
      logic              v31_br_trap_v_c, v31_br_oob_trap_c;
      logic [63:0]       v31_br_trap_pc_c;
      logic [7:0]        v31_br_trap_code_c;

      logic                                    v31_br_inj_valid_w;
      logic [V31_CNT_W-1:0]                    v31_br_inj_count_w;
      logic [V31_EMIT_W*CORE_XLEN-1:0]         v31_br_inj_pc_w;
      logic [V31_EMIT_W*CORE_CTL_BITS-1:0]     v31_br_inj_ctl_w;
      logic [V31_EMIT_W*3-1:0]                 v31_br_inj_len_w;
      logic [V31_EMIT_W*32-1:0]                v31_br_inj_bits_w;
      logic [V31_EMIT_W*4-1:0]                 v31_br_reg_ext_w;
      logic [V31_EMIT_W*2-1:0]                 v31_br_uv_up_w;
      logic [V31_EMIT_W-1:0]                   v31_br_is_uexit_w;
      logic [7:0]                              v31_br_uexit_reason_w;
      logic [31:0]                             v31_br_uexit_raw_w;
      logic [V31_EMIT_W-1:0]                   v31_br_is_call_native_w;
      logic [V31_EMIT_W*8-1:0]                 v31_br_fp80_meta_w;
      logic [V31_EMIT_W-1:0]                   v31_br_ztso_w;
      logic [V31_EMIT_W*4-1:0]                 v31_br_secdelta_w;
      logic                                    v31_br_emit_ready_w;

      // Pure state-only room check (depends ONLY on registered dbuf_occupancy -> 0 UNOPTFLAT!)
      assign v31_iq_ready_c     = (dbuf_occupancy <= CORE_DBUF_CNT_W'(CORE_DBUF_DEPTH - CORE_DECODE_W)) &&
                                  ((FE_PFIFO_N >= 32) || !fe_bpu_en_i ||
                                   (fe_pf_cnt_q <= FE_PFIFO_CNT_W'(FE_PFIFO_N - CORE_DECODE_W))) &&
                                  !dbuf_hold && !dbuf_purge && !ext_admit_hold_i;
      assign v31_fe_out_ready_c = (v31_hk_st_q == V31_HK_WAIT_OUT)
                                ? v31_iq_ready_c
                                : (cvm_active_c
                                   ? (v31_iq_ready_c && !v31_uoc_use_hit_c && !v31_defer_trap_q && !v31_ft_fault_v_q)
                                   : 1'b1);
      assign v31_hk_out_fire_c  = v31_hk_inj_valid_c && v31_iq_ready_c;

      always_comb begin : comb_v31_bridge_mux
        logic [63:0] uoc_pc_k_v;
        uoc_pc_k_v         = 64'd0;
        v31_br_active_c    = cvm_active_c || v31_hk_inj_valid_c || v31_smt_guest_fire_c;
        v31_br_valid_c     = 4'b0000;
        v31_br_cls_c       = 12'd0;
        v31_br_dom_c       = 8'd0;
        v31_br_rd_c        = 24'd0;
        v31_br_rs1_c       = 24'd0;
        v31_br_rs2_c       = 24'd0;
        v31_br_rs3_c       = 24'd0;
        v31_br_imm_c       = 256'd0;
        v31_br_pc_c        = 256'd0;
        v31_br_op_c        = 24'd0;
        v31_br_msz_c       = 12'd0;
        v31_br_aux_c       = 12'd0;
        v31_br_uimm_c      = 4'd0;
        v31_br_amo_c       = 4'd0;
        v31_br_aq_c        = 4'd0;
        v31_br_rl_c        = 4'd0;
        v31_br_ext_c       = 4'd0;
        v31_br_f0_c        = 4'd0;
        v31_br_f1_c        = 4'd0;
        v31_br_waux_c      = 4'd0;
        v31_br_raux_c      = 4'd0;
        v31_br_noirq_c     = 4'd0;
        v31_br_mfirst_c    = 4'hF;
        v31_br_mlast_c     = 4'hF;
        v31_br_glen_c      = 16'h4444;
        v31_br_fp80_c      = 32'd0;
        v31_br_ztso_c      = 4'd0;
        v31_br_linmem_c    = 4'd0;
        v31_br_secdelta_c  = 16'd0;
        v31_br_trap_v_c    = 1'b0;
        v31_br_oob_trap_c  = 1'b0;
        v31_br_trap_pc_c   = 64'd0;
        v31_br_trap_code_c = 8'd0;

        if (v31_hk_milli_c) begin
          // Slot-0 Hook millicode redirect (direct JAL x0 to csr_mhook_target_pc in exact program order)
          v31_br_valid_c      = 4'b0001;
          v31_br_cls_c[2:0]   = 3'd1; // UOP_BRANCH
          v31_br_op_c[5:0]    = 6'd4; // JAL
          v31_br_rd_c[5:0]    = 6'd0;
          v31_br_uimm_c[0]    = 1'b1;
          v31_br_pc_c[63:0]   = v31_hk_pc_q;
          v31_br_imm_c[63:0]  = csr_mhook_target_pc;
          v31_br_glen_c[3:0]  = v31_hk_len_q;
        end else if (v31_hk_trap_c) begin
          // Slot-0 Hook precise trap (EXC_ILLEGAL_INSN at exact hooked PC)
          v31_br_trap_v_c     = 1'b1;
          v31_br_oob_trap_c   = 1'b0;
          v31_br_trap_pc_c    = v31_hk_pc_q;
          v31_br_trap_code_c  = 8'd2;
        end else if (cvm_active_c && v31_defer_trap_q) begin
          v31_br_trap_v_c     = 1'b1;
          v31_br_oob_trap_c   = 1'b0;
          v31_br_trap_pc_c    = v31_defer_trap_pc_q;
          v31_br_trap_code_c  = 8'd20;
        end else if (v31_uoc_use_hit_c) begin
          if (v31_uoc_any_oob_w) begin
            v31_br_trap_v_c    = 1'b1;
            v31_br_oob_trap_c  = 1'b1;
            v31_br_trap_pc_c   = v31_tb_pc_q;
            v31_br_trap_code_c = 8'd24;
          end else begin
            v31_br_valid_c   = v31_uoc_uop_valid_w;
            v31_br_cls_c     = v31_uoc_uop_cls_w;
            v31_br_dom_c     = v31_uoc_uop_dom_w;
            v31_br_rd_c      = v31_uoc_uop_rd_w;
            v31_br_rs1_c     = v31_uoc_uop_rs1_w;
            v31_br_rs2_c     = v31_uoc_uop_rs2_w;
            v31_br_rs3_c     = v31_uoc_uop_rs3_w;
            v31_br_op_c      = v31_uoc_uop_op_w;
            v31_br_msz_c     = v31_uoc_uop_msz_w;
            v31_br_aux_c     = v31_uoc_uop_aux_w;
            v31_br_uimm_c    = v31_uoc_uop_uimm_w;
            v31_br_amo_c     = v31_uoc_uop_amo_w;
            v31_br_aq_c      = v31_uoc_uop_aq_w;
            v31_br_rl_c      = v31_uoc_uop_rl_w;
            v31_br_ext_c     = v31_uoc_uop_ext_w;
            v31_br_f0_c      = v31_uoc_uop_flag0_w;
            v31_br_f1_c      = v31_uoc_uop_flag1_w;
            v31_br_waux_c    = v31_uoc_uop_waux_w;
            v31_br_raux_c    = v31_uoc_uop_raux_w;
            v31_br_noirq_c   = v31_uoc_uop_noirq_w;
            v31_br_mfirst_c  = v31_uoc_uop_mfirst_w;
            v31_br_mlast_c   = v31_uoc_uop_mlast_w;
            v31_br_ztso_c    = v31_uoc_uop_ztso_w;
            v31_br_linmem_c  = v31_uoc_uop_linmem_w;
            for (int unsigned k = 0; k < 4; k++) begin
              uoc_pc_k_v              = v31_tb_pc_q + {58'd0, v31_uoc_uop_pcoff_w[k*6 +: 6]};
              v31_br_pc_c[k*64 +: 64] = uoc_pc_k_v;
              v31_br_imm_c[k*64 +: 64]= ((v31_uoc_uop_cls_w[k*3 +: 3] == 3'd1) &&
                                         (v31_uoc_uop_op_w[k*6 +: 6] != 6'd5))
                                        ? (uoc_pc_k_v + v31_uoc_uop_imm_w[k*64 +: 64])
                                        : v31_uoc_uop_imm_w[k*64 +: 64];
            end
          end
        end else if ((cvm_active_c && !v31_ft_fault_v_q && v31_cold_out_v_c) ||
                     (v31_hk_inj_valid_c && !v31_fe_out_trap_w[0]) ||
                     v31_smt_guest_fire_c) begin
          if (v31_cold_l0_trap_c && cvm_active_c) begin
            v31_br_trap_v_c    = 1'b1;
            v31_br_oob_trap_c  = 1'b0;
            v31_br_trap_pc_c   = v31_src_pc_c[v31_cold_trap_idx_c];
            v31_br_trap_code_c = 8'd20;
          end else begin
            v31_br_valid_c    = v31_cold_uop_valid_c;
            v31_br_cls_c      = v31_cold_uop_cls_c;
            v31_br_dom_c      = v31_cold_uop_dom_c;
            v31_br_rd_c       = v31_cold_uop_rd_c;
            v31_br_rs1_c      = v31_cold_uop_rs1_c;
            v31_br_rs2_c      = v31_cold_uop_rs2_c;
            v31_br_rs3_c      = v31_cold_uop_rs3_c;
            v31_br_op_c       = v31_cold_uop_op_c;
            v31_br_msz_c      = v31_cold_uop_msz_c;
            v31_br_aux_c      = v31_cold_uop_aux_c;
            v31_br_uimm_c     = v31_cold_uop_uimm_c;
            v31_br_amo_c      = v31_cold_uop_amo_c;
            v31_br_aq_c       = v31_cold_uop_aq_c;
            v31_br_rl_c       = v31_cold_uop_rl_c;
            v31_br_ext_c      = v31_cold_uop_ext_c;
            v31_br_f0_c       = v31_cold_uop_f0_c;
            v31_br_f1_c       = v31_cold_uop_f1_c;
            v31_br_waux_c     = v31_cold_uop_waux_c;
            v31_br_raux_c     = v31_cold_uop_raux_c;
            v31_br_noirq_c    = v31_cold_uop_noirq_c;
            v31_br_mfirst_c   = v31_cold_uop_mfirst_c;
            v31_br_mlast_c    = v31_cold_uop_mlast_c;
            v31_br_glen_c     = v31_cold_uop_glen_c;
            v31_br_fp80_c     = v31_cold_uop_fp80_c;
            v31_br_ztso_c     = v31_cold_uop_ztso_c;
            v31_br_linmem_c   = v31_cold_uop_linmem_c;
            v31_br_secdelta_c = v31_cold_uop_secdelta_c;
            v31_br_pc_c       = v31_cold_uop_pc_c;
            v31_br_imm_c      = v31_cold_uop_imm_c;
          end
        end
      end

      // Phase 4B Atomic Paired Store/STM Bridge Allowance (R01==0):
      // Allow mid-macro (!mlast) UOP_STORE through u_v31_bridge ONLY when the entire
      // same-PC multi-uop macro in this bundle is a pure-store sequence (2..4 stores,
      // optionally followed by 1 trailing pure-ALU base-writeback) guarded by
      // CORE_PAIR_MEM_EN atomic preflight (`p_pair_st_detect`). Any other mid-macro
      // store/AMO still trips Wave 22B I05!
      logic [V31_EMIT_W-1:0] v31_br_pair_st_ov_c;
      always_comb begin : comb_v31_pair_st_ov
        logic        ok_v, closed_v;
        int unsigned nst_v, ke_v;
        v31_br_pair_st_ov_c = {V31_EMIT_W{1'b0}};
        ok_v                = 1'b0;
        closed_v            = 1'b0;
        nst_v               = 0;
        ke_v                = 0;
        if (CORE_PAIR_MEM_EN && cvm_active_c && !v31_br_trap_v_c) begin
          for (int unsigned k0 = 0; k0 < V31_EMIT_W; k0++) begin
            if (v31_br_valid_c[k0] && v31_br_mfirst_c[k0] && !v31_br_mlast_c[k0] &&
                (v31_br_cls_c[k0*3 +: 3] == 3'd4)) begin
              ok_v     = 1'b1;
              closed_v = 1'b0;
              nst_v    = 1;
              ke_v     = k0;
              for (int unsigned k1 = 0; k1 < V31_EMIT_W; k1++) begin
                if ((k1 > k0) && ok_v && !closed_v) begin
                  if (!v31_br_valid_c[k1] || v31_br_mfirst_c[k1] ||
                      (v31_br_pc_c[k1*64 +: 64] != v31_br_pc_c[k0*64 +: 64])) begin
                    ok_v = 1'b0;
                  end else if (v31_br_cls_c[k1*3 +: 3] == 3'd4) begin
                    nst_v = nst_v + 1;
                    if (v31_br_mlast_c[k1]) begin
                      closed_v = 1'b1;
                      ke_v     = k1;
                    end
                  end else if (v31_br_mlast_c[k1] && (v31_br_cls_c[k1*3 +: 3] == 3'd0) && (nst_v >= 2)) begin
                    closed_v = 1'b1;
                    ke_v     = k1;
                  end else begin
                    ok_v = 1'b0;
                  end
                end
              end
              if (ok_v && closed_v && (nst_v >= 2)) begin
                for (int unsigned ks = 0; ks < V31_EMIT_W; ks++) begin
                  if ((ks >= k0) && (ks <= ke_v)) begin
                    v31_br_pair_st_ov_c[ks] = 1'b1;
                  end
                end
              end
            end
          end
        end
      end

      mosaic_chimera_uop_bridge #(
          .EMIT_W     (V31_EMIT_W),
          .XLEN       (CORE_XLEN),
          .REG_OUT_EN (1'b0)
      ) u_v31_bridge (
          .chimera_active_i      (v31_br_active_c),
          .emit_valid_i          (v31_br_valid_c[V31_EMIT_W-1:0]),
          .emit_class_i          (v31_br_cls_c[V31_EMIT_W*3-1:0]),
          .emit_domain_i         (v31_br_dom_c[V31_EMIT_W*2-1:0]),
          .emit_rd_i             (v31_br_rd_c[V31_EMIT_W*6-1:0]),
          .emit_rs1_i            (v31_br_rs1_c[V31_EMIT_W*6-1:0]),
          .emit_rs2_i            (v31_br_rs2_c[V31_EMIT_W*6-1:0]),
          .emit_rs3_i            (v31_br_rs3_c[V31_EMIT_W*6-1:0]),
          .emit_imm_i            (v31_br_imm_c[V31_EMIT_W*64-1:0]),
          .emit_pc_i             (v31_br_pc_c[V31_EMIT_W*64-1:0]),
          .emit_op_i             (v31_br_op_c[V31_EMIT_W*6-1:0]),
          .emit_mem_size_i       (v31_br_msz_c[V31_EMIT_W*3-1:0]),
          .emit_aux_ctrl_i       (v31_br_aux_c[V31_EMIT_W*3-1:0]),
          .emit_use_imm_i        (v31_br_uimm_c[V31_EMIT_W-1:0]),
          .emit_is_amo_i         (v31_br_amo_c[V31_EMIT_W-1:0]),
          .emit_amo_aq_i         (v31_br_aq_c[V31_EMIT_W-1:0]),
          .emit_amo_rl_i         (v31_br_rl_c[V31_EMIT_W-1:0]),
          .emit_is_ext_alu_i     (v31_br_ext_c[V31_EMIT_W-1:0]),
          .emit_op_flag0_i       (v31_br_f0_c[V31_EMIT_W-1:0]),
          .emit_op_flag1_i       (v31_br_f1_c[V31_EMIT_W-1:0]),
          .trap_valid_i          (v31_br_trap_v_c),
          .oob_trap_i            (v31_br_oob_trap_c),
          .trap_pc_i             (v31_br_trap_pc_c),
          .virtual_trap_i        (1'b0),
          .sys_intercept_mask_i  (csr_ssys_intercept[31:0]),
          .emit_sys_intercept_i  ({V31_EMIT_W{1'b0}}),
          .emit_macro_first_i    (v31_br_mfirst_c[V31_EMIT_W-1:0]),
          .emit_macro_last_i     (v31_br_mlast_c[V31_EMIT_W-1:0] | v31_br_pair_st_ov_c),
          .emit_guest_len_i      (v31_br_glen_c[V31_EMIT_W*4-1:0]),
          .emit_wr_aux6_i        (v31_br_waux_c[V31_EMIT_W-1:0]),
          .emit_rd_aux6_i        (v31_br_raux_c[V31_EMIT_W-1:0]),
          .emit_no_irq_i         (v31_br_noirq_c[V31_EMIT_W-1:0]),
          .guest_meta_pack_en_i  (cvm_active_c),
          .vec_vlen256_en_i      (1'b0),
          .ext_rat_en_i          (cvm_ext_rat_en_c),
          .uexit_en_i            (uexit_hw_en_c),
          .trap_code_i           (v31_br_trap_code_c),
          .emit_fp80_meta_i      (v31_br_fp80_c[V31_EMIT_W*8-1:0]),
          .emit_ztso_i           (v31_br_ztso_c[V31_EMIT_W-1:0]),
          .emit_sec_pc_delta_i   (v31_br_secdelta_c[V31_EMIT_W*4-1:0]),
          .clk_i                 (clk),
          .rst_n_i               (!rst),
          .flush_i               (rob_flush_pulse || v31_tb_redir_c),
          .inj_ready_i           (v31_iq_ready_c),
          .inj_en_o              (),
          .inj_valid_o           (v31_br_inj_valid_w),
          .inj_count_o           (v31_br_inj_count_w),
          .inj_pc_o              (v31_br_inj_pc_w),
          .inj_ctl_o             (v31_br_inj_ctl_w),
          .inj_len_o             (v31_br_inj_len_w),
          .inj_bits_o            (v31_br_inj_bits_w),
          .inj_sys_intercept_o   (),
          .inj_cfi_trap_o        (),
          .inj_cfi_kind_o        (),
          .inj_tag_valid_o       (),
          .inj_tag_pmm_o         (),
          .inj_tag_meta_o        (),
          .inj_reg_ext_o         (v31_br_reg_ext_w),
          .inj_uv_upper_mode_o   (v31_br_uv_up_w),
          .inj_is_uexit_o        (v31_br_is_uexit_w),
          .inj_uexit_reason_o    (v31_br_uexit_reason_w),
          .inj_uexit_raw_o       (v31_br_uexit_raw_w),
          .inj_is_call_native_o  (v31_br_is_call_native_w),
          .inj_fp80_meta_o       (v31_br_fp80_meta_w),
          .inj_ztso_o            (v31_br_ztso_w),
          .inj_sec_pc_delta_o    (v31_br_secdelta_w),
          .emit_ready_o          (v31_br_emit_ready_w)
      );

      // Compact compacted-slot linmem & macro-boundary sidebands aligned with u_v31_bridge output
      logic [V31_EMIT_W-1:0] v31_br_linmem_pack_c;
      logic [V31_EMIT_W-1:0] v31_br_mfirst_pack_c;
      logic [V31_EMIT_W-1:0] v31_br_mlast_pack_c;
      always_comb begin : comb_v31_linmem_pack
        int unsigned sl_v;
        v31_br_linmem_pack_c = {V31_EMIT_W{1'b0}};
        v31_br_mfirst_pack_c = {V31_EMIT_W{1'b1}};
        v31_br_mlast_pack_c  = {V31_EMIT_W{1'b1}};
        sl_v = 0;
        for (int unsigned k = 0; k < V31_EMIT_W; k++) begin
          if (v31_br_valid_c[k] && (sl_v < V31_EMIT_W)) begin
            v31_br_linmem_pack_c[sl_v] = v31_br_linmem_c[k];
            v31_br_mfirst_pack_c[sl_v] = v31_br_mfirst_c[k];
            v31_br_mlast_pack_c[sl_v]  = v31_br_mlast_c[k];
            sl_v = sl_v + 1;
          end
        end
      end

      // Fetch fault synthetic control word (ITLB / PMP / IMEM bus fault)
      logic                    v31_send_fault_c;
      mosaic_pkg::decode_ctl_t v31_fault_ctl_c;
      assign v31_send_fault_c = cvm_active_c && v31_ft_fault_v_q && !v31_ft_fault_sent_q &&
                                !v31_tb_redir_c && !v31_pipe_busy_w && !v31_uoc_s2_v_q;
      always_comb begin : comb_v31_fault_ctl
        v31_fault_ctl_c                   = '0;
        v31_fault_ctl_c.valid             = 1'b1;
        v31_fault_ctl_c.illegal           = 1'b0;
        v31_fault_ctl_c.is_system         = 1'b1;
        v31_fault_ctl_c.is_fetch_fault    = 1'b1;
        v31_fault_ctl_c.fetch_fault_cause = v31_ft_fault_cause_q;
      end

      // ----------------------------------- 10. IQ Sideband Ring + ROB Metadata
      localparam int unsigned V31_IQ_IDX_W = (CORE_DBUF_DEPTH <= 1) ? 1 : $clog2(CORE_DBUF_DEPTH);
      function automatic logic [V31_IQ_IDX_W-1:0] v31_iq_wrap(input logic [V31_IQ_IDX_W:0] sum_in);
        return (sum_in >= (V31_IQ_IDX_W+1)'(CORE_DBUF_DEPTH))
             ? V31_IQ_IDX_W'(sum_in - (V31_IQ_IDX_W+1)'(CORE_DBUF_DEPTH))
             : sum_in[V31_IQ_IDX_W-1:0];
      endfunction

      logic [V31_IQ_IDX_W-1:0]    v31_iq_head_q;
      logic [CORE_DBUF_CNT_W-1:0] v31_iq_occ_q;
      logic [CORE_DBUF_DEPTH-1:0] v31_iq_linmem_mem_q;
      logic [CORE_ALLOC_N-1:0]    v31_iq_out_linmem_c, v31_r1_linmem_q;
      logic [CORE_DBUF_DEPTH-1:0] v31_iq_ztso_mem_q;
      logic [CORE_ALLOC_N-1:0]    v31_iq_out_ztso_c, v31_r1_ztso_q;
      logic [CORE_DBUF_DEPTH-1:0] v31_iq_call_nat_mem_q;
      logic [CORE_ALLOC_N-1:0]    v31_r1_call_nat_q;
      logic [3:0]                 v31_iq_reg_ext_mem_q      [0:CORE_DBUF_DEPTH-1];
      logic [3:0]                 v31_r1_reg_ext_q          [0:CORE_ALLOC_N-1];
      logic [1:0]                 v31_iq_uv_up_mem_q        [0:CORE_DBUF_DEPTH-1];
      logic [1:0]                 v31_r1_uv_up_q            [0:CORE_ALLOC_N-1];
      logic [7:0]                 v31_iq_fp80_meta_mem_q    [0:CORE_DBUF_DEPTH-1];
      logic [7:0]                 v31_r1_fp80_meta_q        [0:CORE_ALLOC_N-1];
      logic [CORE_DBUF_DEPTH-1:0] v31_iq_is_uexit_mem_q;
      logic [CORE_ALLOC_N-1:0]    v31_iq_out_is_uexit_c, v31_r1_is_uexit_q;
      logic [7:0]                 v31_iq_uexit_reason_mem_q [0:CORE_DBUF_DEPTH-1];
      logic [7:0]                 v31_iq_out_uexit_reason_c [0:CORE_ALLOC_N-1];
      logic [7:0]                 v31_r1_uexit_reason_q     [0:CORE_ALLOC_N-1];
      logic [31:0]                v31_iq_uexit_raw_mem_q    [0:CORE_DBUF_DEPTH-1];
      logic [31:0]                v31_iq_out_uexit_raw_c    [0:CORE_ALLOC_N-1];
      logic [31:0]                v31_r1_uexit_raw_q        [0:CORE_ALLOC_N-1];

      logic [CORE_DBUF_DEPTH-1:0] v31_iq_is_hook_mem_q;
      logic [CORE_ALLOC_N-1:0]    v31_iq_out_is_hook_c, v31_r1_is_hook_q, v31_dbuf_is_hook_c;
      logic [CORE_DBUF_DEPTH-1:0] v31_iq_tid_mem_q;
      logic [CORE_ALLOC_N-1:0]    v31_iq_out_tid_c, v31_r1_tid_q, v31_dbuf_tid_c;
      logic [CORE_DBUF_DEPTH-1:0] v31_iq_from_bridge_mem_q;
      logic [CORE_ALLOC_N-1:0]    v31_iq_out_from_bridge_c, v31_r1_from_bridge_q;

      logic [CORE_ROB_N-1:0]      v31_rob_no_irq_q;
      logic [CORE_ROB_N-1:0]      v31_rob_gfirst_q;
      logic [CORE_ROB_N-1:0]      v31_rob_glast_q;
      logic [CORE_ROB_N-1:0]      v31_rob_is_hook_q;
      logic [CORE_ROB_N-1:0]      v31_rob_tid_q;
      logic [CORE_ROB_N-1:0]      v31_rob_rvc_q;

      assign v31_smt_head0_is_tb_w = rob_head_valid[0] && v31_rob_tid_q[rob_head_index[0]];
      assign v31_br_rec_is_tb_w    = v31_smt_coexec_en_c && v31_rob_tid_q[br_rec_idx_c];
      assign v31_br_rec_ta_pc_w    = v31_ckpt_ta_pc_q[br_rec_id_c];
      assign v31_unckpt_redir_tb_w = v31_smt_coexec_en_c && v31_unckpt_redir_tb_q;
      assign v31_ta_arch_pc_w      = v31_ta_arch_pc_nxt_c;

      always_comb begin : comb_v31_arch_retire_next
        logic [63:0]           ta_pc_v, tb_pc_v, ret_len_v;
        logic [15:0]           tb_rem_v;
        logic [CORE_IDX_W-1:0] rslot_v;
        ta_pc_v   = v31_ta_arch_pc_q;
        tb_pc_v   = v31_smt_arch_pc_q;
        tb_rem_v  = v31_smt_arch_rem_q;
        rslot_v   = {CORE_IDX_W{1'b0}};
        ret_len_v = 64'd4;
        for (int unsigned rl = 0; rl < CORE_RET_N; rl++) begin
          if (rob_retire_ack[rl]) begin
            rslot_v   = rob_head_index[rl];
            ret_len_v = v31_rob_rvc_q[rslot_v] ? 64'd2 : 64'd4;
            if (v31_rob_tid_q[rslot_v]) begin
              tb_pc_v = (fe_rob_is_ctrl_q[rslot_v] && bot_res_taken_q[fe_rob_bot_idx_q[rslot_v]])
                      ? bot_target_q[fe_rob_bot_idx_q[rslot_v]]
                      : (rob_head_pc[rl] + ret_len_v);
              if (tb_rem_v != 16'd0) tb_rem_v = tb_rem_v - 16'd1;
            end else begin
              ta_pc_v = (fe_rob_is_ctrl_q[rslot_v] && bot_res_taken_q[fe_rob_bot_idx_q[rslot_v]])
                      ? bot_target_q[fe_rob_bot_idx_q[rslot_v]]
                      : (rob_br_pc_c[rl] + ret_len_v);
            end
          end
        end
        v31_ta_arch_pc_nxt_c   = ta_pc_v;
        v31_smt_arch_pc_nxt_c  = tb_pc_v;
        v31_smt_arch_rem_nxt_c = tb_rem_v;
      end

      always_comb begin : comb_v31_iq_meta_rd
        for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
          logic [V31_IQ_IDX_W-1:0] ridx_v;
          ridx_v = v31_iq_wrap({1'b0, v31_iq_head_q} + (V31_IQ_IDX_W+1)'(a));
          v31_iq_out_linmem_c[a]         = v31_iq_linmem_mem_q[ridx_v];
          cvm_dbuf_is_linmem_w[a]        = CORE_PIPE_RENAME ? v31_r1_linmem_q[a] : v31_iq_out_linmem_c[a];
          v31_iq_out_ztso_c[a]           = v31_iq_ztso_mem_q[ridx_v];
          cvm_dbuf_ztso_w[a]             = CORE_PIPE_RENAME ? v31_r1_ztso_q[a] : v31_iq_out_ztso_c[a];
          cvm_iq_out_is_call_native_w[a] = v31_iq_call_nat_mem_q[ridx_v];
          cvm_dbuf_is_call_native_w[a]   = CORE_PIPE_RENAME ? v31_r1_call_nat_q[a] : cvm_iq_out_is_call_native_w[a];
          cvm_iq_out_reg_ext_w[a]        = v31_iq_reg_ext_mem_q[ridx_v];
          cvm_dbuf_reg_ext_w[a]          = CORE_PIPE_RENAME ? v31_r1_reg_ext_q[a] : cvm_iq_out_reg_ext_w[a];
          cvm_iq_out_uv_up_w[a]          = v31_iq_uv_up_mem_q[ridx_v];
          cvm_dbuf_uv_up_w[a]            = CORE_PIPE_RENAME ? v31_r1_uv_up_q[a] : cvm_iq_out_uv_up_w[a];
          cvm_iq_out_fp80_meta_w[a]      = v31_iq_fp80_meta_mem_q[ridx_v];
          cvm_dbuf_fp80_meta_w[a]        = CORE_PIPE_RENAME ? v31_r1_fp80_meta_q[a] : cvm_iq_out_fp80_meta_w[a];
          v31_iq_out_is_uexit_c[a]       = v31_iq_is_uexit_mem_q[ridx_v];
          cvm_dbuf_is_uexit_w[a]         = CORE_PIPE_RENAME ? v31_r1_is_uexit_q[a] : v31_iq_out_is_uexit_c[a];
          v31_iq_out_uexit_reason_c[a]   = v31_iq_uexit_reason_mem_q[ridx_v];
          cvm_dbuf_uexit_reason_w[a]     = CORE_PIPE_RENAME ? v31_r1_uexit_reason_q[a] : v31_iq_out_uexit_reason_c[a];
          v31_iq_out_uexit_raw_c[a]      = v31_iq_uexit_raw_mem_q[ridx_v];
          cvm_dbuf_uexit_raw_w[a]        = CORE_PIPE_RENAME ? v31_r1_uexit_raw_q[a] : v31_iq_out_uexit_raw_c[a];
          v31_iq_out_is_hook_c[a]        = v31_iq_is_hook_mem_q[ridx_v];
          v31_dbuf_is_hook_c[a]          = CORE_PIPE_RENAME ? v31_r1_is_hook_q[a] : v31_iq_out_is_hook_c[a];
          v31_iq_out_tid_c[a]            = v31_iq_tid_mem_q[ridx_v];
          v31_dbuf_tid_c[a]              = CORE_PIPE_RENAME ? v31_r1_tid_q[a] : v31_iq_out_tid_c[a];
          v31_iq_out_from_bridge_c[a]    = v31_iq_from_bridge_mem_q[ridx_v];
          cvm_dbuf_from_bridge_w[a]      = CORE_PIPE_RENAME ? v31_r1_from_bridge_q[a] : v31_iq_out_from_bridge_c[a];
        end
      end

      // Pad V31_EMIT_W -> CORE_DECODE_W cleanly
      logic [CORE_DECODE_W*CORE_XLEN-1:0]     v31_inj_pc_pad_c;
      logic [CORE_DECODE_W*CORE_CTL_BITS-1:0] v31_inj_ctl_pad_c;
      logic [CORE_DECODE_W*3-1:0]             v31_inj_len_pad_c;
      logic [CORE_DECODE_W*32-1:0]            v31_inj_bits_pad_c;
      logic [CORE_DECODE_W-1:0]               v31_inj_linmem_pad_c;
      logic [CORE_DECODE_W-1:0]               v31_inj_ztso_pad_c;
      logic [CORE_DECODE_W-1:0]               v31_inj_call_nat_pad_c;
      logic [CORE_DECODE_W*4-1:0]             v31_inj_reg_ext_pad_c;
      logic [CORE_DECODE_W*2-1:0]             v31_inj_uv_up_pad_c;
      logic [CORE_DECODE_W*8-1:0]             v31_inj_fp80_pad_c;
      logic [CORE_DECODE_W-1:0]               v31_inj_is_uexit_pad_c;
      logic [CORE_GRP_CNT_W-1:0]              v31_clamped_cnt_c;

      always_comb begin : comb_v31_pad
        v31_inj_pc_pad_c       = {(CORE_DECODE_W*CORE_XLEN){1'b0}};
        v31_inj_ctl_pad_c      = {(CORE_DECODE_W*CORE_CTL_BITS){1'b0}};
        v31_inj_len_pad_c      = {(CORE_DECODE_W*3){1'b0}};
        v31_inj_bits_pad_c     = {(CORE_DECODE_W*32){1'b0}};
        v31_inj_linmem_pad_c   = {CORE_DECODE_W{1'b0}};
        v31_inj_ztso_pad_c     = {CORE_DECODE_W{1'b0}};
        v31_inj_call_nat_pad_c = {CORE_DECODE_W{1'b0}};
        v31_inj_reg_ext_pad_c  = {(CORE_DECODE_W*4){1'b0}};
        v31_inj_uv_up_pad_c    = {(CORE_DECODE_W*2){1'b0}};
        v31_inj_fp80_pad_c     = {(CORE_DECODE_W*8){1'b0}};
        v31_inj_is_uexit_pad_c = {CORE_DECODE_W{1'b0}};
        for (int unsigned k = 0; k < V31_EMIT_W; k++) begin
          logic [31:0] bits_k_v;
          mosaic_pkg::decode_ctl_t hk_ill_ctl_v;
          hk_ill_ctl_v         = '0;
          hk_ill_ctl_v.valid   = 1'b0;
          hk_ill_ctl_v.illegal = 1'b1;
          bits_k_v             = v31_br_inj_bits_w[k*32 +: 32];
          if (bits_k_v[31:16] == 16'h4348) begin
            bits_k_v[4] = v31_br_mfirst_pack_c[k];
            bits_k_v[5] = v31_br_mlast_pack_c[k];
            bits_k_v[8] = v31_br_mfirst_pack_c[k];
            bits_k_v[9] = v31_br_mlast_pack_c[k];
          end
          v31_inj_pc_pad_c[k*CORE_XLEN +: CORE_XLEN]         = v31_br_inj_pc_w[k*CORE_XLEN +: CORE_XLEN];
          v31_inj_ctl_pad_c[k*CORE_CTL_BITS +: CORE_CTL_BITS]= (v31_hk_trap_c && (k == 0))
                                                               ? CORE_CTL_BITS'(hk_ill_ctl_v)
                                                               : v31_br_inj_ctl_w[k*CORE_CTL_BITS +: CORE_CTL_BITS];
          v31_inj_len_pad_c[k*3 +: 3]                        = v31_br_inj_len_w[k*3 +: 3];
          v31_inj_bits_pad_c[k*32 +: 32]                     = (v31_hk_trap_c && (k == 0))
                                                               ? v31_hk_insn_q
                                                               : bits_k_v;
          v31_inj_linmem_pad_c[k]                            = v31_br_linmem_pack_c[k];
          v31_inj_ztso_pad_c[k]                              = v31_br_ztso_w[k];
          v31_inj_call_nat_pad_c[k]                          = v31_br_is_call_native_w[k];
          v31_inj_reg_ext_pad_c[k*4 +: 4]                    = v31_br_reg_ext_w[k*4 +: 4];
          v31_inj_uv_up_pad_c[k*2 +: 2]                      = v31_br_uv_up_w[k*2 +: 2];
          v31_inj_fp80_pad_c[k*8 +: 8]                       = v31_br_fp80_meta_w[k*8 +: 8];
          v31_inj_is_uexit_pad_c[k]                          = v31_br_is_uexit_w[k];
        end
      end

      assign v31_clamped_cnt_c = (CORE_GRP_CNT_W'(v31_br_inj_count_w) > CORE_GRP_CNT_W'(CORE_DECODE_W))
                               ? CORE_GRP_CNT_W'(CORE_DECODE_W)
                               : CORE_GRP_CNT_W'(v31_br_inj_count_w);

      // Co-issue lane outputs for Pure-Native SMT 4+4 same-cycle Track A + Track B packing
      assign v31_smt_coissue_valid_c = v31_smt_co_inj_c && v31_br_inj_valid_w &&
                                       ((fus_iq_push_count + v31_clamped_cnt_c) <= CORE_GRP_CNT_W'(CORE_DECODE_W));
      assign v31_smt_coissue_cnt_c   = v31_smt_coissue_valid_c ? v31_clamped_cnt_c : {CORE_GRP_CNT_W{1'b0}};
      for (genvar sj = 0; sj < CORE_DECODE_W; sj++) begin : g_v31_smt_co_pack
        assign v31_smt_coissue_pc_c[sj]   = v31_inj_pc_pad_c[sj*CORE_XLEN +: CORE_XLEN];
        assign v31_smt_coissue_ctl_c[sj]  = mosaic_pkg::decode_ctl_t'(v31_inj_ctl_pad_c[sj*CORE_CTL_BITS +: CORE_CTL_BITS]);
        assign v31_smt_coissue_len_c[sj]  = v31_inj_len_pad_c[sj*3 +: 3];
        assign v31_smt_coissue_bits_c[sj] = v31_inj_bits_pad_c[sj*32 +: 32];
      end

      // Primary injection bus (chimera_inj_en_i OR cvm_active_c OR Slot-0 Hook OR SMT solo/trap)
      logic                    v31_inj_sel_c;
      mosaic_pkg::decode_ctl_t v31_smt_ill_ctl_c;
      always_comb begin : comb_v31_smt_ill_ctl
        v31_smt_ill_ctl_c         = '0;
        v31_smt_ill_ctl_c.valid   = 1'b0;
        v31_smt_ill_ctl_c.illegal = 1'b1;
      end
      assign v31_inj_sel_c           = cvm_active_c || v31_hk_inj_valid_c ||
                                       v31_smt_solo_inj_c || v31_smt_trap_inj_c;
      assign eff_chimera_inj_en_c    = chimera_inj_en_i || v31_inj_sel_c;
      assign eff_chimera_inj_valid_c = chimera_inj_en_i ? chimera_inj_valid_i
                                     : ((v31_send_fault_c || v31_smt_trap_inj_c) ? 1'b1
                                        : (v31_inj_sel_c && v31_br_inj_valid_w));
      assign eff_chimera_inj_count_c = chimera_inj_en_i ? chimera_inj_count_i
                                     : ((v31_send_fault_c || v31_smt_trap_inj_c) ? CORE_GRP_CNT_W'(1)
                                        : v31_clamped_cnt_c);
      assign eff_chimera_inj_pc_c    = chimera_inj_en_i ? chimera_inj_pc_i
                                     : (v31_send_fault_c ? {{((CORE_DECODE_W-1)*CORE_XLEN){1'b0}}, v31_ft_fault_pc_q}
                                        : (v31_smt_trap_inj_c ? {{((CORE_DECODE_W-1)*CORE_XLEN){1'b0}}, v31_smt_trap_pc_q}
                                           : v31_inj_pc_pad_c));
      assign eff_chimera_inj_ctl_c   = chimera_inj_en_i ? chimera_inj_ctl_i
                                     : (v31_send_fault_c ? {{((CORE_DECODE_W-1)*CORE_CTL_BITS){1'b0}}, v31_fault_ctl_c}
                                        : (v31_smt_trap_inj_c ? {{((CORE_DECODE_W-1)*CORE_CTL_BITS){1'b0}}, v31_smt_ill_ctl_c}
                                           : v31_inj_ctl_pad_c));
      assign eff_chimera_inj_len_c   = chimera_inj_en_i ? chimera_inj_len_i
                                     : ((v31_send_fault_c || v31_smt_trap_inj_c) ? {{((CORE_DECODE_W-1)*3){1'b0}}, 3'd4}
                                        : v31_inj_len_pad_c);
      assign eff_chimera_inj_bits_c  = chimera_inj_en_i ? chimera_inj_bits_i
                                     : ((v31_send_fault_c || v31_smt_trap_inj_c) ? {(CORE_DECODE_W*32){1'b0}}
                                        : v31_inj_bits_pad_c);

      // Hook PC update on completion (millicode jump OR Pack v3 translation)
      assign v31_s0_hk_pc_set_c  = v31_hk_out_fire_c &&
                                   (v31_hk_milli_c || (!v31_fe_out_trap_w[0] && (|(v31_fe_out_valid_w & v31_fe_out_mlast_w))));
      assign v31_s0_hk_next_pc_c = v31_hk_milli_c ? csr_mhook_target_pc
                                                  : (v31_hk_pc_q + {60'd0, v31_hk_len_q});

      // Predicted-taken wiring for hook millicode & UOC unconditional jump
      always_comb begin : comb_v31_inj_pred
        cvm_inj_pred_taken_w  = {CORE_DECODE_W{1'b0}};
        cvm_inj_pred_target_w = {(CORE_DECODE_W*CORE_XLEN){1'b0}};
        if (v31_hk_milli_c) begin
          cvm_inj_pred_taken_w[0]           = 1'b1;
          cvm_inj_pred_target_w[0 +: 64]    = csr_mhook_target_pc;
        end else if (v31_uoc_use_hit_c && !v31_uoc_any_oob_w && (v31_uoc_tail_kind_w == 3'd2)) begin
          for (int unsigned k = 0; k < CORE_DECODE_W; k++) begin
            if ((k + 1) == int'(v31_clamped_cnt_c)) begin
              cvm_inj_pred_taken_w[k]                = 1'b1;
              cvm_inj_pred_target_w[k*CORE_XLEN +: 64] = v31_uoc_br_tgt_w;
            end
          end
        end
      end

      // ----------------------------------- 11. Sequential State Machines
      always_ff @(posedge clk) begin : ff_v31_core_ctrl
        if (rst) begin
          v31_active_prev_q      <= 1'b0;
          v31_pack_hash_q        <= 32'h5633_3101;
          v32_patch_epoch_q      <= 8'd0;
          v31_srat_entry_top_q   <= 3'd0;
          v31_beat_ctr_q         <= 32'd0;
          v31_uoc_hit_ctr_q      <= 16'd0;
          v31_hook_hit_ctr_q     <= 16'd0;
          v31_d3_fused_ctr_q     <= 16'd0;
          v31_d3_elided_ctr_q    <= 16'd0;
          v31_smt_t1_issue_ctr_q <= 16'd0;
          v31_smt_coissue_ctr_q  <= 16'd0;
          v31_s0_d3_counted_q    <= 1'b0;
          v31_fmt_pend_q         <= 1'b0;
          v31_fmt_fire_q         <= 1'b0;
          v31_fmt_idx_q          <= 4'd0;
          v31_fmt_data_q         <= 41'd0;
          for (int r = 0; r < 8; r++) begin
            v31_srat_rule_q[r] <= 32'd0;
          end
          v31_hk_st_q            <= V31_HK_IDLE;
          v31_hk_pc_q            <= 64'd0;
          v31_hk_insn_q          <= 32'd0;
          v31_hk_len_q           <= 4'd4;
          v31_hk_priv_q          <= 2'd0;
          v31_ft_st_q            <= V31_FT_IDLE;
          v31_ft_for_nxt_q       <= 1'b0;
          v31_ft_ic_stale_q      <= 1'b0;
          v31_ft_va_q            <= 64'd0;
          v31_ft_pa_q            <= 64'd0;
          v31_ft_pbmt_q          <= 2'd0;
          v31_ft_fault_v_q       <= 1'b0;
          v31_ft_fault_sent_q    <= 1'b0;
          v31_ft_fault_cause_q   <= 5'd12;
          v31_ft_fault_pc_q      <= 64'd0;
          v31_ft_fault_tval_q    <= 64'd0;
          v31_ft_fault_htval_q   <= 64'd0;
          v31_ft_fault_htinst_q  <= 64'd0;
          v31_auth_v_q           <= 1'b0;
          v31_auth_vpn_q         <= 52'd0;
          v31_auth_ppn_q         <= 52'd0;
          v31_auth_pbmt_q        <= 2'd0;
          v31_auth_pmp_uni_q     <= 1'b0;
          v31_tb_pc_q            <= RESET_PC;
          v31_cur_v_q            <= 1'b0;
          v31_cur_va_q           <= 58'd0;
          v31_cur_lidx_q         <= 10'd0;
          v31_cur_data_q         <= 512'd0;
          v31_cur_off_q          <= 6'd0;
          v31_cur_bndry_req_q    <= 1'b0;
          v31_cur_bndry_wait_q   <= 1'b0;
          v31_cur_bndry_v_q      <= 1'b0;
          v31_cur_bndry_bits_q   <= 64'd0;
          v31_tb_wait_d0_q       <= 1'b0;
          v31_nxt_v_q            <= 1'b0;
          v31_nxt_va_q           <= 58'd0;
          v31_nxt_lidx_q         <= 10'd0;
          v31_nxt_data_q         <= 512'd0;
          v31_strad_v_q          <= 1'b0;
          v31_strad_bytes_q      <= 120'd0;
          v31_strad_len_q        <= 4'd0;
          v31_strad_need_q       <= 4'd0;
          v31_strad_pc_q         <= 64'd0;
          v31_uoc_probe_need_q   <= 1'b1;
          v31_uoc_s2_v_q         <= 1'b0;
          v31_uoc_stream_q       <= 1'b0;
          v31_defer_trap_q       <= 1'b0;
          v31_defer_trap_pc_q    <= 64'd0;
          v31_smt_run_q          <= 1'b0;
          v31_smt_pc_q           <= 64'd0;
          v31_smt_rem_q          <= 16'd0;
          v31_smt_emit_rem_q     <= 16'd0;
          v31_smt_arch_pc_q      <= 64'd0;
          v31_smt_arch_rem_q     <= 16'd0;
          v31_ta_arch_pc_q       <= RESET_PC;
          v31_ta_disp_pc_q       <= RESET_PC;
          v31_tb_disp_pc_q       <= 64'd0;
          v31_tb_disp_rem_q      <= 16'd0;
          for (int unsigned ck = 0; ck < CORE_BR_CKPT_N; ck++) begin
            v31_ckpt_ta_pc_q[ck]  <= RESET_PC;
            v31_ckpt_tb_pc_q[ck]  <= 64'd0;
            v31_ckpt_tb_rem_q[ck] <= 16'd0;
          end
          v31_smt_ft_st_q        <= V31_FT_IDLE;
          v31_smt_ic_stale_q     <= 1'b0;
          v31_smt_ft_pa_q        <= 64'd0;
          v31_smt_ft_pbmt_q      <= 2'd0;
          v31_smt_pmp_uni_q      <= 1'b0;
          v31_smt_auth_one_q     <= 1'b0;
          v31_smt_auth_pc_q      <= 64'd0;
          v31_smt_trap_pend_q    <= 1'b0;
          v31_smt_trap_pc_q      <= 64'd0;
          v31_smt_ft_trap_pend_q <= 1'b0;
          v31_smt_ft_trap_pc_q   <= 64'd0;
          v31_smt_pipe_drain_q   <= 4'd0;
          v31_smt_fault_q        <= 1'b0;
          v31_smt_start_priv_q   <= mosaic_csr_pkg::MOSAIC_PRIV_M;
          v31_smt_start_v_q      <= 1'b0;
          v31_smt_line_v_q       <= 1'b0;
          v31_smt_line_va_q      <= 58'd0;
          v31_smt_line_data_q    <= 512'd0;
          v31_smt_off_q          <= 6'd0;
          v31_smt_wait_d0_q      <= 1'b0;
        end else begin
          v31_active_prev_q   <= cvm_active_c;

          // Pack hash, v3.2 patch epoch & SW-loaded Stack-RAT rule table + drain-safe FMT_CFG_WE
          if (csr_v31_cmd_valid && (csr_v31_cmd_data[3:0] >= 4'd1) && (csr_v31_cmd_data[3:0] <= 4'd9)) begin
            v31_pack_hash_q <= {v31_pack_hash_q[30:0], v31_pack_hash_q[31]} ^
                               csr_v31_cmd_data[31:0] ^ csr_v31_data0[31:0] ^ csr_v31_data0[63:32];
          end
          if (v31_tbl_mutated_c || v31_slot_switch_c || v31_cmd_bp_flush_c || csr_mhook_we_pulse) begin
            v32_patch_epoch_q <= v32_patch_epoch_q + 8'd1;
          end
          if (!cvm_active_c || rob_flush_pulse || v31_tb_redir_c) begin
            v31_srat_entry_top_q <= 3'd0;
          end else if (v31_tb_req_valid_c) begin
            v31_srat_entry_top_q <= v31_ms_srat_top_w;
          end
          if (v31_cmd_srat_rule_we_c) begin
            v31_srat_rule_q[csr_v31_cmd_data[6:4]] <= csr_v31_data0[31:0];
          end
          v31_fmt_fire_q <= 1'b0;
          if (v31_cmd_fmt_req_c) begin
            v31_fmt_pend_q <= 1'b1;
            v31_fmt_idx_q  <= csr_v31_cmd_data[7:4];
            v31_fmt_data_q <= csr_v31_data0[40:0];
          end else if (v31_fmt_pend_q && !v31_pipe_busy_w && !v31_fmt_fire_q) begin
            v31_fmt_pend_q <= 1'b0;
            v31_fmt_fire_q <= 1'b1;
          end

          // Telemetry counters (D3 fusion, UOC hits, Hook hits, SMT co-issue)
          v31_s0_d3_counted_q <= !cvm_active_c && (v31_hk_st_q == V31_HK_IDLE) &&
                                 fe_pkt_push_fire_c && !v31_hk_any_hit_c;
          if ((cvm_active_c && (|v31_fe_out_valid_w) && v31_fe_out_ready_c) ||
              (!cvm_active_c && v31_s0_d3_counted_q && (|v31_fe_out_valid_w))) begin
            v31_d3_fused_ctr_q  <= v31_d3_fused_ctr_q  + {14'd0, v31_fe_out_fused_cnt_w};
            v31_d3_elided_ctr_q <= v31_d3_elided_ctr_q + {14'd0, v31_fe_out_elided_cnt_w};
          end
          if (v31_uoc_use_hit_c && !v31_uoc_any_oob_w && v31_iq_ready_c) begin
            v31_uoc_hit_ctr_q <= v31_uoc_hit_ctr_q + 16'd1;
          end
          if (v31_smt_guest_fire_c && v31_br_inj_valid_w) begin
            v31_smt_t1_issue_ctr_q <= v31_smt_t1_issue_ctr_q + {13'd0, v31_clamped_cnt_c};
            if (v31_smt_coissue_valid_c) begin
              v31_smt_coissue_ctr_q <= v31_smt_coissue_ctr_q + 16'd1;
            end
          end

          // P2-1: Increment v31_hook_hit_ctr_q STRICTLY on non-speculative retirement or precise trap!
          begin
            logic [15:0] hk_ret_inc_v;
            hk_ret_inc_v = 16'd0;
            for (int unsigned rl = 0; rl < CORE_RET_N; rl++) begin
              if (rob_retire_ack[rl] && v31_rob_is_hook_q[rob_head_index[rl]]) begin
                hk_ret_inc_v = hk_ret_inc_v + 16'd1;
              end
            end
            if (trap_decision && !trap_is_irq && rob_head_valid[0] &&
                v31_rob_is_hook_q[rob_head_index[0]]) begin
              hk_ret_inc_v = hk_ret_inc_v + 16'd1;
            end
            if (hk_ret_inc_v != 16'd0) begin
              v31_hook_hit_ctr_q <= v31_hook_hit_ctr_q + hk_ret_inc_v;
            end
          end

          // Slot-0 Hook CAM Sequencer FSM
          if (fe_any_redir_c || rob_flush_pulse || dbuf_purge || cvm_active_c) begin
            v31_hk_st_q <= V31_HK_IDLE;
          end else begin
            unique case (v31_hk_st_q)
              V31_HK_IDLE: begin
                if (v31_hk_l0_hit_c) begin
                  v31_hk_st_q   <= V31_HK_INJECT;
                  v31_hk_pc_q   <= fe_pkt_pc_c[0];
                  v31_hk_insn_q <= fe_pkt_bits_c[0];
                  v31_hk_len_q  <= {1'b0, fe_pkt_len_c[0]};
                  v31_hk_priv_q <= csr_priv;
                end
              end
              V31_HK_INJECT: begin
                if (v31_s0_hook_redir_w) begin
                  v31_hk_st_q <= V31_HK_WAIT_OUT;
                end
              end
              V31_HK_WAIT_OUT: begin
                if (v31_hk_out_fire_c) begin
                  if (v31_hk_trap_c) begin
                    v31_hk_st_q <= V31_HK_TRAP_WAIT;
                  end else if (v31_hk_milli_c || (|(v31_fe_out_valid_w & v31_fe_out_mlast_w))) begin
                    v31_hk_st_q <= V31_HK_IDLE;
                  end
                end
              end
              V31_HK_TRAP_WAIT: begin
                // Stay quiescent until trap redirect flushes core
              end
              default: v31_hk_st_q <= V31_HK_IDLE;
            endcase
          end

          // Page auth cache invalidation on TLB / PMP / FENCE.I / exit
          if (!cvm_active_c || v31_tlb_or_all_inv_c || v31_exit_pulse_c || v31_enter_pulse_c) begin
            v31_auth_v_q <= 1'b0;
          end

          // Track-B Guest Execution Engine (2-line prefetch + II=1 D0 + Shared L1-UOC)
          if (!cvm_active_c || rob_flush_pulse || v31_tb_redir_c) begin
            v31_cur_v_q          <= 1'b0;
            v31_nxt_v_q          <= 1'b0;
            v31_cur_bndry_req_q  <= 1'b0;
            v31_cur_bndry_wait_q <= 1'b0;
            v31_cur_bndry_v_q    <= 1'b0;
            v31_tb_wait_d0_q     <= 1'b0;
            v31_strad_v_q        <= 1'b0;
            v31_uoc_s2_v_q       <= 1'b0;
            v31_uoc_stream_q     <= 1'b0;
            v31_uoc_probe_need_q <= 1'b1;
            v31_defer_trap_q     <= 1'b0;
            v31_ft_fault_v_q      <= 1'b0;
            v31_ft_fault_sent_q   <= 1'b0;
            v31_ft_fault_htval_q  <= 64'd0;
            v31_ft_fault_htinst_q <= 64'd0;
            if (cvm_active_c && v31_tb_redir_c) begin
              v31_tb_pc_q <= v31_tb_redir_pc_c;
            end else if (!cvm_active_c && fetch_redir_valid) begin
              v31_tb_pc_q <= redirect_pc;
            end
            // Never abandon an in-flight u_icache_path response; mark stale & drain cleanly!
            if (v31_ft_st_q == V31_FT_IC_RSP) begin
              if (ic_cpu_rsp_valid) begin
                v31_ft_st_q       <= V31_FT_IDLE;
                v31_ft_ic_stale_q <= 1'b0;
              end else begin
                v31_ft_ic_stale_q <= 1'b1;
              end
            end else begin
              v31_ft_st_q       <= V31_FT_IDLE;
              v31_ft_ic_stale_q <= 1'b0;
            end
          end else begin
            // Fault sent latch
            if (v31_send_fault_c && v31_iq_ready_c) begin
              v31_ft_fault_sent_q <= 1'b1;
            end

            // Deferred mid-bundle trap tracking
            if (v31_defer_trap_q) begin
              if (v31_iq_ready_c) v31_defer_trap_q <= 1'b0;
            end else if (v31_cold_out_v_c && v31_fe_out_ready_c &&
                         v31_cold_any_trap_c && !v31_cold_l0_trap_c) begin
              v31_defer_trap_q    <= 1'b1;
              v31_defer_trap_pc_q <= v31_src_pc_c[v31_cold_trap_idx_c];
            end

            // Shared L1-UOC Stage-1 -> Stage-2 pipeline tracking
            if (!v31_uoc_lk_hold_c) begin
              v31_uoc_s2_v_q <= v31_uoc_lk_valid_c;
              if (v31_uoc_lk_valid_c) begin
                v31_uoc_probe_need_q <= 1'b0;
              end
            end
            if (v31_uoc_use_hit_c && v31_iq_ready_c) begin
              if (!v31_uoc_any_oob_w) begin
                v31_tb_pc_q      <= v31_uoc_next_pc_c;
                v31_uoc_stream_q <= v31_uoc_chain_c;
                if (!v31_uoc_chain_c && (v31_uoc_tail_kind_w != 3'd1) && (v31_uoc_tail_kind_w != 3'd5)) begin
                  v31_uoc_probe_need_q <= 1'b1;
                end
              end else begin
                v31_uoc_stream_q <= 1'b0;
              end
            end else if (v31_uoc_s2_v_q && !v31_uoc_lk_hit_w) begin
              v31_uoc_stream_q <= 1'b0;
            end

            // Boundary read handshake for cur_buf in VAR_LUT mode
            if (v31_tb_bndry_rd_en_c && v31_tb_bndry_rd_ready_w) begin
              v31_cur_bndry_req_q  <= 1'b1;
              v31_cur_bndry_wait_q <= 1'b1;
            end else if (v31_cur_bndry_wait_q) begin
              v31_cur_bndry_wait_q <= 1'b0;
              v31_cur_bndry_v_q    <= v31_tb_bndry_rd_valid_w;
              v31_cur_bndry_bits_q <= v31_tb_bndry_rd_bits_w;
            end else if (v31_tb_d0_done_pulse_c && v31_tb_d0_repair_valid_w) begin
              v31_cur_bndry_v_q    <= 1'b1;
              v31_cur_bndry_bits_q <= v31_tb_d0_repair_bits_w;
            end

            // Track-B 64B Line Fetcher FSM (ITLB -> PMP -> L1I)
            unique case (v31_ft_st_q)
              V31_FT_IDLE: begin
                if (v31_cur_want_c || (v31_uoc_en_c && v31_uoc_probe_need_q && !v31_cur_auth_hit_c && !v31_ft_fault_v_q)) begin
                  v31_ft_for_nxt_q <= 1'b0;
                  v31_ft_va_q      <= {v31_tb_pc_q[63:6], 6'd0};
                  if (v31_cur_auth_hit_c) begin
                    v31_ft_pa_q   <= {v31_auth_ppn_q, v31_tb_pc_q[11:6], 6'd0};
                    v31_ft_pbmt_q <= v31_auth_pbmt_q;
                    v31_ft_st_q   <= V31_FT_IC_REQ;
                  end else if (fetch_xlate_active_c) begin
                    v31_ft_st_q <= V31_FT_ITLB_REQ;
                  end else begin
                    v31_ft_pa_q   <= {v31_tb_pc_q[63:6], 6'd0};
                    v31_ft_pbmt_q <= 2'd0;
                    v31_ft_st_q   <= V31_FT_PMP_CHK;
                  end
                end else if (v31_nxt_want_c) begin
                  v31_ft_for_nxt_q <= 1'b1;
                  v31_ft_va_q      <= {v31_cur_va_q + 58'd1, 6'd0};
                  v31_ft_pa_q      <= {v31_auth_ppn_q, v31_cur_va_q[5:0] + 6'd1, 6'd0};
                  v31_ft_pbmt_q    <= v31_auth_pbmt_q;
                  v31_ft_st_q      <= V31_FT_IC_REQ;
                end
              end
              V31_FT_ITLB_REQ: begin
                if (itlb_xl_req_ready) begin
                  v31_ft_st_q <= V31_FT_ITLB_WAIT;
                end
              end
              V31_FT_ITLB_WAIT: begin
                if (itlb_xl_rsp_valid && itlb_xl_rsp_ready) begin
                  if (itlb_xl_fault) begin
                    v31_ft_fault_v_q      <= 1'b1;
                    v31_ft_fault_cause_q  <= {1'b0, itlb_xl_cause} + (itlb_xl_guest ? 5'd8 : 5'd0);
                    v31_ft_fault_pc_q     <= v31_strad_v_q ? v31_strad_pc_q : v31_tb_pc_q;
                    v31_ft_fault_tval_q   <= HIER_MMU_V31_EN
                                           ? {itlb_unused_tval[63:6], v31_tb_pc_q[5:0]}
                                           : v31_tb_pc_q;
                    v31_ft_fault_htval_q  <= itlb_xl_guest ? itlb_xl_htval  : 64'd0;
                    v31_ft_fault_htinst_q <= itlb_xl_guest ? itlb_xl_htinst : 64'd0;
                    v31_ft_st_q           <= V31_FT_IDLE;
                  end else begin
                    v31_ft_pa_q   <= {itlb_xl_pa[63:6], 6'd0};
                    v31_ft_pbmt_q <= itlb_xl_pbmt;
                    v31_ft_st_q   <= V31_FT_PMP_CHK;
                  end
                end
              end
              V31_FT_PMP_CHK: begin
                if (v31_pmp_deny_c) begin
                  v31_ft_fault_v_q      <= 1'b1;
                  v31_ft_fault_cause_q  <= mosaic_pkg::EXC_INSN_ACCESS[4:0];
                  v31_ft_fault_pc_q     <= v31_strad_v_q ? v31_strad_pc_q : v31_tb_pc_q;
                  v31_ft_fault_tval_q   <= v31_tb_pc_q;
                  v31_ft_fault_htval_q  <= 64'd0;
                  v31_ft_fault_htinst_q <= 64'd0;
                  v31_ft_st_q           <= V31_FT_IDLE;
                end else if (v31_pmp_pass_c) begin
                  logic v31_pmp_uni_v;
                  v31_pmp_uni_v      = !CORE_HAS_PMP || !pmp_table_active_c ||
                                       (!pmp_smepmp_active_c && pmp_shared_base_uni_w);
                  v31_auth_v_q       <= 1'b1;
                  v31_auth_vpn_q     <= v31_ft_va_q[63:12];
                  v31_auth_ppn_q     <= v31_ft_pa_q[63:12];
                  v31_auth_pbmt_q    <= v31_ft_pbmt_q;
                  v31_auth_pmp_uni_q <= v31_pmp_uni_v;
                  // If UOC probe is pending on a page-uniform PMP region, bounce to IDLE so
                  // UOC lookup fires first; on non-uniform PMP regions skip UOC and fetch L1I.
                  if (v31_uoc_en_c && v31_uoc_probe_need_q && !v31_ft_for_nxt_q && v31_pmp_uni_v) begin
                    v31_ft_st_q <= V31_FT_IDLE;
                  end else begin
                    if (!v31_ft_for_nxt_q && !v31_pmp_uni_v) begin
                      v31_uoc_probe_need_q <= 1'b0;
                    end
                    v31_ft_st_q <= V31_FT_IC_REQ;
                  end
                end
              end
              V31_FT_IC_REQ: begin
                if (cvm_ic_req_valid_c && ic_cpu_req_ready) begin
                  v31_ft_st_q       <= V31_FT_IC_RSP;
                  v31_ft_ic_stale_q <= 1'b0;
                end
              end
              V31_FT_IC_RSP: begin
                if (ic_cpu_rsp_valid) begin
                  v31_ft_st_q       <= V31_FT_IDLE;
                  v31_ft_ic_stale_q <= 1'b0;
                  if (!v31_ft_ic_stale_q) begin
                    v31_beat_ctr_q <= v31_beat_ctr_q + 32'd1;
                    if (ic_cpu_rsp.fault) begin
                      if (!v31_ft_for_nxt_q) begin
                        v31_ft_fault_v_q      <= 1'b1;
                        v31_ft_fault_cause_q  <= mosaic_pkg::EXC_INSN_ACCESS[4:0];
                        v31_ft_fault_pc_q     <= v31_strad_v_q ? v31_strad_pc_q : v31_tb_pc_q;
                        v31_ft_fault_tval_q   <= v31_tb_pc_q;
                        v31_ft_fault_htval_q  <= 64'd0;
                        v31_ft_fault_htinst_q <= 64'd0;
                      end
                    end else begin
                      logic [9:0] rsp_lidx_v;
                      rsp_lidx_v = 10'({ic_cpu_rsp_line_way_w, v31_ft_pa_q[6 +: CORE_L1I_SET_W]});
                      if (!v31_cur_v_q && (v31_ft_va_q[63:6] == v31_tb_pc_q[63:6])) begin
                        v31_cur_v_q          <= 1'b1;
                        v31_cur_va_q         <= v31_ft_va_q[63:6];
                        v31_cur_lidx_q       <= rsp_lidx_v;
                        v31_cur_data_q       <= 512'(ic_cpu_rsp_line);
                        v31_cur_off_q        <= v31_tb_pc_q[5:0];
                        v31_cur_bndry_req_q  <= 1'b0;
                        v31_cur_bndry_wait_q <= 1'b0;
                        v31_cur_bndry_v_q    <= 1'b0;
                      end else if (v31_ft_for_nxt_q && v31_cur_v_q && !v31_nxt_v_q &&
                                   (v31_ft_va_q[63:6] == (v31_cur_va_q + 58'd1))) begin
                        v31_nxt_v_q    <= 1'b1;
                        v31_nxt_va_q   <= v31_ft_va_q[63:6];
                        v31_nxt_lidx_q <= rsp_lidx_v;
                        v31_nxt_data_q <= 512'(ic_cpu_rsp_line);
                      end
                    end
                  end
                end
              end
              default: v31_ft_st_q <= V31_FT_IDLE;
            endcase

            // Promote any buffered prefetched next line into cur_buf immediately if cur_buf emptied
            if (!v31_cur_v_q && v31_nxt_v_q && (v31_nxt_va_q == v31_tb_pc_q[63:6])) begin
              v31_cur_v_q          <= 1'b1;
              v31_cur_va_q         <= v31_nxt_va_q;
              v31_cur_lidx_q       <= v31_nxt_lidx_q;
              v31_cur_data_q       <= v31_nxt_data_q;
              v31_cur_off_q        <= v31_tb_pc_q[5:0];
              v31_cur_bndry_req_q  <= 1'b0;
              v31_cur_bndry_wait_q <= 1'b0;
              v31_cur_bndry_v_q    <= 1'b0;
              v31_nxt_v_q          <= 1'b0;
            end

            // D0 II=1 Stream Advancement & 64B Line / Straddle Handoff
            if (v31_tb_cur_can_slice_c) begin
              v31_strad_v_q <= 1'b0;
              if (v31_tb_fast_adv_c) begin
                if (v31_tb_fast_line_end_c) begin
                  if (v31_nxt_v_q && (v31_nxt_va_q == (v31_cur_va_q + 58'd1))) begin
                    v31_cur_v_q          <= 1'b1;
                    v31_cur_va_q         <= v31_nxt_va_q;
                    v31_cur_lidx_q       <= v31_nxt_lidx_q;
                    v31_cur_data_q       <= v31_nxt_data_q;
                    v31_cur_off_q        <= 6'd0;
                    v31_cur_bndry_req_q  <= 1'b0;
                    v31_cur_bndry_wait_q <= 1'b0;
                    v31_cur_bndry_v_q    <= 1'b0;
                    v31_nxt_v_q          <= 1'b0;
                    v31_tb_pc_q          <= {v31_nxt_va_q, 6'd0};
                  end else begin
                    v31_cur_v_q <= 1'b0;
                    v31_tb_pc_q <= {v31_cur_va_q + 58'd1, 6'd0};
                  end
                end else begin
                  v31_cur_off_q <= v31_tb_fast_next_off_c;
                  v31_tb_pc_q   <= {v31_cur_va_q, v31_tb_fast_next_off_c};
                end
              end else begin
                v31_tb_wait_d0_q <= 1'b1;
              end
            end else if (v31_tb_wait_d0_q && v31_tb_d0_done_pulse_c) begin
              v31_tb_wait_d0_q <= 1'b0;
              if (v31_tb_d0_line_done_w) begin
                if (v31_tb_d0_strad_valid_w) begin
                  v31_strad_v_q     <= 1'b1;
                  v31_strad_bytes_q <= v31_tb_d0_strad_bytes_w;
                  v31_strad_len_q   <= v31_tb_d0_strad_len_w;
                  v31_strad_need_q  <= v31_tb_d0_strad_need_w;
                  v31_strad_pc_q    <= {v31_cur_va_q, 6'd0} +
                                       {57'd0, (7'd64 - {3'd0, v31_tb_d0_strad_len_w})};
                end else begin
                  v31_strad_v_q <= 1'b0;
                end
                if (v31_nxt_v_q && (v31_nxt_va_q == (v31_cur_va_q + 58'd1))) begin
                  v31_cur_v_q          <= 1'b1;
                  v31_cur_va_q         <= v31_nxt_va_q;
                  v31_cur_lidx_q       <= v31_nxt_lidx_q;
                  v31_cur_data_q       <= v31_nxt_data_q;
                  v31_cur_off_q        <= 6'd0;
                  v31_cur_bndry_req_q  <= 1'b0;
                  v31_cur_bndry_wait_q <= 1'b0;
                  v31_cur_bndry_v_q    <= 1'b0;
                  v31_nxt_v_q          <= 1'b0;
                  v31_tb_pc_q          <= {v31_nxt_va_q, 6'd0};
                end else begin
                  v31_cur_v_q <= 1'b0;
                  v31_tb_pc_q <= {v31_cur_va_q + 58'd1, 6'd0};
                end
              end else begin
                v31_cur_off_q <= v31_tb_d0_next_off_w[5:0];
                v31_tb_pc_q   <= {v31_cur_va_q, v31_tb_d0_next_off_w[5:0]};
              end
            end
          end

          // Architectural committed cursors & dispatch/checkpoint cursors (P0-8 SMT Thread Isolation)
          v31_ta_arch_pc_q   <= fetch_redir_valid ? fe_ta_redir_pc_c : v31_ta_arch_pc_nxt_c;
          v31_smt_arch_pc_q  <= v31_smt_arch_pc_nxt_c;
          v31_smt_arch_rem_q <= v31_smt_arch_rem_nxt_c;
          if (v31_cmd_smt_ctrl_c) begin
            if (rob_flush_pulse && fetch_redir_valid) begin
              v31_ta_disp_pc_q <= fe_ta_redir_pc_c;
            end
            if (csr_v31_cmd_data[6] || csr_v31_cmd_data[5]) begin
              v31_smt_arch_rem_q <= 16'd0;
              v31_tb_disp_rem_q  <= 16'd0;
            end
            if (csr_v31_cmd_data[4]) begin
              v31_smt_arch_pc_q  <= csr_v31_data0;
              v31_smt_arch_rem_q <= csr_v31_cmd_data[23:8];
              v31_tb_disp_pc_q   <= csr_v31_data0;
              v31_tb_disp_rem_q  <= csr_v31_cmd_data[23:8];
            end
          end else if (rob_flush_pulse) begin
            if (fetch_redir_valid) begin
              v31_ta_disp_pc_q <= fe_ta_redir_pc_c;
            end
            if (fetch_redir_valid && !arb_sys_redirect && v31_unckpt_redir_tb_q) begin
              v31_smt_arch_pc_q <= redirect_pc;
              v31_tb_disp_pc_q  <= redirect_pc;
            end else begin
              v31_tb_disp_pc_q  <= v31_smt_arch_pc_nxt_c;
            end
            if (v31_smt_tb_fault_contain_c || v31_smt_fault_q) begin
              v31_smt_arch_rem_q <= 16'd0;
              v31_tb_disp_rem_q  <= 16'd0;
            end else begin
              v31_tb_disp_rem_q  <= v31_smt_arch_rem_nxt_c;
            end
          end else if (br_rec_fire_c) begin
            if (v31_br_rec_is_tb_w) begin
              v31_ta_disp_pc_q  <= v31_ckpt_ta_pc_q[br_rec_id_c];
              v31_tb_disp_pc_q  <= br_rec_tgt_c;
              v31_tb_disp_rem_q <= v31_smt_fault_q ? 16'd0 : v31_ckpt_tb_rem_q[br_rec_id_c];
            end else begin
              v31_ta_disp_pc_q  <= br_rec_tgt_c;
              v31_tb_disp_pc_q  <= v31_ckpt_tb_pc_q[br_rec_id_c];
              v31_tb_disp_rem_q <= v31_smt_fault_q ? 16'd0 : v31_ckpt_tb_rem_q[br_rec_id_c];
            end
          end else begin
            logic [63:0]              d_ta_pc_v, d_tb_pc_v;
            logic [15:0]              d_tb_rem_v;
            logic [BOT_ENQ_CNT_W-1:0] d_pf_k_v;
            d_ta_pc_v  = v31_ta_disp_pc_q;
            d_tb_pc_v  = v31_tb_disp_pc_q;
            d_tb_rem_v = v31_tb_disp_rem_q;
            d_pf_k_v   = {BOT_ENQ_CNT_W{1'b0}};
            for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
              if (desc_wr_valid[a]) begin
                logic [BOT_ENQ_W-1:0] bi_v;
                logic [63:0]          seq_nxt_v;
                bi_v      = (CORE_ALLOC_N > 1) ? d_pf_k_v[BOT_ENQ_W-1:0] : {BOT_ENQ_W{1'b0}};
                seq_nxt_v = dbuf_pc[a] +
                            ((CORE_FUSION_2TO1 && dbuf_ctl[a].is_fused && !cvm_dbuf_from_bridge_w[a])
                             ? CORE_XLEN'(dbuf_ctl[a].fus_len0) : 64'd0) +
                            CORE_XLEN'(dbuf_len[a]);
                if (v31_dbuf_tid_c[a]) begin
                  d_tb_pc_v = dbuf_pc[a] + CORE_XLEN'(dbuf_len[a]);
                  if (d_tb_rem_v != 16'd0) d_tb_rem_v = d_tb_rem_v - 16'd1;
                end else begin
                  d_ta_pc_v = (bot_alloc_take_c[a] && fe_pf_rd_taken_c[bi_v])
                            ? fe_pf_rd_target_c[bi_v] : seq_nxt_v;
                end
                if (bot_alloc_take_c[a]) begin
                  d_pf_k_v = d_pf_k_v + BOT_ENQ_CNT_W'(1);
                end
                if (CORE_BR_EXEC_RECOVER && br_ckpt_take_c[a]) begin
                  logic [CORE_BR_CKPT_W-1:0] cid_v;
                  cid_v = br_ckpt_id_flat_c[a*CORE_BR_CKPT_W +: CORE_BR_CKPT_W];
                  v31_ckpt_ta_pc_q[cid_v]  <= d_ta_pc_v;
                  v31_ckpt_tb_pc_q[cid_v]  <= d_tb_pc_v;
                  v31_ckpt_tb_rem_q[cid_v] <= d_tb_rem_v;
                end
              end
            end
            v31_ta_disp_pc_q  <= d_ta_pc_v;
            v31_tb_disp_pc_q  <= d_tb_pc_v;
            v31_tb_disp_rem_q <= d_tb_rem_v;
          end

          // Pure-Native SMT 4+4 Track-B Fetcher & Auth FSM (P0-6 + P0-7 + P0-8 + R2-P0-2/4 + R3-P0-2)
          if (v31_cmd_smt_ctrl_c) begin
            if (csr_v31_cmd_data[6] || csr_v31_cmd_data[5]) begin
              v31_smt_run_q          <= 1'b0;
              v31_smt_rem_q          <= 16'd0;
              v31_smt_emit_rem_q     <= 16'd0;
              v31_smt_fault_q        <= 1'b0;
              v31_smt_line_v_q       <= 1'b0;
              v31_smt_wait_d0_q      <= 1'b0;
              v31_smt_auth_one_q     <= 1'b0;
              v31_smt_trap_pend_q    <= 1'b0;
              v31_smt_ft_trap_pend_q <= 1'b0;
              v31_smt_pipe_drain_q   <= 4'd0;
            end
            if (csr_v31_cmd_data[4]) begin
              v31_smt_run_q          <= (csr_v31_cmd_data[23:8] != 16'd0);
              v31_smt_pc_q           <= csr_v31_data0;
              v31_smt_rem_q          <= csr_v31_cmd_data[23:8];
              v31_smt_emit_rem_q     <= csr_v31_cmd_data[23:8];
              v31_smt_fault_q        <= 1'b0;
              v31_smt_start_priv_q   <= csr_priv;
              v31_smt_start_v_q      <= csr_v;
              v31_smt_line_v_q       <= 1'b0;
              v31_smt_wait_d0_q      <= 1'b0;
              v31_smt_auth_one_q     <= 1'b0;
              v31_smt_trap_pend_q    <= 1'b0;
              v31_smt_ft_trap_pend_q <= 1'b0;
              v31_smt_pipe_drain_q   <= 4'd0;
            end
          end else if (cvm_active_c) begin
            v31_smt_line_v_q       <= 1'b0;
            v31_smt_wait_d0_q      <= 1'b0;
            v31_smt_auth_one_q     <= 1'b0;
            v31_smt_trap_pend_q    <= 1'b0;
            v31_smt_ft_trap_pend_q <= 1'b0;
            v31_smt_pipe_drain_q   <= 4'd0;
          end else if (v31_smt_tb_fault_contain_c) begin
            v31_smt_fault_q        <= 1'b1;
            v31_smt_run_q          <= 1'b0;
            v31_smt_rem_q          <= 16'd0;
            v31_smt_emit_rem_q     <= 16'd0;
            v31_smt_arch_rem_q     <= 16'd0;
            v31_tb_disp_rem_q      <= 16'd0;
            v31_smt_line_v_q       <= 1'b0;
            v31_smt_wait_d0_q      <= 1'b0;
            v31_smt_auth_one_q     <= 1'b0;
            v31_smt_trap_pend_q    <= 1'b0;
            v31_smt_ft_trap_pend_q <= 1'b0;
            v31_smt_pipe_drain_q   <= 4'd0;
          end else if (rob_flush_pulse) begin
            v31_smt_line_v_q       <= 1'b0;
            v31_smt_wait_d0_q      <= 1'b0;
            v31_smt_auth_one_q     <= 1'b0;
            v31_smt_trap_pend_q    <= 1'b0;
            v31_smt_ft_trap_pend_q <= 1'b0;
            v31_smt_pipe_drain_q   <= 4'd0;
            if (v31_smt_coexec_en_c) begin
              v31_smt_pc_q       <= (fetch_redir_valid && !arb_sys_redirect && v31_unckpt_redir_tb_q)
                                  ? redirect_pc : v31_smt_arch_pc_nxt_c;
              v31_smt_rem_q      <= v31_smt_fault_q ? 16'd0 : v31_smt_arch_rem_nxt_c;
              v31_smt_emit_rem_q <= v31_smt_fault_q ? 16'd0 : v31_smt_arch_rem_nxt_c;
              v31_smt_run_q      <= (v31_smt_arch_rem_nxt_c != 16'd0) && !v31_smt_fault_q;
            end
          end else if (br_rec_fire_c && v31_smt_coexec_en_c) begin
            v31_smt_line_v_q       <= 1'b0;
            v31_smt_wait_d0_q      <= 1'b0;
            v31_smt_auth_one_q     <= 1'b0;
            v31_smt_trap_pend_q    <= 1'b0;
            v31_smt_ft_trap_pend_q <= 1'b0;
            v31_smt_pipe_drain_q   <= 4'd0;
            v31_smt_pc_q       <= v31_br_rec_is_tb_w ? br_rec_tgt_c : v31_ckpt_tb_pc_q[br_rec_id_c];
            v31_smt_rem_q      <= v31_smt_fault_q ? 16'd0 : v31_ckpt_tb_rem_q[br_rec_id_c];
            v31_smt_emit_rem_q <= v31_smt_fault_q ? 16'd0 : v31_ckpt_tb_rem_q[br_rec_id_c];
            v31_smt_run_q      <= (v31_ckpt_tb_rem_q[br_rec_id_c] != 16'd0) && !v31_smt_fault_q;
          end else if (v31_smt_coexec_en_c) begin
            if (v31_tlb_or_all_inv_c || (csr_priv != v31_smt_start_priv_q) || (csr_v != v31_smt_start_v_q)) begin
              v31_smt_line_v_q <= 1'b0;
            end
            if (v31_smt_can_slice_c || v31_smt_wait_d0_q || v31_tb_d0_busy_w || (|v31_smt_t1_out_valid_w)) begin
              v31_smt_pipe_drain_q <= 4'd14;
            end else if ((v31_smt_pipe_drain_q != 4'd0) && (v31_hk_st_q == V31_HK_IDLE)) begin
              v31_smt_pipe_drain_q <= v31_smt_pipe_drain_q - 4'd1;
            end
            if (v31_smt_trap_inj_c && v31_iq_ready_c) begin
              v31_smt_trap_pend_q <= 1'b0;
            end else if (v31_smt_ft_trap_pend_q && !v31_smt_trap_pend_q && v31_smt_tb_pipe_empty_c) begin
              v31_smt_ft_trap_pend_q <= 1'b0;
              v31_smt_trap_pend_q    <= 1'b1;
              v31_smt_trap_pc_q      <= v31_smt_ft_trap_pc_q;
            end
            if (v31_use_smt_src_c && v31_smt_t1_out_ready_c && (|v31_smt_t1_out_valid_w)) begin
              if (v31_smt_t1_any_trap_c) begin
                // Non-speculative ROB-ordered decode trap: pause fetch and inject a tid=1 illegal
                // uop into ROB so wrong-path branch shadows squash cleanly, while true architectural
                // decode traps reach ROB head and permanently latch v31_smt_fault_q via
                // v31_smt_tb_fault_contain_c (preventing resurrection on FENCE.I / br_rec_fire_c!).
                v31_smt_run_q          <= 1'b0;
                v31_smt_rem_q          <= 16'd0;
                v31_smt_emit_rem_q     <= 16'd0;
                v31_smt_line_v_q       <= 1'b0;
                v31_smt_trap_pend_q    <= 1'b1;
                v31_smt_trap_pc_q      <= v31_smt_t1_trap_pc_c;
                v31_smt_ft_trap_pend_q <= 1'b0;
              end else if (v31_smt_guest_fire_c) begin
                if (v31_smt_emit_rem_q <= {13'd0, v31_smt_t1_emit_cnt_c}) begin
                  v31_smt_emit_rem_q <= 16'd0;
                end else begin
                  v31_smt_emit_rem_q <= v31_smt_emit_rem_q - {13'd0, v31_smt_t1_emit_cnt_c};
                end
              end
            end
            if (v31_smt_can_slice_c) begin
              logic [4:0] line_rem_w_v;
              logic [2:0] slice_n_v;
              line_rem_w_v      = 5'd16 - {1'b0, v31_smt_off_q[5:2]};
              slice_n_v         = !v31_smt_pmp_uni_q ? 3'd1
                                : ((line_rem_w_v < 5'd4) ? line_rem_w_v[2:0] : 3'd4);
              v31_smt_wait_d0_q <= 1'b1;
              if (!v31_smt_pmp_uni_q) begin
                v31_smt_auth_one_q <= 1'b1;
                v31_smt_auth_pc_q  <= v31_smt_pc_q;
              end
              if (v31_smt_rem_q <= {13'd0, slice_n_v}) begin
                v31_smt_rem_q <= 16'd0;
                v31_smt_run_q <= 1'b0;
              end else begin
                v31_smt_rem_q <= v31_smt_rem_q - {13'd0, slice_n_v};
              end
            end else if (v31_smt_wait_d0_q && v31_tb_d0_done_pulse_c) begin
              v31_smt_wait_d0_q <= 1'b0;
              if (!v31_smt_pmp_uni_q) begin
                v31_smt_line_v_q <= 1'b0;
                v31_smt_pc_q     <= v31_smt_pc_q + 64'd4;
              end else if (v31_tb_d0_line_done_w) begin
                v31_smt_line_v_q <= 1'b0;
                v31_smt_pc_q     <= {v31_smt_line_va_q + 58'd1, 6'd0};
              end else begin
                v31_smt_off_q <= v31_tb_d0_next_off_w[5:0];
                v31_smt_pc_q  <= {v31_smt_line_va_q, v31_tb_d0_next_off_w[5:0]};
              end
            end else if (v31_smt_auth_one_q && v31_smt_tb_pipe_empty_c) begin
              v31_smt_auth_one_q <= 1'b0;
            end
          end

          // P0-7 + R3-P0-2: SMT Track-B ITLB + PMP + PMA Fetch Authorization FSM (0 bus fetches on deny;
          // fetch faults route in ROB order via v31_smt_ft_trap_pend_q so wrong-path branch shadows squash cleanly!)
          if (v31_smt_abort_c) begin
            if (v31_smt_ft_st_q == V31_FT_IC_RSP) begin
              if (ic_cpu_rsp_valid) begin
                v31_smt_ft_st_q    <= V31_FT_IDLE;
                v31_smt_ic_stale_q <= 1'b0;
              end else begin
                v31_smt_ic_stale_q <= 1'b1;
              end
            end else begin
              v31_smt_ft_st_q    <= V31_FT_IDLE;
              v31_smt_ic_stale_q <= 1'b0;
            end
          end else begin
            unique case (v31_smt_ft_st_q)
              V31_FT_IDLE: begin
                if (v31_smt_need_line_c) begin
                  if (fetch_xlate_active_c) begin
                    if ((fetch_xl_state_q == FX_IDLE) && !fetch_xl_go_c) begin
                      v31_smt_ft_st_q <= V31_FT_ITLB_REQ;
                    end
                  end else begin
                    v31_smt_ft_pa_q   <= {v31_smt_pc_q[63:6], 6'd0};
                    v31_smt_ft_pbmt_q <= 2'd0;
                    v31_smt_ft_st_q   <= V31_FT_PMP_CHK;
                  end
                end
              end
              V31_FT_ITLB_REQ: begin
                if (itlb_xl_req_ready) begin
                  v31_smt_ft_st_q <= V31_FT_ITLB_WAIT;
                end
              end
              V31_FT_ITLB_WAIT: begin
                if (itlb_xl_rsp_valid && itlb_xl_rsp_ready) begin
                  if (itlb_xl_fault) begin
                    v31_smt_run_q          <= 1'b0;
                    v31_smt_rem_q          <= 16'd0;
                    v31_smt_line_v_q       <= 1'b0;
                    v31_smt_ft_st_q        <= V31_FT_IDLE;
                    v31_smt_ft_trap_pend_q <= 1'b1;
                    v31_smt_ft_trap_pc_q   <= v31_smt_pc_q;
                  end else begin
                    v31_smt_ft_pa_q   <= {itlb_xl_pa[63:6], 6'd0};
                    v31_smt_ft_pbmt_q <= itlb_xl_pbmt;
                    v31_smt_ft_st_q   <= V31_FT_PMP_CHK;
                  end
                end
              end
              V31_FT_PMP_CHK: begin
                if (v31_smt_pmp_deny_c) begin
                  v31_smt_run_q          <= 1'b0;
                  v31_smt_rem_q          <= 16'd0;
                  v31_smt_line_v_q       <= 1'b0;
                  v31_smt_ft_st_q        <= V31_FT_IDLE;
                  v31_smt_ft_trap_pend_q <= 1'b1;
                  v31_smt_ft_trap_pc_q   <= v31_smt_pc_q;
                end else if (v31_smt_pmp_pass_c) begin
                  v31_smt_pmp_uni_q <= !CORE_HAS_PMP || !pmp_table_active_c ||
                                       (!pmp_smepmp_active_c && pmp_shared_base_uni_w);
                  v31_smt_ft_st_q   <= V31_FT_IC_REQ;
                end
              end
              V31_FT_IC_REQ: begin
                if (v31_smt_ic_req_valid_c && ic_cpu_req_ready) begin
                  v31_smt_ft_st_q    <= V31_FT_IC_RSP;
                  v31_smt_ic_stale_q <= 1'b0;
                end
              end
              V31_FT_IC_RSP: begin
                if (ic_cpu_rsp_valid) begin
                  v31_smt_ft_st_q    <= V31_FT_IDLE;
                  v31_smt_ic_stale_q <= 1'b0;
                  if (!v31_smt_ic_stale_q) begin
                    if (ic_cpu_rsp.fault) begin
                      v31_smt_run_q          <= 1'b0;
                      v31_smt_rem_q          <= 16'd0;
                      v31_smt_line_v_q       <= 1'b0;
                      v31_smt_ft_trap_pend_q <= 1'b1;
                      v31_smt_ft_trap_pc_q   <= v31_smt_pc_q;
                    end else if (v31_smt_coexec_en_c && v31_smt_run_q) begin
                      v31_smt_line_v_q    <= 1'b1;
                      v31_smt_line_va_q   <= v31_smt_pc_q[63:6];
                      v31_smt_line_data_q <= 512'(ic_cpu_rsp_line);
                      v31_smt_off_q       <= v31_smt_pc_q[5:0];
                    end
                  end
                end
              end
              default: v31_smt_ft_st_q <= V31_FT_IDLE;
            endcase
          end
        end
      end

      // Sideband IQ FIFO & ROB Metadata Update (exact parity with u_iqueue!)
      always_ff @(posedge clk) begin : ff_v31_iq_rob_meta
        if (rst) begin
          v31_iq_head_q         <= {V31_IQ_IDX_W{1'b0}};
          v31_iq_occ_q          <= {CORE_DBUF_CNT_W{1'b0}};
          v31_iq_linmem_mem_q   <= {CORE_DBUF_DEPTH{1'b0}};
          v31_r1_linmem_q       <= {CORE_ALLOC_N{1'b0}};
          v31_iq_ztso_mem_q     <= {CORE_DBUF_DEPTH{1'b0}};
          v31_r1_ztso_q         <= {CORE_ALLOC_N{1'b0}};
          v31_iq_call_nat_mem_q <= {CORE_DBUF_DEPTH{1'b0}};
          v31_r1_call_nat_q     <= {CORE_ALLOC_N{1'b0}};
          v31_iq_is_uexit_mem_q <= {CORE_DBUF_DEPTH{1'b0}};
          v31_r1_is_uexit_q     <= {CORE_ALLOC_N{1'b0}};
          v31_iq_is_hook_mem_q  <= {CORE_DBUF_DEPTH{1'b0}};
          v31_r1_is_hook_q      <= {CORE_ALLOC_N{1'b0}};
          v31_iq_tid_mem_q         <= {CORE_DBUF_DEPTH{1'b0}};
          v31_r1_tid_q             <= {CORE_ALLOC_N{1'b0}};
          v31_iq_from_bridge_mem_q <= {CORE_DBUF_DEPTH{1'b0}};
          v31_r1_from_bridge_q     <= {CORE_ALLOC_N{1'b0}};
          v31_rob_no_irq_q      <= {CORE_ROB_N{1'b0}};
          v31_rob_gfirst_q      <= {CORE_ROB_N{1'b1}};
          v31_rob_glast_q       <= {CORE_ROB_N{1'b1}};
          v31_rob_is_hook_q     <= {CORE_ROB_N{1'b0}};
          v31_rob_tid_q         <= {CORE_ROB_N{1'b0}};
          v31_rob_rvc_q         <= {CORE_ROB_N{1'b0}};
          v31_unckpt_redir_tb_q <= 1'b0;
          for (int unsigned qi = 0; qi < CORE_DBUF_DEPTH; qi++) begin
            v31_iq_reg_ext_mem_q[qi]      <= 4'd0;
            v31_iq_uv_up_mem_q[qi]        <= 2'd0;
            v31_iq_fp80_meta_mem_q[qi]    <= 8'd0;
            v31_iq_uexit_reason_mem_q[qi] <= 8'd0;
            v31_iq_uexit_raw_mem_q[qi]    <= 32'd0;
          end
          for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
            v31_r1_reg_ext_q[a]      <= 4'd0;
            v31_r1_uv_up_q[a]        <= 2'd0;
            v31_r1_fp80_meta_q[a]    <= 8'd0;
            v31_r1_uexit_reason_q[a] <= 8'd0;
            v31_r1_uexit_raw_q[a]    <= 32'd0;
          end
        end else begin
          if (dbuf_purge) begin
            v31_iq_head_q <= {V31_IQ_IDX_W{1'b0}};
            v31_iq_occ_q  <= {CORE_DBUF_CNT_W{1'b0}};
          end else if (!dbuf_hold) begin
            logic [CORE_DBUF_CNT_W-1:0] pop_eff_v;
            logic                       do_push_v;
            logic [V31_IQ_IDX_W-1:0]    tail_v;
            pop_eff_v = CORE_DBUF_CNT_W'(iq_pop_count);
            if (pop_eff_v > CORE_DBUF_CNT_W'(CORE_ALLOC_N)) pop_eff_v = CORE_DBUF_CNT_W'(CORE_ALLOC_N);
            if (pop_eff_v > v31_iq_occ_q)                   pop_eff_v = v31_iq_occ_q;
            do_push_v = iq_push_valid && iq_push_ready_raw && (iq_push_count != {CORE_GRP_CNT_W{1'b0}});
            tail_v    = v31_iq_wrap({1'b0, v31_iq_head_q} + (V31_IQ_IDX_W+1)'(v31_iq_occ_q));
            if (do_push_v) begin
              for (int unsigned k = 0; k < CORE_DECODE_W; k++) begin
                if (CORE_GRP_CNT_W'(k) < iq_push_count) begin
                  logic [V31_IQ_IDX_W-1:0] widx_v;
                  logic meta_live_v;
                  widx_v      = v31_iq_wrap({1'b0, tail_v} + (V31_IQ_IDX_W+1)'(k));
                  meta_live_v = (cvm_active_c || v31_hk_inj_valid_c) && !chimera_inj_en_i && !v31_send_fault_c;
                  v31_iq_linmem_mem_q[widx_v]       <= meta_live_v ? v31_inj_linmem_pad_c[k] : 1'b0;
                  v31_iq_ztso_mem_q[widx_v]         <= meta_live_v ? v31_inj_ztso_pad_c[k] : 1'b0;
                  v31_iq_call_nat_mem_q[widx_v]     <= meta_live_v ? v31_inj_call_nat_pad_c[k] : 1'b0;
                  v31_iq_reg_ext_mem_q[widx_v]      <= meta_live_v ? v31_inj_reg_ext_pad_c[k*4 +: 4] : 4'd0;
                  v31_iq_uv_up_mem_q[widx_v]        <= meta_live_v ? v31_inj_uv_up_pad_c[k*2 +: 2] : 2'd0;
                  v31_iq_fp80_meta_mem_q[widx_v]    <= meta_live_v ? v31_inj_fp80_pad_c[k*8 +: 8] : 8'd0;
                  v31_iq_is_uexit_mem_q[widx_v]     <= meta_live_v ? v31_inj_is_uexit_pad_c[k] : 1'b0;
                  v31_iq_uexit_reason_mem_q[widx_v] <= (meta_live_v && v31_inj_is_uexit_pad_c[k]) ? v31_br_uexit_reason_w : 8'd0;
                  v31_iq_uexit_raw_mem_q[widx_v]    <= (meta_live_v && v31_inj_is_uexit_pad_c[k]) ? v31_br_uexit_raw_w : 32'd0;
                  v31_iq_is_hook_mem_q[widx_v]      <= (k == 0) && v31_hk_inj_valid_c && !chimera_inj_en_i && !v31_send_fault_c &&
                                                       (v31_hk_milli_c || v31_hk_trap_c || v31_br_mfirst_pack_c[0]);
                  v31_iq_tid_mem_q[widx_v]          <= v31_smt_solo_inj_c || v31_smt_trap_inj_c ||
                                                       (v31_smt_coissue_valid_c && (CORE_GRP_CNT_W'(k) >= fus_iq_push_count));
                  v31_iq_from_bridge_mem_q[widx_v]  <= chimera_inj_en_i || v31_inj_sel_c ||
                                                       (v31_smt_coissue_valid_c && (CORE_GRP_CNT_W'(k) >= fus_iq_push_count));
                end
              end
            end
            v31_iq_head_q <= v31_iq_wrap({1'b0, v31_iq_head_q} + (V31_IQ_IDX_W+1)'(pop_eff_v));
            v31_iq_occ_q  <= v31_iq_occ_q - pop_eff_v +
                             (do_push_v ? CORE_DBUF_CNT_W'(iq_push_count) : {CORE_DBUF_CNT_W{1'b0}});
          end

          if (CORE_PIPE_RENAME && r1_fire_c) begin
            for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
              v31_r1_linmem_q[a]       <= v31_iq_out_linmem_c[a];
              v31_r1_ztso_q[a]         <= v31_iq_out_ztso_c[a];
              v31_r1_call_nat_q[a]     <= cvm_iq_out_is_call_native_w[a];
              v31_r1_reg_ext_q[a]      <= cvm_iq_out_reg_ext_w[a];
              v31_r1_uv_up_q[a]        <= cvm_iq_out_uv_up_w[a];
              v31_r1_fp80_meta_q[a]    <= cvm_iq_out_fp80_meta_w[a];
              v31_r1_is_uexit_q[a]     <= v31_iq_out_is_uexit_c[a];
              v31_r1_uexit_reason_q[a] <= v31_iq_out_uexit_reason_c[a];
              v31_r1_uexit_raw_q[a]    <= v31_iq_out_uexit_raw_c[a];
              v31_r1_is_hook_q[a]      <= v31_iq_out_is_hook_c[a];
              v31_r1_tid_q[a]          <= v31_iq_out_tid_c[a];
              v31_r1_from_bridge_q[a]  <= v31_iq_out_from_bridge_c[a];
            end
          end

          if (redirect_valid || trap_decision || rob_head_replay_c) begin
            v31_unckpt_redir_tb_q <= 1'b0;
          end else if (fe_bpu_en_i && rob_retire_ack[0] && !sys_redir_req_valid && !br_rec_fire_c) begin
            logic um_found_v, um_tb_v;
            um_found_v = 1'b0;
            um_tb_v    = 1'b0;
            for (int unsigned rl = 0; rl < CORE_RET_N; rl++) begin
              if (!um_found_v && fe_head_unrec_misp_c[rl] && ((rl == 0) || rob_retire_ack[rl])) begin
                um_found_v = 1'b1;
                um_tb_v    = v31_rob_tid_q[rob_head_index[rl]];
              end
            end
            if (um_found_v) v31_unckpt_redir_tb_q <= um_tb_v;
          end

          if (rob_flush_pulse) begin
            v31_rob_no_irq_q  <= {CORE_ROB_N{1'b0}};
            v31_rob_gfirst_q  <= {CORE_ROB_N{1'b1}};
            v31_rob_glast_q   <= {CORE_ROB_N{1'b1}};
            v31_rob_is_hook_q <= {CORE_ROB_N{1'b0}};
            v31_rob_tid_q     <= {CORE_ROB_N{1'b0}};
            v31_rob_rvc_q     <= {CORE_ROB_N{1'b0}};
          end else begin
            for (int unsigned rl = 0; rl < CORE_RET_N; rl++) begin
              if (rob_retire_ack[rl]) begin
                v31_rob_no_irq_q[rob_head_index[rl]]  <= 1'b0;
                v31_rob_gfirst_q[rob_head_index[rl]]  <= 1'b1;
                v31_rob_glast_q[rob_head_index[rl]]   <= 1'b1;
                v31_rob_is_hook_q[rob_head_index[rl]] <= 1'b0;
                v31_rob_tid_q[rob_head_index[rl]]     <= 1'b0;
                v31_rob_rvc_q[rob_head_index[rl]]     <= 1'b0;
              end
            end
            if (br_rec_fire_c) begin
              for (int unsigned ri = 0; ri < CORE_ROB_N; ri++) begin
                if (br_rec_younger_mask_c[ri]) begin
                  v31_rob_no_irq_q[ri]  <= 1'b0;
                  v31_rob_gfirst_q[ri]  <= 1'b1;
                  v31_rob_glast_q[ri]   <= 1'b1;
                  v31_rob_is_hook_q[ri] <= 1'b0;
                  v31_rob_tid_q[ri]     <= 1'b0;
                  v31_rob_rvc_q[ri]     <= 1'b0;
                end
              end
            end else begin
              for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
                if (desc_wr_valid[a]) begin
                  logic is_ch_v;
                  is_ch_v = cvm_active_c && (dbuf_bits[a][31:16] == 16'h4348);
                  v31_rob_no_irq_q[desc_wr_index[a]]  <= is_ch_v && dbuf_bits[a][12];
                  v31_rob_gfirst_q[desc_wr_index[a]]  <= is_ch_v ? dbuf_bits[a][4] : 1'b1;
                  v31_rob_glast_q[desc_wr_index[a]]   <= is_ch_v ? dbuf_bits[a][5] : 1'b1;
                  v31_rob_is_hook_q[desc_wr_index[a]] <= v31_dbuf_is_hook_c[a];
                  v31_rob_tid_q[desc_wr_index[a]]     <= v31_dbuf_tid_c[a];
                  v31_rob_rvc_q[desc_wr_index[a]]     <= (dbuf_len[a] == 3'd2);
                end
              end
            end
          end
        end
      end

      // ----------------------------------- 12. Output Assignments to Outer Core
      assign disp_mem_imm              = disp_mem_imm_raw;
      assign disp_mem2_imm             = disp_mem2_imm_raw;
      assign disp_mem3_imm             = disp_mem3_imm_raw;
      assign cvm_inflight_busy_c       = (v31_ft_st_q != V31_FT_IDLE) || v31_pipe_busy_w ||
                                         v31_fmt_pend_q || v31_fmt_fire_q || (v31_hk_st_q != V31_HK_IDLE) ||
                                         v31_uoc_s2_v_q || (v31_smt_ft_st_q != V31_FT_IDLE);
      assign cvm_drain_for_hold_c      = 1'b0;
      assign cvm_feed_starve_pulse_c   = 1'b0;
      assign chimera_cfg_ready_o       = 1'b0;
      assign chimera_cfg_reject_o      = 1'b0;
      assign chimera_xcmd_ready_o      = 1'b0;
      assign chimera_xcmd_ok_o         = 1'b0;
      assign chimera_xcmd_reject_o     = 1'b0;
      assign chimera_xcmd_fault_code_o = 8'd0;
      assign chimera_pack_state_o      = 3'd2;
      assign chimera_pack_hash_o       = v31_pack_hash_q;
      assign cvm_enter_pulse_w         = v31_enter_pulse_c;
      assign cvm_exit_pulse_w          = v31_exit_pulse_c;
      assign cvm_fus_no_mem_w          = 1'b0;
      assign rob_head0_cvm_no_irq_w    = v31_rob_no_irq_q[rob_head_index[0]];
      assign rob_head0_cvm_pc_adj_w    = 8'd0;
      for (genvar ri = 0; ri < CORE_ROB_N; ri++) begin : g_v31_rob_mid
        assign rob_cvm_mid_macro_w[ri] = !v31_rob_gfirst_q[ri] || !v31_rob_glast_q[ri];
      end
      assign rob_cvm_gfirst_w          = v31_rob_gfirst_q;
      assign rob_cvm_glast_w           = v31_rob_glast_q;
      assign cvm_active_lm_guard_w     = csr_scfg_chimera[0];
      assign cvm_active_omni_cfg_w     = 32'd0;
      assign cvm_inj_has_uexit_w       = |v31_inj_is_uexit_pad_c;
      assign cvm_pred_q_valid_w        = 1'b0;
      assign cvm_pred_q_pc_w           = {CORE_XLEN{1'b0}};
      assign cvm_pred_q_is_jmp_w       = 1'b0;
      assign cvm_pred_q_s2_valid_w     = 1'b0;
      assign cvm_pred_q_s2_pc_w        = {CORE_XLEN{1'b0}};
      assign cvm_spec_br_valid_w       = 1'b0;
      assign cvm_spec_br_taken_w       = 1'b0;
      assign cvm_sras_push_w           = 1'b0;
      assign cvm_sras_pop_w            = 1'b0;
      assign cvm_sras_link_w           = {CORE_XLEN{1'b0}};
      assign cvm_inj_is_call_w         = {CORE_DECODE_W{1'b0}};
      assign cvm_inj_is_ret_w          = {CORE_DECODE_W{1'b0}};
      assign cvm_inj_bpu_pc21_w        = 2'd0;
      assign cvm_bot_is_cvm_w          = {CORE_BOT_N{1'b0}};
      for (genvar cbi = 0; cbi < CORE_BOT_N; cbi++) begin : g_v31_bot_bpu_pc
        assign cvm_bot_bpu_pc_w[cbi] = {CORE_XLEN{1'b0}};
      end
      assign cvm_dc_inv_valid_w        = 1'b0;
      assign cvm_dc_inv_addr_w         = 64'd0;
      assign cvm_dc_flush_req_w        = 1'b0;
      assign cvm_im_dclean_hold_w      = 1'b0;
      assign cvm_smc_busy_w            = 1'b0;
      assign cvm_smc_drain_wcb_w       = 1'b0;
      assign cvm_smc_replay_pend_w     = 1'b0;
      assign cvm_l2uoc_mac_err_ctr_w   = 32'd0;
      assign l2uoc_mem_req_valid_o     = 1'b0;
      assign l2uoc_mem_req_we_o        = 1'b0;
      assign l2uoc_mem_req_addr_o      = 64'd0;
      assign l2uoc_mem_req_wdata_o     = 512'd0;
      assign l2uoc_mem_req_src_id_o    = 4'd0;
      assign l2uoc_mem_rsp_ready_o     = 1'b1;
      assign cvm_smc_replay_redir_w    = 1'b0;
      assign cvm_smc_pre_ret_hold_w    = 1'b0;
      assign cvm_st0_smc_hit_w         = 1'b0;
      assign o_cvm_beat_ctr_o          = v31_beat_ctr_q;
      assign v31_csr_stat_w            = {v31_uoc_hit_ctr_q, v31_hook_hit_ctr_q,
                                          v31_d3_elided_ctr_q, v31_d3_fused_ctr_q};
      assign v31_csr_smt_t1_res_w      = {v31_smt_t1_issue_ctr_q, v31_smt_coissue_ctr_q,
                                          fp_int_borrow_ctr_q};

      /* verilator lint_off UNUSEDPARAM */
      /* verilator lint_off UNUSEDSIGNAL */
      logic _unused_v31_fe;
      assign _unused_v31_fe = &{1'b0, COLD_SHADOW_BANK_EN, LEGACY_PVM_FE_EN, L2_UOC_EN,
                                dc_inv_busy_w, coh_wr_pre_retire_q,
                                ic_mem_req_valid_w, ic_mem_req_cpu_w, ic_mem_req_w,
                                chimera_cfg_valid_i, chimera_cfg_op_i, chimera_cfg_idx_i,
                                chimera_cfg_subword_i, chimera_cfg_data_i,
                                chimera_xcmd_valid_i, chimera_xcmd_op_i, chimera_xcmd_arg_i,
                                v31_hk_locked_w, v31_s0_ready_w, v31_s0_hook_slot_w, v31_s0_hook_tag_w,
                                v31_bp_refill_busy_w, v31_bp_refill_ready_w, v31_bp_refill_drop_w,
                                v31_bp_refill_commit_w, v31_tb_bndry_rd_epoch_w,
                                v31_ms_pred_mask_w, v31_ms_pred_cnt_w, v31_ms_defer_valid_w,
                                v31_ms_bd_illegal_w, v31_fe_out_slot_id_w, v31_smt_t1_out_slot_id_w,
                                v31_br_emit_ready_w, v31_br_secdelta_w, v31_cold_emit_mask_c,
                                v31_arb_out_v_w, v31_arb_out_mask_w, v31_arb_out_src_w, v31_iq_occ_q};
      /* verilator lint_on UNUSEDSIGNAL */
      /* verilator lint_on UNUSEDPARAM */


  /* verilator lint_on PINCONNECTEMPTY */
  /* verilator lint_on UNUSEDPARAM */
endmodule : mosaic_core_chimera_v31_fe

`default_nettype wire
