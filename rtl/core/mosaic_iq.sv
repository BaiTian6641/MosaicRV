// ============================================================================
// mosaic_iq -- work package I-022: the local issue queue of one cluster, with
// oldest-ready arbitration to that cluster's configured execution lanes.
//
// Sized entirely from the generated configuration package. Nothing here names a
// depth or grant count: MOSAIC_IQ_ENTRIES, MOSAIC_ALU_PER_CLUSTER, MOSAIC_XLEN,
// MOSAIC_INT_PRF_TAG_W, MOSAIC_MAX_UOPS_PER_MACRO and MOSAIC_ROB_ENTRIES are the
// geometry file's values, read as `localparam`s rather than overridable parameter
// defaults. A parameter default is a second place for the geometry to
// be written down and a parameter a caller may override is a second geometry.
// There is deliberately no `MOSAIC_CLUSTERS` here either: this module is one
// cluster's queue and knows nothing about how many of them the fabric has.
//
// ------------------------------------------------- what one entry holds, why
//
// One entry per **uop**, not per macro-instruction: each execution lane consumes
// one uop at a time, and a macro expanding into three children occupies three
// slots, each with its own identity. An entry carries
//
//   * `uop_id`  {rob_index, rob_gen, uop_index}. The ROB index alone is a
//               wrapping pointer and cannot name an in-flight uop; the
//               generation is what makes a kill aimed at a recycled slot
//               rejectable instead of destructive.
//   * `meta`    mosaic_uop_pkg::uop_meta_t, everything execution needs that is
//               not an operand or a destination: the uop class, the operation
//               and the PC. The PC lives here rather than being read back from
//               the ROB because a branch needs it for its target, its link
//               value and its fall-through; a second ROB read port would make
//               the branch unit's correctness depend on ROB arbitration. It is
//               the same value, written once at dispatch, and the ROB remains
//               the authority for what retires.
//   * `imm`     its immediate, so the FU needs no second lookup.
//   * two sources, each {tag, generation, ready, value}. An operand is named by
//               **(tag, generation)** and never by tag alone; see below.
//   * one destination, {tag, generation}: the single physical register this uop
//               will write. There is exactly one, which is what makes
//               exactly-once ownership checkable rather than aspirational.
//
// The queue does not track *how many* sources a uop has. A source that does not
// exist is presented with its ready bit already set. That keeps one readiness
// rule in one place -- "ready" always means "this entry's slot holds the final
// value of that operand" -- so a zero-source ALU or a branch needs no second
// case in the selection logic and cannot be mis-selected by one.
//
// -------------------------------------------------------- the generation bit
//
// A physical tag is recycled: with MOSAIC_INT_PRF_ENTRIES = 96 the tag is 7 bits
// and names a different value before long. So a source is named by
// (tag, generation), and a broadcast is accepted for an entry only when *both*
// fields match. A broadcast whose tag matches but whose generation does not is
// a broadcast for a *previous* occupant of that physical register; applying it
// would install a stale value into a live uop, which is a wrong result, not a
// lost packet. It is rejected and the rejection is **counted** (`o_wu_stale`)
// rather than absorbed, so "the stale response was rejected" is an observation
// and not a claim.
//
// The generation width is derived rather than chosen. A broadcast is raised only
// after the value is durably written, and a tag cannot be recycled until its
// previous owner has retired, so a broadcast can be in flight for at most as
// many recycles of one tag as there are instructions in flight -- bounded by
// MOSAIC_ROB_ENTRIES. Hence the width must satisfy
//
//     2**TAG_GEN_W > MOSAIC_ROB_ENTRIES          (128 > 64 for p0)
//
// and the same width sizes the ROB generation inside the uop identity, so one
// number carries both meanings and there is nothing to keep in step.
//
// -------------------------------------------------------------------- ages
//
// Age is a wrapping counter, and a wrapping counter is only a usable total order
// if the true distance between any two live entries stays below half the
// modulus. The plan makes that explicit -- "the modulus of the scheduling age
// must exceed twice the largest distance two live entries can be separated by,
// and a modulus *equal* to that bound is a defect" -- so the modulus is derived
// from the depth and the inequality is written out here:
//
//     largest distance between two live entries = DEPTH - 1 = 7
//         (a queue of DEPTH entries holds DEPTH ages, so the extremes of a full
//          queue are DEPTH - 1 apart -- see the invariant below for why that
//          cannot grow)
//     required:  MOD > 2 * (DEPTH - 1)  =  14
//     chosen:    MOD = 2**AGE_W = 2**$clog2(4*DEPTH) = 2**5 = 32  >  14
//
// The bound is **structural**, not an assumption about the workload:
//
//   INVARIANT.  At every cycle the live entries' ages are exactly a contiguous
//               window {B, B+1, ..., B+n-1} modulo the modulus, for some base B
//               and some n <= DEPTH, and `age_ctr` is B + n -- the age the next
//               insertion takes. All arithmetic is modulo the modulus.
//
//   * An insertion appends at the top: it takes `age_ctr`, and `age_ctr` moves up
//     by one.
//   * A removal closes the hole it left: every surviving entry *younger* than a
//     removed entry steps down by one per removed entry below it, so the
//     survivors are again contiguous and the window does not grow.
//   * When the removed entry *was* the base, the survivors are **not** stepped
//     down for it: the window is allowed to slide up instead. That is the whole
//     mechanism by which the counter wraps, and it is the difference between an
//     age field that never wraps (and so never exercises the modular
//     comparison) and one that does.
//
// So the live ages stay inside a window of at most DEPTH values however long the
// machine runs and however badly the removals interleave, and the maximum true
// distance the modular comparison ever has to resolve is DEPTH - 1. That is what
// makes the inequality above a proof rather than a hope. A design that let the
// window grow -- by leaving a hole unfilled, which is the tempting "just let
// `age_ctr` free-run" simplification -- has an *unbounded* separation between
// two long-lived entries and no width saves it. That is the failure the bound
// is about, and it is what `MOSAIC_IQ_MUTANT_NARROW_AGE` is sized against: at a
// modulus of 8 a full window of 8 spans 7, which is more than half the modulus,
// so the extremes of a full queue are no longer ordered and the oldest entry
// stops being recognisable as the oldest.
//
// The window slides whenever the oldest entry leaves, so a queue that is
// issued steadily walks its window right around the modulus: the counter wraps
// after 32 grants for p0, and the unit test drives it across the wrap with a
// full queue live and checks that the selection is still the oldest one.
//
// ----------------------------------------------------------- the four ports
//
// insert  one uop per cycle from this cluster's dispatch. `ins_ready` is a
//         function of the registered occupancy alone: it is 0 exactly when the
//         queue is full. It does **not** consult `grant_ready`, so no
//         combinational path runs from the functional unit back to dispatch, and
//         a full queue costs one cycle of dispatch even in the cycle it drains.
//         The producer holds the payload while `ins_valid && !ins_ready`, which
//         is the rule every other channel in this tree follows.
//
// wakeup  a per-cycle **broadcast** of one durable result. Durable means the
//         value is written before the broadcast is raised, so an operand that
//         misses this cycle's broadcast is not lost: a uop dispatched later
//         takes the ready bit and the value from the operand collector, not from
//         this port. Nothing here is a speculative ready.
//
// grant   configured-width issue lanes. Lane 0 accepts every class; additional
//         lanes select only ALU entries so shared branch/MD/FP routes remain
//         single port. Each lane holds its own grant until accepted. Selection
//         excludes every outstanding or already selected slot, even when a
//         neighbouring lane stalls. `grant_enable` disables new selection, not
//         an outstanding offer; the per-slot granted bit retains ownership.
//
// kill    removes the named macro's uops and, with `kill_younger`, every entry
//         younger than the oldest of them. Kill has priority over an
//         outstanding grant: a squashed uop must not issue, so a kill naming
//         the entry currently presented withdraws the grant in that same cycle.
//         The alternative -- let the FU accept a dead uop -- is the only way to
//         "issue a uop that is not live", which the card blocks. A consumer must
//         therefore tolerate a grant withdrawn by a simultaneous flush; a flush
//         is a global event it is handling anyway.
//
// A kill whose named macro is not in the queue removes nothing. That is the
// safe direction: a kill is a subtraction from what is resident, and a kill that
// matches nothing cannot have been meant to remove something that arrived after
// it. I-016's flush and this port are the two halves of one contract, and the
// integration owner wires them so that a squashed macro's uops are still in
// their queues or have already been granted.
//
// ------------------------------------------------------ same-cycle wakeup
//
// An entry inserted this cycle whose operand is produced this cycle is
// selectable this cycle, and the value it presents is the broadcast one rather
// than whatever the insert bus happened to carry. Both halves matter: readiness
// and payload. The offered entry is always the *youngest* -- its age is the top
// of the window by the invariant above -- so a lane considers it only after
// every eligible resident is already owned by another lane or selected first.
// A same-cycle insertion therefore cannot overtake an older eligible resident,
// and only one lane can own that insertion.
//
// ------------------------------------------------------- reset and storage
//
// `rst` is synchronous and active high. It clears the valid vector, the granted
// vector, the occupancy, the allocation pointer, the age counter and the
// counters. It clears **nothing else**: tags, generations, values, immediates
// and ages are entry data, and clearing DEPTH of them would give every entry a
// full reset, which is the rule rtl/common/mosaic_ram.sv documents against.
// Validity is held outside the entry arrays in an explicit packed vector,
// exactly as the RAM's worked example prescribes.
//
// The entry arrays are register state, not RAM. A slot is written by an
// insertion, written again by any number of broadcasts, and read by the grant,
// by the kill matcher and by the observation port in arbitrary order: that is
// multi-port register state, so these reads are combinational reads of
// registers, which is what the silicon does. This module is not "a RAM with a
// port bolted on" and does not claim to behave like one.
//
// Because reset is synchronous, the outputs still show the pre-reset state
// during the reset cycle itself and are clean from the first cycle after the
// reset edge. `ins_ready` and `grant_valid` are forced low while `rst` is high,
// so a transfer cannot be *reported* during a reset cycle: a producer that sees
// `ins_ready` low keeps its offer and the offer is taken the first cycle after
// reset.
//
// -------------------------------------------------------- exactly-once, etc.
//
// The invariants are exported rather than asserted in prose:
//
//     o_ins_total == o_grant_total + o_kill_total + o_count
//
// Every inserted uop leaves the queue exactly once: granted, killed, or still
// held. `o_wu_*` classify every broadcast into exactly one of matched / dup /
// stale / miss, so no broadcast is silently absorbed and no duplicate producer
// overwrites a value that is already there. `o_dst_conflict` is raised when two
// live entries name the same destination (tag, generation) -- one result, one
// destination, and a second producer for a destination is *reported*, not merged
// into the first, because two uops writing one physical register version is not
// a race to arbitrate but a producer that must not exist.
//
// ------------------------------------------------------------------ mutants
//
// -DMOSAIC_IQ_MUTANT_<n> injects one defect used to prove the case can fail.
// The shipping build defines none of them; the table with real output is in
// results/reports/I-022-iq.md.
// ============================================================================

