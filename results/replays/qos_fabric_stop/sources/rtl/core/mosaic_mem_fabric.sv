// ============================================================================
// mosaic_mem_fabric -- the Core-suitable memory QoS fabric (I-062/V-063).
//
// This is the composition the leaf scheduler (mosaic_mem_qos, unchanged, still
// the accepted three-class leaf instance) was not: it carries the *real*
// `mosaic_uop_pkg::mem_req_t` payload through bounded per-class queues, an
// explicit **reserved WALK class** so the page-table walkers participate in
// finite progress instead of riding an unproven priority bypass, a real bank
// service layer (mosaic_mem_bank) with queued per-bank credits over the single
// outstanding tagless external port, and live owner/class/tag response
// routing. The class is the request's own identity -- what it is, not a
// priority somebody handed it:
//
//   class | lanes      | identity                        | policy role
//   ------+------------+---------------------------------+------------------
//     0   | 0, 1       | WALK: a PTW / IPTW PTE beat     | reserved share + age
//     1   | 2          | SCALAR: demand, refill, bypass  | reserved share (floor)
//     2   | 3          | PREFETCH: a prefetch line beat  | bounded share
//     3   | 4          | BULK: streaming vector traffic  | quota (ceiling)
//
// The mechanisms are the leaf's -- the same windowed quota (a window is the
// sum of the quotas' worth of grants), the same age escape (the only
// over-quota path), the same exactness argument, which is per-class and does
// not care how many classes there are -- with one addition the leaf did not
// need: **selection is bank-admission-aware**. A class head is a candidate
// only if its own bank queue has room, so a hotspot bank's full queue can
// never cost another class its share; it can only cost its own entries time,
// and that cost is bounded because bank queues drain under the same monitored
// assumption as the port.
//
// ------------------------------------------------------------- the lifetime
//
//     producer lane --(valid&ready, once)--> class queue --(grant, once)-->
//     bank queue --(service, once)--> in-service register --(tagless return)
//     --> presentation register --> egress lane --(ready, once)
//
// Ownership transfers exactly once at each arrow: the payload is parked in the
// queue entry itself (the entry *is* the parked `mem_req_t`, uniquely
// identified by its lane, producer tag and arrival timestamp), a grant pops
// the class queue, a service handshake pops the bank queue, and the tagless
// return is re-identified from the in-service register, never from the wire.
// An entry is in exactly one stage; `o_live_ctr` counts them all and a driver
// checks it against its own tally every cycle. `o_drop_ctr` must stay zero.
//
// -------------------------------------------------------------- cancellation
//
// A producer withdraws queued work by (lane, tag): every queued entry of that
// lane carrying the tag is removed -- for a prefetch line cancelled while its
// beats are queued, all of them -- and none of them is ever presented. The
// entry granted this cycle is served, not cancelled; an entry already in
// service always completes and is presented exactly once (a cancelled
// in-service transaction would hold the single port for work nobody wants --
// the deadlock this rule removes). An unaccepted withdrawal is a no-op and
// consumes no response. A producer therefore reuses a tag only when every
// earlier entry carrying it has been presented or withdrawn, and a withdrawn
// entry can never alias a later one.
//
// -------------------------------------------------------- the assumption(s)
//
//   1. bounded downstream: while work is pending, the external port completes
//      a transaction within `D_MAX` cycles of accepting it. Monitored:
//      `o_busy_run_max` / sticky `o_assumption_violated`.
//   2. live egress consumers: each egress lane's consumer eventually takes a
//      presented response. The presentation register is one entry deep (the
//      honest serialization of the single tagless return); a consumer that
//      parks a response indefinitely backpressures the return path, which is
//      an assumption violation of this kind, not a policy failure.
//   3. a producer withdraws a tag only while it is still live-or-draining, so
//      a withdrawal can never race a reuse.
//
// Every waiting bound a driver reports is computed from the geometry this
// module reads back (`o_window`, `o_age_limit`, `o_d_max`, `o_qdepth`,
// `o_banks`, `o_bank_depth`) and is void for any stretch where assumption 1
// was violated. Per-class *maximum* wait (`o_max_wait[c]`) is measured in the
// RTL, not averaged.
//
// -------------------------------------------------------------- the control
//
// `qos_en = 0` is the naive throughput-first rule the card forbids -- BULK,
// then PREFETCH, then SCALAR, then WALK, no quota, no age -- the control that
// shows the stimulus reaches the fail mode (sustained bulk starving the
// walkers and the scalar chain). The class of a request never depends on
// `qos_en`; the delivered bytes never depend on it either.
//
// ------------------------------------------------------------------ mutants
//
// `-DMOSAIC_QF_MUTANT_*` injects one defect each; none is in a shipping build:
//
//   WALK_STARVE      the WALK class is excluded from both the eligible and
//                    the aged candidate sets: bulk permanently preempts the
//                    walkers -- the fail mode the leaf's card names, with the
//                    walkers as the victim.
//   LOST_PF_ORIGIN   the PREFETCH lane is classified SCALAR -- precisely the
//                    defect of today's unrouted line path, where a prefetch
//                    beat is indistinguishable from a demand beat. Caught by
//                    the class-of-origin check, not by a timeout.
//   BANK_RSP_ALIAS   the return's identity is taken from the most recent
//                    admission instead of the in-service register: a response
//                    routes to the wrong owner/class/tag.
//   CANCEL_REUSE     a withdrawal removes only the oldest matching entry, so
//                    the rest of a cancelled line leaks into service and can
//                    alias a reuse of the same tag.
//   ORDER            the selected class serves its newest entry instead of its
//                    oldest: per-class response order (the endpoint's and the
//                    walkers' in-order contract) breaks.
// ============================================================================

