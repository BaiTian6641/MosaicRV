// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// formal/w27_271b_ctrl_handshake.sv -- Formal Proof Harness for Wave 27
// Phase 27.1 Track 27.1B [P1-W4-CTRL-01] & [P0-POD-PACK-01] Handshake Contract
//
// Proves against canonical `archive/rtl_legacy_chimera/mosaic_chimera_ctrl.sv` under the exact
// `mosaic_core.sv` (`valid && ready`) and `mosaic_fused_dualcore.sv`
// (`g_pod_chimera_ctrl`) gating wrappers:
//   P1: Every accepted xcmd observes a unique next-cycle outcome (ok ^ reject).
//   P2: Unaccepted xcmd (busy QUIESCING / WB-busy / trans-hold) produces ZERO
//       spurious ok/reject pulses (handles 1-cycle pulse & sustained valid).
//   P3: ok => fault_code == 0; reject => fault_code != 0.
//   P4: Unaccepted cfg produces ZERO spurious cfg_reject_o pulses.
//   P5: Rejected xcmd NEVER mutates active_valid, active_pack_hash, or epoch.
//   P6: QUIESCING backpressures cfg & xcmd; WB-busy backpressures xcmd.
//   P7: Pod C1 gated in FUSED/LOCKSTEP rejects in 1 cycle with FAULT_CTRL_LOCKED
//       (8'd18) while leaving C1's underlying ctrl state 100% untouched, and
//       transition hold backpressures both C0 & C1 without dropping commands.
// ============================================================================
`default_nettype none

module w27_271b_ctrl_handshake #(
    parameter bit COLD_SHADOW_BANK_EN = 1'b1
) (
    input  logic        clk_i,
    input  logic        rst_ni,

    // Unconstrained symbolic host inputs (Standalone W4 / Pod C0)
    input  logic [31:0] hw_caps_i,
    input  logic        macro_inflight_i,
    input  logic        cbc_inv_ack_i,
    input  logic [1:0]  cfg_lock_i,
    input  logic        m2_wbq_busy_i,
    input  logic        cfg_valid_i,
    input  logic [1:0]  cfg_op_i,
    input  logic [9:0]  cfg_idx_i,
    input  logic [2:0]  cfg_subword_i,
    input  logic [63:0] cfg_data_i,
    input  logic        xcmd_valid_i,
    input  logic [2:0]  xcmd_op_i,
    input  logic [63:0] xcmd_arg_i,

    // Unconstrained symbolic Pod mode/transition & C1 host inputs
    input  logic        pod_trans_hold_i,
    input  logic        pod_c1_gated_i,
    input  logic        c1_cfg_valid_i,
    input  logic [1:0]  c1_cfg_op_i,
    input  logic [9:0]  c1_cfg_idx_i,
    input  logic [2:0]  c1_cfg_subword_i,
    input  logic [63:0] c1_cfg_data_i,
    input  logic        c1_xcmd_valid_i,
    input  logic [2:0]  c1_xcmd_op_i,
    input  logic [63:0] c1_xcmd_arg_i
);
    localparam logic [2:0] PACK_EMPTY     = 3'd0;
    localparam logic [2:0] PACK_STAGED    = 3'd1;
    localparam logic [2:0] PACK_VALIDATED = 3'd2;
    localparam logic [2:0] PACK_ACTIVE    = 3'd3;
    localparam logic [2:0] PACK_QUIESCING = 3'd4;
    localparam logic [7:0] FAULT_LOCKED   = 8'd18;

    // -------------------------------------------------------------------------
    // 1. Standalone W4 (`mosaic_core.sv` valid && ready handshake wrapper)
    // -------------------------------------------------------------------------
    logic        w4_cfg_ready_w, w4_cfg_reject_w;
    logic        w4_xcmd_ready_w, w4_xcmd_ok_w, w4_xcmd_reject_w;
    logic [7:0]  w4_xcmd_fault_w;
    logic [2:0]  w4_pack_state_w, w4_staged_state_w;
    logic        w4_active_valid_w;
    logic [31:0] w4_active_hash_w;
    logic [7:0]  w4_decode_epoch_w;
    logic        w4_entered_w;

    wire w4_cfg_fire_c  = cfg_valid_i  && w4_cfg_ready_w;
    wire w4_xcmd_fire_c = xcmd_valid_i && w4_xcmd_ready_w;

    mosaic_chimera_ctrl #(
        .CAM_ENTRIES         (32),
        .PROG_ENTRIES        (64),
        .MICRO_DEPTH         (256),
        .MAX_STEPS           (128),
        .COLD_SHADOW_BANK_EN (COLD_SHADOW_BANK_EN),
        .REQUIRE_CRC_EN      (1'b0)
    ) u_w4_ctrl (
        .clk_i               (clk_i),
        .rst_n_i             (rst_ni),
        .cold_en_i           (1'b1),
        .hw_caps_i           (hw_caps_i),
        .macro_inflight_i    (macro_inflight_i),
        .cbc_inv_ack_i       (cbc_inv_ack_i),
        .cfg_lock_i          (cfg_lock_i),
        .m2_wbq_busy_i       (m2_wbq_busy_i),
        .ext_cfg_valid_i     (1'b0),
        .ext_cfg_op_i        (3'd0),
        .ext_cfg_accepted_i  (1'b0),
        .cfg_valid_i         (w4_cfg_fire_c),
        .cfg_ready_o         (w4_cfg_ready_w),
        .cfg_op_i            (cfg_op_i),
        .cfg_idx_i           (cfg_idx_i),
        .cfg_subword_i       (cfg_subword_i),
        .cfg_data_i          (cfg_data_i),
        .cfg_reject_o        (w4_cfg_reject_w),
        .xcmd_valid_i        (w4_xcmd_fire_c),
        .xcmd_ready_o        (w4_xcmd_ready_w),
        .xcmd_op_i           (xcmd_op_i),
        .xcmd_arg_i          (xcmd_arg_i),
        .xcmd_ok_o           (w4_xcmd_ok_w),
        .xcmd_reject_o       (w4_xcmd_reject_w),
        .xcmd_fault_code_o   (w4_xcmd_fault_w),
        .cfg_clear_all_o     (),
        .parse_cam_we_o      (),
        .parse_cam_idx_o     (),
        .parse_cam_subword_o (),
        .parse_cam_wdata_o   (),
        .parse_prog_we_o     (),
        .parse_prog_idx_o    (),
        .parse_prog_wdata_o  (),
        .micro_prog_we_o     (),
        .micro_prog_idx_o    (),
        .micro_prog_wdata_o  (),
        .micro_tpl_we_o      (),
        .micro_tpl_idx_o     (),
        .micro_tpl_wdata_o   (),
        .pack_state_o        (w4_pack_state_w),
        .staged_state_o      (w4_staged_state_w),
        .active_valid_o      (w4_active_valid_w),
        .active_pack_hash_o  (w4_active_hash_w),
        .decode_epoch_o      (w4_decode_epoch_w),
        .chimera_entered_o   (w4_entered_w),
        .freeze_admission_o  (),
        .cbc_inv_all_o       (),
        .inv_acked_o         (),
        .o_activate_ctr_o    (),
        .o_reject_ctr_o      (),
        .pack_req_ztso_o     (),
        .ztso_en_o           (),
        .active_stack_rat_en_o (),
        .active_linmem_guard_en_o (),
        .active_v2_emit_o    (),
        .active_pack_caps_o  (),
        .staged_req_caps_o   (),
        .staged_v2_flags_o   (),
        .active_bank_o       (),
        .cfg_bank_o          (),
        .cfg_stage_scrub_o   (),
        .uoc_inv_all_o       (),
        .uoc_bank_scrub_v_o  (),
        .uoc_bank_scrub_id_o (),
        .uoc_switch_bank_v_o (),
        .epoch_wrap_inv_o    ()
    );

    // -------------------------------------------------------------------------
    // 2. Pod C1 (`mosaic_fused_dualcore.sv` g_pod_chimera_ctrl wrapper)
    // -------------------------------------------------------------------------
    logic        c1_core_cfg_ready_w, c1_core_cfg_reject_w;
    logic        c1_core_xcmd_ready_w, c1_core_xcmd_ok_w, c1_core_xcmd_reject_w;
    logic [7:0]  c1_core_xcmd_fault_w;
    logic [2:0]  c1_pack_state_w, c1_staged_state_w;
    logic        c1_active_valid_w;
    logic [31:0] c1_active_hash_w;
    logic [7:0]  c1_decode_epoch_w;

    logic c1_gated_cfg_rej_q, c1_gated_xcmd_rej_q;
    always_ff @(posedge clk_i) begin
        if (!rst_ni) begin
            c1_gated_cfg_rej_q  <= 1'b0;
            c1_gated_xcmd_rej_q <= 1'b0;
        end else begin
            c1_gated_cfg_rej_q  <= !pod_trans_hold_i && pod_c1_gated_i && c1_cfg_valid_i;
            c1_gated_xcmd_rej_q <= !pod_trans_hold_i && pod_c1_gated_i && c1_xcmd_valid_i;
        end
    end

    wire c1_core_cfg_valid_c  = !pod_trans_hold_i && !pod_c1_gated_i && c1_cfg_valid_i;
    wire c1_core_xcmd_valid_c = !pod_trans_hold_i && !pod_c1_gated_i && c1_xcmd_valid_i;
    wire c1_core_cfg_fire_c   = c1_core_cfg_valid_c  && c1_core_cfg_ready_w;
    wire c1_core_xcmd_fire_c  = c1_core_xcmd_valid_c && c1_core_xcmd_ready_w;

    wire       c1_cfg_ready_o       = !pod_trans_hold_i && (pod_c1_gated_i ? 1'b1 : c1_core_cfg_ready_w);
    wire       c1_cfg_reject_o      = c1_gated_cfg_rej_q || c1_core_cfg_reject_w;
    wire       c1_xcmd_ready_o      = !pod_trans_hold_i && (pod_c1_gated_i ? 1'b1 : c1_core_xcmd_ready_w);
    wire       c1_xcmd_ok_o         = !c1_gated_xcmd_rej_q && c1_core_xcmd_ok_w;
    wire       c1_xcmd_reject_o     = c1_gated_xcmd_rej_q || c1_core_xcmd_reject_w;
    wire [7:0] c1_xcmd_fault_code_o = c1_gated_xcmd_rej_q ? FAULT_LOCKED : c1_core_xcmd_fault_w;

    mosaic_chimera_ctrl #(
        .CAM_ENTRIES         (32),
        .PROG_ENTRIES        (64),
        .MICRO_DEPTH         (256),
        .MAX_STEPS           (128),
        .COLD_SHADOW_BANK_EN (COLD_SHADOW_BANK_EN),
        .REQUIRE_CRC_EN      (1'b0)
    ) u_c1_ctrl (
        .clk_i               (clk_i),
        .rst_n_i             (rst_ni),
        .cold_en_i           (1'b1),
        .hw_caps_i           (hw_caps_i),
        .macro_inflight_i    (macro_inflight_i),
        .cbc_inv_ack_i       (cbc_inv_ack_i),
        .cfg_lock_i          (2'b00),
        .m2_wbq_busy_i       (m2_wbq_busy_i),
        .ext_cfg_valid_i     (1'b0),
        .ext_cfg_op_i        (3'd0),
        .ext_cfg_accepted_i  (1'b0),
        .cfg_valid_i         (c1_core_cfg_fire_c),
        .cfg_ready_o         (c1_core_cfg_ready_w),
        .cfg_op_i            (c1_cfg_op_i),
        .cfg_idx_i           (c1_cfg_idx_i),
        .cfg_subword_i       (c1_cfg_subword_i),
        .cfg_data_i          (c1_cfg_data_i),
        .cfg_reject_o        (c1_core_cfg_reject_w),
        .xcmd_valid_i        (c1_core_xcmd_fire_c),
        .xcmd_ready_o        (c1_core_xcmd_ready_w),
        .xcmd_op_i           (c1_xcmd_op_i),
        .xcmd_arg_i          (c1_xcmd_arg_i),
        .xcmd_ok_o           (c1_core_xcmd_ok_w),
        .xcmd_reject_o       (c1_core_xcmd_reject_w),
        .xcmd_fault_code_o   (c1_core_xcmd_fault_w),
        .cfg_clear_all_o     (),
        .parse_cam_we_o      (),
        .parse_cam_idx_o     (),
        .parse_cam_subword_o (),
        .parse_cam_wdata_o   (),
        .parse_prog_we_o     (),
        .parse_prog_idx_o    (),
        .parse_prog_wdata_o  (),
        .micro_prog_we_o     (),
        .micro_prog_idx_o    (),
        .micro_prog_wdata_o  (),
        .micro_tpl_we_o      (),
        .micro_tpl_idx_o     (),
        .micro_tpl_wdata_o   (),
        .pack_state_o        (c1_pack_state_w),
        .staged_state_o      (c1_staged_state_w),
        .active_valid_o      (c1_active_valid_w),
        .active_pack_hash_o  (c1_active_hash_w),
        .decode_epoch_o      (c1_decode_epoch_w),
        .chimera_entered_o   (),
        .freeze_admission_o  (),
        .cbc_inv_all_o       (),
        .inv_acked_o         (),
        .o_activate_ctr_o    (),
        .o_reject_ctr_o      (),
        .pack_req_ztso_o     (),
        .ztso_en_o           (),
        .active_stack_rat_en_o (),
        .active_linmem_guard_en_o (),
        .active_v2_emit_o    (),
        .active_pack_caps_o  (),
        .staged_req_caps_o   (),
        .staged_v2_flags_o   (),
        .active_bank_o       (),
        .cfg_bank_o          (),
        .cfg_stage_scrub_o   (),
        .uoc_inv_all_o       (),
        .uoc_bank_scrub_v_o  (),
        .uoc_bank_scrub_id_o (),
        .uoc_switch_bank_v_o (),
        .epoch_wrap_inv_o    ()
    );

    // -------------------------------------------------------------------------
    // Formal Assumptions & History Registers
    // -------------------------------------------------------------------------
    logic f_past_valid_q;
    logic f_w4_cfg_acc_q, f_w4_xcmd_acc_q;
    logic f_w4_act_v_q;
    logic [31:0] f_w4_act_hash_q;
    logic [7:0]  f_w4_epoch_q;
    logic [2:0]  f_w4_pstate_q;

    logic f_c1_cfg_acc_q, f_c1_xcmd_acc_q;
    logic f_c1_gated_q, f_c1_trans_q;
    logic f_c1_act_v_q;
    logic [31:0] f_c1_act_hash_q;
    logic [2:0]  f_c1_pstate_q, f_c1_sstate_q;
    logic [7:0]  f_c1_epoch_q;

    // Track scenario witness bits for cover checks
    logic f_saw_quiesce_wait_q;
    logic f_saw_wb_wait_q;
    logic f_saw_bad_val_reject_q;

    // Reset cleanly on cycle 0 (`f_init_q`), then allow arbitrary active cycles (or reset).
    logic f_init_q;
    initial begin
        f_init_q       = 1'b1;
        f_past_valid_q = 1'b0;
    end
    always_ff @(posedge clk_i) begin
        f_init_q <= 1'b0;
    end

    always_ff @(posedge clk_i) begin
        if (!rst_ni) begin
            f_past_valid_q         <= 1'b0;
            f_w4_cfg_acc_q         <= 1'b0;
            f_w4_xcmd_acc_q        <= 1'b0;
            f_w4_act_v_q           <= 1'b0;
            f_w4_act_hash_q        <= 32'd0;
            f_w4_epoch_q           <= 8'd0;
            f_w4_pstate_q          <= PACK_EMPTY;
            f_c1_cfg_acc_q         <= 1'b0;
            f_c1_xcmd_acc_q        <= 1'b0;
            f_c1_gated_q           <= 1'b0;
            f_c1_trans_q           <= 1'b0;
            f_c1_act_v_q           <= 1'b0;
            f_c1_act_hash_q        <= 32'd0;
            f_c1_pstate_q          <= PACK_EMPTY;
            f_c1_sstate_q          <= PACK_EMPTY;
            f_c1_epoch_q           <= 8'd0;
            f_saw_quiesce_wait_q   <= 1'b0;
            f_saw_wb_wait_q        <= 1'b0;
            f_saw_bad_val_reject_q <= 1'b0;
        end else begin
            f_past_valid_q  <= 1'b1;
            f_w4_cfg_acc_q  <= w4_cfg_fire_c;
            f_w4_xcmd_acc_q <= w4_xcmd_fire_c;
            f_w4_act_v_q    <= w4_active_valid_w;
            f_w4_act_hash_q <= w4_active_hash_w;
            f_w4_epoch_q    <= w4_decode_epoch_w;
            f_w4_pstate_q   <= w4_pack_state_w;

            f_c1_cfg_acc_q  <= c1_cfg_valid_i  && c1_cfg_ready_o;
            f_c1_xcmd_acc_q <= c1_xcmd_valid_i && c1_xcmd_ready_o;
            f_c1_gated_q    <= pod_c1_gated_i;
            f_c1_trans_q    <= pod_trans_hold_i;
            f_c1_act_v_q    <= c1_active_valid_w;
            f_c1_act_hash_q <= c1_active_hash_w;
            f_c1_pstate_q   <= c1_pack_state_w;
            f_c1_sstate_q   <= c1_staged_state_w;
            f_c1_epoch_q    <= c1_decode_epoch_w;

            if (xcmd_valid_i && (w4_pack_state_w == PACK_QUIESCING))
                f_saw_quiesce_wait_q <= 1'b1;
            if (xcmd_valid_i && m2_wbq_busy_i)
                f_saw_wb_wait_q <= 1'b1;
            if (w4_xcmd_reject_w && w4_active_valid_w && (w4_xcmd_fault_w == 8'd13))
                f_saw_bad_val_reject_q <= 1'b1;
        end
    end

    // Cycle 0 is active-low reset; cycle 1+ stays out of reset.
    always_comb begin
        if (f_init_q) assume (!rst_ni);
        else          assume (rst_ni);
    end

    always_ff @(posedge clk_i) begin
        if (f_past_valid_q && rst_ni) begin
            // Hardware Pod FSM guarantee: pod_c1_gated_i only rises from trans_hold.
            if (!f_c1_gated_q && pod_c1_gated_i) begin
                assume (f_c1_trans_q);
            end
            // Hardware Pod FSM guarantee: transition never completes while C1 is QUIESCING.
            if (pod_c1_gated_i && !pod_trans_hold_i) begin
                assume (c1_pack_state_w != PACK_QUIESCING);
            end
        end
    end

    // -------------------------------------------------------------------------
    // Formal Safety Properties (assert)
    // -------------------------------------------------------------------------
    always_ff @(posedge clk_i) begin
        if (rst_ni) begin
            // P6: Backpressure conditions
            if (w4_pack_state_w == PACK_QUIESCING) begin
                assert (!w4_cfg_ready_w);
                assert (!w4_xcmd_ready_w);
            end
            if (m2_wbq_busy_i) begin
                assert (!w4_xcmd_ready_w);
            end
            if (pod_trans_hold_i) begin
                assert (!c1_cfg_ready_o);
                assert (!c1_xcmd_ready_o);
            end

            // Mutual exclusion of ok and reject at all times
            assert (!(w4_xcmd_ok_w && w4_xcmd_reject_w));
            assert (!(c1_xcmd_ok_o && c1_xcmd_reject_o));

            // P3: Fault code consistency
            if (w4_xcmd_ok_w)     assert (w4_xcmd_fault_w == 8'd0);
            if (w4_xcmd_reject_w) assert (w4_xcmd_fault_w != 8'd0);
            if (c1_xcmd_ok_o)     assert (c1_xcmd_fault_code_o == 8'd0);
            if (c1_xcmd_reject_o) assert (c1_xcmd_fault_code_o != 8'd0);

            if (f_past_valid_q) begin
                // P1 & P2: Standalone W4 unique 1-to-1 xcmd outcome & zero spurious pulses
                if (f_w4_xcmd_acc_q) begin
                    assert (w4_xcmd_ok_w ^ w4_xcmd_reject_w);
                end else begin
                    assert (!w4_xcmd_ok_w && !w4_xcmd_reject_w);
                end

                // P4: Zero spurious cfg_reject on unaccepted cfg
                if (!f_w4_cfg_acc_q) begin
                    assert (!w4_cfg_reject_w);
                end

                // P5: Rejected xcmd NEVER mutates active pack state (hash/valid/epoch)
                if (w4_xcmd_reject_w && f_w4_act_v_q) begin
                    assert (w4_active_valid_w == 1'b1);
                    assert (w4_active_hash_w  == f_w4_act_hash_q);
                    assert (w4_decode_epoch_w == f_w4_epoch_q);
                end

                // P7: Pod C1 unique 1-to-1 outcome & strict FUSED isolation
                if (f_c1_xcmd_acc_q) begin
                    assert (c1_xcmd_ok_o ^ c1_xcmd_reject_o);
                end else begin
                    assert (!c1_xcmd_ok_o && !c1_xcmd_reject_o);
                end
                if (!f_c1_cfg_acc_q) begin
                    assert (!c1_cfg_reject_o);
                end
                if (!f_c1_trans_q && f_c1_gated_q) begin
                    // Every gated C1 write is rejected with FAULT_CTRL_LOCKED
                    if (f_c1_xcmd_acc_q) begin
                        assert (c1_xcmd_reject_o && !c1_xcmd_ok_o && (c1_xcmd_fault_code_o == FAULT_LOCKED));
                    end
                    if (f_c1_cfg_acc_q) begin
                        assert (c1_cfg_reject_o);
                    end
                    // Underlying u_c1_ctrl state is 100% untouched while gated!
                    assert (c1_active_valid_w == f_c1_act_v_q);
                    assert (c1_active_hash_w  == f_c1_act_hash_q);
                    assert (c1_pack_state_w   == f_c1_pstate_q);
                    assert (c1_staged_state_w == f_c1_sstate_q);
                    assert (c1_decode_epoch_w == f_c1_epoch_q);
                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // Formal Reachability Witnesses (cover)
    // -------------------------------------------------------------------------
    always_ff @(posedge clk_i) begin
        if (f_past_valid_q && rst_ni) begin
            cover (f_saw_quiesce_wait_q && w4_xcmd_ok_w && (w4_pack_state_w == PACK_ACTIVE));
            cover (f_saw_wb_wait_q && w4_xcmd_ok_w);
            cover (f_saw_bad_val_reject_q && (w4_pack_state_w == PACK_ACTIVE));
            cover (c1_xcmd_reject_o && (c1_xcmd_fault_code_o == FAULT_LOCKED) && c1_active_valid_w);
        end
    end
endmodule

`default_nettype wire
