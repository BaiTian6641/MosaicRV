// SPDX-License-Identifier: Apache-2.0
// Formal safety proof harness for mosaic_trimode_dcls_ctrl (MR-S-DCLS)
`default_nettype none

module trimode_dcls_safety_harness (
    input  logic        clk_i,
    input  logic        safety_rst_n_i,
    input  logic        fuse_req_i,
    input  logic        split_req_i,
    input  logic        lockstep_req_i,
    input  logic        lockstep_exit_req_i,
    input  logic        lockstep_hard_lock_i,
    input  logic        sw_coop_ack_i,
    input  logic [7:0]  pending_obligations_i,
    input  logic [15:0] h0_asid_i,
    input  logic [15:0] h1_asid_i,
    input  logic        s0_inflight_busy_i,
    input  logic        s1_inflight_busy_i,
    input  logic        sync_state_done_i,
    input  logic [15:0] pod_irq_vec_i,
    input  logic [63:0] pod_mtime_i,
    input  logic        pod_imem_rsp_v_i,
    input  logic [63:0] pod_imem_rsp_data_i,
    input  logic        pod_dmem_rsp_v_i,
    input  logic [63:0] pod_dmem_rsp_data_i,
    input  logic        s0_retire_valid_i,
    input  logic [63:0] s0_retire_pc_i,
    input  logic [4:0]  s0_retire_rd_i,
    input  logic [63:0] s0_retire_val_i,
    input  logic        s0_store_valid_i,
    input  logic [63:0] s0_store_addr_i,
    input  logic [63:0] s0_store_data_i,
    input  logic [7:0]  s0_store_strb_i,
    input  logic        s0_store_dirty_wb_i,
    input  logic        s0_csr_we_i,
    input  logic [11:0] s0_csr_addr_i,
    input  logic [63:0] s0_csr_val_i,
    input  logic        s0_trap_valid_i,
    input  logic [5:0]  s0_trap_cause_i,
    input  logic        s0_chimera_oob_i,
    input  logic        s1_retire_valid_i,
    input  logic [63:0] s1_retire_pc_i,
    input  logic [4:0]  s1_retire_rd_i,
    input  logic [63:0] s1_retire_val_i,
    input  logic        s1_store_valid_i,
    input  logic [63:0] s1_store_addr_i,
    input  logic [63:0] s1_store_data_i,
    input  logic [7:0]  s1_store_strb_i,
    input  logic        s1_store_dirty_wb_i,
    input  logic        s1_csr_we_i,
    input  logic [11:0] s1_csr_addr_i,
    input  logic [63:0] s1_csr_val_i,
    input  logic        s1_trap_valid_i,
    input  logic [5:0]  s1_trap_cause_i,
    input  logic        s1_chimera_oob_i,
    input  logic        ecc_dbe_i,
    input  logic        selftest_en_i,
    input  logic        inj_err_i,
    input  logic [2:0]  inj_field_sel_i,
    input  logic        inj_fsm_seu_i
);
    localparam logic [6:0] FS_INDEPENDENT   = 7'b0000_000;
    localparam logic [6:0] FS_STOP_ADMIT    = 7'b0001_011;
    localparam logic [6:0] FS_FUSED_RUN     = 7'b0011_110;
    localparam logic [6:0] FS_LOCKSTEP_SYNC = 7'b0110_011;
    localparam logic [6:0] FS_LOCKSTEP_RUN  = 7'b0111_000;
    localparam logic [6:0] FS_LOCKSTEP_EXIT = 7'b1000_111;
    localparam logic [6:0] FS_SAFE_FAULT    = 7'b1111_111;

    logic [15:0] s0_irq_o, s1_irq_o;
    logic [63:0] s0_mt_o, s1_mt_o, s0_id_o, s1_id_o, s0_dd_o, s1_dd_o;
    logic        s0_iv_o, s1_iv_o, s0_dv_o, s1_dv_o;
    logic        ext_st_v;
    logic [63:0] ext_st_a, ext_st_d;
    logic [7:0]  ext_st_s;
    logic [6:0]  fsm_code;
    logic [2:0]  leg_state;
    logic [1:0]  act_mode, err_dr;
    logic        admit_hold, s0_admit_hold, s1_admit_hold;
    logic        s0_urst, s1_urst, irq_mask, l0_finv, l0_snoop, l0_ls;
    logic        pred_clr, bus_clamp, safe_fault, ls_locked, proto_rej;
    logic [7:0]  fault_mask;
    logic [31:0] ls_cyc, fault_cnt;
    logic [6:0]  f_state_inv;
    logic        f_codeword_ok, f_chk_armed, f_d0_st_v, f_d0_st_dirty_wb;
    logic [63:0] f_d0_st_addr, f_d0_st_data, f_c1_st_addr, f_c1_st_data;
    logic [7:0]  f_d0_st_strb, f_c1_st_strb;
    logic        f_cmp_mismatch, f_any_safety_fault;

    mosaic_trimode_dcls_ctrl #(.TIME_SKEW(2), .IRQ_W(16), .XLEN(64)) dut (
        .clk_i                 (clk_i),
        .safety_rst_n_i        (safety_rst_n_i),
        .fuse_req_i            (fuse_req_i),
        .split_req_i           (split_req_i),
        .lockstep_req_i        (lockstep_req_i),
        .lockstep_exit_req_i   (lockstep_exit_req_i),
        .lockstep_hard_lock_i  (lockstep_hard_lock_i),
        .sw_coop_ack_i         (sw_coop_ack_i),
        .pending_obligations_i (pending_obligations_i),
        .h0_asid_i             (h0_asid_i),
        .h1_asid_i             (h1_asid_i),
        .s0_inflight_busy_i    (s0_inflight_busy_i),
        .s1_inflight_busy_i    (s1_inflight_busy_i),
        .sync_state_done_i     (sync_state_done_i),
        .pod_irq_vec_i         (pod_irq_vec_i),
        .pod_mtime_i           (pod_mtime_i),
        .pod_imem_rsp_v_i      (pod_imem_rsp_v_i),
        .pod_imem_rsp_data_i   (pod_imem_rsp_data_i),
        .pod_dmem_rsp_v_i      (pod_dmem_rsp_v_i),
        .pod_dmem_rsp_data_i   (pod_dmem_rsp_data_i),
        .s0_irq_vec_o          (s0_irq_o),
        .s0_mtime_o            (s0_mt_o),
        .s0_imem_rsp_v_o       (s0_iv_o),
        .s0_imem_rsp_data_o    (s0_id_o),
        .s0_dmem_rsp_v_o       (s0_dv_o),
        .s0_dmem_rsp_data_o    (s0_dd_o),
        .s1_irq_vec_o          (s1_irq_o),
        .s1_mtime_o            (s1_mt_o),
        .s1_imem_rsp_v_o       (s1_iv_o),
        .s1_imem_rsp_data_o    (s1_id_o),
        .s1_dmem_rsp_v_o       (s1_dv_o),
        .s1_dmem_rsp_data_o    (s1_dd_o),
        .s0_retire_valid_i     (s0_retire_valid_i),
        .s0_retire_pc_i        (s0_retire_pc_i),
        .s0_retire_rd_i        (s0_retire_rd_i),
        .s0_retire_val_i       (s0_retire_val_i),
        .s0_store_valid_i      (s0_store_valid_i),
        .s0_store_addr_i       (s0_store_addr_i),
        .s0_store_data_i       (s0_store_data_i),
        .s0_store_strb_i       (s0_store_strb_i),
        .s0_store_dirty_wb_i   (s0_store_dirty_wb_i),
        .s0_csr_we_i           (s0_csr_we_i),
        .s0_csr_addr_i         (s0_csr_addr_i),
        .s0_csr_val_i          (s0_csr_val_i),
        .s0_trap_valid_i       (s0_trap_valid_i),
        .s0_trap_cause_i       (s0_trap_cause_i),
        .s0_chimera_oob_i      (s0_chimera_oob_i),
        .s1_retire_valid_i     (s1_retire_valid_i),
        .s1_retire_pc_i        (s1_retire_pc_i),
        .s1_retire_rd_i        (s1_retire_rd_i),
        .s1_retire_val_i       (s1_retire_val_i),
        .s1_store_valid_i      (s1_store_valid_i),
        .s1_store_addr_i       (s1_store_addr_i),
        .s1_store_data_i       (s1_store_data_i),
        .s1_store_strb_i       (s1_store_strb_i),
        .s1_store_dirty_wb_i   (s1_store_dirty_wb_i),
        .s1_csr_we_i           (s1_csr_we_i),
        .s1_csr_addr_i         (s1_csr_addr_i),
        .s1_csr_val_i          (s1_csr_val_i),
        .s1_trap_valid_i       (s1_trap_valid_i),
        .s1_trap_cause_i       (s1_trap_cause_i),
        .s1_chimera_oob_i      (s1_chimera_oob_i),
        .ecc_dbe_i             (ecc_dbe_i),
        .selftest_en_i         (selftest_en_i),
        .inj_err_i             (inj_err_i),
        .inj_field_sel_i       (inj_field_sel_i),
        .inj_fsm_seu_i         (inj_fsm_seu_i),
        .ext_store_valid_o     (ext_st_v),
        .ext_store_addr_o      (ext_st_a),
        .ext_store_data_o      (ext_st_d),
        .ext_store_strb_o      (ext_st_s),
        .fsm_state_code_o      (fsm_code),
        .legacy_fusion_state_o (leg_state),
        .active_mode_o         (act_mode),
        .admit_hold_o          (admit_hold),
        .s0_admit_hold_o       (s0_admit_hold),
        .s1_admit_hold_o       (s1_admit_hold),
        .s0_uarch_rst_o        (s0_urst),
        .s1_uarch_rst_o        (s1_urst),
        .irq_mask_o            (irq_mask),
        .l0_flash_inv_o        (l0_finv),
        .l0_snoop_en_o         (l0_snoop),
        .l0_lockstep_mode_o    (l0_ls),
        .pred_lockstep_clear_o (pred_clr),
        .bus_clamp_o           (bus_clamp),
        .safe_fault_o          (safe_fault),
        .lockstep_locked_o     (ls_locked),
        .protocol_reject_o     (proto_rej),
        .err_dr_o              (err_dr),
        .fault_cause_mask_o    (fault_mask),
        .o_lockstep_cyc_o      (ls_cyc),
        .o_fault_cnt_o         (fault_cnt),
        .f_state_inv_o         (f_state_inv),
        .f_codeword_ok_o       (f_codeword_ok),
        .f_chk_armed_o         (f_chk_armed),
        .f_d0_st_v_o           (f_d0_st_v),
        .f_d0_st_addr_o        (f_d0_st_addr),
        .f_d0_st_data_o        (f_d0_st_data),
        .f_d0_st_strb_o        (f_d0_st_strb),
        .f_d0_st_dirty_wb_o    (f_d0_st_dirty_wb),
        .f_c1_st_addr_o        (f_c1_st_addr),
        .f_c1_st_data_o        (f_c1_st_data),
        .f_c1_st_strb_o        (f_c1_st_strb),
        .f_cmp_mismatch_o      (f_cmp_mismatch),
        .f_any_safety_fault_o  (f_any_safety_fault)
    );

    reg f_past_valid = 1'b0;
    always @(posedge clk_i) f_past_valid <= 1'b1;

    always @(*) begin
        if (!f_past_valid) assume (!safety_rst_n_i);
    end

    always @(posedge clk_i) begin
        if (f_past_valid && safety_rst_n_i) begin
            // Inductive dual-rail & Hamming(7,4) codeword invariants (PROVED, never assumed!)
            assert (f_state_inv == ~fsm_code);
            assert (f_codeword_ok);

            // P1: Zero Corrupted Store Escape (I-089) across BOTH RUN and EXIT drain
            if ((fsm_code == FS_LOCKSTEP_RUN || fsm_code == FS_LOCKSTEP_EXIT) && f_chk_armed &&
                (f_d0_st_v != s1_store_valid_i ||
                 (f_d0_st_v && (f_d0_st_addr != f_c1_st_addr ||
                                f_d0_st_data != f_c1_st_data ||
                                f_d0_st_strb != f_c1_st_strb ||
                                f_d0_st_dirty_wb != s1_store_dirty_wb_i)) ||
                 f_cmp_mismatch || ecc_dbe_i)) begin
                assert (!ext_st_v);
                assert (bus_clamp);
                assert (^err_dr == 1'b0);
            end
            if ((fsm_code == FS_LOCKSTEP_RUN || fsm_code == FS_LOCKSTEP_EXIT) && ext_st_v) begin
                assert (f_chk_armed);
                assert (f_d0_st_v && s1_store_valid_i);
                assert (f_d0_st_addr == f_c1_st_addr);
                assert (f_d0_st_data == f_c1_st_data);
                assert (f_d0_st_strb == f_c1_st_strb);
                assert (f_d0_st_dirty_wb == s1_store_dirty_wb_i);
                assert (!f_cmp_mismatch && !ecc_dbe_i && !inj_fsm_seu_i);
                assert (!bus_clamp);
                assert (^err_dr == 1'b1);
            end

            // P2: Sticky Fail-Safe Latch (never leaves FS_SAFE_FAULT without cold reset)
            if ($past(safety_rst_n_i) && ($past(fsm_code) == FS_SAFE_FAULT)) begin
                assert (fsm_code == FS_SAFE_FAULT);
                assert (bus_clamp);
                assert (!ext_st_v);
                assert (safe_fault);
            end
            if ($past(safety_rst_n_i) && $past(f_any_safety_fault)) begin
                assert (fsm_code == FS_SAFE_FAULT);
            end

            // P3: Hard-Lock Immutability (cannot exit lockstep back to SPLIT when locked)
            if ($past(safety_rst_n_i) && $past(ls_locked)) begin
                assert (ls_locked);
            end
            if ($past(safety_rst_n_i) && ($past(fsm_code) == FS_LOCKSTEP_RUN) &&
                $past(ls_locked) && !$past(f_any_safety_fault)) begin
                assert (fsm_code == FS_LOCKSTEP_RUN);
            end

            // P4: FSM SEU Immediate Containment
            if (inj_fsm_seu_i) begin
                assert (bus_clamp);
                assert (!ext_st_v);
                assert (err_dr == 2'b11);
                assert (safe_fault);
            end

            // P5: Zero Cross-Slice L0 Snoop in Lockstep (SYNC/RUN/EXIT)
            if (fsm_code == FS_LOCKSTEP_RUN || fsm_code == FS_LOCKSTEP_SYNC ||
                fsm_code == FS_LOCKSTEP_EXIT) begin
                assert (!l0_snoop);
                assert (l0_ls);
            end

            // P6: External IRQ & Memory Responses Masked During Sync; uarch resets gated by both_idle
            if (fsm_code == FS_LOCKSTEP_SYNC) begin
                assert (irq_mask);
                assert (s0_irq_o == 16'd0);
                assert (s1_irq_o == 16'd0);
                assert (!s0_iv_o && !s0_dv_o);
                assert (!s1_iv_o && !s1_dv_o);
                if (s0_inflight_busy_i || s1_inflight_busy_i) begin
                    assert (!s0_urst && !s1_urst);
                end
            end

            // P7: Staggered Admit Hold Consistency & Exit Drain Safety
            assert (admit_hold == (s0_admit_hold || s1_admit_hold));
            if (fsm_code == FS_LOCKSTEP_RUN && !f_chk_armed && !f_any_safety_fault) begin
                assert (!s0_admit_hold && s1_admit_hold);
            end
            if (fsm_code == FS_LOCKSTEP_EXIT) begin
                assert (s0_admit_hold);
            end

            // P8: Spurious S1 Activity During D-cycle Arming Window Immediately Faults
            if ((fsm_code == FS_LOCKSTEP_RUN || fsm_code == FS_LOCKSTEP_EXIT) && !f_chk_armed &&
                (s1_retire_valid_i || s1_store_valid_i || s1_csr_we_i || s1_trap_valid_i || s1_chimera_oob_i)) begin
                assert (f_any_safety_fault);
                assert (bus_clamp);
                assert (!ext_st_v);
                assert (safe_fault);
            end

            // P9: Safety-First Tie-Break in FS_INDEPENDENT (lockstep_req_i beats fuse_req_i)
            if ($past(safety_rst_n_i) && ($past(fsm_code) == FS_INDEPENDENT) &&
                $past(lockstep_req_i) && $past(fuse_req_i) && !$past(f_any_safety_fault)) begin
                assert (fsm_code != FS_STOP_ADMIT);
                if ($past(pending_obligations_i) == 8'd0) begin
                    assert (fsm_code == FS_LOCKSTEP_SYNC);
                end
            end

            // Reachability covers across all 3 operating modes + staggered entry/exit + drain + fault
            cover (fsm_code == FS_FUSED_RUN);
            cover (fsm_code == FS_LOCKSTEP_RUN && ext_st_v);
            cover (fsm_code == FS_LOCKSTEP_RUN && f_chk_armed && f_d0_st_v && s1_store_valid_i &&
                   f_d0_st_addr == f_c1_st_addr && f_d0_st_data == f_c1_st_data &&
                   f_d0_st_strb == f_c1_st_strb && f_d0_st_dirty_wb != s1_store_dirty_wb_i &&
                   bus_clamp && !ext_st_v);
            cover (fsm_code == FS_LOCKSTEP_RUN && !s0_admit_hold && s1_admit_hold);
            cover (fsm_code == FS_LOCKSTEP_EXIT && ext_st_v);
            cover (fsm_code == FS_LOCKSTEP_EXIT && s0_admit_hold && !s1_admit_hold);
            cover ($past(safety_rst_n_i) && ($past(fsm_code) == FS_LOCKSTEP_EXIT) && (fsm_code == FS_INDEPENDENT));
            cover (fsm_code == FS_LOCKSTEP_RUN && ls_locked && proto_rej);
            cover (fsm_code == FS_SAFE_FAULT && fault_mask != 8'd0);
        end
    end

endmodule

`default_nettype wire
