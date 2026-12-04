// ============================================================================
// mosaic_wb_arbiter -- the completion path (work package I-026).
//
// The completion sources deliver a `mosaic_uop_pkg::wb_event_t` each: the
// cluster ALUs (sources 0..MOSAIC_CLUSTERS-1), the shared MUL/DIV unit (whose
// result arrives out of band with its identity), and the memory path, whose
// producer port was added by I-023 when the LSU was integrated into the core.
// The arity is the SOURCES parameter; the default, MOSAIC_CLUSTERS+2, matches
// the two-cluster core (two ALU sources, one MUL/DIV source, one completion
// mux for the memory path and the out-of-band completions).
// This module is the single place where a completion becomes architectural:
// it writes the value into the physical register file, tells rename that the
// producer for that (tag, generation) has written, tells the ROB the uop is
// done, publishes the *value-visible* wakeup the issue queues consume, and keeps
// the durable value where the retire path can read it back.
//
// ------------------------------------------------------- value-visible wakeup
//
// A wakeup is published **only in the cycle the value is written**, and only
// when the write was actually accepted:
//
//   * rename is the authority on "this (tag, generation) is the current owner
//     of this tag and has not written yet". A completion it refuses is stale (a
//     previous owner) or duplicate (a second producer for a generation that is
//     already written), and neither may write a physical register.
//   * The PRF write, the rename offer and the wakeup are driven from the same
//     decision in the same cycle, so the value the IQ captures is the value the
//     PRF is storing at that edge. There is no window in which a consumer can
//     be woken for a value the register file has not yet taken.
//
// The negative control `EARLY_WAKE` wakes on a completion the register file did
// not take, which is the card's "FU done 提前 wakeup, 而值在后续争用中失踪"
// stated as a defect. Its `-D` spelling is in the mutants list below.
//
// ---------------------------------------------------------------- mutants
//
// Each `MOSAIC_WB_MUTANT_<n>` injects exactly one defect the case
// (`wb.same_bank_many_producers`) must detect, so that every rule this module
// claims has a control that fails on that rule's own check. None is defined in
// the shipping build. The name appears exactly once in this file, and the sweep
// asserts that before building, so a typo cannot silently compile the shipping
// build and pass.
//
//   * `EARLY_WAKE`         the PRF write and the wakeup are driven by "has a
//                          destination" instead of "rename accepted it": the
//                          card's early-wakeup failure, stated as a defect.
//   * `SAMEBANK_DROP`      the loser of a same-bank pair is discarded instead of
//                          held, so a completion is *lost* under contention.
//   * `STALE_WRITES`       a completion rename refused as *stale* still writes
//                          the PRF and wakes a consumer.
//   * `DUP_WRITES`         a *duplicate* producer writes a generation twice.
//   * `ROB_STALE_WRITES`   a completion of a discarded macro still writes.
//   * `WAKE_NO_WRITE`      the wakeup is published on the cycle a destination
//                          is offered, without the PRF write it claims.
//   * `RT_TAG_ONLY`        the ready table answers from the tag alone, ignoring
//                          the generation the tag currently owns.
//   * `WR_CTR_PUB`         `o_wr_ctr` counts offered destinations instead of
//                          durable writes, so the counter drifts from the
//                          register file and from an independent tally.
//
// ------------------------------------------------------- one producer / write
//
// `mosaic_rename` has a single writeback port, so exactly one completion is
// published per cycle even though the PRF has one write port per bank. Two
// completions offered in one cycle are both captured (nothing is lost) and one
// is published; if both target the same bank the second is a PRF write-port
// collision and is *delayed*, never dropped -- `o_collision_ctr` counts it and
// `o_wr_ctr` proves both eventually wrote. Higher completion throughput needs a
// second rename writeback port (I-025/I-027 territory), not a second copy of
// this rule.
//
// A completion that carries no destination (a store, a fence, a branch without
// a link) still owes the ROB an answer: "this uop is done" and "here is a
// value" are separate facts (`value_valid`), and the completion is offered to
// the ROB either way.
//
// ---------------------------------------------------------- the ready table
//
// `q_*` answers, combinationally, "has this (tag, generation) been written?".
// Dispatch uses it at insert time to decide whether a source that was not ready
// when its uop was allocated has become durable while the uop waited for issue
// queue space. It is keyed on the generation, not the tag alone: a tag whose
// generation has moved on answers "not written" for the old generation, which is
// what stops a recycled tag being reported as ready for a producer that has not
// run yet.
//
// The table has one (written, generation) pair per tag and no reallocation
// input, so it distinguishes generations by their *numeric* value. The
// generation it stores is the same 7-bit allocation counter rename carries and
// the wakeup publishes, so a generation *number* recycled onto the same tag
// while the entry is still live is not distinguishable from the write that
// produced the entry until the new producer writes. That is a property of the
// generation width relative to the number of allocations a tag can be live
// through, not of this table's keying, and it is recorded as not-verified in
// results/reports/I-026-wb.md.
//
// ------------------------------------------------------------ value stash
//
// The ROB does not carry values and the PRF's read ports belong to dispatch, so
// the durable value of each completion is kept here, indexed by the ROB index,
// for the retire payload to read back. It is a copy, not an authority: the
// retire path only looks at it for a macro the ROB says is complete and whose
// descriptor says it writes a register, and the PRF remains the architectural
// file for every other consumer.
// ============================================================================

`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
`include "mosaic_pkg.sv"

// Widths are declared at file scope because a module's port list cannot see a
// module-body declaration. Every one is the contract's, not a re-derivation.
localparam int unsigned WBA_XLEN    = mosaic_cfg_pkg::MOSAIC_XLEN;
localparam int unsigned WBA_PRF_N   = mosaic_cfg_pkg::MOSAIC_INT_PRF_ENTRIES;
localparam int unsigned WBA_BANKS   = mosaic_cfg_pkg::MOSAIC_PRF_BANKS;
localparam int unsigned WBA_TAG_W   = mosaic_id_pkg::MOSAIC_ID_W_PRF_TAG;
localparam int unsigned WBA_PGEN_W  = mosaic_id_pkg::MOSAIC_ID_W_PRF_GEN;
// The generation width rename and the issue queue actually carry. rename's
// allocation generation is MOSAIC_INT_PRF_TAG_W bits and the IQ's TAG_GEN_W is
// the same value; the PRF's identity is 8 bits wide (MOSAIC_ID_W_PRF_GEN), so a
// destination generation is 8 bits on the wire and 7 bits in the structures that
// use it. The arbiter carries the 8-bit contract value and hands the low 7 bits
// to rename and to the wakeup, counting the case where the 8th bit is ever set
// rather than silently dropping it.
localparam int unsigned WBA_IGEN_W  = mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W;  // 7
`ifndef SYNTHESIS
localparam int unsigned WBA_ROB_N   = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES;
`endif
localparam int unsigned WBA_IDX_W   = mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX;
localparam int unsigned WBA_RGEN_W  = mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN;
localparam int unsigned WBA_UOP_W   = 3;   // $clog2(MOSAIC_MAX_UOPS_PER_MACRO), p0

