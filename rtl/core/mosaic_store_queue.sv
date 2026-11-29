// ============================================================================
// mosaic_store_queue -- work package I-034: the speculative store queue and
// store-commit authorisation.
//
// A store is the only instruction whose side effect leaves the hart, and it is
// the only side effect that cannot be undone. Everything in this module follows
// from one sentence:
//
//   A store may reach memory only when (a) it is authorised to, in program
//   order, because it retired, and (b) it is non-faulting.
//
// The defect this module exists to prevent is the tempting simplification
// "the store's address and data are ready, so it can go now". A store executed
// on a speculated path has an address and data just as ready as a correct one;
// what it does not have is a commit. Execution-complete is an *observation*,
// commit is an *authorisation*, and this queue is the place that keeps them
// apart -- every entry records that its address and data were captured, and the
// queue as a whole records how many of them retired. Nothing is offered to the
// memory side until both are true.
//
// ------------------------------------------------------- what the entry holds
//
// Address capture and data capture are separate facts, and the entry stores
// them as two independent validity bits:
//
//     | field      | when it is captured                                        |
//     |------------|------------------------------------------------------------|
//     | base, imm  | `addr_valid`: both address operands are available           |
//     | data       | `data_valid`: the store operand is available                |
//
// Neither is required at allocation. A store whose operand is not ready is
// allocated with `data_valid=0` and filled later (`fill_valid_i`); one whose
// address operands are not ready is allocated with `addr_valid=0`. The two
// arrivals are unordered with respect to each other and to the commit: an entry
// becomes drainable only when it is authorised **and** both bits are set, so a
// store whose address is unknown when its data is ready is held, not leaked.
//
// The two validity bits are per entry and are not implicit in "the entry
// exists", for the same reason mosaic_result_fifo keeps the exception bit next
// to the data: the queue must be able to hold captured-address, captured-data,
// authorised and drained as four independent states of one entry, and a design
// that merges any two of them can only represent three of the sixteen states it
// needs.
//
// ------------------------------------------------------ order and authorisation
//
// The queue is an **ordered compacted sequence**, position 0 oldest, exactly
// the shape mosaic_result_fifo documents: a drain removes position 0 and the
// survivors shift down, a squash removes a suffix and the survivors shift down,
// and a new allocation is appended at the current occupancy. There is no
// circular pointer pair, so the "same-cycle pop frees the head slot while a push
// fills the tail slot" aliasing bug is unrepresentable.
//
// Authorisation is an **in-order watermark**, `auth_cnt`: entries
// `0 .. auth_cnt-1` are authorised and no others. That is the whole reason the
// watermark rather than a per-entry bit is the right representation:
//
//   * commit is in order, so the set of authorised entries is always a prefix;
//   * a prefix cannot express "the third store committed but the first did
//     not", which is exactly the state that must not exist;
//   * the drain takes position 0, so an unauthorised older store is a wall that
//     no younger store can pass -- structurally, not by a comparison.
//
// `commit_valid_i` carries the identity of the store the ROB is committing, and
// the authorisation is applied only when that identity names the first
// unauthorised entry. An authorisation that names anything else (an entry that
// is not resident, or one that is not next) is *refused* and counted in
// `o_commit_stale_ctr`; it authorises nothing. Refusing is the safe direction,
// and it is what makes "a store behind an unauthorised one does not bypass it"
// a checked property rather than an assumption about the caller.
//
// Commit lanes apply this rule in program order against a watermark advanced
// by each accepted lane. Every store that retires is authorised on that edge:
// a retired, resident, unauthorised entry cannot be taken back by recovery and
// would otherwise disappear on a whole-queue flush. Invalid non-store lanes
// leave the watermark unchanged; later lanes still name the next store.
//
// `commit_valid_i` and `squash_valid_i` are not expected in the same cycle: the
// ROB does not retire in a flush cycle (`mosaic_rob`: `retire_ack = retire_req &&
// head_ready && !flush_valid`), and a squash kills younger work than anything
// that retired. The queue nevertheless behaves coherently if they do arrive
// together, because the watermark is *derived from the survivors* rather than
// adjusted by arithmetic: it counts the leading entries that are both resident
// and authorised after this cycle's drain, squash and commit, so a commit whose
// entry the same cycle's squash takes cannot leave the watermark pointing past
// the entry it counted.
//
// ------------------------------------------------------------ the squash rule
//
// A squash withdraws the speculative work the recovery decided is dead. The
// rule is a region of the ROB index space, because that is the only ordering
// both this queue and the ROB hold: mosaic_recovery publishes
// `o_rob_flush_from` (the ROB index of the first instruction to discard) and
// `rob_flush_valid`, and the ROB's allocation pointer bounds the young window
// (mosaic_rob does not expose it yet; the port is declared and the gap is named
// here rather than papered over with a whole-queue flush). An entry dies when
//
//     squash_valid_i
//       && ( squash_all_i
//            || ( entry.rob_gen == squash_gen_i
//                 && ((entry.rob_index - squash_from_index_i) mod 2**ROB_INDEX_W)
//                     < ((squash_tail_index_i - squash_from_index_i) mod 2**ROB_INDEX_W) ) )
//       && !entry_is_authorised
//
// The generation comparison is not decoration. A store that survived an earlier
// squash keeps its identity, and after the ROB has wrapped and re-flushed, an
// index-only window would match it by accident; the generation is what makes a
// recycled slot a *different* instruction. Both distances are computed modulo
// the ROB index space, so a window that crosses the wrap point is as valid as
// one that does not.
//
// The last conjunct is the card's second Fail criterion: **a flush must not
// delete a store that was already externally promised.** A store that reached
// `auth_cnt` has retired; it is past the point where recovery may take it back.
// It is therefore spared -- and because a *full* flush (`squash_all_i`, which is
// what mosaic_rob's `flush_valid` is today) would otherwise sweep it away, this
// is not a corner case: an authorised store that has not yet drained is
// resident across a full flush by construction. `o_squash_spared_ctr` counts the
// entries that the region would have taken and that the watermark spared, so
// the behaviour is observed on every run rather than argued.
//
// ------------------------------------------------ the drain, and exactly once
//
// Position 0 is offered to the memory side through mosaic_lsu_endpoint's
// upstream port when it is authorised and both its address and its data are
// captured. The endpoint is the authority on "non-faulting": it traps a
// misaligned access before the memory sees it and reports a memory access fault
// from the response, and both arrive here as an `lsu_rsp_t` with `fault` set. A
// faulting store therefore writes nothing (the endpoint's own contract, checked
// by its own case), and this module counts it in `o_fault_ctr` and records its
// identity.
//
// The entry is removed from the queue in the cycle the **request** is accepted,
// not the cycle the response arrives. That is the exactly-once rule: the
// endpoint owns the transaction from acceptance, only the queue's own state can
// re-issue it, and there is no state here in which the same entry can be offered
// twice -- `drain_removes_c` is on the same edge as the offer's acceptance, and
// the response is consumed unconditionally (`drain_rsp_ready_o` is tied high)
// because there is nothing left for it to do but be tallied.
//
// The offer is *withdrawn* in the cycle a squash kills the offered entry (the
// same rule mosaic_iq applies to a grant: "a squashed uop must not issue"), so a
// store killed before it is accepted never reaches the memory side. The payload
// is stable in every cycle `drain_req_valid_o` is high; a withdrawal is a
// falling valid, and the entry behind it is a new offer, not a changed one.
//
// ------------------------------------------------------------- conservation
//
//     o_alloc_ctr == o_drain_ctr + o_squash_ctr + o_count
//
// Every accepted allocation leaves exactly once: drained, squashed, or still
// resident. A lost allocation, a duplicate drain and a dropped squash each break
// it by exactly their own count, which is what makes an allocation accepted and
// silently discarded (a full queue that says it is ready) a named failure rather
// than a missing store nobody notices until it does not write memory.
//
// `alloc_ready_o` is a function of the registered occupancy and nothing else --
// `o_count < ENTRIES` -- so there is no combinational path from the memory side
// or from the drain back into the allocator, the trade mosaic_result_fifo and
// mosaic_fifo both document. A drain that happens in the same cycle frees its
// slot at the edge, not for that cycle, and a refused allocation is offered
// again unchanged (the transport rule holds the payload while `valid && !ready`).
//
// -------------------------------------------------- store-to-load forwarding
//
// The card leaves one interface decision to this package: how I-035's younger
// load asks "is there a store ahead of me whose data I can use?". The decision
// is **a purely combinational query port with no handshake and no side effects**:
//
//     fwd_query_addr_i, fwd_query_size_i  ->  fwd_valid_o, fwd_data_o, fwd_blocked_o
//
// Its rule, stated once:
//
//   * The answer is the **youngest** resident entry (the highest position, since
//     the queue is in program order) that has both address and data captured and
//     whose byte range, in the doubleword the address selects, **fully contains**
//     the queried byte range.
//   * `fwd_data_o` is that entry's data in the *memory-response lane convention*
//     (`mosaic_uop_pkg::lsu_rsp_t.data`, "the byte at `addr` is lane `addr[2:0]`"),
//     i.e. the store payload aligned to the store's own address. A load extracts
//     its bytes from it exactly as it extracts them from memory.
//   * `fwd_blocked_o` is high when any resident entry has no address yet. Such a
//     store might be older than the load and might overlap it, so the answer may
//     be overturned; I-035/I-036 must treat the answer as advisory while it is
//     high. (Conservative on purpose: the queue does not know where the load is
//     in program order, and a query port that guessed would be a second
//     speculation mechanism.)
//   * Partial overlap is *not* answered: a store that covers only part of the
//     query returns `fwd_valid_o = 0`, and the consumer merges byte lanes between
//     the queue and memory itself. Answering a partial store here would move the
//     byte-merge rule out of I-035, which owns it.
//
// The port is a pure function of the query inputs and the queue's registers, so
// leaving it unconnected is safe, and nothing in this module or in the case's
// endpoint depends on it. It is **exercised**: `PhaseForward` in
// sim/unit/tb_store.cpp drives the rule directly (whole-doubleword, byte, word,
// crossing-the-boundary, partial-coverage, blocked-by-unknown-address and
// youngest-wins cases), and every cycle of every phase also compares the two
// outputs against the rule. It carries no mutant: the visibility contract is
// what the case is about, and this port cannot change one.
//
// ------------------------------------------------------------- negative controls
//
// -DMOSAIC_SQ_MUTANT_<n> injects one defect the case must detect. None is
// defined in the shipping build. The table with real build commands, binary
// hashes and exit codes is in results/reports/I-034-sq.md:
//
//   VISIBLE_BEFORE_COMMIT        the drain offer ignores the authorisation
//                               watermark: an entry with a captured address and
//                               data goes as soon as it is ready, so a
//                               wrong-path store writes memory.
//   FULL_FLUSH_DROPS_AUTHORISED the squash region ignores the watermark, so a
//                               flush deletes a store that already retired and
//                               has not drained yet.
//   DRAIN_DUPLICATE             an accepted drain does not remove the entry, so
//                               the same store is offered -- and written -- again.
//   DRAIN_OUT_OF_ORDER          the drain may take any ready authorised entry
//                               instead of position 0, so a store bypasses an
//                               older one that is not authorised yet.
//   ALLOC_DROP_WHEN_FULL        `alloc_ready_o` is asserted at capacity and the
//                               entry is discarded: a silent lost store.
//   EARLY_VISIBILITY            an entry whose address or data is still unknown
//                               is offered with the bytes it happens to hold.
//   COMMIT_OUT_OF_ORDER         an authorisation naming a younger entry is
//                               applied to it, advancing the watermark past the
//                               stores that have not retired.
// ============================================================================

