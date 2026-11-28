// ============================================================================
// mosaic_idec_queue -- the decoded-instruction queue (front-end depth).
//
// This replaces the two-entry decode buffer the front end used to hold between
// `mosaic_fetch` and `mosaic_dispatch`. The two entries were justified when
// dispatch allocated exactly one macro per cycle and the buffer only had to
// cover the one-cycle gap between a delivery and its allocation. It is no longer
// enough for two reasons:
//
//   * allocation is width-parametric, so dispatch needs a prefix of decoded
//     instructions in a cycle. The queue decouples delivery from allocation.
//
//   * a redirect used to force the buffer's two entries to be discarded and the
//     whole front end to refill from scratch. A deeper queue lets fetch run
//     ahead of a dispatch stall (a full issue queue, a full ROB, an operand that
//     has not been written), so the bubble a stall used to leave behind is
//     absorbed by the queue instead of stalling the fetch stream.
//
// What it must preserve -- and does -- is the property the compressed work
// depends on (I-041): an instruction's own length and its own bits travel with
// it. Each entry carries `len` and `bits` exactly as `mosaic_fetch` produced
// them; nothing here re-derives either from the decoded control word.
//
// ------------------------------------------------------------------ protocol
//
//   push   a group of one to PUSH_W deliveries in one cycle: `push_valid` with
//          `push_count` and the group's lanes held stable until `push_ready`.
//          `push_ready` is "after this cycle's pop the whole group will fit",
//          so a group is accepted whole or refused whole -- never split -- and a
//          push can land in a cycle that pops. With PUSH_W = 1 this is the
//          one-entry push the queue always had.
//   pop    up to POP_W per cycle, oldest first. `pop_count` consumes a prefix;
//          the unconsumed tail becomes next cycle's head.
//   purge  drop everything (a redirect). It has priority over a push in the same
//          cycle: the delivery being discarded is younger than the redirect and
//          is not architectural.
//   hold   freeze: neither push nor pop. This is the stop/wait state, where a
//          refused macro must stay exactly where it is so the machine stops at
//          the same instruction on the next cycle.
//
// An entry is never written by a push outside `[0, DEPTH)`, and a push is
// accepted only when the post-pop occupancy is below DEPTH, so the occupancy
// cannot exceed DEPTH. The queue holds no architectural state and is not
// flushed per-program; `purge` is the only discarding event besides reset.
// ============================================================================

`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */

`include "mosaic_pkg.sv"

module mosaic_idec_queue #(
    // The depth is the profile's `frontend.idec_queue_entries` through the
    // generated package -- a configuration input, not a literal (S-2). The
    // parameter remains overridable so a unit case can drive two depths from one
    // elaboration; the generated default is what every shipping build uses.
    parameter int unsigned DEPTH = mosaic_cfg_pkg::MOSAIC_IDEC_QUEUE_ENTRIES,
    parameter int unsigned PUSH_W = 1,
    parameter int unsigned POP_W = mosaic_cfg_pkg::MOSAIC_DISPATCH_WIDTH,
    parameter int unsigned XLEN  = mosaic_cfg_pkg::MOSAIC_XLEN,
    parameter int unsigned OBS_W = 0,

    localparam int unsigned CNT_W = $clog2(DEPTH + 1),
    localparam int unsigned PUSH_CNT_W = (PUSH_W <= 1) ? 1 : $clog2(PUSH_W + 1),
    localparam int unsigned POP_CNT_W = (POP_W <= 1) ? 1 : $clog2(POP_W + 1),
    localparam int unsigned OBS_N = (OBS_W > 0) ? OBS_W : 1
) (
    input  logic                    clk,
    input  logic                    rst,

    // -------------------------------------------------------------- push side
    // A group of up to PUSH_W decoded instructions, oldest first, offered in one
    // cycle. `push_count` is how many lanes are real (a prefix, 1..PUSH_W), and
    // `push_ready` is "after this cycle's pop the *whole* group fits", so a
    // group is accepted whole or refused whole -- it can never be split across
    // the handshake, which is what keeps a group's instructions in order and
    // none of them lost at a full queue.
    input  logic                    push_valid,
    input  logic [PUSH_CNT_W-1:0]   push_count,
    input  logic [XLEN-1:0]         push_lane_pc   [PUSH_W],
    input  mosaic_pkg::decode_ctl_t push_lane_ctl  [PUSH_W],
    input  logic [2:0]              push_lane_len  [PUSH_W],
    input  logic [31:0]             push_lane_bits [PUSH_W],
    output logic                    push_ready,

    // --------------------------------------------------------------- pop side
    // Consume a prefix of the visible lanes in the same cycle.
    input  logic [POP_CNT_W-1:0]    pop_count,

    output logic                    out_valid [0:POP_W-1],
    output logic [XLEN-1:0]         out_pc    [0:POP_W-1],
    output mosaic_pkg::decode_ctl_t out_ctl   [0:POP_W-1],
    output logic [2:0]              out_len   [0:POP_W-1],
    output logic [31:0]             out_bits  [0:POP_W-1],

    // ------------------------------------------------------------- control
    input  logic                    purge,
    input  logic                    hold,

    // --------------------------------------------------------- observation
    output logic [CNT_W-1:0]        count,
    output logic                    full,
    // Optional read-only QMAP observation window (active when OBS_W > 0)
    output logic                    obs_valid [0:OBS_N-1],
    output logic [XLEN-1:0]         obs_pc    [0:OBS_N-1],
    output mosaic_pkg::decode_ctl_t obs_ctl   [0:OBS_N-1],
    output logic [2:0]              obs_len   [0:OBS_N-1],
    output logic [31:0]             obs_bits  [0:OBS_N-1]
);

  typedef struct packed {
    logic [XLEN-1:0]         pc;
    mosaic_pkg::decode_ctl_t ctl;
    logic [2:0]              len;
    logic [31:0]             bits;
  } idec_ent_t;

  idec_ent_t            ent   [0:DEPTH-1];
  logic [DEPTH-1:0]     valid;
  logic [CNT_W-1:0]     occ;
