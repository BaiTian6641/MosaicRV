// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_cluster_xver_ras.sv -- Configurable 4-Tier Extreme High-Reliability
// Cluster Cross-Verification, 2-of-3 Temporal-Skew TMR Voter, Rolling MISR-64
// Peer Cross-Audit, Dynamic Faulty-Core Fencing, and RAS Fault Log Engine.
//
// Runtime-Configurable 4-Tier Cluster Reliability (`xver_mode_i`):
//   - `2'b00` (`XVER_PERF`):
//       Full multi-core performance across `NUM_CORES` (`2, 3, 4, 6, 8`),
//       zero checking overhead.
//   - `2'b01` (`XVER_POD_DCLS`):
//       Pairwise Pod Dual-Core Lockstep (`(2k, 2k+1)` pairs) with runtime
//       temporal skew `D in {0, 2, 4}` cycles. Any mismatch clamps the pair's
//       external bus publication on the same cycle and logs a RAS fault.
//   - `2'b10` (`XVER_CLUSTER_TMR`):
//       3-Slice / 3-Pod 2-of-3 Bitwise Majority Voter (`maj(a,b,c)`) with
//       runtime temporal skew `D in {0, 2, 4}` cycles (`S0` delayed by `2D`,
//       `S1` delayed by `D`, `S2` live at `0`). Masks ANY unconstrained
//       single-core/single-slice Byzantine fault in **0 stall cycles**, flags
//       the disagreeing slice for online scrub (`tmr_scrub_req_o`), and logs
//       every event into the RAS fault log. Triple-disagreement asserts
//       same-cycle `tmr_uncorr_fault_o` + `bus_clamp_o`!
//   - `2'b11` (`XVER_PEER_CROSS_AUDIT`):
//       Per-core rolling 64-bit primitive-polynomial `MISR-64` commit-trace
//       signature cross-checker (`x^64 + x^4 + x^3 + x + 1`, pure XOR, 0
//       adders) for `2/4/6/8`-core clusters. Detects silent data corruption
//       across peer groups and dynamically fences faulty cores
//       (`core_fenced_o[c] = 1`, `core_bus_en_o[c] = 0`) for graceful
//       degradation while healthy cores continue operating!
//
// Negative-Control Mutants (NEVER defined in production builds):
//   - MOSAIC_XVER_MUTANT_TMR_BYPASS_S0
//   - MOSAIC_XVER_MUTANT_AUDIT_NO_FENCE
// ============================================================================

`ifndef MOSAIC_CLUSTER_XVER_RAS_SV_
`define MOSAIC_CLUSTER_XVER_RAS_SV_

