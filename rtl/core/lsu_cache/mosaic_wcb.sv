// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_wcb -- Parameterized 64B Write-Combining Buffer (Wave 26 Track B)
//
// Sits between a core's committed store FIFO (`st_fifo`) head and the L1D /
// uncore store drain path. Coalesces cacheable stores to the same 64B cache
// line byte-by-byte, supports full-line zero-read-allocate 64B line draining
// as well as serialized 8B active-beat draining (`BEAT_DRAIN_EN=1`), enforces
// strict ordering for Svpbmt NC/IO, aq/rl, Ztso, external snoops, and global
// coherence barriers (`drain_all_i`), and provides single-cycle combinational
// younger-load snoop and byte-exact forwarding.
//
// Key Architectural Invariants:
//   1. Unique Line Invariant: No two valid WCB entries ever hold the same
//      cache-line tag `pa[PA_W-1:CL_OFF_W]`. If an incoming store matches an
//      entry currently draining (`drain_active_q`), `enq_ready_o` stalls low
//      until that draining entry completes.
//   2. Non-Empty Payload Invariant: Every valid entry always has at least one
//      set byte-enable bit (`|be_q[e] == 1'b1`).
//   3. Strict Ordering Isolation: Any `NC/IO`, `aq_rl`, or `Ztso` store waits
//      for `wcb_empty_o == 1'b1` (triggering immediate FIFO drain of all older
//      entries), allocates alone as a non-coalescable urgent draining entry,
//      and blocks younger enqueues until it finishes draining.
//   4. Stationary Payload / Compact Age Order: 512-bit line payloads never
//      shift; only the compact `WCB_ENTRIES * IDX_W`-bit FIFO age vector
//      `order_q` shifts on retirement, eliminating 512-bit shift muxes and
//      leaving `data_q`/`tag_q` reset-free for lean 55 nm area & high Fmax.
//   5. Zero `$dlatch`, zero `$div`/`$mod`, zero combinational `ready_i->ready_o`
//      path from downstream drain ports to upstream enqueue port.
//   6. Each drain selects one output before offering VALID. The owner stays
//      fixed until the line or last active beat handshakes. The receiving
//      adapter owns outstanding bus responses, write errors and fence
//      completion after this transfer. wcb_empty_o counts local entries.
//
// Compile-time Formal Negative-Control Mutant Hooks (all killed in
// `formal/wcb_coherence_ordering.sby`):
//   - `MOSAIC_WCB_MUTANT_DROP_OLD_BYTE`   : clobbers unwritten bytes on merge
//   - `MOSAIC_WCB_MUTANT_STALE_FWD`       : asserts full_fwd on partial overlap
//   - `MOSAIC_WCB_MUTANT_COALESCE_NC_IO`  : ignores enq_is_nc_io_i ordering
//   - `MOSAIC_WCB_MUTANT_IGNORE_EXT_SNOOP`: ignores external coherence snoops
//   - `MOSAIC_WCB_MUTANT_DUAL_DRAIN`      : exposes a line transfer to both sinks
// ============================================================================

`ifndef MOSAIC_WCB_SV_
`define MOSAIC_WCB_SV_