`default_nettype none
`resetall

`ifndef MOSAIC_MEM_FABRIC_SV_
`define MOSAIC_MEM_FABRIC_SV_

`include "mosaic_pkg.sv"
`include "mosaic_uop_pkg.sv"

module mosaic_mem_fabric #(
  // Bank geometry: governs the actual bank service instance attached below.
  parameter int unsigned NBANKS       = 4,
  parameter int unsigned BANK_DEPTH   = 4,
  parameter int unsigned BANK_SEL_LSB = 3,
  // The class queues' depth (per class) and the policy's constants.
  parameter int unsigned QDEPTH       = 4,
  parameter int unsigned AGE_LIMIT    = 32,
  parameter int unsigned D_MAX        = 4,
  parameter int unsigned TAGW         = 8,
  parameter int unsigned Q_WALK       = 1,
  parameter int unsigned Q_SCALAR     = 4,
  parameter int unsigned Q_PREFETCH   = 1,
  parameter int unsigned Q_BULK       = 2,
  localparam int unsigned LANES       = 5,   // 0 walkD, 1 walkI, 2 scalar, 3 pf, 4 bulk
  localparam int unsigned EGR         = 4,   // 0 walkD, 1 walkI, 2 dc, 3 bulk
  localparam int unsigned N           = 4,
  localparam int unsigned CLSW        = 2,
  localparam int unsigned LANEW       = 3,
  localparam int unsigned META_W      = TAGW + LANEW,   // {tag, lane}
  localparam int unsigned QW          = 8,
  localparam int unsigned WINW        = 4,
  localparam int unsigned CNTW        = $clog2(QDEPTH + 1),
  localparam int unsigned TSW         = 32,
  localparam int unsigned SELW        = (NBANKS <= 2) ? 1 : $clog2(NBANKS),
  localparam int unsigned BANK_MASK   = NBANKS - 1
) (
    input  logic clk,
    input  logic rst,

    // The policy selector. 1 = the rule above, 0 = the naive control. The
    // class of a request never depends on it.
    input  logic                              qos_en,

    // ---------------------------------------------------- producer lanes
    input  logic [LANES-1:0]                  req_valid,
    output logic [LANES-1:0]                  req_ready,
    input  mosaic_uop_pkg::mem_req_t [LANES-1:0] req_payload,
    input  logic [LANES-1:0][TAGW-1:0]        req_tag,
    // Withdraw queued work by (lane, tag). See *cancellation* above.
    input  logic [LANES-1:0]                  req_cancel,
    input  logic [LANES-1:0][TAGW-1:0]        req_cancel_tag,

    // ------------------------------------------------------ egress lanes
    output logic [EGR-1:0]                    rsp_valid,
    input  logic [EGR-1:0]                    rsp_ready,
    output mosaic_uop_pkg::mem_rsp_t [EGR-1:0] rsp_payload,
    output logic [EGR-1:0][CLSW-1:0]          rsp_cls,
    output logic [EGR-1:0][TAGW-1:0]          rsp_tag,

    // --------------------------------- the single outstanding tagless port
    output logic                              svc_valid,
    input  logic                              svc_ready,
    output mosaic_uop_pkg::mem_req_t          svc_req,
    input  logic                              ret_valid,
    output logic                              ret_ready,
    input  mosaic_uop_pkg::mem_rsp_t          ret_rsp,

    // ---------------------------------------------------------- counters
    output logic [31:0]                       o_grant_ctr,
    output logic [31:0]                       o_escape_ctr,
    output logic [31:0]                       o_accept_ctr,
    output logic [31:0]                       o_refuse_ctr,
    output logic [31:0]                       o_cancel_ctr,   // class-queue removals
    output logic [31:0]                       o_drain_ctr,    // bank-side removals
    output logic [31:0]                       o_drop_ctr,     // must stay zero
    output logic [31:0]                       o_ret_ctr,
    output logic [31:0]                       o_stall_ctr,
    output logic [31:0]                       o_idle_ctr,
    output logic [31:0]                       o_live_ctr,     // entries in fabric
    output logic [31:0]                       o_busy_run_max,
    output logic                              o_assumption_violated,

    // ------------------------------------------- policy observation (per class)
    output logic [31:0]                       o_used      [N],
    output logic [31:0]                       o_pend      [N],
    output logic [31:0]                       o_quota     [N],
    output logic [31:0]                       o_max_wait  [N],  // admit -> response
    output logic [31:0]                       o_cls_grant [N],  // grants per class
    output logic [31:0]                       o_window_grants,
    output logic [31:0]                       o_window_index,

    // -------------------------------------------- bank observation (per bank)
    output logic [31:0]                       o_bank_cnt  [NBANKS],
    output logic [31:0]                       o_bank_push [NBANKS],
    output logic [31:0]                       o_bank_svc  [NBANKS],
    output logic [31:0]                       o_bank_maxw [NBANKS],

    // -------------------------------------------------- geometry read-back
    output logic [31:0]                       o_window,
    output logic [31:0]                       o_age_limit,
    output logic [31:0]                       o_d_max,
    output logic [31:0]                       o_qdepth,
    output logic [31:0]                       o_banks,
    output logic [31:0]                       o_bank_depth,
    output logic [31:0]                       o_bank_sel_lsb,
    output logic [31:0]                       o_classes,
    output logic [31:0]                       o_lanes
);

  generate
    if ((NBANKS < 1) || (NBANKS > 4) || ((NBANKS & (NBANKS - 1)) != 0) ||
        (QDEPTH < 1) || (BANK_DEPTH < 1)) begin : g_bad_geometry
      mosaic_mem_fabric_geometry_violation u_geometry ();
    end
  endgenerate

  // ----------------------------------------------------------- the identity
  localparam logic [CLSW-1:0] QF_C_WALK     = CLSW'(0);
  localparam logic [CLSW-1:0] QF_C_SCALAR   = CLSW'(1);
  localparam logic [CLSW-1:0] QF_C_PREFETCH = CLSW'(2);
  localparam logic [CLSW-1:0] QF_C_BULK     = CLSW'(3);

  // The identity of a lane: its class (the policy object) and its egress lane
  // (the response destination). A prefetch beat is *classified* PREFETCH and
  // *routed* to the dc egress, because the line bridge assembles the line the
  // prefetcher filled; the class is the QoS identity, the egress the consumer.
