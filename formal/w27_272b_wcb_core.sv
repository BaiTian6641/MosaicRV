// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// formal/w27_272b_wcb_core.sv -- Wave 27 Phase 27.2 Track 27.2B Formal Proof
//
// Proves the core-level `mosaic_wcb` integration contract used in
// `rtl/core/backend/mosaic_core.sv` (`W27_CORE_WCB_EN = 1`):
//   1. Byte-exact 3-level refinement across WCB -> In-Flight L1D Beat -> L1D:
//      `{WCB overlay > In-Flight Beat overlay > L1D} == ref_mem` for EVERY byte.
//   2. Dual younger-load snoop ports (`ld_snoop_*` and `ld_snoop2_*`) forward
//      byte-exact values on full hit and NEVER allow a stale L1D read during
//      either partial WCB overlap or an in-flight WCB->L1D beat miss.
//   3. 2-Stage WCB-First Snoop Protocol (`loc_snoop_all_i`, `ext_write_valid_i`):
//      `dc_snoop_all_eff_c` and line `dc_snoop_valid_eff_c` NEVER fire to L1D
//      while matching dirty bytes remain in WCB or in-flight to L1D; when
//      `dc_snoop_all_eff_c` fires, `l1d_byte_q == ref_byte_q`; `o_coh_snoop_busy`
//      never glitches low before L1D receives the snoop pulse.
//   4. Strict Barrier / Bypass Isolation (MMIO / PBMT!=0 / AMO / aq / rl /
//      fence / Ztso): no strict store or fence completes until `wcb_empty_o &&
//      !wcb_dc_inflight_q` and `l1d_byte_q == ref_byte_q`.
//   5. Two negative-control mutants (`W27_MUTANT_SKIP_INFLIGHT_GUARD`,
//      `W27_MUTANT_EARLY_SNOOP_ALL`) must FAIL BMC (expect fail -> PASS).
// ============================================================================

