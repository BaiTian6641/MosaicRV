// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- Project Chimera v0.3 L1 Generic Programmable Frontend:
// Transactional Pack Lifecycle & Xchimera Control Engine (`mosaic_chimera_ctrl`).
//
// Properties enforced:
//   * Transactional pack states: EMPTY(0)->STAGED(1)->VALIDATED(2)->ACTIVE(3)->
//     QUIESCING(4)->RETIRED(5).
//   * Manifest validation rejects bad_hash, caps_mismatch, and budget_exceeded,
//     keeping any existing ACTIVE pack intact on failed switch (R16).
//   * Live ACTIVATE / INVALIDATE freezes admission, issues CBC inv_all, waits
//     for macro_inflight_i == 0 AND cbc_inv_ack_i, and then atomically flips
//     active_pack_hash_o and increments decode_epoch_o (I11).
//
// Active negative-control mutant (none defined in shipping build):
//   - MOSAIC_CHIMERA_MUTANT_BAD_ACTIVATE

`resetall
`default_nettype none

module mosaic_chimera_ctrl #(
    parameter int unsigned CAM_ENTRIES  = 32,
    parameter int unsigned PROG_ENTRIES = 64,
    parameter int unsigned MICRO_DEPTH  = 256,
    parameter int unsigned MAX_STEPS    = 128
) (
    input  logic        clk_i,
    input  logic        rst_n_i,
    input  logic        cold_en_i = 1'b1,

    input  logic [31:0] hw_caps_i,
    input  logic        macro_inflight_i,
    input  logic        cbc_inv_ack_i,

    // Host configuration write port
    input  logic        cfg_valid_i,
    output logic        cfg_ready_o,
    input  logic [1:0]  cfg_op_i,
    input  logic [9:0]  cfg_idx_i,
    input  logic [2:0]  cfg_subword_i,
    input  logic [63:0] cfg_data_i,
    output logic        cfg_reject_o,

    // Host Xchimera command port
    input  logic        xcmd_valid_i,
    output logic        xcmd_ready_o,
    input  logic [2:0]  xcmd_op_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0] xcmd_arg_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic        xcmd_ok_o,
    output logic        xcmd_reject_o,
    output logic [7:0]  xcmd_fault_code_o,

    // Downstream config write fanout
    output logic        cfg_clear_all_o,
    output logic        parse_cam_we_o,
    output logic [4:0]  parse_cam_idx_o,
    output logic [2:0]  parse_cam_subword_o,
    output logic [63:0] parse_cam_wdata_o,

    output logic        parse_prog_we_o,
    output logic [5:0]  parse_prog_idx_o,
    output logic [63:0] parse_prog_wdata_o,

    output logic        micro_prog_we_o,
    output logic [7:0]  micro_prog_idx_o,
    output logic [63:0] micro_prog_wdata_o,

    output logic        micro_tpl_we_o,
    output logic [5:0]  micro_tpl_idx_o,
    output logic [63:0] micro_tpl_wdata_o,

    // Lifecycle & barrier control outputs
    output logic [2:0]  pack_state_o,
    output logic [2:0]  staged_state_o,
    output logic        active_valid_o,
    output logic [31:0] active_pack_hash_o,
    output logic [7:0]  decode_epoch_o,
    output logic        chimera_entered_o,
    output logic        freeze_admission_o,
    output logic        cbc_inv_all_o,
    output logic        inv_acked_o,

    // Counters
    output logic [31:0] o_activate_ctr_o,
    output logic [31:0] o_reject_ctr_o,

    // Chimera v2 pack capability & dynamic Ztso outputs (100% backward compatible)
    output logic        pack_req_ztso_o,
    output logic        ztso_en_o,
    output logic        active_stack_rat_en_o,
    output logic        active_linmem_guard_en_o,
    output logic        active_v2_emit_o,
    output logic [31:0] active_pack_caps_o,
    output logic [31:0] staged_req_caps_o,
    output logic [3:0]  staged_v2_flags_o
);

    // Pack lifecycle states (frozen in spec/chimera_idl.json)
    localparam logic [2:0] PACK_EMPTY     = 3'd0;
    localparam logic [2:0] PACK_STAGED    = 3'd1;
    localparam logic [2:0] PACK_VALIDATED = 3'd2;
    localparam logic [2:0] PACK_ACTIVE    = 3'd3;
    localparam logic [2:0] PACK_QUIESCING = 3'd4;
    localparam logic [2:0] PACK_RETIRED   = 3'd5;

    // Config opcodes
    localparam logic [1:0] CFG_CAM        = 2'd0;
    localparam logic [1:0] CFG_PARSE_PROG = 2'd1;
    localparam logic [1:0] CFG_MICRO_PROG = 2'd2;
    localparam logic [1:0] CFG_MANIFEST   = 2'd3;

    // Xchimera command opcodes
    localparam logic [2:0] XCMD_QUERY      = 3'd0;
    localparam logic [2:0] XCMD_STAGE      = 3'd1;
    localparam logic [2:0] XCMD_VALIDATE   = 3'd2;
    localparam logic [2:0] XCMD_ACTIVATE   = 3'd3;
    localparam logic [2:0] XCMD_ENTER      = 3'd4;
    localparam logic [2:0] XCMD_LEAVE      = 3'd5;
    localparam logic [2:0] XCMD_INVALIDATE = 3'd6;

    // Fault codes
    localparam logic [7:0] FAULT_NONE                 = 8'd0;
    localparam logic [7:0] FAULT_CTRL_BAD_HASH        = 8'd13;
    localparam logic [7:0] FAULT_CTRL_CAPS_MISMATCH   = 8'd14;
    localparam logic [7:0] FAULT_CTRL_BUDGET_EXCEEDED = 8'd15;
    localparam logic [7:0] FAULT_CTRL_BAD_STATE       = 8'd16;

    localparam logic [31:0] CHIMERA_MANIFEST_MAGIC    = 32'h4348_4D33; // "CHM3" (v0.3/v0.4)
    localparam logic [31:0] CHIMERA_MANIFEST_MAGIC_V2 = 32'h4348_4D34; // "CHM4" (Chimera v2)

    // Chimera v2 capability bits (bits [7:0] remain frozen v0.4 HW_CAPS)
    localparam int unsigned CAP_ZTSO_BIT         = 8;
    localparam int unsigned CAP_STACK_RAT_BIT    = 14;
    localparam int unsigned CAP_LINMEM_GUARD_BIT = 15;
    localparam logic [31:0] CAP_ZTSO             = 32'h0000_0100;
    localparam logic [31:0] CAP_STACK_RAT        = 32'h0000_4000;
    localparam logic [31:0] CAP_LINMEM_GUARD     = 32'h0000_8000;