`ifdef MOSAIC_QF_MUTANT_LOST_PF_ORIGIN
  // MUTANT: the prefetch lane is classified SCALAR -- today's unrouted-line
  // defect, where nothing distinguishes a prefetch beat from a demand beat.
  localparam logic [LANES-1:0][CLSW-1:0] LANE_CLS =
      {CLSW'(QF_C_BULK), CLSW'(QF_C_SCALAR), CLSW'(QF_C_SCALAR),
       CLSW'(QF_C_SCALAR), CLSW'(QF_C_WALK)};
`else
  localparam logic [LANES-1:0][CLSW-1:0] LANE_CLS =
      {CLSW'(QF_C_BULK), CLSW'(QF_C_PREFETCH), CLSW'(QF_C_SCALAR),
       CLSW'(QF_C_WALK), CLSW'(QF_C_WALK)};
`endif
  // Egress of each lane: both walk lanes to their own walker, scalar and
  // prefetch to the dc egress (the line bridge / cache path), bulk to the
  // vector engine.
  localparam logic [LANES-1:0][1:0] LANE_EGR = {2'd3, 2'd2, 2'd2, 2'd1, 2'd0};

  localparam int unsigned QF_WINDOW = Q_WALK + Q_SCALAR + Q_PREFETCH + Q_BULK;
  localparam logic [N*QW-1:0] QF_QUOTA =
      {QW'(Q_BULK), QW'(Q_PREFETCH), QW'(Q_SCALAR), QW'(Q_WALK)};

  // ------------------------------------------------------------------- state
  mosaic_uop_pkg::mem_req_t q_req_q [N][QDEPTH];
  mosaic_uop_pkg::mem_req_t q_req_d [N][QDEPTH];
  logic [META_W-1:0]        q_meta_q [N][QDEPTH];
  logic [META_W-1:0]        q_meta_d [N][QDEPTH];
  logic [TSW-1:0]           q_ts_q   [N][QDEPTH];
  logic [TSW-1:0]           q_ts_d   [N][QDEPTH];
  logic [CNTW-1:0]          q_cnt_q  [N];
  logic [CNTW-1:0]          q_cnt_d  [N];

  logic [QW-1:0]   used_q [N];
  logic [WINW-1:0] win_grants_q;
  logic [31:0]     win_index_q;
  logic [TSW-1:0]  ts_q;

  logic [31:0] grant_ctr_q;
  logic [31:0] escape_ctr_q;
  logic [31:0] accept_ctr_q;
  logic [31:0] refuse_ctr_q;
  logic [31:0] cancel_ctr_q;
  logic [31:0] drop_ctr_q;
  logic [31:0] stall_ctr_q;
  logic [31:0] idle_ctr_q;
  logic [31:0] cls_grant_q [N];
  logic [31:0] maxw_q      [N];

  // The presentation register: the response's live owner/class/tag while the
  // egress consumer takes it.
  logic                      pres_valid_q;
  logic [1:0]                pres_egr_q;
  logic [CLSW-1:0]           pres_cls_q;
  logic [TAGW-1:0]           pres_tag_q;
  mosaic_uop_pkg::mem_rsp_t  pres_rsp_q;
  logic [TSW-1:0]            pres_ts_q;
  logic [1:0]                pres_egr_eff;
  logic [CLSW-1:0]           pres_cls_eff;
  logic [TAGW-1:0]           pres_tag_eff;
`ifdef MOSAIC_QF_MUTANT_BANK_RSP_ALIAS
  // MUTANT state: the most recent admission's identity, which the return is
  // aliased to instead of the in-service entry's.
  logic [LANEW-1:0]          last_admit_lane_q;
  logic [TAGW-1:0]           last_admit_tag_q;
  logic                      last_admit_seen_q;
