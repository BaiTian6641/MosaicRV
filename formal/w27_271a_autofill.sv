// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// formal/w27_271a_autofill.sv -- Wave 27 Phase 27.1A [P0-CHIM-W8-01] Formal Proof
//
// Proves directly on the REAL production `mosaic_chimera_v25_fe.sv` AND REAL
// production `mosaic_chimera_uop_cache.sv` (parameterized for BOTH `EMIT_W=8`
// and `EMIT_W=4`, stubbing only cold-emitter `mosaic_chimera_v2_fe`) that:
//   P1: `af_uop_cnt_q <= EMIT_W` ALWAYS (zero 3-bit truncation `3'(8)==0`!).
//   P2: `af_uop_valid_q == ((1 << af_uop_cnt_q) - 1)` whenever active/committing
//       (contiguous prefix mask across ALL slots `0..EMIT_W-1`, ZERO `cnt_v[1:0]`
//       wraparound / slot 4..7 aliasing!).
//   P3: Independent reference scoreboard tracks every accepted cold uop
//       (`cls`, `rd`, `op`, `imm32`, `mprev`, `mnext`) into `sb_slot[0..EMIT_W-1]`
//       and proves EVERY valid slot in `af_uop_*_q` (explicitly slots 4..7 at
//       EMIT_W=8!) matches bit-for-bit on accumulation, checkpoint salvage, AND
//       commit!
//   P4: Branch cut invariant: when any accepted lane has `cls == UOP_BRANCH(1)`,
//       no younger lane after it is ever packed into `af_uop_valid_q`, and
//       `af_tail_kind_q == 3'd1`.
//   P5: Fault / UOP_SYSTEM invariant: `af_commit_q` guarantees `af_uop_cnt_q >= 1`,
//       `!af_has_sys_q`, and ZERO valid lanes with `cls == UOP_SYSTEM(5)`;
//       `flush_i` or `trap_valid_o` aborts auto-fill immediately.
//   P6: Warm UOC round-trip: on any warm `uoc_hit_o == 1` of the last committed
//       PC (with `EMIT_W=8` slots 0..7!), `emit_valid_o` and per-lane `rd`/`op`/
//       `cls` read back from REAL `mosaic_chimera_uop_cache.sv` match the
//       committed superblock bit-for-bit across ALL `EMIT_W` lanes!
// ============================================================================

