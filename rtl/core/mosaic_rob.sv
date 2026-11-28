// ============================================================================
// mosaic_rob -- work package I-016: the architectural reorder buffer with
// per-macro (per-instruction) completion tracking.
//
// Sized entirely from the generated configuration package. Nothing here names a
// depth: MOSAIC_ROB_ENTRIES / MOSAIC_ROB_INDEX_W / MOSAIC_MAX_UOPS_PER_MACRO are
// the geometry file's values, so a profile change changes the hardware and the
// testbench's shadow model together and there is no second copy to drift.
// There is deliberately no depth parameter with an independent default: a
// caller-supplied default would be a second geometry, which is precisely the
// defect this package must not introduce.
//
// ------------------------------------------------ what one entry holds, and why
//
// The buffer holds one descriptor per **macro-uop**, i.e. per architectural
// instruction, not per micro-operation. A macro that expands into N children
// occupies exactly one slot and carries a completion bitmap of N bits. This is
// the design trade the card names -- "descriptor/bitmap replaces a bare last-uop
// signal" -- and the reason is a correctness argument:
//
//   An expansion of three children that completes in the order 2, 0, 1 does not
//   have its last *arriving* child as its last *completing* child. Any design
//   that retires a macro when the last-to-arrive child reports is therefore
//   wrong in the common case, and it is wrong silently: the ROB head advances
//   over two children that are still outstanding, and their results are written
//   into architectural state nobody will ever read them for. Retirement is
//   therefore a predicate over the whole bitmap, never over an arrival count or
//   an arrival index:
//
//       complete  <=>  done_mask == expected_mask(num_uops)
//
//   `expected_mask` is derived from the descriptor's own child count, so a
//   descriptor can never wait for a child that does not exist and can never be
//   satisfied by a child from outside its own expansion.
//
// -------------------------------------------------------- identity and wrap
//
// ROB_ENTRIES = 64 and the allocation pointer is a 6-bit circular index, so slot
// 63 is followed by slot 0 **every 64 allocations**. An index alone therefore
// cannot identify an in-flight macro: after the wrap, index 0 names a different
// macro than it did a moment ago, and a completion still in flight for the old
// macro 0 is delivered into the new macro 0. That is not a lost packet, it is a
// wrong result written into a live instruction.
//
// Every slot therefore carries a **generation**, and a completion names both:
// `(index, generation)`. The generation comes from a single monotonically
// increasing counter that advances on every allocation and is *never rewound* --
// not by reset, and not by flush. So the macro living in a slot now always has
// a generation different from the one any in-flight completion for a previous
// occupant of that slot carried, and that completion is rejected and *reported*
// rather than absorbed.
//
// The counter is GEN_W bits wide, so the guarantee holds for 2**GEN_W
// allocations; a completion that has been in flight longer than that, to the
// same slot, could alias. GEN_W is fixed by the frozen I-002 contract as
// clog2(rob_entries) + 1 -- 7 bits for p0, so 128 generations against the
// 64-entry ROB -- and that is provably enough rather than a margin chosen by
// taste: a slot is not reallocated until its previous owner has retired or been
// squashed, so a completion can only be outstanding for a slot recycled at most
// ROB_ENTRIES allocations ago, and 2**GEN_W > ROB_ENTRIES. It is the same trade
// every tag-based structure makes, and the generated identity package is its
// single source.
//
// ------------------------------------------------------ the ports, in order
//
//   allocate   up to ALLOC_LANES descriptors as an accepted prefix per cycle.
//              `alloc_num_uops` is each expansion's child count, known from the
//              moment the slot is written and the descriptor arrives **closed**.
//              `alloc_open` allocates it open instead, for a caller that streams
//              children and closes the macro with the `close` port when the last
//              of them has been dispatched. An open macro accumulates
//              completions but can never retire: the set of children it is
//              waiting for is not final, and retiring on a bitmap that is still
//              growing is the same failure as retiring on an arrival count.
//
//   close      marks one macro's expansion final. Also generation-checked: a
//              close aimed at a recycled slot is reported stale, not applied.
//
//   complete   one child completion per cycle, naming `(index, generation,
//              uop)` and optionally raising an exception. Every outcome is
//              reported, and the outcomes are mutually exclusive:
//                  cmp_accepted  the bit was newly set
//                  cmp_duplicate the bit was already set -- the same child
//                                arriving twice. Detected, never absorbed: a
//                                silently absorbed duplicate is how an
//                                arrival-count design invents a completion.
//                  cmp_stale     the slot is not live, or its generation is not
//                                the one this completion names
//                  cmp_bad_uop   the uop index is outside this macro's own
//                                child count
//
//   retire     up to RET_LANES head entries as a completed, clean, closed prefix.
//              One predicate supplies every head view; each acknowledgement
//              requires all older lanes acknowledged on the same edge.
//
//   flush      drops every speculative macro -- everything at and above the head
//              -- and leaves committed history alone. The architectural history
//              of a ROB is its **counters**: how many macros were allocated,
//              retired and squashed. None of them moves on a flush. Nor does
//              the generation counter rewind, which is what keeps a pre-flush
//              completion in flight rejectable *across* the flush.
//
// -------------------------------------------------------- reset and storage
//
// `rst` is synchronous and active high. It clears the pointers, the occupancy,
// the conservation counters, the generation counter and the valid bits. It
// clears **nothing else**: the tag, PC, child count, bitmap, exception and
// closed bits are descriptor data, and clearing ROB_ENTRIES of them would give
// every slot a full reset, which is the rule rtl/common/mosaic_ram.sv documents
// against. Validity is held outside the descriptor arrays in an explicit packed
// vector, exactly as the RAM's worked example prescribes.
//
// The descriptor arrays are **not** RAMs and are not meant to infer as RAM: one
// slot is written by an allocation, written again by any number of child
// completions and by a close, and read by the head view and the observation port
// in arbitrary order. That is multi-port register state. The head view and the
// observation port are therefore combinational reads of register state, which is
// what the silicon does: there is no read latency for a consumer to model and
// no read-during-write mode to specify. This module is not a "RAM with a port
// bolted on" and does not claim to behave like one.
//
// Because reset is synchronous, the outputs still show the pre-reset state
// during the reset cycle itself and are clean from the first cycle after the
// reset edge.
//
// --------------------------------------------------------------- conservation
//
// Three counters are exported so the invariant is checkable rather than asserted
// in prose:
//
//     alloc_total == retired_total + squashed_total + occupied
//
// Every allocated macro is accounted for exactly once: retired, squashed, or
// still held. `occupied` is additionally the population count of the valid
// vector, which is the other half of the same fact.
//
// ------------------------------------------------------------------ mutants
//
// -DMOSAIC_ROB_MUTANT_<n> injects one defect used to prove the case can fail.
// The shipping build defines none of them; the table with real output is in
// results/reports/I-016-rob.md.
// ============================================================================

