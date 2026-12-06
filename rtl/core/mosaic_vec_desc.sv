// ============================================================================
// mosaic_vec_desc -- the frozen RVV descriptor and legality matrix (I-051).
//
// ------------------------------------------------------------------- why
//
// A vector instruction is one architectural instruction that touches a *group*
// of registers and a *run* of elements. Two mistakes follow from modelling it
// as anything else, and both are named fail modes of this package:
//
//   * expanding every element into its own ROB entry. One vector instruction is
//     one macro identity, one trap origin and one retirement (docs/
//     architecture-review.md line 73). A design that spends ROB capacity per
//     element runs out of window on the first real loop and can no longer name
//     the instruction a fault belongs to.
//   * keeping only a `done` bit. The architectural state of an interrupted
//     vector instruction is not all-or-nothing: the V spec restarts at
//     `vstart`, so the *contiguous committed prefix* and the *earliest fault*
//     are separate facts (architecture-review.md line 249: "descriptor 保存配置
//     快照、mask 版本、source group lifetime、old destination、element/segment
//     progress、最早故障和 partial flags ... 元素完成集合与 restart prefix 分开").
//     This module therefore keeps the element bitmap (which elements completed)
//     and the fault progress (which element faulted first) as separate outputs.
//
// So this file is the frozen *profile* -- VLEN, ELEN, the declared operation
// classes and, for every one of them, the legal EEW/EMUL/LMUL/SEW/overlap/vtype
// combinations -- plus the descriptor storage that records macro identity,
// element progress and fault progress for one in-flight vector macro.
//
// It is deliberately a *module-level* package like the caches and the fabric:
// it does not wire itself into `mosaic_lsu_endpoint` or `mosaic_core`. The
// integration is separate work; what is frozen here is the contract the later
// vector units (I-052..I-059) consume.
//
// --------------------------------------------------------------- the profile
//
// VLEN = 128, ELEN = 64. VLEN is the width of one vector register in bits and
// is *fixed for the life of a hart* (config/profiles/p2.json derived_notes:
// "VLEN is fixed for the whole life of a hart; runtime lane quota changes
// (I-059) must never change architectural VLEN"). The `lane_count_i` input
// exists precisely so the case can prove that: it is echoed on
// `o_lane_count_o` and is used for nothing else. `o_vlen_o`/`o_vlenb_o` are
// constants and a lane-count sweep leaves them unchanged.
//
// ------------------------------------------------------- the legality rules
//
// The V spec (v1.0, tag 3570f998, src/v-spec.adoc) fixes the pieces:
//
//   * vsew[2:0] in vtype selects SEW = 2^(vsew+3) -- RVV 1.0 encodes the field
//     as log2(SEW) - 3. Implementations support a contiguous range; this profile
//     supports SEW 8/16/32/64, i.e. vsew 0..3. vsew 4..7 are reserved and not
//     supported (L309-L314, L326-L327).
//   * vlmul[2:0] selects LMUL: 000=1, 001=2, 010=4, 011=8, 101=1/8, 110=1/4,
//     111=1/2; encoding 100 is reserved (L348-L361). All seven non-reserved
//     settings are supported, which satisfies the mandatory fractional-LMUL
//     floor for ELEN=64 ("fractional LMULs of 1/2, 1/4, and 1/8 must be
//     supported", L305-L314). vlmul is bits 2:0 of vtype.
//   * a supported SEW/LMUL pair must satisfy SEW <= LMUL*ELEN, i.e. the
//     effective EMUL is at least 1. "For a given supported fractional LMUL
//     setting, implementations must support SEW settings between SEW_MIN and
//     LMUL * ELEN, inclusive" (L323-L324); "The use of vtype encodings with
//     LMUL < SEW_MIN/ELEN is reserved, but implementations can set vill if they
//     do not support these configurations" (L329-L331). This profile sets vill
//     for them.
//     At ELEN=64 the legal vtype count is 7+6+5+4 = 22 of the 64 vsew/vlmul
//     combinations: SEW=8 admits all seven LMULs, SEW=16 excludes 1/8, SEW=32
//     excludes 1/8 and 1/4, SEW=64 excludes 1/8, 1/4 and 1/2.
//
// ---------------------------------------------------------- the vtype layout
//
// The ratified v1.0 `vtype` layout (vtype-format.adoc, included at L190 of the
// pinned `src/v-spec.adoc`; the prose at L186-L188 names the five fields
// vill/vma/vta/vsew/vlmul) is, for XLEN=64:
//
//   bit 63        vill
//   bits 62:8     reserved (WARL; must be written zero and reads zero)
//   bit 7         vma   (mask-agnostic)
//   bit 6         vta   (tail-agnostic)
//   bits 5:3      vsew[2:0]   (SEW = 2^(vsew+3); the field is log2(SEW) - 3)
//   bits 2:0      vlmul[2:0]
//
// `vsew` at 5:3 is the position a program decodes after reading `vtype` back,
// and the position `vset{i}vl{i}`'s 11-bit `vtypei` immediate uses. An earlier
// revision of this family placed `vsew` at 7:5 (with vta/vma at 4/3), which a
// software decoder would read as a different SEW; that divergence is the defect
// `CASE=rvv.vtype_layout` is registered to catch, and MOSAIC_VEC_MUTANT_VTYPE_
// LEGACY_75 / MOSAIC_VEC_MUTANT_VTYPE_SEW_WRONG below re-inject it.
//
// On top of the *config* rule sit the *operation* rules. Every vector operation
// declares a source effective element width (EEW) and an effective LMUL (EMUL);
// the destination, source and mask register groups must not overlap in a way
// the operation forbids (L~"Vector Register Grouping": "The destination vector
// register group ... cannot overlap a source vector register group of a
// different size" for widening/narrowing; reductions write vd[0] and may not
// overlap their source; "The mask register v0 cannot be the destination of a
// masked instruction"). The class table below states each rule once, and
// `o_reason_o` names the first rule a combination breaks, so every combination
// has a definite outcome rather than a don't-care.
//
// ------------------------------------------------------- descriptor contract
//
// ONE descriptor exists (the baseline is one in-flight vector macro per hart;
// multi-descriptor chaining is I-058). It holds:
//   * macro identity: rob_index + rob_gen + uop_index, the same identity
//     (`mosaic_id_pkg::macro_id_t`) every other unit carries, so a late element
//     completion can be matched to the macro that issued it;
//   * the configuration snapshot (vtype, vl, vstart, vd, mask source version);
//   * the element bitmap: bit i set means element i produced its architectural
//     update;
//   * the contiguous committed prefix (`o_prefix_o`): the count of consecutive
//     set bits from element 0, which is the restart point after a fault;
//   * fault progress: the earliest faulting element and its fault class, frozen
//     once seen (`o_accepting_elems_o` drops, so younger elements cannot commit
//     past a fault).
//
// I-057 binds this progress to the packetizer's fault report: the restart
// controller (`mosaic_vec_restart`) drives `elem_done_*` and `fault_*` and reads
// `o_elem_bitmap_o`/`o_prefix_o` back, so the restart point is the descriptor's
// own first clear bit rather than a second copy of the progress. A restart of
// the same macro consumes the fault record through `fault_clear_i` and leaves
// the bitmap alone, so the committed prefix survives into the re-execution.
//
// Reset has a defined effect: it clears the descriptor and its counters, and an
// allocate or element-done pulse presented *while* reset is asserted is
// ignored. That is the "transaction in flight at reset" rule for this package:
// an outstanding vector macro is squashed, publishes no architectural effect,
// and leaves no partial bitmap behind.
//
// ------------------------------------------------------------------- deferred
//
// The matrix above freezes the *shape* of the declared V operation list: one
// class per (source EEW, destination EEW, EMUL multiplier, overlap) shape. Four
// groups of the RVV 1.0 listing are deliberately NOT rows of it, because their
// legality needs an operand the descriptor does not take yet, and a row without
// that operand would be a guess:
//
//   * the 4:1 and 8:1 extension ratios (`vzext.vf4/vf8`, `vsext.vf4/vf8`);
//   * segment accesses (`vlseg..`, `vsseg..`), whose legal EMUL is LMUL*nf and
//     therefore needs the `nf` field (I-056's concern);
//   * indexed accesses (`vluxei..`, `vsuxei..`), whose destination/index group
//     overlap rule needs the index group named (I-056);
//   * fractional-LMUL element/segment field progress (I-057).
//
// Until those rows exist they are deferred and cannot be advertised: the
// capability gate must not claim them. That is the "unimplemented row is
// explicitly deferred" rule of the work package, and it is recorded in
// results/reports/I-051-rvv-descriptor.md under "not covered".
//
// ---------------------------------------------------------- negative control
//
// The `ifdef` mutants live here, one per fail mode a case's controls inject:
// MOSAIC_VEC_MUTANT_ILLEGAL_ACCEPTED (a combination the matrix calls illegal is
// accepted), MOSAIC_VEC_MUTANT_LOSE_PROGRESS (an element completion is dropped
// from the bitmap) and MOSAIC_VEC_MUTANT_LANE_VLEN (the lane quota leaks into
// the architectural VLEN) -- all three proven to fail
// CASE=rvv.descriptor_legality; and, for the layout, MOSAIC_VEC_MUTANT_VTYPE_
// LEGACY_75 (the pre-ratification 7:5 `vsew` position, mirroring the same
// define in mosaic_vec_cfg) and MOSAIC_VEC_MUTANT_VTYPE_SEW_WRONG (a legal
// configuration decoded from the wrong bits), both proven to fail
// CASE=rvv.vtype_layout. Each is off unless its -D is passed; see
// results/reports/I-051-rvv-descriptor.md and results/reports/
// rvv-vtype-layout.md.
// ============================================================================

