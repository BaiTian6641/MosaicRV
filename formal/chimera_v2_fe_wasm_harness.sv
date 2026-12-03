// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- Wave 14B-1 SymbiYosys Formal Verification Harness for Unified
// Chimera v2 Frontend Complex (`mosaic_chimera_v2_fe`).
//
// Proves in BOTH BMC (`bmc`) and unbounded k-induction (`prove`) + `cover`
// + negative control (`mutant_bounds` `-DMOSAIC_CHIMERA_MUTANT_SKIP_BOUNDS_CHECK`):
//   P1 (`mode_key_i == 8'd0` Native RVA23 Zero-Overhead Pass-Through):
//      0-cycle native pass-through (`native_out_* == native_*`, `native_ready_o == out_ready_i`),
//      ZERO Chimera emitted uops, ZERO traps / OOB traps / C-Stack traps, `ztso_en_o == 0`,
//      `macro_inflight_o == 0`, `fetch_ready_o == 0`, and frozen `Stack-RAT` + `C-Stack` depth.
//   P2 (Hardware `C-Stack` Depth Safety & 1-Cycle O(1) Rollback):
//      `cstack_sp_o <= CSTACK_DEPTH`, `cstack_arch_sp_o <= CSTACK_DEPTH`, every checkpoint
//      `cstack_ckpt_sp[c] <= CSTACK_DEPTH`. Overflow/underflow trap cleanly without
//      corrupting `cstack_sp_o` and suppress `emit_valid_o`. On `rollback_valid_i`,
//      `cstack_sp_o` restores exact committed or checkpointed depth in 1 cycle O(1).
//   P3 (`Stack-RAT` + 66-Bit `linmem` Zero-OOB-Emission Guarantee & AtomicMacro):
//      `sp_depth_o <= STACK_DEPTH`, `arch_sp_depth_o <= STACK_DEPTH`, all checkpoints
//      `<= STACK_DEPTH`. Whenever `linmem_guard` is active, NO linear-memory uop may
//      ever emit if any Stage-1 linear-memory lane is OOB (incl. 66-bit wrap-around);
//      `oob_trap_o` fires instead (KILLS `MOSAIC_CHIMERA_MUTANT_SKIP_BOUNDS_CHECK`).
//      Strict mutual exclusion `!(trap_valid_o && |emit_valid_o)`, prefix-packed valid,
//      and ZERO store/AMO/MMIO before `macro_last`.
//   P4 (`ztso_en_o` Quiesce & Pack Lifecycle Safety):
//      `ztso_en_o == 1` STRICTLY requires `mode_key_i != 0 && pack_req_ztso_o &&
//      active_valid_o && chimera_entered_o && (pack_state_o == PACK_ACTIVE)`.
//      During `PACK_QUIESCING`: `ztso_en_o == 0`, `freeze_admission_o == 1`, `fetch_ready_o == 0`.

`default_nettype none
`include "mosaic_pkg.sv"

