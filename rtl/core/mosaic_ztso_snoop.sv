// ============================================================================
// mosaic_ztso_snoop -- Dynamic per-hart / per-pack Ztso load-load snoop-
// violation replay engine (Wave 13B-1a).
//
// Tracks speculatively executed, unretired loads at cache-line granularity
// (`PA_W - CL_OFF_W` tag bits) and compares incoming cross-hart snoop
// invalidations / local evictions against active speculative loads ONLY when
// `ztso_en_i == 1'b1`.
//
// Zero-overhead RVWMO guarantee:
//   When `ztso_en_i == 1'b0` (default RVA23 `mode_key == 0`), tracked valid
//   bits are cleared, bulk payload arrays are write-disabled (0% switching
//   activity), and `ztso_replay_valid_o` is hard-masked to 1'b0.
//
// Negative-control mutant hook:
//   -DMOSAIC_ZTSO_MUTANT_SKIP_SNOOP_REPLAY suppresses replay assertion on
//   matching snoops; formal/ztso_lq_snoop.sby proves this mutant is KILLED.
// ============================================================================
`ifndef MOSAIC_ZTSO_SNOOP_SV_
`define MOSAIC_ZTSO_SNOOP_SV_
`default_nettype none

module mosaic_ztso_snoop #(
    parameter int unsigned LQ_DEPTH    = 16,
    parameter int unsigned ROB_W       = 6,
    parameter int unsigned PA_W        = 64,
    parameter int unsigned CL_OFF_W    = 6,
    // CONTRACT: circular modular age `rob - rob_head_i` wraps at `2**ROB_W`
    // (no generation bit), so `ROB_ENTRIES` MUST be a power of 2 equal to
    // `2**ROB_W` (e.g., 16/32/64; never a non-pow2 depth like 48).
    parameter int unsigned ROB_ENTRIES = (1 << ROB_W),
    localparam int unsigned LQ_IDX_W      = (LQ_DEPTH <= 1) ? 1 : $clog2(LQ_DEPTH),
    localparam int unsigned ZTSO_CL_TAG_W = PA_W - CL_OFF_W
) (
    input  logic                clk_i,
    input  logic                rst_i,

    // Dynamic per-hart / per-pack Ztso enable (0 = default RVWMO zero-overhead)
    input  logic                ztso_en_i,
    // Current ROB head index for circular modular age comparison
    input  logic [ROB_W-1:0]    rob_head_i,

    // Speculatively executed load registration (Port 0 + Port 1 dual-issue)
    input  logic                ld_exec_valid_i,
    input  logic [LQ_IDX_W-1:0] ld_exec_lq_idx_i,
    input  logic [ROB_W-1:0]    ld_exec_rob_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [PA_W-1:0]     ld_exec_pa_i,
    /* verilator lint_on UNUSEDSIGNAL */

    input  logic                ld_exec2_valid_i   = 1'b0,
    input  logic [LQ_IDX_W-1:0] ld_exec2_lq_idx_i  = '0,
    input  logic [ROB_W-1:0]    ld_exec2_rob_i     = '0,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [PA_W-1:0]     ld_exec2_pa_i      = '0,
    /* verilator lint_on UNUSEDSIGNAL */

    // In-order load retirement (clears tracked slot; immune to same-cycle snoop/evict)
    input  logic                ld_retire_valid_i,
    input  logic [LQ_IDX_W-1:0] ld_retire_lq_idx_i,
    input  logic [LQ_DEPTH-1:0] ld_retire_mask_i   = '0,

    // Pipeline flush / selective recovery (ld_flush_all_i=1 clears all;
    // ld_flush_all_i=0 clears entries with age >= dist(ld_flush_rob_i))
    input  logic                ld_flush_valid_i,
    input  logic                ld_flush_all_i,
    input  logic [ROB_W-1:0]    ld_flush_rob_i,

    // Cross-hart coherence snoop invalidation (Port 0) + local L1D/L0 eviction (Port 1)
    input  logic                snoop_inv_valid_i,
    input  logic                snoop_inv_all_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [PA_W-1:0]     snoop_inv_pa_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic                evict_inv_valid_i  = 1'b0,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [PA_W-1:0]     evict_inv_pa_i     = '0,
    /* verilator lint_on UNUSEDSIGNAL */

    // Registered oldest-violator replay output (strictly 0 when ztso_en_i == 0)
    output logic                ztso_replay_valid_o,
    output logic [ROB_W-1:0]    ztso_replay_rob_o,
    output logic [LQ_IDX_W-1:0] ztso_replay_lq_idx_o,
    output logic                ztso_snoop_busy_o,

    // Observability & telemetry
    output logic [LQ_DEPTH-1:0] tracked_valid_o,
`ifdef FORMAL
    output logic [LQ_DEPTH*ROB_W-1:0]         f_rob_flat_o,
    output logic [LQ_DEPTH*ZTSO_CL_TAG_W-1:0] f_tag_flat_o,
    output logic                              f_replay_valid_q_o,
    output logic [ROB_W-1:0]             f_replay_rob_q_o,
    output logic [LQ_IDX_W-1:0]          f_replay_idx_q_o,