`endif

  logic [31:0] run_q;
  logic [31:0] run_max_q;
  logic        viol_q;

  // The bank service layer instance: queued credits, oldest-first service and
  // the in-service identity of the tagless return.
  logic [NBANKS-1:0]         bank_room;
  logic                      bank_push_ready;
  logic                      bank_svc_valid;
  logic                      bank_out_valid;
  logic [META_W-1:0]         bank_out_meta;
  logic [TSW-1:0]            bank_out_ts;
  mosaic_uop_pkg::mem_rsp_t  bank_out_rsp;
  logic [31:0]               bank_cnt    [NBANKS];
  logic [31:0]               bank_push   [NBANKS];
  logic [31:0]               bank_svc    [NBANKS];
  logic [31:0]               bank_maxw   [NBANKS];
  logic [31:0]               bank_kill_ctr;
  logic [31:0]               bank_ret_ctr;
  logic [31:0]               bank_drop_ctr;
  logic                      bank_inf_valid;

  // ------------------------------------------------------------ combinational
  logic [LANES-1:0] push_ok;
  logic [N-1:0]     pend;
  logic [N-1:0]     elig;
  logic [N-1:0]     aged;
  logic [N-1:0]     room_c;
  logic [N-1:0]     cand_elig;
  logic [N-1:0]     cand_age;
  logic [N-1:0]     pick;
  logic             pend_any;
  logic             sel_found;
  logic [CLSW-1:0]  sel_c;
  logic [31:0]      sel_k;
  logic [TSW-1:0]   sel_key;
  logic [TSW-1:0]   cand_key;
  logic [SELW-1:0]  head_bank [N];
  logic [LANEW-1:0] el_lane;
  logic             el_kill;
  logic [N-1:0][QDEPTH-1:0] q_kill;
  logic [LANES-1:0] kill_seen;
  logic             grant;
  logic             escape;
  logic             charge;
  logic             ret_take_c;
  logic [LANEW-1:0] out_lane;
  logic [EGR-1:0]   rsp_hs;
  logic [31:0]      run_next;
  logic [31:0]      cancel_now;
  logic [31:0]      accept_now;
  logic [31:0]      refuse_now;
  logic [31:0]      live_total;

  // ------------------------------------------------------------- admission
  // Ready is a function of the registered count alone: no dependence on
  // valid, no path from the service port into a producer-facing ready.
  always_comb begin
    for (int unsigned l = 0; l < LANES; l = l + 1) begin
      req_ready[l] = (q_cnt_q[LANE_CLS[l]] < CNTW'(QDEPTH));
      push_ok[l]   = req_valid[l] && req_ready[l];
    end
  end
  always_comb begin
    accept_now = 32'd0;
    refuse_now = 32'd0;
    for (int unsigned l = 0; l < LANES; l = l + 1) begin
      if (push_ok[l]) begin
        accept_now = accept_now + 32'd1;
      end
      if (req_valid[l] && !req_ready[l]) begin
        refuse_now = refuse_now + 32'd1;
      end
    end
  end

  // ------------------------------------------------- candidates for a grant
  // A class head is a candidate when its class is under quota (or aged) *and*
  // its own bank has queue room, so a saturated bank never blocks another
  // class's share.
  always_comb begin
    for (int unsigned c = 0; c < N; c = c + 1) begin
      head_bank[c] = SELW'(q_req_q[c][0].addr[BANK_SEL_LSB +: SELW]) & SELW'(BANK_MASK);
      pend[c]      = (q_cnt_q[c] != CNTW'(0));
      elig[c]      = pend[c] && (used_q[c] < QF_QUOTA[c*QW +: QW]);
      aged[c]      = pend[c] && ((ts_q - q_ts_q[c][0]) >= TSW'(AGE_LIMIT));
      room_c[c]    = bank_room[head_bank[c]];
      cand_elig[c] = elig[c] && room_c[c];
      cand_age[c]  = aged[c] && room_c[c];
    end
`ifdef MOSAIC_QF_MUTANT_WALK_STARVE
    // MUTANT: the WALK class is never a candidate -- not eligible, not aged --
    // so sustained bulk and prefetch permanently preempt the walkers.
    cand_elig[QF_C_WALK] = 1'b0;
    cand_age[QF_C_WALK]  = 1'b0;
