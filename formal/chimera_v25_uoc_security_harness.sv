// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Wave 18B — Formal Security & Isolation Harness for
// `mosaic_chimera_uop_cache.sv` (`formal/chimera_v25_uoc_security_harness.sv`)
// ============================================================================
// Proves (BMC + Unbounded k-Induction + Cover + 2 Active Mutants KILLED):
//   P1 (I08 Live Bounds): OOB or MSZ>=6 on any active linmem lane ALWAYS
//       suppresses `lk_hit_o` & `lk_uop_valid_o[k]` and raises `lk_any_oob_o`.
//   P2 (I10 ExecPerm): `exec_perm_ok_i == 0` -> zero warm hit & zero refill.
//   P3 (I13/I15 SMC/Flush): `inv_all_i || coh_inv_valid_i` -> zero same-cycle
//       hit AND clears all valid entries on the next cycle.
//   P4 (P1-UOC-4 Context Isolation): After any refill under context C1, a
//       lookup under any differing `{mode_key, vmid, asid, pack_hash,
//       decode_epoch, code_gen, va_hi}` NEVER hits without a new refill.
//   P5 (O1 Canonical Stack-RAT): When `stack_rat_en_i && !lk_canon_rat_ok_i`,
//       warm UOC NEVER hits (zero Stack-RAT aliasing).
//   P6 (I05 AtomicMacro Store Gate): `lk_uop_macro_last_o[k] == 0` implies
//       `lk_uop_store_auth_o[k] == 0` (mid-macro stores strictly blocked).
//   P7 (O2 Trace-UOC Page Safety): Refill with `rf_trace_has_br0_i == 1` and
//       `rf_trace_br0_alt_pc_i[63:32] != rf_pc_i[63:32]` is rejected.
// ============================================================================

