// ============================================================================
// mosaic_fp_unit -- the shared floating-point unit at the integration boundary
// (work package I-050).
//
// ------------------------------------------------------------------ what it is
//
// I-049 delivered `mosaic_fpu`: a self-contained F/D datapath behind a tagged
// request/response handshake that produces a value and the operation's five
// `fflags` ({NV,DZ,OF,UF,NX}). It holds no architectural state. This module is
// the integration that turns that datapath into a core resource:
//
//   * it consumes a *speculative* grant from cluster 0 -- the same shape the
//     shared MUL/DIV unit consumes -- so the FP operation executes as soon as
//     its sources are ready, out of order with respect to retirement;
//   * it applies the *register-file* rules I-049 explicitly left to its
//     consumer: a single-precision operand that is not NaN-boxed is treated as
//     a NaN, and a single-precision result is NaN-boxed on the way out;
//   * it resolves the instruction's rm field against the architectural
//     `frm` (fcsr[7:5]) when the encoding says "dynamic";
//   * it produces an ordinary `wb_event_t` completion, so the value reaches the
//     physical register file, the wakeup network and the ROB exactly as an ALU
//     or MUL/DIV result does -- and it carries the operation's `fflags` beside
//     the completion for the core to record against the ROB entry.
//   * it instantiates MOSAIC_FP_UNITS independent `mosaic_fpu` engines per
//     mosaic_core instance, with one destination owner per engine. The existing
//     single request/WB interfaces use fair arbitration; a stalled WB winner
//     remains selected until consumption or flush. This is an execution-count
//     knob, not an increase in request or writeback port width.
//
// ------------------------------------------------- why the flags ride beside
//
// The card's precise-`fflags` rule is that an operation's flags become
// architectural only when the operation commits, in program order, and a
// squashed operation contributes nothing. This module produces the flags of a
// *speculative* execution; it never writes `fflags`. The core records the five
// bits against the ROB slot when the completion is taken, and merges them into
// fcsr at retire. So an FP operation that is executed and then squashed has
// produced its flags and they are discarded with its ROB entry -- which is
// exactly the property the case's wrong-path phase requires, and the property
// the mutant MOSAIC_CORE_MUTANT_FFLAGS_EARLY removes.
//
// ---------------------------------------------------------------- NaN-boxing
//
// Registers are 64 bits for both formats. A single-precision value is
// NaN-boxed: bits 63:32 are all ones. The rule this module implements, from the
// F extension:
//
//   * a single-precision *operand* whose upper 32 bits are not all ones is
//     treated as the canonical quiet NaN (the ISA permits any NaN handling that
//     is consistent; this build treats it as a quiet NaN, which is why it raises
//     no NV by itself);
//   * a single-precision *result* is written with the upper 32 bits set to all
//     ones, so every value this machine writes to an f-register is boxed.
//
// `fmv.w.x` is where the two rules meet: as an instruction it writes an
// f-register, so its result is boxed; asked to move an unboxed source it copies
// the canonical NaN's low half, because the source rule ran first.
// ============================================================================

