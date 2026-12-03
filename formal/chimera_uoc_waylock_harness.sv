// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV — SymbiYosys Formal Proof Harness for Chimera-RT Hardware Way-Locking
// (`formal/chimera_uoc_waylock_harness.sv`)
// ============================================================================
// Proves Wave 20A Track 2 Hard Real-Time Chimera-RT UOC invariants:
//   P1a: No refill EVER writes into any way w with uoc_way_lock_mask_i[w]==1.
//   P1b: No valid entry in a locked way is EVER evicted or invalidated by any
//        refill sequence (including foreign-context refills) while !inv_all_i
//        && !coh_inv_valid_i.
//   P2 : When all ways are locked (&uoc_way_lock_mask_i), refill write-enable
//        is strictly inhibited (f_do_rf_we_o == 0).
//   P3 : A pinned entry in a locked way ALWAYS hits deterministically on any
//        subsequent lookup under matching context (with exact stored payload),
//        even after arbitrary conflicting refills into unlocked ways.
//   P4 : Power #7 Tag SRAM read-enable gating: f_tag_sram_re_o == en_i &&
//        (lk_valid_i || rf_valid_i) (0% SRAM activity when disabled or idle).
// Negative Mutant Control:
//   `mutant_skip_way_lock` (-DMOSAIC_UOC_MUTANT_SKIP_WAY_LOCK) MUST FAIL (KILLED)!
// ============================================================================