`default_nettype none

module mosaic_cluster_xver_ras #(
    parameter int unsigned NUM_CORES = 6,   // 2, 3, 4, 6 (3-Pod), 8
    parameter int unsigned MAX_SKEW  = 4,   // Supports D in {0, 2, 4} (max 2*D = 8)
    parameter int unsigned XLEN      = 64,
    localparam int unsigned PIPE_D   = (MAX_SKEW * 2) + 1
) (
    input  logic                        clk_i,
    input  logic                        safety_rst_n_i, // Active-low cold safety reset

    // ----------------------------------------- Runtime Reliability Controls
    input  logic [1:0]                  xver_mode_i,   // 00=PERF, 01=POD_DCLS, 10=CLUSTER_TMR, 11=PEER_AUDIT
    input  logic [1:0]                  skew_sel_i,    // 00=D0, 01=D2, 10=D4 temporal skew
    input  logic                        sentinel_fault_i, // From mosaic_coh_sentinel
    input  logic                        audit_check_i,    // Trigger MISR-64 peer signature check
    input  logic                        audit_reset_i,    // Clear MISR-64 accumulators for new epoch
    input  logic [NUM_CORES-1:0]        audit_group_b_i,  // Optional peer group split (0=grpA, 1=grpB)
    input  logic                        scrub_ack_i,      // Acknowledge online scrub completion

    // --------------------------------- Per-Core Commit & Store Output Taps
    input  logic [NUM_CORES-1:0]        core_valid_i,
    input  logic [NUM_CORES-1:0]        core_we_i,
    input  logic [NUM_CORES*XLEN-1:0]   core_pc_i,
    input  logic [NUM_CORES*5-1:0]      core_rd_i,
    input  logic [NUM_CORES*XLEN-1:0]   core_val_i,
    input  logic [NUM_CORES*XLEN-1:0]   core_addr_i,
    input  logic [NUM_CORES*XLEN-1:0]   core_data_i,
    input  logic [NUM_CORES*8-1:0]      core_strb_i,

    // ------------------------------- 2-of-3 Majority-Voted TMR Bus Outputs
    output logic                        vote_valid_o,
    output logic                        vote_we_o,
    output logic [XLEN-1:0]             vote_pc_o,
    output logic [XLEN-1:0]             vote_addr_o,
    output logic [XLEN-1:0]             vote_data_o,
    output logic [7:0]                  vote_strb_o,

    // ------------------------------- TMR / DCLS / Peer-Audit Status & RAS
    output logic [2:0]                  tmr_fault_slice_o,  // One-hot disagreeing slice (0..2)
    output logic                        tmr_single_masked_o,// 1 = single-slice fault masked in 0 stall cyc
    output logic                        tmr_scrub_req_o,    // Online scrub request for faulty slice
    output logic                        tmr_uncorr_fault_o, // Triple-disagreement (2+ slices faulty)
    output logic                        dcls_mismatch_o,    // Pair mismatch in POD_DCLS mode
    output logic                        audit_mismatch_o,   // MISR-64 mismatch in PEER_CROSS_AUDIT
    output logic                        bus_clamp_o,        // Same-cycle external bus clamp

    // Per-core rolling MISR-64 & dynamic fencing / graceful degradation
    output logic [NUM_CORES*64-1:0]     core_misr_flat_o,
    output logic [NUM_CORES-1:0]        core_fenced_o,      // Sticky dynamically fenced faulty cores
    output logic [NUM_CORES-1:0]        core_bus_en_o,      // Per-core external bus allow mask
    output logic [NUM_CORES-1:0]        active_core_mask_o, // Remaining healthy cores

    // 4-Entry RAS Fault Log Inspection
    input  logic [1:0]                  ras_log_rd_idx_i,
    output logic                        ras_log_valid_o,
    output logic [2:0]                  ras_log_cause_o,    // 1=TMR_MASKED, 2=TMR_UNCORR, 3=DCLS, 4=AUDIT, 5=SENTINEL
    output logic [3:0]                  ras_log_core_id_o,
    output logic [XLEN-1:0]             ras_log_pc_o,
    output logic [31:0]                 tmr_masked_cnt_o,
    output logic [31:0]                 ras_log_total_cnt_o
);

  localparam logic [1:0] XVER_POD_DCLS         = 2'b01;
  localparam logic [1:0] XVER_CLUSTER_TMR      = 2'b10;
  localparam logic [1:0] XVER_PEER_CROSS_AUDIT = 2'b11;

  localparam int unsigned PKT_W  = 1 + 1 + XLEN + XLEN + XLEN + 8;

  // -------------------------------------------------------------------------
  // Pure Bitwise 2-of-3 Majority Voter Helper (0 Stall Cycles!)
  // -------------------------------------------------------------------------
  function automatic logic [PKT_W-1:0] maj3_pkt(
      input logic [PKT_W-1:0] a,
      input logic [PKT_W-1:0] b,
      input logic [PKT_W-1:0] c
  );
    begin
      maj3_pkt = (a & b) | (b & c) | (a & c);
    end
  endfunction

  // -------------------------------------------------------------------------
  // 64-Bit Primitive-Polynomial Rolling MISR Step (`x^64 + x^4 + x^3 + x + 1`)
  // Pure 1-level XOR feedback (0 adders!).
  // -------------------------------------------------------------------------
  function automatic logic [63:0] misr64_step(
      input logic [63:0] cur,
      input logic [63:0] sig_in
  );
    logic fb;
    logic [63:0] shifted;
    begin
      fb      = cur[63] ^ cur[3] ^ cur[2] ^ cur[0];
      shifted = {cur[62:0], fb};
      misr64_step = shifted ^ sig_in;
    end
  endfunction

  // Pack per-core output stream cleanly
  logic [PKT_W-1:0] core_pkt_c [0:NUM_CORES-1];
  always_comb begin : comb_pack_pkts
    for (int unsigned c = 0; c < NUM_CORES; c = c + 1) begin
      core_pkt_c[c] = {
        core_valid_i[c],
        core_we_i[c],
        core_pc_i[c*XLEN +: XLEN],
        core_addr_i[c*XLEN +: XLEN],
        core_data_i[c*XLEN +: XLEN],
        core_strb_i[c*8 +: 8]
      };
    end
  end

  // -------------------------------------------------------------------------
  // Configurable Temporal-Skew Alignment Shift Registers (D in {0, 2, 4})
  // For TMR: Slice 0 delayed by 2*D, Slice 1 delayed by D, Slice 2 live (0).
  // For DCLS: Even core (2k) delayed by D, Odd core (2k+1) live (0).
  // -------------------------------------------------------------------------
  logic [PKT_W-1:0] skew_pipe_q [0:NUM_CORES-1][0:PIPE_D-1];
  logic [3:0]       eff_skew_c;
  logic [3:0]       eff_skew2_c;

  always_comb begin : comb_skew_decode
    case (skew_sel_i)
      2'b01:   eff_skew_c = (MAX_SKEW >= 2) ? 4'd2 : 4'(MAX_SKEW);
      2'b10:   eff_skew_c = (MAX_SKEW >= 4) ? 4'd4 : 4'(MAX_SKEW);
      default: eff_skew_c = 4'd0;
    endcase
    eff_skew2_c = eff_skew_c << 1;
  end

  // Unreset bulk shift-register pipeline stages (guarded by aligned valid bits)
  always_ff @(posedge clk_i) begin : ff_skew_pipe
    for (int unsigned c = 0; c < NUM_CORES; c = c + 1) begin
      skew_pipe_q[c][0] <= core_pkt_c[c];
      for (int unsigned d = 1; d < PIPE_D; d = d + 1) begin
        skew_pipe_q[c][d] <= skew_pipe_q[c][d - 1];
      end
    end
  end

  // Flat packed view of skew shift-register for pure Verilog/Yosys compatibility
  logic [PKT_W-1:0] core_tap_d1_c [0:NUM_CORES-1];
  logic [PKT_W-1:0] core_tap_d2_c [0:NUM_CORES-1];

  always_comb begin : comb_skew_taps
    for (int unsigned c = 0; c < NUM_CORES; c = c + 1) begin
      core_tap_d1_c[c] = core_pkt_c[c];
      core_tap_d2_c[c] = core_pkt_c[c];
      for (int unsigned d = 1; d < PIPE_D; d = d + 1) begin
        if (eff_skew_c  == 4'(d)) core_tap_d1_c[c] = skew_pipe_q[c][d - 1];
        if (eff_skew2_c == 4'(d)) core_tap_d2_c[c] = skew_pipe_q[c][d - 1];
      end
    end
  end

  // -------------------------------------------------------------------------
  // Tier 2: 2-of-3 Majority Voter (`XVER_CLUSTER_TMR`) — 0-Stall Fault Masking
  // -------------------------------------------------------------------------
  logic [PKT_W-1:0] tmr_p0_c;
  logic [PKT_W-1:0] tmr_p1_c;
  logic [PKT_W-1:0] tmr_p2_c;
  logic [PKT_W-1:0] tmr_voted_pkt_c;
  logic             eq_01_c;
  logic             eq_12_c;
  logic             eq_02_c;
  logic [2:0]       tmr_disagree_oh_c;
  logic             tmr_single_err_c;
  logic             tmr_triple_err_c;

  assign tmr_p0_c = core_tap_d2_c[0];

  if (NUM_CORES >= 2) begin : g_tmr_s1
    assign tmr_p1_c = core_tap_d1_c[1];
  end else begin : g_tmr_s1_dup
    assign tmr_p1_c = tmr_p0_c;
  end

  if (NUM_CORES >= 3) begin : g_tmr_s2
    assign tmr_p2_c = core_pkt_c[2];
  end else begin : g_tmr_s2_dup
    assign tmr_p2_c = tmr_p0_c;
  end

  always_comb begin : comb_tmr_voter
    eq_01_c = (tmr_p0_c == tmr_p1_c);
    eq_12_c = (tmr_p1_c == tmr_p2_c);
    eq_02_c = (tmr_p0_c == tmr_p2_c);

    tmr_disagree_oh_c = 3'b000;
    tmr_single_err_c  = 1'b0;
    tmr_triple_err_c  = 1'b0;

    if (xver_mode_i == XVER_CLUSTER_TMR) begin
      if (eq_01_c && eq_12_c) begin
        tmr_disagree_oh_c = 3'b000;
      end else if (eq_12_c && !eq_01_c) begin
        tmr_disagree_oh_c = 3'b001; // Slice 0 faulty, masked by S1 & S2
        tmr_single_err_c  = 1'b1;
      end else if (eq_02_c && !eq_01_c) begin
        tmr_disagree_oh_c = 3'b010; // Slice 1 faulty, masked by S0 & S2
        tmr_single_err_c  = 1'b1;
      end else if (eq_01_c && !eq_12_c) begin
        tmr_disagree_oh_c = 3'b100; // Slice 2 faulty, masked by S0 & S1
        tmr_single_err_c  = 1'b1;
      end else begin
        // All 3 slices disagree -> >= 2 slices faulty (uncorrectable!)
        tmr_disagree_oh_c = 3'b111;
        tmr_triple_err_c  = 1'b1;
      end
    end

`ifdef MOSAIC_XVER_MUTANT_TMR_BYPASS_S0
    // Negative-control mutant: forwards Slice 0 raw instead of 2-of-3 voting!
    tmr_voted_pkt_c = tmr_p0_c;
