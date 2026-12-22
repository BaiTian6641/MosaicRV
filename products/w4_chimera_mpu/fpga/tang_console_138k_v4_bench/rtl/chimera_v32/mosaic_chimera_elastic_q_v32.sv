// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Chimera v3.2 -- Width-Agnostic Elastic Uop Output Queue
// (`rtl/core/chimera/mosaic_chimera_elastic_q_v32.sv`)
// ============================================================================
// Decouples guest frontend decode width (`IN_W` in {1, 2, 4}) from arbitrary
// downstream core dispatch widths (`OUT_W` in {1, 2, 4, 8}), closing both
// `CN-P0-03` (scalar ready 2nd-uop drop) and `CO-P0-06` (8-wide Pod 3-bit
// count wrap `3'(8) == 0`).
//
// Key Invariants:
//   - `OUT_CNT_W = $clog2(OUT_W + 1)` (4 bits at OUT_W=8, zero wrap!).
//   - Accepts partial consumption `accept_cnt_i` in `[0 .. OUT_W]` clamped
//     safely to `min(accept_cnt_i, out_avail_cnt_o)` (zero underflow).
//   - Compacts arbitrary sparse `in_valid_i` masks in strict lane order
//     `0 .. IN_W-1` with zero dropped or duplicated entries.
//   - Zero combinational path from `accept_cnt_i` or `in_valid_i` to
//     `in_ready_o` when `Q_DEPTH >= 2*IN_W` (registered occupancy check).
//   - Strictly R01 == 0, zero `$dlatch`, zero `$div/$mod`, Verilator `-Wall`
//     and `slang -Werror` clean.
//
// Active negative-control mutant (NEVER set in shipping builds):
//   - `V32_MUTANT_SCALAR_READY_DROP`: pops the entire emitted bundle whenever
//     `accept_cnt_i > 0`, reproducing `CN-P0-03` for formal non-vacuity check.
// ============================================================================

`ifndef MOSAIC_CHIMERA_ELASTIC_Q_V32_SV_
`define MOSAIC_CHIMERA_ELASTIC_Q_V32_SV_

`resetall
`default_nettype none

module mosaic_chimera_elastic_q_v32 #(
    parameter int unsigned IN_W       = 4,
    parameter int unsigned OUT_W      = 4,
    parameter int unsigned Q_DEPTH    = 8, // Must be power-of-2 and >= max(IN_W, OUT_W)
    parameter int unsigned UOP_W      = 112,
    parameter int unsigned PC_W       = 64,
    parameter int unsigned META_W     = 16,
    localparam int unsigned IN_CNT_W  = $clog2(IN_W + 1),
    localparam int unsigned OUT_CNT_W = $clog2(OUT_W + 1),
    localparam int unsigned OCC_W     = $clog2(Q_DEPTH + 1),
    localparam int unsigned PTR_W     = (Q_DEPTH <= 1) ? 1 : $clog2(Q_DEPTH)
) (
    input  logic                            clk_i,
    input  logic                            rst_n_i,
    input  logic                            flush_i,

    // Producer side (up to IN_W uops/cycle)
    input  logic [IN_W-1:0]                 in_valid_i,
    input  logic [IN_W-1:0][UOP_W-1:0]      in_uop_i,
    input  logic [IN_W-1:0][PC_W-1:0]       in_pc_i,
    input  logic [IN_W-1:0][META_W-1:0]     in_meta_i,
    output logic                            in_ready_o,

    // Consumer side (up to OUT_W uops/cycle with exact accept_cnt_i)
    input  logic [OUT_CNT_W-1:0]            accept_cnt_i,
    output logic [OUT_W-1:0]                out_valid_o,
    output logic [OUT_CNT_W-1:0]            out_avail_cnt_o,
    output logic [OUT_W-1:0][UOP_W-1:0]     out_uop_o,
    output logic [OUT_W-1:0][PC_W-1:0]      out_pc_o,
    output logic [OUT_W-1:0][META_W-1:0]    out_meta_o,

    // Occupancy status
    output logic [OCC_W-1:0]                occ_o,
    output logic                            empty_o,
    output logic                            full_o
);

  // Compile-time parameter sanity checks (power-of-2 depth, sufficient capacity)