`default_nettype none

module w27_272b_wcb_core #(
    parameter int unsigned WCB_ENTRIES = 2,
    parameter int unsigned LINE_WORDS  = 2,
    parameter int unsigned TAG_W       = 2,
    parameter int unsigned IDLE_THRESH = 2,
    localparam int unsigned WORD_BYTES = 8,
    localparam int unsigned LINE_BYTES = LINE_WORDS * WORD_BYTES,
    localparam int unsigned LINE_BITS  = LINE_BYTES * 8,
    localparam int unsigned WORD_IDX_W = $clog2(LINE_WORDS),
    localparam int unsigned CL_OFF_W   = WORD_IDX_W + 3,
    localparam int unsigned PA_W       = TAG_W + CL_OFF_W,
    localparam int unsigned CNT_W      = $clog2(WCB_ENTRIES + 1),
    localparam int unsigned IDX_W      = $clog2(WCB_ENTRIES)
) (
    input  logic                  clk,
    input  logic                  rst,

    // Symbolic committed store stream from st_fifo head
    input  logic                  sq_valid_i,
    input  logic                  sq_wcb_elig_i,     // 1 = normal RAM, 0 = MMIO/PBMT/aq/rl/AMO/Ztso
    input  logic [PA_W-1:0]       sq_pa_i,
    input  logic [63:0]           sq_data_i,
    input  logic [7:0]            sq_be_i,

    // Symbolic fence / barrier / proactive hint
    input  logic                  fence_req_i,
    input  logic                  drain_hint_i,

    // Symbolic dual younger-load snoop requests (Port 0 & Port 1)
    input  logic                  ld0_valid_i,
    input  logic [PA_W-1:0]       ld0_pa_i,
    input  logic [7:0]            ld0_be_i,
    input  logic                  ld1_valid_i,
    input  logic [PA_W-1:0]       ld1_pa_i,
    input  logic [7:0]            ld1_be_i,

    // Symbolic external snoop & pod mode-switch snoop-all
    input  logic                  ext_snoop_valid_i,
    input  logic [PA_W-1:0]       ext_snoop_pa_i,
    input  logic                  loc_snoop_all_i,

    // Symbolic L1D Port 0 ready & delayed miss-response handshake
    input  logic                  dc_req_ready_i,
    input  logic                  dc_rsp_fire_i,

    // Universally-quantified constant symbolic tracked byte coordinate
    input  logic [TAG_W-1:0]      track_tag_i,
    input  logic [WORD_IDX_W-1:0] track_word_i,
    input  logic [2:0]            track_byte_i
);

  // --------------------------------------------------------------------------
  // Core-Side Adapter State (Exact Model of mosaic_core.sv g_core_wcb)
  // --------------------------------------------------------------------------
  logic                  wcb_dc_inflight_q;
  logic [PA_W-1:0]       wcb_dc_inflight_pa_q;
  logic [7:0]            wcb_dc_inflight_be_q;
  logic [63:0]           wcb_dc_inflight_data_q;

  logic                  wcb_snoop_all_pend_q;
  logic                  wcb_ext_snoop_pend_q;
  logic [PA_W-1:0]       wcb_ext_snoop_pa_q;

  // DUT outputs
  logic                  wcb_enq_ready_c;
  logic                  wcb_empty_c, wcb_full_c, wcb_drain_urgent_c;
  logic [CNT_W-1:0]      wcb_cnt_c;
  logic [WCB_ENTRIES-1:0] wcb_line_valid_c;
  logic [WCB_ENTRIES*TAG_W-1:0] wcb_line_tag_flat_c;
  logic                  wcb_ld0_hit_line_c, wcb_ld0_hit_word_c, wcb_ld0_full_fwd_c, wcb_ld0_partial_haz_c;
  logic [63:0]           wcb_ld0_fwd_data_c;
  logic                  wcb_ld1_hit_line_c, wcb_ld1_hit_word_c, wcb_ld1_full_fwd_c, wcb_ld1_partial_haz_c;
  logic [63:0]           wcb_ld1_fwd_data_c;
  logic                  wcb_ext_snoop_hit_c;
  logic                  wcb_drain_beat_valid_c, wcb_drain_beat_last_c;
  logic [PA_W-1:0]       wcb_drain_beat_pa_c;
  logic [63:0]           wcb_drain_beat_data_c;
  logic [7:0]            wcb_drain_beat_be_c;

  // Formal observability from DUT
  logic [WCB_ENTRIES-1:0]            f_valid_o;
  logic [WCB_ENTRIES*TAG_W-1:0]      f_tag_flat_o;
  logic [WCB_ENTRIES*LINE_BITS-1:0]  f_data_flat_o;
  logic [WCB_ENTRIES*LINE_BYTES-1:0] f_be_flat_o;
  logic [WCB_ENTRIES-1:0]            f_urgent_o;
  logic                              f_drain_active_o;
  logic [IDX_W-1:0]                  f_drain_idx_o;

  // Core adapter combinational logic
  logic wcb_has_dirty_c, wcb_drain_all_c;
  logic wcb_enq_valid_c, wcb_enq_fire_c;
  logic wcb_st_strict_fire_c;
  logic wcb_dc_want_p0_c, wcb_dc_beat_fire_c, wcb_dc_rsp_valid_c;
  logic wcb_ext_snoop_in_v_c, wcb_raw_ext_hit_c, wcb_ext_pend_still_c;
  logic [PA_W-1:0] wcb_ext_snoop_in_pa_c;
  logic wcb_rel_snoop_all_c, wcb_rel_ext_snoop_c;
  logic dc_snoop_all_eff_c, dc_snoop_valid_eff_c;
  logic [PA_W-1:0] dc_snoop_pa_eff_c;
  logic coh_snoop_busy_c;

  assign wcb_has_dirty_c       = !wcb_empty_c || wcb_dc_inflight_q;
  assign wcb_ext_snoop_in_v_c  = ext_snoop_valid_i || wcb_ext_snoop_pend_q;
  assign wcb_ext_snoop_in_pa_c = wcb_ext_snoop_pend_q ? wcb_ext_snoop_pa_q : ext_snoop_pa_i;

  assign wcb_raw_ext_hit_c = wcb_ext_snoop_hit_c ||
                             (wcb_dc_inflight_q && (wcb_dc_inflight_pa_q[PA_W-1:CL_OFF_W] == ext_snoop_pa_i[PA_W-1:CL_OFF_W]));
  assign wcb_ext_pend_still_c = wcb_ext_snoop_hit_c ||
                                (wcb_dc_inflight_q && (wcb_dc_inflight_pa_q[PA_W-1:CL_OFF_W] == wcb_ext_snoop_pa_q[PA_W-1:CL_OFF_W]));

  assign wcb_rel_snoop_all_c = wcb_snoop_all_pend_q && !wcb_has_dirty_c && !loc_snoop_all_i;
  assign wcb_rel_ext_snoop_c = wcb_ext_snoop_pend_q && !wcb_ext_pend_still_c &&
                               !loc_snoop_all_i && !wcb_snoop_all_pend_q;

`ifdef W27_MUTANT_EARLY_SNOOP_ALL
  // Negative-control mutant: forwards loc_snoop_all_i directly to L1D while WCB still holds dirty bytes!
  assign dc_snoop_all_eff_c = loc_snoop_all_i;
