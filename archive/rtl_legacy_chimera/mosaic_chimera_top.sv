// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- Project Chimera v0.4 L1 Generic Programmable Frontend:
// Top-Level Integrated Frontend (`mosaic_chimera_top`).
//
// Integrates:
//   * 32-Byte 4-beat Sequential Instruction Line Buffer (IBUF)
//   * mosaic_chimera_parsevm (Hybrid Masked-CAM + Bounded ParseVM)
//   * mosaic_chimera_cbc     (Symbolic Unrenamed Decoded-Template Cache + MPP Hint)
//   * mosaic_chimera_microvm (MicroVM + AtomicMacro FP/Vec + Fast DONE Fold)
//   * mosaic_chimera_ctrl    (Transactional Pack Lifecycle & Control)
//
// Active negative-control mutant (none defined in shipping build):
//   - MOSAIC_CHIMERA_MUTANT_IBUF_STALE_COH

`resetall
`default_nettype none

module mosaic_chimera_top #(
    parameter int unsigned CAM_ENTRIES     = 32,
    parameter int unsigned PROG_ENTRIES    = 64,
    parameter int unsigned PARSE_MAX_STEPS = 128,
    parameter int unsigned CBC_SETS        = 16,
    parameter int unsigned CBC_WAYS        = 2,
    parameter int unsigned MICRO_DEPTH     = 256,
    parameter int unsigned MICRO_MAX_STEPS = 128,
    parameter int unsigned GUEST_N         = 32,
    parameter int unsigned FP_N            = 32,
    parameter int unsigned VEC_N           = 32,
    parameter int unsigned TEMP_N          = 16,
    parameter int unsigned IBUF_LINES      = 4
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
    input  logic        phys_page_hi_valid_i = 1'b0,
    input  logic [43:0] phys_page_hi_i       = 44'd0,
    input  logic [((CBC_SETS <= 1) ? 1 : $clog2(CBC_SETS))-1:0] cbc_dbg_set_i = '0,
    input  logic        cbc_dbg_way_i        = 1'b0,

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
    output logic [4:0]  fp_aux5_o,
    output logic [2:0]  fp_rm_o,
    output logic [4:0]  vl_o,
    output logic [1:0]  vsew_o,
    output logic [15:0] vmask_o,
    output logic [3:0]  o_ibuf_bvalid_o,
    output logic        commit_valid_o,
    output logic [63:0] commit_pc_o,
    output logic [63:0] commit_next_pc_o,
    output logic [4:0]  commit_len_o,
    output logic [31:0] commit_slots_mask_o,
    output logic        fault_valid_o,
    output logic [7:0]  fault_code_o,
    output logic        assist_valid_o,
    output logic [7:0]  assist_code_o,

    // GuestStateBank / GuestFPBank / GuestVecBank inspection & idle debug preload
    input  logic [4:0]   dbg_guest_idx_i,
    output logic [63:0]  dbg_guest_val_o,
    input  logic         dbg_guest_wr_en_i,
    input  logic [4:0]   dbg_guest_wr_idx_i,
    input  logic [63:0]  dbg_guest_wr_val_i,

    input  logic [4:0]   dbg_fp_idx_i,
    output logic [63:0]  dbg_fp_val_o,
    input  logic         dbg_fp_wr_en_i,
    input  logic [4:0]   dbg_fp_wr_idx_i,
    input  logic [63:0]  dbg_fp_wr_val_i,

    input  logic [4:0]   dbg_vec_idx_i,
    output logic [127:0] dbg_vec_val_o,
    input  logic         dbg_vec_wr_en_i,
    input  logic [4:0]   dbg_vec_wr_idx_i,
    input  logic [127:0] dbg_vec_wr_val_i,

    // Telemetry counters & CBC scrub debug state
    output logic [31:0] o_cbc_hit_ctr_o,
    output logic [31:0] o_cbc_miss_ctr_o,
    output logic [31:0] o_cam_hit_ctr_o,
    output logic [31:0] o_parsevm_ctr_o,
    output logic [31:0] o_commit_ctr_o,
    output logic [31:0] o_rollback_ctr_o,
    output logic [31:0] o_uop_ctr_o,
    output logic [31:0] o_ibuf_hit_ctr_o,
    output logic [31:0] o_fast_fold_ctr_o,
    output logic [31:0] o_fp_uop_ctr_o,
    output logic [31:0] o_vec_uop_ctr_o,
    output logic [31:0] o_cbc_scrub_ctr_o,
    output logic        o_cbc_dbg_valid_o,
    output logic [63:0] o_cbc_dbg_field0_o
);

    localparam logic [2:0] PACK_ACTIVE = 3'd3;

    localparam logic [7:0] FAULT_NONE            = 8'd0;
    localparam logic [7:0] FAULT_PARSE_REJECT    = 8'd1;
    localparam logic [7:0] FAULT_PARSE_TRUNCATED = 8'd3;
    localparam logic [7:0] FAULT_PARSE_UNDEF     = 8'd4;
    localparam logic [7:0] FAULT_EXEC_PERM       = 8'd5;
    localparam logic [7:0] FAULT_IMEM_FETCH      = 8'd6;
    localparam logic [7:0] FAULT_MICRO_UNDEF_TPL = 8'd7;

