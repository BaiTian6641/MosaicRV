// ============================================================================
// mosaic_predictor -- work package I-021.
//
// A bimodal direction predictor, a branch target buffer and a return-address
// stack, sized entirely from the generated configuration package. Nothing here
// has a hardcoded depth: `MOSAIC_BPU_ENTRIES` / `MOSAIC_BTB_ENTRIES` /
// `MOSAIC_RAS_ENTRIES` are the geometry file's values, so changing
// config/geometry/<profile>.json changes the hardware and the test's shadow
// model together, and there is no second copy to drift.
//
// ------------------------------------------------ what is advisory, and what
// ------------------------------------------------ makes the core correct
//
// This module has **no architectural state**. Every output is a *hint* to the
// fetch unit, and every hint is re-derived from execution:
//
//   pred_taken      advisory direction. Wrong => a mispredict, recovered.
//   pred_target     advisory next PC. Wrong => a mispredict, recovered.
//   pred_redirect   advisory "take the predicted target now".
//   pred_btb_hit    advisory: the BTB supplied pred_target.
//   pred_btb_miss   **report**: the query needed a target and none was
//                   available, so pred_target is the sequential pc + 4 and
//                   fetch must not treat it as a prediction. This is the one
//                   output a fetch unit cannot reconstruct on its own: it must
//                   be told, because "I have no target" and "my target is the
//                   fall-through address" are otherwise the same 64-bit value.
//   pred_ras_valid      pred_target came from the RAS.
//   pred_ras_underflow  a return was predicted with an empty RAS. Reported, not
//                   silently answered with a garbage address.
//   ras_overflow    a resolved call arrived with the RAS already full; the push
//                   was dropped. Reported.
//   ras_underflow   a resolved return arrived with the RAS empty; the pop was
//                   dropped. Reported.
//
// A wrong prediction therefore cannot change architectural behaviour: the
// resolved target comes from mosaic_branch_target at execute and the resolved
// outcome from mosaic_branch_cmp, and `upd_mispredict` tells the core the
// guess was wrong so it can squash and refetch. What the predictor must never
// do is be *silently* wrong, which is why every miss, every RAS anomaly and
// every mispredict is an output rather than an internal detail.
//
// ---------------------------------------------------------- timing contract
//
// Two independent ports, both sampled on the rising edge of `clk`:
//
//   * The query port (q_*) is **combinational**. A PC presented in cycle N
//     produces pred_* in cycle N. It reads the bimodal counter, the BTB entry
//     and the RAS top directly; there is no read latency and nothing to stall.
//     Fetch presents the PC it is fetching and redirects on the same cycle.
//   * The update port (upd_*) is a single-entry, at-most-one-event-per-cycle
//     resolve interface. `upd_valid` with any of the class bits set is one
//     resolved control transfer, applied at the edge ending that cycle. Two
//     updates in one cycle is not a supported event; the core serialises them.
//     This is a deliberate simplicity, not an oversight: I-021 is the first
//     predictor, and a multi-entry update port would be untested width.
//
// `rst` is synchronous and active high. It clears the valid bits and the RAS
// pointers. It does **not** clear any array contents: the bimodal counters,
// the BTB tags and targets and the RAS stack memory are data, and validity is
// tracked outside them in explicit valid-bit vectors. That is the rule
// mosaic_ram.sv documents, and it is what keeps these structures inferable as
// RAM rather than DEPTH*WIDTH flip-flops with a reset.
//
// Because reset is synchronous, the outputs still show the pre-reset state
// during the reset cycle itself and are clean from the first cycle after the
// reset edge.
//
// ------------------------------------------------------- index truncation
//
// The index of any structure is the PC's bits [IDX_W:1]. Bit 0 is dropped
// because every instruction address is 4-byte aligned and bit 0 is therefore
// always zero, so including it would halve the table for nothing.
//
// IDX_W is `$clog2(DEPTH)`, which for a DEPTH that is **not** a power of two
// means the index can name entries that do not exist. That decision is made
// explicitly rather than left implicit:
//
//   * An index >= DEPTH is treated as a guaranteed **miss**: the BTB never
//     returns a target for it, and the direction table never trains it.
//   * An update landing on such an index is **dropped**, not wrapped. Wrapping
//     would alias one PC's tag onto a different PC's entry and manufacture a
//     false hit, which is the one outcome a predictor must never produce.
//   * The consequence is a loss of coverage, never a loss of correctness: with
//     DEPTH=3 a whole quarter of the address space can never be allocated.
//     Those PCs take the sequential path and are reported as misses every
//     time, which costs fetch bandwidth and nothing else, because a prediction
//     is advisory and a miss is reported.
//
// For a power-of-two DEPTH -- every profile in config/geometry/ today -- the
// range check folds to a constant and costs nothing.
//
// -------------------------------------------------------------- RAS policy
//
// The RAS is updated on **resolve**, not on prediction, and read on prediction.
// The consequence is that the RAS lags the fetch stream by the resolve latency
// and therefore never holds speculative state of its own. The checkpoint and
// flush ports exist for the one case that still needs them: a control transfer
// that resolved speculatively and was later squashed by an older mispredict.
//
//   * `ckpt_valid` saves the pre-edge stack pointer into `ras_ckpt`.
//   * `flush` restores the stack pointer from `ras_ckpt` and discards any
//     update offered in the same cycle.
//
// The caller must assert `ckpt_valid` in the cycle of the resolve whose RAS
// effect it may later need to undo, and `flush` when that resolve turns out to
// have been squashed. It must **not** assert `flush` for a transfer it has
// already committed, because the RAS update of a committed call is real and
// undoing it would lose a return address. That ordering is the core's
// responsibility (I-018 recovery); it is stated here because the RAS is
// useless without it.
//
// Defined edge cases, both reported and both tested:
//
//   * **Push with a full stack** (ras_sp == RAS_ENTRIES): the push is dropped
//     and `ras_overflow` pulses. The stack saturates. It does not wrap, does
//     not overwrite an older entry, and does not move the pointer, because all
//     three of those turn a lost push into a *plausible wrong address*, and a
//     plausible wrong address is what a return-address stack must never emit.
//     The oldest RAS_ENTRIES entries survive; the newest is lost.
//   * **Pop with an empty stack** (ras_sp == 0): the pop is dropped,
//     `ras_underflow` pulses, the pointer stays at 0, and the target comes
//     from the BTB instead. The stack never underflows past zero and never
//     reads a stale entry.
//
// ------------------------------------------------------------- mispredicts
//
// The direction counter trains on every resolved conditional branch, taken or
// not, so a branch that changes behaviour is followed rather than frozen. The
// BTB is rewritten from the resolved target on every resolving transfer,
// including an indirect jump whose target changes between executions -- the
// resolved value is always authoritative, so a return or indirect jump that
// goes somewhere new is self-correcting on its next resolve.
//
// Mispredict-driven reallocation (giving a hard-to-predict branch a second
// entry on repeated mispredicts) is **not** implemented. The card makes it
// optional and it would need an eviction policy that nothing in I-021 can
// currently justify. Every entry here is allocated by the same rule, so the
// miss behaviour the aliasing test measures is not polluted by a second
// allocation path.
//
// ------------------------------------------------------------------ mutants
//
// -DMOSAIC_PREDICTOR_MUTANT_<n> injects one defect to prove the case can fail.
// The shipping build defines none of them; the table with real output is in
// results/reports/I-021-predictor.md.
// ============================================================================

`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
// The generated header declares one localparam per configuration knob for the
// whole project. This module names three of them; the rest belong to other
// modules and are unused *here* by construction, not by omission.
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */

module mosaic_predictor #(
    // Depth overrides exist so a test can exercise a non-power-of-two depth;
    // the defaults are the generated geometry and the shipping build uses them.
    parameter int unsigned XLEN        = mosaic_cfg_pkg::MOSAIC_XLEN,
    parameter int unsigned BPU_ENTRIES = mosaic_cfg_pkg::MOSAIC_BPU_ENTRIES,
    parameter int unsigned BTB_ENTRIES = mosaic_cfg_pkg::MOSAIC_BTB_ENTRIES,
    parameter int unsigned RAS_ENTRIES = mosaic_cfg_pkg::MOSAIC_RAS_ENTRIES,
    parameter bit          ENABLE_TAGE = 1'b0,
    parameter bit          WIDE_PRED   = 1'b0,
    parameter bit          MCU_PRED    = 1'b0
) (
    input  logic                     clk,
    input  logic                     rst,

    // ------------------------------------------------------------ query port
    // Combinational: the PC presented now yields pred_* now.
    input  logic [XLEN-1:0]          q_pc,
    input  logic                     q_valid,       // a prediction is wanted
    input  logic                     q_is_branch,   // conditional: direction matters
    input  logic                     q_is_jump,     // unconditional: target matters
    input  logic                     q_is_return,   // indirect jump via the link register

    // ---------------------------------------------------------- update port
    // One resolved control transfer per cycle, applied at the rising edge.
    input  logic                     upd_valid,
    input  logic [XLEN-1:0]          upd_pc,
    input  logic                     upd_is_branch,
    input  logic                     upd_is_jump,     // includes returns
    input  logic                     upd_is_call,     // writes x1 or x5
    input  logic                     upd_is_return,
    input  logic                     upd_taken,
    input  logic [XLEN-1:0]          upd_target,
    input  logic                     upd_has_link = 1'b0,
    input  logic [XLEN-1:0]          upd_link_pc  = {XLEN{1'b0}},

    // ------------------------------------------------- RAS recovery control
    input  logic                     ckpt_valid,   // save the pre-edge RAS pointer
    input  logic                     flush,         // restore it; drops this cycle's update

    // --------------------------------------------------- TAGE-L-SC + GHR/PHR + iBTB
    input  logic                     spec_br_valid_i = 1'b0,
    input  logic                     spec_br_taken_i = 1'b0,
    input  logic                     ghr_recover_i   = 1'b0,
    input  logic [11:0]              upd_ghr_i       = 12'd0,
    input  logic                     upd_mispred_i   = 1'b0,
    input  logic [31:0]              upd_ghr32_i     = 32'd0,
    input  logic                     use_ghr32_i     = 1'b0,
    input  logic                     q_is_indir_i    = 1'b0,
    input  logic                     upd_is_indir_i  = 1'b0,
    input  logic [63:0]              upd_ghr64_i     = 64'd0,
    input  logic                     use_ghr64_i     = 1'b0,
    input  logic [15:0]              upd_phr16_i     = 16'd0,
    input  logic                     q2_valid_i      = 1'b0,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [XLEN-1:0]          q2_pc_i         = {XLEN{1'b0}},
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic                     q2_br1_taken_i  = 1'b0,
    input  logic                     spec_br2_valid_i = 1'b0,
    input  logic                     spec_br2_taken_i = 1'b0,
    input  logic [63:0]              upd_ghr_hi_i     = 64'd0,
    input  logic                     upd_skip_lp_i    = 1'b0,
    input  logic                     upd_lp_only_i    = 1'b0,

    // ------------------------------------------------------- query outputs
    output logic                     pred_taken,
    output logic [XLEN-1:0]          pred_target,
    output logic                     pred_redirect,
    output logic                     pred_btb_hit,
    output logic                     pred_btb_miss,
    output logic                     pred_ras_valid,
    output logic                     pred_ras_underflow,
    output logic                     pred_bpu_valid,

    // ------------------------------------------------------ update outputs
    output logic                     ras_overflow,
    output logic                     ras_underflow,
    output logic [11:0]              o_spec_ghr,
    output logic [31:0]              o_spec_ghr32,
    output logic [63:0]              o_spec_ghr64,
    output logic [63:0]              o_spec_ghr_hi,
    output logic [15:0]              o_spec_phr16,
    output logic                     q2_pred_taken_o,
    output logic                     q2_pred_valid_o
);

  // --------------------------------------------------------------- geometry
  // $clog2 of 1 is 0, which would produce a zero-width part select; the guard
  // forces one bit so a one-entry structure never relies on a degenerate
  // width. Same convention as mosaic_fifo's PtrW.
  localparam int unsigned BPU_IDX_W = (BPU_ENTRIES <= 1) ? 1 : $clog2(BPU_ENTRIES);
  localparam int unsigned BTB_IDX_W = (BTB_ENTRIES <= 1) ? 1 : $clog2(BTB_ENTRIES);
  // The stack pointer must represent DEPTH itself ("full"), not just 0..DEPTH-1.
  localparam int unsigned RAS_SP_W  = $clog2(RAS_ENTRIES + 1);
  // The RAS data array is addressed by an entry number in 0..RAS_ENTRIES-1,
  // which is one bit narrower than the pointer that also has to say "full".
  localparam int unsigned RAS_IDX_W = (RAS_ENTRIES <= 1) ? 1 : $clog2(RAS_ENTRIES);

  localparam logic [1:0] KIND_BRANCH = 2'd1;   // conditional: BTB holds its target
  localparam logic [1:0] KIND_JUMP   = 2'd2;   // unconditional / indirect

  // ------------------------------------------------------------------ state
  // Data arrays: no reset, no initial value. See "reset contract" in the header.
  logic [1:0]        bpu_ctr    [BPU_ENTRIES];  // 2-bit saturating, msb = taken
  logic [XLEN-1:0]   btb_tag    [BTB_ENTRIES];
  logic [XLEN-1:0]   btb_target [BTB_ENTRIES];
  logic [1:0]        btb_kind   [BTB_ENTRIES];
  logic [XLEN-1:0]   ras_mem    [RAS_ENTRIES];

  // Control state: this is what reset is allowed to touch, and it is the only
  // thing it touches. One bit per entry rather than a cleared array, per the
  // mosaic_ram.sv rule.
  logic [BPU_ENTRIES-1:0] bpu_valid;
  logic [BTB_ENTRIES-1:0] btb_valid;

  logic [RAS_SP_W-1:0] ras_sp;      // speculative top, 0..RAS_ENTRIES
  logic [RAS_SP_W-1:0] ras_ckpt;    // recovery point, written by ckpt_valid

  // ------------------------------------------------------- query index decode
  // Bits [IDX_W:1]; bit 0 is always zero for an instruction address.
  logic [BPU_IDX_W-1:0] q_bpu_idx;
  logic [BTB_IDX_W-1:0] q_btb_idx;

  assign q_bpu_idx = q_pc[BPU_IDX_W:1];
  assign q_btb_idx = q_pc[BTB_IDX_W:1];

  // The non-power-of-two policy from the header: an index past the end of the
  // array is never allocated and never hits.
  //
  // The comparison is elaborated only when the depth actually truncates. For a
  // power-of-two depth the range check would be a tautology, and emitting a
  // comparison Verilator can prove constant is exactly the dead logic -Wall
  // exists to report, so that arm assigns a literal instead.
  logic q_bpu_idx_ok;
  logic q_btb_idx_ok;

  generate
    if ((BPU_ENTRIES == (1 << BPU_IDX_W)) && (BTB_ENTRIES == (1 << BTB_IDX_W))) begin : g_idx_never_truncates
      assign q_bpu_idx_ok = 1'b1;
      assign q_btb_idx_ok = 1'b1;
    end else begin : g_idx_may_truncate
      assign q_bpu_idx_ok = (q_bpu_idx < BPU_IDX_W'(BPU_ENTRIES));
      assign q_btb_idx_ok = (q_btb_idx < BTB_IDX_W'(BTB_ENTRIES));
    end
  endgenerate

  // ------------------------------------------------------ update index decode
  logic [BPU_IDX_W-1:0] u_bpu_idx;
  logic [BTB_IDX_W-1:0] u_btb_idx;

  assign u_bpu_idx = upd_pc[BPU_IDX_W:1];
  assign u_btb_idx = upd_pc[BTB_IDX_W:1];


  logic u_bpu_idx_ok;
  logic u_btb_idx_ok;

  // Same elaboration guard on the update side: an update whose index is past
  // the end of the array is dropped rather than wrapped.
  generate
    if ((BPU_ENTRIES == (1 << BPU_IDX_W)) && (BTB_ENTRIES == (1 << BTB_IDX_W))) begin : g_u_idx_never_truncates
      assign u_bpu_idx_ok = 1'b1;
      assign u_btb_idx_ok = 1'b1;
    end else begin : g_u_idx_may_truncate
      assign u_bpu_idx_ok = (u_bpu_idx < BPU_IDX_W'(BPU_ENTRIES));
      assign u_btb_idx_ok = (u_btb_idx < BTB_IDX_W'(BTB_ENTRIES));
    end
  endgenerate

  // ------------------------------------------------------------- BTB lookup
  // The kind is stored so a call's target can never be served for a
  // conditional branch at the same index, and vice versa. Without it, two PCs
  // that alias are distinguished only by tag, and a tag collision would hand
  // fetch a target of the wrong class.
  logic [1:0] q_kind;
  assign q_kind = q_is_branch ? KIND_BRANCH : KIND_JUMP;

  logic btb_tag_ok;
  logic btb_kind_ok;
  logic btb_hit;

  always_comb begin
    btb_tag_ok  = (btb_tag[q_btb_idx]  == q_pc);
    btb_kind_ok = (btb_kind[q_btb_idx] == q_kind);
`ifdef MOSAIC_PREDICTOR_MUTANT_NO_BTB_TAG
    // NEGATIVE CONTROL 1: the tag comparison is removed, so an index hit is
    // taken as a hit regardless of which PC is in the entry. Two branches that
    // collide in the index then share one target, and the second one is wrong
    // with no miss reported.
    btb_hit = btb_valid[q_btb_idx];