`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
// The generated header declares one localparam per configuration knob for the
// whole project. This module names five of them; the rest belong to other
// modules and are unused *here* by construction, not by omission.
// `mosaic_uop_pkg` carries the frozen identity, operand and metadata packets
// and includes the generated packages itself, so this file needs no second
// include of its own -- and `mosaic_cfg_pkg.svh` is generated without an include
// guard, so a second include in one compilation unit would be a duplicate
// package definition.
`include "mosaic_uop_pkg.sv"
/* verilator lint_on UNUSEDPARAM */
// The age width, chosen by a macro rather than by `ifdef inside the parameter
// port list, which Verilator 5.052 does not parse. Both branches read the same
// generated constant, so the geometry still has exactly one home.
  // 2**AGE_W = 4*DEPTH = 32 > 2*(DEPTH-1) = 14. See the header for the
  // derivation, for why the bound is structural rather than a hope about the
  // workload, and for the elaboration guard below that rejects a width which does
  // not meet it.
  `define MOSAIC_IQ_AGE_W $clog2(4 * mosaic_cfg_pkg::MOSAIC_IQ_ENTRIES)


module mosaic_iq #(
  parameter int unsigned EXTRA_WU = 0,
  parameter bit          FUS_ALU_ANY_LANE = 1'b0,
  localparam int unsigned EWU_N   = (EXTRA_WU > 0) ? EXTRA_WU : 1,
  // Geometry, from the generated package only. `localparam` and not `parameter`
  // on purpose: see the note above the port list.
  localparam int unsigned DEPTH       = mosaic_cfg_pkg::MOSAIC_IQ_ENTRIES,
  localparam int unsigned GRANTS      = mosaic_cfg_pkg::MOSAIC_ALU_PER_CLUSTER,
  localparam int unsigned XLEN        = mosaic_cfg_pkg::MOSAIC_XLEN,
  localparam int unsigned TAG_W       = mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W,
  localparam int unsigned ROB_INDEX_W = mosaic_cfg_pkg::MOSAIC_ROB_INDEX_W,
  localparam int unsigned MAX_UOPS    = mosaic_cfg_pkg::MOSAIC_MAX_UOPS_PER_MACRO,

  // The generation carried by every tag and by the uop identity. Derived, with
  // the bound written out in the header: 2**TAG_GEN_W must exceed the number of
  // instructions that can be in flight.
  localparam int unsigned TAG_GEN_W   =
      $clog2(mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES) + 1,
  localparam int unsigned ROB_GEN_W   = TAG_GEN_W,
  localparam int unsigned UOP_W       = (MAX_UOPS <= 1) ? 1 : $clog2(MAX_UOPS),

  // See the `define above the module for the mutant and for the derivation.
  localparam int unsigned AGE_W        = `MOSAIC_IQ_AGE_W,

  // Derived, and therefore not overridable. The age modulus is written out in
  // the guard below rather than named here, so there is no second place for it.
  localparam int unsigned IDX_W       = (DEPTH <= 1) ? 1 : $clog2(DEPTH),
  localparam int unsigned CNT_W       = $clog2(DEPTH + 1),
  localparam int unsigned UOP_ID_W    = ROB_INDEX_W + ROB_GEN_W + UOP_W,
  localparam int unsigned ROB_ENTRIES = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES,
  localparam int unsigned ROB_OCC_W   = $clog2(ROB_ENTRIES + 1)
) (
  input  logic                     clk,
  input  logic                     rst,

  // ------------------------------------------------------------------ insert
  input  logic                     ins_valid,
  output logic                     ins_ready,
  input  logic [UOP_ID_W-1:0]      ins_uop,
  input  mosaic_uop_pkg::uop_meta_t ins_meta,      // class, op, PC (see header)
  input  logic [XLEN-1:0]          ins_imm,
  input  logic [TAG_W-1:0]         ins_src1_tag,
  input  logic [TAG_GEN_W-1:0]     ins_src1_gen,
  input  logic                     ins_src1_ready,
  input  logic [XLEN-1:0]          ins_src1_val,
  input  logic [TAG_W-1:0]         ins_src2_tag,
  input  logic [TAG_GEN_W-1:0]     ins_src2_gen,
  input  logic                     ins_src2_ready,
  input  logic [XLEN-1:0]          ins_src2_val,
  input  logic [TAG_W-1:0]         ins_src3_tag,
  input  logic [TAG_GEN_W-1:0]     ins_src3_gen,
  input  logic                     ins_src3_ready,
  input  logic [XLEN-1:0]          ins_src3_val,
  input  logic [TAG_W-1:0]         ins_dst_tag,
  input  logic [TAG_GEN_W-1:0]     ins_dst_gen,

  // Optional 2nd parallel insert port (default-off for legacy / W1 / W2)
  input  logic                     ins1_valid      = 1'b0,
  output logic                     ins1_ready,
  input  logic [UOP_ID_W-1:0]      ins1_uop        = '0,
  input  mosaic_uop_pkg::uop_meta_t ins1_meta      = '0,
  input  logic [XLEN-1:0]          ins1_imm        = '0,
  input  logic [TAG_W-1:0]         ins1_src1_tag   = '0,
  input  logic [TAG_GEN_W-1:0]     ins1_src1_gen   = '0,
  input  logic                     ins1_src1_ready = 1'b0,
  input  logic [XLEN-1:0]          ins1_src1_val   = '0,
  input  logic [TAG_W-1:0]         ins1_src2_tag   = '0,
  input  logic [TAG_GEN_W-1:0]     ins1_src2_gen   = '0,
  input  logic                     ins1_src2_ready = 1'b0,
  input  logic [XLEN-1:0]          ins1_src2_val   = '0,
  input  logic [TAG_W-1:0]         ins1_src3_tag   = '0,
  input  logic [TAG_GEN_W-1:0]     ins1_src3_gen   = '0,
  input  logic                     ins1_src3_ready = 1'b0,
  input  logic [XLEN-1:0]          ins1_src3_val   = '0,
  input  logic [TAG_W-1:0]         ins1_dst_tag    = '0,
  input  logic [TAG_GEN_W-1:0]     ins1_dst_gen    = '0,

  // ------------------------------------------------------------------ wakeup
  // One durable result, broadcast to every entry. Accepted for an entry only
  // when the tag *and* the generation match and the operand is not ready
  // already.
  input  logic                     wu_valid,
  input  logic [TAG_W-1:0]         wu_tag,
  input  logic [TAG_GEN_W-1:0]     wu_gen,
  input  logic [XLEN-1:0]          wu_val,

  // ------------------------------------- an earlier value-visible wakeup (I-029)
  // The cluster's local bypass (I-027) taps its own functional unit's result one
  // cycle before the durable writeback broadcast reaches this queue, and offers
  // it here. The rule is the durable port's exactly -- an exact (tag,
  // generation) match against an operand that is *not* ready, an already-ready
  // operand left alone, and a later broadcast of the same identity still the
  // duplicate it already is -- so the durable path is untouched and a consumer
  // woken from here reads the same value it would have read one cycle later.
  // The port defaults inactive, so an instantiation that predates the bypass is
  // bit-identical.
  input  logic                     wu2_valid = 1'b0,
  input  logic [TAG_W-1:0]         wu2_tag   = '0,
  input  logic [TAG_GEN_W-1:0]     wu2_gen   = '0,
  input  logic [XLEN-1:0]          wu2_val   = '0,

  // Optional 4th value-visible wakeup (slot 1 of dual-wide writeback).
  input  logic                     wu3_valid = 1'b0,
  input  logic [TAG_W-1:0]         wu3_tag   = '0,
  input  logic [TAG_GEN_W-1:0]     wu3_gen   = '0,
  input  logic [XLEN-1:0]          wu3_val   = '0,
  // Optional 5th-7th value-visible wakeups (registered cross-cluster / LSU).
  input  logic                     wu4_valid = 1'b0,
  input  logic [TAG_W-1:0]         wu4_tag   = '0,
  input  logic [TAG_GEN_W-1:0]     wu4_gen   = '0,
  input  logic [XLEN-1:0]          wu4_val   = '0,
  input  logic                     wu5_valid = 1'b0,
  input  logic [TAG_W-1:0]         wu5_tag   = '0,
  input  logic [TAG_GEN_W-1:0]     wu5_gen   = '0,
  input  logic [XLEN-1:0]          wu5_val   = '0,
  input  logic                     wu6_valid = 1'b0,
  input  logic [TAG_W-1:0]         wu6_tag   = '0,
  input  logic [TAG_GEN_W-1:0]     wu6_gen   = '0,
  input  logic [XLEN-1:0]          wu6_val   = '0,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [EWU_N-1:0]           wux_valid = '0,
  input  logic [EWU_N*TAG_W-1:0]     wux_tag   = '0,
  input  logic [EWU_N*TAG_GEN_W-1:0] wux_gen   = '0,
  input  logic [EWU_N*XLEN-1:0]      wux_val   = '0,
  /* verilator lint_on UNUSEDSIGNAL */

  // ------------------------------------------------------------------- grant
  input  logic [GRANTS-1:0]         grant_enable,
  output logic [GRANTS-1:0]         grant_valid,
  input  logic [GRANTS-1:0]         grant_ready,
  output logic [UOP_ID_W-1:0]      grant_uop [GRANTS],
  output mosaic_uop_pkg::uop_meta_t grant_meta [GRANTS],
  output logic [XLEN-1:0]          grant_imm [GRANTS],
  output logic [XLEN-1:0]          grant_a [GRANTS],
  output logic [XLEN-1:0]          grant_b [GRANTS],
  output logic [XLEN-1:0]          grant_c [GRANTS],
  output logic [TAG_W-1:0]         grant_dst_tag [GRANTS],
  output logic [TAG_GEN_W-1:0]     grant_dst_gen [GRANTS],
  output logic [IDX_W-1:0]         grant_index [GRANTS],

  // -------------------------------------------------------------------- kill
  input  logic                     kill_valid,
  input  logic [ROB_INDEX_W-1:0]   kill_rob_index,
  input  logic [ROB_GEN_W-1:0]     kill_rob_gen,
  input  logic                     kill_younger,    // also drop younger entries
  input  logic                     flush_all_i = 1'b0,
  input  logic                     pflush_valid_i = 1'b0,
  input  logic [ROB_INDEX_W-1:0]   pflush_head_i = '0,
  input  logic [ROB_OCC_W-1:0]     pflush_keep_i = '0,

  // ------------------------------------------------------------------ status
  output logic [DEPTH-1:0]           o_occupied,      // one bit per slot

  output logic [CNT_W-1:0]         o_count,
  output logic                     o_full,
  output logic                     o_dst_conflict,  // two live entries, one dst
  output logic [AGE_W-1:0]         o_age_ctr,       // age the next insertion takes
  output logic [IDX_W-1:0]         o_alloc_index,   // slot an insert would take

  // ------------------------------------------------------------- observation
  // A combinational view of one slot by index; the unit test sweeps it over
  // every slot every cycle. A functional consumer has no business reading it:
  // the grant, the status words and the counters are the queue's interface and
  // this is a verification and debug port. Every field is a don't-care when
  // `obs_valid` is 0, because the slot holds no entry.
  input  logic [IDX_W-1:0]         obs_index,
  output logic                     obs_valid,
  output logic [AGE_W-1:0]         obs_age,
  output logic                     obs_ready,       // every used source ready
  output logic                     obs_granted,     // presented, not yet accepted
  output logic [TAG_W-1:0]         obs_src1_tag,
  output logic [TAG_GEN_W-1:0]     obs_src1_gen,
  output logic [TAG_W-1:0]         obs_src2_tag,
  output logic [TAG_GEN_W-1:0]     obs_src2_gen,
  output logic [TAG_W-1:0]         obs_src3_tag,
  output logic [TAG_GEN_W-1:0]     obs_src3_gen,
  output logic [UOP_ID_W-1:0]      obs_uop,
  output mosaic_uop_pkg::uop_meta_t obs_meta,
  output logic [XLEN-1:0]          obs_imm,
  output logic [TAG_W-1:0]         obs_dst_tag,
  output logic [TAG_GEN_W-1:0]     obs_dst_gen,
  output logic                     obs_src1_ready,
  output logic                     obs_src2_ready,
  output logic [XLEN-1:0]          obs_src1_val,
  output logic [XLEN-1:0]          obs_src2_val,
  output logic                     obs_src3_ready,
  output logic [XLEN-1:0]          obs_src3_val,

  // ---------------------------------------------------------------- counters
  output logic [31:0]              o_ins_total,
  output logic [31:0]              o_grant_total,
  output logic [31:0]              o_kill_total,
  output logic [31:0]              o_wu_total,
  output logic [31:0]              o_wu_matched,
  output logic [31:0]              o_wu_dup,
  output logic [31:0]              o_wu_stale,
  output logic [31:0]              o_wu_miss,
  // Operands resolved by the second, earlier wakeup port (I-027 wired by
  // I-029). It is a separate counter from `o_wu_matched` because it counts a
  // different port: the durable broadcast's own counters keep their meaning.
  output logic [31:0]              o_wu2_matched
);

  // ------------------------------------------------------------------ guards
  // The age modulus rule as an elaboration error rather than a comment. A width
  // at or below 2*(DEPTH-1) is the defect the plan calls out: the extremes of a
  // full window are then at or beyond half the modulus apart and the modular
  // comparison cannot order them.
  localparam bit AGE_MOD_TOO_SMALL = ((1 << AGE_W) <= 2 * (DEPTH - 1));

  // $clog2 can name indices past a smaller queue, so an entry count that does
  // not fill the index space is allowed; every index is range-checked before it
  // reaches an array. For the shipping geometry the check is a tautology, so it
  // is not elaborated at all: emitting a comparison Verilator can prove constant
  // is exactly the dead logic -Wall exists to report.
  localparam bit IDX_NEVER_TRUNCATES = (DEPTH == (1 << IDX_W));

  logic [IDX_W-1:0] obs_index_s;

  generate
    if (IDX_NEVER_TRUNCATES) begin : g_idx_never_truncates
      assign obs_index_s = obs_index;
    end else begin : g_idx_may_truncate
      always_comb begin
        obs_index_s = (obs_index < IDX_W'(DEPTH)) ? obs_index : {IDX_W{1'b0}};
      end
    end

    if (AGE_MOD_TOO_SMALL) begin : g_bad_age_modulus
      mosaic_iq_contract_violation u_age_modulus();
    end
    if (DEPTH < 2) begin : g_bad_depth
      mosaic_iq_contract_violation u_depth();
    end
    if (MAX_UOPS < 1) begin : g_bad_uops
      mosaic_iq_contract_violation u_uops();
    end
    if (GRANTS < 1 || GRANTS > DEPTH) begin : g_bad_grants
      mosaic_iq_contract_violation u_grants();
    end
  endgenerate

  // --------------------------------------------------------------- helpers
  // "a is strictly older than b" in the wrapping age space.
  //
  // The forward distance from a to b is `b - a` modulo the modulus, and that is
  // a real age exactly when it is non-zero. So a is older than b when the
  // *other* difference, `a - b`, is non-zero and has its top bit set: a real
  // age d has `a - b = M - d`, which lands in the upper half of the modulus
  // for every d below M/2, and wraps to the lower half for every d above it.
  //
  // "Below M/2" is exactly what the modulus sizing in the header buys, and the
  // window invariant is what keeps every live pair inside it. A full window at
  // exactly M/2 is the ambiguous case the guard above rules out. Written the
  // other way round -- testing the top bit is clear -- the comparison is exactly
  // inverted, and an entry one step *younger* than its neighbour reads as the
  // older one.
  function automatic logic IsOlder(input logic [AGE_W-1:0] a,
                                   input logic [AGE_W-1:0] b);
    logic [AGE_W-1:0] gap;   // `dist` is a SystemVerilog keyword
    gap = a - b;
    IsOlder = (gap != {AGE_W{1'b0}}) && gap[AGE_W-1];
  endfunction

  function automatic logic [CNT_W-1:0] PopCount(input logic [DEPTH-1:0] mask);
    logic [CNT_W-1:0] n;
    n = {CNT_W{1'b0}};
    for (int unsigned i = 0; i < DEPTH; i++) begin
      if (mask[i]) n = n + CNT_W'(1);
    end
    return n;
  endfunction

  // The uop identity is {rob_index, rob_gen, uop_index}, most significant field
  // first, so a kill names the first two fields and therefore covers every uop
  // of a macro that is being squashed.
  // The uop_index field is deliberately not compared: a kill names a *macro*,
  // and every uop of that macro must go. Verilator reports those uncompared low
  // bits of `id` as unused, which is the point of the function, so the warning
  // is silenced here rather than worked around by comparing a field the kill
  // port does not carry.
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic UopIsMacro(input logic [UOP_ID_W-1:0] id,
                                      input logic [ROB_INDEX_W-1:0] index,
                                      input logic [ROB_GEN_W-1:0] gen);
    // Two independent slices, each exactly as wide as the value it is compared
    // against. The obvious one-expression form -- a range select followed by a
    // part-select inside it -- is legal SystemVerilog that Verilator accepts and
    // slang rejects, so it is not portable across the tools that read this
    // source. Slicing at a computed base rather than through a wider slice also
    // keeps both comparisons width-exact, instead of leaving a truncation implicit
    // in the assignment.
    // The uop_index field is deliberately not compared: a kill names a *macro*,
    // and every uop of that macro must go, so the low bits of `id` are genuinely
    // unused here -- hence the lint_off around this function.
    //
    // The prefix is taken as one flat slice and compared against the expected
    // {rob_gen, rob_index} built by concatenation. Two things that read more
    // naturally are not portable here, and each was found by one lint tool while
    // the other passed the same line: chaining a part-select inside a range select
    // is legal SystemVerilog that one tool accepts and the other rejects, and
    // comparing the wide slice directly against the narrower `gen` is a
    // width-expansion warning, which is an error under this project's gate. The
    // concatenation has plain widths and no replication, and the slice is
    // compared against something of the same width, so neither tool objects.
    // The order of the concatenation is {rob_index, rob_gen}, matching the slice
    // and the documented layout of the identity; the other order is the same
    // width and the same two values and matches the *wrong* field.
    logic [ROB_GEN_W+ROB_INDEX_W-1:0] expected;
    expected = {index, gen};
    UopIsMacro = (id[UOP_ID_W-1 -: (ROB_INDEX_W + ROB_GEN_W)] == expected);
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  function automatic logic [ROB_OCC_W-1:0] RobDistFromHead(
      input logic [ROB_INDEX_W-1:0] idx,
      input logic [ROB_INDEX_W-1:0] head
  );
    if (idx >= head) RobDistFromHead = ROB_OCC_W'(idx) - ROB_OCC_W'(head);
    else             RobDistFromHead = (ROB_OCC_W'(ROB_ENTRIES) - ROB_OCC_W'(head)) + ROB_OCC_W'(idx);
  endfunction

  // ------------------------------------------------------------------- state
  // Entry data. Deliberately not reset: see the reset contract above. `ent_age`
  // is in this list on purpose: it is meaningless without its valid bit, and
  // resetting it would be a second copy of information the valid vector already
  // carries.
  logic [UOP_ID_W-1:0] ent_uop     [0:DEPTH-1];
  mosaic_uop_pkg::uop_meta_t ent_meta [0:DEPTH-1];
  logic [XLEN-1:0]      ent_imm     [0:DEPTH-1];
  logic [TAG_W-1:0]     ent_s1_tag  [0:DEPTH-1];
  logic [TAG_W-1:0]     ent_s2_tag  [0:DEPTH-1];
  logic [TAG_W-1:0]     ent_s3_tag  [0:DEPTH-1];
`ifdef MOSAIC_IQ_MUTANT_NO_GEN_CHECK
  // The mutant drops the generation comparison from the wakeup match, which
  // makes the stored generations dead *by construction* -- that is the defect,
  // stated as a dead net rather than as a subtle one.
  /* verilator lint_off UNUSEDSIGNAL */