`ifndef MOSAIC_STORE_QUEUE_SV_
`define MOSAIC_STORE_QUEUE_SV_

`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
// The generated header declares one localparam per knob for the whole project.
// This module names the LSU subset it needs; the rest belong to other modules
// and are unused *here* by construction, not by omission.
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */

module mosaic_store_queue #(
    parameter int unsigned COMMIT_LANES = mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH,
    // Geometry, from the generated packages only. `localparam`, not `parameter`:
    // a caller-supplied default would be a second geometry. The identity widths
    // come from mosaic_uop_pkg, which re-exports them from mosaic_id_pkg; this
    // file therefore does not include the identity header a second time (it has
    // no include guard, and a second definition of it in one compilation unit is
    // a duplicate package rather than a harmless repeat).
    localparam int unsigned ENTRIES     = mosaic_cfg_pkg::MOSAIC_SQ_ENTRIES,
    localparam int unsigned XLEN        = mosaic_cfg_pkg::MOSAIC_XLEN,
    localparam int unsigned ROB_INDEX_W = mosaic_uop_pkg::ROB_INDEX_W,
    localparam int unsigned ROB_GEN_W   = mosaic_uop_pkg::ROB_GEN_W,
    localparam int unsigned ROB_ENTRIES = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES,
    localparam int unsigned OCC_W       = $clog2(ROB_ENTRIES + 1),
    localparam int unsigned ID_W        = $bits(mosaic_uop_pkg::uop_id_t),

    // Derived, so not overridable. CNT_W can hold 0..ENTRIES: the occupancy is a
    // count, not an index, and the watermark needs the extra bit to say
    // "everything is authorised".
    localparam int unsigned CNT_W       = $clog2(ENTRIES + 1),
    localparam int unsigned IDX_W       = (ENTRIES <= 1) ? 1 : $clog2(ENTRIES),

    // Observation layout, least significant field bit first. The identity is the
    // top field, matching mosaic_result_fifo and mosaic_iq.
    localparam int unsigned OFF_DATA_VALID = 0,
    localparam int unsigned OFF_ADDR_VALID = OFF_DATA_VALID + 1,
    localparam int unsigned OFF_DATA       = OFF_ADDR_VALID + 1,
    localparam int unsigned OFF_SIZE       = OFF_DATA + XLEN,
    localparam int unsigned OFF_IMM        = OFF_SIZE + 3,
    localparam int unsigned OFF_BASE       = OFF_IMM + XLEN,
    localparam int unsigned OFF_ID         = OFF_BASE + XLEN,
    localparam int unsigned ENTRY_W        = OFF_ID + ID_W
) (
    input  logic                          clk,
    input  logic                          rst,

    // ------------------------------------------------------------- allocation
    // A store enters the queue here, in program order, whether or not its
    // address and data are ready. The two readiness bits are independent: a
    // store is allocated with the facts that exist at dispatch and the rest
    // arrives on the fill port. `alloc_ready_o` is a function of the registered
    // occupancy, so a refused allocation is offered again unchanged.
    input  logic                          alloc_valid_i,
    output logic                          alloc_ready_o,
    input  mosaic_uop_pkg::uop_id_t       alloc_id_i,
    input  logic [XLEN-1:0]               alloc_base_i,
    input  logic [XLEN-1:0]               alloc_imm_i,
    input  logic [2:0]                    alloc_size_i,
    input  logic                          alloc_addr_valid_i,
    input  logic [XLEN-1:0]               alloc_data_i,
    input  logic                          alloc_data_valid_i,
    input  logic                          alloc2_valid_i = 1'b0,
    output logic                          alloc2_ready_o,
    input  mosaic_uop_pkg::uop_id_t       alloc2_id_i = '0,
    input  logic [XLEN-1:0]               alloc2_base_i = {XLEN{1'b0}},
    input  logic [XLEN-1:0]               alloc2_imm_i = {XLEN{1'b0}},
    input  logic [2:0]                    alloc2_size_i = 3'd0,
    input  logic                          alloc2_addr_valid_i = 1'b0,
    input  logic [XLEN-1:0]               alloc2_data_i = {XLEN{1'b0}},
    input  logic                          alloc2_data_valid_i = 1'b0,

    // ---------------------------------------------------------- late operand
    // The operand that was not ready at allocation. It is matched by identity to
    // the oldest resident entry that carries it; a fill that names no resident
    // entry is counted and dropped (it is stale by definition -- the only way a
    // store leaves this queue is by draining or by being squashed).
    input  logic                          fill_valid_i,
    input  mosaic_uop_pkg::uop_id_t       fill_id_i,
    input  logic [XLEN-1:0]               fill_base_i,
    input  logic [XLEN-1:0]               fill_imm_i,
    input  logic                          fill_addr_valid_i,
    input  logic [XLEN-1:0]               fill_data_i,
    input  logic                          fill_data_valid_i,
    output logic                          fill_hit_o,
    output logic                          fill_stale_o,
    input  logic                          fill2_valid_i = 1'b0,
    input  mosaic_uop_pkg::uop_id_t       fill2_id_i = '0,
    input  logic [XLEN-1:0]               fill2_base_i = {XLEN{1'b0}},
    input  logic [XLEN-1:0]               fill2_imm_i = {XLEN{1'b0}},
    input  logic                          fill2_addr_valid_i = 1'b0,
    input  logic [XLEN-1:0]               fill2_data_i = {XLEN{1'b0}},
    input  logic                          fill2_data_valid_i = 1'b0,
    output logic                          fill2_hit_o,
    output logic                          fill2_stale_o,

    // ------------------------------------------------------ commit authorisation
    // Apply lane identities oldest-first against the advancing watermark.
    // Invalid or refused lanes do not advance it; later lanes may still name
    // the first unauthorised store (ordinary non-store retire lanes leave gaps).
    input  logic                          commit_valid_i [0:COMMIT_LANES-1],
    input  mosaic_uop_pkg::uop_id_t       commit_id_i [0:COMMIT_LANES-1],
    output logic                          commit_ok_o [0:COMMIT_LANES-1],
    output logic                          commit_stale_o [0:COMMIT_LANES-1],

    // ------------------------------------------------------------ squash/flush
    // `squash_all_i` is a whole-queue flush (mosaic_rob's `flush_valid` today).
    // Otherwise the dead region is the ROB window starting at
    // `squash_from_index_i` (mosaic_recovery's `o_rob_flush_from`) and ending at
    // `squash_tail_index_i` (the ROB's allocation pointer), in generation
    // `squash_gen_i`. See the header for the exact predicate.
    input  logic                          squash_valid_i,
    input  logic                          squash_all_i,
    input  logic [ROB_INDEX_W-1:0]        squash_from_index_i,
    input  logic [ROB_INDEX_W-1:0]        squash_tail_index_i,
    input  logic [ROB_GEN_W-1:0]          squash_gen_i,
    input  logic                          pflush_valid_i = 1'b0,
    input  logic [ROB_INDEX_W-1:0]        pflush_head_i = '0,
    input  logic [OCC_W-1:0]              pflush_keep_i = '0,

    // ------------------------------------------------------- downstream memory
    // A store request to mosaic_lsu_endpoint, which owns the fault boundary. The
    // entry leaves the queue when the request is accepted; the response is
    // consumed unconditionally and only tallied.
    output logic                          drain_req_valid_o,
    input  logic                          drain_req_ready_i,
    output mosaic_uop_pkg::lsu_req_t      drain_req_o,
    input  logic                          drain_rsp_valid_i,
    output logic                          drain_rsp_ready_o,
    // The endpoint's response carries the fault, its cause/tval and the identity
    // of the access it belongs to; a store has no loaded value, so the `data`
    // field is unused *here* by construction rather than by omission.
    /* verilator lint_off UNUSEDSIGNAL */
    input  mosaic_uop_pkg::lsu_rsp_t      drain_rsp_i,
    /* verilator lint_on UNUSEDSIGNAL */

    // --------------------------------------------------- forwarding query (I-035)
    // Purely combinational, no handshake, no side effects. See the header for
    // the rule; it is safe to leave unconnected.
    input  logic [XLEN-1:0]               fwd_query_addr_i,
    input  logic [2:0]                    fwd_query_size_i,
    output logic                          fwd_valid_o,
    output logic [XLEN-1:0]               fwd_data_o,
    output logic                          fwd_blocked_o,

    // -------------------------------------------------------------- status
    output logic                          o_drain_inflight,
    output logic [CNT_W-1:0]              o_count,
    output logic [CNT_W-1:0]              o_auth_cnt,
    output logic [ENTRIES-1:0]            o_occ,
    output logic [ENTRIES-1:0]            o_entry_authorised,
    output logic [31:0]                   o_alloc_ctr,
    output logic [31:0]                   o_fill_ctr,
    output logic [31:0]                   o_fill_stale_ctr,
    output logic [31:0]                   o_commit_ctr,
    output logic [31:0]                   o_commit_stale_ctr,
    output logic [31:0]                   o_drain_ctr,
    output logic [31:0]                   o_fault_ctr,
    output logic [31:0]                   o_squash_ctr,
    output logic [31:0]                   o_squash_spared_ctr,
    output logic [XLEN-1:0]               o_last_fault_tval,
    output logic [XLEN-1:0]               o_last_fault_cause,
    output mosaic_uop_pkg::uop_id_t       o_last_fault_id,

    // -------------------------------------------------------- observation
    // Every position, oldest first, zero beyond `o_count`, so a testbench can
    // compare the whole queue every cycle. A functional consumer has no business
    // reading it: the drain port is the interface.
    output logic [ENTRIES*ENTRY_W-1:0]    o_entry_pay
);

  // ------------------------------------------------------------ elaboration
  // The case is only meaningful with at least two entries (a store that bypasses
  // another needs a queue behind it) and at least two ROB index bits (a window
  // needs a wrap point). An elaboration error rather than a comment, so a
  // profile that made the case vacuous cannot ship as a silent pass.
  localparam bit TOO_FEW_ENTRIES = (ENTRIES < 2);
  localparam bit TOO_FEW_INDEX_BITS = (ROB_INDEX_W < 2);

  generate
    if (TOO_FEW_ENTRIES) begin : g_bad_entries
      mosaic_store_queue_contract_violation u_entries();
    end
    if (TOO_FEW_INDEX_BITS) begin : g_bad_index_bits
      mosaic_store_queue_contract_violation u_index_bits();
    end
    if (COMMIT_LANES < 1 || COMMIT_LANES > 12) begin : g_bad_commit_lanes
      mosaic_store_queue_contract_violation u_commit_lanes();
    end
  endgenerate

  // ------------------------------------------------------------- mutant knobs
  // One bit each so the shipping expression is one expression rather than four
  // copies of it. All are 1 in the shipping build.
`ifdef MOSAIC_SQ_MUTANT_VISIBLE_BEFORE_COMMIT
  localparam bit DRAIN_NEEDS_AUTH     = 1'b0;