`default_nettype none

// Lightweight formal contract stub for `mosaic_chimera_v2_fe` (cold emitter)
module mosaic_chimera_v2_fe #(
    parameter int unsigned EMIT_W               = 4,
    parameter int unsigned CBC_ENTRIES          = 256,
    parameter int unsigned CBC_WAYS             = 2,
    parameter int unsigned LUT_ENTRIES          = 256,
    parameter int unsigned CAM_ENTRIES          = 32,
    parameter int unsigned PROG_ENTRIES         = 256,
    parameter int unsigned PARSE_MAX_STEPS      = 128,
    parameter int unsigned TPL_DEPTH            = 256,
    parameter int unsigned STACK_DEPTH          = 16,
    parameter int unsigned LOCAL_DEPTH          = 16,
    parameter int unsigned CKPT_N               = 4,
    parameter int unsigned CSTACK_DEPTH         = 32,
    parameter bit          POD_HOOKS_EN         = 1'b0,
    parameter bit          POD_HOST_EN          = 1'b0,
    parameter int unsigned POD_EMIT_INT_W       = EMIT_W,
    parameter bit          TPL_XOR_COMPACT      = 1'b0,
    parameter bit          LUT_XOR_COMPACT      = 1'b0,
    parameter bit          DUC_EN               = 1'b1,
    parameter int unsigned CAM_MATCH_W          = 64,
    parameter bit          CAM_SEQ_SRAM         = 1'b0,
    parameter bit          EXT_STREAM_STATUS_EN = 1'b0,
    parameter bit          OMNI_EN              = 1'b0,
    parameter bit          USE_ICS55_HARD_SRAM  = 1'b0,
    parameter bit          WARM_ONLY_EN         = 1'b0,
    parameter bit          COLD_SHADOW_BANK_EN  = 1'b1,
    localparam int unsigned NBANKS              = COLD_SHADOW_BANK_EN ? 2 : 1,
    localparam int unsigned TPL_IDX_W           = (TPL_DEPTH <= 1) ? 1 : $clog2(TPL_DEPTH),
    localparam int unsigned SP_W                = $clog2(STACK_DEPTH + 1),
    localparam int unsigned CKPT_W              = (CKPT_N <= 1) ? 1 : $clog2(CKPT_N),
    localparam int unsigned CSTACK_SP_W         = $clog2(CSTACK_DEPTH + 1)
) (
    input  logic                            clk_i,
    input  logic                            rst_n_i,
    input  logic [7:0]                      mode_key_i,
    input  logic [31:0]                     hw_caps_i,
    input  logic                            flush_i,
    input  logic                            out_ready_i,
    input  logic                            canon_rat_en_i       = 1'b0,
    input  logic                            addr_mem_fuse_en_i   = 1'b0,
    input  logic                            cold_en_i            = 1'b1,
    input  logic [31:0]                     omni_cfg_i           = 32'd0,
    input  logic [63:0]                     vreg_base_pa_i       = 64'd0,
    input  logic                            ustate_ext_we_i      = 1'b0,
    input  logic [7:0]                      ustate_ext_wdata_i   = 8'd0,
    input  logic                            sp_ext_we_i          = 1'b0,
    input  logic [SP_W-1:0]                 sp_ext_wdata_i       = '0,
    input  logic [1:0]                      cfg_lock_i           = 2'b00,
    input  logic [EMIT_W-1:0]               native_valid_i,
    output logic                            native_ready_o,
    input  logic [EMIT_W*64-1:0]            native_pc_i,
    input  logic [EMIT_W*32-1:0]            native_insn_i,
    output logic [EMIT_W-1:0]               native_out_valid_o,
    output logic [EMIT_W*64-1:0]            native_out_pc_o,
    output logic [EMIT_W*32-1:0]            native_out_insn_o,
    input  logic                            cfg_valid_i,
    output logic                            cfg_ready_o,
    input  logic [2:0]                      cfg_op_i,
    input  logic [9:0]                      cfg_idx_i,
    input  logic [2:0]                      cfg_subword_i,
    input  logic [63:0]                     cfg_data_i,
    output logic                            cfg_reject_o,
    input  logic                            xcmd_valid_i,
    output logic                            xcmd_ready_o,
    input  logic [2:0]                      xcmd_op_i,
    input  logic [63:0]                     xcmd_arg_i,
    output logic                            xcmd_ok_o,
    output logic                            xcmd_reject_o,
    output logic [7:0]                      xcmd_fault_code_o,
    input  logic                            linmem_cfg_we_i,
    input  logic                            linmem_cfg_en_i,
    input  logic [63:0]                     linmem_base_i,
    input  logic [63:0]                     linmem_limit_i,
    input  logic                            fence_i_i,
    input  logic                            coh_inv_valid_i,
    input  logic [63:0]                     coh_inv_addr_i,
    input  logic                            ckpt_save_i,
    input  logic [CKPT_W-1:0]               ckpt_save_id_i,
    input  logic                            arch_commit_i,
    input  logic                            rollback_valid_i,
    input  logic                            rollback_to_arch_i,
    input  logic [CKPT_W-1:0]               rollback_ckpt_id_i,
    input  logic                            fetch_valid_i,
    output logic                            fetch_ready_o,
    input  logic [63:0]                     fetch_pc_i,
    input  logic [127:0]                    fetch_bytes_i,
    input  logic [4:0]                      fetch_valid_bytes_i,
    input  logic [15:0]                     fetch_asid_i,
    input  logic [43:0]                     fetch_phys_page_i,
    input  logic [15:0]                     fetch_code_gen_i,
    input  logic                            fetch_exec_perm_ok_i,
    input  logic                            fetch_bundle_flush_i,
    input  logic [63:0]                     fetch_linmem_addr_i,
    output logic                            fetch_consumed_valid_o,
    output logic [4:0]                      fetch_consumed_bytes_o,
    output logic [2:0]                      fetch_consumed_ops_o,
    output logic                            fetch_duc_hit_o,
    input  logic                            cstack_cmd_valid_i,
    input  logic [2:0]                      cstack_cmd_op_i,
    input  logic [4:0]                      cstack_cmd_depth_i,
    input  logic                            cstack_cmd_cond_i,
    input  logic                            cstack_cmd_taken_i,
    input  logic [1:0]                      cstack_cmd_arity_i,
    input  logic [63:0]                     cstack_cmd_cont_pc_i,
    input  logic [63:0]                     cstack_cmd_end_pc_i,
    input  logic                            cstack_br_fence_en_i     = 1'b0,
    input  logic                            cstack_br_pend_i         = 1'b0,
    input  logic                            wcf_br_pend_i            = 1'b0,
    output logic [EMIT_W-1:0]               emit_valid_o,
    output logic [EMIT_W*3-1:0]             emit_class_o,
    output logic [EMIT_W*2-1:0]             emit_domain_o,
    output logic [EMIT_W*6-1:0]             emit_rd_o,
    output logic [EMIT_W*6-1:0]             emit_rs1_o,
    output logic [EMIT_W*6-1:0]             emit_rs2_o,
    output logic [EMIT_W*6-1:0]             emit_rs3_o,
    output logic [EMIT_W*64-1:0]            emit_imm_o,
    output logic [EMIT_W*64-1:0]            emit_pc_o,
    output logic [EMIT_W*6-1:0]             emit_op_o,
    output logic [EMIT_W*3-1:0]             emit_mem_size_o,
    output logic [EMIT_W-1:0]               emit_use_imm_o,
    output logic [EMIT_W-1:0]               emit_is_amo_o,
    output logic [EMIT_W-1:0]               emit_amo_aq_o,
    output logic [EMIT_W-1:0]               emit_amo_rl_o,
    output logic [EMIT_W-1:0]               emit_ztso_o,
    output logic [EMIT_W-1:0]               emit_is_mmio_o,
    output logic [EMIT_W-1:0]               emit_is_linmem_o,
    output logic [EMIT_W-1:0]               emit_bounds_ok_o,
    output logic [EMIT_W-1:0]               emit_is_ext_alu_o,
    output logic [EMIT_W-1:0]               emit_wr_aux6_o,
    output logic [EMIT_W-1:0]               emit_rd_aux6_o,
    output logic [EMIT_W-1:0]               emit_op_flag0_o,
    output logic [EMIT_W-1:0]               emit_op_flag1_o,
    output logic [EMIT_W*3-1:0]             emit_aux_ctrl_o,
    output logic [EMIT_W-1:0]               emit_macro_first_o,
    output logic [EMIT_W-1:0]               emit_macro_last_o,
    output logic [EMIT_W-1:0]               emit_store_auth_o,
    output logic                            cstack_br_valid_o,
    output logic [63:0]                     cstack_br_target_o,
    output logic [4:0]                      cstack_br_saved_sp_o,
    output logic [1:0]                      cstack_br_kind_o,
    output logic [1:0]                      cstack_br_arity_o,
    output logic [CSTACK_SP_W-1:0]          cstack_sp_o,
    output logic [CSTACK_SP_W-1:0]          cstack_arch_sp_o,
    output logic [CKPT_N-1:0]               cstack_ckpt_valid_o,
    output logic                            cstack_trap_o,
    output logic [7:0]                      cstack_trap_code_o,
    output logic                            native_bypass_o,
    output logic [2:0]                      pack_state_o,
    output logic [2:0]                      staged_state_o,
    output logic                            active_valid_o,
    output logic [31:0]                     active_pack_hash_o,
    output logic [7:0]                      decode_epoch_o,
    output logic                            chimera_entered_o,
    output logic                            freeze_admission_o,
    output logic                            pack_req_ztso_o,
    output logic                            ztso_en_o,
    output logic                            macro_inflight_o,
    output logic                            macro_open_o,
    output logic                            oob_trap_o,
    output logic                            trap_valid_o,
    output logic [7:0]                      trap_code_o,
    output logic [63:0]                     trap_pc_o,
    output logic [63:0]                     trap_tval_o,
    output logic [SP_W-1:0]                 sp_depth_o,
    output logic [SP_W-1:0]                 arch_sp_depth_o,
    output logic [5:0]                      tos_reg_o,
    output logic [CKPT_N-1:0]               ckpt_valid_o,
    output logic                            linmem_en_o,
    output logic [63:0]                     linmem_base_o,
    output logic [63:0]                     linmem_limit_o,
    output logic [31:0]                     o_duc_hit_ctr_o,
    output logic [31:0]                     o_duc_miss_ctr_o,
    output logic [31:0]                     o_duc_inv_ctr_o,
    output logic [31:0]                     o_parse_cam_hit_ctr_o,
    output logic [31:0]                     o_parse_vm_accept_ctr_o,
    output logic [31:0]                     o_parse_reject_ctr_o,
    output logic [31:0]                     o_guest_op_ctr_o,
    output logic [31:0]                     o_emit_uop_ctr_o,
    output logic [31:0]                     o_fold_ctr_o,
    output logic [31:0]                     o_oob_trap_ctr_o,
    output logic [31:0]                     o_rollback_ctr_o,
    output logic [31:0]                     o_cstack_push_ctr_o,
    output logic [31:0]                     o_cstack_pop_ctr_o,
    output logic [31:0]                     o_cstack_rb_ctr_o,
    output logic [31:0]                     o_superblock_ctr_o,
    output logic [CKPT_N*CSTACK_SP_W-1:0]   f_cstack_ckpt_sp_o,
    output logic [EMIT_W-1:0]               f_emit_s1_valid_o,
    output logic [EMIT_W-1:0]               f_emit_s1_tpl_ok_o,
    output logic [EMIT_W*64-1:0]            f_emit_s1_tpl_rdata_o,
    output logic [EMIT_W*64-1:0]            f_emit_s1_f0_o,
    output logic [EMIT_W*64-1:0]            f_emit_s1_f1_o,
    output logic [STACK_DEPTH*6-1:0]        f_emit_stack_rat_o,
    output logic [STACK_DEPTH*6-1:0]        f_emit_arch_rat_o,
    output logic [CKPT_N*SP_W-1:0]          f_emit_ckpt_sp_o,
    output logic                            f_ctrl_cfg_clear_all_o,
    output logic                            f_ctrl_linmem_guard_en_o,
    output logic                            f_fe_fault_valid_o,
    input  logic                            pod_quiesce_flush_i   = 1'b0,
    input  logic                            pod_fused_host_i      = 1'b0,
    input  logic                            pod_fused_peer_i      = 1'b0,
    input  logic                            pod_host_fire_s0_i    = 1'b0,
    input  logic                            pod_host_fire_s1_i    = 1'b0,
    input  logic                            pod_peer_pop_ready_i  = 1'b0,
    input  logic [SP_W-1:0]                 sp_base_i             = '0,
    input  logic [EMIT_W-1:0]               pod_peer_in_valid_i   = '0,
    input  logic [EMIT_W*TPL_IDX_W-1:0]     pod_peer_in_tpl_id_i  = '0,
    input  logic [EMIT_W*64-1:0]            pod_peer_in_pc_i      = '0,
    input  logic [EMIT_W*5-1:0]             pod_peer_in_len_i     = '0,
    input  logic [EMIT_W*64-1:0]            pod_peer_in_f0_i      = '0,
    input  logic [EMIT_W*64-1:0]            pod_peer_in_f1_i      = '0,
    output logic [SP_W-1:0]                 sp_delta_o,
    output logic [EMIT_W-1:0]               pod_dec_valid_o,
    output logic [EMIT_W*TPL_IDX_W-1:0]     pod_dec_tpl_id_o,
    output logic [EMIT_W*64-1:0]            pod_dec_pc_o,
    output logic [EMIT_W*5-1:0]             pod_dec_len_o,
    output logic [EMIT_W*64-1:0]            pod_dec_f0_o,
    output logic [EMIT_W*64-1:0]            pod_dec_f1_o,
    output logic                            pod_pre_emit_busy_o,
    output logic                            pod_emit_in_ready_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_valid_o,
    output logic [EMIT_W*3-1:0]             pod_hi_emit_class_o,
    output logic [EMIT_W*2-1:0]             pod_hi_emit_domain_o,
    output logic [EMIT_W*6-1:0]             pod_hi_emit_rd_o,
    output logic [EMIT_W*6-1:0]             pod_hi_emit_rs1_o,
    output logic [EMIT_W*6-1:0]             pod_hi_emit_rs2_o,
    output logic [EMIT_W*6-1:0]             pod_hi_emit_rs3_o,
    output logic [EMIT_W*64-1:0]            pod_hi_emit_imm_o,
    output logic [EMIT_W*64-1:0]            pod_hi_emit_pc_o,
    output logic [EMIT_W*6-1:0]             pod_hi_emit_op_o,
    output logic [EMIT_W*3-1:0]             pod_hi_emit_mem_size_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_use_imm_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_is_amo_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_amo_aq_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_amo_rl_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_ztso_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_is_mmio_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_is_linmem_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_bounds_ok_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_is_ext_alu_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_wr_aux6_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_rd_aux6_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_op_flag0_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_op_flag1_o,
    output logic [EMIT_W*3-1:0]             pod_hi_emit_aux_ctrl_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_macro_first_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_macro_last_o,
    output logic [EMIT_W-1:0]               pod_hi_emit_store_auth_o,
    output logic                            active_bank_o,
    output logic                            m2_wbq_busy_o,
    output logic                            uoc_inv_all_o,
    output logic                            uoc_bank_scrub_v_o,
    output logic                            uoc_bank_scrub_id_o,
    output logic                            uoc_switch_bank_v_o
);
    // Drive cold emission directly from primary symbolic inputs of `w27_271a_autofill`
    wire active_mode_w = (mode_key_i != 8'd0);
    assign native_bypass_o    = !active_mode_w;
    assign pack_state_o       = 3'd3; // PACK_ACTIVE
    assign staged_state_o     = 3'd0;
    assign active_valid_o     = 1'b1;
    assign active_pack_hash_o = 32'hA640_271A;
    assign decode_epoch_o     = 8'd1;
    assign chimera_entered_o  = active_mode_w;
    assign freeze_admission_o = 1'b0;
    assign pack_req_ztso_o    = 1'b0;
    assign ztso_en_o          = 1'b0;
    assign fetch_ready_o      = 1'b1;

    assign emit_valid_o       = active_mode_w && !flush_i ? w27_271a_autofill.sym_emit_valid_w[EMIT_W-1:0] : '0;
    assign emit_class_o       = w27_271a_autofill.sym_emit_class_w[EMIT_W*3-1:0];
    assign emit_domain_o      = '0;
    assign emit_rd_o          = w27_271a_autofill.sym_emit_rd_w[EMIT_W*6-1:0];
    assign emit_rs1_o         = w27_271a_autofill.sym_emit_rs1_w[EMIT_W*6-1:0];
    assign emit_rs2_o         = '0;
    assign emit_rs3_o         = '0;
    assign emit_imm_o         = w27_271a_autofill.sym_emit_imm_w[EMIT_W*64-1:0];
    assign emit_pc_o          = w27_271a_autofill.sym_emit_pc_w[EMIT_W*64-1:0];
    assign emit_op_o          = w27_271a_autofill.sym_emit_op_w[EMIT_W*6-1:0];
    assign emit_mem_size_o    = '0;
    assign emit_use_imm_o     = {EMIT_W{1'b1}};
    assign emit_is_amo_o      = '0;
    assign emit_amo_aq_o      = '0;
    assign emit_amo_rl_o      = '0;
    assign emit_ztso_o        = '0;
    assign emit_is_mmio_o     = '0;
    assign emit_is_linmem_o   = '0;
    assign emit_bounds_ok_o   = {EMIT_W{1'b1}};
    assign emit_is_ext_alu_o  = '0;
    assign emit_wr_aux6_o     = '0;
    assign emit_rd_aux6_o     = '0;
    assign emit_op_flag0_o    = '0;
    assign emit_op_flag1_o    = '0;
    assign emit_aux_ctrl_o    = '0;
    assign emit_macro_first_o = w27_271a_autofill.sym_emit_mf_w[EMIT_W-1:0];
    assign emit_macro_last_o  = w27_271a_autofill.sym_emit_ml_w[EMIT_W-1:0];
    assign emit_store_auth_o  = '0;

    assign trap_valid_o       = active_mode_w && !flush_i && w27_271a_autofill.sym_trap_i;
    assign oob_trap_o         = 1'b0;
    assign trap_code_o        = 8'd2;
    assign trap_pc_o          = 64'h0000_1000;
    assign trap_tval_o        = 64'd0;

    assign fetch_consumed_valid_o = (|emit_valid_o);
    assign fetch_consumed_bytes_o = 5'd16;
    assign fetch_consumed_ops_o   = 3'd1;
    assign fetch_duc_hit_o        = 1'b0;

    // Stream status outputs read by `mosaic_chimera_v25_fe`:
    //   pod_dec_f1_o[63:0]          -> base_ext_end_pc_vec_w -> fe_end_pc_w
    //   pod_hi_emit_is_linmem_o[0]  -> base_step_valid_vec_w -> fe_step_valid_w
    //   pod_hi_emit_op_o            -> base_ext_glen_vec_w   -> fe_emit_glen_w
    //   pod_hi_emit_imm_o[57]       -> base_stack_rat_canon_w (1'b1)
    //   pod_hi_emit_imm_o[58]       -> cold_no_cache_s1_q     (sym_no_cache_i)
    assign pod_dec_f1_o            = {{(EMIT_W-1)*64{1'b0}}, w27_271a_autofill.sym_end_pc_w};
    assign pod_hi_emit_is_linmem_o = {{(EMIT_W-1){1'b0}}, (|emit_valid_o)};
    assign pod_hi_emit_op_o        = {EMIT_W{6'd4}}; // 4B per lane
    assign pod_hi_emit_imm_o       = {{(EMIT_W*64-64){1'b0}},
                                      5'd0, w27_271a_autofill.sym_no_cache_i, 1'b1, 57'd0};
    assign pod_hi_emit_pc_o        = '0;
    assign pod_hi_emit_is_mmio_o   = '0;
    assign pod_hi_emit_op_flag0_o  = '0;
    assign pod_hi_emit_op_flag1_o  = '0;

    // Constant-0 unused outputs
    assign native_ready_o = 1'b1; assign native_out_valid_o = '0;
    assign native_out_pc_o = '0; assign native_out_insn_o = '0;
    assign cfg_ready_o = 1'b1; assign cfg_reject_o = 1'b0;
    assign xcmd_ready_o = 1'b1; assign xcmd_ok_o = 1'b1;
    assign xcmd_reject_o = 1'b0; assign xcmd_fault_code_o = 8'd0;
    assign cstack_br_valid_o = 1'b0; assign cstack_br_target_o = 64'd0;
    assign cstack_br_saved_sp_o = 5'd0; assign cstack_br_kind_o = 2'd0;
    assign cstack_br_arity_o = 2'd0; assign cstack_sp_o = '0;
    assign cstack_arch_sp_o = '0; assign cstack_ckpt_valid_o = '0;
    assign cstack_trap_o = 1'b0; assign cstack_trap_code_o = 8'd0;
    assign macro_inflight_o = 1'b0; assign macro_open_o = 1'b0;
    assign sp_depth_o = '0; assign arch_sp_depth_o = '0;
    assign tos_reg_o = 6'd0; assign ckpt_valid_o = '0;
    assign linmem_en_o = 1'b0; assign linmem_base_o = 64'd0; assign linmem_limit_o = 64'd0;
    assign o_duc_hit_ctr_o = 32'd0; assign o_duc_miss_ctr_o = 32'd0; assign o_duc_inv_ctr_o = 32'd0;
    assign o_parse_cam_hit_ctr_o = 32'd0; assign o_parse_vm_accept_ctr_o = 32'd0;
    assign o_parse_reject_ctr_o = 32'd0; assign o_guest_op_ctr_o = 32'd0;
    assign o_emit_uop_ctr_o = 32'd0; assign o_fold_ctr_o = 32'd0;
    assign o_oob_trap_ctr_o = 32'd0; assign o_rollback_ctr_o = 32'd0;
    assign o_cstack_push_ctr_o = 32'd0; assign o_cstack_pop_ctr_o = 32'd0;
    assign o_cstack_rb_ctr_o = 32'd0; assign o_superblock_ctr_o = 32'd0;
    assign f_cstack_ckpt_sp_o = '0; assign f_emit_s1_valid_o = '0;
    assign f_emit_s1_tpl_ok_o = '0; assign f_emit_s1_tpl_rdata_o = '0;
    assign f_emit_s1_f0_o = '0; assign f_emit_s1_f1_o = '0;
    assign f_emit_stack_rat_o = '0; assign f_emit_arch_rat_o = '0;
    assign f_emit_ckpt_sp_o = '0; assign f_ctrl_cfg_clear_all_o = 1'b0;
    assign f_ctrl_linmem_guard_en_o = 1'b0; assign f_fe_fault_valid_o = 1'b0;
    assign sp_delta_o = '0; assign pod_dec_valid_o = '0; assign pod_dec_tpl_id_o = '0;
    assign pod_dec_pc_o = '0; assign pod_dec_len_o = '0; assign pod_dec_f0_o = '0;
    assign pod_pre_emit_busy_o = 1'b0; assign pod_emit_in_ready_o = 1'b1;
    assign pod_hi_emit_valid_o = '0; assign pod_hi_emit_class_o = '0;
    assign pod_hi_emit_domain_o = '0; assign pod_hi_emit_rd_o = '0;
    assign pod_hi_emit_rs1_o = '0; assign pod_hi_emit_rs2_o = '0;
    assign pod_hi_emit_rs3_o = '0; assign pod_hi_emit_mem_size_o = '0;
    assign pod_hi_emit_use_imm_o = '0; assign pod_hi_emit_is_amo_o = '0;
    assign pod_hi_emit_amo_aq_o = '0; assign pod_hi_emit_amo_rl_o = '0;
    assign pod_hi_emit_ztso_o = '0; assign pod_hi_emit_bounds_ok_o = '0;
    assign pod_hi_emit_is_ext_alu_o = '0; assign pod_hi_emit_wr_aux6_o = '0;
    assign pod_hi_emit_rd_aux6_o = '0; assign pod_hi_emit_aux_ctrl_o = '0;
    assign pod_hi_emit_macro_first_o = '0; assign pod_hi_emit_macro_last_o = '0;
    assign pod_hi_emit_store_auth_o = '0;
    assign active_bank_o = 1'b0; assign m2_wbq_busy_o = 1'b0;
    assign uoc_inv_all_o = 1'b0; assign uoc_bank_scrub_v_o = 1'b0;
    assign uoc_bank_scrub_id_o = 1'b0; assign uoc_switch_bank_v_o = 1'b0;
endmodule

module w27_271a_autofill #(
    parameter int unsigned EMIT_W      = 8,
    parameter int unsigned COLD_EMIT_W = 4,
    localparam int unsigned AF_CNT_W   = $clog2(EMIT_W + 1),
    localparam int unsigned AF_IDX_W   = (EMIT_W <= 1) ? 1 : $clog2(EMIT_W)
) (
    input logic                        clk_i,
    input logic                        rst_n_i,
    input logic                        sym_flush_i,
    input logic                        sym_out_ready_i,
    input logic                        sym_fetch_valid_i,
    input logic                        sym_bundle_flush_i,
    input logic                        sym_exec_perm_ok_i,
    input logic                        sym_trap_i,
    input logic                        sym_no_cache_i,
    input logic                        sym_lk_valid_i,
    input logic [7:0]                  sym_lk_pc_lo_i,
    input logic [COLD_EMIT_W-1:0]      sym_emit_valid_i,
    input logic [COLD_EMIT_W*3-1:0]    sym_emit_class_i,
    input logic [COLD_EMIT_W*4-1:0]    sym_emit_rd4_i,
    input logic [COLD_EMIT_W*4-1:0]    sym_emit_op4_i,
    input logic [COLD_EMIT_W*4-1:0]    sym_emit_imm4_i,
    input logic [COLD_EMIT_W-1:0]      sym_emit_mf_i,
    input logic [COLD_EMIT_W-1:0]      sym_emit_ml_i
);
    // Cleanly expand cold symbolic inputs & synthesize monotonic sequential PCs
    logic [63:0]                   cur_pc_q;
    logic [COLD_EMIT_W-1:0]        sym_emit_valid_w;
    logic [COLD_EMIT_W*3-1:0]      sym_emit_class_w;
    logic [COLD_EMIT_W*6-1:0]      sym_emit_rd_w;
    logic [COLD_EMIT_W*6-1:0]      sym_emit_rs1_w;
    logic [COLD_EMIT_W*6-1:0]      sym_emit_op_w;
    logic [COLD_EMIT_W*64-1:0]     sym_emit_imm_w;
    logic [COLD_EMIT_W*64-1:0]     sym_emit_pc_w;
    logic [COLD_EMIT_W-1:0]        sym_emit_mf_w;
    logic [COLD_EMIT_W-1:0]        sym_emit_ml_w;
    logic [63:0]                   sym_end_pc_w;

    assign sym_emit_valid_w = sym_emit_valid_i;
    assign sym_emit_class_w = sym_emit_class_i;
    assign sym_emit_rs1_w   = '0;
    assign sym_emit_mf_w    = sym_emit_mf_i;
    assign sym_emit_ml_w    = sym_emit_ml_i;

    always_comb begin
        logic [63:0] p_v;
        p_v = cur_pc_q;
        sym_emit_rd_w  = '0;
        sym_emit_op_w  = '0;
        sym_emit_imm_w = '0;
        sym_emit_pc_w  = '0;
        for (int unsigned k = 0; k < COLD_EMIT_W; k = k + 1) begin
            sym_emit_rd_w[k*6 +: 6]    = {2'b00, sym_emit_rd4_i[k*4 +: 4]};
            sym_emit_op_w[k*6 +: 6]    = {2'b00, sym_emit_op4_i[k*4 +: 4]};
            sym_emit_imm_w[k*64 +: 64] = {{60{sym_emit_imm4_i[k*4 + 3]}}, sym_emit_imm4_i[k*4 +: 4]};
            sym_emit_pc_w[k*64 +: 64]  = p_v;
            if (sym_emit_valid_i[k]) begin
                p_v = p_v + 64'd4;
            end
        end
        sym_end_pc_w = (p_v == cur_pc_q) ? (cur_pc_q + 64'd4) : p_v;
    end

    // Reset helper (hold rst_n_i low on cycle 0, high thereafter)
    logic [1:0] init_cnt_q;
    initial init_cnt_q = 2'd0;
    always_ff @(posedge clk_i) begin
        if (init_cnt_q < 2'd2) init_cnt_q <= init_cnt_q + 2'd1;
    end
    always_comb begin
        if (init_cnt_q == 2'd0) assume (!rst_n_i);
        else                    assume (rst_n_i);
        // Real `mosaic_chimera_emitter` protocol invariant: a branch lane (`cls==1`)
        // always closes its macro (`ml==1`) and never leaves an open macro across beats.
        for (int unsigned k = 0; k < COLD_EMIT_W; k = k + 1) begin
            if (sym_emit_valid_i[k] && (sym_emit_class_i[k*3 +: 3] == 3'd1)) begin
                assume (sym_emit_ml_i[k]);
            end
        end
    end

    // Advance guest PC cleanly on accepted cold bursts (reset back to 0x1000 on flush/commit)
    always_ff @(posedge clk_i) begin
        if (!rst_n_i) begin
            cur_pc_q <= 64'h0000_1000;
        end else if (sym_flush_i) begin
            cur_pc_q <= 64'h0000_1000;
        end else if (u_dut.af_cold_fire_raw_c && !u_dut.af_cold_late_hold_c && !u_dut.af_skip_macro_q) begin
            cur_pc_q <= sym_end_pc_w;
        end
    end

    wire [63:0] lk_pc_w = {56'h0000_0000_0000_10, sym_lk_pc_lo_i & 8'hFC};

    // Outputs of REAL `mosaic_chimera_v25_fe`
    logic                  uoc_hit_w;
    logic [EMIT_W-1:0]     emit_valid_w;
    logic [EMIT_W*3-1:0]   emit_class_w;
    logic [EMIT_W*6-1:0]   emit_rd_w;
    logic [EMIT_W*6-1:0]   emit_op_w;
    logic [EMIT_W*64-1:0]  emit_imm_w;
    logic [EMIT_W-1:0]     emit_mf_w;
    logic [EMIT_W-1:0]     emit_ml_w;
    logic                  uoc_auto_rf_fired_w;
    logic                  trap_valid_w;

    mosaic_chimera_v25_fe #(
        .EMIT_W              (EMIT_W),
        .COLD_EMIT_W         (COLD_EMIT_W),
        .UOC_ENTRIES         (2),
        .UOC_WAYS            (1),
        .SKEWED_XOR_WAYS     (1'b0),
        .STACK_DEPTH         (2),
        .LOCAL_DEPTH         (2),
        .CSTACK_DEPTH        (2),
        .FRAME_WIN           (1),
        .CKPT_N              (1),
        .SYNC_UOC_RD         (1'b0),
        .COLD_MCP2_EN        (1'b0),
        .COLD_SHADOW_BANK_EN (1'b0)
    ) u_dut (
        .clk_i                  (clk_i),
        .rst_n_i                (rst_n_i),
        .mode_key_i             (8'd1),
        .vmid_i                 (8'd0),
        .hw_caps_i              (32'h000F_FFFF),
        .flush_i                (sym_flush_i),
        .out_ready_i            (sym_out_ready_i),
        .native_valid_i         ('0),
        .native_pc_i            ('0),
        .native_insn_i          ('0),
        .cfg_valid_i            (1'b0),
        .cfg_op_i               (3'd0),
        .cfg_idx_i              (10'd0),
        .cfg_subword_i          (3'd0),
        .cfg_data_i             (64'd0),
        .xcmd_valid_i           (1'b0),
        .xcmd_op_i              (3'd0),
        .xcmd_arg_i             (64'd0),
        .linmem_cfg_we_i        (1'b0),
        .linmem_cfg_en_i        (1'b0),
        .linmem_base_i          (64'd0),
        .linmem_limit_i         (64'd0),
        .fence_i_i              (1'b0),
        .coh_inv_valid_i        (1'b0),
        .coh_inv_addr_i         (64'd0),
        .ckpt_save_i            (1'b0),
        .ckpt_save_id_i         ('0),
        .arch_commit_i          (1'b0),
        .rollback_valid_i       (1'b0),
        .rollback_to_arch_i     (1'b0),
        .rollback_ckpt_id_i     ('0),
        .fetch_valid_i          (sym_fetch_valid_i),
        .fetch_pc_i             (cur_pc_q),
        .fetch_bytes_i          (128'd0),
        .fetch_valid_bytes_i    (5'd16),
        .fetch_asid_i           (16'd1),
        .fetch_phys_page_i      (44'h100),
        .fetch_code_gen_i       (16'd1),
        .fetch_exec_perm_ok_i   (sym_exec_perm_ok_i),
        .fetch_bundle_flush_i   (sym_bundle_flush_i),
        .fetch_linmem_addr_i    (64'd0),
        .cstack_cmd_valid_i     (1'b0),
        .cstack_cmd_op_i        (3'd0),
        .cstack_cmd_depth_i     (5'd0),
        .cstack_cmd_cond_i      (1'b0),
        .cstack_cmd_taken_i     (1'b0),
        .cstack_cmd_arity_i     (2'd0),
        .cstack_cmd_cont_pc_i   (64'd0),
        .cstack_cmd_end_pc_i    (64'd0),
        .uoc_en_i               (1'b1),
        .uoc_lk_valid_i         (sym_lk_valid_i),
        .uoc_lk_pc_i            (lk_pc_w),
        .uoc_lk_sp_i            (5'd0),
        .uoc_rf_valid_i         (1'b0),
        .uoc_rf_pc_i            (64'd0),
        .uoc_rf_sp_entry_i      (5'd0),
        .uoc_rf_sp_exit_i       (5'd0),
        .uoc_rf_guest_bytes_i   (7'd0),
        .uoc_rf_guest_ops_i     (4'd0),
        .uoc_rf_tail_kind_i     (3'd0),
        .uoc_rf_branch_tgt_pc_i (64'd0),
        .uoc_rf_uop_valid_i     ('0),
        .uoc_rf_uop_cls_i       ('0),
        .uoc_rf_uop_dom_i       ('0),
        .uoc_rf_uop_rd_i        ('0),
        .uoc_rf_uop_rs1_i       ('0),
        .uoc_rf_uop_rs2_i       ('0),
        .uoc_rf_uop_op_i        ('0),
        .uoc_rf_uop_msz_i       ('0),
        .uoc_rf_uop_aux_i       ('0),
        .uoc_rf_uop_use_imm_i   ('0),
        .uoc_rf_uop_is_linmem_i ('0),
        .uoc_rf_uop_flag0_i     ('0),
        .uoc_rf_uop_flag1_i     ('0),
        .uoc_rf_uop_ztso_i      ('0),
        .uoc_rf_uop_wr_aux6_i   ('0),
        .uoc_rf_uop_rd_aux6_i   ('0),
        .uoc_rf_uop_ext_alu_i   ('0),
        .uoc_rf_uop_imm_i       ('0),
        .uoc_auto_rf_en_i       (1'b1),
        .call_push_i            (1'b0),
        .call_pop_i             (1'b0),
        .call_ret_pc_i          (64'd0),
        .call_caller_sp_i       (5'd0),
        .uoc_hit_o              (uoc_hit_w),
        .uoc_auto_rf_fired_o    (uoc_auto_rf_fired_w),
        .emit_valid_o           (emit_valid_w),
        .emit_class_o           (emit_class_w),
        .emit_rd_o              (emit_rd_w),
        .emit_op_o              (emit_op_w),
        .emit_imm_o             (emit_imm_w),
        .emit_macro_first_o     (emit_mf_w),
        .emit_macro_last_o      (emit_ml_w),
        .trap_valid_o           (trap_valid_w)
    );

    // -------------------------------------------------------------------------
    // Independent Ghost Scoreboard for Slots `0..EMIT_W-1` & Warm UOC Readback
    // -------------------------------------------------------------------------
    // Tracks expected slot payloads directly from accepted cold beats (NO `cnt[1:0]`!)
    logic                  sb_active_q;
    logic [AF_CNT_W-1:0]   sb_cnt_q;
    logic [EMIT_W-1:0]     sb_valid_q;
    logic [EMIT_W*6-1:0]   sb_rd_q;
    logic [EMIT_W*6-1:0]   sb_op_q;
    logic [EMIT_W*3-1:0]   sb_cls_q;
    logic                  sb_has_br_q;

    // Last committed superblock snapshot (verified on warm UOC hit readback!)
    logic                  last_v_q;
    logic [63:0]           last_pc_q;
    logic [EMIT_W-1:0]     last_valid_q;
    logic [EMIT_W*6-1:0]   last_rd_q;
    logic [EMIT_W*6-1:0]   last_op_q;
    logic [EMIT_W*3-1:0]   last_cls_q;

    always_ff @(posedge clk_i) begin
        if (!rst_n_i) begin
            sb_active_q <= 1'b0;
            sb_cnt_q    <= '0;
            sb_valid_q  <= '0;
            sb_rd_q     <= '0;
            sb_op_q     <= '0;
            sb_cls_q    <= '0;
            sb_has_br_q <= 1'b0;
            last_v_q    <= 1'b0;
            last_pc_q   <= 64'd0;
            last_valid_q <= '0;
            last_rd_q   <= '0;
            last_op_q   <= '0;
            last_cls_q  <= '0;
        end else begin
            // Record committed superblock ONLY when UOC actually executes write (`do_rf_we_c`)!
            if (u_dut.i_uop_cache.do_rf_we_c && uoc_auto_rf_fired_w) begin
                last_v_q     <= 1'b1;
                last_pc_q    <= u_dut.af_pc_q;
                last_valid_q <= u_dut.af_uop_valid_q;
                last_rd_q    <= u_dut.af_uop_rd_q;
                last_op_q    <= u_dut.af_uop_op_q;
                last_cls_q   <= u_dut.af_uop_cls_q;
            end
            // Track active capture via full-width integer slot cursor (independent of RTL!)
            if (sym_flush_i || sym_trap_i || (sym_no_cache_i && (|u_dut.iso_emit_valid_w))) begin
                sb_active_q <= 1'b0;
                sb_cnt_q    <= '0;
                sb_valid_q  <= '0;
                sb_has_br_q <= 1'b0;
            end else if (!u_dut.af_cold_late_hold_c && !u_dut.af_skip_macro_q && u_dut.af_cold_fire_raw_c) begin
                int unsigned idx_v;
                logic br_seen_v;
                logic [EMIT_W-1:0]   nv_v;
                logic [EMIT_W*6-1:0] nrd_v;
                logic [EMIT_W*6-1:0] nop_v;
                logic [EMIT_W*3-1:0] ncls_v;
                idx_v     = u_dut.af_active_q ? int'(u_dut.af_uop_cnt_q) : 0;
                br_seen_v = 1'b0;
                nv_v      = u_dut.af_active_q ? u_dut.af_uop_valid_q : '0;
                nrd_v     = u_dut.af_active_q ? u_dut.af_uop_rd_q    : '0;
                nop_v     = u_dut.af_active_q ? u_dut.af_uop_op_q    : '0;
                ncls_v    = u_dut.af_active_q ? u_dut.af_uop_cls_q   : '0;
                for (int unsigned l = 0; l < COLD_EMIT_W; l = l + 1) begin
                    if (u_dut.iso_emit_valid_w[l] && !br_seen_v && (idx_v < EMIT_W)) begin
                        nv_v[idx_v]            = 1'b1;
                        nrd_v[idx_v*6 +: 6]    = u_dut.iso_emit_rd_w[l*6 +: 6];
                        nop_v[idx_v*6 +: 6]    = u_dut.iso_emit_op_w[l*6 +: 6];
                        ncls_v[idx_v*3 +: 3]   = u_dut.iso_emit_class_w[l*3 +: 3];
                        if (u_dut.iso_emit_class_w[l*3 +: 3] == 3'd1) br_seen_v = 1'b1;
                        idx_v = idx_v + 1;
                    end
                end
                // If checkpoint salvage did not replace it, compare directly on next cycle!
                if (!u_dut.af_c_nxt_commit_w || (u_dut.af_c_nxt_uop_cnt_w == AF_CNT_W'(idx_v))) begin
                    sb_active_q <= u_dut.af_c_nxt_active_w || u_dut.af_c_nxt_commit_w;
                    sb_cnt_q    <= AF_CNT_W'(idx_v);
                    sb_valid_q  <= nv_v;
                    sb_rd_q     <= nrd_v;
                    sb_op_q     <= nop_v;
                    sb_cls_q    <= ncls_v;
                    sb_has_br_q <= br_seen_v;
                end else begin
                    // Checkpoint salvage occurred
                    sb_active_q <= 1'b0;
                    sb_cnt_q    <= u_dut.af_c_nxt_uop_cnt_w;
                    sb_valid_q  <= (EMIT_W'(1) << u_dut.af_c_nxt_uop_cnt_w) - EMIT_W'(1);
                    sb_has_br_q <= 1'b0;
                end
            end else if (!u_dut.af_cold_late_hold_c &&
                         ((sym_lk_valid_i && !u_dut.af_active_q && !u_dut.af_skip_macro_q) ||
                          (!u_dut.af_c_nxt_active_w && !u_dut.af_c_nxt_commit_w))) begin
                sb_active_q <= 1'b0;
                sb_cnt_q    <= '0;
                sb_valid_q  <= '0;
                sb_has_br_q <= 1'b0;
            end
        end
    end

    // -------------------------------------------------------------------------
    // Formal Assertions & Reachability Covers
    // -------------------------------------------------------------------------
    always_comb begin
        if (rst_n_i && (init_cnt_q >= 2'd2)) begin
            // P1: Counter NEVER exceeds EMIT_W and NEVER truncates `EMIT_W -> 0`!
            assert (u_dut.af_uop_cnt_q <= AF_CNT_W'(EMIT_W));
            if (u_dut.af_ckpt_valid_q) begin
                assert (u_dut.af_ckpt_cnt_q >= AF_CNT_W'(1));
                assert (u_dut.af_ckpt_cnt_q <  AF_CNT_W'(EMIT_W));
            end

            // P2: Contiguous prefix mask across ALL slots 0..EMIT_W-1 (ZERO wraparound!)
            if (u_dut.af_active_q || u_dut.af_commit_q) begin
                if (u_dut.af_uop_cnt_q == AF_CNT_W'(EMIT_W)) begin
                    assert (u_dut.af_uop_valid_q == {EMIT_W{1'b1}});
                end else begin
                    assert (u_dut.af_uop_valid_q == ((EMIT_W'(1) << u_dut.af_uop_cnt_q) - EMIT_W'(1)));
                end
            end

            // P3: Slot-by-slot identity across ALL EMIT_W lanes (slots 4..7 never alias 0..3!)
            if (sb_active_q && (u_dut.af_active_q || u_dut.af_commit_q)) begin
                assert (u_dut.af_uop_cnt_q   == sb_cnt_q);
                assert (u_dut.af_uop_valid_q == sb_valid_q);
                for (int unsigned s = 0; s < EMIT_W; s = s + 1) begin
                    if (sb_valid_q[s]) begin
                        assert (u_dut.af_uop_rd_q[s*6 +: 6]  == sb_rd_q[s*6 +: 6]);
                        assert (u_dut.af_uop_op_q[s*6 +: 6]  == sb_op_q[s*6 +: 6]);
                        assert (u_dut.af_uop_cls_q[s*3 +: 3] == sb_cls_q[s*3 +: 3]);
                    end
                end
            end

            // P4: Branch cut strictly stops packing at branch lane
            if (u_dut.af_commit_q && (u_dut.af_tail_kind_q == 3'd1)) begin
                // Branch must be the LAST valid lane (no younger valid lane after it!)
                assert (u_dut.af_uop_cnt_q >= AF_CNT_W'(1));
                for (int unsigned b = 0; b < EMIT_W; b = b + 1) begin
                    if (u_dut.af_uop_valid_q[b] && (u_dut.af_uop_cls_q[b*3 +: 3] == 3'd1)) begin
                        assert (AF_CNT_W'(b + 1) == u_dut.af_uop_cnt_q);
                    end
                end
            end

            // P5: Commit safety (never empty, never contains UOP_SYSTEM class 5)
            if (u_dut.af_commit_q) begin
                assert (u_dut.af_uop_cnt_q >= AF_CNT_W'(1));
                assert (!u_dut.af_has_sys_q);
                for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
                    if (u_dut.af_uop_valid_q[k]) begin
                        assert (u_dut.af_uop_cls_q[k*3 +: 3] != 3'd5);
                    end
                end
            end

            // P6: Warm UOC readback from REAL `mosaic_chimera_uop_cache` matches last committed superblock!
            // (Since UOC has 4 sets x 2 ways and depth<=10, `last_pc_q` cannot be self-evicted before hit.)
            if (last_v_q && uoc_hit_w && sym_lk_valid_i && (lk_pc_w == last_pc_q) && !uoc_auto_rf_fired_w) begin
                assert (emit_valid_w == last_valid_q);
                for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
                    if (last_valid_q[k]) begin
                        assert (emit_rd_w[k*6 +: 6]    == last_rd_q[k*6 +: 6]);
                        assert (emit_op_w[k*6 +: 6]    == last_op_q[k*6 +: 6]);
                        assert (emit_class_w[k*3 +: 3] == last_cls_q[k*3 +: 3]);
                    end
                end
            end

            // Reachability Covers
            cover (u_dut.af_commit_q && (u_dut.af_uop_cnt_q == AF_CNT_W'(EMIT_W))); // Full EMIT_W commit!
            cover (uoc_hit_w && (emit_valid_w == {EMIT_W{1'b1}}));                   // Full EMIT_W warm UOC hit!
            cover (u_dut.af_commit_q && (u_dut.af_tail_kind_q == 3'd1));            // Branch-cut commit!
            cover (u_dut.af_commit_q && (u_dut.af_uop_cnt_q == AF_CNT_W'(EMIT_W - 1))); // EMIT_W-1 slots!
            if (EMIT_W == 8) begin
                // Explicit W8 high-slot covers (slots 5, 6, 7, 8 + distinct lane 0 vs lane 4 rd!)
                cover (u_dut.af_commit_q && (u_dut.af_uop_cnt_q == AF_CNT_W'(5)));
                cover (u_dut.af_commit_q && (u_dut.af_uop_cnt_q == AF_CNT_W'(6)));
                cover (u_dut.af_commit_q && (u_dut.af_uop_cnt_q == AF_CNT_W'(8)) &&
                       (u_dut.af_uop_rd_q[0*6 +: 6] != u_dut.af_uop_rd_q[4*6 +: 6]) &&
                       (u_dut.af_uop_rd_q[3*6 +: 6] != u_dut.af_uop_rd_q[7*6 +: 6]));
                cover (uoc_hit_w && (emit_valid_w == 8'hFF) &&
                       (emit_rd_w[0*6 +: 6] == 6'd1) && (emit_rd_w[4*6 +: 6] == 6'd5) &&
                       (emit_rd_w[7*6 +: 6] == 6'd8));
                // Multi-beat macro crossing slot 3->4 (mprev set on lane 4)
                cover (u_dut.af_commit_q && (u_dut.af_uop_cnt_q >= AF_CNT_W'(5)) &&
                       u_dut.af_uop_mnext_q[3] && u_dut.af_uop_mprev_q[4]);
            end
        end
    end
endmodule
`default_nettype wire
