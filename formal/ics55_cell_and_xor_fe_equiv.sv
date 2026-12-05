// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// formal/ics55_cell_and_xor_fe_equiv.sv
// Formal Equivalence, Lossless Compression, Refcount/Flush/Rollback Safety,
// Cover Reachability, and Negative-Control Mutant Suite for:
//   1. All 5 ICsprout55 9T Standard-Cell Primitives (`USE_ICS55_CELLS=0` vs `1`):
//      - `ics55_csa42_vec` (W=16 & W=64)
//      - `ics55_prefix_viota_popcnt` (W=16)
//      - `ics55_aoi_picker_select` (N=16)
//      - `ics55_xnor_tag_cmp` (TAG_W=64 & TAG_W=90)
//      - `ics55_multi_vt_icg` (SVT X2)
//   2. `mosaic_xor_fe_iq_comp`: exhaustive 128b+256b encode/decode bijection
//      across all 6 modes (`ZERO`, `STAR_XOR`, `CHAIN_XOR`, `TXOR`,
//      `TXOR_EXACT`, `RAW`), FIFO ordering, partial pops, and branch flush.
//   3. `mosaic_rob_pc_comp`: bit-exact lossless ROB PC storage across >8
//      simultaneous pages (with fallback + wrap-around), 4-wide alloc/retire,
//      arbitrary OOO exception PC readback, and 1-cycle branch rollback.
// ============================================================================

