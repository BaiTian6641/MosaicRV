// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 v2.7.1 -- SymbiYosys Formal Proof Harness for Zero-Extra-SRAM
// Selective 64B-Cacheline UOC SMC Scrub (`formal/w4_v271_uoc_selective_scrub_harness.sv`)
// ============================================================================
// Proves (BMC + Unbounded k-Induction + Cover + Killed Negative-Control Mutant):
//   P1 (Selective Exact Clear + Straddle + CL63->CL0 Wrap):
//      After selective 64B-CL scrub completes across all 4 ways & all sets,
//      EVERY previously-valid entry matching `cl == cl0`, `cl == cl1` (when
//      `has_cl1`), OR `spans_next_cl && ((cl + 1) mod 64 == cl0/cl1)` (incl.
//      CL 63 -> CL 0 page-boundary wrap!) is strictly invalidated (`valid==0`).
//   P2 (Zero Spurious Over-Invalidation):
//      Every previously-valid entry NOT matching `cl0`/`cl1` (nor straddling
//      into them) remains strictly valid (`valid==1`) after selective scrub!
//   P3 (Race-Free Full Wipe Fallback):
//      `inv_all_i`, `coh_inv_all_i`, OR a nested `coh_inv_valid_i` arriving
//      while `uoc_scrub_busy_o == 1` immediately clears ALL valid entries in
//      1 cycle and deasserts `uoc_scrub_busy_o`.
//   P4 (No Hit / No Refill During Active Scrub, SYNC_UOC_RD=1):
//      While `uoc_scrub_busy_o == 1`, both `lk_hit_o == 0` and `f_do_rf_we == 0`.
//   P5 (Bounded Termination, Inductive):
//      `uoc_scrub_busy_o` NEVER remains asserted for more than `SETS` cycles
//      (strictly deadlock-free).
//   Negative Mutant Control:
//      `mutant_skip_spans_next_cl` (`-DMOSAIC_UOC_MUTANT_SKIP_SPANS_NEXT_CL`)
//      MUST FAIL (KILLED)!
// ============================================================================