`else
  assign dc_snoop_all_eff_c = wcb_rel_snoop_all_c ||
                              (loc_snoop_all_i && !wcb_has_dirty_c && !wcb_snoop_all_pend_q && !wcb_ext_snoop_pend_q);
`endif
  assign dc_snoop_valid_eff_c = wcb_rel_ext_snoop_c ||
                                (ext_snoop_valid_i && !loc_snoop_all_i && !wcb_snoop_all_pend_q &&
                                 !wcb_ext_snoop_pend_q && !wcb_raw_ext_hit_c);
  assign dc_snoop_pa_eff_c    = wcb_rel_ext_snoop_c ? wcb_ext_snoop_pa_q : ext_snoop_pa_i;
  assign coh_snoop_busy_c     = wcb_snoop_all_pend_q || wcb_ext_snoop_pend_q ||
                                dc_snoop_all_eff_c || dc_snoop_valid_eff_c;

  logic wcb_enq_elig_eff_c;
  assign wcb_drain_all_c      = fence_req_i || wcb_snoop_all_pend_q || loc_snoop_all_i ||
                                (sq_valid_i && !sq_wcb_elig_i);
  assign wcb_enq_elig_eff_c   = sq_wcb_elig_i &&
                                !wcb_snoop_all_pend_q && !wcb_ext_snoop_pend_q && !wcb_drain_all_c;
  assign wcb_enq_valid_c      = sq_valid_i && wcb_enq_elig_eff_c;
  assign wcb_enq_fire_c       = wcb_enq_valid_c && wcb_enq_ready_c;
  assign wcb_st_strict_fire_c = sq_valid_i && !wcb_enq_elig_eff_c && !wcb_has_dirty_c && dc_req_ready_i;

  assign wcb_dc_rsp_valid_c   = wcb_dc_inflight_q && dc_rsp_fire_i;
  assign wcb_dc_want_p0_c     = wcb_drain_beat_valid_c && (!wcb_dc_inflight_q || wcb_dc_rsp_valid_c);
  assign wcb_dc_beat_fire_c   = wcb_dc_want_p0_c && dc_req_ready_i;

  // Younger-load in-flight overlap guard
  logic ld0_inflight_ov_c, ld1_inflight_ov_c;