`endif
  logic [TAG_GEN_W-1:0] ent_s1_gen  [0:DEPTH-1];
  logic [TAG_GEN_W-1:0] ent_s2_gen  [0:DEPTH-1];
  logic [TAG_GEN_W-1:0] ent_s3_gen  [0:DEPTH-1];
`ifdef MOSAIC_IQ_MUTANT_NO_GEN_CHECK
  /* verilator lint_on UNUSEDSIGNAL */
`endif
  logic [XLEN-1:0]      ent_s1_val  [0:DEPTH-1];
  logic [XLEN-1:0]      ent_s2_val  [0:DEPTH-1];
  logic [XLEN-1:0]      ent_s3_val  [0:DEPTH-1];
  logic [TAG_W-1:0]     ent_dst_tag [0:DEPTH-1];
  logic [TAG_GEN_W-1:0] ent_dst_gen [0:DEPTH-1];
  logic                 ent_s1_rdy  [0:DEPTH-1];
  logic                 ent_s2_rdy  [0:DEPTH-1];
  logic                 ent_s3_rdy  [0:DEPTH-1];
  logic [AGE_W-1:0]     ent_age     [0:DEPTH-1];

  // Validity, and "presented to the FU and not yet accepted", live outside the
  // entry arrays: one bit per slot each, the explicit packed vector the RAM
  // prescribes.
  logic [DEPTH-1:0] slot_valid;
  logic [DEPTH-1:0] slot_granted;
  logic [GRANTS-1:0] pend_valid_q;
  logic [IDX_W-1:0] pend_idx_q [GRANTS];

  logic [IDX_W-1:0] alloc_ptr;
  logic [CNT_W-1:0] occ_cnt;
  logic [AGE_W-1:0] age_ctr;

  logic [31:0] ins_total_q;
  logic [31:0] grant_total_q;
  logic [31:0] kill_total_q;
  logic [31:0] wu_total_q;
  logic [31:0] wu_matched_q;
  logic [31:0] wu_dup_q;
  logic [31:0] wu_stale_q;
  logic [31:0] wu_miss_q;
  logic [31:0] wu2_matched_q;

  // The conservation counters are the registers themselves: there is exactly
  // one place a count can live, so a counter cannot be exported one value behind
  // the state it is counting.
  assign o_ins_total   = ins_total_q;
  assign o_grant_total = grant_total_q;
  assign o_kill_total  = kill_total_q;
  assign o_wu_total    = wu_total_q;
  assign o_wu_matched  = wu_matched_q;
  assign o_wu_dup      = wu_dup_q;
  assign o_wu_stale    = wu_stale_q;
  assign o_wu_miss     = wu_miss_q;
  assign o_wu2_matched = wu2_matched_q;

  // ----------------------------------------------------------------- insert
  // `ins_ready` looks at the registered occupancy and nothing else: no
  // combinational path from `grant_ready`, and `rst` forces the refusal so that
  // no transfer can be reported during a reset cycle.
  assign o_full     = (occ_cnt == CNT_W'(DEPTH));
  assign ins_ready  = !rst && !o_full && !flush_all_i;
  assign ins1_ready = !rst && !flush_all_i && (occ_cnt < CNT_W'(DEPTH - 1));
  assign o_occupied = slot_valid;
  assign o_count    = occ_cnt;
  assign o_age_ctr  = age_ctr;

  // The slots accepted insertions take: the first two free ones at or after
  // `alloc_ptr`, wrapping by explicit comparison so a DEPTH that is not a power
  // of two aliases nothing. The scan is bounded by DEPTH, which is a
  // compile-time constant, so there is no unbounded loop in this file.
  logic             alloc_found, alloc_found1;
  logic [IDX_W-1:0] alloc_slot, alloc_slot1;

  always_comb begin
    logic [IDX_W-1:0] probe;
    alloc_found  = 1'b0;
    alloc_found1 = 1'b0;
    alloc_slot   = {IDX_W{1'b0}};
    alloc_slot1  = {IDX_W{1'b0}};
    probe        = alloc_ptr;
    for (int unsigned k = 0; k < DEPTH; k++) begin
      if (!slot_valid[probe]) begin
        if (!alloc_found) begin
          alloc_found = 1'b1;
          alloc_slot  = probe;
        end else if (!alloc_found1) begin
          alloc_found1 = 1'b1;
          alloc_slot1  = probe;
        end
      end
      probe = (probe == IDX_W'(DEPTH - 1)) ? {IDX_W{1'b0}} : (probe + IDX_W'(1));
    end
  end

  logic ins_fire, ins1_fire;
  assign ins_fire      = ins_valid && ins_ready;
  assign ins1_fire     = ins1_valid && ins1_ready;
  assign o_alloc_index = alloc_found ? alloc_slot : alloc_ptr;

  // ----------------------------------------------------------------- wakeup
  // A hit needs the tag *and* the generation, and needs the source not to be
  // ready already: a second broadcast for an operand that already holds its
  // value is a duplicate producer for that destination and must not overwrite
  // it. `dup` counts that case and `stale` counts the tag-matched,
  // generation-mismatched one, so both are observable refusals.
  logic [DEPTH-1:0] wu_hit1;
  logic [DEPTH-1:0] wu_hit2;
  logic [DEPTH-1:0] wu2_hit1;
  logic [DEPTH-1:0] wu2_hit2;
  logic [DEPTH-1:0] wu3_hit1;
  logic [DEPTH-1:0] wu3_hit2;
  logic [DEPTH-1:0] wu4_hit1;
  logic [DEPTH-1:0] wu4_hit2;
  logic [DEPTH-1:0] wu5_hit1;
  logic [DEPTH-1:0] wu5_hit2;
  logic [DEPTH-1:0] wu6_hit1;
  logic [DEPTH-1:0] wu6_hit2;
  logic [DEPTH-1:0] wu_dup1;
  logic [DEPTH-1:0] wu_dup2;
  logic [DEPTH-1:0] wu_hit3, wu2_hit3, wu3_hit3, wu4_hit3, wu5_hit3, wu6_hit3, wu_dup3;
  logic [DEPTH-1:0] wu_tag_seen;   // this tag on some live source, any gen
  logic [DEPTH-1:0] wux_any_hit1, wux_any_hit2, wux_any_hit3;
  logic [XLEN-1:0]  wux_val1 [0:DEPTH-1], wux_val2 [0:DEPTH-1], wux_val3 [0:DEPTH-1];
  logic             insx_any_hit1, insx_any_hit2, insx_any_hit3;
  logic [XLEN-1:0]  insx_val1, insx_val2, insx_val3;
  logic             ins1x_any_hit1, ins1x_any_hit2, ins1x_any_hit3;
  logic [XLEN-1:0]  ins1x_val1, ins1x_val2, ins1x_val3;

`ifdef MOSAIC_IQ_MUTANT_NO_GEN_CHECK
  // NEGATIVE CONTROL 2: the generation is not compared. A broadcast for a
  // previous occupant of a recycled tag is then taken as the current one, and a
  // stale value is installed into a live uop -- a wrong result, silently.
  always_comb begin
    for (int unsigned i = 0; i < DEPTH; i++) begin
      wu_hit1[i] = wu_valid && slot_valid[i] && !ent_s1_rdy[i] &&
                   (ent_s1_tag[i] == wu_tag);
      wu_hit2[i] = wu_valid && slot_valid[i] && !ent_s2_rdy[i] &&
                   (ent_s2_tag[i] == wu_tag);
      wu2_hit1[i] = wu2_valid && slot_valid[i] && !ent_s1_rdy[i] &&
                    (ent_s1_tag[i] == wu2_tag);
      wu2_hit2[i] = wu2_valid && slot_valid[i] && !ent_s2_rdy[i] &&
                    (ent_s2_tag[i] == wu2_tag);
      wu3_hit1[i] = wu3_valid && slot_valid[i] && !ent_s1_rdy[i] &&
                    (ent_s1_tag[i] == wu3_tag);
      wu3_hit2[i] = wu3_valid && slot_valid[i] && !ent_s2_rdy[i] &&
                    (ent_s2_tag[i] == wu3_tag);
      wu4_hit1[i] = wu4_valid && slot_valid[i] && !ent_s1_rdy[i] &&
                    (ent_s1_tag[i] == wu4_tag);
      wu4_hit2[i] = wu4_valid && slot_valid[i] && !ent_s2_rdy[i] &&
                    (ent_s2_tag[i] == wu4_tag);
      wu5_hit1[i] = wu5_valid && slot_valid[i] && !ent_s1_rdy[i] &&
                    (ent_s1_tag[i] == wu5_tag);
      wu5_hit2[i] = wu5_valid && slot_valid[i] && !ent_s2_rdy[i] &&
                    (ent_s2_tag[i] == wu5_tag);
      wu6_hit1[i] = wu6_valid && slot_valid[i] && !ent_s1_rdy[i] &&
                    (ent_s1_tag[i] == wu6_tag);
      wu6_hit2[i] = wu6_valid && slot_valid[i] && !ent_s2_rdy[i] &&
                    (ent_s2_tag[i] == wu6_tag);
      wu_dup1[i] = wu_valid && slot_valid[i] && ent_s1_rdy[i] &&
                   (ent_s1_tag[i] == wu_tag);
      wu_dup2[i] = wu_valid && slot_valid[i] && ent_s2_rdy[i] &&
                   (ent_s2_tag[i] == wu_tag);
      wu_hit3[i] = wu_valid && slot_valid[i] && ent_meta[i].uses_rs3 &&
                   !ent_s3_rdy[i] && (ent_s3_tag[i] == wu_tag);
      wu2_hit3[i] = wu2_valid && slot_valid[i] && ent_meta[i].uses_rs3 &&
                    !ent_s3_rdy[i] && (ent_s3_tag[i] == wu2_tag);
      wu3_hit3[i] = wu3_valid && slot_valid[i] && ent_meta[i].uses_rs3 &&
                    !ent_s3_rdy[i] && (ent_s3_tag[i] == wu3_tag);
      wu4_hit3[i] = wu4_valid && slot_valid[i] && ent_meta[i].uses_rs3 &&
                    !ent_s3_rdy[i] && (ent_s3_tag[i] == wu4_tag);
      wu5_hit3[i] = wu5_valid && slot_valid[i] && ent_meta[i].uses_rs3 &&
                    !ent_s3_rdy[i] && (ent_s3_tag[i] == wu5_tag);
      wu6_hit3[i] = wu6_valid && slot_valid[i] && ent_meta[i].uses_rs3 &&
                    !ent_s3_rdy[i] && (ent_s3_tag[i] == wu6_tag);
      wu_dup3[i] = wu_valid && slot_valid[i] && ent_meta[i].uses_rs3 &&
                   ent_s3_rdy[i] && (ent_s3_tag[i] == wu_tag);
    end
  end
  always_comb begin
    for (int unsigned i = 0; i < DEPTH; i++) begin
      wu_tag_seen[i] = wu_valid && slot_valid[i] &&
                       ((ent_s1_tag[i] == wu_tag) || (ent_s2_tag[i] == wu_tag) ||
                        (ent_meta[i].uses_rs3 && ent_s3_tag[i] == wu_tag));
    end
  end