`default_nettype none

module mosaic_wcb #(
    parameter int unsigned WCB_ENTRIES   = 4,
    parameter int unsigned PA_W          = 56,
    parameter bit          BEAT_DRAIN_EN = 1'b1,
    parameter int unsigned LINE_WORDS    = 8,   // 8 x 8B = 64B cache line
    parameter int unsigned IDLE_THRESH   = 8,   // idle cycles before proactive drain
    localparam int unsigned WORD_BYTES   = 8,
    localparam int unsigned LINE_BYTES   = LINE_WORDS * WORD_BYTES,
    localparam int unsigned LINE_BITS    = LINE_BYTES * 8,
    localparam int unsigned WORD_IDX_W   = $clog2(LINE_WORDS),
    localparam int unsigned CL_OFF_W     = WORD_IDX_W + 3,
    localparam int unsigned TAG_W        = PA_W - CL_OFF_W,
    localparam int unsigned CNT_W        = $clog2(WCB_ENTRIES + 1),
    localparam int unsigned IDX_W        = $clog2(WCB_ENTRIES),
    localparam int unsigned IDLE_CNT_W   = (IDLE_THRESH <= 1) ? 1 : $clog2(IDLE_THRESH + 1)
) (
    input  logic                        clk,
    input  logic                        rst,

    // ------------------------------------------------------ Enqueue Interface
    input  logic                        enq_valid_i,
    output logic                        enq_ready_o,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [PA_W-1:0]             enq_pa_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [63:0]                 enq_data_i,
    input  logic [7:0]                  enq_be_i,
    input  logic                        enq_is_nc_io_i,
    input  logic                        enq_is_aq_rl_i,
    input  logic                        enq_ztso_i,

    // ----------------------------------------------------- Proactive Drain Ctrl
    input  logic                        idle_drain_en_i,
    input  logic                        drain_hint_i,

    // --------------------------------------- Younger-Load Snoop & Forwarding
    input  logic                        ld_snoop_valid_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [PA_W-1:0]             ld_snoop_pa_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [7:0]                  ld_snoop_be_i,
    output logic                        ld_snoop_hit_line_o,
    output logic                        ld_snoop_hit_word_o,
    output logic                        ld_snoop_full_fwd_o,
    output logic [63:0]                 ld_snoop_fwd_data_o,
    output logic                        ld_snoop_partial_hazard_o,

    // ---------------------------- External Snoop & Global Coherence Barrier
    input  logic                        ext_snoop_valid_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [PA_W-1:0]             ext_snoop_pa_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic                        ext_snoop_hit_o,
    input  logic                        drain_all_i,

    // ------------------------------------------- 64B Full-Line Drain Output
    output logic                        drain_line_valid_o,
    input  logic                        drain_line_ready_i,
    output logic [PA_W-1:CL_OFF_W]      drain_line_pa_o,
    output logic [LINE_BITS-1:0]        drain_line_data_o,
    output logic [LINE_BYTES-1:0]       drain_line_be_o,
    output logic                        drain_line_full_o,
    output logic                        drain_line_nc_io_o,
    output logic                        drain_line_aq_rl_o,

    // ----------------------------- 8B Active-Beat Serialized Helper Output
    output logic                        drain_beat_valid_o,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                        drain_beat_ready_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [PA_W-1:0]             drain_beat_pa_o,
    output logic [63:0]                 drain_beat_data_o,
    output logic [7:0]                  drain_beat_be_o,
    output logic                        drain_beat_last_o,
    output logic                        drain_beat_full_line_o,
    output logic                        drain_beat_nc_io_o,
    output logic                        drain_beat_aq_rl_o,

`ifdef FORMAL
    // --------------------------------------------- Formal Observability Ports
    output logic [WCB_ENTRIES-1:0]            f_valid_o,
    output logic [WCB_ENTRIES*TAG_W-1:0]      f_tag_flat_o,
    output logic [WCB_ENTRIES*LINE_BITS-1:0]  f_data_flat_o,
    output logic [WCB_ENTRIES*LINE_BYTES-1:0] f_be_flat_o,
    output logic [WCB_ENTRIES-1:0]            f_full_line_o,
    output logic [WCB_ENTRIES-1:0]            f_urgent_o,
    output logic [WCB_ENTRIES-1:0]            f_strict_o,
    output logic [WCB_ENTRIES-1:0]            f_nc_io_o,
    output logic [WCB_ENTRIES-1:0]            f_aq_rl_o,
    output logic [WCB_ENTRIES*IDX_W-1:0]      f_order_flat_o,
    output logic                              f_drain_active_o,
    output logic [IDX_W-1:0]                  f_drain_idx_o,
    output logic [IDLE_CNT_W-1:0]             f_idle_cnt_o,
