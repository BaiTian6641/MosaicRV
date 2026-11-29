// ============================================================================
// mosaic_vec_fp -- vector floating-point packet execution with per-element
// exception flags (work package I-055, CASE=rvv.fp_flags_reduction).
//
// ------------------------------------------------------------------ what it is
//
// The unit executes one vector *packet*: it walks the destination elements of
// one floating-point operation, reads the source elements it needs from the
// banked VRF (`mosaic_vrf`, I-053) through a single read slot, and writes the
// destination through a single write slot. Its configuration is the snapshot
// `mosaic_vec_cfg` (I-052) hands out, exactly as `mosaic_vec_alu` (I-054) and
// `mosaic_vec_lsu` (I-056) take theirs; nothing here re-derives SEW/LMUL from
// anywhere else.
//
// ------------------------------------------------------------- the FPU reuse
//
// *One* `mosaic_fpu` instance -- the datapath I-049 built and
// CASE=fp.operation_matrix proves -- is instantiated here and driven element by
// element behind its own tagged request/response handshake. No arithmetic is
// written a second time: this module contains no adder, no rounder and no NaN
// classifier. The element engine issues one FPU request, waits for `res_valid`
// with `res_ready` held high, and consumes the value and the five flag bits
// beside it. The execution pool instantiates this complete sequencer and numeric
// datapath once per physical slot: eligible waves therefore have independently
// busy FP engines, not inert lanes feeding one serial arithmetic unit. Ordered
// families continue using the slot-zero walker and its existing accumulation.
//
// The FPU's own declared latency (`o_latency_o`) is captured with every
// response and exposed as `o_last_latency_o`, so the case can check the
// declaration (1 cycle for arithmetic, 66 for `fdiv`, 58 for `fsqrt`) rather than
// hard-code it.
//
// ------------------------------------------------------------ the flag rule
//
// The rule, stated once and made checkable in both directions:
//
//   * an element contributes its `{NV,DZ,OF,UF,NX}` to this macro's pending
//     flags if and only if it is **active** (vstart <= i < vl, mask bit set)
//     and the operation is one the spec says raises flags;
//   * an inactive element -- masked off or tail -- performs **no FPU operation**
//     and therefore contributes nothing; it only receives the vma/vta policy
//     write;
//   * elements are folded in ascending element order, and the per-element flag
//     contribution is published on the trace (`o_flag_trace_valid_o` /
//     `o_flag_trace_elem_o` / `o_flag_trace_flags_o`) in that order;
//   * the pending flags become **architectural** only when the macro retires:
//     `commit_valid_i` while a completed macro is pending ORs `pending` into
//     `o_fflags_arch_o`. A `flush_i` before that discards the pending flags and
//     changes nothing architectural. A squashed macro contributes nothing.
//
// The two "inactive" directions the case proves are that a masked-off element
// carrying a signalling NaN does not set NV, and that a masked-off element does
// not perform the FPU operation at all (`o_fpu_issues_o` equals the active
// element count).
//
// ------------------------------------------------------------ the families
//
// NFAM = 15 capability bits, one per family:
//
//   0 ELEM      vfadd, vfsub, vfrsub, vfmul, vfdiv, vfrdiv
//   1 MINMAX    vfmin, vfmax
//   2 SGNJ      vfsgnj, vfsgnjn, vfsgnjx
//   3 CMP       vmfeq, vmfne, vmflt, vmfle, vmfgt, vmfge   (destination = mask)
//   4 CVT       vfcvt.xu.f.v, vfcvt.x.f.v, vfcvt.f.xu.v, vfcvt.f.x.v
//   5 WIDE      vfwcvt.xu.f.v, vfwcvt.x.f.v, vfwcvt.f.xu.v, vfwcvt.f.x.v,
//               vfwcvt.f.f.v                                 (destination 2*SEW)
//   6 NARROW    vfncvt.xu.f.w, vfncvt.x.f.w, vfncvt.f.xu.w, vfncvt.f.x.w,
//               vfncvt.f.f.w, vfncvt.rtz.xu.f.w, vfncvt.rtz.x.f.w,
//               vfncvt.rod.f.f.w                             (source 2*SEW)
//   7 REDSUM    vfredosum (ordered), vfredusum (unordered)
//   8 REDMINMAX vfredmin, vfredmax
//   9 REDWIDE   vfwredosum (ordered), vfwredusum (unordered)  (accumulator 2*SEW)
//  10 SQRT      vfsqrt.v
//  11 FMA       vfmacc, vfnmacc, vfmsac, vfnmsac,
//               vfmadd, vfnmadd, vfmsub, vfnmsub   (VV and VF, SEW = 32/64)
//  12 WIDEFMA   vfwmacc, vfwnmacc, vfwmsac, vfwnmsac (VV and VF, SEW = 32 only;
//               the old-destination element is the 2*SEW addend)
//  13 MISC      vfclass, vfmerge.vfm, vfmv.v.f, vfmv.s.f, vfmv.f.s,
//               vfrec7, vfrsqrt7, vfslide1up.vf, vfslide1down.vf
//  14 WIDEARITH vfwadd, vfwsub, vfwmul, vfwadd.w, vfwsub.w (VV and VF;
//               SEW = 32 only, destination 2*SEW)
//
// The op id -> instruction table is the shared contract
// (`local://VectorFpFullContract.txt`): family 11 ops 0..3 are the
// accumulate forms (the old destination element is the *addend*, numeric
// `req_c_i`), ops 4..7 the madd forms (the old destination element is the
// *multiplicand*, and vs2 is the addend). The fused multiply-add is the
// scalar datapath's one-rounding `fp_fma` -- never a rounded product plus an
// add. Family 12 widens both multiplicands exactly (single->double
// promotion) before the same fused datapath, so the 2*SEW addend sees one
// rounding of the exact product. Family 13's merge and moves are raw data
// motion: the mask *selects* the vfmerge source (it is not an inactivity
// mask), and moves preserve the source payload bit-exactly; `vfmv.f.s`
// publishes the NaN-boxed element 0 on `exec_acc_o` for the Core's
// scalar-destination plumbing. Every vector-scalar (`VF`) source obeys the
// F-extension box rule: at SEW=32 a scalar whose upper 32 bits are not all
// ones *is* the canonical single NaN.
//
// Deliberately NOT implemented, and therefore not claimable: half-precision
// arithmetic of every kind (families 10..14 are refused at SEW=16, leaving
// only the two Zvfhmin conversions that families 5/6 already provide).
//
// SEW=16 is refused for every operation except the two Zvfhmin conversions --
// `vfwcvt.f.f.v` (f16 -> f32, F_WIDE op 4) and `vfncvt.f.f.w` (f32 -> f16,
// F_NARROW op 4) -- which ride the FPU's existing half unpack/round path
// (I-093). Half-precision *arithmetic* stays illegal, so the F/D datapath is
// not widened into a general half unit. Outside SEW=16 the widening/narrowing
// forms exist for SEW=32 (2*SEW = 64 = ELEN).
//
// `o_illegal_o` is set, and the packet issues no VRF transaction and no FPU
// request, for an unknown family, a family whose capability bit is clear, an
// operation id outside the family's table, or an element width the unit does
// not support.
//
// ---------------------------------------------------------------- policy
//
// Same active/tail rule as I-054, stated once:
//
//   element i is active  iff  vstart <= i < vl AND (v0.mask[i] or unmasked);
//   active                            -> written with the result;
//   inactive with vma/vta == 0        -> unchanged;
//   inactive with vma/vta == 1        -> written with all-ones (for a mask
//                                        destination, the bit is written 1).
//
// A mask destination is written with a read-modify-write of its SEW=8 byte,
// because the other bits of that byte belong to other elements.
//
// ------------------------------------------------------ the determinism rule
//
// Element-wise operations, conversions, min/max, sign-injection, comparisons
// and the **ordered** reductions (`vfredosum`, `vfwredosum`) are *deterministic*:
// their result is bit-exact and the case compares with `==`, never with a
// tolerance. `vfredusum` and `vfwredusum` are *permitted to differ* between
// implementations (the spec permits any reduction tree with exact internal
// sums); this unit implements them as the ordered serial fold, which the spec
// names as a valid implementation, and the case checks the result against an
// explicitly enumerated permitted set rather than a tolerance. See the report's
// determinism table and the comparator in sim/unit/tb_vec.cpp.
//
// Mutation hooks
// --------------
// The shipping build defines none of the `MOSAIC_VEC_FP_MUTANT_*` macros. Each
// injects exactly one broken behaviour so the case can be shown to detect it;
// the table is in results/reports/I-055-vector-fp.md.
// ============================================================================

`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
// Both packages carry their own include guards; see mosaic_muldiv.sv for why
// they are included rather than assumed present on the command line.
`include "mosaic_pkg.sv"
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on UNUSEDPARAM */

localparam int unsigned VFP_ROB_W = mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX;
localparam int unsigned VFP_GEN_W = mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN;
localparam int unsigned VFP_UOP_W = mosaic_id_pkg::MOSAIC_ID_W_UOP_INDEX;