`ifndef YOSYS
  if ((Q_DEPTH == 0) || ((Q_DEPTH & (Q_DEPTH - 1)) != 0)) begin : g_err_pow2
    $error("mosaic_chimera_elastic_q_v32: Q_DEPTH (%0d) must be a power of 2", Q_DEPTH);
  end
  if (Q_DEPTH < IN_W) begin : g_err_in_cap
    $error("mosaic_chimera_elastic_q_v32: Q_DEPTH (%0d) must be >= IN_W (%0d)", Q_DEPTH, IN_W);
  end
  if (Q_DEPTH < OUT_W) begin : g_err_out_cap
    $error("mosaic_chimera_elastic_q_v32: Q_DEPTH (%0d) must be >= OUT_W (%0d)", Q_DEPTH, OUT_W);
  end
`endif

  // --------------------------------------------------------------------------
  // Storage Arrays (Clock-Only Data, Compact Resettable Pointers/Occupancy)
  // --------------------------------------------------------------------------
  logic [UOP_W-1:0]  q_uop_q  [0:Q_DEPTH-1];
  logic [PC_W-1:0]   q_pc_q   [0:Q_DEPTH-1];
  logic [META_W-1:0] q_meta_q [0:Q_DEPTH-1];

  logic [PTR_W-1:0]  rd_ptr_q;
  logic [PTR_W-1:0]  wr_ptr_q;
  logic [OCC_W-1:0]  occ_q;

  assign occ_o   = occ_q;
  assign empty_o = (occ_q == '0);
  assign full_o  = (occ_q == OCC_W'(Q_DEPTH));

  // Ready when queue has guaranteed room for a full IN_W producer bundle.
  // Zero combinational dependency on accept_cnt_i or in_valid_i.
  localparam int unsigned READY_THRESH = Q_DEPTH - IN_W;
  assign in_ready_o = (occ_q <= OCC_W'(READY_THRESH));

  // --------------------------------------------------------------------------
  // Producer Sparse-to-Dense Compaction (Preserves Strict Lane Order 0..IN_W-1)
  // --------------------------------------------------------------------------
  logic [IN_W-1:0]            comp_v_c;
  logic [IN_W-1:0][UOP_W-1:0] comp_uop_c;
  logic [IN_W-1:0][PC_W-1:0]  comp_pc_c;
  logic [IN_W-1:0][META_W-1:0] comp_meta_c;
  logic [IN_CNT_W-1:0]        push_cnt_c;

  always_comb begin : comb_compact_in
    int unsigned dst;
    comp_v_c    = '0;
    comp_uop_c  = '0;
    comp_pc_c   = '0;
    comp_meta_c = '0;
    dst         = 0;
    for (int unsigned i = 0; i < IN_W; i = i + 1) begin
      if (in_valid_i[i]) begin
        comp_v_c[dst]    = 1'b1;
        comp_uop_c[dst]  = in_uop_i[i];
        comp_pc_c[dst]   = in_pc_i[i];
        comp_meta_c[dst] = in_meta_i[i];
        dst              = dst + 1;
      end
    end
    push_cnt_c = in_ready_o ? IN_CNT_W'(dst) : '0;
  end

  // --------------------------------------------------------------------------
  // Consumer Multi-Lane Read Window (0..OUT_W) & Exact Partial Pop Calculation
  // --------------------------------------------------------------------------
  logic [OUT_CNT_W-1:0] avail_c;
  logic [OUT_CNT_W-1:0] eff_pop_c;

  always_comb begin : comb_read_out
    if (occ_q >= OCC_W'(OUT_W)) begin
      avail_c = OUT_CNT_W'(OUT_W);
    end else begin
      avail_c = OUT_CNT_W'(occ_q);
    end

`ifdef V32_MUTANT_SCALAR_READY_DROP
    // NEGATIVE CONTROL: pops entire available bundle whenever accept_cnt_i > 0
    eff_pop_c = (accept_cnt_i != '0) ? avail_c : '0;
`else
    eff_pop_c = (accept_cnt_i <= avail_c) ? accept_cnt_i : avail_c;
`endif

    out_avail_cnt_o = avail_c;
    out_valid_o     = '0;
    out_uop_o       = '0;
    out_pc_o        = '0;
    out_meta_o      = '0;

    for (int unsigned k = 0; k < OUT_W; k = k + 1) begin
      logic [PTR_W-1:0] ridx_c;
      ridx_c = (Q_DEPTH == 1) ? '0 : (rd_ptr_q + PTR_W'(k));
      if (OUT_CNT_W'(k) < avail_c) begin
        out_valid_o[k] = 1'b1;
        out_uop_o[k]   = q_uop_q[ridx_c];
        out_pc_o[k]    = q_pc_q[ridx_c];
        out_meta_o[k]  = q_meta_q[ridx_c];
      end
    end
  end

  // --------------------------------------------------------------------------
  // Sequential Storage & Pointer Update
  // --------------------------------------------------------------------------
  always_ff @(posedge clk_i) begin : ff_q_data
    if (!flush_i && in_ready_o) begin
      for (int unsigned k = 0; k < IN_W; k = k + 1) begin
        if (comp_v_c[k]) begin
          logic [PTR_W-1:0] widx_c;
          widx_c           = (Q_DEPTH == 1) ? '0 : (wr_ptr_q + PTR_W'(k));
          q_uop_q[widx_c]  <= comp_uop_c[k];
          q_pc_q[widx_c]   <= comp_pc_c[k];
          q_meta_q[widx_c] <= comp_meta_c[k];
        end
      end
    end
  end

  always_ff @(posedge clk_i) begin : ff_q_ctrl
    if (!rst_n_i) begin
      rd_ptr_q <= '0;
      wr_ptr_q <= '0;
      occ_q    <= '0;
    end else if (flush_i) begin
      rd_ptr_q <= '0;
      wr_ptr_q <= '0;
      occ_q    <= '0;
    end else begin
      logic [OCC_W-1:0] push_ext_c;
      logic [OCC_W-1:0] pop_ext_c;
      push_ext_c = OCC_W'(push_cnt_c);
      pop_ext_c  = OCC_W'(eff_pop_c);
      wr_ptr_q  <= (Q_DEPTH == 1) ? '0 : (wr_ptr_q + PTR_W'(push_cnt_c));
      rd_ptr_q  <= (Q_DEPTH == 1) ? '0 : (rd_ptr_q + PTR_W'(eff_pop_c));
      occ_q     <= occ_q + push_ext_c - pop_ext_c;
    end
  end

endmodule : mosaic_chimera_elastic_q_v32

`default_nettype wire
`endif // MOSAIC_CHIMERA_ELASTIC_Q_V32_SV_