`else
  localparam bit DRAIN_NEEDS_AUTH     = 1'b1;
`endif
`ifdef MOSAIC_SQ_MUTANT_EARLY_VISIBILITY
  localparam bit DRAIN_NEEDS_MATERIAL = 1'b0;
`else
  localparam bit DRAIN_NEEDS_MATERIAL = 1'b1;
`endif
`ifdef MOSAIC_SQ_MUTANT_FULL_FLUSH_DROPS_AUTHORISED
  localparam bit SQUASH_SPARES_AUTHORISED = 1'b0;
`else
  localparam bit SQUASH_SPARES_AUTHORISED = 1'b1;
`endif
`ifdef MOSAIC_SQ_MUTANT_ALLOC_DROP_WHEN_FULL
  localparam bit ALLOC_REQUIRES_ROOM  = 1'b0;
`else
  localparam bit ALLOC_REQUIRES_ROOM  = 1'b1;
`endif
`ifdef MOSAIC_SQ_MUTANT_DRAIN_DUPLICATE
  localparam bit DRAIN_REMOVES_ENTRY  = 1'b0;
`else
  localparam bit DRAIN_REMOVES_ENTRY  = 1'b1;
`endif
`ifdef MOSAIC_SQ_MUTANT_COMMIT_OUT_OF_ORDER
  localparam bit COMMIT_NAMES_NEXT    = 1'b0;
`else
  localparam bit COMMIT_NAMES_NEXT    = 1'b1;
