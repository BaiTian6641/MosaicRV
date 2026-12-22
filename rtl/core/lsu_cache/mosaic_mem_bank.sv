// ============================================================================
// mosaic_mem_bank -- the bank service layer of the memory QoS fabric (I-062).
//
// This module owns the *bank identity* of a memory request: which bank its
// address selects, whether that bank has queue room (a credit), when the bank
// is served, and which entry the one tagless external return belongs to. It is
// the layer between the class scheduler (mosaic_mem_fabric) and the single
// outstanding, tagless external memory port.
//
// ------------------------------------------------------ the serialized limit
//
// The external port carries ONE transaction at a time and returns it without a
// tag. This module therefore provides *queued* bank parallelism and nothing
// more: NBANKS ingress queues may hold and reorder *admission*, but at most one
// bank's entry is in service at any time. It does not claim bank-parallel RAM
// bandwidth the port does not provide, and it says so: `o_inflight_valid` is
// the whole service storage, one entry deep. The bounded service/response
// storage is
//
//     NBANKS * DEPTH queued entries  +  1 entry in service
//
// and every admission first takes a queue credit from the entry's own bank
// (`o_room`), so a hotspot bank saturating its queue cannot block another
// bank's admission: the class scheduler above selects only candidates whose
// bank has room.
//
// ------------------------------------------------------------ the arbitration
//
// Bank queues are served oldest-head-first across banks: the head entry (each
// queue is FIFO) with the smallest arrival timestamp is offered to the port.
// There is no bank priority: a pending entry becomes eventually the oldest
// pending entry, and under the externally checked bounded-service assumption
// (the port completes a transaction within D_MAX cycles of accepting it) the
// oldest entry is served within D_MAX + 1 cycles, so no bank and no entry can
// starve. The assumption itself is monitored by the fabric above; this module
// measures what the assumption needs: `o_max_wait[b]`, the longest queue wait
// any entry of bank b experienced before service.
//
// -------------------------------------------------------------- cancellation
//
// A withdrawal names (lane, tag) pairs and removes every *queued* entry that
// matches one of them. The entry being served this cycle is never removed (it
// wins, exactly like the class scheduler's granted entry), and the entry in
// service is never removed either -- it completes and its response is
// delivered to its egress consumer exactly once. That is what makes a
// cancelled speculative request unable to deadlock demand service: the port is
// never held by work nobody wants; a cancelled in-service transaction finishes
// and frees the port, and the consumer above absorbs its response.
//
// ------------------------------------------------------------------- mutants
//
// None. The bank layer's defects are injected through the fabric's mutants
// (response aliasing is a fabric routing defect; order and cancellation
// defects live where the selection is made).
// ============================================================================

`default_nettype none
`resetall

`ifndef MOSAIC_MEM_BANK_SV_
`define MOSAIC_MEM_BANK_SV_

`include "mosaic_pkg.sv"
`include "mosaic_uop_pkg.sv"