`default_nettype none

module chimera_uoc_waylock_harness (
    input logic        clk_i,
    input logic        rst_n_i,

    input logic        en_i,
    input logic        stack_rat_en_i,
    input logic        exec_perm_ok_i,
    input logic [7:0]  mode_key_i,
    input logic [7:0]  vmid_i,
    input logic [15:0] asid_i,
    input logic [31:0] pack_hash_i,
    input logic [7:0]  decode_epoch_i,
    input logic [15:0] code_gen_i,

    input logic        inv_all_i,
    input logic        coh_inv_valid_i,
    input logic [63:0] coh_inv_pc_i,

    input logic [3:0]  uoc_way_lock_mask_i,

    input logic        lk_valid_i,
    input logic [63:0] lk_pc_i,
    input logic [4:0]  lk_sp_i,

    input logic        rf_valid_i,
    input logic [63:0] rf_pc_i,
    input logic [4:0]  rf_sp_entry_i,
    input logic [6:0]  rf_guest_bytes_i,
    input logic [3:0]  rf_uop_valid_i,
    input logic [5:0]  rf_uop_op0_i,

    input logic        f_pin_arm_i
);
    localparam int unsigned ENTRIES = 8;
    localparam int unsigned WAYS    = 4;
    localparam int unsigned EMIT_W  = 4;
    localparam int unsigned SETS    = ENTRIES / WAYS; // 2

    wire        lk_hit_o;
    wire [6:0]  lk_guest_bytes_o;
    wire [23:0] lk_uop_op_o;
    wire [31:0] o_uc_fill_ctr_o;

    wire        f_do_rf_we;
    wire        f_ctx_match_rf;
    wire        f_ctx_valid;
    wire [7:0]  f_ctx_mode_key;
    wire [7:0]  f_ctx_vmid;
    wire [15:0] f_ctx_asid;
    wire [31:0] f_ctx_pack_hash;
    wire [7:0]  f_ctx_decode_epoch;
    wire [15:0] f_ctx_code_gen;
    wire [31:0] f_ctx_va_hi;
    wire        f_valid_any;
    wire [3:0]  f_raw_uop_v;
    wire [127:0] f_hit_imm32;
    wire [1:0]  f_rf_way;
    wire        f_tag_sram_re;
    wire [ENTRIES-1:0] f_valid_vec;

    mosaic_chimera_uop_cache #(
        .ENTRIES         (ENTRIES),
        .WAYS            (WAYS),
        .EMIT_W          (EMIT_W),
        .CALL_DEPTH      (2),
        .FRAME_WIN       (1),
        .SKEWED_XOR_WAYS (1'b1),
        .SYNC_UOC_RD     (1'b0)
    ) u_uoc (
        .clk_i                     (clk_i),
        .rst_n_i                   (rst_n_i),
        .en_i                      (en_i),
        .stack_rat_en_i            (stack_rat_en_i),
        .exec_perm_ok_i            (exec_perm_ok_i),
        .linmem_guard_en_i         (1'b0),
        .mode_key_i                (mode_key_i),
        .vmid_i                    (vmid_i),
        .asid_i                    (asid_i),
        .pack_hash_i               (pack_hash_i),
        .decode_epoch_i            (decode_epoch_i),
        .code_gen_i                (code_gen_i),
        .ztso_en_i                 (1'b0),
        .linmem_en_i               (1'b0),
        .linmem_base_i             (64'd0),
        .linmem_limit_i            (64'd0),
        .inv_all_i                 (inv_all_i),
        .coh_inv_valid_i           (coh_inv_valid_i),
        .coh_inv_pc_i              (coh_inv_pc_i),
        .lk_valid_i                (lk_valid_i),
        .lk_pc_i                   (lk_pc_i),
        .lk_sp_i                   (lk_sp_i),
        .lk_canon_rat_ok_i         (1'b1),
        .uoc_way_lock_mask_i       (uoc_way_lock_mask_i),
        .lk_hold_i                 (1'b0),
        .lk_hit_o                  (lk_hit_o),
        .lk_uop_valid_o            (),
        .lk_uop_cls_o              (),
        .lk_uop_dom_o              (),
        .lk_uop_rd_o               (),
        .lk_uop_rs1_o              (),
        .lk_uop_rs2_o              (),
        .lk_uop_rs3_o              (),
        .lk_uop_op_o               (lk_uop_op_o),
        .lk_uop_msz_o              (),
        .lk_uop_aux_o              (),
        .lk_uop_use_imm_o          (),
        .lk_uop_is_amo_o           (),
        .lk_uop_amo_aq_o           (),
        .lk_uop_amo_rl_o           (),
        .lk_uop_is_linmem_o        (),
        .lk_uop_bounds_ok_o        (),
        .lk_uop_oob_o              (),
        .lk_uop_flag0_o            (),
        .lk_uop_flag1_o            (),
        .lk_uop_ztso_o             (),
        .lk_uop_wr_aux6_o          (),
        .lk_uop_rd_aux6_o          (),
        .lk_uop_ext_alu_o          (),
        .lk_uop_macro_first_o      (),
        .lk_uop_macro_last_o       (),
        .lk_uop_store_auth_o       (),
        .lk_uop_imm_o              (),
        .lk_guest_bytes_o          (lk_guest_bytes_o),
        .lk_guest_ops_o            (),
        .lk_sp_exit_o              (),
        .lk_tail_kind_o            (),
        .lk_fallthrough_pc_o       (),
        .lk_branch_tgt_pc_o        (),
        .lk_canon_rat_o            (),
        .lk_trace_has_br0_o        (),
        .lk_trace_br0_slot_o       (),
        .lk_trace_br0_pred_taken_o (),
        .lk_trace_br0_alt_pc_o     (),
        .lk_trace_br0_alt_sp_o     (),
        .lk_any_oob_o              (),
        .lk_oob_off_o              (),
        .rf_valid_i                (rf_valid_i),
        .rf_pc_i                   (rf_pc_i),
        .rf_sp_entry_i             (rf_sp_entry_i),
        .rf_sp_exit_i              (5'd0),
        .rf_guest_bytes_i          (rf_guest_bytes_i),
        .rf_guest_ops_i            (4'd1),
        .rf_tail_kind_i            (3'd0),
        .rf_branch_tgt_pc_i        (64'd0),
        .rf_canon_rat_i            (1'b1),
        .rf_trace_has_br0_i        (1'b0),
        .rf_trace_br0_slot_i       (2'd0),
        .rf_trace_br0_pred_taken_i (1'b0),
        .rf_trace_br0_alt_pc_i     (64'd0),
        .rf_trace_br0_alt_sp_i     (5'd0),
        .rf_uop_valid_i            (rf_uop_valid_i),
        .rf_uop_cls_i              (12'd0),
        .rf_uop_dom_i              (8'd0),
        .rf_uop_rd_i               (24'd0),
        .rf_uop_rs1_i              (24'd0),
        .rf_uop_rs2_i              (24'd0),
        .rf_uop_rs3_i              (24'd0),
        .rf_uop_op_i               ({18'd0, rf_uop_op0_i}),
        .rf_uop_msz_i              (12'd0),
        .rf_uop_aux_i              (12'd0),
        .rf_uop_use_imm_i          (4'd0),
        .rf_uop_is_amo_i           (4'd0),
        .rf_uop_amo_aq_i           (4'd0),
        .rf_uop_amo_rl_i           (4'd0),
        .rf_uop_is_linmem_i        (4'd0),
        .rf_uop_flag0_i            (4'd0),
        .rf_uop_flag1_i            (4'd0),
        .rf_uop_ztso_i             (4'd0),
        .rf_uop_wr_aux6_i          (4'd0),
        .rf_uop_rd_aux6_i          (4'd0),
        .rf_uop_ext_alu_i          (4'd0),
        .rf_uop_store_auth_i       (4'd0),
        .rf_uop_macro_cont_prev_i  (4'd0),
        .rf_uop_macro_cont_next_i  (4'd0),
        .rf_uop_imm_i              (256'd0),
        .rf_imm_prechecked_i       (1'b0),
        .rf_imm_pre_ok_i           (1'b0),
        .rf_imm_pre_packed_i       (128'd0),
        .call_push_i               (1'b0),
        .call_pop_i                (1'b0),
        .call_ret_pc_i             (64'd0),
        .call_caller_sp_i          (5'd0),
        .call_ret_pc_o             (),
        .call_caller_sp_o          (),
        .call_win_id_o             (),
        .call_depth_o              (),
        .frame_spill_req_o         (),
        .frame_fill_req_o          (),
        .o_uc_hit_ctr_o            (),
        .o_uc_miss_ctr_o           (),
        .o_uc_fill_ctr_o           (o_uc_fill_ctr_o),
        .o_uc_inv_ctr_o            (),
        .f_do_rf_we_o              (f_do_rf_we),
        .f_ctx_match_rf_o          (f_ctx_match_rf),
        .f_ctx_valid_o             (f_ctx_valid),
        .f_ctx_mode_key_o          (f_ctx_mode_key),
        .f_ctx_vmid_o              (f_ctx_vmid),
        .f_ctx_asid_o              (f_ctx_asid),
        .f_ctx_pack_hash_o         (f_ctx_pack_hash),
        .f_ctx_decode_epoch_o      (f_ctx_decode_epoch),
        .f_ctx_code_gen_o          (f_ctx_code_gen),
        .f_ctx_va_hi_o             (f_ctx_va_hi),
        .f_valid_any_o             (f_valid_any),
        .f_raw_uop_v_o             (f_raw_uop_v),
        .f_hit_imm32_o             (f_hit_imm32),
        .f_rf_way_o                (f_rf_way),
        .f_tag_sram_re_o           (f_tag_sram_re),
        .f_valid_vec_o             (f_valid_vec)
    );

    // Exact skewed set index for ENTRIES=8, WAYS=4 (SETS=2, SET_W=1, TAG_PC_LO=1)
    function automatic logic [0:0] calc_set(input logic [31:0] pc32, input logic [1:0] way);
        logic base_v, skew_v;
        base_v = pc32[0] ^ pc32[2];
        case (way)
            2'd1:    skew_v = pc32[3];
            2'd2:    skew_v = pc32[5];
            2'd3:    skew_v = pc32[7];
            default: skew_v = 1'b0;
        endcase
        calc_set = base_v ^ skew_v;
    endfunction

    logic       f_past_valid;
    logic       f_past2_valid;
    initial begin
        f_past_valid  = 1'b0;
        f_past2_valid = 1'b0;
    end
    always @(posedge clk_i) begin
        f_past_valid  <= 1'b1;
        f_past2_valid <= f_past_valid;
    end

    always @(posedge clk_i) begin
        if (!f_past_valid) begin
            assume(!rst_n_i);
        end else begin
            assume(rst_n_i);
            assume($stable(stack_rat_en_i));
        end
    end

    // Track an arbitrary committed refill entry once pinned & locked (for BMC & cover)
    logic        f_pin_valid_q;
    logic [1:0]  f_pin_way_q;
    logic [2:0]  f_pin_slot_q;
    logic [63:0] f_pin_pc_q;
    logic [4:0]  f_pin_sp_q;
    logic [6:0]  f_pin_gbytes_q;
    logic [5:0]  f_pin_uop_op0_q;
    logic [7:0]  f_pin_mode_key_q;
    logic [7:0]  f_pin_vmid_q;
    logic [15:0] f_pin_asid_q;
    logic [31:0] f_pin_pack_hash_q;
    logic [7:0]  f_pin_epoch_q;
    logic [15:0] f_pin_code_gen_q;
    logic [3:0]  f_refills_after_pin_q;

    always_ff @(posedge clk_i) begin
        if (!rst_n_i || inv_all_i || coh_inv_valid_i) begin
            f_pin_valid_q         <= 1'b0;
            f_pin_way_q           <= 2'd0;
            f_pin_slot_q          <= 3'd0;
            f_pin_pc_q            <= 64'd0;
            f_pin_sp_q            <= 5'd0;
            f_pin_gbytes_q        <= 7'd0;
            f_pin_uop_op0_q       <= 6'd0;
            f_pin_mode_key_q      <= 8'd0;
            f_pin_vmid_q          <= 8'd0;
            f_pin_asid_q          <= 16'd0;
            f_pin_pack_hash_q     <= 32'd0;
            f_pin_epoch_q         <= 8'd0;
            f_pin_code_gen_q      <= 16'd0;
            f_refills_after_pin_q <= 4'd0;
        end else if (f_pin_valid_q && !uoc_way_lock_mask_i[f_pin_way_q]) begin
            // Once software unlocks the pinned way, stop tracking it as locked
            f_pin_valid_q         <= 1'b0;
            f_refills_after_pin_q <= 4'd0;
        end else if (!f_pin_valid_q && f_pin_arm_i && f_do_rf_we) begin
            f_pin_valid_q         <= 1'b1;
            f_pin_way_q           <= f_rf_way;
            f_pin_slot_q          <= {f_rf_way, calc_set(rf_pc_i[31:0], f_rf_way)};
            f_pin_pc_q            <= rf_pc_i;
            f_pin_sp_q            <= rf_sp_entry_i;
            f_pin_gbytes_q        <= rf_guest_bytes_i;
            f_pin_uop_op0_q       <= rf_uop_op0_i;
            f_pin_mode_key_q      <= mode_key_i;
            f_pin_vmid_q          <= vmid_i;
            f_pin_asid_q          <= asid_i;
            f_pin_pack_hash_q     <= pack_hash_i;
            f_pin_epoch_q         <= decode_epoch_i;
            f_pin_code_gen_q      <= code_gen_i;
            f_refills_after_pin_q <= 4'd0;
        end else if (f_pin_valid_q && f_do_rf_we) begin
            if (f_refills_after_pin_q != 4'hF) begin
                f_refills_after_pin_q <= f_refills_after_pin_q + 4'd1;
            end
        end
    end

    wire pin_ctx_match_c = (mode_key_i     == f_pin_mode_key_q) &&
                           (vmid_i         == f_pin_vmid_q) &&
                           (asid_i         == f_pin_asid_q) &&
                           (pack_hash_i    == f_pin_pack_hash_q) &&
                           (decode_epoch_i == f_pin_epoch_q) &&
                           (code_gen_i     == f_pin_code_gen_q) &&
                           (lk_pc_i[63:32] == f_pin_pc_q[63:32]);

    always @(posedge clk_i) begin
        if (f_past_valid && rst_n_i) begin
            // -----------------------------------------------------------------
            // P1a (Inductive): NEVER write/overwrite any locked way w
            // -----------------------------------------------------------------
            for (int unsigned w = 0; w < WAYS; w = w + 1) begin
                if (uoc_way_lock_mask_i[w]) begin
                    assert(!(f_do_rf_we && (f_rf_way == w[1:0])));
                end
            end

            // -----------------------------------------------------------------
            // P1b (Inductive): Valid slot in a locked way NEVER loses validity
            //                  across ANY refill (including foreign-context)!
            // -----------------------------------------------------------------
            if (f_past2_valid && $past(rst_n_i) && !$past(inv_all_i) && !$past(coh_inv_valid_i)) begin
                for (int unsigned w = 0; w < WAYS; w = w + 1) begin
                    for (int unsigned s = 0; s < SETS; s = s + 1) begin
                        if ($past(f_valid_vec[w*SETS + s]) && $past(uoc_way_lock_mask_i[w])) begin
                            assert(f_valid_vec[w*SETS + s]);
                        end
                    end
                end
            end

            // -----------------------------------------------------------------
            // P2 (Inductive): All ways locked -> refill cleanly inhibited
            // -----------------------------------------------------------------
            if (&uoc_way_lock_mask_i) begin
                assert(!f_do_rf_we);
            end

            // -----------------------------------------------------------------
            // P3-inductive (1-step): When all ways are locked, any hit observed
            //   at t-1 MUST STILL hit with identical payload at t under same lookup!
            // -----------------------------------------------------------------
            if (f_past2_valid && $past(rst_n_i) && $past(lk_hit_o) &&
                $past(&uoc_way_lock_mask_i) && !$past(inv_all_i) && !$past(coh_inv_valid_i) &&
                en_i && exec_perm_ok_i && lk_valid_i && !rf_valid_i && !inv_all_i && !coh_inv_valid_i &&
                (lk_pc_i == $past(lk_pc_i)) && (lk_sp_i == $past(lk_sp_i)) &&
                (mode_key_i == $past(mode_key_i)) && (vmid_i == $past(vmid_i)) &&
                (asid_i == $past(asid_i)) && (pack_hash_i == $past(pack_hash_i)) &&
                (decode_epoch_i == $past(decode_epoch_i)) && (code_gen_i == $past(code_gen_i))) begin
                assert(lk_hit_o);
                assert(lk_guest_bytes_o == $past(lk_guest_bytes_o));
                assert(lk_uop_op_o[5:0] == $past(lk_uop_op_o[5:0]));
            end

            // -----------------------------------------------------------------
            // P4 (Power #7 Inductive): Tag SRAM RE gated to 0 when disabled/idle
            // -----------------------------------------------------------------
            assert(f_tag_sram_re == (en_i && (lk_valid_i || rf_valid_i)));

`ifndef FORMAL_PROVE
            // -----------------------------------------------------------------
            // P3-BMC (Multi-cycle single-way lock under arbitrary refill flood):
            //   A pinned entry in ANY locked way w stays valid AND hits
            //   deterministically with exact payload regardless of how many
            //   conflicting refills hit the remaining unlocked ways!
            // -----------------------------------------------------------------
            if (f_pin_valid_q && uoc_way_lock_mask_i[f_pin_way_q]) begin
                assert(f_valid_vec[f_pin_slot_q]);
                if (en_i && exec_perm_ok_i && lk_valid_i && !rf_valid_i &&
                    !inv_all_i && !coh_inv_valid_i && pin_ctx_match_c &&
                    (lk_pc_i == f_pin_pc_q) && (!stack_rat_en_i || (lk_sp_i == f_pin_sp_q))) begin
                    assert(lk_hit_o);
                    assert(lk_guest_bytes_o == f_pin_gbytes_q);
                    assert(lk_uop_op_o[5:0] == f_pin_uop_op0_q);
                end
            end
`endif

`ifdef FORMAL_COVER
            // C1: Pin entry in way 0, lock way 0, absorb >= 4 subsequent refills
            //     into unlocked ways 1..3, and deterministically hit pinned entry!
            cover(f_pin_valid_q && (f_pin_way_q == 2'd0) && (uoc_way_lock_mask_i == 4'b0001) &&
                  (f_refills_after_pin_q >= 4'd4) && en_i && exec_perm_ok_i &&
                  lk_valid_i && !rf_valid_i && !inv_all_i && !coh_inv_valid_i &&
                  pin_ctx_match_c && (lk_pc_i == f_pin_pc_q) &&
                  (!stack_rat_en_i || (lk_sp_i == f_pin_sp_q)) && lk_hit_o);

            // C2: All 4 ways locked -> refill cleanly inhibited while locked entry still hits!
            cover(f_pin_valid_q && (&uoc_way_lock_mask_i) && rf_valid_i && (|rf_uop_valid_i) &&
                  !f_do_rf_we && f_valid_vec[f_pin_slot_q]);
`endif
        end
    end

endmodule

`default_nettype wire
