// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- Wave 14A-3 SymbiYosys Formal Verification Harness for Chimera v2
// Native Micro-Op Emitter (`mosaic_chimera_emitter`) + Pack Control (`mosaic_chimera_ctrl`).
//
// Proves in BOTH BMC (`bmc`) and unbounded k-induction (`prove`):
//   P1 (Zero OOB Linear-Memory Escape, incl. 32b/64b Wrap-Around):
//      Whenever `linmem_guard_en_i == 1`, NO linear-memory uop (`LOAD`/`STORE`/`AMO`)
//      may ever be emitted if its 66-bit unsigned end offset
//      `{2'b0, base_off} + {2'b0, static_off} + {60'd0, access_bytes}` exceeds
//      `{2'b0, linmem_limit}` or `!linmem_en` or `access_bytes == 0`.
//      KILLS `-DMOSAIC_CHIMERA_MUTANT_SKIP_BOUNDS_CHECK` (`mutant_bounds`).
//   P2 (Exact Stack-RAT Depth Invariant & 1-Cycle O(1) Rollback):
//      `sp_depth_o <= STACK_DEPTH`, `arch_sp_depth_o <= STACK_DEPTH`, and
//      every checkpoint slot `ckpt_sp <= STACK_DEPTH`. On `rollback_valid_i`,
//      `Stack-RAT` restores exact committed or checkpointed depth/rat/dom in
//      1 cycle (O(1)) with zero emitted uops and `macro_open_o == 0`.
//   P3 (AtomicMacro Framing `{macro_first, macro_last}` & I04-I06 Store/MMIO Rule):
//      Emitted lanes are prefix-packed with unbroken balanced `{macro_first,
//      macro_last}` transitions across lanes and cycles; ZERO store/AMO/MMIO
//      uop or `emit_store_auth_o` ever fires before `macro_last == 1`; mutual
//      exclusion between `trap_valid_o` and `|emit_valid_o`.
//   P4 (Native RVA23 Zero-Overhead Bypass, `mode_key_i == 8'd0`):
//      Zero emitted uops, zero traps, zero `macro_inflight_o`, zero `in_ready_o`,
//      and frozen `Stack-RAT` & telemetry counters.
//   P5 (`mosaic_chimera_ctrl` Chimera v2 `pack_req_ztso` & `CAP_*` Validation):
//      `XCMD_VALIDATE` rejects packs requiring `CAP_ZTSO`/`CAP_STACK_RAT`/
//      `CAP_LINMEM_GUARD` when absent from `hw_caps_i`; `ztso_en_o` is strictly
//      gated on `PACK_ACTIVE && active_valid && chimera_entered` (zero mixed
//      RVWMO/Ztso window across `PACK_QUIESCING`).

`default_nettype none
`include "mosaic_pkg.sv"