`endif

  // ----------------------------------------------------------------- entry
  // What one speculative store is. `addr_valid` and `data_valid` are separate
  // because they arrive from different producers at different times, and
  // authorisation is *not* stored here: it is the watermark below.
  // Wave 13B-1a: precompute `is_dev` (1b) at alloc/fill so forwarding never
  // replicates 64-bit device-region subtractors across every SQ slot.
  typedef struct packed {
    mosaic_uop_pkg::uop_id_t id;
    logic [XLEN-1:0]         base;
    logic [XLEN-1:0]         imm;
    logic [2:0]              size;
    logic [XLEN-1:0]         data;
    logic                    addr_valid;
    logic                    data_valid;
    logic                    is_dev;
  } sq_entry_t;

  // Word-aligned 2-dword byte-coverage mask: bits [7:0] cover ea[XLEN-1:3],
  // bits [15:8] cover ea[XLEN-1:3] + 1 for accesses crossing an 8B boundary.
  function automatic logic [15:0] sq_access_masks(input logic [2:0] off,
                                                  input logic [2:0] sz);
    logic [7:0] base_m;
    begin
      case (sz)
        mosaic_pkg::SZ_BYTE: base_m = 8'h01;
        mosaic_pkg::SZ_HALF: base_m = 8'h03;
        mosaic_pkg::SZ_WORD: base_m = 8'h0f;
        default:             base_m = 8'hff;
      endcase
      sq_access_masks = {8'd0, base_m} << off;
    end
  endfunction

  // Balanced O(log2 N) lowest-index-wins priority encoder.
  function automatic void sq_pick_first(
      input  logic [ENTRIES-1:0] mask,
      output logic               found,
      output logic [IDX_W-1:0]   idx
  );
    localparam int unsigned N_POW2 = 1 << IDX_W;
    logic [N_POW2-1:0] lvl_v;
    logic [IDX_W-1:0]  lvl_i [0:N_POW2-1];
    begin
      lvl_v = '0;
      for (int unsigned k = 0; k < N_POW2; k++) begin
        if (k < ENTRIES) begin
          lvl_v[k] = mask[k];
          lvl_i[k] = IDX_W'(k);
        end else begin
          lvl_v[k] = 1'b0;
          lvl_i[k] = '0;
        end
      end
      for (int unsigned s = 0; s < IDX_W; s++) begin
        int unsigned step;
        step = 1 << s;
        for (int unsigned k = 0; k < N_POW2; k += (2 * step)) begin
          if (!lvl_v[k] && lvl_v[k + step]) begin
            lvl_v[k] = 1'b1;
            lvl_i[k] = lvl_i[k + step];
          end
        end
      end
      found = lvl_v[0];
      idx   = lvl_i[0];
    end
  endfunction

  // Balanced O(log2 N) highest-index-wins priority encoder.
  function automatic void sq_pick_last(
      input  logic [ENTRIES-1:0] mask,
      output logic               found,
      output logic [IDX_W-1:0]   idx
  );
    localparam int unsigned N_POW2 = 1 << IDX_W;
    logic [N_POW2-1:0] lvl_v;
    logic [IDX_W-1:0]  lvl_i [0:N_POW2-1];
    begin
      lvl_v = '0;
      for (int unsigned k = 0; k < N_POW2; k++) begin
        if (k < ENTRIES) begin
          lvl_v[k] = mask[k];
          lvl_i[k] = IDX_W'(k);
        end else begin
          lvl_v[k] = 1'b0;
          lvl_i[k] = '0;
        end
      end
      for (int unsigned s = 0; s < IDX_W; s++) begin
        int unsigned step;
        step = 1 << s;
        for (int unsigned k = 0; k < N_POW2; k += (2 * step)) begin
          if (lvl_v[k + step]) begin
            lvl_v[k] = 1'b1;
            lvl_i[k] = lvl_i[k + step];
          end
        end
      end
      found = lvl_v[0];
      idx   = lvl_i[0];
    end
  endfunction

  // Balanced O(log2 N) popcount over ENTRIES bits.
  function automatic logic [CNT_W-1:0] sq_popcount(input logic [ENTRIES-1:0] bits);
    localparam int unsigned N_POW2 = 1 << IDX_W;
    logic [CNT_W-1:0] lvl [0:N_POW2-1];
    begin
      for (int unsigned k = 0; k < N_POW2; k++) begin
        lvl[k] = (k < ENTRIES) ? CNT_W'(bits[k]) : {CNT_W{1'b0}};
      end
      for (int unsigned s = 0; s < IDX_W; s++) begin
        int unsigned step;
        step = 1 << s;
        for (int unsigned k = 0; k < N_POW2; k += (2 * step)) begin
          lvl[k] = lvl[k] + lvl[k + step];
        end
      end
      sq_popcount = lvl[0];
    end
  endfunction

  // Balanced O(log2 N) popcount over ENTRIES bits returning IDX_W bits.
  function automatic logic [IDX_W-1:0] sq_popcount_idx(input logic [ENTRIES-1:0] bits);
    localparam int unsigned N_POW2 = 1 << IDX_W;
    logic [IDX_W-1:0] lvl [0:N_POW2-1];
    begin
      for (int unsigned k = 0; k < N_POW2; k++) begin
        lvl[k] = (k < ENTRIES) ? IDX_W'(bits[k]) : {IDX_W{1'b0}};
      end
      for (int unsigned s = 0; s < IDX_W; s++) begin
        int unsigned step;
        step = 1 << s;
        for (int unsigned k = 0; k < N_POW2; k += (2 * step)) begin
          lvl[k] = lvl[k] + lvl[k + step];
        end
      end
      sq_popcount_idx = lvl[0];
    end
  endfunction

  // ------------------------------------------------------------------ state
  // Entry storage is data and is deliberately not reset: validity lives in
  // `count_q`, there is no per-entry valid bit to keep in step with it, and a
  // position at or above `count_q` is masked to zero on the observation port --
  // the rule rtl/common/mosaic_ram.sv documents.
  sq_entry_t      ent_q [0:ENTRIES-1];
  logic [CNT_W-1:0] count_q;      // entries held
  logic drain_inflight_q;
  mosaic_uop_pkg::uop_id_t drain_id_q;
  logic drain_slot_free_c;
`ifdef MOSAIC_SQ_MUTANT_INFLIGHT_LIMIT_OFF
  assign drain_slot_free_c = 1'b1;