`default_nettype none
`resetall

module mosaic_vec_desc #(
    parameter int unsigned VLEN = 128,
    parameter int unsigned ELEN = 64,
    parameter int unsigned ROB_INDEX_W = 6,
    parameter int unsigned ROB_GEN_W   = 7,
    parameter int unsigned UOP_INDEX_W = 3,
    parameter int unsigned PACKETS = 1,
    parameter int unsigned VL_W  = $clog2(VLEN) + 1,
    parameter int unsigned IDX_W = $clog2(VLEN)
) (
    input  logic                       clk_i,
    input  logic                       rst_i,

    // ---- legality query (combinational) ------------------------------------
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]                vtype_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [4:0]                 op_class_i,
    input  logic [4:0]                 vd_i,
    input  logic [4:0]                 vs1_i,
    input  logic [4:0]                 vs2_i,
    input  logic [4:0]                 vs3_i,
    input  logic                       mask_en_i,
    // Operand-shape statements the *caller* owns (they come from the
    // instruction encoding, not from vtype):
    //   src1_scalar_i -- the rs1/vs1 field names no vector register: it holds a
    //     scalar operand's register number (.vx/.vf forms) or an operation
    //     selector (the conversion/unary groups, the moves). A scalar has no
    //     register group, so it takes no part in the group-overlap rules;
    //     treating it as the like-numbered vector register would refuse legal
    //     encodings (vfwadd.vf vd, vs2, f30 with vd's group containing v30 is
    //     legal).
    //   src2_wide_i  -- vs2 is read at the *destination* size: the .w widening
    //     integer or FP forms take vs2 at EEW2*SEW/EMUL2*LMUL; an in-place
    //     vd==vs2 overlap uses the same EEW.
    input  logic                       src1_scalar_i,
    input  logic                       src2_wide_i,
    // Memory operand EEW log2 from the instruction; zero is unused/non-memory.
    input  logic [2:0]                 memory_eew_i,
    input  logic [3:0]                 lane_count_i,

    output logic                       o_vtype_legal_o,
    output logic                       o_cfg_legal_o,
    output logic                       o_illegal_o,
    output logic [3:0]                 o_reason_o,
    output logic [2:0]                 o_sew_log2_o,
    output logic signed [3:0]          o_lmul_exp_o,
    output logic signed [3:0]          o_emul_src_exp_o,
    output logic signed [3:0]          o_emul_dst_exp_o,
    output logic [VL_W-1:0]            o_elem_count_o,
    output logic [VL_W-1:0]            o_vlen_o,
    output logic [7:0]                 o_vlenb_o,
    output logic [3:0]                 o_lane_count_o,
    output logic [7:0]                 o_class_count_o,

    // ---- descriptor allocate ----------------------------------------------
    input  logic                       alloc_valid_i,
    output logic                       alloc_ready_o,
    input  logic [63:0]                alloc_vtype_i,
    input  logic [VL_W-1:0]            alloc_vl_i,
    input  logic [IDX_W-1:0]           alloc_vstart_i,
    input  logic [4:0]                 alloc_vd_i,
    input  logic [3:0]                 alloc_mask_ver_i,
    input  logic [ROB_INDEX_W-1:0]     alloc_rob_index_i,
    input  logic [ROB_GEN_W-1:0]       alloc_rob_gen_i,
    input  logic [UOP_INDEX_W-1:0]     alloc_uop_index_i,

    // ---- element progress --------------------------------------------------
    input  logic [PACKETS-1:0]         elem_done_valid_i,
    input  logic [PACKETS*IDX_W-1:0]   elem_done_index_i,

    // ---- fault progress ----------------------------------------------------
    input  logic                       fault_valid_i,
    input  logic [IDX_W-1:0]           fault_elem_i,
    input  logic [3:0]                 fault_code_i,
    // A restart of the same macro (I-057) consumes the recorded fault and
    // re-executes from `vstart`, but keeps the element bitmap: this pulse
    // clears the fault record only, so the committed prefix survives.
    input  logic                       fault_clear_i,

    // ---- release / retire --------------------------------------------------
    input  logic                       release_i,

    // ---- descriptor state --------------------------------------------------
    output logic                       o_valid_o,
    output logic [ROB_INDEX_W-1:0]     o_macro_rob_index_o,
    output logic [ROB_GEN_W-1:0]       o_macro_rob_gen_o,
    output logic [UOP_INDEX_W-1:0]     o_macro_uop_index_o,
    output logic [63:0]                o_vtype_o,
    output logic [VL_W-1:0]            o_vl_o,
    output logic [IDX_W-1:0]           o_vstart_o,
    output logic [4:0]                 o_vd_o,
    output logic [3:0]                 o_mask_ver_o,
    output logic [VLEN-1:0]            o_elem_bitmap_o,
    output logic [VL_W-1:0]            o_prefix_o,
    output logic [VL_W-1:0]            o_elems_done_ctr_o,
    output logic                       o_fault_valid_o,
    output logic [IDX_W-1:0]           o_fault_elem_o,
    output logic [3:0]                 o_fault_code_o,
    output logic                       o_accepting_elems_o,
    output logic [7:0]                 o_rob_entries_used_o,
    output logic [15:0]                o_alloc_ctr_o,
    output logic [15:0]                o_release_ctr_o
);

  // -------------------------------------------------------- operation classes
  // The declared vector operation list, as families. The numbering is the
  // contract between this module and sim/unit/tb_vec.cpp, which mirrors it; the
  // case drives every family, so a renumbering here fails there rather than
  // silently moving a rule to a different family.
  localparam logic [4:0] VOP_IVV      = 5'd0;   // opivv/opivx/opivi integer arithmetic
  localparam logic [4:0] VOP_VMUL     = 5'd1;   // integer multiply / multiply-accumulate
  localparam logic [4:0] VOP_VDIV     = 5'd2;   // integer divide / remainder
  localparam logic [4:0] VOP_VWIDE    = 5'd3;   // widening integer (vwadd, vwmul, vwmacc)
  localparam logic [4:0] VOP_VNARROW  = 5'd4;   // narrowing integer (vnclip, vnsrl, vnsra)
  localparam logic [4:0] VOP_VEXT     = 5'd5;   // integer extension (vzext, vsext)
  localparam logic [4:0] VOP_VRED     = 5'd6;   // integer reduction (vredsum, ...)
  localparam logic [4:0] VOP_VMASK    = 5'd7;   // mask-producing compares (vmseq, vmslt, ...)
  localparam logic [4:0] VOP_VMASKMV  = 5'd8;   // mask-to-mask (vmsbf, vmsif, vmsof)
  localparam logic [4:0] VOP_VSLIDE   = 5'd9;   // slide / permute / gather
  localparam logic [4:0] VOP_VFP      = 5'd10;  // vector FP arithmetic (SEW >= 16)
  localparam logic [4:0] VOP_VFPWIDE  = 5'd11;  // widening vector FP (vfwadd, ...)
  localparam logic [4:0] VOP_VFPRED   = 5'd12;  // vector FP reduction
  localparam logic [4:0] VOP_VLOAD    = 5'd13;  // vector load (unit/strided/indexed)
  localparam logic [4:0] VOP_VSTORE   = 5'd14;  // vector store (no destination group)
  localparam logic [4:0] VOP_VWHOLE   = 5'd15;  // whole-register load/store/move (vtype-free)
  localparam logic [4:0] VOP_VSET     = 5'd16;  // vset{i}vl{i} (vtype-free, defines vtype)
  localparam logic [4:0] VOP_VSPECIAL = 5'd17;  // vmv.x.s / vmv.s.x / scalar moves
  localparam logic [4:0] VOP_COUNT    = 5'd18;

  // log2 of the widest element width and VLEN. ELEN=64 gives 6, the exponent at which
  // 'effective EMUL >= 1' and 'effective EEW <= ELEN' are expressed.
  localparam int unsigned ELEN_LOG2 = $clog2(ELEN);
  localparam int unsigned VLEN_LOG2 = $clog2(VLEN);

  generate
    if (!((VLEN == 128) || (VLEN == 256) || (VLEN == 512)) || (ELEN != 64)) begin : g_bad_vlen_elen