`ifdef MOSAIC_CHIMERA_MUTANT_IBUF_STALE_COH
    localparam logic MUT_IBUF_STALE_COH = 1'b1;
`else
    localparam logic MUT_IBUF_STALE_COH = 1'b0;
`endif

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
    logic        cbc_lookup_is_spec_w;
    logic [63:0] cbc_va_pc_w;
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
    logic [63:0] micro_start_pc_w;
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
    logic        unused_ctrl_pack_req_ztso_w;
    logic        unused_ctrl_ztso_en_w;
    logic        unused_ctrl_stack_rat_en_w;
    logic        unused_ctrl_linmem_guard_en_w;
    logic        unused_ctrl_v2_emit_w;
    logic [31:0] unused_ctrl_pack_caps_w;
    logic [31:0] unused_ctrl_staged_req_caps_w;
    logic [3:0]  unused_ctrl_staged_v2_flags_w;
    logic        unused_parse_busy_w;
    logic [7:0]  unused_parse_step_cnt_w;
    logic        unused_parse_vm_running_w;
    logic        unused_parse_vm_accepted_w;
    logic [31:0] unused_cbc_inv_ctr_w;
    logic        unused_micro_commit_auth_w;
    logic [2:0]  unused_micro_delta_cnt_w;
    logic [1:0]  unused_micro_fp_delta_cnt_w;
    logic [1:0]  unused_micro_vec_delta_cnt_w;
    logic        unused_micro_buf_store_w;
    logic        unused_micro_buf_vstore_w;
    /* verilator lint_on UNUSEDSIGNAL */

    // Top frontend state registers
    logic [2:0]   top_state_q;
    logic [63:0]  pc_q;
    logic [63:0]  fetch_base_addr_q;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [2:0]   fetch_align_q;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [1:0]   fetch_beat_q;
    logic         fetch_no_more_q;
    logic         fetch_aborted_q;
    logic [127:0] win_bytes_q;
    logic [4:0]   win_valid_bytes_q;
    logic         halted_fault_q;
    logic         top_fault_valid_q;
    logic [7:0]   top_fault_code_q;

    // N-Line x 32-Byte 4-beat Sequential Instruction Line Buffer (IBUF)
    localparam int unsigned IBUF_LINE_W = (IBUF_LINES <= 1) ? 1 : $clog2(IBUF_LINES);
    logic [3:0]             ibuf_bvalid_q    [0:IBUF_LINES-1];
    logic [63:0]            ibuf_base_q      [0:IBUF_LINES-1];
    logic [15:0]            ibuf_asid_q      [0:IBUF_LINES-1];
    logic [43:0]            ibuf_phys_page_q [0:IBUF_LINES-1];
    logic [15:0]            ibuf_code_gen_q  [0:IBUF_LINES-1];
    logic [63:0]            ibuf_beats_q     [0:IBUF_LINES-1][0:3];
    logic [IBUF_LINE_W-1:0] ibuf_repl_q;
    logic [3:0]             ibuf_any_bvalid_c;
    logic [31:0]            ibuf_hit_ctr_q;

    // Latched Evolution 4 MPP hint across hit execution
    logic        mpp_latch_valid_q;
    logic        mpp_latch_store_q;
    logic [1:0]  mpp_latch_size_q;
    logic [4:0]  mpp_latch_slot_q;
    logic [63:0] mpp_latch_disp_q;

    logic        ready_to_issue_c;
    logic        zero_bubble_ok_c;
    logic [63:0] pc_line_base_c;
    logic [1:0]  pc_beat_idx_c;
    logic [2:0]  pc_byte_in_beat_c;
    logic        ibuf_ctx_perm_c;
    logic [IBUF_LINE_W-1:0] ibuf_hit_line_c;
    logic        ibuf_beat0_hit_c;
    logic [127:0] ibuf_win_bytes_c;
    logic [4:0]   ibuf_win_valid_bytes_c;
    logic [1:0]   ibuf_next_beat_c;
    logic         parse_retry_fetch_c;
    logic [43:0] coh_inv_phys_page_c;
    assign coh_inv_phys_page_c = coh_inv_addr_i[55:12];

    assign cbc_inv_all_w = ctrl_cbc_inv_all_w || fence_i_i;

    always_comb begin : comb_top_lookup
        logic [127:0] w0_v;
        logic [127:0] w1_v;
        logic [127:0] w2_v;
        logic [4:0]   n0_v;
        logic [4:0]   n1_v;
        logic [3:0]   hit_bv_v;

        pc_line_base_c    = {pc_q[63:5], 5'b00000};
        pc_beat_idx_c     = pc_q[4:3];
        pc_byte_in_beat_c = pc_q[2:0];

        ibuf_ctx_perm_c = exec_perm_ok_i &&
                          (MUT_IBUF_STALE_COH || !coh_inv_valid_i) &&
                          !ctrl_freeze_w &&
                          !cbc_inv_all_w;
        ibuf_hit_line_c  = '0;
        ibuf_beat0_hit_c = 1'b0;
        for (int unsigned l = 0; l < IBUF_LINES; l = l + 1) begin
            if (!ibuf_beat0_hit_c && ibuf_ctx_perm_c &&
                ibuf_bvalid_q[l][pc_beat_idx_c] &&
                (ibuf_base_q[l] == pc_line_base_c) &&
                (ibuf_asid_q[l] == asid_i) &&
                (ibuf_phys_page_q[l] == phys_page_i) &&
                (ibuf_code_gen_q[l] == code_gen_i)) begin
                ibuf_beat0_hit_c = 1'b1;
                ibuf_hit_line_c  = IBUF_LINE_W'(l);
            end
        end

        ibuf_any_bvalid_c = 4'b0000;
        for (int unsigned l = 0; l < IBUF_LINES; l = l + 1) begin
            ibuf_any_bvalid_c = ibuf_any_bvalid_c | ibuf_bvalid_q[l];
        end

        hit_bv_v = ibuf_bvalid_q[ibuf_hit_line_c];
        n0_v = 5'd8 - {2'b00, pc_byte_in_beat_c};
        w0_v = {64'd0, (ibuf_beats_q[ibuf_hit_line_c][pc_beat_idx_c] >> {pc_byte_in_beat_c, 3'b000})};
        n1_v = n0_v + 5'd8;
        w1_v = w0_v | ({64'd0, ibuf_beats_q[ibuf_hit_line_c][pc_beat_idx_c + 2'd1]} << {n0_v[3:0], 3'b000});
        w2_v = w1_v | ({64'd0, ibuf_beats_q[ibuf_hit_line_c][pc_beat_idx_c + 2'd2]} << {n1_v[3:0], 3'b000});

        ibuf_win_bytes_c       = w0_v;
        ibuf_win_valid_bytes_c = n0_v;
        ibuf_next_beat_c       = 2'd1;
        if (ibuf_beat0_hit_c && (pc_beat_idx_c < 2'd3) && hit_bv_v[pc_beat_idx_c + 2'd1]) begin
            if ((pc_byte_in_beat_c != 3'd0) && (pc_beat_idx_c < 2'd2) &&
                hit_bv_v[pc_beat_idx_c + 2'd2]) begin
                ibuf_win_bytes_c       = w2_v;
                ibuf_win_valid_bytes_c = 5'd16;
                ibuf_next_beat_c       = 2'd2;
            end else begin
                ibuf_win_bytes_c       = w1_v;
                ibuf_win_valid_bytes_c = (n1_v > 5'd16) ? 5'd16 : n1_v;
                ibuf_next_beat_c       = 2'd2;
            end
        end

        ready_to_issue_c = (top_state_q == TOP_IDLE) && run_en_i &&
                           ctrl_active_valid_w && ctrl_entered_w &&
                           (ctrl_pack_state_w == PACK_ACTIVE) && !ctrl_freeze_w &&
                           !halted_fault_q && !redirect_i && !pc_set_valid_i &&
                           micro_start_ready_w;

        zero_bubble_ok_c = (top_state_q == TOP_MICRO_WAIT) && micro_commit_will_fire_w &&
                           run_en_i && ctrl_active_valid_w && ctrl_entered_w &&
                           (ctrl_pack_state_w == PACK_ACTIVE) && !ctrl_freeze_w &&
                           !halted_fault_q && !redirect_i && !pc_set_valid_i &&
                           !cbc_inv_all_w && !coh_inv_valid_i && exec_perm_ok_i &&
                           (micro_commit_will_next_pc_w[63:12] == pc_q[63:12]) &&
                           micro_start_ready_w;

        cbc_lookup_valid_w   = ready_to_issue_c || zero_bubble_ok_c;
        cbc_lookup_is_spec_w = (top_state_q == TOP_MICRO_WAIT);
        cbc_va_pc_w          = (top_state_q == TOP_MICRO_WAIT) ? micro_commit_will_next_pc_w : pc_q;

        parse_retry_fetch_c = (win_valid_bytes_q < 5'd16) && !fetch_no_more_q &&
                              ((parse_fault_code_w == FAULT_PARSE_REJECT) ||
                               (parse_fault_code_w == FAULT_PARSE_TRUNCATED) ||
                               (parse_fault_code_w == FAULT_PARSE_UNDEF));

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

        // MicroVM launch from CBC hit (cold/idle or zero-bubble relaunch) or ParseVM accept
        micro_start_valid_w = 1'b0;
        micro_start_pc_w    = pc_q;
        micro_start_len_w   = 5'd0;
        micro_start_tpl_w   = 6'd0;
        micro_start_f0_w    = 64'd0;
        micro_start_f1_w    = 64'd0;
        micro_start_f2_w    = 64'd0;
        micro_start_f3_w    = 64'd0;

        if ((ready_to_issue_c && exec_perm_ok_i && cbc_hit_w) ||
            (zero_bubble_ok_c && cbc_hit_w)) begin
            micro_start_valid_w = 1'b1;
            micro_start_pc_w    = cbc_va_pc_w;
            micro_start_len_w   = cbc_insn_len_w;
            micro_start_tpl_w   = cbc_tpl_id_w;
            micro_start_f0_w    = cbc_f0_w;
            micro_start_f1_w    = cbc_f1_w;
            micro_start_f2_w    = cbc_f2_w;
            micro_start_f3_w    = cbc_f3_w;
        end else if ((top_state_q == TOP_PARSE_WAIT) && parse_accept_w &&
                     tpl_query_valid_w && !redirect_i && !ctrl_freeze_w) begin
            micro_start_valid_w = 1'b1;
            micro_start_pc_w    = pc_q;
            micro_start_len_w   = parse_insn_len_w;
            micro_start_tpl_w   = parse_tpl_id_w;
            micro_start_f0_w    = parse_f0_w;
            micro_start_f1_w    = parse_f1_w;
            micro_start_f2_w    = parse_f2_w;
            micro_start_f3_w    = parse_f3_w;
        end
    end

    // Top-level sequencing, IBUF cache & fetch assembler
    always_ff @(posedge clk_i) begin : ff_top
        logic ibuf_inv_now_v;
        if (!rst_n_i) begin
            top_state_q       <= TOP_IDLE;
            pc_q              <= 64'd0;
            fetch_base_addr_q <= 64'd0;
            fetch_align_q     <= 3'd0;
            fetch_beat_q      <= 2'd0;
            fetch_no_more_q   <= 1'b0;
            fetch_aborted_q   <= 1'b0;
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
            for (int unsigned l = 0; l < IBUF_LINES; l = l + 1) begin
                ibuf_bvalid_q[l]    <= 4'b0000;
                ibuf_base_q[l]      <= 64'd0;
                ibuf_asid_q[l]      <= 16'd0;
                ibuf_phys_page_q[l] <= 44'd0;
                ibuf_code_gen_q[l]  <= 16'd0;
                for (int unsigned b = 0; b < 4; b = b + 1) begin
                    ibuf_beats_q[l][b] <= 64'd0;
                end
            end
            ibuf_repl_q       <= '0;
            ibuf_hit_ctr_q    <= 32'd0;
        end else begin
            top_fault_valid_q <= 1'b0;

            ibuf_inv_now_v = cbc_inv_all_w || (!MUT_IBUF_STALE_COH && coh_inv_valid_i) ||
                             ctrl_freeze_w || !exec_perm_ok_i;
            if (ibuf_inv_now_v) begin
                for (int unsigned l = 0; l < IBUF_LINES; l = l + 1) begin
                    ibuf_bvalid_q[l]    <= 4'b0000;
                    ibuf_base_q[l]      <= 64'd0;
                    ibuf_asid_q[l]      <= 16'd0;
                    ibuf_phys_page_q[l] <= 44'd0;
                    ibuf_code_gen_q[l]  <= 16'd0;
                    for (int unsigned b = 0; b < 4; b = b + 1) begin
                        ibuf_beats_q[l][b] <= 64'd0;
                    end
                end
            end

            if (cbc_inv_all_w || coh_inv_valid_i || !exec_perm_ok_i || redirect_i) begin
                mpp_latch_valid_q <= 1'b0;
            end

            if (redirect_i) begin
                pc_q           <= redirect_pc_i;
                halted_fault_q <= 1'b0;
                if (top_state_q == TOP_FETCH_RSP) begin
                    fetch_aborted_q <= 1'b1;
                end else begin
                    top_state_q     <= TOP_IDLE;
                    fetch_aborted_q <= 1'b0;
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
                    fetch_aborted_q <= 1'b0;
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
                        end else if (ibuf_beat0_hit_c) begin
                            top_state_q       <= TOP_PARSE_REQ;
                            fetch_base_addr_q <= {pc_q[63:3], 3'b000};
                            fetch_align_q     <= pc_q[2:0];
                            fetch_beat_q      <= ibuf_next_beat_c;
                            fetch_no_more_q   <= 1'b0;
                            win_bytes_q       <= ibuf_win_bytes_c;
                            win_valid_bytes_q <= ibuf_win_valid_bytes_c;
                            ibuf_hit_ctr_q    <= ibuf_hit_ctr_q + 32'd1;
                            mpp_latch_valid_q <= 1'b0;
                        end else begin
                            top_state_q       <= TOP_FETCH_REQ;
                            fetch_base_addr_q <= {pc_q[63:3], 3'b000};
                            fetch_align_q     <= pc_q[2:0];
                            fetch_beat_q      <= 2'd0;
                            fetch_no_more_q   <= 1'b0;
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
                        if (redirect_i || fetch_aborted_q) begin
                            top_state_q     <= TOP_IDLE;
                            fetch_aborted_q <= 1'b0;
                        end else if (imem_rsp_fault_i) begin
                            if (win_valid_bytes_q == 5'd0) begin
                                top_state_q       <= TOP_IDLE;
                                top_fault_valid_q <= 1'b1;
                                top_fault_code_q  <= FAULT_IMEM_FETCH;
                                halted_fault_q    <= 1'b1;
                            end else if (ctrl_freeze_w) begin
                                top_state_q <= TOP_IDLE;
                            end else begin
                                fetch_no_more_q <= 1'b1;
                                top_state_q     <= TOP_PARSE_REQ;
                            end
                        end else begin : blk_assemble_win
                            logic [63:0]  shifted0_v;
                            logic [127:0] shifted1_v;
                            logic [4:0]   b0_bytes_v;
                            logic [4:0]   next_valid_v;
                            logic [60:0]  rsp_word_addr_v;
                            logic [63:0]  rsp_line_v;
                            logic [1:0]   rsp_beat_v;

                            b0_bytes_v      = 5'd8 - {2'b00, fetch_align_q};
                            rsp_word_addr_v = fetch_base_addr_q[63:3] + {59'd0, fetch_beat_q};
                            rsp_line_v      = {rsp_word_addr_v[60:2], 5'b00000};
                            rsp_beat_v      = rsp_word_addr_v[1:0];

                            if (!ibuf_inv_now_v && (rsp_line_v[63:12] == pc_q[63:12])) begin
                                logic                   match_f_v, free_f_v;
                                logic [IBUF_LINE_W-1:0] match_l_v, free_l_v, dst_l_v;
                                match_f_v = 1'b0;
                                free_f_v  = 1'b0;
                                match_l_v = '0;
                                free_l_v  = '0;
                                for (int unsigned l = 0; l < IBUF_LINES; l = l + 1) begin
                                    if (!match_f_v && (ibuf_bvalid_q[l] != 4'b0000) &&
                                        (ibuf_base_q[l] == rsp_line_v) &&
                                        (ibuf_asid_q[l] == asid_i) &&
                                        (ibuf_phys_page_q[l] == phys_page_i) &&
                                        (ibuf_code_gen_q[l] == code_gen_i)) begin
                                        match_f_v = 1'b1;
                                        match_l_v = IBUF_LINE_W'(l);
                                    end
                                    if (!free_f_v && (ibuf_bvalid_q[l] == 4'b0000)) begin
                                        free_f_v = 1'b1;
                                        free_l_v = IBUF_LINE_W'(l);
                                    end
                                end
                                if (match_f_v) begin
                                    ibuf_bvalid_q[match_l_v][rsp_beat_v] <= 1'b1;
                                    ibuf_beats_q[match_l_v][rsp_beat_v]  <= imem_rsp_rdata_i;
                                end else begin
                                    dst_l_v = free_f_v ? free_l_v : ibuf_repl_q;
                                    if (!free_f_v) ibuf_repl_q <= ibuf_repl_q + IBUF_LINE_W'(1);
                                    ibuf_base_q[dst_l_v]      <= rsp_line_v;
                                    ibuf_asid_q[dst_l_v]      <= asid_i;
                                    ibuf_phys_page_q[dst_l_v] <= phys_page_i;
                                    ibuf_code_gen_q[dst_l_v]  <= code_gen_i;
                                    ibuf_bvalid_q[dst_l_v]    <= (4'b0001 << rsp_beat_v);
                                    for (int unsigned b = 0; b < 4; b = b + 1) begin
                                        ibuf_beats_q[dst_l_v][b] <= (2'(b) == rsp_beat_v) ? imem_rsp_rdata_i : 64'd0;
                                    end
                                end
                            end

                            if (win_valid_bytes_q == 5'd0) begin
                                shifted0_v        = imem_rsp_rdata_i >> {fetch_align_q, 3'b000};
                                win_bytes_q       <= {64'd0, shifted0_v};
                                win_valid_bytes_q <= b0_bytes_v;
                                fetch_beat_q      <= 2'd1;
                            end else begin
                                shifted1_v        = {64'd0, imem_rsp_rdata_i} << {win_valid_bytes_q[3:0], 3'b000};
                                win_bytes_q       <= win_bytes_q | shifted1_v;
                                next_valid_v      = win_valid_bytes_q + 5'd8;
                                win_valid_bytes_q <= (next_valid_v > 5'd16) ? 5'd16 : next_valid_v;
                                fetch_beat_q      <= fetch_beat_q + 2'd1;
                            end
                            top_state_q <= ctrl_freeze_w ? TOP_IDLE : TOP_PARSE_REQ;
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
                        if (parse_retry_fetch_c) begin
                            top_state_q <= TOP_FETCH_REQ;
                        end else begin
                            top_state_q       <= TOP_IDLE;
                            top_fault_valid_q <= 1'b1;
                            top_fault_code_q  <= parse_fault_code_w;
                            halted_fault_q    <= 1'b1;
                        end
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
                        pc_q <= micro_commit_will_next_pc_w;
                        if (zero_bubble_ok_c && cbc_hit_w) begin
                            top_state_q       <= TOP_MICRO_WAIT;
                            mpp_latch_valid_q <= cbc_mpp_valid_w;
                            mpp_latch_store_q <= cbc_mpp_is_store_w;
                            mpp_latch_size_q  <= cbc_mpp_size_w;
                            mpp_latch_slot_q  <= cbc_mpp_base_slot_w;
                            mpp_latch_disp_q  <= cbc_mpp_disp_w;
                        end else begin
                            top_state_q       <= TOP_IDLE;
                            mpp_latch_valid_q <= 1'b0;
                        end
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
        .inv_acked_o              (unused_ctrl_inv_acked_w),
        .o_activate_ctr_o         (unused_ctrl_activate_ctr_w),
        .o_reject_ctr_o           (unused_ctrl_reject_ctr_w),
        .pack_req_ztso_o          (unused_ctrl_pack_req_ztso_w),
        .ztso_en_o                (unused_ctrl_ztso_en_w),
        .active_stack_rat_en_o    (unused_ctrl_stack_rat_en_w),
        .active_linmem_guard_en_o (unused_ctrl_linmem_guard_en_w),
        .active_v2_emit_o         (unused_ctrl_v2_emit_w),
        .active_pack_caps_o       (unused_ctrl_pack_caps_w),
        .staged_req_caps_o        (unused_ctrl_staged_req_caps_w),
        .staged_v2_flags_o        (unused_ctrl_staged_v2_flags_w)
    );

    /* verilator lint_off UNUSEDSIGNAL */
    logic        unused_parse_chunk_req_w;
    logic [4:0]  unused_parse_chunk_bytes_w;
    logic        unused_parse_chunk_active_w;
    logic        unused_parse_need_more_w;
    logic [6:0]  unused_parse_total_len_w;
    /* verilator lint_on UNUSEDSIGNAL */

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
        .chunk_ready_i            (1'b0),
        .chunk_ack_i              (1'b0),
        .accept_o                 (parse_accept_w),
        .reject_o                 (parse_reject_w),
        .busy_o                   (unused_parse_busy_w),
        .used_cam_o               (parse_used_cam_w),
        .insn_len_o               (parse_insn_len_w),
        .chunk_req_o              (unused_parse_chunk_req_w),
        .chunk_bytes_o            (unused_parse_chunk_bytes_w),
        .chunk_active_o           (unused_parse_chunk_active_w),
        .need_more_o              (unused_parse_need_more_w),
        .total_insn_len_o         (unused_parse_total_len_w),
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

    logic        cbc_refill_cross_page_c;
    logic [43:0] cbc_refill_phys_page_hi_c;
    assign cbc_refill_cross_page_c    = ({1'b0, pc_q[11:0]} + {8'd0, parse_insn_len_w}) > 13'd4096;
    assign cbc_refill_phys_page_hi_c = cbc_refill_cross_page_c
                                       ? (phys_page_hi_valid_i ? phys_page_hi_i : (phys_page_i + 44'd1))
                                       : 44'd0;

    mosaic_chimera_cbc #(
        .SETS (CBC_SETS),
        .WAYS (CBC_WAYS)
    ) i_cbc (
        .clk_i                  (clk_i),
        .rst_n_i                (rst_n_i),
        .lookup_valid_i         (cbc_lookup_valid_w),
        .lookup_is_spec_i       (cbc_lookup_is_spec_w),
        .va_pc_i                (cbc_va_pc_w),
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
        .refill_cross_page_i    (cbc_refill_cross_page_c),
        .refill_phys_page_hi_i  (cbc_refill_phys_page_hi_c),
        .inv_all_i              (cbc_inv_all_w),
        .inv_page_valid_i       (coh_inv_valid_i),
        .inv_phys_page_i        (coh_inv_phys_page_c),
        .dbg_set_i              (cbc_dbg_set_i),
        .dbg_way_i              (cbc_dbg_way_i),
        .inv_ack_o              (cbc_inv_ack_w),
        .o_hit_ctr_o            (o_cbc_hit_ctr_o),
        .o_miss_ctr_o           (o_cbc_miss_ctr_o),
        .o_inv_ctr_o            (unused_cbc_inv_ctr_w),
        .o_scrub_ctr_o          (o_cbc_scrub_ctr_o),
        .dbg_valid_o            (o_cbc_dbg_valid_o),
        .dbg_field0_o           (o_cbc_dbg_field0_o),
        /* verilator lint_off PINCONNECTEMPTY */
        .hit_cross_page_o       (),
        .hit_phys_page_hi_o     (),
        .dbg_phys_page_o        (),
        .dbg_cross_page_o       (),
        .dbg_phys_page_hi_o     ()
        /* verilator lint_on PINCONNECTEMPTY */
    );

    mosaic_chimera_microvm #(
        .MICRO_DEPTH     (MICRO_DEPTH),
        .GUEST_N         (GUEST_N),
        .FP_N            (FP_N),
        .VEC_N           (VEC_N),
        .TEMP_N          (TEMP_N),
        .MAX_MICRO_STEPS (MICRO_MAX_STEPS)
    ) i_microvm (
        .clk_i                          (clk_i),
        .rst_n_i                        (rst_n_i),
        .start_valid_i                  (micro_start_valid_w),
        .start_ready_o                  (micro_start_ready_w),
        .redirect_i                     (redirect_i),
        .start_pc_i                     (micro_start_pc_w),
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
        .fp_aux5_o                      (fp_aux5_o),
        .fp_rm_o                        (fp_rm_o),
        .vl_o                           (vl_o),
        .vsew_o                         (vsew_o),
        .vmask_o                        (vmask_o),
        .delta_count_o                  (unused_micro_delta_cnt_w),
        .fp_delta_count_o               (unused_micro_fp_delta_cnt_w),
        .vec_delta_count_o              (unused_micro_vec_delta_cnt_w),
        .buf_store_valid_o              (unused_micro_buf_store_w),
        .buf_vstore_valid_o             (unused_micro_buf_vstore_w),
        .dbg_guest_idx_i                (dbg_guest_idx_i),
        .dbg_guest_val_o                (dbg_guest_val_o),
        .dbg_guest_wr_en_i              (dbg_guest_wr_en_i && !micro_inflight_w),
        .dbg_guest_wr_idx_i             (dbg_guest_wr_idx_i),
        .dbg_guest_wr_val_i             (dbg_guest_wr_val_i),
        .dbg_fp_idx_i                   (dbg_fp_idx_i),
        .dbg_fp_val_o                   (dbg_fp_val_o),
        .dbg_fp_wr_en_i                 (dbg_fp_wr_en_i && !micro_inflight_w),
        .dbg_fp_wr_idx_i                (dbg_fp_wr_idx_i),
        .dbg_fp_wr_val_i                (dbg_fp_wr_val_i),
        .dbg_vec_idx_i                  (dbg_vec_idx_i),
        .dbg_vec_val_o                  (dbg_vec_val_o),
        .dbg_vec_wr_en_i                (dbg_vec_wr_en_i && !micro_inflight_w),
        .dbg_vec_wr_idx_i               (dbg_vec_wr_idx_i),
        .dbg_vec_wr_val_i               (dbg_vec_wr_val_i),
        .o_uop_ctr_o                    (o_uop_ctr_o),
        .o_commit_ctr_o                 (o_commit_ctr_o),
        .o_rollback_ctr_o               (o_rollback_ctr_o),
        .o_fast_fold_ctr_o              (o_fast_fold_ctr_o),
        .o_fp_uop_ctr_o                 (o_fp_uop_ctr_o),
        .o_vec_uop_ctr_o                (o_vec_uop_ctr_o),
        /* verilator lint_off PINCONNECTEMPTY */
        .o_micro_any_valid_o            (),
        .o_tpl_any_valid_o              (),
        .o_dbg_micro0_o                 (),
        .o_dbg_tpl0_start_o             ()
        /* verilator lint_on PINCONNECTEMPTY */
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
    assign parse_reject_o       = parse_reject_w && !parse_retry_fetch_c;
    assign macro_inflight_o     = micro_inflight_w;
    assign halted_on_fault_o    = halted_fault_q;
    assign o_ibuf_bvalid_o      = ibuf_any_bvalid_c;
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
    assign o_ibuf_hit_ctr_o     = ibuf_hit_ctr_q;

endmodule : mosaic_chimera_top

`default_nettype wire