`endif

    // --------------------------------------------------- Status & Counters
    output logic                        wcb_empty_o,
    output logic                        wcb_full_o,
    output logic [CNT_W-1:0]            wcb_cnt_o,
    output logic [31:0]                 o_coalesce_ctr,
    output logic [31:0]                 o_full_line_drain_ctr,

    // Route sampled at selection, independently of either sink's READY.
    // Bit 0 routes a partial line to beats, bit 1 routes a full line to beats.
    // Line-only: 00 (default). Beat-only: 11. Partial beats/full line: 01.
    // BEAT_DRAIN_EN=0 always routes to the line port.
    input  logic [1:0]                  drain_beat_sel_i = 2'b00,

    // ----------------- Optional 2nd Younger-Load Snoop Port (Wave 27.2B)
    input  logic                        ld_snoop2_valid_i = 1'b0,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [PA_W-1:0]             ld_snoop2_pa_i    = '0,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [7:0]                  ld_snoop2_be_i    = 8'h00,
    output logic                        ld_snoop2_hit_line_o,
    output logic                        ld_snoop2_hit_word_o,
    output logic                        ld_snoop2_full_fwd_o,
    output logic [63:0]                 ld_snoop2_fwd_data_o,
    output logic                        ld_snoop2_partial_hazard_o,

    // -------- Line-Tag & Drain-Urgency Observability for Core Coherence
    output logic [WCB_ENTRIES-1:0]       wcb_line_valid_o,
    output logic [WCB_ENTRIES*TAG_W-1:0] wcb_line_tag_flat_o,
    output logic                         wcb_drain_urgent_o
);

  // ==========================================================================
  // Elaboration-time parameter legality guards (zero runtime $div/$mod)
  // ==========================================================================
  if ((WCB_ENTRIES < 2) || ((WCB_ENTRIES & (WCB_ENTRIES - 1)) != 0)) begin : gen_err_entries
    $error("mosaic_wcb: WCB_ENTRIES (%0d) must be a power of 2 >= 2", WCB_ENTRIES);
  end
  if ((LINE_WORDS < 2) || ((LINE_WORDS & (LINE_WORDS - 1)) != 0)) begin : gen_err_line_words
    $error("mosaic_wcb: LINE_WORDS (%0d) must be a power of 2 >= 2", LINE_WORDS);
  end
  if (PA_W <= CL_OFF_W) begin : gen_err_pa_w
    $error("mosaic_wcb: PA_W (%0d) must exceed CL_OFF_W (%0d)", PA_W, CL_OFF_W);
  end

  localparam logic [IDLE_CNT_W-1:0] IDLE_THRESH_LIM = IDLE_CNT_W'(IDLE_THRESH);

  // ==========================================================================
  // Architectural State
  // ==========================================================================
  // Control registers (synchronously reset)
  logic [WCB_ENTRIES-1:0]                    valid_q;
  logic [WCB_ENTRIES-1:0]                    full_line_q;
  logic [WCB_ENTRIES-1:0]                    urgent_q;
  logic [WCB_ENTRIES-1:0]                    strict_q;
  logic [WCB_ENTRIES-1:0]                    nc_io_q;
  logic [WCB_ENTRIES-1:0]                    aq_rl_q;
  logic [WCB_ENTRIES-1:0][LINE_BYTES-1:0]    be_q;
  logic [WCB_ENTRIES-1:0][IDX_W-1:0]         order_q; // [0]=oldest .. [cnt_q-1]=youngest
  logic [CNT_W-1:0]                          cnt_q;

  logic                                      drain_active_q;
  logic [IDX_W-1:0]                          drain_idx_q;
  logic [1:0]                                drain_policy_q;
  logic                                      drain_to_beat_c;
  logic [IDLE_CNT_W-1:0]                     idle_cnt_q;

  logic [31:0]                               coalesce_ctr_q;
  logic [31:0]                               full_line_drain_ctr_q;

  // Payload registers (stationary, no sync reset for lean area & low reset fanout)
  logic [WCB_ENTRIES-1:0][TAG_W-1:0]         tag_q;
  logic [WCB_ENTRIES-1:0][LINE_BITS-1:0]     data_q;

  // ==========================================================================
  // Address Slicing & Status Outputs
  // ==========================================================================
  logic [TAG_W-1:0]      enq_tag_c;
  logic [WORD_IDX_W-1:0] enq_word_idx_c;
  logic [TAG_W-1:0]      ld_tag_c;
  logic [WORD_IDX_W-1:0] ld_word_idx_c;
  logic [TAG_W-1:0]      ld2_tag_c;
  logic [WORD_IDX_W-1:0] ld2_word_idx_c;
  logic [TAG_W-1:0]      ext_tag_c;

  assign enq_tag_c      = enq_pa_i[PA_W-1:CL_OFF_W];
  assign enq_word_idx_c = enq_pa_i[CL_OFF_W-1:3];
  assign ld_tag_c       = ld_snoop_pa_i[PA_W-1:CL_OFF_W];
  assign ld_word_idx_c  = ld_snoop_pa_i[CL_OFF_W-1:3];
  assign ld2_tag_c      = ld_snoop2_pa_i[PA_W-1:CL_OFF_W];
  assign ld2_word_idx_c = ld_snoop2_pa_i[CL_OFF_W-1:3];
  assign ext_tag_c      = ext_snoop_pa_i[PA_W-1:CL_OFF_W];

  assign wcb_empty_o           = (cnt_q == {CNT_W{1'b0}});
  assign wcb_full_o            = (cnt_q == CNT_W'(WCB_ENTRIES));
  assign wcb_cnt_o             = cnt_q;
  assign o_coalesce_ctr        = coalesce_ctr_q;
  assign o_full_line_drain_ctr = full_line_drain_ctr_q;
  assign wcb_line_valid_o      = valid_q;
  assign wcb_drain_urgent_o    = drain_active_q && (urgent_q[drain_idx_q] || strict_q[drain_idx_q]);
  always_comb begin : comb_line_tag_obs
    for (int unsigned e = 0; e < WCB_ENTRIES; e++) begin
      wcb_line_tag_flat_o[e * TAG_W +: TAG_W] = tag_q[e];
    end
  end

  // ==========================================================================
  // External Coherence Snoop Lookup (Combinational)
  // ==========================================================================
  logic [WCB_ENTRIES-1:0] ext_hit_vec_c;
  logic                   ext_snoop_en_c;

`ifdef MOSAIC_WCB_MUTANT_IGNORE_EXT_SNOOP
  // Negative-control mutant: ignore external snoop requests completely.
  assign ext_snoop_en_c = 1'b0;