`ifndef YOSYS
      $error("mosaic_vec_desc: unsupported VLEN=%0d ELEN=%0d (require VLEN in {128,256,512}, ELEN=64)",
             VLEN, ELEN);
`else
      mosaic_vec_desc_bad_vlen_or_elen u_bad_param();
`endif
    end
  endgenerate

  // Legality reason codes. 0 is OK; the rest name the *first* rule a
  // combination breaks, so an illegal combination has a definite cause.
  localparam logic [3:0] RSN_OK              = 4'd0;
  localparam logic [3:0] RSN_VTYPE_UNSUPP    = 4'd1;  // vill set: the vtype argument is unsupported
  localparam logic [3:0] RSN_EMUL_RANGE      = 4'd2;  // effective LMUL outside [1/8, 8]
  localparam logic [3:0] RSN_EEW_RANGE       = 4'd3;  // effective element width outside [8, ELEN]
  localparam logic [3:0] RSN_OVERLAP_SRC     = 4'd4;  // destination/source group overlap forbidden
  localparam logic [3:0] RSN_MASK_DST_OVER   = 4'd5;  // masked destination group includes v0
  localparam logic [3:0] RSN_RESERVED_VLMUL  = 4'd6;  // vlmul == 100
  localparam logic [3:0] RSN_RESERVED_VSEW   = 4'd7;  // vsew outside 0..3
  localparam logic [3:0] RSN_CLASS_INVALID   = 4'd8;  // op_class names no family

  // Class descriptor fields, decoded from op_class_i.
  //   dst_kind   0 = vector element group, 1 = mask group, 2 = no destination
  //   dst_sew_off / src_sew_off    log2 of the element-width multiplier
  //   dst_lmul_off / src_lmul_off  log2 of the EMUL multiplier
  //   overlap    0 = any overlap allowed, 1 = partial overlap forbidden,
  //              2 = any overlap forbidden
  //   min_sew    the smallest SEW raw encoding the family supports
  //   vtype_free  the family does not depend on vtype (L509-L510)
  logic [1:0]        cls_dst_kind;
  logic [1:0]        cls_dst_sew_off;
  logic [1:0]        cls_src_sew_off;
  logic signed [4:0] cls_dst_lmul_off;
  logic signed [4:0] cls_src_lmul_off;
  logic [1:0]        cls_overlap;
  logic [2:0]        cls_min_sew;
  logic              cls_vtype_free;

  // ------------------------------------------------------------ vtype decode
  logic [2:0]        sew_raw;
  logic [2:0]        lmul_raw;
  logic              vill;
  logic              vsew_valid;
  logic              vlmul_valid;
  logic signed [4:0] sew_l;      // 3..6 when valid
  logic signed [4:0] lmul_e;     // -3..3
  logic signed [4:0] lmul_e5;
  logic              vtype_legal_c;
  logic [3:0]        vtype_reason_c;

  // ---------------------------------------------------- effective widths/EMUL
  logic signed [4:0] dst_eew_l;
  logic signed [4:0] src_eew_l;
  logic signed [4:0] dst_emul_e;
  logic signed [4:0] src_emul_e;
  logic              dst_eew_ok;
  logic              src_eew_ok;
  logic              dst_emul_ok;
  logic              src_emul_ok;

  // ------------------------------------------------------- group overlap
  logic              mask_dst_overlap_c;
  logic              overlap_ok_c;
  logic              overlap_partial_c;
  logic              overlap_any_c;

  // ------------------------------------------------------------- results
  logic              cfg_legal_c;
  logic [3:0]        reason_c;
  logic [VL_W-1:0]   elem_count_c;

  // --------------------------------------------------- descriptor state
  logic              valid_q;
  logic [ROB_INDEX_W-1:0] macro_rob_index_q;
  logic [ROB_GEN_W-1:0]   macro_rob_gen_q;
  logic [UOP_INDEX_W-1:0] macro_uop_index_q;
  logic [63:0]       vtype_q;
  logic [VL_W-1:0]   vl_q;
  logic [IDX_W-1:0]  vstart_q;
  logic [4:0]        vd_q;
  logic [3:0]        mask_ver_q;
  logic [VLEN-1:0]   bitmap_q;
  logic [VL_W-1:0]   prefix_c;
  logic [VL_W-1:0]   done_ctr_q;
  logic              fault_valid_q;
  logic [IDX_W-1:0]  fault_elem_q;
  logic [3:0]        fault_code_q;
  logic [15:0]       alloc_ctr_q;
  logic [15:0]       release_ctr_q;

  // ------------------------------------------------------------------ helpers
  // A vector register group with LMUL exponent `exp` occupies one register when
  // exp < 0 (fractional LMUL) and 2^exp registers aligned to that size when
  // exp >= 0 ("Vector register groups must be aligned to a multiple of the
  // group size" for LMUL > 1).
  function automatic logic [4:0] grp_base (input logic [4:0] reg_num,
                                           input logic signed [3:0] exp);
    logic [4:0] size;
    begin
      if (exp < 0) begin
        grp_base = reg_num;
      end else begin
        size = 5'd1 << exp;
        grp_base = reg_num & ~(size - 5'd1);
      end
    end
  endfunction

  function automatic logic [4:0] grp_size (input logic signed [3:0] exp);
    begin
      if (exp < 0) begin
        grp_size = 5'd1;
      end else begin
        grp_size = 5'd1 << exp;
      end
    end
  endfunction

  function automatic logic grp_overlap (input logic [4:0] a_reg,
                                        input logic signed [3:0] a_exp,
                                        input logic [4:0] b_reg,
                                        input logic signed [3:0] b_exp);
    logic [5:0] a_base, a_size, b_base, b_size;
    begin
      a_base = {1'b0, grp_base(a_reg, a_exp)};
      a_size = {1'b0, grp_size(a_exp)};
      b_base = {1'b0, grp_base(b_reg, b_exp)};
      b_size = {1'b0, grp_size(b_exp)};
      grp_overlap = (a_base < (b_base + b_size)) && (b_base < (a_base + a_size));
    end
  endfunction

  function automatic logic grp_equal (input logic [4:0] a_reg,
                                      input logic signed [3:0] a_exp,
                                      input logic [4:0] b_reg,
                                      input logic signed [3:0] b_exp);
    begin
      grp_equal = (grp_size(a_exp) == grp_size(b_exp)) &&
                  (grp_base(a_reg, a_exp) == grp_base(b_reg, b_exp));
    end
  endfunction

  function automatic logic [5:0] grp_end (input logic [4:0] reg_num,
                                         input logic signed [3:0] exp);
    grp_end = {1'b0, grp_base(reg_num, exp)} + {1'b0, grp_size(exp)};
  endfunction

  // ------------------------------------------------------- class decode table
  always_comb begin
    cls_dst_kind     = 2'd0;
    cls_dst_sew_off  = 2'd0;
    cls_src_sew_off  = 2'd0;
    cls_dst_lmul_off = 5'sd0;
    cls_src_lmul_off = 5'sd0;
    cls_overlap      = 2'd0;
    cls_min_sew      = 3'd3;
    cls_vtype_free   = 1'b0;
    case (op_class_i)
      VOP_IVV: begin
        // Plain integer arithmetic: EEW = SEW, EMUL = LMUL. vd may alias vs1/vs2.
      end
      VOP_VMUL: begin
        // Integer multiply: EEW = SEW, EMUL = LMUL.
      end
      VOP_VDIV: begin
        // Integer divide/remainder: EEW = SEW, EMUL = LMUL.
      end
      VOP_VWIDE: begin
        // Widening: destination EEW/EMUL are twice the narrow operands.
        // V1.0 section30.1.5.2 permits a narrow source with EMUL>=1 to
        // overlap the highest-numbered destination registers, not the low part.
        cls_dst_sew_off  = 2'd1;
        cls_dst_lmul_off = 5'sd1;
        cls_overlap      = 2'd1;
      end
      VOP_VNARROW: begin
        // Narrowing: destination EEW = SEW / EMUL = LMUL, source EEW = 2*SEW /
        // EMUL = 2*LMUL. Same non-overlap rule in the other direction.
        cls_src_sew_off  = 2'd1;
        cls_src_lmul_off = 5'sd1;
        cls_overlap      = 2'd1;
      end
      VOP_VEXT: begin
        // Extension (vzext/vsext): destination EEW = 2*SEW / EMUL = LMUL,
        // sources at EEW = SEW / EMUL = LMUL. Destination cannot overlap a
        // source of a different width.
        cls_dst_sew_off = 2'd1;
        cls_overlap     = 2'd1;
      end
      VOP_VRED: begin
        // Reductions write the result into vd[0] and may not overlap any
        // source group.
        cls_overlap = 2'd2;
      end
      VOP_VMASK: begin
        // Mask-producing compare: destination is a mask group of LMUL bits, so
        // there is no element-width rule beyond a legal LMUL.
        cls_dst_kind = 2'd1;
      end
      VOP_VMASKMV: begin
        // Mask-to-mask ops may not overlap their source mask group
        // ("vmsof.m vd, vs2" requires vd not to overlap vs2).
        cls_dst_kind = 2'd1;
        cls_overlap  = 2'd2;
      end
      VOP_VSLIDE: begin
        // Slide/permute/gather: EEW = SEW, EMUL = LMUL; overlap allowed.
      end
      VOP_VFP: begin
        // Vector FP arithmetic exists for SEW 16/32/64 only.
        cls_min_sew = 3'd4;
      end
      VOP_VFPWIDE: begin
        // Widening FP: destination EEW = 2*SEW / EMUL = 2*LMUL, SEW >= 16.
        cls_dst_sew_off  = 2'd1;
        cls_dst_lmul_off = 5'sd1;
        cls_overlap      = 2'd1;
        cls_min_sew      = 3'd4;
      end
      VOP_VFPRED: begin
        // FP reduction: result in vd[0], must not overlap a source, SEW >= 16.
        cls_overlap = 2'd2;
        cls_min_sew = 3'd4;
      end
      VOP_VLOAD: begin
        // Vector load: EEW = SEW, EMUL = LMUL.
      end
      VOP_VSTORE: begin
        // Vector store: no destination group; the source group is at
        // EEW = SEW / EMUL = LMUL. A masked store is legal, so the
        // mask-destination rule cannot apply.
        cls_dst_kind = 2'd2;
      end
      VOP_VWHOLE: begin
        // Whole-register load/store/move do not depend on vtype (L509-L510).
        cls_vtype_free = 1'b1;
      end
      VOP_VSET: begin
        // vset{i}vl{i} defines vtype and cannot depend on it.
        cls_vtype_free = 1'b1;
      end
      VOP_VSPECIAL: begin
        // The scalar moves (vfmv.f.s / vfmv.s.f; vmv.x.s / vmv.s.x when they
        // land). Neither reads nor writes a vector-register *group*: the
        // destination of vfmv.f.s is the f register named by the vd field, the
        // destination of vfmv.s.f is element 0 of ONE register at EMUL = 1
        // independent of LMUL, and the source of vfmv.f.s is the single
        // element vs2[0] of the one register the vs2 field names -- with the
        // EMUL forced to 1 above, a vs2 = 31 source at any LMUL cannot
        // overrun the register file. vfmv.f.s additionally ignores vstart and
        // VL; vfmv.s.f writes element 0 only when vstart = 0, per the
        // ratified element-walk rule.
        cls_dst_kind = 2'd2;
      end
      default: begin
        // No family. A defined answer rather than a don't-care: the class is
        // invalid, which the reason chain reports.
        cls_vtype_free = 1'b0;
      end
    endcase
  end

  // ------------------------------------------------------------ vtype decode
  // The ratified v1.0 layout: vlmul[2:0], vsew[5:3], vta[6], vma[7], vill[63].
  // vta/vma do not affect legality (V spec: they are agnostic-ness policy), so
  // they are read only by the register/CSR path, not here.
  always_comb begin
`ifdef MOSAIC_VEC_MUTANT_VTYPE_LEGACY_75
    // NEGATIVE CONTROL: the pre-ratification position -- vsew at 7:5 -- so a
    // spec-encoded vtype decodes to a different SEW (the round-trip defect).
    sew_raw     = vtype_i[7:5];