module mosaic_vec_fp #(
    parameter int unsigned VLEN = 128,
    parameter int unsigned ELEN = 64,
    parameter int unsigned NFAM = 15
) (
    input  logic                    clk_i,
    input  logic                    rst_i,

    // -------------------------------------------------------- capability gate
    input  logic [NFAM-1:0]         caps_i,

    // ----------------------------------------- configuration snapshot (I-052)
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]             cfg_vtype_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [7:0]              cfg_vl_i,
    input  logic [6:0]              cfg_vstart_i,
    input  logic [2:0]              cfg_frm_i,

    // ------------------------------------------------------------ execution
    input  logic                    exec_valid_i,
    input  logic [4:0]              exec_family_i,
    input  logic [3:0]              exec_op_i,
    input  logic [1:0]              exec_form_i,
    input  logic [4:0]              exec_vd_i,
    input  logic [4:0]              exec_vs1_i,
    input  logic [4:0]              exec_vs2_i,
    input  logic [63:0]             exec_scalar_i,
    input  logic                    exec_mask_en_i,
    // The instruction's own rm field; 111 means "take frm".
    input  logic [2:0]              exec_rm_i,
    // A pool wave executes exactly one logical element with an external
    // read-consumed barrier. Every slot owns its own mosaic_fpu below.
    input  logic                    wv_single_i,
    input  logic [7:0]              wv_elem_i,
    input  logic                    wv_write_allowed_i,
    output logic                    wv_read_done_o,
    output logic                    wv_comp_valid_o,
    output logic [6:0]              wv_comp_index_o,
    output logic [63:0]             wv_comp_data_o,
    input  logic                    wv_comp_ready_i,
    output logic                    numeric_req_o,
    output logic                    numeric_rsp_o,

    // ---------------------------------------------------- the commit boundary
    // "The macro this unit last executed retires." Flags become architectural
    // only here; a flush before this discards them.
    input  logic                    commit_valid_i,
    input  logic                    flush_i,

    // -------------------------------------------------------------- status
    output logic                    exec_busy_o,
    output logic                    exec_done_o,
    output logic                    exec_illegal_o,
    output logic                    exec_trap_o,
    output logic [6:0]              exec_trap_elem_o,
    output logic [7:0]              exec_elems_o,
    output logic [7:0]              exec_cur_o,
    output logic [63:0]             exec_acc_o,
    output logic [7:0]              exec_writes_o,

    // ---------------------------------------------------------------- flags
    output logic [4:0]              o_fflags_pending_o,   // this macro, pre-retire
    output logic [4:0]              o_fflags_arch_o,      // {NV,DZ,OF,UF,NX}
    output logic                    o_commit_o,           // a commit took effect
    output logic [4:0]              o_commit_fflags_o,    // what that commit added
    output logic [15:0]             o_commit_ctr_o,
    output logic [15:0]             o_flush_ctr_o,
    output logic [15:0]             o_spurious_ctr_o,
    output logic [15:0]             o_inactive_flag_ctr_o,
    output logic                    o_macro_pending_o,
    output logic                    o_flag_trace_valid_o,
    output logic [7:0]              o_flag_trace_elem_o,
    output logic [4:0]              o_flag_trace_flags_o,
    output logic [31:0]             o_fpu_issues_o,
    output logic [7:0]              o_fpu_latency_o,
    output logic [7:0]              o_last_latency_o,

    // -------------------------------------------------------- VRF read slot
    output logic                    vrf_rd_valid_o,
    output logic [4:0]              vrf_rd_base_o,
    output logic [6:0]              vrf_rd_elem_o,
    output logic [2:0]              vrf_rd_sew_o,
    output logic [3:0]              vrf_rd_lmul_o,
    output logic [15:0]             vrf_rd_tag_o,
    input  logic                    vrf_rd_gnt_i,
    input  logic                    vrf_rd_rsp_valid_i,
    input  logic [15:0]             vrf_rd_rsp_tag_i,
    input  logic [63:0]             vrf_rd_rsp_data_i,

    // ------------------------------------------------------- VRF write slot
    output logic                    vrf_wr_valid_o,
    output logic [4:0]              vrf_wr_base_o,
    output logic [6:0]              vrf_wr_elem_o,
    output logic [2:0]              vrf_wr_sew_o,
    output logic [3:0]              vrf_wr_lmul_o,
    output logic [63:0]             vrf_wr_data_o,
    input  logic                    vrf_wr_gnt_i
);

  // ---------------------------------------------------------------- mutants
`ifdef MOSAIC_VEC_FP_MUTANT_INACTIVE_FLAG
  // NEGATIVE CONTROL (control 1): a masked-off element is still computed and
  // its flags are merged, so an inactive element pollutes the macro's flags.
  localparam bit MutInactiveFlag = 1'b1;
`else
  localparam bit MutInactiveFlag = 1'b0;
`endif
`ifdef MOSAIC_VEC_FP_MUTANT_EARLY_COMMIT
  // NEGATIVE CONTROL (control 2): the macro's flags become architectural when
  // the packet completes, not when it retires.
  localparam bit MutEarlyCommit = 1'b1;
`else
  localparam bit MutEarlyCommit = 1'b0;
`endif
`ifdef MOSAIC_VEC_FP_MUTANT_REDUCE_REASSOC
  // NEGATIVE CONTROL (control 3): an ordered reduction folds its elements in
  // descending order -- a reassociation the specification does not allow.
  localparam bit MutReduceReassoc = 1'b1;
`else
  localparam bit MutReduceReassoc = 1'b0;
`endif
`ifdef MOSAIC_VEC_FP_MUTANT_RM_IGNORE
  // NEGATIVE CONTROL (control 4): the rounding mode is ignored and every
  // operation rounds to nearest-even, so a tie is rounded the wrong way.
  localparam bit MutRmIgnore = 1'b1;
`else
  localparam bit MutRmIgnore = 1'b0;
`endif
`ifdef MOSAIC_VEC_FP_MUTANT_HALF_SRC_SINGLE
  // NEGATIVE CONTROL (Zvfhmin control 1): the widening half conversion reads a
  // single-precision source instead of a half, so f16 -> f32 is decoded as
  // f32 -> f64 and every half operand is misread.
  localparam bit MutHalfSrcSingle = 1'b1;
`else
  localparam bit MutHalfSrcSingle = 1'b0;
`endif
`ifdef MOSAIC_VEC_FP_MUTANT_HALF_NARROW_RNE
  // NEGATIVE CONTROL (Zvfhmin control 2): the narrowing half conversion ignores
  // the rounding mode and always rounds to nearest-even, so an RUP/RTZ/RDN/RMM
  // vfncvt.f.f.w at SEW=16 is answered with the nearest result.
  localparam bit MutHalfNarrowRne = 1'b1;
`else
  localparam bit MutHalfNarrowRne = 1'b0;
`endif
`ifdef MOSAIC_VEC_FP_MUTANT_HALF_ARITH_LEGAL
  // NEGATIVE CONTROL (Zvfhmin control 3): every SEW=16 floating-point operation
  // is accepted, not only the two Zvfhmin conversion forms, so half-precision
  // arithmetic the unit does not implement becomes legal.
  localparam bit MutHalfArithLegal = 1'b1;
`else
  localparam bit MutHalfArithLegal = 1'b0;
`endif
`ifdef MOSAIC_VEC_FP_MUTANT_FMA_THIRD_SRC
  // NEGATIVE CONTROL (FMA control 1): the fused third source's role is
  // swapped -- accumulate forms take vs2 as the addend and madd forms take the
  // old destination as the addend -- so every family-11 element computes
  // (a*b + wrong-c) with one genuine rounding. A pure `req_c_i`-tied-to-zero
  // replacement would not distinguish a datapath that ignores rs3 from one
  // that mis-selects it, so the mutant crosses the roles instead.
  localparam bit MutFmaThirdSrc = 1'b1;
`else
  localparam bit MutFmaThirdSrc = 1'b0;
`endif
`ifdef MOSAIC_VEC_FP_MUTANT_FMA_SIGN_PERM
  // NEGATIVE CONTROL (FMA control 2): the two accumulate-subtract forms
  // exchange their sign permutations -- vfmsac is answered as vfnmsub's
  // product/addend signs and vfnmsac as vfmsac's -- with the fused datapath
  // and operand roles otherwise correct.
  localparam bit MutFmaSignPerm = 1'b1;
`else
  localparam bit MutFmaSignPerm = 1'b0;
`endif
`ifdef MOSAIC_VEC_FP_MUTANT_MERGE_MASK_INV
  // NEGATIVE CONTROL (MISC control 1): vfmerge selects the inverted mask bit,
  // copying the scalar where v0 says vs2 and vice versa.
  localparam bit MutMergeMaskInv = 1'b1;
`else
  localparam bit MutMergeMaskInv = 1'b0;
`endif
`ifdef MOSAIC_VEC_FP_MUTANT_MOVE_BOX_DROP
  // NEGATIVE CONTROL (MISC control 2): vfmv.f.s publishes the element without
  // the destination scalar's NaN box (upper 32 bits zero at SEW=32), so the
  // Core's scalar destination receives a value the register-file rule itself
  // would read back as the canonical NaN.
  localparam bit MutMoveBoxDrop = 1'b1;
`else
  localparam bit MutMoveBoxDrop = 1'b0;
`endif
`ifdef MOSAIC_VEC_FP_MUTANT_REC7_RSQRT_SWAP
  // NEGATIVE CONTROL (estimate control 1): vfrec7.v is answered with
  // vfrsqrt7's datapath, so every reciprocal-estimate element carries the
  // wrong estimate table. The estimate phases' literal anchors and table
  // sweeps name the check this breaks.
  localparam bit MutRec7RsqrtSwap = 1'b1;
`else
  localparam bit MutRec7RsqrtSwap = 1'b0;
`endif
`ifdef MOSAIC_VEC_FP_MUTANT_WIDE_SUB_SWAP
  // NEGATIVE CONTROL (widening control 1): the widening subtract's operands
  // are inverted -- vfwsub and vfwsub.w answer vs1-vs2 instead of vs2-vs1 --
  // so every negative-exactness element flips sign. The widening-arithmetic
  // destination checks name the element this breaks.
  localparam bit MutWideSubSwap = 1'b1;
`else
  localparam bit MutWideSubSwap = 1'b0;
`endif
`ifdef MOSAIC_VEC_FP_MUTANT_ROD_RTZ
  // NEGATIVE CONTROL (narrowing control 1): vfncvt.rod.f.f.w answers plain
  // round-toward-zero, dropping the odd bit that makes the result exactly
  // representable-in-the-destination's-neighborhood. Every inexact element
  // whose truncated significand is even is answered differently; the
  // conversion sweep names the check this breaks.
  localparam bit MutRodRtz = 1'b1;