module chimera_v2_wasm_sandbox_harness #(
    parameter int unsigned EMIT_W      = 4,
    parameter int unsigned TPL_DEPTH   = 8,
    parameter int unsigned STACK_DEPTH = 16,
    parameter int unsigned LOCAL_DEPTH = 16,
    parameter int unsigned CKPT_N      = 4,
    localparam int unsigned TPL_IDX_W  = $clog2(TPL_DEPTH),
    localparam int unsigned SP_W       = $clog2(STACK_DEPTH + 1),
    localparam int unsigned CKPT_W     = $clog2(CKPT_N),
    localparam int unsigned RAT_VEC_W  = STACK_DEPTH * 6,
    localparam int unsigned DOM_VEC_W  = STACK_DEPTH * 2
) (
    input  wire                        clk_i,
    input  wire                        rst_n_i,

    // Emitter inputs
    input  wire [7:0]                  mode_key_i,
    input  wire                        active_valid_i,
    input  wire                        chimera_entered_i,
    input  wire                        ztso_en_i,
    input  wire                        stack_rat_en_i,
    input  wire                        linmem_guard_en_i,
    input  wire                        flush_i,
    input  wire                        out_ready_i,
    input  wire                        cfg_clear_all_i,
    input  wire                        cfg_tpl_we_i,
    input  wire [TPL_IDX_W-1:0]        cfg_tpl_idx_i,
    input  wire [63:0]                 cfg_tpl_wdata_i,
    input  wire                        linmem_cfg_we_i,
    input  wire                        linmem_cfg_en_i,
    input  wire [63:0]                 linmem_base_i,
    input  wire [63:0]                 linmem_limit_i,
    input  wire                        ckpt_save_i,
    input  wire [CKPT_W-1:0]           ckpt_save_id_i,
    input  wire                        arch_commit_i,
    input  wire                        rollback_valid_i,
    input  wire                        rollback_to_arch_i,
    input  wire [CKPT_W-1:0]           rollback_ckpt_id_i,
    input  wire [EMIT_W-1:0]           in_valid_i,
    input  wire [EMIT_W*TPL_IDX_W-1:0] in_tpl_id_i,
    input  wire [EMIT_W*64-1:0]        in_pc_i,
    input  wire [EMIT_W*5-1:0]         in_len_i,
    input  wire [EMIT_W*64-1:0]        in_field0_i,
    input  wire [EMIT_W*64-1:0]        in_field1_i,

    // Pack control inputs
    input  wire [31:0]                 ctrl_hw_caps_i,
    input  wire                        ctrl_macro_inflight_i,
    input  wire                        ctrl_cbc_inv_ack_i,
    input  wire                        ctrl_cfg_valid_i,
    input  wire [1:0]                  ctrl_cfg_op_i,
    input  wire [9:0]                  ctrl_cfg_idx_i,
    input  wire [2:0]                  ctrl_cfg_subword_i,
    input  wire [63:0]                 ctrl_cfg_data_i,
    input  wire                        ctrl_xcmd_valid_i,
    input  wire [2:0]                  ctrl_xcmd_op_i,
    input  wire [63:0]                 ctrl_xcmd_arg_i
);

    // Local encodings matching DUT specification
    localparam logic [2:0] UOP_STORE        = 3'd4;
    localparam logic [3:0] TPL_LINMEM_LOAD  = 4'd10;
    localparam logic [3:0] TPL_LINMEM_STORE = 4'd11;
    localparam logic [3:0] TPL_LINMEM_AMO   = 4'd12;
    localparam logic [3:0] TPL_TRAP         = 4'd15;

    localparam logic [7:0] FAULT_LINMEM_OOB         = 8'd24;
    localparam logic [7:0] FAULT_CTRL_BAD_HASH      = 8'd13;
    localparam logic [7:0] FAULT_CTRL_CAPS_MISMATCH = 8'd14;

    localparam logic [1:0] CFG_MANIFEST   = 2'd3;
    localparam logic [2:0] PACK_STAGED    = 3'd1;
    localparam logic [2:0] PACK_ACTIVE    = 3'd3;
    localparam logic [2:0] PACK_QUIESCING = 3'd4;
    localparam logic [2:0] XCMD_STAGE     = 3'd1;
    localparam logic [2:0] XCMD_VALIDATE  = 3'd2;

    localparam logic [31:0] CAP_ZTSO         = 32'h0000_0100;
    localparam logic [31:0] CAP_STACK_RAT    = 32'h0000_4000;
    localparam logic [31:0] CAP_LINMEM_GUARD = 32'h0000_8000;

    // -------------------------------------------------------------------------
    // DUT 1: mosaic_chimera_emitter
    // -------------------------------------------------------------------------
    wire                        in_ready_o;
    wire [EMIT_W-1:0]           emit_valid_o;
    wire [EMIT_W*3-1:0]         emit_class_o;
    wire [EMIT_W*2-1:0]         emit_domain_o;
    wire [EMIT_W*6-1:0]         emit_rd_o;
    wire [EMIT_W*6-1:0]         emit_rs1_o;
    wire [EMIT_W*6-1:0]         emit_rs2_o;
    wire [EMIT_W*6-1:0]         emit_rs3_o;
    wire [EMIT_W*64-1:0]        emit_imm_o;
    wire [EMIT_W*64-1:0]        emit_pc_o;
    wire [EMIT_W*6-1:0]         emit_op_o;
    wire [EMIT_W*3-1:0]         emit_mem_size_o;
    wire [EMIT_W-1:0]           emit_use_imm_o;
    wire [EMIT_W-1:0]           emit_is_amo_o;
    wire [EMIT_W-1:0]           emit_amo_aq_o;
    wire [EMIT_W-1:0]           emit_amo_rl_o;
    wire [EMIT_W-1:0]           emit_ztso_o;
    wire [EMIT_W-1:0]           emit_is_mmio_o;
    wire [EMIT_W-1:0]           emit_is_linmem_o;
    wire [EMIT_W-1:0]           emit_bounds_ok_o;
    wire [EMIT_W-1:0]           emit_is_ext_alu_o;
    wire [EMIT_W-1:0]           emit_wr_aux6_o;
    wire [EMIT_W-1:0]           emit_rd_aux6_o;
    wire [EMIT_W-1:0]           emit_op_flag0_o;
    wire [EMIT_W-1:0]           emit_op_flag1_o;
    wire [EMIT_W*3-1:0]         emit_aux_ctrl_o;
    wire [EMIT_W-1:0]           emit_macro_first_o;
    wire [EMIT_W-1:0]           emit_macro_last_o;
    wire [EMIT_W-1:0]           emit_store_auth_o;

    wire                        native_bypass_o;
    wire                        macro_inflight_o;
    wire                        macro_open_o;
    wire                        trap_valid_o;
    wire [7:0]                  trap_code_o;
    wire [63:0]                 trap_pc_o;
    wire [63:0]                 trap_tval_o;
    wire [SP_W-1:0]             sp_depth_o;
    wire [SP_W-1:0]             arch_sp_depth_o;
    wire [5:0]                  tos_reg_o;
    wire [CKPT_N-1:0]           ckpt_valid_o;
    wire [63:0]                 linmem_base_o;
    wire [63:0]                 linmem_limit_o;
    wire                        linmem_en_o;
    wire [31:0]                 o_guest_op_ctr_o;
    wire [31:0]                 o_emit_uop_ctr_o;
    wire [31:0]                 o_fold_ctr_o;
    wire [31:0]                 o_oob_trap_ctr_o;
    wire [31:0]                 o_rollback_ctr_o;

    wire [EMIT_W-1:0]           f_s1_valid_o;
    wire [EMIT_W-1:0]           f_s1_tpl_ok_o;
    wire                        f_s1_advance_o;
    wire [EMIT_W*64-1:0]        f_s1_tpl_rdata_o;
    wire [EMIT_W*64-1:0]        f_s1_f0_o;
    wire [EMIT_W*64-1:0]        f_s1_f1_o;
    wire [RAT_VEC_W-1:0]        f_stack_rat_o;
    wire [DOM_VEC_W-1:0]        f_stack_dom_o;
    wire [RAT_VEC_W-1:0]        f_arch_rat_o;
    wire [DOM_VEC_W-1:0]        f_arch_dom_o;
    wire [CKPT_N*SP_W-1:0]      f_ckpt_sp_o;
    wire [CKPT_N*RAT_VEC_W-1:0] f_ckpt_rat_o;
    wire [CKPT_N*DOM_VEC_W-1:0] f_ckpt_dom_o;

    mosaic_chimera_emitter #(
        .EMIT_W              (EMIT_W),
        .TPL_DEPTH           (TPL_DEPTH),
        .STACK_DEPTH         (STACK_DEPTH),
        .LOCAL_DEPTH         (LOCAL_DEPTH),
        .CKPT_N              (CKPT_N),
        .COLD_SHADOW_BANK_EN (1'b0)
    ) u_emit (
        .clk_i              (clk_i),
        .rst_n_i            (rst_n_i),
        .mode_key_i         (mode_key_i),
        .active_valid_i     (active_valid_i),
        .chimera_entered_i  (chimera_entered_i),
        .ztso_en_i          (ztso_en_i),
        .stack_rat_en_i     (stack_rat_en_i),
        .linmem_guard_en_i  (linmem_guard_en_i),
        .flush_i            (flush_i),
        .out_ready_i        (out_ready_i),
        .canon_rat_en_i     (1'b0),
        .xor_zero_elim_en_i (1'b0),
        .addr_mem_fuse_en_i (1'b0),
        .cold_en_i          (1'b1),
        .cfg_clear_all_i    (cfg_clear_all_i),
        .cfg_tpl_we_i       (cfg_tpl_we_i),
        .cfg_tpl_idx_i      (cfg_tpl_idx_i),
        .cfg_tpl_wdata_i    (cfg_tpl_wdata_i),
        .linmem_cfg_we_i    (linmem_cfg_we_i),
        .linmem_cfg_en_i    (linmem_cfg_en_i),
        .linmem_base_i      (linmem_base_i),
        .linmem_limit_i     (linmem_limit_i),
        .ckpt_save_i        (ckpt_save_i),
        .ckpt_save_id_i     (ckpt_save_id_i),
        .arch_commit_i      (arch_commit_i),
        .rollback_valid_i   (rollback_valid_i),
        .rollback_to_arch_i (rollback_to_arch_i),
        .rollback_ckpt_id_i (rollback_ckpt_id_i),
        .in_valid_i         (in_valid_i),
        .in_ready_o         (in_ready_o),
        .in_tpl_id_i        (in_tpl_id_i),
        .in_pc_i            (in_pc_i),
        .in_len_i           (in_len_i),
        .in_field0_i        (in_field0_i),
        .in_field1_i        (in_field1_i),
        .emit_valid_o       (emit_valid_o),
        .emit_class_o       (emit_class_o),
        .emit_domain_o      (emit_domain_o),
        .emit_rd_o          (emit_rd_o),
        .emit_rs1_o         (emit_rs1_o),
        .emit_rs2_o         (emit_rs2_o),
        .emit_rs3_o         (emit_rs3_o),
        .emit_imm_o         (emit_imm_o),
        .emit_pc_o          (emit_pc_o),
        .emit_op_o          (emit_op_o),
        .emit_mem_size_o    (emit_mem_size_o),
        .emit_use_imm_o     (emit_use_imm_o),
        .emit_is_amo_o      (emit_is_amo_o),
        .emit_amo_aq_o      (emit_amo_aq_o),
        .emit_amo_rl_o      (emit_amo_rl_o),
        .emit_ztso_o        (emit_ztso_o),
        .emit_is_mmio_o     (emit_is_mmio_o),
        .emit_is_linmem_o   (emit_is_linmem_o),
        .emit_bounds_ok_o   (emit_bounds_ok_o),
        .emit_is_ext_alu_o  (emit_is_ext_alu_o),
        .emit_wr_aux6_o     (emit_wr_aux6_o),
        .emit_rd_aux6_o     (emit_rd_aux6_o),
        .emit_op_flag0_o    (emit_op_flag0_o),
        .emit_op_flag1_o    (emit_op_flag1_o),
        .emit_aux_ctrl_o    (emit_aux_ctrl_o),
        .emit_macro_first_o (emit_macro_first_o),
        .emit_macro_last_o  (emit_macro_last_o),
        .emit_store_auth_o  (emit_store_auth_o),
        .native_bypass_o    (native_bypass_o),
        .macro_inflight_o   (macro_inflight_o),
        .macro_open_o       (macro_open_o),
        .trap_valid_o       (trap_valid_o),
        .trap_code_o        (trap_code_o),
        .trap_pc_o          (trap_pc_o),
        .trap_tval_o        (trap_tval_o),
        .sp_depth_o         (sp_depth_o),
        .arch_sp_depth_o    (arch_sp_depth_o),
        .tos_reg_o          (tos_reg_o),
        .ckpt_valid_o       (ckpt_valid_o),
        .linmem_base_o      (linmem_base_o),
        .linmem_limit_o     (linmem_limit_o),
        .linmem_en_o        (linmem_en_o),
        .o_guest_op_ctr_o   (o_guest_op_ctr_o),
        .o_emit_uop_ctr_o   (o_emit_uop_ctr_o),
        .o_fold_ctr_o       (o_fold_ctr_o),
        .o_oob_trap_ctr_o   (o_oob_trap_ctr_o),
        .o_rollback_ctr_o   (o_rollback_ctr_o),
        .f_s1_valid_o       (f_s1_valid_o),
        .f_s1_tpl_ok_o      (f_s1_tpl_ok_o),
        .f_s1_advance_o     (f_s1_advance_o),
        .f_s1_tpl_rdata_o   (f_s1_tpl_rdata_o),
        .f_s1_f0_o          (f_s1_f0_o),
        .f_s1_f1_o          (f_s1_f1_o),
        .f_stack_rat_o      (f_stack_rat_o),
        .f_stack_dom_o      (f_stack_dom_o),
        .f_arch_rat_o       (f_arch_rat_o),
        .f_arch_dom_o       (f_arch_dom_o),
        .f_ckpt_sp_o        (f_ckpt_sp_o),
        .f_ckpt_rat_o       (f_ckpt_rat_o),
        .f_ckpt_dom_o       (f_ckpt_dom_o),
        .stack_rat_canonical_o ()
    );

    // -------------------------------------------------------------------------
    // DUT 2: mosaic_chimera_ctrl (Chimera v2 CAP_* & pack_req_ztso validation)
    // -------------------------------------------------------------------------
    wire        ctrl_xcmd_ok;
    wire        ctrl_xcmd_reject;
    wire [7:0]  ctrl_xcmd_fault_code;
    wire [2:0]  ctrl_pack_state;
    wire [2:0]  ctrl_staged_state;
    wire        ctrl_active_valid;
    wire        ctrl_chimera_entered;
    wire        ctrl_pack_req_ztso;
    wire        ctrl_ztso_en;
    wire        ctrl_active_stack_rat_en;
    wire        ctrl_active_linmem_guard_en;
    wire        ctrl_active_v2_emit;
    wire [31:0] ctrl_active_pack_caps;
    wire [31:0] ctrl_staged_req_caps;
    wire [3:0]  ctrl_staged_v2_flags;

    mosaic_chimera_ctrl #(
        .CAM_ENTRIES  (32),
        .PROG_ENTRIES (64),
        .MICRO_DEPTH  (256),
        .MAX_STEPS    (128)
    ) u_ctrl (
        .clk_i                    (clk_i),
        .rst_n_i                  (rst_n_i),
        .hw_caps_i                (ctrl_hw_caps_i),
        .macro_inflight_i         (ctrl_macro_inflight_i),
        .cbc_inv_ack_i            (ctrl_cbc_inv_ack_i),
        .cfg_valid_i              (ctrl_cfg_valid_i),
        .cfg_ready_o              (),
        .cfg_op_i                 (ctrl_cfg_op_i),
        .cfg_idx_i                (ctrl_cfg_idx_i),
        .cfg_subword_i            (ctrl_cfg_subword_i),
        .cfg_data_i               (ctrl_cfg_data_i),
        .cfg_reject_o             (),
        .xcmd_valid_i             (ctrl_xcmd_valid_i),
        .xcmd_ready_o             (),
        .xcmd_op_i                (ctrl_xcmd_op_i),
        .xcmd_arg_i               (ctrl_xcmd_arg_i),
        .xcmd_ok_o                (ctrl_xcmd_ok),
        .xcmd_reject_o            (ctrl_xcmd_reject),
        .xcmd_fault_code_o        (ctrl_xcmd_fault_code),
        .cfg_clear_all_o          (),
        .parse_cam_we_o           (),
        .parse_cam_idx_o          (),
        .parse_cam_subword_o      (),
        .parse_cam_wdata_o        (),
        .parse_prog_we_o          (),
        .parse_prog_idx_o         (),
        .parse_prog_wdata_o       (),
        .micro_prog_we_o          (),
        .micro_prog_idx_o         (),
        .micro_prog_wdata_o       (),
        .micro_tpl_we_o           (),
        .micro_tpl_idx_o          (),
        .micro_tpl_wdata_o        (),
        .pack_state_o             (ctrl_pack_state),
        .staged_state_o           (ctrl_staged_state),
        .active_valid_o           (ctrl_active_valid),
        .active_pack_hash_o       (),
        .decode_epoch_o           (),
        .chimera_entered_o        (ctrl_chimera_entered),
        .freeze_admission_o       (),
        .cbc_inv_all_o            (),
        .inv_acked_o              (),
        .o_activate_ctr_o         (),
        .o_reject_ctr_o           (),
        .pack_req_ztso_o          (ctrl_pack_req_ztso),
        .ztso_en_o                (ctrl_ztso_en),
        .active_stack_rat_en_o    (ctrl_active_stack_rat_en),
        .active_linmem_guard_en_o (ctrl_active_linmem_guard_en),
        .active_v2_emit_o         (ctrl_active_v2_emit),
        .active_pack_caps_o       (ctrl_active_pack_caps),
        .staged_req_caps_o        (ctrl_staged_req_caps),
        .staged_v2_flags_o        (ctrl_staged_v2_flags)
    );

    // -------------------------------------------------------------------------
    // Independent 66-bit Linear-Memory Sandbox Bounds Specification Oracle
    // -------------------------------------------------------------------------
    function automatic logic [5:0] spec_access_bytes(input logic [2:0] sz);
        case (sz)
            3'd0:    spec_access_bytes = 6'd1;
            3'd1:    spec_access_bytes = 6'd2;
            3'd2:    spec_access_bytes = 6'd4;
            3'd3:    spec_access_bytes = 6'd8;
            3'd4:    spec_access_bytes = 6'd16;
            3'd5:    spec_access_bytes = 6'd32;
            default: spec_access_bytes = 6'd0;
        endcase
    endfunction

    reg [EMIT_W-1:0] spec_lane_is_linmem;
    reg [EMIT_W-1:0] spec_lane_oob;
    reg              spec_any_linmem_oob;
    reg              spec_first_oob_before_other_trap;
    reg              spec_open_walk;

    always @* begin : comb_spec_check
        integer i;
        reg [63:0] w_s;
        reg [3:0]  kind_s;
        reg        use_imm_s;
        reg [2:0]  sz_s;
        reg [31:0] imm32_s;
        reg [5:0]  nbytes_s;
        reg [63:0] f0_s;
        reg [63:0] f1_s;
        reg [63:0] soff_s;
        reg [65:0] end66_s;
        reg        prior_trap_s;
        reg        is_lm_s;
        reg        is_oob_s;
        reg        macro_cont_s;
        reg        is_mmio_s;

        spec_lane_is_linmem              = {EMIT_W{1'b0}};
        spec_lane_oob                    = {EMIT_W{1'b0}};
        spec_any_linmem_oob              = 1'b0;
        spec_first_oob_before_other_trap = 1'b0;
        prior_trap_s                     = 1'b0;
        w_s                              = 64'd0;
        kind_s                           = 4'd0;
        use_imm_s                        = 1'b0;
        sz_s                             = 3'd0;
        imm32_s                          = 32'd0;
        nbytes_s                         = 6'd0;
        f0_s                             = 64'd0;
        f1_s                             = 64'd0;
        soff_s                           = 64'd0;
        end66_s                          = 66'd0;
        is_lm_s                          = 1'b0;
        is_oob_s                         = 1'b0;
        macro_cont_s                     = 1'b0;
        is_mmio_s                        = 1'b0;

        if (rst_n_i && (mode_key_i != 8'd0) && !flush_i && !rollback_valid_i && !cfg_clear_all_i) begin
            for (i = 0; i < EMIT_W; i = i + 1) begin
                if (f_s1_valid_o[i]) begin
                    if (!f_s1_tpl_ok_o[i]) begin
                        prior_trap_s = 1'b1;
                    end else begin
                        w_s          = f_s1_tpl_rdata_o[i*64 +: 64];
                        kind_s       = w_s[3:0];
                        macro_cont_s = w_s[9];
                        use_imm_s    = w_s[10];
                        sz_s         = w_s[24:22];
                        is_mmio_s    = w_s[26];
                        imm32_s      = w_s[63:32];
                        f0_s         = f_s1_f0_o[i*64 +: 64];
                        f1_s         = f_s1_f1_o[i*64 +: 64];

                        is_lm_s  = (kind_s == TPL_LINMEM_LOAD) ||
                                   (kind_s == TPL_LINMEM_STORE) ||
                                   (kind_s == TPL_LINMEM_AMO);
                        nbytes_s = spec_access_bytes(sz_s);
                        soff_s   = use_imm_s ? {32'd0, imm32_s} : f1_s;
                        end66_s  = {2'b00, f0_s} + {2'b00, soff_s} + {60'd0, nbytes_s};
                        is_oob_s = is_lm_s && linmem_guard_en_i &&
                                   (!linmem_en_o || (nbytes_s == 6'd0) ||
                                    (end66_s > {2'b00, linmem_limit_o}));

                        spec_lane_is_linmem[i] = is_lm_s;
                        spec_lane_oob[i]       = is_oob_s;
                        if (is_oob_s) begin
                            spec_any_linmem_oob = 1'b1;
                            if (!prior_trap_s) begin
                                spec_first_oob_before_other_trap = 1'b1;
                            end
                        end

                        if ((kind_s == TPL_TRAP) || is_oob_s ||
                            (((kind_s == TPL_LINMEM_STORE) || (kind_s == TPL_LINMEM_AMO) || is_mmio_s) &&
                             macro_cont_s)) begin
                            prior_trap_s = 1'b1;
                        end
                    end
                end
            end
        end

        spec_open_walk = macro_open_o;
        for (i = 0; i < EMIT_W; i = i + 1) begin
            if (emit_valid_o[i]) begin
                spec_open_walk = !emit_macro_last_o[i];
            end
        end
    end

    // -------------------------------------------------------------------------
    // Past-cycle snapshot registers for 1-step unbounded k-induction (`mode prove`)
    // -------------------------------------------------------------------------
    reg                  past_valid_q    = 1'b0;
    reg                  prev_rst_n_q    = 1'b0;
    reg [7:0]            prev_mode_key_q = 8'd0;
    reg                  prev_flush_q    = 1'b0;
    reg                  prev_rb_v_q     = 1'b0;
    reg                  prev_rb_arch_q  = 1'b0;
    reg [CKPT_W-1:0]     prev_rb_id_q    = {CKPT_W{1'b0}};
    reg                  prev_cfg_clr_q  = 1'b0;
    reg                  prev_s1_adv_q   = 1'b0;
    reg                  prev_trap_v_q   = 1'b0;
    reg                  prev_open_end_q = 1'b0;
    reg [SP_W-1:0]       prev_sp_q       = {SP_W{1'b0}};
    reg [SP_W-1:0]       prev_arch_sp_q  = {SP_W{1'b0}};
    reg [RAT_VEC_W-1:0]  prev_arch_rat_q = {RAT_VEC_W{1'b0}};
    reg [DOM_VEC_W-1:0]  prev_arch_dom_q = {DOM_VEC_W{1'b0}};
    reg [CKPT_N-1:0]     prev_ckpt_v_q   = {CKPT_N{1'b0}};
    reg [SP_W-1:0]       prev_ckpt_sp_q  = {SP_W{1'b0}};
    reg [RAT_VEC_W-1:0]  prev_ckpt_rat_q = {RAT_VEC_W{1'b0}};
    reg [DOM_VEC_W-1:0]  prev_ckpt_dom_q = {DOM_VEC_W{1'b0}};
    reg [31:0]           prev_uop_ctr_q  = 32'd0;
    reg [31:0]           prev_gop_ctr_q  = 32'd0;

    // Independent spec oracle for ctrl staged effective capability mask (1-step inductive)
    reg                  prev_ctrl_val_req_q  = 1'b0;
    reg                  prev_ctrl_bad_caps_q = 1'b0;

    wire [31:0] ref_ctrl_eff_caps_c =
        ctrl_staged_req_caps |
        ((ctrl_staged_v2_flags[0] || ctrl_staged_req_caps[8])  ? CAP_ZTSO         : 32'd0) |
        ((ctrl_staged_v2_flags[1] || ctrl_staged_req_caps[14]) ? CAP_STACK_RAT    : 32'd0) |
        ((ctrl_staged_v2_flags[2] || ctrl_staged_req_caps[15]) ? CAP_LINMEM_GUARD : 32'd0);

    // Selected checkpoint combinational lookup for snapshot
    reg [SP_W-1:0]       sel_ckpt_sp_c;
    reg [RAT_VEC_W-1:0]  sel_ckpt_rat_c;
    reg [DOM_VEC_W-1:0]  sel_ckpt_dom_c;
    always @* begin : comb_sel_ckpt
        integer c;
        sel_ckpt_sp_c  = arch_sp_depth_o;
        sel_ckpt_rat_c = f_arch_rat_o;
        sel_ckpt_dom_c = f_arch_dom_o;
        for (c = 0; c < CKPT_N; c = c + 1) begin
            if (!rollback_to_arch_i && ckpt_valid_o[c] && (rollback_ckpt_id_i == CKPT_W'(c))) begin
                sel_ckpt_sp_c  = f_ckpt_sp_o[c*SP_W +: SP_W];
                sel_ckpt_rat_c = f_ckpt_rat_o[c*RAT_VEC_W +: RAT_VEC_W];
                sel_ckpt_dom_c = f_ckpt_dom_o[c*DOM_VEC_W +: DOM_VEC_W];
            end
        end
    end

    always @(posedge clk_i) begin
        if (!past_valid_q) begin
            assume(!rst_n_i);
        end
        past_valid_q    <= 1'b1;
        prev_rst_n_q    <= rst_n_i;
        prev_mode_key_q <= mode_key_i;
        prev_flush_q    <= flush_i;
        prev_rb_v_q     <= rollback_valid_i;
        prev_rb_arch_q  <= rollback_to_arch_i;
        prev_rb_id_q    <= rollback_ckpt_id_i;
        prev_cfg_clr_q  <= cfg_clear_all_i;
        prev_s1_adv_q   <= f_s1_advance_o;
        prev_trap_v_q   <= trap_valid_o;
        prev_open_end_q <= spec_open_walk;
        prev_sp_q       <= sp_depth_o;
        prev_arch_sp_q  <= arch_sp_depth_o;
        prev_arch_rat_q <= f_arch_rat_o;
        prev_arch_dom_q <= f_arch_dom_o;
        prev_ckpt_v_q   <= ckpt_valid_o;
        prev_ckpt_sp_q  <= sel_ckpt_sp_c;
        prev_ckpt_rat_q <= sel_ckpt_rat_c;
        prev_ckpt_dom_q <= sel_ckpt_dom_c;
        prev_uop_ctr_q  <= o_emit_uop_ctr_o;
        prev_gop_ctr_q  <= o_guest_op_ctr_o;

        if (!rst_n_i) begin
            prev_ctrl_val_req_q  <= 1'b0;
            prev_ctrl_bad_caps_q <= 1'b0;
        end else begin
            prev_ctrl_val_req_q  <= ctrl_xcmd_valid_i &&
                                    (ctrl_xcmd_op_i == XCMD_VALIDATE) &&
                                    (ctrl_pack_state != PACK_QUIESCING) &&
                                    (ctrl_staged_state == PACK_STAGED);
            prev_ctrl_bad_caps_q <= ((ref_ctrl_eff_caps_c & ~ctrl_hw_caps_i) != 32'd0);
        end
    end

    // -------------------------------------------------------------------------
    // Formal Assertions (BMC + Unbounded k-Induction)
    // -------------------------------------------------------------------------
    always @(posedge clk_i) begin : p_assertions
        integer k;
        integer c;
        reg open_v;
        reg zero_seen_v;
        reg [2:0] cls_v;

        if (rst_n_i) begin
            // P2a: Stack-RAT depth invariant (always in 0..STACK_DEPTH)
            assert(sp_depth_o <= SP_W'(STACK_DEPTH));
            assert(arch_sp_depth_o <= SP_W'(STACK_DEPTH));
            for (c = 0; c < CKPT_N; c = c + 1) begin
                assert(f_ckpt_sp_o[c*SP_W +: SP_W] <= SP_W'(STACK_DEPTH));
            end

            // P1: Zero OOB linear-memory uop ever emitted (incl. 32b/64b wrap-around!)
            // KILLS MOSAIC_CHIMERA_MUTANT_SKIP_BOUNDS_CHECK!
            if (spec_any_linmem_oob) begin
                assert(emit_valid_o == {EMIT_W{1'b0}});
                assert(emit_is_linmem_o == {EMIT_W{1'b0}});
                assert(emit_store_auth_o == {EMIT_W{1'b0}});
                assert(trap_valid_o == 1'b1);
                if (spec_lane_oob[0]) begin
                    assert(trap_code_o == FAULT_LINMEM_OOB);
                end
            end

            // Every emitted linear-memory uop must be bounds-verified
            for (k = 0; k < EMIT_W; k = k + 1) begin
                if (emit_valid_o[k] && emit_is_linmem_o[k]) begin
                    assert(emit_bounds_ok_o[k] == 1'b1);
                    if (linmem_guard_en_i) begin
                        assert(linmem_en_o == 1'b1);
                        assert(spec_access_bytes(emit_mem_size_o[k*3 +: 3]) != 6'd0);
                    end
                end
            end

            // P3: AtomicMacro `{macro_first, macro_last}` framing & I04-I06 Store/MMIO rule
            if (trap_valid_o) begin
                assert(emit_valid_o == {EMIT_W{1'b0}});
                assert(emit_store_auth_o == {EMIT_W{1'b0}});
            end

            open_v      = macro_open_o;
            zero_seen_v = 1'b0;
            for (k = 0; k < EMIT_W; k = k + 1) begin
                cls_v = emit_class_o[k*3 +: 3];
                if (!emit_valid_o[k]) begin
                    zero_seen_v = 1'b1;
                    assert(!emit_store_auth_o[k]);
                end else begin
                    assert(!zero_seen_v);
                    assert(emit_macro_first_o[k] == !open_v);
                    open_v = !emit_macro_last_o[k];
                    // I04-I06: ZERO store / AMO / MMIO / store_auth before macro_last!
                    if (!emit_macro_last_o[k]) begin
                        assert(cls_v != UOP_STORE);
                        assert(!emit_is_amo_o[k]);
                        assert(!emit_is_mmio_o[k]);
                        assert(!emit_store_auth_o[k]);
                    end
                    if ((cls_v == UOP_STORE) || emit_is_amo_o[k] ||
                        emit_is_mmio_o[k] || emit_store_auth_o[k]) begin
                        assert(emit_macro_last_o[k] == 1'b1);
                    end
                end
            end

            // P4: Native RVA23 (`mode_key == 0`) zero-overhead bypass
            if (mode_key_i == 8'd0) begin
                assert(native_bypass_o == 1'b1);
                assert(emit_valid_o == {EMIT_W{1'b0}});
                assert(emit_store_auth_o == {EMIT_W{1'b0}});
                assert(trap_valid_o == 1'b0);
                assert(macro_inflight_o == 1'b0);
                assert(in_ready_o == 1'b0);
            end else begin
                assert(native_bypass_o == 1'b0);
            end

            // P5a: `mosaic_chimera_ctrl` dynamic Ztso & pack capability invariants
            if (ctrl_ztso_en) begin
                assert(ctrl_active_valid == 1'b1);
                assert(ctrl_chimera_entered == 1'b1);
                assert(ctrl_pack_state == PACK_ACTIVE);
                assert(ctrl_pack_req_ztso == 1'b1);
            end
            if (ctrl_pack_state == PACK_QUIESCING) begin
                assert(ctrl_ztso_en == 1'b0);
            end
            if (!ctrl_active_valid) begin
                assert(ctrl_pack_req_ztso == 1'b0);
                assert(ctrl_active_stack_rat_en == 1'b0);
                assert(ctrl_active_linmem_guard_en == 1'b0);
                assert(ctrl_active_v2_emit == 1'b0);
            end
        end

        // 1-cycle sequential transition proofs (inductive across past_valid_q && prev_rst_n_q)
        if (past_valid_q && prev_rst_n_q && rst_n_i) begin
            // P4b: `mode_key == 0` leaves Stack-RAT & counters 100% untouched
            if (prev_mode_key_q == 8'd0) begin
                assert(sp_depth_o == prev_sp_q);
                assert(o_emit_uop_ctr_o == prev_uop_ctr_q);
                assert(o_guest_op_ctr_o == prev_gop_ctr_q);
                assert(macro_open_o == 1'b0);
            end

            // P2b: 1-cycle O(1) rollback on branch mispredict or exception
            if ((prev_mode_key_q != 8'd0) && prev_rb_v_q) begin
                assert(macro_open_o == 1'b0);
                assert(f_s1_valid_o == {EMIT_W{1'b0}});
                if (prev_rb_arch_q || !prev_ckpt_v_q[prev_rb_id_q]) begin
                    assert(sp_depth_o == prev_arch_sp_q);
                    assert(f_stack_rat_o == prev_arch_rat_q);
                    assert(f_stack_dom_o == prev_arch_dom_q);
                end else begin
                    assert(sp_depth_o == prev_ckpt_sp_q);
                    assert(f_stack_rat_o == prev_ckpt_rat_q);
                    assert(f_stack_dom_o == prev_ckpt_dom_q);
                end
            end

            // P2c: Flush clears in-flight Stage 1 and open macro framing in 1 cycle
            if (prev_flush_q) begin
                assert(macro_open_o == 1'b0);
                assert(f_s1_valid_o == {EMIT_W{1'b0}});
            end

            // P2d: Trapping bundle never corrupts sp_depth_o
            if ((prev_mode_key_q != 8'd0) && !prev_rb_v_q && !prev_flush_q &&
                !prev_cfg_clr_q && prev_trap_v_q) begin
                assert(sp_depth_o == prev_sp_q);
                assert(macro_open_o == 1'b0);
            end

            // P3b: Cross-cycle macro_open_o matches end-of-bundle framing state
            if ((prev_mode_key_q != 8'd0) && !prev_rb_v_q && !prev_flush_q &&
                !prev_cfg_clr_q && prev_s1_adv_q && !prev_trap_v_q) begin
                assert(macro_open_o == prev_open_end_q);
            end

            // P5b: XCMD_VALIDATE rejects missing CAP_ZTSO/CAP_STACK_RAT/CAP_LINMEM_GUARD
            if (prev_ctrl_val_req_q && prev_ctrl_bad_caps_q) begin
                assert(ctrl_xcmd_reject == 1'b1);
                assert((ctrl_xcmd_fault_code == FAULT_CTRL_CAPS_MISMATCH) ||
                       (ctrl_xcmd_fault_code == FAULT_CTRL_BAD_HASH));
            end
        end
    end

    // -------------------------------------------------------------------------
    // Reachability Cover Goals (`mode cover`, -DFORMAL_COVER)
    // -------------------------------------------------------------------------
`ifdef FORMAL_COVER
    always @(posedge clk_i) begin : p_cover
        if (past_valid_q && rst_n_i) begin
            // C1: Stack-RAT 4-to-1 folding (4 Wasm ops -> 1 native uop, >= 3 folds)
            cover((o_fold_ctr_o >= 32'd3) && (o_emit_uop_ctr_o >= 32'd1) &&
                  (o_guest_op_ctr_o >= 32'd4));

            // C2: 3-uop Zicond SELECT AtomicMacro emitted in 1 cycle
            cover((emit_valid_o == 4'b0111) && (emit_macro_first_o == 4'b0001) &&
                  (emit_macro_last_o == 4'b0100));

            // C3: In-bounds Zacas/Ztso linear-memory AMO emitted cleanly
            cover(emit_valid_o[0] && emit_is_linmem_o[0] && emit_bounds_ok_o[0] &&
                  emit_is_amo_o[0] && emit_ztso_o[0] && emit_store_auth_o[0]);

            // C4: 64-bit wrap-around OOB linear-memory trap blocked with zero emission
            cover(trap_valid_o && (trap_code_o == FAULT_LINMEM_OOB) &&
                  (emit_valid_o == 4'b0000) && (f_s1_f0_o[63:0] >= 64'hFFFF_FFFF_0000_0000));

            // C5: 1-cycle O(1) rollback restoring non-zero Stack-RAT depth
            cover(prev_rb_v_q && !prev_rb_arch_q && (sp_depth_o > SP_W'(0)) &&
                  (o_rollback_ctr_o >= 32'd1));

            // C6: Native RVA23 zero-overhead bypass active
            cover(native_bypass_o && (emit_valid_o == 4'b0000));

            // C7: Chimera v2 pack requiring Ztso validated, activated, and entered
            cover(ctrl_ztso_en && ctrl_active_stack_rat_en && ctrl_active_linmem_guard_en);
        end
    end
`endif

endmodule

`default_nettype wire