`endif
    output logic [31:0]         replay_ctr_o
);

  localparam int unsigned N_POW2 = 1 << LQ_IDX_W;

  // Elaboration-time guard: modular age subtraction `rob - rob_head_i` requires
  // ROB_ENTRIES == 2**ROB_W (a non-power-of-two ROB would mis-order wrapped
  // indices without an explicit generation/phase bit).
  if (ROB_ENTRIES != (1 << ROB_W)) begin : gen_err_rob_pow2
    $error("mosaic_ztso_snoop: ROB_ENTRIES (%0d) must equal 2**ROB_W (%0d) for modular ROB age comparison",
           ROB_ENTRIES, (1 << ROB_W));
  end

  // Control registers (synchronously reset)
  logic [LQ_DEPTH-1:0] valid_q;
  logic                replay_valid_q;
  logic [31:0]         replay_ctr_q;

  // Bulk payload arrays (clock-only unreset FFs, guarded by reset-clean valid_q
  // and replay_valid_q, write-gated by ztso_en_i for 0% RVWMO switching power)
  logic [ROB_W-1:0]         rob_q    [0:LQ_DEPTH-1];
  logic [ZTSO_CL_TAG_W-1:0] cl_tag_q [0:LQ_DEPTH-1];
  logic [ROB_W-1:0]         replay_rob_q;
  logic [LQ_IDX_W-1:0]      replay_lq_idx_q;

  // Precomputed tags and modular ROB age distances
  logic [ZTSO_CL_TAG_W-1:0] exec_tag_c, exec2_tag_c;
  logic [ZTSO_CL_TAG_W-1:0] snoop_tag_c, evict_tag_c;
  logic [ROB_W-1:0]         flush_dist_c;
  logic [ROB_W-1:0]         exec_dist_c, exec2_dist_c;

  assign exec_tag_c   = ld_exec_pa_i[PA_W-1:CL_OFF_W];
  assign exec2_tag_c  = ld_exec2_pa_i[PA_W-1:CL_OFF_W];
  assign snoop_tag_c  = snoop_inv_pa_i[PA_W-1:CL_OFF_W];
  assign evict_tag_c  = evict_inv_pa_i[PA_W-1:CL_OFF_W];
  assign flush_dist_c = ld_flush_rob_i - rob_head_i;
  assign exec_dist_c  = ld_exec_rob_i  - rob_head_i;
  assign exec2_dist_c = ld_exec2_rob_i - rob_head_i;

  // Effective speculative load table for this cycle (incorporating same-cycle
  // flush, multi-way retire, and dual-port speculative load execute before matching).
  logic [LQ_DEPTH-1:0]      eff_valid_c;
  logic [ROB_W-1:0]         eff_rob_c    [0:LQ_DEPTH-1];
  logic [ROB_W-1:0]         eff_age_c    [0:LQ_DEPTH-1];
  logic [ZTSO_CL_TAG_W-1:0] eff_tag_c    [0:LQ_DEPTH-1];
  logic [LQ_DEPTH-1:0]      snoop_match_c;
  logic [LQ_DEPTH-1:0]      evict_match_c;
  logic [LQ_DEPTH-1:0]      snoop_hit_c;

  always_comb begin : comb_eff_and_snoop
    for (int unsigned i = 0; i < LQ_DEPTH; i++) begin
      logic [ROB_W-1:0] slot_dist_v;
      logic             slot_flushed_v;
      logic             exec_flushed_v, exec2_flushed_v;
      logic             ret_hit_v;
      slot_dist_v     = rob_q[i] - rob_head_i;
      slot_flushed_v  = ld_flush_valid_i && !ld_flush_all_i && (slot_dist_v  >= flush_dist_c);
      exec_flushed_v  = ld_flush_valid_i && !ld_flush_all_i && (exec_dist_c  >= flush_dist_c);
      exec2_flushed_v = ld_flush_valid_i && !ld_flush_all_i && (exec2_dist_c >= flush_dist_c);
      ret_hit_v       = (ld_retire_valid_i && (ld_retire_lq_idx_i == LQ_IDX_W'(i))) || ld_retire_mask_i[i];

      if (!ztso_en_i || (ld_flush_valid_i && ld_flush_all_i)) begin
        eff_valid_c[i] = 1'b0;
        eff_rob_c[i]   = rob_q[i];
        eff_tag_c[i]   = cl_tag_q[i];
      end else if (ret_hit_v) begin
        // A load retiring on this cycle leaves the speculative set and is immune.
        eff_valid_c[i] = 1'b0;
        eff_rob_c[i]   = rob_q[i];
        eff_tag_c[i]   = cl_tag_q[i];
      end else if (ld_exec_valid_i && (ld_exec_lq_idx_i == LQ_IDX_W'(i))) begin
        // Same-cycle speculative execution is checked against same-cycle snoops/evictions
        // to close any 1-cycle exec-vs-invalidation race window.
        eff_valid_c[i] = !exec_flushed_v;
        eff_rob_c[i]   = ld_exec_rob_i;
        eff_tag_c[i]   = exec_tag_c;
      end else if (ld_exec2_valid_i && (ld_exec2_lq_idx_i == LQ_IDX_W'(i))) begin
        eff_valid_c[i] = !exec2_flushed_v;
        eff_rob_c[i]   = ld_exec2_rob_i;
        eff_tag_c[i]   = exec2_tag_c;
      end else begin
        eff_valid_c[i] = valid_q[i] && !slot_flushed_v;
        eff_rob_c[i]   = rob_q[i];
        eff_tag_c[i]   = cl_tag_q[i];
      end

      eff_age_c[i] = eff_rob_c[i] - rob_head_i;
`ifdef MOSAIC_ZTSO_MUTANT_SKIP_SNOOP_REPLAY
      snoop_match_c[i] = 1'b0;