`elsif MOSAIC_VEC_MUTANT_VTYPE_SEW_WRONG
    // NEGATIVE CONTROL: a legal configuration decoded from the wrong bits, so
    // SEW is misread and a legal vtype is rejected or mis-sized.
    sew_raw     = vtype_i[4:2];
`else
    sew_raw     = vtype_i[5:3];
`endif
    lmul_raw    = vtype_i[2:0];
    vill        = vtype_i[63];
    // RVV 1.0: vsew[2:0] = log2(SEW) - 3, so the implemented SEW set
    // 8/16/32/64 is vsew 0..3 and 4..7 are reserved.
    vsew_valid  = (sew_raw <= 3'd3);
    vlmul_valid = (lmul_raw != 3'b100);
    case (lmul_raw)
      3'b000:  lmul_e = 5'sd0;
      3'b001:  lmul_e = 5'sd1;
      3'b010:  lmul_e = 5'sd2;
      3'b011:  lmul_e = 5'sd3;
      3'b101:  lmul_e = -5'sd3;
      3'b110:  lmul_e = -5'sd2;
      3'b111:  lmul_e = -5'sd1;
      default: lmul_e = 5'sd0;   // reserved encoding; caught by vlmul_valid
    endcase
    // The width exponent the field denotes: log2(SEW) = vsew + 3.
    sew_l    = $signed({2'b0, sew_raw}) + 5'sd3;
    lmul_e5  = lmul_e;

    vtype_legal_c = (!vill) && vsew_valid && vlmul_valid &&
                    ((lmul_e5 + $signed({1'b0, 4'(ELEN_LOG2)})) >= sew_l);
    if (vill)                  vtype_reason_c = RSN_VTYPE_UNSUPP;
    else if (!vsew_valid)      vtype_reason_c = RSN_RESERVED_VSEW;
    else if (!vlmul_valid)     vtype_reason_c = RSN_RESERVED_VLMUL;
    else if ((lmul_e5 + $signed({1'b0, 4'(ELEN_LOG2)})) < sew_l) vtype_reason_c = RSN_EMUL_RANGE;
    else                       vtype_reason_c = RSN_OK;
  end

  // ------------------------------------------------- effective widths and EMUL
  always_comb begin
    dst_eew_l  = sew_l + $signed({3'b0, cls_dst_sew_off});
    src_eew_l  = sew_l + $signed({3'b0, cls_src_sew_off});
    dst_emul_e = lmul_e5 + cls_dst_lmul_off;
    src_emul_e = lmul_e5 + cls_src_lmul_off;
    if (((op_class_i == VOP_VLOAD) || (op_class_i == VOP_VSTORE)) &&
        (memory_eew_i != 0)) begin
      dst_eew_l = $signed({2'b0, memory_eew_i});
      src_eew_l = dst_eew_l;
      dst_emul_e = lmul_e5 + dst_eew_l - sew_l;
      src_emul_e = dst_emul_e;
    end
    if (op_class_i == VOP_VSPECIAL) begin
      // A scalar move touches exactly ONE register at EMUL = 1 regardless of
      // LMUL. The source of vfmv.f.s is the single element vs2[0] of the one
      // register the vs2 field names -- modelling it at EMUL = LMUL would let
      // a vs2 = 31 source group overrun the register file -- and the
      // single-register destination of vfmv.s.f is not an LMUL group either
      // (its group rules are disabled by cls_dst_kind above).
      dst_emul_e = 5'sd0;
      src_emul_e = 5'sd0;
    end

    dst_eew_ok = (dst_eew_l >= 5'sd3) && (dst_eew_l <= $signed({1'b0, 4'(ELEN_LOG2)}));
    src_eew_ok = (src_eew_l >= 5'sd3) && (src_eew_l <= $signed({1'b0, 4'(ELEN_LOG2)}));
    dst_emul_ok = (dst_emul_e >= -5'sd3) && (dst_emul_e <= 5'sd3);
    src_emul_ok = (src_emul_e >= -5'sd3) && (src_emul_e <= 5'sd3);

    // Elements in the group: VLEN * 2^LMUL / 2^SEW = 2^(log2(VLEN)+lmul_e-sew_l).
    // VLEN is a power of two by construction ({128,256,512}), so this is exact.
    begin : b_elem_count
      logic signed [5:0] elem_sh_s;
      elem_sh_s = $signed({2'b0, 4'(VLEN_LOG2)}) + $signed({lmul_e5[4], lmul_e5}) - $signed({sew_l[4], sew_l});
      if ((elem_sh_s >= 6'sd0) && (elem_sh_s <= $signed({2'b0, 4'(VLEN_LOG2)}))) begin
        elem_count_c = VL_W'(1) << elem_sh_s[3:0];
      end else begin
        elem_count_c = '0;
      end
    end
  end

  // ------------------------------------------------------------- mask / overlap
  logic [3:0] vs2_exp;
  always_comb begin
    // The wide operand of a .w widening form is at the destination size; every
    // other vector source is at the source size. A scalar (src1_scalar_i)
    // names no group at all and is excluded.
    vs2_exp = src2_wide_i ? dst_emul_e[3:0] : src_emul_e[3:0];

    // A destination group includes v0 exactly when its aligned base is 0.
    mask_dst_overlap_c = (cls_dst_kind != 2'd2) &&
                         (grp_base(vd_i, dst_emul_e[3:0]) == 5'd0);

    overlap_partial_c = !src1_scalar_i &&
                        grp_overlap(vd_i, dst_emul_e[3:0], vs1_i, src_emul_e[3:0]) &&
                        !grp_equal(vd_i, dst_emul_e[3:0], vs1_i, src_emul_e[3:0]);
    overlap_any_c     = !src1_scalar_i &&
                        grp_overlap(vd_i, dst_emul_e[3:0], vs1_i, src_emul_e[3:0]);

    overlap_partial_c = overlap_partial_c ||
                        (grp_overlap(vd_i, dst_emul_e[3:0], vs2_i, vs2_exp) &&
                         !grp_equal(vd_i, dst_emul_e[3:0], vs2_i, vs2_exp));
    overlap_any_c     = overlap_any_c ||
                        grp_overlap(vd_i, dst_emul_e[3:0], vs2_i, vs2_exp);

    overlap_partial_c = overlap_partial_c ||
                        (grp_overlap(vd_i, dst_emul_e[3:0], vs3_i, src_emul_e[3:0]) &&
                         !grp_equal(vd_i, dst_emul_e[3:0], vs3_i, src_emul_e[3:0]));
    overlap_any_c     = overlap_any_c ||
                        grp_overlap(vd_i, dst_emul_e[3:0], vs3_i, src_emul_e[3:0]);

    if (cls_dst_kind == 2'd2) begin
      // No destination: nothing to overlap.
      overlap_ok_c = 1'b1;
    end else if (cls_overlap == 2'd2) begin
      overlap_ok_c = !overlap_any_c;
    end else if ((op_class_i == VOP_VWIDE) || (op_class_i == VOP_VFPWIDE)) begin
      // Two encoded operands; FMA's accumulator is vd itself, not vs3_i.
      // Each group must name its aligned lowest register.
      overlap_ok_c =
          (vd_i == grp_base(vd_i, dst_emul_e[3:0])) &&
          (src1_scalar_i || (vs1_i == grp_base(vs1_i, src_emul_e[3:0]))) &&
          (vs2_i == grp_base(vs2_i, vs2_exp));
      if (!src1_scalar_i && grp_overlap(vd_i, dst_emul_e[3:0], vs1_i, src_emul_e[3:0])) begin
        overlap_ok_c = overlap_ok_c && (src_emul_e >= 0) &&
            (grp_end(vd_i, dst_emul_e[3:0]) == grp_end(vs1_i, src_emul_e[3:0]));
      end
      if (!src2_wide_i && grp_overlap(vd_i, dst_emul_e[3:0], vs2_i, vs2_exp)) begin
        overlap_ok_c = overlap_ok_c && (src_emul_e >= 0) &&
            (grp_end(vd_i, dst_emul_e[3:0]) == grp_end(vs2_i, vs2_exp));
      end
      // A register cannot supply two source EEWs to the same instruction.
      if (src2_wide_i && !src1_scalar_i &&
          grp_overlap(vs1_i, src_emul_e[3:0], vs2_i, vs2_exp)) begin
        overlap_ok_c = 1'b0;
      end
    end else if (cls_overlap == 2'd1) begin
      overlap_ok_c = !overlap_partial_c;
    end else begin
      overlap_ok_c = 1'b1;
    end
  end

  // ---------------------------------------------------- reason and verdict
  always_comb begin
    reason_c = RSN_OK;
    cfg_legal_c = 1'b1;
    if (op_class_i >= VOP_COUNT) begin
      reason_c = RSN_CLASS_INVALID;
      cfg_legal_c = 1'b0;
    end else if (cls_vtype_free) begin
      // Whole-register moves and vset do not depend on vtype.
      reason_c = RSN_OK;
      cfg_legal_c = 1'b1;
    end else if (!vtype_legal_c) begin
      reason_c = vtype_reason_c;
      cfg_legal_c = 1'b0;
    end else if (sew_l < $signed({2'b0, cls_min_sew})) begin
      // The family does not exist at this SEW (e.g. no 8-bit vector FP).
      reason_c = RSN_EEW_RANGE;
      cfg_legal_c = 1'b0;
    end else if ((cls_dst_kind == 2'd0) && !dst_eew_ok) begin
      reason_c = RSN_EEW_RANGE;
      cfg_legal_c = 1'b0;
    end else if (!src_eew_ok || !dst_emul_ok || !src_emul_ok) begin
      reason_c = RSN_EMUL_RANGE;
      cfg_legal_c = 1'b0;
    end else if (mask_en_i && mask_dst_overlap_c) begin
      reason_c = RSN_MASK_DST_OVER;
      cfg_legal_c = 1'b0;
    end else if (!overlap_ok_c) begin
      reason_c = RSN_OVERLAP_SRC;
      cfg_legal_c = 1'b0;
    end else begin
      reason_c = RSN_OK;
      cfg_legal_c = 1'b1;
    end

`ifdef MOSAIC_VEC_MUTANT_ILLEGAL_ACCEPTED
    // NEGATIVE CONTROL: a widening configuration whose destination EMUL
    // exceeds 8 is accepted even though the matrix forbids it.
    if ((op_class_i == VOP_VWIDE) && (reason_c == RSN_EMUL_RANGE)) begin
      reason_c = RSN_OK;
      cfg_legal_c = 1'b1;
    end