`else
  localparam bit MutRodRtz = 1'b0;
`endif

  // ------------------------------------------------------------- families
  localparam logic [4:0] F_ELEM      = 5'd0;
  localparam logic [4:0] F_MINMAX    = 5'd1;
  localparam logic [4:0] F_SGNJ      = 5'd2;
  localparam logic [4:0] F_CMP       = 5'd3;
  localparam logic [4:0] F_CVT       = 5'd4;
  localparam logic [4:0] F_WIDE      = 5'd5;
  localparam logic [4:0] F_NARROW    = 5'd6;
  localparam logic [4:0] F_REDSUM    = 5'd7;
  localparam logic [4:0] F_REDMINMAX = 5'd8;
  localparam logic [4:0] F_REDWIDE   = 5'd9;
  localparam logic [4:0] F_SQRT      = 5'd10;
  localparam logic [4:0] F_FMA       = 5'd11;
  localparam logic [4:0] F_WIDEFMA   = 5'd12;
  localparam logic [4:0] F_MISC      = 5'd13;
  localparam logic [4:0] F_WIDEARITH = 5'd14;

  localparam logic [1:0] FORM_VV = 2'd0;
  localparam logic [1:0] FORM_VF = 2'd1;

  // ------------------------------------------------------------- VRF tags
  localparam logic [15:0] TAG_ACC  = 16'h1000;
  localparam logic [15:0] TAG_VS2  = 16'h2000;
  localparam logic [15:0] TAG_VS1  = 16'h3000;
  localparam logic [15:0] TAG_MASK = 16'h4000;
  localparam logic [15:0] TAG_DST  = 16'h5000;
  localparam logic [15:0] TAG_VD   = 16'h6000;

  // --------------------------------------------------------------- states
  localparam logic [4:0] S_IDLE  = 5'd0;
  localparam logic [4:0] S_SETUP = 5'd1;
  localparam logic [4:0] S_ACCRD = 5'd2;
  localparam logic [4:0] S_ACCW  = 5'd3;
  localparam logic [4:0] S_ELEM  = 5'd4;
  localparam logic [4:0] S_MASKR = 5'd5;
  localparam logic [4:0] S_MASKW = 5'd6;
  localparam logic [4:0] S_PLAN  = 5'd7;
  localparam logic [4:0] S_VS2R  = 5'd8;
  localparam logic [4:0] S_VS2W  = 5'd9;
  localparam logic [4:0] S_VS1R  = 5'd10;
  localparam logic [4:0] S_VS1W  = 5'd11;
  localparam logic [4:0] S_VDR   = 5'd23;
  localparam logic [4:0] S_VDW   = 5'd24;
  localparam logic [4:0] S_RAW   = 5'd25;
  localparam logic [4:0] S_FPU   = 5'd12;
  localparam logic [4:0] S_FPUW  = 5'd13;
  localparam logic [4:0] S_DSTR  = 5'd14;
  localparam logic [4:0] S_DSTW  = 5'd15;
  localparam logic [4:0] S_DSTX  = 5'd16;
  localparam logic [4:0] S_WR    = 5'd17;
  localparam logic [4:0] S_MWR   = 5'd18;
  localparam logic [4:0] S_RWR   = 5'd19;
  localparam logic [4:0] S_NEXT  = 5'd20;
  localparam logic [4:0] S_FINAL = 5'd21;
  localparam logic [4:0] S_DONE  = 5'd22;

  // ---------------------------------------------------------- configuration
  // Decoded from the I-052 snapshot at the ratified positions, and declared
  // here because the operation plan below reads them.
  localparam int unsigned VFP_VLEN_LOG2 = $clog2(VLEN);

  logic [2:0]        sew_l;
  logic signed [3:0] lmul;
  logic              vta;
  logic              vma;
  logic              sew64;
  logic              sew32;
  logic              sew16;

  always_comb begin
    // cfg_vtype_i[5:3] is the RVV 1.0 vsew field (0..3); the width exponent is
    // log2(SEW) = vsew + 3, so sew64/sew32 below still name e64/e32.
    sew_l = cfg_vtype_i[5:3] + 3'd3;
    case (cfg_vtype_i[2:0])
      3'd0:    lmul = 4'sd0;
      3'd1:    lmul = 4'sd1;
      3'd2:    lmul = 4'sd2;
      3'd3:    lmul = 4'sd3;
      3'd5:    lmul = -4'sd3;
      3'd6:    lmul = -4'sd2;
      3'd7:    lmul = -4'sd1;
      default: lmul = 4'sd0;
    endcase
    vta   = cfg_vtype_i[6];
    vma   = cfg_vtype_i[7];
    sew64 = (sew_l == 3'd6);
    sew32 = (sew_l == 3'd5);
    sew16 = (sew_l == 3'd4);
  end

  // ------------------------------------------------------------- the plan
  typedef struct packed {
    logic       swap;      // FPU operand order (a = the vs2 element)
    logic       invert;    // vmfne: invert the comparison result
    logic [5:0] fop;       // mosaic_pkg::fp_op_e (six bits since I-093)
    logic       fmt;       // fp format operand for the FPU
    logic       iw;        // conversion: 1 = 64-bit integer side
    logic       is;        // conversion: 1 = signed integer side
    logic [2:0] rm;        // rounding mode (instruction's, or fixed for rtz)
    logic [1:0] nsub;      // FPU sub-operations per element (1 = the usual one;
                           // 2 = REDWIDE's promote-then-add and WIDEARITH .w;
                           // 3 = WIDEFMA / WIDEARITH widen-widen-operate)
    logic       third;     // a third source (numeric req_c_i) is consumed
    logic       third_wide; // ... and it is the old destination at 2*SEW
    logic       wide_a;    // sub-op: promote the vs1/scalar source to 2*SEW
    logic       wide_b;    // sub-op: promote the vs2 source to 2*SEW
    logic       wide_b_src;// the vs2 source is already 2*SEW (.w forms)
    logic       no_fpu;    // raw data motion: no FPU request at all
    logic       sel_scalar;// vfmerge: the mask bit *selects* scalar vs vs2
    logic       acc_out;   // vfmv.f.s: the element lands on exec_acc_o
  } fp_plan_t;

  // The family's operation-table size; an op id at or above it is illegal.
  function automatic logic [4:0] fp_op_count(input logic [4:0] f);
    begin
      case (f)
        F_ELEM:      fp_op_count = 5'd6;
        F_MINMAX:    fp_op_count = 5'd2;
        F_SGNJ:      fp_op_count = 5'd3;
        F_CMP:       fp_op_count = 5'd6;
        F_CVT:       fp_op_count = 5'd6;
        F_WIDE:      fp_op_count = 5'd7;
        F_NARROW:    fp_op_count = 5'd8;
        F_REDSUM:    fp_op_count = 5'd2;
        F_REDMINMAX: fp_op_count = 5'd2;
        F_REDWIDE:   fp_op_count = 5'd2;
        F_SQRT:      fp_op_count = 5'd1;
        F_FMA:       fp_op_count = 5'd8;
        F_WIDEFMA:   fp_op_count = 5'd4;
        F_MISC:      fp_op_count = 5'd9;
        F_WIDEARITH: fp_op_count = 5'd5;
        default:     fp_op_count = 5'd0;
      endcase
    end
  endfunction

  // The operation -> FPU mapping, written from the V specification's operation
  // table. `swap` is set where the RISC-V operand order is the reverse of the
  // FPU's (a, b): vfsub is vs2 - vs1 and vfdiv is vs2 / vs1, while vfrsub and
  // vfrdiv put the scalar first; vfsgnj* take the magnitude from vs2.
  function automatic fp_plan_t fp_plan(input logic [4:0] fam, input logic [3:0] op,
                                       input logic is64, input logic is16,
                                       input logic [2:0] rm_instr);
    fp_plan_t p;
    begin
      p.swap     = 1'b0;
      p.invert   = 1'b0;
      p.fop      = mosaic_pkg::FP_ADD;
      // The FPU's `req_fmt_i` is 1 for single and 0 for double, so the format
      // follows the element width: SEW=32 is single, SEW=64 is double.
      p.fmt      = sew32;
      p.iw       = is64;
      p.is       = 1'b0;
      p.rm       = rm_instr;
      p.nsub     = 2'd1;
      p.third      = 1'b0;
      p.third_wide = 1'b0;
      p.wide_a   = 1'b0;
      p.wide_b   = 1'b0;
      p.wide_b_src = 1'b0;
      p.no_fpu   = 1'b0;
      p.sel_scalar = 1'b0;
      p.acc_out  = 1'b0;
      case (fam)
        F_ELEM: begin
          case (op)
            4'd0: p.fop = mosaic_pkg::FP_ADD;
            4'd1: begin p.fop = mosaic_pkg::FP_SUB; p.swap = 1'b1; end
            4'd2: p.fop = mosaic_pkg::FP_SUB;                       // vfrsub
            4'd3: p.fop = mosaic_pkg::FP_MUL;
            4'd4: begin p.fop = mosaic_pkg::FP_DIV; p.swap = 1'b1; end
            default: p.fop = mosaic_pkg::FP_DIV;                    // vfrdiv
          endcase
        end
        F_MINMAX: begin
          p.fop = (op == 4'd0) ? mosaic_pkg::FP_MIN : mosaic_pkg::FP_MAX;
        end
        F_SGNJ: begin
          case (op)
            4'd0: p.fop = mosaic_pkg::FP_SGNJ;
            4'd1: p.fop = mosaic_pkg::FP_SGNJN;
            default: p.fop = mosaic_pkg::FP_SGNJX;
          endcase
          p.swap = 1'b1;
        end
        F_CMP: begin
          case (op)
            4'd0: p.fop = mosaic_pkg::FP_CMP_EQ;
            4'd1: begin p.fop = mosaic_pkg::FP_CMP_EQ; p.invert = 1'b1; end
            4'd2: begin p.fop = mosaic_pkg::FP_CMP_LT; p.swap = 1'b1; end
            4'd3: begin p.fop = mosaic_pkg::FP_CMP_LE; p.swap = 1'b1; end
            4'd4: p.fop = mosaic_pkg::FP_CMP_LT;                    // vmfgt
            default: p.fop = mosaic_pkg::FP_CMP_LE;                 // vmfge
          endcase
        end
        F_CVT: begin
          case (op)
            4'd0: begin p.fop = mosaic_pkg::FP_CVT_FI; p.iw = is64; p.is = 1'b0; end
            4'd1: begin p.fop = mosaic_pkg::FP_CVT_FI; p.iw = is64; p.is = 1'b1; end
            4'd2: begin p.fop = mosaic_pkg::FP_CVT_IF; p.iw = is64; p.is = 1'b0; end
            4'd3: begin p.fop = mosaic_pkg::FP_CVT_IF; p.iw = is64; p.is = 1'b1; end
            // vfcvt.rtz.xu.f.v / vfcvt.rtz.x.f.v: the same conversions with a
            // fixed rounding mode, selected by the operation id (a vector FP
            // instruction has no rm field of its own).
            4'd4: begin p.fop = mosaic_pkg::FP_CVT_FI; p.iw = is64; p.is = 1'b0;
                        p.rm = 3'b001; end
            default: begin p.fop = mosaic_pkg::FP_CVT_FI; p.iw = is64; p.is = 1'b1;
                        p.rm = 3'b001; end
          endcase
        end
        F_WIDE: begin
          p.fmt = 1'b1;              // the source element is single precision
          case (op)
            4'd0: begin p.fop = mosaic_pkg::FP_CVT_FI; p.iw = 1'b1; p.is = 1'b0; end
            4'd1: begin p.fop = mosaic_pkg::FP_CVT_FI; p.iw = 1'b1; p.is = 1'b1; end
            4'd2: begin p.fop = mosaic_pkg::FP_CVT_IF; p.fmt = 1'b0;
                        p.iw = 1'b0; p.is = 1'b0; end
            4'd3: begin p.fop = mosaic_pkg::FP_CVT_IF; p.fmt = 1'b0;
                        p.iw = 1'b0; p.is = 1'b1; end
            4'd4: begin
              // vfwcvt.f.f.v. At SEW=32 the source is single and this is the
              // exact f32 -> f64 promotion; at SEW=16 (Zvfhmin) the source is
              // half and it is the exact f16 -> f32 promotion. The datapath is
              // the FPU's existing half unpack/round path, not a second one.
              if (is16 && !MutHalfSrcSingle) begin
                p.fop = mosaic_pkg::FP_CVT_S_H;
              end else begin
                p.fop = mosaic_pkg::FP_CVT_SF;
              end
              p.fmt = 1'b0;
            end
            // vfwcvt.rtz.xu.f.v / vfwcvt.rtz.x.f.v: fixed-rounding widening.
            4'd5: begin p.fop = mosaic_pkg::FP_CVT_FI; p.iw = 1'b1; p.is = 1'b0;
                        p.rm = 3'b001; end
            default: begin p.fop = mosaic_pkg::FP_CVT_FI; p.iw = 1'b1; p.is = 1'b1;
                        p.rm = 3'b001; end
          endcase
        end
        F_NARROW: begin
          p.fmt = 1'b0;              // the source element is double precision
          case (op)
            4'd0: begin p.fop = mosaic_pkg::FP_CVT_FI; p.iw = 1'b0; p.is = 1'b0; end
            4'd1: begin p.fop = mosaic_pkg::FP_CVT_FI; p.iw = 1'b0; p.is = 1'b1; end
            4'd2: begin p.fop = mosaic_pkg::FP_CVT_IF; p.fmt = 1'b1;
                        p.iw = 1'b1; p.is = 1'b0; end
            4'd3: begin p.fop = mosaic_pkg::FP_CVT_IF; p.fmt = 1'b1;
                        p.iw = 1'b1; p.is = 1'b1; end
            4'd4: begin
              // vfncvt.f.f.w. At SEW=32 the source is double and this is the
              // rounding f64 -> f32 narrowing; at SEW=16 (Zvfhmin) the source
              // is single and it is the rounding f32 -> f16 narrowing. Both go
              // through the FPU's one-round conversion path; the half case is
              // FP_CVT_H_S, whose half rounder already exists (I-093).
              if (is16) begin
                p.fop = mosaic_pkg::FP_CVT_H_S;
                if (MutHalfNarrowRne) begin
                  p.rm = 3'b000;      // MUTANT: nearest-even regardless of rm
                end
              end else begin
                p.fop = mosaic_pkg::FP_CVT_FS;
              end
              p.fmt = 1'b1;
            end
            4'd5: begin p.fop = mosaic_pkg::FP_CVT_FI; p.iw = 1'b0; p.is = 1'b0;
                        p.rm = 3'b001; end   // vfncvt.rtz.xu
            4'd6: begin p.fop = mosaic_pkg::FP_CVT_FI; p.iw = 1'b0; p.is = 1'b1;
                        p.rm = 3'b001; end   // vfncvt.rtz.x
            default: begin
              // op 7: vfncvt.rod.f.f.w. SEW=32 only (the SEW=16 case is not in
              // Zvfhmin and is refused by the legality block), so the source is
              // f64 and the destination f32: the round-to-odd helper's D -> S
              // form, whose rounding is fixed regardless of rm.
              p.fop = MutRodRtz ? mosaic_pkg::FP_CVT_FS
                                : mosaic_pkg::FP_CVT_F_F_ROD;
              if (MutRodRtz) begin
                p.rm = 3'b001;      // MUTANT: plain round-toward-zero
              end
              p.fmt = 1'b1;
            end
          endcase
        end
        F_REDSUM: begin
          p.fop = mosaic_pkg::FP_ADD;    // ordered and unordered, both serial
        end
        F_REDMINMAX: begin
          p.fop = (op == 4'd0) ? mosaic_pkg::FP_MIN : mosaic_pkg::FP_MAX;
        end
        F_SQRT: begin
          // vfsqrt.v: the scalar fsqrt datapath, one rounding, instruction rm.
          p.fop = mosaic_pkg::FP_SQRT;
        end
        F_FMA: begin
          // Same-width fused multiply-add. Ops 0..3 are the accumulate forms
          // (the old destination element is the *addend*: numeric req_c_i);
          // ops 4..7 the madd forms (the old destination element is the
          // multiplicand and vs2 is the addend). The sign table is the ISA's
          // (neg_p, neg_c): fmadd (0,0), fmsub (0,1), fnmadd (1,1), fnmsub
          // (1,0) -- op[1:0] selects it for both form groups.
          p.third = 1'b1;
          case (op[1:0])
            2'd0: p.fop = mosaic_pkg::FP_MADD;
            2'd1: p.fop = mosaic_pkg::FP_NMADD;
            2'd2: p.fop = MutFmaSignPerm ? mosaic_pkg::FP_NMSUB
                                         : mosaic_pkg::FP_MSUB;
            default: p.fop = MutFmaSignPerm ? mosaic_pkg::FP_MSUB
                                            : mosaic_pkg::FP_NMSUB;
          endcase
        end
        F_WIDEFMA: begin
          // Widening accumulate forms: both multiplicands are promoted
          // exactly (single -> double) before the fused datapath consumes
          // them with the 2*SEW old destination, so the product is never
          // rounded on its way into the single-rounding add.
          p.third      = 1'b1;
          p.third_wide = 1'b1;
          p.wide_a    = 1'b1;
          p.wide_b    = 1'b1;
          p.nsub      = 2'd3;
          p.fmt       = 1'b0;              // the fused operation is double
          case (op[1:0])
            2'd0: p.fop = mosaic_pkg::FP_MADD;
            2'd1: p.fop = mosaic_pkg::FP_NMADD;
            2'd2: p.fop = mosaic_pkg::FP_MSUB;
            default: p.fop = mosaic_pkg::FP_NMSUB;
          endcase
        end
        F_MISC: begin
          case (op)
            4'd0: p.fop = mosaic_pkg::FP_CLASS;   // vfclass.v: no flags
            4'd1: begin                           // vfmerge.vfm: mask selects
              p.no_fpu     = 1'b1;
              p.sel_scalar = 1'b1;
            end
            4'd2: p.no_fpu = 1'b1;                // vfmv.v.f: raw scalar splat
            4'd3: p.no_fpu = 1'b1;                // vfmv.s.f: element 0 only
            4'd4: begin                           // vfmv.f.s: scalar extract
              p.no_fpu  = 1'b1;
              p.acc_out = 1'b1;
            end
            4'd5: p.fop = MutRec7RsqrtSwap ? mosaic_pkg::FP_RSQRT7
                                           : mosaic_pkg::FP_REC7;
            4'd6: p.fop = mosaic_pkg::FP_RSQRT7;
            4'd7, 4'd8: p.no_fpu = 1'b1;          // FP slide-1: raw data motion
            default: ;
          endcase
        end
        F_WIDEARITH: begin
          // Widening add/sub/mul: 2*SEW = SEW op SEW (ops 0..2) or
          // 2*SEW = 2*SEW op SEW (ops 3/4, the .w forms: vs2 is already wide).
          // The narrow sources are promoted exactly; the wide operation is
          // one FPU operation, so nothing is rounded twice.
          p.fmt     = 1'b0;                // the wide operation is double
          p.wide_a  = 1'b1;
          p.wide_b  = (op <= 4'd2);
          p.wide_b_src = (op >= 4'd3);
          p.nsub    = (op <= 4'd2) ? 2'd3 : 2'd2;
          case (op)
            4'd0: p.fop = mosaic_pkg::FP_ADD;
            4'd1: p.fop = mosaic_pkg::FP_SUB;
            4'd2: p.fop = mosaic_pkg::FP_MUL;
            4'd3: p.fop = mosaic_pkg::FP_ADD;
            default: p.fop = mosaic_pkg::FP_SUB;
          endcase
        end
        default: begin                   // F_REDWIDE: promote, then add
          p.fop = mosaic_pkg::FP_CVT_SF;
          p.fmt = 1'b0;
          p.nsub = 2'd2;
        end
      endcase
      fp_plan = p;
    end
  endfunction

  function automatic logic [63:0] wmask(input int w);
    begin
      if (w >= 64) begin
        wmask = 64'hFFFF_FFFF_FFFF_FFFF;
      end else begin
        wmask = (64'd1 << w) - 64'd1;
      end
    end
  endfunction

  // ------------------------------------------------------------- engine state
  logic [4:0]        state_q;
  logic [4:0]        op_f_q;
  logic [3:0]        op_op_q;
  logic [1:0]        op_form_q;
  logic [4:0]        op_vd_q;
  logic [4:0]        op_vs1_q;
  logic [4:0]        op_vs2_q;
  logic [63:0]       op_scalar_q;
  logic              masken_q;
  logic [2:0]        sew_l_q;
  logic signed [3:0] lmul_q;
  logic              vta_q;
  logic              vma_q;
  logic [7:0]        vl_q;
  logic [6:0]        vstart_q;
  logic [2:0]        rm_eff_q;
  logic              wv_single_q;
  logic [7:0]        wv_elem_q;
  logic              packet_q;

  logic [7:0]        dst_n_q;
  logic [7:0]        cur_q;
  logic [7:0]        rcount_q;
  logic              mbit_q;
  logic              active_q;
  logic [1:0]        sub_q;
  logic [4:0]        sub_flags_q;

  logic [63:0]       a_q;
  logic [63:0]       b_q;
  logic [63:0]       c_q;         // the old-destination element (third source)
  logic [63:0]       a_wide_q;    // the exactly promoted vs1/scalar element
  logic [63:0]       b_wide_q;    // the exactly promoted vs2 element
  logic [63:0]       acc_q;
  logic [63:0]       result_q;
  logic [7:0]        byte_new_q;
  logic [63:0]       fpu_data_q;
  logic [7:0]        dbyte_q;

  logic [7:0]        elems_r;
  logic [7:0]        writes_r;
  logic              done_r;
  logic              illegal_r;

  logic [4:0]        pending_q;
  logic [4:0]        arch_q;
  logic              macro_pending_q;
  logic              ftrace_v_r;
  logic [7:0]        ftrace_elem_r;
  logic [4:0]        ftrace_flags_r;
  logic              commit_pulse_r;
  logic [4:0]        commit_flags_r;
  logic [15:0]       commit_ctr_r;
  logic [15:0]       flush_ctr_r;
  logic [15:0]       spurious_ctr_r;
  logic [15:0]       inact_flag_ctr_r;
  logic [31:0]       fpu_issues_r;
  logic [7:0]        last_lat_r;

  // -------------------------------------------------------- derived classes
  logic [2:0]        plan_rm;
  fp_plan_t          plan_c;
  logic is_red_c;
  logic is_redwide_c;
  logic dst_mask_c;
  logic unary_c;
  logic binary_c;
  logic new_fam_c;
  logic fma_acc_c;
  logic misc_move_out_c;
  logic misc_slide_c, misc_slide_scalar_c;
  logic [4:0] slide_group_regs_c;
  logic [5:0] slide_vd_end_c, slide_vs2_end_c;
  logic [1:0] nsub_c;
  logic need_vs1_c;
  logic need_vd_c;
  logic [3:0] op_count_c;
  logic legal_c;

  always_comb begin
    plan_rm = rm_eff_q;
    if (MutRmIgnore) begin
      plan_rm = 3'b000;                     // MUTANT: always round to nearest-even
    end
    plan_c = fp_plan(op_f_q, op_op_q, (sew_l_q == 3'd6), (sew_l_q == 3'd4), plan_rm);
  end

  always_comb begin
    is_red_c     = (op_f_q == F_REDSUM) || (op_f_q == F_REDMINMAX) ||
                   (op_f_q == F_REDWIDE);
    is_redwide_c = (op_f_q == F_REDWIDE);
    dst_mask_c   = (op_f_q == F_CMP);
    unary_c      = (op_f_q == F_CVT) || (op_f_q == F_WIDE) || (op_f_q == F_NARROW);
    binary_c     = (op_f_q == F_ELEM) || (op_f_q == F_MINMAX) ||
                   (op_f_q == F_SGNJ) || (op_f_q == F_CMP);
    new_fam_c    = (op_f_q >= F_SQRT);
    // Family 11 ops 0..3 are the accumulate forms (old vd is the addend);
    // ops 4..7 the madd forms (old vd is the multiplicand).
    fma_acc_c    = (op_f_q == F_FMA) && !op_op_q[2];
    misc_move_out_c = (op_f_q == F_MISC) && plan_c.acc_out;
    misc_slide_c = (op_f_q == F_MISC) && ((op_op_q == 4'd7) || (op_op_q == 4'd8));
    misc_slide_scalar_c = misc_slide_c &&
        ((op_op_q == 4'd7) ? (cur_q == 8'd0) : (cur_q + 8'd1 == vl_q));
`ifdef MOSAIC_VEC_FP_MUTANT_SLIDE_SCALAR_AT_VSTART
    if (misc_slide_c && op_op_q == 4'd7)
      misc_slide_scalar_c = cur_q == {1'b0, vstart_q};
`endif
    slide_group_regs_c = (lmul > 0) ? (5'd1 << 3'(lmul)) : 5'd1;
    slide_vd_end_c = {1'b0, op_vd_q} + {1'b0, slide_group_regs_c};
    slide_vs2_end_c = {1'b0, op_vs2_q} + {1'b0, slide_group_regs_c};
    nsub_c       = plan_c.nsub;
    need_vs1_c   = (binary_c || plan_c.third || plan_c.wide_a) &&
                   (op_form_q == FORM_VV);
    need_vd_c    = plan_c.third;
    op_count_c   = fp_op_count(op_f_q)[3:0];
  end

  always_comb begin
    legal_c = 1'b1;
    if (op_f_q >= 5'(NFAM)) begin
      legal_c = 1'b0;
    end else if (!caps_i[op_f_q[3:0]]) begin
      legal_c = 1'b0;
    end else if (op_op_q >= 4'(op_count_c)) begin
      legal_c = 1'b0;
    end else if (!(sew16 || sew32 || sew64)) begin
      legal_c = 1'b0;
    end else if ((1 << sew_l) > ELEN) begin
      legal_c = 1'b0;
    end else if (sew16) begin
      // Zvfhmin: at SEW=16 only the two half <-> single conversion forms are
      // defined -- vfwcvt.f.f.v (F_WIDE op 4) and vfncvt.f.f.w (F_NARROW op 4).
      // Half-precision *arithmetic* (vfadd.h, vfmul.h, ...) and every other
      // conversion stay illegal, so this does not widen the F/D datapath into a
      // general half unit. The effective width is 2*SEW (32) and the effective
      // LMUL is 2*LMUL, exactly as at SEW=32; the VRF addresses at most eight
      // registers, so LMUL>4 is refused.
      if (!MutHalfArithLegal &&
          !(((op_f_q == F_WIDE) || (op_f_q == F_NARROW)) && (op_op_q == 4'd4))) begin
        legal_c = 1'b0;
      end else if (lmul > 4'sd2) begin
        legal_c = 1'b0;
      end
    end else if ((op_f_q == F_WIDE) || (op_f_q == F_NARROW) ||
                 (op_f_q == F_REDWIDE) || (op_f_q == F_WIDEFMA) ||
                 (op_f_q == F_WIDEARITH)) begin
      // The effective element width is 2*SEW and the effective LMUL is 2*LMUL.
      // Every widening family is SEW=32 only: 2*SEW = 64 = ELEN, and half
      // arithmetic stays illegal without Zvfh.
      if (!sew32) begin
        legal_c = 1'b0;
      end else if (lmul > 4'sd2) begin
        legal_c = 1'b0;
      end
    end else if (new_fam_c) begin
      // Families 10/11/13 (SQRT/FMA/MISC) are S/D only; the SEW=16 refusal
      // above already covers them. Their forms are VV/VF only.
      if (op_form_q > FORM_VF) begin
        legal_c = 1'b0;
      end else if (op_f_q == F_MISC) begin
        case (op_op_q)
          // vfmerge.vfm is encoded vm=0; vfmv.v.f is its vm=1 twin.
          4'd1:    legal_c = masken_q;
          // vfmv.v.f / vfmv.s.f / vfmv.f.s: the masked encodings are reserved,
          // and the two splat forms must carry vs2 = v0.
          4'd2, 4'd3: legal_c = !masken_q && (op_vs2_q == 5'd0);
          4'd4:    legal_c = !masken_q;
          4'd7, 4'd8: begin
            // FP slides use a scalar f register and aligned SEW/LMUL groups.
            // Slide-up forbids source overlap; ascending slide-down may be
            // in place because each source is read before it is overwritten.
            legal_c = (op_form_q == FORM_VF) &&
                ((op_vd_q & (slide_group_regs_c - 5'd1)) == 0) &&
                ((op_vs2_q & (slide_group_regs_c - 5'd1)) == 0) &&
                (slide_vd_end_c <= 6'd32) && (slide_vs2_end_c <= 6'd32);
            if (op_op_q == 4'd7 && {1'b0, op_vd_q} < slide_vs2_end_c &&
                {1'b0, op_vs2_q} < slide_vd_end_c)
              legal_c = 1'b0;
          end
          default: legal_c = 1'b1;
        endcase
      end
    end
  end

  logic [2:0]        src_sew_l;
  logic signed [3:0] src_lmul;
  logic [2:0]        dst_sew_l;
  logic signed [3:0] dst_lmul;
  logic [2:0]        vs2_sew_l;
  logic signed [3:0] vs2_lmul_l;
  logic [2:0]        vd_sew_l;
  logic signed [3:0] vd_lmul_l;
  logic [2:0]        acc_sew_l;
  logic signed [3:0] acc_lmul;

  always_comb begin
    src_sew_l = sew_l_q;
    src_lmul  = lmul_q;
    dst_sew_l = sew_l_q;
    dst_lmul  = lmul_q;
    if (op_f_q == F_NARROW) begin
      src_sew_l = sew_l_q + 3'd1;
      src_lmul  = lmul_q + 4'sd1;
    end
    if ((op_f_q == F_WIDE) || (op_f_q == F_REDWIDE) ||
        (op_f_q == F_WIDEFMA) || (op_f_q == F_WIDEARITH)) begin
      dst_sew_l = sew_l_q + 3'd1;
      dst_lmul  = lmul_q + 4'sd1;
    end
    // The vs2 source width is the destination width for the two families that
    // read a wide vs2 (narrowing, and the WIDEARITH .w forms); everything else
    // -- including the widening families' narrow multiplicands -- reads vs2 at
    // the configured SEW. The vs1 source is always at the configured SEW, and
    // the old-destination element of a widening accumulate is read at the
    // destination width.
    if (op_f_q == F_NARROW) begin
      vs2_sew_l  = src_sew_l;
      vs2_lmul_l = src_lmul;
    end else if (plan_c.wide_b_src) begin
      vs2_sew_l  = dst_sew_l;
      vs2_lmul_l = dst_lmul;
    end else begin
      vs2_sew_l  = sew_l_q;
      vs2_lmul_l = lmul_q;
    end
    if (plan_c.third_wide) begin
      vd_sew_l  = dst_sew_l;
      vd_lmul_l = dst_lmul;
    end else begin
      vd_sew_l  = sew_l_q;
      vd_lmul_l = lmul_q;
    end
    if (op_f_q == F_REDWIDE) begin
      acc_sew_l = sew_l_q + 3'd1;
      acc_lmul  = lmul_q + 4'sd1;
    end else begin
      acc_sew_l = sew_l_q;
      acc_lmul  = lmul_q;
    end
    if ((op_f_q == F_MISC) && ((op_op_q == 4'd3) || (op_op_q == 4'd4))) begin
      // Scalar moves name one physical vector register, not an LMUL group.
      // The VRF's address mapper must therefore retain vd/vs2 exactly.
      src_lmul = 4'sd0;
      dst_lmul = 4'sd0;
      vs2_lmul_l = 4'sd0;
      vd_lmul_l = 4'sd0;
    end
  end

  logic [63:0] ones_c;
  always_comb begin
    if (dst_mask_c) begin
      ones_c = 64'd1;
    end else begin
      ones_c = wmask(1 << dst_sew_l);
    end
  end

  // --------------------------------------------------------- FPU operands
  // Old families: op_a/op_b as before. New families select their operands per
  // sub-operation below; `fpu_c_c` is the fused third source and is zero for
  // every operation that does not consume one.
  logic [63:0] op_a_c, op_b_c, fpu_a_c, fpu_b_c, fpu_c_c;
  logic [5:0]  fpu_op_c;
  logic        fpu_fmt_c;
  always_comb begin
    logic [63:0] vec_a;
    vec_a = (op_form_q == FORM_VV) ? a_q : op_scalar_q;
    if (unary_c) begin
      op_a_c = b_q;
      op_b_c = 64'd0;
    end else if (is_redwide_c) begin
      if (sub_q == 2'd0) begin
        op_a_c = b_q;                       // promote the SEW-wide element
        op_b_c = 64'd0;
      end else begin
        op_a_c = acc_q;                     // add it to the wide accumulator
        op_b_c = fpu_data_q;
      end
    end else if (is_red_c) begin
      op_a_c = acc_q;
      op_b_c = b_q;
    end else begin
      op_a_c = vec_a;
      op_b_c = b_q;
    end
    if (binary_c && plan_c.swap) begin
      fpu_a_c = op_b_c;
      fpu_b_c = op_a_c;
    end else begin
      fpu_a_c = op_a_c;
      fpu_b_c = op_b_c;
    end
    fpu_c_c  = 64'd0;
    fpu_op_c = plan_c.fop;
    fpu_fmt_c = plan_c.fmt;
    // REDWIDE's second sub-operation is the wide accumulator add.
    if (is_redwide_c && (sub_q == 2'd1)) begin
      fpu_op_c = mosaic_pkg::FP_ADD;
      fpu_fmt_c = 1'b0;
    end
    if (new_fam_c) begin
      fpu_fmt_c = plan_c.fmt;
      case (op_f_q)
        // The unary operations (vfsqrt, vfclass, vfrec7, vfrsqrt7) and every
        // raw-data-motion op take the vs2 element as their only operand.
        F_SQRT, F_MISC: begin
          fpu_a_c = b_q;
          fpu_b_c = 64'd0;
        end
        F_FMA: begin
          // a = multiplicand 1 (vs1 element or the boxed scalar), b =
          // multiplicand 2, c = addend: accumulate forms multiply vs1*vs2 and
          // add the old destination; madd forms multiply vs1*vd_old and add
          // vs2. The roles do not share a third-source selection.
          fpu_a_c = (op_form_q == FORM_VV) ? a_q : op_scalar_q;
          fpu_b_c = fma_acc_c ? b_q : c_q;
          fpu_c_c = MutFmaThirdSrc ? (fma_acc_c ? b_q : c_q)
                                   : (fma_acc_c ? c_q : b_q);
        end
        F_WIDEFMA: begin
          case (sub_q)
            2'd0: begin                       // exact promotion of a
              fpu_op_c = mosaic_pkg::FP_CVT_SF;
              fpu_a_c  = vec_a;
              fpu_b_c  = 64'd0;
            end
            2'd1: begin                       // exact promotion of b
              fpu_op_c = mosaic_pkg::FP_CVT_SF;
              fpu_a_c  = b_q;
              fpu_b_c  = 64'd0;
            end
            default: begin                    // one rounding: a*b + old vd
              fpu_a_c = a_wide_q;
              fpu_b_c = b_wide_q;
              fpu_c_c = c_q;
            end
          endcase
        end
        default: begin                        // F_WIDEARITH
          if (plan_c.wide_b) begin
            case (sub_q)
              2'd0: begin                     // exact promotion of a
                fpu_op_c = mosaic_pkg::FP_CVT_SF;
                fpu_a_c  = vec_a;
                fpu_b_c  = 64'd0;
              end
              2'd1: begin                     // exact promotion of b
                fpu_op_c = mosaic_pkg::FP_CVT_SF;
                fpu_a_c  = b_q;
                fpu_b_c  = 64'd0;
              end
              default: begin                  // the wide operation
                // vfwsub computes vs2 - vs1: the subtract's minuend is the
                // promoted vs2 element, not the scalar side.
                fpu_a_c = ((op_op_q == 4'd1) != MutWideSubSwap) ? b_wide_q
                                                                : a_wide_q;
                fpu_b_c = ((op_op_q == 4'd1) != MutWideSubSwap) ? a_wide_q
                                                                : b_wide_q;
              end
            endcase
          end else begin
            case (sub_q)
              2'd0: begin                     // exact promotion of the narrow a
                fpu_op_c = mosaic_pkg::FP_CVT_SF;
                fpu_a_c  = vec_a;
                fpu_b_c  = 64'd0;
              end
              default: begin                  // wide vs2 op promoted a
                fpu_a_c = ((op_op_q == 4'd4) && MutWideSubSwap) ? a_wide_q : b_q;
                fpu_b_c = ((op_op_q == 4'd4) && MutWideSubSwap) ? b_q : a_wide_q;
              end
            endcase
          end
        end
      endcase
    end
  end

  logic        fpu_req_c;
  logic        fpu_rsp_v;
  logic        fpu_rsp_ready;
  logic [63:0] fpu_rsp_data;
  logic [4:0]  fpu_rsp_flags;
  logic [7:0]  fpu_latency;
  logic        fpu_req_ready;

  assign fpu_req_c      = (state_q == S_FPU);
  assign fpu_rsp_ready  = 1'b1;

/* verilator lint_off PINCONNECTEMPTY */
  mosaic_fpu u_fpu (
      .clk_i           (clk_i),
      .rst_i           (rst_i),
      .req_valid_i     (fpu_req_c),
      .req_ready_o     (fpu_req_ready),
      .req_op_i        (mosaic_pkg::fp_op_e'(fpu_op_c)),
      .req_fmt_i       (fpu_fmt_c),
      .req_rm_i        (plan_c.rm),
      .req_iw_i        (plan_c.iw),
      .req_is_i        (plan_c.is),
      .req_a_i         (fpu_a_c),
      .req_b_i         (fpu_b_c),
      // The third operand is the selected addend of a family-11 fused
      // multiply-add (the old destination element for the accumulate forms,
      // the vs2 element for the madd forms) or the 2*SEW old destination of a
      // family-12 widening accumulate; it is zero for every other operation.
      // No scalar FMA encoding is invented here: the fused datapath is the
      // proven `fp_fma`, driven once per element.
      .req_c_i         (fpu_c_c),
      .req_rob_index_i ({VFP_ROB_W{1'b0}}),
      .req_rob_gen_i   ({VFP_GEN_W{1'b0}}),
      .req_uop_index_i (cur_q[VFP_UOP_W-1:0]),
      .flush_i         (flush_i),
      .res_valid_o     (fpu_rsp_v),
      .res_ready_i     (fpu_rsp_ready),
      .res_data_o      (fpu_rsp_data),
      .res_fflags_o    (fpu_rsp_flags),
      .res_rob_index_o (),
      .res_rob_gen_o   (),
      .res_uop_index_o (),
      .o_busy          (),
      .o_latency_o     (fpu_latency),
      .o_iter          (),
      .o_accepted_ctr  (),
      .o_completed_ctr (),
      .o_cancelled_ctr (),
      .o_killed_res_ctr()
  );
/* verilator lint_on PINCONNECTEMPTY */

  // The final result of the element: the FPU value, or the comparison's single
  // bit (inverted for vmfne), truncated to the destination element width.
  logic [63:0] res_value_c;
  always_comb begin
    if (dst_mask_c) begin
      res_value_c = {63'd0, fpu_rsp_data[0] ^ plan_c.invert};
    end else begin
      res_value_c = fpu_rsp_data;
    end
    res_value_c = res_value_c & wmask(1 << dst_sew_l);
  end

  // ------------------------------------------------------------ VRF demand
  always_comb begin
    vrf_rd_valid_o = 1'b0;
    vrf_rd_base_o  = 5'd0;
    vrf_rd_elem_o  = 7'd0;
    vrf_rd_sew_o   = 3'd0;
    vrf_rd_lmul_o  = 4'd0;
    vrf_rd_tag_o   = 16'd0;
    case (state_q)
      S_ACCRD: begin
        vrf_rd_valid_o = 1'b1;
        vrf_rd_base_o  = op_vs1_q;
        vrf_rd_elem_o  = 7'd0;
        vrf_rd_sew_o   = acc_sew_l;
        vrf_rd_lmul_o  = acc_lmul;
        vrf_rd_tag_o   = TAG_ACC;
      end
      S_MASKR: begin
        vrf_rd_valid_o = 1'b1;
        vrf_rd_base_o  = 5'd0;
        vrf_rd_elem_o  = {3'd0, cur_q[6:3]};
        vrf_rd_sew_o   = 3'd3;
        vrf_rd_lmul_o  = 4'sd0;
        vrf_rd_tag_o   = TAG_MASK;
      end
      S_VS2R: begin
        vrf_rd_valid_o = 1'b1;
        vrf_rd_base_o  = op_vs2_q;
        vrf_rd_elem_o  = cur_q[6:0];
        if (misc_slide_c) begin
`ifdef MOSAIC_VEC_FP_MUTANT_SLIDE_SOURCE_CURRENT
          vrf_rd_elem_o = cur_q[6:0];
`else
          vrf_rd_elem_o = (op_op_q == 4'd7) ? cur_q[6:0] - 7'd1
                                           : cur_q[6:0] + 7'd1;
`endif
        end
        vrf_rd_sew_o   = vs2_sew_l;
        vrf_rd_lmul_o  = vs2_lmul_l;
        vrf_rd_tag_o   = TAG_VS2;
      end
      S_VS1R: begin
        vrf_rd_valid_o = 1'b1;
        vrf_rd_base_o  = op_vs1_q;
        vrf_rd_elem_o  = cur_q[6:0];
        vrf_rd_sew_o   = src_sew_l;
        vrf_rd_lmul_o  = src_lmul;
        vrf_rd_tag_o   = TAG_VS1;
      end
      S_VDR: begin
        // The old destination element: the accumulate forms' addend or the
        // madd forms' multiplicand, read at the destination width before any
        // write to this element can happen.
        vrf_rd_valid_o = 1'b1;
        vrf_rd_base_o  = op_vd_q;
        vrf_rd_elem_o  = cur_q[6:0];
        vrf_rd_sew_o   = vd_sew_l;
        vrf_rd_lmul_o  = vd_lmul_l;
        vrf_rd_tag_o   = TAG_VD;
      end
      S_DSTR: begin
        vrf_rd_valid_o = 1'b1;
        vrf_rd_base_o  = op_vd_q;
        vrf_rd_elem_o  = {3'd0, cur_q[6:3]};
        vrf_rd_sew_o   = 3'd3;
        vrf_rd_lmul_o  = 4'sd0;
        vrf_rd_tag_o   = TAG_DST;
      end
      default: begin
        vrf_rd_valid_o = 1'b0;
      end
    endcase
  end

  // ------------------------------------------------------------ VRF write
  always_comb begin
    vrf_wr_valid_o = 1'b0;
    vrf_wr_base_o  = 5'd0;
    vrf_wr_elem_o  = 7'd0;
    vrf_wr_sew_o   = 3'd0;
    vrf_wr_lmul_o  = 4'd0;
    vrf_wr_data_o  = 64'd0;
    case (state_q)
      S_WR: begin
        vrf_wr_valid_o = wv_write_allowed_i;
        vrf_wr_base_o  = op_vd_q;
        vrf_wr_elem_o  = cur_q[6:0];
        vrf_wr_sew_o   = dst_sew_l;
        vrf_wr_lmul_o  = dst_lmul;
        vrf_wr_data_o  = result_q & wmask(1 << dst_sew_l);
      end
      S_MWR: begin
        vrf_wr_valid_o = wv_write_allowed_i;
        vrf_wr_base_o  = op_vd_q;
        vrf_wr_elem_o  = {3'd0, cur_q[6:3]};
        vrf_wr_sew_o   = 3'd3;
        vrf_wr_lmul_o  = 4'sd0;
        vrf_wr_data_o  = {56'd0, byte_new_q};
      end
      S_RWR: begin
        vrf_wr_valid_o = wv_write_allowed_i;
        vrf_wr_base_o  = op_vd_q;
        vrf_wr_elem_o  = 7'd0;
        vrf_wr_sew_o   = dst_sew_l;
        vrf_wr_lmul_o  = dst_lmul;
        vrf_wr_data_o  = acc_q & wmask(1 << dst_sew_l);
      end
      default: begin
        vrf_wr_valid_o = 1'b0;
      end
    endcase
  end
  assign wv_read_done_o = (state_q == S_WR) || (state_q == S_MWR) ||
      (state_q == S_RWR) || (state_q == S_NEXT) || (state_q == S_DONE);
  assign wv_comp_valid_o = (state_q == S_NEXT) && packet_q;
  assign wv_comp_index_o = cur_q[6:0];
  assign wv_comp_data_o = is_red_c ? acc_q :
      (dst_mask_c ? {56'd0, byte_new_q} : result_q);
  assign numeric_req_o = fpu_req_c && fpu_req_ready && !flush_i;
  assign numeric_rsp_o = fpu_rsp_v && fpu_rsp_ready && !flush_i;

  // ------------------------------------------------------------ the engine
  logic        enter_done;
  logic        fpu_final;      // this response is the element's last sub-op
  logic        merge_ok;
  logic        vlmax_ok;
  logic [7:0]  dst_n_w;
  logic [7:0]  emul1_n_w;
  logic [31:0] vlmax_shift;

  assign enter_done = (state_q == S_DONE);
  assign fpu_final  = fpu_rsp_v && (sub_q == (nsub_c - 2'd1));
  assign merge_ok   = active_q || MutInactiveFlag;
  assign vlmax_ok   = (int'(VFP_VLEN_LOG2) + int'(lmul_q) - int'(sew_l_q)) >= 0;
  assign vlmax_shift = 32'(int'(VFP_VLEN_LOG2) + int'(lmul_q) - int'(sew_l_q));
  assign dst_n_w    = vlmax_ok ? 8'(32'd1 << vlmax_shift) : 8'd0;
  // vfmv.s.f's destination group has EMUL = ceil(EEW/VLEN): LMUL is ignored,
  // so its one register's elements are the tail-managed range.
  assign emul1_n_w  = (int'(VFP_VLEN_LOG2) >= int'(sew_l_q))
      ? 8'(32'd1 << (int'(VFP_VLEN_LOG2) - int'(sew_l_q))) : 8'd0;

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      state_q        <= S_IDLE;
      op_f_q         <= 5'd0;
      op_op_q        <= 4'd0;
      op_form_q      <= 2'd0;
      op_vd_q        <= 5'd0;
      op_vs1_q       <= 5'd0;
      op_vs2_q       <= 5'd0;
      op_scalar_q    <= 64'd0;
      masken_q       <= 1'b0;
      sew_l_q        <= 3'd0;
      lmul_q         <= 4'sd0;
      vta_q          <= 1'b0;
      vma_q          <= 1'b0;
      vl_q           <= 8'd0;
      vstart_q       <= 7'd0;
      rm_eff_q       <= 3'd0;
      wv_single_q    <= 1'b0;
      wv_elem_q      <= 8'd0;
      packet_q       <= 1'b0;
      dst_n_q        <= 8'd0;
      cur_q          <= 8'd0;
      rcount_q       <= 8'd0;
      mbit_q         <= 1'b0;
      active_q       <= 1'b0;
      sub_q          <= 2'd0;
      sub_flags_q    <= 5'd0;
      a_q            <= 64'd0;
      b_q            <= 64'd0;
      c_q            <= 64'd0;
      a_wide_q       <= 64'd0;
      b_wide_q       <= 64'd0;
      acc_q          <= 64'd0;
      result_q       <= 64'd0;
      byte_new_q     <= 8'd0;
      fpu_data_q     <= 64'd0;
      dbyte_q        <= 8'd0;
      elems_r        <= 8'd0;
      writes_r       <= 8'd0;
      done_r         <= 1'b0;
      illegal_r      <= 1'b0;
      pending_q      <= 5'd0;
      arch_q         <= 5'd0;
      macro_pending_q <= 1'b0;
      ftrace_v_r     <= 1'b0;
      ftrace_elem_r  <= 8'd0;
      ftrace_flags_r <= 5'd0;
      commit_pulse_r <= 1'b0;
      commit_flags_r <= 5'd0;
      commit_ctr_r   <= 16'd0;
      flush_ctr_r    <= 16'd0;
      spurious_ctr_r <= 16'd0;
      inact_flag_ctr_r <= 16'd0;
      fpu_issues_r   <= 32'd0;
      last_lat_r     <= 8'd0;
    end else begin
      // single-cycle pulses
      done_r        <= 1'b0;
      commit_pulse_r <= 1'b0;
      ftrace_v_r    <= 1'b0;

      // ---------------------------------------------- response capture
      if (vrf_rd_rsp_valid_i) begin
        case (vrf_rd_rsp_tag_i)
          TAG_ACC: begin acc_q  <= vrf_rd_rsp_data_i; end
          TAG_MASK: begin mbit_q <= vrf_rd_rsp_data_i[{3'b000, cur_q[2:0]}]; end
          TAG_VS2: begin b_q    <= vrf_rd_rsp_data_i; end
          TAG_VS1: begin a_q    <= vrf_rd_rsp_data_i; end
          TAG_VD:  begin c_q    <= vrf_rd_rsp_data_i; end
          TAG_DST: begin dbyte_q <= vrf_rd_rsp_data_i[7:0]; end
          default: begin b_q    <= vrf_rd_rsp_data_i; end
        endcase
      end
      if (fpu_rsp_v) begin
        fpu_data_q  <= fpu_rsp_data;
        // `o_latency_o` is the in-flight operation's declared latency; it is
        // valid while the operation is in flight (the FPU zeroes it in IDLE),
        // so it is captured here rather than at accept.
        last_lat_r  <= fpu_latency;
      end
      if (fpu_req_c && fpu_req_ready) begin
        fpu_issues_r <= fpu_issues_r + 32'd1;
      end

      // ------------------------------------------------------- the FSM
      case (state_q)
        S_IDLE: begin
          if (exec_valid_i) begin
            op_f_q      <= exec_family_i;
            op_op_q     <= exec_op_i;
            op_form_q   <= exec_form_i;
            op_vd_q     <= exec_vd_i;
            op_vs1_q    <= exec_vs1_i;
            op_vs2_q    <= exec_vs2_i;
            // Vector-scalar FP sources obey the F-extension box rule: at
            // SEW=32 a scalar whose upper 32 bits are not all ones *is* the
            // canonical single NaN (a quiet NaN, so this raises no NV by
            // itself); at SEW=64 all 64 bits are the operand.
            op_scalar_q <= (sew32 && (exec_scalar_i[63:32] != 32'hFFFF_FFFF))
                ? {32'h0000_0000, 32'h7FC0_0000} : exec_scalar_i;
            masken_q    <= exec_mask_en_i;
            wv_single_q <= wv_single_i;
            wv_elem_q <= wv_elem_i;
            packet_q <= 1'b0;
            sew_l_q     <= sew_l;
            lmul_q      <= lmul;
            vta_q       <= vta;
            vma_q       <= vma;
            vl_q        <= cfg_vl_i;
            vstart_q    <= cfg_vstart_i;
            rm_eff_q    <= (exec_rm_i == 3'b111) ? cfg_frm_i : exec_rm_i;
            illegal_r   <= 1'b0;
            elems_r     <= 8'd0;
            writes_r    <= 8'd0;
            sub_q       <= 2'd0;
            pending_q   <= 5'd0;
            macro_pending_q <= 1'b0;
            state_q     <= S_SETUP;
          end
        end

        S_SETUP: begin
          if (!legal_c) begin
            illegal_r <= 1'b1;
            state_q   <= S_DONE;
          end else if (!misc_move_out_c && ({1'b0, vstart_q} >= vl_q)) begin
            // vstart>=vl changes no destination, including agnostic tails.
            // Only vfmv.f.s ignores both fields and still extracts element0.
            state_q <= S_DONE;
          end else begin
            sub_q    <= 2'd0;
            acc_q    <= 64'd0;
            if (is_red_c) begin
              cur_q    <= wv_single_q ? wv_elem_q :
                  ((MutReduceReassoc && is_red_c) ? (vl_q - 8'd1) : {1'b0, vstart_q});
              rcount_q <= (vl_q > {1'b0, vstart_q}) ? (vl_q - {1'b0, vstart_q}) : 8'd0;
              state_q  <= S_ACCRD;
            end else if ((op_f_q == F_MISC) && (op_op_q == 4'd3)) begin
              // vfmv.s.f: the body is element 0 alone; elements 1..VLEN/SEW-1
              // of the single destination register are tail under the current
              // vta policy. vstart < vl here, so the body element is index 0.
              cur_q    <= 8'd0;
              vl_q     <= 8'd1;
              dst_n_q  <= vta_q ? emul1_n_w : 8'd1;
              state_q  <= S_ELEM;
            end else if ((op_f_q == F_MISC) && (op_op_q == 4'd4)) begin
              // vfmv.f.s copies element 0 regardless of vstart and vl -- it
              // performs its operation even when vstart >= vl or vl = 0.
              cur_q    <= 8'd0;
              dst_n_q  <= 8'd1;
              state_q  <= S_ELEM;
            end else begin
              cur_q    <= wv_single_q ? wv_elem_q :
                  ((MutReduceReassoc && is_red_c) ? (vl_q - 8'd1) : {1'b0, vstart_q});
              dst_n_q <= (!vta_q && !wv_single_q && (vl_q < dst_n_w)) ? vl_q : dst_n_w;
              state_q <= S_ELEM;
            end
          end
        end

        S_ACCRD: begin
          if (vrf_rd_gnt_i) begin
            state_q <= S_ACCW;
          end
        end

        S_ACCW: begin
          if (vrf_rd_rsp_valid_i) begin
            state_q <= S_ELEM;
          end
        end

        S_ELEM: begin
          sub_flags_q <= 5'd0;
          if (is_red_c) begin
            if (rcount_q == 8'd0) begin
              state_q <= S_FINAL;
            end else if (masken_q) begin
              state_q <= S_MASKR;
            end else begin
              active_q <= 1'b1;
              sub_q    <= 2'd0;
              state_q  <= S_VS2R;
            end
          end else if (cur_q >= dst_n_q) begin
            state_q <= S_FINAL;
          end else if (misc_move_out_c) begin
            // vfmv.f.s ignores vstart, vl and the mask: it copies element 0
            // whatever the configuration says (norm:vfmv-f-s_op).
            active_q <= 1'b1;
            sub_q    <= 2'd0;
            state_q  <= S_VS2R;
          end else if (cur_q < {1'b0, vstart_q}) begin
            // Wave slots below vstart are architecturally untouched, without
            // mask, source, old-destination or numeric access.
            active_q <= 1'b0;
            state_q <= S_NEXT;
          end else if (cur_q >= vl_q) begin
            // tail element. A vl=0 packet changes no destination element at
            // all, whatever vta says (the whole group is tail but the
            // vl=0 rule is "no destination change", not agnostic fill), so
            // the agnostic tail write below is reached only for vl > 0.
            if (vta_q && (vl_q != 8'd0)) begin
              active_q <= 1'b0;
              result_q <= ones_c;
              state_q  <= dst_mask_c ? S_DSTR : S_WR;
            end else begin
              state_q <= S_NEXT;
            end
          end else if (masken_q) begin
            state_q <= S_MASKR;
          end else begin
            active_q <= 1'b1;
            sub_q    <= 2'd0;
            // Splat/move bodies and a slide's insertion element need no
            // vector source; other slide elements read their neighbor.
            state_q <= (plan_c.no_fpu && (!misc_slide_c || misc_slide_scalar_c))
                         ? S_RAW : S_VS2R;
          end
        end

        S_MASKR: begin
          if (vrf_rd_gnt_i) begin
            state_q <= S_MASKW;
          end
        end

        S_MASKW: begin
          if (vrf_rd_rsp_valid_i) begin
            state_q <= S_PLAN;
          end
        end

        S_PLAN: begin
          if (plan_c.sel_scalar) begin
            // vfmerge: the mask value *selects* the source; it is not an
            // inactivity mask. Every body element is processed and written,
            // whatever the bit is (norm:vfmerge_op_mask).
            active_q <= 1'b1;
            sub_q    <= 2'd0;
            state_q  <= S_VS2R;
          end else if (mbit_q) begin
            active_q <= 1'b1;
            sub_q    <= 2'd0;
            state_q <= (misc_slide_c && misc_slide_scalar_c) ? S_RAW : S_VS2R;
          end else begin
            active_q <= 1'b0;
`ifdef MOSAIC_VEC_FP_MUTANT_INACTIVE_FLAG
            // MUTANT: the masked-off element takes the compute path, so its
            // flags are merged even though it is not active.
            sub_q   <= 2'd0;
            state_q <= S_VS2R;
`else
            if (is_red_c) begin
              state_q <= S_NEXT;
            end else if (vma_q) begin
              result_q <= ones_c;
              state_q  <= dst_mask_c ? S_DSTR : S_WR;
            end else begin
              state_q <= S_NEXT;
            end
`endif
          end
        end

        S_VS2R: begin
          if (vrf_rd_gnt_i) begin
            state_q <= S_VS2W;
          end
        end

        S_VS2W: begin
          if (vrf_rd_rsp_valid_i) begin
            if (need_vs1_c) begin
              state_q <= S_VS1R;
            end else if (need_vd_c) begin
              state_q <= S_VDR;
            end else if (plan_c.no_fpu) begin
              state_q <= S_RAW;
            end else begin
              state_q <= S_FPU;
            end
          end
        end

        S_VS1R: begin
          if (vrf_rd_gnt_i) begin
            state_q <= S_VS1W;
          end
        end

        S_VS1W: begin
          if (vrf_rd_rsp_valid_i) begin
            if (need_vd_c) begin
              state_q <= S_VDR;
            end else if (plan_c.no_fpu) begin
              state_q <= S_RAW;
            end else begin
              state_q <= S_FPU;
            end
          end
        end

        S_VDR: begin
          if (vrf_rd_gnt_i) begin
            state_q <= S_VDW;
          end
        end

        S_VDW: begin
          if (vrf_rd_rsp_valid_i) begin
            state_q <= S_FPU;
          end
        end

        // Raw data motion (family 13): the mask bit selects vfmerge's source
        // and the moves transfer the payload bit-exactly. No FPU request is
        // issued, so the element contributes no flags and no flag trace.
        S_RAW: begin
          if (plan_c.sel_scalar) begin
            result_q <= (mbit_q != MutMergeMaskInv) ? op_scalar_q : b_q;
          end else if (misc_move_out_c) begin
            // vfmv.f.s: the scalar destination value. A single-precision
            // result is NaN-boxed on its way to the f register (the box rule
            // of the F extension); a double-precision one is the raw 64 bits.
            acc_q <= (MutMoveBoxDrop && (sew_l_q == 3'd5)) ? {32'd0, b_q[31:0]}
                   : ((sew_l_q == 3'd5) ? {32'hFFFF_FFFF, b_q[31:0]} : b_q);
          end else if (misc_slide_c) begin
            result_q <= misc_slide_scalar_c ? op_scalar_q : b_q;
          end else begin
            result_q <= op_scalar_q;          // vfmv.v.f / vfmv.s.f
          end
          if (active_q) begin
            elems_r <= elems_r + 8'd1;
          end
          state_q <= misc_move_out_c ? S_NEXT : S_WR;
        end

        S_FPU: begin
          if (fpu_req_ready) begin
            state_q <= S_FPUW;
          end
        end

        S_FPUW: begin
          if (fpu_rsp_v) begin
            if (!fpu_final) begin
              // An intermediate sub-operation: the exact 2*SEW promotions are
              // captured for the wide operation that follows.
              sub_q   <= sub_q + 2'd1;
              // A narrow source sNaN is quietened by promotion; retain its
              // NV for this element's final flags instead of losing it.
              sub_flags_q <= sub_flags_q | fpu_rsp_flags;
              if (plan_c.wide_a && (sub_q == 2'd0)) begin
                a_wide_q <= fpu_rsp_data;
              end
              if (plan_c.wide_b && (sub_q == 2'd1)) begin
                b_wide_q <= fpu_rsp_data;
              end
              state_q <= S_FPU;
            end else begin
              if (merge_ok) begin
                packet_q <= active_q && (cur_q < vl_q);
                pending_q      <= pending_q | sub_flags_q | fpu_rsp_flags;
                ftrace_v_r     <= 1'b1;
                ftrace_elem_r  <= cur_q;
                ftrace_flags_r <= sub_flags_q | fpu_rsp_flags;
                if (!active_q && ((sub_flags_q | fpu_rsp_flags) != 5'd0)) begin
                  inact_flag_ctr_r <= inact_flag_ctr_r + 16'd1;
                end
              end
              if (is_red_c) begin
                acc_q <= res_value_c;
                if (active_q) begin
                  elems_r <= elems_r + 8'd1;
                end
                state_q <= S_NEXT;
              end else begin
                result_q <= res_value_c;
                if (active_q) begin
                  elems_r <= elems_r + 8'd1;
                end
                state_q <= dst_mask_c ? S_DSTR : S_WR;
              end
            end
          end
        end

        S_DSTR: begin
          if (vrf_rd_gnt_i) begin
            state_q <= S_DSTW;
          end
        end

        S_DSTW: begin
          if (vrf_rd_rsp_valid_i) begin
            state_q <= S_DSTX;
          end
        end

        S_DSTX: begin
          byte_new_q <= (dbyte_q & ~(8'd1 << cur_q[2:0])) |
                        (result_q[0] ? (8'd1 << cur_q[2:0]) : 8'd0);
          state_q    <= S_MWR;
        end

        S_WR: begin
          if (vrf_wr_gnt_i) begin
            writes_r <= writes_r + 8'd1;
            state_q  <= S_NEXT;
          end
        end

        S_MWR: begin
          if (vrf_wr_gnt_i) begin
            writes_r <= writes_r + 8'd1;
            state_q  <= S_NEXT;
          end
        end

        S_RWR: begin
          if (vrf_wr_gnt_i) begin
            writes_r <= writes_r + 8'd1;
            state_q  <= S_DONE;
          end
        end

        S_NEXT: begin
          if (!packet_q || wv_comp_ready_i) begin
          packet_q <= 1'b0;
          if (wv_single_q) begin
            state_q <= S_DONE;
          end else if (is_red_c) begin
            if (rcount_q <= 8'd1) begin
              rcount_q <= 8'd0;
              state_q  <= S_RWR;
            end else begin
              rcount_q <= rcount_q - 8'd1;
`ifdef MOSAIC_VEC_FP_MUTANT_REDUCE_REASSOC
              // MUTANT: fold in descending element order.
              cur_q   <= cur_q - 8'd1;
`else
              cur_q   <= cur_q + 8'd1;
`endif
              state_q <= S_ELEM;
            end
          end else begin
            if ((cur_q + 8'd1) >= dst_n_q) begin
              state_q <= S_DONE;
            end else begin
              cur_q   <= cur_q + 8'd1;
              state_q <= S_ELEM;
            end
          end
          end
        end

        S_FINAL: begin
          if (is_red_c) begin
            state_q <= S_RWR;
          end else begin
            state_q <= S_DONE;
          end
        end

        S_DONE: begin
          done_r  <= 1'b1;
          state_q <= S_IDLE;
        end

        default: begin
          state_q <= S_IDLE;
        end
      endcase

      // ------------------------------------------- the flag commit boundary
      if (flush_i) begin
        pending_q       <= 5'd0;
        sub_flags_q     <= 5'd0;
        macro_pending_q <= 1'b0;
        flush_ctr_r     <= flush_ctr_r + 16'd1;
      end else begin
        if (enter_done) begin
          macro_pending_q <= 1'b1;
          if (MutEarlyCommit) begin
            // MUTANT: the macro's flags become architectural at completion.
            arch_q <= arch_q | pending_q;
          end
        end
        if (commit_valid_i) begin
          if (macro_pending_q) begin
            arch_q         <= arch_q | pending_q;
            commit_pulse_r <= 1'b1;
            commit_flags_r <= pending_q;
            commit_ctr_r   <= commit_ctr_r + 16'd1;
            macro_pending_q <= 1'b0;
            pending_q      <= 5'd0;
          end else begin
            spurious_ctr_r <= spurious_ctr_r + 16'd1;
          end
        end
      end
    end
  end

  // ---------------------------------------------------------------- outputs
  assign exec_busy_o            = (state_q != S_IDLE);
  assign exec_done_o            = done_r;
  assign exec_illegal_o         = illegal_r;
  assign exec_trap_o            = 1'b0;
  assign exec_trap_elem_o       = 7'd0;
  assign exec_elems_o           = elems_r;
  assign exec_cur_o             = cur_q;
  assign exec_acc_o             = acc_q;
  assign exec_writes_o          = writes_r;
  assign o_fflags_pending_o     = pending_q;
  assign o_fflags_arch_o        = arch_q;
  assign o_commit_o             = commit_pulse_r;
  assign o_commit_fflags_o      = commit_flags_r;
  assign o_commit_ctr_o         = commit_ctr_r;
  assign o_flush_ctr_o          = flush_ctr_r;
  assign o_spurious_ctr_o       = spurious_ctr_r;
  assign o_inactive_flag_ctr_o  = inact_flag_ctr_r;
  assign o_macro_pending_o      = macro_pending_q;
  assign o_flag_trace_valid_o   = ftrace_v_r;
  assign o_flag_trace_elem_o    = ftrace_elem_r;
  assign o_flag_trace_flags_o   = ftrace_flags_r;
  assign o_fpu_issues_o         = fpu_issues_r;
  assign o_fpu_latency_o        = fpu_latency;
  assign o_last_latency_o       = last_lat_r;

endmodule : mosaic_vec_fp

`resetall
`default_nettype wire