`ifdef MOSAIC_CORE_MUTANT_DBUF_PUSH_SLOT
  logic [1:0]           mut_push_cnt_q;
`endif

  // The pop is clamped to the occupancy. Dispatch never asks for more than it
  // can see, and the clamp makes that a structural property here rather than a
  // contract the caller has to honour for the arithmetic below to stay in range.
  integer               pop_i;
  logic                 room_for_push;

  idec_ent_t            ent_n [0:DEPTH-1];
  logic [DEPTH-1:0]     valid_n;
  logic [CNT_W-1:0]     occ_n;

  always_comb begin
    // Integer arithmetic with an explicit clamp: the pop can never exceed the
    // occupancy, and saying so here keeps every index below in range without a
    // width cast that could truncate.
    pop_i = int'(pop_count);
    if (pop_i > int'(POP_W)) pop_i = int'(POP_W);
    if (pop_i > int'(occ)) pop_i = int'(occ);
    // Room for the whole group, not for one entry: a group that does not fit is
    // refused whole and offered again when the pop has made room for all of it.
    room_for_push = ((int'(occ) - pop_i) + int'(push_count)) <= int'(DEPTH);
  end

  assign push_ready = room_for_push;
  assign count      = occ;
  assign full       = (occ == CNT_W'(DEPTH));

  // ------------------------------------------------------------- next state
  // One expression per position: shift down by the pop, then place the push at
  // the tail the pop left. Positions at or beyond the occupancy are invalidated,
  // so a stale entry can never be offered as a valid output lane.
  integer si;
  integer fi;
  integer pi;
  always_comb begin
    for (si = 0; si < DEPTH; si = si + 1) begin
      if ((si + pop_i) < int'(occ)) begin
        ent_n[si]   = ent[si+pop_i];
        valid_n[si] = valid[si+pop_i];
      end else begin
        ent_n[si]   = ent[si];
        valid_n[si] = 1'b0;
      end
    end
`ifdef MOSAIC_CORE_MUTANT_DBUF_PUSH_SLOT
    if ((mut_push_cnt_q == 2'd2) && (pop_i == 0)) begin
      ent_n[1]   = ent[1];
      valid_n[1] = valid[1];
      valid_n[0] = 1'b0;
    end
`endif
    occ_n = CNT_W'(int'(occ) - pop_i);
    if (push_valid && push_ready) begin
`ifdef MOSAIC_CORE_MUTANT_DBUF_PUSH_SLOT
      if (mut_push_cnt_q == 2'd1) begin
        ent_n[1].pc   = push_lane_pc[0];
        ent_n[1].ctl  = push_lane_ctl[0];
        ent_n[1].len  = push_lane_len[0];
        ent_n[1].bits = push_lane_bits[0];
        valid_n[1]    = 1'b1;
        valid_n[0]    = 1'b0;
      end else if (mut_push_cnt_q == 2'd2) begin
        ent_n[1]      = ent[1];
        valid_n[1]    = 1'b1;
        ent_n[0].pc   = push_lane_pc[0];
        ent_n[0].ctl  = push_lane_ctl[0];
        ent_n[0].len  = push_lane_len[0];
        ent_n[0].bits = push_lane_bits[0];
        valid_n[0]    = 1'b1;
      end else begin
        for (pi = 0; pi < PUSH_W; pi = pi + 1) begin
          if (pi < int'(push_count)) begin
            ent_n[int'(occ) - pop_i + pi].pc   = push_lane_pc[pi];
            ent_n[int'(occ) - pop_i + pi].ctl  = push_lane_ctl[pi];
            ent_n[int'(occ) - pop_i + pi].len  = push_lane_len[pi];
            ent_n[int'(occ) - pop_i + pi].bits = push_lane_bits[pi];
            valid_n[int'(occ) - pop_i + pi]    = 1'b1;
          end
        end
      end
`else
      for (pi = 0; pi < PUSH_W; pi = pi + 1) begin
        if (pi < int'(push_count)) begin
          ent_n[int'(occ) - pop_i + pi].pc   = push_lane_pc[pi];
          ent_n[int'(occ) - pop_i + pi].ctl  = push_lane_ctl[pi];
          ent_n[int'(occ) - pop_i + pi].len  = push_lane_len[pi];
          ent_n[int'(occ) - pop_i + pi].bits = push_lane_bits[pi];
          valid_n[int'(occ) - pop_i + pi]    = 1'b1;
        end
      end
`endif
      occ_n = occ_n + CNT_W'(int'(push_count));
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      occ   <= {CNT_W{1'b0}};
      valid <= {DEPTH{1'b0}};
`ifdef MOSAIC_CORE_MUTANT_DBUF_PUSH_SLOT
      mut_push_cnt_q <= 2'd0;
`endif
`ifndef MOSAIC_CORE_MUTANT_NO_PURGE
    end else if (purge) begin
      occ   <= {CNT_W{1'b0}};
      valid <= {DEPTH{1'b0}};
`ifdef MOSAIC_CORE_MUTANT_DBUF_PUSH_SLOT
      mut_push_cnt_q <= 2'd0;
`endif
`endif
    end else if (!hold) begin
      occ   <= occ_n;
      valid <= valid_n;
`ifdef MOSAIC_CORE_MUTANT_DBUF_PUSH_SLOT
      if (push_valid && push_ready && (mut_push_cnt_q != 2'd3)) begin
        mut_push_cnt_q <= mut_push_cnt_q + 2'd1;
      end
`endif
      for (fi = 0; fi < DEPTH; fi = fi + 1) begin
        ent[fi] <= ent_n[fi];
      end
    end
  end

  // --------------------------------------------------------------- outputs
  for (genvar lane = 0; lane < POP_W; lane++) begin : g_out
    if (lane < DEPTH) begin : g_entry
      assign out_valid[lane] = valid[lane];
      assign out_pc[lane]    = ent[lane].pc;
      assign out_ctl[lane]   = ent[lane].ctl;
      assign out_len[lane]   = ent[lane].len;
      assign out_bits[lane]  = ent[lane].bits;
    end else begin : g_empty
      assign out_valid[lane] = 1'b0;
      assign out_pc[lane]    = '0;
      assign out_ctl[lane]   = '0;
      assign out_len[lane]   = '0;
      assign out_bits[lane]  = '0;
    end
  end

  for (genvar oi = 0; oi < OBS_N; oi++) begin : g_obs
    if ((OBS_W > 0) && (oi < DEPTH)) begin : g_obs_live
      assign obs_valid[oi] = valid[oi];
      assign obs_pc[oi]    = ent[oi].pc;
      assign obs_ctl[oi]   = ent[oi].ctl;
      assign obs_len[oi]   = ent[oi].len;
      assign obs_bits[oi]  = ent[oi].bits;
    end else begin : g_obs_zero
      assign obs_valid[oi] = 1'b0;
      assign obs_pc[oi]    = '0;
      assign obs_ctl[oi]   = '0;
      assign obs_len[oi]   = '0;
      assign obs_bits[oi]  = '0;
    end
  end

endmodule : mosaic_idec_queue

`default_nettype wire