`else
  always_comb begin
    for (int unsigned i = 0; i < DEPTH; i++) begin
      wu_hit1[i]     = wu_valid && slot_valid[i] && !ent_s1_rdy[i] &&
                       (ent_s1_tag[i] == wu_tag) && (ent_s1_gen[i] == wu_gen);
      wu_hit2[i]     = wu_valid && slot_valid[i] && !ent_s2_rdy[i] &&
                       (ent_s2_tag[i] == wu_tag) && (ent_s2_gen[i] == wu_gen);
      wu2_hit1[i]    = wu2_valid && slot_valid[i] && !ent_s1_rdy[i] &&
                       (ent_s1_tag[i] == wu2_tag) && (ent_s1_gen[i] == wu2_gen);
      wu2_hit2[i]    = wu2_valid && slot_valid[i] && !ent_s2_rdy[i] &&
                       (ent_s2_tag[i] == wu2_tag) && (ent_s2_gen[i] == wu2_gen);
      wu3_hit1[i]    = wu3_valid && slot_valid[i] && !ent_s1_rdy[i] &&
                       (ent_s1_tag[i] == wu3_tag) && (ent_s1_gen[i] == wu3_gen);
      wu3_hit2[i]    = wu3_valid && slot_valid[i] && !ent_s2_rdy[i] &&
                       (ent_s2_tag[i] == wu3_tag) && (ent_s2_gen[i] == wu3_gen);
      wu4_hit1[i]    = wu4_valid && slot_valid[i] && !ent_s1_rdy[i] &&
                       (ent_s1_tag[i] == wu4_tag) && (ent_s1_gen[i] == wu4_gen);
      wu4_hit2[i]    = wu4_valid && slot_valid[i] && !ent_s2_rdy[i] &&
                       (ent_s2_tag[i] == wu4_tag) && (ent_s2_gen[i] == wu4_gen);
      wu5_hit1[i]    = wu5_valid && slot_valid[i] && !ent_s1_rdy[i] &&
                       (ent_s1_tag[i] == wu5_tag) && (ent_s1_gen[i] == wu5_gen);
      wu5_hit2[i]    = wu5_valid && slot_valid[i] && !ent_s2_rdy[i] &&
                       (ent_s2_tag[i] == wu5_tag) && (ent_s2_gen[i] == wu5_gen);
      wu6_hit1[i]    = wu6_valid && slot_valid[i] && !ent_s1_rdy[i] &&
                       (ent_s1_tag[i] == wu6_tag) && (ent_s1_gen[i] == wu6_gen);
      wu6_hit2[i]    = wu6_valid && slot_valid[i] && !ent_s2_rdy[i] &&
                       (ent_s2_tag[i] == wu6_tag) && (ent_s2_gen[i] == wu6_gen);
      wu_dup1[i]     = wu_valid && slot_valid[i] && ent_s1_rdy[i] &&
                       (ent_s1_tag[i] == wu_tag) && (ent_s1_gen[i] == wu_gen);
      wu_dup2[i]     = wu_valid && slot_valid[i] && ent_s2_rdy[i] &&
                       (ent_s2_tag[i] == wu_tag) && (ent_s2_gen[i] == wu_gen);
      wu_hit3[i]     = wu_valid && slot_valid[i] && ent_meta[i].uses_rs3 &&
                       !ent_s3_rdy[i] && (ent_s3_tag[i] == wu_tag) && (ent_s3_gen[i] == wu_gen);
      wu2_hit3[i]    = wu2_valid && slot_valid[i] && ent_meta[i].uses_rs3 &&
                       !ent_s3_rdy[i] && (ent_s3_tag[i] == wu2_tag) && (ent_s3_gen[i] == wu2_gen);
      wu3_hit3[i]    = wu3_valid && slot_valid[i] && ent_meta[i].uses_rs3 &&
                       !ent_s3_rdy[i] && (ent_s3_tag[i] == wu3_tag) && (ent_s3_gen[i] == wu3_gen);
      wu4_hit3[i]    = wu4_valid && slot_valid[i] && ent_meta[i].uses_rs3 &&
                       !ent_s3_rdy[i] && (ent_s3_tag[i] == wu4_tag) && (ent_s3_gen[i] == wu4_gen);
      wu5_hit3[i]    = wu5_valid && slot_valid[i] && ent_meta[i].uses_rs3 &&
                       !ent_s3_rdy[i] && (ent_s3_tag[i] == wu5_tag) && (ent_s3_gen[i] == wu5_gen);
      wu6_hit3[i]    = wu6_valid && slot_valid[i] && ent_meta[i].uses_rs3 &&
                       !ent_s3_rdy[i] && (ent_s3_tag[i] == wu6_tag) && (ent_s3_gen[i] == wu6_gen);
      wu_dup3[i]     = wu_valid && slot_valid[i] && ent_meta[i].uses_rs3 &&
                       ent_s3_rdy[i] && (ent_s3_tag[i] == wu_tag) && (ent_s3_gen[i] == wu_gen);
      wu_tag_seen[i] = wu_valid && slot_valid[i] &&
                       ((ent_s1_tag[i] == wu_tag) || (ent_s2_tag[i] == wu_tag) ||
                        (ent_meta[i].uses_rs3 && ent_s3_tag[i] == wu_tag));
    end
  end
`endif

  // The offered entry's own hit, generation check included: a broadcast for a
  // stale generation must not make a *newly inserted* entry ready either.
  logic ins_hit1;
  logic ins_hit2;
  logic ins2_hit1;
  logic ins2_hit2;
  logic ins3_hit1;
  logic ins3_hit2;
  logic ins4_hit1;
  logic ins4_hit2;
  logic ins5_hit1;
  logic ins5_hit2;
  logic ins6_hit1;
  logic ins6_hit2;
  logic ins_dup1;
  logic ins_dup2;
  logic ins_hit3, ins2_hit3, ins3_hit3, ins4_hit3, ins5_hit3, ins6_hit3, ins_dup3;
  logic ins1_hit1, ins1_hit2, ins1_hit3;
  logic ins1_2_hit1, ins1_2_hit2, ins1_2_hit3;
  logic ins1_3_hit1, ins1_3_hit2, ins1_3_hit3;
  logic ins1_4_hit1, ins1_4_hit2, ins1_4_hit3;
  logic ins1_5_hit1, ins1_5_hit2, ins1_5_hit3;
  logic ins1_6_hit1, ins1_6_hit2, ins1_6_hit3;
  logic ins1_dup1, ins1_dup2, ins1_dup3;

`ifdef MOSAIC_IQ_MUTANT_NO_SAME_CYCLE_WAKEUP
  // NEGATIVE CONTROL 3: the insert path is not connected to the broadcast at
  // all. An entry dispatched this cycle whose operand is produced this cycle
  // neither becomes ready this cycle nor receives the value, so it waits a whole
  // cycle for a broadcast that has already gone by. The value is not lost
  // forever -- the tag is durable -- but the same-cycle enqueue-and-wakeup case
  // the card names does not happen.
  assign ins_hit1    = 1'b0;
  assign ins_hit2    = 1'b0;
  assign ins_hit3    = 1'b0;
  assign ins3_hit1   = 1'b0;
  assign ins3_hit2   = 1'b0;
  assign ins3_hit3   = 1'b0;
  assign ins1_hit1   = 1'b0;
  assign ins1_hit2   = 1'b0;
  assign ins1_hit3   = 1'b0;
  assign ins1_3_hit1 = 1'b0;
  assign ins1_3_hit2 = 1'b0;
  assign ins1_3_hit3 = 1'b0;
`else
  assign ins_hit1    = wu_valid && ins_valid && !ins_src1_ready &&
                       (ins_src1_tag == wu_tag) && (ins_src1_gen == wu_gen);
  assign ins_hit2    = wu_valid && ins_valid && !ins_src2_ready &&
                       (ins_src2_tag == wu_tag) && (ins_src2_gen == wu_gen);
  assign ins_hit3    = wu_valid && ins_valid && ins_meta.uses_rs3 && !ins_src3_ready &&
                       (ins_src3_tag == wu_tag) && (ins_src3_gen == wu_gen);
  assign ins3_hit1   = wu3_valid && ins_valid && !ins_src1_ready &&
                       (ins_src1_tag == wu3_tag) && (ins_src1_gen == wu3_gen);
  assign ins3_hit2   = wu3_valid && ins_valid && !ins_src2_ready &&
                       (ins_src2_tag == wu3_tag) && (ins_src2_gen == wu3_gen);
  assign ins3_hit3   = wu3_valid && ins_valid && ins_meta.uses_rs3 && !ins_src3_ready &&
                       (ins_src3_tag == wu3_tag) && (ins_src3_gen == wu3_gen);
  assign ins1_hit1   = wu_valid && ins1_valid && !ins1_src1_ready &&
                       (ins1_src1_tag == wu_tag) && (ins1_src1_gen == wu_gen);
  assign ins1_hit2   = wu_valid && ins1_valid && !ins1_src2_ready &&
                       (ins1_src2_tag == wu_tag) && (ins1_src2_gen == wu_gen);
  assign ins1_hit3   = wu_valid && ins1_valid && ins1_meta.uses_rs3 && !ins1_src3_ready &&
                       (ins1_src3_tag == wu_tag) && (ins1_src3_gen == wu_gen);
  assign ins1_3_hit1 = wu3_valid && ins1_valid && !ins1_src1_ready &&
                       (ins1_src1_tag == wu3_tag) && (ins1_src1_gen == wu3_gen);
  assign ins1_3_hit2 = wu3_valid && ins1_valid && !ins1_src2_ready &&
                       (ins1_src2_tag == wu3_tag) && (ins1_src2_gen == wu3_gen);
  assign ins1_3_hit3 = wu3_valid && ins1_valid && ins1_meta.uses_rs3 && !ins1_src3_ready &&
                       (ins1_src3_tag == wu3_tag) && (ins1_src3_gen == wu3_gen);