module chimera_v2_fe_wasm_harness #(
    parameter int unsigned EMIT_W          = 4,
    parameter int unsigned CBC_ENTRIES     = 4,
    parameter int unsigned CBC_WAYS        = 2,
    parameter int unsigned LUT_ENTRIES     = 4,
    parameter int unsigned CAM_ENTRIES     = 4,
    parameter int unsigned PROG_ENTRIES    = 4,
    parameter int unsigned PARSE_MAX_STEPS = 8,
    parameter int unsigned TPL_DEPTH       = 8,
    parameter int unsigned STACK_DEPTH     = 8,
    parameter int unsigned LOCAL_DEPTH     = 8,
    parameter int unsigned CKPT_N          = 4,
    parameter int unsigned CSTACK_DEPTH    = 8,
    localparam int unsigned SP_W           = $clog2(STACK_DEPTH + 1),
    localparam int unsigned CKPT_W         = $clog2(CKPT_N),
    localparam int unsigned CSTACK_SP_W    = $clog2(CSTACK_DEPTH + 1)
) (
    input  wire                  clk_i,
    input  wire                  rst_n_i,
    input  wire [7:0]            mode_key_i,
    input  wire [31:0]           hw_caps_i,
    input  wire                  flush_i,
    input  wire                  out_ready_i,

    input  wire [EMIT_W-1:0]     native_valid_i,
    input  wire [EMIT_W*64-1:0]  native_pc_i,
    input  wire [EMIT_W*32-1:0]  native_insn_i,

    input  wire                  cfg_valid_i,
    input  wire [2:0]            cfg_op_i,
    input  wire [9:0]            cfg_idx_i,
    input  wire [2:0]            cfg_subword_i,
    input  wire [63:0]           cfg_data_i,

    input  wire                  xcmd_valid_i,
    input  wire [2:0]            xcmd_op_i,
    input  wire [63:0]           xcmd_arg_i,

    input  wire                  linmem_cfg_we_i,
    input  wire                  linmem_cfg_en_i,
    input  wire [63:0]           linmem_base_i,
    input  wire [63:0]           linmem_limit_i,

    input  wire                  fence_i_i,
    input  wire                  coh_inv_valid_i,
    input  wire [63:0]           coh_inv_addr_i,

    input  wire                  ckpt_save_i,
    input  wire [CKPT_W-1:0]     ckpt_save_id_i,
    input  wire                  arch_commit_i,
    input  wire                  rollback_valid_i,
    input  wire                  rollback_to_arch_i,
    input  wire [CKPT_W-1:0]     rollback_ckpt_id_i,

    input  wire                  fetch_valid_i,
    input  wire [63:0]           fetch_pc_i,
    input  wire [127:0]          fetch_bytes_i,
    input  wire [4:0]            fetch_valid_bytes_i,
    input  wire [15:0]           fetch_asid_i,
    input  wire [43:0]           fetch_phys_page_i,
    input  wire [15:0]           fetch_code_gen_i,
    input  wire                  fetch_exec_perm_ok_i,
    input  wire                  fetch_bundle_flush_i,
    input  wire [63:0]           fetch_linmem_addr_i,

    input  wire                  cstack_cmd_valid_i,
    input  wire [2:0]            cstack_cmd_op_i,
    input  wire [4:0]            cstack_cmd_depth_i,
    input  wire                  cstack_cmd_cond_i,
    input  wire                  cstack_cmd_taken_i,
    input  wire [1:0]            cstack_cmd_arity_i,
    input  wire [63:0]           cstack_cmd_cont_pc_i,
    input  wire [63:0]           cstack_cmd_end_pc_i
);

    localparam logic [2:0] PACK_ACTIVE    = 3'd3;
    localparam logic [2:0] PACK_QUIESCING = 3'd4;

    localparam logic [2:0] UOP_STORE        = 3'd4;
    localparam logic [3:0] TPL_LINMEM_LOAD  = 4'd10;
    localparam logic [3:0] TPL_LINMEM_STORE = 4'd11;
    localparam logic [3:0] TPL_LINMEM_AMO   = 4'd12;
    localparam logic [3:0] TPL_TRAP         = 4'd15;

    localparam logic [2:0] CFOP_NONE       = 3'd0;
    localparam logic [2:0] CFOP_PUSH_BLOCK = 3'd1;
    localparam logic [2:0] CFOP_PUSH_LOOP  = 3'd2;
    localparam logic [2:0] CFOP_PUSH_IF    = 3'd3;
    localparam logic [2:0] CFOP_ELSE       = 3'd4;
    localparam logic [2:0] CFOP_POP_END    = 3'd5;
    localparam logic [2:0] CFOP_BRANCH     = 3'd6;
    localparam logic [2:0] CFOP_CALL_RET   = 3'd7;

    localparam logic [7:0] FAULT_LINMEM_OOB       = 8'd24;
    localparam logic [7:0] FAULT_CSTACK_OVERFLOW  = 8'd26;
    localparam logic [7:0] FAULT_CSTACK_UNDERFLOW = 8'd27;

    // DUT outputs
    wire                            native_ready_o;
    wire [EMIT_W-1:0]               native_out_valid_o;
    wire [EMIT_W*64-1:0]            native_out_pc_o;
    wire [EMIT_W*32-1:0]            native_out_insn_o;
    wire                            cfg_ready_o;
    wire                            cfg_reject_o;
    wire                            xcmd_ready_o;
    wire                            xcmd_ok_o;
    wire                            xcmd_reject_o;
    wire [7:0]                      xcmd_fault_code_o;
    wire                            fetch_ready_o;
    wire                            fetch_consumed_valid_o;
    wire [4:0]                      fetch_consumed_bytes_o;
    wire [2:0]                      fetch_consumed_ops_o;
    wire                            fetch_duc_hit_o;
    wire [EMIT_W-1:0]               emit_valid_o;
    wire [EMIT_W*3-1:0]             emit_class_o;
    wire [EMIT_W*2-1:0]             emit_domain_o;
    wire [EMIT_W*6-1:0]             emit_rd_o;
    wire [EMIT_W*6-1:0]             emit_rs1_o;
    wire [EMIT_W*6-1:0]             emit_rs2_o;
    wire [EMIT_W*6-1:0]             emit_rs3_o;
    wire [EMIT_W*64-1:0]            emit_imm_o;
    wire [EMIT_W*64-1:0]            emit_pc_o;
    wire [EMIT_W*6-1:0]             emit_op_o;
    wire [EMIT_W*3-1:0]             emit_mem_size_o;
    wire [EMIT_W-1:0]               emit_use_imm_o;
    wire [EMIT_W-1:0]               emit_is_amo_o;
    wire [EMIT_W-1:0]               emit_amo_aq_o;
    wire [EMIT_W-1:0]               emit_amo_rl_o;
    wire [EMIT_W-1:0]               emit_ztso_o;
    wire [EMIT_W-1:0]               emit_is_mmio_o;
    wire [EMIT_W-1:0]               emit_is_linmem_o;
    wire [EMIT_W-1:0]               emit_bounds_ok_o;
    wire [EMIT_W-1:0]               emit_is_ext_alu_o;
    wire [EMIT_W-1:0]               emit_wr_aux6_o;
    wire [EMIT_W-1:0]               emit_rd_aux6_o;
    wire [EMIT_W-1:0]               emit_op_flag0_o;
    wire [EMIT_W-1:0]               emit_op_flag1_o;
    wire [EMIT_W*3-1:0]             emit_aux_ctrl_o;
    wire [EMIT_W-1:0]               emit_macro_first_o;
    wire [EMIT_W-1:0]               emit_macro_last_o;
    wire [EMIT_W-1:0]               emit_store_auth_o;
    wire                            cstack_br_valid_o;
    wire [63:0]                     cstack_br_target_o;
    wire [4:0]                      cstack_br_saved_sp_o;
    wire [1:0]                      cstack_br_kind_o;
    wire [1:0]                      cstack_br_arity_o;
    wire [CSTACK_SP_W-1:0]          cstack_sp_o;
    wire [CSTACK_SP_W-1:0]          cstack_arch_sp_o;
    wire [CKPT_N-1:0]               cstack_ckpt_valid_o;
    wire                            cstack_trap_o;
    wire [7:0]                      cstack_trap_code_o;
    wire                            native_bypass_o;
    wire [2:0]                      pack_state_o;
    wire [2:0]                      staged_state_o;
    wire                            active_valid_o;
    wire [31:0]                     active_pack_hash_o;
    wire [7:0]                      decode_epoch_o;
    wire                            chimera_entered_o;
    wire                            freeze_admission_o;
    wire                            pack_req_ztso_o;
    wire                            ztso_en_o;
    wire                            macro_inflight_o;
    wire                            macro_open_o;
    wire                            oob_trap_o;
    wire                            trap_valid_o;
    wire [7:0]                      trap_code_o;
    wire [63:0]                     trap_pc_o;
    wire [63:0]                     trap_tval_o;
    wire [SP_W-1:0]                 sp_depth_o;
    wire [SP_W-1:0]                 arch_sp_depth_o;
    wire [5:0]                      tos_reg_o;
    wire [CKPT_N-1:0]               ckpt_valid_o;
    wire                            linmem_en_o;
    wire [63:0]                     linmem_base_o;
    wire [63:0]                     linmem_limit_o;
    wire [31:0]                     o_duc_hit_ctr_o;
    wire [31:0]                     o_duc_miss_ctr_o;
    wire [31:0]                     o_duc_inv_ctr_o;
    wire [31:0]                     o_parse_cam_hit_ctr_o;
    wire [31:0]                     o_parse_vm_accept_ctr_o;
    wire [31:0]                     o_parse_reject_ctr_o;
    wire [31:0]                     o_guest_op_ctr_o;
    wire [31:0]                     o_emit_uop_ctr_o;
    wire [31:0]                     o_fold_ctr_o;
    wire [31:0]                     o_oob_trap_ctr_o;
    wire [31:0]                     o_rollback_ctr_o;
    wire [31:0]                     o_cstack_push_ctr_o;
    wire [31:0]                     o_cstack_pop_ctr_o;
    wire [31:0]                     o_cstack_rb_ctr_o;
    wire [31:0]                     o_superblock_ctr_o;
    wire [CKPT_N*CSTACK_SP_W-1:0]   f_cstack_ckpt_sp_o;
    wire [EMIT_W-1:0]               f_emit_s1_valid_o;
    wire [EMIT_W-1:0]               f_emit_s1_tpl_ok_o;
    wire [EMIT_W*64-1:0]            f_emit_s1_tpl_rdata_o;
    wire [EMIT_W*64-1:0]            f_emit_s1_f0_o;
    wire [EMIT_W*64-1:0]            f_emit_s1_f1_o;
    wire [STACK_DEPTH*6-1:0]        f_emit_stack_rat_o;
    wire [STACK_DEPTH*6-1:0]        f_emit_arch_rat_o;
    wire [CKPT_N*SP_W-1:0]          f_emit_ckpt_sp_o;
    wire                            f_ctrl_cfg_clear_all_o;
    wire                            f_ctrl_linmem_guard_en_o;
    wire                            f_fe_fault_valid_o;

    mosaic_chimera_v2_fe #(
        .EMIT_W          (EMIT_W),
        .CBC_ENTRIES     (CBC_ENTRIES),
        .CBC_WAYS        (CBC_WAYS),
        .LUT_ENTRIES     (LUT_ENTRIES),
        .CAM_ENTRIES     (CAM_ENTRIES),
        .PROG_ENTRIES    (PROG_ENTRIES),
        .PARSE_MAX_STEPS (PARSE_MAX_STEPS),
        .TPL_DEPTH       (TPL_DEPTH),
        .STACK_DEPTH     (STACK_DEPTH),
        .LOCAL_DEPTH     (LOCAL_DEPTH),
        .CKPT_N          (CKPT_N),
        .CSTACK_DEPTH    (CSTACK_DEPTH)
    ) dut (
        .clk_i                   (clk_i),
        .rst_n_i                 (rst_n_i),
        .mode_key_i              (mode_key_i),
        .hw_caps_i               (hw_caps_i),
        .flush_i                 (flush_i),
        .out_ready_i             (out_ready_i),
        .canon_rat_en_i          (1'b0),
        .addr_mem_fuse_en_i      (1'b0),
        .cold_en_i               (1'b1),
        .native_valid_i          (native_valid_i),
        .native_ready_o          (native_ready_o),
        .native_pc_i             (native_pc_i),
        .native_insn_i           (native_insn_i),
        .native_out_valid_o      (native_out_valid_o),
        .native_out_pc_o         (native_out_pc_o),
        .native_out_insn_o       (native_out_insn_o),
        .cfg_valid_i             (cfg_valid_i),
        .cfg_ready_o             (cfg_ready_o),
        .cfg_op_i                (cfg_op_i),
        .cfg_idx_i               (cfg_idx_i),
        .cfg_subword_i           (cfg_subword_i),
        .cfg_data_i              (cfg_data_i),
        .cfg_reject_o            (cfg_reject_o),
        .xcmd_valid_i            (xcmd_valid_i),
        .xcmd_ready_o            (xcmd_ready_o),
        .xcmd_op_i               (xcmd_op_i),
        .xcmd_arg_i              (xcmd_arg_i),
        .xcmd_ok_o               (xcmd_ok_o),
        .xcmd_reject_o           (xcmd_reject_o),
        .xcmd_fault_code_o       (xcmd_fault_code_o),
        .linmem_cfg_we_i         (linmem_cfg_we_i),
        .linmem_cfg_en_i         (linmem_cfg_en_i),
        .linmem_base_i           (linmem_base_i),
        .linmem_limit_i          (linmem_limit_i),
        .fence_i_i               (fence_i_i),
        .coh_inv_valid_i         (coh_inv_valid_i),
        .coh_inv_addr_i          (coh_inv_addr_i),
        .ckpt_save_i             (ckpt_save_i),
        .ckpt_save_id_i          (ckpt_save_id_i),
        .arch_commit_i           (arch_commit_i),
        .rollback_valid_i        (rollback_valid_i),
        .rollback_to_arch_i      (rollback_to_arch_i),
        .rollback_ckpt_id_i      (rollback_ckpt_id_i),
        .fetch_valid_i           (fetch_valid_i),
        .fetch_ready_o           (fetch_ready_o),
        .fetch_pc_i              (fetch_pc_i),
        .fetch_bytes_i           (fetch_bytes_i),
        .fetch_valid_bytes_i     (fetch_valid_bytes_i),
        .fetch_asid_i            (fetch_asid_i),
        .fetch_phys_page_i       (fetch_phys_page_i),
        .fetch_code_gen_i        (fetch_code_gen_i),
        .fetch_exec_perm_ok_i    (fetch_exec_perm_ok_i),
        .fetch_bundle_flush_i    (fetch_bundle_flush_i),
        .fetch_linmem_addr_i     (fetch_linmem_addr_i),
        .fetch_consumed_valid_o  (fetch_consumed_valid_o),
        .fetch_consumed_bytes_o  (fetch_consumed_bytes_o),
        .fetch_consumed_ops_o    (fetch_consumed_ops_o),
        .fetch_duc_hit_o         (fetch_duc_hit_o),
        .cstack_cmd_valid_i      (cstack_cmd_valid_i),
        .cstack_cmd_op_i         (cstack_cmd_op_i),
        .cstack_cmd_depth_i      (cstack_cmd_depth_i),
        .cstack_cmd_cond_i       (cstack_cmd_cond_i),
        .cstack_cmd_taken_i      (cstack_cmd_taken_i),
        .cstack_cmd_arity_i      (cstack_cmd_arity_i),
        .cstack_cmd_cont_pc_i    (cstack_cmd_cont_pc_i),
        .cstack_cmd_end_pc_i     (cstack_cmd_end_pc_i),
        .emit_valid_o            (emit_valid_o),
        .emit_class_o            (emit_class_o),
        .emit_domain_o           (emit_domain_o),
        .emit_rd_o               (emit_rd_o),
        .emit_rs1_o              (emit_rs1_o),
        .emit_rs2_o              (emit_rs2_o),
        .emit_rs3_o              (emit_rs3_o),
        .emit_imm_o              (emit_imm_o),
        .emit_pc_o               (emit_pc_o),
        .emit_op_o               (emit_op_o),
        .emit_mem_size_o         (emit_mem_size_o),
        .emit_use_imm_o          (emit_use_imm_o),
        .emit_is_amo_o           (emit_is_amo_o),
        .emit_amo_aq_o           (emit_amo_aq_o),
        .emit_amo_rl_o           (emit_amo_rl_o),
        .emit_ztso_o             (emit_ztso_o),
        .emit_is_mmio_o          (emit_is_mmio_o),
        .emit_is_linmem_o        (emit_is_linmem_o),
        .emit_bounds_ok_o        (emit_bounds_ok_o),
        .emit_is_ext_alu_o       (emit_is_ext_alu_o),
        .emit_wr_aux6_o          (emit_wr_aux6_o),
        .emit_rd_aux6_o          (emit_rd_aux6_o),
        .emit_op_flag0_o         (emit_op_flag0_o),
        .emit_op_flag1_o         (emit_op_flag1_o),
        .emit_aux_ctrl_o         (emit_aux_ctrl_o),
        .emit_macro_first_o      (emit_macro_first_o),
        .emit_macro_last_o       (emit_macro_last_o),
        .emit_store_auth_o       (emit_store_auth_o),
        .cstack_br_valid_o       (cstack_br_valid_o),
        .cstack_br_target_o      (cstack_br_target_o),
        .cstack_br_saved_sp_o    (cstack_br_saved_sp_o),
        .cstack_br_kind_o        (cstack_br_kind_o),
        .cstack_br_arity_o       (cstack_br_arity_o),
        .cstack_sp_o             (cstack_sp_o),
        .cstack_arch_sp_o        (cstack_arch_sp_o),
        .cstack_ckpt_valid_o     (cstack_ckpt_valid_o),
        .cstack_trap_o           (cstack_trap_o),
        .cstack_trap_code_o      (cstack_trap_code_o),
        .native_bypass_o         (native_bypass_o),
        .pack_state_o            (pack_state_o),
        .staged_state_o          (staged_state_o),
        .active_valid_o          (active_valid_o),
        .active_pack_hash_o      (active_pack_hash_o),
        .decode_epoch_o          (decode_epoch_o),
        .chimera_entered_o       (chimera_entered_o),
        .freeze_admission_o      (freeze_admission_o),
        .pack_req_ztso_o         (pack_req_ztso_o),
        .ztso_en_o               (ztso_en_o),
        .macro_inflight_o        (macro_inflight_o),
        .macro_open_o            (macro_open_o),
        .oob_trap_o              (oob_trap_o),
        .trap_valid_o            (trap_valid_o),
        .trap_code_o             (trap_code_o),
        .trap_pc_o               (trap_pc_o),
        .trap_tval_o             (trap_tval_o),
        .sp_depth_o              (sp_depth_o),
        .arch_sp_depth_o         (arch_sp_depth_o),
        .tos_reg_o               (tos_reg_o),
        .ckpt_valid_o            (ckpt_valid_o),
        .linmem_en_o             (linmem_en_o),
        .linmem_base_o           (linmem_base_o),
        .linmem_limit_o          (linmem_limit_o),
        .o_duc_hit_ctr_o         (o_duc_hit_ctr_o),
        .o_duc_miss_ctr_o        (o_duc_miss_ctr_o),
        .o_duc_inv_ctr_o         (o_duc_inv_ctr_o),
        .o_parse_cam_hit_ctr_o   (o_parse_cam_hit_ctr_o),
        .o_parse_vm_accept_ctr_o (o_parse_vm_accept_ctr_o),
        .o_parse_reject_ctr_o    (o_parse_reject_ctr_o),
        .o_guest_op_ctr_o        (o_guest_op_ctr_o),
        .o_emit_uop_ctr_o        (o_emit_uop_ctr_o),
        .o_fold_ctr_o            (o_fold_ctr_o),
        .o_oob_trap_ctr_o        (o_oob_trap_ctr_o),
        .o_rollback_ctr_o        (o_rollback_ctr_o),
        .o_cstack_push_ctr_o     (o_cstack_push_ctr_o),
        .o_cstack_pop_ctr_o      (o_cstack_pop_ctr_o),
        .o_cstack_rb_ctr_o       (o_cstack_rb_ctr_o),
        .o_superblock_ctr_o      (o_superblock_ctr_o),
        .f_cstack_ckpt_sp_o      (f_cstack_ckpt_sp_o),
        .f_emit_s1_valid_o       (f_emit_s1_valid_o),
        .f_emit_s1_tpl_ok_o      (f_emit_s1_tpl_ok_o),
        .f_emit_s1_tpl_rdata_o   (f_emit_s1_tpl_rdata_o),
        .f_emit_s1_f0_o          (f_emit_s1_f0_o),
        .f_emit_s1_f1_o          (f_emit_s1_f1_o),
        .f_emit_stack_rat_o      (f_emit_stack_rat_o),
        .f_emit_arch_rat_o       (f_emit_arch_rat_o),
        .f_emit_ckpt_sp_o        (f_emit_ckpt_sp_o),
        .f_ctrl_cfg_clear_all_o  (f_ctrl_cfg_clear_all_o),
        .f_ctrl_linmem_guard_en_o(f_ctrl_linmem_guard_en_o),
        .f_fe_fault_valid_o      (f_fe_fault_valid_o)
    );

    // -------------------------------------------------------------------------
    // Reset discipline & k-induction past tracker
    // -------------------------------------------------------------------------
    reg f_past_valid = 1'b0;
    always @(posedge clk_i) begin
        f_past_valid <= 1'b1;
    end

    always @(*) begin
        if (!f_past_valid) begin
            assume (!rst_n_i);
        end
    end

    // Independent 66-bit OOB reference check on Stage-1 emitter lanes
    function automatic [5:0] ref_access_bytes(input [2:0] sz);
        case (sz)
            3'd0:    ref_access_bytes = 6'd1;
            3'd1:    ref_access_bytes = 6'd2;
            3'd2:    ref_access_bytes = 6'd4;
            3'd3:    ref_access_bytes = 6'd8;
            3'd4:    ref_access_bytes = 6'd16;
            3'd5:    ref_access_bytes = 6'd32;
            default: ref_access_bytes = 6'd0;
        endcase
    endfunction

    reg [EMIT_W-1:0] ref_lane_is_lm;
    reg [EMIT_W-1:0] ref_lane_oob;
    reg [EMIT_W-1:0] ref_lane_pre_oob_trap;
    reg              ref_first_is_oob;
    integer          li;

    always @(*) begin
        ref_lane_is_lm        = {EMIT_W{1'b0}};
        ref_lane_oob          = {EMIT_W{1'b0}};
        ref_lane_pre_oob_trap = {EMIT_W{1'b0}};
        ref_first_is_oob      = 1'b0;

        for (li = 0; li < EMIT_W; li = li + 1) begin : blk_ref_oob
            reg [63:0] w_v;
            reg [3:0]  kind_v;
            reg        use_imm_v;
            reg [2:0]  aux_v;
            reg [31:0] imm32_v;
            reg [5:0]  ab_v;
            reg [63:0] f0_v;
            reg [63:0] f1_v;
            reg [63:0] soff_v;
            reg [65:0] end_off_v;
            reg        lm_v;
            reg        oob_v;

            w_v       = f_emit_s1_tpl_rdata_o[li*64 +: 64];
            kind_v    = w_v[3:0];
            use_imm_v = w_v[10];
            aux_v     = w_v[24:22];
            imm32_v   = w_v[63:32];
            ab_v      = ref_access_bytes(aux_v);
            f0_v      = f_emit_s1_f0_o[li*64 +: 64];
            f1_v      = f_emit_s1_f1_o[li*64 +: 64];
            soff_v    = use_imm_v ? {32'd0, imm32_v} : f1_v;
            end_off_v = {2'b00, f0_v} + {2'b00, soff_v} + {60'd0, ab_v};

            lm_v = f_emit_s1_valid_o[li] && f_emit_s1_tpl_ok_o[li] &&
                   ((kind_v == TPL_LINMEM_LOAD) ||
                    (kind_v == TPL_LINMEM_STORE) ||
                    (kind_v == TPL_LINMEM_AMO));
            oob_v = lm_v && (!linmem_en_o || (ab_v == 6'd0) || (end_off_v > {2'b00, linmem_limit_o}));

            ref_lane_is_lm[li]        = lm_v;
            ref_lane_oob[li]          = oob_v;
            ref_lane_pre_oob_trap[li] = f_emit_s1_valid_o[li] &&
                                        (!f_emit_s1_tpl_ok_o[li] || (kind_v == TPL_TRAP));
        end

        // Lane 0 OOB is strictly first (no earlier lane can preempt it)
        ref_first_is_oob = ref_lane_oob[0] && !ref_lane_pre_oob_trap[0];
    end

    // Reference C-Stack rollback expectation
    reg [CSTACK_SP_W-1:0] ref_cs_rb_sp;
    integer               ci;
    always @(*) begin
        ref_cs_rb_sp = cstack_arch_sp_o;
        for (ci = 0; ci < CKPT_N; ci = ci + 1) begin
            if (!rollback_to_arch_i && cstack_ckpt_valid_o[ci] &&
                (rollback_ckpt_id_i == CKPT_W'(ci))) begin
                ref_cs_rb_sp = f_cstack_ckpt_sp_o[ci*CSTACK_SP_W +: CSTACK_SP_W];
            end
        end
    end

    // Reference Stack-RAT rollback expectation
    reg [SP_W-1:0] ref_sr_rb_sp;
    always @(*) begin
        ref_sr_rb_sp = arch_sp_depth_o;
        for (ci = 0; ci < CKPT_N; ci = ci + 1) begin
            if (!rollback_to_arch_i && ckpt_valid_o[ci] &&
                (rollback_ckpt_id_i == CKPT_W'(ci))) begin
                ref_sr_rb_sp = f_emit_ckpt_sp_o[ci*SP_W +: SP_W];
            end
        end
    end

    // -------------------------------------------------------------------------
    // Combinational & Sequential Safety Assertions (BMC + Unbounded Prove)
    // -------------------------------------------------------------------------
    integer k;
    always @(posedge clk_i) begin
        if (rst_n_i) begin
            // -----------------------------------------------------------------
            // P1: mode_key == 0 Native RVA23 Zero-Overhead Pass-Through
            // -----------------------------------------------------------------
            assert (native_bypass_o == (mode_key_i == 8'd0));
            if (mode_key_i == 8'd0) begin
                assert (native_out_valid_o == native_valid_i);
                assert (native_out_pc_o    == native_pc_i);
                assert (native_out_insn_o  == native_insn_i);
                assert (native_ready_o     == out_ready_i);
                assert (emit_valid_o       == {EMIT_W{1'b0}});
                assert (!trap_valid_o);
                assert (!oob_trap_o);
                assert (!ztso_en_o);
                assert (!macro_inflight_o);
                assert (!fetch_ready_o);
                assert (!cstack_trap_o);
                assert (!cstack_br_valid_o);
            end else begin
                assert (native_out_valid_o == {EMIT_W{1'b0}});
                assert (!native_ready_o);
            end

            // -----------------------------------------------------------------
            // P2: Hardware C-Stack Depth Bounds Safety & 1-Cycle O(1) Rollback
            // -----------------------------------------------------------------
            assert (cstack_sp_o      <= CSTACK_SP_W'(CSTACK_DEPTH));
            assert (cstack_arch_sp_o <= CSTACK_SP_W'(CSTACK_DEPTH));
            for (k = 0; k < CKPT_N; k = k + 1) begin
                assert (f_cstack_ckpt_sp_o[k*CSTACK_SP_W +: CSTACK_SP_W] <= CSTACK_SP_W'(CSTACK_DEPTH));
            end

            if (!native_bypass_o && !flush_i && !rollback_valid_i && cstack_cmd_valid_i) begin
                // Push at full depth must trap OVERFLOW
                if (((cstack_cmd_op_i == CFOP_PUSH_BLOCK) ||
                     (cstack_cmd_op_i == CFOP_PUSH_LOOP)  ||
                     (cstack_cmd_op_i == CFOP_PUSH_IF)    ||
                     ((cstack_cmd_op_i == CFOP_CALL_RET) && !cstack_cmd_cond_i)) &&
                    (cstack_sp_o == CSTACK_SP_W'(CSTACK_DEPTH)) &&
                    !f_ctrl_cfg_clear_all_o) begin
                    assert (cstack_trap_o);
                    assert (cstack_trap_code_o == FAULT_CSTACK_OVERFLOW);
                    assert (emit_valid_o == {EMIT_W{1'b0}});
                end
                // Pop/Else/Ret at empty depth must trap UNDERFLOW
                if (((cstack_cmd_op_i == CFOP_ELSE) ||
                     (cstack_cmd_op_i == CFOP_POP_END) ||
                     ((cstack_cmd_op_i == CFOP_CALL_RET) && cstack_cmd_cond_i)) &&
                    (cstack_sp_o == {CSTACK_SP_W{1'b0}}) &&
                    !f_ctrl_cfg_clear_all_o) begin
                    assert (cstack_trap_o);
                    assert (cstack_trap_code_o == FAULT_CSTACK_UNDERFLOW);
                    assert (emit_valid_o == {EMIT_W{1'b0}});
                end
                // Branch with relative depth >= cstack_sp_o must trap UNDERFLOW
                if ((cstack_cmd_op_i == CFOP_BRANCH) &&
                    ({2'b00, cstack_cmd_depth_i} >= {1'b0, 6'(cstack_sp_o)}) &&
                    !f_ctrl_cfg_clear_all_o) begin
                    assert (cstack_trap_o);
                    assert (cstack_trap_code_o == FAULT_CSTACK_UNDERFLOW);
                    assert (emit_valid_o == {EMIT_W{1'b0}});
                end
            end

            // -----------------------------------------------------------------
            // P3: Stack-RAT Depth + 66-Bit LinMem Zero-OOB Emission & Framing
            // -----------------------------------------------------------------
            assert (sp_depth_o      <= SP_W'(STACK_DEPTH));
            assert (arch_sp_depth_o <= SP_W'(STACK_DEPTH));
            for (k = 0; k < CKPT_N; k = k + 1) begin
                assert (f_emit_ckpt_sp_o[k*SP_W +: SP_W] <= SP_W'(STACK_DEPTH));
            end

            // Mutual exclusion between traps and emitted native uops
            assert (!(trap_valid_o && (|emit_valid_o)));
            assert (!(oob_trap_o   && (|emit_valid_o)));

            // Prefix-packed emission & AtomicMacro I04-I06 side-effect safety
            for (k = 0; k < EMIT_W; k = k + 1) begin
                if (k > 0) begin
                    assert (!emit_valid_o[k] || emit_valid_o[k-1]);
                end
                if (emit_valid_o[k]) begin
                    if (emit_is_linmem_o[k]) begin
                        assert (emit_bounds_ok_o[k]);
                    end
                    if ((emit_class_o[k*3 +: 3] == UOP_STORE) ||
                        emit_is_amo_o[k] || emit_is_mmio_o[k] || emit_store_auth_o[k]) begin
                        assert (emit_macro_last_o[k]);
                    end
                end
            end

            // Zero OOB Linear-Memory Escape (KILLS MOSAIC_CHIMERA_MUTANT_SKIP_BOUNDS_CHECK!)
            if (!native_bypass_o && !flush_i && !rollback_valid_i && !cstack_trap_o &&
                !f_ctrl_cfg_clear_all_o && !f_fe_fault_valid_o &&
                f_ctrl_linmem_guard_en_o && (|ref_lane_oob)) begin
                assert (emit_valid_o == {EMIT_W{1'b0}});
                if (ref_first_is_oob) begin
                    assert (oob_trap_o);
                    assert (trap_valid_o);
                    assert (trap_code_o == FAULT_LINMEM_OOB);
                end
            end

            // -----------------------------------------------------------------
            // P4: ztso_en_o Strict Quiesce & Pack Lifecycle Invariants
            // -----------------------------------------------------------------
            if (ztso_en_o) begin
                assert (mode_key_i != 8'd0);
                assert (pack_req_ztso_o);
                assert (active_valid_o);
                assert (chimera_entered_o);
                assert (pack_state_o == PACK_ACTIVE);
            end
            if (pack_state_o == PACK_QUIESCING) begin
                assert (!ztso_en_o);
                assert (freeze_admission_o);
                assert (!fetch_ready_o);
            end
        end

        // Sequential transitions across clock edges
        if (f_past_valid && rst_n_i && $past(rst_n_i)) begin
            // P1: Native RVA23 bypass freezes Stack-RAT & C-Stack (when no cfg_clear)
            if ($past(mode_key_i == 8'd0) && !$past(f_ctrl_cfg_clear_all_o)) begin
                assert (sp_depth_o      == $past(sp_depth_o));
                assert (arch_sp_depth_o == $past(arch_sp_depth_o));
                assert (cstack_sp_o     == $past(cstack_sp_o));
                assert (cstack_arch_sp_o == $past(cstack_arch_sp_o));
                assert (o_guest_op_ctr_o == $past(o_guest_op_ctr_o));
                assert (o_emit_uop_ctr_o == $past(o_emit_uop_ctr_o));
            end

            // P2 & P3: 1-Cycle O(1) Unified Rollback of BOTH C-Stack & Stack-RAT
            if ($past(rollback_valid_i) && !$past(mode_key_i == 8'd0) &&
                !$past(f_ctrl_cfg_clear_all_o)) begin
                assert (cstack_sp_o == $past(ref_cs_rb_sp));
                assert (sp_depth_o  == $past(ref_sr_rb_sp));
                assert (!macro_open_o);
            end

            // P2: C-Stack trap preserves cstack_sp_o identically
            if ($past(cstack_trap_o) && !$past(rollback_valid_i) &&
                !$past(f_ctrl_cfg_clear_all_o)) begin
                assert (cstack_sp_o == $past(cstack_sp_o));
            end
        end
    end

    // -------------------------------------------------------------------------
    // Reachability Cover Witness Points (`FORMAL_COVER`)
    // -------------------------------------------------------------------------
`ifdef FORMAL_COVER
    always @(posedge clk_i) begin
        if (rst_n_i) begin
            // Cover 1: mode_key == 0 native RVA23 4-wide bypass
            cover (native_bypass_o && (native_out_valid_o == 4'b1111));
            // Cover 2: Active Chimera v2 pack with ztso_en_o == 1
            cover (ztso_en_o && (pack_state_o == PACK_ACTIVE));
            // Cover 3: C-Stack push -> branch resolution -> O(1) rollback
            cover (cstack_br_valid_o && (cstack_sp_o >= 4'd2));
            cover (f_past_valid && $past(rollback_valid_i) && (o_cstack_rb_ctr_o >= 32'd1));
            // Cover 4: C-Stack overflow and underflow traps
            cover (cstack_trap_o && (cstack_trap_code_o == FAULT_CSTACK_OVERFLOW));
            cover (cstack_trap_o && (cstack_trap_code_o == FAULT_CSTACK_UNDERFLOW));
            // Cover 5: Hardware OOB trap with zero emitted uops
            cover (oob_trap_o && (emit_valid_o == {EMIT_W{1'b0}}));
            // Cover 6: Live end-to-end emission of native RVA23 uop from Chimera v2
            cover (!native_bypass_o && (|emit_valid_o));
        end
    end
`endif

endmodule : chimera_v2_fe_wasm_harness

`default_nettype wire
