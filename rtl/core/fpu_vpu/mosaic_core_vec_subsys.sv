// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_core_vec_subsys -- Integrated RVV 1.0 Vector Execution Subsystem & Lane Broker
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

module mosaic_core_vec_subsys
  import mosaic_core_internal_pkg::*;
#(
    parameter bit                    VEC_ENABLE = 1'b0,
    parameter bit                    VEC_COMPACT_PIPE128 = 1'b0,
    parameter bit                    ICG_EN = 1'b0,
    parameter int unsigned           UVRF_W = 1,
    parameter logic [CORE_HART_W-1:0] CORE_HART_ID = '0,
    parameter bit                    CORE_UVRF_EN = 1'b0
) (
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                              br_rec_fire_c,
    input  logic                              clk,
    input  logic [11:0]                       csr_addr,
    input  logic                              csr_is_fe_pol,
    input  logic [1:0]                        csr_priv,
    input  logic [63:0]                       csr_rdata,
    input  logic                              csr_v,
    input  logic                              csr_v_xl,
    input  logic [63:0]                       csr_vsstatus,
    input  logic                              cvm_overlay_fp_vec_c,
    input  logic                              cvm_smc_replay_pend_w,
    input  mosaic_pkg::decode_ctl_t           dbuf_ctl [0:CORE_ALLOC_N-1],
    input  logic [CORE_IDX_W-1:0]             desc_wr_index [0:CORE_ALLOC_N-1],
    input  logic                              desc_wr_valid [0:CORE_ALLOC_N-1],
    input  logic [CORE_IGEN_W-1:0]            disp_sys_dst_gen,
    input  logic [CORE_TAG_W-1:0]             disp_sys_dst_tag,
    input  logic                              disp_sys_dst_x0,
    input  logic [CORE_UOP_ID_W-1:0]          disp_sys_id,
    input  logic                              disp_sys_is_vec,
    input  logic [CORE_XLEN-1:0]              disp_sys_src1_val,
    input  logic [CORE_XLEN-1:0]              disp_sys_src2_val,
    input  logic                              disp_sys_valid,
    input  mosaic_pkg::vec_payload_t          disp_sys_vec,
    input  logic                              fe_lbuf_pmp_any_en_c,
    input  logic [31:0]                       fe_policy_eff_c,
    input  logic                              fp_ret_wr_any_c,
    input  logic                              head_exc_trap,
    input  logic                              irq_valid,
    input  logic                              lane_quota_req_i,
    input  logic [4:0]                        lane_quota_val_i,
    input  logic                              mem_path_idle,
    input  logic [2:0]                        o_csr_frm,
    input  logic [CORE_XLEN-1:0]              o_csr_mstatus,
    input  logic                              omni_vec_vfix128_c,
    input  logic                              omni_vec_vfix256_c,
    input  logic                              omni_vec_vta_ovr_c,
    input  logic                              omni_vec_vta_val_c,
    input  logic                              omni_vec_vta_zero_c,
    input  logic                              pmm_virt_c,
    input  logic                              recovering,
    input  logic                              redirect_valid,
    input  logic [CORE_RGEN_W-1:0]            rob_head_gen [0:CORE_RET_N-1],
    input  logic [CORE_IDX_W-1:0]             rob_head_index [0:CORE_RET_N-1],
    input  logic                              rob_head_valid [0:CORE_RET_N-1],
    input  logic                              rob_retire_ack [0:CORE_RET_N-1],
    input  logic                              rst,
    input  logic                              sys_csr_writes_q,
    input  logic                              sys_exec,
    input  logic                              sys_head,
    input  logic                              sys_ins_ready_int,
    input  logic [CORE_XLEN-1:0]              sys_src1_q,
    input  logic                              sys_wb_valid,
    input  logic                              uc_vrep_cand_c,
    input  logic                              uc_vrep_done_q,
    input  logic                              uc_vrep_fb_pulse_q,
    input  logic                              uc_vrep_wr_active_c,
    input  logic [CORE_VEC_SLOTS*5-1:0]       uc_vrep_wr_base_c,
    input  logic [CORE_VEC_SLOTS*64-1:0]      uc_vrep_wr_data_c,
    input  logic [CORE_VEC_SLOTS*7-1:0]       uc_vrep_wr_elem_c,
    input  logic [CORE_VEC_SLOTS*4-1:0]       uc_vrep_wr_lmul_c,
    input  logic [CORE_VEC_SLOTS*3-1:0]       uc_vrep_wr_sew_c,
    input  logic [CORE_VEC_SLOTS-1:0]         uc_vrep_wr_valid_c,
    input  logic [63:0][CORE_UVRF_TAG_W-1:0]  uv_cmt_rat_w,
    input  logic                              uv_rd1_ready_w,
    input  logic [UVRF_W-1:0]                 uv_rd1_rsp_data_w,
    input  logic                              uv_rd1_rsp_valid_w,
    input  logic                              uv_rmw_live_c,
    input  logic                              uv_wb1_ready_w,
    input  logic                              uv_wbq_nonempty_c,
    input  logic                              vec_coalesce_dis_i,
    input  logic [63:0]                       vec_fault_va_q,
    input  logic                              vec_fault_va_valid_q,
    input  logic                              vec_lsu_mreq_ready,
    input  logic                              vec_mem_req_ready,
    input  logic                              vec_mem_req_valid,
    input  logic                              vec_mem_rsp_fault_raw,
    input  logic [63:0]                       vec_mem_rsp_rdata,
    input  logic                              vec_mem_rsp_valid,
    input  logic [1:0]                        vec_pmm_i,
    input  logic                              vec_pmm_priv_c,
    input  logic                              vec_wb_valid,
    input  logic                              vec_xl_busy_c,
    input  logic [3:0]                        vec_xl_fault_code_q,
    input  logic [6:0]                        vec_xl_fault_elem_q,
    input  logic [3:0]                        vec_xl_fault_field_q,
    input  logic                              vec_xl_fault_rsp_q,
    input  logic                              xlate_active_c,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic                              csr_is_vec,
    output logic [63:0]                       csr_rdata_final,
    output logic                              fp_state_off_c,
    output logic [4:0]                        lane_quota,
    output logic                              lane_stop_admit,
    output logic [31:0]                       o_geom_cache_line_bytes,
    output logic [31:0]                       o_geom_cache_sets,
    output logic [31:0]                       o_geom_cache_ways,
    output logic [31:0]                       o_geom_prf_banks,
    output logic [31:0]                       o_lane_abort_ctr,
    output logic [31:0]                       o_lane_ack_ctr,
    output logic [31:0]                       o_lane_ack_req_ctr,
    output logic                              o_lane_busy,
    output logic [255:0]                      o_lane_elem_ctr,
    output logic [7:0]                        o_lane_gen,
    output logic                              o_lane_macro_live,
    output logic [31:0]                       o_lane_pub_mid_macro_ctr,
    output logic [31:0]                       o_lane_publish_ctr,
    output logic [4:0]                        o_lane_quota,
    output logic [4:0]                        o_lane_quota_max,
    output logic [4:0]                        o_lane_quota_reset,
    output logic [31:0]                       o_lane_req_mid_macro_ctr,
    output logic [4:0]                        o_lane_req_quota,
    output logic                              o_lane_stop_admit,
    output logic [31:0]                       o_vec_lsu_merge_ctr,
    output logic [CORE_UVRF_TAG_W-1:0]        uv_rd1_tag_c,
    output logic                              uv_rd1_valid_c,
    output logic                              uv_vbuf_dirty_c,
    output logic [UVRF_W-1:0]                 uv_wb1_data_c,
    output logic [CORE_UVRF_TAG_W-1:0]        uv_wb1_tag_c,
    output logic                              uv_wb1_valid_c,
    output logic [63:0]                       vec_alu_acc,
    output logic [7:0]                        vec_alu_cur,
    output logic                              vec_alu_exec_valid,
    output logic                              vec_alu_sat,
    output logic [63:0]                       vec_alu_scalar,
    output logic [31:0]                       vec_alu_src_rd_ctr,
    output logic [7:0]                        vec_alu_trace_elem,
    output logic                              vec_at_head,
    output logic                              vec_block,
    output logic [15:0]                       vec_cfg_gen,
    output logic                              vec_chain_done,
    output logic                              vec_chain_fault,
    output logic [6:0]                        vec_chain_fault_elem,
    output logic [CORE_RGEN_W-1:0]            vec_chain_gen,
    output logic                              vec_chain_p_alloc_ready,
    output logic [CORE_VEC_SLOTS-1:0]         vec_chain_p_wr_accept,
    output logic [15:0]                       vec_chain_pkt_accept_ctr,
    output logic [15:0]                       vec_chain_pkt_refuse_ctr,
    output logic                              vec_chain_valid,
    output logic [4:0]                        vec_chain_vd,
    output logic                              vec_csr_commit,
    output logic                              vec_csr_illegal,
    output logic                              vec_csr_ready,
    output logic                              vec_desc_accepting,
    output logic [15:0]                       vec_desc_alloc_ctr,
    output logic                              vec_desc_cfg_legal,
    output logic [7:0]                        vec_desc_elem_count,
    output logic [7:0]                        vec_desc_elems_done,
    output logic [3:0]                        vec_desc_fault_code_out,
    output logic [6:0]                        vec_desc_fault_elem_out,
    output logic                              vec_desc_fault_valid_out,
    output logic                              vec_desc_illegal,
    output logic signed [3:0]                 vec_desc_lmul_exp,
    output logic [3:0]                        vec_desc_reason,
    output logic [15:0]                       vec_desc_release_ctr,
    output logic [7:0]                        vec_desc_rob_entries_used,
    output logic [CORE_RGEN_W-1:0]            vec_desc_rob_gen,
    output logic [CORE_IDX_W-1:0]             vec_desc_rob_index,
    output logic [2:0]                        vec_desc_sew_log2,
    output logic [CORE_UOP_W-1:0]             vec_desc_uop_index,
    output logic [4:0]                        vec_desc_vd_out,
    output logic [7:0]                        vec_desc_vl,
    output logic [6:0]                        vec_desc_vstart,
    output logic                              vec_desc_vtype_legal,
    output logic [31:0]                       vec_elem_ctr,
    output logic [31:0]                       vec_fault_ctr,
    output logic                              vec_fp_commit,
    output logic [4:0]                        vec_fp_commit_flags,
    output logic [CORE_IDX_W-1:0]             vec_index_q,
    output logic                              vec_launch_unit,
    output logic                              vec_lsu_busy,
    output logic [63:0]                       vec_lsu_mreq_va,
    output logic                              vec_lsu_mreq_valid,
    output logic [31:0]                       vec_lsu_req_ctr,
    output logic [31:0]                       vec_macro_ctr,
    output logic [6:0]                        vec_mem_req_elem,
    output logic [3:0]                        vec_mem_req_field,
    output logic [3:0]                        vec_mem_req_size,
    output logic [63:0]                       vec_mem_req_wdata,
    output logic                              vec_mem_req_we,
    output logic [7:0]                        vec_mem_req_wmask,
    output mosaic_pkg::vec_payload_t          vec_pay_q,
    output logic                              vec_pool_done,
    output logic [VEC_Q_CNT_W-1:0]            vec_q_cnt_r,
    output logic                              vec_q_has_mem_c,
    output logic [31:0]                       vec_retire_ctr,
    output logic                              vec_rst_busy,
    output logic                              vec_rst_complete,
    output logic [7:0]                        vec_rst_elems_committed,
    output logic                              vec_rst_fof_trim,
    output logic                              vec_rst_prefix_agree,
    output logic                              vec_rst_restart_ready,
    output logic [6:0]                        vec_rst_restart_vstart,
    output logic                              vec_rst_retire_ok,
    output logic                              vec_rst_stop,
    output logic [7:0]                        vec_rst_vl_new,
    output logic                              vec_rst_vl_write,
    output logic [1:0]                        vec_state_q,
    output logic [63:0]                       vec_trap_cause_q,
    output logic [31:0]                       vec_trap_ctr,
    output logic                              vec_trap_take,
    output logic [63:0]                       vec_trap_tval_q,
    output logic                              vec_valid_q,
    output logic [63:0]                       vec_vcsr,
    output logic                              vec_vill,
    output logic [VEC_Q_DEPTH-1:0]            vec_viq_live_c,
    output logic [CORE_IDX_W-1:0]             vec_viq_rob_idx_c [0:VEC_Q_DEPTH-1],
    output logic [63:0]                       vec_vl,
    output logic [63:0]                       vec_vlenb,
    output logic [63:0]                       vec_vlmax,
    output logic [31:0]                       vec_vrf_banks,
    output logic [31:0]                       vec_vrf_rd_bad_ctr,
    output logic [31:0]                       vec_vrf_rd_gnt_ctr,
    output logic [31:0]                       vec_vrf_rows,
    output logic [CORE_VEC_SLOTS*5-1:0]       vec_vrf_wr_base,
    output logic [CORE_VEC_SLOTS*64-1:0]      vec_vrf_wr_data,
    output logic [CORE_VEC_SLOTS*7-1:0]       vec_vrf_wr_elem,
    output logic [CORE_VEC_SLOTS-1:0]         vec_vrf_wr_gnt,
    output logic [31:0]                       vec_vrf_wr_gnt_ctr,
    output logic [CORE_VEC_SLOTS*4-1:0]       vec_vrf_wr_lmul,
    output logic [CORE_VEC_SLOTS*3-1:0]       vec_vrf_wr_sew,
    output logic [CORE_VEC_SLOTS-1:0]         vec_vrf_wr_valid,
    output logic                              vec_vs_dirty,
    output logic [63:0]                       vec_vstart,
    output logic [63:0]                       vec_vtype,
    output logic [CORE_VEC_VL_W-1:0]          vec_w_alu_elems,
    output mosaic_uop_pkg::wb_event_t         vec_wb_ev,
    output logic                              vec_wb_want
);
  /* verilator lint_off UNUSEDPARAM */
  /* verilator lint_off PINCONNECTEMPTY */

  // Private internal signals moved from mosaic_core
  /* verilator lint_off UNUSEDSIGNAL */
  logic [31:0]                       lane_abort_ctr;
  logic                              lane_ack;
  logic [31:0]                       lane_ack_ctr;
  logic [31:0]                       lane_ack_req_ctr;
  logic                              lane_busy;
  logic [7:0]                        lane_gen;
  logic                              lane_macro_insert;
  logic                              lane_macro_insert_viq;
  logic                              lane_macro_leave_viq;
  logic                              lane_macro_live;
  logic [4:0]                        lane_plan_quota_q;
  logic [31:0]                       lane_pub_mid_macro_ctr;
  logic [31:0]                       lane_publish_ctr;
  logic [4:0]                        lane_quota_max;
  logic [4:0]                        lane_quota_reset;
  logic [31:0]                       lane_req_mid_macro_ctr;
  logic [4:0]                        lane_req_quota;
  logic                              lane_wb_new;
  logic                              vec_alu_done;
  logic [7:0]                        vec_alu_elems;
  logic                              vec_alu_illegal;
  logic [CORE_VEC_SLOTS-1:0]         vec_chain_accept_valid;
  logic                              vec_chain_p_alloc_valid;
  logic                              vec_chain_p_cancel;
  logic                              vec_chain_p_done;
  logic                              vec_chain_p_fault_valid;
  logic [CORE_RGEN_W-1:0]            vec_chain_p_gen;
  logic [4:0]                        vec_chain_p_vd;
  logic [CORE_VEC_SLOTS*64-1:0]      vec_chain_p_wr_data;
  logic [CORE_VEC_SLOTS*CORE_RGEN_W-1:0] vec_chain_p_wr_gen;
  logic [CORE_VEC_SLOTS-1:0]         vec_chain_p_wr_valid;
  logic [11:0]                       vec_csr_addr;
  logic                              vec_csr_internal;
  logic [11:0]                       vec_csr_internal_addr;
  logic [63:0]                       vec_csr_internal_wdata;
  logic [63:0]                       vec_csr_rdata;
  logic                              vec_csr_valid;
  logic [63:0]                       vec_csr_wdata;
  logic                              vec_csr_write;
  logic                              vec_desc_alloc_ready;
  logic                              vec_desc_alloc_valid;
  logic [4:0]                        vec_desc_class;
  logic [CORE_VEC_SLOTS-1:0]         vec_desc_elem_done_valid;
  logic [3:0]                        vec_desc_fault_code;
  logic                              vec_desc_fault_valid;
  logic                              vec_desc_mask_en;
  logic                              vec_desc_release;
  logic                              vec_desc_src1_scalar;
  logic                              vec_desc_valid;
  logic [4:0]                        vec_desc_vd;
  logic [4:0]                        vec_desc_vs1;
  logic [4:0]                        vec_desc_vs2;
  logic                              vec_desc_vs2_wide;
  logic                              vec_done_q;
  logic [CORE_IGEN_W-1:0]            vec_dst_gen_q;
  logic [CORE_TAG_W-1:0]             vec_dst_tag_q;
  logic                              vec_dst_x0_q;
  logic [15:0]                       vec_fp_commit_ctr;
  logic                              vec_fp_commit_valid;
  logic                              vec_fp_done;
  logic                              vec_fp_exec_valid;
  logic [4:0]                        vec_fp_fflags_arch;
  logic [4:0]                        vec_fp_fflags_pending;
  logic [31:0]                       vec_fp_fpu_issues;
  logic [7:0]                        vec_fp_fpu_latency;
  logic                              vec_fp_illegal;
  logic [7:0]                        vec_fp_last_latency;
  logic                              vec_fp_macro_pending;
  logic [CORE_RGEN_W-1:0]            vec_gen_q;
  logic                              vec_is_mem;
  logic                              vec_launch;
  logic                              vec_launch_vset;
  logic [63:0]                       vec_lsu_base;
  logic [4:0]                        vec_lsu_data;
  logic                              vec_lsu_done;
  logic [2:0]                        vec_lsu_eew;
  logic                              vec_lsu_exec_valid;
  logic [2:0]                        vec_lsu_idx_sew;
  logic                              vec_lsu_illegal;
  logic [4:0]                        vec_lsu_index;
  logic                              vec_lsu_mask_en;
  logic [31:0]                       vec_lsu_merge_ctr;
  logic [3:0]                        vec_lsu_mode;
  logic [3:0]                        vec_lsu_nf;
  logic                              vec_lsu_ordered;
  logic                              vec_lsu_owns_vrf;
  logic                              vec_lsu_stopped;
  logic [63:0]                       vec_lsu_stride;
  logic                              vec_lsu_trap;
  logic [3:0]                        vec_lsu_trap_code;
  logic [4:0]                        vec_lsu_vd;
  logic                              vec_lsu_we;
  logic                              vec_macro_leave;
  logic [3:0]                        vec_mem_rsp_code;
  logic                              vec_mem_rsp_fault;
  logic [3:0]                        vec_mem_rsp_field_q;
  logic [4:0]                        vec_pay_q_vs1;
  logic                              vec_pay_q_vtype_dep;
  logic [CORE_VEC_SLOTS*64-1:0]      vec_pool_comp_data;
  logic [CORE_VEC_SLOTS*CORE_RGEN_W-1:0] vec_pool_comp_gen;
  logic [CORE_VEC_SLOTS-1:0]         vec_pool_comp_ready;
  logic [CORE_VEC_SLOTS*CORE_IDX_W-1:0] vec_pool_comp_rob;
  logic [CORE_VEC_SLOTS*CORE_UOP_W-1:0] vec_pool_comp_uop;
  logic [CORE_VEC_SLOTS-1:0]         vec_pool_comp_valid;
  logic [CORE_VEC_SLOTS-1:0]         vec_pool_identity_ok;
  logic                              vec_pool_illegal;
  logic [CORE_VEC_SLOTS*5-1:0]       vec_pool_rd_base;
  logic [CORE_VEC_SLOTS-1:0]         vec_pool_rd_gnt;
  logic [CORE_VEC_SLOTS*4-1:0]       vec_pool_rd_lmul;
  logic [CORE_VEC_SLOTS*64-1:0]      vec_pool_rd_rsp_data;
  logic [CORE_VEC_SLOTS*16-1:0]      vec_pool_rd_rsp_tag;
  logic [CORE_VEC_SLOTS-1:0]         vec_pool_rd_rsp_valid;
  logic [CORE_VEC_SLOTS*3-1:0]       vec_pool_rd_sew;
  logic [CORE_VEC_SLOTS*16-1:0]      vec_pool_rd_tag;
  logic [CORE_VEC_SLOTS-1:0]         vec_pool_rd_valid;
  logic [CORE_VEC_SLOTS*5-1:0]       vec_pool_wr_base;
  logic [CORE_VEC_SLOTS*64-1:0]      vec_pool_wr_data;
  logic [CORE_VEC_SLOTS-1:0]         vec_pool_wr_gnt;
  logic [CORE_VEC_SLOTS*4-1:0]       vec_pool_wr_lmul;
  logic [CORE_VEC_SLOTS*3-1:0]       vec_pool_wr_sew;
  logic [CORE_VEC_SLOTS-1:0]         vec_pool_wr_valid;
  logic                              vec_q_deq_c;
  logic                              vec_q_enq_c;
  logic                              vec_rst_elem_done_valid;
  logic                              vec_rst_exec_fof;
  logic [3:0]                        vec_rst_exec_mode;
  logic [3:0]                        vec_rst_exec_nf;
  logic                              vec_rst_exec_valid;
  logic                              vec_rst_exec_we;
  logic [3:0]                        vec_rst_fault_code;
  logic                              vec_rst_fault_valid;
  logic                              vec_rst_illegal;
  logic                              vec_rst_resolved;
  logic                              vec_rst_trap;
  logic [3:0]                        vec_rst_trap_code;
  logic [CORE_XLEN-1:0]              vec_src1_q;
  logic [CORE_XLEN-1:0]              vec_src2_q;
  logic                              vec_unit_done;
  logic                              vec_unit_illegal;
  logic [CORE_UOP_W-1:0]             vec_uop_q;
  logic [CORE_VEC_SLOTS*5-1:0]       vec_vrf_rd_base;
  logic [CORE_VEC_SLOTS-1:0]         vec_vrf_rd_gnt;
  logic [CORE_VEC_SLOTS*4-1:0]       vec_vrf_rd_lmul;
  logic [CORE_VEC_SLOTS*64-1:0]      vec_vrf_rd_rsp_data;
  logic [CORE_VEC_SLOTS*16-1:0]      vec_vrf_rd_rsp_tag;
  logic [CORE_VEC_SLOTS-1:0]         vec_vrf_rd_rsp_valid;
  logic [CORE_VEC_SLOTS*3-1:0]       vec_vrf_rd_sew;
  logic [CORE_VEC_SLOTS*16-1:0]      vec_vrf_rd_tag;
  logic [CORE_VEC_SLOTS-1:0]         vec_vrf_rd_valid;
  logic [CORE_VEC_SLOTS*64-1:0]      vec_vrf_wr_data_raw;
  logic [1:0]                        vec_vset_kind;
  logic [4:0]                        vec_vset_rd;
  logic [63:0]                       vec_vset_rd_val;
  logic [4:0]                        vec_vset_uimm;
  logic                              vec_vset_valid;
  logic                              vec_vset_vs_off;
  logic                              vec_vstart_clear;
  logic [$clog2(CORE_VEC_VLEN)-1:0]  vec_vstart_q;
  logic [10:0]                       vec_vtypei;
  logic                              vec_wb_pending_q;
  /* verilator lint_on UNUSEDSIGNAL */

  // ==========================================================================
  // 7b. The integrated vector engine (I-059)
  // ==========================================================================
  // One vector *macro* is resolved here, at the ROB head, exactly as a system
  // macro is in section 10b -- and for the same reasons. A vector instruction's
  // configuration (vtype/vl/vstart) must be the one every older instruction
  // left, and its element progress and memory side effects must not be visible
  // until it retires. Resolving it at the head gives both: the head is the oldest
  // unretired instruction, so "at the head" *is* "after everything older".
  //
  // Dispatch holds allocation while the macro is live (`vec_block` below), so
  // the machine behind it is empty when it executes. That is what makes the
  // engine's ownership of the data port and of the VRF safe, and it is the price
  // this integration pays for not renaming vector registers: the VRF holds the
  // 32 architectural vector registers, and vector instructions are serialized.
  //
  // The engine is a sequencer over the seven I-051..I-058 units:
  //
  //   vec_cfg      the vset{i}vl{i} commit point, the seven vector CSRs, and the
  //                vtype the descriptor and the execution units read
  //   vec_desc     the legality authority (queried with the live configuration
  //                when the macro reaches the head) and the element bitmap
  //   mosaic_vrf   the 32-register vector file, one read slot and one write port
  //   vec_alu      the integer/mask/permute lane for vadd/vsub/vand/vor/vxor
  //   vec_fp       the floating-point lane for the OPFVV/OPFVF families (I-055)
  //   vec_lsu      the memory packetizer for unit-stride loads and stores
  //   vec_restart  the partial-trap/vstart/FOF controller for a memory macro
  //   vec_chain    the element-packet identity discipline (generation + vl
  //                bounds), so a packet from a cancelled macro cannot advance
  //                the descriptor
  //
  // Still deliberately not wired: vector AMO and the segmented/strided/
  // indexed/whole memory modes (no decode arm), and the integer moves
  // vmv.x.s/vmv.s.x (no decode arm; the FP scalar moves vfmv.f.s/vfmv.s.f are
  // wired and use the VOP_VSPECIAL descriptor class). Each is refused as an
  // undecoded instruction; the report names each.

  // --------------------------------------------------- the CSR address decode
  // The seven vector CSRs are owned by mosaic_vec_cfg, not by mosaic_csr: their
  // state is written by vset{i}vl{i} as well as by software, and the two writers
  // must see one copy. An address in this set is routed to the unit's CSR port;
  // every other address is the scalar CSR file's. When VEC_ENABLE == 0, every
  // access to these addresses traps as illegal via vec_csr_illegal = 1'b1.
  always_comb begin
    csr_is_vec = 1'b0;
    case (csr_addr)
      12'h008, 12'h009, 12'h00A, 12'h00F,
      12'hC20, 12'hC21, 12'hC22: csr_is_vec = 1'b1;
      default: csr_is_vec = 1'b0;
    endcase
  end

  // ------------------------------------------------------ FP/vector state gates
  // The frozen H norm (docs.riscv.org hypervisor spec 14.1.2.11): with V=1 BOTH
  // the HS-level sstatus field (mstatus.FS/VS) and the guest's vsstatus field
  // must be non-Off, so the gate tests each field for the Off *encoding* (0)
  // rather than ANDing the fields bit-wise -- Initial (01) and Clean (10) are
  // both legal. The Off exception is an illegal instruction (cause 2), never a
  // virtual instruction (22). A profile without H has csr_v tied low and the
  // vsstatus view at zero, so the second arm is dead there.
  // FP state: every scalar FP instruction (arithmetic, move, load, store) and
  // every vector FP macro needs FS != Off. The vector engine checks its own
  // macros at launch (below, at the ROB head); the scalar path checks at the
  // instruction's retirement boundary, where every older mstatus write has
  // retired and the field is architectural.
