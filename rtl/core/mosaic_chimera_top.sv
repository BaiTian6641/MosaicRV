// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- Project Chimera v0.3 L1 Generic Programmable Frontend:
// Top-Level Integrated Frontend (`mosaic_chimera_top`).
//
// Integrates:
//   * mosaic_chimera_parsevm (Hybrid Masked-CAM + Bounded ParseVM)
//   * mosaic_chimera_cbc     (Symbolic Unrenamed Decoded-Template Cache + MPP Hint)
//   * mosaic_chimera_microvm (MicroVM + Evolution 2 AtomicMacro + Evolution 3 aux6)
//   * mosaic_chimera_ctrl    (Transactional Pack Lifecycle & Xchimera Control)

`resetall
`default_nettype none

module mosaic_chimera_top #(
    parameter int unsigned CAM_ENTRIES     = 32,
    parameter int unsigned PROG_ENTRIES    = 64,
    parameter int unsigned PARSE_MAX_STEPS = 128,
    parameter int unsigned CBC_SETS        = 16,
    parameter int unsigned CBC_WAYS        = 2,
    parameter int unsigned MICRO_DEPTH     = 256,
    parameter int unsigned MICRO_MAX_STEPS = 128
) (
    input  logic        clk_i,
    input  logic        rst_n_i,

    // Execution control & architectural context
    input  logic        run_en_i,
    input  logic        pc_set_valid_i,
    input  logic [63:0] pc_set_val_i,
    input  logic [7:0]  mode_key_i,
    input  logic [15:0] asid_i,
    input  logic [43:0] phys_page_i,
    input  logic        exec_perm_ok_i,
    input  logic [15:0] code_gen_i,
    input  logic [31:0] hw_caps_i,
    input  logic        redirect_i,
    input  logic [63:0] redirect_pc_i,
    input  logic        fence_i_i,

    // Coherence / store snoop page invalidation hook (I13/I15)
    input  logic        coh_inv_valid_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0] coh_inv_addr_i,
    /* verilator lint_on UNUSEDSIGNAL */

    // Host pack programming & Xchimera control
    input  logic        cfg_valid_i,
    output logic        cfg_ready_o,
    input  logic [1:0]  cfg_op_i,
    input  logic [9:0]  cfg_idx_i,
    input  logic [2:0]  cfg_subword_i,
    input  logic [63:0] cfg_data_i,
    output logic        cfg_reject_o,

    input  logic        xcmd_valid_i,
    output logic        xcmd_ready_o,
    input  logic [2:0]  xcmd_op_i,
    input  logic [63:0] xcmd_arg_i,
    output logic        xcmd_ok_o,
    output logic        xcmd_reject_o,
    output logic [7:0]  xcmd_fault_code_o,

    // Instruction memory port (64-bit aligned read beats)
    output logic        imem_req_valid_o,
    input  logic        imem_req_ready_i,
    output logic [63:0] imem_req_addr_o,
    input  logic        imem_rsp_valid_i,
    output logic        imem_rsp_ready_o,
    input  logic [63:0] imem_rsp_rdata_i,
    input  logic        imem_rsp_fault_i,

    // Data / MMIO memory port (64-bit read/write)
    output logic        dmem_req_valid_o,
    input  logic        dmem_req_ready_i,
    output logic        dmem_req_we_o,
    output logic [63:0] dmem_req_addr_o,
    output logic [63:0] dmem_req_wdata_o,
    output logic [1:0]  dmem_req_size_o,
    output logic        dmem_req_commit_auth_o,
    input  logic        dmem_rsp_valid_i,
    output logic        dmem_rsp_ready_o,
    input  logic [63:0] dmem_rsp_rdata_i,
    input  logic        dmem_rsp_fault_i,

    // Evolution 4: MPP advisory hint output
    output logic        mpp_hint_valid_o,
    output logic        mpp_hint_is_store_o,
    output logic [1:0]  mpp_hint_size_o,
    output logic [4:0]  mpp_hint_base_slot_o,
    output logic [63:0] mpp_hint_disp_o,

    // Architectural status, commit trace & fault outputs
    output logic [63:0] pc_o,
    output logic [2:0]  pack_state_o,
    output logic [2:0]  staged_state_o,
    output logic [31:0] active_pack_hash_o,
    output logic [7:0]  decode_epoch_o,
    output logic        chimera_entered_o,
    output logic        freeze_admission_o,
    output logic        cbc_hit_o,
    output logic        cbc_inv_ack_o,
    output logic        parse_used_cam_o,
    output logic        parse_accept_o,
    output logic        parse_reject_o,
    output logic        macro_inflight_o,
    output logic        halted_on_fault_o,
    output logic [5:0]  aux6_o,
    output logic        commit_valid_o,
    output logic [63:0] commit_pc_o,
    output logic [63:0] commit_next_pc_o,
    output logic [4:0]  commit_len_o,
    output logic [31:0] commit_slots_mask_o,
    output logic        fault_valid_o,
    output logic [7:0]  fault_code_o,
    output logic        assist_valid_o,
    output logic [7:0]  assist_code_o,

    // GuestStateBank inspection & idle debug preload
    input  logic [4:0]  dbg_guest_idx_i,
    output logic [63:0] dbg_guest_val_o,
    input  logic        dbg_guest_wr_en_i,
    input  logic [4:0]  dbg_guest_wr_idx_i,
    input  logic [63:0] dbg_guest_wr_val_i,

    // Telemetry counters
    output logic [31:0] o_cbc_hit_ctr_o,
    output logic [31:0] o_cbc_miss_ctr_o,
    output logic [31:0] o_cam_hit_ctr_o,
    output logic [31:0] o_parsevm_ctr_o,
    output logic [31:0] o_commit_ctr_o,
    output logic [31:0] o_rollback_ctr_o,
    output logic [31:0] o_uop_ctr_o
);

    localparam logic [2:0] PACK_ACTIVE = 3'd3;

    localparam logic [7:0] FAULT_NONE            = 8'd0;
    localparam logic [7:0] FAULT_EXEC_PERM       = 8'd5;
    localparam logic [7:0] FAULT_IMEM_FETCH      = 8'd6;
    localparam logic [7:0] FAULT_MICRO_UNDEF_TPL = 8'd7;

    localparam logic [2:0] TOP_IDLE       = 3'd0;
    localparam logic [2:0] TOP_FETCH_REQ  = 3'd1;
    localparam logic [2:0] TOP_FETCH_RSP  = 3'd2;
    localparam logic [2:0] TOP_PARSE_REQ  = 3'd3;
    localparam logic [2:0] TOP_PARSE_WAIT = 3'd4;
    localparam logic [2:0] TOP_MICRO_WAIT = 3'd5;

    // Internal wires between submodules
    logic        ctrl_active_valid_w;
    logic [31:0] ctrl_active_hash_w;
    logic [7:0]  ctrl_decode_epoch_w;
    logic [2:0]  ctrl_pack_state_w;
    logic [2:0]  ctrl_staged_state_w;
    logic        ctrl_entered_w;
    logic        ctrl_freeze_w;
    logic        ctrl_cbc_inv_all_w;
    logic        ctrl_cfg_clear_all_w;

    logic        ctrl_parse_cam_we_w;
    logic [4:0]  ctrl_parse_cam_idx_w;
    logic [2:0]  ctrl_parse_cam_subword_w;
    logic [63:0] ctrl_parse_cam_wdata_w;
    logic        ctrl_parse_prog_we_w;
    logic [5:0]  ctrl_parse_prog_idx_w;
    logic [63:0] ctrl_parse_prog_wdata_w;
    logic        ctrl_micro_prog_we_w;
    logic [7:0]  ctrl_micro_prog_idx_w;
    logic [63:0] ctrl_micro_prog_wdata_w;
    logic        ctrl_micro_tpl_we_w;
    logic [5:0]  ctrl_micro_tpl_idx_w;
    logic [63:0] ctrl_micro_tpl_wdata_w;

    // ParseVM wires
    logic        parse_req_valid_w;
    logic        parse_req_ready_w;
    logic        parse_abort_w;
    logic        parse_accept_w;
    logic        parse_reject_w;
    logic        parse_used_cam_w;
    logic [4:0]  parse_insn_len_w;
    logic [5:0]  parse_tpl_id_w;
    logic [63:0] parse_f0_w;
    logic [63:0] parse_f1_w;
    logic [63:0] parse_f2_w;
    logic [63:0] parse_f3_w;
    logic [7:0]  parse_fault_code_w;
    logic [31:0] parse_vm_accept_ctr_w;
    logic [31:0] parse_reject_ctr_w;

    // CBC wires
    logic        cbc_lookup_valid_w;
    logic        cbc_hit_w;
    logic [5:0]  cbc_tpl_id_w;
    logic [4:0]  cbc_insn_len_w;
    logic [63:0] cbc_f0_w;
    logic [63:0] cbc_f1_w;
    logic [63:0] cbc_f2_w;
    logic [63:0] cbc_f3_w;
    logic        cbc_mpp_valid_w;
    logic        cbc_mpp_is_store_w;
    logic [1:0]  cbc_mpp_size_w;
    logic [4:0]  cbc_mpp_base_slot_w;
    logic [63:0] cbc_mpp_disp_w;
    logic        cbc_inv_all_w;
    logic        cbc_inv_ack_w;

    logic        cbc_refill_valid_w;
    logic        cbc_refill_mpp_valid_w;
    logic        cbc_refill_mpp_store_w;
    logic [1:0]  cbc_refill_mpp_size_w;
    logic [4:0]  cbc_refill_mpp_slot_w;
    logic [63:0] cbc_refill_mpp_disp_w;

    // MicroVM wires
    logic        micro_start_valid_w;
    logic        micro_start_ready_w;
    logic [4:0]  micro_start_len_w;
    logic [5:0]  micro_start_tpl_w;
    logic [63:0] micro_start_f0_w;
    logic [63:0] micro_start_f1_w;
    logic [63:0] micro_start_f2_w;
    logic [63:0] micro_start_f3_w;
    logic        micro_inflight_w;
    logic        micro_commit_will_fire_w;
    logic [63:0] micro_commit_will_next_pc_w;
    logic        micro_fault_will_fire_w;
    logic        micro_assist_will_fire_w;
    logic        micro_commit_valid_w;
    logic [63:0] micro_commit_pc_w;
    logic [63:0] micro_commit_next_pc_w;
    logic [4:0]  micro_commit_len_w;
    logic [31:0] micro_commit_slots_mask_w;
    logic        micro_fault_valid_w;
    logic [7:0]  micro_fault_code_w;
    logic        micro_assist_valid_w;
    logic [7:0]  micro_assist_code_w;

    logic        tpl_query_valid_w;
    logic        tpl_query_mpp_valid_w;
    logic        tpl_query_mpp_store_w;
    logic [1:0]  tpl_query_mpp_size_w;
    logic        tpl_query_mpp_base_fld_w;
    logic [4:0]  tpl_query_mpp_base_sel_w;
    logic        tpl_query_mpp_disp_fld_w;
    logic [1:0]  tpl_query_mpp_disp_sel_w;
    logic [63:0] tpl_query_mpp_disp_imm_w;

    /* verilator lint_off UNUSEDSIGNAL */
    logic        unused_ctrl_inv_acked_w;
    logic [31:0] unused_ctrl_activate_ctr_w;
    logic [31:0] unused_ctrl_reject_ctr_w;
    logic        unused_parse_busy_w;
    logic [7:0]  unused_parse_step_cnt_w;
    logic        unused_parse_vm_running_w;
    logic        unused_parse_vm_accepted_w;
    logic [31:0] unused_cbc_inv_ctr_w;
    logic        unused_micro_commit_auth_w;
    logic [2:0]  unused_micro_delta_cnt_w;
    logic        unused_micro_buf_store_w;
    /* verilator lint_on UNUSEDSIGNAL */

    // Top frontend state registers
    logic [2:0]   top_state_q;
    logic [63:0]  pc_q;
    logic [63:0]  fetch_base_addr_q;
    logic [2:0]   fetch_align_q;
    logic [1:0]   fetch_beat_q;
    logic [127:0] win_bytes_q;
    logic [4:0]   win_valid_bytes_q;
    logic         halted_fault_q;
    logic         top_fault_valid_q;
    logic [7:0]   top_fault_code_q;

    // Latched Evolution 4 MPP hint across hit execution
    logic        mpp_latch_valid_q;
    logic        mpp_latch_store_q;
    logic [1:0]  mpp_latch_size_q;
    logic [4:0]  mpp_latch_slot_q;
    logic [63:0] mpp_latch_disp_q;

    logic        ready_to_issue_c;
    logic [43:0] coh_inv_phys_page_c;
    assign coh_inv_phys_page_c = coh_inv_addr_i[55:12];

    assign cbc_inv_all_w = ctrl_cbc_inv_all_w || fence_i_i;

    always_comb begin : comb_top_lookup
        ready_to_issue_c = (top_state_q == TOP_IDLE) && run_en_i &&
                           ctrl_active_valid_w && ctrl_entered_w &&
                           (ctrl_pack_state_w == PACK_ACTIVE) && !ctrl_freeze_w &&
                           !halted_fault_q && !redirect_i && !pc_set_valid_i &&
                           micro_start_ready_w;

        cbc_lookup_valid_w = ready_to_issue_c;

        parse_req_valid_w  = (top_state_q == TOP_PARSE_REQ) && !redirect_i && !ctrl_freeze_w;
        parse_abort_w      = redirect_i || (ctrl_freeze_w && (top_state_q == TOP_PARSE_WAIT));

        // Instruction fetch bus
        imem_req_valid_o = (top_state_q == TOP_FETCH_REQ) && !redirect_i;
        imem_req_addr_o  = fetch_base_addr_q + {59'd0, fetch_beat_q, 3'b000};
        imem_rsp_ready_o = (top_state_q == TOP_FETCH_RSP);
    end

    always_comb begin : comb_top_dispatch
        /* verilator lint_off UNUSEDSIGNAL */
        logic [63:0] f_base_v;
        /* verilator lint_on UNUSEDSIGNAL */
        logic [63:0] f_disp_v;

        // Resolve Evolution 4 MPP hint from template descriptor + ParseVM fields
        case (tpl_query_mpp_base_sel_w[1:0])
            2'd0:    f_base_v = parse_f0_w;
            2'd1:    f_base_v = parse_f1_w;
            2'd2:    f_base_v = parse_f2_w;
            default: f_base_v = parse_f3_w;
        endcase
        case (tpl_query_mpp_disp_sel_w)
            2'd0:    f_disp_v = parse_f0_w;
            2'd1:    f_disp_v = parse_f1_w;
            2'd2:    f_disp_v = parse_f2_w;
            default: f_disp_v = parse_f3_w;
        endcase

        cbc_refill_valid_w = (top_state_q == TOP_PARSE_WAIT) && parse_accept_w &&
                             tpl_query_valid_w && !redirect_i && !ctrl_freeze_w &&
                             exec_perm_ok_i;
        cbc_refill_mpp_valid_w = tpl_query_mpp_valid_w;
        cbc_refill_mpp_store_w = tpl_query_mpp_store_w;
        cbc_refill_mpp_size_w  = tpl_query_mpp_size_w;
        cbc_refill_mpp_slot_w  = tpl_query_mpp_base_fld_w
                                 ? f_base_v[4:0]
                                 : tpl_query_mpp_base_sel_w;
        cbc_refill_mpp_disp_w  = tpl_query_mpp_disp_fld_w
                                 ? f_disp_v
                                 : tpl_query_mpp_disp_imm_w;

        // MicroVM launch from either CBC hit or ParseVM accept
        micro_start_valid_w = 1'b0;
        micro_start_len_w   = 5'd0;
        micro_start_tpl_w   = 6'd0;
        micro_start_f0_w    = 64'd0;
        micro_start_f1_w    = 64'd0;
        micro_start_f2_w    = 64'd0;
        micro_start_f3_w    = 64'd0;

        if (ready_to_issue_c && exec_perm_ok_i && cbc_hit_w) begin
            micro_start_valid_w = 1'b1;
            micro_start_len_w   = cbc_insn_len_w;
            micro_start_tpl_w   = cbc_tpl_id_w;
            micro_start_f0_w    = cbc_f0_w;
            micro_start_f1_w    = cbc_f1_w;
            micro_start_f2_w    = cbc_f2_w;
            micro_start_f3_w    = cbc_f3_w;
        end else if ((top_state_q == TOP_PARSE_WAIT) && parse_accept_w &&
                     tpl_query_valid_w && !redirect_i && !ctrl_freeze_w) begin
            micro_start_valid_w = 1'b1;
            micro_start_len_w   = parse_insn_len_w;
            micro_start_tpl_w   = parse_tpl_id_w;
            micro_start_f0_w    = parse_f0_w;
            micro_start_f1_w    = parse_f1_w;
            micro_start_f2_w    = parse_f2_w;
            micro_start_f3_w    = parse_f3_w;
        end
    end

    // Top-level sequencing & fetch assembler
    always_ff @(posedge clk_i) begin : ff_top
        if (!rst_n_i) begin
            top_state_q       <= TOP_IDLE;
            pc_q              <= 64'd0;
            fetch_base_addr_q <= 64'd0;
            fetch_align_q     <= 3'd0;
            fetch_beat_q      <= 2'd0;
            win_bytes_q       <= 128'd0;
            win_valid_bytes_q <= 5'd0;
            halted_fault_q    <= 1'b0;
            top_fault_valid_q <= 1'b0;
            top_fault_code_q  <= FAULT_NONE;
            mpp_latch_valid_q <= 1'b0;
            mpp_latch_store_q <= 1'b0;
            mpp_latch_size_q  <= 2'd0;
            mpp_latch_slot_q  <= 5'd0;
            mpp_latch_disp_q  <= 64'd0;
        end else begin
            top_fault_valid_q <= 1'b0;

            if (cbc_inv_all_w || coh_inv_valid_i || !exec_perm_ok_i || redirect_i) begin
                mpp_latch_valid_q <= 1'b0;
            end

            if (redirect_i) begin
                pc_q           <= redirect_pc_i;
                halted_fault_q <= 1'b0;
                if (top_state_q != TOP_FETCH_RSP) begin
                    top_state_q <= TOP_IDLE;
                end
            end else if (pc_set_valid_i && (top_state_q == TOP_IDLE)) begin
                pc_q           <= pc_set_val_i;
                halted_fault_q <= 1'b0;
            end

            // Clear fault halt on fresh XCMD_ENTER
            if (xcmd_valid_i && (xcmd_op_i == 3'd4)) begin
                halted_fault_q <= 1'b0;
            end

            case (top_state_q)
                TOP_IDLE: begin
                    if (ready_to_issue_c) begin
                        if (!exec_perm_ok_i) begin
                            // I10: live exec permission failure -> fault, never fetch/hit
                            top_fault_valid_q <= 1'b1;
                            top_fault_code_q  <= FAULT_EXEC_PERM;
                            halted_fault_q    <= 1'b1;
                        end else if (cbc_hit_w) begin
                            top_state_q       <= TOP_MICRO_WAIT;
                            mpp_latch_valid_q <= cbc_mpp_valid_w;
                            mpp_latch_store_q <= cbc_mpp_is_store_w;
                            mpp_latch_size_q  <= cbc_mpp_size_w;
                            mpp_latch_slot_q  <= cbc_mpp_base_slot_w;
                            mpp_latch_disp_q  <= cbc_mpp_disp_w;
                        end else begin
                            top_state_q       <= TOP_FETCH_REQ;
                            fetch_base_addr_q <= {pc_q[63:3], 3'b000};
                            fetch_align_q     <= pc_q[2:0];
                            fetch_beat_q      <= 2'd0;
                            win_bytes_q       <= 128'd0;
                            win_valid_bytes_q <= 5'd0;
                            mpp_latch_valid_q <= 1'b0;
                        end
                    end
                end

                TOP_FETCH_REQ: begin
                    if (redirect_i) begin
                        top_state_q <= TOP_IDLE;
                    end else if (imem_req_ready_i) begin
                        top_state_q <= TOP_FETCH_RSP;
                    end
                end

                TOP_FETCH_RSP: begin
                    if (imem_rsp_valid_i) begin
                        if (redirect_i) begin
                            top_state_q <= TOP_IDLE;
                        end else if (imem_rsp_fault_i) begin
                            if (fetch_beat_q == 2'd0) begin
                                top_state_q       <= TOP_IDLE;
                                top_fault_valid_q <= 1'b1;
                                top_fault_code_q  <= FAULT_IMEM_FETCH;
                                halted_fault_q    <= 1'b1;
                            end else if (ctrl_freeze_w) begin
                                top_state_q <= TOP_IDLE;
                            end else begin
                                top_state_q <= TOP_PARSE_REQ;
                            end
                        end else begin : blk_assemble_win
                            logic [63:0]  shifted0_v;
                            logic [127:0] shifted1_v;
                            logic [127:0] shifted2_v;
                            logic [4:0]   b0_bytes_v;
                            logic [3:0]   rem_bytes_v;
                            logic [4:0]   next_valid_v;
                            b0_bytes_v = 5'd8 - {2'b00, fetch_align_q};
                            if (fetch_beat_q == 2'd0) begin
                                shifted0_v        = imem_rsp_rdata_i >> {fetch_align_q, 3'b000};
                                win_bytes_q       <= {64'd0, shifted0_v};
                                win_valid_bytes_q <= b0_bytes_v;
                                fetch_beat_q      <= 2'd1;
                                top_state_q       <= TOP_FETCH_REQ;
                            end else if (fetch_beat_q == 2'd1) begin
                                shifted1_v        = {64'd0, imem_rsp_rdata_i} << {b0_bytes_v[3:0], 3'b000};
                                win_bytes_q       <= win_bytes_q | shifted1_v;
                                next_valid_v      = b0_bytes_v + 5'd8;
                                win_valid_bytes_q <= (next_valid_v > 5'd16) ? 5'd16 : next_valid_v;
                                if (fetch_align_q == 3'd0) begin
                                    top_state_q <= ctrl_freeze_w ? TOP_IDLE : TOP_PARSE_REQ;
                                end else begin
                                    fetch_beat_q <= 2'd2;
                                    top_state_q  <= TOP_FETCH_REQ;
                                end
                            end else begin
                                rem_bytes_v       = 4'd15 - {1'b0, fetch_align_q} + 4'd1;
                                shifted2_v        = {64'd0, imem_rsp_rdata_i} << {rem_bytes_v, 3'b000};
                                win_bytes_q       <= win_bytes_q | shifted2_v;
                                win_valid_bytes_q <= 5'd16;
                                top_state_q       <= ctrl_freeze_w ? TOP_IDLE : TOP_PARSE_REQ;
                            end
                        end
                    end
                end

                TOP_PARSE_REQ: begin
                    if (redirect_i || ctrl_freeze_w) begin
                        top_state_q <= TOP_IDLE;
                    end else if (parse_req_ready_w) begin
                        top_state_q <= TOP_PARSE_WAIT;
                    end
                end

                TOP_PARSE_WAIT: begin
                    if (redirect_i || ctrl_freeze_w) begin
                        top_state_q <= TOP_IDLE;
                    end else if (parse_reject_w) begin
                        top_state_q       <= TOP_IDLE;
                        top_fault_valid_q <= 1'b1;
                        top_fault_code_q  <= parse_fault_code_w;
                        halted_fault_q    <= 1'b1;
                    end else if (parse_accept_w) begin
                        if (!tpl_query_valid_w) begin
                            top_state_q       <= TOP_IDLE;
                            top_fault_valid_q <= 1'b1;
                            top_fault_code_q  <= FAULT_MICRO_UNDEF_TPL;
                            halted_fault_q    <= 1'b1;
                        end else begin
                            top_state_q <= TOP_MICRO_WAIT;
                        end
                    end
                end

                TOP_MICRO_WAIT: begin
                    if (redirect_i) begin
                        top_state_q <= TOP_IDLE;
                    end else if (micro_fault_will_fire_w || micro_assist_will_fire_w ||
                                 micro_fault_valid_w || micro_assist_valid_w) begin
                        top_state_q       <= TOP_IDLE;
                        halted_fault_q    <= 1'b1;
                        mpp_latch_valid_q <= 1'b0;
                    end else if (micro_commit_will_fire_w) begin
                        top_state_q       <= TOP_IDLE;
                        pc_q              <= micro_commit_will_next_pc_w;
                        mpp_latch_valid_q <= 1'b0;
                    end else if (micro_commit_valid_w) begin
                        top_state_q       <= TOP_IDLE;
                        pc_q              <= micro_commit_next_pc_w;
                        mpp_latch_valid_q <= 1'b0;
                    end
                end

                default: begin
                    top_state_q <= TOP_IDLE;
                end
            endcase
        end
    end

    // Submodule instantiations
    mosaic_chimera_ctrl #(
        .CAM_ENTRIES  (CAM_ENTRIES),
        .PROG_ENTRIES (PROG_ENTRIES),
        .MICRO_DEPTH  (MICRO_DEPTH),
        .MAX_STEPS    (PARSE_MAX_STEPS)
    ) i_ctrl (
        .clk_i               (clk_i),
        .rst_n_i             (rst_n_i),
        .hw_caps_i           (hw_caps_i),
        .macro_inflight_i    (micro_inflight_w),
        .cbc_inv_ack_i       (cbc_inv_ack_w),
        .cfg_valid_i         (cfg_valid_i),
        .cfg_ready_o         (cfg_ready_o),
        .cfg_op_i            (cfg_op_i),
        .cfg_idx_i           (cfg_idx_i),
        .cfg_subword_i       (cfg_subword_i),
        .cfg_data_i          (cfg_data_i),
        .cfg_reject_o        (cfg_reject_o),
        .xcmd_valid_i        (xcmd_valid_i),
        .xcmd_ready_o        (xcmd_ready_o),
        .xcmd_op_i           (xcmd_op_i),
        .xcmd_arg_i          (xcmd_arg_i),
        .xcmd_ok_o           (xcmd_ok_o),
        .xcmd_reject_o       (xcmd_reject_o),
        .xcmd_fault_code_o   (xcmd_fault_code_o),
        .cfg_clear_all_o     (ctrl_cfg_clear_all_w),
        .parse_cam_we_o      (ctrl_parse_cam_we_w),
        .parse_cam_idx_o     (ctrl_parse_cam_idx_w),
        .parse_cam_subword_o (ctrl_parse_cam_subword_w),
        .parse_cam_wdata_o   (ctrl_parse_cam_wdata_w),
        .parse_prog_we_o     (ctrl_parse_prog_we_w),
        .parse_prog_idx_o    (ctrl_parse_prog_idx_w),
        .parse_prog_wdata_o  (ctrl_parse_prog_wdata_w),
        .micro_prog_we_o     (ctrl_micro_prog_we_w),
        .micro_prog_idx_o    (ctrl_micro_prog_idx_w),
        .micro_prog_wdata_o  (ctrl_micro_prog_wdata_w),
        .micro_tpl_we_o      (ctrl_micro_tpl_we_w),
        .micro_tpl_idx_o     (ctrl_micro_tpl_idx_w),
        .micro_tpl_wdata_o   (ctrl_micro_tpl_wdata_w),
        .pack_state_o        (ctrl_pack_state_w),
        .staged_state_o      (ctrl_staged_state_w),
        .active_valid_o      (ctrl_active_valid_w),
        .active_pack_hash_o  (ctrl_active_hash_w),
        .decode_epoch_o      (ctrl_decode_epoch_w),
        .chimera_entered_o   (ctrl_entered_w),
        .freeze_admission_o  (ctrl_freeze_w),
        .cbc_inv_all_o       (ctrl_cbc_inv_all_w),
        .inv_acked_o         (unused_ctrl_inv_acked_w),
        .o_activate_ctr_o    (unused_ctrl_activate_ctr_w),
        .o_reject_ctr_o      (unused_ctrl_reject_ctr_w)
    );

    mosaic_chimera_parsevm #(
        .CAM_ENTRIES  (CAM_ENTRIES),
        .PROG_ENTRIES (PROG_ENTRIES),
        .MAX_STEPS    (PARSE_MAX_STEPS)
    ) i_parsevm (
        .clk_i                    (clk_i),
        .rst_n_i                  (rst_n_i),
        .req_valid_i              (parse_req_valid_w),
        .req_ready_o              (parse_req_ready_w),
        .abort_i                  (parse_abort_w),
        .bytes_i                  (win_bytes_q),
        .valid_bytes_i            (win_valid_bytes_q),
        .mode_key_i               (mode_key_i),
        .decode_epoch_i           (ctrl_decode_epoch_w),
        .cfg_clear_all_i          (ctrl_cfg_clear_all_w),
        .cfg_cam_we_i             (ctrl_parse_cam_we_w),
        .cfg_cam_idx_i            (ctrl_parse_cam_idx_w),
        .cfg_cam_subword_i        (ctrl_parse_cam_subword_w),
        .cfg_cam_wdata_i          (ctrl_parse_cam_wdata_w),
        .cfg_prog_we_i            (ctrl_parse_prog_we_w),
        .cfg_prog_idx_i           (ctrl_parse_prog_idx_w),
        .cfg_prog_wdata_i         (ctrl_parse_prog_wdata_w),
        .accept_o                 (parse_accept_w),
        .reject_o                 (parse_reject_w),
        .busy_o                   (unused_parse_busy_w),
        .used_cam_o               (parse_used_cam_w),
        .insn_len_o               (parse_insn_len_w),
        .template_id_o            (parse_tpl_id_w),
        .field0_o                 (parse_f0_w),
        .field1_o                 (parse_f1_w),
        .field2_o                 (parse_f2_w),
        .field3_o                 (parse_f3_w),
        .fault_code_o             (parse_fault_code_w),
        .step_cnt_o               (unused_parse_step_cnt_w),
        .vm_running_o             (unused_parse_vm_running_w),
        .vm_accepted_this_cycle_o (unused_parse_vm_accepted_w),
        .o_cam_hit_ctr_o          (o_cam_hit_ctr_o),
        .o_vm_accept_ctr_o        (parse_vm_accept_ctr_w),
        .o_reject_ctr_o           (parse_reject_ctr_w)
    );

    mosaic_chimera_cbc #(
        .SETS (CBC_SETS),
        .WAYS (CBC_WAYS)
    ) i_cbc (
        .clk_i                  (clk_i),
        .rst_n_i                (rst_n_i),
        .lookup_valid_i         (cbc_lookup_valid_w),
        .va_pc_i                (pc_q),
        .asid_i                 (asid_i),
        .pack_hash_i            (ctrl_active_hash_w),
        .decode_epoch_i         (ctrl_decode_epoch_w),
        .mode_key_i             (mode_key_i),
        .phys_page_i            (phys_page_i),
        .code_gen_i             (code_gen_i),
        .exec_perm_ok_i         (exec_perm_ok_i),
        .hit_o                  (cbc_hit_w),
        .template_id_o          (cbc_tpl_id_w),
        .insn_len_o             (cbc_insn_len_w),
        .field0_o               (cbc_f0_w),
        .field1_o               (cbc_f1_w),
        .field2_o               (cbc_f2_w),
        .field3_o               (cbc_f3_w),
        .mpp_hint_valid_o       (cbc_mpp_valid_w),
        .mpp_hint_is_store_o    (cbc_mpp_is_store_w),
        .mpp_hint_size_o        (cbc_mpp_size_w),
        .mpp_hint_base_slot_o   (cbc_mpp_base_slot_w),
        .mpp_hint_disp_o        (cbc_mpp_disp_w),
        .refill_valid_i         (cbc_refill_valid_w),
        .refill_va_pc_i         (pc_q),
        .refill_asid_i          (asid_i),
        .refill_pack_hash_i     (ctrl_active_hash_w),
        .refill_decode_epoch_i  (ctrl_decode_epoch_w),
        .refill_mode_key_i      (mode_key_i),
        .refill_phys_page_i     (phys_page_i),
        .refill_code_gen_i      (code_gen_i),
        .refill_exec_perm_ok_i  (exec_perm_ok_i),
        .refill_template_id_i   (parse_tpl_id_w),
        .refill_insn_len_i      (parse_insn_len_w),
        .refill_field0_i        (parse_f0_w),
        .refill_field1_i        (parse_f1_w),
        .refill_field2_i        (parse_f2_w),
        .refill_field3_i        (parse_f3_w),
        .refill_mpp_valid_i     (cbc_refill_mpp_valid_w),
        .refill_mpp_is_store_i  (cbc_refill_mpp_store_w),
        .refill_mpp_size_i      (cbc_refill_mpp_size_w),
        .refill_mpp_base_slot_i (cbc_refill_mpp_slot_w),
        .refill_mpp_disp_i      (cbc_refill_mpp_disp_w),
        .inv_all_i              (cbc_inv_all_w),
        .inv_page_valid_i       (coh_inv_valid_i),
        .inv_phys_page_i        (coh_inv_phys_page_c),
        .inv_ack_o              (cbc_inv_ack_w),
        .o_hit_ctr_o            (o_cbc_hit_ctr_o),
        .o_miss_ctr_o           (o_cbc_miss_ctr_o),
        .o_inv_ctr_o            (unused_cbc_inv_ctr_w)
    );

    mosaic_chimera_microvm #(
        .MICRO_DEPTH     (MICRO_DEPTH),
        .MAX_MICRO_STEPS (MICRO_MAX_STEPS)
    ) i_microvm (
        .clk_i                          (clk_i),
        .rst_n_i                        (rst_n_i),
        .start_valid_i                  (micro_start_valid_w),
        .start_ready_o                  (micro_start_ready_w),
        .redirect_i                     (redirect_i),
        .start_pc_i                     (pc_q),
        .start_len_i                    (micro_start_len_w),
        .start_template_id_i            (micro_start_tpl_w),
        .start_field0_i                 (micro_start_f0_w),
        .start_field1_i                 (micro_start_f1_w),
        .start_field2_i                 (micro_start_f2_w),
        .start_field3_i                 (micro_start_f3_w),
        .cfg_clear_all_i                (ctrl_cfg_clear_all_w),
        .cfg_prog_we_i                  (ctrl_micro_prog_we_w),
        .cfg_prog_idx_i                 (ctrl_micro_prog_idx_w),
        .cfg_prog_wdata_i               (ctrl_micro_prog_wdata_w),
        .cfg_tpl_we_i                   (ctrl_micro_tpl_we_w),
        .cfg_tpl_idx_i                  (ctrl_micro_tpl_idx_w),
        .cfg_tpl_wdata_i                (ctrl_micro_tpl_wdata_w),
        .tpl_query_id_i                 (parse_tpl_id_w),
        .tpl_query_valid_o              (tpl_query_valid_w),
        .tpl_query_mpp_valid_o          (tpl_query_mpp_valid_w),
        .tpl_query_mpp_is_store_o       (tpl_query_mpp_store_w),
        .tpl_query_mpp_size_o           (tpl_query_mpp_size_w),
        .tpl_query_mpp_base_is_field_o  (tpl_query_mpp_base_fld_w),
        .tpl_query_mpp_base_sel_o       (tpl_query_mpp_base_sel_w),
        .tpl_query_mpp_disp_is_field_o  (tpl_query_mpp_disp_fld_w),
        .tpl_query_mpp_disp_field_sel_o (tpl_query_mpp_disp_sel_w),
        .tpl_query_mpp_disp_imm_o       (tpl_query_mpp_disp_imm_w),
        .dmem_req_valid_o               (dmem_req_valid_o),
        .dmem_req_ready_i               (dmem_req_ready_i),
        .dmem_req_we_o                  (dmem_req_we_o),
        .dmem_req_addr_o                (dmem_req_addr_o),
        .dmem_req_wdata_o               (dmem_req_wdata_o),
        .dmem_req_size_o                (dmem_req_size_o),
        .dmem_req_commit_auth_o         (dmem_req_commit_auth_o),
        .dmem_rsp_valid_i               (dmem_rsp_valid_i),
        .dmem_rsp_ready_o               (dmem_rsp_ready_o),
        .dmem_rsp_rdata_i               (dmem_rsp_rdata_i),
        .dmem_rsp_fault_i               (dmem_rsp_fault_i),
        .macro_inflight_o               (micro_inflight_w),
        .commit_authorized_o            (unused_micro_commit_auth_w),
        .commit_will_fire_o             (micro_commit_will_fire_w),
        .commit_will_next_pc_o          (micro_commit_will_next_pc_w),
        .fault_will_fire_o              (micro_fault_will_fire_w),
        .assist_will_fire_o             (micro_assist_will_fire_w),
        .commit_valid_o                 (micro_commit_valid_w),
        .commit_pc_o                    (micro_commit_pc_w),
        .commit_next_pc_o               (micro_commit_next_pc_w),
        .commit_len_o                   (micro_commit_len_w),
        .commit_slots_mask_o            (micro_commit_slots_mask_w),
        .fault_valid_o                  (micro_fault_valid_w),
        .fault_code_o                   (micro_fault_code_w),
        .assist_valid_o                 (micro_assist_valid_w),
        .assist_code_o                  (micro_assist_code_w),
        .aux6_o                         (aux6_o),
        .delta_count_o                  (unused_micro_delta_cnt_w),
        .buf_store_valid_o              (unused_micro_buf_store_w),
        .dbg_guest_idx_i                (dbg_guest_idx_i),
        .dbg_guest_val_o                (dbg_guest_val_o),
        .dbg_guest_wr_en_i              (dbg_guest_wr_en_i && !micro_inflight_w),
        .dbg_guest_wr_idx_i             (dbg_guest_wr_idx_i),
        .dbg_guest_wr_val_i             (dbg_guest_wr_val_i),
        .o_uop_ctr_o                    (o_uop_ctr_o),
        .o_commit_ctr_o                 (o_commit_ctr_o),
        .o_rollback_ctr_o               (o_rollback_ctr_o)
    );

    // Output assignments
    assign pc_o                 = pc_q;
    assign pack_state_o         = ctrl_pack_state_w;
    assign staged_state_o       = ctrl_staged_state_w;
    assign active_pack_hash_o   = ctrl_active_hash_w;
    assign decode_epoch_o       = ctrl_decode_epoch_w;
    assign chimera_entered_o    = ctrl_entered_w;
    assign freeze_admission_o   = ctrl_freeze_w;
    assign cbc_hit_o            = cbc_hit_w;
    assign cbc_inv_ack_o        = cbc_inv_ack_w;
    assign parse_used_cam_o     = parse_used_cam_w;
    assign parse_accept_o       = parse_accept_w;
    assign parse_reject_o       = parse_reject_w;
    assign macro_inflight_o     = micro_inflight_w;
    assign halted_on_fault_o    = halted_fault_q;
    assign commit_valid_o       = micro_commit_valid_w;
    assign commit_pc_o          = micro_commit_pc_w;
    assign commit_next_pc_o     = micro_commit_next_pc_w;
    assign commit_len_o         = micro_commit_len_w;
    assign commit_slots_mask_o  = micro_commit_slots_mask_w;
    assign fault_valid_o        = top_fault_valid_q || micro_fault_valid_w;
    assign fault_code_o         = micro_fault_valid_w ? micro_fault_code_w : top_fault_code_q;
    assign assist_valid_o       = micro_assist_valid_w;
    assign assist_code_o        = micro_assist_code_w;
    assign mpp_hint_valid_o     = cbc_mpp_valid_w || mpp_latch_valid_q;
    assign mpp_hint_is_store_o  = cbc_mpp_valid_w ? cbc_mpp_is_store_w : mpp_latch_store_q;
    assign mpp_hint_size_o      = cbc_mpp_valid_w ? cbc_mpp_size_w     : mpp_latch_size_q;
    assign mpp_hint_base_slot_o = cbc_mpp_valid_w ? cbc_mpp_base_slot_w : mpp_latch_slot_q;
    assign mpp_hint_disp_o      = cbc_mpp_valid_w ? cbc_mpp_disp_w     : mpp_latch_disp_q;
    assign o_parsevm_ctr_o      = parse_vm_accept_ctr_w + parse_reject_ctr_w;

endmodule : mosaic_chimera_top

`default_nettype wire