`else
      snoop_match_c[i] = ztso_en_i && snoop_inv_valid_i && eff_valid_c[i] &&
                         (snoop_inv_all_i || (eff_tag_c[i] == snoop_tag_c));
`endif
`ifdef MOSAIC_ZTSO_MUTANT_SKIP_EVICT_REPLAY
      evict_match_c[i] = 1'b0;
`else
      evict_match_c[i] = ztso_en_i && evict_inv_valid_i && eff_valid_c[i] &&
                         (eff_tag_c[i] == evict_tag_c);
`endif
      snoop_hit_c[i] = snoop_match_c[i] || evict_match_c[i];
    end
  end

  // Balanced O(log2 LQ_DEPTH) binary age-tournament tree: selects the oldest
  // matching speculative load (minimum modular ROB distance from rob_head_i,
  // breaking ties deterministically by lowest LQ index).
  logic                hit_any_raw_c;
  logic                hit_any_c;
  logic [LQ_IDX_W-1:0] oldest_idx_c;
  logic [ROB_W-1:0]    oldest_rob_c;
  logic [ROB_W-1:0]    oldest_age_c;

  always_comb begin : comb_oldest_tree
    logic [N_POW2-1:0]   cur_v, nxt_v;
    logic [LQ_IDX_W-1:0] cur_idx [0:N_POW2-1];
    logic [ROB_W-1:0]    cur_rob [0:N_POW2-1];
    logic [ROB_W-1:0]    cur_age [0:N_POW2-1];
    logic [LQ_IDX_W-1:0] nxt_idx [0:N_POW2-1];
    logic [ROB_W-1:0]    nxt_rob [0:N_POW2-1];
    logic [ROB_W-1:0]    nxt_age [0:N_POW2-1];

    cur_v = {N_POW2{1'b0}};
    nxt_v = {N_POW2{1'b0}};
    for (int unsigned k = 0; k < N_POW2; k = k + 1) begin
      if (k < LQ_DEPTH) begin
        cur_v[k]   = snoop_hit_c[k];
        cur_idx[k] = LQ_IDX_W'(k);
        cur_rob[k] = eff_rob_c[k];
        cur_age[k] = eff_age_c[k];
      end else begin
        cur_v[k]   = 1'b0;
        cur_idx[k] = {LQ_IDX_W{1'b0}};
        cur_rob[k] = {ROB_W{1'b0}};
        cur_age[k] = {ROB_W{1'b0}};
      end
      nxt_idx[k] = {LQ_IDX_W{1'b0}};
      nxt_rob[k] = {ROB_W{1'b0}};
      nxt_age[k] = {ROB_W{1'b0}};
    end

    for (int unsigned s = 0; s < LQ_IDX_W; s = s + 1) begin
      nxt_v = {N_POW2{1'b0}};
      for (int unsigned k = 0; k < (N_POW2 / 2); k = k + 1) begin
        logic l_v, r_v, pick_r;
        l_v = cur_v[2 * k];
        r_v = cur_v[2 * k + 1];
        if (l_v && r_v) begin
          pick_r = (cur_age[2 * k + 1] < cur_age[2 * k]) ||
                   ((cur_age[2 * k + 1] == cur_age[2 * k]) &&
                    (cur_idx[2 * k + 1] < cur_idx[2 * k]));
        end else begin
          pick_r = r_v && !l_v;
        end
        nxt_v[k]   = l_v || r_v;
        nxt_idx[k] = pick_r ? cur_idx[2 * k + 1] : cur_idx[2 * k];
        nxt_rob[k] = pick_r ? cur_rob[2 * k + 1] : cur_rob[2 * k];
        nxt_age[k] = pick_r ? cur_age[2 * k + 1] : cur_age[2 * k];
      end
      cur_v = nxt_v;
      for (int unsigned k = 0; k < N_POW2; k = k + 1) begin
        cur_idx[k] = nxt_idx[k];
        cur_rob[k] = nxt_rob[k];
        cur_age[k] = nxt_age[k];
      end
    end

    hit_any_raw_c = cur_v[0];
    oldest_idx_c  = cur_idx[0];
    oldest_rob_c  = cur_rob[0];
    oldest_age_c  = cur_age[0];
  end

  assign hit_any_c = hit_any_raw_c;

  // Synchronously reset control & valid state
  always_ff @(posedge clk_i) begin : ff_ctrl
    if (rst_i) begin
      valid_q        <= {LQ_DEPTH{1'b0}};
      replay_valid_q <= 1'b0;
      replay_ctr_q   <= 32'd0;
    end else if (!ztso_en_i) begin
      valid_q        <= {LQ_DEPTH{1'b0}};
      replay_valid_q <= 1'b0;
    end else begin
      replay_valid_q <= hit_any_c;
      if (hit_any_c) begin
        replay_ctr_q <= replay_ctr_q + 32'd1;
      end
      for (int unsigned i = 0; i < LQ_DEPTH; i++) begin
        // Self-clear the violating load and all younger speculative loads on
        // replay trigger so stale entries cannot double-replay.
        valid_q[i] <= eff_valid_c[i] && !(hit_any_c && (eff_age_c[i] >= oldest_age_c));
      end
    end
  end

  // Unreset bulk payload storage (0% switching power when ztso_en_i == 0)
  always_ff @(posedge clk_i) begin : ff_payload
    if (ztso_en_i) begin
      if (ld_exec_valid_i) begin
        rob_q[ld_exec_lq_idx_i]    <= ld_exec_rob_i;
        cl_tag_q[ld_exec_lq_idx_i] <= exec_tag_c;
      end
      if (ld_exec2_valid_i && !(ld_exec_valid_i && (ld_exec2_lq_idx_i == ld_exec_lq_idx_i))) begin
        rob_q[ld_exec2_lq_idx_i]    <= ld_exec2_rob_i;
        cl_tag_q[ld_exec2_lq_idx_i] <= exec2_tag_c;
      end
      if (hit_any_c) begin
        replay_rob_q    <= oldest_rob_c;
        replay_lq_idx_q <= oldest_idx_c;
      end
    end
  end

  // Outputs: strictly masked to 0 whenever ztso_en_i == 0
  assign ztso_replay_valid_o  = ztso_en_i && replay_valid_q;
  assign ztso_replay_rob_o    = ztso_replay_valid_o ? replay_rob_q    : {ROB_W{1'b0}};
  assign ztso_replay_lq_idx_o = ztso_replay_valid_o ? replay_lq_idx_q : {LQ_IDX_W{1'b0}};
  assign ztso_snoop_busy_o    = ztso_en_i && (hit_any_c || replay_valid_q);
  assign tracked_valid_o      = valid_q;
  assign replay_ctr_o         = replay_ctr_q;
`ifdef FORMAL
  assign f_replay_valid_q_o   = replay_valid_q;
  assign f_replay_rob_q_o     = replay_rob_q;
  assign f_replay_idx_q_o     = replay_lq_idx_q;
  always_comb begin : comb_formal_obs
    for (int unsigned i = 0; i < LQ_DEPTH; i++) begin
      f_rob_flat_o[i*ROB_W +: ROB_W]               = rob_q[i];
      f_tag_flat_o[i*ZTSO_CL_TAG_W +: ZTSO_CL_TAG_W] = cl_tag_q[i];
    end
  end
`endif

endmodule : mosaic_ztso_snoop

`default_nettype wire
`endif  // MOSAIC_ZTSO_SNOOP_SV_