`else
    btb_hit = btb_valid[q_btb_idx] ? (btb_tag_ok && btb_kind_ok) : 1'b0;
`endif
    // An index past the end of the array is a miss whatever the entry holds.
    btb_hit = btb_hit && q_btb_idx_ok;
  end

  // ------------------------------------------------------ direction lookup
  // A 2-bit saturating counter, weakly taken when the msb is set. An entry with
  // no valid bit is not taken: an untrained table must never hand out an
  // optimistic guess, or the first fetch of every cold branch pays for it.
  logic bpu_entry_taken;
  logic tage_dir_valid;
  logic tage_dir_taken;
  logic tage2_dir_valid;
  logic tage2_dir_taken;
  logic [BPU_IDX_W-1:0] q2_bpu_idx;
  logic q2_bpu_idx_ok, q2_bpu_valid_c, q2_bpu_taken_c;
  logic tage_btb_w0_sel;
  logic btb_w1_hit_w;
  logic [XLEN-1:0] btb_w1_target_w;
  logic ibtb_hit_w;
  logic [XLEN-1:0] ibtb_target_w;
  logic dir_taken;

  assign q2_bpu_idx = q2_pc_i[BPU_IDX_W:1];
  generate
    if (BPU_ENTRIES == (1 << BPU_IDX_W)) begin : g_q2_idx_never_truncates
      assign q2_bpu_idx_ok = 1'b1;
    end else begin : g_q2_idx_may_truncate
      assign q2_bpu_idx_ok = (q2_bpu_idx < BPU_IDX_W'(BPU_ENTRIES));
    end
  endgenerate
  assign q2_bpu_valid_c = q2_valid_i && q2_bpu_idx_ok && bpu_valid[q2_bpu_idx];
  assign q2_bpu_taken_c = q2_bpu_valid_c ? bpu_ctr[q2_bpu_idx][1] : 1'b0;

  always_comb begin
    bpu_entry_taken = (bpu_valid[q_bpu_idx] && q_bpu_idx_ok)
                    ? bpu_ctr[q_bpu_idx][1]
                    : 1'b0;
  end
  assign dir_taken = ENABLE_TAGE ? (tage_dir_valid ? tage_dir_taken : bpu_entry_taken)
                                 : bpu_entry_taken;
  assign q2_pred_valid_o = q2_valid_i && (q2_bpu_valid_c || (ENABLE_TAGE && tage2_dir_valid));
  assign q2_pred_taken_o = q2_valid_i && ((ENABLE_TAGE && tage2_dir_valid) ? tage2_dir_taken : q2_bpu_taken_c);

  // --------------------------------------------------------------- RAS read
  logic ras_top_valid;
  logic [RAS_IDX_W-1:0] ras_rd_idx;

  assign ras_top_valid = (ras_sp != {RAS_SP_W{1'b0}});
  // Guard the subtraction so an empty stack never forms a negative entry
  // number: on an empty stack the read address is 0 and the value is discarded
  // by ras_top_valid anyway.
  assign ras_rd_idx = ras_top_valid ? RAS_IDX_W'(ras_sp - RAS_SP_W'(1))
                                    : {RAS_IDX_W{1'b0}};

  // --------------------------------------------------------- query results
  logic use_ras;
  logic btb_eff_hit;

  always_comb begin
    // A return prefers the RAS. If the stack is empty the target falls through
    // to the BTB, which is a real second chance rather than a dead end.
    use_ras     = q_valid && q_is_jump && q_is_return && ras_top_valid;
    btb_eff_hit = btb_hit || (ENABLE_TAGE && (btb_w1_hit_w || ibtb_hit_w));

    pred_taken = q_valid && (q_is_branch || q_is_jump)
               ? (q_is_branch ? dir_taken : 1'b1)
               : 1'b0;

    pred_redirect = q_valid && (q_is_branch || q_is_jump)
                  && (use_ras || (btb_eff_hit && (q_is_jump || dir_taken)));

    if (use_ras)                         pred_target = ras_mem[ras_rd_idx];
    else if (ENABLE_TAGE && ibtb_hit_w)  pred_target = ibtb_target_w;
    else if (btb_hit)                    pred_target = btb_target[q_btb_idx];
    else if (ENABLE_TAGE && btb_w1_hit_w)pred_target = btb_w1_target_w;
    // No target available: the sequential address. Always safe, and always
    // paired with pred_btb_miss below so it cannot be mistaken for a
    // prediction.
    else                                 pred_target = q_pc + XLEN'(4);

    pred_btb_hit   = btb_eff_hit;
    pred_ras_valid = use_ras;
    pred_bpu_valid = (bpu_valid[q_bpu_idx] && q_bpu_idx_ok) ||
                     (ENABLE_TAGE && tage_dir_valid);

    // The report. A query that needed a target and did not get one says so,
    // including the case where the bimodal table said "taken" but the BTB had
    // nothing: pred_taken is then a direction with no address to go to, and
    // without this bit fetch could not tell that apart from a real prediction.
    pred_btb_miss = q_valid && (q_is_branch || q_is_jump)
                  && !use_ras && !btb_eff_hit;

    // An empty RAS on a return is reported even when the BTB then supplies a
    // usable target, because the caller is tracking RAS anomalies for the
    // performance counters and a silent underflow would make MPKI wrong.
    pred_ras_underflow = q_valid && q_is_jump && q_is_return && !ras_top_valid;
  end

  // -------------------------------------------------------- update decoding
  logic upd_is_ctrl;
  logic upd_trains_direction;
  logic upd_writes_btb;
  logic upd_ras_push;
  logic upd_ras_pop;
  logic ras_is_full;
  logic ras_is_empty;

  assign ras_is_full  = (ras_sp == RAS_SP_W'(RAS_ENTRIES));
  assign ras_is_empty = (ras_sp == {RAS_SP_W{1'b0}});

  always_comb begin
    upd_is_ctrl          = upd_valid && (upd_is_branch || upd_is_jump);
    // A not-taken conditional branch still trains: its counter has to move down
    // for the table to follow a branch that changes behaviour.
    upd_trains_direction = upd_is_ctrl && upd_is_branch;
    // A not-taken branch has no interesting target, so it does not allocate.
    upd_writes_btb       = upd_is_ctrl && (upd_is_jump || upd_taken);
    upd_ras_push         = upd_is_ctrl && upd_is_call;
    upd_ras_pop          = upd_is_ctrl && upd_is_return;
  end

  // Edge reports, combinational, describing what this edge will do. Both are
  // suppressed by flush, because a flushed update does not happen at all and
  // reporting an anomaly for a discarded event would corrupt the counters.
  always_comb begin
`ifdef MOSAIC_PREDICTOR_MUTANT_NO_RAS_UNDERFLOW_REPORT
    // NEGATIVE CONTROL 5: a return on an empty stack does not report the
    // underflow. The pop is still dropped, so no wrong address is produced, but
    // the anomaly is invisible and the RAS-underflow counter reads zero.
    ras_overflow  = upd_ras_push && !flush && ras_is_full;
    ras_underflow = 1'b0;
`else
    ras_overflow  = upd_ras_push && !flush && ras_is_full;
    ras_underflow = upd_ras_pop  && !flush && ras_is_empty;
`endif
  end

  // ------------------------------------------------------------ next state
  // The counter's *first* training write is an absolute value, not an
  // increment. The array is never reset, so an untrained entry holds whatever
  // the silicon powered up with; incrementing that would make the first
  // prediction after reset depend on power-up contents rather than on the
  // resolved outcome. Writing 01/10 on the first observation instead makes the
  // first trained state a function of the branch alone, and every later update
  // is a saturating step from a value this module itself wrote.
  logic bpu_entry_is_valid;
  logic [1:0] bpu_ctr_next;

  always_comb begin
    bpu_entry_is_valid = bpu_valid[u_bpu_idx] && u_bpu_idx_ok;

    if (!bpu_entry_is_valid) begin
      // First observation: weakly not-taken or weakly taken, never saturated.
      bpu_ctr_next = upd_taken ? 2'b10 : 2'b01;
    end else if (upd_taken) begin
      bpu_ctr_next = (bpu_ctr[u_bpu_idx] == 2'b11) ? 2'b11
                                                   : (bpu_ctr[u_bpu_idx] + 2'd1);
    end else begin
      bpu_ctr_next = (bpu_ctr[u_bpu_idx] == 2'b00) ? 2'b00
                                                   : (bpu_ctr[u_bpu_idx] - 2'd1);
    end
  end

  // The store address for a RAS push is the entry the pointer currently names,
  // and only when the stack is not full. Derived from the same pointer the
  // push increments, so the stored word and the pointer can never disagree.
  logic ras_push_stores;
  logic [RAS_IDX_W-1:0] ras_push_idx;

  assign ras_push_stores = upd_ras_push && !flush && !ras_is_full;
  assign ras_push_idx    = RAS_IDX_W'(ras_sp);

  // RAS pointer movement for this edge.
  logic [RAS_SP_W-1:0] ras_sp_next;
  always_comb begin
`ifdef MOSAIC_PREDICTOR_MUTANT_NO_RAS_FLUSH
    // NEGATIVE CONTROL 2: a mispredict-driven flush is ignored, so a squashed
    // call's speculative push stays on the stack and every later return reads
    // one entry too deep.
    ras_sp_next = ras_sp;
    if (upd_ras_push && !ras_is_full)      ras_sp_next = ras_sp + RAS_SP_W'(1);
    else if (upd_ras_pop && !ras_is_empty) ras_sp_next = ras_sp - RAS_SP_W'(1);
`else
    if (flush)                             ras_sp_next = ras_ckpt;
    else if (upd_ras_push && !ras_is_full) ras_sp_next = ras_sp + RAS_SP_W'(1);
    else if (upd_ras_pop && !ras_is_empty) ras_sp_next = ras_sp - RAS_SP_W'(1);
    else                                   ras_sp_next = ras_sp;
`endif
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      // Control state only. Every data array above is deliberately untouched:
      // clearing them would turn DEPTH*WIDTH storage into resettable
      // flip-flops and is exactly what this project's RAM rule forbids.
`ifdef MOSAIC_PREDICTOR_MUTANT_NO_RESET_VALID
      // NEGATIVE CONTROL 4: reset clears the RAS pointers but forgets the valid
      // bits, so pre-reset BTB entries and trained counters survive and the
      // predictor is not in a defined state after reset.
      ras_sp   <= {RAS_SP_W{1'b0}};
      ras_ckpt <= {RAS_SP_W{1'b0}};
`else
      bpu_valid <= {BPU_ENTRIES{1'b0}};
      btb_valid <= {BTB_ENTRIES{1'b0}};
      ras_sp    <= {RAS_SP_W{1'b0}};
      ras_ckpt  <= {RAS_SP_W{1'b0}};
`endif
    end else begin
      // The checkpoint reads the pre-edge pointer, so a caller that wants a
      // transfer's RAS effect to be undoable asserts ckpt_valid in the same
      // cycle as that transfer's resolve.
      if (ckpt_valid) ras_ckpt <= ras_sp;

      ras_sp <= ras_sp_next;

      if (upd_trains_direction && !upd_lp_only_i && u_bpu_idx_ok && !flush) begin
`ifdef MOSAIC_PREDICTOR_MUTANT_NO_TRAIN
        // NEGATIVE CONTROL 3: the direction table is never trained, so the
        // prediction never changes no matter what the branch does.
`else
        bpu_ctr[u_bpu_idx]    <= bpu_ctr_next;
        bpu_valid[u_bpu_idx] <= 1'b1;
`endif
      end

      if (upd_writes_btb && !upd_lp_only_i && u_btb_idx_ok && !flush && (!ENABLE_TAGE || tage_btb_w0_sel)) begin
        btb_tag[u_btb_idx]    <= upd_pc;
        btb_target[u_btb_idx] <= upd_target;
        btb_kind[u_btb_idx]   <= upd_is_branch ? KIND_BRANCH : KIND_JUMP;
        btb_valid[u_btb_idx]  <= 1'b1;
      end

      // The RAS push needs the return address, which is the link value the
      // instruction writes. It is produced here from the resolved PC rather
      // than taken on a port, so the RAS cannot be pushed with an address that
      // disagrees with mosaic_branch_target's `link`.
      if (ras_push_stores) begin
        ras_mem[ras_push_idx] <= upd_has_link ? upd_link_pc : (upd_pc + XLEN'(4));
      end
    end
  end

  // ----------------------------------------- 5-table TAGE-L-SC + 64b GHR/16b PHR + 2W BTB + iBTB
  generate
    if (ENABLE_TAGE && !WIDE_PRED && !MCU_PRED) begin : g_tage
      function automatic logic [8:0] t1_index(
          input logic [18:1] pc,
          input logic [3:0]  ghr4
      );
        return pc[9:1] ^ pc[18:10] ^ {5'd0, ghr4} ^ {ghr4, 1'b0, ghr4};
      endfunction

      function automatic logic [9:0] t1_tag_fn(
          input logic [19:1] pc,
          input logic [3:0]  ghr4
      );
        return {1'b0, pc[10:2] ^ pc[19:11] ^ {pc[1], ghr4, ghr4}};
      endfunction

      function automatic logic [8:0] t2_index(
          input logic [18:1] pc,
          input logic [7:0]  ghr8
      );
        return pc[9:1] ^ pc[18:10] ^ {ghr8, ghr8[0]};
      endfunction

      function automatic logic [9:0] t2_tag_fn(
          input logic [19:1] pc,
          input logic [7:0]  ghr8
      );
        return {1'b0, pc[10:2] ^ pc[19:11] ^ {ghr8[6:0], pc[1], ghr8[7]}};
      endfunction

      function automatic logic [8:0] t3_index(
          input logic [18:1] pc,
          input logic [15:0] ghr16
      );
        return pc[9:1] ^ pc[18:10] ^ ghr16[8:0] ^ {2'b00, ghr16[15:9]};
      endfunction

      function automatic logic [9:0] t3_tag_fn(
          input logic [19:1] pc,
          input logic [15:0] ghr16
      );
        return {1'b0, pc[10:2] ^ pc[19:11] ^ ghr16[10:2] ^ {ghr16[15:11], pc[1], ghr16[1:0], ghr16[15]}};
      endfunction

      function automatic logic [8:0] t4_index(
          input logic [18:1] pc,
          input logic [31:0] ghr32
      );
        return pc[9:1] ^ pc[18:10] ^ ghr32[8:0] ^ ghr32[17:9] ^
               ghr32[26:18] ^ {4'd0, ghr32[31:27]};
      endfunction

      function automatic logic [9:0] t4_tag_fn(
          input logic [19:1] pc,
          input logic [31:0] ghr32
      );
        return {1'b0, pc[10:2] ^ pc[19:11] ^ ghr32[11:3] ^ ghr32[20:12] ^
                      ghr32[29:21] ^ {pc[1], ghr32[2:0], ghr32[31:30], ghr32[5:3]}};
      endfunction

      function automatic logic [8:0] t5_index(
          input logic [18:1] pc,
          input logic [63:0] ghr64,
          input logic [15:0] phr16
      );
        return pc[9:1] ^ pc[18:10] ^ ghr64[8:0] ^ ghr64[17:9] ^
               ghr64[26:18] ^ ghr64[35:27] ^ ghr64[44:36] ^
               ghr64[53:45] ^ ghr64[62:54] ^ {8'd0, ghr64[63]} ^
               phr16[8:0] ^ {2'd0, phr16[15:9]};
      endfunction

      function automatic logic [9:0] t5_tag_fn(
          input logic [20:1] pc,
          input logic [63:0] ghr64,
          input logic [15:0] phr16
      );
        return pc[10:1] ^ pc[20:11] ^ ghr64[9:0] ^ ghr64[19:10] ^
               ghr64[29:20] ^ ghr64[39:30] ^ ghr64[49:40] ^
               ghr64[59:50] ^ {phr16[5:0], ghr64[63:60]} ^
               phr16[9:0] ^ {4'd0, phr16[15:10]};
      endfunction

      function automatic logic [2:0] sat_ctr3(
          input logic [2:0] c,
          input logic       taken
      );
        if (taken) return (c == 3'd7) ? 3'd7 : (c + 3'd1);
        else       return (c == 3'd0) ? 3'd0 : (c - 3'd1);
      endfunction

      function automatic logic signed [5:0] sat_ctr6(
          input logic signed [5:0] c,
          input logic              taken
      );
        if (taken) return (c == 6'sd31)  ? 6'sd31  : (c + 6'sd1);
        else       return (c == -6'sd32) ? -6'sd32 : (c - 6'sd1);
      endfunction

      function automatic logic [1:0] sat_u2(
          input logic [1:0] u,
          input logic       inc
      );
        if (inc) return (u == 2'd3) ? 2'd3 : (u + 2'd1);
        else     return (u == 2'd0) ? 2'd0 : (u - 2'd1);
      endfunction

      // 5 x 512-entry TAGE tables (unreset data arrays + packed valid/u vectors)
      logic [9:0]   tage_tag  [1:5][0:511];
      logic [2:0]   tage_ctr  [1:5][0:511];
      logic [511:0] tage_valid[1:5];
      logic [511:0] tage_u_lo [1:5];
      logic [511:0] tage_u_hi [1:5];
      logic [3:0]   use_alt_on_na_q;
      logic [14:0]  tage_tick_q;
      logic [63:0]  spec_ghr64_q;
      logic [15:0]  spec_phr16_q;

      // 32-entry Loop Predictor
      logic [31:0] lp_valid;
      logic [31:0] lp_dir_q;
      logic [13:0] lp_tag       [0:31];
      logic [9:0]  lp_past_iter [0:31];
      logic [9:0]  lp_arch_iter [0:31];
      logic [9:0]  lp_spec_iter [0:31];
      logic [1:0]  lp_conf      [0:31];

      // 256-entry Statistical Corrector (SC)
      logic [255:0]      sc_valid;
      logic signed [5:0] sc_ctr   [0:255];
      logic [4:0]        sc_thresh_q;

      // 2nd-way BTB + 256-entry tagged indirect BTB
      logic [XLEN-1:0]        btb_w1_tag    [BTB_ENTRIES];
      logic [XLEN-1:0]        btb_w1_target [BTB_ENTRIES];
      logic [1:0]             btb_w1_kind   [BTB_ENTRIES];
      logic [BTB_ENTRIES-1:0] btb_w1_valid;
      logic [BTB_ENTRIES-1:0] btb_lru_q;

      logic [255:0]           ibtb_valid;
      logic [15:0]            ibtb_tag      [0:255];
      logic [XLEN-1:0]        ibtb_target   [0:255];

      assign o_spec_ghr   = spec_ghr64_q[11:0];
      assign o_spec_ghr32 = spec_ghr64_q[31:0];
      assign o_spec_ghr64 = spec_ghr64_q;
      assign o_spec_ghr_hi = 64'd0;
      assign o_spec_phr16 = spec_phr16_q;
      /* verilator lint_off UNUSEDSIGNAL */
      logic _unused_tage_hi;
      assign _unused_tage_hi = &{1'b0, upd_ghr_hi_i};
      /* verilator lint_on UNUSEDSIGNAL */

      logic [63:0] eff_upd_ghr64;
      assign eff_upd_ghr64 = use_ghr64_i ? upd_ghr64_i
                           : (use_ghr32_i ? {32'd0, upd_ghr32_i} : {52'd0, upd_ghr_i});

      // Query BTB Way 1 + iBTB
      logic btb_w1_match;
      assign btb_w1_match  = q_btb_idx_ok && btb_w1_valid[q_btb_idx] &&
                             (btb_w1_tag[q_btb_idx] == q_pc) &&
                             (btb_w1_kind[q_btb_idx] == q_kind);
      assign btb_w1_hit_w    = btb_w1_match;
      assign btb_w1_target_w = btb_w1_target[q_btb_idx];

      logic [7:0]  q_ibtb_idx;
      logic [15:0] q_ibtb_tag;
      logic        ibtb_raw_hit;
      assign q_ibtb_idx = q_pc[8:1] ^ spec_ghr64_q[7:0] ^
                        {spec_ghr64_q[12:8], spec_ghr64_q[15:13]} ^
                        {1'b0, spec_phr16_q[6:0]};
      assign q_ibtb_tag = q_pc[16:1] ^ {spec_ghr64_q[15:8], spec_ghr64_q[7:0]} ^
                          q_pc[32:17] ^ spec_phr16_q;
      assign ibtb_raw_hit = q_valid && q_is_indir_i && ibtb_valid[q_ibtb_idx] &&
                            (ibtb_tag[q_ibtb_idx] == q_ibtb_tag);
`ifdef MOSAIC_PRED_MUTANT_NO_IBTB
      assign ibtb_hit_w    = ibtb_raw_hit & 1'b0;
`else
      assign ibtb_hit_w    = ibtb_raw_hit;
`endif
      assign ibtb_target_w = ibtb_target[q_ibtb_idx];

      // Update BTB Way 0 / Way 1 selection
      logic [1:0] u_kind;
      logic       u_w0_match, u_w1_match;
      logic       upd_btb_w0_sel, upd_btb_w1_sel;
      assign u_kind     = upd_is_branch ? KIND_BRANCH : KIND_JUMP;
      assign u_w0_match = btb_valid[u_btb_idx] &&
                          (btb_tag[u_btb_idx] == upd_pc) &&
                          (btb_kind[u_btb_idx] == u_kind);
      assign u_w1_match = btb_w1_valid[u_btb_idx] &&
                          (btb_w1_tag[u_btb_idx] == upd_pc) &&
                          (btb_w1_kind[u_btb_idx] == u_kind);
      assign upd_btb_w0_sel = u_w0_match ||
                              (!u_w1_match && (!btb_valid[u_btb_idx] ||
                                               (btb_w1_valid[u_btb_idx] && !btb_lru_q[u_btb_idx])));
      assign upd_btb_w1_sel = !upd_btb_w0_sel;
      assign tage_btb_w0_sel = upd_btb_w0_sel;

      logic [7:0]  u_ibtb_idx;
      logic [15:0] u_ibtb_tag;
      assign u_ibtb_idx = upd_pc[8:1] ^ eff_upd_ghr64[7:0] ^
                        {eff_upd_ghr64[12:8], eff_upd_ghr64[15:13]} ^
                        {1'b0, upd_phr16_i[6:0]};
      assign u_ibtb_tag = upd_pc[16:1] ^ {eff_upd_ghr64[15:8], eff_upd_ghr64[7:0]} ^
                          upd_pc[32:17] ^ upd_phr16_i;

      // Query T1..T5 + Loop Predictor + SC
      logic [8:0] q_idx [1:5];
      logic [9:0] q_tag [1:5];
      logic [5:1] q_hit;
      logic [2:0] q_prov_id, q_alt_id;
      logic [2:0] q_prov_ctr;
      logic [1:0] q_prov_u;
      logic       q_alt_pred, q_prov_weak, q_use_alt, q_tage_base_dir;

      assign q_idx[1] = t1_index(q_pc[18:1], spec_ghr64_q[3:0]);
      assign q_tag[1] = t1_tag_fn(q_pc[19:1], spec_ghr64_q[3:0]);
      assign q_idx[2] = t2_index(q_pc[18:1], spec_ghr64_q[7:0]);
      assign q_tag[2] = t2_tag_fn(q_pc[19:1], spec_ghr64_q[7:0]);
      assign q_idx[3] = t3_index(q_pc[18:1], spec_ghr64_q[15:0]);
      assign q_tag[3] = t3_tag_fn(q_pc[19:1], spec_ghr64_q[15:0]);
      assign q_idx[4] = t4_index(q_pc[18:1], spec_ghr64_q[31:0]);
      assign q_tag[4] = t4_tag_fn(q_pc[19:1], spec_ghr64_q[31:0]);
      assign q_idx[5] = t5_index(q_pc[18:1], spec_ghr64_q, spec_phr16_q);
      assign q_tag[5] = t5_tag_fn(q_pc[20:1], spec_ghr64_q, spec_phr16_q);

      always_comb begin
        for (int t = 1; t <= 5; t++) begin
          q_hit[t] = tage_valid[t][q_idx[t]] && (tage_tag[t][q_idx[t]] == q_tag[t]);
        end
        q_prov_id = 3'd0;
        q_alt_id  = 3'd0;
        for (int t = 5; t >= 1; t--) begin
          if (q_hit[t]) begin
            if (q_prov_id == 3'd0) q_prov_id = 3'(t);
            else if (q_alt_id == 3'd0) q_alt_id = 3'(t);
          end
        end
        q_prov_ctr = (q_prov_id == 3'd5) ? tage_ctr[5][q_idx[5]]
                   : (q_prov_id == 3'd4) ? tage_ctr[4][q_idx[4]]
                   : (q_prov_id == 3'd3) ? tage_ctr[3][q_idx[3]]
                   : (q_prov_id == 3'd2) ? tage_ctr[2][q_idx[2]]
                   : (q_prov_id == 3'd1) ? tage_ctr[1][q_idx[1]]
                   : 3'd3;
        q_prov_u   = (q_prov_id == 3'd5) ? {tage_u_hi[5][q_idx[5]], tage_u_lo[5][q_idx[5]]}
                   : (q_prov_id == 3'd4) ? {tage_u_hi[4][q_idx[4]], tage_u_lo[4][q_idx[4]]}
                   : (q_prov_id == 3'd3) ? {tage_u_hi[3][q_idx[3]], tage_u_lo[3][q_idx[3]]}
                   : (q_prov_id == 3'd2) ? {tage_u_hi[2][q_idx[2]], tage_u_lo[2][q_idx[2]]}
                   : (q_prov_id == 3'd1) ? {tage_u_hi[1][q_idx[1]], tage_u_lo[1][q_idx[1]]}
                   : 2'd0;
        q_alt_pred = (q_alt_id == 3'd4) ? tage_ctr[4][q_idx[4]][2]
                   : (q_alt_id == 3'd3) ? tage_ctr[3][q_idx[3]][2]
                   : (q_alt_id == 3'd2) ? tage_ctr[2][q_idx[2]][2]
                   : (q_alt_id == 3'd1) ? tage_ctr[1][q_idx[1]][2]
                   : bpu_entry_taken;
        q_prov_weak     = (q_prov_ctr == 3'd3) || (q_prov_ctr == 3'd4);
        q_use_alt       = (q_prov_id != 3'd0) && q_prov_weak && (q_prov_u == 2'd0) && use_alt_on_na_q[3];
        q_tage_base_dir = (q_prov_id == 3'd0) ? bpu_entry_taken
                        : (q_use_alt ? q_alt_pred : q_prov_ctr[2]);
      end

      // Loop Predictor query
      logic [4:0]  q_lp_idx;
      logic [13:0] q_lp_tag;
      logic        q_lp_hit, q_lp_taken;
      assign q_lp_idx   = q_pc[5:1];
      assign q_lp_tag   = q_pc[19:6];
      assign q_lp_hit   = lp_valid[q_lp_idx] && (lp_tag[q_lp_idx] == q_lp_tag) &&
                          (lp_conf[q_lp_idx] >= 2'd2) && (lp_past_iter[q_lp_idx] >= 10'd2);
      assign q_lp_taken = (lp_spec_iter[q_lp_idx] == lp_past_iter[q_lp_idx])
                        ? !lp_dir_q[q_lp_idx] : lp_dir_q[q_lp_idx];

      // Statistical Corrector query
      logic [7:0]        q_sc_idx;
      logic signed [5:0] q_sc_val;
      logic [5:0]        q_sc_abs;
      logic              q_sc_low_conf, q_sc_override, q_sc_dir;
      assign q_sc_idx      = q_pc[8:1] ^ spec_ghr64_q[7:0] ^ spec_phr16_q[7:0];
      assign q_sc_val      = sc_ctr[q_sc_idx];
      assign q_sc_abs      = q_sc_val[5] ? (~q_sc_val + 6'd1) : q_sc_val;
      assign q_sc_dir      = !q_sc_val[5];
      assign q_sc_low_conf = (q_prov_id == 3'd0) || (q_prov_ctr >= 3'd2 && q_prov_ctr <= 3'd5);
      assign q_sc_override = !q_lp_hit && sc_valid[q_sc_idx] && q_sc_low_conf &&
                             (q_sc_abs >= {1'b0, sc_thresh_q}) &&
                             (q_sc_dir != q_tage_base_dir);

      assign tage_dir_valid = q_lp_hit || q_sc_override || (q_prov_id != 3'd0);
      assign tage_dir_taken = q_lp_hit ? q_lp_taken
                            : (q_sc_override ? q_sc_dir : q_tage_base_dir);

      // Second-branch combinational TAGE read port
      logic [63:0] q2_ghr64_c;
      logic [15:0] q2_phr16_c;
      logic [8:0]  q2_idx [1:5];
      logic [9:0]  q2_tag [1:5];
      logic [5:1]  q2_hit;
      logic [2:0]  q2_prov_id, q2_alt_id;
      logic [2:0]  q2_prov_ctr;
      logic [1:0]  q2_prov_u;
      logic        q2_alt_pred, q2_prov_weak, q2_use_alt, q2_tage_base_dir;
      assign q2_ghr64_c = {spec_ghr64_q[62:0], q2_br1_taken_i};
      assign q2_phr16_c = q2_br1_taken_i ? {spec_phr16_q[14:0], q_pc[2] ^ q_pc[1]} : spec_phr16_q;
      assign q2_idx[1]  = t1_index(q2_pc_i[18:1], q2_ghr64_c[3:0]);
      assign q2_tag[1]  = t1_tag_fn(q2_pc_i[19:1], q2_ghr64_c[3:0]);
      assign q2_idx[2]  = t2_index(q2_pc_i[18:1], q2_ghr64_c[7:0]);
      assign q2_tag[2]  = t2_tag_fn(q2_pc_i[19:1], q2_ghr64_c[7:0]);
      assign q2_idx[3]  = t3_index(q2_pc_i[18:1], q2_ghr64_c[15:0]);
      assign q2_tag[3]  = t3_tag_fn(q2_pc_i[19:1], q2_ghr64_c[15:0]);
      assign q2_idx[4]  = t4_index(q2_pc_i[18:1], q2_ghr64_c[31:0]);
      assign q2_tag[4]  = t4_tag_fn(q2_pc_i[19:1], q2_ghr64_c[31:0]);
      assign q2_idx[5]  = t5_index(q2_pc_i[18:1], q2_ghr64_c, q2_phr16_c);
      assign q2_tag[5]  = t5_tag_fn(q2_pc_i[20:1], q2_ghr64_c, q2_phr16_c);
      always_comb begin
        for (int t = 1; t <= 5; t++) begin
          q2_hit[t] = q2_valid_i && tage_valid[t][q2_idx[t]] && (tage_tag[t][q2_idx[t]] == q2_tag[t]);
        end
        q2_prov_id = 3'd0;
        q2_alt_id  = 3'd0;
        for (int t = 5; t >= 1; t--) begin
          if (q2_hit[t]) begin
            if (q2_prov_id == 3'd0) q2_prov_id = 3'(t);
            else if (q2_alt_id == 3'd0) q2_alt_id = 3'(t);
          end
        end
        q2_prov_ctr = (q2_prov_id == 3'd5) ? tage_ctr[5][q2_idx[5]]
                    : (q2_prov_id == 3'd4) ? tage_ctr[4][q2_idx[4]]
                    : (q2_prov_id == 3'd3) ? tage_ctr[3][q2_idx[3]]
                    : (q2_prov_id == 3'd2) ? tage_ctr[2][q2_idx[2]]
                    : (q2_prov_id == 3'd1) ? tage_ctr[1][q2_idx[1]]
                    : 3'd3;
        q2_prov_u   = (q2_prov_id == 3'd5) ? {tage_u_hi[5][q2_idx[5]], tage_u_lo[5][q2_idx[5]]}
                    : (q2_prov_id == 3'd4) ? {tage_u_hi[4][q2_idx[4]], tage_u_lo[4][q2_idx[4]]}
                    : (q2_prov_id == 3'd3) ? {tage_u_hi[3][q2_idx[3]], tage_u_lo[3][q2_idx[3]]}
                    : (q2_prov_id == 3'd2) ? {tage_u_hi[2][q2_idx[2]], tage_u_lo[2][q2_idx[2]]}
                    : (q2_prov_id == 3'd1) ? {tage_u_hi[1][q2_idx[1]], tage_u_lo[1][q2_idx[1]]}
                    : 2'd0;
        q2_alt_pred = (q2_alt_id == 3'd4) ? tage_ctr[4][q2_idx[4]][2]
                    : (q2_alt_id == 3'd3) ? tage_ctr[3][q2_idx[3]][2]
                    : (q2_alt_id == 3'd2) ? tage_ctr[2][q2_idx[2]][2]
                    : (q2_alt_id == 3'd1) ? tage_ctr[1][q2_idx[1]][2]
                    : q2_bpu_taken_c;
        q2_prov_weak     = (q2_prov_ctr == 3'd3) || (q2_prov_ctr == 3'd4);
        q2_use_alt       = (q2_prov_id != 3'd0) && q2_prov_weak && (q2_prov_u == 2'd0) && use_alt_on_na_q[3];
        q2_tage_base_dir = (q2_prov_id == 3'd0) ? q2_bpu_taken_c
                         : (q2_use_alt ? q2_alt_pred : q2_prov_ctr[2]);
        tage2_dir_valid  = q2_valid_i && (q2_prov_id != 3'd0);
        tage2_dir_taken  = q2_tage_base_dir;
      end

      // Update T1..T5 + Loop Predictor + SC
      logic [8:0] u_idx [1:5];
      logic [9:0] u_tag [1:5];
      logic [5:1] u_hit;
      logic [2:0] u_prov_id, u_alt_id;
      logic [2:0] u_prov_ctr;
      logic       u_base_pred, u_alt_pred, u_prov_weak, u_tage_base_dir;
      logic [2:0] u_alloc_tbl;

      assign u_idx[1] = t1_index(upd_pc[18:1], eff_upd_ghr64[3:0]);
      assign u_tag[1] = t1_tag_fn(upd_pc[19:1], eff_upd_ghr64[3:0]);
      assign u_idx[2] = t2_index(upd_pc[18:1], eff_upd_ghr64[7:0]);
      assign u_tag[2] = t2_tag_fn(upd_pc[19:1], eff_upd_ghr64[7:0]);
      assign u_idx[3] = t3_index(upd_pc[18:1], eff_upd_ghr64[15:0]);
      assign u_tag[3] = t3_tag_fn(upd_pc[19:1], eff_upd_ghr64[15:0]);
      assign u_idx[4] = t4_index(upd_pc[18:1], eff_upd_ghr64[31:0]);
      assign u_tag[4] = t4_tag_fn(upd_pc[19:1], eff_upd_ghr64[31:0]);
      assign u_idx[5] = t5_index(upd_pc[18:1], eff_upd_ghr64, upd_phr16_i);
      assign u_tag[5] = t5_tag_fn(upd_pc[20:1], eff_upd_ghr64, upd_phr16_i);
      assign u_base_pred = (bpu_valid[u_bpu_idx] && u_bpu_idx_ok) ? bpu_ctr[u_bpu_idx][1] : 1'b0;

      always_comb begin
        for (int t = 1; t <= 5; t++) begin
          u_hit[t] = tage_valid[t][u_idx[t]] && (tage_tag[t][u_idx[t]] == u_tag[t]);
        end
        u_prov_id = 3'd0;
        u_alt_id  = 3'd0;
        for (int t = 5; t >= 1; t--) begin
          if (u_hit[t]) begin
            if (u_prov_id == 3'd0) u_prov_id = 3'(t);
            else if (u_alt_id == 3'd0) u_alt_id = 3'(t);
          end
        end
        u_prov_ctr = (u_prov_id == 3'd5) ? tage_ctr[5][u_idx[5]]
                   : (u_prov_id == 3'd4) ? tage_ctr[4][u_idx[4]]
                   : (u_prov_id == 3'd3) ? tage_ctr[3][u_idx[3]]
                   : (u_prov_id == 3'd2) ? tage_ctr[2][u_idx[2]]
                   : (u_prov_id == 3'd1) ? tage_ctr[1][u_idx[1]]
                   : 3'd3;
        u_alt_pred = (u_alt_id == 3'd4) ? tage_ctr[4][u_idx[4]][2]
                   : (u_alt_id == 3'd3) ? tage_ctr[3][u_idx[3]][2]
                   : (u_alt_id == 3'd2) ? tage_ctr[2][u_idx[2]][2]
                   : (u_alt_id == 3'd1) ? tage_ctr[1][u_idx[1]][2]
                   : u_base_pred;
        u_prov_weak     = (u_prov_ctr == 3'd3) || (u_prov_ctr == 3'd4);
        u_tage_base_dir = (u_prov_id == 3'd0) ? u_base_pred : u_prov_ctr[2];

        u_alloc_tbl = 3'd0;
        for (int t = 1; t <= 5; t++) begin
          if ((3'(t) > u_prov_id) && (u_alloc_tbl == 3'd0)) begin
            if (!tage_valid[t][u_idx[t]] ||
                ({tage_u_hi[t][u_idx[t]], tage_u_lo[t][u_idx[t]]} == 2'd0)) begin
              u_alloc_tbl = 3'(t);
            end
          end
        end
      end

      logic [4:0]  u_lp_idx;
      logic [13:0] u_lp_tag;
      logic [7:0]  u_sc_idx;
      logic signed [5:0] u_sc_val;
      logic [5:0]  u_sc_abs;
      logic        u_sc_dir;
      assign u_lp_idx = upd_pc[5:1];
      assign u_lp_tag = upd_pc[19:6];
      assign u_sc_idx = upd_pc[8:1] ^ eff_upd_ghr64[7:0] ^ upd_phr16_i[7:0];
      assign u_sc_val = sc_ctr[u_sc_idx];
      assign u_sc_abs = u_sc_val[5] ? (~u_sc_val + 6'd1) : u_sc_val;
      assign u_sc_dir = !u_sc_val[5];

      always_ff @(posedge clk) begin
        if (rst) begin
          spec_ghr64_q    <= 64'd0;
          spec_phr16_q    <= 16'd0;
          use_alt_on_na_q <= 4'd8;
          tage_tick_q     <= 15'd0;
          sc_thresh_q     <= 5'd12;
          btb_lru_q       <= {BTB_ENTRIES{1'b0}};
          lp_dir_q        <= 32'd0;
          for (int t = 1; t <= 5; t++) begin
            tage_u_lo[t] <= 512'd0;
            tage_u_hi[t] <= 512'd0;
          end
`ifndef MOSAIC_PREDICTOR_MUTANT_NO_RESET_VALID
          btb_w1_valid <= {BTB_ENTRIES{1'b0}};
          ibtb_valid   <= 256'd0;
          lp_valid     <= 32'd0;
          sc_valid     <= 256'd0;
          for (int t = 1; t <= 5; t++) begin
            tage_valid[t] <= 512'd0;
          end
`endif
        end else begin
`ifdef MOSAIC_PRED_MUTANT_STALE_GHR
          if (spec_br_valid_i) begin
            spec_ghr64_q <= {spec_ghr64_q[62:0], spec_br_taken_i};
          end
`else
          if (ghr_recover_i) begin
            if (upd_valid && upd_is_branch) begin
              spec_ghr64_q <= {eff_upd_ghr64[62:0], upd_taken};
              spec_phr16_q <= upd_taken ? {upd_phr16_i[14:0], upd_pc[2] ^ upd_pc[1]} : upd_phr16_i;
            end else begin
              spec_ghr64_q <= eff_upd_ghr64;
              spec_phr16_q <= upd_phr16_i;
            end
          end else if (spec_br_valid_i && spec_br2_valid_i) begin
            spec_ghr64_q <= {spec_ghr64_q[61:0], spec_br_taken_i, spec_br2_taken_i};
            if (spec_br_taken_i && spec_br2_taken_i) begin
              spec_phr16_q <= {spec_phr16_q[13:0], q_pc[2] ^ q_pc[1], q2_pc_i[2] ^ q2_pc_i[1]};
            end else if (spec_br_taken_i) begin
              spec_phr16_q <= {spec_phr16_q[14:0], q_pc[2] ^ q_pc[1]};
            end else if (spec_br2_taken_i) begin
              spec_phr16_q <= {spec_phr16_q[14:0], q2_pc_i[2] ^ q2_pc_i[1]};
            end
          end else if (spec_br_valid_i) begin
            spec_ghr64_q <= {spec_ghr64_q[62:0], spec_br_taken_i};
            spec_phr16_q <= spec_br_taken_i ? {spec_phr16_q[14:0], q_pc[2] ^ q_pc[1]} : spec_phr16_q;
          end
`endif

          if (upd_writes_btb && !upd_lp_only_i && u_btb_idx_ok && !flush) begin
            if (upd_btb_w1_sel) begin
              btb_w1_tag[u_btb_idx]    <= upd_pc;
              btb_w1_target[u_btb_idx] <= upd_target;
              btb_w1_kind[u_btb_idx]   <= u_kind;
              btb_w1_valid[u_btb_idx]  <= 1'b1;
              btb_lru_q[u_btb_idx]     <= 1'b0;
            end else begin
              btb_lru_q[u_btb_idx]     <= 1'b1;
            end
          end

          if (upd_valid && !upd_lp_only_i && !flush && upd_is_indir_i && upd_taken) begin
            ibtb_valid[u_ibtb_idx]  <= 1'b1;
            ibtb_tag[u_ibtb_idx]    <= u_ibtb_tag;
            ibtb_target[u_ibtb_idx] <= upd_target;
          end

          // Speculative loop iteration counter
          if (ghr_recover_i) begin
            for (int i = 0; i < 32; i++) begin
              if (lp_valid[i]) lp_spec_iter[i] <= lp_arch_iter[i];
            end
          end else if (spec_br_valid_i && lp_valid[q_lp_idx] && (lp_tag[q_lp_idx] == q_lp_tag)) begin
            if (spec_br_taken_i != lp_dir_q[q_lp_idx]) begin
              lp_spec_iter[q_lp_idx] <= 10'd0;
            end else begin
              lp_spec_iter[q_lp_idx] <= lp_spec_iter[q_lp_idx] + 10'd1;
            end
          end

          if (upd_trains_direction && !flush) begin
`ifndef MOSAIC_PREDICTOR_MUTANT_NO_TRAIN
            if (upd_skip_lp_i) begin
              if (lp_valid[u_lp_idx] && (lp_tag[u_lp_idx] == u_lp_tag)) begin
                lp_spec_iter[u_lp_idx] <= (upd_taken == lp_dir_q[u_lp_idx])
                                        ? (lp_arch_iter[u_lp_idx] + 10'd1) : 10'd0;
              end
            end else begin
              // Loop predictor update (architectural order; backward branches only)
              if (!lp_valid[u_lp_idx] || (lp_tag[u_lp_idx] != u_lp_tag)) begin
                if (upd_taken && (upd_target < upd_pc) &&
                    (!lp_valid[u_lp_idx] || (lp_conf[u_lp_idx] == 2'd0))) begin
                  lp_valid[u_lp_idx]     <= 1'b1;
                  lp_tag[u_lp_idx]       <= u_lp_tag;
                  lp_dir_q[u_lp_idx]     <= 1'b1;
                  lp_past_iter[u_lp_idx] <= 10'd0;
                  lp_arch_iter[u_lp_idx] <= 10'd1;
                  lp_spec_iter[u_lp_idx] <= 10'd1;
                  lp_conf[u_lp_idx]      <= 2'd0;
                end
              end else begin
                if (upd_taken == lp_dir_q[u_lp_idx]) begin
                  lp_arch_iter[u_lp_idx] <= lp_arch_iter[u_lp_idx] + 10'd1;
                  if (ghr_recover_i) lp_spec_iter[u_lp_idx] <= lp_arch_iter[u_lp_idx] + 10'd1;
                end else begin
                  if ((lp_arch_iter[u_lp_idx] >= 10'd2) && (lp_past_iter[u_lp_idx] == lp_arch_iter[u_lp_idx])) begin
                    if (lp_conf[u_lp_idx] != 2'd3) lp_conf[u_lp_idx] <= lp_conf[u_lp_idx] + 2'd1;
                  end else if (lp_arch_iter[u_lp_idx] >= 10'd2) begin
                    lp_past_iter[u_lp_idx] <= lp_arch_iter[u_lp_idx];
                    lp_conf[u_lp_idx]      <= 2'd1;
                  end else begin
                    lp_conf[u_lp_idx]      <= 2'd0;
                  end
                  lp_arch_iter[u_lp_idx] <= 10'd0;
                  if (ghr_recover_i) lp_spec_iter[u_lp_idx] <= 10'd0;
                end
              end
            end
`endif
          end

          if (upd_trains_direction && !upd_lp_only_i && !flush) begin
`ifndef MOSAIC_PREDICTOR_MUTANT_NO_TRAIN
            tage_tick_q <= tage_tick_q + 15'd1;
            if (tage_tick_q == 15'h7FFF) begin
              for (int t = 1; t <= 5; t++) tage_u_hi[t] <= 512'd0;
            end else if (tage_tick_q == 15'h3FFF) begin
              for (int t = 1; t <= 5; t++) tage_u_lo[t] <= 512'd0;
            end

            // Statistical Corrector update & threshold adaptation
            sc_valid[u_sc_idx] <= 1'b1;
            sc_ctr[u_sc_idx]   <= sc_valid[u_sc_idx]
                                ? sat_ctr6(u_sc_val, upd_taken)
                                : (upd_taken ? 6'sd1 : -6'sd1);
            if (sc_valid[u_sc_idx] && (u_sc_abs >= {1'b0, sc_thresh_q}) &&
                (u_sc_dir != u_tage_base_dir)) begin
              if (u_sc_dir == upd_taken) begin
                if (sc_thresh_q > 5'd4) sc_thresh_q <= sc_thresh_q - 5'd1;
              end else begin
                if (sc_thresh_q < 5'd28) sc_thresh_q <= sc_thresh_q + 5'd1;
              end
            end

            if (u_prov_id != 3'd0) begin
              case (u_prov_id)
                3'd1: begin
                  tage_ctr[1][u_idx[1]] <= sat_ctr3(tage_ctr[1][u_idx[1]], upd_taken);
                  if (u_prov_ctr[2] != u_alt_pred) begin
                    logic [1:0] nu1;
                    nu1 = sat_u2({tage_u_hi[1][u_idx[1]], tage_u_lo[1][u_idx[1]]},
                                 (u_prov_ctr[2] == upd_taken));
                    tage_u_hi[1][u_idx[1]] <= nu1[1];
                    tage_u_lo[1][u_idx[1]] <= nu1[0];
                  end
                end
                3'd2: begin
                  tage_ctr[2][u_idx[2]] <= sat_ctr3(tage_ctr[2][u_idx[2]], upd_taken);
                  if (u_prov_ctr[2] != u_alt_pred) begin
                    logic [1:0] nu2;
                    nu2 = sat_u2({tage_u_hi[2][u_idx[2]], tage_u_lo[2][u_idx[2]]},
                                 (u_prov_ctr[2] == upd_taken));
                    tage_u_hi[2][u_idx[2]] <= nu2[1];
                    tage_u_lo[2][u_idx[2]] <= nu2[0];
                  end
                end
                3'd3: begin
                  tage_ctr[3][u_idx[3]] <= sat_ctr3(tage_ctr[3][u_idx[3]], upd_taken);
                  if (u_prov_ctr[2] != u_alt_pred) begin
                    logic [1:0] nu3;
                    nu3 = sat_u2({tage_u_hi[3][u_idx[3]], tage_u_lo[3][u_idx[3]]},
                                 (u_prov_ctr[2] == upd_taken));
                    tage_u_hi[3][u_idx[3]] <= nu3[1];
                    tage_u_lo[3][u_idx[3]] <= nu3[0];
                  end
                end
                3'd4: begin
                  tage_ctr[4][u_idx[4]] <= sat_ctr3(tage_ctr[4][u_idx[4]], upd_taken);
                  if (u_prov_ctr[2] != u_alt_pred) begin
                    logic [1:0] nu4;
                    nu4 = sat_u2({tage_u_hi[4][u_idx[4]], tage_u_lo[4][u_idx[4]]},
                                 (u_prov_ctr[2] == upd_taken));
                    tage_u_hi[4][u_idx[4]] <= nu4[1];
                    tage_u_lo[4][u_idx[4]] <= nu4[0];
                  end
                end
                3'd5: begin
                  tage_ctr[5][u_idx[5]] <= sat_ctr3(tage_ctr[5][u_idx[5]], upd_taken);
                  if (u_prov_ctr[2] != u_alt_pred) begin
                    logic [1:0] nu5;
                    nu5 = sat_u2({tage_u_hi[5][u_idx[5]], tage_u_lo[5][u_idx[5]]},
                                 (u_prov_ctr[2] == upd_taken));
                    tage_u_hi[5][u_idx[5]] <= nu5[1];
                    tage_u_lo[5][u_idx[5]] <= nu5[0];
                  end
                end
                default: ;
              endcase

              if (u_prov_weak && (u_prov_ctr[2] != u_alt_pred)) begin
                if (u_alt_pred == upd_taken) begin
                  if (use_alt_on_na_q != 4'd15) use_alt_on_na_q <= use_alt_on_na_q + 4'd1;
                end else begin
                  if (use_alt_on_na_q != 4'd0) use_alt_on_na_q <= use_alt_on_na_q - 4'd1;
                end
              end
            end

            if (upd_mispred_i && (u_prov_id < 3'd5) &&
                ((u_prov_id == 3'd0) || (u_prov_ctr[2] != upd_taken))) begin
              if (u_alloc_tbl != 3'd0) begin
                case (u_alloc_tbl)
                  3'd1: begin
                    tage_valid[1][u_idx[1]] <= 1'b1;
                    tage_tag[1][u_idx[1]]   <= u_tag[1];
                    tage_ctr[1][u_idx[1]]   <= upd_taken ? 3'd4 : 3'd3;
                    tage_u_hi[1][u_idx[1]]  <= 1'b0;
                    tage_u_lo[1][u_idx[1]]  <= 1'b0;
                  end
                  3'd2: begin
                    tage_valid[2][u_idx[2]] <= 1'b1;
                    tage_tag[2][u_idx[2]]   <= u_tag[2];
                    tage_ctr[2][u_idx[2]]   <= upd_taken ? 3'd4 : 3'd3;
                    tage_u_hi[2][u_idx[2]]  <= 1'b0;
                    tage_u_lo[2][u_idx[2]]  <= 1'b0;
                  end
                  3'd3: begin
                    tage_valid[3][u_idx[3]] <= 1'b1;
                    tage_tag[3][u_idx[3]]   <= u_tag[3];
                    tage_ctr[3][u_idx[3]]   <= upd_taken ? 3'd4 : 3'd3;
                    tage_u_hi[3][u_idx[3]]  <= 1'b0;
                    tage_u_lo[3][u_idx[3]]  <= 1'b0;
                  end
                  3'd4: begin
                    tage_valid[4][u_idx[4]] <= 1'b1;
                    tage_tag[4][u_idx[4]]   <= u_tag[4];
                    tage_ctr[4][u_idx[4]]   <= upd_taken ? 3'd4 : 3'd3;
                    tage_u_hi[4][u_idx[4]]  <= 1'b0;
                    tage_u_lo[4][u_idx[4]]  <= 1'b0;
                  end
                  3'd5: begin
                    tage_valid[5][u_idx[5]] <= 1'b1;
                    tage_tag[5][u_idx[5]]   <= u_tag[5];
                    tage_ctr[5][u_idx[5]]   <= upd_taken ? 3'd4 : 3'd3;
                    tage_u_hi[5][u_idx[5]]  <= 1'b0;
                    tage_u_lo[5][u_idx[5]]  <= 1'b0;
                  end
                  default: ;
                endcase
              end else begin
                for (int t = 1; t <= 5; t++) begin
                  if (3'(t) > u_prov_id) begin
                    logic [1:0] du;
                    du = sat_u2({tage_u_hi[t][u_idx[t]], tage_u_lo[t][u_idx[t]]}, 1'b0);
                    tage_u_hi[t][u_idx[t]] <= du[1];
                    tage_u_lo[t][u_idx[t]] <= du[0];
                  end
                end
              end
            end
`endif
          end
        end
      end
    end else if (ENABLE_TAGE && (WIDE_PRED || MCU_PRED)) begin : g_wide_tage
      // Wave 10D-1 WIDE_PRED (W4-W10) / Wave 10M MCU_PRED (W1 ~7.5 KiB SRAM):
      //   - 6x1024 (WIDE_PRED) or 6x512 (MCU_PRED) TAGE (128b GHR + 16b PHR)
      //   - 3-table Statistical Corrector (SC) + adaptive threshold (q & q2)
      //   - 64-entry (WIDE_PRED) or 32-entry (MCU_PRED) Loop Predictor
      //   - 2-way BTB + 3-table Tagged ITTAGE indirect target predictor
      localparam int unsigned WT_TAGE_N   = WIDE_PRED ? 1024 : 512;
      localparam int unsigned WT_TAGE_W   = $clog2(WT_TAGE_N);
      localparam int unsigned WT_LP_N     = WIDE_PRED ? 64 : 32;
      localparam int unsigned WT_LP_W     = $clog2(WT_LP_N);
      localparam int unsigned WT_LP_TAG_W = 19 - WT_LP_W;
      localparam int unsigned WT_SC_N     = 256;
      localparam int unsigned WT_SC_W     = $clog2(WT_SC_N);
      localparam int unsigned WT_ITT0_N   = WIDE_PRED ? 256 : 128;
      localparam int unsigned WT_ITT0_W   = $clog2(WT_ITT0_N);
      localparam int unsigned WT_ITT12_N  = WIDE_PRED ? 128 : 64;
      localparam int unsigned WT_ITT12_W  = $clog2(WT_ITT12_N);

      function automatic logic [WT_TAGE_W-1:0] wt_index(
          input int unsigned  tbl,
          input logic [29:1]  pc,
          input logic [127:0] ghr,
          input logic [15:0]  phr
      );
        logic [9:0] base_h;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [9:0] h10;
        /* verilator lint_on UNUSEDSIGNAL */
        begin
          base_h = pc[10:1] ^ pc[20:11] ^ {1'b0, pc[29:21]};
          case (tbl)
            1: h10 = base_h ^ {ghr[3:0], 2'b00, ghr[3:0]} ^ {2'b00, ghr[1:0], ghr[3:0], 2'b00};
            2: h10 = base_h ^ ghr[9:0];
            3: h10 = base_h ^ ghr[9:0] ^ ghr[19:10] ^ {8'd0, ghr[21:20]} ^ phr[9:0];
            4: h10 = base_h ^ ghr[9:0] ^ ghr[19:10] ^ ghr[29:20] ^ ghr[39:30] ^
                     {6'd0, ghr[43:40]} ^ phr[9:0] ^ {4'd0, phr[15:10]};
            5: h10 = base_h ^ ghr[9:0] ^ ghr[19:10] ^ ghr[29:20] ^ ghr[39:30] ^
                     ghr[49:40] ^ ghr[59:50] ^ ghr[69:60] ^ ghr[79:70] ^
                     phr[9:0] ^ {phr[5:0], phr[15:12]};
            default: h10 = base_h ^ ghr[9:0] ^ ghr[19:10] ^ ghr[29:20] ^ ghr[39:30] ^
                           ghr[49:40] ^ ghr[59:50] ^ ghr[69:60] ^ ghr[79:70] ^
                           ghr[89:80] ^ ghr[99:90] ^ ghr[109:100] ^ ghr[119:110] ^
                           {2'd0, ghr[127:120]} ^ phr[9:0] ^ {phr[15:10], phr[3:0]};
          endcase
          wt_index = WIDE_PRED ? h10[WT_TAGE_W-1:0]
                               : (h10[WT_TAGE_W-1:0] ^ {{(WT_TAGE_W-1){1'b0}}, h10[9]});
        end
      endfunction

      function automatic logic [10:0] wt_tag_fn(
          input int unsigned  tbl,
          input logic [31:1]  pc,
          input logic [127:0] ghr,
          input logic [15:0]  phr
      );
        logic [10:0] base_t;
        begin
          base_t = pc[11:1] ^ pc[22:12] ^ {2'd0, pc[31:23]};
          case (tbl)
            1: wt_tag_fn = base_t ^ {ghr[3:0], pc[1], ghr[3:0], ghr[1:0]};
            2: wt_tag_fn = base_t ^ {ghr[8:0], ghr[9], pc[1]};
            3: wt_tag_fn = base_t ^ ghr[10:0] ^ ghr[21:11] ^ phr[10:0];
            4: wt_tag_fn = base_t ^ ghr[10:0] ^ ghr[21:11] ^ ghr[32:22] ^ ghr[43:33] ^
                           {phr[10:0]} ^ {phr[4:0], phr[15:10]};
            5: wt_tag_fn = base_t ^ ghr[10:0] ^ ghr[21:11] ^ ghr[32:22] ^ ghr[43:33] ^
                           ghr[54:44] ^ ghr[65:55] ^ ghr[76:66] ^ {8'd0, ghr[79:77]} ^
                           {phr[15:5]};
            default: wt_tag_fn = base_t ^ ghr[10:0] ^ ghr[21:11] ^ ghr[32:22] ^ ghr[43:33] ^
                                 ghr[54:44] ^ ghr[65:55] ^ ghr[76:66] ^ ghr[87:77] ^
                                 ghr[98:88] ^ ghr[109:99] ^ ghr[120:110] ^ {4'd0, ghr[127:121]} ^
                                 {phr[15:5]} ^ {phr[5:0], phr[15:11]};
          endcase
        end
      endfunction

      function automatic logic [2:0] w_sat_ctr3(
          input logic [2:0] c,
          input logic       taken
      );
        if (taken) return (c == 3'd7) ? 3'd7 : (c + 3'd1);
        else       return (c == 3'd0) ? 3'd0 : (c - 3'd1);
      endfunction

      function automatic logic [1:0] w_sat_u2(
          input logic [1:0] u,
          input logic       inc
      );
        if (inc) return (u == 2'd3) ? 2'd3 : (u + 2'd1);
        else     return (u == 2'd0) ? 2'd0 : (u - 2'd1);
      endfunction

      function automatic logic signed [5:0] w_sat_ctr6(
          input logic signed [5:0] c,
          input logic              taken
      );
        if (taken) return (c == 6'sd31) ? 6'sd31 : (c + 6'sd1);
        else       return (c == -6'sd32) ? -6'sd32 : (c - 6'sd1);
      endfunction

      // 6 x WT_TAGE_N TAGE arrays: Wave 19A/20B splits [1:6][0:WT_TAGE_N-1] into 6
      // independent 1D `$mem_v2` banks (`g_wt_bank[1..6]`) with `u_lo` folded into
      // the 15-bit bank word `{u_lo, tag[10:0], ctr[2:0]}` and per-bank 1D FF vectors
      // for `valid`/`u_hi` (eliminating 8R/8W 2D `$mem_v2` arrays) plus explicit RE gating.
      logic                   q_tage_val_rd  [1:6];
      logic [10:0]            q_tage_tag_rd  [1:6];
      logic [2:0]             q_tage_ctr_rd  [1:6];
      logic                   q2_tage_val_rd [1:6];
      logic [10:0]            q2_tage_tag_rd [1:6];
      logic [2:0]             q2_tage_ctr_rd [1:6];
      logic                   u_tage_val_rd  [1:6];
      logic                   u_tage_uhi_rd  [1:6];
      logic                   u_tage_ulo_rd  [1:6];
      logic [10:0]            u_tage_tag_rd  [1:6];
      logic [2:0]             u_tage_ctr_rd  [1:6];
      logic [3:0]             use_alt_on_na_q;
      logic [14:0]            tage_tick_q;
      logic [127:0]           spec_ghr128_q;
      logic [15:0]            spec_phr16_q;

      // Loop Predictor (packed FF vectors prevent bogus 65R/67W $mem_v2 inference)
      logic [WT_LP_N-1:0]                   lp_valid;
      logic [WT_LP_N-1:0]                   lp_dir_q;
      logic [WT_LP_N-1:0][WT_LP_TAG_W-1:0]  lp_tag;
      logic [WT_LP_N-1:0][9:0]              lp_past_iter;
      logic [WT_LP_N-1:0][9:0]              lp_arch_iter;
      logic [WT_LP_N-1:0][9:0]              lp_spec_iter;
      logic [WT_LP_N-1:0][1:0]              lp_conf;

      // 3-table Statistical Corrector (SC): 3 x WT_SC_N (bias, short, medium)
      logic [WT_SC_N-1:0]     sc_valid0, sc_valid1, sc_valid2;
      logic signed [5:0]      sc_ctr0 [0:WT_SC_N-1];
      logic signed [5:0]      sc_ctr1 [0:WT_SC_N-1];
      logic signed [5:0]      sc_ctr2 [0:WT_SC_N-1];
      logic [6:0]             sc_thresh_q;

      // 2-Way BTB (Way 1)
      logic [XLEN-1:0]        btb_w1_tag    [BTB_ENTRIES];
      logic [XLEN-1:0]        btb_w1_target [BTB_ENTRIES];
      logic [1:0]             btb_w1_kind   [BTB_ENTRIES];
      logic [BTB_ENTRIES-1:0] btb_w1_valid;
      logic [BTB_ENTRIES-1:0] btb_lru_q;

      // 3-table Tagged ITTAGE indirect target predictor
      logic [WT_ITT0_N-1:0]   itt_valid0;
      logic [15:0]            itt_tag0 [0:WT_ITT0_N-1];
      logic [XLEN-1:0]        itt_tgt0 [0:WT_ITT0_N-1];
      logic [WT_ITT12_N-1:0]  itt_valid1, itt_u1;
      logic [15:0]            itt_tag1 [0:WT_ITT12_N-1];
      logic [XLEN-1:0]        itt_tgt1 [0:WT_ITT12_N-1];
      logic [WT_ITT12_N-1:0]  itt_valid2, itt_u2;
      logic [15:0]            itt_tag2 [0:WT_ITT12_N-1];
      logic [XLEN-1:0]        itt_tgt2 [0:WT_ITT12_N-1];
      logic [9:0]             itt_tick_q;

      assign o_spec_ghr    = spec_ghr128_q[11:0];
      assign o_spec_ghr32  = spec_ghr128_q[31:0];
      assign o_spec_ghr64  = spec_ghr128_q[63:0];
      assign o_spec_ghr_hi = spec_ghr128_q[127:64];
      assign o_spec_phr16  = spec_phr16_q;

      logic [127:0] eff_upd_ghr128;
      assign eff_upd_ghr128 = {upd_ghr_hi_i,
                               (use_ghr64_i ? upd_ghr64_i
                                            : (use_ghr32_i ? {32'd0, upd_ghr32_i}
                                                           : {52'd0, upd_ghr_i}))};

      // 2-way BTB lookup
      logic btb_w1_match;
      assign btb_w1_match  = q_btb_idx_ok && btb_w1_valid[q_btb_idx] &&
                             (btb_w1_tag[q_btb_idx] == q_pc) &&
                             (btb_w1_kind[q_btb_idx] == q_kind);
      assign btb_w1_hit_w    = btb_w1_match;
      assign btb_w1_target_w = btb_w1_target[q_btb_idx];

      // Explicit read-enable (RE) gating controls across TAGE / ITTAGE / SC tables
      logic wt_upd_en_c;
      logic q_tage_re_c, q2_tage_re_c, u_tage_re_c;
      logic q_itt_re_c, u_itt_re_c;
      logic q_sc_re_c, q2_sc_re_c, u_sc_re_c;
      assign wt_upd_en_c  = !rst && upd_valid && !upd_lp_only_i && !flush && upd_is_branch;
      assign q_tage_re_c  = q_valid;
      assign q2_tage_re_c = q2_valid_i;
      assign u_tage_re_c  = wt_upd_en_c;
      assign q_itt_re_c   = q_valid && q_is_indir_i;
      assign u_itt_re_c   = !rst && upd_valid && !upd_lp_only_i && !flush && upd_is_indir_i;
      assign q_sc_re_c    = q_valid;
      assign q2_sc_re_c   = q2_valid_i;
      assign u_sc_re_c    = wt_upd_en_c;

      // 3-table Tagged ITTAGE lookup (RE-gated by q_itt_re_c)
      /* verilator lint_off UNUSEDSIGNAL */
      logic [7:0]             q_itt_raw0;
      logic [6:0]             q_itt_raw1, q_itt_raw2;
      /* verilator lint_on UNUSEDSIGNAL */
      logic [WT_ITT0_W-1:0]   q_itt_idx0, q_itt_raddr0;
      logic [WT_ITT12_W-1:0]  q_itt_idx1, q_itt_idx2, q_itt_raddr1, q_itt_raddr2;
      logic [15:0]            q_itt_tag0, q_itt_tag1, q_itt_tag2;
      logic                   q_itt_hit0, q_itt_hit1, q_itt_hit2;
      assign q_itt_raw0 = q_pc[8:1] ^ spec_ghr128_q[7:0] ^ spec_phr16_q[7:0];
      assign q_itt_raw1 = q_pc[7:1] ^ spec_ghr128_q[6:0] ^ spec_ghr128_q[13:7] ^
                          spec_ghr128_q[20:14] ^ spec_phr16_q[6:0];
      assign q_itt_raw2 = q_pc[7:1] ^ spec_ghr128_q[27:21] ^ spec_ghr128_q[48:42] ^
                          spec_ghr128_q[69:63] ^ spec_ghr128_q[90:84] ^ spec_phr16_q[13:7];
      assign q_itt_idx0 = WIDE_PRED ? q_itt_raw0[WT_ITT0_W-1:0]
                                    : (q_itt_raw0[WT_ITT0_W-1:0] ^ {{(WT_ITT0_W-1){1'b0}}, q_itt_raw0[7]});
      assign q_itt_idx1 = WIDE_PRED ? q_itt_raw1[WT_ITT12_W-1:0]
                                    : (q_itt_raw1[WT_ITT12_W-1:0] ^ {{(WT_ITT12_W-1){1'b0}}, q_itt_raw1[6]});
      assign q_itt_idx2 = WIDE_PRED ? q_itt_raw2[WT_ITT12_W-1:0]
                                    : (q_itt_raw2[WT_ITT12_W-1:0] ^ {{(WT_ITT12_W-1){1'b0}}, q_itt_raw2[6]});
      assign q_itt_raddr0 = q_itt_re_c ? q_itt_idx0 : '0;
      assign q_itt_raddr1 = q_itt_re_c ? q_itt_idx1 : '0;
      assign q_itt_raddr2 = q_itt_re_c ? q_itt_idx2 : '0;
      assign q_itt_tag0 = q_pc[16:1] ^ q_pc[32:17] ^ spec_ghr128_q[15:0] ^ spec_phr16_q;
      assign q_itt_tag1 = q_pc[16:1] ^ q_pc[32:17] ^ spec_ghr128_q[31:16] ^
                          spec_ghr128_q[15:0] ^ {spec_phr16_q[7:0], spec_phr16_q[15:8]};
      assign q_itt_tag2 = q_pc[16:1] ^ spec_ghr128_q[63:48] ^ spec_ghr128_q[95:80] ^
                          spec_ghr128_q[127:112] ^ spec_phr16_q;
      assign q_itt_hit0 = q_itt_re_c && itt_valid0[q_itt_raddr0] &&
                          (itt_tag0[q_itt_raddr0] == q_itt_tag0);
      assign q_itt_hit1 = q_itt_re_c && itt_valid1[q_itt_raddr1] &&
                          (itt_tag1[q_itt_raddr1] == q_itt_tag1);
      assign q_itt_hit2 = q_itt_re_c && itt_valid2[q_itt_raddr2] &&
                          (itt_tag2[q_itt_raddr2] == q_itt_tag2);
      assign ibtb_hit_w    = q_itt_hit2 || q_itt_hit1 || q_itt_hit0;
      assign ibtb_target_w = !q_itt_re_c ? {XLEN{1'b0}}
                           : (q_itt_hit2 ? itt_tgt2[q_itt_raddr2]
                           : (q_itt_hit1 ? itt_tgt1[q_itt_raddr1] : itt_tgt0[q_itt_raddr0]));

      // 2-way BTB replacement/update select
      logic [1:0] u_kind;
      logic       u_w0_match, u_w1_match, upd_btb_w0_sel, upd_btb_w1_sel;
      assign u_kind     = {upd_is_jump, upd_is_return};
      assign u_w0_match = btb_valid[u_btb_idx] && (btb_tag[u_btb_idx] == upd_pc) && (btb_kind[u_btb_idx] == u_kind);
      assign u_w1_match = btb_w1_valid[u_btb_idx] && (btb_w1_tag[u_btb_idx] == upd_pc) && (btb_w1_kind[u_btb_idx] == u_kind);
      assign upd_btb_w0_sel = u_w0_match || (!u_w1_match && (!btb_valid[u_btb_idx] || (btb_w1_valid[u_btb_idx] && !btb_lru_q[u_btb_idx])));
      assign upd_btb_w1_sel = !upd_btb_w0_sel;
      assign tage_btb_w0_sel = upd_btb_w0_sel;

      // 3-table ITTAGE update lookup (RE-gated by u_itt_re_c)
      /* verilator lint_off UNUSEDSIGNAL */
      logic [7:0]             u_itt_raw0;
      logic [6:0]             u_itt_raw1, u_itt_raw2;
      /* verilator lint_on UNUSEDSIGNAL */
      logic [WT_ITT0_W-1:0]   u_itt_idx0, u_itt_raddr0;
      logic [WT_ITT12_W-1:0]  u_itt_idx1, u_itt_idx2, u_itt_raddr1, u_itt_raddr2;
      logic [15:0]            u_itt_tag0, u_itt_tag1, u_itt_tag2;
      logic                   u_itt_hit0, u_itt_hit1, u_itt_hit2;
      logic [1:0]             u_itt_prov;
      assign u_itt_raw0 = upd_pc[8:1] ^ eff_upd_ghr128[7:0] ^ upd_phr16_i[7:0];
      assign u_itt_raw1 = upd_pc[7:1] ^ eff_upd_ghr128[6:0] ^ eff_upd_ghr128[13:7] ^
                          eff_upd_ghr128[20:14] ^ upd_phr16_i[6:0];
      assign u_itt_raw2 = upd_pc[7:1] ^ eff_upd_ghr128[27:21] ^ eff_upd_ghr128[48:42] ^
                          eff_upd_ghr128[69:63] ^ eff_upd_ghr128[90:84] ^ upd_phr16_i[13:7];
      assign u_itt_idx0 = WIDE_PRED ? u_itt_raw0[WT_ITT0_W-1:0]
                                    : (u_itt_raw0[WT_ITT0_W-1:0] ^ {{(WT_ITT0_W-1){1'b0}}, u_itt_raw0[7]});
      assign u_itt_idx1 = WIDE_PRED ? u_itt_raw1[WT_ITT12_W-1:0]
                                    : (u_itt_raw1[WT_ITT12_W-1:0] ^ {{(WT_ITT12_W-1){1'b0}}, u_itt_raw1[6]});
      assign u_itt_idx2 = WIDE_PRED ? u_itt_raw2[WT_ITT12_W-1:0]
                                    : (u_itt_raw2[WT_ITT12_W-1:0] ^ {{(WT_ITT12_W-1){1'b0}}, u_itt_raw2[6]});
      assign u_itt_raddr0 = u_itt_re_c ? u_itt_idx0 : '0;
      assign u_itt_raddr1 = u_itt_re_c ? u_itt_idx1 : '0;
      assign u_itt_raddr2 = u_itt_re_c ? u_itt_idx2 : '0;
      assign u_itt_tag0 = upd_pc[16:1] ^ upd_pc[32:17] ^ eff_upd_ghr128[15:0] ^ upd_phr16_i;
      assign u_itt_tag1 = upd_pc[16:1] ^ upd_pc[32:17] ^ eff_upd_ghr128[31:16] ^
                          eff_upd_ghr128[15:0] ^ {upd_phr16_i[7:0], upd_phr16_i[15:8]};
      assign u_itt_tag2 = upd_pc[16:1] ^ eff_upd_ghr128[63:48] ^ eff_upd_ghr128[95:80] ^
                          eff_upd_ghr128[127:112] ^ upd_phr16_i;
      assign u_itt_hit0 = u_itt_re_c && itt_valid0[u_itt_raddr0] && (itt_tag0[u_itt_raddr0] == u_itt_tag0);
      assign u_itt_hit1 = u_itt_re_c && itt_valid1[u_itt_raddr1] && (itt_tag1[u_itt_raddr1] == u_itt_tag1);
      assign u_itt_hit2 = u_itt_re_c && itt_valid2[u_itt_raddr2] && (itt_tag2[u_itt_raddr2] == u_itt_tag2);
      assign u_itt_prov = u_itt_hit2 ? 2'd3 : (u_itt_hit1 ? 2'd2 : (u_itt_hit0 ? 2'd1 : 2'd0));

      // Primary query: 6-table TAGE (RE-gated by q_tage_re_c)
      logic [WT_TAGE_W-1:0] q_idx [1:6];
      logic [10:0]          q_tag [1:6];
      logic [6:1]           q_hit;
      for (genvar gt = 1; gt <= 6; gt++) begin : g_wq_idx
        assign q_idx[gt] = wt_index(gt, q_pc[29:1], spec_ghr128_q, spec_phr16_q);
        assign q_tag[gt] = wt_tag_fn(gt, q_pc[31:1], spec_ghr128_q, spec_phr16_q);
        assign q_hit[gt] = q_tage_re_c && q_tage_val_rd[gt] && (q_tage_tag_rd[gt] == q_tag[gt]);
      end

      logic [2:0] q_prov_id, q_alt_id, q_prov_ctr;
      logic       q_alt_pred, q_prov_weak, q_tage_base_dir;
      always_comb begin
        logic q_alt_bit;
        q_prov_id  = 3'd0;
        q_alt_id   = 3'd0;
        q_prov_ctr = 3'd4;
        q_alt_bit  = 1'b1;
        for (int t = 6; t >= 1; t--) begin
          if (q_hit[t]) begin
            if (q_prov_id == 3'd0) begin
              q_prov_id  = 3'(t);
              q_prov_ctr = q_tage_ctr_rd[t];
            end else if (q_alt_id == 3'd0) begin
              q_alt_id  = 3'(t);
              q_alt_bit = q_tage_ctr_rd[t][2];
            end
          end
        end
        q_alt_pred      = (q_alt_id != 3'd0) ? q_alt_bit : bpu_entry_taken;
        q_prov_weak     = (q_prov_ctr == 3'd3) || (q_prov_ctr == 3'd4);
        q_tage_base_dir = (q_prov_id == 3'd0) ? bpu_entry_taken
                        : ((q_prov_weak && use_alt_on_na_q[3]) ? q_alt_pred : q_prov_ctr[2]);
      end

      // Primary query: Loop Predictor
      logic [WT_LP_W-1:0]     q_lp_idx;
      logic [WT_LP_TAG_W-1:0] q_lp_tag;
      logic                   q_lp_hit, q_lp_taken;
      assign q_lp_idx   = q_pc[WT_LP_W:1];
      assign q_lp_tag   = q_pc[19:WT_LP_W+1];
      assign q_lp_hit   = q_valid && lp_valid[q_lp_idx] && (lp_tag[q_lp_idx] == q_lp_tag) &&
                          (lp_conf[q_lp_idx] >= 2'd2) && (lp_past_iter[q_lp_idx] >= 10'd2);
      assign q_lp_taken = (lp_spec_iter[q_lp_idx] == lp_past_iter[q_lp_idx])
                        ? !lp_dir_q[q_lp_idx] : lp_dir_q[q_lp_idx];

      // Primary query: 3-table Statistical Corrector (RE-gated by q_sc_re_c)
      /* verilator lint_off UNUSEDSIGNAL */
      logic [7:0]           q_sc_raw0, q_sc_raw1, q_sc_raw2;
      /* verilator lint_on UNUSEDSIGNAL */
      logic [WT_SC_W-1:0]   q_sc_idx0, q_sc_idx1, q_sc_idx2;
      logic [WT_SC_W-1:0]   q_sc_raddr0, q_sc_raddr1, q_sc_raddr2;
      logic signed [7:0]    q_sc_sum;
      logic [7:0]           q_sc_abs;
      logic                 q_sc_any_v, q_sc_low_conf, q_sc_dir, q_sc_override;
      assign q_sc_raw0   = q_pc[8:1] ^ {4'd0, spec_ghr128_q[3:0]} ^ {spec_ghr128_q[3:0], 4'd0};
      assign q_sc_raw1   = q_pc[8:1] ^ spec_ghr128_q[7:0] ^ spec_phr16_q[7:0];
      assign q_sc_raw2   = q_pc[8:1] ^ spec_ghr128_q[15:8] ^ spec_ghr128_q[7:0] ^ spec_phr16_q[15:8];
      assign q_sc_idx0   = q_sc_raw0[WT_SC_W-1:0];
      assign q_sc_idx1   = q_sc_raw1[WT_SC_W-1:0];
      assign q_sc_idx2   = q_sc_raw2[WT_SC_W-1:0];
      assign q_sc_raddr0 = q_sc_re_c ? q_sc_idx0 : '0;
      assign q_sc_raddr1 = q_sc_re_c ? q_sc_idx1 : '0;
      assign q_sc_raddr2 = q_sc_re_c ? q_sc_idx2 : '0;
      always_comb begin
        logic signed [7:0] s0, s1, s2;
        s0 = (q_sc_re_c && sc_valid0[q_sc_raddr0]) ? {{2{sc_ctr0[q_sc_raddr0][5]}}, sc_ctr0[q_sc_raddr0]} : 8'sd0;
        s1 = (q_sc_re_c && sc_valid1[q_sc_raddr1]) ? {{2{sc_ctr1[q_sc_raddr1][5]}}, sc_ctr1[q_sc_raddr1]} : 8'sd0;
        s2 = (q_sc_re_c && sc_valid2[q_sc_raddr2]) ? {{2{sc_ctr2[q_sc_raddr2][5]}}, sc_ctr2[q_sc_raddr2]} : 8'sd0;
        q_sc_sum = s0 + s1 + s2;
      end
      assign q_sc_abs      = q_sc_sum[7] ? (~q_sc_sum + 8'd1) : q_sc_sum;
      assign q_sc_dir      = !q_sc_sum[7];
      assign q_sc_any_v    = q_sc_re_c &&
                             (sc_valid0[q_sc_raddr0] || sc_valid1[q_sc_raddr1] || sc_valid2[q_sc_raddr2]);
      assign q_sc_low_conf = (q_prov_id == 3'd0) || (q_prov_ctr == 3'd3) || (q_prov_ctr == 3'd4);
      assign q_sc_override = !q_lp_hit && q_sc_any_v && q_sc_low_conf &&
                             (q_sc_abs >= {1'b0, sc_thresh_q}) &&
                             (q_sc_dir != q_tage_base_dir);

      assign tage_dir_valid = q_valid && (q_lp_hit || q_sc_override || (q_prov_id != 3'd0));
      assign tage_dir_taken = q_lp_hit ? q_lp_taken
                            : (q_sc_override ? q_sc_dir : q_tage_base_dir);

      // 2nd-branch query (q2): 6-table TAGE + LP + 3-table SC (RE-gated by q2_tage_re_c / q2_sc_re_c)
      logic [127:0] q2_ghr128_c;
      logic [15:0]  q2_phr16_c;
      assign q2_ghr128_c = {spec_ghr128_q[126:0], q2_br1_taken_i};
      assign q2_phr16_c  = q2_br1_taken_i ? {spec_phr16_q[14:0], q_pc[2] ^ q_pc[1]} : spec_phr16_q;

      logic [WT_TAGE_W-1:0]   q2_idx [1:6];
      logic [10:0]            q2_tag [1:6];
      logic [6:1]             q2_hit;
      for (genvar gt2 = 1; gt2 <= 6; gt2++) begin : g_wq2_idx
        assign q2_idx[gt2] = wt_index(gt2, q2_pc_i[29:1], q2_ghr128_c, q2_phr16_c);
        assign q2_tag[gt2] = wt_tag_fn(gt2, q2_pc_i[31:1], q2_ghr128_c, q2_phr16_c);
        assign q2_hit[gt2] = q2_tage_re_c && q2_tage_val_rd[gt2] && (q2_tage_tag_rd[gt2] == q2_tag[gt2]);
      end

      logic [2:0]             q2_prov_id, q2_alt_id, q2_prov_ctr;
      logic                   q2_alt_pred, q2_prov_weak, q2_tage_base_dir;
      logic [WT_LP_W-1:0]     q2_lp_idx;
      logic [WT_LP_TAG_W-1:0] q2_lp_tag;
      logic                   q2_lp_hit, q2_lp_taken;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [7:0]             q2_sc_raw0, q2_sc_raw1, q2_sc_raw2;
      /* verilator lint_on UNUSEDSIGNAL */
      logic [WT_SC_W-1:0]     q2_sc_idx0, q2_sc_idx1, q2_sc_idx2;
      logic [WT_SC_W-1:0]     q2_sc_raddr0, q2_sc_raddr1, q2_sc_raddr2;
      logic signed [7:0]      q2_sc_sum;
      logic [7:0]             q2_sc_abs;
      logic                   q2_sc_any_v, q2_sc_low_conf, q2_sc_dir, q2_sc_override;

      assign q2_lp_idx   = q2_pc_i[WT_LP_W:1];
      assign q2_lp_tag   = q2_pc_i[19:WT_LP_W+1];
      assign q2_lp_hit   = q2_valid_i && lp_valid[q2_lp_idx] && (lp_tag[q2_lp_idx] == q2_lp_tag) &&
                           (lp_conf[q2_lp_idx] >= 2'd2) && (lp_past_iter[q2_lp_idx] >= 10'd2);
      assign q2_lp_taken = (lp_spec_iter[q2_lp_idx] == lp_past_iter[q2_lp_idx])
                         ? !lp_dir_q[q2_lp_idx] : lp_dir_q[q2_lp_idx];

      assign q2_sc_raw0   = q2_pc_i[8:1] ^ {4'd0, q2_ghr128_c[3:0]} ^ {q2_ghr128_c[3:0], 4'd0};
      assign q2_sc_raw1   = q2_pc_i[8:1] ^ q2_ghr128_c[7:0] ^ q2_phr16_c[7:0];
      assign q2_sc_raw2   = q2_pc_i[8:1] ^ q2_ghr128_c[15:8] ^ q2_ghr128_c[7:0] ^ q2_phr16_c[15:8];
      assign q2_sc_idx0   = q2_sc_raw0[WT_SC_W-1:0];
      assign q2_sc_idx1   = q2_sc_raw1[WT_SC_W-1:0];
      assign q2_sc_idx2   = q2_sc_raw2[WT_SC_W-1:0];
      assign q2_sc_raddr0 = q2_sc_re_c ? q2_sc_idx0 : '0;
      assign q2_sc_raddr1 = q2_sc_re_c ? q2_sc_idx1 : '0;
      assign q2_sc_raddr2 = q2_sc_re_c ? q2_sc_idx2 : '0;

      always_comb begin
        logic signed [7:0] s0, s1, s2;
        logic q2_alt_bit;
        q2_prov_id  = 3'd0;
        q2_alt_id   = 3'd0;
        q2_prov_ctr = 3'd4;
        q2_alt_bit  = 1'b1;
        for (int t = 6; t >= 1; t--) begin
          if (q2_hit[t]) begin
            if (q2_prov_id == 3'd0) begin
              q2_prov_id  = 3'(t);
              q2_prov_ctr = q2_tage_ctr_rd[t];
            end else if (q2_alt_id == 3'd0) begin
              q2_alt_id  = 3'(t);
              q2_alt_bit = q2_tage_ctr_rd[t][2];
            end
          end
        end
        q2_alt_pred      = (q2_alt_id != 3'd0) ? q2_alt_bit : q2_bpu_taken_c;
        q2_prov_weak     = (q2_prov_ctr == 3'd3) || (q2_prov_ctr == 3'd4);
        q2_tage_base_dir = (q2_prov_id == 3'd0) ? q2_bpu_taken_c
                         : ((q2_prov_weak && use_alt_on_na_q[3]) ? q2_alt_pred : q2_prov_ctr[2]);

        s0 = (q2_sc_re_c && sc_valid0[q2_sc_raddr0]) ? {{2{sc_ctr0[q2_sc_raddr0][5]}}, sc_ctr0[q2_sc_raddr0]} : 8'sd0;
        s1 = (q2_sc_re_c && sc_valid1[q2_sc_raddr1]) ? {{2{sc_ctr1[q2_sc_raddr1][5]}}, sc_ctr1[q2_sc_raddr1]} : 8'sd0;
        s2 = (q2_sc_re_c && sc_valid2[q2_sc_raddr2]) ? {{2{sc_ctr2[q2_sc_raddr2][5]}}, sc_ctr2[q2_sc_raddr2]} : 8'sd0;
        q2_sc_sum      = s0 + s1 + s2;
        q2_sc_abs      = q2_sc_sum[7] ? (~q2_sc_sum + 8'd1) : q2_sc_sum;
        q2_sc_dir      = !q2_sc_sum[7];
        q2_sc_any_v    = q2_sc_re_c &&
                         (sc_valid0[q2_sc_raddr0] || sc_valid1[q2_sc_raddr1] || sc_valid2[q2_sc_raddr2]);
        q2_sc_low_conf = (q2_prov_id == 3'd0) || (q2_prov_ctr == 3'd3) || (q2_prov_ctr == 3'd4);
        q2_sc_override = !q2_lp_hit && q2_sc_any_v && q2_sc_low_conf &&
                         (q2_sc_abs >= {1'b0, sc_thresh_q}) &&
                         (q2_sc_dir != q2_tage_base_dir);

        tage2_dir_valid = q2_valid_i && (q2_lp_hit || q2_sc_override || (q2_prov_id != 3'd0));
        tage2_dir_taken = q2_lp_hit ? q2_lp_taken
                        : (q2_sc_override ? q2_sc_dir : q2_tage_base_dir);
      end

      // Update path: 6-table TAGE + LP + 3-table SC (RE-gated by u_tage_re_c / u_sc_re_c)
      logic [WT_TAGE_W-1:0] u_idx [1:6];
      logic [10:0]          u_tag [1:6];
      logic [6:1]           u_hit;
      for (genvar gu = 1; gu <= 6; gu++) begin : g_wu_idx
        assign u_idx[gu] = wt_index(gu, upd_pc[29:1], eff_upd_ghr128, upd_phr16_i);
        assign u_tag[gu] = wt_tag_fn(gu, upd_pc[31:1], eff_upd_ghr128, upd_phr16_i);
        assign u_hit[gu] = u_tage_re_c && u_tage_val_rd[gu] && (u_tage_tag_rd[gu] == u_tag[gu]);
      end

      logic [2:0] u_prov_id, u_alt_id, u_prov_ctr, u_alloc_tbl;
      logic       u_alt_pred, u_prov_weak, u_tage_base_dir;
      always_comb begin
        logic u_alt_bit;
        u_prov_id   = 3'd0;
        u_alt_id    = 3'd0;
        u_prov_ctr  = 3'd4;
        u_alt_bit   = 1'b1;
        u_alloc_tbl = 3'd0;
        for (int t = 6; t >= 1; t--) begin
          if (u_hit[t]) begin
            if (u_prov_id == 3'd0) begin
              u_prov_id  = 3'(t);
              u_prov_ctr = u_tage_ctr_rd[t];
            end else if (u_alt_id == 3'd0) begin
              u_alt_id  = 3'(t);
              u_alt_bit = u_tage_ctr_rd[t][2];
            end
          end
        end
        for (int t = 1; t <= 6; t++) begin
          if ((3'(t) > u_prov_id) && (u_alloc_tbl == 3'd0)) begin
            if (!u_tage_val_rd[t] ||
                ({u_tage_uhi_rd[t], u_tage_ulo_rd[t]} == 2'b00)) begin
              u_alloc_tbl = 3'(t);
            end
          end
        end
        u_alt_pred      = (u_alt_id != 3'd0) ? u_alt_bit : bpu_ctr[u_bpu_idx][1];
        u_prov_weak     = (u_prov_ctr == 3'd3) || (u_prov_ctr == 3'd4);
        u_tage_base_dir = (u_prov_id == 3'd0) ? bpu_ctr[u_bpu_idx][1]
                        : ((u_prov_weak && use_alt_on_na_q[3]) ? u_alt_pred : u_prov_ctr[2]);
      end

      logic [WT_LP_W-1:0]     u_lp_idx;
      logic [WT_LP_TAG_W-1:0] u_lp_tag;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [7:0]             u_sc_raw0, u_sc_raw1, u_sc_raw2;
      /* verilator lint_on UNUSEDSIGNAL */
      logic [WT_SC_W-1:0]     u_sc_idx0, u_sc_idx1, u_sc_idx2;
      logic [WT_SC_W-1:0]     u_sc_raddr0, u_sc_raddr1, u_sc_raddr2;
      logic signed [7:0]      u_sc_sum;
      logic [7:0]             u_sc_abs;
      logic                   u_sc_dir;
      assign u_lp_idx    = upd_pc[WT_LP_W:1];
      assign u_lp_tag    = upd_pc[19:WT_LP_W+1];
      assign u_sc_raw0   = upd_pc[8:1] ^ {4'd0, eff_upd_ghr128[3:0]} ^ {eff_upd_ghr128[3:0], 4'd0};
      assign u_sc_raw1   = upd_pc[8:1] ^ eff_upd_ghr128[7:0] ^ upd_phr16_i[7:0];
      assign u_sc_raw2   = upd_pc[8:1] ^ eff_upd_ghr128[15:8] ^ eff_upd_ghr128[7:0] ^ upd_phr16_i[15:8];
      assign u_sc_idx0   = u_sc_raw0[WT_SC_W-1:0];
      assign u_sc_idx1   = u_sc_raw1[WT_SC_W-1:0];
      assign u_sc_idx2   = u_sc_raw2[WT_SC_W-1:0];
      assign u_sc_raddr0 = u_sc_re_c ? u_sc_idx0 : '0;
      assign u_sc_raddr1 = u_sc_re_c ? u_sc_idx1 : '0;
      assign u_sc_raddr2 = u_sc_re_c ? u_sc_idx2 : '0;
      always_comb begin
        logic signed [7:0] s0, s1, s2;
        s0 = (u_sc_re_c && sc_valid0[u_sc_raddr0]) ? {{2{sc_ctr0[u_sc_raddr0][5]}}, sc_ctr0[u_sc_raddr0]} : 8'sd0;
        s1 = (u_sc_re_c && sc_valid1[u_sc_raddr1]) ? {{2{sc_ctr1[u_sc_raddr1][5]}}, sc_ctr1[u_sc_raddr1]} : 8'sd0;
        s2 = (u_sc_re_c && sc_valid2[u_sc_raddr2]) ? {{2{sc_ctr2[u_sc_raddr2][5]}}, sc_ctr2[u_sc_raddr2]} : 8'sd0;
        u_sc_sum = s0 + s1 + s2;
      end
      assign u_sc_abs = u_sc_sum[7] ? (~u_sc_sum + 8'd1) : u_sc_sum;
      assign u_sc_dir = !u_sc_sum[7];

      always_ff @(posedge clk) begin
        if (rst) begin
          spec_ghr128_q   <= 128'd0;
          spec_phr16_q    <= 16'd0;
          use_alt_on_na_q <= 4'd8;
          tage_tick_q     <= 15'd0;
          itt_tick_q      <= 10'd0;
          sc_thresh_q     <= 7'd36;
          btb_lru_q       <= {BTB_ENTRIES{1'b0}};
          lp_dir_q        <= {WT_LP_N{1'b0}};
          btb_w1_valid <= {BTB_ENTRIES{1'b0}};
          itt_valid0   <= {WT_ITT0_N{1'b0}};
          itt_valid1   <= {WT_ITT12_N{1'b0}};
          itt_u1       <= {WT_ITT12_N{1'b0}};
          itt_valid2   <= {WT_ITT12_N{1'b0}};
          itt_u2       <= {WT_ITT12_N{1'b0}};
          lp_valid     <= {WT_LP_N{1'b0}};
          sc_valid0    <= {WT_SC_N{1'b0}};
          sc_valid1    <= {WT_SC_N{1'b0}};
          sc_valid2    <= {WT_SC_N{1'b0}};
        end else begin
          // GHR & PHR maintenance
          if (ghr_recover_i) begin
            if (upd_valid && upd_is_branch) begin
              spec_ghr128_q <= {eff_upd_ghr128[126:0], upd_taken};
              spec_phr16_q  <= upd_taken ? {upd_phr16_i[14:0], upd_pc[2] ^ upd_pc[1]} : upd_phr16_i;
            end else begin
              spec_ghr128_q <= eff_upd_ghr128;
              spec_phr16_q  <= upd_phr16_i;
            end
          end else if (spec_br_valid_i && spec_br2_valid_i) begin
            spec_ghr128_q <= {spec_ghr128_q[125:0], spec_br_taken_i, spec_br2_taken_i};
            if (spec_br_taken_i && spec_br2_taken_i) begin
              spec_phr16_q <= {spec_phr16_q[13:0], q_pc[2] ^ q_pc[1], q2_pc_i[2] ^ q2_pc_i[1]};
            end else if (spec_br_taken_i) begin
              spec_phr16_q <= {spec_phr16_q[14:0], q_pc[2] ^ q_pc[1]};
            end else if (spec_br2_taken_i) begin
              spec_phr16_q <= {spec_phr16_q[14:0], q2_pc_i[2] ^ q2_pc_i[1]};
            end
          end else if (spec_br_valid_i) begin
            spec_ghr128_q <= {spec_ghr128_q[126:0], spec_br_taken_i};
            spec_phr16_q  <= spec_br_taken_i ? {spec_phr16_q[14:0], q_pc[2] ^ q_pc[1]} : spec_phr16_q;
          end

          // 2-way BTB way-1 & LRU update
          if (upd_writes_btb && !upd_lp_only_i && u_btb_idx_ok && !flush) begin
            if (upd_btb_w1_sel) begin
              btb_w1_tag[u_btb_idx]    <= upd_pc;
              btb_w1_target[u_btb_idx] <= upd_target;
              btb_w1_kind[u_btb_idx]   <= u_kind;
              btb_w1_valid[u_btb_idx]  <= 1'b1;
              btb_lru_q[u_btb_idx]     <= 1'b0;
            end else begin
              btb_lru_q[u_btb_idx]     <= 1'b1;
            end
          end

          // 3-table Tagged ITTAGE update
          if (upd_valid && !upd_lp_only_i && !flush && upd_is_indir_i) begin
            itt_tick_q <= itt_tick_q + 10'd1;
            if (itt_tick_q == 10'h3ff) begin
              itt_u1 <= {WT_ITT12_N{1'b0}};
              itt_u2 <= {WT_ITT12_N{1'b0}};
            end
            case (u_itt_prov)
              2'd1: begin
                itt_tgt0[u_itt_idx0] <= upd_target;
              end
              2'd2: begin
                itt_tgt1[u_itt_idx1] <= upd_target;
                itt_u1[u_itt_idx1]   <= !upd_mispred_i;
              end
              2'd3: begin
                itt_tgt2[u_itt_idx2] <= upd_target;
                itt_u2[u_itt_idx2]   <= !upd_mispred_i;
              end
              default: ;
            endcase
            if (u_itt_prov == 2'd0) begin
              itt_valid0[u_itt_idx0] <= 1'b1;
              itt_tag0[u_itt_idx0]   <= u_itt_tag0;
              itt_tgt0[u_itt_idx0]   <= upd_target;
            end else if (upd_mispred_i) begin
              if ((u_itt_prov == 2'd1) && (!itt_valid1[u_itt_idx1] || !itt_u1[u_itt_idx1])) begin
                itt_valid1[u_itt_idx1] <= 1'b1;
                itt_tag1[u_itt_idx1]   <= u_itt_tag1;
                itt_tgt1[u_itt_idx1]   <= upd_target;
                itt_u1[u_itt_idx1]     <= 1'b0;
              end else if ((u_itt_prov < 2'd3) && (!itt_valid2[u_itt_idx2] || !itt_u2[u_itt_idx2])) begin
                itt_valid2[u_itt_idx2] <= 1'b1;
                itt_tag2[u_itt_idx2]   <= u_itt_tag2;
                itt_tgt2[u_itt_idx2]   <= upd_target;
                itt_u2[u_itt_idx2]     <= 1'b0;
              end else begin
                if (u_itt_prov < 2'd2) itt_u1[u_itt_idx1] <= 1'b0;
                if (u_itt_prov < 2'd3) itt_u2[u_itt_idx2] <= 1'b0;
              end
            end
          end

          // Speculative Loop Predictor tracking (supports 1 or 2 branches per packet)
          if (ghr_recover_i) begin
            for (int i = 0; i < WT_LP_N; i++) begin
              if (lp_valid[i]) lp_spec_iter[i] <= lp_arch_iter[i];
            end
          end else begin
            if (spec_br_valid_i && lp_valid[q_lp_idx] && (lp_tag[q_lp_idx] == q_lp_tag)) begin
              if (spec_br_taken_i != lp_dir_q[q_lp_idx]) begin
                lp_spec_iter[q_lp_idx] <= 10'd0;
              end else if (lp_spec_iter[q_lp_idx] < 10'd1020) begin
                lp_spec_iter[q_lp_idx] <= lp_spec_iter[q_lp_idx] + 10'd1;
              end
            end
            if (spec_br2_valid_i && lp_valid[q2_lp_idx] && (lp_tag[q2_lp_idx] == q2_lp_tag) &&
                (!spec_br_valid_i || (q2_lp_idx != q_lp_idx))) begin
              if (spec_br2_taken_i != lp_dir_q[q2_lp_idx]) begin
                lp_spec_iter[q2_lp_idx] <= 10'd0;
              end else if (lp_spec_iter[q2_lp_idx] < 10'd1020) begin
                lp_spec_iter[q2_lp_idx] <= lp_spec_iter[q2_lp_idx] + 10'd1;
              end
            end
          end

          // Wave 12C: Architectural Loop Predictor update (ordered at commit; backward branches only)
          if (upd_valid && !flush && upd_is_branch) begin
            if (upd_skip_lp_i) begin
              if (lp_valid[u_lp_idx] && (lp_tag[u_lp_idx] == u_lp_tag)) begin
                lp_spec_iter[u_lp_idx] <= (upd_taken == lp_dir_q[u_lp_idx])
                                        ? (lp_arch_iter[u_lp_idx] + 10'd1) : 10'd0;
              end
            end else begin
              if (!lp_valid[u_lp_idx] || (lp_tag[u_lp_idx] != u_lp_tag)) begin
                if (upd_taken && (upd_target < upd_pc) &&
                    (!lp_valid[u_lp_idx] || (lp_conf[u_lp_idx] == 2'd0))) begin
                  lp_valid[u_lp_idx]     <= 1'b1;
                  lp_tag[u_lp_idx]       <= u_lp_tag;
                  lp_dir_q[u_lp_idx]     <= 1'b1;
                  lp_past_iter[u_lp_idx] <= 10'd0;
                  lp_arch_iter[u_lp_idx] <= 10'd1;
                  lp_spec_iter[u_lp_idx] <= 10'd1;
                  lp_conf[u_lp_idx]      <= 2'd0;
                end
              end else begin
                if (upd_taken == lp_dir_q[u_lp_idx]) begin
                  lp_arch_iter[u_lp_idx] <= lp_arch_iter[u_lp_idx] + 10'd1;
                  if (ghr_recover_i) lp_spec_iter[u_lp_idx] <= lp_arch_iter[u_lp_idx] + 10'd1;
                end else begin
                  if ((lp_arch_iter[u_lp_idx] >= 10'd2) && (lp_past_iter[u_lp_idx] == lp_arch_iter[u_lp_idx])) begin
                    if (lp_conf[u_lp_idx] != 2'd3) lp_conf[u_lp_idx] <= lp_conf[u_lp_idx] + 2'd1;
                  end else if (lp_arch_iter[u_lp_idx] >= 10'd2) begin
                    lp_past_iter[u_lp_idx] <= lp_arch_iter[u_lp_idx];
                    lp_conf[u_lp_idx]      <= 2'd1;
                  end else begin
                    lp_conf[u_lp_idx]      <= 2'd0;
                  end
                  lp_arch_iter[u_lp_idx] <= 10'd0;
                  if (ghr_recover_i) lp_spec_iter[u_lp_idx] <= 10'd0;
                end
              end
            end
          end

          if (upd_valid && !upd_lp_only_i && !flush && upd_is_branch) begin
            // 3-table Statistical Corrector update & threshold adaptation
            sc_valid0[u_sc_idx0] <= 1'b1;
            sc_ctr0[u_sc_idx0]   <= sc_valid0[u_sc_raddr0]
                                  ? w_sat_ctr6(sc_ctr0[u_sc_raddr0], upd_taken)
                                  : (upd_taken ? 6'sd1 : -6'sd1);
            sc_valid1[u_sc_idx1] <= 1'b1;
            sc_ctr1[u_sc_idx1]   <= sc_valid1[u_sc_raddr1]
                                  ? w_sat_ctr6(sc_ctr1[u_sc_raddr1], upd_taken)
                                  : (upd_taken ? 6'sd1 : -6'sd1);
            sc_valid2[u_sc_idx2] <= 1'b1;
            sc_ctr2[u_sc_idx2]   <= sc_valid2[u_sc_raddr2]
                                  ? w_sat_ctr6(sc_ctr2[u_sc_raddr2], upd_taken)
                                  : (upd_taken ? 6'sd1 : -6'sd1);
            if ((sc_valid0[u_sc_idx0] || sc_valid1[u_sc_idx1] || sc_valid2[u_sc_idx2]) &&
                (u_sc_abs >= {1'b0, sc_thresh_q}) && (u_sc_dir != u_tage_base_dir)) begin
              if (u_sc_dir == upd_taken) begin
                if (sc_thresh_q > 7'd18) sc_thresh_q <= sc_thresh_q - 7'd1;
              end else begin
                if (sc_thresh_q < 7'd80) sc_thresh_q <= sc_thresh_q + 7'd1;
              end
            end

            // Periodic useful-bit aging tick (per-bank u_hi & u_lo updated in g_wt_bank)
            tage_tick_q <= tage_tick_q + 15'd1;

            // Meta-predictor adaptation
            if ((u_prov_id != 3'd0) && u_prov_weak && (u_prov_ctr[2] != u_alt_pred)) begin
              if (u_alt_pred == upd_taken) begin
                if (use_alt_on_na_q != 4'd15) use_alt_on_na_q <= use_alt_on_na_q + 4'd1;
              end else begin
                if (use_alt_on_na_q != 4'd0) use_alt_on_na_q <= use_alt_on_na_q - 4'd1;
              end
            end
          end
        end
      end

      // 6 independent 1D TAGE banks: `bank_mem_q` (WT_TAGE_N x 15b: {u_lo, tag[10:0], ctr[2:0]})
      // + 1D packed FF `bank_valid_q`/`bank_u_hi_q` + explicit RE gating on q / q2 / u ports.
      logic wt_alloc_cond_c;
      logic wt_age_uhi_c;
      assign wt_alloc_cond_c = wt_upd_en_c && upd_mispred_i && (u_prov_id < 3'd6) &&
                               ((u_prov_id == 3'd0) || (u_prov_ctr[2] != upd_taken));
      assign wt_age_uhi_c    = wt_upd_en_c && (tage_tick_q == 15'h7fff);

      for (genvar gt = 1; gt <= 6; gt++) begin : g_wt_bank
        (* ram_style = "block" *) logic [14:0] bank_mem_q [0:WT_TAGE_N-1];
        logic [WT_TAGE_N-1:0] bank_valid_q;
        logic [WT_TAGE_N-1:0] bank_u_hi_q;
        logic [WT_TAGE_W-1:0] q_raddr_c, q2_raddr_c, u_raddr_c;
        logic [14:0]          q_rd_c, q2_rd_c, u_rd_c;
        logic                 do_prov_c, do_prov_u_c, do_alloc_c, do_dec_u_c;
        logic [1:0]           prov_nu_c, dec_du_c;
        logic                 prov_ulo_n_c;

        assign q_raddr_c  = q_tage_re_c  ? q_idx[gt]  : '0;
        assign q2_raddr_c = q2_tage_re_c ? q2_idx[gt] : '0;
        assign u_raddr_c  = u_tage_re_c  ? u_idx[gt]  : '0;

        assign q_rd_c  = q_tage_re_c  ? bank_mem_q[q_raddr_c]  : 15'd0;
        assign q2_rd_c = q2_tage_re_c ? bank_mem_q[q2_raddr_c] : 15'd0;
        assign u_rd_c  = u_tage_re_c  ? bank_mem_q[u_raddr_c]  : 15'd0;

        assign q_tage_val_rd[gt]  = q_tage_re_c  && bank_valid_q[q_raddr_c];
        assign q_tage_tag_rd[gt]  = q_rd_c[13:3];
        assign q_tage_ctr_rd[gt]  = q_rd_c[2:0];

        assign q2_tage_val_rd[gt] = q2_tage_re_c && bank_valid_q[q2_raddr_c];
        assign q2_tage_tag_rd[gt] = q2_rd_c[13:3];
        assign q2_tage_ctr_rd[gt] = q2_rd_c[2:0];

        assign u_tage_val_rd[gt]  = u_tage_re_c  && bank_valid_q[u_raddr_c];
        assign u_tage_uhi_rd[gt]  = u_tage_re_c  && bank_u_hi_q[u_raddr_c];
        assign u_tage_ulo_rd[gt]  = u_rd_c[14];
        assign u_tage_tag_rd[gt]  = u_rd_c[13:3];
        assign u_tage_ctr_rd[gt]  = u_rd_c[2:0];
        /* verilator lint_off UNUSEDSIGNAL */
        logic unused_q_ulo;
        assign unused_q_ulo = q_rd_c[14] ^ q2_rd_c[14];
        /* verilator lint_on UNUSEDSIGNAL */

        assign do_prov_c   = wt_upd_en_c && (u_prov_id == 3'(gt));
        assign do_prov_u_c = do_prov_c && (u_prov_ctr[2] != u_alt_pred);
        assign do_alloc_c  = wt_alloc_cond_c && (u_alloc_tbl == 3'(gt));
        assign do_dec_u_c  = wt_alloc_cond_c && (u_alloc_tbl == 3'd0) && (3'(gt) > u_prov_id);

        assign prov_nu_c    = w_sat_u2({bank_u_hi_q[u_raddr_c], u_rd_c[14]},
                                       (u_prov_ctr[2] == upd_taken));
        assign dec_du_c     = w_sat_u2({bank_u_hi_q[u_raddr_c], u_rd_c[14]}, 1'b0);
        assign prov_ulo_n_c = do_prov_u_c ? prov_nu_c[0] : u_rd_c[14];

        always_ff @(posedge clk) begin : ff_wt_bank_ctrl
          if (rst) begin
            bank_valid_q <= {WT_TAGE_N{1'b0}};
            bank_u_hi_q  <= {WT_TAGE_N{1'b0}};
          end else begin
            if (wt_age_uhi_c) begin
              bank_u_hi_q <= {WT_TAGE_N{1'b0}};
            end
            if (do_prov_u_c) begin
              bank_u_hi_q[u_idx[gt]] <= prov_nu_c[1];
            end
            if (do_alloc_c) begin
              bank_valid_q[u_idx[gt]] <= 1'b1;
              bank_u_hi_q[u_idx[gt]]  <= 1'b0;
            end else if (do_dec_u_c) begin
              bank_u_hi_q[u_idx[gt]]  <= dec_du_c[1];
            end
          end
        end

        always_ff @(posedge clk) begin : ff_wt_bank_mem
          if (do_alloc_c) begin
            bank_mem_q[u_idx[gt]] <= {1'b0, u_tag[gt], (upd_taken ? 3'd4 : 3'd3)};
          end else if (do_prov_c) begin
            bank_mem_q[u_idx[gt]] <= {prov_ulo_n_c, u_rd_c[13:3], w_sat_ctr3(u_rd_c[2:0], upd_taken)};
          end else if (do_dec_u_c) begin
            bank_mem_q[u_idx[gt]] <= {dec_du_c[0], u_rd_c[13:0]};
          end
        end
      end
    end else begin : g_no_tage
      assign tage_dir_valid  = 1'b0;
      assign tage_dir_taken  = 1'b0;
      assign tage2_dir_valid = 1'b0;
      assign tage2_dir_taken = 1'b0;
      assign tage_btb_w0_sel = 1'b1;
      assign btb_w1_hit_w    = 1'b0;
      assign btb_w1_target_w = {XLEN{1'b0}};
      assign ibtb_hit_w      = 1'b0;
      assign ibtb_target_w   = {XLEN{1'b0}};
      assign o_spec_ghr      = 12'd0;
      assign o_spec_ghr32    = 32'd0;
      assign o_spec_ghr64    = 64'd0;
      assign o_spec_ghr_hi   = 64'd0;
      assign o_spec_phr16    = 16'd0;
      /* verilator lint_off UNUSEDSIGNAL */
      logic _unused_tage_inputs;
      assign _unused_tage_inputs = &{1'b0, spec_br_valid_i, spec_br_taken_i,
                                     ghr_recover_i, upd_ghr_i, upd_mispred_i,
                                     upd_ghr32_i, use_ghr32_i,
                                     upd_ghr64_i, upd_ghr_hi_i, use_ghr64_i, upd_phr16_i,
                                     q_is_indir_i, upd_is_indir_i,
                                     q2_br1_taken_i, spec_br2_valid_i, spec_br2_taken_i,
                                     upd_skip_lp_i, upd_lp_only_i};
      /* verilator lint_on UNUSEDSIGNAL */
    end
  endgenerate

endmodule : mosaic_predictor

`resetall
`default_nettype wire