`default_nettype none

module w4_v271_uoc_selective_scrub_harness (
    input logic        clk_i,
    input logic        rst_n_i,

    input logic        en_i,
    input logic        exec_perm_ok_i,
    input logic        inv_all_i,
    input logic        coh_inv_valid_i,
    input logic [63:0] coh_inv_pc_i,
    input logic        coh_inv_all_i,
    input logic        coh_inv_has_cl1_i,
    input logic [5:0]  coh_inv_cl1_i,

    input logic        lk_valid_i,
    input logic [63:0] lk_pc_i,
    input logic        rf_valid_i,
    input logic [63:0] rf_pc_i,
    input logic [6:0]  rf_guest_bytes_i
);
    localparam int unsigned ENTRIES = 16;
    localparam int unsigned WAYS    = 4;
    localparam int unsigned EMIT_W  = 4;
    localparam int unsigned SETS    = ENTRIES / WAYS; // 4 (4-cycle full scrub sweep)

    wire                lk_hit_o;
    wire                uoc_scrub_busy_o;
    wire                f_do_rf_we;
    wire [1:0]          f_rf_way;
    wire [ENTRIES-1:0]  f_valid_vec;

    // Keep context fixed so BMC/prove focuses directly on selective scrub & straddle logic
    localparam logic [7:0]  K_MODE   = 8'hA5;
    localparam logic [7:0]  K_VMID   = 8'h01;
    localparam logic [15:0] K_ASID   = 16'h0001;
    localparam logic [31:0] K_PHASH  = 32'h12345678;
    localparam logic [7:0]  K_EPOCH  = 8'h02;
    localparam logic [15:0] K_CGEN   = 16'h0003;

    mosaic_chimera_uop_cache #(
        .ENTRIES             (ENTRIES),
        .WAYS                (WAYS),
        .EMIT_W              (EMIT_W),
        .CALL_DEPTH          (2),
        .FRAME_WIN           (1),
        .SKEWED_XOR_WAYS     (1'b1),
        .SYNC_UOC_RD         (1'b1),
        .CALL_STACK_EN       (1'b0),
        .COLD_SHADOW_BANK_EN (1'b0)
    ) u_uoc (
        .clk_i                     (clk_i),
        .rst_n_i                   (rst_n_i),
        .en_i                      (en_i),
        .stack_rat_en_i            (1'b0),
        .exec_perm_ok_i            (exec_perm_ok_i),
        .linmem_guard_en_i         (1'b0),
        .mode_key_i                (K_MODE),
        .vmid_i                    (K_VMID),
        .asid_i                    (K_ASID),
        .pack_hash_i               (K_PHASH),
        .decode_epoch_i            (K_EPOCH),
        .code_gen_i                (K_CGEN),
        .ztso_en_i                 (1'b0),
        .linmem_en_i               (1'b0),
        .linmem_base_i             (64'd0),
        .linmem_limit_i            (64'd0),
        .inv_all_i                 (inv_all_i),
        .coh_inv_valid_i           (coh_inv_valid_i),
        .coh_inv_pc_i              (coh_inv_pc_i),
        .coh_inv_all_i             (coh_inv_all_i),
        .coh_inv_has_cl1_i         (coh_inv_has_cl1_i),
        .coh_inv_cl1_i             (coh_inv_cl1_i),
        .uoc_scrub_busy_o          (uoc_scrub_busy_o),
        .lk_valid_i                (lk_valid_i),
        .lk_pc_i                   ({32'd0, lk_pc_i[31:0]}),
        .lk_sp_i                   (5'd0),
        .lk_canon_rat_ok_i         (1'b1),
        .uoc_way_lock_mask_i       (4'b0000),
        .lk_hold_i                 (1'b0),
        .lk_hit_o                  (lk_hit_o),
        .lk_uop_valid_o            (),
        .lk_uop_cls_o              (),
        .lk_uop_dom_o              (),
        .lk_uop_rd_o               (),
        .lk_uop_rs1_o              (),
        .lk_uop_rs2_o              (),
        .lk_uop_rs3_o              (),
        .lk_uop_op_o               (),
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
        .lk_guest_bytes_o          (),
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
        .lk_raw_tag_hit_o          (),
        .rf_valid_i                (rf_valid_i),
        .rf_pc_i                   ({32'd0, rf_pc_i[31:0]}),
        .rf_sp_entry_i             (5'd0),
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
        .rf_uop_valid_i            (4'b0001),
        .rf_uop_cls_i              (12'd0),
        .rf_uop_dom_i              (8'd0),
        .rf_uop_rd_i               (24'd0),
        .rf_uop_rs1_i              (24'd0),
        .rf_uop_rs2_i              (24'd0),
        .rf_uop_rs3_i              (24'd0),
        .rf_uop_op_i               (24'd1),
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
        .o_uc_fill_ctr_o           (),
        .o_uc_inv_ctr_o            (),
        .f_do_rf_we_o              (f_do_rf_we),
        .f_ctx_match_rf_o          (),
        .f_ctx_valid_o             (),
        .f_ctx_mode_key_o          (),
        .f_ctx_vmid_o              (),
        .f_ctx_asid_o              (),
        .f_ctx_pack_hash_o         (),
        .f_ctx_decode_epoch_o      (),
        .f_ctx_code_gen_o          (),
        .f_ctx_va_hi_o             (),
        .f_valid_any_o             (),
        .f_raw_uop_v_o             (),
        .f_hit_imm32_o             (),
        .f_rf_way_o                (f_rf_way),
        .f_tag_sram_re_o           (),
        .f_valid_vec_o             (f_valid_vec)
    );

    // Exact skewed set hash for ENTRIES=16, WAYS=4 (SETS=4, SET_W=2)
    function automatic logic [1:0] calc_set(input logic [31:0] pc32, input logic [1:0] way);
        logic [1:0] base_v, skew_v;
        base_v = pc32[1:0] ^ pc32[3:2];
        case (way)
            2'd1:    skew_v = pc32[5:4];
            2'd2:    skew_v = pc32[7:6];
            2'd3:    skew_v = pc32[9:8];
            default: skew_v = 2'd0;
        endcase
        calc_set = base_v ^ skew_v;
    endfunction

    function automatic logic cl_matches(
        input logic [5:0] cl,
        input logic       spans,
        input logic [5:0] cl0,
        input logic       has_cl1,
        input logic [5:0] cl1
    );
        logic [5:0] cl_p1;
        logic       m0, m1;
        cl_p1 = cl + 6'd1;
        m0    = (cl == cl0) || (spans && (cl_p1 == cl0));
        m1    = has_cl1 && ((cl == cl1) || (spans && (cl_p1 == cl1)));
        cl_matches = m0 || m1;
    endfunction

    logic f_past_valid;
    logic f_past2_valid;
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
        end
    end

    // Bounded-termination inductive counter (for prove & BMC)
    logic [2:0] f_busy_run_q;
    always_ff @(posedge clk_i) begin
        if (!rst_n_i || !uoc_scrub_busy_o) begin
            f_busy_run_q <= 3'd0;
        end else if (f_busy_run_q != 3'd7) begin
            f_busy_run_q <= f_busy_run_q + 3'd1;
        end
    end

`ifndef FORMAL_PROVE
    // Full transparent golden reference model for BMC, Cover & Mutant Kill
    logic [ENTRIES-1:0] g_valid_q;
    logic [5:0]         g_cl_q    [0:ENTRIES-1];
    logic               g_spans_q [0:ENTRIES-1];

    logic               g_scrub_act_q;
    logic [1:0]         g_scrub_set_q;
    logic [5:0]         g_cl0_q;
    logic               g_has_cl1_q;
    logic [5:0]         g_cl1_q;
    logic [ENTRIES-1:0] g_pre_valid_q;
    logic               g_just_finished_q;
    logic               g_nested_hit_q;

    wire [3:0] rf_slot_g = {f_rf_way, calc_set(rf_pc_i[31:0], f_rf_way)};
    wire       rf_spans_g = (({2'b00, rf_pc_i[5:0]} + {1'b0, rf_guest_bytes_i}) > 8'd64);

    always_ff @(posedge clk_i) begin
        if (!rst_n_i) begin
            g_valid_q         <= 16'd0;
            g_scrub_act_q     <= 1'b0;
            g_scrub_set_q     <= 2'd0;
            g_cl0_q           <= 6'd0;
            g_has_cl1_q       <= 1'b0;
            g_cl1_q           <= 6'd0;
            g_pre_valid_q     <= 16'd0;
            g_just_finished_q <= 1'b0;
            g_nested_hit_q    <= 1'b0;
            for (int unsigned i = 0; i < ENTRIES; i = i + 1) begin
                g_cl_q[i]    <= 6'd0;
                g_spans_q[i] <= 1'b0;
            end
        end else begin
            g_just_finished_q <= 1'b0;
            g_nested_hit_q    <= 1'b0;
            if (inv_all_i || (coh_inv_valid_i && (coh_inv_all_i || g_scrub_act_q))) begin
                g_nested_hit_q <= !inv_all_i && coh_inv_valid_i && !coh_inv_all_i && g_scrub_act_q;
                g_valid_q      <= 16'd0;
                g_scrub_act_q  <= 1'b0;
            end else if (coh_inv_valid_i && !coh_inv_all_i && !g_scrub_act_q) begin
                if (|g_valid_q) begin
                    g_scrub_act_q <= 1'b1;
                    g_scrub_set_q <= 2'd0;
                    g_cl0_q       <= coh_inv_pc_i[11:6];
                    g_has_cl1_q   <= coh_inv_has_cl1_i;
                    g_cl1_q       <= coh_inv_cl1_i;
                    g_pre_valid_q <= g_valid_q;
                end
            end else if (g_scrub_act_q) begin
                for (int unsigned w = 0; w < WAYS; w = w + 1) begin
                    if (cl_matches(g_cl_q[{w[1:0], g_scrub_set_q}],
                                   g_spans_q[{w[1:0], g_scrub_set_q}],
                                   g_cl0_q, g_has_cl1_q, g_cl1_q)) begin
                        g_valid_q[{w[1:0], g_scrub_set_q}] <= 1'b0;
                    end
                end
                if (g_scrub_set_q == 2'd3) begin
                    g_scrub_act_q     <= 1'b0;
                    g_just_finished_q <= 1'b1;
                end else begin
                    g_scrub_set_q <= g_scrub_set_q + 2'd1;
                end
            end else if (f_do_rf_we) begin
                g_valid_q[rf_slot_g] <= 1'b1;
                g_cl_q[rf_slot_g]    <= rf_pc_i[11:6];
                g_spans_q[rf_slot_g] <= rf_spans_g;
            end
        end
    end
`endif

    always @(posedge clk_i) begin
        if (f_past_valid && rst_n_i) begin
            // -----------------------------------------------------------------
            // P4 (Inductive): Zero hit & zero refill whenever scrub is active
            // -----------------------------------------------------------------
            if (uoc_scrub_busy_o) begin
                assert(!lk_hit_o);
                assert(!f_do_rf_we);
            end

            // -----------------------------------------------------------------
            // P3 (Inductive): inv_all, coh_inv_all, or nested SMC clears ALL
            //                 entries in 1 cycle and deasserts uoc_scrub_busy_o
            // -----------------------------------------------------------------
            if (f_past2_valid && $past(rst_n_i) &&
                ($past(inv_all_i) ||
                 ($past(coh_inv_valid_i) && ($past(coh_inv_all_i) || $past(uoc_scrub_busy_o))))) begin
                assert(f_valid_vec == 16'd0);
                assert(!uoc_scrub_busy_o);
            end

            // -----------------------------------------------------------------
            // P5 (Inductive): Scrub busy run length strictly <= SETS (4 cycles)
            // -----------------------------------------------------------------
            assert(f_busy_run_q <= 3'd4);

`ifndef FORMAL_PROVE
            // -----------------------------------------------------------------
            // P1 + P2 (Full Golden-Reference Equivalence across all 16 slots):
            //   - Exact cycle-by-cycle valid_q & uoc_scrub_busy_o equality!
            //   - Upon selective scrub completion: EVERY matching/straddling
            //     slot (incl. CL 63 -> CL 0 wrap) is 0, and EVERY non-matching
            //     previously-valid slot is preserved as 1!
            // -----------------------------------------------------------------
            assert(uoc_scrub_busy_o == g_scrub_act_q);
            assert(f_valid_vec == g_valid_q);

            if (g_just_finished_q) begin
                for (int unsigned i = 0; i < ENTRIES; i = i + 1) begin
                    if (g_pre_valid_q[i]) begin
                        if (cl_matches(g_cl_q[i], g_spans_q[i], g_cl0_q, g_has_cl1_q, g_cl1_q)) begin
                            assert(!f_valid_vec[i]);
                        end else begin
                            assert(f_valid_vec[i]);
                        end
                    end
                end
            end
`endif

`ifdef FORMAL_COVER
            // C1: Selective scrub clears a CL 63 -> CL 0 straddling entry while
            //     preserving at least one unrelated valid entry!
            cover(g_just_finished_q && !g_has_cl1_q && (g_cl0_q == 6'd0) &&
                  (|f_valid_vec) &&
                  ((g_pre_valid_q[0]  && (g_cl_q[0]  == 6'd63) && g_spans_q[0]  && !f_valid_vec[0]) ||
                   (g_pre_valid_q[4]  && (g_cl_q[4]  == 6'd63) && g_spans_q[4]  && !f_valid_vec[4]) ||
                   (g_pre_valid_q[8]  && (g_cl_q[8]  == 6'd63) && g_spans_q[8]  && !f_valid_vec[8]) ||
                   (g_pre_valid_q[12] && (g_cl_q[12] == 6'd63) && g_spans_q[12] && !f_valid_vec[12])));

            // C2: Dual-CL selective scrub (has_cl1=1) clears matching entries and preserves others!
            cover(g_just_finished_q && g_has_cl1_q && (g_cl0_q != g_cl1_q) &&
                  (|f_valid_vec) && ((g_pre_valid_q & ~f_valid_vec) != 16'd0));

            // C3: Nested selective SMC arriving while scrub is active immediately wipes all!
            cover(g_nested_hit_q && (f_valid_vec == 16'd0) && !uoc_scrub_busy_o);
`endif
        end
    end

endmodule

`default_nettype wire