`endif

    o_vtype_legal_o = vtype_legal_c;
    o_cfg_legal_o   = cfg_legal_c;
    o_illegal_o     = !cfg_legal_c;
    o_reason_o      = reason_c;
    o_sew_log2_o    = sew_l[2:0];
    o_lmul_exp_o    = lmul_e[3:0];
    o_emul_src_exp_o = src_emul_e[3:0];
    o_emul_dst_exp_o = dst_emul_e[3:0];
    o_elem_count_o  = elem_count_c;
    o_vlen_o        = VL_W'(VLEN);

`ifdef MOSAIC_VEC_MUTANT_LANE_VLEN
    // NEGATIVE CONTROL: the runtime lane quota leaks into the architectural
    // VLEN. The lane count must only change throughput, never VLEN.
    o_vlen_o = VL_W'(VLEN) + VL_W'(lane_count_i);
`endif

    o_vlenb_o       = 8'(VLEN / 8);
    o_lane_count_o  = lane_count_i;
    o_class_count_o = 8'(VOP_COUNT);
  end

  // ------------------------------------------------------ contiguous prefix
  // The count of consecutive set bits from element 0 -- the committed prefix,
  // and the restart point after a fault. Kept separate from the bitmap's
  // population count: an element may complete out of order and still not be
  // restart-safe.
  always_comb begin
    prefix_c = '0;
    for (int unsigned i = 0; i < VLEN; i++) begin
      if (bitmap_q[i] && (prefix_c == VL_W'(i))) begin
        prefix_c = prefix_c + VL_W'(1);
      end
    end
  end

  // The bitmap describes validated producer packets, not masked-off coverage.
  // Accumulate the whole cycle before updating state so concurrent completions
  // cannot lose bitmap bits or counter increments. Repeated indices count once.
  logic [VLEN-1:0] done_bitmap_c;
  logic [VL_W-1:0] done_count_c;
  always_comb begin
    done_bitmap_c = '0;
    done_count_c  = '0;
    for (int unsigned p = 0; p < PACKETS; p++) begin
      if (elem_done_valid_i[p] && valid_q && !fault_valid_q &&
          (int'(elem_done_index_i[p*IDX_W +: IDX_W]) < int'(VLEN))) begin
        if (!bitmap_q[elem_done_index_i[p*IDX_W +: IDX_W]] &&
            !done_bitmap_c[elem_done_index_i[p*IDX_W +: IDX_W]]) begin
          done_bitmap_c[elem_done_index_i[p*IDX_W +: IDX_W]] = 1'b1;
          done_count_c = done_count_c + VL_W'(1);
        end
      end
    end
  end

  // ----------------------------------------------------------- descriptor FSM
  assign alloc_ready_o = (!valid_q) || release_i;

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      // Reset has a defined effect: an in-flight macro is squashed and leaves
      // no partial bitmap, no identity and no counters behind.
      valid_q          <= 1'b0;
      macro_rob_index_q <= '0;
      macro_rob_gen_q   <= '0;
      macro_uop_index_q <= '0;
      vtype_q          <= 64'd0;
      vl_q             <= '0;
      vstart_q         <= '0;
      vd_q             <= 5'd0;
      mask_ver_q       <= 4'd0;
      bitmap_q         <= '0;
      done_ctr_q       <= '0;
      fault_valid_q    <= 1'b0;
      fault_elem_q     <= '0;
      fault_code_q     <= 4'd0;
      alloc_ctr_q      <= 16'd0;
      release_ctr_q    <= 16'd0;
    end else begin
      if (release_i) begin
        valid_q       <= 1'b0;
        bitmap_q      <= '0;
        done_ctr_q    <= '0;
        fault_valid_q <= 1'b0;
        release_ctr_q <= release_ctr_q + 16'd1;
      end
      for (int unsigned i = 0; i < VLEN; i++) begin
        if (done_bitmap_c[i]) bitmap_q[i] <= 1'b1;
      end
      if (|done_bitmap_c) done_ctr_q <= done_ctr_q + done_count_c;
`ifdef MOSAIC_VEC_MUTANT_LOSE_PROGRESS
      // NEGATIVE CONTROL: every element completion is dropped from the bitmap,
      // so the descriptor loses progress and a restart would redo committed
      // elements -- or, worse, never see the prefix advance.
      begin
        bitmap_q   <= bitmap_q;
        done_ctr_q <= done_ctr_q;
      end
