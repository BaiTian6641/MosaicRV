// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_core_uvrf_aux_omni -- W4 v4.0 Per-ROB 48-RAT Metadata, UVRF, Dual-Flags/Aux6 Rename & Omni Exec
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

module mosaic_core_uvrf_aux_omni
  import mosaic_core_internal_pkg::*;
#(
    parameter bit                    VEC_ENABLE = 1'b0,
    parameter bit                    ENABLE_AUX6_RENAME = 1'b0,
    parameter int unsigned           CORE_NUM_THREADS = 1,
    parameter bit                    USE_ICS55_HARD_SRAM = 1'b0,
    parameter int unsigned           UVRF_W = 1,
    parameter logic [CORE_HART_W-1:0] CORE_HART_ID = '0,
    parameter int unsigned           CORE_BR_CKPT_W = 1,
    parameter int unsigned           CORE_BR_CKPT_N = 1,
    parameter bit                    CORE_UVRF_EN = 1'b0,
    parameter bit                    CORE_OMNI_EXEC_EN = 1'b0,
    parameter bit                    CORE_DUAL_FLAGS_EN = 1'b0
) (
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [CORE_ALLOC_N*CORE_BR_CKPT_W-1:0] br_ckpt_id_flat_c,
    input  logic [CORE_ALLOC_N-1:0]           br_ckpt_take_c,
    input  logic [CORE_BR_CKPT_N-1:0]         br_ckpt_valid_q,
    input  logic                              br_rec_fire_c,
    input  logic [CORE_BR_CKPT_W-1:0]         br_rec_id_c,
    input  logic [CORE_ROB_N-1:0]             br_rec_younger_mask_c,
    input  logic [CORE_ALU_PER_CLU-1:0]       c_aux6_grant_valid [0:CORE_CLUSTERS-1],
    input  logic [CORE_ALU_PER_CLU*6-1:0]     c_aux6_wb_flags [0:CORE_CLUSTERS-1],
    input  logic [CORE_ALU_PER_CLU*CORE_IDX_W-1:0] c_aux6_wb_rob_idx [0:CORE_CLUSTERS-1],
    input  logic [CORE_ALU_PER_CLU-1:0]       c_aux6_wb_valid [0:CORE_CLUSTERS-1],
    input  logic [CORE_UOP_ID_W-1:0]          c_ins1_uop [0:CORE_CLUSTERS-1],
    input  logic [CORE_UOP_ID_W-1:0]          c_ins_uop [0:CORE_CLUSTERS-1],
    input  logic [CORE_XLEN-1:0]              c_md_req_a [0:CORE_CLUSTERS-1],
    input  logic [CORE_XLEN-1:0]              c_md_req_b [0:CORE_CLUSTERS-1],
    input  logic [CORE_IGEN_W-1:0]            c_md_req_dst_gen [0:CORE_CLUSTERS-1],
    input  logic [CORE_TAG_W-1:0]             c_md_req_dst_tag [0:CORE_CLUSTERS-1],
    input  logic [CORE_RGEN_W-1:0]            c_md_req_rob_gen [0:CORE_CLUSTERS-1],
    input  logic [CORE_IDX_W-1:0]             c_md_req_rob_index [0:CORE_CLUSTERS-1],
    input  logic [CORE_UOP_W-1:0]             c_md_req_uop_index [0:CORE_CLUSTERS-1],
    input  logic                              c_md_req_valid [0:CORE_CLUSTERS-1],
    input  mosaic_uop_pkg::wb_event_t         c_wb1_ev [0:CORE_CLUSTERS-1],
    input  logic                              c_wb1_ready [0:CORE_CLUSTERS-1],
    input  logic                              c_wb1_valid [0:CORE_CLUSTERS-1],
    input  mosaic_uop_pkg::wb_event_t         c_wb_ev [0:CORE_CLUSTERS-1],
    input  logic                              c_wb_ready [0:CORE_CLUSTERS-1],
    input  logic                              c_wb_valid [0:CORE_CLUSTERS-1],
    input  logic                              call_native_commit_fire_c,
    input  logic                              chimera_inj_en_i,
    input  logic                              chimera_ret_commit_fire_c,
    input  logic                              clk,
    input  logic [5:0]                        csr_aux6_wdata,
    input  logic                              csr_aux6_we,
    input  logic [63:0]                       csr_scfg_chimera,
    input  logic [7:0]                        csr_uchimera_saved_mode,
    input  logic                              csr_v,
    input  logic                              cvm_active_c,
    input  logic [31:0]                       cvm_active_omni_cfg_w,
    input  logic [7:0]                        cvm_dbuf_fp80_meta_w [0:CORE_ALLOC_N-1],
    input  logic [CORE_ALLOC_N-1:0]           cvm_dbuf_is_linmem_w,
    input  logic [CORE_ALLOC_N-1:0]           cvm_dbuf_is_uexit_w,
    input  logic [3:0]                        cvm_dbuf_reg_ext_w [0:CORE_ALLOC_N-1],
    input  logic [31:0]                       cvm_dbuf_uexit_raw_w [0:CORE_ALLOC_N-1],
    input  logic [7:0]                        cvm_dbuf_uexit_reason_w [0:CORE_ALLOC_N-1],
    input  logic [1:0]                        cvm_dbuf_uv_up_w [0:CORE_ALLOC_N-1],
    input  logic [CORE_ALLOC_N-1:0]           cvm_dbuf_ztso_w,
    input  logic                              cvm_overlay_fp_vec_c,
    input  logic [31:0]                       dbuf_bits [0:CORE_ALLOC_N-1],
    input  mosaic_pkg::decode_ctl_t           dbuf_ctl [0:CORE_ALLOC_N-1],
    input  logic [CORE_ALLOC_N-1:0]           dbuf_is_call_native_c,
    input  logic [CORE_ALLOC_N-1:0]           dbuf_is_chimera_ret_c,
    input  logic [CORE_ALLOC_N-1:0]           dbuf_is_swap_c,
    input  logic                              dbuf_valid [0:CORE_ALLOC_N-1],
    input  logic [CORE_IDX_W-1:0]             desc_wr_index [0:CORE_ALLOC_N-1],
    input  logic                              desc_wr_valid [0:CORE_ALLOC_N-1],
    input  logic [CORE_BANKS-1:0]             disp_prf_rsp_valid,
    input  logic [2:0][CORE_IGEN_W-1:0]       disp_rq_gen,
    input  logic [2:0][CORE_TAG_W-1:0]        disp_rq_tag,
    input  logic [2:0]                        disp_rq_written,
    input  logic [CORE_DSP_ERQ_N*CORE_IGEN_W-1:0] disp_rqx_gen,
    input  logic [CORE_DSP_ERQ_N*CORE_TAG_W-1:0] disp_rqx_tag,
    input  logic [CORE_DSP_ERQ_N-1:0]         disp_rqx_written,
    input  mosaic_uop_pkg::wb_event_t         fp1_wb_ev,
    input  logic [15:0]                       fp1_wb_hi16_w,
    input  logic                              fp1_wb_is_fp80_w,
    input  logic                              fp1_wb_is_int_borrow_w,
    input  logic                              fp1_wb_ready,
    input  logic                              fp1_wb_valid,
    input  logic                              fp_ret_wr_any_c,
    input  logic                              fp_state_off_c,
    input  mosaic_uop_pkg::wb_event_t         fp_wb_ev,
    input  logic [15:0]                       fp_wb_hi16_w,
    input  logic                              fp_wb_is_fp80_w,
    input  logic                              fp_wb_is_int_borrow_w,
    input  logic                              fp_wb_ready,
    input  logic                              fp_wb_valid,
    input  logic [CORE_XLEN-1:0]              mir_save_val_c,
    input  logic                              omni_wb_ready_c,
    input  logic [CORE_BANKS*CORE_TAG_W-1:0]  prf_rd2_tag,
    input  logic [CORE_BANKS-1:0]             prf_rd2_valid,
    input  logic [CORE_BANKS*CORE_TAG_W-1:0]  prf_rd_tag,
    input  logic [CORE_BANKS-1:0]             prf_rd_valid,
    input  logic [CORE_BANKS-1:0]             prf_rsp2_bad,
    input  logic [CORE_BANKS*CORE_XLEN-1:0]   prf_rsp2_data,
    input  logic [CORE_BANKS-1:0]             prf_rsp2_never,
    input  logic [CORE_BANKS-1:0]             prf_rsp2_valid,
    input  logic [CORE_BANKS-1:0]             prf_rsp_bad,
    input  logic [CORE_BANKS*CORE_XLEN-1:0]   prf_rsp_data,
    input  logic [CORE_BANKS-1:0]             prf_rsp_never,
    input  logic [CORE_BANKS-1:0]             prf_wr_en,
    input  logic                              redirect_valid,
    input  logic                              ren_alloc_is_x0 [0:CORE_ALLOC_N-1],
    input  logic                              ren_alloc_new_valid [0:CORE_ALLOC_N-1],
    input  logic [CORE_REN_RET_N-1:0][2:0]    ren_cmt_ext_p_idx,
    input  logic [CORE_REN_RET_N-1:0]         ren_cmt_ext_p_v,
    input  logic                              ren_commit_is_fp [0:CORE_RET_N-1],
    input  logic [4:0]                        ren_commit_rd [0:CORE_RET_N-1],
    input  logic [CORE_TAG_W-1:0]             ren_commit_tag [0:CORE_RET_N-1],
    input  logic                              ren_commit_valid [0:CORE_RET_N-1],
    input  logic [CORE_EXT_DBG_N*CORE_MAP_W-1:0] ren_dbg_cmt_map_ext,
    input  logic [CORE_TAG_W-1:0]             ren_dst2_tag [0:CORE_ALLOC_N-1],
    input  logic                              ren_flush_restore,
    input  logic [CORE_PRF_N-1:0]             ren_gen_valid,
    input  logic [CORE_IGEN_W-1:0]            ren_new_gen [0:CORE_ALLOC_N-1],
    input  logic [CORE_TAG_W-1:0]             ren_new_tag_disp [0:CORE_ALLOC_N-1],
    input  logic                              ren_rs_bypass [0:3*CORE_ALLOC_N-1],
    input  logic [CORE_IGEN_W-1:0]            ren_rs_gen [0:3*CORE_ALLOC_N-1],
    input  logic                              ren_rs_is_x0 [0:3*CORE_ALLOC_N-1],
    input  logic [CORE_TAG_W-1:0]             ren_rs_tag [0:3*CORE_ALLOC_N-1],
    input  logic                              ren_squash,
    input  logic [CORE_IDX_W-1:0]             retire_clr_index [0:CORE_RET_N-1],
    input  logic                              retire_clr_valid [0:CORE_RET_N-1],
    input  logic                              rob_flush_pulse,
    input  logic [CORE_IDX_W-1:0]             rob_head_index [0:CORE_RET_N-1],
    input  logic                              rob_retire_ack [0:CORE_RET_N-1],
    input  logic                              rst,
    input  logic                              sys_head,
    input  logic                              sys_mret_q,
    input  logic                              sys_sret_q,
    input  logic                              trap_decision,
    input  logic                              uexit_hw_en_c,
    input  logic [CORE_UVRF_TAG_W-1:0]        uv_rd1_tag_c,
    input  logic                              uv_rd1_valid_c,
    input  logic                              uv_vbuf_dirty_c,
    input  logic [UVRF_W-1:0]                 uv_wb1_data_c,
    input  logic [CORE_UVRF_TAG_W-1:0]        uv_wb1_tag_c,
    input  logic                              uv_wb1_valid_c,
    input  logic [CORE_IDX_W-1:0]             vec_index_q,
    input  logic                              vec_valid_q,
    input  logic [CORE_IGEN_W-1:0]            wu1_gen,
    input  logic [CORE_TAG_W-1:0]             wu1_tag,
    input  logic [CORE_XLEN-1:0]              wu1_val,
    input  logic                              wu1_valid,
    input  logic [CORE_IGEN_W-1:0]            wu_gen,
    input  logic [CORE_TAG_W-1:0]             wu_tag,
    input  logic [CORE_XLEN-1:0]              wu_val,
    input  logic                              wu_valid,
    input  logic [CORE_EWB_N*CORE_IGEN_W-1:0] wux_gen,
    input  logic [CORE_EWB_N*CORE_TAG_W-1:0]  wux_tag,
    input  logic [CORE_EWB_N*CORE_XLEN-1:0]   wux_val,
    input  logic [CORE_EWB_N-1:0]             wux_valid,
    input  logic                              ztso_en_c,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic                              aux6_alloc_stall_c,
    output logic [5:0]                        aux6_csr_rdata_c,
    output logic [63:0]                       aux6_iq_rdy_mask_c,
    output logic [CORE_ALU_PER_CLU-1:0]       c_aux6_rd_en [0:CORE_CLUSTERS-1],
    output logic [CORE_ALU_PER_CLU-1:0]       c_aux6_rd_ready [0:CORE_CLUSTERS-1],
    output logic [CORE_ALU_PER_CLU*6-1:0]     c_aux6_rd_val [0:CORE_CLUSTERS-1],
    output logic [5:0]                        c_ins1_aux6_tag [0:CORE_CLUSTERS-1],
    output logic                              c_ins1_aux6_use [0:CORE_CLUSTERS-1],
    output logic                              c_ins1_cf_rdy [0:CORE_CLUSTERS-1],
    output logic [5:0]                        c_ins1_cf_tag [0:CORE_CLUSTERS-1],
    output logic                              c_ins1_cf_use [0:CORE_CLUSTERS-1],
    output logic                              c_ins1_cf_val [0:CORE_CLUSTERS-1],
    output logic                              c_ins1_spazo_rdy [0:CORE_CLUSTERS-1],
    output logic [5:0]                        c_ins1_spazo_tag [0:CORE_CLUSTERS-1],
    output logic                              c_ins1_spazo_use [0:CORE_CLUSTERS-1],
    output logic [4:0]                        c_ins1_spazo_val [0:CORE_CLUSTERS-1],
    output logic [5:0]                        c_ins_aux6_tag [0:CORE_CLUSTERS-1],
    output logic                              c_ins_aux6_use [0:CORE_CLUSTERS-1],
    output logic                              c_ins_cf_rdy [0:CORE_CLUSTERS-1],
    output logic [5:0]                        c_ins_cf_tag [0:CORE_CLUSTERS-1],
    output logic                              c_ins_cf_use [0:CORE_CLUSTERS-1],
    output logic                              c_ins_cf_val [0:CORE_CLUSTERS-1],
    output logic                              c_ins_spazo_rdy [0:CORE_CLUSTERS-1],
    output logic [5:0]                        c_ins_spazo_tag [0:CORE_CLUSTERS-1],
    output logic                              c_ins_spazo_use [0:CORE_CLUSTERS-1],
    output logic [4:0]                        c_ins_spazo_val [0:CORE_CLUSTERS-1],
    output logic [23:0]                       df_wb_cf_tag_c,
    output logic [3:0]                        df_wb_cf_val_c,
    output logic [3:0]                        df_wb_cf_valid_c,
    output logic [23:0]                       df_wb_spazo_tag_c,
    output logic [19:0]                       df_wb_spazo_val_c,
    output logic [3:0]                        df_wb_spazo_valid_c,
    output logic [CORE_BANKS-1:0]             disp_prf_rsp2_bad_eff,
    output logic [CORE_BANKS*CORE_XLEN-1:0]   disp_prf_rsp2_data_eff,
    output logic [CORE_BANKS-1:0]             disp_prf_rsp2_never_eff,
    output logic [CORE_BANKS-1:0]             disp_prf_rsp2_valid_eff,
    output logic [CORE_BANKS-1:0]             disp_prf_rsp_bad_eff,
    output logic [CORE_BANKS*CORE_XLEN-1:0]   disp_prf_rsp_data_eff,
    output logic [CORE_BANKS-1:0]             disp_prf_rsp_never_eff,
    output logic [CORE_BANKS-1:0]             disp_prf_rsp_valid_eff,
    output logic [2:0]                        disp_rq_written_eff,
    output logic [CORE_DSP_ERQ_N-1:0]         disp_rqx_written_eff,
    output logic                              mir_rest_active_c,
    output logic [CORE_XLEN-1:0]              mir_rest_prf_wr_data_c,
    output logic                              mir_rest_prf_wr_en_c,
    output logic [CORE_IGEN_W-1:0]            mir_rest_prf_wr_gen_c,
    output logic [CORE_TAG_W-1:0]             mir_rest_prf_wr_tag_c,
    output logic                              omni_exc_offer_c,
    output logic                              omni_md0_cand_c,
    output logic                              omni_md0_hit_c,
    output logic                              omni_md0_rdy_c,
    output logic                              omni_md1_cand_c,
    output logic                              omni_md1_hit_c,
    output logic                              omni_md1_rdy_c,
    output logic                              omni_vec_vfix128_c,
    output logic                              omni_vec_vfix256_c,
    output logic                              omni_vec_vta_ovr_c,
    output logic                              omni_vec_vta_val_c,
    output logic                              omni_vec_vta_zero_c,
    output mosaic_uop_pkg::wb_event_t         omni_wb_ev_c,
    output logic                              omni_wb_valid_c,
    output logic                              ren_alloc_is_x0_eff [0:CORE_ALLOC_N-1],
    output logic                              ren_alloc_new_valid_eff [0:CORE_ALLOC_N-1],
    output logic [CORE_PRF_N-1:0]             ren_gen_valid_eff,
    output logic [CORE_IGEN_W-1:0]            ren_new_gen_eff [0:CORE_ALLOC_N-1],
    output logic [CORE_TAG_W-1:0]             ren_new_tag_disp_eff [0:CORE_ALLOC_N-1],
    output logic                              ren_rs_bypass_eff [0:3*CORE_ALLOC_N-1],
    output logic [CORE_IGEN_W-1:0]            ren_rs_gen_eff [0:3*CORE_ALLOC_N-1],
    output logic                              ren_rs_is_x0_eff [0:3*CORE_ALLOC_N-1],
    output logic [CORE_TAG_W-1:0]             ren_rs_tag_eff [0:3*CORE_ALLOC_N-1],
    output logic [CORE_ROB_N-1:0]             rob_agu_addr32_q,
    output logic [CORE_ROB_N-1:0]             rob_agu_linmem_q,
    output logic [1:0]                        rob_agu_seg_sel_q [0:CORE_ROB_N-1],
    output logic [CORE_ROB_N-1:0]             rob_call_ret_use_rs1_q,
    output logic [CORE_XLEN-1:0]              rob_call_tgt_q [0:CORE_ROB_N-1],
    output logic [CORE_ROB_N-1:0]             rob_cvm_is_load_q,
    output logic [CORE_ROB_N-1:0]             rob_cvm_is_uexit_q,
    output logic [CORE_ROB_N-1:0]             rob_cvm_pair_head_q,
    output logic [3:0]                        rob_cvm_uexit_glen_q [0:CORE_ROB_N-1],
    output logic [31:0]                       rob_cvm_uexit_raw_q [0:CORE_ROB_N-1],
    output logic [7:0]                        rob_cvm_uexit_reason_q [0:CORE_ROB_N-1],
    output logic [CORE_ROB_N-1:0]             rob_ext_persist_dep_q,
    output logic [CORE_ROB_N-1:0]             rob_ext_persist_wr_q,
    output logic [7:0]                        rob_fp80_meta_q [0:CORE_ROB_N-1],
    output logic [CORE_UVRF_TAG_W-1:0]        rob_fp_src1_ptag_q [0:CORE_ROB_N-1],
    output logic [CORE_UVRF_TAG_W-1:0]        rob_fp_src2_ptag_q [0:CORE_ROB_N-1],
    output logic [CORE_UVRF_TAG_W-1:0]        rob_fp_src3_ptag_q [0:CORE_ROB_N-1],
    output logic [CORE_ROB_N-1:0]             rob_is_call_native_q,
    output logic [CORE_ROB_N-1:0]             rob_is_chimera_ret_q,
    output logic [15:0]                       rob_omni_guard_tval_q [0:CORE_ROB_N-1],
    output logic [CORE_ROB_N-1:0]             rob_omni_guard_uexit_q,
    output logic [CORE_ROB_N-1:0]             rob_rd_ext_q,
    output logic [CORE_ROB_N-1:0]             rob_sec_op_fault_q,
    output logic [2:0]                        rob_sec_pc_delta_q [0:CORE_ROB_N-1],
    output logic [CORE_ROB_N-1:0]             rob_uop_ztso_q,
    output logic [CORE_ROB_N-1:0]             rob_uv_any_fp80_bank_q,
    output logic [CORE_ROB_N-1:0]             rob_uv_any_vs_bank_q,
    output logic [63:0][CORE_UVRF_TAG_W-1:0]  uv_cmt_rat_w,
    output logic                              uv_f89_stall_c,
    output logic [CORE_UVRF_FCNT_W-1:0]       uv_free_count_w,
    output logic [CORE_UVRF_ENTRIES-1:0]      uv_free_mask_w,
    output logic                              uv_fs_dirty_w,
    output logic                              uv_keep32_stall_c,
    output logic                              uv_mir_drain_stall_c,
    output logic                              uv_mir_wr_full_c,
    output logic                              uv_mir_wr_nonempty_c,
    output logic [15:0]                       uv_rd0_hi16_w,
    output logic                              uv_rd0_pend_q,
    output logic [CORE_UVRF_TAG_W-1:0]        uv_rd0_ptag_q,
    output logic                              uv_rd0_rsp_valid_w,
    output logic                              uv_rd1_ready_w,
    output logic [UVRF_W-1:0]                 uv_rd1_rsp_data_w,
    output logic                              uv_rd1_rsp_valid_w,
    output logic                              uv_rmw_live_c,
    output logic [CORE_IGEN_W-1:0]            uv_tag_gen_q [0:CORE_UVRF_ENTRIES-1],
    output logic [15:0]                       uv_tag_hi16_q [0:CORE_UVRF_ENTRIES-1],
    output logic [1:0]                        uv_tag_upper_mode_q [0:CORE_UVRF_ENTRIES-1],
    output logic [CORE_UVRF_ENTRIES-1:0]      uv_tag_zero32_q,
    output logic                              uv_v31_part_en_c,
    output logic                              uv_v31_wbq_hold_c,
    output logic                              uv_wb1_ready_w,
    output logic                              uv_wbq_full_c,
    output logic                              uv_wbq_nonempty_c
);
  /* verilator lint_off UNUSEDPARAM */
  /* verilator lint_off PINCONNECTEMPTY */

  // Private internal signals moved from mosaic_core
  /* verilator lint_off UNUSEDSIGNAL */
  logic                              chimera_ret_into_ovl_c;
  logic                              chimera_ret_ovl_skip_q;
  logic [CORE_IGEN_W-1:0]            mir_rest_tag_gen_q [0:CORE_PRF_N-1];
  logic [CORE_PRF_N-1:0]             mir_rest_tag_valid_q;
  logic                              native_call_ovl_clean_q;
  logic [5:0]                        o_aux6_arch_o;
  logic [CORE_ROB_N-1:0]             rob_uv_is_f89_q;
  logic [CORE_ROB_N-1:0]             rob_uv_is_fp80_bank_q;
  logic [CORE_ALLOC_N-1:0]           uv_alloc_acc_w;
  logic [CORE_ALLOC_N-1:0]           uv_alloc_fp80_bank_c;
  logic [CORE_ALLOC_N-1:0][CORE_UVRF_TAG_W-1:0] uv_alloc_new_ptag_w;
  logic [CORE_ALLOC_N-1:0][CORE_UVRF_TAG_W-1:0] uv_alloc_old_ptag_w;
  logic [CORE_BR_CKPT_N-1:0]         uv_ckpt_valid_w;
  logic [CORE_RET_N-1:0]             uv_cmt_fp80_bank_c;
  logic [CORE_ALLOC_N-1:0]           uv_is_fp80_bank_a_c;
  logic [CORE_ALLOC_N-1:0]           uv_is_vs_bank_a_c;
  logic [2:0]                        uv_mir_rd_idx_c;
  logic                              uv_mir_rd_ready_w;
  logic [63:0]                       uv_mir_rd_rsp_data_w;
  logic                              uv_mir_rd_rsp_valid_w;
  logic                              uv_mir_rd_valid_c;
  logic [63:0]                       uv_mir_wr_data_c;
  logic [2:0]                        uv_mir_wr_idx_c;
  logic                              uv_mir_wr_ready_w;
  logic                              uv_mir_wr_valid_c;
  logic                              uv_ovl_prev_rc_q;
  logic [CORE_UVRF_ENTRIES-1:0]      uv_prf_ready_mask_w;
  logic [1:0]                        uv_rd0_hi_state_w;
  logic                              uv_rd0_ready_w;
  logic [UVRF_W-1:0]                 uv_rd0_rsp_data_w;
  logic [CORE_UVRF_TAG_W-1:0]        uv_rd0_tag_c;
  logic                              uv_rd0_valid_c;
  logic [CORE_IGEN_W-1:0]            uv_rmw_gen_q;
  logic [CORE_UVRF_TAG_W-1:0]        uv_rmw_ptag_q;
  logic [1:0]                        uv_rmw_tail_q;
  logic [3*CORE_ALLOC_N-1:0]         uv_rs_bypass_w;
  logic [3*CORE_ALLOC_N-1:0]         uv_rs_fp80_bank_c;
  logic [3*CORE_ALLOC_N-1:0][CORE_UVRF_TAG_W-1:0] uv_rs_ptag_w;
  logic [63:0][CORE_UVRF_TAG_W-1:0]  uv_spec_rat_w;
  logic [7:0][15:0]                  uv_st_hi16_arch_w;
  logic [CORE_UVRF_ENTRIES-1:0]      uv_tag_is_fp80_q;
  logic [CORE_UVRF_ENTRIES-1:0]      uv_tag_is_mmx_q;
  logic [CORE_UVRF_ENTRIES-1:0]      uv_tag_keep32_q;
  logic [CORE_UVRF_ENTRIES-1:0]      uv_tag_live_data_q;
  logic [CORE_UVRF_TAG_W-1:0]        uv_tag_old_ptag_q [0:CORE_UVRF_ENTRIES-1];
  logic [1:0]                        uv_tag_width_q [0:CORE_UVRF_ENTRIES-1];
  logic                              uv_v31_part_prev_q;
  logic                              uv_vs_dirty_w;
  logic [UVRF_W-1:0]                 uv_wb0_data_c;
  logic                              uv_wb0_fire_c;
  logic [CORE_UVRF_TAG_W-1:0]        uv_wb0_fire_ptag_c;
  logic [15:0]                       uv_wb0_hi16_c;
  logic                              uv_wb0_is_fp80_c;
  logic                              uv_wb0_is_mmx_c;
  logic [CORE_UVRF_TAG_W-1:0]        uv_wb0_old_tag_c;
  logic                              uv_wb0_ready_w;
  logic [CORE_UVRF_TAG_W-1:0]        uv_wb0_tag_c;
  logic [1:0]                        uv_wb0_upper_mode_c;
  logic                              uv_wb0_valid_c;
  logic [1:0]                        uv_wb0_width_c;
  logic [CORE_IGEN_W-1:0]            uv_wbq_ready_gen_c [0:CORE_UVRF_ENTRIES-1];
  logic [CORE_UVRF_ENTRIES-1:0]      uv_wbq_ready_mask_c;
  /* verilator lint_on UNUSEDSIGNAL */

  // ==========================================================================
  // 3b. W4 Chimera-Omni v4.0: Per-ROB 48-RAT / CHIMERA.UEXIT Metadata + UVRF
  // ==========================================================================
  always_ff @(posedge clk) begin : ff_rob_w4_v40_meta
    if (rst || rob_flush_pulse) begin
      rob_rd_ext_q           <= {CORE_ROB_N{1'b0}};
      rob_ext_persist_wr_q   <= {CORE_ROB_N{1'b0}};
      rob_ext_persist_dep_q  <= {CORE_ROB_N{1'b0}};
      rob_cvm_is_uexit_q     <= {CORE_ROB_N{1'b0}};
      rob_is_call_native_q   <= {CORE_ROB_N{1'b0}};
      rob_is_chimera_ret_q   <= {CORE_ROB_N{1'b0}};
      rob_call_ret_use_rs1_q <= {CORE_ROB_N{1'b0}};
      rob_uop_ztso_q         <= {CORE_ROB_N{1'b0}};
      rob_agu_linmem_q       <= {CORE_ROB_N{1'b0}};
      rob_agu_addr32_q       <= {CORE_ROB_N{1'b0}};
      rob_sec_op_fault_q     <= {CORE_ROB_N{1'b0}};
      rob_cvm_is_load_q      <= {CORE_ROB_N{1'b0}};
      rob_cvm_pair_head_q    <= {CORE_ROB_N{1'b0}};
      if (rst) begin
        for (int unsigned ri = 0; ri < CORE_ROB_N; ri++) begin
          rob_cvm_uexit_reason_q[ri] <= 8'd0;
          rob_cvm_uexit_raw_q[ri]    <= 32'd0;
          rob_cvm_uexit_glen_q[ri]   <= 4'd0;
          rob_call_tgt_q[ri]         <= {CORE_XLEN{1'b0}};
          rob_agu_seg_sel_q[ri]      <= 2'd0;
          rob_sec_pc_delta_q[ri]     <= 3'd0;
        end
      end
    end else begin
      // Capture ALU target value for UOP_CALL_NATIVE / CHIMERA.RET at cluster WB
      for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
        if (c_wb_valid[c] && c_wb_ready[c] &&
            (rob_is_call_native_q[c_wb_ev[c].id.rob_index] ||
             rob_is_chimera_ret_q[c_wb_ev[c].id.rob_index])) begin
          rob_call_tgt_q[c_wb_ev[c].id.rob_index] <= c_wb_ev[c].value;
        end
        if (CORE_CLU_DUAL_WB && c_wb1_valid[c] && c_wb1_ready[c] &&
            (rob_is_call_native_q[c_wb1_ev[c].id.rob_index] ||
             rob_is_chimera_ret_q[c_wb1_ev[c].id.rob_index])) begin
          rob_call_tgt_q[c_wb1_ev[c].id.rob_index] <= c_wb1_ev[c].value;
        end
      end
      for (int unsigned l = 0; l < CORE_RET_N; l++) begin
        if (rob_retire_ack[l]) begin
          rob_rd_ext_q[rob_head_index[l]]           <= 1'b0;
          rob_ext_persist_wr_q[rob_head_index[l]]   <= 1'b0;
          rob_ext_persist_dep_q[rob_head_index[l]]  <= 1'b0;
          rob_cvm_is_uexit_q[rob_head_index[l]]     <= 1'b0;
          rob_is_call_native_q[rob_head_index[l]]   <= 1'b0;
          rob_is_chimera_ret_q[rob_head_index[l]]   <= 1'b0;
          rob_call_ret_use_rs1_q[rob_head_index[l]] <= 1'b0;
          rob_uop_ztso_q[rob_head_index[l]]         <= 1'b0;
          rob_agu_linmem_q[rob_head_index[l]]       <= 1'b0;
          rob_agu_addr32_q[rob_head_index[l]]       <= 1'b0;
          rob_sec_op_fault_q[rob_head_index[l]]     <= 1'b0;
          rob_cvm_is_load_q[rob_head_index[l]]      <= 1'b0;
          rob_cvm_pair_head_q[rob_head_index[l]]    <= 1'b0;
        end
      end
      if (br_rec_fire_c) begin
        for (int unsigned ri = 0; ri < CORE_ROB_N; ri++) begin
          if (br_rec_younger_mask_c[ri]) begin
            rob_rd_ext_q[ri]           <= 1'b0;
            rob_ext_persist_wr_q[ri]   <= 1'b0;
            rob_ext_persist_dep_q[ri]  <= 1'b0;
            rob_cvm_is_uexit_q[ri]     <= 1'b0;
            rob_is_call_native_q[ri]   <= 1'b0;
            rob_is_chimera_ret_q[ri]   <= 1'b0;
            rob_call_ret_use_rs1_q[ri] <= 1'b0;
            rob_uop_ztso_q[ri]         <= 1'b0;
            rob_agu_linmem_q[ri]       <= 1'b0;
            rob_agu_addr32_q[ri]       <= 1'b0;
            rob_sec_op_fault_q[ri]     <= 1'b0;
            rob_cvm_is_load_q[ri]      <= 1'b0;
            rob_cvm_pair_head_q[ri]    <= 1'b0;
          end
        end
      end else begin
        for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
          if (desc_wr_valid[a]) begin
            logic rd_ext_a_v, e07_wr_v, e07_dep_v, is_mem_ls_a_v, is_mem_any_a_v, is_ch_meta_a_v;
            rd_ext_a_v     = cvm_dbuf_reg_ext_w[a][0] && dbuf_ctl[a].reg_write && !dbuf_ctl[a].fp_dst_fp;
            e07_wr_v       = rd_ext_a_v && !dbuf_ctl[a].rd[3];
            e07_dep_v      = e07_wr_v ||
                             (cvm_dbuf_reg_ext_w[a][1] && dbuf_ctl[a].uses_rs1 && !dbuf_ctl[a].fp_src1_fp && !dbuf_ctl[a].rs1[3]) ||
                             (cvm_dbuf_reg_ext_w[a][2] && dbuf_ctl[a].uses_rs2 && !dbuf_ctl[a].fp_src2_fp && !dbuf_ctl[a].rs2[3]) ||
                             (cvm_dbuf_reg_ext_w[a][3] && dbuf_ctl[a].uses_rs3 && !dbuf_ctl[a].is_fp      && !dbuf_ctl[a].rs3[3]);
            is_mem_ls_a_v  = (dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_LOAD) ||
                             (dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_STORE);
            is_mem_any_a_v = is_mem_ls_a_v ||
                             (dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_AMO) ||
                             (dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_LR)  ||
                             (dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_SC);
            is_ch_meta_a_v = (cvm_active_c || chimera_inj_en_i) && (dbuf_bits[a][31:16] == 16'h4348);
            rob_rd_ext_q[desc_wr_index[a]]           <= rd_ext_a_v;
            rob_ext_persist_wr_q[desc_wr_index[a]]   <= e07_wr_v;
            rob_ext_persist_dep_q[desc_wr_index[a]]  <= e07_dep_v;
            rob_cvm_is_uexit_q[desc_wr_index[a]]     <= cvm_dbuf_is_uexit_w[a];
            rob_cvm_uexit_reason_q[desc_wr_index[a]] <= cvm_dbuf_uexit_reason_w[a];
            rob_cvm_uexit_raw_q[desc_wr_index[a]]    <= cvm_dbuf_uexit_raw_w[a];
            rob_cvm_uexit_glen_q[desc_wr_index[a]]   <= (dbuf_bits[a][31:16] == 16'h4348) ? dbuf_bits[a][3:0] : 4'd4;
            rob_is_call_native_q[desc_wr_index[a]]   <= dbuf_is_call_native_c[a];
            rob_is_chimera_ret_q[desc_wr_index[a]]   <= dbuf_is_chimera_ret_c[a];
            rob_call_ret_use_rs1_q[desc_wr_index[a]] <= dbuf_ctl[a].uses_rs1;
            rob_uop_ztso_q[desc_wr_index[a]]         <= is_mem_any_a_v &&
                                                        (ztso_en_c || cvm_dbuf_ztso_w[a] ||
                                                         (chimera_inj_en_i && is_ch_meta_a_v && dbuf_bits[a][15]));
            rob_agu_linmem_q[desc_wr_index[a]]       <= is_mem_any_a_v &&
                                                        (cvm_dbuf_is_linmem_w[a] ||
                                                         (chimera_inj_en_i && is_ch_meta_a_v && dbuf_bits[a][10]));
            rob_agu_seg_sel_q[desc_wr_index[a]]      <= ((is_mem_ls_a_v || (chimera_inj_en_i && is_mem_any_a_v)) && is_ch_meta_a_v)
                                                        ? dbuf_bits[a][7:6] : 2'd0;
            rob_agu_addr32_q[desc_wr_index[a]]       <= (is_mem_ls_a_v || (chimera_inj_en_i && is_mem_any_a_v)) && is_ch_meta_a_v &&
                                                        (dbuf_bits[a][11] || (dbuf_bits[a][7:6] == 2'b11));
            rob_sec_op_fault_q[desc_wr_index[a]]     <= is_mem_ls_a_v && is_ch_meta_a_v &&
                                                        (chimera_inj_en_i
                                                         ? (!dbuf_bits[a][8] && (dbuf_bits[a][2:0] != 3'd0))
                                                         : (dbuf_bits[a][15:13] != 3'd0));
            rob_sec_pc_delta_q[desc_wr_index[a]]     <= (is_mem_ls_a_v && is_ch_meta_a_v)
                                                        ? (chimera_inj_en_i
                                                           ? (!dbuf_bits[a][8] ? dbuf_bits[a][2:0] : 3'd0)
                                                           : dbuf_bits[a][15:13])
                                                        : 3'd0;
            rob_cvm_is_load_q[desc_wr_index[a]]      <= (dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_LOAD);
            rob_cvm_pair_head_q[desc_wr_index[a]]    <= CORE_PAIR_MEM_EN && cvm_active_c && !chimera_inj_en_i &&
                                                        is_ch_meta_a_v && is_mem_ls_a_v &&
                                                        dbuf_bits[a][4] && !dbuf_bits[a][5];
          end
        end
      end
    end
  end

  // P1-3: Only skip 8-beat f0..f7 -> e0..e7 restore when returning cleanly from a
  // U->U CALL_NATIVE back into active overlay mode with zero intervening trap/xRET/FP-write!
  assign chimera_ret_into_ovl_c = CORE_UVRF_EN && csr_scfg_chimera[0] &&
                                  (csr_uchimera_saved_mode != 8'd0) &&
                                  (csr_scfg_chimera[12] || cvm_active_omni_cfg_w[23]);
  always_ff @(posedge clk) begin : ff_chimera_ret_ovl_skip
    if (rst) begin
      chimera_ret_ovl_skip_q  <= 1'b0;
      native_call_ovl_clean_q <= 1'b0;
    end else begin
      if (call_native_commit_fire_c) begin
        native_call_ovl_clean_q <= cvm_overlay_fp_vec_c;
      end else if (chimera_ret_commit_fire_c || trap_decision ||
                   (rob_retire_ack[0] && sys_head && (sys_mret_q || sys_sret_q)) ||
                   fp_ret_wr_any_c) begin
        native_call_ovl_clean_q <= 1'b0;
      end
      if (chimera_ret_commit_fire_c) begin
        chimera_ret_ovl_skip_q <= native_call_ovl_clean_q && chimera_ret_into_ovl_c;
      end else if (cvm_overlay_fp_vec_c || trap_decision ||
                   (rob_retire_ack[0] && sys_head && (sys_mret_q || sys_sret_q)) ||
                   fp_ret_wr_any_c) begin
        chimera_ret_ovl_skip_q <= 1'b0;
      end
    end
  end

  generate
    if (CORE_UVRF_EN) begin : g_uvrf
      localparam int unsigned UV_LANE_W = (CORE_ALLOC_N <= 1) ? 1 : $clog2(CORE_ALLOC_N);

      logic [CORE_ALLOC_N-1:0]                     uv_alloc_req_c;
      logic [CORE_ALLOC_N-1:0][4:0]                uv_alloc_arch_c;
      logic [CORE_ALLOC_N-1:0][1:0]                uv_alloc_up_c;
      logic [CORE_ALLOC_N-1:0][1:0]                uv_alloc_width_c;
      logic [3*CORE_ALLOC_N-1:0][4:0]              uv_rs_arch_c;
      logic                                        uv_ckpt_save_c;
      logic [CORE_BR_CKPT_W-1:0]                   uv_ckpt_save_id_c;
      logic [UV_LANE_W-1:0]                        uv_ckpt_save_lane_c;
      logic [CORE_BR_CKPT_N-1:0]                   uv_ckpt_save_oh_c;
      logic [CORE_BR_CKPT_N-1:0]                   uv_ckpt_rel_mask_c;
      logic [CORE_RET_N-1:0]                       uv_cmt_valid_c;
      logic [CORE_RET_N-1:0][4:0]                  uv_cmt_arch_c;
      logic [CORE_RET_N-1:0][CORE_UVRF_TAG_W-1:0]  uv_cmt_ptag_c;
      logic [CORE_IGEN_W-1:0]                      uv_tag_gen_next_c [0:CORE_ALLOC_N-1];

      assign uv_v31_part_en_c  = CORE_UVRF_EN && csr_scfg_chimera[14];
      assign uv_v31_wbq_hold_c = uv_v31_part_en_c && (uv_wbq_nonempty_c || uv_rmw_live_c);

      // Safe state-only guard for Phase 3B 4-slot f8/f9 context-restore staging buffer
      // (avoids UNOPTFLAT loop on u_uvrf.alloc_ready_o while permitting 2-wide FLD f8+f9!)
      always_comb begin : comb_uv_f89_stall
        logic next_has_f89_v;
        next_has_f89_v = 1'b0;
        for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
          if (dbuf_valid[a] && dbuf_ctl[a].fp_dst_fp && dbuf_ctl[a].reg_write &&
              ((dbuf_ctl[a].rd == 5'd8) || (dbuf_ctl[a].rd == 5'd9))) begin
            next_has_f89_v = 1'b1;
          end
        end
        uv_f89_stall_c = uv_v31_part_en_c && !cvm_overlay_fp_vec_c &&
                         (|rob_uv_is_f89_q) && next_has_f89_v;
      end

      always_comb begin : comb_uv_alloc_and_ckpt
        uv_alloc_req_c       = '0;
        uv_alloc_arch_c      = '0;
        uv_alloc_up_c        = '0;
        uv_alloc_width_c     = '0;
        uv_alloc_fp80_bank_c = '0;
        uv_is_fp80_bank_a_c  = '0;
        uv_is_vs_bank_a_c    = '0;
        uv_rs_arch_c         = '0;
        uv_rs_fp80_bank_c    = '0;
        uv_ckpt_save_c       = 1'b0;
        uv_ckpt_save_id_c    = {CORE_BR_CKPT_W{1'b0}};
        uv_ckpt_save_lane_c  = {UV_LANE_W{1'b0}};
        uv_ckpt_save_oh_c    = {CORE_BR_CKPT_N{1'b0}};
        for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
          logic       is_fp_dst_v, is_w32_v, is_fp80_op_v, is_fp80_any_v, is_cvt_to_n_v, is_cvt_fr_n_v;
          logic       dst_fp80_b_v, src_fp80_b_v;
          logic [1:0] up_v;
          /* verilator lint_off UNUSEDSIGNAL */
          logic [7:0] fm_v;
          /* verilator lint_on UNUSEDSIGNAL */
          fm_v          = cvm_dbuf_fp80_meta_w[a];
          is_fp80_op_v  = fm_v[7] || fm_v[3] || fm_v[2];
          is_fp80_any_v = uv_v31_part_en_c && cvm_overlay_fp_vec_c && is_fp80_op_v;
          is_cvt_to_n_v = fm_v[7] && (fm_v[5:4] == 2'd3) &&  fm_v[6];
          is_cvt_fr_n_v = fm_v[7] && (fm_v[5:4] == 2'd3) && !fm_v[6];
          dst_fp80_b_v  = is_fp80_any_v && !is_cvt_to_n_v;
          src_fp80_b_v  = is_fp80_any_v && !is_cvt_fr_n_v;
          uv_is_fp80_bank_a_c[a] = cvm_overlay_fp_vec_c && is_fp80_op_v;
          uv_is_vs_bank_a_c[a]   = cvm_overlay_fp_vec_c &&
                                   (!is_fp80_any_v || is_cvt_to_n_v || is_cvt_fr_n_v);
          is_fp_dst_v   = desc_wr_valid[a] && !rob_flush_pulse && !br_rec_fire_c &&
                          dbuf_ctl[a].fp_dst_fp && dbuf_ctl[a].reg_write;
          up_v          = (cvm_overlay_fp_vec_c && !dst_fp80_b_v) ? cvm_dbuf_uv_up_w[a] : 2'b00;
          is_w32_v      = (up_v != 2'b00) &&
                          ((dbuf_ctl[a].is_fp && dbuf_ctl[a].fp_fmt) ||
                           ((dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_LOAD) &&
                            (dbuf_ctl[a].mem_size == mosaic_pkg::SZ_WORD)));
          uv_alloc_req_c[a]       = is_fp_dst_v;
          uv_alloc_arch_c[a]      = dbuf_ctl[a].rd;
          uv_alloc_up_c[a]        = up_v;
          uv_alloc_width_c[a]     = is_w32_v ? 2'b00 : 2'b01;
          uv_alloc_fp80_bank_c[a] = dst_fp80_b_v;
          uv_rs_arch_c[3*a + 0]      = dbuf_ctl[a].uses_rs1 ? dbuf_ctl[a].rs1 : 5'd0;
          uv_rs_arch_c[3*a + 1]      = dbuf_ctl[a].uses_rs2 ? dbuf_ctl[a].rs2 : 5'd0;
          uv_rs_arch_c[3*a + 2]      = dbuf_ctl[a].uses_rs3 ? dbuf_ctl[a].rs3 : 5'd0;
          uv_rs_fp80_bank_c[3*a + 0] = src_fp80_b_v;
          uv_rs_fp80_bank_c[3*a + 1] = src_fp80_b_v;
          uv_rs_fp80_bank_c[3*a + 2] = src_fp80_b_v;
          if (!uv_ckpt_save_c && br_ckpt_take_c[a]) begin
            uv_ckpt_save_c      = 1'b1;
            uv_ckpt_save_id_c   = br_ckpt_id_flat_c[a*CORE_BR_CKPT_W +: CORE_BR_CKPT_W];
            uv_ckpt_save_lane_c = UV_LANE_W'(a);
            uv_ckpt_save_oh_c   = {{(CORE_BR_CKPT_N-1){1'b0}}, 1'b1} <<
                                  br_ckpt_id_flat_c[a*CORE_BR_CKPT_W +: CORE_BR_CKPT_W];
          end
        end
        uv_ckpt_rel_mask_c = uv_ckpt_valid_w & ~br_ckpt_valid_q & ~uv_ckpt_save_oh_c;

        for (int unsigned l = 0; l < CORE_RET_N; l++) begin
          logic is_uv_cmt_v;
          is_uv_cmt_v = ren_commit_valid[l] && ren_commit_is_fp[l] &&
                        (32'(ren_commit_tag[l]) >= 32'(CORE_UVRF_TAG_BASE));
          uv_cmt_valid_c[l]     = is_uv_cmt_v;
          uv_cmt_arch_c[l]      = ren_commit_rd[l];
          uv_cmt_fp80_bank_c[l] = is_uv_cmt_v && rob_uv_is_fp80_bank_q[rob_head_index[l]];
          uv_cmt_ptag_c[l]      = is_uv_cmt_v
                                  ? CORE_UVRF_TAG_W'(ren_commit_tag[l] - CORE_TAG_W'(CORE_UVRF_TAG_BASE))
                                  : {CORE_UVRF_TAG_W{1'b0}};
        end
      end

      // UP_KEEP_128 hazard guard (P0-5):
      //   1) Hold 32b RAW consumers until producer's RMW finishes (`uv_tag_keep32_q`).
      //   2) Hold ANY UP_KEEP_128 write until its destination's previous tag `old_ptag`
      //      has committed live data in UVRF (`uv_tag_live_data_q[old_ptag] == 1`) and
      //      older VPU / RMW writes have drained, preventing OoO zeroing of upper bits.
      always_comb begin : comb_uv_keep32_stall
        logic                       is_fp_s_v;
        logic [4:0]                 r_v;
        logic [5:0]                 uvi_v;
        logic [CORE_UVRF_TAG_W-1:0] pt_v;
        uv_keep32_stall_c = 1'b0;
        is_fp_s_v         = 1'b0;
        r_v               = 5'd0;
        uvi_v             = 6'd0;
        pt_v              = {CORE_UVRF_TAG_W{1'b0}};
        for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
          if (dbuf_valid[a]) begin
            for (int unsigned s = 0; s < 3; s++) begin
              is_fp_s_v = (s == 0) ? (dbuf_ctl[a].uses_rs1 && dbuf_ctl[a].fp_src1_fp)
                        : ((s == 1) ? (dbuf_ctl[a].uses_rs2 && dbuf_ctl[a].fp_src2_fp)
                                    : (dbuf_ctl[a].uses_rs3 && dbuf_ctl[a].is_fp));
              r_v   = (s == 0) ? dbuf_ctl[a].rs1 : ((s == 1) ? dbuf_ctl[a].rs2 : dbuf_ctl[a].rs3);
              uvi_v = {cvm_overlay_fp_vec_c, r_v};
              pt_v  = uv_spec_rat_w[uvi_v];
              if (is_fp_s_v && (32'(pt_v) < 32'(CORE_UVRF_ENTRIES)) &&
                  uv_tag_keep32_q[pt_v]) begin
                uv_keep32_stall_c = 1'b1;
              end
            end
            if (dbuf_ctl[a].fp_dst_fp && dbuf_ctl[a].reg_write &&
                (cvm_dbuf_uv_up_w[a] == 2'b10)) begin
              uvi_v = {cvm_overlay_fp_vec_c, dbuf_ctl[a].rd};
              pt_v  = uv_spec_rat_w[uvi_v];
              if (((32'(pt_v) < 32'(CORE_UVRF_ENTRIES)) && !uv_tag_live_data_q[pt_v]) ||
                  vec_valid_q || uv_vbuf_dirty_c || uv_rmw_live_c) begin
                uv_keep32_stall_c = 1'b1;
              end
            end
          end
        end
      end

      mosaic_uvrf #(
          .ENTRIES             (CORE_UVRF_ENTRIES),
          .UVRF_W              (UVRF_W),
          .LANES               (CORE_ALLOC_N),
          .COMMIT_LANES        (CORE_RET_N),
          .NUM_BR_CKPT         (CORE_BR_CKPT_N),
          .ARCH_HALF           (32),
          .USE_ICS55_HARD_SRAM (USE_ICS55_HARD_SRAM)
      ) u_uvrf (
          .clk_i                  (clk),
          .rst_n_i                (!rst),
          .overlay_fp_vec_i       (cvm_overlay_fp_vec_c),
          .v31_partition_en_i     (uv_v31_part_en_c),
          .alloc_req_i            (uv_alloc_req_c),
          .alloc_arch_i           (uv_alloc_arch_c),
          .alloc_is_vec_i         ({CORE_ALLOC_N{1'b0}}),
          .alloc_is_ext_mirror_i  ({CORE_ALLOC_N{1'b0}}),
          .alloc_is_fp80_bank_i   (uv_alloc_fp80_bank_c),
          .alloc_upper_mode_i     (uv_alloc_up_c),
          .alloc_ready_o          (),
          .alloc_accepted_o       (uv_alloc_acc_w),
          .alloc_new_ptag_o       (uv_alloc_new_ptag_w),
          .alloc_old_ptag_o       (uv_alloc_old_ptag_w),
          .alloc_needs_old_o      (),
          .alloc_uv_idx_o         (),
          .rs_arch_i              (uv_rs_arch_c),
          .rs_is_vec_i            ({(3*CORE_ALLOC_N){1'b0}}),
          .rs_is_ext_mirror_i     ({(3*CORE_ALLOC_N){1'b0}}),
          .rs_is_fp80_bank_i      (uv_rs_fp80_bank_c),
          .rs_ptag_o              (uv_rs_ptag_w),
          .rs_ready_o             (),
          .rs_bypass_o            (uv_rs_bypass_w),
          .ckpt_save_i            (uv_ckpt_save_c),
          .ckpt_save_id_i         (uv_ckpt_save_id_c),
          .ckpt_save_at_lane_en_i (1'b1),
          .ckpt_save_lane_i       (uv_ckpt_save_lane_c),
          .ckpt_restore_i         (br_rec_fire_c),
          .ckpt_restore_id_i      (br_rec_id_c),
          .ckpt_release_mask_i    (uv_ckpt_rel_mask_c),
          .flush_i                (ren_flush_restore || ren_squash),
          .commit_valid_i         (uv_cmt_valid_c),
          .commit_arch_i          (uv_cmt_arch_c),
          .commit_is_vec_i        ({CORE_RET_N{1'b0}}),
          .commit_is_ext_mirror_i ({CORE_RET_N{1'b0}}),
          .commit_is_fp80_bank_i  (uv_cmt_fp80_bank_c),
          .commit_ptag_i          (uv_cmt_ptag_c),
          .commit_accepted_o      (),
          .fs_dirty_o             (uv_fs_dirty_w),
          .vs_dirty_o             (uv_vs_dirty_w),
          .rd0_valid_i            (uv_rd0_valid_c),
          .rd0_tag_i              (uv_rd0_tag_c),
          .rd0_ready_o            (uv_rd0_ready_w),
          .rd0_rsp_valid_o        (uv_rd0_rsp_valid_w),
          .rd0_rsp_data_o         (uv_rd0_rsp_data_w),
          .rd0_hi16_o             (uv_rd0_hi16_w),
          .rd0_hi_state_o         (uv_rd0_hi_state_w),
          .rd1_valid_i            (uv_rd1_valid_c),
          .rd1_tag_i              (uv_rd1_tag_c),
          .rd1_ready_o            (uv_rd1_ready_w),
          .rd1_rsp_valid_o        (uv_rd1_rsp_valid_w),
          .rd1_rsp_data_o         (uv_rd1_rsp_data_w),
          .rd1_hi16_o             (),
          .rd1_hi_state_o         (),
          .mirror_rd_valid_i      (uv_mir_rd_valid_c),
          .mirror_rd_idx_i        (uv_mir_rd_idx_c),
          .mirror_rd_ready_o      (uv_mir_rd_ready_w),
          .mirror_rd_rsp_valid_o  (uv_mir_rd_rsp_valid_w),
          .mirror_rd_rsp_data_o   (uv_mir_rd_rsp_data_w),
          .wb0_valid_i            (uv_wb0_valid_c),
          .wb0_tag_i              (uv_wb0_tag_c),
          .wb0_old_tag_i          (uv_wb0_old_tag_c),
          .wb0_data_i             (uv_wb0_data_c),
          .wb0_upper_mode_i       (uv_wb0_upper_mode_c),
          .wb0_width_i            (uv_wb0_width_c),
          .wb0_old_data_valid_i   (1'b0),
          .wb0_old_data_i         ({UVRF_W{1'b0}}),
          .wb0_hi16_i             (uv_wb0_hi16_c),
          .wb0_is_fp80_i          (uv_wb0_is_fp80_c),
          .wb0_is_mmx_i           (uv_wb0_is_mmx_c),
          .wb0_ready_o            (uv_wb0_ready_w),
          .wb1_valid_i            (uv_wb1_valid_c),
          .wb1_tag_i              (uv_wb1_tag_c),
          .wb1_old_tag_i          ({CORE_UVRF_TAG_W{1'b0}}),
          .wb1_data_i             (uv_wb1_data_c),
          .wb1_upper_mode_i       (2'b00),
          .wb1_width_i            (2'b11),
          .wb1_old_data_valid_i   (1'b0),
          .wb1_old_data_i         ({UVRF_W{1'b0}}),
          .wb1_hi16_i             (16'd0),
          .wb1_is_fp80_i          (1'b0),
          .wb1_is_mmx_i           (1'b0),
          .wb1_ready_o            (uv_wb1_ready_w),
          .mirror_wr_valid_i      (uv_mir_wr_valid_c),
          .mirror_wr_idx_i        (uv_mir_wr_idx_c),
          .mirror_wr_data_i       (uv_mir_wr_data_c),
          .mirror_wr_en_i         (uv_mir_wr_nonempty_c),
          .mirror_wr_ready_o      (uv_mir_wr_ready_w),
          .free_mask_o            (uv_free_mask_w),
          .free_count_o           (uv_free_count_w),
          .prf_ready_mask_o       (uv_prf_ready_mask_w),
          .ckpt_valid_o           (uv_ckpt_valid_w),
          .spec_rat_o             (uv_spec_rat_w),
          .cmt_rat_o              (uv_cmt_rat_w),
          .st_hi16_arch_o         (uv_st_hi16_arch_w)
      );

      // Per-tag generation & upper-mode/width metadata table (96 entries)
      always_comb begin : comb_uv_tag_gen_next
        for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
          logic [CORE_UVRF_TAG_W-1:0] nt_v;
          logic [CORE_IGEN_W-1:0]     og_v;
          nt_v = uv_alloc_new_ptag_w[a];
          og_v = (32'(nt_v) < 32'(CORE_UVRF_ENTRIES)) ? uv_tag_gen_q[nt_v] : CORE_IGEN_W'(1);
          uv_tag_gen_next_c[a] = (og_v == {CORE_IGEN_W{1'b1}})
                                 ? CORE_IGEN_W'(1) : (og_v + CORE_IGEN_W'(1));
        end
      end

      always_ff @(posedge clk) begin : ff_uv_tag_meta
        if (rst) begin
          uv_tag_keep32_q        <= {CORE_UVRF_ENTRIES{1'b0}};
          uv_tag_zero32_q        <= {CORE_UVRF_ENTRIES{1'b0}};
          uv_tag_live_data_q     <= {CORE_UVRF_ENTRIES{1'b1}};
          uv_tag_is_fp80_q       <= {CORE_UVRF_ENTRIES{1'b0}};
          uv_tag_is_mmx_q        <= {CORE_UVRF_ENTRIES{1'b0}};
          rob_uv_is_fp80_bank_q  <= {CORE_ROB_N{1'b0}};
          rob_uv_any_fp80_bank_q <= {CORE_ROB_N{1'b0}};
          rob_uv_any_vs_bank_q   <= {CORE_ROB_N{1'b0}};
          rob_uv_is_f89_q        <= {CORE_ROB_N{1'b0}};
          for (int unsigned t = 0; t < CORE_UVRF_ENTRIES; t++) begin
            uv_tag_gen_q[t]        <= CORE_IGEN_W'(1);
            uv_tag_old_ptag_q[t]   <= {CORE_UVRF_TAG_W{1'b0}};
            uv_tag_upper_mode_q[t] <= 2'b00;
            uv_tag_width_q[t]      <= 2'b01;
            uv_tag_hi16_q[t]       <= 16'd0;
          end
          for (int unsigned r = 0; r < CORE_ROB_N; r++) begin
            rob_fp80_meta_q[r]    <= 8'd0;
            rob_fp_src1_ptag_q[r] <= {CORE_UVRF_TAG_W{1'b0}};
            rob_fp_src2_ptag_q[r] <= {CORE_UVRF_TAG_W{1'b0}};
            rob_fp_src3_ptag_q[r] <= {CORE_UVRF_TAG_W{1'b0}};
          end
        end else begin
          uv_tag_keep32_q    <= uv_tag_keep32_q & ~uv_prf_ready_mask_w & ~uv_free_mask_w;
          uv_tag_live_data_q <= uv_prf_ready_mask_w;
          if (rob_flush_pulse) begin
            rob_uv_is_f89_q <= {CORE_ROB_N{1'b0}};
          end else begin
            if (br_rec_fire_c) begin
              rob_uv_is_f89_q <= rob_uv_is_f89_q & ~br_rec_younger_mask_c;
            end
            for (int unsigned l = 0; l < CORE_RET_N; l++) begin
              if (retire_clr_valid[l]) begin
                rob_uv_is_f89_q[retire_clr_index[l]] <= 1'b0;
              end
            end
          end
          for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
            if (desc_wr_valid[a]) begin
              rob_fp80_meta_q[desc_wr_index[a]]        <= cvm_dbuf_fp80_meta_w[a];
              rob_uv_is_fp80_bank_q[desc_wr_index[a]]  <= uv_alloc_fp80_bank_c[a];
              rob_uv_any_fp80_bank_q[desc_wr_index[a]] <= uv_is_fp80_bank_a_c[a];
              rob_uv_any_vs_bank_q[desc_wr_index[a]]   <= uv_is_vs_bank_a_c[a];
              rob_fp_src1_ptag_q[desc_wr_index[a]]     <= uv_rs_ptag_w[3*a + 0];
              rob_fp_src2_ptag_q[desc_wr_index[a]]     <= uv_rs_ptag_w[3*a + 1];
              rob_fp_src3_ptag_q[desc_wr_index[a]]     <= uv_rs_ptag_w[3*a + 2];
              if (!rob_flush_pulse && !br_rec_fire_c) begin
                rob_uv_is_f89_q[desc_wr_index[a]] <= uv_v31_part_en_c && !cvm_overlay_fp_vec_c &&
                                                     dbuf_ctl[a].fp_dst_fp && dbuf_ctl[a].reg_write &&
                                                     ((dbuf_ctl[a].rd == 5'd8) || (dbuf_ctl[a].rd == 5'd9));
              end
            end
            if (uv_alloc_acc_w[a]) begin
              logic [CORE_UVRF_TAG_W-1:0] nt_v;
              nt_v = uv_alloc_new_ptag_w[a];
              if (32'(nt_v) < 32'(CORE_UVRF_ENTRIES)) begin
                uv_tag_gen_q[nt_v]        <= uv_tag_gen_next_c[a];
                uv_tag_old_ptag_q[nt_v]   <= uv_alloc_old_ptag_w[a];
                uv_tag_upper_mode_q[nt_v] <= uv_alloc_up_c[a];
                uv_tag_width_q[nt_v]      <= uv_alloc_width_c[a];
                uv_tag_keep32_q[nt_v]     <= (uv_alloc_up_c[a] == 2'b10) && (uv_alloc_width_c[a] == 2'b00);
                uv_tag_zero32_q[nt_v]     <= (uv_alloc_up_c[a] == 2'b01) && (uv_alloc_width_c[a] == 2'b00);
                uv_tag_live_data_q[nt_v]  <= 1'b0;
                uv_tag_hi16_q[nt_v]       <= (uv_v31_part_en_c && cvm_dbuf_fp80_meta_w[a][3]) ? 16'hFFFF : 16'd0;
                uv_tag_is_fp80_q[nt_v]    <= 1'b0;
                uv_tag_is_mmx_q[nt_v]     <= uv_v31_part_en_c && cvm_dbuf_fp80_meta_w[a][3];
              end
            end
          end
          // Sync narrow 16-bit FP80/MMX sideband from u_uvrf rd0 (catches Linux FLD f8/f9 restore!)
          if (uv_rd0_rsp_valid_w && uv_rd0_pend_q && (32'(uv_rd0_ptag_q) < 32'(CORE_UVRF_ENTRIES))) begin
            logic rd0_ov_v;
            rd0_ov_v = 1'b0;
            for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
              if (uv_alloc_acc_w[a] && (uv_alloc_new_ptag_w[a] == uv_rd0_ptag_q)) rd0_ov_v = 1'b1;
            end
            if (!rd0_ov_v) begin
              uv_tag_hi16_q[uv_rd0_ptag_q] <= uv_rd0_hi16_w;
            end
          end
          // Capture live Phase 3A FP80 / MMX writebacks from u_fp & u_fp1 into per-ptag sideband
          if (fp_wb_valid && fp_wb_ready && !fp_wb_is_int_borrow_w &&
              (32'(fp_wb_ev.dst.tag) >= 32'(CORE_UVRF_TAG_BASE))) begin
            logic [CORE_UVRF_TAG_W-1:0] fp0_pt_v;
            logic                       fp0_mmx_v;
            fp0_pt_v  = CORE_UVRF_TAG_W'(fp_wb_ev.dst.tag - CORE_TAG_W'(CORE_UVRF_TAG_BASE));
            fp0_mmx_v = uv_v31_part_en_c && rob_fp80_meta_q[fp_wb_ev.id.rob_index][3];
            if (32'(fp0_pt_v) < 32'(CORE_UVRF_ENTRIES)) begin
              uv_tag_hi16_q[fp0_pt_v]    <= fp0_mmx_v ? 16'hFFFF : ((uv_v31_part_en_c && fp_wb_is_fp80_w) ? fp_wb_hi16_w : 16'd0);
              uv_tag_is_fp80_q[fp0_pt_v] <= uv_v31_part_en_c && fp_wb_is_fp80_w && !fp0_mmx_v;
              uv_tag_is_mmx_q[fp0_pt_v]  <= fp0_mmx_v;
            end
          end
          if (CORE_DUAL_FPMD && fp1_wb_valid && fp1_wb_ready && !fp1_wb_is_int_borrow_w &&
              (32'(fp1_wb_ev.dst.tag) >= 32'(CORE_UVRF_TAG_BASE))) begin
            logic [CORE_UVRF_TAG_W-1:0] fp1_pt_v;
            logic                       fp1_mmx_v;
            fp1_pt_v  = CORE_UVRF_TAG_W'(fp1_wb_ev.dst.tag - CORE_TAG_W'(CORE_UVRF_TAG_BASE));
            fp1_mmx_v = uv_v31_part_en_c && rob_fp80_meta_q[fp1_wb_ev.id.rob_index][3];
            if (32'(fp1_pt_v) < 32'(CORE_UVRF_ENTRIES)) begin
              uv_tag_hi16_q[fp1_pt_v]    <= fp1_mmx_v ? 16'hFFFF : ((uv_v31_part_en_c && fp1_wb_is_fp80_w) ? fp1_wb_hi16_w : 16'd0);
              uv_tag_is_fp80_q[fp1_pt_v] <= uv_v31_part_en_c && fp1_wb_is_fp80_w && !fp1_mmx_v;
              uv_tag_is_mmx_q[fp1_pt_v]  <= fp1_mmx_v;
            end
          end
        end
      end

      // Merge u_uvrf FP rename outputs with u_rename integer rename outputs for u_disp
      always_comb begin : comb_uv_disp_rename_mux
        logic                       is_fp_s_v;
        logic [CORE_UVRF_TAG_W-1:0] sp_v;
        logic [CORE_IGEN_W-1:0]     sg_v;
        is_fp_s_v = 1'b0;
        sp_v      = {CORE_UVRF_TAG_W{1'b0}};
        sg_v      = {CORE_IGEN_W{1'b0}};
        for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
          if (dbuf_ctl[a].fp_dst_fp && dbuf_ctl[a].reg_write) begin
            ren_alloc_is_x0_eff[a]     = 1'b0;
            ren_alloc_new_valid_eff[a] = uv_alloc_acc_w[a];
            ren_new_tag_disp_eff[a]    = CORE_TAG_W'(CORE_UVRF_TAG_BASE) + CORE_TAG_W'(uv_alloc_new_ptag_w[a]);
            ren_new_gen_eff[a]         = uv_tag_gen_next_c[a];
          end else begin
            ren_alloc_is_x0_eff[a]     = ren_alloc_is_x0[a];
            ren_alloc_new_valid_eff[a] = ren_alloc_new_valid[a];
            ren_new_tag_disp_eff[a]    = ren_new_tag_disp[a];
            ren_new_gen_eff[a]         = ren_new_gen[a];
          end
          for (int unsigned s = 0; s < 3; s++) begin
            is_fp_s_v = (s == 0) ? (dbuf_ctl[a].uses_rs1 && dbuf_ctl[a].fp_src1_fp)
                      : ((s == 1) ? (dbuf_ctl[a].uses_rs2 && dbuf_ctl[a].fp_src2_fp)
                                  : (dbuf_ctl[a].uses_rs3 && dbuf_ctl[a].is_fp));
            if (is_fp_s_v) begin
              sp_v = uv_rs_ptag_w[3*a + s];
              sg_v = (32'(sp_v) < 32'(CORE_UVRF_ENTRIES)) ? uv_tag_gen_q[sp_v] : CORE_IGEN_W'(1);
              if (uv_rs_bypass_w[3*a + s]) begin
                for (int unsigned j = 0; j < CORE_ALLOC_N; j++) begin
                  if ((j < a) && uv_alloc_acc_w[j] && (uv_alloc_new_ptag_w[j] == sp_v)) begin
                    sg_v = uv_tag_gen_next_c[j];
                  end
                end
              end
              ren_rs_is_x0_eff[3*a + s]  = 1'b0;
              ren_rs_bypass_eff[3*a + s] = uv_rs_bypass_w[3*a + s];
              ren_rs_tag_eff[3*a + s]    = CORE_TAG_W'(CORE_UVRF_TAG_BASE) + CORE_TAG_W'(sp_v);
              ren_rs_gen_eff[3*a + s]    = sg_v;
            end else begin
              ren_rs_is_x0_eff[3*a + s]  = ren_rs_is_x0[3*a + s];
              ren_rs_bypass_eff[3*a + s] = ren_rs_bypass[3*a + s];
              ren_rs_tag_eff[3*a + s]    = ren_rs_tag[3*a + s];
              ren_rs_gen_eff[3*a + s]    = ren_rs_gen[3*a + s];
            end
          end
        end
      end

      // 16-entry multi-push UVRF scalar writeback queue draining into u_uvrf.wb0
      localparam int unsigned UV_WBQ_D = 16;
      localparam int unsigned UV_WBQ_W = 4;
      logic [UV_WBQ_W:0]          uv_wbq_cnt_q;
      logic [UV_WBQ_W-1:0]        uv_wbq_head_q, uv_wbq_tail_q;
      logic [CORE_UVRF_TAG_W-1:0] uv_wbq_ptag_q [0:UV_WBQ_D-1];
      logic [CORE_IGEN_W-1:0]     uv_wbq_gen_q  [0:UV_WBQ_D-1];
      logic [63:0]                uv_wbq_data_q [0:UV_WBQ_D-1];
      logic                       uv_wbq_head_live_c, uv_wbq_pop_c;

      assign uv_wbq_nonempty_c  = (uv_wbq_cnt_q != {(UV_WBQ_W+1){1'b0}});
      assign uv_wbq_full_c      = (uv_wbq_cnt_q >= (UV_WBQ_W+1)'(8));
      assign uv_wbq_head_live_c = uv_wbq_nonempty_c &&
                                  (32'(uv_wbq_ptag_q[uv_wbq_head_q]) < 32'(CORE_UVRF_ENTRIES)) &&
                                  !uv_free_mask_w[uv_wbq_ptag_q[uv_wbq_head_q]] &&
                                  (uv_tag_gen_q[uv_wbq_ptag_q[uv_wbq_head_q]] == uv_wbq_gen_q[uv_wbq_head_q]);
      assign uv_wb0_valid_c      = uv_wbq_head_live_c;
      assign uv_wb0_tag_c        = uv_wbq_ptag_q[uv_wbq_head_q];
      assign uv_wb0_old_tag_c    = uv_tag_old_ptag_q[uv_wbq_ptag_q[uv_wbq_head_q]];
      assign uv_wb0_data_c       = {{(UVRF_W-64){1'b0}}, uv_wbq_data_q[uv_wbq_head_q]};
      assign uv_wb0_upper_mode_c = uv_tag_upper_mode_q[uv_wbq_ptag_q[uv_wbq_head_q]];
      assign uv_wb0_width_c      = uv_tag_width_q[uv_wbq_ptag_q[uv_wbq_head_q]];
      assign uv_wb0_hi16_c       = uv_tag_hi16_q[uv_wbq_ptag_q[uv_wbq_head_q]];
      assign uv_wb0_is_fp80_c    = uv_tag_is_fp80_q[uv_wbq_ptag_q[uv_wbq_head_q]];
      assign uv_wb0_is_mmx_c     = uv_tag_is_mmx_q[uv_wbq_ptag_q[uv_wbq_head_q]];
      assign uv_wb0_fire_c       = uv_wb0_valid_c && uv_wb0_ready_w;
      assign uv_wb0_fire_ptag_c  = uv_wb0_tag_c;
      assign uv_wbq_pop_c        = uv_wbq_nonempty_c && (!uv_wbq_head_live_c || uv_wb0_ready_w);
      assign uv_rmw_live_c       = (uv_rmw_tail_q != 2'd0);

      // Expose queued UVRF writebacks in disp_rq_written_eff so consumers allocated after wu_valid never deadlock
      always_comb begin : comb_uv_wbq_ready_map
        logic [UV_WBQ_W-1:0]        qi_v;
        logic [CORE_UVRF_TAG_W-1:0] pt_v;
        qi_v = {UV_WBQ_W{1'b0}};
        pt_v = {CORE_UVRF_TAG_W{1'b0}};
        uv_wbq_ready_mask_c = {CORE_UVRF_ENTRIES{1'b0}};
        for (int unsigned t = 0; t < CORE_UVRF_ENTRIES; t++) begin
          uv_wbq_ready_gen_c[t] = {CORE_IGEN_W{1'b0}};
        end
        for (int unsigned i = 0; i < UV_WBQ_D; i++) begin
          if ((UV_WBQ_W+1)'(i) < uv_wbq_cnt_q) begin
            qi_v = uv_wbq_head_q + UV_WBQ_W'(i);
            pt_v = uv_wbq_ptag_q[qi_v];
            if ((32'(pt_v) < 32'(CORE_UVRF_ENTRIES)) && !uv_free_mask_w[pt_v] &&
                (uv_tag_gen_q[pt_v] == uv_wbq_gen_q[qi_v])) begin
              uv_wbq_ready_mask_c[pt_v] = 1'b1;
              uv_wbq_ready_gen_c[pt_v]  = uv_wbq_gen_q[qi_v];
            end
          end
        end
      end

      always_ff @(posedge clk) begin : ff_uv_wbq
        if (rst) begin
          uv_wbq_cnt_q  <= {(UV_WBQ_W+1){1'b0}};
          uv_wbq_head_q <= {UV_WBQ_W{1'b0}};
          uv_wbq_tail_q <= {UV_WBQ_W{1'b0}};
          uv_rmw_tail_q <= 2'd0;
          uv_rmw_ptag_q <= {CORE_UVRF_TAG_W{1'b0}};
          uv_rmw_gen_q  <= {CORE_IGEN_W{1'b0}};
          for (int unsigned i = 0; i < UV_WBQ_D; i++) begin
            uv_wbq_ptag_q[i] <= {CORE_UVRF_TAG_W{1'b0}};
            uv_wbq_gen_q[i]  <= {CORE_IGEN_W{1'b0}};
            uv_wbq_data_q[i] <= 64'd0;
          end
        end else begin
          logic [UV_WBQ_W-1:0] wr_ptr_v;
          logic [UV_WBQ_W:0]   push_n_v;
          wr_ptr_v = uv_wbq_tail_q;
          push_n_v = {(UV_WBQ_W+1){1'b0}};
          if (wu_valid && (32'(wu_tag) >= 32'(CORE_UVRF_TAG_BASE))) begin
            uv_wbq_ptag_q[wr_ptr_v] <= CORE_UVRF_TAG_W'(wu_tag - CORE_TAG_W'(CORE_UVRF_TAG_BASE));
            uv_wbq_gen_q[wr_ptr_v]  <= wu_gen;
            uv_wbq_data_q[wr_ptr_v] <= wu_val;
            wr_ptr_v = wr_ptr_v + UV_WBQ_W'(1);
            push_n_v = push_n_v + (UV_WBQ_W+1)'(1);
          end
          if (wu1_valid && (32'(wu1_tag) >= 32'(CORE_UVRF_TAG_BASE))) begin
            uv_wbq_ptag_q[wr_ptr_v] <= CORE_UVRF_TAG_W'(wu1_tag - CORE_TAG_W'(CORE_UVRF_TAG_BASE));
            uv_wbq_gen_q[wr_ptr_v]  <= wu1_gen;
            uv_wbq_data_q[wr_ptr_v] <= wu1_val;
            wr_ptr_v = wr_ptr_v + UV_WBQ_W'(1);
            push_n_v = push_n_v + (UV_WBQ_W+1)'(1);
          end
          for (int unsigned k = 0; k < CORE_EWB_N; k++) begin
            if ((k < CORE_EXTRA_WB) && wux_valid[k] &&
                (32'(wux_tag[k*CORE_TAG_W +: CORE_TAG_W]) >= 32'(CORE_UVRF_TAG_BASE))) begin
              uv_wbq_ptag_q[wr_ptr_v] <= CORE_UVRF_TAG_W'(wux_tag[k*CORE_TAG_W +: CORE_TAG_W] - CORE_TAG_W'(CORE_UVRF_TAG_BASE));
              uv_wbq_gen_q[wr_ptr_v]  <= wux_gen[k*CORE_IGEN_W +: CORE_IGEN_W];
              uv_wbq_data_q[wr_ptr_v] <= wux_val[k*CORE_XLEN   +: CORE_XLEN];
              wr_ptr_v = wr_ptr_v + UV_WBQ_W'(1);
              push_n_v = push_n_v + (UV_WBQ_W+1)'(1);
            end
          end
          uv_wbq_tail_q <= wr_ptr_v;
          if (uv_wbq_pop_c) uv_wbq_head_q <= uv_wbq_head_q + UV_WBQ_W'(1);
          uv_wbq_cnt_q  <= uv_wbq_cnt_q + push_n_v - (uv_wbq_pop_c ? (UV_WBQ_W+1)'(1) : {(UV_WBQ_W+1){1'b0}});

          if (uv_wb0_fire_c && (uv_wb0_upper_mode_c == 2'b10) && (uv_wb0_width_c != 2'b11)) begin
            uv_rmw_tail_q <= 2'd2;
            uv_rmw_ptag_q <= uv_wb0_tag_c;
            uv_rmw_gen_q  <= uv_wbq_gen_q[uv_wbq_head_q];
          end else if (uv_rmw_tail_q != 2'd0) begin
            uv_rmw_tail_q <= uv_rmw_tail_q - 2'd1;
          end
        end
      end

      // 4-entry e0..e7 -> f0..f7 committed save-mirror FIFO draining into u_uvrf.mirror_wr
      logic [2:0]  uv_mir_cnt_q;
      logic [1:0]  uv_mir_head_q, uv_mir_tail_q;
      logic [2:0]  uv_mir_idx_q  [0:3];
      logic [63:0] uv_mir_data_q [0:3];
      logic        uv_mir_push_c, uv_mir_pop_c;

      assign uv_mir_wr_nonempty_c = (uv_mir_cnt_q != 3'd0);
      assign uv_mir_wr_full_c     = (uv_mir_cnt_q >= 3'd4);
      assign uv_mir_drain_stall_c = !cvm_overlay_fp_vec_c && uv_mir_wr_nonempty_c;
      assign uv_mir_wr_valid_c    = uv_mir_wr_nonempty_c;
      assign uv_mir_wr_idx_c      = uv_mir_idx_q[uv_mir_head_q];
      assign uv_mir_wr_data_c     = uv_mir_data_q[uv_mir_head_q];
      assign uv_mir_push_c        = cvm_overlay_fp_vec_c && rob_retire_ack[0] && ren_cmt_ext_p_v[0] && !uv_mir_wr_full_c;
      assign uv_mir_pop_c         = uv_mir_wr_valid_c && uv_mir_wr_ready_w;

      always_ff @(posedge clk) begin : ff_uv_mir_wr_q
        if (rst) begin
          uv_mir_cnt_q  <= 3'd0;
          uv_mir_head_q <= 2'd0;
          uv_mir_tail_q <= 2'd0;
          for (int unsigned i = 0; i < 4; i++) begin
            uv_mir_idx_q[i]  <= 3'd0;
            uv_mir_data_q[i] <= 64'd0;
          end
        end else begin
          if (uv_mir_push_c) begin
            uv_mir_idx_q[uv_mir_tail_q]  <= ren_cmt_ext_p_idx[0];
            uv_mir_data_q[uv_mir_tail_q] <= mir_save_val_c;
            uv_mir_tail_q                <= uv_mir_tail_q + 2'd1;
          end
          if (uv_mir_pop_c) begin
            uv_mir_head_q <= uv_mir_head_q + 2'd1;
          end
          uv_mir_cnt_q <= uv_mir_cnt_q + {2'd0, uv_mir_push_c} - {2'd0, uv_mir_pop_c};
        end
      end

      // 8-beat f0..f7 -> e0..e7 restore-mirror FSM on cvm_overlay_fp_vec_c 0 -> 1 rising edge
      logic        ovl_prev_q;
      logic [1:0]  mir_rest_st_q;
      logic [2:0]  mir_rest_idx_q;
      logic [63:0] mir_rest_data_q;
      logic        mir_rest_start_c;
      logic [CORE_TAG_W-1:0]  mir_rest_tag_c;
      logic [CORE_IGEN_W-1:0] mir_rest_gen_c;
      logic [CORE_BANK_W-1:0] mir_rest_bank_c;
      logic        mir_rest_wr_fire_c;

      assign mir_rest_start_c = cvm_overlay_fp_vec_c && !ovl_prev_q && !fp_state_off_c && !chimera_ret_ovl_skip_q;
      assign mir_rest_active_c = (mir_rest_st_q != 2'd0) || mir_rest_start_c;
      assign mir_rest_tag_c   = ren_dbg_cmt_map_ext[mir_rest_idx_q * CORE_MAP_W +: CORE_TAG_W];
      assign mir_rest_gen_c   = ren_dbg_cmt_map_ext[mir_rest_idx_q * CORE_MAP_W + CORE_TAG_W +: CORE_IGEN_W];
      assign mir_rest_bank_c  = (CORE_BANKS <= 1) ? {CORE_BANK_W{1'b0}} : mir_rest_tag_c[CORE_BANK_W-1:0];

      assign uv_mir_rd_valid_c     = (mir_rest_st_q == 2'd1) && cvm_overlay_fp_vec_c &&
                                     !uv_wbq_nonempty_c && !uv_rmw_live_c;
      assign uv_mir_rd_idx_c       = mir_rest_idx_q;
      assign mir_rest_wr_fire_c    = (mir_rest_st_q == 2'd3) && cvm_overlay_fp_vec_c &&
                                     !prf_wr_en[mir_rest_bank_c] &&
                                     (mir_rest_tag_c != {CORE_TAG_W{1'b0}}) &&
                                     (32'(mir_rest_tag_c) < 32'(CORE_PRF_N));
      assign mir_rest_prf_wr_en_c   = mir_rest_wr_fire_c;
      assign mir_rest_prf_wr_tag_c  = mir_rest_tag_c;
      assign mir_rest_prf_wr_gen_c  = mir_rest_gen_c;
      assign mir_rest_prf_wr_data_c = mir_rest_data_q;

      always_ff @(posedge clk) begin : ff_mir_restore_fsm
        if (rst) begin
          ovl_prev_q           <= 1'b0;
          mir_rest_st_q        <= 2'd0;
          mir_rest_idx_q       <= 3'd0;
          mir_rest_data_q      <= 64'd0;
          mir_rest_tag_valid_q <= {CORE_PRF_N{1'b0}};
          for (int unsigned t = 0; t < CORE_PRF_N; t++) begin
            mir_rest_tag_gen_q[t] <= {CORE_IGEN_W{1'b0}};
          end
        end else begin
          ovl_prev_q <= cvm_overlay_fp_vec_c;
          // Clear restore override whenever an integer PRF tag is newly reallocated
          for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
            if (desc_wr_valid[a]) begin
              if (ren_alloc_new_valid[a] && !ren_alloc_is_x0[a] &&
                  (32'(ren_new_tag_disp[a]) < 32'(CORE_PRF_N))) begin
                mir_rest_tag_valid_q[ren_new_tag_disp[a]] <= 1'b0;
              end
              if (CORE_DUAL_DST && (ren_dst2_tag[a] != {CORE_TAG_W{1'b0}}) &&
                  (32'(ren_dst2_tag[a]) < 32'(CORE_PRF_N))) begin
                mir_rest_tag_valid_q[ren_dst2_tag[a]] <= 1'b0;
              end
            end
          end
          if (!cvm_overlay_fp_vec_c) begin
            mir_rest_st_q <= 2'd0;
          end else begin
            case (mir_rest_st_q)
              2'd0: begin
                if (mir_rest_start_c) begin
                  mir_rest_st_q  <= 2'd1;
                  mir_rest_idx_q <= 3'd0;
                end
              end
              2'd1: begin
                if (uv_mir_rd_ready_w) begin
                  mir_rest_st_q <= 2'd2;
                end
              end
              2'd2: begin
                if (uv_mir_rd_rsp_valid_w) begin
                  mir_rest_data_q <= uv_mir_rd_rsp_data_w;
                  mir_rest_st_q   <= 2'd3;
                end
              end
              2'd3: begin
                if (mir_rest_wr_fire_c || (mir_rest_tag_c == {CORE_TAG_W{1'b0}}) ||
                    (32'(mir_rest_tag_c) >= 32'(CORE_PRF_N))) begin
                  if (mir_rest_wr_fire_c) begin
                    mir_rest_tag_valid_q[mir_rest_tag_c] <= 1'b1;
                    mir_rest_tag_gen_q[mir_rest_tag_c]   <= mir_rest_gen_c;
                  end
                  if (mir_rest_idx_q == 3'd7) begin
                    mir_rest_st_q <= 2'd0;
                  end else begin
                    mir_rest_idx_q <= mir_rest_idx_q + 3'd1;
                    mir_rest_st_q  <= 2'd1;
                  end
                end
              end
              default: mir_rest_st_q <= 2'd0;
            endcase
          end
        end
      end

      // Effective gen_valid & rq_written overrides covering UVRF tags + restored e0..e7 tags
      assign ren_gen_valid_eff = ren_gen_valid | mir_rest_tag_valid_q;

      always_comb begin : comb_uv_rq_written
        logic [CORE_TAG_W-1:0]      tq_v;
        logic [CORE_IGEN_W-1:0]     gq_v;
        logic [CORE_UVRF_TAG_W-1:0] pt_v;
        tq_v = {CORE_TAG_W{1'b0}};
        gq_v = {CORE_IGEN_W{1'b0}};
        pt_v = {CORE_UVRF_TAG_W{1'b0}};
        disp_rq_written_eff  = 3'd0;
        disp_rqx_written_eff = {CORE_DSP_ERQ_N{1'b0}};
        for (int unsigned i = 0; i < 3; i++) begin
          tq_v = disp_rq_tag[i];
          gq_v = disp_rq_gen[i];
          if (32'(tq_v) >= 32'(CORE_UVRF_TAG_BASE)) begin
            pt_v = CORE_UVRF_TAG_W'(tq_v - CORE_TAG_W'(CORE_UVRF_TAG_BASE));
            disp_rq_written_eff[i] = (32'(pt_v) < 32'(CORE_UVRF_ENTRIES)) &&
                                     (uv_tag_gen_q[pt_v] == gq_v) &&
                                     (uv_prf_ready_mask_w[pt_v] ||
                                      (uv_wbq_ready_mask_c[pt_v] && (uv_wbq_ready_gen_c[pt_v] == gq_v)) ||
                                      (uv_rmw_live_c && (uv_rmw_ptag_q == pt_v) && (uv_rmw_gen_q == gq_v)));
          end else begin
            disp_rq_written_eff[i] = disp_rq_written[i] ||
                                     (mir_rest_tag_valid_q[tq_v] && (mir_rest_tag_gen_q[tq_v] == gq_v));
          end
        end
        for (int unsigned i = 0; i < CORE_DSP_ERQ_N; i++) begin
          tq_v = disp_rqx_tag[i*CORE_TAG_W  +: CORE_TAG_W];
          gq_v = disp_rqx_gen[i*CORE_IGEN_W +: CORE_IGEN_W];
          if (32'(tq_v) >= 32'(CORE_UVRF_TAG_BASE)) begin
            pt_v = CORE_UVRF_TAG_W'(tq_v - CORE_TAG_W'(CORE_UVRF_TAG_BASE));
            disp_rqx_written_eff[i] = (32'(pt_v) < 32'(CORE_UVRF_ENTRIES)) &&
                                      (uv_tag_gen_q[pt_v] == gq_v) &&
                                      (uv_prf_ready_mask_w[pt_v] ||
                                       (uv_wbq_ready_mask_c[pt_v] && (uv_wbq_ready_gen_c[pt_v] == gq_v)) ||
                                       (uv_rmw_live_c && (uv_rmw_ptag_q == pt_v) && (uv_rmw_gen_q == gq_v)));
          end else begin
            disp_rqx_written_eff[i] = disp_rqx_written[i] ||
                                      (mir_rest_tag_valid_q[tq_v] && (mir_rest_tag_gen_q[tq_v] == gq_v));
          end
        end
      end

      // 8-entry fully-associative 0-cycle UVRF Read Cache serving u_disp prf_rd & prf_rd2
      localparam int unsigned UV_RC_N = 8;
      logic [UV_RC_N-1:0]         uv_rc_v_q;
      logic [CORE_UVRF_TAG_W-1:0] uv_rc_ptag_q [0:UV_RC_N-1];
      logic [63:0]                uv_rc_data_q [0:UV_RC_N-1];
      logic [2:0]                 uv_rc_rr_q;
      logic                       uv_rc_inval_all_c;

      assign uv_rc_inval_all_c = rob_flush_pulse || br_rec_fire_c ||
                                 uv_wb1_valid_c ||
                                 uv_mir_wr_valid_c ||
                                 uv_rmw_live_c ||
                                 (uv_v31_part_en_c != uv_v31_part_prev_q) ||
                                 (cvm_overlay_fp_vec_c != uv_ovl_prev_rc_q) ||
                                 (uv_v31_part_en_c && (|uv_cmt_valid_c));

      always_comb begin : comb_uv_read_cache
        logic                       miss_found_v;
        logic [CORE_UVRF_TAG_W-1:0] miss_ptag_v;
        logic [CORE_TAG_W-1:0]      t0_v, t1_v;
        logic [CORE_UVRF_TAG_W-1:0] pt_v;
        logic                       hit_v;
        logic [63:0]                hdata_v;
        miss_found_v = 1'b0;
        miss_ptag_v  = {CORE_UVRF_TAG_W{1'b0}};
        t0_v         = {CORE_TAG_W{1'b0}};
        t1_v         = {CORE_TAG_W{1'b0}};
        pt_v         = {CORE_UVRF_TAG_W{1'b0}};
        hit_v        = 1'b0;
        hdata_v      = 64'd0;
        disp_prf_rsp_valid_eff  = disp_prf_rsp_valid;
        disp_prf_rsp_bad_eff    = prf_rsp_bad;
        disp_prf_rsp_never_eff  = prf_rsp_never;
        disp_prf_rsp_data_eff   = prf_rsp_data;
        disp_prf_rsp2_valid_eff = prf_rsp2_valid;
        disp_prf_rsp2_bad_eff   = prf_rsp2_bad;
        disp_prf_rsp2_never_eff = prf_rsp2_never;
        disp_prf_rsp2_data_eff  = prf_rsp2_data;

        for (int unsigned b = 0; b < CORE_BANKS; b++) begin
          t0_v = prf_rd_tag[b*CORE_TAG_W  +: CORE_TAG_W];
          t1_v = prf_rd2_tag[b*CORE_TAG_W +: CORE_TAG_W];
          if (prf_rd_valid[b] && (32'(t0_v) >= 32'(CORE_UVRF_TAG_BASE))) begin
            pt_v    = CORE_UVRF_TAG_W'(t0_v - CORE_TAG_W'(CORE_UVRF_TAG_BASE));
            hit_v   = 1'b0;
            hdata_v = 64'd0;
            if ((32'(pt_v) < 32'(CORE_UVRF_ENTRIES)) && uv_prf_ready_mask_w[pt_v]) begin
              if (uv_rd0_rsp_valid_w && (uv_rd0_ptag_q == pt_v) && !uv_rc_inval_all_c) begin
                hit_v   = 1'b1;
                hdata_v = uv_rd0_rsp_data_w[63:0];
              end
              for (int unsigned i = 0; i < UV_RC_N; i++) begin
                if (!hit_v && !uv_rc_inval_all_c && uv_rc_v_q[i] && (uv_rc_ptag_q[i] == pt_v)) begin
                  hit_v   = 1'b1;
                  hdata_v = uv_rc_data_q[i];
                end
              end
              if (!hit_v && !miss_found_v) begin
                miss_found_v = 1'b1;
                miss_ptag_v  = pt_v;
              end
            end
            disp_prf_rsp_valid_eff[b]                 = hit_v;
            disp_prf_rsp_bad_eff[b]                   = 1'b0;
            disp_prf_rsp_never_eff[b]                 = 1'b0;
            disp_prf_rsp_data_eff[b*CORE_XLEN +: 64]  = hdata_v;
          end

          if (CORE_DUAL_PRF_RD && prf_rd2_valid[b] && (32'(t1_v) >= 32'(CORE_UVRF_TAG_BASE))) begin
            pt_v    = CORE_UVRF_TAG_W'(t1_v - CORE_TAG_W'(CORE_UVRF_TAG_BASE));
            hit_v   = 1'b0;
            hdata_v = 64'd0;
            if ((32'(pt_v) < 32'(CORE_UVRF_ENTRIES)) && uv_prf_ready_mask_w[pt_v]) begin
              if (uv_rd0_rsp_valid_w && (uv_rd0_ptag_q == pt_v) && !uv_rc_inval_all_c) begin
                hit_v   = 1'b1;
                hdata_v = uv_rd0_rsp_data_w[63:0];
              end
              for (int unsigned i = 0; i < UV_RC_N; i++) begin
                if (!hit_v && !uv_rc_inval_all_c && uv_rc_v_q[i] && (uv_rc_ptag_q[i] == pt_v)) begin
                  hit_v   = 1'b1;
                  hdata_v = uv_rc_data_q[i];
                end
              end
              if (!hit_v && !miss_found_v) begin
                miss_found_v = 1'b1;
                miss_ptag_v  = pt_v;
              end
            end
            disp_prf_rsp2_valid_eff[b]                = hit_v;
            disp_prf_rsp2_bad_eff[b]                  = 1'b0;
            disp_prf_rsp2_never_eff[b]                = 1'b0;
            disp_prf_rsp2_data_eff[b*CORE_XLEN +: 64] = hdata_v;
          end
        end

        uv_rd0_valid_c = miss_found_v;
        uv_rd0_tag_c   = miss_ptag_v;
      end

      always_ff @(posedge clk) begin : ff_uv_read_cache
        if (rst) begin
          uv_rc_v_q          <= {UV_RC_N{1'b0}};
          uv_rc_rr_q         <= 3'd0;
          uv_rd0_pend_q      <= 1'b0;
          uv_rd0_ptag_q      <= {CORE_UVRF_TAG_W{1'b0}};
          uv_v31_part_prev_q <= 1'b0;
          uv_ovl_prev_rc_q   <= 1'b0;
          for (int unsigned i = 0; i < UV_RC_N; i++) begin
            uv_rc_ptag_q[i] <= {CORE_UVRF_TAG_W{1'b0}};
            uv_rc_data_q[i] <= 64'd0;
          end
        end else begin
          uv_v31_part_prev_q <= uv_v31_part_en_c;
          uv_ovl_prev_rc_q   <= cvm_overlay_fp_vec_c;
          uv_rd0_pend_q      <= uv_rd0_valid_c && uv_rd0_ready_w;
          if (uv_rd0_valid_c && uv_rd0_ready_w) begin
            uv_rd0_ptag_q <= uv_rd0_tag_c;
          end

          if (uv_rc_inval_all_c) begin
            uv_rc_v_q <= {UV_RC_N{1'b0}};
          end else begin
            // Invalidate any cached ptag being reallocated or overwritten by wb0
            for (int unsigned i = 0; i < UV_RC_N; i++) begin
              if (uv_wb0_fire_c && (uv_rc_ptag_q[i] == uv_wb0_fire_ptag_c)) begin
                uv_rc_v_q[i] <= 1'b0;
              end
              for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
                if (uv_alloc_acc_w[a] && (uv_rc_ptag_q[i] == uv_alloc_new_ptag_w[a])) begin
                  uv_rc_v_q[i] <= 1'b0;
                end
              end
            end
            // Fill returning rd0 response unless it is being written/reallocated this exact cycle
            if (uv_rd0_rsp_valid_w && uv_rd0_pend_q) begin
              logic kill_fill_v, dup_hit_v;
              logic [2:0] dst_slot_v;
              kill_fill_v = uv_wb0_fire_c && (uv_rd0_ptag_q == uv_wb0_fire_ptag_c);
              for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
                if (uv_alloc_acc_w[a] && (uv_rd0_ptag_q == uv_alloc_new_ptag_w[a])) kill_fill_v = 1'b1;
              end
              if (!kill_fill_v) begin
                dup_hit_v  = 1'b0;
                dst_slot_v = uv_rc_rr_q;
                for (int unsigned i = 0; i < UV_RC_N; i++) begin
                  if (!dup_hit_v && uv_rc_v_q[i] && (uv_rc_ptag_q[i] == uv_rd0_ptag_q)) begin
                    dup_hit_v  = 1'b1;
                    dst_slot_v = 3'(i);
                  end
                end
                uv_rc_v_q[dst_slot_v]    <= 1'b1;
                uv_rc_ptag_q[dst_slot_v] <= uv_rd0_ptag_q;
                uv_rc_data_q[dst_slot_v] <= uv_rd0_rsp_data_w[63:0];
                if (!dup_hit_v) uv_rc_rr_q <= uv_rc_rr_q + 3'd1;
              end
            end
          end
        end
      end
    end else begin : g_no_uvrf
      assign uv_free_mask_w        = {CORE_UVRF_ENTRIES{1'b0}};
      assign uv_free_count_w       = {CORE_UVRF_FCNT_W{1'b0}};
      assign uv_prf_ready_mask_w   = {CORE_UVRF_ENTRIES{1'b0}};
      assign uv_ckpt_valid_w       = {CORE_BR_CKPT_N{1'b0}};
      assign uv_spec_rat_w         = '0;
      assign uv_cmt_rat_w          = '0;
      assign uv_alloc_acc_w        = '0;
      assign uv_alloc_new_ptag_w   = '0;
      assign uv_alloc_old_ptag_w   = '0;
      assign uv_rs_ptag_w          = '0;
      assign uv_rs_bypass_w        = '0;
      assign uv_fs_dirty_w         = 1'b0;
      assign uv_vs_dirty_w         = 1'b0;
      assign uv_v31_part_en_c      = 1'b0;
      assign uv_v31_part_prev_q    = 1'b0;
      assign uv_ovl_prev_rc_q      = 1'b0;
      assign uv_v31_wbq_hold_c     = 1'b0;
      assign uv_alloc_fp80_bank_c  = '0;
      assign uv_is_fp80_bank_a_c   = '0;
      assign uv_is_vs_bank_a_c     = '0;
      assign uv_rs_fp80_bank_c     = '0;
      assign uv_cmt_fp80_bank_c    = '0;
      assign rob_uv_is_fp80_bank_q = '0;
      assign rob_uv_any_fp80_bank_q= '0;
      assign rob_uv_any_vs_bank_q  = '0;
      assign rob_uv_is_f89_q       = '0;
      assign uv_f89_stall_c        = 1'b0;
      assign uv_rd0_hi16_w         = 16'd0;
      assign uv_rd0_hi_state_w     = 2'd0;
      assign uv_wb0_hi16_c         = 16'd0;
      assign uv_wb0_is_fp80_c      = 1'b0;
      assign uv_wb0_is_mmx_c       = 1'b0;
      assign uv_st_hi16_arch_w     = '0;
      assign uv_tag_is_fp80_q      = '0;
      assign uv_tag_is_mmx_q       = '0;
      assign uv_rd0_pend_q         = 1'b0;
      assign uv_rd0_ptag_q         = '0;
      for (genvar r = 0; r < CORE_ROB_N; r++) begin : g_no_uv_rob_fp80
        assign rob_fp80_meta_q[r]    = 8'd0;
        assign rob_fp_src1_ptag_q[r] = '0;
        assign rob_fp_src2_ptag_q[r] = '0;
        assign rob_fp_src3_ptag_q[r] = '0;
      end
      for (genvar t = 0; t < CORE_UVRF_ENTRIES; t++) begin : g_no_uv_hi16
        assign uv_tag_hi16_q[t] = 16'd0;
      end
      assign uv_rd0_valid_c        = 1'b0;
      assign uv_rd0_tag_c          = '0;
      assign uv_rd0_ready_w        = 1'b0;
      assign uv_rd0_rsp_valid_w    = 1'b0;
      assign uv_rd0_rsp_data_w     = '0;
      assign uv_rd1_ready_w        = 1'b0;
      assign uv_rd1_rsp_valid_w    = 1'b0;
      assign uv_rd1_rsp_data_w     = '0;
      assign uv_wb0_valid_c        = 1'b0;
      assign uv_wb0_tag_c          = '0;
      assign uv_wb0_old_tag_c      = '0;
      assign uv_wb0_data_c         = '0;
      assign uv_wb0_upper_mode_c   = 2'b00;
      assign uv_wb0_width_c        = 2'b01;
      assign uv_wb0_ready_w        = 1'b0;
      assign uv_wb1_ready_w        = 1'b0;
      assign uv_mir_rd_valid_c     = 1'b0;
      assign uv_mir_rd_idx_c       = 3'd0;
      assign uv_mir_rd_ready_w     = 1'b0;
      assign uv_mir_rd_rsp_valid_w = 1'b0;
      assign uv_mir_rd_rsp_data_w  = 64'd0;
      assign uv_mir_wr_valid_c     = 1'b0;
      assign uv_mir_wr_idx_c       = 3'd0;
      assign uv_mir_wr_data_c      = 64'd0;
      assign uv_mir_wr_ready_w     = 1'b0;
      assign uv_wbq_nonempty_c     = 1'b0;
      assign uv_wbq_full_c         = 1'b0;
      assign uv_rmw_tail_q         = 2'd0;
      assign uv_keep32_stall_c     = 1'b0;
      assign uv_mir_wr_nonempty_c  = 1'b0;
      assign uv_mir_wr_full_c      = 1'b0;
      assign uv_mir_drain_stall_c  = 1'b0;
      assign uv_tag_live_data_q    = {CORE_UVRF_ENTRIES{1'b1}};
      assign mir_rest_active_c     = 1'b0;
      assign mir_rest_tag_valid_q  = {CORE_PRF_N{1'b0}};
      assign mir_rest_prf_wr_en_c  = 1'b0;
      assign mir_rest_prf_wr_tag_c = {CORE_TAG_W{1'b0}};
      assign mir_rest_prf_wr_gen_c = {CORE_IGEN_W{1'b0}};
      assign mir_rest_prf_wr_data_c= {CORE_XLEN{1'b0}};
      assign uv_wb0_fire_c         = 1'b0;
      assign uv_wb0_fire_ptag_c    = '0;
      assign uv_wbq_ready_mask_c   = '0;
      assign uv_rmw_live_c         = 1'b0;
      assign uv_rmw_ptag_q         = '0;
      assign uv_rmw_gen_q          = '0;
      assign uv_tag_keep32_q       = '0;
      assign uv_tag_zero32_q       = '0;
      for (genvar t = 0; t < CORE_UVRF_ENTRIES; t++) begin : g_no_uv_t
        assign uv_tag_gen_q[t]        = '0;
        assign uv_tag_old_ptag_q[t]   = '0;
        assign uv_tag_upper_mode_q[t] = 2'b00;
        assign uv_tag_width_q[t]      = 2'b01;
        assign uv_wbq_ready_gen_c[t]  = '0;
      end
      for (genvar t = 0; t < CORE_PRF_N; t++) begin : g_no_mir_t
        assign mir_rest_tag_gen_q[t] = '0;
      end
      for (genvar a = 0; a < CORE_ALLOC_N; a++) begin : g_no_uv_a
        assign ren_alloc_is_x0_eff[a]     = ren_alloc_is_x0[a];
        assign ren_alloc_new_valid_eff[a] = ren_alloc_new_valid[a];
        assign ren_new_tag_disp_eff[a]    = ren_new_tag_disp[a];
        assign ren_new_gen_eff[a]         = ren_new_gen[a];
        for (genvar s = 0; s < 3; s++) begin : g_no_uv_s
          assign ren_rs_is_x0_eff[3*a + s]  = ren_rs_is_x0[3*a + s];
          assign ren_rs_bypass_eff[3*a + s] = ren_rs_bypass[3*a + s];
          assign ren_rs_tag_eff[3*a + s]    = ren_rs_tag[3*a + s];
          assign ren_rs_gen_eff[3*a + s]    = ren_rs_gen[3*a + s];
        end
      end
      assign ren_gen_valid_eff       = ren_gen_valid;
      assign disp_rq_written_eff     = disp_rq_written;
      assign disp_rqx_written_eff    = disp_rqx_written;
      assign disp_prf_rsp_valid_eff  = disp_prf_rsp_valid;
      assign disp_prf_rsp_bad_eff    = prf_rsp_bad;
      assign disp_prf_rsp_never_eff  = prf_rsp_never;
      assign disp_prf_rsp_data_eff   = prf_rsp_data;
      assign disp_prf_rsp2_valid_eff = prf_rsp2_valid;
      assign disp_prf_rsp2_bad_eff   = prf_rsp2_bad;
      assign disp_prf_rsp2_never_eff = prf_rsp2_never;
      assign disp_prf_rsp2_data_eff  = prf_rsp2_data;
    end
  endgenerate


  generate
    if (CORE_DUAL_FLAGS_EN) begin : g_dual_flags_rename
      // W4 v3.1 Phase 4B: Certified Dual Independent Physical Flag Renaming
      // (`CF(1b)` + `SPAZO(5b)`) with 0-bubble direct IQ wakeup/bypass (eliminates
      // legacy `aux6_wb_valid_q` 1-cycle stall & partial-flag false dependencies!).
      localparam int unsigned CORE_DF_ENTRIES    = CORE_OMNI_EXEC_EN ? 64 : 16;
      localparam int unsigned CORE_DF_TAG_W      = $clog2(CORE_DF_ENTRIES);
      localparam int unsigned CORE_DF_WB_N       = CORE_CLUSTERS * CORE_ALU_PER_CLU;
      localparam int unsigned CORE_DF_RD_N       = 2 * CORE_CLUSTERS;
      localparam int unsigned CORE_DF_ALLOC_ID_W = (CORE_ALLOC_N <= 1) ? 1 : $clog2(CORE_ALLOC_N);
      localparam int unsigned CORE_DF_FCNT_W     = $clog2(CORE_DF_ENTRIES + 1);

      logic [CORE_ROB_N-1:0]                       rob_df_wr_cf_q;
      logic [CORE_ROB_N-1:0]                       rob_df_wr_spazo_q;
      logic [CORE_DF_TAG_W-1:0]                    rob_df_cf_tag_q       [0:CORE_ROB_N-1];
      logic [CORE_DF_TAG_W-1:0]                    rob_df_spazo_tag_q    [0:CORE_ROB_N-1];
      logic [CORE_ROB_N-1:0]                       rob_df_rd_cf_q;
      logic [CORE_ROB_N-1:0]                       rob_df_rd_spazo_q;
      logic [CORE_DF_TAG_W-1:0]                    rob_df_rd_cf_tag_q    [0:CORE_ROB_N-1];
      logic [CORE_DF_TAG_W-1:0]                    rob_df_rd_spazo_tag_q [0:CORE_ROB_N-1];

      logic [CORE_ALLOC_N-1:0]                     df_alloc_valid_c;
      logic [CORE_ALLOC_N-1:0]                     df_alloc_wr_cf_c;
      logic [CORE_ALLOC_N-1:0]                     df_alloc_wr_spazo_c;
      logic [CORE_ALLOC_N-1:0]                     df_alloc_rd_cf_c;
      logic [CORE_ALLOC_N-1:0]                     df_alloc_rd_spazo_c;
      logic [CORE_ALLOC_N-1:0]                     df_alloc_cf_wr_v_w;
      logic [CORE_ALLOC_N*CORE_DF_TAG_W-1:0]       df_alloc_cf_wr_tag_w;
      logic [CORE_ALLOC_N*CORE_DF_TAG_W-1:0]       df_alloc_cf_rd_tag_w;
      logic [CORE_ALLOC_N-1:0]                     df_alloc_cf_rd_rdy_w;
      logic [CORE_ALLOC_N-1:0]                     df_alloc_cf_rd_val_w;
      logic [CORE_ALLOC_N-1:0]                     df_alloc_spazo_wr_v_w;
      logic [CORE_ALLOC_N*CORE_DF_TAG_W-1:0]       df_alloc_spazo_wr_tag_w;
      logic [CORE_ALLOC_N*CORE_DF_TAG_W-1:0]       df_alloc_spazo_rd_tag_w;
      logic [CORE_ALLOC_N-1:0]                     df_alloc_spazo_rd_rdy_w;
      logic [CORE_ALLOC_N*5-1:0]                   df_alloc_spazo_rd_val_w;

      logic [CORE_DF_WB_N-1:0]                     df_u_wb_cf_v_c;
      logic [CORE_DF_WB_N*CORE_DF_TAG_W-1:0]       df_u_wb_cf_tag_c;
      logic [CORE_DF_WB_N-1:0]                     df_u_wb_cf_val_c;
      logic [CORE_DF_WB_N-1:0]                     df_u_wb_spazo_v_c;
      logic [CORE_DF_WB_N*CORE_DF_TAG_W-1:0]       df_u_wb_spazo_tag_c;
      logic [CORE_DF_WB_N*5-1:0]                   df_u_wb_spazo_val_c;

      logic [CORE_DF_RD_N*CORE_DF_TAG_W-1:0]       df_rd_cf_tag_c;
      logic [CORE_DF_RD_N-1:0]                     df_rd_cf_val_w;
      logic [CORE_DF_RD_N-1:0]                     df_rd_cf_rdy_w;
      logic [CORE_DF_RD_N*CORE_DF_TAG_W-1:0]       df_rd_spazo_tag_c;
      logic [CORE_DF_RD_N*5-1:0]                   df_rd_spazo_val_w;
      logic [CORE_DF_RD_N-1:0]                     df_rd_spazo_rdy_w;

      logic                                        df_ckpt_save_c;
      logic [CORE_BR_CKPT_W-1:0]                   df_ckpt_save_id_c;
      logic [CORE_DF_ALLOC_ID_W-1:0]               df_ckpt_save_lane_c;
      logic [CORE_BR_CKPT_N-1:0]                   df_ckpt_save_oh_c;
      logic [CORE_BR_CKPT_N-1:0]                   df_ckpt_valid_w;
      logic [CORE_BR_CKPT_N-1:0]                   df_ckpt_rel_mask_c;

      logic [CORE_RET_N-1:0]                       df_cmt_valid_c;
      logic [CORE_RET_N-1:0]                       df_cmt_wr_cf_c;
      logic [CORE_RET_N*CORE_DF_TAG_W-1:0]         df_cmt_cf_tag_c;
      logic [CORE_RET_N-1:0]                       df_cmt_wr_spazo_c;
      logic [CORE_RET_N*CORE_DF_TAG_W-1:0]         df_cmt_spazo_tag_c;

      logic                                        df_csr_cf_rdata_w;
      logic [4:0]                                  df_csr_spazo_rdata_w;
      logic [CORE_DF_FCNT_W-1:0]                   df_cf_free_cnt_w;
      logic [CORE_DF_FCNT_W-1:0]                   df_spazo_free_cnt_w;
      logic [CORE_DF_FCNT_W-1:0]                   df_cf_need_cnt_c;
      logic [CORE_DF_FCNT_W-1:0]                   df_spazo_need_cnt_c;

      function automatic logic [1:0] df_cc_need_pools(input logic [3:0] cc_v);
        // Returns {need_cf, need_spazo} for generic condition code cc_v[3:0]
        case (cc_v)
          4'd2, 4'd3:                 df_cc_need_pools = 2'b10; // CF-only (B/C, AE/NC)
          4'd9, 4'd10, 4'd11, 4'd12:  df_cc_need_pools = 2'b11; // CF + SPAZO (BE/A/HI/LS)
          default:                    df_cc_need_pools = 2'b01; // SPAZO-only (E/NE/S/NS/O/NO/P/NP/L/GE/LE/G)
        endcase
      endfunction

      // Separate pre-dispatch need-count block (purely from `dbuf_*`, zero
      // dependency on `desc_wr_valid` so `aux6_alloc_stall_c` has no cycle).
      always_comb begin : p_df_need_cnt
        df_cf_need_cnt_c    = {CORE_DF_FCNT_W{1'b0}};
        df_spazo_need_cnt_c = {CORE_DF_FCNT_W{1'b0}};
        for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
          logic       is_nop_n_v, cvm_meta_n_v, alu_elig_n_v, wr_base_n_v;
          logic [1:0] wr_mode_n_v;
          is_nop_n_v = (dbuf_ctl[a].rd == 5'd0) && dbuf_ctl[a].uses_imm &&
                       (dbuf_ctl[a].imm == {CORE_XLEN{1'b0}}) &&
                       (!dbuf_ctl[a].uses_rs1 || (dbuf_ctl[a].rs1 == 5'd0));
          cvm_meta_n_v = (cvm_active_c || chimera_inj_en_i) && (dbuf_bits[a][31:16] == 16'h4348);
          wr_mode_n_v  = cvm_meta_n_v ? dbuf_bits[a][7:6] : 2'b00;
          alu_elig_n_v = dbuf_valid[a] && dbuf_ctl[a].valid && !dbuf_ctl[a].illegal &&
                         dbuf_ctl[a].uses_alu && !dbuf_ctl[a].is_auipc &&
                         !dbuf_ctl[a].is_branch && !dbuf_ctl[a].is_jal && !dbuf_ctl[a].is_jalr &&
                         !dbuf_ctl[a].is_system && !dbuf_ctl[a].is_miscmem &&
                         !dbuf_ctl[a].is_muldiv && !dbuf_ctl[a].is_fp && !dbuf_ctl[a].is_vec &&
                         (dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_NONE) &&
                         !dbuf_is_swap_c[a];
          wr_base_n_v  = alu_elig_n_v &&
                         ((dbuf_ctl[a].alu_op != mosaic_pkg::ALU_PASSB) || (wr_mode_n_v == 2'b10)) &&
                         (!is_nop_n_v || (wr_mode_n_v == 2'b10)) &&
                         (!cvm_meta_n_v || dbuf_bits[a][10]);
          if (wr_base_n_v && (wr_mode_n_v != 2'b01)) df_cf_need_cnt_c    = df_cf_need_cnt_c    + CORE_DF_FCNT_W'(1);
          if (wr_base_n_v && (wr_mode_n_v != 2'b10)) df_spazo_need_cnt_c = df_spazo_need_cnt_c + CORE_DF_FCNT_W'(1);
        end
      end

      always_comb begin : p_df_alloc_ckpt_wb_cmt
        df_alloc_valid_c    = '0;
        df_alloc_wr_cf_c    = '0;
        df_alloc_wr_spazo_c = '0;
        df_alloc_rd_cf_c    = '0;
        df_alloc_rd_spazo_c = '0;
        df_ckpt_save_c      = 1'b0;
        df_ckpt_save_id_c   = {CORE_BR_CKPT_W{1'b0}};
        df_ckpt_save_lane_c = {CORE_DF_ALLOC_ID_W{1'b0}};
        df_ckpt_save_oh_c   = {CORE_BR_CKPT_N{1'b0}};

        for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
          logic       is_nop_v, cvm_meta_v, alu_elig_v, wr_base_v, rd_base_v;
          logic [1:0] wr_mode_v, rd_pools_v;
          logic       wr_cf_v, wr_spazo_v;
          is_nop_v = (dbuf_ctl[a].rd == 5'd0) && dbuf_ctl[a].uses_imm &&
                     (dbuf_ctl[a].imm == {CORE_XLEN{1'b0}}) &&
                     (!dbuf_ctl[a].uses_rs1 || (dbuf_ctl[a].rs1 == 5'd0));
          cvm_meta_v = (cvm_active_c || chimera_inj_en_i) && (dbuf_bits[a][31:16] == 16'h4348);
          wr_mode_v  = cvm_meta_v ? dbuf_bits[a][7:6] : 2'b00;
          alu_elig_v = dbuf_ctl[a].valid && !dbuf_ctl[a].illegal &&
                       dbuf_ctl[a].uses_alu && !dbuf_ctl[a].is_auipc &&
                       !dbuf_ctl[a].is_branch && !dbuf_ctl[a].is_jal && !dbuf_ctl[a].is_jalr &&
                       !dbuf_ctl[a].is_system && !dbuf_ctl[a].is_miscmem &&
                       !dbuf_ctl[a].is_muldiv && !dbuf_ctl[a].is_fp && !dbuf_ctl[a].is_vec &&
                       (dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_NONE) &&
                       !dbuf_is_swap_c[a];
          wr_base_v  = alu_elig_v &&
                       ((dbuf_ctl[a].alu_op != mosaic_pkg::ALU_PASSB) || (wr_mode_v == 2'b10)) &&
                       (!is_nop_v || (wr_mode_v == 2'b10)) &&
                       (!cvm_meta_v || dbuf_bits[a][10]);
          wr_cf_v    = wr_base_v && (wr_mode_v != 2'b01);
          wr_spazo_v = wr_base_v && (wr_mode_v != 2'b10);

          df_alloc_valid_c[a]    = desc_wr_valid[a] && !rob_flush_pulse && !br_rec_fire_c;
          df_alloc_wr_cf_c[a]    = df_alloc_valid_c[a] && csr_scfg_chimera[1] && wr_cf_v;
          df_alloc_wr_spazo_c[a] = df_alloc_valid_c[a] && csr_scfg_chimera[1] && wr_spazo_v;

          rd_base_v  = df_alloc_valid_c[a] && csr_scfg_chimera[1] &&
                       dbuf_ctl[a].valid && !dbuf_ctl[a].illegal &&
                       cvm_meta_v && dbuf_bits[a][11] &&
                       (alu_elig_v || (dbuf_ctl[a].is_branch && !dbuf_bits[a][10]));
          rd_pools_v = 2'b00;
          if (rd_base_v) begin
            if (dbuf_ctl[a].is_branch) begin
              rd_pools_v = df_cc_need_pools({dbuf_ctl[a].alu_op[0], dbuf_ctl[a].branch_funct});
            end else if (dbuf_ctl[a].branch_funct == 3'd7) begin
              rd_pools_v = df_cc_need_pools(dbuf_ctl[a].alu_op[3:0]);
            end else if ((dbuf_ctl[a].alu_op == mosaic_pkg::ALU_ADD)  ||
                         (dbuf_ctl[a].alu_op == mosaic_pkg::ALU_ADDW) ||
                         (dbuf_ctl[a].alu_op == mosaic_pkg::ALU_SUB)  ||
                         (dbuf_ctl[a].alu_op == mosaic_pkg::ALU_SUBW)) begin
              rd_pools_v = 2'b10; // ADC/SBB reads CF only (independent of SPAZO!)
            end else if ((dbuf_ctl[a].alu_op == mosaic_pkg::ALU_CZERO_EQZ) ||
                         (dbuf_ctl[a].alu_op == mosaic_pkg::ALU_CZERO_NEZ)) begin
              rd_pools_v = 2'b01; // SPAZO only
            end else begin
              rd_pools_v = 2'b11; // Full flag read (e.g., ALU_PASSB flag pack read)
            end
          end
          df_alloc_rd_cf_c[a]    = rd_pools_v[1];
          df_alloc_rd_spazo_c[a] = rd_pools_v[0];

          if (!df_ckpt_save_c && br_ckpt_take_c[a]) begin
            df_ckpt_save_c      = 1'b1;
            df_ckpt_save_id_c   = br_ckpt_id_flat_c[a*CORE_BR_CKPT_W +: CORE_BR_CKPT_W];
            df_ckpt_save_lane_c = CORE_DF_ALLOC_ID_W'(a);
            df_ckpt_save_oh_c[df_ckpt_save_id_c] = 1'b1;
          end
        end
        df_ckpt_rel_mask_c = df_ckpt_valid_w & ~br_ckpt_valid_q & ~df_ckpt_save_oh_c;

        // Direct 0-bubble combinational flag writeback broadcast (no aux6_wb_valid_q stall!)
        df_u_wb_cf_v_c      = '0;
        df_u_wb_cf_tag_c    = '0;
        df_u_wb_cf_val_c    = '0;
        df_u_wb_spazo_v_c   = '0;
        df_u_wb_spazo_tag_c = '0;
        df_u_wb_spazo_val_c = '0;
        df_wb_cf_valid_c    = 4'd0;
        df_wb_cf_tag_c      = 24'd0;
        df_wb_cf_val_c      = 4'd0;
        df_wb_spazo_valid_c = 4'd0;
        df_wb_spazo_tag_c   = 24'd0;
        df_wb_spazo_val_c   = 20'd0;
        for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
          for (int unsigned al = 0; al < CORE_ALU_PER_CLU; al++) begin
            int unsigned              wslot_v;
            logic [CORE_IDX_W-1:0]    wb_ridx_v;
            logic                     wb_wcf_v, wb_wsp_v;
            logic [CORE_DF_TAG_W-1:0] wb_cft_v, wb_spt_v;
            logic [5:0]               fl_v;
            logic [4:0]               sp5_v;
            wslot_v   = c * CORE_ALU_PER_CLU + al;
            wb_ridx_v = c_aux6_wb_rob_idx[c][al*CORE_IDX_W +: CORE_IDX_W];
            wb_wcf_v  = rob_df_wr_cf_q[wb_ridx_v];
            wb_cft_v  = rob_df_cf_tag_q[wb_ridx_v];
            wb_wsp_v  = rob_df_wr_spazo_q[wb_ridx_v];
            wb_spt_v  = rob_df_spazo_tag_q[wb_ridx_v];
            fl_v  = c_aux6_wb_flags[c][al*6 +: 6]; // {C, V(OF), Z(ZF), N(SF), P(PF), A(AF)}
            sp5_v = {fl_v[2], fl_v[1], fl_v[0], fl_v[3], fl_v[4]}; // {SF, PF, AF, ZF, OF}
            if (c_aux6_wb_valid[c][al] && !rob_flush_pulse &&
                !(br_rec_fire_c && br_rec_younger_mask_c[wb_ridx_v])) begin
              if (wb_wcf_v) begin
                df_u_wb_cf_v_c[wslot_v]                                  = 1'b1;
                df_u_wb_cf_tag_c[wslot_v*CORE_DF_TAG_W +: CORE_DF_TAG_W] = wb_cft_v;
                df_u_wb_cf_val_c[wslot_v]                                = fl_v[5];
                df_wb_cf_valid_c[wslot_v]                                = 1'b1;
                df_wb_cf_tag_c[wslot_v*6 +: 6]                           = 6'(wb_cft_v);
                df_wb_cf_val_c[wslot_v]                                  = fl_v[5];
              end
              if (wb_wsp_v) begin
                df_u_wb_spazo_v_c[wslot_v]                                  = 1'b1;
                df_u_wb_spazo_tag_c[wslot_v*CORE_DF_TAG_W +: CORE_DF_TAG_W] = wb_spt_v;
                df_u_wb_spazo_val_c[wslot_v*5 +: 5]                         = sp5_v;
                df_wb_spazo_valid_c[wslot_v]                                = 1'b1;
                df_wb_spazo_tag_c[wslot_v*6 +: 6]                           = 6'(wb_spt_v);
                df_wb_spazo_val_c[wslot_v*5 +: 5]                           = sp5_v;
              end
            end
          end
        end

        df_cmt_valid_c     = '0;
        df_cmt_wr_cf_c     = '0;
        df_cmt_cf_tag_c    = '0;
        df_cmt_wr_spazo_c  = '0;
        df_cmt_spazo_tag_c = '0;
        for (int unsigned l = 0; l < CORE_RET_N; l++) begin
          df_cmt_valid_c[l]    = rob_retire_ack[l] && !trap_decision && !rob_flush_pulse;
          df_cmt_wr_cf_c[l]    = df_cmt_valid_c[l] && rob_df_wr_cf_q[rob_head_index[l]];
          df_cmt_cf_tag_c[l*CORE_DF_TAG_W +: CORE_DF_TAG_W] = rob_df_cf_tag_q[rob_head_index[l]];
          df_cmt_wr_spazo_c[l] = df_cmt_valid_c[l] && rob_df_wr_spazo_q[rob_head_index[l]];
          df_cmt_spazo_tag_c[l*CORE_DF_TAG_W +: CORE_DF_TAG_W] = rob_df_spazo_tag_q[rob_head_index[l]];
        end
      end

      always_ff @(posedge clk) begin : rob_df_tbl_ff
        if (rst || rob_flush_pulse) begin
          rob_df_wr_cf_q    <= {CORE_ROB_N{1'b0}};
          rob_df_wr_spazo_q <= {CORE_ROB_N{1'b0}};
          rob_df_rd_cf_q    <= {CORE_ROB_N{1'b0}};
          rob_df_rd_spazo_q <= {CORE_ROB_N{1'b0}};
          if (rst) begin
            for (int unsigned ri = 0; ri < CORE_ROB_N; ri++) begin
              rob_df_cf_tag_q[ri]       <= {CORE_DF_TAG_W{1'b0}};
              rob_df_spazo_tag_q[ri]    <= {CORE_DF_TAG_W{1'b0}};
              rob_df_rd_cf_tag_q[ri]    <= {CORE_DF_TAG_W{1'b0}};
              rob_df_rd_spazo_tag_q[ri] <= {CORE_DF_TAG_W{1'b0}};
            end
          end
        end else begin
          for (int unsigned l = 0; l < CORE_RET_N; l++) begin
            if (rob_retire_ack[l]) begin
              rob_df_wr_cf_q[rob_head_index[l]]    <= 1'b0;
              rob_df_wr_spazo_q[rob_head_index[l]] <= 1'b0;
              rob_df_rd_cf_q[rob_head_index[l]]    <= 1'b0;
              rob_df_rd_spazo_q[rob_head_index[l]] <= 1'b0;
            end
          end
          if (br_rec_fire_c) begin
            for (int unsigned ri = 0; ri < CORE_ROB_N; ri++) begin
              if (br_rec_younger_mask_c[ri]) begin
                rob_df_wr_cf_q[ri]    <= 1'b0;
                rob_df_wr_spazo_q[ri] <= 1'b0;
                rob_df_rd_cf_q[ri]    <= 1'b0;
                rob_df_rd_spazo_q[ri] <= 1'b0;
              end
            end
          end else begin
            for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
              if (desc_wr_valid[a]) begin
                rob_df_wr_cf_q[desc_wr_index[a]]    <= df_alloc_cf_wr_v_w[a];
                if (df_alloc_cf_wr_v_w[a]) begin
                  rob_df_cf_tag_q[desc_wr_index[a]] <= df_alloc_cf_wr_tag_w[a*CORE_DF_TAG_W +: CORE_DF_TAG_W];
                end
                rob_df_wr_spazo_q[desc_wr_index[a]] <= df_alloc_spazo_wr_v_w[a];
                if (df_alloc_spazo_wr_v_w[a]) begin
                  rob_df_spazo_tag_q[desc_wr_index[a]] <= df_alloc_spazo_wr_tag_w[a*CORE_DF_TAG_W +: CORE_DF_TAG_W];
                end
                rob_df_rd_cf_q[desc_wr_index[a]]    <= df_alloc_rd_cf_c[a];
                if (df_alloc_rd_cf_c[a]) begin
                  rob_df_rd_cf_tag_q[desc_wr_index[a]] <= df_alloc_cf_rd_tag_w[a*CORE_DF_TAG_W +: CORE_DF_TAG_W];
                end
                rob_df_rd_spazo_q[desc_wr_index[a]] <= df_alloc_rd_spazo_c[a];
                if (df_alloc_rd_spazo_c[a]) begin
                  rob_df_rd_spazo_tag_q[desc_wr_index[a]] <= df_alloc_spazo_rd_tag_w[a*CORE_DF_TAG_W +: CORE_DF_TAG_W];
                end
              end
            end
          end
        end
      end

      mosaic_dual_flags_rename #(
          .CF_ENTRIES    (CORE_DF_ENTRIES),
          .SPAZO_ENTRIES (CORE_DF_ENTRIES),
          .ALLOC_W       (CORE_ALLOC_N),
          .WB_W          (CORE_DF_WB_N),
          .RD_PORTS      (CORE_DF_RD_N),
          .COMMIT_W      (CORE_RET_N),
          .NUM_CKPTS     (CORE_BR_CKPT_N)
      ) u_dual_flags_rename (
          .clk_i                    (clk),
          .rst_n_i                  (!rst),
          .alloc_valid_i            (df_alloc_valid_c),
          .alloc_wr_cf_i            (df_alloc_wr_cf_c),
          .alloc_wr_spazo_i         (df_alloc_wr_spazo_c),
          .alloc_rd_cf_i            (df_alloc_rd_cf_c),
          .alloc_rd_spazo_i         (df_alloc_rd_spazo_c),
          .alloc_ready_o            (),
          .alloc_cf_wr_valid_o      (df_alloc_cf_wr_v_w),
          .alloc_cf_wr_tag_o        (df_alloc_cf_wr_tag_w),
          .alloc_cf_wr_old_tag_o    (),
          .alloc_cf_rd_tag_o        (df_alloc_cf_rd_tag_w),
          .alloc_cf_rd_ready_o      (df_alloc_cf_rd_rdy_w),
          .alloc_cf_rd_val_o        (df_alloc_cf_rd_val_w),
          .alloc_spazo_wr_valid_o   (df_alloc_spazo_wr_v_w),
          .alloc_spazo_wr_tag_o     (df_alloc_spazo_wr_tag_w),
          .alloc_spazo_wr_old_tag_o (),
          .alloc_spazo_rd_tag_o     (df_alloc_spazo_rd_tag_w),
          .alloc_spazo_rd_ready_o   (df_alloc_spazo_rd_rdy_w),
          .alloc_spazo_rd_val_o     (df_alloc_spazo_rd_val_w),
          .wb_cf_valid_i            (df_u_wb_cf_v_c),
          .wb_cf_tag_i              (df_u_wb_cf_tag_c),
          .wb_cf_val_i              (df_u_wb_cf_val_c),
          .wb_spazo_valid_i         (df_u_wb_spazo_v_c),
          .wb_spazo_tag_i           (df_u_wb_spazo_tag_c),
          .wb_spazo_val_i           (df_u_wb_spazo_val_c),
          .cf_ready_mask_o          (),
          .spazo_ready_mask_o       (),
          .wb_cf_wake_valid_o       (),
          .wb_cf_wake_tag_o         (),
          .wb_spazo_wake_valid_o    (),
          .wb_spazo_wake_tag_o      (),
          .rd_cf_tag_i              (df_rd_cf_tag_c),
          .rd_cf_val_o              (df_rd_cf_val_w),
          .rd_cf_ready_o            (df_rd_cf_rdy_w),
          .rd_spazo_tag_i           (df_rd_spazo_tag_c),
          .rd_spazo_val_o           (df_rd_spazo_val_w),
          .rd_spazo_ready_o         (df_rd_spazo_rdy_w),
          .ckpt_save_i              (df_ckpt_save_c),
          .ckpt_save_id_i           (df_ckpt_save_id_c),
          .ckpt_save_at_lane_en_i   (1'b1),
          .ckpt_save_lane_i         (df_ckpt_save_lane_c),
          .ckpt_restore_i           (br_rec_fire_c),
          .ckpt_restore_id_i        (br_rec_id_c),
          .ckpt_release_mask_i      (df_ckpt_rel_mask_c),
          .commit_valid_i           (df_cmt_valid_c),
          .commit_wr_cf_i           (df_cmt_wr_cf_c),
          .commit_cf_tag_i          (df_cmt_cf_tag_c),
          .commit_wr_spazo_i        (df_cmt_wr_spazo_c),
          .commit_spazo_tag_i       (df_cmt_spazo_tag_c),
          .flush_i                  (rob_flush_pulse),
          .csr_flags_we_i           (csr_aux6_we),
          .csr_cf_wdata_i           (csr_aux6_wdata[5]),
          .csr_spazo_wdata_i        ({csr_aux6_wdata[2], csr_aux6_wdata[1], csr_aux6_wdata[0],
                                      csr_aux6_wdata[3], csr_aux6_wdata[4]}),
          .csr_cf_rdata_o           (df_csr_cf_rdata_w),
          .csr_spazo_rdata_o        (df_csr_spazo_rdata_w),
          .cmt_cf_tag_o             (),
          .spec_cf_tag_o            (),
          .cmt_spazo_tag_o          (),
          .spec_spazo_tag_o         (),
          .cf_free_mask_o           (),
          .cf_in_flight_mask_o      (),
          .cf_free_count_o          (df_cf_free_cnt_w),
          .spazo_free_mask_o        (),
          .spazo_in_flight_mask_o   (),
          .spazo_free_count_o       (df_spazo_free_cnt_w),
          .ckpt_valid_o             (df_ckpt_valid_w)
      );

      // Split into two combinational blocks so Verilator sees zero false
      // combinational cycles through `u_dual_flags_rename`:
      //   1. `p_df_iq_ins_use` drives `df_rd_*_tag_c` (inputs to `u_dual_flags_rename`)
      //      and `c_ins{,1}_{cf,spazo}_use` (feeds `mosaic_iq.ins_pre_ready_now`)
      //      purely from registered ROB state and combinational alloc decode.
      //   2. `p_df_iq_ins_tag_rdy` consumes `u_dual_flags_rename` outputs and drives
      //      ONLY registered IQ insert fields (`tag`/`rdy`/`val`).
      always_comb begin : p_df_iq_ins_use
        df_rd_cf_tag_c     = '0;
        df_rd_spazo_tag_c  = '0;
        aux6_iq_rdy_mask_c = 64'hFFFF_FFFF_FFFF_FFFF;
        for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
          logic [CORE_IDX_W-1:0] ridx0_v, ridx1_v;
          logic                  u0_cf_v, u0_sp_v, u1_cf_v, u1_sp_v;
          c_aux6_rd_en[c]    = {CORE_ALU_PER_CLU{1'b0}};
          c_aux6_rd_ready[c] = {CORE_ALU_PER_CLU{1'b1}};
          c_aux6_rd_val[c]   = {(CORE_ALU_PER_CLU*6){1'b0}};
          c_ins_aux6_use[c]  = 1'b0;
          c_ins_aux6_tag[c]  = 6'd0;
          c_ins1_aux6_use[c] = 1'b0;
          c_ins1_aux6_tag[c] = 6'd0;

          ridx0_v = c_ins_uop[c][CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
          ridx1_v = c_ins1_uop[c][CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
          df_rd_cf_tag_c[(2*c + 0)*CORE_DF_TAG_W +: CORE_DF_TAG_W]    = rob_df_rd_cf_tag_q[ridx0_v];
          df_rd_spazo_tag_c[(2*c + 0)*CORE_DF_TAG_W +: CORE_DF_TAG_W] = rob_df_rd_spazo_tag_q[ridx0_v];
          df_rd_cf_tag_c[(2*c + 1)*CORE_DF_TAG_W +: CORE_DF_TAG_W]    = rob_df_rd_cf_tag_q[ridx1_v];
          df_rd_spazo_tag_c[(2*c + 1)*CORE_DF_TAG_W +: CORE_DF_TAG_W] = rob_df_rd_spazo_tag_q[ridx1_v];

          u0_cf_v = rob_df_rd_cf_q[ridx0_v];
          u0_sp_v = rob_df_rd_spazo_q[ridx0_v];
          u1_cf_v = rob_df_rd_cf_q[ridx1_v];
          u1_sp_v = rob_df_rd_spazo_q[ridx1_v];
          for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
            if (desc_wr_valid[a] && (desc_wr_index[a] == ridx0_v)) begin
              u0_cf_v = df_alloc_rd_cf_c[a];
              u0_sp_v = df_alloc_rd_spazo_c[a];
            end
            if (desc_wr_valid[a] && (desc_wr_index[a] == ridx1_v)) begin
              u1_cf_v = df_alloc_rd_cf_c[a];
              u1_sp_v = df_alloc_rd_spazo_c[a];
            end
          end
          c_ins_cf_use[c]     = u0_cf_v;
          c_ins_spazo_use[c]  = u0_sp_v;
          c_ins1_cf_use[c]    = u1_cf_v;
          c_ins1_spazo_use[c] = u1_sp_v;
        end
      end

      always_comb begin : p_df_iq_ins_tag_rdy
        for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
          logic [CORE_IDX_W-1:0]    ridx0_v, ridx1_v;
          logic [CORE_DF_TAG_W-1:0] t0_cf_v, t0_sp_v, t1_cf_v, t1_sp_v;
          logic                     r0_cf_v, r0_sp_v, r1_cf_v, r1_sp_v;
          logic                     v0_cf_v, v1_cf_v;
          logic [4:0]               v0_sp_v, v1_sp_v;

          ridx0_v = c_ins_uop[c][CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
          ridx1_v = c_ins1_uop[c][CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];

          t0_cf_v = rob_df_rd_cf_tag_q[ridx0_v];
          r0_cf_v = df_rd_cf_rdy_w[2*c + 0];
          v0_cf_v = df_rd_cf_val_w[2*c + 0];
          t0_sp_v = rob_df_rd_spazo_tag_q[ridx0_v];
          r0_sp_v = df_rd_spazo_rdy_w[2*c + 0];
          v0_sp_v = df_rd_spazo_val_w[(2*c + 0)*5 +: 5];

          t1_cf_v = rob_df_rd_cf_tag_q[ridx1_v];
          r1_cf_v = df_rd_cf_rdy_w[2*c + 1];
          v1_cf_v = df_rd_cf_val_w[2*c + 1];
          t1_sp_v = rob_df_rd_spazo_tag_q[ridx1_v];
          r1_sp_v = df_rd_spazo_rdy_w[2*c + 1];
          v1_sp_v = df_rd_spazo_val_w[(2*c + 1)*5 +: 5];

          for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
            if (desc_wr_valid[a] && (desc_wr_index[a] == ridx0_v)) begin
              t0_cf_v  = df_alloc_cf_rd_tag_w[a*CORE_DF_TAG_W +: CORE_DF_TAG_W];
              r0_cf_v  = df_alloc_cf_rd_rdy_w[a];
              v0_cf_v  = df_alloc_cf_rd_val_w[a];
              t0_sp_v  = df_alloc_spazo_rd_tag_w[a*CORE_DF_TAG_W +: CORE_DF_TAG_W];
              r0_sp_v  = df_alloc_spazo_rd_rdy_w[a];
              v0_sp_v  = df_alloc_spazo_rd_val_w[a*5 +: 5];
            end
            if (desc_wr_valid[a] && (desc_wr_index[a] == ridx1_v)) begin
              t1_cf_v  = df_alloc_cf_rd_tag_w[a*CORE_DF_TAG_W +: CORE_DF_TAG_W];
              r1_cf_v  = df_alloc_cf_rd_rdy_w[a];
              v1_cf_v  = df_alloc_cf_rd_val_w[a];
              t1_sp_v  = df_alloc_spazo_rd_tag_w[a*CORE_DF_TAG_W +: CORE_DF_TAG_W];
              r1_sp_v  = df_alloc_spazo_rd_rdy_w[a];
              v1_sp_v  = df_alloc_spazo_rd_val_w[a*5 +: 5];
            end
          end

          c_ins_cf_tag[c]     = 6'(t0_cf_v);
          c_ins_cf_rdy[c]     = c_ins_cf_use[c] ? r0_cf_v : 1'b1;
          c_ins_cf_val[c]     = v0_cf_v;
          c_ins_spazo_tag[c]  = 6'(t0_sp_v);
          c_ins_spazo_rdy[c]  = c_ins_spazo_use[c] ? r0_sp_v : 1'b1;
          c_ins_spazo_val[c]  = v0_sp_v;

          c_ins1_cf_tag[c]    = 6'(t1_cf_v);
          c_ins1_cf_rdy[c]    = c_ins1_cf_use[c] ? r1_cf_v : 1'b1;
          c_ins1_cf_val[c]    = v1_cf_v;
          c_ins1_spazo_tag[c] = 6'(t1_sp_v);
          c_ins1_spazo_rdy[c] = c_ins1_spazo_use[c] ? r1_sp_v : 1'b1;
          c_ins1_spazo_val[c] = v1_sp_v;
        end
      end

      assign aux6_csr_rdata_c = {df_csr_cf_rdata_w,
                                 df_csr_spazo_rdata_w[0], df_csr_spazo_rdata_w[1],
                                 df_csr_spazo_rdata_w[4], df_csr_spazo_rdata_w[3], df_csr_spazo_rdata_w[2]};
      assign o_aux6_arch_o    = aux6_csr_rdata_c;
      assign aux6_alloc_stall_c = csr_scfg_chimera[1] &&
                                  (((df_cf_need_cnt_c != {CORE_DF_FCNT_W{1'b0}}) &&
                                    (df_cf_free_cnt_w < df_cf_need_cnt_c)) ||
                                   ((df_spazo_need_cnt_c != {CORE_DF_FCNT_W{1'b0}}) &&
                                    (df_spazo_free_cnt_w < df_spazo_need_cnt_c)));

      /* verilator lint_off UNUSEDSIGNAL */
      logic _unused_df_grant;
      always_comb begin
        _unused_df_grant = 1'b0;
        for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
          _unused_df_grant = _unused_df_grant ^ (^c_aux6_grant_valid[c]);
        end
      end
      /* verilator lint_on UNUSEDSIGNAL */
    end else if (ENABLE_AUX6_RENAME) begin : g_aux6_rename
      assign df_wb_cf_valid_c    = 4'd0;
      assign df_wb_cf_tag_c      = 24'd0;
      assign df_wb_cf_val_c      = 4'd0;
      assign df_wb_spazo_valid_c = 4'd0;
      assign df_wb_spazo_tag_c   = 24'd0;
      assign df_wb_spazo_val_c   = 20'd0;
      for (genvar c = 0; c < CORE_CLUSTERS; c++) begin : g_aux6_df_tie
        assign c_ins_cf_use[c]     = 1'b0;
        assign c_ins_cf_tag[c]     = 6'd0;
        assign c_ins_cf_rdy[c]     = 1'b1;
        assign c_ins_cf_val[c]     = 1'b0;
        assign c_ins_spazo_use[c]  = 1'b0;
        assign c_ins_spazo_tag[c]  = 6'd0;
        assign c_ins_spazo_rdy[c]  = 1'b1;
        assign c_ins_spazo_val[c]  = 5'd0;
        assign c_ins1_cf_use[c]    = 1'b0;
        assign c_ins1_cf_tag[c]    = 6'd0;
        assign c_ins1_cf_rdy[c]    = 1'b1;
        assign c_ins1_cf_val[c]    = 1'b0;
        assign c_ins1_spazo_use[c] = 1'b0;
        assign c_ins1_spazo_tag[c] = 6'd0;
        assign c_ins1_spazo_rdy[c] = 1'b1;
        assign c_ins1_spazo_val[c] = 5'd0;
      end
      localparam int unsigned CORE_AUX6_PHYS_N     = CORE_OMNI_EXEC_EN ? 64 : 16;
      localparam int unsigned CORE_AUX6_TAG_W      = $clog2(CORE_AUX6_PHYS_N);
      localparam int unsigned CORE_AUX6_WB_N       = CORE_CLUSTERS * CORE_ALU_PER_CLU;
      localparam int unsigned CORE_AUX6_ALLOC_ID_W = (CORE_ALLOC_N <= 1) ? 1 : $clog2(CORE_ALLOC_N);
      localparam int unsigned CORE_AUX6_FCNT_W     = $clog2(CORE_AUX6_PHYS_N + 1);
      localparam int unsigned CORE_AUX6_TID_W      = (CORE_NUM_THREADS <= 1) ? 1 : $clog2(CORE_NUM_THREADS);
      localparam int unsigned CORE_AUX6_CL_W       = (CORE_CLUSTERS <= 1) ? 1 : $clog2(CORE_CLUSTERS);
      localparam int unsigned CORE_AUX6_AL_W       = (CORE_ALU_PER_CLU <= 1) ? 1 : $clog2(CORE_ALU_PER_CLU);

      logic [CORE_ROB_N-1:0]                          rob_aux6_wr_q;
      logic [CORE_AUX6_TAG_W-1:0]                     rob_aux6_tag_q [0:CORE_ROB_N-1];
      logic [CORE_ROB_N-1:0]                          rob_aux6_rd_q;
      logic [CORE_AUX6_TAG_W-1:0]                     rob_aux6_rd_tag_q [0:CORE_ROB_N-1];

      // 1-cycle registered aux6 writeback stage: breaks any combinational loop between
      // mosaic_cluster grant_fire -> u_aux6_rename.wb_* -> exec_rd*_ready -> iq_grant_ready
      // while preserving 1-cycle back-to-back producer->consumer forwarding via read_prf_with_wb().
      logic [CORE_AUX6_WB_N-1:0]                      aux6_wb_valid_q;
      logic [CORE_AUX6_TAG_W-1:0]                     aux6_wb_tag_q   [0:CORE_AUX6_WB_N-1];
      logic [5:0]                                     aux6_wb_flags_q [0:CORE_AUX6_WB_N-1];
      logic [CORE_IDX_W-1:0]                          aux6_wb_ridx_q  [0:CORE_AUX6_WB_N-1];

      logic [CORE_ALLOC_N-1:0]                        aux6_alloc_valid_c;
      logic [CORE_ALLOC_N-1:0]                        aux6_alloc_wr_c;
      logic [CORE_ALLOC_N-1:0]                        aux6_alloc_rd_c;
      logic [CORE_ALLOC_N-1:0]                        aux6_alloc_wr_valid_w;
      logic [CORE_ALLOC_N*CORE_AUX6_TAG_W-1:0]        aux6_alloc_wr_tag_w;
      logic [CORE_ALLOC_N*CORE_AUX6_TAG_W-1:0]        aux6_alloc_rd_tag_w;
      logic [CORE_AUX6_WB_N-1:0]                      aux6_wb_valid_c;
      logic [CORE_AUX6_WB_N*CORE_AUX6_TAG_W-1:0]      aux6_wb_tag_c;
      logic [CORE_AUX6_WB_N*6-1:0]                    aux6_wb_flags_c;
      logic                                           aux6_rd0_used_c, aux6_rd1_used_c;
      logic [CORE_AUX6_CL_W-1:0]                      aux6_rd0_cl_c, aux6_rd1_cl_c;
      logic [CORE_AUX6_CL_W-1:0]                      aux6_rd_rr_q;
      logic [CORE_AUX6_AL_W-1:0]                      aux6_rd0_al_c, aux6_rd1_al_c;
      logic [CORE_AUX6_TAG_W-1:0]                     aux6_exec_rd0_tag_c, aux6_exec_rd1_tag_c;
      logic [5:0]                                     aux6_exec_rd0_val_w, aux6_exec_rd1_val_w;
      logic                                           aux6_exec_rd0_ready_w, aux6_exec_rd1_ready_w;
      logic                                           aux6_ckpt_save_c;
      logic [CORE_BR_CKPT_W-1:0]                      aux6_ckpt_save_id_c;
      logic [CORE_AUX6_ALLOC_ID_W-1:0]                aux6_ckpt_save_lane_c;
      logic [CORE_BR_CKPT_N-1:0]                      aux6_ckpt_save_oh_c;
      logic [CORE_BR_CKPT_N-1:0]                      aux6_ckpt_valid_w;
      logic [CORE_BR_CKPT_N-1:0]                      aux6_ckpt_rel_mask_c;
      logic [CORE_RET_N-1:0]                          aux6_ret_valid_c;
      logic [CORE_RET_N-1:0]                          aux6_ret_wr_c;
      logic [CORE_RET_N*CORE_AUX6_TAG_W-1:0]          aux6_ret_tag_c;
      logic [5:0]                                     aux6_csr_rdata_w;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [CORE_NUM_THREADS*6-1:0]                  aux6_arch_all_w;
      /* verilator lint_on UNUSEDSIGNAL */
      logic [CORE_AUX6_FCNT_W-1:0]                    aux6_free_cnt_w;
      logic [CORE_AUX6_PHYS_N-1:0]                    aux6_prf_rdy_mask_w;

      always_comb begin : p_aux6_alloc_ckpt_wb
        aux6_alloc_valid_c    = '0;
        aux6_alloc_wr_c       = '0;
        aux6_alloc_rd_c       = '0;
        aux6_ckpt_save_c      = 1'b0;
        aux6_ckpt_save_id_c   = {CORE_BR_CKPT_W{1'b0}};
        aux6_ckpt_save_lane_c = {CORE_AUX6_ALLOC_ID_W{1'b0}};
        aux6_ckpt_save_oh_c   = {CORE_BR_CKPT_N{1'b0}};
        for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
          logic is_nop_v, cvm_meta_v, alu_elig_v;
          is_nop_v = (dbuf_ctl[a].rd == 5'd0) && dbuf_ctl[a].uses_imm &&
                     (dbuf_ctl[a].imm == {CORE_XLEN{1'b0}}) &&
                     (!dbuf_ctl[a].uses_rs1 || (dbuf_ctl[a].rs1 == 5'd0));
          cvm_meta_v = cvm_active_c && (dbuf_bits[a][31:16] == 16'h4348);
          aux6_alloc_valid_c[a] = desc_wr_valid[a] && !rob_flush_pulse && !br_rec_fire_c;
          alu_elig_v = aux6_alloc_valid_c[a] && csr_scfg_chimera[1] &&
                       dbuf_ctl[a].valid && !dbuf_ctl[a].illegal &&
                       dbuf_ctl[a].uses_alu && !dbuf_ctl[a].is_auipc &&
                       !dbuf_ctl[a].is_branch && !dbuf_ctl[a].is_jal && !dbuf_ctl[a].is_jalr &&
                       !dbuf_ctl[a].is_system && !dbuf_ctl[a].is_miscmem &&
                       !dbuf_ctl[a].is_muldiv && !dbuf_ctl[a].is_fp && !dbuf_ctl[a].is_vec &&
                       (dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_NONE);
          aux6_alloc_wr_c[a] = alu_elig_v && (dbuf_ctl[a].alu_op != mosaic_pkg::ALU_PASSB) &&
                               !is_nop_v && (!cvm_meta_v || dbuf_bits[a][10]);
          // Speculative aux6 source consumers (Chimera ADC/SBC/cond-ALU/flag-branch)
          aux6_alloc_rd_c[a] = aux6_alloc_valid_c[a] && csr_scfg_chimera[1] &&
                               dbuf_ctl[a].valid && !dbuf_ctl[a].illegal &&
                               cvm_meta_v && dbuf_bits[a][11] &&
                               (alu_elig_v || (dbuf_ctl[a].is_branch && !dbuf_bits[a][10]));
          if (!aux6_ckpt_save_c && br_ckpt_take_c[a]) begin
            aux6_ckpt_save_c      = 1'b1;
            aux6_ckpt_save_id_c   = br_ckpt_id_flat_c[a*CORE_BR_CKPT_W +: CORE_BR_CKPT_W];
            aux6_ckpt_save_lane_c = CORE_AUX6_ALLOC_ID_W'(a);
            aux6_ckpt_save_oh_c[aux6_ckpt_save_id_c] = 1'b1;
          end
        end
        aux6_ckpt_rel_mask_c = aux6_ckpt_valid_w & ~br_ckpt_valid_q & ~aux6_ckpt_save_oh_c;

        aux6_wb_valid_c = '0;
        aux6_wb_tag_c   = '0;
        aux6_wb_flags_c = '0;
        for (int unsigned wslot_v = 0; wslot_v < CORE_AUX6_WB_N; wslot_v++) begin
          if (aux6_wb_valid_q[wslot_v] && !rob_flush_pulse &&
              !(br_rec_fire_c && br_rec_younger_mask_c[aux6_wb_ridx_q[wslot_v]])) begin
            aux6_wb_valid_c[wslot_v] = 1'b1;
            aux6_wb_tag_c[wslot_v*CORE_AUX6_TAG_W +: CORE_AUX6_TAG_W] = aux6_wb_tag_q[wslot_v];
            aux6_wb_flags_c[wslot_v*6 +: 6] = aux6_wb_flags_q[wslot_v];
          end
        end

        aux6_ret_valid_c = '0;
        aux6_ret_wr_c    = '0;
        aux6_ret_tag_c   = '0;
        for (int unsigned l = 0; l < CORE_RET_N; l++) begin
          aux6_ret_valid_c[l] = rob_retire_ack[l] && !trap_decision && !rob_flush_pulse;
          aux6_ret_wr_c[l]    = aux6_ret_valid_c[l] && rob_aux6_wr_q[rob_head_index[l]];
          aux6_ret_tag_c[l*CORE_AUX6_TAG_W +: CORE_AUX6_TAG_W] = rob_aux6_tag_q[rob_head_index[l]];
        end
      end

      // Arbitrate the 2 speculative aux6 execute read ports across cluster issue lanes
      // with rotating round-robin cluster priority (zero starvation across 4+ clusters!).
      always_comb begin : p_aux6_rd_arb
        aux6_rd0_used_c     = 1'b0;
        aux6_rd1_used_c     = 1'b0;
        aux6_rd0_cl_c       = {CORE_AUX6_CL_W{1'b0}};
        aux6_rd1_cl_c       = {CORE_AUX6_CL_W{1'b0}};
        aux6_rd0_al_c       = {CORE_AUX6_AL_W{1'b0}};
        aux6_rd1_al_c       = {CORE_AUX6_AL_W{1'b0}};
        aux6_exec_rd0_tag_c = {CORE_AUX6_TAG_W{1'b0}};
        aux6_exec_rd1_tag_c = {CORE_AUX6_TAG_W{1'b0}};
        for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
          c_aux6_rd_en[c] = {CORE_ALU_PER_CLU{1'b0}};
        end
        for (int unsigned al = 0; al < CORE_ALU_PER_CLU; al++) begin
          for (int unsigned ci = 0; ci < CORE_CLUSTERS; ci++) begin
            int unsigned           c_idx_v;
            logic [CORE_IDX_W-1:0] cand_ridx_v;
            logic                  cand_same_cyc_alloc_v;
            logic                  cand_ok_v;
            c_idx_v     = int'(aux6_rd_rr_q) + ci;
            if (c_idx_v >= CORE_CLUSTERS) c_idx_v = c_idx_v - CORE_CLUSTERS;
            cand_ridx_v           = c_aux6_wb_rob_idx[c_idx_v][al*CORE_IDX_W +: CORE_IDX_W];
            cand_same_cyc_alloc_v = 1'b0;
            for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
              if (desc_wr_valid[a] && (desc_wr_index[a] == cand_ridx_v) && aux6_alloc_rd_c[a]) begin
                cand_same_cyc_alloc_v = 1'b1;
              end
            end
            cand_ok_v = c_aux6_grant_valid[c_idx_v][al] &&
                        (cand_same_cyc_alloc_v || rob_aux6_rd_q[cand_ridx_v]);
            if (cand_ok_v) begin
              c_aux6_rd_en[c_idx_v][al] = 1'b1;
              if (!cand_same_cyc_alloc_v) begin
                if (!aux6_rd0_used_c) begin
                  aux6_rd0_used_c     = 1'b1;
                  aux6_rd0_cl_c       = CORE_AUX6_CL_W'(c_idx_v);
                  aux6_rd0_al_c       = CORE_AUX6_AL_W'(al);
                  aux6_exec_rd0_tag_c = rob_aux6_rd_tag_q[cand_ridx_v];
                end else if (!aux6_rd1_used_c) begin
                  aux6_rd1_used_c     = 1'b1;
                  aux6_rd1_cl_c       = CORE_AUX6_CL_W'(c_idx_v);
                  aux6_rd1_al_c       = CORE_AUX6_AL_W'(al);
                  aux6_exec_rd1_tag_c = rob_aux6_rd_tag_q[cand_ridx_v];
                end
              end
            end
          end
        end
      end

      always_comb begin : p_aux6_rd_route
        for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
          for (int unsigned al = 0; al < CORE_ALU_PER_CLU; al++) begin
            if (aux6_rd0_used_c && (CORE_AUX6_CL_W'(c) == aux6_rd0_cl_c) &&
                (CORE_AUX6_AL_W'(al) == aux6_rd0_al_c)) begin
              c_aux6_rd_ready[c][al]       = aux6_exec_rd0_ready_w;
              c_aux6_rd_val[c][al*6 +: 6]  = aux6_exec_rd0_val_w;
            end else if (aux6_rd1_used_c && (CORE_AUX6_CL_W'(c) == aux6_rd1_cl_c) &&
                         (CORE_AUX6_AL_W'(al) == aux6_rd1_al_c)) begin
              c_aux6_rd_ready[c][al]       = aux6_exec_rd1_ready_w;
              c_aux6_rd_val[c][al*6 +: 6]  = aux6_exec_rd1_val_w;
            end else begin
              c_aux6_rd_ready[c][al]       = !c_aux6_rd_en[c][al];
              c_aux6_rd_val[c][al*6 +: 6]  = 6'd0;
            end
          end
        end
      end

      always_ff @(posedge clk) begin : rob_aux6_tbl_ff
        if (rst || rob_flush_pulse) begin
          rob_aux6_wr_q   <= {CORE_ROB_N{1'b0}};
          rob_aux6_rd_q   <= {CORE_ROB_N{1'b0}};
          aux6_wb_valid_q <= {CORE_AUX6_WB_N{1'b0}};
          if (rst) begin
            aux6_rd_rr_q <= {CORE_AUX6_CL_W{1'b0}};
            for (int unsigned ri = 0; ri < CORE_ROB_N; ri++) begin
              rob_aux6_tag_q[ri]    <= {CORE_AUX6_TAG_W{1'b0}};
              rob_aux6_rd_tag_q[ri] <= {CORE_AUX6_TAG_W{1'b0}};
            end
            for (int unsigned w = 0; w < CORE_AUX6_WB_N; w++) begin
              aux6_wb_tag_q[w]   <= {CORE_AUX6_TAG_W{1'b0}};
              aux6_wb_flags_q[w] <= 6'd0;
              aux6_wb_ridx_q[w]  <= {CORE_IDX_W{1'b0}};
            end
          end
        end else begin
          aux6_rd_rr_q <= (int'(aux6_rd_rr_q) + 1 >= CORE_CLUSTERS)
                        ? {CORE_AUX6_CL_W{1'b0}}
                        : (aux6_rd_rr_q + CORE_AUX6_CL_W'(1));
          for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
            for (int unsigned al = 0; al < CORE_ALU_PER_CLU; al++) begin
              logic [CORE_IDX_W-1:0]      wb_ridx_v;
              logic                       wb_wr_v;
              logic [CORE_AUX6_TAG_W-1:0] wb_tag_v;
              wb_ridx_v = c_aux6_wb_rob_idx[c][al*CORE_IDX_W +: CORE_IDX_W];
              wb_wr_v   = rob_aux6_wr_q[wb_ridx_v];
              wb_tag_v  = rob_aux6_tag_q[wb_ridx_v];
              for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
                if (desc_wr_valid[a] && (desc_wr_index[a] == wb_ridx_v)) begin
                  wb_wr_v  = aux6_alloc_wr_valid_w[a];
                  wb_tag_v = aux6_alloc_wr_tag_w[a*CORE_AUX6_TAG_W +: CORE_AUX6_TAG_W];
                end
              end
              if (c_aux6_wb_valid[c][al] && wb_wr_v &&
                  !(br_rec_fire_c && br_rec_younger_mask_c[wb_ridx_v])) begin
                aux6_wb_valid_q[c*CORE_ALU_PER_CLU + al] <= 1'b1;
                aux6_wb_tag_q[c*CORE_ALU_PER_CLU + al]   <= wb_tag_v;
                aux6_wb_flags_q[c*CORE_ALU_PER_CLU + al] <= c_aux6_wb_flags[c][al*6 +: 6];
                aux6_wb_ridx_q[c*CORE_ALU_PER_CLU + al]  <= wb_ridx_v;
              end else begin
                aux6_wb_valid_q[c*CORE_ALU_PER_CLU + al] <= 1'b0;
              end
            end
          end
          for (int unsigned l = 0; l < CORE_RET_N; l++) begin
            if (rob_retire_ack[l]) begin
              rob_aux6_wr_q[rob_head_index[l]] <= 1'b0;
              rob_aux6_rd_q[rob_head_index[l]] <= 1'b0;
            end
          end
          if (br_rec_fire_c) begin
            for (int unsigned ri = 0; ri < CORE_ROB_N; ri++) begin
              if (br_rec_younger_mask_c[ri]) begin
                rob_aux6_wr_q[ri] <= 1'b0;
                rob_aux6_rd_q[ri] <= 1'b0;
              end
            end
          end else begin
            for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
              if (desc_wr_valid[a]) begin
                rob_aux6_wr_q[desc_wr_index[a]] <= aux6_alloc_wr_valid_w[a];
                if (aux6_alloc_wr_valid_w[a]) begin
                  rob_aux6_tag_q[desc_wr_index[a]] <= aux6_alloc_wr_tag_w[a*CORE_AUX6_TAG_W +: CORE_AUX6_TAG_W];
                end
                rob_aux6_rd_q[desc_wr_index[a]] <= aux6_alloc_rd_c[a];
                if (aux6_alloc_rd_c[a]) begin
                  rob_aux6_rd_tag_q[desc_wr_index[a]] <= aux6_alloc_rd_tag_w[a*CORE_AUX6_TAG_W +: CORE_AUX6_TAG_W];
                end
              end
            end
          end
        end
      end

      mosaic_aux6_rename #(
          .PHYS_AUX_N     (CORE_AUX6_PHYS_N),
          .BR_CKPTS       (CORE_BR_CKPT_N),
          .NUM_THREADS    (CORE_NUM_THREADS),
          .ALLOC_W        (CORE_ALLOC_N),
          .RET_W          (CORE_RET_N),
          .WB_PORTS       (CORE_AUX6_WB_N),
          .PIPE_FREE_HEAD (CORE_OMNI_EXEC_EN)
      ) u_aux6_rename (
          .clk_i                  (clk),
          .rst_n_i                (!rst),
          .alloc_valid_i          (aux6_alloc_valid_c),
          .alloc_wr_aux6_i        (aux6_alloc_wr_c),
          .alloc_rd_aux6_i        (aux6_alloc_rd_c),
          .alloc_tid_i            ({CORE_AUX6_TID_W{1'b0}}),
          .alloc_ready_o          (),
          .alloc_wr_valid_o       (aux6_alloc_wr_valid_w),
          .alloc_wr_tag_o         (aux6_alloc_wr_tag_w),
          .alloc_wr_old_tag_o     (),
          .alloc_rd_tag_o         (aux6_alloc_rd_tag_w),
          .alloc_rd_ready_o       (),
          .alloc_rd_val_o         (),
          .wb_valid_i             (aux6_wb_valid_c),
          .wb_tag_i               (aux6_wb_tag_c),
          .wb_aux6_i              (aux6_wb_flags_c),
          .exec_rd0_tag_i         (aux6_exec_rd0_tag_c),
          .exec_rd0_val_o         (aux6_exec_rd0_val_w),
          .exec_rd0_ready_o       (aux6_exec_rd0_ready_w),
          .exec_rd1_tag_i         (aux6_exec_rd1_tag_c),
          .exec_rd1_val_o         (aux6_exec_rd1_val_w),
          .exec_rd1_ready_o       (aux6_exec_rd1_ready_w),
          .ckpt_save_i            (aux6_ckpt_save_c),
          .ckpt_save_id_i         (aux6_ckpt_save_id_c),
          .ckpt_save_tid_i        ({CORE_AUX6_TID_W{1'b0}}),
          .ckpt_save_at_lane_en_i (1'b1),
          .ckpt_save_lane_i       (aux6_ckpt_save_lane_c),
          .ckpt_restore_i         (br_rec_fire_c),
          .ckpt_restore_id_i      (br_rec_id_c),
          .ckpt_release_mask_i    (aux6_ckpt_rel_mask_c),
          .flush_i                (rob_flush_pulse),
          .flush_tid_i            ({CORE_AUX6_TID_W{1'b0}}),
          .flush_all_i            (1'b1),
          .ret_valid_i            (aux6_ret_valid_c),
          .ret_wr_aux6_i          (aux6_ret_wr_c),
          .ret_tag_i              (aux6_ret_tag_c),
          .ret_tid_i              ({(CORE_RET_N*CORE_AUX6_TID_W){1'b0}}),
          .csr_saux6_tid_i        ({CORE_AUX6_TID_W{1'b0}}),
          .csr_saux6_rdata_o      (aux6_csr_rdata_w),
          .csr_saux6_we_i         (csr_aux6_we),
          .csr_saux6_wdata_i      (csr_aux6_wdata),
          .arch_aux6_o            (aux6_arch_all_w),
          .arch_tag_o             (),
          .spec_tag_o             (),
          .free_mask_o            (),
          .free_count_o           (aux6_free_cnt_w),
          .ckpt_valid_o           (aux6_ckpt_valid_w),
          .thread_spec_mask_o     (),
          .prf_ready_mask_o       (aux6_prf_rdy_mask_w)
      );

      always_comb begin : p_aux6_iq_wakeup_route
        aux6_iq_rdy_mask_c = 64'd0;
        aux6_iq_rdy_mask_c[CORE_AUX6_PHYS_N-1:0] = aux6_prf_rdy_mask_w;
        for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
          logic [CORE_IDX_W-1:0] ridx0_v, ridx1_v;
          logic                  use0_v, use1_v;
          logic [5:0]            tag0_v, tag1_v;
          ridx0_v = c_ins_uop[c][CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
          ridx1_v = c_ins1_uop[c][CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
          use0_v  = rob_aux6_rd_q[ridx0_v];
          tag0_v  = 6'(rob_aux6_rd_tag_q[ridx0_v]);
          use1_v  = rob_aux6_rd_q[ridx1_v];
          tag1_v  = 6'(rob_aux6_rd_tag_q[ridx1_v]);
          for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
            if (desc_wr_valid[a] && (desc_wr_index[a] == ridx0_v)) begin
              use0_v = aux6_alloc_rd_c[a];
              tag0_v = 6'(aux6_alloc_rd_tag_w[a*CORE_AUX6_TAG_W +: CORE_AUX6_TAG_W]);
            end
            if (desc_wr_valid[a] && (desc_wr_index[a] == ridx1_v)) begin
              use1_v = aux6_alloc_rd_c[a];
              tag1_v = 6'(aux6_alloc_rd_tag_w[a*CORE_AUX6_TAG_W +: CORE_AUX6_TAG_W]);
            end
          end
          c_ins_aux6_use[c]  = use0_v;
          c_ins_aux6_tag[c]  = tag0_v;
          c_ins1_aux6_use[c] = use1_v;
          c_ins1_aux6_tag[c] = tag1_v;
        end
      end

      logic [CORE_AUX6_FCNT_W-1:0] aux6_need_cnt_c;
      always_comb begin : p_aux6_need_cnt
        aux6_need_cnt_c = {CORE_AUX6_FCNT_W{1'b0}};
        for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
          logic is_nop_n_v, cvm_meta_n_v, alu_elig_n_v;
          is_nop_n_v   = (dbuf_ctl[a].rd == 5'd0) && dbuf_ctl[a].uses_imm &&
                         (dbuf_ctl[a].imm == {CORE_XLEN{1'b0}}) &&
                         (!dbuf_ctl[a].uses_rs1 || (dbuf_ctl[a].rs1 == 5'd0));
          cvm_meta_n_v = cvm_active_c && (dbuf_bits[a][31:16] == 16'h4348);
          alu_elig_n_v = dbuf_valid[a] && dbuf_ctl[a].valid && !dbuf_ctl[a].illegal &&
                         dbuf_ctl[a].uses_alu && !dbuf_ctl[a].is_auipc &&
                         !dbuf_ctl[a].is_branch && !dbuf_ctl[a].is_jal && !dbuf_ctl[a].is_jalr &&
                         !dbuf_ctl[a].is_system && !dbuf_ctl[a].is_miscmem &&
                         !dbuf_ctl[a].is_muldiv && !dbuf_ctl[a].is_fp && !dbuf_ctl[a].is_vec &&
                         (dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_NONE);
          if (alu_elig_n_v && (dbuf_ctl[a].alu_op != mosaic_pkg::ALU_PASSB) &&
              !is_nop_n_v && (!cvm_meta_n_v || dbuf_bits[a][10])) begin
            aux6_need_cnt_c = aux6_need_cnt_c + CORE_AUX6_FCNT_W'(1);
          end
        end
      end
      assign aux6_csr_rdata_c   = aux6_csr_rdata_w;
      assign o_aux6_arch_o      = aux6_arch_all_w[5:0];
      assign aux6_alloc_stall_c = csr_scfg_chimera[1] &&
                                  (aux6_need_cnt_c != {CORE_AUX6_FCNT_W{1'b0}}) &&
                                  (aux6_free_cnt_w < aux6_need_cnt_c);
    end else begin : g_no_aux6_rename
      logic [5:0] saux6_stub_q;
      always_ff @(posedge clk) begin : saux6_stub_ff
        if (rst) begin
          saux6_stub_q <= 6'd0;
        end else if (csr_aux6_we) begin
          saux6_stub_q <= csr_aux6_wdata;
        end
      end
      assign aux6_csr_rdata_c   = saux6_stub_q;
      assign o_aux6_arch_o      = saux6_stub_q;
      assign aux6_alloc_stall_c = 1'b0;
      assign aux6_iq_rdy_mask_c = 64'hFFFF_FFFF_FFFF_FFFF;
      assign df_wb_cf_valid_c    = 4'd0;
      assign df_wb_cf_tag_c      = 24'd0;
      assign df_wb_cf_val_c      = 4'd0;
      assign df_wb_spazo_valid_c = 4'd0;
      assign df_wb_spazo_tag_c   = 24'd0;
      assign df_wb_spazo_val_c   = 20'd0;
      for (genvar c = 0; c < CORE_CLUSTERS; c++) begin : g_no_aux6_rd_tie
        assign c_aux6_rd_en[c]    = {CORE_ALU_PER_CLU{1'b0}};
        assign c_aux6_rd_ready[c] = {CORE_ALU_PER_CLU{1'b1}};
        assign c_aux6_rd_val[c]   = {(CORE_ALU_PER_CLU*6){1'b0}};
        assign c_ins_aux6_use[c]  = 1'b0;
        assign c_ins_aux6_tag[c]  = 6'd0;
        assign c_ins1_aux6_use[c] = 1'b0;
        assign c_ins1_aux6_tag[c] = 6'd0;
        assign c_ins_cf_use[c]     = 1'b0;
        assign c_ins_cf_tag[c]     = 6'd0;
        assign c_ins_cf_rdy[c]     = 1'b1;
        assign c_ins_cf_val[c]     = 1'b0;
        assign c_ins_spazo_use[c]  = 1'b0;
        assign c_ins_spazo_tag[c]  = 6'd0;
        assign c_ins_spazo_rdy[c]  = 1'b1;
        assign c_ins_spazo_val[c]  = 5'd0;
        assign c_ins1_cf_use[c]    = 1'b0;
        assign c_ins1_cf_tag[c]    = 6'd0;
        assign c_ins1_cf_rdy[c]    = 1'b1;
        assign c_ins1_cf_val[c]    = 1'b0;
        assign c_ins1_spazo_use[c] = 1'b0;
        assign c_ins1_spazo_tag[c] = 6'd0;
        assign c_ins1_spazo_rdy[c] = 1'b1;
        assign c_ins1_spazo_val[c] = 5'd0;
      end
      /* verilator lint_off UNUSEDSIGNAL */
      logic _unused_aux6_wb;
      always_comb begin
        _unused_aux6_wb = 1'b0;
        for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
          _unused_aux6_wb = _unused_aux6_wb ^
                            (^c_aux6_wb_valid[c]) ^
                            (^c_aux6_wb_rob_idx[c]) ^
                            (^c_aux6_wb_flags[c]) ^
                            (^c_aux6_grant_valid[c]);
        end
      end
      /* verilator lint_on UNUSEDSIGNAL */
    end
  endgenerate

  generate
    if (CORE_OMNI_EXEC_EN) begin : g_omni_exec
      logic [CORE_ROB_N-1:0]     rob_omni_guard_q;
      logic [CORE_ROB_N-1:0]     rob_omni_csum_q;
      logic [CORE_ROB_N-1:0]     rob_omni_vta0_q;
      logic [CORE_ROB_N-1:0]     rob_omni_vta1_q;
      logic [CORE_ROB_N-1:0]     rob_omni_vfix128_q;
      logic [CORE_ROB_N-1:0]     rob_omni_vfix256_q;
      logic                      omni_wb_v_q;
      mosaic_uop_pkg::wb_event_t omni_wb_ev_q;
      logic                      omni_wb_killed_c;
      logic                      omni_slot_free_c;
      logic                      omni_req_fire_c;
      logic                      omni_req_use_c1_c;
      logic                      omni_req_is_guard_c;
      logic [CORE_XLEN-1:0]      omni_req_a_c, omni_req_b_c;
      logic [CORE_IDX_W-1:0]     omni_req_ridx_c;
      logic [CORE_RGEN_W-1:0]    omni_req_rgen_c;
      logic [CORE_UOP_W-1:0]     omni_req_uop_c;
      logic [CORE_TAG_W-1:0]     omni_req_dtag_c;
      logic [CORE_IGEN_W-1:0]    omni_req_dgen_c;
      logic [CORE_XLEN-1:0]      omni_alu_res_w;
      logic                      omni_alu_tg_fail_w;
      /* verilator lint_off UNUSEDSIGNAL */
      logic                      omni_alu_zero_unused_w;
      logic                      omni_alu_cf_unused_w;
      logic [4:0]                omni_alu_spazo_unused_w;
      /* verilator lint_on UNUSEDSIGNAL */

      assign omni_wb_killed_c  = rob_flush_pulse || redirect_valid ||
                                 (br_rec_fire_c && br_rec_younger_mask_c[omni_wb_ev_q.id.rob_index]);
      assign omni_wb_valid_c   = omni_wb_v_q && !omni_wb_killed_c;
      assign omni_wb_ev_c      = omni_wb_ev_q;
      assign omni_slot_free_c  = !omni_wb_v_q || omni_wb_killed_c || omni_wb_ready_c;
      assign omni_exc_offer_c  = omni_wb_valid_c && omni_wb_ready_c && omni_wb_ev_q.exc.valid;

      assign omni_md0_cand_c   = rob_omni_guard_q[c_md_req_rob_index[0]] ||
                                 rob_omni_csum_q[c_md_req_rob_index[0]];
      assign omni_md1_cand_c   = CORE_DUAL_FPMD &&
                                 (rob_omni_guard_q[c_md_req_rob_index[CORE_CLS1_IDX]] ||
                                  rob_omni_csum_q[c_md_req_rob_index[CORE_CLS1_IDX]]);
      assign omni_md0_hit_c    = c_md_req_valid[0] && omni_md0_cand_c;
      assign omni_md1_hit_c    = CORE_DUAL_FPMD && c_md_req_valid[CORE_CLS1_IDX] && omni_md1_cand_c;
      assign omni_md0_rdy_c    = omni_slot_free_c;
      assign omni_md1_rdy_c    = omni_slot_free_c && !omni_md0_cand_c;

      assign omni_req_use_c1_c = !omni_md0_hit_c && omni_md1_hit_c;
      assign omni_req_fire_c   = (omni_md0_hit_c || omni_md1_hit_c) && omni_slot_free_c &&
                                 !rob_flush_pulse && !redirect_valid;
      assign omni_req_ridx_c   = omni_req_use_c1_c ? c_md_req_rob_index[CORE_CLS1_IDX] : c_md_req_rob_index[0];
      assign omni_req_rgen_c   = omni_req_use_c1_c ? c_md_req_rob_gen[CORE_CLS1_IDX]   : c_md_req_rob_gen[0];
      assign omni_req_uop_c    = omni_req_use_c1_c ? c_md_req_uop_index[CORE_CLS1_IDX] : c_md_req_uop_index[0];
      assign omni_req_dtag_c   = omni_req_use_c1_c ? c_md_req_dst_tag[CORE_CLS1_IDX]   : c_md_req_dst_tag[0];
      assign omni_req_dgen_c   = omni_req_use_c1_c ? c_md_req_dst_gen[CORE_CLS1_IDX]   : c_md_req_dst_gen[0];
      assign omni_req_a_c      = omni_req_use_c1_c ? c_md_req_a[CORE_CLS1_IDX]         : c_md_req_a[0];
      assign omni_req_b_c      = omni_req_use_c1_c ? c_md_req_b[CORE_CLS1_IDX]         : c_md_req_b[0];
      assign omni_req_is_guard_c = rob_omni_guard_q[omni_req_ridx_c];

      mosaic_alu #(
          .XLEN             (CORE_XLEN),
          .ENABLE_ZBC       (1'b0),
          .ENABLE_ZBKB      (1'b0),
          .ENABLE_ZBKX      (1'b0),
          .ENABLE_FLAG_TAPS (1'b0)
      ) u_omni_alu (
          .a                (omni_req_a_c),
          .b                (omni_req_b_c),
          .op               (6'd0),
          .result           (omni_alu_res_w),
          .zero             (omni_alu_zero_unused_w),
          .ext_valid_i      (1'b1),
          .ext_op_i         (omni_req_is_guard_c ? 5'd23 : 5'd24),
          .cin_i            (1'b0),
          .flag_sz_i        (2'd3),
          .tag_guard_en_i   (omni_req_is_guard_c),
          .tag_guard_mask_i (omni_req_b_c[48] ? {omni_req_b_c[31:16], 48'd0} : {48'd0, omni_req_b_c[31:16]}),
          .tag_guard_exp_i  (omni_req_b_c[48] ? {omni_req_b_c[15:0],  48'd0} : {48'd0, omni_req_b_c[15:0]}),
          .tag_guard_fail_o (omni_alu_tg_fail_w),
          .alu_cf_o         (omni_alu_cf_unused_w),
          .alu_spazo_o      (omni_alu_spazo_unused_w)
      );

      assign omni_vec_vfix128_c  = VEC_ENABLE && vec_valid_q && rob_omni_vfix128_q[vec_index_q];
      assign omni_vec_vfix256_c  = VEC_ENABLE && vec_valid_q && rob_omni_vfix256_q[vec_index_q];
      assign omni_vec_vta_ovr_c  = VEC_ENABLE && vec_valid_q &&
                                   (rob_omni_vta0_q[vec_index_q] || rob_omni_vta1_q[vec_index_q] ||
                                    rob_omni_vfix128_q[vec_index_q] || rob_omni_vfix256_q[vec_index_q]);
      assign omni_vec_vta_val_c  = VEC_ENABLE && (rob_omni_vta1_q[vec_index_q] ||
                                                  rob_omni_vfix128_q[vec_index_q] ||
                                                  rob_omni_vfix256_q[vec_index_q]);
      assign omni_vec_vta_zero_c = VEC_ENABLE && vec_valid_q &&
                                   (rob_omni_vta1_q[vec_index_q] || rob_omni_vfix128_q[vec_index_q]);

      always_ff @(posedge clk) begin : ff_omni_exec
        if (rst || rob_flush_pulse) begin
          rob_omni_guard_q       <= {CORE_ROB_N{1'b0}};
          rob_omni_guard_uexit_q <= {CORE_ROB_N{1'b0}};
          rob_omni_csum_q        <= {CORE_ROB_N{1'b0}};
          rob_omni_vta0_q        <= {CORE_ROB_N{1'b0}};
          rob_omni_vta1_q        <= {CORE_ROB_N{1'b0}};
          rob_omni_vfix128_q     <= {CORE_ROB_N{1'b0}};
          rob_omni_vfix256_q     <= {CORE_ROB_N{1'b0}};
          omni_wb_v_q            <= 1'b0;
          if (rst) begin
            omni_wb_ev_q <= '0;
            for (int unsigned ri = 0; ri < CORE_ROB_N; ri++) begin
              rob_omni_guard_tval_q[ri] <= 16'd0;
            end
          end
        end else begin
          for (int unsigned l = 0; l < CORE_RET_N; l++) begin
            if (rob_retire_ack[l]) begin
              rob_omni_guard_q[rob_head_index[l]]       <= 1'b0;
              rob_omni_guard_uexit_q[rob_head_index[l]] <= 1'b0;
              rob_omni_csum_q[rob_head_index[l]]        <= 1'b0;
              rob_omni_vta0_q[rob_head_index[l]]        <= 1'b0;
              rob_omni_vta1_q[rob_head_index[l]]        <= 1'b0;
              rob_omni_vfix128_q[rob_head_index[l]]     <= 1'b0;
              rob_omni_vfix256_q[rob_head_index[l]]     <= 1'b0;
            end
          end
          if (br_rec_fire_c) begin
            for (int unsigned ri = 0; ri < CORE_ROB_N; ri++) begin
              if (br_rec_younger_mask_c[ri]) begin
                rob_omni_guard_q[ri]       <= 1'b0;
                rob_omni_guard_uexit_q[ri] <= 1'b0;
                rob_omni_csum_q[ri]        <= 1'b0;
                rob_omni_vta0_q[ri]        <= 1'b0;
                rob_omni_vta1_q[ri]        <= 1'b0;
                rob_omni_vfix128_q[ri]     <= 1'b0;
                rob_omni_vfix256_q[ri]     <= 1'b0;
              end
            end
          end else begin
            for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
              if (desc_wr_valid[a]) begin
                logic omni_meta_v;
                omni_meta_v = (cvm_active_c || chimera_inj_en_i) &&
                              (dbuf_bits[a][31:16] == 16'h4348);
                rob_omni_guard_q[desc_wr_index[a]]       <= omni_meta_v && (dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_NONE) && dbuf_bits[a][13];
                rob_omni_guard_uexit_q[desc_wr_index[a]] <= 1'b0;
                rob_omni_csum_q[desc_wr_index[a]]        <= omni_meta_v && (dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_NONE) && dbuf_bits[a][14];
                rob_omni_vta0_q[desc_wr_index[a]]        <= omni_meta_v && dbuf_ctl[a].is_vec && !dbuf_bits[a][15] && !dbuf_bits[a][6] && !dbuf_bits[a][7];
                rob_omni_vta1_q[desc_wr_index[a]]        <= omni_meta_v && dbuf_ctl[a].is_vec &&  dbuf_bits[a][15];
                rob_omni_vfix128_q[desc_wr_index[a]]     <= omni_meta_v && dbuf_ctl[a].is_vec &&  dbuf_bits[a][6];
                rob_omni_vfix256_q[desc_wr_index[a]]     <= omni_meta_v && dbuf_ctl[a].is_vec &&  dbuf_bits[a][7];
              end
            end
          end

          if (omni_req_fire_c && !(br_rec_fire_c && br_rec_younger_mask_c[omni_req_ridx_c])) begin
            logic guard_fail_v, guard_uexit_v, has_dst_v;
            guard_fail_v                 = omni_req_is_guard_c &&
                                           (omni_alu_tg_fail_w || (omni_alu_res_w[63:48] == 16'hDEAD));
            guard_uexit_v                = guard_fail_v && uexit_hw_en_c;
            has_dst_v                    = !omni_req_is_guard_c && (omni_req_dtag_c != {CORE_TAG_W{1'b0}});
            if (guard_uexit_v) begin
              rob_omni_guard_uexit_q[omni_req_ridx_c] <= 1'b1;
              rob_omni_guard_tval_q[omni_req_ridx_c]  <= omni_alu_res_w[15:0];
            end
            omni_wb_v_q                  <= 1'b1;
            omni_wb_ev_q                 <= '0;
            omni_wb_ev_q.id.hart         <= CORE_HART_ID;
            omni_wb_ev_q.id.rob_index    <= omni_req_ridx_c;
            omni_wb_ev_q.id.rob_gen      <= omni_req_rgen_c;
            omni_wb_ev_q.id.uop_index    <= omni_req_uop_c;
            omni_wb_ev_q.dst.tag         <= has_dst_v ? omni_req_dtag_c : {CORE_TAG_W{1'b0}};
            omni_wb_ev_q.dst.gen         <= {{(CORE_PGEN_W - CORE_IGEN_W){1'b0}}, omni_req_dgen_c};
            omni_wb_ev_q.dst.x0          <= !has_dst_v;
            omni_wb_ev_q.value_valid     <= has_dst_v;
            omni_wb_ev_q.value           <= has_dst_v ? omni_alu_res_w : {CORE_XLEN{1'b0}};
            omni_wb_ev_q.exc.valid       <= guard_fail_v && !guard_uexit_v;
            omni_wb_ev_q.exc.cause       <= (guard_fail_v && !guard_uexit_v)
                                          ? (csr_v ? mosaic_pkg::EXC_VIRTUAL_INSN : mosaic_pkg::EXC_ILLEGAL_INSN)
                                          : {CORE_XLEN{1'b0}};
            omni_wb_ev_q.exc.tval        <= (guard_fail_v && !guard_uexit_v) ? {48'd0, omni_alu_res_w[15:0]} : {CORE_XLEN{1'b0}};
          end else if (omni_wb_killed_c || (omni_wb_valid_c && omni_wb_ready_c)) begin
            omni_wb_v_q <= 1'b0;
          end
        end
      end
    end else begin : g_no_omni_exec
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_omni_wb_ready_c;
      assign unused_omni_wb_ready_c = omni_wb_ready_c;
      /* verilator lint_on UNUSEDSIGNAL */
      assign omni_md0_cand_c     = 1'b0;
      assign omni_md1_cand_c     = 1'b0;
      assign omni_md0_hit_c      = 1'b0;
      assign omni_md1_hit_c      = 1'b0;
      assign omni_md0_rdy_c      = 1'b0;
      assign omni_md1_rdy_c      = 1'b0;
      assign omni_wb_valid_c     = 1'b0;
      assign omni_wb_ev_c        = '0;
      assign omni_exc_offer_c    = 1'b0;
      assign omni_vec_vta_ovr_c  = 1'b0;
      assign omni_vec_vta_val_c  = 1'b0;
      assign omni_vec_vta_zero_c = 1'b0;
      assign omni_vec_vfix128_c     = 1'b0;
      assign omni_vec_vfix256_c     = 1'b0;
      assign rob_omni_guard_uexit_q = {CORE_ROB_N{1'b0}};
      for (genvar ri = 0; ri < CORE_ROB_N; ri++) begin : g_no_omni_gtval
        assign rob_omni_guard_tval_q[ri] = 16'd0;
      end
    end
  endgenerate


  /* verilator lint_on PINCONNECTEMPTY */
  /* verilator lint_on UNUSEDPARAM */
endmodule : mosaic_core_uvrf_aux_omni

`default_nettype wire
