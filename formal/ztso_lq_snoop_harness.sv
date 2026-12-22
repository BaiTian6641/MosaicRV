// ============================================================================
// ztso_lq_snoop_harness -- SymbiYosys formal verification harness for
// rtl/core/lsu_cache/mosaic_ztso_snoop.sv (Wave 13B-1a + Wave 27 Phase 1B).
//
// Proves both BMC and unbounded k-induction (`mode prove`) for:
//   P1: RVWMO zero-overhead silence (ztso_en_i == 0 => 0 replay, 0 tracked)
//   P2: Soundness (no false-positive replay; reported slot/ROB/tag matched
//       either external snoop or local L1D/L0 eviction port)
//   P3: Completeness / Liveness (every unretired unflushed matching load on
//       Port 0 OR Port 1 triggers replay on BOTH snoop AND evict invalidations:
//       KILLS MOSAIC_ZTSO_MUTANT_SKIP_SNOOP_REPLAY and
//       MOSAIC_ZTSO_MUTANT_SKIP_EVICT_REPLAY)
//   P4: Oldest-violator optimality across both snoop and evict ports
//       (circular ROB age + LQ index tie-break)
//   P5: Multi-way retired load immunity (ld_retire_valid_i + 4-way ld_retire_mask_i)
//   P6: Full & partial flush immunity for dual-port loads
//   P7: Post-replay self-cleanup (violator + younger cleared; strictly older spared)
//   P8: Cache-line granule exactness (ignores low CL_OFF_W offset bits)
// ============================================================================
`default_nettype none

module ztso_lq_snoop_harness #(
    parameter int unsigned LQ_DEPTH = 4,
    parameter int unsigned ROB_W    = 4,
    parameter int unsigned PA_W     = 16,
    parameter int unsigned CL_OFF_W = 6,
    localparam int unsigned LQ_IDX_W = $clog2(LQ_DEPTH),
    localparam int unsigned CL_TAG_W = PA_W - CL_OFF_W
) (
    input  wire                clk_i,
    input  wire                rst_i,
    input  wire                ztso_en_i,
    input  wire [ROB_W-1:0]    rob_head_i,
    input  wire                ld_exec_valid_i,
    input  wire [LQ_IDX_W-1:0] ld_exec_lq_idx_i,
    input  wire [ROB_W-1:0]    ld_exec_rob_i,
    input  wire [PA_W-1:0]     ld_exec_pa_i,
    input  wire                ld_exec2_valid_i,
    input  wire [LQ_IDX_W-1:0] ld_exec2_lq_idx_i,
    input  wire [ROB_W-1:0]    ld_exec2_rob_i,
    input  wire [PA_W-1:0]     ld_exec2_pa_i,
    input  wire                ld_retire_valid_i,
    input  wire [LQ_IDX_W-1:0] ld_retire_lq_idx_i,
    input  wire [LQ_DEPTH-1:0] ld_retire_mask_i,
    input  wire                ld_flush_valid_i,
    input  wire                ld_flush_all_i,
    input  wire [ROB_W-1:0]    ld_flush_rob_i,
    input  wire                snoop_inv_valid_i,
    input  wire                snoop_inv_all_i,
    input  wire [PA_W-1:0]     snoop_inv_pa_i,
    input  wire                evict_inv_valid_i,
    input  wire [PA_W-1:0]     evict_inv_pa_i
);

  wire                ztso_replay_valid_o;
  wire [ROB_W-1:0]    ztso_replay_rob_o;
  wire [LQ_IDX_W-1:0] ztso_replay_lq_idx_o;
  wire                ztso_snoop_busy_o;
  wire [LQ_DEPTH-1:0]          tracked_valid_o;
  wire [LQ_DEPTH*ROB_W-1:0]    f_rob_flat_o;
  wire [LQ_DEPTH*CL_TAG_W-1:0] f_tag_flat_o;
  wire                         f_replay_valid_q_o;
  wire [ROB_W-1:0]             f_replay_rob_q_o;
  wire [LQ_IDX_W-1:0]          f_replay_idx_q_o;
  wire [31:0]                  replay_ctr_o;

  mosaic_ztso_snoop #(
      .LQ_DEPTH (LQ_DEPTH),
      .ROB_W    (ROB_W),
      .PA_W     (PA_W),
      .CL_OFF_W (CL_OFF_W)
  ) u_dut (
      .clk_i                (clk_i),
      .rst_i                (rst_i),
      .ztso_en_i            (ztso_en_i),
      .rob_head_i           (rob_head_i),
      .ld_exec_valid_i      (ld_exec_valid_i),
      .ld_exec_lq_idx_i     (ld_exec_lq_idx_i),
      .ld_exec_rob_i        (ld_exec_rob_i),
      .ld_exec_pa_i         (ld_exec_pa_i),
      .ld_exec2_valid_i     (ld_exec2_valid_i),
      .ld_exec2_lq_idx_i    (ld_exec2_lq_idx_i),
      .ld_exec2_rob_i       (ld_exec2_rob_i),
      .ld_exec2_pa_i        (ld_exec2_pa_i),
      .ld_retire_valid_i    (ld_retire_valid_i),
      .ld_retire_lq_idx_i   (ld_retire_lq_idx_i),
      .ld_retire_mask_i     (ld_retire_mask_i),
      .ld_flush_valid_i     (ld_flush_valid_i),
      .ld_flush_all_i       (ld_flush_all_i),
      .ld_flush_rob_i       (ld_flush_rob_i),
      .snoop_inv_valid_i    (snoop_inv_valid_i),
      .snoop_inv_all_i      (snoop_inv_all_i),
      .snoop_inv_pa_i       (snoop_inv_pa_i),
      .evict_inv_valid_i    (evict_inv_valid_i),
      .evict_inv_pa_i       (evict_inv_pa_i),
      .ztso_replay_valid_o  (ztso_replay_valid_o),
      .ztso_replay_rob_o    (ztso_replay_rob_o),
      .ztso_replay_lq_idx_o (ztso_replay_lq_idx_o),
      .ztso_snoop_busy_o    (ztso_snoop_busy_o),
      .tracked_valid_o      (tracked_valid_o),
      .f_rob_flat_o         (f_rob_flat_o),
      .f_tag_flat_o         (f_tag_flat_o),
      .f_replay_valid_q_o   (f_replay_valid_q_o),
      .f_replay_rob_q_o     (f_replay_rob_q_o),
      .f_replay_idx_q_o     (f_replay_idx_q_o),
      .replay_ctr_o         (replay_ctr_o)
  );

  // -----------------------------------------------------------------
  // Independent specification reference model & previous-cycle snapshot
  // -----------------------------------------------------------------
  reg                past_valid_q = 1'b0;
  reg [LQ_DEPTH-1:0] ref_valid_q  = {LQ_DEPTH{1'b0}};
  reg [ROB_W-1:0]    ref_rob_q    [0:LQ_DEPTH-1];
  reg [CL_TAG_W-1:0] ref_tag_q    [0:LQ_DEPTH-1];
  reg [31:0]         ref_ctr_q    = 32'd0;

  // Previous-cycle snapshot for 1-step inductive assertions
  reg                prev_rst_q       = 1'b1;
  reg                prev_ztso_en_q   = 1'b0;
  reg [ROB_W-1:0]    prev_rob_head_q  = {ROB_W{1'b0}};
  reg                prev_snoop_v_q   = 1'b0;
  reg                prev_snoop_all_q = 1'b0;
  reg [CL_TAG_W-1:0] prev_snoop_tag_q = {CL_TAG_W{1'b0}};
  reg                prev_evict_v_q   = 1'b0;
  reg [CL_TAG_W-1:0] prev_evict_tag_q = {CL_TAG_W{1'b0}};
  reg                prev_ret_v_q     = 1'b0;
  reg [LQ_IDX_W-1:0] prev_ret_idx_q   = {LQ_IDX_W{1'b0}};
  reg [LQ_DEPTH-1:0] prev_ret_mask_q  = {LQ_DEPTH{1'b0}};
  reg                prev_flush_v_q   = 1'b0;
  reg                prev_flush_all_q = 1'b0;
  reg [ROB_W-1:0]    prev_flush_dist_q = {ROB_W{1'b0}};
  reg [LQ_DEPTH-1:0] prev_eff_v_q     = {LQ_DEPTH{1'b0}};
  reg [ROB_W-1:0]    prev_eff_rob_q   [0:LQ_DEPTH-1];
  reg [ROB_W-1:0]    prev_eff_age_q   [0:LQ_DEPTH-1];
  reg [CL_TAG_W-1:0] prev_eff_tag_q   [0:LQ_DEPTH-1];
  reg [LQ_DEPTH-1:0] prev_hit_q       = {LQ_DEPTH{1'b0}};
  reg                prev_any_hit_q   = 1'b0;
  reg [ROB_W-1:0]    prev_min_age_q   = {ROB_W{1'b0}};
  reg [ROB_W-1:0]    prev_min_rob_q   = {ROB_W{1'b0}};
  reg [LQ_IDX_W-1:0] prev_min_idx_q   = {LQ_IDX_W{1'b0}};
  reg [LQ_DEPTH-1:0] prev_flushed_q   = {LQ_DEPTH{1'b0}};
  reg                prev_dual_exec_q = 1'b0;

  // Combinational golden specification for the current cycle
  reg [LQ_DEPTH-1:0] ref_eff_v_c;
  reg [ROB_W-1:0]    ref_eff_rob_c [0:LQ_DEPTH-1];
  reg [ROB_W-1:0]    ref_eff_age_c [0:LQ_DEPTH-1];
  reg [CL_TAG_W-1:0] ref_eff_tag_c [0:LQ_DEPTH-1];
  reg [LQ_DEPTH-1:0] ref_snoop_hit_c;
  reg [LQ_DEPTH-1:0] ref_evict_hit_c;
  reg [LQ_DEPTH-1:0] ref_hit_c;
  reg [LQ_DEPTH-1:0] ref_flushed_c;
  reg                ref_any_hit_c;
  reg [ROB_W-1:0]    ref_min_age_c;
  reg [ROB_W-1:0]    ref_min_rob_c;
  reg [LQ_IDX_W-1:0] ref_min_idx_c;

  wire [ROB_W-1:0]    flush_dist_w = ld_flush_rob_i - rob_head_i;
  wire [ROB_W-1:0]    exec_dist_w  = ld_exec_rob_i  - rob_head_i;
  wire [ROB_W-1:0]    exec2_dist_w = ld_exec2_rob_i - rob_head_i;
  wire [CL_TAG_W-1:0] exec_tag_w   = ld_exec_pa_i[PA_W-1:CL_OFF_W];
  wire [CL_TAG_W-1:0] exec2_tag_w  = ld_exec2_pa_i[PA_W-1:CL_OFF_W];
  wire [CL_TAG_W-1:0] snoop_tag_w  = snoop_inv_pa_i[PA_W-1:CL_OFF_W];
  wire [CL_TAG_W-1:0] evict_tag_w  = evict_inv_pa_i[PA_W-1:CL_OFF_W];

  integer i;
  always @* begin
    ref_any_hit_c = 1'b0;
    ref_min_age_c = {ROB_W{1'b1}};
    ref_min_rob_c = {ROB_W{1'b0}};
    ref_min_idx_c = {LQ_IDX_W{1'b0}};
    for (i = 0; i < LQ_DEPTH; i = i + 1) begin
      ref_eff_v_c[i]   = 1'b0;
      ref_eff_rob_c[i] = ref_rob_q[i];
      ref_eff_tag_c[i] = ref_tag_q[i];
      ref_flushed_c[i] = 1'b0;

      if (!ztso_en_i || (ld_flush_valid_i && ld_flush_all_i)) begin
        ref_eff_v_c[i]   = 1'b0;
        ref_flushed_c[i] = ld_flush_valid_i && ld_flush_all_i;
      end else if ((ld_retire_valid_i && (ld_retire_lq_idx_i == i[LQ_IDX_W-1:0])) ||
                   ld_retire_mask_i[i]) begin
        ref_eff_v_c[i] = 1'b0;
      end else if (ld_exec_valid_i && (ld_exec_lq_idx_i == i[LQ_IDX_W-1:0])) begin
        if (ld_flush_valid_i && !ld_flush_all_i && (exec_dist_w >= flush_dist_w)) begin
          ref_eff_v_c[i]   = 1'b0;
          ref_flushed_c[i] = 1'b1;
        end else begin
          ref_eff_v_c[i]   = 1'b1;
          ref_eff_rob_c[i] = ld_exec_rob_i;
          ref_eff_tag_c[i] = exec_tag_w;
        end
      end else if (ld_exec2_valid_i && (ld_exec2_lq_idx_i == i[LQ_IDX_W-1:0])) begin
        if (ld_flush_valid_i && !ld_flush_all_i && (exec2_dist_w >= flush_dist_w)) begin
          ref_eff_v_c[i]   = 1'b0;
          ref_flushed_c[i] = 1'b1;
        end else begin
          ref_eff_v_c[i]   = 1'b1;
          ref_eff_rob_c[i] = ld_exec2_rob_i;
          ref_eff_tag_c[i] = exec2_tag_w;
        end
      end else begin
        if (ref_valid_q[i] && ld_flush_valid_i && !ld_flush_all_i &&
            ((ref_rob_q[i] - rob_head_i) >= flush_dist_w)) begin
          ref_eff_v_c[i]   = 1'b0;
          ref_flushed_c[i] = 1'b1;
        end else begin
          ref_eff_v_c[i]   = ref_valid_q[i];
          ref_eff_rob_c[i] = ref_rob_q[i];
          ref_eff_tag_c[i] = ref_tag_q[i];
        end
      end

      ref_eff_age_c[i]   = ref_eff_rob_c[i] - rob_head_i;
      ref_snoop_hit_c[i] = ztso_en_i && snoop_inv_valid_i && ref_eff_v_c[i] &&
                           (snoop_inv_all_i || (ref_eff_tag_c[i] == snoop_tag_w));
      ref_evict_hit_c[i] = ztso_en_i && evict_inv_valid_i && ref_eff_v_c[i] &&
                           (ref_eff_tag_c[i] == evict_tag_w);
      ref_hit_c[i]       = ref_snoop_hit_c[i] || ref_evict_hit_c[i];

      if (ref_hit_c[i]) begin
        if (!ref_any_hit_c || (ref_eff_age_c[i] < ref_min_age_c)) begin
          ref_any_hit_c = 1'b1;
          ref_min_age_c = ref_eff_age_c[i];
          ref_min_rob_c = ref_eff_rob_c[i];
          ref_min_idx_c = i[LQ_IDX_W-1:0];
        end
      end
    end
  end

  integer j;
  always @(posedge clk_i) begin
    past_valid_q     <= 1'b1;
    prev_rst_q       <= rst_i;
    prev_ztso_en_q   <= ztso_en_i;
    prev_rob_head_q  <= rob_head_i;
    prev_snoop_v_q   <= snoop_inv_valid_i;
    prev_snoop_all_q <= snoop_inv_all_i;
    prev_snoop_tag_q <= snoop_tag_w;
    prev_evict_v_q   <= evict_inv_valid_i;
    prev_evict_tag_q <= evict_tag_w;
    prev_ret_v_q     <= ld_retire_valid_i;
    prev_ret_idx_q   <= ld_retire_lq_idx_i;
    prev_ret_mask_q  <= ld_retire_mask_i;
    prev_flush_v_q   <= ld_flush_valid_i;
    prev_flush_all_q <= ld_flush_all_i;
    prev_flush_dist_q <= flush_dist_w;
    prev_eff_v_q     <= ref_eff_v_c;
    prev_hit_q       <= ref_hit_c;
    prev_any_hit_q   <= ref_any_hit_c;
    prev_min_age_q   <= ref_min_age_c;
    prev_min_rob_q   <= ref_min_rob_c;
    prev_min_idx_q   <= ref_min_idx_c;
    prev_flushed_q   <= ref_flushed_c;
    prev_dual_exec_q <= ztso_en_i && ld_exec_valid_i && ld_exec2_valid_i &&
                        (ld_exec_lq_idx_i != ld_exec2_lq_idx_i);
    for (j = 0; j < LQ_DEPTH; j = j + 1) begin
      prev_eff_rob_q[j] <= ref_eff_rob_c[j];
      prev_eff_age_q[j] <= ref_eff_age_c[j];
      prev_eff_tag_q[j] <= ref_eff_tag_c[j];
    end

    if (rst_i) begin
      ref_valid_q <= {LQ_DEPTH{1'b0}};
      ref_ctr_q   <= 32'd0;
    end else if (!ztso_en_i) begin
      ref_valid_q <= {LQ_DEPTH{1'b0}};
    end else begin
      if (ref_any_hit_c) begin
        ref_ctr_q <= ref_ctr_q + 32'd1;
      end
      for (j = 0; j < LQ_DEPTH; j = j + 1) begin
        ref_valid_q[j] <= ref_eff_v_c[j] && !(ref_any_hit_c && (ref_eff_age_c[j] >= ref_min_age_c));
        if (ld_exec_valid_i && (ld_exec_lq_idx_i == j[LQ_IDX_W-1:0])) begin
          ref_rob_q[j] <= ld_exec_rob_i;
          ref_tag_q[j] <= exec_tag_w;
        end else if (ld_exec2_valid_i && (ld_exec2_lq_idx_i == j[LQ_IDX_W-1:0])) begin
          ref_rob_q[j] <= ld_exec2_rob_i;
          ref_tag_q[j] <= exec2_tag_w;
        end
      end
    end
  end

  // -----------------------------------------------------------------
  // Formal assumptions, inductive invariants, safety/liveness & covers
  // -----------------------------------------------------------------
  integer k;
  always @(posedge clk_i) begin
    if (!past_valid_q) begin
      assume(rst_i);
    end else begin
      assume(!rst_i);
    end

    // P1: RVWMO Zero-Overhead Silence (unconditional on every cycle)
    if (!ztso_en_i) begin
      assert(!ztso_replay_valid_o);
      assert(!ztso_snoop_busy_o);
      assert(ztso_replay_rob_o == {ROB_W{1'b0}});
      assert(ztso_replay_lq_idx_o == {LQ_IDX_W{1'b0}});
    end

    if (past_valid_q) begin
      // Inductive state-equivalence invariants (closes unbounded k-induction!)
      assert(tracked_valid_o == ref_valid_q);
      assert(replay_ctr_o == ref_ctr_q);
      assert(f_replay_valid_q_o == (!prev_rst_q && prev_ztso_en_q && prev_any_hit_q));
      if (f_replay_valid_q_o) begin
        assert(f_replay_rob_q_o == prev_min_rob_q);
        assert(f_replay_idx_q_o == prev_min_idx_q);
      end
      for (k = 0; k < LQ_DEPTH; k = k + 1) begin
        if (ref_valid_q[k]) begin
          assert(f_rob_flat_o[k*ROB_W +: ROB_W] == ref_rob_q[k]);
          assert(f_tag_flat_o[k*CL_TAG_W +: CL_TAG_W] == ref_tag_q[k]);
        end
      end

      if (!prev_rst_q) begin
        // P1b: When ztso_en_i was 0 on the prior cycle, zero loads remain tracked
        if (!prev_ztso_en_q) begin
          assert(tracked_valid_o == {LQ_DEPTH{1'b0}});
          assert(!ztso_replay_valid_o);
        end

        // P2: Soundness (no false-positive replay across snoop OR evict port)
        if (ztso_replay_valid_o) begin
          assert(ztso_en_i);
          assert(prev_ztso_en_q);
          assert(prev_snoop_v_q || prev_evict_v_q);
          assert(!(prev_flush_v_q && prev_flush_all_q));
          assert(prev_any_hit_q);
          assert(prev_eff_v_q[ztso_replay_lq_idx_o]);
          assert(prev_eff_rob_q[ztso_replay_lq_idx_o] == ztso_replay_rob_o);
          assert((prev_snoop_v_q && (prev_snoop_all_q || (prev_eff_tag_q[ztso_replay_lq_idx_o] == prev_snoop_tag_q))) ||
                 (prev_evict_v_q && (prev_eff_tag_q[ztso_replay_lq_idx_o] == prev_evict_tag_q)));
          assert(ztso_snoop_busy_o);
        end

        // P3: Completeness / Liveness for BOTH snoop and eviction ports!
        // KILLS both MOSAIC_ZTSO_MUTANT_SKIP_SNOOP_REPLAY and MOSAIC_ZTSO_MUTANT_SKIP_EVICT_REPLAY.
        if (ztso_en_i && prev_ztso_en_q && prev_any_hit_q) begin
          assert(ztso_replay_valid_o);
          assert(ztso_replay_rob_o == prev_min_rob_q);
          assert(ztso_replay_lq_idx_o == prev_min_idx_q);
        end

        // P4: Oldest-violator optimality across all matching slots (snoop + evict)
        if (ztso_replay_valid_o) begin
          for (k = 0; k < LQ_DEPTH; k = k + 1) begin
            if (prev_hit_q[k]) begin
              assert((ztso_replay_rob_o - prev_rob_head_q) <= prev_eff_age_q[k]);
              if ((ztso_replay_rob_o - prev_rob_head_q) == prev_eff_age_q[k]) begin
                assert(ztso_replay_lq_idx_o <= k[LQ_IDX_W-1:0]);
              end
            end
          end
        end

        // P5: Multi-way retired load immunity (single-port + mask)
        if (prev_ret_v_q) begin
          assert(!tracked_valid_o[prev_ret_idx_q]);
          if (ztso_replay_valid_o) begin
            assert(ztso_replay_lq_idx_o != prev_ret_idx_q);
          end
        end
        for (k = 0; k < LQ_DEPTH; k = k + 1) begin
          if (prev_ret_mask_q[k]) begin
            assert(!tracked_valid_o[k]);
            if (ztso_replay_valid_o) begin
              assert(ztso_replay_lq_idx_o != k[LQ_IDX_W-1:0]);
            end
          end
        end

        // P6: Full & partial flush immunity
        if (prev_flush_v_q && prev_flush_all_q) begin
          assert(tracked_valid_o == {LQ_DEPTH{1'b0}});
          assert(!ztso_replay_valid_o);
        end
        if (prev_flush_v_q && !prev_flush_all_q) begin
          for (k = 0; k < LQ_DEPTH; k = k + 1) begin
            if (prev_flushed_q[k]) begin
              assert(!tracked_valid_o[k]);
              if (ztso_replay_valid_o) begin
                assert(ztso_replay_lq_idx_o != k[LQ_IDX_W-1:0]);
              end
            end
          end
        end

        // P7: Post-replay self-cleanup (violator + younger cleared; strictly older spared)
        if (prev_ztso_en_q && prev_any_hit_q) begin
          for (k = 0; k < LQ_DEPTH; k = k + 1) begin
            if (prev_eff_v_q[k] && (prev_eff_age_q[k] >= prev_min_age_q)) begin
              assert(!tracked_valid_o[k]);
            end
            if (prev_eff_v_q[k] && (prev_eff_age_q[k] < prev_min_age_q)) begin
              assert(tracked_valid_o[k]);
            end
          end
        end

        // P8: Non-matching snoop/evict never triggers replay
        if (!prev_any_hit_q) begin
          assert(!ztso_replay_valid_o);
        end
      end
    end

    // Reachability covers (prove non-vacuous scenarios in `cover` task)
`ifdef FORMAL_COVER
    if (past_valid_q && !prev_rst_q) begin
      // C1: Normal snoop-triggered replay
      cover(ztso_replay_valid_o && prev_snoop_v_q && !prev_evict_v_q);
      // C2: Pure local L1D eviction-triggered replay (no external snoop)
      cover(ztso_replay_valid_o && prev_evict_v_q && !prev_snoop_v_q);
      // C3: Simultaneous snoop + evict hit -> oldest wins, strictly older non-matching survives
      cover(ztso_replay_valid_o && prev_snoop_v_q && prev_evict_v_q && (|tracked_valid_o) &&
            ((prev_hit_q & (prev_hit_q - {{(LQ_DEPTH-1){1'b0}}, 1'b1})) != {LQ_DEPTH{1'b0}}));
      // C4: Dual-port same-cycle load execute + multi-way retire mask
      cover(prev_dual_exec_q && (|prev_ret_mask_q) && (|tracked_valid_o));
      // C5: RVWMO suppression (matching snoop/evict while ztso_en_i == 0 produces 0 replay)
      cover(!ztso_en_i && (snoop_inv_valid_i || evict_inv_valid_i) && !ztso_replay_valid_o);
      // C6: Partial flush clears younger while sparing older tracked load
      cover(prev_flush_v_q && !prev_flush_all_q && (|prev_flushed_q) && (|tracked_valid_o));
    end
`endif
  end

endmodule : ztso_lq_snoop_harness

`default_nettype wire