`endif
  end

  // The pick set: under quota first, then the age escape (the only over-quota
  // path), then the naive control.
  always_comb begin
    if (qos_en) begin
      pick = (|cand_elig) ? cand_elig : cand_age;
    end else begin
      // Naive throughput-first: bulk, then prefetch, then scalar, walk last.
      pick = '0;
      if (cand_elig[QF_C_BULK] || cand_age[QF_C_BULK]) begin
        pick[QF_C_BULK] = 1'b1;
      end else if (cand_elig[QF_C_PREFETCH] || cand_age[QF_C_PREFETCH]) begin
        pick[QF_C_PREFETCH] = 1'b1;
      end else if (cand_elig[QF_C_SCALAR] || cand_age[QF_C_SCALAR]) begin
        pick[QF_C_SCALAR] = 1'b1;
      end else begin
        pick[QF_C_WALK] = cand_elig[QF_C_WALK] || cand_age[QF_C_WALK];
      end
    end
  end

  // The oldest head among the picked classes wins. `sel_k` is the entry the
  // grant takes out of the winning queue: the head, except in the ORDER
  // mutant, which takes the newest entry and so breaks the per-class
  // in-order contract.
  always_comb begin
    sel_found = 1'b0;
    sel_c     = {CLSW{1'b0}};
    sel_key   = {TSW{1'b1}};
    for (int unsigned c = 0; c < N; c = c + 1) begin
      cand_key = q_ts_q[c][0];
      if (pick[c] && (!sel_found || (cand_key < sel_key))) begin
        sel_found = 1'b1;
        sel_c     = CLSW'(c);
        sel_key   = cand_key;
      end
    end
  end
  always_comb begin
`ifdef MOSAIC_QF_MUTANT_ORDER
    sel_k = sel_found ? (32'(q_cnt_q[sel_c]) - 32'd1) : 32'd0;