module mosaic_wb_arbiter #(
    parameter int unsigned RET_LANES = mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH,
    // Completion-source arity: one port per cluster ALU (0..MOSAIC_CLUSTERS-1),
    // then the shared MUL/DIV unit, then the completion mux for the memory path
    // and the out-of-band completions.
    parameter int unsigned SOURCES   = mosaic_cfg_pkg::MOSAIC_CLUSTERS + 2,
    parameter int unsigned EXTRA_WB  = 0,
    parameter int unsigned EXTRA_RQ  = 0,
    // The source-index width is clog2 of the arity, floored at one bit so
    // SOURCES == 1 elaborates. Declared here for fast_wb_idx_i port sizing.
    localparam int unsigned WBA_SEL_W = (SOURCES > 1) ? $clog2(SOURCES) : 1,
    localparam int unsigned WBA_EWB_N = (EXTRA_WB > 0) ? EXTRA_WB : 1,
    localparam int unsigned WBA_ERQ_N = (EXTRA_RQ > 0) ? EXTRA_RQ : 1,
    localparam int unsigned WBA_EV_W  = $bits(mosaic_uop_pkg::wb_event_t)
) (
    input  logic                     clk,
    input  logic                     rst,

    // ------------------------------------------------- completion producers
    // Each is valid/ready with the payload held stable while valid.
    // `prod_ready` is the arbiter's statement that it has taken the completion;
    // a producer that is refused holds it, so nothing can be lost to a full
    // arbiter.
    //
    // The memory-path source is I-023's integration of I-033..I-038: a load's
    // merged, extended value with its destination, and a store's
    // destination-less completion ("this uop is done, it has no value"). Both
    // are completions with a single identity, which is exactly what a producer
    // port is, so the memory path needs no second completion path at the ROB.
    // Every source obeys the same contract: at most one completion outstanding
    // until its `prod_ready` is seen.
    input  logic [SOURCES-1:0]       prod_valid,
    input  mosaic_uop_pkg::wb_event_t prod_ev [SOURCES],
    output logic [SOURCES-1:0]       prod_ready,

    // -------------------------------------------------- PRF write ports (banks)
    output logic [WBA_BANKS-1:0]             prf_wr_en,
    output logic [WBA_BANKS-1:0]             prf_wr_gen_valid,
    output logic [WBA_BANKS*WBA_TAG_W-1:0]   prf_wr_tag,
    output logic [WBA_BANKS*WBA_PGEN_W-1:0]  prf_wr_gen,
    output logic [WBA_BANKS*WBA_XLEN-1:0]    prf_wr_data,

    // ------------------------------------------------- rename writeback (one)
    output logic                     ren_wb_valid,
    output logic [WBA_TAG_W-1:0]     ren_wb_tag,
    output logic [WBA_IGEN_W-1:0]    ren_wb_gen,
    input  logic                     ren_wb_accepted,
    input  logic                     ren_wb_stale,
    input  logic                     ren_wb_duplicate,

    // ------------------------------------------------------- ROB completion
    output logic                     rob_cmp_valid,
    output logic [WBA_IDX_W-1:0]     rob_cmp_index,
    output logic [WBA_RGEN_W-1:0]    rob_cmp_gen,
    output logic [WBA_UOP_W-1:0]     rob_cmp_uop,
    output logic                     rob_cmp_exc,
    input  logic                     rob_cmp_accepted,
    input  logic                     rob_cmp_duplicate,
    input  logic                     rob_cmp_stale,
    input  logic                     rob_cmp_bad_uop,
    // The memory path's classification of a completion (I-033..I-038). The
    // arbiter does not act on it, but it is carried so that a store's
    // completion -- an authorization with no register value -- can be counted
    // separately from a load's. The fields exist in the frozen packet and are
    // used here rather than suppressed.
    output logic [31:0]              o_store_ctr,
    output logic [31:0]              o_load_ctr,

    // ------------------------------------------------------ value-visible wakeup
    output logic                     wu_valid,
    output logic [WBA_TAG_W-1:0]     wu_tag,
    output logic [WBA_IGEN_W-1:0]    wu_gen,
    output logic [WBA_XLEN-1:0]      wu_val,

    // ------------------------------------------------------- ready-table query
    input  logic [2:0]               q_valid,
    input  logic [2:0][WBA_TAG_W-1:0] q_tag,
    input  logic [2:0][WBA_IGEN_W-1:0] q_gen,
    output logic [2:0]               q_written,

    // ------------------------------------------- durable value stash (retire)
`ifdef SYNTHESIS
    /* verilator lint_off UNUSEDSIGNAL */
`endif
    input  logic [WBA_IDX_W-1:0]     stash_rd    [0:RET_LANES-1],
`ifdef SYNTHESIS
    /* verilator lint_on UNUSEDSIGNAL */
`endif
    output logic                     stash_valid [0:RET_LANES-1],
    output logic [WBA_XLEN-1:0]      stash_value [0:RET_LANES-1],

    // ------------------------------------------------------ counters, reports
    output logic [31:0]              o_wr_ctr,
    output logic [31:0]              o_wake_ctr,
    output logic [31:0]              o_stale_ctr,
    output logic [31:0]              o_dup_ctr,
    output logic [31:0]              o_rob_stale_ctr,
    output logic [31:0]              o_rob_dup_ctr,
    output logic [31:0]              o_rob_ok_ctr,
    output logic [31:0]              o_collision_ctr,
    output logic [31:0]              o_drop_ctr,
    output logic [31:0]              o_pub_ctr,
    output logic [31:0]              o_wide_gen_ctr,
    output logic [31:0]              o_rob_bad_ctr,
    output logic                     o_pub_valid,
    output logic [WBA_IDX_W-1:0]     o_pub_index,
    output logic [WBA_RGEN_W-1:0]    o_pub_gen,
    output logic [WBA_XLEN-1:0]      o_pub_value,
    input  logic                     fast_wb_en_i  = 1'b0,
    input  logic [WBA_SEL_W-1:0]     fast_wb_idx_i = {WBA_SEL_W{1'b0}},
    input  mosaic_uop_pkg::wb_event_t fast_wb_ev_i = '0,

    // ----------------------------------------- dual-wide completion / WB
    input  logic                     fast_dual_wb_en_i = 1'b0,
    input  logic                     fast_wb1_en_i     = 1'b0,
    input  logic [WBA_SEL_W-1:0]     fast_wb1_idx_i    = {WBA_SEL_W{1'b0}},
    input  mosaic_uop_pkg::wb_event_t fast_wb1_ev_i    = '0,
    output logic                     ren_wb1_valid,
    output logic [WBA_TAG_W-1:0]     ren_wb1_tag,
    output logic [WBA_IGEN_W-1:0]    ren_wb1_gen,
    input  logic                     ren_wb1_accepted  = 1'b0,
    input  logic                     ren_wb1_stale     = 1'b0,
    input  logic                     ren_wb1_duplicate = 1'b0,
    output logic                     rob_cmp1_valid,
    output logic [WBA_IDX_W-1:0]     rob_cmp1_index,
    output logic [WBA_RGEN_W-1:0]    rob_cmp1_gen,
    output logic [WBA_UOP_W-1:0]     rob_cmp1_uop,
    output logic                     rob_cmp1_exc,
    input  logic                     rob_cmp1_accepted  = 1'b0,
    input  logic                     rob_cmp1_duplicate = 1'b0,
    input  logic                     rob_cmp1_stale     = 1'b0,
    input  logic                     rob_cmp1_bad_uop   = 1'b0,
    output logic                     wu1_valid,
    output logic [WBA_TAG_W-1:0]     wu1_tag,
    output logic [WBA_IGEN_W-1:0]    wu1_gen,
    output logic [WBA_XLEN-1:0]      wu1_val,
    output logic                     o_pub1_valid,
    output logic [WBA_IDX_W-1:0]     o_pub1_index,
    output logic [WBA_RGEN_W-1:0]    o_pub1_gen,
    output logic [WBA_XLEN-1:0]      o_pub1_value,

    // ----------------------------------------- optional extra N-wide WB slots
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [WBA_EWB_N-1:0]             fast_wbx_en_i     = '0,
    input  logic [WBA_EWB_N*WBA_SEL_W-1:0]   fast_wbx_idx_i    = '0,
    input  logic [WBA_EWB_N*WBA_EV_W-1:0]    fast_wbx_ev_i     = '0,
    output logic [WBA_EWB_N-1:0]             ren_wbx_valid,
    output logic [WBA_EWB_N*WBA_TAG_W-1:0]   ren_wbx_tag,
    output logic [WBA_EWB_N*WBA_IGEN_W-1:0]  ren_wbx_gen,
    input  logic [WBA_EWB_N-1:0]             ren_wbx_accepted  = '0,
    input  logic [WBA_EWB_N-1:0]             ren_wbx_stale     = '0,
    input  logic [WBA_EWB_N-1:0]             ren_wbx_duplicate = '0,
    output logic [WBA_EWB_N-1:0]             rob_cmpx_valid,
    output logic [WBA_EWB_N*WBA_IDX_W-1:0]   rob_cmpx_index,
    output logic [WBA_EWB_N*WBA_RGEN_W-1:0]  rob_cmpx_gen,
    output logic [WBA_EWB_N*WBA_UOP_W-1:0]   rob_cmpx_uop,
    output logic [WBA_EWB_N-1:0]             rob_cmpx_exc,
    input  logic [WBA_EWB_N-1:0]             rob_cmpx_accepted  = '0,
    input  logic [WBA_EWB_N-1:0]             rob_cmpx_duplicate = '0,
    input  logic [WBA_EWB_N-1:0]             rob_cmpx_stale     = '0,
    input  logic [WBA_EWB_N-1:0]             rob_cmpx_bad_uop   = '0,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [WBA_EWB_N-1:0]             wux_valid,
    output logic [WBA_EWB_N*WBA_TAG_W-1:0]   wux_tag,
    output logic [WBA_EWB_N*WBA_IGEN_W-1:0]  wux_gen,
    output logic [WBA_EWB_N*WBA_XLEN-1:0]    wux_val,
    output logic [WBA_EWB_N-1:0]             o_pubx_valid,
    output logic [WBA_EWB_N*WBA_IDX_W-1:0]   o_pubx_index,
    output logic [WBA_EWB_N*WBA_RGEN_W-1:0]  o_pubx_gen,
    output logic [WBA_EWB_N*WBA_XLEN-1:0]    o_pubx_value,

    // ----------------------------------------- optional extra ready-table queries
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [WBA_ERQ_N-1:0]             qx_valid_i = '0,
    input  logic [WBA_ERQ_N*WBA_TAG_W-1:0]   qx_tag_i   = '0,
    input  logic [WBA_ERQ_N*WBA_IGEN_W-1:0]  qx_gen_i   = '0,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [WBA_ERQ_N-1:0]             qx_written_o
);

  // ------------------------------------------------------------- held events
  // One holding slot per source: a source can have at most one completion
  // outstanding (its own contract), so SOURCES slots are exactly enough and
  // there is no queue whose full/empty state could lose a result.
  localparam int unsigned WBA_PRODUCERS  = SOURCES;
  localparam int unsigned WBA_BANK_IDX_W = (WBA_BANKS > 1) ? $clog2(WBA_BANKS) : 1;
  localparam bit          WBA_BANKS_POW2 =
      (WBA_BANKS != 0) && ((WBA_BANKS & (WBA_BANKS - 1)) == 0);
  mosaic_uop_pkg::wb_event_t pend_ev [0:WBA_PRODUCERS-1];
  logic [WBA_PRODUCERS-1:0]  pend_v;

  // Home PRF bank (`tag % WBA_BANKS`) without `$mod`/`$div` hardware dividers:
  // power-of-two bank counts slice the low index bits directly (0 gates);
  // non-power-of-two bank counts reduce MSB-to-LSB via conditional subtraction.
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [WBA_BANK_IDX_W-1:0] tag_bank(
      input logic [WBA_TAG_W-1:0] tag
  );
    logic [WBA_BANK_IDX_W:0] rem;
    begin
      rem = '0;
      if (WBA_BANKS <= 1) begin
        tag_bank = '0;
      end else if (WBA_BANKS_POW2) begin
        tag_bank = tag[WBA_BANK_IDX_W-1:0];
      end else begin
        for (int b = int'(WBA_TAG_W) - 1; b >= 0; b--) begin
          rem = {rem[WBA_BANK_IDX_W-1:0], tag[b]};
          if (rem >= (WBA_BANK_IDX_W+1)'(WBA_BANKS)) begin
            rem = rem - (WBA_BANK_IDX_W+1)'(WBA_BANKS);
          end
        end
        tag_bank = rem[WBA_BANK_IDX_W-1:0];
      end
    end
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // Helper: can two completion events publish together in one cycle?
  // They must target distinct ROB indices (distinct stash/ROB slots) and,
  // unless the dual-bank-clobber negative control is active, distinct PRF
  // write banks whenever both carry architectural destination values.
  function automatic logic events_can_pair(
      input logic [WBA_IDX_W-1:0] idx0,
      input logic [WBA_UOP_W-1:0] uop0,
      input logic                 vv0,
      input logic                 x0_0,
      input logic [WBA_TAG_W-1:0] tag0,
      input logic [WBA_IDX_W-1:0] idx1,
      input logic [WBA_UOP_W-1:0] uop1,
      input logic                 vv1,
      input logic                 x0_1,
      input logic [WBA_TAG_W-1:0] tag1
  );
    logic rob_diff_v;
    logic both_dst_v;
    logic bank_diff_v;
    rob_diff_v = (idx0 != idx1) || (uop0 != uop1);
    both_dst_v = vv0 && !x0_0 && vv1 && !x0_1;
`ifdef MOSAIC_WB_MUTANT_DUAL_BANK_CLOBBER
    bank_diff_v = 1'b1;
`else
    bank_diff_v = !both_dst_v || (tag_bank(tag0) != tag_bank(tag1));
`endif
    events_can_pair = rob_diff_v && bank_diff_v;
  endfunction

  // Wave 19B Track A: Per-PRF-Bank Independent Parallel Arbiters (`USE_BANK_ARB`).
  // When EXTRA_WB > 0 and WBA_BANKS <= (2 + EXTRA_WB), partition completion
  // arbitration by destination PRF bank (slots 0..WBA_BANKS-1 own PRF banks
  // 0..WBA_BANKS-1 1-to-1; any extra slots own no-dest completions). When
  // WBA_NODEST_SLOTS == 0, PRF-dest completions strictly win their home bank
  // and no-dest completions dynamically fill any idle bank slots.
`ifdef MOSAIC_WB_MUTANT_DUAL_BANK_CLOBBER
  localparam bit USE_BANK_ARB = 1'b0;
`else
  localparam bit USE_BANK_ARB = (EXTRA_WB > 0) && (WBA_BANKS >= 2) && (WBA_BANKS <= (2 + EXTRA_WB));
`endif
  localparam int unsigned WBA_TOTAL_SLOTS  = 2 + EXTRA_WB;
  localparam int unsigned WBA_NODEST_SLOTS = (WBA_TOTAL_SLOTS > WBA_BANKS) ? (WBA_TOTAL_SLOTS - WBA_BANKS) : 0;

  /* verilator lint_off UNUSEDSIGNAL */
  logic [WBA_SEL_W-1:0]      sel;
  logic                      sel_found;
  logic [WBA_SEL_W-1:0]      sel1;
  logic                      sel1_found;
  logic                      fast_bypass_hit_c;
  logic [WBA_SEL_W-1:0]      fast_bypass0_idx_c;
  logic                      fast_bypass1_hit_c;
  logic [WBA_SEL_W-1:0]      fast_bypass1_idx_c;
  logic [WBA_EWB_N-1:0]      selx_found;
  logic [WBA_SEL_W-1:0]      selx [WBA_EWB_N];
  logic [WBA_EWB_N-1:0]      fast_bypassx_hit;
  logic [WBA_SEL_W-1:0]      fast_bypassx_idx [WBA_EWB_N];
  /* verilator lint_on UNUSEDSIGNAL */
  mosaic_uop_pkg::wb_event_t pub_ev, pub1_ev;
  logic                      publish, publish1;
  mosaic_uop_pkg::wb_event_t pubx_ev [WBA_EWB_N];
  logic [WBA_EWB_N-1:0]      publishx;

  logic [WBA_PRODUCERS-1:0]  w_pend_taken_c;
  logic [WBA_PRODUCERS-1:0]  f_skip_mask_c;
  logic [WBA_BANKS-1:0]      col_bank_any_c;
  logic [WBA_PRODUCERS-1:0]  col_pend_dst_v_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [WBA_BANKS-1:0]      w_bank_dst_v;
  mosaic_uop_pkg::wb_event_t w_bank_dst_ev [0:WBA_BANKS-1];
  /* verilator lint_on UNUSEDSIGNAL */

  generate
    if (USE_BANK_ARB) begin : g_bank_arb
      localparam int unsigned WBA_PGRP_N   = (WBA_PRODUCERS + 3) / 4;
      localparam int unsigned WBA_FGRP_N   = (WBA_TOTAL_SLOTS + 3) / 4;
      localparam int unsigned WBA_ND_POOL  = (WBA_BANKS < 4) ? WBA_BANKS : 4;
      localparam int unsigned WBA_ND_CNT_W = $clog2(WBA_ND_POOL + 1);
      localparam int unsigned WBA_ND_IDX_W = (WBA_ND_POOL > 1) ? $clog2(WBA_ND_POOL) : 1;

      // 2-level 4-way parallel prefix one-hot priority encoders (3-gate depth).
      function automatic logic [WBA_PRODUCERS-1:0] prio_oh_p_lsb(
          input logic [WBA_PRODUCERS-1:0] req
      );
        logic [WBA_PGRP_N-1:0]    grp_any;
        logic [WBA_PGRP_N-1:0]    grp_en;
        logic [WBA_PRODUCERS-1:0] out;
        begin
          out     = '0;
          grp_any = '0;
          grp_en  = '0;
          for (int unsigned g = 0; g < WBA_PGRP_N; g++) begin
            logic a_v;
            a_v = 1'b0;
            for (int unsigned j = 0; j < 4; j++) begin
              if ((4*g + j) < WBA_PRODUCERS) a_v = a_v | req[4*g + j];
            end
            grp_any[g] = a_v;
          end
          for (int unsigned g = 0; g < WBA_PGRP_N; g++) begin
            logic prior_v;
            prior_v = 1'b0;
            for (int unsigned p = 0; p < g; p++) prior_v = prior_v | grp_any[p];
            grp_en[g] = !prior_v;
          end
          for (int unsigned g = 0; g < WBA_PGRP_N; g++) begin
            for (int unsigned j = 0; j < 4; j++) begin
              if ((4*g + j) < WBA_PRODUCERS) begin
                logic loc_prior_v;
                loc_prior_v = 1'b0;
                for (int unsigned q = 0; q < j; q++) begin
                  loc_prior_v = loc_prior_v | req[4*g + q];
                end
                out[4*g + j] = grp_en[g] && !loc_prior_v && req[4*g + j];
              end
            end
          end
          prio_oh_p_lsb = out;
        end
      endfunction

      function automatic logic [WBA_PRODUCERS-1:0] prio_oh_p_msb(
          input logic [WBA_PRODUCERS-1:0] req
      );
        logic [WBA_PRODUCERS-1:0] rev_in, rev_out, out;
        begin
          for (int unsigned i = 0; i < WBA_PRODUCERS; i++) begin
            rev_in[i] = req[WBA_PRODUCERS - 1 - i];
          end
          rev_out = prio_oh_p_lsb(rev_in);
          for (int unsigned i = 0; i < WBA_PRODUCERS; i++) begin
            out[i] = rev_out[WBA_PRODUCERS - 1 - i];
          end
          prio_oh_p_msb = out;
        end
      endfunction

      function automatic logic [WBA_TOTAL_SLOTS-1:0] prio_oh_f_lsb(
          input logic [WBA_TOTAL_SLOTS-1:0] req
      );
        logic [WBA_FGRP_N-1:0]      grp_any;
        logic [WBA_FGRP_N-1:0]      grp_en;
        logic [WBA_TOTAL_SLOTS-1:0] out;
        begin
          out     = '0;
          grp_any = '0;
          grp_en  = '0;
          for (int unsigned g = 0; g < WBA_FGRP_N; g++) begin
            logic a_v;
            a_v = 1'b0;
            for (int unsigned j = 0; j < 4; j++) begin
              if ((4*g + j) < WBA_TOTAL_SLOTS) a_v = a_v | req[4*g + j];
            end
            grp_any[g] = a_v;
          end
          for (int unsigned g = 0; g < WBA_FGRP_N; g++) begin
            logic prior_v;
            prior_v = 1'b0;
            for (int unsigned p = 0; p < g; p++) prior_v = prior_v | grp_any[p];
            grp_en[g] = !prior_v;
          end
          for (int unsigned g = 0; g < WBA_FGRP_N; g++) begin
            for (int unsigned j = 0; j < 4; j++) begin
              if ((4*g + j) < WBA_TOTAL_SLOTS) begin
                logic loc_prior_v;
                loc_prior_v = 1'b0;
                for (int unsigned q = 0; q < j; q++) begin
                  loc_prior_v = loc_prior_v | req[4*g + q];
                end
                out[4*g + j] = grp_en[g] && !loc_prior_v && req[4*g + j];
              end
            end
          end
          prio_oh_f_lsb = out;
        end
      endfunction

      function automatic logic [WBA_TOTAL_SLOTS-1:0] prio_oh_f_msb(
          input logic [WBA_TOTAL_SLOTS-1:0] req
      );
        logic [WBA_TOTAL_SLOTS-1:0] rev_in, rev_out, out;
        begin
          for (int unsigned i = 0; i < WBA_TOTAL_SLOTS; i++) begin
            rev_in[i] = req[WBA_TOTAL_SLOTS - 1 - i];
          end
          rev_out = prio_oh_f_lsb(rev_in);
          for (int unsigned i = 0; i < WBA_TOTAL_SLOTS; i++) begin
            out[i] = rev_out[WBA_TOTAL_SLOTS - 1 - i];
          end
          prio_oh_f_msb = out;
        end
      endfunction

      function automatic logic [WBA_SEL_W-1:0] oh_p_to_idx(
          input logic [WBA_PRODUCERS-1:0] oh
      );
        logic [WBA_SEL_W-1:0] idx;
        begin
          idx = '0;
          for (int unsigned i = 0; i < WBA_PRODUCERS; i++) begin
            if (oh[i]) idx = idx | WBA_SEL_W'(i);
          end
          oh_p_to_idx = idx;
        end
      endfunction

      // Balanced 2-level 4-way one-hot event muxes (eliminates linear priority mux chain).
      function automatic mosaic_uop_pkg::wb_event_t oh_mux_pend(
          input logic [WBA_PRODUCERS-1:0] oh
      );
        logic [WBA_EV_W-1:0] grp_v [0:WBA_PGRP_N-1];
        logic [WBA_EV_W-1:0] acc;
        begin
          for (int unsigned g = 0; g < WBA_PGRP_N; g++) begin
            grp_v[g] = '0;
            for (int unsigned j = 0; j < 4; j++) begin
              if ((4*g + j) < WBA_PRODUCERS) begin
                if (oh[4*g + j]) grp_v[g] = grp_v[g] | WBA_EV_W'(pend_ev[4*g + j]);
              end
            end
          end
          acc = '0;
          for (int unsigned g = 0; g < WBA_PGRP_N; g++) acc = acc | grp_v[g];
          oh_mux_pend = mosaic_uop_pkg::wb_event_t'(acc);
        end
      endfunction

      // Pre-decoded per-bank and no-dest pending request masks (registered at capture
      // time so Stage 1 arbiters launch directly from FF Q-pins with zero decode delay).
      logic [WBA_BANKS-1:0][WBA_PRODUCERS-1:0] pend_bank_req_q;
      logic [WBA_PRODUCERS-1:0]                pend_nodst_v_q;

      always_ff @(posedge clk) begin
        if (rst) begin
          pend_bank_req_q <= '0;
          pend_nodst_v_q  <= '0;
        end else begin
          for (int unsigned i = 0; i < WBA_PRODUCERS; i++) begin
            if (prod_valid[i] && prod_ready[i] && !f_skip_mask_c[i]) begin
              logic prod_dst_v;
              logic [WBA_BANK_IDX_W-1:0] prod_bk_v;
              prod_dst_v        = prod_ev[i].value_valid && !prod_ev[i].dst.x0;
              prod_bk_v         = tag_bank(prod_ev[i].dst.tag);
              pend_nodst_v_q[i] <= !prod_dst_v;
              for (int unsigned b = 0; b < WBA_BANKS; b++) begin
                pend_bank_req_q[b][i] <= prod_dst_v && (prod_bk_v == WBA_BANK_IDX_W'(b));
              end
            end else if (w_pend_taken_c[i]) begin
              pend_nodst_v_q[i] <= 1'b0;
              for (int unsigned b = 0; b < WBA_BANKS; b++) begin
                pend_bank_req_q[b][i] <= 1'b0;
              end
            end
          end
        end
      end

      // Fast-bypass candidate inputs unpacked + pre-decoded bank/has_dst/prod-onehot/dup-fp.
      logic [WBA_TOTAL_SLOTS-1:0]     fp_en_c;
      logic [WBA_SEL_W-1:0]           fp_idx_c     [0:WBA_TOTAL_SLOTS-1];
      mosaic_uop_pkg::wb_event_t      fp_ev_c      [0:WBA_TOTAL_SLOTS-1];
      logic [WBA_TOTAL_SLOTS-1:0]     fp_has_dst_c;
      logic [WBA_BANK_IDX_W-1:0]      fp_bank_c    [0:WBA_TOTAL_SLOTS-1];
      logic [WBA_PRODUCERS-1:0]       fp_prod_oh_c [0:WBA_TOTAL_SLOTS-1];
      logic [WBA_IDX_W+WBA_UOP_W-1:0] fp_rob_id_c  [0:WBA_TOTAL_SLOTS-1];
      logic [WBA_TOTAL_SLOTS-1:0]     fp_dup_fp_c;

      always_comb begin
        fp_en_c[0]  = fast_wb_en_i;
        fp_idx_c[0] = fast_wb_idx_i;
        fp_ev_c[0]  = fast_wb_ev_i;
        fp_en_c[1]  = fast_wb1_en_i;
        fp_idx_c[1] = fast_wb1_idx_i;
        fp_ev_c[1]  = fast_wb1_ev_i;
        for (int unsigned m = 0; m < EXTRA_WB; m++) begin
          fp_en_c[2 + m]  = fast_wbx_en_i[m];
          fp_idx_c[2 + m] = fast_wbx_idx_i[m*WBA_SEL_W +: WBA_SEL_W];
          fp_ev_c[2 + m]  = mosaic_uop_pkg::wb_event_t'(fast_wbx_ev_i[m*WBA_EV_W +: WBA_EV_W]);
        end
        for (int unsigned f = 0; f < WBA_TOTAL_SLOTS; f++) begin
          fp_has_dst_c[f] = fp_ev_c[f].value_valid && !fp_ev_c[f].dst.x0;
          fp_bank_c[f]    = tag_bank(fp_ev_c[f].dst.tag);
          fp_rob_id_c[f]  = {fp_ev_c[f].id.rob_index, fp_ev_c[f].id.uop_index};
          fp_prod_oh_c[f] = '0;
          for (int unsigned i = 0; i < WBA_PRODUCERS; i++) begin
            if (fp_idx_c[f] == WBA_SEL_W'(i)) fp_prod_oh_c[f][i] = 1'b1;
          end
        end
        // Primary-input-only pairwise fast-vs-fast duplicate-(rob_index, uop_index) &
        // duplicate-producer filter (0 ns added to FF paths; eliminates Stage 2b!).
        for (int unsigned f = 0; f < WBA_TOTAL_SLOTS; f++) begin
          logic dup_v;
          dup_v = 1'b0;
          for (int unsigned f0 = 0; f0 < f; f0++) begin
            if (fp_en_c[f0] &&
                ((fp_rob_id_c[f0] == fp_rob_id_c[f]) || (fp_idx_c[f0] == fp_idx_c[f]))) begin
              dup_v = 1'b1;
            end
          end
          fp_dup_fp_c[f] = dup_v;
        end
      end

      // Pre-computed fast-vs-pend ROB-ID match (starts directly from pend_ev FFs!)
      logic [WBA_TOTAL_SLOTS-1:0] fp_rob_hits_pend_c;
      always_comb begin
        for (int unsigned f = 0; f < WBA_TOTAL_SLOTS; f++) begin
          logic [WBA_PRODUCERS-1:0] hit_m_v;
          for (int unsigned i = 0; i < WBA_PRODUCERS; i++) begin
            hit_m_v[i] = pend_v[i] &&
                         ({pend_ev[i].id.rob_index, pend_ev[i].id.uop_index} == fp_rob_id_c[f]);
          end
          fp_rob_hits_pend_c[f] = |hit_m_v;
        end
      end

      function automatic mosaic_uop_pkg::wb_event_t oh_mux_fp(
          input logic [WBA_TOTAL_SLOTS-1:0] oh
      );
        logic [WBA_EV_W-1:0] grp_v [0:WBA_FGRP_N-1];
        logic [WBA_EV_W-1:0] acc;
        begin
          for (int unsigned g = 0; g < WBA_FGRP_N; g++) begin
            grp_v[g] = '0;
            for (int unsigned j = 0; j < 4; j++) begin
              if ((4*g + j) < WBA_TOTAL_SLOTS) begin
                if (oh[4*g + j]) grp_v[g] = grp_v[g] | WBA_EV_W'(fp_ev_c[4*g + j]);
              end
            end
          end
          acc = '0;
          for (int unsigned g = 0; g < WBA_FGRP_N; g++) acc = acc | grp_v[g];
          oh_mux_fp = mosaic_uop_pkg::wb_event_t'(acc);
        end
      endfunction

      function automatic logic [WBA_SEL_W-1:0] oh_mux_fp_idx(
          input logic [WBA_TOTAL_SLOTS-1:0] oh
      );
        logic [WBA_SEL_W-1:0] acc;
        begin
          acc = '0;
          for (int unsigned f = 0; f < WBA_TOTAL_SLOTS; f++) begin
            if (oh[f]) acc = acc | fp_idx_c[f];
          end
          oh_mux_fp_idx = acc;
        end
      endfunction

      // Stage 1: Independent O(log N) per-bank and no-dest arbiters.
      logic [WBA_TOTAL_SLOTS-1:0] c_pend_v;
      logic [WBA_TOTAL_SLOTS-1:0] c_fast_v;
      logic [WBA_PRODUCERS-1:0]   c_p_gnt      [0:WBA_TOTAL_SLOTS-1];
      logic [WBA_SEL_W-1:0]       c_p_idx      [0:WBA_TOTAL_SLOTS-1];
      mosaic_uop_pkg::wb_event_t  c_p_ev       [0:WBA_TOTAL_SLOTS-1];
      logic [WBA_TOTAL_SLOTS-1:0] fp_won_mask_c;
      logic [WBA_SEL_W-1:0]       c_f_idx      [0:WBA_TOTAL_SLOTS-1];
      mosaic_uop_pkg::wb_event_t  c_f_ev       [0:WBA_TOTAL_SLOTS-1];

      // Direct 2-gate prefix-OR helpers for computing `p_blocked_mask` in parallel
      // with (and with zero fanout contention against) `prio_oh_p_lsb/msb`.
      function automatic logic [WBA_PRODUCERS-1:0] blocked_by_lsb(
          input logic [WBA_PRODUCERS-1:0] req
      );
        logic [WBA_PGRP_N-1:0]    grp_any;
        logic [WBA_PGRP_N-1:0]    grp_prior;
        logic [WBA_PRODUCERS-1:0] out;
        begin
          out       = '0;
          grp_any   = '0;
          grp_prior = '0;
          for (int unsigned g = 0; g < WBA_PGRP_N; g++) begin
            logic a_v;
            a_v = 1'b0;
            for (int unsigned j = 0; j < 4; j++) begin
              if ((4*g + j) < WBA_PRODUCERS) a_v = a_v | req[4*g + j];
            end
            grp_any[g] = a_v;
          end
          for (int unsigned g = 0; g < WBA_PGRP_N; g++) begin
            logic p_v;
            p_v = 1'b0;
            for (int unsigned k = 0; k < g; k++) p_v = p_v | grp_any[k];
            grp_prior[g] = p_v;
          end
          for (int unsigned g = 0; g < WBA_PGRP_N; g++) begin
            for (int unsigned j = 0; j < 4; j++) begin
              if ((4*g + j) < WBA_PRODUCERS) begin
                logic loc_p_v;
                loc_p_v = grp_prior[g];
                for (int unsigned q = 0; q < j; q++) begin
                  loc_p_v = loc_p_v | req[4*g + q];
                end
                out[4*g + j] = req[4*g + j] && loc_p_v;
              end
            end
          end
          blocked_by_lsb = out;
        end
      endfunction

      function automatic logic [WBA_PRODUCERS-1:0] prio_oh_p_mid_lsb(
          input logic [WBA_PRODUCERS-1:0] req
      );
        localparam int unsigned HALF = (WBA_PRODUCERS >= 2) ? (WBA_PRODUCERS / 2) : 0;
        logic [WBA_PRODUCERS-1:0] rot_in, gnt_rot, out;
        begin
          for (int unsigned i = 0; i < WBA_PRODUCERS; i++) begin
            rot_in[i] = req[((i + HALF) < WBA_PRODUCERS) ? (i + HALF) : (i + HALF - WBA_PRODUCERS)];
          end
          gnt_rot = prio_oh_p_lsb(rot_in);
          for (int unsigned i = 0; i < WBA_PRODUCERS; i++) begin
            out[((i + HALF) < WBA_PRODUCERS) ? (i + HALF) : (i + HALF - WBA_PRODUCERS)] = gnt_rot[i];
          end
          prio_oh_p_mid_lsb = out;
        end
      endfunction

      function automatic logic [WBA_PRODUCERS-1:0] prio_oh_p_mid_msb(
          input logic [WBA_PRODUCERS-1:0] req
      );
        localparam int unsigned HALF = (WBA_PRODUCERS >= 2) ? (WBA_PRODUCERS / 2) : 0;
        logic [WBA_PRODUCERS-1:0] rot_in, gnt_rot, out;
        begin
          for (int unsigned i = 0; i < WBA_PRODUCERS; i++) begin
            rot_in[i] = req[((i + HALF) < WBA_PRODUCERS) ? (i + HALF) : (i + HALF - WBA_PRODUCERS)];
          end
          gnt_rot = prio_oh_p_msb(rot_in);
          for (int unsigned i = 0; i < WBA_PRODUCERS; i++) begin
            out[((i + HALF) < WBA_PRODUCERS) ? (i + HALF) : (i + HALF - WBA_PRODUCERS)] = gnt_rot[i];
          end
          prio_oh_p_mid_msb = out;
        end
      endfunction

      // Lightweight one-hot muxes for no-dest events: only ROB-completion fields
      // (`id`, `exc.valid`, `is_store`, `is_load`) are ever used; `dst` and `value`
      // are statically zeroed to prune 80+ bits of wide mux trees and sever false
      // paths from `pend_nodst_v_q` into PRF / ready-table writes.
      function automatic mosaic_uop_pkg::wb_event_t oh_mux_pend_nodst(
          input logic [WBA_PRODUCERS-1:0] oh
      );
        mosaic_uop_pkg::uop_id_t acc_id;
        logic                    acc_exc, acc_st, acc_ld;
        mosaic_uop_pkg::wb_event_t ev_out;
        begin
          acc_id  = '0;
          acc_exc = 1'b0;
          acc_st  = 1'b0;
          acc_ld  = 1'b0;
          for (int unsigned i = 0; i < WBA_PRODUCERS; i++) begin
            if (oh[i]) begin
              acc_id  = acc_id  | pend_ev[i].id;
              acc_exc = acc_exc | pend_ev[i].exc.valid;
              acc_st  = acc_st  | pend_ev[i].is_store;
              acc_ld  = acc_ld  | pend_ev[i].is_load;
            end
          end
          ev_out           = '0;
          ev_out.id        = acc_id;
          ev_out.exc.valid = acc_exc;
          ev_out.is_store  = acc_st;
          ev_out.is_load   = acc_ld;
          oh_mux_pend_nodst = ev_out;
        end
      endfunction

      // Lightweight balanced 2-level ROB-ID one-hot mux (WBA_IDX_W+WBA_UOP_W bits
      // only, keeping Stage-2 duplicate checks decoupled from 104b payload muxes).
      function automatic logic [WBA_IDX_W+WBA_UOP_W-1:0] oh_mux_pend_rob_id(
          input logic [WBA_PRODUCERS-1:0] oh
      );
        logic [WBA_IDX_W+WBA_UOP_W-1:0] grp_v [0:WBA_PGRP_N-1];
        logic [WBA_IDX_W+WBA_UOP_W-1:0] acc;
        begin
          for (int unsigned g = 0; g < WBA_PGRP_N; g++) begin
            grp_v[g] = '0;
            for (int unsigned j = 0; j < 4; j++) begin
              if ((4*g + j) < WBA_PRODUCERS) begin
                if (oh[4*g + j]) begin
                  grp_v[g] = grp_v[g] |
                             {pend_ev[4*g + j].id.rob_index, pend_ev[4*g + j].id.uop_index};
                end
              end
            end
          end
          acc = '0;
          for (int unsigned g = 0; g < WBA_PGRP_N; g++) acc = acc | grp_v[g];
          oh_mux_pend_rob_id = acc;
        end
      endfunction

      function automatic mosaic_uop_pkg::wb_event_t oh_mux_fp_nodst(
          input logic [WBA_TOTAL_SLOTS-1:0] oh
      );
        mosaic_uop_pkg::uop_id_t acc_id;
        logic                    acc_exc, acc_st, acc_ld;
        mosaic_uop_pkg::wb_event_t ev_out;
        begin
          acc_id  = '0;
          acc_exc = 1'b0;
          acc_st  = 1'b0;
          acc_ld  = 1'b0;
          for (int unsigned f = 0; f < WBA_TOTAL_SLOTS; f++) begin
            if (oh[f]) begin
              acc_id  = acc_id  | fp_ev_c[f].id;
              acc_exc = acc_exc | fp_ev_c[f].exc.valid;
              acc_st  = acc_st  | fp_ev_c[f].is_store;
              acc_ld  = acc_ld  | fp_ev_c[f].is_load;
            end
          end
          ev_out           = '0;
          ev_out.id        = acc_id;
          ev_out.exc.valid = acc_exc;
          ev_out.is_store  = acc_st;
          ev_out.is_load   = acc_ld;
          oh_mux_fp_nodst  = ev_out;
        end
      endfunction

      // 1A: Pending per-bank grants with 1-MUX-depth parallel LSB vs MSB fairness
      // (`bank_rr_dir_q[b]`, ARCH-P0-05) and pre-computed registered Bank-0 no-dest
      // anti-starvation (`bank0_nodst_force_q`, ARCH-P0-06, decoupled from `f_dst_any`
      // and `w_pend_taken_c`).
      localparam int unsigned WBA_ND_ID_W = WBA_IDX_W + WBA_UOP_W;
      logic [WBA_BANKS-1:0][1:0]  bank_rr_dir_q;
      logic                       nd_rr_dir_q;
      /* verilator lint_off UNUSEDSIGNAL */
      logic                       nd_head_v_q;
      logic [WBA_ND_ID_W-1:0]     nd_head_id_q;
      /* verilator lint_on UNUSEDSIGNAL */
      logic                       bank0_nodst_force_q;
      wire                        nodst_take_b0_c = (WBA_NODEST_SLOTS == 0) &&
                                                    fast_dual_wb_en_i &&
                                                    bank0_nodst_force_q &&
                                                    (|pend_nodst_v_q);

      logic [WBA_PRODUCERS-1:0]   p_dst_gnt      [0:WBA_BANKS-1];
      logic [WBA_BANKS-1:0]       p_dst_any;
      logic [WBA_BANKS-1:0]       p_dst_contend;
      logic [WBA_SEL_W-1:0]       p_dst_idx      [0:WBA_BANKS-1];
      mosaic_uop_pkg::wb_event_t  p_dst_ev       [0:WBA_BANKS-1];
      logic [WBA_ND_ID_W-1:0]     p_dst_rob_id   [0:WBA_BANKS-1];
      /* verilator lint_off UNUSEDSIGNAL */
      logic [WBA_PRODUCERS-1:0]   p_dst_blk_mask;
      logic [WBA_PRODUCERS-1:0]   p_dst_won_all;
      /* verilator lint_on UNUSEDSIGNAL */

      logic [WBA_BANKS-1:0]       c_bank_dst_pend_v;
      logic [WBA_BANKS-1:0]       c_bank_dst_fast_v;
      mosaic_uop_pkg::wb_event_t  c_bank_dst_f_ev [0:WBA_BANKS-1];
      logic [WBA_BANKS-1:0]       p_dup_dst_c;
      logic [WBA_TOTAL_SLOTS-1:0] p_dup_rob_c;
      logic                       any_p_fast_block_c;

      // ARCH-P1-01: Reuse registered per-bank / no-dest masks for collision count
      always_comb begin
        for (int unsigned b = 0; b < WBA_BANKS; b++) begin
          col_bank_any_c[b] = |pend_bank_req_q[b];
        end
        col_pend_dst_v_c = pend_v & ~pend_nodst_v_q;
      end

      always_comb begin
        logic [WBA_PRODUCERS-1:0] req_v, gnt_lsb_v, gnt_msb_v, gnt_mid_lsb_v, gnt_mid_msb_v, blk_v;
        p_dst_blk_mask = '0;
        p_dst_won_all  = '0;
        for (int unsigned b = 0; b < WBA_BANKS; b++) begin
          if (b == 0) begin
            req_v = fast_dual_wb_en_i ? pend_bank_req_q[0] : pend_v;
          end else begin
            req_v = fast_dual_wb_en_i ? pend_bank_req_q[b] : '0;
          end
          gnt_lsb_v     = prio_oh_p_lsb(req_v);
          gnt_msb_v     = prio_oh_p_msb(req_v);
          gnt_mid_lsb_v = prio_oh_p_mid_lsb(req_v);
          gnt_mid_msb_v = prio_oh_p_mid_msb(req_v);
          case (bank_rr_dir_q[b])
            2'd0:    p_dst_gnt[b] = gnt_lsb_v;
            2'd1:    p_dst_gnt[b] = gnt_mid_lsb_v;
            2'd2:    p_dst_gnt[b] = gnt_msb_v;
            default: p_dst_gnt[b] = gnt_mid_msb_v;
          endcase
          blk_v            = req_v & ~p_dst_gnt[b];
          p_dst_any[b]     = |req_v;
          p_dst_idx[b]     = oh_p_to_idx(p_dst_gnt[b]);
          p_dst_ev[b]      = oh_mux_pend(p_dst_gnt[b]);
          p_dst_rob_id[b]  = oh_mux_pend_rob_id(p_dst_gnt[b]);
          p_dst_contend[b] = |blocked_by_lsb(req_v);
          if ((b == 0) && nodst_take_b0_c) begin
            p_dst_blk_mask = p_dst_blk_mask | req_v;
          end else begin
            p_dst_blk_mask = p_dst_blk_mask | blk_v;
            p_dst_won_all  = p_dst_won_all  | p_dst_gnt[b];
          end
        end
      end

      /* verilator lint_off UNUSEDSIGNAL */
      logic [WBA_PRODUCERS-1:0] nd_head_oh_c;
      logic [WBA_ND_ID_W-1:0]   nd_head_id_c;
      logic [WBA_BANKS-1:0]     raw_fp_bank_any_c;
      logic                     nd_contend_any_c;
      logic                     nd_head_stuck_c;
      /* verilator lint_on UNUSEDSIGNAL */
      always_comb begin
        nd_head_oh_c = prio_oh_p_lsb(pend_nodst_v_q);
        nd_head_id_c = '0;
        for (int unsigned i = 0; i < WBA_PRODUCERS; i++) begin
          if (nd_head_oh_c[i]) begin
            nd_head_id_c = nd_head_id_c | {pend_ev[i].id.rob_index, pend_ev[i].id.uop_index};
          end
        end
        for (int unsigned b = 0; b < WBA_BANKS; b++) begin
          raw_fp_bank_any_c[b] = 1'b0;
          for (int unsigned f = 0; f < WBA_TOTAL_SLOTS; f++) begin
            if (fp_en_c[f] && (32'(fp_idx_c[f]) < WBA_PRODUCERS) && fp_has_dst_c[f] &&
                (fp_bank_c[f] == WBA_BANK_IDX_W'(b)) && !(|(fp_prod_oh_c[f] & pend_v))) begin
              raw_fp_bank_any_c[b] = 1'b1;
            end
          end
        end
        nd_contend_any_c = |blocked_by_lsb(pend_nodst_v_q);
        nd_head_stuck_c  = (|pend_nodst_v_q) &&
                           ((&(p_dst_any | raw_fp_bank_any_c)) ||
                            (nd_head_v_q && (nd_head_id_c == nd_head_id_q)));
      end

      always_ff @(posedge clk) begin
        if (rst) begin
          bank_rr_dir_q       <= '0;
          nd_rr_dir_q         <= 1'b0;
          nd_head_v_q         <= 1'b0;
          nd_head_id_q        <= '0;
          bank0_nodst_force_q <= 1'b0;
        end else begin
          for (int unsigned b = 0; b < WBA_BANKS; b++) begin
            if (p_dst_contend[b] && !((b == 0) && nodst_take_b0_c)) begin
              bank_rr_dir_q[b] <= bank_rr_dir_q[b] + 2'd1;
            end
          end
          if (nd_contend_any_c) begin
            nd_rr_dir_q <= ~nd_rr_dir_q;
          end
          nd_head_v_q         <= (WBA_NODEST_SLOTS == 0) && fast_dual_wb_en_i && (|pend_nodst_v_q);
          nd_head_id_q        <= nd_head_id_c;
          bank0_nodst_force_q <= (WBA_NODEST_SLOTS == 0) &&
                                 fast_dual_wb_en_i &&
                                 nd_head_stuck_c &&
                                 !nodst_take_b0_c;
        end
      end

      if (WBA_NODEST_SLOTS > 0) begin : g_ded_nodst
        // Dedicated no-dest slots (WBA_BANKS .. WBA_TOTAL_SLOTS-1):
        // Parallel LSB/MSB O(log N) arbiters with 1-bit `nd_rr_dir_q` toggle.
        logic [WBA_PRODUCERS-1:0]    p_nd_gnt  [0:WBA_NODEST_SLOTS-1];
        logic [WBA_NODEST_SLOTS-1:0] p_nd_any;
        logic [WBA_PRODUCERS-1:0]    p_blocked_mask;
        logic [WBA_TOTAL_SLOTS-1:0]  fp_ok_c;
        logic [WBA_TOTAL_SLOTS-1:0]  fp_nodst_req;
        logic [WBA_TOTAL_SLOTS-1:0]  f_nd_gnt  [0:WBA_NODEST_SLOTS-1];

        always_comb begin
          logic [WBA_PRODUCERS-1:0]   rem_p_v, nd_src_v;
          logic [WBA_PRODUCERS-1:0]   p_nd_lsb_v, p_nd_msb_v, p_nd_pri_v, p_nd_sec_v;
          logic                       nd_contend_v;
          logic [WBA_TOTAL_SLOTS-1:0] rem_f_v, f_lsb_v, f_msb_v;

          nd_src_v     = fast_dual_wb_en_i ? pend_nodst_v_q : '0;
          p_nd_lsb_v   = prio_oh_p_lsb(nd_src_v);
          p_nd_msb_v   = prio_oh_p_msb(nd_src_v);
          nd_contend_v = |blocked_by_lsb(nd_src_v);
          p_nd_pri_v   = nd_rr_dir_q ? p_nd_msb_v : p_nd_lsb_v;
          p_nd_sec_v   = nd_contend_v ? (nd_rr_dir_q ? p_nd_lsb_v : p_nd_msb_v) : '0;

          rem_p_v = nd_src_v;
          for (int unsigned d = 0; d < WBA_NODEST_SLOTS; d++) begin
            if (d == 0) begin
              p_nd_gnt[0] = p_nd_pri_v;
            end else if (d == 1) begin
              p_nd_gnt[1] = p_nd_sec_v;
            end else begin
              p_nd_gnt[d] = prio_oh_p_lsb(rem_p_v);
            end
            p_nd_any[d] = |p_nd_gnt[d];
            rem_p_v     = rem_p_v & ~p_nd_gnt[d];
          end
          p_blocked_mask = p_dst_blk_mask | rem_p_v;

          for (int unsigned f = 0; f < WBA_TOTAL_SLOTS; f++) begin
            fp_ok_c[f] = fp_en_c[f] && (32'(fp_idx_c[f]) < WBA_PRODUCERS) &&
                         !fp_dup_fp_c[f] && !fp_rob_hits_pend_c[f] &&
                         !(|(fp_prod_oh_c[f] & p_blocked_mask));
            fp_nodst_req[f] = fast_dual_wb_en_i && fp_ok_c[f] && !fp_has_dst_c[f];
          end

          f_lsb_v = prio_oh_f_lsb(fp_nodst_req);
          f_msb_v = prio_oh_f_msb(fp_nodst_req);
          rem_f_v = fp_nodst_req;
          for (int unsigned d = 0; d < WBA_NODEST_SLOTS; d++) begin
            if (d == 0) begin
              f_nd_gnt[0] = p_nd_any[0] ? '0 : f_lsb_v;
            end else if (d == 1) begin
              f_nd_gnt[1] = p_nd_any[1] ? '0 :
                            (p_nd_any[0] ? f_msb_v : (f_msb_v & ~f_lsb_v));
            end else begin
              f_nd_gnt[d] = p_nd_any[d] ? '0 : prio_oh_f_lsb(rem_f_v);
            end
            rem_f_v = rem_f_v & ~f_nd_gnt[d];
          end

          fp_won_mask_c = '0;
          // Assemble PRF bank slots 0..WBA_BANKS-1
          for (int unsigned b = 0; b < WBA_BANKS; b++) begin
            logic [WBA_TOTAL_SLOTS-1:0] fb_req_v, fb_gnt_v;
            fb_req_v = '0;
            for (int unsigned f = 0; f < WBA_TOTAL_SLOTS; f++) begin
              if (b == 0 && !fast_dual_wb_en_i) begin
                fb_req_v[f] = (f == 0) && fast_wb_en_i && !(|pend_v);
              end else begin
                fb_req_v[f] = fast_dual_wb_en_i && fp_ok_c[f] && fp_has_dst_c[f] &&
                              (fp_bank_c[f] == WBA_BANK_IDX_W'(b));
              end
            end
            fb_gnt_v              = prio_oh_f_lsb(fb_req_v);
            c_pend_v[b]           = p_dst_any[b];
            c_p_gnt[b]            = p_dst_gnt[b];
            c_p_idx[b]            = p_dst_idx[b];
            c_p_ev[b]             = p_dst_ev[b];
            c_fast_v[b]           = !p_dst_any[b] && (|fb_req_v);
            c_f_idx[b]            = oh_mux_fp_idx(fb_gnt_v);
            c_f_ev[b]             = oh_mux_fp(fb_gnt_v);
            c_bank_dst_pend_v[b]  = p_dst_any[b];
            c_bank_dst_fast_v[b]  = !p_dst_any[b] && (|fb_req_v);
            c_bank_dst_f_ev[b]    = c_f_ev[b];
            if (!p_dst_any[b]) fp_won_mask_c = fp_won_mask_c | fb_gnt_v;
          end

          // Assemble dedicated no-dest slots WBA_BANKS..WBA_TOTAL_SLOTS-1
          for (int unsigned d = 0; d < WBA_NODEST_SLOTS; d++) begin
            c_pend_v[WBA_BANKS + d] = p_nd_any[d];
            c_p_gnt[WBA_BANKS + d]  = p_nd_gnt[d];
            c_p_idx[WBA_BANKS + d]  = oh_p_to_idx(p_nd_gnt[d]);
            c_p_ev[WBA_BANKS + d]   = oh_mux_pend_nodst(p_nd_gnt[d]);
            c_fast_v[WBA_BANKS + d] = !p_nd_any[d] && (|f_nd_gnt[d]);
            c_f_idx[WBA_BANKS + d]  = oh_mux_fp_idx(f_nd_gnt[d]);
            c_f_ev[WBA_BANKS + d]   = oh_mux_fp_nodst(f_nd_gnt[d]);
            fp_won_mask_c           = fp_won_mask_c | f_nd_gnt[d];
          end

          // Pre-decoded Stage-2 pending duplicate-(rob_index, uop_index) check
          // directly from lightweight 10b ROB-ID muxes (decoupled from 104b payload).
          begin
            logic [WBA_ND_ID_W-1:0] ded_rob_id_v [0:WBA_TOTAL_SLOTS-1];
            for (int unsigned b = 0; b < WBA_BANKS; b++) begin
              ded_rob_id_v[b] = p_dst_rob_id[b];
            end
            for (int unsigned d = 0; d < WBA_NODEST_SLOTS; d++) begin
              ded_rob_id_v[WBA_BANKS + d] = oh_mux_pend_rob_id(p_nd_gnt[d]);
            end
            for (int unsigned s = 0; s < WBA_TOTAL_SLOTS; s++) begin
              logic dup_s_v;
              dup_s_v = 1'b0;
              for (int unsigned m = 0; m < s; m++) begin
                if (c_pend_v[m] && (ded_rob_id_v[m] == ded_rob_id_v[s])) begin
                  dup_s_v = 1'b1;
                end
              end
              p_dup_rob_c[s] = c_pend_v[s] && dup_s_v;
            end
            for (int unsigned b = 0; b < WBA_BANKS; b++) begin
              p_dup_dst_c[b] = p_dup_rob_c[b];
            end
            any_p_fast_block_c = |p_dup_rob_c;
          end
        end
      end else begin : g_idle_bank_nodst
        // WBA_NODEST_SLOTS == 0 (e.g. W4_130NM / W4_STD: 4 PRF banks, 4 total WB slots):
        // PRF-dest completions strictly own their home bank slot (with PRF/RT/wakeup
        // payloads AND Stage-2 duplicate checks decoupled from idle-bank 104b muxes!),
        // while up to WBA_ND_POOL pending + fast no-dest completions fill idle banks.
        localparam int unsigned WBA_BNK_CNT_W = $clog2(WBA_BANKS + 1);
        logic [WBA_TOTAL_SLOTS-1:0] fp_ok_c;
        logic [WBA_TOTAL_SLOTS-1:0] f_dst_gnt [0:WBA_BANKS-1];
        logic [WBA_BANKS-1:0]       f_dst_any;
        logic [WBA_BANKS-1:0]       dst_any;
        logic [WBA_BANKS-1:0]       bank_idle;

        logic [WBA_PRODUCERS-1:0]   p_nd_gnt    [0:WBA_ND_POOL-1];
        logic [WBA_ND_POOL-1:0]     p_nd_any;
        logic [WBA_SEL_W-1:0]       p_nd_idx    [0:WBA_ND_POOL-1];
        mosaic_uop_pkg::wb_event_t  p_nd_ev     [0:WBA_ND_POOL-1];
        logic [WBA_ND_ID_W-1:0]     p_nd_rob_id [0:WBA_ND_POOL-1];

        logic [WBA_TOTAL_SLOTS-1:0] f_nd_gnt  [0:WBA_ND_POOL-1];
        logic [WBA_ND_POOL-1:0]     f_nd_any;
        logic [WBA_SEL_W-1:0]       f_nd_idx  [0:WBA_ND_POOL-1];
        mosaic_uop_pkg::wb_event_t  f_nd_ev   [0:WBA_ND_POOL-1];

        logic [WBA_ND_POOL-1:0]     nd_v;
        logic [WBA_ND_POOL-1:0]     nd_is_p;
        logic [WBA_PRODUCERS-1:0]   nd_p_gnt  [0:WBA_ND_POOL-1];
        logic [WBA_SEL_W-1:0]       nd_p_idx  [0:WBA_ND_POOL-1];
        mosaic_uop_pkg::wb_event_t  nd_p_ev   [0:WBA_ND_POOL-1];
        logic [WBA_TOTAL_SLOTS-1:0] nd_f_gnt  [0:WBA_ND_POOL-1];
        logic [WBA_SEL_W-1:0]       nd_f_idx  [0:WBA_ND_POOL-1];
        mosaic_uop_pkg::wb_event_t  nd_f_ev   [0:WBA_ND_POOL-1];

        always_comb begin
          logic [WBA_PRODUCERS-1:0]   nd_src_v, nd_lsb_v, nd_msb_v;
          logic                       nd_contend_v;
          /* verilator lint_off UNUSEDSIGNAL */
          logic [WBA_PRODUCERS-1:0]   rem2_v, rem2_lsb_v, rem2_msb_v;
          logic                       rem2_cont_v;
          /* verilator lint_on UNUSEDSIGNAL */
          logic [WBA_TOTAL_SLOTS-1:0] fp_nd_req_v;
          logic [WBA_ND_CNT_W-1:0]    p_nd_cnt_v, r_v, fk_v;
          logic [WBA_BNK_CNT_W-1:0]   ir_v;
          logic [WBA_BNK_CNT_W-1:0]   idle_cnt_v [0:WBA_BANKS-1];
          logic [WBA_ND_IDX_W-1:0]    ri_v, fki_v, iri_v;
          logic [WBA_BANKS-1:0]       dd_eq_v    [0:WBA_BANKS-1];
          logic [WBA_ND_POOL-1:0]     dn_eq_v    [0:WBA_BANKS-1];
          logic [WBA_ND_POOL-1:0]     nn_dup_v;
          logic [WBA_ND_POOL-1:0]     nd_dup_if_k [0:WBA_BANKS-1];
          logic [WBA_BANKS-1:0]       p_dup_nd_v;

          r_v           = '0;
          fk_v          = '0;
          ir_v          = '0;
          ri_v          = '0;
          fki_v         = '0;
          iri_v         = '0;
          fp_won_mask_c = '0;

          for (int unsigned s = 0; s < WBA_TOTAL_SLOTS; s++) begin
            c_pend_v[s] = 1'b0;
            c_fast_v[s] = 1'b0;
            c_p_gnt[s]  = '0;
            c_p_idx[s]  = '0;
            c_p_ev[s]   = '0;
            c_f_idx[s]  = '0;
            c_f_ev[s]   = '0;
          end

          // Acyclic PRF-dest fast-bypass gate: checks registered `pend_nodst_v_q`
          // and `pend_v` in parallel with `p_dst_won_all` (eliminating `p_dst_blk_mask`
          // invert+AND+OR serialization). Because `pend_nodst_v_q` blocks ALL fast-path
          // events from pending no-dest producers, a Stage-2 no-dest duplicate drop can
          // NEVER conflict with any fast-path event.
          for (int unsigned f = 0; f < WBA_TOTAL_SLOTS; f++) begin
            logic fp_in_pend_v, fp_in_nodst_v, fp_in_won_v;
            fp_in_pend_v   = |(fp_prod_oh_c[f] & pend_v);
            fp_in_nodst_v  = |(fp_prod_oh_c[f] & pend_nodst_v_q);
            fp_in_won_v    = |(fp_prod_oh_c[f] & p_dst_won_all);
            fp_ok_c[f]     = fp_en_c[f] && (32'(fp_idx_c[f]) < WBA_PRODUCERS) &&
                             !fp_dup_fp_c[f] && !fp_rob_hits_pend_c[f] &&
                             !fp_in_nodst_v && (!fp_in_pend_v || fp_in_won_v);
            fp_nd_req_v[f] = fast_dual_wb_en_i && fp_ok_c[f] && !fp_has_dst_c[f];
          end

          // Fast PRF-dest per bank (when nodst_take_b0_c==1, Bank 0 yields 1 cycle
          // to drain pending no-dest completions so ROB-head stores/branches never starve!)
          for (int unsigned b = 0; b < WBA_BANKS; b++) begin
            logic [WBA_TOTAL_SLOTS-1:0] fb_req_v;
            logic                       b_yield_v, p_eff_v, f_eff_v;
            b_yield_v = (b == 0) && nodst_take_b0_c;
            fb_req_v  = '0;
            for (int unsigned f = 0; f < WBA_TOTAL_SLOTS; f++) begin
              if (b == 0 && !fast_dual_wb_en_i) begin
                fb_req_v[f] = (f == 0) && fast_wb_en_i && !(|pend_v);
              end else begin
                fb_req_v[f] = fast_dual_wb_en_i && fp_ok_c[f] && fp_has_dst_c[f] &&
                              (fp_bank_c[f] == WBA_BANK_IDX_W'(b));
              end
            end
            f_dst_gnt[b]         = prio_oh_f_lsb(fb_req_v);
            f_dst_any[b]         = |fb_req_v;
            p_eff_v              = p_dst_any[b] && !b_yield_v;
            f_eff_v              = !p_dst_any[b] && f_dst_any[b] && !b_yield_v;
            dst_any[b]           = p_eff_v || f_eff_v;
            bank_idle[b]         = fast_dual_wb_en_i && !dst_any[b];
            c_bank_dst_pend_v[b] = p_eff_v;
            c_bank_dst_fast_v[b] = f_eff_v;
            c_bank_dst_f_ev[b]   = oh_mux_fp(f_dst_gnt[b]);
          end

          // Parallel 4-slot LSB/MSB pending no-dest extraction (zero serial priority cascade!)
          nd_src_v     = fast_dual_wb_en_i ? pend_nodst_v_q : '0;
          nd_lsb_v     = prio_oh_p_lsb(nd_src_v);
          nd_msb_v     = prio_oh_p_msb(nd_src_v);
          nd_contend_v = |blocked_by_lsb(nd_src_v);
          rem2_v       = nd_src_v & ~nd_lsb_v & ~nd_msb_v;
          rem2_lsb_v   = prio_oh_p_lsb(rem2_v);
          rem2_msb_v   = prio_oh_p_msb(rem2_v);
          rem2_cont_v  = |blocked_by_lsb(rem2_v);
          p_nd_cnt_v   = '0;
          for (int unsigned k = 0; k < WBA_ND_POOL; k++) begin
            if (k == 0) begin
              p_nd_gnt[0] = nd_rr_dir_q ? nd_msb_v : nd_lsb_v;
              p_nd_any[0] = |nd_src_v;
            end else if (k == 1) begin
              p_nd_gnt[1] = nd_contend_v ? (nd_rr_dir_q ? nd_lsb_v : nd_msb_v) : '0;
              p_nd_any[1] = nd_contend_v;
            end else if (k == 2) begin
              p_nd_gnt[2] = rem2_lsb_v;
              p_nd_any[2] = |rem2_v;
            end else begin
              p_nd_gnt[k] = rem2_cont_v ? rem2_msb_v : '0;
              p_nd_any[k] = rem2_cont_v;
            end
            p_nd_idx[k]    = oh_p_to_idx(p_nd_gnt[k]);
            p_nd_ev[k]     = oh_mux_pend_nodst(p_nd_gnt[k]);
            p_nd_rob_id[k] = oh_mux_pend_rob_id(p_nd_gnt[k]);
            if (p_nd_any[k]) p_nd_cnt_v = p_nd_cnt_v + WBA_ND_CNT_W'(1);
          end

          // Pre-compute ALL pairwise pending ROB-ID comparisons in Stage 1 in
          // parallel with `fp_ok_c` / `f_dst_any` / `bank_idle`, eliminating the
          // `bank_idle -> ir_v -> nd_p_ev -> c_p_ev -> 10b compare` critical path!
          for (int unsigned b = 0; b < WBA_BANKS; b++) begin
            dd_eq_v[b] = '0;
            for (int unsigned m = 0; m < b; m++) begin
              dd_eq_v[b][m] = (p_dst_rob_id[m] == p_dst_rob_id[b]);
            end
            for (int unsigned k = 0; k < WBA_ND_POOL; k++) begin
              dn_eq_v[b][k] = (p_nd_rob_id[k] == p_dst_rob_id[b]);
            end
          end
          for (int unsigned k = 0; k < WBA_ND_POOL; k++) begin
            logic n_dup_v;
            n_dup_v = 1'b0;
            for (int unsigned k0 = 0; k0 < k; k0++) begin
              if (p_nd_any[k0] && (p_nd_rob_id[k0] == p_nd_rob_id[k])) n_dup_v = 1'b1;
            end
            nn_dup_v[k] = n_dup_v;
          end
          for (int unsigned b = 0; b < WBA_BANKS; b++) begin
            for (int unsigned k = 0; k < WBA_ND_POOL; k++) begin
              logic hit_d_v;
              hit_d_v = 1'b0;
              for (int unsigned m = 0; m < b; m++) begin
                if (c_bank_dst_pend_v[m] && dn_eq_v[m][k]) hit_d_v = 1'b1;
              end
              nd_dup_if_k[b][k] = nn_dup_v[k] || hit_d_v;
            end
          end

          // Compact all fast no-dest completions via parallel rank count
          for (int unsigned k = 0; k < WBA_ND_POOL; k++) begin
            f_nd_gnt[k] = '0;
          end
          for (int unsigned f = 0; f < WBA_TOTAL_SLOTS; f++) begin
            r_v = '0;
            for (int unsigned q = 0; q < f; q++) begin
              if (fp_nd_req_v[q]) r_v = r_v + WBA_ND_CNT_W'(1);
            end
            ri_v = r_v[WBA_ND_IDX_W-1:0];
            if (fp_nd_req_v[f] && (32'(r_v) < WBA_ND_POOL)) begin
              f_nd_gnt[ri_v][f] = 1'b1;
            end
          end
          for (int unsigned k = 0; k < WBA_ND_POOL; k++) begin
            f_nd_any[k] = |f_nd_gnt[k];
            f_nd_idx[k] = oh_mux_fp_idx(f_nd_gnt[k]);
            f_nd_ev[k]  = oh_mux_fp_nodst(f_nd_gnt[k]);
          end

          // Pack combined no-dest list: pending no-dest first, then fast no-dest
          for (int unsigned k = 0; k < WBA_ND_POOL; k++) begin
            nd_v[k]     = 1'b0;
            nd_is_p[k]  = 1'b0;
            nd_p_gnt[k] = '0;
            nd_p_idx[k] = '0;
            nd_p_ev[k]  = '0;
            nd_f_gnt[k] = '0;
            nd_f_idx[k] = '0;
            nd_f_ev[k]  = '0;
            if (k < 32'(p_nd_cnt_v)) begin
              nd_v[k]     = p_nd_any[k];
              nd_is_p[k]  = 1'b1;
              nd_p_gnt[k] = p_nd_gnt[k];
              nd_p_idx[k] = p_nd_idx[k];
              nd_p_ev[k]  = p_nd_ev[k];
            end else begin
              fk_v  = WBA_ND_CNT_W'(k) - p_nd_cnt_v;
              fki_v = fk_v[WBA_ND_IDX_W-1:0];
              if (32'(fk_v) < WBA_ND_POOL) begin
                nd_v[k]     = f_nd_any[fki_v];
                nd_is_p[k]  = 1'b0;
                nd_f_gnt[k] = f_nd_gnt[fki_v];
                nd_f_idx[k] = f_nd_idx[fki_v];
                nd_f_ev[k]  = f_nd_ev[fki_v];
              end
            end
          end

          // Route PRF-dest winners to home bank slots; fill idle bank slots with no-dest
          for (int unsigned b = 0; b < WBA_BANKS; b++) begin
            logic b_yield_v;
            b_yield_v = (b == 0) && nodst_take_b0_c;
            ir_v = '0;
            for (int unsigned q = 0; q < b; q++) begin
              if (bank_idle[q]) ir_v = ir_v + WBA_BNK_CNT_W'(1);
            end
            idle_cnt_v[b] = ir_v;
            iri_v         = ir_v[WBA_ND_IDX_W-1:0];
            if (p_dst_any[b] && !b_yield_v) begin
              c_pend_v[b] = 1'b1;
              c_p_gnt[b]  = p_dst_gnt[b];
              c_p_idx[b]  = p_dst_idx[b];
              c_p_ev[b]   = p_dst_ev[b];
            end else if (f_dst_any[b] && !b_yield_v) begin
              c_fast_v[b]   = 1'b1;
              c_f_idx[b]    = oh_mux_fp_idx(f_dst_gnt[b]);
              c_f_ev[b]     = c_bank_dst_f_ev[b];
              fp_won_mask_c = fp_won_mask_c | f_dst_gnt[b];
            end else if (bank_idle[b] && (32'(ir_v) < WBA_ND_POOL) && nd_v[iri_v]) begin
              if (nd_is_p[iri_v]) begin
                c_pend_v[b] = 1'b1;
                c_p_gnt[b]  = nd_p_gnt[iri_v];
                c_p_idx[b]  = nd_p_idx[iri_v];
                c_p_ev[b]   = nd_p_ev[iri_v];
              end else begin
                c_fast_v[b]   = 1'b1;
                c_f_idx[b]    = nd_f_idx[iri_v];
                c_f_ev[b]     = nd_f_ev[iri_v];
                fp_won_mask_c = fp_won_mask_c | nd_f_gnt[iri_v];
              end
            end
          end

          // 2-gate Stage-2 duplicate resolution using pre-computed `dd_eq_v`,
          // `dn_eq_v`, and `nd_dup_if_k` (zero 104b muxes or 10b compares after `bank_idle`!).
          for (int unsigned b = 0; b < WBA_BANKS; b++) begin
            logic d_dup_v, nd_dup_v;
            d_dup_v  = 1'b0;
            nd_dup_v = 1'b0;
            for (int unsigned m = 0; m < b; m++) begin
              if (c_bank_dst_pend_v[m] && dd_eq_v[b][m]) d_dup_v = 1'b1;
            end
            for (int unsigned k = 0; k < WBA_ND_POOL; k++) begin
              if ((k < b) && p_nd_any[k] &&
                  (WBA_BNK_CNT_W'(k) < idle_cnt_v[b]) && dn_eq_v[b][k]) begin
                d_dup_v = 1'b1;
              end
              if ((k <= b) && (idle_cnt_v[b] == WBA_BNK_CNT_W'(k)) && nd_dup_if_k[b][k]) begin
                nd_dup_v = 1'b1;
              end
            end
            p_dup_dst_c[b] = c_bank_dst_pend_v[b] && d_dup_v;
            p_dup_nd_v[b]  = c_pend_v[b] && !c_bank_dst_pend_v[b] && nd_dup_v;
            p_dup_rob_c[b] = c_bank_dst_pend_v[b] ? p_dup_dst_c[b] : p_dup_nd_v[b];
          end
          // Only a Stage-2 PRF-dest duplicate drop can conflict with fast-bypass
          // (`pend_nodst_v_q` already blocks all pending no-dest producers from `fp_ok_c`).
          any_p_fast_block_c = |p_dup_dst_c;
        end
      end

      // Stage 2: Final pending/fast publication gating using pre-computed
      // `p_dup_rob_c`, `p_dup_dst_c`, and `any_p_fast_block_c`.
      logic [WBA_TOTAL_SLOTS-1:0]     w_pend_v;
      logic [WBA_TOTAL_SLOTS-1:0]     w_fast_v;
      logic [WBA_TOTAL_SLOTS-1:0]     w_pub_v;
      mosaic_uop_pkg::wb_event_t      w_ev       [0:WBA_TOTAL_SLOTS-1];

      always_comb begin
        for (int unsigned s = 0; s < WBA_TOTAL_SLOTS; s++) begin
          w_ev[s]     = c_pend_v[s] ? c_p_ev[s] : c_f_ev[s];
          w_pend_v[s] = c_pend_v[s] && !p_dup_rob_c[s];
          w_fast_v[s] = c_fast_v[s] && !any_p_fast_block_c;
          w_pub_v[s]  = w_pend_v[s] || w_fast_v[s];
        end

        for (int unsigned b = 0; b < WBA_BANKS; b++) begin
          w_bank_dst_v[b]  = (c_bank_dst_pend_v[b] && !p_dup_dst_c[b]) ||
                             (c_bank_dst_fast_v[b] && !any_p_fast_block_c);
          w_bank_dst_ev[b] = c_bank_dst_pend_v[b] ? p_dst_ev[b] : c_bank_dst_f_ev[b];
        end

        w_pend_taken_c = '0;
        for (int unsigned s = 0; s < WBA_TOTAL_SLOTS; s++) begin
          if (w_pend_v[s]) w_pend_taken_c = w_pend_taken_c | c_p_gnt[s];
        end

        f_skip_mask_c = '0;
        for (int unsigned f = 0; f < WBA_TOTAL_SLOTS; f++) begin
          if (fp_won_mask_c[f] && !any_p_fast_block_c) begin
            f_skip_mask_c = f_skip_mask_c | fp_prod_oh_c[f];
          end
        end
      end

      assign sel_found          = w_pend_v[0];
      assign sel                = w_pend_v[0] ? c_p_idx[0] : '0;
      assign fast_bypass_hit_c  = w_fast_v[0];
      assign fast_bypass0_idx_c = w_fast_v[0] ? c_f_idx[0] : '0;
      assign publish            = w_pub_v[0];
      assign pub_ev             = w_ev[0];

      assign sel1_found         = w_pend_v[1];
      assign sel1               = w_pend_v[1] ? c_p_idx[1] : '0;
      assign fast_bypass1_hit_c = w_fast_v[1];
      assign fast_bypass1_idx_c = w_fast_v[1] ? c_f_idx[1] : '0;
      assign publish1           = w_pub_v[1];
      assign pub1_ev            = w_ev[1];

      for (genvar k = 0; k < EXTRA_WB; k++) begin : g_bank_ewb_map
        assign selx_found[k]       = w_pend_v[2 + k];
        assign selx[k]             = w_pend_v[2 + k] ? c_p_idx[2 + k] : '0;
        assign fast_bypassx_hit[k] = w_fast_v[2 + k];
        assign fast_bypassx_idx[k] = w_fast_v[2 + k] ? c_f_idx[2 + k] : '0;
        assign publishx[k]         = w_pub_v[2 + k];
        assign pubx_ev[k]          = w_ev[2 + k];
      end
    end else begin : g_legacy_sel
      // Legacy / 2-wide / negative-mutant arbitration path
      always_comb begin
        sel_found = 1'b0;
        sel       = '0;
        for (int unsigned i = 0; i < WBA_PRODUCERS; i++) begin
          if (!sel_found && pend_v[i]) begin
            sel_found = 1'b1;
            sel       = WBA_SEL_W'(i);
          end
        end
      end

      always_comb begin
        sel1_found = 1'b0;
        sel1       = '0;
        if (fast_dual_wb_en_i && sel_found) begin
          for (int unsigned i = 0; i < WBA_PRODUCERS; i++) begin
            if (!sel1_found && (WBA_SEL_W'(i) != sel) && pend_v[i] &&
                events_can_pair(pend_ev[sel].id.rob_index, pend_ev[sel].id.uop_index, pend_ev[sel].value_valid,
                                pend_ev[sel].dst.x0, pend_ev[sel].dst.tag,
                                pend_ev[i].id.rob_index, pend_ev[i].id.uop_index, pend_ev[i].value_valid,
                                pend_ev[i].dst.x0, pend_ev[i].dst.tag)) begin
              sel1_found = 1'b1;
              sel1       = WBA_SEL_W'(i);
            end
          end
        end
      end

      assign fast_bypass_hit_c  = fast_wb_en_i && !sel_found;
      assign fast_bypass0_idx_c = fast_wb_idx_i;

      mosaic_uop_pkg::wb_event_t fast_bypass1_ev_c;
      always_comb begin
        fast_bypass1_hit_c = 1'b0;
        fast_bypass1_idx_c = {WBA_SEL_W{1'b0}};
        fast_bypass1_ev_c  = '0;
        if (fast_dual_wb_en_i && !sel1_found) begin
          if (!sel_found && fast_bypass_hit_c && fast_wb1_en_i &&
              (fast_wb1_idx_i != fast_wb_idx_i) &&
              events_can_pair(fast_wb_ev_i.id.rob_index, fast_wb_ev_i.id.uop_index, fast_wb_ev_i.value_valid,
                              fast_wb_ev_i.dst.x0, fast_wb_ev_i.dst.tag,
                              fast_wb1_ev_i.id.rob_index, fast_wb1_ev_i.id.uop_index, fast_wb1_ev_i.value_valid,
                              fast_wb1_ev_i.dst.x0, fast_wb1_ev_i.dst.tag)) begin
            fast_bypass1_hit_c = 1'b1;
            fast_bypass1_idx_c = fast_wb1_idx_i;
            fast_bypass1_ev_c  = fast_wb1_ev_i;
          end else if (sel_found && fast_wb_en_i &&
                       (!pend_v[fast_wb_idx_i] || (sel == fast_wb_idx_i)) &&
                       events_can_pair(pend_ev[sel].id.rob_index, pend_ev[sel].id.uop_index, pend_ev[sel].value_valid,
                                       pend_ev[sel].dst.x0, pend_ev[sel].dst.tag,
                                       fast_wb_ev_i.id.rob_index, fast_wb_ev_i.id.uop_index, fast_wb_ev_i.value_valid,
                                       fast_wb_ev_i.dst.x0, fast_wb_ev_i.dst.tag)) begin
            fast_bypass1_hit_c = 1'b1;
            fast_bypass1_idx_c = fast_wb_idx_i;
            fast_bypass1_ev_c  = fast_wb_ev_i;
          end else if (sel_found && fast_wb1_en_i &&
                       (!pend_v[fast_wb1_idx_i] || (sel == fast_wb1_idx_i)) &&
                       events_can_pair(pend_ev[sel].id.rob_index, pend_ev[sel].id.uop_index, pend_ev[sel].value_valid,
                                       pend_ev[sel].dst.x0, pend_ev[sel].dst.tag,
                                       fast_wb1_ev_i.id.rob_index, fast_wb1_ev_i.id.uop_index, fast_wb1_ev_i.value_valid,
                                       fast_wb1_ev_i.dst.x0, fast_wb1_ev_i.dst.tag)) begin
            fast_bypass1_hit_c = 1'b1;
            fast_bypass1_idx_c = fast_wb1_idx_i;
            fast_bypass1_ev_c  = fast_wb1_ev_i;
          end
        end
      end

      always_comb begin
        if (fast_bypass_hit_c) begin
          pub_ev = fast_wb_ev_i;
        end else if (sel_found) begin
          pub_ev = pend_ev[0];
          for (int unsigned i = 1; i < WBA_PRODUCERS; i++) begin
            if (sel == WBA_SEL_W'(i)) pub_ev = pend_ev[i];
          end
        end else begin
          pub_ev = '0;
        end
        if (sel1_found) begin
          pub1_ev = pend_ev[0];
          for (int unsigned i = 1; i < WBA_PRODUCERS; i++) begin
            if (sel1 == WBA_SEL_W'(i)) pub1_ev = pend_ev[i];
          end
        end else if (fast_bypass1_hit_c) begin
          pub1_ev = fast_bypass1_ev_c;
        end else begin
          pub1_ev = '0;
        end
      end

      assign publish  = sel_found || fast_bypass_hit_c;
      assign publish1 = sel1_found || fast_bypass1_hit_c;

      if (EXTRA_WB > 0) begin : g_extra_wb_sel
        logic [WBA_PRODUCERS-1:0]  p_taken01_c;
        logic [WBA_PRODUCERS-1:0]  f_used01_c;
        logic [EXTRA_WB+1:0]       fp_en_c;
        logic [WBA_SEL_W-1:0]      fp_idx_c [0:EXTRA_WB+1];
        mosaic_uop_pkg::wb_event_t fp_ev_c  [0:EXTRA_WB+1];
        logic [1:0]                f_shift_c;
        logic [EXTRA_WB-1:0]       cand_is_pend_c;
        logic [EXTRA_WB-1:0]       cand_is_fast_c;
        logic [EXTRA_WB-1:0]       cand_v_c;
        logic [WBA_SEL_W-1:0]      cand_idx_c [0:EXTRA_WB-1];
        mosaic_uop_pkg::wb_event_t cand_ev_c  [0:EXTRA_WB-1];

        always_comb begin
          logic f0_taken_v, f1_taken_v;
          p_taken01_c = '0;
          if (sel_found)  p_taken01_c[sel]  = 1'b1;
          if (sel1_found) p_taken01_c[sel1] = 1'b1;
          f_used01_c = '0;
          if (fast_bypass_hit_c  && (32'(fast_wb_idx_i)      < WBA_PRODUCERS)) f_used01_c[fast_wb_idx_i]      = 1'b1;
          if (fast_bypass1_hit_c && (32'(fast_bypass1_idx_c) < WBA_PRODUCERS)) f_used01_c[fast_bypass1_idx_c] = 1'b1;

          fp_en_c[0]  = fast_wb_en_i;
          fp_idx_c[0] = fast_wb_idx_i;
          fp_ev_c[0]  = fast_wb_ev_i;
          fp_en_c[1]  = fast_wb1_en_i;
          fp_idx_c[1] = fast_wb1_idx_i;
          fp_ev_c[1]  = fast_wb1_ev_i;
          for (int unsigned m = 0; m < EXTRA_WB; m++) begin
            fp_en_c[2 + m]  = fast_wbx_en_i[m];
            fp_idx_c[2 + m] = fast_wbx_idx_i[m*WBA_SEL_W +: WBA_SEL_W];
            fp_ev_c[2 + m]  = mosaic_uop_pkg::wb_event_t'(fast_wbx_ev_i[m*WBA_EV_W +: WBA_EV_W]);
          end
          f0_taken_v = fast_bypass_hit_c || (fast_bypass1_hit_c && (fast_bypass1_idx_c == fast_wb_idx_i));
          f1_taken_v = fast_bypass1_hit_c && (fast_bypass1_idx_c == fast_wb1_idx_i);
          f_shift_c  = f1_taken_v ? 2'd2 : (f0_taken_v ? 2'd1 : 2'd0);
        end

        always_comb begin
          logic                      hit_p_v, ok01_v;
          logic                      f_en_v;
          logic [WBA_SEL_W-1:0]      f_idx_v;
          mosaic_uop_pkg::wb_event_t f_ev_v;

          hit_p_v = 1'b0;
          ok01_v  = 1'b0;
          f_en_v  = 1'b0;
          f_idx_v = '0;
          f_ev_v  = '0;

          for (int unsigned k = 0; k < EXTRA_WB; k++) begin
            hit_p_v           = 1'b0;
            cand_is_pend_c[k] = 1'b0;
            cand_is_fast_c[k] = 1'b0;
            cand_v_c[k]       = 1'b0;
            cand_idx_c[k]     = '0;
            cand_ev_c[k]      = '0;

            if (fast_dual_wb_en_i) begin
              for (int unsigned i = k; i < WBA_PRODUCERS; i = i + EXTRA_WB) begin
                if (!hit_p_v && pend_v[i] && !p_taken01_c[i]) begin
                  ok01_v = (!publish  || events_can_pair(
                              pub_ev.id.rob_index, pub_ev.id.uop_index, pub_ev.value_valid, pub_ev.dst.x0, pub_ev.dst.tag,
                              pend_ev[i].id.rob_index, pend_ev[i].id.uop_index, pend_ev[i].value_valid, pend_ev[i].dst.x0, pend_ev[i].dst.tag)) &&
                           (!publish1 || events_can_pair(
                              pub1_ev.id.rob_index, pub1_ev.id.uop_index, pub1_ev.value_valid, pub1_ev.dst.x0, pub1_ev.dst.tag,
                              pend_ev[i].id.rob_index, pend_ev[i].id.uop_index, pend_ev[i].value_valid, pend_ev[i].dst.x0, pend_ev[i].dst.tag));
                  if (ok01_v) begin
                    hit_p_v           = 1'b1;
                    cand_is_pend_c[k] = 1'b1;
                    cand_v_c[k]       = 1'b1;
                    cand_idx_c[k]     = WBA_SEL_W'(i);
                    cand_ev_c[k]      = pend_ev[i];
                  end
                end
              end

              if (!hit_p_v) begin
                case (f_shift_c)
                  2'd0: begin
                    f_en_v  = fp_en_c[k];
                    f_idx_v = fp_idx_c[k];
                    f_ev_v  = fp_ev_c[k];
                  end
                  2'd1: begin
                    f_en_v  = fp_en_c[k + 1];
                    f_idx_v = fp_idx_c[k + 1];
                    f_ev_v  = fp_ev_c[k + 1];
                  end
                  default: begin
                    f_en_v  = fp_en_c[k + 2];
                    f_idx_v = fp_idx_c[k + 2];
                    f_ev_v  = fp_ev_c[k + 2];
                  end
                endcase
                if (f_en_v && (32'(f_idx_v) < WBA_PRODUCERS) &&
                    (!pend_v[f_idx_v] || p_taken01_c[f_idx_v]) && !f_used01_c[f_idx_v]) begin
                  ok01_v = (!publish  || events_can_pair(
                              pub_ev.id.rob_index, pub_ev.id.uop_index, pub_ev.value_valid, pub_ev.dst.x0, pub_ev.dst.tag,
                              f_ev_v.id.rob_index, f_ev_v.id.uop_index, f_ev_v.value_valid, f_ev_v.dst.x0, f_ev_v.dst.tag)) &&
                           (!publish1 || events_can_pair(
                              pub1_ev.id.rob_index, pub1_ev.id.uop_index, pub1_ev.value_valid, pub1_ev.dst.x0, pub1_ev.dst.tag,
                              f_ev_v.id.rob_index, f_ev_v.id.uop_index, f_ev_v.value_valid, f_ev_v.dst.x0, f_ev_v.dst.tag));
                  if (ok01_v) begin
                    cand_is_fast_c[k] = 1'b1;
                    cand_v_c[k]       = 1'b1;
                    cand_idx_c[k]     = f_idx_v;
                    cand_ev_c[k]      = f_ev_v;
                  end
                end
              end
            end
          end
        end

        always_comb begin
          logic conflict_v;
          logic pair_ok_v;
          logic same_idx_v;
          conflict_v = 1'b0;
          pair_ok_v  = 1'b0;
          same_idx_v = 1'b0;

          for (int unsigned k = 0; k < EXTRA_WB; k++) begin
            conflict_v = 1'b0;
            for (int unsigned m = 0; m < k; m++) begin
              if (cand_v_c[m]) begin
                pair_ok_v  = events_can_pair(
                    cand_ev_c[m].id.rob_index, cand_ev_c[m].id.uop_index, cand_ev_c[m].value_valid, cand_ev_c[m].dst.x0, cand_ev_c[m].dst.tag,
                    cand_ev_c[k].id.rob_index, cand_ev_c[k].id.uop_index, cand_ev_c[k].value_valid, cand_ev_c[k].dst.x0, cand_ev_c[k].dst.tag);
                same_idx_v = (cand_idx_c[m] == cand_idx_c[k]);
                if (!pair_ok_v || same_idx_v) begin
                  conflict_v = 1'b1;
                end
              end
            end
            publishx[k]         = cand_v_c[k] && !conflict_v;
            selx_found[k]       = cand_is_pend_c[k] && !conflict_v;
            selx[k]             = selx_found[k] ? cand_idx_c[k] : '0;
            fast_bypassx_hit[k] = cand_is_fast_c[k] && !conflict_v;
            fast_bypassx_idx[k] = fast_bypassx_hit[k] ? cand_idx_c[k] : '0;
            pubx_ev[k]          = publishx[k] ? cand_ev_c[k] : '0;
          end
        end
      end else begin : g_no_extra_wb_sel
        assign selx_found          = '0;
        assign selx[0]             = '0;
        assign fast_bypassx_hit    = '0;
        assign fast_bypassx_idx[0] = '0;
        assign pubx_ev[0]          = '0;
        assign publishx            = '0;
      end

      always_comb begin
        for (int unsigned i = 0; i < WBA_PRODUCERS; i++) begin
          w_pend_taken_c[i] = (sel_found  && (sel  == WBA_SEL_W'(i))) ||
                              (sel1_found && (sel1 == WBA_SEL_W'(i)));
          f_skip_mask_c[i]  = (fast_bypass_hit_c  && (fast_bypass0_idx_c == WBA_SEL_W'(i))) ||
                              (fast_bypass1_hit_c && (fast_bypass1_idx_c == WBA_SEL_W'(i)));
          if (EXTRA_WB > 0) begin
            for (int k = 0; k < int'(EXTRA_WB); k++) begin
              if (selx_found[k]       && (selx[k]             == WBA_SEL_W'(i))) w_pend_taken_c[i] = 1'b1;
              if (fast_bypassx_hit[k] && (fast_bypassx_idx[k] == WBA_SEL_W'(i))) f_skip_mask_c[i]  = 1'b1;
            end
          end
          // ARCH-P1-01: Exclude no-dest entries (store/branch/fence/x0) from PRF bank collisions
          col_pend_dst_v_c[i] = pend_v[i] && pend_ev[i].value_valid && !pend_ev[i].dst.x0;
        end
        for (int unsigned b = 0; b < WBA_BANKS; b++) begin
          col_bank_any_c[b] = 1'b0;
          w_bank_dst_v[b]   = 1'b0;
          w_bank_dst_ev[b]  = '0;
          for (int unsigned i = 0; i < WBA_PRODUCERS; i++) begin
            if (col_pend_dst_v_c[i] && (tag_bank(pend_ev[i].dst.tag) == WBA_BANK_IDX_W'(b))) begin
              col_bank_any_c[b] = 1'b1;
            end
          end
        end
      end
    end
  endgenerate

  // A source's slot is free unless it is occupied and not being published this
  // cycle: the publish frees its own slot, and the completion replacing it can
  // be taken in the same cycle. Fast-bypass only fires when the targeted slot
  // is free/published on registered state, keeping prod_ready strictly acyclic.
  assign prod_ready = ~pend_v | w_pend_taken_c;

  // ------------------------------------------------------------- the decision
  // `dst_ok`  this completion owns a physical destination (not x0, has a value)
  // `wb_ok`   rename accepted the producer identity for that destination
  // `write_ok` the value is durable this cycle: PRF write, wakeup, stash
  logic dst_ok, dst1_ok;
  logic ren_offered, ren1_offered;
  logic rob_live, rob1_live;
  logic wb_ok, wb1_ok;
  logic write_ok, write1_ok;

  // Under USE_BANK_ARB && fast_dual_wb_en_i, bank slots 0..WBA_BANKS-1 expose
  // dedicated PRF-dest signals `w_bank_dst_v[b]` / `w_bank_dst_ev[b]` completely
  // decoupled from idle-bank no-dest filling (`pend_nodst_v_q` -> `rt_gen` severed!).
  /* verilator lint_off UNUSEDSIGNAL */
  mosaic_uop_pkg::wb_event_t dst_ev0_c, dst_ev1_c;
  assign dst_ev0_c   = (USE_BANK_ARB && fast_dual_wb_en_i) ? w_bank_dst_ev[0] : pub_ev;
  assign dst_ev1_c   = (USE_BANK_ARB && fast_dual_wb_en_i) ? w_bank_dst_ev[1] : pub1_ev;
  /* verilator lint_on UNUSEDSIGNAL */

  assign dst_ok      = (USE_BANK_ARB && fast_dual_wb_en_i)
                       ? w_bank_dst_v[0]
                       : (publish && pub_ev.value_valid && !pub_ev.dst.x0);
  assign ren_offered = dst_ok;
  // The ROB is the authority on identity liveness: a completion whose macro has
  // been discarded, or whose child index the slot does not own, is not a
  // producer of anything this machine will ever retire, so its value must not
  // reach a physical register or mark a recycled rename destination ready.
  // `cmp_accepted` is not required (a duplicate is still a live macro).
  assign rob_live      = !rob_cmp_stale && !rob_cmp_bad_uop;
  assign wb_ok         = ren_offered && rob_live && ren_wb_accepted;

  assign dst1_ok       = USE_BANK_ARB
                         ? (fast_dual_wb_en_i && w_bank_dst_v[1])
                         : (publish1 && pub1_ev.value_valid && !pub1_ev.dst.x0);
  assign ren1_offered  = dst1_ok;
  assign rob1_live     = !rob_cmp1_stale && !rob_cmp1_bad_uop;
  assign wb1_ok        = ren1_offered && rob1_live && ren_wb1_accepted;

`ifdef MOSAIC_WB_MUTANT_STALE_WRITES
  // MUTANT: the "not already written" half of rename's answer is ignored on the
  // stale side, so a completion of a *previous* owner of the tag writes the
  // register file and wakes a consumer with a value that is not this
  // generation's.
  assign write_ok = dst_ok && rob_live && !ren_wb_duplicate;
`elsif MOSAIC_WB_MUTANT_DUP_WRITES
  // MUTANT: a second producer for a generation rename says is already written
  // writes again, overwriting the first producer's value.
  assign write_ok = dst_ok && rob_live && !ren_wb_stale;
`elsif MOSAIC_WB_MUTANT_ROB_STALE_WRITES
  // MUTANT: the ROB's liveness answer is dropped, so a completion of a macro
  // that has been discarded still reaches a physical register and wakes a
  // consumer whose uop will never be committed.
  assign write_ok = ren_offered && ren_wb_accepted;
`else
  assign write_ok = wb_ok;
`endif
  assign write1_ok = wb1_ok;

  /* verilator lint_off UNUSEDSIGNAL */
  logic [WBA_EWB_N-1:0]      renx_offered, robx_live, writex_ok;
  logic [WBA_BANK_IDX_W-1:0] selx_bank [WBA_EWB_N];
  mosaic_uop_pkg::wb_event_t dst_evx_c [WBA_EWB_N];
  /* verilator lint_on UNUSEDSIGNAL */
  logic [WBA_TAG_W-1:0]      selx_tag [WBA_EWB_N];
  logic [WBA_PGEN_W-1:0]     selx_gen [WBA_EWB_N];
  logic [WBA_EWB_N-1:0]      tagx_in_range;

  generate
    if (EXTRA_WB > 0) begin : g_extra_wb_dec
      for (genvar k = 0; k < EXTRA_WB; k++) begin : g_k
        if (USE_BANK_ARB && ((2 + k) >= WBA_BANKS)) begin : g_nodst_slot_dec
          // Dedicated no-dest slot: by construction only arbitrates events with
          // !(value_valid && !dst.x0), so destination/PRF/wakeup outputs are
          // statically 0 (eliminating dead 81-bit muxes and ready-table ports).
          assign dst_evx_c[k]     = '0;
          assign renx_offered[k]  = 1'b0;
          assign robx_live[k]     = 1'b0;
          assign writex_ok[k]     = 1'b0;
          assign selx_tag[k]      = '0;
          assign selx_gen[k]      = '0;
          assign tagx_in_range[k] = 1'b0;
          assign selx_bank[k]     = '0;
        end else begin : g_dst_slot_dec
          logic dst_k_v, wb_k_v;
          assign dst_evx_c[k]     = (USE_BANK_ARB && fast_dual_wb_en_i) ? w_bank_dst_ev[2 + k] : pubx_ev[k];
          assign dst_k_v          = USE_BANK_ARB
                                    ? (fast_dual_wb_en_i && w_bank_dst_v[2 + k])
                                    : (publishx[k] && pubx_ev[k].value_valid && !pubx_ev[k].dst.x0);
          assign renx_offered[k]  = dst_k_v;
          assign robx_live[k]     = !rob_cmpx_stale[k] && !rob_cmpx_bad_uop[k];
          assign wb_k_v           = renx_offered[k] && robx_live[k] && ren_wbx_accepted[k];
          assign writex_ok[k]     = wb_k_v;
          assign selx_tag[k]      = dst_evx_c[k].dst.tag;
          assign selx_gen[k]      = dst_evx_c[k].dst.gen;
          assign tagx_in_range[k] = (32'(selx_tag[k]) < 32'(WBA_PRF_N));
          assign selx_bank[k]     = tag_bank(selx_tag[k]);
        end
      end
    end else begin : g_no_extra_wb_dec
      assign dst_evx_c[0]  = '0;
      assign renx_offered  = '0;
      assign robx_live     = '0;
      assign writex_ok     = '0;
      assign selx_tag[0]   = '0;
      assign selx_gen[0]   = '0;
      assign selx_bank[0]  = '0;
      assign tagx_in_range = '0;
    end
  endgenerate

  // ------------------------------------------------------------------- PRF
  // The home bank is `tag % MOSAIC_PRF_BANKS`, the same divisor rule
  // mosaic_prf.sv documents and implements. Only the selected destination's
  // bank is written; every other bank's port is idle.
  logic [WBA_TAG_W-1:0]           sel_tag, sel1_tag;
  logic [WBA_PGEN_W-1:0]          sel_gen, sel1_gen;
  logic [WBA_BANK_IDX_W-1:0]      sel_bank;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [WBA_BANK_IDX_W-1:0]      sel1_bank;
  /* verilator lint_on UNUSEDSIGNAL */
  logic                           tag_in_range, tag1_in_range;

  assign sel_tag       = dst_ev0_c.dst.tag;
  assign sel_gen       = dst_ev0_c.dst.gen;
  assign tag_in_range  = (32'(sel_tag) < 32'(WBA_PRF_N));
  assign sel_bank      = tag_bank(sel_tag);

  assign sel1_tag      = dst_ev1_c.dst.tag;
  assign sel1_gen      = dst_ev1_c.dst.gen;
  assign tag1_in_range = (32'(sel1_tag) < 32'(WBA_PRF_N));
  assign sel1_bank     = tag_bank(sel1_tag);

  /* verilator lint_off UNUSEDSIGNAL */
  logic [WBA_BANKS-1:0]           bank_wr_en_c;
  logic [WBA_BANKS-1:0]           bank_rt_en_c;
  logic [WBA_TAG_W-1:0]           bank_wr_tag_c  [0:WBA_BANKS-1];
  logic [WBA_PGEN_W-1:0]          bank_wr_gen_c  [0:WBA_BANKS-1];
  logic [WBA_XLEN-1:0]            bank_wr_data_c [0:WBA_BANKS-1];
  /* verilator lint_on UNUSEDSIGNAL */

  generate
    if (USE_BANK_ARB) begin : g_prf_wr_direct
      // Zero-crossbar direct per-bank PRF + ready-table write: under fast_dual_wb_en_i,
      // bank b is written EXCLUSIVELY by slot b (0/1 -> slot 0/1, 2..WBA_BANKS-1 ->
      // slotx[b-2]); in legacy 1-wide mode (!fast_dual_wb_en_i), only slot 0 publishes.
      // `bank_rt_en_c` omits `tag_in_range` because ready-table tags `t < WBA_PRF_N`
      // already enforce range by equality, removing tag-compare from the enable path!
      always_comb begin
        for (int unsigned b = 0; b < WBA_BANKS; b++) begin
          if (b == 0) begin
            bank_rt_en_c[0]   = write_ok &&
                                (fast_dual_wb_en_i ? 1'b1 : (sel_bank == {WBA_BANK_IDX_W{1'b0}}));
            bank_wr_en_c[0]   = bank_rt_en_c[0] && tag_in_range;
            bank_wr_tag_c[0]  = sel_tag;
            bank_wr_gen_c[0]  = sel_gen;
            bank_wr_data_c[0] = dst_ev0_c.value;
          end else if (b == 1) begin
            bank_rt_en_c[1]   = fast_dual_wb_en_i
                                ? write1_ok
                                : (write_ok && (sel_bank == WBA_BANK_IDX_W'(1)));
            bank_wr_en_c[1]   = fast_dual_wb_en_i
                                ? (write1_ok && tag1_in_range)
                                : (write_ok && tag_in_range && (sel_bank == WBA_BANK_IDX_W'(1)));
            bank_wr_tag_c[1]  = fast_dual_wb_en_i ? sel1_tag        : sel_tag;
            bank_wr_gen_c[1]  = fast_dual_wb_en_i ? sel1_gen        : sel_gen;
            bank_wr_data_c[1] = fast_dual_wb_en_i ? dst_ev1_c.value : dst_ev0_c.value;
          end else begin
            bank_rt_en_c[b]   = fast_dual_wb_en_i
                                ? writex_ok[b - 2]
                                : (write_ok && (sel_bank == WBA_BANK_IDX_W'(b)));
            bank_wr_en_c[b]   = fast_dual_wb_en_i
                                ? (writex_ok[b - 2] && tagx_in_range[b - 2])
                                : (write_ok && tag_in_range && (sel_bank == WBA_BANK_IDX_W'(b)));
            bank_wr_tag_c[b]  = fast_dual_wb_en_i ? selx_tag[b - 2]        : sel_tag;
            bank_wr_gen_c[b]  = fast_dual_wb_en_i ? selx_gen[b - 2]        : sel_gen;
            bank_wr_data_c[b] = fast_dual_wb_en_i ? dst_evx_c[b - 2].value : dst_ev0_c.value;
          end

          prf_wr_en[b]                           = bank_wr_en_c[b];
          prf_wr_gen_valid[b]                    = bank_wr_en_c[b];
          prf_wr_tag[b*WBA_TAG_W +: WBA_TAG_W]   = bank_wr_tag_c[b];
          prf_wr_gen[b*WBA_PGEN_W +: WBA_PGEN_W] = bank_wr_gen_c[b];
          prf_wr_data[b*WBA_XLEN +: WBA_XLEN]    = bank_wr_data_c[b];
        end
      end
    end else begin : g_prf_wr_xbar
      always_comb begin
        for (int unsigned b = 0; b < WBA_BANKS; b++) begin
          bank_wr_en_c[b]   = 1'b0;
          bank_rt_en_c[b]   = 1'b0;
          bank_wr_tag_c[b]  = '0;
          bank_wr_gen_c[b]  = '0;
          bank_wr_data_c[b] = '0;
        end
        prf_wr_en        = {WBA_BANKS{1'b0}};
        prf_wr_gen_valid = {WBA_BANKS{1'b0}};
        prf_wr_tag       = {(WBA_BANKS*WBA_TAG_W){1'b0}};
        prf_wr_gen       = {(WBA_BANKS*WBA_PGEN_W){1'b0}};
        prf_wr_data      = {(WBA_BANKS*WBA_XLEN){1'b0}};
        for (int unsigned b = 0; b < WBA_BANKS; b++) begin
          if (write_ok && tag_in_range && (sel_bank == WBA_BANK_IDX_W'(b))) begin
            prf_wr_en[b]                    = 1'b1;
            prf_wr_gen_valid[b]             = 1'b1;
            prf_wr_tag[b*WBA_TAG_W +: WBA_TAG_W]   = sel_tag;
            prf_wr_gen[b*WBA_PGEN_W +: WBA_PGEN_W] = sel_gen;
            prf_wr_data[b*WBA_XLEN +: WBA_XLEN]    = pub_ev.value;
          end
          if (write1_ok && tag1_in_range && (sel1_bank == WBA_BANK_IDX_W'(b))) begin
            prf_wr_en[b]                    = 1'b1;
            prf_wr_gen_valid[b]             = 1'b1;
            prf_wr_tag[b*WBA_TAG_W +: WBA_TAG_W]   = sel1_tag;
            prf_wr_gen[b*WBA_PGEN_W +: WBA_PGEN_W] = sel1_gen;
            prf_wr_data[b*WBA_XLEN +: WBA_XLEN]    = pub1_ev.value;
          end
          if (EXTRA_WB > 0) begin
            for (int k = 0; k < int'(EXTRA_WB); k++) begin
              if (writex_ok[k] && tagx_in_range[k] && (selx_bank[k] == WBA_BANK_IDX_W'(b))) begin
                prf_wr_en[b]                    = 1'b1;
                prf_wr_gen_valid[b]             = 1'b1;
                prf_wr_tag[b*WBA_TAG_W +: WBA_TAG_W]   = selx_tag[k];
                prf_wr_gen[b*WBA_PGEN_W +: WBA_PGEN_W] = selx_gen[k];
                prf_wr_data[b*WBA_XLEN +: WBA_XLEN]    = pubx_ev[k].value;
              end
            end
          end
        end
      end
    end
  endgenerate

  // --------------------------------------------------------------- rename
  // Only a completion that owns a destination is offered: rename's port is
  // about a physical tag, and offering an x0 completion would be reported as a
  // stale producer for a tag that has nothing to do with this instruction.
  // A discarded ROB owner must not mark a recycled (tag, generation) written.
`ifdef MOSAIC_WB_MUTANT_ROB_STALE_WRITES
  assign ren_wb_valid = publish && ren_offered;
`else
  assign ren_wb_valid = publish && ren_offered && rob_live;
`endif
  assign ren_wb_tag   = sel_tag;
  assign ren_wb_gen   = sel_gen[WBA_IGEN_W-1:0];

  assign ren_wb1_valid = publish1 && ren1_offered && rob1_live;
  assign ren_wb1_tag   = sel1_tag;
  assign ren_wb1_gen   = sel1_gen[WBA_IGEN_W-1:0];

  // ------------------------------------------------------------- ROB complete
  // Every completion owes the ROB an answer, destination or not.
  assign rob_cmp_valid = publish;
  assign rob_cmp_index = pub_ev.id.rob_index;
  assign rob_cmp_gen   = pub_ev.id.rob_gen;
  assign rob_cmp_uop   = pub_ev.id.uop_index;
  assign rob_cmp_exc   = pub_ev.exc.valid;

  assign rob_cmp1_valid = publish1;
  assign rob_cmp1_index = pub1_ev.id.rob_index;
  assign rob_cmp1_gen   = pub1_ev.id.rob_gen;
  assign rob_cmp1_uop   = pub1_ev.id.uop_index;
  assign rob_cmp1_exc   = pub1_ev.exc.valid;

  // --------------------------------------------------------------- wakeup
`ifdef MOSAIC_WB_MUTANT_WAKE_NO_WRITE
  // MUTANT: the wakeup is published on the cycle a live destination is offered,
  // whether or not the register file took the write. The consumer is woken for a
  // value that never became durable.
  assign wu_valid = dst_ok && rob_live;
`else
  assign wu_valid = write_ok;
`endif
  assign wu_tag   = sel_tag;
  assign wu_gen   = sel_gen[WBA_IGEN_W-1:0];
  assign wu_val   = dst_ev0_c.value;

  assign wu1_valid = write1_ok;
  assign wu1_tag   = sel1_tag;
  assign wu1_gen   = sel1_gen[WBA_IGEN_W-1:0];
  assign wu1_val   = dst_ev1_c.value;

  generate
    if (EXTRA_WB > 0) begin : g_extra_wb_out
      for (genvar k = 0; k < EXTRA_WB; k++) begin : g_k
        assign rob_cmpx_valid[k]                       = publishx[k];
        assign rob_cmpx_index[k*WBA_IDX_W +: WBA_IDX_W]= pubx_ev[k].id.rob_index;
        assign rob_cmpx_gen[k*WBA_RGEN_W +: WBA_RGEN_W]= pubx_ev[k].id.rob_gen;
        assign rob_cmpx_uop[k*WBA_UOP_W +: WBA_UOP_W]  = pubx_ev[k].id.uop_index;
        assign rob_cmpx_exc[k]                         = pubx_ev[k].exc.valid;

        if (USE_BANK_ARB && ((2 + k) >= WBA_BANKS)) begin : g_nodst_slot_out
          assign ren_wbx_valid[k]                          = 1'b0;
          assign ren_wbx_tag[k*WBA_TAG_W +: WBA_TAG_W]     = '0;
          assign ren_wbx_gen[k*WBA_IGEN_W +: WBA_IGEN_W]   = '0;
          assign wux_valid[k]                              = 1'b0;
          assign wux_tag[k*WBA_TAG_W +: WBA_TAG_W]         = '0;
          assign wux_gen[k*WBA_IGEN_W +: WBA_IGEN_W]       = '0;
          assign wux_val[k*WBA_XLEN +: WBA_XLEN]           = '0;
          assign o_pubx_valid[k]                           = 1'b0;
          assign o_pubx_index[k*WBA_IDX_W +: WBA_IDX_W]    = '0;
          assign o_pubx_gen[k*WBA_RGEN_W +: WBA_RGEN_W]    = '0;
          assign o_pubx_value[k*WBA_XLEN +: WBA_XLEN]      = '0;
        end else begin : g_dst_slot_out
          assign ren_wbx_valid[k]                       = (USE_BANK_ARB && fast_dual_wb_en_i)
                                                          ? (renx_offered[k] && robx_live[k])
                                                          : (publishx[k] && renx_offered[k] && robx_live[k]);
          assign ren_wbx_tag[k*WBA_TAG_W +: WBA_TAG_W]  = selx_tag[k];
          assign ren_wbx_gen[k*WBA_IGEN_W +: WBA_IGEN_W]= selx_gen[k][WBA_IGEN_W-1:0];

          assign wux_valid[k]                        = writex_ok[k];
          assign wux_tag[k*WBA_TAG_W +: WBA_TAG_W]   = selx_tag[k];
          assign wux_gen[k*WBA_IGEN_W +: WBA_IGEN_W] = selx_gen[k][WBA_IGEN_W-1:0];
          assign wux_val[k*WBA_XLEN +: WBA_XLEN]     = dst_evx_c[k].value;

          assign o_pubx_valid[k]                        = writex_ok[k];
          assign o_pubx_index[k*WBA_IDX_W +: WBA_IDX_W] = dst_evx_c[k].id.rob_index;
          assign o_pubx_gen[k*WBA_RGEN_W +: WBA_RGEN_W] = dst_evx_c[k].id.rob_gen;
          assign o_pubx_value[k*WBA_XLEN +: WBA_XLEN]   = dst_evx_c[k].value;
        end
      end
    end else begin : g_no_extra_wb_out
      assign ren_wbx_valid  = '0;
      assign ren_wbx_tag    = '0;
      assign ren_wbx_gen    = '0;
      assign rob_cmpx_valid = '0;
      assign rob_cmpx_index = '0;
      assign rob_cmpx_gen   = '0;
      assign rob_cmpx_uop   = '0;
      assign rob_cmpx_exc   = '0;
      assign wux_valid      = '0;
      assign wux_tag        = '0;
      assign wux_gen        = '0;
      assign wux_val        = '0;
      assign o_pubx_valid   = '0;
      assign o_pubx_index   = '0;
      assign o_pubx_gen     = '0;
      assign o_pubx_value   = '0;
    end
  endgenerate

  // ------------------------------------------------------------ ready table
  // {written, generation} per tag. Not reset except for the validity bits.
  logic [WBA_PRF_N-1:0]          rt_valid;
  logic [WBA_IGEN_W-1:0]         rt_gen [0:WBA_PRF_N-1];

  always_comb begin
    for (int unsigned q = 0; q < 3; q++) begin
      q_written[q] = 1'b0;
      if (q_valid[q] && (32'(q_tag[q]) < 32'(WBA_PRF_N))) begin
`ifdef MOSAIC_WB_MUTANT_RT_TAG_ONLY
        // MUTANT: the answer is keyed on the tag alone. A tag that has been
        // written at any generation answers "written" for every generation,
        // including a recycled generation that has not been produced yet.
        q_written[q] = rt_valid[q_tag[q]];
`else
        q_written[q] = rt_valid[q_tag[q]] && (rt_gen[q_tag[q]] == q_gen[q]);
`endif
      end
    end
  end

  generate
    if (EXTRA_RQ > 0) begin : g_extra_rq
      always_comb begin
        logic [WBA_TAG_W-1:0]  qt_v;
        logic [WBA_IGEN_W-1:0] qg_v;
        qt_v         = '0;
        qg_v         = '0;
        qx_written_o = '0;
        for (int unsigned q = 0; q < EXTRA_RQ; q++) begin
          qt_v = qx_tag_i[q*WBA_TAG_W +: WBA_TAG_W];
          qg_v = qx_gen_i[q*WBA_IGEN_W +: WBA_IGEN_W];
          if (qx_valid_i[q] && (32'(qt_v) < 32'(WBA_PRF_N))) begin
`ifdef MOSAIC_WB_MUTANT_RT_TAG_ONLY
            qx_written_o[q] = rt_valid[qt_v];
`else
            qx_written_o[q] = rt_valid[qt_v] && (rt_gen[qt_v] == qg_v);
`endif
          end
        end
      end
    end else begin : g_no_extra_rq
      assign qx_written_o = '0;
    end
  endgenerate

  // -------------------------------------------------------------- value stash
  // Simulation/RVFI-only retire value stash: execution reads values from the
  // PRF and wakeup bypass, never from this retire-trace sideband. Gated out
  // in synthesis so ROB_N x XLEN flip-flops and wide read muxes synthesize to 0.
`ifndef SYNTHESIS
  logic [WBA_ROB_N-1:0]   stash_valid_q;
  logic [WBA_XLEN-1:0]    stash_value_q [0:WBA_ROB_N-1];

  for (genvar lane = 0; lane < RET_LANES; lane++) begin : g_stash_read
    assign stash_valid[lane] = stash_valid_q[stash_rd[lane]];
    assign stash_value[lane] = stash_valid_q[stash_rd[lane]]
                              ? stash_value_q[stash_rd[lane]] : '0;
  end
`else
  for (genvar lane = 0; lane < RET_LANES; lane++) begin : g_stash_read
    assign stash_valid[lane] = 1'b0;
    assign stash_value[lane] = '0;
  end
`endif

  // --------------------------------------------------------- collision count
  // Two completions pending in one cycle whose destinations share a bank cannot
  // both be presented to the register file while rename has one writeback port;
  // the extra ones on a bank are the collisions that had to be delayed. Counted
  // on the pending set *before* this cycle's arrivals, so a cycle in which two
  // same-bank completions arrive is counted on the next cycle, when the second
  // is still waiting -- which is exactly the delay the case must show. The
  // per-bank counter is wide enough for every source to land on one bank, and
  // the bank index is clog2 of the bank count, floored at one bit.
  // Wave 19A Silicon Timing Closure:
  // Exact mathematical identity: sum_{b: hits[b]>1} (hits[b] - 1) == popcount(pend_v) - popcount(bank_any)!
  // Replaces the 14-stage serial bank_hits adder chain (~22 ns SS!) with an O(log N) balanced tree (~3 ns SS),
  // 100% cycle-for-cycle bit-exact for all WBA_PRODUCERS & WBA_BANKS.
  localparam int unsigned WBA_HIT_W =
      (SOURCES < 15) ? 4 : $clog2(SOURCES + 1);
  logic [WBA_BANKS-1:0]  bank_any_c;
  logic [WBA_HIT_W-1:0]  pend_pop_c;
  logic [WBA_HIT_W-1:0]  bank_pop_c;
  logic [WBA_HIT_W-1:0]  extra_on_bank_c;

  always_comb begin
    logic [WBA_HIT_W-1:0] p_grp [0:3];
    logic [WBA_HIT_W-1:0] b_sum;
    bank_any_c = col_bank_any_c;
    // Balanced 4-way split popcount tree for destination-bearing pending entries
    for (int unsigned g = 0; g < 4; g++) p_grp[g] = '0;
    for (int unsigned i = 0; i < WBA_PRODUCERS; i++) begin
      p_grp[i & 3] = p_grp[i & 3] + {{(WBA_HIT_W-1){1'b0}}, col_pend_dst_v_c[i]};
    end
    pend_pop_c = (p_grp[0] + p_grp[1]) + (p_grp[2] + p_grp[3]);
    b_sum = '0;
    for (int unsigned b = 0; b < WBA_BANKS; b++) begin
      b_sum = b_sum + {{(WBA_HIT_W-1){1'b0}}, bank_any_c[b]};
    end
    bank_pop_c      = b_sum;
    extra_on_bank_c = pend_pop_c - bank_pop_c;
  end

  // Minimal-width balanced popcount + Carry-Select Split 32-bit counters:
  // Upper bits `ctr[31:WBA_INC_W] + 1` pre-compute directly from registered FFs
  // in parallel with Stage 1+2 arbitration; the late path adds only WBA_INC_W
  // bits and muxes the upper bits on the 1-bit carry-out (100% bit-exact!).
  localparam int unsigned WBA_INC_W = (WBA_TOTAL_SLOTS < 8)  ? 3 :
                                      (WBA_TOTAL_SLOTS < 16) ? 4 : 5;

  function automatic logic [WBA_INC_W-1:0] wb_pop_slots(
      input logic                 s0,
      input logic                 s1,
      input logic [WBA_EWB_N-1:0] sx
  );
    logic [WBA_INC_W-1:0] a_v, b_v, c_v, d_v;
    logic [5:0]           v6;
    begin
      v6    = 6'd0;
      v6[0] = s0;
      v6[1] = s1;
      if (EXTRA_WB > 0) begin
        for (int k = 0; k < int'(EXTRA_WB); k++) begin
          if ((2 + k) < 6) v6[2 + k] = sx[k];
        end
      end
      if (EXTRA_WB == 0) begin
        wb_pop_slots = {{(WBA_INC_W-1){1'b0}}, v6[0]} + {{(WBA_INC_W-1){1'b0}}, v6[1]};
      end else if (EXTRA_WB == 2) begin
        a_v = {{(WBA_INC_W-1){1'b0}}, v6[0]} + {{(WBA_INC_W-1){1'b0}}, v6[1]};
        b_v = {{(WBA_INC_W-1){1'b0}}, v6[2]} + {{(WBA_INC_W-1){1'b0}}, v6[3]};
        wb_pop_slots = a_v + b_v;
      end else if (EXTRA_WB == 4) begin
        // Dual 3:2 full-adder compressors -> 2-bit + 2-bit sum (3-gate depth!)
        a_v = {{(WBA_INC_W-2){1'b0}}, (v6[0] & v6[1]) | (v6[0] & v6[2]) | (v6[1] & v6[2]),
                                      v6[0] ^ v6[1] ^ v6[2]};
        b_v = {{(WBA_INC_W-2){1'b0}}, (v6[3] & v6[4]) | (v6[3] & v6[5]) | (v6[4] & v6[5]),
                                      v6[3] ^ v6[4] ^ v6[5]};
        wb_pop_slots = a_v + b_v;
      end else begin
        a_v = {{(WBA_INC_W-1){1'b0}}, s0};
        b_v = {{(WBA_INC_W-1){1'b0}}, s1};
        c_v = '0;
        d_v = '0;
        for (int k = 0; k < int'(EXTRA_WB); k++) begin
          case (k & 3)
            0: a_v = a_v + {{(WBA_INC_W-1){1'b0}}, sx[k]};
            1: b_v = b_v + {{(WBA_INC_W-1){1'b0}}, sx[k]};
            2: c_v = c_v + {{(WBA_INC_W-1){1'b0}}, sx[k]};
            default: d_v = d_v + {{(WBA_INC_W-1){1'b0}}, sx[k]};
          endcase
        end
        wb_pop_slots = (a_v + b_v) + (c_v + d_v);
      end
    end
  endfunction

  function automatic logic [31:0] add32_split(
      input logic [31:0]          ctr,
      input logic [WBA_INC_W-1:0] inc
  );
    logic [WBA_INC_W:0]    lo_sum;
    logic [31-WBA_INC_W:0] hi_p1;
    begin
      lo_sum      = {1'b0, ctr[WBA_INC_W-1:0]} + {1'b0, inc};
      hi_p1       = ctr[31:WBA_INC_W] + {{(31-WBA_INC_W){1'b0}}, 1'b1};
      add32_split = {lo_sum[WBA_INC_W] ? hi_p1 : ctr[31:WBA_INC_W], lo_sum[WBA_INC_W-1:0]};
    end
  endfunction

  function automatic logic [31:0] add32_split_hit(
      input logic [31:0]          ctr,
      input logic [WBA_HIT_W-1:0] inc
  );
    logic [WBA_HIT_W:0]    lo_sum;
    logic [31-WBA_HIT_W:0] hi_p1;
    begin
      lo_sum          = {1'b0, ctr[WBA_HIT_W-1:0]} + {1'b0, inc};
      hi_p1           = ctr[31:WBA_HIT_W] + {{(31-WBA_HIT_W){1'b0}}, 1'b1};
      add32_split_hit = {lo_sum[WBA_HIT_W] ? hi_p1 : ctr[31:WBA_HIT_W], lo_sum[WBA_HIT_W-1:0]};
    end
  endfunction

  // ----------------------------------------------------------------- counters
  // Under USE_BANK_ARB == 1 (wide superscalar cores), diagnostic/PMU counter
  // event vectors are registered at the WB stage and accumulated into 32-bit
  // counters on the following cycle, completely removing popcount + 32-bit
  // carry chains from the arbitration critical path while keeping exact totals.
  // Under USE_BANK_ARB == 0 (legacy/unit-test builds), counters accumulate in
  // the same cycle for zero-latency per-cycle testbench comparison.
  logic [31:0] wr_ctr, stale_ctr, dup_ctr, rob_stale_ctr, rob_dup_ctr;
  logic [31:0] collision_ctr, drop_ctr, pub_ctr, wide_gen_ctr;
  logic [31:0] store_ctr, load_ctr, rob_bad_ctr, rob_ok_ctr;
`ifdef MOSAIC_WB_MUTANT_WAKE_NO_WRITE
  logic [31:0] wake_ctr;
`elsif MOSAIC_WB_MUTANT_WR_CTR_PUB
  logic [31:0] wake_ctr;
`endif

  generate
    if (USE_BANK_ARB) begin : g_ctr_piped
      logic [WBA_TOTAL_SLOTS-1:0] ev_pub_q, ev_rstale_q, ev_rdup_q;
      logic [WBA_TOTAL_SLOTS-1:0] ev_st_q, ev_ld_q, ev_rbad_q, ev_rok_q;
      logic [WBA_BANKS-1:0]       ev_wr_q, ev_stale_q, ev_dup_q, ev_drop_q, ev_wgen_q;
      logic [WBA_HIT_W-1:0]       ev_col_q;
`ifdef MOSAIC_WB_MUTANT_WAKE_NO_WRITE
      logic [WBA_BANKS-1:0]       ev_wake_q;
`elsif MOSAIC_WB_MUTANT_WR_CTR_PUB
      logic [WBA_BANKS-1:0]       ev_wake_q;
`endif

      // Compact bank-slot popcount helper (dedicated no-dest slots are statically 0)
      function automatic logic [WBA_INC_W-1:0] wb_pop_banks(
          input logic [WBA_BANKS-1:0] bv
      );
        logic [WBA_EWB_N-1:0] bx;
        begin
          bx = '0;
          for (int unsigned b = 2; b < WBA_BANKS; b++) begin
            bx[b - 2] = bv[b];
          end
          wb_pop_banks = wb_pop_slots(bv[0], bv[1], bx);
        end
      endfunction

      function automatic logic [WBA_INC_W-1:0] wb_pop_all(
          input logic [WBA_TOTAL_SLOTS-1:0] av
      );
        logic [WBA_EWB_N-1:0] ax;
        begin
          ax = '0;
          for (int k = 0; k < int'(EXTRA_WB); k++) begin
            ax[k] = av[2 + k];
          end
          wb_pop_all = wb_pop_slots(av[0], av[1], ax);
        end
      endfunction

      always_ff @(posedge clk) begin
        if (rst) begin
          ev_pub_q      <= '0;
          ev_rstale_q   <= '0;
          ev_rdup_q     <= '0;
          ev_st_q       <= '0;
          ev_ld_q       <= '0;
          ev_rbad_q     <= '0;
          ev_rok_q      <= '0;
          ev_wr_q       <= '0;
          ev_stale_q    <= '0;
          ev_dup_q      <= '0;
          ev_drop_q     <= '0;
          ev_wgen_q     <= '0;
          ev_col_q      <= '0;
`ifdef MOSAIC_WB_MUTANT_WAKE_NO_WRITE
          ev_wake_q     <= '0;
`elsif MOSAIC_WB_MUTANT_WR_CTR_PUB
          ev_wake_q     <= '0;
`endif
          wr_ctr        <= 32'd0;
`ifdef MOSAIC_WB_MUTANT_WAKE_NO_WRITE
          wake_ctr      <= 32'd0;
`elsif MOSAIC_WB_MUTANT_WR_CTR_PUB
          wake_ctr      <= 32'd0;
`endif
          stale_ctr     <= 32'd0;
          dup_ctr       <= 32'd0;
          rob_stale_ctr <= 32'd0;
          rob_dup_ctr   <= 32'd0;
          collision_ctr <= 32'd0;
          drop_ctr      <= 32'd0;
          pub_ctr       <= 32'd0;
          wide_gen_ctr  <= 32'd0;
          store_ctr     <= 32'd0;
          load_ctr      <= 32'd0;
          rob_bad_ctr   <= 32'd0;
          rob_ok_ctr    <= 32'd0;
        end else begin
          // Stage A: capture 1-bit per-slot event flags
`ifdef MOSAIC_WB_MUTANT_WR_CTR_PUB
          ev_wr_q[0]    <= publish  && ren_offered;
          ev_wr_q[1]    <= publish1 && ren1_offered;
          ev_wake_q[0]  <= wu_valid;
          ev_wake_q[1]  <= wu1_valid;
`else
          ev_wr_q[0]    <= write_ok;
          ev_wr_q[1]    <= write1_ok;
`ifdef MOSAIC_WB_MUTANT_WAKE_NO_WRITE
          ev_wake_q[0]  <= wu_valid;
          ev_wake_q[1]  <= wu1_valid;
`endif
`endif
          ev_stale_q[0] <= publish  && ren_offered  && ren_wb_stale;
          ev_stale_q[1] <= publish1 && ren1_offered && ren_wb1_stale;
          ev_dup_q[0]   <= publish  && ren_offered  && ren_wb_duplicate;
          ev_dup_q[1]   <= publish1 && ren1_offered && ren_wb1_duplicate;
          ev_drop_q[0]  <= publish  && ren_offered  && !ren_wb_accepted;
          ev_drop_q[1]  <= publish1 && ren1_offered && !ren_wb1_accepted;
          ev_wgen_q[0]  <= publish  && ren_offered  && sel_gen[WBA_PGEN_W-1];
          ev_wgen_q[1]  <= publish1 && ren1_offered && sel1_gen[WBA_PGEN_W-1];
          for (int unsigned b = 2; b < WBA_BANKS; b++) begin
`ifdef MOSAIC_WB_MUTANT_WR_CTR_PUB
            ev_wr_q[b]    <= publishx[b - 2] && renx_offered[b - 2];
            ev_wake_q[b]  <= wux_valid[b - 2];
`else
            ev_wr_q[b]    <= writex_ok[b - 2];
`ifdef MOSAIC_WB_MUTANT_WAKE_NO_WRITE
            ev_wake_q[b]  <= wux_valid[b - 2];
`endif
`endif
            ev_stale_q[b] <= publishx[b - 2] && renx_offered[b - 2] && ren_wbx_stale[b - 2];
            ev_dup_q[b]   <= publishx[b - 2] && renx_offered[b - 2] && ren_wbx_duplicate[b - 2];
            ev_drop_q[b]  <= publishx[b - 2] && renx_offered[b - 2] && !ren_wbx_accepted[b - 2];
            ev_wgen_q[b]  <= publishx[b - 2] && renx_offered[b - 2] && selx_gen[b - 2][WBA_PGEN_W-1];
          end

          ev_pub_q[0]    <= publish;
          ev_pub_q[1]    <= publish1;
          ev_rstale_q[0] <= publish  && rob_cmp_stale;
          ev_rstale_q[1] <= publish1 && rob_cmp1_stale;
          ev_rdup_q[0]   <= publish  && rob_cmp_duplicate;
          ev_rdup_q[1]   <= publish1 && rob_cmp1_duplicate;
          ev_st_q[0]     <= publish  && pub_ev.is_store;
          ev_st_q[1]     <= publish1 && pub1_ev.is_store;
          ev_ld_q[0]     <= publish  && pub_ev.is_load;
          ev_ld_q[1]     <= publish1 && pub1_ev.is_load;
          ev_rbad_q[0]   <= publish  && rob_cmp_bad_uop;
          ev_rbad_q[1]   <= publish1 && rob_cmp1_bad_uop;
          ev_rok_q[0]    <= publish  && rob_cmp_accepted;
          ev_rok_q[1]    <= publish1 && rob_cmp1_accepted;
          for (int k = 0; k < int'(EXTRA_WB); k++) begin
            ev_pub_q[2 + k]    <= publishx[k];
            ev_rstale_q[2 + k] <= publishx[k] && rob_cmpx_stale[k];
            ev_rdup_q[2 + k]   <= publishx[k] && rob_cmpx_duplicate[k];
            ev_st_q[2 + k]     <= publishx[k] && pubx_ev[k].is_store;
            ev_ld_q[2 + k]     <= publishx[k] && pubx_ev[k].is_load;
            ev_rbad_q[2 + k]   <= publishx[k] && rob_cmpx_bad_uop[k];
            ev_rok_q[2 + k]    <= publishx[k] && rob_cmpx_accepted[k];
          end
          ev_col_q <= extra_on_bank_c;

          // Stage B: popcount + 32-bit accumulation from registered event flags
`ifdef MOSAIC_WB_MUTANT_WR_CTR_PUB
          wr_ctr        <= add32_split(wr_ctr,        wb_pop_banks(ev_wr_q));
          wake_ctr      <= add32_split(wake_ctr,      wb_pop_banks(ev_wake_q));
`else
          wr_ctr        <= add32_split(wr_ctr,        wb_pop_banks(ev_wr_q));
`ifdef MOSAIC_WB_MUTANT_WAKE_NO_WRITE
          wake_ctr      <= add32_split(wake_ctr,      wb_pop_banks(ev_wake_q));
`endif
`endif
          stale_ctr     <= add32_split(stale_ctr,     wb_pop_banks(ev_stale_q));
          dup_ctr       <= add32_split(dup_ctr,       wb_pop_banks(ev_dup_q));
          rob_stale_ctr <= add32_split(rob_stale_ctr, wb_pop_all(ev_rstale_q));
          rob_dup_ctr   <= add32_split(rob_dup_ctr,   wb_pop_all(ev_rdup_q));
          collision_ctr <= add32_split_hit(collision_ctr, ev_col_q);
          drop_ctr      <= add32_split(drop_ctr,      wb_pop_banks(ev_drop_q));
          pub_ctr       <= add32_split(pub_ctr,       wb_pop_all(ev_pub_q));
          wide_gen_ctr  <= add32_split(wide_gen_ctr,  wb_pop_banks(ev_wgen_q));
          store_ctr     <= add32_split(store_ctr,     wb_pop_all(ev_st_q));
          load_ctr      <= add32_split(load_ctr,      wb_pop_all(ev_ld_q));
          rob_bad_ctr   <= add32_split(rob_bad_ctr,   wb_pop_all(ev_rbad_q));
          rob_ok_ctr    <= add32_split(rob_ok_ctr,    wb_pop_all(ev_rok_q));
        end
      end
    end else begin : g_ctr_direct
      always_ff @(posedge clk) begin
        if (rst) begin
          wr_ctr        <= 32'd0;
`ifdef MOSAIC_WB_MUTANT_WAKE_NO_WRITE
          wake_ctr      <= 32'd0;
`elsif MOSAIC_WB_MUTANT_WR_CTR_PUB
          wake_ctr      <= 32'd0;
`endif
          stale_ctr     <= 32'd0;
          dup_ctr       <= 32'd0;
          rob_stale_ctr <= 32'd0;
          rob_dup_ctr   <= 32'd0;
          collision_ctr <= 32'd0;
          drop_ctr      <= 32'd0;
          pub_ctr       <= 32'd0;
          wide_gen_ctr  <= 32'd0;
          store_ctr     <= 32'd0;
          load_ctr      <= 32'd0;
          rob_bad_ctr   <= 32'd0;
          rob_ok_ctr    <= 32'd0;
        end else begin
`ifdef MOSAIC_WB_MUTANT_WR_CTR_PUB
          // MUTANT: the "writes" counter counts every published destination instead
          // of every durable write, so a stale, duplicate or dead-identity
          // completion the register file refused still advances it.
          wr_ctr        <= wr_ctr        + {31'd0, publish && ren_offered}
                                         + {31'd0, publish1 && ren1_offered};
          wake_ctr      <= wake_ctr      + {31'd0, wu_valid}
                                         + {31'd0, wu1_valid};
          stale_ctr     <= stale_ctr     + {31'd0, publish && ren_offered && ren_wb_stale}
                                         + {31'd0, publish1 && ren1_offered && ren_wb1_stale};
          dup_ctr       <= dup_ctr       + {31'd0, publish && ren_offered && ren_wb_duplicate}
                                         + {31'd0, publish1 && ren1_offered && ren_wb1_duplicate};
          rob_stale_ctr <= rob_stale_ctr + {31'd0, publish && rob_cmp_stale}
                                         + {31'd0, publish1 && rob_cmp1_stale};
          rob_dup_ctr   <= rob_dup_ctr   + {31'd0, publish && rob_cmp_duplicate}
                                         + {31'd0, publish1 && rob_cmp1_duplicate};
          collision_ctr <= collision_ctr + {{(32-WBA_HIT_W){1'b0}}, extra_on_bank_c};
          drop_ctr      <= drop_ctr      + {31'd0, publish && ren_offered && !ren_wb_accepted}
                                         + {31'd0, publish1 && ren1_offered && !ren_wb1_accepted};
          pub_ctr       <= pub_ctr       + {31'd0, publish}
                                         + {31'd0, publish1};
          wide_gen_ctr  <= wide_gen_ctr  + {31'd0, publish && ren_offered && sel_gen[WBA_PGEN_W-1]}
                                         + {31'd0, publish1 && ren1_offered && sel1_gen[WBA_PGEN_W-1]};
          store_ctr     <= store_ctr     + {31'd0, publish && pub_ev.is_store}
                                         + {31'd0, publish1 && pub1_ev.is_store};
          load_ctr      <= load_ctr      + {31'd0, publish && pub_ev.is_load}
                                         + {31'd0, publish1 && pub1_ev.is_load};
          rob_bad_ctr   <= rob_bad_ctr   + {31'd0, publish && rob_cmp_bad_uop}
                                         + {31'd0, publish1 && rob_cmp1_bad_uop};
          rob_ok_ctr    <= rob_ok_ctr    + {31'd0, publish && rob_cmp_accepted}
                                         + {31'd0, publish1 && rob_cmp1_accepted};
`else
          begin
            logic [WBA_EWB_N-1:0] sx_stale, sx_dup, sx_rstale, sx_rdup, sx_drop;
            logic [WBA_EWB_N-1:0] sx_wgen, sx_st, sx_ld, sx_rbad, sx_rok;
            logic [WBA_INC_W-1:0] wr_inc, stale_inc, dup_inc, rstale_inc, rdup_inc;
            logic [WBA_INC_W-1:0] drop_inc, pub_inc, wgen_inc, st_inc, ld_inc, rbad_inc, rok_inc;
`ifdef MOSAIC_WB_MUTANT_WAKE_NO_WRITE
            logic [WBA_INC_W-1:0] wake_inc;
`endif
            sx_stale  = '0; sx_dup  = '0; sx_rstale = '0; sx_rdup = '0; sx_drop = '0;
            sx_wgen   = '0; sx_st   = '0; sx_ld     = '0; sx_rbad = '0; sx_rok  = '0;
            if (EXTRA_WB > 0) begin
              for (int k = 0; k < int'(EXTRA_WB); k++) begin
                sx_stale[k]  = publishx[k] && renx_offered[k] && ren_wbx_stale[k];
                sx_dup[k]    = publishx[k] && renx_offered[k] && ren_wbx_duplicate[k];
                sx_rstale[k] = publishx[k] && rob_cmpx_stale[k];
                sx_rdup[k]   = publishx[k] && rob_cmpx_duplicate[k];
                sx_drop[k]   = publishx[k] && renx_offered[k] && !ren_wbx_accepted[k];
                sx_wgen[k]   = publishx[k] && renx_offered[k] && selx_gen[k][WBA_PGEN_W-1];
                sx_st[k]     = publishx[k] && pubx_ev[k].is_store;
                sx_ld[k]     = publishx[k] && pubx_ev[k].is_load;
                sx_rbad[k]   = publishx[k] && rob_cmpx_bad_uop[k];
                sx_rok[k]    = publishx[k] && rob_cmpx_accepted[k];
              end
            end
            wr_inc     = wb_pop_slots(write_ok, write1_ok, writex_ok);
`ifdef MOSAIC_WB_MUTANT_WAKE_NO_WRITE
            wake_inc   = wb_pop_slots(wu_valid, wu1_valid, wux_valid);
`endif
            stale_inc  = wb_pop_slots(publish && ren_offered && ren_wb_stale,
                                      publish1 && ren1_offered && ren_wb1_stale, sx_stale);
            dup_inc    = wb_pop_slots(publish && ren_offered && ren_wb_duplicate,
                                      publish1 && ren1_offered && ren_wb1_duplicate, sx_dup);
            rstale_inc = wb_pop_slots(publish && rob_cmp_stale, publish1 && rob_cmp1_stale, sx_rstale);
            rdup_inc   = wb_pop_slots(publish && rob_cmp_duplicate, publish1 && rob_cmp1_duplicate, sx_rdup);
            drop_inc   = wb_pop_slots(publish && ren_offered && !ren_wb_accepted,
                                      publish1 && ren1_offered && !ren_wb1_accepted, sx_drop);
            pub_inc    = wb_pop_slots(publish, publish1, publishx);
            wgen_inc   = wb_pop_slots(publish && ren_offered && sel_gen[WBA_PGEN_W-1],
                                      publish1 && ren1_offered && sel1_gen[WBA_PGEN_W-1], sx_wgen);
            st_inc     = wb_pop_slots(publish && pub_ev.is_store, publish1 && pub1_ev.is_store, sx_st);
            ld_inc     = wb_pop_slots(publish && pub_ev.is_load, publish1 && pub1_ev.is_load, sx_ld);
            rbad_inc   = wb_pop_slots(publish && rob_cmp_bad_uop, publish1 && rob_cmp1_bad_uop, sx_rbad);
            rok_inc    = wb_pop_slots(publish && rob_cmp_accepted, publish1 && rob_cmp1_accepted, sx_rok);

            wr_ctr        <= add32_split(wr_ctr,        wr_inc);
`ifdef MOSAIC_WB_MUTANT_WAKE_NO_WRITE
            wake_ctr      <= add32_split(wake_ctr,      wake_inc);
`endif
            stale_ctr     <= add32_split(stale_ctr,     stale_inc);
            dup_ctr       <= add32_split(dup_ctr,       dup_inc);
            rob_stale_ctr <= add32_split(rob_stale_ctr, rstale_inc);
            rob_dup_ctr   <= add32_split(rob_dup_ctr,   rdup_inc);
            collision_ctr <= add32_split_hit(collision_ctr, extra_on_bank_c);
            drop_ctr      <= add32_split(drop_ctr,      drop_inc);
            pub_ctr       <= add32_split(pub_ctr,       pub_inc);
            wide_gen_ctr  <= add32_split(wide_gen_ctr,  wgen_inc);
            store_ctr     <= add32_split(store_ctr,     st_inc);
            load_ctr      <= add32_split(load_ctr,      ld_inc);
            rob_bad_ctr   <= add32_split(rob_bad_ctr,   rbad_inc);
            rob_ok_ctr    <= add32_split(rob_ok_ctr,    rok_inc);
          end
`endif
        end
      end
    end
  endgenerate

  assign o_wr_ctr        = wr_ctr;
`ifdef MOSAIC_WB_MUTANT_WAKE_NO_WRITE
  assign o_wake_ctr      = wake_ctr;
`elsif MOSAIC_WB_MUTANT_WR_CTR_PUB
  assign o_wake_ctr      = wake_ctr;
`else
  assign o_wake_ctr      = wr_ctr;
`endif
  assign o_stale_ctr     = stale_ctr;
  assign o_dup_ctr       = dup_ctr;
  assign o_rob_stale_ctr = rob_stale_ctr;
  assign o_rob_dup_ctr   = rob_dup_ctr;
  assign o_collision_ctr = collision_ctr;
  assign o_drop_ctr      = drop_ctr;
  assign o_pub_ctr       = pub_ctr;
  assign o_wide_gen_ctr  = wide_gen_ctr;

  assign o_store_ctr   = store_ctr;
  assign o_load_ctr    = load_ctr;
  assign o_rob_bad_ctr = rob_bad_ctr;
  assign o_rob_ok_ctr  = rob_ok_ctr;

  // A "publication" is a completion that became durable: the value reached the
  // register file and the wakeup carried it. A completion the register file did
  // not take is reported by `o_pub_ctr` (processed) minus `o_wr_ctr` (written).
  assign o_pub_valid = write_ok;
  assign o_pub_index = dst_ev0_c.id.rob_index;
  assign o_pub_gen   = dst_ev0_c.id.rob_gen;
  assign o_pub_value = dst_ev0_c.value;

  assign o_pub1_valid = write1_ok;
  assign o_pub1_index = dst_ev1_c.id.rob_index;
  assign o_pub1_gen   = dst_ev1_c.id.rob_gen;
  assign o_pub1_value = dst_ev1_c.value;

  // -------------------------------------------------------------- next state
  always_ff @(posedge clk) begin
    if (rst) begin
      pend_v        <= {WBA_PRODUCERS{1'b0}};
`ifndef SYNTHESIS
      stash_valid_q <= {WBA_ROB_N{1'b0}};
`endif
    end else begin
      // Publish frees the selected slots; a new completion takes a slot whose
      // `prod_ready` was high.
      for (int unsigned i = 0; i < WBA_PRODUCERS; i++) begin
        if (w_pend_taken_c[i]) begin
          pend_v[i] <= 1'b0;
        end
      end
`ifdef MOSAIC_WB_MUTANT_SAMEBANK_DROP
      // MUTANT: a pending completion that shares the selected completion's home
      // bank is discarded instead of being held for a later cycle. The producer
      // was told `prod_ready`, so the completion is silently lost -- the card's
      // "conflicting results are lost, not delayed" stated as a defect.
      for (int unsigned i = 0; i < WBA_PRODUCERS; i++) begin
        if (publish && pend_v[i] && (sel != WBA_SEL_W'(i))) begin
          if (tag_bank(pend_ev[i].dst.tag) == tag_bank(sel_tag)) begin
            pend_v[i] <= 1'b0;
          end
        end
      end
`endif
      // Decouple wide 104b pend_ev[i] write-enable from f_skip_mask_c[i]: whenever
      // f_skip_mask_c[i] is asserted, pend_v[i] is guaranteed 0 next cycle (dead).
      for (int unsigned i = 0; i < WBA_PRODUCERS; i++) begin
        if (prod_valid[i] && prod_ready[i]) begin
          pend_ev[i] <= prod_ev[i];
          if (!f_skip_mask_c[i]) begin
            pend_v[i] <= 1'b1;
          end
        end
      end

`ifndef SYNTHESIS
      if (write_ok && (pub_ev.id.uop_index == '0)) begin
        stash_valid_q[pub_ev.id.rob_index] <= 1'b1;
        stash_value_q[pub_ev.id.rob_index] <= pub_ev.value;
      end
      if (write1_ok && (pub1_ev.id.uop_index == '0)) begin
        stash_valid_q[pub1_ev.id.rob_index] <= 1'b1;
        stash_value_q[pub1_ev.id.rob_index] <= pub1_ev.value;
      end
      if (EXTRA_WB > 0) begin
        for (int k = 0; k < int'(EXTRA_WB); k++) begin
          if (writex_ok[k] && (pubx_ev[k].id.uop_index == '0)) begin
            stash_valid_q[pubx_ev[k].id.rob_index] <= 1'b1;
            stash_value_q[pubx_ev[k].id.rob_index] <= pubx_ev[k].value;
          end
        end
      end
`endif
    end
  end

  // Ready-table updates: under USE_BANK_ARB, tag t belongs strictly to bank
  // (t % WBA_BANKS), collapsing 6-port ready-table writes to 1 write port per tag!
  generate
    if (USE_BANK_ARB) begin : g_rt_bank_wr
      for (genvar t = 0; t < WBA_PRF_N; t++) begin : g_t
        localparam int unsigned RT_B = t % WBA_BANKS;
        localparam logic [WBA_TAG_W-1:0] RT_T = WBA_TAG_W'(t);
        logic rt_hit_c;
        if (WBA_BANKS_POW2 && (WBA_TAG_W > WBA_BANK_IDX_W)) begin : g_pow2_cmp
          assign rt_hit_c = bank_rt_en_c[RT_B] &&
                            (bank_wr_tag_c[RT_B][WBA_TAG_W-1:WBA_BANK_IDX_W] ==
                             RT_T[WBA_TAG_W-1:WBA_BANK_IDX_W]);
        end else begin : g_full_cmp
          assign rt_hit_c = bank_rt_en_c[RT_B] && (bank_wr_tag_c[RT_B] == RT_T);
        end
        always_ff @(posedge clk) begin
          if (rst) begin
            rt_valid[t] <= 1'b0;
          end else if (rt_hit_c) begin
            rt_valid[t] <= 1'b1;
            rt_gen[t]   <= bank_wr_gen_c[RT_B][WBA_IGEN_W-1:0];
          end
        end
      end
    end else begin : g_rt_legacy_wr
      always_ff @(posedge clk) begin
        if (rst) begin
          rt_valid <= {WBA_PRF_N{1'b0}};
        end else begin
          if (write_ok) begin
            rt_valid[sel_tag] <= 1'b1;
            rt_gen[sel_tag]   <= sel_gen[WBA_IGEN_W-1:0];
          end
          if (write1_ok) begin
            rt_valid[sel1_tag] <= 1'b1;
            rt_gen[sel1_tag]   <= sel1_gen[WBA_IGEN_W-1:0];
          end
          if (EXTRA_WB > 0) begin
            for (int k = 0; k < int'(EXTRA_WB); k++) begin
              if (writex_ok[k]) begin
                rt_valid[selx_tag[k]] <= 1'b1;
                rt_gen[selx_tag[k]]   <= selx_gen[k][WBA_IGEN_W-1:0];
              end
            end
          end
        end
      end
    end
  endgenerate

endmodule : mosaic_wb_arbiter

`default_nettype wire
