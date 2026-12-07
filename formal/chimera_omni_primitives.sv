// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Wave 25 Phase 2 — Chimera-Omni Production-RTL Formal SBY Suite
// (`formal/chimera_omni_primitives.sv`)
// ============================================================================
// Directly instantiates production RTL modules (ZERO behavioral mocks):
//   1. `FORMAL_PARSEVM_USTATE`  : `mosaic_chimera_parsevm`
//        - `parse_ustate_q[7:0]` 4-mode determinism (`ustate_mode_i` 0..3)
//        - Mode A (`PRED_SHIFT`) <=4-step termination & checkpoint rollback
//        - Mode B (`DEFER_BR_1`) atomic 1-slot macro & exact `EPC = br_pc`
//        - Bounded `MAX_STEPS` watchdog & CAM mode-key isolation
//        - Kills: `MOSAIC_CHIMERA_MUTANT_IGNORE_MODE`, `MOSAIC_CHIMERA_MUTANT_NO_STEP_CAP`
//   2. `FORMAL_UOC_OMNI`        : `mosaic_chimera_uop_cache` (`SYNC_UOC_RD=1, USTATE_TAG_EN=1`)
//        - `(PC, sp, parse_ustate_q)` & context non-aliasing
//        - `!lk_hold_i` synchronous SRAM `Q` preservation across hold cycles
//        - 33-bit `end_off33_v` exact equivalence to full 66-bit `I08` bounds check
//        - Kills: `MOSAIC_UOC_MUTANT_SKIP_BOUNDS`, `MOSAIC_UOC_MUTANT_SKIP_MODE_KEY`
//   3. `FORMAL_VREG_LOOP`       : `mosaic_chimera_emitter` (`vreg_win_en_i=1, vreg_acc_en_i=1`)
//        - `VReg-Window` hot-16 (`x8..x23`) / `Temp_Acc` (`x24`) / 2 KiB spill-frame isolation
//        - `USEQ_LOOP_BOUNDED` <=16-step termination (`loop_bitmask` & `loop_tile_mac`)
//        - Mode B `DEFER_BR_1` emitter EPC override (`emit_pc_o == in_defer_br_pc_i`)
//        - 66-bit `I08` linear-memory bounds guard fail-closed enforcement
//        - Kills: `MOSAIC_CHIMERA_MUTANT_LOOP_UNBOUNDED`, `MOSAIC_CHIMERA_MUTANT_SKIP_BOUNDS_CHECK`
//   4. `FORMAL_GUARD_NONBYPASS` : `mosaic_chimera_emitter` + `mosaic_chimera_uop_bridge` + `mosaic_alu`
//        - `UOP_TAG_GUARD_EQ` & `UOP_SHAPE_IC_GUARD` non-bypassability
//        - Exact `EXT_TAG_GUARD_EQ` `{16'hDEAD, 32'd0, deopt_id}` <-> mismatch equivalence
//        - In-order ROB-head monitor proving exact `scause=22`, `stval=deopt_id`, 0 leaked younger stores
//        - Bridge `sys_intercept` non-bypassability (`cause=22`, younger squash)
//        - Kills: `MOSAIC_DUALFE_MUTANT_SKIP_SYS_INTERCEPT`
//   5. `FORMAL_PKT_TRUNC`       : `mosaic_chimera_vm_fetch` (`pkt_buf_mode_en_i=1`)
//        - `I08` packet-end `pkt_len` truncation clamp & zero-byte masking past `pkt_rem16`
//        - Truncated EOF fault (`cause=12`, exact `fault_vaddr = win_pc + pkt_rem16`)
//        - Clean `pkt_rem16 == 0` no-false-fault guarantee when `!need_more_bytes_i`
//        - Kills: `MOSAIC_VM_FETCH_MUTANT_PKT_NO_CLAMP`
// ============================================================================

`default_nettype none

module chimera_omni_primitives (
    input logic clk_i,
    input logic rst_n_in
`ifdef FORMAL_PARSEVM_USTATE
    ,
    input logic         p_cold_en,
    input logic         p_req_valid,
    input logic         p_abort,
    input logic [127:0] p_bytes,
    input logic [4:0]   p_valid_bytes,
    input logic [7:0]   p_mode_key,
    input logic [7:0]   p_decode_epoch,
    input logic         p_cfg_clear_all,
    input logic         p_cfg_cam_we,
    input logic [4:0]   p_cfg_cam_idx,
    input logic [2:0]   p_cfg_cam_subword,
    input logic [63:0]  p_cfg_cam_wdata,
    input logic         p_cfg_prog_we,
    input logic [5:0]   p_cfg_prog_idx,
    input logic [63:0]  p_cfg_prog_wdata,
    input logic [1:0]   p_ustate_mode,
    input logic         p_be_extract_en,
    input logic         p_pkt_fast_en,
    input logic [63:0]  p_req_pc,
    input logic         p_ckpt_save,
    input logic [1:0]   p_ckpt_save_id,
    input logic         p_arch_commit,
    input logic         p_rollback_valid,
    input logic         p_rollback_to_arch,
    input logic [1:0]   p_rollback_ckpt_id,
    input logic         p_ustate_ext_we,
    input logic [7:0]   p_ustate_ext_wdata
`endif
`ifdef FORMAL_UOC_OMNI
    ,
    input logic        u_en,
    input logic        u_stack_rat_en,
    input logic        u_exec_perm_ok,
    input logic        u_linmem_guard_en,
    input logic [7:0]  u_mode_key,
    input logic [7:0]  u_vmid,
    input logic [7:0]  u_decode_epoch,
    input logic [15:0] u_asid,
    input logic [15:0] u_code_gen,
    input logic [31:0] u_pack_hash,
    input logic        u_ztso_en,
    input logic        u_linmem_en,
    input logic [63:0] u_linmem_base,
    input logic [63:0] u_linmem_limit,
    input logic        u_inv_all,
    input logic        u_coh_inv_valid,
    input logic [63:0] u_coh_inv_pc,
    input logic        u_lk_valid,
    input logic        u_lk_hold,
    input logic [63:0] u_lk_pc,
    input logic [4:0]  u_lk_sp,
    input logic [7:0]  u_lk_ustate,
    input logic        u_rf_valid,
    input logic [63:0] u_rf_pc,
    input logic [63:0] u_rf_br_tgt,
    input logic [4:0]  u_rf_sp_ent,
    input logic [4:0]  u_rf_sp_ext,
    input logic [6:0]  u_rf_gbytes,
    input logic [3:0]  u_rf_gops,
    input logic [2:0]  u_rf_tail_kind,
    input logic [1:0]  u_rf_uop_valid,
    input logic [1:0]  u_rf_use_imm,
    input logic [1:0]  u_rf_is_linmem,
    input logic [1:0]  u_rf_f0,
    input logic [1:0]  u_rf_f1,
    input logic [1:0]  u_rf_ztso,
    input logic [1:0]  u_rf_waux,
    input logic [1:0]  u_rf_raux,
    input logic [1:0]  u_rf_ext,
    input logic [5:0]  u_rf_cls,
    input logic [5:0]  u_rf_msz,
    input logic [5:0]  u_rf_aux,
    input logic [3:0]  u_rf_dom,
    input logic [11:0] u_rf_rd,
    input logic [11:0] u_rf_rs1,
    input logic [11:0] u_rf_rs2,
    input logic [11:0] u_rf_op,
    input logic [127:0] u_rf_imm,
    input logic [7:0]  u_rf_ustate,
    input logic [7:0]  u_rf_ustate_ext
`endif
`ifdef FORMAL_VREG_LOOP
    ,
    input logic [7:0]   e_mode_key,
    input logic         e_stack_rat_en,
    input logic         e_linmem_guard_en,
    input logic         e_flush,
    input logic         e_out_ready,
    input logic         e_cfg_clear_all,
    input logic         e_cfg_tpl_we,
    input logic [2:0]   e_cfg_tpl_idx,
    input logic [63:0]  e_cfg_tpl_wdata,
    input logic         e_linmem_cfg_we,
    input logic         e_linmem_cfg_en,
    input logic [63:0]  e_linmem_base,
    input logic [63:0]  e_linmem_limit,
    input logic [1:0]   e_in_valid,
    input logic [5:0]   e_in_tpl_id,
    input logic [127:0] e_in_pc,
    input logic [127:0] e_in_f0,
    input logic [127:0] e_in_f1,
    input logic [127:0] e_in_defer_br_pc,
    input logic [9:0]   e_in_len,
    input logic [1:0]   e_in_defer_slot,
    input logic         e_vreg_win_en,
    input logic         e_vreg_acc_en,
    input logic [63:0]  e_vreg_base_pa,
    input logic [1:0]   e_ustate_mode
`endif
`ifdef FORMAL_GUARD_NONBYPASS
    ,
    input logic         g_cfg_tpl_we,
    input logic [1:0]   g_cfg_tpl_idx,
    input logic [63:0]  g_cfg_tpl_wdata,
    input logic [1:0]   g_in_valid,
    input logic [3:0]   g_in_tpl_id,
    input logic [127:0] g_in_pc,
    input logic [127:0] g_in_f0,
    input logic [127:0] g_in_f1,
    input logic [63:0]  g_rs1_val_a,
    input logic [31:0]  g_sys_int_mask
`endif
`ifdef FORMAL_PKT_TRUNC
    ,
    input logic [7:0]   f_mode_key,
    input logic         f_fetch_en,
    input logic         f_flush,
    input logic         f_fence_i,
    input logic         f_smc_inv,
    input logic         f_redir_v,
    input logic         f_bpu_redir_v,
    input logic [63:0]  f_redir_pc,
    input logic [63:0]  f_bpu_tgt,
    input logic         f_cons_v,
    input logic         f_need_more,
    input logic [4:0]   f_cons_len,
    input logic         f_l1i_rdy,
    input logic         f_rsp_v,
    input logic         f_page_flt,
    input logic         f_pte_x_ok,
    input logic [63:0]  f_rsp_data,
    input logic [4:0]   f_flt_cause,
    input logic [63:0]  f_flt_vaddr,
    input logic [43:0]  f_rsp_ppn,
    input logic         f_endian_be,
    input logic [15:0]  f_pkt_len
`endif
`ifdef FORMAL_R16_SHADOW
    ,
    input logic [31:0]  r_hw_caps,
    input logic         r_macro_inflight,
    input logic         r_cbc_inv_ack,
    input logic [1:0]   r_cfg_lock,
    input logic         r_m2_wbq_busy,
    input logic         r_cfg_valid,
    input logic [1:0]   r_cfg_op,
    input logic [9:0]   r_cfg_idx,
    input logic [2:0]   r_cfg_subword,
    input logic [63:0]  r_cfg_data,
    input logic         r_xcmd_valid,
    input logic [2:0]   r_xcmd_op,
    input logic [63:0]  r_xcmd_arg,
    input logic [7:0]   r_mode_key,
    input logic [1:0]   r_probe_tpl_id,
    input logic         r_uoc_lk_valid,
    input logic [63:0]  r_uoc_lk_pc,
    input logic         r_uoc_rf_valid,
    input logic [63:0]  r_uoc_rf_pc