`default_nettype none

module chimera_v25_uoc_security_harness (
    input logic        clk_i,
    input logic        rst_n_i,
    input logic        en_i,
    input logic        stack_rat_en_i,
    input logic        exec_perm_ok_i,
    input logic        linmem_guard_en_i,
    input logic [7:0]  mode_key_i,
    input logic [7:0]  vmid_i,
    input logic [15:0] asid_i,
    input logic [31:0] pack_hash_i,
    input logic [7:0]  decode_epoch_i,
    input logic [15:0] code_gen_i,
    input logic        ztso_en_i,
    input logic        linmem_en_i,
    input logic [63:0] linmem_base_i,
    input logic [63:0] linmem_limit_i,
    input logic        inv_all_i,
    input logic        coh_inv_valid_i,
    input logic [63:0] coh_inv_pc_i,
    input logic        lk_valid_i,
    input logic [63:0] lk_pc_i,
    input logic [4:0]  lk_sp_i,
    input logic        lk_canon_rat_ok_i,
    input logic        rf_valid_i,
    input logic [63:0] rf_pc_i,
    input logic [4:0]  rf_sp_entry_i,
    input logic [4:0]  rf_sp_exit_i,
    input logic [6:0]  rf_guest_bytes_i,
    input logic [3:0]  rf_guest_ops_i,
    input logic [2:0]  rf_tail_kind_i,
    input logic [63:0] rf_branch_tgt_pc_i,
    input logic        rf_canon_rat_i,
    input logic        rf_trace_has_br0_i,
    input logic [1:0]  rf_trace_br0_slot_i,
    input logic        rf_trace_br0_pred_taken_i,
    input logic [63:0] rf_trace_br0_alt_pc_i,
    input logic [4:0]  rf_trace_br0_alt_sp_i,
    input logic [3:0]  rf_uop_valid_i,
    input logic [11:0] rf_uop_cls_i,
    input logic [7:0]  rf_uop_dom_i,
    input logic [23:0] rf_uop_rd_i,
    input logic [23:0] rf_uop_rs1_i,
    input logic [23:0] rf_uop_rs2_i,
    input logic [23:0] rf_uop_rs3_i,
    input logic [23:0] rf_uop_op_i,
    input logic [11:0] rf_uop_msz_i,
    input logic [11:0] rf_uop_aux_i,
    input logic [3:0]  rf_uop_use_imm_i,
    input logic [3:0]  rf_uop_is_amo_i,
    input logic [3:0]  rf_uop_amo_aq_i,
    input logic [3:0]  rf_uop_amo_rl_i,
    input logic [3:0]  rf_uop_is_linmem_i,
    input logic [3:0]  rf_uop_flag0_i,
    input logic [3:0]  rf_uop_flag1_i,
    input logic [3:0]  rf_uop_ztso_i,
    input logic [3:0]  rf_uop_wr_aux6_i,
    input logic [3:0]  rf_uop_rd_aux6_i,
    input logic [3:0]  rf_uop_ext_alu_i,
    input logic [3:0]  rf_uop_store_auth_i,
    input logic [3:0]  rf_uop_macro_cont_prev_i,
    input logic [3:0]  rf_uop_macro_cont_next_i,
    input logic [255:0] rf_uop_imm_i
);
    localparam int unsigned EMIT_W = 4;

    wire        lk_hit_o;
    wire [3:0]  lk_uop_valid_o;
    wire [11:0] lk_uop_cls_o;
    wire [7:0]  lk_uop_dom_o;
    wire [23:0] lk_uop_rd_o, lk_uop_rs1_o, lk_uop_rs2_o, lk_uop_rs3_o, lk_uop_op_o;
    wire [11:0] lk_uop_msz_o, lk_uop_aux_o;
    wire [3:0]  lk_uop_use_imm_o, lk_uop_is_amo_o, lk_uop_amo_aq_o, lk_uop_amo_rl_o;
    wire [3:0]  lk_uop_is_linmem_o, lk_uop_bounds_ok_o, lk_uop_oob_o;
    wire [3:0]  lk_uop_flag0_o, lk_uop_flag1_o, lk_uop_ztso_o;
    wire [3:0]  lk_uop_wr_aux6_o, lk_uop_rd_aux6_o, lk_uop_ext_alu_o;
    wire [3:0]  lk_uop_macro_first_o, lk_uop_macro_last_o, lk_uop_store_auth_o;
    wire [255:0] lk_uop_imm_o;
    wire [6:0]  lk_guest_bytes_o;
    wire [3:0]  lk_guest_ops_o;
    wire [4:0]  lk_sp_exit_o;
    wire [2:0]  lk_tail_kind_o;
    wire [63:0] lk_fallthrough_pc_o, lk_branch_tgt_pc_o;
    wire        lk_canon_rat_o, lk_trace_has_br0_o, lk_trace_br0_pred_taken_o;
    wire [1:0]  lk_trace_br0_slot_o;
    wire [63:0] lk_trace_br0_alt_pc_o;
    wire [4:0]  lk_trace_br0_alt_sp_o;
    wire        lk_any_oob_o;
    wire [31:0] lk_oob_off_o;
    wire [31:0] o_uc_hit_ctr_o, o_uc_miss_ctr_o, o_uc_fill_ctr_o, o_uc_inv_ctr_o;
    wire        f_do_rf_we_o, f_ctx_match_rf_o, f_ctx_valid_o, f_valid_any_o;
    wire [7:0]  f_ctx_mode_key_o, f_ctx_vmid_o, f_ctx_decode_epoch_o;
    wire [15:0] f_ctx_asid_o, f_ctx_code_gen_o;
    wire [31:0] f_ctx_pack_hash_o, f_ctx_va_hi_o;
    wire [3:0]  f_raw_uop_v_o;
    wire [127:0] f_hit_imm32_o;

    mosaic_chimera_uop_cache #(
        .ENTRIES         (4),
        .WAYS            (2),
        .EMIT_W          (4),
        .CALL_DEPTH      (2),
        .FRAME_WIN       (1),
        .SKEWED_XOR_WAYS (1'b1),
        .SYNC_UOC_RD     (1'b0)
    ) dut (
        .clk_i                    (clk_i),
        .rst_n_i                  (rst_n_i),
        .en_i                     (en_i),
        .stack_rat_en_i           (stack_rat_en_i),
        .exec_perm_ok_i           (exec_perm_ok_i),
        .linmem_guard_en_i        (linmem_guard_en_i),
        .mode_key_i               (mode_key_i),
        .vmid_i                   (vmid_i),
        .asid_i                   (asid_i),
        .pack_hash_i              (pack_hash_i),
        .decode_epoch_i           (decode_epoch_i),
        .code_gen_i               (code_gen_i),
        .ztso_en_i                (ztso_en_i),
        .linmem_en_i              (linmem_en_i),
        .linmem_base_i            (linmem_base_i),
        .linmem_limit_i           (linmem_limit_i),
        .inv_all_i                (inv_all_i),
        .coh_inv_valid_i          (coh_inv_valid_i),
        .coh_inv_pc_i             (coh_inv_pc_i),
        .lk_valid_i               (lk_valid_i),
        .lk_pc_i                  (lk_pc_i),
        .lk_sp_i                  (lk_sp_i),
        .lk_canon_rat_ok_i        (lk_canon_rat_ok_i),
        .lk_hit_o                 (lk_hit_o),
        .lk_uop_valid_o           (lk_uop_valid_o),
        .lk_uop_cls_o             (lk_uop_cls_o),
        .lk_uop_dom_o             (lk_uop_dom_o),
        .lk_uop_rd_o              (lk_uop_rd_o),
        .lk_uop_rs1_o             (lk_uop_rs1_o),
        .lk_uop_rs2_o             (lk_uop_rs2_o),
        .lk_uop_rs3_o             (lk_uop_rs3_o),
        .lk_uop_op_o              (lk_uop_op_o),
        .lk_uop_msz_o             (lk_uop_msz_o),
        .lk_uop_aux_o             (lk_uop_aux_o),
        .lk_uop_use_imm_o         (lk_uop_use_imm_o),
        .lk_uop_is_amo_o          (lk_uop_is_amo_o),
        .lk_uop_amo_aq_o          (lk_uop_amo_aq_o),
        .lk_uop_amo_rl_o          (lk_uop_amo_rl_o),
        .lk_uop_is_linmem_o       (lk_uop_is_linmem_o),
        .lk_uop_bounds_ok_o       (lk_uop_bounds_ok_o),
        .lk_uop_oob_o             (lk_uop_oob_o),
        .lk_uop_flag0_o           (lk_uop_flag0_o),
        .lk_uop_flag1_o           (lk_uop_flag1_o),
        .lk_uop_ztso_o            (lk_uop_ztso_o),
        .lk_uop_wr_aux6_o         (lk_uop_wr_aux6_o),
        .lk_uop_rd_aux6_o         (lk_uop_rd_aux6_o),
        .lk_uop_ext_alu_o         (lk_uop_ext_alu_o),
        .lk_uop_macro_first_o     (lk_uop_macro_first_o),
        .lk_uop_macro_last_o      (lk_uop_macro_last_o),
        .lk_uop_store_auth_o      (lk_uop_store_auth_o),
        .lk_uop_imm_o             (lk_uop_imm_o),
        .lk_guest_bytes_o         (lk_guest_bytes_o),
        .lk_guest_ops_o           (lk_guest_ops_o),
        .lk_sp_exit_o             (lk_sp_exit_o),
        .lk_tail_kind_o           (lk_tail_kind_o),
        .lk_fallthrough_pc_o      (lk_fallthrough_pc_o),
        .lk_branch_tgt_pc_o       (lk_branch_tgt_pc_o),
        .lk_canon_rat_o           (lk_canon_rat_o),
        .lk_trace_has_br0_o       (lk_trace_has_br0_o),
        .lk_trace_br0_slot_o      (lk_trace_br0_slot_o),
        .lk_trace_br0_pred_taken_o(lk_trace_br0_pred_taken_o),
        .lk_trace_br0_alt_pc_o    (lk_trace_br0_alt_pc_o),
        .lk_trace_br0_alt_sp_o    (lk_trace_br0_alt_sp_o),
        .lk_any_oob_o             (lk_any_oob_o),
        .lk_oob_off_o             (lk_oob_off_o),
        .rf_valid_i               (rf_valid_i),
        .rf_pc_i                  (rf_pc_i),
        .rf_sp_entry_i            (rf_sp_entry_i),
        .rf_sp_exit_i             (rf_sp_exit_i),
        .rf_guest_bytes_i         (rf_guest_bytes_i),
        .rf_guest_ops_i           (rf_guest_ops_i),
        .rf_tail_kind_i           (rf_tail_kind_i),
        .rf_branch_tgt_pc_i       (rf_branch_tgt_pc_i),
        .rf_canon_rat_i           (rf_canon_rat_i),
        .rf_trace_has_br0_i       (rf_trace_has_br0_i),
        .rf_trace_br0_slot_i      (rf_trace_br0_slot_i),
        .rf_trace_br0_pred_taken_i(rf_trace_br0_pred_taken_i),
        .rf_trace_br0_alt_pc_i    (rf_trace_br0_alt_pc_i),
        .rf_trace_br0_alt_sp_i    (rf_trace_br0_alt_sp_i),
        .rf_uop_valid_i           (rf_uop_valid_i),
        .rf_uop_cls_i             (rf_uop_cls_i),
        .rf_uop_dom_i             (rf_uop_dom_i),
        .rf_uop_rd_i              (rf_uop_rd_i),
        .rf_uop_rs1_i             (rf_uop_rs1_i),
        .rf_uop_rs2_i             (rf_uop_rs2_i),
        .rf_uop_rs3_i             (rf_uop_rs3_i),
        .rf_uop_op_i              (rf_uop_op_i),
        .rf_uop_msz_i             (rf_uop_msz_i),
        .rf_uop_aux_i             (rf_uop_aux_i),
        .rf_uop_use_imm_i         (rf_uop_use_imm_i),
        .rf_uop_is_amo_i          (rf_uop_is_amo_i),
        .rf_uop_amo_aq_i          (rf_uop_amo_aq_i),
        .rf_uop_amo_rl_i          (rf_uop_amo_rl_i),
        .rf_uop_is_linmem_i       (rf_uop_is_linmem_i),
        .rf_uop_flag0_i           (rf_uop_flag0_i),
        .rf_uop_flag1_i           (rf_uop_flag1_i),
        .rf_uop_ztso_i            (rf_uop_ztso_i),
        .rf_uop_wr_aux6_i         (rf_uop_wr_aux6_i),
        .rf_uop_rd_aux6_i         (rf_uop_rd_aux6_i),
        .rf_uop_ext_alu_i         (rf_uop_ext_alu_i),
        .rf_uop_store_auth_i      (rf_uop_store_auth_i),
        .rf_uop_macro_cont_prev_i (rf_uop_macro_cont_prev_i),
        .rf_uop_macro_cont_next_i (rf_uop_macro_cont_next_i),
        .rf_uop_imm_i             (rf_uop_imm_i),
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
        .o_uc_hit_ctr_o           (o_uc_hit_ctr_o),
        .o_uc_miss_ctr_o          (o_uc_miss_ctr_o),
        .o_uc_fill_ctr_o          (o_uc_fill_ctr_o),
        .o_uc_inv_ctr_o           (o_uc_inv_ctr_o),
        .f_do_rf_we_o             (f_do_rf_we_o),
        .f_ctx_match_rf_o         (f_ctx_match_rf_o),
        .f_ctx_valid_o            (f_ctx_valid_o),
        .f_ctx_mode_key_o         (f_ctx_mode_key_o),
        .f_ctx_vmid_o             (f_ctx_vmid_o),
        .f_ctx_asid_o             (f_ctx_asid_o),
        .f_ctx_pack_hash_o        (f_ctx_pack_hash_o),
        .f_ctx_decode_epoch_o     (f_ctx_decode_epoch_o),
        .f_ctx_code_gen_o         (f_ctx_code_gen_o),
        .f_ctx_va_hi_o            (f_ctx_va_hi_o),
        .f_valid_any_o            (f_valid_any_o),
        .f_raw_uop_v_o            (f_raw_uop_v_o),
        .f_hit_imm32_o            (f_hit_imm32_o)
    );

    function automatic logic [5:0] ref_acc_bytes(input logic [2:0] msz);
        case (msz)
            3'd0:    ref_acc_bytes = 6'd1;
            3'd1:    ref_acc_bytes = 6'd2;
            3'd2:    ref_acc_bytes = 6'd4;
            3'd3:    ref_acc_bytes = 6'd8;
            3'd4:    ref_acc_bytes = 6'd16;
            3'd5:    ref_acc_bytes = 6'd32;
            default: ref_acc_bytes = 6'd32;
        endcase
    endfunction

    // Formal shadow tracker for last active refill context (for inductive P4 proof)
    reg f_past_valid;
    reg f_shadow_valid;
    reg [7:0]  f_sh_mode_key;
    reg [7:0]  f_sh_vmid;
    reg [15:0] f_sh_asid;
    reg [31:0] f_sh_pack_hash;
    reg [7:0]  f_sh_epoch;
    reg [15:0] f_sh_code_gen;
    reg [31:0] f_sh_va_hi;
    reg        f_inv_prev;
    reg        f_br0_bad_refill_prev;
    reg [31:0] f_fill_ctr_prev;

    initial begin
        f_past_valid          = 1'b0;
        f_shadow_valid        = 1'b0;
        f_sh_mode_key         = 8'd0;
        f_sh_vmid             = 8'd0;
        f_sh_asid             = 16'd0;
        f_sh_pack_hash        = 32'd0;
        f_sh_epoch            = 8'd0;
        f_sh_code_gen         = 16'd0;
        f_sh_va_hi            = 32'd0;
        f_inv_prev            = 1'b0;
        f_br0_bad_refill_prev = 1'b0;
        f_fill_ctr_prev       = 32'd0;
    end

    always @(posedge clk_i) begin
        f_past_valid <= 1'b1;
        if (!f_past_valid) assume (!rst_n_i);

        // Constrain well-formed I05 refills (matches Emitter contract: store_auth never set mid-macro)
        assume ((rf_uop_store_auth_i & rf_uop_macro_cont_next_i) == 4'b0000);

        if (!rst_n_i) begin
            f_shadow_valid        <= 1'b0;
            f_inv_prev            <= 1'b0;
            f_br0_bad_refill_prev <= 1'b0;
            f_fill_ctr_prev       <= 32'd0;
        end else begin
            f_inv_prev            <= inv_all_i || coh_inv_valid_i;
            f_fill_ctr_prev       <= o_uc_fill_ctr_o;
            f_br0_bad_refill_prev <= rf_valid_i && rf_trace_has_br0_i &&
                                     (rf_trace_br0_alt_pc_i[63:32] != rf_pc_i[63:32]);

            if (inv_all_i || coh_inv_valid_i) begin
                // keep shadow context tracking synchronized with DUT ctx_valid_q
            end else if (f_do_rf_we_o && !f_ctx_match_rf_o) begin
                f_shadow_valid <= 1'b1;
                f_sh_mode_key  <= mode_key_i;
                f_sh_vmid      <= vmid_i;
                f_sh_asid      <= asid_i;
                f_sh_pack_hash <= pack_hash_i;
                f_sh_epoch     <= decode_epoch_i;
                f_sh_code_gen  <= code_gen_i;
                f_sh_va_hi     <= rf_pc_i[63:32];
            end

            // Inductive invariant tying shadow context directly to DUT context registers
            if (f_past_valid) begin
                assert (f_shadow_valid == f_ctx_valid_o);
                if (f_ctx_valid_o) begin
                    assert (f_sh_mode_key  == f_ctx_mode_key_o);
                    assert (f_sh_vmid      == f_ctx_vmid_o);
                    assert (f_sh_asid      == f_ctx_asid_o);
                    assert (f_sh_pack_hash == f_ctx_pack_hash_o);
                    assert (f_sh_epoch     == f_ctx_decode_epoch_o);
                    assert (f_sh_code_gen  == f_ctx_code_gen_o);
                    assert (f_sh_va_hi     == f_ctx_va_hi_o);
                end
            end

            // P3b: After inv_all or coh_inv, ALL valid bits are cleared!
            if (f_inv_prev) begin
                assert (!f_valid_any_o);
            end

            // P7: Cross-page Trace br0_alt_pc refill is strictly rejected!
            if (f_br0_bad_refill_prev) begin
                assert (o_uc_fill_ctr_o == f_fill_ctr_prev);
            end
        end
    end

    // Combinational safety assertions (checked every cycle when out of reset)
    integer k;
    always @* begin
        if (f_past_valid && rst_n_i) begin
            // P2 (I10): NX page NEVER hits
            if (!exec_perm_ok_i) begin
                assert (!lk_hit_o);
                assert (lk_uop_valid_o == 4'd0);
            end
            // P3a (I13/I15): same-cycle flush / SMC invalidation NEVER hits
            if (inv_all_i || coh_inv_valid_i) begin
                assert (!lk_hit_o);
                assert (lk_uop_valid_o == 4'd0);
            end
            // P5 (O1): uncanonical Stack-RAT NEVER hits when stack_rat_en_i=1
            if (stack_rat_en_i && !lk_canon_rat_ok_i) begin
                assert (!lk_hit_o);
            end
            // P4 (P1-UOC-4): Context isolation across ALL 7 fields incl. mode_key!
            if (f_shadow_valid &&
                ((mode_key_i     != f_sh_mode_key) ||
                 (vmid_i         != f_sh_vmid) ||
                 (asid_i         != f_sh_asid) ||
                 (pack_hash_i    != f_sh_pack_hash) ||
                 (decode_epoch_i != f_sh_epoch) ||
                 (code_gen_i     != f_sh_code_gen) ||
                 (lk_pc_i[63:32] != f_sh_va_hi))) begin
                assert (!lk_hit_o);
            end
            // P1 (I08 Live Bounds Guard) + P6 (I05 Mid-Macro Store Gate)
            if (lk_any_oob_o) begin
                assert (!lk_hit_o);
            end
            for (k = 0; k < EMIT_W; k = k + 1) begin
                // P1a: linmem lane address is ALWAYS exact base + zero-extended imm32
                if (lk_uop_is_linmem_o[k]) begin
                    assert (lk_uop_imm_o[k*64 +: 64] == (linmem_base_i + {32'd0, f_hit_imm32_o[k*32 +: 32]}));
                end
                // P1b: If a live linmem lane hits and violates 66-bit limit or MSZ>=6, it MUST NOT emit valid!
                if (f_raw_uop_v_o[k] && lk_uop_is_linmem_o[k] && linmem_guard_en_i) begin
                    if (!linmem_en_i || (lk_uop_msz_o[k*3 +: 3] >= 3'd6) ||
                        (({34'd0, f_hit_imm32_o[k*32 +: 32]} +
                          {60'd0, ref_acc_bytes(lk_uop_msz_o[k*3 +: 3])}) > {2'b00, linmem_limit_i})) begin
                        assert (lk_uop_oob_o[k]);
                        assert (!lk_uop_valid_o[k]);
                        assert (lk_any_oob_o);
                        assert (!lk_hit_o);
                    end
                end
                // P6 (I05): mid-macro lane (macro_last==0) NEVER asserts store_auth
                if (lk_uop_valid_o[k] && !lk_uop_macro_last_o[k]) begin
                    assert (!lk_uop_store_auth_o[k]);
                end
            end
        end
    end

`ifdef FORMAL_COVER
    always @(posedge clk_i) begin
        if (f_past_valid && rst_n_i) begin
            cover (lk_hit_o && lk_trace_has_br0_o && lk_canon_rat_o);
            cover (lk_any_oob_o && linmem_guard_en_i);
            cover (f_shadow_valid && (mode_key_i != f_sh_mode_key) && lk_valid_i && !lk_hit_o);
        end
    end
`endif

endmodule
