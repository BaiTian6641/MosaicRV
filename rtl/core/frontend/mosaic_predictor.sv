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
    parameter bit          ENABLE_TAGE    = 1'b0,
    parameter bit          WIDE_PRED      = 1'b0,
    parameter bit          MCU_PRED       = 1'b0,
    parameter int unsigned LP_ENTRIES     = 64,
    // Optional true synchronous 1RW SRAM read path (F0 address/lookup launch ->
    // F1 registered SRAM dout, tag compare, and prediction outputs). Default 0
    // preserves the bit-exact 0-cycle combinational query contract.
    parameter bit          SYNC_PRED_SRAM = 1'b0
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
  // When BPU_SCRUB_VALID=1 (WIDE_PRED/MCU_PRED shipping cores), bimodal valid
  // is folded directly into a 3-bit BPU memory word `{valid, ctr[1:0]}` with a
  // lightweight cold-reset row scrubber (shedding BPU_ENTRIES FFs). Legacy
  // non-TAGE unit tests (BPU_SCRUB_VALID=0) retain instantaneous valid clear.
  localparam bit BPU_SCRUB_VALID = (ENABLE_TAGE && (WIDE_PRED || MCU_PRED));

  // Control state: this is what reset is allowed to touch.
  // (Under SYNC_PRED_SRAM=1, BTB valid & PLRU bits are folded into the 1RW
  // SRAM words with a cold-reset scrubber so scaling BTB to 512/1024 incurs
  // zero FF bloat; under SYNC_PRED_SRAM=0, btb_valid stays in g_btb_w0_async.)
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

  logic                 btb_hit;
  logic [XLEN-1:0]      btb_w0_rd_target_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic                 btb_w0_u_valid_c;
  logic                 btb_w0_u_tag_hit_c;
  logic [1:0]           btb_w0_u_kind_c;
  logic                 btb_w1_sync_hit_w;
  logic [XLEN-1:0]      btb_w1_sync_target_w;
  /* verilator lint_on UNUSEDSIGNAL */

  // Effective query stage signals: combinational F0 when SYNC_PRED_SRAM==0,
  // registered F1 aligned to synchronous 1RW SRAM dout when SYNC_PRED_SRAM==1.
  logic                 q_valid_eff;
  logic [XLEN-1:0]      q_pc_eff;
  logic                 q_is_branch_eff;
  logic                 q_is_jump_eff;
  logic                 q_is_return_eff;
  /* verilator lint_off UNUSEDSIGNAL */
  logic                 q_is_indir_eff;
  logic [BTB_IDX_W-1:0] q_btb_idx_eff;
  logic [BPU_IDX_W-1:0] q_bpu_idx_eff;
  logic                 q_bpu_idx_ok_eff;
  logic [1:0]           q_kind_eff;
  logic                 q_btb_idx_ok_eff;
  /* verilator lint_on UNUSEDSIGNAL */
  logic                 q2_valid_eff;
  /* verilator lint_off UNUSEDSIGNAL */
  logic                 q_pc_bit_eff;
  logic                 q2_pc_bit_eff;
  /* verilator lint_on UNUSEDSIGNAL */
  logic                 ras_top_valid_eff;
  logic [XLEN-1:0]      ras_rdata_eff;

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
  logic q2_bpu_idx_ok, q_bpu_valid_c, q2_bpu_valid_c, u_bpu_valid_c;
  logic q_bpu_msb_c, q2_bpu_msb_c;
  logic [1:0] u_bpu_ctr_c;
  logic q2_bpu_taken_c;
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
  assign q2_bpu_taken_c = q2_bpu_valid_c ? q2_bpu_msb_c : 1'b0;

  always_comb begin
    bpu_entry_taken = q_bpu_valid_c ? q_bpu_msb_c : 1'b0;
  end
  assign dir_taken = ENABLE_TAGE ? (tage_dir_valid ? tage_dir_taken : bpu_entry_taken)
                                 : bpu_entry_taken;
  assign q2_pred_valid_o = q2_valid_eff && (q2_bpu_valid_c || (ENABLE_TAGE && tage2_dir_valid));
  assign q2_pred_taken_o = q2_valid_eff && ((ENABLE_TAGE && tage2_dir_valid) ? tage2_dir_taken : q2_bpu_taken_c);

  // --------------------------------------------------------------- RAS read
  logic ras_top_valid;
  logic [RAS_IDX_W-1:0] ras_rd_idx;

  assign ras_top_valid = (ras_sp != {RAS_SP_W{1'b0}});
  // Guard the subtraction so an empty stack never forms a negative entry
  // number: on an empty stack the read address is 0 and the value is discarded
  // by ras_top_valid anyway.
  assign ras_rd_idx = ras_top_valid ? RAS_IDX_W'(ras_sp - RAS_SP_W'(1))
                                    : {RAS_IDX_W{1'b0}};

  // ---------------------------------------------- F0 -> F1 query alignment
  generate
    if (SYNC_PRED_SRAM) begin : g_f0_f1_pipe
      logic                 f1_q_valid_q;
      logic [XLEN-1:0]      f1_q_pc_q;
      logic                 f1_q_is_branch_q;
      logic                 f1_q_is_jump_q;
      logic                 f1_q_is_return_q;
      logic                 f1_q_is_indir_q;
      logic [1:0]           f1_q_kind_q;
      logic [BTB_IDX_W-1:0] f1_q_btb_idx_q;
      logic                 f1_q_btb_idx_ok_q;
      logic [BPU_IDX_W-1:0] f1_q_bpu_idx_q;
      logic                 f1_q_bpu_idx_ok_q;
      logic                 f1_q2_valid_q;
      logic                 f1_last_q_pc_bit_q;
      logic                 f1_last_q2_pc_bit_q;

      always_ff @(posedge clk) begin : ff_f0_f1_ctrl
        if (rst) begin
          f1_q_valid_q       <= 1'b0;
          f1_q_pc_q          <= {XLEN{1'b0}};
          f1_q_is_branch_q   <= 1'b0;
          f1_q_is_jump_q     <= 1'b0;
          f1_q_is_return_q   <= 1'b0;
          f1_q_is_indir_q    <= 1'b0;
          f1_q_kind_q        <= KIND_JUMP;
          f1_q_btb_idx_q     <= {BTB_IDX_W{1'b0}};
          f1_q_btb_idx_ok_q  <= 1'b0;
          f1_q_bpu_idx_q     <= {BPU_IDX_W{1'b0}};
          f1_q_bpu_idx_ok_q  <= 1'b0;
          f1_q2_valid_q      <= 1'b0;
          f1_last_q_pc_bit_q <= 1'b0;
          f1_last_q2_pc_bit_q <= 1'b0;
        end else begin
          f1_q_valid_q       <= q_valid;
          f1_q_pc_q          <= q_pc;
          f1_q_is_branch_q   <= q_is_branch;
          f1_q_is_jump_q     <= q_is_jump;
          f1_q_is_return_q   <= q_is_return;
          f1_q_is_indir_q    <= q_is_indir_i;
          f1_q_kind_q        <= q_kind;
          f1_q_btb_idx_q     <= q_btb_idx;
          f1_q_btb_idx_ok_q  <= q_btb_idx_ok;
          f1_q_bpu_idx_q     <= q_bpu_idx;
          f1_q_bpu_idx_ok_q  <= q_bpu_idx_ok;
          f1_q2_valid_q      <= q2_valid_i;
          if (q_valid) begin
            f1_last_q_pc_bit_q  <= q_pc[2] ^ q_pc[1];
          end
          if (q2_valid_i) begin
            f1_last_q2_pc_bit_q <= q2_pc_i[2] ^ q2_pc_i[1];
          end
        end
      end

      assign q_valid_eff       = f1_q_valid_q;
      assign q_pc_eff          = f1_q_pc_q;
      assign q_is_branch_eff   = f1_q_is_branch_q;
      assign q_is_jump_eff     = f1_q_is_jump_q;
      assign q_is_return_eff   = f1_q_is_return_q;
      assign q_is_indir_eff    = f1_q_is_indir_q;
      assign q_kind_eff        = f1_q_kind_q;
      assign q_btb_idx_eff     = f1_q_btb_idx_q;
      assign q_btb_idx_ok_eff  = f1_q_btb_idx_ok_q;
      assign q_bpu_idx_eff     = f1_q_bpu_idx_q;
      assign q_bpu_idx_ok_eff  = f1_q_bpu_idx_ok_q;
      assign q2_valid_eff      = f1_q2_valid_q;
      assign q_pc_bit_eff      = f1_last_q_pc_bit_q;
      assign q2_pc_bit_eff     = f1_last_q2_pc_bit_q;
    end else begin : g_f0_comb
      assign q_valid_eff       = q_valid;
      assign q_pc_eff          = q_pc;
      assign q_is_branch_eff   = q_is_branch;
      assign q_is_jump_eff     = q_is_jump;
      assign q_is_return_eff   = q_is_return;
      assign q_is_indir_eff    = q_is_indir_i;
      assign q_kind_eff        = q_kind;
      assign q_btb_idx_eff     = q_btb_idx;
      assign q_btb_idx_ok_eff  = q_btb_idx_ok;
      assign q_bpu_idx_eff     = q_bpu_idx;
      assign q_bpu_idx_ok_eff  = q_bpu_idx_ok;
      assign q2_valid_eff      = q2_valid_i;
      assign q_pc_bit_eff      = q_pc[2] ^ q_pc[1];
      assign q2_pc_bit_eff     = q2_pc_i[2] ^ q2_pc_i[1];
    end
  endgenerate

  // --------------------------------------------------------- query results
  logic use_ras;
  logic btb_eff_hit;

  always_comb begin
    // A return prefers the RAS. If the stack is empty the target falls through
    // to the BTB, which is a real second chance rather than a dead end.
    use_ras     = q_valid_eff && q_is_jump_eff && q_is_return_eff && ras_top_valid_eff;
    btb_eff_hit = btb_hit || (ENABLE_TAGE && (btb_w1_hit_w || ibtb_hit_w));

    pred_taken = q_valid_eff && (q_is_branch_eff || q_is_jump_eff)
               ? (q_is_branch_eff ? dir_taken : 1'b1)
               : 1'b0;

    pred_redirect = q_valid_eff && (q_is_branch_eff || q_is_jump_eff)
                  && (use_ras || (btb_eff_hit && (q_is_jump_eff || dir_taken)));

    if (use_ras)                         pred_target = ras_rdata_eff;
    else if (ENABLE_TAGE && ibtb_hit_w)  pred_target = ibtb_target_w;
    else if (btb_hit)                    pred_target = btb_w0_rd_target_c;
    else if (ENABLE_TAGE && btb_w1_hit_w)pred_target = btb_w1_target_w;
    // No target available: the sequential address. Always safe, and always
    // paired with pred_btb_miss below so it cannot be mistaken for a
    // prediction.
    else                                 pred_target = q_pc_eff + XLEN'(4);

    pred_btb_hit   = btb_eff_hit;
    pred_ras_valid = use_ras;
    pred_bpu_valid = q_bpu_valid_c ||
                     (ENABLE_TAGE && tage_dir_valid);

    // The report. A query that needed a target and did not get one says so,
    // including the case where the bimodal table said "taken" but the BTB had
    // nothing: pred_taken is then a direction with no address to go to, and
    // without this bit fetch could not tell that apart from a real prediction.
    pred_btb_miss = q_valid_eff && (q_is_branch_eff || q_is_jump_eff)
                  && !use_ras && !btb_eff_hit;

    // An empty RAS on a return is reported even when the BTB then supplies a
    // usable target, because the caller is tracking RAS anomalies for the
    // performance counters and a silent underflow would make MPKI wrong.
    pred_ras_underflow = q_valid_eff && q_is_jump_eff && q_is_return_eff && !ras_top_valid_eff;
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
  /* verilator lint_off UNUSEDSIGNAL */
  logic [1:0] bpu_ctr_next;
  /* verilator lint_on UNUSEDSIGNAL */
  logic bpu_upd_fire_c;

  assign bpu_upd_fire_c = upd_trains_direction && !upd_lp_only_i && u_bpu_idx_ok && !flush;

  always_comb begin
    bpu_entry_is_valid = u_bpu_valid_c;

    if (!bpu_entry_is_valid) begin
      // First observation: weakly not-taken or weakly taken, never saturated.
      bpu_ctr_next = upd_taken ? 2'b10 : 2'b01;
    end else if (upd_taken) begin
      bpu_ctr_next = (u_bpu_ctr_c == 2'b11) ? 2'b11
                                            : (u_bpu_ctr_c + 2'd1);
    end else begin
      bpu_ctr_next = (u_bpu_ctr_c == 2'b00) ? 2'b00
                                            : (u_bpu_ctr_c - 2'd1);
    end
  end

  generate
    if (BPU_SCRUB_VALID) begin : g_bpu_scrub
      // Fold bimodal valid into a 3-bit slot `{valid, ctr[1:0]}` packed 8-wide
      // (`128x24b` for 1024 entries) so cold-reset scrubbing finishes in 128 cycles
      // while eliminating all BPU_ENTRIES FFs. Falls back to 1-wide for tiny/odd depths.
      if ((BPU_ENTRIES >= 64) && ((BPU_ENTRIES & 7) == 0)) begin : g_bpu_pack8
        localparam int unsigned BPU_PACK_ROWS = BPU_ENTRIES >> 3;
        localparam int unsigned BPU_ROW_W     = $clog2(BPU_PACK_ROWS);
        localparam logic [BPU_ROW_W-1:0] BPU_LAST_ROW = BPU_ROW_W'(BPU_PACK_ROWS - 1);

        if (!SYNC_PRED_SRAM) begin : g_bpu_pack8_async
          (* ram_style = "block" *) logic [23:0] bpu_mem_q [0:BPU_PACK_ROWS-1];
          logic                 bpu_rst_scrub_q;
          logic [BPU_ROW_W-1:0] bpu_scrub_ptr_q;
          logic [BPU_ROW_W-1:0] q_bpu_rrow_c, q2_bpu_rrow_c, u_bpu_rrow_c;
          logic [2:0]           q_bpu_lane_c, q2_bpu_lane_c, u_bpu_lane_c;
          logic [23:0]          q_bpu_row_rd_c, q2_bpu_row_rd_c, u_bpu_row_rd_c;
          logic [2:0]           q_bpu_rd_c, q2_bpu_rd_c, u_bpu_rd_c;
          logic                 bpu_upd_allow_c;
          logic                 bpu_we_c;
          logic [BPU_ROW_W-1:0] bpu_waddr_c;
          logic [23:0]          bpu_wdata_c;

          assign q_bpu_rrow_c   = q_bpu_idx_ok ? q_bpu_idx[BPU_IDX_W-1:3] : {BPU_ROW_W{1'b0}};
          assign q_bpu_lane_c   = q_bpu_idx[2:0];
          assign q2_bpu_rrow_c  = (q2_valid_i && q2_bpu_idx_ok) ? q2_bpu_idx[BPU_IDX_W-1:3] : {BPU_ROW_W{1'b0}};
          assign q2_bpu_lane_c  = q2_bpu_idx[2:0];
          assign u_bpu_rrow_c   = bpu_upd_fire_c ? u_bpu_idx[BPU_IDX_W-1:3] : {BPU_ROW_W{1'b0}};
          assign u_bpu_lane_c   = u_bpu_idx[2:0];

          assign q_bpu_row_rd_c  = q_bpu_idx_ok ? bpu_mem_q[q_bpu_rrow_c] : 24'd0;
          assign q2_bpu_row_rd_c = (q2_valid_i && q2_bpu_idx_ok) ? bpu_mem_q[q2_bpu_rrow_c] : 24'd0;
          assign u_bpu_row_rd_c  = bpu_upd_fire_c ? bpu_mem_q[u_bpu_rrow_c] : 24'd0;

          assign q_bpu_rd_c  = q_bpu_row_rd_c[3*q_bpu_lane_c +: 3];
          assign q2_bpu_rd_c = q2_bpu_row_rd_c[3*q2_bpu_lane_c +: 3];
          assign u_bpu_rd_c  = u_bpu_row_rd_c[3*u_bpu_lane_c +: 3];

          assign q_bpu_valid_c  = q_bpu_idx_ok && q_bpu_rd_c[2] &&
                                  !(bpu_rst_scrub_q && (q_bpu_rrow_c >= bpu_scrub_ptr_q));
          assign q_bpu_msb_c    = q_bpu_rd_c[1];
          assign q2_bpu_valid_c = q2_valid_i && q2_bpu_idx_ok && q2_bpu_rd_c[2] &&
                                  !(bpu_rst_scrub_q && (q2_bpu_rrow_c >= bpu_scrub_ptr_q));
          assign q2_bpu_msb_c   = q2_bpu_rd_c[1];
          assign u_bpu_valid_c  = bpu_upd_fire_c && u_bpu_rd_c[2] &&
                                  !(bpu_rst_scrub_q && (u_bpu_rrow_c >= bpu_scrub_ptr_q));
          assign u_bpu_ctr_c    = u_bpu_rd_c[1:0];
          /* verilator lint_off UNUSEDSIGNAL */
          logic unused_bpu_lsb;
          assign unused_bpu_lsb = q_bpu_rd_c[0] ^ q2_bpu_rd_c[0];
          /* verilator lint_on UNUSEDSIGNAL */

          assign bpu_upd_allow_c = bpu_upd_fire_c &&
                                   (!bpu_rst_scrub_q || (u_bpu_idx[BPU_IDX_W-1:3] < bpu_scrub_ptr_q));

          always_comb begin
            bpu_we_c    = 1'b0;
            bpu_waddr_c = u_bpu_idx[BPU_IDX_W-1:3];
            bpu_wdata_c = u_bpu_row_rd_c;
            if (!rst) begin
              if (bpu_rst_scrub_q && !bpu_upd_allow_c) begin
                bpu_we_c    = 1'b1;
                bpu_waddr_c = bpu_scrub_ptr_q;
                bpu_wdata_c = 24'd0;
              end else if (bpu_upd_allow_c) begin
`ifndef MOSAIC_PREDICTOR_MUTANT_NO_TRAIN
                bpu_we_c    = 1'b1;
                bpu_waddr_c = u_bpu_idx[BPU_IDX_W-1:3];
                bpu_wdata_c = u_bpu_row_rd_c;
                bpu_wdata_c[3*u_bpu_lane_c +: 3] = {1'b1, bpu_ctr_next};
`endif
              end
            end
          end

          always_ff @(posedge clk) begin : ff_bpu_mem
            if (bpu_we_c) begin
              bpu_mem_q[bpu_waddr_c] <= bpu_wdata_c;
            end
          end

          always_ff @(posedge clk) begin : ff_bpu_scrub
            if (rst) begin
`ifdef MOSAIC_PREDICTOR_MUTANT_NO_RESET_VALID
              bpu_rst_scrub_q <= 1'b0;
              bpu_scrub_ptr_q <= {BPU_ROW_W{1'b0}};
`else
              bpu_rst_scrub_q <= 1'b1;
              bpu_scrub_ptr_q <= {BPU_ROW_W{1'b0}};
`endif
            end else if (bpu_rst_scrub_q && !bpu_upd_allow_c) begin
              if (bpu_scrub_ptr_q == BPU_LAST_ROW) begin
                bpu_rst_scrub_q <= 1'b0;
              end else begin
                bpu_scrub_ptr_q <= bpu_scrub_ptr_q + BPU_ROW_W'(1);
              end
            end
          end
        end else begin : g_bpu_pack8_sync_1rw
          // 3x pure 1R1W SDP sync SRAM copies (`q`, `q2`, `upd`):
          // zero query/update conflicts, full dual-branch q2 coverage, 1-upd/cycle pipelined RMW.
          (* ram_style = "block" *) logic [23:0] bpu_mem_q  [0:BPU_PACK_ROWS-1];
          (* ram_style = "block" *) logic [23:0] bpu_mem_q2 [0:BPU_PACK_ROWS-1];
          (* ram_style = "block" *) logic [23:0] bpu_mem_u  [0:BPU_PACK_ROWS-1];
          logic [23:0]          bpu_u_dout_q, bpu_q_dout_q, bpu_q2_dout_q;
          logic [23:0]          bpu_last_wr_q;
          logic                 bpu_f1_byp_v_q, bpu_f1_q2_byp_v_q, bpu_u_byp_v_q;
          logic                 bpu_f1_rd_ok_q, bpu_f1_q2_ok_q;
          logic [2:0]           bpu_f1_qlane_q, bpu_f1_q2lane_q;
          logic                 bpu_rst_scrub_q;
          logic [BPU_ROW_W-1:0] bpu_scrub_ptr_q;
          logic                 bpu_rmw_q;
          logic [BPU_ROW_W-1:0] bpu_rmw_row_q;
          logic [2:0]           bpu_rmw_lane_q;
          logic                 bpu_rmw_taken_q;
          logic                 bpu_rmw_row_ready_q;

          logic [BPU_ROW_W-1:0] q_bpu_rrow_c, q2_bpu_rrow_c, u_bpu_rrow_c;
          logic                 q_row_ready_c, q2_row_ready_c, bpu_upd_allow_c, bpu_rst_row_c;
          logic                 bpu_sram_we_c, bpu_u_re_c;
          logic [BPU_ROW_W-1:0] bpu_sram_waddr_c;
          logic [23:0]          bpu_sram_wdata_c, bpu_u_row_c;
          logic [2:0]           rmw_old_c;
          logic [1:0]           rmw_ctr_nxt_c;
          logic [23:0]          f1_row_c, f1_q2_row_c;
          logic [2:0]           q_bpu_rd_c, q2_bpu_rd_c;

          assign q_bpu_rrow_c    = q_bpu_idx_ok ? q_bpu_idx[BPU_IDX_W-1:3] : {BPU_ROW_W{1'b0}};
          assign q2_bpu_rrow_c   = (q2_valid_i && q2_bpu_idx_ok) ? q2_bpu_idx[BPU_IDX_W-1:3] : {BPU_ROW_W{1'b0}};
          assign u_bpu_rrow_c    = u_bpu_idx[BPU_IDX_W-1:3];
          assign q_row_ready_c   = !(bpu_rst_scrub_q && (q_bpu_rrow_c >= bpu_scrub_ptr_q));
          assign q2_row_ready_c  = !(bpu_rst_scrub_q && (q2_bpu_rrow_c >= bpu_scrub_ptr_q));
          assign bpu_upd_allow_c = bpu_upd_fire_c &&
                                   (!bpu_rst_scrub_q || (u_bpu_rrow_c < bpu_scrub_ptr_q));
          assign bpu_rst_row_c   = !rst && !bpu_rmw_q && bpu_rst_scrub_q;
          assign bpu_u_re_c      = !rst && bpu_upd_allow_c;

          assign bpu_u_row_c   = bpu_u_byp_v_q ? bpu_last_wr_q : bpu_u_dout_q;
          assign rmw_old_c     = bpu_u_row_c[3*bpu_rmw_lane_q +: 3];
          assign u_bpu_valid_c = bpu_rmw_q && rmw_old_c[2] && bpu_rmw_row_ready_q;
          assign u_bpu_ctr_c   = rmw_old_c[1:0];

          always_comb begin
            if (!u_bpu_valid_c) begin
              rmw_ctr_nxt_c = bpu_rmw_taken_q ? 2'b10 : 2'b01;
            end else if (bpu_rmw_taken_q) begin
              rmw_ctr_nxt_c = (rmw_old_c[1:0] == 2'b11) ? 2'b11 : (rmw_old_c[1:0] + 2'd1);
            end else begin
              rmw_ctr_nxt_c = (rmw_old_c[1:0] == 2'b00) ? 2'b00 : (rmw_old_c[1:0] - 2'd1);
            end
          end

          always_comb begin
            bpu_sram_we_c    = 1'b0;
            bpu_sram_waddr_c = bpu_rmw_row_q;
            bpu_sram_wdata_c = bpu_u_row_c;
            if (!rst) begin
              if (bpu_rmw_q) begin
`ifndef MOSAIC_PREDICTOR_MUTANT_NO_TRAIN
                bpu_sram_we_c    = 1'b1;
                bpu_sram_waddr_c = bpu_rmw_row_q;
                bpu_sram_wdata_c = bpu_u_row_c;
                bpu_sram_wdata_c[3*bpu_rmw_lane_q +: 3] = {1'b1, rmw_ctr_nxt_c};
`endif
              end else if (bpu_rst_row_c) begin
                bpu_sram_we_c    = 1'b1;
                bpu_sram_waddr_c = bpu_scrub_ptr_q;
                bpu_sram_wdata_c = 24'd0;
              end
            end
          end

          // 3 independent 1R1W SDP BRAM/SRAM banks (RD_CLK_ENABLE=1'1, WR_CLK_ENABLE=1'1)
          always_ff @(posedge clk) begin : ff_bpu_mem_q_sdp
            if (bpu_sram_we_c)                     bpu_mem_q[bpu_sram_waddr_c] <= bpu_sram_wdata_c;
            if (!rst && q_valid && q_bpu_idx_ok)   bpu_q_dout_q <= bpu_mem_q[q_bpu_rrow_c];
          end

          always_ff @(posedge clk) begin : ff_bpu_mem_q2_sdp
            if (bpu_sram_we_c)                        bpu_mem_q2[bpu_sram_waddr_c] <= bpu_sram_wdata_c;
            if (!rst && q2_valid_i && q2_bpu_idx_ok)  bpu_q2_dout_q <= bpu_mem_q2[q2_bpu_rrow_c];
          end

          always_ff @(posedge clk) begin : ff_bpu_mem_u_sdp
            if (bpu_sram_we_c) bpu_mem_u[bpu_sram_waddr_c] <= bpu_sram_wdata_c;
            if (bpu_u_re_c)    bpu_u_dout_q <= bpu_mem_u[u_bpu_rrow_c];
          end

          always_ff @(posedge clk) begin : ff_bpu_sync_ctrl
            if (rst) begin
`ifdef MOSAIC_PREDICTOR_MUTANT_NO_RESET_VALID
              bpu_rst_scrub_q <= 1'b0;
`else
              bpu_rst_scrub_q <= 1'b1;
`endif
              bpu_scrub_ptr_q     <= {BPU_ROW_W{1'b0}};
              bpu_rmw_q           <= 1'b0;
              bpu_rmw_row_q       <= {BPU_ROW_W{1'b0}};
              bpu_rmw_lane_q      <= 3'd0;
              bpu_rmw_taken_q     <= 1'b0;
              bpu_rmw_row_ready_q <= 1'b0;
              bpu_last_wr_q       <= 24'd0;
              bpu_f1_byp_v_q      <= 1'b0;
              bpu_f1_q2_byp_v_q   <= 1'b0;
              bpu_u_byp_v_q       <= 1'b0;
              bpu_f1_rd_ok_q      <= 1'b0;
              bpu_f1_q2_ok_q      <= 1'b0;
              bpu_f1_qlane_q      <= 3'd0;
              bpu_f1_q2lane_q     <= 3'd0;
            end else begin
              bpu_f1_qlane_q  <= q_bpu_idx[2:0];
              bpu_f1_q2lane_q <= q2_bpu_idx[2:0];
              if (bpu_sram_we_c) bpu_last_wr_q <= bpu_sram_wdata_c;

              // Pipelined 1-update/cycle RMW & cold-reset scrub
              bpu_rmw_q <= bpu_upd_allow_c;
              if (bpu_upd_allow_c) begin
                bpu_rmw_row_q       <= u_bpu_rrow_c;
                bpu_rmw_lane_q      <= u_bpu_idx[2:0];
                bpu_rmw_taken_q     <= upd_taken;
                bpu_rmw_row_ready_q <= 1'b1;
              end
              if (bpu_rst_row_c) begin
                if (bpu_scrub_ptr_q == BPU_LAST_ROW) bpu_rst_scrub_q <= 1'b0;
                else bpu_scrub_ptr_q <= bpu_scrub_ptr_q + BPU_ROW_W'(1);
              end

              // Independent write-to-read bypasses for u, q, and q2
              bpu_u_byp_v_q     <= bpu_sram_we_c && bpu_u_re_c && (bpu_sram_waddr_c == u_bpu_rrow_c);
              bpu_f1_byp_v_q    <= bpu_sram_we_c && q_valid && q_bpu_idx_ok && (bpu_sram_waddr_c == q_bpu_rrow_c);
              bpu_f1_q2_byp_v_q <= bpu_sram_we_c && q2_valid_i && q2_bpu_idx_ok && (bpu_sram_waddr_c == q2_bpu_rrow_c);
              bpu_f1_rd_ok_q    <= q_valid && q_bpu_idx_ok &&
                                   (q_row_ready_c || (bpu_sram_we_c && (bpu_sram_waddr_c == q_bpu_rrow_c)));
              bpu_f1_q2_ok_q    <= q2_valid_i && q2_bpu_idx_ok &&
                                   (q2_row_ready_c || (bpu_sram_we_c && (bpu_sram_waddr_c == q2_bpu_rrow_c)));
            end
          end

          assign f1_row_c       = bpu_f1_byp_v_q    ? bpu_last_wr_q : bpu_q_dout_q;
          assign f1_q2_row_c    = bpu_f1_q2_byp_v_q ? bpu_last_wr_q : bpu_q2_dout_q;
          assign q_bpu_rd_c     = f1_row_c[3*bpu_f1_qlane_q +: 3];
          assign q2_bpu_rd_c    = f1_q2_row_c[3*bpu_f1_q2lane_q +: 3];
          assign q_bpu_valid_c  = bpu_f1_rd_ok_q && q_bpu_rd_c[2];
          assign q_bpu_msb_c    = q_bpu_rd_c[1];
          assign q2_bpu_valid_c = bpu_f1_q2_ok_q && q2_bpu_rd_c[2];
          assign q2_bpu_msb_c   = q2_bpu_rd_c[1];
          /* verilator lint_off UNUSEDSIGNAL */
          logic unused_bpu_sync_lsb;
          assign unused_bpu_sync_lsb = q_bpu_rd_c[0] ^ q2_bpu_rd_c[0];
          /* verilator lint_on UNUSEDSIGNAL */
        end
      end else begin : g_bpu_pack1
        localparam logic [BPU_IDX_W-1:0] BPU_LAST_IDX = BPU_IDX_W'(BPU_ENTRIES - 1);
        if (!SYNC_PRED_SRAM) begin : g_bpu_pack1_async
          (* ram_style = "block" *) logic [2:0] bpu_mem_q [BPU_ENTRIES];
          logic                 bpu_rst_scrub_q;
          logic [BPU_IDX_W-1:0] bpu_scrub_ptr_q;
          logic [BPU_IDX_W-1:0] q_bpu_raddr_c, q2_bpu_raddr_c, u_bpu_raddr_c;
          logic [2:0]           q_bpu_rd_c, q2_bpu_rd_c, u_bpu_rd_c;
          logic                 bpu_upd_allow_c;
          logic                 bpu_we_c;
          logic [BPU_IDX_W-1:0] bpu_waddr_c;
          logic [2:0]           bpu_wdata_c;

          assign q_bpu_raddr_c  = q_bpu_idx_ok ? q_bpu_idx : {BPU_IDX_W{1'b0}};
          assign q2_bpu_raddr_c = (q2_valid_i && q2_bpu_idx_ok) ? q2_bpu_idx : {BPU_IDX_W{1'b0}};
          assign u_bpu_raddr_c  = bpu_upd_fire_c ? u_bpu_idx : {BPU_IDX_W{1'b0}};

          assign q_bpu_rd_c  = q_bpu_idx_ok ? bpu_mem_q[q_bpu_raddr_c] : 3'd0;
          assign q2_bpu_rd_c = (q2_valid_i && q2_bpu_idx_ok) ? bpu_mem_q[q2_bpu_raddr_c] : 3'd0;
          assign u_bpu_rd_c  = bpu_upd_fire_c ? bpu_mem_q[u_bpu_raddr_c] : 3'd0;

          assign q_bpu_valid_c  = q_bpu_idx_ok && q_bpu_rd_c[2] &&
                                  !(bpu_rst_scrub_q && (q_bpu_raddr_c >= bpu_scrub_ptr_q));
          assign q_bpu_msb_c    = q_bpu_rd_c[1];
          assign q2_bpu_valid_c = q2_valid_i && q2_bpu_idx_ok && q2_bpu_rd_c[2] &&
                                  !(bpu_rst_scrub_q && (q2_bpu_raddr_c >= bpu_scrub_ptr_q));
          assign q2_bpu_msb_c   = q2_bpu_rd_c[1];
          assign u_bpu_valid_c  = bpu_upd_fire_c && u_bpu_rd_c[2] &&
                                  !(bpu_rst_scrub_q && (u_bpu_raddr_c >= bpu_scrub_ptr_q));
          assign u_bpu_ctr_c    = u_bpu_rd_c[1:0];
          /* verilator lint_off UNUSEDSIGNAL */
          logic unused_bpu_lsb;
          assign unused_bpu_lsb = q_bpu_rd_c[0] ^ q2_bpu_rd_c[0];
          /* verilator lint_on UNUSEDSIGNAL */

          assign bpu_upd_allow_c = bpu_upd_fire_c &&
                                   (!bpu_rst_scrub_q || (u_bpu_idx < bpu_scrub_ptr_q));

          always_comb begin
            bpu_we_c    = 1'b0;
            bpu_waddr_c = u_bpu_idx;
            bpu_wdata_c = 3'd0;
            if (!rst) begin
              if (bpu_rst_scrub_q && !bpu_upd_allow_c) begin
                bpu_we_c    = 1'b1;
                bpu_waddr_c = bpu_scrub_ptr_q;
                bpu_wdata_c = 3'd0;
              end else if (bpu_upd_allow_c) begin
`ifndef MOSAIC_PREDICTOR_MUTANT_NO_TRAIN
                bpu_we_c    = 1'b1;
                bpu_waddr_c = u_bpu_idx;
                bpu_wdata_c = {1'b1, bpu_ctr_next};
`endif
              end
            end
          end

          always_ff @(posedge clk) begin : ff_bpu_mem
            if (bpu_we_c) begin
              bpu_mem_q[bpu_waddr_c] <= bpu_wdata_c;
            end
          end

          always_ff @(posedge clk) begin : ff_bpu_scrub
            if (rst) begin
`ifdef MOSAIC_PREDICTOR_MUTANT_NO_RESET_VALID
              bpu_rst_scrub_q <= 1'b0;
              bpu_scrub_ptr_q <= {BPU_IDX_W{1'b0}};
`else
              bpu_rst_scrub_q <= 1'b1;
              bpu_scrub_ptr_q <= {BPU_IDX_W{1'b0}};
`endif
            end else if (bpu_rst_scrub_q && !bpu_upd_allow_c) begin
              if (bpu_scrub_ptr_q == BPU_LAST_IDX) begin
                bpu_rst_scrub_q <= 1'b0;
              end else begin
                bpu_scrub_ptr_q <= bpu_scrub_ptr_q + BPU_IDX_W'(1);
              end
            end
          end
        end else begin : g_bpu_pack1_sync_1rw
          (* ram_style = "block" *) logic [2:0] bpu_mem_q [BPU_ENTRIES];
          logic [2:0]           bpu_sram_dout_q, bpu_f1_byp_q;
          logic                 bpu_f1_byp_v_q, bpu_f1_rd_ok_q, bpu_f1_q2_ok_q;
          logic                 bpu_rst_scrub_q, bpu_rmw_q, bpu_rmw_taken_q;
          logic [BPU_IDX_W-1:0] bpu_scrub_ptr_q, bpu_rmw_idx_q;
          logic                 q_row_ready_c, bpu_upd_allow_c;
          logic                 bpu_sram_we_c, bpu_sram_re_c;
          logic [BPU_IDX_W-1:0] bpu_sram_addr_c;
          logic [2:0]           bpu_sram_wdata_c, f1_entry_c;
          logic [1:0]           rmw_ctr_nxt_c;

          assign q_row_ready_c   = !(bpu_rst_scrub_q && (q_bpu_idx >= bpu_scrub_ptr_q));
          assign bpu_upd_allow_c = bpu_upd_fire_c &&
                                   (!bpu_rst_scrub_q || (u_bpu_idx < bpu_scrub_ptr_q));
          assign u_bpu_valid_c   = bpu_rmw_q && bpu_sram_dout_q[2];
          assign u_bpu_ctr_c     = bpu_sram_dout_q[1:0];

          always_comb begin
            if (!u_bpu_valid_c)        rmw_ctr_nxt_c = bpu_rmw_taken_q ? 2'b10 : 2'b01;
            else if (bpu_rmw_taken_q)  rmw_ctr_nxt_c = (u_bpu_ctr_c == 2'b11) ? 2'b11 : (u_bpu_ctr_c + 2'd1);
            else                       rmw_ctr_nxt_c = (u_bpu_ctr_c == 2'b00) ? 2'b00 : (u_bpu_ctr_c - 2'd1);
          end

          always_comb begin
            bpu_sram_we_c    = 1'b0;
            bpu_sram_re_c    = 1'b0;
            bpu_sram_addr_c  = q_bpu_idx_ok ? q_bpu_idx : {BPU_IDX_W{1'b0}};
            bpu_sram_wdata_c = 3'd0;
            if (!rst) begin
              if (bpu_rmw_q) begin
`ifndef MOSAIC_PREDICTOR_MUTANT_NO_TRAIN
                bpu_sram_we_c    = 1'b1;
                bpu_sram_addr_c  = bpu_rmw_idx_q;
                bpu_sram_wdata_c = {1'b1, rmw_ctr_nxt_c};
`endif
              end else if (bpu_rst_scrub_q && !bpu_upd_allow_c) begin
                bpu_sram_we_c    = 1'b1;
                bpu_sram_addr_c  = bpu_scrub_ptr_q;
                bpu_sram_wdata_c = 3'd0;
              end else if (bpu_upd_allow_c) begin
                bpu_sram_re_c   = 1'b1;
                bpu_sram_addr_c = u_bpu_idx;
              end else if (q_valid && q_bpu_idx_ok) begin
                bpu_sram_re_c   = 1'b1;
                bpu_sram_addr_c = q_bpu_idx;
              end
            end
          end

          always_ff @(posedge clk) begin : ff_bpu_mem_1rw
            if (bpu_sram_we_c)      bpu_mem_q[bpu_sram_addr_c] <= bpu_sram_wdata_c;
            else if (bpu_sram_re_c) bpu_sram_dout_q <= bpu_mem_q[bpu_sram_addr_c];
          end

          always_ff @(posedge clk) begin : ff_bpu_sync_ctrl
            if (rst) begin
`ifdef MOSAIC_PREDICTOR_MUTANT_NO_RESET_VALID
              bpu_rst_scrub_q <= 1'b0;
`else
              bpu_rst_scrub_q <= 1'b1;
`endif
              bpu_scrub_ptr_q <= {BPU_IDX_W{1'b0}};
              bpu_rmw_q       <= 1'b0;
              bpu_rmw_idx_q   <= {BPU_IDX_W{1'b0}};
              bpu_rmw_taken_q <= 1'b0;
              bpu_f1_byp_v_q  <= 1'b0;
              bpu_f1_byp_q    <= 3'd0;
              bpu_f1_rd_ok_q  <= 1'b0;
              bpu_f1_q2_ok_q  <= 1'b0;
            end else begin
              if (bpu_rmw_q) begin
                bpu_rmw_q <= 1'b0;
              end else if (bpu_rst_scrub_q && !bpu_upd_allow_c) begin
                if (bpu_scrub_ptr_q == BPU_LAST_IDX) bpu_rst_scrub_q <= 1'b0;
                else bpu_scrub_ptr_q <= bpu_scrub_ptr_q + BPU_IDX_W'(1);
              end else if (bpu_upd_allow_c) begin
                bpu_rmw_q       <= 1'b1;
                bpu_rmw_idx_q   <= u_bpu_idx;
                bpu_rmw_taken_q <= upd_taken;
              end

              if (bpu_sram_we_c && q_valid && q_bpu_idx_ok && (bpu_sram_addr_c == q_bpu_idx)) begin
                bpu_f1_byp_v_q <= 1'b1;
                bpu_f1_byp_q   <= bpu_sram_wdata_c;
                bpu_f1_rd_ok_q <= 1'b1;
                bpu_f1_q2_ok_q <= q2_valid_i && q2_bpu_idx_ok && (q2_bpu_idx == q_bpu_idx);
              end else if (!bpu_sram_we_c && bpu_sram_re_c && q_valid && q_bpu_idx_ok && (bpu_sram_addr_c == q_bpu_idx)) begin
                bpu_f1_byp_v_q <= 1'b0;
                bpu_f1_rd_ok_q <= q_row_ready_c;
                bpu_f1_q2_ok_q <= q2_valid_i && q2_bpu_idx_ok && q_row_ready_c && (q2_bpu_idx == q_bpu_idx);
              end else begin
                bpu_f1_byp_v_q <= 1'b0;
                bpu_f1_rd_ok_q <= 1'b0;
                bpu_f1_q2_ok_q <= 1'b0;
              end
            end
          end

          assign f1_entry_c     = bpu_f1_byp_v_q ? bpu_f1_byp_q : bpu_sram_dout_q;
          assign q_bpu_valid_c  = bpu_f1_rd_ok_q && f1_entry_c[2];
          assign q_bpu_msb_c    = f1_entry_c[1];
          assign q2_bpu_valid_c = bpu_f1_q2_ok_q && f1_entry_c[2];
          assign q2_bpu_msb_c   = f1_entry_c[1];
          /* verilator lint_off UNUSEDSIGNAL */
          logic unused_bpu_p1_lsb;
          assign unused_bpu_p1_lsb = f1_entry_c[0];
          /* verilator lint_on UNUSEDSIGNAL */
        end
      end
    end else begin : g_bpu_ff_valid
      if (!SYNC_PRED_SRAM) begin : g_bpu_ff_async
        logic [1:0]             bpu_ctr   [BPU_ENTRIES];
        logic [BPU_ENTRIES-1:0] bpu_valid;

        assign q_bpu_valid_c  = q_bpu_idx_ok && bpu_valid[q_bpu_idx];
        assign q_bpu_msb_c    = bpu_ctr[q_bpu_idx][1];
        assign q2_bpu_valid_c = q2_valid_i && q2_bpu_idx_ok && bpu_valid[q2_bpu_idx];
        assign q2_bpu_msb_c   = bpu_ctr[q2_bpu_idx][1];
        assign u_bpu_valid_c  = u_bpu_idx_ok && bpu_valid[u_bpu_idx];
        assign u_bpu_ctr_c    = bpu_ctr[u_bpu_idx];

        always_ff @(posedge clk) begin : ff_bpu_legacy
          if (rst) begin
`ifndef MOSAIC_PREDICTOR_MUTANT_NO_RESET_VALID
            bpu_valid <= {BPU_ENTRIES{1'b0}};
`endif
          end else if (bpu_upd_fire_c) begin
`ifndef MOSAIC_PREDICTOR_MUTANT_NO_TRAIN
            bpu_ctr[u_bpu_idx]   <= bpu_ctr_next;
            bpu_valid[u_bpu_idx] <= 1'b1;
`endif
          end
        end
      end else begin : g_bpu_ff_sync_1rw
        (* ram_style = "block" *) logic [1:0] bpu_ctr_q [BPU_ENTRIES];
        logic [BPU_ENTRIES-1:0] bpu_valid;
        logic [1:0]             bpu_sram_dout_q, bpu_f1_byp_q;
        logic                   bpu_f1_byp_v_q, bpu_f1_rd_ok_q, bpu_f1_q2_ok_q;
        logic                   bpu_rmw_q, bpu_rmw_taken_q;
        logic [BPU_IDX_W-1:0]   bpu_rmw_idx_q;
        logic                   bpu_sram_we_c, bpu_sram_re_c;
        logic [BPU_IDX_W-1:0]   bpu_sram_addr_c;
        logic [1:0]             bpu_sram_wdata_c, rmw_step1_c, rmw_step2_c, f1_ctr_c;
        logic                   same_idx_fold_c;

        assign u_bpu_valid_c   = bpu_rmw_q;
        assign u_bpu_ctr_c     = bpu_sram_dout_q;
        assign same_idx_fold_c = bpu_rmw_q && bpu_upd_fire_c && (u_bpu_idx == bpu_rmw_idx_q);

        always_comb begin
          if (bpu_rmw_taken_q) rmw_step1_c = (bpu_sram_dout_q == 2'b11) ? 2'b11 : (bpu_sram_dout_q + 2'd1);
          else                 rmw_step1_c = (bpu_sram_dout_q == 2'b00) ? 2'b00 : (bpu_sram_dout_q - 2'd1);

          if (upd_taken)       rmw_step2_c = (rmw_step1_c == 2'b11) ? 2'b11 : (rmw_step1_c + 2'd1);
          else                 rmw_step2_c = (rmw_step1_c == 2'b00) ? 2'b00 : (rmw_step1_c - 2'd1);
        end

        always_comb begin
          bpu_sram_we_c    = 1'b0;
          bpu_sram_re_c    = 1'b0;
          bpu_sram_addr_c  = q_bpu_idx_ok ? q_bpu_idx : {BPU_IDX_W{1'b0}};
          bpu_sram_wdata_c = 2'b01;
          if (!rst) begin
            if (bpu_rmw_q) begin
`ifndef MOSAIC_PREDICTOR_MUTANT_NO_TRAIN
              bpu_sram_we_c    = 1'b1;
              bpu_sram_addr_c  = bpu_rmw_idx_q;
              bpu_sram_wdata_c = same_idx_fold_c ? rmw_step2_c : rmw_step1_c;
`endif
            end else if (bpu_upd_fire_c && !bpu_valid[u_bpu_idx]) begin
`ifndef MOSAIC_PREDICTOR_MUTANT_NO_TRAIN
              // First observation needs no read: single-cycle 1RW direct write.
              bpu_sram_we_c    = 1'b1;
              bpu_sram_addr_c  = u_bpu_idx;
              bpu_sram_wdata_c = upd_taken ? 2'b10 : 2'b01;
`endif
            end else if (bpu_upd_fire_c) begin
              bpu_sram_re_c   = 1'b1;
              bpu_sram_addr_c = u_bpu_idx;
            end else if (q_valid && q_bpu_idx_ok) begin
              bpu_sram_re_c   = 1'b1;
              bpu_sram_addr_c = q_bpu_idx;
            end
          end
        end

        always_ff @(posedge clk) begin : ff_bpu_ctr_1rw
          if (bpu_sram_we_c)      bpu_ctr_q[bpu_sram_addr_c] <= bpu_sram_wdata_c;
          else if (bpu_sram_re_c) bpu_sram_dout_q <= bpu_ctr_q[bpu_sram_addr_c];
        end

        always_ff @(posedge clk) begin : ff_bpu_ff_sync_ctrl
          if (rst) begin
`ifndef MOSAIC_PREDICTOR_MUTANT_NO_RESET_VALID
            bpu_valid <= {BPU_ENTRIES{1'b0}};
`endif
            bpu_rmw_q       <= 1'b0;
            bpu_rmw_idx_q   <= {BPU_IDX_W{1'b0}};
            bpu_rmw_taken_q <= 1'b0;
            bpu_f1_byp_v_q  <= 1'b0;
            bpu_f1_byp_q    <= 2'b00;
            bpu_f1_rd_ok_q  <= 1'b0;
            bpu_f1_q2_ok_q  <= 1'b0;
          end else begin
            if (bpu_sram_we_c) bpu_valid[bpu_sram_addr_c] <= 1'b1;

            if (bpu_rmw_q) begin
              bpu_rmw_q <= 1'b0;
            end else if (bpu_upd_fire_c && bpu_valid[u_bpu_idx]) begin
              bpu_rmw_q       <= 1'b1;
              bpu_rmw_idx_q   <= u_bpu_idx;
              bpu_rmw_taken_q <= upd_taken;
            end

            if (bpu_sram_we_c && q_valid && q_bpu_idx_ok && (bpu_sram_addr_c == q_bpu_idx)) begin
              bpu_f1_byp_v_q <= 1'b1;
              bpu_f1_byp_q   <= bpu_sram_wdata_c;
              bpu_f1_rd_ok_q <= 1'b1;
              bpu_f1_q2_ok_q <= q2_valid_i && q2_bpu_idx_ok && (q2_bpu_idx == q_bpu_idx);
            end else if (!bpu_sram_we_c && bpu_sram_re_c && q_valid && q_bpu_idx_ok && (bpu_sram_addr_c == q_bpu_idx)) begin
              bpu_f1_byp_v_q <= 1'b0;
              bpu_f1_rd_ok_q <= bpu_valid[q_bpu_idx];
              bpu_f1_q2_ok_q <= q2_valid_i && q2_bpu_idx_ok && bpu_valid[q_bpu_idx] && (q2_bpu_idx == q_bpu_idx);
            end else begin
              bpu_f1_byp_v_q <= 1'b0;
              bpu_f1_rd_ok_q <= 1'b0;
              bpu_f1_q2_ok_q <= 1'b0;
            end
          end
        end

        assign f1_ctr_c       = bpu_f1_byp_v_q ? bpu_f1_byp_q : bpu_sram_dout_q;
        assign q_bpu_valid_c  = bpu_f1_rd_ok_q;
        assign q_bpu_msb_c    = f1_ctr_c[1];
        assign q2_bpu_valid_c = bpu_f1_q2_ok_q;
        assign q2_bpu_msb_c   = f1_ctr_c[1];
        /* verilator lint_off UNUSEDSIGNAL */
        logic unused_bpu_ff_lsb;
        assign unused_bpu_ff_lsb = f1_ctr_c[0];
        /* verilator lint_on UNUSEDSIGNAL */
      end
    end
  endgenerate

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

  // RAS pointer registers (always control FFs; RAS_ENTRIES=16/32)
  always_ff @(posedge clk) begin : ff_ras_ptr
    if (rst) begin
      ras_sp   <= {RAS_SP_W{1'b0}};
      ras_ckpt <= {RAS_SP_W{1'b0}};
    end else begin
      if (ckpt_valid) ras_ckpt <= ras_sp;
      ras_sp <= ras_sp_next;
    end
  end

  // ------------------------------------------ RAS storage (Async vs True 1RW SRAM)
  logic [XLEN-1:0] ras_push_data_c;
  assign ras_push_data_c = upd_has_link ? upd_link_pc : (upd_pc + XLEN'(4));

  generate
    if (!SYNC_PRED_SRAM) begin : g_ras_async
      logic [XLEN-1:0] ras_mem [RAS_ENTRIES];
      assign ras_top_valid_eff = ras_top_valid;
      assign ras_rdata_eff     = ras_mem[ras_rd_idx];

      always_ff @(posedge clk) begin : ff_ras_async_wr
        if (!rst && ras_push_stores) begin
          ras_mem[ras_push_idx] <= ras_push_data_c;
        end
      end
    end else begin : g_ras_sync_1rw
      // True 1RW $mem_v2 RAS SRAM + 1-entry pending push buffer & bypass:
      // zero array FF bloat for RAS_ENTRIES=16/32, zero dropped pushes.
      (* ram_style = "block" *) logic [XLEN-1:0] ras_sram_q [0:RAS_ENTRIES-1];
      logic [XLEN-1:0]      ras_sram_dout_q;
      logic                 ras_pend_v_q;
      logic [RAS_IDX_W-1:0] ras_pend_idx_q;
      logic [XLEN-1:0]      ras_pend_data_q;
      logic                 f1_ras_top_valid_q;
      logic                 f1_ras_byp_v_q;
      logic [XLEN-1:0]      f1_ras_byp_data_q;

      logic                 ras_rd_want_c, ras_rd_hit_pend_c, ras_rd_need_sram_c;
      logic                 ras_force_wr_c, ras_flush_pend_c;
      logic                 ras_sram_we_c, ras_sram_re_c;
      logic [RAS_IDX_W-1:0] ras_sram_addr_c;
      logic [XLEN-1:0]      ras_sram_wdata_c;

      assign ras_rd_want_c      = !rst && q_valid && q_is_jump && q_is_return && ras_top_valid;
      assign ras_rd_hit_pend_c  = ras_rd_want_c && ras_pend_v_q && (ras_pend_idx_q == ras_rd_idx);
      assign ras_rd_need_sram_c = ras_rd_want_c && !ras_rd_hit_pend_c;
      assign ras_force_wr_c     = ras_pend_v_q && ras_push_stores;
      assign ras_flush_pend_c   = ras_pend_v_q && (ras_force_wr_c || !ras_rd_need_sram_c);

      always_comb begin : comb_ras_1rw_arb
        ras_sram_we_c    = 1'b0;
        ras_sram_re_c    = 1'b0;
        ras_sram_addr_c  = ras_rd_idx;
        ras_sram_wdata_c = ras_push_data_c;
        if (!rst) begin
          if (ras_flush_pend_c) begin
            ras_sram_we_c    = 1'b1;
            ras_sram_addr_c  = ras_pend_idx_q;
            ras_sram_wdata_c = ras_pend_data_q;
          end else if (ras_push_stores && !ras_rd_need_sram_c) begin
            ras_sram_we_c    = 1'b1;
            ras_sram_addr_c  = ras_push_idx;
            ras_sram_wdata_c = ras_push_data_c;
          end else if (ras_rd_need_sram_c) begin
            ras_sram_re_c    = 1'b1;
            ras_sram_addr_c  = ras_rd_idx;
          end
        end
      end

      always_ff @(posedge clk) begin : ff_ras_sram_1rw
        if (ras_sram_we_c)      ras_sram_q[ras_sram_addr_c] <= ras_sram_wdata_c;
        else if (ras_sram_re_c) ras_sram_dout_q             <= ras_sram_q[ras_sram_addr_c];
      end

      always_ff @(posedge clk) begin : ff_ras_sync_ctrl
        if (rst) begin
          ras_pend_v_q       <= 1'b0;
          ras_pend_idx_q     <= {RAS_IDX_W{1'b0}};
          ras_pend_data_q    <= {XLEN{1'b0}};
          f1_ras_top_valid_q <= 1'b0;
          f1_ras_byp_v_q     <= 1'b0;
          f1_ras_byp_data_q  <= {XLEN{1'b0}};
        end else begin
          if (ras_flush_pend_c) begin
            if (ras_push_stores) begin
              ras_pend_v_q    <= 1'b1;
              ras_pend_idx_q  <= ras_push_idx;
              ras_pend_data_q <= ras_push_data_c;
            end else begin
              ras_pend_v_q <= 1'b0;
            end
          end else if (ras_push_stores && ras_rd_need_sram_c) begin
            ras_pend_v_q    <= 1'b1;
            ras_pend_idx_q  <= ras_push_idx;
            ras_pend_data_q <= ras_push_data_c;
          end

          if (ras_rd_hit_pend_c) begin
            f1_ras_top_valid_q <= 1'b1;
            f1_ras_byp_v_q     <= 1'b1;
            f1_ras_byp_data_q  <= ras_pend_data_q;
          end else if (ras_rd_need_sram_c) begin
            f1_ras_top_valid_q <= ras_sram_re_c;
            f1_ras_byp_v_q     <= 1'b0;
          end else begin
            f1_ras_top_valid_q <= ras_top_valid;
            f1_ras_byp_v_q     <= 1'b0;
          end
        end
      end

      assign ras_top_valid_eff = f1_ras_top_valid_q;
      assign ras_rdata_eff     = f1_ras_byp_v_q ? f1_ras_byp_data_q : ras_sram_dout_q;
    end
  endgenerate

  // ------------------------------------------------ BTB array (Async vs True 1RW 2-Way SRAM)
  generate
    if (!SYNC_PRED_SRAM) begin : g_btb_w0_async
      logic [BTB_ENTRIES-1:0] btb_valid;
      logic [XLEN-1:0]        btb_tag    [BTB_ENTRIES];
      logic [XLEN-1:0]        btb_target [BTB_ENTRIES];
      logic [1:0]             btb_kind   [BTB_ENTRIES];
      logic                   btb_tag_ok, btb_kind_ok;
      logic                   btb_w0_we_c;
      logic [BTB_ENTRIES-1:0] btb_w0_we_oh_c;

      assign btb_w0_we_c = upd_writes_btb && !upd_lp_only_i && u_btb_idx_ok && !flush &&
                           (!ENABLE_TAGE || tage_btb_w0_sel);

      // 2-level row/col pre-decode for BTB valid updates (keeps fanout <= 32).
      if (BTB_ENTRIES >= 16) begin : g_btb_w0_dec2d
        localparam int unsigned BTB_COL_W = BTB_IDX_W / 2;
        localparam int unsigned BTB_ROW_W = BTB_IDX_W - BTB_COL_W;
        localparam int unsigned BTB_COLS  = 1 << BTB_COL_W;
        localparam int unsigned BTB_ROWS  = 1 << BTB_ROW_W;
        logic [BTB_ROWS-1:0] w0_row_c;
        logic [BTB_COLS-1:0] w0_col_c;
        for (genvar r = 0; r < BTB_ROWS; r++) begin : g_r
          assign w0_row_c[r] = btb_w0_we_c && (u_btb_idx[BTB_IDX_W-1:BTB_COL_W] == BTB_ROW_W'(r));
        end
        for (genvar c = 0; c < BTB_COLS; c++) begin : g_c
          assign w0_col_c[c] = (u_btb_idx[BTB_COL_W-1:0] == BTB_COL_W'(c));
        end
        for (genvar i = 0; i < BTB_ENTRIES; i++) begin : g_oh
          assign btb_w0_we_oh_c[i] = w0_row_c[i >> BTB_COL_W] && w0_col_c[i & (BTB_COLS - 1)];
        end
      end else begin : g_btb_w0_dec1d
        for (genvar i = 0; i < BTB_ENTRIES; i++) begin : g_oh
          assign btb_w0_we_oh_c[i] = btb_w0_we_c && (u_btb_idx == BTB_IDX_W'(i));
        end
      end

      always_ff @(posedge clk) begin : ff_btb_w0_valid
        if (rst) begin
`ifndef MOSAIC_PREDICTOR_MUTANT_NO_RESET_VALID
          btb_valid <= {BTB_ENTRIES{1'b0}};
`endif
        end else begin
          for (int i = 0; i < BTB_ENTRIES; i++) begin
            if (btb_w0_we_oh_c[i]) btb_valid[i] <= 1'b1;
          end
        end
      end

      always_comb begin
        btb_tag_ok  = (btb_tag[q_btb_idx]  == q_pc);
        btb_kind_ok = (btb_kind[q_btb_idx] == q_kind);
`ifdef MOSAIC_PREDICTOR_MUTANT_NO_BTB_TAG
        // NEGATIVE CONTROL 1: tag comparison removed.
        btb_hit = btb_valid[q_btb_idx];
`else
        btb_hit = btb_valid[q_btb_idx] ? (btb_tag_ok && btb_kind_ok) : 1'b0;
`endif
        btb_hit            = btb_hit && q_btb_idx_ok;
        btb_w0_rd_target_c = btb_target[q_btb_idx];
      end

      assign btb_w0_u_valid_c     = btb_valid[u_btb_idx];
      assign btb_w0_u_tag_hit_c   = btb_valid[u_btb_idx] && (btb_tag[u_btb_idx] == upd_pc);
      assign btb_w0_u_kind_c      = btb_kind[u_btb_idx];
      assign btb_w1_sync_hit_w    = 1'b0;
      assign btb_w1_sync_target_w = {XLEN{1'b0}};

      always_ff @(posedge clk) begin : ff_btb_w0_async
        if (!rst && btb_w0_we_c) begin
          btb_tag[u_btb_idx]    <= upd_pc;
          btb_target[u_btb_idx] <= upd_target;
          btb_kind[u_btb_idx]   <= upd_is_branch ? KIND_BRANCH : KIND_JUMP;
        end
      end
    end else begin : g_btb_w0_sync_1rw
      // ======================================================================
      // Wave 26 W26-4: True Single-Port 1RW `$mem_v2` 1/2-Way SRAM BTB
      //   * Scales cleanly to BTB_ENTRIES = 128 / 512 / 1024 with ZERO FF bloat
      //     (valid and 2-way PLRU bits folded directly into SRAM words + cold
      //     reset scrubber, ZERO btb_valid / btb_w1_valid / btb_lru FF arrays).
      //   * Exact full-PC tag `{pc[XLEN-1:BTB_IDX_W+1], pc[0]}` + 2b kind +
      //     64b target fits in <= 125 bits per way (<= 128b SRAM word!).
      //   * Starvation-free 1-entry pending update buffer + 2-phase 1RW RMW
      //     (when ENABLE_TAGE=1) guarantees true 2-way tag-hit update & PLRU
      //     replacement with zero duplicate-entry thrashing and F0->F1 CAM bypass.
      // ======================================================================
      localparam bit          BTB_2WAY_EN   = ENABLE_TAGE;
      localparam int unsigned BTB_TAG_W     = XLEN - BTB_IDX_W;
      localparam int unsigned BTB_ENTRY_W   = 1 + 2 + BTB_TAG_W + XLEN;
      localparam int unsigned BTB_W0_WORD_W = BTB_ENTRY_W + (BTB_2WAY_EN ? 1 : 0);
      localparam logic [BTB_IDX_W-1:0] BTB_LAST_IDX = BTB_IDX_W'(BTB_ENTRIES - 1);

      (* ram_style = "block" *) logic [BTB_W0_WORD_W-1:0] btb_w0_sram_q [0:BTB_ENTRIES-1];
      logic [BTB_W0_WORD_W-1:0] btb_w0_dout_q;

      logic [BTB_ENTRY_W-1:0]   btb_w1_dout_w;
      logic                     btb_w0_sram_we_c, btb_w1_sram_we_c, btb_sram_re_c;
      logic [BTB_IDX_W-1:0]     btb_sram_addr_c;
      logic [BTB_W0_WORD_W-1:0] btb_w0_sram_wdata_c;
      logic [BTB_ENTRY_W-1:0]   btb_w1_sram_wdata_c;

      logic                     btb_rst_scrub_q;
      logic [BTB_IDX_W-1:0]     btb_scrub_ptr_q;
      logic [1:0]               btb_scrub_age_q;

      logic                     btb_pend_v_q;
      logic [BTB_IDX_W-1:0]     btb_pend_idx_q;
      logic [BTB_TAG_W-1:0]     btb_pend_tag_q;
      logic [XLEN-1:0]          btb_pend_tgt_q;
      logic [1:0]               btb_pend_kind_q;
      logic [1:0]               btb_pend_age_q;

      logic                     btb_rmw_v_q;
      logic [BTB_IDX_W-1:0]     btb_rmw_idx_q;
      logic [BTB_TAG_W-1:0]     btb_rmw_tag_q;
      logic [XLEN-1:0]          btb_rmw_tgt_q;
      logic [1:0]               btb_rmw_kind_q;

      logic                     btb_f1_rd_ok_q;
      logic                     btb_f1_cam_v_q;
      logic [XLEN-1:0]          btb_f1_cam_tgt_q;

      logic [BTB_TAG_W-1:0]     q_btb_tag_c, f1_btb_tag_c, u_btb_tag_c;
      logic [1:0]               u_btb_kind_c;
      logic                     q_btb_row_rdy_c, u_btb_row_rdy_c, btb_upd_fire_c;
      logic                     q_want_rd_c, q_cam_upd_c, q_cam_pend_c, q_cam_rmw_c;
      logic                     q_cam_hit_c, q_need_sram_c;
      logic [XLEN-1:0]          q_cam_tgt_c;

      logic                     rmw_wr_fire_c, scrub_fire_c, pend_launch_c, direct_upd_c;
      logic                     rmw_pick_w0_c;
      logic [BTB_W0_WORD_W-1:0] rmw_w0_wdata_c;
      logic [BTB_ENTRY_W-1:0]   rmw_w1_wdata_c;

      assign q_btb_tag_c     = {q_pc[XLEN-1:BTB_IDX_W+1], q_pc[0]};
      assign f1_btb_tag_c    = {q_pc_eff[XLEN-1:BTB_IDX_W+1], q_pc_eff[0]};
      assign u_btb_tag_c     = {upd_pc[XLEN-1:BTB_IDX_W+1], upd_pc[0]};
      assign u_btb_kind_c    = upd_is_branch ? KIND_BRANCH : KIND_JUMP;
      assign q_btb_row_rdy_c = !(btb_rst_scrub_q && (q_btb_idx >= btb_scrub_ptr_q));
      assign u_btb_row_rdy_c = !btb_rst_scrub_q || (u_btb_idx < btb_scrub_ptr_q);
      assign btb_upd_fire_c  = !rst && upd_writes_btb && !upd_lp_only_i &&
                               u_btb_idx_ok && !flush && u_btb_row_rdy_c;

      assign q_want_rd_c  = !rst && q_valid && q_btb_idx_ok;
`ifdef MOSAIC_PREDICTOR_MUTANT_NO_BTB_TAG
      assign q_cam_upd_c  = btb_upd_fire_c && (u_btb_idx == q_btb_idx);
      assign q_cam_pend_c = btb_pend_v_q && (btb_pend_idx_q == q_btb_idx);
      assign q_cam_rmw_c  = BTB_2WAY_EN && btb_rmw_v_q && (btb_rmw_idx_q == q_btb_idx);
`else
      assign q_cam_upd_c  = btb_upd_fire_c && (u_btb_idx == q_btb_idx) &&
                            (u_btb_tag_c == q_btb_tag_c) && (u_btb_kind_c == q_kind);
      assign q_cam_pend_c = btb_pend_v_q && (btb_pend_idx_q == q_btb_idx) &&
                            (btb_pend_tag_q == q_btb_tag_c) && (btb_pend_kind_q == q_kind);
      assign q_cam_rmw_c  = BTB_2WAY_EN && btb_rmw_v_q && (btb_rmw_idx_q == q_btb_idx) &&
                            (btb_rmw_tag_q == q_btb_tag_c) && (btb_rmw_kind_q == q_kind);
`endif
      assign q_cam_hit_c   = q_want_rd_c && (q_cam_upd_c || q_cam_pend_c || q_cam_rmw_c);
      assign q_cam_tgt_c   = q_cam_upd_c  ? upd_target
                           : (q_cam_pend_c ? btb_pend_tgt_q : btb_rmw_tgt_q);
      assign q_need_sram_c = q_want_rd_c && q_btb_row_rdy_c && !q_cam_hit_c;

      if (BTB_2WAY_EN) begin : g_btb_w1_1rw
        (* ram_style = "block" *) logic [BTB_ENTRY_W-1:0] btb_w1_sram_q [0:BTB_ENTRIES-1];
        logic [BTB_ENTRY_W-1:0] btb_w1_dout_q;

        always_ff @(posedge clk) begin : ff_btb_w1_1rw
          if (btb_w1_sram_we_c)   btb_w1_sram_q[btb_sram_addr_c] <= btb_w1_sram_wdata_c;
          else if (btb_sram_re_c) btb_w1_dout_q                  <= btb_w1_sram_q[btb_sram_addr_c];
        end
        assign btb_w1_dout_w = btb_w1_dout_q;

        // 2-way Phase-1 RMW tag-hit + PLRU replacement (zero duplicate allocation)
        logic                   w0_v_c, w1_v_c, w0_plru_c, rmw_w0_hit_c, rmw_w1_hit_c;
        logic [1:0]             w0_kind_c, w1_kind_c;
        logic [BTB_TAG_W-1:0]   w0_tag_c, w1_tag_c;
        assign w0_plru_c    = btb_w0_dout_q[BTB_W0_WORD_W-1];
        assign w0_v_c       = btb_w0_dout_q[BTB_ENTRY_W-1];
        assign w0_kind_c    = btb_w0_dout_q[XLEN + BTB_TAG_W +: 2];
        assign w0_tag_c     = btb_w0_dout_q[XLEN +: BTB_TAG_W];
        assign w1_v_c       = btb_w1_dout_q[BTB_ENTRY_W-1];
        assign w1_kind_c    = btb_w1_dout_q[XLEN + BTB_TAG_W +: 2];
        assign w1_tag_c     = btb_w1_dout_q[XLEN +: BTB_TAG_W];
        assign rmw_w0_hit_c = w0_v_c && (w0_tag_c == btb_rmw_tag_q) && (w0_kind_c == btb_rmw_kind_q);
        assign rmw_w1_hit_c = w1_v_c && (w1_tag_c == btb_rmw_tag_q) && (w1_kind_c == btb_rmw_kind_q);
        assign rmw_pick_w0_c = rmw_w0_hit_c || (!rmw_w1_hit_c && (!w0_v_c || (w1_v_c && !w0_plru_c)));
        assign rmw_w0_wdata_c = rmw_pick_w0_c
                                ? {1'b1, 1'b1, btb_rmw_kind_q, btb_rmw_tag_q, btb_rmw_tgt_q}
                                : {1'b0, btb_w0_dout_q[BTB_ENTRY_W-1:0]};
        assign rmw_w1_wdata_c = {1'b1, btb_rmw_kind_q, btb_rmw_tag_q, btb_rmw_tgt_q};
      end else begin : g_btb_1way_1rw
        assign btb_w1_dout_w  = {BTB_ENTRY_W{1'b0}};
        assign rmw_pick_w0_c  = 1'b1;
        assign rmw_w0_wdata_c = {BTB_W0_WORD_W{1'b0}};
        assign rmw_w1_wdata_c = {BTB_ENTRY_W{1'b0}};
        /* verilator lint_off UNUSEDSIGNAL */
        wire _unused_btb_1way = &{1'b0, btb_w1_sram_we_c, btb_w1_sram_wdata_c};
        /* verilator lint_on UNUSEDSIGNAL */
      end

      // 5-priority true 1RW port arbiter (single address, mutually exclusive WE/RE)
      assign rmw_wr_fire_c = !rst && BTB_2WAY_EN && btb_rmw_v_q;
      assign scrub_fire_c  = !rst && !rmw_wr_fire_c && btb_rst_scrub_q &&
                             (!q_need_sram_c || (btb_scrub_age_q == 2'd3));
      assign pend_launch_c = !rst && !rmw_wr_fire_c && !scrub_fire_c && btb_pend_v_q &&
                             (!q_need_sram_c || btb_upd_fire_c || (btb_pend_age_q == 2'd3));
      assign direct_upd_c  = !rst && !rmw_wr_fire_c && !scrub_fire_c && !btb_pend_v_q &&
                             btb_upd_fire_c && !q_need_sram_c;

      // Tie off tage_btb_w0_sel on sync 1RW path (2-way PLRU lives inside g_btb_w0_sync_1rw)
      /* verilator lint_off UNUSEDSIGNAL */
      wire _unused_btb_sync_sel = &{1'b0, tage_btb_w0_sel};
      /* verilator lint_on UNUSEDSIGNAL */

      always_comb begin : comb_btb_1rw_arb
        btb_w0_sram_we_c    = 1'b0;
        btb_w1_sram_we_c    = 1'b0;
        btb_sram_re_c       = 1'b0;
        btb_sram_addr_c     = q_btb_idx;
        btb_w0_sram_wdata_c = {BTB_W0_WORD_W{1'b0}};
        btb_w1_sram_wdata_c = {BTB_ENTRY_W{1'b0}};
        if (rmw_wr_fire_c) begin
          btb_w0_sram_we_c    = 1'b1;
          btb_w1_sram_we_c    = !rmw_pick_w0_c;
          btb_sram_addr_c     = btb_rmw_idx_q;
          btb_w0_sram_wdata_c = rmw_w0_wdata_c;
          btb_w1_sram_wdata_c = rmw_w1_wdata_c;
        end else if (scrub_fire_c) begin
          btb_w0_sram_we_c    = 1'b1;
          btb_w1_sram_we_c    = BTB_2WAY_EN;
          btb_sram_addr_c     = btb_scrub_ptr_q;
          btb_w0_sram_wdata_c = {BTB_W0_WORD_W{1'b0}};
          btb_w1_sram_wdata_c = {BTB_ENTRY_W{1'b0}};
        end else if (pend_launch_c) begin
          btb_sram_addr_c     = btb_pend_idx_q;
          if (BTB_2WAY_EN) begin
            btb_sram_re_c     = 1'b1;
          end else begin
            btb_w0_sram_we_c    = 1'b1;
            btb_w0_sram_wdata_c = BTB_W0_WORD_W'({1'b1, btb_pend_kind_q, btb_pend_tag_q, btb_pend_tgt_q});
          end
        end else if (direct_upd_c) begin
          btb_sram_addr_c     = u_btb_idx;
          if (BTB_2WAY_EN) begin
            btb_sram_re_c     = 1'b1;
          end else begin
            btb_w0_sram_we_c    = 1'b1;
            btb_w0_sram_wdata_c = BTB_W0_WORD_W'({1'b1, u_btb_kind_c, u_btb_tag_c, upd_target});
          end
        end else if (q_need_sram_c) begin
          btb_sram_re_c       = 1'b1;
          btb_sram_addr_c     = q_btb_idx;
        end
      end

      always_ff @(posedge clk) begin : ff_btb_w0_1rw
        if (btb_w0_sram_we_c)   btb_w0_sram_q[btb_sram_addr_c] <= btb_w0_sram_wdata_c;
        else if (btb_sram_re_c) btb_w0_dout_q                  <= btb_w0_sram_q[btb_sram_addr_c];
      end

      always_ff @(posedge clk) begin : ff_btb_sync_ctrl
        if (rst) begin
`ifdef MOSAIC_PREDICTOR_MUTANT_NO_RESET_VALID
          btb_rst_scrub_q  <= 1'b0;
`else
          btb_rst_scrub_q  <= 1'b1;
`endif
          btb_scrub_ptr_q  <= {BTB_IDX_W{1'b0}};
          btb_scrub_age_q  <= 2'd0;
          btb_pend_v_q     <= 1'b0;
          btb_pend_idx_q   <= {BTB_IDX_W{1'b0}};
          btb_pend_tag_q   <= {BTB_TAG_W{1'b0}};
          btb_pend_tgt_q   <= {XLEN{1'b0}};
          btb_pend_kind_q  <= KIND_JUMP;
          btb_pend_age_q   <= 2'd0;
          btb_rmw_v_q      <= 1'b0;
          btb_rmw_idx_q    <= {BTB_IDX_W{1'b0}};
          btb_rmw_tag_q    <= {BTB_TAG_W{1'b0}};
          btb_rmw_tgt_q    <= {XLEN{1'b0}};
          btb_rmw_kind_q   <= KIND_JUMP;
          btb_f1_rd_ok_q   <= 1'b0;
          btb_f1_cam_v_q   <= 1'b0;
          btb_f1_cam_tgt_q <= {XLEN{1'b0}};
        end else begin
          // Cold-reset scrubber progress (starvation-free)
          if (scrub_fire_c) begin
            btb_scrub_age_q <= 2'd0;
            if (btb_scrub_ptr_q == BTB_LAST_IDX) btb_rst_scrub_q <= 1'b0;
            else btb_scrub_ptr_q <= btb_scrub_ptr_q + BTB_IDX_W'(1);
          end else if (btb_rst_scrub_q && !rmw_wr_fire_c && (btb_scrub_age_q != 2'd3)) begin
            btb_scrub_age_q <= btb_scrub_age_q + 2'd1;
          end

          // 2-way Phase-0 -> Phase-1 RMW handoff
          if (BTB_2WAY_EN && pend_launch_c) begin
            btb_rmw_v_q    <= 1'b1;
            btb_rmw_idx_q  <= btb_pend_idx_q;
            btb_rmw_tag_q  <= btb_pend_tag_q;
            btb_rmw_tgt_q  <= btb_pend_tgt_q;
            btb_rmw_kind_q <= btb_pend_kind_q;
          end else if (BTB_2WAY_EN && direct_upd_c) begin
            btb_rmw_v_q    <= 1'b1;
            btb_rmw_idx_q  <= u_btb_idx;
            btb_rmw_tag_q  <= u_btb_tag_c;
            btb_rmw_tgt_q  <= upd_target;
            btb_rmw_kind_q <= u_btb_kind_c;
          end else if (rmw_wr_fire_c) begin
            btb_rmw_v_q <= 1'b0;
          end

          // 1-entry pending update buffer (starvation-free)
          if (btb_upd_fire_c && !direct_upd_c) begin
            btb_pend_v_q    <= 1'b1;
            btb_pend_idx_q  <= u_btb_idx;
            btb_pend_tag_q  <= u_btb_tag_c;
            btb_pend_tgt_q  <= upd_target;
            btb_pend_kind_q <= u_btb_kind_c;
            btb_pend_age_q  <= 2'd0;
          end else if (pend_launch_c) begin
            btb_pend_v_q   <= 1'b0;
            btb_pend_age_q <= 2'd0;
          end else if (btb_pend_v_q && !rmw_wr_fire_c && !scrub_fire_c && (btb_pend_age_q != 2'd3)) begin
            btb_pend_age_q <= btb_pend_age_q + 2'd1;
          end

          // F0 -> F1 read & CAM bypass capture
          if (q_cam_hit_c) begin
            btb_f1_cam_v_q   <= 1'b1;
            btb_f1_cam_tgt_q <= q_cam_tgt_c;
            btb_f1_rd_ok_q   <= 1'b0;
          end else begin
            btb_f1_cam_v_q <= 1'b0;
            btb_f1_rd_ok_q <= q_need_sram_c && btb_sram_re_c && (btb_sram_addr_c == q_btb_idx);
          end
        end
      end

      always_comb begin : comb_btb_sync_f1_hit
        logic                 f1_w0_v, f1_w0_tag_ok, f1_w0_kind_ok, f1_w0_hit;
        logic                 f1_w1_v, f1_w1_tag_ok, f1_w1_kind_ok, f1_w1_hit;
        f1_w0_v       = btb_w0_dout_q[BTB_ENTRY_W-1];
        f1_w0_tag_ok  = (btb_w0_dout_q[XLEN +: BTB_TAG_W] == f1_btb_tag_c);
        f1_w0_kind_ok = (btb_w0_dout_q[XLEN + BTB_TAG_W +: 2] == q_kind_eff);
        f1_w1_v       = btb_w1_dout_w[BTB_ENTRY_W-1];
        f1_w1_tag_ok  = (btb_w1_dout_w[XLEN +: BTB_TAG_W] == f1_btb_tag_c);
        f1_w1_kind_ok = (btb_w1_dout_w[XLEN + BTB_TAG_W +: 2] == q_kind_eff);
`ifdef MOSAIC_PREDICTOR_MUTANT_NO_BTB_TAG
        f1_w0_hit = btb_f1_rd_ok_q && q_btb_idx_ok_eff && f1_w0_v;
        f1_w1_hit = BTB_2WAY_EN && btb_f1_rd_ok_q && q_btb_idx_ok_eff && f1_w1_v;
`else
        f1_w0_hit = btb_f1_rd_ok_q && q_btb_idx_ok_eff && f1_w0_v && f1_w0_tag_ok && f1_w0_kind_ok;
        f1_w1_hit = BTB_2WAY_EN && btb_f1_rd_ok_q && q_btb_idx_ok_eff && f1_w1_v && f1_w1_tag_ok && f1_w1_kind_ok;
`endif
        btb_hit              = (btb_f1_cam_v_q && q_btb_idx_ok_eff) || f1_w0_hit;
        btb_w0_rd_target_c   = btb_f1_cam_v_q ? btb_f1_cam_tgt_q : btb_w0_dout_q[XLEN-1:0];
        btb_w1_sync_hit_w    = !btb_f1_cam_v_q && f1_w1_hit;
        btb_w1_sync_target_w = btb_w1_dout_w[XLEN-1:0];
      end

      assign btb_w0_u_valid_c   = 1'b0;
      assign btb_w0_u_tag_hit_c = 1'b0;
      assign btb_w0_u_kind_c    = 2'd0;
    end
  endgenerate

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
`ifdef MOSAIC_PREDICTOR_MUTANT_NO_BTB_TAG
      assign btb_w1_match  = q_btb_idx_ok && btb_w1_valid[q_btb_idx];
`else
      assign btb_w1_match  = q_btb_idx_ok && btb_w1_valid[q_btb_idx] &&
                             (btb_w1_tag[q_btb_idx] == q_pc) &&
                             (btb_w1_kind[q_btb_idx] == q_kind);
`endif
      assign btb_w1_hit_w    = SYNC_PRED_SRAM ? btb_w1_sync_hit_w    : btb_w1_match;
      assign btb_w1_target_w = SYNC_PRED_SRAM ? btb_w1_sync_target_w : btb_w1_target[q_btb_idx];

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
      assign u_w0_match = btb_w0_u_tag_hit_c && (btb_w0_u_kind_c == u_kind);
      assign u_w1_match = btb_w1_valid[u_btb_idx] &&
                          (btb_w1_tag[u_btb_idx] == upd_pc) &&
                          (btb_w1_kind[u_btb_idx] == u_kind);
      assign upd_btb_w0_sel = u_w0_match ||
                              (!u_w1_match && (!btb_w0_u_valid_c ||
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
      assign u_base_pred = u_bpu_valid_c ? u_bpu_ctr_c[1] : 1'b0;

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
      // Wave 10D-1 / Wave 20B.2 WIDE_PRED (W4-W10) / MCU_PRED (W1):
      //   - 6x1024 (WIDE_PRED) or 6x512 (MCU_PRED) TAGE (128b GHR + 16b PHR)
      //     with valid + u_hi + u_lo folded into 17b bank memory + row scrubber
      //   - 3-table Statistical Corrector (SC) with folded valid + row scrubber
      //   - Parameterized Loop Predictor (LP_ENTRIES, default 64 / 32 MCU) with
      //     metadata folded into 3R1W memory + per-entry 2-level pre-decoded iter
      //   - 2-way BTB + 3-table Tagged ITTAGE with folded valid/u + row scrubber
      localparam int unsigned WT_TAGE_N     = WIDE_PRED ? 1024 : 512;
      localparam int unsigned WT_TAGE_W     = $clog2(WT_TAGE_N);
      localparam int unsigned WT_TAGE_ROWS  = WT_TAGE_N >> 2;  // 4x17b=68b/row -> 256/128-cyc scrub
      localparam int unsigned WT_TAGE_ROW_W = WT_TAGE_W - 2;
      localparam int unsigned WT_LP_N       = WIDE_PRED ? LP_ENTRIES
                                                        : ((LP_ENTRIES < 32) ? LP_ENTRIES : 32);
      localparam int unsigned WT_LP_W       = (WT_LP_N <= 1) ? 1 : $clog2(WT_LP_N);
      localparam int unsigned WT_LP_TAG_W   = 19 - WT_LP_W;
      localparam int unsigned WT_LP_META_W  = WT_LP_TAG_W + 12; // {tag, past_iter[9:0], conf[1:0]}
      localparam int unsigned WT_SC_N       = 256;
      localparam int unsigned WT_SC_W       = $clog2(WT_SC_N);
      localparam int unsigned WT_SC_ROWS    = WT_SC_N >> 2;    // 4x7b=28b/row -> 64-cyc scrub
      localparam int unsigned WT_SC_ROW_W   = WT_SC_W - 2;
      localparam int unsigned WT_ITT0_N     = WIDE_PRED ? 256 : 128;
      localparam int unsigned WT_ITT0_W     = $clog2(WT_ITT0_N);
      localparam int unsigned WT_ITT12_N    = WIDE_PRED ? 128 : 64;
      localparam int unsigned WT_ITT12_W    = $clog2(WT_ITT12_N);
      localparam int unsigned WT_ITT_ROWS   = WT_ITT0_N >> 2;  // 64/32 rows (itt0 4x17b, itt1/2 2x18b)
      localparam int unsigned WT_ITT_ROW_W  = WT_ITT0_W - 2;

      // Balanced binary XOR trees for TAGE index and tag hashing (depth <= 5).
      function automatic logic [WT_TAGE_W-1:0] wt_index(
          input int unsigned  tbl,
          input logic [29:1]  pc,
          input logic [127:0] ghr,
          input logic [15:0]  phr
      );
        logic [9:0] base_h;
        logic [9:0] g01, g23, g03, g45, g67, g47, g07, g89, gab, g8b, g8c;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [9:0] h10;
        /* verilator lint_on UNUSEDSIGNAL */
        begin
          base_h = (pc[10:1] ^ pc[20:11]) ^ {1'b0, pc[29:21]};
          g01 = ghr[9:0]   ^ ghr[19:10];
          g23 = ghr[29:20] ^ ghr[39:30];
          g03 = g01 ^ g23;
          g45 = ghr[49:40] ^ ghr[59:50];
          g67 = ghr[69:60] ^ ghr[79:70];
          g47 = g45 ^ g67;
          g07 = g03 ^ g47;
          g89 = ghr[89:80] ^ ghr[99:90];
          gab = ghr[109:100] ^ ghr[119:110];
          g8b = g89 ^ gab;
          g8c = g8b ^ {2'd0, ghr[127:120]};
          case (tbl)
            1: h10 = base_h ^ ({ghr[3:0], 2'b00, ghr[3:0]} ^ {2'b00, ghr[1:0], ghr[3:0], 2'b00});
            2: h10 = base_h ^ ghr[9:0];
            3: h10 = (base_h ^ phr[9:0]) ^ (g01 ^ {8'd0, ghr[21:20]});
            4: h10 = ((base_h ^ {6'd0, ghr[43:40]}) ^ (phr[9:0] ^ {4'd0, phr[15:10]})) ^ g03;
            5: h10 = (base_h ^ (phr[9:0] ^ {phr[5:0], phr[15:12]})) ^ g07;
            default: h10 = (base_h ^ (phr[9:0] ^ {phr[15:10], phr[3:0]})) ^ (g07 ^ g8c);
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
        logic [10:0] t01, t23, t03, t45, t67, t47, t89, tab, t8b;
        begin
          base_t = (pc[11:1] ^ pc[22:12]) ^ {2'd0, pc[31:23]};
          t01 = ghr[10:0]   ^ ghr[21:11];
          t23 = ghr[32:22]  ^ ghr[43:33];
          t03 = t01 ^ t23;
          t45 = ghr[54:44]  ^ ghr[65:55];
          t67 = ghr[76:66]  ^ ghr[87:77];
          t47 = t45 ^ t67;
          t89 = ghr[98:88]  ^ ghr[109:99];
          tab = ghr[120:110] ^ {4'd0, ghr[127:121]};
          t8b = t89 ^ tab;
          case (tbl)
            1: wt_tag_fn = base_t ^ {ghr[3:0], pc[1], ghr[3:0], ghr[1:0]};
            2: wt_tag_fn = base_t ^ {ghr[8:0], ghr[9], pc[1]};
            3: wt_tag_fn = (base_t ^ phr[10:0]) ^ t01;
            4: wt_tag_fn = (base_t ^ (phr[10:0] ^ {phr[4:0], phr[15:10]})) ^ t03;
            5: wt_tag_fn = (base_t ^ phr[15:5]) ^ (t03 ^ (t45 ^ (ghr[76:66] ^ {8'd0, ghr[79:77]})));
            default: wt_tag_fn = (base_t ^ (phr[15:5] ^ {phr[5:0], phr[15:11]})) ^ ((t03 ^ t47) ^ t8b);
          endcase
        end
      endfunction

      // Balanced 8x8-bit parallel unsigned comparator (avoids 64-bit ripple subtractor).
      function automatic logic wt_lt_u64(
          input logic [XLEN-1:0] a,
          input logic [XLEN-1:0] b
      );
        logic [63:0] a64, b64;
        logic [7:0]  lt8;
        logic [7:1]  eq8;
        logic [3:0]  lt16;
        logic [3:1]  eq16;
        logic [1:0]  lt32;
        logic        eq32_hi;
        begin
          a64 = 64'(a);
          b64 = 64'(b);
          for (int k = 0; k < 8; k++) begin
            lt8[k] = (a64[8*k +: 8] < b64[8*k +: 8]);
          end
          for (int k = 1; k < 8; k++) begin
            eq8[k] = (a64[8*k +: 8] == b64[8*k +: 8]);
          end
          for (int j = 0; j < 4; j++) begin
            lt16[j] = lt8[2*j+1] | (eq8[2*j+1] & lt8[2*j]);
          end
          for (int j = 1; j < 4; j++) begin
            eq16[j] = eq8[2*j+1] & eq8[2*j];
          end
          lt32[0] = lt16[1] | (eq16[1] & lt16[0]);
          lt32[1] = lt16[3] | (eq16[3] & lt16[2]);
          eq32_hi = eq16[3] & eq16[2];
          wt_lt_u64 = lt32[1] | (eq32_hi & lt32[0]);
        end
      endfunction

      // 3:2 CSA + single 8-bit adder for 3-table SC signed sum.
      function automatic logic signed [7:0] w_sc_sum3(
          input logic signed [7:0] a,
          input logic signed [7:0] b,
          input logic signed [7:0] c
      );
        logic [7:0] csa_s, csa_c;
        begin
          csa_s = a ^ b ^ c;
          csa_c = {(a[6:0] & b[6:0]) | (b[6:0] & c[6:0]) | (a[6:0] & c[6:0]), 1'b0};
          w_sc_sum3 = signed'(csa_s + csa_c);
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

      if (!SYNC_PRED_SRAM) begin : g_wt_async
      // 6 x WT_TAGE_N TAGE arrays: Wave 20B.2 folds `valid` + `u_hi` + `u_lo`
      // directly into each 17-bit bank word `{valid, u_hi, u_lo, tag[10:0], ctr[2:0]}`
      // with a lightweight cold-reset & gradual aging scrubber (-12,288 FFs).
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

      // Shared TAGE cold-reset & gradual alternating u_hi/u_lo aging scrubber
      logic                     wt_rst_scrub_q;
      logic                     wt_age_active_q;
      logic                     wt_age_lsb_q;
      logic [WT_TAGE_ROW_W-1:0] wt_scrub_ptr_q;

      // Loop Predictor:
      // - Static per-entry metadata `{tag, past_iter[9:0], conf[1:0]}` folded into
      //   a clean 3R1W memory (`lp_meta_mem_q`), shedding 1,664 FFs (at 64 entries)
      //   and eliminating 64:1 tag muxes from stdcell logic. (Every valid entry has
      //   backward taken direction = 1, removing redundant `lp_dir_q`.)
      // - Dynamic speculative/architectural iteration counters stay in per-entry FFs
      //   for single-cycle `ghr_recover_i` bulk restore, updated via per-entry
      //   2-level pre-decoded enables (max fanout <= 10, zero 64:1 update muxes).
      (* ram_style = "block" *) logic [WT_LP_META_W-1:0] lp_meta_mem_q [0:WT_LP_N-1];
      logic [WT_LP_N-1:0]       lp_valid;
      logic [WT_LP_N-1:0][9:0]  lp_arch_iter;
      logic [WT_LP_N-1:0][9:0]  lp_spec_iter;

      // 3-table Statistical Corrector (SC): 3 x (WT_SC_ROWS x 28b = 4x7b `{valid, ctr[5:0]}`)
      // with 64-cycle cold-reset row scrubber (sheds 768 FFs).
      (* ram_style = "block" *) logic [27:0] sc_mem0 [0:WT_SC_ROWS-1];
      (* ram_style = "block" *) logic [27:0] sc_mem1 [0:WT_SC_ROWS-1];
      (* ram_style = "block" *) logic [27:0] sc_mem2 [0:WT_SC_ROWS-1];
      logic                     sc_rst_scrub_q;
      logic [WT_SC_ROW_W-1:0]   sc_scrub_ptr_q;
      logic [6:0]               sc_thresh_q;
      logic [6:0]               sc_thresh_m1_c;
      assign sc_thresh_m1_c = sc_thresh_q - 7'd1;

      // 2-Way BTB (Way 1)
      logic [XLEN-1:0]        btb_w1_tag    [BTB_ENTRIES];
      logic [XLEN-1:0]        btb_w1_target [BTB_ENTRIES];
      logic [1:0]             btb_w1_kind   [BTB_ENTRIES];
      logic [BTB_ENTRIES-1:0] btb_w1_valid;
      logic [BTB_ENTRIES-1:0] btb_lru_q;

      // 3-table Tagged ITTAGE: valid + u folded into packed row tag memories
      // (`64x68b` 4-wide for table 0, `64x36b` 2-wide for tables 1/2) -> 64/32-cycle
      // lockstep cold-reset & gradual u-aging scrubber (sheds 768 FFs).
      (* ram_style = "block" *) logic [67:0] itt_tag0 [0:WT_ITT_ROWS-1]; // 4 x {valid, tag[15:0]}
      logic [XLEN-1:0]                       itt_tgt0 [0:WT_ITT0_N-1];
      (* ram_style = "block" *) logic [35:0] itt_tag1 [0:WT_ITT_ROWS-1]; // 2 x {valid, u, tag[15:0]}
      logic [XLEN-1:0]                       itt_tgt1 [0:WT_ITT12_N-1];
      (* ram_style = "block" *) logic [35:0] itt_tag2 [0:WT_ITT_ROWS-1]; // 2 x {valid, u, tag[15:0]}
      logic [XLEN-1:0]                       itt_tgt2 [0:WT_ITT12_N-1];
      logic [9:0]              itt_tick_q;
      logic                    itt_rst_scrub_q;
      logic                    itt_age_active_q;
      logic [WT_ITT_ROW_W-1:0] itt_scrub_ptr_q;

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
`ifdef MOSAIC_PREDICTOR_MUTANT_NO_BTB_TAG
      assign btb_w1_match  = q_btb_idx_ok && btb_w1_valid[q_btb_idx];
`else
      assign btb_w1_match  = q_btb_idx_ok && btb_w1_valid[q_btb_idx] &&
                             (btb_w1_tag[q_btb_idx] == q_pc) &&
                             (btb_w1_kind[q_btb_idx] == q_kind);
`endif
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

      // 3-table Tagged ITTAGE lookup (RE-gated by q_itt_re_c; packed rows)
      /* verilator lint_off UNUSEDSIGNAL */
      logic [7:0]              q_itt_raw0;
      logic [6:0]              q_itt_raw1, q_itt_raw2;
      /* verilator lint_on UNUSEDSIGNAL */
      logic [WT_ITT0_W-1:0]    q_itt_idx0, q_itt_raddr0;
      logic [WT_ITT12_W-1:0]   q_itt_idx1, q_itt_idx2, q_itt_raddr1, q_itt_raddr2;
      logic [WT_ITT_ROW_W-1:0] q_itt_rrow0, q_itt_rrow1, q_itt_rrow2;
      logic [67:0]             q_itt_row0;
      logic [35:0]             q_itt_row1, q_itt_row2;
      logic [15:0]             q_itt_tag0, q_itt_tag1, q_itt_tag2;
      logic [16:0]             q_itt_rd0;
      logic [17:0]             q_itt_rd1, q_itt_rd2;
      logic                    q_itt_v0, q_itt_v1, q_itt_v2;
      logic                    q_itt_hit0, q_itt_hit1, q_itt_hit2;
      assign q_itt_raw0 = q_pc[8:1] ^ spec_ghr128_q[7:0] ^ spec_phr16_q[7:0];
      assign q_itt_raw1 = (q_pc[7:1] ^ spec_phr16_q[6:0]) ^
                          ((spec_ghr128_q[6:0] ^ spec_ghr128_q[13:7]) ^ spec_ghr128_q[20:14]);
      assign q_itt_raw2 = (q_pc[7:1] ^ spec_phr16_q[13:7]) ^
                          ((spec_ghr128_q[27:21] ^ spec_ghr128_q[48:42]) ^
                           (spec_ghr128_q[69:63] ^ spec_ghr128_q[90:84]));
      assign q_itt_idx0 = WIDE_PRED ? q_itt_raw0[WT_ITT0_W-1:0]
                                    : (q_itt_raw0[WT_ITT0_W-1:0] ^ {{(WT_ITT0_W-1){1'b0}}, q_itt_raw0[7]});
      assign q_itt_idx1 = WIDE_PRED ? q_itt_raw1[WT_ITT12_W-1:0]
                                    : (q_itt_raw1[WT_ITT12_W-1:0] ^ {{(WT_ITT12_W-1){1'b0}}, q_itt_raw1[6]});
      assign q_itt_idx2 = WIDE_PRED ? q_itt_raw2[WT_ITT12_W-1:0]
                                    : (q_itt_raw2[WT_ITT12_W-1:0] ^ {{(WT_ITT12_W-1){1'b0}}, q_itt_raw2[6]});
      assign q_itt_raddr0 = q_itt_re_c ? q_itt_idx0 : {WT_ITT0_W{1'b0}};
      assign q_itt_raddr1 = q_itt_re_c ? q_itt_idx1 : {WT_ITT12_W{1'b0}};
      assign q_itt_raddr2 = q_itt_re_c ? q_itt_idx2 : {WT_ITT12_W{1'b0}};
      assign q_itt_rrow0  = q_itt_raddr0[WT_ITT0_W-1:2];
      assign q_itt_rrow1  = q_itt_raddr1[WT_ITT12_W-1:1];
      assign q_itt_rrow2  = q_itt_raddr2[WT_ITT12_W-1:1];
      assign q_itt_tag0 = (q_pc[16:1] ^ q_pc[32:17]) ^ (spec_ghr128_q[15:0] ^ spec_phr16_q);
      assign q_itt_tag1 = (q_pc[16:1] ^ q_pc[32:17]) ^
                          ((spec_ghr128_q[31:16] ^ spec_ghr128_q[15:0]) ^
                           {spec_phr16_q[7:0], spec_phr16_q[15:8]});
      assign q_itt_tag2 = (q_pc[16:1] ^ spec_phr16_q) ^
                          ((spec_ghr128_q[63:48] ^ spec_ghr128_q[95:80]) ^ spec_ghr128_q[127:112]);
      assign q_itt_row0 = q_itt_re_c ? itt_tag0[q_itt_rrow0] : 68'd0;
      assign q_itt_row1 = q_itt_re_c ? itt_tag1[q_itt_rrow1] : 36'd0;
      assign q_itt_row2 = q_itt_re_c ? itt_tag2[q_itt_rrow2] : 36'd0;
      assign q_itt_rd0  = q_itt_row0[17*q_itt_raddr0[1:0] +: 17];
      assign q_itt_rd1  = q_itt_raddr1[0] ? q_itt_row1[35:18] : q_itt_row1[17:0];
      assign q_itt_rd2  = q_itt_raddr2[0] ? q_itt_row2[35:18] : q_itt_row2[17:0];
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_q_itt_u;
      assign unused_q_itt_u = q_itt_rd1[16] ^ q_itt_rd2[16];
      /* verilator lint_on UNUSEDSIGNAL */
      assign q_itt_v0 = q_itt_re_c && q_itt_rd0[16] &&
                        !(itt_rst_scrub_q && (q_itt_rrow0 >= itt_scrub_ptr_q));
      assign q_itt_v1 = q_itt_re_c && q_itt_rd1[17] &&
                        !(itt_rst_scrub_q && (q_itt_rrow1 >= itt_scrub_ptr_q));
      assign q_itt_v2 = q_itt_re_c && q_itt_rd2[17] &&
                        !(itt_rst_scrub_q && (q_itt_rrow2 >= itt_scrub_ptr_q));
      assign q_itt_hit0 = q_itt_v0 && (q_itt_rd0[15:0] == q_itt_tag0);
      assign q_itt_hit1 = q_itt_v1 && (q_itt_rd1[15:0] == q_itt_tag1);
      assign q_itt_hit2 = q_itt_v2 && (q_itt_rd2[15:0] == q_itt_tag2);
      assign ibtb_hit_w    = q_itt_hit2 || q_itt_hit1 || q_itt_hit0;
      assign ibtb_target_w = !q_itt_re_c ? {XLEN{1'b0}}
                           : (q_itt_hit2 ? itt_tgt2[q_itt_raddr2]
                           : (q_itt_hit1 ? itt_tgt1[q_itt_raddr1] : itt_tgt0[q_itt_raddr0]));

      // 2-way BTB replacement/update select
      logic [1:0] u_kind;
      logic       u_w0_match, u_w1_match, upd_btb_w0_sel, upd_btb_w1_sel;
      assign u_kind     = upd_is_branch ? KIND_BRANCH : KIND_JUMP;
      assign u_w0_match = btb_w0_u_tag_hit_c && (btb_w0_u_kind_c == u_kind);
      assign u_w1_match = btb_w1_valid[u_btb_idx] && (btb_w1_tag[u_btb_idx] == upd_pc) && (btb_w1_kind[u_btb_idx] == u_kind);
      assign upd_btb_w0_sel = u_w0_match || (!u_w1_match && (!btb_w0_u_valid_c || (btb_w1_valid[u_btb_idx] && !btb_lru_q[u_btb_idx])));
      assign upd_btb_w1_sel = !upd_btb_w0_sel;
      assign tage_btb_w0_sel = upd_btb_w0_sel;

      // 3-table ITTAGE update lookup (reuses u-port for gradual u aging on idle cycles)
      /* verilator lint_off UNUSEDSIGNAL */
      logic [7:0]              u_itt_raw0;
      logic [6:0]              u_itt_raw1, u_itt_raw2;
      /* verilator lint_on UNUSEDSIGNAL */
      logic [WT_ITT0_W-1:0]    u_itt_idx0;
      logic [WT_ITT12_W-1:0]   u_itt_idx1, u_itt_idx2;
      logic [WT_ITT_ROW_W-1:0] u_itt_rrow0, u_itt_rrow1, u_itt_rrow2;
      logic [15:0]             u_itt_tag0, u_itt_tag1, u_itt_tag2;
      logic                    u_itt12_bank_re_c;
      logic [67:0]             u_itt_row0;
      logic [35:0]             u_itt_row1, u_itt_row2;
      logic [16:0]             u_itt_rd0;
      logic [17:0]             u_itt_rd1, u_itt_rd2;
      logic                    u_itt0_row_ready_c, u_itt1_row_ready_c, u_itt2_row_ready_c;
      logic                    u_itt_v0, u_itt_v1, u_itt_v2, u_itt_u1, u_itt_u2;
      logic                    u_itt_hit0, u_itt_hit1, u_itt_hit2;
      logic [1:0]              u_itt_prov;
      assign u_itt_raw0 = upd_pc[8:1] ^ eff_upd_ghr128[7:0] ^ upd_phr16_i[7:0];
      assign u_itt_raw1 = (upd_pc[7:1] ^ upd_phr16_i[6:0]) ^
                          ((eff_upd_ghr128[6:0] ^ eff_upd_ghr128[13:7]) ^ eff_upd_ghr128[20:14]);
      assign u_itt_raw2 = (upd_pc[7:1] ^ upd_phr16_i[13:7]) ^
                          ((eff_upd_ghr128[27:21] ^ eff_upd_ghr128[48:42]) ^
                           (eff_upd_ghr128[69:63] ^ eff_upd_ghr128[90:84]));
      assign u_itt_idx0 = WIDE_PRED ? u_itt_raw0[WT_ITT0_W-1:0]
                                    : (u_itt_raw0[WT_ITT0_W-1:0] ^ {{(WT_ITT0_W-1){1'b0}}, u_itt_raw0[7]});
      assign u_itt_idx1 = WIDE_PRED ? u_itt_raw1[WT_ITT12_W-1:0]
                                    : (u_itt_raw1[WT_ITT12_W-1:0] ^ {{(WT_ITT12_W-1){1'b0}}, u_itt_raw1[6]});
      assign u_itt_idx2 = WIDE_PRED ? u_itt_raw2[WT_ITT12_W-1:0]
                                    : (u_itt_raw2[WT_ITT12_W-1:0] ^ {{(WT_ITT12_W-1){1'b0}}, u_itt_raw2[6]});
      assign u_itt12_bank_re_c = u_itt_re_c || (!itt_rst_scrub_q && itt_age_active_q);
      assign u_itt_rrow0 = u_itt_re_c ? u_itt_idx0[WT_ITT0_W-1:2] : {WT_ITT_ROW_W{1'b0}};
      assign u_itt_rrow1 = u_itt_re_c ? u_itt_idx1[WT_ITT12_W-1:1]
                                      : ((!itt_rst_scrub_q && itt_age_active_q) ? itt_scrub_ptr_q : {WT_ITT_ROW_W{1'b0}});
      assign u_itt_rrow2 = u_itt_re_c ? u_itt_idx2[WT_ITT12_W-1:1]
                                      : ((!itt_rst_scrub_q && itt_age_active_q) ? itt_scrub_ptr_q : {WT_ITT_ROW_W{1'b0}});
      assign u_itt_tag0 = (upd_pc[16:1] ^ upd_pc[32:17]) ^ (eff_upd_ghr128[15:0] ^ upd_phr16_i);
      assign u_itt_tag1 = (upd_pc[16:1] ^ upd_pc[32:17]) ^
                          ((eff_upd_ghr128[31:16] ^ eff_upd_ghr128[15:0]) ^
                           {upd_phr16_i[7:0], upd_phr16_i[15:8]});
      assign u_itt_tag2 = (upd_pc[16:1] ^ upd_phr16_i) ^
                          ((eff_upd_ghr128[63:48] ^ eff_upd_ghr128[95:80]) ^ eff_upd_ghr128[127:112]);
      assign u_itt_row0 = u_itt_re_c ? itt_tag0[u_itt_rrow0] : 68'd0;
      assign u_itt_row1 = u_itt12_bank_re_c ? itt_tag1[u_itt_rrow1] : 36'd0;
      assign u_itt_row2 = u_itt12_bank_re_c ? itt_tag2[u_itt_rrow2] : 36'd0;
      assign u_itt_rd0  = u_itt_row0[17*u_itt_idx0[1:0] +: 17];
      assign u_itt_rd1  = u_itt_idx1[0] ? u_itt_row1[35:18] : u_itt_row1[17:0];
      assign u_itt_rd2  = u_itt_idx2[0] ? u_itt_row2[35:18] : u_itt_row2[17:0];
      assign u_itt0_row_ready_c = !itt_rst_scrub_q || (u_itt_idx0[WT_ITT0_W-1:2] < itt_scrub_ptr_q);
      assign u_itt1_row_ready_c = !itt_rst_scrub_q || (u_itt_idx1[WT_ITT12_W-1:1] < itt_scrub_ptr_q);
      assign u_itt2_row_ready_c = !itt_rst_scrub_q || (u_itt_idx2[WT_ITT12_W-1:1] < itt_scrub_ptr_q);
      assign u_itt_v0 = u_itt_re_c && u_itt_rd0[16] && u_itt0_row_ready_c;
      assign u_itt_v1 = u_itt_re_c && u_itt_rd1[17] && u_itt1_row_ready_c;
      assign u_itt_v2 = u_itt_re_c && u_itt_rd2[17] && u_itt2_row_ready_c;
      assign u_itt_u1 = u_itt_v1 && u_itt_rd1[16];
      assign u_itt_u2 = u_itt_v2 && u_itt_rd2[16];
      assign u_itt_hit0 = u_itt_v0 && (u_itt_rd0[15:0] == u_itt_tag0);
      assign u_itt_hit1 = u_itt_v1 && (u_itt_rd1[15:0] == u_itt_tag1);
      assign u_itt_hit2 = u_itt_v2 && (u_itt_rd2[15:0] == u_itt_tag2);
      assign u_itt_prov = u_itt_hit2 ? 2'd3 : (u_itt_hit1 ? 2'd2 : (u_itt_hit0 ? 2'd1 : 2'd0));

      // Primary query: 6-table TAGE (RE-gated by q_tage_re_c) with parallel one-hot prov/alt
      logic [WT_TAGE_W-1:0] q_idx [1:6];
      logic [10:0]          q_tag [1:6];
      logic [6:1]           q_hit;
      for (genvar gt = 1; gt <= 6; gt++) begin : g_wq_idx
        assign q_idx[gt] = wt_index(gt, q_pc[29:1], spec_ghr128_q, spec_phr16_q);
        assign q_tag[gt] = wt_tag_fn(gt, q_pc[31:1], spec_ghr128_q, spec_phr16_q);
        assign q_hit[gt] = q_tage_re_c && q_tage_val_rd[gt] && (q_tage_tag_rd[gt] == q_tag[gt]);
      end

      logic [6:1] q_prov_oh;
      logic [5:1] q_rem_hit, q_alt_oh;
      logic       q_prov_any, q_alt_any;
      logic [2:0] q_prov_ctr;
      logic       q_alt_bit, q_alt_pred, q_prov_weak, q_tage_base_dir;
      always_comb begin
        q_prov_oh[6] = q_hit[6];
        q_prov_oh[5] = q_hit[5] && !q_hit[6];
        q_prov_oh[4] = q_hit[4] && !(|q_hit[6:5]);
        q_prov_oh[3] = q_hit[3] && !(|q_hit[6:4]);
        q_prov_oh[2] = q_hit[2] && !(|q_hit[6:3]);
        q_prov_oh[1] = q_hit[1] && !(|q_hit[6:2]);
        q_prov_any   = |q_hit[6:1];

        q_rem_hit    = q_hit[5:1] & ~q_prov_oh[5:1];
        q_alt_oh[5]  = q_rem_hit[5];
        q_alt_oh[4]  = q_rem_hit[4] && !q_rem_hit[5];
        q_alt_oh[3]  = q_rem_hit[3] && !(|q_rem_hit[5:4]);
        q_alt_oh[2]  = q_rem_hit[2] && !(|q_rem_hit[5:3]);
        q_alt_oh[1]  = q_rem_hit[1] && !(|q_rem_hit[5:2]);
        q_alt_any    = |q_rem_hit[5:1];

        q_prov_ctr = ({3{q_prov_oh[6]}} & q_tage_ctr_rd[6]) |
                     ({3{q_prov_oh[5]}} & q_tage_ctr_rd[5]) |
                     ({3{q_prov_oh[4]}} & q_tage_ctr_rd[4]) |
                     ({3{q_prov_oh[3]}} & q_tage_ctr_rd[3]) |
                     ({3{q_prov_oh[2]}} & q_tage_ctr_rd[2]) |
                     ({3{q_prov_oh[1]}} & q_tage_ctr_rd[1]) |
                     ({3{!q_prov_any}}  & 3'd4);
        q_alt_bit  = (q_alt_oh[5] & q_tage_ctr_rd[5][2]) |
                     (q_alt_oh[4] & q_tage_ctr_rd[4][2]) |
                     (q_alt_oh[3] & q_tage_ctr_rd[3][2]) |
                     (q_alt_oh[2] & q_tage_ctr_rd[2][2]) |
                     (q_alt_oh[1] & q_tage_ctr_rd[1][2]);
        q_alt_pred      = q_alt_any ? q_alt_bit : bpu_entry_taken;
        q_prov_weak     = (q_prov_ctr == 3'd3) || (q_prov_ctr == 3'd4);
        q_tage_base_dir = !q_prov_any ? bpu_entry_taken
                        : ((q_prov_weak && use_alt_on_na_q[3]) ? q_alt_pred : q_prov_ctr[2]);
      end

      // Primary query: Loop Predictor (metadata read from 3R1W lp_meta_mem_q;
      // never gated by spec_br_valid_i to keep core query->spec_br path acyclic)
      logic [WT_LP_W-1:0]        q_lp_idx;
      logic [WT_LP_TAG_W-1:0]    q_lp_tag, q_lp_tag_rd;
      logic [WT_LP_META_W-1:0]   q_lp_meta_rd;
      logic [9:0]                q_lp_past_rd;
      logic [1:0]                q_lp_conf_rd;
      logic                      q_lp_hit, q_lp_taken;
      assign q_lp_idx     = q_pc[WT_LP_W:1];
      assign q_lp_tag     = q_pc[19:WT_LP_W+1];
      assign q_lp_meta_rd = lp_meta_mem_q[q_lp_idx];
      assign q_lp_tag_rd  = q_lp_meta_rd[WT_LP_META_W-1:12];
      assign q_lp_past_rd = q_lp_meta_rd[11:2];
      assign q_lp_conf_rd = q_lp_meta_rd[1:0];
      assign q_lp_hit     = q_valid && lp_valid[q_lp_idx] && (q_lp_tag_rd == q_lp_tag) &&
                            (q_lp_conf_rd >= 2'd2) && (q_lp_past_rd >= 10'd2);
      assign q_lp_taken   = (lp_spec_iter[q_lp_idx] != q_lp_past_rd);

      // Primary query: 3-table Statistical Corrector (folded valid + 3:2 CSA + negate-free compare)
      /* verilator lint_off UNUSEDSIGNAL */
      logic [7:0]           q_sc_raw0, q_sc_raw1, q_sc_raw2;
      /* verilator lint_on UNUSEDSIGNAL */
      logic [WT_SC_W-1:0]     q_sc_idx0, q_sc_idx1, q_sc_idx2;
      logic [WT_SC_ROW_W-1:0] q_sc_rrow0, q_sc_rrow1, q_sc_rrow2;
      logic [27:0]            q_sc_row0, q_sc_row1, q_sc_row2;
      logic [6:0]             q_sc_rd0, q_sc_rd1, q_sc_rd2;
      logic                   q_sc_v0, q_sc_v1, q_sc_v2;
      logic signed [7:0]      q_sc_sum;
      logic                   q_sc_mag_ok;
      logic                   q_sc_any_v, q_sc_low_conf, q_sc_dir, q_sc_override;
      assign q_sc_raw0  = q_pc[8:1] ^ {4'd0, spec_ghr128_q[3:0]} ^ {spec_ghr128_q[3:0], 4'd0};
      assign q_sc_raw1  = q_pc[8:1] ^ spec_ghr128_q[7:0] ^ spec_phr16_q[7:0];
      assign q_sc_raw2  = (q_pc[8:1] ^ spec_phr16_q[15:8]) ^ (spec_ghr128_q[15:8] ^ spec_ghr128_q[7:0]);
      assign q_sc_idx0  = q_sc_raw0[WT_SC_W-1:0];
      assign q_sc_idx1  = q_sc_raw1[WT_SC_W-1:0];
      assign q_sc_idx2  = q_sc_raw2[WT_SC_W-1:0];
      assign q_sc_rrow0 = q_sc_re_c ? q_sc_idx0[WT_SC_W-1:2] : {WT_SC_ROW_W{1'b0}};
      assign q_sc_rrow1 = q_sc_re_c ? q_sc_idx1[WT_SC_W-1:2] : {WT_SC_ROW_W{1'b0}};
      assign q_sc_rrow2 = q_sc_re_c ? q_sc_idx2[WT_SC_W-1:2] : {WT_SC_ROW_W{1'b0}};
      assign q_sc_row0  = q_sc_re_c ? sc_mem0[q_sc_rrow0] : 28'd0;
      assign q_sc_row1  = q_sc_re_c ? sc_mem1[q_sc_rrow1] : 28'd0;
      assign q_sc_row2  = q_sc_re_c ? sc_mem2[q_sc_rrow2] : 28'd0;
      assign q_sc_rd0   = q_sc_row0[7*q_sc_idx0[1:0] +: 7];
      assign q_sc_rd1   = q_sc_row1[7*q_sc_idx1[1:0] +: 7];
      assign q_sc_rd2   = q_sc_row2[7*q_sc_idx2[1:0] +: 7];
      assign q_sc_v0    = q_sc_re_c && q_sc_rd0[6] && !(sc_rst_scrub_q && (q_sc_rrow0 >= sc_scrub_ptr_q));
      assign q_sc_v1    = q_sc_re_c && q_sc_rd1[6] && !(sc_rst_scrub_q && (q_sc_rrow1 >= sc_scrub_ptr_q));
      assign q_sc_v2    = q_sc_re_c && q_sc_rd2[6] && !(sc_rst_scrub_q && (q_sc_rrow2 >= sc_scrub_ptr_q));
      always_comb begin
        logic signed [7:0] s0, s1, s2;
        s0 = q_sc_v0 ? signed'({{2{q_sc_rd0[5]}}, q_sc_rd0[5:0]}) : 8'sd0;
        s1 = q_sc_v1 ? signed'({{2{q_sc_rd1[5]}}, q_sc_rd1[5:0]}) : 8'sd0;
        s2 = q_sc_v2 ? signed'({{2{q_sc_rd2[5]}}, q_sc_rd2[5:0]}) : 8'sd0;
        q_sc_sum = w_sc_sum3(s0, s1, s2);
      end
      assign q_sc_mag_ok   = q_sc_sum[7] ? (unsigned'(~q_sc_sum) >= {1'b0, sc_thresh_m1_c})
                                         : (unsigned'(q_sc_sum)  >= {1'b0, sc_thresh_q});
      assign q_sc_dir      = !q_sc_sum[7];
      assign q_sc_any_v    = q_sc_v0 || q_sc_v1 || q_sc_v2;
      assign q_sc_low_conf = !q_prov_any || q_prov_weak;
      assign q_sc_override = !q_lp_hit && q_sc_any_v && q_sc_low_conf &&
                             q_sc_mag_ok && (q_sc_dir != q_tage_base_dir);

      assign tage_dir_valid = q_valid && (q_lp_hit || q_sc_override || q_prov_any);
      assign tage_dir_taken = q_lp_hit ? q_lp_taken
                            : (q_sc_override ? q_sc_dir : q_tage_base_dir);

      // 2nd-branch query (q2): 6-table TAGE + LP + 3-table SC (parallel one-hot prov/alt)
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

      logic [6:1]             q2_prov_oh;
      logic [5:1]             q2_rem_hit, q2_alt_oh;
      logic                   q2_prov_any, q2_alt_any;
      logic [2:0]             q2_prov_ctr;
      logic                   q2_alt_bit, q2_alt_pred, q2_prov_weak, q2_tage_base_dir;
      logic [WT_LP_W-1:0]     q2_lp_idx;
      logic [WT_LP_TAG_W-1:0] q2_lp_tag, q2_lp_tag_rd;
      logic [WT_LP_META_W-1:0] q2_lp_meta_rd;
      logic [9:0]             q2_lp_past_rd;
      logic [1:0]             q2_lp_conf_rd;
      logic                   q2_lp_hit, q2_lp_taken;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [7:0]             q2_sc_raw0, q2_sc_raw1, q2_sc_raw2;
      /* verilator lint_on UNUSEDSIGNAL */
      logic [WT_SC_W-1:0]     q2_sc_idx0, q2_sc_idx1, q2_sc_idx2;
      logic [WT_SC_ROW_W-1:0] q2_sc_rrow0, q2_sc_rrow1, q2_sc_rrow2;
      logic [27:0]            q2_sc_row0, q2_sc_row1, q2_sc_row2;
      logic [6:0]             q2_sc_rd0, q2_sc_rd1, q2_sc_rd2;
      logic                   q2_sc_v0, q2_sc_v1, q2_sc_v2;
      logic signed [7:0]      q2_sc_sum;
      logic                   q2_sc_mag_ok;
      logic                   q2_sc_any_v, q2_sc_low_conf, q2_sc_dir, q2_sc_override;

      assign q2_lp_idx     = q2_pc_i[WT_LP_W:1];
      assign q2_lp_tag     = q2_pc_i[19:WT_LP_W+1];
      assign q2_lp_meta_rd = lp_meta_mem_q[q2_lp_idx];
      assign q2_lp_tag_rd  = q2_lp_meta_rd[WT_LP_META_W-1:12];
      assign q2_lp_past_rd = q2_lp_meta_rd[11:2];
      assign q2_lp_conf_rd = q2_lp_meta_rd[1:0];
      assign q2_lp_hit     = q2_valid_i && lp_valid[q2_lp_idx] && (q2_lp_tag_rd == q2_lp_tag) &&
                             (q2_lp_conf_rd >= 2'd2) && (q2_lp_past_rd >= 10'd2);
      assign q2_lp_taken   = (lp_spec_iter[q2_lp_idx] != q2_lp_past_rd);

      assign q2_sc_raw0  = q2_pc_i[8:1] ^ {4'd0, q2_ghr128_c[3:0]} ^ {q2_ghr128_c[3:0], 4'd0};
      assign q2_sc_raw1  = q2_pc_i[8:1] ^ q2_ghr128_c[7:0] ^ q2_phr16_c[7:0];
      assign q2_sc_raw2  = (q2_pc_i[8:1] ^ q2_phr16_c[15:8]) ^ (q2_ghr128_c[15:8] ^ q2_ghr128_c[7:0]);
      assign q2_sc_idx0  = q2_sc_raw0[WT_SC_W-1:0];
      assign q2_sc_idx1  = q2_sc_raw1[WT_SC_W-1:0];
      assign q2_sc_idx2  = q2_sc_raw2[WT_SC_W-1:0];
      assign q2_sc_rrow0 = q2_sc_re_c ? q2_sc_idx0[WT_SC_W-1:2] : {WT_SC_ROW_W{1'b0}};
      assign q2_sc_rrow1 = q2_sc_re_c ? q2_sc_idx1[WT_SC_W-1:2] : {WT_SC_ROW_W{1'b0}};
      assign q2_sc_rrow2 = q2_sc_re_c ? q2_sc_idx2[WT_SC_W-1:2] : {WT_SC_ROW_W{1'b0}};
      assign q2_sc_row0  = q2_sc_re_c ? sc_mem0[q2_sc_rrow0] : 28'd0;
      assign q2_sc_row1  = q2_sc_re_c ? sc_mem1[q2_sc_rrow1] : 28'd0;
      assign q2_sc_row2  = q2_sc_re_c ? sc_mem2[q2_sc_rrow2] : 28'd0;
      assign q2_sc_rd0   = q2_sc_row0[7*q2_sc_idx0[1:0] +: 7];
      assign q2_sc_rd1   = q2_sc_row1[7*q2_sc_idx1[1:0] +: 7];
      assign q2_sc_rd2   = q2_sc_row2[7*q2_sc_idx2[1:0] +: 7];
      assign q2_sc_v0    = q2_sc_re_c && q2_sc_rd0[6] && !(sc_rst_scrub_q && (q2_sc_rrow0 >= sc_scrub_ptr_q));
      assign q2_sc_v1    = q2_sc_re_c && q2_sc_rd1[6] && !(sc_rst_scrub_q && (q2_sc_rrow1 >= sc_scrub_ptr_q));
      assign q2_sc_v2    = q2_sc_re_c && q2_sc_rd2[6] && !(sc_rst_scrub_q && (q2_sc_rrow2 >= sc_scrub_ptr_q));

      always_comb begin
        logic signed [7:0] s0, s1, s2;
        q2_prov_oh[6] = q2_hit[6];
        q2_prov_oh[5] = q2_hit[5] && !q2_hit[6];
        q2_prov_oh[4] = q2_hit[4] && !(|q2_hit[6:5]);
        q2_prov_oh[3] = q2_hit[3] && !(|q2_hit[6:4]);
        q2_prov_oh[2] = q2_hit[2] && !(|q2_hit[6:3]);
        q2_prov_oh[1] = q2_hit[1] && !(|q2_hit[6:2]);
        q2_prov_any   = |q2_hit[6:1];

        q2_rem_hit    = q2_hit[5:1] & ~q2_prov_oh[5:1];
        q2_alt_oh[5]  = q2_rem_hit[5];
        q2_alt_oh[4]  = q2_rem_hit[4] && !q2_rem_hit[5];
        q2_alt_oh[3]  = q2_rem_hit[3] && !(|q2_rem_hit[5:4]);
        q2_alt_oh[2]  = q2_rem_hit[2] && !(|q2_rem_hit[5:3]);
        q2_alt_oh[1]  = q2_rem_hit[1] && !(|q2_rem_hit[5:2]);
        q2_alt_any    = |q2_rem_hit[5:1];

        q2_prov_ctr = ({3{q2_prov_oh[6]}} & q2_tage_ctr_rd[6]) |
                      ({3{q2_prov_oh[5]}} & q2_tage_ctr_rd[5]) |
                      ({3{q2_prov_oh[4]}} & q2_tage_ctr_rd[4]) |
                      ({3{q2_prov_oh[3]}} & q2_tage_ctr_rd[3]) |
                      ({3{q2_prov_oh[2]}} & q2_tage_ctr_rd[2]) |
                      ({3{q2_prov_oh[1]}} & q2_tage_ctr_rd[1]) |
                      ({3{!q2_prov_any}}  & 3'd4);
        q2_alt_bit  = (q2_alt_oh[5] & q2_tage_ctr_rd[5][2]) |
                      (q2_alt_oh[4] & q2_tage_ctr_rd[4][2]) |
                      (q2_alt_oh[3] & q2_tage_ctr_rd[3][2]) |
                      (q2_alt_oh[2] & q2_tage_ctr_rd[2][2]) |
                      (q2_alt_oh[1] & q2_tage_ctr_rd[1][2]);
        q2_alt_pred      = q2_alt_any ? q2_alt_bit : q2_bpu_taken_c;
        q2_prov_weak     = (q2_prov_ctr == 3'd3) || (q2_prov_ctr == 3'd4);
        q2_tage_base_dir = !q2_prov_any ? q2_bpu_taken_c
                         : ((q2_prov_weak && use_alt_on_na_q[3]) ? q2_alt_pred : q2_prov_ctr[2]);

        s0 = q2_sc_v0 ? signed'({{2{q2_sc_rd0[5]}}, q2_sc_rd0[5:0]}) : 8'sd0;
        s1 = q2_sc_v1 ? signed'({{2{q2_sc_rd1[5]}}, q2_sc_rd1[5:0]}) : 8'sd0;
        s2 = q2_sc_v2 ? signed'({{2{q2_sc_rd2[5]}}, q2_sc_rd2[5:0]}) : 8'sd0;
        q2_sc_sum      = w_sc_sum3(s0, s1, s2);
        q2_sc_mag_ok   = q2_sc_sum[7] ? (unsigned'(~q2_sc_sum) >= {1'b0, sc_thresh_m1_c})
                                      : (unsigned'(q2_sc_sum)  >= {1'b0, sc_thresh_q});
        q2_sc_dir      = !q2_sc_sum[7];
        q2_sc_any_v    = q2_sc_v0 || q2_sc_v1 || q2_sc_v2;
        q2_sc_low_conf = !q2_prov_any || q2_prov_weak;
        q2_sc_override = !q2_lp_hit && q2_sc_any_v && q2_sc_low_conf &&
                         q2_sc_mag_ok && (q2_sc_dir != q2_tage_base_dir);

        tage2_dir_valid = q2_valid_i && (q2_lp_hit || q2_sc_override || q2_prov_any);
        tage2_dir_taken = q2_lp_hit ? q2_lp_taken
                        : (q2_sc_override ? q2_sc_dir : q2_tage_base_dir);
      end

      // Update path: 6-table TAGE + LP + 3-table SC (parallel one-hot prov/alt/alloc)
      logic [WT_TAGE_W-1:0] u_idx [1:6];
      logic [10:0]          u_tag [1:6];
      logic [6:1]           u_hit;
      logic [6:1]           u_row_ready_c;
      for (genvar gu = 1; gu <= 6; gu++) begin : g_wu_idx
        assign u_idx[gu]         = wt_index(gu, upd_pc[29:1], eff_upd_ghr128, upd_phr16_i);
        assign u_tag[gu]         = wt_tag_fn(gu, upd_pc[31:1], eff_upd_ghr128, upd_phr16_i);
        assign u_row_ready_c[gu] = !wt_rst_scrub_q || (u_idx[gu][WT_TAGE_W-1:2] < wt_scrub_ptr_q);
        assign u_hit[gu]         = u_tage_re_c && u_tage_val_rd[gu] && (u_tage_tag_rd[gu] == u_tag[gu]);
      end

      logic [6:1] u_prov_oh, u_above_prov, u_can_alloc, u_alloc_oh;
      logic [5:1] u_rem_hit, u_alt_oh;
      logic       u_prov_any, u_alt_any, u_alloc_any;
      logic [2:0] u_prov_ctr;
      logic       u_alt_bit, u_bpu_taken_c, u_alt_pred, u_prov_weak, u_tage_base_dir;
      assign u_bpu_taken_c = u_bpu_valid_c ? u_bpu_ctr_c[1] : 1'b0;

      always_comb begin
        u_prov_oh[6] = u_hit[6];
        u_prov_oh[5] = u_hit[5] && !u_hit[6];
        u_prov_oh[4] = u_hit[4] && !(|u_hit[6:5]);
        u_prov_oh[3] = u_hit[3] && !(|u_hit[6:4]);
        u_prov_oh[2] = u_hit[2] && !(|u_hit[6:3]);
        u_prov_oh[1] = u_hit[1] && !(|u_hit[6:2]);
        u_prov_any   = |u_hit[6:1];

        u_rem_hit    = u_hit[5:1] & ~u_prov_oh[5:1];
        u_alt_oh[5]  = u_rem_hit[5];
        u_alt_oh[4]  = u_rem_hit[4] && !u_rem_hit[5];
        u_alt_oh[3]  = u_rem_hit[3] && !(|u_rem_hit[5:4]);
        u_alt_oh[2]  = u_rem_hit[2] && !(|u_rem_hit[5:3]);
        u_alt_oh[1]  = u_rem_hit[1] && !(|u_rem_hit[5:2]);
        u_alt_any    = |u_rem_hit[5:1];

        // Parallel `t > u_prov_id`: table t is strictly above provider iff no hit in [6:t].
        u_above_prov[6] = !u_hit[6];
        u_above_prov[5] = !(|u_hit[6:5]);
        u_above_prov[4] = !(|u_hit[6:4]);
        u_above_prov[3] = !(|u_hit[6:3]);
        u_above_prov[2] = !(|u_hit[6:2]);
        u_above_prov[1] = !(|u_hit[6:1]);

        for (int t = 1; t <= 6; t++) begin
          u_can_alloc[t] = u_above_prov[t] && u_row_ready_c[t] &&
                           (!u_tage_val_rd[t] ||
                            ({u_tage_uhi_rd[t], u_tage_ulo_rd[t]} == 2'b00));
        end
        u_alloc_oh[1] = u_can_alloc[1];
        u_alloc_oh[2] = u_can_alloc[2] && !u_can_alloc[1];
        u_alloc_oh[3] = u_can_alloc[3] && !(|u_can_alloc[2:1]);
        u_alloc_oh[4] = u_can_alloc[4] && !(|u_can_alloc[3:1]);
        u_alloc_oh[5] = u_can_alloc[5] && !(|u_can_alloc[4:1]);
        u_alloc_oh[6] = u_can_alloc[6] && !(|u_can_alloc[5:1]);
        u_alloc_any   = |u_can_alloc[6:1];

        u_prov_ctr = ({3{u_prov_oh[6]}} & u_tage_ctr_rd[6]) |
                     ({3{u_prov_oh[5]}} & u_tage_ctr_rd[5]) |
                     ({3{u_prov_oh[4]}} & u_tage_ctr_rd[4]) |
                     ({3{u_prov_oh[3]}} & u_tage_ctr_rd[3]) |
                     ({3{u_prov_oh[2]}} & u_tage_ctr_rd[2]) |
                     ({3{u_prov_oh[1]}} & u_tage_ctr_rd[1]) |
                     ({3{!u_prov_any}}  & 3'd4);
        u_alt_bit  = (u_alt_oh[5] & u_tage_ctr_rd[5][2]) |
                     (u_alt_oh[4] & u_tage_ctr_rd[4][2]) |
                     (u_alt_oh[3] & u_tage_ctr_rd[3][2]) |
                     (u_alt_oh[2] & u_tage_ctr_rd[2][2]) |
                     (u_alt_oh[1] & u_tage_ctr_rd[1][2]);
        u_alt_pred      = u_alt_any ? u_alt_bit : u_bpu_taken_c;
        u_prov_weak     = (u_prov_ctr == 3'd3) || (u_prov_ctr == 3'd4);
        u_tage_base_dir = !u_prov_any ? u_bpu_taken_c
                        : ((u_prov_weak && use_alt_on_na_q[3]) ? u_alt_pred : u_prov_ctr[2]);
      end

      // Update path: Loop Predictor metadata read + parallel backward compare
      logic                      u_lp_en_c;
      logic [WT_LP_W-1:0]        u_lp_idx, u_lp_raddr_c;
      logic [WT_LP_TAG_W-1:0]    u_lp_tag, u_lp_tag_rd;
      logic [WT_LP_META_W-1:0]   u_lp_meta_rd;
      logic [9:0]                u_lp_past_rd, u_lp_arch_rd;
      logic [1:0]                u_lp_conf_rd;
      logic                      u_lp_is_bwd_c, u_lp_match_c, u_lp_alloc_c;
      logic                      u_lp_hit_upd_c, u_lp_skip_hit_c;
      assign u_lp_en_c       = !rst && upd_valid && !flush && upd_is_branch;
      assign u_lp_idx        = upd_pc[WT_LP_W:1];
      assign u_lp_tag        = upd_pc[19:WT_LP_W+1];
      assign u_lp_raddr_c    = u_lp_en_c ? u_lp_idx : {WT_LP_W{1'b0}};
      assign u_lp_meta_rd    = u_lp_en_c ? lp_meta_mem_q[u_lp_raddr_c] : {WT_LP_META_W{1'b0}};
      assign u_lp_tag_rd     = u_lp_meta_rd[WT_LP_META_W-1:12];
      assign u_lp_past_rd    = u_lp_meta_rd[11:2];
      assign u_lp_conf_rd    = u_lp_meta_rd[1:0];
      assign u_lp_arch_rd    = lp_arch_iter[u_lp_idx];
      assign u_lp_is_bwd_c   = wt_lt_u64(upd_target, upd_pc);
      assign u_lp_match_c    = lp_valid[u_lp_idx] && (u_lp_tag_rd == u_lp_tag);
      assign u_lp_alloc_c    = u_lp_en_c && !upd_skip_lp_i && !u_lp_match_c &&
                               upd_taken && u_lp_is_bwd_c &&
                               (!lp_valid[u_lp_idx] || (u_lp_conf_rd == 2'd0));
      assign u_lp_hit_upd_c  = u_lp_en_c && !upd_skip_lp_i && u_lp_match_c;
      assign u_lp_skip_hit_c = u_lp_en_c && upd_skip_lp_i && u_lp_match_c;

      // Update path: 3-table Statistical Corrector (folded valid + CSA + negate-free compare)
      /* verilator lint_off UNUSEDSIGNAL */
      logic [7:0]             u_sc_raw0, u_sc_raw1, u_sc_raw2;
      /* verilator lint_on UNUSEDSIGNAL */
      logic [WT_SC_W-1:0]     u_sc_idx0, u_sc_idx1, u_sc_idx2;
      logic [WT_SC_ROW_W-1:0] u_sc_rrow0, u_sc_rrow1, u_sc_rrow2;
      logic [27:0]            u_sc_row0, u_sc_row1, u_sc_row2;
      logic [6:0]             u_sc_rd0, u_sc_rd1, u_sc_rd2;
      logic                   u_sc0_row_ready_c, u_sc1_row_ready_c, u_sc2_row_ready_c;
      logic                   u_sc_v0, u_sc_v1, u_sc_v2;
      logic signed [7:0]      u_sc_sum;
      logic                   u_sc_mag_ok;
      logic                   u_sc_dir;
      assign u_sc_raw0  = upd_pc[8:1] ^ {4'd0, eff_upd_ghr128[3:0]} ^ {eff_upd_ghr128[3:0], 4'd0};
      assign u_sc_raw1  = upd_pc[8:1] ^ eff_upd_ghr128[7:0] ^ upd_phr16_i[7:0];
      assign u_sc_raw2  = (upd_pc[8:1] ^ upd_phr16_i[15:8]) ^ (eff_upd_ghr128[15:8] ^ eff_upd_ghr128[7:0]);
      assign u_sc_idx0  = u_sc_raw0[WT_SC_W-1:0];
      assign u_sc_idx1  = u_sc_raw1[WT_SC_W-1:0];
      assign u_sc_idx2  = u_sc_raw2[WT_SC_W-1:0];
      assign u_sc_rrow0 = u_sc_re_c ? u_sc_idx0[WT_SC_W-1:2] : {WT_SC_ROW_W{1'b0}};
      assign u_sc_rrow1 = u_sc_re_c ? u_sc_idx1[WT_SC_W-1:2] : {WT_SC_ROW_W{1'b0}};
      assign u_sc_rrow2 = u_sc_re_c ? u_sc_idx2[WT_SC_W-1:2] : {WT_SC_ROW_W{1'b0}};
      assign u_sc_row0  = u_sc_re_c ? sc_mem0[u_sc_rrow0] : 28'd0;
      assign u_sc_row1  = u_sc_re_c ? sc_mem1[u_sc_rrow1] : 28'd0;
      assign u_sc_row2  = u_sc_re_c ? sc_mem2[u_sc_rrow2] : 28'd0;
      assign u_sc_rd0   = u_sc_row0[7*u_sc_idx0[1:0] +: 7];
      assign u_sc_rd1   = u_sc_row1[7*u_sc_idx1[1:0] +: 7];
      assign u_sc_rd2   = u_sc_row2[7*u_sc_idx2[1:0] +: 7];
      assign u_sc0_row_ready_c = !sc_rst_scrub_q || (u_sc_idx0[WT_SC_W-1:2] < sc_scrub_ptr_q);
      assign u_sc1_row_ready_c = !sc_rst_scrub_q || (u_sc_idx1[WT_SC_W-1:2] < sc_scrub_ptr_q);
      assign u_sc2_row_ready_c = !sc_rst_scrub_q || (u_sc_idx2[WT_SC_W-1:2] < sc_scrub_ptr_q);
      assign u_sc_v0     = u_sc_re_c && u_sc_rd0[6] && u_sc0_row_ready_c;
      assign u_sc_v1     = u_sc_re_c && u_sc_rd1[6] && u_sc1_row_ready_c;
      assign u_sc_v2     = u_sc_re_c && u_sc_rd2[6] && u_sc2_row_ready_c;
      always_comb begin
        logic signed [7:0] s0, s1, s2;
        s0 = u_sc_v0 ? signed'({{2{u_sc_rd0[5]}}, u_sc_rd0[5:0]}) : 8'sd0;
        s1 = u_sc_v1 ? signed'({{2{u_sc_rd1[5]}}, u_sc_rd1[5:0]}) : 8'sd0;
        s2 = u_sc_v2 ? signed'({{2{u_sc_rd2[5]}}, u_sc_rd2[5:0]}) : 8'sd0;
        u_sc_sum = w_sc_sum3(s0, s1, s2);
      end
      assign u_sc_mag_ok = u_sc_sum[7] ? (unsigned'(~u_sc_sum) >= {1'b0, sc_thresh_m1_c})
                                       : (unsigned'(u_sc_sum)  >= {1'b0, sc_thresh_q});
      assign u_sc_dir    = !u_sc_sum[7];

      // 2-level row/col pre-decode for BTB way-1 valid & LRU updates (fanout <= 16)
      logic                   wt_btb_upd_c, wt_btb_w1_we_c, wt_btb_w0_lru_c;
      logic [BTB_ENTRIES-1:0] wt_btb_w1_oh_c, wt_btb_w0_lru_oh_c;
      assign wt_btb_upd_c    = !rst && upd_writes_btb && !upd_lp_only_i && u_btb_idx_ok && !flush;
      assign wt_btb_w1_we_c  = wt_btb_upd_c && upd_btb_w1_sel;
      assign wt_btb_w0_lru_c = wt_btb_upd_c && !upd_btb_w1_sel;

      if (BTB_ENTRIES >= 16) begin : g_wt_btb_dec2d
        localparam int unsigned WT_BTB_COL_W = BTB_IDX_W / 2;
        localparam int unsigned WT_BTB_ROW_W = BTB_IDX_W - WT_BTB_COL_W;
        localparam int unsigned WT_BTB_COLS  = 1 << WT_BTB_COL_W;
        localparam int unsigned WT_BTB_ROWS  = 1 << WT_BTB_ROW_W;
        logic [WT_BTB_ROWS-1:0] w1_row_c, w0_lru_row_c;
        logic [WT_BTB_COLS-1:0] btb_col_c;
        for (genvar r = 0; r < WT_BTB_ROWS; r++) begin : g_r
          assign w1_row_c[r]     = wt_btb_w1_we_c  && (u_btb_idx[BTB_IDX_W-1:WT_BTB_COL_W] == WT_BTB_ROW_W'(r));
          assign w0_lru_row_c[r] = wt_btb_w0_lru_c && (u_btb_idx[BTB_IDX_W-1:WT_BTB_COL_W] == WT_BTB_ROW_W'(r));
        end
        for (genvar c = 0; c < WT_BTB_COLS; c++) begin : g_c
          assign btb_col_c[c] = (u_btb_idx[WT_BTB_COL_W-1:0] == WT_BTB_COL_W'(c));
        end
        for (genvar bi = 0; bi < BTB_ENTRIES; bi++) begin : g_oh
          assign wt_btb_w1_oh_c[bi]     = w1_row_c[bi >> WT_BTB_COL_W]     && btb_col_c[bi & (WT_BTB_COLS - 1)];
          assign wt_btb_w0_lru_oh_c[bi] = w0_lru_row_c[bi >> WT_BTB_COL_W] && btb_col_c[bi & (WT_BTB_COLS - 1)];
        end
      end else begin : g_wt_btb_dec1d
        for (genvar bi = 0; bi < BTB_ENTRIES; bi++) begin : g_oh
          assign wt_btb_w1_oh_c[bi]     = wt_btb_w1_we_c  && (u_btb_idx == BTB_IDX_W'(bi));
          assign wt_btb_w0_lru_oh_c[bi] = wt_btb_w0_lru_c && (u_btb_idx == BTB_IDX_W'(bi));
        end
      end

      // Loop Predictor metadata 1W update + 2-level pre-decoded per-entry iter updates
      logic                    u_lp_we_meta_c;
      logic [WT_LP_META_W-1:0] u_lp_meta_wdata_c;
      always_comb begin
        logic [9:0] next_past_v;
        logic [1:0] next_conf_v;
        next_past_v    = u_lp_past_rd;
        next_conf_v    = 2'd0;
        u_lp_we_meta_c = u_lp_alloc_c || (u_lp_hit_upd_c && !upd_taken);
        if (u_lp_alloc_c) begin
          u_lp_meta_wdata_c = {u_lp_tag, 10'd0, 2'd0};
        end else begin
          if ((u_lp_arch_rd >= 10'd2) && (u_lp_arch_rd < 10'd1023) && (u_lp_past_rd == u_lp_arch_rd)) begin
            next_past_v = u_lp_past_rd;
            next_conf_v = (u_lp_conf_rd == 2'd3) ? 2'd3 : (u_lp_conf_rd + 2'd1);
          end else if ((u_lp_arch_rd >= 10'd2) && (u_lp_arch_rd < 10'd1023)) begin
            next_past_v = u_lp_arch_rd;
            next_conf_v = 2'd1;
          end else begin
            next_past_v = u_lp_past_rd;
            next_conf_v = 2'd0;
          end
          u_lp_meta_wdata_c = {u_lp_tag_rd, next_past_v, next_conf_v};
        end
      end

      always_ff @(posedge clk) begin : ff_lp_meta_mem
        if (u_lp_we_meta_c) begin
          lp_meta_mem_q[u_lp_idx] <= u_lp_meta_wdata_c;
        end
      end

      logic q_spec_we_c, q2_spec_we_c;
      logic q_zero_c, q_inc_c, q2_zero_c, q2_inc_c;
      logic u_s_one_c, u_s_inc_c, u_s_zer_c, u_a_inc_c, u_a_zer_c;
      assign q_spec_we_c  = !rst && !ghr_recover_i && spec_br_valid_i &&
                            lp_valid[q_lp_idx] && (q_lp_tag_rd == q_lp_tag);
      assign q2_spec_we_c = !rst && !ghr_recover_i && spec_br2_valid_i &&
                            lp_valid[q2_lp_idx] && (q2_lp_tag_rd == q2_lp_tag) &&
                            (!spec_br_valid_i || (q2_lp_idx != q_lp_idx));
      assign q_zero_c  = q_spec_we_c  && !spec_br_taken_i;
      assign q_inc_c   = q_spec_we_c  &&  spec_br_taken_i;
      assign q2_zero_c = q2_spec_we_c && !spec_br2_taken_i;
      assign q2_inc_c  = q2_spec_we_c &&  spec_br2_taken_i;
      assign u_s_one_c = u_lp_alloc_c;
      assign u_s_inc_c = (u_lp_skip_hit_c || (u_lp_hit_upd_c && ghr_recover_i)) &&  upd_taken;
      assign u_s_zer_c = (u_lp_skip_hit_c || (u_lp_hit_upd_c && ghr_recover_i)) && !upd_taken;
      assign u_a_inc_c = u_lp_hit_upd_c &&  upd_taken;
      assign u_a_zer_c = u_lp_hit_upd_c && !upd_taken;

      logic [WT_LP_N-1:0] q_zero_oh_c, q_inc_oh_c, q2_zero_oh_c, q2_inc_oh_c;
      logic [WT_LP_N-1:0] u_s_one_oh_c, u_s_inc_oh_c, u_s_zer_oh_c;
      logic [WT_LP_N-1:0] u_a_inc_oh_c, u_a_zer_oh_c;

      if (WT_LP_N >= 4) begin : g_lp_dec2d
        localparam int unsigned LP_COL_W = WT_LP_W / 2;
        localparam int unsigned LP_ROW_W = WT_LP_W - LP_COL_W;
        localparam int unsigned LP_COLS  = 1 << LP_COL_W;
        localparam int unsigned LP_ROWS  = 1 << LP_ROW_W;
        logic [LP_ROWS-1:0] q_zr_r, q_in_r, q2_zr_r, q2_in_r;
        logic [LP_ROWS-1:0] u_s1_r, u_si_r, u_sz_r, u_ai_r, u_az_r;
        logic [LP_COLS-1:0] q_col_c, q2_col_c, u_col_c;
        for (genvar r = 0; r < LP_ROWS; r++) begin : g_r
          assign q_zr_r[r]  = q_zero_c  && (q_lp_idx[WT_LP_W-1:LP_COL_W]  == LP_ROW_W'(r));
          assign q_in_r[r]  = q_inc_c   && (q_lp_idx[WT_LP_W-1:LP_COL_W]  == LP_ROW_W'(r));
          assign q2_zr_r[r] = q2_zero_c && (q2_lp_idx[WT_LP_W-1:LP_COL_W] == LP_ROW_W'(r));
          assign q2_in_r[r] = q2_inc_c  && (q2_lp_idx[WT_LP_W-1:LP_COL_W] == LP_ROW_W'(r));
          assign u_s1_r[r]  = u_s_one_c && (u_lp_idx[WT_LP_W-1:LP_COL_W]  == LP_ROW_W'(r));
          assign u_si_r[r]  = u_s_inc_c && (u_lp_idx[WT_LP_W-1:LP_COL_W]  == LP_ROW_W'(r));
          assign u_sz_r[r]  = u_s_zer_c && (u_lp_idx[WT_LP_W-1:LP_COL_W]  == LP_ROW_W'(r));
          assign u_ai_r[r]  = u_a_inc_c && (u_lp_idx[WT_LP_W-1:LP_COL_W]  == LP_ROW_W'(r));
          assign u_az_r[r]  = u_a_zer_c && (u_lp_idx[WT_LP_W-1:LP_COL_W]  == LP_ROW_W'(r));
        end
        for (genvar c = 0; c < LP_COLS; c++) begin : g_c
          assign q_col_c[c]  = (q_lp_idx[LP_COL_W-1:0]  == LP_COL_W'(c));
          assign q2_col_c[c] = (q2_lp_idx[LP_COL_W-1:0] == LP_COL_W'(c));
          assign u_col_c[c]  = (u_lp_idx[LP_COL_W-1:0]  == LP_COL_W'(c));
        end
        for (genvar li = 0; li < WT_LP_N; li++) begin : g_oh
          assign q_zero_oh_c[li]  = q_zr_r[li >> LP_COL_W]  && q_col_c[li & (LP_COLS - 1)];
          assign q_inc_oh_c[li]   = q_in_r[li >> LP_COL_W]  && q_col_c[li & (LP_COLS - 1)];
          assign q2_zero_oh_c[li] = q2_zr_r[li >> LP_COL_W] && q2_col_c[li & (LP_COLS - 1)];
          assign q2_inc_oh_c[li]  = q2_in_r[li >> LP_COL_W] && q2_col_c[li & (LP_COLS - 1)];
          assign u_s_one_oh_c[li] = u_s1_r[li >> LP_COL_W]  && u_col_c[li & (LP_COLS - 1)];
          assign u_s_inc_oh_c[li] = u_si_r[li >> LP_COL_W]  && u_col_c[li & (LP_COLS - 1)];
          assign u_s_zer_oh_c[li] = u_sz_r[li >> LP_COL_W]  && u_col_c[li & (LP_COLS - 1)];
          assign u_a_inc_oh_c[li] = u_ai_r[li >> LP_COL_W]  && u_col_c[li & (LP_COLS - 1)];
          assign u_a_zer_oh_c[li] = u_az_r[li >> LP_COL_W]  && u_col_c[li & (LP_COLS - 1)];
        end
      end else begin : g_lp_dec1d
        for (genvar li = 0; li < WT_LP_N; li++) begin : g_oh
          assign q_zero_oh_c[li]  = q_zero_c  && (q_lp_idx  == WT_LP_W'(li));
          assign q_inc_oh_c[li]   = q_inc_c   && (q_lp_idx  == WT_LP_W'(li));
          assign q2_zero_oh_c[li] = q2_zero_c && (q2_lp_idx == WT_LP_W'(li));
          assign q2_inc_oh_c[li]  = q2_inc_c  && (q2_lp_idx == WT_LP_W'(li));
          assign u_s_one_oh_c[li] = u_s_one_c && (u_lp_idx  == WT_LP_W'(li));
          assign u_s_inc_oh_c[li] = u_s_inc_c && (u_lp_idx  == WT_LP_W'(li));
          assign u_s_zer_oh_c[li] = u_s_zer_c && (u_lp_idx  == WT_LP_W'(li));
          assign u_a_inc_oh_c[li] = u_a_inc_c && (u_lp_idx  == WT_LP_W'(li));
          assign u_a_zer_oh_c[li] = u_a_zer_c && (u_lp_idx  == WT_LP_W'(li));
        end
      end

      for (genvar li = 0; li < WT_LP_N; li++) begin : g_lp_entry
        logic [9:0] arch_p1_c, spec_p1_c;
        logic       spec_can_inc_c, spec_zero_c, spec_inc_c, rec_en_c;
        assign arch_p1_c      = (&lp_arch_iter[li]) ? 10'd1023 : (lp_arch_iter[li] + 10'd1);
        assign spec_p1_c      = lp_spec_iter[li] + 10'd1;
        assign spec_can_inc_c = !(&lp_spec_iter[li][9:2]);  // lp_spec_iter[li] < 1020
        assign spec_zero_c    = q_zero_oh_c[li] || q2_zero_oh_c[li];
        assign spec_inc_c     = (q_inc_oh_c[li] || q2_inc_oh_c[li]) && spec_can_inc_c;
        assign rec_en_c       = !rst && ghr_recover_i && lp_valid[li];

        always_ff @(posedge clk) begin : ff_lp_valid_i
          if (rst) begin
            lp_valid[li] <= 1'b0;
          end else if (u_s_one_oh_c[li]) begin
            lp_valid[li] <= 1'b1;
          end
        end

        always_ff @(posedge clk) begin : ff_lp_arch_i
          if (u_s_one_oh_c[li]) begin
            lp_arch_iter[li] <= 10'd1;
          end else if (u_a_inc_oh_c[li]) begin
            lp_arch_iter[li] <= arch_p1_c;
          end else if (u_a_zer_oh_c[li]) begin
            lp_arch_iter[li] <= 10'd0;
          end
        end

        always_ff @(posedge clk) begin : ff_lp_spec_i
          if (u_s_one_oh_c[li]) begin
            lp_spec_iter[li] <= 10'd1;
          end else if (u_s_inc_oh_c[li]) begin
            lp_spec_iter[li] <= arch_p1_c;
          end else if (u_s_zer_oh_c[li]) begin
            lp_spec_iter[li] <= 10'd0;
          end else if (rec_en_c) begin
            lp_spec_iter[li] <= lp_arch_iter[li];
          end else if (spec_zero_c) begin
            lp_spec_iter[li] <= 10'd0;
          end else if (spec_inc_c) begin
            lp_spec_iter[li] <= spec_p1_c;
          end
        end
      end

      // 3-table Statistical Corrector unified 1W memory updates (4-wide packed rows)
      logic                   sc_rst_row_c;
      logic                   sc0_we_c, sc1_we_c, sc2_we_c;
      logic [WT_SC_ROW_W-1:0] sc0_waddr_c, sc1_waddr_c, sc2_waddr_c;
      logic [27:0]            sc0_wdata_c, sc1_wdata_c, sc2_wdata_c;
      assign sc_rst_row_c = !rst && sc_rst_scrub_q && !wt_upd_en_c;

      always_comb begin
        logic signed [5:0] nxt0, nxt1, nxt2;
        nxt0 = u_sc_v0 ? w_sat_ctr6(signed'(u_sc_rd0[5:0]), upd_taken) : (upd_taken ? 6'sd1 : -6'sd1);
        nxt1 = u_sc_v1 ? w_sat_ctr6(signed'(u_sc_rd1[5:0]), upd_taken) : (upd_taken ? 6'sd1 : -6'sd1);
        nxt2 = u_sc_v2 ? w_sat_ctr6(signed'(u_sc_rd2[5:0]), upd_taken) : (upd_taken ? 6'sd1 : -6'sd1);

        sc0_we_c    = sc_rst_row_c || (wt_upd_en_c && u_sc0_row_ready_c);
        sc0_waddr_c = sc_rst_row_c ? sc_scrub_ptr_q : u_sc_idx0[WT_SC_W-1:2];
        sc0_wdata_c = u_sc_row0;
        if (sc_rst_row_c) sc0_wdata_c = 28'd0;
        else              sc0_wdata_c[7*u_sc_idx0[1:0] +: 7] = {1'b1, nxt0};

        sc1_we_c    = sc_rst_row_c || (wt_upd_en_c && u_sc1_row_ready_c);
        sc1_waddr_c = sc_rst_row_c ? sc_scrub_ptr_q : u_sc_idx1[WT_SC_W-1:2];
        sc1_wdata_c = u_sc_row1;
        if (sc_rst_row_c) sc1_wdata_c = 28'd0;
        else              sc1_wdata_c[7*u_sc_idx1[1:0] +: 7] = {1'b1, nxt1};

        sc2_we_c    = sc_rst_row_c || (wt_upd_en_c && u_sc2_row_ready_c);
        sc2_waddr_c = sc_rst_row_c ? sc_scrub_ptr_q : u_sc_idx2[WT_SC_W-1:2];
        sc2_wdata_c = u_sc_row2;
        if (sc_rst_row_c) sc2_wdata_c = 28'd0;
        else              sc2_wdata_c[7*u_sc_idx2[1:0] +: 7] = {1'b1, nxt2};
      end

      always_ff @(posedge clk) begin : ff_sc_mems
        if (sc0_we_c) sc_mem0[sc0_waddr_c] <= sc0_wdata_c;
        if (sc1_we_c) sc_mem1[sc1_waddr_c] <= sc1_wdata_c;
        if (sc2_we_c) sc_mem2[sc2_waddr_c] <= sc2_wdata_c;
      end

      // 3-table ITTAGE unified 1W memory updates (packed rows: 64/32-cycle lockstep scrub & aging)
      logic                    itt_rst_row_c, itt_age_row_c;
      logic                    itt_alloc0_c, itt_alloc1_c, itt_alloc2_c;
      logic                    itt_prov1_c, itt_prov2_c, itt_prov3_c;
      logic                    itt_clru1_c, itt_clru2_c;
      logic                    itt0_tag_we_c, itt1_tag_we_c, itt2_tag_we_c;
      logic [WT_ITT_ROW_W-1:0] itt0_tag_waddr_c, itt1_tag_waddr_c, itt2_tag_waddr_c;
      logic [67:0]             itt0_tag_wdata_c;
      logic [35:0]             itt1_tag_wdata_c, itt2_tag_wdata_c;
      logic                    itt0_tgt_we_c, itt1_tgt_we_c, itt2_tgt_we_c;

      assign itt_rst_row_c = !rst && itt_rst_scrub_q && !u_itt_re_c;
      assign itt_age_row_c = !rst && !itt_rst_scrub_q && itt_age_active_q && !u_itt_re_c;

      assign itt_prov1_c  = u_itt_re_c && (u_itt_prov == 2'd1) && u_itt0_row_ready_c;
      assign itt_prov2_c  = u_itt_re_c && (u_itt_prov == 2'd2) && u_itt1_row_ready_c;
      assign itt_prov3_c  = u_itt_re_c && (u_itt_prov == 2'd3) && u_itt2_row_ready_c;
      assign itt_alloc0_c = u_itt_re_c && (u_itt_prov == 2'd0) && u_itt0_row_ready_c;
      assign itt_alloc1_c = u_itt_re_c && upd_mispred_i && (u_itt_prov == 2'd1) &&
                            (!u_itt_v1 || !u_itt_u1) && u_itt1_row_ready_c;
      assign itt_alloc2_c = u_itt_re_c && upd_mispred_i && (u_itt_prov != 2'd0) &&
                            (u_itt_prov < 2'd3) && !itt_alloc1_c &&
                            (!u_itt_v2 || !u_itt_u2) && u_itt2_row_ready_c;
      assign itt_clru1_c  = u_itt_re_c && upd_mispred_i && (u_itt_prov == 2'd1) &&
                            !itt_alloc1_c && !itt_alloc2_c && u_itt1_row_ready_c;
      assign itt_clru2_c  = u_itt_re_c && upd_mispred_i && (u_itt_prov != 2'd0) &&
                            (u_itt_prov < 2'd3) && !itt_alloc1_c && !itt_alloc2_c && u_itt2_row_ready_c;

      always_comb begin
        logic [17:0] slot1_v, slot2_v;
        slot1_v = u_itt_rd1;
        slot2_v = u_itt_rd2;

        itt0_tag_we_c    = itt_rst_row_c || itt_alloc0_c;
        itt0_tag_waddr_c = itt_rst_row_c ? itt_scrub_ptr_q : u_itt_idx0[WT_ITT0_W-1:2];
        itt0_tag_wdata_c = u_itt_row0;
        if (itt_rst_row_c) itt0_tag_wdata_c = 68'd0;
        else               itt0_tag_wdata_c[17*u_itt_idx0[1:0] +: 17] = {1'b1, u_itt_tag0};

        itt1_tag_we_c    = 1'b0;
        itt1_tag_waddr_c = u_itt_idx1[WT_ITT12_W-1:1];
        itt1_tag_wdata_c = u_itt_row1;
        if (itt_rst_row_c) begin
          itt1_tag_we_c    = 1'b1;
          itt1_tag_waddr_c = itt_scrub_ptr_q;
          itt1_tag_wdata_c = 36'd0;
        end else if (itt_alloc1_c || itt_prov2_c || itt_clru1_c) begin
          itt1_tag_we_c    = 1'b1;
          itt1_tag_waddr_c = u_itt_idx1[WT_ITT12_W-1:1];
          if (itt_alloc1_c)     slot1_v = {1'b1, 1'b0, u_itt_tag1};
          else if (itt_prov2_c) slot1_v = {1'b1, !upd_mispred_i, u_itt_rd1[15:0]};
          else                  slot1_v = {u_itt_rd1[17], 1'b0, u_itt_rd1[15:0]};
          if (u_itt_idx1[0]) itt1_tag_wdata_c[35:18] = slot1_v;
          else               itt1_tag_wdata_c[17:0]  = slot1_v;
        end else if (itt_age_row_c) begin
          itt1_tag_we_c    = 1'b1;
          itt1_tag_waddr_c = itt_scrub_ptr_q;
          itt1_tag_wdata_c = {u_itt_row1[35], 1'b0, u_itt_row1[33:18],
                              u_itt_row1[17], 1'b0, u_itt_row1[15:0]};
        end

        itt2_tag_we_c    = 1'b0;
        itt2_tag_waddr_c = u_itt_idx2[WT_ITT12_W-1:1];
        itt2_tag_wdata_c = u_itt_row2;
        if (itt_rst_row_c) begin
          itt2_tag_we_c    = 1'b1;
          itt2_tag_waddr_c = itt_scrub_ptr_q;
          itt2_tag_wdata_c = 36'd0;
        end else if (itt_alloc2_c || itt_prov3_c || itt_clru2_c) begin
          itt2_tag_we_c    = 1'b1;
          itt2_tag_waddr_c = u_itt_idx2[WT_ITT12_W-1:1];
          if (itt_alloc2_c)     slot2_v = {1'b1, 1'b0, u_itt_tag2};
          else if (itt_prov3_c) slot2_v = {1'b1, !upd_mispred_i, u_itt_rd2[15:0]};
          else                  slot2_v = {u_itt_rd2[17], 1'b0, u_itt_rd2[15:0]};
          if (u_itt_idx2[0]) itt2_tag_wdata_c[35:18] = slot2_v;
          else               itt2_tag_wdata_c[17:0]  = slot2_v;
        end else if (itt_age_row_c) begin
          itt2_tag_we_c    = 1'b1;
          itt2_tag_waddr_c = itt_scrub_ptr_q;
          itt2_tag_wdata_c = {u_itt_row2[35], 1'b0, u_itt_row2[33:18],
                              u_itt_row2[17], 1'b0, u_itt_row2[15:0]};
        end

        itt0_tgt_we_c = itt_prov1_c || itt_alloc0_c;
        itt1_tgt_we_c = itt_alloc1_c || (itt_prov2_c && (!upd_mispred_i || !u_itt_u1));
        itt2_tgt_we_c = itt_alloc2_c || (itt_prov3_c && (!upd_mispred_i || !u_itt_u2));
      end

      always_ff @(posedge clk) begin : ff_itt_mems
        if (itt0_tag_we_c) itt_tag0[itt0_tag_waddr_c] <= itt0_tag_wdata_c;
        if (itt1_tag_we_c) itt_tag1[itt1_tag_waddr_c] <= itt1_tag_wdata_c;
        if (itt2_tag_we_c) itt_tag2[itt2_tag_waddr_c] <= itt2_tag_wdata_c;
        if (itt0_tgt_we_c) itt_tgt0[u_itt_idx0]       <= upd_target;
        if (itt1_tgt_we_c) itt_tgt1[u_itt_idx1]       <= upd_target;
        if (itt2_tgt_we_c) itt_tgt2[u_itt_idx2]       <= upd_target;
      end

      always_ff @(posedge clk) begin
        if (rst) begin
          spec_ghr128_q   <= 128'd0;
          spec_phr16_q    <= 16'd0;
          use_alt_on_na_q <= 4'd8;
          tage_tick_q     <= 15'd0;
          itt_tick_q      <= 10'd0;
          sc_thresh_q     <= 7'd36;
          btb_lru_q       <= {BTB_ENTRIES{1'b0}};
          btb_w1_valid    <= {BTB_ENTRIES{1'b0}};
`ifdef MOSAIC_PREDICTOR_MUTANT_NO_RESET_VALID
          wt_rst_scrub_q  <= 1'b0;
          sc_rst_scrub_q  <= 1'b0;
          itt_rst_scrub_q <= 1'b0;
`else
          wt_rst_scrub_q  <= 1'b1;
          sc_rst_scrub_q  <= 1'b1;
          itt_rst_scrub_q <= 1'b1;
`endif
          wt_age_active_q  <= 1'b0;
          wt_age_lsb_q     <= 1'b0;
          wt_scrub_ptr_q   <= {WT_TAGE_ROW_W{1'b0}};
          sc_scrub_ptr_q   <= {WT_SC_ROW_W{1'b0}};
          itt_age_active_q <= 1'b0;
          itt_scrub_ptr_q  <= {WT_ITT_ROW_W{1'b0}};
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

          // 2-way BTB way-1 & LRU update (pre-decoded fanout <= 16)
          for (int bi = 0; bi < BTB_ENTRIES; bi++) begin
            if (wt_btb_w1_oh_c[bi]) begin
              btb_w1_valid[bi] <= 1'b1;
              btb_lru_q[bi]    <= 1'b0;
            end else if (wt_btb_w0_lru_oh_c[bi]) begin
              btb_lru_q[bi]    <= 1'b1;
            end
          end
          if (wt_btb_w1_we_c) begin
            btb_w1_tag[u_btb_idx]    <= upd_pc;
            btb_w1_target[u_btb_idx] <= upd_target;
            btb_w1_kind[u_btb_idx]   <= u_kind;
          end

          // ITTAGE tick & packed-row scrubber state machine (64/32 cycles)
          if (u_itt_re_c) begin
            itt_tick_q <= itt_tick_q + 10'd1;
          end
          if (itt_rst_scrub_q) begin
            if (!u_itt_re_c) begin
              if (itt_scrub_ptr_q == {WT_ITT_ROW_W{1'b1}}) begin
                itt_rst_scrub_q <= 1'b0;
                itt_scrub_ptr_q <= {WT_ITT_ROW_W{1'b0}};
              end else begin
                itt_scrub_ptr_q <= itt_scrub_ptr_q + WT_ITT_ROW_W'(1);
              end
            end
          end else if (itt_age_active_q) begin
            if (!u_itt_re_c) begin
              if (itt_scrub_ptr_q == {WT_ITT_ROW_W{1'b1}}) begin
                itt_age_active_q <= 1'b0;
                itt_scrub_ptr_q  <= {WT_ITT_ROW_W{1'b0}};
              end else begin
                itt_scrub_ptr_q  <= itt_scrub_ptr_q + WT_ITT_ROW_W'(1);
              end
            end
          end else if (u_itt_re_c && (itt_tick_q == 10'h3ff)) begin
            itt_age_active_q <= 1'b1;
            itt_scrub_ptr_q  <= {WT_ITT_ROW_W{1'b0}};
          end

          // SC packed-row cold-reset scrubber state machine (64 cycles)
          if (sc_rst_scrub_q && !wt_upd_en_c) begin
            if (sc_scrub_ptr_q == {WT_SC_ROW_W{1'b1}}) begin
              sc_rst_scrub_q <= 1'b0;
              sc_scrub_ptr_q <= {WT_SC_ROW_W{1'b0}};
            end else begin
              sc_scrub_ptr_q <= sc_scrub_ptr_q + WT_SC_ROW_W'(1);
            end
          end

          // TAGE packed-row cold-reset & gradual u_hi aging scrubber (256/128 cycles)
          if (wt_rst_scrub_q) begin
            if (!wt_upd_en_c) begin
              if (wt_scrub_ptr_q == {WT_TAGE_ROW_W{1'b1}}) begin
                wt_rst_scrub_q <= 1'b0;
                wt_scrub_ptr_q <= {WT_TAGE_ROW_W{1'b0}};
              end else begin
                wt_scrub_ptr_q <= wt_scrub_ptr_q + WT_TAGE_ROW_W'(1);
              end
            end
          end else if (wt_age_active_q) begin
            if (!wt_upd_en_c) begin
              if (wt_scrub_ptr_q == {WT_TAGE_ROW_W{1'b1}}) begin
                wt_age_active_q <= 1'b0;
                wt_age_lsb_q    <= ~wt_age_lsb_q;
                wt_scrub_ptr_q  <= {WT_TAGE_ROW_W{1'b0}};
              end else begin
                wt_scrub_ptr_q  <= wt_scrub_ptr_q + WT_TAGE_ROW_W'(1);
              end
            end
          end else if (wt_upd_en_c && (tage_tick_q == 15'h7fff)) begin
            wt_age_active_q <= 1'b1;
            wt_scrub_ptr_q  <= {WT_TAGE_ROW_W{1'b0}};
          end

          if (wt_upd_en_c) begin
            // SC threshold adaptation
            if ((u_sc_v0 || u_sc_v1 || u_sc_v2) &&
                u_sc_mag_ok && (u_sc_dir != u_tage_base_dir)) begin
              if (u_sc_dir == upd_taken) begin
                if (sc_thresh_q > 7'd18) sc_thresh_q <= sc_thresh_q - 7'd1;
              end else begin
                if (sc_thresh_q < 7'd80) sc_thresh_q <= sc_thresh_q + 7'd1;
              end
            end

            // Periodic useful-bit aging tick
            tage_tick_q <= tage_tick_q + 15'd1;

            // Meta-predictor adaptation
            if (u_prov_any && u_prov_weak && (u_prov_ctr[2] != u_alt_pred)) begin
              if (u_alt_pred == upd_taken) begin
                if (use_alt_on_na_q != 4'd15) use_alt_on_na_q <= use_alt_on_na_q + 4'd1;
              end else begin
                if (use_alt_on_na_q != 4'd0) use_alt_on_na_q <= use_alt_on_na_q - 4'd1;
              end
            end
          end
        end
      end

      // 6 independent 1D TAGE banks: 4-wide packed rows (`256x68b` WIDE / `128x68b` MCU)
      // holding 4 x 17b slots `{valid[16], u_hi[15], u_lo[14], tag[13:3], ctr[2:0]}`
      // with zero per-row FF arrays, 256/128-cycle cold-reset & aging scrub, and 1W port.
      logic wt_alloc_cond_c;
      logic wt_rst_row_c, wt_age_row_c;
      assign wt_alloc_cond_c = wt_upd_en_c && upd_mispred_i && !u_hit[6] &&
                               (!u_prov_any || (u_prov_ctr[2] != upd_taken));
      assign wt_rst_row_c    = !rst && wt_rst_scrub_q && !wt_upd_en_c;
      assign wt_age_row_c    = !rst && !wt_rst_scrub_q && wt_age_active_q && !wt_upd_en_c;

      for (genvar gt = 1; gt <= 6; gt++) begin : g_wt_bank
        (* ram_style = "block" *) logic [67:0] bank_mem_q [0:WT_TAGE_ROWS-1];
        logic                     u_bank_re_c;
        logic [WT_TAGE_ROW_W-1:0] q_rrow_c, q2_rrow_c, u_rrow_c;
        logic [67:0]              q_row_rd_c, q2_row_rd_c, u_row_rd_c;
        logic [16:0]              q_rd_c, q2_rd_c, u_rd_c;
        logic                     do_prov_c, do_prov_u_c, do_alloc_c, do_dec_u_c;
        logic [1:0]               prov_nu_c, dec_du_c;
        logic                     prov_uhi_n_c, prov_ulo_n_c;
        logic                     bank_we_c;
        logic [WT_TAGE_ROW_W-1:0] bank_waddr_c;
        logic [67:0]              bank_wdata_c;

        assign u_bank_re_c = u_tage_re_c || (!wt_rst_scrub_q && wt_age_active_q);
        assign q_rrow_c    = q_tage_re_c  ? q_idx[gt][WT_TAGE_W-1:2]  : {WT_TAGE_ROW_W{1'b0}};
        assign q2_rrow_c   = q2_tage_re_c ? q2_idx[gt][WT_TAGE_W-1:2] : {WT_TAGE_ROW_W{1'b0}};
        assign u_rrow_c    = u_tage_re_c  ? u_idx[gt][WT_TAGE_W-1:2]
                                          : ((!wt_rst_scrub_q && wt_age_active_q) ? wt_scrub_ptr_q : {WT_TAGE_ROW_W{1'b0}});

        assign q_row_rd_c  = q_tage_re_c  ? bank_mem_q[q_rrow_c]  : 68'd0;
        assign q2_row_rd_c = q2_tage_re_c ? bank_mem_q[q2_rrow_c] : 68'd0;
        assign u_row_rd_c  = u_bank_re_c  ? bank_mem_q[u_rrow_c]  : 68'd0;

        assign q_rd_c  = q_row_rd_c[17*q_idx[gt][1:0] +: 17];
        assign q2_rd_c = q2_row_rd_c[17*q2_idx[gt][1:0] +: 17];
        assign u_rd_c  = u_row_rd_c[17*u_idx[gt][1:0] +: 17];

        assign q_tage_val_rd[gt]  = q_tage_re_c  && q_rd_c[16] &&
                                    !(wt_rst_scrub_q && (q_rrow_c >= wt_scrub_ptr_q));
        assign q_tage_tag_rd[gt]  = q_rd_c[13:3];
        assign q_tage_ctr_rd[gt]  = q_rd_c[2:0];

        assign q2_tage_val_rd[gt] = q2_tage_re_c && q2_rd_c[16] &&
                                    !(wt_rst_scrub_q && (q2_rrow_c >= wt_scrub_ptr_q));
        assign q2_tage_tag_rd[gt] = q2_rd_c[13:3];
        assign q2_tage_ctr_rd[gt] = q2_rd_c[2:0];

        assign u_tage_val_rd[gt]  = u_tage_re_c  && u_rd_c[16] && u_row_ready_c[gt];
        assign u_tage_uhi_rd[gt]  = u_tage_re_c  && u_rd_c[15];
        assign u_tage_ulo_rd[gt]  = u_rd_c[14];
        assign u_tage_tag_rd[gt]  = u_rd_c[13:3];
        assign u_tage_ctr_rd[gt]  = u_rd_c[2:0];
        /* verilator lint_off UNUSEDSIGNAL */
        logic unused_q_u;
        assign unused_q_u = ^{q_rd_c[15:14], q2_rd_c[15:14]};
        /* verilator lint_on UNUSEDSIGNAL */

        assign do_prov_c   = wt_upd_en_c && u_prov_oh[gt];
        assign do_prov_u_c = do_prov_c && (u_prov_ctr[2] != u_alt_pred);
        assign do_alloc_c  = wt_alloc_cond_c && u_alloc_oh[gt];
        assign do_dec_u_c  = wt_alloc_cond_c && !u_alloc_any && u_above_prov[gt] && u_row_ready_c[gt];

        assign prov_nu_c    = w_sat_u2(u_rd_c[15:14], (u_prov_ctr[2] == upd_taken));
        assign dec_du_c     = w_sat_u2(u_rd_c[15:14], 1'b0);
        assign prov_uhi_n_c = do_prov_u_c ? prov_nu_c[1] : u_rd_c[15];
        assign prov_ulo_n_c = do_prov_u_c ? prov_nu_c[0] : u_rd_c[14];

        always_comb begin
          logic [16:0] slot_wdata_v;
          slot_wdata_v = u_rd_c;
          bank_we_c    = 1'b0;
          bank_waddr_c = u_idx[gt][WT_TAGE_W-1:2];
          bank_wdata_c = u_row_rd_c;
          if (wt_rst_row_c) begin
            bank_we_c    = 1'b1;
            bank_waddr_c = wt_scrub_ptr_q;
            bank_wdata_c = 68'd0;
          end else if (do_alloc_c || do_prov_c || do_dec_u_c) begin
            bank_we_c    = 1'b1;
            bank_waddr_c = u_idx[gt][WT_TAGE_W-1:2];
            if (do_alloc_c)     slot_wdata_v = {1'b1, 1'b0, 1'b0, u_tag[gt], (upd_taken ? 3'd4 : 3'd3)};
            else if (do_prov_c) slot_wdata_v = {1'b1, prov_uhi_n_c, prov_ulo_n_c, u_rd_c[13:3], w_sat_ctr3(u_rd_c[2:0], upd_taken)};
            else                slot_wdata_v = {u_rd_c[16], dec_du_c[1], dec_du_c[0], u_rd_c[13:0]};
            bank_wdata_c[17*u_idx[gt][1:0] +: 17] = slot_wdata_v;
          end else if (wt_age_row_c) begin
            bank_we_c    = 1'b1;
            bank_waddr_c = wt_scrub_ptr_q;
            if (!wt_age_lsb_q) begin
              bank_wdata_c = {u_row_rd_c[67], 1'b0, u_row_rd_c[65:51],
                              u_row_rd_c[50], 1'b0, u_row_rd_c[48:34],
                              u_row_rd_c[33], 1'b0, u_row_rd_c[31:17],
                              u_row_rd_c[16], 1'b0, u_row_rd_c[14:0]};
            end else begin
              bank_wdata_c = {u_row_rd_c[67:66], 1'b0, u_row_rd_c[64:51],
                              u_row_rd_c[50:49], 1'b0, u_row_rd_c[47:34],
                              u_row_rd_c[33:32], 1'b0, u_row_rd_c[30:17],
                              u_row_rd_c[16:15], 1'b0, u_row_rd_c[13:0]};
            end
          end
        end

        always_ff @(posedge clk) begin : ff_wt_bank_mem
          if (bank_we_c) begin
            bank_mem_q[bank_waddr_c] <= bank_wdata_c;
          end
        end
      end
      end else begin : g_wt_sync_1rw
        // ====================================================================
        // True Synchronous 1RW SRAM Read Path (SYNC_PRED_SRAM == 1):
        //   F0 launches single-port 1RW synchronous reads across BTB Way-1,
        //   TAGE T1..T6, SC 0..2, ITTAGE tags/targets, and LP metadata.
        //   F1 evaluates tag compares, TAGE prov/alt, SC 3:2 CSA, ITTAGE,
        //   and LP solely from registered SRAM dout (+ same-row bypass).
        //   Updates execute via 2-phase 1RW RMW (zero extra read ports!).
        // ====================================================================
        // Global history & adaptive control state
        logic [3:0]               use_alt_on_na_q;
        logic [14:0]              tage_tick_q;
        logic [127:0]             spec_ghr128_q;
        logic [15:0]              spec_phr16_q;
        logic [6:0]               sc_thresh_q;
        logic [6:0]               sc_thresh_m1_c;
        assign sc_thresh_m1_c = sc_thresh_q - 7'd1;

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

        // Next-cycle speculative GHR/PHR used to align F0 SRAM hash lookups
        // with the exact GHR/PHR state observed at F1 consumption & commit.
        logic [127:0] f0_spec_ghr128_c;
        logic [15:0]  f0_spec_phr16_c;
        always_comb begin : p_wt_sync_next_ghr
          f0_spec_ghr128_c = spec_ghr128_q;
          f0_spec_phr16_c  = spec_phr16_q;
          if (ghr_recover_i) begin
            if (upd_valid && upd_is_branch) begin
              f0_spec_ghr128_c = {eff_upd_ghr128[126:0], upd_taken};
              f0_spec_phr16_c  = upd_taken ? {upd_phr16_i[14:0], upd_pc[2] ^ upd_pc[1]} : upd_phr16_i;
            end else begin
              f0_spec_ghr128_c = eff_upd_ghr128;
              f0_spec_phr16_c  = upd_phr16_i;
            end
          end else if (spec_br_valid_i && spec_br2_valid_i) begin
            f0_spec_ghr128_c = {spec_ghr128_q[125:0], spec_br_taken_i, spec_br2_taken_i};
            if (spec_br_taken_i && spec_br2_taken_i)
              f0_spec_phr16_c = {spec_phr16_q[13:0], q_pc_bit_eff, q2_pc_bit_eff};
            else if (spec_br_taken_i)
              f0_spec_phr16_c = {spec_phr16_q[14:0], q_pc_bit_eff};
            else if (spec_br2_taken_i)
              f0_spec_phr16_c = {spec_phr16_q[14:0], q2_pc_bit_eff};
          end else if (spec_br_valid_i) begin
            f0_spec_ghr128_c = {spec_ghr128_q[126:0], spec_br_taken_i};
            f0_spec_phr16_c  = spec_br_taken_i ? {spec_phr16_q[14:0], q_pc_bit_eff} : spec_phr16_q;
          end
        end

        // ------------------------------------------ 2-Way BTB Way 1 handoff
        // Unified true 1RW 2-way SRAM BTB (with folded valid/PLRU & 2-way RMW)
        // lives in g_btb_w0_sync_1rw (ZERO btb_w1_valid / btb_lru_q FF bloat).
        assign tage_btb_w0_sel = 1'b1;
        assign btb_w1_hit_w    = btb_w1_sync_hit_w;
        assign btb_w1_target_w = btb_w1_sync_target_w;

        // ------------------------------------------ Control enables & RMW FSMs
        logic wt_upd_en_c, u_itt_en_c, u_lp_en_c;
        assign wt_upd_en_c = !rst && upd_valid && !upd_lp_only_i && !flush && upd_is_branch;
        assign u_itt_en_c  = !rst && upd_valid && !upd_lp_only_i && !flush && upd_is_indir_i;
        assign u_lp_en_c   = !rst && upd_valid && !flush && upd_is_branch;

        // TAGE + SC lockstep 2-phase 1RW RMW + cold-reset & alternating u aging scrubbers
        logic                     wt_rst_scrub_q, wt_age_active_q, wt_age_rd_q, wt_age_lsb_q;
        logic [WT_TAGE_ROW_W-1:0] wt_scrub_ptr_q;
        logic                     sc_rst_scrub_q;
        logic [WT_SC_ROW_W-1:0]   sc_scrub_ptr_q;
        logic                     wt_rmw_q;
        logic [WT_TAGE_W-1:0]     wt_rmw_idx_q [1:6];
        logic [10:0]              wt_rmw_tag_q [1:6];
        logic [6:1]               wt_rmw_rdy_q;
        logic [WT_SC_W-1:0]       wt_rmw_sc_idx0_q, wt_rmw_sc_idx1_q, wt_rmw_sc_idx2_q;
        logic                     wt_rmw_sc_rdy0_q, wt_rmw_sc_rdy1_q, wt_rmw_sc_rdy2_q;
        logic                     wt_rmw_taken_q, wt_rmw_mispred_q;

        // F0 TAGE indices/tags (q and q2) + update indices/tags
        logic [127:0] q2_ghr128_c;
        logic [15:0]  q2_phr16_c;
        assign q2_ghr128_c = {f0_spec_ghr128_c[126:0], q2_br1_taken_i};
        assign q2_phr16_c  = q2_br1_taken_i ? {f0_spec_phr16_c[14:0], q_pc[2] ^ q_pc[1]} : f0_spec_phr16_c;

        logic [WT_TAGE_W-1:0] q_idx [1:6], q2_idx [1:6], u_idx [1:6];
        logic [10:0]          q_tag [1:6], q2_tag [1:6], u_tag [1:6];
        logic [6:1]           u_row_ready_c;
        for (genvar gt0 = 1; gt0 <= 6; gt0++) begin : g_wt_sync_hash
          assign q_idx[gt0]         = wt_index(gt0, q_pc[29:1], f0_spec_ghr128_c, f0_spec_phr16_c);
          assign q_tag[gt0]         = wt_tag_fn(gt0, q_pc[31:1], f0_spec_ghr128_c, f0_spec_phr16_c);
          assign q2_idx[gt0]        = wt_index(gt0, q2_pc_i[29:1], q2_ghr128_c, q2_phr16_c);
          assign q2_tag[gt0]        = wt_tag_fn(gt0, q2_pc_i[31:1], q2_ghr128_c, q2_phr16_c);
          assign u_idx[gt0]         = wt_index(gt0, upd_pc[29:1], eff_upd_ghr128, upd_phr16_i);
          assign u_tag[gt0]         = wt_tag_fn(gt0, upd_pc[31:1], eff_upd_ghr128, upd_phr16_i);
          assign u_row_ready_c[gt0] = !wt_rst_scrub_q || (u_idx[gt0][WT_TAGE_W-1:2] < wt_scrub_ptr_q);
        end

        // TAGE F1 outputs & Phase-1 RMW bank reads
        logic        q_tage_val_rd  [1:6], q2_tage_val_rd [1:6];
        logic [10:0] q_tage_tag_rd  [1:6], q2_tage_tag_rd [1:6];
        logic [2:0]  q_tage_ctr_rd  [1:6], q2_tage_ctr_rd [1:6];
        logic        u_tage_val_rd  [1:6], u_tage_uhi_rd  [1:6], u_tage_ulo_rd [1:6];
        logic [10:0] u_tage_tag_rd  [1:6];
        logic [2:0]  u_tage_ctr_rd  [1:6];
        logic [10:0] f1_q_tag_q     [1:6], f1_q2_tag_q    [1:6];

        // Phase-1 TAGE prov/alt/alloc decode (evaluated purely from registered bank_dout_q!)
        logic [6:1] u_hit, u_prov_oh, u_above_prov, u_can_alloc, u_alloc_oh;
        logic [5:1] u_rem_hit, u_alt_oh;
        logic       u_prov_any, u_alt_any, u_alloc_any;
        logic [2:0] u_prov_ctr;
        logic       u_alt_bit, u_bpu_taken_c, u_alt_pred, u_prov_weak, u_tage_base_dir;
        logic       wt_alloc_cond_c;

        assign u_bpu_taken_c = u_bpu_valid_c ? u_bpu_ctr_c[1] : 1'b0;
        for (genvar gu = 1; gu <= 6; gu++) begin : g_wt_sync_uhit
          assign u_hit[gu] = wt_rmw_q && u_tage_val_rd[gu] && (u_tage_tag_rd[gu] == wt_rmw_tag_q[gu]);
        end

        always_comb begin
          u_prov_oh[6] = u_hit[6];
          u_prov_oh[5] = u_hit[5] && !u_hit[6];
          u_prov_oh[4] = u_hit[4] && !(|u_hit[6:5]);
          u_prov_oh[3] = u_hit[3] && !(|u_hit[6:4]);
          u_prov_oh[2] = u_hit[2] && !(|u_hit[6:3]);
          u_prov_oh[1] = u_hit[1] && !(|u_hit[6:2]);
          u_prov_any   = |u_hit[6:1];

          u_rem_hit    = u_hit[5:1] & ~u_prov_oh[5:1];
          u_alt_oh[5]  = u_rem_hit[5];
          u_alt_oh[4]  = u_rem_hit[4] && !u_rem_hit[5];
          u_alt_oh[3]  = u_rem_hit[3] && !(|u_rem_hit[5:4]);
          u_alt_oh[2]  = u_rem_hit[2] && !(|u_rem_hit[5:3]);
          u_alt_oh[1]  = u_rem_hit[1] && !(|u_rem_hit[5:2]);
          u_alt_any    = |u_rem_hit[5:1];

          u_above_prov[6] = !u_hit[6];
          u_above_prov[5] = !(|u_hit[6:5]);
          u_above_prov[4] = !(|u_hit[6:4]);
          u_above_prov[3] = !(|u_hit[6:3]);
          u_above_prov[2] = !(|u_hit[6:2]);
          u_above_prov[1] = !(|u_hit[6:1]);

          for (int t = 1; t <= 6; t++) begin
            u_can_alloc[t] = u_above_prov[t] && wt_rmw_rdy_q[t] &&
                             (!u_tage_val_rd[t] || ({u_tage_uhi_rd[t], u_tage_ulo_rd[t]} == 2'b00));
          end
          u_alloc_oh[1] = u_can_alloc[1];
          u_alloc_oh[2] = u_can_alloc[2] && !u_can_alloc[1];
          u_alloc_oh[3] = u_can_alloc[3] && !(|u_can_alloc[2:1]);
          u_alloc_oh[4] = u_can_alloc[4] && !(|u_can_alloc[3:1]);
          u_alloc_oh[5] = u_can_alloc[5] && !(|u_can_alloc[4:1]);
          u_alloc_oh[6] = u_can_alloc[6] && !(|u_can_alloc[5:1]);
          u_alloc_any   = |u_can_alloc[6:1];

          u_prov_ctr = ({3{u_prov_oh[6]}} & u_tage_ctr_rd[6]) |
                       ({3{u_prov_oh[5]}} & u_tage_ctr_rd[5]) |
                       ({3{u_prov_oh[4]}} & u_tage_ctr_rd[4]) |
                       ({3{u_prov_oh[3]}} & u_tage_ctr_rd[3]) |
                       ({3{u_prov_oh[2]}} & u_tage_ctr_rd[2]) |
                       ({3{u_prov_oh[1]}} & u_tage_ctr_rd[1]) |
                       ({3{!u_prov_any}}  & 3'd4);
          u_alt_bit  = (u_alt_oh[5] & u_tage_ctr_rd[5][2]) |
                       (u_alt_oh[4] & u_tage_ctr_rd[4][2]) |
                       (u_alt_oh[3] & u_tage_ctr_rd[3][2]) |
                       (u_alt_oh[2] & u_tage_ctr_rd[2][2]) |
                       (u_alt_oh[1] & u_tage_ctr_rd[1][2]);
          u_alt_pred      = u_alt_any ? u_alt_bit : u_bpu_taken_c;
          u_prov_weak     = (u_prov_ctr == 3'd3) || (u_prov_ctr == 3'd4);
          u_tage_base_dir = !u_prov_any ? u_bpu_taken_c
                          : ((u_prov_weak && use_alt_on_na_q[3]) ? u_alt_pred : u_prov_ctr[2]);
          wt_alloc_cond_c = wt_rmw_q && wt_rmw_mispred_q && !u_hit[6] &&
                            (!u_prov_any || (u_prov_ctr[2] != wt_rmw_taken_q));
        end

        // 6 Independent 3x 1R1W SDP Sync TAGE Banks (256x68b WIDE / 128x68b MCU)
        // Replicated `q`, `q2`, `u` 1R1W SDP copies: 1 RAMB36E2 each (72b SDP mode),
        // zero query/q2/update contention, full 1-update/cycle pipelined RMW.
        logic wt_rst_row_c, wt_age_rd_fire_c, wt_age_wr_fire_c;
        assign wt_rst_row_c     = !rst && !wt_rmw_q && wt_rst_scrub_q;
        assign wt_age_wr_fire_c = !rst && !wt_rmw_q && !wt_rst_scrub_q && wt_age_active_q && wt_age_rd_q;
        assign wt_age_rd_fire_c = !rst && !wt_rst_scrub_q && wt_age_active_q && !wt_age_rd_q && !wt_upd_en_c;

        for (genvar gt = 1; gt <= 6; gt++) begin : g_wt_bank_1rw
          (* ram_style = "block" *) logic [67:0] bank_mem_q  [0:WT_TAGE_ROWS-1];
          (* ram_style = "block" *) logic [67:0] bank_mem_q2 [0:WT_TAGE_ROWS-1];
          (* ram_style = "block" *) logic [67:0] bank_mem_u  [0:WT_TAGE_ROWS-1];
          logic [67:0]              bank_u_dout_q, bank_q_dout_q, bank_q2_dout_q;
          logic [67:0]              last_wr_row_q, u_row_c, f1_row_c, f1_q2_row_c;
          logic                     f1_byp_v_q, f1_q2_byp_v_q, u_byp_v_q;
          logic                     f1_rd_ok_q, f1_q2_ok_q;
          logic [1:0]               f1_qlane_q, f1_q2lane_q;
          logic [WT_TAGE_ROW_W-1:0] q_rrow_c, q2_rrow_c, u_rrow_c, bank_u_raddr_c;
          logic                     q_row_ready_c, q2_row_ready_c, bank_u_re_c;
          logic [16:0]              q_rd_c, q2_rd_c, u_rd_c;
          logic                     do_prov_c, do_prov_u_c, do_alloc_c, do_dec_u_c;
          logic [1:0]               prov_nu_c, dec_du_c;
          logic                     prov_uhi_n_c, prov_ulo_n_c;
          logic                     bank_we_c;
          logic [WT_TAGE_ROW_W-1:0] bank_waddr_c;
          logic [67:0]              bank_wdata_c;

          assign q_rrow_c       = q_idx[gt][WT_TAGE_W-1:2];
          assign q2_rrow_c      = q2_idx[gt][WT_TAGE_W-1:2];
          assign u_rrow_c       = u_idx[gt][WT_TAGE_W-1:2];
          assign q_row_ready_c  = !(wt_rst_scrub_q && (q_rrow_c >= wt_scrub_ptr_q));
          assign q2_row_ready_c = !(wt_rst_scrub_q && (q2_rrow_c >= wt_scrub_ptr_q));
          assign bank_u_re_c    = (!rst && wt_upd_en_c) || wt_age_rd_fire_c;
          assign bank_u_raddr_c = wt_upd_en_c ? u_rrow_c : wt_scrub_ptr_q;

          assign u_row_c            = u_byp_v_q ? last_wr_row_q : bank_u_dout_q;
          assign u_rd_c             = u_row_c[17*wt_rmw_idx_q[gt][1:0] +: 17];
          assign u_tage_val_rd[gt]  = wt_rmw_q && u_rd_c[16] && wt_rmw_rdy_q[gt];
          assign u_tage_uhi_rd[gt]  = wt_rmw_q && u_rd_c[15];
          assign u_tage_ulo_rd[gt]  = u_rd_c[14];
          assign u_tage_tag_rd[gt]  = u_rd_c[13:3];
          assign u_tage_ctr_rd[gt]  = u_rd_c[2:0];

          assign do_prov_c    = wt_rmw_q && u_prov_oh[gt];
          assign do_prov_u_c  = do_prov_c && (u_prov_ctr[2] != u_alt_pred);
          assign do_alloc_c   = wt_alloc_cond_c && u_alloc_oh[gt];
          assign do_dec_u_c   = wt_alloc_cond_c && !u_alloc_any && u_above_prov[gt] && wt_rmw_rdy_q[gt];
          assign prov_nu_c    = w_sat_u2(u_rd_c[15:14], (u_prov_ctr[2] == wt_rmw_taken_q));
          assign dec_du_c     = w_sat_u2(u_rd_c[15:14], 1'b0);
          assign prov_uhi_n_c = do_prov_u_c ? prov_nu_c[1] : u_rd_c[15];
          assign prov_ulo_n_c = do_prov_u_c ? prov_nu_c[0] : u_rd_c[14];

          always_comb begin
            logic [16:0] slot_wdata_v;
            slot_wdata_v = u_rd_c;
            bank_we_c    = 1'b0;
            bank_waddr_c = wt_rmw_idx_q[gt][WT_TAGE_W-1:2];
            bank_wdata_c = u_row_c;
            if (!rst) begin
              if (wt_rmw_q && (do_alloc_c || do_prov_c || do_dec_u_c)) begin
                bank_we_c    = 1'b1;
                bank_waddr_c = wt_rmw_idx_q[gt][WT_TAGE_W-1:2];
                if (do_alloc_c)     slot_wdata_v = {1'b1, 1'b0, 1'b0, wt_rmw_tag_q[gt], (wt_rmw_taken_q ? 3'd4 : 3'd3)};
                else if (do_prov_c) slot_wdata_v = {1'b1, prov_uhi_n_c, prov_ulo_n_c, u_rd_c[13:3], w_sat_ctr3(u_rd_c[2:0], wt_rmw_taken_q)};
                else                slot_wdata_v = {u_rd_c[16], dec_du_c[1], dec_du_c[0], u_rd_c[13:0]};
                bank_wdata_c[17*wt_rmw_idx_q[gt][1:0] +: 17] = slot_wdata_v;
              end else if (wt_rst_row_c) begin
                bank_we_c    = 1'b1;
                bank_waddr_c = wt_scrub_ptr_q;
                bank_wdata_c = 68'd0;
              end else if (wt_age_wr_fire_c) begin
                bank_we_c    = 1'b1;
                bank_waddr_c = wt_scrub_ptr_q;
                if (!wt_age_lsb_q) begin
                  bank_wdata_c = {u_row_c[67], 1'b0, u_row_c[65:51],
                                  u_row_c[50], 1'b0, u_row_c[48:34],
                                  u_row_c[33], 1'b0, u_row_c[31:17],
                                  u_row_c[16], 1'b0, u_row_c[14:0]};
                end else begin
                  bank_wdata_c = {u_row_c[67:66], 1'b0, u_row_c[64:51],
                                  u_row_c[50:49], 1'b0, u_row_c[47:34],
                                  u_row_c[33:32], 1'b0, u_row_c[30:17],
                                  u_row_c[16:15], 1'b0, u_row_c[13:0]};
                end
              end
            end
          end

          // 3 independent 1R1W SDP BRAM/SRAM banks (RD_CLK_ENABLE=1'1, WR_CLK_ENABLE=1'1)
          always_ff @(posedge clk) begin : ff_wt_bank_q_sdp
            if (bank_we_c)         bank_mem_q[bank_waddr_c] <= bank_wdata_c;
            if (!rst && q_valid)   bank_q_dout_q <= bank_mem_q[q_rrow_c];
          end

          always_ff @(posedge clk) begin : ff_wt_bank_q2_sdp
            if (bank_we_c)            bank_mem_q2[bank_waddr_c] <= bank_wdata_c;
            if (!rst && q2_valid_i)   bank_q2_dout_q <= bank_mem_q2[q2_rrow_c];
          end

          always_ff @(posedge clk) begin : ff_wt_bank_u_sdp
            if (bank_we_c)   bank_mem_u[bank_waddr_c] <= bank_wdata_c;
            if (bank_u_re_c) bank_u_dout_q <= bank_mem_u[bank_u_raddr_c];
          end

          always_ff @(posedge clk) begin : ff_wt_bank_f1
            if (rst) begin
              last_wr_row_q   <= 68'd0;
              f1_byp_v_q      <= 1'b0;
              f1_q2_byp_v_q   <= 1'b0;
              u_byp_v_q       <= 1'b0;
              f1_rd_ok_q      <= 1'b0;
              f1_q2_ok_q      <= 1'b0;
              f1_qlane_q      <= 2'd0;
              f1_q2lane_q     <= 2'd0;
              f1_q_tag_q[gt]  <= 11'd0;
              f1_q2_tag_q[gt] <= 11'd0;
            end else begin
              f1_qlane_q      <= q_idx[gt][1:0];
              f1_q2lane_q     <= q2_idx[gt][1:0];
              f1_q_tag_q[gt]  <= q_tag[gt];
              f1_q2_tag_q[gt] <= q2_tag[gt];
              if (bank_we_c) last_wr_row_q <= bank_wdata_c;

              u_byp_v_q     <= bank_we_c && bank_u_re_c && (bank_waddr_c == bank_u_raddr_c);
              f1_byp_v_q    <= bank_we_c && q_valid && (bank_waddr_c == q_rrow_c);
              f1_q2_byp_v_q <= bank_we_c && q2_valid_i && (bank_waddr_c == q2_rrow_c);
              f1_rd_ok_q    <= q_valid &&
                               (q_row_ready_c || (bank_we_c && (bank_waddr_c == q_rrow_c)));
              f1_q2_ok_q    <= q2_valid_i &&
                               (q2_row_ready_c || (bank_we_c && (bank_waddr_c == q2_rrow_c)));
            end
          end

          assign f1_row_c           = f1_byp_v_q    ? last_wr_row_q : bank_q_dout_q;
          assign f1_q2_row_c        = f1_q2_byp_v_q ? last_wr_row_q : bank_q2_dout_q;
          assign q_rd_c             = f1_row_c[17*f1_qlane_q +: 17];
          assign q2_rd_c            = f1_q2_row_c[17*f1_q2lane_q +: 17];
          assign q_tage_val_rd[gt]  = f1_rd_ok_q && q_rd_c[16];
          assign q_tage_tag_rd[gt]  = q_rd_c[13:3];
          assign q_tage_ctr_rd[gt]  = q_rd_c[2:0];
          assign q2_tage_val_rd[gt] = f1_q2_ok_q && q2_rd_c[16];
          assign q2_tage_tag_rd[gt] = q2_rd_c[13:3];
          assign q2_tage_ctr_rd[gt] = q2_rd_c[2:0];
          /* verilator lint_off UNUSEDSIGNAL */
          logic unused_sync_q_u;
          assign unused_sync_q_u = ^{q_rd_c[15:14], q2_rd_c[15:14]};
          /* verilator lint_on UNUSEDSIGNAL */
        end

        // F1 Primary + Q2 TAGE Provider / Altpred Evaluation
        logic [6:1] q_hit, q_prov_oh, q2_hit, q2_prov_oh;
        logic [5:1] q_rem_hit, q_alt_oh, q2_rem_hit, q2_alt_oh;
        logic       q_prov_any, q_alt_any, q2_prov_any, q2_alt_any;
        logic [2:0] q_prov_ctr, q2_prov_ctr;
        logic       q_alt_bit, q_alt_pred, q_prov_weak, q_tage_base_dir;
        logic       q2_alt_bit, q2_alt_pred, q2_prov_weak, q2_tage_base_dir;
        for (genvar gh = 1; gh <= 6; gh++) begin : g_wt_sync_qhit
          assign q_hit[gh]  = q_valid_eff && q_tage_val_rd[gh] && (q_tage_tag_rd[gh] == f1_q_tag_q[gh]);
          assign q2_hit[gh] = q2_valid_eff && q2_tage_val_rd[gh] && (q2_tage_tag_rd[gh] == f1_q2_tag_q[gh]);
        end

        always_comb begin
          q_prov_oh[6] = q_hit[6];
          q_prov_oh[5] = q_hit[5] && !q_hit[6];
          q_prov_oh[4] = q_hit[4] && !(|q_hit[6:5]);
          q_prov_oh[3] = q_hit[3] && !(|q_hit[6:4]);
          q_prov_oh[2] = q_hit[2] && !(|q_hit[6:3]);
          q_prov_oh[1] = q_hit[1] && !(|q_hit[6:2]);
          q_prov_any   = |q_hit[6:1];
          q_rem_hit    = q_hit[5:1] & ~q_prov_oh[5:1];
          q_alt_oh[5]  = q_rem_hit[5];
          q_alt_oh[4]  = q_rem_hit[4] && !q_rem_hit[5];
          q_alt_oh[3]  = q_rem_hit[3] && !(|q_rem_hit[5:4]);
          q_alt_oh[2]  = q_rem_hit[2] && !(|q_rem_hit[5:3]);
          q_alt_oh[1]  = q_rem_hit[1] && !(|q_rem_hit[5:2]);
          q_alt_any    = |q_rem_hit[5:1];
          q_prov_ctr   = ({3{q_prov_oh[6]}} & q_tage_ctr_rd[6]) |
                         ({3{q_prov_oh[5]}} & q_tage_ctr_rd[5]) |
                         ({3{q_prov_oh[4]}} & q_tage_ctr_rd[4]) |
                         ({3{q_prov_oh[3]}} & q_tage_ctr_rd[3]) |
                         ({3{q_prov_oh[2]}} & q_tage_ctr_rd[2]) |
                         ({3{q_prov_oh[1]}} & q_tage_ctr_rd[1]) |
                         ({3{!q_prov_any}}  & 3'd4);
          q_alt_bit    = (q_alt_oh[5] & q_tage_ctr_rd[5][2]) |
                         (q_alt_oh[4] & q_tage_ctr_rd[4][2]) |
                         (q_alt_oh[3] & q_tage_ctr_rd[3][2]) |
                         (q_alt_oh[2] & q_tage_ctr_rd[2][2]) |
                         (q_alt_oh[1] & q_tage_ctr_rd[1][2]);
          q_alt_pred      = q_alt_any ? q_alt_bit : bpu_entry_taken;
          q_prov_weak     = (q_prov_ctr == 3'd3) || (q_prov_ctr == 3'd4);
          q_tage_base_dir = !q_prov_any ? bpu_entry_taken
                          : ((q_prov_weak && use_alt_on_na_q[3]) ? q_alt_pred : q_prov_ctr[2]);

          q2_prov_oh[6] = q2_hit[6];
          q2_prov_oh[5] = q2_hit[5] && !q2_hit[6];
          q2_prov_oh[4] = q2_hit[4] && !(|q2_hit[6:5]);
          q2_prov_oh[3] = q2_hit[3] && !(|q2_hit[6:4]);
          q2_prov_oh[2] = q2_hit[2] && !(|q2_hit[6:3]);
          q2_prov_oh[1] = q2_hit[1] && !(|q2_hit[6:2]);
          q2_prov_any   = |q2_hit[6:1];
          q2_rem_hit    = q2_hit[5:1] & ~q2_prov_oh[5:1];
          q2_alt_oh[5]  = q2_rem_hit[5];
          q2_alt_oh[4]  = q2_rem_hit[4] && !q2_rem_hit[5];
          q2_alt_oh[3]  = q2_rem_hit[3] && !(|q2_rem_hit[5:4]);
          q2_alt_oh[2]  = q2_rem_hit[2] && !(|q2_rem_hit[5:3]);
          q2_alt_oh[1]  = q2_rem_hit[1] && !(|q2_rem_hit[5:2]);
          q2_alt_any    = |q2_rem_hit[5:1];
          q2_prov_ctr   = ({3{q2_prov_oh[6]}} & q2_tage_ctr_rd[6]) |
                          ({3{q2_prov_oh[5]}} & q2_tage_ctr_rd[5]) |
                          ({3{q2_prov_oh[4]}} & q2_tage_ctr_rd[4]) |
                          ({3{q2_prov_oh[3]}} & q2_tage_ctr_rd[3]) |
                          ({3{q2_prov_oh[2]}} & q2_tage_ctr_rd[2]) |
                          ({3{q2_prov_oh[1]}} & q2_tage_ctr_rd[1]) |
                          ({3{!q2_prov_any}}  & 3'd4);
          q2_alt_bit    = (q2_alt_oh[5] & q2_tage_ctr_rd[5][2]) |
                          (q2_alt_oh[4] & q2_tage_ctr_rd[4][2]) |
                          (q2_alt_oh[3] & q2_tage_ctr_rd[3][2]) |
                          (q2_alt_oh[2] & q2_tage_ctr_rd[2][2]) |
                          (q2_alt_oh[1] & q2_tage_ctr_rd[1][2]);
          q2_alt_pred      = q2_alt_any ? q2_alt_bit : q2_bpu_taken_c;
          q2_prov_weak     = (q2_prov_ctr == 3'd3) || (q2_prov_ctr == 3'd4);
          q2_tage_base_dir = !q2_prov_any ? q2_bpu_taken_c
                           : ((q2_prov_weak && use_alt_on_na_q[3]) ? q2_alt_pred : q2_prov_ctr[2]);
        end

        // -------------------------------- 3-table Statistical Corrector (3x 3-SDP SRAM)
        (* ram_style = "block" *) logic [27:0] sc_mem0_q  [0:WT_SC_ROWS-1];
        (* ram_style = "block" *) logic [27:0] sc_mem0_q2 [0:WT_SC_ROWS-1];
        (* ram_style = "block" *) logic [27:0] sc_mem0_u  [0:WT_SC_ROWS-1];
        (* ram_style = "block" *) logic [27:0] sc_mem1_q  [0:WT_SC_ROWS-1];
        (* ram_style = "block" *) logic [27:0] sc_mem1_q2 [0:WT_SC_ROWS-1];
        (* ram_style = "block" *) logic [27:0] sc_mem1_u  [0:WT_SC_ROWS-1];
        (* ram_style = "block" *) logic [27:0] sc_mem2_q  [0:WT_SC_ROWS-1];
        (* ram_style = "block" *) logic [27:0] sc_mem2_q2 [0:WT_SC_ROWS-1];
        (* ram_style = "block" *) logic [27:0] sc_mem2_u  [0:WT_SC_ROWS-1];
        logic [27:0] sc0_u_dout_q, sc1_u_dout_q, sc2_u_dout_q;
        logic [27:0] sc0_q_dout_q, sc1_q_dout_q, sc2_q_dout_q;
        logic [27:0] sc0_q2_dout_q, sc1_q2_dout_q, sc2_q2_dout_q;
        logic [27:0] sc0_last_wr_q, sc1_last_wr_q, sc2_last_wr_q;
        logic [27:0] sc0_u_row_c, sc1_u_row_c, sc2_u_row_c;
        logic        sc0_byp_v_q, sc1_byp_v_q, sc2_byp_v_q;
        logic        sc0_q2_byp_v_q, sc1_q2_byp_v_q, sc2_q2_byp_v_q;
        logic        sc0_u_byp_v_q, sc1_u_byp_v_q, sc2_u_byp_v_q;
        logic        sc0_rd_ok_q, sc1_rd_ok_q, sc2_rd_ok_q;
        logic        sc0_q2_ok_q, sc1_q2_ok_q, sc2_q2_ok_q;
        logic [1:0]  f1_q_sc_l0_q, f1_q_sc_l1_q, f1_q_sc_l2_q;
        logic [1:0]  f1_q2_sc_l0_q, f1_q2_sc_l1_q, f1_q2_sc_l2_q;

        /* verilator lint_off UNUSEDSIGNAL */
        logic [7:0] q_sc_raw0, q_sc_raw1, q_sc_raw2;
        logic [7:0] q2_sc_raw0, q2_sc_raw1, q2_sc_raw2;
        logic [7:0] u_sc_raw0, u_sc_raw1, u_sc_raw2;
        /* verilator lint_on UNUSEDSIGNAL */
        logic [WT_SC_W-1:0]     q_sc_idx0, q_sc_idx1, q_sc_idx2;
        logic [WT_SC_W-1:0]     q2_sc_idx0, q2_sc_idx1, q2_sc_idx2;
        logic [WT_SC_W-1:0]     u_sc_idx0, u_sc_idx1, u_sc_idx2;
        logic [WT_SC_ROW_W-1:0] q_sc_rrow0, q_sc_rrow1, q_sc_rrow2;
        logic [WT_SC_ROW_W-1:0] q2_sc_rrow0, q2_sc_rrow1, q2_sc_rrow2;
        logic [WT_SC_ROW_W-1:0] u_sc_rrow0, u_sc_rrow1, u_sc_rrow2;
        logic                   q_sc0_rdy_c, q_sc1_rdy_c, q_sc2_rdy_c;
        logic                   q2_sc0_rdy_c, q2_sc1_rdy_c, q2_sc2_rdy_c;
        logic                   u_sc0_rdy_c, u_sc1_rdy_c, u_sc2_rdy_c;
        logic                   sc_rst_row_c, sc_u_re_c;
        logic                   sc0_we_c, sc1_we_c, sc2_we_c;
        logic [WT_SC_ROW_W-1:0] sc0_waddr_c, sc1_waddr_c, sc2_waddr_c;
        logic [27:0]            sc0_wdata_c, sc1_wdata_c, sc2_wdata_c;
        logic [6:0]             u_sc_rd0, u_sc_rd1, u_sc_rd2;
        logic                   u_sc_v0, u_sc_v1, u_sc_v2;
        logic signed [7:0]      u_sc_sum;
        logic                   u_sc_mag_ok, u_sc_dir;

        assign q_sc_raw0  = q_pc[8:1] ^ {4'd0, f0_spec_ghr128_c[3:0]} ^ {f0_spec_ghr128_c[3:0], 4'd0};
        assign q_sc_raw1  = q_pc[8:1] ^ f0_spec_ghr128_c[7:0] ^ f0_spec_phr16_c[7:0];
        assign q_sc_raw2  = (q_pc[8:1] ^ f0_spec_phr16_c[15:8]) ^ (f0_spec_ghr128_c[15:8] ^ f0_spec_ghr128_c[7:0]);
        assign q_sc_idx0  = q_sc_raw0[WT_SC_W-1:0];
        assign q_sc_idx1  = q_sc_raw1[WT_SC_W-1:0];
        assign q_sc_idx2  = q_sc_raw2[WT_SC_W-1:0];
        assign q_sc_rrow0 = q_sc_idx0[WT_SC_W-1:2];
        assign q_sc_rrow1 = q_sc_idx1[WT_SC_W-1:2];
        assign q_sc_rrow2 = q_sc_idx2[WT_SC_W-1:2];

        assign q2_sc_raw0  = q2_pc_i[8:1] ^ {4'd0, q2_ghr128_c[3:0]} ^ {q2_ghr128_c[3:0], 4'd0};
        assign q2_sc_raw1  = q2_pc_i[8:1] ^ q2_ghr128_c[7:0] ^ q2_phr16_c[7:0];
        assign q2_sc_raw2  = (q2_pc_i[8:1] ^ q2_phr16_c[15:8]) ^ (q2_ghr128_c[15:8] ^ q2_ghr128_c[7:0]);
        assign q2_sc_idx0  = q2_sc_raw0[WT_SC_W-1:0];
        assign q2_sc_idx1  = q2_sc_raw1[WT_SC_W-1:0];
        assign q2_sc_idx2  = q2_sc_raw2[WT_SC_W-1:0];
        assign q2_sc_rrow0 = q2_sc_idx0[WT_SC_W-1:2];
        assign q2_sc_rrow1 = q2_sc_idx1[WT_SC_W-1:2];
        assign q2_sc_rrow2 = q2_sc_idx2[WT_SC_W-1:2];

        assign u_sc_raw0  = upd_pc[8:1] ^ {4'd0, eff_upd_ghr128[3:0]} ^ {eff_upd_ghr128[3:0], 4'd0};
        assign u_sc_raw1  = upd_pc[8:1] ^ eff_upd_ghr128[7:0] ^ upd_phr16_i[7:0];
        assign u_sc_raw2  = (upd_pc[8:1] ^ upd_phr16_i[15:8]) ^ (eff_upd_ghr128[15:8] ^ eff_upd_ghr128[7:0]);
        assign u_sc_idx0  = u_sc_raw0[WT_SC_W-1:0];
        assign u_sc_idx1  = u_sc_raw1[WT_SC_W-1:0];
        assign u_sc_idx2  = u_sc_raw2[WT_SC_W-1:0];
        assign u_sc_rrow0 = u_sc_idx0[WT_SC_W-1:2];
        assign u_sc_rrow1 = u_sc_idx1[WT_SC_W-1:2];
        assign u_sc_rrow2 = u_sc_idx2[WT_SC_W-1:2];

        assign q_sc0_rdy_c  = !(sc_rst_scrub_q && (q_sc_rrow0 >= sc_scrub_ptr_q));
        assign q_sc1_rdy_c  = !(sc_rst_scrub_q && (q_sc_rrow1 >= sc_scrub_ptr_q));
        assign q_sc2_rdy_c  = !(sc_rst_scrub_q && (q_sc_rrow2 >= sc_scrub_ptr_q));
        assign q2_sc0_rdy_c = !(sc_rst_scrub_q && (q2_sc_rrow0 >= sc_scrub_ptr_q));
        assign q2_sc1_rdy_c = !(sc_rst_scrub_q && (q2_sc_rrow1 >= sc_scrub_ptr_q));
        assign q2_sc2_rdy_c = !(sc_rst_scrub_q && (q2_sc_rrow2 >= sc_scrub_ptr_q));
        assign u_sc0_rdy_c  = !sc_rst_scrub_q || (u_sc_rrow0 < sc_scrub_ptr_q);
        assign u_sc1_rdy_c  = !sc_rst_scrub_q || (u_sc_rrow1 < sc_scrub_ptr_q);
        assign u_sc2_rdy_c  = !sc_rst_scrub_q || (u_sc_rrow2 < sc_scrub_ptr_q);
        assign sc_rst_row_c = !rst && !wt_rmw_q && sc_rst_scrub_q;
        assign sc_u_re_c    = !rst && wt_upd_en_c;

        assign sc0_u_row_c = sc0_u_byp_v_q ? sc0_last_wr_q : sc0_u_dout_q;
        assign sc1_u_row_c = sc1_u_byp_v_q ? sc1_last_wr_q : sc1_u_dout_q;
        assign sc2_u_row_c = sc2_u_byp_v_q ? sc2_last_wr_q : sc2_u_dout_q;
        assign u_sc_rd0    = sc0_u_row_c[7*wt_rmw_sc_idx0_q[1:0] +: 7];
        assign u_sc_rd1    = sc1_u_row_c[7*wt_rmw_sc_idx1_q[1:0] +: 7];
        assign u_sc_rd2    = sc2_u_row_c[7*wt_rmw_sc_idx2_q[1:0] +: 7];
        assign u_sc_v0     = wt_rmw_q && u_sc_rd0[6] && wt_rmw_sc_rdy0_q;
        assign u_sc_v1     = wt_rmw_q && u_sc_rd1[6] && wt_rmw_sc_rdy1_q;
        assign u_sc_v2     = wt_rmw_q && u_sc_rd2[6] && wt_rmw_sc_rdy2_q;

        always_comb begin
          logic signed [7:0] us0, us1, us2;
          logic signed [5:0] nxt0, nxt1, nxt2;
          us0 = u_sc_v0 ? signed'({{2{u_sc_rd0[5]}}, u_sc_rd0[5:0]}) : 8'sd0;
          us1 = u_sc_v1 ? signed'({{2{u_sc_rd1[5]}}, u_sc_rd1[5:0]}) : 8'sd0;
          us2 = u_sc_v2 ? signed'({{2{u_sc_rd2[5]}}, u_sc_rd2[5:0]}) : 8'sd0;
          u_sc_sum    = w_sc_sum3(us0, us1, us2);
          u_sc_mag_ok = u_sc_sum[7] ? (unsigned'(~u_sc_sum) >= {1'b0, sc_thresh_m1_c})
                                    : (unsigned'(u_sc_sum)  >= {1'b0, sc_thresh_q});
          u_sc_dir    = !u_sc_sum[7];

          nxt0 = u_sc_v0 ? w_sat_ctr6(signed'(u_sc_rd0[5:0]), wt_rmw_taken_q) : (wt_rmw_taken_q ? 6'sd1 : -6'sd1);
          nxt1 = u_sc_v1 ? w_sat_ctr6(signed'(u_sc_rd1[5:0]), wt_rmw_taken_q) : (wt_rmw_taken_q ? 6'sd1 : -6'sd1);
          nxt2 = u_sc_v2 ? w_sat_ctr6(signed'(u_sc_rd2[5:0]), wt_rmw_taken_q) : (wt_rmw_taken_q ? 6'sd1 : -6'sd1);

          sc0_we_c = 1'b0; sc0_waddr_c = wt_rmw_sc_idx0_q[WT_SC_W-1:2]; sc0_wdata_c = sc0_u_row_c;
          sc1_we_c = 1'b0; sc1_waddr_c = wt_rmw_sc_idx1_q[WT_SC_W-1:2]; sc1_wdata_c = sc1_u_row_c;
          sc2_we_c = 1'b0; sc2_waddr_c = wt_rmw_sc_idx2_q[WT_SC_W-1:2]; sc2_wdata_c = sc2_u_row_c;

          if (!rst) begin
            if (wt_rmw_q && wt_rmw_sc_rdy0_q) begin
              sc0_we_c = 1'b1; sc0_waddr_c = wt_rmw_sc_idx0_q[WT_SC_W-1:2];
              sc0_wdata_c[7*wt_rmw_sc_idx0_q[1:0] +: 7] = {1'b1, nxt0};
            end else if (sc_rst_row_c) begin
              sc0_we_c = 1'b1; sc0_waddr_c = sc_scrub_ptr_q; sc0_wdata_c = 28'd0;
            end

            if (wt_rmw_q && wt_rmw_sc_rdy1_q) begin
              sc1_we_c = 1'b1; sc1_waddr_c = wt_rmw_sc_idx1_q[WT_SC_W-1:2];
              sc1_wdata_c[7*wt_rmw_sc_idx1_q[1:0] +: 7] = {1'b1, nxt1};
            end else if (sc_rst_row_c) begin
              sc1_we_c = 1'b1; sc1_waddr_c = sc_scrub_ptr_q; sc1_wdata_c = 28'd0;
            end

            if (wt_rmw_q && wt_rmw_sc_rdy2_q) begin
              sc2_we_c = 1'b1; sc2_waddr_c = wt_rmw_sc_idx2_q[WT_SC_W-1:2];
              sc2_wdata_c[7*wt_rmw_sc_idx2_q[1:0] +: 7] = {1'b1, nxt2};
            end else if (sc_rst_row_c) begin
              sc2_we_c = 1'b1; sc2_waddr_c = sc_scrub_ptr_q; sc2_wdata_c = 28'd0;
            end
          end
        end

        // 3x3 pure 1R1W SDP BRAM/SRAM banks for SC (`q`, `q2`, `u`)
        always_ff @(posedge clk) begin : ff_sc_sdp
          if (sc0_we_c)        sc_mem0_q[sc0_waddr_c]  <= sc0_wdata_c;
          if (!rst && q_valid) sc0_q_dout_q            <= sc_mem0_q[q_sc_rrow0];
          if (sc0_we_c)           sc_mem0_q2[sc0_waddr_c] <= sc0_wdata_c;
          if (!rst && q2_valid_i) sc0_q2_dout_q           <= sc_mem0_q2[q2_sc_rrow0];
          if (sc0_we_c)        sc_mem0_u[sc0_waddr_c]  <= sc0_wdata_c;
          if (sc_u_re_c)       sc0_u_dout_q            <= sc_mem0_u[u_sc_rrow0];

          if (sc1_we_c)        sc_mem1_q[sc1_waddr_c]  <= sc1_wdata_c;
          if (!rst && q_valid) sc1_q_dout_q            <= sc_mem1_q[q_sc_rrow1];
          if (sc1_we_c)           sc_mem1_q2[sc1_waddr_c] <= sc1_wdata_c;
          if (!rst && q2_valid_i) sc1_q2_dout_q           <= sc_mem1_q2[q2_sc_rrow1];
          if (sc1_we_c)        sc_mem1_u[sc1_waddr_c]  <= sc1_wdata_c;
          if (sc_u_re_c)       sc1_u_dout_q            <= sc_mem1_u[u_sc_rrow1];

          if (sc2_we_c)        sc_mem2_q[sc2_waddr_c]  <= sc2_wdata_c;
          if (!rst && q_valid) sc2_q_dout_q            <= sc_mem2_q[q_sc_rrow2];
          if (sc2_we_c)           sc_mem2_q2[sc2_waddr_c] <= sc2_wdata_c;
          if (!rst && q2_valid_i) sc2_q2_dout_q           <= sc_mem2_q2[q2_sc_rrow2];
          if (sc2_we_c)        sc_mem2_u[sc2_waddr_c]  <= sc2_wdata_c;
          if (sc_u_re_c)       sc2_u_dout_q            <= sc_mem2_u[u_sc_rrow2];
        end

        // -------------------------------- Loop Predictor (3x 1R1W SDP meta SRAM + FF iters)
        (* ram_style = "block" *) logic [WT_LP_META_W-1:0] lp_meta_q  [0:WT_LP_N-1];
        (* ram_style = "block" *) logic [WT_LP_META_W-1:0] lp_meta_q2 [0:WT_LP_N-1];
        (* ram_style = "block" *) logic [WT_LP_META_W-1:0] lp_meta_u  [0:WT_LP_N-1];
        logic [WT_LP_META_W-1:0] lp_u_dout_q, lp_q_dout_q, lp_q2_dout_q;
        logic [WT_LP_META_W-1:0] lp_last_wr_q, lp_u_row_c, f1_lp_meta_c, f1_q2_lp_meta_c;
        logic                    lp_byp_v_q, lp_q2_byp_v_q, lp_u_byp_v_q;
        logic                    lp_rd_ok_q, lp_q2_ok_q, f1_q2_b1t_q;
        logic [WT_LP_W-1:0]      f1_q_lp_idx_q, f1_q2_lp_idx_q, lp_rmw_idx_q;
        logic [WT_LP_TAG_W-1:0]  f1_q_lp_tag_q, f1_q2_lp_tag_q, lp_rmw_tag_q;
        logic                    lp_rmw_q, lp_rmw_taken_q, lp_rmw_skip_q, lp_rmw_bwd_q, lp_rmw_rec_q;
        logic [WT_LP_N-1:0]      lp_valid;
        logic [WT_LP_N-1:0][9:0] lp_arch_iter;
        logic [WT_LP_N-1:0][9:0] lp_spec_iter;

        logic [WT_LP_W-1:0]      q_lp_idx, q2_lp_idx, u_lp_idx;
        logic [WT_LP_TAG_W-1:0]  q_lp_tag, q2_lp_tag, u_lp_tag;
        logic [WT_LP_TAG_W-1:0]  u_lp_tag_rd;
        logic [9:0]              u_lp_past_rd, u_lp_arch_rd, q2_lp_eff_iter_c;
        logic [1:0]              u_lp_conf_rd;
        logic                    u_lp_match_c, u_lp_alloc_c, u_lp_hit_upd_c, u_lp_skip_hit_c;
        logic                    lp_we_c, lp_u_re_c;
        logic [WT_LP_W-1:0]      lp_waddr_c;
        logic [WT_LP_META_W-1:0] lp_wdata_c;
        logic                    q_lp_hit, q_lp_taken, q2_lp_hit, q2_lp_taken;

        assign q_lp_idx  = q_pc[WT_LP_W:1];
        assign q_lp_tag  = q_pc[19:WT_LP_W+1];
        assign q2_lp_idx = q2_pc_i[WT_LP_W:1];
        assign q2_lp_tag = q2_pc_i[19:WT_LP_W+1];
        assign u_lp_idx  = upd_pc[WT_LP_W:1];
        assign u_lp_tag  = upd_pc[19:WT_LP_W+1];
        assign lp_u_re_c = !rst && u_lp_en_c;

        assign lp_u_row_c      = lp_u_byp_v_q ? lp_last_wr_q : lp_u_dout_q;
        assign u_lp_tag_rd     = lp_u_row_c[WT_LP_META_W-1:12];
        assign u_lp_past_rd    = lp_u_row_c[11:2];
        assign u_lp_conf_rd    = lp_u_row_c[1:0];
        assign u_lp_arch_rd    = lp_arch_iter[lp_rmw_idx_q];
        assign u_lp_match_c    = lp_rmw_q && lp_valid[lp_rmw_idx_q] && (u_lp_tag_rd == lp_rmw_tag_q);
        assign u_lp_alloc_c    = lp_rmw_q && !lp_rmw_skip_q && !u_lp_match_c &&
                                 lp_rmw_taken_q && lp_rmw_bwd_q &&
                                 (!lp_valid[lp_rmw_idx_q] || (u_lp_conf_rd == 2'd0));
        assign u_lp_hit_upd_c  = lp_rmw_q && !lp_rmw_skip_q && u_lp_match_c;
        assign u_lp_skip_hit_c = lp_rmw_q &&  lp_rmw_skip_q && u_lp_match_c;

        always_comb begin
          logic [9:0] next_past_v;
          logic [1:0] next_conf_v;
          next_past_v = u_lp_past_rd;
          next_conf_v = 2'd0;
          lp_we_c     = 1'b0;
          lp_waddr_c  = lp_rmw_idx_q;
          lp_wdata_c  = lp_u_row_c;
          if (!rst && (u_lp_alloc_c || (u_lp_hit_upd_c && !lp_rmw_taken_q))) begin
            lp_we_c    = 1'b1;
            lp_waddr_c = lp_rmw_idx_q;
            if (u_lp_alloc_c) begin
              lp_wdata_c = {lp_rmw_tag_q, 10'd0, 2'd0};
            end else begin
              if ((u_lp_arch_rd >= 10'd2) && (u_lp_arch_rd < 10'd1023) && (u_lp_past_rd == u_lp_arch_rd)) begin
                next_past_v = u_lp_past_rd;
                next_conf_v = (u_lp_conf_rd == 2'd3) ? 2'd3 : (u_lp_conf_rd + 2'd1);
              end else if ((u_lp_arch_rd >= 10'd2) && (u_lp_arch_rd < 10'd1023)) begin
                next_past_v = u_lp_arch_rd;
                next_conf_v = 2'd1;
              end else begin
                next_past_v = u_lp_past_rd;
                next_conf_v = 2'd0;
              end
              lp_wdata_c = {u_lp_tag_rd, next_past_v, next_conf_v};
            end
          end
        end

        always_ff @(posedge clk) begin : ff_lp_meta_sdp
          if (lp_we_c)            lp_meta_q[lp_waddr_c]  <= lp_wdata_c;
          if (!rst && q_valid)    lp_q_dout_q            <= lp_meta_q[q_lp_idx];
          if (lp_we_c)            lp_meta_q2[lp_waddr_c] <= lp_wdata_c;
          if (!rst && q2_valid_i) lp_q2_dout_q           <= lp_meta_q2[q2_lp_idx];
          if (lp_we_c)            lp_meta_u[lp_waddr_c]  <= lp_wdata_c;
          if (lp_u_re_c)          lp_u_dout_q            <= lp_meta_u[u_lp_idx];
        end

        assign f1_lp_meta_c     = lp_byp_v_q    ? lp_last_wr_q : lp_q_dout_q;
        assign f1_q2_lp_meta_c  = lp_q2_byp_v_q ? lp_last_wr_q : lp_q2_dout_q;
        assign q_lp_hit         = q_valid_eff && lp_rd_ok_q && lp_valid[f1_q_lp_idx_q] &&
                                  (f1_lp_meta_c[WT_LP_META_W-1:12] == f1_q_lp_tag_q) &&
                                  (f1_lp_meta_c[1:0] >= 2'd2) && (f1_lp_meta_c[11:2] >= 10'd2);
        assign q_lp_taken       = (lp_spec_iter[f1_q_lp_idx_q] != f1_lp_meta_c[11:2]);
        assign q2_lp_hit        = q2_valid_eff && lp_q2_ok_q && lp_valid[f1_q2_lp_idx_q] &&
                                  (f1_q2_lp_meta_c[WT_LP_META_W-1:12] == f1_q2_lp_tag_q) &&
                                  (f1_q2_lp_meta_c[1:0] >= 2'd2) && (f1_q2_lp_meta_c[11:2] >= 10'd2);
        assign q2_lp_eff_iter_c = (f1_q2_b1t_q && (f1_q2_lp_idx_q == f1_q_lp_idx_q))
                                ? (lp_spec_iter[f1_q2_lp_idx_q] + 10'd1)
                                : lp_spec_iter[f1_q2_lp_idx_q];
        assign q2_lp_taken      = (q2_lp_eff_iter_c != f1_q2_lp_meta_c[11:2]);

        // F1 SC + LP + TAGE final direction assembly
        always_comb begin
          logic [27:0] r0, r1, r2, r20, r21, r22;
          logic [6:0]  d0, d1, d2, d20, d21, d22;
          logic        v0, v1, v2, v20, v21, v22;
          logic signed [7:0] s0, s1, s2, q_sc_sum, q2_sc_sum;
          logic        q_sc_mag_ok, q_sc_dir, q_sc_override;
          logic        q2_sc_mag_ok, q2_sc_dir, q2_sc_override;

          r0  = sc0_byp_v_q    ? sc0_last_wr_q : sc0_q_dout_q;
          r1  = sc1_byp_v_q    ? sc1_last_wr_q : sc1_q_dout_q;
          r2  = sc2_byp_v_q    ? sc2_last_wr_q : sc2_q_dout_q;
          r20 = sc0_q2_byp_v_q ? sc0_last_wr_q : sc0_q2_dout_q;
          r21 = sc1_q2_byp_v_q ? sc1_last_wr_q : sc1_q2_dout_q;
          r22 = sc2_q2_byp_v_q ? sc2_last_wr_q : sc2_q2_dout_q;

          d0  = r0[7*f1_q_sc_l0_q +: 7];
          d1  = r1[7*f1_q_sc_l1_q +: 7];
          d2  = r2[7*f1_q_sc_l2_q +: 7];
          v0  = q_valid_eff && sc0_rd_ok_q && d0[6];
          v1  = q_valid_eff && sc1_rd_ok_q && d1[6];
          v2  = q_valid_eff && sc2_rd_ok_q && d2[6];
          s0  = v0 ? signed'({{2{d0[5]}}, d0[5:0]}) : 8'sd0;
          s1  = v1 ? signed'({{2{d1[5]}}, d1[5:0]}) : 8'sd0;
          s2  = v2 ? signed'({{2{d2[5]}}, d2[5:0]}) : 8'sd0;
          q_sc_sum      = w_sc_sum3(s0, s1, s2);
          q_sc_mag_ok   = q_sc_sum[7] ? (unsigned'(~q_sc_sum) >= {1'b0, sc_thresh_m1_c})
                                      : (unsigned'(q_sc_sum)  >= {1'b0, sc_thresh_q});
          q_sc_dir      = !q_sc_sum[7];
          q_sc_override = !q_lp_hit && (v0 || v1 || v2) && (!q_prov_any || q_prov_weak) &&
                          q_sc_mag_ok && (q_sc_dir != q_tage_base_dir);
          tage_dir_valid = q_valid_eff && (q_lp_hit || q_sc_override || q_prov_any);
          tage_dir_taken = q_lp_hit ? q_lp_taken : (q_sc_override ? q_sc_dir : q_tage_base_dir);

          d20 = r20[7*f1_q2_sc_l0_q +: 7];
          d21 = r21[7*f1_q2_sc_l1_q +: 7];
          d22 = r22[7*f1_q2_sc_l2_q +: 7];
          v20 = q2_valid_eff && sc0_q2_ok_q && d20[6];
          v21 = q2_valid_eff && sc1_q2_ok_q && d21[6];
          v22 = q2_valid_eff && sc2_q2_ok_q && d22[6];
          s0  = v20 ? signed'({{2{d20[5]}}, d20[5:0]}) : 8'sd0;
          s1  = v21 ? signed'({{2{d21[5]}}, d21[5:0]}) : 8'sd0;
          s2  = v22 ? signed'({{2{d22[5]}}, d22[5:0]}) : 8'sd0;
          q2_sc_sum      = w_sc_sum3(s0, s1, s2);
          q2_sc_mag_ok   = q2_sc_sum[7] ? (unsigned'(~q2_sc_sum) >= {1'b0, sc_thresh_m1_c})
                                        : (unsigned'(q2_sc_sum)  >= {1'b0, sc_thresh_q});
          q2_sc_dir      = !q2_sc_sum[7];
          q2_sc_override = !q2_lp_hit && (v20 || v21 || v22) && (!q2_prov_any || q2_prov_weak) &&
                           q2_sc_mag_ok && (q2_sc_dir != q2_tage_base_dir);
          tage2_dir_valid = q2_valid_eff && (q2_lp_hit || q2_sc_override || q2_prov_any);
          tage2_dir_taken = q2_lp_hit ? q2_lp_taken : (q2_sc_override ? q2_sc_dir : q2_tage_base_dir);
        end

        // -------------------------------- 3-table ITTAGE (9 x pure 1R1W SDP SRAMs)
        (* ram_style = "block" *) logic [67:0]     itt_tag0_q [0:WT_ITT_ROWS-1];
        (* ram_style = "block" *) logic [67:0]     itt_tag0_u [0:WT_ITT_ROWS-1];
        (* ram_style = "block" *) logic [XLEN-1:0] itt_tgt0   [0:WT_ITT0_N-1];
        (* ram_style = "block" *) logic [35:0]     itt_tag1_q [0:WT_ITT_ROWS-1];
        (* ram_style = "block" *) logic [35:0]     itt_tag1_u [0:WT_ITT_ROWS-1];
        (* ram_style = "block" *) logic [XLEN-1:0] itt_tgt1   [0:WT_ITT12_N-1];
        (* ram_style = "block" *) logic [35:0]     itt_tag2_q [0:WT_ITT_ROWS-1];
        (* ram_style = "block" *) logic [35:0]     itt_tag2_u [0:WT_ITT_ROWS-1];
        (* ram_style = "block" *) logic [XLEN-1:0] itt_tgt2   [0:WT_ITT12_N-1];

        logic [67:0]             itt0_tag_u_dout_q, itt0_tag_q_dout_q, itt0_tag_last_wr_q, itt0_tag_u_row_c;
        logic [35:0]             itt1_tag_u_dout_q, itt1_tag_q_dout_q, itt1_tag_last_wr_q, itt1_tag_u_row_c;
        logic [35:0]             itt2_tag_u_dout_q, itt2_tag_q_dout_q, itt2_tag_last_wr_q, itt2_tag_u_row_c;
        logic [XLEN-1:0]         itt0_tgt_dout_q, itt0_tgt_byp_q;
        logic [XLEN-1:0]         itt1_tgt_dout_q, itt1_tgt_byp_q;
        logic [XLEN-1:0]         itt2_tgt_dout_q, itt2_tgt_byp_q;
        logic                    itt0_tag_byp_v_q, itt1_tag_byp_v_q, itt2_tag_byp_v_q;
        logic                    itt0_tag_u_byp_v_q, itt1_tag_u_byp_v_q, itt2_tag_u_byp_v_q;
        logic                    itt0_tgt_byp_v_q, itt1_tgt_byp_v_q, itt2_tgt_byp_v_q;
        logic                    itt0_rd_ok_q, itt1_rd_ok_q, itt2_rd_ok_q;
        logic [15:0]             f1_itt_tag0_q, f1_itt_tag1_q, f1_itt_tag2_q;
        logic [1:0]              f1_itt_l0_q;
        logic                    f1_itt_l1_q, f1_itt_l2_q;

        logic [9:0]              itt_tick_q;
        logic                    itt_rst_scrub_q, itt_age_active_q, itt_age_rd_q;
        logic [WT_ITT_ROW_W-1:0] itt_scrub_ptr_q;
        logic                    itt_rmw_q, itt_rmw_mispred_q;
        logic [XLEN-1:0]         itt_rmw_target_q;
        logic [WT_ITT0_W-1:0]    itt_rmw_idx0_q;
        logic [WT_ITT12_W-1:0]   itt_rmw_idx1_q, itt_rmw_idx2_q;
        logic [15:0]             itt_rmw_tag0_q, itt_rmw_tag1_q, itt_rmw_tag2_q;
        logic                    itt_rmw_rdy0_q, itt_rmw_rdy1_q, itt_rmw_rdy2_q;

        /* verilator lint_off UNUSEDSIGNAL */
        logic [7:0] q_itt_raw0, u_itt_raw0;
        logic [6:0] q_itt_raw1, q_itt_raw2, u_itt_raw1, u_itt_raw2;
        /* verilator lint_on UNUSEDSIGNAL */
        logic [WT_ITT0_W-1:0]    q_itt_idx0, u_itt_idx0;
        logic [WT_ITT12_W-1:0]   q_itt_idx1, q_itt_idx2, u_itt_idx1, u_itt_idx2;
        logic [WT_ITT_ROW_W-1:0] q_itt_rrow0, q_itt_rrow1, q_itt_rrow2;
        logic [WT_ITT_ROW_W-1:0] u_itt_rrow0, u_itt_rrow1, u_itt_rrow2;
        logic [WT_ITT_ROW_W-1:0] itt1_u_raddr_c, itt2_u_raddr_c;
        logic [15:0]             q_itt_tag0, q_itt_tag1, q_itt_tag2;
        logic [15:0]             u_itt_tag0, u_itt_tag1, u_itt_tag2;
        logic                    q_itt_re_c, itt0_u_re_c, itt12_u_re_c;
        logic                    q_itt0_rdy_c, q_itt1_rdy_c, q_itt2_rdy_c;
        logic                    u_itt0_rdy_c, u_itt1_rdy_c, u_itt2_rdy_c;
        logic                    itt_rst_row_c, itt_age_rd_fire_c, itt_age_wr_fire_c;
        logic [16:0]             u_itt_rd0;
        logic [17:0]             u_itt_rd1, u_itt_rd2;
        logic                    u_itt_v0, u_itt_v1, u_itt_v2, u_itt_u1, u_itt_u2;
        logic                    u_itt_hit0, u_itt_hit1, u_itt_hit2;
        logic [1:0]              u_itt_prov;
        logic                    itt_prov1_c, itt_prov2_c, itt_prov3_c;
        logic                    itt_alloc0_c, itt_alloc1_c, itt_alloc2_c;
        logic                    itt_clru1_c, itt_clru2_c;
        logic                    itt0_tag_we_c, itt1_tag_we_c, itt2_tag_we_c;
        logic [WT_ITT_ROW_W-1:0] itt0_tag_waddr_c, itt1_tag_waddr_c, itt2_tag_waddr_c;
        logic [67:0]             itt0_tag_wdata_c;
        logic [35:0]             itt1_tag_wdata_c, itt2_tag_wdata_c;
        logic                    itt0_tgt_we_c, itt0_tgt_re_c;
        logic                    itt1_tgt_we_c, itt1_tgt_re_c;
        logic                    itt2_tgt_we_c, itt2_tgt_re_c;
        logic [WT_ITT0_W-1:0]    itt0_tgt_addr_c;
        logic [WT_ITT12_W-1:0]   itt1_tgt_addr_c, itt2_tgt_addr_c;

        assign q_itt_re_c  = q_valid && q_is_indir_i;
        assign q_itt_raw0  = q_pc[8:1] ^ f0_spec_ghr128_c[7:0] ^ f0_spec_phr16_c[7:0];
        assign q_itt_raw1  = (q_pc[7:1] ^ f0_spec_phr16_c[6:0]) ^
                             ((f0_spec_ghr128_c[6:0] ^ f0_spec_ghr128_c[13:7]) ^ f0_spec_ghr128_c[20:14]);
        assign q_itt_raw2  = (q_pc[7:1] ^ f0_spec_phr16_c[13:7]) ^
                             ((f0_spec_ghr128_c[27:21] ^ f0_spec_ghr128_c[48:42]) ^
                              (f0_spec_ghr128_c[69:63] ^ f0_spec_ghr128_c[90:84]));
        assign q_itt_idx0  = WIDE_PRED ? q_itt_raw0[WT_ITT0_W-1:0]
                                       : (q_itt_raw0[WT_ITT0_W-1:0] ^ {{(WT_ITT0_W-1){1'b0}}, q_itt_raw0[7]});
        assign q_itt_idx1  = WIDE_PRED ? q_itt_raw1[WT_ITT12_W-1:0]
                                       : (q_itt_raw1[WT_ITT12_W-1:0] ^ {{(WT_ITT12_W-1){1'b0}}, q_itt_raw1[6]});
        assign q_itt_idx2  = WIDE_PRED ? q_itt_raw2[WT_ITT12_W-1:0]
                                       : (q_itt_raw2[WT_ITT12_W-1:0] ^ {{(WT_ITT12_W-1){1'b0}}, q_itt_raw2[6]});
        assign q_itt_rrow0 = q_itt_idx0[WT_ITT0_W-1:2];
        assign q_itt_rrow1 = q_itt_idx1[WT_ITT12_W-1:1];
        assign q_itt_rrow2 = q_itt_idx2[WT_ITT12_W-1:1];
        assign q_itt_tag0  = (q_pc[16:1] ^ q_pc[32:17]) ^ (f0_spec_ghr128_c[15:0] ^ f0_spec_phr16_c);
        assign q_itt_tag1  = (q_pc[16:1] ^ q_pc[32:17]) ^
                             ((f0_spec_ghr128_c[31:16] ^ f0_spec_ghr128_c[15:0]) ^
                              {f0_spec_phr16_c[7:0], f0_spec_phr16_c[15:8]});
        assign q_itt_tag2  = (q_pc[16:1] ^ f0_spec_phr16_c) ^
                             ((f0_spec_ghr128_c[63:48] ^ f0_spec_ghr128_c[95:80]) ^ f0_spec_ghr128_c[127:112]);

        assign u_itt_raw0  = upd_pc[8:1] ^ eff_upd_ghr128[7:0] ^ upd_phr16_i[7:0];
        assign u_itt_raw1  = (upd_pc[7:1] ^ upd_phr16_i[6:0]) ^
                             ((eff_upd_ghr128[6:0] ^ eff_upd_ghr128[13:7]) ^ eff_upd_ghr128[20:14]);
        assign u_itt_raw2  = (upd_pc[7:1] ^ upd_phr16_i[13:7]) ^
                             ((eff_upd_ghr128[27:21] ^ eff_upd_ghr128[48:42]) ^
                              (eff_upd_ghr128[69:63] ^ eff_upd_ghr128[90:84]));
        assign u_itt_idx0  = WIDE_PRED ? u_itt_raw0[WT_ITT0_W-1:0]
                                       : (u_itt_raw0[WT_ITT0_W-1:0] ^ {{(WT_ITT0_W-1){1'b0}}, u_itt_raw0[7]});
        assign u_itt_idx1  = WIDE_PRED ? u_itt_raw1[WT_ITT12_W-1:0]
                                       : (u_itt_raw1[WT_ITT12_W-1:0] ^ {{(WT_ITT12_W-1){1'b0}}, u_itt_raw1[6]});
        assign u_itt_idx2  = WIDE_PRED ? u_itt_raw2[WT_ITT12_W-1:0]
                                       : (u_itt_raw2[WT_ITT12_W-1:0] ^ {{(WT_ITT12_W-1){1'b0}}, u_itt_raw2[6]});
        assign u_itt_rrow0 = u_itt_idx0[WT_ITT0_W-1:2];
        assign u_itt_rrow1 = u_itt_idx1[WT_ITT12_W-1:1];
        assign u_itt_rrow2 = u_itt_idx2[WT_ITT12_W-1:1];
        assign u_itt_tag0  = (upd_pc[16:1] ^ upd_pc[32:17]) ^ (eff_upd_ghr128[15:0] ^ upd_phr16_i);
        assign u_itt_tag1  = (upd_pc[16:1] ^ upd_pc[32:17]) ^
                             ((eff_upd_ghr128[31:16] ^ eff_upd_ghr128[15:0]) ^
                              {upd_phr16_i[7:0], upd_phr16_i[15:8]});
        assign u_itt_tag2  = (upd_pc[16:1] ^ upd_phr16_i) ^
                             ((eff_upd_ghr128[63:48] ^ eff_upd_ghr128[95:80]) ^ eff_upd_ghr128[127:112]);

        assign q_itt0_rdy_c      = !(itt_rst_scrub_q && (q_itt_rrow0 >= itt_scrub_ptr_q));
        assign q_itt1_rdy_c      = !(itt_rst_scrub_q && (q_itt_rrow1 >= itt_scrub_ptr_q));
        assign q_itt2_rdy_c      = !(itt_rst_scrub_q && (q_itt_rrow2 >= itt_scrub_ptr_q));
        assign u_itt0_rdy_c      = !itt_rst_scrub_q || (u_itt_rrow0 < itt_scrub_ptr_q);
        assign u_itt1_rdy_c      = !itt_rst_scrub_q || (u_itt_rrow1 < itt_scrub_ptr_q);
        assign u_itt2_rdy_c      = !itt_rst_scrub_q || (u_itt_rrow2 < itt_scrub_ptr_q);
        assign itt_rst_row_c     = !rst && !itt_rmw_q && itt_rst_scrub_q;
        assign itt_age_wr_fire_c = !rst && !itt_rmw_q && !itt_rst_scrub_q && itt_age_active_q && itt_age_rd_q;
        assign itt_age_rd_fire_c = !rst && !itt_rst_scrub_q && itt_age_active_q && !itt_age_rd_q && !u_itt_en_c;
        assign itt0_u_re_c       = !rst && u_itt_en_c;
        assign itt12_u_re_c      = (!rst && u_itt_en_c) || itt_age_rd_fire_c;
        assign itt1_u_raddr_c    = u_itt_en_c ? u_itt_rrow1 : itt_scrub_ptr_q;
        assign itt2_u_raddr_c    = u_itt_en_c ? u_itt_rrow2 : itt_scrub_ptr_q;

        assign itt0_tag_u_row_c = itt0_tag_u_byp_v_q ? itt0_tag_last_wr_q : itt0_tag_u_dout_q;
        assign itt1_tag_u_row_c = itt1_tag_u_byp_v_q ? itt1_tag_last_wr_q : itt1_tag_u_dout_q;
        assign itt2_tag_u_row_c = itt2_tag_u_byp_v_q ? itt2_tag_last_wr_q : itt2_tag_u_dout_q;

        assign u_itt_rd0  = itt0_tag_u_row_c[17*itt_rmw_idx0_q[1:0] +: 17];
        assign u_itt_rd1  = itt_rmw_idx1_q[0] ? itt1_tag_u_row_c[35:18] : itt1_tag_u_row_c[17:0];
        assign u_itt_rd2  = itt_rmw_idx2_q[0] ? itt2_tag_u_row_c[35:18] : itt2_tag_u_row_c[17:0];
        assign u_itt_v0   = itt_rmw_q && u_itt_rd0[16] && itt_rmw_rdy0_q;
        assign u_itt_v1   = itt_rmw_q && u_itt_rd1[17] && itt_rmw_rdy1_q;
        assign u_itt_v2   = itt_rmw_q && u_itt_rd2[17] && itt_rmw_rdy2_q;
        assign u_itt_u1   = u_itt_v1 && u_itt_rd1[16];
        assign u_itt_u2   = u_itt_v2 && u_itt_rd2[16];
        assign u_itt_hit0 = u_itt_v0 && (u_itt_rd0[15:0] == itt_rmw_tag0_q);
        assign u_itt_hit1 = u_itt_v1 && (u_itt_rd1[15:0] == itt_rmw_tag1_q);
        assign u_itt_hit2 = u_itt_v2 && (u_itt_rd2[15:0] == itt_rmw_tag2_q);
        assign u_itt_prov = u_itt_hit2 ? 2'd3 : (u_itt_hit1 ? 2'd2 : (u_itt_hit0 ? 2'd1 : 2'd0));

        assign itt_prov1_c  = itt_rmw_q && (u_itt_prov == 2'd1) && itt_rmw_rdy0_q;
        assign itt_prov2_c  = itt_rmw_q && (u_itt_prov == 2'd2) && itt_rmw_rdy1_q;
        assign itt_prov3_c  = itt_rmw_q && (u_itt_prov == 2'd3) && itt_rmw_rdy2_q;
        assign itt_alloc0_c = itt_rmw_q && (u_itt_prov == 2'd0) && itt_rmw_rdy0_q;
        assign itt_alloc1_c = itt_rmw_q && itt_rmw_mispred_q && (u_itt_prov == 2'd1) &&
                              (!u_itt_v1 || !u_itt_u1) && itt_rmw_rdy1_q;
        assign itt_alloc2_c = itt_rmw_q && itt_rmw_mispred_q && (u_itt_prov != 2'd0) &&
                              (u_itt_prov < 2'd3) && !itt_alloc1_c &&
                              (!u_itt_v2 || !u_itt_u2) && itt_rmw_rdy2_q;
        assign itt_clru1_c  = itt_rmw_q && itt_rmw_mispred_q && (u_itt_prov == 2'd1) &&
                              !itt_alloc1_c && !itt_alloc2_c && itt_rmw_rdy1_q;
        assign itt_clru2_c  = itt_rmw_q && itt_rmw_mispred_q && (u_itt_prov != 2'd0) &&
                              (u_itt_prov < 2'd3) && !itt_alloc1_c && !itt_alloc2_c && itt_rmw_rdy2_q;

        always_comb begin
          logic [17:0] slot1_v, slot2_v;
          slot1_v = u_itt_rd1;
          slot2_v = u_itt_rd2;

          itt0_tag_we_c = 1'b0; itt0_tag_waddr_c = itt_rmw_idx0_q[WT_ITT0_W-1:2]; itt0_tag_wdata_c = itt0_tag_u_row_c;
          itt1_tag_we_c = 1'b0; itt1_tag_waddr_c = itt_rmw_idx1_q[WT_ITT12_W-1:1]; itt1_tag_wdata_c = itt1_tag_u_row_c;
          itt2_tag_we_c = 1'b0; itt2_tag_waddr_c = itt_rmw_idx2_q[WT_ITT12_W-1:1]; itt2_tag_wdata_c = itt2_tag_u_row_c;
          itt0_tgt_we_c = 1'b0; itt0_tgt_re_c = !rst && q_itt_re_c; itt0_tgt_addr_c = itt_rmw_idx0_q;
          itt1_tgt_we_c = 1'b0; itt1_tgt_re_c = !rst && q_itt_re_c; itt1_tgt_addr_c = itt_rmw_idx1_q;
          itt2_tgt_we_c = 1'b0; itt2_tgt_re_c = !rst && q_itt_re_c; itt2_tgt_addr_c = itt_rmw_idx2_q;

          if (!rst) begin
            if (itt_alloc0_c) begin
              itt0_tag_we_c    = 1'b1;
              itt0_tag_waddr_c = itt_rmw_idx0_q[WT_ITT0_W-1:2];
              itt0_tag_wdata_c[17*itt_rmw_idx0_q[1:0] +: 17] = {1'b1, itt_rmw_tag0_q};
            end else if (itt_rst_row_c) begin
              itt0_tag_we_c = 1'b1; itt0_tag_waddr_c = itt_scrub_ptr_q; itt0_tag_wdata_c = 68'd0;
            end

            if (itt_alloc1_c || itt_prov2_c || itt_clru1_c) begin
              itt1_tag_we_c    = 1'b1;
              itt1_tag_waddr_c = itt_rmw_idx1_q[WT_ITT12_W-1:1];
              if (itt_alloc1_c)     slot1_v = {1'b1, 1'b0, itt_rmw_tag1_q};
              else if (itt_prov2_c) slot1_v = {1'b1, !itt_rmw_mispred_q, u_itt_rd1[15:0]};
              else                  slot1_v = {u_itt_rd1[17], 1'b0, u_itt_rd1[15:0]};
              if (itt_rmw_idx1_q[0]) itt1_tag_wdata_c[35:18] = slot1_v;
              else                   itt1_tag_wdata_c[17:0]  = slot1_v;
            end else if (itt_rst_row_c) begin
              itt1_tag_we_c = 1'b1; itt1_tag_waddr_c = itt_scrub_ptr_q; itt1_tag_wdata_c = 36'd0;
            end else if (itt_age_wr_fire_c) begin
              itt1_tag_we_c    = 1'b1;
              itt1_tag_waddr_c = itt_scrub_ptr_q;
              itt1_tag_wdata_c = {itt1_tag_u_row_c[35], 1'b0, itt1_tag_u_row_c[33:18],
                                  itt1_tag_u_row_c[17], 1'b0, itt1_tag_u_row_c[15:0]};
            end

            if (itt_alloc2_c || itt_prov3_c || itt_clru2_c) begin
              itt2_tag_we_c    = 1'b1;
              itt2_tag_waddr_c = itt_rmw_idx2_q[WT_ITT12_W-1:1];
              if (itt_alloc2_c)     slot2_v = {1'b1, 1'b0, itt_rmw_tag2_q};
              else if (itt_prov3_c) slot2_v = {1'b1, !itt_rmw_mispred_q, u_itt_rd2[15:0]};
              else                  slot2_v = {u_itt_rd2[17], 1'b0, u_itt_rd2[15:0]};
              if (itt_rmw_idx2_q[0]) itt2_tag_wdata_c[35:18] = slot2_v;
              else                   itt2_tag_wdata_c[17:0]  = slot2_v;
            end else if (itt_rst_row_c) begin
              itt2_tag_we_c = 1'b1; itt2_tag_waddr_c = itt_scrub_ptr_q; itt2_tag_wdata_c = 36'd0;
            end else if (itt_age_wr_fire_c) begin
              itt2_tag_we_c    = 1'b1;
              itt2_tag_waddr_c = itt_scrub_ptr_q;
              itt2_tag_wdata_c = {itt2_tag_u_row_c[35], 1'b0, itt2_tag_u_row_c[33:18],
                                  itt2_tag_u_row_c[17], 1'b0, itt2_tag_u_row_c[15:0]};
            end

            if (itt_prov1_c || itt_alloc0_c) begin
              itt0_tgt_we_c = 1'b1; itt0_tgt_addr_c = itt_rmw_idx0_q;
            end

            if (itt_alloc1_c || (itt_prov2_c && (!itt_rmw_mispred_q || !u_itt_u1))) begin
              itt1_tgt_we_c = 1'b1; itt1_tgt_addr_c = itt_rmw_idx1_q;
            end

            if (itt_alloc2_c || (itt_prov3_c && (!itt_rmw_mispred_q || !u_itt_u2))) begin
              itt2_tgt_we_c = 1'b1; itt2_tgt_addr_c = itt_rmw_idx2_q;
            end
          end
        end

        // Pure 1R1W SDP BRAM/SRAMs for ITTAGE tags (`q`, `u`) + targets
        always_ff @(posedge clk) begin : ff_itt_sdp
          if (itt0_tag_we_c)      itt_tag0_q[itt0_tag_waddr_c] <= itt0_tag_wdata_c;
          if (!rst && q_itt_re_c) itt0_tag_q_dout_q            <= itt_tag0_q[q_itt_rrow0];
          if (itt0_tag_we_c)      itt_tag0_u[itt0_tag_waddr_c] <= itt0_tag_wdata_c;
          if (itt0_u_re_c)        itt0_tag_u_dout_q            <= itt_tag0_u[u_itt_rrow0];

          if (itt1_tag_we_c)      itt_tag1_q[itt1_tag_waddr_c] <= itt1_tag_wdata_c;
          if (!rst && q_itt_re_c) itt1_tag_q_dout_q            <= itt_tag1_q[q_itt_rrow1];
          if (itt1_tag_we_c)      itt_tag1_u[itt1_tag_waddr_c] <= itt1_tag_wdata_c;
          if (itt12_u_re_c)       itt1_tag_u_dout_q            <= itt_tag1_u[itt1_u_raddr_c];

          if (itt2_tag_we_c)      itt_tag2_q[itt2_tag_waddr_c] <= itt2_tag_wdata_c;
          if (!rst && q_itt_re_c) itt2_tag_q_dout_q            <= itt_tag2_q[q_itt_rrow2];
          if (itt2_tag_we_c)      itt_tag2_u[itt2_tag_waddr_c] <= itt2_tag_wdata_c;
          if (itt12_u_re_c)       itt2_tag_u_dout_q            <= itt_tag2_u[itt2_u_raddr_c];

          if (itt0_tgt_we_c)      itt_tgt0[itt0_tgt_addr_c] <= itt_rmw_target_q;
          if (itt0_tgt_re_c)      itt0_tgt_dout_q           <= itt_tgt0[q_itt_idx0];

          if (itt1_tgt_we_c)      itt_tgt1[itt1_tgt_addr_c] <= itt_rmw_target_q;
          if (itt1_tgt_re_c)      itt1_tgt_dout_q           <= itt_tgt1[q_itt_idx1];

          if (itt2_tgt_we_c)      itt_tgt2[itt2_tgt_addr_c] <= itt_rmw_target_q;
          if (itt2_tgt_re_c)      itt2_tgt_dout_q           <= itt_tgt2[q_itt_idx2];
        end

        always_comb begin
          logic [67:0]     r0;
          logic [35:0]     r1, r2;
          logic [16:0]     d0;
          /* verilator lint_off UNUSEDSIGNAL */
          logic [17:0]     d1, d2;
          /* verilator lint_on UNUSEDSIGNAL */
          logic            h0, h1, h2;
          logic [XLEN-1:0] t0, t1, t2;
          r0 = itt0_tag_byp_v_q ? itt0_tag_last_wr_q : itt0_tag_q_dout_q;
          r1 = itt1_tag_byp_v_q ? itt1_tag_last_wr_q : itt1_tag_q_dout_q;
          r2 = itt2_tag_byp_v_q ? itt2_tag_last_wr_q : itt2_tag_q_dout_q;
          d0 = r0[17*f1_itt_l0_q +: 17];
          d1 = f1_itt_l1_q ? r1[35:18] : r1[17:0];
          d2 = f1_itt_l2_q ? r2[35:18] : r2[17:0];
          t0 = itt0_tgt_byp_v_q ? itt0_tgt_byp_q : itt0_tgt_dout_q;
          t1 = itt1_tgt_byp_v_q ? itt1_tgt_byp_q : itt1_tgt_dout_q;
          t2 = itt2_tgt_byp_v_q ? itt2_tgt_byp_q : itt2_tgt_dout_q;
          h0 = q_valid_eff && q_is_indir_eff && itt0_rd_ok_q && d0[16] && (d0[15:0] == f1_itt_tag0_q);
          h1 = q_valid_eff && q_is_indir_eff && itt1_rd_ok_q && d1[17] && (d1[15:0] == f1_itt_tag1_q);
          h2 = q_valid_eff && q_is_indir_eff && itt2_rd_ok_q && d2[17] && (d2[15:0] == f1_itt_tag2_q);
          ibtb_hit_w    = h2 || h1 || h0;
          ibtb_target_w = h2 ? t2 : (h1 ? t1 : t0);
        end

        // -------------------------------- Control, bypass, scrubber & LP FF state
        always_ff @(posedge clk) begin : ff_wt_sync_state
          if (rst) begin
            spec_ghr128_q    <= 128'd0;
            spec_phr16_q     <= 16'd0;
            use_alt_on_na_q  <= 4'd8;
            tage_tick_q      <= 15'd0;
            itt_tick_q       <= 10'd0;
            sc_thresh_q      <= 7'd36;
`ifdef MOSAIC_PREDICTOR_MUTANT_NO_RESET_VALID
            wt_rst_scrub_q   <= 1'b0;
            sc_rst_scrub_q   <= 1'b0;
            itt_rst_scrub_q  <= 1'b0;
`else
            wt_rst_scrub_q   <= 1'b1;
            sc_rst_scrub_q   <= 1'b1;
            itt_rst_scrub_q  <= 1'b1;
`endif
            wt_age_active_q  <= 1'b0;
            wt_age_rd_q      <= 1'b0;
            wt_age_lsb_q     <= 1'b0;
            wt_scrub_ptr_q   <= {WT_TAGE_ROW_W{1'b0}};
            sc_scrub_ptr_q   <= {WT_SC_ROW_W{1'b0}};
            wt_rmw_q         <= 1'b0;
            wt_rmw_rdy_q     <= 6'd0;
            wt_rmw_sc_idx0_q <= {WT_SC_W{1'b0}};
            wt_rmw_sc_idx1_q <= {WT_SC_W{1'b0}};
            wt_rmw_sc_idx2_q <= {WT_SC_W{1'b0}};
            wt_rmw_sc_rdy0_q <= 1'b0;
            wt_rmw_sc_rdy1_q <= 1'b0;
            wt_rmw_sc_rdy2_q <= 1'b0;
            wt_rmw_taken_q   <= 1'b0;
            wt_rmw_mispred_q <= 1'b0;
            for (int t = 1; t <= 6; t++) begin
              wt_rmw_idx_q[t] <= {WT_TAGE_W{1'b0}};
              wt_rmw_tag_q[t] <= 11'd0;
            end
            sc0_last_wr_q    <= 28'd0; sc1_last_wr_q <= 28'd0; sc2_last_wr_q <= 28'd0;
            sc0_byp_v_q      <= 1'b0; sc1_byp_v_q <= 1'b0; sc2_byp_v_q <= 1'b0;
            sc0_q2_byp_v_q   <= 1'b0; sc1_q2_byp_v_q <= 1'b0; sc2_q2_byp_v_q <= 1'b0;
            sc0_u_byp_v_q    <= 1'b0; sc1_u_byp_v_q <= 1'b0; sc2_u_byp_v_q <= 1'b0;
            sc0_rd_ok_q      <= 1'b0; sc1_rd_ok_q <= 1'b0; sc2_rd_ok_q <= 1'b0;
            sc0_q2_ok_q      <= 1'b0; sc1_q2_ok_q <= 1'b0; sc2_q2_ok_q <= 1'b0;
            f1_q_sc_l0_q     <= 2'd0; f1_q_sc_l1_q <= 2'd0; f1_q_sc_l2_q <= 2'd0;
            f1_q2_sc_l0_q    <= 2'd0; f1_q2_sc_l1_q <= 2'd0; f1_q2_sc_l2_q <= 2'd0;
            lp_valid         <= {WT_LP_N{1'b0}};
            lp_rmw_q         <= 1'b0;
            lp_rmw_idx_q     <= {WT_LP_W{1'b0}};
            lp_rmw_tag_q     <= {WT_LP_TAG_W{1'b0}};
            lp_rmw_taken_q   <= 1'b0;
            lp_rmw_skip_q    <= 1'b0;
            lp_rmw_bwd_q     <= 1'b0;
            lp_rmw_rec_q     <= 1'b0;
            lp_last_wr_q     <= {WT_LP_META_W{1'b0}};
            lp_byp_v_q       <= 1'b0;
            lp_q2_byp_v_q    <= 1'b0;
            lp_u_byp_v_q     <= 1'b0;
            lp_rd_ok_q       <= 1'b0;
            lp_q2_ok_q       <= 1'b0;
            f1_q2_b1t_q      <= 1'b0;
            f1_q_lp_idx_q    <= {WT_LP_W{1'b0}};
            f1_q2_lp_idx_q   <= {WT_LP_W{1'b0}};
            f1_q_lp_tag_q    <= {WT_LP_TAG_W{1'b0}};
            f1_q2_lp_tag_q   <= {WT_LP_TAG_W{1'b0}};
            itt_age_active_q <= 1'b0;
            itt_age_rd_q     <= 1'b0;
            itt_scrub_ptr_q  <= {WT_ITT_ROW_W{1'b0}};
            itt_rmw_q        <= 1'b0;
            itt_rmw_mispred_q <= 1'b0;
            itt_rmw_target_q <= {XLEN{1'b0}};
            itt_rmw_idx0_q   <= {WT_ITT0_W{1'b0}};
            itt_rmw_idx1_q   <= {WT_ITT12_W{1'b0}};
            itt_rmw_idx2_q   <= {WT_ITT12_W{1'b0}};
            itt_rmw_tag0_q   <= 16'd0;
            itt_rmw_tag1_q   <= 16'd0;
            itt_rmw_tag2_q   <= 16'd0;
            itt_rmw_rdy0_q   <= 1'b0;
            itt_rmw_rdy1_q   <= 1'b0;
            itt_rmw_rdy2_q   <= 1'b0;
            itt0_tag_last_wr_q <= 68'd0; itt1_tag_last_wr_q <= 36'd0; itt2_tag_last_wr_q <= 36'd0;
            itt0_tag_byp_v_q   <= 1'b0; itt1_tag_byp_v_q <= 1'b0; itt2_tag_byp_v_q <= 1'b0;
            itt0_tag_u_byp_v_q <= 1'b0; itt1_tag_u_byp_v_q <= 1'b0; itt2_tag_u_byp_v_q <= 1'b0;
            itt0_tgt_byp_v_q   <= 1'b0; itt1_tgt_byp_v_q <= 1'b0; itt2_tgt_byp_v_q <= 1'b0;
            itt0_tgt_byp_q     <= {XLEN{1'b0}}; itt1_tgt_byp_q <= {XLEN{1'b0}}; itt2_tgt_byp_q <= {XLEN{1'b0}};
            itt0_rd_ok_q       <= 1'b0; itt1_rd_ok_q <= 1'b0; itt2_rd_ok_q <= 1'b0;
            f1_itt_tag0_q      <= 16'd0; f1_itt_tag1_q <= 16'd0; f1_itt_tag2_q <= 16'd0;
            f1_itt_l0_q        <= 2'd0; f1_itt_l1_q <= 1'b0; f1_itt_l2_q <= 1'b0;
          end else begin
            // GHR & PHR maintenance (uses shared next-state computed in p_wt_sync_next_ghr)
            spec_ghr128_q <= f0_spec_ghr128_c;
            spec_phr16_q  <= f0_spec_phr16_c;

            // TAGE + SC pipelined 1-update/cycle RMW + scrubbers
            wt_rmw_q <= wt_upd_en_c;
            if (wt_upd_en_c) begin
              wt_rmw_rdy_q     <= u_row_ready_c;
              wt_rmw_sc_idx0_q <= u_sc_idx0;
              wt_rmw_sc_idx1_q <= u_sc_idx1;
              wt_rmw_sc_idx2_q <= u_sc_idx2;
              wt_rmw_sc_rdy0_q <= u_sc0_rdy_c;
              wt_rmw_sc_rdy1_q <= u_sc1_rdy_c;
              wt_rmw_sc_rdy2_q <= u_sc2_rdy_c;
              wt_rmw_taken_q   <= upd_taken;
              wt_rmw_mispred_q <= upd_mispred_i;
              for (int t = 1; t <= 6; t++) begin
                wt_rmw_idx_q[t] <= u_idx[t];
                wt_rmw_tag_q[t] <= u_tag[t];
              end
            end
            if (wt_rmw_q) begin
              tage_tick_q <= tage_tick_q + 15'd1;
              if ((u_sc_v0 || u_sc_v1 || u_sc_v2) && u_sc_mag_ok && (u_sc_dir != u_tage_base_dir)) begin
                if (u_sc_dir == wt_rmw_taken_q) begin
                  if (sc_thresh_q > 7'd18) sc_thresh_q <= sc_thresh_q - 7'd1;
                end else begin
                  if (sc_thresh_q < 7'd80) sc_thresh_q <= sc_thresh_q + 7'd1;
                end
              end
              if (u_prov_any && u_prov_weak && (u_prov_ctr[2] != u_alt_pred)) begin
                if (u_alt_pred == wt_rmw_taken_q) begin
                  if (use_alt_on_na_q != 4'd15) use_alt_on_na_q <= use_alt_on_na_q + 4'd1;
                end else begin
                  if (use_alt_on_na_q != 4'd0) use_alt_on_na_q <= use_alt_on_na_q - 4'd1;
                end
              end
              if (!wt_rst_scrub_q && !wt_age_active_q && (tage_tick_q == 15'h7fff)) begin
                wt_age_active_q <= 1'b1;
                wt_age_rd_q     <= 1'b0;
                wt_scrub_ptr_q  <= {WT_TAGE_ROW_W{1'b0}};
              end
            end
            if (wt_rst_row_c) begin
              if (wt_scrub_ptr_q == {WT_TAGE_ROW_W{1'b1}}) begin
                wt_rst_scrub_q <= 1'b0;
                wt_scrub_ptr_q <= {WT_TAGE_ROW_W{1'b0}};
              end else wt_scrub_ptr_q <= wt_scrub_ptr_q + WT_TAGE_ROW_W'(1);
            end else if (wt_age_wr_fire_c) begin
              wt_age_rd_q <= 1'b0;
              if (wt_scrub_ptr_q == {WT_TAGE_ROW_W{1'b1}}) begin
                wt_age_active_q <= 1'b0;
                wt_age_lsb_q    <= ~wt_age_lsb_q;
                wt_scrub_ptr_q  <= {WT_TAGE_ROW_W{1'b0}};
              end else wt_scrub_ptr_q <= wt_scrub_ptr_q + WT_TAGE_ROW_W'(1);
            end else if (wt_age_rd_fire_c) begin
              wt_age_rd_q <= 1'b1;
            end
            if (sc_rst_row_c) begin
              if (sc_scrub_ptr_q == {WT_SC_ROW_W{1'b1}}) begin
                sc_rst_scrub_q <= 1'b0;
                sc_scrub_ptr_q <= {WT_SC_ROW_W{1'b0}};
              end else sc_scrub_ptr_q <= sc_scrub_ptr_q + WT_SC_ROW_W'(1);
            end

            // SC independent bypasses for u, q, and q2
            f1_q_sc_l0_q  <= q_sc_idx0[1:0];  f1_q_sc_l1_q  <= q_sc_idx1[1:0];  f1_q_sc_l2_q  <= q_sc_idx2[1:0];
            f1_q2_sc_l0_q <= q2_sc_idx0[1:0]; f1_q2_sc_l1_q <= q2_sc_idx1[1:0]; f1_q2_sc_l2_q <= q2_sc_idx2[1:0];
            if (sc0_we_c) sc0_last_wr_q <= sc0_wdata_c;
            if (sc1_we_c) sc1_last_wr_q <= sc1_wdata_c;
            if (sc2_we_c) sc2_last_wr_q <= sc2_wdata_c;
            sc0_u_byp_v_q  <= sc0_we_c && sc_u_re_c && (sc0_waddr_c == u_sc_rrow0);
            sc1_u_byp_v_q  <= sc1_we_c && sc_u_re_c && (sc1_waddr_c == u_sc_rrow1);
            sc2_u_byp_v_q  <= sc2_we_c && sc_u_re_c && (sc2_waddr_c == u_sc_rrow2);
            sc0_byp_v_q    <= sc0_we_c && q_valid && (sc0_waddr_c == q_sc_rrow0);
            sc1_byp_v_q    <= sc1_we_c && q_valid && (sc1_waddr_c == q_sc_rrow1);
            sc2_byp_v_q    <= sc2_we_c && q_valid && (sc2_waddr_c == q_sc_rrow2);
            sc0_q2_byp_v_q <= sc0_we_c && q2_valid_i && (sc0_waddr_c == q2_sc_rrow0);
            sc1_q2_byp_v_q <= sc1_we_c && q2_valid_i && (sc1_waddr_c == q2_sc_rrow1);
            sc2_q2_byp_v_q <= sc2_we_c && q2_valid_i && (sc2_waddr_c == q2_sc_rrow2);
            sc0_rd_ok_q    <= q_valid && (q_sc0_rdy_c || (sc0_we_c && (sc0_waddr_c == q_sc_rrow0)));
            sc1_rd_ok_q    <= q_valid && (q_sc1_rdy_c || (sc1_we_c && (sc1_waddr_c == q_sc_rrow1)));
            sc2_rd_ok_q    <= q_valid && (q_sc2_rdy_c || (sc2_we_c && (sc2_waddr_c == q_sc_rrow2)));
            sc0_q2_ok_q    <= q2_valid_i && (q2_sc0_rdy_c || (sc0_we_c && (sc0_waddr_c == q2_sc_rrow0)));
            sc1_q2_ok_q    <= q2_valid_i && (q2_sc1_rdy_c || (sc1_we_c && (sc1_waddr_c == q2_sc_rrow1)));
            sc2_q2_ok_q    <= q2_valid_i && (q2_sc2_rdy_c || (sc2_we_c && (sc2_waddr_c == q2_sc_rrow2)));

            // LP pipelined 1-update/cycle RMW + independent bypasses + iteration counters
            f1_q_lp_idx_q  <= q_lp_idx;
            f1_q2_lp_idx_q <= q2_lp_idx;
            f1_q_lp_tag_q  <= q_lp_tag;
            f1_q2_lp_tag_q <= q2_lp_tag;
            f1_q2_b1t_q    <= q2_br1_taken_i;
            if (lp_we_c) lp_last_wr_q <= lp_wdata_c;
            lp_u_byp_v_q  <= lp_we_c && lp_u_re_c && (lp_waddr_c == u_lp_idx);
            lp_byp_v_q    <= lp_we_c && q_valid && (lp_waddr_c == q_lp_idx);
            lp_q2_byp_v_q <= lp_we_c && q2_valid_i && (lp_waddr_c == q2_lp_idx);
            lp_rd_ok_q    <= q_valid;
            lp_q2_ok_q    <= q2_valid_i;

            lp_rmw_q <= u_lp_en_c;
            if (u_lp_en_c) begin
              lp_rmw_idx_q   <= u_lp_idx;
              lp_rmw_tag_q   <= u_lp_tag;
              lp_rmw_taken_q <= upd_taken;
              lp_rmw_skip_q  <= upd_skip_lp_i;
              lp_rmw_bwd_q   <= wt_lt_u64(upd_target, upd_pc);
              lp_rmw_rec_q   <= ghr_recover_i;
            end
            if (lp_rmw_q) begin
              if (u_lp_alloc_c) begin
                lp_valid[lp_rmw_idx_q]     <= 1'b1;
                lp_arch_iter[lp_rmw_idx_q] <= 10'd1;
                lp_spec_iter[lp_rmw_idx_q] <= 10'd1;
              end else begin
                if (u_lp_hit_upd_c) begin
                  lp_arch_iter[lp_rmw_idx_q] <= lp_rmw_taken_q
                      ? ((&u_lp_arch_rd) ? 10'd1023 : (u_lp_arch_rd + 10'd1))
                      : 10'd0;
                end
                if (u_lp_skip_hit_c || (u_lp_hit_upd_c && lp_rmw_rec_q)) begin
                  lp_spec_iter[lp_rmw_idx_q] <= lp_rmw_taken_q
                      ? ((&u_lp_arch_rd) ? 10'd1023 : (u_lp_arch_rd + 10'd1))
                      : 10'd0;
                end
              end
            end
            if (ghr_recover_i) begin
              for (int li = 0; li < WT_LP_N; li++) begin
                if (lp_valid[li] && !(lp_rmw_q && (lp_rmw_idx_q == WT_LP_W'(li)) &&
                                      (u_lp_alloc_c || u_lp_skip_hit_c || (u_lp_hit_upd_c && lp_rmw_rec_q)))) begin
                  lp_spec_iter[li] <= lp_arch_iter[li];
                end
              end
            end else begin
              if (spec_br_valid_i && q_lp_hit &&
                  !(lp_rmw_q && (lp_rmw_idx_q == f1_q_lp_idx_q) &&
                    (u_lp_alloc_c || u_lp_skip_hit_c || (u_lp_hit_upd_c && lp_rmw_rec_q)))) begin
                if (spec_br2_valid_i && q2_lp_hit && (f1_q2_lp_idx_q == f1_q_lp_idx_q)) begin
                  lp_spec_iter[f1_q_lp_idx_q] <= (!spec_br_taken_i || !spec_br2_taken_i)
                      ? (spec_br2_taken_i ? 10'd1 : 10'd0)
                      : ((!(&lp_spec_iter[f1_q_lp_idx_q][9:2])) ? (lp_spec_iter[f1_q_lp_idx_q] + 10'd2)
                                                                : lp_spec_iter[f1_q_lp_idx_q]);
                end else begin
                  lp_spec_iter[f1_q_lp_idx_q] <= spec_br_taken_i
                      ? ((!(&lp_spec_iter[f1_q_lp_idx_q][9:2])) ? (lp_spec_iter[f1_q_lp_idx_q] + 10'd1)
                                                                : lp_spec_iter[f1_q_lp_idx_q])
                      : 10'd0;
                end
              end
              if (spec_br_valid_i && spec_br2_valid_i && q2_lp_hit &&
                  !(q_lp_hit && (f1_q2_lp_idx_q == f1_q_lp_idx_q)) &&
                  !(lp_rmw_q && (lp_rmw_idx_q == f1_q2_lp_idx_q) &&
                    (u_lp_alloc_c || u_lp_skip_hit_c || (u_lp_hit_upd_c && lp_rmw_rec_q)))) begin
                lp_spec_iter[f1_q2_lp_idx_q] <= spec_br2_taken_i
                    ? ((!(&lp_spec_iter[f1_q2_lp_idx_q][9:2])) ? (lp_spec_iter[f1_q2_lp_idx_q] + 10'd1)
                                                               : lp_spec_iter[f1_q2_lp_idx_q])
                    : 10'd0;
              end
            end

            // ITTAGE pipelined 1-update/cycle RMW + scrubbers + independent bypasses
            f1_itt_tag0_q <= q_itt_tag0; f1_itt_tag1_q <= q_itt_tag1; f1_itt_tag2_q <= q_itt_tag2;
            f1_itt_l0_q   <= q_itt_idx0[1:0]; f1_itt_l1_q <= q_itt_idx1[0]; f1_itt_l2_q <= q_itt_idx2[0];
            itt_rmw_q <= u_itt_en_c;
            if (u_itt_en_c) begin
              itt_rmw_mispred_q <= upd_mispred_i;
              itt_rmw_target_q  <= upd_target;
              itt_rmw_idx0_q    <= u_itt_idx0;
              itt_rmw_idx1_q    <= u_itt_idx1;
              itt_rmw_idx2_q    <= u_itt_idx2;
              itt_rmw_tag0_q    <= u_itt_tag0;
              itt_rmw_tag1_q    <= u_itt_tag1;
              itt_rmw_tag2_q    <= u_itt_tag2;
              itt_rmw_rdy0_q    <= u_itt0_rdy_c;
              itt_rmw_rdy1_q    <= u_itt1_rdy_c;
              itt_rmw_rdy2_q    <= u_itt2_rdy_c;
            end
            if (itt_rmw_q) begin
              itt_tick_q <= itt_tick_q + 10'd1;
              if (!itt_rst_scrub_q && !itt_age_active_q && (itt_tick_q == 10'h3ff)) begin
                itt_age_active_q <= 1'b1;
                itt_age_rd_q     <= 1'b0;
                itt_scrub_ptr_q  <= {WT_ITT_ROW_W{1'b0}};
              end
            end
            if (itt_rst_row_c) begin
              if (itt_scrub_ptr_q == {WT_ITT_ROW_W{1'b1}}) begin
                itt_rst_scrub_q <= 1'b0;
                itt_scrub_ptr_q <= {WT_ITT_ROW_W{1'b0}};
              end else itt_scrub_ptr_q <= itt_scrub_ptr_q + WT_ITT_ROW_W'(1);
            end else if (itt_age_wr_fire_c) begin
              itt_age_rd_q <= 1'b0;
              if (itt_scrub_ptr_q == {WT_ITT_ROW_W{1'b1}}) begin
                itt_age_active_q <= 1'b0;
                itt_scrub_ptr_q  <= {WT_ITT_ROW_W{1'b0}};
              end else itt_scrub_ptr_q <= itt_scrub_ptr_q + WT_ITT_ROW_W'(1);
            end else if (itt_age_rd_fire_c) begin
              itt_age_rd_q <= 1'b1;
            end

            if (itt0_tag_we_c) itt0_tag_last_wr_q <= itt0_tag_wdata_c;
            if (itt1_tag_we_c) itt1_tag_last_wr_q <= itt1_tag_wdata_c;
            if (itt2_tag_we_c) itt2_tag_last_wr_q <= itt2_tag_wdata_c;
            itt0_tag_u_byp_v_q <= itt0_tag_we_c && itt0_u_re_c  && (itt0_tag_waddr_c == u_itt_rrow0);
            itt1_tag_u_byp_v_q <= itt1_tag_we_c && itt12_u_re_c && (itt1_tag_waddr_c == itt1_u_raddr_c);
            itt2_tag_u_byp_v_q <= itt2_tag_we_c && itt12_u_re_c && (itt2_tag_waddr_c == itt2_u_raddr_c);
            itt0_tag_byp_v_q   <= itt0_tag_we_c && q_itt_re_c && (itt0_tag_waddr_c == q_itt_rrow0);
            itt1_tag_byp_v_q   <= itt1_tag_we_c && q_itt_re_c && (itt1_tag_waddr_c == q_itt_rrow1);
            itt2_tag_byp_v_q   <= itt2_tag_we_c && q_itt_re_c && (itt2_tag_waddr_c == q_itt_rrow2);
            itt0_rd_ok_q       <= q_itt_re_c && (q_itt0_rdy_c || (itt0_tag_we_c && (itt0_tag_waddr_c == q_itt_rrow0)));
            itt1_rd_ok_q       <= q_itt_re_c && (q_itt1_rdy_c || (itt1_tag_we_c && (itt1_tag_waddr_c == q_itt_rrow1)));
            itt2_rd_ok_q       <= q_itt_re_c && (q_itt2_rdy_c || (itt2_tag_we_c && (itt2_tag_waddr_c == q_itt_rrow2)));

            itt0_tgt_byp_v_q <= itt0_tgt_we_c && q_itt_re_c && (itt0_tgt_addr_c == q_itt_idx0);
            itt1_tgt_byp_v_q <= itt1_tgt_we_c && q_itt_re_c && (itt1_tgt_addr_c == q_itt_idx1);
            itt2_tgt_byp_v_q <= itt2_tgt_we_c && q_itt_re_c && (itt2_tgt_addr_c == q_itt_idx2);
            if (itt0_tgt_we_c && q_itt_re_c && (itt0_tgt_addr_c == q_itt_idx0)) itt0_tgt_byp_q <= itt_rmw_target_q;
            if (itt1_tgt_we_c && q_itt_re_c && (itt1_tgt_addr_c == q_itt_idx1)) itt1_tgt_byp_q <= itt_rmw_target_q;
            if (itt2_tgt_we_c && q_itt_re_c && (itt2_tgt_addr_c == q_itt_idx2)) itt2_tgt_byp_q <= itt_rmw_target_q;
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