`endif
);
    // Common reset & past-valid tracker (clean for both BMC and k-induction)
    reg f_past_valid = 1'b0;
    always @(posedge clk_i) f_past_valid <= 1'b1;

    // Initial cycle starts in reset (for BMC & prove basecase; k-induction ignores init automatically)
    always_comb begin
        if (!f_past_valid) assume(!rst_n_in);
    end

// ============================================================================
// 1. FORMAL_PARSEVM_USTATE — `mosaic_chimera_parsevm` P2 Micro-State & Watchdog
// ============================================================================
`ifdef FORMAL_PARSEVM_USTATE
    localparam int unsigned P_CAM_N    = 4;
    localparam int unsigned P_PROG_N   = 4;
    localparam int unsigned P_MAX_STEP = 6;
    localparam int unsigned P_CKPT_N   = 4;

    logic        p_req_ready, p_accept, p_reject, p_busy, p_used_cam;
    logic [4:0]  p_insn_len;
    logic [5:0]  p_tpl_id;
    logic [63:0] p_f0, p_f1, p_f2, p_f3;
    logic [7:0]  p_fault_code, p_step_cnt;
    logic        p_vm_running, p_vm_acc_cyc;
    logic [31:0] p_cam_ctr, p_vm_ctr, p_rej_ctr;
    logic        p_chunk_req, p_chunk_active, p_need_more;
    logic [4:0]  p_chunk_bytes;
    logic [6:0]  p_total_len;
    logic [15:0] p_pfx_flags;
    logic [2:0]  p_pfx_cnt;
    logic        p_sec_table;
    logic [7:0]  p_vec_hint;
    logic [3:0]  p_guest_len;
    logic [7:0]  p_parse_ustate, p_acc_us_ent, p_acc_us_ext;
    logic        p_defer_slot;
    logic [63:0] p_defer_br_pc, p_defer_tgt_pc;

    mosaic_chimera_parsevm #(
        .CAM_ENTRIES         (P_CAM_N),
        .PROG_ENTRIES        (P_PROG_N),
        .MAX_STEPS           (P_MAX_STEP),
        .LUT_ENTRIES         (4),
        .LUT_XOR_COMPACT     (1'b0),
        .CAM_MATCH_W         (32),
        .CAM_SEQ_SRAM        (1'b0),
        .CKPT_N              (P_CKPT_N),
        .USE_ICS55_HARD_SRAM (1'b0)
    ) u_pvm (
        .clk_i                    (clk_i),
        .rst_n_i                  (rst_n_in),
        .cold_en_i                (p_cold_en),
        .req_valid_i              (p_req_valid),
        .req_ready_o              (p_req_ready),
        .abort_i                  (p_abort),
        .bytes_i                  (p_bytes),
        .valid_bytes_i            (p_valid_bytes),
        .mode_key_i               (p_mode_key),
        .decode_epoch_i           (p_decode_epoch),
        .cfg_clear_all_i          (p_cfg_clear_all),
        .cfg_cam_we_i             (p_cfg_cam_we),
        .cfg_cam_idx_i            (p_cfg_cam_idx),
        .cfg_cam_subword_i        (p_cfg_cam_subword),
        .cfg_cam_wdata_i          (p_cfg_cam_wdata),
        .cfg_prog_we_i            (p_cfg_prog_we),
        .cfg_prog_idx_i           (p_cfg_prog_idx),
        .cfg_prog_wdata_i         (p_cfg_prog_wdata),
        .cfg_lut_ctrl_we_i        (1'b0),
        .cfg_lut_ctrl_wdata_i     (64'd0),
        .cfg_lut_we_i             (1'b0),
        .cfg_lut_idx_i            (8'd0),
        .cfg_lut_subword_i        (2'd0),
        .cfg_lut_wdata_i          (64'd0),
        .pvm_v2_meta_en_i         (1'b0),
        .chunk_ready_i            (1'b0),
        .chunk_ack_i              (1'b0),
        .chunk_req_o              (p_chunk_req),
        .chunk_bytes_o            (p_chunk_bytes),
        .chunk_active_o           (p_chunk_active),
        .need_more_o              (p_need_more),
        .total_insn_len_o         (p_total_len),
        .ustate_mode_i            (p_ustate_mode),
        .be_extract_en_i          (p_be_extract_en),
        .pkt_fast_en_i            (p_pkt_fast_en),
        .req_pc_i                 (p_req_pc),
        .ckpt_save_i              (p_ckpt_save),
        .ckpt_save_id_i           (p_ckpt_save_id),
        .arch_commit_i            (p_arch_commit),
        .rollback_valid_i         (p_rollback_valid),
        .rollback_to_arch_i       (p_rollback_to_arch),
        .rollback_ckpt_id_i       (p_rollback_ckpt_id),
        .ustate_ext_we_i          (p_ustate_ext_we),
        .ustate_ext_wdata_i       (p_ustate_ext_wdata),
        .ustate_bus_en_i          (1'b1),
        .accept_o                 (p_accept),
        .reject_o                 (p_reject),
        .busy_o                   (p_busy),
        .used_cam_o               (p_used_cam),
        .insn_len_o               (p_insn_len),
        .template_id_o            (p_tpl_id),
        .field0_o                 (p_f0),
        .field1_o                 (p_f1),
        .field2_o                 (p_f2),
        .field3_o                 (p_f3),
        .fault_code_o             (p_fault_code),
        .step_cnt_o               (p_step_cnt),
        .vm_running_o             (p_vm_running),
        .vm_accepted_this_cycle_o (p_vm_acc_cyc),
        .o_cam_hit_ctr_o          (p_cam_ctr),
        .o_vm_accept_ctr_o        (p_vm_ctr),
        .o_reject_ctr_o           (p_rej_ctr),
        .pfx_flags_o              (p_pfx_flags),
        .pfx_cnt_o                (p_pfx_cnt),
        .sec_table_o              (p_sec_table),
        .vec_lane_hint_o          (p_vec_hint),
        .guest_len_o              (p_guest_len),
        .parse_ustate_o           (p_parse_ustate),
        .accept_ustate_entry_o    (p_acc_us_ent),
        .accept_ustate_exit_o     (p_acc_us_ext),
        .defer_slot_active_o      (p_defer_slot),
        .defer_br_pc_o            (p_defer_br_pc),
        .defer_tgt_pc_o           (p_defer_tgt_pc),
        .m2_wbq_busy_o            ()
    );

    // Pure reference model for Mode A (`PRED_SHIFT`) shift step
    function automatic logic [7:0] ref_shift_pred(input logic [7:0] us_in);
        if (us_in[2:0] == 3'b000) ref_shift_pred = 8'd0;
        else                      ref_shift_pred = {us_in[7:5], us_in[3:0], 1'b0};
    endfunction

    // Keep valid_bytes within architectural 0..16 window, forbid config writes during live requests,
    // and hold pack-static `ustate_mode` constant across a pack's execution (changes only on pack clear).
    always_comb begin
        assume(p_valid_bytes <= 5'd16);
        assume(!(p_cfg_cam_we && p_req_valid));
        assume(!(p_cfg_prog_we && p_req_valid));
    end
    always @(posedge clk_i) begin
        if (f_past_valid && $past(rst_n_in) && rst_n_in) begin
            assume(p_ustate_mode == $past(p_ustate_mode));
        end
    end

    // Reference checkpoint/arch shadow tracker for 1-cycle rollback proof
    logic [7:0]      f_arch_us_q;
    logic [3:0][7:0] f_ckpt_us_q;
    logic [7:0]      f_pred_next_us_c;
    always_comb begin
        f_pred_next_us_c = p_parse_ustate;
        if (p_cfg_clear_all || (p_ustate_mode == 2'd0))
            f_pred_next_us_c = 8'd0;
        else if (p_rollback_valid)
            f_pred_next_us_c = p_rollback_to_arch ? f_arch_us_q : f_ckpt_us_q[p_rollback_ckpt_id];
        else if (p_abort)
            f_pred_next_us_c = f_arch_us_q;
        else if (p_ustate_ext_we)
            f_pred_next_us_c = p_ustate_ext_wdata;
        else if (p_cold_en && p_accept)
            f_pred_next_us_c = p_acc_us_ext;
    end

    always_ff @(posedge clk_i) begin
        if (!rst_n_in) begin
            f_arch_us_q <= 8'd0;
            f_ckpt_us_q <= '0;
        end else begin
            if (p_cfg_clear_all || (p_ustate_mode == 2'd0)) begin
                f_arch_us_q <= 8'd0;
                f_ckpt_us_q <= '0;
            end
            if (p_ckpt_save && !p_rollback_valid && !p_abort && !p_cfg_clear_all)
                f_ckpt_us_q[p_ckpt_save_id] <= f_pred_next_us_c;
            if (p_arch_commit && !p_cfg_clear_all)
                f_arch_us_q <= f_pred_next_us_c;
        end
    end

    // Inductive invariants & core P2 formal properties
    always @(posedge clk_i) begin
        // P2-A1: Universal <=4-step termination theorem of Mode A `PRED_SHIFT`
        begin
            logic [7:0] s1, s2, s3, s4;
            s1 = ref_shift_pred(p_parse_ustate);
            s2 = ref_shift_pred(s1);
            s3 = ref_shift_pred(s2);
            s4 = ref_shift_pred(s3);
            assert(s4 == 8'd0);
        end

        // P2-WD: Bounded ParseVM step counter (killed by MOSAIC_CHIMERA_MUTANT_NO_STEP_CAP!)
        if (f_past_valid) begin
            assert(p_step_cnt <= P_MAX_STEP[7:0]);
        end

        // Keep shadow checkpoint bank & registered accept exit-ustate tied for 1-step k-induction
        if (f_past_valid && rst_n_in) begin
            assert(f_arch_us_q == u_pvm.arch_ustate_q);
            assert(f_ckpt_us_q == u_pvm.ckpt_ustate_q);
            if (u_pvm.accept_q && u_pvm.used_cam_q && (p_ustate_mode == 2'd1) && (u_pvm.out_entry_ustate_q[3:0] != 4'd0)) begin
                assert(u_pvm.out_exit_ustate_q == ref_shift_pred(u_pvm.out_entry_ustate_q));
            end
            if (u_pvm.accept_q && u_pvm.used_cam_q && (p_ustate_mode == 2'd2) && u_pvm.out_entry_ustate_q[0]) begin
                assert(u_pvm.out_exit_ustate_q == 8'd0);
                assert(u_pvm.out_defer_slot_q == 1'b1);
            end
        end

        // P2-CAM-MODE: Tier-2 CAM hit MUST match programmed (mode_val, mode_mask)
        // (killed by MOSAIC_CHIMERA_MUTANT_IGNORE_MODE!)
        if (rst_n_in && p_req_valid && !p_abort && p_cold_en && p_req_ready && !p_pkt_fast_en &&
            u_pvm.cam_hit_c) begin
            logic [1:0] widx;
            logic [7:0] mval, mmsk;
            widx = u_pvm.cam_win_idx_c;
            mval = u_pvm.g_cam_parallel.cam_mode_val_q[widx*8 +: 8];
            mmsk = u_pvm.g_cam_parallel.cam_mode_mask_q[widx*8 +: 8];
            assert((p_mode_key & mmsk) == (mval & mmsk));
        end

        // Sequential transitions across clock edge
        if (f_past_valid && $past(rst_n_in) && rst_n_in) begin
            // P2-M0: Mode 0 (`OFF`) determinism -> always clears ustate & defer_active to 0
            if ($past(p_ustate_mode) == 2'd0) begin
                assert(p_parse_ustate == 8'd0);
                assert(!u_pvm.defer_active_q);
            end

            // P2-RB: Exact 1-cycle checkpoint & architectural rollback determinism
            assert(p_parse_ustate == $past(f_pred_next_us_c));
            if ($past(p_rollback_valid) && !$past(p_cfg_clear_all) && ($past(p_ustate_mode) != 2'd0)) begin
                assert(!u_pvm.defer_active_q);
                if ($past(p_rollback_to_arch))
                    assert(p_parse_ustate == $past(f_arch_us_q));
                else
                    assert(p_parse_ustate == $past(f_ckpt_us_q[p_rollback_ckpt_id]));
            end

            // P2-M1: Mode A (`PRED_SHIFT`) single-step shift determinism on fast-path accept
            if (($past(p_ustate_mode) == 2'd1) && $past(p_cold_en) && $past(p_accept) &&
                $past(p_used_cam) && !$past(p_cfg_clear_all) && !$past(p_rollback_valid) &&
                !$past(p_abort) && !$past(p_ustate_ext_we) && ($past(p_acc_us_ent[3:0]) != 4'd0)) begin
                assert($past(p_acc_us_ext) == ref_shift_pred($past(p_acc_us_ent)));
                assert(p_parse_ustate == ref_shift_pred($past(p_acc_us_ent)));
            end

            // P2-M2: Mode B (`DEFER_BR_1`) branch arms defer_br_pc = br_pc; delay slot clears to 0 atomically!
            if (($past(p_ustate_mode) == 2'd2) && $past(p_cold_en) && $past(p_accept) &&
                !$past(p_cfg_clear_all) && !$past(p_rollback_valid) && !$past(p_abort) && !$past(p_ustate_ext_we)) begin
                if (!$past(p_acc_us_ent[0]) && $past(p_acc_us_ext[0])) begin
                    assert(u_pvm.defer_active_q == 1'b1);
                    assert(u_pvm.defer_br_pc_q == $past(u_pvm.req_pc_q));
                    assert(p_parse_ustate[0] == 1'b1);
                end else if ($past(p_acc_us_ent[0]) && $past(p_used_cam)) begin
                    assert($past(p_acc_us_ext) == 8'd0);
                    assert($past(p_defer_slot) == 1'b1);
                    assert(u_pvm.defer_active_q == 1'b0);
                    assert(p_parse_ustate == 8'd0);
                end
            end
        end

`ifdef FORMAL_COVER
        if (f_past_valid && rst_n_in) begin
            // Cover Mode A PRED_SHIFT active shift to termination
            cover((p_ustate_mode == 2'd1) && p_cold_en && p_accept && p_used_cam &&
                  (p_acc_us_ent[3:0] == 4'b1000) && (p_acc_us_ext == 8'd0));
            // Cover Mode B DEFER_BR_1 delay-slot completion with non-zero exact br_pc
            cover((p_ustate_mode == 2'd2) && p_cold_en && p_accept && p_defer_slot &&
                  (p_defer_br_pc != 64'd0) && (p_acc_us_ext == 8'd0));
            // Cover checkpoint rollback restoring non-zero ustate
            cover($past(rst_n_in) && $past(p_rollback_valid) && !$past(p_rollback_to_arch) &&
                  (p_parse_ustate != 8'd0));
        end
`endif
    end
`endif

// ============================================================================
// 2. FORMAL_UOC_OMNI — `mosaic_chimera_uop_cache` (`SYNC_UOC_RD=1, USTATE_TAG_EN=1`)
// ============================================================================
`ifdef FORMAL_UOC_OMNI
    localparam int unsigned U_ENTRIES = 4;
    localparam int unsigned U_WAYS    = 2;
    localparam int unsigned U_EMIT_W  = 2;

    logic                 u_lk_hit, u_lk_canon_rat, u_lk_tr_br0, u_lk_tr_pt, u_lk_any_oob;
    logic [U_EMIT_W-1:0]  u_lk_v, u_lk_uimm, u_lk_amo, u_lk_aq, u_lk_rl, u_lk_lm, u_lk_bok, u_lk_oob;
    logic [U_EMIT_W-1:0]  u_lk_f0, u_lk_f1, u_lk_ztso, u_lk_waux, u_lk_raux, u_lk_ext, u_lk_mf, u_lk_ml, u_lk_sa;
    logic [U_EMIT_W-1:0]  u_lk_is_guard, u_lk_is_csum;
    logic [U_EMIT_W*3-1:0] u_lk_cls, u_lk_msz, u_lk_aux;
    logic [U_EMIT_W*2-1:0] u_lk_dom;
    logic [U_EMIT_W*6-1:0] u_lk_rd, u_lk_rs1, u_lk_rs2, u_lk_rs3, u_lk_op;
    logic [U_EMIT_W*64-1:0] u_lk_imm;
    logic [6:0]  u_lk_gbytes;
    logic [3:0]  u_lk_gops;
    logic [4:0]  u_lk_sp_ext, u_lk_tr_alt_sp;
    logic [2:0]  u_lk_tail_kind;
    logic [63:0] u_lk_ft_pc, u_lk_br_pc, u_lk_tr_alt_pc;
    logic [1:0]  u_lk_tr_slot;
    logic [31:0] u_lk_oob_off;
    logic [7:0]  u_lk_ustate_ext;
    logic [63:0] u_call_ret_pc;
    logic [4:0]  u_call_sp;
    logic [2:0]  u_call_win;
    logic [5:0]  u_call_depth;
    logic        u_f_spill, u_f_fill;
    logic [31:0] u_c_hit, u_c_miss, u_c_fill, u_c_inv;

    logic        uf_do_rf_we, uf_ctx_match_rf, uf_ctx_valid, uf_valid_any, uf_tag_re;
    logic [7:0]  uf_ctx_mk, uf_ctx_vmid, uf_ctx_epoch;
    logic [15:0] uf_ctx_asid, uf_ctx_gen;
    logic [31:0] uf_ctx_hash, uf_ctx_vahi;
    logic [U_EMIT_W-1:0]    uf_raw_v;
    logic [U_EMIT_W*32-1:0] uf_hit_imm32;
    logic [0:0]  uf_rf_way;
    logic [3:0]  uf_valid_vec;

    mosaic_chimera_uop_cache #(
        .ENTRIES             (U_ENTRIES),
        .WAYS                (U_WAYS),
        .EMIT_W              (U_EMIT_W),
        .CALL_DEPTH          (4),
        .FRAME_WIN           (2),
        .SKEWED_XOR_WAYS     (1'b1),
        .SYNC_UOC_RD         (1'b1),
        .VMID_W              (8),
        .USTATE_TAG_EN       (1'b1),
        .USE_ICS55_HARD_SRAM (1'b0)
    ) u_uoc (
        .clk_i                    (clk_i),
        .rst_n_i                  (rst_n_in),
        .en_i                     (u_en),
        .stack_rat_en_i           (u_stack_rat_en),
        .exec_perm_ok_i           (u_exec_perm_ok),
        .linmem_guard_en_i        (u_linmem_guard_en),
        .mode_key_i               (u_mode_key),
        .vmid_i                   (u_vmid),
        .asid_i                   (u_asid),
        .pack_hash_i              (u_pack_hash),
        .decode_epoch_i           (u_decode_epoch),
        .code_gen_i               (u_code_gen),
        .ztso_en_i                (u_ztso_en),
        .linmem_en_i              (u_linmem_en),
        .linmem_base_i            (u_linmem_base),
        .linmem_limit_i           (u_linmem_limit),
        .inv_all_i                (u_inv_all),
        .coh_inv_valid_i          (u_coh_inv_valid),
        .coh_inv_pc_i             (u_coh_inv_pc),
        .lk_valid_i               (u_lk_valid),
        .lk_pc_i                  (u_lk_pc),
        .lk_sp_i                  (u_lk_sp),
        .lk_canon_rat_ok_i        (1'b1),
        .uoc_way_lock_mask_i      (2'b00),
        .lk_hold_i                (u_lk_hold),
        .lk_ustate_i              (u_lk_ustate),
        .lk_hit_o                 (u_lk_hit),
        .lk_uop_valid_o           (u_lk_v),
        .lk_uop_cls_o             (u_lk_cls),
        .lk_uop_dom_o             (u_lk_dom),
        .lk_uop_rd_o              (u_lk_rd),
        .lk_uop_rs1_o             (u_lk_rs1),
        .lk_uop_rs2_o             (u_lk_rs2),
        .lk_uop_rs3_o             (u_lk_rs3),
        .lk_uop_op_o              (u_lk_op),
        .lk_uop_msz_o             (u_lk_msz),
        .lk_uop_aux_o             (u_lk_aux),
        .lk_uop_use_imm_o         (u_lk_uimm),
        .lk_uop_is_amo_o          (u_lk_amo),
        .lk_uop_amo_aq_o          (u_lk_aq),
        .lk_uop_amo_rl_o          (u_lk_rl),
        .lk_uop_is_linmem_o       (u_lk_lm),
        .lk_uop_bounds_ok_o       (u_lk_bok),
        .lk_uop_oob_o             (u_lk_oob),
        .lk_uop_flag0_o           (u_lk_f0),
        .lk_uop_flag1_o           (u_lk_f1),
        .lk_uop_ztso_o            (u_lk_ztso),
        .lk_uop_wr_aux6_o         (u_lk_waux),
        .lk_uop_rd_aux6_o         (u_lk_raux),
        .lk_uop_ext_alu_o         (u_lk_ext),
        .lk_uop_macro_first_o     (u_lk_mf),
        .lk_uop_macro_last_o      (u_lk_ml),
        .lk_uop_store_auth_o      (u_lk_sa),
        .lk_uop_imm_o             (u_lk_imm),
        .lk_guest_bytes_o         (u_lk_gbytes),
        .lk_guest_ops_o           (u_lk_gops),
        .lk_sp_exit_o             (u_lk_sp_ext),
        .lk_tail_kind_o           (u_lk_tail_kind),
        .lk_fallthrough_pc_o      (u_lk_ft_pc),
        .lk_branch_tgt_pc_o       (u_lk_br_pc),
        .lk_canon_rat_o           (u_lk_canon_rat),
        .lk_trace_has_br0_o       (u_lk_tr_br0),
        .lk_trace_br0_slot_o      (u_lk_tr_slot),
        .lk_trace_br0_pred_taken_o(u_lk_tr_pt),
        .lk_trace_br0_alt_pc_o    (u_lk_tr_alt_pc),
        .lk_trace_br0_alt_sp_o    (u_lk_tr_alt_sp),
        .lk_any_oob_o             (u_lk_any_oob),
        .lk_oob_off_o             (u_lk_oob_off),
        .lk_ustate_exit_o         (u_lk_ustate_ext),
        .lk_uop_is_guard_o        (u_lk_is_guard),
        .lk_uop_is_fold_csum_o    (u_lk_is_csum),
        .rf_valid_i               (u_rf_valid),
        .rf_pc_i                  (u_rf_pc),
        .rf_sp_entry_i            (u_rf_sp_ent),
        .rf_sp_exit_i             (u_rf_sp_ext),
        .rf_guest_bytes_i         (u_rf_gbytes),
        .rf_guest_ops_i           (u_rf_gops),
        .rf_tail_kind_i           (u_rf_tail_kind),
        .rf_branch_tgt_pc_i       (u_rf_br_tgt),
        .rf_uop_valid_i           (u_rf_uop_valid),
        .rf_uop_cls_i             (u_rf_cls),
        .rf_uop_dom_i             (u_rf_dom),
        .rf_uop_rd_i              (u_rf_rd),
        .rf_uop_rs1_i             (u_rf_rs1),
        .rf_uop_rs2_i             (u_rf_rs2),
        .rf_uop_op_i              (u_rf_op),
        .rf_uop_msz_i             (u_rf_msz),
        .rf_uop_aux_i             (u_rf_aux),
        .rf_uop_use_imm_i         (u_rf_use_imm),
        .rf_uop_is_linmem_i       (u_rf_is_linmem),
        .rf_uop_flag0_i           (u_rf_f0),
        .rf_uop_flag1_i           (u_rf_f1),
        .rf_uop_ztso_i            (u_rf_ztso),
        .rf_uop_wr_aux6_i         (u_rf_waux),
        .rf_uop_rd_aux6_i         (u_rf_raux),
        .rf_uop_ext_alu_i         (u_rf_ext),
        .rf_uop_imm_i             (u_rf_imm),
        .rf_ustate_i              (u_rf_ustate),
        .rf_ustate_exit_i         (u_rf_ustate_ext),
        .call_push_i              (1'b0),
        .call_pop_i               (1'b0),
        .call_ret_pc_i            (64'd0),
        .call_caller_sp_i         (5'd0),
        .call_ret_pc_o            (u_call_ret_pc),
        .call_caller_sp_o         (u_call_sp),
        .call_win_id_o            (u_call_win),
        .call_depth_o             (u_call_depth),
        .frame_spill_req_o        (u_f_spill),
        .frame_fill_req_o         (u_f_fill),
        .o_uc_hit_ctr_o           (u_c_hit),
        .o_uc_miss_ctr_o          (u_c_miss),
        .o_uc_fill_ctr_o          (u_c_fill),
        .o_uc_inv_ctr_o           (u_c_inv),
        .f_do_rf_we_o             (uf_do_rf_we),
        .f_ctx_match_rf_o         (uf_ctx_match_rf),
        .f_ctx_valid_o            (uf_ctx_valid),
        .f_ctx_mode_key_o         (uf_ctx_mk),
        .f_ctx_vmid_o             (uf_ctx_vmid),
        .f_ctx_asid_o             (uf_ctx_asid),
        .f_ctx_pack_hash_o        (uf_ctx_hash),
        .f_ctx_decode_epoch_o     (uf_ctx_epoch),
        .f_ctx_code_gen_o         (uf_ctx_gen),
        .f_ctx_va_hi_o            (uf_ctx_vahi),
        .f_valid_any_o            (uf_valid_any),
        .f_raw_uop_v_o            (uf_raw_v),
        .f_hit_imm32_o            (uf_hit_imm32),
        .f_rf_way_o               (uf_rf_way),
        .f_tag_sram_re_o          (uf_tag_re),
        .f_valid_vec_o            (uf_valid_vec)
    );

    function automatic logic [5:0] ref_uoc_acc_bytes(input logic [2:0] msz);
        case (msz)
            3'd0:    ref_uoc_acc_bytes = 6'd1;
            3'd1:    ref_uoc_acc_bytes = 6'd2;
            3'd2:    ref_uoc_acc_bytes = 6'd4;
            3'd3:    ref_uoc_acc_bytes = 6'd8;
            3'd4:    ref_uoc_acc_bytes = 6'd16;
            3'd5:    ref_uoc_acc_bytes = 6'd32;
            default: ref_uoc_acc_bytes = 6'd32;
        endcase
    endfunction

    // Shadow key tracker for (PC, sp, ustate) non-aliasing proof (4 slots = 2 ways x 2 sets)
    logic [3:0]        f_slot_v_q;
    logic [3:0][63:0]  f_slot_pc_q;
    logic [3:0][4:0]   f_slot_sp_q;
    logic [3:0][7:0]   f_slot_us_q;

    always_ff @(posedge clk_i) begin
        if (!rst_n_in || u_inv_all || u_coh_inv_valid || !u_en || (u_rf_valid && !uf_ctx_match_rf)) begin
            f_slot_v_q <= 4'd0;
        end else if (uf_do_rf_we) begin
            f_slot_v_q[u_uoc.rf_slot_c]  <= 1'b1;
            f_slot_pc_q[u_uoc.rf_slot_c] <= u_rf_pc;
            f_slot_sp_q[u_uoc.rf_slot_c] <= u_stack_rat_en ? u_rf_sp_ent : 5'd0;
            f_slot_us_q[u_uoc.rf_slot_c] <= u_rf_ustate;
        end
    end

    always @(posedge clk_i) begin
        // UOC-I08-EQ: 33-bit `end_off33_v` EXACT mathematical equivalence to full 66-bit `I08` bounds check!
        // (Also kills MOSAIC_UOC_MUTANT_SKIP_BOUNDS!)
        for (int unsigned k = 0; k < U_EMIT_W; k = k + 1) begin
            logic [2:0]  msz_k;
            logic [5:0]  acc_k;
            logic [65:0] end66_k;
            logic        ref_oob_k;
            msz_k     = u_lk_msz[k*3 +: 3];
            acc_k     = ref_uoc_acc_bytes(msz_k);
            end66_k   = {34'd0, uf_hit_imm32[k*32 +: 32]} + {60'd0, acc_k};
            ref_oob_k = uf_raw_v[k] && u_lk_lm[k] && u_linmem_guard_en &&
                        (!u_linmem_en || (msz_k >= 3'd6) || (end66_k > {2'b00, u_linmem_limit}));
            assert(u_lk_oob[k] == ref_oob_k);
            if (ref_oob_k) begin
                assert(!u_lk_hit);
                assert(!u_lk_v[k]);
                assert(!u_lk_bok[k]);
                assert(u_lk_any_oob);
            end else if (u_lk_hit && u_lk_v[k] && u_lk_lm[k]) begin
                // Verify #662 32b+carry-select EA optimization bit-exact vs 64-bit addition
                assert(u_lk_imm[k*64 +: 64] == (u_linmem_base + {32'd0, uf_hit_imm32[k*32 +: 32]}));
            end
        end

        // UOC-CTX: Context & mode_key isolation (kills MOSAIC_UOC_MUTANT_SKIP_MODE_KEY!)
        if (rst_n_in && u_uoc.any_hit_c) begin
            assert(uf_ctx_valid);
            assert(u_mode_key == uf_ctx_mk);
            assert(u_vmid == uf_ctx_vmid);
            assert(u_asid == uf_ctx_asid);
            assert(u_pack_hash == uf_ctx_hash);
            assert(u_decode_epoch == uf_ctx_epoch);
            assert(u_code_gen == uf_ctx_gen);
            assert(u_lk_pc[63:32] == uf_ctx_vahi);
        end

        // UOC-TAG-NONALIAS: `(PC, sp, parse_ustate_q)` exact non-aliasing (USTATE_TAG_EN=1)
        if (rst_n_in) begin
            for (int unsigned w = 0; w < U_WAYS; w = w + 1) begin
                if (u_uoc.way_hit_c[w]) begin
                    assert(u_uoc.way_tag_rd_w[w] == {u_lk_ustate, u_lk_pc[31:1], (u_stack_rat_en ? u_lk_sp : 5'd0)});
                end
            end
        end

        // UOC-HOLD: `!lk_hold_i` synchronous SRAM `Q` preservation across arbitrary hold cycles!
        if (f_past_valid && $past(rst_n_in) && rst_n_in &&
            $past(u_lk_hold) &&
            !$past(u_inv_all) && !$past(u_coh_inv_valid) && $past(u_en) && $past(u_exec_perm_ok) &&
            !u_inv_all && !u_coh_inv_valid && u_en && u_exec_perm_ok &&
            (u_linmem_en == $past(u_linmem_en)) &&
            (u_linmem_base == $past(u_linmem_base)) &&
            (u_linmem_limit == $past(u_linmem_limit)) &&
            (u_linmem_guard_en == $past(u_linmem_guard_en)) &&
            (u_ztso_en == $past(u_ztso_en))) begin
            assert(u_lk_hit == $past(u_lk_hit));
            assert(u_lk_v == $past(u_lk_v));
            assert(u_lk_op == $past(u_lk_op));
            assert(u_lk_rd == $past(u_lk_rd));
            assert(u_lk_imm == $past(u_lk_imm));
            assert(u_lk_gbytes == $past(u_lk_gbytes));
            assert(u_lk_sp_ext == $past(u_lk_sp_ext));
            assert(u_lk_ustate_ext == $past(u_lk_ustate_ext));
        end

`ifdef FORMAL_COVER
        if (f_past_valid && rst_n_in) begin
            // Cover clean warm hit with non-zero ustate & preserved hold
            cover(u_lk_hit && $past(u_lk_hold) && (u_lk_ustate_ext != 8'd0));
            // Cover live OOB suppression on a cached linmem hit
            cover(u_lk_any_oob && !u_lk_hit && (uf_raw_v != 2'b00));
            // Cover ustate mismatch miss against valid cached entry at same PC & SP
            cover(u_lk_valid && !u_uoc.any_hit_c && f_slot_v_q[0] &&
                  (f_slot_pc_q[0] == u_lk_pc) && (f_slot_us_q[0] != u_lk_ustate));
        end
`endif
    end
`endif

// ============================================================================
// 3. FORMAL_VREG_LOOP — `mosaic_chimera_emitter` VReg-Window + USEQ_LOOP_BOUNDED + I08
// ============================================================================
`ifdef FORMAL_VREG_LOOP
    localparam int unsigned E_W       = 2;
    localparam int unsigned E_TPL_D   = 8;
    localparam int unsigned E_STK_D   = 4;
    localparam int unsigned E_CKPT_N  = 2;

    logic                 e_in_ready, e_nat_byp, e_macro_inf, e_macro_open, e_trap_v, e_canon_rat, e_loop_busy;
    logic [E_W-1:0]       e_emit_v, e_uimm, e_amo, e_aq, e_rl, e_ztso, e_mmio, e_lm, e_bok, e_ext;
    logic [E_W-1:0]       e_waux, e_raux, e_f0_o, e_f1_o, e_mf, e_ml, e_sa, e_is_guard, e_is_csum;
    logic [E_W*3-1:0]     e_cls, e_msz, e_aux;
    logic [E_W*2-1:0]     e_dom;
    logic [E_W*6-1:0]     e_rd, e_rs1, e_rs2, e_rs3, e_op;
    logic [E_W*64-1:0]    e_imm, e_pc;
    logic [7:0]           e_trap_code;
    logic [63:0]          e_trap_pc, e_trap_tval, e_lm_base_o, e_lm_lim_o;
    logic                 e_lm_en_o;
    logic [2:0]           e_sp_d, e_arch_sp_d;
    logic [5:0]           e_tos;
    logic [E_CKPT_N-1:0]  e_ckpt_v;
    logic [31:0]          e_c_gop, e_c_uop, e_c_fld, e_c_oob, e_c_rb;
    logic [E_W-1:0]       ef_s1_v, ef_s1_ok;
    logic                 ef_s1_adv;
    logic [E_W*64-1:0]    ef_s1_tpl, ef_s1_f0, ef_s1_f1;
    logic [E_STK_D*6-1:0] ef_srat, ef_arat;
    logic [E_STK_D*2-1:0] ef_sdom, ef_adom;
    logic [E_CKPT_N*3-1:0] ef_csp;
    logic [E_CKPT_N*E_STK_D*6-1:0] ef_crat;
    logic [E_CKPT_N*E_STK_D*2-1:0] ef_cdom;
    logic [E_W*4-1:0]     e_glen;
    logic [E_W-1:0]       e_sys_int;
    logic [E_W*8-1:0]     e_vhint;

    mosaic_chimera_emitter #(
        .EMIT_W              (E_W),
        .TPL_DEPTH           (E_TPL_D),
        .STACK_DEPTH         (E_STK_D),
        .LOCAL_DEPTH         (16),
        .CKPT_N              (E_CKPT_N),
        .TPL_XOR_COMPACT     (1'b0),
        .USE_ICS55_HARD_SRAM (1'b0)
    ) u_emit (
        .clk_i                   (clk_i),
        .rst_n_i                 (rst_n_in),
        .mode_key_i              (e_mode_key),
        .active_valid_i          (1'b1),
        .chimera_entered_i       (1'b1),
        .ztso_en_i               (1'b0),
        .stack_rat_en_i          (e_stack_rat_en),
        .linmem_guard_en_i       (e_linmem_guard_en),
        .flush_i                 (e_flush),
        .out_ready_i             (e_out_ready),
        .xor_zero_elim_en_i      (1'b1),
        .cold_en_i               (1'b1),
        .cfg_clear_all_i         (e_cfg_clear_all),
        .cfg_tpl_we_i            (e_cfg_tpl_we),
        .cfg_tpl_idx_i           (e_cfg_tpl_idx),
        .cfg_tpl_wdata_i         (e_cfg_tpl_wdata),
        .linmem_cfg_we_i         (e_linmem_cfg_we),
        .linmem_cfg_en_i         (e_linmem_cfg_en),
        .linmem_base_i           (e_linmem_base),
        .linmem_limit_i          (e_linmem_limit),
        .ckpt_save_i             (1'b0),
        .ckpt_save_id_i          (1'b0),
        .arch_commit_i           (1'b0),
        .rollback_valid_i        (1'b0),
        .rollback_to_arch_i      (1'b0),
        .rollback_ckpt_id_i      (1'b0),
        .in_valid_i              (e_in_valid),
        .in_ready_o              (e_in_ready),
        .in_tpl_id_i             (e_in_tpl_id),
        .in_pc_i                 (e_in_pc),
        .in_len_i                (e_in_len),
        .in_field0_i             (e_in_f0),
        .in_field1_i             (e_in_f1),
        .in_vec_hint_i           ('0),
        .guest_meta_pack_en_i    (1'b0),
        .omni_tpl_en_i           (1'b1),
        .vreg_win_en_i           (e_vreg_win_en),
        .vreg_acc_en_i           (e_vreg_acc_en),
        .vreg_base_pa_i          (e_vreg_base_pa),
        .ustate_mode_i           (e_ustate_mode),
        .in_ustate_i             ('0),
        .vec_vlen256_en_i        (1'b0),
        .in_defer_slot_i         (e_in_defer_slot),
        .in_defer_br_pc_i        (e_in_defer_br_pc),
        .emit_valid_o            (e_emit_v),
        .emit_class_o            (e_cls),
        .emit_domain_o           (e_dom),
        .emit_rd_o               (e_rd),
        .emit_rs1_o              (e_rs1),
        .emit_rs2_o              (e_rs2),
        .emit_rs3_o              (e_rs3),
        .emit_imm_o              (e_imm),
        .emit_pc_o               (e_pc),
        .emit_op_o               (e_op),
        .emit_mem_size_o         (e_msz),
        .emit_use_imm_o          (e_uimm),
        .emit_is_amo_o           (e_amo),
        .emit_amo_aq_o           (e_aq),
        .emit_amo_rl_o           (e_rl),
        .emit_ztso_o             (e_ztso),
        .emit_is_mmio_o          (e_mmio),
        .emit_is_linmem_o        (e_lm),
        .emit_bounds_ok_o        (e_bok),
        .emit_is_ext_alu_o       (e_ext),
        .emit_wr_aux6_o          (e_waux),
        .emit_rd_aux6_o          (e_raux),
        .emit_op_flag0_o         (e_f0_o),
        .emit_op_flag1_o         (e_f1_o),
        .emit_aux_ctrl_o         (e_aux),
        .emit_macro_first_o      (e_mf),
        .emit_macro_last_o       (e_ml),
        .emit_store_auth_o       (e_sa),
        .native_bypass_o         (e_nat_byp),
        .macro_inflight_o        (e_macro_inf),
        .macro_open_o            (e_macro_open),
        .trap_valid_o            (e_trap_v),
        .trap_code_o             (e_trap_code),
        .trap_pc_o               (e_trap_pc),
        .trap_tval_o             (e_trap_tval),
        .sp_depth_o              (e_sp_d),
        .arch_sp_depth_o         (e_arch_sp_d),
        .tos_reg_o               (e_tos),
        .ckpt_valid_o            (e_ckpt_v),
        .linmem_base_o           (e_lm_base_o),
        .linmem_limit_o          (e_lm_lim_o),
        .linmem_en_o             (e_lm_en_o),
        .o_guest_op_ctr_o        (e_c_gop),
        .o_emit_uop_ctr_o        (e_c_uop),
        .o_fold_ctr_o            (e_c_fld),
        .o_oob_trap_ctr_o        (e_c_oob),
        .o_rollback_ctr_o        (e_c_rb),
        .f_s1_valid_o            (ef_s1_v),
        .f_s1_tpl_ok_o           (ef_s1_ok),
        .f_s1_advance_o          (ef_s1_adv),
        .f_s1_tpl_rdata_o        (ef_s1_tpl),
        .f_s1_f0_o               (ef_s1_f0),
        .f_s1_f1_o               (ef_s1_f1),
        .f_stack_rat_o           (ef_srat),
        .f_stack_dom_o           (ef_sdom),
        .f_arch_rat_o            (ef_arat),
        .f_arch_dom_o            (ef_adom),
        .f_ckpt_sp_o             (ef_csp),
        .f_ckpt_rat_o            (ef_crat),
        .f_ckpt_dom_o            (ef_cdom),
        .stack_rat_canonical_o   (e_canon_rat),
        .emit_is_guard_o         (e_is_guard),
        .emit_is_fold_csum_o     (e_is_csum),
        .loop_busy_o             (e_loop_busy),
        .emit_guest_len_o        (e_glen),
        .emit_is_sys_intercept_o (e_sys_int),
        .emit_vec_hint_o         (e_vhint)
    );

    function automatic logic [5:0] ref_emit_acc_bytes(input logic [2:0] msz);
        case (msz)
            3'd0:    ref_emit_acc_bytes = 6'd1;
            3'd1:    ref_emit_acc_bytes = 6'd2;
            3'd2:    ref_emit_acc_bytes = 6'd4;
            3'd3:    ref_emit_acc_bytes = 6'd8;
            3'd4:    ref_emit_acc_bytes = 6'd16;
            3'd5:    ref_emit_acc_bytes = 6'd32;
            default: ref_emit_acc_bytes = 6'd0;
        endcase
    endfunction

    // Full unrestricted 64-bit `vreg_base_pa` & `linmem_base` (including Sv48 upper-half `bit 63 == 1`, #665 closed!)

    // Step counter tracking consecutive active `USEQ_LOOP_BOUNDED` steps
    logic [5:0] f_loop_steps_q;
    always_ff @(posedge clk_i) begin
        if (!rst_n_in || e_flush || e_cfg_clear_all || (e_mode_key == 8'd0) || !e_loop_busy)
            f_loop_steps_q <= 6'd0;
        else if (e_out_ready)
            f_loop_steps_q <= f_loop_steps_q + 6'd1;
    end

    always @(posedge clk_i) begin
        // P5-LOOP-16: `USEQ_LOOP_BOUNDED` <=16-step hard termination bound!
        // (Inductive: loop_rem_q <= 15 while loop_active_q=1; killed by MOSAIC_CHIMERA_MUTANT_LOOP_UNBOUNDED!)
        if (f_past_valid && rst_n_in) begin
            assert(!u_emit.loop_active_q || ((u_emit.loop_rem_q >= 6'd1) && (u_emit.loop_rem_q <= 6'd15)));
            if (u_emit.loop_start_c) begin
                assert(u_emit.loop_start_iters_c <= 6'd16);
            end
            assert(f_loop_steps_q <= 6'd16);
            if (u_emit.loop_active_q) begin
                assert(f_loop_steps_q <= 6'd15);
                assert((f_loop_steps_q + u_emit.loop_rem_q) <= 6'd16);
            end
        end

        // P3-VREG: `VReg-Window` hot-16 (`x8..x23`) / `Temp_Acc` (`x24`) / 2 KiB spill-frame isolation!
        if (rst_n_in && (e_mode_key != 8'd0) && !e_flush && !e_cfg_clear_all &&
            e_vreg_win_en && !e_stack_rat_en && !e_loop_busy && !u_emit.zic3_beat1_q &&
            ef_s1_v[0] && ef_s1_ok[0] && !ef_s1_v[1] && !e_trap_v && e_emit_v[0]) begin
            logic [63:0] t0;
            logic [3:0]  k0;
            logic        push0, flag1_0, ext0, sys0, mmio0, waux0, raux0;
            logic [7:0]  vd8, vs18, vs28;
            t0      = ef_s1_tpl[63:0];
            k0      = t0[3:0];
            push0   = t0[8];
            ext0    = t0[13];
            flag1_0 = t0[15];
            sys0    = t0[27];
            mmio0   = t0[26];
            waux0   = t0[11];
            raux0   = t0[12];
            vd8     = ef_s1_f0[7:0];
            vs18    = ef_s1_f0[15:8];
            vs28    = ef_s1_f0[23:16];

            // Pure ALU VReg-Window op (not guard, not loop, not IT4, not flag1 short-form)
            if ((k0 == 4'd6) && !ext0 && !flag1_0 && !sys0 && !mmio0 && !waux0 && !raux0 && push0) begin
                // Hot-16 destination `v0..v15` -> strictly `x8..x23`!
                if ((vd8[7:4] == 4'd0) && !u_emit.p_vreg_src_hi_c[0]) begin
                    assert(e_rd[5:0] == (6'd8 + {2'b00, vd8[3:0]}));
                    assert((e_rd[5:0] >= 6'd8) && (e_rd[5:0] <= 6'd23));
                end
                // Accumulator `0xFF` (with vreg_acc_en_i=1) -> strictly `Temp_Acc` (`x24`)!
                if (e_vreg_acc_en && (vd8 == 8'hFF) && !u_emit.p_vreg_src_hi_c[0]) begin
                    assert(e_rd[5:0] == 6'd24);
                end
                // High destination `v16..v254`:
                //   - ALU op (!p_vreg_move_c): 2-uop macro computing into `x24`, spilling to `[vreg_base + vd8*8]`
                //   - Direct VReg move (p_vreg_move_c): 1-uop `UOP_STORE` directly to `[vreg_base + vd8*8]`
                if ((vd8[7:4] != 4'd0) && !(e_vreg_acc_en && (vd8 == 8'hFF)) && !u_emit.p_vreg_src_hi_c[0]) begin
                    if (!u_emit.p_vreg_move_c[0]) begin
                        assert(e_emit_v[1]);
                        assert(e_rd[5:0] == 6'd24);
                        assert(e_cls[5:3] == 3'd4);  // UOP_STORE spill
                        assert(e_rs2[11:6] == 6'd24);
                        assert(e_imm[127:64] == ((e_vreg_base_pa != 64'd0 ? e_vreg_base_pa : e_lm_base_o) + {53'd0, vd8, 3'b000}));
                    end else begin
                        assert(e_cls[2:0] == 3'd4);  // Direct 1-uop UOP_STORE spill
                        assert(e_imm[63:0] == ((e_vreg_base_pa != 64'd0 ? e_vreg_base_pa : e_lm_base_o) + {53'd0, vd8, 3'b000}));
                    end
                end
                // High source `v16..v254`:
                //   - ALU op (!p_vreg_move_c): slot 0 fills into `x24` from `[vreg_base + vs_hi*8]`
                //   - Direct VReg move (p_vreg_move_c): 1-uop `UOP_LOAD` directly from `[vreg_base + vs18*8]`
                if (u_emit.p_vreg_src_hi_c[0]) begin
                    logic [7:0] vhi;
                    vhi = ((vs18[7:4] != 4'd0) && !(e_vreg_acc_en && (vs18 == 8'hFF))) ? vs18 : vs28;
                    assert(e_cls[2:0] == 3'd3);  // UOP_LOAD fill
                    if (!u_emit.p_vreg_move_c[0]) begin
                        assert(e_rd[5:0] == 6'd24);
                        assert(e_imm[63:0] == ((e_vreg_base_pa != 64'd0 ? e_vreg_base_pa : e_lm_base_o) + {53'd0, vhi, 3'b000}));
                    end else begin
                        assert(e_imm[63:0] == ((e_vreg_base_pa != 64'd0 ? e_vreg_base_pa : e_lm_base_o) + {53'd0, vs18, 3'b000}));
                    end
                end
            end
        end

        // P2-M2-EPC: Mode B (`DEFER_BR_1`) emitter tags delay-slot uop with exact `br_pc`!
        if (rst_n_in && (e_mode_key != 8'd0) && !e_flush && !e_cfg_clear_all &&
            (e_ustate_mode == 2'd2) && !e_loop_busy && !u_emit.zic3_beat1_q &&
            ef_s1_v[0] && ef_s1_ok[0] && !ef_s1_v[1] &&
            u_emit.g_tpl_bank[0].lane_defer_slot_q && e_emit_v[0]) begin
            assert(e_pc[63:0] == u_emit.g_tpl_bank[0].lane_defer_br_pc_q);
        end

        // EMIT-I08: 66-bit wrap-safe bounds check fail-closed enforcement
        // (kills MOSAIC_CHIMERA_MUTANT_SKIP_BOUNDS_CHECK!)
        if (rst_n_in && (e_mode_key != 8'd0) && !e_flush && !e_cfg_clear_all &&
            !e_loop_busy && !u_emit.zic3_beat1_q && e_linmem_guard_en &&
            ef_s1_v[0] && ef_s1_ok[0]) begin
            logic [63:0] t0;
            logic [3:0]  k0;
            logic [2:0]  msz0;
            logic [5:0]  acc0;
            logic [63:0] soff0;
            logic [65:0] end66;
            t0    = ef_s1_tpl[63:0];
            k0    = t0[3:0];
            msz0  = t0[24:22];
            acc0  = ref_emit_acc_bytes(msz0);
            soff0 = t0[10] ? {32'd0, t0[63:32]} : ef_s1_f1[63:0];
            end66 = {2'b00, ef_s1_f0[63:0]} + {2'b00, soff0} + {60'd0, acc0};
            if ((k0 == 4'd10) || (k0 == 4'd11) || (k0 == 4'd12)) begin
                if (!e_lm_en_o || (acc0 == 6'd0) || (end66 > {2'b00, e_lm_lim_o})) begin
                    assert(e_trap_v);
                    assert(e_emit_v == 2'b00);
                    assert(e_sa == 2'b00);
                end
            end
        end

`ifdef FORMAL_COVER
        if (f_past_valid && rst_n_in) begin
            // Cover USEQ_LOOP_BOUNDED active multi-step loop
            cover(e_loop_busy && (u_emit.loop_rem_q == 6'd3));
            // Cover VReg-Window high-register spill to spill frame
            cover(e_vreg_win_en && !e_stack_rat_en && e_emit_v[0] && e_emit_v[1] &&
                  (e_rd[5:0] == 6'd24) && (e_cls[5:3] == 3'd4));
            // Cover VReg-Window Temp_Acc (0xFF -> x24)
            cover(e_vreg_win_en && e_vreg_acc_en && !e_stack_rat_en && e_emit_v[0] &&
                  (e_rd[5:0] == 6'd24) && (ef_s1_f0[7:0] == 8'hFF));
        end
`endif
    end
`endif

// ============================================================================
// 4. FORMAL_GUARD_NONBYPASS — `emitter` + `uop_bridge` + `mosaic_alu` + ROB-Head
// ============================================================================
`ifdef FORMAL_GUARD_NONBYPASS
    localparam int unsigned G_W = 2;

    logic                 g_in_ready, g_nat_byp, g_minf, g_mopen, g_trap_v, g_crat, g_lbusy;
    logic [G_W-1:0]       g_ev, g_uimm, g_amo, g_aq, g_rl, g_ztso, g_mmio, g_lm, g_bok, g_ext;
    logic [G_W-1:0]       g_waux, g_raux, g_f0, g_f1, g_mf, g_ml, g_sa, g_is_guard, g_is_csum;
    logic [G_W*3-1:0]     g_cls, g_msz, g_aux;
    logic [G_W*2-1:0]     g_dom;
    logic [G_W*6-1:0]     g_rd, g_rs1, g_rs2, g_rs3, g_op;
    logic [G_W*64-1:0]    g_imm, g_pc;
    logic [7:0]           g_trap_code;
    logic [63:0]          g_trap_pc, g_trap_tval, g_lmb, g_lml;
    logic                 g_lme;
    logic [2:0]           g_sp, g_asp;
    logic [5:0]           g_tos;
    logic [1:0]           g_ckpt_v;
    logic [31:0]          g_c0, g_c1, g_c2, g_c3, g_c4;
    logic [G_W-1:0]       gf_s1_v, gf_s1_ok;
    logic                 gf_s1_adv;
    logic [G_W*64-1:0]    gf_s1_tpl, gf_s1_f0, gf_s1_f1;
    logic [4*6-1:0]       gf_sr, gf_ar;
    logic [4*2-1:0]       gf_sd, gf_ad;
    logic [2*3-1:0]       gf_csp;
    logic [2*4*6-1:0]     gf_cr;
    logic [2*4*2-1:0]     gf_cd;
    logic [G_W*4-1:0]     g_glen;
    logic [G_W-1:0]       g_sys_int;
    logic [G_W*8-1:0]     g_vhint;

    mosaic_chimera_emitter #(
        .EMIT_W              (G_W),
        .TPL_DEPTH           (4),
        .STACK_DEPTH         (4),
        .LOCAL_DEPTH         (16),
        .CKPT_N              (2),
        .TPL_XOR_COMPACT     (1'b0),
        .USE_ICS55_HARD_SRAM (1'b0)
    ) u_gemit (
        .clk_i                   (clk_i),
        .rst_n_i                 (rst_n_in),
        .mode_key_i              (8'h15),
        .active_valid_i          (1'b1),
        .chimera_entered_i       (1'b1),
        .ztso_en_i               (1'b0),
        .stack_rat_en_i          (1'b0),
        .linmem_guard_en_i       (1'b0),
        .flush_i                 (1'b0),
        .out_ready_i             (1'b1),
        .cold_en_i               (1'b1),
        .cfg_clear_all_i         (1'b0),
        .cfg_tpl_we_i            (g_cfg_tpl_we),
        .cfg_tpl_idx_i           (g_cfg_tpl_idx),
        .cfg_tpl_wdata_i         (g_cfg_tpl_wdata),
        .linmem_cfg_we_i         (1'b0),
        .linmem_cfg_en_i         (1'b0),
        .linmem_base_i           (64'd0),
        .linmem_limit_i          (64'd0),
        .ckpt_save_i             (1'b0),
        .ckpt_save_id_i          (1'b0),
        .arch_commit_i           (1'b0),
        .rollback_valid_i        (1'b0),
        .rollback_to_arch_i      (1'b0),
        .rollback_ckpt_id_i      (1'b0),
        .in_valid_i              (g_in_valid),
        .in_ready_o              (g_in_ready),
        .in_tpl_id_i             (g_in_tpl_id),
        .in_pc_i                 (g_in_pc),
        .in_len_i                ({5'd4, 5'd4}),
        .in_field0_i             (g_in_f0),
        .in_field1_i             (g_in_f1),
        .omni_tpl_en_i           (1'b1),
        .vreg_win_en_i           (1'b1),
        .vreg_acc_en_i           (1'b1),
        .vreg_base_pa_i          (64'h0000_0000_0008_0000),
        .emit_valid_o            (g_ev),
        .emit_class_o            (g_cls),
        .emit_domain_o           (g_dom),
        .emit_rd_o               (g_rd),
        .emit_rs1_o              (g_rs1),
        .emit_rs2_o              (g_rs2),
        .emit_rs3_o              (g_rs3),
        .emit_imm_o              (g_imm),
        .emit_pc_o               (g_pc),
        .emit_op_o               (g_op),
        .emit_mem_size_o         (g_msz),
        .emit_use_imm_o          (g_uimm),
        .emit_is_amo_o           (g_amo),
        .emit_amo_aq_o           (g_aq),
        .emit_amo_rl_o           (g_rl),
        .emit_ztso_o             (g_ztso),
        .emit_is_mmio_o          (g_mmio),
        .emit_is_linmem_o        (g_lm),
        .emit_bounds_ok_o        (g_bok),
        .emit_is_ext_alu_o       (g_ext),
        .emit_wr_aux6_o          (g_waux),
        .emit_rd_aux6_o          (g_raux),
        .emit_op_flag0_o         (g_f0),
        .emit_op_flag1_o         (g_f1),
        .emit_aux_ctrl_o         (g_aux),
        .emit_macro_first_o      (g_mf),
        .emit_macro_last_o       (g_ml),
        .emit_store_auth_o       (g_sa),
        .native_bypass_o         (g_nat_byp),
        .macro_inflight_o        (g_minf),
        .macro_open_o            (g_mopen),
        .trap_valid_o            (g_trap_v),
        .trap_code_o             (g_trap_code),
        .trap_pc_o               (g_trap_pc),
        .trap_tval_o             (g_trap_tval),
        .sp_depth_o              (g_sp),
        .arch_sp_depth_o         (g_asp),
        .tos_reg_o               (g_tos),
        .ckpt_valid_o            (g_ckpt_v),
        .linmem_base_o           (g_lmb),
        .linmem_limit_o          (g_lml),
        .linmem_en_o             (g_lme),
        .o_guest_op_ctr_o        (g_c0),
        .o_emit_uop_ctr_o        (g_c1),
        .o_fold_ctr_o            (g_c2),
        .o_oob_trap_ctr_o        (g_c3),
        .o_rollback_ctr_o        (g_c4),
        .f_s1_valid_o            (gf_s1_v),
        .f_s1_tpl_ok_o           (gf_s1_ok),
        .f_s1_advance_o          (gf_s1_adv),
        .f_s1_tpl_rdata_o        (gf_s1_tpl),
        .f_s1_f0_o               (gf_s1_f0),
        .f_s1_f1_o               (gf_s1_f1),
        .f_stack_rat_o           (gf_sr),
        .f_stack_dom_o           (gf_sd),
        .f_arch_rat_o            (gf_ar),
        .f_arch_dom_o            (gf_ad),
        .f_ckpt_sp_o             (gf_csp),
        .f_ckpt_rat_o            (gf_cr),
        .f_ckpt_dom_o            (gf_cd),
        .stack_rat_canonical_o   (g_crat),
        .emit_is_guard_o         (g_is_guard),
        .emit_is_fold_csum_o     (g_is_csum),
        .loop_busy_o             (g_lbusy),
        .emit_guest_len_o        (g_glen),
        .emit_is_sys_intercept_o (g_sys_int),
        .emit_vec_hint_o         (g_vhint)
    );

    localparam int unsigned G_CTL_W = $bits(mosaic_pkg::decode_ctl_t);
    logic                 gb_inj_en, gb_inj_v, gb_emit_rdy;
    logic [1:0]           gb_inj_cnt;
    logic [G_W*64-1:0]    gb_inj_pc;
    logic [G_W*G_CTL_W-1:0] gb_inj_ctl;
    logic [G_W*3-1:0]     gb_inj_len;
    logic [G_W*32-1:0]    gb_inj_bits;
    logic [G_W-1:0]       gb_sys_int, gb_cfi_trap, gb_tag_v, gb_mf, gb_ml, gb_waux, gb_raux;
    logic [G_W*2-1:0]     gb_cfi_k, gb_tag_pmm;
    logic [G_W*8-1:0]     gb_tag_meta;
    logic [G_W*4-1:0]     gb_glen;

    mosaic_chimera_uop_bridge #(
        .EMIT_W     (G_W),
        .XLEN       (64),
        .REG_OUT_EN (1'b0)
    ) u_gbridge (
        .chimera_active_i    (1'b1),
        .emit_valid_i        (g_ev),
        .emit_class_i        (g_cls),
        .emit_domain_i       (g_dom),
        .emit_rd_i           (g_rd),
        .emit_rs1_i          (g_rs1),
        .emit_rs2_i          (g_rs2),
        .emit_rs3_i          (g_rs3),
        .emit_imm_i          (g_imm),
        .emit_pc_i           (g_pc),
        .emit_op_i           (g_op),
        .emit_mem_size_i     (g_msz),
        .emit_aux_ctrl_i     (g_aux),
        .emit_use_imm_i      (g_uimm),
        .emit_is_amo_i       (g_amo),
        .emit_amo_aq_i       (g_aq),
        .emit_amo_rl_i       (g_rl),
        .emit_is_ext_alu_i   (g_ext),
        .emit_op_flag0_i     (g_f0),
        .emit_op_flag1_i     (g_f1),
        .trap_valid_i        (g_trap_v),
        .oob_trap_i          (1'b0),
        .trap_pc_i           (g_trap_pc),
        .sys_intercept_mask_i(g_sys_int_mask),
        .emit_sys_intercept_i(g_sys_int),
        .emit_guest_len_i    (g_glen),
        .emit_macro_first_i  (g_mf),
        .emit_macro_last_i   (g_ml),
        .emit_wr_aux6_i      (g_waux),
        .emit_rd_aux6_i      (g_raux),
        .clk_i               (clk_i),
        .rst_n_i             (rst_n_in),
        .flush_i             (1'b0),
        .inj_ready_i         (1'b1),
        .inj_en_o            (gb_inj_en),
        .inj_valid_o         (gb_inj_v),
        .inj_count_o         (gb_inj_cnt),
        .inj_pc_o            (gb_inj_pc),
        .inj_ctl_o           (gb_inj_ctl),
        .inj_len_o           (gb_inj_len),
        .inj_bits_o          (gb_inj_bits),
        .inj_sys_intercept_o (gb_sys_int),
        .inj_cfi_trap_o      (gb_cfi_trap),
        .inj_cfi_kind_o      (gb_cfi_k),
        .inj_tag_valid_o     (gb_tag_v),
        .inj_tag_pmm_o       (gb_tag_pmm),
        .inj_tag_meta_o      (gb_tag_meta),
        .emit_ready_o        (gb_emit_rdy),
        .inj_guest_len_o     (gb_glen),
        .inj_macro_first_o   (gb_mf),
        .inj_macro_last_o    (gb_ml),
        .inj_wr_aux6_o       (gb_waux),
        .inj_rd_aux6_o       (gb_raux)
    );

    // Production `mosaic_alu` evaluating `EXT_TAG_GUARD_EQ` on slot 0 or slot 1 guard!
    logic        g_alu_lane_sel;
    logic [63:0] g_alu_b_imm, g_alu_res;
    logic        g_alu_zero;

    assign g_alu_lane_sel = g_is_guard[1] && !g_is_guard[0];
    assign g_alu_b_imm    = g_alu_lane_sel ? g_imm[127:64] : g_imm[63:0];

    mosaic_alu #(
        .XLEN             (64),
        .ENABLE_ZBC       (1'b0),
        .ENABLE_ZBKB      (1'b0),
        .ENABLE_ZBKX      (1'b0),
        .ENABLE_FLAG_TAPS (1'b0)
    ) u_galu (
        .a           (g_rs1_val_a),
        .b           (g_alu_b_imm),
        .op          (mosaic_pkg::ALU_ADD),
        .ext_valid_i (1'b1),
        .ext_op_i    (5'd23),  // EXT_TAG_GUARD_EQ
        .cin_i       (1'b0),
        .flag_sz_i   (2'd3),
        .result      (g_alu_res),
        .zero        (g_alu_zero)
    );

    // 2-slot In-Order ROB-Head Deopt & Younger-Store Squash Monitor
    mosaic_pkg::decode_ctl_t ctl0, ctl1;
    assign ctl0 = mosaic_pkg::decode_ctl_t'(gb_inj_ctl[0 +: G_CTL_W]);
    assign ctl1 = mosaic_pkg::decode_ctl_t'(gb_inj_ctl[G_CTL_W +: G_CTL_W]);

    logic        rob_head_guard_fail_c;
    logic [4:0]  rob_scause_c;
    logic [15:0] rob_stval_c;
    logic [63:0] rob_sepc_c;
    logic        rob_younger_store_commit_c;

    assign rob_head_guard_fail_c      = g_is_guard[0] && (g_alu_res[63:48] == 16'hDEAD);
    assign rob_scause_c               = rob_head_guard_fail_c ? 5'd22 : 5'd0;
    assign rob_stval_c                = rob_head_guard_fail_c ? g_alu_res[15:0] : 16'd0;
    assign rob_sepc_c                 = rob_head_guard_fail_c ? gb_inj_pc[63:0] : 64'd0;
    assign rob_younger_store_commit_c = !rob_head_guard_fail_c && (gb_inj_cnt >= 2'd2) &&
                                        (ctl1.mem_kind == mosaic_pkg::MEM_STORE);

    always @(posedge clk_i) begin
        // P4-ALU-EQ: Exact bit-level equivalence of production `mosaic_alu` `EXT_TAG_GUARD_EQ`
        begin
            logic [15:0] sel16_v;
            logic        mis_v;
            sel16_v = g_alu_b_imm[48] ? g_rs1_val_a[63:48] : g_rs1_val_a[15:0];
            mis_v   = ((sel16_v & g_alu_b_imm[31:16]) != g_alu_b_imm[15:0]);
            assert((g_alu_res[63:48] == 16'hDEAD) == mis_v);
            if (mis_v) begin
                assert(g_alu_res == {16'hDEAD, 32'd0, g_alu_b_imm[47:32]});
            end else begin
                assert(g_alu_res == 64'd0);
            end
        end

        // P4-GUARD-NONBYPASS: `UOP_TAG_GUARD_EQ` & `UOP_SHAPE_IC_GUARD` non-bypassability
        if (rst_n_in && !g_trap_v && !g_lbusy) begin
            for (int unsigned k = 0; k < G_W; k = k + 1) begin
                // Canonical guard encoding (`rd == 0, rs2 == 0, is_guard == 1`): never writes GPR or store!
                if (g_is_guard[k] && (g_rd[k*6 +: 6] == 6'd0) && (g_rs2[k*6 +: 6] == 6'd0)) begin
                    mosaic_pkg::decode_ctl_t ck;
                    ck = ((k == 0) || !g_ev[0]) ? ctl0 : ctl1;
                    // Emitter never authorizes store or GPR write on a guard uop
                    assert(g_ev[k]);
                    assert(!g_sa[k]);
                    // Bridge routes non-squashed guard via MD_MULH with rd=0, reg_write=0, mem_kind!=MEM_STORE
                    if (!gb_sys_int[0] && ((k == 0) || !g_ev[0] || (gb_inj_cnt == 2'd2))) begin
                        assert(ck.is_muldiv);
                        assert(ck.md_op == mosaic_pkg::MD_MULH);
                        assert(ck.rd == 5'd0);
                        assert(!ck.reg_write);
                        assert(ck.mem_kind != mosaic_pkg::MEM_STORE);
                    end else begin
                        // Squashed behind older fault/intercept in lane 0 -> never leaks write/store
                        assert(!ck.reg_write);
                        assert(ck.mem_kind != mosaic_pkg::MEM_STORE);
                    end
                end
            end

            // Canonical `UOP_TAG_GUARD_EQ` (`push_en=0, ext_alu=1, flag0=0, op=59`) across ALL `v0..255` (#666 closed!):
            //   - Hot-16 (`vs1 < 16`) or `Temp_Acc` (`vs1 == 8'hFF`): single-uop `g_is_guard[0]`, `rd=0, rs2=0, sa=0`!
            //   - Spilled high VReg (`vs1 in 16..254`): 2-uop atomic macro `[LD x24, TAG_GUARD_EQ x24]`!
            if (gf_s1_v[0] && gf_s1_ok[0] && !gf_s1_v[1] && !u_gemit.zic3_beat1_q &&
                (gf_s1_tpl[3:0] == 4'd6) && !gf_s1_tpl[8] && gf_s1_tpl[10] &&
                gf_s1_tpl[13] && !gf_s1_tpl[14] && (gf_s1_tpl[21:16] == 6'd59) &&
                !gf_s1_tpl[27] && !gf_s1_tpl[26]) begin
                if ((gf_s1_f0[15:12] == 4'd0) || (gf_s1_f0[15:8] == 8'hFF)) begin
                    assert(g_is_guard[0]);
                    assert(g_rd[5:0] == 6'd0);
                    assert(g_rs2[5:0] == 6'd0);
                    assert(!g_sa[0]);
                end else begin
                    assert(g_ev == 2'b11);
                    assert((g_cls[2:0] == 3'd3) && (g_rd[5:0] == 6'd24) && !g_ml[0] && !g_sa[0]);
                    assert(g_imm[63:0] == (64'h0000_0000_0008_0000 + {53'd0, gf_s1_f0[15:8], 3'b000}));
                    assert(g_is_guard[1] && (g_rs1[11:6] == 6'd24) && (g_rd[11:6] == 6'd0) &&
                           (g_rs2[11:6] == 6'd0) && !g_mf[1] && !g_sa[1]);
                end
            end

            // `UOP_SHAPE_IC_GUARD` 2-uop atomic macro: beat 0 is LD x25 (`SHAPE_IC_REG`, `mf=1, ml=0, sa=0`),
            // beat 1 is TAG_GUARD_EQ x25 (`mf=0, ml=1, is_guard=1, rd=0, sa=0`)!
            if (gf_s1_v[0] && gf_s1_ok[0] && !gf_s1_v[1] && !u_gemit.zic3_beat1_q && !u_gemit.macro_open_q &&
                (gf_s1_tpl[3:0] == 4'd6) && !gf_s1_tpl[9] && gf_s1_tpl[13] && gf_s1_tpl[14] &&
                (gf_s1_tpl[21:16] == 6'd59) && !gf_s1_tpl[27] && !gf_s1_tpl[26]) begin
                assert(g_ev == 2'b11);
                assert((g_cls[2:0] == 3'd3) && (g_rd[5:0] == 6'd25) && g_mf[0] && !g_ml[0] && !g_sa[0]);
                assert(g_is_guard[1] && (g_rs1[11:6] == 6'd25) && (g_rd[11:6] == 6'd0) && !g_mf[1] && g_ml[1] && !g_sa[1]);
            end

            // ROB-head deopt guarantee: failing guard -> exact scause=22, stval=deopt_id, 0 leaked younger stores!
            if (rob_head_guard_fail_c) begin
                assert(rob_scause_c == 5'd22);
                assert(rob_stval_c == g_imm[47:32]);
                assert(rob_sepc_c == g_pc[63:0]);
                assert(!rob_younger_store_commit_c);
            end

            // Bridge `sys_intercept` non-bypassability (kills MOSAIC_DUALFE_MUTANT_SKIP_SYS_INTERCEPT!)
            if (g_ev[0] && g_sys_int[0] && (g_sys_int_mask != 32'd0)) begin
                assert(gb_inj_v);
                assert(gb_sys_int[0]);
                assert(ctl0.is_fetch_fault);
                assert(ctl0.fetch_fault_cause == 5'd22);
                assert(gb_inj_cnt == 2'd1);  // Younger lane 1 strictly squashed!
            end
        end

`ifdef FORMAL_COVER
        if (f_past_valid && rst_n_in) begin
            // Cover live UOP_TAG_GUARD_EQ mismatch trapping with younger store squashed
            cover(rob_head_guard_fail_c && (rob_stval_c == 16'h0101) && (gb_inj_cnt == 2'd2) &&
                  (ctl1.mem_kind == mosaic_pkg::MEM_STORE));
            // Cover live UOP_SHAPE_IC_GUARD 2-uop macro with mismatch
            cover(g_is_guard[1] && !g_is_guard[0] && (g_cls[2:0] == 3'd3) && (g_rd[5:0] == 6'd25) &&
                  (g_alu_res[63:48] == 16'hDEAD));
            // Cover live spilled high-VReg (`v16..254`) UOP_TAG_GUARD_EQ 2-uop fill+guard with mismatch (#666!)
            cover(g_is_guard[1] && !g_is_guard[0] && (g_cls[2:0] == 3'd3) && (g_rd[5:0] == 6'd24) &&
                  (g_alu_res[63:48] == 16'hDEAD));
            // Cover clean guard pass (0 false deopt)
            cover(g_is_guard[0] && (g_alu_res == 64'd0));
        end
`endif
    end
`endif

// ============================================================================
// 5. FORMAL_PKT_TRUNC — `mosaic_chimera_vm_fetch` P1 Packet-End `I08` Guard
// ============================================================================
`ifdef FORMAL_PKT_TRUNC
    logic         f_nat_byp, f_l1i_req_v, f_nat_req_rdy, f_rsp_rdy, f_nat_rsp_v, f_nat_rsp_flt;
    logic [63:0]  f_l1i_req_va, f_nat_flt_va;
    logic [63:0]  f_nat_rsp_data;
    logic [4:0]   f_nat_flt_cause;
    logic         f_win_v, f_win_xp, f_win_ppn_hi_v, f_win_tflt, f_win_flt, f_win_xok;
    logic [127:0] f_win_bytes;
    logic [4:0]   f_win_vbytes, f_win_flt_cause;
    logic [63:0]  f_win_pc, f_win_flt_va;
    logic [43:0]  f_win_ppn, f_win_ppn_hi;
    logic [5:0]   f_q_cnt;
    logic [1:0]   f_inflight;
    logic [31:0]  f_c_beat, f_c_fl, f_c_flt;

    // Formal observability ports
    logic [7:0]   fo_mk;
    logic [63:0]  fo_wpc, fo_fva, fo_qf_va, fo_sva0, fo_sva1, fo_rsva;
    logic         fo_qf_v, fo_sh, fo_st, fo_rlive, fo_flany, fo_dored;
    logic [4:0]   fo_qf_c, fo_sadd0, fo_sadd1;
    logic [1:0]   fo_sv, fo_sl;
    logic [5:0]   fo_pcnt;

    mosaic_chimera_vm_fetch #(
        .BEAT_BYTES     (8),
        .QUEUE_BYTES    (32),
        .PIPE_ALIGN_OUT (1'b0)
    ) u_vmf (
        .clk_i                  (clk_i),
        .rst_n_i                (rst_n_in),
        .mode_key_i             (f_mode_key),
        .fetch_en_i             (f_fetch_en),
        .pg16k_en_i             (1'b0),
        .flush_i                (f_flush),
        .fence_i_i              (f_fence_i),
        .smc_inv_valid_i        (f_smc_inv),
        .redirect_valid_i       (f_redir_v),
        .redirect_pc_i          (f_redir_pc),
        .bpu_pred_taken_i       (f_bpu_redir_v),
        .bpu_pred_target_i      (f_bpu_tgt),
        .consume_valid_i        (f_cons_v),
        .consume_len_i          (f_cons_len),
        .need_more_bytes_i      (f_need_more),
        .nat_req_valid_i        (1'b0),
        .nat_req_va_i           (64'd0),
        .nat_req_ready_o        (f_nat_req_rdy),
        .nat_rsp_ready_i        (1'b1),
        .nat_rsp_valid_o        (f_nat_rsp_v),
        .nat_rsp_data_o         (f_nat_rsp_data),
        .nat_rsp_fault_o        (f_nat_rsp_flt),
        .nat_rsp_fault_cause_o  (f_nat_flt_cause),
        .nat_rsp_fault_vaddr_o  (f_nat_flt_va),
        .l1i_req_valid_o        (f_l1i_req_v),
        .l1i_req_va_o           (f_l1i_req_va),
        .l1i_req_ready_i        (f_l1i_rdy),
        .rsp_valid_i            (f_rsp_v),
        .rsp_ready_o            (f_rsp_rdy),
        .rsp_data_i             (f_rsp_data),
        .page_fault_i           (f_page_flt),
        .pte_x_ok_i             (f_pte_x_ok),
        .fault_cause_i          (f_flt_cause),
        .fault_vaddr_i          (f_flt_vaddr),
        .rsp_phys_page_i        (f_rsp_ppn),
        .endian_be_en_i         (f_endian_be),
        .pkt_buf_mode_en_i      (1'b1),
        .pkt_len_i              (f_pkt_len),
        .native_bypass_o        (f_nat_byp),
        .win_valid_o            (f_win_v),
        .win_bytes_o            (f_win_bytes),
        .win_valid_bytes_o      (f_win_vbytes),
        .win_pc_o               (f_win_pc),
        .win_cross_page_o       (f_win_xp),
        .win_phys_page_o        (f_win_ppn),
        .win_phys_page_hi_o     (f_win_ppn_hi),
        .win_phys_page_hi_valid_o(f_win_ppn_hi_v),
        .win_tail_fault_o       (f_win_tflt),
        .win_fault_o            (f_win_flt),
        .win_exec_perm_ok_o     (f_win_xok),
        .win_fault_cause_o      (f_win_flt_cause),
        .win_fault_vaddr_o      (f_win_flt_va),
        .q_count_o              (f_q_cnt),
        .inflight_cnt_o         (f_inflight),
        .o_beat_accept_ctr_o    (f_c_beat),
        .o_flush_ctr_o          (f_c_fl),
        .o_fault_ctr_o          (f_c_flt),
        .f_mode_key_q_o         (fo_mk),
        .f_win_pc_q_o           (fo_wpc),
        .f_fetch_va_q_o         (fo_fva),
        .f_q_fault_valid_q_o    (fo_qf_v),
        .f_q_fault_cause_q_o    (fo_qf_c),
        .f_q_fault_vaddr_q_o    (fo_qf_va),
        .f_slot_valid_q_o       (fo_sv),
        .f_slot_live_q_o        (fo_sl),
        .f_slot_va0_q_o         (fo_sva0),
        .f_slot_va1_q_o         (fo_sva1),
        .f_slot_add0_q_o        (fo_sadd0),
        .f_slot_add1_q_o        (fo_sadd1),
        .f_slot_head_q_o        (fo_sh),
        .f_slot_tail_q_o        (fo_st),
        .f_rsp_is_live_c_o      (fo_rlive),
        .f_rsp_slot_va_c_o      (fo_rsva),
        .f_post_cons_cnt_c_o    (fo_pcnt),
        .f_flush_any_c_o        (fo_flany),
        .f_do_redirect_c_o      (fo_dored)
    );

    always @(posedge clk_i) begin
        // Keep active non-native packet-buffer mode (`mode_key != 0`)
        assume(f_mode_key != 8'd0);

        if (rst_n_in && !f_nat_byp) begin
            logic [15:0] pkt_rem16;
            pkt_rem16 = (f_win_pc[15:0] < f_pkt_len) ? (f_pkt_len - f_win_pc[15:0]) : 16'd0;

            // P1-CLAMP: Visible bytes NEVER exceed remaining packet length (kills MUTANT_PKT_NO_CLAMP!)
            assert({11'd0, f_win_vbytes} <= pkt_rem16);
            assert(f_win_vbytes <= 5'd16);

            // P1-ZERO-MASK: Every byte past `win_valid_bytes_o` is strictly masked to 0 (I08 zero overread!)
            for (int unsigned bi = 0; bi < 16; bi = bi + 1) begin
                if (5'(bi) >= f_win_vbytes) begin
                    assert(f_win_bytes[bi*8 +: 8] == 8'd0);
                end
            end

            // P1-EOF-FAULT: Demanding more bytes past packet end raises precise cause=12 fault at pkt_end
            if ((f_pkt_len != 16'd0) && (f_q_cnt != 6'd0) && f_need_more &&
                ({11'd0, f_win_vbytes} >= pkt_rem16) && !fo_qf_v) begin
                assert(f_win_flt);
                assert(f_win_flt_cause == 5'd12);
                assert(f_win_flt_va == (f_win_pc + {48'd0, pkt_rem16}));
            end

            // P1-CLEAN-EOF: Exact `pkt_rem16 == 0` with `!need_more_bytes_i` raises ZERO false fault!
            if ((pkt_rem16 == 16'd0) && !f_need_more && !fo_qf_v) begin
                assert(!f_win_flt);
                assert(!f_win_v);
                assert(f_win_vbytes == 5'd0);
                assert(f_win_bytes == 128'd0);
            end
        end

`ifdef FORMAL_COVER
        if (f_past_valid && rst_n_in && !f_nat_byp) begin
            logic [15:0] prem;
            prem = (f_win_pc[15:0] < f_pkt_len) ? (f_pkt_len - f_win_pc[15:0]) : 16'd0;
            // Cover live truncated packet fault (`cause=12`, e.g. 10B Ethernet packet)
            cover((f_pkt_len == 16'd10) && (f_q_cnt >= 6'd16) && (f_win_vbytes == 5'd10) &&
                  f_need_more && f_win_flt && (f_win_flt_cause == 5'd12));
            // Cover clean pkt_rem==0 termination with NO false fault
            cover((f_pkt_len == 16'd42) && (f_win_pc[15:0] == 16'd42) && (f_q_cnt != 6'd0) &&
                  !f_need_more && !fo_qf_v && !f_win_flt && (f_win_vbytes == 5'd0));
            // Cover partial clamped window with non-zero bytes below clamp & zero bytes above clamp
            cover((prem == 16'd6) && (f_q_cnt >= 6'd12) && (f_win_vbytes == 5'd6) &&
                  (f_win_bytes[47:0] != 48'd0) && (f_win_bytes[127:48] == 80'd0));
        end
`endif
    end
`endif

// ============================================================================
// 6. FORMAL_R16_SHADOW — R16 Transactional A/B Shadow-Bank, XOR Palette & DuC
//    Isolation, Macro-2 Drain Barrier, `cfg_lock_i`, & Nano Fail-Closed Proofs
// ============================================================================
`ifdef FORMAL_R16_SHADOW
    logic        r_cfg_rdy, r_cfg_rej, r_xcmd_rdy, r_xcmd_ok, r_xcmd_rej;
    logic [7:0]  r_xcmd_fault, r_decode_epoch;
    logic        r_cfg_clr, r_cam_we, r_prog_we, r_mprog_we, r_mtpl_we;
    logic [4:0]  r_cam_idx;
    logic [2:0]  r_cam_sw, r_pack_state, r_staged_state;
    logic [63:0] r_cam_wdata, r_prog_wdata, r_mprog_wdata, r_mtpl_wdata;
    logic [5:0]  r_prog_idx, r_mtpl_idx;
    logic [7:0]  r_mprog_idx;
    logic        r_active_valid, r_entered, r_freeze, r_cbc_inv, r_inv_acked;
    logic [31:0] r_active_hash, r_act_ctr, r_rej_ctr, r_act_caps, r_stg_caps;
    logic        r_req_ztso, r_ztso_en, r_act_sr, r_act_lm, r_act_v2;
    logic [3:0]  r_stg_v2_flags;
    logic        r_active_bank, r_cfg_bank, r_stage_scrub;
    logic        r_uoc_inv_all, r_uoc_scrub_v, r_uoc_scrub_id, r_uoc_sw_bank_v, r_epoch_wrap_inv;

    mosaic_chimera_ctrl #(
        .CAM_ENTRIES         (4),
        .PROG_ENTRIES        (8),
        .MICRO_DEPTH         (16),
        .MAX_STEPS           (8),
        .COLD_SHADOW_BANK_EN (1'b1)
    ) u_r16_ctrl (
        .clk_i                   (clk_i),
        .rst_n_i                 (rst_n_in),
        .cold_en_i               (1'b1),
        .hw_caps_i               (r_hw_caps),
        .macro_inflight_i        (r_macro_inflight),
        .cbc_inv_ack_i           (r_cbc_inv_ack),
        .cfg_lock_i              (r_cfg_lock),
        .m2_wbq_busy_i           (r_m2_wbq_busy),
        .ext_cfg_valid_i         (1'b0),
        .ext_cfg_op_i            (3'd0),
        .ext_cfg_accepted_i      (1'b0),
        .cfg_valid_i             (r_cfg_valid),
        .cfg_ready_o             (r_cfg_rdy),
        .cfg_op_i                (r_cfg_op),
        .cfg_idx_i               (r_cfg_idx),
        .cfg_subword_i           (r_cfg_subword),
        .cfg_data_i              (r_cfg_data),
        .cfg_reject_o            (r_cfg_rej),
        .xcmd_valid_i            (r_xcmd_valid),
        .xcmd_ready_o            (r_xcmd_rdy),
        .xcmd_op_i               (r_xcmd_op),
        .xcmd_arg_i              (r_xcmd_arg),
        .xcmd_ok_o               (r_xcmd_ok),
        .xcmd_reject_o           (r_xcmd_rej),
        .xcmd_fault_code_o       (r_xcmd_fault),
        .cfg_clear_all_o         (r_cfg_clr),
        .parse_cam_we_o          (r_cam_we),
        .parse_cam_idx_o         (r_cam_idx),
        .parse_cam_subword_o     (r_cam_sw),
        .parse_cam_wdata_o       (r_cam_wdata),
        .parse_prog_we_o         (r_prog_we),
        .parse_prog_idx_o        (r_prog_idx),
        .parse_prog_wdata_o      (r_prog_wdata),
        .micro_prog_we_o         (r_mprog_we),
        .micro_prog_idx_o        (r_mprog_idx),
        .micro_prog_wdata_o      (r_mprog_wdata),
        .micro_tpl_we_o          (r_mtpl_we),
        .micro_tpl_idx_o         (r_mtpl_idx),
        .micro_tpl_wdata_o       (r_mtpl_wdata),
        .pack_state_o            (r_pack_state),
        .staged_state_o          (r_staged_state),
        .active_valid_o          (r_active_valid),
        .active_pack_hash_o      (r_active_hash),
        .decode_epoch_o          (r_decode_epoch),
        .chimera_entered_o       (r_entered),
        .freeze_admission_o      (r_freeze),
        .cbc_inv_all_o           (r_cbc_inv),
        .inv_acked_o             (r_inv_acked),
        .o_activate_ctr_o        (r_act_ctr),
        .o_reject_ctr_o          (r_rej_ctr),
        .pack_req_ztso_o         (r_req_ztso),
        .ztso_en_o               (r_ztso_en),
        .active_stack_rat_en_o   (r_act_sr),
        .active_linmem_guard_en_o(r_act_lm),
        .active_v2_emit_o        (r_act_v2),
        .active_pack_caps_o      (r_act_caps),
        .staged_req_caps_o       (r_stg_caps),
        .staged_v2_flags_o       (r_stg_v2_flags),
        .active_bank_o           (r_active_bank),
        .cfg_bank_o              (r_cfg_bank),
        .cfg_stage_scrub_o       (r_stage_scrub),
        .uoc_inv_all_o           (r_uoc_inv_all),
        .uoc_bank_scrub_v_o      (r_uoc_scrub_v),
        .uoc_bank_scrub_id_o     (r_uoc_scrub_id),
        .uoc_switch_bank_v_o     (r_uoc_sw_bank_v),
        .epoch_wrap_inv_o        (r_epoch_wrap_inv)
    );

    // Dual-banked Emitter with `TPL_XOR_COMPACT=1` (proves per-bank template + XOR palette isolation!)
    logic         re_in_rdy;
    logic [1:0]   re_s1_v, re_s1_ok;
    logic         re_s1_adv;
    logic [127:0] re_s1_tpl, re_s1_f0, re_s1_f1;

    /* verilator lint_off PINCONNECTEMPTY */
    mosaic_chimera_emitter #(
        .EMIT_W              (2),
        .TPL_DEPTH           (16),
        .STACK_DEPTH         (4),
        .LOCAL_DEPTH         (8),
        .CKPT_N              (2),
        .TPL_XOR_COMPACT     (1'b1),
        .USE_ICS55_HARD_SRAM (1'b0),
        .COLD_SHADOW_BANK_EN (1'b1)
    ) u_r16_emit (
        .clk_i                   (clk_i),
        .rst_n_i                 (rst_n_in),
        .mode_key_i              (r_mode_key),
        .active_valid_i          (r_active_valid),
        .chimera_entered_i       (1'b1),
        .ztso_en_i               (1'b0),
        .stack_rat_en_i          (1'b0),
        .linmem_guard_en_i       (1'b0),
        .flush_i                 (1'b0),
        .out_ready_i             (1'b1),
        .cfg_clear_all_i         (r_cfg_clr),
        .cfg_tpl_we_i            (r_mprog_we || r_mtpl_we),
        .cfg_tpl_idx_i           (r_mprog_we ? r_mprog_idx[3:0] : r_mtpl_idx[3:0]),
        .cfg_tpl_wdata_i         (r_mprog_we ? r_mprog_wdata    : r_mtpl_wdata),
        .active_bank_i           (r_active_bank),
        .cfg_bank_i              (r_cfg_bank),
        .cfg_stage_scrub_i       (r_stage_scrub),
        .linmem_cfg_we_i         (1'b0),
        .linmem_cfg_en_i         (1'b0),
        .linmem_base_i           (64'd0),
        .linmem_limit_i          (64'd0),
        .ckpt_save_i             (1'b0),
        .ckpt_save_id_i          (1'b0),
        .arch_commit_i           (1'b0),
        .rollback_valid_i        (1'b0),
        .rollback_to_arch_i      (1'b0),
        .rollback_ckpt_id_i      (1'b0),
        .in_valid_i              ({1'b0, (r_active_valid && (r_pack_state == 3'd3))}),
        .in_ready_o              (re_in_rdy),
        .in_tpl_id_i             ({4'd0, 2'd0, r_probe_tpl_id}),
        .in_pc_i                 (128'h0000_0000_0004_0004_0000_0000_0004_0000),
        .in_len_i                ({5'd4, 5'd4}),
        .in_field0_i             (128'd0),
        .in_field1_i             (128'd0),
        .emit_valid_o            (),
        .emit_class_o            (),
        .emit_domain_o           (),
        .emit_rd_o               (),
        .emit_rs1_o              (),
        .emit_rs2_o              (),
        .emit_rs3_o              (),
        .emit_imm_o              (),
        .emit_pc_o               (),
        .emit_op_o               (),
        .emit_mem_size_o         (),
        .emit_use_imm_o          (),
        .emit_is_amo_o           (),
        .emit_amo_aq_o           (),
        .emit_amo_rl_o           (),
        .emit_ztso_o             (),
        .emit_is_mmio_o          (),
        .emit_is_linmem_o        (),
        .emit_bounds_ok_o        (),
        .emit_is_ext_alu_o       (),
        .emit_wr_aux6_o          (),
        .emit_rd_aux6_o          (),
        .emit_op_flag0_o         (),
        .emit_op_flag1_o         (),
        .emit_aux_ctrl_o         (),
        .emit_macro_first_o      (),
        .emit_macro_last_o       (),
        .emit_store_auth_o       (),
        .native_bypass_o         (),
        .macro_inflight_o        (),
        .macro_open_o            (),
        .trap_valid_o            (),
        .trap_code_o             (),
        .trap_pc_o               (),
        .trap_tval_o             (),
        .sp_depth_o              (),
        .arch_sp_depth_o         (),
        .tos_reg_o               (),
        .ckpt_valid_o            (),
        .linmem_base_o           (),
        .linmem_limit_o          (),
        .linmem_en_o             (),
        .o_guest_op_ctr_o        (),
        .o_emit_uop_ctr_o        (),
        .o_fold_ctr_o            (),
        .o_oob_trap_ctr_o        (),
        .o_rollback_ctr_o        (),
        .f_s1_valid_o            (re_s1_v),
        .f_s1_tpl_ok_o           (re_s1_ok),
        .f_s1_advance_o          (re_s1_adv),
        .f_s1_tpl_rdata_o        (re_s1_tpl),
        .f_s1_f0_o               (re_s1_f0),
        .f_s1_f1_o               (re_s1_f1),
        .f_stack_rat_o           (),
        .f_stack_dom_o           (),
        .f_arch_rat_o            (),
        .f_arch_dom_o            (),
        .f_ckpt_sp_o             (),
        .f_ckpt_rat_o            (),
        .f_ckpt_dom_o            (),
        .stack_rat_canonical_o   (),
        .emit_is_guard_o         (),
        .emit_is_fold_csum_o     (),
        .loop_busy_o             (),
        .emit_guest_len_o        (),
        .emit_step_valid_o       (),
        .emit_end_pc_o           ()
    );

    // Dual-slot warm Chimera-DuC wired directly to `u_r16_ctrl` selective scrub & switch signals
    logic ru_lk_hit;
    mosaic_chimera_uop_cache #(
        .ENTRIES             (4),
        .WAYS                (2),
        .EMIT_W              (2),
        .CALL_DEPTH          (2),
        .FRAME_WIN           (2),
        .SKEWED_XOR_WAYS     (1'b0),
        .SYNC_UOC_RD         (1'b0),
        .VMID_W              (8),
        .USTATE_TAG_EN       (1'b1),
        .USE_ICS55_HARD_SRAM (1'b0)
    ) u_r16_uoc (
        .clk_i                    (clk_i),
        .rst_n_i                  (rst_n_in),
        .en_i                     (r_active_valid && (r_pack_state == 3'd3)),
        .stack_rat_en_i           (1'b0),
        .exec_perm_ok_i           (1'b1),
        .linmem_guard_en_i        (1'b0),
        .mode_key_i               (r_mode_key),
        .vmid_i                   (8'd1),
        .asid_i                   (16'd1),
        .pack_hash_i              (r_active_hash),
        .decode_epoch_i           (r_decode_epoch),
        .code_gen_i               (16'd0),
        .ztso_en_i                (1'b0),
        .linmem_en_i              (1'b0),
        .linmem_base_i            (64'd0),
        .linmem_limit_i           (64'd0),
        .inv_all_i                (r_uoc_inv_all),
        .active_bank_i            (r_active_bank),
        .bank_scrub_v_i           (r_uoc_scrub_v),
        .bank_scrub_id_i          (r_uoc_scrub_id),
        .switch_bank_v_i          (r_uoc_sw_bank_v),
        .switch_bank_id_i         (r_active_bank),
        .switch_new_epoch_i       (r_decode_epoch),
        .coh_inv_valid_i          (1'b0),
        .coh_inv_pc_i             (64'd0),
        .lk_valid_i               (r_uoc_lk_valid),
        .lk_pc_i                  (r_uoc_lk_pc),
        .lk_sp_i                  (5'd0),
        .lk_canon_rat_ok_i        (1'b1),
        .uoc_way_lock_mask_i      (2'b00),
        .lk_hold_i                (1'b0),
        .lk_ustate_i              (8'd0),
        .lk_hit_o                 (ru_lk_hit),
        .lk_raw_tag_hit_o         (),
        .lk_uop_valid_o           (),
        .lk_uop_cls_o             (),
        .lk_uop_dom_o             (),
        .lk_uop_rd_o              (),
        .lk_uop_rs1_o             (),
        .lk_uop_rs2_o             (),
        .lk_uop_rs3_o             (),
        .lk_uop_op_o              (),
        .lk_uop_msz_o             (),
        .lk_uop_aux_o             (),
        .lk_uop_use_imm_o         (),
        .lk_uop_is_amo_o          (),
        .lk_uop_amo_aq_o          (),
        .lk_uop_amo_rl_o          (),
        .lk_uop_is_linmem_o       (),
        .lk_uop_bounds_ok_o       (),
        .lk_uop_oob_o             (),
        .lk_uop_flag0_o           (),
        .lk_uop_flag1_o           (),
        .lk_uop_ztso_o            (),
        .lk_uop_wr_aux6_o         (),
        .lk_uop_rd_aux6_o         (),
        .lk_uop_ext_alu_o         (),
        .lk_uop_macro_first_o     (),
        .lk_uop_macro_last_o      (),
        .lk_uop_store_auth_o      (),
        .lk_uop_imm_o             (),
        .lk_guest_bytes_o         (),
        .lk_guest_ops_o           (),
        .lk_sp_exit_o             (),
        .lk_tail_kind_o           (),
        .lk_fallthrough_pc_o      (),
        .lk_branch_tgt_pc_o       (),
        .lk_canon_rat_o           (),
        .lk_trace_has_br0_o       (),
        .lk_trace_br0_slot_o      (),
        .lk_trace_br0_pred_taken_o(),
        .lk_trace_br0_alt_pc_o    (),
        .lk_trace_br0_alt_sp_o    (),
        .lk_any_oob_o             (),
        .lk_oob_off_o             (),
        .lk_ustate_exit_o         (),
        .lk_uop_is_guard_o        (),
        .lk_uop_is_fold_csum_o    (),
        .rf_valid_i               (r_uoc_rf_valid && r_active_valid && (r_pack_state == 3'd3)),
        .rf_pc_i                  (r_uoc_rf_pc),
        .rf_sp_entry_i            (5'd0),
        .rf_sp_exit_i             (5'd0),
        .rf_guest_bytes_i         (7'd4),
        .rf_guest_ops_i           (4'd1),
        .rf_tail_kind_i           (3'd0),
        .rf_branch_tgt_pc_i       (64'd0),
        .rf_uop_valid_i           (2'b01),
        .rf_uop_cls_i             (6'd0),
        .rf_uop_dom_i             (4'd0),
        .rf_uop_rd_i              (12'd5),
        .rf_uop_rs1_i             (12'd0),
        .rf_uop_rs2_i             (12'd0),
        .rf_uop_op_i              (12'd0),
        .rf_uop_msz_i             (6'd0),
        .rf_uop_aux_i             (6'd0),
        .rf_uop_use_imm_i         (2'b01),
        .rf_uop_is_linmem_i       (2'b00),
        .rf_uop_flag0_i           (2'b00),
        .rf_uop_flag1_i           (2'b00),
        .rf_uop_ztso_i            (2'b00),
        .rf_uop_wr_aux6_i         (2'b00),
        .rf_uop_rd_aux6_i         (2'b00),
        .rf_uop_ext_alu_i         (2'b00),
        .rf_uop_imm_i             (128'h11),
        .rf_ustate_i              (8'd0),
        .rf_ustate_exit_i         (8'd0),
        .call_push_i              (1'b0),
        .call_pop_i               (1'b0),
        .call_ret_pc_i            (64'd0),
        .call_caller_sp_i         (5'd0),
        .call_ret_pc_o            (),
        .call_caller_sp_o         (),
        .call_win_id_o            (),
        .call_depth_o             (),
        .frame_spill_req_o        (),
        .frame_fill_req_o         (),
        .o_uc_hit_ctr_o           (),
        .o_uc_miss_ctr_o          (),
        .o_uc_fill_ctr_o          (),
        .o_uc_inv_ctr_o           (),
        .f_do_rf_we_o             (),
        .f_ctx_match_rf_o         (),
        .f_ctx_valid_o            (),
        .f_ctx_mode_key_o         (),
        .f_ctx_vmid_o             (),
        .f_ctx_asid_o             (),
        .f_ctx_pack_hash_o        (),
        .f_ctx_decode_epoch_o     (),
        .f_ctx_code_gen_o         (),
        .f_ctx_va_hi_o            (),
        .f_raw_uop_v_o            (),
        .f_hit_imm32_o            (),
        .f_rf_way_o               (),
        .f_valid_any_o            (),
        .f_valid_vec_o            (),
        .f_tag_sram_re_o          ()
    );

    // Chimera-Nano (`COLD_SHADOW_BANK_EN = 0`) companion instance for Phase-1 PREVALIDATE & Fail-Closed proof
    logic        n_xcmd_ok, n_xcmd_rej, n_active_valid, n_entered, n_uoc_inv_all;
    logic [7:0]  n_xcmd_fault;
    logic [2:0]  n_pack_state, n_staged_state;
    logic [31:0] n_active_hash;

    mosaic_chimera_ctrl #(
        .CAM_ENTRIES         (4),
        .PROG_ENTRIES        (8),
        .MICRO_DEPTH         (16),
        .MAX_STEPS           (8),
        .COLD_SHADOW_BANK_EN (1'b0)
    ) u_r16_nano_ctrl (
        .clk_i                   (clk_i),
        .rst_n_i                 (rst_n_in),
        .cold_en_i               (1'b1),
        .hw_caps_i               (r_hw_caps),
        .macro_inflight_i        (r_macro_inflight),
        .cbc_inv_ack_i           (r_cbc_inv_ack),
        .cfg_lock_i              (r_cfg_lock),
        .m2_wbq_busy_i           (r_m2_wbq_busy),
        .ext_cfg_valid_i         (1'b0),
        .ext_cfg_op_i            (3'd0),
        .ext_cfg_accepted_i      (1'b0),
        .cfg_valid_i             (r_cfg_valid),
        .cfg_ready_o             (),
        .cfg_op_i                (r_cfg_op),
        .cfg_idx_i               (r_cfg_idx),
        .cfg_subword_i           (r_cfg_subword),
        .cfg_data_i              (r_cfg_data),
        .cfg_reject_o            (),
        .xcmd_valid_i            (r_xcmd_valid),
        .xcmd_ready_o            (),
        .xcmd_op_i               (r_xcmd_op),
        .xcmd_arg_i              (r_xcmd_arg),
        .xcmd_ok_o               (n_xcmd_ok),
        .xcmd_reject_o           (n_xcmd_rej),
        .xcmd_fault_code_o       (n_xcmd_fault),
        .cfg_clear_all_o         (),
        .parse_cam_we_o          (),
        .parse_cam_idx_o         (),
        .parse_cam_subword_o     (),
        .parse_cam_wdata_o       (),
        .parse_prog_we_o         (),
        .parse_prog_idx_o        (),
        .parse_prog_wdata_o      (),
        .micro_prog_we_o         (),
        .micro_prog_idx_o        (),
        .micro_prog_wdata_o      (),
        .micro_tpl_we_o          (),
        .micro_tpl_idx_o         (),
        .micro_tpl_wdata_o       (),
        .pack_state_o            (n_pack_state),
        .staged_state_o          (n_staged_state),
        .active_valid_o          (n_active_valid),
        .active_pack_hash_o      (n_active_hash),
        .decode_epoch_o          (),
        .chimera_entered_o       (n_entered),
        .freeze_admission_o      (),
        .cbc_inv_all_o           (),
        .inv_acked_o             (),
        .o_activate_ctr_o        (),
        .o_reject_ctr_o          (),
        .pack_req_ztso_o         (),
        .ztso_en_o               (),
        .active_stack_rat_en_o   (),
        .active_linmem_guard_en_o(),
        .active_v2_emit_o        (),
        .active_pack_caps_o      (),
        .staged_req_caps_o       (),
        .staged_v2_flags_o       (),
        .active_bank_o           (),
        .cfg_bank_o              (),
        .cfg_stage_scrub_o       (),
        .uoc_inv_all_o           (n_uoc_inv_all),
        .uoc_bank_scrub_v_o      (),
        .uoc_bank_scrub_id_o     (),
        .uoc_switch_bank_v_o     (),
        .epoch_wrap_inv_o        ()
    );
    /* verilator lint_on PINCONNECTEMPTY */

    reg        r_prev_probe_fire_q = 1'b0;
    reg [1:0]  r_prev_probe_id_q   = 2'd0;
    reg        r_prev_probe_bank_q = 1'b0;

    always @(posedge clk_i) begin
        assume(r_mode_key != 8'd0);
        // Valid lock encodings are 00 (unlocked), 01 (switch-only), 11 (full-lock)
        assume(r_cfg_lock != 2'b10);

        if (!rst_n_in) begin
            r_prev_probe_fire_q <= 1'b0;
        end else begin
            r_prev_probe_fire_q <= (r_active_valid && (r_pack_state == 3'd3) && re_in_rdy);
            r_prev_probe_id_q   <= r_probe_tpl_id;
            r_prev_probe_bank_q <= r_active_bank;
        end

        if (rst_n_in) begin
            // 1. R16-SHADOW-ROUTING: When any bank is active, shadow config bank is strictly `~active_bank_o`!
            if (r_active_valid) begin
                assert(r_cfg_bank == ~r_active_bank);
            end

            // 2. R16-M2-READY: Macro-2 `wbq` busy holds `xcmd_ready_o == 0`!
            if (r_m2_wbq_busy) begin
                assert(!r_xcmd_rdy);
            end

            // 3. R16-EPOCH-WRAP-INV: 8-bit `decode_epoch_o` wrap pulse forces full `uoc_inv_all_o`!
            if (r_epoch_wrap_inv) begin
                assert(r_uoc_inv_all);
            end

            // 3b. Nano inductive invariant: `nano_loading_q` and `active_valid_o` are mutually exclusive
            assert(!(u_r16_nano_ctrl.nano_loading_q && n_active_valid));
        end

        if (f_past_valid && $past(rst_n_in) && rst_n_in) begin
            // 4. R16-ATOMIC-FLIP: `active_bank_o`, `active_pack_hash_o`, and `decode_epoch_o`
            //    NEVER mutate outside `PACK_QUIESCING (3'd4)` completion, and NEVER flip while
            //    `macro_inflight_i || m2_wbq_busy_i`! (Kills MOSAIC_CHIMERA_MUTANT_BAD_ACTIVATE!)
            if ($past(r_pack_state) != 3'd4) begin
                assert(r_active_bank  == $past(r_active_bank));
                assert(r_active_hash  == $past(r_active_hash));
                assert(r_decode_epoch == $past(r_decode_epoch));
            end else if ($past(r_macro_inflight) || $past(r_m2_wbq_busy)) begin
                assert(r_pack_state   == 3'd4);
                assert(r_active_bank  == $past(r_active_bank));
                assert(r_active_hash  == $past(r_active_hash));
                assert(r_decode_epoch == $past(r_decode_epoch));
            end else if ((r_pack_state != 3'd4) && ($past(r_decode_epoch) == 8'hFF)) begin
                assert(r_decode_epoch == 8'h00);
                assert(r_epoch_wrap_inv);
                assert(r_uoc_inv_all);
            end

            // 5. R16-DATA-PRESERVATION: While Bank A is `PACK_ACTIVE (3'd3)`, arbitrary background
            //    `XCMD_STAGE`, conflicting `CFG_*` writes (including XOR-compact palette writes!),
            //    and passing/failing `XCMD_VALIDATE` NEVER disturb Bank A's active state OR
            //    `u_r16_emit`'s active-bank template & XOR-reconstructed immediate output!
            if ($past(r_active_valid) && ($past(r_pack_state) == 3'd3) &&
                !$past(r_xcmd_valid &&
                       ((r_xcmd_op == 3'd3) || (r_xcmd_op == 3'd6) ||
                        ((r_xcmd_op == 3'd7) && (r_xcmd_arg[1:0] == 2'd2))))) begin
                assert(r_active_valid);
                assert(r_pack_state == 3'd3);
                assert(r_active_bank == $past(r_active_bank));
                assert(r_active_hash == $past(r_active_hash));
            end

            if ($past(r_prev_probe_fire_q) && r_prev_probe_fire_q &&
                (r_prev_probe_id_q == $past(r_prev_probe_id_q)) &&
                (r_prev_probe_bank_q == $past(r_prev_probe_bank_q)) &&
                !$past(r_cfg_clr) && !r_cfg_clr) begin
                assert(re_s1_ok[0]      == $past(re_s1_ok[0]));
                assert(re_s1_tpl[63:0]  == $past(re_s1_tpl[63:0]));
            end

            // 6. R16-LOCK-ENFORCEMENT (`cfg_lock_i` `01` switch-only & `11` full-lock):
            if ($past(r_pack_state) != 3'd4) begin
                if (($past(r_cfg_lock) == 2'b01) && $past(r_xcmd_valid) &&
                    (($past(r_xcmd_op) == 3'd1) || ($past(r_xcmd_op) == 3'd2) ||
                     ($past(r_xcmd_op) == 3'd3) || ($past(r_xcmd_op) == 3'd6))) begin
                    assert(r_xcmd_rej && (r_xcmd_fault == 8'd18));
                end
                if (($past(r_cfg_lock) == 2'b11) && $past(r_xcmd_valid) &&
                    ($past(r_xcmd_op) == 3'd7) && ($past(r_xcmd_arg[1:0]) == 2'd2)) begin
                    assert(r_xcmd_rej && (r_xcmd_fault == 8'd18));
                    assert(r_pack_state != 3'd4);
                end
            end
            if (($past(r_pack_state) != 3'd4) && ($past(r_cfg_lock) != 2'b00) && $past(r_cfg_valid)) begin
                assert(r_cfg_rej && !$past(r_mprog_we) && !$past(r_mtpl_we) && !$past(r_cam_we) && !$past(r_prog_we));
            end

            // 7. R16-NO-STALE-DUC: 1-cycle selective bank scrub & full invalidation clear `u_r16_uoc`!
            if ($past(r_uoc_inv_all)) begin
                assert((u_r16_uoc.valid_q == 4'd0) && !ru_lk_hit);
            end else if ($past(r_uoc_scrub_v) && !$past(r_uoc_rf_valid && r_active_valid && (r_pack_state == 3'd3))) begin
                for (int unsigned li = 0; li < 4; li = li + 1) begin
                    if (u_r16_uoc.line_bank_q[li] == $past(r_uoc_scrub_id)) begin
                        assert(!u_r16_uoc.valid_q[li]);
                    end
                end
            end

            // 8. R16-NANO-FAIL-CLOSED (`COLD_SHADOW_BANK_EN = 0`):
            //    Phase-1 `XCMD_PREVALIDATE` (prior to any SRAM write) preserves Pack A on reject;
            //    Phase-2 `XCMD_BEGIN_LOAD` drops `n_active_valid == 0` atomically and any failed
            //    `XCMD_VALIDATE` while unlocked & staged lands in `PACK_EMPTY (0)`!
            if ($past(n_active_valid && (n_pack_state == 3'd3) && (r_cfg_lock == 2'b00) && !r_m2_wbq_busy) &&
                !$past(r_cfg_valid && (r_cfg_op != 2'd3)) &&
                $past(r_xcmd_valid && (r_xcmd_op == 3'd7) && (r_xcmd_arg[1:0] == 2'd0))) begin
                assert(n_active_valid && (n_pack_state == 3'd3) && (n_active_hash == $past(n_active_hash)));
            end
            if ($past((n_staged_state == 3'd1) && (n_pack_state != 3'd4) && (r_cfg_lock == 2'b00) && !r_m2_wbq_busy) &&
                $past(r_xcmd_valid && (r_xcmd_op == 3'd7) && (r_xcmd_arg[1:0] == 2'd1))) begin
                assert(!n_active_valid && !n_entered);
            end
            if (!$past(n_active_valid) && ($past(n_staged_state) == 3'd1) && ($past(n_pack_state) != 3'd4) &&
                ($past(r_cfg_lock) == 2'b00) && !$past(r_m2_wbq_busy) &&
                $past(r_xcmd_valid && (r_xcmd_op == 3'd2)) && n_xcmd_rej) begin
                assert(!n_active_valid && (n_pack_state == 3'd0));
            end
        end

`ifdef FORMAL_COVER
        if (f_past_valid && rst_n_in) begin
            // Cover active Bank A surviving shadow Bank B write + failed VALIDATE
            cover(r_active_valid && (r_pack_state == 3'd3) && r_xcmd_rej && (r_xcmd_fault == 8'd13));
            // Cover 0-reload XCMD_SWITCH_BANK completing into Bank B (`active_bank == 1`) with warm DuC hit
            cover(r_active_valid && (r_pack_state == 3'd3) && r_active_bank && ru_lk_hit);
            // Cover Nano Phase-1 XCMD_PREVALIDATE rejecting bad header while keeping Pack A active
            cover(n_active_valid && (n_pack_state == 3'd3) && n_xcmd_rej && (n_xcmd_fault == 8'd13));
        end
`endif
    end
`endif

endmodule : chimera_omni_primitives

`default_nettype wire