module mosaic_mem_bank #(
  // Bank count. Must be a power of two and at most 4 (the observation ports
  // are fixed at four 32-bit lanes; a larger geometry is a different instance).
  parameter int unsigned NBANKS      = 4,
  // Per-bank queue depth: the credit bound of one bank.
  parameter int unsigned DEPTH       = 4,
  // bank = addr[SEL_LSB +: $clog2(NBANKS)]. The decode is part of the bank
  // identity and is a parameter because it governs the actual instance's
  // address map, not the policy.
  parameter int unsigned SEL_LSB     = 3,
  // The number of producer lanes whose (lane, tag) pairs cancellations name.
  parameter int unsigned LANES       = 5,
  parameter int unsigned TAGW        = 8,
  parameter int unsigned LANEW       = 3,
  // meta = {tag, lane}: the return identity the fabric routes with. The class
  // is derivable from the lane and is deliberately not carried twice.
  localparam int unsigned META_W     = TAGW + LANEW,
  localparam int unsigned SELW       = (NBANKS <= 2) ? 1 : $clog2(NBANKS),
  localparam int unsigned CNTW       = $clog2(DEPTH + 1),
  localparam int unsigned TSW        = 32
) (
    input  logic clk,
    input  logic rst,

    // ------------------------------------------------- admission (one push)
    // One push per cycle: the class scheduler's grant. A push is accepted iff
    // the entry's bank has room -- counting a queue slot the same bank frees
    // this very cycle by being served, so a full bank handing its head to the
    // port can still take one entry.
    input  logic                   push_valid,
    output logic                   push_ready,
    input  mosaic_uop_pkg::mem_req_t push_req,
    input  logic [META_W-1:0]      push_meta,
    input  logic [TSW-1:0]         push_ts,

    // Per-bank room, the queued credit: 1 = a push to this bank would be
    // accepted this cycle. Combinational from registered counts plus this
    // cycle's own service handshakes.
    output logic [NBANKS-1:0]      o_room,

    // ------------------------------------------ service (the external port)
    // One transaction outstanding: `svc_valid` is low while an entry is in
    // service. The return is tagless; the identity comes from the in-service
    // register, so the fabric routes the response without trusting the wire.
    output logic                   svc_valid,
    input  logic                   svc_ready,
    output mosaic_uop_pkg::mem_req_t svc_req,

    input  logic                   ret_valid,
    input  logic                   ret_take,     // fabric: presentation free
    input  mosaic_uop_pkg::mem_rsp_t ret_rsp,
    output logic                   out_valid,    // one-cycle return pulse
    output logic [META_W-1:0]      out_meta,
    output logic [TSW-1:0]         out_ts,       // the entry's admission ts
    output mosaic_uop_pkg::mem_rsp_t out_rsp,

    // -------------------------------------------------------- cancellation
    // Withdraw every queued entry whose (lane, tag) matches an active pair.
    // The entry served this cycle and the entry in service are never removed.
    input  logic [LANES-1:0]       cancel_valids,
    input  logic [LANES-1:0][TAGW-1:0] cancel_tags,

    // ---------------------------------------------------------- observation
    output logic [31:0]            o_cnt      [NBANKS],  // queued per bank
    output logic [31:0]            o_push_ctr [NBANKS],
    output logic [31:0]            o_svc_ctr  [NBANKS],  // served per bank
    output logic [31:0]            o_max_wait [NBANKS],  // bank queue wait
    output logic [31:0]            o_kill_ctr,           // cancelled queued
    output logic [31:0]            o_ret_ctr,            // returns taken
    output logic [31:0]            o_drop_ctr,           // must stay zero
    output logic                   o_inflight_valid,
    output logic [META_W-1:0]      o_inflight_meta
);

  localparam int unsigned BANK_MASK = NBANKS - 1;

  // ------------------------------------------------------------------ state
  // Per-bank FIFO, head at index 0, rebuilt on every edge (the leaf's queue
  // discipline: validity lives in the count alone).
  mosaic_uop_pkg::mem_req_t q_req_q [NBANKS][DEPTH];
  mosaic_uop_pkg::mem_req_t q_req_d [NBANKS][DEPTH];
  logic [META_W-1:0]        q_meta_q [NBANKS][DEPTH];
  logic [META_W-1:0]        q_meta_d [NBANKS][DEPTH];
  logic [TSW-1:0]           q_ts_q   [NBANKS][DEPTH];
  logic [TSW-1:0]           q_ts_d   [NBANKS][DEPTH];
  logic [TSW-1:0]           q_pts_q  [NBANKS][DEPTH];
  logic [TSW-1:0]           q_pts_d  [NBANKS][DEPTH];
  logic [CNTW-1:0]          q_cnt_q  [NBANKS];
  logic [CNTW-1:0]          q_cnt_d  [NBANKS];

  // The in-service register: the whole response identity of the tagless port.
  logic                          inf_valid_q;
  /* verilator lint_off UNUSEDSIGNAL */
  mosaic_uop_pkg::mem_req_t      inf_req_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [META_W-1:0]             inf_meta_q;
  logic [TSW-1:0]                inf_ts_q;

  logic [TSW-1:0] ts_q;

  logic [31:0] push_ctr_q [NBANKS];
  logic [31:0] svc_ctr_q  [NBANKS];
  logic [31:0] maxw_q     [NBANKS];
  logic [31:0] kill_ctr_q;
  logic [31:0] ret_ctr_q;
  logic [31:0] drop_ctr_q;

  // ---------------------------------------------------------- combinational
  logic [SELW-1:0]           push_bank;
  logic [NBANKS-1:0]         pop_now;
  logic [NBANKS-1:0]         kill;
  logic [DEPTH-1:0]          kill_lane [NBANKS];
  /* verilator lint_off UNUSEDSIGNAL */
  logic [LANES-1:0]          kill_seen;
  /* verilator lint_on UNUSEDSIGNAL */
  logic                      arb_found;
  logic [SELW-1:0]           arb_sel;
  logic [TSW-1:0]            arb_key;
  logic [TSW-1:0]            cand_key;
  logic                      ret_hs;
  logic                      svc_hs;
  logic                      push_ok_c;
  logic [31:0]               kill_now;

  always_comb begin
    push_bank = SELW'(push_req.addr[SEL_LSB +: SELW]) & SELW'(BANK_MASK);
  end

  // The arbitration: oldest head across banks. No bank priority to un-prioritise:
  // oldest-first is work-conserving and starvation-free under the bounded-service
  // assumption the fabric monitors.
  always_comb begin
    arb_found = 1'b0;
    arb_sel   = {SELW{1'b0}};
    arb_key   = {TSW{1'b1}};
    for (int unsigned b = 0; b < NBANKS; b = b + 1) begin
      cand_key = q_pts_q[b][0];
      if ((q_cnt_q[b] != CNTW'(0)) && (!arb_found || (cand_key < arb_key))) begin
        arb_found = 1'b1;
        arb_sel   = SELW'(b);
        arb_key   = cand_key;
      end
    end
  end

  assign svc_valid = arb_found && !inf_valid_q;
  always_comb begin
    for (int unsigned b = 0; b < NBANKS; b = b + 1) begin
      pop_now[b] = svc_valid && svc_ready && (SELW'(b) == arb_sel);
    end
  end
  assign svc_req   = q_req_q[arb_sel][0];
  assign svc_hs    = svc_valid && svc_ready;

  // A return is taken when the fabric's presentation register is free; taking
  // one without an in-service entry is a protocol breach and is counted.
  assign ret_hs    = ret_valid && ret_take && inf_valid_q;
  assign out_valid = ret_hs;
  assign out_meta  = inf_meta_q;
  assign out_ts    = inf_ts_q;
  assign out_rsp   = ret_rsp;

  always_comb begin
    push_ok_c = push_valid && ((q_cnt_q[push_bank] < CNTW'(DEPTH)) || pop_now[push_bank]);
  end
  assign push_ready = push_ok_c;
  always_comb begin
    for (int unsigned b = 0; b < NBANKS; b = b + 1) begin
      o_room[b] = (q_cnt_q[b] < CNTW'(DEPTH)) || pop_now[b];
    end
  end

  // Cancellation: every queued entry whose (lane, tag) matches an active pair,
  // except the head being served this cycle. An entry pushed this cycle is not
  // yet in the count, so a withdrawal can never race a same-cycle acceptance.
  always_comb begin
    for (int unsigned b = 0; b < NBANKS; b = b + 1) begin
      kill_lane[b] = '0;
    end
    kill_seen = '0;
    for (int unsigned b = 0; b < NBANKS; b = b + 1) begin
      for (int unsigned k = 0; k < DEPTH; k = k + 1) begin
        if (k < q_cnt_q[b]) begin
          if (cancel_valids[q_meta_q[b][k][META_W-1 -: LANEW]] &&
              (q_meta_q[b][k][TAGW-1:0] ==
               cancel_tags[q_meta_q[b][k][META_W-1 -: LANEW]])) begin
`ifdef MOSAIC_QF_MUTANT_CANCEL_REUSE
            // MUTANT (matches the fabric's defect): only the oldest matching
            // entry of a cancelling lane is withdrawn -- the first match in
            // scan order consumes the lane's kill, even when it is the head
            // being served (excluded from removal in every configuration) --
            // so the rest of a cancelled line leaks into service.
            if (!kill_seen[q_meta_q[b][k][META_W-1 -: LANEW]]) begin
              kill_seen[q_meta_q[b][k][META_W-1 -: LANEW]] = 1'b1;
              kill_lane[b][k] = !(pop_now[b] && (k == 0));
            end
`else
            kill_lane[b][k] = !(pop_now[b] && (k == 0));
`endif
          end
        end
      end
    end
    for (int unsigned b = 0; b < NBANKS; b = b + 1) begin
      kill[b] = |kill_lane[b];
    end
  end

  // ------------------------------------------------------------- next state
  // Every element of every next-state array is assigned on every evaluation:
  // the arrays are pre-cleared, survivors and the cycle's push are written
  // over the cleared values, so no path can leave a latch.
  always_comb begin
    int unsigned wr;
    logic        popped;
    logic [META_W-1:0] cur_meta;
    for (int unsigned b = 0; b < NBANKS; b = b + 1) begin
      wr     = 0;
      popped = pop_now[b];
      cur_meta = {META_W{1'b0}};
      for (int unsigned k = 0; k < DEPTH; k = k + 1) begin
        q_req_d[b][k]  = mosaic_uop_pkg::mem_req_t'('0);
        q_meta_d[b][k] = {META_W{1'b0}};
        q_ts_d[b][k]   = {TSW{1'b0}};
        q_pts_d[b][k]  = {TSW{1'b0}};
      end
      for (int unsigned k = 0; k < DEPTH; k = k + 1) begin
        if (k < q_cnt_q[b]) begin
          cur_meta = q_meta_q[b][k];
          if (!(popped && (k == 0)) && !kill_lane[b][k]) begin
            q_req_d[b][wr]  = q_req_q[b][k];
            q_meta_d[b][wr] = cur_meta;
            q_ts_d[b][wr]   = q_ts_q[b][k];
            q_pts_d[b][wr]  = q_pts_q[b][k];
            wr = wr + 1;
          end
        end
      end
      if (push_valid && (SELW'(b) == push_bank) && push_ok_c) begin
        q_req_d[b][wr]  = push_req;
        q_meta_d[b][wr] = push_meta;
        q_ts_d[b][wr]   = push_ts;
        q_pts_d[b][wr]  = ts_q;
        wr = wr + 1;
      end
      q_cnt_d[b] = CNTW'(wr);
    end
  end

  // Cancellation removals this cycle (several banks can kill in one cycle).
  always_comb begin
    kill_now = 32'd0;
    for (int unsigned b = 0; b < NBANKS; b = b + 1) begin
      for (int unsigned k = 0; k < DEPTH; k = k + 1) begin
        if (kill_lane[b][k]) begin
          kill_now = kill_now + 32'd1;
        end
      end
    end
  end

  // ------------------------------------------------------------------ the edge
  always_ff @(posedge clk) begin
    if (rst) begin
      inf_valid_q <= 1'b0;
      inf_req_q   <= mosaic_uop_pkg::mem_req_t'('0);
      inf_meta_q  <= {META_W{1'b0}};
      inf_ts_q    <= {TSW{1'b0}};
      ts_q        <= {TSW{1'b0}};
      kill_ctr_q  <= 32'd0;
      ret_ctr_q   <= 32'd0;
      drop_ctr_q  <= 32'd0;
      for (int unsigned b = 0; b < NBANKS; b = b + 1) begin
        q_cnt_q[b]  <= CNTW'(0);
        push_ctr_q[b] <= 32'd0;
        svc_ctr_q[b]  <= 32'd0;
        maxw_q[b]     <= 32'd0;
        for (int unsigned k = 0; k < DEPTH; k = k + 1) begin
          q_req_q[b][k]  <= mosaic_uop_pkg::mem_req_t'('0);
          q_meta_q[b][k] <= {META_W{1'b0}};
          q_ts_q[b][k]   <= {TSW{1'b0}};
          q_pts_q[b][k]  <= {TSW{1'b0}};
        end
      end
    end else begin
      ts_q <= ts_q + TSW'(1);

      for (int unsigned b = 0; b < NBANKS; b = b + 1) begin
        q_cnt_q[b] <= q_cnt_d[b];
        for (int unsigned k = 0; k < DEPTH; k = k + 1) begin
          q_req_q[b][k]  <= q_req_d[b][k];
          q_meta_q[b][k] <= q_meta_d[b][k];
          q_ts_q[b][k]   <= q_ts_d[b][k];
          q_pts_q[b][k]  <= q_pts_d[b][k];
        end
      end

      if (push_ok_c) begin
        push_ctr_q[push_bank] <= push_ctr_q[push_bank] + 32'd1;
      end

      // Service: the head moves into the in-service register; its queue wait
      // is measured against the module's own timestamp.
      if (svc_hs) begin
        inf_valid_q <= 1'b1;
        inf_req_q   <= q_req_q[arb_sel][0];
        inf_meta_q  <= q_meta_q[arb_sel][0];
        inf_ts_q    <= q_ts_q[arb_sel][0];
        svc_ctr_q[arb_sel] <= svc_ctr_q[arb_sel] + 32'd1;
        if (maxw_q[arb_sel] < 32'(ts_q - q_pts_q[arb_sel][0])) begin
          maxw_q[arb_sel] <= 32'(ts_q - q_pts_q[arb_sel][0]);
        end
      end

      // The tagless return: identity restored from the in-service register.
      if (ret_valid && ret_take) begin
        if (inf_valid_q) begin
          inf_valid_q <= 1'b0;
          ret_ctr_q   <= ret_ctr_q + 32'd1;
        end else begin
          drop_ctr_q <= drop_ctr_q + 32'd1;
        end
      end

      if (|kill) begin
        kill_ctr_q <= kill_ctr_q + kill_now;
      end
    end
  end

  // ------------------------------------------------------------- observation
  always_comb begin
    for (int unsigned b = 0; b < NBANKS; b = b + 1) begin
      o_cnt[b]      = 32'(q_cnt_q[b]);
      o_push_ctr[b] = push_ctr_q[b];
      o_svc_ctr[b]  = svc_ctr_q[b];
      o_max_wait[b] = maxw_q[b];
    end
  end
  assign o_kill_ctr       = kill_ctr_q;
  assign o_ret_ctr        = ret_ctr_q;
  assign o_drop_ctr       = drop_ctr_q;
  assign o_inflight_valid = inf_valid_q;
  assign o_inflight_meta  = inf_meta_q;

endmodule

`endif  // MOSAIC_MEM_BANK_SV_
`resetall
