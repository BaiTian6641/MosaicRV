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
// every slot a full reset, which is the rule rtl/core/sram/mosaic_ram.sv documents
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
    parameter int unsigned NUM_THREADS = 1,
    localparam int unsigned TID_W      = (NUM_THREADS <= 1) ? 1 : $clog2(NUM_THREADS),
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
    output logic [31:0]              o_gen_counter,

    // --------------------------------------------------------- SMT controls
    // Default-valued inputs only: 100% PINMISSING-clean for NUM_THREADS==1 callers.
    // When NUM_THREADS==2 && smt_occ_pack_en_i==1, o_gen_counter packs
    // {16'(t1_occ), 16'(t0_occ)} for zero-latency ICOUNT arbitration.
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [TID_W-1:0]         alloc_tid_i        = '0,
    input  logic [TID_W-1:0]         ret_tid_i          = '0,
    input  logic [TID_W-1:0]         flush_tid_i        = '0,
    input  logic                     flush_all_i        = 1'b1,
    input  logic [TID_W-1:0]         pflush_tid_i       = '0,
    input  logic [TID_W-1:0]         status_tid_i       = '0,
    input  logic                     smt_occ_pack_en_i  = 1'b0
    /* verilator lint_on UNUSEDSIGNAL */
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
    if (NUM_THREADS < 1 || NUM_THREADS > 2) begin : g_bad_num_threads
      mosaic_rob_contract_violation u_num_threads();
    end
    if ((NUM_THREADS == 2) &&
        (!IDX_NEVER_TRUNCATES || (ROB_ENTRIES < 4) ||
         (ALLOC_LANES > (ROB_ENTRIES / 2)) || (RET_LANES > (ROB_ENTRIES / 2)))) begin : g_bad_smt_geom
      mosaic_rob_contract_violation u_smt_geom();
    end
  endgenerate

`ifdef MOSAIC_ROB_MUTANT_FLUSH_CLOBBERS_SIBLING
  localparam bit ROB_ISOLATE_TID = 1'b0;
`else
  localparam bit ROB_ISOLATE_TID = 1'b1;