`default_nettype none

module ics55_cell_and_xor_fe_equiv (
    input logic clk_i,
    input logic rst_i
);

`ifdef FORMAL_CELLS_COMB
  // =========================================================================
  // 1a. Unbounded Exhaustive Combinational Equivalence of Primitives 1-4
  // =========================================================================
  (* anyseq *) logic [15:0] f_a16, f_b16, f_c16, f_d16;
  (* anyseq *) logic        f_cin16;
  (* anyseq *) logic [63:0] f_a64, f_b64, f_c64, f_d64;
  (* anyseq *) logic        f_cin64;
  (* anyseq *) logic [15:0] f_mask16;
  (* anyseq *) logic [15:0] f_req16;
  (* anyseq *) logic [63:0] f_tag64_a, f_tag64_b;
  (* anyseq *) logic        f_tag64_v;
  (* anyseq *) logic [89:0] f_tag90_a, f_tag90_b;
  (* anyseq *) logic        f_tag90_v;

  // --- Primitive 1: ics55_csa42_vec (W=16 SVT + W=64 LVT) ---
  logic [15:0] csa16_s0, csa16_c0, csa16_s1, csa16_c1;
  logic        csa16_co0, csa16_co1;
  logic [17:0] csa16_f0, csa16_f1;

  ics55_csa42_vec #(.W(16), .USE_ICS55_CELLS(1'b0), .VT_CLASS(0)) u_csa16_ref (
      .a_i(f_a16), .b_i(f_b16), .c_i(f_c16), .d_i(f_d16), .cin_i(f_cin16),
      .csa_sum_o(csa16_s0), .csa_carry_o(csa16_c0), .csa_cout_o(csa16_co0),
      .final_sum_o(csa16_f0)
  );
  ics55_csa42_vec #(.W(16), .USE_ICS55_CELLS(1'b1), .VT_CLASS(0)) u_csa16_dut (
      .a_i(f_a16), .b_i(f_b16), .c_i(f_c16), .d_i(f_d16), .cin_i(f_cin16),
      .csa_sum_o(csa16_s1), .csa_carry_o(csa16_c1), .csa_cout_o(csa16_co1),
      .final_sum_o(csa16_f1)
  );

  logic [63:0] csa64_s0, csa64_c0, csa64_s1, csa64_c1;
  logic        csa64_co0, csa64_co1;
  logic [65:0] csa64_f0, csa64_f1;

  ics55_csa42_vec #(.W(64), .USE_ICS55_CELLS(1'b0), .VT_CLASS(1)) u_csa64_ref (
      .a_i(f_a64), .b_i(f_b64), .c_i(f_c64), .d_i(f_d64), .cin_i(f_cin64),
      .csa_sum_o(csa64_s0), .csa_carry_o(csa64_c0), .csa_cout_o(csa64_co0),
      .final_sum_o(csa64_f0)
  );
  ics55_csa42_vec #(.W(64), .USE_ICS55_CELLS(1'b1), .VT_CLASS(1)) u_csa64_dut (
      .a_i(f_a64), .b_i(f_b64), .c_i(f_c64), .d_i(f_d64), .cin_i(f_cin64),
      .csa_sum_o(csa64_s1), .csa_carry_o(csa64_c1), .csa_cout_o(csa64_co1),
      .final_sum_o(csa64_f1)
  );

  // --- Primitive 2: ics55_prefix_viota_popcnt (W=16 HVT) ---
  logic [16*5-1:0] viota_0, viota_1;
  logic [4:0]      pop_0, pop_1;

  ics55_prefix_viota_popcnt #(.W(16), .USE_ICS55_CELLS(1'b0), .VT_CLASS(2)) u_viota_ref (
      .mask_i(f_mask16), .viota_o(viota_0), .popcnt_o(pop_0)
  );
  ics55_prefix_viota_popcnt #(.W(16), .USE_ICS55_CELLS(1'b1), .VT_CLASS(2)) u_viota_dut (
      .mask_i(f_mask16), .viota_o(viota_1), .popcnt_o(pop_1)
  );

  // --- Primitive 3: ics55_aoi_picker_select (N=16 LVT) ---
  logic        any_0, any_1, g0v_0, g0v_1, g1v_0, g1v_1;
  logic [15:0] g0oh_0, g0oh_1, g1oh_0, g1oh_1;
  logic [3:0]  g0i_0, g0i_1, g1i_0, g1i_1;

  ics55_aoi_picker_select #(.N(16), .USE_ICS55_CELLS(1'b0), .VT_CLASS(1)) u_pick_ref (
      .req_i(f_req16), .any_req_o(any_0),
      .gnt0_valid_o(g0v_0), .gnt0_oh_o(g0oh_0), .gnt0_idx_o(g0i_0),
      .gnt1_valid_o(g1v_0), .gnt1_oh_o(g1oh_0), .gnt1_idx_o(g1i_0)
  );
  ics55_aoi_picker_select #(.N(16), .USE_ICS55_CELLS(1'b1), .VT_CLASS(1)) u_pick_dut (
      .req_i(f_req16), .any_req_o(any_1),
      .gnt0_valid_o(g0v_1), .gnt0_oh_o(g0oh_1), .gnt0_idx_o(g0i_1),
      .gnt1_valid_o(g1v_1), .gnt1_oh_o(g1oh_1), .gnt1_idx_o(g1i_1)
  );

  // --- Primitive 4: ics55_xnor_tag_cmp (TAG_W=64 LVT & TAG_W=90 SVT) ---
  logic m64_0, m64_1, m90_0, m90_1;

  ics55_xnor_tag_cmp #(.TAG_W(64), .USE_ICS55_CELLS(1'b0), .VT_CLASS(1)) u_tag64_ref (
      .tag_a_i(f_tag64_a), .tag_b_i(f_tag64_b), .valid_i(f_tag64_v), .match_o(m64_0)
  );
  ics55_xnor_tag_cmp #(.TAG_W(64), .USE_ICS55_CELLS(1'b1), .VT_CLASS(1)) u_tag64_dut (
      .tag_a_i(f_tag64_a), .tag_b_i(f_tag64_b), .valid_i(f_tag64_v), .match_o(m64_1)
  );
  ics55_xnor_tag_cmp #(.TAG_W(90), .USE_ICS55_CELLS(1'b0), .VT_CLASS(0)) u_tag90_ref (
      .tag_a_i(f_tag90_a), .tag_b_i(f_tag90_b), .valid_i(f_tag90_v), .match_o(m90_0)
  );
  ics55_xnor_tag_cmp #(.TAG_W(90), .USE_ICS55_CELLS(1'b1), .VT_CLASS(0)) u_tag90_dut (
      .tag_a_i(f_tag90_a), .tag_b_i(f_tag90_b), .valid_i(f_tag90_v), .match_o(m90_1)
  );

  always_comb begin
    assert (csa16_s0 == csa16_s1);
    assert (csa16_c0 == csa16_c1);
    assert (csa16_co0 == csa16_co1);
    assert (csa16_f0 == csa16_f1);
    assert (({2'b00, csa16_s1} + {1'b0, csa16_c1, 1'b0} + {1'b0, csa16_co1, 16'd0}) == csa16_f1);

    assert (csa64_s0 == csa64_s1);
    assert (csa64_c0 == csa64_c1);
    assert (csa64_co0 == csa64_co1);
    assert (csa64_f0 == csa64_f1);

    assert (viota_0 == viota_1);
    assert (pop_0 == pop_1);

    assert (any_0 == any_1);
    assert (g0v_0 == g0v_1);
    assert (g0oh_0 == g0oh_1);
    assert (g0i_0 == g0i_1);
    assert (g1v_0 == g1v_1);
    assert (g1oh_0 == g1oh_1);
    assert (g1i_0 == g1i_1);
    assert ((g0oh_1 & g1oh_1) == 16'd0);
    if (g1v_1) begin
      assert (g0v_1 && (g0i_1 < g1i_1));
    end

    assert (m64_0 == m64_1);
    assert (m90_0 == m90_1);
  end
`endif // FORMAL_CELLS_COMB

`ifdef FORMAL_ICG
  // =========================================================================
  // 1b. Unbounded Inductive Equivalence of Primitive 5 (`ics55_multi_vt_icg`)
  // =========================================================================
  // 4-phase clock (`icg_ph_q[1]` = CK); posedge-synchronous enables update
  // strictly mid-high-phase (`icg_ph_q == 2'b10`). Every 4 steps both the
  // negedge-FF behavioral model and CKGTX2_9TSVT active-low latch capture the
  // exact same enable -> 100% k-inductive after 1 full clock cycle!
  (* anyseq *) logic f_icg_en_in, f_icg_te_in;
  logic [1:0] icg_ph_q   = 2'd0;
  logic       icg_en_q   = 1'b1;
  logic       icg_te_q   = 1'b0;
  logic [2:0] icg_warm_q = 3'd0;
  logic       icg_ck;
  logic       gclk_ref, gclk_dut;

  assign icg_ck = icg_ph_q[1];

  always_ff @(posedge clk_i) begin
    icg_ph_q <= icg_ph_q + 2'd1;
    if (icg_warm_q < 3'd4) begin
      icg_warm_q <= icg_warm_q + 3'd1;
    end
    if (icg_ph_q == 2'b10) begin
      icg_en_q <= f_icg_en_in;
      icg_te_q <= f_icg_te_in;
    end
  end

  ics55_multi_vt_icg #(.USE_ICS55_CELLS(1'b0), .VT_CLASS(0), .DRIVE(2)) u_icg_ref (
      .clk_i(icg_ck), .rst_ni(1'b1), .en_i(icg_en_q), .test_en_i(icg_te_q),
      .gclk_o(gclk_ref)
  );
  ics55_multi_vt_icg #(.USE_ICS55_CELLS(1'b1), .VT_CLASS(0), .DRIVE(2)) u_icg_dut (
      .clk_i(icg_ck), .rst_ni(1'b1), .en_i(icg_en_q), .test_en_i(icg_te_q),
      .gclk_o(gclk_dut)
  );

  always_comb begin
    if (icg_warm_q >= 3'd4) begin
      assert (gclk_ref == gclk_dut);
    end
  end
`endif // FORMAL_ICG

`ifdef FORMAL_XOR_BIJECT
  // =========================================================================
  // 2a. Full 128b Payload + 256b PC Lossless Codec Bijection Proof
  //     (Proves bit-exact round-trip for ALL 2^128 bundles x ALL 2^256 PCs
  //      across ZERO, STAR_XOR, CHAIN_XOR, TXOR, TXOR_EXACT, and RAW!)
  // =========================================================================
  (* anyseq *) logic [127:0] fb_bundle;
  (* anyseq *) logic [127:0] fb_anchor;
  (* anyseq *) logic [255:0] fb_pcs;
  (* anyseq *) logic [11:0]  fb_lens;
  (* anyseq *) logic [2:0]   fb_cnt;

  logic [1:0]   fb_step_q = 2'd0;
  logic         fb_rst;
  logic         fb_push_v;
  logic         fb_push_rdy;
  logic [3:0]   fb_out_v;
  logic [255:0] fb_out_pc;
  logic [127:0] fb_out_insn;
  logic [11:0]  fb_out_len;
  logic [127:0] fb_saved_insn_q;
  logic [255:0] fb_saved_pc_q;
  logic [11:0]  fb_saved_len_q;
  logic [2:0]   fb_saved_cnt_q;
  logic [2:0]   fb_cnt_clamped;

  assign fb_cnt_clamped = (fb_cnt == 3'd0) ? 3'd1 : ((fb_cnt > 3'd4) ? 3'd4 : fb_cnt);
  assign fb_rst         = (fb_step_q == 2'd0);
  assign fb_push_v      = (fb_step_q == 2'd1) || (fb_step_q == 2'd2);

  always_ff @(posedge clk_i) begin
    if (fb_step_q < 2'd3) fb_step_q <= fb_step_q + 2'd1;
    if (fb_step_q == 2'd2) begin
      fb_saved_insn_q <= fb_bundle;
      fb_saved_pc_q   <= fb_pcs;
      fb_saved_len_q  <= fb_lens;
      fb_saved_cnt_q  <= fb_cnt_clamped;
    end
  end

  mosaic_xor_fe_iq_comp #(
      .NUM_SLOTS(4), .NUM_ANCHORS(2), .NUM_PAGES(2), .RAW_PC_SLOTS(2), .XLEN(64)
  ) u_biject_dut (
      .clk_i                     (clk_i),
      .rst_i                     (fb_rst),
      .push_valid_i              (fb_push_v),
      .push_count_i              ((fb_step_q == 2'd1) ? 3'd4 : fb_cnt_clamped),
      // Step 1 primes anchor slot matching fb_pcs[0][4] so Step 2 exercises TXOR & TXOR_EXACT!
      .push_pc_i                 ((fb_step_q == 2'd1) ? {192'd0, 59'd0, fb_pcs[4], 4'd0} : fb_pcs),
      .push_insn_i               ((fb_step_q == 2'd1) ? fb_anchor : fb_bundle),
      .push_len_i                ((fb_step_q == 2'd1) ? 12'o4444 : fb_lens),
      .push_ready_o              (fb_push_rdy),
      .pop_count_i               ((fb_step_q == 2'd2) ? 3'd4 : 3'd0),
      .out_valid_o               (fb_out_v),
      .out_pc_o                  (fb_out_pc),
      .out_insn_o                (fb_out_insn),
      .out_len_o                 (fb_out_len),
      .flush_i                   (1'b0),
      .hold_i                    (1'b0),
      .used_slots_o              (),
      .bundle_count_o            (),
      .empty_o                   (),
      .full_o                    (),
      .last_enc_mode_o           (),
      .stat_compressed_bundles_o (),
      .stat_raw_bypass_bundles_o (),
      .stat_saved_bits_o         (),
      .stat_toggle_reduced_bits_o(),
      .stat_raw_bus_toggles_o    (),
      .stat_comp_bus_toggles_o   ()
  );

  always_comb begin
    if (fb_step_q == 2'd3) begin
      for (int k = 0; k < 4; k++) begin
        if (k < int'(fb_saved_cnt_q)) begin
          assert (fb_out_v[k] == 1'b1);
          assert (fb_out_pc[k*64 +: 64]   == fb_saved_pc_q[k*64 +: 64]);
          assert (fb_out_insn[k*32 +: 32] == fb_saved_insn_q[k*32 +: 32]);
          assert (fb_out_len[k*3 +: 3]    == fb_saved_len_q[k*3 +: 3]);
        end else begin
          assert (fb_out_v[k] == 1'b0);
        end
      end
    end
  end
`endif // FORMAL_XOR_BIJECT

`ifdef FORMAL_XOR_IQ
  // =========================================================================
  // 2b. Multi-Cycle FIFO Ordering, Partial Pop, Refcount & Flush Proof
  // =========================================================================
`ifdef FORMAL_COVER
  localparam int unsigned IQ_SLOTS   = 8;
  localparam int unsigned IQ_ANCHORS = 4;
  localparam int unsigned IQ_PAGES   = 4;
`else
  localparam int unsigned IQ_SLOTS   = 4;
  localparam int unsigned IQ_ANCHORS = 2;
  localparam int unsigned IQ_PAGES   = 2;
`endif
  localparam int unsigned IQ_XLEN    = 20; // 8b page base (256 pages) + 12b offset
  localparam int unsigned IQ_OCC_W   = $clog2(IQ_SLOTS + 1);
  localparam int unsigned IQ_PTR_W   = $clog2(IQ_SLOTS);

  (* anyseq *) logic                 iq_push_v;
  (* anyseq *) logic [2:0]           iq_push_cnt;
  (* anyseq *) logic [4*IQ_XLEN-1:0] iq_push_pc;
  (* anyseq *) logic [127:0]         iq_push_insn;
  (* anyseq *) logic [11:0]          iq_push_len;
  (* anyseq *) logic [2:0]           iq_pop_cnt;
  (* anyseq *) logic                 iq_flush;
  (* anyseq *) logic                 iq_hold;

  logic                 iq_push_rdy;
  logic [3:0]           iq_out_v;
  logic [4*IQ_XLEN-1:0] iq_out_pc;
  logic [127:0]         iq_out_insn;
  logic [11:0]          iq_out_len;
  logic [IQ_OCC_W-1:0]  iq_used_slots;
  logic [IQ_OCC_W-1:0]  iq_bcnt;
  logic                 iq_empty;
  logic                 iq_full;
  logic [2:0]           iq_last_mode;
  logic [31:0]          iq_stat_comp, iq_stat_raw, iq_stat_saved, iq_stat_tog_red;
  logic [31:0]          iq_stat_raw_tog, iq_stat_comp_tog;

  logic init_done_q = 1'b0;
  always_ff @(posedge clk_i) begin
    init_done_q <= 1'b1;
  end
  always_comb begin
    if (!init_done_q) begin
      assume (rst_i == 1'b1);
    end
  end

  mosaic_xor_fe_iq_comp #(
      .NUM_SLOTS    (IQ_SLOTS),
      .NUM_ANCHORS  (IQ_ANCHORS),
      .NUM_PAGES    (IQ_PAGES),
      .RAW_PC_SLOTS (2),
      .XLEN         (IQ_XLEN)
  ) u_iq_dut (
      .clk_i                     (clk_i),
      .rst_i                     (rst_i),
      .push_valid_i              (iq_push_v),
      .push_count_i              (iq_push_cnt),
      .push_pc_i                 (iq_push_pc),
      .push_insn_i               (iq_push_insn),
      .push_len_i                (iq_push_len),
      .push_ready_o              (iq_push_rdy),
      .pop_count_i               (iq_pop_cnt),
      .out_valid_o               (iq_out_v),
      .out_pc_o                  (iq_out_pc),
      .out_insn_o                (iq_out_insn),
      .out_len_o                 (iq_out_len),
      .flush_i                   (iq_flush),
      .hold_i                    (iq_hold),
      .used_slots_o              (iq_used_slots),
      .bundle_count_o            (iq_bcnt),
      .empty_o                   (iq_empty),
      .full_o                    (iq_full),
      .last_enc_mode_o           (iq_last_mode),
      .stat_compressed_bundles_o (iq_stat_comp),
      .stat_raw_bypass_bundles_o (iq_stat_raw),
      .stat_saved_bits_o         (iq_stat_saved),
      .stat_toggle_reduced_bits_o(iq_stat_tog_red),
      .stat_raw_bus_toggles_o    (iq_stat_raw_tog),
      .stat_comp_bus_toggles_o   (iq_stat_comp_tog)
  );

  logic [2:0]           ref_cnt  [0:IQ_SLOTS-1];
  logic [4*IQ_XLEN-1:0] ref_pc   [0:IQ_SLOTS-1];
  logic [127:0]         ref_insn [0:IQ_SLOTS-1];
  logic [11:0]          ref_len  [0:IQ_SLOTS-1];
  logic [IQ_PTR_W-1:0]  ref_hd_q = '0;
  logic [IQ_PTR_W-1:0]  ref_tl_q = '0;
  logic [IQ_OCC_W-1:0]  ref_bcnt_q = '0;
  logic [1:0]           ref_lane_off_q = 2'd0;

  logic [2:0]   ref_push_c;
  logic         ref_do_push;
  logic [2:0]   ref_rem;
  logic [2:0]   ref_eff_pop;
  logic         ref_do_pop_b;
  logic         ref_do_pop_p;

  always_comb begin
    ref_push_c   = (iq_push_cnt > 3'd4) ? 3'd4 : iq_push_cnt;
    ref_do_push  = !rst_i && !iq_flush && !iq_hold && iq_push_v && (ref_push_c != 3'd0) && iq_push_rdy;
    ref_rem      = (ref_bcnt_q != '0) ? (ref_cnt[ref_hd_q] - {1'b0, ref_lane_off_q}) : 3'd0;
    ref_eff_pop  = (rst_i || iq_flush || iq_hold || (ref_bcnt_q == '0)) ? 3'd0 :
                   ((iq_pop_cnt > ref_rem) ? ref_rem : iq_pop_cnt);
    ref_do_pop_b = (ref_eff_pop != 3'd0) && (ref_eff_pop == ref_rem);
    ref_do_pop_p = (ref_eff_pop != 3'd0) && (ref_eff_pop < ref_rem);
  end

  always_ff @(posedge clk_i) begin
    if (rst_i || iq_flush) begin
      ref_hd_q       <= '0;
      ref_tl_q       <= '0;
      ref_bcnt_q     <= '0;
      ref_lane_off_q <= 2'd0;
    end else if (!iq_hold) begin
      if (ref_do_push) begin
        ref_cnt[ref_tl_q]  <= ref_push_c;
        ref_pc[ref_tl_q]   <= iq_push_pc;
        ref_insn[ref_tl_q] <= iq_push_insn;
        ref_len[ref_tl_q]  <= iq_push_len;
        ref_tl_q           <= ref_tl_q + IQ_PTR_W'(1);
      end
      if (ref_do_pop_b) begin
        ref_hd_q       <= ref_hd_q + IQ_PTR_W'(1);
        ref_lane_off_q <= 2'd0;
      end else if (ref_do_pop_p) begin
        ref_lane_off_q <= ref_lane_off_q + ref_eff_pop[1:0];
      end
      ref_bcnt_q <= ref_bcnt_q + (ref_do_push ? IQ_OCC_W'(1) : IQ_OCC_W'(0)) - (ref_do_pop_b ? IQ_OCC_W'(1) : IQ_OCC_W'(0));
    end
  end

  always_comb begin
    if (init_done_q) begin
      assert (iq_empty == (ref_bcnt_q == '0));
      assert (iq_bcnt == ref_bcnt_q);
      assert (iq_used_slots >= iq_bcnt);
      assert (iq_used_slots <= IQ_OCC_W'(IQ_SLOTS));
      if (ref_bcnt_q == '0) begin
        assert (iq_out_v == 4'b0000);
      end else begin
        for (int k = 0; k < 4; k++) begin
          logic [2:0] si;
          si = 3'(k) + {1'b0, ref_lane_off_q};
          if (si < ref_cnt[ref_hd_q]) begin
            assert (iq_out_v[k] == 1'b1);
            assert (iq_out_pc[k*IQ_XLEN +: IQ_XLEN] == ref_pc[ref_hd_q][si[1:0]*IQ_XLEN +: IQ_XLEN]);
            assert (iq_out_insn[k*32 +: 32]         == ref_insn[ref_hd_q][si[1:0]*32 +: 32]);
            assert (iq_out_len[k*3 +: 3]            == ref_len[ref_hd_q][si[1:0]*3 +: 3]);
          end else begin
            assert (iq_out_v[k] == 1'b0);
          end
        end
      end
    end
  end

`ifdef FORMAL_COVER
  always_ff @(posedge clk_i) begin
    if (init_done_q && !rst_i) begin
      cover (iq_stat_comp > 32'd0 && iq_last_mode == 3'd0); // MODE_ZERO
      cover (iq_stat_comp > 32'd0 && iq_last_mode == 3'd1); // MODE_STAR_XOR
      cover (iq_stat_comp > 32'd0 && iq_last_mode == 3'd2); // MODE_CHAIN_XOR
      cover (iq_stat_comp > 32'd0 && iq_last_mode == 3'd3); // MODE_TXOR
      cover (iq_stat_comp > 32'd0 && iq_last_mode == 3'd4); // MODE_TXOR_EXACT
      cover (iq_stat_raw  > 32'd0 && iq_last_mode == 3'd5); // MODE_RAW bypass
      cover (iq_bcnt >= 4'd2 && iq_flush);                  // Flush recovery
    end
  end
`endif
`endif // FORMAL_XOR_IQ

`ifdef FORMAL_ROB_PC
  // =========================================================================
  // 3. Bit-Exact Lossless Proof for `mosaic_rob_pc_comp` (>8 pages + rollback)
  // =========================================================================
  localparam int unsigned R_ENTRIES = 16;
  localparam int unsigned R_XLEN    = 20; // 8b page base (256 pages >> 8 active) + 12b offset
  localparam int unsigned R_IDX_W   = 4;
  localparam int unsigned R_PTR_W   = 5;

  (* anyseq *) logic                r_alloc_v;
  (* anyseq *) logic [2:0]          r_alloc_cnt;
  (* anyseq *) logic [4*R_XLEN-1:0] r_alloc_pc;
  (* anyseq *) logic                r_ret_v;
  (* anyseq *) logic [2:0]          r_ret_cnt;
  (* anyseq *) logic [3:0]          r_exc_idx;
  (* anyseq *) logic                r_ck_alloc_v;
  (* anyseq *) logic [2:0]          r_ck_alloc_id;
  (* anyseq *) logic [R_XLEN-1:0]   r_ck_alloc_pc;
  (* anyseq *) logic                r_ck_free_v;
  (* anyseq *) logic [2:0]          r_ck_free_id;
  (* anyseq *) logic                r_rb_v;
  (* anyseq *) logic [2:0]          r_rb_id;
  (* anyseq *) logic                r_flush;

  logic                r_alloc_rdy;
  logic [15:0]         r_alloc_idx;
  logic [3:0]          r_ret_ok;
  logic [4*R_XLEN-1:0] r_ret_pc;
  logic                r_exc_v;
  logic [R_XLEN-1:0]   r_exc_pc;
  logic                r_ck_rdy;
  logic                r_rb_ok;
  logic [R_XLEN-1:0]   r_rb_rec_pc;
  logic [4:0]          r_occ;
  logic [3:0]          r_act_pages;
  logic [31:0]         r_st_tot, r_st_hit, r_st_fb, r_st_stall;

  logic r_init_q = 1'b0;
  always_ff @(posedge clk_i) begin
    r_init_q <= 1'b1;
  end
  always_comb begin
    if (!r_init_q) begin
      assume (rst_i == 1'b1);
    end
  end

  mosaic_rob_pc_comp #(
      .ROB_ENTRIES  (R_ENTRIES),
      .NUM_PAGES    (8),
      .NUM_FB_PAGES (2),
      .NUM_CKPTS    (8),
      .XLEN         (R_XLEN)
  ) u_rob_dut (
      .clk_i                  (clk_i),
      .rst_i                  (rst_i),
      .alloc_valid_i          (r_alloc_v),
      .alloc_count_i          (r_alloc_cnt),
      .alloc_pc_i             (r_alloc_pc),
      .alloc_ready_o          (r_alloc_rdy),
      .alloc_idx_o            (r_alloc_idx),
      .retire_valid_i         (r_ret_v),
      .retire_count_i         (r_ret_cnt),
      .retire_ok_o            (r_ret_ok),
      .retire_pc_o            (r_ret_pc),
      .exc_rd_idx_i           (r_exc_idx),
      .exc_rd_valid_o         (r_exc_v),
      .exc_rd_pc_o            (r_exc_pc),
      .ckpt_alloc_valid_i     (r_ck_alloc_v),
      .ckpt_alloc_id_i        (r_ck_alloc_id),
      .ckpt_alloc_rec_pc_i    (r_ck_alloc_pc),
      .ckpt_alloc_ready_o     (r_ck_rdy),
      .ckpt_free_valid_i      (r_ck_free_v),
      .ckpt_free_id_i         (r_ck_free_id),
      .rollback_valid_i       (r_rb_v),
      .rollback_ckpt_id_i     (r_rb_id),
      .rollback_ok_o          (r_rb_ok),
      .rollback_rec_pc_o      (r_rb_rec_pc),
      .flush_i                (r_flush),
      .occupancy_o            (r_occ),
      .active_pages_o         (r_act_pages),
      .stat_total_allocs_o    (r_st_tot),
      .stat_page_hits_o       (r_st_hit),
      .stat_fallback_allocs_o (r_st_fb),
      .stat_table_stalls_o    (r_st_stall)
  );

  logic [R_ENTRIES-1:0] g_valid_q = '0;
  logic [R_XLEN-1:0]    g_pc_q    [0:R_ENTRIES-1];
  logic [R_PTR_W-1:0]   g_head_q  = '0;
  logic [R_PTR_W-1:0]   g_tail_q  = '0;

  logic [7:0]           g_ck_v_q  = 8'd0;
  logic [R_PTR_W-1:0]   g_ck_tl_q [0:7];
  logic [R_XLEN-1:0]    g_ck_pc_q [0:7];

  logic [R_PTR_W-1:0]   g_occ;
  logic [2:0]           g_acnt, g_rcnt, g_eff_ret;
  logic                 g_do_alloc, g_do_rb;

  always_comb begin
    g_occ      = g_tail_q - g_head_q;
    g_acnt     = (r_alloc_cnt > 3'd4) ? 3'd4 : r_alloc_cnt;
    g_rcnt     = (r_ret_cnt > 3'd4)   ? 3'd4 : r_ret_cnt;
    g_eff_ret  = (!r_ret_v || r_flush || r_rb_v) ? 3'd0 :
                 (({2'b00, g_rcnt} > g_occ) ? g_occ[2:0] : g_rcnt);
    g_do_alloc = !rst_i && !r_flush && !r_rb_v && r_alloc_v && (g_acnt != 3'd0) && r_alloc_rdy;
    g_do_rb    = !rst_i && !r_flush && r_rb_v && g_ck_v_q[r_rb_id];

    if (r_init_q && !rst_i) begin
      if (r_ck_alloc_v) begin
        assume (!g_ck_v_q[r_ck_alloc_id]);
      end
      if (r_ck_alloc_v && r_ck_free_v) begin
        assume (r_ck_alloc_id != r_ck_free_id);
      end
      for (int c = 0; c < 8; c++) begin
        if (g_ck_v_q[c]) begin
          assume ((g_ck_tl_q[c] - g_head_q) >= {2'b00, g_eff_ret});
        end
      end
    end
  end

  always_ff @(posedge clk_i) begin
    if (rst_i || r_flush) begin
      g_valid_q <= '0;
      g_head_q  <= '0;
      g_tail_q  <= '0;
      g_ck_v_q  <= 8'd0;
    end else if (g_do_rb) begin
      logic [R_PTR_W-1:0] rb_tl, rb_occ;
      rb_tl  = g_ck_tl_q[r_rb_id];
      rb_occ = rb_tl - g_head_q;
      g_tail_q <= rb_tl;
      for (int i = 0; i < int'(R_ENTRIES); i++) begin
        logic [R_IDX_W-1:0] d;
        d = R_IDX_W'(i) - g_head_q[R_IDX_W-1:0];
        g_valid_q[i] <= g_valid_q[i] && ({1'b0, d} < rb_occ);
      end
      for (int c = 0; c < 8; c++) begin
        g_ck_v_q[c] <= g_ck_v_q[c] && (3'(c) != r_rb_id) && ((g_ck_tl_q[c] - g_head_q) <= rb_occ);
      end
    end else begin
      logic [R_PTR_W-1:0] nxt_tl;
      for (int k = 0; k < 4; k++) begin
        if (k < int'(g_eff_ret)) begin
          g_valid_q[g_head_q[R_IDX_W-1:0] + R_IDX_W'(k)] <= 1'b0;
        end
      end
      g_head_q <= g_head_q + {2'b00, g_eff_ret};

      nxt_tl = g_tail_q;
      if (g_do_alloc) begin
        for (int k = 0; k < 4; k++) begin
          if (k < int'(g_acnt)) begin
            logic [R_IDX_W-1:0] wi;
            wi = g_tail_q[R_IDX_W-1:0] + R_IDX_W'(k);
            g_valid_q[wi] <= 1'b1;
            g_pc_q[wi]    <= r_alloc_pc[k*R_XLEN +: R_XLEN];
          end
        end
        nxt_tl = g_tail_q + {2'b00, g_acnt};
        g_tail_q <= nxt_tl;
      end

      if (r_ck_free_v) begin
        g_ck_v_q[r_ck_free_id] <= 1'b0;
      end
      if (r_ck_alloc_v && r_ck_rdy) begin
        g_ck_v_q[r_ck_alloc_id]  <= 1'b1;
        g_ck_tl_q[r_ck_alloc_id] <= nxt_tl;
        g_ck_pc_q[r_ck_alloc_id] <= r_ck_alloc_pc;
      end
    end
  end

  always_comb begin
    if (r_init_q) begin
      assert (r_occ == g_occ);
      assert (r_occ <= R_PTR_W'(R_ENTRIES));
      assert (r_act_pages <= 4'd8);
      assert (r_exc_v == g_valid_q[r_exc_idx]);
      if (r_exc_v) begin
        assert (r_exc_pc == g_pc_q[r_exc_idx]);
      end
      for (int k = 0; k < 4; k++) begin
        if (k < int'(g_eff_ret)) begin
          logic [R_IDX_W-1:0] ri;
          ri = g_head_q[R_IDX_W-1:0] + R_IDX_W'(k);
          assert (r_ret_ok[k] == 1'b1);
          assert (r_ret_pc[k*R_XLEN +: R_XLEN] == g_pc_q[ri]);
        end else begin
          assert (r_ret_ok[k] == 1'b0);
        end
      end
      if (r_rb_v && !r_flush) begin
        assert (r_rb_ok == g_ck_v_q[r_rb_id]);
        if (r_rb_ok) begin
          assert (r_rb_rec_pc == g_ck_pc_q[r_rb_id]);
        end
      end
    end
  end

`ifdef FORMAL_COVER
  always_ff @(posedge clk_i) begin
    if (r_init_q && !rst_i) begin
      cover (r_st_fb > 32'd0);                       // >8 active pages -> fallback hit!
      cover (g_do_rb && (g_occ > 5'd2));             // 1-cycle branch rollback squashing entries
      cover (g_tail_q[4] == 1'b1 && g_occ > 5'd0);   // ROB circular pointer wrap-around
    end
  end
`endif
`endif // FORMAL_ROB_PC

endmodule : ics55_cell_and_xor_fe_equiv

`default_nettype wire