`ifdef W27_MUTANT_SKIP_INFLIGHT_GUARD
  // Negative-control mutant: omits in-flight WCB->L1D beat hazard check!
  assign ld0_inflight_ov_c = 1'b0;
  assign ld1_inflight_ov_c = 1'b0;
`else
  assign ld0_inflight_ov_c = wcb_dc_inflight_q && ld0_valid_i &&
                             (wcb_dc_inflight_pa_q[PA_W-1:3] == ld0_pa_i[PA_W-1:3]) &&
                             ((wcb_dc_inflight_be_q & ld0_be_i) != 8'h00);
  assign ld1_inflight_ov_c = wcb_dc_inflight_q && ld1_valid_i &&
                             (wcb_dc_inflight_pa_q[PA_W-1:3] == ld1_pa_i[PA_W-1:3]) &&
                             ((wcb_dc_inflight_be_q & ld1_be_i) != 8'h00);
`endif

  logic ld0_fwd_ok_c, ld1_fwd_ok_c;
  logic ld0_go_l1d_c, ld1_go_l1d_c;
  assign ld0_fwd_ok_c = ld0_valid_i && wcb_ld0_full_fwd_c && !ld0_inflight_ov_c;
  assign ld1_fwd_ok_c = ld1_valid_i && wcb_ld1_full_fwd_c && !ld1_inflight_ov_c;
  assign ld0_go_l1d_c = ld0_valid_i && !wcb_ld0_hit_word_c && !ld0_inflight_ov_c;
  assign ld1_go_l1d_c = ld1_valid_i && !wcb_ld1_hit_word_c && !ld1_inflight_ov_c;

  mosaic_wcb #(
      .WCB_ENTRIES   (WCB_ENTRIES),
      .PA_W          (PA_W),
      .BEAT_DRAIN_EN (1'b1),
      .LINE_WORDS    (LINE_WORDS),
      .IDLE_THRESH   (IDLE_THRESH)
  ) u_dut (
      .clk                       (clk),
      .rst                       (rst),
      .enq_valid_i               (wcb_enq_valid_c),
      .enq_ready_o               (wcb_enq_ready_c),
      .enq_pa_i                  (sq_pa_i),
      .enq_data_i                (sq_data_i),
      .enq_be_i                  (sq_be_i),
      .enq_is_nc_io_i            (1'b0),
      .enq_is_aq_rl_i            (1'b0),
      .enq_ztso_i                (1'b0),
      .idle_drain_en_i           (1'b1),
      .drain_hint_i              (drain_hint_i),
      .ld_snoop_valid_i          (ld0_valid_i),
      .ld_snoop_pa_i             (ld0_pa_i),
      .ld_snoop_be_i             (ld0_be_i),
      .ld_snoop_hit_line_o       (wcb_ld0_hit_line_c),
      .ld_snoop_hit_word_o       (wcb_ld0_hit_word_c),
      .ld_snoop_full_fwd_o       (wcb_ld0_full_fwd_c),
      .ld_snoop_fwd_data_o       (wcb_ld0_fwd_data_c),
      .ld_snoop_partial_hazard_o (wcb_ld0_partial_haz_c),
      .ext_snoop_valid_i         (wcb_ext_snoop_in_v_c),
      .ext_snoop_pa_i            (wcb_ext_snoop_in_pa_c),
      .ext_snoop_hit_o           (wcb_ext_snoop_hit_c),
      .drain_all_i               (wcb_drain_all_c),
      .drain_line_valid_o        (),
      .drain_line_ready_i        (1'b0),
      .drain_line_pa_o           (),
      .drain_line_data_o         (),
      .drain_line_be_o           (),
      .drain_line_full_o         (),
      .drain_line_nc_io_o        (),
      .drain_line_aq_rl_o        (),
      .drain_beat_valid_o        (wcb_drain_beat_valid_c),
      .drain_beat_ready_i        (wcb_dc_beat_fire_c),
      .drain_beat_pa_o           (wcb_drain_beat_pa_c),
      .drain_beat_data_o         (wcb_drain_beat_data_c),
      .drain_beat_be_o           (wcb_drain_beat_be_c),
      .drain_beat_last_o         (wcb_drain_beat_last_c),
      .drain_beat_full_line_o    (),
      .drain_beat_nc_io_o        (),
      .drain_beat_aq_rl_o        (),
      .f_valid_o                 (f_valid_o),
      .f_tag_flat_o              (f_tag_flat_o),
      .f_data_flat_o             (f_data_flat_o),
      .f_be_flat_o               (f_be_flat_o),
      .f_full_line_o             (),
      .f_urgent_o                (f_urgent_o),
      .f_strict_o                (),
      .f_nc_io_o                 (),
      .f_aq_rl_o                 (),
      .f_order_flat_o            (),
      .f_drain_active_o          (f_drain_active_o),
      .f_drain_idx_o             (f_drain_idx_o),
      .f_idle_cnt_o              (),
      .wcb_empty_o               (wcb_empty_c),
      .wcb_full_o                (wcb_full_c),
      .wcb_cnt_o                 (wcb_cnt_c),
      .o_coalesce_ctr            (),
      .o_full_line_drain_ctr     (),
      .drain_beat_sel_i          (2'b11),
      .ld_snoop2_valid_i         (ld1_valid_i),
      .ld_snoop2_pa_i            (ld1_pa_i),
      .ld_snoop2_be_i            (ld1_be_i),
      .ld_snoop2_hit_line_o      (wcb_ld1_hit_line_c),
      .ld_snoop2_hit_word_o      (wcb_ld1_hit_word_c),
      .ld_snoop2_full_fwd_o      (wcb_ld1_full_fwd_c),
      .ld_snoop2_fwd_data_o      (wcb_ld1_fwd_data_c),
      .ld_snoop2_partial_hazard_o(wcb_ld1_partial_haz_c),
      .wcb_line_valid_o          (wcb_line_valid_c),
      .wcb_line_tag_flat_o       (wcb_line_tag_flat_c),
      .wcb_drain_urgent_o        (wcb_drain_urgent_c)
  );

  // --------------------------------------------------------------------------
  // Core Adapter Sequential Logic + 3-Level Reference Model
  // --------------------------------------------------------------------------
  logic [7:0] ref_byte_q;
  logic [7:0] l1d_byte_q;
  logic       f_past_valid = 1'b0;

  always_ff @(posedge clk) begin
    f_past_valid <= 1'b1;
  end

  wire [TAG_W-1:0]      sq_tag_c   = sq_pa_i[PA_W-1:CL_OFF_W];
  wire [WORD_IDX_W-1:0] sq_widx_c  = sq_pa_i[CL_OFF_W-1:3];
  wire [TAG_W-1:0]      inf_tag_c  = wcb_dc_inflight_pa_q[PA_W-1:CL_OFF_W];
  wire [WORD_IDX_W-1:0] inf_widx_c = wcb_dc_inflight_pa_q[CL_OFF_W-1:3];
  wire [TAG_W-1:0]      ld0_tag_c  = ld0_pa_i[PA_W-1:CL_OFF_W];
  wire [WORD_IDX_W-1:0] ld0_widx_c = ld0_pa_i[CL_OFF_W-1:3];
  wire [TAG_W-1:0]      ld1_tag_c  = ld1_pa_i[PA_W-1:CL_OFF_W];
  wire [WORD_IDX_W-1:0] ld1_widx_c = ld1_pa_i[CL_OFF_W-1:3];

  always_ff @(posedge clk) begin
    if (rst) begin
      wcb_dc_inflight_q      <= 1'b0;
      wcb_dc_inflight_pa_q   <= '0;
      wcb_dc_inflight_be_q   <= 8'h00;
      wcb_dc_inflight_data_q <= 64'd0;
      wcb_snoop_all_pend_q   <= 1'b0;
      wcb_ext_snoop_pend_q   <= 1'b0;
      wcb_ext_snoop_pa_q     <= '0;
      ref_byte_q             <= 8'h00;
      l1d_byte_q             <= 8'h00;
    end else begin
      // Reference architectural byte updates on EVERY committed store (WCB or strict)
      if ((wcb_enq_fire_c || wcb_st_strict_fire_c) &&
          (sq_tag_c == track_tag_i) && (sq_widx_c == track_word_i) && sq_be_i[track_byte_i]) begin
        ref_byte_q <= sq_data_i[{track_byte_i, 3'b000} +: 8];
      end

      // L1D backing byte updates ONLY when WCB beat response completes OR strict store fires
      if (wcb_dc_rsp_valid_c &&
          (inf_tag_c == track_tag_i) && (inf_widx_c == track_word_i) && wcb_dc_inflight_be_q[track_byte_i]) begin
        l1d_byte_q <= wcb_dc_inflight_data_q[{track_byte_i, 3'b000} +: 8];
      end else if (wcb_st_strict_fire_c &&
                   (sq_tag_c == track_tag_i) && (sq_widx_c == track_word_i) && sq_be_i[track_byte_i]) begin
        l1d_byte_q <= sq_data_i[{track_byte_i, 3'b000} +: 8];
      end

      // In-flight WCB -> L1D beat tracker
      if (wcb_dc_beat_fire_c) begin
        wcb_dc_inflight_q      <= 1'b1;
        wcb_dc_inflight_pa_q   <= wcb_drain_beat_pa_c;
        wcb_dc_inflight_be_q   <= wcb_drain_beat_be_c;
        wcb_dc_inflight_data_q <= wcb_drain_beat_data_c;
      end else if (wcb_dc_rsp_valid_c) begin
        wcb_dc_inflight_q      <= 1'b0;
        wcb_dc_inflight_be_q   <= 8'h00;
      end

      // 2-Stage WCB-First Snoop FSM (exact mirror of mosaic_core.sv)
      if (loc_snoop_all_i) begin
        if (wcb_has_dirty_c || wcb_snoop_all_pend_q || wcb_ext_snoop_pend_q) begin
          wcb_snoop_all_pend_q <= 1'b1;
          wcb_ext_snoop_pend_q <= 1'b0;
        end
      end else if (wcb_rel_snoop_all_c) begin
        wcb_snoop_all_pend_q <= 1'b0;
      end else if (ext_snoop_valid_i && !wcb_snoop_all_pend_q) begin
        if (wcb_ext_snoop_pend_q && (wcb_ext_snoop_pa_q[PA_W-1:CL_OFF_W] != ext_snoop_pa_i[PA_W-1:CL_OFF_W])) begin
          wcb_snoop_all_pend_q <= 1'b1;
          wcb_ext_snoop_pend_q <= 1'b0;
        end else if (!wcb_ext_snoop_pend_q && wcb_raw_ext_hit_c) begin
          wcb_ext_snoop_pend_q <= 1'b1;
          wcb_ext_snoop_pa_q   <= ext_snoop_pa_i;
        end else if (wcb_rel_ext_snoop_c) begin
          wcb_ext_snoop_pend_q <= 1'b0;
        end
      end else if (wcb_rel_ext_snoop_c) begin
        wcb_ext_snoop_pend_q <= 1'b0;
      end
    end
  end

  // 3-Level Overlay Reconstruction for Tracked Byte
  logic       wcb_has_track_c;
  logic [7:0] wcb_track_byte_c;
  logic [7:0] overlay_byte_c;

  always_comb begin
    wcb_has_track_c  = 1'b0;
    wcb_track_byte_c = 8'h00;
    for (int unsigned e = 0; e < WCB_ENTRIES; e++) begin
      logic [TAG_W-1:0]      t_v;
      logic [LINE_BYTES-1:0] be_v;
      logic [LINE_BITS-1:0]  d_v;
      t_v  = f_tag_flat_o[e * TAG_W +: TAG_W];
      be_v = f_be_flat_o[e * LINE_BYTES +: LINE_BYTES];
      d_v  = f_data_flat_o[e * LINE_BITS +: LINE_BITS];
      if (f_valid_o[e] && (t_v == track_tag_i) && be_v[{track_word_i, track_byte_i}]) begin
        wcb_has_track_c  = 1'b1;
        wcb_track_byte_c = d_v[{track_word_i, track_byte_i, 3'b000} +: 8];
      end
    end
    if (wcb_has_track_c) begin
      overlay_byte_c = wcb_track_byte_c;
    end else if (wcb_dc_inflight_q && (inf_tag_c == track_tag_i) &&
                 (inf_widx_c == track_word_i) && wcb_dc_inflight_be_q[track_byte_i]) begin
      overlay_byte_c = wcb_dc_inflight_data_q[{track_byte_i, 3'b000} +: 8];
    end else begin
      overlay_byte_c = l1d_byte_q;
    end
  end

  // --------------------------------------------------------------------------
  // Formal Assumptions & Assertions (clocked at posedge clk for Slang SVA)
  // --------------------------------------------------------------------------
  always @(posedge clk) begin
    if (!f_past_valid) begin
      assume (rst);
    end else begin
      assume (!rst);
      assume ($stable(track_tag_i));
      assume ($stable(track_word_i));
      assume ($stable(track_byte_i));
    end

    if (!rst) begin
      // P1: 3-Level Byte-Exact Refinement (WCB > In-Flight Beat > L1D == Ref)
      assert (overlay_byte_c == ref_byte_q);

      // P2: Dual-Port Younger-Load STLF Byte-Exactness & Zero Stale L1D Reads
      if (ld0_fwd_ok_c && (ld0_tag_c == track_tag_i) && (ld0_widx_c == track_word_i) && ld0_be_i[track_byte_i]) begin
        assert (wcb_ld0_fwd_data_c[{track_byte_i, 3'b000} +: 8] == ref_byte_q);
      end
      if (ld1_fwd_ok_c && (ld1_tag_c == track_tag_i) && (ld1_widx_c == track_word_i) && ld1_be_i[track_byte_i]) begin
        assert (wcb_ld1_fwd_data_c[{track_byte_i, 3'b000} +: 8] == ref_byte_q);
      end
      if (ld0_go_l1d_c && (ld0_tag_c == track_tag_i) && (ld0_widx_c == track_word_i) && ld0_be_i[track_byte_i]) begin
        assert (l1d_byte_q == ref_byte_q);
      end
      if (ld1_go_l1d_c && (ld1_tag_c == track_tag_i) && (ld1_widx_c == track_word_i) && ld1_be_i[track_byte_i]) begin
        assert (l1d_byte_q == ref_byte_q);
      end

      // P3: 2-Stage WCB-First Snoop Ordering (L1D snoop NEVER fires while dirty bytes live in WCB/in-flight)
      if (dc_snoop_all_eff_c) begin
        assert (!wcb_has_dirty_c);
        assert (l1d_byte_q == ref_byte_q);
      end
      if (dc_snoop_valid_eff_c && (dc_snoop_pa_eff_c[PA_W-1:CL_OFF_W] == track_tag_i)) begin
        assert (!wcb_has_track_c);
        assert (!(wcb_dc_inflight_q && (inf_tag_c == track_tag_i)));
        assert (l1d_byte_q == ref_byte_q);
      end

      // P4: Zero-Glitch Snoop-Busy Handshake across WCB drain -> L1D release
      if (f_past_valid && !$past(rst) && $past(loc_snoop_all_i && !dc_snoop_all_eff_c)) begin
        assert (coh_snoop_busy_c);
      end

      // P5: Strict Store / Barrier / Fence Isolation
      if (wcb_st_strict_fire_c) begin
        assert (wcb_empty_c && !wcb_dc_inflight_q);
        assert (l1d_byte_q == ref_byte_q);
      end

      // P6: Port 2 partial hazard sets urgent flag on next cycle
      if (f_past_valid && !$past(rst)) begin
        for (int unsigned e = 0; e < WCB_ENTRIES; e++) begin
          if ($past(wcb_ld1_partial_haz_c && f_valid_o[e] &&
                    (f_tag_flat_o[e * TAG_W +: TAG_W] == ld1_tag_c)) &&
              !$past(wcb_dc_beat_fire_c && wcb_drain_beat_last_c && (f_drain_idx_o == IDX_W'(e)))) begin
            assert (f_urgent_o[e]);
          end
        end
      end

`ifdef FORMAL_COVER
      // Non-vacuity reachability witnesses
      cover (wcb_dc_inflight_q && ld0_inflight_ov_c);
      cover (ld1_fwd_ok_c && (ld1_be_i != 8'h00) && (ref_byte_q != 8'h00));
      cover (wcb_rel_snoop_all_c && (l1d_byte_q == ref_byte_q) && (ref_byte_q != 8'h00));
      cover (wcb_rel_ext_snoop_c && (l1d_byte_q == ref_byte_q) && (ref_byte_q != 8'h00));
      cover (wcb_st_strict_fire_c && (ref_byte_q != 8'h00));
`endif
    end
  end

endmodule

`default_nettype wire