`endif

  // The second port's same-cycle insert path (I-027 integrated with I-029): a uop
  // dispatched this cycle whose operand the local bypass publishes this cycle is
  // ready in that cycle, exactly as for the durable port. It is unconditional
  // because it is a different port from the one the NO_SAME_CYCLE_WAKEUP
  // control disables.
  assign ins2_hit1 = wu2_valid && ins_valid && !ins_src1_ready &&
                     (ins_src1_tag == wu2_tag) && (ins_src1_gen == wu2_gen);
  assign ins2_hit2 = wu2_valid && ins_valid && !ins_src2_ready &&
                     (ins_src2_tag == wu2_tag) && (ins_src2_gen == wu2_gen);
  assign ins2_hit3 = wu2_valid && ins_valid && ins_meta.uses_rs3 && !ins_src3_ready &&
                     (ins_src3_tag == wu2_tag) && (ins_src3_gen == wu2_gen);

  assign ins4_hit1 = wu4_valid && ins_valid && !ins_src1_ready &&
                     (ins_src1_tag == wu4_tag) && (ins_src1_gen == wu4_gen);
  assign ins4_hit2 = wu4_valid && ins_valid && !ins_src2_ready &&
                     (ins_src2_tag == wu4_tag) && (ins_src2_gen == wu4_gen);
  assign ins4_hit3 = wu4_valid && ins_valid && ins_meta.uses_rs3 && !ins_src3_ready &&
                     (ins_src3_tag == wu4_tag) && (ins_src3_gen == wu4_gen);

  assign ins5_hit1 = wu5_valid && ins_valid && !ins_src1_ready &&
                     (ins_src1_tag == wu5_tag) && (ins_src1_gen == wu5_gen);
  assign ins5_hit2 = wu5_valid && ins_valid && !ins_src2_ready &&
                     (ins_src2_tag == wu5_tag) && (ins_src2_gen == wu5_gen);
  assign ins5_hit3 = wu5_valid && ins_valid && ins_meta.uses_rs3 && !ins_src3_ready &&
                     (ins_src3_tag == wu5_tag) && (ins_src3_gen == wu5_gen);

  assign ins6_hit1 = wu6_valid && ins_valid && !ins_src1_ready &&
                     (ins_src1_tag == wu6_tag) && (ins_src1_gen == wu6_gen);
  assign ins6_hit2 = wu6_valid && ins_valid && !ins_src2_ready &&
                     (ins_src2_tag == wu6_tag) && (ins_src2_gen == wu6_gen);
  assign ins6_hit3 = wu6_valid && ins_valid && ins_meta.uses_rs3 && !ins_src3_ready &&
                     (ins_src3_tag == wu6_tag) && (ins_src3_gen == wu6_gen);

  assign ins1_2_hit1 = wu2_valid && ins1_valid && !ins1_src1_ready &&
                       (ins1_src1_tag == wu2_tag) && (ins1_src1_gen == wu2_gen);
  assign ins1_2_hit2 = wu2_valid && ins1_valid && !ins1_src2_ready &&
                       (ins1_src2_tag == wu2_tag) && (ins1_src2_gen == wu2_gen);
  assign ins1_2_hit3 = wu2_valid && ins1_valid && ins1_meta.uses_rs3 && !ins1_src3_ready &&
                       (ins1_src3_tag == wu2_tag) && (ins1_src3_gen == wu2_gen);

  assign ins1_4_hit1 = wu4_valid && ins1_valid && !ins1_src1_ready &&
                       (ins1_src1_tag == wu4_tag) && (ins1_src1_gen == wu4_gen);
  assign ins1_4_hit2 = wu4_valid && ins1_valid && !ins1_src2_ready &&
                       (ins1_src2_tag == wu4_tag) && (ins1_src2_gen == wu4_gen);
  assign ins1_4_hit3 = wu4_valid && ins1_valid && ins1_meta.uses_rs3 && !ins1_src3_ready &&
                       (ins1_src3_tag == wu4_tag) && (ins1_src3_gen == wu4_gen);

  assign ins1_5_hit1 = wu5_valid && ins1_valid && !ins1_src1_ready &&
                       (ins1_src1_tag == wu5_tag) && (ins1_src1_gen == wu5_gen);
  assign ins1_5_hit2 = wu5_valid && ins1_valid && !ins1_src2_ready &&
                       (ins1_src2_tag == wu5_tag) && (ins1_src2_gen == wu5_gen);
  assign ins1_5_hit3 = wu5_valid && ins1_valid && ins1_meta.uses_rs3 && !ins1_src3_ready &&
                       (ins1_src3_tag == wu5_tag) && (ins1_src3_gen == wu5_gen);

  assign ins1_6_hit1 = wu6_valid && ins1_valid && !ins1_src1_ready &&
                       (ins1_src1_tag == wu6_tag) && (ins1_src1_gen == wu6_gen);
  assign ins1_6_hit2 = wu6_valid && ins1_valid && !ins1_src2_ready &&
                       (ins1_src2_tag == wu6_tag) && (ins1_src2_gen == wu6_gen);
  assign ins1_6_hit3 = wu6_valid && ins1_valid && ins1_meta.uses_rs3 && !ins1_src3_ready &&
                       (ins1_src3_tag == wu6_tag) && (ins1_src3_gen == wu6_gen);

  assign ins_dup1  = wu_valid && ins_valid && ins_src1_ready &&
                     (ins_src1_tag == wu_tag) && (ins_src1_gen == wu_gen);
  assign ins_dup2  = wu_valid && ins_valid && ins_src2_ready &&
                     (ins_src2_tag == wu_tag) && (ins_src2_gen == wu_gen);
  assign ins_dup3  = wu_valid && ins_valid && ins_meta.uses_rs3 && ins_src3_ready &&
                     (ins_src3_tag == wu_tag) && (ins_src3_gen == wu_gen);
  assign ins1_dup1 = wu_valid && ins1_valid && ins1_src1_ready &&
                     (ins1_src1_tag == wu_tag) && (ins1_src1_gen == wu_gen);
  assign ins1_dup2 = wu_valid && ins1_valid && ins1_src2_ready &&
                     (ins1_src2_tag == wu_tag) && (ins1_src2_gen == wu_gen);
  assign ins1_dup3 = wu_valid && ins1_valid && ins1_meta.uses_rs3 && ins1_src3_ready &&
                     (ins1_src3_tag == wu_tag) && (ins1_src3_gen == wu_gen);

  // The entry this cycle's insert would create, with this cycle's broadcast
  // already applied. This is the same-cycle enqueue-and-wakeup path: an operand
  // produced in the same cycle the uop is dispatched is ready in that cycle.
  generate
    if (EXTRA_WU > 0) begin : g_extra_wu
      always_comb begin
        logic                 wv;
        logic [TAG_W-1:0]     wt;
        logic [TAG_GEN_W-1:0] wg;
        logic [XLEN-1:0]      wd;
        logic                 h1_v, h2_v, h3_v;
        wv   = 1'b0;
        wt   = '0;
        wg   = '0;
        wd   = '0;
        h1_v = 1'b0;
        h2_v = 1'b0;
        h3_v = 1'b0;
        for (int unsigned i = 0; i < DEPTH; i++) begin
          h1_v            = 1'b0;
          h2_v            = 1'b0;
          h3_v            = 1'b0;
          wux_any_hit1[i] = 1'b0;
          wux_any_hit2[i] = 1'b0;
          wux_any_hit3[i] = 1'b0;
          wux_val1[i]     = '0;
          wux_val2[i]     = '0;
          wux_val3[i]     = '0;
          for (int unsigned w = 0; w < EXTRA_WU; w++) begin
            wv = wux_valid[w];
            wt = wux_tag[w*TAG_W +: TAG_W];
            wg = wux_gen[w*TAG_GEN_W +: TAG_GEN_W];
            wd = wux_val[w*XLEN +: XLEN];
`ifdef MOSAIC_IQ_MUTANT_NO_GEN_CHECK
            if (!h1_v && wv && slot_valid[i] && !ent_s1_rdy[i] && (ent_s1_tag[i] == wt)) begin
              h1_v = 1'b1; wux_any_hit1[i] = 1'b1; wux_val1[i] = wd;
            end
            if (!h2_v && wv && slot_valid[i] && !ent_s2_rdy[i] && (ent_s2_tag[i] == wt)) begin
              h2_v = 1'b1; wux_any_hit2[i] = 1'b1; wux_val2[i] = wd;
            end
            if (!h3_v && wv && slot_valid[i] && ent_meta[i].uses_rs3 && !ent_s3_rdy[i] && (ent_s3_tag[i] == wt)) begin
              h3_v = 1'b1; wux_any_hit3[i] = 1'b1; wux_val3[i] = wd;
            end
`else
            if (!h1_v && wv && slot_valid[i] && !ent_s1_rdy[i] && (ent_s1_tag[i] == wt) && (ent_s1_gen[i] == wg)) begin
              h1_v = 1'b1; wux_any_hit1[i] = 1'b1; wux_val1[i] = wd;
            end
            if (!h2_v && wv && slot_valid[i] && !ent_s2_rdy[i] && (ent_s2_tag[i] == wt) && (ent_s2_gen[i] == wg)) begin
              h2_v = 1'b1; wux_any_hit2[i] = 1'b1; wux_val2[i] = wd;
            end
            if (!h3_v && wv && slot_valid[i] && ent_meta[i].uses_rs3 && !ent_s3_rdy[i] && (ent_s3_tag[i] == wt) && (ent_s3_gen[i] == wg)) begin
              h3_v = 1'b1; wux_any_hit3[i] = 1'b1; wux_val3[i] = wd;
            end
`endif
          end
        end
        h1_v          = 1'b0;
        h2_v          = 1'b0;
        h3_v          = 1'b0;
        insx_any_hit1 = 1'b0;
        insx_any_hit2 = 1'b0;
        insx_any_hit3 = 1'b0;
        insx_val1     = '0;
        insx_val2     = '0;
        insx_val3     = '0;
`ifndef MOSAIC_IQ_MUTANT_NO_SAME_CYCLE_WAKEUP
        for (int unsigned w = 0; w < EXTRA_WU; w++) begin
          wv = wux_valid[w];
          wt = wux_tag[w*TAG_W +: TAG_W];
          wg = wux_gen[w*TAG_GEN_W +: TAG_GEN_W];
          wd = wux_val[w*XLEN +: XLEN];
          if (!h1_v && wv && ins_valid && !ins_src1_ready && (ins_src1_tag == wt) && (ins_src1_gen == wg)) begin
            h1_v = 1'b1; insx_any_hit1 = 1'b1; insx_val1 = wd;
          end
          if (!h2_v && wv && ins_valid && !ins_src2_ready && (ins_src2_tag == wt) && (ins_src2_gen == wg)) begin
            h2_v = 1'b1; insx_any_hit2 = 1'b1; insx_val2 = wd;
          end
          if (!h3_v && wv && ins_valid && ins_meta.uses_rs3 && !ins_src3_ready && (ins_src3_tag == wt) && (ins_src3_gen == wg)) begin
            h3_v = 1'b1; insx_any_hit3 = 1'b1; insx_val3 = wd;
          end
        end
`endif
        h1_v           = 1'b0;
        h2_v           = 1'b0;
        h3_v           = 1'b0;
        ins1x_any_hit1 = 1'b0;
        ins1x_any_hit2 = 1'b0;
        ins1x_any_hit3 = 1'b0;
        ins1x_val1     = '0;
        ins1x_val2     = '0;
        ins1x_val3     = '0;