`default_nettype none
`resetall
`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*wb_hi16_o*"
lint_off -rule PINMISSING -file "*" -match "*wb_fp80_cc_o*"
lint_off -rule PINMISSING -file "*" -match "*wb_is_fp80_o*"
lint_off -rule PINMISSING -file "*" -match "*wb_is_int_borrow_o*"
`verilog
`endif

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
`include "mosaic_pkg.sv"
`include "mosaic_uop_pkg.sv"

localparam int unsigned FPU_IDX_W   = mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX;
localparam int unsigned FPU_RGEN_W  = mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN;
localparam int unsigned FPU_UOP_W   = mosaic_id_pkg::MOSAIC_ID_W_UOP_INDEX;
localparam int unsigned FPU_TAG_W   = mosaic_id_pkg::MOSAIC_ID_W_PRF_TAG;
localparam int unsigned FPU_PGEN_W  = mosaic_id_pkg::MOSAIC_ID_W_PRF_GEN;
localparam int unsigned FPU_IGEN_W  = mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W;
localparam int unsigned FPU_XLEN    = mosaic_cfg_pkg::MOSAIC_XLEN;
// I-064: the hart field width of the completion identity.
localparam int unsigned FPU_HART_W  = mosaic_id_pkg::MOSAIC_ID_W_HART;
localparam int unsigned FPU_ROB_N   = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES;
localparam int unsigned FPU_OCC_W   = $clog2(FPU_ROB_N + 1);

// The canonical single-precision quiet NaN, in the low half of the register.
localparam logic [31:0] FPU_CANON_NAN_S    = 32'h7FC0_0000;
// The canonical half-precision quiet NaN, in the low 16 bits of the register.
localparam logic [15:0] FPU_CANON_NAN_H    = 16'h7E00;
// The canonical BF16 quiet NaN (Zfbfmin), in the low 16 bits of the register.
localparam logic [15:0] FPU_CANON_NAN_BF16 = 16'h7FC0;
// A NaN-boxed value: the box is all ones above the format's own bits.
localparam logic [47:0] FPU_BOX_H          = 48'hFFFF_FFFF_FFFF;

module mosaic_fp_unit #(
    // The hart this unit belongs to (I-064), carried in the completion identity.
    parameter int unsigned HART_ID       = 0,
    parameter bit          FAST_DIV_SQRT = 1'b0,
    // Wave 13C-1: enable the 3-stage pipelined unified FMA datapath by default.
    parameter bit          PIPE_FMA      = 1'b1,
    // Wave 15A-3: enable the deep-pipelined FMA datapath on W4+ cores.
    parameter bit          PIPE_FMA_DEEP = 1'b0,
    // W4 v3.1 Phase 3A: Native x87 FP80 shared FPU & integer borrow enable.
    parameter bit          FP80_EN       = 1'b0
) (
    input  logic                            clk,
    input  logic                            rst,

    // ------------------------------------------- request from cluster 0
    input  logic                            req_valid,
    output logic                            req_ready,
    input  mosaic_pkg::fp_op_e              req_op,
    input  logic                            req_fmt,        // 1 = single
    input  logic [2:0]                      req_rm,
    input  logic                            req_dst_fp,
    input  logic                            req_src1_fp,
    input  logic                            req_src2_fp,
    input  logic                            req_iw,
    input  logic                            req_is,
    input  logic [FPU_XLEN-1:0]             req_a,
    input  logic [FPU_XLEN-1:0]             req_b,
    input  logic [FPU_XLEN-1:0]             req_c,          // rs3 for the FMA family
    input  logic [FPU_IDX_W-1:0]            req_rob_index,
    input  logic [FPU_RGEN_W-1:0]           req_rob_gen,
    input  logic [FPU_UOP_W-1:0]            req_uop_index,
    input  logic [FPU_TAG_W-1:0]            req_dst_tag,
    input  logic [FPU_IGEN_W-1:0]           req_dst_gen,

    // The architectural fcsr.frm, for an instruction whose rm field says
    // "dynamic" (111).
    input  logic [2:0]                      frm_i,

    // A redirect or trap: cancel the operation in flight and any completed
    // result not yet taken.
    input  logic                            flush_i,

    // --------------------------------------------- completion (writeback port)
    output mosaic_uop_pkg::wb_event_t       wb_ev,
    output logic                            wb_valid,
    input  logic                            wb_ready,
    // The executed operation's flags, valid with `wb_valid`. The core records
    // them against the ROB entry; this unit never writes fcsr.
    output logic [4:0]                      wb_fflags,
    // "The completed operation was a floating-point instruction that modifies
    // FP state" -- the mstatus.FS dirty predicate, carried with the completion.
    output logic                            wb_modifies_fs,

    // ------------------------------------------------------------- evidence
    output logic                            o_busy,
    output logic [31:0]                     o_issue_ctr,
    output logic [31:0]                     o_commit_ctr,
    output logic [31:0]                     o_flags_ctr,
    input  logic                            pflush_valid_i   = 1'b0,
    input  logic [FPU_IDX_W-1:0]            pflush_head_i    = '0,
    input  logic [FPU_OCC_W-1:0]            pflush_keep_i    = '0,
    input  logic                            fast_div_en_i    = 1'b1,
    input  logic                            req_fmt_ext_en_i = 1'b0,
    input  logic [1:0]                      req_fmt_ext_i    = 2'd0,
    // W4 v3.1 Phase 3A: Native x87 FP80 narrow bypass & idle Int64 borrow ports
    // (all inputs default to 0 / 2'b11 so legacy callers need zero edits).
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                            req_fp80_en_i        = 1'b0,
    input  logic [15:0]                     req_a_hi16_i         = 16'd0,
    input  logic [15:0]                     req_b_hi16_i         = 16'd0,
    input  logic [15:0]                     req_c_hi16_i         = 16'd0,
    input  logic [1:0]                      req_fp80_pc_i        = 2'b11,
    input  logic [1:0]                      req_fp80_aux_op_i    = 2'd0,
    input  logic                            req_fp80_to_narrow_i = 1'b0,
    input  logic                            req_int_borrow_en_i  = 1'b0,
    input  logic [2:0]                      req_int_borrow_op_i  = 3'd0,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [15:0]                     wb_hi16_o,
    output logic [3:0]                      wb_fp80_cc_o,
    output logic                            wb_is_fp80_o,
    output logic                            wb_is_int_borrow_o
);

  // Format classification for NaN-boxing across D (0), S (1), H (2 / Zfh), and
  // BF16 (3 / Zfbfmin). When `req_fmt_ext_en_i == 1'b0`, every existing F/D/
  // Zfhmin/Zfa operation resolves identically to legacy behavior.
  function automatic logic op_is_narrow16_op(input mosaic_pkg::fp_op_e op);
    op_is_narrow16_op = (op == mosaic_pkg::FP_DIV_H)   ||
                        (op == mosaic_pkg::FP_SQRT_H)  ||
                        (op == mosaic_pkg::FP_MADD_H)  ||
                        (op == mosaic_pkg::FP_MSUB_H)  ||
                        (op == mosaic_pkg::FP_NMADD_H) ||
                        (op == mosaic_pkg::FP_NMSUB_H);
  endfunction

  function automatic logic op_half_src(input mosaic_pkg::fp_op_e op,
                                       input logic               ext_en,
                                       input logic [1:0]         ext_fmt);
    logic is_ext16, is_bf16;
    begin
      is_ext16 = ext_en && ext_fmt[1]; // 2'd2 (H) or 2'd3 (BF16)
      is_bf16  = ext_en && (ext_fmt == 2'd3);
      if ((op == mosaic_pkg::FP_CVT_H_S) || (op == mosaic_pkg::FP_CVT_H_D) ||
          (op == mosaic_pkg::FP_CVT_F_F_ROD) || (op == mosaic_pkg::FP_CVTMOD)) begin
        op_half_src = 1'b0;
      end else if (op == mosaic_pkg::FP_CVT_FS) begin
        op_half_src = 1'b0;
      end else if (op == mosaic_pkg::FP_CVT_SF) begin
        op_half_src = is_bf16;
      end else begin
        op_half_src = (op == mosaic_pkg::FP_CVT_S_H) ||
                      (op == mosaic_pkg::FP_CVT_D_H) ||
                      (op == mosaic_pkg::FP_MV_X_H)  ||
                      op_is_narrow16_op(op)          ||
                      is_ext16;
      end
    end
  endfunction

  function automatic logic op_half_dst(input mosaic_pkg::fp_op_e op,
                                       input logic               ext_en,
                                       input logic [1:0]         ext_fmt);
    logic is_ext16, is_bf16;
    begin
      is_ext16 = ext_en && ext_fmt[1];
      is_bf16  = ext_en && (ext_fmt == 2'd3);
      if ((op == mosaic_pkg::FP_CVT_S_H) || (op == mosaic_pkg::FP_CVT_D_H) ||
          (op == mosaic_pkg::FP_CVT_F_F_ROD) || (op == mosaic_pkg::FP_CVTMOD)) begin
        op_half_dst = 1'b0;
      end else if (op == mosaic_pkg::FP_CVT_SF) begin
        op_half_dst = 1'b0;
      end else if (op == mosaic_pkg::FP_CVT_FS) begin
        op_half_dst = is_bf16;
      end else begin
        op_half_dst = (op == mosaic_pkg::FP_CVT_H_S) ||
                      (op == mosaic_pkg::FP_CVT_H_D) ||
                      (op == mosaic_pkg::FP_MV_H_X)  ||
                      op_is_narrow16_op(op)          ||
                      is_ext16;
      end
    end
  endfunction

  function automatic logic op_single_src(input mosaic_pkg::fp_op_e op,
                                         input logic               fmt,
                                         input logic               ext_en,
                                         input logic [1:0]         ext_fmt);
    if (op == mosaic_pkg::FP_CVT_H_S) begin
      op_single_src = 1'b1;
    end else if (op == mosaic_pkg::FP_CVT_H_D) begin
      op_single_src = 1'b0;
    end else if (op == mosaic_pkg::FP_CVT_FS) begin
      op_single_src = ext_en && (ext_fmt == 2'd3);
    end else if (op == mosaic_pkg::FP_CVT_SF) begin
      op_single_src = !(ext_en && (ext_fmt == 2'd3));
    end else if (ext_en) begin
      op_single_src = (ext_fmt == 2'd1);
    end else begin
      op_single_src = fmt;
    end
  endfunction

  function automatic logic op_single_dst(input mosaic_pkg::fp_op_e op,
                                         input logic               fmt,
                                         input logic               ext_en,
                                         input logic [1:0]         ext_fmt);
    if (op == mosaic_pkg::FP_CVT_S_H) begin
      op_single_dst = 1'b1;
    end else if (op == mosaic_pkg::FP_CVT_D_H) begin
      op_single_dst = 1'b0;
    end else if (op == mosaic_pkg::FP_CVT_SF) begin
      op_single_dst = ext_en && (ext_fmt == 2'd3);
    end else if (op == mosaic_pkg::FP_CVT_FS) begin
      op_single_dst = !(ext_en && (ext_fmt == 2'd3));
    end else if (ext_en) begin
      op_single_dst = (ext_fmt == 2'd1);
    end else begin
      op_single_dst = fmt;
    end
  endfunction

  // The four R4 fused multiply-add forms, single/double/half/bf16. An FMA is
  // the only operation that consumes the third operand, and its rs3 is always
  // an FP register, so the third operand's boxing is decided by this predicate.
  function automatic logic op_is_fma(input mosaic_pkg::fp_op_e op);
    op_is_fma = (op == mosaic_pkg::FP_MADD)    || (op == mosaic_pkg::FP_MSUB)    ||
                (op == mosaic_pkg::FP_NMADD)   || (op == mosaic_pkg::FP_NMSUB)   ||
                (op == mosaic_pkg::FP_MADD_H)  || (op == mosaic_pkg::FP_MSUB_H)  ||
                (op == mosaic_pkg::FP_NMADD_H) || (op == mosaic_pkg::FP_NMSUB_H);
  endfunction
  function automatic logic op_half_src3(input mosaic_pkg::fp_op_e op,
                                        input logic               ext_en,
                                        input logic [1:0]         ext_fmt);
    op_half_src3 = (op == mosaic_pkg::FP_MADD_H)  || (op == mosaic_pkg::FP_MSUB_H) ||
                   (op == mosaic_pkg::FP_NMADD_H) || (op == mosaic_pkg::FP_NMSUB_H) ||
                   (ext_en && ((ext_fmt == 2'd2) || (ext_fmt == 2'd3)));
  endfunction
  // Boxing classification of the internal vector-operation helpers
  // (FP_CVT_F_F_ROD / FP_REC7 / FP_RSQRT7, fp_op_e 44..46): they carry no
  // scalar encoding, so this integration boundary never issues them and they
  // are deliberately absent from every predicate above.

  // ------------------------------------------------------- operand boxing
  // A narrow FP operand that is not NaN-boxed is the canonical quiet NaN for
  // its format (0x7FC0_0000 for S, 0x7E00 for H, 0x7FC0 for BF16). An integer
  // operand (a conversion's source) is never touched.
  function automatic logic [63:0] unbox(input logic [63:0] v,
                                        input logic        is_fp,
                                        input logic        is_single,
                                        input logic        is_half,
                                        input logic        is_bf16);
    begin
`ifdef MOSAIC_CORE_MUTANT_FP_NO_UNBOX
      // MUTANT (control for CASE=fp.precise_flags_and_boxing): the NaN-boxing
      // operand rule is not applied, so a narrow operand whose box bits are not
      // all ones is treated as a number instead of the canonical quiet NaN.
      unbox = v;
`else
      unbox = v;
      if (is_fp && is_half) begin
        if (v[63:16] != FPU_BOX_H) begin
          unbox = {FPU_BOX_H, is_bf16 ? FPU_CANON_NAN_BF16 : FPU_CANON_NAN_H};
        end
      end else if (is_fp && is_single && (v[63:32] != 32'hFFFF_FFFF)) begin
        unbox = {32'h0000_0000, FPU_CANON_NAN_S};
      end
`endif
    end
  endfunction

  // A narrow result is boxed: the bits above the format's own are all ones.
  function automatic logic [63:0] box(input logic [63:0] v,
                                      input logic     dst_fp,
                                      input logic     fmt,
                                      input logic     is_half);
    begin
`ifdef MOSAIC_CORE_MUTANT_FP_NO_BOX
      // MUTANT (control for CASE=fp.precise_flags_and_boxing): a narrow result
      // is NOT NaN-boxed, so the machine writes an f-register whose box bits are
      // not all ones -- a value the register-file rule itself would then read
      // back as the canonical NaN.
      box = v;
`else
      box = v;
      if (dst_fp && is_half) begin
        box = {FPU_BOX_H, v[15:0]};
      end else if (dst_fp && fmt) begin
        box = {32'hFFFF_FFFF, v[31:0]};
      end
`endif
    end
  endfunction

  // ---------------------------------------------------------- rm resolution
  // rm = 111 is the dynamic mode: the instruction takes fcsr.frm. The I-049 unit
  // already treats the reserved modes 101/110 as RNE; the only field this
  // integration has to resolve is the dynamic one.
  logic [2:0] rm_eff;
  always_comb begin
    rm_eff = (req_rm == 3'b111) ? frm_i : req_rm;
  end

  logic [63:0] a_eff, b_eff, c_eff;
  logic        src_single_c, src_half_c, src3_half_c, src_bf16_c;
  logic        dst_single_c, dst_half_c;
  logic        int_borrow_eff_c, fp80_eff_c, fp80_pack_c, fp80_get_hi16_c;
  logic        fp80_src_narrow_c, fp80_dst_eff_c;
  logic [1:0]  fp80_aux_to_fpu_c;
  always_comb begin
    int_borrow_eff_c  = FP80_EN && req_int_borrow_en_i;
    fp80_eff_c        = FP80_EN && !int_borrow_eff_c && req_fp80_en_i;
    fp80_pack_c       = fp80_eff_c && (req_op == mosaic_pkg::FP_MV_W);
    fp80_get_hi16_c   = fp80_eff_c && (req_op == mosaic_pkg::FP_MV_X) &&
                        (req_fp80_aux_op_i == 2'd1);
    fp80_src_narrow_c = fp80_eff_c && (req_fp80_aux_op_i == 2'd3) && !req_fp80_to_narrow_i;
    fp80_dst_eff_c    = fp80_eff_c && req_dst_fp &&
                        !((req_fp80_aux_op_i == 2'd3) && req_fp80_to_narrow_i);
    fp80_aux_to_fpu_c = fp80_get_hi16_c ? 2'd0 : req_fp80_aux_op_i;

    src_single_c = op_single_src(req_op, req_fmt, req_fmt_ext_en_i, req_fmt_ext_i);
    src_half_c   = op_half_src(req_op, req_fmt_ext_en_i, req_fmt_ext_i);
    src3_half_c  = op_half_src3(req_op, req_fmt_ext_en_i, req_fmt_ext_i);
    src_bf16_c   = req_fmt_ext_en_i && (req_fmt_ext_i == 2'd3);
    dst_single_c = op_single_dst(req_op, req_fmt, req_fmt_ext_en_i, req_fmt_ext_i);
    dst_half_c   = op_half_dst(req_op, req_fmt_ext_en_i, req_fmt_ext_i);

    if (int_borrow_eff_c || (fp80_eff_c && !fp80_src_narrow_c)) begin
      a_eff = req_a;
      b_eff = req_b;
      c_eff = req_c;
    end else begin
      a_eff = unbox(req_a, req_src1_fp, src_single_c, src_half_c, src_bf16_c);
      b_eff = unbox(req_b, req_src2_fp, src_single_c, src_half_c, src_bf16_c);
      // rs3 is only read by the FMA family, and it is always an FP register
      // there; for every other operation the port is ignored.
      c_eff = unbox(req_c, op_is_fma(req_op), src_single_c, src3_half_c, src_bf16_c);
    end
  end

  // ------------------------------------------------------------ the datapath
  // A redirect or trap cancels the operation in flight and invalidates the
  // latched destination identity, so a squashed operation publishes no
  // writeback. MOSAIC_CORE_MUTANT_FP_SQUASH_WRITES removes that cancellation:
  // the operation completes after the squash and its (now stale) completion is
  // published to the register file.
`ifdef MOSAIC_CORE_MUTANT_FP_SQUASH_WRITES
  localparam logic FPU_FLUSH_ENABLE = 1'b0;
`else
  localparam logic FPU_FLUSH_ENABLE = 1'b1;
`endif
  logic        flush_eff;
  assign flush_eff = flush_i && FPU_FLUSH_ENABLE;

  // Each generated engine is strictly FIFO (in-order completion), owning up to
  // FP_SLOTS concurrent in-flight operations. When PIPE_FMA_DEEP=1 (FP_SLOTS=16,
  // 11-stage global-stall pipeline), a zero-shift non-compacting circular FIFO
  // eliminates the 16-stage serial wr_idx adder and 16:1 dynamic mux cascade
  // (head/tail advance via O(log 16) balanced priority trees across pflush).
  // When !PIPE_FMA_DEEP (FP_SLOTS=1 or 4), a tiny gated slot table preserves
  // elastic 3-stage behavior identically.
  localparam int unsigned FP_ENGINES = mosaic_cfg_pkg::MOSAIC_FP_UNITS;
  localparam int unsigned ENGINE_W   = (FP_ENGINES > 1) ? $clog2(FP_ENGINES) : 1;
  localparam int unsigned FP_SLOTS   = PIPE_FMA_DEEP ? 16 : (PIPE_FMA ? 4 : 1);

  typedef struct packed {
    logic [FPU_TAG_W-1:0]      tag;
    logic [FPU_IGEN_W-1:0]     gen;
    logic [FPU_IDX_W-1:0]      rob_index;
    logic                      fp;
    logic                      fmt;
    logic                      half_fmt;
    logic                      x0;
    logic                      is_fp80_dst;
    logic                      is_int_borrow;
    logic                      is_fp80_pack;
    logic                      is_fp80_get_hi16;
    logic [15:0]               pack_hi16;
  } destination_t;

  function automatic logic FpuRobIsYounger(input logic [FPU_IDX_W-1:0] idx);
    logic [FPU_OCC_W-1:0] dist_v;
    if (idx >= pflush_head_i) dist_v = FPU_OCC_W'(idx) - FPU_OCC_W'(pflush_head_i);
    else                      dist_v = (FPU_OCC_W'(FPU_ROB_N) - FPU_OCC_W'(pflush_head_i)) + FPU_OCC_W'(idx);
    FpuRobIsYounger = pflush_valid_i && (dist_v >= pflush_keep_i);
  endfunction

  // 4-stage barrel right-rotate on 16 bits: out[d] = v[(sh + d) % 16].
  function automatic logic [15:0] fpu_rotr16(input logic [15:0] v, input logic [3:0] sh);
    logic [15:0] s1, s2, s3;
    s1         = sh[3] ? {v[7:0],  v[15:8]}  : v;
    s2         = sh[2] ? {s1[3:0], s1[15:4]} : s1;
    s3         = sh[1] ? {s2[1:0], s2[15:2]} : s2;
    fpu_rotr16 = sh[0] ? {s3[0],   s3[15:1]} : s3;
  endfunction

  // O(log 16) balanced binary tree lowest-set-bit encoder (returns 0..15).
  function automatic logic [3:0] fpu_ring_lsb16(input logic [15:0] m);
    logic [7:0] v1, p1;
    logic [3:0] v2;
    logic [1:0] p2 [4];
    logic       v3_lo;
    logic [2:0] p3 [2];
    for (int i = 0; i < 8; i++) begin
      v1[i] = m[2*i] | m[2*i + 1];
      p1[i] = ~m[2*i];
    end
    for (int i = 0; i < 4; i++) begin
      v2[i] = v1[2*i] | v1[2*i + 1];
      p2[i] = v1[2*i] ? {1'b0, p1[2*i]} : {1'b1, p1[2*i + 1]};
    end
    for (int i = 0; i < 2; i++) begin
      p3[i] = v2[2*i] ? {1'b0, p2[2*i]} : {1'b1, p2[2*i + 1]};
    end
    v3_lo          = v2[0] | v2[1];
    fpu_ring_lsb16 = v3_lo ? {1'b0, p3[0]} : {1'b1, p3[1]};
  endfunction

  // O(log 16) balanced binary tree highest-set-bit encoder (returns 0..15).
  function automatic logic [3:0] fpu_ring_msb16(input logic [15:0] m);
    logic [7:0] v1, p1;
    logic [3:0] v2;
    logic [1:0] p2 [4];
    logic       v3_hi;
    logic [2:0] p3 [2];
    for (int i = 0; i < 8; i++) begin
      v1[i] = m[2*i + 1] | m[2*i];
      p1[i] = m[2*i + 1];
    end
    for (int i = 0; i < 4; i++) begin
      v2[i] = v1[2*i + 1] | v1[2*i];
      p2[i] = v1[2*i + 1] ? {1'b1, p1[2*i + 1]} : {1'b0, p1[2*i]};
    end
    for (int i = 0; i < 2; i++) begin
      p3[i] = v2[2*i + 1] ? {1'b1, p2[2*i + 1]} : {1'b0, p2[2*i]};
    end
    v3_hi          = v2[3] | v2[2];
    fpu_ring_msb16 = v3_hi ? {1'b1, p3[1]} : {1'b0, p3[0]};
  endfunction

  destination_t          engine_head_dst [FP_ENGINES];
  logic [FP_ENGINES-1:0] alloc_avail;
  logic [FP_ENGINES-1:0] wb_slot_hit;
  logic [FP_ENGINES-1:0] fpu_req_ready, fpu_res_valid, fpu_res_ready;
  logic [FP_ENGINES-1:0] fpu_req_valid, fpu_busy;
  logic [63:0] fpu_res_data [FP_ENGINES];
  logic [15:0] fpu_res_hi16 [FP_ENGINES];
  logic [3:0]  fpu_res_fp80_cc [FP_ENGINES];
  logic [4:0] fpu_res_fflags [FP_ENGINES];
  logic [FPU_IDX_W-1:0] fpu_res_idx [FP_ENGINES];
  logic [FPU_RGEN_W-1:0] fpu_res_gen [FP_ENGINES];
  logic [FPU_UOP_W-1:0] fpu_res_uop [FP_ENGINES];

  logic [ENGINE_W-1:0] req_rr_q, res_rr_q;
  logic [ENGINE_W-1:0] req_sel, res_sel, res_hold_q;
  logic req_sel_valid, res_sel_valid, res_hold_valid_q;
  logic req_fire, wb_fire;

  function automatic logic [ENGINE_W-1:0] next_engine(
      input logic [ENGINE_W-1:0] engine);
    next_engine = (engine == ENGINE_W'(FP_ENGINES - 1)) ?
                  '0 : engine + ENGINE_W'(1);
  endfunction

  // Deterministic round-robin admission advances only on a real acceptance.
  // With PIPE_FMA=1, each engine sustains 1-op/cycle admission whenever its
  // pipeline and 4-slot FIFO have space (at most 3 live ops in mosaic_fpu, so
  // alloc_avail is guaranteed high whenever fpu_req_ready is high).
  always_comb begin
    req_sel = '0;
    req_sel_valid = 1'b0;
    for (int unsigned offset = 0; offset < FP_ENGINES; offset++) begin
      int unsigned candidate;
      candidate = int'(req_rr_q) + offset;
      if (candidate >= FP_ENGINES) candidate = candidate - FP_ENGINES;
`ifdef MOSAIC_CORE_MUTANT_FP_EXTRA_ENGINE_DISABLED
      // Real resource control: only engine 0 can receive requests. No counter
      // is altered; a second independent operation must wait for engine 0.
      if (!req_sel_valid && (candidate == 0) &&
          fpu_req_ready[candidate] &&
          (alloc_avail[candidate] ||
           (!PIPE_FMA && fpu_res_valid[candidate] && fpu_res_ready[candidate]))) begin
`else
      if (!req_sel_valid && fpu_req_ready[candidate] &&
          (alloc_avail[candidate] ||
           (!PIPE_FMA && fpu_res_valid[candidate] && fpu_res_ready[candidate]))) begin
`endif
        req_sel = ENGINE_W'(candidate);
        req_sel_valid = 1'b1;
      end
    end
  end
  // Ready is state-only. Keep valid routing out of that combinational cone:
  // cluster valid is a consumed IQ grant and therefore depends on this ready.
  assign req_ready = req_sel_valid && !rst && !flush_eff && !pflush_valid_i;
  always_comb begin
    fpu_req_valid = '0;
    if (req_valid && req_ready) fpu_req_valid[req_sel] = 1'b1;
  end

  // A presented but stalled result locks its winner. Without this lock a new
  // completion earlier in the rotating order could replace the WB payload
  // while valid remains high. Every engine holds its own data/flags/identity.
  always_comb begin
    int unsigned candidate;
    candidate = 0;
    res_sel = res_hold_q;
    res_sel_valid = 1'b0;
    if (res_hold_valid_q) begin
      res_sel_valid = fpu_res_valid[res_hold_q] && wb_slot_hit[res_hold_q];
    end else begin
      res_sel = '0;
      for (int unsigned offset = 0; offset < FP_ENGINES; offset++) begin
        candidate = int'(res_rr_q) + offset;
        if (candidate >= FP_ENGINES) candidate = candidate - FP_ENGINES;
        if (!res_sel_valid && fpu_res_valid[candidate] && wb_slot_hit[candidate]) begin
          res_sel = ENGINE_W'(candidate);
          res_sel_valid = 1'b1;
        end
      end
    end
  end
  assign wb_valid = res_sel_valid && !rst && !flush_eff;
  always_comb begin
    fpu_res_ready = '0;
    if (wb_valid && wb_ready) fpu_res_ready[res_sel] = 1'b1;
  end

  assign req_fire = req_valid && req_ready;
  assign wb_fire = wb_valid && wb_ready;
  assign o_busy = |fpu_busy;

  generate
    for (genvar engine = 0; engine < FP_ENGINES; engine++) begin : g_fpu
      destination_t        dst_q [FP_SLOTS];
      logic [FP_SLOTS-1:0] dst_valid_q;
      logic [FP_SLOTS-1:0] slot_pflush;
      destination_t        new_dst_c;
      logic                req_fire_e_c;
      logic                pop_en_c;

      always_comb begin : new_dst_comb
        req_fire_e_c        = fpu_req_valid[engine] && fpu_req_ready[engine];
        pop_en_c            = fpu_res_valid[engine] && fpu_res_ready[engine] && wb_slot_hit[engine];
        new_dst_c           = '0;
        new_dst_c.tag       = req_dst_tag;
        new_dst_c.gen       = req_dst_gen;
        new_dst_c.rob_index = req_rob_index;
        new_dst_c.fp        = int_borrow_eff_c ? 1'b0 : req_dst_fp;
        new_dst_c.fmt       = dst_single_c;
        new_dst_c.half_fmt  = dst_half_c;
        // Tag 0 names no physical destination, but still owes the ROB a WB.
        new_dst_c.x0        = (req_dst_tag == {FPU_TAG_W{1'b0}});
        new_dst_c.is_fp80_dst      = fp80_dst_eff_c;
        new_dst_c.is_int_borrow    = int_borrow_eff_c;
        new_dst_c.is_fp80_pack     = fp80_pack_c;
        new_dst_c.is_fp80_get_hi16 = fp80_get_hi16_c;
        new_dst_c.pack_hi16        = fp80_pack_c ? req_b[15:0]
                                   : (fp80_get_hi16_c ? req_a_hi16_i : 16'd0);
      end

      if (PIPE_FMA_DEEP) begin : g_ring16
        // Non-compacting 16-slot circular FIFO: dst_q entries never shift!
        // Only the 16-bit dst_valid_q bitmap and 4-bit head_q/tail_q pointers
        // advance using O(log 16) balanced priority trees (eliminates the
        // 16-stage serial wr_idx adder + 16:1 dynamic mux cascade).
        logic [3:0]  head_q, tail_q;
        logic [15:0] alive_m_c, alive_rot_c, dst_valid_next_c;
        logic [3:0]  first_d_ge1_c, last_d_ge1_c, head_next_c, tail_next_c;
        logic        surv_rot0_c, any_ge1_c, any_surv_c, fifo_upd_c;

        always_comb begin : fifo_status_comb
          for (int unsigned s = 0; s < FP_SLOTS; s++) begin
            slot_pflush[s] = FPU_FLUSH_ENABLE && dst_valid_q[s] &&
                             FpuRobIsYounger(dst_q[s].rob_index);
          end
          alive_m_c           = dst_valid_q & ~slot_pflush;
          alive_rot_c         = fpu_rotr16(alive_m_c, head_q);
          alloc_avail[engine] = !dst_valid_q[tail_q];
          wb_slot_hit[engine] = alive_rot_c[0];
        end

        always_comb begin : fifo_next_comb
          surv_rot0_c   = alive_rot_c[0] && !pop_en_c;
          any_ge1_c     = |alive_rot_c[15:1];
          any_surv_c    = surv_rot0_c || any_ge1_c;
          first_d_ge1_c = fpu_ring_lsb16({alive_rot_c[15:1], 1'b0});
          last_d_ge1_c  = fpu_ring_msb16({alive_rot_c[15:1], 1'b0});

          for (int unsigned s = 0; s < FP_SLOTS; s++) begin
            dst_valid_next_c[s] = (alive_m_c[s] && !(pop_en_c && (4'(s) == head_q))) ||
                                  (req_fire_e_c && (4'(s) == tail_q));
          end

          if (any_surv_c) begin
            head_next_c = surv_rot0_c ? head_q : (head_q + first_d_ge1_c);
            if (pflush_valid_i && FPU_FLUSH_ENABLE) begin
              tail_next_c = head_q + (any_ge1_c ? last_d_ge1_c : 4'd0) + 4'd1;
            end else begin
              tail_next_c = req_fire_e_c ? (tail_q + 4'd1) : tail_q;
            end
          end else if (req_fire_e_c) begin
            head_next_c = tail_q;
            tail_next_c = tail_q + 4'd1;
          end else begin
            head_next_c = tail_q;
            tail_next_c = tail_q;
          end

          fifo_upd_c = req_fire_e_c || pop_en_c || (|slot_pflush);
        end

        assign engine_head_dst[engine] = dst_q[head_q];

        always_ff @(posedge clk) begin : dst_ctrl_ff
          if (rst || flush_eff) begin
            dst_valid_q <= '0;
            head_q      <= 4'd0;
            tail_q      <= 4'd0;
          end else if (fifo_upd_c) begin
            dst_valid_q <= dst_valid_next_c;
            head_q      <= head_next_c;
            tail_q      <= tail_next_c;
          end
        end

        always_ff @(posedge clk) begin : dst_table_ff
          if (rst) begin
            for (int unsigned s = 0; s < FP_SLOTS; s++) begin
              dst_q[s] <= '0;
            end
          end else if (req_fire_e_c) begin
            dst_q[tail_q] <= new_dst_c;
          end
        end
      end else begin : g_compact_small
        destination_t        dst_next_c [FP_SLOTS];
        logic [FP_SLOTS-1:0] dst_valid_next_c;
        logic                fifo_upd_c;

        always_comb begin : fifo_status_comb
          for (int unsigned s = 0; s < FP_SLOTS; s++) begin
            slot_pflush[s] = FPU_FLUSH_ENABLE && dst_valid_q[s] &&
                             FpuRobIsYounger(dst_q[s].rob_index);
          end
          alloc_avail[engine] = !dst_valid_q[FP_SLOTS - 1];
          wb_slot_hit[engine] = dst_valid_q[0] && !slot_pflush[0];
        end

        always_comb begin : fifo_next_comb
          int unsigned wr_idx;

          for (int unsigned s = 0; s < FP_SLOTS; s++) begin
            dst_valid_next_c[s] = 1'b0;
            dst_next_c[s]       = '0;
          end

          // Compact all surviving entries toward slot 0 (1 or 4 slots only).
          wr_idx = 0;
          for (int unsigned s = 0; s < FP_SLOTS; s++) begin
            logic pop_this;
            pop_this = (s == 0) && pop_en_c;
            if (dst_valid_q[s] && !slot_pflush[s] && !pop_this) begin
              dst_valid_next_c[wr_idx] = 1'b1;
              dst_next_c[wr_idx]       = dst_q[s];
              wr_idx                   = wr_idx + 1;
            end
          end

          if (req_fire_e_c && (wr_idx < FP_SLOTS)) begin
            dst_valid_next_c[wr_idx] = 1'b1;
            dst_next_c[wr_idx]       = new_dst_c;
          end

          fifo_upd_c = req_fire_e_c || pop_en_c || (|slot_pflush);
        end

        assign engine_head_dst[engine] = dst_q[0];

        always_ff @(posedge clk) begin : dst_table_ff
          if (rst || flush_eff) begin
            dst_valid_q <= '0;
            for (int unsigned s = 0; s < FP_SLOTS; s++) begin
              dst_q[s] <= '0;
            end
          end else if (fifo_upd_c) begin
            dst_valid_q <= dst_valid_next_c;
            for (int unsigned s = 0; s < FP_SLOTS; s++) begin
              dst_q[s] <= dst_next_c[s];
            end
          end
        end
      end

/* verilator lint_off PINCONNECTEMPTY */
      mosaic_fpu #(
          .FAST_DIV_SQRT (FAST_DIV_SQRT),
          .PIPE_FMA      (PIPE_FMA),
          .PIPE_FMA_DEEP (PIPE_FMA_DEEP),
          .ROB_N         (FPU_ROB_N),
          .FP80_EN       (FP80_EN)
      ) u_fpu (
          .clk_i            (clk),
          .rst_i            (rst),
          .req_valid_i      (fpu_req_valid[engine]),
          .req_ready_o      (fpu_req_ready[engine]),
          .req_op_i         (req_op),
          .req_fmt_i        (req_fmt),
          .req_rm_i         (rm_eff),
          .req_iw_i         (req_iw),
          .req_is_i         (req_is),
          .req_a_i          (a_eff),
          .req_b_i          (b_eff),
          .req_c_i          (c_eff),
          .req_rob_index_i  (req_rob_index),
          .req_rob_gen_i    (req_rob_gen),
          .req_uop_index_i  (req_uop_index),
          .flush_i          (flush_eff),
          .res_valid_o      (fpu_res_valid[engine]),
          .res_ready_i      (fpu_res_ready[engine]),
          .res_data_o       (fpu_res_data[engine]),
          .res_fflags_o     (fpu_res_fflags[engine]),
          .res_rob_index_o  (fpu_res_idx[engine]),
          .res_rob_gen_o    (fpu_res_gen[engine]),
          .res_uop_index_o  (fpu_res_uop[engine]),
          .o_busy           (fpu_busy[engine]),
          .o_latency_o      (),
          .o_iter           (),
          .o_accepted_ctr   (),
          .o_completed_ctr  (),
          .o_cancelled_ctr  (),
          .o_killed_res_ctr (),
          .fast_div_en_i    (fast_div_en_i),
          .req_fmt_ext_en_i (req_fmt_ext_en_i),
          .req_fmt_ext_i    (req_fmt_ext_i),
          .pflush_valid_i        (pflush_valid_i && FPU_FLUSH_ENABLE),
          .pflush_head_i         (pflush_head_i),
          .pflush_keep_i         (pflush_keep_i),
          .req_fp80_en_i         (fp80_eff_c),
          .req_a_hi16_i          (fp80_pack_c ? req_b[15:0] : req_a_hi16_i),
          .req_b_hi16_i          (req_b_hi16_i),
          .req_c_hi16_i          (req_c_hi16_i),
          .req_fp80_pc_i         (req_fp80_pc_i),
          .req_fp80_aux_op_i     (fp80_aux_to_fpu_c),
          .req_fp80_to_narrow_i  (req_fp80_to_narrow_i),
          .res_data_hi16_o       (fpu_res_hi16[engine]),
          .res_fp80_cc_o         (fpu_res_fp80_cc[engine]),
          .req_int_borrow_en_i   (int_borrow_eff_c),
          .req_int_borrow_op_i   (req_int_borrow_op_i)
      );
/* verilator lint_on PINCONNECTEMPTY */
    end
  endgenerate

  always_ff @(posedge clk) begin
    if (rst || flush_eff) begin
      req_rr_q         <= '0;
      res_rr_q         <= '0;
      res_hold_q       <= '0;
      res_hold_valid_q <= 1'b0;
    end else begin
      if (req_fire) req_rr_q <= next_engine(req_sel);
      if (wb_fire || (res_hold_valid_q && !(fpu_res_valid[res_hold_q] && wb_slot_hit[res_hold_q]))) begin
        if (wb_fire) res_rr_q <= next_engine(res_sel);
        res_hold_valid_q <= 1'b0;
      end else if (wb_valid) begin
        res_hold_q       <= res_sel;
        res_hold_valid_q <= 1'b1;
      end
    end
  end

  // All completion fields come from the same winning engine. Flags remain
  // speculative sideband; the core alone makes them architectural at retire.
  /* verilator lint_off UNUSEDSIGNAL */
  destination_t wb_dst;
  /* verilator lint_on UNUSEDSIGNAL */
  always_comb begin
`ifdef MOSAIC_CORE_MUTANT_FP_RESULT_IDENTITY
    // Real arbitration defect: a nonzero engine's result carries engine 0's
    // destination/format record instead of the record belonging to its winner.
    wb_dst = engine_head_dst[0];
`else
    wb_dst = engine_head_dst[res_sel];
`endif
    wb_ev = '0;
    wb_ev.id.hart      = FPU_HART_W'(HART_ID);
    wb_ev.id.rob_index = fpu_res_idx[res_sel];
    wb_ev.id.rob_gen   = fpu_res_gen[res_sel];
    wb_ev.id.uop_index = fpu_res_uop[res_sel];
    wb_ev.dst.tag      = wb_dst.tag;
    wb_ev.dst.gen      = {{(FPU_PGEN_W - FPU_IGEN_W){1'b0}}, wb_dst.gen};
    wb_ev.dst.x0       = wb_dst.x0;
    wb_ev.value_valid  = !wb_dst.x0;
    wb_ev.value        = wb_dst.is_int_borrow
                         ? fpu_res_data[res_sel]
                         : (wb_dst.is_fp80_get_hi16
                            ? {48'd0, wb_dst.pack_hi16}
                            : (wb_dst.is_fp80_dst
                               ? fpu_res_data[res_sel]
                               : box(fpu_res_data[res_sel], wb_dst.fp,
                                     wb_dst.fmt, wb_dst.half_fmt)));
    wb_fflags          = (wb_dst.is_int_borrow || wb_dst.is_fp80_pack || wb_dst.is_fp80_get_hi16)
                         ? 5'd0 : fpu_res_fflags[res_sel];
    wb_hi16_o          = wb_dst.is_fp80_pack
                         ? wb_dst.pack_hi16
                         : (wb_dst.is_fp80_dst ? fpu_res_hi16[res_sel] : 16'd0);
    wb_fp80_cc_o       = wb_dst.is_int_borrow ? 4'd0 : fpu_res_fp80_cc[res_sel];
    wb_is_fp80_o       = wb_dst.is_fp80_dst;
    wb_is_int_borrow_o = wb_dst.is_int_borrow;
  end

  assign wb_modifies_fs = !(wb_dst.is_int_borrow || wb_dst.is_fp80_get_hi16);

  // ---------------------------------------------------------------- evidence
  always_ff @(posedge clk) begin
    if (rst) begin
      o_issue_ctr  <= 32'd0;
      o_commit_ctr <= 32'd0;
      o_flags_ctr  <= 32'd0;
    end else begin
      if (req_valid && req_ready) begin
        o_issue_ctr <= o_issue_ctr + 32'd1;
      end
      if (wb_valid && wb_ready) begin
        o_commit_ctr <= o_commit_ctr + 32'd1;
      end
      if (wb_valid && wb_ready && (wb_fflags != 5'd0)) begin
        o_flags_ctr <= o_flags_ctr + 32'd1;
      end
    end
  end

endmodule : mosaic_fp_unit

`resetall
`default_nettype wire