`ifdef MOSAIC_CORE_MUTANT_FP_FS_OFF_IGNORED
  // NEGATIVE CONTROL: FP state Off stops being illegal, so a scalar FP
  // instruction executes and retires from a state the ISA says must trap.
  // CASE=fp.precise_flags_and_boxing's fs-off phase requires exactly one trap
  // at the FS=Off instruction; with this define the instruction commits and
  // that check names the defect.
  assign fp_state_off_c = 1'b0;
`else
  assign fp_state_off_c = (o_csr_mstatus[14:13] == 2'b00) ||
                          (csr_v && (csr_vsstatus[14:13] == 2'b00));
`endif

  // --------------------------------------------------------- geometry evidence
  assign o_geom_prf_banks         = 32'(CORE_BANKS);
  assign o_geom_cache_line_bytes  = 32'(CORE_CACHE_LINE_BYTES);
  assign o_geom_cache_sets        = 32'(CORE_CACHE_SETS);
  assign o_geom_cache_ways        = 32'(CORE_CACHE_WAYS);

  // ==========================================================================
  // Wave 13A-1 (Defect #1): Compile-time RVV vector engine generate gate.
  // When VEC_ENABLE == 1 (all shipping p0..p3 profiles), instantiates the full
  // vector subsystem unchanged. When VEC_ENABLE == 0 (scalar MCU tiers),
  // prunes u_vec_cfg/desc/vrf/pool/lsu/restart/chain and u_lane_broker cleanly
  // while refusing vector opcodes at decode and vector CSR accesses as illegal.
  // ==========================================================================
  generate
    if (VEC_ENABLE) begin : g_vec_engine

  // Full-width parameterized vector internal buses (VLEN in {128, 256, 512})
  logic [CORE_VEC_VL_W-1:0]                   vec_w_desc_elem_count;
  logic [CORE_VEC_SLOTS*CORE_VEC_IDX_W-1:0]   vec_w_desc_elem_done_index;
  logic [CORE_VEC_IDX_W-1:0]                  vec_w_desc_fault_elem;
  logic [CORE_VEC_VL_W-1:0]                   vec_w_desc_vl;
  logic [CORE_VEC_IDX_W-1:0]                  vec_w_desc_vstart;
  logic [CORE_VEC_VLEN-1:0]                   vec_w_desc_bitmap;
  logic [CORE_VEC_VL_W-1:0]                   vec_w_desc_prefix;
  logic [CORE_VEC_VL_W-1:0]                   vec_w_desc_elems_done;
  logic [CORE_VEC_IDX_W-1:0]                  vec_w_desc_fault_elem_out;
  logic [CORE_VEC_VL_W-1:0]                   vec_w_alu_cur;
  logic [CORE_VEC_IDX_W-1:0]                  vec_w_lsu_trap_elem;
  logic [CORE_VEC_IDX_W-1:0]                  vec_w_lsu_stop_elem;
  logic [CORE_VEC_VL_W-1:0]                   vec_w_lsu_elems;
  logic [CORE_VEC_IDX_W-1:0]                  vec_w_rst_vstart;
  logic [CORE_VEC_VL_W-1:0]                   vec_w_rst_vl_new;
  logic [CORE_VEC_IDX_W-1:0]                  vec_w_rst_restart_vstart;
  logic [CORE_VEC_VL_W-1:0]                   vec_w_rst_elems_committed;
  logic [CORE_VEC_IDX_W-1:0]                  vec_w_rst_elem_done_index;
  logic [CORE_VEC_IDX_W-1:0]                  vec_w_rst_fault_elem;
  logic [CORE_VEC_VL_W-1:0]                   vec_w_chain_p_vl;
  logic [CORE_VEC_SLOTS*CORE_VEC_IDX_W-1:0]   vec_w_chain_p_wr_index;
  logic [CORE_VEC_IDX_W-1:0]                  vec_w_chain_p_fault_elem;
  logic [CORE_VEC_SLOTS*CORE_VEC_IDX_W-1:0]   vec_w_chain_accept_index;
  logic [CORE_VEC_IDX_W-1:0]                  vec_w_chain_fault_elem;
  logic [CORE_VEC_SLOTS*CORE_VEC_IDX_W-1:0]   vec_w_vrf_rd_elem;
  logic [CORE_VEC_SLOTS*CORE_VEC_IDX_W-1:0]   vec_w_vrf_wr_elem;
  logic [CORE_VEC_SLOTS*CORE_VEC_IDX_W-1:0]   vec_w_pool_comp_index;
  logic [CORE_VEC_SLOTS*CORE_VEC_IDX_W-1:0]   vec_w_pool_rd_elem;
  logic [CORE_VEC_SLOTS*CORE_VEC_IDX_W-1:0]   vec_w_pool_wr_elem;
  logic [CORE_VEC_IDX_W-1:0]                  vec_w_mem_req_elem;
  logic [CORE_VEC_IDX_W-1:0]                  vec_w_mem_rsp_elem_q;
  logic [CORE_VEC_IDX_W-1:0]                  vec_w_xl_req_elem_q;
  logic [CORE_VEC_IDX_W-1:0]                  vec_w_xl_fault_elem_c;

  if (CORE_VEC_IDX_W > 7) begin : g_vec_xl_elem_wide
    assign vec_w_xl_fault_elem_c = {vec_w_xl_req_elem_q[CORE_VEC_IDX_W-1:7], vec_xl_fault_elem_q};
  end else begin : g_vec_xl_elem_128
    /* verilator lint_off UNUSEDSIGNAL */
    logic vec_w_xl_req_unused_c;
    assign vec_w_xl_req_unused_c = |vec_w_xl_req_elem_q;
    /* verilator lint_on UNUSEDSIGNAL */
    assign vec_w_xl_fault_elem_c = vec_xl_fault_elem_q[CORE_VEC_IDX_W-1:0];
  end

  // Mirror LSBs to fixed-width debug/legacy observation wires
  /* verilator lint_off UNUSEDSIGNAL */
  logic vec_w_dbg_hi_unused_c;
  assign vec_w_dbg_hi_unused_c =
      (^vec_w_desc_elem_count) ^ (^vec_w_desc_vl) ^ (^vec_w_desc_vstart) ^
      (^vec_w_desc_elems_done) ^ (^vec_w_desc_fault_elem_out) ^ (^vec_w_alu_cur) ^
      (^vec_w_rst_restart_vstart) ^ (^vec_w_rst_elems_committed) ^
      (^vec_w_chain_fault_elem) ^ (^vec_w_xl_req_elem_q);
  /* verilator lint_on UNUSEDSIGNAL */
  assign vec_desc_elem_count     = vec_w_desc_elem_count[7:0];
  assign vec_desc_vl             = vec_w_desc_vl[7:0];
  assign vec_desc_vstart         = vec_w_desc_vstart[6:0];
  assign vec_desc_elems_done     = vec_w_desc_elems_done[7:0];
  assign vec_desc_fault_elem_out = vec_w_desc_fault_elem_out[6:0];
  assign vec_alu_elems           = vec_w_alu_elems[7:0];
  assign vec_alu_cur             = vec_w_alu_cur[7:0];
  assign vec_rst_vl_new          = vec_w_rst_vl_new[7:0];
  assign vec_rst_restart_vstart  = vec_w_rst_restart_vstart[6:0];
  assign vec_rst_elems_committed = vec_w_rst_elems_committed[7:0];
  assign vec_chain_fault_elem    = vec_w_chain_fault_elem[6:0];
  assign vec_mem_req_elem        = vec_w_mem_req_elem[6:0];
  for (genvar vs = 0; vs < CORE_VEC_SLOTS; vs++) begin : g_vec_vrf_wr_elem_compat
    assign vec_vrf_wr_elem[vs*7 +: 7] = vec_w_vrf_wr_elem[vs*CORE_VEC_IDX_W +: 7];
  end

  // ---------------------------------------------------------- the stage
  assign vec_at_head = vec_valid_q && rob_head_valid[0] &&
                       (rob_head_index[0] == vec_index_q) &&
                       (rob_head_gen[0] == vec_gen_q);
  // Under CORE_VEC_VIQ, vector macros queue up in the 8-entry decoupled VIQ so
  // younger scalar work allocates and retires ahead while preserving head-of-ROB
  // vector execution and scalar-vs-vector memory ordering.
  assign vec_block   = (CORE_UVRF_EN && cvm_overlay_fp_vec_c)
                       ? vec_valid_q
                       : (CORE_VEC_VIQ
                          ? ((vec_q_cnt_r == VEC_Q_CNT_W'(VEC_Q_DEPTH)) || lane_stop_admit)
                          : vec_valid_q);

  logic vec_fp_fs_off;
`ifdef MOSAIC_CORE_MUTANT_VEC_IGNORE_VS_OFF
  // NEGATIVE CONTROL: `mstatus.VS` == Off stops forbidding vector state, so a
  // vector instruction executes from a configuration the ISA says must trap
  // illegal. CASE=vec.integrated's vs-off phase requires the first `vsetvli` to
  // trap with mcause=2 and the engine to count one trap; with this define it
  // commits instead and both checks fail.
  assign vec_vset_vs_off = 1'b0;
`else
  assign vec_vset_vs_off = (o_csr_mstatus[10:9] == 2'b00) ||
                           (csr_v && (csr_vsstatus[10:9] == 2'b00));
`endif
`ifdef MOSAIC_CORE_MUTANT_VEC_FP_FS_OFF_IGNORED
  // NEGATIVE CONTROL: the vector engine's FP half stops consulting FS, so a
  // vector FP macro launches from FP-state-Off. CASE=rvv.fp_core's fp-fs-off
  // phase requires exactly one trap; with this define the macro commits and
  // that check names the defect.
  assign vec_fp_fs_off = 1'b0;
`else
  assign vec_fp_fs_off  = fp_state_off_c;
`endif

  // Fault-only-first (vle<eew>ff.v) vl trim commit strobe: updates vl to
  // vec_rst_vl_new while preserving vtype and clearing vstart to 0.
  logic vec_fof_vl_upd_c;
  assign vec_fof_vl_upd_c = vec_wb_valid && vec_is_mem &&
                            vec_pay_q.lsu_fof && vec_rst_vl_write;

  mosaic_vec_cfg #(
      .VLEN (CORE_VEC_VLEN)
  ) u_vec_cfg (
      .clk_i            (clk),
      .rst_i            (rst),
      .vset_valid_i     (vec_vset_valid || vec_fof_vl_upd_c),
      .vset_kind_i      (vec_fof_vl_upd_c ? 2'd2 : vec_vset_kind),
      .vset_rd_i        (vec_fof_vl_upd_c ? 5'd0 : vec_vset_rd),
      .vset_rs1_i       (vec_fof_vl_upd_c ? 5'd1 : vec_pay_q_vs1),
      .vset_rs1_val_i   (vec_fof_vl_upd_c ? {{(64-CORE_VEC_VL_W){1'b0}}, vec_w_rst_vl_new} : vec_src1_q),
      .vset_rs2_val_i   (vec_fof_vl_upd_c ? vec_vtype : vec_src2_q),
      .vset_uimm_i      (vec_vset_uimm),
      .vset_vtypei_i    (vec_vtypei),
      .vset_vs_off_i    (vec_fof_vl_upd_c ? 1'b0 : vec_vset_vs_off),
      .vset_illegal_o   (),
      .vset_commit_o    (),
      .vset_rd_we_o     (),
      .vset_rd_val_o    (vec_vset_rd_val),
      .o_vtype_o        (vec_vtype),
      .o_vl_o           (vec_vl),
      .o_vstart_o       (vec_vstart),
      .o_vxrm_o         (),
      .o_vxsat_o        (),
      .o_vcsr_o         (vec_vcsr),
      .o_vlenb_o        (vec_vlenb),
      .o_vlmax_o        (vec_vlmax),
      .o_vill_o         (vec_vill),
      .o_cfg_gen_o      (vec_cfg_gen),
      .snap_capture_i   (1'b0),
      .snap_valid_o     (),
      .snap_vtype_o     (),
      .snap_vl_o        (),
      .snap_vstart_o    (),
      .snap_gen_o       (),
      .replay_valid_i   (1'b0),
      .replay_gen_i     (16'd0),
      .replay_ok_o      (),
      .replay_vtype_o   (),
      .replay_vl_o      (),
      .replay_vstart_o  (),
      .exec_valid_i     (vec_desc_alloc_valid),
      .exec_vtype_dep_i (vec_pay_q_vtype_dep),
      .exec_illegal_o   (),
      .csr_valid_i      (vec_csr_valid),
      .csr_addr_i       (vec_csr_addr),
      .csr_write_i      (vec_csr_write),
      .csr_wdata_i      (vec_csr_wdata),
      .csr_priv_i       (csr_priv),
      .csr_vs_off_i     (vec_vset_vs_off),
      .csr_ready_o      (vec_csr_ready),
      .csr_illegal_o    (vec_csr_illegal),
      .csr_rdata_o      (vec_csr_rdata),
      .csr_commit_o     (vec_csr_commit)
  );

  // The descriptor's query is combinational and stateful only in its allocate
  // port: it is queried with the *live* configuration when the macro reaches the
  // head, and allocated in the cycle the engine launches it.
  assign vec_desc_class   = vec_pay_q.op_class;
  // A store has no destination group, and a load has no source groups; naming
  // the unused groups x0 keeps the overlap rules from firing on fields the
  // instruction does not use.
  assign vec_desc_vd      = (vec_pay_q.kind == 3'd3) ? 5'd0 : vec_pay_q.vd;
  assign vec_desc_vs1     = ((vec_pay_q.kind == 3'd1) || (vec_pay_q.kind == 3'd4))
                            ? vec_pay_q.vs1 : 5'd0;
  assign vec_desc_vs2     = ((vec_pay_q.kind == 3'd1) && (vec_pay_q.family == 5'd17) && (vec_pay_q.form == 2'd1))
                            ? 5'd0
                            : (((vec_pay_q.kind == 3'd1) || (vec_pay_q.kind == 3'd4))
                               ? vec_pay_q.vs2
                               : (vec_pay_q.kind == 3'd3) ? vec_pay_q.vd : 5'd0);
  // vs1 names no vector register for: every scalar form (.vx/.vf -- the field
  // holds the integer/FP scalar's register number, which has no group) and the
  // OPFVV FP encodings whose rs1 field carries an operation *selector* or is
  // the scalar of a move -- the conversion group and the unary/merge/move
  // encodings all map to families 4/5/6/10/13. A scalar operand must not take
  // part in the descriptor's register-group overlap rules: vfwadd.vf v28, v16,
  // f30 at LMUL=2 is legal, and treating f30 as the vector register v30 would
  // refuse it.
  assign vec_desc_src1_scalar =
      ((vec_pay_q.kind == 3'd1) && (vec_pay_q.form != 2'd0)) ||
      ((vec_pay_q.kind == 3'd1) && (vec_pay_q.family == 5'd19)) ||
      ((vec_pay_q.kind == 3'd1) && (vec_pay_q.family == 5'd17) &&
       ((vec_pay_q.op == 4'd3)  || (vec_pay_q.op == 4'd4)  || (vec_pay_q.op == 4'd5) ||
        (vec_pay_q.op == 4'd8)  || (vec_pay_q.op == 4'd9)  || (vec_pay_q.op == 4'd10) ||
        (vec_pay_q.op == 4'd11) || (vec_pay_q.op == 4'd12) || (vec_pay_q.op == 4'd13) ||
        (vec_pay_q.op == 4'd15))) ||
      ((vec_pay_q.kind == 3'd4) &&
       ((vec_pay_q.form == 2'd1) ||
        (vec_pay_q.family == VECFP_CVT)   || (vec_pay_q.family == VECFP_WIDE) ||
        (vec_pay_q.family == VECFP_NARROW) || (vec_pay_q.family == VECFP_SQRT) ||
        (vec_pay_q.family == VECFP_MISC)));
  // Widening .w arithmetic reads vs2 at destination EEW/EMUL; vd == vs2 is
  // legal in-place overlap for both integer and FP forms.
  assign vec_desc_vs2_wide =
      ((vec_pay_q.kind == 3'd1) && (vec_pay_q.family == 5'd1) &&
       (vec_pay_q.op >= 4'd5) && (vec_pay_q.op <= 4'd8)) ||
      ((vec_pay_q.kind == 3'd4) && (vec_pay_q.family == VECFP_WIDEARITH) &&
       (vec_pay_q.op >= 4'd3));
  assign vec_desc_mask_en = vec_pay_q.mask_en;

  logic [2:0]                 omni_vfix_sew_c;
  logic [2:0]                 omni_vfix_lmul_c;
  logic [63:0]                vec_vtype_exec_c;
  logic [CORE_VEC_VL_W-1:0]   vec_vl_exec_c;

  assign omni_vfix_sew_c  = (vec_is_mem && (vec_pay_q.eew_sew >= 3'd3))
                          ? (vec_pay_q.eew_sew - 3'd3) : 3'b010;
  assign omni_vfix_lmul_c = (CORE_VEC_VLEN == 128) ? 3'b001 : 3'b000;
  assign vec_vtype_exec_c = (omni_vec_vfix128_c || omni_vec_vfix256_c)
                          ? {56'd0, 1'b0, 1'b1, omni_vfix_sew_c, omni_vfix_lmul_c}
                          : (omni_vec_vta_ovr_c
                             ? {vec_vtype[63:7], omni_vec_vta_val_c, vec_vtype[5:0]}
                             : vec_vtype);
  assign vec_vl_exec_c    = omni_vec_vfix128_c
                          ? CORE_VEC_VL_W'(16 >> omni_vfix_sew_c)
                          : (omni_vec_vfix256_c
                             ? CORE_VEC_VL_W'(32 >> omni_vfix_sew_c)
                             : vec_vl[CORE_VEC_VL_W-1:0]);

  mosaic_vec_desc #(
      .VLEN        (CORE_VEC_VLEN),
      .PACKETS     (CORE_VEC_SLOTS),
      .ELEN        (64),
      .ROB_INDEX_W (CORE_IDX_W),
      .ROB_GEN_W   (CORE_RGEN_W),
      .UOP_INDEX_W (CORE_UOP_W)
  ) u_vec_desc (
      .clk_i                 (clk),
      .rst_i                 (rst),
      .vtype_i               (vec_vtype_exec_c),
      .op_class_i            (vec_desc_class),
      .vd_i                  (vec_desc_vd),
      .vs1_i                 (vec_desc_vs1),
      .vs2_i                 (vec_desc_vs2),
      .vs3_i                 (5'd0),
      .mask_en_i             (vec_desc_mask_en),
      .src1_scalar_i         (vec_desc_src1_scalar),
      .src2_wide_i           (vec_desc_vs2_wide),
      .memory_eew_i          (vec_is_mem ? ((vec_pay_q.lsu_mode == 4'd7) ? 3'd0 : vec_pay_q.eew_sew) : 3'd0),
      .lane_count_i          (lane_quota[3:0]),
      .o_vtype_legal_o       (vec_desc_vtype_legal),
      .o_cfg_legal_o         (vec_desc_cfg_legal),
      .o_illegal_o           (vec_desc_illegal),
      .o_reason_o            (vec_desc_reason),
      .o_sew_log2_o          (vec_desc_sew_log2),
      .o_lmul_exp_o          (vec_desc_lmul_exp),
      .o_emul_src_exp_o      (),
      .o_emul_dst_exp_o      (),
      .o_elem_count_o        (vec_w_desc_elem_count),
      .o_vlen_o              (),
      .o_vlenb_o             (),
      .o_lane_count_o        (),
      .o_class_count_o       (),
      .alloc_valid_i         (vec_desc_alloc_valid),
      .alloc_ready_o         (vec_desc_alloc_ready),
      .alloc_vtype_i         (vec_vtype_exec_c),
      .alloc_vl_i            (vec_vl_exec_c),
      .alloc_vstart_i        (vec_vstart[CORE_VEC_IDX_W-1:0]),
      .alloc_vd_i            (vec_pay_q.vd),
      .alloc_mask_ver_i      (4'd0),
      .alloc_rob_index_i     (vec_index_q),
      .alloc_rob_gen_i       (vec_gen_q),
      .alloc_uop_index_i     (vec_uop_q),
      .elem_done_valid_i     (vec_desc_elem_done_valid),
      .elem_done_index_i     (vec_w_desc_elem_done_index),
      .fault_valid_i         (vec_desc_fault_valid),
      .fault_elem_i          (vec_w_desc_fault_elem),
      .fault_code_i          (vec_desc_fault_code),
      .fault_clear_i         (1'b0),
      .release_i             (vec_desc_release),
      .o_valid_o             (vec_desc_valid),
      .o_macro_rob_index_o   (vec_desc_rob_index),
      .o_macro_rob_gen_o     (vec_desc_rob_gen),
      .o_macro_uop_index_o   (vec_desc_uop_index),
      .o_vtype_o             (),
      .o_vl_o                (vec_w_desc_vl),
      .o_vstart_o            (vec_w_desc_vstart),
      .o_vd_o                (vec_desc_vd_out),
      .o_mask_ver_o          (),
      .o_elem_bitmap_o       (vec_w_desc_bitmap),
      .o_prefix_o            (vec_w_desc_prefix),
      .o_elems_done_ctr_o    (vec_w_desc_elems_done),
      .o_fault_valid_o       (vec_desc_fault_valid_out),
      .o_fault_elem_o        (vec_w_desc_fault_elem_out),
      .o_fault_code_o        (vec_desc_fault_code_out),
      .o_accepting_elems_o   (vec_desc_accepting),
      .o_rob_entries_used_o  (vec_desc_rob_entries_used),
      .o_alloc_ctr_o         (vec_desc_alloc_ctr),
      .o_release_ctr_o       (vec_desc_release_ctr)
  );

  // One macro owns the shared VRF. The ordered memory walker occupies slot0;
  // the execution pool drives every configured physical slot.
  logic                       vec_lsu_rd_valid;
  logic [4:0]                 vec_lsu_rd_base;
  logic [CORE_VEC_IDX_W-1:0]  vec_w_lsu_rd_elem;
  logic [2:0]                 vec_lsu_rd_sew;
  logic [3:0]                 vec_lsu_rd_lmul;
  logic [15:0]                vec_lsu_rd_tag;
  logic                       vec_lsu_rd_gnt;
  logic                       vec_lsu_rd_rsp_valid;
  logic [15:0]                vec_lsu_rd_rsp_tag;
  logic [63:0]                vec_lsu_rd_rsp_data;
  logic                       vec_lsu_wr_valid;
  logic [4:0]                 vec_lsu_wr_base;
  logic [CORE_VEC_IDX_W-1:0]  vec_w_lsu_wr_elem;
  logic [2:0]                 vec_lsu_wr_sew;
  logic [3:0]                 vec_lsu_wr_lmul;
  logic [63:0]                vec_lsu_wr_data;
  logic                       vec_lsu_wr_gnt;

  always_comb begin
    vec_vrf_rd_valid  = vec_pool_rd_valid;
    vec_vrf_rd_base   = vec_pool_rd_base;
    vec_w_vrf_rd_elem = vec_w_pool_rd_elem;
    vec_vrf_rd_sew    = vec_pool_rd_sew;
    vec_vrf_rd_lmul   = vec_pool_rd_lmul;
    vec_vrf_rd_tag    = vec_pool_rd_tag;
    vec_vrf_wr_valid  = vec_pool_wr_valid;
    vec_vrf_wr_base   = vec_pool_wr_base;
    vec_w_vrf_wr_elem = vec_w_pool_wr_elem;
    vec_vrf_wr_sew    = vec_pool_wr_sew;
    vec_vrf_wr_lmul   = vec_pool_wr_lmul;
    vec_vrf_wr_data_raw = vec_pool_wr_data;
    if (vec_lsu_owns_vrf) begin
      vec_vrf_rd_valid  = {{(CORE_VEC_SLOTS-1){1'b0}}, vec_lsu_rd_valid};
      vec_vrf_rd_base   = {{((CORE_VEC_SLOTS-1)*5){1'b0}}, vec_lsu_rd_base};
      vec_w_vrf_rd_elem = {{((CORE_VEC_SLOTS-1)*CORE_VEC_IDX_W){1'b0}}, vec_w_lsu_rd_elem};
      vec_vrf_rd_sew    = {{((CORE_VEC_SLOTS-1)*3){1'b0}}, vec_lsu_rd_sew};
      vec_vrf_rd_lmul   = {{((CORE_VEC_SLOTS-1)*4){1'b0}}, vec_lsu_rd_lmul};
      vec_vrf_rd_tag    = {{((CORE_VEC_SLOTS-1)*16){1'b0}}, vec_lsu_rd_tag};
      vec_vrf_wr_valid  = {{(CORE_VEC_SLOTS-1){1'b0}}, vec_lsu_wr_valid};
      vec_vrf_wr_base   = {{((CORE_VEC_SLOTS-1)*5){1'b0}}, vec_lsu_wr_base};
      vec_w_vrf_wr_elem = {{((CORE_VEC_SLOTS-1)*CORE_VEC_IDX_W){1'b0}}, vec_w_lsu_wr_elem};
      vec_vrf_wr_sew    = {{((CORE_VEC_SLOTS-1)*3){1'b0}}, vec_lsu_wr_sew};
      vec_vrf_wr_lmul   = {{((CORE_VEC_SLOTS-1)*4){1'b0}}, vec_lsu_wr_lmul};
      vec_vrf_wr_data_raw = {{((CORE_VEC_SLOTS-1)*64){1'b0}}, vec_lsu_wr_data};
    end else if (uc_vrep_wr_active_c) begin
      vec_vrf_wr_valid    = uc_vrep_wr_valid_c;
      vec_vrf_wr_base     = uc_vrep_wr_base_c;
      for (int unsigned us = 0; us < CORE_VEC_SLOTS; us++) begin
        vec_w_vrf_wr_elem[us*CORE_VEC_IDX_W +: CORE_VEC_IDX_W] = CORE_VEC_IDX_W'(uc_vrep_wr_elem_c[us*7 +: 7]);
      end
      vec_vrf_wr_sew      = uc_vrep_wr_sew_c;
      vec_vrf_wr_lmul     = uc_vrep_wr_lmul_c;
      vec_vrf_wr_data_raw = uc_vrep_wr_data_c;
    end
  end

  for (genvar s=0; s<CORE_VEC_SLOTS; s++) begin : vec_physical_write
`ifdef MOSAIC_LANE_MUTANT_DISCARD_REST
    // Real defect: requested shrink discards work still owned by the frozen
    // launch plan. Grants remain intact, so architectural bytes expose the loss.
    assign vec_vrf_wr_data[s*64 +: 64] =
        (lane_req_quota < lane_plan_quota_q &&
         ((vec_lsu_owns_vrf ? (int'(vec_w_lsu_wr_elem) % int'(lane_plan_quota_q)) : s)
          >= int'(lane_req_quota))) ? 64'd0 : vec_vrf_wr_data_raw[s*64 +: 64];
`else
    always_comb begin : comb_omni_vec_wr_tail
      logic [63:0] raw_w_v, out_w_v;
      logic [4:0]  reg_off_v;
      logic [2:0]  wr_sew_v;
      logic [3:0]  vsew_sh_v;
      logic [15:0] wr_bit_base_v, vl_bit_end_v;
      raw_w_v       = vec_vrf_wr_data_raw[s*64 +: 64];
      out_w_v       = raw_w_v;
      reg_off_v     = vec_vrf_wr_base[s*5 +: 5] - vec_pay_q.vd;
      wr_sew_v      = vec_vrf_wr_sew[s*3 +: 3];
      vsew_sh_v     = 4'd3 + {1'b0, vec_vtype_exec_c[5:3]};
      wr_bit_base_v = ({11'd0, reg_off_v} << $clog2(CORE_VEC_VLEN)) +
                      ({{(16-CORE_VEC_IDX_W){1'b0}}, vec_w_vrf_wr_elem[s*CORE_VEC_IDX_W +: CORE_VEC_IDX_W]} << wr_sew_v);
      vl_bit_end_v  = {{(16-CORE_VEC_VL_W){1'b0}}, vec_vl_exec_c} << vsew_sh_v;
      if (omni_vec_vta_zero_c && (!vec_lsu_owns_vrf || !vec_lsu_we) && !uc_vrep_wr_active_c &&
          (wr_sew_v >= 3'd3)) begin
        for (int unsigned b = 0; b < 8; b++) begin
          if (((16'd1 << wr_sew_v) > 16'(b * 8)) &&
              ((wr_bit_base_v + 16'(b * 8)) >= vl_bit_end_v)) begin
            out_w_v[b*8 +: 8] = 8'h00;
          end
        end
      end
      vec_vrf_wr_data[s*64 +: 64] = out_w_v;
    end
`endif
  end

  assign vec_pool_rd_gnt = vec_vrf_rd_gnt & {CORE_VEC_SLOTS{!vec_lsu_owns_vrf}};
  assign vec_pool_rd_rsp_valid = vec_vrf_rd_rsp_valid & {CORE_VEC_SLOTS{!vec_lsu_owns_vrf}};
  assign vec_pool_rd_rsp_tag = vec_vrf_rd_rsp_tag;
  assign vec_pool_rd_rsp_data = vec_vrf_rd_rsp_data;
  assign vec_pool_wr_gnt = vec_vrf_wr_gnt & {CORE_VEC_SLOTS{!vec_lsu_owns_vrf && !uc_vrep_wr_active_c}};
  assign vec_lsu_rd_gnt = vec_vrf_rd_gnt[0] && vec_lsu_owns_vrf;
  assign vec_lsu_rd_rsp_valid = vec_vrf_rd_rsp_valid[0] && vec_lsu_owns_vrf;
  assign vec_lsu_rd_rsp_tag = vec_vrf_rd_rsp_tag[15:0];
  assign vec_lsu_rd_rsp_data = vec_vrf_rd_rsp_data[63:0];
  assign vec_lsu_wr_gnt = vec_vrf_wr_gnt[0] && vec_lsu_owns_vrf;

  if (!CORE_UVRF_EN) begin : g_legacy_vrf
    assign uv_rd1_valid_c  = 1'b0;
    assign uv_rd1_tag_c    = {CORE_UVRF_TAG_W{1'b0}};
    assign uv_wb1_valid_c  = 1'b0;
    assign uv_wb1_tag_c    = {CORE_UVRF_TAG_W{1'b0}};
    assign uv_wb1_data_c   = {UVRF_W{1'b0}};
    assign uv_vbuf_dirty_c = 1'b0;

    mosaic_vrf #(
        .VLEN       (CORE_VEC_VLEN),
        .ELEN       (64),
        .VREGS      (32),
        .BANK_W     (32),
        .BANKS      (32),
        .LANES_MAX  (CORE_VEC_SLOTS),
        .RD_PORTS   (2),
        .WR_PORTS   (1),
        .RD_LATENCY (1),
        .ICG_EN     (ICG_EN)
    ) u_vec_vrf (
        .clk_i             (clk),
        .rst_i             (rst),
        .lane_count_i      (4'(CORE_VEC_SLOTS)),
        .plat_i            (2'd0),
        .rd_valid_i        (vec_vrf_rd_valid),
        .rd_base_i         (vec_vrf_rd_base),
        .rd_elem_i         (vec_w_vrf_rd_elem),
        .rd_sew_i          (vec_vrf_rd_sew),
        .rd_lmul_i         (vec_vrf_rd_lmul),
        .rd_tag_i          (vec_vrf_rd_tag),
        .rd_gnt_o          (vec_vrf_rd_gnt),
        .rd_rsp_valid_o    (vec_vrf_rd_rsp_valid),
        .rd_rsp_tag_o      (vec_vrf_rd_rsp_tag),
        .rd_rsp_data_o     (vec_vrf_rd_rsp_data),
        .wr_valid_i        (vec_vrf_wr_valid),
        .wr_base_i         (vec_vrf_wr_base),
        .wr_elem_i         (vec_w_vrf_wr_elem),
        .wr_sew_i          (vec_vrf_wr_sew),
        .wr_lmul_i         (vec_vrf_wr_lmul),
        .wr_data_i         (vec_vrf_wr_data),
        .wr_gnt_o          (vec_vrf_wr_gnt),
        .q_valid_i         (1'b0),
        .q_base_i          (5'd0),
        .q_elem_i          ('0),
        .q_sew_i           (3'd0),
        .q_lmul_i          (4'd0),
        .o_q_valid_o       (),
        .o_q_phys_reg_o    (),
        .o_q_row_o         (),
        .o_q_lo_bit_o      (),
        .o_q_hi_bit_o      (),
        .o_q_nbanks_o      (),
        .o_q_bank0_o       (),
        .o_q_bank1_o       (),
        .o_rd_gnt_ctr      (vec_vrf_rd_gnt_ctr),
        .o_rd_conflict_ctr (),
        .o_rd_bad_ctr      (vec_vrf_rd_bad_ctr),
        .o_wr_gnt_ctr      (vec_vrf_wr_gnt_ctr),
        .o_wr_conflict_ctr (),
        .o_wr_hazard_ctr   (),
        .o_wr_bad_ctr      (),
        .o_busy            (),
        .o_vlen_o          (),
        .o_elen_o          (),
        .o_vregs_o         (),
        .o_banks_o         (vec_vrf_banks),
        .o_bank_w_o        (),
        .o_rows_o          (vec_vrf_rows),
        .o_regs_per_row_o  (),
        .o_lane_max_o      (),
        .o_rd_latency_o    (),
        .o_rd_ports_o      (),
        .o_wr_ports_o      (),
        .o_plat_o          ()
    );
  end else begin : g_uvrf_vec_adapter
    // W4 v4.0: Zero-duplicate-VRF adapter backing RVV vector reads/writes directly
    // into u_uvrf (uv_rat[32..63]) via 1-line VLEN-bit coalescing RMW cache (vbuf).
    localparam int unsigned UV_VLEN_LOG2  = $clog2(CORE_VEC_VLEN);
    localparam int unsigned UV_VLEN_BYTES = CORE_VEC_VLEN / 8;
    localparam int unsigned UV_VBYTE_W    = $clog2(UV_VLEN_BYTES);

    typedef struct packed {
      logic                   ok;
      logic [4:0]             phys;
      logic [UV_VBYTE_W-1:0]  b0;
      logic [2:0]             sew_l;
    } uv_vaddr_t;

    function automatic uv_vaddr_t uv_vec_resolve(
        input logic [4:0]                base,
        input logic [CORE_VEC_IDX_W-1:0] elem,
        input logic [2:0]                sew_l,
        input logic signed [3:0]         lmul
    );
      uv_vaddr_t a;
      logic [15:0] grp_bits_v, bit_off_v, sew_bits_v;
      logic [5:0]  grp_regs_v, grp_base_v;
      logic [1:0]  neg_lmul_v;
      logic        sew_ok_v, lmul_ok_v;
      begin
        a          = '0;
        sew_ok_v   = (sew_l >= 3'd3) && (sew_l <= 3'd6);
        lmul_ok_v  = (lmul >= -4'sd3) && (lmul <= 4'sd3);
        neg_lmul_v = 2'd0 - lmul[1:0];
        if (lmul >= 0) begin
          grp_bits_v = 16'(CORE_VEC_VLEN) << lmul[1:0];
          grp_regs_v = 6'd1 << lmul[1:0];
        end else begin
          grp_bits_v = 16'(CORE_VEC_VLEN) >> neg_lmul_v;
          grp_regs_v = 6'd1;
        end
        grp_base_v = {1'b0, base} & ~(grp_regs_v - 6'd1);
        sew_bits_v = 16'd1 << sew_l;
        bit_off_v  = {{(16-CORE_VEC_IDX_W){1'b0}}, elem} << sew_l;
        a.ok       = sew_ok_v && lmul_ok_v &&
                     ((bit_off_v + sew_bits_v) <= grp_bits_v) &&
                     ((grp_base_v + grp_regs_v) <= 6'd32);
        a.phys     = 5'(grp_base_v[4:0] + 5'(bit_off_v >> UV_VLEN_LOG2));
        a.b0       = bit_off_v[UV_VLEN_LOG2-1:3];
        a.sew_l    = sew_l;
        uv_vec_resolve = a;
      end
    endfunction

    function automatic logic [63:0] uv_vec_extract(
        input logic [CORE_VEC_VLEN-1:0] vword,
        input logic [UV_VBYTE_W-1:0]    b0_v,
        input logic [2:0]               sew_l
    );
      logic [63:0] raw_v;
      begin
        raw_v = 64'd0;
        for (int unsigned k = 0; k < 8; k++) begin
          if (({1'b0, b0_v} + (UV_VBYTE_W+1)'(k)) < (UV_VBYTE_W+1)'(UV_VLEN_BYTES)) begin
            raw_v[k*8 +: 8] = vword[(UV_VBYTE_W'(b0_v + UV_VBYTE_W'(k)))*8 +: 8];
          end
        end
        case (sew_l)
          3'd3:    uv_vec_extract = {56'd0, raw_v[7:0]};
          3'd4:    uv_vec_extract = {48'd0, raw_v[15:0]};
          3'd5:    uv_vec_extract = {32'd0, raw_v[31:0]};
          default: uv_vec_extract = raw_v;
        endcase
      end
    endfunction

    function automatic logic [CORE_VEC_VLEN-1:0] uv_vec_merge(
        input logic [CORE_VEC_VLEN-1:0] vword,
        input logic [UV_VBYTE_W-1:0]    b0_v,
        input logic [2:0]               sew_l,
        input logic [63:0]              wdata
    );
      logic [CORE_VEC_VLEN-1:0] res_v;
      logic [3:0]               nbytes_v;
      begin
        res_v    = vword;
        nbytes_v = (sew_l == 3'd3) ? 4'd1
                 : ((sew_l == 3'd4) ? 4'd2
                 : ((sew_l == 3'd5) ? 4'd4 : 4'd8));
        for (int unsigned b = 0; b < UV_VLEN_BYTES; b++) begin
          if ((b >= int'(b0_v)) && (b < (int'(b0_v) + int'(nbytes_v)))) begin
            res_v[b*8 +: 8] = wdata[(b - int'(b0_v))*8 +: 8];
          end
        end
        uv_vec_merge = res_v;
      end
    endfunction

    logic                     vbuf_v_q, vbuf_dirty_q;
    logic [4:0]               vbuf_vreg_q;
    logic [CORE_VEC_VLEN-1:0] vbuf_data_q;
    logic                     vbuf_refill_pend_q;
    logic [4:0]               vbuf_refill_vreg_q;

    logic [CORE_VEC_SLOTS-1:0]      v_rsp_v_q, v_rsp_from_vbuf_q;
    logic [15:0]                    v_rsp_tag_q       [0:CORE_VEC_SLOTS-1];
    logic [UV_VBYTE_W-1:0]          v_rsp_b0_q        [0:CORE_VEC_SLOTS-1];
    logic [2:0]                     v_rsp_sew_q       [0:CORE_VEC_SLOTS-1];
    logic [63:0]                    v_rsp_vbuf_data_q [0:CORE_VEC_SLOTS-1];
    logic [31:0]                    v_rd_gnt_ctr_q, v_rd_bad_ctr_q, v_wr_gnt_ctr_q;

    uv_vaddr_t rd_ad_c [0:CORE_VEC_SLOTS-1];
    uv_vaddr_t wr_ad_c [0:CORE_VEC_SLOTS-1];
    logic [CORE_VEC_SLOTS-1:0] rd_hit_vbuf_c, rd_miss_vbuf_c, wr_hit_vbuf_c;
    logic [CORE_VEC_SLOTS-1:0] rd_gnt_c, wr_gnt_c;
    logic                      rd_any_miss_c, wr_any_miss_c, wr_any_hit_c;
    logic [4:0]                rd_miss_vreg_c, wr_miss_vreg_c;
    logic                      vbuf_want_flush_c, vbuf_flush_fire_c;
    logic                      vbuf_want_refill_c, vbuf_refill_fire_c;
    logic                      rd_miss_want_c, rd_miss_fire_c;
    logic [CORE_VEC_VLEN-1:0]  vbuf_wr_merged_c;
    logic [31:0]               rd_gnt_inc_c, rd_bad_inc_c, wr_gnt_inc_c;

    assign uv_vbuf_dirty_c = vbuf_v_q && vbuf_dirty_q;

    // Split request generation from ready-gated grants so Verilator sees the
    // true acyclic DAG through u_uvrf (zero UNOPTFLAT false block-level loop).
    always_comb begin : comb_uv_vec_req
      rd_hit_vbuf_c   = '0;
      rd_miss_vbuf_c  = '0;
      wr_hit_vbuf_c   = '0;
      rd_any_miss_c   = 1'b0;
      rd_miss_vreg_c  = 5'd0;
      wr_any_hit_c    = 1'b0;
      wr_any_miss_c   = 1'b0;
      wr_miss_vreg_c  = 5'd0;
      rd_bad_inc_c    = 32'd0;

      for (int unsigned s = 0; s < CORE_VEC_SLOTS; s++) begin
        rd_ad_c[s] = uv_vec_resolve(
            vec_vrf_rd_base[s*5 +: 5],
            vec_w_vrf_rd_elem[s*CORE_VEC_IDX_W +: CORE_VEC_IDX_W],
            vec_vrf_rd_sew[s*3 +: 3],
            $signed(vec_vrf_rd_lmul[s*4 +: 4])
        );
        wr_ad_c[s] = uv_vec_resolve(
            vec_vrf_wr_base[s*5 +: 5],
            vec_w_vrf_wr_elem[s*CORE_VEC_IDX_W +: CORE_VEC_IDX_W],
            vec_vrf_wr_sew[s*3 +: 3],
            $signed(vec_vrf_wr_lmul[s*4 +: 4])
        );
        if (vec_vrf_rd_valid[s]) begin
          if (!rd_ad_c[s].ok) begin
            rd_bad_inc_c = rd_bad_inc_c + 32'd1;
          end else if (vbuf_v_q && (rd_ad_c[s].phys == vbuf_vreg_q)) begin
            rd_hit_vbuf_c[s] = 1'b1;
          end else begin
            rd_miss_vbuf_c[s] = 1'b1;
            if (!rd_any_miss_c) begin
              rd_any_miss_c  = 1'b1;
              rd_miss_vreg_c = rd_ad_c[s].phys;
            end
          end
        end
        if (vec_vrf_wr_valid[s] && wr_ad_c[s].ok) begin
          if (vbuf_v_q && (wr_ad_c[s].phys == vbuf_vreg_q)) begin
            wr_hit_vbuf_c[s] = 1'b1;
            wr_any_hit_c     = 1'b1;
          end else if (!wr_any_miss_c) begin
            wr_any_miss_c  = 1'b1;
            wr_miss_vreg_c = wr_ad_c[s].phys;
          end
        end
      end

      // Flush dirty vbuf when a write misses (and no write hit) OR when no writes are pending
      vbuf_want_flush_c  = vbuf_v_q && vbuf_dirty_q && !wr_any_hit_c &&
                           (wr_any_miss_c || !(|vec_vrf_wr_valid));
      uv_wb1_valid_c     = vbuf_want_flush_c;
      uv_wb1_tag_c       = uv_cmt_rat_w[6'd32 + {1'b0, vbuf_vreg_q}];
      uv_wb1_data_c      = UVRF_W'(vbuf_data_q);

      vbuf_want_refill_c = wr_any_miss_c && !wr_any_hit_c && !(vbuf_v_q && vbuf_dirty_q) && !vbuf_refill_pend_q;
      rd_miss_want_c     = rd_any_miss_c && !vbuf_refill_pend_q && !vbuf_want_refill_c;
      uv_rd1_valid_c     = vbuf_want_refill_c || rd_miss_want_c;
      uv_rd1_tag_c       = vbuf_want_refill_c
                           ? uv_cmt_rat_w[6'd32 + {1'b0, wr_miss_vreg_c}]
                           : uv_cmt_rat_w[6'd32 + {1'b0, rd_miss_vreg_c}];
    end

    assign vbuf_flush_fire_c  = uv_wb1_valid_c && uv_wb1_ready_w;
    assign vbuf_refill_fire_c = vbuf_want_refill_c && uv_rd1_ready_w;
    assign rd_miss_fire_c     = rd_miss_want_c     && uv_rd1_ready_w;

    always_comb begin : comb_uv_vec_gnt
      rd_gnt_c         = '0;
      wr_gnt_c         = '0;
      rd_gnt_inc_c     = 32'd0;
      wr_gnt_inc_c     = 32'd0;
      vbuf_wr_merged_c = vbuf_data_q;
      for (int unsigned s = 0; s < CORE_VEC_SLOTS; s++) begin
        if (rd_hit_vbuf_c[s]) begin
          rd_gnt_c[s]  = 1'b1;
          rd_gnt_inc_c = rd_gnt_inc_c + 32'd1;
        end else if (rd_miss_fire_c && rd_miss_vbuf_c[s] && (rd_ad_c[s].phys == rd_miss_vreg_c)) begin
          rd_gnt_c[s]  = 1'b1;
          rd_gnt_inc_c = rd_gnt_inc_c + 32'd1;
        end
        if (wr_hit_vbuf_c[s] && !vbuf_want_flush_c) begin
          wr_gnt_c[s]      = 1'b1;
          wr_gnt_inc_c     = wr_gnt_inc_c + 32'd1;
          vbuf_wr_merged_c = uv_vec_merge(vbuf_wr_merged_c, wr_ad_c[s].b0, wr_ad_c[s].sew_l,
                                          vec_vrf_wr_data[s*64 +: 64]);
        end
      end
    end

    always_ff @(posedge clk) begin : ff_uv_vec_adapter
      if (rst) begin
        vbuf_v_q           <= 1'b0;
        vbuf_dirty_q       <= 1'b0;
        vbuf_vreg_q        <= 5'd0;
        vbuf_data_q        <= {CORE_VEC_VLEN{1'b0}};
        vbuf_refill_pend_q <= 1'b0;
        vbuf_refill_vreg_q <= 5'd0;
        v_rsp_v_q          <= {CORE_VEC_SLOTS{1'b0}};
        v_rsp_from_vbuf_q  <= {CORE_VEC_SLOTS{1'b0}};
        v_rd_gnt_ctr_q     <= 32'd0;
        v_rd_bad_ctr_q     <= 32'd0;
        v_wr_gnt_ctr_q     <= 32'd0;
        for (int unsigned s = 0; s < CORE_VEC_SLOTS; s++) begin
          v_rsp_tag_q[s]       <= 16'd0;
          v_rsp_b0_q[s]        <= {UV_VBYTE_W{1'b0}};
          v_rsp_sew_q[s]       <= 3'd3;
          v_rsp_vbuf_data_q[s] <= 64'd0;
        end
      end else begin
        v_rd_gnt_ctr_q <= v_rd_gnt_ctr_q + rd_gnt_inc_c;
        v_rd_bad_ctr_q <= v_rd_bad_ctr_q + rd_bad_inc_c;
        v_wr_gnt_ctr_q <= v_wr_gnt_ctr_q + wr_gnt_inc_c;

        // 1-cycle read response stage (exact RD_LATENCY=1)
        for (int unsigned s = 0; s < CORE_VEC_SLOTS; s++) begin
          v_rsp_v_q[s] <= rd_gnt_c[s];
          if (rd_gnt_c[s]) begin
            logic hit_vb_v;
            hit_vb_v             = vbuf_v_q && (rd_ad_c[s].phys == vbuf_vreg_q);
            v_rsp_from_vbuf_q[s] <= hit_vb_v;
            v_rsp_tag_q[s]       <= vec_vrf_rd_tag[s*16 +: 16];
            v_rsp_b0_q[s]        <= rd_ad_c[s].b0;
            v_rsp_sew_q[s]       <= rd_ad_c[s].sew_l;
            v_rsp_vbuf_data_q[s] <= hit_vb_v
                                    ? uv_vec_extract(vbuf_data_q, rd_ad_c[s].b0, rd_ad_c[s].sew_l)
                                    : 64'd0;
          end
        end

        // vbuf state transitions
        if (vbuf_refill_pend_q && uv_rd1_rsp_valid_w) begin
          vbuf_v_q           <= 1'b1;
          vbuf_dirty_q       <= 1'b0;
          vbuf_vreg_q        <= vbuf_refill_vreg_q;
          vbuf_data_q        <= CORE_VEC_VLEN'(uv_rd1_rsp_data_w);
          vbuf_refill_pend_q <= 1'b0;
        end else if (vbuf_flush_fire_c) begin
          vbuf_v_q     <= 1'b0;
          vbuf_dirty_q <= 1'b0;
        end else if (|wr_gnt_c) begin
          vbuf_dirty_q <= 1'b1;
          vbuf_data_q  <= vbuf_wr_merged_c;
        end else if (vec_macro_leave && !(vbuf_v_q && vbuf_dirty_q)) begin
          vbuf_v_q           <= 1'b0;
          vbuf_refill_pend_q <= 1'b0;
        end else if (vbuf_refill_fire_c) begin
          vbuf_v_q           <= 1'b0;
          vbuf_dirty_q       <= 1'b0;
          vbuf_refill_pend_q <= 1'b1;
          vbuf_refill_vreg_q <= wr_miss_vreg_c;
        end
      end
    end

    assign vec_vrf_rd_gnt       = rd_gnt_c;
    assign vec_vrf_wr_gnt       = wr_gnt_c;
    assign vec_vrf_rd_rsp_valid = v_rsp_v_q;
    for (genvar s = 0; s < CORE_VEC_SLOTS; s++) begin : g_uv_vec_rsp
      assign vec_vrf_rd_rsp_tag[s*16 +: 16]  = v_rsp_tag_q[s];
      assign vec_vrf_rd_rsp_data[s*64 +: 64] = v_rsp_from_vbuf_q[s]
                                               ? v_rsp_vbuf_data_q[s]
                                               : (uv_rd1_rsp_valid_w
                                                  ? uv_vec_extract(CORE_VEC_VLEN'(uv_rd1_rsp_data_w), v_rsp_b0_q[s], v_rsp_sew_q[s])
                                                  : 64'd0);
    end
    assign vec_vrf_rd_gnt_ctr = v_rd_gnt_ctr_q;
    assign vec_vrf_rd_bad_ctr = v_rd_bad_ctr_q;
    assign vec_vrf_wr_gnt_ctr = v_wr_gnt_ctr_q;
    assign vec_vrf_banks      = 32'd32;
    assign vec_vrf_rows       = 32'd4;
  end


  // The retirement edge, and only it: a redirect discards the pending flags the
  // same way the scalar FP merge discards a squashed operation's.
  assign vec_fp_commit_valid = vec_valid_q && rob_retire_ack[0] && vec_at_head;

  // Wave 20B Track 4: Coarse-grain single-stage ICG for vector execution pool & LSU
  // (u_vec_vrf owns its own 1-level storage-bank ICG so CTS depth stays uniformly 1).
  logic vec_pool_busy_w;
  logic vec_icg_raw_en, vec_icg_tail_q, vec_icg_en, vec_exec_clk;
  assign vec_icg_raw_en = rst || vec_valid_q || vec_pool_busy_w ||
                          vec_lsu_busy || vec_rst_busy || vec_xl_busy_c ||
                          vec_alu_exec_valid || vec_fp_exec_valid || vec_lsu_exec_valid ||
                          vec_fp_commit_valid || vec_fp_macro_pending ||
                          uc_vrep_fb_pulse_q || uc_vrep_wr_active_c ||
                          vec_mem_rsp_valid || vec_xl_fault_rsp_q ||
                          vec_rst_stop || redirect_valid;
  always_ff @(posedge clk) begin : ff_vec_icg_tail
    if (rst) vec_icg_tail_q <= 1'b1;
    else     vec_icg_tail_q <= vec_icg_raw_en;
  end
  assign vec_icg_en = vec_icg_raw_en || vec_icg_tail_q;
  if (ICG_EN) begin : g_vec_icg
    mosaic_icg u_icg_vec (
        .clk_i     (clk),
        .en_i      (vec_icg_en),
        .test_en_i (1'b0),
        .gclk_o    (vec_exec_clk)
    );
  end else begin : g_no_vec_icg
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_vec_icg_en;
    assign unused_vec_icg_en = vec_icg_en;
    /* verilator lint_on UNUSEDSIGNAL */
    assign vec_exec_clk = clk;
  end

  mosaic_vec_exec_pool #(
      .VLEN(CORE_VEC_VLEN), .ELEN(64),
      .E(CORE_VEC_UNITS), .L(CORE_VEC_LANES),
      .GEN_W(CORE_RGEN_W), .ROB_INDEX_W(CORE_IDX_W), .UOP_INDEX_W(CORE_UOP_W),
      .COMPACT_PIPE128(VEC_COMPACT_PIPE128),
      .COMPACT_VPU_LANES((CORE_VEC_LANES >= 2) ? 2 : 1)
  ) u_vec_pool (
      .clk_i(vec_exec_clk), .rst_i(rst), .flush_i(redirect_valid), .quota_i(lane_quota),
      .caps_alu_i(VEC_ALU_CAPS), .caps_fp_i(VEC_FP_CAPS_EFF),
      .cfg_vtype_i(vec_vtype_exec_c), .cfg_vl_i(vec_vl_exec_c), .cfg_vstart_i(vec_vstart[CORE_VEC_IDX_W-1:0]),
      .cfg_vxrm_i(vec_vcsr[2:1]), .cfg_frm_i(o_csr_frm),
      .exec_valid_i((vec_alu_exec_valid && !uc_vrep_cand_c) || vec_fp_exec_valid || uc_vrep_fb_pulse_q),
      .exec_fp_i(vec_pay_q.kind == 3'd4),
      .exec_family_i(vec_pay_q.family), .exec_op_i(vec_pay_q.op), .exec_form_i(vec_pay_q.form),
      .exec_vd_i(vec_pay_q.vd), .exec_vs1_i(vec_pay_q.vs1), .exec_vs2_i(vec_pay_q.vs2),
      .exec_scalar_i(vec_pay_q.kind == 3'd4 ? vec_src1_q : vec_alu_scalar),
      .exec_mask_en_i(vec_pay_q.mask_en), .exec_rm_i(3'b111),
      .exec_gen_i(vec_gen_q), .exec_rob_index_i(vec_index_q), .exec_uop_index_i(vec_uop_q),
      .commit_valid_i(vec_fp_commit_valid),
      .exec_busy_o(vec_pool_busy_w), .exec_done_o(vec_pool_done), .exec_illegal_o(vec_pool_illegal),
      .exec_trap_o(), .exec_trap_elem_o(), .exec_sat_o(vec_alu_sat),
      .exec_elems_o(vec_w_alu_elems), .exec_cur_o(vec_w_alu_cur), .exec_acc_o(vec_alu_acc),
      .fflags_pending_o(vec_fp_fflags_pending), .fflags_arch_o(vec_fp_fflags_arch),
      .o_commit_o(vec_fp_commit), .o_commit_fflags_o(vec_fp_commit_flags),
      .o_commit_ctr_o(vec_fp_commit_ctr), .o_macro_pending_o(vec_fp_macro_pending),
      .o_src_rd_ctr_o(vec_alu_src_rd_ctr), .o_fpu_issues_o(vec_fp_fpu_issues),
      .o_fpu_latency_o(vec_fp_fpu_latency), .o_last_latency_o(vec_fp_last_latency),
      .active_slots_o(), .wave_read_done_o(), .numeric_req_o(), .numeric_rsp_o(),
      .comp_valid_o(vec_pool_comp_valid), .comp_index_o(vec_w_pool_comp_index),
      .comp_data_o(vec_pool_comp_data), .comp_gen_o(vec_pool_comp_gen),
      .comp_rob_index_o(vec_pool_comp_rob), .comp_uop_index_o(vec_pool_comp_uop),
      .comp_ready_i(vec_pool_comp_ready),
      .vrf_rd_valid_o(vec_pool_rd_valid), .vrf_rd_base_o(vec_pool_rd_base),
      .vrf_rd_elem_o(vec_w_pool_rd_elem), .vrf_rd_sew_o(vec_pool_rd_sew),
      .vrf_rd_lmul_o(vec_pool_rd_lmul), .vrf_rd_tag_o(vec_pool_rd_tag),
      .vrf_rd_gnt_i(vec_pool_rd_gnt), .vrf_rd_rsp_valid_i(vec_pool_rd_rsp_valid),
      .vrf_rd_rsp_tag_i(vec_pool_rd_rsp_tag), .vrf_rd_rsp_data_i(vec_pool_rd_rsp_data),
      .vrf_wr_valid_o(vec_pool_wr_valid), .vrf_wr_base_o(vec_pool_wr_base),
      .vrf_wr_elem_o(vec_w_pool_wr_elem), .vrf_wr_sew_o(vec_pool_wr_sew),
      .vrf_wr_lmul_o(vec_pool_wr_lmul), .vrf_wr_data_o(vec_pool_wr_data),
      .vrf_wr_gnt_i(vec_pool_wr_gnt)
  );
  assign vec_alu_done = (vec_pool_done && (vec_pay_q.kind == 3'd1)) || uc_vrep_done_q;
  assign vec_fp_done = vec_pool_done && vec_pay_q.kind == 3'd4;
  assign vec_alu_illegal = vec_pool_illegal && vec_pay_q.kind == 3'd1;
  assign vec_fp_illegal = vec_pool_illegal && vec_pay_q.kind == 3'd4;
  assign vec_alu_trace_elem = {1'b0, vec_w_pool_comp_index[6:0]};
  assign vec_pool_comp_ready = {CORE_VEC_SLOTS{1'b1}};
  for (genvar s=0; s<CORE_VEC_SLOTS; s++) begin : vec_packet_identity
    assign vec_pool_identity_ok[s] =
        vec_pool_comp_rob[s*CORE_IDX_W +: CORE_IDX_W] == vec_index_q &&
        vec_pool_comp_gen[s*CORE_RGEN_W +: CORE_RGEN_W] == vec_gen_q &&
        vec_pool_comp_uop[s*CORE_UOP_W +: CORE_UOP_W] == vec_uop_q;
  end

  // ------------------------------------------------------- the LSU packetizer
  assign vec_lsu_mode      = vec_pay_q.lsu_mode;
  assign vec_lsu_we        = vec_pay_q.lsu_we;
  assign vec_lsu_ordered   = vec_pay_q.lsu_ordered;
  assign vec_lsu_nf        = vec_pay_q.nf;
  assign vec_lsu_vd        = vec_pay_q.vd;
  assign vec_lsu_data      = vec_pay_q.data;
  assign vec_lsu_index     = vec_pay_q.index;
  assign vec_lsu_idx_sew   = vec_pay_q.idx_sew;
  assign vec_lsu_eew       = vec_pay_q.eew_sew;
  assign vec_lsu_base      = vec_src1_q;
  assign vec_lsu_stride    = vec_src2_q;
  assign vec_lsu_mask_en   = vec_pay_q.mask_en;

  mosaic_vec_lsu #(
      .VLEN (CORE_VEC_VLEN),
      .ELEN (64),
      .NLSM (8)
  ) u_vec_lsu (
      .clk_i              (vec_exec_clk),
      .rst_i              (rst),
      .caps_i             (VEC_LSU_CAPS),
      .cfg_vtype_i        (vec_vtype_exec_c),
      .cfg_vl_i           (vec_vl_exec_c),
      .cfg_vstart_i       (vec_vstart[CORE_VEC_IDX_W-1:0]),
      .exec_valid_i       (vec_lsu_exec_valid),
      .exec_mode_i        (vec_lsu_mode),
      .exec_we_i          (vec_lsu_we),
      .exec_ordered_i     (vec_lsu_ordered),
      .exec_nf_i          (vec_lsu_nf),
      .exec_vd_i          (vec_lsu_vd),
      .exec_data_i        (vec_lsu_data),
      .exec_index_i       (vec_lsu_index),
      .exec_idx_sew_i     (vec_lsu_idx_sew),
      .exec_eew_i         (vec_lsu_eew),
      .exec_base_i        (vec_lsu_base),
      .exec_stride_i      (vec_lsu_stride),
      .exec_mask_en_i     (vec_lsu_mask_en),
      // Pointer masking (I-094): the vector LSU applies the same ignore rule to
      // each element's effective address. `vec_pmm_i` is senvcfg.PMM; the
      // effective privilege and translation mode are the scalar path's, so a
      // vector access under MPRV=1/MPP=U with PMLEN=7 is transformed as U-mode.
      .pmm_i              (vec_pmm_i),
      .pmm_priv_u_i       (vec_pmm_priv_c),
      .pmm_virt_i         (pmm_virt_c),
      // I-061: same-hart, same-beat line coalescing for the core's vector memory
      // path. I-084 exposes it as a switch: `vec_coalesce_dis_i` low (the reset
      // value in every driver that predates I-084) enables it exactly as the
      // former tie-high did; high disables it so one program can be measured
      // with and without it. A vector macro has no atomic class, so `atomic` is
      // clear; the coalescer still takes the device predicate from the map.
      .exec_coalesce_i    (~vec_coalesce_dis_i && !xlate_active_c && !csr_v &&
                           !csr_v_xl && !fe_lbuf_pmp_any_en_c),
      .exec_atomic_i      (1'b0),
      .busy_o             (vec_lsu_busy),
      .done_o             (vec_lsu_done),
      .illegal_o          (vec_lsu_illegal),
      .trap_o             (vec_lsu_trap),
      .trap_elem_o        (vec_w_lsu_trap_elem),
      .trap_code_o        (vec_lsu_trap_code),
      .stop_i             (vec_rst_stop),
      .stopped_o          (vec_lsu_stopped),
      .stop_elem_o        (vec_w_lsu_stop_elem),
      .elems_o            (vec_w_lsu_elems),
      .req_ctr_o          (vec_lsu_req_ctr),
      .merge_ctr_o        (vec_lsu_merge_ctr),
      .vrf_rd_valid_o     (vec_lsu_rd_valid),
      .vrf_rd_base_o      (vec_lsu_rd_base),
      .vrf_rd_elem_o      (vec_w_lsu_rd_elem),
      .vrf_rd_sew_o       (vec_lsu_rd_sew),
      .vrf_rd_lmul_o      (vec_lsu_rd_lmul),
      .vrf_rd_tag_o       (vec_lsu_rd_tag),
      .vrf_rd_gnt_i       (vec_lsu_rd_gnt),
      .vrf_rd_rsp_valid_i (vec_lsu_rd_rsp_valid),
      .vrf_rd_rsp_tag_i   (vec_lsu_rd_rsp_tag),
      .vrf_rd_rsp_data_i  (vec_lsu_rd_rsp_data),
      .vrf_wr_valid_o     (vec_lsu_wr_valid),
      .vrf_wr_base_o      (vec_lsu_wr_base),
      .vrf_wr_elem_o      (vec_w_lsu_wr_elem),
      .vrf_wr_sew_o       (vec_lsu_wr_sew),
      .vrf_wr_lmul_o      (vec_lsu_wr_lmul),
      .vrf_wr_data_o      (vec_lsu_wr_data),
      .vrf_wr_gnt_i       (vec_lsu_wr_gnt),
      .mem_req_valid_o    (vec_lsu_mreq_valid),
      .mem_req_ready_i    (vec_lsu_mreq_ready),
      .mem_req_elem_o     (vec_w_mem_req_elem),
      .mem_req_field_o    (vec_mem_req_field),
      .mem_req_addr_o     (vec_lsu_mreq_va),
      .mem_req_wmask_o    (vec_mem_req_wmask),
      .mem_req_wdata_o    (vec_mem_req_wdata),
      .mem_req_we_o       (vec_mem_req_we),
      .mem_req_size_o     (vec_mem_req_size),
      .mem_req_ordered_o  (),
      .mem_rsp_valid_i    (vec_mem_rsp_valid || vec_xl_fault_rsp_q),
      .mem_rsp_elem_i     (vec_xl_fault_rsp_q ? vec_w_xl_fault_elem_c : vec_w_mem_rsp_elem_q),
      .mem_rsp_field_i    (vec_xl_fault_rsp_q ? vec_xl_fault_field_q : vec_mem_rsp_field_q),
      .mem_rsp_fault_i    (vec_xl_fault_rsp_q || vec_mem_rsp_fault),
      .mem_rsp_fault_code_i (vec_xl_fault_rsp_q ? vec_xl_fault_code_q : vec_mem_rsp_code),
      .mem_rsp_rdata_i    (vec_xl_fault_rsp_q ? 64'd0 : vec_mem_rsp_rdata)
  );

  // ---------------------------------------------------- the restart controller
  assign vec_rst_exec_mode = vec_pay_q.lsu_mode;
  assign vec_rst_exec_we   = vec_pay_q.lsu_we;
  assign vec_rst_exec_fof  = vec_pay_q.lsu_fof;
  assign vec_rst_exec_nf   = vec_pay_q.nf;
  logic [63:0] vec_rst_cfg_vtype_c;
  assign vec_rst_cfg_vtype_c = (vec_pay_q.lsu_mode == 4'd6)
      ? {vec_vtype_exec_c[63:6], (vec_pay_q.eew_sew - 3'd3), vec_vtype_exec_c[2:0]}
      : vec_vtype_exec_c;

  mosaic_vec_restart #(
      .VLEN (CORE_VEC_VLEN),
      .ELEN (64)
  ) u_vec_restart (
      .clk_i              (clk),
      .rst_i              (rst),
      .exec_valid_i       (vec_rst_exec_valid),
      .exec_mode_i        (vec_rst_exec_mode),
      .exec_we_i          (vec_rst_exec_we),
      .exec_fof_i         (vec_rst_exec_fof),
      .exec_nf_i          (vec_rst_exec_nf),
      .cfg_vtype_i        (vec_rst_cfg_vtype_c),
      .cfg_vl_i           (vec_vl_exec_c),
      .cfg_vstart_i       (vec_vstart[CORE_VEC_IDX_W-1:0]),
      .lsu_busy_i         (vec_lsu_busy),
      .lsu_done_i         (vec_lsu_done),
      .lsu_illegal_i      (vec_lsu_illegal),
      .lsu_trap_i         (vec_lsu_trap),
      .lsu_trap_elem_i    (vec_w_lsu_trap_elem),
      .lsu_trap_code_i    (vec_lsu_trap_code),
      .lsu_stopped_i      (vec_lsu_stopped),
      .lsu_stop_elem_i    (vec_w_lsu_stop_elem),
      .lsu_elems_i        (vec_w_lsu_elems),
      .intr_i             (1'b0),
      .stop_o             (vec_rst_stop),
      .elem_done_valid_o  (vec_rst_elem_done_valid),
      .elem_done_index_o  (vec_w_rst_elem_done_index),
      .fault_valid_o      (vec_rst_fault_valid),
      .fault_elem_o       (vec_w_rst_fault_elem),
      .fault_code_o       (vec_rst_fault_code),
      .desc_valid_i       (vec_desc_valid),
      .desc_bitmap_i      (vec_w_desc_bitmap),
      .desc_prefix_i      (vec_w_desc_prefix),
      .o_busy_o           (vec_rst_busy),
      .o_resolved_o       (vec_rst_resolved),
      .o_illegal_o        (vec_rst_illegal),
      .o_trap_o           (vec_rst_trap),
      .o_vstart_o         (vec_w_rst_vstart),
      .o_trap_code_o      (vec_rst_trap_code),
      .o_vl_write_o       (vec_rst_vl_write),
      .o_vl_new_o         (vec_w_rst_vl_new),
      .o_fof_trim_o       (vec_rst_fof_trim),
      .o_complete_o       (vec_rst_complete),
      .o_retire_ok_o      (vec_rst_retire_ok),
      .o_restart_ready_o  (vec_rst_restart_ready),
      .o_restart_vstart_o (vec_w_rst_restart_vstart),
      .o_elems_committed_o(vec_w_rst_elems_committed),
      .o_prefix_agree_o   (vec_rst_prefix_agree)
  );

  // ---------------------------------------------------- the chaining network
  // The element-completion packets the descriptor accepts are the ones the
  // chaining network validated: right generation, index inside vl, not the same
  // element twice, and not after a fault or a cancel. A packet from a macro a
  // redirect discarded therefore cannot advance the descriptor -- the identity
  // discipline I-058 built, applied at the one place this integration has it.
  assign vec_chain_p_alloc_valid = vec_launch_unit;
  assign vec_chain_p_gen         = vec_gen_q;
  assign vec_chain_p_vd          = vec_pay_q.vd;
  assign vec_w_chain_p_vl        = vec_vl_exec_c;
`ifdef MOSAIC_CORE_MUTANT_VEC_STALE_PACKET
  // NEGATIVE CONTROL: the one-macro barrier makes a packet from a *genuinely*
  // cancelled macro unreachable here -- the restart controller's walker is
  // drained before the trap redirects, so no element completion is still in
  // flight when the successor allocates (this is the integration's "not
  // covered" item, controlled structurally by CASE=rvv.chaining_hazards). To
  // prove the integration's own progress accounting is sensitive to the defect
  // anyway, the injection synthesises the offer: one cycle after a *restarted*
  // memory macro (vstart != 0) allocates its descriptor, the element the
  // cancelled attempt had already committed is offered to the chain again and
  // accepted, so the successor's progress counts a packet that belongs to the
  // macro the redirect discarded.
  logic vec_stale_pkt_q;
  always_ff @(posedge clk) begin
    if (rst) vec_stale_pkt_q <= 1'b0;
    else vec_stale_pkt_q <= vec_launch_unit && vec_is_mem && (vec_vstart != 64'd0);
  end
`endif
  always_comb begin
    vec_chain_p_wr_valid   = vec_pool_comp_valid & vec_pool_identity_ok;
    vec_w_chain_p_wr_index = vec_w_pool_comp_index;
    vec_chain_p_wr_data    = vec_pool_comp_data;
    vec_chain_p_wr_gen     = vec_pool_comp_gen;
    if ((vec_pay_q.kind != 3'd1) && (vec_pay_q.kind != 3'd4)) begin
      vec_chain_p_wr_valid   = '0;
      vec_w_chain_p_wr_index = '0;
      vec_chain_p_wr_data    = '0;
      vec_chain_p_wr_gen     = '0;
      vec_chain_p_wr_valid[0] = vec_rst_elem_done_valid;
      vec_w_chain_p_wr_index[CORE_VEC_IDX_W-1:0] = vec_w_rst_elem_done_index;
      vec_chain_p_wr_gen[CORE_RGEN_W-1:0] = vec_gen_q;
`ifdef MOSAIC_CORE_MUTANT_VEC_STALE_PACKET
      if (vec_stale_pkt_q) begin
        vec_chain_p_wr_valid[0] = 1'b1;
        vec_w_chain_p_wr_index[CORE_VEC_IDX_W-1:0] = '0;
      end
`endif
    end else if (uc_vrep_wr_active_c) begin
      vec_chain_p_wr_valid = uc_vrep_wr_valid_c & vec_vrf_wr_gnt;
      vec_w_chain_p_wr_index = '0;
      for (int unsigned cs = 0; cs < CORE_VEC_SLOTS; cs++) begin
        vec_w_chain_p_wr_index[cs*CORE_VEC_IDX_W +: CORE_VEC_IDX_W] = CORE_VEC_IDX_W'(uc_vrep_wr_elem_c[cs*7 +: 7]);
      end
      vec_chain_p_wr_data  = uc_vrep_wr_data_c;
      for (int unsigned s = 0; s < CORE_VEC_SLOTS; s++) begin
        vec_chain_p_wr_gen[s*CORE_RGEN_W +: CORE_RGEN_W] = vec_gen_q;
      end
    end
  end
  assign vec_chain_p_fault_valid  = vec_rst_fault_valid;
  assign vec_w_chain_p_fault_elem = vec_w_rst_fault_elem;
  assign vec_chain_p_cancel       = vec_macro_leave;
  assign vec_chain_p_done         = (vec_pay_q.kind == 3'd4) ? vec_fp_done
                                  : (vec_pay_q.kind == 3'd1) ? vec_alu_done
                                                            : vec_rst_resolved;

  mosaic_vec_chain #(
      .VLEN             (CORE_VEC_VLEN),
      .PACKETS          (CORE_VEC_SLOTS),
      .ELEN             (64),
      .GEN_W            (CORE_RGEN_W),
      .GROUP_W          (5),
      .CHAIN_DATA_BUF_EN(1'b0)
  ) u_vec_chain (
      .clk_i              (clk),
      .rst_i              (rst),
      // The shipping build uses element-granular chaining. The no-chaining
      // control is a `-D` mutant that ties it low (the architectural result
      // must be identical either way, which is what makes it a control).
      .chain_en_i         (1'b1),
      .p_alloc_valid_i    (vec_chain_p_alloc_valid),
      .p_alloc_ready_o    (vec_chain_p_alloc_ready),
      .p_gen_i            (vec_chain_p_gen),
      .p_vd_i             (vec_chain_p_vd),
      .p_vl_i             (vec_w_chain_p_vl),
      .p_wr_valid_i       (vec_chain_p_wr_valid),
      .p_wr_index_i       (vec_w_chain_p_wr_index),
      .p_wr_data_i        (vec_chain_p_wr_data),
      .p_wr_gen_i         (vec_chain_p_wr_gen),
      .p_wr_accept_o      (vec_chain_p_wr_accept),
      .p_fault_valid_i    (vec_chain_p_fault_valid),
      .p_fault_elem_i     (vec_w_chain_p_fault_elem),
      .p_cancel_i         (vec_chain_p_cancel),
      .p_done_i           (vec_chain_p_done),
      .o_accept_valid_o   (vec_chain_accept_valid),
      .o_accept_index_o   (vec_w_chain_accept_index),
      .c0_alloc_valid_i   (1'b0),
      .c0_alloc_ready_o   (),
      .c0_gen_i           ({CORE_RGEN_W{1'b0}}),
      .c0_vs_i            (5'd0),
      .c0_vl_i            ('0),
      .c0_req_valid_i     (1'b0),
      .c0_req_index_i     ('0),
      .c0_req_accept_o    (),
      .c0_rdy_o           (),
      .c0_data_o          (),
      .c0_finish_i        (1'b0),
      .c1_alloc_valid_i   (1'b0),
      .c1_alloc_ready_o   (),
      .c1_gen_i           ({CORE_RGEN_W{1'b0}}),
      .c1_vs_i            (5'd0),
      .c1_vl_i            ('0),
      .c1_req_valid_i     (1'b0),
      .c1_req_index_i     ('0),
      .c1_req_accept_o    (),
      .c1_rdy_o           (),
      .c1_data_o          (),
      .c1_finish_i        (1'b0),
      .war_valid_i        (1'b0),
      .war_vd_i           (5'd0),
      .war_elem_i         ('0),
      .war_data_i         (64'd0),
      .war_grant_o        (),
      .src_release_ok_o   (),
      .o_valid_o          (vec_chain_valid),
      .o_gen_o            (vec_chain_gen),
      .o_vd_o             (vec_chain_vd),
      .o_done_o           (vec_chain_done),
      .o_fault_o          (vec_chain_fault),
      .o_fault_elem_o     (vec_w_chain_fault_elem),
      .o_ready_o          (),
      .o_pkt_accept_ctr_o (vec_chain_pkt_accept_ctr),
      .o_pkt_refuse_ctr_o (vec_chain_pkt_refuse_ctr),
      .o_fwd_ctr_o        (),
      .o_stall_ctr_o      ()
  );

  // The descriptor's element progress is exactly the packets the chain accepted.
  assign vec_desc_elem_done_valid  = vec_chain_accept_valid;
  assign vec_w_desc_elem_done_index = vec_w_chain_accept_index;
  // A fault is recorded by the restart controller and forwarded into the
  // descriptor and the chain (above); the chain freezes on it.
  assign vec_desc_fault_valid  = vec_rst_fault_valid;
  assign vec_w_desc_fault_elem = vec_w_rst_fault_elem;
  assign vec_desc_fault_code   = vec_rst_fault_code;

  // --------------------------------------------------------------------------
  // The engine sequencer
  // --------------------------------------------------------------------------
  // A macro is "at the head and ready to start" when its ROB entry is the head
  // and nothing else is in flight. Everything that could redirect is excluded
  // (`recovering`, `redirect_valid`), as is the interrupt offer, so the trap the
  // macro may take is its own.
  logic vec_illegal_launch;
  logic vec_eew_illegal;

  // RVV 1.0 takes a vector memory instruction's EEW from the instruction
  // encoding, not from vtype.SEW: the operand's EMUL is (EEW/SEW)*LMUL, and
  // the instruction is reserved only when that EMUL leaves [1/8, 8]. A load
  // with EEW < SEW (the standard mask-load idiom, e.g. vle8.v under SEW=32) is
  // therefore legal, and requiring EEW == SEW refused it.
  //
  // `eew_sew` is log2(EEW) (3..6, the packetizer's own width encoding, used
  // for the vstart byte offset below and by mosaic_vec_lsu). `vec_vtype[5:3]`
  // is the RVV 1.0 architectural vsew field (0..3), so the comparison converts
  // the field to a width exponent with +3. Under a legal configuration the
  // EMUL floor SEW <= LMUL*ELEN makes EMUL >= 1/8 automatic for every EEW >= 8,
  // and EEW <= SEW keeps EMUL <= LMUL <= 8, so the supported-width and
  // direction tests below are exactly the EMUL-range rule.
  //
  // The LSU consumes instruction EEW and the full effective register group in
  // either direction. Descriptor/LSU legality bounds EMUL instead of refusing
  // all wider-memory operands.
`ifdef MOSAIC_CORE_MUTANT_VEC_EEW_EQUAL
  // NEGATIVE CONTROL: EEW is required to equal vtype.SEW again, so a legal
  // narrow load (vle8.v under SEW=32) traps as an illegal instruction.
  assign vec_eew_illegal = ((vec_pay_q.kind == 3'd2) || (vec_pay_q.kind == 3'd3)) &&
                           ({1'b0, vec_pay_q.eew_sew} != ({1'b0, vec_vtype[5:3]} + 4'd3));
`else
  assign vec_eew_illegal = ((vec_pay_q.kind == 3'd2) || (vec_pay_q.kind == 3'd3)) &&
                           (((vec_pay_q.lsu_mode == 4'd2) || (vec_pay_q.lsu_mode == 4'd5))
                              ? ((vec_pay_q.idx_sew < 3'd3) || (vec_pay_q.idx_sew > 3'd6))
                              : ((vec_pay_q.eew_sew < 3'd3) || (vec_pay_q.eew_sew > 3'd6)));
`endif
  assign vec_illegal_launch = vec_vset_vs_off || vec_eew_illegal ||
                              // A vector FP macro (kind 4: arithmetic,
                              // conversion, merge/splat and both scalar moves)
                              // additionally needs FP state in native RV64 mode;
                              // in Chimera unified FP/SIMD overlay mode, FP/SIMD
                              // resides in v0..v31 and is gated by VS alone.
                              (vec_fp_fs_off && !cvm_overlay_fp_vec_c && (vec_pay_q.kind == 3'd4)) ||
                              ((vec_pay_q.kind != 3'd0) && vec_desc_illegal);

  // Launch waits for the memory path to drain: the vector LSU drives the core's
  // one data port and must not overtake a store the queue is still draining.
  assign vec_launch = vec_at_head && (vec_state_q == VEC_IDLE) &&
                      !vec_wb_pending_q && !vec_done_q &&
                      !sys_head && !head_exc_trap && !irq_valid && !recovering &&
                      !redirect_valid && !cvm_smc_replay_pend_w &&
                      (!CORE_UVRF_EN || (!uv_wbq_nonempty_c && !uv_rmw_live_c)) &&
                      (!vec_is_mem || mem_path_idle) &&
                      vec_desc_alloc_ready;

  assign vec_is_mem      = (vec_pay_q.kind == 3'd2) || (vec_pay_q.kind == 3'd3);
  assign vec_launch_vset = vec_launch && (vec_pay_q.kind == 3'd0) &&
                           !vec_illegal_launch;
  assign vec_launch_unit = vec_launch && (vec_pay_q.kind != 3'd0) && !vec_illegal_launch;
  assign vec_vset_valid  = vec_launch_vset;
  assign vec_vset_kind   = vec_pay_q.vset_kind;
  assign vec_vset_rd     = vec_pay_q.vd;
  assign vec_vset_uimm   = vec_pay_q.vset_uimm;
  assign vec_vtypei      = vec_pay_q.vtypei;

  // A unit launch is a one-cycle strobe; dispatch holds the macro at the head
  // until it retires, so the strobe cannot be re-issued.
  assign vec_alu_exec_valid = vec_launch_unit && (vec_pay_q.kind == 3'd1);
  assign vec_fp_exec_valid  = vec_launch_unit && (vec_pay_q.kind == 3'd4);
  assign vec_lsu_exec_valid = vec_launch_unit && vec_is_mem;
  assign vec_rst_exec_valid = vec_launch_unit && vec_is_mem;
  assign vec_desc_alloc_valid = vec_launch_unit;
  assign vec_desc_release     = vec_macro_leave && vec_desc_valid;

  // The scalar operand of an arithmetic macro: x[rs1] for the .vx form, the
  // immediate for .vi, unused for .vv.
  assign vec_alu_scalar = vec_pay_q.scalar_from_imm ? vec_pay_q.imm : vec_src1_q;

  // The staged vset reads x[rs1]; the payload's vs1 is the same field.
  assign vec_pay_q_vs1 = vec_pay_q.vs1;

  // `vec_pay_q_vtype_dep` is "the descriptor must be legal for this macro to
  // execute": true for everything except vset and whole-register load/store.
  assign vec_pay_q_vtype_dep = (vec_pay_q.kind != 3'd0) && (vec_pay_q.op_class != 5'd15);

  assign vec_lsu_owns_vrf = vec_lsu_busy;

  // The completion the arbiter publishes on port 3.
  logic vec_pay_fmvfs;
  always_comb begin
    vec_wb_ev.id.hart      = CORE_HART_ID;
    vec_wb_ev.id.rob_index = vec_index_q;
    vec_wb_ev.id.rob_gen   = vec_gen_q;
    vec_wb_ev.id.uop_index = vec_uop_q;
    vec_wb_ev.dst.tag      = vec_dst_x0_q ? {CORE_TAG_W{1'b0}} : vec_dst_tag_q;
    vec_wb_ev.dst.gen      = {{(CORE_PGEN_W - CORE_IGEN_W){1'b0}}, vec_dst_gen_q};
    vec_wb_ev.dst.x0       = vec_dst_x0_q;
    // vset{i}vl{i} carries the new vl in the integer rd; vfmv.f.s carries the
    // NaN-boxed scalar the FP unit published on the pool's accumulator output
    // (slot 0 of the selected unit) into the FP register named by the vd field.
    // Every other vector macro's architectural result is a vector register,
    // which the engine wrote through the VRF.
    vec_pay_fmvfs = (vec_pay_q.kind == 3'd4) && (vec_pay_q.family == VECFP_MISC) &&
                    (vec_pay_q.op == 4'd4);
    vec_wb_ev.value_valid  = ((vec_pay_q.kind == 3'd0) || vec_pay_fmvfs) &&
                             !vec_dst_x0_q;
    vec_wb_ev.value        = (vec_pay_q.kind == 3'd0) ? vec_vset_rd_val
                                                      : vec_alu_acc;
    // A vector macro's exception is taken by the trap controller, not by the
    // writeback path: the instruction does not retire, and the trap carries a
    // `vstart` the writeback event has no field for. So the payload is empty
    // here, exactly as the system unit's is.
    vec_wb_ev.exc.valid    = 1'b0;
    vec_wb_ev.exc.cause    = {CORE_XLEN{1'b0}};
    vec_wb_ev.exc.tval     = {CORE_XLEN{1'b0}};
    vec_wb_ev.is_store     = 1'b0;
    vec_wb_ev.is_load      = 1'b0;
  end

  assign vec_wb_want  = vec_at_head && vec_done_q && !vec_wb_pending_q &&
                        !(CORE_UVRF_EN && uv_vbuf_dirty_c);

  // -------------------------------------------------------- trap resolution
  // A memory fault's cause is the access class the instruction performed; its
  // tval is the faulting element's own address, which the packetizer's element
  // index and the instruction's EEW name exactly (the packetizer issues one
  // request per element, so element k is at base + k*EEW/8 for the stride-0
  // form this integration wires).
  logic [63:0] vec_trap_cause_mem;
  logic [63:0] vec_trap_tval_mem;
  logic [63:0] vec_mem_rsp_va_q;
  logic        vec_bus_fault_va_valid_q;
  logic [63:0] vec_bus_fault_va_q;
  always_comb begin
    vec_trap_cause_mem = vec_lsu_we ? mosaic_pkg::EXC_STORE_ACCESS
                                    : mosaic_pkg::EXC_LOAD_ACCESS;
    case (vec_rst_trap_code)
      4'd1:    vec_trap_cause_mem = vec_lsu_we ? mosaic_pkg::EXC_STORE_PAGE
                                               : mosaic_pkg::EXC_LOAD_PAGE;
      4'd2:    vec_trap_cause_mem = vec_lsu_we ? mosaic_pkg::EXC_STORE_ACCESS
                                               : mosaic_pkg::EXC_LOAD_ACCESS;
      default: vec_trap_cause_mem = vec_lsu_we ? mosaic_pkg::EXC_STORE_ACCESS
                                               : mosaic_pkg::EXC_LOAD_ACCESS;
    endcase
    // Prefer exact captured element VA from TLB/PMP (`vec_fault_va_q`) or bus
    // response (`vec_bus_fault_va_q`) so strided/indexed/segment/mask/whole
    // faults all report the exact faulting byte address in mtval.
    vec_trap_tval_mem = vec_fault_va_valid_q
        ? vec_fault_va_q
        : (vec_bus_fault_va_valid_q
            ? vec_bus_fault_va_q
            : mosaic_pkg::pmm_data_addr(
                  vec_lsu_base + (64'(vec_w_rst_vstart) << (vec_pay_q.eew_sew - 3'd3)),
                  vec_pmm_i, vec_pmm_priv_c, pmm_virt_c));
  end

  // ---------------------------------------------------------- the FSM outputs
  logic vec_lsu_seen_busy_q;
  logic vec_lsu_finished;
  assign vec_lsu_finished = vec_lsu_seen_busy_q && !vec_rst_busy;
`ifdef MOSAIC_CORE_MUTANT_VEC_RETIRE_INCOMPLETE
  // NEGATIVE CONTROL: the engine calls every macro complete the cycle after it
  // is launched, so a vector instruction retires with its element progress
  // unfinished -- the units are still writing the VRF and the chain has accepted
  // no packets. CASE=vec.integrated's arith phase requires sixteen accepted
  // element completions and the architectural result; both fail.
  assign vec_unit_done = 1'b1;
`else
  assign vec_unit_done = (vec_pay_q.kind == 3'd4) ? vec_fp_done
                       : (vec_pay_q.kind == 3'd1) ? vec_alu_done
                                                  : vec_lsu_finished;
`endif

  assign vec_macro_leave = (vec_valid_q && rob_retire_ack[0] && vec_at_head) ||
                           redirect_valid;
  assign vec_q_enq_c     = !redirect_valid && !br_rec_fire_c && disp_sys_valid && sys_ins_ready_int && disp_sys_is_vec;
  assign vec_q_deq_c     = !redirect_valid && vec_valid_q && rob_retire_ack[0] && vec_at_head;
  assign lane_macro_insert_viq = CORE_VEC_VIQ
                                 ? (vec_q_enq_c && (vec_q_cnt_r == {VEC_Q_CNT_W{1'b0}}))
                                 : lane_macro_insert;
  assign lane_macro_leave_viq  = CORE_VEC_VIQ
                                 ? ((vec_q_deq_c && (vec_q_cnt_r == VEC_Q_CNT_W'(1)) && !vec_q_enq_c) ||
                                    (redirect_valid && vec_valid_q))
                                 : vec_macro_leave;

  // internal CSR writes: clear vstart when a non-vset macro completes (FOF vl
  // updates clear vstart via u_vec_cfg), and set vstart to the faulting element
  // ONLY when a memory macro takes a memory fault (never on illegal-insn trap,
  // which must preserve vstart unchanged per RVV 1.0).
  assign vec_vstart_clear = vec_wb_valid && (vec_pay_q.kind != 3'd0) && !vec_fof_vl_upd_c;
  assign vec_csr_internal = vec_vstart_clear ||
                            (vec_trap_take && vec_is_mem &&
                             (vec_trap_cause_q != mosaic_pkg::EXC_ILLEGAL_INSN));
  assign vec_csr_internal_addr  = 12'h008;
  assign vec_csr_internal_wdata = vec_trap_take ? {{(64-CORE_VEC_IDX_W){1'b0}}, vec_vstart_q}
                                                : 64'd0;

  assign vec_csr_valid = vec_csr_internal ? 1'b1
                       : (csr_is_vec && (sys_exec ||
                                         (sys_wb_valid && sys_csr_writes_q)));
  assign vec_csr_addr  = vec_csr_internal ? vec_csr_internal_addr : csr_addr;
  assign vec_csr_write = vec_csr_internal ? 1'b1
                                          : (sys_wb_valid && sys_csr_writes_q);
  assign vec_csr_wdata = vec_csr_internal ? vec_csr_internal_wdata : sys_src1_q;

  assign vec_trap_take = (vec_state_q == VEC_TRAP) && vec_at_head &&
                         !redirect_valid && !recovering &&
                         !(CORE_UVRF_EN && uv_vbuf_dirty_c);

  // ------------------------------------------------------- VIQ / single stage storage
  if (CORE_VEC_VIQ) begin : g_vec_viq
      logic [CORE_IDX_W-1:0]      vec_q_index_q   [0:VEC_Q_DEPTH-1];
      logic [CORE_RGEN_W-1:0]     vec_q_gen_q     [0:VEC_Q_DEPTH-1];
      logic [CORE_UOP_W-1:0]      vec_q_uop_q     [0:VEC_Q_DEPTH-1];
      mosaic_pkg::vec_payload_t   vec_q_pay_q     [0:VEC_Q_DEPTH-1];
      logic [CORE_XLEN-1:0]       vec_q_src1_q    [0:VEC_Q_DEPTH-1];
      logic [CORE_XLEN-1:0]       vec_q_src2_q    [0:VEC_Q_DEPTH-1];
      logic [CORE_TAG_W-1:0]      vec_q_dst_tag_q [0:VEC_Q_DEPTH-1];
      logic [CORE_IGEN_W-1:0]     vec_q_dst_gen_q [0:VEC_Q_DEPTH-1];
      logic                       vec_q_dst_x0_q  [0:VEC_Q_DEPTH-1];
      logic [VEC_Q_PTR_W-1:0]     vec_q_head_q, vec_q_tail_q;
      logic [VEC_Q_CNT_W-1:0]     vec_q_cnt_q;

      assign vec_valid_q   = (vec_q_cnt_q != {VEC_Q_CNT_W{1'b0}});
      assign vec_index_q   = vec_q_index_q[vec_q_head_q];
      assign vec_gen_q     = vec_q_gen_q[vec_q_head_q];
      assign vec_uop_q     = vec_q_uop_q[vec_q_head_q];
      assign vec_pay_q     = vec_q_pay_q[vec_q_head_q];
      assign vec_src1_q    = vec_q_src1_q[vec_q_head_q];
      assign vec_src2_q    = vec_q_src2_q[vec_q_head_q];
      assign vec_dst_tag_q = vec_q_dst_tag_q[vec_q_head_q];
      assign vec_dst_gen_q = vec_q_dst_gen_q[vec_q_head_q];
      assign vec_dst_x0_q  = vec_q_dst_x0_q[vec_q_head_q];
      assign vec_q_cnt_r   = vec_q_cnt_q;

      always_comb begin
        logic [VEC_Q_PTR_W-1:0] idx_v;
        idx_v           = '0;
        vec_q_has_mem_c = 1'b0;
        for (int unsigned k = 0; k < VEC_Q_DEPTH; k++) begin
          idx_v                = vec_q_head_q + VEC_Q_PTR_W'(k);
          vec_viq_live_c[k]    = (VEC_Q_CNT_W'(k) < vec_q_cnt_q);
          vec_viq_rob_idx_c[k] = vec_q_index_q[idx_v];
          if (VEC_Q_CNT_W'(k) < vec_q_cnt_q) begin
            if ((vec_q_pay_q[idx_v].kind == 3'd2) || (vec_q_pay_q[idx_v].kind == 3'd3)) begin
              vec_q_has_mem_c = 1'b1;
            end
          end
        end
      end

      always_ff @(posedge clk) begin
        if (rst) begin
          vec_q_head_q   <= {VEC_Q_PTR_W{1'b0}};
          vec_q_tail_q   <= {VEC_Q_PTR_W{1'b0}};
          vec_q_cnt_q    <= {VEC_Q_CNT_W{1'b0}};
          vec_macro_ctr  <= 32'd0;
          vec_retire_ctr <= 32'd0;
          for (int unsigned k = 0; k < VEC_Q_DEPTH; k++) begin
            vec_q_index_q[k]   <= {CORE_IDX_W{1'b0}};
            vec_q_gen_q[k]     <= {CORE_RGEN_W{1'b0}};
            vec_q_uop_q[k]     <= {CORE_UOP_W{1'b0}};
            vec_q_pay_q[k]     <= '0;
            vec_q_src1_q[k]    <= {CORE_XLEN{1'b0}};
            vec_q_src2_q[k]    <= {CORE_XLEN{1'b0}};
            vec_q_dst_tag_q[k] <= {CORE_TAG_W{1'b0}};
            vec_q_dst_gen_q[k] <= {CORE_IGEN_W{1'b0}};
            vec_q_dst_x0_q[k]  <= 1'b1;
          end
        end else if (redirect_valid) begin
          vec_q_head_q <= {VEC_Q_PTR_W{1'b0}};
          vec_q_tail_q <= {VEC_Q_PTR_W{1'b0}};
          vec_q_cnt_q  <= {VEC_Q_CNT_W{1'b0}};
        end else begin
          if (vec_q_deq_c) begin
            vec_q_head_q   <= vec_q_head_q + VEC_Q_PTR_W'(1);
            vec_retire_ctr <= vec_retire_ctr + 32'd1;
          end
          if (vec_q_enq_c) begin
            vec_q_index_q[vec_q_tail_q]   <= disp_sys_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
            vec_q_gen_q[vec_q_tail_q]     <= disp_sys_id[CORE_UOP_W +: CORE_RGEN_W];
            vec_q_uop_q[vec_q_tail_q]     <= disp_sys_id[CORE_UOP_W-1:0];
            vec_q_pay_q[vec_q_tail_q]     <= disp_sys_vec;
            vec_q_src1_q[vec_q_tail_q]    <= disp_sys_src1_val;
            vec_q_src2_q[vec_q_tail_q]    <= disp_sys_src2_val;
            vec_q_dst_tag_q[vec_q_tail_q] <= disp_sys_dst_tag;
            vec_q_dst_gen_q[vec_q_tail_q] <= disp_sys_dst_gen;
            vec_q_dst_x0_q[vec_q_tail_q]  <= disp_sys_dst_x0;
            vec_q_tail_q                  <= vec_q_tail_q + VEC_Q_PTR_W'(1);
            vec_macro_ctr                 <= vec_macro_ctr + 32'd1;
          end
          vec_q_cnt_q <= vec_q_cnt_q + VEC_Q_CNT_W'(vec_q_enq_c) - VEC_Q_CNT_W'(vec_q_deq_c);
        end
      end
    end else begin : g_vec_single
      assign vec_q_has_mem_c = 1'b0;
      assign vec_q_cnt_r     = {{(VEC_Q_CNT_W-1){1'b0}}, vec_valid_q};
      for (genvar k = 0; k < VEC_Q_DEPTH; k++) begin : g_vec_viq_zero
        assign vec_viq_live_c[k]    = 1'b0;
        assign vec_viq_rob_idx_c[k] = {CORE_IDX_W{1'b0}};
      end
      always_ff @(posedge clk) begin
        if (rst) begin
          vec_valid_q    <= 1'b0;
          vec_index_q    <= {CORE_IDX_W{1'b0}};
          vec_gen_q      <= {CORE_RGEN_W{1'b0}};
          vec_uop_q      <= {CORE_UOP_W{1'b0}};
          vec_pay_q      <= '0;
          vec_src1_q     <= {CORE_XLEN{1'b0}};
          vec_src2_q     <= {CORE_XLEN{1'b0}};
          vec_dst_tag_q  <= {CORE_TAG_W{1'b0}};
          vec_dst_gen_q  <= {CORE_IGEN_W{1'b0}};
          vec_dst_x0_q   <= 1'b1;
          vec_macro_ctr  <= 32'd0;
          vec_retire_ctr <= 32'd0;
        end else if (redirect_valid) begin
          vec_valid_q <= 1'b0;
        end else begin
          if (vec_valid_q && rob_retire_ack[0] && vec_at_head) begin
            vec_valid_q    <= 1'b0;
            vec_retire_ctr <= vec_retire_ctr + 32'd1;
          end
          if (disp_sys_valid && sys_ins_ready_int && disp_sys_is_vec) begin
            vec_valid_q    <= 1'b1;
            vec_index_q    <= disp_sys_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
            vec_gen_q      <= disp_sys_id[CORE_UOP_W +: CORE_RGEN_W];
            vec_uop_q      <= disp_sys_id[CORE_UOP_W-1:0];
            vec_pay_q      <= disp_sys_vec;
            vec_src1_q     <= disp_sys_src1_val;
            vec_src2_q     <= disp_sys_src2_val;
            vec_dst_tag_q  <= disp_sys_dst_tag;
            vec_dst_gen_q  <= disp_sys_dst_gen;
            vec_dst_x0_q   <= disp_sys_dst_x0;
            vec_macro_ctr  <= vec_macro_ctr + 32'd1;
          end
        end
      end
    end

  // ------------------------------------------------------- the FSM registers
  always_ff @(posedge clk) begin
    if (rst) begin
      vec_state_q        <= VEC_IDLE;
      vec_done_q         <= 1'b0;
      vec_wb_pending_q   <= 1'b0;
      vec_trap_cause_q   <= {CORE_XLEN{1'b0}};
      vec_trap_tval_q    <= {CORE_XLEN{1'b0}};
      vec_vstart_q       <= '0;
      vec_lsu_seen_busy_q<= 1'b0;
      vec_trap_ctr       <= 32'd0;
      vec_fault_ctr      <= 32'd0;
    end else begin
      if (vec_valid_q && (vec_state_q == VEC_RUN)) begin
        if (vec_lsu_owns_vrf) vec_lsu_seen_busy_q <= 1'b1;
      end
      if (vec_launch_unit) vec_lsu_seen_busy_q <= 1'b0;

      if (redirect_valid) begin
        vec_state_q        <= VEC_IDLE;
        vec_done_q         <= 1'b0;
        vec_wb_pending_q   <= 1'b0;
        vec_lsu_seen_busy_q<= 1'b0;
      end else begin
        if (vec_valid_q && rob_retire_ack[0] && vec_at_head) begin
          vec_state_q        <= VEC_IDLE;
          vec_done_q         <= 1'b0;
          vec_wb_pending_q   <= 1'b0;
          vec_lsu_seen_busy_q<= 1'b0;
        end else if (!CORE_VEC_VIQ && disp_sys_valid && sys_ins_ready_int && disp_sys_is_vec) begin
          vec_state_q        <= VEC_IDLE;
          vec_done_q         <= 1'b0;
          vec_wb_pending_q   <= 1'b0;
          vec_lsu_seen_busy_q<= 1'b0;
        end

        case (vec_state_q)
          VEC_IDLE: begin
            if (vec_launch) begin
              if (vec_launch_vset) begin
                // vset commits this cycle (its registers update at the edge);
                // its completion is offered next cycle.
                vec_done_q  <= 1'b1;
                vec_state_q <= VEC_DONE;
              end else if (vec_illegal_launch) begin
                vec_trap_cause_q  <= mosaic_pkg::EXC_ILLEGAL_INSN;
                vec_trap_tval_q   <= {CORE_XLEN{1'b0}};
                vec_state_q       <= VEC_TRAP;
              end else begin
                vec_state_q <= VEC_RUN;
              end
            end
          end
          VEC_RUN: begin
            if (vec_unit_done) begin
              if (vec_rst_trap && vec_is_mem) begin
                vec_trap_cause_q <= vec_trap_cause_mem;
                vec_trap_tval_q  <= vec_trap_tval_mem;
                vec_vstart_q     <= vec_w_rst_vstart;
                vec_fault_ctr    <= vec_fault_ctr + 32'd1;
                vec_state_q      <= VEC_TRAP;
              end else if (vec_unit_illegal) begin
`ifdef MOSAIC_CORE_MUTANT_VEC_ILLEGAL_AS_FAULT
                // NEGATIVE CONTROL: the refused vector instruction is reported
                // as a resumable element fault at its own `vstart` instead of an
                // illegal instruction. CASE=vec.mask_prefix_at_core's vstart
                // phase requires mcause=2 (illegal) and no element report, so
                // this routing defect is caught at that check.
                vec_trap_cause_q <= mosaic_pkg::EXC_LOAD_ACCESS;
                vec_trap_tval_q  <= {CORE_XLEN{1'b0}};
                vec_vstart_q     <= vec_vstart[CORE_VEC_IDX_W-1:0];
                vec_state_q      <= VEC_TRAP;
`else
                vec_trap_cause_q <= mosaic_pkg::EXC_ILLEGAL_INSN;
                vec_trap_tval_q  <= {CORE_XLEN{1'b0}};
                vec_state_q      <= VEC_TRAP;
`endif
              end else begin
                vec_done_q  <= 1'b1;
                vec_state_q <= VEC_DONE;
              end
            end
          end
          VEC_DONE: begin
            if (vec_wb_valid) vec_wb_pending_q <= 1'b1;
          end
          VEC_TRAP: begin
            if (vec_trap_take) vec_trap_ctr <= vec_trap_ctr + 32'd1;
          end
          default: vec_state_q <= VEC_IDLE;
        endcase
      end
    end
  end

  assign vec_unit_illegal = (vec_pay_q.kind == 3'd4) ? vec_fp_illegal
                          : (vec_pay_q.kind == 3'd1) ? vec_alu_illegal
                                                     : vec_rst_illegal;

  // The engine's element counter: every element completion the chain validated.
  always_ff @(posedge clk) begin
    if (rst) begin
      vec_elem_ctr <= 32'd0;
    end else begin
      vec_elem_ctr <= vec_elem_ctr + 32'($countones(vec_chain_accept_valid));
    end
  end

  // ==========================================================================
  // 7c. The lane broker (I-059)
  // ==========================================================================
  // The vector engine's lane quota is a throughput knob, so a change to it is
  // safe exactly at a vector instruction boundary after the macro in flight has
  // drained. `mosaic_lane_broker` owns that transition by instantiating the
  // I-031 ownership FSM and binding its three settle classes to the engine's
  // three obligations: a staged macro (`uop`), a launched macro's element work
  // (`res`), and an uncollected macro completion (`crd`).
  //
  // The broker's `o_stop_admit` gates new macro *admission* in
  // `sys_ins_ready_int` below; a macro already staged is never stopped, because
  // it is the macro the drain is waiting for.
  assign lane_macro_insert = disp_sys_valid && sys_ins_ready_int && disp_sys_is_vec;

  // The completion that a writeback is owed for: the vset path sets `vec_done_q`
  // on its launch cycle, the unit path when the unit reports done without a trap
  // or an illegal.
  assign lane_wb_new = ((vec_state_q == VEC_IDLE) && vec_launch_vset) ||
                       ((vec_state_q == VEC_RUN) && vec_unit_done &&
                        !vec_rst_trap && !vec_unit_illegal);

  // The engine's own statement that its lane state for the old quota is
  // quiesced: no staged macro, no pending writeback, nothing running. The FSM
  // will not publish without it, so a quota is never committed over live state.
  assign lane_ack = (vec_state_q == VEC_IDLE) && !vec_valid_q && !vec_wb_pending_q;

  mosaic_lane_broker #(
      // I-084: the out-of-reset share, named here so the number the
      // equal-resource comparison reads (`o_lane_quota_reset`) is the number the
      // broker starts at.
      .QUOTA_RESET (CORE_LANE_QUOTA_MAX),
      .LANES_MAX   (CORE_VEC_SLOTS)
  ) u_lane_broker (
      .clk             (clk),
      .rst             (rst),
      .req_valid_i     (lane_quota_req_i),
      .req_quota_i     (lane_quota_val_i),
      .macro_live_i    (lane_macro_live),
      .macro_new_i     (lane_macro_insert_viq),
      .macro_done_i    (lane_macro_leave_viq),
      .elem_new_i      (vec_launch_unit),
      .elem_done_i     (vec_unit_done),
      .wb_new_i        (lane_wb_new),
      .wb_done_i       (vec_wb_valid),
      .ack_i           (lane_ack),
      .o_quota         (lane_quota),
      .o_req_quota     (lane_req_quota),
      .o_stop_admit    (lane_stop_admit),
      .o_busy          (lane_busy),
      .o_gen           (lane_gen),
      .o_publish_ctr   (lane_publish_ctr),
      .o_ack_req_ctr   (lane_ack_req_ctr),
      .o_ack_ctr       (lane_ack_ctr),
      .o_req_mid_macro_ctr (lane_req_mid_macro_ctr),
      .o_pub_mid_macro_ctr (lane_pub_mid_macro_ctr),
      .o_abort_ctr     (lane_abort_ctr),
      .o_quota_max     (lane_quota_max),
      .o_quota_reset   (lane_quota_reset)
  );

  // The per-macro lane plan: the quota in force when the macro *launched*. It is
  // a snapshot, not a live value, and that is the whole mechanism -- a lane that
  // goes away after the launch cannot change which elements the running macro
  // owns, so no element is discarded. The plan also names the lane each element
  // completion is attributed to.
  always_ff @(posedge clk) begin
    if (rst) lane_plan_quota_q <= CORE_LANE_QUOTA_MAX;
    else if (vec_launch_unit) lane_plan_quota_q <= lane_quota;
  end

  // Physical accepted producer packets, not synthetic index-modulo attribution.
  // Unconfigured slices remain zero in the fixed-width evidence interface.
  logic [255:0] lane_elem_ctr_q;
  always_ff @(posedge clk) begin
    if (rst) begin
      lane_elem_ctr_q <= 256'd0;
    end else begin
      for (int lane = 0; lane < CORE_VEC_SLOTS; lane++) begin
        if ((lane < 8) && vec_desc_elem_done_valid[lane])
          lane_elem_ctr_q[32*lane +: 32] <= lane_elem_ctr_q[32*lane +: 32] + 32'd1;
      end
    end
  end
  assign o_lane_elem_ctr = lane_elem_ctr_q;

  assign o_lane_quota        = lane_quota;
  assign o_lane_req_quota    = lane_req_quota;
  assign o_lane_gen          = lane_gen;
  assign o_lane_busy         = lane_busy;
  assign o_lane_stop_admit   = lane_stop_admit;
  assign o_lane_macro_live   = lane_macro_live;
  assign lane_macro_live     = vec_valid_q;
  assign o_lane_publish_ctr  = lane_publish_ctr;
  assign o_lane_ack_req_ctr  = lane_ack_req_ctr;
  assign o_lane_ack_ctr      = lane_ack_ctr;
  assign o_lane_req_mid_macro_ctr = lane_req_mid_macro_ctr;
  assign o_lane_pub_mid_macro_ctr = lane_pub_mid_macro_ctr;
  assign o_lane_abort_ctr    = lane_abort_ctr;
  // I-084 evidence. `o_vec_lsu_merge_ctr` is the coalescer's own transaction
  // reduction (the elements it removed from the request stream); the rest are
  // the elaboration's resource counts, single-sourced from the localparams
  // above and the broker's own budget ports.
  assign o_vec_lsu_merge_ctr      = vec_lsu_merge_ctr;
  assign o_lane_quota_max         = lane_quota_max;
  assign o_lane_quota_reset       = lane_quota_reset;

  // The vector-state write predicate for mstatus.VS. It is recorded per ROB slot
  // at allocation (like the FP FS predicate) and read when that slot retires, so
  // a vector macro a redirect discards never dirties VS.
  // Clock-only unreset per-ROB vector-state payload (written unconditionally on
  // ROB allocation and read strictly on live `rob_retire_ack[0]`, matching
  // `fp_state_wr_mem`; eliminates CORE_ROB_N reset/partial-flush write ports).
  logic [CORE_ROB_N-1:0] vec_state_wr_mem;
  always_ff @(posedge clk) begin : vec_state_wr_pay_ff
    for (int lane = 0; lane < CORE_ALLOC_N; lane++) begin
      if (desc_wr_valid[lane]) begin
        vec_state_wr_mem[desc_wr_index[lane]] <= dbuf_ctl[lane].is_vec &&
                                                 (dbuf_ctl[lane].vec_kind != 3'd3);
      end
    end
  end
  assign vec_vs_dirty = (rob_retire_ack[0] && vec_state_wr_mem[rob_head_index[0]]) ||
                        (CORE_UVRF_EN && cvm_overlay_fp_vec_c && fp_ret_wr_any_c);

  // -------- the vector engine's memory response return path (elem/field echo)
  // The packetizer identifies a response by the element and field of the
  // request it answers. The core's data port serves one accepted request at a
  // time, so the request currently outstanding is exactly the one the latch
  // holds; the fault flag and its class come from the reply itself.
  logic [2:0]  vec_req_first_lane_c;
  logic [63:0] vec_req_elem_va_c;
  always_comb begin
    vec_req_first_lane_c = 3'd0;
    for (int b = 7; b >= 0; b--) begin
      if (vec_mem_req_wmask[b]) vec_req_first_lane_c = 3'(b);
    end
    vec_req_elem_va_c = {vec_lsu_mreq_va[63:3], vec_req_first_lane_c};
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      vec_w_mem_rsp_elem_q     <= '0;
      vec_w_xl_req_elem_q      <= '0;
      vec_mem_rsp_field_q      <= 4'd0;
      vec_mem_rsp_va_q         <= 64'd0;
      vec_bus_fault_va_valid_q <= 1'b0;
      vec_bus_fault_va_q       <= 64'd0;
    end else begin
      if (vec_launch_unit) begin
        vec_bus_fault_va_valid_q <= 1'b0;
      end
      if (vec_lsu_mreq_valid && !vec_xl_fault_rsp_q) begin
        vec_w_xl_req_elem_q <= vec_w_mem_req_elem;
      end
      if (vec_mem_req_valid && vec_mem_req_ready) begin
        vec_w_mem_rsp_elem_q <= vec_w_mem_req_elem;
        vec_mem_rsp_field_q  <= vec_mem_req_field;
        vec_mem_rsp_va_q     <= vec_req_elem_va_c;
      end
      if (vec_mem_rsp_fault && !vec_bus_fault_va_valid_q) begin
        vec_bus_fault_va_valid_q <= 1'b1;
        vec_bus_fault_va_q       <= vec_mem_rsp_va_q;
      end
    end
  end

  assign vec_mem_rsp_fault = vec_mem_rsp_valid && vec_mem_rsp_fault_raw;
  // The packetizer's fault classes: 1 page fault, 2 access fault. This
  // integration has no translation on the vector path (the profile is bare at
  // reset and the report says so), so a refused access is an access fault.
  assign vec_mem_rsp_code  = vec_mem_rsp_fault ? 4'd2 : 4'd0;

    end else begin : g_no_vec_engine
      // Scalar-only build (VEC_ENABLE == 0): tie off all vector engine outputs,
      // counters, and memory/WB/trap/CSR hooks cleanly; RVV opcodes are refused
      // at decode and vector CSR accesses trap via vec_csr_illegal = 1'b1.
      assign uv_rd1_valid_c            = 1'b0;
      assign uv_rd1_tag_c              = {CORE_UVRF_TAG_W{1'b0}};
      assign uv_wb1_valid_c            = 1'b0;
      assign uv_wb1_tag_c              = {CORE_UVRF_TAG_W{1'b0}};
      assign uv_wb1_data_c             = {CORE_VEC_VLEN{1'b0}};
      assign uv_vbuf_dirty_c           = 1'b0;
      assign vec_w_alu_elems           = '0;
      assign vec_valid_q               = 1'b0;
      assign vec_lsu_mreq_valid        = 1'b0;
      assign vec_lsu_mreq_va           = 64'd0;
      assign vec_index_q               = {CORE_IDX_W{1'b0}};
      assign vec_at_head               = 1'b0;
      assign vec_block                 = 1'b0;
      assign vec_state_q               = VEC_IDLE;
      assign vec_trap_cause_q          = 64'd0;
      assign vec_trap_tval_q           = 64'd0;
      assign vec_trap_take             = 1'b0;
      assign vec_wb_want               = 1'b0;
      assign vec_wb_ev                 = '0;
      assign vec_q_has_mem_c           = 1'b0;
      assign vec_q_cnt_r               = {VEC_Q_CNT_W{1'b0}};
      assign vec_viq_live_c            = {VEC_Q_DEPTH{1'b0}};
      for (genvar vk = 0; vk < VEC_Q_DEPTH; vk++) begin : g_no_vec_viq_idx
        assign vec_viq_rob_idx_c[vk]   = {CORE_IDX_W{1'b0}};
      end

      assign vec_vtype                 = 64'd0;
      assign vec_vl                    = 64'd0;
      assign vec_vstart                = 64'd0;
      assign vec_vcsr                  = 64'd0;
      assign vec_vlenb                 = 64'd0;
      assign vec_vlmax                 = 64'd0;
      assign vec_vill                  = 1'b1;
      assign vec_cfg_gen               = 16'd0;
      assign vec_csr_ready             = 1'b1;
      assign vec_csr_illegal           = 1'b1;
      assign vec_csr_addr              = 12'd0;
      assign vec_csr_rdata             = 64'd0;
      assign vec_csr_commit            = 1'b0;

      assign vec_desc_vtype_legal      = 1'b0;
      assign vec_desc_cfg_legal        = 1'b0;
      assign vec_desc_reason           = 4'd0;
      assign vec_desc_sew_log2         = 3'd0;
      assign vec_desc_lmul_exp         = 4'sd0;
      assign vec_desc_elem_count       = 8'd0;
      assign vec_desc_rob_index        = {CORE_IDX_W{1'b0}};
      assign vec_desc_rob_gen          = {CORE_RGEN_W{1'b0}};
      assign vec_desc_uop_index        = {CORE_UOP_W{1'b0}};
      assign vec_desc_vl               = 8'd0;
      assign vec_desc_vstart           = 7'd0;
      assign vec_desc_vd_out           = 5'd0;
      assign vec_desc_elems_done       = 8'd0;
      assign vec_desc_fault_valid_out  = 1'b0;
      assign vec_desc_fault_elem_out   = 7'd0;
      assign vec_desc_fault_code_out   = 4'd0;
      assign vec_desc_accepting        = 1'b0;
      assign vec_desc_rob_entries_used = 8'd0;
      assign vec_desc_alloc_ctr        = 16'd0;
      assign vec_desc_release_ctr      = 16'd0;

      assign vec_alu_sat               = 1'b0;
      assign vec_alu_elems             = 8'd0;
      assign vec_alu_cur               = 8'd0;
      assign vec_alu_acc               = 64'd0;
      assign vec_alu_trace_elem        = 8'd0;
      assign vec_alu_src_rd_ctr        = 32'd0;

      assign vec_lsu_req_ctr           = 32'd0;
      assign vec_lsu_merge_ctr         = 32'd0;

      assign vec_rst_vl_write          = 1'b0;
      assign vec_rst_vl_new            = 8'd0;
      assign vec_rst_fof_trim          = 1'b0;
      assign vec_rst_complete          = 1'b0;
      assign vec_rst_retire_ok         = 1'b0;
      assign vec_rst_restart_ready     = 1'b0;
      assign vec_rst_restart_vstart    = 7'd0;
      assign vec_rst_elems_committed   = 8'd0;
      assign vec_rst_prefix_agree      = 1'b0;

      assign vec_chain_p_alloc_ready   = 1'b0;
      assign vec_chain_p_wr_accept     = {CORE_VEC_SLOTS{1'b0}};
      assign vec_chain_valid           = 1'b0;
      assign vec_chain_gen             = {CORE_RGEN_W{1'b0}};
      assign vec_chain_vd              = 5'd0;
      assign vec_chain_done            = 1'b0;
      assign vec_chain_fault           = 1'b0;
      assign vec_chain_fault_elem      = 7'd0;
      assign vec_chain_pkt_accept_ctr  = 16'd0;
      assign vec_chain_pkt_refuse_ctr  = 16'd0;

      assign vec_fp_commit_flags       = 5'd0;
      assign vec_fp_commit             = 1'b0;
      assign vec_vrf_rd_gnt_ctr        = 32'd0;
      assign vec_vrf_wr_gnt_ctr        = 32'd0;
      assign vec_vrf_rd_bad_ctr        = 32'd0;
      assign vec_vrf_rows              = 32'd0;
      assign vec_vrf_banks             = 32'd0;

      assign vec_macro_ctr             = 32'd0;
      assign vec_elem_ctr              = 32'd0;
      assign vec_trap_ctr              = 32'd0;
      assign vec_retire_ctr            = 32'd0;
      assign vec_fault_ctr             = 32'd0;

      assign vec_mem_req_wdata         = 64'd0;
      assign vec_mem_req_wmask         = 8'd0;
      assign vec_mem_req_we            = 1'b0;
      assign vec_mem_req_size          = 4'd0;
      assign vec_mem_req_elem          = 7'd0;
      assign vec_mem_req_field         = 4'd0;

      assign lane_quota                = 5'd0;
      assign lane_req_quota            = 5'd0;
      assign lane_gen                  = 8'd0;
      assign lane_busy                 = 1'b0;
      assign lane_stop_admit           = 1'b0;
      assign lane_macro_live           = 1'b0;
      assign lane_publish_ctr          = 32'd0;
      assign lane_ack_req_ctr          = 32'd0;
      assign lane_ack_ctr              = 32'd0;
      assign lane_req_mid_macro_ctr    = 32'd0;
      assign lane_pub_mid_macro_ctr    = 32'd0;
      assign lane_abort_ctr            = 32'd0;
      assign lane_quota_max            = 5'd0;
      assign lane_quota_reset          = 5'd0;

      assign o_lane_elem_ctr           = 256'd0;
      assign o_lane_quota              = 5'd0;
      assign o_lane_req_quota          = 5'd0;
      assign o_lane_gen                = 8'd0;
      assign o_lane_busy               = 1'b0;
      assign o_lane_stop_admit         = 1'b0;
      assign o_lane_macro_live         = 1'b0;
      assign o_lane_publish_ctr        = 32'd0;
      assign o_lane_ack_req_ctr        = 32'd0;
      assign o_lane_ack_ctr            = 32'd0;
      assign o_lane_req_mid_macro_ctr  = 32'd0;
      assign o_lane_pub_mid_macro_ctr  = 32'd0;
      assign o_lane_abort_ctr          = 32'd0;
      assign o_vec_lsu_merge_ctr       = 32'd0;
      assign o_lane_quota_max          = 5'd0;
      assign o_lane_quota_reset        = 5'd0;

      assign vec_vs_dirty              = 1'b0;
    end
  endgenerate

  // ---------------------------------------------------- the core's CSR read
`ifdef MOSAIC_LANE_MUTANT_VLEN_LEAK
  // NEGATIVE CONTROL (same defect as the export above, on the path software
  // actually reads): a `csrr vlenb` returns 16 + quota.
  assign csr_rdata_final = (vec_csr_addr == 12'hC22)
                         ? (vec_csr_rdata + {59'd0, lane_quota})
                         : (csr_is_vec ? vec_csr_rdata
                            : (csr_is_fe_pol ? {32'd0, fe_policy_eff_c} : csr_rdata));
`else
  assign csr_rdata_final = csr_is_vec ? vec_csr_rdata
                         : (csr_is_fe_pol ? {32'd0, fe_policy_eff_c} : csr_rdata);
`endif



  /* verilator lint_on PINCONNECTEMPTY */
  /* verilator lint_on UNUSEDPARAM */
endmodule : mosaic_core_vec_subsys

`default_nettype wire