`else
    sel_k = 32'd0;
`endif
  end

  // Pending work and live entries: class queues + bank queues (in service and
  // presented are counted live but not pending).
  always_comb begin
    live_total = 32'd0;
    for (int unsigned c = 0; c < N; c = c + 1) begin
      live_total = live_total + 32'(q_cnt_q[c]);
    end
    for (int unsigned b = 0; b < NBANKS; b = b + 1) begin
      live_total = live_total + bank_cnt[b];
    end
  end
  assign pend_any = (live_total != 32'd0);
  assign run_next = (pend_any && bank_inf_valid) ? (run_q + 32'd1) : 32'd0;

  always_comb begin
    grant  = sel_found;
    escape = qos_en && sel_found && !(|cand_elig);
    charge = qos_en && grant;
  end

  // -------------------------------------------------------------- cancellation
  // Class-queue removals (decided once here; counted below and removed by the
  // next-state rebuild): every queued entry whose own lane has an active
  // withdrawal and whose tag matches that lane's withdrawal, except the entry
  // granted this cycle (it is served, not cancelled). The bank layer removes
  // its own queued matches; the entry in service is never removed anywhere.
  always_comb begin
    q_kill    = '0;
    kill_seen = '0;
    el_lane   = '0;
    el_kill   = 1'b0;
    for (int unsigned c = 0; c < N; c = c + 1) begin
      for (int unsigned k = 0; k < QDEPTH; k = k + 1) begin
        if (k < q_cnt_q[c]) begin
          el_lane = q_meta_q[c][k][META_W-1 -: LANEW];
          el_kill = req_cancel[el_lane] &&
                    (q_meta_q[c][k][TAGW-1:0] == req_cancel_tag[el_lane]);
          if (el_kill) begin
`ifdef MOSAIC_QF_MUTANT_CANCEL_REUSE
            // MUTANT: a withdrawal removes only the oldest matching entry of
            // the cancelling lane (scan order = admission order per queue);
            // the first match consumes the lane's whole kill, so the rest of
            // a cancelled line leaks into service and answers after the line
            // was declared dead. The granted entry, excluded from removal in
            // every configuration, eats the kill like any other first match.
            if (!kill_seen[el_lane]) begin
              kill_seen[el_lane] = 1'b1;
              q_kill[c][k] = !(sel_found && (CLSW'(c) == sel_c) && (32'(k) == sel_k));
            end
`else
            q_kill[c][k] = !(sel_found && (CLSW'(c) == sel_c) && (32'(k) == sel_k));
`endif
          end
        end
      end
    end
  end
  always_comb begin
    cancel_now = 32'd0;
    for (int unsigned c = 0; c < N; c = c + 1) begin
      for (int unsigned k = 0; k < QDEPTH; k = k + 1) begin
        if (q_kill[c][k]) begin
          cancel_now = cancel_now + 32'd1;
        end
      end
    end
  end

  // --------------------------------------------------------- response routing
  // The tagless return is re-identified from the in-service register (its
  // lane gives the class and the egress), presented until the egress takes it.
`ifdef MOSAIC_QF_MUTANT_BANK_RSP_ALIAS
  // MUTANT: the presentation identity comes from the most recent admission,
  // not from the entry the return belongs to. A response routes to the wrong
  // egress/class/tag whenever an entry was admitted after the one in service.
  assign pres_egr_eff = last_admit_seen_q ? LANE_EGR[last_admit_lane_q] : pres_egr_q;
  assign pres_cls_eff = last_admit_seen_q ? LANE_CLS[last_admit_lane_q] : pres_cls_q;
  assign pres_tag_eff = last_admit_seen_q ? last_admit_tag_q : pres_tag_q;
`else
  assign pres_egr_eff = pres_egr_q;
  assign pres_cls_eff = pres_cls_q;
  assign pres_tag_eff = pres_tag_q;
`endif
  // The external port may present its return exactly when the presentation
  // register is free; the port holds the response until then.
  assign ret_ready = !pres_valid_q;
  assign ret_take_c = !pres_valid_q;
  assign out_lane   = bank_out_meta[META_W-1 -: LANEW];
  always_comb begin
    for (int unsigned e = 0; e < EGR; e = e + 1) begin
      rsp_valid[e]   = pres_valid_q && (pres_egr_eff == 2'(e));
      rsp_payload[e] = pres_rsp_q;
      rsp_cls[e]     = pres_cls_eff;
      rsp_tag[e]     = pres_tag_eff;
      rsp_hs[e]      = rsp_valid[e] && rsp_ready[e];
    end
  end

  // ------------------------------------------------------------- next state
  // Every element of every next-state array is assigned on every evaluation:
  // the arrays are pre-cleared, survivors and the cycle's admissions are
  // written over the cleared values, so no path can leave a latch.
  always_comb begin
    int unsigned wr;
    logic        popped;
    for (int unsigned c = 0; c < N; c = c + 1) begin
      wr     = 0;
      popped = sel_found && (CLSW'(c) == sel_c);
      for (int unsigned k = 0; k < QDEPTH; k = k + 1) begin
        q_req_d[c][k]  = mosaic_uop_pkg::mem_req_t'('0);
        q_meta_d[c][k] = {META_W{1'b0}};
        q_ts_d[c][k]   = {TSW{1'b0}};
      end
      for (int unsigned k = 0; k < QDEPTH; k = k + 1) begin
        if (k < q_cnt_q[c]) begin
          if (!(popped && (32'(k) == sel_k)) && !q_kill[c][k]) begin
            q_req_d[c][wr]  = q_req_q[c][k];
            q_meta_d[c][wr] = q_meta_q[c][k];
            q_ts_d[c][wr]   = q_ts_q[c][k];
            wr = wr + 1;
          end
        end
      end
      // The newly accepted entries of this class, after the survivors.
      for (int unsigned l = 0; l < LANES; l = l + 1) begin
        if (push_ok[l] && (LANE_CLS[l] == CLSW'(c))) begin
          q_req_d[c][wr]  = req_payload[l];
          q_meta_d[c][wr] = {req_tag[l], LANEW'(l)};
          q_ts_d[c][wr]   = ts_q;
          wr = wr + 1;
        end
      end
      q_cnt_d[c] = CNTW'(wr);
    end
  end

  // ------------------------------------------------------------------ the bank
  /* verilator lint_off PINCONNECTEMPTY */
  mosaic_mem_bank #(
    .NBANKS      (NBANKS),
    .DEPTH       (BANK_DEPTH),
    .SEL_LSB     (BANK_SEL_LSB),
    .LANES       (LANES),
    .TAGW        (TAGW),
    .LANEW       (LANEW)
  ) u_bank (
    .clk               (clk),
    .rst               (rst),
    .push_valid        (grant),
    .push_ready        (bank_push_ready),
    .push_req          (q_req_q[sel_c][sel_k]),
    .push_meta         (q_meta_q[sel_c][sel_k]),
    .push_ts           (q_ts_q[sel_c][sel_k]),
    .o_room            (bank_room),
    .svc_valid         (bank_svc_valid),
    .svc_ready         (svc_ready),
    .svc_req           (svc_req),
    .ret_valid         (ret_valid),
    .ret_take          (ret_take_c),
    .ret_rsp           (ret_rsp),
    .out_valid         (bank_out_valid),
    .out_meta          (bank_out_meta),
    .out_ts            (bank_out_ts),
    .out_rsp           (bank_out_rsp),
    .cancel_valids     (req_cancel),
    .cancel_tags       (req_cancel_tag),
    .o_cnt             (bank_cnt),
    .o_push_ctr        (bank_push),
    .o_svc_ctr         (bank_svc),
    .o_max_wait        (bank_maxw),
    .o_kill_ctr        (bank_kill_ctr),
    .o_ret_ctr         (bank_ret_ctr),
    .o_drop_ctr        (bank_drop_ctr),
    .o_inflight_valid  (bank_inf_valid),
    .o_inflight_meta   ()
  );
  /* verilator lint_on PINCONNECTEMPTY */

  // ------------------------------------------------------------------ the edge
  always_ff @(posedge clk) begin
    if (rst) begin
      ts_q          <= {TSW{1'b0}};
      win_grants_q  <= {WINW{1'b0}};
      win_index_q   <= 32'd0;
      grant_ctr_q   <= 32'd0;
      escape_ctr_q  <= 32'd0;
      accept_ctr_q  <= 32'd0;
      refuse_ctr_q  <= 32'd0;
      cancel_ctr_q  <= 32'd0;
      drop_ctr_q    <= 32'd0;
      stall_ctr_q   <= 32'd0;
      idle_ctr_q    <= 32'd0;
      run_q         <= 32'd0;
      run_max_q     <= 32'd0;
      viol_q        <= 1'b0;
      pres_valid_q  <= 1'b0;
      pres_egr_q    <= 2'd0;
      pres_cls_q    <= {CLSW{1'b0}};
      pres_tag_q    <= {TAGW{1'b0}};
      pres_rsp_q    <= mosaic_uop_pkg::mem_rsp_t'('0);
      pres_ts_q     <= {TSW{1'b0}};
`ifdef MOSAIC_QF_MUTANT_BANK_RSP_ALIAS
      last_admit_lane_q <= {LANEW{1'b0}};
      last_admit_tag_q  <= {TAGW{1'b0}};
      last_admit_seen_q <= 1'b0;
`endif
      for (int unsigned c = 0; c < N; c = c + 1) begin
        q_cnt_q[c]     <= CNTW'(0);
        used_q[c]      <= {QW{1'b0}};
        cls_grant_q[c] <= 32'd0;
        maxw_q[c]      <= 32'd0;
        for (int unsigned k = 0; k < QDEPTH; k = k + 1) begin
          q_req_q[c][k]  <= mosaic_uop_pkg::mem_req_t'('0);
          q_meta_q[c][k] <= {META_W{1'b0}};
          q_ts_q[c][k]   <= {TSW{1'b0}};
        end
      end
    end else begin
      ts_q <= ts_q + TSW'(1);

      for (int unsigned c = 0; c < N; c = c + 1) begin
        q_cnt_q[c] <= q_cnt_d[c];
        for (int unsigned k = 0; k < QDEPTH; k = k + 1) begin
          q_req_q[c][k]  <= q_req_d[c][k];
          q_meta_q[c][k] <= q_meta_d[c][k];
          q_ts_q[c][k]   <= q_ts_d[c][k];
        end
      end

      // Admission / refusal accounting (both can happen on several lanes in
      // one cycle, so the cycle's totals are summed first).
      accept_ctr_q <= accept_ctr_q + accept_now;
      refuse_ctr_q <= refuse_ctr_q + refuse_now;
`ifdef MOSAIC_QF_MUTANT_BANK_RSP_ALIAS
      // MUTANT state: the identity of the most recent admission, which the
      // return is aliased to. A scalar/pf tie picks the lower lane.
      last_admit_seen_q <= 1'b0;
      for (int unsigned l = 0; l < LANES; l = l + 1) begin
        if (push_ok[l]) begin
          last_admit_lane_q <= LANEW'(l);
          last_admit_tag_q  <= req_tag[l];
          last_admit_seen_q <= 1'b1;
        end
      end
`endif

      // The grant: charge the window exactly as the leaf charges it.
      if (grant) begin
        grant_ctr_q <= grant_ctr_q + 32'd1;
        cls_grant_q[sel_c] <= cls_grant_q[sel_c] + 32'd1;
        if (escape) begin
          escape_ctr_q <= escape_ctr_q + 32'd1;
        end
        if (!bank_push_ready) begin
          // The candidate set consulted this bank's room, so this cannot
          // happen; if it ever does it is a lost entry, i.e. a drop.
          drop_ctr_q <= drop_ctr_q + 32'd1;
        end
      end
      if (charge) begin
        if (win_grants_q == WINW'(QF_WINDOW - 1)) begin
          win_grants_q <= {WINW{1'b0}};
          win_index_q  <= win_index_q + 32'd1;
          for (int unsigned c = 0; c < N; c = c + 1) begin
            used_q[c] <= {QW{1'b0}};
          end
        end else begin
          win_grants_q <= win_grants_q + WINW'(1);
          used_q[sel_c] <= used_q[sel_c] + QW'(1);
        end
      end

      // Cancellation accounting: the class-queue removals here, the bank's
      // removals through its own counter.
      cancel_ctr_q <= cancel_ctr_q + cancel_now;

      // The return becomes a live response, presented until its egress takes
      // it. The wait is measured from the entry's admission (carried through
      // the bank queues and the in-service register), per class.
      if (bank_out_valid) begin
        pres_valid_q <= 1'b1;
        pres_egr_q   <= LANE_EGR[out_lane];
        pres_cls_q   <= LANE_CLS[out_lane];
        pres_tag_q   <= bank_out_meta[TAGW-1:0];
        pres_ts_q    <= bank_out_ts;
        pres_rsp_q   <= bank_out_rsp;
      end
      for (int unsigned e = 0; e < EGR; e = e + 1) begin
        if (rsp_hs[e] && !bank_out_valid) begin
          if (maxw_q[pres_cls_q] < 32'(ts_q - pres_ts_q)) begin
            maxw_q[pres_cls_q] <= 32'(ts_q - pres_ts_q);
          end
          pres_valid_q <= 1'b0;
        end
      end

      if (pend_any && bank_inf_valid) begin
        stall_ctr_q <= stall_ctr_q + 32'd1;
      end
      if (pend_any && !sel_found) begin
        idle_ctr_q <= idle_ctr_q + 32'd1;
      end

      // The assumption. `run_next` is this cycle's run length; sticky until
      // reset.
      run_q <= run_next;
      if (run_next > run_max_q) begin
        run_max_q <= run_next;
      end
      if (run_next > 32'(D_MAX)) begin
        viol_q <= 1'b1;
      end
    end
  end

  // ------------------------------------------------------------- observation
  assign o_grant_ctr   = grant_ctr_q;
  assign o_escape_ctr  = escape_ctr_q;
  assign o_accept_ctr  = accept_ctr_q;
  assign o_refuse_ctr  = refuse_ctr_q;
  assign o_cancel_ctr  = cancel_ctr_q;
  assign o_drain_ctr   = bank_kill_ctr;
  assign o_drop_ctr    = drop_ctr_q + bank_drop_ctr;
  assign o_ret_ctr     = bank_ret_ctr;
  assign o_stall_ctr   = stall_ctr_q;
  assign o_idle_ctr    = idle_ctr_q;
  assign o_busy_run_max = run_max_q;
  assign o_assumption_violated = viol_q;
  assign o_window_grants = 32'(win_grants_q);
  assign o_window_index  = win_index_q;
  assign o_window        = 32'(QF_WINDOW);
  assign o_age_limit     = 32'(AGE_LIMIT);
  assign o_d_max         = 32'(D_MAX);
  assign o_qdepth        = 32'(QDEPTH);
  assign o_banks         = 32'(NBANKS);
  assign o_bank_depth    = 32'(BANK_DEPTH);
  assign o_bank_sel_lsb  = 32'(BANK_SEL_LSB);
  assign o_classes       = 32'(N);
  assign o_lanes         = 32'(LANES);

  always_comb begin
    logic [31:0] live;
    live = live_total;
    if (bank_inf_valid) live = live + 32'd1;
    if (pres_valid_q) live = live + 32'd1;
    o_live_ctr = live;
  end

  for (genvar c = 0; c < N; c = c + 1) begin : g_observe
    assign o_used[c]      = 32'(used_q[c]);
    assign o_pend[c]      = 32'(q_cnt_q[c]);
    assign o_quota[c]     = 32'(QF_QUOTA[c*QW +: QW]);
    assign o_cls_grant[c] = cls_grant_q[c];
    assign o_max_wait[c]  = maxw_q[c];
  end

  for (genvar b = 0; b < NBANKS; b = b + 1) begin : g_bank_observe
    assign o_bank_cnt[b]  = bank_cnt[b];
    assign o_bank_push[b] = bank_push[b];
    assign o_bank_svc[b]  = bank_svc[b];
    assign o_bank_maxw[b] = bank_maxw[b];
  end

endmodule

`endif  // MOSAIC_MEM_FABRIC_SV_
`resetall