`else
  assign ext_snoop_en_c = ext_snoop_valid_i;
`endif

  always_comb begin : comb_ext_snoop
    for (int unsigned e = 0; e < WCB_ENTRIES; e++) begin
      ext_hit_vec_c[e] = ext_snoop_en_c && valid_q[e] && (tag_q[e] == ext_tag_c);
    end
  end
  assign ext_snoop_hit_o = |ext_hit_vec_c;

  // ==========================================================================
  // Younger-Load Snoop & Byte-Exact Forwarding (Combinational)
  // ==========================================================================
  logic [WCB_ENTRIES-1:0] ld_hit_vec_c;
  logic [7:0]             ld_word_be_c;
  logic [63:0]            ld_word_data_c;
  logic                   ld_match_nc_io_c;

  always_comb begin : comb_ld_snoop
    ld_hit_vec_c     = '0;
    ld_word_be_c     = 8'h00;
    ld_word_data_c   = 64'h0;
    ld_match_nc_io_c = 1'b0;

    for (int unsigned e = 0; e < WCB_ENTRIES; e++) begin
      if (ld_snoop_valid_i && valid_q[e] && (tag_q[e] == ld_tag_c)) begin
        ld_hit_vec_c[e]  = 1'b1;
        // Unique Line Invariant guarantees ld_hit_vec_c is at most 1-hot.
        ld_word_be_c     = ld_word_be_c     | be_q[e][{ld_word_idx_c, 3'b000} +: 8];
        ld_word_data_c   = ld_word_data_c   | data_q[e][{ld_word_idx_c, 6'b000000} +: 64];
        ld_match_nc_io_c = ld_match_nc_io_c | nc_io_q[e];
      end
    end
  end

  assign ld_snoop_hit_line_o = |ld_hit_vec_c;
  assign ld_snoop_hit_word_o = ld_snoop_hit_line_o && ((ld_word_be_c & ld_snoop_be_i) != 8'h00);
  assign ld_snoop_fwd_data_o = ld_word_data_c;

`ifdef MOSAIC_WCB_MUTANT_STALE_FWD
  // Negative-control mutant: forward even on partial byte overlap.
  assign ld_snoop_full_fwd_o = ld_snoop_hit_word_o;
`else
  // Never forward from buffered NC/IO (MMIO) stores; require exact byte coverage.
  assign ld_snoop_full_fwd_o = ld_snoop_hit_word_o &&
                               !ld_match_nc_io_c &&
                               ((ld_word_be_c & ld_snoop_be_i) == ld_snoop_be_i);
`endif

  assign ld_snoop_partial_hazard_o = ld_snoop_hit_word_o && !ld_snoop_full_fwd_o;

  // Optional 2nd Combinational Younger-Load Snoop Port (dual-load core support)
  logic [WCB_ENTRIES-1:0] ld2_hit_vec_c;
  logic [7:0]             ld2_word_be_c;
  logic [63:0]            ld2_word_data_c;
  logic                   ld2_match_nc_io_c;

  always_comb begin : comb_ld_snoop2
    ld2_hit_vec_c     = '0;
    ld2_word_be_c     = 8'h00;
    ld2_word_data_c   = 64'h0;
    ld2_match_nc_io_c = 1'b0;

    for (int unsigned e = 0; e < WCB_ENTRIES; e++) begin
      if (ld_snoop2_valid_i && valid_q[e] && (tag_q[e] == ld2_tag_c)) begin
        ld2_hit_vec_c[e]  = 1'b1;
        ld2_word_be_c     = ld2_word_be_c     | be_q[e][{ld2_word_idx_c, 3'b000} +: 8];
        ld2_word_data_c   = ld2_word_data_c   | data_q[e][{ld2_word_idx_c, 6'b000000} +: 64];
        ld2_match_nc_io_c = ld2_match_nc_io_c | nc_io_q[e];
      end
    end
  end

  assign ld_snoop2_hit_line_o = |ld2_hit_vec_c;
  assign ld_snoop2_hit_word_o = ld_snoop2_hit_line_o && ((ld2_word_be_c & ld_snoop2_be_i) != 8'h00);
  assign ld_snoop2_fwd_data_o = ld2_word_data_c;

`ifdef MOSAIC_WCB_MUTANT_STALE_FWD
  assign ld_snoop2_full_fwd_o = ld_snoop2_hit_word_o;
`else
  assign ld_snoop2_full_fwd_o = ld_snoop2_hit_word_o &&
                                !ld2_match_nc_io_c &&
                                ((ld2_word_be_c & ld_snoop2_be_i) == ld_snoop2_be_i);
`endif

  assign ld_snoop2_partial_hazard_o = ld_snoop2_hit_word_o && !ld_snoop2_full_fwd_o;

  // ==========================================================================
  // Enqueue Classification & Handshake (Zero ready_i -> ready_o path)
  // ==========================================================================
  logic                   enq_is_strict_c;
  logic                   has_strict_c;
  logic [WCB_ENTRIES-1:0] enq_hit_vec_c;
  logic                   enq_hit_any_c;
  logic                   enq_hit_draining_c;
  logic                   enq_hit_open_c;
  logic [IDX_W-1:0]       enq_hit_idx_c;
  logic [IDX_W-1:0]       alloc_idx_c;
  logic                   enq_fire_c;
  logic                   enq_nonzero_be_c;
  logic                   enq_do_coalesce_c;
  logic                   enq_do_alloc_c;
  logic                   enq_strict_wait_c;
  logic                   enq_cap_evict_c;

`ifdef MOSAIC_WCB_MUTANT_COALESCE_NC_IO
  // Negative-control mutant: omit enq_is_nc_io_i from strict ordering guard.
  assign enq_is_strict_c = enq_is_aq_rl_i || enq_ztso_i;
`else
  assign enq_is_strict_c = enq_is_nc_io_i || enq_is_aq_rl_i || enq_ztso_i;
`endif

  assign has_strict_c     = |(valid_q & strict_q);
  assign enq_nonzero_be_c = |enq_be_i;

  always_comb begin : comb_enq_hit
    enq_hit_vec_c = '0;
    enq_hit_idx_c = '0;
    for (int unsigned e = 0; e < WCB_ENTRIES; e++) begin
      if (valid_q[e] && (tag_q[e] == enq_tag_c)) begin
        enq_hit_vec_c[e] = 1'b1;
        enq_hit_idx_c    = IDX_W'(e);
      end
    end
  end

  // Lowest free slot index for new allocation
  always_comb begin : comb_alloc_idx
    alloc_idx_c = '0;
    for (int unsigned e = WCB_ENTRIES; e > 0; e--) begin
      if (!valid_q[e - 1]) begin
        alloc_idx_c = IDX_W'(e - 1);
      end
    end
  end

  assign enq_hit_any_c      = |enq_hit_vec_c;
  assign enq_hit_draining_c = drain_active_q && enq_hit_vec_c[drain_idx_q];
  assign enq_hit_open_c     = enq_hit_any_c && !enq_hit_draining_c && !has_strict_c;

  always_comb begin : comb_enq_ready
    enq_ready_o = 1'b0;
    if (drain_all_i || ext_snoop_en_c || has_strict_c) begin
      enq_ready_o = 1'b0;
    end else if (enq_is_strict_c) begin
      enq_ready_o = wcb_empty_o;
    end else if (!enq_nonzero_be_c) begin
      enq_ready_o = 1'b1;
    end else if (enq_hit_draining_c) begin
      enq_ready_o = 1'b0;
    end else if (enq_hit_open_c) begin
      enq_ready_o = 1'b1;
    end else begin
      enq_ready_o = !wcb_full_o;
    end
  end

  assign enq_fire_c        = enq_valid_i && enq_ready_o;
  assign enq_do_coalesce_c = enq_fire_c && enq_nonzero_be_c && !enq_is_strict_c && enq_hit_open_c;
  assign enq_do_alloc_c    = enq_fire_c && enq_nonzero_be_c && (enq_is_strict_c || !enq_hit_any_c);

  // An incoming strict store waiting on older entries forces immediate FIFO drain
  assign enq_strict_wait_c = enq_valid_i && enq_is_strict_c && !wcb_empty_o && !has_strict_c;
  // An incoming cacheable miss while full triggers FIFO age eviction of oldest entry
  assign enq_cap_evict_c   = enq_valid_i && !enq_is_strict_c && enq_nonzero_be_c &&
                             !drain_all_i && !ext_snoop_en_c && !has_strict_c &&
                             wcb_full_o && !enq_hit_any_c;

  // ==========================================================================
  // Dual Drain Output Ports (64B Full-Line + Optional 8B Active-Beat Helper)
  // ==========================================================================
  logic [LINE_BYTES-1:0]  drain_cur_be_c;
  logic [LINE_BITS-1:0]   drain_cur_data_c;
  logic [TAG_W-1:0]       drain_cur_tag_c;
  logic                   drain_cur_full_c;
  logic                   drain_cur_nc_io_c;
  logic                   drain_cur_aq_rl_c;

  assign drain_cur_be_c    = be_q[drain_idx_q];
  assign drain_cur_data_c  = data_q[drain_idx_q];
  assign drain_cur_tag_c   = tag_q[drain_idx_q];
  assign drain_cur_full_c  = full_line_q[drain_idx_q];
  assign drain_cur_nc_io_c = nc_io_q[drain_idx_q];
  assign drain_cur_aq_rl_c = aq_rl_q[drain_idx_q];

  // The locked entry retains its original full-line flag through every beat.
  // Both policy and classification are registered before either sink sees VALID.
  assign drain_to_beat_c    = BEAT_DRAIN_EN && drain_policy_q[drain_cur_full_c];
  assign drain_line_valid_o = drain_active_q && !drain_to_beat_c;
  assign drain_line_pa_o    = drain_cur_tag_c;
  assign drain_line_data_o  = drain_cur_data_c;
  assign drain_line_be_o    = drain_cur_be_c;
  assign drain_line_full_o  = drain_cur_full_c;
  assign drain_line_nc_io_o = drain_cur_nc_io_c;
  assign drain_line_aq_rl_o = drain_cur_aq_rl_c;

  logic                   line_fire_c;
  logic                   beat_fire_c;
  logic                   beat_last_c;
  logic [WORD_IDX_W-1:0]  beat_word_idx_c;
  logic                   drain_done_c;

  assign line_fire_c = drain_line_valid_o && drain_line_ready_i;

  if (BEAT_DRAIN_EN) begin : gen_beat_drain
    logic [LINE_WORDS-1:0] word_active_c;
    logic [LINE_WORDS-1:0] first_active_oh_c;

    always_comb begin : comb_beat_sel
      for (int unsigned w = 0; w < LINE_WORDS; w++) begin
        word_active_c[w] = |drain_cur_be_c[w * WORD_BYTES +: WORD_BYTES];
      end
      // Isolate lowest active word bit (zero $div/$mod)
      first_active_oh_c = word_active_c & (~word_active_c + {{(LINE_WORDS-1){1'b0}}, 1'b1});

      beat_word_idx_c = '0;
      for (int unsigned w = LINE_WORDS; w > 0; w--) begin
        if (word_active_c[w - 1]) begin
          beat_word_idx_c = WORD_IDX_W'(w - 1);
        end
      end
    end

    assign beat_last_c            = drain_active_q && (word_active_c == first_active_oh_c) && (|word_active_c);
`ifdef MOSAIC_WCB_MUTANT_DUAL_DRAIN
    // Negative control: the beat sink can consume a line-port transaction.
    assign drain_beat_valid_o     = drain_active_q;
`else
    assign drain_beat_valid_o     = drain_active_q && drain_to_beat_c;
`endif
    assign drain_beat_pa_o        = {drain_cur_tag_c, beat_word_idx_c, 3'b000};
    assign drain_beat_data_o      = drain_cur_data_c[{beat_word_idx_c, 6'b000000} +: 64];
    assign drain_beat_be_o        = drain_cur_be_c[{beat_word_idx_c, 3'b000} +: 8];
    assign drain_beat_last_o      = beat_last_c;
    assign drain_beat_full_line_o = drain_cur_full_c;
    assign drain_beat_nc_io_o     = drain_cur_nc_io_c;
    assign drain_beat_aq_rl_o     = drain_cur_aq_rl_c;
    assign beat_fire_c            = drain_beat_valid_o && drain_beat_ready_i;
  end else begin : gen_no_beat_drain
    assign beat_word_idx_c        = '0;
    assign beat_last_c            = 1'b0;
    assign drain_beat_valid_o     = 1'b0;
    assign drain_beat_pa_o        = '0;
    assign drain_beat_data_o      = 64'h0;
    assign drain_beat_be_o        = 8'h00;
    assign drain_beat_last_o      = 1'b0;
    assign drain_beat_full_line_o = 1'b0;
    assign drain_beat_nc_io_o     = 1'b0;
    assign drain_beat_aq_rl_o     = 1'b0;
    assign beat_fire_c            = 1'b0;
  end

  assign drain_done_c = line_fire_c || (beat_fire_c && beat_last_c);

  // ==========================================================================
  // Next-State Entry Metadata, Compact FIFO Age Queue & Drain Arbiter
  // ==========================================================================
  logic [WCB_ENTRIES-1:0]                 valid_next_c;
  logic [WCB_ENTRIES-1:0]                 full_line_next_c;
  logic [WCB_ENTRIES-1:0]                 urgent_next_c;
  logic [WCB_ENTRIES-1:0]                 strict_next_c;
  logic [WCB_ENTRIES-1:0]                 nc_io_next_c;
  logic [WCB_ENTRIES-1:0]                 aq_rl_next_c;
  logic [WCB_ENTRIES-1:0][LINE_BYTES-1:0] be_next_c;
  logic [WCB_ENTRIES-1:0][IDX_W-1:0]      order_next_c;
  logic [CNT_W-1:0]                       cnt_next_c;

  logic                                   drain_active_next_c;
  logic [IDX_W-1:0]                       drain_idx_next_c;
  logic [IDLE_CNT_W-1:0]                  idle_cnt_next_c;
  logic                                   idle_timeout_c;

  assign idle_timeout_c = idle_drain_en_i && (idle_cnt_q >= IDLE_THRESH_LIM);

  always_comb begin : comb_next_state
    logic [WCB_ENTRIES-1:0][IDX_W-1:0] order_after_ret_v;
    logic [CNT_W-1:0]                  cnt_after_ret_v;
    logic                              seen_ret_v;
    logic                              pick_valid_v;
    logic [IDX_W-1:0]                  pick_idx_v;
    logic                              found_urgent_v;
    logic [IDX_W-1:0]                  urgent_idx_v;
    logic                              found_full_v;
    logic [IDX_W-1:0]                  full_idx_v;
    logic                              has_strict_next_v;
    logic [LINE_BYTES-1:0]             merged_be_v;

    // 1. Start from current registered state
    valid_next_c     = valid_q;
    full_line_next_c = full_line_q;
    urgent_next_c    = urgent_q;
    strict_next_c    = strict_q;
    nc_io_next_c     = nc_io_q;
    aq_rl_next_c     = aq_rl_q;
    be_next_c        = be_q;

    // 2. Flag urgent drain on external snoop hit or partial load forwarding hazard
    for (int unsigned e = 0; e < WCB_ENTRIES; e++) begin
      if (ext_hit_vec_c[e] ||
          (ld_snoop_partial_hazard_o  && ld_hit_vec_c[e]) ||
          (ld_snoop2_partial_hazard_o && ld2_hit_vec_c[e])) begin
        urgent_next_c[e] = 1'b1;
      end
    end

    // 3. Apply drain retirement or partial beat clear
    if (drain_done_c) begin
      valid_next_c[drain_idx_q]     = 1'b0;
      full_line_next_c[drain_idx_q] = 1'b0;
      urgent_next_c[drain_idx_q]    = 1'b0;
      strict_next_c[drain_idx_q]    = 1'b0;
      nc_io_next_c[drain_idx_q]     = 1'b0;
      aq_rl_next_c[drain_idx_q]     = 1'b0;
      be_next_c[drain_idx_q]        = '0;
    end else if (beat_fire_c) begin
      be_next_c[drain_idx_q][{beat_word_idx_c, 3'b000} +: 8] = 8'h00;
    end

    // 4. Apply enqueue coalesce or new allocation
    merged_be_v = '0;
    if (enq_do_coalesce_c) begin
      merged_be_v = be_q[enq_hit_idx_c];
      merged_be_v[{enq_word_idx_c, 3'b000} +: 8] =
          merged_be_v[{enq_word_idx_c, 3'b000} +: 8] | enq_be_i;
      be_next_c[enq_hit_idx_c]        = merged_be_v;
      full_line_next_c[enq_hit_idx_c] = &merged_be_v;
    end else if (enq_do_alloc_c) begin
      valid_next_c[alloc_idx_c]     = 1'b1;
      full_line_next_c[alloc_idx_c] = 1'b0; // LINE_WORDS >= 2 -> single 8B store is never full line
      urgent_next_c[alloc_idx_c]    = enq_is_strict_c;
      strict_next_c[alloc_idx_c]    = enq_is_strict_c;
      nc_io_next_c[alloc_idx_c]     = enq_is_nc_io_i;
      aq_rl_next_c[alloc_idx_c]     = enq_is_aq_rl_i;
      be_next_c[alloc_idx_c]        = '0;
      be_next_c[alloc_idx_c][{enq_word_idx_c, 3'b000} +: 8] = enq_be_i;
    end

    // 5. Update compact FIFO age order vector (only WCB_ENTRIES * IDX_W bits shift)
    order_after_ret_v = order_q;
    cnt_after_ret_v   = cnt_q;
    seen_ret_v        = 1'b0;

    if (drain_done_c) begin
      for (int unsigned p = 0; p < WCB_ENTRIES; p++) begin
        if (CNT_W'(p) < cnt_q) begin
          if (order_q[p] == drain_idx_q) begin
            seen_ret_v = 1'b1;
          end
          if (seen_ret_v) begin
            if ((p + 1) < WCB_ENTRIES) begin
              order_after_ret_v[p] = order_q[p + 1];
            end else begin
              order_after_ret_v[p] = '0;
            end
          end else begin
            order_after_ret_v[p] = order_q[p];
          end
        end else begin
          order_after_ret_v[p] = '0;
        end
      end
      cnt_after_ret_v = cnt_q - CNT_W'(1);
      // Zero vacated top slot cleanly
      if (cnt_after_ret_v < CNT_W'(WCB_ENTRIES)) begin
        order_after_ret_v[cnt_after_ret_v[IDX_W-1:0]] = '0;
      end
    end

    order_next_c = order_after_ret_v;
    cnt_next_c   = cnt_after_ret_v;
    if (enq_do_alloc_c) begin
      order_next_c[cnt_after_ret_v[IDX_W-1:0]] = alloc_idx_c;
      cnt_next_c                               = cnt_after_ret_v + CNT_W'(1);
    end

    // 6. Drain Selection Arbiter (when idle or current drain finishes this cycle)
    pick_valid_v   = 1'b0;
    pick_idx_v     = '0;
    found_urgent_v = 1'b0;
    urgent_idx_v   = '0;
    found_full_v   = 1'b0;
    full_idx_v     = '0;

    // Scan in oldest-to-youngest FIFO order (first match wins -> oldest)
    for (int unsigned p = 0; p < WCB_ENTRIES; p++) begin
      if (CNT_W'(p) < cnt_next_c) begin
        if (!found_urgent_v && urgent_next_c[order_next_c[p]]) begin
          found_urgent_v = 1'b1;
          urgent_idx_v   = order_next_c[p];
        end
        if (!found_full_v && full_line_next_c[order_next_c[p]]) begin
          found_full_v = 1'b1;
          full_idx_v   = order_next_c[p];
        end
      end
    end

    has_strict_next_v = |(valid_next_c & strict_next_c);

    if (cnt_next_c != {CNT_W{1'b0}}) begin
      if (drain_all_i || enq_strict_wait_c || has_strict_next_v) begin
        // Strict FIFO age order drain for coherence barriers, waiting strict stores,
        // or any resident strict (AQ/RL/NC/IO/Ztso) entry so younger lines never overtake!
        pick_valid_v = 1'b1;
        pick_idx_v   = order_next_c[0];
      end else if (found_urgent_v) begin
        // Urgent entries: external snoop hit, partial load hazard, or strict store
        pick_valid_v = 1'b1;
        pick_idx_v   = urgent_idx_v;
      end else if (found_full_v) begin
        // High-priority zero-read-allocate 64B full-line drain
        pick_valid_v = 1'b1;
        pick_idx_v   = full_idx_v;
      end else if (enq_cap_evict_c || drain_hint_i || idle_timeout_c) begin
        // FIFO age eviction on full miss, explicit drain hint, or idle timeout
        pick_valid_v = 1'b1;
        pick_idx_v   = order_next_c[0];
      end
    end

    if (drain_active_q && !drain_done_c) begin
      // Continue draining the currently locked entry
      drain_active_next_c = 1'b1;
      drain_idx_next_c    = drain_idx_q;
    end else begin
      drain_active_next_c = pick_valid_v;
      drain_idx_next_c    = pick_idx_v;
    end

    // 7. Proactive Idle Drain Counter (registered predicates for high Fmax)
    if (wcb_empty_o || enq_fire_c || drain_active_q || !idle_drain_en_i) begin
      idle_cnt_next_c = '0;
    end else if (idle_cnt_q < IDLE_THRESH_LIM) begin
      idle_cnt_next_c = idle_cnt_q + IDLE_CNT_W'(1);
    end else begin
      idle_cnt_next_c = idle_cnt_q;
    end
  end

  // ==========================================================================
  // Sequential Registers (Control with sync reset; Payload reset-free)
  // ==========================================================================
  always_ff @(posedge clk) begin
    if (rst) begin
      valid_q               <= '0;
      full_line_q           <= '0;
      urgent_q              <= '0;
      strict_q              <= '0;
      nc_io_q               <= '0;
      aq_rl_q               <= '0;
      be_q                  <= '0;
      order_q               <= '0;
      cnt_q                 <= '0;
      drain_active_q        <= 1'b0;
      drain_idx_q           <= '0;
      drain_policy_q        <= 2'b00;
      idle_cnt_q            <= '0;
      coalesce_ctr_q        <= 32'd0;
      full_line_drain_ctr_q <= 32'd0;
    end else begin
      valid_q        <= valid_next_c;
      full_line_q    <= full_line_next_c;
      urgent_q       <= urgent_next_c;
      strict_q       <= strict_next_c;
      nc_io_q        <= nc_io_next_c;
      aq_rl_q        <= aq_rl_next_c;
      be_q           <= be_next_c;
      order_q        <= order_next_c;
      cnt_q          <= cnt_next_c;
      drain_active_q <= drain_active_next_c;
      drain_idx_q    <= drain_idx_next_c;
      if (!drain_active_q || drain_done_c) drain_policy_q <= drain_beat_sel_i;
      idle_cnt_q     <= idle_cnt_next_c;

      if (enq_do_coalesce_c) begin
        coalesce_ctr_q <= coalesce_ctr_q + 32'd1;
      end
      if (drain_done_c && drain_cur_full_c) begin
        full_line_drain_ctr_q <= full_line_drain_ctr_q + 32'd1;
      end
    end
  end

  // Reset-free stationary payload storage (writes only touched word/bytes)
  always_ff @(posedge clk) begin
    if (enq_do_coalesce_c) begin
`ifdef MOSAIC_WCB_MUTANT_DROP_OLD_BYTE
      // Negative-control mutant: overwrite entire 64b word, dropping old bytes.
      data_q[enq_hit_idx_c][{enq_word_idx_c, 6'b000000} +: 64] <= enq_data_i;
`else
      for (int unsigned b = 0; b < WORD_BYTES; b++) begin
        if (enq_be_i[b]) begin
          data_q[enq_hit_idx_c][{enq_word_idx_c, 3'(b), 3'b000} +: 8] <= enq_data_i[b * 8 +: 8];
        end
      end
`endif
    end else if (enq_do_alloc_c) begin
      tag_q[alloc_idx_c] <= enq_tag_c;
      for (int unsigned b = 0; b < WORD_BYTES; b++) begin
        if (enq_be_i[b]) begin
          data_q[alloc_idx_c][{enq_word_idx_c, 3'(b), 3'b000} +: 8] <= enq_data_i[b * 8 +: 8];
        end
      end
    end
  end

`ifdef FORMAL
  // ==========================================================================
  // Formal Observability Flattening
  // ==========================================================================
  assign f_valid_o        = valid_q;
  assign f_full_line_o    = full_line_q;
  assign f_urgent_o       = urgent_q;
  assign f_strict_o       = strict_q;
  assign f_nc_io_o        = nc_io_q;
  assign f_aq_rl_o        = aq_rl_q;
  assign f_drain_active_o = drain_active_q;
  assign f_drain_idx_o    = drain_idx_q;
  assign f_idle_cnt_o     = idle_cnt_q;

  always_comb begin : comb_formal_obs
    for (int unsigned e = 0; e < WCB_ENTRIES; e++) begin
      f_tag_flat_o[e * TAG_W +: TAG_W]               = tag_q[e];
      f_data_flat_o[e * LINE_BITS +: LINE_BITS]      = data_q[e];
      f_be_flat_o[e * LINE_BYTES +: LINE_BYTES]      = be_q[e];
      f_order_flat_o[e * IDX_W +: IDX_W]             = order_q[e];
    end
  end
`endif

endmodule

`default_nettype wire
`endif // MOSAIC_WCB_SV_