`endif
      if (fault_valid_i && valid_q && !fault_valid_q) begin
        fault_valid_q <= 1'b1;
        fault_elem_q  <= fault_elem_i;
        fault_code_q  <= fault_code_i;
      end else if (fault_clear_i && valid_q) begin
        // A restart consumes the recorded fault without disturbing the bitmap,
        // so the committed prefix survives into the re-execution.  A same-cycle
        // new fault takes precedence, which is why this is the `else`.
        fault_valid_q <= 1'b0;
        fault_elem_q  <= '0;
        fault_code_q  <= 4'd0;
      end
      if (alloc_valid_i && alloc_ready_o) begin
        // The allocate is last so that a same-cycle release-and-allocate
        // installs the new macro; the ordering is stated, not incidental.
        valid_q           <= 1'b1;
        macro_rob_index_q <= alloc_rob_index_i;
        macro_rob_gen_q   <= alloc_rob_gen_i;
        macro_uop_index_q <= alloc_uop_index_i;
        vtype_q           <= alloc_vtype_i;
        vl_q              <= alloc_vl_i;
        vstart_q          <= alloc_vstart_i;
        vd_q              <= alloc_vd_i;
        mask_ver_q        <= alloc_mask_ver_i;
        bitmap_q          <= '0;
        done_ctr_q        <= '0;
        fault_valid_q     <= 1'b0;
        alloc_ctr_q       <= alloc_ctr_q + 16'd1;
      end
    end
  end

  assign o_valid_o            = valid_q;
  assign o_macro_rob_index_o  = macro_rob_index_q;
  assign o_macro_rob_gen_o    = macro_rob_gen_q;
  assign o_macro_uop_index_o  = macro_uop_index_q;
  assign o_vtype_o            = vtype_q;
  assign o_vl_o               = vl_q;
  assign o_vstart_o           = vstart_q;
  assign o_vd_o               = vd_q;
  assign o_mask_ver_o         = mask_ver_q;
  assign o_elem_bitmap_o      = bitmap_q;
  assign o_prefix_o           = prefix_c;
  assign o_elems_done_ctr_o   = done_ctr_q;
  assign o_fault_valid_o      = fault_valid_q;
  assign o_fault_elem_o       = fault_elem_q;
  assign o_fault_code_o       = fault_code_q;
  assign o_accepting_elems_o  = valid_q && !fault_valid_q;
  // One macro identity, one descriptor entry: this must never scale with the
  // element count.
  assign o_rob_entries_used_o = valid_q ? 8'd1 : 8'd0;
  assign o_alloc_ctr_o        = alloc_ctr_q;
  assign o_release_ctr_o      = release_ctr_q;

endmodule : mosaic_vec_desc

`default_nettype wire
`resetall