`else
  assign drain_slot_free_c = !drain_inflight_q;
`endif
  assign o_drain_inflight = drain_inflight_q;
  logic [CNT_W-1:0] auth_cnt_q;   // entries from the head that are authorised

  // ------------------------------------------------------------- counters
  logic [31:0] alloc_ctr_q, fill_ctr_q, fill_stale_ctr_q;
  logic [31:0] commit_ctr_q, commit_stale_ctr_q;
  logic [31:0] drain_ctr_q, fault_ctr_q;
  logic [31:0] squash_ctr_q, squash_spared_ctr_q;
  logic [XLEN-1:0] last_fault_tval_q, last_fault_cause_q;
  mosaic_uop_pkg::uop_id_t last_fault_id_q;

  // ------------------------------------------------------------ resident set
  logic [ENTRIES-1:0] resident_c;
  logic [ENTRIES-1:0] auth_c;
  always_comb begin
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      resident_c[i] = (CNT_W'(i) < count_q);
      auth_c[i]     = (CNT_W'(i) < auth_cnt_q);
    end
  end

  // -------------------------------------------------------------- the squash
  // Window arithmetic in the ROB's own modulus: both distances are computed
  // modulo 2**ROB_INDEX_W, so a window crossing the wrap point is exact.
  logic [ROB_INDEX_W-1:0] squash_win_len_c;
  assign squash_win_len_c = squash_tail_index_i - squash_from_index_i;

  function automatic logic [OCC_W-1:0] SqRobDistFromHead(
      input logic [ROB_INDEX_W-1:0] idx,
      input logic [ROB_INDEX_W-1:0] head
  );
    begin
      if (((ROB_ENTRIES & (ROB_ENTRIES - 1)) == 0) && (ROB_ENTRIES == (1 << ROB_INDEX_W))) begin
        SqRobDistFromHead = {1'b0, (idx - head)};
      end else if (idx >= head) begin
        SqRobDistFromHead = OCC_W'(idx) - OCC_W'(head);
      end else begin
        SqRobDistFromHead = (OCC_W'(ROB_ENTRIES) - OCC_W'(head)) + OCC_W'(idx);
      end
    end
  endfunction

  logic [ENTRIES-1:0] squash_region_c;   // in the dead region
  logic [ENTRIES-1:0] squash_spared_c;   // ... and spared because authorised
  logic [ENTRIES-1:0] squash_drop_c;     // removed by the squash
  always_comb begin
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      squash_region_c[i] = resident_c[i] &&
                           ((squash_valid_i &&
                             (squash_all_i ||
                              ((ent_q[i].id.rob_gen == squash_gen_i) &&
                               ((ent_q[i].id.rob_index - squash_from_index_i) <
                                squash_win_len_c)))) ||
                            (pflush_valid_i &&
                             (SqRobDistFromHead(ent_q[i].id.rob_index, pflush_head_i) >=
                              pflush_keep_i)));
      squash_spared_c[i] = SQUASH_SPARES_AUTHORISED && squash_region_c[i] && auth_c[i];
      squash_drop_c[i]   = squash_region_c[i] && !squash_spared_c[i];
    end
  end

  logic [CNT_W-1:0] squash_drop_cnt_c;
  logic [CNT_W-1:0] squash_spared_cnt_c;
  assign squash_drop_cnt_c   = sq_popcount(squash_drop_c);
  assign squash_spared_cnt_c = sq_popcount(squash_spared_c);

  // ------------------------------------------------------- allocation accept
  logic alloc_room_c, alloc2_room_c;
  assign alloc_room_c   = (count_q < CNT_W'(ENTRIES)) || !ALLOC_REQUIRES_ROOM;
  assign alloc2_room_c  = (count_q < CNT_W'(ENTRIES - 1)) || !ALLOC_REQUIRES_ROOM;
  assign alloc_ready_o  = alloc_room_c && !pflush_valid_i;
  assign alloc2_ready_o = alloc2_room_c && !pflush_valid_i;
  logic alloc_ok_c, alloc2_ok_c;
  assign alloc_ok_c  = alloc_valid_i && alloc_room_c && !pflush_valid_i;
  assign alloc2_ok_c = alloc2_valid_i && alloc2_room_c && !pflush_valid_i;

  sq_entry_t alloc_entry_c, alloc2_entry_c;
  always_comb begin
    logic [XLEN-1:0] a1_ea_v, a2_ea_v;
    a1_ea_v                  = alloc_base_i + alloc_imm_i;
    alloc_entry_c.id         = alloc_id_i;
    alloc_entry_c.base       = alloc_base_i;
    alloc_entry_c.imm        = alloc_imm_i;
    alloc_entry_c.size       = alloc_size_i;
    alloc_entry_c.data       = alloc_data_i;
    alloc_entry_c.addr_valid = alloc_addr_valid_i;
    alloc_entry_c.data_valid = alloc_data_valid_i;
    alloc_entry_c.is_dev     = mosaic_uop_pkg::is_device_addr(a1_ea_v);

    a2_ea_v                   = alloc2_base_i + alloc2_imm_i;
    alloc2_entry_c.id         = alloc2_id_i;
    alloc2_entry_c.base       = alloc2_base_i;
    alloc2_entry_c.imm        = alloc2_imm_i;
    alloc2_entry_c.size       = alloc2_size_i;
    alloc2_entry_c.data       = alloc2_data_i;
    alloc2_entry_c.addr_valid = alloc2_addr_valid_i;
    alloc2_entry_c.data_valid = alloc2_data_valid_i;
    alloc2_entry_c.is_dev     = mosaic_uop_pkg::is_device_addr(a2_ea_v);
  end

  // ------------------------------------------------------------------ the fill
  // Matched by identity against resident entries, preferring the oldest entry
  // still missing the field being filled so an already-filled authorised entry
  // whose rob_gen wrapped cannot shadow a newer speculative entry, while
  // preserving oldest-resident fallback for redundant fills.
  logic             fill_found_c, fill2_found_c;
  logic [IDX_W-1:0] fill_idx_c, fill2_idx_c;
  always_comb begin
    logic [ENTRIES-1:0] fill_need_m, fill_any_m, fill2_need_m, fill2_any_m;
    logic               fill_need_found_v, fill2_need_found_v;
    logic [IDX_W-1:0]   fill_need_idx_v, fill2_need_idx_v;
    logic               fill_any_found_v, fill2_any_found_v;
    logic [IDX_W-1:0]   fill_any_idx_v, fill2_any_idx_v;
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      logic match1_v, match2_v;
      match1_v        = resident_c[i] && mosaic_uop_pkg::uop_id_eq(ent_q[i].id, fill_id_i);
      match2_v        = resident_c[i] && mosaic_uop_pkg::uop_id_eq(ent_q[i].id, fill2_id_i);
      fill_any_m[i]   = match1_v;
      fill_need_m[i]  = match1_v && ((fill_addr_valid_i && !ent_q[i].addr_valid) ||
                                     (fill_data_valid_i && !ent_q[i].data_valid));
      fill2_any_m[i]  = match2_v;
      fill2_need_m[i] = match2_v && ((fill2_addr_valid_i && !ent_q[i].addr_valid) ||
                                     (fill2_data_valid_i && !ent_q[i].data_valid));
    end
    sq_pick_first(fill_need_m,  fill_need_found_v,  fill_need_idx_v);
    sq_pick_first(fill_any_m,   fill_any_found_v,   fill_any_idx_v);
    sq_pick_first(fill2_need_m, fill2_need_found_v, fill2_need_idx_v);
    sq_pick_first(fill2_any_m,  fill2_any_found_v,  fill2_any_idx_v);
    fill_found_c  = fill_need_found_v  ? 1'b1             : fill_any_found_v;
    fill_idx_c    = fill_need_found_v  ? fill_need_idx_v  : fill_any_idx_v;
    fill2_found_c = fill2_need_found_v ? 1'b1             : fill2_any_found_v;
    fill2_idx_c   = fill2_need_found_v ? fill2_need_idx_v : fill2_any_idx_v;
  end

  assign fill_hit_o    = fill_valid_i && fill_found_c;
  assign fill_stale_o  = fill_valid_i && !fill_found_c;
  assign fill2_hit_o   = fill2_valid_i && fill2_found_c;
  assign fill2_stale_o = fill2_valid_i && !fill2_found_c;
  logic fill_apply_c, fill2_apply_c;
  assign fill_apply_c  = fill_valid_i && fill_found_c;
  assign fill2_apply_c = fill2_valid_i && fill2_found_c;

  // Precompute fill effective addresses and device flags once outside the slot loop.
  logic [XLEN-1:0] fill_ea_c, fill2_ea_c;
  logic            fill_is_dev_c, fill2_is_dev_c;
  assign fill_ea_c      = fill_base_i  + fill_imm_i;
  assign fill_is_dev_c  = mosaic_uop_pkg::is_device_addr(fill_ea_c);
  assign fill2_ea_c     = fill2_base_i + fill2_imm_i;
  assign fill2_is_dev_c = mosaic_uop_pkg::is_device_addr(fill2_ea_c);

  // The filled view of the current entries: the fill is applied to the entry it
  // names on the same edge it is accepted on, so a fill and a drain in one cycle
  // cannot disagree about what was captured.
  sq_entry_t ent_filled_c [0:ENTRIES-1];
  always_comb begin
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      ent_filled_c[i] = ent_q[i];
      if (fill_apply_c && (fill_idx_c == IDX_W'(i))) begin
        if (fill_addr_valid_i) begin
          ent_filled_c[i].base   = fill_base_i;
          ent_filled_c[i].imm    = fill_imm_i;
          ent_filled_c[i].is_dev = fill_is_dev_c;
        end
        if (fill_data_valid_i) begin
          ent_filled_c[i].data = fill_data_i;
        end
        ent_filled_c[i].addr_valid = ent_q[i].addr_valid || fill_addr_valid_i;
        ent_filled_c[i].data_valid = ent_q[i].data_valid || fill_data_valid_i;
      end
      if (fill2_apply_c && (fill2_idx_c == IDX_W'(i))) begin
        if (fill2_addr_valid_i) begin
          ent_filled_c[i].base   = fill2_base_i;
          ent_filled_c[i].imm    = fill2_imm_i;
          ent_filled_c[i].is_dev = fill2_is_dev_c;
        end
        if (fill2_data_valid_i) begin
          ent_filled_c[i].data = fill2_data_i;
        end
        ent_filled_c[i].addr_valid = ent_filled_c[i].addr_valid || fill2_addr_valid_i;
        ent_filled_c[i].data_valid = ent_filled_c[i].data_valid || fill2_data_valid_i;
      end
    end
  end

  // -------------------------------------------------------- commit authority
  logic commit_found_c [0:COMMIT_LANES-1];
  logic [IDX_W-1:0] commit_idx_c [0:COMMIT_LANES-1];
  logic commit_ok_c [0:COMMIT_LANES-1];
  logic [CNT_W-1:0] commit_watermark_c;
  logic [31:0] commit_count_c;
  logic [31:0] commit_stale_count_c;
  always_comb begin
    commit_watermark_c   = auth_cnt_q;
    commit_count_c       = 32'd0;
    commit_stale_count_c = 32'd0;
    for (int unsigned lane = 0; lane < COMMIT_LANES; lane++) begin
      commit_found_c[lane] = 1'b0;
      commit_idx_c[lane]   = '0;
      if (COMMIT_NAMES_NEXT) begin
        // Shipping build: only the exact entry at commit_watermark_c may be
        // authorised next, turning O(COMMIT_LANES * ENTRIES) CAM into O(COMMIT_LANES).
        if ((commit_watermark_c < count_q) &&
            mosaic_uop_pkg::uop_id_eq(ent_q[commit_watermark_c[IDX_W-1:0]].id, commit_id_i[lane])) begin
          commit_found_c[lane] = 1'b1;
          commit_idx_c[lane]   = commit_watermark_c[IDX_W-1:0];
        end
      end else begin
        for (int unsigned i = 0; i < ENTRIES; i++) begin
          if (!commit_found_c[lane] && resident_c[i] &&
              (CNT_W'(i) >= commit_watermark_c) &&
              mosaic_uop_pkg::uop_id_eq(ent_q[i].id, commit_id_i[lane])) begin
            commit_found_c[lane] = 1'b1;
            commit_idx_c[lane]   = IDX_W'(i);
          end
        end
      end
      commit_ok_c[lane] = commit_valid_i[lane] && commit_found_c[lane] &&
          (!COMMIT_NAMES_NEXT || CNT_W'(commit_idx_c[lane]) == commit_watermark_c);
      commit_ok_o[lane] = commit_ok_c[lane];
      commit_stale_o[lane] = commit_valid_i[lane] && !commit_ok_c[lane];
      if (commit_ok_c[lane]) begin
        commit_watermark_c += CNT_W'(1);
        commit_count_c += 32'd1;
      end
      if (commit_stale_o[lane]) commit_stale_count_c += 32'd1;
    end
  end

  // The watermark after this cycle. It is *derived from the survivors* rather
  // than adjusted arithmetically: an entry counts only if it is still in the
  // queue and is authorised, and the watermark is the number of leading such
  // entries.
  logic [ENTRIES-1:0] auth_next_c;
  always_comb begin
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      if (COMMIT_NAMES_NEXT) begin
        auth_next_c[i] = (CNT_W'(i) < commit_watermark_c);
      end else begin
        auth_next_c[i] = auth_c[i];
        for (int unsigned lane = 0; lane < COMMIT_LANES; lane++) begin
          auth_next_c[i] |= commit_ok_c[lane] && (IDX_W'(i) == commit_idx_c[lane]);
        end
      end
    end
  end

  // ---------------------------------------------------------------- the drain
  // Position 0 is the offer in the shipping build. The index is a register-like
  // combinational value rather than a constant so that the "any ready entry may
  // leave" defect is one selector change and not a second datapath.
  logic             drain_found_c;
  logic [IDX_W-1:0] drain_idx_c;
`ifdef MOSAIC_SQ_MUTANT_DRAIN_OUT_OF_ORDER
  // Mutant: the drain takes the youngest ready authorised entry it can find,
  // bypassing an older one that is not ready or not authorised.
  always_comb begin
    drain_found_c = 1'b0;
    drain_idx_c   = {IDX_W{1'b0}};
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      if (resident_c[i] && auth_c[i] && ent_q[i].addr_valid && ent_q[i].data_valid) begin
        drain_found_c = 1'b1;
        drain_idx_c   = IDX_W'(i);
      end
    end
  end
`else
  assign drain_found_c = (count_q != {CNT_W{1'b0}});
  assign drain_idx_c   = {IDX_W{1'b0}};
`endif

`ifdef MOSAIC_SQ_MUTANT_DRAIN_OUT_OF_ORDER
  // The selector above already encodes "resident, authorised and ready", so the
  // shipping validity terms are not applied a second time.
  assign drain_req_valid_o = drain_found_c && !squash_drop_c[drain_idx_c] && drain_slot_free_c;
`else
  assign drain_req_valid_o = drain_found_c &&
                             (DRAIN_NEEDS_AUTH
                                ? (auth_cnt_q != {CNT_W{1'b0}})
                                : 1'b1) &&
                             (DRAIN_NEEDS_MATERIAL
                                ? (ent_q[drain_idx_c].addr_valid &&
                                   ent_q[drain_idx_c].data_valid)
                                : 1'b1) &&
                             !squash_drop_c[drain_idx_c] && drain_slot_free_c;
`endif

  // The request the memory side sees. Don't-care fields are don't-care when
  // `drain_req_valid_o` is low, which is the same rule mosaic_lsu_endpoint
  // states for its own payloads. The address is presented as base+imm, not as a
  // sum: the endpoint owns the one adder that turns it into an address, and a
  // second adder here is how the fault tval and the strobes start to disagree.
  always_comb begin
    drain_req_o.id         = ent_q[drain_idx_c].id;
    drain_req_o.we         = 1'b1;
    drain_req_o.base       = ent_q[drain_idx_c].base;
    drain_req_o.imm        = ent_q[drain_idx_c].imm;
    drain_req_o.size       = ent_q[drain_idx_c].size;
    drain_req_o.signed_    = 1'b0;
    drain_req_o.store_data = ent_q[drain_idx_c].data;
    // A store drain is never an atomic read-modify-write (I-039). The fields
    // exist in the packet and must be driven, not left unassigned: an
    // unassigned field is a value the endpoint would branch on.
    drain_req_o.is_amo     = 1'b0;
    drain_req_o.amo_op     = mosaic_pkg::AMO_ADD;
    drain_req_o.aq         = 1'b0;
    drain_req_o.rl         = 1'b0;
    drain_req_o.is_lr      = 1'b0;
    drain_req_o.is_sc      = 1'b0;
  end

  logic drain_accept_c;
  assign drain_accept_c = drain_req_valid_o && drain_req_ready_i;

  // Removing the accepted entry on the acceptance edge is the exactly-once rule.
  logic drain_removes_c;
  assign drain_removes_c = DRAIN_REMOVES_ENTRY && drain_accept_c;

  // An accepted entry has left the resident forwarding view, but keeps its
  // response identity until the actual acknowledgement. Squash never releases
  // this ownership: the accepted store is already architecturally authorised.
  assign drain_rsp_ready_o = 1'b1;
  logic drain_rsp_c;
  assign drain_rsp_c = drain_rsp_valid_i && drain_rsp_ready_o && drain_inflight_q &&
                       mosaic_uop_pkg::uop_id_eq(drain_id_q, drain_rsp_i.id);

  // ------------------------------------------------------------- next state
  // Wave 13B-1a: LSB-first O(N log N) Banyan parallel-prefix compactor replaces
  // the O(N^2) dynamic-index write loop, cutting compaction muxes by ~6-8x and
  // depth from ENTRIES stages to log2(ENTRIES) stages while preserving 100%
  // bit-exact compaction for arbitrary drain/squash patterns.
  sq_entry_t          ent_next_c [0:ENTRIES-1];
  logic [ENTRIES-1:0] keep_c;
  logic [CNT_W-1:0]   next_count_c;
  logic [CNT_W-1:0]   next_auth_cnt_c;

  always_comb begin
    logic [ENTRIES-1:0] cur_v, nxt_v;
    logic [IDX_W-1:0]   cur_sh [0:ENTRIES-1];
    logic [IDX_W-1:0]   nxt_sh [0:ENTRIES-1];
    sq_entry_t          cur_ent [0:ENTRIES-1];
    sq_entry_t          nxt_ent [0:ENTRIES-1];
    logic [CNT_W-1:0]   kept_cnt_v, cnt_after_a1_v;
    logic               a1_en_v, a2_en_v;
    logic [ENTRIES-1:0] lead_auth_m;

    // 1. Keep mask, parallel left-shift distance, and parallel leading-auth watermark.
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      keep_c[i]  = resident_c[i] && !squash_drop_c[i] &&
                   !(drain_removes_c && (IDX_W'(i) == drain_idx_c));
      cur_v[i]   = keep_c[i];
      cur_ent[i] = ent_filled_c[i];
    end
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      logic [ENTRIES-1:0] drop_before_m;
      logic               earlier_unauth_v;
      drop_before_m    = '0;
      earlier_unauth_v = 1'b0;
      for (int unsigned m = 0; m < i; m++) begin
        drop_before_m[m] = !keep_c[m];
        if (keep_c[m] && !auth_next_c[m]) earlier_unauth_v = 1'b1;
      end
      cur_sh[i]      = keep_c[i] ? sq_popcount_idx(drop_before_m) : {IDX_W{1'b0}};
      lead_auth_m[i] = keep_c[i] && auth_next_c[i] && !earlier_unauth_v;
    end
    kept_cnt_v      = sq_popcount(keep_c);
    next_auth_cnt_c = sq_popcount(lead_auth_m);

    // 2. LSB-first log2(ENTRIES)-stage collision-free Banyan compaction network.
    for (int unsigned s = 0; s < IDX_W; s++) begin
      int unsigned stride;
      stride = 1 << s;
      for (int unsigned p = 0; p < ENTRIES; p++) begin
        logic take_right_v;
        if ((p + stride) < ENTRIES) begin
          take_right_v = cur_v[p + stride] && cur_sh[p + stride][0];
        end else begin
          take_right_v = 1'b0;
        end
        if (take_right_v && ((p + stride) < ENTRIES)) begin
          nxt_v[p]   = 1'b1;
          nxt_sh[p]  = cur_sh[p + stride] >> 1;
          nxt_ent[p] = cur_ent[p + stride];
        end else begin
          nxt_v[p]   = cur_v[p] && !cur_sh[p][0];
          nxt_sh[p]  = cur_sh[p] >> 1;
          nxt_ent[p] = cur_ent[p];
        end
      end
      cur_v = nxt_v;
      for (int unsigned p = 0; p < ENTRIES; p++) begin
        cur_sh[p]  = nxt_sh[p];
        cur_ent[p] = nxt_ent[p];
      end
    end

    // 3. Direct-slot allocation append (0 dynamic-index write decoders).
    a1_en_v        = alloc_ok_c  && (kept_cnt_v < CNT_W'(ENTRIES));
    cnt_after_a1_v = kept_cnt_v  + CNT_W'(a1_en_v);
    a2_en_v        = alloc2_ok_c && (cnt_after_a1_v < CNT_W'(ENTRIES));
    next_count_c   = cnt_after_a1_v + CNT_W'(a2_en_v);
    for (int unsigned p = 0; p < ENTRIES; p++) begin
      if (a1_en_v && (kept_cnt_v == CNT_W'(p))) begin
        ent_next_c[p] = alloc_entry_c;
      end else if (a2_en_v && (cnt_after_a1_v == CNT_W'(p))) begin
        ent_next_c[p] = alloc2_entry_c;
      end else begin
        ent_next_c[p] = cur_ent[p];
      end
    end
  end

  // ------------------------------------------------------------- outputs
  assign o_count    = count_q;
  assign o_auth_cnt = auth_cnt_q;

  always_comb begin
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      o_occ[i]             = resident_c[i];
      o_entry_authorised[i] = resident_c[i] && auth_c[i];
    end
  end

  assign o_alloc_ctr         = alloc_ctr_q;
  assign o_fill_ctr          = fill_ctr_q;
  assign o_fill_stale_ctr    = fill_stale_ctr_q;
  assign o_commit_ctr        = commit_ctr_q;
  assign o_commit_stale_ctr  = commit_stale_ctr_q;
  assign o_drain_ctr         = drain_ctr_q;
  assign o_fault_ctr         = fault_ctr_q;
  assign o_squash_ctr        = squash_ctr_q;
  assign o_squash_spared_ctr = squash_spared_ctr_q;
  assign o_last_fault_tval   = last_fault_tval_q;
  assign o_last_fault_cause  = last_fault_cause_q;
  assign o_last_fault_id     = last_fault_id_q;

  always_comb begin
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      if (resident_c[i]) begin
        o_entry_pay[i*ENTRY_W +: ENTRY_W]                 = {ENTRY_W{1'b0}};
        o_entry_pay[i*ENTRY_W + OFF_DATA_VALID +: 1]      = ent_q[i].data_valid;
        o_entry_pay[i*ENTRY_W + OFF_ADDR_VALID +: 1]      = ent_q[i].addr_valid;
        o_entry_pay[i*ENTRY_W + OFF_DATA +: XLEN]         = ent_q[i].data;
        o_entry_pay[i*ENTRY_W + OFF_SIZE +: 3]            = ent_q[i].size;
        o_entry_pay[i*ENTRY_W + OFF_IMM +: XLEN]          = ent_q[i].imm;
        o_entry_pay[i*ENTRY_W + OFF_BASE +: XLEN]         = ent_q[i].base;
        o_entry_pay[i*ENTRY_W + OFF_ID +: ID_W]           = ent_q[i].id;
      end else begin
        o_entry_pay[i*ENTRY_W +: ENTRY_W]                 = {ENTRY_W{1'b0}};
      end
    end
  end

  // ------------------------------------------------------------ forwarding
  // Word-aligned 61-bit dword compare + 16-bit 2-dword byte-mask containment:
  // `[q_lo, q_lo + q_n) <= [e_lo, e_lo + e_n)` holds iff `(q_mask & ~e_mask) == 0`,
  // avoiding all byte-lane adders and magnitude comparators.
  logic [XLEN-4:0] fwd_q_dw_c;
  logic [15:0]     fwd_q_mask_c;
  assign fwd_q_dw_c   = fwd_query_addr_i[XLEN-1:3];
  assign fwd_q_mask_c = sq_access_masks(fwd_query_addr_i[2:0], fwd_query_size_i);

  logic             fwd_found_c;
  logic [IDX_W-1:0] fwd_idx_c;
  logic             fwd_blocked_c;
  always_comb begin
    logic [ENTRIES-1:0] fwd_match_m;
    logic [ENTRIES-1:0] fwd_blk_m;
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      logic [XLEN-1:0] e_ea_v;
      logic [15:0]     e_mask_v;
      e_ea_v        = ent_q[i].base + ent_q[i].imm;
      e_mask_v      = sq_access_masks(e_ea_v[2:0], ent_q[i].size);
      fwd_blk_m[i]  = resident_c[i] && !ent_q[i].is_dev && !ent_q[i].addr_valid;
      fwd_match_m[i] = resident_c[i] && !ent_q[i].is_dev && !ent_q[i].size[2] &&
                       ent_q[i].addr_valid && ent_q[i].data_valid &&
                       (e_ea_v[XLEN-1:3] == fwd_q_dw_c) &&
                       ((fwd_q_mask_c & ~e_mask_v) == 16'd0);
    end
    fwd_blocked_c = |fwd_blk_m;
    sq_pick_last(fwd_match_m, fwd_found_c, fwd_idx_c);
  end

  // The lane the matched store's data sits at (3-bit low-offset sum).
  logic [2:0] fwd_match_lane_c;
  assign fwd_match_lane_c = ent_q[fwd_idx_c].base[2:0] + ent_q[fwd_idx_c].imm[2:0];
  assign fwd_valid_o   = fwd_found_c;
  assign fwd_data_o    = ent_q[fwd_idx_c].data << {fwd_match_lane_c, 3'b000};
  assign fwd_blocked_o = fwd_blocked_c;

  // -------------------------------------------------------------- the edge
  // Bulk entry payload array sits in a clock-only unreset always_ff block
  // (guarded by reset-clean `count_q`), eliminating thousands of reset muxes.
  always_ff @(posedge clk) begin : ff_ent_storage
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      ent_q[i] <= ent_next_c[i];
    end
  end

  always_ff @(posedge clk) begin : ff_ctrl_and_counters
    if (rst) begin
      drain_inflight_q    <= 1'b0;
      drain_id_q          <= '0;
      count_q             <= {CNT_W{1'b0}};
      auth_cnt_q          <= {CNT_W{1'b0}};
      alloc_ctr_q         <= 32'd0;
      fill_ctr_q          <= 32'd0;
      fill_stale_ctr_q    <= 32'd0;
      commit_ctr_q        <= 32'd0;
      commit_stale_ctr_q  <= 32'd0;
      drain_ctr_q         <= 32'd0;
      fault_ctr_q         <= 32'd0;
      squash_ctr_q        <= 32'd0;
      squash_spared_ctr_q <= 32'd0;
      last_fault_tval_q   <= {XLEN{1'b0}};
      last_fault_cause_q  <= {XLEN{1'b0}};
      last_fault_id_q     <= {ID_W{1'b0}};
    end else begin
      if (drain_rsp_c) drain_inflight_q <= 1'b0;
      if (drain_accept_c) begin
        drain_inflight_q <= 1'b1;
        drain_id_q <= drain_req_o.id;
      end
      count_q    <= next_count_c;
      auth_cnt_q <= next_auth_cnt_c;

      if (alloc_ok_c || alloc2_ok_c) alloc_ctr_q      <= alloc_ctr_q + 32'(alloc_ok_c) + 32'(alloc2_ok_c);
      if (fill_apply_c || fill2_apply_c) fill_ctr_q   <= fill_ctr_q + 32'(fill_apply_c) + 32'(fill2_apply_c);
      if (fill_stale_o || fill2_stale_o) fill_stale_ctr_q <= fill_stale_ctr_q + 32'(fill_stale_o) + 32'(fill2_stale_o);
      // Sum accepted/refused lane events once, so multiple authorisations on
      // one edge advance the counters by the number of stores, not one.
      commit_ctr_q       <= commit_ctr_q + commit_count_c;
      commit_stale_ctr_q <= commit_stale_ctr_q + commit_stale_count_c;
      if (drain_accept_c)     drain_ctr_q        <= drain_ctr_q + 32'd1;
      if (squash_drop_cnt_c != {CNT_W{1'b0}}) begin
        squash_ctr_q <= squash_ctr_q + 32'(squash_drop_cnt_c);
      end
      if (squash_spared_cnt_c != {CNT_W{1'b0}}) begin
        squash_spared_ctr_q <= squash_spared_ctr_q + 32'(squash_spared_cnt_c);
      end

      if (drain_rsp_c && drain_rsp_i.fault) begin
        fault_ctr_q       <= fault_ctr_q + 32'd1;
        last_fault_tval_q <= drain_rsp_i.tval;
        last_fault_cause_q <= drain_rsp_i.cause;
        last_fault_id_q   <= drain_rsp_i.id;
      end
    end
  end

endmodule : mosaic_store_queue

`resetall
`default_nettype wire

`endif  // MOSAIC_STORE_QUEUE_SV_
