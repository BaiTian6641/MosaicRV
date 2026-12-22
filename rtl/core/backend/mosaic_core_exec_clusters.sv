// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_core_exec_clusters -- Execution Clusters, Dual-Backend Pod Donor Ring & Shared MUL/DIV + FP Units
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

module mosaic_core_exec_clusters
  import mosaic_core_internal_pkg::*;
#(
    parameter int unsigned           HART_ID = 1,
    parameter bit                    VEC_ENABLE = 1'b0,
    parameter bit                    ICG_EN = 1'b0,
    parameter bit                    ENABLE_W22_CSRS = 1'b0,
    parameter int unsigned           CORE_NUM_THREADS = 1,
    parameter bit                    POD_DONOR_CAPABLE = 1'b0,
    parameter bit                    ENABLE_TMA_PMU = 1'b0,
    parameter int unsigned           POD_STEER_MODE = 1,
    parameter int unsigned           POD_STEER_BIAS = 1,
    parameter bit                    W27_POD_REMOTE_ALU_EN = 1'b0,
    parameter bit                    POD_F2_LEAN = 1'b0,
    parameter bit                    CORE_UVRF_EN = 1'b0,
    parameter bit                    CORE_DUAL_FLAGS_EN = 1'b0
) (
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]                       aux6_iq_rdy_mask_c,
    input  logic                              br_rec_fire_c,
    input  logic [CORE_OCC_W-1:0]             br_rec_keep_cnt_c,
    input  logic [CORE_ROB_N-1:0]             br_rec_younger_mask_c,
    input  logic [CORE_ALU_PER_CLU-1:0]       c_aux6_rd_en [0:CORE_CLUSTERS-1],
    input  logic [CORE_ALU_PER_CLU-1:0]       c_aux6_rd_ready [0:CORE_CLUSTERS-1],
    input  logic [CORE_ALU_PER_CLU*6-1:0]     c_aux6_rd_val [0:CORE_CLUSTERS-1],
    input  logic [CORE_IGEN_W-1:0]            c_dst_gen [0:CORE_CLUSTERS-1],
    input  logic [CORE_TAG_W-1:0]             c_dst_tag [0:CORE_CLUSTERS-1],
    input  logic                              c_fus_wb1_ready [0:CORE_CLUSTERS-1],
    input  logic                              c_fus_wb_ready [0:CORE_CLUSTERS-1],
    input  logic [5:0]                        c_ins1_aux6_tag [0:CORE_CLUSTERS-1],
    input  logic                              c_ins1_aux6_use [0:CORE_CLUSTERS-1],
    input  logic                              c_ins1_cf_rdy [0:CORE_CLUSTERS-1],
    input  logic [5:0]                        c_ins1_cf_tag [0:CORE_CLUSTERS-1],
    input  logic                              c_ins1_cf_use [0:CORE_CLUSTERS-1],
    input  logic                              c_ins1_cf_val [0:CORE_CLUSTERS-1],
    input  logic [CORE_IGEN_W-1:0]            c_ins1_dst_gen [0:CORE_CLUSTERS-1],
    input  logic [CORE_TAG_W-1:0]             c_ins1_dst_tag [0:CORE_CLUSTERS-1],
    input  logic [CORE_XLEN-1:0]              c_ins1_imm [0:CORE_CLUSTERS-1],
    input  logic [CORE_CLUSTERS-1:0]          c_ins1_is_elim_c,
    input  mosaic_uop_pkg::uop_meta_t         c_ins1_meta [0:CORE_CLUSTERS-1],
    input  logic [CORE_IGEN_W-1:0]            c_ins1_s1_gen [0:CORE_CLUSTERS-1],
    input  logic                              c_ins1_s1_rdy [0:CORE_CLUSTERS-1],
    input  logic [CORE_TAG_W-1:0]             c_ins1_s1_tag [0:CORE_CLUSTERS-1],
    input  logic [CORE_XLEN-1:0]              c_ins1_s1_val [0:CORE_CLUSTERS-1],
    input  logic [CORE_IGEN_W-1:0]            c_ins1_s2_gen [0:CORE_CLUSTERS-1],
    input  logic                              c_ins1_s2_rdy [0:CORE_CLUSTERS-1],
    input  logic [CORE_TAG_W-1:0]             c_ins1_s2_tag [0:CORE_CLUSTERS-1],
    input  logic [CORE_XLEN-1:0]              c_ins1_s2_val [0:CORE_CLUSTERS-1],
    input  logic [CORE_IGEN_W-1:0]            c_ins1_s3_gen [0:CORE_CLUSTERS-1],
    input  logic                              c_ins1_s3_rdy [0:CORE_CLUSTERS-1],
    input  logic [CORE_TAG_W-1:0]             c_ins1_s3_tag [0:CORE_CLUSTERS-1],
    input  logic [CORE_XLEN-1:0]              c_ins1_s3_val [0:CORE_CLUSTERS-1],
    input  logic                              c_ins1_spazo_rdy [0:CORE_CLUSTERS-1],
    input  logic [5:0]                        c_ins1_spazo_tag [0:CORE_CLUSTERS-1],
    input  logic                              c_ins1_spazo_use [0:CORE_CLUSTERS-1],
    input  logic [4:0]                        c_ins1_spazo_val [0:CORE_CLUSTERS-1],
    input  logic [CORE_UOP_ID_W-1:0]          c_ins1_uop [0:CORE_CLUSTERS-1],
    input  logic                              c_ins1_valid [0:CORE_CLUSTERS-1],
    input  logic [5:0]                        c_ins_aux6_tag [0:CORE_CLUSTERS-1],
    input  logic                              c_ins_aux6_use [0:CORE_CLUSTERS-1],
    input  logic                              c_ins_cf_rdy [0:CORE_CLUSTERS-1],
    input  logic [5:0]                        c_ins_cf_tag [0:CORE_CLUSTERS-1],
    input  logic                              c_ins_cf_use [0:CORE_CLUSTERS-1],
    input  logic                              c_ins_cf_val [0:CORE_CLUSTERS-1],
    input  logic [CORE_XLEN-1:0]              c_ins_imm [0:CORE_CLUSTERS-1],
    input  logic [CORE_CLUSTERS-1:0]          c_ins_is_elim_c,
    input  mosaic_uop_pkg::uop_meta_t         c_ins_meta [0:CORE_CLUSTERS-1],
    input  logic                              c_ins_spazo_rdy [0:CORE_CLUSTERS-1],
    input  logic [5:0]                        c_ins_spazo_tag [0:CORE_CLUSTERS-1],
    input  logic                              c_ins_spazo_use [0:CORE_CLUSTERS-1],
    input  logic [4:0]                        c_ins_spazo_val [0:CORE_CLUSTERS-1],
    input  logic [CORE_UOP_ID_W-1:0]          c_ins_uop [0:CORE_CLUSTERS-1],
    input  logic                              c_ins_valid [0:CORE_CLUSTERS-1],
    input  logic [CORE_IGEN_W-1:0]            c_s1_gen [0:CORE_CLUSTERS-1],
    input  logic                              c_s1_rdy [0:CORE_CLUSTERS-1],
    input  logic [CORE_TAG_W-1:0]             c_s1_tag [0:CORE_CLUSTERS-1],
    input  logic [CORE_XLEN-1:0]              c_s1_val [0:CORE_CLUSTERS-1],
    input  logic [CORE_IGEN_W-1:0]            c_s2_gen [0:CORE_CLUSTERS-1],
    input  logic                              c_s2_rdy [0:CORE_CLUSTERS-1],
    input  logic [CORE_TAG_W-1:0]             c_s2_tag [0:CORE_CLUSTERS-1],
    input  logic [CORE_XLEN-1:0]              c_s2_val [0:CORE_CLUSTERS-1],
    input  logic [CORE_IGEN_W-1:0]            c_s3_gen [0:CORE_CLUSTERS-1],
    input  logic                              c_s3_rdy [0:CORE_CLUSTERS-1],
    input  logic [CORE_TAG_W-1:0]             c_s3_tag [0:CORE_CLUSTERS-1],
    input  logic [CORE_XLEN-1:0]              c_s3_val [0:CORE_CLUSTERS-1],
    input  logic                              c_wb1_ready [0:CORE_CLUSTERS-1],
    input  logic                              c_wb_ready [0:CORE_CLUSTERS-1],
    input  logic                              cas_q_hi_wb_pend_q,
    input  logic                              clk,
    input  logic                              cluster_flush_pulse,
    input  logic                              cvm_active_c,
    input  logic                              cvm_overlay_fp_vec_c,
    input  mosaic_pkg::decode_ctl_t           dbuf_ctl [0:CORE_ALLOC_N-1],
    input  mosaic_pkg::decode_ctl_t           dbuf_ctl_disp [0:CORE_ALLOC_N-1],
    input  logic                              dc_miss_p,
    input  logic [CORE_IDX_W-1:0]             desc_wr_index [0:CORE_ALLOC_N-1],
    input  logic                              desc_wr_valid [0:CORE_ALLOC_N-1],
    input  logic [23:0]                       df_wb_cf_tag_c,
    input  logic [3:0]                        df_wb_cf_val_c,
    input  logic [3:0]                        df_wb_cf_valid_c,
    input  logic [23:0]                       df_wb_spazo_tag_c,
    input  logic [19:0]                       df_wb_spazo_val_c,
    input  logic [3:0]                        df_wb_spazo_valid_c,
    input  logic [CORE_IGEN_W-1:0]            disp_mem2_data_gen,
    input  logic [CORE_TAG_W-1:0]             disp_mem2_data_tag,
    input  logic                              disp_mem2_data_valid,
    input  logic [CORE_TAG_W-1:0]             disp_mem2_dst_tag,
    input  logic [CORE_UOP_ID_W-1:0]          disp_mem2_id,
    input  logic                              disp_mem2_is_fp,
    input  logic                              disp_mem2_is_store,
    input  logic                              disp_mem2_ready,
    input  logic [2:0]                        disp_mem2_size,
    input  logic                              disp_mem2_valid,
    input  logic [CORE_IGEN_W-1:0]            disp_mem3_data_gen,
    input  logic [CORE_TAG_W-1:0]             disp_mem3_data_tag,
    input  logic                              disp_mem3_data_valid,
    input  logic [CORE_TAG_W-1:0]             disp_mem3_dst_tag,
    input  logic [CORE_UOP_ID_W-1:0]          disp_mem3_id,
    input  logic                              disp_mem3_is_fp,
    input  logic                              disp_mem3_is_store,
    input  logic                              disp_mem3_ready,
    input  logic [2:0]                        disp_mem3_size,
    input  logic                              disp_mem3_valid,
    input  logic [CORE_IGEN_W-1:0]            disp_mem_data_gen,
    input  logic [CORE_TAG_W-1:0]             disp_mem_data_tag,
    input  logic                              disp_mem_data_valid,
    input  logic [CORE_TAG_W-1:0]             disp_mem_dst_tag,
    input  logic [CORE_UOP_ID_W-1:0]          disp_mem_id,
    input  logic                              disp_mem_is_fp,
    input  logic                              disp_mem_is_store,
    input  logic                              disp_mem_ready,
    input  logic [2:0]                        disp_mem_size,
    input  logic                              disp_mem_valid,
    input  logic                              eff_chimera_inj_en_c,
    input  mosaic_uop_pkg::wb_event_t         ext_borrow_wb_ev_i,
    input  logic                              ext_borrow_wb_valid_i,
    input  logic                              fab_dyn_bp,
    input  logic                              fe_bpu_en_i,
    input  logic                              fe_fast_fetch_en_i,
    input  logic [CORE_RET_N-1:0]             fp_merge_valid,
    input  logic [4:0]                        lane_quota,
    input  mosaic_uop_pkg::wb_event_t         lq2_wb_ev,
    input  logic                              lq2_wb_uv_blk_c,
    input  logic [CORE_IGEN_W-1:0]            lq_result2_dst_gen,
    input  logic [CORE_TAG_W-1:0]             lq_result2_dst_tag,
    input  logic                              lq_result2_dst_x0,
    input  logic                              lq_result2_fault,
    input  logic                              lq_result2_valid,
    input  logic [CORE_IGEN_W-1:0]            lq_result_dst_gen,
    input  logic [CORE_TAG_W-1:0]             lq_result_dst_tag,
    input  logic                              lq_result_dst_x0,
    input  logic                              lq_result_fault,
    input  logic                              lq_result_valid,
    input  mosaic_uop_pkg::wb_event_t         lq_wb_ev,
    input  logic                              lq_wb_uv_blk_c,
    input  logic                              md1_wb2_ready,
    input  mosaic_uop_pkg::wb_event_t         md_wb2_mux_ev,
    input  logic                              md_wb2_mux_valid,
    input  logic                              md_wb2_ready,
    input  logic [2:0]                        o_csr_frm,
    input  logic                              omni_md0_cand_c,
    input  logic                              omni_md0_hit_c,
    input  logic                              omni_md0_rdy_c,
    input  logic                              omni_md1_cand_c,
    input  logic                              omni_md1_hit_c,
    input  logic                              omni_md1_rdy_c,
    input  mosaic_uop_pkg::wb_event_t         omni_wb_ev_c,
    input  logic                              omni_wb_valid_c,
    input  logic                              pod_donor_exit_flush_i,
    input  logic [MC_POD_HALF_CLU*8-1:0]      pod_donor_m_iq_cnt_i,
    input  logic                              pod_donor_m_md_ready_i,
    input  logic [MC_POD_HALF_CLU*MC_POD_REDIR_PAY_W-1:0] pod_donor_m_redir_pay_i,
    input  logic [MC_POD_HALF_CLU-1:0]        pod_donor_m_redir_valid_i,
    input  logic [MC_POD_HALF_CLU-1:0]        pod_donor_m_room0_i,
    input  logic [MC_POD_HALF_CLU-1:0]        pod_donor_m_room1_i,
    input  logic [MC_POD_WB_CHS*CORE_WB_EV_W-1:0] pod_donor_m_wb_ev_i,
    input  logic [MC_POD_WB_CHS-1:0]          pod_donor_m_wb_valid_i,
    input  logic                              pod_donor_master_en_i,
    input  logic                              pod_donor_w_flush_i,
    input  logic [MC_POD_HALF_CLU*MC_POD_INS_PAY_W-1:0] pod_donor_w_ins0_pay_i,
    input  logic [MC_POD_HALF_CLU-1:0]        pod_donor_w_ins0_valid_i,
    input  logic [MC_POD_HALF_CLU*MC_POD_INS_PAY_W-1:0] pod_donor_w_ins1_pay_i,
    input  logic [MC_POD_HALF_CLU-1:0]        pod_donor_w_ins1_valid_i,
    input  logic [MC_POD_MD_PAY_W-1:0]        pod_donor_w_md_pay_i,
    input  logic                              pod_donor_w_md_valid_i,
    input  logic                              pod_donor_w_md_wb_ready_i,
    input  logic [CORE_IDX_W-1:0]             pod_donor_w_pflush_head_i,
    input  logic [CORE_OCC_W-1:0]             pod_donor_w_pflush_keep_i,
    input  logic                              pod_donor_w_pflush_v_i,
    input  logic [MC_POD_HALF_CLU-1:0]        pod_donor_w_redir_ready_i,
    input  logic [MC_POD_WB_CHS-1:0]          pod_donor_w_wb_ready_i,
    input  logic [MC_POD_WU_SLOTS*MC_POD_WU_PAY_W-1:0] pod_donor_w_wu_pay_i,
    input  logic [MC_POD_WU_SLOTS-1:0]        pod_donor_w_wu_valid_i,
    input  logic                              pod_donor_worker_en_i,
    input  logic                              port2_ready,
    input  logic                              port2b_ready,
    input  logic                              recovering,
    input  logic [CORE_CLUSTERS-1:0]          redir_ack_vec,
    input  logic                              redirect_valid,
    input  logic                              ren_alloc_is_fp [0:CORE_ALLOC_N-1],
    input  logic                              ren_alloc_is_x0 [0:CORE_ALLOC_N-1],
    input  logic                              ren_alloc_new_valid [0:CORE_ALLOC_N-1],
    input  logic [CORE_TAG_W-1:0]             ren_new_tag_disp [0:CORE_ALLOC_N-1],
    input  logic                              ren_rs_is_fp [0:3*CORE_ALLOC_N-1],
    input  logic                              ren_rs_is_x0 [0:3*CORE_ALLOC_N-1],
    input  logic [CORE_TAG_W-1:0]             ren_rs_tag [0:3*CORE_ALLOC_N-1],
    input  logic [CORE_RGEN_W-1:0]            rob_alloc_gen [0:CORE_ALLOC_N-1],
    input  logic                              rob_alloc_ok [0:CORE_ALLOC_N-1],
    input  logic                              rob_alloc_valid [0:CORE_ALLOC_N-1],
    input  logic                              rob_flush_pulse,
    input  logic [7:0]                        rob_fp80_meta_q [0:CORE_ROB_N-1],
    input  logic [CORE_UVRF_TAG_W-1:0]        rob_fp_src1_ptag_q [0:CORE_ROB_N-1],
    input  logic [CORE_UVRF_TAG_W-1:0]        rob_fp_src2_ptag_q [0:CORE_ROB_N-1],
    input  logic [CORE_UVRF_TAG_W-1:0]        rob_fp_src3_ptag_q [0:CORE_ROB_N-1],
    input  logic [CORE_IDX_W-1:0]             rob_head_index [0:CORE_RET_N-1],
    input  logic [CORE_OCC_W-1:0]             rob_occupied,
    input  logic                              rob_retire_ack [0:CORE_RET_N-1],
    input  logic                              rst,
    input  logic                              trap_decision,
    input  logic [15:0]                       uv_rd0_hi16_w,
    input  logic                              uv_rd0_pend_q,
    input  logic [CORE_UVRF_TAG_W-1:0]        uv_rd0_ptag_q,
    input  logic                              uv_rd0_rsp_valid_w,
    input  logic [15:0]                       uv_tag_hi16_q [0:CORE_UVRF_ENTRIES-1],
    input  logic [1:0]                        uv_tag_upper_mode_q [0:CORE_UVRF_ENTRIES-1],
    input  logic [CORE_UVRF_ENTRIES-1:0]      uv_tag_zero32_q,
    input  logic                              uv_v31_part_en_c,
    input  logic                              uv_wbq_full_c,
    input  logic [63:0]                       vec_alu_acc,
    input  logic [7:0]                        vec_alu_cur,
    input  logic                              vec_alu_sat,
    input  logic [31:0]                       vec_alu_src_rd_ctr,
    input  logic [7:0]                        vec_alu_trace_elem,
    input  logic [15:0]                       vec_cfg_gen,
    input  logic                              vec_chain_done,
    input  logic                              vec_chain_fault,
    input  logic [6:0]                        vec_chain_fault_elem,
    input  logic [CORE_RGEN_W-1:0]            vec_chain_gen,
    input  logic                              vec_chain_p_alloc_ready,
    input  logic [CORE_VEC_SLOTS-1:0]         vec_chain_p_wr_accept,
    input  logic [15:0]                       vec_chain_pkt_accept_ctr,
    input  logic [15:0]                       vec_chain_pkt_refuse_ctr,
    input  logic                              vec_chain_valid,
    input  logic [4:0]                        vec_chain_vd,
    input  logic                              vec_csr_commit,
    input  logic                              vec_csr_ready,
    input  logic                              vec_desc_accepting,
    input  logic [15:0]                       vec_desc_alloc_ctr,
    input  logic                              vec_desc_cfg_legal,
    input  logic [7:0]                        vec_desc_elem_count,
    input  logic [7:0]                        vec_desc_elems_done,
    input  logic [3:0]                        vec_desc_fault_code_out,
    input  logic [6:0]                        vec_desc_fault_elem_out,
    input  logic                              vec_desc_fault_valid_out,
    input  logic signed [3:0]                 vec_desc_lmul_exp,
    input  logic [3:0]                        vec_desc_reason,
    input  logic [15:0]                       vec_desc_release_ctr,
    input  logic [7:0]                        vec_desc_rob_entries_used,
    input  logic [CORE_RGEN_W-1:0]            vec_desc_rob_gen,
    input  logic [CORE_IDX_W-1:0]             vec_desc_rob_index,
    input  logic [2:0]                        vec_desc_sew_log2,
    input  logic [CORE_UOP_W-1:0]             vec_desc_uop_index,
    input  logic [4:0]                        vec_desc_vd_out,
    input  logic [7:0]                        vec_desc_vl,
    input  logic [6:0]                        vec_desc_vstart,
    input  logic                              vec_desc_vtype_legal,
    input  logic [31:0]                       vec_elem_ctr,
    input  logic [31:0]                       vec_fault_ctr,
    input  logic [31:0]                       vec_lsu_req_ctr,
    input  logic [31:0]                       vec_macro_ctr,
    input  logic [3:0]                        vec_mem_req_size,
    input  logic [31:0]                       vec_retire_ctr,
    input  logic                              vec_rst_complete,
    input  logic [7:0]                        vec_rst_elems_committed,
    input  logic                              vec_rst_fof_trim,
    input  logic                              vec_rst_prefix_agree,
    input  logic                              vec_rst_restart_ready,
    input  logic [6:0]                        vec_rst_restart_vstart,
    input  logic                              vec_rst_retire_ok,
    input  logic [7:0]                        vec_rst_vl_new,
    input  logic                              vec_rst_vl_write,
    input  logic [31:0]                       vec_trap_ctr,
    input  logic [63:0]                       vec_vcsr,
    input  logic                              vec_vill,
    input  logic [63:0]                       vec_vl,
    input  logic [63:0]                       vec_vlenb,
    input  logic [63:0]                       vec_vlmax,
    input  logic [31:0]                       vec_vrf_banks,
    input  logic [31:0]                       vec_vrf_rd_bad_ctr,
    input  logic [31:0]                       vec_vrf_rd_gnt_ctr,
    input  logic [31:0]                       vec_vrf_rows,
    input  logic [31:0]                       vec_vrf_wr_gnt_ctr,
    input  logic [63:0]                       vec_vstart,
    input  logic [63:0]                       vec_vtype,
    input  logic [CORE_VEC_VL_W-1:0]          vec_w_alu_elems,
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
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [31:0]                       c_alu_ctr [0:CORE_CLUSTERS-1],
    output logic [CORE_ALU_PER_CLU-1:0]       c_aux6_grant_valid [0:CORE_CLUSTERS-1],
    output logic [CORE_ALU_PER_CLU*6-1:0]     c_aux6_wb_flags [0:CORE_CLUSTERS-1],
    output logic [CORE_ALU_PER_CLU*CORE_IDX_W-1:0] c_aux6_wb_rob_idx [0:CORE_CLUSTERS-1],
    output logic [CORE_ALU_PER_CLU-1:0]       c_aux6_wb_valid [0:CORE_CLUSTERS-1],
    output logic [31:0]                       c_bp_captured [0:CORE_CLUSTERS-1],
    output logic [31:0]                       c_bp_flush [0:CORE_CLUSTERS-1],
    output logic [31:0]                       c_bp_unauth [0:CORE_CLUSTERS-1],
    output logic [31:0]                       c_br_ctr [0:CORE_CLUSTERS-1],
    output logic [31:0]                       c_count [0:CORE_CLUSTERS-1],
    output logic [31:0]                       c_count_disp [0:CORE_CLUSTERS-1],
    output logic                              c_flush_busy [0:CORE_CLUSTERS-1],
    output mosaic_uop_pkg::wb_event_t         c_fus_wb1_ev [0:CORE_CLUSTERS-1],
    output logic                              c_fus_wb1_valid [0:CORE_CLUSTERS-1],
    output mosaic_uop_pkg::wb_event_t         c_fus_wb_ev [0:CORE_CLUSTERS-1],
    output logic                              c_fus_wb_valid [0:CORE_CLUSTERS-1],
    output logic [31:0]                       c_grant_total [0:CORE_CLUSTERS-1],
    output logic [CORE_UOP_ID_W-1:0]          c_grant_uop [0:CORE_CLUSTERS-1],
    output logic                              c_grant_valid [0:CORE_CLUSTERS-1],
    output logic                              c_ins1_ready [0:CORE_CLUSTERS-1],
    output logic                              c_ins_ready [0:CORE_CLUSTERS-1],
    output logic [31:0]                       c_ins_total [0:CORE_CLUSTERS-1],
    output logic [31:0]                       c_kill_total [0:CORE_CLUSTERS-1],
    output logic [CORE_XLEN-1:0]              c_md_req_a [0:CORE_CLUSTERS-1],
    output logic [CORE_XLEN-1:0]              c_md_req_b [0:CORE_CLUSTERS-1],
    output logic [CORE_IGEN_W-1:0]            c_md_req_dst_gen [0:CORE_CLUSTERS-1],
    output logic [CORE_TAG_W-1:0]             c_md_req_dst_tag [0:CORE_CLUSTERS-1],
    output logic [CORE_RGEN_W-1:0]            c_md_req_rob_gen [0:CORE_CLUSTERS-1],
    output logic [CORE_IDX_W-1:0]             c_md_req_rob_index [0:CORE_CLUSTERS-1],
    output logic [CORE_UOP_W-1:0]             c_md_req_uop_index [0:CORE_CLUSTERS-1],
    output logic                              c_md_req_valid [0:CORE_CLUSTERS-1],
    output logic [CORE_RGEN_W-1:0]            c_redir_gen [0:CORE_CLUSTERS-1],
    output logic [CORE_IDX_W-1:0]             c_redir_idx [0:CORE_CLUSTERS-1],
    output logic [CORE_XLEN-1:0]              c_redir_pc [0:CORE_CLUSTERS-1],
    output logic                              c_redir_taken [0:CORE_CLUSTERS-1],
    output logic                              c_redir_valid [0:CORE_CLUSTERS-1],
    output mosaic_uop_pkg::wb_event_t         c_wb1_ev [0:CORE_CLUSTERS-1],
    output logic                              c_wb1_valid [0:CORE_CLUSTERS-1],
    output mosaic_uop_pkg::wb_event_t         c_wb_ev [0:CORE_CLUSTERS-1],
    output logic                              c_wb_valid [0:CORE_CLUSTERS-1],
    output logic [31:0]                       c_wu2_matched [0:CORE_CLUSTERS-1],
    output logic [CORE_EWU_N*CORE_IGEN_W-1:0] core_wux_gen,
    output logic [CORE_EWU_N*CORE_TAG_W-1:0]  core_wux_tag,
    output logic [CORE_EWU_N*CORE_XLEN-1:0]   core_wux_val,
    output logic [CORE_EWU_N-1:0]             core_wux_valid,
    output logic [CORE_IGEN_W-1:0]            early_wu_c0_gen_c,
    output logic [CORE_TAG_W-1:0]             early_wu_c0_tag_c,
    output logic                              early_wu_c0_v_c,
    output logic [CORE_XLEN-1:0]              early_wu_c0_val_c,
    output logic [CORE_IGEN_W-1:0]            early_wu_c1_gen_c,
    output logic [CORE_TAG_W-1:0]             early_wu_c1_tag_c,
    output logic                              early_wu_c1_v_c,
    output logic [CORE_XLEN-1:0]              early_wu_c1_val_c,
    output logic [CORE_IGEN_W-1:0]            early_wu_lq_gen_c,
    output logic [CORE_TAG_W-1:0]             early_wu_lq_tag_c,
    output logic                              early_wu_lq_v_c,
    output logic [CORE_XLEN-1:0]              early_wu_lq_val_c,
    output logic                              ext_borrow_wb_ready_o,
    output logic                              fp0_unit_busy,
    output logic                              fp1_unit_busy,
    output mosaic_uop_pkg::wb_event_t         fp1_wb_ev,
    output logic [4:0]                        fp1_wb_fflags,
    output logic [15:0]                       fp1_wb_hi16_w,
    output logic                              fp1_wb_is_fp80_w,
    output logic                              fp1_wb_is_int_borrow_w,
    output logic                              fp1_wb_ready,
    output logic                              fp1_wb_valid,
    output logic                              fp_dst_mem [0:CORE_ROB_N-1],
    output logic [4:0]                        fp_flag_mem [0:CORE_ROB_N-1],
    output logic [CORE_ROB_N-1:0]             fp_flag_v_mem,
    output logic [31:0]                       fp_int_borrow_ctr_q,
    output logic [1:0]                        fp_load_box_mem [0:CORE_ROB_N-1],
    output logic                              fp_req_ready,
    output logic                              fp_state_dep_mem [0:CORE_ROB_N-1],
    output logic                              fp_state_wr_mem [0:CORE_ROB_N-1],
    output mosaic_uop_pkg::wb_event_t         fp_wb_ev,
    output logic [4:0]                        fp_wb_fflags,
    output logic [15:0]                       fp_wb_hi16_w,
    output logic                              fp_wb_is_fp80_w,
    output logic                              fp_wb_is_int_borrow_w,
    output logic                              fp_wb_ready,
    output logic                              fp_wb_valid,
    output logic                              h_exec_mem [0:CORE_ROB_N-1],
    output logic                              h_guest_mem [0:CORE_ROB_N-1],
    output logic                              md0_unit_busy,
    output logic                              md1_unit_busy,
    output mosaic_uop_pkg::wb_event_t         md1_wb2_ev,
    output logic                              md1_wb2_valid,
    output logic [31:0]                       md_ctr,
    output logic                              md_req_ready,
    output mosaic_uop_pkg::wb_event_t         md_wb2_ev,
    output logic                              md_wb2_valid,
    output logic [31:0]                       o_fp_commit_ctr,
    output logic [31:0]                       o_fp_flags_ctr,
    output logic [31:0]                       o_fp_issue_ctr,
    output logic [31:0]                       o_fp_merge_ctr,
    output logic [63:0]                       o_vec_alu_acc,
    output logic [31:0]                       o_vec_alu_elems,
    output logic [31:0]                       o_vec_alu_src_rd_ctr,
    output logic [31:0]                       o_vec_chain_accept_ctr,
    output logic [31:0]                       o_vec_chain_refuse_ctr,
    output logic [63:0]                       o_vec_dbg0,
    output logic [63:0]                       o_vec_dbg1,
    output logic [63:0]                       o_vec_dbg2,
    output logic [31:0]                       o_vec_desc_alloc_ctr,
    output logic [31:0]                       o_vec_desc_release_ctr,
    output logic [31:0]                       o_vec_elem_ctr,
    output logic [31:0]                       o_vec_fault_ctr,
    output logic [31:0]                       o_vec_lsu_req_ctr,
    output logic [31:0]                       o_vec_macro_ctr,
    output logic [31:0]                       o_vec_retire_ctr,
    output logic [31:0]                       o_vec_trap_ctr,
    output logic [63:0]                       o_vec_vcsr,
    output logic                              o_vec_vill,
    output logic [63:0]                       o_vec_vl,
    output logic [63:0]                       o_vec_vlenb,
    output logic [63:0]                       o_vec_vlmax,
    output logic [31:0]                       o_vec_vrf_bad_ctr,
    output logic [31:0]                       o_vec_vrf_banks,
    output logic [31:0]                       o_vec_vrf_rd_ctr,
    output logic [31:0]                       o_vec_vrf_rows,
    output logic [31:0]                       o_vec_vrf_wr_ctr,
    output logic [63:0]                       o_vec_vstart,
    output logic [63:0]                       o_vec_vtype,
    output logic                              omni_wb_ready_c,
    output logic [3:0]                        pod_donor_local_exec_inc_o,
    output logic [3:0]                        pod_donor_local_issue_inc_o,
    output logic [3:0]                        pod_donor_local_wb_inc_o,
    output logic                              pod_donor_m_flush_o,
    output logic [MC_POD_HALF_CLU*MC_POD_INS_PAY_W-1:0] pod_donor_m_ins0_pay_o,
    output logic [MC_POD_HALF_CLU-1:0]        pod_donor_m_ins0_valid_o,
    output logic [MC_POD_HALF_CLU*MC_POD_INS_PAY_W-1:0] pod_donor_m_ins1_pay_o,
    output logic [MC_POD_HALF_CLU-1:0]        pod_donor_m_ins1_valid_o,
    output logic [MC_POD_MD_PAY_W-1:0]        pod_donor_m_md_pay_o,
    output logic                              pod_donor_m_md_valid_o,
    output logic [CORE_IDX_W-1:0]             pod_donor_m_pflush_head_o,
    output logic [CORE_OCC_W-1:0]             pod_donor_m_pflush_keep_o,
    output logic                              pod_donor_m_pflush_v_o,
    output logic [MC_POD_HALF_CLU-1:0]        pod_donor_m_redir_ack_o,
    output logic [MC_POD_WB_CHS-1:0]          pod_donor_m_wb_ready_o,
    output logic [MC_POD_WU_SLOTS*MC_POD_WU_PAY_W-1:0] pod_donor_m_wu_pay_o,
    output logic [MC_POD_WU_SLOTS-1:0]        pod_donor_m_wu_valid_o,
    output logic [MC_POD_HALF_CLU-1:0]        pod_donor_w_flush_busy_o,
    output logic [MC_POD_HALF_CLU*8-1:0]      pod_donor_w_iq_cnt_o,
    output logic                              pod_donor_w_md_ready_o,
    output mosaic_uop_pkg::wb_event_t         pod_donor_w_md_wb_ev_o,
    output logic                              pod_donor_w_md_wb_valid_o,
    output logic [MC_POD_HALF_CLU*MC_POD_REDIR_PAY_W-1:0] pod_donor_w_redir_pay_o,
    output logic [MC_POD_HALF_CLU-1:0]        pod_donor_w_redir_valid_o,
    output logic [MC_POD_WB_CHS*CORE_WB_EV_W-1:0] pod_donor_w_wb_ev_o,
    output logic [MC_POD_WB_CHS-1:0]          pod_donor_w_wb_valid_o,
    output logic                              pod_donor_worker_busy_o,
    output logic [3:0]                        pod_donor_worker_exec_inc_o,
    output mosaic_uop_pkg::wb_event_t         port2_ev,
    output logic                              port2_valid,
    output mosaic_uop_pkg::wb_event_t         port2b_ev,
    output logic                              port2b_valid,
    output logic [CORE_CLUSTERS-1:0][CORE_RGEN_W-1:0] redir_req_gen_p,
    output logic [CORE_CLUSTERS-1:0][CORE_IDX_W-1:0] redir_req_idx_p,
    output logic [CORE_CLUSTERS-1:0][CORE_XLEN-1:0] redir_req_pc_p,
    output logic [CORE_CLUSTERS-1:0]          redir_req_taken_p,
    output logic [CORE_CLUSTERS-1:0]          redir_req_valid_p,
    output logic                              rob_cfi_ind_jalr_mem [0:CORE_ROB_N-1],
    output logic                              rob_cfi_is_lpad_mem [0:CORE_ROB_N-1],
    output logic [19:0]                       rob_cfi_lpad_imm_mem [0:CORE_ROB_N-1],
    output logic                              rob_is_fetch_fault_mem [0:CORE_ROB_N-1],
    output logic [CORE_RGEN_W-1:0]            rob_slot_gen_q [0:CORE_ROB_N-1]
);
  /* verilator lint_off UNUSEDPARAM */
  /* verilator lint_off PINCONNECTEMPTY */

  // Private internal signals moved from mosaic_core
  /* verilator lint_off UNUSEDSIGNAL */
  logic [CORE_XLEN-1:0]              c_fp_req_a [0:CORE_CLUSTERS-1];
  logic [CORE_XLEN-1:0]              c_fp_req_b [0:CORE_CLUSTERS-1];
  logic [CORE_XLEN-1:0]              c_fp_req_c [0:CORE_CLUSTERS-1];
  logic                              c_fp_req_dst_fp [0:CORE_CLUSTERS-1];
  logic [CORE_IGEN_W-1:0]            c_fp_req_dst_gen [0:CORE_CLUSTERS-1];
  logic [CORE_TAG_W-1:0]             c_fp_req_dst_tag [0:CORE_CLUSTERS-1];
  logic                              c_fp_req_fmt [0:CORE_CLUSTERS-1];
  logic                              c_fp_req_is [0:CORE_CLUSTERS-1];
  logic                              c_fp_req_iw [0:CORE_CLUSTERS-1];
  mosaic_pkg::fp_op_e                c_fp_req_op [0:CORE_CLUSTERS-1];
  logic                              c_fp_req_ready [0:CORE_CLUSTERS-1];
  logic [2:0]                        c_fp_req_rm [0:CORE_CLUSTERS-1];
  logic [CORE_RGEN_W-1:0]            c_fp_req_rob_gen [0:CORE_CLUSTERS-1];
  logic [CORE_IDX_W-1:0]             c_fp_req_rob_index [0:CORE_CLUSTERS-1];
  logic                              c_fp_req_src1_fp [0:CORE_CLUSTERS-1];
  logic                              c_fp_req_src2_fp [0:CORE_CLUSTERS-1];
  logic [CORE_UOP_W-1:0]             c_fp_req_uop_index [0:CORE_CLUSTERS-1];
  logic                              c_fp_req_valid [0:CORE_CLUSTERS-1];
  logic [31:0]                       c_md_ctr [0:CORE_CLUSTERS-1];
  logic [CORE_IGEN_W-1:0]            c_md_req_dst2_gen [0:CORE_CLUSTERS-1];
  logic [CORE_TAG_W-1:0]             c_md_req_dst2_tag [0:CORE_CLUSTERS-1];
  logic                              c_md_req_mac_addw [0:CORE_CLUSTERS-1];
  logic [CORE_XLEN-1:0]              c_md_req_mac_c [0:CORE_CLUSTERS-1];
  logic                              c_md_req_mac_dst2_v [0:CORE_CLUSTERS-1];
  logic                              c_md_req_mac_valid [0:CORE_CLUSTERS-1];
  mosaic_pkg::md_op_e                c_md_req_op [0:CORE_CLUSTERS-1];
  logic                              c_md_req_ready [0:CORE_CLUSTERS-1];
  logic                              c_md_req_w [0:CORE_CLUSTERS-1];
  logic [31:0]                       fp0_commit_ctr;
  logic [31:0]                       fp0_flags_ctr;
  logic [31:0]                       fp0_issue_ctr;
  logic [31:0]                       fp1_commit_ctr;
  logic [31:0]                       fp1_flags_ctr;
  logic [31:0]                       fp1_issue_ctr;
  logic [CORE_XLEN-1:0]              fp1_req_a;
  logic [CORE_XLEN-1:0]              fp1_req_a_eff;
  logic [15:0]                       fp1_req_a_hi16_c;
  logic [CORE_XLEN-1:0]              fp1_req_b;
  logic [CORE_XLEN-1:0]              fp1_req_b_eff;
  logic [15:0]                       fp1_req_b_hi16_c;
  logic [CORE_XLEN-1:0]              fp1_req_c;
  logic [CORE_XLEN-1:0]              fp1_req_c_eff;
  logic [15:0]                       fp1_req_c_hi16_c;
  logic                              fp1_req_dst_fp;
  logic [CORE_IGEN_W-1:0]            fp1_req_dst_gen;
  logic [CORE_TAG_W-1:0]             fp1_req_dst_tag;
  logic                              fp1_req_fmt;
  logic [1:0]                        fp1_req_fp80_aux_op_c;
  logic                              fp1_req_fp80_en_c;
  logic [1:0]                        fp1_req_fp80_pc_c;
  logic                              fp1_req_fp80_to_narrow_c;
  logic                              fp1_req_int_borrow_en_c;
  logic [2:0]                        fp1_req_int_borrow_op_c;
  logic                              fp1_req_is;
  logic                              fp1_req_iw;
  mosaic_pkg::fp_op_e                fp1_req_op;
  logic                              fp1_req_ready;
  logic [2:0]                        fp1_req_rm;
  logic [CORE_RGEN_W-1:0]            fp1_req_rob_gen;
  logic [CORE_IDX_W-1:0]             fp1_req_rob_index;
  logic                              fp1_req_src1_fp;
  logic                              fp1_req_src2_fp;
  logic [CORE_UOP_W-1:0]             fp1_req_uop_index;
  logic                              fp1_req_valid;
  mosaic_uop_pkg::wb_event_t         fp1_wb_ev_eff;
  logic [3:0]                        fp1_wb_fp80_cc_w;
  logic                              fp1_wb_uv_blk_c;
  logic [31:0]                       fp_merge_ctr;
  logic [CORE_XLEN-1:0]              fp_req_a;
  logic [CORE_XLEN-1:0]              fp_req_a_eff;
  logic [15:0]                       fp_req_a_hi16_c;
  logic [CORE_XLEN-1:0]              fp_req_b;
  logic [CORE_XLEN-1:0]              fp_req_b_eff;
  logic [15:0]                       fp_req_b_hi16_c;
  logic [CORE_XLEN-1:0]              fp_req_c;
  logic [CORE_XLEN-1:0]              fp_req_c_eff;
  logic [15:0]                       fp_req_c_hi16_c;
  logic                              fp_req_dst_fp;
  logic [CORE_IGEN_W-1:0]            fp_req_dst_gen;
  logic [CORE_TAG_W-1:0]             fp_req_dst_tag;
  logic                              fp_req_fmt;
  logic [1:0]                        fp_req_fp80_aux_op_c;
  logic                              fp_req_fp80_en_c;
  logic [1:0]                        fp_req_fp80_pc_c;
  logic                              fp_req_fp80_to_narrow_c;
  logic                              fp_req_int_borrow_en_c;
  logic [2:0]                        fp_req_int_borrow_op_c;
  logic                              fp_req_is;
  logic                              fp_req_iw;
  mosaic_pkg::fp_op_e                fp_req_op;
  logic [2:0]                        fp_req_rm;
  logic [CORE_RGEN_W-1:0]            fp_req_rob_gen;
  logic [CORE_IDX_W-1:0]             fp_req_rob_index;
  logic                              fp_req_src1_fp;
  logic                              fp_req_src2_fp;
  logic [CORE_UOP_W-1:0]             fp_req_uop_index;
  logic                              fp_req_valid;
  mosaic_uop_pkg::wb_event_t         fp_wb_ev_eff;
  logic [3:0]                        fp_wb_fp80_cc_w;
  logic                              fp_wb_uv_blk_c;
  logic                              md0_iter_busy_q;
  logic                              md1_iter_busy_q;
  logic [CORE_XLEN-1:0]              md1_req_a;
  logic [CORE_XLEN-1:0]              md1_req_b;
  logic [CORE_IGEN_W-1:0]            md1_req_dst2_gen;
  logic [CORE_TAG_W-1:0]             md1_req_dst2_tag;
  logic [CORE_IGEN_W-1:0]            md1_req_dst_gen;
  logic [CORE_TAG_W-1:0]             md1_req_dst_tag;
  logic                              md1_req_mac_addw;
  logic [CORE_XLEN-1:0]              md1_req_mac_c;
  logic                              md1_req_mac_dst2_v;
  logic                              md1_req_mac_valid;
  mosaic_pkg::md_op_e                md1_req_op;
  logic                              md1_req_ready;
  logic [CORE_RGEN_W-1:0]            md1_req_rob_gen;
  logic [CORE_IDX_W-1:0]             md1_req_rob_index;
  logic [CORE_UOP_W-1:0]             md1_req_uop_index;
  logic                              md1_req_valid;
  logic                              md1_req_w;
  mosaic_uop_pkg::wb_event_t         md1_wb_ev;
  logic                              md1_wb_ready;
  logic                              md1_wb_valid;
  logic [CORE_XLEN-1:0]              md_req_a;
  logic [CORE_XLEN-1:0]              md_req_b;
  logic [CORE_IGEN_W-1:0]            md_req_dst2_gen;
  logic [CORE_TAG_W-1:0]             md_req_dst2_tag;
  logic [CORE_IGEN_W-1:0]            md_req_dst_gen;
  logic [CORE_TAG_W-1:0]             md_req_dst_tag;
  logic                              md_req_mac_addw;
  logic [CORE_XLEN-1:0]              md_req_mac_c;
  logic                              md_req_mac_dst2_v;
  logic                              md_req_mac_valid;
  mosaic_pkg::md_op_e                md_req_op;
  logic [CORE_RGEN_W-1:0]            md_req_rob_gen;
  logic [CORE_IDX_W-1:0]             md_req_rob_index;
  logic [CORE_UOP_W-1:0]             md_req_uop_index;
  logic                              md_req_valid;
  logic                              md_req_w;
  mosaic_uop_pkg::wb_event_t         md_wb_ev;
  logic                              md_wb_ready;
  logic                              md_wb_valid;
  /* verilator lint_on UNUSEDSIGNAL */


  // ==========================================================================
  // 6. Clusters
  // ==========================================================================
  // One mosaic_cluster per configured index: the elaborated topology. Every
  // cluster owns its own insert bus (from dispatch's per-cluster ports), its
  // own wakeup input, flush, WB producer slot, redirect-arbiter request port
  // and observation counters. The shared MUL/DIV and FP units are reached
  // through cluster 0's queue -- dispatch pins those macros to cluster 0 -- so
  // only cluster 0's md/fp grant ports carry the shared-unit request; every
  // other cluster's ports are structurally quiescent and their ready inputs
  // are held high.


  assign early_wu_c0_v_c   = fe_fast_fetch_en_i && c_wb_valid[0] &&
                             !redirect_valid && !recovering && !trap_decision &&
                             c_wb_ev[0].value_valid && !c_wb_ev[0].dst.x0 &&
                             !c_wb_ev[0].exc.valid &&
                             (c_wb_ev[0].dst.tag != {CORE_TAG_W{1'b0}});
  assign early_wu_c0_tag_c = c_wb_ev[0].dst.tag;
  assign early_wu_c0_gen_c = c_wb_ev[0].dst.gen[CORE_IGEN_W-1:0];
  assign early_wu_c0_val_c = c_wb_ev[0].value;

  assign early_wu_c1_v_c   = fe_fast_fetch_en_i && (CORE_CLUSTERS >= 2) &&
                             !redirect_valid && !recovering && !trap_decision &&
                             c_wb_valid[CORE_CLU1_IDX] &&
                             c_wb_ev[CORE_CLU1_IDX].value_valid &&
                             !c_wb_ev[CORE_CLU1_IDX].dst.x0 &&
                             !c_wb_ev[CORE_CLU1_IDX].exc.valid &&
                             (c_wb_ev[CORE_CLU1_IDX].dst.tag != {CORE_TAG_W{1'b0}});
  assign early_wu_c1_tag_c = c_wb_ev[CORE_CLU1_IDX].dst.tag;
  assign early_wu_c1_gen_c = c_wb_ev[CORE_CLU1_IDX].dst.gen[CORE_IGEN_W-1:0];
  assign early_wu_c1_val_c = c_wb_ev[CORE_CLU1_IDX].value;

  assign early_wu_lq_v_c   = fe_fast_fetch_en_i && lq_result_valid && !lq_wb_uv_blk_c &&
                             !cas_q_hi_wb_pend_q &&
                             !redirect_valid && !recovering && !trap_decision &&
                             !lq_result_fault && !lq_result_dst_x0 &&
                             (lq_result_dst_tag != {CORE_TAG_W{1'b0}});
  assign early_wu_lq_tag_c = lq_result_dst_tag;
  assign early_wu_lq_gen_c = lq_result_dst_gen;
  assign early_wu_lq_val_c = lq_wb_ev.value;

  // Dedicated 2nd LSU (LQ Port 2) early wakeup on CORE_DUAL_MEM configs
  /* verilator lint_off UNUSEDSIGNAL */
  logic                       early_wu_lq2_v_c;
  logic [CORE_TAG_W-1:0]      early_wu_lq2_tag_c;
  logic [CORE_IGEN_W-1:0]     early_wu_lq2_gen_c;
  logic [CORE_XLEN-1:0]       early_wu_lq2_val_c;
  /* verilator lint_on UNUSEDSIGNAL */
  assign early_wu_lq2_v_c   = CORE_DUAL_MEM && fe_fast_fetch_en_i && lq_result2_valid &&
                              !lq2_wb_uv_blk_c &&
                              !redirect_valid && !recovering && !trap_decision &&
                              !lq_result2_fault && !lq_result2_dst_x0 &&
                              (lq_result2_dst_tag != {CORE_TAG_W{1'b0}});
  assign early_wu_lq2_tag_c = lq_result2_dst_tag;
  assign early_wu_lq2_gen_c = lq_result2_dst_gen;
  assign early_wu_lq2_val_c = lq2_wb_ev.value;

  generate
    if (CORE_EXTRA_WU > 0) begin : g_core_extra_wu
      for (genvar k = 0; k < CORE_EXTRA_WB; k++) begin : g_ewb_wu
        assign core_wux_valid[k] = wux_valid[k];
        assign core_wux_tag[k*CORE_TAG_W +: CORE_TAG_W]     = wux_tag[k*CORE_TAG_W +: CORE_TAG_W];
        assign core_wux_gen[k*CORE_IGEN_W +: CORE_IGEN_W]   = wux_gen[k*CORE_IGEN_W +: CORE_IGEN_W];
        assign core_wux_val[k*CORE_XLEN +: CORE_XLEN]       = wux_val[k*CORE_XLEN +: CORE_XLEN];
      end
      for (genvar c = 2; c < CORE_CLUSTERS; c++) begin : g_early_clu_wu
        localparam int unsigned WU_IDX = CORE_EXTRA_WB + (c - 2);
        assign core_wux_valid[WU_IDX] = fe_fast_fetch_en_i && c_wb_valid[c] &&
                                        !redirect_valid && !recovering && !trap_decision &&
                                        c_wb_ev[c].value_valid && !c_wb_ev[c].dst.x0 &&
                                        !c_wb_ev[c].exc.valid &&
                                        (c_wb_ev[c].dst.tag != {CORE_TAG_W{1'b0}});
        assign core_wux_tag[WU_IDX*CORE_TAG_W +: CORE_TAG_W]   = c_wb_ev[c].dst.tag;
        assign core_wux_gen[WU_IDX*CORE_IGEN_W +: CORE_IGEN_W] = c_wb_ev[c].dst.gen[CORE_IGEN_W-1:0];
        assign core_wux_val[WU_IDX*CORE_XLEN +: CORE_XLEN]     = c_wb_ev[c].value;
      end
      if (CORE_CLU_DUAL_WB) begin : g_early_clu_wb1_wu
        localparam int unsigned WB1_WU_BASE = CORE_EXTRA_WB + ((CORE_CLUSTERS > 2) ? (CORE_CLUSTERS - 2) : 0);
        for (genvar c = 0; c < CORE_CLUSTERS; c++) begin : g_clu_wb1
          localparam int unsigned WU1_IDX = WB1_WU_BASE + c;
          assign core_wux_valid[WU1_IDX] = fe_fast_fetch_en_i && c_wb1_valid[c] &&
                                           !redirect_valid && !recovering && !trap_decision &&
                                           c_wb1_ev[c].value_valid && !c_wb1_ev[c].dst.x0 &&
                                           !c_wb1_ev[c].exc.valid &&
                                           (c_wb1_ev[c].dst.tag != {CORE_TAG_W{1'b0}});
          assign core_wux_tag[WU1_IDX*CORE_TAG_W +: CORE_TAG_W]   = c_wb1_ev[c].dst.tag;
          assign core_wux_gen[WU1_IDX*CORE_IGEN_W +: CORE_IGEN_W] = c_wb1_ev[c].dst.gen[CORE_IGEN_W-1:0];
          assign core_wux_val[WU1_IDX*CORE_XLEN +: CORE_XLEN]     = c_wb1_ev[c].value;
        end
      end
      if (CORE_DUAL_MEM) begin : g_early_lq2_wu
        localparam int unsigned LQ2_WU_IDX = CORE_EXTRA_WB + ((CORE_CLUSTERS > 2) ? (CORE_CLUSTERS - 2) : 0) +
                                             (CORE_CLU_DUAL_WB ? CORE_CLUSTERS : 0);
        assign core_wux_valid[LQ2_WU_IDX]                             = early_wu_lq2_v_c;
        assign core_wux_tag[LQ2_WU_IDX*CORE_TAG_W +: CORE_TAG_W]      = early_wu_lq2_tag_c;
        assign core_wux_gen[LQ2_WU_IDX*CORE_IGEN_W +: CORE_IGEN_W]    = early_wu_lq2_gen_c;
        assign core_wux_val[LQ2_WU_IDX*CORE_XLEN +: CORE_XLEN]        = early_wu_lq2_val_c;
      end
      if (CORE_L1D_NB_EN) begin : g_early_fpmd_wu
        localparam int unsigned FPMD_WU_BASE = CORE_EXTRA_WB + ((CORE_CLUSTERS > 2) ? (CORE_CLUSTERS - 2) : 0) +
                                               (CORE_CLU_DUAL_WB ? CORE_CLUSTERS : 0) +
                                               (CORE_DUAL_MEM ? 1 : 0);
        assign core_wux_valid[FPMD_WU_BASE] = fe_fast_fetch_en_i && port2_valid &&
                                              !redirect_valid && !recovering && !trap_decision &&
                                              port2_ev.value_valid && !port2_ev.dst.x0 &&
                                              !port2_ev.exc.valid &&
                                              (port2_ev.dst.tag != {CORE_TAG_W{1'b0}});
        assign core_wux_tag[FPMD_WU_BASE*CORE_TAG_W +: CORE_TAG_W]   = port2_ev.dst.tag;
        assign core_wux_gen[FPMD_WU_BASE*CORE_IGEN_W +: CORE_IGEN_W] = port2_ev.dst.gen[CORE_IGEN_W-1:0];
        assign core_wux_val[FPMD_WU_BASE*CORE_XLEN +: CORE_XLEN]     = port2_ev.value;
        if (CORE_DUAL_FPMD) begin : g_early_fpmd2_wu
          localparam int unsigned FPMD2_WU_IDX = FPMD_WU_BASE + 1;
          assign core_wux_valid[FPMD2_WU_IDX] = fe_fast_fetch_en_i && port2b_valid &&
                                                !redirect_valid && !recovering && !trap_decision &&
                                                port2b_ev.value_valid && !port2b_ev.dst.x0 &&
                                                !port2b_ev.exc.valid &&
                                                (port2b_ev.dst.tag != {CORE_TAG_W{1'b0}});
          assign core_wux_tag[FPMD2_WU_IDX*CORE_TAG_W +: CORE_TAG_W]   = port2b_ev.dst.tag;
          assign core_wux_gen[FPMD2_WU_IDX*CORE_IGEN_W +: CORE_IGEN_W] = port2b_ev.dst.gen[CORE_IGEN_W-1:0];
          assign core_wux_val[FPMD2_WU_IDX*CORE_XLEN +: CORE_XLEN]     = port2b_ev.value;
        end
      end
      if (CORE_DUAL_DST) begin : g_early_fus_wu
        localparam int unsigned FUS_WU_BASE = CORE_EXTRA_WU - CORE_WB_FUS_SRCS;
        for (genvar c = 0; c < CORE_CLUSTERS; c++) begin : g_cfus_wu
          localparam int unsigned WUF_IDX = FUS_WU_BASE + c;
          assign core_wux_valid[WUF_IDX] = fe_fast_fetch_en_i && c_fus_wb_valid[c] &&
                                           !redirect_valid && !recovering && !trap_decision &&
                                           c_fus_wb_ev[c].value_valid && !c_fus_wb_ev[c].dst.x0 &&
                                           !c_fus_wb_ev[c].exc.valid &&
                                           (c_fus_wb_ev[c].dst.tag != {CORE_TAG_W{1'b0}});
          assign core_wux_tag[WUF_IDX*CORE_TAG_W +: CORE_TAG_W]   = c_fus_wb_ev[c].dst.tag;
          assign core_wux_gen[WUF_IDX*CORE_IGEN_W +: CORE_IGEN_W] = c_fus_wb_ev[c].dst.gen[CORE_IGEN_W-1:0];
          assign core_wux_val[WUF_IDX*CORE_XLEN +: CORE_XLEN]     = c_fus_wb_ev[c].value;
          if (CORE_CLU_DUAL_FUS) begin : g_cfus1_wu
            localparam int unsigned WUF1_IDX = FUS_WU_BASE + CORE_CLUSTERS + c;
            assign core_wux_valid[WUF1_IDX] = fe_fast_fetch_en_i && c_fus_wb1_valid[c] &&
                                              !redirect_valid && !recovering && !trap_decision &&
                                              c_fus_wb1_ev[c].value_valid && !c_fus_wb1_ev[c].dst.x0 &&
                                              !c_fus_wb1_ev[c].exc.valid &&
                                              (c_fus_wb1_ev[c].dst.tag != {CORE_TAG_W{1'b0}});
            assign core_wux_tag[WUF1_IDX*CORE_TAG_W +: CORE_TAG_W]   = c_fus_wb1_ev[c].dst.tag;
            assign core_wux_gen[WUF1_IDX*CORE_IGEN_W +: CORE_IGEN_W] = c_fus_wb1_ev[c].dst.gen[CORE_IGEN_W-1:0];
            assign core_wux_val[WUF1_IDX*CORE_XLEN +: CORE_XLEN]     = c_fus_wb1_ev[c].value;
          end
        end
        localparam int unsigned WUM2_IDX = CORE_EXTRA_WU - 1;
        assign core_wux_valid[WUM2_IDX] = fe_fast_fetch_en_i && md_wb2_mux_valid &&
                                          !redirect_valid && !recovering && !trap_decision &&
                                          md_wb2_mux_ev.value_valid && !md_wb2_mux_ev.dst.x0 &&
                                          !md_wb2_mux_ev.exc.valid &&
                                          (md_wb2_mux_ev.dst.tag != {CORE_TAG_W{1'b0}});
        assign core_wux_tag[WUM2_IDX*CORE_TAG_W +: CORE_TAG_W]   = md_wb2_mux_ev.dst.tag;
        assign core_wux_gen[WUM2_IDX*CORE_IGEN_W +: CORE_IGEN_W] = md_wb2_mux_ev.dst.gen[CORE_IGEN_W-1:0];
        assign core_wux_val[WUM2_IDX*CORE_XLEN +: CORE_XLEN]     = md_wb2_mux_ev.value;
      end
    end else begin : g_no_core_extra_wu
      assign core_wux_valid = '0;
      assign core_wux_tag   = '0;
      assign core_wux_gen   = '0;
      assign core_wux_val   = '0;
    end
  endgenerate

  // Track per-cluster bypass slot 1-cycle TTL so a captured local bypass entry
  // never persists indefinitely and aliases a recycled (tag, gen) after PRF
  // generation wraparound (BUG-UVM-1).
  logic [CORE_CLUSTERS-1:0] fab_dyn_bp_cap_lsb_q;
  logic [CORE_CLUSTERS-1:0] fab_dyn_bp_stale_q;
  logic [CORE_CLUSTERS-1:0] fab_dyn_bp_fresh_c;
  logic [CORE_CLUSTERS-1:0] fab_dyn_bp_en_c;
  for (genvar c = 0; c < CORE_CLUSTERS; c++) begin : g_bp_ttl
    assign fab_dyn_bp_fresh_c[c] = (c_bp_captured[c][0] != fab_dyn_bp_cap_lsb_q[c]);
    assign fab_dyn_bp_en_c[c]    = fab_dyn_bp && !(fab_dyn_bp_stale_q[c] && !fab_dyn_bp_fresh_c[c]);
    always_ff @(posedge clk) begin : ff_bp_ttl
      if (rst) begin
        fab_dyn_bp_cap_lsb_q[c] <= 1'b0;
        fab_dyn_bp_stale_q[c]   <= 1'b0;
      end else if (cluster_flush_pulse || !fab_dyn_bp) begin
        fab_dyn_bp_cap_lsb_q[c] <= c_bp_captured[c][0];
        fab_dyn_bp_stale_q[c]   <= 1'b0;
      end else begin
        fab_dyn_bp_cap_lsb_q[c] <= c_bp_captured[c][0];
        if (fab_dyn_bp_fresh_c[c]) begin
          fab_dyn_bp_stale_q[c] <= 1'b1;
        end else if (fab_dyn_bp_stale_q[c]) begin
          fab_dyn_bp_stale_q[c] <= 1'b0;
        end
      end
    end
  end

  logic pod_donor_md_loc_wb_valid_c, pod_donor_md_loc_wb_ready_c;

  if (!POD_DONOR_CAPABLE || (CORE_CLUSTERS < 2)) begin : g_std_clu_top
    for (genvar c = 0; c < CORE_CLUSTERS; c++) begin : g_cluster
      mosaic_cluster #(
          .HART_ID          (HART_ID),
          .EXTRA_WU         (CORE_EXTRA_WU),
          .FUS_ALU_PER_LANE (CORE_CLU_DUAL_FUS),
          .HAS_RS3          (1'b1),
          .NUM_THREADS      (CORE_NUM_THREADS)
      ) u_cluster (
          .clk             (clk),
          .rst             (rst),
          .ins_valid       (c_ins_valid[c] && !c_ins_is_elim_c[c]),
          .ins_ready       (c_ins_ready[c]),
          .ins_uop         (c_ins_uop[c]),
          .ins_meta        (c_ins_meta[c]),
          .ins_imm         (c_ins_imm[c]),
          .ins_src1_tag    (c_s1_tag[c]),
          .ins_src1_gen    (c_s1_gen[c]),
          .ins_src1_ready  (c_s1_rdy[c]),
          .ins_src1_val    (c_s1_val[c]),
          .ins_src2_tag    (c_s2_tag[c]),
          .ins_src2_gen    (c_s2_gen[c]),
          .ins_src2_ready  (c_s2_rdy[c]),
          .ins_src2_val    (c_s2_val[c]),
          .ins_src3_tag    (c_s3_tag[c]),
          .ins_src3_gen    (c_s3_gen[c]),
          .ins_src3_ready  (c_s3_rdy[c]),
          .ins_src3_val    (c_s3_val[c]),
          .ins_dst_tag     (c_dst_tag[c]),
          .ins_dst_gen     (c_dst_gen[c]),
          .ins1_valid      ((CORE_CLU_DUAL_INS ? c_ins1_valid[c] : 1'b0) && !c_ins1_is_elim_c[c]),
          .ins1_ready      (c_ins1_ready[c]),
          .ins1_uop        (c_ins1_uop[c]),
          .ins1_meta       (c_ins1_meta[c]),
          .ins1_imm        (c_ins1_imm[c]),
          .ins1_src1_tag   (c_ins1_s1_tag[c]),
          .ins1_src1_gen   (c_ins1_s1_gen[c]),
          .ins1_src1_ready (c_ins1_s1_rdy[c]),
          .ins1_src1_val   (c_ins1_s1_val[c]),
          .ins1_src2_tag   (c_ins1_s2_tag[c]),
          .ins1_src2_gen   (c_ins1_s2_gen[c]),
          .ins1_src2_ready (c_ins1_s2_rdy[c]),
          .ins1_src2_val   (c_ins1_s2_val[c]),
          .ins1_src3_tag   (c_ins1_s3_tag[c]),
          .ins1_src3_gen   (c_ins1_s3_gen[c]),
          .ins1_src3_ready (c_ins1_s3_rdy[c]),
          .ins1_src3_val   (c_ins1_s3_val[c]),
          .ins1_dst_tag    (c_ins1_dst_tag[c]),
          .ins1_dst_gen    (c_ins1_dst_gen[c]),
          .wu_valid        (wu_valid),
          .wu_tag          (wu_tag),
          .wu_gen          (wu_gen),
          .wu_val          (wu_val),
          .wu3_valid       (wu1_valid),
          .wu3_tag         (wu1_tag),
          .wu3_gen         (wu1_gen),
          .wu3_val         (wu1_val),
          .wu4_valid       (early_wu_c0_v_c),
          .wu4_tag         (early_wu_c0_tag_c),
          .wu4_gen         (early_wu_c0_gen_c),
          .wu4_val         (early_wu_c0_val_c),
          .wu5_valid       (early_wu_c1_v_c),
          .wu5_tag         (early_wu_c1_tag_c),
          .wu5_gen         (early_wu_c1_gen_c),
          .wu5_val         (early_wu_c1_val_c),
          .wu6_valid       (early_wu_lq_v_c),
          .wu6_tag         (early_wu_lq_tag_c),
          .wu6_gen         (early_wu_lq_gen_c),
          .wu6_val         (early_wu_lq_val_c),
          .wux_valid       (core_wux_valid),
          .wux_tag         (core_wux_tag),
          .wux_gen         (core_wux_gen),
          .wux_val         (core_wux_val),
          .flush           (cluster_flush_pulse),
          .flush_busy      (c_flush_busy[c]),
          .wb_ev           (c_wb_ev[c]),
          .wb_valid        (c_wb_valid[c]),
          .wb_ready        (c_wb_ready[c]),
          .wb1_en_i        (CORE_CLU_DUAL_WB),
          .wb1_ev          (c_wb1_ev[c]),
          .wb1_valid       (c_wb1_valid[c]),
          .wb1_ready       (c_wb1_ready[c]),
          .fus_wb_ev_o     (c_fus_wb_ev[c]),
          .fus_wb_valid_o  (c_fus_wb_valid[c]),
          .fus_wb_ready_i  (c_fus_wb_ready[c]),
          .fus_wb1_ev_o    (c_fus_wb1_ev[c]),
          .fus_wb1_valid_o (c_fus_wb1_valid[c]),
          .fus_wb1_ready_i (c_fus_wb1_ready[c]),
          .redir_req_valid (c_redir_valid[c]),
          .redir_req_pc    (c_redir_pc[c]),
          .redir_req_rob_index (c_redir_idx[c]),
          .redir_req_rob_gen   (c_redir_gen[c]),
          .redir_req_taken (c_redir_taken[c]),
          .redir_req_ack   (fe_bpu_en_i ? c_redir_valid[c] : redir_ack_vec[c]),
          .md_req_valid    (c_md_req_valid[c]),
          .md_req_ready    (c_md_req_ready[c]),
          .md_req_op       (c_md_req_op[c]),
          .md_req_w        (c_md_req_w[c]),
          .md_req_a        (c_md_req_a[c]),
          .md_req_b        (c_md_req_b[c]),
          .md_req_rob_index(c_md_req_rob_index[c]),
          .md_req_rob_gen  (c_md_req_rob_gen[c]),
          .md_req_uop_index(c_md_req_uop_index[c]),
          .md_req_dst_tag  (c_md_req_dst_tag[c]),
          .md_req_dst_gen  (c_md_req_dst_gen[c]),
          .md_req_mac_valid_o  (c_md_req_mac_valid[c]),
          .md_req_mac_addw_o   (c_md_req_mac_addw[c]),
          .md_req_mac_dst2_v_o (c_md_req_mac_dst2_v[c]),
          .md_req_mac_c_o      (c_md_req_mac_c[c]),
          .md_req_dst2_tag_o   (c_md_req_dst2_tag[c]),
          .md_req_dst2_gen_o   (c_md_req_dst2_gen[c]),
          .fp_req_valid    (c_fp_req_valid[c]),
          .fp_req_ready    (c_fp_req_ready[c]),
          .fp_req_op       (c_fp_req_op[c]),
          .fp_req_fmt      (c_fp_req_fmt[c]),
          .fp_req_rm       (c_fp_req_rm[c]),
          .fp_req_dst_fp   (c_fp_req_dst_fp[c]),
          .fp_req_src1_fp  (c_fp_req_src1_fp[c]),
          .fp_req_src2_fp  (c_fp_req_src2_fp[c]),
          .fp_req_iw       (c_fp_req_iw[c]),
          .fp_req_is       (c_fp_req_is[c]),
          .fp_req_a        (c_fp_req_a[c]),
          .fp_req_b        (c_fp_req_b[c]),
          .fp_req_c        (c_fp_req_c[c]),
          .fp_req_rob_index(c_fp_req_rob_index[c]),
          .fp_req_rob_gen  (c_fp_req_rob_gen[c]),
          .fp_req_uop_index(c_fp_req_uop_index[c]),
          .fp_req_dst_tag  (c_fp_req_dst_tag[c]),
          .fp_req_dst_gen  (c_fp_req_dst_gen[c]),
          .o_occupied      (),
          .o_count         (c_count[c]),
          .o_full          (),
          .o_dst_conflict  (),
          .o_ins_total     (c_ins_total[c]),
          .o_grant_total   (c_grant_total[c]),
          .o_kill_total    (c_kill_total[c]),
          .o_grant_valid   (c_grant_valid[c]),
          .o_grant_uop     (c_grant_uop[c]),
          .o_alu_ctr       (c_alu_ctr[c]),
          .o_branch_ctr    (c_br_ctr[c]),
          .o_md_ctr        (c_md_ctr[c]),
          .o_refuse_ctr    (),
          .o_purge_ctr     (),
          .o_wu_miss_ctr   (),
          .fab_dyn         (fab_dyn_bp_en_c[c]),
          .o_wu2_matched   (c_wu2_matched[c]),
          .o_bp_captured_ctr(c_bp_captured[c]),
          .o_bp_unauth_ctr (c_bp_unauth[c]),
          .o_bp_flush_ctr  (c_bp_flush[c]),
          .fast_flush_i    (fe_fast_fetch_en_i),
          .fast_bypass_i   (fe_fast_fetch_en_i),
          .pflush_valid_i  (br_rec_fire_c),
          .pflush_head_i   (rob_head_index[0]),
          .pflush_keep_i   (br_rec_keep_cnt_c),
          .aux6_wb_valid_o   (c_aux6_wb_valid[c]),
          .aux6_wb_rob_idx_o (c_aux6_wb_rob_idx[c]),
          .aux6_wb_flags_o   (c_aux6_wb_flags[c]),
          .aux6_grant_valid_o(c_aux6_grant_valid[c]),
          .aux6_rd_en_i      (c_aux6_rd_en[c]),
          .aux6_rd_ready_i   (c_aux6_rd_ready[c]),
          .aux6_rd_val_i     (c_aux6_rd_val[c]),
          .cvm_mode_i        (cvm_active_c || eff_chimera_inj_en_c),
          .ins_aux6_use_i    (c_ins_aux6_use[c]),
          .ins_aux6_tag_i    (c_ins_aux6_tag[c]),
          .ins1_aux6_use_i   (c_ins1_aux6_use[c]),
          .ins1_aux6_tag_i   (c_ins1_aux6_tag[c]),
          .aux6_rdy_mask_i   (aux6_iq_rdy_mask_c),
          .dual_flags_en_i   (CORE_DUAL_FLAGS_EN),
          .ins_cf_use_i      (c_ins_cf_use[c]),
          .ins_cf_tag_i      (c_ins_cf_tag[c]),
          .ins_cf_rdy_i      (c_ins_cf_rdy[c]),
          .ins_cf_val_i      (c_ins_cf_val[c]),
          .ins_spazo_use_i   (c_ins_spazo_use[c]),
          .ins_spazo_tag_i   (c_ins_spazo_tag[c]),
          .ins_spazo_rdy_i   (c_ins_spazo_rdy[c]),
          .ins_spazo_val_i   (c_ins_spazo_val[c]),
          .ins1_cf_use_i     (c_ins1_cf_use[c]),
          .ins1_cf_tag_i     (c_ins1_cf_tag[c]),
          .ins1_cf_rdy_i     (c_ins1_cf_rdy[c]),
          .ins1_cf_val_i     (c_ins1_cf_val[c]),
          .ins1_spazo_use_i  (c_ins1_spazo_use[c]),
          .ins1_spazo_tag_i  (c_ins1_spazo_tag[c]),
          .ins1_spazo_rdy_i  (c_ins1_spazo_rdy[c]),
          .ins1_spazo_val_i  (c_ins1_spazo_val[c]),
          .wb_cf_valid_i     (df_wb_cf_valid_c),
          .wb_cf_tag_i       (df_wb_cf_tag_c),
          .wb_cf_val_i       (df_wb_cf_val_c),
          .wb_spazo_valid_i  (df_wb_spazo_valid_c),
          .wb_spazo_tag_i    (df_wb_spazo_tag_c),
          .wb_spazo_val_i    (df_wb_spazo_val_c)
      );

      // The redirect arbiter's packed per-cluster request set.
      assign redir_req_valid_p[c] = c_redir_valid[c];
      assign redir_req_pc_p[c]    = c_redir_pc[c];
      assign redir_req_idx_p[c]   = c_redir_idx[c];
      assign redir_req_gen_p[c]   = c_redir_gen[c];
      assign redir_req_taken_p[c] = c_redir_taken[c];

      if (c == 0) begin : g_shared_route
        // Cluster 0's queue holds the MUL/DIV and FP macros, so its grant is the
        // shared units' request port (with 1-cycle Chimera-Omni guard/csum bypass
        // and Phase 3A idle Int64 borrow onto u_fp when u_md_unit is busy!).
        logic fp0_int_borrow_can_c, fp0_int_borrow_fire_c;
        assign fp0_int_borrow_can_c  = CORE_W4_CHIMERA && !omni_md0_cand_c &&
                                       !c_md_req_mac_valid[0] &&
                                       !br_rec_fire_c && !redirect_valid &&
                                       md0_iter_busy_q && !md_req_ready && fp_req_ready;
        assign fp0_int_borrow_fire_c = fp0_int_borrow_can_c && c_md_req_valid[0];
        assign md_req_valid      = c_md_req_valid[0] && !omni_md0_hit_c && !fp0_int_borrow_fire_c;
        assign c_md_req_ready[0] = omni_md0_cand_c ? omni_md0_rdy_c
                                                   : (md_req_ready || fp0_int_borrow_can_c);
        assign md_req_op        = c_md_req_op[0];
        assign md_req_w         = c_md_req_w[0];
        assign md_req_a         = c_md_req_a[0];
        assign md_req_b         = c_md_req_b[0];
        assign md_req_rob_index = c_md_req_rob_index[0];
        assign md_req_rob_gen   = c_md_req_rob_gen[0];
        assign md_req_uop_index = c_md_req_uop_index[0];
        assign md_req_dst_tag    = c_md_req_dst_tag[0];
        assign md_req_dst_gen    = c_md_req_dst_gen[0];
        assign md_req_mac_valid  = c_md_req_mac_valid[0];
        assign md_req_mac_addw   = c_md_req_mac_addw[0];
        assign md_req_mac_dst2_v = c_md_req_mac_dst2_v[0];
        assign md_req_mac_c      = c_md_req_mac_c[0];
        assign md_req_dst2_tag   = c_md_req_dst2_tag[0];
        assign md_req_dst2_gen   = c_md_req_dst2_gen[0];
        assign fp_req_valid          = c_fp_req_valid[0] || fp0_int_borrow_fire_c;
        assign c_fp_req_ready[0]     = fp_req_ready;
        assign fp_req_int_borrow_en_c = fp0_int_borrow_fire_c;
        assign fp_req_int_borrow_op_c = c_md_req_op[0];
        assign fp_req_op        = c_fp_req_op[0];
        assign fp_req_fmt       = c_fp_req_fmt[0];
        assign fp_req_rm        = c_fp_req_rm[0];
        assign fp_req_dst_fp    = fp0_int_borrow_fire_c ? 1'b0 : c_fp_req_dst_fp[0];
        assign fp_req_src1_fp   = fp0_int_borrow_fire_c ? 1'b0 : c_fp_req_src1_fp[0];
        assign fp_req_src2_fp   = fp0_int_borrow_fire_c ? 1'b0 : c_fp_req_src2_fp[0];
        assign fp_req_iw        = fp0_int_borrow_fire_c ? c_md_req_w[0]         : c_fp_req_iw[0];
        assign fp_req_is        = c_fp_req_is[0];
        assign fp_req_a         = fp0_int_borrow_fire_c ? c_md_req_a[0]         : c_fp_req_a[0];
        assign fp_req_b         = fp0_int_borrow_fire_c ? c_md_req_b[0]         : c_fp_req_b[0];
        assign fp_req_c         = c_fp_req_c[0];
        assign fp_req_rob_index = fp0_int_borrow_fire_c ? c_md_req_rob_index[0] : c_fp_req_rob_index[0];
        assign fp_req_rob_gen   = fp0_int_borrow_fire_c ? c_md_req_rob_gen[0]   : c_fp_req_rob_gen[0];
        assign fp_req_uop_index = fp0_int_borrow_fire_c ? c_md_req_uop_index[0] : c_fp_req_uop_index[0];
        assign fp_req_dst_tag   = fp0_int_borrow_fire_c ? c_md_req_dst_tag[0]   : c_fp_req_dst_tag[0];
        assign fp_req_dst_gen   = fp0_int_borrow_fire_c ? c_md_req_dst_gen[0]   : c_fp_req_dst_gen[0];
      end else if ((c == 1) && CORE_DUAL_FPMD) begin : g_shared_route1
        logic fp1_int_borrow_can_c, fp1_int_borrow_fire_c;
        assign fp1_int_borrow_can_c  = CORE_W4_CHIMERA && !omni_md1_cand_c &&
                                       !c_md_req_mac_valid[1] &&
                                       !br_rec_fire_c && !redirect_valid &&
                                       md1_iter_busy_q && !md1_req_ready && fp1_req_ready;
        assign fp1_int_borrow_fire_c = fp1_int_borrow_can_c && c_md_req_valid[1];
        assign md1_req_valid     = c_md_req_valid[1] && !omni_md1_hit_c && !fp1_int_borrow_fire_c;
        assign c_md_req_ready[1] = omni_md1_cand_c ? omni_md1_rdy_c
                                                   : (md1_req_ready || fp1_int_borrow_can_c);
        assign md1_req_op        = c_md_req_op[1];
        assign md1_req_w         = c_md_req_w[1];
        assign md1_req_a         = c_md_req_a[1];
        assign md1_req_b         = c_md_req_b[1];
        assign md1_req_rob_index = c_md_req_rob_index[1];
        assign md1_req_rob_gen   = c_md_req_rob_gen[1];
        assign md1_req_uop_index = c_md_req_uop_index[1];
        assign md1_req_dst_tag   = c_md_req_dst_tag[1];
        assign md1_req_dst_gen   = c_md_req_dst_gen[1];
        assign md1_req_mac_valid  = c_md_req_mac_valid[1];
        assign md1_req_mac_addw   = c_md_req_mac_addw[1];
        assign md1_req_mac_dst2_v = c_md_req_mac_dst2_v[1];
        assign md1_req_mac_c      = c_md_req_mac_c[1];
        assign md1_req_dst2_tag   = c_md_req_dst2_tag[1];
        assign md1_req_dst2_gen   = c_md_req_dst2_gen[1];
        assign fp1_req_valid           = c_fp_req_valid[1] || fp1_int_borrow_fire_c;
        assign c_fp_req_ready[1]       = fp1_req_ready;
        assign fp1_req_int_borrow_en_c = fp1_int_borrow_fire_c;
        assign fp1_req_int_borrow_op_c = c_md_req_op[1];
        assign fp1_req_op        = c_fp_req_op[1];
        assign fp1_req_fmt       = c_fp_req_fmt[1];
        assign fp1_req_rm        = c_fp_req_rm[1];
        assign fp1_req_dst_fp    = fp1_int_borrow_fire_c ? 1'b0 : c_fp_req_dst_fp[1];
        assign fp1_req_src1_fp   = fp1_int_borrow_fire_c ? 1'b0 : c_fp_req_src1_fp[1];
        assign fp1_req_src2_fp   = fp1_int_borrow_fire_c ? 1'b0 : c_fp_req_src2_fp[1];
        assign fp1_req_iw        = fp1_int_borrow_fire_c ? c_md_req_w[1]         : c_fp_req_iw[1];
        assign fp1_req_is        = c_fp_req_is[1];
        assign fp1_req_a         = fp1_int_borrow_fire_c ? c_md_req_a[1]         : c_fp_req_a[1];
        assign fp1_req_b         = fp1_int_borrow_fire_c ? c_md_req_b[1]         : c_fp_req_b[1];
        assign fp1_req_c         = c_fp_req_c[1];
        assign fp1_req_rob_index = fp1_int_borrow_fire_c ? c_md_req_rob_index[1] : c_fp_req_rob_index[1];
        assign fp1_req_rob_gen   = fp1_int_borrow_fire_c ? c_md_req_rob_gen[1]   : c_fp_req_rob_gen[1];
        assign fp1_req_uop_index = fp1_int_borrow_fire_c ? c_md_req_uop_index[1] : c_fp_req_uop_index[1];
        assign fp1_req_dst_tag   = fp1_int_borrow_fire_c ? c_md_req_dst_tag[1]   : c_fp_req_dst_tag[1];
        assign fp1_req_dst_gen   = fp1_int_borrow_fire_c ? c_md_req_dst_gen[1]   : c_fp_req_dst_gen[1];
      end else begin : g_quiescent_shared
        // Clusters without a dedicated FP/MUL-DIV channel never receive shared macros.
        assign c_md_req_ready[c] = 1'b1;
        assign c_fp_req_ready[c] = 1'b1;
      end
    end

    assign pod_donor_md_loc_wb_valid_c = md_wb_valid;
    assign md_wb_ready                 = pod_donor_md_loc_wb_ready_c;

    assign pod_donor_worker_busy_o     = 1'b0;
    assign pod_donor_m_ins0_valid_o    = '0;
    assign pod_donor_m_ins0_pay_o      = '0;
    assign pod_donor_m_ins1_valid_o    = '0;
    assign pod_donor_m_ins1_pay_o      = '0;
    assign pod_donor_m_md_valid_o      = 1'b0;
    assign pod_donor_m_md_pay_o        = '0;
    assign pod_donor_m_wu_valid_o      = '0;
    assign pod_donor_m_wu_pay_o        = '0;
    assign pod_donor_m_flush_o         = 1'b0;
    assign pod_donor_m_pflush_v_o      = 1'b0;
    assign pod_donor_m_pflush_head_o   = '0;
    assign pod_donor_m_pflush_keep_o   = '0;
    assign pod_donor_m_wb_ready_o      = '0;
    assign pod_donor_m_redir_ack_o     = '0;
    assign pod_donor_w_iq_cnt_o        = '0;
    assign pod_donor_w_flush_busy_o    = '0;
    assign pod_donor_w_md_ready_o      = 1'b0;
    assign pod_donor_w_wb_valid_o      = '0;
    assign pod_donor_w_wb_ev_o         = '0;
    assign pod_donor_w_redir_valid_o   = '0;
    assign pod_donor_w_redir_pay_o     = '0;
    assign pod_donor_w_md_wb_valid_o   = 1'b0;
    assign pod_donor_w_md_wb_ev_o      = '0;
    assign pod_donor_local_issue_inc_o = 4'd0;
    assign pod_donor_local_exec_inc_o  = 4'd0;
    assign pod_donor_local_wb_inc_o    = 4'd0;
    assign pod_donor_worker_exec_inc_o = 4'd0;
    for (genvar gcd = 0; gcd < CORE_CLUSTERS; gcd++) begin : g_cnt_disp_passthru
      assign c_count_disp[gcd] = c_count[gcd];
    end
    /* verilator lint_off UNUSEDSIGNAL */
    /* verilator lint_off UNUSEDPARAM */
    wire _unused_pod_donor_off = &{1'b0, W27_POD_REMOTE_ALU_EN, pod_donor_master_en_i, pod_donor_worker_en_i,
                                   pod_donor_exit_flush_i, pod_donor_m_room0_i,
                                   pod_donor_m_room1_i, pod_donor_m_iq_cnt_i, pod_donor_m_md_ready_i,
                                   pod_donor_m_wb_valid_i, pod_donor_m_wb_ev_i,
                                   pod_donor_m_redir_valid_i, pod_donor_m_redir_pay_i,
                                   pod_donor_w_ins0_valid_i, pod_donor_w_ins0_pay_i,
                                   pod_donor_w_ins1_valid_i, pod_donor_w_ins1_pay_i,
                                   pod_donor_w_md_valid_i, pod_donor_w_md_pay_i,
                                   pod_donor_w_wu_valid_i, pod_donor_w_wu_pay_i,
                                   pod_donor_w_flush_i, pod_donor_w_pflush_v_i,
                                   pod_donor_w_pflush_head_i, pod_donor_w_pflush_keep_i,
                                   pod_donor_w_wb_ready_i, pod_donor_w_redir_ready_i,
                                   pod_donor_w_md_wb_ready_i};
    /* verilator lint_on UNUSEDPARAM */
    /* verilator lint_on UNUSEDSIGNAL */
  end else begin : g_pod_donor_clu_top
    // =========================================================================
    // Wave 25 Track B/C: True Dual-Backend Pod Physical Half-Cluster Slice
    //   - Instantiates strictly `POD_HALF_CLU` physical execution clusters/slice
    //     (1 cluster on W4 Pod, 2 clusters on W8 Pod).
    //   - SPLIT/LOCKSTEP (`!master && !worker`): folds `c_ins[k + POD_HALF_CLU]`
    //     onto local `g_cluster[k].ins1_*` with 0 combinational ready loops.
    //   - FUSED Master (`pod_donor_master_en_i`): dispatches `k + POD_HALF_CLU`
    //     + shared single-dest `UOP_MULDIV` across the 1-cycle registered Donor
    //     Ring onto `u_c1`'s physical Issue Queue, ALUs/BRU, and `u_md_unit`.
    //   - FUSED Worker (`pod_donor_worker_en_i`): executes Hart-0 donor uops on
    //     physical `g_cluster[0..POD_HALF_CLU-1]` & `u_md_unit` with mandatory
    //     `#704` exit-flush drain interlock (`pod_donor_worker_busy_o`).
    // =========================================================================
    logic [POD_HALF_CLU-1:0]       phys_ins0_v_c,   phys_ins0_rdy_w;
    logic [POD_HALF_CLU-1:0]       phys_ins1_v_c,   phys_ins1_rdy_w;
    logic [POD_HALF_CLU-1:0]       clu_busy_vec_c;
    logic [4*POD_HALF_CLU-1:0]     pod_grant_lows_c;
    logic [3:0]                    pod_grant_delta_c, pod_local_delta_c;
    logic                          pod_md_rr_q;
    /* verilator lint_off UNUSEDSIGNAL */
    wire                           _unused_pod_fab_dyn_c = &{1'b0, fab_dyn_bp_en_c};
    /* verilator lint_on UNUSEDSIGNAL */

    // Master wakeup broadcast packing (`wu`, `wu3..wu6`, `core_wux[0..CORE_EXTRA_WU-1]`)
    assign pod_donor_m_wu_valid_o[0] = wu_valid;
    assign pod_donor_m_wu_valid_o[1] = wu1_valid;
    assign pod_donor_m_wu_valid_o[2] = early_wu_c0_v_c;
    assign pod_donor_m_wu_valid_o[3] = early_wu_c1_v_c;
    assign pod_donor_m_wu_valid_o[4] = early_wu_lq_v_c;
    assign pod_donor_m_wu_pay_o[0*POD_WU_PAY_W +: POD_WU_PAY_W] = {wu_tag, wu_gen, wu_val};
    assign pod_donor_m_wu_pay_o[1*POD_WU_PAY_W +: POD_WU_PAY_W] = {wu1_tag, wu1_gen, wu1_val};
    assign pod_donor_m_wu_pay_o[2*POD_WU_PAY_W +: POD_WU_PAY_W] = {early_wu_c0_tag_c, early_wu_c0_gen_c, early_wu_c0_val_c};
    assign pod_donor_m_wu_pay_o[3*POD_WU_PAY_W +: POD_WU_PAY_W] = {early_wu_c1_tag_c, early_wu_c1_gen_c, early_wu_c1_val_c};
    assign pod_donor_m_wu_pay_o[4*POD_WU_PAY_W +: POD_WU_PAY_W] = {early_wu_lq_tag_c, early_wu_lq_gen_c, early_wu_lq_val_c};
    for (genvar gw = 0; gw < 32; gw++) begin : g_pack_m_wux
      if (gw < CORE_EXTRA_WU) begin : g_act
        assign pod_donor_m_wu_valid_o[5 + gw] = core_wux_valid[gw];
        assign pod_donor_m_wu_pay_o[(5 + gw)*POD_WU_PAY_W +: POD_WU_PAY_W] = {
            core_wux_tag[gw*CORE_TAG_W +: CORE_TAG_W],
            core_wux_gen[gw*CORE_IGEN_W +: CORE_IGEN_W],
            core_wux_val[gw*CORE_XLEN +: CORE_XLEN]
        };
      end else begin : g_tie
        assign pod_donor_m_wu_valid_o[5 + gw] = 1'b0;
        assign pod_donor_m_wu_pay_o[(5 + gw)*POD_WU_PAY_W +: POD_WU_PAY_W] = '0;
      end
    end

    assign pod_donor_m_flush_o       = cluster_flush_pulse || redirect_valid;
    assign pod_donor_m_pflush_v_o    = br_rec_fire_c;
    assign pod_donor_m_pflush_head_o = rob_head_index[0];
    assign pod_donor_m_pflush_keep_o = br_rec_keep_cnt_c;

    // Worker wakeup broadcast unpacking
    logic                           w_wu0_v, w_wu1_v, w_wu2_v, w_wu3_v, w_wu4_v;
    logic [CORE_TAG_W-1:0]          w_wu0_t, w_wu1_t, w_wu2_t, w_wu3_t, w_wu4_t;
    logic [CORE_IGEN_W-1:0]         w_wu0_g, w_wu1_g, w_wu2_g, w_wu3_g, w_wu4_g;
    logic [CORE_XLEN-1:0]           w_wu0_d, w_wu1_d, w_wu2_d, w_wu3_d, w_wu4_d;
    logic [CORE_EWU_N-1:0]          w_wux_v;
    logic [CORE_EWU_N*CORE_TAG_W-1:0]  w_wux_t;
    logic [CORE_EWU_N*CORE_IGEN_W-1:0] w_wux_g;
    logic [CORE_EWU_N*CORE_XLEN-1:0]   w_wux_d;

    assign w_wu0_v = pod_donor_w_wu_valid_i[0];
    assign w_wu1_v = pod_donor_w_wu_valid_i[1];
    assign w_wu2_v = pod_donor_w_wu_valid_i[2];
    assign w_wu3_v = pod_donor_w_wu_valid_i[3];
    assign w_wu4_v = pod_donor_w_wu_valid_i[4];
    assign {w_wu0_t, w_wu0_g, w_wu0_d} = pod_donor_w_wu_pay_i[0*POD_WU_PAY_W +: POD_WU_PAY_W];
    assign {w_wu1_t, w_wu1_g, w_wu1_d} = pod_donor_w_wu_pay_i[1*POD_WU_PAY_W +: POD_WU_PAY_W];
    assign {w_wu2_t, w_wu2_g, w_wu2_d} = pod_donor_w_wu_pay_i[2*POD_WU_PAY_W +: POD_WU_PAY_W];
    assign {w_wu3_t, w_wu3_g, w_wu3_d} = pod_donor_w_wu_pay_i[3*POD_WU_PAY_W +: POD_WU_PAY_W];
    assign {w_wu4_t, w_wu4_g, w_wu4_d} = pod_donor_w_wu_pay_i[4*POD_WU_PAY_W +: POD_WU_PAY_W];
    for (genvar gw = 0; gw < CORE_EWU_N; gw++) begin : g_unpack_w_wux
      if ((gw < CORE_EXTRA_WU) && (gw < 32)) begin : g_act
        assign w_wux_v[gw] = pod_donor_w_wu_valid_i[5 + gw];
        assign {w_wux_t[gw*CORE_TAG_W +: CORE_TAG_W],
                w_wux_g[gw*CORE_IGEN_W +: CORE_IGEN_W],
                w_wux_d[gw*CORE_XLEN +: CORE_XLEN]} =
            pod_donor_w_wu_pay_i[(5 + gw)*POD_WU_PAY_W +: POD_WU_PAY_W];
      end else begin : g_tie
        assign w_wux_v[gw] = 1'b0;
        assign w_wux_t[gw*CORE_TAG_W +: CORE_TAG_W]   = '0;
        assign w_wux_g[gw*CORE_IGEN_W +: CORE_IGEN_W] = '0;
        assign w_wux_d[gw*CORE_XLEN +: CORE_XLEN]     = '0;
      end
    end

    // =========================================================================
    // Wave 25.5 Fix 3: Combinational-Loop-Free All-Lane Branch-Local +
    // Locality-First + Producer-Affinity + Saturation-Overflow Crossbar
    //   - Upstream slots u in 0..4*POD_HALF_CLU-1:
    //       0..HALF-1      : c_ins[0..HALF-1]       (rdy = phys_ins0_rdy_w[k])
    //       HALF..2*HALF-1 : c_ins1[0..HALF-1]      (rdy = CORE_CLU_DUAL_INS & phys_ins1_rdy_w[k])
    //       2*HALF..3*HALF-1: c_ins[HALF..2*HALF-1] (rdy = pod_donor_m_room0_i[k] & !flush)
    //       3*HALF..4*HALF-1: c_ins1[HALF..2*HALF-1](rdy = CORE_CLU_DUAL_INS & pod_donor_m_room1_i[k] & !flush)
    //   - Because c_ins*_ready depends ONLY on registered IQ/ring room and
    //     count(src_fire) <= count(sink_rdy), 100% of accepted uops receive a
    //     unique ready sink with ZERO combinational loops and ZERO dropped uops.
    //   - Priority order in FUSED Master mode (`pod_donor_master_en_i && POD_STEER_MODE!=0`):
    //       (0) Shared MULDIV / FP uops stay pinned 1-to-1 on their exact local cluster.
    //       (1) ALL Branch / JAL / JALR / Fused-Branch uops across ALL lanes pin to
    //           Local Slice-0 ready sinks FIRST (eliminating +2..3c remote mispredicts!).
    //       (2) Unready Donor-Produced consumer ALU uops (`pod_tag_on_donor_q[src_tag]`)
    //           steer directly to Donor Slice-1 ready sinks for 0c intra-Worker bypass!
    //       (3) Local-Affine ALU uops fill Local Slice-0 ready sinks up to the local
    //           saturation threshold (`loc_alu_cap_v`), spilling excess ILP bursts to
    //           Donor Slice-1 ready sinks (and falling back to any free ready sink).
    // =========================================================================
    /* verilator lint_off UNUSEDPARAM */
    localparam int unsigned POD_XBAR_N       = 4 * POD_HALF_CLU;
    localparam int unsigned POD_IQ_DEPTH     = mosaic_cfg_pkg::MOSAIC_IQ_ENTRIES;
    localparam int unsigned POD_LOC_SOFT_CAP = (POD_IQ_DEPTH >= 12) ? (POD_IQ_DEPTH - 4)
                                             : ((POD_IQ_DEPTH >= 7) ? (POD_IQ_DEPTH - 3)
                                             : ((POD_IQ_DEPTH > 2)  ? (POD_IQ_DEPTH - 1) : 1));
    /* verilator lint_on UNUSEDPARAM */

    localparam int unsigned POD_W_WU_SRCS = 4 * POD_HALF_CLU + 1;
    localparam bit          POD_IS_WORKER = (HART_ID != 0);
    localparam int unsigned POD_W_REC_N   = !POD_IS_WORKER ? 0
                                          : ((POD_HALF_CLU >= 2) ? 8
                                          : ((POD_IQ_DEPTH <= 4) ? 0 : 4));
    localparam int unsigned POD_W_REC_DIM = (POD_W_REC_N > 0) ? POD_W_REC_N : 1;
    localparam int unsigned POD_W_REC_W   = (POD_W_REC_N <= 2) ? 1 : $clog2(POD_W_REC_N);

    logic [7:0]                   pod_br_thrash_q;
    wire pod_serial_br_phase_c = (POD_HALF_CLU >= 2) && !POD_IS_WORKER &&
                                 pod_donor_master_en_i &&
                                 (POD_STEER_MODE != 0) &&
                                 (pod_br_thrash_q >= 8'd32);

    // 0-cycle Intra-Worker Wakeup Broadcast + Recent-WB Insert-Snoop CAM (`u_c1` only):
    // Closes 100% of the T+2..T+5 Worker->Master->Worker wakeup round-trip blind spot across
    // wb0, wb1, fus_wb0, fus_wb1, and donated md_wb without ever dropping Master `w_wux`,
    // while pruning 100% of Worker-only wakeup/CAM gates from Master `u_c0` (`HART_ID==0`)!
    logic [POD_W_WU_SRCS-1:0]         w_loc_src_v_c;
    logic [CORE_TAG_W-1:0]            w_loc_src_t_c [0:POD_W_WU_SRCS-1];
    logic [CORE_IGEN_W-1:0]           w_loc_src_g_c [0:POD_W_WU_SRCS-1];
    logic [CORE_XLEN-1:0]             w_loc_src_d_c [0:POD_W_WU_SRCS-1];
    logic [CORE_EWU_N-1:0]            w_eff_wux_v_c;
    logic [CORE_EWU_N*CORE_TAG_W-1:0]  w_eff_wux_t_c;
    logic [CORE_EWU_N*CORE_IGEN_W-1:0] w_eff_wux_g_c;
    logic [CORE_EWU_N*CORE_XLEN-1:0]   w_eff_wux_d_c;

    /* verilator lint_off UNUSEDSIGNAL */
    logic [POD_W_REC_DIM-1:0]         w_rec_v_q;
    logic [POD_W_REC_DIM-1:0]         w_rec_in_tag_kill_c;
    logic [POD_W_REC_W-1:0]           w_rec_wr_ptr_q;
    logic [CORE_TAG_W-1:0]            w_rec_t_q [0:POD_W_REC_DIM-1];
    logic [CORE_IGEN_W-1:0]           w_rec_g_q [0:POD_W_REC_DIM-1];
    logic [CORE_XLEN-1:0]             w_rec_d_q [0:POD_W_REC_DIM-1];
    /* verilator lint_on UNUSEDSIGNAL */

    if (POD_IS_WORKER) begin : g_pod_worker_wu_ovl
      always_comb begin : comb_worker_local_wu_overlay
        logic [POD_W_WU_SRCS-1:0] inj_done_v;
        w_eff_wux_v_c = w_wux_v;
        w_eff_wux_t_c = w_wux_t;
        w_eff_wux_g_c = w_wux_g;
        w_eff_wux_d_c = w_wux_d;
        inj_done_v    = '0;
        if (pod_donor_worker_en_i && (CORE_EXTRA_WU > 0)) begin
          for (int unsigned src = 0; src < POD_W_WU_SRCS; src++) begin
            if (w_loc_src_v_c[src]) begin
              for (int unsigned s = 0; s < CORE_EWU_N; s++) begin
                if ((s < CORE_EXTRA_WU) && !inj_done_v[src] && !w_eff_wux_v_c[s]) begin
                  w_eff_wux_v_c[s]                            = 1'b1;
                  w_eff_wux_t_c[s*CORE_TAG_W +: CORE_TAG_W]   = w_loc_src_t_c[src];
                  w_eff_wux_g_c[s*CORE_IGEN_W +: CORE_IGEN_W] = w_loc_src_g_c[src];
                  w_eff_wux_d_c[s*CORE_XLEN +: CORE_XLEN]     = w_loc_src_d_c[src];
                  inj_done_v[src]                             = 1'b1;
                end
              end
            end
          end
        end
      end
    end else begin : g_pod_master_wu_passthru
      /* verilator lint_off UNUSEDSIGNAL */
      logic _unused_m_wloc_c;
      always_comb begin
        _unused_m_wloc_c = |w_loc_src_v_c;
        for (int unsigned s = 0; s < POD_W_WU_SRCS; s++) begin
          _unused_m_wloc_c ^= (^w_loc_src_t_c[s]) ^ (^w_loc_src_g_c[s]) ^ (^w_loc_src_d_c[s]);
        end
      end
      /* verilator lint_on UNUSEDSIGNAL */
      assign w_eff_wux_v_c = w_wux_v;
      assign w_eff_wux_t_c = w_wux_t;
      assign w_eff_wux_g_c = w_wux_g;
      assign w_eff_wux_d_c = w_wux_d;
    end

    if (POD_W_REC_N > 0) begin : g_pod_w_rec_cam
      // Wave 27.3A P0 Fix: Bound Worker recent-WB CAM lifetime (`w_rec_ttl_q` = 15 cyc)
      // and invalidate matching tags on any incoming Worker producer insert so 3-bit
      // `CORE_IGEN_W` wraparound across long flush-free loops can NEVER alias a stale WB.
      localparam int unsigned POD_MD_DTAG_LSB = CORE_IGEN_W + CORE_TAG_W + CORE_XLEN + 3 + CORE_IGEN_W;
      logic [3:0] w_rec_ttl_q [0:POD_W_REC_DIM-1];

      always_comb begin : comb_w_rec_tag_kill
        logic [CORE_TAG_W-1:0] md_dt_v;
        logic [CORE_TAG_W-1:0] d0_v, d1_v;
        md_dt_v = pod_donor_w_md_pay_i[POD_MD_DTAG_LSB +: CORE_TAG_W];
        d0_v    = '0;
        d1_v    = '0;
        w_rec_in_tag_kill_c = '0;
        if (pod_donor_worker_en_i) begin
          for (int unsigned ri = 0; ri < POD_W_REC_DIM; ri++) begin
            if (w_rec_v_q[ri]) begin
              for (int unsigned k = 0; k < POD_HALF_CLU; k++) begin
                d0_v = pod_donor_w_ins0_pay_i[k*POD_INS_PAY_W + CORE_IGEN_W +: CORE_TAG_W];
                d1_v = pod_donor_w_ins1_pay_i[k*POD_INS_PAY_W + CORE_IGEN_W +: CORE_TAG_W];
                if (pod_donor_w_ins0_valid_i[k] && (d0_v != {CORE_TAG_W{1'b0}}) && (d0_v == w_rec_t_q[ri])) begin
                  w_rec_in_tag_kill_c[ri] = 1'b1;
                end
                if (CORE_CLU_DUAL_INS && pod_donor_w_ins1_valid_i[k] && (d1_v != {CORE_TAG_W{1'b0}}) && (d1_v == w_rec_t_q[ri])) begin
                  w_rec_in_tag_kill_c[ri] = 1'b1;
                end
              end
              if (pod_donor_w_md_valid_i && (md_dt_v != {CORE_TAG_W{1'b0}}) && (md_dt_v == w_rec_t_q[ri])) begin
                w_rec_in_tag_kill_c[ri] = 1'b1;
              end
            end
          end
        end
      end

      always_ff @(posedge clk) begin : ff_w_rec_ctrl
        logic [3:0] push_cnt_v;
        if (rst || !pod_donor_worker_en_i || pod_donor_w_flush_i ||
            pod_donor_w_pflush_v_i || pod_donor_exit_flush_i) begin
          w_rec_v_q      <= '0;
          w_rec_wr_ptr_q <= '0;
          for (int unsigned ri = 0; ri < POD_W_REC_DIM; ri++) begin
            w_rec_ttl_q[ri] <= 4'd0;
          end
        end else begin
          for (int unsigned ri = 0; ri < POD_W_REC_DIM; ri++) begin
            if (w_rec_v_q[ri]) begin
              if (w_rec_in_tag_kill_c[ri] || (w_rec_ttl_q[ri] == 4'd0)) begin
                w_rec_v_q[ri]   <= 1'b0;
                w_rec_ttl_q[ri] <= 4'd0;
              end else begin
                w_rec_ttl_q[ri] <= w_rec_ttl_q[ri] - 4'd1;
              end
            end
          end
          push_cnt_v = 4'd0;
          for (int unsigned src = 0; src < POD_W_WU_SRCS; src++) begin
            if (w_loc_src_v_c[src] && (push_cnt_v < 4'd4)) begin
              w_rec_v_q[w_rec_wr_ptr_q + push_cnt_v[POD_W_REC_W-1:0]]   <= 1'b1;
              w_rec_ttl_q[w_rec_wr_ptr_q + push_cnt_v[POD_W_REC_W-1:0]] <= 4'd15;
              push_cnt_v = push_cnt_v + 4'd1;
            end
          end
          w_rec_wr_ptr_q <= w_rec_wr_ptr_q + push_cnt_v[POD_W_REC_W-1:0];
        end
      end

      always_ff @(posedge clk) begin : ff_w_rec_pay
        logic [3:0] push_cnt_v;
        push_cnt_v = 4'd0;
        if (pod_donor_worker_en_i) begin
          for (int unsigned src = 0; src < POD_W_WU_SRCS; src++) begin
            if (w_loc_src_v_c[src] && (push_cnt_v < 4'd4)) begin
              w_rec_t_q[w_rec_wr_ptr_q + push_cnt_v[POD_W_REC_W-1:0]] <= w_loc_src_t_c[src];
              w_rec_g_q[w_rec_wr_ptr_q + push_cnt_v[POD_W_REC_W-1:0]] <= w_loc_src_g_c[src];
              w_rec_d_q[w_rec_wr_ptr_q + push_cnt_v[POD_W_REC_W-1:0]] <= w_loc_src_d_c[src];
              push_cnt_v = push_cnt_v + 4'd1;
            end
          end
        end
      end
    end else begin : g_no_pod_w_rec_cam
      assign w_rec_v_q           = '0;
      assign w_rec_in_tag_kill_c = '0;
      assign w_rec_wr_ptr_q      = '0;
      for (genvar gr = 0; gr < POD_W_REC_DIM; gr++) begin : g_tie_w_rec
        assign w_rec_t_q[gr] = '0;
        assign w_rec_g_q[gr] = '0;
        assign w_rec_d_q[gr] = '0;
      end
    end
    logic [POD_XBAR_N-1:0]        xb_sink_rdy_c;
    logic [POD_XBAR_N-1:0]        xb_dst_v_c;
    logic [POD_INS_PAY_W-1:0]     xb_dst_pay_c  [0:POD_XBAR_N-1];
    logic [POD_HALF_CLU-1:0]      xb_fold_loc_c;
    logic [POD_HALF_CLU-1:0]      xb_rem_borrow_c;

    // Wave 27 Phase 27.3 Track 27.3A: Controlled minimal remote-ALU steer
    // (gated strictly by W27_POD_REMOTE_ALU_EN, default 1'b0 = bit-exact off).
    // Keeps compare/branch/memory producer chains and immediate local consumers
    // local; allows 2-source-ready independent ALU uops to borrow idle remote
    // port 0 without globally relaxing pod_br_thrash_q (+128 unchanged).
    function automatic logic pod_alu_is_cmp_fn(input mosaic_pkg::alu_op_e op);
      pod_alu_is_cmp_fn = (op == mosaic_pkg::ALU_SLT)       ||
                          (op == mosaic_pkg::ALU_SLTU)      ||
                          (op == mosaic_pkg::ALU_CZERO_EQZ) ||
                          (op == mosaic_pkg::ALU_CZERO_NEZ) ||
                          (op == mosaic_pkg::ALU_MIN)       ||
                          (op == mosaic_pkg::ALU_MINU)      ||
                          (op == mosaic_pkg::ALU_MAX)       ||
                          (op == mosaic_pkg::ALU_MAXU);
    endfunction

    /* verilator lint_off UNUSEDSIGNAL */
    logic [CORE_PRF_N-1:0]        pod_rem_crit_tag_q;
    logic [CORE_PRF_N-1:0]        pod_rem_imm_cons_q;
    /* verilator lint_on UNUSEDSIGNAL */

    if (W27_POD_REMOTE_ALU_EN && (POD_HALF_CLU >= 2) && !POD_IS_WORKER) begin : g_pod_rem_tag_track
      always_ff @(posedge clk) begin : ff_pod_rem_tag_track
        if (rst || !pod_donor_master_en_i || cluster_flush_pulse || redirect_valid) begin
          pod_rem_crit_tag_q <= '0;
          pod_rem_imm_cons_q <= '0;
        end else begin
          for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
            if (rob_alloc_valid[a] && rob_alloc_ok[a] && ren_alloc_new_valid[a] &&
                !ren_alloc_is_x0[a] && !ren_alloc_is_fp[a] &&
                (int'(ren_new_tag_disp[a]) < CORE_PRF_N)) begin
              pod_rem_crit_tag_q[ren_new_tag_disp[a]] <= 1'b0;
              pod_rem_imm_cons_q[ren_new_tag_disp[a]] <= 1'b0;
            end
          end
          for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
            if (rob_alloc_valid[a] && rob_alloc_ok[a]) begin
              logic is_crit_cons_v;
              is_crit_cons_v = dbuf_ctl_disp[a].is_branch ||
                               dbuf_ctl_disp[a].is_jal    ||
                               dbuf_ctl_disp[a].is_jalr   ||
                               dbuf_ctl_disp[a].is_fused  ||
                               (dbuf_ctl_disp[a].mem_kind != mosaic_pkg::MEM_NONE) ||
                               dbuf_ctl_disp[a].is_system ||
                               dbuf_ctl_disp[a].is_vec    ||
                               dbuf_ctl_disp[a].is_fp     ||
                               dbuf_ctl_disp[a].is_muldiv ||
                               (dbuf_ctl_disp[a].uses_alu &&
                                pod_alu_is_cmp_fn(dbuf_ctl_disp[a].alu_op));
              if (is_crit_cons_v) begin
                for (int unsigned s = 0; s < 3; s++) begin
                  if (!ren_rs_is_x0[3*a + s] && !ren_rs_is_fp[3*a + s] &&
                      (int'(ren_rs_tag[3*a + s]) < CORE_PRF_N)) begin
                    pod_rem_crit_tag_q[ren_rs_tag[3*a + s]] <= 1'b1;
                  end
                end
              end
              for (int unsigned p = 0; p < CORE_ALLOC_N; p++) begin
                if ((p < a) && rob_alloc_valid[p] && rob_alloc_ok[p] &&
                    ren_alloc_new_valid[p] && !ren_alloc_is_x0[p] && !ren_alloc_is_fp[p] &&
                    (int'(ren_new_tag_disp[p]) < CORE_PRF_N)) begin
                  if ((!ren_rs_is_x0[3*a + 0] && !ren_rs_is_fp[3*a + 0] &&
                       (ren_rs_tag[3*a + 0] == ren_new_tag_disp[p])) ||
                      (!ren_rs_is_x0[3*a + 1] && !ren_rs_is_fp[3*a + 1] &&
                       (ren_rs_tag[3*a + 1] == ren_new_tag_disp[p])) ||
                      (!ren_rs_is_x0[3*a + 2] && !ren_rs_is_fp[3*a + 2] &&
                       (ren_rs_tag[3*a + 2] == ren_new_tag_disp[p]))) begin
                    pod_rem_imm_cons_q[ren_new_tag_disp[p]] <= 1'b1;
                    if (is_crit_cons_v) begin
                      pod_rem_crit_tag_q[ren_new_tag_disp[p]] <= 1'b1;
                    end
                  end
                end
              end
            end
          end
        end
      end
    end else begin : g_no_pod_rem_tag_track
      assign pod_rem_crit_tag_q = '0;
      assign pod_rem_imm_cons_q = '0;
    end

    for (genvar gx = 0; gx < POD_HALF_CLU; gx++) begin : g_xb_pack
      localparam int unsigned HX = gx + POD_HALF_CLU;
      // Gate Donor-ring spill ports (`dnr_r0_c`/`dnr_r1_c`) during high-mispredict serial branch
      // phases until ALL Local Slice-0 clusters genuinely saturate (`c_count == POD_IQ_DEPTH`) and
      // Donor IQ `gx` is empty, preventing `hx` from leaking serial branch-producer chains onto
      // the +3c Donor Ring while Local Slice 0 still has open 4-ALU local capacity!
      wire dnr_spill_en_c = !pod_serial_br_phase_c ||
                            ((c_count[0] >= 32'(POD_IQ_DEPTH)) &&
                             (c_count[POD_HALF_CLU-1] >= 32'(POD_IQ_DEPTH)) &&
                             (pod_donor_m_iq_cnt_i[gx*8 +: 8] == 8'd0));
      wire dnr_r0_c = dnr_spill_en_c && pod_donor_m_room0_i[gx] && !br_rec_fire_c && !redirect_valid;
      wire dnr_r1_c = !pod_serial_br_phase_c && dnr_spill_en_c && CORE_CLU_DUAL_INS &&
                      pod_donor_m_room1_i[gx] && !br_rec_fire_c && !redirect_valid;
      wire loc_r1_c = CORE_CLU_DUAL_INS && phys_ins1_rdy_w[gx];

      // Purely registered Locality-First Fold Permutation on W8 Pod (`POD_HALF_CLU >= 2`):
      // While Local Cluster `gx` has headroom (`c_count[gx] < POD_LOC_SOFT_CAP`), fold `u_disp`'s
      // primary walk port `c_ins[HX]` directly onto `Local[gx].ins1` (0c local execution, 0 ready
      // starvation!) and map wide-bundle overflow `c_ins1[gx]` onto `Donor[gx].ins0`; once Local
      // Cluster `gx` reaches `POD_LOC_SOFT_CAP`, unfold `c_ins[HX]` onto `Donor[gx].ins0`!
      assign xb_fold_loc_c[gx] = (POD_HALF_CLU >= 2) && CORE_CLU_DUAL_INS &&
                                 pod_donor_master_en_i && (POD_STEER_MODE != 0) &&
                                 loc_r1_c &&
                                 (c_count[gx] < 32'(pod_serial_br_phase_c ? (POD_IQ_DEPTH - 1) : POD_LOC_SOFT_CAP));

      assign xb_sink_rdy_c[gx]                  = phys_ins0_rdy_w[gx];
      assign xb_sink_rdy_c[POD_HALF_CLU + gx]   = loc_r1_c;
      assign xb_sink_rdy_c[2*POD_HALF_CLU + gx] = dnr_r0_c;
      assign xb_sink_rdy_c[3*POD_HALF_CLU + gx] = dnr_r1_c;

      wire [POD_INS_PAY_W-1:0] pay_c0_c = {
          c_ins_uop[gx], c_ins_meta[gx], c_ins_imm[gx],
          c_s1_tag[gx], c_s1_gen[gx], c_s1_rdy[gx], c_s1_val[gx],
          c_s2_tag[gx], c_s2_gen[gx], c_s2_rdy[gx], c_s2_val[gx],
          c_s3_tag[gx], c_s3_gen[gx], c_s3_rdy[gx], c_s3_val[gx],
          c_dst_tag[gx], c_dst_gen[gx]
      };
      wire [POD_INS_PAY_W-1:0] pay_c1_c = {
          c_ins1_uop[gx], c_ins1_meta[gx], c_ins1_imm[gx],
          c_ins1_s1_tag[gx], c_ins1_s1_gen[gx], c_ins1_s1_rdy[gx], c_ins1_s1_val[gx],
          c_ins1_s2_tag[gx], c_ins1_s2_gen[gx], c_ins1_s2_rdy[gx], c_ins1_s2_val[gx],
          c_ins1_s3_tag[gx], c_ins1_s3_gen[gx], c_ins1_s3_rdy[gx], c_ins1_s3_val[gx],
          c_ins1_dst_tag[gx], c_ins1_dst_gen[gx]
      };
      wire [POD_INS_PAY_W-1:0] pay_h0_c = {
          c_ins_uop[HX], c_ins_meta[HX], c_ins_imm[HX],
          c_s1_tag[HX], c_s1_gen[HX], c_s1_rdy[HX], c_s1_val[HX],
          c_s2_tag[HX], c_s2_gen[HX], c_s2_rdy[HX], c_s2_val[HX],
          c_s3_tag[HX], c_s3_gen[HX], c_s3_rdy[HX], c_s3_val[HX],
          c_dst_tag[HX], c_dst_gen[HX]
      };
      wire [POD_INS_PAY_W-1:0] pay_h1_c = {
          c_ins1_uop[HX], c_ins1_meta[HX], c_ins1_imm[HX],
          c_ins1_s1_tag[HX], c_ins1_s1_gen[HX], c_ins1_s1_rdy[HX], c_ins1_s1_val[HX],
          c_ins1_s2_tag[HX], c_ins1_s2_gen[HX], c_ins1_s2_rdy[HX], c_ins1_s2_val[HX],
          c_ins1_s3_tag[HX], c_ins1_s3_gen[HX], c_ins1_s3_rdy[HX], c_ins1_s3_val[HX],
          c_ins1_dst_tag[HX], c_ins1_dst_gen[HX]
      };

      wire fire_c0_c   = c_ins_valid[gx] && !c_ins_is_elim_c[gx];
      wire fire_c1_c   = CORE_CLU_DUAL_INS && c_ins1_valid[gx] && !c_ins1_is_elim_c[gx];
      wire fire_h0_c   = c_ins_valid[HX] && !c_ins_is_elim_c[HX];
      wire fire_h1_c   = CORE_CLU_DUAL_INS && c_ins1_valid[HX] && !c_ins1_is_elim_c[HX];
      wire c1_is_pin_c = (c_ins1_meta[gx].class_ == mosaic_uop_pkg::UOP_MULDIV) ||
                         (c_ins1_meta[gx].class_ == mosaic_uop_pkg::UOP_FP) ||
                         ((c_ins1_meta[gx].class_ != mosaic_uop_pkg::UOP_ALU) &&
                          (c_ins1_meta[gx].class_ != mosaic_uop_pkg::UOP_BRANCH));
      // Only unfold for c1_is_pin_c when BOTH loc_r1_c and dnr_r0_c are 1, preserving
      // exact 1-to-1 equivalence between c_ins*_ready and xb_dst_v_c (0 drops, 0 dups)!
      wire can_unfold_pin_c = loc_r1_c && dnr_r0_c && fire_c1_c && c1_is_pin_c;
      wire fold_eff_c       = xb_fold_loc_c[gx] && !can_unfold_pin_c;

      logic rem_borrow_h0_c;
      logic rem_borrow_c0_c;
      logic rem_swap_c1_h0_c;

      if (W27_POD_REMOTE_ALU_EN && (POD_HALF_CLU >= 2) && !POD_IS_WORKER) begin : g_rem_alu_steer
        logic c0_same_cons_c, h0_same_cons_c, c1_same_cons_c;
        logic c0_crit_or_imm_c, h0_crit_or_imm_c, c1_crit_or_imm_c;
        logic c0_rem_elig_c, h0_rem_elig_c, c1_rem_elig_c;
        logic rem_p0_avail_c, rem_loc_press_c;

        always_comb begin : comb_rem_same_cons
          c0_same_cons_c = 1'b0;
          h0_same_cons_c = 1'b0;
          c1_same_cons_c = 1'b0;
          for (int unsigned k = 0; k < CORE_CLUSTERS; k++) begin
            if (c_ins_valid[k] && !c_ins_is_elim_c[k]) begin
              if ((k != gx) && (c_dst_tag[gx] != {CORE_TAG_W{1'b0}}) &&
                  (((c_s1_tag[k] == c_dst_tag[gx]) && (c_s1_gen[k] == c_dst_gen[gx])) ||
                   ((c_s2_tag[k] == c_dst_tag[gx]) && (c_s2_gen[k] == c_dst_gen[gx])) ||
                   (c_ins_meta[k].uses_rs3 && (c_s3_tag[k] == c_dst_tag[gx]) && (c_s3_gen[k] == c_dst_gen[gx])))) begin
                c0_same_cons_c = 1'b1;
              end
              if ((k != HX) && (c_dst_tag[HX] != {CORE_TAG_W{1'b0}}) &&
                  (((c_s1_tag[k] == c_dst_tag[HX]) && (c_s1_gen[k] == c_dst_gen[HX])) ||
                   ((c_s2_tag[k] == c_dst_tag[HX]) && (c_s2_gen[k] == c_dst_gen[HX])) ||
                   (c_ins_meta[k].uses_rs3 && (c_s3_tag[k] == c_dst_tag[HX]) && (c_s3_gen[k] == c_dst_gen[HX])))) begin
                h0_same_cons_c = 1'b1;
              end
              if ((c_ins1_dst_tag[gx] != {CORE_TAG_W{1'b0}}) &&
                  (((c_s1_tag[k] == c_ins1_dst_tag[gx]) && (c_s1_gen[k] == c_ins1_dst_gen[gx])) ||
                   ((c_s2_tag[k] == c_ins1_dst_tag[gx]) && (c_s2_gen[k] == c_ins1_dst_gen[gx])) ||
                   (c_ins_meta[k].uses_rs3 && (c_s3_tag[k] == c_ins1_dst_tag[gx]) && (c_s3_gen[k] == c_ins1_dst_gen[gx])))) begin
                c1_same_cons_c = 1'b1;
              end
            end
            if (CORE_CLU_DUAL_INS && c_ins1_valid[k] && !c_ins1_is_elim_c[k]) begin
              if ((c_dst_tag[gx] != {CORE_TAG_W{1'b0}}) &&
                  (((c_ins1_s1_tag[k] == c_dst_tag[gx]) && (c_ins1_s1_gen[k] == c_dst_gen[gx])) ||
                   ((c_ins1_s2_tag[k] == c_dst_tag[gx]) && (c_ins1_s2_gen[k] == c_dst_gen[gx])) ||
                   (c_ins1_meta[k].uses_rs3 && (c_ins1_s3_tag[k] == c_dst_tag[gx]) && (c_ins1_s3_gen[k] == c_dst_gen[gx])))) begin
                c0_same_cons_c = 1'b1;
              end
              if ((c_dst_tag[HX] != {CORE_TAG_W{1'b0}}) &&
                  (((c_ins1_s1_tag[k] == c_dst_tag[HX]) && (c_ins1_s1_gen[k] == c_dst_gen[HX])) ||
                   ((c_ins1_s2_tag[k] == c_dst_tag[HX]) && (c_ins1_s2_gen[k] == c_dst_gen[HX])) ||
                   (c_ins1_meta[k].uses_rs3 && (c_ins1_s3_tag[k] == c_dst_tag[HX]) && (c_ins1_s3_gen[k] == c_dst_gen[HX])))) begin
                h0_same_cons_c = 1'b1;
              end
              if ((k != gx) && (c_ins1_dst_tag[gx] != {CORE_TAG_W{1'b0}}) &&
                  (((c_ins1_s1_tag[k] == c_ins1_dst_tag[gx]) && (c_ins1_s1_gen[k] == c_ins1_dst_gen[gx])) ||
                   ((c_ins1_s2_tag[k] == c_ins1_dst_tag[gx]) && (c_ins1_s2_gen[k] == c_ins1_dst_gen[gx])) ||
                   (c_ins1_meta[k].uses_rs3 && (c_ins1_s3_tag[k] == c_ins1_dst_tag[gx]) && (c_ins1_s3_gen[k] == c_ins1_dst_gen[gx])))) begin
                c1_same_cons_c = 1'b1;
              end
            end
          end
          if (disp_mem_valid && !disp_mem_data_valid) begin
            if ((c_dst_tag[gx] != {CORE_TAG_W{1'b0}}) && (disp_mem_data_tag == c_dst_tag[gx]) && (disp_mem_data_gen == c_dst_gen[gx])) c0_same_cons_c = 1'b1;
            if ((c_dst_tag[HX] != {CORE_TAG_W{1'b0}}) && (disp_mem_data_tag == c_dst_tag[HX]) && (disp_mem_data_gen == c_dst_gen[HX])) h0_same_cons_c = 1'b1;
            if ((c_ins1_dst_tag[gx] != {CORE_TAG_W{1'b0}}) && (disp_mem_data_tag == c_ins1_dst_tag[gx]) && (disp_mem_data_gen == c_ins1_dst_gen[gx])) c1_same_cons_c = 1'b1;
          end
          if (CORE_DUAL_MEM && disp_mem2_valid && !disp_mem2_data_valid) begin
            if ((c_dst_tag[gx] != {CORE_TAG_W{1'b0}}) && (disp_mem2_data_tag == c_dst_tag[gx]) && (disp_mem2_data_gen == c_dst_gen[gx])) c0_same_cons_c = 1'b1;
            if ((c_dst_tag[HX] != {CORE_TAG_W{1'b0}}) && (disp_mem2_data_tag == c_dst_tag[HX]) && (disp_mem2_data_gen == c_dst_gen[HX])) h0_same_cons_c = 1'b1;
            if ((c_ins1_dst_tag[gx] != {CORE_TAG_W{1'b0}}) && (disp_mem2_data_tag == c_ins1_dst_tag[gx]) && (disp_mem2_data_gen == c_ins1_dst_gen[gx])) c1_same_cons_c = 1'b1;
          end
          if (CORE_LSU_2L1S && disp_mem3_valid && !disp_mem3_data_valid) begin
            if ((c_dst_tag[gx] != {CORE_TAG_W{1'b0}}) && (disp_mem3_data_tag == c_dst_tag[gx]) && (disp_mem3_data_gen == c_dst_gen[gx])) c0_same_cons_c = 1'b1;
            if ((c_dst_tag[HX] != {CORE_TAG_W{1'b0}}) && (disp_mem3_data_tag == c_dst_tag[HX]) && (disp_mem3_data_gen == c_dst_gen[HX])) h0_same_cons_c = 1'b1;
            if ((c_ins1_dst_tag[gx] != {CORE_TAG_W{1'b0}}) && (disp_mem3_data_tag == c_ins1_dst_tag[gx]) && (disp_mem3_data_gen == c_ins1_dst_gen[gx])) c1_same_cons_c = 1'b1;
          end
        end

        assign c0_crit_or_imm_c = (c_dst_tag[gx] != {CORE_TAG_W{1'b0}}) &&
                                  (int'(c_dst_tag[gx]) < CORE_PRF_N) &&
                                  (pod_rem_crit_tag_q[c_dst_tag[gx]] || pod_rem_imm_cons_q[c_dst_tag[gx]]);
        assign h0_crit_or_imm_c = (c_dst_tag[HX] != {CORE_TAG_W{1'b0}}) &&
                                  (int'(c_dst_tag[HX]) < CORE_PRF_N) &&
                                  (pod_rem_crit_tag_q[c_dst_tag[HX]] || pod_rem_imm_cons_q[c_dst_tag[HX]]);
        assign c1_crit_or_imm_c = (c_ins1_dst_tag[gx] != {CORE_TAG_W{1'b0}}) &&
                                  (int'(c_ins1_dst_tag[gx]) < CORE_PRF_N) &&
                                  (pod_rem_crit_tag_q[c_ins1_dst_tag[gx]] || pod_rem_imm_cons_q[c_ins1_dst_tag[gx]]);

        assign c0_rem_elig_c = fire_c0_c &&
                               (c_ins_meta[gx].class_ == mosaic_uop_pkg::UOP_ALU) &&
                               !c_ins_meta[gx].is_fused &&
                               !pod_alu_is_cmp_fn(c_ins_meta[gx].alu_op) &&
                               c_s1_rdy[gx] && c_s2_rdy[gx] && (!c_ins_meta[gx].uses_rs3 || c_s3_rdy[gx]) &&
                               !c0_crit_or_imm_c && !c0_same_cons_c;
        assign h0_rem_elig_c = fire_h0_c &&
                               (c_ins_meta[HX].class_ == mosaic_uop_pkg::UOP_ALU) &&
                               !c_ins_meta[HX].is_fused &&
                               !pod_alu_is_cmp_fn(c_ins_meta[HX].alu_op) &&
                               c_s1_rdy[HX] && c_s2_rdy[HX] && (!c_ins_meta[HX].uses_rs3 || c_s3_rdy[HX]) &&
                               !h0_crit_or_imm_c && !h0_same_cons_c;
        assign c1_rem_elig_c = fire_c1_c &&
                               (c_ins1_meta[gx].class_ == mosaic_uop_pkg::UOP_ALU) &&
                               !c_ins1_meta[gx].is_fused &&
                               !pod_alu_is_cmp_fn(c_ins1_meta[gx].alu_op) &&
                               c_ins1_s1_rdy[gx] && c_ins1_s2_rdy[gx] && (!c_ins1_meta[gx].uses_rs3 || c_ins1_s3_rdy[gx]) &&
                               !c1_crit_or_imm_c && !c1_same_cons_c;

        // Borrow idle/available remote port 0 during serial-branch throttle without relaxing +128
        assign rem_p0_avail_c   = pod_donor_master_en_i && pod_serial_br_phase_c &&
                                  xb_fold_loc_c[gx] && !dnr_r0_c &&
                                  pod_donor_m_room0_i[gx] && !br_rec_fire_c && !redirect_valid &&
                                  (pod_donor_m_iq_cnt_i[gx*8 +: 8] <= 8'd2);
        assign rem_loc_press_c  = (c_count[gx] >= 32'd2) ||
                                  (fire_c0_c && fire_h0_c && (c_count[gx] >= 32'd1));
        assign rem_borrow_h0_c  = rem_p0_avail_c && rem_loc_press_c &&
                                  h0_rem_elig_c && xb_sink_rdy_c[POD_HALF_CLU + gx];
        assign rem_borrow_c0_c  = rem_p0_avail_c && rem_loc_press_c && !rem_borrow_h0_c &&
                                  c0_rem_elig_c && xb_sink_rdy_c[gx];
        // Outside serial-branch phase, keep non-eligible c1 (branch/compare/critical chain) local
        // by swapping with eligible h0 whenever both Local.ins1 and Donor.ins0 are ready.
        assign rem_swap_c1_h0_c = fold_eff_c && loc_r1_c && dnr_r0_c &&
                                  fire_c1_c && !c1_rem_elig_c && h0_rem_elig_c;
      end else begin : g_no_rem_alu_steer
        assign rem_borrow_h0_c  = 1'b0;
        assign rem_borrow_c0_c  = 1'b0;
        assign rem_swap_c1_h0_c = 1'b0;
      end

      wire fold_eff2_c = fold_eff_c && !rem_swap_c1_h0_c;
      assign xb_rem_borrow_c[gx] = rem_borrow_h0_c || rem_borrow_c0_c;

      assign xb_dst_v_c[gx]                  = rem_borrow_c0_c ? 1'b0 : (fire_c0_c && xb_sink_rdy_c[gx]);
      assign xb_dst_v_c[POD_HALF_CLU + gx]   = rem_borrow_h0_c ? 1'b0
                                             : ((fold_eff2_c ? fire_h0_c : fire_c1_c) && xb_sink_rdy_c[POD_HALF_CLU + gx]);
      assign xb_dst_v_c[2*POD_HALF_CLU + gx] = (rem_borrow_h0_c || rem_borrow_c0_c) ? 1'b1
                                             : ((fold_eff2_c ? fire_c1_c : fire_h0_c) && xb_sink_rdy_c[2*POD_HALF_CLU + gx]);
      assign xb_dst_v_c[3*POD_HALF_CLU + gx] = fire_h1_c && xb_sink_rdy_c[3*POD_HALF_CLU + gx];

      assign xb_dst_pay_c[gx]                  = pay_c0_c;
      assign xb_dst_pay_c[POD_HALF_CLU + gx]   = fold_eff2_c ? pay_h0_c : pay_c1_c;
      assign xb_dst_pay_c[2*POD_HALF_CLU + gx] = rem_borrow_h0_c ? pay_h0_c
                                               : (rem_borrow_c0_c ? pay_c0_c
                                                  : (fold_eff2_c ? pay_c1_c : pay_h0_c));
      assign xb_dst_pay_c[3*POD_HALF_CLU + gx] = pay_h1_c;
    end

    for (genvar c = 0; c < POD_HALF_CLU; c++) begin : g_cluster
      localparam int unsigned H = c + POD_HALF_CLU;

      // Unpack incoming Worker insert payloads
      logic [CORE_UOP_ID_W-1:0]  w0_uop,    w1_uop;
      mosaic_uop_pkg::uop_meta_t w0_meta,   w1_meta;
      logic [CORE_XLEN-1:0]      w0_imm,    w1_imm;
      logic [CORE_TAG_W-1:0]     w0_s1_t,   w1_s1_t, w0_s2_t, w1_s2_t, w0_s3_t, w1_s3_t, w0_dst_t, w1_dst_t;
      logic [CORE_IGEN_W-1:0]    w0_s1_g,   w1_s1_g, w0_s2_g, w1_s2_g, w0_s3_g, w1_s3_g, w0_dst_g, w1_dst_g;
      logic                      w0_s1_r,   w1_s1_r, w0_s2_r, w1_s2_r, w0_s3_r, w1_s3_r;
      logic [CORE_XLEN-1:0]      w0_s1_v,   w1_s1_v, w0_s2_v, w1_s2_v, w0_s3_v, w1_s3_v;

      // Unpack crossbar-steered Local Master insert payloads
      logic [CORE_UOP_ID_W-1:0]  m0_uop,    m1_uop;
      mosaic_uop_pkg::uop_meta_t m0_meta,   m1_meta;
      logic [CORE_XLEN-1:0]      m0_imm,    m1_imm;
      logic [CORE_TAG_W-1:0]     m0_s1_t,   m1_s1_t, m0_s2_t, m1_s2_t, m0_s3_t, m1_s3_t, m0_dst_t, m1_dst_t;
      logic [CORE_IGEN_W-1:0]    m0_s1_g,   m1_s1_g, m0_s2_g, m1_s2_g, m0_s3_g, m1_s3_g, m0_dst_g, m1_dst_g;
      logic                      m0_s1_r,   m1_s1_r, m0_s2_r, m1_s2_r, m0_s3_r, m1_s3_r;
      logic [CORE_XLEN-1:0]      m0_s1_v,   m1_s1_v, m0_s2_v, m1_s2_v, m0_s3_v, m1_s3_v;

      assign {w0_uop, w0_meta, w0_imm,
              w0_s1_t, w0_s1_g, w0_s1_r, w0_s1_v,
              w0_s2_t, w0_s2_g, w0_s2_r, w0_s2_v,
              w0_s3_t, w0_s3_g, w0_s3_r, w0_s3_v,
              w0_dst_t, w0_dst_g} = pod_donor_w_ins0_pay_i[c*POD_INS_PAY_W +: POD_INS_PAY_W];
      assign {w1_uop, w1_meta, w1_imm,
              w1_s1_t, w1_s1_g, w1_s1_r, w1_s1_v,
              w1_s2_t, w1_s2_g, w1_s2_r, w1_s2_v,
              w1_s3_t, w1_s3_g, w1_s3_r, w1_s3_v,
              w1_dst_t, w1_dst_g} = pod_donor_w_ins1_pay_i[c*POD_INS_PAY_W +: POD_INS_PAY_W];

      assign {m0_uop, m0_meta, m0_imm,
              m0_s1_t, m0_s1_g, m0_s1_r, m0_s1_v,
              m0_s2_t, m0_s2_g, m0_s2_r, m0_s2_v,
              m0_s3_t, m0_s3_g, m0_s3_r, m0_s3_v,
              m0_dst_t, m0_dst_g} = xb_dst_pay_c[c];
      assign {m1_uop, m1_meta, m1_imm,
              m1_s1_t, m1_s1_g, m1_s1_r, m1_s1_v,
              m1_s2_t, m1_s2_g, m1_s2_r, m1_s2_v,
              m1_s3_t, m1_s3_g, m1_s3_r, m1_s3_v,
              m1_dst_t, m1_dst_g} = xb_dst_pay_c[POD_HALF_CLU + c];

      logic                      w0_s1_r_eff, w0_s2_r_eff, w0_s3_r_eff;
      logic [CORE_XLEN-1:0]      w0_s1_v_eff, w0_s2_v_eff, w0_s3_v_eff;
      logic                      w1_s1_r_eff, w1_s2_r_eff, w1_s3_r_eff;
      logic [CORE_XLEN-1:0]      w1_s1_v_eff, w1_s2_v_eff, w1_s3_v_eff;

      always_comb begin : comb_w_ins_rec_snoop
        w0_s1_r_eff = w0_s1_r; w0_s1_v_eff = w0_s1_v;
        w0_s2_r_eff = w0_s2_r; w0_s2_v_eff = w0_s2_v;
        w0_s3_r_eff = w0_s3_r; w0_s3_v_eff = w0_s3_v;
        w1_s1_r_eff = w1_s1_r; w1_s1_v_eff = w1_s1_v;
        w1_s2_r_eff = w1_s2_r; w1_s2_v_eff = w1_s2_v;
        w1_s3_r_eff = w1_s3_r; w1_s3_v_eff = w1_s3_v;
        if ((POD_W_REC_N > 0) && pod_donor_worker_en_i) begin
          for (int unsigned ri = 0; ri < POD_W_REC_DIM; ri++) begin
            if (w_rec_v_q[ri] && !w_rec_in_tag_kill_c[ri]) begin
              if (!w0_s1_r_eff && (w0_s1_t == w_rec_t_q[ri]) && (w0_s1_g == w_rec_g_q[ri])) begin
                w0_s1_r_eff = 1'b1; w0_s1_v_eff = w_rec_d_q[ri];
              end
              if (!w0_s2_r_eff && (w0_s2_t == w_rec_t_q[ri]) && (w0_s2_g == w_rec_g_q[ri])) begin
                w0_s2_r_eff = 1'b1; w0_s2_v_eff = w_rec_d_q[ri];
              end
              if (!w0_s3_r_eff && (w0_s3_t == w_rec_t_q[ri]) && (w0_s3_g == w_rec_g_q[ri])) begin
                w0_s3_r_eff = 1'b1; w0_s3_v_eff = w_rec_d_q[ri];
              end
              if (!w1_s1_r_eff && (w1_s1_t == w_rec_t_q[ri]) && (w1_s1_g == w_rec_g_q[ri])) begin
                w1_s1_r_eff = 1'b1; w1_s1_v_eff = w_rec_d_q[ri];
              end
              if (!w1_s2_r_eff && (w1_s2_t == w_rec_t_q[ri]) && (w1_s2_g == w_rec_g_q[ri])) begin
                w1_s2_r_eff = 1'b1; w1_s2_v_eff = w_rec_d_q[ri];
              end
              if (!w1_s3_r_eff && (w1_s3_t == w_rec_t_q[ri]) && (w1_s3_g == w_rec_g_q[ri])) begin
                w1_s3_r_eff = 1'b1; w1_s3_v_eff = w_rec_d_q[ri];
              end
            end
          end
        end
      end

      // Pack outgoing Master insert payloads for Donor Slice-1 cluster c
      assign pod_donor_m_ins0_valid_o[c] = pod_donor_master_en_i &&
                                           xb_dst_v_c[2*POD_HALF_CLU + c] &&
                                           !br_rec_fire_c && !redirect_valid;
      assign pod_donor_m_ins0_pay_o[c*POD_INS_PAY_W +: POD_INS_PAY_W] = xb_dst_pay_c[2*POD_HALF_CLU + c];
      assign pod_donor_m_ins1_valid_o[c] = pod_donor_master_en_i && CORE_CLU_DUAL_INS &&
                                           xb_dst_v_c[3*POD_HALF_CLU + c] &&
                                           !br_rec_fire_c && !redirect_valid;
      assign pod_donor_m_ins1_pay_o[c*POD_INS_PAY_W +: POD_INS_PAY_W] = xb_dst_pay_c[3*POD_HALF_CLU + c];

      // Physical cluster insert mux (Worker vs Fused-Master vs Split/Lockstep folded)
      assign phys_ins0_v_c[c] = pod_donor_worker_en_i
                              ? pod_donor_w_ins0_valid_i[c]
                              : (pod_donor_master_en_i
                                 ? xb_dst_v_c[c]
                                 : (c_ins_valid[c] && !c_ins_is_elim_c[c]));
      assign phys_ins1_v_c[c] = pod_donor_worker_en_i
                              ? (CORE_CLU_DUAL_INS && pod_donor_w_ins1_valid_i[c])
                              : (pod_donor_master_en_i
                                 ? (CORE_CLU_DUAL_INS && xb_dst_v_c[POD_HALF_CLU + c])
                                 : (CORE_CLU_DUAL_INS && c_ins_valid[H] && !c_ins_is_elim_c[H]));

      // Strictly combinational-loop-free ready signals back to u_disp (exact 1-to-1 match with xb_fold_loc_c!)
      assign c_ins_ready[c]  = pod_donor_worker_en_i ? 1'b0 : phys_ins0_rdy_w[c];
      assign c_ins1_ready[c] = (pod_donor_worker_en_i || !pod_donor_master_en_i) ? 1'b0
                             : (xb_fold_loc_c[c] ? xb_sink_rdy_c[2*POD_HALF_CLU + c]
                                                 : xb_sink_rdy_c[POD_HALF_CLU + c]);
      assign c_ins_ready[H]  = pod_donor_worker_en_i ? 1'b0
                             : (pod_donor_master_en_i
                                ? (xb_fold_loc_c[c] ? xb_sink_rdy_c[POD_HALF_CLU + c]
                                                    : xb_sink_rdy_c[2*POD_HALF_CLU + c])
                                : (CORE_CLU_DUAL_INS ? phys_ins1_rdy_w[c] : 1'b0));
      assign c_ins1_ready[H] = (pod_donor_worker_en_i || !pod_donor_master_en_i) ? 1'b0
                             : xb_sink_rdy_c[3*POD_HALF_CLU + c];

      mosaic_uop_pkg::wb_event_t raw_wb_ev, raw_wb1_ev, raw_fus_wb_ev, raw_fus_wb1_ev;
      logic                      raw_wb_v,  raw_wb1_v,  raw_fus_wb_v,  raw_fus_wb1_v;
      logic                      raw_redir_v, raw_redir_taken;
      logic [CORE_XLEN-1:0]      raw_redir_pc;
      logic [CORE_IDX_W-1:0]     raw_redir_idx;
      logic [CORE_RGEN_W-1:0]    raw_redir_gen;

      mosaic_cluster #(
          .HART_ID          (HART_ID),
          .EXTRA_WU         (CORE_EXTRA_WU),
          .FUS_ALU_PER_LANE (CORE_CLU_DUAL_FUS),
          .HAS_RS3          (1'b1),
          .NUM_THREADS      (CORE_NUM_THREADS)
      ) u_cluster (
          .clk             (clk),
          .rst             (rst),
          .ins_valid       (phys_ins0_v_c[c]),
          .ins_ready       (phys_ins0_rdy_w[c]),
          .ins_uop         (pod_donor_worker_en_i ? w0_uop   : (pod_donor_master_en_i ? m0_uop   : c_ins_uop[c])),
          .ins_meta        (pod_donor_worker_en_i ? w0_meta  : (pod_donor_master_en_i ? m0_meta  : c_ins_meta[c])),
          .ins_imm         (pod_donor_worker_en_i ? w0_imm   : (pod_donor_master_en_i ? m0_imm   : c_ins_imm[c])),
          .ins_src1_tag    (pod_donor_worker_en_i ? w0_s1_t  : (pod_donor_master_en_i ? m0_s1_t  : c_s1_tag[c])),
          .ins_src1_gen    (pod_donor_worker_en_i ? w0_s1_g  : (pod_donor_master_en_i ? m0_s1_g  : c_s1_gen[c])),
          .ins_src1_ready  (pod_donor_worker_en_i ? w0_s1_r_eff : (pod_donor_master_en_i ? m0_s1_r  : c_s1_rdy[c])),
          .ins_src1_val    (pod_donor_worker_en_i ? w0_s1_v_eff : (pod_donor_master_en_i ? m0_s1_v  : c_s1_val[c])),
          .ins_src2_tag    (pod_donor_worker_en_i ? w0_s2_t     : (pod_donor_master_en_i ? m0_s2_t  : c_s2_tag[c])),
          .ins_src2_gen    (pod_donor_worker_en_i ? w0_s2_g     : (pod_donor_master_en_i ? m0_s2_g  : c_s2_gen[c])),
          .ins_src2_ready  (pod_donor_worker_en_i ? w0_s2_r_eff : (pod_donor_master_en_i ? m0_s2_r  : c_s2_rdy[c])),
          .ins_src2_val    (pod_donor_worker_en_i ? w0_s2_v_eff : (pod_donor_master_en_i ? m0_s2_v  : c_s2_val[c])),
          .ins_src3_tag    (pod_donor_worker_en_i ? w0_s3_t     : (pod_donor_master_en_i ? m0_s3_t  : c_s3_tag[c])),
          .ins_src3_gen    (pod_donor_worker_en_i ? w0_s3_g     : (pod_donor_master_en_i ? m0_s3_g  : c_s3_gen[c])),
          .ins_src3_ready  (pod_donor_worker_en_i ? w0_s3_r_eff : (pod_donor_master_en_i ? m0_s3_r  : c_s3_rdy[c])),
          .ins_src3_val    (pod_donor_worker_en_i ? w0_s3_v_eff : (pod_donor_master_en_i ? m0_s3_v  : c_s3_val[c])),
          .ins_dst_tag     (pod_donor_worker_en_i ? w0_dst_t    : (pod_donor_master_en_i ? m0_dst_t : c_dst_tag[c])),
          .ins_dst_gen     (pod_donor_worker_en_i ? w0_dst_g    : (pod_donor_master_en_i ? m0_dst_g : c_dst_gen[c])),
          .ins1_valid      (phys_ins1_v_c[c]),
          .ins1_ready      (phys_ins1_rdy_w[c]),
          .ins1_uop        (pod_donor_worker_en_i ? w1_uop      : (pod_donor_master_en_i ? m1_uop   : c_ins_uop[H])),
          .ins1_meta       (pod_donor_worker_en_i ? w1_meta     : (pod_donor_master_en_i ? m1_meta  : c_ins_meta[H])),
          .ins1_imm        (pod_donor_worker_en_i ? w1_imm      : (pod_donor_master_en_i ? m1_imm   : c_ins_imm[H])),
          .ins1_src1_tag   (pod_donor_worker_en_i ? w1_s1_t     : (pod_donor_master_en_i ? m1_s1_t  : c_s1_tag[H])),
          .ins1_src1_gen   (pod_donor_worker_en_i ? w1_s1_g     : (pod_donor_master_en_i ? m1_s1_g  : c_s1_gen[H])),
          .ins1_src1_ready (pod_donor_worker_en_i ? w1_s1_r_eff : (pod_donor_master_en_i ? m1_s1_r  : c_s1_rdy[H])),
          .ins1_src1_val   (pod_donor_worker_en_i ? w1_s1_v_eff : (pod_donor_master_en_i ? m1_s1_v  : c_s1_val[H])),
          .ins1_src2_tag   (pod_donor_worker_en_i ? w1_s2_t     : (pod_donor_master_en_i ? m1_s2_t  : c_s2_tag[H])),
          .ins1_src2_gen   (pod_donor_worker_en_i ? w1_s2_g     : (pod_donor_master_en_i ? m1_s2_g  : c_s2_gen[H])),
          .ins1_src2_ready (pod_donor_worker_en_i ? w1_s2_r_eff : (pod_donor_master_en_i ? m1_s2_r  : c_s2_rdy[H])),
          .ins1_src2_val   (pod_donor_worker_en_i ? w1_s2_v_eff : (pod_donor_master_en_i ? m1_s2_v  : c_s2_val[H])),
          .ins1_src3_tag   (pod_donor_worker_en_i ? w1_s3_t     : (pod_donor_master_en_i ? m1_s3_t  : c_s3_tag[H])),
          .ins1_src3_gen   (pod_donor_worker_en_i ? w1_s3_g     : (pod_donor_master_en_i ? m1_s3_g  : c_s3_gen[H])),
          .ins1_src3_ready (pod_donor_worker_en_i ? w1_s3_r_eff : (pod_donor_master_en_i ? m1_s3_r  : c_s3_rdy[H])),
          .ins1_src3_val   (pod_donor_worker_en_i ? w1_s3_v_eff : (pod_donor_master_en_i ? m1_s3_v  : c_s3_val[H])),
          .ins1_dst_tag    (pod_donor_worker_en_i ? w1_dst_t : (pod_donor_master_en_i ? m1_dst_t : c_dst_tag[H])),
          .ins1_dst_gen    (pod_donor_worker_en_i ? w1_dst_g : (pod_donor_master_en_i ? m1_dst_g : c_dst_gen[H])),
          .wu_valid        (pod_donor_worker_en_i ? w_wu0_v : wu_valid),
          .wu_tag          (pod_donor_worker_en_i ? w_wu0_t : wu_tag),
          .wu_gen          (pod_donor_worker_en_i ? w_wu0_g : wu_gen),
          .wu_val          (pod_donor_worker_en_i ? w_wu0_d : wu_val),
          .wu3_valid       (pod_donor_worker_en_i ? w_wu1_v : wu1_valid),
          .wu3_tag         (pod_donor_worker_en_i ? w_wu1_t : wu1_tag),
          .wu3_gen         (pod_donor_worker_en_i ? w_wu1_g : wu1_gen),
          .wu3_val         (pod_donor_worker_en_i ? w_wu1_d : wu1_val),
          .wu4_valid       (pod_donor_worker_en_i ? w_wu2_v : early_wu_c0_v_c),
          .wu4_tag         (pod_donor_worker_en_i ? w_wu2_t : early_wu_c0_tag_c),
          .wu4_gen         (pod_donor_worker_en_i ? w_wu2_g : early_wu_c0_gen_c),
          .wu4_val         (pod_donor_worker_en_i ? w_wu2_d : early_wu_c0_val_c),
          .wu5_valid       (pod_donor_worker_en_i ? w_wu3_v : early_wu_c1_v_c),
          .wu5_tag         (pod_donor_worker_en_i ? w_wu3_t : early_wu_c1_tag_c),
          .wu5_gen         (pod_donor_worker_en_i ? w_wu3_g : early_wu_c1_gen_c),
          .wu5_val         (pod_donor_worker_en_i ? w_wu3_d : early_wu_c1_val_c),
          .wu6_valid       (pod_donor_worker_en_i ? w_wu4_v : early_wu_lq_v_c),
          .wu6_tag         (pod_donor_worker_en_i ? w_wu4_t : early_wu_lq_tag_c),
          .wu6_gen         (pod_donor_worker_en_i ? w_wu4_g : early_wu_lq_gen_c),
          .wu6_val         (pod_donor_worker_en_i ? w_wu4_d : early_wu_lq_val_c),
          .wux_valid       (pod_donor_worker_en_i ? w_eff_wux_v_c : core_wux_valid),
          .wux_tag         (pod_donor_worker_en_i ? w_eff_wux_t_c : core_wux_tag),
          .wux_gen         (pod_donor_worker_en_i ? w_eff_wux_g_c : core_wux_gen),
          .wux_val         (pod_donor_worker_en_i ? w_eff_wux_d_c : core_wux_val),
          .flush           (cluster_flush_pulse ||
                            (pod_donor_worker_en_i && (pod_donor_w_flush_i || pod_donor_exit_flush_i))),
          .flush_busy      (c_flush_busy[c]),
          .wb_ev           (raw_wb_ev),
          .wb_valid        (raw_wb_v),
          .wb_ready        (pod_donor_worker_en_i ? pod_donor_w_wb_ready_i[4*c + 0] : c_wb_ready[c]),
          .wb1_en_i        (CORE_CLU_DUAL_WB),
          .wb1_ev          (raw_wb1_ev),
          .wb1_valid       (raw_wb1_v),
          .wb1_ready       (pod_donor_worker_en_i ? pod_donor_w_wb_ready_i[4*c + 1] : c_wb1_ready[c]),
          .fus_wb_ev_o     (raw_fus_wb_ev),
          .fus_wb_valid_o  (raw_fus_wb_v),
          .fus_wb_ready_i  (pod_donor_worker_en_i ? pod_donor_w_wb_ready_i[4*c + 2] : c_fus_wb_ready[c]),
          .fus_wb1_ev_o    (raw_fus_wb1_ev),
          .fus_wb1_valid_o (raw_fus_wb1_v),
          .fus_wb1_ready_i (pod_donor_worker_en_i ? pod_donor_w_wb_ready_i[4*c + 3] : c_fus_wb1_ready[c]),
          .redir_req_valid (raw_redir_v),
          .redir_req_pc    (raw_redir_pc),
          .redir_req_rob_index (raw_redir_idx),
          .redir_req_rob_gen   (raw_redir_gen),
          .redir_req_taken (raw_redir_taken),
          .redir_req_ack   (pod_donor_worker_en_i ? pod_donor_w_redir_ready_i[c]
                                                  : (fe_bpu_en_i ? c_redir_valid[c] : redir_ack_vec[c])),
          .md_req_valid    (c_md_req_valid[c]),
          .md_req_ready    (c_md_req_ready[c]),
          .md_req_op       (c_md_req_op[c]),
          .md_req_w        (c_md_req_w[c]),
          .md_req_a        (c_md_req_a[c]),
          .md_req_b        (c_md_req_b[c]),
          .md_req_rob_index(c_md_req_rob_index[c]),
          .md_req_rob_gen  (c_md_req_rob_gen[c]),
          .md_req_uop_index(c_md_req_uop_index[c]),
          .md_req_dst_tag  (c_md_req_dst_tag[c]),
          .md_req_dst_gen  (c_md_req_dst_gen[c]),
          .md_req_mac_valid_o  (c_md_req_mac_valid[c]),
          .md_req_mac_addw_o   (c_md_req_mac_addw[c]),
          .md_req_mac_dst2_v_o (c_md_req_mac_dst2_v[c]),
          .md_req_mac_c_o      (c_md_req_mac_c[c]),
          .md_req_dst2_tag_o   (c_md_req_dst2_tag[c]),
          .md_req_dst2_gen_o   (c_md_req_dst2_gen[c]),
          .fp_req_valid    (c_fp_req_valid[c]),
          .fp_req_ready    (c_fp_req_ready[c]),
          .fp_req_op       (c_fp_req_op[c]),
          .fp_req_fmt      (c_fp_req_fmt[c]),
          .fp_req_rm       (c_fp_req_rm[c]),
          .fp_req_dst_fp   (c_fp_req_dst_fp[c]),
          .fp_req_src1_fp  (c_fp_req_src1_fp[c]),
          .fp_req_src2_fp  (c_fp_req_src2_fp[c]),
          .fp_req_iw       (c_fp_req_iw[c]),
          .fp_req_is       (c_fp_req_is[c]),
          .fp_req_a        (c_fp_req_a[c]),
          .fp_req_b        (c_fp_req_b[c]),
          .fp_req_c        (c_fp_req_c[c]),
          .fp_req_rob_index(c_fp_req_rob_index[c]),
          .fp_req_rob_gen  (c_fp_req_rob_gen[c]),
          .fp_req_uop_index(c_fp_req_uop_index[c]),
          .fp_req_dst_tag  (c_fp_req_dst_tag[c]),
          .fp_req_dst_gen  (c_fp_req_dst_gen[c]),
          .o_occupied      (),
          .o_count         (c_count[c]),
          .o_full          (),
          .o_dst_conflict  (),
          .o_ins_total     (c_ins_total[c]),
          .o_grant_total   (c_grant_total[c]),
          .o_kill_total    (c_kill_total[c]),
          .o_grant_valid   (c_grant_valid[c]),
          .o_grant_uop     (c_grant_uop[c]),
          .o_alu_ctr       (c_alu_ctr[c]),
          .o_branch_ctr    (c_br_ctr[c]),
          .o_md_ctr        (c_md_ctr[c]),
          .o_refuse_ctr    (),
          .o_purge_ctr     (),
          .o_wu_miss_ctr   (),
          .fab_dyn         (pod_donor_worker_en_i ? 1'b0 : fab_dyn_bp_en_c[c]),
          .o_wu2_matched   (c_wu2_matched[c]),
          .o_bp_captured_ctr(c_bp_captured[c]),
          .o_bp_unauth_ctr (c_bp_unauth[c]),
          .o_bp_flush_ctr  (c_bp_flush[c]),
          .fast_flush_i    (fe_fast_fetch_en_i),
          .fast_bypass_i   (fe_fast_fetch_en_i),
          .pflush_valid_i  (pod_donor_worker_en_i ? pod_donor_w_pflush_v_i    : br_rec_fire_c),
          .pflush_head_i   (pod_donor_worker_en_i ? pod_donor_w_pflush_head_i : rob_head_index[0]),
          .pflush_keep_i   (pod_donor_worker_en_i ? pod_donor_w_pflush_keep_i : br_rec_keep_cnt_c),
          .aux6_wb_valid_o   (c_aux6_wb_valid[c]),
          .aux6_wb_rob_idx_o (c_aux6_wb_rob_idx[c]),
          .aux6_wb_flags_o   (c_aux6_wb_flags[c]),
          .aux6_grant_valid_o(c_aux6_grant_valid[c]),
          .aux6_rd_en_i      (c_aux6_rd_en[c]),
          .aux6_rd_ready_i   (c_aux6_rd_ready[c]),
          .aux6_rd_val_i     (c_aux6_rd_val[c]),
          .cvm_mode_i        (cvm_active_c || eff_chimera_inj_en_c),
          .ins_aux6_use_i    ((pod_donor_worker_en_i || pod_donor_master_en_i) ? 1'b0  : c_ins_aux6_use[c]),
          .ins_aux6_tag_i    ((pod_donor_worker_en_i || pod_donor_master_en_i) ? 6'd0  : c_ins_aux6_tag[c]),
          .ins1_aux6_use_i   ((pod_donor_worker_en_i || pod_donor_master_en_i) ? 1'b0  : c_ins_aux6_use[H]),
          .ins1_aux6_tag_i   ((pod_donor_worker_en_i || pod_donor_master_en_i) ? 6'd0  : c_ins_aux6_tag[H]),
          .aux6_rdy_mask_i   (aux6_iq_rdy_mask_c),
          .dual_flags_en_i   (CORE_DUAL_FLAGS_EN && !(pod_donor_worker_en_i || pod_donor_master_en_i)),
          .ins_cf_use_i      ((pod_donor_worker_en_i || pod_donor_master_en_i) ? 1'b0 : c_ins_cf_use[c]),
          .ins_cf_tag_i      ((pod_donor_worker_en_i || pod_donor_master_en_i) ? 6'd0 : c_ins_cf_tag[c]),
          .ins_cf_rdy_i      ((pod_donor_worker_en_i || pod_donor_master_en_i) ? 1'b1 : c_ins_cf_rdy[c]),
          .ins_cf_val_i      ((pod_donor_worker_en_i || pod_donor_master_en_i) ? 1'b0 : c_ins_cf_val[c]),
          .ins_spazo_use_i   ((pod_donor_worker_en_i || pod_donor_master_en_i) ? 1'b0 : c_ins_spazo_use[c]),
          .ins_spazo_tag_i   ((pod_donor_worker_en_i || pod_donor_master_en_i) ? 6'd0 : c_ins_spazo_tag[c]),
          .ins_spazo_rdy_i   ((pod_donor_worker_en_i || pod_donor_master_en_i) ? 1'b1 : c_ins_spazo_rdy[c]),
          .ins_spazo_val_i   ((pod_donor_worker_en_i || pod_donor_master_en_i) ? 5'd0 : c_ins_spazo_val[c]),
          .ins1_cf_use_i     ((pod_donor_worker_en_i || pod_donor_master_en_i) ? 1'b0 : c_ins_cf_use[H]),
          .ins1_cf_tag_i     ((pod_donor_worker_en_i || pod_donor_master_en_i) ? 6'd0 : c_ins_cf_tag[H]),
          .ins1_cf_rdy_i     ((pod_donor_worker_en_i || pod_donor_master_en_i) ? 1'b1 : c_ins_cf_rdy[H]),
          .ins1_cf_val_i     ((pod_donor_worker_en_i || pod_donor_master_en_i) ? 1'b0 : c_ins_cf_val[H]),
          .ins1_spazo_use_i  ((pod_donor_worker_en_i || pod_donor_master_en_i) ? 1'b0 : c_ins_spazo_use[H]),
          .ins1_spazo_tag_i  ((pod_donor_worker_en_i || pod_donor_master_en_i) ? 6'd0 : c_ins_spazo_tag[H]),
          .ins1_spazo_rdy_i  ((pod_donor_worker_en_i || pod_donor_master_en_i) ? 1'b1 : c_ins_spazo_rdy[H]),
          .ins1_spazo_val_i  ((pod_donor_worker_en_i || pod_donor_master_en_i) ? 5'd0 : c_ins_spazo_val[H]),
          .wb_cf_valid_i     (df_wb_cf_valid_c),
          .wb_cf_tag_i       (df_wb_cf_tag_c),
          .wb_cf_val_i       (df_wb_cf_val_c),
          .wb_spazo_valid_i  (df_wb_spazo_valid_c),
          .wb_spazo_tag_i    (df_wb_spazo_tag_c),
          .wb_spazo_val_i    (df_wb_spazo_val_c)
      );

      // Local physical cluster WB & redirect outputs (masked off locally when Worker)
      assign w_loc_src_v_c[4*c + 0] = pod_donor_worker_en_i && !pod_donor_w_flush_i && !pod_donor_exit_flush_i &&
                                      raw_wb_v && raw_wb_ev.value_valid && !raw_wb_ev.dst.x0 &&
                                      !raw_wb_ev.exc.valid && (raw_wb_ev.dst.tag != {CORE_TAG_W{1'b0}});
      assign w_loc_src_t_c[4*c + 0] = raw_wb_ev.dst.tag;
      assign w_loc_src_g_c[4*c + 0] = raw_wb_ev.dst.gen[CORE_IGEN_W-1:0];
      assign w_loc_src_d_c[4*c + 0] = raw_wb_ev.value;

      assign w_loc_src_v_c[4*c + 1] = pod_donor_worker_en_i && CORE_CLU_DUAL_WB &&
                                      !pod_donor_w_flush_i && !pod_donor_exit_flush_i &&
                                      raw_wb1_v && raw_wb1_ev.value_valid && !raw_wb1_ev.dst.x0 &&
                                      !raw_wb1_ev.exc.valid && (raw_wb1_ev.dst.tag != {CORE_TAG_W{1'b0}});
      assign w_loc_src_t_c[4*c + 1] = raw_wb1_ev.dst.tag;
      assign w_loc_src_g_c[4*c + 1] = raw_wb1_ev.dst.gen[CORE_IGEN_W-1:0];
      assign w_loc_src_d_c[4*c + 1] = raw_wb1_ev.value;

      assign w_loc_src_v_c[4*c + 2] = pod_donor_worker_en_i && CORE_DUAL_DST &&
                                      !pod_donor_w_flush_i && !pod_donor_exit_flush_i &&
                                      raw_fus_wb_v && raw_fus_wb_ev.value_valid && !raw_fus_wb_ev.dst.x0 &&
                                      !raw_fus_wb_ev.exc.valid && (raw_fus_wb_ev.dst.tag != {CORE_TAG_W{1'b0}});
      assign w_loc_src_t_c[4*c + 2] = raw_fus_wb_ev.dst.tag;
      assign w_loc_src_g_c[4*c + 2] = raw_fus_wb_ev.dst.gen[CORE_IGEN_W-1:0];
      assign w_loc_src_d_c[4*c + 2] = raw_fus_wb_ev.value;

      assign w_loc_src_v_c[4*c + 3] = pod_donor_worker_en_i && CORE_DUAL_DST && CORE_CLU_DUAL_FUS &&
                                      !pod_donor_w_flush_i && !pod_donor_exit_flush_i &&
                                      raw_fus_wb1_v && raw_fus_wb1_ev.value_valid && !raw_fus_wb1_ev.dst.x0 &&
                                      !raw_fus_wb1_ev.exc.valid && (raw_fus_wb1_ev.dst.tag != {CORE_TAG_W{1'b0}});
      assign w_loc_src_t_c[4*c + 3] = raw_fus_wb1_ev.dst.tag;
      assign w_loc_src_g_c[4*c + 3] = raw_fus_wb1_ev.dst.gen[CORE_IGEN_W-1:0];
      assign w_loc_src_d_c[4*c + 3] = raw_fus_wb1_ev.value;

      assign c_wb_valid[c]      = pod_donor_worker_en_i ? 1'b0 : raw_wb_v;
      assign c_wb_ev[c]         = raw_wb_ev;
      assign c_wb1_valid[c]     = pod_donor_worker_en_i ? 1'b0 : raw_wb1_v;
      assign c_wb1_ev[c]        = raw_wb1_ev;
      assign c_fus_wb_valid[c]  = pod_donor_worker_en_i ? 1'b0 : raw_fus_wb_v;
      assign c_fus_wb_ev[c]     = raw_fus_wb_ev;
      assign c_fus_wb1_valid[c] = pod_donor_worker_en_i ? 1'b0 : raw_fus_wb1_v;
      assign c_fus_wb1_ev[c]    = raw_fus_wb1_ev;

      assign c_redir_valid[c]   = pod_donor_worker_en_i ? 1'b0 : raw_redir_v;
      assign c_redir_pc[c]      = raw_redir_pc;
      assign c_redir_idx[c]     = raw_redir_idx;
      assign c_redir_gen[c]     = raw_redir_gen;
      assign c_redir_taken[c]   = raw_redir_taken;

      // Worker return outputs to Donor Ring
      assign pod_donor_w_iq_cnt_o[c*8 +: 8] = c_count[c][7:0];
      assign pod_donor_w_flush_busy_o[c]    = c_flush_busy[c];
      assign pod_donor_w_wb_valid_o[4*c + 0] = pod_donor_worker_en_i && raw_wb_v;
      assign pod_donor_w_wb_valid_o[4*c + 1] = pod_donor_worker_en_i && CORE_CLU_DUAL_WB && raw_wb1_v;
      assign pod_donor_w_wb_valid_o[4*c + 2] = pod_donor_worker_en_i && CORE_DUAL_DST && raw_fus_wb_v;
      assign pod_donor_w_wb_valid_o[4*c + 3] = pod_donor_worker_en_i && CORE_DUAL_DST && CORE_CLU_DUAL_FUS && raw_fus_wb1_v;
      assign pod_donor_w_wb_ev_o[(4*c + 0)*CORE_WB_EV_W +: CORE_WB_EV_W] = raw_wb_ev;
      assign pod_donor_w_wb_ev_o[(4*c + 1)*CORE_WB_EV_W +: CORE_WB_EV_W] = raw_wb1_ev;
      assign pod_donor_w_wb_ev_o[(4*c + 2)*CORE_WB_EV_W +: CORE_WB_EV_W] = raw_fus_wb_ev;
      assign pod_donor_w_wb_ev_o[(4*c + 3)*CORE_WB_EV_W +: CORE_WB_EV_W] = raw_fus_wb1_ev;

      assign pod_donor_w_redir_valid_o[c] = pod_donor_worker_en_i && raw_redir_v;
      assign pod_donor_w_redir_pay_o[c*POD_REDIR_PAY_W +: POD_REDIR_PAY_W] = {
          raw_redir_idx, raw_redir_gen, raw_redir_pc, raw_redir_taken
      };

      assign clu_busy_vec_c[c] = c_flush_busy[c] || (c_count[c] != 32'd0) ||
                                 raw_wb_v || (CORE_CLU_DUAL_WB && raw_wb1_v) ||
                                 (CORE_DUAL_DST && raw_fus_wb_v) ||
                                 (CORE_DUAL_DST && CORE_CLU_DUAL_FUS && raw_fus_wb1_v) ||
                                 raw_redir_v;

      // Virtual/Donor cluster index H = c + POD_HALF_CLU return WB & Redirect wiring
      assign c_wb_valid[H]       = pod_donor_master_en_i && pod_donor_m_wb_valid_i[4*c + 0];
      assign c_wb_ev[H]          = pod_donor_m_wb_ev_i[(4*c + 0)*CORE_WB_EV_W +: CORE_WB_EV_W];
      assign c_wb1_valid[H]      = CORE_CLU_DUAL_WB && pod_donor_master_en_i && pod_donor_m_wb_valid_i[4*c + 1];
      assign c_wb1_ev[H]         = pod_donor_m_wb_ev_i[(4*c + 1)*CORE_WB_EV_W +: CORE_WB_EV_W];
      assign c_fus_wb_valid[H]   = CORE_DUAL_DST && pod_donor_master_en_i && pod_donor_m_wb_valid_i[4*c + 2];
      assign c_fus_wb_ev[H]      = pod_donor_m_wb_ev_i[(4*c + 2)*CORE_WB_EV_W +: CORE_WB_EV_W];
      assign c_fus_wb1_valid[H]  = CORE_DUAL_DST && CORE_CLU_DUAL_FUS && pod_donor_master_en_i && pod_donor_m_wb_valid_i[4*c + 3];
      assign c_fus_wb1_ev[H]     = pod_donor_m_wb_ev_i[(4*c + 3)*CORE_WB_EV_W +: CORE_WB_EV_W];

      assign pod_donor_m_wb_ready_o[4*c + 0] = c_wb_ready[H];
      assign pod_donor_m_wb_ready_o[4*c + 1] = CORE_CLU_DUAL_WB ? c_wb1_ready[H] : 1'b1;
      assign pod_donor_m_wb_ready_o[4*c + 2] = CORE_DUAL_DST ? c_fus_wb_ready[H] : 1'b1;
      assign pod_donor_m_wb_ready_o[4*c + 3] = (CORE_DUAL_DST && CORE_CLU_DUAL_FUS) ? c_fus_wb1_ready[H] : 1'b1;

      assign c_redir_valid[H] = pod_donor_master_en_i && pod_donor_m_redir_valid_i[c];
      assign {c_redir_idx[H], c_redir_gen[H], c_redir_pc[H], c_redir_taken[H]} =
          pod_donor_m_redir_pay_i[c*POD_REDIR_PAY_W +: POD_REDIR_PAY_W];
      assign pod_donor_m_redir_ack_o[c] = fe_bpu_en_i ? c_redir_valid[H] : redir_ack_vec[H];

      // Redirect arbiter packed per-cluster request set for both c and H
      assign redir_req_valid_p[c] = c_redir_valid[c];
      assign redir_req_pc_p[c]    = c_redir_pc[c];
      assign redir_req_idx_p[c]   = c_redir_idx[c];
      assign redir_req_gen_p[c]   = c_redir_gen[c];
      assign redir_req_taken_p[c] = c_redir_taken[c];

      assign redir_req_valid_p[H] = c_redir_valid[H];
      assign redir_req_pc_p[H]    = c_redir_pc[H];
      assign redir_req_idx_p[H]   = c_redir_idx[H];
      assign redir_req_gen_p[H]   = c_redir_gen[H];
      assign redir_req_taken_p[H] = c_redir_taken[H];

      // Quiescent tie-offs for uninstantiated virtual cluster H
      assign c_flush_busy[H]        = 1'b0;
      assign c_count[H]             = 32'd0;
      assign c_ins_total[H]         = 32'd0;
      assign c_grant_total[H]       = 32'd0;
      assign c_kill_total[H]        = 32'd0;
      assign c_grant_valid[H]       = 1'b0;
      assign c_grant_uop[H]         = '0;
      assign c_alu_ctr[H]           = 32'd0;
      assign c_br_ctr[H]            = 32'd0;
      assign c_md_ctr[H]            = 32'd0;
      assign c_wu2_matched[H]       = 32'd0;
      assign c_bp_captured[H]       = 32'd0;
      assign c_bp_unauth[H]         = 32'd0;
      assign c_bp_flush[H]          = 32'd0;
      assign c_aux6_wb_valid[H]     = '0;
      assign c_aux6_wb_rob_idx[H]   = '0;
      assign c_aux6_wb_flags[H]     = '0;
      assign c_aux6_grant_valid[H]  = '0;
      assign c_md_req_valid[H]      = 1'b0;
      assign c_md_req_ready[H]      = 1'b1;
      assign c_md_req_op[H]         = mosaic_pkg::MD_MUL;
      assign c_md_req_w[H]          = 1'b0;
      assign c_md_req_a[H]          = '0;
      assign c_md_req_b[H]          = '0;
      assign c_md_req_rob_index[H]  = '0;
      assign c_md_req_rob_gen[H]    = '0;
      assign c_md_req_uop_index[H]  = '0;
      assign c_md_req_dst_tag[H]    = '0;
      assign c_md_req_dst_gen[H]    = '0;
      assign c_md_req_mac_valid[H]  = 1'b0;
      assign c_md_req_mac_addw[H]   = 1'b0;
      assign c_md_req_mac_dst2_v[H] = 1'b0;
      assign c_md_req_mac_c[H]      = '0;
      assign c_md_req_dst2_tag[H]   = '0;
      assign c_md_req_dst2_gen[H]   = '0;
      assign c_fp_req_valid[H]      = 1'b0;
      assign c_fp_req_ready[H]      = 1'b1;
      assign c_fp_req_op[H]         = mosaic_pkg::FP_ADD;
      assign c_fp_req_fmt[H]        = 1'b0;
      assign c_fp_req_rm[H]         = 3'd0;
      assign c_fp_req_dst_fp[H]     = 1'b0;
      assign c_fp_req_src1_fp[H]    = 1'b0;
      assign c_fp_req_src2_fp[H]    = 1'b0;
      assign c_fp_req_iw[H]         = 1'b0;
      assign c_fp_req_is[H]         = 1'b0;
      assign c_fp_req_a[H]          = '0;
      assign c_fp_req_b[H]          = '0;
      assign c_fp_req_c[H]          = '0;
      assign c_fp_req_rob_index[H]  = '0;
      assign c_fp_req_rob_gen[H]    = '0;
      assign c_fp_req_uop_index[H]  = '0;
      assign c_fp_req_dst_tag[H]    = '0;
      assign c_fp_req_dst_gen[H]    = '0;

      if (c > 0) begin : g_non0_shared
        if ((c == 1) && CORE_DUAL_FPMD) begin : g_shared_route1
          assign md1_req_valid     = !pod_donor_worker_en_i && c_md_req_valid[1] && !omni_md1_hit_c;
          assign c_md_req_ready[1] = pod_donor_worker_en_i ? 1'b0 : (omni_md1_cand_c ? omni_md1_rdy_c : md1_req_ready);
          assign md1_req_op        = c_md_req_op[1];
          assign md1_req_w         = c_md_req_w[1];
          assign md1_req_a         = c_md_req_a[1];
          assign md1_req_b         = c_md_req_b[1];
          assign md1_req_rob_index = c_md_req_rob_index[1];
          assign md1_req_rob_gen   = c_md_req_rob_gen[1];
          assign md1_req_uop_index = c_md_req_uop_index[1];
          assign md1_req_dst_tag   = c_md_req_dst_tag[1];
          assign md1_req_dst_gen   = c_md_req_dst_gen[1];
          assign md1_req_mac_valid  = c_md_req_mac_valid[1];
          assign md1_req_mac_addw   = c_md_req_mac_addw[1];
          assign md1_req_mac_dst2_v = c_md_req_mac_dst2_v[1];
          assign md1_req_mac_c      = c_md_req_mac_c[1];
          assign md1_req_dst2_tag   = c_md_req_dst2_tag[1];
          assign md1_req_dst2_gen   = c_md_req_dst2_gen[1];
          assign fp1_req_valid     = !pod_donor_worker_en_i && c_fp_req_valid[1];
          assign c_fp_req_ready[1] = pod_donor_worker_en_i ? 1'b0 : fp1_req_ready;
          assign fp1_req_op        = c_fp_req_op[1];
          assign fp1_req_fmt       = c_fp_req_fmt[1];
          assign fp1_req_rm        = c_fp_req_rm[1];
          assign fp1_req_dst_fp    = c_fp_req_dst_fp[1];
          assign fp1_req_src1_fp   = c_fp_req_src1_fp[1];
          assign fp1_req_src2_fp   = c_fp_req_src2_fp[1];
          assign fp1_req_iw        = c_fp_req_iw[1];
          assign fp1_req_is        = c_fp_req_is[1];
          assign fp1_req_a         = c_fp_req_a[1];
          assign fp1_req_b         = c_fp_req_b[1];
          assign fp1_req_c         = c_fp_req_c[1];
          assign fp1_req_rob_index = c_fp_req_rob_index[1];
          assign fp1_req_rob_gen   = c_fp_req_rob_gen[1];
          assign fp1_req_uop_index = c_fp_req_uop_index[1];
          assign fp1_req_dst_tag   = c_fp_req_dst_tag[1];
          assign fp1_req_dst_gen   = c_fp_req_dst_gen[1];
        end else begin : g_quiescent_shared
          assign c_md_req_ready[c] = 1'b1;
          assign c_fp_req_ready[c] = 1'b1;
        end
      end
    end

    assign w_loc_src_v_c[4*POD_HALF_CLU] = pod_donor_worker_en_i && !pod_donor_w_flush_i &&
                                           !pod_donor_exit_flush_i && md_wb_valid &&
                                           md_wb_ev.value_valid && !md_wb_ev.dst.x0 &&
                                           !md_wb_ev.exc.valid && (md_wb_ev.dst.tag != {CORE_TAG_W{1'b0}});
    assign w_loc_src_t_c[4*POD_HALF_CLU] = md_wb_ev.dst.tag;
    assign w_loc_src_g_c[4*POD_HALF_CLU] = md_wb_ev.dst.gen[CORE_IGEN_W-1:0];
    assign w_loc_src_d_c[4*POD_HALF_CLU] = md_wb_ev.value;

    if ((POD_HALF_CLU >= 2) && !POD_IS_WORKER) begin : g_pod_br_thrash
      always_ff @(posedge clk) begin : ff_pod_br_thrash_phase
        if (rst || !pod_donor_master_en_i || (POD_STEER_MODE == 0)) begin
          pod_br_thrash_q <= 8'd0;
        end else if (br_rec_fire_c || redirect_valid) begin
          pod_br_thrash_q <= (pod_br_thrash_q >= 8'd127) ? 8'd255 : (pod_br_thrash_q + 8'd128);
        end else if (dc_miss_p) begin
          pod_br_thrash_q <= (pod_br_thrash_q >= 8'd16) ? (pod_br_thrash_q - 8'd16) : 8'd0;
        end else if (pod_br_thrash_q != 8'd0) begin
          pod_br_thrash_q <= pod_br_thrash_q - 8'd1;
        end
      end
    end else begin : g_no_pod_br_thrash
      assign pod_br_thrash_q = 8'd0;
    end

    // Wave 27 Phase 27.3 Track 27.3A: Remote-ALU & Donor Ring Telemetry
    // (Gated strictly by ENABLE_TMA_PMU && (POD_HALF_CLU >= 2) && !POD_IS_WORKER -> 0 gates when PMU off!)
    /* verilator lint_off UNUSEDSIGNAL */
    logic [31:0] pod_rem_ins_cnt_q       /* verilator public_flat_rd */;
    logic [31:0] pod_rem_borrow_cnt_q    /* verilator public_flat_rd */;
    logic [31:0] pod_rem_retired_cnt_q   /* verilator public_flat_rd */;
    logic [31:0] pod_rem_squashed_cnt_q  /* verilator public_flat_rd */;
    logic [31:0] pod_rem_cons_wait_cnt_q /* verilator public_flat_rd */;
    logic [31:0] pod_rem_cons_wait_cyc_q /* verilator public_flat_rd */;
    logic [31:0] pod_loc_iq_stall_cyc_q  /* verilator public_flat_rd */;
    logic [31:0] pod_serial_phase_cyc_q  /* verilator public_flat_rd */;
    /* verilator lint_on UNUSEDSIGNAL */

    if (ENABLE_TMA_PMU && (POD_HALF_CLU >= 2) && !POD_IS_WORKER) begin : g_pod_rem_telem
      logic [CORE_ROB_N-1:0] pod_rob_rem_q;
      logic [CORE_PRF_N-1:0] pod_tag_rem_inflight_q;
      logic [CORE_PRF_N-1:0] pod_tag_rem_has_cons_q;

      always_ff @(posedge clk) begin : ff_pod_rem_telem
        if (rst) begin
          pod_rob_rem_q           <= '0;
          pod_tag_rem_inflight_q  <= '0;
          pod_tag_rem_has_cons_q  <= '0;
          pod_rem_ins_cnt_q       <= 32'd0;
          pod_rem_borrow_cnt_q    <= 32'd0;
          pod_rem_retired_cnt_q   <= 32'd0;
          pod_rem_squashed_cnt_q  <= 32'd0;
          pod_rem_cons_wait_cnt_q <= 32'd0;
          pod_rem_cons_wait_cyc_q <= 32'd0;
          pod_loc_iq_stall_cyc_q  <= 32'd0;
          pod_serial_phase_cyc_q  <= 32'd0;
        end else begin
          logic [31:0] ins_inc_v, bor_inc_v, ret_inc_v, sq_inc_v, cw_cnt_v, cw_cyc_v;
          logic        loc_stall_v;
          logic [CORE_ROB_N-1:0] nxt_rob_rem_v;
          logic [CORE_PRF_N-1:0] nxt_tag_inf_v, nxt_tag_cons_v;

          ins_inc_v     = 32'd0;
          bor_inc_v     = 32'd0;
          ret_inc_v     = 32'd0;
          sq_inc_v      = 32'd0;
          cw_cnt_v      = 32'd0;
          cw_cyc_v      = 32'd0;
          loc_stall_v   = 1'b0;
          nxt_rob_rem_v = pod_rob_rem_q;
          nxt_tag_inf_v = pod_tag_rem_inflight_q;
          nxt_tag_cons_v = pod_tag_rem_has_cons_q;

          if (pod_donor_master_en_i) begin
            // 1. Retired remote work
            for (int unsigned l = 0; l < CORE_RET_N; l++) begin
              if (rob_retire_ack[l] && nxt_rob_rem_v[rob_head_index[l]]) begin
                ret_inc_v = ret_inc_v + 32'd1;
                nxt_rob_rem_v[rob_head_index[l]] = 1'b0;
              end
            end

            // 2. Remote WB return clears inflight producer tag
            for (int unsigned c = 0; c < POD_HALF_CLU; c++) begin
              if (c_wb_valid[c + POD_HALF_CLU] && c_wb_ready[c + POD_HALF_CLU] &&
                  !c_wb_ev[c + POD_HALF_CLU].dst.x0 && (int'(c_wb_ev[c + POD_HALF_CLU].dst.tag) < CORE_PRF_N)) begin
                nxt_tag_inf_v[c_wb_ev[c + POD_HALF_CLU].dst.tag]  = 1'b0;
                nxt_tag_cons_v[c_wb_ev[c + POD_HALF_CLU].dst.tag] = 1'b0;
              end
              if (CORE_CLU_DUAL_WB && c_wb1_valid[c + POD_HALF_CLU] && c_wb1_ready[c + POD_HALF_CLU] &&
                  !c_wb1_ev[c + POD_HALF_CLU].dst.x0 && (int'(c_wb1_ev[c + POD_HALF_CLU].dst.tag) < CORE_PRF_N)) begin
                nxt_tag_inf_v[c_wb1_ev[c + POD_HALF_CLU].dst.tag]  = 1'b0;
                nxt_tag_cons_v[c_wb1_ev[c + POD_HALF_CLU].dst.tag] = 1'b0;
              end
              if (CORE_DUAL_DST && c_fus_wb_valid[c + POD_HALF_CLU] && c_fus_wb_ready[c + POD_HALF_CLU] &&
                  !c_fus_wb_ev[c + POD_HALF_CLU].dst.x0 && (int'(c_fus_wb_ev[c + POD_HALF_CLU].dst.tag) < CORE_PRF_N)) begin
                nxt_tag_inf_v[c_fus_wb_ev[c + POD_HALF_CLU].dst.tag]  = 1'b0;
                nxt_tag_cons_v[c_fus_wb_ev[c + POD_HALF_CLU].dst.tag] = 1'b0;
              end
              if (CORE_DUAL_DST && CORE_CLU_DUAL_FUS && c_fus_wb1_valid[c + POD_HALF_CLU] && c_fus_wb1_ready[c + POD_HALF_CLU] &&
                  !c_fus_wb1_ev[c + POD_HALF_CLU].dst.x0 && (int'(c_fus_wb1_ev[c + POD_HALF_CLU].dst.tag) < CORE_PRF_N)) begin
                nxt_tag_inf_v[c_fus_wb1_ev[c + POD_HALF_CLU].dst.tag]  = 1'b0;
                nxt_tag_cons_v[c_fus_wb1_ev[c + POD_HALF_CLU].dst.tag] = 1'b0;
              end
            end

            // 3. First-dependent-consumer wait check on local inserts & active remote tags
            for (int unsigned c = 0; c < POD_HALF_CLU; c++) begin
              if (phys_ins0_v_c[c] && phys_ins0_rdy_w[c]) begin
                logic [CORE_TAG_W-1:0] ls1_t, ls2_t, ls3_t;
                logic                  ls1_r, ls2_r, ls3_r;
                /* verilator lint_off UNUSEDSIGNAL */
                mosaic_uop_pkg::uop_meta_t lm_v;
                /* verilator lint_on UNUSEDSIGNAL */
                lm_v  = xb_dst_pay_c[c][POD_INS_PAY_W - CORE_UOP_ID_W - $bits(mosaic_uop_pkg::uop_meta_t) +: $bits(mosaic_uop_pkg::uop_meta_t)];
                ls1_t = xb_dst_pay_c[c][CORE_TAG_W + CORE_IGEN_W + 2*(CORE_TAG_W + CORE_IGEN_W + 1 + CORE_XLEN) + CORE_IGEN_W + 1 + CORE_XLEN +: CORE_TAG_W];
                ls1_r = xb_dst_pay_c[c][CORE_TAG_W + CORE_IGEN_W + 2*(CORE_TAG_W + CORE_IGEN_W + 1 + CORE_XLEN) + CORE_XLEN];
                ls2_t = xb_dst_pay_c[c][CORE_TAG_W + CORE_IGEN_W + 1*(CORE_TAG_W + CORE_IGEN_W + 1 + CORE_XLEN) + CORE_IGEN_W + 1 + CORE_XLEN +: CORE_TAG_W];
                ls2_r = xb_dst_pay_c[c][CORE_TAG_W + CORE_IGEN_W + 1*(CORE_TAG_W + CORE_IGEN_W + 1 + CORE_XLEN) + CORE_XLEN];
                ls3_t = xb_dst_pay_c[c][CORE_TAG_W + CORE_IGEN_W + CORE_IGEN_W + 1 + CORE_XLEN +: CORE_TAG_W];
                ls3_r = xb_dst_pay_c[c][CORE_TAG_W + CORE_IGEN_W + CORE_XLEN];
                if (!ls1_r && (ls1_t != {CORE_TAG_W{1'b0}}) && (int'(ls1_t) < CORE_PRF_N) && nxt_tag_inf_v[ls1_t]) begin
                  if (!nxt_tag_cons_v[ls1_t]) cw_cnt_v = cw_cnt_v + 32'd1;
                  nxt_tag_cons_v[ls1_t] = 1'b1;
                end
                if (!ls2_r && (ls2_t != {CORE_TAG_W{1'b0}}) && (int'(ls2_t) < CORE_PRF_N) && nxt_tag_inf_v[ls2_t]) begin
                  if (!nxt_tag_cons_v[ls2_t]) cw_cnt_v = cw_cnt_v + 32'd1;
                  nxt_tag_cons_v[ls2_t] = 1'b1;
                end
                if (lm_v.uses_rs3 && !ls3_r && (ls3_t != {CORE_TAG_W{1'b0}}) && (int'(ls3_t) < CORE_PRF_N) && nxt_tag_inf_v[ls3_t]) begin
                  if (!nxt_tag_cons_v[ls3_t]) cw_cnt_v = cw_cnt_v + 32'd1;
                  nxt_tag_cons_v[ls3_t] = 1'b1;
                end
              end
              if (phys_ins1_v_c[c] && phys_ins1_rdy_w[c]) begin
                logic [CORE_TAG_W-1:0] ls1_t, ls2_t, ls3_t;
                logic                  ls1_r, ls2_r, ls3_r;
                /* verilator lint_off UNUSEDSIGNAL */
                mosaic_uop_pkg::uop_meta_t lm_v;
                /* verilator lint_on UNUSEDSIGNAL */
                lm_v  = xb_dst_pay_c[POD_HALF_CLU + c][POD_INS_PAY_W - CORE_UOP_ID_W - $bits(mosaic_uop_pkg::uop_meta_t) +: $bits(mosaic_uop_pkg::uop_meta_t)];
                ls1_t = xb_dst_pay_c[POD_HALF_CLU + c][CORE_TAG_W + CORE_IGEN_W + 2*(CORE_TAG_W + CORE_IGEN_W + 1 + CORE_XLEN) + CORE_IGEN_W + 1 + CORE_XLEN +: CORE_TAG_W];
                ls1_r = xb_dst_pay_c[POD_HALF_CLU + c][CORE_TAG_W + CORE_IGEN_W + 2*(CORE_TAG_W + CORE_IGEN_W + 1 + CORE_XLEN) + CORE_XLEN];
                ls2_t = xb_dst_pay_c[POD_HALF_CLU + c][CORE_TAG_W + CORE_IGEN_W + 1*(CORE_TAG_W + CORE_IGEN_W + 1 + CORE_XLEN) + CORE_IGEN_W + 1 + CORE_XLEN +: CORE_TAG_W];
                ls2_r = xb_dst_pay_c[POD_HALF_CLU + c][CORE_TAG_W + CORE_IGEN_W + 1*(CORE_TAG_W + CORE_IGEN_W + 1 + CORE_XLEN) + CORE_XLEN];
                ls3_t = xb_dst_pay_c[POD_HALF_CLU + c][CORE_TAG_W + CORE_IGEN_W + CORE_IGEN_W + 1 + CORE_XLEN +: CORE_TAG_W];
                ls3_r = xb_dst_pay_c[POD_HALF_CLU + c][CORE_TAG_W + CORE_IGEN_W + CORE_XLEN];
                if (!ls1_r && (ls1_t != {CORE_TAG_W{1'b0}}) && (int'(ls1_t) < CORE_PRF_N) && nxt_tag_inf_v[ls1_t]) begin
                  if (!nxt_tag_cons_v[ls1_t]) cw_cnt_v = cw_cnt_v + 32'd1;
                  nxt_tag_cons_v[ls1_t] = 1'b1;
                end
                if (!ls2_r && (ls2_t != {CORE_TAG_W{1'b0}}) && (int'(ls2_t) < CORE_PRF_N) && nxt_tag_inf_v[ls2_t]) begin
                  if (!nxt_tag_cons_v[ls2_t]) cw_cnt_v = cw_cnt_v + 32'd1;
                  nxt_tag_cons_v[ls2_t] = 1'b1;
                end
                if (lm_v.uses_rs3 && !ls3_r && (ls3_t != {CORE_TAG_W{1'b0}}) && (int'(ls3_t) < CORE_PRF_N) && nxt_tag_inf_v[ls3_t]) begin
                  if (!nxt_tag_cons_v[ls3_t]) cw_cnt_v = cw_cnt_v + 32'd1;
                  nxt_tag_cons_v[ls3_t] = 1'b1;
                end
              end
            end
            if (|(nxt_tag_inf_v & nxt_tag_cons_v)) begin
              cw_cyc_v = 32'd1;
            end

            // 4. Squashed remote work on full flush or branch recovery
            if (redirect_valid || cluster_flush_pulse) begin
              for (int unsigned r = 0; r < CORE_ROB_N; r++) begin
                if (nxt_rob_rem_v[r]) sq_inc_v = sq_inc_v + 32'd1;
              end
              nxt_rob_rem_v  = '0;
              nxt_tag_inf_v  = '0;
              nxt_tag_cons_v = '0;
            end else if (br_rec_fire_c) begin
              for (int unsigned r = 0; r < CORE_ROB_N; r++) begin
                logic [CORE_IDX_W-1:0] age_v;
                age_v = CORE_IDX_W'(r) - rob_head_index[0];
                if (nxt_rob_rem_v[r] && ({1'b0, age_v} >= br_rec_keep_cnt_c)) begin
                  sq_inc_v = sq_inc_v + 32'd1;
                  nxt_rob_rem_v[r] = 1'b0;
                end
              end
              nxt_tag_inf_v  = '0;
              nxt_tag_cons_v = '0;
            end else begin
              // 5. Record newly dispatched remote uops (ins0, ins1, donated MD)
              for (int unsigned c = 0; c < POD_HALF_CLU; c++) begin
                if (pod_donor_m_ins0_valid_o[c] && pod_donor_m_room0_i[c]) begin
                  logic [CORE_IDX_W-1:0]    rridx_v;
                  logic [CORE_TAG_W-1:0]    rdst_v;
                  rridx_v = xb_dst_pay_c[2*POD_HALF_CLU + c][POD_INS_PAY_W - CORE_UOP_ID_W + CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
                  rdst_v  = xb_dst_pay_c[2*POD_HALF_CLU + c][CORE_IGEN_W +: CORE_TAG_W];
                  ins_inc_v = ins_inc_v + 32'd1;
                  if (xb_rem_borrow_c[c]) bor_inc_v = bor_inc_v + 32'd1;
                  nxt_rob_rem_v[rridx_v] = 1'b1;
                  if ((rdst_v != {CORE_TAG_W{1'b0}}) && (int'(rdst_v) < CORE_PRF_N)) begin
                    nxt_tag_inf_v[rdst_v]  = 1'b1;
                    nxt_tag_cons_v[rdst_v] = 1'b0;
                  end
                end
                if (pod_donor_m_ins1_valid_o[c] && pod_donor_m_room1_i[c]) begin
                  logic [CORE_IDX_W-1:0]    rridx_v;
                  logic [CORE_TAG_W-1:0]    rdst_v;
                  rridx_v = xb_dst_pay_c[3*POD_HALF_CLU + c][POD_INS_PAY_W - CORE_UOP_ID_W + CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
                  rdst_v  = xb_dst_pay_c[3*POD_HALF_CLU + c][CORE_IGEN_W +: CORE_TAG_W];
                  ins_inc_v = ins_inc_v + 32'd1;
                  nxt_rob_rem_v[rridx_v] = 1'b1;
                  if ((rdst_v != {CORE_TAG_W{1'b0}}) && (int'(rdst_v) < CORE_PRF_N)) begin
                    nxt_tag_inf_v[rdst_v]  = 1'b1;
                    nxt_tag_cons_v[rdst_v] = 1'b0;
                  end
                end
              end
              if (pod_donor_m_md_valid_o && pod_donor_m_md_ready_i) begin
                ins_inc_v = ins_inc_v + 32'd1;
                nxt_rob_rem_v[c_md_req_rob_index[0]] = 1'b1;
                if ((c_md_req_dst_tag[0] != {CORE_TAG_W{1'b0}}) && (int'(c_md_req_dst_tag[0]) < CORE_PRF_N)) begin
                  nxt_tag_inf_v[c_md_req_dst_tag[0]]  = 1'b1;
                  nxt_tag_cons_v[c_md_req_dst_tag[0]] = 1'b0;
                end
              end
            end

            // 6. Local IQ insert stalls
            for (int unsigned c = 0; c < POD_HALF_CLU; c++) begin
              if ((c_ins_valid[c] && !c_ins_ready[c]) ||
                  (xb_fold_loc_c[c] && c_ins_valid[c + POD_HALF_CLU] && !c_ins_ready[c + POD_HALF_CLU])) begin
                loc_stall_v = 1'b1;
              end
            end

            pod_rem_ins_cnt_q       <= pod_rem_ins_cnt_q       + ins_inc_v;
            pod_rem_borrow_cnt_q    <= pod_rem_borrow_cnt_q    + bor_inc_v;
            pod_rem_retired_cnt_q   <= pod_rem_retired_cnt_q   + ret_inc_v;
            pod_rem_squashed_cnt_q  <= pod_rem_squashed_cnt_q  + sq_inc_v;
            pod_rem_cons_wait_cnt_q <= pod_rem_cons_wait_cnt_q + cw_cnt_v;
            pod_rem_cons_wait_cyc_q <= pod_rem_cons_wait_cyc_q + cw_cyc_v;
            if (loc_stall_v)           pod_loc_iq_stall_cyc_q <= pod_loc_iq_stall_cyc_q + 32'd1;
            if (pod_serial_br_phase_c) pod_serial_phase_cyc_q <= pod_serial_phase_cyc_q + 32'd1;
          end else begin
            nxt_rob_rem_v  = '0;
            nxt_tag_inf_v  = '0;
            nxt_tag_cons_v = '0;
          end

          pod_rob_rem_q          <= nxt_rob_rem_v;
          pod_tag_rem_inflight_q <= nxt_tag_inf_v;
          pod_tag_rem_has_cons_q <= nxt_tag_cons_v;
        end
      end
    end else begin : g_no_pod_rem_telem
      /* verilator lint_off UNUSEDSIGNAL */
      wire _unused_xb_rem_borrow = &{1'b0, xb_rem_borrow_c};
      /* verilator lint_on UNUSEDSIGNAL */
      assign pod_rem_ins_cnt_q       = 32'd0;
      assign pod_rem_borrow_cnt_q    = 32'd0;
      assign pod_rem_retired_cnt_q   = 32'd0;
      assign pod_rem_squashed_cnt_q  = 32'd0;
      assign pod_rem_cons_wait_cnt_q = 32'd0;
      assign pod_rem_cons_wait_cyc_q = 32'd0;
      assign pod_loc_iq_stall_cyc_q  = 32'd0;
      assign pod_serial_phase_cyc_q  = 32'd0;
    end

    always_comb begin : comb_pod_steer_view
      for (int unsigned k = 0; k < POD_HALF_CLU; k++) begin
        c_count_disp[k] = c_count[k];
        if (!POD_IS_WORKER && pod_donor_master_en_i && (POD_STEER_MODE != 0)) begin
          c_count_disp[k + POD_HALF_CLU] = {24'd0, pod_donor_m_iq_cnt_i[k*8 +: 8]} +
                                           32'((POD_HALF_CLU >= 2) ? (POD_STEER_BIAS + 1) : POD_STEER_BIAS);
        end else begin
          c_count_disp[k + POD_HALF_CLU] = c_count[k + POD_HALF_CLU];
        end
      end
    end

    // If POD_HALF_CLU == 1 && CORE_DUAL_FPMD (c == 1 is virtual H), tie off md1/fp1
    if ((POD_HALF_CLU == 1) && CORE_DUAL_FPMD) begin : g_tie_dual_fpmd_h1
      assign md1_req_valid     = 1'b0;
      assign md1_req_op        = mosaic_pkg::MD_MUL;
      assign md1_req_w         = 1'b0;
      assign md1_req_a         = '0;
      assign md1_req_b         = '0;
      assign md1_req_rob_index = '0;
      assign md1_req_rob_gen   = '0;
      assign md1_req_uop_index = '0;
      assign md1_req_dst_tag   = '0;
      assign md1_req_dst_gen   = '0;
      assign md1_req_mac_valid  = 1'b0;
      assign md1_req_mac_addw   = 1'b0;
      assign md1_req_mac_dst2_v = 1'b0;
      assign md1_req_mac_c      = '0;
      assign md1_req_dst2_tag   = '0;
      assign md1_req_dst2_gen   = '0;
      assign fp1_req_valid     = 1'b0;
      assign fp1_req_op        = mosaic_pkg::FP_ADD;
      assign fp1_req_fmt       = 1'b0;
      assign fp1_req_rm        = 3'd0;
      assign fp1_req_dst_fp    = 1'b0;
      assign fp1_req_src1_fp   = 1'b0;
      assign fp1_req_src2_fp   = 1'b0;
      assign fp1_req_iw        = 1'b0;
      assign fp1_req_is        = 1'b0;
      assign fp1_req_a         = '0;
      assign fp1_req_b         = '0;
      assign fp1_req_c         = '0;
      assign fp1_req_rob_index = '0;
      assign fp1_req_rob_gen   = '0;
      assign fp1_req_uop_index = '0;
      assign fp1_req_dst_tag   = '0;
      assign fp1_req_dst_gen   = '0;
    end

    // Cluster 0 shared MulDiv / FP route with Master -> Worker MulDiv donation
    logic [CORE_IDX_W-1:0]  w_md_ridx;
    logic [CORE_RGEN_W-1:0] w_md_rgen;
    logic [CORE_UOP_W-1:0]  w_md_uidx;
    mosaic_pkg::md_op_e     w_md_op;
    logic                   w_md_w;
    logic [CORE_XLEN-1:0]   w_md_a, w_md_b, w_md_mac_c;
    logic [CORE_TAG_W-1:0]  w_md_dtag, w_md_d2tag;
    logic [CORE_IGEN_W-1:0] w_md_dgen, w_md_d2gen;
    logic                   w_md_mac_v, w_md_mac_addw, w_md_mac_d2v;

    assign {w_md_ridx, w_md_rgen, w_md_uidx, w_md_op, w_md_w, w_md_a, w_md_b,
            w_md_dtag, w_md_dgen, w_md_mac_v, w_md_mac_addw, w_md_mac_d2v,
            w_md_mac_c, w_md_d2tag, w_md_d2gen} = pod_donor_w_md_pay_i;

    wire can_donate_md_c = pod_donor_master_en_i && !omni_md0_cand_c &&
                           !(CORE_DUAL_DST && c_md_req_mac_dst2_v[0]) &&
                           !br_rec_fire_c && !redirect_valid;
    wire pick_donor_md_c = can_donate_md_c && pod_donor_m_md_ready_i &&
                           (!md_req_ready || pod_md_rr_q);

    assign pod_donor_m_md_valid_o = c_md_req_valid[0] && pick_donor_md_c;
    assign pod_donor_m_md_pay_o   = {
        c_md_req_rob_index[0], c_md_req_rob_gen[0], c_md_req_uop_index[0],
        c_md_req_op[0], c_md_req_w[0], c_md_req_a[0], c_md_req_b[0],
        c_md_req_dst_tag[0], c_md_req_dst_gen[0],
        c_md_req_mac_valid[0], c_md_req_mac_addw[0], c_md_req_mac_dst2_v[0],
        c_md_req_mac_c[0], c_md_req_dst2_tag[0], c_md_req_dst2_gen[0]
    };

    wire fp0_pod_borrow_can_c  = CORE_W4_CHIMERA && !pod_donor_worker_en_i &&
                                 !omni_md0_cand_c && !c_md_req_mac_valid[0] &&
                                 !br_rec_fire_c && !redirect_valid &&
                                 !pick_donor_md_c && md0_iter_busy_q && !md_req_ready && fp_req_ready;
    wire fp0_pod_borrow_fire_c = fp0_pod_borrow_can_c && c_md_req_valid[0];

    assign md_req_valid      = pod_donor_worker_en_i
                             ? pod_donor_w_md_valid_i
                             : (c_md_req_valid[0] && !omni_md0_hit_c && !pick_donor_md_c && !fp0_pod_borrow_fire_c);
    assign c_md_req_ready[0] = pod_donor_worker_en_i ? 1'b0
                             : (omni_md0_cand_c ? omni_md0_rdy_c
                                                : (md_req_ready || (can_donate_md_c && pod_donor_m_md_ready_i) ||
                                                   fp0_pod_borrow_can_c));
    assign md_req_op         = pod_donor_worker_en_i ? w_md_op        : c_md_req_op[0];
    assign md_req_w          = pod_donor_worker_en_i ? w_md_w         : c_md_req_w[0];
    assign md_req_a          = pod_donor_worker_en_i ? w_md_a         : c_md_req_a[0];
    assign md_req_b          = pod_donor_worker_en_i ? w_md_b         : c_md_req_b[0];
    assign md_req_rob_index  = pod_donor_worker_en_i ? w_md_ridx      : c_md_req_rob_index[0];
    assign md_req_rob_gen    = pod_donor_worker_en_i ? w_md_rgen      : c_md_req_rob_gen[0];
    assign md_req_uop_index  = pod_donor_worker_en_i ? w_md_uidx      : c_md_req_uop_index[0];
    assign md_req_dst_tag    = pod_donor_worker_en_i ? w_md_dtag      : c_md_req_dst_tag[0];
    assign md_req_dst_gen    = pod_donor_worker_en_i ? w_md_dgen      : c_md_req_dst_gen[0];
    assign md_req_mac_valid  = pod_donor_worker_en_i ? w_md_mac_v     : c_md_req_mac_valid[0];
    assign md_req_mac_addw   = pod_donor_worker_en_i ? w_md_mac_addw  : c_md_req_mac_addw[0];
    assign md_req_mac_dst2_v = pod_donor_worker_en_i ? w_md_mac_d2v   : c_md_req_mac_dst2_v[0];
    assign md_req_mac_c      = pod_donor_worker_en_i ? w_md_mac_c     : c_md_req_mac_c[0];
    assign md_req_dst2_tag   = pod_donor_worker_en_i ? w_md_d2tag     : c_md_req_dst2_tag[0];
    assign md_req_dst2_gen   = pod_donor_worker_en_i ? w_md_d2gen     : c_md_req_dst2_gen[0];

    assign fp_req_valid          = !pod_donor_worker_en_i && (c_fp_req_valid[0] || fp0_pod_borrow_fire_c);
    assign c_fp_req_ready[0]     = pod_donor_worker_en_i ? 1'b0 : fp_req_ready;
    assign fp_req_int_borrow_en_c = fp0_pod_borrow_fire_c;
    assign fp_req_int_borrow_op_c = c_md_req_op[0];
    assign fp_req_op         = c_fp_req_op[0];
    assign fp_req_fmt        = c_fp_req_fmt[0];
    assign fp_req_rm         = c_fp_req_rm[0];
    assign fp_req_dst_fp     = fp0_pod_borrow_fire_c ? 1'b0 : c_fp_req_dst_fp[0];
    assign fp_req_src1_fp    = fp0_pod_borrow_fire_c ? 1'b0 : c_fp_req_src1_fp[0];
    assign fp_req_src2_fp    = fp0_pod_borrow_fire_c ? 1'b0 : c_fp_req_src2_fp[0];
    assign fp_req_iw         = fp0_pod_borrow_fire_c ? c_md_req_w[0]         : c_fp_req_iw[0];
    assign fp_req_is         = c_fp_req_is[0];
    assign fp_req_a          = fp0_pod_borrow_fire_c ? c_md_req_a[0]         : c_fp_req_a[0];
    assign fp_req_b          = fp0_pod_borrow_fire_c ? c_md_req_b[0]         : c_fp_req_b[0];
    assign fp_req_c          = c_fp_req_c[0];
    assign fp_req_rob_index  = fp0_pod_borrow_fire_c ? c_md_req_rob_index[0] : c_fp_req_rob_index[0];
    assign fp_req_rob_gen    = fp0_pod_borrow_fire_c ? c_md_req_rob_gen[0]   : c_fp_req_rob_gen[0];
    assign fp_req_uop_index  = fp0_pod_borrow_fire_c ? c_md_req_uop_index[0] : c_fp_req_uop_index[0];
    assign fp_req_dst_tag    = fp0_pod_borrow_fire_c ? c_md_req_dst_tag[0]   : c_fp_req_dst_tag[0];
    assign fp_req_dst_gen    = fp0_pod_borrow_fire_c ? c_md_req_dst_gen[0]   : c_fp_req_dst_gen[0];

    assign pod_donor_w_md_ready_o    = pod_donor_worker_en_i && md_req_ready;
    assign pod_donor_w_md_wb_valid_o = pod_donor_worker_en_i && md_wb_valid;
    assign pod_donor_w_md_wb_ev_o    = md_wb_ev;

    assign pod_donor_md_loc_wb_valid_c = pod_donor_worker_en_i ? 1'b0 : md_wb_valid;
    assign md_wb_ready                 = pod_donor_worker_en_i ? pod_donor_w_md_wb_ready_i
                                                               : pod_donor_md_loc_wb_ready_c;

    assign pod_donor_worker_busy_o = (|clu_busy_vec_c) || md0_unit_busy || md_wb_valid;

    for (genvar k = 0; k < POD_HALF_CLU; k++) begin : g_pmu_grant
      assign pod_grant_lows_c[4*k +: 4] = c_grant_total[k][3:0];
    end
    mosaic_pod_exec #(.CLUSTERS(POD_HALF_CLU)) u_pmu_exec (
        .clk(clk), .rst(rst), .totals_i(pod_grant_lows_c),
        .donate_i(pod_donor_m_md_valid_o && pod_donor_m_md_ready_i),
        .grants_o(pod_grant_delta_c), .local_o(pod_local_delta_c)
    );

    always_ff @(posedge clk) begin : ff_pod_pmu_track
      if (rst) begin
        pod_md_rr_q <= 1'b0;
      end else begin
        if (!pod_donor_worker_en_i && c_md_req_valid[0] && c_md_req_ready[0] &&
            !omni_md0_cand_c && !(CORE_DUAL_DST && c_md_req_mac_dst2_v[0])) begin
          pod_md_rr_q <= ~pod_md_rr_q;
        end
      end
    end

    always_comb begin : comb_pod_pmu_inc
      logic [3:0] iss_v, wb_v;
      iss_v       = 4'd0;
      wb_v        = 4'd0;
      for (int unsigned k = 0; k < POD_HALF_CLU; k++) begin
        iss_v = iss_v + {3'd0, (phys_ins0_v_c[k] && phys_ins0_rdy_w[k])}
                      + {3'd0, (phys_ins1_v_c[k] && phys_ins1_rdy_w[k])};
        wb_v = wb_v + {3'd0, (c_wb_valid[k] && c_wb_ready[k])}
                    + {3'd0, (CORE_CLU_DUAL_WB && c_wb1_valid[k] && c_wb1_ready[k])}
                    + {3'd0, (CORE_DUAL_DST && c_fus_wb_valid[k] && c_fus_wb_ready[k])}
                    + {3'd0, (CORE_DUAL_DST && CORE_CLU_DUAL_FUS && c_fus_wb1_valid[k] && c_fus_wb1_ready[k])};
      end
      wb_v  = wb_v + {3'd0, ((fp_wb_valid && fp_wb_ready) ||
                             (pod_donor_md_loc_wb_valid_c && pod_donor_md_loc_wb_ready_c))};
      if (pod_donor_worker_en_i) begin
        pod_donor_local_issue_inc_o = 4'd0;
        pod_donor_local_exec_inc_o  = 4'd0;
        pod_donor_local_wb_inc_o    = 4'd0;
        pod_donor_worker_exec_inc_o = pod_grant_delta_c + {3'd0, (pod_donor_w_md_valid_i && pod_donor_w_md_ready_o)};
      end else begin
        pod_donor_local_issue_inc_o = iss_v;
        pod_donor_local_exec_inc_o  = pod_local_delta_c;
        pod_donor_local_wb_inc_o    = wb_v;
        pod_donor_worker_exec_inc_o = 4'd0;
      end
    end

    /* verilator lint_off UNUSEDSIGNAL */
    wire _unused_pod_donor_w_wu = &{1'b0, pod_donor_w_wu_valid_i, pod_donor_w_wu_pay_i};
    /* verilator lint_on UNUSEDSIGNAL */
  end

  // Aggregate MUL/DIV execution counter across active shared channels.
  assign md_ctr = CORE_DUAL_FPMD ? (c_md_ctr[0] + c_md_ctr[CORE_CLS1_IDX]) : c_md_ctr[0];

  // ==========================================================================
  // 7. Independent iterative engines sharing one admission and WB port
  // ==========================================================================
  // Wave 20B Track 4: Coarse-grain single-stage ICG for MUL/DIV unit 0
  // (1-cycle registered tail hangover ensures clean completion/flush settling).
  logic md0_icg_raw_en, md0_icg_tail_q, md0_icg_en, md0_clk;
  assign md0_icg_raw_en = rst || md_req_valid || md0_unit_busy ||
                          md_wb_valid || md_wb2_valid ||
                          redirect_valid || br_rec_fire_c ||
                          (POD_DONOR_CAPABLE && (pod_donor_w_flush_i || pod_donor_exit_flush_i || pod_donor_w_pflush_v_i));
  always_ff @(posedge clk) begin : ff_md0_icg_tail
    if (rst) md0_icg_tail_q <= 1'b1;
    else     md0_icg_tail_q <= md0_icg_raw_en;
  end
  assign md0_icg_en = md0_icg_raw_en || md0_icg_tail_q;
  if (ICG_EN) begin : g_md0_icg
    mosaic_icg u_icg_md0 (
        .clk_i     (clk),
        .en_i      (md0_icg_en),
        .test_en_i (1'b0),
        .gclk_o    (md0_clk)
    );
  end else begin : g_no_md0_icg
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_md0_icg_en;
    assign unused_md0_icg_en = md0_icg_en;
    /* verilator lint_on UNUSEDSIGNAL */
    assign md0_clk = clk;
  end

  mosaic_md_unit #(
      .HART_ID     (HART_ID),
      .PIPE_MUL_4S (CORE_W4_CHIMERA)
  ) u_md_unit (
      .clk             (md0_clk),
      .rst             (rst),
      .req_valid       (md_req_valid),
      .req_ready       (md_req_ready),
      .req_op          (md_req_op),
      .req_w           (md_req_w),
      .req_a           (md_req_a),
      .req_b           (md_req_b),
      .req_rob_index   (md_req_rob_index),
      .req_rob_gen     (md_req_rob_gen),
      .req_uop_index   (md_req_uop_index),
      .req_dst_tag     (md_req_dst_tag),
      .req_dst_gen     (md_req_dst_gen),
      .flush_i         (redirect_valid ||
                        (POD_DONOR_CAPABLE && pod_donor_worker_en_i &&
                         (pod_donor_w_flush_i || pod_donor_exit_flush_i))),
      .wb_ev           (md_wb_ev),
      .wb_valid        (md_wb_valid),
      .wb_ready        (md_wb_ready),
      .o_busy          (md0_unit_busy),
      .o_accepted_ctr  (),
      .o_completed_ctr (),
      .o_cancelled_ctr (),
      .o_killed_res_ctr(),
      .fast_mul_en_i   (fe_fast_fetch_en_i),
      .pflush_valid_i  ((POD_DONOR_CAPABLE && pod_donor_worker_en_i) ? pod_donor_w_pflush_v_i    : br_rec_fire_c),
      .pflush_head_i   ((POD_DONOR_CAPABLE && pod_donor_worker_en_i) ? pod_donor_w_pflush_head_i : rob_head_index[0]),
      .pflush_keep_i   ((POD_DONOR_CAPABLE && pod_donor_worker_en_i) ? pod_donor_w_pflush_keep_i : br_rec_keep_cnt_c),
      .req_mac_valid_i (md_req_mac_valid),
      .req_mac_addw_i  (md_req_mac_addw),
      .req_mac_dst2_v_i(CORE_DUAL_DST && md_req_mac_dst2_v),
      .req_mac_c_i     (md_req_mac_c),
      .req_dst2_tag_i  (md_req_dst2_tag),
      .req_dst2_gen_i  (md_req_dst2_gen),
      .wb2_valid_o     (md_wb2_valid),
      .wb2_ev_o        (md_wb2_ev),
      .wb2_ready_i     (md_wb2_ready)
  );

  // ==========================================================================
  // 7a-0. The FP and vector unit counts (docs/scalability-plan.md S-3)
  // ==========================================================================
  // FP count selects independent engines within mosaic_fp_unit. One admission
  // port routes successive macros to available engines; fair, held completion
  // arbitration drains them through the shared FP/MUL writeback port. Each
  // engine retains its own speculative identity and flags. This count is per
  // mosaic_core instance, not an aggregate shared resource across hart cores.
  //
  // Vector units and physical lanes form a real E-by-L execution pool sharing
  // one head descriptor and architectural VRF, with a read-before-write barrier.
  // Invalid counts fail elaboration rather than silently narrowing the machine.
  //
  // The same refusal covers the three fabric hardware counts this module owns,
  // each of which the schema and config_check cap for the same reason:
  //
  //   * Clusters. One mosaic_cluster instance is generated per configured
  //     index, and the dispatch, redirect-arbiter and writeback paths own one
  //     port set per instance (the generated g_cluster fabric). A count
  //     outside the schema's 1..4 has no owner and fails elaboration.
  //   * MUL/DIV. The configured per-core pool retains independent identities
  //     and arbitrates completed engines through the existing shared WB port.
  //   * Load/store. Configured independent physical pipes share tagged cache
  //     ownership, one architectural reservation and serialized store drain.

  generate
    if (CORE_FP_UNITS < 1) begin : g_bad_fp_units_low
      mosaic_core_contract_violation u_fp_units_low();
    end
    if ((CORE_FP_UNITS > 4) || (CORE_FP_UNITS > CORE_ROB_N)) begin : g_bad_fp_units_high
      mosaic_core_contract_violation u_fp_units_high();
    end
    if (VEC_ENABLE && (CORE_VEC_UNITS < 1)) begin : g_bad_vec_units_low
      mosaic_core_contract_violation u_vec_units_low();
    end
    if (VEC_ENABLE && (CORE_VEC_UNITS > 4 || CORE_VEC_LANES < 1 ||
        CORE_VEC_SLOTS > 8)) begin : g_bad_vec_units_high
      mosaic_core_contract_violation u_vec_units_high();
    end
    if (CORE_CLUSTERS < 1 || CORE_CLUSTERS > 6) begin : g_bad_clusters
      mosaic_core_contract_violation u_clusters();
    end
    if (CORE_MULDIV_UNITS < 1 || CORE_MULDIV_UNITS > 4 ||
        CORE_MULDIV_UNITS > CORE_ROB_N) begin : g_bad_muldiv_units
      mosaic_core_contract_violation u_muldiv_units();
    end
    if (CORE_LSU_UNITS < 1 || CORE_LSU_UNITS > 4) begin : g_bad_lsu_units
      mosaic_core_contract_violation u_lsu_units();
    end
  endgenerate

  // ==========================================================================
  // 7a. The shared floating-point unit and the FP flag sideband (I-050)
  // ==========================================================================
  // The FP unit is reached exactly as the shared MUL/DIV unit is: cluster 0
  // grants an FP macro to its request port, the unit executes it with the
  // operands the issue queue captured, and the completion comes back as an
  // ordinary writeback event. It is speculative -- the operation runs as soon as
  // its sources are ready -- which is what makes "an executed but squashed FP
  // operation" a real state for the precise-fflags rule to handle.
  // Wave 20B Track 4: Coarse-grain single-stage ICG for scalar FP unit 0.
  logic fp0_icg_raw_en, fp0_icg_tail_q, fp0_icg_en, fp0_clk;
  assign fp0_icg_raw_en = rst || fp_req_valid || fp0_unit_busy ||
                          fp_wb_valid || redirect_valid || br_rec_fire_c;
  always_ff @(posedge clk) begin : ff_fp0_icg_tail
    if (rst) fp0_icg_tail_q <= 1'b1;
    else     fp0_icg_tail_q <= fp0_icg_raw_en;
  end
  assign fp0_icg_en = fp0_icg_raw_en || fp0_icg_tail_q;
  if (ICG_EN) begin : g_fp0_icg
    mosaic_icg u_icg_fp0 (
        .clk_i     (clk),
        .en_i      (fp0_icg_en),
        .test_en_i (1'b0),
        .gclk_o    (fp0_clk)
    );
  end else begin : g_no_fp0_icg
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_fp0_icg_en;
    assign unused_fp0_icg_en = fp0_icg_en;
    /* verilator lint_on UNUSEDSIGNAL */
    assign fp0_clk = clk;
  end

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

  always_comb begin : comb_fp80_req_sideband
    /* verilator lint_off UNUSEDSIGNAL */
    logic [7:0] m0_v, m1_v;
    /* verilator lint_on UNUSEDSIGNAL */
    m0_v                    = CORE_UVRF_EN ? rob_fp80_meta_q[fp_req_rob_index] : 8'd0;
    fp_req_fp80_en_c        = CORE_W4_CHIMERA && uv_v31_part_en_c && !fp_req_int_borrow_en_c && m0_v[7];
    fp_req_fp80_to_narrow_c = m0_v[6];
    fp_req_fp80_aux_op_c    = m0_v[5:4];
    fp_req_fp80_pc_c        = (m0_v[1:0] == 2'd0) ? 2'b11 : m0_v[1:0];
    fp_req_a_hi16_c         = fp_req_fp80_en_c ? uv_read_hi16(rob_fp_src1_ptag_q[fp_req_rob_index]) : 16'd0;
    fp_req_b_hi16_c         = fp_req_fp80_en_c ? uv_read_hi16(rob_fp_src2_ptag_q[fp_req_rob_index]) : 16'd0;
    fp_req_c_hi16_c         = fp_req_fp80_en_c ? uv_read_hi16(rob_fp_src3_ptag_q[fp_req_rob_index]) : 16'd0;

    m1_v                     = (CORE_UVRF_EN && CORE_DUAL_FPMD) ? rob_fp80_meta_q[fp1_req_rob_index] : 8'd0;
    fp1_req_fp80_en_c        = CORE_W4_CHIMERA && CORE_DUAL_FPMD && uv_v31_part_en_c && !fp1_req_int_borrow_en_c && m1_v[7];
    fp1_req_fp80_to_narrow_c = m1_v[6];
    fp1_req_fp80_aux_op_c    = m1_v[5:4];
    fp1_req_fp80_pc_c        = (m1_v[1:0] == 2'd0) ? 2'b11 : m1_v[1:0];
    fp1_req_a_hi16_c         = fp1_req_fp80_en_c ? uv_read_hi16(rob_fp_src1_ptag_q[fp1_req_rob_index]) : 16'd0;
    fp1_req_b_hi16_c         = fp1_req_fp80_en_c ? uv_read_hi16(rob_fp_src2_ptag_q[fp1_req_rob_index]) : 16'd0;
    fp1_req_c_hi16_c         = fp1_req_fp80_en_c ? uv_read_hi16(rob_fp_src3_ptag_q[fp1_req_rob_index]) : 16'd0;
  end

  always_ff @(posedge clk) begin : ff_fp_int_borrow_ctr
    if (rst) begin
      fp_int_borrow_ctr_q <= 32'd0;
      md0_iter_busy_q     <= 1'b0;
      md1_iter_busy_q     <= 1'b0;
    end else begin
      fp_int_borrow_ctr_q <= fp_int_borrow_ctr_q +
                             {31'd0, (fp_req_valid && fp_req_ready && fp_req_int_borrow_en_c)} +
                             {31'd0, (CORE_DUAL_FPMD && fp1_req_valid && fp1_req_ready && fp1_req_int_borrow_en_c)};
      if (redirect_valid || (POD_DONOR_CAPABLE && pod_donor_worker_en_i &&
                             (pod_donor_w_flush_i || pod_donor_exit_flush_i))) begin
        md0_iter_busy_q <= 1'b0;
      end else if (md_req_valid && md_req_ready && md_req_op[2]) begin
        md0_iter_busy_q <= 1'b1;
      end else if ((md_wb_valid && md_wb_ready) || !md0_unit_busy) begin
        md0_iter_busy_q <= 1'b0;
      end
      if (!CORE_DUAL_FPMD || redirect_valid) begin
        md1_iter_busy_q <= 1'b0;
      end else if (md1_req_valid && md1_req_ready && md1_req_op[2]) begin
        md1_iter_busy_q <= 1'b1;
      end else if ((md1_wb_valid && md1_wb_ready) || !md1_unit_busy) begin
        md1_iter_busy_q <= 1'b0;
      end
    end
  end

  // W4 v4.0: In Chimera unified FP/SIMD overlay mode, guest FP32 operands may have
  // upper bits zeroed (UP_ZERO_UPPER) or lane-preserved (UP_KEEP_128), so box
  // [63:32] to 32'hFFFF_FFFF entering mosaic_fp_unit when req_fmt == 1 (FP32)
  // (never box raw Int64 borrow operands or FP80 64-bit mantissas!).
  assign fp_req_a_eff  = (CORE_UVRF_EN && cvm_overlay_fp_vec_c && fp_req_fmt  && fp_req_src1_fp &&
                          !fp_req_int_borrow_en_c && !(fp_req_fp80_en_c && !(fp_req_fp80_aux_op_c == 2'd3 && !fp_req_fp80_to_narrow_c)))
                         ? {32'hFFFF_FFFF, fp_req_a[31:0]}  : fp_req_a;
  assign fp_req_b_eff  = (CORE_UVRF_EN && cvm_overlay_fp_vec_c && fp_req_fmt  && fp_req_src2_fp &&
                          !fp_req_int_borrow_en_c && !fp_req_fp80_en_c)
                         ? {32'hFFFF_FFFF, fp_req_b[31:0]}  : fp_req_b;
  assign fp_req_c_eff  = (CORE_UVRF_EN && cvm_overlay_fp_vec_c && fp_req_fmt &&
                          !fp_req_int_borrow_en_c && !fp_req_fp80_en_c)
                         ? {32'hFFFF_FFFF, fp_req_c[31:0]}  : fp_req_c;
  assign fp1_req_a_eff = (CORE_UVRF_EN && cvm_overlay_fp_vec_c && fp1_req_fmt && fp1_req_src1_fp &&
                          !fp1_req_int_borrow_en_c && !(fp1_req_fp80_en_c && !(fp1_req_fp80_aux_op_c == 2'd3 && !fp1_req_fp80_to_narrow_c)))
                         ? {32'hFFFF_FFFF, fp1_req_a[31:0]} : fp1_req_a;
  assign fp1_req_b_eff = (CORE_UVRF_EN && cvm_overlay_fp_vec_c && fp1_req_fmt && fp1_req_src2_fp &&
                          !fp1_req_int_borrow_en_c && !fp1_req_fp80_en_c)
                         ? {32'hFFFF_FFFF, fp1_req_b[31:0]} : fp1_req_b;
  assign fp1_req_c_eff = (CORE_UVRF_EN && cvm_overlay_fp_vec_c && fp1_req_fmt &&
                          !fp1_req_int_borrow_en_c && !fp1_req_fp80_en_c)
                         ? {32'hFFFF_FFFF, fp1_req_c[31:0]} : fp1_req_c;

  always_comb begin : comb_fp_wb_uvrf_zero32
    logic [CORE_UVRF_TAG_W-1:0] p0_v, p1_v;
    fp_wb_ev_eff  = fp_wb_ev;
    fp1_wb_ev_eff = fp1_wb_ev;
    p0_v = CORE_UVRF_TAG_W'(fp_wb_ev.dst.tag  - CORE_TAG_W'(CORE_UVRF_TAG_BASE));
    p1_v = CORE_UVRF_TAG_W'(fp1_wb_ev.dst.tag - CORE_TAG_W'(CORE_UVRF_TAG_BASE));
    if (CORE_UVRF_EN && (32'(fp_wb_ev.dst.tag) >= 32'(CORE_UVRF_TAG_BASE)) &&
        (32'(p0_v) < 32'(CORE_UVRF_ENTRIES)) && uv_tag_zero32_q[p0_v]) begin
      fp_wb_ev_eff.value = {32'd0, fp_wb_ev.value[31:0]};
    end
    if (CORE_UVRF_EN && (32'(fp1_wb_ev.dst.tag) >= 32'(CORE_UVRF_TAG_BASE)) &&
        (32'(p1_v) < 32'(CORE_UVRF_ENTRIES)) && uv_tag_zero32_q[p1_v]) begin
      fp1_wb_ev_eff.value = {32'd0, fp1_wb_ev.value[31:0]};
    end
    fp_wb_uv_blk_c  = CORE_UVRF_EN && uv_wbq_full_c && fp_wb_valid  &&
                      (32'(fp_wb_ev.dst.tag)  >= 32'(CORE_UVRF_TAG_BASE));
    fp1_wb_uv_blk_c = CORE_UVRF_EN && uv_wbq_full_c && fp1_wb_valid &&
                      (32'(fp1_wb_ev.dst.tag) >= 32'(CORE_UVRF_TAG_BASE));
  end

  mosaic_fp_unit #(
      .HART_ID       (HART_ID),
      .FAST_DIV_SQRT (CORE_L1D_NB_EN && !POD_F2_LEAN),
      .PIPE_FMA_DEEP ((CORE_ALLOC_N >= 4) && !POD_F2_LEAN),
      .FP80_EN       (CORE_W4_CHIMERA)
  ) u_fp (
      .clk             (fp0_clk),
      .rst             (rst),
      .req_valid       (fp_req_valid),
      .req_ready       (fp_req_ready),
      .req_op          (fp_req_op),
      .req_fmt         (fp_req_fmt),
      .req_rm          (fp_req_rm),
      .req_dst_fp      (fp_req_dst_fp),
      .req_src1_fp     (fp_req_src1_fp),
      .req_src2_fp     (fp_req_src2_fp),
      .req_iw          (fp_req_iw),
      .req_is          (fp_req_is),
      .req_a           (fp_req_a_eff),
      .req_b           (fp_req_b_eff),
      .req_c           (fp_req_c_eff),
      .req_rob_index   (fp_req_rob_index),
      .req_rob_gen     (fp_req_rob_gen),
      .req_uop_index   (fp_req_uop_index),
      .req_dst_tag     (fp_req_dst_tag),
      .req_dst_gen     (fp_req_dst_gen),
      .frm_i           (o_csr_frm),
      .flush_i         (redirect_valid),
      .wb_ev           (fp_wb_ev),
      .wb_valid        (fp_wb_valid),
      .wb_ready        (fp_wb_ready),
      .wb_fflags       (fp_wb_fflags),
      .wb_modifies_fs  (),
      .o_busy          (fp0_unit_busy),
      .o_issue_ctr     (fp0_issue_ctr),
      .o_commit_ctr    (fp0_commit_ctr),
      .o_flags_ctr     (fp0_flags_ctr),
      .fast_div_en_i        (fe_fast_fetch_en_i),
      .pflush_valid_i       (br_rec_fire_c),
      .pflush_head_i        (rob_head_index[0]),
      .pflush_keep_i        (br_rec_keep_cnt_c),
      .req_fp80_en_i        (fp_req_fp80_en_c),
      .req_a_hi16_i         (fp_req_a_hi16_c),
      .req_b_hi16_i         (fp_req_b_hi16_c),
      .req_c_hi16_i         (fp_req_c_hi16_c),
      .req_fp80_pc_i        (fp_req_fp80_pc_c),
      .req_fp80_aux_op_i    (fp_req_fp80_aux_op_c),
      .req_fp80_to_narrow_i (fp_req_fp80_to_narrow_c),
      .req_int_borrow_en_i  (fp_req_int_borrow_en_c),
      .req_int_borrow_op_i  (fp_req_int_borrow_op_c),
      .wb_hi16_o            (fp_wb_hi16_w),
      .wb_fp80_cc_o         (fp_wb_fp80_cc_w),
      .wb_is_fp80_o         (fp_wb_is_fp80_w),
      .wb_is_int_borrow_o   (fp_wb_is_int_borrow_w)
  );

  generate
    if (CORE_DUAL_FPMD) begin : g_dual_fpmd
      logic md1_icg_raw_en, md1_icg_tail_q, md1_icg_en, md1_clk;
      assign md1_icg_raw_en = rst || md1_req_valid || md1_unit_busy ||
                              md1_wb_valid || md1_wb2_valid ||
                              redirect_valid || br_rec_fire_c;
      always_ff @(posedge clk) begin : ff_md1_icg_tail
        if (rst) md1_icg_tail_q <= 1'b1;
        else     md1_icg_tail_q <= md1_icg_raw_en;
      end
      assign md1_icg_en = md1_icg_raw_en || md1_icg_tail_q;
      if (ICG_EN) begin : g_md1_icg
        mosaic_icg u_icg_md1 (
            .clk_i     (clk),
            .en_i      (md1_icg_en),
            .test_en_i (1'b0),
            .gclk_o    (md1_clk)
        );
      end else begin : g_no_md1_icg
        /* verilator lint_off UNUSEDSIGNAL */
        logic unused_md1_icg_en;
        assign unused_md1_icg_en = md1_icg_en;
        /* verilator lint_on UNUSEDSIGNAL */
        assign md1_clk = clk;
      end

      mosaic_md_unit #(
          .HART_ID     (HART_ID),
          .PIPE_MUL_4S (CORE_W4_CHIMERA)
      ) u_md_unit1 (
          .clk             (md1_clk),
          .rst             (rst),
          .req_valid       (md1_req_valid),
          .req_ready       (md1_req_ready),
          .req_op          (md1_req_op),
          .req_w           (md1_req_w),
          .req_a           (md1_req_a),
          .req_b           (md1_req_b),
          .req_rob_index   (md1_req_rob_index),
          .req_rob_gen     (md1_req_rob_gen),
          .req_uop_index   (md1_req_uop_index),
          .req_dst_tag     (md1_req_dst_tag),
          .req_dst_gen     (md1_req_dst_gen),
          .flush_i         (redirect_valid),
          .wb_ev           (md1_wb_ev),
          .wb_valid        (md1_wb_valid),
          .wb_ready        (md1_wb_ready),
          .o_busy          (md1_unit_busy),
          .o_accepted_ctr  (),
          .o_completed_ctr (),
          .o_cancelled_ctr (),
          .o_killed_res_ctr(),
          .fast_mul_en_i   (fe_fast_fetch_en_i),
          .pflush_valid_i  (br_rec_fire_c),
          .pflush_head_i   (rob_head_index[0]),
          .pflush_keep_i   (br_rec_keep_cnt_c),
          .req_mac_valid_i (md1_req_mac_valid),
          .req_mac_addw_i  (md1_req_mac_addw),
          .req_mac_dst2_v_i(CORE_DUAL_DST && md1_req_mac_dst2_v),
          .req_mac_c_i     (md1_req_mac_c),
          .req_dst2_tag_i  (md1_req_dst2_tag),
          .req_dst2_gen_i  (md1_req_dst2_gen),
          .wb2_valid_o     (md1_wb2_valid),
          .wb2_ev_o        (md1_wb2_ev),
          .wb2_ready_i     (md1_wb2_ready)
      );

      logic fp1_icg_raw_en, fp1_icg_tail_q, fp1_icg_en, fp1_clk;
      assign fp1_icg_raw_en = rst || fp1_req_valid || fp1_unit_busy ||
                              fp1_wb_valid || redirect_valid || br_rec_fire_c;
      always_ff @(posedge clk) begin : ff_fp1_icg_tail
        if (rst) fp1_icg_tail_q <= 1'b1;
        else     fp1_icg_tail_q <= fp1_icg_raw_en;
      end
      assign fp1_icg_en = fp1_icg_raw_en || fp1_icg_tail_q;
      if (ICG_EN) begin : g_fp1_icg
        mosaic_icg u_icg_fp1 (
            .clk_i     (clk),
            .en_i      (fp1_icg_en),
            .test_en_i (1'b0),
            .gclk_o    (fp1_clk)
        );
      end else begin : g_no_fp1_icg
        /* verilator lint_off UNUSEDSIGNAL */
        logic unused_fp1_icg_en;
        assign unused_fp1_icg_en = fp1_icg_en;
        /* verilator lint_on UNUSEDSIGNAL */
        assign fp1_clk = clk;
      end

      mosaic_fp_unit #(
          .HART_ID       (HART_ID),
          .FAST_DIV_SQRT (CORE_L1D_NB_EN),
          .PIPE_FMA_DEEP (CORE_ALLOC_N >= 4),
          .FP80_EN       (CORE_W4_CHIMERA)
      ) u_fp1 (
          .clk             (fp1_clk),
          .rst             (rst),
          .req_valid       (fp1_req_valid),
          .req_ready       (fp1_req_ready),
          .req_op          (fp1_req_op),
          .req_fmt         (fp1_req_fmt),
          .req_rm          (fp1_req_rm),
          .req_dst_fp      (fp1_req_dst_fp),
          .req_src1_fp     (fp1_req_src1_fp),
          .req_src2_fp     (fp1_req_src2_fp),
          .req_iw          (fp1_req_iw),
          .req_is          (fp1_req_is),
          .req_a           (fp1_req_a_eff),
          .req_b           (fp1_req_b_eff),
          .req_c           (fp1_req_c_eff),
          .req_rob_index   (fp1_req_rob_index),
          .req_rob_gen     (fp1_req_rob_gen),
          .req_uop_index   (fp1_req_uop_index),
          .req_dst_tag     (fp1_req_dst_tag),
          .req_dst_gen     (fp1_req_dst_gen),
          .frm_i           (o_csr_frm),
          .flush_i         (redirect_valid),
          .wb_ev           (fp1_wb_ev),
          .wb_valid        (fp1_wb_valid),
          .wb_ready        (fp1_wb_ready),
          .wb_fflags       (fp1_wb_fflags),
          .wb_modifies_fs  (),
          .o_busy          (fp1_unit_busy),
          .o_issue_ctr     (fp1_issue_ctr),
          .o_commit_ctr    (fp1_commit_ctr),
          .o_flags_ctr          (fp1_flags_ctr),
          .fast_div_en_i        (fe_fast_fetch_en_i),
          .pflush_valid_i       (br_rec_fire_c),
          .pflush_head_i        (rob_head_index[0]),
          .pflush_keep_i        (br_rec_keep_cnt_c),
          .req_fp80_en_i        (fp1_req_fp80_en_c),
          .req_a_hi16_i         (fp1_req_a_hi16_c),
          .req_b_hi16_i         (fp1_req_b_hi16_c),
          .req_c_hi16_i         (fp1_req_c_hi16_c),
          .req_fp80_pc_i        (fp1_req_fp80_pc_c),
          .req_fp80_aux_op_i    (fp1_req_fp80_aux_op_c),
          .req_fp80_to_narrow_i (fp1_req_fp80_to_narrow_c),
          .req_int_borrow_en_i  (fp1_req_int_borrow_en_c),
          .req_int_borrow_op_i  (fp1_req_int_borrow_op_c),
          .wb_hi16_o            (fp1_wb_hi16_w),
          .wb_fp80_cc_o         (fp1_wb_fp80_cc_w),
          .wb_is_fp80_o         (fp1_wb_is_fp80_w),
          .wb_is_int_borrow_o   (fp1_wb_is_int_borrow_w)
      );

      assign port2b_valid = (fp1_wb_valid && !fp1_wb_uv_blk_c) | md1_wb_valid;
      assign port2b_ev    = (fp1_wb_valid && !fp1_wb_uv_blk_c) ? fp1_wb_ev_eff : md1_wb_ev;
      assign fp1_wb_ready = port2b_ready && !fp1_wb_uv_blk_c;
      assign md1_wb_ready = port2b_ready && !(fp1_wb_valid && !fp1_wb_uv_blk_c);
    end else begin : g_no_dual_fpmd
      assign md1_unit_busy     = 1'b0;
      assign fp1_unit_busy     = 1'b0;
      assign md1_req_valid     = 1'b0;
      assign md1_req_ready     = 1'b1;
      assign md1_req_op        = mosaic_pkg::MD_MUL;
      assign md1_req_w         = 1'b0;
      assign md1_req_a         = '0;
      assign md1_req_b         = '0;
      assign md1_req_rob_index = '0;
      assign md1_req_rob_gen   = '0;
      assign md1_req_uop_index = '0;
      assign md1_req_dst_tag   = '0;
      assign md1_req_dst_gen   = '0;
      assign fp1_req_valid     = 1'b0;
      assign fp1_req_ready     = 1'b1;
      assign fp1_req_op        = mosaic_pkg::FP_ADD;
      assign fp1_req_fmt       = 1'b0;
      assign fp1_req_rm        = 3'd0;
      assign fp1_req_dst_fp    = 1'b0;
      assign fp1_req_src1_fp   = 1'b0;
      assign fp1_req_src2_fp   = 1'b0;
      assign fp1_req_iw        = 1'b0;
      assign fp1_req_is        = 1'b0;
      assign fp1_req_a         = '0;
      assign fp1_req_b         = '0;
      assign fp1_req_c         = '0;
      assign fp1_req_rob_index = '0;
      assign fp1_req_rob_gen   = '0;
      assign fp1_req_uop_index = '0;
      assign fp1_req_dst_tag   = '0;
      assign fp1_req_dst_gen   = '0;
      assign md1_wb_valid      = 1'b0;
      assign md1_wb_ev         = '0;
      assign md1_wb_ready      = 1'b0;
      assign md1_wb2_valid     = 1'b0;
      assign md1_wb2_ev        = '0;
      assign md1_req_mac_valid = 1'b0;
      assign md1_req_mac_addw  = 1'b0;
      assign md1_req_mac_dst2_v= 1'b0;
      assign md1_req_mac_c     = '0;
      assign md1_req_dst2_tag  = '0;
      assign md1_req_dst2_gen  = '0;
      assign fp1_wb_valid      = 1'b0;
      assign fp1_wb_ev         = '0;
      assign fp1_wb_ready      = 1'b0;
      assign fp1_wb_fflags     = 5'd0;
      assign fp1_req_int_borrow_en_c = 1'b0;
      assign fp1_req_int_borrow_op_c = 3'd0;
      assign fp1_wb_hi16_w           = 16'd0;
      assign fp1_wb_fp80_cc_w        = 4'd0;
      assign fp1_wb_is_fp80_w        = 1'b0;
      assign fp1_wb_is_int_borrow_w  = 1'b0;
      assign fp1_issue_ctr     = 32'd0;
      assign fp1_commit_ctr    = 32'd0;
      assign fp1_flags_ctr     = 32'd0;
      assign port2b_valid      = 1'b0;
      assign port2b_ev         = '0;
    end
  endgenerate

  assign o_fp_issue_ctr  = fp0_issue_ctr  + fp1_issue_ctr;
  assign o_fp_commit_ctr = fp0_commit_ctr + fp1_commit_ctr;
  assign o_fp_flags_ctr  = fp0_flags_ctr  + fp1_flags_ctr;

  assign o_fp_merge_ctr = fp_merge_ctr;

  // ---------------------------------------------------- the vector evidence

  assign o_vec_vtype    = vec_vtype;
  assign o_vec_vl       = vec_vl;
  assign o_vec_vstart   = vec_vstart;
  assign o_vec_vcsr     = vec_vcsr;
`ifdef MOSAIC_LANE_MUTANT_VLEN_LEAK
  // NEGATIVE CONTROL: the runtime lane quota leaks into the architectural VLEN
  // read-back. The lane count must only change throughput, never VLEN; with
  // this define `vlenb` reads 16 + quota and the resize case's invariance check
  // fails with the value the DUT reported.
  assign o_vec_vlenb    = vec_vlenb + {59'd0, lane_quota};
`else
  assign o_vec_vlenb    = vec_vlenb;
`endif
  assign o_vec_vlmax    = vec_vlmax;
  assign o_vec_vill     = vec_vill;
  assign o_vec_macro_ctr = vec_macro_ctr;
  assign o_vec_elem_ctr  = vec_elem_ctr;
  assign o_vec_trap_ctr  = vec_trap_ctr;
  assign o_vec_retire_ctr = vec_retire_ctr;
  assign o_vec_fault_ctr  = vec_fault_ctr;
  assign o_vec_lsu_req_ctr = vec_lsu_req_ctr;
  assign o_vec_chain_accept_ctr = {16'd0, vec_chain_pkt_accept_ctr};
  assign o_vec_chain_refuse_ctr = {16'd0, vec_chain_pkt_refuse_ctr};
  assign o_vec_desc_alloc_ctr   = {16'd0, vec_desc_alloc_ctr};
  assign o_vec_desc_release_ctr = {16'd0, vec_desc_release_ctr};
  assign o_vec_alu_elems        = 32'(vec_w_alu_elems);
  assign o_vec_alu_src_rd_ctr   = vec_alu_src_rd_ctr;
  assign o_vec_alu_acc          = vec_alu_acc;
  assign o_vec_vrf_rd_ctr       = vec_vrf_rd_gnt_ctr;
  assign o_vec_vrf_wr_ctr       = vec_vrf_wr_gnt_ctr;
  assign o_vec_vrf_bad_ctr      = vec_vrf_rd_bad_ctr;
  assign o_vec_vrf_rows         = vec_vrf_rows;
  assign o_vec_vrf_banks        = vec_vrf_banks;
  // dbg0: the descriptor's legality decision and the restart controller's
  // outcome. dbg1: the descriptor's own record and the ALU's element walk.
  // dbg2: the chain's identity discipline and the vector CSR port's handshake.
  assign o_vec_dbg0 = { 8'd0, vec_desc_reason[3:0], vec_desc_sew_log2[2:0],
                        vec_desc_lmul_exp[3:0], vec_desc_elem_count[7:0],
                        vec_desc_vtype_legal, vec_desc_cfg_legal,
                        vec_desc_accepting, vec_desc_rob_entries_used[7:0],
                        vec_desc_fault_valid_out, vec_desc_fault_elem_out[6:0],
                        vec_desc_fault_code_out[3:0],
                        vec_rst_complete, vec_rst_retire_ok, vec_rst_fof_trim,
                        vec_rst_vl_write, vec_rst_restart_ready,
                        vec_rst_prefix_agree, vec_rst_vl_new[7:0] };
  assign o_vec_dbg1 = { 3'd0, vec_rst_restart_vstart[6:0], vec_rst_elems_committed[7:0],
                        vec_desc_vd_out[4:0], vec_desc_vl[7:0],
                        vec_desc_vstart[6:0], vec_desc_elems_done[7:0],
                        vec_alu_sat, vec_alu_cur[7:0],
                        vec_alu_trace_elem[7:0], vec_mem_req_size[3] };
  assign o_vec_dbg2 = 64'({ vec_desc_rob_index[CORE_IDX_W-1:0],
                            vec_desc_rob_gen[CORE_RGEN_W-1:0],
                            vec_desc_uop_index[CORE_UOP_W-1:0],
                            vec_chain_valid, vec_chain_done, vec_chain_fault,
                            vec_chain_fault_elem[6:0], vec_chain_gen[CORE_RGEN_W-1:0],
                            vec_chain_vd[4:0], vec_chain_p_alloc_ready,
                            (|vec_chain_p_wr_accept), vec_csr_ready, vec_csr_commit,
                            vec_cfg_gen });

  // Port 2 is shared by the shared MUL/DIV unit and the FP unit. They are never
  // offered to the arbiter in the same cycle: FP wins, and the MUL/DIV result is
  // held by its own ready/valid handshake until the next cycle -- the same
  // sharing rule port 3 uses for the memory path and the CSR/system unit.
  assign port2_valid                 = (fp_wb_valid && !fp_wb_uv_blk_c) | pod_donor_md_loc_wb_valid_c | omni_wb_valid_c | ext_borrow_wb_valid_i;
  assign port2_ev                    = (fp_wb_valid && !fp_wb_uv_blk_c) ? fp_wb_ev_eff
                                     : (pod_donor_md_loc_wb_valid_c ? md_wb_ev
                                     : (omni_wb_valid_c            ? omni_wb_ev_c : ext_borrow_wb_ev_i));
  assign fp_wb_ready                 = port2_ready && !fp_wb_uv_blk_c;
  assign pod_donor_md_loc_wb_ready_c = port2_ready && !(fp_wb_valid && !fp_wb_uv_blk_c);
  assign omni_wb_ready_c             = port2_ready && !(fp_wb_valid && !fp_wb_uv_blk_c) && !pod_donor_md_loc_wb_valid_c;
  assign ext_borrow_wb_ready_o       = port2_ready && !(fp_wb_valid && !fp_wb_uv_blk_c) && !pod_donor_md_loc_wb_valid_c && !omni_wb_valid_c;

  // ---------------------------------------------------- the FP flag sideband
  // The flags of a speculative FP completion are recorded against its ROB slot
  // when the writeback path takes the completion, and merged into fcsr only when
  // that slot retires. An allocation clears its slot's record (so a recycled
  // slot cannot inherit stale flags), a completion sets it, and every redirect
  // or trap clears all records -- which is exactly why a squashed FP operation
  // contributes nothing to the architectural flags.
  // Wave 13A-6: valid bits stay cleanly reset; pure payload arrays live in the
  // clock-only block below to eliminate CORE_ROB_N bulk reset write ports.
  logic fp_wb_slot_live_c, fp1_wb_slot_live_c;
  assign fp_wb_slot_live_c  = fp_wb_valid && fp_wb_ready && !fp_wb_is_int_borrow_w && !rob_flush_pulse &&
                              ({1'b0, CoreRobDist(fp_wb_ev.id.rob_index, rob_head_index[0])} < rob_occupied) &&
                              !(br_rec_fire_c && br_rec_younger_mask_c[fp_wb_ev.id.rob_index]) &&
                              (rob_slot_gen_q[fp_wb_ev.id.rob_index] == fp_wb_ev.id.rob_gen);
  assign fp1_wb_slot_live_c = CORE_DUAL_FPMD && fp1_wb_valid && fp1_wb_ready && !fp1_wb_is_int_borrow_w && !rob_flush_pulse &&
                              ({1'b0, CoreRobDist(fp1_wb_ev.id.rob_index, rob_head_index[0])} < rob_occupied) &&
                              !(br_rec_fire_c && br_rec_younger_mask_c[fp1_wb_ev.id.rob_index]) &&
                              (rob_slot_gen_q[fp1_wb_ev.id.rob_index] == fp1_wb_ev.id.rob_gen);

  always_ff @(posedge clk) begin
    if (rst) begin
      fp_flag_v_mem <= {CORE_ROB_N{1'b0}};
      fp_merge_ctr  <= 32'd0;
    end else begin
      for (int lane = 0; lane < CORE_ALLOC_N; lane++) begin
        if (desc_wr_valid[lane]) begin
          fp_flag_v_mem[desc_wr_index[lane]] <= 1'b0;
        end
      end
      if (fp_wb_slot_live_c) begin
        fp_flag_v_mem[fp_wb_ev.id.rob_index] <= 1'b1;
      end
      if (fp1_wb_slot_live_c) begin
        fp_flag_v_mem[fp1_wb_ev.id.rob_index] <= 1'b1;
      end
      if (br_rec_fire_c) begin
        for (int unsigned fp_k = 0; fp_k < CORE_ROB_N; fp_k++) begin
          if (br_rec_younger_mask_c[fp_k]) begin
            fp_flag_v_mem[fp_k] <= 1'b0;
          end
        end
      end
      if (rob_flush_pulse) begin
        fp_flag_v_mem <= {CORE_ROB_N{1'b0}};
      end
      if (|fp_merge_valid) begin
        fp_merge_ctr <= fp_merge_ctr + 32'd1;
      end
    end
  end

  // Clock-only unreset FP/H per-ROB payload arrays + shared `rob_slot_gen_q`
  always_ff @(posedge clk) begin : fp_sideband_pay_ff
    for (int lane = 0; lane < CORE_ALLOC_N; lane++) begin
      if (desc_wr_valid[lane]) begin
        rob_slot_gen_q[desc_wr_index[lane]]  <= rob_alloc_gen[lane];
        fp_state_wr_mem[desc_wr_index[lane]] <= dbuf_ctl[lane].fp_modifies_state;
        // The FS legality predicate. Vector macros are excluded: the vector
        // engine gates its FP macros at launch, at the same architectural
        // boundary, with the same field.
        fp_state_dep_mem[desc_wr_index[lane]] <= !dbuf_ctl[lane].is_vec &&
            (dbuf_ctl[lane].fp_dst_fp || dbuf_ctl[lane].fp_src1_fp ||
             dbuf_ctl[lane].fp_src2_fp || dbuf_ctl[lane].fp_modifies_state);
        fp_dst_mem[desc_wr_index[lane]] <= dbuf_ctl[lane].fp_dst_fp && dbuf_ctl[lane].reg_write;
        h_guest_mem[desc_wr_index[lane]] <= dbuf_ctl[lane].h_guest;
        h_exec_mem[desc_wr_index[lane]] <= dbuf_ctl[lane].h_exec;
        // Wave 22: Zicfilp per-ROB-slot indirect-call & LPAD metadata
        rob_cfi_ind_jalr_mem[desc_wr_index[lane]] <= ENABLE_W22_CSRS &&
            dbuf_ctl[lane].valid && dbuf_ctl[lane].is_jalr &&
            (dbuf_ctl[lane].rs1 != 5'd0) && (dbuf_ctl[lane].rs1 != 5'd1) &&
            (dbuf_ctl[lane].rs1 != 5'd5) && (dbuf_ctl[lane].rs1 != 5'd7);
        rob_cfi_is_lpad_mem[desc_wr_index[lane]] <= ENABLE_W22_CSRS &&
            dbuf_ctl[lane].valid && !dbuf_ctl[lane].is_fused &&
            dbuf_ctl[lane].is_auipc && (dbuf_ctl[lane].rd == 5'd0);
        rob_cfi_lpad_imm_mem[desc_wr_index[lane]] <= dbuf_ctl[lane].imm[31:12];
        rob_is_fetch_fault_mem[desc_wr_index[lane]] <=
            dbuf_ctl[lane].valid && dbuf_ctl[lane].is_fetch_fault;
      end
    end
    if (fp_wb_slot_live_c) begin
      fp_flag_mem[fp_wb_ev.id.rob_index] <= fp_wb_fflags;
    end
    if (fp1_wb_slot_live_c) begin
      fp_flag_mem[fp1_wb_ev.id.rob_index] <= fp1_wb_fflags;
    end
    // The FP-load NaN-box predicate, recorded at the load's memory insert:
    // a word-sized FP load gets the 32-bit box, a half-sized one the 48-bit
    // box (Zfhmin's flh), and anything else no box.
    if (disp_mem_valid && disp_mem_ready && !disp_mem_is_store) begin
      logic skip_box0_v;
      skip_box0_v = CORE_UVRF_EN && (32'(disp_mem_dst_tag) >= 32'(CORE_UVRF_TAG_BASE)) &&
                    (uv_tag_upper_mode_q[CORE_UVRF_TAG_W'(disp_mem_dst_tag - CORE_TAG_W'(CORE_UVRF_TAG_BASE))] != 2'b00);
      fp_load_box_mem[disp_mem_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]] <=
          (!disp_mem_is_fp || skip_box0_v) ? 2'b00
          : (disp_mem_size == mosaic_pkg::SZ_WORD) ? 2'b01
          : (disp_mem_size == mosaic_pkg::SZ_HALF) ? 2'b10 : 2'b00;
    end
    if (CORE_DUAL_MEM && disp_mem2_valid && disp_mem2_ready && !disp_mem2_is_store) begin
      logic skip_box2_v;
      skip_box2_v = CORE_UVRF_EN && (32'(disp_mem2_dst_tag) >= 32'(CORE_UVRF_TAG_BASE)) &&
                    (uv_tag_upper_mode_q[CORE_UVRF_TAG_W'(disp_mem2_dst_tag - CORE_TAG_W'(CORE_UVRF_TAG_BASE))] != 2'b00);
      fp_load_box_mem[disp_mem2_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]] <=
          (!disp_mem2_is_fp || skip_box2_v) ? 2'b00
          : (disp_mem2_size == mosaic_pkg::SZ_WORD) ? 2'b01
          : (disp_mem2_size == mosaic_pkg::SZ_HALF) ? 2'b10 : 2'b00;
    end
    if (CORE_LSU_2L1S && disp_mem3_valid && disp_mem3_ready && !disp_mem3_is_store) begin
      logic skip_box3_v;
      skip_box3_v = CORE_UVRF_EN && (32'(disp_mem3_dst_tag) >= 32'(CORE_UVRF_TAG_BASE)) &&
                    (uv_tag_upper_mode_q[CORE_UVRF_TAG_W'(disp_mem3_dst_tag - CORE_TAG_W'(CORE_UVRF_TAG_BASE))] != 2'b00);
      fp_load_box_mem[disp_mem3_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]] <=
          (!disp_mem3_is_fp || skip_box3_v) ? 2'b00
          : (disp_mem3_size == mosaic_pkg::SZ_WORD) ? 2'b01
          : (disp_mem3_size == mosaic_pkg::SZ_HALF) ? 2'b10 : 2'b00;
    end
  end



  /* verilator lint_on PINCONNECTEMPTY */
  /* verilator lint_on UNUSEDPARAM */
endmodule : mosaic_core_exec_clusters

`default_nettype wire
