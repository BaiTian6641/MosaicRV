// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// formal/wcb_coherence_ordering_harness.sv -- Wave 26 Track B Formal Proof
//
// Proves byte-exact refinement, unique-line invariant, zero stale forwarding,
// and strict coherence/ordering properties for `rtl/core/lsu_cache/mosaic_wcb.sv` under
// BMC, unbounded k-induction (`prove`), reachability (`cover`), and 5 compile-
// time RTL negative-control mutants:
//   - MOSAIC_WCB_MUTANT_DROP_OLD_BYTE
//   - MOSAIC_WCB_MUTANT_STALE_FWD
//   - MOSAIC_WCB_MUTANT_COALESCE_NC_IO
//   - MOSAIC_WCB_MUTANT_IGNORE_EXT_SNOOP
//   - MOSAIC_WCB_MUTANT_DUAL_DRAIN
// Uses universally-quantified constant symbolic byte coordinates
// `(track_tag_i, track_word_i, track_byte_i)` to prove byte-exact refinement
// `{WCB overlay over backing mem} == ref_mem` for EVERY byte of EVERY word of
// EVERY line in the geometry and address space selected by the SBY task.
// ============================================================================

`default_nettype none

module wcb_coherence_ordering_harness #(
    parameter int unsigned WCB_ENTRIES   = 2,
    parameter int unsigned LINE_WORDS    = 2,
    parameter int unsigned TAG_W         = 2,  // 4 addressable lines (>= WCB_ENTRIES+1 for cap evict)
    parameter bit          BEAT_DRAIN_EN = 1'b1,
    parameter int unsigned IDLE_THRESH   = 2,
    localparam int unsigned WORD_BYTES   = 8,
    localparam int unsigned LINE_BYTES   = LINE_WORDS * WORD_BYTES,
    localparam int unsigned LINE_BITS    = LINE_BYTES * 8,
    localparam int unsigned WORD_IDX_W   = $clog2(LINE_WORDS),
    localparam int unsigned CL_OFF_W     = WORD_IDX_W + 3,
    localparam int unsigned PA_W         = TAG_W + CL_OFF_W,
    localparam int unsigned CNT_W        = $clog2(WCB_ENTRIES + 1),
    localparam int unsigned IDX_W        = $clog2(WCB_ENTRIES),
    localparam int unsigned IDLE_CNT_W   = (IDLE_THRESH <= 1) ? 1 : $clog2(IDLE_THRESH + 1)
) (
    input  logic                 clk,
    input  logic                 rst,

    // Symbolic enqueue interface
    input  logic                 enq_valid_i,
    input  logic [PA_W-1:0]      enq_pa_i,
    input  logic [63:0]          enq_data_i,
    input  logic [7:0]           enq_be_i,
    input  logic                 enq_is_nc_io_i,
    input  logic                 enq_is_aq_rl_i,
    input  logic                 enq_ztso_i,

    // Proactive drain controls
    input  logic                 idle_drain_en_i,
    input  logic                 drain_hint_i,

    // Symbolic younger-load snoop interface
    input  logic                 ld_snoop_valid_i,
    input  logic [PA_W-1:0]      ld_snoop_pa_i,
    input  logic [7:0]           ld_snoop_be_i,

    // Symbolic external snoop & global coherence barrier
    input  logic                 ext_snoop_valid_i,
    input  logic [PA_W-1:0]      ext_snoop_pa_i,
    input  logic                 drain_all_i,

    // Symbolic downstream drain handshakes (both 64B line & 8B beat ports)
    input  logic                 drain_line_ready_i,
    input  logic                 drain_beat_ready_i,
    input  logic [1:0]           drain_beat_sel_i,

    // Universally-quantified symbolic tracked byte coordinates (held constant)
    input  logic [TAG_W-1:0]     track_tag_i,
    input  logic [WORD_IDX_W-1:0] track_word_i,
    input  logic [2:0]           track_byte_i
);

  // --------------------------------------------------------------------------
  // DUT Wires
  // --------------------------------------------------------------------------
  logic                        enq_ready_o;
  logic                        ld_snoop_hit_line_o;
  logic                        ld_snoop_hit_word_o;
  logic                        ld_snoop_full_fwd_o;
  logic [63:0]                 ld_snoop_fwd_data_o;
  logic                        ld_snoop_partial_hazard_o;
  logic                        ext_snoop_hit_o;

  logic                        drain_line_valid_o;
  logic [PA_W-1:CL_OFF_W]      drain_line_pa_o;
  logic [LINE_BITS-1:0]        drain_line_data_o;
  logic [LINE_BYTES-1:0]       drain_line_be_o;
  logic                        drain_line_full_o;
  logic                        drain_line_nc_io_o;
  logic                        drain_line_aq_rl_o;

  logic                        drain_beat_valid_o;
  logic [PA_W-1:0]             drain_beat_pa_o;
  logic [63:0]                 drain_beat_data_o;
  logic [7:0]                  drain_beat_be_o;
  logic                        drain_beat_last_o;
  logic                        drain_beat_full_line_o;
  logic                        drain_beat_nc_io_o;
  logic                        drain_beat_aq_rl_o;

  logic [WCB_ENTRIES-1:0]            f_valid_o;
  logic [WCB_ENTRIES*TAG_W-1:0]      f_tag_flat_o;
  logic [WCB_ENTRIES*LINE_BITS-1:0]  f_data_flat_o;
  logic [WCB_ENTRIES*LINE_BYTES-1:0] f_be_flat_o;
  logic [WCB_ENTRIES-1:0]            f_full_line_o;
  logic [WCB_ENTRIES-1:0]            f_urgent_o;
  logic [WCB_ENTRIES-1:0]            f_strict_o;
  logic [WCB_ENTRIES-1:0]            f_nc_io_o;
  logic [WCB_ENTRIES-1:0]            f_aq_rl_o;
  logic [WCB_ENTRIES*IDX_W-1:0]      f_order_flat_o;
  logic                              f_drain_active_o;
  logic [IDX_W-1:0]                  f_drain_idx_o;
  logic [IDLE_CNT_W-1:0]             f_idle_cnt_o;

  logic                        wcb_empty_o;
  logic                        wcb_full_o;
  logic [CNT_W-1:0]            wcb_cnt_o;
  logic [31:0]                 o_coalesce_ctr;
  logic [31:0]                 o_full_line_drain_ctr;

  mosaic_wcb #(
      .WCB_ENTRIES   (WCB_ENTRIES),
      .PA_W          (PA_W),
      .BEAT_DRAIN_EN (BEAT_DRAIN_EN),
      .LINE_WORDS    (LINE_WORDS),
      .IDLE_THRESH   (IDLE_THRESH)
  ) u_dut (
      .clk                       (clk),
      .rst                       (rst),
      .enq_valid_i               (enq_valid_i),
      .enq_ready_o               (enq_ready_o),
      .enq_pa_i                  (enq_pa_i),
      .enq_data_i                (enq_data_i),
      .enq_be_i                  (enq_be_i),
      .enq_is_nc_io_i            (enq_is_nc_io_i),
      .enq_is_aq_rl_i            (enq_is_aq_rl_i),
      .enq_ztso_i                (enq_ztso_i),
      .idle_drain_en_i           (idle_drain_en_i),
      .drain_hint_i              (drain_hint_i),
      .ld_snoop_valid_i          (ld_snoop_valid_i),
      .ld_snoop_pa_i             (ld_snoop_pa_i),
      .ld_snoop_be_i             (ld_snoop_be_i),
      .ld_snoop_hit_line_o       (ld_snoop_hit_line_o),
      .ld_snoop_hit_word_o       (ld_snoop_hit_word_o),
      .ld_snoop_full_fwd_o       (ld_snoop_full_fwd_o),
      .ld_snoop_fwd_data_o       (ld_snoop_fwd_data_o),
      .ld_snoop_partial_hazard_o (ld_snoop_partial_hazard_o),
      .ext_snoop_valid_i         (ext_snoop_valid_i),
      .ext_snoop_pa_i            (ext_snoop_pa_i),
      .ext_snoop_hit_o           (ext_snoop_hit_o),
      .drain_all_i               (drain_all_i),
      .drain_beat_sel_i          (drain_beat_sel_i),
      .drain_line_valid_o        (drain_line_valid_o),
      .drain_line_ready_i        (drain_line_ready_i),
      .drain_line_pa_o           (drain_line_pa_o),
      .drain_line_data_o         (drain_line_data_o),
      .drain_line_be_o           (drain_line_be_o),
      .drain_line_full_o         (drain_line_full_o),
      .drain_line_nc_io_o        (drain_line_nc_io_o),
      .drain_line_aq_rl_o        (drain_line_aq_rl_o),
      .drain_beat_valid_o        (drain_beat_valid_o),
      .drain_beat_ready_i        (drain_beat_ready_i),
      .drain_beat_pa_o           (drain_beat_pa_o),
      .drain_beat_data_o         (drain_beat_data_o),
      .drain_beat_be_o           (drain_beat_be_o),
      .drain_beat_last_o         (drain_beat_last_o),
      .drain_beat_full_line_o    (drain_beat_full_line_o),
      .drain_beat_nc_io_o        (drain_beat_nc_io_o),
      .drain_beat_aq_rl_o        (drain_beat_aq_rl_o),
      .f_valid_o                 (f_valid_o),
      .f_tag_flat_o              (f_tag_flat_o),
      .f_data_flat_o             (f_data_flat_o),
      .f_be_flat_o               (f_be_flat_o),
      .f_full_line_o             (f_full_line_o),
      .f_urgent_o                (f_urgent_o),
      .f_strict_o                (f_strict_o),
      .f_nc_io_o                 (f_nc_io_o),
      .f_aq_rl_o                 (f_aq_rl_o),
      .f_order_flat_o            (f_order_flat_o),
      .f_drain_active_o          (f_drain_active_o),
      .f_drain_idx_o             (f_drain_idx_o),
      .f_idle_cnt_o              (f_idle_cnt_o),
      .wcb_empty_o               (wcb_empty_o),
      .wcb_full_o                (wcb_full_o),
      .wcb_cnt_o                 (wcb_cnt_o),
      .o_coalesce_ctr            (o_coalesce_ctr),
      .o_full_line_drain_ctr     (o_full_line_drain_ctr)
  );

  // --------------------------------------------------------------------------
  // Unpack DUT formal observability arrays
  // --------------------------------------------------------------------------
  logic [TAG_W-1:0]       dut_tag   [0:WCB_ENTRIES-1];
  logic [LINE_BITS-1:0]   dut_data  [0:WCB_ENTRIES-1];
  logic [LINE_BYTES-1:0]  dut_be    [0:WCB_ENTRIES-1];
  logic [IDX_W-1:0]       dut_order [0:WCB_ENTRIES-1];

  always_comb begin : comb_unpack
    for (int unsigned e = 0; e < WCB_ENTRIES; e++) begin
      dut_tag[e]   = f_tag_flat_o[e * TAG_W +: TAG_W];
      dut_data[e]  = f_data_flat_o[e * LINE_BITS +: LINE_BITS];
      dut_be[e]    = f_be_flat_o[e * LINE_BYTES +: LINE_BYTES];
      dut_order[e] = f_order_flat_o[e * IDX_W +: IDX_W];
    end
  end

  // --------------------------------------------------------------------------
  // Universally-Quantified Constant Symbolic Tracked Byte Coordinates
  // Primary inputs frozen via `assume($stable(track_*_i))` so Yosys opt_dff
  // never folds them away and the SMT solver quantifies over ALL (tag,word,byte).
  // --------------------------------------------------------------------------
  // Exact architectural & backing-memory byte at (track_tag_i, track_word_i, track_byte_i)
  logic [7:0] ref_byte_q;
  logic [7:0] back_byte_q;
  logic [7:0] overlay_byte_c;

  logic [TAG_W-1:0]      enq_tag_c;
  logic [WORD_IDX_W-1:0] enq_widx_c;
  logic [TAG_W-1:0]      ld_tag_c;
  logic [WORD_IDX_W-1:0] ld_widx_c;
  logic [TAG_W-1:0]      ext_tag_c;
  logic [TAG_W-1:0]      beat_tag_c;
  logic [WORD_IDX_W-1:0] beat_widx_c;

  assign enq_tag_c   = enq_pa_i[PA_W-1:CL_OFF_W];
  assign enq_widx_c  = enq_pa_i[CL_OFF_W-1:3];
  assign ld_tag_c    = ld_snoop_pa_i[PA_W-1:CL_OFF_W];
  assign ld_widx_c   = ld_snoop_pa_i[CL_OFF_W-1:3];
  assign ext_tag_c   = ext_snoop_pa_i[PA_W-1:CL_OFF_W];
  assign beat_tag_c  = drain_beat_pa_o[PA_W-1:CL_OFF_W];
  assign beat_widx_c = drain_beat_pa_o[CL_OFF_W-1:3];

  logic line_hs_c, beat_hs_c, enq_hs_c, drain_done_c;
  assign line_hs_c    = drain_line_valid_o && drain_line_ready_i;
  assign beat_hs_c    = drain_beat_valid_o && drain_beat_ready_i;
  assign enq_hs_c     = enq_valid_i && enq_ready_o;
  assign drain_done_c = line_hs_c || (beat_hs_c && drain_beat_last_o);

  // Count MMIO at the public interfaces. Strict enqueues serialize this
  // independent ledger to at most one accepted device write at a time.
  wire io_accept_c = enq_hs_c && enq_is_nc_io_i && (|enq_be_i);
  wire io_drain_c  = (line_hs_c && drain_line_nc_io_o) || (beat_hs_c && drain_beat_nc_io_o);
  logic io_pending_q, beat_started_q;
  always_ff @(posedge clk) begin
    if (rst || io_drain_c) io_pending_q <= 1'b0;
    else if (io_accept_c) io_pending_q <= 1'b1;
    if (rst || drain_done_c) beat_started_q <= 1'b0;
    else if (beat_hs_c) beat_started_q <= 1'b1;
  end

  logic f_past_valid;
  initial f_past_valid = 1'b0;

  always_ff @(posedge clk) begin
    f_past_valid <= 1'b1;
    if (rst) begin
      ref_byte_q  <= 8'h00;
      back_byte_q <= 8'h00;
    end else begin
      // Reference byte updates immediately on matching enqueue acceptance
      if (enq_hs_c && (enq_tag_c == track_tag_i) && (enq_widx_c == track_word_i) &&
          enq_be_i[track_byte_i]) begin
        ref_byte_q <= enq_data_i[{track_byte_i, 3'b000} +: 8];
      end

      // Backing memory byte updates ONLY on matching drain handshake
      if (line_hs_c && (drain_line_pa_o == track_tag_i) &&
          drain_line_be_o[{track_word_i, track_byte_i}]) begin
        back_byte_q <= drain_line_data_o[{track_word_i, track_byte_i, 3'b000} +: 8];
      end else if (beat_hs_c && (beat_tag_c == track_tag_i) && (beat_widx_c == track_word_i) &&
                   drain_beat_be_o[track_byte_i]) begin
        back_byte_q <= drain_beat_data_o[{track_byte_i, 3'b000} +: 8];
      end
    end
  end

  // Compute `{WCB overlay over backing mem}` at the universally quantified tracked byte
  always_comb begin : comb_overlay
    overlay_byte_c = back_byte_q;
    for (int unsigned e = 0; e < WCB_ENTRIES; e++) begin
      if (f_valid_o[e] && (dut_tag[e] == track_tag_i) &&
          dut_be[e][{track_word_i, track_byte_i}]) begin
        overlay_byte_c = dut_data[e][{track_word_i, track_byte_i, 3'b000} +: 8];
      end
    end
  end

  // --------------------------------------------------------------------------
  // Helper Combinational Computations for Assertions
  // --------------------------------------------------------------------------
  logic [CNT_W-1:0] popcnt_valid_c;
  logic             ext_should_hit_c;
  logic             ld_any_match_c;
  logic [7:0]       ld_exp_be_c;
  logic             ld_exp_nc_io_c;

  always_comb begin : comb_helpers
    popcnt_valid_c   = '0;
    ext_should_hit_c = 1'b0;
    ld_any_match_c   = 1'b0;
    ld_exp_be_c      = 8'h00;
    ld_exp_nc_io_c   = 1'b0;

    for (int unsigned e = 0; e < WCB_ENTRIES; e++) begin
      popcnt_valid_c = popcnt_valid_c + {{(CNT_W-1){1'b0}}, f_valid_o[e]};
      if (ext_snoop_valid_i && f_valid_o[e] && (dut_tag[e] == ext_tag_c)) begin
        ext_should_hit_c = 1'b1;
      end
      if (ld_snoop_valid_i && f_valid_o[e] && (dut_tag[e] == ld_tag_c)) begin
        ld_any_match_c = 1'b1;
        ld_exp_be_c    = ld_exp_be_c | dut_be[e][{ld_widx_c, 3'b000} +: 8];
        ld_exp_nc_io_c = ld_exp_nc_io_c | f_nc_io_o[e];
      end
    end
  end

  // --------------------------------------------------------------------------
  // Formal Assumptions & Invariants / Assertions
  // --------------------------------------------------------------------------
  always @(posedge clk) begin
    if (!f_past_valid) begin
      assume (rst);
    end else begin
      assume (!rst);
      assume (track_tag_i  == $past(track_tag_i));
      assume (track_word_i == $past(track_word_i));
      assume (track_byte_i == $past(track_byte_i));
    end

    if (!rst) begin
      p_drain_mutex: assert (!(line_hs_c && beat_hs_c));
      assert (io_pending_q == (|(f_valid_o & f_nc_io_o)));
      if (io_accept_c) assert (!io_pending_q);
      if (io_drain_c)  assert (io_pending_q && drain_done_c);
      // ======================================================================
      // 1. Structural & Inductive Invariants (1-inductive closure for prove)
      // ======================================================================
      assert (wcb_cnt_o <= CNT_W'(WCB_ENTRIES));
      assert (popcnt_valid_c == wcb_cnt_o);
      assert (wcb_empty_o == (wcb_cnt_o == {CNT_W{1'b0}}));
      assert (wcb_full_o  == (wcb_cnt_o == CNT_W'(WCB_ENTRIES)));
      assert (f_idle_cnt_o <= IDLE_CNT_W'(IDLE_THRESH));

      for (int unsigned p = 0; p < WCB_ENTRIES; p++) begin
        if (CNT_W'(p) < wcb_cnt_o) begin
          assert (f_valid_o[dut_order[p]]);
        end else begin
          assert (dut_order[p] == {IDX_W{1'b0}});
        end
        for (int unsigned q = p + 1; q < WCB_ENTRIES; q++) begin
          if ((CNT_W'(p) < wcb_cnt_o) && (CNT_W'(q) < wcb_cnt_o)) begin
            assert (dut_order[p] != dut_order[q]);
          end
        end
      end

      for (int unsigned e = 0; e < WCB_ENTRIES; e++) begin
        if (!f_valid_o[e]) begin
          assert (dut_be[e] == {LINE_BYTES{1'b0}});
          assert (!f_full_line_o[e]);
          assert (!f_urgent_o[e]);
          assert (!f_strict_o[e]);
          assert (!f_nc_io_o[e]);
          assert (!f_aq_rl_o[e]);
        end else begin
          assert (|dut_be[e]);
          if (f_strict_o[e]) begin
            assert (!f_full_line_o[e]);
          end
          if (f_nc_io_o[e] || f_aq_rl_o[e]) begin
            assert (f_strict_o[e]);
          end
          if (!beat_started_q || (f_drain_idx_o != IDX_W'(e))) begin
            assert (f_full_line_o[e] == (&dut_be[e]));
          end
        end
      end

      if (f_drain_active_o) begin
        assert (f_valid_o[f_drain_idx_o]);
        assert (|dut_be[f_drain_idx_o]);
        assert (drain_line_valid_o ^ drain_beat_valid_o);
        if (drain_line_valid_o) begin
          assert (!beat_started_q);
          assert (drain_line_full_o == (&drain_line_be_o));
        end
        if (drain_beat_valid_o) begin
          assert (BEAT_DRAIN_EN);
          assert (|drain_beat_be_o);
        end
      end else begin
        assert (!beat_started_q);
        assert (!drain_line_valid_o);
        assert (!drain_beat_valid_o);
      end

      // Strict store isolation invariant: strict entry is always alone & draining
      if (|(f_valid_o & f_strict_o)) begin
        assert (wcb_cnt_o == CNT_W'(1));
        assert (f_drain_active_o);
        assert (f_strict_o[f_drain_idx_o]);
        // A strict enqueue always carries exactly one 8-byte word and cannot
        // coalesce. Its first accepted beat must also retire the entry.
        if (BEAT_DRAIN_EN) assert (drain_beat_last_o);
        assert (!enq_ready_o);
      end

      // ======================================================================
      // 2. CRITICAL INVARIANT: Unique Line Invariant
      //    No two valid WCB entries ever hold the same pa[PA_W-1:CL_OFF_W].
      // ======================================================================
      for (int unsigned e1 = 0; e1 < WCB_ENTRIES; e1++) begin
        for (int unsigned e2 = e1 + 1; e2 < WCB_ENTRIES; e2++) begin
          if (f_valid_o[e1] && f_valid_o[e2]) begin
            assert (dut_tag[e1] != dut_tag[e2]);
          end
        end
      end

      // Incoming store matching a currently draining line MUST stall!
      if (f_drain_active_o && (enq_tag_c == dut_tag[f_drain_idx_o]) && (|enq_be_i)) begin
        assert (!enq_ready_o);
      end

      // ======================================================================
      // 3. Universal Byte-Exact Memory Refinement:
      //    {WCB overlay over backing mem} == ref_mem for EVERY (tag, word, byte)!
      // ======================================================================
      assert (overlay_byte_c == ref_byte_q);

      // ======================================================================
      // 4. Zero Stale Forwarding & Exact Partial-Hazard Signaling
      // ======================================================================
      assert (ld_snoop_hit_line_o == ld_any_match_c);
      assert (ld_snoop_hit_word_o == (ld_any_match_c && ((ld_exp_be_c & ld_snoop_be_i) != 8'h00)));

      if (ld_snoop_full_fwd_o) begin
        assert (ld_snoop_valid_i);
        assert (ld_snoop_hit_line_o);
        assert (ld_snoop_hit_word_o);
        assert (!ld_snoop_partial_hazard_o);
        assert (!ld_exp_nc_io_c);
        assert (|ld_snoop_be_i);
        assert ((ld_exp_be_c & ld_snoop_be_i) == ld_snoop_be_i);
        if ((ld_tag_c == track_tag_i) && (ld_widx_c == track_word_i) &&
            ld_snoop_be_i[track_byte_i]) begin
          assert (ld_snoop_fwd_data_o[{track_byte_i, 3'b000} +: 8] == ref_byte_q);
        end
      end

      // Partial overlap (or NC/IO overlap) ALWAYS asserts partial_hazard && !full_fwd
      if (ld_snoop_valid_i && ld_snoop_hit_word_o &&
          (((ld_exp_be_c & ld_snoop_be_i) != ld_snoop_be_i) || ld_exp_nc_io_c)) begin
        assert (ld_snoop_partial_hazard_o);
        assert (!ld_snoop_full_fwd_o);
      end

      // If no word overlap, backing memory byte MUST equal ref_byte (zero stale load)
      if (ld_snoop_valid_i && !ld_snoop_hit_word_o) begin
        assert (!ld_snoop_full_fwd_o);
        assert (!ld_snoop_partial_hazard_o);
        if ((ld_tag_c == track_tag_i) && (ld_widx_c == track_word_i) &&
            ld_snoop_be_i[track_byte_i]) begin
          assert (back_byte_q == ref_byte_q);
        end
      end

      // ======================================================================
      // 5. Strict Ordering & External Coherence Guarantees
      // ======================================================================
      // NC/IO, aq_rl, and Ztso MUST NOT accept/coalesce while older stores exist
      if (enq_valid_i && (enq_is_nc_io_i || enq_is_aq_rl_i || enq_ztso_i) && !wcb_empty_o) begin
        assert (!enq_ready_o);
      end

      // Global barrier drain_all_i and external snoop MUST block new enqueues
      if (drain_all_i || ext_snoop_valid_i) begin
        assert (!enq_ready_o);
      end

      // External snoop hit must accurately reflect any valid/draining entry
      assert (ext_snoop_hit_o == ext_should_hit_c);

      // Next-cycle temporal checks (guarded by f_past_valid && !$past(rst))
      if (f_past_valid && !$past(rst)) begin
        if (f_drain_active_o && !$past(f_drain_active_o && !drain_done_c)) begin
          assert (drain_beat_valid_o == (BEAT_DRAIN_EN &&
                  (drain_line_full_o ? $past(drain_beat_sel_i[1]) : $past(drain_beat_sel_i[0]))));
        end
        if ($past(drain_line_valid_o && !drain_line_ready_i)) begin
          assert (drain_line_valid_o);
          assert ($stable({drain_line_pa_o, drain_line_full_o, drain_line_nc_io_o,
                           drain_line_aq_rl_o, drain_line_be_o[{track_word_i,track_byte_i}],
                           drain_line_data_o[{track_word_i,track_byte_i,3'b000} +: 8]}));
        end
        if ($past(drain_beat_valid_o && !drain_beat_ready_i)) begin
          assert (drain_beat_valid_o);
          assert ($stable({drain_beat_pa_o, drain_beat_be_o, drain_beat_data_o[{track_byte_i,3'b000} +: 8],
                           drain_beat_full_line_o, drain_beat_nc_io_o, drain_beat_aq_rl_o, drain_beat_last_o}));
        end
        if ($past(beat_hs_c && !drain_beat_last_o)) begin
          assert (drain_beat_valid_o && (drain_beat_pa_o > $past(drain_beat_pa_o)));
          assert (beat_tag_c == $past(beat_tag_c));
        end
        // Accepted strict store (NC/IO, aq_rl, Ztso) must enter alone, never
        // coalesce, preserve flags, and start draining immediately
        if ($past(enq_hs_c && (|enq_be_i) &&
                  (enq_is_nc_io_i || enq_is_aq_rl_i || enq_ztso_i))) begin
          assert (wcb_cnt_o == CNT_W'(1));
          assert (f_drain_active_o);
          assert (f_strict_o[f_drain_idx_o]);
          assert (drain_line_nc_io_o == $past(enq_is_nc_io_i));
          assert (drain_line_aq_rl_o == $past(enq_is_aq_rl_i));
          assert (o_coalesce_ctr == $past(o_coalesce_ctr));
          if (BEAT_DRAIN_EN) begin
            assert (drain_beat_nc_io_o == $past(enq_is_nc_io_i));
            assert (drain_beat_aq_rl_o == $past(enq_is_aq_rl_i));
            assert (drain_beat_last_o);
          end
        end

        // Global barrier drain_all_i MUST pick oldest entry in strict FIFO order
        if ($past(drain_all_i && !f_drain_active_o && !wcb_empty_o)) begin
          assert (f_drain_active_o);
          assert (f_drain_idx_o == $past(dut_order[0]));
        end

        // External snoop hit MUST mark entry urgent and activate drain immediately
        if ($past(ext_snoop_hit_o && !drain_done_c)) begin
          assert (f_drain_active_o);
        end
        for (int unsigned e = 0; e < WCB_ENTRIES; e++) begin
          if ($past(ext_snoop_valid_i && f_valid_o[e] && (dut_tag[e] == ext_tag_c)) &&
              !$past(drain_done_c && (f_drain_idx_o == IDX_W'(e)))) begin
            assert (f_urgent_o[e]);
          end
          if ($past(ld_snoop_partial_hazard_o && f_valid_o[e] && (dut_tag[e] == ld_tag_c)) &&
              !$past(drain_done_c && (f_drain_idx_o == IDX_W'(e)))) begin
            assert (f_urgent_o[e]);
          end
        end
      end

`ifdef FORMAL_COVER
      // ======================================================================
      // 6. Reachability Coverpoints (ensure zero vacuous proofs)
      // ======================================================================
      // C1: Byte-exact coalescing + full-line drain completion
      cover (o_coalesce_ctr >= 32'd2 && o_full_line_drain_ctr >= 32'd1 && wcb_empty_o);
      // C2: Serialized multi-beat 8B drain
      cover (BEAT_DRAIN_EN && beat_started_q && beat_hs_c && drain_beat_last_o);
      // C3: Full younger-load forwarding hit
      cover (ld_snoop_full_fwd_o && (ld_snoop_be_i == 8'hFF));
      // C4: Partial-overlap younger-load hazard triggering urgent drain
      cover (ld_snoop_partial_hazard_o);
      // C5: External coherence snoop hit on active WCB entry
      cover (ext_snoop_hit_o);
      // C6: Strict NC/IO store drains with flags intact
      cover (drain_line_valid_o && drain_line_nc_io_o && drain_line_ready_i);
      // C7: Strict aq_rl store drains with flags intact
      cover (drain_line_valid_o && drain_line_aq_rl_o && drain_line_ready_i);
      // C8: Full WCB capacity-miss stall + FIFO eviction
      cover (wcb_full_o && enq_valid_i && !enq_ready_o && !drain_all_i && !ext_snoop_valid_i);
      // C9: Global drain_all_i barrier draining full WCB
      cover (drain_all_i && wcb_full_o);
      // C10: Non-vacuity check: tracked byte actively buffered in WCB (differs from backing mem)
      cover (ref_byte_q != back_byte_q && overlay_byte_c == ref_byte_q && (ref_byte_q != 8'h00));
      cover (io_pending_q && line_hs_c && drain_beat_ready_i);
      cover (io_pending_q && beat_hs_c && drain_line_ready_i);
`endif
    end
  end

endmodule

`default_nettype wire