`ifndef MOSAIC_IQ_MUTANT_NO_SAME_CYCLE_WAKEUP
        for (int unsigned w = 0; w < EXTRA_WU; w++) begin
          wv = wux_valid[w];
          wt = wux_tag[w*TAG_W +: TAG_W];
          wg = wux_gen[w*TAG_GEN_W +: TAG_GEN_W];
          wd = wux_val[w*XLEN +: XLEN];
          if (!h1_v && wv && ins1_valid && !ins1_src1_ready && (ins1_src1_tag == wt) && (ins1_src1_gen == wg)) begin
            h1_v = 1'b1; ins1x_any_hit1 = 1'b1; ins1x_val1 = wd;
          end
          if (!h2_v && wv && ins1_valid && !ins1_src2_ready && (ins1_src2_tag == wt) && (ins1_src2_gen == wg)) begin
            h2_v = 1'b1; ins1x_any_hit2 = 1'b1; ins1x_val2 = wd;
          end
          if (!h3_v && wv && ins1_valid && ins1_meta.uses_rs3 && !ins1_src3_ready && (ins1_src3_tag == wt) && (ins1_src3_gen == wg)) begin
            h3_v = 1'b1; ins1x_any_hit3 = 1'b1; ins1x_val3 = wd;
          end
        end
`endif
      end
    end else begin : g_no_extra_wu
      assign wux_any_hit1   = '0;
      assign wux_any_hit2   = '0;
      assign wux_any_hit3   = '0;
      assign insx_any_hit1  = 1'b0;
      assign insx_any_hit2  = 1'b0;
      assign insx_any_hit3  = 1'b0;
      assign insx_val1      = '0;
      assign insx_val2      = '0;
      assign insx_val3      = '0;
      assign ins1x_any_hit1 = 1'b0;
      assign ins1x_any_hit2 = 1'b0;
      assign ins1x_any_hit3 = 1'b0;
      assign ins1x_val1     = '0;
      assign ins1x_val2     = '0;
      assign ins1x_val3     = '0;
      for (genvar i = 0; i < DEPTH; i++) begin : g_zero_wux
        assign wux_val1[i] = '0;
        assign wux_val2[i] = '0;
        assign wux_val3[i] = '0;
      end
    end
  endgenerate

  logic ins_ready_now, ins1_ready_now;
  assign ins_ready_now = ins_fire &&
                         (ins_src1_ready || ins_hit1 || ins2_hit1 || ins3_hit1 || ins4_hit1 || ins5_hit1 || ins6_hit1 || insx_any_hit1) &&
                         (ins_src2_ready || ins_hit2 || ins2_hit2 || ins3_hit2 || ins4_hit2 || ins5_hit2 || ins6_hit2 || insx_any_hit2) &&
                         (!ins_meta.uses_rs3 || ins_src3_ready || ins_hit3 || ins2_hit3 || ins3_hit3 || ins4_hit3 || ins5_hit3 || ins6_hit3 || insx_any_hit3);
  assign ins1_ready_now = ins1_fire &&
                          (ins1_src1_ready || ins1_hit1 || ins1_2_hit1 || ins1_3_hit1 || ins1_4_hit1 || ins1_5_hit1 || ins1_6_hit1 || ins1x_any_hit1) &&
                          (ins1_src2_ready || ins1_hit2 || ins1_2_hit2 || ins1_3_hit2 || ins1_4_hit2 || ins1_5_hit2 || ins1_6_hit2 || ins1x_any_hit2) &&
                          (!ins1_meta.uses_rs3 || ins1_src3_ready || ins1_hit3 || ins1_2_hit3 || ins1_3_hit3 || ins1_4_hit3 || ins1_5_hit3 || ins1_6_hit3 || ins1x_any_hit3);

  // Broadcast classification. Mutually exclusive and ordered, so a broadcast
  // that both advances one entry and duplicates another is counted once, as the
  // advance it is:
  //   matched  some not-ready source of a live entry -- or of the entry being
  //            offered this cycle -- took the value.
  //   dup      some ready source already holds this exact (tag, generation);
  //            the value is already there and is left alone.
  //   stale    nothing advanced, but a live entry names this tag with a
  //            different generation: a broadcast for a previous occupant.
  //   miss     nothing in the queue recognises the tag at all.
  logic wu_fire;
  logic wu_any_hit;
  logic wu_any_dup;
  logic wu_any_seen;

  assign wu_fire     = wu_valid && !rst;
  assign wu_any_hit  = (|wu_hit1) || (|wu_hit2) || (|wu_hit3) ||
                       (ins_fire && (ins_hit1 || ins_hit2 || ins_hit3)) ||
                       (ins1_fire && (ins1_hit1 || ins1_hit2 || ins1_hit3));
  assign wu_any_dup  = (|wu_dup1) || (|wu_dup2) || (|wu_dup3) ||
                       (ins_fire && (ins_dup1 || ins_dup2 || ins_dup3)) ||
                       (ins1_fire && (ins1_dup1 || ins1_dup2 || ins1_dup3));
  assign wu_any_seen = (|wu_tag_seen);

  // ------------------------------------------------------------------- kill
  // The reference is the *oldest* live uop of the named macro: "everything
  // younger than the squashed macro" is everything younger than its oldest uop,
  // and the macro's own younger uops are caught by the identity match. This
  // relies on in-order dispatch, which is what "younger" means; I-016 owns that
  // ordering and this port is the subtraction side of it.
  logic            kill_ref_found;
  logic [AGE_W-1:0] kill_ref_age;
  logic [DEPTH-1:0] kill_mask;

  always_comb begin
    kill_ref_found = 1'b0;
    kill_ref_age   = {AGE_W{1'b0}};
    for (int unsigned i = 0; i < DEPTH; i++) begin
      if (slot_valid[i] && UopIsMacro(ent_uop[i], kill_rob_index, kill_rob_gen) &&
          (!kill_ref_found || IsOlder(ent_age[i], kill_ref_age))) begin
        kill_ref_found = 1'b1;
        kill_ref_age   = ent_age[i];
      end
    end
  end

  always_comb begin
    for (int unsigned i = 0; i < DEPTH; i++) begin
      logic [ROB_INDEX_W-1:0] slot_ridx_v;
      logic                   pflush_hit_v;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [UOP_ID_W-1:0]    id_tmp_v;
      /* verilator lint_on UNUSEDSIGNAL */
      id_tmp_v     = ent_uop[i];
      slot_ridx_v  = id_tmp_v[UOP_ID_W-1 -: ROB_INDEX_W];
      pflush_hit_v = pflush_valid_i && (RobDistFromHead(slot_ridx_v, pflush_head_i) >= pflush_keep_i);
      kill_mask[i] = slot_valid[i] &&
                     (flush_all_i || pflush_hit_v ||
                      (kill_valid && kill_ref_found &&
                       (UopIsMacro(ent_uop[i], kill_rob_index, kill_rob_gen) ||
                        (kill_younger && IsOlder(kill_ref_age, ent_age[i])))));
    end
  end

  // -------------------------------------------------------------- selection
  // Readiness *this* cycle, i.e. after this cycle's broadcast.
  logic [DEPTH-1:0] entry_ready;
  always_comb begin
    for (int unsigned i = 0; i < DEPTH; i++) begin
      entry_ready[i] = slot_valid[i] &&
                       (ent_s1_rdy[i] || wu_hit1[i] || wu2_hit1[i] || wu3_hit1[i] ||
                        wu4_hit1[i] || wu5_hit1[i] || wu6_hit1[i] || wux_any_hit1[i]) &&
                       (ent_s2_rdy[i] || wu_hit2[i] || wu2_hit2[i] || wu3_hit2[i] ||
                        wu4_hit2[i] || wu5_hit2[i] || wu6_hit2[i] || wux_any_hit2[i]) &&
                       (!ent_meta[i].uses_rs3 || ent_s3_rdy[i] || wu_hit3[i] || wu2_hit3[i] ||
                        wu3_hit3[i] || wu4_hit3[i] || wu5_hit3[i] || wu6_hit3[i] || wux_any_hit3[i]);
    end
  end

  // A lane owns its stalled entry. Reserve all outstanding entries before
  // selecting new lanes, then reserve each new winner before scanning the next.
  // This excludes duplicates independently of neighbouring ready signals.
  logic [GRANTS-1:0] grant_from_ins;
  logic [GRANTS-1:0] grant_from_ins1;
  logic [IDX_W-1:0] grant_idx_arb [GRANTS];
  logic [IDX_W-1:0] grant_idx [GRANTS];
  logic [GRANTS-1:0] grant_fire;
  logic [GRANTS-1:0] grant_taken;
  logic [DEPTH-1:0] grant_present_mask;
  logic ins_present, ins1_present;
  logic ins_taken, ins1_taken;
  logic [IDX_W-1:0] alloc_slot1_eff;
  logic [DEPTH-1:0] grant_rm_mask;
  logic [CNT_W-1:0] grant_count;

  always_comb begin
    logic [DEPTH-1:0] reserved;
    logic insert_reserved, insert1_reserved;
    reserved = slot_granted;
    insert_reserved  = 1'b0;
    insert1_reserved = 1'b0;
    grant_valid      = '0;
    grant_from_ins   = '0;
    grant_from_ins1  = '0;
    for (int unsigned lane = 0; lane < GRANTS; lane++) begin
      logic found;
      logic [AGE_W-1:0] best_age;
      found = 1'b0;
      best_age = '0;
      grant_idx_arb[lane] = alloc_slot;
      if (pend_valid_q[lane]) begin
        grant_idx_arb[lane] = pend_idx_q[lane];
        grant_valid[lane] = !rst && !kill_mask[pend_idx_q[lane]];
      end else if (grant_enable[lane]) begin
        for (int unsigned i = 0; i < DEPTH; i++) begin
          if (entry_ready[i] && !reserved[i] && !kill_mask[i] &&
              ((lane == 0) || ((ent_meta[i].class_ == mosaic_uop_pkg::UOP_ALU) && (FUS_ALU_ANY_LANE || !ent_meta[i].fus_alu2))) &&
              (!found || IsOlder(ent_age[i], best_age))) begin
            found = 1'b1;
            best_age = ent_age[i];
            grant_idx_arb[lane] = IDX_W'(i);
          end
        end
        if (found) begin
          reserved[grant_idx_arb[lane]] = 1'b1;
          grant_valid[lane] = !rst;
        end else if (ins_ready_now && !insert_reserved &&
                     ((lane == 0) || ((ins_meta.class_ == mosaic_uop_pkg::UOP_ALU) && (FUS_ALU_ANY_LANE || !ins_meta.fus_alu2)))) begin
          grant_from_ins[lane] = 1'b1;
          insert_reserved = 1'b1;
          grant_valid[lane] = !rst;
        end else if (ins1_ready_now && !insert1_reserved &&
                     ((lane == 0) || ((ins1_meta.class_ == mosaic_uop_pkg::UOP_ALU) && (FUS_ALU_ANY_LANE || !ins1_meta.fus_alu2)))) begin
          grant_from_ins1[lane] = 1'b1;
          insert1_reserved = 1'b1;
          grant_valid[lane] = !rst;
        end
      end
`ifdef MOSAIC_IQ_MUTANT_UNSTABLE_GRANT
      if (lane == 0 && ins_ready_now) grant_from_ins[lane] = 1'b1;
`endif
    end
  end

  assign grant_fire = grant_valid & grant_ready;
`ifdef MOSAIC_IQ_MUTANT_DROP_ON_GRANT
  assign grant_taken = grant_fire | grant_valid;
`else
  assign grant_taken = grant_fire;
`endif

  always_comb begin
    grant_rm_mask = '0;
    grant_present_mask = '0;
    ins_present = 1'b0;
    ins1_present = 1'b0;
    ins_taken = 1'b0;
    ins1_taken = 1'b0;
    grant_count = '0;
    for (int unsigned lane = 0; lane < GRANTS; lane++) begin
      if (grant_valid[lane]) begin
        if (grant_from_ins[lane]) ins_present = 1'b1;
        else if (grant_from_ins1[lane]) ins1_present = 1'b1;
        else grant_present_mask[grant_idx_arb[lane]] = 1'b1;
      end
      if (grant_taken[lane]) begin
        grant_count = grant_count + CNT_W'(1);
        if (grant_from_ins[lane]) ins_taken = ins_fire;
        else if (grant_from_ins1[lane]) ins1_taken = ins1_fire;
        else grant_rm_mask[grant_idx_arb[lane]] = 1'b1;
      end
    end
  end

  assign alloc_slot1_eff = (ins_fire && !ins_taken) ? alloc_slot1 : alloc_slot;
  always_comb begin
    for (int unsigned lane = 0; lane < GRANTS; lane++) begin
      grant_idx[lane] = grant_from_ins1[lane] ? alloc_slot1_eff : grant_idx_arb[lane];
    end
  end

  // A resident entry leaves once. An entry that is both granted and killed in
  // the same cycle has left by the grant, so it is counted as granted; the
  // conservation identity below is exact because of that choice.
  logic [DEPTH-1:0] rm_mask;
  logic [DEPTH-1:0] kill_only_mask;
  always_comb begin
    kill_only_mask = kill_mask & ~grant_rm_mask;
    rm_mask        = grant_rm_mask | kill_mask;
  end

  logic [CNT_W-1:0] rm_count;
  assign rm_count = PopCount(rm_mask);

  // ---------------------------------------------------------------- the ages
  // The whole of the age machinery, and it is two rules:
  //
  //   1. A removal closes the hole it left. Every surviving entry steps down by
  //      one for each removed entry that was *older* than it, so the live ages
  //      are a contiguous window again and the window never grows.
  //   2. When the removed entry was the window's **base** -- its oldest live
  //      entry -- the survivors are *not* stepped down for it. They keep their
  //      ages, the window base slides up by one, and that slide is the only way
  //      the age counter ever wraps.
  //
  // Rule 2 is what a "just let `age_ctr` free-run" simplification gets wrong, and
  // the difference is not cosmetic: without the slide the age field never wraps
  // at all, so the modular comparison is never exercised and a width that is too
  // narrow passes every test that does not happen to build a full window. With
  // the slide, a queue that issues one entry per cycle walks its base right
  // around the modulus in 32 cycles and the narrow-modulus defect appears.
  //
  // `base_removed` is the base leaving; `rm_count` is every resident leaving.
  logic oldest_slot_found;
  logic [IDX_W-1:0] oldest_slot;
  logic base_removed;

  always_comb begin
    logic [AGE_W-1:0] best_age;
    oldest_slot_found = 1'b0;
    oldest_slot       = {IDX_W{1'b0}};
    best_age         = {AGE_W{1'b0}};
    for (int unsigned i = 0; i < DEPTH; i++) begin
      if (slot_valid[i] && (!oldest_slot_found || IsOlder(ent_age[i], best_age))) begin
        oldest_slot_found = 1'b1;
        oldest_slot       = IDX_W'(i);
        best_age          = ent_age[i];
      end
    end
  end

  assign base_removed = oldest_slot_found && rm_mask[oldest_slot];

  logic [AGE_W-1:0] ent_age_next [0:DEPTH-1];
  always_comb begin
    for (int unsigned i = 0; i < DEPTH; i++) begin
      logic [CNT_W-1:0] older_removed;
      older_removed = {CNT_W{1'b0}};
      for (int unsigned j = 0; j < DEPTH; j++) begin
        if (rm_mask[j] && IsOlder(ent_age[j], ent_age[i])) begin
          older_removed = older_removed + CNT_W'(1);
        end
      end
      // Rule 2: the base's own removal is not a hole below anybody, because
      // there is nobody below it. Subtracting it would drag the whole window
      // back down and pin the base forever.
`ifdef MOSAIC_IQ_MUTANT_NARROW_AGE
      // NEGATIVE CONTROL 1: the hole a removal leaves is NOT closed. The live ages
      // are no longer a contiguous window, so the distance between two long-lived
      // entries grows without bound and the modular comparison -- which is only
      // exact below half the modulus -- eventually orders them wrongly. This is
      // the failure the plan's modulus bound exists to prevent, injected as the
      // behaviour rather than as a width change, because a width change cannot be
      // expressed by a testbench with literal port widths and would fail at
      // elaboration for the wrong reason. The width form of the same defect is
      // caught by the `AGE_MOD_TOO_SMALL` elaboration guard, which is a build
      // error by design.
      ent_age_next[i] = ent_age[i] - AGE_W'(older_removed);
`else
      if (base_removed) older_removed = older_removed - CNT_W'(1);
      ent_age_next[i] = ent_age[i] - AGE_W'(older_removed);
`endif
    end
  end

  // The age an entry inserted this cycle takes: the top of the window *after*
  // this cycle's removals have closed their holes and after any base slide.
  // There is no combinational loop: the removal count and the base slide depend
  // on the resident selection, which never depends on the offered entry's age --
  // the offered entry is always the youngest and enters arbitration only after
  // the lane's remaining eligible residents have been selected.
  logic [AGE_W-1:0] ins_age, ins1_age;
  logic [AGE_W-1:0] age_ctr_next;
  // Whether the insertion path advances the allocator and takes an age.
  // Shipping: only a real insertion that became resident. The mutant also
  // advances on a *refused* insert -- `ins_valid` with `ins_ready` low, i.e. a
  // full queue -- which is exactly the "does a refused insert advance the
  // allocation pointer?" defect this work package set out to rule out. It is a
  // separate net so the defect is stated once and both update sites use it.
  logic ins_adv;
`ifdef MOSAIC_IQ_MUTANT_REFUSED_INSERT_ADVANCES
  assign ins_adv = (ins_fire && !ins_taken) || (ins_valid && !ins_ready);
`else
  assign ins_adv = (ins_fire && !ins_taken);
`endif
  assign ins_age      = age_ctr - AGE_W'(rm_count) + AGE_W'(base_removed);
  assign ins1_age     = ins_age + AGE_W'((ins_fire && !ins_taken) ? 1 : 0);
  assign age_ctr_next = ins_age + AGE_W'(ins_adv ? 1 : 0) + AGE_W'((ins1_fire && !ins1_taken) ? 1 : 0);

  // The slot whose metadata is presented. Shipping: the selected slot itself.
  // The mutant swaps in the adjacent slot's packet, so the metadata that leaves
  // with a grant -- and the metadata the observation port shows -- belongs to a
  // different uop. That is the defect `MOSAIC_IQ_MUTANT_META_SWAP` injects; the
  // width stays the type's, only the index moves.
  logic [IDX_W-1:0] obs_meta_idx;
`ifdef MOSAIC_IQ_MUTANT_META_SWAP
  assign obs_meta_idx = obs_index_s ^ IDX_W'(1);
`else
  assign obs_meta_idx = obs_index_s;
`endif

  // ---------------------------------------------------------- grant payload
  always_comb begin
    for (int unsigned lane = 0; lane < GRANTS; lane++) begin
      logic [IDX_W-1:0] meta_idx;
`ifdef MOSAIC_IQ_MUTANT_META_SWAP
      meta_idx = grant_idx_arb[lane] ^ IDX_W'(1);
`else
      meta_idx = grant_idx_arb[lane];
`endif
      if (grant_from_ins[lane]) begin
        grant_uop[lane] = ins_uop;
        grant_meta[lane] = ins_meta;
        grant_imm[lane] = ins_imm;
        grant_a[lane] = ins_hit1 ? wu_val : (ins3_hit1 ? wu3_val : (ins2_hit1 ? wu2_val
            : (ins4_hit1 ? wu4_val : (ins5_hit1 ? wu5_val : (ins6_hit1 ? wu6_val
            : (insx_any_hit1 ? insx_val1 : ins_src1_val))))));
        grant_b[lane] = ins_hit2 ? wu_val : (ins3_hit2 ? wu3_val : (ins2_hit2 ? wu2_val
            : (ins4_hit2 ? wu4_val : (ins5_hit2 ? wu5_val : (ins6_hit2 ? wu6_val
            : (insx_any_hit2 ? insx_val2 : ins_src2_val))))));
        grant_c[lane] = ins_meta.uses_rs3 ?
            (ins_hit3 ? wu_val : (ins3_hit3 ? wu3_val : (ins2_hit3 ? wu2_val
             : (ins4_hit3 ? wu4_val : (ins5_hit3 ? wu5_val : (ins6_hit3 ? wu6_val
             : (insx_any_hit3 ? insx_val3 : ins_src3_val))))))) : '0;
        grant_dst_tag[lane] = ins_dst_tag;
        grant_dst_gen[lane] = ins_dst_gen;
      end else if (grant_from_ins1[lane]) begin
        grant_uop[lane] = ins1_uop;
        grant_meta[lane] = ins1_meta;
        grant_imm[lane] = ins1_imm;
        grant_a[lane] = ins1_hit1 ? wu_val : (ins1_3_hit1 ? wu3_val : (ins1_2_hit1 ? wu2_val
            : (ins1_4_hit1 ? wu4_val : (ins1_5_hit1 ? wu5_val : (ins1_6_hit1 ? wu6_val
            : (ins1x_any_hit1 ? ins1x_val1 : ins1_src1_val))))));
        grant_b[lane] = ins1_hit2 ? wu_val : (ins1_3_hit2 ? wu3_val : (ins1_2_hit2 ? wu2_val
            : (ins1_4_hit2 ? wu4_val : (ins1_5_hit2 ? wu5_val : (ins1_6_hit2 ? wu6_val
            : (ins1x_any_hit2 ? ins1x_val2 : ins1_src2_val))))));
        grant_c[lane] = ins1_meta.uses_rs3 ?
            (ins1_hit3 ? wu_val : (ins1_3_hit3 ? wu3_val : (ins1_2_hit3 ? wu2_val
             : (ins1_4_hit3 ? wu4_val : (ins1_5_hit3 ? wu5_val : (ins1_6_hit3 ? wu6_val
             : (ins1x_any_hit3 ? ins1x_val3 : ins1_src3_val))))))) : '0;
        grant_dst_tag[lane] = ins1_dst_tag;
        grant_dst_gen[lane] = ins1_dst_gen;
      end else begin
        grant_uop[lane] = ent_uop[grant_idx_arb[lane]];
        grant_meta[lane] = ent_meta[meta_idx];
        grant_imm[lane] = ent_imm[grant_idx_arb[lane]];
        grant_a[lane] = wu_hit1[grant_idx_arb[lane]] ? wu_val
            : (wu3_hit1[grant_idx_arb[lane]] ? wu3_val
            : (wu2_hit1[grant_idx_arb[lane]] ? wu2_val
            : (wu4_hit1[grant_idx_arb[lane]] ? wu4_val
            : (wu5_hit1[grant_idx_arb[lane]] ? wu5_val
            : (wu6_hit1[grant_idx_arb[lane]] ? wu6_val
            : (wux_any_hit1[grant_idx_arb[lane]] ? wux_val1[grant_idx_arb[lane]] : ent_s1_val[grant_idx_arb[lane]]))))));
        grant_b[lane] = wu_hit2[grant_idx_arb[lane]] ? wu_val
            : (wu3_hit2[grant_idx_arb[lane]] ? wu3_val
            : (wu2_hit2[grant_idx_arb[lane]] ? wu2_val
            : (wu4_hit2[grant_idx_arb[lane]] ? wu4_val
            : (wu5_hit2[grant_idx_arb[lane]] ? wu5_val
            : (wu6_hit2[grant_idx_arb[lane]] ? wu6_val
            : (wux_any_hit2[grant_idx_arb[lane]] ? wux_val2[grant_idx_arb[lane]] : ent_s2_val[grant_idx_arb[lane]]))))));
        grant_c[lane] = ent_meta[grant_idx_arb[lane]].uses_rs3 ?
            (wu_hit3[grant_idx_arb[lane]] ? wu_val
             : (wu3_hit3[grant_idx_arb[lane]] ? wu3_val
             : (wu2_hit3[grant_idx_arb[lane]] ? wu2_val
             : (wu4_hit3[grant_idx_arb[lane]] ? wu4_val
             : (wu5_hit3[grant_idx_arb[lane]] ? wu5_val
             : (wu6_hit3[grant_idx_arb[lane]] ? wu6_val
             : (wux_any_hit3[grant_idx_arb[lane]] ? wux_val3[grant_idx_arb[lane]] : ent_s3_val[grant_idx_arb[lane]]))))))) : '0;
        grant_dst_tag[lane] = ent_dst_tag[grant_idx_arb[lane]];
        grant_dst_gen[lane] = ent_dst_gen[grant_idx_arb[lane]];
      end
    end
  end

  always_comb begin
    for (int unsigned lane = 0; lane < GRANTS; lane++) begin
      grant_index[lane] = grant_valid[lane] ? grant_idx[lane] : alloc_ptr;
    end
  end


  // -------------------------------------------------- duplicate destinations
  // Exactly-once ownership in hardware: no two live entries may name the same
  // destination (tag, generation). A second producer for a destination is
  // reported here, not merged into the first -- and the offered entry is
  // included, so a conflict with a uop being dispatched this cycle is reported
  // in the cycle it is created.
  logic dst_conflict;
  always_comb begin
    dst_conflict = 1'b0;
    for (int unsigned i = 0; i < DEPTH; i++) begin
      for (int unsigned j = 0; j < DEPTH; j++) begin
        if (slot_valid[i] && slot_valid[j] && (i != j) &&
            (ent_dst_tag[i] == ent_dst_tag[j]) &&
            (ent_dst_gen[i] == ent_dst_gen[j])) begin
          dst_conflict = 1'b1;
        end
      end
    end
    if (ins_fire) begin
      for (int unsigned i = 0; i < DEPTH; i++) begin
        if (slot_valid[i] && (ent_dst_tag[i] == ins_dst_tag) &&
            (ent_dst_gen[i] == ins_dst_gen)) begin
          dst_conflict = 1'b1;
        end
      end
    end
    if (ins1_fire) begin
      for (int unsigned i = 0; i < DEPTH; i++) begin
        if (slot_valid[i] && (ent_dst_tag[i] == ins1_dst_tag) &&
            (ent_dst_gen[i] == ins1_dst_gen)) begin
          dst_conflict = 1'b1;
        end
      end
      if (ins_fire && (ins_dst_tag == ins1_dst_tag) && (ins_dst_gen == ins1_dst_gen)) begin
        dst_conflict = 1'b1;
      end
    end
  end

`ifdef MOSAIC_IQ_MUTANT_NO_DST_CHECK
  // NEGATIVE CONTROL 6: the duplicate-destination detector is dead, so a second
  // producer for a live destination is neither reported nor prevented.
  // Written as a mask rather than a constant so the detector is still
  // elaborated: a constant would be dead code the linter is right to remove.
  assign o_dst_conflict = dst_conflict && 1'b0;
`else
  assign o_dst_conflict = dst_conflict;
`endif

  // ----------------------------------------------------------- observation
  assign obs_valid      = slot_valid[obs_index_s];
  assign obs_age        = ent_age[obs_index_s];
  assign obs_ready      = ent_s1_rdy[obs_index_s] && ent_s2_rdy[obs_index_s] &&
                          (!ent_meta[obs_index_s].uses_rs3 || ent_s3_rdy[obs_index_s]);
  assign obs_granted    = slot_granted[obs_index_s];
  assign obs_src1_tag   = ent_s1_tag[obs_index_s];
  assign obs_src1_gen   = ent_s1_gen[obs_index_s];
  assign obs_src2_tag   = ent_s2_tag[obs_index_s];
  assign obs_src2_gen   = ent_s2_gen[obs_index_s];
  assign obs_uop        = ent_uop[obs_index_s];
  assign obs_meta       = ent_meta[obs_meta_idx];
  assign obs_imm        = ent_imm[obs_index_s];
  assign obs_dst_tag    = ent_dst_tag[obs_index_s];
  assign obs_dst_gen    = ent_dst_gen[obs_index_s];
  assign obs_src1_ready = ent_s1_rdy[obs_index_s];
  assign obs_src2_ready = ent_s2_rdy[obs_index_s];
  assign obs_src1_val   = ent_s1_val[obs_index_s];
  assign obs_src2_val   = ent_s2_val[obs_index_s];
  assign obs_src3_tag   = ent_meta[obs_index_s].uses_rs3 ? ent_s3_tag[obs_index_s] : '0;
  assign obs_src3_gen   = ent_meta[obs_index_s].uses_rs3 ? ent_s3_gen[obs_index_s] : '0;
  assign obs_src3_ready = !ent_meta[obs_index_s].uses_rs3 || ent_s3_rdy[obs_index_s];
  assign obs_src3_val   = ent_meta[obs_index_s].uses_rs3 ? ent_s3_val[obs_index_s] : '0;

  // ------------------------------------------------------------- sequential
  always_ff @(posedge clk) begin
    if (rst) begin
      slot_valid    <= {DEPTH{1'b0}};
      slot_granted  <= {DEPTH{1'b0}};
      pend_valid_q <= '0;
      occ_cnt       <= {CNT_W{1'b0}};
      alloc_ptr     <= {IDX_W{1'b0}};
      age_ctr       <= {AGE_W{1'b0}};
      ins_total_q   <= 32'd0;
      grant_total_q <= 32'd0;
      kill_total_q  <= 32'd0;
      wu_total_q    <= 32'd0;
      wu_matched_q  <= 32'd0;
      wu_dup_q      <= 32'd0;
      wu_stale_q    <= 32'd0;
      wu_miss_q     <= 32'd0;
      wu2_matched_q <= 32'd0;
    end else begin
      for (int unsigned i = 0; i < DEPTH; i++) begin
        // The insert writes the whole entry; an existing entry only has its
        // broadcast-hit fields written. `alloc_slot` is a free slot and a live
        // slot is never free, so the two never both target slot i.
        if (ins_fire && !ins_taken && (alloc_slot == IDX_W'(i))) begin
          ent_uop[i]     <= ins_uop;
          ent_meta[i]    <= ins_meta;
          ent_imm[i]     <= ins_imm;
          ent_s1_tag[i]  <= ins_src1_tag;
          ent_s1_gen[i]  <= ins_src1_gen;
          ent_s2_tag[i]  <= ins_src2_tag;
          ent_s2_gen[i]  <= ins_src2_gen;
          ent_dst_tag[i] <= ins_dst_tag;
          ent_dst_gen[i] <= ins_dst_gen;
          // A broadcast aimed at the entry being inserted is applied to it, so
          // a value that arrives before the entry does is not lost.
          ent_s1_val[i]  <= ins_hit1 ? wu_val : (ins3_hit1 ? wu3_val : (ins2_hit1 ? wu2_val
              : (ins4_hit1 ? wu4_val : (ins5_hit1 ? wu5_val : (ins6_hit1 ? wu6_val
              : (insx_any_hit1 ? insx_val1 : ins_src1_val))))));
          ent_s2_val[i]  <= ins_hit2 ? wu_val : (ins3_hit2 ? wu3_val : (ins2_hit2 ? wu2_val
              : (ins4_hit2 ? wu4_val : (ins5_hit2 ? wu5_val : (ins6_hit2 ? wu6_val
              : (insx_any_hit2 ? insx_val2 : ins_src2_val))))));
          ent_s1_rdy[i]  <= ins_src1_ready || ins_hit1 || ins2_hit1 || ins3_hit1 ||
                            ins4_hit1 || ins5_hit1 || ins6_hit1 || insx_any_hit1;
          ent_s2_rdy[i]  <= ins_src2_ready || ins_hit2 || ins2_hit2 || ins3_hit2 ||
                            ins4_hit2 || ins5_hit2 || ins6_hit2 || insx_any_hit2;
          if (ins_meta.uses_rs3) begin
            ent_s3_tag[i] <= ins_src3_tag;
            ent_s3_gen[i] <= ins_src3_gen;
            ent_s3_val[i] <= ins_hit3 ? wu_val : (ins3_hit3 ? wu3_val : (ins2_hit3 ? wu2_val
                : (ins4_hit3 ? wu4_val : (ins5_hit3 ? wu5_val : (ins6_hit3 ? wu6_val
                : (insx_any_hit3 ? insx_val3 : ins_src3_val))))));
            ent_s3_rdy[i] <= ins_src3_ready || ins_hit3 || ins2_hit3 || ins3_hit3 ||
                             ins4_hit3 || ins5_hit3 || ins6_hit3 || insx_any_hit3;
          end
        end else if (ins1_fire && !ins1_taken && (alloc_slot1_eff == IDX_W'(i))) begin
          ent_uop[i]     <= ins1_uop;
          ent_meta[i]    <= ins1_meta;
          ent_imm[i]     <= ins1_imm;
          ent_s1_tag[i]  <= ins1_src1_tag;
          ent_s1_gen[i]  <= ins1_src1_gen;
          ent_s2_tag[i]  <= ins1_src2_tag;
          ent_s2_gen[i]  <= ins1_src2_gen;
          ent_dst_tag[i] <= ins1_dst_tag;
          ent_dst_gen[i] <= ins1_dst_gen;
          ent_s1_val[i]  <= ins1_hit1 ? wu_val : (ins1_3_hit1 ? wu3_val : (ins1_2_hit1 ? wu2_val
              : (ins1_4_hit1 ? wu4_val : (ins1_5_hit1 ? wu5_val : (ins1_6_hit1 ? wu6_val
              : (ins1x_any_hit1 ? ins1x_val1 : ins1_src1_val))))));
          ent_s2_val[i]  <= ins1_hit2 ? wu_val : (ins1_3_hit2 ? wu3_val : (ins1_2_hit2 ? wu2_val
              : (ins1_4_hit2 ? wu4_val : (ins1_5_hit2 ? wu5_val : (ins1_6_hit2 ? wu6_val
              : (ins1x_any_hit2 ? ins1x_val2 : ins1_src2_val))))));
          ent_s1_rdy[i]  <= ins1_src1_ready || ins1_hit1 || ins1_2_hit1 || ins1_3_hit1 ||
                            ins1_4_hit1 || ins1_5_hit1 || ins1_6_hit1 || ins1x_any_hit1;
          ent_s2_rdy[i]  <= ins1_src2_ready || ins1_hit2 || ins1_2_hit2 || ins1_3_hit2 ||
                            ins1_4_hit2 || ins1_5_hit2 || ins1_6_hit2 || ins1x_any_hit2;
          if (ins1_meta.uses_rs3) begin
            ent_s3_tag[i] <= ins1_src3_tag;
            ent_s3_gen[i] <= ins1_src3_gen;
            ent_s3_val[i] <= ins1_hit3 ? wu_val : (ins1_3_hit3 ? wu3_val : (ins1_2_hit3 ? wu2_val
                : (ins1_4_hit3 ? wu4_val : (ins1_5_hit3 ? wu5_val : (ins1_6_hit3 ? wu6_val
                : (ins1x_any_hit3 ? ins1x_val3 : ins1_src3_val))))));
            ent_s3_rdy[i] <= ins1_src3_ready || ins1_hit3 || ins1_2_hit3 || ins1_3_hit3 ||
                             ins1_4_hit3 || ins1_5_hit3 || ins1_6_hit3 || ins1x_any_hit3;
          end
        end else begin
          // A broadcast aimed at a resident entry. A hit is only ever raised
          // from not-ready, so the stored value of a satisfied operand cannot be
          // overwritten by a duplicate producer.
          if (wu_hit1[i]) begin
            ent_s1_val[i] <= wu_val;
            ent_s1_rdy[i] <= 1'b1;
          end else if (wu3_hit1[i]) begin
            ent_s1_val[i] <= wu3_val;
            ent_s1_rdy[i] <= 1'b1;
          end else if (wu2_hit1[i]) begin
            ent_s1_val[i] <= wu2_val;
            ent_s1_rdy[i] <= 1'b1;
          end else if (wu4_hit1[i]) begin
            ent_s1_val[i] <= wu4_val;
            ent_s1_rdy[i] <= 1'b1;
          end else if (wu5_hit1[i]) begin
            ent_s1_val[i] <= wu5_val;
            ent_s1_rdy[i] <= 1'b1;
          end else if (wu6_hit1[i]) begin
            ent_s1_val[i] <= wu6_val;
            ent_s1_rdy[i] <= 1'b1;
          end else if (wux_any_hit1[i]) begin
            ent_s1_val[i] <= wux_val1[i];
            ent_s1_rdy[i] <= 1'b1;
          end
          if (wu_hit2[i]) begin
            ent_s2_val[i] <= wu_val;
            ent_s2_rdy[i] <= 1'b1;
          end else if (wu3_hit2[i]) begin
            ent_s2_val[i] <= wu3_val;
            ent_s2_rdy[i] <= 1'b1;
          end else if (wu2_hit2[i]) begin
            ent_s2_val[i] <= wu2_val;
            ent_s2_rdy[i] <= 1'b1;
          end else if (wu4_hit2[i]) begin
            ent_s2_val[i] <= wu4_val;
            ent_s2_rdy[i] <= 1'b1;
          end else if (wu5_hit2[i]) begin
            ent_s2_val[i] <= wu5_val;
            ent_s2_rdy[i] <= 1'b1;
          end else if (wu6_hit2[i]) begin
            ent_s2_val[i] <= wu6_val;
            ent_s2_rdy[i] <= 1'b1;
          end else if (wux_any_hit2[i]) begin
            ent_s2_val[i] <= wux_val2[i];
            ent_s2_rdy[i] <= 1'b1;
          end
          if (wu_hit3[i]) begin
            ent_s3_val[i] <= wu_val;
            ent_s3_rdy[i] <= 1'b1;
          end else if (wu3_hit3[i]) begin
            ent_s3_val[i] <= wu3_val;
            ent_s3_rdy[i] <= 1'b1;
          end else if (wu2_hit3[i]) begin
            ent_s3_val[i] <= wu2_val;
            ent_s3_rdy[i] <= 1'b1;
          end else if (wu4_hit3[i]) begin
            ent_s3_val[i] <= wu4_val;
            ent_s3_rdy[i] <= 1'b1;
          end else if (wu5_hit3[i]) begin
            ent_s3_val[i] <= wu5_val;
            ent_s3_rdy[i] <= 1'b1;
          end else if (wu6_hit3[i]) begin
            ent_s3_val[i] <= wu6_val;
            ent_s3_rdy[i] <= 1'b1;
          end else if (wux_any_hit3[i]) begin
            ent_s3_val[i] <= wux_val3[i];
            ent_s3_rdy[i] <= 1'b1;
          end
        end

        // Age. An insertion lands at the top of the renumbered window; every
        // other slot is pulled down by the number of removals older than it.
        // The two cannot both target this slot: `alloc_slot` is free and
        // `rm_mask` only ever has bits for live slots.
        if (ins_fire && !ins_taken && (alloc_slot == IDX_W'(i))) begin
          ent_age[i] <= ins_age;
        end else if (ins1_fire && !ins1_taken && (alloc_slot1_eff == IDX_W'(i))) begin
          ent_age[i] <= ins1_age;
        end else begin
          ent_age[i] <= ent_age_next[i];
        end

        if (rm_mask[i]) begin
          slot_valid[i]   <= 1'b0;
          slot_granted[i] <= 1'b0;
        end else if (ins_fire && !ins_taken && (alloc_slot == IDX_W'(i))) begin
          slot_valid[i] <= 1'b1;
          // Presented in the cycle it was created and not accepted: it becomes
          // the outstanding grant from here on.
          slot_granted[i] <= ins_present;
        end else if (ins1_fire && !ins1_taken && (alloc_slot1_eff == IDX_W'(i))) begin
          slot_valid[i]   <= 1'b1;
          slot_granted[i] <= ins1_present;
        end else if (grant_present_mask[i]) begin
          slot_granted[i] <= 1'b1;
        end
      end
      for (int unsigned lane = 0; lane < GRANTS; lane++) begin
        if (pend_valid_q[lane] && kill_mask[pend_idx_q[lane]]) begin
          pend_valid_q[lane] <= 1'b0;
        end else if (grant_valid[lane]) begin
          pend_valid_q[lane] <= !grant_taken[lane];
          pend_idx_q[lane] <= grant_idx[lane];
        end
      end

      // Occupancy: an insertion that is granted straight out of the insert port
      // never becomes resident, so it neither adds nor removes.
      occ_cnt <= occ_cnt + CNT_W'(ins_fire && !ins_taken) + CNT_W'(ins1_fire && !ins1_taken) - rm_count;

      // `ins_adv`, not `ins_fire && !ins_taken`: see the declaration above. In
      // the shipping build the two are the same expression, so this is the one
      // place the mutant's defect reaches the allocation pointer.
      if (ins1_fire && !ins1_taken) begin
        alloc_ptr <= (alloc_slot1_eff == IDX_W'(DEPTH - 1)) ? {IDX_W{1'b0}}
                                                             : (alloc_slot1_eff + IDX_W'(1));
      end else if (ins_adv) begin
        alloc_ptr <= (alloc_slot == IDX_W'(DEPTH - 1)) ? {IDX_W{1'b0}}
                                                        : (alloc_slot + IDX_W'(1));
      end
      age_ctr <= age_ctr_next;

      if (ins_fire || ins1_fire) ins_total_q <= ins_total_q + 32'(ins_fire) + 32'(ins1_fire);
      if (grant_count != '0) grant_total_q <= grant_total_q + 32'(grant_count);
      if (kill_only_mask != {DEPTH{1'b0}}) begin
        kill_total_q <= kill_total_q + 32'(PopCount(kill_only_mask));
      end
      // The earlier port's own tally. It is separate from `wu_fire` so the
      // durable broadcast's counters keep counting exactly the durable
      // broadcast; this one counts the operands the local bypass resolved.
      if (wu2_valid && !rst &&
          ((|wu2_hit1) || (|wu2_hit2) || (|wu2_hit3) ||
           (ins_fire && (ins2_hit1 || ins2_hit2 || ins2_hit3)) ||
           (ins1_fire && (ins1_2_hit1 || ins1_2_hit2 || ins1_2_hit3)))) begin
        wu2_matched_q <= wu2_matched_q + 32'd1;
      end
      if (wu_fire) begin
        wu_total_q <= wu_total_q + 32'd1;
        if (wu_any_hit) begin
          wu_matched_q <= wu_matched_q + 32'd1;
        end else if (wu_any_dup) begin
          wu_dup_q <= wu_dup_q + 32'd1;
        end else if (wu_any_seen) begin
          wu_stale_q <= wu_stale_q + 32'd1;
        end else begin
          wu_miss_q <= wu_miss_q + 32'd1;
        end
      end
    end
  end

endmodule : mosaic_iq

`resetall
`default_nettype wire