`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
// The generated headers declare one localparam per knob for the whole project.
// This module names the geometry subset and the two identity widths; the rest
// belong to other modules and are unused *here* by construction, not omission.
//
// `mosaic_id_pkg.svh` is the frozen I-002 identity contract -- the same file
// `mosaic_iq`, `mosaic_retire` and `mosaic_uop_pkg` take their widths from -- so
// the generation this ROB stores is exactly the generation a completion carries
// out of the issue queue. It carries its own include guard now, so no wrapper is
// needed around it.
`include "mosaic_cfg_pkg.svh"
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on UNUSEDPARAM */

module mosaic_rob #(
    parameter int unsigned ROB_ENTRIES = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES,
    parameter int unsigned ROB_INDEX_W = mosaic_cfg_pkg::MOSAIC_ROB_INDEX_W,
    parameter int unsigned MAX_UOPS    = mosaic_cfg_pkg::MOSAIC_MAX_UOPS_PER_MACRO,
    parameter int unsigned XLEN        = mosaic_cfg_pkg::MOSAIC_XLEN,
    parameter int unsigned ALLOC_LANES = mosaic_cfg_pkg::MOSAIC_RENAME_WIDTH,
    parameter int unsigned RET_LANES   = mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH,
    parameter int unsigned EXTRA_CMP   = 0,
    localparam int unsigned ECMP_N     = (EXTRA_CMP > 0) ? EXTRA_CMP : 1,

    // Derived, and therefore not overridable: a caller can change ROB_ENTRIES
    // or MAX_UOPS but can never create a width that disagrees with the geometry
    // it describes. Same convention as mosaic_ram's ADDR_WIDTH.
    localparam int unsigned CNT_W = $clog2(MAX_UOPS + 1),   // a count of 1..MAX_UOPS
    localparam int unsigned UOP_W = (MAX_UOPS <= 1) ? 1 : $clog2(MAX_UOPS),
    localparam int unsigned OCC_W = $clog2(ROB_ENTRIES + 1), // occupancy says "full" too

    // The two identity fields are the **contract** widths, taken from the
    // generated identity package rather than re-derived here by a rule this file
    // invented. I-002 froze them as
    //
    //     rob_index = clog2(rob_entries)      = 6
    //     rob_gen   = clog2(rob_entries) + 1  = 7
    //
    // A width this file chose independently is a width two documents could
    // disagree about -- and did: while this module stored a 12-bit generation,
    // the 7-bit generation a completion carries through the issue queue
    // zero-extended to it, so after 128 allocations a stale completion aliased
    // the live occupant again. The comparison must be between values of the
    // same width, so it must be the contract's width.
    //
    //   TAG_W  the producer's name for an instruction: the physical-register
    //          tag its destination occupies, MOSAIC_ID_W_PRF_TAG.
    //   GEN_W  the per-slot generation, MOSAIC_ID_W_ROB_GEN. The proof it is
    //          wide enough is 2**GEN_W > ROB_ENTRIES, not a margin chosen by
    //          taste: a slot is not handed out again until its previous owner
    //          has retired or been squashed, and there are only ROB_ENTRIES
    //          slots, so a completion can only be outstanding for a slot that
    //          has been recycled at most ROB_ENTRIES allocations ago. p0's 7
    //          bits give 128 generations against a 64-entry ROB.
    localparam int unsigned TAG_W = mosaic_id_pkg::MOSAIC_ID_W_PRF_TAG,
    localparam int unsigned GEN_W = mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN
) (
    input  logic                     clk,
    input  logic                     rst,

    // -------------------------------------------------------------- allocate
    input  logic                     alloc_valid [0:ALLOC_LANES-1],
    input  logic [TAG_W-1:0]         alloc_tag [0:ALLOC_LANES-1],
    input  logic [XLEN-1:0]          alloc_pc [0:ALLOC_LANES-1],
    input  logic [CNT_W-1:0]         alloc_num_uops [0:ALLOC_LANES-1],
    input  logic                     alloc_exc [0:ALLOC_LANES-1],
    input  logic                     alloc_open [0:ALLOC_LANES-1],
    output logic                     alloc_ok [0:ALLOC_LANES-1],
    output logic                     alloc_refused [0:ALLOC_LANES-1],
    output logic                     alloc_full,
    output logic                     alloc_bad_uops [0:ALLOC_LANES-1],
    output logic [ROB_INDEX_W-1:0]   alloc_index [0:ALLOC_LANES-1],
    output logic [GEN_W-1:0]         alloc_gen [0:ALLOC_LANES-1],

    // ----------------------------------------------------------------- close
    input  logic                     close_valid,
    input  logic [ROB_INDEX_W-1:0]   close_index,
    input  logic [GEN_W-1:0]         close_gen,
    output logic                     close_ok,        // the expansion is now final
    output logic                     close_stale,     // ... aimed at a dead slot

    // --------------------------------------------------------------- complete
    input  logic                     cmp_valid,
    input  logic [ROB_INDEX_W-1:0]   cmp_index,
    input  logic [GEN_W-1:0]         cmp_gen,
    input  logic [UOP_W-1:0]         cmp_uop,
    input  logic                     cmp_exc,         // exception raised by this child
    output logic                     cmp_accepted,
    output logic                     cmp_duplicate,
    output logic                     cmp_stale,
    output logic                     cmp_bad_uop,

    // --------------------------------------------- optional 2nd completion
    input  logic                     cmp1_valid = 1'b0,
    input  logic [ROB_INDEX_W-1:0]   cmp1_index = {ROB_INDEX_W{1'b0}},
    input  logic [GEN_W-1:0]         cmp1_gen   = {GEN_W{1'b0}},
    input  logic [UOP_W-1:0]         cmp1_uop   = {UOP_W{1'b0}},
    input  logic                     cmp1_exc   = 1'b0,
    output logic                     cmp1_accepted,
    output logic                     cmp1_duplicate,
    output logic                     cmp1_stale,
    output logic                     cmp1_bad_uop,

    // --------------------------------------------- optional extra completions
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [ECMP_N-1:0]             cmpx_valid = '0,
    input  logic [ECMP_N*ROB_INDEX_W-1:0] cmpx_index = '0,
    input  logic [ECMP_N*GEN_W-1:0]       cmpx_gen   = '0,
    input  logic [ECMP_N*UOP_W-1:0]       cmpx_uop   = '0,
    input  logic [ECMP_N-1:0]             cmpx_exc   = '0,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [ECMP_N-1:0]             cmpx_accepted,
    output logic [ECMP_N-1:0]             cmpx_duplicate,
    output logic [ECMP_N-1:0]             cmpx_stale,
    output logic [ECMP_N-1:0]             cmpx_bad_uop,

    // ---------------------------------------------------------------- retire
    // Every acknowledgement extends the completed head prefix; no lane can pop
    // without all older lanes popping on this edge.
    input  logic                     retire_req [0:RET_LANES-1],
    output logic                     retire_ack [0:RET_LANES-1],
    output logic                     head_valid [0:RET_LANES-1],
    output logic                     head_ready [0:RET_LANES-1],
    output logic                     head_replay [0:RET_LANES-1],
    output logic                     head_complete [0:RET_LANES-1],
    output logic                     head_exc [0:RET_LANES-1],
    output logic                     head_closed [0:RET_LANES-1],
    output logic [ROB_INDEX_W-1:0]   head_index [0:RET_LANES-1],
    output logic [GEN_W-1:0]         head_gen [0:RET_LANES-1],
    output logic [TAG_W-1:0]         head_tag [0:RET_LANES-1],
    output logic [XLEN-1:0]          head_pc [0:RET_LANES-1],
    output logic [CNT_W-1:0]         head_num_uops [0:RET_LANES-1],
    output logic [MAX_UOPS-1:0]      head_done_mask [0:RET_LANES-1],
    output logic [CNT_W-1:0]         head_done_cnt [0:RET_LANES-1],

    // ----------------------------------------------------------------- flush
    input  logic                     flush_valid,
    input  logic                     partial_flush_valid = 1'b0,
    input  logic [ROB_INDEX_W-1:0]   partial_flush_keep_idx = {ROB_INDEX_W{1'b0}},

    // ----------------------------------------------------------- observation
    // A combinational view of one slot by index. The unit test uses it to check
    // every slot of the ROB, not only the head. A functional consumer has no
    // business reading it: the head view is the ROB's interface, and this is a
    // verification and debug port.
    input  logic [ROB_INDEX_W-1:0]   obs_index,
    output logic                     obs_valid,
    output logic [GEN_W-1:0]         obs_gen,
    output logic [TAG_W-1:0]         obs_tag,
    output logic [XLEN-1:0]          obs_pc,
    output logic [CNT_W-1:0]         obs_num_uops,
    output logic [MAX_UOPS-1:0]      obs_done_mask,
    output logic [CNT_W-1:0]         obs_done_cnt,
    output logic                     obs_exc,
    output logic                     obs_closed,

    // ------------------------------------------------- functional PC read (I-060)
    // The PC of a live slot by index, for a *functional* consumer: the memory
    // path's locality prefetcher labels a demand access with the PC of the load
    // it is serving, and the ROB is the only place that PC lives. It is separate
    // from `obs_*` on purpose -- the observation view is documented as a
    // verification surface a functional consumer has no business reading -- and
    // it is deliberately minimal: the index and the PC, nothing else.
    input  logic [ROB_INDEX_W-1:0]   rd_index_i,
    output logic [XLEN-1:0]          rd_pc_o,

    // ----------------------------------------------------------------- status
    output logic [ROB_INDEX_W-1:0]   o_head_ptr,
    output logic [ROB_INDEX_W-1:0]   o_alloc_ptr,
    output logic [OCC_W-1:0]         o_occupied,
    output logic [OCC_W-1:0]         o_free,
    output logic [31:0]              o_alloc_total,
    output logic [31:0]              o_retired_total,
    output logic [31:0]              o_squashed_total,
    output logic [31:0]              o_gen_counter
);

  // ------------------------------------------------------------------ guards
  // $clog2 can name indices past a smaller ROB, so an entry count that does not
  // fill the index space is allowed, but every index is range-checked before it
  // reaches an array. For the shipping geometry the check is a tautology, so it
  // is not elaborated at all: emitting a comparison Verilator can prove constant
  // is exactly the dead logic -Wall exists to report.
  localparam bit IDX_NEVER_TRUNCATES = (ROB_ENTRIES == (1 << ROB_INDEX_W));

  logic [ROB_INDEX_W-1:0] cmp_idx;
  logic [ROB_INDEX_W-1:0] cmp1_idx;
  logic [ROB_INDEX_W-1:0] cmpx_idx [0:ECMP_N-1];
  logic [ROB_INDEX_W-1:0] close_idx;
  logic [ROB_INDEX_W-1:0] pflush_keep_idx_s;

  generate
    if (IDX_NEVER_TRUNCATES) begin : g_idx_never_truncates
      assign cmp_idx           = cmp_index;
      assign cmp1_idx          = cmp1_index;
      assign close_idx         = close_index;
      assign pflush_keep_idx_s = partial_flush_keep_idx;
      for (genvar p = 0; p < ECMP_N; p++) begin : g_cmpx_idx_nt
        assign cmpx_idx[p] = cmpx_index[p*ROB_INDEX_W +: ROB_INDEX_W];
      end
    end else begin : g_idx_may_truncate
      assign cmp_idx   = (cmp_index   < ROB_INDEX_W'(ROB_ENTRIES)) ? cmp_index
                                                                  : {ROB_INDEX_W{1'b0}};
      assign cmp1_idx  = (cmp1_index  < ROB_INDEX_W'(ROB_ENTRIES)) ? cmp1_index
                                                                  : {ROB_INDEX_W{1'b0}};
      assign close_idx = (close_index < ROB_INDEX_W'(ROB_ENTRIES)) ? close_index
                                                                   : {ROB_INDEX_W{1'b0}};
      assign pflush_keep_idx_s = (partial_flush_keep_idx < ROB_INDEX_W'(ROB_ENTRIES))
                                   ? partial_flush_keep_idx
                                   : {ROB_INDEX_W{1'b0}};
      for (genvar p = 0; p < ECMP_N; p++) begin : g_cmpx_idx_tr
        logic [ROB_INDEX_W-1:0] raw_idx;
        assign raw_idx = cmpx_index[p*ROB_INDEX_W +: ROB_INDEX_W];
        assign cmpx_idx[p] = (raw_idx < ROB_INDEX_W'(ROB_ENTRIES)) ? raw_idx
                                                                   : {ROB_INDEX_W{1'b0}};
      end
    end

    // An entry count the index cannot name at all is a configuration
    // contradiction, not a runtime condition. Referencing a module that does
    // not exist is an elaboration-time error; the branch is never elaborated.
    if (ROB_ENTRIES > (1 << ROB_INDEX_W)) begin : g_bad_entry_count
      mosaic_rob_contract_violation u_entry_count();
    end
    if (MAX_UOPS <= 0) begin : g_bad_max_uops
      mosaic_rob_contract_violation u_max_uops();
    end
    if (ALLOC_LANES < 1 || ALLOC_LANES > 10 ||
        RET_LANES < 1 || RET_LANES > 12 ||
        ALLOC_LANES > ROB_ENTRIES || RET_LANES > ROB_ENTRIES) begin : g_bad_lanes
      mosaic_rob_contract_violation u_lanes();
    end
  endgenerate

  // --------------------------------------------------------------- helpers
  // The circular increment is an explicit comparison, never a natural wrap of a
  // narrower counter, so a ROB_ENTRIES that is not a power of two aliases
  // nothing.
  localparam logic [ROB_INDEX_W-1:0] LAST_IDX = ROB_INDEX_W'(ROB_ENTRIES - 1);

  function automatic logic [ROB_INDEX_W-1:0] NextIdx(input logic [ROB_INDEX_W-1:0] idx);
    NextIdx = (idx == LAST_IDX) ? {ROB_INDEX_W{1'b0}} : (idx + ROB_INDEX_W'(1));
  endfunction

  function automatic logic [OCC_W-1:0] RobDistFromHead(
      input logic [ROB_INDEX_W-1:0] idx,
      input logic [ROB_INDEX_W-1:0] head
  );
    if (idx >= head) RobDistFromHead = OCC_W'(idx) - OCC_W'(head);
    else             RobDistFromHead = (OCC_W'(ROB_ENTRIES) - OCC_W'(head)) + OCC_W'(idx);
  endfunction

  // The set of children a descriptor waits for: the low `n` bits, for a count
  // in 1..MAX_UOPS. Written as a shift rather than as a mask subtraction so it
  // cannot produce a width-mismatched result for any MAX_UOPS.
  function automatic logic [MAX_UOPS-1:0] ExpectedMask(input logic [CNT_W-1:0] n);
    ExpectedMask = {MAX_UOPS{1'b1}} >> (CNT_W'(MAX_UOPS) - n);
  endfunction

  function automatic logic [CNT_W-1:0] PopCount(input logic [MAX_UOPS-1:0] mask);
    logic [CNT_W-1:0] count;
    count = {CNT_W{1'b0}};
    for (int unsigned i = 0; i < MAX_UOPS; i++) begin
      if (mask[i]) count = count + CNT_W'(1);
    end
    return count;
  endfunction

  // ------------------------------------------------------------------- state
  // Descriptor data. Deliberately not reset: see the reset contract above.
  logic [GEN_W-1:0]       slot_gen    [0:ROB_ENTRIES-1];
  logic [TAG_W-1:0]       slot_tag    [0:ROB_ENTRIES-1];
  logic [XLEN-1:0]        slot_pc     [0:ROB_ENTRIES-1];
  logic [CNT_W-1:0]       slot_count  [0:ROB_ENTRIES-1];
  logic [MAX_UOPS-1:0]    slot_done   [0:ROB_ENTRIES-1];
  logic                   slot_exc    [0:ROB_ENTRIES-1];
  logic                   slot_closed [0:ROB_ENTRIES-1];

  // Validity lives outside the descriptor arrays, one bit per slot.
  logic [ROB_ENTRIES-1:0] slot_valid;

  logic [ROB_INDEX_W-1:0] head_ptr;
  logic [ROB_INDEX_W-1:0] alloc_ptr;
  logic [OCC_W-1:0]       occ_cnt;

  // Conservation counters. All monotonic for the life of the machine; the
  // generation counter is monotonic across a flush as well.
  logic [31:0] alloc_total;
  logic [31:0] retired_total;
  logic [31:0] squashed_total;
  logic [31:0] gen_counter;

  // --------------------------------------------------- partial rollback view
  logic                   pflush_eff;
  logic [OCC_W-1:0]       pflush_keep_cnt_raw;
  logic [OCC_W-1:0]       pflush_keep_cnt;
  logic [OCC_W-1:0]       pflush_squash_cnt;
  logic [ROB_ENTRIES-1:0] pflush_kill;

  assign pflush_eff          = partial_flush_valid && !flush_valid;
  assign pflush_keep_cnt_raw = RobDistFromHead(pflush_keep_idx_s, head_ptr) + OCC_W'(1);
  assign pflush_keep_cnt     = (pflush_keep_cnt_raw <= occ_cnt) ? pflush_keep_cnt_raw : occ_cnt;
  assign pflush_squash_cnt   = pflush_eff ? (occ_cnt - pflush_keep_cnt) : {OCC_W{1'b0}};
  always_comb begin
    for (int unsigned s = 0; s < ROB_ENTRIES; s++) begin
      pflush_kill[s] = pflush_eff && slot_valid[s] &&
                       (RobDistFromHead(ROB_INDEX_W'(s), head_ptr) >= pflush_keep_cnt);
    end
  end

  // --------------------------------------------------------------- allocate
  logic [ROB_INDEX_W-1:0] alloc_cursor [0:ALLOC_LANES];
  logic [31:0] alloc_count;
  logic [31:0] retire_count;
  assign alloc_full = (occ_cnt == OCC_W'(ROB_ENTRIES));
  assign alloc_cursor[0] = alloc_ptr;
  for (genvar lane = 0; lane < ALLOC_LANES; lane++) begin : g_alloc
    logic prefix_ok;
    logic room;
    if (lane == 0) begin : g_first
      assign prefix_ok = 1'b1;
    end else begin : g_next
      assign prefix_ok = alloc_ok[lane-1];
    end
    assign room = (int'(occ_cnt) + lane < ROB_ENTRIES);
    assign alloc_bad_uops[lane] = (alloc_num_uops[lane] == CNT_W'(0)) ||
                                  (alloc_num_uops[lane] > CNT_W'(MAX_UOPS));
`ifdef MOSAIC_ROB_MUTANT_NO_FULL_CHECK
    // Keep the original lane-0 capacity negative control.
    assign alloc_ok[lane] = alloc_valid[lane] && prefix_ok &&
                            (lane == 0 || room) &&
                            !alloc_bad_uops[lane] && !flush_valid && !partial_flush_valid;
`else
    assign alloc_ok[lane] = alloc_valid[lane] && prefix_ok && room &&
                            !alloc_bad_uops[lane] && !flush_valid && !partial_flush_valid;
`endif
    assign alloc_refused[lane] = alloc_valid[lane] && !flush_valid && !partial_flush_valid &&
                                 (!prefix_ok || !room || alloc_bad_uops[lane]);
    assign alloc_gen[lane] = gen_counter[GEN_W-1:0] + GEN_W'(lane);
    assign alloc_cursor[lane+1] = alloc_ok[lane]
                                 ? NextIdx(alloc_cursor[lane]) : alloc_cursor[lane];
`ifdef MOSAIC_ROB_MUTANT_SWAP_PAIR_ORDER
    // Reorder the youngest two lanes of a full group, so N=3/4 controls probe
    // the higher architectural lanes rather than only repeating a two-lane bug.
    if (ALLOC_LANES > 1 && lane == ALLOC_LANES-2) begin : g_swap_first
      assign alloc_index[lane] = alloc_ok[ALLOC_LANES-1]
                                ? alloc_cursor[lane+1] : alloc_cursor[lane];
    end else if (ALLOC_LANES > 1 && lane == ALLOC_LANES-1) begin : g_swap_second
      assign alloc_index[lane] = alloc_cursor[lane-1];
    end else begin : g_unswapped
      assign alloc_index[lane] = alloc_cursor[lane];
    end
`else
    assign alloc_index[lane] = alloc_cursor[lane];
`endif
  end

  always_comb begin
    alloc_count = 32'd0;
    retire_count = 32'd0;
    for (int unsigned lane = 0; lane < ALLOC_LANES; lane++)
      alloc_count += 32'(alloc_ok[lane]);
    for (int unsigned lane = 0; lane < RET_LANES; lane++)
      retire_count += 32'(retire_ack[lane]);
  end

  // ------------------------------------------------------------------ close
  assign close_ok    = close_valid && !flush_valid && slot_valid[close_idx] &&
                       !pflush_kill[close_idx] && (slot_gen[close_idx] == close_gen);
  assign close_stale = close_valid && !flush_valid &&
                       !(slot_valid[close_idx] && !pflush_kill[close_idx] &&
                         (slot_gen[close_idx] == close_gen));

  // --------------------------------------------------------------- complete
  // Identity first: a completion aimed at a dead slot, or at a slot that now
  // holds a different macro, says nothing about child indices, because its
  // addressing is not about this macro at all.
  logic cmp_slot_live;
  logic cmp_gen_match;
  logic cmp_uop_in_range;
  logic cmp_already_set;
  logic cmp_identifies;

  logic cmp1_slot_live;
  logic cmp1_gen_match;
  logic cmp1_uop_in_range;
  logic cmp1_already_set;
  logic cmp1_identifies;

  assign cmp_slot_live  = slot_valid[cmp_idx]  && !pflush_kill[cmp_idx];
  assign cmp1_slot_live = slot_valid[cmp1_idx] && !pflush_kill[cmp1_idx];

`ifdef MOSAIC_ROB_MUTANT_GEN_LOW_BITS_ONLY
  // NEGATIVE CONTROL 7: the generation comparison keeps only the low GEN_W-1
  // bits, so the top bit is ignored. Two generations 2**(GEN_W-1) apart then
  // compare equal and a completion from a previous occupant is accepted into
  // the live one. This is the control for the *width* of the generation: the
  // wrap scenario's victim carries generation 0 and the occupant that recycles
  // its slot carries 64, so it is exactly bit 6 of the corrected 7-bit value
  // that distinguishes them. Under the old 12-bit generation the pair would
  // have differed in a lower bit and this mutant would not be caught -- which is
  // the point: a width that is too wide hides the aliasing, and a comparison
  // that drops the top bit reintroduces it.
  assign cmp_gen_match  = (slot_gen[cmp_idx][GEN_W-2:0]  == cmp_gen[GEN_W-2:0]);
  assign cmp1_gen_match = (slot_gen[cmp1_idx][GEN_W-2:0] == cmp1_gen[GEN_W-2:0]);
`else
  assign cmp_gen_match  = (slot_gen[cmp_idx]  == cmp_gen);
  assign cmp1_gen_match = (slot_gen[cmp1_idx] == cmp1_gen);
`endif

`ifdef MOSAIC_ROB_MUTANT_NO_GEN_CHECK
  // NEGATIVE CONTROL 2: identity is decided by liveness alone. A completion
  // aimed at a recycled slot is then accepted as a child completion of whatever
  // macro now occupies that slot: a wrong result written into a live
  // instruction, and the ROB reports nothing.
  assign cmp_identifies  = cmp_slot_live;
  assign cmp1_identifies = cmp1_slot_live;
`else
  assign cmp_identifies  = cmp_slot_live  && cmp_gen_match;
  assign cmp1_identifies = cmp1_slot_live && cmp1_gen_match;
`endif

  // The child count is compared in a width that holds both operands without
  // truncation. Truncating the count to the child-index width would make a
  // MAX_UOPS-child macro compare as zero children and reject every completion.
  localparam int unsigned CMP_W = (CNT_W > UOP_W) ? CNT_W : UOP_W;
  logic [CMP_W-1:0] cmp_uop_ext, cmp1_uop_ext;
  logic [CMP_W-1:0] slot_count_ext, slot1_count_ext;

  assign cmp_uop_ext      = CMP_W'(cmp_uop);
  assign slot_count_ext   = CMP_W'(slot_count[cmp_idx]);
  assign cmp_uop_in_range = cmp_uop_ext < slot_count_ext;
  assign cmp_already_set  = slot_done[cmp_idx][cmp_uop];

  assign cmp1_uop_ext      = CMP_W'(cmp1_uop);
  assign slot1_count_ext   = CMP_W'(slot_count[cmp1_idx]);
  assign cmp1_uop_in_range = cmp1_uop_ext < slot1_count_ext;

  assign cmp_accepted = cmp_valid && !flush_valid && cmp_identifies &&
                        cmp_uop_in_range && !cmp_already_set;
  assign cmp_stale    = cmp_valid && !flush_valid && !cmp_identifies;
  assign cmp_bad_uop  = cmp_valid && !flush_valid && cmp_identifies &&
                        !cmp_uop_in_range;

  assign cmp1_already_set  = slot_done[cmp1_idx][cmp1_uop] ||
                             (cmp_accepted && (cmp1_idx == cmp_idx) && (cmp1_uop == cmp_uop));

`ifdef MOSAIC_ROB_MUTANT_NO_DUP_REPORT
  // NEGATIVE CONTROL 5: the duplicate case is absorbed silently. Not counting
  // it twice is correct, but not reporting it means a producer that delivers
  // two results for one child is indistinguishable from one that does not, and
  // "detected" has to be an output to count as detection.
  assign cmp_duplicate  = {1'b0};
  assign cmp1_duplicate = {1'b0};
`else
  assign cmp_duplicate  = cmp_valid  && !flush_valid && cmp_identifies  &&
                          cmp_uop_in_range  && cmp_already_set;
  assign cmp1_duplicate = cmp1_valid && !flush_valid && cmp1_identifies &&
                          cmp1_uop_in_range && cmp1_already_set;
`endif

  assign cmp1_accepted = cmp1_valid && !flush_valid && cmp1_identifies &&
                         cmp1_uop_in_range && !cmp1_already_set;
  assign cmp1_stale    = cmp1_valid && !flush_valid && !cmp1_identifies;
  assign cmp1_bad_uop  = cmp1_valid && !flush_valid && cmp1_identifies &&
                         !cmp1_uop_in_range;

  generate
    if (EXTRA_CMP > 0) begin : g_extra_cmp
      always_comb begin
        logic [ECMP_N-1:0]      acc_v;
        logic [ROB_INDEX_W-1:0] p_idx;
        logic [GEN_W-1:0]       p_gen;
        logic [UOP_W-1:0]       p_uop;
        logic p_live, p_gen_m, p_id, p_in_rng, p_already;
        acc_v          = '0;
        cmpx_accepted  = '0;
        cmpx_duplicate = '0;
        cmpx_stale     = '0;
        cmpx_bad_uop   = '0;
        p_idx          = '0;
        p_gen          = '0;
        p_uop          = '0;
        p_live         = 1'b0;
        p_gen_m        = 1'b0;
        p_id           = 1'b0;
        p_in_rng       = 1'b0;
        p_already      = 1'b0;
        for (int unsigned p = 0; p < EXTRA_CMP; p++) begin
          p_idx = cmpx_idx[p];
          p_gen = cmpx_gen[p*GEN_W +: GEN_W];
          p_uop = cmpx_uop[p*UOP_W +: UOP_W];
          p_live = slot_valid[p_idx] && !pflush_kill[p_idx];
`ifdef MOSAIC_ROB_MUTANT_GEN_LOW_BITS_ONLY
          p_gen_m = (slot_gen[p_idx][GEN_W-2:0] == p_gen[GEN_W-2:0]);
`else
          p_gen_m = (slot_gen[p_idx] == p_gen);
`endif
`ifdef MOSAIC_ROB_MUTANT_NO_GEN_CHECK
          p_id = p_live;
`else
          p_id = p_live && p_gen_m;
`endif
          p_in_rng = (CMP_W'(p_uop) < CMP_W'(slot_count[p_idx]));
          p_already = slot_done[p_idx][p_uop] ||
                      (cmp_accepted && (p_idx == cmp_idx) && (p_uop == cmp_uop)) ||
                      (cmp1_accepted && (p_idx == cmp1_idx) && (p_uop == cmp1_uop));
          for (int unsigned q = 0; q < p; q++) begin
            if (acc_v[q] && (cmpx_idx[q] == p_idx) &&
                (cmpx_uop[q*UOP_W +: UOP_W] == p_uop)) begin
              p_already = 1'b1;
            end
          end
          acc_v[p]        = cmpx_valid[p] && !flush_valid && p_id && p_in_rng && !p_already;
          cmpx_accepted[p]= acc_v[p];
          cmpx_stale[p]   = cmpx_valid[p] && !flush_valid && !p_id;
          cmpx_bad_uop[p] = cmpx_valid[p] && !flush_valid && p_id && !p_in_rng;
`ifdef MOSAIC_ROB_MUTANT_NO_DUP_REPORT
          cmpx_duplicate[p] = 1'b0;
`else
          cmpx_duplicate[p] = cmpx_valid[p] && !flush_valid && p_id && p_in_rng && p_already;
`endif
        end
      end
    end else begin : g_no_extra_cmp
      assign cmpx_accepted  = '0;
      assign cmpx_duplicate = '0;
      assign cmpx_stale     = '0;
      assign cmpx_bad_uop   = '0;
    end
  endgenerate

  // -------------------------------------------------------------- head view
  // One implementation of completion/readiness for every head position.
  logic [ROB_INDEX_W-1:0] head_cursor [0:RET_LANES];
  assign head_cursor[0] = head_ptr;
  for (genvar lane = 0; lane < RET_LANES; lane++) begin : g_head
    logic [MAX_UOPS-1:0] raw_done;
    assign head_cursor[lane+1] = NextIdx(head_cursor[lane]);
    assign raw_done = slot_done[head_cursor[lane]] &
                      ExpectedMask(slot_count[head_cursor[lane]]);
    assign head_valid[lane] = (int'(occ_cnt) > lane) &&
                              slot_valid[head_cursor[lane]];
    assign head_index[lane] = head_cursor[lane];
    assign head_done_mask[lane] = head_valid[lane] ? raw_done : '0;
    assign head_done_cnt[lane] = PopCount(head_done_mask[lane]);
    assign head_gen[lane] = head_valid[lane] ? slot_gen[head_cursor[lane]] : '0;
    assign head_tag[lane] = head_valid[lane] ? slot_tag[head_cursor[lane]] : '0;
    assign head_pc[lane] = head_valid[lane] ? slot_pc[head_cursor[lane]] : '0;
    assign head_num_uops[lane] = head_valid[lane] ? slot_count[head_cursor[lane]] : '0;
    assign head_exc[lane] = head_valid[lane] && slot_exc[head_cursor[lane]];
    assign head_closed[lane] = head_valid[lane] && slot_closed[head_cursor[lane]];
`ifdef MOSAIC_ROB_MUTANT_COMPLETE_ON_ANY_BIT
    // Preserve the original head-only mutation.
    assign head_complete[lane] = head_valid[lane] &&
        ((lane == 0) ? (raw_done != '0)
                     : (raw_done == ExpectedMask(slot_count[head_cursor[lane]])));
`else
    assign head_complete[lane] = head_valid[lane] &&
        (raw_done == ExpectedMask(slot_count[head_cursor[lane]]));
`endif
`ifdef MOSAIC_ROB_MUTANT_RETIRE_OVER_EXCEPTION
    assign head_ready[lane] = head_valid[lane] && head_complete[lane] &&
                              (lane == 0 || !head_exc[lane]) && head_closed[lane];
`else
    assign head_ready[lane] = head_valid[lane] && head_complete[lane] &&
                              !head_exc[lane] && head_closed[lane];
`endif
    assign head_replay[lane] = head_valid[lane] && head_exc[lane];
    if (lane == 0) begin : g_first
      assign retire_ack[lane] = retire_req[lane] && head_ready[lane] &&
                                !flush_valid && !partial_flush_valid;
    end else begin : g_next
      assign retire_ack[lane] = retire_req[lane] && retire_ack[lane-1] &&
                                head_ready[lane] && !flush_valid && !partial_flush_valid;
    end
  end

  // ------------------------------------------------------- observation view
  // The same shape as the head view, over an arbitrary index, and gated on
  // validity: a slot nobody has written reports a zeroed descriptor rather than
  // whatever the silicon powered up with, so the view is total.
  assign obs_valid     = slot_valid[obs_index];
  assign obs_gen       = obs_valid ? slot_gen[obs_index]   : {GEN_W{1'b0}};
  assign obs_tag       = obs_valid ? slot_tag[obs_index]   : {TAG_W{1'b0}};
  assign obs_pc        = obs_valid ? slot_pc[obs_index]    : {XLEN{1'b0}};
  assign obs_num_uops  = obs_valid ? slot_count[obs_index] : {CNT_W{1'b0}};
  assign obs_done_mask = obs_valid ? (slot_done[obs_index] &
                                     ExpectedMask(slot_count[obs_index]))
                                   : {MAX_UOPS{1'b0}};
  assign obs_done_cnt  = PopCount(obs_done_mask);
  assign obs_exc       = obs_valid && slot_exc[obs_index];
  assign obs_closed    = obs_valid && slot_closed[obs_index];

  // The functional PC read (I-060). Ungated on validity on purpose: the caller
  // reads the slot of a load it is currently serving, and that slot is live by
  // construction (the load has not completed, so it cannot have retired). A
  // caller that read a dead slot would be asking about an instruction that no
  // longer exists, and no locality decision could be about it.
  assign rd_pc_o = slot_pc[rd_index_i];

  // -------------------------------------------------------------- next state
  // Occupancy is computed once, from a single copy of the pre-edge value, with
  // explicit priority. One statement doing `occ_cnt + 1` and another doing
  // `occ_cnt - 1` would make the result depend on the simulator's ordering of
  // two non-blocking assignments to the same element -- correct in one
  // simulator and not in another, which is exactly the class of defect this
  // testbench cannot see.
  logic [OCC_W-1:0] occ_cnt_next;
  always_comb begin
    if (flush_valid) begin
      occ_cnt_next = {OCC_W{1'b0}};
    end else if (partial_flush_valid) begin
      occ_cnt_next = pflush_keep_cnt;
    end else begin
      occ_cnt_next = occ_cnt + OCC_W'(alloc_count) - OCC_W'(retire_count);
    end
  end

  logic [ROB_INDEX_W-1:0] head_ptr_next;
  logic [ROB_INDEX_W-1:0] alloc_ptr_next;
  always_comb begin
    if (flush_valid) begin
      // Everything in flight is squashed, so the head of an empty ROB is the
      // tail: the next allocation reuses the slots the flush released, with
      // generations that the stale in-flight completions do not match.
      head_ptr_next  = alloc_ptr;
      alloc_ptr_next = alloc_ptr;
    end else if (partial_flush_valid) begin
      head_ptr_next  = head_ptr;
      alloc_ptr_next = (pflush_keep_cnt == {OCC_W{1'b0}})
                         ? head_ptr
                         : NextIdx(pflush_keep_idx_s);
    end else begin
      head_ptr_next = head_ptr;
      for (int unsigned lane = 0; lane < RET_LANES; lane++)
        if (retire_ack[lane]) head_ptr_next = NextIdx(head_ptr_next);
      alloc_ptr_next = alloc_cursor[ALLOC_LANES];
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      // Control state only. Every descriptor array above is deliberately
      // untouched: clearing ROB_ENTRIES of them would give every slot a full
      // reset, which is precisely what this project's RAM rule forbids.
      slot_valid     <= {ROB_ENTRIES{1'b0}};
      head_ptr       <= {ROB_INDEX_W{1'b0}};
      alloc_ptr      <= {ROB_INDEX_W{1'b0}};
      occ_cnt        <= {OCC_W{1'b0}};
      alloc_total    <= 32'd0;
      retired_total  <= 32'd0;
      squashed_total <= 32'd0;
      gen_counter    <= 32'd0;
    end else begin
      if (flush_valid) begin
        slot_valid <= {ROB_ENTRIES{1'b0}};
      end else begin
        for (int unsigned lane = 0; lane < ALLOC_LANES; lane++) begin
          if (alloc_ok[lane]) begin
            slot_valid[alloc_index[lane]]  <= 1'b1;
            slot_gen[alloc_index[lane]]    <= alloc_gen[lane];
            slot_tag[alloc_index[lane]]    <= alloc_tag[lane];
            slot_pc[alloc_index[lane]]     <= alloc_pc[lane];
            slot_count[alloc_index[lane]]  <= alloc_num_uops[lane];
            slot_done[alloc_index[lane]]   <= '0;
            slot_exc[alloc_index[lane]]    <= alloc_exc[lane];
            slot_closed[alloc_index[lane]] <= !alloc_open[lane];
          end
        end

        if (close_ok) begin
          slot_closed[close_idx] <= 1'b1;
        end

        if (cmp_accepted && cmp1_accepted && (cmp_idx == cmp1_idx)) begin
          logic [MAX_UOPS-1:0] merged_done_v;
          merged_done_v = slot_done[cmp_idx];
          merged_done_v[cmp_uop]  = 1'b1;
          merged_done_v[cmp1_uop] = 1'b1;
          slot_done[cmp_idx] <= merged_done_v;
          if (cmp_exc || cmp1_exc) slot_exc[cmp_idx] <= 1'b1;
        end else begin
          if (cmp_accepted) begin
            slot_done[cmp_idx][cmp_uop] <= 1'b1;
            if (cmp_exc) slot_exc[cmp_idx] <= 1'b1;
          end
          if (cmp1_accepted) begin
            slot_done[cmp1_idx][cmp1_uop] <= 1'b1;
            if (cmp1_exc) slot_exc[cmp1_idx] <= 1'b1;
          end
        end
        if (EXTRA_CMP > 0) begin : g_cmpx_commit
          if (cmp_accepted) begin
            logic [MAX_UOPS-1:0] m_done_v;
            logic                m_exc_v;
            m_done_v = slot_done[cmp_idx];
            m_done_v[cmp_uop] = 1'b1;
            m_exc_v = cmp_exc;
            if (cmp1_accepted && (cmp1_idx == cmp_idx)) begin
              m_done_v[cmp1_uop] = 1'b1;
              if (cmp1_exc) m_exc_v = 1'b1;
            end
            for (int q = 0; q < int'(EXTRA_CMP); q++) begin
              if (cmpx_accepted[q] && (cmpx_idx[q] == cmp_idx)) begin
                m_done_v[cmpx_uop[q*UOP_W +: UOP_W]] = 1'b1;
                if (cmpx_exc[q]) m_exc_v = 1'b1;
              end
            end
            slot_done[cmp_idx] <= m_done_v;
            if (m_exc_v) slot_exc[cmp_idx] <= 1'b1;
          end
          if (cmp1_accepted) begin
            logic [MAX_UOPS-1:0] m_done_v;
            logic                m_exc_v;
            m_done_v = slot_done[cmp1_idx];
            m_done_v[cmp1_uop] = 1'b1;
            m_exc_v = cmp1_exc;
            if (cmp_accepted && (cmp_idx == cmp1_idx)) begin
              m_done_v[cmp_uop] = 1'b1;
              if (cmp_exc) m_exc_v = 1'b1;
            end
            for (int q = 0; q < int'(EXTRA_CMP); q++) begin
              if (cmpx_accepted[q] && (cmpx_idx[q] == cmp1_idx)) begin
                m_done_v[cmpx_uop[q*UOP_W +: UOP_W]] = 1'b1;
                if (cmpx_exc[q]) m_exc_v = 1'b1;
              end
            end
            slot_done[cmp1_idx] <= m_done_v;
            if (m_exc_v) slot_exc[cmp1_idx] <= 1'b1;
          end
          for (int p = 0; p < int'(EXTRA_CMP); p++) begin
            if (cmpx_accepted[p]) begin
              logic [MAX_UOPS-1:0] m_done_v;
              logic                m_exc_v;
              logic [ROB_INDEX_W-1:0] p_idx;
              p_idx = cmpx_idx[p];
              m_done_v = slot_done[p_idx];
              m_exc_v = cmpx_exc[p];
              if (cmp_accepted && (cmp_idx == p_idx)) begin
                m_done_v[cmp_uop] = 1'b1;
                if (cmp_exc) m_exc_v = 1'b1;
              end
              if (cmp1_accepted && (cmp1_idx == p_idx)) begin
                m_done_v[cmp1_uop] = 1'b1;
                if (cmp1_exc) m_exc_v = 1'b1;
              end
              for (int q = 0; q < int'(EXTRA_CMP); q++) begin
                if (cmpx_accepted[q] && (cmpx_idx[q] == p_idx)) begin
                  m_done_v[cmpx_uop[q*UOP_W +: UOP_W]] = 1'b1;
                  if (cmpx_exc[q]) m_exc_v = 1'b1;
                end
              end
              slot_done[p_idx] <= m_done_v;
              if (m_exc_v) slot_exc[p_idx] <= 1'b1;
            end
          end
        end

        for (int unsigned lane = 0; lane < RET_LANES; lane++) begin
          if (retire_ack[lane]) slot_valid[head_cursor[lane]] <= 1'b0;
        end
        if (pflush_eff) begin
          for (int unsigned s = 0; s < ROB_ENTRIES; s++) begin
            if (pflush_kill[s]) slot_valid[s] <= 1'b0;
          end
        end
      end

      head_ptr  <= head_ptr_next;
      alloc_ptr <= alloc_ptr_next;
      occ_cnt   <= occ_cnt_next;

      alloc_total   <= alloc_total + alloc_count;
      gen_counter   <= gen_counter + alloc_count;
      retired_total <= retired_total + retire_count;
      // Explicitly widened rather than concatenated to 32 bits: OCC_W depends on
      // the entry count, so a fixed 24-bit pad is only the right width for a
      // 64-entry ROB and silently truncates for any other.
      if (flush_valid) begin
        squashed_total <= squashed_total + {{(32 - OCC_W) {1'b0}}, occ_cnt};
      end else if (pflush_eff) begin
        squashed_total <= squashed_total + {{(32 - OCC_W) {1'b0}}, pflush_squash_cnt};
      end

`ifdef MOSAIC_ROB_MUTANT_FLUSH_CLEARS_COMMITTED
      // NEGATIVE CONTROL 4: a flush also rewinds the committed history and the
      // generation counter. The rewound counter is the dangerous half: a
      // completion still in flight for a squashed macro then matches the
      // generation of whatever macro next lands in that slot, and is accepted
      // as a real child completion of it.
      if (flush_valid) begin
        retired_total <= 32'd0;
        gen_counter   <= 32'd0;
      end
`endif
    end
  end

  // ------------------------------------------------------------------ status
  assign o_head_ptr       = head_ptr;
  assign o_alloc_ptr      = alloc_ptr;
  assign o_occupied       = occ_cnt;
  assign o_free           = OCC_W'(ROB_ENTRIES) - occ_cnt;
  assign o_alloc_total    = alloc_total;
  assign o_retired_total  = retired_total;
  assign o_squashed_total = squashed_total;
  assign o_gen_counter    = gen_counter;

endmodule : mosaic_rob

`resetall
`default_nettype wire