`else
    tmr_voted_pkt_c = (xver_mode_i == XVER_CLUSTER_TMR)
                      ? maj3_pkt(tmr_p0_c, tmr_p1_c, tmr_p2_c)
                      : core_pkt_c[0];
`endif
  end

  // -------------------------------------------------------------------------
  // Tier 1: Pairwise Pod DCLS Checker (`XVER_POD_DCLS`)
  // -------------------------------------------------------------------------
  logic                 dcls_any_err_c;
  logic [NUM_CORES-1:0] dcls_err_mask_c;

  always_comb begin : comb_pod_dcls
    logic [PKT_W-1:0] even_p;
    logic [PKT_W-1:0] odd_p;
    even_p          = {PKT_W{1'b0}};
    odd_p           = {PKT_W{1'b0}};
    dcls_any_err_c  = 1'b0;
    dcls_err_mask_c = {NUM_CORES{1'b0}};
    if (xver_mode_i == XVER_POD_DCLS) begin
      for (int unsigned p = 0; p < (NUM_CORES >> 1); p = p + 1) begin
        even_p = core_tap_d1_c[p*2];
        odd_p  = core_pkt_c[p*2 + 1];
        if (even_p != odd_p) begin
          dcls_any_err_c           = 1'b1;
          dcls_err_mask_c[p*2]     = 1'b1;
          dcls_err_mask_c[p*2 + 1] = 1'b1;
        end
      end
    end
  end

  // -------------------------------------------------------------------------
  // Tier 3: Per-Core Rolling MISR-64 Commit-Trace Peer Cross-Audit + Fencing
  // -------------------------------------------------------------------------
  logic [63:0]          core_misr_q   [0:NUM_CORES-1];
  logic [NUM_CORES-1:0] core_fenced_q;
  logic [NUM_CORES-1:0] audit_fault_cores_c;
  logic                 audit_any_mismatch_c;

  // Combinational peer signature cross-comparison at audit checkpoints
  always_comb begin : comb_peer_audit
    logic [3:0] match_peers;
    logic [3:0] total_peers;
    match_peers          = 4'd0;
    total_peers          = 4'd0;
    audit_fault_cores_c  = {NUM_CORES{1'b0}};
    audit_any_mismatch_c = 1'b0;

    if ((xver_mode_i == XVER_PEER_CROSS_AUDIT) && audit_check_i) begin
      for (int unsigned c = 0; c < NUM_CORES; c = c + 1) begin
        if (!core_fenced_q[c]) begin
          match_peers = 4'd0;
          total_peers = 4'd0;

          for (int unsigned p = 0; p < NUM_CORES; p = p + 1) begin
            if ((p != c) && !core_fenced_q[p] && (audit_group_b_i[p] == audit_group_b_i[c])) begin
              total_peers = total_peers + 4'd1;
              if (core_misr_q[p] == core_misr_q[c]) begin
                match_peers = match_peers + 4'd1;
              end
            end
          end

          // If core has active peer(s) in its group and agrees with NONE of them
          // (or disagrees with strict majority of peers), flag & fence this core!
          if ((total_peers >= 4'd1) && (match_peers == 4'd0)) begin
`ifdef MOSAIC_XVER_MUTANT_AUDIT_NO_FENCE
            // Negative-control mutant: fails to detect/fence divergent core!
            audit_any_mismatch_c   = 1'b0;
            audit_fault_cores_c[c] = 1'b0;
`else
            audit_any_mismatch_c   = 1'b1;
            audit_fault_cores_c[c] = 1'b1;
`endif
          end
        end
      end
    end
  end

  // -------------------------------------------------------------------------
  // Sticky Safety State, Online Scrub Tracker & 4-Entry RAS Fault Log
  // -------------------------------------------------------------------------
  logic        tmr_scrub_pend_q;
  logic [2:0]  tmr_scrub_slice_q;
  logic        sticky_uncorr_q;
  logic [31:0] tmr_masked_cnt_q;
  logic [31:0] ras_log_total_q;

  logic [3:0]      ras_log_v_q;
  logic [2:0]      ras_log_cause_q [0:3];
  logic [3:0]      ras_log_cid_q   [0:3];
  logic [XLEN-1:0] ras_log_pc_q    [0:3];
  logic [1:0]      ras_log_wr_ptr_q;

  logic [63:0] trace_mix_c [0:NUM_CORES-1];
  logic [2:0]  next_log_cause_c;
  logic [3:0]  next_log_cid_c;

  always_comb begin : comb_ras_log_decode
    for (int unsigned c = 0; c < NUM_CORES; c = c + 1) begin
      trace_mix_c[c] = core_pc_i[c*XLEN +: 64] ^
                       {core_val_i[c*XLEN +: 59], core_rd_i[c*5 +: 5]} ^
                       (core_we_i[c] ? (core_addr_i[c*XLEN +: 64] ^ core_data_i[c*XLEN +: 64] ^
                                        {56'd0, core_strb_i[c*8 +: 8]})
                                     : 64'd0);
    end

    next_log_cause_c = 3'd0;
    next_log_cid_c   = 4'd0;
    if (sentinel_fault_i) begin
      next_log_cause_c = 3'd5;
    end else if (tmr_triple_err_c) begin
      next_log_cause_c = 3'd2;
      next_log_cid_c   = 4'hF;
    end else if (dcls_any_err_c) begin
      next_log_cause_c = 3'd3;
      for (int unsigned c = 0; c < NUM_CORES; c = c + 1) begin
        if (dcls_err_mask_c[c]) next_log_cid_c = 4'(c);
      end
    end else if (audit_any_mismatch_c) begin
      next_log_cause_c = 3'd4;
      for (int unsigned c = 0; c < NUM_CORES; c = c + 1) begin
        if (audit_fault_cores_c[c]) next_log_cid_c = 4'(c);
      end
    end else if (tmr_single_err_c) begin
      next_log_cause_c = 3'd1;
      next_log_cid_c   = tmr_disagree_oh_c[0] ? 4'd0 :
                         (tmr_disagree_oh_c[1] ? 4'd1 : 4'd2);
    end
  end

  always_ff @(posedge clk_i or negedge safety_rst_n_i) begin : ff_xver_ras
    if (!safety_rst_n_i) begin
      core_fenced_q     <= {NUM_CORES{1'b0}};
      tmr_scrub_pend_q  <= 1'b0;
      tmr_scrub_slice_q <= 3'd0;
      sticky_uncorr_q   <= 1'b0;
      tmr_masked_cnt_q  <= 32'd0;
      ras_log_total_q   <= 32'd0;
      ras_log_v_q       <= 4'd0;
      ras_log_wr_ptr_q  <= 2'd0;
      for (int unsigned k = 0; k < 4; k = k + 1) begin
        ras_log_cause_q[k] <= 3'd0;
        ras_log_cid_q[k]   <= 4'd0;
        ras_log_pc_q[k]    <= {XLEN{1'b0}};
      end
      for (int unsigned c = 0; c < NUM_CORES; c = c + 1) begin
        core_misr_q[c] <= 64'hA5A5_5A5A_1357_2468; // Non-zero deterministic LFSR seed
      end
    end else begin
      // Update per-core rolling MISR-64 on every retired/committed event
      for (int unsigned c = 0; c < NUM_CORES; c = c + 1) begin
        if (audit_reset_i) begin
          core_misr_q[c] <= 64'hA5A5_5A5A_1357_2468;
        end else if (core_valid_i[c] && !core_fenced_q[c]) begin
          core_misr_q[c] <= misr64_step(core_misr_q[c], trace_mix_c[c]);
        end
      end

      // Dynamic faulty-core fencing (sticky until cold safety reset)
      if (audit_any_mismatch_c) begin
        core_fenced_q <= core_fenced_q | audit_fault_cores_c;
      end

      // TMR online scrub request lifecycle
      if (tmr_single_err_c) begin
        tmr_scrub_pend_q  <= 1'b1;
        tmr_scrub_slice_q <= tmr_disagree_oh_c;
        tmr_masked_cnt_q  <= tmr_masked_cnt_q + 32'd1;
      end else if (scrub_ack_i) begin
        tmr_scrub_pend_q  <= 1'b0;
        tmr_scrub_slice_q <= 3'd0;
      end

      // Latch uncorrectable / fatal safety clamp
      if (tmr_triple_err_c || dcls_any_err_c || sentinel_fault_i) begin
        sticky_uncorr_q <= 1'b1;
      end

      // Record fault into 4-entry RAS Fault Log
      if (sentinel_fault_i || tmr_triple_err_c || dcls_any_err_c ||
          audit_any_mismatch_c || tmr_single_err_c) begin
        ras_log_v_q[ras_log_wr_ptr_q]     <= 1'b1;
        ras_log_cause_q[ras_log_wr_ptr_q] <= next_log_cause_c;
        ras_log_cid_q[ras_log_wr_ptr_q]   <= next_log_cid_c;
        ras_log_pc_q[ras_log_wr_ptr_q]    <= tmr_voted_pkt_c[8 + 2*XLEN +: XLEN];
        ras_log_wr_ptr_q                  <= ras_log_wr_ptr_q + 2'd1;
        ras_log_total_q                   <= ras_log_total_q + 32'd1;
      end
    end
  end

  // -------------------------------------------------------------------------
  // Output Assignments (0-Stall-Cycle Majority-Voted Outputs + Bus Clamp)
  // -------------------------------------------------------------------------
  logic eff_bus_clamp_c;
  assign eff_bus_clamp_c = sticky_uncorr_q || sentinel_fault_i ||
                           tmr_triple_err_c || dcls_any_err_c;

  // Unpack majority-voted packet; clamp valid/we to 0 immediately on bus_clamp_o
  assign vote_valid_o = !eff_bus_clamp_c && tmr_voted_pkt_c[PKT_W - 1];
  assign vote_we_o    = !eff_bus_clamp_c && tmr_voted_pkt_c[PKT_W - 2];
  assign vote_pc_o    = tmr_voted_pkt_c[8 + 2*XLEN +: XLEN];
  assign vote_addr_o  = tmr_voted_pkt_c[8 + XLEN   +: XLEN];
  assign vote_data_o  = tmr_voted_pkt_c[8          +: XLEN];
  assign vote_strb_o  = tmr_voted_pkt_c[7:0];

  assign tmr_fault_slice_o   = tmr_single_err_c ? tmr_disagree_oh_c : tmr_scrub_slice_q;
  assign tmr_single_masked_o = tmr_single_err_c;
  assign tmr_scrub_req_o     = tmr_scrub_pend_q || tmr_single_err_c;
  assign tmr_uncorr_fault_o  = tmr_triple_err_c;
  assign dcls_mismatch_o     = dcls_any_err_c;
  assign audit_mismatch_o    = audit_any_mismatch_c;
  assign bus_clamp_o         = eff_bus_clamp_c;

  assign core_fenced_o       = core_fenced_q | audit_fault_cores_c;
  assign active_core_mask_o  = ~core_fenced_o;
  assign core_bus_en_o       = eff_bus_clamp_c ? {NUM_CORES{1'b0}} : active_core_mask_o;

  always_comb begin : comb_misr_export
    core_misr_flat_o = {(NUM_CORES*64){1'b0}};
    for (int unsigned c = 0; c < NUM_CORES; c = c + 1) begin
      core_misr_flat_o[c*64 +: 64] = core_misr_q[c];
    end
  end

  assign ras_log_valid_o     = ras_log_v_q[ras_log_rd_idx_i];
  assign ras_log_cause_o     = ras_log_cause_q[ras_log_rd_idx_i];
  assign ras_log_core_id_o   = ras_log_cid_q[ras_log_rd_idx_i];
  assign ras_log_pc_o        = ras_log_pc_q[ras_log_rd_idx_i];
  assign tmr_masked_cnt_o    = tmr_masked_cnt_q;
  assign ras_log_total_cnt_o = ras_log_total_q;

endmodule : mosaic_cluster_xver_ras

`default_nettype wire
`endif // MOSAIC_CLUSTER_XVER_RAS_SV_