`ifdef MOSAIC_CHIMERA_MUTANT_BAD_ACTIVATE
    localparam logic MUT_BAD_ACTIVATE = 1'b1;
`else
    localparam logic MUT_BAD_ACTIVATE = 1'b0;
`endif

    // Lifecycle & active pack registers
    logic [2:0]  pack_state_q;
    logic [2:0]  staged_state_q;
    logic        active_valid_q;
    logic [31:0] active_pack_hash_q;
    logic [7:0]  decode_epoch_q;
    logic        chimera_entered_q;
    logic        active_pack_req_ztso_q;
    logic        active_stack_rat_en_q;
    logic        active_linmem_guard_en_q;
    logic        active_v2_emit_q;
    logic [31:0] active_pack_caps_q;

    // Quiesce handshake registers
    logic        quiesce_for_invalid_q;
    logic        cbc_inv_req_q;
    logic        inv_acked_q;

    // Staged manifest shadow registers (never clobber active pack on failed validate)
    logic [31:0] staged_pack_hash_q;
    logic [31:0] staged_verify_hash_q;
    logic [31:0] staged_magic_q;
    logic [31:0] staged_req_caps_q;
    logic [15:0] staged_cam_used_q;
    logic [15:0] staged_parse_used_q;
    logic [15:0] staged_micro_used_q;
    logic [15:0] staged_max_steps_q;
    logic        staged_pack_req_ztso_q;
    logic        staged_pack_req_stack_rat_q;
    logic        staged_pack_req_linmem_guard_q;
    logic        staged_pack_v2_emit_q;

    // Output pulse registers & counters
    logic        cfg_reject_q;
    logic        cfg_clear_all_q;
    logic        xcmd_ok_q;
    logic        xcmd_reject_q;
    logic [7:0]  xcmd_fault_code_q;
    logic [31:0] activate_ctr_q;
    logic [31:0] reject_ctr_q;

    // Validation combinational verdict
    logic        staged_eff_ztso_c;
    logic        staged_eff_stack_rat_c;
    logic        staged_eff_linmem_guard_c;
    logic        staged_eff_v2_emit_c;
    logic [31:0] staged_eff_caps_c;
    logic        val_bad_hash_c;
    logic        val_bad_caps_c;
    logic        val_bad_budget_c;
    logic        val_pass_c;
    logic [7:0]  val_fault_code_c;

    always_comb begin : comb_validate
        staged_eff_ztso_c         = staged_pack_req_ztso_q ||
                                    staged_req_caps_q[CAP_ZTSO_BIT];
        staged_eff_stack_rat_c    = staged_pack_req_stack_rat_q ||
                                    staged_req_caps_q[CAP_STACK_RAT_BIT];
        staged_eff_linmem_guard_c = staged_pack_req_linmem_guard_q ||
                                    staged_req_caps_q[CAP_LINMEM_GUARD_BIT];
        staged_eff_v2_emit_c      = staged_pack_v2_emit_q ||
                                    staged_eff_stack_rat_c ||
                                    staged_eff_linmem_guard_c ||
                                    (staged_magic_q == CHIMERA_MANIFEST_MAGIC_V2);
        staged_eff_caps_c         = staged_req_caps_q |
                                    (staged_eff_ztso_c         ? CAP_ZTSO         : 32'd0) |
                                    (staged_eff_stack_rat_c    ? CAP_STACK_RAT    : 32'd0) |
                                    (staged_eff_linmem_guard_c ? CAP_LINMEM_GUARD : 32'd0);

        val_bad_hash_c = ((staged_magic_q != CHIMERA_MANIFEST_MAGIC) &&
                          (staged_magic_q != CHIMERA_MANIFEST_MAGIC_V2)) ||
                         (staged_pack_hash_q == 32'd0) ||
                         (staged_pack_hash_q != staged_verify_hash_q);
        val_bad_caps_c = ((staged_eff_caps_c & ~hw_caps_i) != 32'd0);
        val_bad_budget_c = (staged_cam_used_q   > 16'(CAM_ENTRIES)) ||
                           (staged_parse_used_q > 16'(PROG_ENTRIES)) ||
                           (staged_micro_used_q > 16'(MICRO_DEPTH)) ||
                           (staged_max_steps_q  > 16'(MAX_STEPS));
        val_pass_c = !val_bad_hash_c && !val_bad_caps_c && !val_bad_budget_c;

        if (val_bad_hash_c)        val_fault_code_c = FAULT_CTRL_BAD_HASH;
        else if (val_bad_caps_c)   val_fault_code_c = FAULT_CTRL_CAPS_MISMATCH;
        else if (val_bad_budget_c) val_fault_code_c = FAULT_CTRL_BUDGET_EXCEEDED;
        else                       val_fault_code_c = FAULT_NONE;
    end

    // Config write forwarding (gated on valid staging & !macro_inflight_i for SRAMs)
    logic cfg_sram_ok_c;
    logic cfg_manifest_ok_c;

    always_comb begin : comb_cfg_decode
        cfg_sram_ok_c     = cfg_valid_i && (pack_state_q != PACK_QUIESCING) &&
                            (staged_state_q == PACK_STAGED) && !macro_inflight_i;
        cfg_manifest_ok_c = cfg_valid_i && (pack_state_q != PACK_QUIESCING) &&
                            (staged_state_q == PACK_STAGED);

        parse_cam_we_o      = cfg_sram_ok_c && (cfg_op_i == CFG_CAM);
        parse_cam_idx_o     = cfg_idx_i[9:5];
        parse_cam_subword_o = cfg_subword_i;
        parse_cam_wdata_o   = cfg_data_i;

        parse_prog_we_o     = cfg_sram_ok_c && (cfg_op_i == CFG_PARSE_PROG);
        parse_prog_idx_o    = cfg_idx_i[5:0];
        parse_prog_wdata_o  = cfg_data_i;

        micro_prog_we_o     = cfg_sram_ok_c && (cfg_op_i == CFG_MICRO_PROG) && !cfg_idx_i[9];
        micro_prog_idx_o    = cfg_idx_i[7:0];
        micro_prog_wdata_o  = cfg_data_i;

        micro_tpl_we_o      = cfg_sram_ok_c && (cfg_op_i == CFG_MICRO_PROG) && cfg_idx_i[9];
        micro_tpl_idx_o     = cfg_idx_i[5:0];
        micro_tpl_wdata_o   = cfg_data_i;
    end

    always_ff @(posedge clk_i) begin : ff_ctrl
        if (!rst_n_i) begin
            pack_state_q          <= PACK_EMPTY;
            staged_state_q        <= PACK_EMPTY;
            active_valid_q        <= 1'b0;
            active_pack_hash_q    <= 32'd0;
            decode_epoch_q        <= 8'd0;
            chimera_entered_q     <= 1'b0;
            active_pack_req_ztso_q   <= 1'b0;
            active_stack_rat_en_q    <= 1'b0;
            active_linmem_guard_en_q <= 1'b0;
            active_v2_emit_q         <= 1'b0;
            active_pack_caps_q       <= 32'd0;
            quiesce_for_invalid_q <= 1'b0;
            cbc_inv_req_q         <= 1'b0;
            inv_acked_q           <= 1'b0;
            staged_pack_hash_q    <= 32'd0;
            staged_verify_hash_q  <= 32'd0;
            staged_magic_q        <= 32'd0;
            staged_req_caps_q     <= 32'd0;
            staged_cam_used_q     <= 16'd0;
            staged_parse_used_q   <= 16'd0;
            staged_micro_used_q   <= 16'd0;
            staged_max_steps_q    <= 16'd0;
            staged_pack_req_ztso_q         <= 1'b0;
            staged_pack_req_stack_rat_q    <= 1'b0;
            staged_pack_req_linmem_guard_q <= 1'b0;
            staged_pack_v2_emit_q          <= 1'b0;
            cfg_reject_q          <= 1'b0;
            cfg_clear_all_q       <= 1'b0;
            xcmd_ok_q             <= 1'b0;
            xcmd_reject_q         <= 1'b0;
            xcmd_fault_code_q     <= FAULT_NONE;
            activate_ctr_q        <= 32'd0;
            reject_ctr_q          <= 32'd0;
        end else if (cold_en_i) begin
            cfg_reject_q    <= 1'b0;
            cfg_clear_all_q <= 1'b0;
            xcmd_ok_q       <= 1'b0;
            xcmd_reject_q   <= 1'b0;

            // Config write handling
            if (cfg_valid_i) begin
                if (cfg_op_i == CFG_MANIFEST) begin
                    if (cfg_manifest_ok_c) begin
                        case (cfg_subword_i[1:0])
                            2'd0: begin
                                staged_pack_hash_q   <= cfg_data_i[31:0];
                                staged_verify_hash_q <= cfg_data_i[63:32];
                            end
                            2'd1: begin
                                staged_magic_q       <= cfg_data_i[31:0];
                                staged_req_caps_q    <= cfg_data_i[63:32];
                            end
                            2'd2: begin
                                staged_cam_used_q    <= cfg_data_i[15:0];
                                staged_parse_used_q  <= cfg_data_i[31:16];
                                staged_micro_used_q  <= cfg_data_i[47:32];
                                staged_max_steps_q   <= cfg_data_i[63:48];
                            end
                            2'd3: begin
                                staged_pack_req_ztso_q         <= cfg_data_i[0];
                                staged_pack_req_stack_rat_q    <= cfg_data_i[1];
                                staged_pack_req_linmem_guard_q <= cfg_data_i[2];
                                staged_pack_v2_emit_q          <= cfg_data_i[3];
                            end
                            default: ;
                        endcase
                    end else begin
                        cfg_reject_q <= 1'b1;
                    end
                end else if (!cfg_sram_ok_c) begin
                    cfg_reject_q <= 1'b1;
                end
            end

            // Quiescing FSM barrier (I11)
            if (pack_state_q == PACK_QUIESCING) begin
                if (cbc_inv_req_q) begin
                    cbc_inv_req_q <= 1'b0;
                end else begin
                    if (cbc_inv_ack_i) begin
                        inv_acked_q <= 1'b1;
                    end
                    if (!macro_inflight_i && (cbc_inv_ack_i || inv_acked_q)) begin
                        decode_epoch_q <= decode_epoch_q + 8'd1;
                        inv_acked_q    <= 1'b0;
                        staged_state_q <= PACK_EMPTY;
                        if (quiesce_for_invalid_q) begin
                            pack_state_q             <= PACK_RETIRED;
                            active_valid_q           <= 1'b0;
                            active_pack_hash_q       <= 32'd0;
                            chimera_entered_q        <= 1'b0;
                            active_pack_req_ztso_q   <= 1'b0;
                            active_stack_rat_en_q    <= 1'b0;
                            active_linmem_guard_en_q <= 1'b0;
                            active_v2_emit_q         <= 1'b0;
                            active_pack_caps_q       <= 32'd0;
                            cfg_clear_all_q          <= 1'b1;
                        end else begin
                            pack_state_q             <= PACK_ACTIVE;
                            active_valid_q           <= 1'b1;
                            active_pack_hash_q       <= staged_pack_hash_q;
                            active_pack_req_ztso_q   <= staged_eff_ztso_c;
                            active_stack_rat_en_q    <= staged_eff_stack_rat_c;
                            active_linmem_guard_en_q <= staged_eff_linmem_guard_c;
                            active_v2_emit_q         <= staged_eff_v2_emit_c;
                            active_pack_caps_q       <= staged_eff_caps_c;
                            activate_ctr_q           <= activate_ctr_q + 32'd1;
                        end
                    end
                end
            end

            // Xchimera command dispatch (refused while QUIESCING)
            if (xcmd_valid_i) begin
                if (pack_state_q == PACK_QUIESCING) begin
                    if (xcmd_op_i == XCMD_QUERY) begin
                        xcmd_ok_q         <= 1'b1;
                        xcmd_fault_code_q <= FAULT_NONE;
                    end else begin
                        xcmd_reject_q     <= 1'b1;
                        xcmd_fault_code_q <= FAULT_CTRL_BAD_STATE;
                        reject_ctr_q      <= reject_ctr_q + 32'd1;
                    end
                end else begin
                    case (xcmd_op_i)
                        XCMD_QUERY: begin
                            xcmd_ok_q         <= 1'b1;
                            xcmd_fault_code_q <= FAULT_NONE;
                        end

                        XCMD_STAGE: begin
                            staged_state_q                 <= PACK_STAGED;
                            staged_pack_hash_q             <= 32'd0;
                            staged_verify_hash_q           <= 32'd0;
                            staged_magic_q                 <= 32'd0;
                            staged_req_caps_q              <= 32'd0;
                            staged_cam_used_q              <= 16'd0;
                            staged_parse_used_q            <= 16'd0;
                            staged_micro_used_q            <= 16'd0;
                            staged_max_steps_q             <= 16'd0;
                            staged_pack_req_ztso_q         <= 1'b0;
                            staged_pack_req_stack_rat_q    <= 1'b0;
                            staged_pack_req_linmem_guard_q <= 1'b0;
                            staged_pack_v2_emit_q          <= 1'b0;
                            if (!active_valid_q) begin
                                pack_state_q <= PACK_STAGED;
                            end
                            xcmd_ok_q         <= 1'b1;
                            xcmd_fault_code_q <= FAULT_NONE;
                        end

                        XCMD_VALIDATE: begin
                            if (staged_state_q != PACK_STAGED) begin
                                xcmd_reject_q     <= 1'b1;
                                xcmd_fault_code_q <= FAULT_CTRL_BAD_STATE;
                                reject_ctr_q      <= reject_ctr_q + 32'd1;
                            end else if (!val_pass_c) begin
                                // R16: reject invalid manifest while keeping ACTIVE pack intact
                                staged_state_q    <= PACK_EMPTY;
                                if (!active_valid_q) begin
                                    pack_state_q <= PACK_EMPTY;
                                end
                                xcmd_reject_q     <= 1'b1;
                                xcmd_fault_code_q <= val_fault_code_c;
                                reject_ctr_q      <= reject_ctr_q + 32'd1;
                            end else begin
                                staged_state_q <= PACK_VALIDATED;
                                if (!active_valid_q) begin
                                    pack_state_q <= PACK_VALIDATED;
                                end
                                xcmd_ok_q         <= 1'b1;
                                xcmd_fault_code_q <= FAULT_NONE;
                            end
                        end

                        XCMD_ACTIVATE: begin
                            if (staged_state_q != PACK_VALIDATED) begin
                                xcmd_reject_q     <= 1'b1;
                                xcmd_fault_code_q <= FAULT_CTRL_BAD_STATE;
                                reject_ctr_q      <= reject_ctr_q + 32'd1;
                            end else if (MUT_BAD_ACTIVATE) begin
                                // NEGATIVE CONTROL: flips active pack & epoch immediately without drain/ack!
                                pack_state_q             <= PACK_ACTIVE;
                                staged_state_q           <= PACK_EMPTY;
                                active_valid_q           <= 1'b1;
                                active_pack_hash_q       <= staged_pack_hash_q;
                                active_pack_req_ztso_q   <= staged_eff_ztso_c;
                                active_stack_rat_en_q    <= staged_eff_stack_rat_c;
                                active_linmem_guard_en_q <= staged_eff_linmem_guard_c;
                                active_v2_emit_q         <= staged_eff_v2_emit_c;
                                active_pack_caps_q       <= staged_eff_caps_c;
                                decode_epoch_q           <= decode_epoch_q + 8'd1;
                                activate_ctr_q           <= activate_ctr_q + 32'd1;
                                xcmd_ok_q                <= 1'b1;
                                xcmd_fault_code_q        <= FAULT_NONE;
                            end else begin
                                pack_state_q          <= PACK_QUIESCING;
                                quiesce_for_invalid_q <= 1'b0;
                                cbc_inv_req_q         <= 1'b1;
                                inv_acked_q           <= 1'b0;
                                xcmd_ok_q             <= 1'b1;
                                xcmd_fault_code_q     <= FAULT_NONE;
                            end
                        end

                        XCMD_ENTER: begin
                            if (!active_valid_q || (pack_state_q != PACK_ACTIVE)) begin
                                xcmd_reject_q     <= 1'b1;
                                xcmd_fault_code_q <= FAULT_CTRL_BAD_STATE;
                                reject_ctr_q      <= reject_ctr_q + 32'd1;
                            end else begin
                                chimera_entered_q <= 1'b1;
                                xcmd_ok_q         <= 1'b1;
                                xcmd_fault_code_q <= FAULT_NONE;
                            end
                        end

                        XCMD_LEAVE: begin
                            if (pack_state_q != PACK_ACTIVE) begin
                                xcmd_reject_q     <= 1'b1;
                                xcmd_fault_code_q <= FAULT_CTRL_BAD_STATE;
                                reject_ctr_q      <= reject_ctr_q + 32'd1;
                            end else begin
                                chimera_entered_q <= 1'b0;
                                xcmd_ok_q         <= 1'b1;
                                xcmd_fault_code_q <= FAULT_NONE;
                            end
                        end

                        XCMD_INVALIDATE: begin
                            chimera_entered_q     <= 1'b0;
                            pack_state_q          <= PACK_QUIESCING;
                            quiesce_for_invalid_q <= 1'b1;
                            cbc_inv_req_q         <= 1'b1;
                            inv_acked_q           <= 1'b0;
                            xcmd_ok_q             <= 1'b1;
                            xcmd_fault_code_q     <= FAULT_NONE;
                        end

                        default: begin
                            xcmd_reject_q     <= 1'b1;
                            xcmd_fault_code_q <= FAULT_CTRL_BAD_STATE;
                            reject_ctr_q      <= reject_ctr_q + 32'd1;
                        end
                    endcase
                end
            end
        end
    end

    assign cfg_ready_o        = (pack_state_q != PACK_QUIESCING);
    assign cfg_reject_o       = cfg_reject_q;
    assign cfg_clear_all_o    = cfg_clear_all_q;
    assign xcmd_ready_o       = (pack_state_q != PACK_QUIESCING);
    assign xcmd_ok_o          = xcmd_ok_q;
    assign xcmd_reject_o      = xcmd_reject_q;
    assign xcmd_fault_code_o  = xcmd_fault_code_q;
    assign pack_state_o       = pack_state_q;
    assign staged_state_o     = staged_state_q;
    assign active_valid_o     = active_valid_q;
    assign active_pack_hash_o = active_pack_hash_q;
    assign decode_epoch_o     = decode_epoch_q;
    assign chimera_entered_o  = chimera_entered_q;
    assign freeze_admission_o = (pack_state_q == PACK_QUIESCING);
    assign cbc_inv_all_o      = (pack_state_q == PACK_QUIESCING) && cbc_inv_req_q;
    assign inv_acked_o        = inv_acked_q;
    assign o_activate_ctr_o         = activate_ctr_q;
    assign o_reject_ctr_o           = reject_ctr_q;
    assign pack_req_ztso_o          = active_valid_q && active_pack_req_ztso_q;
    assign ztso_en_o                = active_valid_q && chimera_entered_q &&
                                      (pack_state_q == PACK_ACTIVE) && active_pack_req_ztso_q;
    assign active_stack_rat_en_o    = active_valid_q && active_stack_rat_en_q;
    assign active_linmem_guard_en_o = active_valid_q && active_linmem_guard_en_q;
    assign active_v2_emit_o         = active_valid_q && active_v2_emit_q;
    assign active_pack_caps_o       = active_pack_caps_q;
    assign staged_req_caps_o        = staged_req_caps_q;
    assign staged_v2_flags_o        = {staged_pack_v2_emit_q,
                                       staged_pack_req_linmem_guard_q,
                                       staged_pack_req_stack_rat_q,
                                       staged_pack_req_ztso_q};

endmodule : mosaic_chimera_ctrl

`default_nettype wire
