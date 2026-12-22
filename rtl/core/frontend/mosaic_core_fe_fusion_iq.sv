// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_core_fe_fusion_iq -- Frontend 2-to-1 Macro-Op Fuser, Instruction Queue, Rename Pipe R1/R2 & BOT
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

module mosaic_core_fe_fusion_iq
  import mosaic_core_internal_pkg::*;
#(
    parameter bit                    ICG_EN = 1'b0,
    parameter bit                    ENABLE_AUX6_RENAME = 1'b0,
    parameter bit                    POD_DONOR_CAPABLE = 1'b0,
    parameter logic [CORE_HART_W-1:0] CORE_HART_ID = '0,
    parameter bit                    CORE_BR_EXEC_RECOVER = 1'b0,
    parameter bit                    CORE_FUSION_2TO1 = 1'b0,
    parameter int unsigned           FE_PREFUS_W = 1,
    parameter int unsigned           FE_PREFUS_CNT_W = 1,
    parameter int unsigned           FE_PREFUS_IDX_W = 1,
    parameter int unsigned           CORE_QMAP_OBS_W = 1,
    parameter int unsigned           CORE_QMAP_OBS_N = 1,
    parameter int unsigned           CORE_BR_CKPTS = 1,
    parameter int unsigned           CORE_BR_CKPT_W = 1,
    parameter int unsigned           CORE_BR_CKPT_N = 1,
    parameter bit                    CORE_UVRF_EN = 1'b0,
    parameter bit                    CORE_PIPE_RENAME = 1'b0,
    parameter int unsigned           FE_PFIFO_N = 1,
    parameter int unsigned           FE_PFIFO_PTR_W = 1,
    parameter int unsigned           FE_PFIFO_CNT_W = 1,
    parameter int unsigned           CORE_BOT_N = 1,
    parameter int unsigned           CORE_BOT_W = 1,
    parameter int unsigned           CORE_BOT_CNT_W = 1,
    parameter int unsigned           CORE_MBR_N = 1,
    parameter int unsigned           CORE_MBR_W = 1,
    parameter int unsigned           CORE_MBR_CNT_W = 1,
    parameter int unsigned           BPU_UPDQ_N = 1,
    parameter int unsigned           BPU_UPDQ_PTR_W = 1,
    parameter int unsigned           BPU_UPDQ_CNT_W = 1
) (
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [4:0]                        alloc_rd_w [0:CORE_ALLOC_N-1],
    input  logic                              amo_busy,
    input  logic                              aux6_alloc_stall_c,
    input  logic [CORE_IDX_W-1:0]             bpu_bypass_idx_c,
    input  logic                              bpu_upd_pop_c,
    input  logic                              br_inflight,
    input  logic [CORE_ROB_N-1:0]             br_rec_younger_mask_c,
    input  logic [CORE_RGEN_W-1:0]            c_redir_gen [0:CORE_CLUSTERS-1],
    input  logic [CORE_IDX_W-1:0]             c_redir_idx [0:CORE_CLUSTERS-1],
    input  logic [CORE_XLEN-1:0]              c_redir_pc [0:CORE_CLUSTERS-1],
    input  logic                              c_redir_taken [0:CORE_CLUSTERS-1],
    input  logic                              c_redir_valid [0:CORE_CLUSTERS-1],
    input  logic                              call_native_commit_fire_c,
    input  mosaic_uop_pkg::lsu_rsp_t          cas_rsp,
    input  logic [CORE_XLEN-1:0]              cas_rsp_data_hi,
    input  logic                              cas_rsp_is_q,
    input  logic                              cas_rsp_ready,
    input  logic                              cas_rsp_valid,
    input  logic                              cfi_lpe_en_eff_c,
    input  logic                              chimera_inj_en_i,
    input  logic                              chimera_ret_commit_fire_c,
    input  logic                              clk,
    input  logic [63:0]                       csr_scfg_chimera,
    input  logic                              cvm_active_c,
    input  logic [CORE_XLEN-1:0]              cvm_bot_bpu_pc_w [0:CORE_BOT_N-1],
    input  logic [CORE_BOT_N-1:0]             cvm_bot_is_cvm_w,
    input  logic [CORE_ALLOC_N-1:0]           cvm_dbuf_from_bridge_w,
    input  logic [CORE_ALLOC_N-1:0]           cvm_dbuf_is_call_native_w,
    input  logic [3:0]                        cvm_dbuf_reg_ext_w [0:CORE_ALLOC_N-1],
    input  logic [1:0]                        cvm_dbuf_uv_up_w [0:CORE_ALLOC_N-1],
    input  logic                              cvm_enter_pulse_w,
    input  logic                              cvm_exit_pulse_w,
    input  logic                              cvm_fus_en_c,
    input  logic                              cvm_fus_no_mem_w,
    input  logic [1:0]                        cvm_inj_bpu_pc21_w,
    input  logic [CORE_DECODE_W-1:0]          cvm_inj_is_call_w,
    input  logic [CORE_DECODE_W-1:0]          cvm_inj_is_ret_w,
    input  logic [CORE_DECODE_W-1:0]          cvm_inj_pred_taken_w,
    input  logic [CORE_DECODE_W*CORE_XLEN-1:0] cvm_inj_pred_target_w,
    input  logic [CORE_ALLOC_N-1:0]           cvm_iq_out_is_call_native_w,
    input  logic [3:0]                        cvm_iq_out_reg_ext_w [0:CORE_ALLOC_N-1],
    input  logic [1:0]                        cvm_iq_out_uv_up_w [0:CORE_ALLOC_N-1],
    input  logic                              cvm_smc_replay_pend_w,
    input  logic [CORE_XLEN-1:0]              cvm_sras_link_w,
    input  logic                              cvm_sras_pop_w,
    input  logic                              cvm_sras_push_w,
    input  logic [CORE_POP_CNT_W-1:0]         dbuf_pop_count,
    input  logic                              dbuf_purge,
    input  logic [CORE_PGEN_W-1:0]            desc_wr_gen [0:CORE_ALLOC_N-1],
    input  logic [CORE_IDX_W-1:0]             desc_wr_index [0:CORE_ALLOC_N-1],
    input  logic                              desc_wr_reg_we [0:CORE_ALLOC_N-1],
    input  logic [CORE_TAG_W-1:0]             desc_wr_tag [0:CORE_ALLOC_N-1],
    input  logic                              desc_wr_valid [0:CORE_ALLOC_N-1],
    input  logic                              disp_mem2_br_taken,
    input  logic                              disp_mem2_br_valid,
    input  logic [CORE_XLEN-1:0]              disp_mem2_data,
    input  logic [CORE_UOP_ID_W-1:0]          disp_mem2_id,
    input  logic                              disp_mem2_is_store,
    input  logic                              disp_mem2_ready,
    input  logic                              disp_mem2_valid,
    input  logic                              disp_mem3_br_taken,
    input  logic                              disp_mem3_br_valid,
    input  logic [CORE_XLEN-1:0]              disp_mem3_data,
    input  logic [CORE_UOP_ID_W-1:0]          disp_mem3_id,
    input  logic                              disp_mem3_is_store,
    input  logic                              disp_mem3_ready,
    input  logic                              disp_mem3_valid,
    input  logic                              disp_mem_br_taken,
    input  logic                              disp_mem_br_valid,
    input  logic [CORE_XLEN-1:0]              disp_mem_data,
    input  logic [CORE_UOP_ID_W-1:0]          disp_mem_id,
    input  logic                              disp_mem_is_store,
    input  logic                              disp_mem_ready,
    input  logic                              disp_mem_valid,
    input  logic                              disp_store2_faults,
    input  logic                              disp_store3_faults,
    input  logic                              disp_store_faults,
    input  logic [CORE_DECODE_W*32-1:0]       eff_chimera_inj_bits_c,
    input  logic [CORE_GRP_CNT_W-1:0]         eff_chimera_inj_count_c,
    input  logic [CORE_DECODE_W*$bits(mosaic_pkg::decode_ctl_t)-1:0] eff_chimera_inj_ctl_c,
    input  logic                              eff_chimera_inj_en_c,
    input  logic [CORE_DECODE_W*3-1:0]        eff_chimera_inj_len_c,
    input  logic [CORE_DECODE_W*CORE_XLEN-1:0] eff_chimera_inj_pc_c,
    input  logic [CORE_BANK_W-1:0]            fab_alloc_bank [0:CORE_ALLOC_N-1],
    input  logic                              fe_bpu_en_i,
    input  logic                              fe_fast_fetch_en_i,
    input  logic                              fe_lb_multibr_hit_c,
    input  logic                              fe_lb_replay_active_c,
    input  logic [63:0]                       fe_next_arch_ghr_c,
    input  logic [63:0]                       fe_next_arch_ghr_hi_c,
    input  logic [15:0]                       fe_next_arch_phr_c,
    input  logic [FE_PREFUS_W-1:0]            fe_pkt_fault_c,
    input  logic                              fe_pkt_lbuf_hit_c,
    input  logic [2:0]                        fe_pkt_len_c [0:FE_PREFUS_W-1],
    input  logic                              fe_pkt_miss_req_c,
    input  logic [CORE_XLEN-1:0]              fe_pkt_next_pc_c,
    input  logic [CORE_XLEN-1:0]              fe_pkt_pc_c [0:FE_PREFUS_W-1],
    input  logic [FE_PREFUS_W-1:0]            fe_pkt_pmp_c,
    input  logic [FE_PREFUS_CNT_W-1:0]        fe_pkt_push_count_c,
    input  logic                              fe_pkt_push_fire_c,
    input  logic [FE_PREFUS_W-1:0]            fe_pkt_push_is_branch,
    input  logic [FE_PREFUS_W-1:0]            fe_pkt_push_is_call,
    input  logic [FE_PREFUS_W-1:0]            fe_pkt_push_is_ctrl,
    input  logic [FE_PREFUS_W-1:0]            fe_pkt_push_is_jal,
    input  logic [FE_PREFUS_W-1:0]            fe_pkt_push_is_jalr,
    input  logic [FE_PREFUS_W-1:0]            fe_pkt_push_is_ret,
    input  logic [CORE_XLEN-1:0]              fe_pkt_push_link_pc [0:FE_PREFUS_W-1],
    input  logic                              fe_pkt_push_pred_taken [0:FE_PREFUS_W-1],
    input  logic [CORE_XLEN-1:0]              fe_pkt_push_pred_target [0:FE_PREFUS_W-1],
    input  logic [FE_PREFUS_W-1:0]            fe_pkt_push_ras_pop,
    input  logic [FE_PREFUS_W-1:0]            fe_pkt_push_ras_push,
    input  logic [31:0]                       fe_policy_eff_c,
    input  logic [63:0]                       fe_pred_spec_ghr64_w,
    input  logic [63:0]                       fe_pred_spec_ghr_hi_w,
    input  logic [15:0]                       fe_pred_spec_phr16_w,
    input  logic                              fe_pred_upd_block_misp_c,
    input  logic                              fe_pred_upd_valid_c,
    input  logic                              fetch_redir_valid,
    input  logic                              fus_defuse_redir_c,
    input  mosaic_pkg::decode_ctl_t           grp_ctl [0:FE_PREFUS_W-1],
    input  logic [31:0]                       grp_in_bits,
    input  logic                              grp_in_fault,
    input  logic                              grp_in_illegal,
    input  logic [2:0]                        grp_in_len,
    input  logic [CORE_XLEN-1:0]              grp_in_pc,
    input  logic                              grp_in_pmp,
    input  logic [4:0]                        grp_in_xcause,
    input  logic [31:0]                       grp_lane_bits [0:FE_PREFUS_W-1],
    input  logic [FE_PREFUS_W-1:0]            grp_lane_fault,
    input  logic [FE_PREFUS_W-1:0]            grp_lane_illegal,
    input  logic [2:0]                        grp_lane_len [0:FE_PREFUS_W-1],
    input  logic [CORE_XLEN-1:0]              grp_lane_pc [0:FE_PREFUS_W-1],
    input  logic [FE_PREFUS_W-1:0]            grp_lane_pmp,
    input  logic [CORE_GRP_CNT_W-1:0]         grp_prov_cnt,
    input  logic                              grp_push_fire,
    input  logic                              grp_take,
    input  logic                              ic_cpu_req_ready,
    input  logic [CORE_GRP_CNT_W-1:0]         iq_push_count,
    input  logic                              iq_push_valid,
    input  logic [CORE_XLEN-1:0]              lq_result2_data,
    input  logic                              lq_result2_fault,
    input  mosaic_uop_pkg::uop_id_t           lq_result2_id,
    input  logic                              lq_result2_valid,
    input  logic [CORE_XLEN-1:0]              lq_result_data,
    input  logic                              lq_result_fault,
    input  mosaic_uop_pkg::uop_id_t           lq_result_id,
    input  logic                              lq_result_valid,
    input  logic                              lsu_wb_ready,
    input  logic                              mir_rest_active_c,
    input  logic [CORE_ARCH_N*CORE_MAP_W-1:0] o_dbg_spec_map,
    input  logic                              pod_donor_master_en_i,
    input  logic                              recovering,
    input  logic                              redirect_valid,
    input  logic                              ren2_alloc_accepted [0:CORE_REN_ALLOC_N-1],
    input  logic                              ren2_alloc_exhausted [0:CORE_REN_ALLOC_N-1],
    input  logic                              ren2_alloc_is_x0 [0:CORE_REN_ALLOC_N-1],
    input  logic                              ren2_alloc_new_valid [0:CORE_REN_ALLOC_N-1],
    input  logic                              ren2_alloc_squashed [0:CORE_REN_ALLOC_N-1],
    input  logic [CORE_IGEN_W-1:0]            ren2_new_gen [0:CORE_REN_ALLOC_N-1],
    input  logic [CORE_TAG_W-1:0]             ren2_new_tag [0:CORE_REN_ALLOC_N-1],
    input  logic                              ren2_rs_bypass [0:3*CORE_REN_ALLOC_N-1],
    input  logic [CORE_IGEN_W-1:0]            ren2_rs_gen [0:3*CORE_REN_ALLOC_N-1],
    input  logic                              ren2_rs_is_x0 [0:3*CORE_REN_ALLOC_N-1],
    input  logic [CORE_TAG_W-1:0]             ren2_rs_tag [0:3*CORE_REN_ALLOC_N-1],
    input  logic                              ren_alloc_is_fp [0:CORE_ALLOC_N-1],
    input  logic                              ren_alloc_req [0:CORE_ALLOC_N-1],
    input  logic [CORE_IGEN_W-1:0]            ren_commit_gen [0:CORE_RET_N-1],
    input  logic                              ren_commit_is_fp [0:CORE_RET_N-1],
    input  logic [4:0]                        ren_commit_rd [0:CORE_RET_N-1],
    input  logic [CORE_TAG_W-1:0]             ren_commit_tag [0:CORE_RET_N-1],
    input  logic                              ren_commit_valid [0:CORE_RET_N-1],
    input  logic                              ren_flush_restore,
    input  logic [CORE_TAG_W:0]               ren_free_count,
    input  logic [CORE_PRF_N-1:0]             ren_gen_valid,
    input  logic [CORE_OCC_W-1:0]             ren_journal_free_count,
    input  logic [4:0]                        ren_rs_addr [0:3*CORE_ALLOC_N-1],
    input  logic                              ren_rs_is_fp [0:3*CORE_ALLOC_N-1],
    input  logic                              ren_squash,
    input  logic                              ren_wb1_acc_from_ren,
    input  logic                              ren_wb1_dup_from_ren,
    input  logic [CORE_IGEN_W-1:0]            ren_wb1_gen,
    input  logic                              ren_wb1_stale_from_ren,
    input  logic [CORE_TAG_W-1:0]             ren_wb1_tag,
    input  logic                              ren_wb1_valid,
    input  logic                              ren_wb_acc_from_ren,
    input  logic                              ren_wb_dup_from_ren,
    input  logic [CORE_IGEN_W-1:0]            ren_wb_gen,
    input  logic                              ren_wb_stale_from_ren,
    input  logic [CORE_TAG_W-1:0]             ren_wb_tag,
    input  logic                              ren_wb_valid,
    input  logic [CORE_EWB_N-1:0]             ren_wbx_acc_from_ren,
    input  logic [CORE_EWB_N-1:0]             ren_wbx_dup_from_ren,
    input  logic [CORE_EWB_N*CORE_IGEN_W-1:0] ren_wbx_gen,
    input  logic [CORE_EWB_N-1:0]             ren_wbx_stale_from_ren,
    input  logic [CORE_EWB_N*CORE_TAG_W-1:0]  ren_wbx_tag,
    input  logic [CORE_EWB_N-1:0]             ren_wbx_valid,
    input  logic [CORE_RGEN_W-1:0]            rob_alloc_gen [0:CORE_ALLOC_N-1],
    input  logic [3:0]                        rob_alloc_num_uops [0:CORE_ALLOC_N-1],
    input  logic [CORE_TAG_W-1:0]             rob_alloc_tag [0:CORE_ALLOC_N-1],
    input  logic                              rob_alloc_valid [0:CORE_ALLOC_N-1],
    input  logic [CORE_XLEN-1:0]              rob_br_pc_c [0:CORE_RET_N-1],
    input  logic [CORE_IGEN_W-1:0]            rob_dst2_gen_q [0:CORE_ROB_N-1],
    input  logic [4:0]                        rob_dst2_rd_q [0:CORE_ROB_N-1],
    input  logic [CORE_TAG_W-1:0]             rob_dst2_tag_q [0:CORE_ROB_N-1],
    input  logic [CORE_ROB_N-1:0]             rob_dst2_v_q,
    input  logic                              rob_flush_pulse,
    input  logic [CORE_RGEN_W-1:0]            rob_head_gen [0:CORE_RET_N-1],
    input  logic [CORE_IDX_W-1:0]             rob_head_index [0:CORE_RET_N-1],
    input  logic                              rob_head_replay_c,
    input  logic                              rob_head_valid [0:CORE_RET_N-1],
    input  logic [CORE_ROB_N-1:0]             rob_rd_ext_q,
    input  logic                              rob_retire_ack [0:CORE_RET_N-1],
    input  logic [CORE_RGEN_W-1:0]            rob_slot_gen_q [0:CORE_ROB_N-1],
    input  logic                              rst,
    input  logic                              trap_decision,
    input  logic                              uc_fus_any_live_c,
    input  logic                              unconv_lt_en_i,
    input  logic                              uv_f89_stall_c,
    input  logic [CORE_UVRF_FCNT_W-1:0]       uv_free_count_w,
    input  logic [CORE_UVRF_ENTRIES-1:0]      uv_free_mask_w,
    input  logic                              uv_keep32_stall_c,
    input  logic                              uv_mir_drain_stall_c,
    input  logic [CORE_IGEN_W-1:0]            uv_tag_gen_q [0:CORE_UVRF_ENTRIES-1],
    input  logic                              v31_br_rec_is_tb_w,
    input  logic [FE_PREFUS_CNT_W-1:0]        v31_s0_hk_trim_cnt_c,
    input  logic                              v31_s0_hk_trim_valid_c,
    input  logic                              v31_s0_hook_en_w,
    input  logic [31:0]                       v31_smt_coissue_bits_c [0:CORE_DECODE_W-1],
    input  mosaic_pkg::decode_ctl_t           v31_smt_coissue_ctl_c [0:CORE_DECODE_W-1],
    input  logic [2:0]                        v31_smt_coissue_len_c [0:CORE_DECODE_W-1],
    input  logic [CORE_XLEN-1:0]              v31_smt_coissue_pc_c [0:CORE_DECODE_W-1],
    input  logic                              v31_smt_coissue_valid_c,
    input  logic                              vec_block,
    input  logic [CORE_IDX_W-1:0]             vec_index_q,
    input  logic                              vec_valid_q,
    input  logic [VEC_Q_DEPTH-1:0]            vec_viq_live_c,
    input  logic [CORE_IDX_W-1:0]             vec_viq_rob_idx_c [0:VEC_Q_DEPTH-1],
    input  logic                              wfi_halt,
    input  logic                              wfi_inflight_q,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [BOT_ENQ_CNT_W-1:0]          bot_alloc_n_c,
    output logic [CORE_ALLOC_N-1:0]           bot_alloc_take_c,
    output logic [CORE_BOT_N-1:0]             bot_bpu_trained_q,
    output logic [CORE_BOT_CNT_W-1:0]         bot_cnt_q,
    output logic [63:0]                       bot_ghr_hi_q [0:CORE_BOT_N-1],
    output logic [63:0]                       bot_ghr_q [0:CORE_BOT_N-1],
    output logic [CORE_BOT_W-1:0]             bot_head_q,
    output logic [CORE_BOT_N-1:0]             bot_is_branch_q,
    output logic [CORE_BOT_N-1:0]             bot_is_call_q,
    output logic [CORE_BOT_N-1:0]             bot_is_jal_q,
    output logic [CORE_BOT_N-1:0]             bot_is_jalr_q,
    output logic [CORE_BOT_N-1:0]             bot_is_ret_q,
    output logic [2:0]                        bot_len_q [0:CORE_BOT_N-1],
    output logic [CORE_BOT_N-1:0]             bot_misp_q,
    output logic [15:0]                       bot_phr_q [0:CORE_BOT_N-1],
    output logic [CORE_BOT_N-1:0]             bot_pred_taken_q,
    output logic [CORE_BOT_N-1:0]             bot_recovered_q,
    output logic [CORE_BOT_N-1:0]             bot_res_taken_q,
    output logic [CORE_BOT_N-1:0]             bot_res_valid_q,
    output logic [CORE_BOT_W-1:0]             bot_tail_q,
    output logic [CORE_XLEN-1:0]              bot_target_q [0:CORE_BOT_N-1],
    output logic [63:0]                       bpu_misp_upd_ghr64_q,
    output logic [63:0]                       bpu_misp_upd_ghr_hi_q,
    output logic                              bpu_misp_upd_is_br_q,
    output logic                              bpu_misp_upd_is_cal_q,
    output logic                              bpu_misp_upd_is_ind_q,
    output logic                              bpu_misp_upd_is_jmp_q,
    output logic                              bpu_misp_upd_is_ret_q,
    output logic [2:0]                        bpu_misp_upd_len_q,
    output logic [CORE_XLEN-1:0]              bpu_misp_upd_pc_q,
    output logic [15:0]                       bpu_misp_upd_phr16_q,
    output logic                              bpu_misp_upd_taken_q,
    output logic [CORE_XLEN-1:0]              bpu_misp_upd_tgt_q,
    output logic                              bpu_misp_upd_v_q,
    output logic [BPU_UPDQ_CNT_W-1:0]         bpu_upd_cnt_q,
    output logic [63:0]                       bpu_upd_ghr64_q [0:BPU_UPDQ_N-1],
    output logic [63:0]                       bpu_upd_ghr_hi_q [0:BPU_UPDQ_N-1],
    output logic [BPU_UPDQ_PTR_W-1:0]         bpu_upd_head_q,
    output logic [BPU_UPDQ_N-1:0]             bpu_upd_is_br_q,
    output logic [BPU_UPDQ_N-1:0]             bpu_upd_is_cal_q,
    output logic [BPU_UPDQ_N-1:0]             bpu_upd_is_ind_q,
    output logic [BPU_UPDQ_N-1:0]             bpu_upd_is_jmp_q,
    output logic [BPU_UPDQ_N-1:0]             bpu_upd_is_ret_q,
    output logic [2:0]                        bpu_upd_len_q [0:BPU_UPDQ_N-1],
    output logic [BPU_UPDQ_N-1:0]             bpu_upd_lp_only_q,
    output logic [BPU_UPDQ_N-1:0]             bpu_upd_misp_q,
    output logic [CORE_XLEN-1:0]              bpu_upd_pc_q [0:BPU_UPDQ_N-1],
    output logic [15:0]                       bpu_upd_phr16_q [0:BPU_UPDQ_N-1],
    output logic [BPU_UPDQ_N-1:0]             bpu_upd_taken_q,
    output logic [CORE_XLEN-1:0]              bpu_upd_tgt_q [0:BPU_UPDQ_N-1],
    output logic [CORE_ALLOC_N*CORE_BR_CKPT_W-1:0] br_ckpt_id_flat_c,
    output logic [CORE_IDX_W-1:0]             br_ckpt_misp_dist_c,
    output logic                              br_ckpt_misp_found_c,
    output logic [CORE_IDX_W-1:0]             br_ckpt_misp_idx_c,
    output logic [CORE_BR_CKPT_N-1:0]         br_ckpt_pc_bit_q,
    output logic [CORE_ALLOC_N-1:0]           br_ckpt_take_c,
    output logic [CORE_BR_CKPT_N-1:0]         br_ckpt_valid_q,
    output logic                              br_rec_fire_c,
    output logic [CORE_BR_CKPT_W-1:0]         br_rec_id_c,
    output logic [CORE_IDX_W-1:0]             br_rec_idx_c,
    output logic [CORE_OCC_W-1:0]             br_rec_keep_cnt_c,
    output logic [CORE_XLEN-1:0]              br_rec_tgt_c,
    output logic                              cas_q_any_live_q,
    output logic [CORE_RGEN_W-1:0]            cas_q_hi_rob_gen_q,
    output logic [CORE_IDX_W-1:0]             cas_q_hi_rob_idx_q,
    output mosaic_uop_pkg::wb_event_t         cas_q_hi_wb_ev,
    output logic                              cas_q_hi_wb_pend_q,
    output logic [4:0]                        cas_q_rs2_q,
    output logic [31:0]                       dbuf_bits [0:CORE_ALLOC_N-1],
    output mosaic_pkg::decode_ctl_t           dbuf_ctl [0:CORE_ALLOC_N-1],
    output mosaic_pkg::decode_ctl_t           dbuf_ctl_disp [0:CORE_ALLOC_N-1],
    output logic                              dbuf_hold,
    output logic [CORE_ALLOC_N-1:0]           dbuf_is_call_native_c,
    output logic [CORE_ALLOC_N-1:0]           dbuf_is_chimera_ret_c,
    output logic [CORE_ALLOC_N-1:0]           dbuf_is_swap_c,
    output logic [2:0]                        dbuf_len [0:CORE_ALLOC_N-1],
    output logic [CORE_ALLOC_N-1:0]           dbuf_mv_elim_c,
    output logic [CORE_DBUF_CNT_W-1:0]        dbuf_occupancy,
    output logic [CORE_XLEN-1:0]              dbuf_pc [0:CORE_ALLOC_N-1],
    output logic                              dbuf_room,
    output logic                              dbuf_valid [0:CORE_ALLOC_N-1],
    output logic                              dbuf_valid_disp [0:CORE_ALLOC_N-1],
    output logic [CORE_ALLOC_N-1:0]           dbuf_zero_elim_c,
    output logic [CORE_PGEN_W-1:0]            desc_wr_gen_eff [0:CORE_ALLOC_N-1],
    output logic                              desc_wr_reg_we_eff [0:CORE_ALLOC_N-1],
    output logic [CORE_TAG_W-1:0]             desc_wr_tag_eff [0:CORE_ALLOC_N-1],
    output logic [63:0]                       fe_arch_ghr_hi_q,
    output logic [63:0]                       fe_arch_ghr_q,
    output logic [15:0]                       fe_arch_phr_q,
    output logic [CORE_IDX_W-1:0]             fe_cmt_ctrl_idx_c,
    output logic                              fe_cmt_ctrl_misp_c,
    output logic [CORE_XLEN-1:0]              fe_cmt_ctrl_pc_c,
    output logic                              fe_cmt_ctrl_valid_c,
    output logic [FE_PREFUS_CNT_W-1:0]        fe_consumed_raw_cnt_c,
    output logic [CORE_XLEN-1:0]              fe_eff_next_pc_c,
    output logic                              fe_head0_is_ctrl_c,
    output logic                              fe_head0_res_ready_c,
    output logic                              fe_head0_unrec_misp_c,
    output logic                              fe_head0_wait_res_c,
    output logic [CORE_RET_N-1:0]             fe_head_is_ctrl_c,
    output logic [CORE_RET_N-1:0]             fe_head_mispred_c,
    output logic [CORE_RET_N-1:0]             fe_head_res_ready_c,
    output logic [CORE_RET_N-1:0]             fe_head_unrec_misp_c,
    output logic [FE_PFIFO_CNT_W-1:0]         fe_pf_cnt_q,
    output logic [FE_PF_ENQ_CNT_W-1:0]        fe_pf_enq_n_c,
    output logic [FE_PFIFO_PTR_W-1:0]         fe_pf_head_q,
    output logic [CORE_ALLOC_N-1:0]           fe_pf_rd_taken_c,
    output logic [CORE_XLEN-1:0]              fe_pf_rd_target_c [0:CORE_ALLOC_N-1],
    output logic [FE_PFIFO_PTR_W-1:0]         fe_pf_tail_q,
    output logic [CORE_BOT_W-1:0]             fe_rob_bot_idx_q [0:CORE_ROB_N-1],
    output logic [CORE_ROB_N-1:0]             fe_rob_is_ctrl_q,
    output logic [CORE_XLEN-1:0]              fe_sras_mem_q [0:15],
    output logic                              fe_sras_ovf_q,
    output logic [4:0]                        fe_sras_sp_q,
    output logic [CORE_IDX_W-1:0]             fe_unckpt_misp_idx_q,
    output logic                              fe_unckpt_misp_valid_q,
    output logic [1:0]                        fus_inhibit_cnt_q,
    output logic [CORE_GRP_CNT_W-1:0]         fus_iq_push_count,
    output logic [CORE_GRP_CNT_W-1:0]         grp_cnt_q,
    output logic [31:0]                       grp_lane_bits_q [0:CORE_DECODE_W-1],
    output logic [CORE_DECODE_W-1:0]          grp_lane_fault_q,
    output logic [CORE_DECODE_W-1:0]          grp_lane_illegal_q,
    output logic [2:0]                        grp_lane_len_q [0:CORE_DECODE_W-1],
    output logic [CORE_XLEN-1:0]              grp_lane_pc_q [0:CORE_DECODE_W-1],
    output logic [CORE_DECODE_W-1:0]          grp_lane_pmp_q,
    output logic [4:0]                        grp_lane_xcause_q [0:CORE_DECODE_W-1],
    output mosaic_pkg::decode_ctl_t           iq_in_ctl [0:CORE_DECODE_W-1],
    output logic [2:0]                        iq_in_len [0:CORE_DECODE_W-1],
    output logic [CORE_XLEN-1:0]              iq_in_pc [0:CORE_DECODE_W-1],
    output logic                              iq_out_valid [0:CORE_ALLOC_N-1],
    output logic [CORE_POP_CNT_W-1:0]         iq_pop_count,
    output logic                              iq_push_ready_raw,
    output logic [31:0]                       o_fe_br_mispred_ctr,
    output logic [31:0]                       o_fe_br_total_ctr,
    output logic [31:0]                       o_fe_dual_push_ctr,
    output logic [31:0]                       o_fe_empty_cyc_ctr,
    output logic [31:0]                       o_fe_fbuf_hit_ctr,
    output logic [31:0]                       o_fe_fbuf_miss_ctr,
    output logic [31:0]                       o_fe_fus_ext_ctr,
    output logic [31:0]                       o_fe_lb_multibr_hit_ctr,
    output logic [31:0]                       qmap_iq_obs_bits [0:CORE_QMAP_OBS_N-1],
    output mosaic_pkg::decode_ctl_t           qmap_iq_obs_ctl [0:CORE_QMAP_OBS_N-1],
    output logic [2:0]                        qmap_iq_obs_len [0:CORE_QMAP_OBS_N-1],
    output logic [CORE_XLEN-1:0]              qmap_iq_obs_pc [0:CORE_QMAP_OBS_N-1],
    output logic                              qmap_iq_obs_valid [0:CORE_QMAP_OBS_N-1],
    output logic [CORE_POP_CNT_W-1:0]         r1_cnt_q,
    output logic                              r1_fire_c,
    output logic                              r1_valid_q [0:CORE_ALLOC_N-1],
    output logic                              r2_ready_c,
    output logic                              ren2_alloc_is_fp [0:CORE_REN_ALLOC_N-1],
    output logic [CORE_REN_ALLOC_N-1:0]       ren2_alloc_mv_en,
    output logic [CORE_REN_ALLOC_N*5-1:0]     ren2_alloc_mv_src,
    output logic [4:0]                        ren2_alloc_rd [0:CORE_REN_ALLOC_N-1],
    output logic [CORE_REN_ALLOC_N-1:0]       ren2_alloc_rd_ext,
    output logic                              ren2_alloc_req [0:CORE_REN_ALLOC_N-1],
    output logic [CORE_REN_ALLOC_N-1:0]       ren2_alloc_zero_idiom,
    output logic [CORE_BANK_W-1:0]            ren2_bias_bank [0:CORE_REN_ALLOC_N-1],
    output logic [CORE_REN_ALLOC_N*CORE_BR_CKPT_W-1:0] ren2_br_ckpt_id,
    output logic [CORE_REN_ALLOC_N-1:0]       ren2_br_ckpt_take,
    output logic [CORE_IGEN_W-1:0]            ren2_commit_gen [0:CORE_REN_RET_N-1],
    output logic                              ren2_commit_is_fp [0:CORE_REN_RET_N-1],
    output logic [4:0]                        ren2_commit_rd [0:CORE_REN_RET_N-1],
    output logic [CORE_REN_RET_N-1:0]         ren2_commit_rd_ext,
    output logic [CORE_REN_RET_N-1:0]         ren2_commit_swap_x2_e6_c,
    output logic [CORE_TAG_W-1:0]             ren2_commit_tag [0:CORE_REN_RET_N-1],
    output logic                              ren2_commit_valid [0:CORE_REN_RET_N-1],
    output logic [4:0]                        ren2_rs_addr [0:3*CORE_REN_ALLOC_N-1],
    output logic [3*CORE_REN_ALLOC_N-1:0]     ren2_rs_addr_ext,
    output logic                              ren2_rs_is_fp [0:3*CORE_REN_ALLOC_N-1],
    output logic [CORE_REN_ALLOC_N-1:0]       ren2_swap_x2_e6_c,
    output logic                              ren_alloc_accepted [0:CORE_ALLOC_N-1],
    output logic                              ren_alloc_exhausted [0:CORE_ALLOC_N-1],
    output logic                              ren_alloc_is_x0 [0:CORE_ALLOC_N-1],
    output logic                              ren_alloc_new_valid [0:CORE_ALLOC_N-1],
    output logic                              ren_alloc_squashed [0:CORE_ALLOC_N-1],
    output logic [CORE_IGEN_W-1:0]            ren_dst2_gen [0:CORE_ALLOC_N-1],
    output logic [CORE_TAG_W-1:0]             ren_dst2_tag [0:CORE_ALLOC_N-1],
    output logic [CORE_IGEN_W-1:0]            ren_new_gen [0:CORE_ALLOC_N-1],
    output logic [CORE_TAG_W-1:0]             ren_new_tag [0:CORE_ALLOC_N-1],
    output logic [CORE_TAG_W-1:0]             ren_new_tag_disp [0:CORE_ALLOC_N-1],
    output logic                              ren_rs_bypass [0:3*CORE_ALLOC_N-1],
    output logic [CORE_IGEN_W-1:0]            ren_rs_gen [0:3*CORE_ALLOC_N-1],
    output logic                              ren_rs_is_x0 [0:3*CORE_ALLOC_N-1],
    output logic [CORE_TAG_W-1:0]             ren_rs_tag [0:3*CORE_ALLOC_N-1],
    output logic                              ren_wb1_accepted,
    output logic                              ren_wb1_duplicate,
    output logic                              ren_wb1_stale,
    output logic                              ren_wb1_valid_to_ren,
    output logic                              ren_wb_accepted,
    output logic                              ren_wb_duplicate,
    output logic                              ren_wb_stale,
    output logic                              ren_wb_valid_to_ren,
    output logic [CORE_EWB_N-1:0]             ren_wbx_accepted,
    output logic [CORE_EWB_N-1:0]             ren_wbx_duplicate,
    output logic [CORE_EWB_N-1:0]             ren_wbx_stale,
    output logic [CORE_EWB_N-1:0]             ren_wbx_valid_to_ren,
    output logic [3:0]                        rob_alloc_num_uops_eff [0:CORE_ALLOC_N-1],
    output logic [CORE_TAG_W-1:0]             rob_alloc_tag_eff [0:CORE_ALLOC_N-1],
    output logic [CORE_ROB_N-1:0]             rob_mv_elim_q,
    output logic [CORE_ROB_N-1:0]             rob_zero_elim_q
);
  /* verilator lint_off UNUSEDPARAM */
  /* verilator lint_off PINCONNECTEMPTY */

  // Private internal signals moved from mosaic_core
  /* verilator lint_off UNUSEDSIGNAL */
  logic [CORE_BOT_W-1:0]             bot_alloc_id_c [0:CORE_ALLOC_N-1];
  logic [CORE_BR_CKPT_W-1:0]         bot_ckpt_id_q [0:CORE_BOT_N-1];
  logic [CORE_BOT_CNT_W-1:0]         bot_cnt_after_alloc_c;
  logic [CORE_BOT_N-1:0]             bot_has_ckpt_q;
  logic [CORE_BOT_W-1:0]             bot_head_after_ret_c;
  logic [CORE_BOT_W-1:0]             bot_tail_after_alloc_c;
  logic [BPU_UPDQ_PTR_W-1:0]         bpu_upd_tail_q;
  logic [CORE_XLEN-1:0]              br_ckpt_br_pc_q [0:CORE_BR_CKPT_N-1];
  logic [CORE_BR_CKPT_W-1:0]         br_ckpt_misp_cid_c;
  logic [CORE_IDX_W-1:0]             br_ckpt_rob_idx_q [0:CORE_BR_CKPT_N-1];
  logic [4:0]                        br_ckpt_sras_sp_q [0:CORE_BR_CKPT_N-1];
  logic [CORE_XLEN-1:0]              br_ckpt_sras_top_q [0:CORE_BR_CKPT_N-1];
  logic                              br_rec_block_c;
  logic [CORE_IGEN_W-1:0]            cas_q_alloc_gen_c;
  logic [CORE_TAG_W-1:0]             cas_q_alloc_tag_c;
  logic                              cas_q_any_retire_c;
  logic [CORE_IGEN_W-1:0]            cas_q_hi_gen_q;
  logic                              cas_q_hi_live_q;
  logic [4:0]                        cas_q_hi_rd_q;
  logic                              cas_q_hi_retire_c;
  logic [CORE_TAG_W-1:0]             cas_q_hi_tag_q;
  logic [CORE_XLEN-1:0]              cas_q_hi_wb_data_q;
  logic                              cas_q_stall_c;
  logic                              dbuf0_cas_q_c;
  logic                              dbuf0_cas_q_has_dst2_c;
  logic [CORE_ALLOC_N-1:0]           dbuf_is_cas_q_c;
  logic [CORE_IGEN_W-1:0]            dbuf_mv_gen_c [0:CORE_ALLOC_N-1];
  logic [4:0]                        dbuf_mv_src_c [0:CORE_ALLOC_N-1];
  logic [CORE_TAG_W-1:0]             dbuf_mv_tag_c [0:CORE_ALLOC_N-1];
  logic [CORE_XLEN-1:0]              fe_aras_mem_q [0:15];
  logic [4:0]                        fe_aras_sp_q;
  logic [31:0]                       fe_br_mispred_ctr_q;
  logic [31:0]                       fe_br_total_ctr_q;
  logic [31:0]                       fe_dual_push_ctr_q;
  logic [31:0]                       fe_empty_cyc_ctr_q;
  logic [31:0]                       fe_fbuf_hit_ctr_q;
  logic [31:0]                       fe_fbuf_miss_ctr_q;
  logic [31:0]                       fe_fus_ext_ctr_q;
  logic [3:0]                        fe_fus_ext_inc_c;
  logic                              fe_head0_mispred_c;
  logic [31:0]                       fe_lb_multibr_hit_ctr_q;
  logic [FE_PFIFO_CNT_W-1:0]         fe_pf_cnt_after_alloc_c;
  logic [63:0]                       fe_pf_ghr_hi_q [0:FE_PFIFO_N-1];
  logic [63:0]                       fe_pf_ghr_q [0:FE_PFIFO_N-1];
  logic [FE_PFIFO_PTR_W-1:0]         fe_pf_head_after_alloc_c;
  logic                              fe_pf_is_br_q [0:FE_PFIFO_N-1];
  logic                              fe_pf_is_cal_q [0:FE_PFIFO_N-1];
  logic                              fe_pf_is_jal_q [0:FE_PFIFO_N-1];
  logic                              fe_pf_is_jlr_q [0:FE_PFIFO_N-1];
  logic                              fe_pf_is_ret_q [0:FE_PFIFO_N-1];
  logic [2:0]                        fe_pf_len_q [0:FE_PFIFO_N-1];
  logic [FE_PFIFO_N-1:0]             fe_pf_pc_bit_q;
  logic [15:0]                       fe_pf_phr_q [0:FE_PFIFO_N-1];
  logic [4:0]                        fe_pf_sras_sp_q [0:FE_PFIFO_N-1];
  logic [CORE_XLEN-1:0]              fe_pf_sras_top_q [0:FE_PFIFO_N-1];
  logic                              fe_pf_taken_q [0:FE_PFIFO_N-1];
  logic [CORE_XLEN-1:0]              fe_pf_target_q [0:FE_PFIFO_N-1];
  logic [31:0]                       fus_iq_bits [0:CORE_DECODE_W-1];
  mosaic_pkg::decode_ctl_t           fus_iq_ctl [0:CORE_DECODE_W-1];
  logic [2:0]                        fus_iq_len [0:CORE_DECODE_W-1];
  logic [CORE_XLEN-1:0]              fus_iq_pc [0:CORE_DECODE_W-1];
  logic [31:0]                       iq_out_bits [0:CORE_ALLOC_N-1];
  mosaic_pkg::decode_ctl_t           iq_out_ctl [0:CORE_ALLOC_N-1];
  logic [CORE_ALLOC_N-1:0]           iq_out_is_swap_c;
  logic [2:0]                        iq_out_len [0:CORE_ALLOC_N-1];
  logic [CORE_XLEN-1:0]              iq_out_pc [0:CORE_ALLOC_N-1];
  logic [CORE_MBR_W-1:0]             mbr_alloc_id_c [0:CORE_ALLOC_N-1];
  logic [CORE_ALLOC_N-1:0]           mbr_alloc_take_c;
  logic [CORE_XLEN-1:0]              mbr_cmp_val_q [0:CORE_MBR_N-1];
  logic [CORE_XLEN-1:0]              mbr_fall_q [0:CORE_MBR_N-1];
  logic [2:0]                        mbr_funct_q [0:CORE_MBR_N-1];
  logic [CORE_IDX_W-1:0]             mbr_rob_idx_q [0:CORE_MBR_N-1];
  logic [CORE_MBR_N-1:0]             mbr_swap_q;
  logic [CORE_XLEN-1:0]              mbr_tgt_q [0:CORE_MBR_N-1];
  logic [CORE_MBR_CNT_W-1:0]         mbr_used_now_c;
  logic [CORE_MBR_N-1:0]             mbr_valid_q;
  logic                              r1_alloc_is_fp_c [0:CORE_ALLOC_N-1];
  logic [4:0]                        r1_alloc_rd_c [0:CORE_ALLOC_N-1];
  logic                              r1_alloc_rd_ext_c [0:CORE_ALLOC_N-1];
  logic                              r1_alloc_req_c [0:CORE_ALLOC_N-1];
  logic [CORE_BANK_W-1:0]            r1_bank_ptr_q;
  logic [CORE_BANK_W-1:0]            r1_bias_bank_c [0:CORE_ALLOC_N-1];
  logic [31:0]                       r1_bits_q [0:CORE_ALLOC_N-1];
  logic [CORE_POP_CNT_W-1:0]         r1_bot_cnt_q;
  logic                              r1_cas_q_has_dst2_c;
  mosaic_pkg::decode_ctl_t           r1_ctl_q [0:CORE_ALLOC_N-1];
  logic                              r1_is_special_q;
  logic [2:0]                        r1_len_q [0:CORE_ALLOC_N-1];
  logic [CORE_POP_CNT_W-1:0]         r1_mbr_cnt_q;
  logic [CORE_ALLOC_N-1:0]           r1_mv_elim_c;
  logic [CORE_ALLOC_N-1:0]           r1_mv_elim_q;
  logic [4:0]                        r1_mv_src_c [0:CORE_ALLOC_N-1];
  logic [4:0]                        r1_mv_src_q [0:CORE_ALLOC_N-1];
  logic [CORE_XLEN-1:0]              r1_pc_q [0:CORE_ALLOC_N-1];
  logic [4:0]                        r1_rs_addr_c [0:3*CORE_ALLOC_N-1];
  logic                              r1_rs_addr_ext_c [0:3*CORE_ALLOC_N-1];
  logic                              r1_rs_is_fp_c [0:3*CORE_ALLOC_N-1];
  logic [CORE_UVRF_FCNT_W-1:0]       r1_uv_cnt_q;
  logic [CORE_ALLOC_N-1:0]           r1_zero_elim_c;
  logic [CORE_ALLOC_N-1:0]           r1_zero_elim_q;
  logic [CORE_MBR_W-1:0]             rob_mbr_idx_q [0:CORE_ROB_N-1];
  logic [CORE_ROB_N-1:0]             rob_mem_br_v_q;
  /* verilator lint_on UNUSEDSIGNAL */


  // ---------------------------------------------------- the instruction queue
  // The group is presented to the queue in one cycle: all of its lanes are
  // pushed together, oldest first, and `dbuf_room` is the queue's answer for
  // that whole count -- not for one entry -- so a group can never be split
  // across a push boundary. The queue gives `purge` priority over a push in the
  // same cycle (the delivery is younger than the redirect that discards it), and
  // `grp_push` is already gated on `purge` and `hold`, so the two agree on which
  // cycle a delivery is accepted.
  assign dbuf_hold = wfi_halt;

  // The group register: deliveries the queue could not take yet. On a push the
  // whole prospective group (register lanes plus this cycle's delivery) leaves,
  // so the register empties; otherwise an accepted delivery is appended. A
  // redirect discards the register exactly as it purges the queue -- the
  // deliveries in it are younger than the redirect and are not architectural.
  always_ff @(posedge clk) begin
    if (rst || dbuf_purge || fe_fast_fetch_en_i) begin
      grp_cnt_q <= {CORE_GRP_CNT_W{1'b0}};
    end else if (grp_push_fire) begin
      grp_cnt_q <= {CORE_GRP_CNT_W{1'b0}};
    end else if (grp_take) begin
      grp_lane_pc_q[int'(grp_cnt_q)]      <= grp_in_pc;
      grp_lane_bits_q[int'(grp_cnt_q)]    <= grp_in_bits;
      grp_lane_len_q[int'(grp_cnt_q)]     <= grp_in_len;
      grp_lane_illegal_q[int'(grp_cnt_q)] <= grp_in_illegal;
      grp_lane_fault_q[int'(grp_cnt_q)]   <= grp_in_fault;
      grp_lane_pmp_q[int'(grp_cnt_q)]     <= grp_in_pmp;
      grp_lane_xcause_q[int'(grp_cnt_q)]  <= grp_in_xcause;
      grp_cnt_q <= grp_prov_cnt;
    end
  end

  // Wave 10D-4 + Wave 11C: Pre-u_iqueue 2-to-1 Macro-Op Fuser (W1 MCU + W4..W10)
  // Patterns (each individually gated by fe_policy_eff_c):
  //   1 [0]: lui + addi/addiw  (dead intermediate rd)
  //   2 [1]: auipc + addi      (dead intermediate rd)
  //   3 [2]: auipc + ld        (dead intermediate rd; trap de-fusion replay on fault)
  //   4 [3]: sh{1,2,3}add + ld (dead intermediate rd; trap de-fusion replay on fault)
  //   5 [4,8]: alu_op + br     (zero-carry beq/bne/blt/bge/bltu/bgeu vs x0, beq/bne vs rs3,
  //                             and carry-free ALU + blt/bge/bltu/bgeu vs rs3)
  //   6 [5]: slli{1,2,3} + add (dead intermediate rd -> ALU_SH{1,2,3}ADD)
  //   7 [6]: sh{1,2,3}add + st (3-src store + PRF writeback of rd0; trap de-fusion replay)
  //   8 [7]: addi + ld / st    (dead rd0 for ld; base+imm0 PRF writeback + trap de-fusion for st)
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic fus_imm12_alu_ok_fn(input mosaic_pkg::decode_ctl_t c);
    logic op_ok_v;
    op_ok_v = (c.alu_op == mosaic_pkg::ALU_ADD)    || (c.alu_op == mosaic_pkg::ALU_ADDW)   ||
              (c.alu_op == mosaic_pkg::ALU_AND)    || (c.alu_op == mosaic_pkg::ALU_OR)     ||
              (c.alu_op == mosaic_pkg::ALU_XOR)    || (c.alu_op == mosaic_pkg::ALU_SLL)    ||
              (c.alu_op == mosaic_pkg::ALU_SRL)    || (c.alu_op == mosaic_pkg::ALU_SRA)    ||
              (c.alu_op == mosaic_pkg::ALU_SLLW)   || (c.alu_op == mosaic_pkg::ALU_SRLW)   ||
              (c.alu_op == mosaic_pkg::ALU_SRAW)   || (c.alu_op == mosaic_pkg::ALU_SLT)    ||
              (c.alu_op == mosaic_pkg::ALU_SLTU)   || (c.alu_op == mosaic_pkg::ALU_SEXT_B) ||
              (c.alu_op == mosaic_pkg::ALU_SEXT_H) || (c.alu_op == mosaic_pkg::ALU_ZEXT_H);
    fus_imm12_alu_ok_fn = c.uses_alu && !c.uses_rs2 && !c.is_auipc && op_ok_v &&
                          (c.mem_kind == mosaic_pkg::MEM_NONE) &&
                          !c.is_branch && !c.is_jal && !c.is_jalr &&
                          c.reg_write && (c.rd != 5'd0) &&
                          (!c.uses_imm || (c.imm == {{52{c.imm[11]}}, c.imm[11:0]}));
  endfunction

  function automatic logic fus_alu2_cfree_fn(input mosaic_pkg::alu_op_e op);
    fus_alu2_cfree_fn = (op == mosaic_pkg::ALU_AND)    || (op == mosaic_pkg::ALU_OR)     ||
                        (op == mosaic_pkg::ALU_XOR)    || (op == mosaic_pkg::ALU_ANDN)   ||
                        (op == mosaic_pkg::ALU_ORN)    || (op == mosaic_pkg::ALU_XNOR)   ||
                        (op == mosaic_pkg::ALU_SLL)    || (op == mosaic_pkg::ALU_SRL)    ||
                        (op == mosaic_pkg::ALU_SRA)    || (op == mosaic_pkg::ALU_SLLW)   ||
                        (op == mosaic_pkg::ALU_SRLW)   || (op == mosaic_pkg::ALU_SRAW)   ||
                        (op == mosaic_pkg::ALU_SEXT_B) || (op == mosaic_pkg::ALU_SEXT_H) ||
                        (op == mosaic_pkg::ALU_ZEXT_H);
  endfunction

  function automatic logic fus_alu2_op_ok_fn(input mosaic_pkg::decode_ctl_t c);
    logic is_heavy_v;
    is_heavy_v = (c.alu_op == mosaic_pkg::ALU_CLZ)   || (c.alu_op == mosaic_pkg::ALU_CTZ)   ||
                 (c.alu_op == mosaic_pkg::ALU_CPOP)  || (c.alu_op == mosaic_pkg::ALU_CLZW)  ||
                 (c.alu_op == mosaic_pkg::ALU_CTZW)  || (c.alu_op == mosaic_pkg::ALU_CPOPW) ||
                 (c.alu_op == mosaic_pkg::ALU_ORC_B) || (c.alu_op == mosaic_pkg::ALU_REV8)  ||
                 (c.alu_op == mosaic_pkg::ALU_PASSB);
    fus_alu2_op_ok_fn = c.uses_alu && !c.is_auipc && !is_heavy_v &&
                        (c.mem_kind == mosaic_pkg::MEM_NONE) &&
                        !c.is_branch && !c.is_jal && !c.is_jalr &&
                        c.reg_write && (c.rd != 5'd0) &&
                        (!c.uses_imm || (c.imm == {{52{c.imm[11]}}, c.imm[11:0]}));
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // Wave 21 Track 21-A: Two-phase parallel pre-IQ macro-op fuser
  // Phase 1 pre-matches all (FE_PREFUS_W-1) adjacent pairs in parallel with
  // shared adders/predicates; Phase 2 runs a lightweight 1-bit greedy scan and
  // bounded-fanin output compaction (1:1..4:1 per lane on W4), removing the
  // 8-stage serial 300b decode_ctl_t dependency chain with 100% bit-exact fusion.
  localparam int unsigned FUS_PAIR_N = (FE_PREFUS_W > 1) ? (FE_PREFUS_W - 1) : 1;

  always_comb begin : pre_iq_fuser_comb
    logic                       skip_next_v;
    int unsigned                out_n_v;
    logic                       allow_fus_v;
    logic [FUS_PAIR_N-1:0]      pair_ok_v;
    logic [FUS_PAIR_N-1:0]      pair_ext_v;
    mosaic_pkg::decode_ctl_t    pair_ctl_v [0:FUS_PAIR_N-1];
    logic [2:0]                 pair_len_v [0:FUS_PAIR_N-1];
    logic [CORE_XLEN-1:0]       pair_pc_v  [0:FUS_PAIR_N-1];
    logic [31:0]                pair_bits_v[0:FUS_PAIR_N-1];
    logic [CORE_XLEN-1:0]       in_pc_v    [0:FE_PREFUS_W-1];
    mosaic_pkg::decode_ctl_t    in_ctl_v   [0:FE_PREFUS_W-1];
    logic [2:0]                 in_len_v   [0:FE_PREFUS_W-1];
    logic [31:0]                in_bits_v  [0:FE_PREFUS_W-1];
    logic [FE_PREFUS_W-1:0]     in_fault_v, in_pmp_v, in_ill_v;
    int unsigned                in_cnt_v;
    logic                       cvm_pair_ok_v;
    logic [FE_PREFUS_IDX_W-1:0] out_src_idx_v [0:CORE_DECODE_W-1];
    logic [CORE_DECODE_W-1:0]   out_is_fus_v;
    int unsigned                raw_lim_v, consumed_n_v;
    logic [FE_PREFUS_IDX_W-1:0] last_raw_v, last_c_v, si_v;
    logic                       take_fus_v, take_ext_v;
    mosaic_pkg::decode_ctl_t    a_c, b_c, f_c;
    logic                       can_pair_base_v, can_pair_v, can_pair_ld_v, can_pair_st_v, can_pair_mul_v;
    logic                       do_fus_v, is_ext_fus_v;
    logic [2:0]                 f_len_v;
    logic [63:0]                imm_sum_v, pc_imm_sum_v, p10_imm_v;
    logic                       a_sh_uw_v, a_is_shadd_v, a_imm12_ok_v, a_is_addi_v;
    logic [1:0]                 a_shamt_v;
    logic                       b_not_j_v, b_is_int_ld_v, b_is_int_st_v;
    logic                       b_rs1_eq_ard_v, b_rs2_eq_ard_v, b_rd_eq_ard_v;
    logic                       is_eq_ne_v, is_lt_ge_v, is_ltu_geu_v, cmp_free_v;
    logic                       cmp_x0_v, cmp_r3_v, swap_v;
    logic [4:0]                 r3_v;
    logic                       stbr_ok_v, stbr_use_s3_v;
    logic [1:0]                 stbr_s1_sel_v, stbr_s2_sel_v;
    logic [4:0]                 stbr_s3_reg_v;
    logic                       a2_ok_v, a2_dep1_v, a2_dep2_v, a2_u1_v, a2_u2_v, a2_u3_v;
    logic [1:0]                 a2_s1_sel_v, a2_s2_sel_v;
    logic [4:0]                 a2_r1_v, a2_r2_v, a2_r3_v;
    logic [11:0]                a2_imm12_v;
    skip_next_v           = 1'b0;
    out_n_v               = 0;
    raw_lim_v             = 0;
    consumed_n_v          = 0;
    last_raw_v            = {FE_PREFUS_IDX_W{1'b0}};
    last_c_v              = {FE_PREFUS_IDX_W{1'b0}};
    si_v                  = {FE_PREFUS_IDX_W{1'b0}};
    take_fus_v            = 1'b0;
    take_ext_v            = 1'b0;
    a_c                   = '0;
    b_c                   = '0;
    f_c                   = '0;
    can_pair_base_v       = 1'b0;
    can_pair_v            = 1'b0;
    can_pair_ld_v         = 1'b0;
    can_pair_st_v         = 1'b0;
    can_pair_mul_v        = 1'b0;
    do_fus_v              = 1'b0;
    is_ext_fus_v          = 1'b0;
    f_len_v               = 3'd4;
    imm_sum_v             = 64'd0;
    pc_imm_sum_v          = 64'd0;
    p10_imm_v             = 64'd0;
    a_sh_uw_v             = 1'b0;
    a_is_shadd_v          = 1'b0;
    a_imm12_ok_v          = 1'b0;
    a_is_addi_v           = 1'b0;
    a_shamt_v             = 2'd0;
    b_not_j_v             = 1'b0;
    b_is_int_ld_v         = 1'b0;
    b_is_int_st_v         = 1'b0;
    b_rs1_eq_ard_v        = 1'b0;
    b_rs2_eq_ard_v        = 1'b0;
    b_rd_eq_ard_v         = 1'b0;
    is_eq_ne_v            = 1'b0;
    is_lt_ge_v            = 1'b0;
    is_ltu_geu_v          = 1'b0;
    cmp_free_v            = 1'b0;
    cmp_x0_v              = 1'b0;
    cmp_r3_v              = 1'b0;
    swap_v                = 1'b0;
    r3_v                  = 5'd0;
    stbr_ok_v             = 1'b0;
    stbr_use_s3_v         = 1'b0;
    stbr_s1_sel_v         = 2'd0;
    stbr_s2_sel_v         = 2'd0;
    stbr_s3_reg_v         = 5'd0;
    a2_ok_v               = 1'b0;
    a2_dep1_v             = 1'b0;
    a2_dep2_v             = 1'b0;
    a2_u1_v               = 1'b0;
    a2_u2_v               = 1'b0;
    a2_u3_v               = 1'b0;
    a2_s1_sel_v           = 2'd0;
    a2_s2_sel_v           = 2'd0;
    a2_r1_v               = 5'd0;
    a2_r2_v               = 5'd0;
    a2_r3_v               = 5'd0;
    a2_imm12_v            = 12'd0;
    pair_ok_v             = {FUS_PAIR_N{1'b0}};
    pair_ext_v            = {FUS_PAIR_N{1'b0}};
    for (int unsigned p = 0; p < FUS_PAIR_N; p++) begin
      pair_ctl_v[p]  = '0;
      pair_len_v[p]  = 3'd4;
      pair_pc_v[p]   = {CORE_XLEN{1'b0}};
      pair_bits_v[p] = 32'd0;
    end
    for (int unsigned fi = 0; fi < FE_PREFUS_W; fi++) begin
      if (cvm_fus_en_c && (fi < CORE_DECODE_W)) begin
        in_pc_v[fi]    = eff_chimera_inj_pc_c[fi*CORE_XLEN +: CORE_XLEN];
        in_ctl_v[fi]   = mosaic_pkg::decode_ctl_t'(eff_chimera_inj_ctl_c[fi*CORE_CTL_BITS +: CORE_CTL_BITS]);
        in_len_v[fi]   = eff_chimera_inj_len_c[fi*3 +: 3];
        in_bits_v[fi]  = eff_chimera_inj_bits_c[fi*32 +: 32];
        in_fault_v[fi] = 1'b0;
        in_pmp_v[fi]   = 1'b0;
        in_ill_v[fi]   = in_ctl_v[fi].illegal;
      end else begin
        in_pc_v[fi]    = grp_lane_pc[fi];
        in_ctl_v[fi]   = grp_ctl[fi];
        in_len_v[fi]   = grp_lane_len[fi];
        in_bits_v[fi]  = grp_lane_bits[fi];
        in_fault_v[fi] = grp_lane_fault[fi];
        in_pmp_v[fi]   = grp_lane_pmp[fi];
        in_ill_v[fi]   = grp_lane_illegal[fi];
      end
    end
    in_cnt_v              = cvm_fus_en_c ? int'(eff_chimera_inj_count_c)
                          : (v31_s0_hk_trim_valid_c ? int'(v31_s0_hk_trim_cnt_c)
                          : ((v31_s0_hook_en_w && (int'(fe_pkt_push_count_c) > 4)) ? 4
                                                                                    : int'(fe_pkt_push_count_c)));
    cvm_pair_ok_v         = 1'b0;
    out_is_fus_v          = {CORE_DECODE_W{1'b0}};
    for (int unsigned k = 0; k < CORE_DECODE_W; k++) begin
      out_src_idx_v[k] = {FE_PREFUS_IDX_W{1'b0}};
    end
    fe_fus_ext_inc_c      = 4'd0;
    fus_iq_push_count     = {CORE_GRP_CNT_W{1'b0}};
    fe_consumed_raw_cnt_c = v31_s0_hk_trim_valid_c ? v31_s0_hk_trim_cnt_c : fe_pkt_push_count_c;
    fe_eff_next_pc_c      = fe_pkt_next_pc_c;
    for (int unsigned k = 0; k < CORE_DECODE_W; k++) begin
      fus_iq_pc[k]   = in_pc_v[k];
      fus_iq_ctl[k]  = in_ctl_v[k];
      fus_iq_len[k]  = in_len_v[k];
      fus_iq_bits[k] = in_bits_v[k];
    end
    allow_fus_v = CORE_FUSION_2TO1 && fe_fast_fetch_en_i && (fus_inhibit_cnt_q == 2'd0) &&
                  (|fe_policy_eff_c[8:0]) &&
                  (cvm_fus_en_c ||
                   (!cvm_active_c && !eff_chimera_inj_en_c &&
                    !(ENABLE_AUX6_RENAME && csr_scfg_chimera[1])));

    if (!fe_fast_fetch_en_i) begin
      fus_iq_push_count = grp_prov_cnt;
    end else if (!allow_fus_v) begin
      if (cvm_fus_en_c) begin
        fus_iq_push_count = eff_chimera_inj_count_c;
      end else if ((FE_PREFUS_W > CORE_DECODE_W) || v31_s0_hk_trim_valid_c) begin
        // Peek-N without fusion OR Slot-0 Hook CAM prefix trim: clamp cleanly to [0..raw_lim_v-1]
        raw_lim_v = (in_cnt_v < int'(CORE_DECODE_W)) ? in_cnt_v : int'(CORE_DECODE_W);
        fus_iq_push_count     = CORE_GRP_CNT_W'(raw_lim_v);
        fe_consumed_raw_cnt_c = FE_PREFUS_CNT_W'(raw_lim_v);
        last_raw_v            = (raw_lim_v > 0) ? FE_PREFUS_IDX_W'(raw_lim_v - 1) : {FE_PREFUS_IDX_W{1'b0}};
        /* verilator lint_off CMPCONST */
        if ((raw_lim_v > 0) && (raw_lim_v < int'(fe_pkt_push_count_c)) &&
            !fe_pkt_pmp_c[last_raw_v] && !fe_pkt_fault_c[last_raw_v]) begin
        /* verilator lint_on CMPCONST */
          fe_eff_next_pc_c = (fe_pkt_push_is_ctrl[last_raw_v] && fe_pkt_push_pred_taken[last_raw_v])
                           ? fe_pkt_push_pred_target[last_raw_v]
                           : fe_pkt_push_link_pc[last_raw_v];
        end
      end else begin
        fus_iq_push_count = CORE_GRP_CNT_W'(fe_pkt_push_count_c);
      end
    end else begin
      // Phase 1: Parallel per-pair candidate matching across i = 0 .. FE_PREFUS_W - 2
      for (int unsigned i = 0; (i + 1) < FE_PREFUS_W; i++) begin : g_fus_pair
        a_c          = in_ctl_v[i];
        b_c          = in_ctl_v[i + 1];
        f_c          = a_c;
        f_len_v      = in_len_v[i];
        do_fus_v     = 1'b0;
        is_ext_fus_v = 1'b0;

        // Shared pair arithmetic & predicates (replaces 5x 64b adders & repeated comparators)
        imm_sum_v      = a_c.imm + b_c.imm;
        pc_imm_sum_v   = in_pc_v[i] + imm_sum_v;
        p10_imm_v      = imm_sum_v - CORE_XLEN'(in_len_v[i]) -
                         {{(CORE_XLEN-1){1'b0}}, (in_pc_v[i][0] ^ imm_sum_v[0])};
        a_sh_uw_v      = (a_c.alu_op == mosaic_pkg::ALU_SH1ADD_UW) ||
                         (a_c.alu_op == mosaic_pkg::ALU_SH2ADD_UW) ||
                         (a_c.alu_op == mosaic_pkg::ALU_SH3ADD_UW);
        a_is_shadd_v   = a_c.uses_alu && a_c.uses_rs1 && a_c.uses_rs2 && !a_c.uses_imm &&
                         ((a_c.alu_op == mosaic_pkg::ALU_SH1ADD) ||
                          (a_c.alu_op == mosaic_pkg::ALU_SH2ADD) ||
                          (a_c.alu_op == mosaic_pkg::ALU_SH3ADD) || a_sh_uw_v);
        a_shamt_v      = ((a_c.alu_op == mosaic_pkg::ALU_SH1ADD) ||
                          (a_c.alu_op == mosaic_pkg::ALU_SH1ADD_UW)) ? 2'd1
                       : (((a_c.alu_op == mosaic_pkg::ALU_SH2ADD) ||
                           (a_c.alu_op == mosaic_pkg::ALU_SH2ADD_UW)) ? 2'd2 : 2'd3);
        a_imm12_ok_v   = (a_c.imm == {{52{a_c.imm[11]}}, a_c.imm[11:0]});
        a_is_addi_v    = a_c.uses_alu && (a_c.alu_op == mosaic_pkg::ALU_ADD) &&
                         a_c.uses_rs1 && !a_c.uses_rs2 && a_c.uses_imm && !a_c.is_auipc;
        b_not_j_v      = !b_c.is_jal && !b_c.is_jalr;
        b_is_int_ld_v  = (b_c.mem_kind == mosaic_pkg::MEM_LOAD) &&
                         !b_c.fp_dst_fp && !b_c.is_lr && !b_c.is_sc && !b_c.mem_size[2] &&
                         b_c.uses_rs1 && b_c.reg_write;
        b_is_int_st_v  = (b_c.mem_kind == mosaic_pkg::MEM_STORE) &&
                         !b_c.fp_src2_fp && !b_c.is_sc && !b_c.mem_size[2] &&
                         b_c.uses_rs1 && b_c.uses_rs2;
        b_rs1_eq_ard_v = (b_c.rs1 == a_c.rd);
        b_rs2_eq_ard_v = (b_c.rs2 == a_c.rd);
        b_rd_eq_ard_v  = (b_c.rd  == a_c.rd);

        is_eq_ne_v     = 1'b0;
        is_lt_ge_v     = 1'b0;
        is_ltu_geu_v   = 1'b0;
        cmp_free_v     = 1'b0;
        cmp_x0_v       = 1'b0;
        cmp_r3_v       = 1'b0;
        swap_v         = 1'b0;
        r3_v           = 5'd0;
        stbr_ok_v      = 1'b0;
        stbr_use_s3_v  = 1'b0;
        stbr_s1_sel_v  = 2'd0;
        stbr_s2_sel_v  = 2'd0;
        stbr_s3_reg_v  = 5'd0;
        a2_ok_v        = 1'b0;
        a2_dep1_v      = 1'b0;
        a2_dep2_v      = 1'b0;
        a2_u1_v        = 1'b0;
        a2_u2_v        = 1'b0;
        a2_u3_v        = 1'b0;
        a2_s1_sel_v    = 2'd0;
        a2_s2_sel_v    = 2'd0;
        a2_r1_v        = 5'd0;
        a2_r2_v        = 5'd0;
        a2_r3_v        = 5'd0;
        a2_imm12_v     = 12'd0;

        // P0-7A: Strict same-guest-PC intra-macro non-branch fusion under Chimera (exact sepc on faults & IRQs)
        cvm_pair_ok_v   = !cvm_fus_en_c ||
                          ((in_bits_v[i][31:16] == 16'h4348) && (in_bits_v[i + 1][31:16] == 16'h4348) &&
                           (in_bits_v[i][15:10] == 6'd0) && (in_bits_v[i + 1][15:10] == 6'd0) &&
                           (in_pc_v[i] == in_pc_v[i + 1]) &&
                           !in_bits_v[i][9] && !in_bits_v[i + 1][8] &&
                           (((a_c.mem_kind == mosaic_pkg::MEM_NONE) && (b_c.mem_kind == mosaic_pkg::MEM_NONE)) ||
                            (in_bits_v[i][8] && (i == 0) && !cvm_fus_no_mem_w)) &&
                           !b_c.is_branch && !b_c.is_jal && !b_c.is_jalr);
        can_pair_base_v = ((i + 1) < in_cnt_v) && cvm_pair_ok_v &&
                          !in_fault_v[i] && !in_pmp_v[i] && !in_ill_v[i] &&
                          !in_fault_v[i + 1] && !in_pmp_v[i + 1] && !in_ill_v[i + 1] &&
                          a_c.valid && !a_c.illegal && b_c.valid && !b_c.illegal &&
                          !a_c.is_system && !a_c.is_miscmem && !a_c.is_fp && !a_c.is_vec &&
                          !a_c.is_branch && !a_c.is_jal && !a_c.is_jalr &&
                          !a_c.amo_aq && !a_c.amo_rl &&
                          !b_c.is_system && !b_c.is_miscmem && !b_c.is_fp && !b_c.is_vec &&
                          !b_c.is_muldiv && !b_c.amo_aq && !b_c.amo_rl &&
                          !a_c.is_fused && !b_c.is_fused &&
                          !(a_c.uses_alu && (a_c.branch_funct != 3'd0)) &&
                          !(b_c.uses_alu && !b_c.is_branch && !b_c.is_jal && !b_c.is_jalr &&
                            (b_c.branch_funct != 3'd0)) &&
                          !(CORE_W4_CHIMERA && ((in_bits_v[i][6:0] == 7'b0001011) ||
                                                (in_bits_v[i + 1][6:0] == 7'b0001011)));
        can_pair_v     = can_pair_base_v && !a_c.is_muldiv && (a_c.mem_kind == mosaic_pkg::MEM_NONE) &&
                         a_c.reg_write && (a_c.rd != 5'd0);
        can_pair_ld_v  = can_pair_base_v && !a_c.is_muldiv && (a_c.mem_kind == mosaic_pkg::MEM_LOAD) &&
                         !a_c.fp_dst_fp && !a_c.is_lr && !a_c.is_sc && !a_c.mem_size[2] &&
                         a_c.uses_rs1 && a_c.reg_write && (a_c.rd != 5'd0);
        can_pair_st_v  = can_pair_base_v && !a_c.is_muldiv && (a_c.mem_kind == mosaic_pkg::MEM_STORE) &&
                         !a_c.fp_src2_fp && !a_c.is_sc && !a_c.mem_size[2] &&
                         a_c.uses_rs1 && a_c.uses_rs2;
        can_pair_mul_v = can_pair_base_v && a_c.is_muldiv && (a_c.md_op == mosaic_pkg::MD_MUL) &&
                         a_c.reg_write && (a_c.rd != 5'd0);

        if (can_pair_v) begin
          // Pattern 1: lui + addi/addiw (dead intermediate rd)
          if (fe_policy_eff_c[0] && b_not_j_v &&
              a_c.uses_alu && (a_c.alu_op == mosaic_pkg::ALU_PASSB) &&
              (!a_c.uses_rs1 || (cvm_fus_en_c && (a_c.rs1 == 5'd0))) && !a_c.uses_rs2 && a_c.uses_imm && !a_c.is_auipc &&
              b_c.uses_alu && ((b_c.alu_op == mosaic_pkg::ALU_ADD) || (b_c.alu_op == mosaic_pkg::ALU_ADDW)) &&
              b_c.uses_rs1 && !b_c.uses_rs2 && b_c.uses_imm && !b_c.is_auipc &&
              (b_c.mem_kind == mosaic_pkg::MEM_NONE) && !b_c.is_branch &&
              b_c.reg_write && b_rs1_eq_ard_v && b_rd_eq_ard_v) begin
            f_c              = a_c;
            f_c.imm          = (b_c.alu_op == mosaic_pkg::ALU_ADDW)
                             ? {{32{imm_sum_v[31]}}, imm_sum_v[31:0]} : imm_sum_v;
            f_c.is_fused     = 1'b1;
            f_c.fus_kind     = 5'd1;
            f_c.fus_len0     = in_len_v[i];
            do_fus_v         = 1'b1;
          // Pattern 2: auipc + addi (dead intermediate rd)
          end else if (fe_policy_eff_c[1] && b_not_j_v &&
                       a_c.is_auipc &&
                       b_c.uses_alu && (b_c.alu_op == mosaic_pkg::ALU_ADD) &&
                       b_c.uses_rs1 && !b_c.uses_rs2 && b_c.uses_imm && !b_c.is_auipc &&
                       (b_c.mem_kind == mosaic_pkg::MEM_NONE) && !b_c.is_branch &&
                       b_c.reg_write && b_rs1_eq_ard_v && b_rd_eq_ard_v) begin
            f_c              = a_c;
            f_c.is_auipc     = 1'b0;
            f_c.alu_op       = mosaic_pkg::ALU_PASSB;
            f_c.uses_rs1     = 1'b0;
            f_c.uses_rs2     = 1'b0;
            f_c.uses_imm     = 1'b1;
            f_c.imm          = pc_imm_sum_v;
            f_c.is_fused     = 1'b1;
            f_c.fus_kind     = 5'd2;
            f_c.fus_len0     = in_len_v[i];
            do_fus_v         = 1'b1;
          // Pattern 10 (Wave 12B): auipc + jalr rd, imm(rd) (direct far call/jump folding, dead intermediate rd)
          end else if (fe_policy_eff_c[1] && !cfi_lpe_en_eff_c && !cvm_fus_en_c &&
                       a_c.is_auipc && b_c.is_jalr &&
                       b_rs1_eq_ard_v && b_rd_eq_ard_v) begin
            f_c              = b_c;
            f_c.is_jal       = 1'b1;
            f_c.is_jalr      = 1'b0;
            f_c.uses_rs1     = 1'b0;
            f_c.rs1          = 5'd0;
            f_c.imm          = p10_imm_v;
            f_c.is_fused     = 1'b1;
            f_c.fus_kind     = 5'd10;
            f_c.fus_len0     = in_len_v[i];
            f_len_v          = in_len_v[i + 1];
            do_fus_v         = 1'b1;
            is_ext_fus_v     = 1'b1;
          // Pattern 3: auipc + scalar int load (dead intermediate rd; trap de-fusion)
          end else if (fe_policy_eff_c[2] && b_not_j_v &&
                       a_c.is_auipc && b_is_int_ld_v &&
                       b_rs1_eq_ard_v && b_rd_eq_ard_v) begin
            f_c              = b_c;
            f_c.is_auipc     = 1'b1;
            f_c.uses_rs1     = 1'b0;
            f_c.rs1          = 5'd0;
            f_c.is_fused     = 1'b1;
            f_c.fus_kind     = 5'd3;
            f_c.fus_len0     = in_len_v[i];
            f_c.fus_aux_imm  = a_c.imm[31:12];
            do_fus_v         = 1'b1;
          // Pattern 4/4b: sh{1,2,3}add{.uw} + scalar int load (dead intermediate rd; trap de-fusion)
          end else if (fe_policy_eff_c[3] && b_not_j_v &&
                       a_is_shadd_v && b_is_int_ld_v &&
                       b_rs1_eq_ard_v && b_rd_eq_ard_v) begin
            f_c              = b_c;
            f_c.uses_rs1     = 1'b1;
            f_c.rs1          = a_c.rs1;
            f_c.uses_rs2     = 1'b1;
            f_c.rs2          = a_c.rs2;
            f_c.is_fused     = 1'b1;
            f_c.fus_kind     = 5'd4;
            f_c.fus_shamt    = a_shamt_v;
            f_c.fus_sh_uw    = a_sh_uw_v;
            f_c.fus_len0     = in_len_v[i];
            do_fus_v         = 1'b1;
          // Pattern 16a (Wave 12C-2): Dual-Dest sh{1,2,3}add{.uw} + scalar int load (live rd2 != b.rd; trap de-fusion)
          end else if (CORE_DUAL_DST && fe_policy_eff_c[3] && b_not_j_v &&
                       a_is_shadd_v && b_is_int_ld_v && (b_c.rd != 5'd0) &&
                       b_rs1_eq_ard_v && !b_rd_eq_ard_v) begin
            f_c              = b_c;
            f_c.uses_rs1     = 1'b1;
            f_c.rs1          = a_c.rs1;
            f_c.uses_rs2     = 1'b1;
            f_c.rs2          = a_c.rs2;
            f_c.is_fused     = 1'b1;
            f_c.fus_kind     = 5'd16;
            f_c.fus_shamt    = a_shamt_v;
            f_c.fus_sh_uw    = a_sh_uw_v;
            f_c.fus_dst2_v   = 1'b1;
            f_c.fus_rd2      = a_c.rd;
            f_c.fus_len0     = in_len_v[i];
            do_fus_v         = 1'b1;
            is_ext_fus_v     = 1'b1;
          // Pattern 6 (Wave 11C): slli{1,2,3} + add (incl. c.slli + c.add; dead rd0 -> sh{1,2,3}add)
          end else if (fe_policy_eff_c[5] && b_not_j_v &&
                       a_c.uses_alu && (a_c.alu_op == mosaic_pkg::ALU_SLL) &&
                       a_c.uses_rs1 && !a_c.uses_rs2 && a_c.uses_imm && !a_c.is_auipc &&
                       ((a_c.imm[5:0] == 6'd1) || (a_c.imm[5:0] == 6'd2) || (a_c.imm[5:0] == 6'd3)) &&
                       b_c.uses_alu && (b_c.alu_op == mosaic_pkg::ALU_ADD) &&
                       b_c.uses_rs1 && b_c.uses_rs2 && !b_c.uses_imm && !b_c.is_auipc &&
                       (b_c.mem_kind == mosaic_pkg::MEM_NONE) && !b_c.is_branch &&
                       b_c.reg_write && b_rd_eq_ard_v &&
                       ((b_rs1_eq_ard_v && !b_rs2_eq_ard_v) ||
                        (b_rs2_eq_ard_v && !b_rs1_eq_ard_v))) begin
            f_c              = b_c;
            f_c.alu_op       = (a_c.imm[1:0] == 2'd1) ? mosaic_pkg::ALU_SH1ADD
                             : ((a_c.imm[1:0] == 2'd2) ? mosaic_pkg::ALU_SH2ADD
                                                       : mosaic_pkg::ALU_SH3ADD);
`ifdef MOSAIC_FUS2_MUTANT_SLLI_ADD_SWAP
            // NEGATIVE CONTROL: swap index and base so base gets shifted instead of index
            f_c.rs1          = b_rs1_eq_ard_v ? b_c.rs2 : b_c.rs1;
            f_c.rs2          = a_c.rs1;
`else
            f_c.rs1          = a_c.rs1;
            f_c.rs2          = b_rs1_eq_ard_v ? b_c.rs2 : b_c.rs1;
`endif
            f_c.uses_rs1     = 1'b1;
            f_c.uses_rs2     = 1'b1;
            f_c.is_fused     = 1'b1;
            f_c.fus_kind     = 5'd6;
            f_c.fus_len0     = in_len_v[i];
            do_fus_v         = 1'b1;
            is_ext_fus_v     = 1'b1;
          // Pattern 7/7b (Wave 11C/12C): sh{1,2,3}add{.uw} + scalar int store (3-src + PRF rd0 WB + trap de-fusion)
          end else if (fe_policy_eff_c[6] && b_not_j_v &&
                       a_is_shadd_v && b_is_int_st_v &&
                       b_rs1_eq_ard_v && !b_rs2_eq_ard_v) begin
            f_c              = b_c;
            f_c.uses_rs1     = 1'b1;
            f_c.rs1          = a_c.rs1;
            f_c.uses_rs2     = 1'b1;
            f_c.rs2          = a_c.rs2;
            f_c.uses_rs3     = 1'b1;
            f_c.rs3          = b_c.rs2;
            f_c.reg_write    = 1'b1;
            f_c.rd           = a_c.rd;
            f_c.is_fused     = 1'b1;
            f_c.fus_kind     = 5'd7;
            f_c.fus_shamt    = a_shamt_v;
            f_c.fus_sh_uw    = a_sh_uw_v;
            f_c.fus_len0     = in_len_v[i];
            do_fus_v         = 1'b1;
            is_ext_fus_v     = 1'b1;
          // Pattern 8a (Wave 11C): addi + scalar int load (dead rd0; 64-bit imm fold + trap de-fusion)
          end else if (fe_policy_eff_c[7] && b_not_j_v &&
                       a_is_addi_v && b_is_int_ld_v &&
                       b_rs1_eq_ard_v && b_rd_eq_ard_v) begin
            f_c              = b_c;
            f_c.uses_rs1     = 1'b1;
            f_c.rs1          = a_c.rs1;
            f_c.imm          = imm_sum_v;
            f_c.is_fused     = 1'b1;
            f_c.fus_kind     = 5'd8;
            f_c.fus_len0     = in_len_v[i];
            do_fus_v         = 1'b1;
            is_ext_fus_v     = 1'b1;
          // Pattern 16b (Wave 12C-2): Dual-Dest c.mv/addi + scalar int load (narrow W1/W1.5/W2; preserves mem_ins2 on 4-wide W4-MCU)
          end else if (CORE_DUAL_DST && (CORE_ALLOC_N <= 2) && fe_policy_eff_c[7] && b_not_j_v &&
                       a_is_addi_v && a_imm12_ok_v &&
                       b_is_int_ld_v && (b_c.rd != 5'd0) &&
                       b_rs1_eq_ard_v && !b_rd_eq_ard_v) begin
            f_c              = b_c;
            f_c.uses_rs1     = 1'b1;
            f_c.rs1          = a_c.rs1;
            f_c.is_fused     = 1'b1;
            f_c.fus_kind     = 5'd16;
            f_c.fus_shamt    = 2'd0;
            f_c.fus_aux_imm  = {8'd0, a_c.imm[11:0]};
            f_c.fus_dst2_v   = 1'b1;
            f_c.fus_rd2      = a_c.rd;
            f_c.fus_len0     = in_len_v[i];
            do_fus_v         = 1'b1;
            is_ext_fus_v     = 1'b1;
          // Pattern 8b (Wave 11C): addi + scalar int store (non-recurrent rd!=rs1; base+imm0 PRF rd0 WB + trap de-fusion)
          end else if (fe_policy_eff_c[7] && b_not_j_v &&
                       a_is_addi_v && (a_c.rd != a_c.rs1) && a_imm12_ok_v &&
                       b_is_int_st_v && b_rs1_eq_ard_v && !b_rs2_eq_ard_v) begin
            f_c              = b_c;
            f_c.uses_rs1     = 1'b1;
            f_c.rs1          = a_c.rs1;
            f_c.uses_rs2     = 1'b1;
            f_c.rs2          = b_c.rs2;
            f_c.reg_write    = 1'b1;
            f_c.rd           = a_c.rd;
            f_c.is_fused     = 1'b1;
            f_c.fus_kind     = 5'd8;
            f_c.fus_aux_imm  = {8'd0, a_c.imm[11:0]};
            f_c.fus_len0     = in_len_v[i];
            do_fus_v         = 1'b1;
            is_ext_fus_v     = 1'b1;
          // Pattern 13 (Wave 12C-1): imm12-ALU + scalar int store data producer (narrow W1/W1.5/W2; keeps early_st_ok free on W4..W10)
          end else if (fe_policy_eff_c[7] && (CORE_ALLOC_N <= 2) && b_not_j_v &&
                       fus_imm12_alu_ok_fn(a_c) &&
                       b_is_int_st_v && b_rs2_eq_ard_v && !b_rs1_eq_ard_v) begin
            f_c              = b_c;
            f_c.alu_op       = a_c.alu_op;
            f_c.uses_rs1     = 1'b1;
            f_c.rs1          = b_c.rs1;
            f_c.uses_rs2     = a_c.uses_rs1 && (a_c.rs1 != 5'd0);
            f_c.rs2          = a_c.uses_rs1 ? a_c.rs1 : 5'd0;
            f_c.reg_write    = 1'b1;
            f_c.rd           = a_c.rd;
            f_c.is_fused     = 1'b1;
            f_c.fus_kind     = 5'd13;
            f_c.fus_aux_imm  = {8'd0, a_c.imm[11:0]};
            f_c.fus_len0     = in_len_v[i];
            do_fus_v         = 1'b1;
            is_ext_fus_v     = 1'b1;
          // Pattern 14b (Wave 12C-1): independent imm12-ALU + scalar int store (narrow W1/W1.5/W2 density win)
          end else if (fe_policy_eff_c[7] && (CORE_ALLOC_N <= 2) && b_not_j_v &&
                       fus_imm12_alu_ok_fn(a_c) &&
                       b_is_int_st_v && !b_rs1_eq_ard_v && !b_rs2_eq_ard_v) begin
            f_c              = b_c;
            f_c.alu_op       = a_c.alu_op;
            f_c.uses_rs3     = a_c.uses_rs1 && (a_c.rs1 != 5'd0);
            f_c.rs3          = a_c.uses_rs1 ? a_c.rs1 : 5'd0;
            f_c.reg_write    = 1'b1;
            f_c.rd           = a_c.rd;
            f_c.is_fused     = 1'b1;
            f_c.fus_kind     = 5'd14;
            f_c.fus_aux_imm  = {8'd0, a_c.imm[11:0]};
            f_c.fus_len0     = in_len_v[i];
            do_fus_v         = 1'b1;
            is_ext_fus_v     = 1'b1;
          // Pattern 5: zero-carry-cascade FUS_CMP_BR (+ Wave 11C/12B li/addi & bltu/bgeu vs rs3)
          end else if (fe_policy_eff_c[4] && b_not_j_v &&
                       a_c.uses_alu && !a_c.is_auipc && (a_c.alu_op != mosaic_pkg::ALU_PASSB) &&
                       (!a_c.uses_imm || a_imm12_ok_v) &&
                       b_c.is_branch && (b_c.mem_kind == mosaic_pkg::MEM_NONE)) begin
            is_eq_ne_v   = (b_c.branch_funct == 3'b000) || (b_c.branch_funct == 3'b001);
            is_lt_ge_v   = (b_c.branch_funct == 3'b100) || (b_c.branch_funct == 3'b101);
            is_ltu_geu_v = (b_c.branch_funct == 3'b110) || (b_c.branch_funct == 3'b111);
            cmp_free_v   = (a_c.alu_op == mosaic_pkg::ALU_AND)    ||
                           (a_c.alu_op == mosaic_pkg::ALU_OR)     ||
                           (a_c.alu_op == mosaic_pkg::ALU_XOR)    ||
                           (a_c.alu_op == mosaic_pkg::ALU_ANDN)   ||
                           (a_c.alu_op == mosaic_pkg::ALU_ORN)    ||
                           (a_c.alu_op == mosaic_pkg::ALU_SLL)    ||
                           (a_c.alu_op == mosaic_pkg::ALU_SRL)    ||
                           (a_c.alu_op == mosaic_pkg::ALU_SRA)    ||
                           (a_c.alu_op == mosaic_pkg::ALU_SLLW)   ||
                           (a_c.alu_op == mosaic_pkg::ALU_SRLW)   ||
                           (a_c.alu_op == mosaic_pkg::ALU_SRAW)   ||
                           (a_c.alu_op == mosaic_pkg::ALU_SEXT_B) ||
                           (a_c.alu_op == mosaic_pkg::ALU_SEXT_H) ||
                           (a_c.alu_op == mosaic_pkg::ALU_ZEXT_H) ||
                           (a_c.alu_op == mosaic_pkg::ALU_CLZ)    ||
                           (a_c.alu_op == mosaic_pkg::ALU_CTZ)    ||
                           (a_c.alu_op == mosaic_pkg::ALU_CPOP)   ||
                           (a_c.alu_op == mosaic_pkg::ALU_CLZW)   ||
                           (a_c.alu_op == mosaic_pkg::ALU_CTZW)   ||
                           (a_c.alu_op == mosaic_pkg::ALU_CPOPW)  ||
                           ((a_c.alu_op == mosaic_pkg::ALU_ADD) && (a_c.rs1 == 5'd0) && a_c.uses_imm) ||
                           ((CORE_ALLOC_N <= 2) && a_c.uses_imm &&
                            ((a_c.alu_op == mosaic_pkg::ALU_ADD) || (a_c.alu_op == mosaic_pkg::ALU_ADDW)));
            if ((is_eq_ne_v || is_lt_ge_v || (fe_policy_eff_c[8] && is_ltu_geu_v)) &&
                b_rs1_eq_ard_v && (b_c.rs2 == 5'd0)) begin
              cmp_x0_v = 1'b1;
              swap_v   = 1'b0;
            end else if ((is_eq_ne_v || is_lt_ge_v || (fe_policy_eff_c[8] && is_ltu_geu_v)) &&
                         b_rs2_eq_ard_v && (b_c.rs1 == 5'd0)) begin
              cmp_x0_v = 1'b1;
              swap_v   = 1'b1;
            end else if ((is_eq_ne_v || (fe_policy_eff_c[8] && cmp_free_v && (is_lt_ge_v || is_ltu_geu_v))) &&
                         b_rs1_eq_ard_v && !b_rs2_eq_ard_v && (b_c.rs2 != 5'd0)) begin
              cmp_r3_v = 1'b1;
              swap_v   = 1'b0;
              r3_v     = b_c.rs2;
            end else if ((is_eq_ne_v || (fe_policy_eff_c[8] && cmp_free_v && (is_lt_ge_v || is_ltu_geu_v))) &&
                         b_rs2_eq_ard_v && !b_rs1_eq_ard_v && (b_c.rs1 != 5'd0)) begin
              cmp_r3_v = 1'b1;
              swap_v   = 1'b1;
              r3_v     = b_c.rs1;
            end
            if (cmp_x0_v || cmp_r3_v) begin
              f_c              = a_c;
              f_c.is_branch    = 1'b1;
              f_c.branch_funct = b_c.branch_funct;
              f_c.imm          = b_c.imm;
              f_c.uses_rs3     = cmp_r3_v;
              f_c.rs3          = r3_v;
              f_c.is_fused     = 1'b1;
              f_c.fus_kind     = 5'd5;
              f_c.fus_cmp_swap = swap_v;
              f_c.fus_cmp_free = cmp_free_v;
              f_c.fus_len0     = in_len_v[i];
              f_c.fus_aux_imm  = {8'd0, a_c.imm[11:0]};
              f_len_v          = in_len_v[i + 1];
              do_fus_v         = 1'b1;
              is_ext_fus_v     = is_ltu_geu_v || (cmp_r3_v && is_lt_ge_v);
            // Pattern 9 (Wave 12B): independent imm12 ALU + branch (MCU/narrow-width density win)
            end else if (fe_policy_eff_c[8] &&
                         ((CORE_ALLOC_N == 1) || ((CORE_ALLOC_N == 2) && (a_c.rd != a_c.rs1))) &&
                         !a_c.uses_rs2 && a_c.uses_imm && a_imm12_ok_v &&
                         !b_rs1_eq_ard_v && !b_rs2_eq_ard_v) begin
              f_c              = a_c;
              f_c.is_branch    = 1'b1;
              f_c.branch_funct = b_c.branch_funct;
              f_c.imm          = b_c.imm;
              f_c.uses_rs2     = (b_c.rs1 != 5'd0);
              f_c.rs2          = b_c.rs1;
              f_c.uses_rs3     = (b_c.rs2 != 5'd0);
              f_c.rs3          = b_c.rs2;
              f_c.is_fused     = 1'b1;
              f_c.fus_kind     = 5'd9;
              f_c.fus_len0     = in_len_v[i];
              f_c.fus_aux_imm  = {8'd0, a_c.imm[11:0]};
              f_len_v          = in_len_v[i + 1];
              do_fus_v         = 1'b1;
              is_ext_fus_v     = 1'b1;
            end
          // Pattern 11 (Wave 12B): ALU + unconditional jal x0 (writes ALU rd, always-taken branch)
          end else if (fe_policy_eff_c[8] && !cvm_fus_en_c &&
                       a_c.uses_alu && !a_c.is_auipc && (a_c.alu_op != mosaic_pkg::ALU_PASSB) &&
                       (!a_c.uses_imm || a_imm12_ok_v) &&
                       b_c.is_jal && !b_c.reg_write) begin
            f_c              = a_c;
            f_c.is_branch    = 1'b1;
            f_c.imm          = b_c.imm;
            f_c.is_fused     = 1'b1;
            f_c.fus_kind     = 5'd11;
            f_c.fus_len0     = in_len_v[i];
            f_c.fus_aux_imm  = {8'd0, a_c.imm[11:0]};
            f_len_v          = in_len_v[i + 1];
            do_fus_v         = 1'b1;
            is_ext_fus_v     = 1'b1;
          // Pattern 19 (Wave 12C-2 / 12E-2): 1-dest dependent ALU->ALU on all widths (lane-0 u_alu_fus);
          // 2-dest ALU+ALU on Chimera dual-dest tiers (W1/W1.5/W2/W4-MCU)
          end else if ((CORE_DUAL_DST || b_rd_eq_ard_v) && !CORE_P0_LEGACY &&
                       fe_policy_eff_c[8] && fus_alu2_op_ok_fn(a_c) && fus_alu2_op_ok_fn(b_c)) begin
            a2_ok_v     = 1'b1;
            a2_imm12_v  = b_c.uses_imm ? b_c.imm[11:0] : 12'd0;
            a2_u1_v     = a_c.uses_rs1 && (a_c.rs1 != 5'd0);
            a2_r1_v     = a2_u1_v ? a_c.rs1 : 5'd0;
            a2_u2_v     = a_c.uses_rs2 && (a_c.rs2 != 5'd0);
            a2_r2_v     = a2_u2_v ? a_c.rs2 : 5'd0;
            if (b_c.uses_rs1 && (b_c.rs1 != 5'd0)) begin
              if (b_rs1_eq_ard_v) begin
                a2_dep1_v = 1'b1;
              end else if (a2_u1_v && (b_c.rs1 == a2_r1_v)) begin
                a2_s1_sel_v = 2'd1;
              end else if (a2_u2_v && (b_c.rs1 == a2_r2_v)) begin
                a2_s1_sel_v = 2'd2;
              end else if (!a_c.uses_rs2 && !a2_u2_v) begin
                a2_u2_v     = 1'b1;
                a2_r2_v     = b_c.rs1;
                a2_s1_sel_v = 2'd2;
              end else if (!a2_u3_v) begin
                a2_u3_v     = 1'b1;
                a2_r3_v     = b_c.rs1;
                a2_s1_sel_v = 2'd3;
              end else begin
                a2_ok_v = 1'b0;
              end
            end
            if (b_c.uses_rs2) begin
              if (b_c.rs2 == 5'd0) begin
                a2_s2_sel_v = 2'd0;
                a2_imm12_v  = 12'd0;
              end else if (b_rs2_eq_ard_v) begin
                a2_dep2_v = 1'b1;
              end else if (a2_u1_v && (b_c.rs2 == a2_r1_v)) begin
                a2_s2_sel_v = 2'd1;
              end else if (a2_u2_v && (b_c.rs2 == a2_r2_v)) begin
                a2_s2_sel_v = 2'd2;
              end else if (a2_u3_v && (b_c.rs2 == a2_r3_v)) begin
                a2_s2_sel_v = 2'd3;
              end else if (!a_c.uses_rs2 && !a2_u2_v) begin
                a2_u2_v     = 1'b1;
                a2_r2_v     = b_c.rs2;
                a2_s2_sel_v = 2'd2;
              end else if (!a2_u3_v) begin
                a2_u3_v     = 1'b1;
                a2_r3_v     = b_c.rs2;
                a2_s2_sel_v = 2'd3;
              end else begin
                a2_ok_v = 1'b0;
              end
            end
            // On 4-wide W4-MCU (4 ALUs/cycle), only fuse true dependent ALU->ALU chains
            // (cutting 1c critical-path latency) and skip 0-cycle constant producers (c.li/lui).
            if ((CORE_ALLOC_N >= 4) &&
                ((!a2_dep1_v && !a2_dep2_v) || (!a_c.uses_rs1 && !a_c.uses_rs2))) begin
              a2_ok_v = 1'b0;
            end
            if (a2_ok_v) begin
              f_c                  = a_c;
              f_c.uses_rs1         = a2_u1_v;
              f_c.rs1              = a2_r1_v;
              f_c.uses_rs2         = a2_u2_v;
              f_c.rs2              = a2_r2_v;
              f_c.uses_rs3         = a2_u3_v;
              f_c.rs3              = a2_r3_v;
              f_c.is_fused         = 1'b1;
              f_c.fus_kind         = 5'd19;
              f_c.fus_alu1_use_imm = !a_c.uses_rs2;
              f_c.fus_aux_imm      = {8'd0, a_c.uses_imm ? a_c.imm[11:0] : 12'd0};
              f_c.fus_alu2_op      = b_c.alu_op;
              f_c.fus_alu2_s1_sel  = a2_s1_sel_v;
              f_c.fus_alu2_s2_sel  = a2_s2_sel_v;
              f_c.fus_alu2_dep_s1  = a2_dep1_v;
              f_c.fus_alu2_dep_s2  = a2_dep2_v;
              f_c.fus_alu2_imm12   = a2_imm12_v;
              f_c.fus_dst2_v       = !b_rd_eq_ard_v;
              f_c.fus_rd2          = !b_rd_eq_ard_v ? b_c.rd : 5'd0;
              f_c.fus_len0         = in_len_v[i];
              do_fus_v             = 1'b1;
              is_ext_fus_v         = 1'b1;
            end
          end
        // Pattern 18 (Wave 12C-2): MAC — mul/mulw + add/addw (1-dest all widths; 2-dest on W1/W1.5/W2)
        end else if (can_pair_mul_v && fe_policy_eff_c[8] && b_not_j_v &&
                     b_c.uses_alu && !b_c.uses_imm && b_c.uses_rs1 && b_c.uses_rs2 && !b_c.is_auipc &&
                     ((b_c.alu_op == mosaic_pkg::ALU_ADD) || (b_c.alu_op == mosaic_pkg::ALU_ADDW)) &&
                     (b_c.mem_kind == mosaic_pkg::MEM_NONE) && !b_c.is_branch &&
                     b_c.reg_write && (b_c.rd != 5'd0) &&
                     (CORE_DUAL_DST || b_rd_eq_ard_v) &&
                     ((b_rs1_eq_ard_v && !b_rs2_eq_ard_v) ||
                      (b_rs2_eq_ard_v && !b_rs1_eq_ard_v))) begin
          r3_v             = b_rs1_eq_ard_v ? b_c.rs2 : b_c.rs1;
          f_c              = a_c;
          f_c.uses_rs3     = (r3_v != 5'd0);
          f_c.rs3          = r3_v;
          f_c.is_fused     = 1'b1;
          f_c.fus_kind     = 5'd18;
          f_c.fus_alu2_op  = b_c.alu_op;
          f_c.fus_dst2_v   = !b_rd_eq_ard_v;
          f_c.fus_rd2      = !b_rd_eq_ard_v ? b_c.rd : 5'd0;
          f_c.fus_len0     = in_len_v[i];
          do_fus_v         = 1'b1;
          is_ext_fus_v     = 1'b1;
        end else if (can_pair_ld_v) begin
          // Pattern 12 (Wave 12C-1): scalar int load + dependent conditional branch (narrow W1/W1.5/W2; preserves mem_ins2 on W4..W10)
          if (fe_policy_eff_c[8] && (CORE_ALLOC_N <= 2) &&
              b_c.is_branch && (b_c.mem_kind == mosaic_pkg::MEM_NONE) &&
              ((b_rs1_eq_ard_v && ((b_c.rs2 == 5'd0) || ((b_c.rs2 == a_c.rs1) && !b_rs2_eq_ard_v))) ||
               (b_rs2_eq_ard_v && ((b_c.rs1 == 5'd0) || ((b_c.rs1 == a_c.rs1) && !b_rs1_eq_ard_v))))) begin
            swap_v           = b_rs2_eq_ard_v;
            r3_v             = swap_v ? b_c.rs1 : b_c.rs2;
            f_c              = a_c;
            f_c.is_branch    = 1'b1;
            f_c.branch_funct = b_c.branch_funct;
            f_c.uses_rs2     = (r3_v != 5'd0);
            f_c.rs2          = r3_v;
            f_c.is_fused     = 1'b1;
            f_c.fus_kind     = 5'd12;
            f_c.fus_cmp_swap = swap_v;
            f_c.fus_len0     = in_len_v[i];
            f_c.fus_aux_imm  = {7'd0, b_c.imm[12:0]};
            f_len_v          = in_len_v[i + 1];
            do_fus_v         = 1'b1;
            is_ext_fus_v     = 1'b1;
          // Pattern 17 (Wave 12C-2): Dual-Dest scalar int load + independent imm12/mv ALU (narrow W1/W1.5/W2; preserves mem_ins2 & OOO load issue on 4-wide W4-MCU)
          end else if (CORE_DUAL_DST && (CORE_ALLOC_N <= 2) && fe_policy_eff_c[7] && fus_imm12_alu_ok_fn(b_c) &&
                       !b_rd_eq_ard_v && (!b_c.uses_rs1 || !b_rs1_eq_ard_v)) begin
            f_c              = a_c;
            f_c.alu_op       = b_c.alu_op;
            f_c.uses_rs2     = b_c.uses_rs1 && (b_c.rs1 != 5'd0);
            f_c.rs2          = b_c.uses_rs1 ? b_c.rs1 : 5'd0;
            f_c.is_fused     = 1'b1;
            f_c.fus_kind     = 5'd17;
            f_c.fus_aux_imm  = {8'd0, b_c.imm[11:0]};
            f_c.fus_dst2_v   = 1'b1;
            f_c.fus_rd2      = b_c.rd;
            f_c.fus_len0     = in_len_v[i];
            do_fus_v         = 1'b1;
            is_ext_fus_v     = 1'b1;
          end
        end else if (can_pair_st_v) begin
          // Pattern 14a (Wave 12C-1): scalar int store + imm12-ALU (narrow W1/W1.5/W2; preserves mem_ins2 on W4..W10)
          if (fe_policy_eff_c[7] && (CORE_ALLOC_N <= 2) && fus_imm12_alu_ok_fn(b_c)) begin
            f_c              = a_c;
            f_c.alu_op       = b_c.alu_op;
            f_c.uses_rs3     = b_c.uses_rs1 && (b_c.rs1 != 5'd0);
            f_c.rs3          = b_c.uses_rs1 ? b_c.rs1 : 5'd0;
            f_c.reg_write    = 1'b1;
            f_c.rd           = b_c.rd;
            f_c.is_fused     = 1'b1;
            f_c.fus_kind     = 5'd14;
            f_c.fus_aux_imm  = {8'd0, b_c.imm[11:0]};
            f_c.fus_len0     = in_len_v[i];
            do_fus_v         = 1'b1;
            is_ext_fus_v     = 1'b1;
          // Pattern 15 (Wave 12C-1): scalar int store + conditional branch (narrow W1/W1.5/W2; preserves mem_ins2 on W4..W10)
          end else if (fe_policy_eff_c[8] && (CORE_ALLOC_N <= 2) &&
                       b_c.is_branch && (b_c.mem_kind == mosaic_pkg::MEM_NONE)) begin
            stbr_ok_v = 1'b1;
            if (b_c.rs1 == 5'd0) begin
              stbr_s1_sel_v = 2'd0;
            end else if (b_c.rs1 == a_c.rs1) begin
              stbr_s1_sel_v = 2'd1;
            end else if (b_c.rs1 == a_c.rs2) begin
              stbr_s1_sel_v = 2'd2;
            end else begin
              stbr_s1_sel_v = 2'd3;
              stbr_use_s3_v = 1'b1;
              stbr_s3_reg_v = b_c.rs1;
            end
            if (b_c.rs2 == 5'd0) begin
              stbr_s2_sel_v = 2'd0;
            end else if (b_c.rs2 == a_c.rs1) begin
              stbr_s2_sel_v = 2'd1;
            end else if (b_c.rs2 == a_c.rs2) begin
              stbr_s2_sel_v = 2'd2;
            end else if (stbr_use_s3_v && (b_c.rs2 == stbr_s3_reg_v)) begin
              stbr_s2_sel_v = 2'd3;
            end else if (!stbr_use_s3_v) begin
              stbr_s2_sel_v = 2'd3;
              stbr_use_s3_v = 1'b1;
              stbr_s3_reg_v = b_c.rs2;
            end else begin
              stbr_s2_sel_v = 2'd0;
              stbr_ok_v     = 1'b0;
            end
            if (stbr_ok_v && (stbr_s1_sel_v != 2'd2) && (stbr_s2_sel_v != 2'd2)) begin
              f_c              = a_c;
              f_c.is_branch    = 1'b1;
              f_c.branch_funct = b_c.branch_funct;
              f_c.uses_rs3     = stbr_use_s3_v;
              f_c.rs3          = stbr_s3_reg_v;
              f_c.is_fused     = 1'b1;
              f_c.fus_kind     = 5'd15;
              f_c.fus_len0     = in_len_v[i];
              f_c.fus_aux_imm  = {stbr_s1_sel_v, stbr_s2_sel_v, 3'd0, b_c.imm[12:0]};
              f_len_v          = in_len_v[i + 1];
              do_fus_v         = 1'b1;
              is_ext_fus_v     = 1'b1;
            end
          end
        end

        pair_ok_v[i]   = do_fus_v;
        pair_ext_v[i]  = is_ext_fus_v;
        pair_ctl_v[i]  = f_c;
        pair_len_v[i]  = do_fus_v ? in_len_v[i + 1] : f_len_v;
        pair_pc_v[i]   = in_pc_v[i];
        pair_bits_v[i] = cvm_fus_en_c
                       ? {in_bits_v[i][31:10], in_bits_v[i + 1][9], in_bits_v[i][8], in_bits_v[i][7:4],
                          in_bits_v[i + 1][9] ? in_bits_v[i + 1][3:0] : in_bits_v[i][3:0]}
                       : in_bits_v[i];
      end

      // Phase 2a: Lightweight 1-bit greedy pair selection + index compaction
      for (int unsigned i = 0; i < FE_PREFUS_W; i++) begin
        if (skip_next_v) begin
          skip_next_v = 1'b0;
        end else if ((i < in_cnt_v) && (out_n_v < CORE_DECODE_W)) begin
          take_fus_v = ((i + 1) < FE_PREFUS_W) ? pair_ok_v[(i < FUS_PAIR_N) ? i : 0] : 1'b0;
          take_ext_v = ((i + 1) < FE_PREFUS_W) ? pair_ext_v[(i < FUS_PAIR_N) ? i : 0] : 1'b0;
          out_src_idx_v[out_n_v] = FE_PREFUS_IDX_W'(i);
          out_is_fus_v[out_n_v]  = take_fus_v;
          out_n_v                = out_n_v + 1;
          if (take_fus_v) begin
            skip_next_v  = 1'b1;
            consumed_n_v = i + 2;
            if (take_ext_v) fe_fus_ext_inc_c = fe_fus_ext_inc_c + 4'd1;
          end else begin
            consumed_n_v = i + 1;
          end
        end
      end

      // Phase 2b: Bounded-fanin per-output-lane mux (lane k can only source from [k .. 2*k])
      for (int unsigned k = 0; k < CORE_DECODE_W; k++) begin
        if (k < out_n_v) begin
          si_v = out_src_idx_v[k];
          for (int unsigned src = k; (src <= (2 * k)) && (src < FE_PREFUS_W); src++) begin
            if (si_v == FE_PREFUS_IDX_W'(src)) begin
              if (out_is_fus_v[k] && ((src + 1) < FE_PREFUS_W)) begin
                fus_iq_pc[k]   = pair_pc_v[(src < FUS_PAIR_N) ? src : 0];
                fus_iq_bits[k] = pair_bits_v[(src < FUS_PAIR_N) ? src : 0];
                fus_iq_ctl[k]  = pair_ctl_v[(src < FUS_PAIR_N) ? src : 0];
                fus_iq_len[k]  = pair_len_v[(src < FUS_PAIR_N) ? src : 0];
              end else begin
                fus_iq_pc[k]   = in_pc_v[src];
                fus_iq_bits[k] = in_bits_v[src];
                fus_iq_ctl[k]  = in_ctl_v[src];
                fus_iq_len[k]  = in_len_v[src];
              end
            end
          end
        end
      end

      fus_iq_push_count = CORE_GRP_CNT_W'(out_n_v);
      if (!cvm_fus_en_c && ((FE_PREFUS_W > CORE_DECODE_W) || v31_s0_hk_trim_valid_c)) begin
        // Generalized Peek-N -> Emit-M mode OR Slot-0 Hook CAM prefix trim
        fe_consumed_raw_cnt_c = FE_PREFUS_CNT_W'(consumed_n_v);
        last_c_v              = (consumed_n_v > 0) ? FE_PREFUS_IDX_W'(consumed_n_v - 1) : {FE_PREFUS_IDX_W{1'b0}};
        /* verilator lint_off CMPCONST */
        if ((consumed_n_v > 0) && (consumed_n_v < int'(fe_pkt_push_count_c)) &&
            !fe_pkt_pmp_c[last_c_v] && !fe_pkt_fault_c[last_c_v]) begin
        /* verilator lint_on CMPCONST */
          fe_eff_next_pc_c = (fe_pkt_push_is_ctrl[last_c_v] && fe_pkt_push_pred_taken[last_c_v])
                           ? fe_pkt_push_pred_target[last_c_v]
                           : fe_pkt_push_link_pc[last_c_v];
        end
      end
    end
  end

  always_ff @(posedge clk) begin : fus_inhibit_ff
    if (rst || !CORE_FUSION_2TO1) begin
      fus_inhibit_cnt_q <= 2'd0;
    end else if (fus_defuse_redir_c) begin
      fus_inhibit_cnt_q <= 2'd2;
    end else if ((fus_inhibit_cnt_q != 2'd0) && iq_push_valid) begin
      if (32'(iq_push_count) >= 32'(fus_inhibit_cnt_q)) begin
        fus_inhibit_cnt_q <= 2'd0;
      end else begin
        fus_inhibit_cnt_q <= fus_inhibit_cnt_q - 2'(iq_push_count);
      end
    end
  end

  logic [31:0]                 iq_in_bits [0:CORE_DECODE_W-1];

  localparam int unsigned V31_SMT_LANE_W = (CORE_DECODE_W <= 1) ? 1 : $clog2(CORE_DECODE_W);
  for (genvar cj = 0; cj < CORE_DECODE_W; cj++) begin : g_iq_in_mux
    logic                      smt_lane_c;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [CORE_GRP_CNT_W-1:0] smt_off_c;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [V31_SMT_LANE_W-1:0] smt_idx_c;
    assign smt_lane_c     = !eff_chimera_inj_en_c && v31_smt_coissue_valid_c &&
                            (CORE_GRP_CNT_W'(cj) >= fus_iq_push_count);
    assign smt_off_c      = CORE_GRP_CNT_W'(cj) - fus_iq_push_count;
    assign smt_idx_c      = smt_lane_c ? smt_off_c[V31_SMT_LANE_W-1:0] : {V31_SMT_LANE_W{1'b0}};
    assign iq_in_pc[cj]   = (eff_chimera_inj_en_c && !cvm_fus_en_c) ? eff_chimera_inj_pc_c[cj*CORE_XLEN +: CORE_XLEN]
                          : (smt_lane_c ? v31_smt_coissue_pc_c[smt_idx_c] : fus_iq_pc[cj]);
    assign iq_in_ctl[cj]  = (eff_chimera_inj_en_c && !cvm_fus_en_c) ? mosaic_pkg::decode_ctl_t'(eff_chimera_inj_ctl_c[cj*CORE_CTL_BITS +: CORE_CTL_BITS])
                          : (smt_lane_c ? v31_smt_coissue_ctl_c[smt_idx_c] : fus_iq_ctl[cj]);
    assign iq_in_len[cj]  = (eff_chimera_inj_en_c && !cvm_fus_en_c) ? eff_chimera_inj_len_c[cj*3 +: 3]
                          : (smt_lane_c ? v31_smt_coissue_len_c[smt_idx_c] : fus_iq_len[cj]);
    assign iq_in_bits[cj] = (eff_chimera_inj_en_c && !cvm_fus_en_c) ? eff_chimera_inj_bits_c[cj*32 +: 32]
                          : (smt_lane_c ? v31_smt_coissue_bits_c[smt_idx_c] : fus_iq_bits[cj]);
  end

  mosaic_idec_queue #(
      .DEPTH  (CORE_DBUF_DEPTH),
      .PUSH_W (CORE_DECODE_W),
      .POP_W  (CORE_ALLOC_N),
      .XLEN   (CORE_XLEN),
      .OBS_W  (CORE_QMAP_OBS_W),
      .ICG_EN (ICG_EN)
  ) u_iqueue (
      .clk            (clk),
      .rst            (rst),
      .push_valid     (iq_push_valid),
      .push_count     (iq_push_count),
      .push_lane_pc   (iq_in_pc),
      .push_lane_ctl  (iq_in_ctl),
      .push_lane_len  (iq_in_len),
      .push_lane_bits (iq_in_bits),
      .push_ready     (iq_push_ready_raw),
      .pop_count      (iq_pop_count),
      .out_valid      (iq_out_valid),
      .out_pc         (iq_out_pc),
      .out_ctl        (iq_out_ctl),
      .out_len        (iq_out_len),
      .out_bits       (iq_out_bits),
      .obs_valid      (qmap_iq_obs_valid),
      .obs_pc         (qmap_iq_obs_pc),
      .obs_ctl        (qmap_iq_obs_ctl),
      .obs_len        (qmap_iq_obs_len),
      .obs_bits       (qmap_iq_obs_bits),
      .purge          (dbuf_purge),
      .hold           (dbuf_hold),
      .count          (dbuf_occupancy),
      .full           ()
  );

  // Gate front-end push readiness on compact FE_PFIFO headroom when `FE_PFIFO_N < 32`
  // so every admitted control transfer has a guaranteed prediction-FIFO slot.
  assign dbuf_room = iq_push_ready_raw &&
                     ((FE_PFIFO_N >= 32) || !fe_bpu_en_i ||
                      (fe_pf_cnt_q <= FE_PFIFO_CNT_W'(FE_PFIFO_N - (fe_fast_fetch_en_i ? 2 : CORE_DECODE_W))));

  // Wave 15A-3: 2-Stage Pipelined Rename Stage-R1 / Stage-R2 boundary on W4+
  // (CORE_PIPE_RENAME=1). Stage R1 preflights tag/journal capacity, isolates
  // special/amocas.q ops, classifies syntactic zero/move idioms, and advances
  // lockstep with u_rename Stage 1 -> Stage 2; Stage R2 presents r1_*_q as
  // dbuf_* to u_disp and all downstream ROB/BPU/descriptor consumers.
  generate
    if (!CORE_PIPE_RENAME) begin : g_core_ren_pipe0
      assign iq_pop_count        = dbuf_pop_count;
      assign r1_fire_c           = 1'b1;
      assign r2_ready_c          = 1'b1;
      assign r1_cas_q_has_dst2_c = 1'b0;
      assign r1_cnt_q            = {CORE_POP_CNT_W{1'b0}};
      assign r1_bot_cnt_q        = {CORE_POP_CNT_W{1'b0}};
      assign r1_mbr_cnt_q        = {CORE_POP_CNT_W{1'b0}};
      assign r1_is_special_q     = 1'b0;
      assign r1_zero_elim_q      = {CORE_ALLOC_N{1'b0}};
      assign r1_mv_elim_q        = {CORE_ALLOC_N{1'b0}};
      assign r1_zero_elim_c      = {CORE_ALLOC_N{1'b0}};
      assign r1_mv_elim_c        = {CORE_ALLOC_N{1'b0}};
      assign r1_bank_ptr_q       = {CORE_BANK_W{1'b0}};
      assign r1_uv_cnt_q         = {CORE_UVRF_FCNT_W{1'b0}};
      for (genvar a = 0; a < CORE_ALLOC_N; a++) begin : g_p0_wire
        assign dbuf_valid[a]       = iq_out_valid[a];
        assign dbuf_pc[a]          = iq_out_pc[a];
        assign dbuf_ctl[a]         = iq_out_ctl[a];
        assign dbuf_len[a]         = iq_out_len[a];
        assign dbuf_bits[a]        = iq_out_bits[a];
        assign r1_valid_q[a]       = 1'b0;
        assign r1_pc_q[a]          = {CORE_XLEN{1'b0}};
        assign r1_ctl_q[a]         = '0;
        assign r1_len_q[a]         = 3'd0;
        assign r1_bits_q[a]        = 32'd0;
        assign r1_mv_src_q[a]      = 5'd0;
        assign r1_mv_src_c[a]      = 5'd0;
        assign r1_alloc_req_c[a]   = 1'b0;
        assign r1_alloc_rd_c[a]    = 5'd0;
        assign r1_alloc_is_fp_c[a] = 1'b0;
        assign r1_alloc_rd_ext_c[a]= 1'b0;
        assign r1_bias_bank_c[a]   = {CORE_BANK_W{1'b0}};
        for (genvar s = 0; s < 3; s++) begin : g_p0_rs
          assign r1_rs_addr_c[3*a + s]     = 5'd0;
          assign r1_rs_is_fp_c[3*a + s]    = 1'b0;
          assign r1_rs_addr_ext_c[3*a + s] = 1'b0;
        end
      end
    end else begin : g_core_ren_pipe1
      logic                      r1_squash_c, r1_can_adv_c, r1_blk_new_c, r1_has_special_c;
      logic [CORE_ALLOC_N-1:0]   r1_take_mask_c;
      logic [CORE_POP_CNT_W-1:0] r1_take_cnt_c, r1_take_bot_cnt_c, r1_take_mbr_cnt_c;
      logic [CORE_UVRF_FCNT_W-1:0] r1_take_uv_cnt_c, uv_free_eff_c;

      assign uv_free_eff_c = (!CORE_UVRF_EN) ? {CORE_UVRF_FCNT_W{1'b0}}
                           : ((!r1_valid_q[0]) ? uv_free_count_w
                              : ((uv_free_count_w > r1_uv_cnt_q)
                                 ? (uv_free_count_w - r1_uv_cnt_q)
                                 : {CORE_UVRF_FCNT_W{1'b0}}));
      assign r1_squash_c  = ren_squash || ren_flush_restore || br_rec_fire_c;
      assign r2_ready_c   = r1_valid_q[0] && (dbuf_pop_count == r1_cnt_q) && (r1_cnt_q != {CORE_POP_CNT_W{1'b0}});
      assign r1_can_adv_c = !r1_valid_q[0] || r2_ready_c;
      assign r1_blk_new_c = r1_squash_c || recovering || dbuf_purge || br_inflight ||
                            wfi_inflight_q || wfi_halt || vec_block || trap_decision ||
                            rob_head_replay_c || redirect_valid || mir_rest_active_c ||
                            uv_mir_drain_stall_c || uv_f89_stall_c;

      always_comb begin : p_core_ren_s1_preflight
        logic [CORE_ALLOC_N-1:0] r1_is_cas_q, r1_lane_sp, r1_elig;
        logic                    r1_cas_q_stall, cas_blk_v, elig_ok_v, cap_ok_v;
        logic [4:0]              tag_run_v;
        logic [CORE_POP_CNT_W-1:0] tcnt_v;
        /* verilator lint_off UNUSEDSIGNAL */
        mosaic_pkg::decode_ctl_t c_v;
        /* verilator lint_on UNUSEDSIGNAL */
        logic                    ord_mem_v, ctrl_v, v_disp;
        logic                    base_ok_v, is_zero_v, is_mv_v, older_wr_v;
        logic [4:0]              mv_src_v;
        logic                    need1_v, need2_v, elim_a;
        logic [CORE_BANK_W:0]    bsum_v;

        r1_is_cas_q = '0;
        r1_lane_sp  = '0;
        r1_elig     = '0;
        c_v         = '0;
        ord_mem_v   = 1'b0;
        ctrl_v      = 1'b0;
        v_disp      = 1'b0;
        base_ok_v   = 1'b0;
        is_zero_v   = 1'b0;
        is_mv_v     = 1'b0;
        older_wr_v  = 1'b0;
        mv_src_v    = 5'd0;
        need1_v     = 1'b0;
        need2_v     = 1'b0;
        elim_a      = 1'b0;
        bsum_v      = '0;
        r1_take_mask_c   = '0;
        r1_zero_elim_c   = '0;
        r1_mv_elim_c     = '0;
        for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
          r1_alloc_req_c[a]   = 1'b0;
          r1_alloc_is_fp_c[a] = 1'b0;
          r1_alloc_rd_c[a]    = 5'd0;
          r1_alloc_rd_ext_c[a]= 1'b0;
          r1_mv_src_c[a]      = 5'd0;
          r1_bias_bank_c[a]   = '0;
        end
        for (int unsigned s = 0; s < 3*CORE_ALLOC_N; s++) begin
          r1_rs_addr_c[s]     = 5'd0;
          r1_rs_is_fp_c[s]    = 1'b0;
          r1_rs_addr_ext_c[s] = 1'b0;
        end

        for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
          c_v = iq_out_ctl[a];
          r1_is_cas_q[a] = iq_out_valid[a] && c_v.valid && !c_v.illegal &&
                           (c_v.mem_kind == mosaic_pkg::MEM_AMO) &&
                           (c_v.amo_op == mosaic_uop_pkg::AMO_OP_CAS) &&
                           (c_v.mem_size == 3'b100);
          ord_mem_v = fe_fast_fetch_en_i &&
                      ((c_v.mem_kind == mosaic_pkg::MEM_LOAD) ||
                       (c_v.mem_kind == mosaic_pkg::MEM_STORE)) &&
                      !c_v.h_guest && !c_v.mem_size[2] && !c_v.amo_aq && !c_v.amo_rl;
          ctrl_v    = fe_bpu_en_i && (c_v.is_branch || c_v.is_jal || c_v.is_jalr);
          r1_lane_sp[a] = !c_v.valid ||
                          ((c_v.mem_kind != mosaic_pkg::MEM_NONE) && !ord_mem_v) ||
                          c_v.is_system || c_v.is_miscmem || c_v.is_vec ||
                          ((c_v.is_branch || c_v.is_jal || c_v.is_jalr) && !ctrl_v) ||
                          (CORE_UVRF_EN && c_v.fp_dst_fp && c_v.reg_write &&
                           (cvm_iq_out_uv_up_w[a] == 2'd2));
        end
        r1_cas_q_has_dst2_c = r1_is_cas_q[0] && iq_out_ctl[0].reg_write && (iq_out_ctl[0].rd != 5'd0);
        r1_cas_q_stall      = (r1_is_cas_q[0] && cas_q_any_live_q) ||
                              (r1_cas_q_has_dst2_c &&
                               (cas_q_hi_live_q ||
                                (ren_free_count < $bits(ren_free_count)'(2)) ||
                                (ren_journal_free_count < $bits(ren_journal_free_count)'(2))));
        cas_blk_v = 1'b0;
        elig_ok_v = 1'b1;
        for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
          if (a == 0) begin
            v_disp = iq_out_valid[0] && !r1_cas_q_stall;
            if (r1_is_cas_q[0] || r1_cas_q_stall) cas_blk_v = 1'b1;
          end else begin
            if (r1_is_cas_q[a]) cas_blk_v = 1'b1;
            v_disp = iq_out_valid[a] && !cas_blk_v;
          end
          if (!v_disp ||
              (POD_DONOR_CAPABLE && !pod_donor_master_en_i && (a >= POD_HALF_ALLOC)) ||
              ((a > 0) && (r1_lane_sp[0] || r1_lane_sp[a]))) elig_ok_v = 1'b0;
          r1_elig[a] = elig_ok_v;
        end

        // Stage-R1 syntactic Zero-Idiom & Move-Elimination classification (no RAT read needed).
        for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
          c_v = iq_out_ctl[a];
          r1_zero_elim_c[a] = 1'b0;
          r1_mv_elim_c[a]   = 1'b0;
          r1_mv_src_c[a]    = 5'd0;
          base_ok_v = r1_elig[a] && c_v.valid && !c_v.illegal && !c_v.is_fused &&
                      (c_v.branch_funct == 3'd0) &&
                      (cvm_iq_out_reg_ext_w[a] == 4'd0) &&
                      !(ENABLE_AUX6_RENAME && csr_scfg_chimera[1] &&
                        (!cvm_active_c || (iq_out_bits[a][31:16] != 16'h4348) ||
                         iq_out_bits[a][10] || iq_out_bits[a][11])) &&
                      !(cfi_lpe_en_eff_c && (c_v.rd == 5'd7)) &&
                      c_v.reg_write && (c_v.rd != 5'd0) &&
                      !c_v.fp_dst_fp && !c_v.fp_src1_fp && !c_v.fp_src2_fp &&
                      !c_v.is_fp && !c_v.is_muldiv && !c_v.is_vec &&
                      !c_v.is_branch && !c_v.is_jal && !c_v.is_jalr &&
                      !c_v.is_system && !c_v.is_miscmem &&
                      (c_v.mem_kind == mosaic_pkg::MEM_NONE) &&
                      c_v.uses_alu && !c_v.is_auipc && !c_v.writes_link && !c_v.h_guest;
          is_zero_v = 1'b0;
          is_mv_v   = 1'b0;
          mv_src_v  = 5'd0;
          older_wr_v = 1'b0;
          if (base_ok_v) begin
            if (c_v.alu_op == mosaic_pkg::ALU_ZERO) begin
              is_zero_v = 1'b1;
            end else if ((c_v.alu_op == mosaic_pkg::ALU_PASSB) && c_v.uses_imm && (c_v.imm == {CORE_XLEN{1'b0}})) begin
              is_zero_v = 1'b1;
            end else if (((c_v.alu_op == mosaic_pkg::ALU_ADD) || (c_v.alu_op == mosaic_pkg::ALU_ADDW) ||
                          (c_v.alu_op == mosaic_pkg::ALU_OR)  || (c_v.alu_op == mosaic_pkg::ALU_XOR)) &&
                         c_v.uses_imm && (c_v.imm == {CORE_XLEN{1'b0}}) && (!c_v.uses_rs1 || (c_v.rs1 == 5'd0))) begin
              is_zero_v = 1'b1;
            end else if ((c_v.alu_op == mosaic_pkg::ALU_AND) && c_v.uses_imm && (c_v.imm == {CORE_XLEN{1'b0}})) begin
              is_zero_v = 1'b1;
            end else if (((c_v.alu_op == mosaic_pkg::ALU_XOR) || (c_v.alu_op == mosaic_pkg::ALU_SUB) ||
                          (c_v.alu_op == mosaic_pkg::ALU_SUBW) || (c_v.alu_op == mosaic_pkg::ALU_SLT) ||
                          (c_v.alu_op == mosaic_pkg::ALU_SLTU)) &&
                         !c_v.uses_imm && c_v.uses_rs1 && c_v.uses_rs2 && (c_v.rs1 == c_v.rs2)) begin
              is_zero_v = 1'b1;
            end else if (((c_v.alu_op == mosaic_pkg::ALU_ADD) || (c_v.alu_op == mosaic_pkg::ALU_ADDW) ||
                          (c_v.alu_op == mosaic_pkg::ALU_OR)  || (c_v.alu_op == mosaic_pkg::ALU_XOR) ||
                          (c_v.alu_op == mosaic_pkg::ALU_SUB) || (c_v.alu_op == mosaic_pkg::ALU_SUBW)) &&
                         !c_v.uses_imm && (c_v.rs1 == 5'd0) && (c_v.rs2 == 5'd0)) begin
              is_zero_v = 1'b1;
            end else if ((c_v.alu_op == mosaic_pkg::ALU_AND) && !c_v.uses_imm &&
                         ((c_v.rs1 == 5'd0) || (c_v.rs2 == 5'd0))) begin
              is_zero_v = 1'b1;
            end else if (((c_v.alu_op == mosaic_pkg::ALU_SLL)  || (c_v.alu_op == mosaic_pkg::ALU_SRL) ||
                          (c_v.alu_op == mosaic_pkg::ALU_SRA)  || (c_v.alu_op == mosaic_pkg::ALU_SLLW) ||
                          (c_v.alu_op == mosaic_pkg::ALU_SRLW) || (c_v.alu_op == mosaic_pkg::ALU_SRAW)) &&
                         (c_v.rs1 == 5'd0)) begin
              is_zero_v = 1'b1;
            end else if (((c_v.alu_op == mosaic_pkg::ALU_SLT) || (c_v.alu_op == mosaic_pkg::ALU_SLTU)) &&
                         c_v.uses_imm && (c_v.rs1 == 5'd0) && (c_v.imm == {CORE_XLEN{1'b0}})) begin
              is_zero_v = 1'b1;
            end else if (((c_v.alu_op == mosaic_pkg::ALU_ADD) || (c_v.alu_op == mosaic_pkg::ALU_OR) ||
                          (c_v.alu_op == mosaic_pkg::ALU_XOR)) &&
                         c_v.uses_imm && c_v.uses_rs1 && (c_v.rs1 != 5'd0) && (c_v.imm == {CORE_XLEN{1'b0}})) begin
              is_mv_v  = 1'b1;
              mv_src_v = c_v.rs1;
            end else if (((c_v.alu_op == mosaic_pkg::ALU_ADD) || (c_v.alu_op == mosaic_pkg::ALU_OR) ||
                          (c_v.alu_op == mosaic_pkg::ALU_XOR)) &&
                         !c_v.uses_imm && c_v.uses_rs1 && c_v.uses_rs2 && (c_v.rs1 != 5'd0) && (c_v.rs2 == 5'd0)) begin
              is_mv_v  = 1'b1;
              mv_src_v = c_v.rs1;
            end else if (((c_v.alu_op == mosaic_pkg::ALU_ADD) || (c_v.alu_op == mosaic_pkg::ALU_OR) ||
                          (c_v.alu_op == mosaic_pkg::ALU_XOR)) &&
                         !c_v.uses_imm && c_v.uses_rs1 && c_v.uses_rs2 && (c_v.rs1 == 5'd0) && (c_v.rs2 != 5'd0)) begin
              is_mv_v  = 1'b1;
              mv_src_v = c_v.rs2;
            end else if ((c_v.alu_op == mosaic_pkg::ALU_SUB) &&
                         !c_v.uses_imm && c_v.uses_rs1 && c_v.uses_rs2 && (c_v.rs1 != 5'd0) && (c_v.rs2 == 5'd0)) begin
              is_mv_v  = 1'b1;
              mv_src_v = c_v.rs1;
            end else if (((c_v.alu_op == mosaic_pkg::ALU_SLL) || (c_v.alu_op == mosaic_pkg::ALU_SRL) ||
                          (c_v.alu_op == mosaic_pkg::ALU_SRA)) &&
                         c_v.uses_imm && c_v.uses_rs1 && (c_v.rs1 != 5'd0) && (c_v.imm[5:0] == 6'd0)) begin
              is_mv_v  = 1'b1;
              mv_src_v = c_v.rs1;
            end
          end
          if (is_zero_v) begin
            r1_zero_elim_c[a] = 1'b1;
          end else if (is_mv_v) begin
            for (int unsigned j = 0; j < a; j++) begin
              if (r1_elig[j] && iq_out_ctl[j].valid && !iq_out_ctl[j].illegal && !iq_out_ctl[j].fp_dst_fp) begin
                if (iq_out_ctl[j].reg_write && (iq_out_ctl[j].rd == mv_src_v)) older_wr_v = 1'b1;
                if (CORE_DUAL_DST && iq_out_ctl[j].is_fused && iq_out_ctl[j].fus_dst2_v &&
                    (iq_out_ctl[j].fus_rd2 == mv_src_v)) older_wr_v = 1'b1;
              end
              if (r1_elig[j] && iq_out_is_swap_c[j]) older_wr_v = 1'b1;
            end
            if (!older_wr_v && !iq_out_is_swap_c[a]) begin
              r1_mv_elim_c[a] = 1'b1;
              r1_mv_src_c[a]  = mv_src_v;
            end
          end
        end

        // Prefix tag, UVRF, journal, BOT & MBR budget sizing for u_rename Stage 1.
        tag_run_v        = 5'd0;
        cap_ok_v         = 1'b1;
        tcnt_v           = {CORE_POP_CNT_W{1'b0}};
        r1_take_uv_cnt_c = {CORE_UVRF_FCNT_W{1'b0}};
        begin
          logic [CORE_POP_CNT_W-1:0] bot_run_v, mbr_run_v, bcnt_v, mcnt_v;
          logic [CORE_BOT_CNT_W:0]   bot_need_v;
          logic [CORE_MBR_CNT_W:0]   mbr_need_v;
          logic [4:0]                uv_run_v;
          logic                      need_uv_v;
          logic                      is_ctrl_cand_v, is_mbr_cand_v;
          bot_run_v = {CORE_POP_CNT_W{1'b0}};
          mbr_run_v = {CORE_POP_CNT_W{1'b0}};
          bcnt_v    = {CORE_POP_CNT_W{1'b0}};
          mcnt_v    = {CORE_POP_CNT_W{1'b0}};
          uv_run_v  = 5'd0;
          for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
            c_v = iq_out_ctl[a];
            need_uv_v = CORE_UVRF_EN && c_v.reg_write && c_v.fp_dst_fp;
            need1_v = c_v.reg_write &&
                      ((CORE_UVRF_EN ? 1'b0 : c_v.fp_dst_fp) ||
                       (!c_v.fp_dst_fp && ((c_v.rd != 5'd0) || cvm_iq_out_reg_ext_w[a][0]) &&
                        !r1_zero_elim_c[a] && !r1_mv_elim_c[a]));
            need2_v = ((a == 0) && r1_cas_q_has_dst2_c) ||
                      (CORE_DUAL_DST && c_v.is_fused && c_v.fus_dst2_v && (c_v.fus_rd2 != 5'd0));
            tag_run_v = tag_run_v + 5'(need1_v) + 5'(need2_v);
            uv_run_v  = uv_run_v  + 5'(need_uv_v);
            is_ctrl_cand_v = fe_bpu_en_i && c_v.valid && !c_v.illegal &&
                             (c_v.is_branch || c_v.is_jal || c_v.is_jalr);
            is_mbr_cand_v  = CORE_FUSION_2TO1 && is_ctrl_cand_v && c_v.is_fused &&
                             ((c_v.fus_kind == 5'd12) || (c_v.fus_kind == 5'd15));
            bot_run_v = bot_run_v + CORE_POP_CNT_W'(is_ctrl_cand_v);
            mbr_run_v = mbr_run_v + CORE_POP_CNT_W'(is_mbr_cand_v);
            bot_need_v = {1'b0, bot_cnt_q} +
                         (r1_valid_q[0] ? (CORE_BOT_CNT_W+1)'(r1_bot_cnt_q) : '0) +
                         (CORE_BOT_CNT_W+1)'(bot_run_v);
            mbr_need_v = {1'b0, mbr_used_now_c} +
                         (r1_valid_q[0] ? (CORE_MBR_CNT_W+1)'(r1_mbr_cnt_q) : '0) +
                         (CORE_MBR_CNT_W+1)'(mbr_run_v);
            if (!r1_elig[a] ||
                ((CORE_TAG_W+1)'(tag_run_v) > ren_free_count) ||
                ($bits(ren_journal_free_count)'(tag_run_v) > ren_journal_free_count) ||
                (CORE_UVRF_EN && (CORE_UVRF_FCNT_W'(uv_run_v) > uv_free_eff_c)) ||
                (fe_bpu_en_i && (bot_need_v > (CORE_BOT_CNT_W+1)'(CORE_BOT_N))) ||
                (CORE_FUSION_2TO1 && fe_bpu_en_i && (mbr_need_v > (CORE_MBR_CNT_W+1)'(CORE_MBR_N)))) begin
              cap_ok_v = 1'b0;
            end
            r1_take_mask_c[a] = cap_ok_v;
            if (cap_ok_v) begin
              tcnt_v = tcnt_v + CORE_POP_CNT_W'(1);
              if (need_uv_v)      r1_take_uv_cnt_c = r1_take_uv_cnt_c + CORE_UVRF_FCNT_W'(1);
              if (is_ctrl_cand_v) bcnt_v = bcnt_v + CORE_POP_CNT_W'(1);
              if (is_mbr_cand_v)  mcnt_v = mcnt_v + CORE_POP_CNT_W'(1);
            end
          end
          r1_take_bot_cnt_c = bcnt_v;
          r1_take_mbr_cnt_c = mcnt_v;
        end
        r1_take_cnt_c    = tcnt_v;
        r1_has_special_c = r1_take_mask_c[0] && (r1_lane_sp[0] || r1_is_cas_q[0]);

        // Stage-R1 rename inputs aligned with mosaic_dispatch pin formulas.
        // When CORE_UVRF_EN == 1, FP destinations/sources are renamed by u_uvrf (Stage R2)
        // and masked to x0 in u_rename so u_rename allocates 0 integer PRF tags for FP.
        for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
          c_v    = iq_out_ctl[a];
          elim_a = r1_zero_elim_c[a] || r1_mv_elim_c[a];
          r1_alloc_req_c[a]    = r1_take_mask_c[a];
          r1_alloc_rd_c[a]     = (c_v.reg_write && !(CORE_UVRF_EN && c_v.fp_dst_fp)) ? c_v.rd : 5'd0;
          r1_alloc_is_fp_c[a]  = !CORE_UVRF_EN && c_v.fp_dst_fp && c_v.reg_write;
          r1_alloc_rd_ext_c[a] = c_v.reg_write && !c_v.fp_dst_fp && cvm_iq_out_reg_ext_w[a][0];
          r1_rs_addr_c[3*a + 0]     = (elim_a || (c_v.is_system && c_v.csr_imm_form) ||
                                       (CORE_UVRF_EN && c_v.fp_src1_fp))
                                      ? 5'd0 : (c_v.uses_rs1 ? c_v.rs1 : 5'd0);
          r1_rs_addr_c[3*a + 1]     = (elim_a || (CORE_UVRF_EN && c_v.fp_src2_fp))
                                      ? 5'd0 : (c_v.uses_rs2 ? c_v.rs2 : 5'd0);
          r1_rs_addr_c[3*a + 2]     = (elim_a || (CORE_UVRF_EN && c_v.is_fp))
                                      ? 5'd0 : (c_v.uses_rs3 ? c_v.rs3 : 5'd0);
          r1_rs_is_fp_c[3*a + 0]    = !CORE_UVRF_EN && !elim_a && c_v.uses_rs1 && c_v.fp_src1_fp;
          r1_rs_is_fp_c[3*a + 1]    = !CORE_UVRF_EN && !elim_a && c_v.uses_rs2 && c_v.fp_src2_fp;
          r1_rs_is_fp_c[3*a + 2]    = !CORE_UVRF_EN && !elim_a && c_v.uses_rs3 && c_v.is_fp;
          r1_rs_addr_ext_c[3*a + 0] = !elim_a && !(c_v.is_system && c_v.csr_imm_form) &&
                                      c_v.uses_rs1 && !c_v.fp_src1_fp && cvm_iq_out_reg_ext_w[a][1];
          r1_rs_addr_ext_c[3*a + 1] = !elim_a && c_v.uses_rs2 && !c_v.fp_src2_fp && cvm_iq_out_reg_ext_w[a][2];
          r1_rs_addr_ext_c[3*a + 2] = !elim_a && c_v.uses_rs3 && !c_v.is_fp      && cvm_iq_out_reg_ext_w[a][3];
          bsum_v = {1'b0, r1_bank_ptr_q} + (CORE_BANK_W+1)'(a);
          r1_bias_bank_c[a] = (CORE_BANKS <= 1) ? {CORE_BANK_W{1'b0}}
                            : ((bsum_v >= (CORE_BANK_W+1)'(CORE_BANKS))
                               ? CORE_BANK_W'(bsum_v - (CORE_BANK_W+1)'(CORE_BANKS))
                               : bsum_v[CORE_BANK_W-1:0]);
        end
      end

      assign r1_fire_c    = !r1_blk_new_c && r1_can_adv_c &&
                            !(r1_valid_q[0] && r1_is_special_q) &&
                            (r1_take_cnt_c != {CORE_POP_CNT_W{1'b0}});
      assign iq_pop_count = r1_fire_c ? r1_take_cnt_c : {CORE_POP_CNT_W{1'b0}};

      always_ff @(posedge clk) begin : core_ren_s1_ff
        if (rst) begin
          r1_cnt_q        <= {CORE_POP_CNT_W{1'b0}};
          r1_bot_cnt_q    <= {CORE_POP_CNT_W{1'b0}};
          r1_mbr_cnt_q    <= {CORE_POP_CNT_W{1'b0}};
          r1_uv_cnt_q     <= {CORE_UVRF_FCNT_W{1'b0}};
          r1_is_special_q <= 1'b0;
          r1_zero_elim_q  <= {CORE_ALLOC_N{1'b0}};
          r1_mv_elim_q    <= {CORE_ALLOC_N{1'b0}};
          r1_bank_ptr_q   <= {CORE_BANK_W{1'b0}};
          for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
            r1_valid_q[a]  <= 1'b0;
            r1_pc_q[a]     <= {CORE_XLEN{1'b0}};
            r1_ctl_q[a]    <= '0;
            r1_len_q[a]    <= 3'd0;
            r1_bits_q[a]   <= 32'd0;
            r1_mv_src_q[a] <= 5'd0;
          end
        end else if (r1_squash_c) begin
          r1_cnt_q        <= {CORE_POP_CNT_W{1'b0}};
          r1_bot_cnt_q    <= {CORE_POP_CNT_W{1'b0}};
          r1_mbr_cnt_q    <= {CORE_POP_CNT_W{1'b0}};
          r1_uv_cnt_q     <= {CORE_UVRF_FCNT_W{1'b0}};
          r1_is_special_q <= 1'b0;
          r1_zero_elim_q  <= {CORE_ALLOC_N{1'b0}};
          r1_mv_elim_q    <= {CORE_ALLOC_N{1'b0}};
          for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
            r1_valid_q[a] <= 1'b0;
          end
        end else if (r1_can_adv_c) begin
          if (r1_fire_c) begin
            logic [CORE_BANK_W:0] bp_nxt;
            r1_cnt_q        <= r1_take_cnt_c;
            r1_bot_cnt_q    <= r1_take_bot_cnt_c;
            r1_mbr_cnt_q    <= r1_take_mbr_cnt_c;
            r1_uv_cnt_q     <= r1_take_uv_cnt_c;
            r1_is_special_q <= r1_has_special_c;
            r1_zero_elim_q  <= r1_zero_elim_c & r1_take_mask_c;
            r1_mv_elim_q    <= r1_mv_elim_c   & r1_take_mask_c;
            bp_nxt = {1'b0, r1_bank_ptr_q} + (CORE_BANK_W+1)'(r1_take_cnt_c);
            if (CORE_BANKS > 1) begin
              r1_bank_ptr_q <= (bp_nxt >= (CORE_BANK_W+1)'(CORE_BANKS))
                               ? CORE_BANK_W'(bp_nxt - (CORE_BANK_W+1)'(CORE_BANKS))
                               : bp_nxt[CORE_BANK_W-1:0];
            end
            for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
              r1_valid_q[a]  <= r1_take_mask_c[a];
              r1_pc_q[a]     <= iq_out_pc[a];
              r1_ctl_q[a]    <= iq_out_ctl[a];
              r1_len_q[a]    <= iq_out_len[a];
              r1_bits_q[a]   <= iq_out_bits[a];
              r1_mv_src_q[a] <= r1_mv_src_c[a];
            end
          end else begin
            r1_cnt_q        <= {CORE_POP_CNT_W{1'b0}};
            r1_bot_cnt_q    <= {CORE_POP_CNT_W{1'b0}};
            r1_mbr_cnt_q    <= {CORE_POP_CNT_W{1'b0}};
            r1_uv_cnt_q     <= {CORE_UVRF_FCNT_W{1'b0}};
            r1_is_special_q <= 1'b0;
            r1_zero_elim_q  <= {CORE_ALLOC_N{1'b0}};
            r1_mv_elim_q    <= {CORE_ALLOC_N{1'b0}};
            for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
              r1_valid_q[a] <= 1'b0;
            end
          end
        end
      end

      for (genvar a = 0; a < CORE_ALLOC_N; a++) begin : g_p1_wire
        assign dbuf_valid[a] = r1_valid_q[a];
        assign dbuf_pc[a]    = r1_pc_q[a];
        assign dbuf_ctl[a]   = r1_ctl_q[a];
        assign dbuf_len[a]   = r1_len_q[a];
        assign dbuf_bits[a]  = r1_bits_q[a];
      end
    end
  endgenerate

  // Speculative/Architectural RAS overlay + Prediction FIFO + Compact BOT/MBR state
  for (genvar lane = 0; lane < CORE_RET_N; lane++) begin : g_fe_ret_ctrl
    logic [CORE_BOT_W-1:0] hb_w;
    assign hb_w                      = fe_rob_bot_idx_q[rob_head_index[lane]];
    assign fe_head_is_ctrl_c[lane]   = fe_bpu_en_i && rob_head_valid[lane] &&
                                       fe_rob_is_ctrl_q[rob_head_index[lane]] &&
                                       (rob_slot_gen_q[rob_head_index[lane]] == rob_head_gen[lane]);
    assign fe_head_res_ready_c[lane] = fe_head_is_ctrl_c[lane] &&
                                       bot_res_valid_q[hb_w];
`ifdef MOSAIC_FE_MUTANT_NO_MISPRED_RECOVER
    assign fe_head_mispred_c[lane]    = 1'b0;
    assign fe_head_unrec_misp_c[lane] = 1'b0;
`else
    assign fe_head_mispred_c[lane]    = fe_head_res_ready_c[lane] &&
                                        bot_misp_q[hb_w];
    assign fe_head_unrec_misp_c[lane] = fe_head_mispred_c[lane] &&
                                        !bot_recovered_q[hb_w];
`endif
  end
  assign fe_head0_is_ctrl_c   = fe_head_is_ctrl_c[0];
  assign fe_head0_res_ready_c = fe_head_res_ready_c[0];
  assign fe_head0_wait_res_c  = fe_head0_is_ctrl_c && !fe_head0_res_ready_c;
  assign fe_head0_mispred_c   = fe_head_mispred_c[0];
  assign fe_head0_unrec_misp_c = fe_head_unrec_misp_c[0];

  always_comb begin
    logic br_found_v, misp_found_v;
    logic is_prio_v, is_misp_v;
    logic [CORE_BOT_W-1:0] cb_v;
    fe_cmt_ctrl_valid_c = 1'b0;
    fe_cmt_ctrl_idx_c   = rob_head_index[0];
    fe_cmt_ctrl_pc_c    = rob_br_pc_c[0];
    fe_cmt_ctrl_misp_c  = 1'b0;
    br_found_v          = 1'b0;
    misp_found_v        = 1'b0;
    is_prio_v           = 1'b0;
    is_misp_v           = 1'b0;
    cb_v                = {CORE_BOT_W{1'b0}};
    for (int unsigned l = 0; l < CORE_RET_N; l++) begin
      if (fe_head_is_ctrl_c[l] && fe_head_res_ready_c[l] &&
          rob_retire_ack[l] && !trap_decision && !redirect_valid) begin
        cb_v      = fe_rob_bot_idx_q[rob_head_index[l]];
        is_misp_v = fe_head_mispred_c[l];
        is_prio_v = bot_is_branch_q[cb_v] ||
                    bot_is_jalr_q[cb_v] ||
                    is_misp_v;
        if (!fe_cmt_ctrl_valid_c ||
            (!misp_found_v && is_misp_v) ||
            (!misp_found_v && !br_found_v && is_prio_v)) begin
          fe_cmt_ctrl_valid_c = 1'b1;
          fe_cmt_ctrl_idx_c   = rob_head_index[l];
          fe_cmt_ctrl_pc_c    = rob_br_pc_c[l];
          fe_cmt_ctrl_misp_c  = is_misp_v;
          if (is_prio_v) br_found_v   = 1'b1;
          if (is_misp_v) misp_found_v = 1'b1;
        end
      end
    end
  end

  always_ff @(posedge clk) begin
    if (rst || !fe_bpu_en_i) begin
      fe_aras_sp_q  <= 5'd0;
      fe_sras_sp_q  <= 5'd0;
      fe_sras_ovf_q <= 1'b0;
      for (int i = 0; i < 16; i++) begin
        fe_aras_mem_q[i] <= {CORE_XLEN{1'b0}};
        fe_sras_mem_q[i] <= {CORE_XLEN{1'b0}};
      end
    end else begin
      logic [4:0] next_aras_sp_v;
      logic [CORE_XLEN-1:0] next_aras_mem_v [0:15];
      fe_sras_ovf_q  <= 1'b0;
      next_aras_sp_v = fe_aras_sp_q;
      for (int i = 0; i < 16; i++) next_aras_mem_v[i] = fe_aras_mem_q[i];

      for (int unsigned l = 0; l < CORE_RET_N; l++) begin
        if (fe_head_is_ctrl_c[l] && fe_head_res_ready_c[l] &&
            rob_retire_ack[l] && !trap_decision && !redirect_valid) begin
          logic a_call, a_ret;
          logic [CORE_XLEN-1:0]  a_link;
          logic [CORE_BOT_W-1:0] a_bidx;
          a_bidx = fe_rob_bot_idx_q[rob_head_index[l]];
          a_call = bot_is_call_q[a_bidx];
          a_ret  = bot_is_ret_q[a_bidx];
          a_link = rob_br_pc_c[l] + CORE_XLEN'(bot_len_q[a_bidx]);
          if (a_ret && !a_call) begin
            if (next_aras_sp_v != 5'd0) next_aras_sp_v = next_aras_sp_v - 5'd1;
          end else if (a_call && !a_ret) begin
            if (next_aras_sp_v < 5'd16) begin
              next_aras_mem_v[next_aras_sp_v[3:0]] = a_link;
              next_aras_sp_v = next_aras_sp_v + 5'd1;
            end
          end else if (a_call && a_ret) begin
            if (next_aras_sp_v != 5'd0) begin
              next_aras_mem_v[next_aras_sp_v[3:0] - 4'd1] = a_link;
            end
          end
        end
      end

      fe_aras_sp_q <= (cvm_enter_pulse_w || cvm_exit_pulse_w) ? 5'd0 : next_aras_sp_v;
      for (int i = 0; i < 16; i++) fe_aras_mem_q[i] <= next_aras_mem_v[i];

      if (cvm_enter_pulse_w || cvm_exit_pulse_w) begin
        fe_sras_sp_q <= 5'd0;
      end else if (fetch_redir_valid) begin
        fe_sras_sp_q <= next_aras_sp_v;
        for (int i = 0; i < 16; i++) fe_sras_mem_q[i] <= next_aras_mem_v[i];
      end else if (br_rec_fire_c) begin
        fe_sras_sp_q <= br_ckpt_sras_sp_q[br_rec_id_c];
        if (br_ckpt_sras_sp_q[br_rec_id_c] != 5'd0) begin
          fe_sras_mem_q[br_ckpt_sras_sp_q[br_rec_id_c][3:0] - 4'd1] <= br_ckpt_sras_top_q[br_rec_id_c];
        end
      end else if (fe_pkt_push_fire_c && !fe_pkt_pmp_c[0] && !fe_pkt_fault_c[0]) begin
        logic s_found, s_push, s_pop;
        logic [CORE_XLEN-1:0] s_link;
        s_found = 1'b0;
        s_push  = 1'b0;
        s_pop   = 1'b0;
        s_link  = {CORE_XLEN{1'b0}};
        for (int unsigned l = 0; l < FE_PREFUS_W; l++) begin
          if (!s_found && (l < int'(fe_consumed_raw_cnt_c)) && fe_pkt_push_is_ctrl[l] &&
              (fe_pkt_push_ras_push[l] || fe_pkt_push_ras_pop[l])) begin
            s_found = 1'b1;
            s_push  = fe_pkt_push_ras_push[l];
            s_pop   = fe_pkt_push_ras_pop[l];
            s_link  = fe_pkt_push_link_pc[l];
          end
        end
        if (s_pop && !s_push) begin
          if (fe_sras_sp_q != 5'd0) fe_sras_sp_q <= fe_sras_sp_q - 5'd1;
        end else if (s_push && !s_pop) begin
          if (fe_sras_sp_q < 5'd16) begin
            fe_sras_mem_q[fe_sras_sp_q[3:0]] <= s_link;
            fe_sras_sp_q <= fe_sras_sp_q + 5'd1;
          end else begin
            fe_sras_ovf_q <= 1'b1;
          end
        end else if (s_push && s_pop) begin
          if (fe_sras_sp_q != 5'd0) begin
            fe_sras_mem_q[fe_sras_sp_q[3:0] - 4'd1] <= s_link;
          end
        end
      end else if (cvm_active_c && !chimera_inj_en_i && (cvm_sras_push_w || cvm_sras_pop_w)) begin
        if (cvm_sras_pop_w && !cvm_sras_push_w) begin
          if (fe_sras_sp_q != 5'd0) fe_sras_sp_q <= fe_sras_sp_q - 5'd1;
        end else if (cvm_sras_push_w && !cvm_sras_pop_w) begin
          if (fe_sras_sp_q < 5'd16) begin
            fe_sras_mem_q[fe_sras_sp_q[3:0]] <= cvm_sras_link_w;
            fe_sras_sp_q <= fe_sras_sp_q + 5'd1;
          end else begin
            fe_sras_ovf_q <= 1'b1;
          end
        end
      end
    end
  end

  function automatic logic core_br_cmp_fn(
      input logic [CORE_XLEN-1:0] lhs,
      input logic [CORE_XLEN-1:0] rhs,
      input logic [2:0]           funct
  );
    case (funct)
      3'b000:  core_br_cmp_fn = (lhs == rhs);
      3'b001:  core_br_cmp_fn = (lhs != rhs);
      3'b100:  core_br_cmp_fn = ($signed(lhs) < $signed(rhs));
      3'b101:  core_br_cmp_fn = ($signed(lhs) >= $signed(rhs));
      3'b110:  core_br_cmp_fn = (lhs < rhs);
      3'b111:  core_br_cmp_fn = (lhs >= rhs);
      default: core_br_cmp_fn = 1'b0;
    endcase
  endfunction

  // Wave 13A-6 / 20B: Shared combinational decode for fused LD+BR / ST+BR resolution
  // reading compact `MBR` (`mbr_*_q`) and `BOT` (`bot_*_q`).
  logic [3:0]             fe_mb_valid_c;
  logic [3:0]             fe_mb_fault_c;
  logic [3:0]             fe_mb_taken_c;
  logic [CORE_IDX_W-1:0]  fe_mb_idx_c [0:3];
  logic [CORE_XLEN-1:0]   fe_mb_tgt_c [0:3];

  always_comb begin : fe_mb_resolve_comb
    fe_mb_valid_c = 4'd0;
    fe_mb_fault_c = 4'd0;
    fe_mb_taken_c = 4'd0;
    for (int unsigned mb = 0; mb < 4; mb++) begin
      fe_mb_idx_c[mb] = {CORE_IDX_W{1'b0}};
      fe_mb_tgt_c[mb] = {CORE_XLEN{1'b0}};
    end
    if (CORE_FUSION_2TO1) begin
      for (int unsigned mb = 0; mb < 4; mb++) begin
        logic                   mb_fire_v, mb_fault_v, mb_taken_v;
        logic [CORE_IDX_W-1:0]  mb_idx_v;
        logic [CORE_RGEN_W-1:0] mb_gen_v;
        logic [CORE_BOT_W-1:0]  mb_bidx_v;
        logic [CORE_MBR_W-1:0]  mb_midx_v;
        logic [CORE_XLEN-1:0]   mb_lhs_v, mb_rhs_v, mb_tgt_v;
        mb_fire_v  = 1'b0;
        mb_fault_v = 1'b0;
        mb_taken_v = 1'b0;
        mb_idx_v   = {CORE_IDX_W{1'b0}};
        mb_gen_v   = {CORE_RGEN_W{1'b0}};
        mb_lhs_v   = {CORE_XLEN{1'b0}};
        mb_rhs_v   = {CORE_XLEN{1'b0}};
        case (mb)
          0: begin
            mb_idx_v   = CORE_IDX_W'(lq_result_id.rob_index);
            mb_gen_v   = CORE_RGEN_W'(lq_result_id.rob_gen);
            mb_midx_v  = rob_mbr_idx_q[mb_idx_v];
            mb_fire_v  = lq_result_valid;
            mb_fault_v = lq_result_fault;
            mb_lhs_v   = mbr_swap_q[mb_midx_v] ? mbr_cmp_val_q[mb_midx_v] : lq_result_data;
            mb_rhs_v   = mbr_swap_q[mb_midx_v] ? lq_result_data : mbr_cmp_val_q[mb_midx_v];
            mb_taken_v = core_br_cmp_fn(mb_lhs_v, mb_rhs_v, mbr_funct_q[mb_midx_v]);
          end
          1: begin
            mb_idx_v   = CORE_IDX_W'(lq_result2_id.rob_index);
            mb_gen_v   = CORE_RGEN_W'(lq_result2_id.rob_gen);
            mb_midx_v  = rob_mbr_idx_q[mb_idx_v];
            mb_fire_v  = CORE_DUAL_MEM && lq_result2_valid;
            mb_fault_v = lq_result2_fault;
            mb_lhs_v   = mbr_swap_q[mb_midx_v] ? mbr_cmp_val_q[mb_midx_v] : lq_result2_data;
            mb_rhs_v   = mbr_swap_q[mb_midx_v] ? lq_result2_data : mbr_cmp_val_q[mb_midx_v];
            mb_taken_v = core_br_cmp_fn(mb_lhs_v, mb_rhs_v, mbr_funct_q[mb_midx_v]);
          end
          2: begin
            mb_idx_v   = disp_mem_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
            mb_gen_v   = disp_mem_id[CORE_UOP_W +: CORE_RGEN_W];
            mb_midx_v  = rob_mbr_idx_q[mb_idx_v];
            mb_fire_v  = disp_mem_valid && disp_mem_ready && disp_mem_is_store && disp_mem_br_valid;
            mb_fault_v = disp_store_faults;
            mb_taken_v = disp_mem_br_taken;
          end
          default: begin
            if (CORE_LSU_2L1S && disp_mem3_valid && disp_mem3_ready &&
                disp_mem3_is_store && disp_mem3_br_valid) begin
              mb_idx_v   = disp_mem3_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
              mb_gen_v   = disp_mem3_id[CORE_UOP_W +: CORE_RGEN_W];
              mb_midx_v  = rob_mbr_idx_q[mb_idx_v];
              mb_fire_v  = 1'b1;
              mb_fault_v = disp_store3_faults;
              mb_taken_v = disp_mem3_br_taken;
            end else begin
              mb_idx_v   = disp_mem2_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
              mb_gen_v   = disp_mem2_id[CORE_UOP_W +: CORE_RGEN_W];
              mb_midx_v  = rob_mbr_idx_q[mb_idx_v];
              mb_fire_v  = CORE_DUAL_MEM && disp_mem2_valid && disp_mem2_ready &&
                           disp_mem2_is_store && disp_mem2_br_valid;
              mb_fault_v = disp_store2_faults;
              mb_taken_v = disp_mem2_br_taken;
            end
          end
        endcase
        mb_bidx_v = fe_rob_bot_idx_q[mb_idx_v];
        if (mb_fire_v && !redirect_valid &&
            !(br_rec_fire_c && CoreRobIsYounger(mb_idx_v, rob_head_index[0], br_rec_keep_cnt_c)) &&
            fe_rob_is_ctrl_q[mb_idx_v] && rob_mem_br_v_q[mb_idx_v] &&
            (rob_slot_gen_q[mb_idx_v] == mb_gen_v) && !bot_res_valid_q[mb_bidx_v]) begin
          if (mb_fault_v) begin
            mb_taken_v = bot_pred_taken_q[mb_bidx_v];
            mb_tgt_v   = bot_target_q[mb_bidx_v];
          end else begin
            mb_tgt_v   = mb_taken_v ? mbr_tgt_q[mb_midx_v] : mbr_fall_q[mb_midx_v];
          end
          fe_mb_valid_c[mb] = 1'b1;
          fe_mb_fault_c[mb] = mb_fault_v;
          fe_mb_taken_c[mb] = mb_taken_v;
          fe_mb_idx_c[mb]   = mb_idx_v;
          fe_mb_tgt_c[mb]   = mb_tgt_v;
        end
      end
    end
  end

  // Wave 21 Track 21-A: Packed stationary circular-ring enqueue buses for
  // bpu_upd_*_q, fe_pf_*_q, bot_*_q, and br_ckpt_*_q (replaces chained 4-port/
  // 8-port sequential dynamic write crossbars & 8x1024b SRAS shadow copies).

  logic [BPU_ENQ_CNT_W-1:0]  bpu_enq_n_c;
  logic [BPU_UPDQ_PTR_W-1:0] bpu_upd_head_nxt_c, bpu_upd_tail_nxt_c;
  logic [BPU_UPDQ_CNT_W-1:0] bpu_upd_cnt_nxt_c;
  logic [CORE_RET_N-1:0]     bpu_enq_is_br_c, bpu_enq_is_jmp_c, bpu_enq_is_cal_c;
  logic [CORE_RET_N-1:0]     bpu_enq_is_ret_c, bpu_enq_is_ind_c, bpu_enq_taken_c;
  logic [CORE_RET_N-1:0]     bpu_enq_misp_c, bpu_enq_lp_only_c;
  logic [CORE_XLEN-1:0]      bpu_enq_pc_c     [0:CORE_RET_N-1];
  logic [CORE_XLEN-1:0]      bpu_enq_tgt_c    [0:CORE_RET_N-1];
  logic [2:0]                bpu_enq_len_c    [0:CORE_RET_N-1];
  logic [63:0]               bpu_enq_ghr64_c  [0:CORE_RET_N-1];
  logic [63:0]               bpu_enq_ghr_hi_c [0:CORE_RET_N-1];
  logic [15:0]               bpu_enq_phr16_c  [0:CORE_RET_N-1];

  logic [CORE_ALLOC_N-1:0]       fe_pf_rd_is_br_c, fe_pf_rd_is_jal_c;
  logic [CORE_ALLOC_N-1:0]   fe_pf_rd_is_jlr_c, fe_pf_rd_is_cal_c, fe_pf_rd_is_ret_c;
  logic [2:0]                fe_pf_rd_len_c      [0:CORE_ALLOC_N-1];
  logic [63:0]               fe_pf_rd_ghr_c      [0:CORE_ALLOC_N-1];
  logic [63:0]               fe_pf_rd_ghr_hi_c   [0:CORE_ALLOC_N-1];
  logic [15:0]               fe_pf_rd_phr_c      [0:CORE_ALLOC_N-1];
  logic [CORE_ALLOC_N-1:0]   fe_pf_rd_pc_bit_c;
  logic [4:0]                fe_pf_rd_sras_sp_c  [0:CORE_ALLOC_N-1];
  logic [CORE_XLEN-1:0]      fe_pf_rd_sras_top_c [0:CORE_ALLOC_N-1];
  logic [CORE_ALLOC_N-1:0]   bot_enq_has_ckpt_c;
  logic [CORE_BR_CKPT_W-1:0] bot_enq_ckpt_id_c   [0:CORE_ALLOC_N-1];
  logic [CORE_IDX_W-1:0]     bot_enq_rob_idx_c   [0:CORE_ALLOC_N-1];
  logic [CORE_XLEN-1:0]      bot_enq_br_pc_c     [0:CORE_ALLOC_N-1];

  logic [FE_PFIFO_PTR_W-1:0]  fe_pf_tail_nxt_c;
  logic [FE_PFIFO_CNT_W-1:0]  fe_pf_cnt_nxt_c;
  logic [FE_PF_WR_MAX-1:0]    fe_pf_enq_taken_c, fe_pf_enq_is_br_c, fe_pf_enq_is_jal_c;
  logic [FE_PF_WR_MAX-1:0]    fe_pf_enq_is_jlr_c, fe_pf_enq_is_cal_c, fe_pf_enq_is_ret_c;
  logic [CORE_XLEN-1:0]       fe_pf_enq_target_c [0:FE_PF_WR_MAX-1];
  logic [2:0]                 fe_pf_enq_len_c    [0:FE_PF_WR_MAX-1];
  logic [63:0]                fe_pf_enq_ghr_c    [0:FE_PF_WR_MAX-1];
  logic [63:0]                fe_pf_enq_ghr_hi_c [0:FE_PF_WR_MAX-1];
  logic [15:0]                fe_pf_enq_phr_c    [0:FE_PF_WR_MAX-1];
  logic [1:0]                 fe_pf_enq_pc_bit_c;
  logic [4:0]                 fe_pf_enq_sras_sp_c  [0:1];
  logic [CORE_XLEN-1:0]       fe_pf_enq_sras_top_c [0:1];

  // Shared combinational BOT / MBR / FE_PFIFO allocation & pointer step
  always_comb begin : p_bot_mbr_alloc_comb
    logic [CORE_MBR_N-1:0]     mbr_avail_v;
    logic [CORE_MBR_CNT_W-1:0] mbr_used_v;
    logic [CORE_BOT_W-1:0]     b_head_v, b_tail_v;
    logic [CORE_BOT_CNT_W-1:0] b_cnt_v;
    logic [FE_PFIFO_PTR_W-1:0] pf_head_v;
    logic [FE_PFIFO_CNT_W-1:0] pf_cnt_v;
    logic [BOT_ENQ_CNT_W-1:0]  b_alloc_n_v;
    logic                      m_found_v;
    logic [CORE_MBR_W-1:0]     m_sel_v;

    mbr_avail_v = ~mbr_valid_q;
    mbr_used_v  = {CORE_MBR_CNT_W{1'b0}};
    m_found_v   = 1'b0;
    m_sel_v     = {CORE_MBR_W{1'b0}};
    for (int unsigned mi = 0; mi < CORE_MBR_N; mi++) begin
      if (mbr_valid_q[mi]) mbr_used_v = mbr_used_v + CORE_MBR_CNT_W'(1);
    end
    mbr_used_now_c = mbr_used_v;

    b_head_v    = bot_head_q;
    b_tail_v    = bot_tail_q;
    b_cnt_v     = bot_cnt_q;
    pf_head_v   = fe_pf_head_q;
    pf_cnt_v    = fe_pf_cnt_q;
    b_alloc_n_v = {BOT_ENQ_CNT_W{1'b0}};

    if (!rob_flush_pulse && !br_rec_fire_c) begin
      for (int unsigned l = 0; l < CORE_RET_N; l++) begin
        if (rob_retire_ack[l] && fe_rob_is_ctrl_q[rob_head_index[l]] &&
            (b_cnt_v != {CORE_BOT_CNT_W{1'b0}})) begin
          b_head_v = b_head_v + CORE_BOT_W'(1);
          b_cnt_v  = b_cnt_v - CORE_BOT_CNT_W'(1);
        end
      end
    end
    bot_head_after_ret_c = b_head_v;

    for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
      bot_alloc_take_c[a] = 1'b0;
      bot_alloc_id_c[a]   = b_tail_v;
      mbr_alloc_take_c[a] = 1'b0;
      mbr_alloc_id_c[a]   = {CORE_MBR_W{1'b0}};
      if (fe_bpu_en_i && !rob_flush_pulse && !br_rec_fire_c &&
          desc_wr_valid[a] && dbuf_ctl[a].valid && !dbuf_ctl[a].illegal &&
          (dbuf_ctl[a].is_branch || dbuf_ctl[a].is_jal || dbuf_ctl[a].is_jalr) &&
          (pf_cnt_v > {FE_PFIFO_CNT_W{1'b0}}) &&
          (b_cnt_v < CORE_BOT_CNT_W'(CORE_BOT_N))) begin
        bot_alloc_take_c[a] = 1'b1;
        bot_alloc_id_c[a]   = b_tail_v;
        b_tail_v    = b_tail_v + CORE_BOT_W'(1);
        b_cnt_v     = b_cnt_v + CORE_BOT_CNT_W'(1);
        b_alloc_n_v = b_alloc_n_v + BOT_ENQ_CNT_W'(1);
        pf_head_v   = (pf_head_v + FE_PFIFO_PTR_W'(1)) & FE_PFIFO_PTR_W'(FE_PFIFO_N - 1);
        pf_cnt_v    = pf_cnt_v - FE_PFIFO_CNT_W'(1);
        if (CORE_FUSION_2TO1 && dbuf_ctl[a].is_fused &&
            ((dbuf_ctl[a].fus_kind == 5'd12) || (dbuf_ctl[a].fus_kind == 5'd15))) begin
          m_found_v = 1'b0;
          m_sel_v   = {CORE_MBR_W{1'b0}};
          for (int unsigned mi = 0; mi < CORE_MBR_N; mi++) begin
            if (!m_found_v && mbr_avail_v[mi]) begin
              m_found_v = 1'b1;
              m_sel_v   = CORE_MBR_W'(mi);
            end
          end
          if (m_found_v) begin
            mbr_avail_v[m_sel_v] = 1'b0;
            mbr_alloc_take_c[a]  = 1'b1;
            mbr_alloc_id_c[a]    = m_sel_v;
          end
        end
      end
    end
    bot_alloc_n_c            = b_alloc_n_v;
    bot_tail_after_alloc_c   = b_tail_v;
    bot_cnt_after_alloc_c    = b_cnt_v;
    fe_pf_head_after_alloc_c = pf_head_v;
    fe_pf_cnt_after_alloc_c  = pf_cnt_v;
  end

  // Packed BPU training queue enqueue (shared by reset control & unreset payload FFs)
  always_comb begin : bpu_upd_enq_comb
    logic [BPU_UPDQ_PTR_W-1:0] u_head_v, u_tail_v;
    logic [BPU_UPDQ_CNT_W-1:0] u_cnt_v;
    logic [BPU_ENQ_CNT_W-1:0]  enq_n_v;
    logic                      trained_v, need_upd_v, bypass_this_v;
    logic [CORE_BOT_W-1:0]     ub_v;
    logic [CORE_IDX_W-1:0]     ridx_v;
    logic [BPU_ENQ_W-1:0]      ek_v;
    u_head_v          = bpu_upd_head_q;
    u_tail_v          = bpu_upd_tail_q;
    u_cnt_v           = bpu_upd_cnt_q;
    enq_n_v           = {BPU_ENQ_CNT_W{1'b0}};
    trained_v         = 1'b0;
    need_upd_v        = 1'b0;
    bypass_this_v     = 1'b0;
    ub_v              = {CORE_BOT_W{1'b0}};
    ridx_v            = {CORE_IDX_W{1'b0}};
    ek_v              = {BPU_ENQ_W{1'b0}};
    bpu_enq_n_c       = {BPU_ENQ_CNT_W{1'b0}};
    bpu_upd_head_nxt_c = bpu_upd_head_q;
    bpu_upd_tail_nxt_c = bpu_upd_tail_q;
    bpu_upd_cnt_nxt_c  = bpu_upd_cnt_q;
    bpu_enq_is_br_c   = {CORE_RET_N{1'b0}};
    bpu_enq_is_jmp_c  = {CORE_RET_N{1'b0}};
    bpu_enq_is_cal_c  = {CORE_RET_N{1'b0}};
    bpu_enq_is_ret_c  = {CORE_RET_N{1'b0}};
    bpu_enq_is_ind_c  = {CORE_RET_N{1'b0}};
    bpu_enq_taken_c   = {CORE_RET_N{1'b0}};
    bpu_enq_misp_c    = {CORE_RET_N{1'b0}};
    bpu_enq_lp_only_c = {CORE_RET_N{1'b0}};
    for (int unsigned k = 0; k < CORE_RET_N; k++) begin
      bpu_enq_pc_c[k]     = {CORE_XLEN{1'b0}};
      bpu_enq_tgt_c[k]    = {CORE_XLEN{1'b0}};
      bpu_enq_len_c[k]    = 3'd4;
      bpu_enq_ghr64_c[k]  = 64'd0;
      bpu_enq_ghr_hi_c[k] = 64'd0;
      bpu_enq_phr16_c[k]  = 16'd0;
    end
    if (CORE_BPU_UPD_Q && fe_bpu_en_i) begin
      if (bpu_upd_pop_c && (u_cnt_v != {BPU_UPDQ_CNT_W{1'b0}})) begin
        u_head_v = u_head_v + BPU_UPDQ_PTR_W'(1);
        u_cnt_v  = u_cnt_v - BPU_UPDQ_CNT_W'(1);
      end
      for (int unsigned l = 0; l < CORE_RET_N; l++) begin
        ridx_v     = rob_head_index[l];
        ub_v       = fe_rob_bot_idx_q[ridx_v];
        trained_v  = CORE_BR_EXEC_RECOVER && bot_bpu_trained_q[ub_v];
        need_upd_v = !trained_v || bot_is_branch_q[ub_v];
        bypass_this_v = (bpu_upd_cnt_q == {BPU_UPDQ_CNT_W{1'b0}}) &&
                        !(CORE_BR_EXEC_RECOVER && bpu_misp_upd_v_q && !fe_pred_upd_block_misp_c) &&
                        !bpu_upd_pop_c && fe_pred_upd_valid_c &&
                        (ridx_v == bpu_bypass_idx_c);
        if (fe_head_is_ctrl_c[l] && fe_head_res_ready_c[l] && need_upd_v &&
            rob_retire_ack[l] && !trap_decision && !redirect_valid &&
            !bypass_this_v && (u_cnt_v < BPU_UPDQ_CNT_W'(BPU_UPDQ_N))) begin
          ek_v = (CORE_RET_N > 1) ? enq_n_v[BPU_ENQ_W-1:0] : {BPU_ENQ_W{1'b0}};
          bpu_enq_is_br_c[ek_v]   = bot_is_branch_q[ub_v];
          bpu_enq_is_jmp_c[ek_v]  = bot_is_jal_q[ub_v] || bot_is_jalr_q[ub_v];
          bpu_enq_is_cal_c[ek_v]  = bot_is_call_q[ub_v];
          bpu_enq_is_ret_c[ek_v]  = bot_is_ret_q[ub_v];
          bpu_enq_is_ind_c[ek_v]  = bot_is_jalr_q[ub_v] && !bot_is_ret_q[ub_v];
          bpu_enq_taken_c[ek_v]   = bot_res_taken_q[ub_v];
          bpu_enq_misp_c[ek_v]    = fe_head_mispred_c[l];
          bpu_enq_lp_only_c[ek_v] = trained_v;
          bpu_enq_pc_c[ek_v]      = cvm_bot_is_cvm_w[ub_v] ? cvm_bot_bpu_pc_w[ub_v] : rob_br_pc_c[l];
          bpu_enq_tgt_c[ek_v]     = bot_target_q[ub_v];
          bpu_enq_len_c[ek_v]     = bot_len_q[ub_v];
          bpu_enq_ghr64_c[ek_v]   = bot_ghr_q[ub_v];
          bpu_enq_ghr_hi_c[ek_v]  = bot_ghr_hi_q[ub_v];
          bpu_enq_phr16_c[ek_v]   = bot_phr_q[ub_v];
          enq_n_v  = enq_n_v + BPU_ENQ_CNT_W'(1);
          u_tail_v = u_tail_v + BPU_UPDQ_PTR_W'(1);
          u_cnt_v  = u_cnt_v + BPU_UPDQ_CNT_W'(1);
        end
      end
    end
    bpu_enq_n_c        = enq_n_v;
    bpu_upd_head_nxt_c = u_head_v;
    bpu_upd_tail_nxt_c = u_tail_v;
    bpu_upd_cnt_nxt_c  = u_cnt_v;
  end

  // Packed BOT / checkpoint allocation data (pre-reads FE_PFIFO head+0..CORE_ALLOC_N-1 once)
  always_comb begin : bot_enq_pack_comb
    logic [BOT_ENQ_CNT_W-1:0]  bk_v;
    logic [FE_PFIFO_PTR_W-1:0] rp_v;
    logic [BOT_ENQ_W-1:0]      bi_v;
    bk_v               = {BOT_ENQ_CNT_W{1'b0}};
    rp_v               = {FE_PFIFO_PTR_W{1'b0}};
    bi_v               = {BOT_ENQ_W{1'b0}};
    bot_enq_has_ckpt_c = {CORE_ALLOC_N{1'b0}};
    for (int unsigned k = 0; k < CORE_ALLOC_N; k++) begin
      rp_v = (fe_pf_head_q + FE_PFIFO_PTR_W'(k)) & FE_PFIFO_PTR_W'(FE_PFIFO_N - 1);
      fe_pf_rd_taken_c[k]    = fe_pf_taken_q[rp_v];
      fe_pf_rd_is_br_c[k]    = fe_pf_is_br_q[rp_v];
      fe_pf_rd_is_jal_c[k]   = fe_pf_is_jal_q[rp_v];
      fe_pf_rd_is_jlr_c[k]   = fe_pf_is_jlr_q[rp_v];
      fe_pf_rd_is_cal_c[k]   = fe_pf_is_cal_q[rp_v];
      fe_pf_rd_is_ret_c[k]   = fe_pf_is_ret_q[rp_v];
      fe_pf_rd_target_c[k]   = fe_pf_target_q[rp_v];
      fe_pf_rd_len_c[k]      = fe_pf_len_q[rp_v];
      fe_pf_rd_ghr_c[k]      = fe_pf_ghr_q[rp_v];
      fe_pf_rd_ghr_hi_c[k]   = fe_pf_ghr_hi_q[rp_v];
      fe_pf_rd_phr_c[k]      = fe_pf_phr_q[rp_v];
      fe_pf_rd_pc_bit_c[k]   = fe_pf_pc_bit_q[rp_v];
      fe_pf_rd_sras_sp_c[k]  = fe_pf_sras_sp_q[rp_v];
      fe_pf_rd_sras_top_c[k] = fe_pf_sras_top_q[rp_v];
      bot_enq_ckpt_id_c[k]   = {CORE_BR_CKPT_W{1'b0}};
      bot_enq_rob_idx_c[k]   = {CORE_IDX_W{1'b0}};
      bot_enq_br_pc_c[k]     = {CORE_XLEN{1'b0}};
    end
    for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
      if (bot_alloc_take_c[a]) begin
        bi_v = (CORE_ALLOC_N > 1) ? bk_v[BOT_ENQ_W-1:0] : {BOT_ENQ_W{1'b0}};
        bot_enq_has_ckpt_c[bi_v] = CORE_BR_EXEC_RECOVER && br_ckpt_take_c[a];
        bot_enq_ckpt_id_c[bi_v]  = br_ckpt_id_flat_c[a*CORE_BR_CKPT_W +: CORE_BR_CKPT_W];
        bot_enq_rob_idx_c[bi_v]  = desc_wr_index[a];
        bot_enq_br_pc_c[bi_v]    = dbuf_pc[a] +
                                   (CORE_FUSION_2TO1
                                    ? CORE_XLEN'((dbuf_ctl[a].is_fused && !cvm_dbuf_from_bridge_w[a] && !chimera_inj_en_i)
                                                 ? dbuf_ctl[a].fus_len0 : 3'd0)
                                    : {CORE_XLEN{1'b0}});
        bk_v = bk_v + BOT_ENQ_CNT_W'(1);
      end
    end
  end

  // Packed FE_PFIFO enqueue (at most 2 ctrls in fast-fetch; avoids 8x1024b SRAS shadow array)
  always_comb begin : fe_pf_enq_comb
    logic [FE_PFIFO_CNT_W-1:0]  cnt_v;
    logic [FE_PF_ENQ_CNT_W-1:0] enq_n_v;
    logic                       c0_v, c1_v;
    logic [FE_PREFUS_IDX_W-1:0] c0_l, c1_l;
    logic                       ras_ok_v, c0_wr_v;
    logic [3:0]                 c0_wr_idx_v;
    logic [4:0]                 sp0_v, sp1_v, sp2_v;
    logic [CORE_XLEN-1:0]       top0_v, top1_v, top2_v;
    logic                       c0_is_br_v, c0_taken_v, c0_pbit_v;
    logic                       gl_call_v, gl_ret_v;
    logic [1:0]                 gl_bpu_pc21_v;
    /* verilator lint_off UNUSEDSIGNAL */
    fe_predec_t                 gp;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [FE_PF_WR_W-1:0]      pk_v;
    cnt_v              = fe_pf_cnt_after_alloc_c;
    enq_n_v            = {FE_PF_ENQ_CNT_W{1'b0}};
    c0_v               = 1'b0;
    c1_v               = 1'b0;
    c0_l               = {FE_PREFUS_IDX_W{1'b0}};
    c1_l               = {FE_PREFUS_IDX_W{1'b0}};
    ras_ok_v           = 1'b0;
    c0_wr_v            = 1'b0;
    c0_wr_idx_v        = 4'd0;
    sp0_v              = 5'd0;
    sp1_v              = 5'd0;
    sp2_v              = 5'd0;
    top0_v             = {CORE_XLEN{1'b0}};
    top1_v             = {CORE_XLEN{1'b0}};
    top2_v             = {CORE_XLEN{1'b0}};
    c0_is_br_v         = 1'b0;
    c0_taken_v         = 1'b0;
    c0_pbit_v          = 1'b0;
    gl_call_v          = 1'b0;
    gl_ret_v           = 1'b0;
    gl_bpu_pc21_v      = 2'd0;
    gp                 = '0;
    pk_v               = {FE_PF_WR_W{1'b0}};
    fe_pf_enq_n_c      = {FE_PF_ENQ_CNT_W{1'b0}};
    fe_pf_tail_nxt_c   = fe_pf_tail_q;
    fe_pf_cnt_nxt_c    = fe_pf_cnt_after_alloc_c;
    fe_pf_enq_taken_c  = {FE_PF_WR_MAX{1'b0}};
    fe_pf_enq_is_br_c  = {FE_PF_WR_MAX{1'b0}};
    fe_pf_enq_is_jal_c = {FE_PF_WR_MAX{1'b0}};
    fe_pf_enq_is_jlr_c = {FE_PF_WR_MAX{1'b0}};
    fe_pf_enq_is_cal_c = {FE_PF_WR_MAX{1'b0}};
    fe_pf_enq_is_ret_c = {FE_PF_WR_MAX{1'b0}};
    for (int unsigned k = 0; k < FE_PF_WR_MAX; k++) begin
      fe_pf_enq_target_c[k] = {CORE_XLEN{1'b0}};
      fe_pf_enq_len_c[k]    = 3'd4;
      fe_pf_enq_ghr_c[k]    = 64'd0;
      fe_pf_enq_ghr_hi_c[k] = 64'd0;
      fe_pf_enq_phr_c[k]    = 16'd0;
    end
    fe_pf_enq_pc_bit_c = 2'd0;
    for (int unsigned k = 0; k < 2; k++) begin
      fe_pf_enq_sras_sp_c[k]  = 5'd0;
      fe_pf_enq_sras_top_c[k] = {CORE_XLEN{1'b0}};
    end

    if (fe_bpu_en_i && !dbuf_purge && iq_push_valid) begin
      if (eff_chimera_inj_en_c) begin
        // Wave 23 (P1-6) + Wave 27 Phase 1B: Enqueue Chimera VM injected branches with
        // real TAGE/RAS/iBTB predictions, CALL/RET hints, folded BPU PC-bit, and post-branch SRAS snapshot.
        sp0_v  = fe_sras_sp_q;
        top0_v = (sp0_v != 5'd0) ? fe_sras_mem_q[sp0_v[3:0] - 4'd1] : {CORE_XLEN{1'b0}};
        for (int unsigned gl = 0; gl < CORE_DECODE_W; gl++) begin
          if ((gl < int'(iq_push_count)) && iq_in_ctl[gl].valid && !iq_in_ctl[gl].illegal &&
              (iq_in_ctl[gl].is_branch || iq_in_ctl[gl].is_jal || iq_in_ctl[gl].is_jalr) &&
              (cnt_v < FE_PFIFO_CNT_W'(FE_PFIFO_N))) begin
            gl_call_v     = !chimera_inj_en_i && cvm_inj_is_call_w[gl];
            gl_ret_v      = !chimera_inj_en_i && cvm_inj_is_ret_w[gl];
            gl_bpu_pc21_v = !chimera_inj_en_i ? cvm_inj_bpu_pc21_w : iq_in_pc[gl][2:1];
            pk_v = enq_n_v[FE_PF_WR_W-1:0];
            fe_pf_enq_taken_c[pk_v]  = cvm_inj_pred_taken_w[gl];
            fe_pf_enq_target_c[pk_v] = cvm_inj_pred_taken_w[gl]
                                     ? cvm_inj_pred_target_w[gl*CORE_XLEN +: CORE_XLEN]
                                     : (iq_in_pc[gl] + CORE_XLEN'(iq_in_len[gl]));
            fe_pf_enq_len_c[pk_v]    = iq_in_len[gl];
            fe_pf_enq_is_br_c[pk_v]  = iq_in_ctl[gl].is_branch;
            fe_pf_enq_is_jal_c[pk_v] = iq_in_ctl[gl].is_jal;
            fe_pf_enq_is_jlr_c[pk_v] = iq_in_ctl[gl].is_jalr;
            fe_pf_enq_is_cal_c[pk_v] = gl_call_v;
            fe_pf_enq_is_ret_c[pk_v] = gl_ret_v;
            fe_pf_enq_ghr_c[pk_v]    = fe_pred_spec_ghr64_w;
            fe_pf_enq_ghr_hi_c[pk_v] = fe_pred_spec_ghr_hi_w;
            fe_pf_enq_phr_c[pk_v]    = fe_pred_spec_phr16_w;
            if (CORE_BR_EXEC_RECOVER && (enq_n_v < FE_PF_ENQ_CNT_W'(2))) begin
              sp1_v  = sp0_v;
              top1_v = top0_v;
              if (gl_ret_v && !gl_call_v) begin
                if (sp0_v != 5'd0) sp1_v = sp0_v - 5'd1;
                top1_v = (sp1_v != 5'd0) ? fe_sras_mem_q[sp1_v[3:0] - 4'd1] : {CORE_XLEN{1'b0}};
              end else if (gl_call_v && !gl_ret_v) begin
                if (sp0_v < 5'd16) begin
                  sp1_v  = sp0_v + 5'd1;
                  top1_v = iq_in_pc[gl] + CORE_XLEN'(iq_in_len[gl]);
                end
              end
              fe_pf_enq_pc_bit_c[enq_n_v[0]]   = gl_bpu_pc21_v[1] ^ gl_bpu_pc21_v[0];
              fe_pf_enq_sras_sp_c[enq_n_v[0]]  = sp1_v;
              fe_pf_enq_sras_top_c[enq_n_v[0]] = top1_v;
            end
            enq_n_v = enq_n_v + FE_PF_ENQ_CNT_W'(1);
            cnt_v   = cnt_v + FE_PFIFO_CNT_W'(1);
          end
        end
      end else if (fe_fast_fetch_en_i) begin
        for (int unsigned gl = 0; gl < FE_PREFUS_W; gl++) begin
          if ((gl < int'(fe_consumed_raw_cnt_c)) && fe_pkt_push_is_ctrl[gl]) begin
            if (!c0_v) begin
              c0_v = 1'b1;
              c0_l = FE_PREFUS_IDX_W'(gl);
            end else if (!c1_v) begin
              c1_v = 1'b1;
              c1_l = FE_PREFUS_IDX_W'(gl);
            end
          end
        end
        ras_ok_v    = !fe_pkt_pmp_c[0] && !fe_pkt_fault_c[0];
        sp0_v       = fe_sras_sp_q;
        top0_v      = (sp0_v != 5'd0) ? fe_sras_mem_q[sp0_v[3:0] - 4'd1] : {CORE_XLEN{1'b0}};
        sp1_v       = sp0_v;
        top1_v      = top0_v;
        c0_wr_v     = 1'b0;
        c0_wr_idx_v = 4'd0;
        if (c0_v && (cnt_v < FE_PFIFO_CNT_W'(FE_PFIFO_N))) begin
          fe_pf_enq_taken_c[0]  = fe_pkt_push_pred_taken[c0_l];
          fe_pf_enq_target_c[0] = fe_pkt_push_pred_target[c0_l];
          fe_pf_enq_len_c[0]    = fe_pkt_len_c[c0_l];
          fe_pf_enq_is_br_c[0]  = fe_pkt_push_is_branch[c0_l];
          fe_pf_enq_is_jal_c[0] = fe_pkt_push_is_jal[c0_l];
          fe_pf_enq_is_jlr_c[0] = fe_pkt_push_is_jalr[c0_l];
          fe_pf_enq_is_cal_c[0] = fe_pkt_push_is_call[c0_l];
          fe_pf_enq_is_ret_c[0] = fe_pkt_push_is_ret[c0_l];
          fe_pf_enq_ghr_c[0]    = fe_pred_spec_ghr64_w;
          fe_pf_enq_ghr_hi_c[0] = fe_pred_spec_ghr_hi_w;
          fe_pf_enq_phr_c[0]    = fe_pred_spec_phr16_w;
          if (CORE_BR_EXEC_RECOVER) begin
            if (ras_ok_v) begin
              if (fe_pkt_push_ras_pop[c0_l] && !fe_pkt_push_ras_push[c0_l]) begin
                if (sp0_v != 5'd0) sp1_v = sp0_v - 5'd1;
                top1_v = (sp1_v != 5'd0) ? fe_sras_mem_q[sp1_v[3:0] - 4'd1] : {CORE_XLEN{1'b0}};
              end else if (fe_pkt_push_ras_push[c0_l] && !fe_pkt_push_ras_pop[c0_l]) begin
                if (sp0_v < 5'd16) begin
                  c0_wr_v     = 1'b1;
                  c0_wr_idx_v = sp0_v[3:0];
                  sp1_v       = sp0_v + 5'd1;
                  top1_v      = fe_pkt_push_link_pc[c0_l];
                end
              end else if (fe_pkt_push_ras_push[c0_l] && fe_pkt_push_ras_pop[c0_l]) begin
                if (sp0_v != 5'd0) begin
                  c0_wr_v     = 1'b1;
                  c0_wr_idx_v = sp0_v[3:0] - 4'd1;
                  top1_v      = fe_pkt_push_link_pc[c0_l];
                end
              end
            end
            fe_pf_enq_pc_bit_c[0]   = fe_pkt_pc_c[c0_l][2] ^ fe_pkt_pc_c[c0_l][1];
            fe_pf_enq_sras_sp_c[0]  = sp1_v;
            fe_pf_enq_sras_top_c[0] = top1_v;
          end
          enq_n_v = enq_n_v + FE_PF_ENQ_CNT_W'(1);
          cnt_v   = cnt_v + FE_PFIFO_CNT_W'(1);
          if (c1_v && (cnt_v < FE_PFIFO_CNT_W'(FE_PFIFO_N))) begin
            c0_is_br_v = fe_pkt_push_is_branch[c0_l];
            c0_taken_v = fe_pkt_push_pred_taken[c0_l];
            c0_pbit_v  = fe_pkt_pc_c[c0_l][2] ^ fe_pkt_pc_c[c0_l][1];
            fe_pf_enq_taken_c[1]  = fe_pkt_push_pred_taken[c1_l];
            fe_pf_enq_target_c[1] = fe_pkt_push_pred_target[c1_l];
            fe_pf_enq_len_c[1]    = fe_pkt_len_c[c1_l];
            fe_pf_enq_is_br_c[1]  = fe_pkt_push_is_branch[c1_l];
            fe_pf_enq_is_jal_c[1] = fe_pkt_push_is_jal[c1_l];
            fe_pf_enq_is_jlr_c[1] = fe_pkt_push_is_jalr[c1_l];
            fe_pf_enq_is_cal_c[1] = fe_pkt_push_is_call[c1_l];
            fe_pf_enq_is_ret_c[1] = fe_pkt_push_is_ret[c1_l];
            fe_pf_enq_ghr_c[1]    = c0_is_br_v ? {fe_pred_spec_ghr64_w[62:0], c0_taken_v}
                                               : fe_pred_spec_ghr64_w;
            fe_pf_enq_ghr_hi_c[1] = c0_is_br_v ? {fe_pred_spec_ghr_hi_w[62:0], fe_pred_spec_ghr64_w[63]}
                                               : fe_pred_spec_ghr_hi_w;
            fe_pf_enq_phr_c[1]    = (c0_is_br_v && c0_taken_v)
                                  ? {fe_pred_spec_phr16_w[14:0], c0_pbit_v}
                                  : fe_pred_spec_phr16_w;
            sp2_v  = sp1_v;
            top2_v = top1_v;
            if (CORE_BR_EXEC_RECOVER) begin
              if (ras_ok_v) begin
                if (fe_pkt_push_ras_pop[c1_l] && !fe_pkt_push_ras_push[c1_l]) begin
                  if (sp1_v != 5'd0) sp2_v = sp1_v - 5'd1;
                  if (sp2_v == 5'd0) begin
                    top2_v = {CORE_XLEN{1'b0}};
                  end else if (c0_wr_v && ((sp2_v[3:0] - 4'd1) == c0_wr_idx_v)) begin
                    top2_v = fe_pkt_push_link_pc[c0_l];
                  end else begin
                    top2_v = fe_sras_mem_q[sp2_v[3:0] - 4'd1];
                  end
                end else if (fe_pkt_push_ras_push[c1_l] && !fe_pkt_push_ras_pop[c1_l]) begin
                  if (sp1_v < 5'd16) begin
                    sp2_v  = sp1_v + 5'd1;
                    top2_v = fe_pkt_push_link_pc[c1_l];
                  end
                end else if (fe_pkt_push_ras_push[c1_l] && fe_pkt_push_ras_pop[c1_l]) begin
                  if (sp1_v != 5'd0) top2_v = fe_pkt_push_link_pc[c1_l];
                end
              end
              fe_pf_enq_pc_bit_c[1]   = fe_pkt_pc_c[c1_l][2] ^ fe_pkt_pc_c[c1_l][1];
              fe_pf_enq_sras_sp_c[1]  = sp2_v;
              fe_pf_enq_sras_top_c[1] = top2_v;
            end
            enq_n_v = enq_n_v + FE_PF_ENQ_CNT_W'(1);
            cnt_v   = cnt_v + FE_PFIFO_CNT_W'(1);
          end
        end
      end else begin
        for (int unsigned gl = 0; gl < CORE_DECODE_W; gl++) begin
          if ((gl < int'(iq_push_count)) && grp_ctl[gl].valid && !grp_ctl[gl].illegal &&
              (grp_ctl[gl].is_branch || grp_ctl[gl].is_jal || grp_ctl[gl].is_jalr) &&
              (cnt_v < FE_PFIFO_CNT_W'(FE_PFIFO_N))) begin
            gp   = fe_predec(grp_lane_pc[gl], grp_lane_bits[gl]);
            pk_v = enq_n_v[FE_PF_WR_W-1:0];
            fe_pf_enq_taken_c[pk_v]  = 1'b0;
            fe_pf_enq_target_c[pk_v] = grp_lane_pc[gl] + CORE_XLEN'(grp_lane_len[gl]);
            fe_pf_enq_len_c[pk_v]    = grp_lane_len[gl];
            fe_pf_enq_is_br_c[pk_v]  = grp_ctl[gl].is_branch;
            fe_pf_enq_is_jal_c[pk_v] = grp_ctl[gl].is_jal;
            fe_pf_enq_is_jlr_c[pk_v] = grp_ctl[gl].is_jalr;
            fe_pf_enq_is_cal_c[pk_v] = gp.is_call;
            fe_pf_enq_is_ret_c[pk_v] = gp.is_return;
            enq_n_v = enq_n_v + FE_PF_ENQ_CNT_W'(1);
            cnt_v   = cnt_v + FE_PFIFO_CNT_W'(1);
          end
        end
      end
    end
    fe_pf_enq_n_c    = enq_n_v;
    fe_pf_tail_nxt_c = (fe_pf_tail_q + FE_PFIFO_PTR_W'(enq_n_v)) & FE_PFIFO_PTR_W'(FE_PFIFO_N - 1);
    fe_pf_cnt_nxt_c  = cnt_v;
  end

  // Flat one-hot circular-ring write decode (shared across reset control and
  // unreset payload arrays). Avoids reverse-scan modular subtraction
  // `(W'(s) - tail_q) < K`, which triggers a Vivado 2026.2 constant-zero
  // propagation bug (Synth 8-3333) for rings with N > 16 (e.g. CORE_BOT_N=64),
  // while inferring clock-enabled FFs with fewer LUTs/MUXes on both FPGA and ASIC.
  logic [BPU_UPDQ_PTR_W-1:0] bpu_wr_addr_c  [0:CORE_RET_N-1];
  logic [CORE_RET_N-1:0]     bpu_wr_en_c;
  logic [BPU_UPDQ_N-1:0]     bpu_slot_we_c;
  logic [BPU_ENQ_W-1:0]      bpu_slot_sel_c [0:BPU_UPDQ_N-1];

  logic [CORE_BOT_W-1:0]     bot_wr_addr_c  [0:CORE_ALLOC_N-1];
  logic [CORE_ALLOC_N-1:0]   bot_wr_en_c;
  logic [CORE_BOT_N-1:0]     bot_slot_we_c;
  logic [BOT_ENQ_W-1:0]      bot_slot_sel_c [0:CORE_BOT_N-1];

  logic [FE_PFIFO_PTR_W-1:0] fe_pf_wr_addr_c  [0:FE_PF_WR_MAX-1];
  logic [FE_PF_WR_MAX-1:0]   fe_pf_wr_en_c;
  logic [FE_PFIFO_N-1:0]     fe_pf_slot_we_c;
  logic [FE_PF_WR_W-1:0]     fe_pf_slot_sel_c [0:FE_PFIFO_N-1];
  logic [FE_PFIFO_N-1:0]     fe_pf_slot_lo2_c;

  always_comb begin : p_ring_wr_decode_comb
    for (int unsigned k = 0; k < CORE_RET_N; k++) begin
      bpu_wr_addr_c[k] = bpu_upd_tail_q + BPU_UPDQ_PTR_W'(k);
      bpu_wr_en_c[k]   = (BPU_ENQ_CNT_W'(k) < bpu_enq_n_c);
    end
    for (int unsigned s = 0; s < BPU_UPDQ_N; s++) begin
      bpu_slot_we_c[s]  = 1'b0;
      bpu_slot_sel_c[s] = {BPU_ENQ_W{1'b0}};
      for (int unsigned k = 0; k < CORE_RET_N; k++) begin
        if (bpu_wr_en_c[k] && (bpu_wr_addr_c[k] == BPU_UPDQ_PTR_W'(s))) begin
          bpu_slot_we_c[s]  = 1'b1;
          bpu_slot_sel_c[s] = BPU_ENQ_W'(k);
        end
      end
    end

    for (int unsigned k = 0; k < CORE_ALLOC_N; k++) begin
      bot_wr_addr_c[k] = bot_tail_q + CORE_BOT_W'(k);
      bot_wr_en_c[k]   = (BOT_ENQ_CNT_W'(k) < bot_alloc_n_c);
    end
    for (int unsigned s = 0; s < CORE_BOT_N; s++) begin
      bot_slot_we_c[s]  = 1'b0;
      bot_slot_sel_c[s] = {BOT_ENQ_W{1'b0}};
      for (int unsigned k = 0; k < CORE_ALLOC_N; k++) begin
        if (bot_wr_en_c[k] && (bot_wr_addr_c[k] == CORE_BOT_W'(s))) begin
          bot_slot_we_c[s]  = 1'b1;
          bot_slot_sel_c[s] = BOT_ENQ_W'(k);
        end
      end
    end

    for (int unsigned k = 0; k < FE_PF_WR_MAX; k++) begin
      fe_pf_wr_addr_c[k] = (fe_pf_tail_q + FE_PFIFO_PTR_W'(k)) & FE_PFIFO_PTR_W'(FE_PFIFO_N - 1);
      fe_pf_wr_en_c[k]   = (FE_PF_ENQ_CNT_W'(k) < fe_pf_enq_n_c);
    end
    for (int unsigned s = 0; s < FE_PFIFO_N; s++) begin
      fe_pf_slot_we_c[s]  = 1'b0;
      fe_pf_slot_sel_c[s] = {FE_PF_WR_W{1'b0}};
      fe_pf_slot_lo2_c[s] = 1'b0;
      for (int unsigned k = 0; k < FE_PF_WR_MAX; k++) begin
        if (fe_pf_wr_en_c[k] && (fe_pf_wr_addr_c[k] == FE_PFIFO_PTR_W'(s))) begin
          fe_pf_slot_we_c[s]  = 1'b1;
          fe_pf_slot_sel_c[s] = FE_PF_WR_W'(k);
          fe_pf_slot_lo2_c[s] = (FE_PF_ENQ_CNT_W'(k) < FE_PF_ENQ_CNT_W'(2));
        end
      end
    end
  end

  always_ff @(posedge clk) begin
    if (rst || !fe_bpu_en_i) begin
      fe_arch_ghr_q     <= 64'd0;
      fe_arch_ghr_hi_q  <= 64'd0;
      fe_arch_phr_q     <= 16'd0;
      fe_pf_head_q      <= {FE_PFIFO_PTR_W{1'b0}};
      fe_pf_tail_q      <= {FE_PFIFO_PTR_W{1'b0}};
      fe_pf_cnt_q       <= {FE_PFIFO_CNT_W{1'b0}};
      bpu_upd_head_q    <= {BPU_UPDQ_PTR_W{1'b0}};
      bpu_upd_tail_q    <= {BPU_UPDQ_PTR_W{1'b0}};
      bpu_upd_cnt_q     <= {BPU_UPDQ_CNT_W{1'b0}};
      bpu_upd_is_br_q   <= {BPU_UPDQ_N{1'b0}};
      bpu_upd_is_jmp_q  <= {BPU_UPDQ_N{1'b0}};
      bpu_upd_is_cal_q  <= {BPU_UPDQ_N{1'b0}};
      bpu_upd_is_ret_q  <= {BPU_UPDQ_N{1'b0}};
      bpu_upd_is_ind_q  <= {BPU_UPDQ_N{1'b0}};
      bpu_upd_taken_q   <= {BPU_UPDQ_N{1'b0}};
      bpu_upd_misp_q    <= {BPU_UPDQ_N{1'b0}};
      bpu_upd_lp_only_q <= {BPU_UPDQ_N{1'b0}};
      bpu_misp_upd_v_q  <= 1'b0;
      fe_rob_is_ctrl_q  <= {CORE_ROB_N{1'b0}};
      rob_mem_br_v_q    <= {CORE_ROB_N{1'b0}};
      mbr_valid_q       <= {CORE_MBR_N{1'b0}};
      bot_head_q        <= {CORE_BOT_W{1'b0}};
      bot_tail_q        <= {CORE_BOT_W{1'b0}};
      bot_cnt_q         <= {CORE_BOT_CNT_W{1'b0}};
      bot_is_branch_q   <= {CORE_BOT_N{1'b0}};
      bot_is_jal_q      <= {CORE_BOT_N{1'b0}};
      bot_is_jalr_q     <= {CORE_BOT_N{1'b0}};
      bot_is_call_q     <= {CORE_BOT_N{1'b0}};
      bot_is_ret_q      <= {CORE_BOT_N{1'b0}};
      bot_pred_taken_q  <= {CORE_BOT_N{1'b0}};
      bot_res_valid_q   <= {CORE_BOT_N{1'b0}};
      bot_res_taken_q   <= {CORE_BOT_N{1'b0}};
      bot_misp_q        <= {CORE_BOT_N{1'b0}};
      bot_has_ckpt_q    <= {CORE_BOT_N{1'b0}};
      bot_recovered_q   <= {CORE_BOT_N{1'b0}};
      bot_bpu_trained_q <= {CORE_BOT_N{1'b0}};
      br_ckpt_valid_q   <= {CORE_BR_CKPT_N{1'b0}};
      fe_unckpt_misp_valid_q <= 1'b0;
      fe_unckpt_misp_idx_q   <= {CORE_IDX_W{1'b0}};
    end else begin
      fe_arch_ghr_q    <= fe_next_arch_ghr_c;
      fe_arch_ghr_hi_q <= fe_next_arch_ghr_hi_c;
      fe_arch_phr_q    <= fe_next_arch_phr_c;

      if (CORE_BPU_UPD_Q) begin
        if (CORE_BR_EXEC_RECOVER) begin
          if (br_rec_fire_c) begin
            bpu_misp_upd_v_q <= 1'b1;
          end else if (fetch_redir_valid || redirect_valid || !fe_bpu_en_i) begin
            bpu_misp_upd_v_q <= 1'b0;
          end else if (bpu_misp_upd_v_q && !fe_pred_upd_block_misp_c) begin
            bpu_misp_upd_v_q <= 1'b0;
          end
        end
        for (int unsigned s = 0; s < BPU_UPDQ_N; s++) begin
          if (bpu_slot_we_c[s]) begin
            logic [BPU_ENQ_W-1:0] bi_v;
            bi_v = bpu_slot_sel_c[s];
            bpu_upd_is_br_q[s]   <= bpu_enq_is_br_c[bi_v];
            bpu_upd_is_jmp_q[s]  <= bpu_enq_is_jmp_c[bi_v];
            bpu_upd_is_cal_q[s]  <= bpu_enq_is_cal_c[bi_v];
            bpu_upd_is_ret_q[s]  <= bpu_enq_is_ret_c[bi_v];
            bpu_upd_is_ind_q[s]  <= bpu_enq_is_ind_c[bi_v];
            bpu_upd_taken_q[s]   <= bpu_enq_taken_c[bi_v];
            bpu_upd_misp_q[s]    <= bpu_enq_misp_c[bi_v];
            bpu_upd_lp_only_q[s] <= bpu_enq_lp_only_c[bi_v];
          end
        end
        bpu_upd_head_q <= bpu_upd_head_nxt_c;
        bpu_upd_tail_q <= bpu_upd_tail_nxt_c;
        bpu_upd_cnt_q  <= bpu_upd_cnt_nxt_c;
      end

      begin
        logic                  um_v;
        logic [CORE_IDX_W-1:0] um_idx_v;
        um_v     = fe_unckpt_misp_valid_q;
        um_idx_v = fe_unckpt_misp_idx_q;
        if (rob_flush_pulse) begin
          fe_rob_is_ctrl_q  <= {CORE_ROB_N{1'b0}};
          rob_mem_br_v_q    <= {CORE_ROB_N{1'b0}};
          mbr_valid_q       <= {CORE_MBR_N{1'b0}};
          bot_head_q        <= {CORE_BOT_W{1'b0}};
          bot_tail_q        <= {CORE_BOT_W{1'b0}};
          bot_cnt_q         <= {CORE_BOT_CNT_W{1'b0}};
          bot_res_valid_q   <= {CORE_BOT_N{1'b0}};
          bot_misp_q        <= {CORE_BOT_N{1'b0}};
          bot_has_ckpt_q    <= {CORE_BOT_N{1'b0}};
          bot_recovered_q   <= {CORE_BOT_N{1'b0}};
          bot_bpu_trained_q <= {CORE_BOT_N{1'b0}};
          br_ckpt_valid_q   <= {CORE_BR_CKPT_N{1'b0}};
          um_v               = 1'b0;
        end else begin
          for (int unsigned l = 0; l < CORE_RET_N; l++) begin
            if (rob_retire_ack[l]) begin
              logic [CORE_IDX_W-1:0] rslot_ret_v;
              rslot_ret_v = rob_head_index[l];
              fe_rob_is_ctrl_q[rslot_ret_v] <= 1'b0;
              rob_mem_br_v_q[rslot_ret_v]   <= 1'b0;
              if (rob_mem_br_v_q[rslot_ret_v]) begin
                mbr_valid_q[rob_mbr_idx_q[rslot_ret_v]] <= 1'b0;
              end
              if (um_v && (rslot_ret_v == um_idx_v)) begin
                um_v = 1'b0;
              end
              if (fe_rob_is_ctrl_q[rslot_ret_v]) begin
                logic [CORE_BOT_W-1:0] rb_v;
                rb_v = fe_rob_bot_idx_q[rslot_ret_v];
                bot_res_valid_q[rb_v]   <= 1'b0;
                bot_misp_q[rb_v]        <= 1'b0;
                bot_recovered_q[rb_v]   <= 1'b0;
                bot_bpu_trained_q[rb_v] <= 1'b0;
                if (bot_has_ckpt_q[rb_v]) begin
                  bot_has_ckpt_q[rb_v]             <= 1'b0;
                  br_ckpt_valid_q[bot_ckpt_id_q[rb_v]] <= 1'b0;
                end
              end
            end
          end
          if (br_rec_fire_c && um_v &&
              CoreRobIsYounger(um_idx_v, rob_head_index[0], br_rec_keep_cnt_c)) begin
            um_v = 1'b0;
          end
          for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
            logic [CORE_BOT_W-1:0] cb_v;
            cb_v = fe_rob_bot_idx_q[c_redir_idx[c]];
            if (c_redir_valid[c] && !redirect_valid &&
                !(br_rec_fire_c && CoreRobIsYounger(c_redir_idx[c], rob_head_index[0], br_rec_keep_cnt_c)) &&
                fe_rob_is_ctrl_q[c_redir_idx[c]] &&
                (rob_slot_gen_q[c_redir_idx[c]] == c_redir_gen[c]) &&
                !bot_res_valid_q[cb_v]) begin
              logic is_misp_c_v;
              is_misp_c_v = (c_redir_taken[c] != bot_pred_taken_q[cb_v]) ||
                            (c_redir_pc[c]    != bot_target_q[cb_v]);
              bot_res_valid_q[cb_v] <= 1'b1;
              bot_res_taken_q[cb_v] <= c_redir_taken[c];
`ifndef MOSAIC_FE_MUTANT_NO_MISPRED_RECOVER
              if (is_misp_c_v) begin
                bot_misp_q[cb_v] <= 1'b1;
                if (!bot_has_ckpt_q[cb_v]) begin
                  if (!um_v || (CoreRobDist(c_redir_idx[c], rob_head_index[0]) <
                                CoreRobDist(um_idx_v, rob_head_index[0]))) begin
                    um_v     = 1'b1;
                    um_idx_v = c_redir_idx[c];
                  end
                end
              end else if (CORE_BR_EXEC_RECOVER && bot_has_ckpt_q[cb_v]) begin
                bot_has_ckpt_q[cb_v]             <= 1'b0;
                br_ckpt_valid_q[bot_ckpt_id_q[cb_v]] <= 1'b0;
              end
`else
              if (CORE_BR_EXEC_RECOVER && bot_has_ckpt_q[cb_v]) begin
                bot_has_ckpt_q[cb_v]             <= 1'b0;
                br_ckpt_valid_q[bot_ckpt_id_q[cb_v]] <= 1'b0;
              end
`endif
            end
          end
          // Wave 12C-1 / 20B: Resolve fused LD+BR (Pattern 12) & ST+BR (Pattern 15) across 4 memory channels
          if (CORE_FUSION_2TO1) begin
            for (int unsigned mb = 0; mb < 4; mb++) begin
              if (fe_mb_valid_c[mb]) begin
                logic [CORE_IDX_W-1:0] mb_idx_v;
                logic [CORE_BOT_W-1:0] mb_b_v;
                mb_idx_v = fe_mb_idx_c[mb];
                mb_b_v   = fe_rob_bot_idx_q[mb_idx_v];
                bot_res_valid_q[mb_b_v] <= 1'b1;
                bot_res_taken_q[mb_b_v] <= fe_mb_taken_c[mb];
`ifndef MOSAIC_FE_MUTANT_NO_MISPRED_RECOVER
                if (!fe_mb_fault_c[mb] &&
                    ((fe_mb_taken_c[mb] != bot_pred_taken_q[mb_b_v]) ||
                     (fe_mb_tgt_c[mb]   != bot_target_q[mb_b_v]))) begin
                  bot_misp_q[mb_b_v] <= 1'b1;
                  if (!bot_has_ckpt_q[mb_b_v]) begin
                    if (!um_v || (CoreRobDist(mb_idx_v, rob_head_index[0]) <
                                  CoreRobDist(um_idx_v, rob_head_index[0]))) begin
                      um_v     = 1'b1;
                      um_idx_v = mb_idx_v;
                    end
                  end
                end else if (CORE_BR_EXEC_RECOVER && bot_has_ckpt_q[mb_b_v]) begin
                  bot_has_ckpt_q[mb_b_v]             <= 1'b0;
                  br_ckpt_valid_q[bot_ckpt_id_q[mb_b_v]] <= 1'b0;
                end
`else
                if (CORE_BR_EXEC_RECOVER && bot_has_ckpt_q[mb_b_v]) begin
                  bot_has_ckpt_q[mb_b_v]             <= 1'b0;
                  br_ckpt_valid_q[bot_ckpt_id_q[mb_b_v]] <= 1'b0;
                end
`endif
              end
            end
          end
          if (br_rec_fire_c) begin
            logic [CORE_BOT_W-1:0] rec_b_v, keep_b_dist_v;
            rec_b_v       = fe_rob_bot_idx_q[br_rec_idx_c];
            keep_b_dist_v = CORE_BOT_W'(rec_b_v - bot_head_q);
            bot_recovered_q[rec_b_v]   <= 1'b1;
            bot_bpu_trained_q[rec_b_v] <= 1'b1;
            bot_has_ckpt_q[rec_b_v]    <= 1'b0;
            br_ckpt_valid_q[br_rec_id_c] <= 1'b0;
            bot_tail_q <= rec_b_v + CORE_BOT_W'(1);
            bot_cnt_q  <= {1'b0, keep_b_dist_v} + CORE_BOT_CNT_W'(1);
            for (int unsigned bi = 0; bi < CORE_BOT_N; bi++) begin
              if (CORE_BOT_W'(CORE_BOT_W'(bi) - bot_head_q) > keep_b_dist_v) begin
                bot_res_valid_q[bi]   <= 1'b0;
                bot_misp_q[bi]        <= 1'b0;
                bot_has_ckpt_q[bi]    <= 1'b0;
                bot_recovered_q[bi]   <= 1'b0;
                bot_bpu_trained_q[bi] <= 1'b0;
              end
            end
            for (int unsigned i = 0; i < CORE_ROB_N; i++) begin
              if (br_rec_younger_mask_c[i]) begin
                fe_rob_is_ctrl_q[i] <= 1'b0;
                rob_mem_br_v_q[i]   <= 1'b0;
              end
            end
            for (int unsigned mi = 0; mi < CORE_MBR_N; mi++) begin
              if (mbr_valid_q[mi] && br_rec_younger_mask_c[mbr_rob_idx_q[mi]]) begin
                mbr_valid_q[mi] <= 1'b0;
              end
            end
            for (int unsigned cid = 0; cid < CORE_BR_CKPT_N; cid++) begin
              if (br_ckpt_valid_q[cid] &&
                  CoreRobIsYounger(br_ckpt_rob_idx_q[cid], rob_head_index[0], br_rec_keep_cnt_c)) begin
                br_ckpt_valid_q[cid] <= 1'b0;
              end
            end
          end else begin
            bot_head_q <= bot_head_after_ret_c;
            bot_tail_q <= bot_tail_after_alloc_c;
            bot_cnt_q  <= bot_cnt_after_alloc_c;
          end
        end
        fe_unckpt_misp_valid_q <= um_v;
        fe_unckpt_misp_idx_q   <= um_idx_v;
      end

      for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
        if (bot_alloc_take_c[a]) begin
          logic [CORE_IDX_W-1:0]     rslot_v;
          logic [CORE_BR_CKPT_W-1:0] cid_v;
          rslot_v = desc_wr_index[a];
          cid_v   = br_ckpt_id_flat_c[a*CORE_BR_CKPT_W +: CORE_BR_CKPT_W];
          fe_rob_is_ctrl_q[rslot_v] <= 1'b1;
          rob_mem_br_v_q[rslot_v]   <= mbr_alloc_take_c[a];
          if (mbr_alloc_take_c[a]) begin
            mbr_valid_q[mbr_alloc_id_c[a]] <= 1'b1;
          end
          if (CORE_BR_EXEC_RECOVER && br_ckpt_take_c[a]) begin
            br_ckpt_valid_q[cid_v] <= 1'b1;
          end
        end
      end
      for (int unsigned s = 0; s < CORE_BOT_N; s++) begin
        if (bot_slot_we_c[s]) begin
          logic [BOT_ENQ_W-1:0] bi_v;
          bi_v = bot_slot_sel_c[s];
          bot_bpu_trained_q[s] <= 1'b0;
          bot_is_branch_q[s]   <= fe_pf_rd_is_br_c[bi_v];
          bot_is_jal_q[s]      <= fe_pf_rd_is_jal_c[bi_v];
          bot_is_jalr_q[s]     <= fe_pf_rd_is_jlr_c[bi_v];
          bot_is_call_q[s]     <= fe_pf_rd_is_cal_c[bi_v];
          bot_is_ret_q[s]      <= fe_pf_rd_is_ret_c[bi_v];
          bot_pred_taken_q[s]  <= fe_pf_rd_taken_c[bi_v];
          bot_res_valid_q[s]   <= 1'b0;
          bot_misp_q[s]        <= 1'b0;
          bot_recovered_q[s]   <= 1'b0;
          bot_has_ckpt_q[s]    <= bot_enq_has_ckpt_c[bi_v];
        end
      end

      if (dbuf_purge) begin
        fe_pf_head_q <= {FE_PFIFO_PTR_W{1'b0}};
        fe_pf_tail_q <= {FE_PFIFO_PTR_W{1'b0}};
        fe_pf_cnt_q  <= {FE_PFIFO_CNT_W{1'b0}};
      end else begin
        fe_pf_head_q <= fe_pf_head_after_alloc_c;
        fe_pf_tail_q <= fe_pf_tail_nxt_c;
        fe_pf_cnt_q  <= fe_pf_cnt_nxt_c;
      end
    end
  end

  // Wave 10D-2 / 12A / 12C-1 / 20B / 21-A: Unreset stationary circular-ring
  // BOT, checkpoint/RAS/PC-bit, BPU training, FE prediction FIFO & MBR payload arrays
  always_ff @(posedge clk) begin
    if (CORE_BPU_UPD_Q && fe_bpu_en_i) begin
      for (int unsigned s = 0; s < BPU_UPDQ_N; s++) begin
        if (bpu_slot_we_c[s]) begin
          logic [BPU_ENQ_W-1:0] bi_v;
          bi_v = bpu_slot_sel_c[s];
          bpu_upd_pc_q[s]     <= bpu_enq_pc_c[bi_v];
          bpu_upd_tgt_q[s]    <= bpu_enq_tgt_c[bi_v];
          bpu_upd_len_q[s]    <= bpu_enq_len_c[bi_v];
          bpu_upd_ghr64_q[s]  <= bpu_enq_ghr64_c[bi_v];
          bpu_upd_ghr_hi_q[s] <= bpu_enq_ghr_hi_c[bi_v];
          bpu_upd_phr16_q[s]  <= bpu_enq_phr16_c[bi_v];
        end
      end
      if (CORE_BR_EXEC_RECOVER && br_rec_fire_c && !v31_br_rec_is_tb_w) begin
        logic [CORE_BOT_W-1:0] mrec_b_v;
        mrec_b_v              = fe_rob_bot_idx_q[br_rec_idx_c];
        bpu_misp_upd_pc_q     <= cvm_bot_is_cvm_w[mrec_b_v]
                               ? cvm_bot_bpu_pc_w[mrec_b_v]
                               : br_ckpt_br_pc_q[br_rec_id_c];
        bpu_misp_upd_tgt_q    <= br_rec_tgt_c;
        bpu_misp_upd_len_q    <= bot_len_q[mrec_b_v];
        bpu_misp_upd_ghr64_q  <= bot_ghr_q[mrec_b_v];
        bpu_misp_upd_ghr_hi_q <= bot_ghr_hi_q[mrec_b_v];
        bpu_misp_upd_phr16_q  <= bot_phr_q[mrec_b_v];
        bpu_misp_upd_is_br_q  <= bot_is_branch_q[mrec_b_v];
        bpu_misp_upd_is_jmp_q <= bot_is_jal_q[mrec_b_v] || bot_is_jalr_q[mrec_b_v];
        bpu_misp_upd_is_cal_q <= bot_is_call_q[mrec_b_v];
        bpu_misp_upd_is_ret_q <= bot_is_ret_q[mrec_b_v];
        bpu_misp_upd_is_ind_q <= bot_is_jalr_q[mrec_b_v] && !bot_is_ret_q[mrec_b_v];
        bpu_misp_upd_taken_q  <= bot_res_taken_q[mrec_b_v];
      end
    end
    if (CORE_FUSION_2TO1) begin
      for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
        if (mbr_alloc_take_c[a]) begin
          logic [CORE_MBR_W-1:0] mslot_v;
          logic [CORE_XLEN-1:0]  mbr_pc_v;
          mslot_v  = mbr_alloc_id_c[a];
          mbr_pc_v = dbuf_pc[a] + CORE_XLEN'(dbuf_ctl[a].fus_len0);
          rob_mbr_idx_q[desc_wr_index[a]] <= mslot_v;
          mbr_rob_idx_q[mslot_v]          <= desc_wr_index[a];
          mbr_funct_q[mslot_v]            <= dbuf_ctl[a].branch_funct;
          mbr_swap_q[mslot_v]             <= dbuf_ctl[a].fus_cmp_swap;
          mbr_tgt_q[mslot_v]              <= mbr_pc_v +
                                             {{(CORE_XLEN-13){dbuf_ctl[a].fus_aux_imm[12]}},
                                              dbuf_ctl[a].fus_aux_imm[12:0]};
          mbr_fall_q[mslot_v]             <= mbr_pc_v + CORE_XLEN'(dbuf_len[a]);
        end
      end
      begin
        logic [CORE_IDX_W-1:0] ld0_ridx_v, ld2_ridx_v, ld3_ridx_v;
        ld0_ridx_v = disp_mem_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
        ld2_ridx_v = disp_mem2_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
        ld3_ridx_v = disp_mem3_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
        if (disp_mem_valid && disp_mem_ready && !disp_mem_is_store && rob_mem_br_v_q[ld0_ridx_v]) begin
          mbr_cmp_val_q[rob_mbr_idx_q[ld0_ridx_v]] <= disp_mem_data;
        end
        if (CORE_DUAL_MEM && disp_mem2_valid && disp_mem2_ready && !disp_mem2_is_store && rob_mem_br_v_q[ld2_ridx_v]) begin
          mbr_cmp_val_q[rob_mbr_idx_q[ld2_ridx_v]] <= disp_mem2_data;
        end
        if (CORE_LSU_2L1S && disp_mem3_valid && disp_mem3_ready && !disp_mem3_is_store && rob_mem_br_v_q[ld3_ridx_v]) begin
          mbr_cmp_val_q[rob_mbr_idx_q[ld3_ridx_v]] <= disp_mem3_data;
        end
      end
    end
    // Wave 13A-6 / 20B / 21-A: Unreset stationary FE prediction FIFO, BOT & checkpoint payload arrays
    if (fe_bpu_en_i) begin
      if (!rob_flush_pulse) begin
        for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
          logic [CORE_BOT_W-1:0] ucb_v;
          ucb_v = fe_rob_bot_idx_q[c_redir_idx[c]];
          if (c_redir_valid[c] && !redirect_valid &&
              !(br_rec_fire_c && CoreRobIsYounger(c_redir_idx[c], rob_head_index[0], br_rec_keep_cnt_c)) &&
              fe_rob_is_ctrl_q[c_redir_idx[c]] &&
              (rob_slot_gen_q[c_redir_idx[c]] == c_redir_gen[c]) &&
              !bot_res_valid_q[ucb_v]) begin
            bot_target_q[ucb_v] <= c_redir_pc[c];
          end
        end
        if (CORE_FUSION_2TO1) begin
          for (int unsigned mb = 0; mb < 4; mb++) begin
            if (fe_mb_valid_c[mb]) begin
              bot_target_q[fe_rob_bot_idx_q[fe_mb_idx_c[mb]]] <= fe_mb_tgt_c[mb];
            end
          end
        end
      end
      for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
        if (bot_alloc_take_c[a]) begin
          fe_rob_bot_idx_q[desc_wr_index[a]] <= bot_alloc_id_c[a];
        end
      end
      for (int unsigned s = 0; s < CORE_BOT_N; s++) begin
        if (bot_slot_we_c[s]) begin
          logic [BOT_ENQ_W-1:0] bi_v;
          bi_v = bot_slot_sel_c[s];
          bot_target_q[s] <= fe_pf_rd_target_c[bi_v];
          bot_len_q[s]    <= fe_pf_rd_len_c[bi_v];
          bot_ghr_q[s]    <= fe_pf_rd_ghr_c[bi_v];
          bot_ghr_hi_q[s] <= fe_pf_rd_ghr_hi_c[bi_v];
          bot_phr_q[s]    <= fe_pf_rd_phr_c[bi_v];
          if (CORE_BR_EXEC_RECOVER && bot_enq_has_ckpt_c[bi_v]) begin
            bot_ckpt_id_q[s] <= bot_enq_ckpt_id_c[bi_v];
          end
        end
      end
      if (CORE_BR_EXEC_RECOVER) begin
        for (int unsigned cid = 0; cid < CORE_BR_CKPT_N; cid++) begin
          for (int unsigned k = 0; k < CORE_ALLOC_N; k++) begin
            if (bot_wr_en_c[k] && bot_enq_has_ckpt_c[k] &&
                (bot_enq_ckpt_id_c[k] == CORE_BR_CKPT_W'(cid))) begin
              br_ckpt_rob_idx_q[cid]  <= bot_enq_rob_idx_c[k];
              br_ckpt_br_pc_q[cid]    <= bot_enq_br_pc_c[k];
              br_ckpt_pc_bit_q[cid]   <= fe_pf_rd_pc_bit_c[k];
              br_ckpt_sras_sp_q[cid]  <= fe_pf_rd_sras_sp_c[k];
              br_ckpt_sras_top_q[cid] <= fe_pf_rd_sras_top_c[k];
            end
          end
        end
      end
      if (!dbuf_purge && iq_push_valid) begin
        for (int unsigned s = 0; s < FE_PFIFO_N; s++) begin
          if (fe_pf_slot_we_c[s]) begin
            logic [FE_PF_WR_W-1:0] pi_v;
            pi_v = fe_pf_slot_sel_c[s];
            fe_pf_taken_q[s]  <= fe_pf_enq_taken_c[pi_v];
            fe_pf_target_q[s] <= fe_pf_enq_target_c[pi_v];
            fe_pf_len_q[s]    <= fe_pf_enq_len_c[pi_v];
            fe_pf_is_br_q[s]  <= fe_pf_enq_is_br_c[pi_v];
            fe_pf_is_jal_q[s] <= fe_pf_enq_is_jal_c[pi_v];
            fe_pf_is_jlr_q[s] <= fe_pf_enq_is_jlr_c[pi_v];
            fe_pf_is_cal_q[s] <= fe_pf_enq_is_cal_c[pi_v];
            fe_pf_is_ret_q[s] <= fe_pf_enq_is_ret_c[pi_v];
            fe_pf_ghr_q[s]    <= fe_pf_enq_ghr_c[pi_v];
            fe_pf_ghr_hi_q[s] <= fe_pf_enq_ghr_hi_c[pi_v];
            fe_pf_phr_q[s]    <= fe_pf_enq_phr_c[pi_v];
            if (CORE_BR_EXEC_RECOVER && (fe_fast_fetch_en_i || eff_chimera_inj_en_c) && fe_pf_slot_lo2_c[s]) begin
              fe_pf_pc_bit_q[s]   <= fe_pf_enq_pc_bit_c[pi_v[0]];
              fe_pf_sras_sp_q[s]  <= fe_pf_enq_sras_sp_c[pi_v[0]];
              fe_pf_sras_top_q[s] <= fe_pf_enq_sras_top_c[pi_v[0]];
            end
          end
        end
      end
    end
  end

  assign br_rec_block_c = !CORE_BR_EXEC_RECOVER || !fe_bpu_en_i || !fe_fast_fetch_en_i ||
                          redirect_valid || trap_decision || recovering || rob_flush_pulse ||
                          cvm_smc_replay_pend_w ||
                          amo_busy || (!CORE_FUSION_2TO1 && unconv_lt_en_i && uc_fus_any_live_c);

  // Wave 11A / 20B: O(CORE_BR_CKPT_N) oldest-mispredicted checkpoint age tree
  // reading compact `BOT` (`bot_*_q`).
  always_comb begin
    br_ckpt_misp_found_c = 1'b0;
    br_ckpt_misp_idx_c   = rob_head_index[0];
    br_ckpt_misp_dist_c  = {CORE_IDX_W{1'b1}};
    br_ckpt_misp_cid_c   = {CORE_BR_CKPT_W{1'b0}};
    if (CORE_BR_EXEC_RECOVER && (CORE_BR_CKPTS > 0)) begin
      for (int unsigned cid = 0; cid < CORE_BR_CKPT_N; cid++) begin
        logic [CORE_IDX_W-1:0] c_idx_v;
        logic [CORE_IDX_W-1:0] c_dist_v;
        logic [CORE_BOT_W-1:0] c_bidx_v;
        c_idx_v  = br_ckpt_rob_idx_q[cid];
        c_dist_v = CoreRobDist(c_idx_v, rob_head_index[0]);
        c_bidx_v = fe_rob_bot_idx_q[c_idx_v];
        if (br_ckpt_valid_q[cid] && fe_rob_is_ctrl_q[c_idx_v] && bot_res_valid_q[c_bidx_v] &&
            bot_misp_q[c_bidx_v] && !bot_recovered_q[c_bidx_v] && bot_has_ckpt_q[c_bidx_v]) begin
          if (!br_ckpt_misp_found_c || (c_dist_v < br_ckpt_misp_dist_c)) begin
            br_ckpt_misp_found_c = 1'b1;
            br_ckpt_misp_idx_c   = c_idx_v;
            br_ckpt_misp_dist_c  = c_dist_v;
            br_ckpt_misp_cid_c   = CORE_BR_CKPT_W'(cid);
          end
        end
      end
    end
  end

  always_comb begin
    logic                      vec_younger_v;
    logic                      older_unckpt_v;
    logic [CORE_OCC_W-1:0]     keep_v;
    vec_younger_v     = 1'b0;
    older_unckpt_v    = 1'b0;
    keep_v            = {CORE_OCC_W{1'b0}};
    br_rec_fire_c     = 1'b0;
    br_rec_idx_c      = rob_head_index[0];
    br_rec_id_c       = {CORE_BR_CKPT_W{1'b0}};
    br_rec_tgt_c      = {CORE_XLEN{1'b0}};
    br_rec_keep_cnt_c = {CORE_OCC_W{1'b0}};

    if (!br_rec_block_c && br_ckpt_misp_found_c) begin
      if (fe_unckpt_misp_valid_q &&
          (CoreRobDist(fe_unckpt_misp_idx_q, rob_head_index[0]) < br_ckpt_misp_dist_c)) begin
        older_unckpt_v = 1'b1;
      end
      keep_v = {1'b0, br_ckpt_misp_dist_c} + CORE_OCC_W'(1);
      if (CORE_VEC_VIQ) begin
        for (int unsigned v = 0; v < VEC_Q_DEPTH; v++) begin
          if (vec_viq_live_c[v] &&
              CoreRobIsYounger(vec_viq_rob_idx_c[v], rob_head_index[0], keep_v)) begin
            vec_younger_v = 1'b1;
          end
        end
      end else if (vec_valid_q &&
                   CoreRobIsYounger(vec_index_q, rob_head_index[0], keep_v)) begin
        vec_younger_v = 1'b1;
      end
      if (!older_unckpt_v && !vec_younger_v) begin
        br_rec_fire_c     = 1'b1;
        br_rec_idx_c      = br_ckpt_misp_idx_c;
        br_rec_id_c       = br_ckpt_misp_cid_c;
        br_rec_tgt_c      = bot_target_q[fe_rob_bot_idx_q[br_ckpt_misp_idx_c]];
        br_rec_keep_cnt_c = keep_v;
      end
    end
  end

  always_comb begin
    logic [CORE_BR_CKPT_N-1:0]  avail_v;
    logic                       taken_v, any_ckpt_v;
    logic [CORE_BR_CKPT_W-1:0]  sel_v;
    logic [FE_PFIFO_CNT_W-1:0]  pf_rem_v;
    avail_v           = ~br_ckpt_valid_q;
    pf_rem_v          = fe_pf_cnt_q;
    any_ckpt_v        = 1'b0;
    br_ckpt_id_flat_c = '0;
    for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
      br_ckpt_take_c[a] = 1'b0;
      taken_v           = 1'b0;
      sel_v             = {CORE_BR_CKPT_W{1'b0}};
      if (CORE_BR_EXEC_RECOVER && (CORE_BR_CKPTS > 0) && fe_bpu_en_i && fe_fast_fetch_en_i &&
          !rob_flush_pulse && !br_rec_fire_c &&
          desc_wr_valid[a] && dbuf_ctl[a].valid && !dbuf_ctl[a].illegal &&
          (dbuf_ctl[a].is_branch || dbuf_ctl[a].is_jal || dbuf_ctl[a].is_jalr) &&
          (pf_rem_v > {FE_PFIFO_CNT_W{1'b0}})) begin
        pf_rem_v = pf_rem_v - FE_PFIFO_CNT_W'(1);
        if (((!(ENABLE_AUX6_RENAME && csr_scfg_chimera[1]) && !CORE_UVRF_EN) || !any_ckpt_v) &&
            ((dbuf_ctl[a].is_branch && !(dbuf_ctl[a].is_fused && (dbuf_ctl[a].fus_kind == 5'd11))) ||
             dbuf_ctl[a].is_jalr ||
             (dbuf_ctl[a].is_fused && (dbuf_ctl[a].fus_kind == 5'd10)))) begin
          for (int unsigned i = 0; i < CORE_BR_CKPT_N; i++) begin
            if (!taken_v && avail_v[i]) begin
              taken_v = 1'b1;
              sel_v   = CORE_BR_CKPT_W'(i);
            end
          end
          if (taken_v) begin
            avail_v[sel_v]    = 1'b0;
            any_ckpt_v        = 1'b1;
            br_ckpt_take_c[a] = 1'b1;
            br_ckpt_id_flat_c[a*CORE_BR_CKPT_W +: CORE_BR_CKPT_W] = sel_v;
          end
        end
      end
    end
  end

  logic fe_hit_extra_c, fe_dual_push_c;
  generate
    if (FE_PREFUS_W >= 2) begin : g_fe_multi_cnt
      assign fe_hit_extra_c = (fe_consumed_raw_cnt_c > FE_PREFUS_CNT_W'(1));
      assign fe_dual_push_c = iq_push_valid && (fe_consumed_raw_cnt_c >= FE_PREFUS_CNT_W'(2));
    end else begin : g_fe_single_cnt
      assign fe_hit_extra_c = 1'b0;
      assign fe_dual_push_c = 1'b0;
    end
  endgenerate

  always_ff @(posedge clk) begin
    if (rst) begin
      fe_br_total_ctr_q   <= 32'd0;
      fe_br_mispred_ctr_q <= 32'd0;
      fe_fbuf_hit_ctr_q   <= 32'd0;
      fe_fbuf_miss_ctr_q  <= 32'd0;
      fe_dual_push_ctr_q      <= 32'd0;
      fe_empty_cyc_ctr_q      <= 32'd0;
      fe_fus_ext_ctr_q        <= 32'd0;
      fe_lb_multibr_hit_ctr_q <= 32'd0;
    end else begin
      begin
        logic [31:0] br_tot_inc_v, br_misp_inc_v;
        br_tot_inc_v  = 32'd0;
        br_misp_inc_v = 32'd0;
        for (int unsigned l = 0; l < CORE_RET_N; l++) begin
          if (fe_head_is_ctrl_c[l] && fe_head_res_ready_c[l] &&
              rob_retire_ack[l] && !trap_decision && !redirect_valid) begin
            br_tot_inc_v = br_tot_inc_v + 32'd1;
            if (fe_head_mispred_c[l]) begin
              br_misp_inc_v = br_misp_inc_v + 32'd1;
            end
          end
        end
        if (br_tot_inc_v != 32'd0)  fe_br_total_ctr_q   <= fe_br_total_ctr_q + br_tot_inc_v;
        if (br_misp_inc_v != 32'd0) fe_br_mispred_ctr_q <= fe_br_mispred_ctr_q + br_misp_inc_v;
      end
      if (fe_fast_fetch_en_i && fe_pkt_miss_req_c && ic_cpu_req_ready) begin
        fe_fbuf_miss_ctr_q <= fe_fbuf_miss_ctr_q + 32'd1;
      end
      if (fe_fast_fetch_en_i && fe_pkt_push_fire_c && !fe_pkt_pmp_c[0] && !fe_pkt_fault_c[0]) begin
        if (fe_pkt_lbuf_hit_c) begin
          fe_fbuf_hit_ctr_q <= fe_fbuf_hit_ctr_q + 32'(fe_consumed_raw_cnt_c);
        end else if (fe_hit_extra_c) begin
          fe_fbuf_hit_ctr_q <= fe_fbuf_hit_ctr_q + 32'(fe_consumed_raw_cnt_c - FE_PREFUS_CNT_W'(1));
        end
      end
      if (fe_dual_push_c) begin
        fe_dual_push_ctr_q <= fe_dual_push_ctr_q + 32'd1;
      end
      if ((dbuf_occupancy == {CORE_DBUF_CNT_W{1'b0}}) && !(CORE_PIPE_RENAME && r1_valid_q[0]) && !wfi_halt) begin
        fe_empty_cyc_ctr_q <= fe_empty_cyc_ctr_q + 32'd1;
      end
      if (fe_fast_fetch_en_i && fe_pkt_push_fire_c && (fe_fus_ext_inc_c != 4'd0)) begin
        fe_fus_ext_ctr_q <= fe_fus_ext_ctr_q + 32'(fe_fus_ext_inc_c);
      end
      if (fe_lb_replay_active_c && fe_pkt_push_fire_c && fe_lb_multibr_hit_c) begin
        fe_lb_multibr_hit_ctr_q <= fe_lb_multibr_hit_ctr_q + 32'd1;
      end
    end
  end

  assign o_fe_br_total_ctr       = fe_br_total_ctr_q;
  assign o_fe_br_mispred_ctr     = fe_br_mispred_ctr_q;
  assign o_fe_fbuf_hit_ctr       = fe_fbuf_hit_ctr_q;
  assign o_fe_fbuf_miss_ctr      = fe_fbuf_miss_ctr_q;
  assign o_fe_dual_push_ctr      = fe_dual_push_ctr_q;
  assign o_fe_empty_cyc_ctr      = fe_empty_cyc_ctr_q;
  assign o_fe_fus_ext_ctr        = fe_fus_ext_ctr_q;
  assign o_fe_lb_multibr_hit_ctr = fe_lb_multibr_hit_ctr_q;

  // ==========================================================================
  // 3. Rename (with Wave 12C-2 2x-lane Chimera Dual-Dest adapter on W1/W1.5/W2)
  // ==========================================================================
  /* verilator lint_off UNUSEDSIGNAL */
  /* verilator lint_on UNUSEDSIGNAL */

  // Wave 14C-2 / 20B: 128-bit Zacas `amocas.q` (funct3=3'b100) + unpipelined BOT/MBR
  // allocation gate & universal 1-entry high-register (rd+1) rename/ROB/WB/retire sideband.
  always_comb begin
    logic                      cas_q_blk_v;
    logic [CORE_BOT_CNT_W:0]   d_bot_need_v;
    logic [CORE_MBR_CNT_W:0]   d_mbr_need_v;
    for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
      dbuf_is_cas_q_c[a] = dbuf_valid[a] && dbuf_ctl[a].valid && !dbuf_ctl[a].illegal &&
                           (dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_AMO) &&
                           (dbuf_ctl[a].amo_op == mosaic_uop_pkg::AMO_OP_CAS) &&
                           (dbuf_ctl[a].mem_size == 3'b100);
    end
    dbuf0_cas_q_c          = dbuf_is_cas_q_c[0];
    dbuf0_cas_q_has_dst2_c = dbuf0_cas_q_c && dbuf_ctl[0].reg_write && (dbuf_ctl[0].rd != 5'd0);
    cas_q_stall_c          = !CORE_PIPE_RENAME &&
                             ((dbuf0_cas_q_c && cas_q_any_live_q) ||
                              (dbuf0_cas_q_has_dst2_c &&
                               (cas_q_hi_live_q ||
                                (ren_free_count < $bits(ren_free_count)'(2)) ||
                                (ren_journal_free_count < $bits(ren_journal_free_count)'(2)))));
    cas_q_blk_v  = 1'b0;
    d_bot_need_v = {1'b0, bot_cnt_q};
    d_mbr_need_v = {1'b0, mbr_used_now_c};
    begin
      logic [4:0] d_uv_need_v;
      d_uv_need_v = 5'd0;
      for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
        logic is_ctrl_d_v, is_mbr_d_v, is_uv_d_v, is_uv_keep_d_v;
        is_ctrl_d_v = !CORE_PIPE_RENAME && fe_bpu_en_i && dbuf_valid[a] &&
                      dbuf_ctl[a].valid && !dbuf_ctl[a].illegal &&
                      (dbuf_ctl[a].is_branch || dbuf_ctl[a].is_jal || dbuf_ctl[a].is_jalr);
        is_mbr_d_v  = CORE_FUSION_2TO1 && is_ctrl_d_v && dbuf_ctl[a].is_fused &&
                      ((dbuf_ctl[a].fus_kind == 5'd12) || (dbuf_ctl[a].fus_kind == 5'd15));
        is_uv_d_v   = !CORE_PIPE_RENAME && CORE_UVRF_EN && dbuf_valid[a] &&
                      dbuf_ctl[a].reg_write && dbuf_ctl[a].fp_dst_fp;
        is_uv_keep_d_v = is_uv_d_v && (cvm_dbuf_uv_up_w[a] == 2'b10);
        d_bot_need_v = d_bot_need_v + (CORE_BOT_CNT_W+1)'(is_ctrl_d_v);
        d_mbr_need_v = d_mbr_need_v + (CORE_MBR_CNT_W+1)'(is_mbr_d_v);
        d_uv_need_v  = d_uv_need_v  + 5'(is_uv_d_v);
        if (!CORE_PIPE_RENAME &&
            ((fe_bpu_en_i &&
              ((d_bot_need_v > (CORE_BOT_CNT_W+1)'(CORE_BOT_N)) ||
               (CORE_FUSION_2TO1 && (d_mbr_need_v > (CORE_MBR_CNT_W+1)'(CORE_MBR_N))))) ||
             (CORE_UVRF_EN && (CORE_UVRF_FCNT_W'(d_uv_need_v) > uv_free_count_w)))) begin
          cas_q_blk_v = 1'b1;
        end
        if (a == 0) begin
          dbuf_valid_disp[a] = dbuf_valid[a] && !cas_q_stall_c && !cas_q_blk_v &&
                               !aux6_alloc_stall_c && !mir_rest_active_c &&
                               !uv_keep32_stall_c && !uv_mir_drain_stall_c && !uv_f89_stall_c;
          if (dbuf0_cas_q_c || cas_q_stall_c || aux6_alloc_stall_c ||
              mir_rest_active_c || uv_keep32_stall_c || uv_mir_drain_stall_c ||
              uv_f89_stall_c || is_uv_keep_d_v) cas_q_blk_v = 1'b1;
        end else begin
          if (dbuf_is_cas_q_c[a] || is_uv_keep_d_v) cas_q_blk_v = 1'b1;
          dbuf_valid_disp[a] = dbuf_valid[a] &&
                               !(POD_DONOR_CAPABLE && !pod_donor_master_en_i && (a >= POD_HALF_ALLOC)) &&
                               !cas_q_blk_v && !aux6_alloc_stall_c &&
                               !mir_rest_active_c && !uv_keep32_stall_c && !uv_mir_drain_stall_c &&
                               !uv_f89_stall_c;
        end
      end
    end
  end

  always_comb begin
    for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
      rob_alloc_num_uops_eff[a] = rob_alloc_num_uops[a];
    end
    if (rob_alloc_valid[0] && dbuf0_cas_q_has_dst2_c) begin
      rob_alloc_num_uops_eff[0] = 4'd2;
    end
  end

  assign cas_q_hi_retire_c = rob_retire_ack[0] && cas_q_hi_live_q &&
                             (rob_head_index[0] == cas_q_hi_rob_idx_q) &&
                             (rob_head_gen[0] == cas_q_hi_rob_gen_q);
  assign cas_q_any_retire_c = rob_retire_ack[0] && cas_q_any_live_q &&
                              (rob_head_index[0] == cas_q_hi_rob_idx_q) &&
                              (rob_head_gen[0] == cas_q_hi_rob_gen_q);

  always_ff @(posedge clk) begin : cas_q_hi_ctrl_ff
    if (rst || rob_flush_pulse) begin
      cas_q_hi_live_q    <= 1'b0;
      cas_q_any_live_q   <= 1'b0;
      cas_q_hi_wb_pend_q <= 1'b0;
    end else begin
      if (br_rec_fire_c && cas_q_any_live_q && br_rec_younger_mask_c[cas_q_hi_rob_idx_q]) begin
        cas_q_hi_live_q    <= 1'b0;
        cas_q_any_live_q   <= 1'b0;
        cas_q_hi_wb_pend_q <= 1'b0;
      end else begin
        if (cas_q_hi_retire_c) begin
          cas_q_hi_live_q <= 1'b0;
        end else if (desc_wr_valid[0] && dbuf0_cas_q_has_dst2_c && !br_rec_fire_c) begin
          cas_q_hi_live_q <= 1'b1;
        end
        if (cas_q_any_retire_c) begin
          cas_q_any_live_q <= 1'b0;
        end else if (desc_wr_valid[0] && dbuf0_cas_q_c && !br_rec_fire_c) begin
          cas_q_any_live_q <= 1'b1;
        end
        if (cas_q_hi_wb_pend_q && lsu_wb_ready) begin
          cas_q_hi_wb_pend_q <= 1'b0;
        end else if (cas_rsp_valid && cas_rsp_ready && !cas_rsp.fault &&
                     cas_rsp_is_q && cas_q_hi_live_q &&
                     (cas_rsp.id.rob_index == cas_q_hi_rob_idx_q) &&
                     (cas_rsp.id.rob_gen == cas_q_hi_rob_gen_q)) begin
          cas_q_hi_wb_pend_q <= 1'b1;
        end
      end
    end
  end

  always_ff @(posedge clk) begin : cas_q_hi_pay_ff
    if (rst) begin
      cas_q_hi_rob_idx_q <= {CORE_IDX_W{1'b0}};
      cas_q_hi_rob_gen_q <= {CORE_RGEN_W{1'b0}};
      cas_q_hi_rd_q      <= 5'd0;
      cas_q_rs2_q        <= 5'd0;
      cas_q_hi_tag_q     <= {CORE_TAG_W{1'b0}};
      cas_q_hi_gen_q     <= {CORE_IGEN_W{1'b0}};
      cas_q_hi_wb_data_q <= {CORE_XLEN{1'b0}};
    end else begin
      if (desc_wr_valid[0] && dbuf0_cas_q_c && !rob_flush_pulse && !br_rec_fire_c) begin
        cas_q_hi_rob_idx_q <= desc_wr_index[0];
        cas_q_hi_rob_gen_q <= rob_alloc_gen[0];
        cas_q_rs2_q        <= dbuf_ctl[0].rs2;
      end
      if (desc_wr_valid[0] && dbuf0_cas_q_has_dst2_c && !rob_flush_pulse && !br_rec_fire_c) begin
        cas_q_hi_rd_q      <= dbuf_ctl[0].rd + 5'd1;
        cas_q_hi_tag_q     <= cas_q_alloc_tag_c;
        cas_q_hi_gen_q     <= cas_q_alloc_gen_c;
      end
      if (cas_rsp_valid && cas_rsp_ready && !cas_rsp.fault &&
          cas_rsp_is_q && cas_q_hi_live_q &&
          (cas_rsp.id.rob_index == cas_q_hi_rob_idx_q) &&
          (cas_rsp.id.rob_gen == cas_q_hi_rob_gen_q)) begin
        cas_q_hi_wb_data_q <= cas_rsp_data_hi;
      end
    end
  end

  always_comb begin
    cas_q_hi_wb_ev               = '0;
    cas_q_hi_wb_ev.id.hart       = CORE_HART_ID;
    cas_q_hi_wb_ev.id.rob_index  = cas_q_hi_rob_idx_q;
    cas_q_hi_wb_ev.id.rob_gen    = cas_q_hi_rob_gen_q;
    cas_q_hi_wb_ev.id.uop_index  = CORE_UOP_W'(1);
    cas_q_hi_wb_ev.dst.tag       = cas_q_hi_tag_q;
    cas_q_hi_wb_ev.dst.gen       = {{(CORE_PGEN_W - CORE_IGEN_W){1'b0}}, cas_q_hi_gen_q};
    cas_q_hi_wb_ev.dst.x0        = 1'b0;
    cas_q_hi_wb_ev.value_valid   = 1'b1;
    cas_q_hi_wb_ev.value         = cas_q_hi_wb_data_q;
    cas_q_hi_wb_ev.exc.valid     = 1'b0;
    cas_q_hi_wb_ev.is_store      = 1'b0;
    cas_q_hi_wb_ev.is_load       = 1'b1;
  end

  // Wave 14C-2: O(1) RAT Zero-Idiom & Move-Elimination detector.
  // Eliminated ops consume 0 PRF tags, 0 rename journal slots, 0 IQ slots,
  // 0 ALU ports, 0 WB ports, and have 0-cycle wakeup latency for younger users.
  always_comb begin : p_rat_elim_detect
    for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
      logic base_ok_v, is_zero_v, is_mv_v, older_wr_v;
      logic [4:0] mv_src_v;
      logic [CORE_TAG_W-1:0] src_tag_v;
      logic [CORE_IGEN_W-1:0] src_gen_v;
      mosaic_pkg::decode_ctl_t c_v;
      c_v = dbuf_ctl[a];
      dbuf_zero_elim_c[a] = 1'b0;
      dbuf_mv_elim_c[a]   = 1'b0;
      dbuf_mv_src_c[a]    = 5'd0;
      dbuf_mv_tag_c[a]    = {CORE_TAG_W{1'b0}};
      dbuf_mv_gen_c[a]    = {CORE_IGEN_W{1'b0}};
      older_wr_v          = 1'b0;
      src_tag_v           = {CORE_TAG_W{1'b0}};
      src_gen_v           = {CORE_IGEN_W{1'b0}};
      base_ok_v = dbuf_valid_disp[a] && c_v.valid && !c_v.illegal && !c_v.is_fused &&
                  (c_v.branch_funct == 3'd0) &&
                  (cvm_dbuf_reg_ext_w[a] == 4'd0) &&
                  !(ENABLE_AUX6_RENAME && csr_scfg_chimera[1] &&
                    (!cvm_active_c || (dbuf_bits[a][31:16] != 16'h4348) ||
                     dbuf_bits[a][10] || dbuf_bits[a][11])) &&
                  !(cfi_lpe_en_eff_c && (c_v.rd == 5'd7)) &&
                  c_v.reg_write && (c_v.rd != 5'd0) &&
                  !c_v.fp_dst_fp && !c_v.fp_src1_fp && !c_v.fp_src2_fp &&
                  !c_v.is_fp && !c_v.is_muldiv && !c_v.is_vec &&
                  !c_v.is_branch && !c_v.is_jal && !c_v.is_jalr &&
                  !c_v.is_system && !c_v.is_miscmem &&
                  (c_v.mem_kind == mosaic_pkg::MEM_NONE) &&
                  c_v.uses_alu && !c_v.is_auipc && !c_v.writes_link && !c_v.h_guest;
      is_zero_v = 1'b0;
      is_mv_v   = 1'b0;
      mv_src_v  = 5'd0;
      if (base_ok_v) begin
        if (c_v.alu_op == mosaic_pkg::ALU_ZERO) begin
          is_zero_v = 1'b1;
        end else if ((c_v.alu_op == mosaic_pkg::ALU_PASSB) && c_v.uses_imm && (c_v.imm == {CORE_XLEN{1'b0}})) begin
          is_zero_v = 1'b1;
        end else if (((c_v.alu_op == mosaic_pkg::ALU_ADD) || (c_v.alu_op == mosaic_pkg::ALU_ADDW) ||
                      (c_v.alu_op == mosaic_pkg::ALU_OR)  || (c_v.alu_op == mosaic_pkg::ALU_XOR)) &&
                     c_v.uses_imm && (c_v.imm == {CORE_XLEN{1'b0}}) && (!c_v.uses_rs1 || (c_v.rs1 == 5'd0))) begin
          is_zero_v = 1'b1;
        end else if ((c_v.alu_op == mosaic_pkg::ALU_AND) && c_v.uses_imm && (c_v.imm == {CORE_XLEN{1'b0}})) begin
          is_zero_v = 1'b1;
        end else if (((c_v.alu_op == mosaic_pkg::ALU_XOR) || (c_v.alu_op == mosaic_pkg::ALU_SUB) ||
                      (c_v.alu_op == mosaic_pkg::ALU_SUBW) || (c_v.alu_op == mosaic_pkg::ALU_SLT) ||
                      (c_v.alu_op == mosaic_pkg::ALU_SLTU)) &&
                     !c_v.uses_imm && c_v.uses_rs1 && c_v.uses_rs2 && (c_v.rs1 == c_v.rs2)) begin
          is_zero_v = 1'b1;
        end else if (((c_v.alu_op == mosaic_pkg::ALU_ADD) || (c_v.alu_op == mosaic_pkg::ALU_ADDW) ||
                      (c_v.alu_op == mosaic_pkg::ALU_OR)  || (c_v.alu_op == mosaic_pkg::ALU_XOR) ||
                      (c_v.alu_op == mosaic_pkg::ALU_SUB) || (c_v.alu_op == mosaic_pkg::ALU_SUBW)) &&
                     !c_v.uses_imm && (c_v.rs1 == 5'd0) && (c_v.rs2 == 5'd0)) begin
          is_zero_v = 1'b1;
        end else if ((c_v.alu_op == mosaic_pkg::ALU_AND) && !c_v.uses_imm &&
                     ((c_v.rs1 == 5'd0) || (c_v.rs2 == 5'd0))) begin
          is_zero_v = 1'b1;
        end else if (((c_v.alu_op == mosaic_pkg::ALU_SLL)  || (c_v.alu_op == mosaic_pkg::ALU_SRL) ||
                      (c_v.alu_op == mosaic_pkg::ALU_SRA)  || (c_v.alu_op == mosaic_pkg::ALU_SLLW) ||
                      (c_v.alu_op == mosaic_pkg::ALU_SRLW) || (c_v.alu_op == mosaic_pkg::ALU_SRAW)) &&
                     (c_v.rs1 == 5'd0)) begin
          is_zero_v = 1'b1;
        end else if (((c_v.alu_op == mosaic_pkg::ALU_SLT) || (c_v.alu_op == mosaic_pkg::ALU_SLTU)) &&
                     c_v.uses_imm && (c_v.rs1 == 5'd0) && (c_v.imm == {CORE_XLEN{1'b0}})) begin
          is_zero_v = 1'b1;
        end else if (((c_v.alu_op == mosaic_pkg::ALU_ADD) || (c_v.alu_op == mosaic_pkg::ALU_OR) ||
                      (c_v.alu_op == mosaic_pkg::ALU_XOR)) &&
                     c_v.uses_imm && c_v.uses_rs1 && (c_v.rs1 != 5'd0) && (c_v.imm == {CORE_XLEN{1'b0}})) begin
          is_mv_v  = 1'b1;
          mv_src_v = c_v.rs1;
        end else if (((c_v.alu_op == mosaic_pkg::ALU_ADD) || (c_v.alu_op == mosaic_pkg::ALU_OR) ||
                      (c_v.alu_op == mosaic_pkg::ALU_XOR)) &&
                     !c_v.uses_imm && c_v.uses_rs1 && c_v.uses_rs2 && (c_v.rs1 != 5'd0) && (c_v.rs2 == 5'd0)) begin
          is_mv_v  = 1'b1;
          mv_src_v = c_v.rs1;
        end else if (((c_v.alu_op == mosaic_pkg::ALU_ADD) || (c_v.alu_op == mosaic_pkg::ALU_OR) ||
                      (c_v.alu_op == mosaic_pkg::ALU_XOR)) &&
                     !c_v.uses_imm && c_v.uses_rs1 && c_v.uses_rs2 && (c_v.rs1 == 5'd0) && (c_v.rs2 != 5'd0)) begin
          is_mv_v  = 1'b1;
          mv_src_v = c_v.rs2;
        end else if ((c_v.alu_op == mosaic_pkg::ALU_SUB) &&
                     !c_v.uses_imm && c_v.uses_rs1 && c_v.uses_rs2 && (c_v.rs1 != 5'd0) && (c_v.rs2 == 5'd0)) begin
          is_mv_v  = 1'b1;
          mv_src_v = c_v.rs1;
        end else if (((c_v.alu_op == mosaic_pkg::ALU_SLL) || (c_v.alu_op == mosaic_pkg::ALU_SRL) ||
                      (c_v.alu_op == mosaic_pkg::ALU_SRA)) &&
                     c_v.uses_imm && c_v.uses_rs1 && (c_v.rs1 != 5'd0) && (c_v.imm[5:0] == 6'd0)) begin
          is_mv_v  = 1'b1;
          mv_src_v = c_v.rs1;
        end
      end
      if (CORE_PIPE_RENAME) begin
        if (dbuf_valid_disp[a] && r1_zero_elim_q[a]) begin
          dbuf_zero_elim_c[a] = 1'b1;
        end else if (dbuf_valid_disp[a] && r1_mv_elim_q[a]) begin
          src_tag_v = o_dbg_spec_map[r1_mv_src_q[a] * CORE_MAP_W +: CORE_TAG_W];
          src_gen_v = o_dbg_spec_map[r1_mv_src_q[a] * CORE_MAP_W + CORE_TAG_W +: CORE_IGEN_W];
          if ((src_tag_v == {CORE_TAG_W{1'b0}}) || !ren_gen_valid[src_tag_v]) begin
            dbuf_zero_elim_c[a] = 1'b1;
          end else begin
            dbuf_mv_elim_c[a] = 1'b1;
            dbuf_mv_src_c[a]  = r1_mv_src_q[a];
            dbuf_mv_tag_c[a]  = src_tag_v;
            dbuf_mv_gen_c[a]  = src_gen_v;
          end
        end
      end else if (is_zero_v) begin
        dbuf_zero_elim_c[a] = 1'b1;
      end else if (is_mv_v) begin
        older_wr_v = 1'b0;
        for (int unsigned j = 0; j < a; j++) begin
          if (dbuf_valid_disp[j] && dbuf_ctl[j].valid && !dbuf_ctl[j].illegal && !dbuf_ctl[j].fp_dst_fp) begin
            if (dbuf_ctl[j].reg_write && (dbuf_ctl[j].rd == mv_src_v)) older_wr_v = 1'b1;
            if (CORE_DUAL_DST && dbuf_ctl[j].is_fused && dbuf_ctl[j].fus_dst2_v &&
                (dbuf_ctl[j].fus_rd2 == mv_src_v)) older_wr_v = 1'b1;
          end
          if (dbuf_valid_disp[j] && dbuf_is_swap_c[j]) older_wr_v = 1'b1;
        end
        if (!older_wr_v && !dbuf_is_swap_c[a]) begin
          src_tag_v = o_dbg_spec_map[mv_src_v * CORE_MAP_W +: CORE_TAG_W];
          src_gen_v = o_dbg_spec_map[mv_src_v * CORE_MAP_W + CORE_TAG_W +: CORE_IGEN_W];
          if ((src_tag_v == {CORE_TAG_W{1'b0}}) || !ren_gen_valid[src_tag_v]) begin
            dbuf_zero_elim_c[a] = 1'b1;
          end else begin
            dbuf_mv_elim_c[a] = 1'b1;
            dbuf_mv_src_c[a]  = mv_src_v;
            dbuf_mv_tag_c[a]  = src_tag_v;
            dbuf_mv_gen_c[a]  = src_gen_v;
          end
        end
      end
      dbuf_ctl_disp[a] = c_v;
      if (dbuf_zero_elim_c[a] || dbuf_mv_elim_c[a]) begin
        dbuf_ctl_disp[a].uses_rs1 = 1'b0;
        dbuf_ctl_disp[a].uses_rs2 = 1'b0;
        dbuf_ctl_disp[a].uses_rs3 = 1'b0;
        dbuf_ctl_disp[a].alu_op   = mosaic_pkg::ALU_ZERO;
        dbuf_ctl_disp[a].uses_imm = 1'b0;
        dbuf_ctl_disp[a].imm      = {CORE_XLEN{1'b0}};
      end
    end
  end

  always_comb begin : p_rat_elim_eff
    for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
      ren_new_tag_disp[a]   = (dbuf_zero_elim_c[a] || dbuf_mv_elim_c[a])
                              ? {CORE_TAG_W{1'b0}} : ren_new_tag[a];
      rob_alloc_tag_eff[a]  = dbuf_zero_elim_c[a] ? {CORE_TAG_W{1'b0}}
                            : (dbuf_mv_elim_c[a]  ? dbuf_mv_tag_c[a] : rob_alloc_tag[a]);
      desc_wr_tag_eff[a]    = dbuf_zero_elim_c[a] ? {CORE_TAG_W{1'b0}}
                            : (dbuf_mv_elim_c[a]  ? dbuf_mv_tag_c[a] : desc_wr_tag[a]);
      desc_wr_gen_eff[a]    = dbuf_zero_elim_c[a] ? {CORE_PGEN_W{1'b0}}
                            : (dbuf_mv_elim_c[a]  ? {{(CORE_PGEN_W - CORE_IGEN_W){1'b0}}, dbuf_mv_gen_c[a]}
                                                  : desc_wr_gen[a]);
      desc_wr_reg_we_eff[a] = (desc_wr_valid[a] && (dbuf_zero_elim_c[a] || dbuf_mv_elim_c[a]))
                              ? 1'b1 : desc_wr_reg_we[a];
    end
  end

  always_ff @(posedge clk) begin : rob_elim_track_ff
    if (rst || rob_flush_pulse) begin
      rob_zero_elim_q <= {CORE_ROB_N{1'b0}};
      rob_mv_elim_q   <= {CORE_ROB_N{1'b0}};
    end else begin
      for (int unsigned l = 0; l < CORE_RET_N; l++) begin
        if (rob_retire_ack[l]) begin
          rob_zero_elim_q[rob_head_index[l]] <= 1'b0;
          rob_mv_elim_q[rob_head_index[l]]   <= 1'b0;
        end
      end
      if (br_rec_fire_c) begin
        for (int unsigned i = 0; i < CORE_ROB_N; i++) begin
          if (br_rec_younger_mask_c[i]) begin
            rob_zero_elim_q[i] <= 1'b0;
            rob_mv_elim_q[i]   <= 1'b0;
          end
        end
      end else begin
        for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
          if (desc_wr_valid[a]) begin
            rob_zero_elim_q[desc_wr_index[a]] <= dbuf_zero_elim_c[a];
            rob_mv_elim_q[desc_wr_index[a]]   <= dbuf_mv_elim_c[a];
          end
        end
      end
    end
  end

  // W4 v3.1 Phase 4B: Identify 1-cycle atomic x2<->e6 swap uops (native custom-0 or CVM CALL_NATIVE)
  always_comb begin : comb_swap_x2_e6_detect
    for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
      logic iq_nat_call_v, iq_nat_ret_v;
      logic db_nat_call_v, db_nat_ret_v;
      iq_nat_call_v = CORE_W4_CHIMERA && (iq_out_len[a] == 3'd4) &&
                      (iq_out_bits[a][6:0]   == 7'b0001011) && (iq_out_bits[a][14:12] == 3'b000) &&
                      (iq_out_bits[a][11:7]  == 5'd0)       && (iq_out_bits[a][24:20] == 5'd0) &&
                      (iq_out_bits[a][31:25] == 7'b0000000);
      iq_nat_ret_v  = CORE_W4_CHIMERA && (iq_out_len[a] == 3'd4) &&
                      (iq_out_bits[a][6:0]   == 7'b0001011) && (iq_out_bits[a][14:12] == 3'b000) &&
                      (iq_out_bits[a][11:7]  == 5'd0)       && (iq_out_bits[a][24:20] == 5'd0) &&
                      (iq_out_bits[a][31:25] == 7'b0000001);
      db_nat_call_v = CORE_W4_CHIMERA && (dbuf_len[a] == 3'd4) &&
                      (dbuf_bits[a][6:0]   == 7'b0001011) && (dbuf_bits[a][14:12] == 3'b000) &&
                      (dbuf_bits[a][11:7]  == 5'd0)       && (dbuf_bits[a][24:20] == 5'd0) &&
                      (dbuf_bits[a][31:25] == 7'b0000000);
      db_nat_ret_v  = CORE_W4_CHIMERA && (dbuf_len[a] == 3'd4) &&
                      (dbuf_bits[a][6:0]   == 7'b0001011) && (dbuf_bits[a][14:12] == 3'b000) &&
                      (dbuf_bits[a][11:7]  == 5'd0)       && (dbuf_bits[a][24:20] == 5'd0) &&
                      (dbuf_bits[a][31:25] == 7'b0000001);
      iq_out_is_swap_c[a]      = (CORE_EXT_ARCH_REGS >= 16) &&
                                 (cvm_iq_out_is_call_native_w[a] || iq_nat_call_v || iq_nat_ret_v);
      dbuf_is_call_native_c[a] = (CORE_EXT_ARCH_REGS >= 16) &&
                                 (cvm_dbuf_is_call_native_w[a] || db_nat_call_v);
      dbuf_is_chimera_ret_c[a] = (CORE_EXT_ARCH_REGS >= 16) && db_nat_ret_v;
      dbuf_is_swap_c[a]        = dbuf_is_call_native_c[a] || dbuf_is_chimera_ret_c[a];
    end
  end

  generate
    if (CORE_DUAL_DST) begin : g_ren_dual_dst
      for (genvar a = 0; a < CORE_ALLOC_N; a++) begin : g_ra
        assign ren2_alloc_req[2*a]     = CORE_PIPE_RENAME ? r1_alloc_req_c[a]   : ren_alloc_req[a];
        assign ren2_swap_x2_e6_c[2*a]  = CORE_PIPE_RENAME ? iq_out_is_swap_c[a] : dbuf_is_swap_c[a];
        assign ren2_swap_x2_e6_c[2*a + 1] = 1'b0;
        assign ren2_alloc_rd[2*a]      = CORE_PIPE_RENAME ? r1_alloc_rd_c[a]
                                       : ((CORE_UVRF_EN && ren_alloc_is_fp[a]) ? 5'd0 : alloc_rd_w[a]);
        assign ren2_alloc_is_fp[2*a]   = CORE_PIPE_RENAME ? r1_alloc_is_fp_c[a]
                                       : (!CORE_UVRF_EN && ren_alloc_is_fp[a]);
        assign ren2_alloc_rd_ext[2*a]  = CORE_PIPE_RENAME ? r1_alloc_rd_ext_c[a]
                                       : (dbuf_ctl[a].reg_write && !dbuf_ctl[a].fp_dst_fp && cvm_dbuf_reg_ext_w[a][0]);
        assign ren2_alloc_zero_idiom[2*a] = CORE_PIPE_RENAME ? r1_zero_elim_c[a] : dbuf_zero_elim_c[a];
        assign ren2_alloc_mv_en[2*a]      = CORE_PIPE_RENAME ? r1_mv_elim_c[a]   : dbuf_mv_elim_c[a];
        assign ren2_alloc_mv_src[(2*a)*5 +: 5] = CORE_PIPE_RENAME ? r1_mv_src_c[a] : dbuf_mv_src_c[a];
        assign ren2_bias_bank[2*a]     = CORE_PIPE_RENAME ? r1_bias_bank_c[a] : fab_alloc_bank[a];
        assign ren2_br_ckpt_take[2*a]  = 1'b0;
        assign ren2_br_ckpt_id[(2*a)*CORE_BR_CKPT_W +: CORE_BR_CKPT_W] = {CORE_BR_CKPT_W{1'b0}};

        assign ren2_alloc_req[2*a + 1]   = CORE_PIPE_RENAME ? r1_alloc_req_c[a] : ren_alloc_req[a];
        assign ren2_alloc_rd[2*a + 1]    = CORE_PIPE_RENAME
                                           ? (((a == 0) && r1_cas_q_has_dst2_c)
                                              ? (iq_out_ctl[0].rd + 5'd1)
                                              : ((iq_out_ctl[a].is_fused && iq_out_ctl[a].fus_dst2_v)
                                                 ? iq_out_ctl[a].fus_rd2 : 5'd0))
                                           : (((a == 0) && dbuf0_cas_q_has_dst2_c)
                                              ? (dbuf_ctl[0].rd + 5'd1)
                                              : ((dbuf_ctl[a].is_fused && dbuf_ctl[a].fus_dst2_v)
                                                 ? dbuf_ctl[a].fus_rd2 : 5'd0));
        assign ren2_alloc_is_fp[2*a + 1] = 1'b0;
        assign ren2_alloc_rd_ext[2*a + 1]= 1'b0;
        assign ren2_alloc_zero_idiom[2*a + 1] = 1'b0;
        assign ren2_alloc_mv_en[2*a + 1]      = 1'b0;
        assign ren2_alloc_mv_src[(2*a + 1)*5 +: 5] = 5'd0;
        // Bias dst2 onto a disjoint PRF bank across all allocations in the bundle
        // (Wave 13A-6: conditional subtract replaces hardware % $mod divider).
        localparam int unsigned CORE_DST2_BANK_OFF = (CORE_BANKS > CORE_ALLOC_N) ? CORE_ALLOC_N : 1;
        logic [CORE_BANK_W:0] dst2_bank_sum_c;
        assign dst2_bank_sum_c         = {1'b0, (CORE_PIPE_RENAME ? r1_bias_bank_c[a] : fab_alloc_bank[a])} + (CORE_BANK_W+1)'(CORE_DST2_BANK_OFF);
        assign ren2_bias_bank[2*a + 1] = (CORE_BANKS <= 1) ? {CORE_BANK_W{1'b0}}
                                       : ((dst2_bank_sum_c >= (CORE_BANK_W+1)'(CORE_BANKS))
                                          ? CORE_BANK_W'(dst2_bank_sum_c - (CORE_BANK_W+1)'(CORE_BANKS))
                                          : dst2_bank_sum_c[CORE_BANK_W-1:0]);
        assign ren2_br_ckpt_take[2*a + 1] = br_ckpt_take_c[a];
        assign ren2_br_ckpt_id[(2*a + 1)*CORE_BR_CKPT_W +: CORE_BR_CKPT_W] =
            br_ckpt_id_flat_c[a*CORE_BR_CKPT_W +: CORE_BR_CKPT_W];

        assign ren_alloc_accepted[a]  = ren2_alloc_accepted[2*a] && ren2_alloc_accepted[2*a + 1];
        assign ren_alloc_exhausted[a] = ren2_alloc_exhausted[2*a] || ren2_alloc_exhausted[2*a + 1];
        assign ren_alloc_squashed[a]  = ren2_alloc_squashed[2*a];
        assign ren_alloc_is_x0[a]     = ren2_alloc_is_x0[2*a];
        assign ren_alloc_new_valid[a] = ren2_alloc_new_valid[2*a];
        assign ren_new_tag[a]         = ren2_new_tag[2*a];
        assign ren_new_gen[a]         = ren2_new_gen[2*a];
        assign ren_dst2_tag[a]        = ren2_alloc_new_valid[2*a + 1] ? ren2_new_tag[2*a + 1] : {CORE_TAG_W{1'b0}};
        assign ren_dst2_gen[a]        = ren2_alloc_new_valid[2*a + 1] ? ren2_new_gen[2*a + 1] : {CORE_IGEN_W{1'b0}};

        for (genvar s = 0; s < 3; s++) begin : g_rs
          assign ren2_rs_addr[3*(2*a) + s]       = CORE_PIPE_RENAME ? r1_rs_addr_c[3*a + s]
                                                 : ((CORE_UVRF_EN && ren_rs_is_fp[3*a + s]) ? 5'd0 : ren_rs_addr[3*a + s]);
          assign ren2_rs_is_fp[3*(2*a) + s]      = CORE_PIPE_RENAME ? r1_rs_is_fp_c[3*a + s]
                                                 : (!CORE_UVRF_EN && ren_rs_is_fp[3*a + s]);
          assign ren2_rs_addr_ext[3*(2*a) + s]   = CORE_PIPE_RENAME ? r1_rs_addr_ext_c[3*a + s]
                                                 : (!ren_rs_is_fp[3*a + s] && cvm_dbuf_reg_ext_w[a][s + 1]);
          assign ren_rs_is_x0[3*a + s]           = ren2_rs_is_x0[3*(2*a) + s];
          assign ren_rs_bypass[3*a + s]          = ren2_rs_bypass[3*(2*a) + s];
          assign ren_rs_tag[3*a + s]             = ren2_rs_tag[3*(2*a) + s];
          assign ren_rs_gen[3*a + s]             = ren2_rs_gen[3*(2*a) + s];
          assign ren2_rs_addr[3*(2*a + 1) + s]   = 5'd0;
          assign ren2_rs_is_fp[3*(2*a + 1) + s]  = 1'b0;
          assign ren2_rs_addr_ext[3*(2*a + 1) + s] = 1'b0;
        end
      end
      assign cas_q_alloc_tag_c = ren_dst2_tag[0];
      assign cas_q_alloc_gen_c = ren_dst2_gen[0];
      for (genvar l = 0; l < CORE_RET_N; l++) begin : g_rc
        assign ren2_commit_valid[2*l]     = ren_commit_valid[l] && !(CORE_UVRF_EN && ren_commit_is_fp[l]);
        assign ren2_commit_swap_x2_e6_c[2*l]     = (l == 0) && (call_native_commit_fire_c || chimera_ret_commit_fire_c);
        assign ren2_commit_swap_x2_e6_c[2*l + 1] = 1'b0;
        assign ren2_commit_rd[2*l]        = ren_commit_rd[l];
        assign ren2_commit_tag[2*l]       = ren_commit_tag[l];
        assign ren2_commit_gen[2*l]       = ren_commit_gen[l];
        assign ren2_commit_is_fp[2*l]     = !CORE_UVRF_EN && ren_commit_is_fp[l];
        assign ren2_commit_rd_ext[2*l]    = !ren_commit_is_fp[l] && rob_rd_ext_q[rob_head_index[l]];
        assign ren2_commit_valid[2*l + 1] = ((l == 0) && cas_q_hi_retire_c)
                                            ? 1'b1
                                            : (rob_retire_ack[l] && rob_dst2_v_q[rob_head_index[l]]);
        assign ren2_commit_rd[2*l + 1]    = ((l == 0) && cas_q_hi_retire_c)
                                            ? cas_q_hi_rd_q
                                            : rob_dst2_rd_q[rob_head_index[l]];
        assign ren2_commit_tag[2*l + 1]   = ((l == 0) && cas_q_hi_retire_c)
                                            ? cas_q_hi_tag_q
                                            : rob_dst2_tag_q[rob_head_index[l]];
        assign ren2_commit_gen[2*l + 1]   = ((l == 0) && cas_q_hi_retire_c)
                                            ? cas_q_hi_gen_q
                                            : rob_dst2_gen_q[rob_head_index[l]];
        assign ren2_commit_is_fp[2*l + 1] = 1'b0;
        assign ren2_commit_rd_ext[2*l + 1]= 1'b0;
      end
    end else begin : g_ren_single_dst
      for (genvar a = 0; a < CORE_ALLOC_N; a++) begin : g_ra1
        if (a == 1) begin : g_ra1_casq
          assign ren2_alloc_req[a]        = CORE_PIPE_RENAME
                                            ? (r1_cas_q_has_dst2_c ? r1_alloc_req_c[0] : r1_alloc_req_c[a])
                                            : (dbuf0_cas_q_has_dst2_c ? ren_alloc_req[0] : ren_alloc_req[a]);
          assign ren2_alloc_rd[a]         = CORE_PIPE_RENAME
                                            ? (r1_cas_q_has_dst2_c ? (iq_out_ctl[0].rd + 5'd1) : r1_alloc_rd_c[a])
                                            : (dbuf0_cas_q_has_dst2_c ? (dbuf_ctl[0].rd + 5'd1)
                                               : ((CORE_UVRF_EN && ren_alloc_is_fp[a]) ? 5'd0 : alloc_rd_w[a]));
          assign ren2_alloc_is_fp[a]      = CORE_PIPE_RENAME
                                            ? (r1_cas_q_has_dst2_c ? 1'b0 : r1_alloc_is_fp_c[a])
                                            : (dbuf0_cas_q_has_dst2_c ? 1'b0 : (!CORE_UVRF_EN && ren_alloc_is_fp[a]));
          assign ren2_alloc_rd_ext[a]     = CORE_PIPE_RENAME
                                            ? (r1_cas_q_has_dst2_c ? 1'b0 : r1_alloc_rd_ext_c[a])
                                            : (dbuf0_cas_q_has_dst2_c ? 1'b0
                                               : (dbuf_ctl[a].reg_write && !dbuf_ctl[a].fp_dst_fp && cvm_dbuf_reg_ext_w[a][0]));
          assign ren2_alloc_zero_idiom[a] = CORE_PIPE_RENAME
                                            ? (r1_cas_q_has_dst2_c ? 1'b0 : r1_zero_elim_c[a])
                                            : (dbuf0_cas_q_has_dst2_c ? 1'b0 : dbuf_zero_elim_c[a]);
          assign ren2_alloc_mv_en[a]      = CORE_PIPE_RENAME
                                            ? (r1_cas_q_has_dst2_c ? 1'b0 : r1_mv_elim_c[a])
                                            : (dbuf0_cas_q_has_dst2_c ? 1'b0 : dbuf_mv_elim_c[a]);
          assign ren2_alloc_mv_src[a*5 +: 5] = CORE_PIPE_RENAME
                                            ? (r1_cas_q_has_dst2_c ? 5'd0 : r1_mv_src_c[a])
                                            : (dbuf0_cas_q_has_dst2_c ? 5'd0 : dbuf_mv_src_c[a]);
        end else begin : g_ra1_norm
          assign ren2_alloc_req[a]        = CORE_PIPE_RENAME ? r1_alloc_req_c[a]   : ren_alloc_req[a];
          assign ren2_alloc_rd[a]         = CORE_PIPE_RENAME ? r1_alloc_rd_c[a]
                                          : ((CORE_UVRF_EN && ren_alloc_is_fp[a]) ? 5'd0 : alloc_rd_w[a]);
          assign ren2_alloc_is_fp[a]      = CORE_PIPE_RENAME ? r1_alloc_is_fp_c[a]
                                          : (!CORE_UVRF_EN && ren_alloc_is_fp[a]);
          assign ren2_alloc_rd_ext[a]     = CORE_PIPE_RENAME ? r1_alloc_rd_ext_c[a]
                                          : (dbuf_ctl[a].reg_write && !dbuf_ctl[a].fp_dst_fp && cvm_dbuf_reg_ext_w[a][0]);
          assign ren2_alloc_zero_idiom[a] = CORE_PIPE_RENAME ? r1_zero_elim_c[a]   : dbuf_zero_elim_c[a];
          assign ren2_alloc_mv_en[a]      = CORE_PIPE_RENAME ? r1_mv_elim_c[a]     : dbuf_mv_elim_c[a];
          assign ren2_alloc_mv_src[a*5 +: 5] = CORE_PIPE_RENAME ? r1_mv_src_c[a]   : dbuf_mv_src_c[a];
        end
        assign ren2_bias_bank[a]      = CORE_PIPE_RENAME ? r1_bias_bank_c[a] : fab_alloc_bank[a];
        assign ren2_swap_x2_e6_c[a]   = ((a == 1) && (CORE_PIPE_RENAME ? r1_cas_q_has_dst2_c : dbuf0_cas_q_has_dst2_c))
                                        ? 1'b0 : (CORE_PIPE_RENAME ? iq_out_is_swap_c[a] : dbuf_is_swap_c[a]);
        if ((a == 0) && (CORE_ALLOC_N >= 2)) begin : g_ra1_acc0
          assign ren_alloc_accepted[a]  = ren2_alloc_accepted[0] &&
                                          (!dbuf0_cas_q_has_dst2_c || ren2_alloc_accepted[1]);
          assign ren_alloc_exhausted[a] = ren2_alloc_exhausted[0] ||
                                          (dbuf0_cas_q_has_dst2_c && ren2_alloc_exhausted[1]);
        end else begin : g_ra1_accn
          assign ren_alloc_accepted[a]  = ren2_alloc_accepted[a];
          assign ren_alloc_exhausted[a] = ren2_alloc_exhausted[a];
        end
        assign ren_alloc_squashed[a]  = ren2_alloc_squashed[a];
        assign ren_alloc_is_x0[a]     = ren2_alloc_is_x0[a];
        assign ren_alloc_new_valid[a] = ren2_alloc_new_valid[a];
        assign ren_new_tag[a]         = ren2_new_tag[a];
        assign ren_new_gen[a]         = ren2_new_gen[a];
        assign ren_dst2_tag[a]        = {CORE_TAG_W{1'b0}};
        assign ren_dst2_gen[a]        = {CORE_IGEN_W{1'b0}};
        for (genvar s = 0; s < 3; s++) begin : g_rs1
          assign ren2_rs_addr[3*a + s]     = CORE_PIPE_RENAME ? r1_rs_addr_c[3*a + s]
                                           : ((CORE_UVRF_EN && ren_rs_is_fp[3*a + s]) ? 5'd0 : ren_rs_addr[3*a + s]);
          assign ren2_rs_is_fp[3*a + s]    = CORE_PIPE_RENAME ? r1_rs_is_fp_c[3*a + s]
                                           : (!CORE_UVRF_EN && ren_rs_is_fp[3*a + s]);
          assign ren2_rs_addr_ext[3*a + s] = CORE_PIPE_RENAME ? r1_rs_addr_ext_c[3*a + s]
                                           : (!ren_rs_is_fp[3*a + s] && cvm_dbuf_reg_ext_w[a][s + 1]);
          assign ren_rs_is_x0[3*a + s]     = ren2_rs_is_x0[3*a + s];
          assign ren_rs_bypass[3*a + s]    = ren2_rs_bypass[3*a + s];
          assign ren_rs_tag[3*a + s]       = ren2_rs_tag[3*a + s];
          assign ren_rs_gen[3*a + s]       = ren2_rs_gen[3*a + s];
        end
      end
      if (CORE_ALLOC_N >= 2) begin : g_casq_tag1
        assign cas_q_alloc_tag_c = ren2_alloc_new_valid[1] ? ren2_new_tag[1] : {CORE_TAG_W{1'b0}};
        assign cas_q_alloc_gen_c = ren2_alloc_new_valid[1] ? ren2_new_gen[1] : {CORE_IGEN_W{1'b0}};
      end else begin : g_casq_tag0
        assign cas_q_alloc_tag_c = {CORE_TAG_W{1'b0}};
        assign cas_q_alloc_gen_c = {CORE_IGEN_W{1'b0}};
      end
      for (genvar l = 0; l < CORE_RET_N; l++) begin : g_rc1
        if (l == 1) begin : g_rc1_casq
          assign ren2_commit_valid[l]  = cas_q_hi_retire_c ? 1'b1
                                       : (ren_commit_valid[l] && !(CORE_UVRF_EN && ren_commit_is_fp[l]));
          assign ren2_commit_rd[l]     = cas_q_hi_retire_c ? cas_q_hi_rd_q  : ren_commit_rd[l];
          assign ren2_commit_tag[l]    = cas_q_hi_retire_c ? cas_q_hi_tag_q : ren_commit_tag[l];
          assign ren2_commit_gen[l]    = cas_q_hi_retire_c ? cas_q_hi_gen_q : ren_commit_gen[l];
          assign ren2_commit_is_fp[l]  = cas_q_hi_retire_c ? 1'b0           : (!CORE_UVRF_EN && ren_commit_is_fp[l]);
          assign ren2_commit_rd_ext[l] = cas_q_hi_retire_c ? 1'b0
                                       : (!ren_commit_is_fp[l] && rob_rd_ext_q[rob_head_index[l]]);
        end else begin : g_rc1_norm
          assign ren2_commit_valid[l]  = ren_commit_valid[l] && !(CORE_UVRF_EN && ren_commit_is_fp[l]);
          assign ren2_commit_rd[l]     = ren_commit_rd[l];
          assign ren2_commit_tag[l]    = ren_commit_tag[l];
          assign ren2_commit_gen[l]    = ren_commit_gen[l];
          assign ren2_commit_is_fp[l]  = !CORE_UVRF_EN && ren_commit_is_fp[l];
          assign ren2_commit_rd_ext[l] = !ren_commit_is_fp[l] && rob_rd_ext_q[rob_head_index[l]];
        end
        assign ren2_commit_swap_x2_e6_c[l] = (l == 0) && (call_native_commit_fire_c || chimera_ret_commit_fire_c);
      end
      assign ren2_br_ckpt_take = br_ckpt_take_c;
      assign ren2_br_ckpt_id   = br_ckpt_id_flat_c;
    end
  endgenerate

  // Intercept UVRF writeback tags (`tag >= CORE_UVRF_TAG_BASE`) before u_rename.
  // Kept split into request-gating and response-muxing blocks so Verilator sees
  // the true DAG (zero UNOPTFLAT false block-level loop through u_rename).
  logic                        uv_wb0_is_uv_c, uv_wb1_is_uv_c;
  logic [CORE_EWB_N-1:0]       uv_wbx_is_uv_c;

  assign uv_wb0_is_uv_c       = CORE_UVRF_EN && (32'(ren_wb_tag)  >= 32'(CORE_UVRF_TAG_BASE));
  assign uv_wb1_is_uv_c       = CORE_UVRF_EN && (32'(ren_wb1_tag) >= 32'(CORE_UVRF_TAG_BASE));
  assign ren_wb_valid_to_ren  = ren_wb_valid  && !uv_wb0_is_uv_c;
  assign ren_wb1_valid_to_ren = ren_wb1_valid && !uv_wb1_is_uv_c;

  for (genvar k = 0; k < CORE_EWB_N; k++) begin : g_ren_wbx_uv_req
    assign uv_wbx_is_uv_c[k]       = CORE_UVRF_EN &&
                                     (32'(ren_wbx_tag[k*CORE_TAG_W +: CORE_TAG_W]) >= 32'(CORE_UVRF_TAG_BASE));
    assign ren_wbx_valid_to_ren[k] = ren_wbx_valid[k] && !uv_wbx_is_uv_c[k];
  end

  always_comb begin : comb_ren_wb_uvrf_rsp
    logic [CORE_UVRF_TAG_W-1:0] pt0_v, pt1_v, ptk_v;
    logic                       ok0_v, ok1_v, okk_v;
    logic [CORE_TAG_W-1:0]      tk_v;
    logic [CORE_IGEN_W-1:0]     gk_v;
    pt0_v = CORE_UVRF_TAG_W'(ren_wb_tag  - CORE_TAG_W'(CORE_UVRF_TAG_BASE));
    pt1_v = CORE_UVRF_TAG_W'(ren_wb1_tag - CORE_TAG_W'(CORE_UVRF_TAG_BASE));
    ok0_v = uv_wb0_is_uv_c && (32'(pt0_v) < 32'(CORE_UVRF_ENTRIES)) &&
            !uv_free_mask_w[pt0_v] && (uv_tag_gen_q[pt0_v] == ren_wb_gen);
    ok1_v = uv_wb1_is_uv_c && (32'(pt1_v) < 32'(CORE_UVRF_ENTRIES)) &&
            !uv_free_mask_w[pt1_v] && (uv_tag_gen_q[pt1_v] == ren_wb1_gen);

    ren_wb_accepted   = uv_wb0_is_uv_c ? ok0_v  : ren_wb_acc_from_ren;
    ren_wb_stale      = uv_wb0_is_uv_c ? !ok0_v : ren_wb_stale_from_ren;
    ren_wb_duplicate  = uv_wb0_is_uv_c ? 1'b0   : ren_wb_dup_from_ren;

    ren_wb1_accepted  = uv_wb1_is_uv_c ? ok1_v  : ren_wb1_acc_from_ren;
    ren_wb1_stale     = uv_wb1_is_uv_c ? !ok1_v : ren_wb1_stale_from_ren;
    ren_wb1_duplicate = uv_wb1_is_uv_c ? 1'b0   : ren_wb1_dup_from_ren;

    tk_v  = {CORE_TAG_W{1'b0}};
    gk_v  = {CORE_IGEN_W{1'b0}};
    ptk_v = {CORE_UVRF_TAG_W{1'b0}};
    okk_v = 1'b0;
    for (int unsigned k = 0; k < CORE_EWB_N; k++) begin
      tk_v  = ren_wbx_tag[k*CORE_TAG_W  +: CORE_TAG_W];
      gk_v  = ren_wbx_gen[k*CORE_IGEN_W +: CORE_IGEN_W];
      ptk_v = CORE_UVRF_TAG_W'(tk_v - CORE_TAG_W'(CORE_UVRF_TAG_BASE));
      okk_v = uv_wbx_is_uv_c[k] && (32'(ptk_v) < 32'(CORE_UVRF_ENTRIES)) &&
              !uv_free_mask_w[ptk_v] && (uv_tag_gen_q[ptk_v] == gk_v);
      ren_wbx_accepted[k]  = uv_wbx_is_uv_c[k] ? okk_v  : ren_wbx_acc_from_ren[k];
      ren_wbx_stale[k]     = uv_wbx_is_uv_c[k] ? !okk_v : ren_wbx_stale_from_ren[k];
      ren_wbx_duplicate[k] = uv_wbx_is_uv_c[k] ? 1'b0   : ren_wbx_dup_from_ren[k];
    end
  end



  /* verilator lint_on PINCONNECTEMPTY */
  /* verilator lint_on UNUSEDPARAM */
endmodule : mosaic_core_fe_fusion_iq

`default_nettype wire