`endif

  // --------------------------------------------------------------- helpers
  // The circular increment is an explicit comparison, never a natural wrap of a
  // narrower counter, so a ROB_ENTRIES that is not a power of two aliases
  // nothing. When ROB_ENTRIES is a power of two, wrapping arithmetic is exact
  // and avoids redundant comparators on every lane and bank.
  localparam logic [ROB_INDEX_W-1:0] LAST_IDX = ROB_INDEX_W'(ROB_ENTRIES - 1);

  function automatic logic [ROB_INDEX_W-1:0] NextIdx(input logic [ROB_INDEX_W-1:0] idx);
    if (IDX_NEVER_TRUNCATES) NextIdx = idx + ROB_INDEX_W'(1);
    else NextIdx = (idx == LAST_IDX) ? {ROB_INDEX_W{1'b0}} : (idx + ROB_INDEX_W'(1));
  endfunction

  function automatic logic [OCC_W-1:0] RobDistFromHead(
      input logic [ROB_INDEX_W-1:0] idx,
      input logic [ROB_INDEX_W-1:0] head
  );
    logic [ROB_INDEX_W-1:0] wrap_diff;
    if (IDX_NEVER_TRUNCATES) begin
      wrap_diff       = idx - head;
      RobDistFromHead = {{(OCC_W - ROB_INDEX_W){1'b0}}, wrap_diff};
    end else begin
      if (idx >= head) RobDistFromHead = OCC_W'(idx) - OCC_W'(head);
      else             RobDistFromHead = (OCC_W'(ROB_ENTRIES) - OCC_W'(head)) + OCC_W'(idx);
    end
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

  // -------------------------------------- FTQ base-PC & banked ROB geometry
  // Defect #11: Storing a full XLEN-bit PC in every ROB slot wastes hundreds of
  // kGE in multi-ported FFs and read/write mux trees (especially at W4-MCU and
  // W10). Split each PC into a shared 4 KiB-aligned page base (`pc[XLEN-1:12]`)
  // held in an internal CAM-deduplicated FTQ table (`FTQ_SLOTS` entries: 8 x
  // 4 KiB = 32 KiB simultaneous code pages for <=64-entry ROBs, 16 x 4 KiB =
  // 64 KiB for larger/wider ROBs) plus a compact per-slot `{ftq_idx, pc[11:0]}`
  // (keeping bit 0 so arbitrary odd or compressed 16-bit RVC PCs reconstruct
  // 100% losslessly).
  //
  // Liveness of each FTQ entry is tracked in O(FTQ_SLOTS) using exact oldest/
  // youngest ROB slot watermarks (`ftq_oldest_idx_q`, `ftq_oldest_alive_q`,
  // `ftq_youngest_idx_q`) so retire, full flush, and partial rollback all free
  // entries cleanly without O(ROB_ENTRIES) popcount scans.
  //
  // For power-of-two ROBs with multi-lane alloc/retire, interleave descriptor
  // arrays across `NBANKS` independent 1D banks (`NBANKS = next_pow2(max(ALLOC,
  // RET))`). Because consecutive alloc lanes and consecutive head lanes always
  // map to distinct banks, each bank has a single allocation write port and a
  // single head read port, shrinking read/write muxes by 3.5x..9x.
  localparam int unsigned PC_OFF_W   = (XLEN > 12) ? 12 : 1;
  localparam int unsigned PC_BASE_W  = XLEN - PC_OFF_W;
  localparam int unsigned FTQ_SLOTS  = (ROB_ENTRIES <= 64 && ALLOC_LANES <= 4) ? 8 : 16;
  localparam int unsigned FTQ_IDX_W  = $clog2(FTQ_SLOTS);
  localparam int unsigned FTQ_CNT_W  = $clog2(FTQ_SLOTS + 1);
  localparam int unsigned RANK_W     = (ALLOC_LANES <= 1) ? 1 : $clog2(ALLOC_LANES);
  localparam int unsigned FREE_CMP_W = (OCC_W > FTQ_CNT_W) ? OCC_W : FTQ_CNT_W;

  localparam int unsigned MAX_LANES   = (ALLOC_LANES > RET_LANES) ? ALLOC_LANES : RET_LANES;
  localparam int unsigned BANK_W      = (MAX_LANES <= 1) ? 1 : $clog2(MAX_LANES);
  localparam int unsigned NBANKS      = (MAX_LANES <= 1) ? 1 : (1 << BANK_W);
  localparam bit          USE_BANKING = IDX_NEVER_TRUNCATES && (NBANKS > 1) &&
                                        (ROB_ENTRIES >= (2 * NBANKS));
  localparam int unsigned B_CNT       = USE_BANKING ? NBANKS : 1;
  localparam int unsigned B_ROWS      = USE_BANKING ? (ROB_ENTRIES / NBANKS) : ROB_ENTRIES;
  localparam int unsigned B_ROW_W     = (B_ROWS <= 1) ? 1 : $clog2(B_ROWS);
  localparam int unsigned B_IDX_W     = (B_CNT <= 1) ? 1 : $clog2(B_CNT);

  // ------------------------------------------------------------------- state
  if (NUM_THREADS <= 1) begin : g_st
  // Control state (synchronously reset).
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

  // FTQ base-PC table: valid/oldest_alive are reset control bits; the base
  // table and slot watermarks are unreset packed payload guarded by `ftq_valid_q`.
  logic [FTQ_SLOTS-1:0]                   ftq_valid_q;
  logic [FTQ_SLOTS-1:0]                   ftq_oldest_alive_q;
  logic [FTQ_SLOTS-1:0][PC_BASE_W-1:0]    ftq_base_q;
  logic [FTQ_SLOTS-1:0][ROB_INDEX_W-1:0]  ftq_oldest_idx_q;
  logic [FTQ_SLOTS-1:0][ROB_INDEX_W-1:0]  ftq_youngest_idx_q;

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
  always_comb begin : p_pflush_kill
    for (int unsigned s = 0; s < ROB_ENTRIES; s++) begin
      pflush_kill[s] = pflush_eff && slot_valid[s] &&
                       (RobDistFromHead(ROB_INDEX_W'(s), head_ptr) >= pflush_keep_cnt);
    end
  end

  // -------------------------------------------- FTQ base-PC CAM & free pool
  logic [PC_BASE_W-1:0] alloc_pc_base  [0:ALLOC_LANES-1];
  logic [PC_OFF_W-1:0]  alloc_pc_off   [0:ALLOC_LANES-1];
  logic [FTQ_SLOTS-1:0] ftq_cam_hit_oh [0:ALLOC_LANES-1];
  logic                 ftq_cam_hit    [0:ALLOC_LANES-1];
  logic [FTQ_IDX_W-1:0] ftq_cam_idx    [0:ALLOC_LANES-1];

  // Pre-registered ALLOC_LANES-slot free FTQ index pool: zero combinational
  // ranking on the critical allocation / `o_free` path.
  logic                 ftq_pool_v_q      [0:ALLOC_LANES-1];
  logic [FTQ_IDX_W-1:0] ftq_pool_idx_q    [0:ALLOC_LANES-1];
  logic [FTQ_CNT_W-1:0] ftq_free_cnt_q;
  logic                 ftq_pool_v_next   [0:ALLOC_LANES-1];
  logic [FTQ_IDX_W-1:0] ftq_pool_idx_next [0:ALLOC_LANES-1];
  logic [FTQ_CNT_W-1:0] ftq_free_cnt_next;
  logic [FTQ_SLOTS-1:0] ftq_pool_oh_c     [0:ALLOC_LANES-1];

  always_comb begin : p_ftq_pool_oh_dec
    for (int unsigned k = 0; k < ALLOC_LANES; k++) begin
      ftq_pool_oh_c[k] = '0;
      if (ftq_pool_v_q[k]) begin
        ftq_pool_oh_c[k][ftq_pool_idx_q[k]] = 1'b1;
      end
    end
  end

  // Parallel one-hot CAM lookup against live FTQ entries (all live bases are
  // strictly distinct by construction, so `hit_oh` is one-hot or zero).
  always_comb begin : p_ftq_cam
    for (int unsigned lane = 0; lane < ALLOC_LANES; lane++) begin
      logic [FTQ_SLOTS-1:0] hit_oh;
      logic [FTQ_IDX_W-1:0] idx_or;
      alloc_pc_base[lane] = alloc_pc[lane][XLEN-1:PC_OFF_W];
      alloc_pc_off[lane]  = alloc_pc[lane][PC_OFF_W-1:0];
      hit_oh              = '0;
      idx_or              = '0;
      for (int unsigned f = 0; f < FTQ_SLOTS; f++) begin
        hit_oh[f] = ftq_valid_q[f] && (ftq_base_q[f] == alloc_pc_base[lane]);
        if (hit_oh[f]) idx_or = idx_or | FTQ_IDX_W'(f);
      end
      ftq_cam_hit_oh[lane] = hit_oh;
      ftq_cam_hit[lane]    = |hit_oh;
      ftq_cam_idx[lane]    = idx_or;
    end
  end

  // --------------------------------------------------------------- allocate
  logic [ROB_INDEX_W-1:0] alloc_cursor   [0:ALLOC_LANES];
  logic [FTQ_IDX_W-1:0]   alloc_ftq_idx  [0:ALLOC_LANES-1];
  logic                   alloc_ftq_new  [0:ALLOC_LANES-1];
  logic [RANK_W-1:0]      alloc_ftq_rk   [0:ALLOC_LANES-1];
  logic [RANK_W-1:0]      alloc_eff_rk   [0:ALLOC_LANES-1];
  logic [31:0]            alloc_count;
  logic [31:0]            retire_count;
  assign alloc_full = (occ_cnt == OCC_W'(ROB_ENTRIES));

  // Fully parallel intra-group deduplication matrix: pairwise `alloc_pc_base`
  // comparisons run in parallel with `p_ftq_cam`, eliminating the 4-lane serial
  // `need_new -> compare -> miss_rk` chain.
  always_comb begin : p_alloc_prefix
    logic [ALLOC_LANES-1:0] same_older_m [0:ALLOC_LANES-1];
    logic [RANK_W-1:0]      first_peer_v [0:ALLOC_LANES-1];
    logic                   need_new_v   [0:ALLOC_LANES-1];
    logic                   peer_hit_v   [0:ALLOC_LANES-1];
    logic [RANK_W-1:0]      peer_rk_v    [0:ALLOC_LANES-1];
    logic [RANK_W-1:0]      miss_rk_v    [0:ALLOC_LANES-1];
    logic [ALLOC_LANES-1:0] lane_self_ok;

    lane_self_ok = '0;
    for (int unsigned lane = 0; lane < ALLOC_LANES; lane++) begin
      logic found_v;
      logic [RANK_W-1:0] fp_v;
      same_older_m[lane] = '0;
      found_v            = 1'b0;
      fp_v               = '0;
      for (int unsigned p = 0; p < lane; p++) begin
        same_older_m[lane][p] = (alloc_pc_base[p] == alloc_pc_base[lane]);
        if (!found_v && same_older_m[lane][p]) begin
          found_v = 1'b1;
          fp_v    = RANK_W'(p);
        end
      end
      first_peer_v[lane] = fp_v;
      peer_hit_v[lane]   = !ftq_cam_hit[lane] && found_v;
      need_new_v[lane]   = !ftq_cam_hit[lane] && !found_v;
    end

    for (int unsigned lane = 0; lane < ALLOC_LANES; lane++) begin
      logic [RANK_W-1:0] rk_acc;
      rk_acc = '0;
      for (int unsigned p = 0; p < lane; p++) begin
        rk_acc = rk_acc + RANK_W'(need_new_v[p]);
      end
      miss_rk_v[lane] = rk_acc;
    end

    for (int unsigned lane = 0; lane < ALLOC_LANES; lane++) begin
      peer_rk_v[lane]    = miss_rk_v[first_peer_v[lane]];
      alloc_eff_rk[lane] = peer_hit_v[lane] ? peer_rk_v[lane] : miss_rk_v[lane];
    end

    for (int unsigned lane = 0; lane < ALLOC_LANES; lane++) begin
      logic room_v;
      logic bad_uops_v;
      logic ftq_avail_v;

      room_v     = (int'(occ_cnt) + int'(lane) < int'(ROB_ENTRIES));
      bad_uops_v = (alloc_num_uops[lane] == CNT_W'(0)) ||
                   (alloc_num_uops[lane] > CNT_W'(MAX_UOPS));
      alloc_bad_uops[lane] = bad_uops_v;

      ftq_avail_v = !need_new_v[lane] || ftq_pool_v_q[miss_rk_v[lane]];

`ifdef MOSAIC_ROB_MUTANT_NO_FULL_CHECK
      // Keep the original lane-0 capacity negative control.
      lane_self_ok[lane] = alloc_valid[lane] &&
                           ((lane == 0) || room_v) &&
                           !bad_uops_v && !flush_valid && !partial_flush_valid &&
                           ftq_avail_v;
`else
      lane_self_ok[lane] = alloc_valid[lane] && room_v &&
                           !bad_uops_v && !flush_valid && !partial_flush_valid &&
                           ftq_avail_v;
`endif
      alloc_gen[lane]     = gen_counter[GEN_W-1:0] + GEN_W'(lane);
      alloc_ftq_rk[lane]  = miss_rk_v[lane];

      if (ftq_cam_hit[lane]) begin
        alloc_ftq_idx[lane] = ftq_cam_idx[lane];
      end else begin
        alloc_ftq_idx[lane] = ftq_pool_idx_q[alloc_eff_rk[lane]];
      end
    end

    for (int unsigned lane = 0; lane < ALLOC_LANES; lane++) begin
      logic prefix_ok_v;
      logic lane_ok_v;
      prefix_ok_v = 1'b1;
      for (int unsigned p = 0; p < lane; p++) begin
        prefix_ok_v = prefix_ok_v && lane_self_ok[p];
      end
      lane_ok_v           = prefix_ok_v && lane_self_ok[lane];
      alloc_ok[lane]      = lane_ok_v;
      alloc_ftq_new[lane] = lane_ok_v && need_new_v[lane];
      alloc_refused[lane] = alloc_valid[lane] && !flush_valid && !partial_flush_valid && !lane_ok_v;
    end
  end

  always_comb begin : p_counts
    alloc_count  = 32'd0;
    retire_count = 32'd0;
    for (int unsigned lane = 0; lane < ALLOC_LANES; lane++)
      alloc_count += 32'(alloc_ok[lane]);
    for (int unsigned lane = 0; lane < RET_LANES; lane++)
      retire_count += 32'(retire_ack[lane]);
  end

  if (IDX_NEVER_TRUNCATES) begin : g_alloc_cur_pow2
    assign alloc_cursor[0] = alloc_ptr;
    for (genvar lane = 0; lane < ALLOC_LANES; lane++) begin : g_ac
      assign alloc_cursor[lane+1] = alloc_ok[lane]
                                      ? (alloc_ptr + ROB_INDEX_W'(lane + 1))
                                      : (alloc_ptr + alloc_count[ROB_INDEX_W-1:0]);
    end
  end else begin : g_alloc_cur_gen
    assign alloc_cursor[0] = alloc_ptr;
    for (genvar lane = 0; lane < ALLOC_LANES; lane++) begin : g_ac
      assign alloc_cursor[lane+1] = alloc_ok[lane]
                                      ? NextIdx(alloc_cursor[lane]) : alloc_cursor[lane];
    end
  end

  logic [ROB_INDEX_W-1:0] alloc_wr_idx [0:ALLOC_LANES-1];
  for (genvar lane = 0; lane < ALLOC_LANES; lane++) begin : g_alloc_idx
`ifdef MOSAIC_ROB_MUTANT_SWAP_PAIR_ORDER
    // Reorder the youngest two lanes of a full group, so N=3/4 controls probe
    // the higher architectural lanes rather than only repeating a two-lane bug.
    if (ALLOC_LANES > 1 && lane == ALLOC_LANES-2) begin : g_swap_first
      assign alloc_index[lane]  = alloc_ok[ALLOC_LANES-1]
                                    ? alloc_cursor[lane+1] : alloc_cursor[lane];
      assign alloc_wr_idx[lane] = alloc_index[lane];
    end else if (ALLOC_LANES > 1 && lane == ALLOC_LANES-1) begin : g_swap_second
      assign alloc_index[lane]  = alloc_cursor[lane-1];
      assign alloc_wr_idx[lane] = alloc_index[lane];
    end else begin : g_unswapped
      assign alloc_index[lane]  = alloc_cursor[lane];
      assign alloc_wr_idx[lane] = alloc_index[lane];
    end
`else
    assign alloc_index[lane] = alloc_cursor[lane];
    // For power-of-two ROBs, accepted lane `lane` always lands at `alloc_ptr +
    // lane`, breaking any timing dependence on `alloc_count` for internal write
    // address decode.
    if (IDX_NEVER_TRUNCATES) begin : g_wr_pow2
      assign alloc_wr_idx[lane] = alloc_ptr + ROB_INDEX_W'(lane);
    end else begin : g_wr_gen
      assign alloc_wr_idx[lane] = alloc_cursor[lane];
    end
`endif
  end

  // ------------------------------------------------ head cursors & read views
  logic [ROB_INDEX_W-1:0] head_cursor [0:RET_LANES];
  assign head_cursor[0] = head_ptr;
  for (genvar lane = 0; lane < RET_LANES; lane++) begin : g_head_cur
    assign head_cursor[lane+1] = NextIdx(head_cursor[lane]);
  end

  // Descriptor read-port views produced by the banked (or flat) storage array.
  logic [GEN_W-1:0]     close_slot_gen;
  logic [GEN_W-1:0]     cmp_slot_gen;
  logic [CNT_W-1:0]     cmp_slot_count;
  logic [MAX_UOPS-1:0]  cmp_slot_done;
  logic [GEN_W-1:0]     cmp1_slot_gen;
  logic [CNT_W-1:0]     cmp1_slot_count;
  logic [MAX_UOPS-1:0]  cmp1_slot_done;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [GEN_W-1:0]     cmpx_slot_gen   [0:ECMP_N-1];
  logic [CNT_W-1:0]     cmpx_slot_count [0:ECMP_N-1];
  logic [MAX_UOPS-1:0]  cmpx_slot_done  [0:ECMP_N-1];
  /* verilator lint_on UNUSEDSIGNAL */

  logic [GEN_W-1:0]     hv_gen     [0:RET_LANES-1];
  logic [TAG_W-1:0]     hv_tag     [0:RET_LANES-1];
  logic [FTQ_IDX_W-1:0] hv_ftq_idx [0:RET_LANES-1];
  logic [PC_OFF_W-1:0]  hv_pc_off  [0:RET_LANES-1];
  logic [CNT_W-1:0]     hv_count   [0:RET_LANES-1];
  logic [MAX_UOPS-1:0]  hv_done    [0:RET_LANES-1];
  logic                 hv_exc     [0:RET_LANES-1];
  logic                 hv_closed  [0:RET_LANES-1];

  logic [GEN_W-1:0]     obs_slot_gen;
  logic [TAG_W-1:0]     obs_slot_tag;
  logic [FTQ_IDX_W-1:0] obs_slot_ftq_idx;
  logic [PC_OFF_W-1:0]  obs_slot_pc_off;
  logic [CNT_W-1:0]     obs_slot_count;
  logic [MAX_UOPS-1:0]  obs_slot_done;
  logic                 obs_slot_exc;
  logic                 obs_slot_closed;

  logic [FTQ_IDX_W-1:0] rd_slot_ftq_idx;
  logic [PC_OFF_W-1:0]  rd_slot_pc_off;

  // Safe indices for observation and functional PC read ports.
  logic [ROB_INDEX_W-1:0] obs_idx_s;
  logic [ROB_INDEX_W-1:0] rd_idx_s;
  if (IDX_NEVER_TRUNCATES) begin : g_obs_rd_nt
    assign obs_idx_s = obs_index;
    assign rd_idx_s  = rd_index_i;
  end else begin : g_obs_rd_tr
    assign obs_idx_s = (obs_index  < ROB_INDEX_W'(ROB_ENTRIES)) ? obs_index  : {ROB_INDEX_W{1'b0}};
    assign rd_idx_s  = (rd_index_i < ROB_INDEX_W'(ROB_ENTRIES)) ? rd_index_i : {ROB_INDEX_W{1'b0}};
  end

  // ------------------------------------------------------------------ close
  assign close_ok    = close_valid && !flush_valid && slot_valid[close_idx] &&
                       !pflush_kill[close_idx] && (close_slot_gen == close_gen);
  assign close_stale = close_valid && !flush_valid &&
                       !(slot_valid[close_idx] && !pflush_kill[close_idx] &&
                         (close_slot_gen == close_gen));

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
  assign cmp_gen_match  = (cmp_slot_gen[GEN_W-2:0]  == cmp_gen[GEN_W-2:0]);
  assign cmp1_gen_match = (cmp1_slot_gen[GEN_W-2:0] == cmp1_gen[GEN_W-2:0]);
`else
  assign cmp_gen_match  = (cmp_slot_gen  == cmp_gen);
  assign cmp1_gen_match = (cmp1_slot_gen == cmp1_gen);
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
  assign slot_count_ext   = CMP_W'(cmp_slot_count);
  assign cmp_uop_in_range = cmp_uop_ext < slot_count_ext;
  assign cmp_already_set  = cmp_slot_done[cmp_uop];

  assign cmp1_uop_ext      = CMP_W'(cmp1_uop);
  assign slot1_count_ext   = CMP_W'(cmp1_slot_count);
  assign cmp1_uop_in_range = cmp1_uop_ext < slot1_count_ext;

  logic cmp_raw_ok_c, cmp1_raw_ok_c;
  assign cmp_raw_ok_c  = cmp_valid  && !flush_valid && cmp_identifies  && cmp_uop_in_range;
  assign cmp1_raw_ok_c = cmp1_valid && !flush_valid && cmp1_identifies && cmp1_uop_in_range;

  assign cmp_accepted = cmp_raw_ok_c && !cmp_already_set;
  assign cmp_stale    = cmp_valid && !flush_valid && !cmp_identifies;
  assign cmp_bad_uop  = cmp_valid && !flush_valid && cmp_identifies &&
                        !cmp_uop_in_range;

  assign cmp1_already_set  = cmp1_slot_done[cmp1_uop] ||
                             (cmp_raw_ok_c && (cmp1_idx == cmp_idx) && (cmp1_uop == cmp_uop));

`ifdef MOSAIC_ROB_MUTANT_NO_DUP_REPORT
  // NEGATIVE CONTROL 5: the duplicate case is absorbed silently. Not counting
  // it twice is correct, but not reporting it means a producer that delivers
  // two results for one child is indistinguishable from one that does not, and
  // "detected" has to be an output to count as detection.
  assign cmp_duplicate  = {1'b0};
  assign cmp1_duplicate = {1'b0};
`else
  assign cmp_duplicate  = cmp_raw_ok_c  && cmp_already_set;
  assign cmp1_duplicate = cmp1_raw_ok_c && cmp1_already_set;
`endif

  assign cmp1_accepted = cmp1_raw_ok_c && !cmp1_already_set;
  assign cmp1_stale    = cmp1_valid && !flush_valid && !cmp1_identifies;
  assign cmp1_bad_uop  = cmp1_valid && !flush_valid && cmp1_identifies &&
                         !cmp1_uop_in_range;

  if (EXTRA_CMP > 0) begin : g_extra_cmp
    // Parallel cross-port deduplication: port `q < p` can set `(idx, uop)` only
    // when `raw_ok_v[q]` holds (and if `q` itself is a duplicate of `slot_done`
    // or an even earlier `q0 < q`, `p_already` holds anyway), breaking the
    // EXTRA_CMP-stage serial `acc_v` chain into a single parallel matrix stage.
    always_comb begin : p_extra_cmp
      logic [ECMP_N-1:0]      raw_ok_v;
      logic [ECMP_N-1:0]      id_ok_v;
      logic [ECMP_N-1:0]      in_rng_v;
      logic [UOP_W-1:0]       uop_v [0:ECMP_N-1];
      raw_ok_v       = '0;
      id_ok_v        = '0;
      in_rng_v       = '0;
      cmpx_accepted  = '0;
      cmpx_duplicate = '0;
      cmpx_stale     = '0;
      cmpx_bad_uop   = '0;
      for (int unsigned p = 0; p < ECMP_N; p++) begin
        uop_v[p] = '0;
      end
      for (int unsigned p = 0; p < EXTRA_CMP; p++) begin
        logic p_live, p_gen_m;
        uop_v[p] = cmpx_uop[p*UOP_W +: UOP_W];
        p_live   = slot_valid[cmpx_idx[p]] && !pflush_kill[cmpx_idx[p]];
`ifdef MOSAIC_ROB_MUTANT_GEN_LOW_BITS_ONLY
        p_gen_m  = (cmpx_slot_gen[p][GEN_W-2:0] == cmpx_gen[p*GEN_W +: (GEN_W-1)]);
`else
        p_gen_m  = (cmpx_slot_gen[p] == cmpx_gen[p*GEN_W +: GEN_W]);
`endif
`ifdef MOSAIC_ROB_MUTANT_NO_GEN_CHECK
        id_ok_v[p] = p_live;
`else
        id_ok_v[p] = p_live && p_gen_m;
`endif
        in_rng_v[p] = (CMP_W'(uop_v[p]) < CMP_W'(cmpx_slot_count[p]));
        raw_ok_v[p] = cmpx_valid[p] && !flush_valid && id_ok_v[p] && in_rng_v[p];
      end
      for (int unsigned p = 0; p < EXTRA_CMP; p++) begin
        logic p_already;
        p_already = cmpx_slot_done[p][uop_v[p]] ||
                    (cmp_raw_ok_c  && (cmpx_idx[p] == cmp_idx)  && (uop_v[p] == cmp_uop)) ||
                    (cmp1_raw_ok_c && (cmpx_idx[p] == cmp1_idx) && (uop_v[p] == cmp1_uop));
        for (int unsigned q = 0; q < p; q++) begin
          if (raw_ok_v[q] && (cmpx_idx[q] == cmpx_idx[p]) && (uop_v[q] == uop_v[p])) begin
            p_already = 1'b1;
          end
        end
        cmpx_accepted[p] = raw_ok_v[p] && !p_already;
        cmpx_stale[p]    = cmpx_valid[p] && !flush_valid && !id_ok_v[p];
        cmpx_bad_uop[p]  = cmpx_valid[p] && !flush_valid && id_ok_v[p] && !in_rng_v[p];
`ifdef MOSAIC_ROB_MUTANT_NO_DUP_REPORT
        cmpx_duplicate[p] = 1'b0;
`else
        cmpx_duplicate[p] = raw_ok_v[p] && p_already;
`endif
      end
    end
  end else begin : g_no_extra_cmp
    assign cmpx_accepted  = '0;
    assign cmpx_duplicate = '0;
    assign cmpx_stale     = '0;
    assign cmpx_bad_uop   = '0;
  end

  // ---------------------------------------- banked / flat descriptor storage
  // All descriptor payload arrays live in clock-only unreset `always_ff`
  // blocks, guarded exclusively by the synchronously-reset `slot_valid` vector.
  if (USE_BANKING) begin : g_banked
    logic [B_IDX_W-1:0] head_bank;
    logic [B_ROW_W-1:0] head_row;
    assign head_bank = head_ptr[B_IDX_W-1:0];
    assign head_row  = head_ptr[ROB_INDEX_W-1 -: B_ROW_W];

    logic [B_IDX_W-1:0] close_bank;
    logic [B_ROW_W-1:0] close_row;
    logic [B_IDX_W-1:0] cmp_bank;
    logic [B_ROW_W-1:0] cmp_row;
    logic [B_IDX_W-1:0] cmp1_bank;
    logic [B_ROW_W-1:0] cmp1_row;
    logic [B_IDX_W-1:0] obs_bank;
    logic [B_ROW_W-1:0] obs_row;
    logic [B_IDX_W-1:0] rd_bank;
    logic [B_ROW_W-1:0] rd_row;

    assign close_bank = close_idx[B_IDX_W-1:0];
    assign close_row  = close_idx[ROB_INDEX_W-1 -: B_ROW_W];
    assign cmp_bank   = cmp_idx[B_IDX_W-1:0];
    assign cmp_row    = cmp_idx[ROB_INDEX_W-1 -: B_ROW_W];
    assign cmp1_bank  = cmp1_idx[B_IDX_W-1:0];
    assign cmp1_row   = cmp1_idx[ROB_INDEX_W-1 -: B_ROW_W];
    assign obs_bank   = obs_idx_s[B_IDX_W-1:0];
    assign obs_row    = obs_idx_s[ROB_INDEX_W-1 -: B_ROW_W];
    assign rd_bank    = rd_idx_s[B_IDX_W-1:0];
    assign rd_row     = rd_idx_s[ROB_INDEX_W-1 -: B_ROW_W];

    /* verilator lint_off UNUSEDSIGNAL */
    logic [B_IDX_W-1:0] cmpx_bank [0:ECMP_N-1];
    logic [B_ROW_W-1:0] cmpx_row  [0:ECMP_N-1];
    /* verilator lint_on UNUSEDSIGNAL */
    for (genvar p = 0; p < ECMP_N; p++) begin : g_cmpx_br
      assign cmpx_bank[p] = cmpx_idx[p][B_IDX_W-1:0];
      assign cmpx_row[p]  = cmpx_idx[p][ROB_INDEX_W-1 -: B_ROW_W];
    end

    logic [GEN_W-1:0]     bk_head_gen     [0:B_CNT-1];
    logic [TAG_W-1:0]     bk_head_tag     [0:B_CNT-1];
    logic [FTQ_IDX_W-1:0] bk_head_ftq_idx [0:B_CNT-1];
    logic [PC_OFF_W-1:0]  bk_head_pc_off  [0:B_CNT-1];
    logic [CNT_W-1:0]     bk_head_count   [0:B_CNT-1];
    logic [MAX_UOPS-1:0]  bk_head_done    [0:B_CNT-1];
    logic                 bk_head_exc     [0:B_CNT-1];
    logic                 bk_head_closed  [0:B_CNT-1];

    logic [GEN_W-1:0]     bk_obs_gen      [0:B_CNT-1];
    logic [TAG_W-1:0]     bk_obs_tag      [0:B_CNT-1];
    logic [FTQ_IDX_W-1:0] bk_obs_ftq_idx  [0:B_CNT-1];
    logic [PC_OFF_W-1:0]  bk_obs_pc_off   [0:B_CNT-1];
    logic [CNT_W-1:0]     bk_obs_count    [0:B_CNT-1];
    logic [MAX_UOPS-1:0]  bk_obs_done     [0:B_CNT-1];
    logic                 bk_obs_exc      [0:B_CNT-1];
    logic                 bk_obs_closed   [0:B_CNT-1];

    logic [FTQ_IDX_W-1:0] bk_rd_ftq_idx   [0:B_CNT-1];
    logic [PC_OFF_W-1:0]  bk_rd_pc_off    [0:B_CNT-1];

    logic [GEN_W-1:0]     bk_close_gen    [0:B_CNT-1];
    logic [GEN_W-1:0]     bk_cmp_gen      [0:B_CNT-1];
    logic [CNT_W-1:0]     bk_cmp_count    [0:B_CNT-1];
    logic [MAX_UOPS-1:0]  bk_cmp_done     [0:B_CNT-1];
    logic [GEN_W-1:0]     bk_cmp1_gen     [0:B_CNT-1];
    logic [CNT_W-1:0]     bk_cmp1_count   [0:B_CNT-1];
    logic [MAX_UOPS-1:0]  bk_cmp1_done    [0:B_CNT-1];

    logic [GEN_W-1:0]     bk_cmpx_gen     [0:ECMP_N-1][0:B_CNT-1];
    logic [CNT_W-1:0]     bk_cmpx_count   [0:ECMP_N-1][0:B_CNT-1];
    logic [MAX_UOPS-1:0]  bk_cmpx_done    [0:ECMP_N-1][0:B_CNT-1];

    for (genvar b = 0; b < B_CNT; b++) begin : g_bank
      logic [GEN_W-1:0]                  b_gen     [0:B_ROWS-1];
      logic [TAG_W-1:0]                  b_tag     [0:B_ROWS-1];
      logic [FTQ_IDX_W-1:0]              b_ftq_idx [0:B_ROWS-1];
      logic [PC_OFF_W-1:0]               b_pc_off  [0:B_ROWS-1];
      logic [CNT_W-1:0]                  b_count   [0:B_ROWS-1];
      logic [B_ROWS-1:0][MAX_UOPS-1:0]   b_done;
      logic [B_ROWS-1:0]                 b_exc;
      logic [B_ROWS-1:0]                 b_closed;

      // Single head read port for this bank: consecutive head lanes map 1:1
      // onto distinct banks, wrapping row by +1 for banks < head_bank.
      logic [B_ROW_W-1:0] b_head_row;
      if (b == (B_CNT - 1)) begin : g_hr_last
        assign b_head_row = head_row;
      end else begin : g_hr_other
        assign b_head_row = (B_IDX_W'(b) >= head_bank) ? head_row : (head_row + B_ROW_W'(1));
      end

      assign bk_head_gen[b]     = b_gen[b_head_row];
      assign bk_head_tag[b]     = b_tag[b_head_row];
      assign bk_head_ftq_idx[b] = b_ftq_idx[b_head_row];
      assign bk_head_pc_off[b]  = b_pc_off[b_head_row];
      assign bk_head_count[b]   = b_count[b_head_row];
      assign bk_head_done[b]    = b_done[b_head_row];
      assign bk_head_exc[b]     = b_exc[b_head_row];
      assign bk_head_closed[b]  = b_closed[b_head_row];

      assign bk_obs_gen[b]      = b_gen[obs_row];
      assign bk_obs_tag[b]      = b_tag[obs_row];
      assign bk_obs_ftq_idx[b]  = b_ftq_idx[obs_row];
      assign bk_obs_pc_off[b]   = b_pc_off[obs_row];
      assign bk_obs_count[b]    = b_count[obs_row];
      assign bk_obs_done[b]     = b_done[obs_row];
      assign bk_obs_exc[b]      = b_exc[obs_row];
      assign bk_obs_closed[b]   = b_closed[obs_row];

      assign bk_rd_ftq_idx[b]   = b_ftq_idx[rd_row];
      assign bk_rd_pc_off[b]    = b_pc_off[rd_row];

      assign bk_close_gen[b]    = b_gen[close_row];
      assign bk_cmp_gen[b]      = b_gen[cmp_row];
      assign bk_cmp_count[b]    = b_count[cmp_row];
      assign bk_cmp_done[b]     = b_done[cmp_row];
      assign bk_cmp1_gen[b]     = b_gen[cmp1_row];
      assign bk_cmp1_count[b]   = b_count[cmp1_row];
      assign bk_cmp1_done[b]    = b_done[cmp1_row];

      for (genvar p = 0; p < ECMP_N; p++) begin : g_cmpx_rd
        if (EXTRA_CMP > 0) begin : g_en
          assign bk_cmpx_gen[p][b]   = b_gen[cmpx_row[p]];
          assign bk_cmpx_count[p][b] = b_count[cmpx_row[p]];
          assign bk_cmpx_done[p][b]  = b_done[cmpx_row[p]];
        end else begin : g_dis
          assign bk_cmpx_gen[p][b]   = '0;
          assign bk_cmpx_count[p][b] = '0;
          assign bk_cmpx_done[p][b]  = '0;
        end
      end

      // Single allocation write port for this bank: consecutive alloc lanes
      // hit strictly distinct banks modulo B_CNT.
      logic                 b_alloc_en;
      logic [B_ROW_W-1:0]   b_alloc_row;
      logic [GEN_W-1:0]     b_alloc_gen;
      logic [TAG_W-1:0]     b_alloc_tag;
      logic [FTQ_IDX_W-1:0] b_alloc_ftq_idx;
      logic [PC_OFF_W-1:0]  b_alloc_pc_off;
      logic [CNT_W-1:0]     b_alloc_count;
      logic                 b_alloc_exc;
      logic                 b_alloc_closed;

      always_comb begin : p_bank_alloc_mux
        b_alloc_en      = 1'b0;
        b_alloc_row     = '0;
        b_alloc_gen     = '0;
        b_alloc_tag     = '0;
        b_alloc_ftq_idx = '0;
        b_alloc_pc_off  = '0;
        b_alloc_count   = '0;
        b_alloc_exc     = 1'b0;
        b_alloc_closed  = 1'b0;
        for (int unsigned lane = 0; lane < ALLOC_LANES; lane++) begin
          if (alloc_ok[lane] && (alloc_wr_idx[lane][B_IDX_W-1:0] == B_IDX_W'(b))) begin
            b_alloc_en      = 1'b1;
            b_alloc_row     = alloc_wr_idx[lane][ROB_INDEX_W-1 -: B_ROW_W];
            b_alloc_gen     = alloc_gen[lane];
            b_alloc_tag     = alloc_tag[lane];
            b_alloc_ftq_idx = alloc_ftq_idx[lane];
            b_alloc_pc_off  = alloc_pc_off[lane];
            b_alloc_count   = alloc_num_uops[lane];
            b_alloc_exc     = alloc_exc[lane];
            b_alloc_closed  = !alloc_open[lane];
          end
        end
      end

      // Completion update masks merged cleanly per row inside this bank.
      logic [B_ROWS-1:0]   b_cmp_hit_row;
      logic [MAX_UOPS-1:0] b_cmp_mask_row [0:B_ROWS-1];
      logic [B_ROWS-1:0]   b_cmp_exc_row;

      always_comb begin : p_bank_cmp_merge
        b_cmp_hit_row = '0;
        b_cmp_exc_row = '0;
        for (int unsigned r = 0; r < B_ROWS; r++) begin
          b_cmp_mask_row[r] = '0;
        end
        if (!flush_valid) begin
          if (cmp_accepted && (cmp_bank == B_IDX_W'(b))) begin
            b_cmp_hit_row[cmp_row]           = 1'b1;
            b_cmp_mask_row[cmp_row][cmp_uop] = 1'b1;
            if (cmp_exc) b_cmp_exc_row[cmp_row] = 1'b1;
          end
          if (cmp1_accepted && (cmp1_bank == B_IDX_W'(b))) begin
            b_cmp_hit_row[cmp1_row]            = 1'b1;
            b_cmp_mask_row[cmp1_row][cmp1_uop] = 1'b1;
            if (cmp1_exc) b_cmp_exc_row[cmp1_row] = 1'b1;
          end
          if (EXTRA_CMP > 0) begin
            for (int p = 0; p < int'(EXTRA_CMP); p++) begin
              if (cmpx_accepted[p] && (cmpx_bank[p] == B_IDX_W'(b))) begin
                b_cmp_hit_row[cmpx_row[p]] = 1'b1;
                b_cmp_mask_row[cmpx_row[p]][cmpx_uop[p*UOP_W +: UOP_W]] = 1'b1;
                if (cmpx_exc[p]) b_cmp_exc_row[cmpx_row[p]] = 1'b1;
              end
            end
          end
        end
      end

      // Clock-only unreset payload storage for bank `b`.
      // Single-write-port alloc-only arrays stay clean 1W register banks;
      // multi-event packed bit-vectors (`b_done`, `b_exc`, `b_closed`) update
      // directly per row without multi-port memory priority pyramids.
      always_ff @(posedge clk) begin : p_bank_alloc_payload
        if (b_alloc_en) begin
          b_gen[b_alloc_row]     <= b_alloc_gen;
          b_tag[b_alloc_row]     <= b_alloc_tag;
          b_ftq_idx[b_alloc_row] <= b_alloc_ftq_idx;
          b_pc_off[b_alloc_row]  <= b_alloc_pc_off;
          b_count[b_alloc_row]   <= b_alloc_count;
        end
      end

      always_ff @(posedge clk) begin : p_bank_status_payload
        for (int unsigned r = 0; r < B_ROWS; r++) begin
          logic row_alloc;
          logic row_close;
          row_alloc = b_alloc_en && (b_alloc_row == B_ROW_W'(r));
          row_close = close_ok && (close_bank == B_IDX_W'(b)) && (close_row == B_ROW_W'(r));
          if (row_alloc) begin
            b_done[r]   <= b_cmp_hit_row[r] ? b_cmp_mask_row[r] : {MAX_UOPS{1'b0}};
            b_exc[r]    <= b_alloc_exc || (b_cmp_hit_row[r] && b_cmp_exc_row[r]);
            b_closed[r] <= b_alloc_closed || row_close;
          end else begin
            if (b_cmp_hit_row[r]) begin
              b_done[r] <= b_done[r] | b_cmp_mask_row[r];
              if (b_cmp_exc_row[r]) b_exc[r] <= 1'b1;
            end
            if (row_close) begin
              b_closed[r] <= 1'b1;
            end
          end
        end
      end
    end

    // Rotate bank head reads back into architectural head-lane order.
    for (genvar lane = 0; lane < RET_LANES; lane++) begin : g_head_rot
      logic [B_IDX_W-1:0] lb;
      assign lb = head_bank + B_IDX_W'(lane);
      assign hv_gen[lane]     = bk_head_gen[lb];
      assign hv_tag[lane]     = bk_head_tag[lb];
      assign hv_ftq_idx[lane] = bk_head_ftq_idx[lb];
      assign hv_pc_off[lane]  = bk_head_pc_off[lb];
      assign hv_count[lane]   = bk_head_count[lb];
      assign hv_done[lane]    = bk_head_done[lb];
      assign hv_exc[lane]     = bk_head_exc[lb];
      assign hv_closed[lane]  = bk_head_closed[lb];
    end

    assign obs_slot_gen     = bk_obs_gen[obs_bank];
    assign obs_slot_tag     = bk_obs_tag[obs_bank];
    assign obs_slot_ftq_idx = bk_obs_ftq_idx[obs_bank];
    assign obs_slot_pc_off  = bk_obs_pc_off[obs_bank];
    assign obs_slot_count   = bk_obs_count[obs_bank];
    assign obs_slot_done    = bk_obs_done[obs_bank];
    assign obs_slot_exc     = bk_obs_exc[obs_bank];
    assign obs_slot_closed  = bk_obs_closed[obs_bank];

    assign rd_slot_ftq_idx  = bk_rd_ftq_idx[rd_bank];
    assign rd_slot_pc_off   = bk_rd_pc_off[rd_bank];

    assign close_slot_gen   = bk_close_gen[close_bank];
    assign cmp_slot_gen     = bk_cmp_gen[cmp_bank];
    assign cmp_slot_count   = bk_cmp_count[cmp_bank];
    assign cmp_slot_done    = bk_cmp_done[cmp_bank];
    assign cmp1_slot_gen    = bk_cmp1_gen[cmp1_bank];
    assign cmp1_slot_count  = bk_cmp1_count[cmp1_bank];
    assign cmp1_slot_done   = bk_cmp1_done[cmp1_bank];

    for (genvar p = 0; p < ECMP_N; p++) begin : g_cmpx_sel
      assign cmpx_slot_gen[p]   = bk_cmpx_gen[p][cmpx_bank[p]];
      assign cmpx_slot_count[p] = bk_cmpx_count[p][cmpx_bank[p]];
      assign cmpx_slot_done[p]  = bk_cmpx_done[p][cmpx_bank[p]];
    end
  end else begin : g_flat
    logic [GEN_W-1:0]     slot_gen     [0:ROB_ENTRIES-1];
    logic [TAG_W-1:0]     slot_tag     [0:ROB_ENTRIES-1];
    logic [FTQ_IDX_W-1:0] slot_ftq_idx [0:ROB_ENTRIES-1];
    logic [PC_OFF_W-1:0]  slot_pc_off  [0:ROB_ENTRIES-1];
    logic [CNT_W-1:0]     slot_count   [0:ROB_ENTRIES-1];
    logic [MAX_UOPS-1:0]  slot_done    [0:ROB_ENTRIES-1];
    logic                 slot_exc     [0:ROB_ENTRIES-1];
    logic                 slot_closed  [0:ROB_ENTRIES-1];

    for (genvar lane = 0; lane < RET_LANES; lane++) begin : g_flat_head
      assign hv_gen[lane]     = slot_gen[head_cursor[lane]];
      assign hv_tag[lane]     = slot_tag[head_cursor[lane]];
      assign hv_ftq_idx[lane] = slot_ftq_idx[head_cursor[lane]];
      assign hv_pc_off[lane]  = slot_pc_off[head_cursor[lane]];
      assign hv_count[lane]   = slot_count[head_cursor[lane]];
      assign hv_done[lane]    = slot_done[head_cursor[lane]];
      assign hv_exc[lane]     = slot_exc[head_cursor[lane]];
      assign hv_closed[lane]  = slot_closed[head_cursor[lane]];
    end

    assign obs_slot_gen     = slot_gen[obs_idx_s];
    assign obs_slot_tag     = slot_tag[obs_idx_s];
    assign obs_slot_ftq_idx = slot_ftq_idx[obs_idx_s];
    assign obs_slot_pc_off  = slot_pc_off[obs_idx_s];
    assign obs_slot_count   = slot_count[obs_idx_s];
    assign obs_slot_done    = slot_done[obs_idx_s];
    assign obs_slot_exc     = slot_exc[obs_idx_s];
    assign obs_slot_closed  = slot_closed[obs_idx_s];

    assign rd_slot_ftq_idx  = slot_ftq_idx[rd_idx_s];
    assign rd_slot_pc_off   = slot_pc_off[rd_idx_s];

    assign close_slot_gen   = slot_gen[close_idx];
    assign cmp_slot_gen     = slot_gen[cmp_idx];
    assign cmp_slot_count   = slot_count[cmp_idx];
    assign cmp_slot_done    = slot_done[cmp_idx];
    assign cmp1_slot_gen    = slot_gen[cmp1_idx];
    assign cmp1_slot_count  = slot_count[cmp1_idx];
    assign cmp1_slot_done   = slot_done[cmp1_idx];

    for (genvar p = 0; p < ECMP_N; p++) begin : g_flat_cmpx
      if (EXTRA_CMP > 0) begin : g_en
        assign cmpx_slot_gen[p]   = slot_gen[cmpx_idx[p]];
        assign cmpx_slot_count[p] = slot_count[cmpx_idx[p]];
        assign cmpx_slot_done[p]  = slot_done[cmpx_idx[p]];
      end else begin : g_dis
        assign cmpx_slot_gen[p]   = '0;
        assign cmpx_slot_count[p] = '0;
        assign cmpx_slot_done[p]  = '0;
      end
    end

    logic [ROB_ENTRIES-1:0] f_cmp_hit_slot;
    logic [MAX_UOPS-1:0]    f_cmp_mask_slot [0:ROB_ENTRIES-1];
    logic [ROB_ENTRIES-1:0] f_cmp_exc_slot;

    always_comb begin : p_flat_cmp_merge
      f_cmp_hit_slot = '0;
      f_cmp_exc_slot = '0;
      for (int unsigned s = 0; s < ROB_ENTRIES; s++) begin
        f_cmp_mask_slot[s] = '0;
      end
      if (!flush_valid) begin
        if (cmp_accepted) begin
          f_cmp_hit_slot[cmp_idx]           = 1'b1;
          f_cmp_mask_slot[cmp_idx][cmp_uop] = 1'b1;
          if (cmp_exc) f_cmp_exc_slot[cmp_idx] = 1'b1;
        end
        if (cmp1_accepted) begin
          f_cmp_hit_slot[cmp1_idx]            = 1'b1;
          f_cmp_mask_slot[cmp1_idx][cmp1_uop] = 1'b1;
          if (cmp1_exc) f_cmp_exc_slot[cmp1_idx] = 1'b1;
        end
        if (EXTRA_CMP > 0) begin
          for (int p = 0; p < int'(EXTRA_CMP); p++) begin
            if (cmpx_accepted[p]) begin
              f_cmp_hit_slot[cmpx_idx[p]] = 1'b1;
              f_cmp_mask_slot[cmpx_idx[p]][cmpx_uop[p*UOP_W +: UOP_W]] = 1'b1;
              if (cmpx_exc[p]) f_cmp_exc_slot[cmpx_idx[p]] = 1'b1;
            end
          end
        end
      end
    end

    // Clock-only unreset payload storage for flat fallback geometry.
    always_ff @(posedge clk) begin : p_flat_payload
      for (int unsigned lane = 0; lane < ALLOC_LANES; lane++) begin
        if (alloc_ok[lane]) begin
          slot_gen[alloc_index[lane]]     <= alloc_gen[lane];
          slot_tag[alloc_index[lane]]     <= alloc_tag[lane];
          slot_ftq_idx[alloc_index[lane]] <= alloc_ftq_idx[lane];
          slot_pc_off[alloc_index[lane]]  <= alloc_pc_off[lane];
          slot_count[alloc_index[lane]]   <= alloc_num_uops[lane];
          slot_done[alloc_index[lane]]    <= '0;
          slot_exc[alloc_index[lane]]     <= alloc_exc[lane];
          slot_closed[alloc_index[lane]]  <= !alloc_open[lane];
        end
      end
      if (close_ok) begin
        slot_closed[close_idx] <= 1'b1;
      end
      for (int unsigned s = 0; s < ROB_ENTRIES; s++) begin
        if (f_cmp_hit_slot[s]) begin
          slot_done[s] <= slot_done[s] | f_cmp_mask_slot[s];
          if (f_cmp_exc_slot[s]) slot_exc[s] <= 1'b1;
        end
      end
    end
  end

  // -------------------------------------------------------------- head view
  // One implementation of completion/readiness for every head position.
  for (genvar lane = 0; lane < RET_LANES; lane++) begin : g_head
    logic [MAX_UOPS-1:0] raw_done;
    assign raw_done = hv_done[lane] & ExpectedMask(hv_count[lane]);
    assign head_valid[lane] = (int'(occ_cnt) > lane) &&
                              slot_valid[head_cursor[lane]];
    assign head_index[lane] = head_cursor[lane];
    assign head_done_mask[lane] = head_valid[lane] ? raw_done : '0;
    assign head_done_cnt[lane] = PopCount(head_done_mask[lane]);
    assign head_gen[lane] = head_valid[lane] ? hv_gen[lane] : '0;
    assign head_tag[lane] = head_valid[lane] ? hv_tag[lane] : '0;
    assign head_pc[lane] = head_valid[lane]
                             ? {ftq_base_q[hv_ftq_idx[lane]], hv_pc_off[lane]}
                             : {XLEN{1'b0}};
    assign head_num_uops[lane] = head_valid[lane] ? hv_count[lane] : '0;
    assign head_exc[lane] = head_valid[lane] && hv_exc[lane];
    assign head_closed[lane] = head_valid[lane] && hv_closed[lane];
`ifdef MOSAIC_ROB_MUTANT_COMPLETE_ON_ANY_BIT
    // Preserve the original head-only mutation.
    assign head_complete[lane] = head_valid[lane] &&
        ((lane == 0) ? (raw_done != '0)
                     : (raw_done == ExpectedMask(hv_count[lane])));
`else
    assign head_complete[lane] = head_valid[lane] &&
        (raw_done == ExpectedMask(hv_count[lane]));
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
  assign obs_valid     = slot_valid[obs_idx_s];
  assign obs_gen       = obs_valid ? obs_slot_gen : {GEN_W{1'b0}};
  assign obs_tag       = obs_valid ? obs_slot_tag : {TAG_W{1'b0}};
  assign obs_pc        = obs_valid ? {ftq_base_q[obs_slot_ftq_idx], obs_slot_pc_off} : {XLEN{1'b0}};
  assign obs_num_uops  = obs_valid ? obs_slot_count : {CNT_W{1'b0}};
  assign obs_done_mask = obs_valid ? (obs_slot_done & ExpectedMask(obs_slot_count))
                                   : {MAX_UOPS{1'b0}};
  assign obs_done_cnt  = PopCount(obs_done_mask);
  assign obs_exc       = obs_valid && obs_slot_exc;
  assign obs_closed    = obs_valid && obs_slot_closed;

  // The functional PC read (I-060). Ungated on validity on purpose: the caller
  // reads the slot of a load it is currently serving, and that slot is live by
  // construction (the load has not completed, so it cannot have retired). A
  // caller that read a dead slot would be asking about an instruction that no
  // longer exists, and no locality decision could be about it.
  assign rd_pc_o = {ftq_base_q[rd_slot_ftq_idx], rd_slot_pc_off};

  // ------------------------------------------------------ FTQ next-state prep
  logic [FTQ_SLOTS-1:0]   ftq_ret_young;
  logic [FTQ_SLOTS-1:0]   ftq_ret_old;
  logic [FTQ_SLOTS-1:0]   ftq_alloc_hit;
  logic [FTQ_SLOTS-1:0]   ftq_alloc_is_new;
  logic [ROB_INDEX_W-1:0] ftq_alloc_first_idx [0:FTQ_SLOTS-1];
  logic [ROB_INDEX_W-1:0] ftq_alloc_last_idx  [0:FTQ_SLOTS-1];
  logic [PC_BASE_W-1:0]   ftq_alloc_new_base  [0:FTQ_SLOTS-1];

  // Compact pool-rank write muxes: at most ALLOC_LANES brand-new bases are
  // written per cycle, one per free-pool rank k, eliminating FTQ_SLOTS x
  // ALLOC_LANES wide base muxes.
  logic                 pool_wr_v    [0:ALLOC_LANES-1];
  logic [PC_BASE_W-1:0] pool_wr_base [0:ALLOC_LANES-1];

  always_comb begin : p_ftq_pool_wr
    for (int unsigned k = 0; k < ALLOC_LANES; k++) begin
      pool_wr_v[k]    = 1'b0;
      pool_wr_base[k] = '0;
      for (int unsigned lane = k; lane < ALLOC_LANES; lane++) begin
        if (alloc_ftq_new[lane] && (alloc_ftq_rk[lane] == RANK_W'(k))) begin
          pool_wr_v[k]    = 1'b1;
          pool_wr_base[k] = alloc_pc_base[lane];
        end
      end
    end
  end

  always_comb begin : p_ftq_next
    ftq_ret_young    = '0;
    ftq_ret_old      = '0;
    ftq_alloc_hit    = '0;
    ftq_alloc_is_new = '0;
    for (int unsigned f = 0; f < FTQ_SLOTS; f++) begin
      logic [ALLOC_LANES-1:0] lane_hit_m;
      logic                   first_seen_v;
      ftq_alloc_first_idx[f] = '0;
      ftq_alloc_last_idx[f]  = '0;
      ftq_alloc_new_base[f]  = '0;
      lane_hit_m             = '0;
      first_seen_v           = 1'b0;
      for (int unsigned r = 0; r < RET_LANES; r++) begin
        if (retire_ack[r]) begin
          if (ftq_valid_q[f] && (head_cursor[r] == ftq_youngest_idx_q[f])) begin
            ftq_ret_young[f] = 1'b1;
          end
          if (ftq_valid_q[f] && ftq_oldest_alive_q[f] &&
              (head_cursor[r] == ftq_oldest_idx_q[f])) begin
            ftq_ret_old[f] = 1'b1;
          end
        end
      end
      for (int unsigned k = 0; k < ALLOC_LANES; k++) begin
        if (pool_wr_v[k] && ftq_pool_oh_c[k][f]) begin
          ftq_alloc_is_new[f]   = 1'b1;
          ftq_alloc_new_base[f] = pool_wr_base[k];
        end
      end
      for (int unsigned lane = 0; lane < ALLOC_LANES; lane++) begin
        lane_hit_m[lane] = alloc_ok[lane] &&
                           (ftq_cam_hit_oh[lane][f] ||
                            (!ftq_cam_hit[lane] && ftq_pool_oh_c[alloc_eff_rk[lane]][f]));
        if (lane_hit_m[lane]) begin
          if (!first_seen_v) begin
            first_seen_v           = 1'b1;
            ftq_alloc_first_idx[f] = alloc_wr_idx[lane];
          end
          ftq_alloc_last_idx[f] = alloc_wr_idx[lane];
        end
      end
      ftq_alloc_hit[f] = |lane_hit_m;
    end
  end

  // Clock-only unreset FTQ payload storage (base PCs & slot watermarks).
  always_ff @(posedge clk) begin : p_ftq_payload
    if (!flush_valid) begin
      if (pflush_eff) begin
        if (pflush_keep_cnt != {OCC_W{1'b0}}) begin
          for (int unsigned f = 0; f < FTQ_SLOTS; f++) begin
            if (ftq_valid_q[f] &&
                !(ftq_oldest_alive_q[f] && pflush_kill[ftq_oldest_idx_q[f]]) &&
                pflush_kill[ftq_youngest_idx_q[f]]) begin
              ftq_youngest_idx_q[f] <= pflush_keep_idx_s;
            end
          end
        end
      end else begin
        for (int unsigned f = 0; f < FTQ_SLOTS; f++) begin
          if (ftq_alloc_is_new[f]) begin
            ftq_base_q[f] <= ftq_alloc_new_base[f];
          end
          if (ftq_alloc_hit[f]) begin
            ftq_youngest_idx_q[f] <= ftq_alloc_last_idx[f];
            if (!ftq_valid_q[f] || ftq_ret_young[f]) begin
              ftq_oldest_idx_q[f] <= ftq_alloc_first_idx[f];
            end
          end
        end
      end
    end
  end

  // -------------------------------------------------------------- next state
  // Occupancy is computed once, from a single copy of the pre-edge value, with
  // explicit priority. One statement doing `occ_cnt + 1` and another doing
  // `occ_cnt - 1` would make the result depend on the simulator's ordering of
  // two non-blocking assignments to the same element -- correct in one
  // simulator and not in another, which is exactly the class of defect this
  // testbench cannot see.
  logic [OCC_W-1:0] occ_cnt_next;
  always_comb begin : p_occ_next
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
  always_comb begin : p_ptr_next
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
      if (IDX_NEVER_TRUNCATES) begin
        head_ptr_next = head_ptr + retire_count[ROB_INDEX_W-1:0];
      end else begin
        head_ptr_next = head_ptr;
        for (int unsigned lane = 0; lane < RET_LANES; lane++)
          if (retire_ack[lane]) head_ptr_next = NextIdx(head_ptr_next);
      end
      alloc_ptr_next = alloc_cursor[ALLOC_LANES];
    end
  end

  // Parallel bitmasks for `slot_valid` and FTQ control vectors (avoids serial
  // bit-by-bit `$procmux` chains inside `always_ff`).
  logic [ROB_ENTRIES-1:0] slot_alloc_set_mask;
  logic [ROB_ENTRIES-1:0] slot_retire_clr_mask;
  logic [FTQ_SLOTS-1:0]   ftq_valid_next;
  logic [FTQ_SLOTS-1:0]   ftq_oldest_alive_next;

  always_comb begin : p_ctrl_masks
    slot_alloc_set_mask   = '0;
    slot_retire_clr_mask  = '0;
    ftq_valid_next        = ftq_valid_q;
    ftq_oldest_alive_next = ftq_oldest_alive_q;

    for (int unsigned lane = 0; lane < ALLOC_LANES; lane++) begin
      if (alloc_ok[lane]) slot_alloc_set_mask[alloc_wr_idx[lane]] = 1'b1;
    end
    for (int unsigned lane = 0; lane < RET_LANES; lane++) begin
      if (retire_ack[lane]) slot_retire_clr_mask[head_cursor[lane]] = 1'b1;
    end

    if (flush_valid) begin
      ftq_valid_next        = '0;
      ftq_oldest_alive_next = '0;
    end else if (pflush_eff) begin
      if (pflush_keep_cnt == {OCC_W{1'b0}}) begin
        ftq_valid_next        = '0;
        ftq_oldest_alive_next = '0;
      end else begin
        for (int unsigned f = 0; f < FTQ_SLOTS; f++) begin
          if (ftq_valid_q[f] && ftq_oldest_alive_q[f] && pflush_kill[ftq_oldest_idx_q[f]]) begin
            ftq_valid_next[f]        = 1'b0;
            ftq_oldest_alive_next[f] = 1'b0;
          end
        end
      end
    end else begin
      for (int unsigned f = 0; f < FTQ_SLOTS; f++) begin
        if (ftq_alloc_hit[f]) begin
          ftq_valid_next[f] = 1'b1;
          if (!ftq_valid_q[f] || ftq_ret_young[f]) begin
            ftq_oldest_alive_next[f] = 1'b1;
          end else if (ftq_ret_old[f]) begin
            ftq_oldest_alive_next[f] = 1'b0;
          end
        end else if (ftq_valid_q[f]) begin
          if (ftq_ret_young[f]) begin
            ftq_valid_next[f]        = 1'b0;
            ftq_oldest_alive_next[f] = 1'b0;
          end else if (ftq_ret_old[f]) begin
            ftq_oldest_alive_next[f] = 1'b0;
          end
        end
      end
    end
  end

  // Pre-compute next cycle's ALLOC_LANES-slot FTQ free pool for registration.
  always_comb begin : p_ftq_free_pool_next
    logic [FTQ_SLOTS-1:0] free_bits_n;
    logic [FTQ_CNT_W-1:0] free_rank_n [0:FTQ_SLOTS-1];
    logic [FTQ_CNT_W-1:0] total_free_n;
    logic [FTQ_IDX_W-1:0] rank_idx_n  [0:ALLOC_LANES-1];
    free_bits_n = ~ftq_valid_next;

    for (int unsigned f = 0; f < FTQ_SLOTS; f++) begin
      logic [FTQ_CNT_W-1:0] sum_lo;
      logic [FTQ_CNT_W-1:0] sum_hi;
      sum_lo = '0;
      sum_hi = '0;
      for (int unsigned j = 0; j < f; j++) begin
        if ((2 * j) < FTQ_SLOTS) sum_lo = sum_lo + FTQ_CNT_W'(free_bits_n[j]);
        else                     sum_hi = sum_hi + FTQ_CNT_W'(free_bits_n[j]);
      end
      free_rank_n[f] = sum_lo + sum_hi;
    end
    total_free_n = free_rank_n[FTQ_SLOTS-1] + FTQ_CNT_W'(free_bits_n[FTQ_SLOTS-1]);

    for (int unsigned k = 0; k < ALLOC_LANES; k++) begin
      rank_idx_n[k] = '0;
      for (int unsigned f = 0; f < FTQ_SLOTS; f++) begin
        if (free_bits_n[f] && (free_rank_n[f] == FTQ_CNT_W'(k))) begin
          rank_idx_n[k] = rank_idx_n[k] | FTQ_IDX_W'(f);
        end
      end
    end

    if (flush_valid) begin
      ftq_free_cnt_next = FTQ_CNT_W'(FTQ_SLOTS);
      for (int unsigned k = 0; k < ALLOC_LANES; k++) begin
        ftq_pool_v_next[k]   = (k < FTQ_SLOTS);
        ftq_pool_idx_next[k] = (k < FTQ_SLOTS) ? FTQ_IDX_W'(k) : {FTQ_IDX_W{1'b0}};
      end
    end else begin
      ftq_free_cnt_next = total_free_n;
      for (int unsigned k = 0; k < ALLOC_LANES; k++) begin
        ftq_pool_v_next[k]   = (total_free_n > FTQ_CNT_W'(k));
        ftq_pool_idx_next[k] = rank_idx_n[k];
      end
    end
  end

  always_ff @(posedge clk) begin : p_rob_ctrl
    if (rst) begin
      // Control state only. Every descriptor and FTQ payload array lives in
      // clock-only unreset blocks above.
      slot_valid         <= {ROB_ENTRIES{1'b0}};
      ftq_valid_q        <= {FTQ_SLOTS{1'b0}};
      ftq_oldest_alive_q <= {FTQ_SLOTS{1'b0}};
      ftq_free_cnt_q     <= FTQ_CNT_W'(FTQ_SLOTS);
      for (int unsigned k = 0; k < ALLOC_LANES; k++) begin
        ftq_pool_v_q[k]   <= (k < FTQ_SLOTS);
        ftq_pool_idx_q[k] <= (k < FTQ_SLOTS) ? FTQ_IDX_W'(k) : {FTQ_IDX_W{1'b0}};
      end
      head_ptr           <= {ROB_INDEX_W{1'b0}};
      alloc_ptr          <= {ROB_INDEX_W{1'b0}};
      occ_cnt            <= {OCC_W{1'b0}};
      alloc_total        <= 32'd0;
      retired_total      <= 32'd0;
      squashed_total     <= 32'd0;
      gen_counter        <= 32'd0;
    end else begin
      if (flush_valid) begin
        slot_valid <= {ROB_ENTRIES{1'b0}};
      end else begin
        slot_valid <= (slot_valid | slot_alloc_set_mask) & ~slot_retire_clr_mask & ~pflush_kill;
      end
      ftq_valid_q        <= ftq_valid_next;
      ftq_oldest_alive_q <= ftq_oldest_alive_next;
      ftq_free_cnt_q     <= ftq_free_cnt_next;
      for (int unsigned k = 0; k < ALLOC_LANES; k++) begin
        ftq_pool_v_q[k]   <= ftq_pool_v_next[k];
        ftq_pool_idx_q[k] <= ftq_pool_idx_next[k];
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
  logic [OCC_W-1:0]      rob_free_raw;
  logic [FREE_CMP_W-1:0] rob_free_ext;
  logic [FREE_CMP_W-1:0] ftq_free_ext;

  assign rob_free_raw     = OCC_W'(ROB_ENTRIES) - occ_cnt;
  assign rob_free_ext     = FREE_CMP_W'(rob_free_raw);
  assign ftq_free_ext     = FREE_CMP_W'(ftq_free_cnt_q);
  assign o_head_ptr       = head_ptr;
  assign o_alloc_ptr      = alloc_ptr;
  assign o_occupied       = occ_cnt;
  assign o_free           = (ftq_free_cnt_q >= FTQ_CNT_W'(ALLOC_LANES))
                              ? rob_free_raw
                              : ((rob_free_ext < ftq_free_ext)
                                   ? rob_free_raw : ftq_free_ext[OCC_W-1:0]);
  assign o_alloc_total    = alloc_total;
  assign o_retired_total  = retired_total;
  assign o_squashed_total = squashed_total;
  assign o_gen_counter    = gen_counter;
  end else begin : g_smt
    // =========================================================================
    // True Shared-Core 2-Way SMT Partitioned ROB (NUM_THREADS == 2):
    //   * Splits `ROB_ENTRIES` into 2 independent half-partitions of
    //     `HALF_E = ROB_ENTRIES / 2` slots (Thread 0: `[0 .. HALF_E-1]`,
    //     Thread 1: `[HALF_E .. ROB_ENTRIES-1]`) sharing the same banked
    //     descriptor storage and FTQ base-PC table (`+0` extra payload FFs!).
    //   * Independent per-thread `head_ptr_t`, `alloc_ptr_t`, `occ_cnt_t`,
    //     full-flush (`flush_t`), partial-flush (`pflush_t`), and partitioned
    //     FTQ free pools guarantee that flushing Thread `t` NEVER disturbs
    //     Thread `1-t`'s live slots, watermarks, completions, or retirement!
    //   * Exposes `{16'(t1_occ), 16'(t0_occ)}` on `o_gen_counter` when
    //     `smt_occ_pack_en_i == 1` for zero-latency ICOUNT fetch arbitration.
    // =========================================================================
    localparam int unsigned HALF_E       = ROB_ENTRIES / 2;
    localparam int unsigned PART_IDX_W   = (ROB_INDEX_W > 1) ? (ROB_INDEX_W - 1) : 1;
    localparam int unsigned PART_OCC_W   = $clog2(HALF_E + 1);
    localparam int unsigned FTQ_HALF     = FTQ_SLOTS / 2;
    localparam int unsigned FTQ_H_CNT_W  = $clog2(FTQ_HALF + 1);
    localparam int unsigned P_FREE_CMP_W = (PART_OCC_W > FTQ_H_CNT_W) ? PART_OCC_W : FTQ_H_CNT_W;
    localparam bit          SMT_BANKED   = USE_BANKING && (HALF_E >= (2 * B_CNT));
    localparam int unsigned HB_ROWS      = SMT_BANKED ? (B_ROWS / 2) : 1;
    localparam int unsigned HB_ROW_W     = (HB_ROWS <= 1) ? 1 : $clog2(HB_ROWS);

    // Control state (synchronously reset).
    logic [ROB_ENTRIES-1:0] slot_valid;
    logic [PART_IDX_W-1:0]  head_ptr_t  [0:1];
    logic [PART_IDX_W-1:0]  alloc_ptr_t [0:1];
    logic [PART_OCC_W-1:0]  occ_cnt_t   [0:1];

    logic [31:0] alloc_total;
    logic [31:0] retired_total;
    logic [31:0] squashed_total;
    logic [31:0] gen_counter;

    // Partitioned FTQ base-PC table (same total FTQ_SLOTS: 0..FTQ_HALF-1 = T0,
    // FTQ_HALF..FTQ_SLOTS-1 = T1; +0 extra base/watermark FFs!).
    logic [FTQ_SLOTS-1:0]                  ftq_valid_q;
    logic [FTQ_SLOTS-1:0]                  ftq_oldest_alive_q;
    logic [FTQ_SLOTS-1:0][PC_BASE_W-1:0]   ftq_base_q;
    logic [FTQ_SLOTS-1:0][ROB_INDEX_W-1:0] ftq_oldest_idx_q;
    logic [FTQ_SLOTS-1:0][ROB_INDEX_W-1:0] ftq_youngest_idx_q;

    logic                   ftq_pool_v_t_q      [0:1][0:ALLOC_LANES-1];
    logic [FTQ_IDX_W-1:0]   ftq_pool_idx_t_q    [0:1][0:ALLOC_LANES-1];
    logic [FTQ_H_CNT_W-1:0] ftq_free_cnt_t_q    [0:1];
    logic                   ftq_pool_v_t_next   [0:1][0:ALLOC_LANES-1];
    logic [FTQ_IDX_W-1:0]   ftq_pool_idx_t_next [0:1][0:ALLOC_LANES-1];
    logic [FTQ_H_CNT_W-1:0] ftq_free_cnt_t_next [0:1];
    logic [FTQ_SLOTS-1:0]   ftq_pool_oh_c       [0:ALLOC_LANES-1];

    logic at_c, rt_c, st_c;
    assign at_c = alloc_tid_i[0];
    assign rt_c = ret_tid_i[0];
    assign st_c = status_tid_i[0];

    /* verilator lint_off UNUSEDSIGNAL */
    wire unused_pf_keep_msb_c = pflush_keep_idx_s[ROB_INDEX_W-1];
    /* verilator lint_on UNUSEDSIGNAL */

    // -------------------------------------------- per-thread flush & pflush
    logic [1:0]             flush_t_c;
    logic [1:0]             pflush_t_c;
    logic [PART_OCC_W-1:0]  pflush_keep_cnt_t_c   [0:1];
    logic [PART_OCC_W-1:0]  pflush_squash_cnt_t_c [0:1];
    logic [ROB_ENTRIES-1:0] flush_kill_c;
    logic [ROB_ENTRIES-1:0] pflush_kill_c;
    logic [ROB_ENTRIES-1:0] slot_killed_c;

    always_comb begin : p_smt_flush_eval
      for (int unsigned t = 0; t < 2; t++) begin
        logic [PART_IDX_W-1:0] pf_dist_v;
        logic [PART_OCC_W-1:0] keep_raw_v;
        flush_t_c[t]  = flush_valid && (flush_all_i || !ROB_ISOLATE_TID || (flush_tid_i[0] == t[0]));
        pflush_t_c[t] = partial_flush_valid && !flush_t_c[t] &&
                        (!ROB_ISOLATE_TID || (pflush_tid_i[0] == t[0]));
        pf_dist_v     = pflush_keep_idx_s[PART_IDX_W-1:0] - head_ptr_t[t];
        keep_raw_v    = {1'b0, pf_dist_v} + PART_OCC_W'(1);
        pflush_keep_cnt_t_c[t]   = (keep_raw_v <= occ_cnt_t[t]) ? keep_raw_v : occ_cnt_t[t];
        pflush_squash_cnt_t_c[t] = pflush_t_c[t] ? (occ_cnt_t[t] - pflush_keep_cnt_t_c[t])
                                                 : {PART_OCC_W{1'b0}};
        for (int unsigned ls = 0; ls < HALF_E; ls++) begin
          logic [ROB_INDEX_W-1:0] gidx_v;
          logic [PART_IDX_W-1:0]  s_dist_v;
          gidx_v                 = {t[0], PART_IDX_W'(ls)};
          s_dist_v               = PART_IDX_W'(ls) - head_ptr_t[t];
          flush_kill_c[gidx_v]   = flush_t_c[t] && slot_valid[gidx_v];
          pflush_kill_c[gidx_v]  = pflush_t_c[t] && slot_valid[gidx_v] &&
                                   ({1'b0, s_dist_v} >= pflush_keep_cnt_t_c[t]);
          slot_killed_c[gidx_v]  = flush_kill_c[gidx_v] || pflush_kill_c[gidx_v];
        end
      end
    end

    // ----------------------------------------- FTQ CAM (scoped to alloc_tid_i)
    logic [PC_BASE_W-1:0] alloc_pc_base  [0:ALLOC_LANES-1];
    logic [PC_OFF_W-1:0]  alloc_pc_off   [0:ALLOC_LANES-1];
    logic [FTQ_SLOTS-1:0] ftq_cam_hit_oh [0:ALLOC_LANES-1];
    logic                 ftq_cam_hit    [0:ALLOC_LANES-1];
    logic [FTQ_IDX_W-1:0] ftq_cam_idx    [0:ALLOC_LANES-1];

    always_comb begin : p_smt_ftq_pool_oh
      for (int unsigned k = 0; k < ALLOC_LANES; k++) begin
        logic                   pv_v;
        logic [FTQ_IDX_W-1:0]   pi_v;
        pv_v             = at_c ? ftq_pool_v_t_q[1][k]   : ftq_pool_v_t_q[0][k];
        pi_v             = at_c ? ftq_pool_idx_t_q[1][k] : ftq_pool_idx_t_q[0][k];
        ftq_pool_oh_c[k] = '0;
        if (pv_v) ftq_pool_oh_c[k][pi_v] = 1'b1;
      end
    end

    always_comb begin : p_smt_ftq_cam
      for (int unsigned lane = 0; lane < ALLOC_LANES; lane++) begin
        logic [FTQ_SLOTS-1:0] hit_oh;
        logic [FTQ_IDX_W-1:0] idx_or;
        alloc_pc_base[lane] = alloc_pc[lane][XLEN-1:PC_OFF_W];
        alloc_pc_off[lane]  = alloc_pc[lane][PC_OFF_W-1:0];
        hit_oh              = '0;
        idx_or              = '0;
        for (int unsigned f = 0; f < FTQ_SLOTS; f++) begin
          logic f_in_part_v;
          f_in_part_v = at_c ? (f >= FTQ_HALF) : (f < FTQ_HALF);
          hit_oh[f]   = f_in_part_v && ftq_valid_q[f] && (ftq_base_q[f] == alloc_pc_base[lane]);
          if (hit_oh[f]) idx_or = idx_or | FTQ_IDX_W'(f);
        end
        ftq_cam_hit_oh[lane] = hit_oh;
        ftq_cam_hit[lane]    = |hit_oh;
        ftq_cam_idx[lane]    = idx_or;
      end
    end

    // -------------------------------------------------------------- allocate
    logic [PART_IDX_W-1:0]  alloc_part_cur [0:ALLOC_LANES];
    logic [ROB_INDEX_W-1:0] alloc_wr_idx   [0:ALLOC_LANES-1];
    logic [FTQ_IDX_W-1:0]   alloc_ftq_idx  [0:ALLOC_LANES-1];
    logic                   alloc_ftq_new  [0:ALLOC_LANES-1];
    logic [RANK_W-1:0]      alloc_ftq_rk   [0:ALLOC_LANES-1];
    logic [RANK_W-1:0]      alloc_eff_rk   [0:ALLOC_LANES-1];
    logic [31:0]            alloc_count;
    logic [31:0]            retire_count;
    logic [PART_OCC_W-1:0]  at_occ_c;
    logic [PART_IDX_W-1:0]  at_alloc_ptr_c;
    logic                   at_flushing_c;

    assign at_occ_c       = at_c ? occ_cnt_t[1]   : occ_cnt_t[0];
    assign at_alloc_ptr_c = at_c ? alloc_ptr_t[1] : alloc_ptr_t[0];
    assign at_flushing_c  = flush_t_c[at_c] || pflush_t_c[at_c];
    assign alloc_full     = (at_occ_c == PART_OCC_W'(HALF_E));

    always_comb begin : p_smt_alloc_prefix
      logic [ALLOC_LANES-1:0] same_older_m [0:ALLOC_LANES-1];
      logic [RANK_W-1:0]      first_peer_v [0:ALLOC_LANES-1];
      logic                   need_new_v   [0:ALLOC_LANES-1];
      logic                   peer_hit_v   [0:ALLOC_LANES-1];
      logic [RANK_W-1:0]      peer_rk_v    [0:ALLOC_LANES-1];
      logic [RANK_W-1:0]      miss_rk_v    [0:ALLOC_LANES-1];
      logic [ALLOC_LANES-1:0] lane_self_ok;

      lane_self_ok = '0;
      for (int unsigned lane = 0; lane < ALLOC_LANES; lane++) begin
        logic found_v;
        logic [RANK_W-1:0] fp_v;
        same_older_m[lane] = '0;
        found_v            = 1'b0;
        fp_v               = '0;
        for (int unsigned p = 0; p < lane; p++) begin
          same_older_m[lane][p] = (alloc_pc_base[p] == alloc_pc_base[lane]);
          if (!found_v && same_older_m[lane][p]) begin
            found_v = 1'b1;
            fp_v    = RANK_W'(p);
          end
        end
        first_peer_v[lane] = fp_v;
        peer_hit_v[lane]   = !ftq_cam_hit[lane] && found_v;
        need_new_v[lane]   = !ftq_cam_hit[lane] && !found_v;
      end

      for (int unsigned lane = 0; lane < ALLOC_LANES; lane++) begin
        logic [RANK_W-1:0] rk_acc;
        rk_acc = '0;
        for (int unsigned p = 0; p < lane; p++) begin
          rk_acc = rk_acc + RANK_W'(need_new_v[p]);
        end
        miss_rk_v[lane] = rk_acc;
      end

      for (int unsigned lane = 0; lane < ALLOC_LANES; lane++) begin
        peer_rk_v[lane]    = miss_rk_v[first_peer_v[lane]];
        alloc_eff_rk[lane] = peer_hit_v[lane] ? peer_rk_v[lane] : miss_rk_v[lane];
      end

      for (int unsigned lane = 0; lane < ALLOC_LANES; lane++) begin
        logic room_v, bad_uops_v, ftq_avail_v;
        logic pool_v_k;
        logic [FTQ_IDX_W-1:0] pool_i_k;
        room_v               = (int'(at_occ_c) + int'(lane) < int'(HALF_E));
        bad_uops_v           = (alloc_num_uops[lane] == CNT_W'(0)) ||
                               (alloc_num_uops[lane] > CNT_W'(MAX_UOPS));
        alloc_bad_uops[lane] = bad_uops_v;
        pool_v_k             = at_c ? ftq_pool_v_t_q[1][miss_rk_v[lane]]
                                    : ftq_pool_v_t_q[0][miss_rk_v[lane]];
        pool_i_k             = at_c ? ftq_pool_idx_t_q[1][alloc_eff_rk[lane]]
                                    : ftq_pool_idx_t_q[0][alloc_eff_rk[lane]];
        ftq_avail_v          = !need_new_v[lane] || pool_v_k;
        lane_self_ok[lane]   = alloc_valid[lane] && room_v && !bad_uops_v &&
                               !at_flushing_c && ftq_avail_v;
        alloc_gen[lane]      = gen_counter[GEN_W-1:0] + GEN_W'(lane);
        alloc_ftq_rk[lane]   = miss_rk_v[lane];
        alloc_ftq_idx[lane]  = ftq_cam_hit[lane] ? ftq_cam_idx[lane] : pool_i_k;
      end

      for (int unsigned lane = 0; lane < ALLOC_LANES; lane++) begin
        logic prefix_ok_v, lane_ok_v;
        prefix_ok_v = 1'b1;
        for (int unsigned p = 0; p < lane; p++) begin
          prefix_ok_v = prefix_ok_v && lane_self_ok[p];
        end
        lane_ok_v           = prefix_ok_v && lane_self_ok[lane];
        alloc_ok[lane]      = lane_ok_v;
        alloc_ftq_new[lane] = lane_ok_v && need_new_v[lane];
        alloc_refused[lane] = alloc_valid[lane] && !at_flushing_c && !lane_ok_v;
      end
    end

    always_comb begin : p_smt_counts
      alloc_count  = 32'd0;
      retire_count = 32'd0;
      for (int unsigned lane = 0; lane < ALLOC_LANES; lane++)
        alloc_count += 32'(alloc_ok[lane]);
      for (int unsigned lane = 0; lane < RET_LANES; lane++)
        retire_count += 32'(retire_ack[lane]);
    end

    assign alloc_part_cur[0] = at_alloc_ptr_c;
    for (genvar lane = 0; lane < ALLOC_LANES; lane++) begin : g_smt_ac
      assign alloc_part_cur[lane+1] = alloc_ok[lane]
                                      ? (at_alloc_ptr_c + PART_IDX_W'(lane + 1))
                                      : (at_alloc_ptr_c + alloc_count[PART_IDX_W-1:0]);
      assign alloc_index[lane]      = {at_c, alloc_part_cur[lane]};
      assign alloc_wr_idx[lane]     = {at_c, at_alloc_ptr_c + PART_IDX_W'(lane)};
    end

    // ----------------------------------------- head cursors (for ret_tid_i)
    logic [PART_IDX_W-1:0]  rt_head_ptr_c;
    logic [PART_OCC_W-1:0]  rt_occ_c;
    logic                   rt_flushing_c;
    logic [ROB_INDEX_W-1:0] head_cursor [0:RET_LANES-1];

    assign rt_head_ptr_c = rt_c ? head_ptr_t[1] : head_ptr_t[0];
    assign rt_occ_c      = rt_c ? occ_cnt_t[1]  : occ_cnt_t[0];
    assign rt_flushing_c = flush_t_c[rt_c] || pflush_t_c[rt_c];
    for (genvar lane = 0; lane < RET_LANES; lane++) begin : g_smt_hc
      assign head_cursor[lane] = {rt_c, rt_head_ptr_c + PART_IDX_W'(lane)};
    end

    // ----------------------------------------- descriptor read views
    logic [GEN_W-1:0]     close_slot_gen;
    logic [GEN_W-1:0]     cmp_slot_gen, cmp1_slot_gen;
    logic [CNT_W-1:0]     cmp_slot_count, cmp1_slot_count;
    logic [MAX_UOPS-1:0]  cmp_slot_done, cmp1_slot_done;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [GEN_W-1:0]     cmpx_slot_gen   [0:ECMP_N-1];
    logic [CNT_W-1:0]     cmpx_slot_count [0:ECMP_N-1];
    logic [MAX_UOPS-1:0]  cmpx_slot_done  [0:ECMP_N-1];
    /* verilator lint_on UNUSEDSIGNAL */

    logic [GEN_W-1:0]     hv_gen     [0:RET_LANES-1];
    logic [TAG_W-1:0]     hv_tag     [0:RET_LANES-1];
    logic [FTQ_IDX_W-1:0] hv_ftq_idx [0:RET_LANES-1];
    logic [PC_OFF_W-1:0]  hv_pc_off  [0:RET_LANES-1];
    logic [CNT_W-1:0]     hv_count   [0:RET_LANES-1];
    logic [MAX_UOPS-1:0]  hv_done    [0:RET_LANES-1];
    logic                 hv_exc     [0:RET_LANES-1];
    logic                 hv_closed  [0:RET_LANES-1];

    logic [GEN_W-1:0]     obs_slot_gen;
    logic [TAG_W-1:0]     obs_slot_tag;
    logic [FTQ_IDX_W-1:0] obs_slot_ftq_idx;
    logic [PC_OFF_W-1:0]  obs_slot_pc_off;
    logic [CNT_W-1:0]     obs_slot_count;
    logic [MAX_UOPS-1:0]  obs_slot_done;
    logic                 obs_slot_exc;
    logic                 obs_slot_closed;
    logic [FTQ_IDX_W-1:0] rd_slot_ftq_idx;
    logic [PC_OFF_W-1:0]  rd_slot_pc_off;

    // --------------------------------------------------------- close & complete
    // Per-slot `slot_killed_c` ensures sibling completions STILL succeed while
    // the other thread flushes or partially flushes!
    assign close_ok    = close_valid && slot_valid[close_idx] &&
                         !slot_killed_c[close_idx] && (close_slot_gen == close_gen);
    assign close_stale = close_valid &&
                         !(slot_valid[close_idx] && !slot_killed_c[close_idx] &&
                           (close_slot_gen == close_gen));

    localparam int unsigned CMP_W = (CNT_W > UOP_W) ? CNT_W : UOP_W;
    logic cmp_slot_live, cmp1_slot_live;
    logic cmp_identifies, cmp1_identifies;
    logic cmp_uop_in_range, cmp1_uop_in_range;
    logic cmp_raw_ok_c, cmp1_raw_ok_c;
    logic cmp_already_set, cmp1_already_set;

    assign cmp_slot_live     = slot_valid[cmp_idx]  && !slot_killed_c[cmp_idx];
    assign cmp1_slot_live    = slot_valid[cmp1_idx] && !slot_killed_c[cmp1_idx];
    assign cmp_identifies    = cmp_slot_live  && (cmp_slot_gen  == cmp_gen);
    assign cmp1_identifies   = cmp1_slot_live && (cmp1_slot_gen == cmp1_gen);
    assign cmp_uop_in_range  = CMP_W'(cmp_uop)  < CMP_W'(cmp_slot_count);
    assign cmp1_uop_in_range = CMP_W'(cmp1_uop) < CMP_W'(cmp1_slot_count);
    assign cmp_raw_ok_c      = cmp_valid  && cmp_identifies  && cmp_uop_in_range;
    assign cmp1_raw_ok_c     = cmp1_valid && cmp1_identifies && cmp1_uop_in_range;
    assign cmp_already_set   = cmp_slot_done[cmp_uop];
    assign cmp1_already_set  = cmp1_slot_done[cmp1_uop] ||
                               (cmp_raw_ok_c && (cmp1_idx == cmp_idx) && (cmp1_uop == cmp_uop));

    assign cmp_accepted   = cmp_raw_ok_c  && !cmp_already_set;
    assign cmp_duplicate  = cmp_raw_ok_c  &&  cmp_already_set;
    assign cmp_stale      = cmp_valid  && !cmp_identifies;
    assign cmp_bad_uop    = cmp_valid  &&  cmp_identifies && !cmp_uop_in_range;
    assign cmp1_accepted  = cmp1_raw_ok_c && !cmp1_already_set;
    assign cmp1_duplicate = cmp1_raw_ok_c &&  cmp1_already_set;
    assign cmp1_stale     = cmp1_valid && !cmp1_identifies;
    assign cmp1_bad_uop   = cmp1_valid &&  cmp1_identifies && !cmp1_uop_in_range;

    if (EXTRA_CMP > 0) begin : g_smt_extra_cmp
      always_comb begin : p_smt_extra_cmp
        logic [ECMP_N-1:0] raw_ok_v, id_ok_v, in_rng_v;
        logic [UOP_W-1:0]  uop_v [0:ECMP_N-1];
        raw_ok_v       = '0;
        id_ok_v        = '0;
        in_rng_v       = '0;
        cmpx_accepted  = '0;
        cmpx_duplicate = '0;
        cmpx_stale     = '0;
        cmpx_bad_uop   = '0;
        for (int unsigned p = 0; p < ECMP_N; p++) uop_v[p] = '0;
        for (int unsigned p = 0; p < EXTRA_CMP; p++) begin
          logic p_live;
          uop_v[p]    = cmpx_uop[p*UOP_W +: UOP_W];
          p_live      = slot_valid[cmpx_idx[p]] && !slot_killed_c[cmpx_idx[p]];
          id_ok_v[p]  = p_live && (cmpx_slot_gen[p] == cmpx_gen[p*GEN_W +: GEN_W]);
          in_rng_v[p] = (CMP_W'(uop_v[p]) < CMP_W'(cmpx_slot_count[p]));
          raw_ok_v[p] = cmpx_valid[p] && id_ok_v[p] && in_rng_v[p];
        end
        for (int unsigned p = 0; p < EXTRA_CMP; p++) begin
          logic p_already;
          p_already = cmpx_slot_done[p][uop_v[p]] ||
                      (cmp_raw_ok_c  && (cmpx_idx[p] == cmp_idx)  && (uop_v[p] == cmp_uop)) ||
                      (cmp1_raw_ok_c && (cmpx_idx[p] == cmp1_idx) && (uop_v[p] == cmp1_uop));
          for (int unsigned q = 0; q < p; q++) begin
            if (raw_ok_v[q] && (cmpx_idx[q] == cmpx_idx[p]) && (uop_v[q] == uop_v[p])) begin
              p_already = 1'b1;
            end
          end
          cmpx_accepted[p]  = raw_ok_v[p] && !p_already;
          cmpx_duplicate[p] = raw_ok_v[p] &&  p_already;
          cmpx_stale[p]     = cmpx_valid[p] && !id_ok_v[p];
          cmpx_bad_uop[p]   = cmpx_valid[p] &&  id_ok_v[p] && !in_rng_v[p];
        end
      end
    end else begin : g_smt_no_extra_cmp
      assign cmpx_accepted  = '0;
      assign cmpx_duplicate = '0;
      assign cmpx_stale     = '0;
      assign cmpx_bad_uop   = '0;
    end

    // ----------------------------------------- shared banked / flat storage
    // Identical total payload FFs to NUM_THREADS==1 (+0 extra descriptor FFs!).
    if (SMT_BANKED) begin : g_smt_banked
      logic [B_IDX_W-1:0]  head_bank;
      logic [HB_ROW_W-1:0] head_hrow;
      assign head_bank = rt_head_ptr_c[B_IDX_W-1:0];
      assign head_hrow = rt_head_ptr_c[PART_IDX_W-1 -: HB_ROW_W];

      logic [B_IDX_W-1:0] close_bank, cmp_bank, cmp1_bank, obs_bank, rd_bank;
      logic [B_ROW_W-1:0] close_row,  cmp_row,  cmp1_row,  obs_row,  rd_row;
      assign close_bank = close_idx[B_IDX_W-1:0];
      assign close_row  = close_idx[ROB_INDEX_W-1 -: B_ROW_W];
      assign cmp_bank   = cmp_idx[B_IDX_W-1:0];
      assign cmp_row    = cmp_idx[ROB_INDEX_W-1 -: B_ROW_W];
      assign cmp1_bank  = cmp1_idx[B_IDX_W-1:0];
      assign cmp1_row   = cmp1_idx[ROB_INDEX_W-1 -: B_ROW_W];
      assign obs_bank   = obs_index[B_IDX_W-1:0];
      assign obs_row    = obs_index[ROB_INDEX_W-1 -: B_ROW_W];
      assign rd_bank    = rd_index_i[B_IDX_W-1:0];
      assign rd_row     = rd_index_i[ROB_INDEX_W-1 -: B_ROW_W];

      /* verilator lint_off UNUSEDSIGNAL */
      logic [B_IDX_W-1:0] cmpx_bank [0:ECMP_N-1];
      logic [B_ROW_W-1:0] cmpx_row  [0:ECMP_N-1];
      /* verilator lint_on UNUSEDSIGNAL */
      for (genvar p = 0; p < ECMP_N; p++) begin : g_smt_cmpx_br
        assign cmpx_bank[p] = cmpx_idx[p][B_IDX_W-1:0];
        assign cmpx_row[p]  = cmpx_idx[p][ROB_INDEX_W-1 -: B_ROW_W];
      end

      logic [GEN_W-1:0]     bk_head_gen     [0:B_CNT-1];
      logic [TAG_W-1:0]     bk_head_tag     [0:B_CNT-1];
      logic [FTQ_IDX_W-1:0] bk_head_ftq_idx [0:B_CNT-1];
      logic [PC_OFF_W-1:0]  bk_head_pc_off  [0:B_CNT-1];
      logic [CNT_W-1:0]     bk_head_count   [0:B_CNT-1];
      logic [MAX_UOPS-1:0]  bk_head_done    [0:B_CNT-1];
      logic                 bk_head_exc     [0:B_CNT-1];
      logic                 bk_head_closed  [0:B_CNT-1];

      logic [GEN_W-1:0]     bk_obs_gen      [0:B_CNT-1];
      logic [TAG_W-1:0]     bk_obs_tag      [0:B_CNT-1];
      logic [FTQ_IDX_W-1:0] bk_obs_ftq_idx  [0:B_CNT-1];
      logic [PC_OFF_W-1:0]  bk_obs_pc_off   [0:B_CNT-1];
      logic [CNT_W-1:0]     bk_obs_count    [0:B_CNT-1];
      logic [MAX_UOPS-1:0]  bk_obs_done     [0:B_CNT-1];
      logic                 bk_obs_exc      [0:B_CNT-1];
      logic                 bk_obs_closed   [0:B_CNT-1];
      logic [FTQ_IDX_W-1:0] bk_rd_ftq_idx   [0:B_CNT-1];
      logic [PC_OFF_W-1:0]  bk_rd_pc_off    [0:B_CNT-1];
      logic [GEN_W-1:0]     bk_close_gen    [0:B_CNT-1];
      logic [GEN_W-1:0]     bk_cmp_gen      [0:B_CNT-1];
      logic [CNT_W-1:0]     bk_cmp_count    [0:B_CNT-1];
      logic [MAX_UOPS-1:0]  bk_cmp_done     [0:B_CNT-1];
      logic [GEN_W-1:0]     bk_cmp1_gen     [0:B_CNT-1];
      logic [CNT_W-1:0]     bk_cmp1_count   [0:B_CNT-1];
      logic [MAX_UOPS-1:0]  bk_cmp1_done    [0:B_CNT-1];
      logic [GEN_W-1:0]     bk_cmpx_gen     [0:ECMP_N-1][0:B_CNT-1];
      logic [CNT_W-1:0]     bk_cmpx_count   [0:ECMP_N-1][0:B_CNT-1];
      logic [MAX_UOPS-1:0]  bk_cmpx_done    [0:ECMP_N-1][0:B_CNT-1];

      for (genvar b = 0; b < B_CNT; b++) begin : g_smt_bank
        logic [GEN_W-1:0]                  b_gen     [0:B_ROWS-1];
        logic [TAG_W-1:0]                  b_tag     [0:B_ROWS-1];
        logic [FTQ_IDX_W-1:0]              b_ftq_idx [0:B_ROWS-1];
        logic [PC_OFF_W-1:0]               b_pc_off  [0:B_ROWS-1];
        logic [CNT_W-1:0]                  b_count   [0:B_ROWS-1];
        logic [B_ROWS-1:0][MAX_UOPS-1:0]   b_done;
        logic [B_ROWS-1:0]                 b_exc;
        logic [B_ROWS-1:0]                 b_closed;

        // Partition-safe head row: wraps strictly inside `rt_c`'s half of `b`!
        logic [HB_ROW_W-1:0] b_loc_hrow;
        logic [B_ROW_W-1:0]  b_head_row;
        if (b == (B_CNT - 1)) begin : g_smt_hr_last
          assign b_loc_hrow = head_hrow;
        end else begin : g_smt_hr_other
          assign b_loc_hrow = (B_IDX_W'(b) >= head_bank) ? head_hrow : (head_hrow + HB_ROW_W'(1));
        end
        assign b_head_row = {rt_c, b_loc_hrow};

        assign bk_head_gen[b]     = b_gen[b_head_row];
        assign bk_head_tag[b]     = b_tag[b_head_row];
        assign bk_head_ftq_idx[b] = b_ftq_idx[b_head_row];
        assign bk_head_pc_off[b]  = b_pc_off[b_head_row];
        assign bk_head_count[b]   = b_count[b_head_row];
        assign bk_head_done[b]    = b_done[b_head_row];
        assign bk_head_exc[b]     = b_exc[b_head_row];
        assign bk_head_closed[b]  = b_closed[b_head_row];

        assign bk_obs_gen[b]      = b_gen[obs_row];
        assign bk_obs_tag[b]      = b_tag[obs_row];
        assign bk_obs_ftq_idx[b]  = b_ftq_idx[obs_row];
        assign bk_obs_pc_off[b]   = b_pc_off[obs_row];
        assign bk_obs_count[b]    = b_count[obs_row];
        assign bk_obs_done[b]     = b_done[obs_row];
        assign bk_obs_exc[b]      = b_exc[obs_row];
        assign bk_obs_closed[b]   = b_closed[obs_row];

        assign bk_rd_ftq_idx[b]   = b_ftq_idx[rd_row];
        assign bk_rd_pc_off[b]    = b_pc_off[rd_row];

        assign bk_close_gen[b]    = b_gen[close_row];
        assign bk_cmp_gen[b]      = b_gen[cmp_row];
        assign bk_cmp_count[b]    = b_count[cmp_row];
        assign bk_cmp_done[b]     = b_done[cmp_row];
        assign bk_cmp1_gen[b]     = b_gen[cmp1_row];
        assign bk_cmp1_count[b]   = b_count[cmp1_row];
        assign bk_cmp1_done[b]    = b_done[cmp1_row];

        for (genvar p = 0; p < ECMP_N; p++) begin : g_smt_cmpx_rd
          if (EXTRA_CMP > 0) begin : g_en
            assign bk_cmpx_gen[p][b]   = b_gen[cmpx_row[p]];
            assign bk_cmpx_count[p][b] = b_count[cmpx_row[p]];
            assign bk_cmpx_done[p][b]  = b_done[cmpx_row[p]];
          end else begin : g_dis
            assign bk_cmpx_gen[p][b]   = '0;
            assign bk_cmpx_count[p][b] = '0;
            assign bk_cmpx_done[p][b]  = '0;
          end
        end

        logic                 b_alloc_en;
        logic [B_ROW_W-1:0]   b_alloc_row;
        logic [GEN_W-1:0]     b_alloc_gen;
        logic [TAG_W-1:0]     b_alloc_tag;
        logic [FTQ_IDX_W-1:0] b_alloc_ftq_idx;
        logic [PC_OFF_W-1:0]  b_alloc_pc_off;
        logic [CNT_W-1:0]     b_alloc_count;
        logic                 b_alloc_exc;
        logic                 b_alloc_closed;

        always_comb begin : p_smt_bank_alloc
          b_alloc_en      = 1'b0;
          b_alloc_row     = '0;
          b_alloc_gen     = '0;
          b_alloc_tag     = '0;
          b_alloc_ftq_idx = '0;
          b_alloc_pc_off  = '0;
          b_alloc_count   = '0;
          b_alloc_exc     = 1'b0;
          b_alloc_closed  = 1'b0;
          for (int unsigned lane = 0; lane < ALLOC_LANES; lane++) begin
            if (alloc_ok[lane] && (alloc_wr_idx[lane][B_IDX_W-1:0] == B_IDX_W'(b))) begin
              b_alloc_en      = 1'b1;
              b_alloc_row     = alloc_wr_idx[lane][ROB_INDEX_W-1 -: B_ROW_W];
              b_alloc_gen     = alloc_gen[lane];
              b_alloc_tag     = alloc_tag[lane];
              b_alloc_ftq_idx = alloc_ftq_idx[lane];
              b_alloc_pc_off  = alloc_pc_off[lane];
              b_alloc_count   = alloc_num_uops[lane];
              b_alloc_exc     = alloc_exc[lane];
              b_alloc_closed  = !alloc_open[lane];
            end
          end
        end

        logic [B_ROWS-1:0]   b_cmp_hit_row;
        logic [MAX_UOPS-1:0] b_cmp_mask_row [0:B_ROWS-1];
        logic [B_ROWS-1:0]   b_cmp_exc_row;

        always_comb begin : p_smt_bank_cmp
          b_cmp_hit_row = '0;
          b_cmp_exc_row = '0;
          for (int unsigned r = 0; r < B_ROWS; r++) b_cmp_mask_row[r] = '0;
          if (cmp_accepted && (cmp_bank == B_IDX_W'(b))) begin
            b_cmp_hit_row[cmp_row]           = 1'b1;
            b_cmp_mask_row[cmp_row][cmp_uop] = 1'b1;
            if (cmp_exc) b_cmp_exc_row[cmp_row] = 1'b1;
          end
          if (cmp1_accepted && (cmp1_bank == B_IDX_W'(b))) begin
            b_cmp_hit_row[cmp1_row]            = 1'b1;
            b_cmp_mask_row[cmp1_row][cmp1_uop] = 1'b1;
            if (cmp1_exc) b_cmp_exc_row[cmp1_row] = 1'b1;
          end
          if (EXTRA_CMP > 0) begin
            for (int p = 0; p < int'(EXTRA_CMP); p++) begin
              if (cmpx_accepted[p] && (cmpx_bank[p] == B_IDX_W'(b))) begin
                b_cmp_hit_row[cmpx_row[p]] = 1'b1;
                b_cmp_mask_row[cmpx_row[p]][cmpx_uop[p*UOP_W +: UOP_W]] = 1'b1;
                if (cmpx_exc[p]) b_cmp_exc_row[cmpx_row[p]] = 1'b1;
              end
            end
          end
        end

        always_ff @(posedge clk) begin : p_smt_bank_alloc_ff
          if (b_alloc_en) begin
            b_gen[b_alloc_row]     <= b_alloc_gen;
            b_tag[b_alloc_row]     <= b_alloc_tag;
            b_ftq_idx[b_alloc_row] <= b_alloc_ftq_idx;
            b_pc_off[b_alloc_row]  <= b_alloc_pc_off;
            b_count[b_alloc_row]   <= b_alloc_count;
          end
        end

        always_ff @(posedge clk) begin : p_smt_bank_stat_ff
          for (int unsigned r = 0; r < B_ROWS; r++) begin
            logic row_alloc, row_close;
            row_alloc = b_alloc_en && (b_alloc_row == B_ROW_W'(r));
            row_close = close_ok && (close_bank == B_IDX_W'(b)) && (close_row == B_ROW_W'(r));
            if (row_alloc) begin
              b_done[r]   <= b_cmp_hit_row[r] ? b_cmp_mask_row[r] : {MAX_UOPS{1'b0}};
              b_exc[r]    <= b_alloc_exc || (b_cmp_hit_row[r] && b_cmp_exc_row[r]);
              b_closed[r] <= b_alloc_closed || row_close;
            end else begin
              if (b_cmp_hit_row[r]) begin
                b_done[r] <= b_done[r] | b_cmp_mask_row[r];
                if (b_cmp_exc_row[r]) b_exc[r] <= 1'b1;
              end
              if (row_close) b_closed[r] <= 1'b1;
            end
          end
        end
      end

      for (genvar lane = 0; lane < RET_LANES; lane++) begin : g_smt_head_rot
        logic [B_IDX_W-1:0] lb;
        assign lb = head_bank + B_IDX_W'(lane);
        assign hv_gen[lane]     = bk_head_gen[lb];
        assign hv_tag[lane]     = bk_head_tag[lb];
        assign hv_ftq_idx[lane] = bk_head_ftq_idx[lb];
        assign hv_pc_off[lane]  = bk_head_pc_off[lb];
        assign hv_count[lane]   = bk_head_count[lb];
        assign hv_done[lane]    = bk_head_done[lb];
        assign hv_exc[lane]     = bk_head_exc[lb];
        assign hv_closed[lane]  = bk_head_closed[lb];
      end

      assign obs_slot_gen     = bk_obs_gen[obs_bank];
      assign obs_slot_tag     = bk_obs_tag[obs_bank];
      assign obs_slot_ftq_idx = bk_obs_ftq_idx[obs_bank];
      assign obs_slot_pc_off  = bk_obs_pc_off[obs_bank];
      assign obs_slot_count   = bk_obs_count[obs_bank];
      assign obs_slot_done    = bk_obs_done[obs_bank];
      assign obs_slot_exc     = bk_obs_exc[obs_bank];
      assign obs_slot_closed  = bk_obs_closed[obs_bank];
      assign rd_slot_ftq_idx  = bk_rd_ftq_idx[rd_bank];
      assign rd_slot_pc_off   = bk_rd_pc_off[rd_bank];
      assign close_slot_gen   = bk_close_gen[close_bank];
      assign cmp_slot_gen     = bk_cmp_gen[cmp_bank];
      assign cmp_slot_count   = bk_cmp_count[cmp_bank];
      assign cmp_slot_done    = bk_cmp_done[cmp_bank];
      assign cmp1_slot_gen    = bk_cmp1_gen[cmp1_bank];
      assign cmp1_slot_count  = bk_cmp1_count[cmp1_bank];
      assign cmp1_slot_done   = bk_cmp1_done[cmp1_bank];
      for (genvar p = 0; p < ECMP_N; p++) begin : g_smt_cmpx_sel
        assign cmpx_slot_gen[p]   = bk_cmpx_gen[p][cmpx_bank[p]];
        assign cmpx_slot_count[p] = bk_cmpx_count[p][cmpx_bank[p]];
        assign cmpx_slot_done[p]  = bk_cmpx_done[p][cmpx_bank[p]];
      end
    end else begin : g_smt_flat
      logic [GEN_W-1:0]     slot_gen     [0:ROB_ENTRIES-1];
      logic [TAG_W-1:0]     slot_tag     [0:ROB_ENTRIES-1];
      logic [FTQ_IDX_W-1:0] slot_ftq_idx [0:ROB_ENTRIES-1];
      logic [PC_OFF_W-1:0]  slot_pc_off  [0:ROB_ENTRIES-1];
      logic [CNT_W-1:0]     slot_count   [0:ROB_ENTRIES-1];
      logic [MAX_UOPS-1:0]  slot_done    [0:ROB_ENTRIES-1];
      logic                 slot_exc     [0:ROB_ENTRIES-1];
      logic                 slot_closed  [0:ROB_ENTRIES-1];

      for (genvar lane = 0; lane < RET_LANES; lane++) begin : g_smt_flat_head
        assign hv_gen[lane]     = slot_gen[head_cursor[lane]];
        assign hv_tag[lane]     = slot_tag[head_cursor[lane]];
        assign hv_ftq_idx[lane] = slot_ftq_idx[head_cursor[lane]];
        assign hv_pc_off[lane]  = slot_pc_off[head_cursor[lane]];
        assign hv_count[lane]   = slot_count[head_cursor[lane]];
        assign hv_done[lane]    = slot_done[head_cursor[lane]];
        assign hv_exc[lane]     = slot_exc[head_cursor[lane]];
        assign hv_closed[lane]  = slot_closed[head_cursor[lane]];
      end

      assign obs_slot_gen     = slot_gen[obs_index];
      assign obs_slot_tag     = slot_tag[obs_index];
      assign obs_slot_ftq_idx = slot_ftq_idx[obs_index];
      assign obs_slot_pc_off  = slot_pc_off[obs_index];
      assign obs_slot_count   = slot_count[obs_index];
      assign obs_slot_done    = slot_done[obs_index];
      assign obs_slot_exc     = slot_exc[obs_index];
      assign obs_slot_closed  = slot_closed[obs_index];
      assign rd_slot_ftq_idx  = slot_ftq_idx[rd_index_i];
      assign rd_slot_pc_off   = slot_pc_off[rd_index_i];
      assign close_slot_gen   = slot_gen[close_idx];
      assign cmp_slot_gen     = slot_gen[cmp_idx];
      assign cmp_slot_count   = slot_count[cmp_idx];
      assign cmp_slot_done    = slot_done[cmp_idx];
      assign cmp1_slot_gen    = slot_gen[cmp1_idx];
      assign cmp1_slot_count  = slot_count[cmp1_idx];
      assign cmp1_slot_done   = slot_done[cmp1_idx];
      for (genvar p = 0; p < ECMP_N; p++) begin : g_smt_flat_cmpx
        if (EXTRA_CMP > 0) begin : g_en
          assign cmpx_slot_gen[p]   = slot_gen[cmpx_idx[p]];
          assign cmpx_slot_count[p] = slot_count[cmpx_idx[p]];
          assign cmpx_slot_done[p]  = slot_done[cmpx_idx[p]];
        end else begin : g_dis
          assign cmpx_slot_gen[p]   = '0;
          assign cmpx_slot_count[p] = '0;
          assign cmpx_slot_done[p]  = '0;
        end
      end

      logic [ROB_ENTRIES-1:0] f_cmp_hit_slot;
      logic [MAX_UOPS-1:0]    f_cmp_mask_slot [0:ROB_ENTRIES-1];
      logic [ROB_ENTRIES-1:0] f_cmp_exc_slot;
      always_comb begin : p_smt_flat_cmp
        f_cmp_hit_slot = '0;
        f_cmp_exc_slot = '0;
        for (int unsigned s = 0; s < ROB_ENTRIES; s++) f_cmp_mask_slot[s] = '0;
        if (cmp_accepted) begin
          f_cmp_hit_slot[cmp_idx]           = 1'b1;
          f_cmp_mask_slot[cmp_idx][cmp_uop] = 1'b1;
          if (cmp_exc) f_cmp_exc_slot[cmp_idx] = 1'b1;
        end
        if (cmp1_accepted) begin
          f_cmp_hit_slot[cmp1_idx]            = 1'b1;
          f_cmp_mask_slot[cmp1_idx][cmp1_uop] = 1'b1;
          if (cmp1_exc) f_cmp_exc_slot[cmp1_idx] = 1'b1;
        end
        if (EXTRA_CMP > 0) begin
          for (int p = 0; p < int'(EXTRA_CMP); p++) begin
            if (cmpx_accepted[p]) begin
              f_cmp_hit_slot[cmpx_idx[p]] = 1'b1;
              f_cmp_mask_slot[cmpx_idx[p]][cmpx_uop[p*UOP_W +: UOP_W]] = 1'b1;
              if (cmpx_exc[p]) f_cmp_exc_slot[cmpx_idx[p]] = 1'b1;
            end
          end
        end
      end

      always_ff @(posedge clk) begin : p_smt_flat_payload
        for (int unsigned lane = 0; lane < ALLOC_LANES; lane++) begin
          if (alloc_ok[lane]) begin
            slot_gen[alloc_wr_idx[lane]]     <= alloc_gen[lane];
            slot_tag[alloc_wr_idx[lane]]     <= alloc_tag[lane];
            slot_ftq_idx[alloc_wr_idx[lane]] <= alloc_ftq_idx[lane];
            slot_pc_off[alloc_wr_idx[lane]]  <= alloc_pc_off[lane];
            slot_count[alloc_wr_idx[lane]]   <= alloc_num_uops[lane];
            slot_done[alloc_wr_idx[lane]]    <= '0;
            slot_exc[alloc_wr_idx[lane]]     <= alloc_exc[lane];
            slot_closed[alloc_wr_idx[lane]]  <= !alloc_open[lane];
          end
        end
        if (close_ok) slot_closed[close_idx] <= 1'b1;
        for (int unsigned s = 0; s < ROB_ENTRIES; s++) begin
          if (f_cmp_hit_slot[s]) begin
            slot_done[s] <= slot_done[s] | f_cmp_mask_slot[s];
            if (f_cmp_exc_slot[s]) slot_exc[s] <= 1'b1;
          end
        end
      end
    end

    // -------------------------------------------------------------- head view
    for (genvar lane = 0; lane < RET_LANES; lane++) begin : g_smt_head
      logic [MAX_UOPS-1:0] raw_done;
      assign raw_done             = hv_done[lane] & ExpectedMask(hv_count[lane]);
      assign head_valid[lane]     = (int'(rt_occ_c) > lane) && slot_valid[head_cursor[lane]];
      assign head_index[lane]     = head_cursor[lane];
      assign head_done_mask[lane] = head_valid[lane] ? raw_done : '0;
      assign head_done_cnt[lane]  = PopCount(head_done_mask[lane]);
      assign head_gen[lane]       = head_valid[lane] ? hv_gen[lane] : '0;
      assign head_tag[lane]       = head_valid[lane] ? hv_tag[lane] : '0;
      assign head_pc[lane]        = head_valid[lane]
                                    ? {ftq_base_q[hv_ftq_idx[lane]], hv_pc_off[lane]}
                                    : {XLEN{1'b0}};
      assign head_num_uops[lane]  = head_valid[lane] ? hv_count[lane] : '0;
      assign head_exc[lane]       = head_valid[lane] && hv_exc[lane];
      assign head_closed[lane]    = head_valid[lane] && hv_closed[lane];
      assign head_complete[lane]  = head_valid[lane] &&
                                    (raw_done == ExpectedMask(hv_count[lane]));
      assign head_ready[lane]     = head_valid[lane] && head_complete[lane] &&
                                    !head_exc[lane] && head_closed[lane];
      assign head_replay[lane]    = head_valid[lane] && head_exc[lane];
      if (lane == 0) begin : g_first
        assign retire_ack[lane] = retire_req[lane] && head_ready[lane] && !rt_flushing_c;
      end else begin : g_next
        assign retire_ack[lane] = retire_req[lane] && retire_ack[lane-1] &&
                                  head_ready[lane] && !rt_flushing_c;
      end
    end

    // ------------------------------------------------------- obs & rd_pc_o
    assign obs_valid     = slot_valid[obs_index];
    assign obs_gen       = obs_valid ? obs_slot_gen : {GEN_W{1'b0}};
    assign obs_tag       = obs_valid ? obs_slot_tag : {TAG_W{1'b0}};
    assign obs_pc        = obs_valid ? {ftq_base_q[obs_slot_ftq_idx], obs_slot_pc_off} : {XLEN{1'b0}};
    assign obs_num_uops  = obs_valid ? obs_slot_count : {CNT_W{1'b0}};
    assign obs_done_mask = obs_valid ? (obs_slot_done & ExpectedMask(obs_slot_count)) : {MAX_UOPS{1'b0}};
    assign obs_done_cnt  = PopCount(obs_done_mask);
    assign obs_exc       = obs_valid && obs_slot_exc;
    assign obs_closed    = obs_valid && obs_slot_closed;
    assign rd_pc_o       = {ftq_base_q[rd_slot_ftq_idx], rd_slot_pc_off};

    // --------------------------------------------- per-partition FTQ update
    logic [FTQ_SLOTS-1:0]   ftq_ret_young, ftq_ret_old;
    logic [FTQ_SLOTS-1:0]   ftq_alloc_hit, ftq_alloc_is_new;
    logic [ROB_INDEX_W-1:0] ftq_alloc_first_idx [0:FTQ_SLOTS-1];
    logic [ROB_INDEX_W-1:0] ftq_alloc_last_idx  [0:FTQ_SLOTS-1];
    logic [PC_BASE_W-1:0]   ftq_alloc_new_base  [0:FTQ_SLOTS-1];
    logic                   pool_wr_v    [0:ALLOC_LANES-1];
    logic [PC_BASE_W-1:0]   pool_wr_base [0:ALLOC_LANES-1];

    always_comb begin : p_smt_ftq_pool_wr
      for (int unsigned k = 0; k < ALLOC_LANES; k++) begin
        pool_wr_v[k]    = 1'b0;
        pool_wr_base[k] = '0;
        for (int unsigned lane = k; lane < ALLOC_LANES; lane++) begin
          if (alloc_ftq_new[lane] && (alloc_ftq_rk[lane] == RANK_W'(k))) begin
            pool_wr_v[k]    = 1'b1;
            pool_wr_base[k] = alloc_pc_base[lane];
          end
        end
      end
    end

    always_comb begin : p_smt_ftq_next
      ftq_ret_young    = '0;
      ftq_ret_old      = '0;
      ftq_alloc_hit    = '0;
      ftq_alloc_is_new = '0;
      for (int unsigned f = 0; f < FTQ_SLOTS; f++) begin
        logic [ALLOC_LANES-1:0] lane_hit_m;
        logic                   first_seen_v;
        logic                   f_tid_v;
        f_tid_v                = (f >= FTQ_HALF);
        ftq_alloc_first_idx[f] = '0;
        ftq_alloc_last_idx[f]  = '0;
        ftq_alloc_new_base[f]  = '0;
        lane_hit_m             = '0;
        first_seen_v           = 1'b0;
        if (f_tid_v == rt_c) begin
          for (int unsigned r = 0; r < RET_LANES; r++) begin
            if (retire_ack[r]) begin
              if (ftq_valid_q[f] && (head_cursor[r] == ftq_youngest_idx_q[f]))
                ftq_ret_young[f] = 1'b1;
              if (ftq_valid_q[f] && ftq_oldest_alive_q[f] && (head_cursor[r] == ftq_oldest_idx_q[f]))
                ftq_ret_old[f] = 1'b1;
            end
          end
        end
        if (f_tid_v == at_c) begin
          for (int unsigned k = 0; k < ALLOC_LANES; k++) begin
            if (pool_wr_v[k] && ftq_pool_oh_c[k][f]) begin
              ftq_alloc_is_new[f]   = 1'b1;
              ftq_alloc_new_base[f] = pool_wr_base[k];
            end
          end
          for (int unsigned lane = 0; lane < ALLOC_LANES; lane++) begin
            lane_hit_m[lane] = alloc_ok[lane] &&
                               (ftq_cam_hit_oh[lane][f] ||
                                (!ftq_cam_hit[lane] && ftq_pool_oh_c[alloc_eff_rk[lane]][f]));
            if (lane_hit_m[lane]) begin
              if (!first_seen_v) begin
                first_seen_v           = 1'b1;
                ftq_alloc_first_idx[f] = alloc_wr_idx[lane];
              end
              ftq_alloc_last_idx[f] = alloc_wr_idx[lane];
            end
          end
        end
        ftq_alloc_hit[f] = |lane_hit_m;
      end
    end

    always_ff @(posedge clk) begin : p_smt_ftq_payload
      for (int unsigned f = 0; f < FTQ_SLOTS; f++) begin
        logic f_tid_v;
        f_tid_v = (f >= FTQ_HALF);
        if (!flush_t_c[f_tid_v]) begin
          if (pflush_t_c[f_tid_v]) begin
            if ((f_tid_v ? pflush_keep_cnt_t_c[1] : pflush_keep_cnt_t_c[0]) != {PART_OCC_W{1'b0}}) begin
              if (ftq_valid_q[f] &&
                  !(ftq_oldest_alive_q[f] && pflush_kill_c[ftq_oldest_idx_q[f]]) &&
                  pflush_kill_c[ftq_youngest_idx_q[f]]) begin
                ftq_youngest_idx_q[f] <= {f_tid_v, pflush_keep_idx_s[PART_IDX_W-1:0]};
              end
            end
          end else begin
            if (ftq_alloc_is_new[f]) ftq_base_q[f] <= ftq_alloc_new_base[f];
            if (ftq_alloc_hit[f]) begin
              ftq_youngest_idx_q[f] <= ftq_alloc_last_idx[f];
              if (!ftq_valid_q[f] || ftq_ret_young[f]) begin
                ftq_oldest_idx_q[f] <= ftq_alloc_first_idx[f];
              end
            end
          end
        end
      end
    end

    // ----------------------------------------- per-thread pointers & control
    logic [PART_OCC_W-1:0]  occ_cnt_t_next   [0:1];
    logic [PART_IDX_W-1:0]  head_ptr_t_next  [0:1];
    logic [PART_IDX_W-1:0]  alloc_ptr_t_next [0:1];
    logic [ROB_ENTRIES-1:0] slot_alloc_set_mask;
    logic [ROB_ENTRIES-1:0] slot_retire_clr_mask;
    logic [FTQ_SLOTS-1:0]   ftq_valid_next;
    logic [FTQ_SLOTS-1:0]   ftq_oldest_alive_next;

    always_comb begin : p_smt_next_state
      for (int unsigned t = 0; t < 2; t++) begin
        logic [PART_OCC_W-1:0] add_v, sub_v;
        add_v = (at_c == t[0]) ? alloc_count[PART_OCC_W-1:0]  : {PART_OCC_W{1'b0}};
        sub_v = (rt_c == t[0]) ? retire_count[PART_OCC_W-1:0] : {PART_OCC_W{1'b0}};
        if (flush_t_c[t]) begin
          occ_cnt_t_next[t]   = {PART_OCC_W{1'b0}};
          head_ptr_t_next[t]  = alloc_ptr_t[t];
          alloc_ptr_t_next[t] = alloc_ptr_t[t];
        end else if (pflush_t_c[t]) begin
          occ_cnt_t_next[t]   = pflush_keep_cnt_t_c[t];
          head_ptr_t_next[t]  = head_ptr_t[t];
          alloc_ptr_t_next[t] = (pflush_keep_cnt_t_c[t] == {PART_OCC_W{1'b0}})
                                ? head_ptr_t[t]
                                : (pflush_keep_idx_s[PART_IDX_W-1:0] + PART_IDX_W'(1));
        end else begin
          occ_cnt_t_next[t]   = occ_cnt_t[t] + add_v - sub_v;
          head_ptr_t_next[t]  = head_ptr_t[t] + ((rt_c == t[0]) ? retire_count[PART_IDX_W-1:0] : {PART_IDX_W{1'b0}});
          alloc_ptr_t_next[t] = (at_c == t[0]) ? alloc_part_cur[ALLOC_LANES] : alloc_ptr_t[t];
        end
      end

      slot_alloc_set_mask   = '0;
      slot_retire_clr_mask  = '0;
      ftq_valid_next        = ftq_valid_q;
      ftq_oldest_alive_next = ftq_oldest_alive_q;

      for (int unsigned lane = 0; lane < ALLOC_LANES; lane++) begin
        if (alloc_ok[lane]) slot_alloc_set_mask[alloc_wr_idx[lane]] = 1'b1;
      end
      for (int unsigned lane = 0; lane < RET_LANES; lane++) begin
        if (retire_ack[lane]) slot_retire_clr_mask[head_cursor[lane]] = 1'b1;
      end

      for (int unsigned f = 0; f < FTQ_SLOTS; f++) begin
        logic f_tid_v;
        f_tid_v = (f >= FTQ_HALF);
        if (flush_t_c[f_tid_v]) begin
          ftq_valid_next[f]        = 1'b0;
          ftq_oldest_alive_next[f] = 1'b0;
        end else if (pflush_t_c[f_tid_v]) begin
          if ((f_tid_v ? pflush_keep_cnt_t_c[1] : pflush_keep_cnt_t_c[0]) == {PART_OCC_W{1'b0}}) begin
            ftq_valid_next[f]        = 1'b0;
            ftq_oldest_alive_next[f] = 1'b0;
          end else if (ftq_valid_q[f] && ftq_oldest_alive_q[f] && pflush_kill_c[ftq_oldest_idx_q[f]]) begin
            ftq_valid_next[f]        = 1'b0;
            ftq_oldest_alive_next[f] = 1'b0;
          end
        end else begin
          if (ftq_alloc_hit[f]) begin
            ftq_valid_next[f] = 1'b1;
            if (!ftq_valid_q[f] || ftq_ret_young[f]) ftq_oldest_alive_next[f] = 1'b1;
            else if (ftq_ret_old[f])                 ftq_oldest_alive_next[f] = 1'b0;
          end else if (ftq_valid_q[f]) begin
            if (ftq_ret_young[f]) begin
              ftq_valid_next[f]        = 1'b0;
              ftq_oldest_alive_next[f] = 1'b0;
            end else if (ftq_ret_old[f]) begin
              ftq_oldest_alive_next[f] = 1'b0;
            end
          end
        end
      end
    end

    always_comb begin : p_smt_ftq_pool_next
      for (int unsigned t = 0; t < 2; t++) begin
        logic [FTQ_HALF-1:0]    free_bits_t;
        logic [FTQ_H_CNT_W-1:0] free_rank_t [0:FTQ_HALF-1];
        logic [FTQ_H_CNT_W-1:0] total_free_t;
        logic [FTQ_IDX_W-1:0]   rank_idx_t  [0:ALLOC_LANES-1];
        for (int unsigned lf = 0; lf < FTQ_HALF; lf++) begin
          free_bits_t[lf] = ~ftq_valid_next[t * FTQ_HALF + lf];
        end
        for (int unsigned lf = 0; lf < FTQ_HALF; lf++) begin
          logic [FTQ_H_CNT_W-1:0] sum_v;
          sum_v = '0;
          for (int unsigned j = 0; j < lf; j++) begin
            sum_v = sum_v + FTQ_H_CNT_W'(free_bits_t[j]);
          end
          free_rank_t[lf] = sum_v;
        end
        total_free_t = free_rank_t[FTQ_HALF-1] + FTQ_H_CNT_W'(free_bits_t[FTQ_HALF-1]);
        for (int unsigned k = 0; k < ALLOC_LANES; k++) begin
          rank_idx_t[k] = '0;
          for (int unsigned lf = 0; lf < FTQ_HALF; lf++) begin
            if (free_bits_t[lf] && (free_rank_t[lf] == FTQ_H_CNT_W'(k))) begin
              rank_idx_t[k] = rank_idx_t[k] | FTQ_IDX_W'(t * FTQ_HALF + lf);
            end
          end
        end
        ftq_free_cnt_t_next[t] = total_free_t;
        for (int unsigned k = 0; k < ALLOC_LANES; k++) begin
          ftq_pool_v_t_next[t][k]   = (total_free_t > FTQ_H_CNT_W'(k));
          ftq_pool_idx_t_next[t][k] = rank_idx_t[k];
        end
      end
    end

    always_ff @(posedge clk) begin : p_smt_rob_ctrl
      if (rst) begin
        slot_valid         <= {ROB_ENTRIES{1'b0}};
        ftq_valid_q        <= {FTQ_SLOTS{1'b0}};
        ftq_oldest_alive_q <= {FTQ_SLOTS{1'b0}};
        for (int unsigned t = 0; t < 2; t++) begin
          head_ptr_t[t]       <= {PART_IDX_W{1'b0}};
          alloc_ptr_t[t]      <= {PART_IDX_W{1'b0}};
          occ_cnt_t[t]        <= {PART_OCC_W{1'b0}};
          ftq_free_cnt_t_q[t] <= FTQ_H_CNT_W'(FTQ_HALF);
          for (int unsigned k = 0; k < ALLOC_LANES; k++) begin
            ftq_pool_v_t_q[t][k]   <= (k < FTQ_HALF);
            ftq_pool_idx_t_q[t][k] <= (k < FTQ_HALF) ? FTQ_IDX_W'(t * FTQ_HALF + k)
                                                     : {FTQ_IDX_W{1'b0}};
          end
        end
        alloc_total    <= 32'd0;
        retired_total  <= 32'd0;
        squashed_total <= 32'd0;
        gen_counter    <= 32'd0;
      end else begin
        slot_valid         <= (slot_valid | slot_alloc_set_mask) & ~slot_retire_clr_mask & ~slot_killed_c;
        ftq_valid_q        <= ftq_valid_next;
        ftq_oldest_alive_q <= ftq_oldest_alive_next;
        for (int unsigned t = 0; t < 2; t++) begin
          head_ptr_t[t]       <= head_ptr_t_next[t];
          alloc_ptr_t[t]      <= alloc_ptr_t_next[t];
          occ_cnt_t[t]        <= occ_cnt_t_next[t];
          ftq_free_cnt_t_q[t] <= ftq_free_cnt_t_next[t];
          for (int unsigned k = 0; k < ALLOC_LANES; k++) begin
            ftq_pool_v_t_q[t][k]   <= ftq_pool_v_t_next[t][k];
            ftq_pool_idx_t_q[t][k] <= ftq_pool_idx_t_next[t][k];
          end
        end
        alloc_total   <= alloc_total + alloc_count;
        gen_counter   <= gen_counter + alloc_count;
        retired_total <= retired_total + retire_count;
        squashed_total <= squashed_total
                          + (flush_t_c[0] ? {{(32 - PART_OCC_W){1'b0}}, occ_cnt_t[0]}
                                          : {{(32 - PART_OCC_W){1'b0}}, pflush_squash_cnt_t_c[0]})
                          + (flush_t_c[1] ? {{(32 - PART_OCC_W){1'b0}}, occ_cnt_t[1]}
                                          : {{(32 - PART_OCC_W){1'b0}}, pflush_squash_cnt_t_c[1]});
      end
    end

    // -------------------------------------------------------------- status
    logic [PART_OCC_W-1:0]   st_free_raw;
    logic [P_FREE_CMP_W-1:0] st_free_ext, st_ftq_ext;
    logic [FTQ_H_CNT_W-1:0]  st_ftq_free;
    assign st_free_raw      = PART_OCC_W'(HALF_E) - (st_c ? occ_cnt_t[1] : occ_cnt_t[0]);
    assign st_ftq_free      = st_c ? ftq_free_cnt_t_q[1] : ftq_free_cnt_t_q[0];
    assign st_free_ext      = P_FREE_CMP_W'(st_free_raw);
    assign st_ftq_ext       = P_FREE_CMP_W'(st_ftq_free);
    assign o_head_ptr       = {st_c, st_c ? head_ptr_t[1]  : head_ptr_t[0]};
    assign o_alloc_ptr      = {st_c, st_c ? alloc_ptr_t[1] : alloc_ptr_t[0]};
    assign o_occupied       = smt_occ_pack_en_i
                              ? OCC_W'(st_c ? occ_cnt_t[1] : occ_cnt_t[0])
                              : (OCC_W'(occ_cnt_t[0]) + OCC_W'(occ_cnt_t[1]));
    assign o_free           = (st_ftq_free >= FTQ_H_CNT_W'(ALLOC_LANES))
                              ? OCC_W'(st_free_raw)
                              : ((st_free_ext < st_ftq_ext)
                                   ? OCC_W'(st_free_raw) : OCC_W'(st_ftq_ext));
    assign o_alloc_total    = alloc_total;
    assign o_retired_total  = retired_total;
    assign o_squashed_total = squashed_total;
    // Exposes `{16'(t1_occ), 16'(t0_occ)}` for ICOUNT arbitration when enabled!
    assign o_gen_counter    = smt_occ_pack_en_i
                              ? {16'(occ_cnt_t[1]), 16'(occ_cnt_t[0])}
                              : gen_counter;
  end

endmodule : mosaic_rob

`resetall
`default_nettype wire
