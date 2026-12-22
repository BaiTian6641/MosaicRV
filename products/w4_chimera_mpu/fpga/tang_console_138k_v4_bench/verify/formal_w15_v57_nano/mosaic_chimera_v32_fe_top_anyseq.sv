// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// verify/formal_w15_v57_nano/mosaic_chimera_v32_fe_top_anyseq.sv
// Symbolic (* anyseq *) abstraction of `mosaic_chimera_v32_fe_top` for
// universal wrapper-level proofs on `mcu_chimera_v32_nano_wrap`:
//   - Proves hard FP64_INSNS == 0 and e8/e9 Bank-0/Bank-1 isolation over ALL
//     2^112 possible frontend uops (and Nano UOC uops) without assumptions!
//   - Proves exact 67-bit signed/unsigned I08 bounds guard equivalence!
//   - Proves warm clock-gate retention and PMU invariants by k-induction!
// ============================================================================

`resetall
`default_nettype none

module mosaic_chimera_v32_fe_top
  import mosaic_chimera_v32_pkg::*;
#(
    parameter bit          PROFILE_NANO = 1'b0,
    parameter int unsigned LANES        = PROFILE_NANO ? 1 : 4,
    parameter int unsigned OUT_W        = PROFILE_NANO ? 2 : 4,
    parameter int unsigned Q_DEPTH      = (OUT_W >= 8) ? 16 : (PROFILE_NANO ? 4 : 8),
    parameter int unsigned BNDRY_LINES  = PROFILE_NANO ? 0 : 1024,
    parameter int unsigned LUT_MAPS     = PROFILE_NANO ? 2 : 4,
    parameter int unsigned CAM_ENTRIES  = PROFILE_NANO ? 32 : 64,
    parameter int unsigned TPL_DEPTH    = PROFILE_NANO ? 512 : 2048,
    parameter int unsigned HOOK_ENTRIES = PROFILE_NANO ? 16 : 32,
    parameter int unsigned K_TOS        = PROFILE_NANO ? 4 : 8,
    parameter int unsigned IC_ENTRIES   = PROFILE_NANO ? 16 : 64,
    parameter int unsigned IC_WAYS      = PROFILE_NANO ? 2 : 4,
    parameter bit          IC_EN_HW     = 1'b1,
    parameter int unsigned NANO_UOC_KB  = 0,
    parameter logic [31:0] HW_CAP_MASK  = PROFILE_NANO ? V32_CAP_MASK_NANO : V32_CAP_MASK_OMNI,
    localparam int unsigned OUT_CNT_W   = $clog2(OUT_W + 1),
    localparam int unsigned LINE_IDX_W  = (BNDRY_LINES <= 1) ? 1 : $clog2(BNDRY_LINES),
    localparam int unsigned HOOK_IDX_W  = (HOOK_ENTRIES <= 1) ? 1 : $clog2(HOOK_ENTRIES),
    localparam int unsigned TPL_ADDR_W  = (TPL_DEPTH <= 1) ? 1 : $clog2(TPL_DEPTH)
) (
    input  logic                            clk_i,
    input  logic                            rst_n_i,
    input  logic                            flush_i,
    input  logic [1:0]                      priv_cur_i            = V32_PRIV_M,
    input  logic [7:0]                      asid_i                = 8'd0,
    input  logic [7:0]                      vmid_i                = 8'd0,
    input  logic [63:0]                     csr_chim_mode_i       = 64'd0,
    input  logic [63:0]                     csr_sp_lo_bound_i     = 64'd0,
    input  logic [63:0]                     csr_sp_hi_bound_i     = 64'd0,
    input  logic [63:0]                     csr_vm_ctx_i          = 64'd0,
    input  logic [63:0]                     csr_helper_base_i     = 64'd0,
    input  logic                            csr_helper_base_we_i  = 1'b0,
    input  logic                            csr_ustate_we_i       = 1'b0,
    input  logic [63:0]                     csr_ustate_wdata_i    = 64'd0,
    output logic [63:0]                     csr_ustate_o,
    input  logic                            csr_ic_fill_we_i      = 1'b0,
    input  logic [63:0]                     csr_ic_fill_data_i    = 64'd0,
    input  logic                            csr_ic_inv_i          = 1'b0,
    input  logic [63:0]                     guest_sp_val_i        = 64'd0,
    input  logic                            guest_sp_sync_we_i    = 1'b0,
    input  logic                            d3_fuse_en_i          = 1'b1,
    input  logic                            ckpt_save_i           = 1'b0,
    input  logic [1:0]                      ckpt_save_id_i        = 2'd0,
    input  logic                            ckpt_restore_i        = 1'b0,
    input  logic [1:0]                      ckpt_restore_id_i     = 2'd0,
    input  logic                            macro_inflight_i      = 1'b0,
    input  logic                            cfg_valid_i           = 1'b0,
    input  logic [4:0]                      cfg_op_i              = 5'd0,
    input  logic [10:0]                     cfg_idx_i             = 11'd0,
    input  logic [63:0]                     cfg_data_i            = 64'd0,
    output logic                            cfg_ready_o,
    output logic                            cfg_reject_o,
    input  logic                            xcmd_valid_i          = 1'b0,
    input  logic [2:0]                      xcmd_op_i             = 3'd0,
    input  logic [63:0]                     xcmd_arg_i            = 64'd0,
    output logic                            xcmd_ready_o,
    output logic                            xcmd_ok_o,
    output logic                            xcmd_reject_o,
    output logic [7:0]                      xcmd_fault_code_o,
    output logic [2:0]                      pack_state_o,
    output logic                            pack_ready_o,
    output logic                            patch_locked_o,
    output logic                            crc_ok_o,
    output logic [31:0]                     crc32c_live_o,
    output logic [7:0]                      active_pack_id_o,
    output logic [7:0]                      patch_epoch_o,
    output logic                            uoc_inv_pulse_o,
    output logic                            tpl_rewritten_fp64_o,
    input  logic [LANES-1:0]                s0_valid_i            = '0,
    input  logic [LANES-1:0][31:0]          s0_insn_i             = '0,
    input  logic [LANES-1:0][63:0]          s0_pc_i               = '0,
    input  logic [1:0]                      s0_priv_i             = V32_PRIV_U,
    output logic [LANES-1:0]                s0_hook_hit_o,
    output logic [LANES-1:0][1:0]           s0_hook_action_o,
    output logic [LANES-1:0]                s0_suppress_d3_o,
    output logic [LANES-1:0][1:0]           s0_exec_priv_o,
    output logic                            s0_milli_trap_o,
    output logic [63:0]                     s0_milli_pc_o,
    output logic [1:0]                      s0_milli_priv_o,
    output logic                            hook_seq_active_o,
    output logic [3:0]                      hook_seq_upc_o,
    output logic                            hook_seq_preempt_ack_o,
    output logic                            hook_seq_base_wb_en_o,
    input  logic                            irq_pend_i            = 1'b0,
    input  logic                            fault_pend_i          = 1'b0,
    input  logic                            trap_ret_i            = 1'b0,
    input  logic                            gc_safepoint_req_i    = 1'b0,
    input  logic                            wdt_quota_en_i        = 1'b0,
    input  logic                            wdt_reload_we_i       = 1'b0,
    input  logic [15:0]                     wdt_reload_val_i      = 16'd0,
    output logic                            safepoint_pend_o,
    output logic                            safepoint_fire_o,
    input  logic                            bp_refill_valid_i     = 1'b0,
    input  logic [1:0]                      bp_refill_beat_i      = 2'd0,
    input  logic [LINE_IDX_W-1:0]           bp_refill_line_idx_i  = '0,
    input  logic [127:0]                    bp_refill_data_i      = 128'd0,
    input  logic                            bp_smc_inv_valid_i    = 1'b0,
    input  logic [LINE_IDX_W-1:0]           bp_smc_inv_line_idx_i = '0,
    input  logic                            bp_br_tgt_mark_v_i    = 1'b0,
    input  logic [LINE_IDX_W-1:0]           bp_br_tgt_mark_line_i = '0,
    input  logic [5:0]                      bp_br_tgt_mark_off_i  = 6'd0,
    output logic                            bp_refill_ready_o,
    input  logic                            tb_req_valid_i        = 1'b0,
    input  logic [LINE_IDX_W-1:0]           tb_line_idx_i         = '0,
    input  logic [63:0]                     tb_line_pc_i          = 64'd0,
    input  logic [511:0]                    tb_line_data_i        = 512'd0,
    input  logic [5:0]                      tb_pc_off_i           = 6'd0,
    input  logic                            tb_pmp_x_ok_i         = 1'b1,
    input  logic                            tb_use_ext_bndry_i    = 1'b0,
    input  logic                            tb_ext_bndry_valid_i  = 1'b0,
    input  logic [63:0]                     tb_ext_bndry_bits_i   = 64'd0,
    input  logic [63:0]                     tb_ext_br_tgt_bits_i  = 64'd0,
    input  logic                            tb_ext_tail_strad_i   = 1'b0,
    output logic [6:0]                      tb_next_off_o,
    output logic                            tb_line_done_o,
    input  logic                            xip_fill_valid_i      = 1'b0,
    input  logic [63:0]                     xip_fill_pc_i         = 64'd0,
    input  logic [63:0]                     xip_fill_data_i       = 64'd0,
    input  logic                            xip_fill_pmp_x_ok_i   = 1'b1,
    output logic                            xip_fill_ready_o,
    output logic [4:0]                      xip_sbuf_bytes_o,
    input  logic                            dyn_req_valid_i       = 1'b0,
    input  logic [5:0]                      dyn_req_op_i          = 6'd0,
    input  logic [1:0]                      dyn_req_subop_i       = 2'd0,
    input  logic [1:0]                      dyn_req_tag_cfg_i     = 2'd0,
    input  logic [6:0]                      dyn_req_bail_cls_i    = 7'd0,
    input  logic [63:0]                     dyn_req_gpc_i         = 64'd0,
    input  logic [63:0]                     dyn_req_imm_i         = 64'd0,
    input  logic [63:0]                     dyn_req_rs1_i         = 64'd0,
    input  logic [63:0]                     dyn_req_rs2_i         = 64'd0,
    input  logic [15:0]                     dyn_req_ic_atom_i     = 16'd0,
    output logic                            dyn_resp_valid_o,
    output logic                            dyn_resp_rd_we_o,
    output logic [63:0]                     dyn_resp_rd_val_o,
    output logic                            dyn_ic_hit_o,
    output logic [63:0]                     dyn_ic_prop_addr_o,
    output logic                            dyn_bail_jump_fire_o,
    output logic [63:0]                     dyn_bail_target_pc_o,
    output logic [6:0]                      dyn_bail_class_o,
    output logic [63:0]                     dyn_bail_a0_ctx_o,
    output logic [63:0]                     dyn_bail_a1_gpc_o,
    output logic [63:0]                     dyn_bail_a2_imm_o,
    output logic [63:0]                     dyn_bail_a3_gsp_o,
    output logic                            dyn_resume_fire_o,
    output logic [7:0]                      dyn_resume_pack_id_o,
    output logic [63:0]                     dyn_resume_next_pc_o,
    output logic [63:0]                     dyn_resume_new_sp_o,
    output logic                            dyn_trap_valid_o,
    output logic [7:0]                      dyn_trap_cause_o,
    input  logic                            nano_uoc_lk_valid_i   = 1'b0,
    input  logic [63:0]                     nano_uoc_lk_pc_i      = 64'd0,
    input  logic                            nano_uoc_lk_pmp_x_i   = 1'b1,
    output logic                            nano_uoc_hit_o,
    output logic [111:0]                    nano_uoc_uop_o,
    output logic [3:0]                      nano_uoc_glen_o,
    output logic [11:0]                     nano_uoc_tos_hdr_o,
    input  logic [OUT_CNT_W-1:0]            out_accept_cnt_i      = OUT_CNT_W'(OUT_W),
    output logic [OUT_W-1:0]                out_valid_o,
    output logic [OUT_CNT_W-1:0]            out_avail_cnt_o,
    output logic [OUT_W-1:0][111:0]         out_uop_o,
    output logic [OUT_W-1:0][63:0]          out_pc_o,
    output logic [OUT_W-1:0][15:0]          out_meta_o,
    output logic [2:0]                      tos_head_o,
    output logic [3:0]                      tos_depth_o,
    output logic                            sp_trap_valid_o,
    output logic [7:0]                      sp_trap_cause_o,
    output logic                            pipe_busy_o
);

  (* anyseq *) logic [63:0]                 s_csr_ustate;
  (* anyseq *) logic                        s_cfg_ready, s_cfg_reject;
  (* anyseq *) logic                        s_xcmd_ready, s_xcmd_ok, s_xcmd_reject;
  (* anyseq *) logic [7:0]                  s_xcmd_fault_code;
  (* anyseq *) logic [2:0]                  s_pack_state;
  (* anyseq *) logic                        s_pack_ready, s_patch_locked, s_crc_ok;
  (* anyseq *) logic [31:0]                 s_crc32c_live;
  (* anyseq *) logic [7:0]                  s_active_pack_id, s_patch_epoch;
  (* anyseq *) logic                        s_uoc_inv_pulse, s_tpl_rewritten_fp64;
  (* anyseq *) logic [LANES-1:0]            s_s0_hook_hit, s_s0_suppress_d3;
  (* anyseq *) logic [LANES-1:0][1:0]       s_s0_hook_action, s_s0_exec_priv;
  (* anyseq *) logic                        s_s0_milli_trap;
  (* anyseq *) logic [63:0]                 s_s0_milli_pc;
  (* anyseq *) logic [1:0]                  s_s0_milli_priv;
  (* anyseq *) logic                        s_hook_seq_active, s_hook_seq_preempt_ack, s_hook_seq_base_wb_en;
  (* anyseq *) logic [3:0]                  s_hook_seq_upc;
  (* anyseq *) logic                        s_safepoint_pend, s_safepoint_fire;
  (* anyseq *) logic                        s_bp_refill_ready, s_tb_line_done;
  (* anyseq *) logic [6:0]                  s_tb_next_off;
  (* anyseq *) logic                        s_xip_fill_ready;
  (* anyseq *) logic [4:0]                  s_xip_sbuf_bytes;
  (* anyseq *) logic                        s_dyn_resp_valid, s_dyn_resp_rd_we, s_dyn_ic_hit;
  (* anyseq *) logic [63:0]                 s_dyn_resp_rd_val, s_dyn_ic_prop_addr;
  (* anyseq *) logic                        s_dyn_bail_jump_fire, s_dyn_resume_fire, s_dyn_trap_valid;
  (* anyseq *) logic [63:0]                 s_dyn_bail_target_pc;
  (* anyseq *) logic [6:0]                  s_dyn_bail_class;
  (* anyseq *) logic [63:0]                 s_dyn_bail_a0, s_dyn_bail_a1, s_dyn_bail_a2, s_dyn_bail_a3;
  (* anyseq *) logic [7:0]                  s_dyn_resume_pack_id, s_dyn_trap_cause;
  (* anyseq *) logic [63:0]                 s_dyn_resume_next_pc, s_dyn_resume_new_sp;
  (* anyseq *) logic                        s_nano_uoc_hit;
  (* anyseq *) logic [111:0]                s_nano_uoc_uop;
  (* anyseq *) logic [3:0]                  s_nano_uoc_glen;
  (* anyseq *) logic [11:0]                 s_nano_uoc_tos_hdr;
  (* anyseq *) logic [OUT_W-1:0]            s_out_valid;
  (* anyseq *) logic [OUT_CNT_W-1:0]        s_out_avail_cnt;
  (* anyseq *) logic [OUT_W-1:0][111:0]     s_out_uop;
  (* anyseq *) logic [OUT_W-1:0][63:0]      s_out_pc;
  (* anyseq *) logic [OUT_W-1:0][15:0]      s_out_meta;
  (* anyseq *) logic [2:0]                  s_tos_head;
  (* anyseq *) logic [3:0]                  s_tos_depth;
  (* anyseq *) logic                        s_sp_trap_valid, s_pipe_busy;
  (* anyseq *) logic [7:0]                  s_sp_trap_cause;

  assign csr_ustate_o           = s_csr_ustate;
  assign cfg_ready_o            = s_cfg_ready;
  assign cfg_reject_o           = s_cfg_reject;
  assign xcmd_ready_o           = s_xcmd_ready;
  assign xcmd_ok_o              = s_xcmd_ok;
  assign xcmd_reject_o          = s_xcmd_reject;
  assign xcmd_fault_code_o      = s_xcmd_fault_code;
  assign pack_state_o           = s_pack_state;
  assign pack_ready_o           = s_pack_ready;
  assign patch_locked_o         = s_patch_locked;
  assign crc_ok_o               = s_crc_ok;
  assign crc32c_live_o          = s_crc32c_live;
  assign active_pack_id_o       = s_active_pack_id;
  assign patch_epoch_o          = s_patch_epoch;
  assign uoc_inv_pulse_o        = s_uoc_inv_pulse;
  assign tpl_rewritten_fp64_o   = s_tpl_rewritten_fp64;
  assign s0_hook_hit_o          = s_s0_hook_hit;
  assign s0_hook_action_o       = s_s0_hook_action;
  assign s0_suppress_d3_o       = s_s0_suppress_d3;
  assign s0_exec_priv_o         = s_s0_exec_priv;
  assign s0_milli_trap_o        = s_s0_milli_trap;
  assign s0_milli_pc_o          = s_s0_milli_pc;
  assign s0_milli_priv_o        = s_s0_milli_priv;
  assign hook_seq_active_o      = s_hook_seq_active;
  assign hook_seq_upc_o         = s_hook_seq_upc;
  assign hook_seq_preempt_ack_o = s_hook_seq_preempt_ack;
  assign hook_seq_base_wb_en_o  = s_hook_seq_base_wb_en;
  assign safepoint_pend_o       = s_safepoint_pend;
  assign safepoint_fire_o       = s_safepoint_fire;
  assign bp_refill_ready_o      = s_bp_refill_ready;
  assign tb_next_off_o          = s_tb_next_off;
  assign tb_line_done_o         = s_tb_line_done;
  assign xip_fill_ready_o       = s_xip_fill_ready;
  assign xip_sbuf_bytes_o       = s_xip_sbuf_bytes;
  assign dyn_resp_valid_o       = s_dyn_resp_valid;
  assign dyn_resp_rd_we_o       = s_dyn_resp_rd_we;
  assign dyn_resp_rd_val_o      = s_dyn_resp_rd_val;
  assign dyn_ic_hit_o           = s_dyn_ic_hit;
  assign dyn_ic_prop_addr_o     = s_dyn_ic_prop_addr;
  assign dyn_bail_jump_fire_o   = s_dyn_bail_jump_fire;
  assign dyn_bail_target_pc_o   = s_dyn_bail_target_pc;
  assign dyn_bail_class_o       = s_dyn_bail_class;
  assign dyn_bail_a0_ctx_o      = s_dyn_bail_a0;
  assign dyn_bail_a1_gpc_o      = s_dyn_bail_a1;
  assign dyn_bail_a2_imm_o      = s_dyn_bail_a2;
  assign dyn_bail_a3_gsp_o      = s_dyn_bail_a3;
  assign dyn_resume_fire_o      = s_dyn_resume_fire;
  assign dyn_resume_pack_id_o   = s_dyn_resume_pack_id;
  assign dyn_resume_next_pc_o   = s_dyn_resume_next_pc;
  assign dyn_resume_new_sp_o    = s_dyn_resume_new_sp;
  assign dyn_trap_valid_o       = s_dyn_trap_valid;
  assign dyn_trap_cause_o       = s_dyn_trap_cause;
  assign nano_uoc_hit_o         = (NANO_UOC_KB > 0) ? s_nano_uoc_hit : 1'b0;
  assign nano_uoc_uop_o         = s_nano_uoc_uop;
  assign nano_uoc_glen_o        = s_nano_uoc_glen;
  assign nano_uoc_tos_hdr_o     = s_nano_uoc_tos_hdr;
  assign out_valid_o            = s_out_valid;
  assign out_avail_cnt_o        = s_out_avail_cnt;
  assign out_uop_o              = s_out_uop;
  assign out_pc_o               = s_out_pc;
  assign out_meta_o             = s_out_meta;
  assign tos_head_o             = s_tos_head;
  assign tos_depth_o            = s_tos_depth;
  assign sp_trap_valid_o        = s_sp_trap_valid;
  assign sp_trap_cause_o        = s_sp_trap_cause;
  assign pipe_busy_o            = s_pipe_busy;

endmodule

`resetall
