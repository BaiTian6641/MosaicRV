// ============================================================================
// mosaic_fpu -- Unified 3-Stage Pipelined FMA FPU (Wave 13C-1, Defect #7)
// supporting IEEE-754 FP64 (D), FP32 (S), full Zfh (FP16), Zfbfmin (BF16),
// mandatory Zfa + Zfhmin, and internal RVV 1.0 vector numeric helpers.
//
// Architecture (Wave 13C-1):
//   * ONE single 53x53-bit significand multiplier shared across FADD/FSUB/
//     FMUL/FMADD/FMSUB/FNMADD/FNMSUB in D, S, H, and BF16.
//   * ONE shared 108-bit alignment right-shifter (sticky-accumulating),
//     ONE 109-bit add/sub, ONE balanced 7-level LZC + 109-bit left normalizer,
//     and ONE unified 4-format `fpuc_round_pack` rounder across all ops.
//   * ONE shared 60-bit restoring div/sqrt engine (1 step/cycle legacy or
//     2 steps/cycle Radix-4 when `FAST_DIV_SQRT=1 && fast_div_en_i=1`), with
//     zero combinational `$div`/`$mod` and constant operand-independent latency
//     (Zkt compliant).
//   * Parameter `PIPE_FMA` (default `FAST_DIV_SQRT`):
//       - `PIPE_FMA=1`: True II=1 (1 op/cycle) elastic 3-stage pipeline
//         (p1 -> p2 -> res, uniform 3-cycle latency for all non-DIV/SQRT ops,
//         30/31-cycle Radix-4 DIV/SQRT draining into p2 -> res) with per-stage
//         partial flush (`pflush_*`) support.
//       - `PIPE_FMA=0`: identical single shared hardware datapath with zero
//         intermediate FMA pipeline regs, preserving exact legacy 1/66/58-cycle
//         unit-test contracts (`tb_fpu`, `tb_vec`).
//   * Pure bulk datapath/pipeline payload registers live in a clock-only
//     `always_ff @(posedge clk_i)` block (`slang-tidy` `[RegisterHasNoReset]`
//     clean), while all control/FSM/valid/counter state is cleanly reset.
// ============================================================================

`default_nettype none
`resetall

`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*res_data_hi16_o*"
lint_off -rule PINMISSING -file "*" -match "*res_fp80_cc_o*"
`verilog
`endif

/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_pkg.sv"
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on UNUSEDPARAM */

localparam int unsigned FPU_ROB_INDEX_W = mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX;
localparam int unsigned FPU_ROB_GEN_W   = mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN;
localparam int unsigned FPU_UOP_INDEX_W = mosaic_id_pkg::MOSAIC_ID_W_UOP_INDEX;
localparam int unsigned FPU_DIV_STEPS   = 65;
localparam logic [7:0]  FPU_LAT_DIV     = 8'd66;
localparam logic [7:0]  FPU_LAT_FAST    = 8'd1;

module mosaic_fpu #(
    // Constant-time Radix-4 (2 restoring steps/cycle) div/sqrt when enabled;
    // default 0 preserves legacy 66/58-cycle div/sqrt contracts.
    parameter bit          FAST_DIV_SQRT = 1'b0,
    // True II=1 3-stage elastic pipelined FMA when enabled; defaults to
    // FAST_DIV_SQRT so legacy TBs keep 1-cycle fast-op latency while high-Fmax
    // core builds run the full II=1 3-stage pipelined FMA.
    parameter bit          PIPE_FMA      = FAST_DIV_SQRT,
    // High-Fmax 11-stage II=1 split-multiply 15-FO4 pipelined FMA
    // (p0a unpack-LZC -> p0b unpack-shift -> p1a 9x(18x18) split mul ->
    // p1b CSA+88b csel add -> p2a1 coarse align -> p2a2 fine align/swap ->
    // p2b 109b csel add -> p3a coarse norm -> p3b fine norm/exp ->
    // p3c 56b denorm shift -> res csel inc/pack); default 0 preserves exact
    // 3-cycle PIPE_FMA=1 latency.
    parameter bit          PIPE_FMA_DEEP  = 1'b0,
    // ROB entry count for per-stage partial flush distance checks.
    parameter int unsigned ROB_N          = (1 << FPU_ROB_INDEX_W),
    // Optional explicit 2-stage 53x53 split-multiply selector (defaults to PIPE_FMA_DEEP).
    parameter bit          PIPE_FMA_SPLIT = PIPE_FMA_DEEP,
    // Optional slim VPU shared-FP64 mode (strips unused ROB pflush & scalar-only Zfa FLI/MV).
    parameter bit          SLIM_VPU_FP64  = 1'b0,
    // W4 v3.1 Phase 3A: Native x87 (FP80) 64-bit mantissa / 15-bit exponent +
    // idle integer 64x64 mul / 66b div borrow (disabled cleanly when 0 or SLIM_VPU_FP64=1).
    parameter bit          FP80_EN        = 1'b1
) (
    input  logic                        clk_i,
    input  logic                        rst_i,

    // request -- tagged, pipelined (II=1 when PIPE_FMA=1) or single in flight
    input  logic                        req_valid_i,
    output logic                        req_ready_o,
    input  mosaic_pkg::fp_op_e          req_op_i,
    input  logic                        req_fmt_i,   // 1 = single (S), 0 = double (D)
    input  logic [2:0]                  req_rm_i,    // resolved rounding mode
    input  logic                        req_iw_i,    // cvt: 1 = 64-bit integer side
    input  logic                        req_is_i,    // cvt: 1 = signed integer side
    input  logic [63:0]                 req_a_i,     // rs1 bits (FP or integer)
    input  logic [63:0]                 req_b_i,     // rs2 bits (FP)
    input  logic [63:0]                 req_c_i,     // rs3 bits (FMA third operand)
    input  logic [FPU_ROB_INDEX_W-1:0]  req_rob_index_i,
    input  logic [FPU_ROB_GEN_W-1:0]    req_rob_gen_i,
    input  logic [FPU_UOP_INDEX_W-1:0]  req_uop_index_i,

    input  logic                        flush_i,

    // response -- the same tag, an explicit ready/valid pair, and the flags
    output logic                        res_valid_o,
    input  logic                        res_ready_i,
    output logic [63:0]                 res_data_o,
    output logic [4:0]                  res_fflags_o,   // {NV,DZ,OF,UF,NX}
    output logic [FPU_ROB_INDEX_W-1:0]  res_rob_index_o,
    output logic [FPU_ROB_GEN_W-1:0]    res_rob_gen_o,
    output logic [FPU_UOP_INDEX_W-1:0]  res_uop_index_o,

    // status and coverage
    output logic                        o_busy,
    output logic [7:0]                  o_latency_o,
    output logic [6:0]                  o_iter,
    output logic [31:0]                 o_accepted_ctr,
    output logic [31:0]                 o_completed_ctr,
    output logic [31:0]                 o_cancelled_ctr,
    output logic [31:0]                 o_killed_res_ctr,
    input  logic                        fast_div_en_i    = 1'b1,
    // Optional extended 2-bit format selector for full Zfh (2'd2) & Zfbfmin (2'd3).
    input  logic                        req_fmt_ext_en_i = 1'b0,
    input  logic [1:0]                  req_fmt_ext_i    = 2'd0,
    // Optional per-stage ROB partial flush (used by mosaic_fp_unit when PIPE_FMA=1).
    input  logic                        pflush_valid_i   = 1'b0,
    input  logic [FPU_ROB_INDEX_W-1:0]  pflush_head_i    = '0,
    input  logic [$clog2(ROB_N + 1)-1:0] pflush_keep_i   = '0,
    // W4 v3.1 Phase 3A: Native x87 (FP80) & Reverse-Empowerment Integer Borrow Ports
    // (all new inputs default to '0 / 2'b11 so legacy instantiations need zero edits).
    // When req_int_borrow_en_i == 1: req_iw_i == 1 selects RV64M *W (32-bit word) forms.
    input  logic                        req_fp80_en_i         = 1'b0,
    input  logic [15:0]                 req_a_hi16_i          = 16'd0,
    input  logic [15:0]                 req_b_hi16_i          = 16'd0,
    input  logic [15:0]                 req_c_hi16_i          = 16'd0,
    input  logic [1:0]                  req_fp80_pc_i         = 2'b11,
    input  logic [1:0]                  req_fp80_aux_op_i     = 2'd0,
    input  logic                        req_fp80_to_narrow_i  = 1'b0,
    output logic [15:0]                 res_data_hi16_o,
    output logic [3:0]                  res_fp80_cc_o,
    input  logic                        req_int_borrow_en_i   = 1'b0,
    input  logic [2:0]                  req_int_borrow_op_i   = 3'd0
);

  // ---------------------------------------------------------------- mutants
  // All mutant defines checked by run_fpu_controls.py, run_zfa_controls.py,
  // run_zvfhmin_controls.py, and run_stage_g3_controls.py are declared here.
`ifdef MOSAIC_FPU_MUTANT_RM_TIE_AWAY
  localparam bit MutTieAway        = 1'b1;
`else
  localparam bit MutTieAway        = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_DROP_NX
  localparam bit MutDropNx         = 1'b1;
`else
  localparam bit MutDropNx         = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_NONCANONICAL_NAN
  localparam bit MutNonCanon       = 1'b1;
`else
  localparam bit MutNonCanon       = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_FLUSH_SUBNORMAL
  localparam bit MutFlushSub       = 1'b1;
`else
  localparam bit MutFlushSub       = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_FMA_RS3_IGNORED
  localparam bit MutFmaRs3Ignored  = 1'b1;
`else
  localparam bit MutFmaRs3Ignored  = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_SQRT_DROP_REM
  localparam bit MutSqrtDropRem    = 1'b1;
`else
  localparam bit MutSqrtDropRem    = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_DIV_DROP_STICKY
  localparam bit MutDivDropSticky  = 1'b1;
`else
  localparam bit MutDivDropSticky  = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_TININESS_BEFORE
  localparam bit MutTininessBefore = 1'b1;
`else
  localparam bit MutTininessBefore = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_CVT_H_ALWAYS_RNE
  localparam bit MutCvtHAlwaysRne  = 1'b1;
`else
  localparam bit MutCvtHAlwaysRne  = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_FMV_X_H_NOEXT
  localparam bit MutFmvXHNoExt     = 1'b1;
`else
  localparam bit MutFmvXHNoExt     = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_FLI_WRONG
  localparam bit MutFliWrong       = 1'b1;
`else
  localparam bit MutFliWrong       = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_FMINM_NAN
  localparam bit MutFminmNan       = 1'b1;
`else
  localparam bit MutFminmNan       = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_MINM_ZERO_SIGN
  localparam bit MutMinmZeroSign   = 1'b1;
`else
  localparam bit MutMinmZeroSign   = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_FLEQ_SIGNALLING
  localparam bit MutFleqSignalling = 1'b1;
`else
  localparam bit MutFleqSignalling = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_ROUND_NX
  localparam bit MutRoundNx        = 1'b1;
`else
  localparam bit MutRoundNx        = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_CVTMOD_SATURATE
  localparam bit MutCvtmodSaturate = 1'b1;
`else
  localparam bit MutCvtmodSaturate = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_FP80_PC_IGNORE
  localparam bit MutFp80PcIgnore   = 1'b1;
`else
  localparam bit MutFp80PcIgnore   = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_FP80_UNNORMAL_OK
  localparam bit MutFp80UnnormalOk = 1'b1;
`else
  localparam bit MutFp80UnnormalOk = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_FP80_TRUNC53
  localparam bit MutFp80Trunc53    = 1'b1;
`else
  localparam bit MutFp80Trunc53    = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_INT_BORROW_BAD
  localparam bit MutIntBorrowBad   = 1'b1;
`else
  localparam bit MutIntBorrowBad   = 1'b0;
`endif

  // Parameterized datapath widths: single unified engine widened to 64b/18b/130b/70b
  // when FP80_EN=1 && !SLIM_VPU_FP64 && !USE_PIPE_DEEP, collapsing to exact 53b/14b/108b/60b
  // when FP80_EN=0 or SLIM_VPU_FP64=1.
  localparam bit          USE_PIPE_DEEP = PIPE_FMA && (PIPE_FMA_DEEP || PIPE_FMA_SPLIT);
  localparam bit          USE_FP80      = FP80_EN && !SLIM_VPU_FP64 && !USE_PIPE_DEEP;
  localparam int unsigned MANT_W        = USE_FP80 ? 64 : 53;
  localparam int unsigned FRAC_W        = MANT_W - 1;
  localparam int unsigned EXP_W         = USE_FP80 ? 18 : 14;
  localparam int unsigned EXP_EXT_W     = USE_FP80 ? 18 : 16;
  localparam int unsigned PROD_W        = 2 * MANT_W;
  localparam int unsigned ALIGN_W       = PROD_W + 2;
  localparam int unsigned SUM_W         = ALIGN_W + 1;
  localparam int unsigned SIG_W         = MANT_W + 3;
  localparam int unsigned Q_W           = MANT_W + 1;
  localparam int unsigned DS_REM_W      = USE_FP80 ? 68 : 58;
  localparam int unsigned DS_QUOT_W     = USE_FP80 ? 67 : 57;
  localparam int unsigned DS_AUX_W      = USE_FP80 ? 66 : 54;
  localparam int unsigned DS_SUB_W      = USE_FP80 ? 70 : 60;

  // ------------------------------------------------------------------ types
  typedef struct packed {
    logic                sign;
    logic signed [13:0]  exp;     // unbiased exponent of the leading one
    logic [52:0]         mant;    // leading one at bit 52 when nonzero
    logic                is_zero;
    logic                is_sub;
    logic                is_inf;
    logic                is_nan;
    logic                is_snan;
  } fp_unpack_t;

  typedef struct packed {
    logic [63:0] bits;
    logic        nx;
    logic        uf;
    logic        of;
  } fp_round_t;

  typedef struct packed {
    logic [63:0] bits;
    logic        nv;
    logic        dz;
    logic        of;
    logic        uf;
    logic        nx;
  } fp_result_t;

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic signed [15:0] fp_sext14(input logic signed [13:0] v);
    fp_sext14 = {{2{v[13]}}, v};
  endfunction

  // Include unified 4-format unpack, round-pack, 3-stage FMA, shared div/sqrt,
  // and vector numeric helpers.
`include "mosaic_fpu_numeric.svh"

  // -------------------------------------------------- non-FMA shared helpers
  // All helper functions below consume ALREADY-UNPACKED `ua`/`ub` so the entire
  // module instantiates only 3 unpackers total.

  function automatic logic fp_mag_lt(input fp_unpack_t a, input fp_unpack_t b);
    fp_mag_lt = ($signed(a.exp) < $signed(b.exp)) ||
                (($signed(a.exp) == $signed(b.exp)) && (a.mant < b.mant));
  endfunction

  function automatic logic fp_mag_gt(input fp_unpack_t a, input fp_unpack_t b);
    fp_mag_gt = ($signed(a.exp) > $signed(b.exp)) ||
                (($signed(a.exp) == $signed(b.exp)) && (a.mant > b.mant));
  endfunction

  function automatic logic fp_eq_val(input fp_unpack_t a, input fp_unpack_t b);
    if (a.is_inf || b.is_inf) begin
      fp_eq_val = a.is_inf & b.is_inf & (a.sign == b.sign);
    end else if (a.is_zero || b.is_zero) begin
      fp_eq_val = a.is_zero & b.is_zero;
    end else begin
      fp_eq_val = (a.sign == b.sign) && (a.exp == b.exp) && (a.mant == b.mant);
    end
  endfunction

  // Strict IEEE-754 `<` when `strict_zero` is set (extended Zfh/Zfbfmin);
  // legacy mode preserves existing `tb_fpu` `nzero_pzero` contract.
  function automatic logic fp_lt_val(input fp_unpack_t a,
                                     input fp_unpack_t b,
                                     input logic       strict_zero);
    if (strict_zero && a.is_zero && b.is_zero) begin
      fp_lt_val = 1'b0;
    end else if (a.is_inf && b.is_inf) begin
      fp_lt_val = a.sign & ~b.sign;
    end else if (a.is_inf) begin
      fp_lt_val = a.sign;
    end else if (b.is_inf) begin
      fp_lt_val = ~b.sign;
    end else if (a.sign != b.sign) begin
      fp_lt_val = a.sign;
    end else if (a.sign) begin
      fp_lt_val = strict_zero ? fp_mag_gt(a, b) : ~fp_mag_lt(a, b);
    end else begin
      fp_lt_val = fp_mag_lt(a, b);
    end
  endfunction

  // Unified compare & min/max/minm/maxm (ONE comparator for all 9 opcodes!).
  function automatic fp_result_t fp_cmp_minmax_u(input fp_unpack_t         ua,
                                                 input fp_unpack_t         ub,
                                                 input logic [63:0]        a_bits,
                                                 input logic [63:0]        b_bits,
                                                 input logic [1:0]         fc,
                                                 input mosaic_pkg::fp_op_e op,
                                                 input logic               strict_zero);
    fp_result_t r;
    logic       lt, eq, is_min, is_m, zsign;
    begin
      r  = '0;
      lt = fp_lt_val(ua, ub, strict_zero);
      eq = fp_eq_val(ua, ub);

      if ((op == mosaic_pkg::FP_CMP_EQ) || (op == mosaic_pkg::FP_CMP_LT) ||
          (op == mosaic_pkg::FP_CMP_LE) || (op == mosaic_pkg::FP_CMP_LEQ) ||
          (op == mosaic_pkg::FP_CMP_LTQ)) begin
        if (ua.is_nan || ub.is_nan) begin
          if (op == mosaic_pkg::FP_CMP_EQ) begin
            r.nv = ua.is_snan | ub.is_snan;
          end else if ((op == mosaic_pkg::FP_CMP_LEQ) || (op == mosaic_pkg::FP_CMP_LTQ)) begin
            r.nv = MutFleqSignalling ? 1'b1 : (ua.is_snan | ub.is_snan);
          end else begin
            r.nv = 1'b1;
          end
          r.bits = 64'd0;
        end else begin
          unique case (op)
            mosaic_pkg::FP_CMP_EQ:  r.bits = {63'd0, eq};
            mosaic_pkg::FP_CMP_LT,
            mosaic_pkg::FP_CMP_LTQ: r.bits = {63'd0, lt};
            default:                r.bits = {63'd0, lt | eq};
          endcase
        end
      end else begin
        // FP_MIN, FP_MAX, FP_MINM, FP_MAXM
        is_min = (op == mosaic_pkg::FP_MIN) || (op == mosaic_pkg::FP_MINM);
        is_m   = ((op == mosaic_pkg::FP_MINM) || (op == mosaic_pkg::FP_MAXM)) && !MutFminmNan;
        if (ua.is_nan && ub.is_nan) begin
          r.nv   = ua.is_snan | ub.is_snan;
          r.bits = fpuc_canon_nan(fc);
        end else if (is_m && (ua.is_nan || ub.is_nan)) begin
          r.nv   = ua.is_snan | ub.is_snan;
          r.bits = fpuc_canon_nan(fc);
        end else if (ua.is_nan) begin
          r.nv   = ua.is_snan;
          r.bits = fpuc_with_sign(b_bits, ub.sign, fc);
        end else if (ub.is_nan) begin
          r.nv   = ub.is_snan;
          r.bits = fpuc_with_sign(a_bits, ua.sign, fc);
        end else if (ua.is_zero && ub.is_zero) begin
          if (is_m && MutMinmZeroSign) begin
            zsign = is_min ? (ua.sign & ub.sign) : (ua.sign | ub.sign);
          end else begin
            zsign = is_min ? (ua.sign | ub.sign) : (ua.sign & ub.sign);
          end
          r.bits = fpuc_zero(zsign, fc);
        end else if (is_min) begin
          r.bits = lt ? fpuc_with_sign(a_bits, ua.sign, fc)
                      : fpuc_with_sign(b_bits, ub.sign, fc);
        end else begin
          r.bits = lt ? fpuc_with_sign(b_bits, ub.sign, fc)
                      : fpuc_with_sign(a_bits, ua.sign, fc);
        end
      end
      return r;
    end
  endfunction

  function automatic fp_result_t fp_classify_u(input fp_unpack_t ua);
    fp_result_t r;
    logic [9:0] mask;
    begin
      r       = '0;
      mask[0] =  ua.sign &&  ua.is_inf;
      mask[1] =  ua.sign && !ua.is_zero && !ua.is_sub && !ua.is_inf && !ua.is_nan;
      mask[2] =  ua.sign &&  ua.is_sub;
      mask[3] =  ua.sign &&  ua.is_zero;
      mask[4] = !ua.sign &&  ua.is_zero;
      mask[5] = !ua.sign &&  ua.is_sub;
      mask[6] = !ua.sign && !ua.is_zero && !ua.is_sub && !ua.is_inf && !ua.is_nan;
      mask[7] = !ua.sign &&  ua.is_inf;
      mask[8] =  ua.is_nan &&  ua.is_snan;
      mask[9] =  ua.is_nan && !ua.is_snan;
      r.bits  = {54'd0, mask};
      return r;
    end
  endfunction

  function automatic fp_result_t fp_sgnj_u(input logic [63:0]        a_bits,
                                           input logic [63:0]        b_bits,
                                           input logic [1:0]         fc,
                                           input mosaic_pkg::fp_op_e op);
    fp_result_t r;
    logic       sa, sb, sres;
    begin
      r = '0;
      unique case (fc)
        FPU_FMT_D: begin sa = a_bits[63]; sb = b_bits[63]; end
        FPU_FMT_S: begin sa = a_bits[31]; sb = b_bits[31]; end
        default:   begin sa = a_bits[15]; sb = b_bits[15]; end
      endcase
      unique case (op)
        mosaic_pkg::FP_SGNJ:  sres = sb;
        mosaic_pkg::FP_SGNJN: sres = ~sb;
        default:              sres = sa ^ sb;
      endcase
      r.bits = fpuc_with_sign(a_bits, sres, fc);
      return r;
    end
  endfunction

  function automatic fp_result_t fp_move_u(input logic [63:0] a_bits,
                                           input logic [1:0]  fc,
                                           input logic        to_int);
    fp_result_t r;
    begin
      r = '0;
      if (to_int) begin
        unique case (fc)
          FPU_FMT_D: r.bits = a_bits;
          FPU_FMT_S: r.bits = {{32{a_bits[31]}}, a_bits[31:0]};
          default:   r.bits = MutFmvXHNoExt ? {48'd0, a_bits[15:0]}
                                            : {{48{a_bits[15]}}, a_bits[15:0]};
        endcase
      end else begin
        unique case (fc)
          FPU_FMT_D: r.bits = a_bits;
          FPU_FMT_S: r.bits = {32'd0, a_bits[31:0]};
          default:   r.bits = {48'd0, a_bits[15:0]};
        endcase
      end
      return r;
    end
  endfunction

  // Zfa FLI.D / FLI.S / FLI.H (and FLI.BF16 = top 16 bits of FLI.S).
  function automatic fp_result_t fp_fli_u(input logic [4:0] imm,
                                          input logic [1:0] fc);
    fp_result_t  r;
    logic [31:0] vs;
    logic [63:0] vd;
    logic [15:0] vh;
    begin
      r  = '0;
      vs = 32'd0;
      vd = 64'd0;
      vh = 16'd0;
      unique case (imm)
        5'd0:  begin vs = 32'hBF80_0000; vd = 64'hBFF0_0000_0000_0000; vh = 16'hBC00; end // -1.0
        5'd1:  begin vs = 32'h0080_0000; vd = 64'h0010_0000_0000_0000; vh = 16'h0400; end // min pos normal
        5'd2:  begin vs = 32'h3780_0000; vd = 64'h3EF0_0000_0000_0000; vh = 16'h0100; end // 2^-16
        5'd3:  begin vs = 32'h3800_0000; vd = 64'h3F00_0000_0000_0000; vh = 16'h0200; end // 2^-15
        5'd4:  begin vs = 32'h3B80_0000; vd = 64'h3F70_0000_0000_0000; vh = 16'h1C00; end // 2^-8
        5'd5:  begin vs = 32'h3C00_0000; vd = 64'h3F80_0000_0000_0000; vh = 16'h2000; end // 2^-7
        5'd6:  begin vs = 32'h3D80_0000; vd = 64'h3FB0_0000_0000_0000; vh = 16'h2C00; end // 0.0625
        5'd7:  begin vs = 32'h3E00_0000; vd = 64'h3FC0_0000_0000_0000; vh = 16'h3000; end // 0.125
        5'd8:  begin vs = 32'h3E80_0000; vd = 64'h3FD0_0000_0000_0000; vh = 16'h3400; end // 0.25
        5'd9:  begin vs = MutFliWrong ? 32'h3EC0_0000 : 32'h3EA0_0000;
                     vd = 64'h3FD4_0000_0000_0000; vh = 16'h3500; end                     // 0.3125
        5'd10: begin vs = 32'h3EC0_0000; vd = 64'h3FD8_0000_0000_0000; vh = 16'h3600; end // 0.375
        5'd11: begin vs = 32'h3EE0_0000; vd = 64'h3FDC_0000_0000_0000; vh = 16'h3700; end // 0.4375
        5'd12: begin vs = 32'h3F00_0000; vd = 64'h3FE0_0000_0000_0000; vh = 16'h3800; end // 0.5
        5'd13: begin vs = 32'h3F20_0000; vd = 64'h3FE4_0000_0000_0000; vh = 16'h3900; end // 0.625
        5'd14: begin vs = 32'h3F40_0000; vd = 64'h3FE8_0000_0000_0000; vh = 16'h3A00; end // 0.75
        5'd15: begin vs = 32'h3F60_0000; vd = 64'h3FEC_0000_0000_0000; vh = 16'h3B00; end // 0.875
        5'd16: begin vs = 32'h3F80_0000; vd = 64'h3FF0_0000_0000_0000; vh = 16'h3C00; end // 1.0
        5'd17: begin vs = 32'h3FA0_0000; vd = 64'h3FF4_0000_0000_0000; vh = 16'h3D00; end // 1.25
        5'd18: begin vs = 32'h3FC0_0000; vd = 64'h3FF8_0000_0000_0000; vh = 16'h3E00; end // 1.5
        5'd19: begin vs = 32'h3FE0_0000; vd = 64'h3FFC_0000_0000_0000; vh = 16'h3F00; end // 1.75
        5'd20: begin vs = 32'h4000_0000; vd = 64'h4000_0000_0000_0000; vh = 16'h4000; end // 2.0
        5'd21: begin vs = 32'h4020_0000; vd = 64'h4004_0000_0000_0000; vh = 16'h4100; end // 2.5
        5'd22: begin vs = 32'h4040_0000; vd = 64'h4008_0000_0000_0000; vh = 16'h4200; end // 3.0
        5'd23: begin vs = 32'h4080_0000; vd = 64'h4010_0000_0000_0000; vh = 16'h4400; end // 4.0
        5'd24: begin vs = 32'h4100_0000; vd = 64'h4020_0000_0000_0000; vh = 16'h4800; end // 8.0
        5'd25: begin vs = 32'h4180_0000; vd = 64'h4030_0000_0000_0000; vh = 16'h4C00; end // 16.0
        5'd26: begin vs = 32'h4300_0000; vd = 64'h4060_0000_0000_0000; vh = 16'h5800; end // 128.0
        5'd27: begin vs = 32'h4380_0000; vd = 64'h4070_0000_0000_0000; vh = 16'h5C00; end // 256.0
        5'd28: begin vs = 32'h4700_0000; vd = 64'h40E0_0000_0000_0000; vh = 16'h7800; end // 2^15
        5'd29: begin vs = 32'h4780_0000; vd = 64'h40F0_0000_0000_0000; vh = 16'h7C00; end // 2^16 (+inf in H)
        5'd30: begin vs = 32'h7F80_0000; vd = 64'h7FF0_0000_0000_0000; vh = 16'h7C00; end // +inf
        5'd31: begin vs = 32'h7FC0_0000; vd = 64'h7FF8_0000_0000_0000; vh = 16'h7E00; end // canonical NaN
        default: ;
      endcase
      unique case (fc)
        FPU_FMT_D: r.bits = vd;
        FPU_FMT_S: r.bits = {32'd0, vs};
        FPU_FMT_H: r.bits = {48'd0, vh};
        default:   r.bits = {48'd0, vs[31:16]}; // BF16
      endcase
      return r;
    end
  endfunction

  // Unified FP -> integer rounding core shared by FP_CVT_FI, FP_CVTMOD, and
  // FP_ROUND / FP_ROUNDNX! Uses ONE single 56-bit sticky right shifter.
  typedef struct packed {
    fp_result_t  cvt_res;    // FP_CVT_FI or FP_CVTMOD final result
    logic [63:0] round_ip;   // rounded unsigned integer magnitude (for FROUND)
    logic        round_inex; // inexact flag (for FROUND / FROUNDNX)
    logic        round_pass; // already integral (exp >= fw)
  } fp_fi_shared_t;

  function automatic fp_fi_shared_t fp_fi_shared_u(input fp_unpack_t ua,
                                                   input logic [1:0] fc,
                                                   input logic [2:0] rm,
                                                   input logic       iw,
                                                   input logic       is_signed,
                                                   input logic       is_cvtmod);
    fp_fi_shared_t      out;
    logic signed [15:0] exp_s, sh_s, fw_s;
    logic [56:0]        sh_res;
    logic [63:0]        q64, smax, umax, smin;
    logic [64:0]        mag65;
    logic               g, rb, sb, inexact, inc;
    logic [2:0]         rm_eff;
    logic               iw_eff, is_eff;
    logic [31:0]        mod_lo;
    begin
      out    = '0;
      rm_eff = is_cvtmod ? mosaic_pkg::FP_RM_RTZ : rm;
      iw_eff = is_cvtmod ? 1'b0 : iw;
      is_eff = is_cvtmod ? 1'b1 : is_signed;

      exp_s = fp_sext14(ua.exp);
      unique case (fc)
        FPU_FMT_D: fw_s = 16'sd52;
        FPU_FMT_S: fw_s = 16'sd23;
        FPU_FMT_H: fw_s = 16'sd10;
        default:   fw_s = 16'sd7;
      endcase
      out.round_pass = (exp_s >= fw_s);

      smax = iw_eff ? 64'h7FFF_FFFF_FFFF_FFFF : 64'h0000_0000_7FFF_FFFF;
      smin = iw_eff ? 64'h8000_0000_0000_0000 : 64'hFFFF_FFFF_8000_0000;
      umax = iw_eff ? 64'hFFFF_FFFF_FFFF_FFFF : 64'h0000_0000_FFFF_FFFF;

      // Fractional extraction via single 56-bit sticky right shifter.
      // {1'b0, ua.mant[52:0], 2'b00} shifted right by (52 - exp_s) puts
      // integer bits in [54:2], guard in [1], round in [0], sticky in [56].
      sh_s   = 16'sd52 - exp_s;
      sh_res = fp_rshift56_sticky({1'b0, ua.mant, 2'b00},
                                  sh_s[5:0],
                                  (sh_s >= 16'sd56));
      if (exp_s >= 16'sd52) begin
        q64 = {11'd0, ua.mant} << (exp_s[3:0] - 4'd4); // 52 mod 16 = 4 -> (exp_s - 52)[3:0]
        g   = 1'b0;
        rb  = 1'b0;
        sb  = 1'b0;
      end else begin
        q64 = {11'd0, sh_res[54:2]};
        g   = sh_res[1];
        rb  = sh_res[0];
        sb  = sh_res[56];
      end

      inexact = g | rb | sb;
      unique case (rm_eff)
        mosaic_pkg::FP_RM_RNE: inc = g & (rb | sb | q64[0]);
        mosaic_pkg::FP_RM_RTZ: inc = 1'b0;
        mosaic_pkg::FP_RM_RDN: inc = (ua.sign == 1'b1) & inexact;
        mosaic_pkg::FP_RM_RUP: inc = (ua.sign == 1'b0) & inexact;
        mosaic_pkg::FP_RM_RMM: inc = g;
        default:               inc = g & (rb | sb | q64[0]);
      endcase
      mag65 = {1'b0, q64} + {64'd0, inc};

      out.round_ip   = mag65[63:0];
      out.round_inex = inexact;

      // Saturating integer result + flags (shared with FP_CVTMOD flags).
      if (ua.is_nan) begin
        out.cvt_res.nv   = 1'b1;
        out.cvt_res.bits = is_eff ? smax : umax;
      end else if (ua.is_inf || (exp_s >= 16'sd64)) begin
        out.cvt_res.nv = 1'b1;
        if (is_eff) begin
          out.cvt_res.bits = ua.sign ? smin : smax;
        end else begin
          out.cvt_res.bits = ua.sign ? 64'd0 : umax;
        end
      end else if (ua.is_zero) begin
        out.cvt_res.bits = 64'd0;
      end else if (!is_eff) begin
        if (ua.sign) begin
          if (mag65 != 65'd0) out.cvt_res.nv = 1'b1;
          out.cvt_res.bits = 64'd0;
        end else if (iw_eff) begin
          if (mag65[64]) begin
            out.cvt_res.nv   = 1'b1;
            out.cvt_res.bits = umax;
          end else begin
            out.cvt_res.bits = mag65[63:0];
            out.cvt_res.nx   = inexact;
          end
        end else begin
          if (mag65 > 65'h0_0000_0000_FFFF_FFFF) begin
            out.cvt_res.nv   = 1'b1;
            out.cvt_res.bits = umax;
          end else begin
            out.cvt_res.bits = {32'd0, mag65[31:0]};
            out.cvt_res.nx   = inexact;
          end
        end
      end else begin
        if (ua.sign) begin
          if (mag65 > (iw_eff ? 65'h0_8000_0000_0000_0000 : 65'h0_0000_0000_8000_0000)) begin
            out.cvt_res.nv   = 1'b1;
            out.cvt_res.bits = smin;
          end else begin
            out.cvt_res.bits = (~q64) + {63'd0, ~inc};
            if (!iw_eff) out.cvt_res.bits = {{32{out.cvt_res.bits[31]}}, out.cvt_res.bits[31:0]};
            out.cvt_res.nx   = inexact;
          end
        end else begin
          if (mag65 > (iw_eff ? 65'h0_7FFF_FFFF_FFFF_FFFF : 65'h0_0000_0000_7FFF_FFFF)) begin
            out.cvt_res.nv   = 1'b1;
            out.cvt_res.bits = smax;
          end else begin
            out.cvt_res.bits = iw_eff ? mag65[63:0] : {32'd0, mag65[31:0]};
            out.cvt_res.nx   = inexact;
          end
        end
      end

      // Zfa fcvtmod.w.d overrides only the delivered value (modulo 2^32, no
      // saturation), keeping exact fcvt.w.d RTZ flags computed above.
      if (is_cvtmod && !MutCvtmodSaturate) begin
        if (ua.is_nan || ua.is_inf || ua.is_zero || (exp_s < 16'sd0) || (exp_s >= 16'sd84)) begin
          out.cvt_res.bits = 64'd0;
        end else begin
          if (exp_s >= 16'sd52) begin
            mod_lo = ua.mant[31:0] << 5'(exp_s - 16'sd52);
          end else begin
            mod_lo = q64[31:0];
          end
          if (ua.sign) mod_lo = (~mod_lo) + 32'd1;
          out.cvt_res.bits = {{32{mod_lo[31]}}, mod_lo};
        end
      end
      return out;
    end
  endfunction

  // ------------------------------------------------ W4 v3.1 FP80 + 5-Format Helpers
  function automatic logic fp_mag_lt_w(input fp_unpack_w_t a, input fp_unpack_w_t b);
    fp_mag_lt_w = ($signed(a.exp) < $signed(b.exp)) ||
                  (($signed(a.exp) == $signed(b.exp)) && (a.mant < b.mant));
  endfunction

  function automatic logic fp_mag_gt_w(input fp_unpack_w_t a, input fp_unpack_w_t b);
    fp_mag_gt_w = ($signed(a.exp) > $signed(b.exp)) ||
                  (($signed(a.exp) == $signed(b.exp)) && (a.mant > b.mant));
  endfunction

  function automatic logic fp_eq_val_w(input fp_unpack_w_t a, input fp_unpack_w_t b);
    if (a.is_inf || b.is_inf) begin
      fp_eq_val_w = a.is_inf & b.is_inf & (a.sign == b.sign);
    end else if (a.is_zero || b.is_zero) begin
      fp_eq_val_w = a.is_zero & b.is_zero;
    end else begin
      fp_eq_val_w = (a.sign == b.sign) && (a.exp == b.exp) && (a.mant == b.mant);
    end
  endfunction

  function automatic logic fp_lt_val_w(input fp_unpack_w_t a,
                                       input fp_unpack_w_t b,
                                       input logic         strict_zero);
    if (strict_zero && a.is_zero && b.is_zero) begin
      fp_lt_val_w = 1'b0;
    end else if (a.is_inf && b.is_inf) begin
      fp_lt_val_w = a.sign & ~b.sign;
    end else if (a.is_inf) begin
      fp_lt_val_w = a.sign;
    end else if (b.is_inf) begin
      fp_lt_val_w = ~b.sign;
    end else if (a.sign != b.sign) begin
      fp_lt_val_w = a.sign;
    end else if (a.sign) begin
      fp_lt_val_w = strict_zero ? fp_mag_gt_w(a, b) : ~fp_mag_lt_w(a, b);
    end else begin
      fp_lt_val_w = fp_mag_lt_w(a, b);
    end
  endfunction

  function automatic fp_result_w_t fp_cmp_minmax_w(input fp_unpack_w_t       ua,
                                                   input fp_unpack_w_t       ub,
                                                   input logic [63:0]        a_bits,
                                                   input logic [15:0]        a_hi16,
                                                   input logic [63:0]        b_bits,
                                                   input logic [15:0]        b_hi16,
                                                   input logic [2:0]         fc3,
                                                   input mosaic_pkg::fp_op_e op,
                                                   input logic               strict_zero);
    fp_result_w_t r;
    logic         lt, eq, is_min, is_m, zsign, is_fp80, strict_eff;
    begin
      r          = '0;
      is_fp80    = USE_FP80 && fc3[2];
      strict_eff = strict_zero || is_fp80;
      lt         = fp_lt_val_w(ua, ub, strict_eff);
      eq         = fp_eq_val_w(ua, ub);

      if ((op == mosaic_pkg::FP_CMP_EQ)  || (op == mosaic_pkg::FP_CMP_LT) ||
          (op == mosaic_pkg::FP_CMP_LE)  || (op == mosaic_pkg::FP_CMP_LEQ) ||
          (op == mosaic_pkg::FP_CMP_LTQ)) begin
        if (ua.is_nan || ub.is_nan) begin
          if (op == mosaic_pkg::FP_CMP_EQ) begin
            r.nv = ua.is_snan | ub.is_snan;
          end else if ((op == mosaic_pkg::FP_CMP_LEQ) || (op == mosaic_pkg::FP_CMP_LTQ)) begin
            r.nv = MutFleqSignalling ? 1'b1 : (ua.is_snan | ub.is_snan);
          end else begin
            r.nv = 1'b1;
          end
          r.bits = 64'd0;
          r.cc   = is_fp80 ? 4'b1101 : 4'd0; // x87 unordered: C3=1, C2=1, C1=0, C0=1
        end else begin
          unique case (op)
            mosaic_pkg::FP_CMP_EQ:  r.bits = {63'd0, eq};
            mosaic_pkg::FP_CMP_LT,
            mosaic_pkg::FP_CMP_LTQ: r.bits = {63'd0, lt};
            default:                r.bits = {63'd0, lt | eq};
          endcase
          if (is_fp80) begin
            // x87 FCOM/FCOMI/FUCOMIP: eq->C3=1, lt->C0=1, gt->all 0
            r.cc = eq ? 4'b1000 : (lt ? 4'b0001 : 4'b0000);
          end
        end
      end else begin
        is_min = (op == mosaic_pkg::FP_MIN) || (op == mosaic_pkg::FP_MINM);
        is_m   = ((op == mosaic_pkg::FP_MINM) || (op == mosaic_pkg::FP_MAXM)) && !MutFminmNan;
        if ((is_fp80 && (ua.is_unnormal || ub.is_unnormal)) ||
            (ua.is_nan && ub.is_nan) ||
            (is_m && (ua.is_nan || ub.is_nan))) begin
          r.nv   = ua.is_snan | ub.is_snan | (is_fp80 && (ua.is_unnormal || ub.is_unnormal));
          r.bits = fpuc_canon_nan_lo(fc3);
          r.hi16 = fpuc_canon_nan_hi16(fc3);
        end else if (ua.is_nan) begin
          r.nv   = ua.is_snan;
          r.bits = is_fp80 ? b_bits : fpuc_with_sign(b_bits, ub.sign, fc3[1:0]);
          r.hi16 = is_fp80 ? b_hi16 : 16'd0;
        end else if (ub.is_nan) begin
          r.nv   = ub.is_snan;
          r.bits = is_fp80 ? a_bits : fpuc_with_sign(a_bits, ua.sign, fc3[1:0]);
          r.hi16 = is_fp80 ? a_hi16 : 16'd0;
        end else if (ua.is_zero && ub.is_zero) begin
          if (is_m && MutMinmZeroSign) begin
            zsign = is_min ? (ua.sign & ub.sign) : (ua.sign | ub.sign);
          end else begin
            zsign = is_min ? (ua.sign | ub.sign) : (ua.sign & ub.sign);
          end
          r.bits = fpuc_zero_lo(zsign, fc3);
          r.hi16 = fpuc_zero_hi16(zsign, fc3);
        end else if (is_min) begin
          r.bits = lt ? (is_fp80 ? a_bits : fpuc_with_sign(a_bits, ua.sign, fc3[1:0]))
                      : (is_fp80 ? b_bits : fpuc_with_sign(b_bits, ub.sign, fc3[1:0]));
          r.hi16 = is_fp80 ? (lt ? a_hi16 : b_hi16) : 16'd0;
        end else begin
          r.bits = lt ? (is_fp80 ? b_bits : fpuc_with_sign(b_bits, ub.sign, fc3[1:0]))
                      : (is_fp80 ? a_bits : fpuc_with_sign(a_bits, ua.sign, fc3[1:0]));
          r.hi16 = is_fp80 ? (lt ? b_hi16 : a_hi16) : 16'd0;
        end
      end
      return r;
    end
  endfunction

  function automatic fp_result_w_t fp_classify_w(input fp_unpack_w_t ua,
                                                 input logic [2:0]   fc3);
    fp_result_w_t r;
    logic [9:0]   mask;
    logic         is_fp80, is_den;
    begin
      r       = '0;
      is_fp80 = USE_FP80 && fc3[2];
      is_den  = ua.is_sub || (is_fp80 && ua.is_pseudo_den);
      if (is_fp80 && ua.is_unnormal) begin
        mask = 10'd0;
        r.cc = {1'b0, 1'b0, ua.sign, 1'b0}; // FXAM Unsupported: C3=0,C2=0,C0=0,C1=sign
      end else begin
        mask[0] =  ua.sign &&  ua.is_inf;
        mask[1] =  ua.sign && !ua.is_zero && !is_den && !ua.is_inf && !ua.is_nan;
        mask[2] =  ua.sign &&  is_den;
        mask[3] =  ua.sign &&  ua.is_zero;
        mask[4] = !ua.sign &&  ua.is_zero;
        mask[5] = !ua.sign &&  is_den;
        mask[6] = !ua.sign && !ua.is_zero && !is_den && !ua.is_inf && !ua.is_nan;
        mask[7] = !ua.sign &&  ua.is_inf;
        mask[8] =  ua.is_nan &&  ua.is_snan;
        mask[9] =  ua.is_nan && !ua.is_snan;
        if (is_fp80) begin
          if      (ua.is_nan)  r.cc = {1'b0, 1'b0, ua.sign, 1'b1}; // NaN
          else if (ua.is_inf)  r.cc = {1'b0, 1'b1, ua.sign, 1'b1}; // Inf
          else if (ua.is_zero) r.cc = {1'b1, 1'b0, ua.sign, 1'b0}; // Zero
          else if (is_den)     r.cc = {1'b1, 1'b1, ua.sign, 1'b0}; // Denormal
          else                 r.cc = {1'b0, 1'b1, ua.sign, 1'b0}; // Normal
        end
      end
      r.bits = {54'd0, mask};
      return r;
    end
  endfunction

  function automatic fp_result_w_t fp_sgnj_w(input logic [63:0]        a_bits,
                                             input logic [15:0]        a_hi16,
                                             input logic [63:0]        b_bits,
                                             input logic [15:0]        b_hi16,
                                             input logic [2:0]         fc3,
                                             input mosaic_pkg::fp_op_e op);
    fp_result_w_t r;
    logic         sa, sb, sres;
    begin
      r = '0;
      if (USE_FP80 && fc3[2]) begin
        sa = a_hi16[15];
        sb = b_hi16[15];
        unique case (op)
          mosaic_pkg::FP_SGNJ:  sres = sb;
          mosaic_pkg::FP_SGNJN: sres = ~sb;
          default:              sres = sa ^ sb;
        endcase
        r.bits = a_bits;
        r.hi16 = {sres, a_hi16[14:0]};
      end else begin
        fp_result_t r53;
        r53    = fp_sgnj_u(a_bits, b_bits, fc3[1:0], op);
        r.bits = r53.bits;
      end
      return r;
    end
  endfunction

  function automatic fp_result_w_t fp_move_w(input logic [63:0] a_bits,
                                             input logic [15:0] a_hi16,
                                             input logic [2:0]  fc3,
                                             input logic        to_int);
    fp_result_w_t r;
    begin
      r = '0;
      if (USE_FP80 && fc3[2]) begin
        r.bits = a_bits;
        r.hi16 = a_hi16;
      end else begin
        fp_result_t r53;
        r53    = fp_move_u(a_bits, fc3[1:0], to_int);
        r.bits = r53.bits;
      end
      return r;
    end
  endfunction

  // Unified 5-Format FP -> integer rounding core shared by FP_CVT_FI (incl.
  // x87 FIST/FISTP/FISTTP INT16/UINT16/INT32/UINT32/INT64/UINT64), FP_CVTMOD,
  // FP_ROUND/FP_ROUNDNX, and x87 FRNDINT. Uses ONE SIG_W sticky right shifter.
  typedef struct packed {
    fp_result_w_t cvt_res;
    logic [63:0]  round_ip;
    logic         round_inex;
    logic         round_inc;
    logic         round_pass;
  } fp_fi_shared_w_t;

  function automatic fp_fi_shared_w_t fp_fi_shared_w(input fp_unpack_w_t ua,
                                                     input logic [2:0]   fc3,
                                                     input logic [2:0]   rm,
                                                     input logic         iw,
                                                     input logic         is_signed,
                                                     input logic         is_i16,
                                                     input logic         is_cvtmod);
    fp_fi_shared_w_t             out;
    logic signed [EXP_EXT_W-1:0] exp_s, sh_s, fw_s;
    logic [SIG_W:0]              sh_res;
    logic [63:0]                 q64, smax, umax, smin, mant64;
    logic [64:0]                 mag65, s_neg_lim, s_pos_lim;
    logic                        g, rb, sb, inexact, inc, is_fp80;
    logic [2:0]                  rm_eff;
    logic                        iw_eff, is_eff, i16_eff;
    logic [31:0]                 mod_lo;
    begin
      out     = '0;
      is_fp80 = USE_FP80 && fc3[2];
      rm_eff  = is_cvtmod ? mosaic_pkg::FP_RM_RTZ : rm;
      iw_eff  = is_cvtmod ? 1'b0 : iw;
      is_eff  = is_cvtmod ? 1'b1 : is_signed;
      i16_eff = is_cvtmod ? 1'b0 : (is_fp80 && is_i16);

      exp_s = fp_sext_exp(ua.exp);
      if (is_fp80) begin
        fw_s = exp_ext_s_t'(63);
      end else begin
        unique case (fc3[1:0])
          FPU_FMT_D: fw_s = exp_ext_s_t'(52);
          FPU_FMT_S: fw_s = exp_ext_s_t'(23);
          FPU_FMT_H: fw_s = exp_ext_s_t'(10);
          default:   fw_s = exp_ext_s_t'(7);
        endcase
      end
      out.round_pass = (exp_s >= fw_s);

      if (i16_eff) begin
        smax = 64'h0000_0000_0000_7FFF;
        smin = 64'hFFFF_FFFF_FFFF_8000;
        umax = 64'h0000_0000_0000_FFFF;
      end else begin
        smax = iw_eff ? 64'h7FFF_FFFF_FFFF_FFFF : 64'h0000_0000_7FFF_FFFF;
        smin = iw_eff ? 64'h8000_0000_0000_0000 : 64'hFFFF_FFFF_8000_0000;
        umax = iw_eff ? 64'hFFFF_FFFF_FFFF_FFFF : 64'h0000_0000_FFFF_FFFF;
      end

      mant64             = 64'd0;
      mant64[MANT_W-1:0] = ua.mant;

      sh_s   = exp_ext_s_t'(FRAC_W) - exp_s;
      sh_res = fp_rshift_sig_sticky({1'b0, ua.mant, 2'b00},
                                    sh_s[6:0],
                                    (sh_s >= exp_ext_s_t'(SIG_W)));
      if (exp_s >= exp_ext_s_t'(FRAC_W)) begin
        q64 = mant64 << (exp_s[3:0] - 4'(FRAC_W));
        g   = 1'b0;
        rb  = 1'b0;
        sb  = 1'b0;
      end else begin
        q64             = 64'd0;
        q64[MANT_W-1:0] = sh_res[SIG_W-2:2];
        g               = sh_res[1];
        rb              = sh_res[0];
        sb              = sh_res[SIG_W];
      end

      inexact = g | rb | sb;
      unique case (rm_eff)
        mosaic_pkg::FP_RM_RNE: inc = g & (rb | sb | q64[0]);
        mosaic_pkg::FP_RM_RTZ: inc = 1'b0;
        mosaic_pkg::FP_RM_RDN: inc = (ua.sign == 1'b1) & inexact;
        mosaic_pkg::FP_RM_RUP: inc = (ua.sign == 1'b0) & inexact;
        mosaic_pkg::FP_RM_RMM: inc = g;
        default:               inc = g & (rb | sb | q64[0]);
      endcase
      mag65 = {1'b0, q64} + {64'd0, inc};

      out.round_ip   = mag65[63:0];
      out.round_inex = inexact;
      out.round_inc  = inc;

      s_neg_lim = i16_eff ? 65'h0_0000_0000_0000_8000
                          : (iw_eff ? 65'h0_8000_0000_0000_0000 : 65'h0_0000_0000_8000_0000);
      s_pos_lim = i16_eff ? 65'h0_0000_0000_0000_7FFF
                          : (iw_eff ? 65'h0_7FFF_FFFF_FFFF_FFFF : 65'h0_0000_0000_7FFF_FFFF);

      if (ua.is_nan) begin
        out.cvt_res.nv   = 1'b1;
        out.cvt_res.bits = is_eff ? smax : umax;
      end else if (ua.is_inf || (exp_s >= exp_ext_s_t'(64))) begin
        out.cvt_res.nv = 1'b1;
        if (is_eff) begin
          out.cvt_res.bits = ua.sign ? smin : smax;
        end else begin
          out.cvt_res.bits = ua.sign ? 64'd0 : umax;
        end
      end else if (ua.is_zero) begin
        out.cvt_res.bits = 64'd0;
      end else if (!is_eff) begin
        if (ua.sign) begin
          if (mag65 != 65'd0) out.cvt_res.nv = 1'b1;
          out.cvt_res.bits = 64'd0;
        end else if (i16_eff) begin
          if (mag65 > 65'h0_0000_0000_0000_FFFF) begin
            out.cvt_res.nv   = 1'b1;
            out.cvt_res.bits = umax;
          end else begin
            out.cvt_res.bits = {48'd0, mag65[15:0]};
            out.cvt_res.nx   = inexact;
          end
        end else if (iw_eff) begin
          if (mag65[64]) begin
            out.cvt_res.nv   = 1'b1;
            out.cvt_res.bits = umax;
          end else begin
            out.cvt_res.bits = mag65[63:0];
            out.cvt_res.nx   = inexact;
          end
        end else begin
          if (mag65 > 65'h0_0000_0000_FFFF_FFFF) begin
            out.cvt_res.nv   = 1'b1;
            out.cvt_res.bits = umax;
          end else begin
            out.cvt_res.bits = {32'd0, mag65[31:0]};
            out.cvt_res.nx   = inexact;
          end
        end
      end else begin
        if (ua.sign) begin
          if (mag65 > s_neg_lim) begin
            out.cvt_res.nv   = 1'b1;
            out.cvt_res.bits = smin;
          end else begin
            out.cvt_res.bits = (~q64) + {63'd0, ~inc};
            if (i16_eff)      out.cvt_res.bits = {{48{out.cvt_res.bits[15]}}, out.cvt_res.bits[15:0]};
            else if (!iw_eff) out.cvt_res.bits = {{32{out.cvt_res.bits[31]}}, out.cvt_res.bits[31:0]};
            out.cvt_res.nx   = inexact;
          end
        end else begin
          if (mag65 > s_pos_lim) begin
            out.cvt_res.nv   = 1'b1;
            out.cvt_res.bits = smax;
          end else begin
            if (i16_eff)     out.cvt_res.bits = {48'd0, mag65[15:0]};
            else if (iw_eff) out.cvt_res.bits = mag65[63:0];
            else             out.cvt_res.bits = {32'd0, mag65[31:0]};
            out.cvt_res.nx   = inexact;
          end
        end
      end

      if (is_fp80 && !out.cvt_res.nv) begin
        out.cvt_res.cc = {2'b00, inc, 1'b0};
      end

      if (is_cvtmod && !MutCvtmodSaturate) begin
        if (ua.is_nan || ua.is_inf || ua.is_zero || (exp_s < exp_ext_s_t'(0)) || (exp_s >= exp_ext_s_t'(84))) begin
          out.cvt_res.bits = 64'd0;
        end else begin
          if (exp_s >= exp_ext_s_t'(FRAC_W)) begin
            mod_lo = mant64[31:0] << 5'(exp_s - exp_ext_s_t'(FRAC_W));
          end else begin
            mod_lo = q64[31:0];
          end
          if (ua.sign) mod_lo = (~mod_lo) + 32'd1;
          out.cvt_res.bits = {{32{mod_lo[31]}}, mod_lo};
        end
      end
      return out;
    end
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // ==========================================================================
  // Unified Datapath Wiring & Elastic II=1 3-Stage / 11-Stage Split-Mul FPU
  // ==========================================================================
  localparam int unsigned FPU_PFLUSH_OCC_W = $clog2(ROB_N + 1);
  localparam int unsigned FPU_PFLUSH_SUM_W = FPU_PFLUSH_OCC_W + 1;

  // Shared circular-window ROB partial-flush precompute (replaces 12x chained sub+add+cmp!):
  //   - Bottleneck (R12 Sky130HD): Each of the 12 pipeline stages computed `dist = (idx >= head)
  //     ? (idx - head) : (ROB_N - head + idx); dist >= keep` (12 logic levels, 3.27ns -> 5.95ns
  //     through o_cancelled_ctr popcount).
  //   - Fix (ECE 551 algebraic hoisting): Compute cut = (head + keep) mod ROB_N ONCE across all
  //     12 stages; each stage only evaluates two parallel W-bit compares `(idx < head)` and
  //     `(idx >= cut)` combined by 1 mux (4 levels, ~1.0ns; saves 24 adders, 100% cycle-exact).
  //   - Contract: Bit-exact for all ROB_N >= 1, 0 <= head/idx < ROB_N, 0 <= keep <= ROB_N.
  /* verilator lint_off UNUSEDSIGNAL */
  logic [FPU_PFLUSH_SUM_W-1:0] pflush_sum_hk_c;
  logic                        pflush_wrap_c, pflush_all_c, pflush_none_c;
  logic [FPU_ROB_INDEX_W-1:0]  pflush_cut_c;
  /* verilator lint_on UNUSEDSIGNAL */
  assign pflush_sum_hk_c = FPU_PFLUSH_SUM_W'(pflush_head_i) + FPU_PFLUSH_SUM_W'(pflush_keep_i);
  assign pflush_wrap_c   = (pflush_sum_hk_c >= FPU_PFLUSH_SUM_W'(ROB_N));
  assign pflush_all_c    = (pflush_keep_i == '0);
  assign pflush_none_c   = (pflush_keep_i >= FPU_PFLUSH_OCC_W'(ROB_N));
  assign pflush_cut_c    = pflush_wrap_c
                           ? FPU_ROB_INDEX_W'(pflush_sum_hk_c - FPU_PFLUSH_SUM_W'(ROB_N))
                           : FPU_ROB_INDEX_W'(pflush_sum_hk_c);

  // ECE 551/552 Teaching Note — Circular ROB Partial-Flush Age Comparator:
  //   - Bottleneck: Computing `(idx - head) mod ROB_N >= keep` per pipeline stage places an
  //     extra subtractor on every stage's valid/flush cone across 11 deep pipeline stages.
  //   - Fix: Pre-compute `cut = (head + keep) mod ROB_N` and `wrap` ONCE at the top level, then
  //     reduce each stage's younger-than-cut test to two parallel magnitude compares (`< head`,
  //     `>= cut`) plus a 2:1 wrap mux (~5 logic levels). `SLIM_VPU_FP64` folds this to `1'b0`.
  //   - Contract: Exact circular-buffer age match on single-cycle `pflush_valid_i`; zero extra
  //     latency; cleanly squashes only speculative entries younger than the mispredicted ROB slot.
  function automatic logic fpu_rob_younger(input logic [FPU_ROB_INDEX_W-1:0] idx);
    logic lt_h, ge_c, in_flush_win;
    if (SLIM_VPU_FP64) begin
      fpu_rob_younger = 1'b0;
    end else begin
      lt_h         = (idx < pflush_head_i);
      ge_c         = (idx >= pflush_cut_c);
      in_flush_win = pflush_wrap_c ? (lt_h && ge_c) : (lt_h || ge_c);
      fpu_rob_younger = pflush_valid_i && (pflush_all_c || (!pflush_none_c && in_flush_win));
    end
  endfunction

  // -------------------------------------- High-Fmax 15-FO4 Helper Primitives
  // Used exclusively by USE_PIPE_DEEP=1 (zero impact on PIPE_FMA=0/1 modes).
  typedef struct packed {
    logic               sign;
    logic [10:0]        exp_raw;
    logic signed [13:0] bias;
    logic [51:0]        frac52;
    logic [6:0]         nz8;
    logic [20:0]        lzc3_packed;
    logic               is_zero;
    logic               is_sub;
    logic               is_inf;
    logic               is_nan;
    logic               is_snan;
  } fp_unp_p0a_t;

  typedef struct packed {
    logic [70:0] s;
    logic [70:0] c;
  } fpu_csa71_t;

  typedef struct packed {
    logic [105:0] s;
    logic [105:0] c;
  } fpu_csa106_t;

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [2:0] fpu_lzc8(input logic [7:0] x);
    if      (x[7]) fpu_lzc8 = 3'd0;
    else if (x[6]) fpu_lzc8 = 3'd1;
    else if (x[5]) fpu_lzc8 = 3'd2;
    else if (x[4]) fpu_lzc8 = 3'd3;
    else if (x[3]) fpu_lzc8 = 3'd4;
    else if (x[2]) fpu_lzc8 = 3'd5;
    else if (x[1]) fpu_lzc8 = 3'd6;
    else           fpu_lzc8 = 3'd7;
  endfunction

  function automatic fp_unp_p0a_t fpuc_unpack_p0a(input logic [63:0] bits,
                                                  input logic [1:0]  fc);
    fp_unp_p0a_t r;
    logic [10:0] exp_max;
    logic [55:0] f56;
    logic        frac_zero;
    begin
      r = '0;
      if (SLIM_VPU_FP64) begin
        // Shared VPU FP64 engine only executes FP64 (D) and FP32 (S) widen/narrow ops
        if (fc == FPU_FMT_S) begin
          r.sign    = bits[31];
          r.exp_raw = {3'b000, bits[30:23]};
          exp_max   = 11'd255;
          r.bias    = 14'sd127;
          r.frac52  = {bits[22:0], 29'd0};
        end else begin
          r.sign    = bits[63];
          r.exp_raw = bits[62:52];
          exp_max   = 11'd2047;
          r.bias    = 14'sd1023;
          r.frac52  = bits[51:0];
        end
      end else begin
        unique case (fc)
          FPU_FMT_D: begin
            r.sign    = bits[63];
            r.exp_raw = bits[62:52];
            exp_max   = 11'd2047;
            r.bias    = 14'sd1023;
            r.frac52  = bits[51:0];
          end
          FPU_FMT_S: begin
            r.sign    = bits[31];
            r.exp_raw = {3'b000, bits[30:23]};
            exp_max   = 11'd255;
            r.bias    = 14'sd127;
            r.frac52  = {bits[22:0], 29'd0};
          end
          FPU_FMT_H: begin
            r.sign    = bits[15];
            r.exp_raw = {6'b000000, bits[14:10]};
            exp_max   = 11'd31;
            r.bias    = 14'sd15;
            r.frac52  = {bits[9:0], 42'd0};
          end
          default: begin // FPU_FMT_BF16
            r.sign    = bits[15];
            r.exp_raw = {3'b000, bits[14:7]};
            exp_max   = 11'd255;
            r.bias    = 14'sd127;
            r.frac52  = {bits[6:0], 45'd0};
          end
        endcase
      end
      f56 = {r.frac52, 4'b0000};
      for (int k = 0; k < 7; k++) begin
        r.nz8[k]                = |f56[k*8 +: 8];
        r.lzc3_packed[k*3 +: 3] = fpu_lzc8(f56[k*8 +: 8]);
      end
      frac_zero = ~(|r.nz8);
      r.is_zero = (r.exp_raw == 11'd0) && frac_zero;
      r.is_sub  = (r.exp_raw == 11'd0) && !frac_zero;
      r.is_inf  = (r.exp_raw == exp_max) && frac_zero;
      r.is_nan  = (r.exp_raw == exp_max) && !frac_zero;
      r.is_snan = r.is_nan && !r.frac52[51];
      return r;
    end
  endfunction

  function automatic fp_unpack_t fpuc_unpack_p0b(input fp_unp_p0a_t u0);
    fp_unpack_t r;
    logic [5:0] lzc;
    begin
      r         = '0;
      r.sign    = u0.sign;
      r.is_zero = u0.is_zero;
      r.is_sub  = u0.is_sub;
      r.is_inf  = u0.is_inf;
      r.is_nan  = u0.is_nan;
      r.is_snan = u0.is_snan;
      if      (u0.nz8[6]) lzc = {3'd0, u0.lzc3_packed[20:18]};
      else if (u0.nz8[5]) lzc = {3'd1, u0.lzc3_packed[17:15]};
      else if (u0.nz8[4]) lzc = {3'd2, u0.lzc3_packed[14:12]};
      else if (u0.nz8[3]) lzc = {3'd3, u0.lzc3_packed[11:9]};
      else if (u0.nz8[2]) lzc = {3'd4, u0.lzc3_packed[8:6]};
      else if (u0.nz8[1]) lzc = {3'd5, u0.lzc3_packed[5:3]};
      else if (u0.nz8[0]) lzc = {3'd6, u0.lzc3_packed[2:0]};
      else                lzc = 6'd52;

      if (u0.is_zero) begin
        r.exp  = -14'sd4096;
        r.mant = 53'd0;
      end else if (u0.is_sub) begin
        r.mant = {1'b0, u0.frac52} << (lzc + 6'd1);
        r.exp  = -u0.bias - $signed({8'b0, lzc});
      end else if (u0.is_inf || u0.is_nan) begin
        r.exp  = 14'sd0;
        r.mant = {1'b0, u0.frac52};
      end else begin
        r.mant = {1'b1, u0.frac52};
        r.exp  = $signed({3'b000, u0.exp_raw}) - u0.bias;
      end
      return r;
    end
  endfunction

  function automatic fpu_csa71_t fpu_csa3_71(input logic [70:0] a,
                                             input logic [70:0] b,
                                             input logic [70:0] c);
    fpu_csa71_t r;
    begin
      r.s = a ^ b ^ c;
      r.c = {((a[69:0] & b[69:0]) | (a[69:0] & c[69:0]) | (b[69:0] & c[69:0])), 1'b0};
      return r;
    end
  endfunction

  // ECE 551/552 Teaching Note — 2-Phase Split 53x53 Mantissa Multiplier (Stage p1a -> p1b):
  //   - Bottleneck (Wave 14C): A monolithic single-cycle 53x53 multiply + final 106-bit carry-
  //     propagate adder (CPA) dominated the FMA critical path (~2.2 ns N45 / ~10 ns Sky130HD,
  //     451 MHz / 100 MHz ceiling) and forced high fanout on multiplier operand bits.
  //   - Structural Fix:
  //     * Phase A (`p1a`, here): Decompose 53x53 into three independent 18x53 slices, each
  //       reduced by a pure 6-level 3:2 Wallace carry-save adder (CSA) tree with ZERO CPA.
  //       Three dedicated fanout-capped operand copies (`b_lo/mid/hi`, <= 18 loads/FF) keep
  //       stage depth <= 15 FO4 (~0.80 ns N45 / ~3.6 ns Sky130HD).
  //     * Phase B (`p1b`, `fpu_csa3_106` + `fpu_add106_csel` below): Compress the 6 registered
  //       carry-save vectors (3x sum + 3x carry) via 4-level 106-bit CSA, then resolve the
  //       final 106-bit product with a 26x4+2b Carry-Select + 5-level Kogge-Stone prefix CPA.
  //   - Stage Contract: Exact 106-bit IEEE-754 mantissa product across 2 pipeline cycles (`p1a`,
  //     `p1b`), II = 1.00, full stall/flush support; trades ~380 carry-save pipeline FFs for
  //     ~1.7x Fmax uplift (451 -> 766 MHz N45, 100 -> 180 MHz Sky130HD).
  function automatic fpu_csa71_t fpu_mul18x53_csa(input logic [52:0] a,
                                                  input logic [17:0] b_lo,
                                                  input logic [17:0] b_mid,
                                                  input logic [17:0] b_hi);
    logic [70:0] l0 [18];
    logic [70:0] l1 [12];
    logic [70:0] l2 [8];
    logic [70:0] l3 [6];
    logic [70:0] l4 [4];
    logic [70:0] l5 [3];
    fpu_csa71_t  t;
    begin
      for (int k = 0; k < 18; k++) begin
        logic [52:0] row_a;
        row_a = {b_hi[k] ? a[52:36] : 17'd0,
                 b_mid[k] ? a[35:18] : 18'd0,
                 b_lo[k]  ? a[17:0]  : 18'd0};
        l0[k] = {18'd0, row_a} << k;
      end
      for (int i = 0; i < 6; i++) begin
        t           = fpu_csa3_71(l0[3*i], l0[3*i + 1], l0[3*i + 2]);
        l1[2*i]     = t.s;
        l1[2*i + 1] = t.c;
      end
      for (int i = 0; i < 4; i++) begin
        t           = fpu_csa3_71(l1[3*i], l1[3*i + 1], l1[3*i + 2]);
        l2[2*i]     = t.s;
        l2[2*i + 1] = t.c;
      end
      for (int i = 0; i < 2; i++) begin
        t           = fpu_csa3_71(l2[3*i], l2[3*i + 1], l2[3*i + 2]);
        l3[2*i]     = t.s;
        l3[2*i + 1] = t.c;
      end
      l3[4] = l2[6];
      l3[5] = l2[7];
      for (int i = 0; i < 2; i++) begin
        t           = fpu_csa3_71(l3[3*i], l3[3*i + 1], l3[3*i + 2]);
        l4[2*i]     = t.s;
        l4[2*i + 1] = t.c;
      end
      t     = fpu_csa3_71(l4[0], l4[1], l4[2]);
      l5[0] = t.s;
      l5[1] = t.c;
      l5[2] = l4[3];
      return fpu_csa3_71(l5[0], l5[1], l5[2]);
    end
  endfunction

  function automatic fpu_csa106_t fpu_csa3_106(input logic [105:0] a,
                                               input logic [105:0] b,
                                               input logic [105:0] c);
    fpu_csa106_t r;
    begin
      r.s = a ^ b ^ c;
      r.c = {((a[104:0] & b[104:0]) | (a[104:0] & c[104:0]) | (b[104:0] & c[104:0])), 1'b0};
      return r;
    end
  endfunction

  // 26x4 + 2-bit Carry-Select + 5-Level Kogge-Stone Prefix 106-bit CPA (low Sky130HD & N45 delay!)
  function automatic logic [105:0] fpu_add106_csel(input logic [105:0] a,
                                                   input logic [105:0] b);
    logic [105:0] sum_v;
    logic [3:0]   s0 [26], s1 [26];
    logic [1:0]   s0_26, s1_26;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [26:0]  g0, p0, g1, p1, g2, p2, g3, p3, g4, p4, g5;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [2:0]   a0_26, a1_26;
    begin
      sum_v = 106'd0;
      for (int i = 0; i < 26; i++) begin
        logic [4:0] a0, a1;
        a0    = {1'b0, a[i*4 +: 4]} + {1'b0, b[i*4 +: 4]};
        a1    = {1'b0, a[i*4 +: 4]} + {1'b0, b[i*4 +: 4]} + 5'd1;
        s0[i] = a0[3:0];
        s1[i] = a1[3:0];
        g0[i] = a0[4];
        p0[i] = (i == 0) ? 1'b0 : a1[4];
      end
      a0_26  = {1'b0, a[105:104]} + {1'b0, b[105:104]};
      a1_26  = {1'b0, a[105:104]} + {1'b0, b[105:104]} + 3'd1;
      s0_26  = a0_26[1:0];
      s1_26  = a1_26[1:0];
      g0[26] = a0_26[2];
      p0[26] = a1_26[2];
      for (int i = 0; i < 27; i++) begin
        g1[i] = (i >= 1) ? (g0[i] | (p0[i] & g0[i - 1])) : g0[i];
        p1[i] = (i >= 1) ? (p0[i] & p0[i - 1])           : p0[i];
      end
      for (int i = 0; i < 27; i++) begin
        g2[i] = (i >= 2) ? (g1[i] | (p1[i] & g1[i - 2])) : g1[i];
        p2[i] = (i >= 2) ? (p1[i] & p1[i - 2])           : p1[i];
      end
      for (int i = 0; i < 27; i++) begin
        g3[i] = (i >= 4) ? (g2[i] | (p2[i] & g2[i - 4])) : g2[i];
        p3[i] = (i >= 4) ? (p2[i] & p2[i - 4])           : p2[i];
      end
      for (int i = 0; i < 27; i++) begin
        g4[i] = (i >= 8) ? (g3[i] | (p3[i] & g3[i - 8])) : g3[i];
        p4[i] = (i >= 8) ? (p3[i] & p3[i - 8])           : p3[i];
      end
      for (int i = 0; i < 27; i++) begin
        g5[i] = (i >= 16) ? (g4[i] | (p4[i] & g4[i - 16])) : g4[i];
      end
      sum_v[3:0] = s0[0];
      for (int i = 1; i < 26; i++) begin
        sum_v[i*4 +: 4] = g5[i - 1] ? s1[i] : s0[i];
      end
      sum_v[105:104] = g5[25] ? s1_26 : s0_26;
      return sum_v;
    end
  endfunction

  // 13x8 + 1x4 Carry-Select + 4-Level Kogge-Stone Prefix 109-bit Adder (~9 levels)
  function automatic logic [108:0] fpu_add109_csel(input logic [107:0] a,
                                                   input logic [107:0] b,
                                                   input logic         cin);
    logic [108:0] sum_v;
    logic [7:0]   s0 [13], s1 [13];
    logic [3:0]   s0_13, s1_13;
    logic [13:0]  g0, p0, g1, p1, g2, p2, g3, p3, g4;
    logic [4:0]   a0_13, a1_13;
    begin
      sum_v = 109'd0;
      for (int i = 0; i < 13; i++) begin
        logic [8:0] a0, a1;
        a0    = {1'b0, a[i*8 +: 8]} + {1'b0, b[i*8 +: 8]};
        a1    = {1'b0, a[i*8 +: 8]} + {1'b0, b[i*8 +: 8]} + 9'd1;
        s0[i] = a0[7:0];
        s1[i] = a1[7:0];
        g0[i] = (i == 0) ? (cin ? a1[8] : a0[8]) : a0[8];
        p0[i] = (i == 0) ? 1'b0                  : a1[8];
      end
      a0_13  = {1'b0, a[107:104]} + {1'b0, b[107:104]};
      a1_13  = {1'b0, a[107:104]} + {1'b0, b[107:104]} + 5'd1;
      s0_13  = a0_13[3:0];
      s1_13  = a1_13[3:0];
      g0[13] = a0_13[4];
      p0[13] = a1_13[4];
      for (int i = 0; i < 14; i++) begin
        g1[i] = (i >= 1) ? (g0[i] | (p0[i] & g0[i - 1])) : g0[i];
        p1[i] = (i >= 1) ? (p0[i] & p0[i - 1])           : p0[i];
      end
      for (int i = 0; i < 14; i++) begin
        g2[i] = (i >= 2) ? (g1[i] | (p1[i] & g1[i - 2])) : g1[i];
        p2[i] = (i >= 2) ? (p1[i] & p1[i - 2])           : p1[i];
      end
      for (int i = 0; i < 14; i++) begin
        g3[i] = (i >= 4) ? (g2[i] | (p2[i] & g2[i - 4])) : g2[i];
        p3[i] = (i >= 4) ? (p2[i] & p2[i - 4])           : p2[i];
      end
      for (int i = 0; i < 14; i++) begin
        g4[i] = (i >= 8) ? (g3[i] | (p3[i] & g3[i - 8])) : g3[i];
      end
      sum_v[7:0] = cin ? s1[0] : s0[0];
      for (int i = 1; i < 13; i++) begin
        sum_v[i*8 +: 8] = g4[i - 1] ? s1[i] : s0[i];
      end
      sum_v[107:104] = g4[12] ? s1_13 : s0_13;
      sum_v[108]     = g4[13];
      return sum_v;
    end
  endfunction

  // 8x8-bit Carry-Select 64-bit Incrementer ({cout, q+inc})
  function automatic logic [64:0] fpu_inc64_csel(input logic [63:0] q,
                                                 input logic        inc);
    logic [7:0]  bp1 [8];
    logic [7:0]  all1, cin_b;
    logic [64:0] r;
    begin
      r = 65'd0;
      for (int i = 0; i < 8; i++) begin
        bp1[i]  = q[i*8 +: 8] + 8'd1;
        all1[i] = &q[i*8 +: 8];
      end
      cin_b[0] = inc;
      cin_b[1] = inc & all1[0];
      cin_b[2] = inc & (&all1[1:0]);
      cin_b[3] = inc & (&all1[2:0]);
      cin_b[4] = inc & (&all1[3:0]);
      cin_b[5] = inc & (&all1[4:0]);
      cin_b[6] = inc & (&all1[5:0]);
      cin_b[7] = inc & (&all1[6:0]);
      r[64]    = inc & (&all1[7:0]);
      for (int i = 0; i < 8; i++) begin
        r[i*8 +: 8] = cin_b[i] ? bp1[i] : q[i*8 +: 8];
      end
      return r;
    end
  endfunction

  // 7-Block (6x8 + 6) Carry-Select 54-bit Incrementer (~6 levels, 2 levels from `inc`!)
  function automatic logic [54:0] fpu_inc54_csel(input logic [53:0] q,
                                                 input logic        inc);
    logic [7:0]  bp1 [6];
    logic [5:0]  b6_p1;
    logic [6:0]  all1, cin_b;
    logic [54:0] r;
    begin
      r = 55'd0;
      for (int i = 0; i < 6; i++) begin
        bp1[i]  = q[i*8 +: 8] + 8'd1;
        all1[i] = &q[i*8 +: 8];
      end
      b6_p1   = q[53:48] + 6'd1;
      all1[6] = &q[53:48];
      cin_b[0] = inc;
      cin_b[1] = inc & all1[0];
      cin_b[2] = inc & (&all1[1:0]);
      cin_b[3] = inc & (&all1[2:0]);
      cin_b[4] = inc & (&all1[3:0]);
      cin_b[5] = inc & (&all1[4:0]);
      cin_b[6] = inc & (&all1[5:0]);
      r[54]    = inc & (&all1[6:0]);
      for (int i = 0; i < 6; i++) begin
        r[i*8 +: 8] = cin_b[i] ? bp1[i] : q[i*8 +: 8];
      end
      r[53:48] = cin_b[6] ? b6_p1 : q[53:48];
      return r;
    end
  endfunction

  // 7x8 + 4-bit Carry-Select 60-bit Unsigned Adder (for 3*aux in DS_PREP2)
  function automatic logic [59:0] fpu_add60_csel(input logic [59:0] a,
                                                 input logic [59:0] b);
    logic [59:0] sum_v;
    logic [7:0]  s0 [7], s1 [7];
    logic [3:0]  s0_7, s1_7;
    logic [7:0]  g0, p0, g1, p1, g2, p2, g3;
    logic [4:0]  a0_7, a1_7;
    begin
      sum_v = 60'd0;
      for (int i = 0; i < 7; i++) begin
        logic [8:0] a0, a1;
        a0    = {1'b0, a[i*8 +: 8]} + {1'b0, b[i*8 +: 8]};
        a1    = {1'b0, a[i*8 +: 8]} + {1'b0, b[i*8 +: 8]} + 9'd1;
        s0[i] = a0[7:0];
        s1[i] = a1[7:0];
        g0[i] = a0[8];
        p0[i] = (i == 0) ? 1'b0 : a1[8];
      end
      a0_7  = {1'b0, a[59:56]} + {1'b0, b[59:56]};
      a1_7  = {1'b0, a[59:56]} + {1'b0, b[59:56]} + 5'd1;
      s0_7  = a0_7[3:0];
      s1_7  = a1_7[3:0];
      g0[7] = a0_7[4];
      p0[7] = a1_7[4];
      for (int i = 0; i < 8; i++) begin
        g1[i] = (i >= 1) ? (g0[i] | (p0[i] & g0[i - 1])) : g0[i];
        p1[i] = (i >= 1) ? (p0[i] & p0[i - 1])           : p0[i];
      end
      for (int i = 0; i < 8; i++) begin
        g2[i] = (i >= 2) ? (g1[i] | (p1[i] & g1[i - 2])) : g1[i];
        p2[i] = (i >= 2) ? (p1[i] & p1[i - 2])           : p1[i];
      end
      for (int i = 0; i < 8; i++) begin
        g3[i] = (i >= 4) ? (g2[i] | (p2[i] & g2[i - 4])) : g2[i];
      end
      sum_v[7:0] = s0[0];
      for (int i = 1; i < 7; i++) begin
        sum_v[i*8 +: 8] = g3[i - 1] ? s1[i] : s0[i];
      end
      sum_v[59:56] = g3[6] ? s1_7 : s0_7;
      return sum_v;
    end
  endfunction

  // 7x8 + 4-bit Carry-Select 60-bit Raw Subtractor ({ge, a - b} -- NO internal restore mux!)
  function automatic logic [60:0] fpu_sub60_raw(input logic [59:0] a,
                                                input logic [59:0] b);
    logic [59:0] bi, sub_v;
    logic [7:0]  s0 [7], s1 [7];
    logic [3:0]  s0_7, s1_7;
    logic [7:0]  g0, p0, g1, p1, g2, p2, g3;
    logic [4:0]  a0_7, a1_7;
    begin
      bi = ~b;
      for (int i = 0; i < 7; i++) begin
        logic [8:0] a0, a1;
        a0    = {1'b0, a[i*8 +: 8]} + {1'b0, bi[i*8 +: 8]};
        a1    = {1'b0, a[i*8 +: 8]} + {1'b0, bi[i*8 +: 8]} + 9'd1;
        s0[i] = a0[7:0];
        s1[i] = a1[7:0];
        g0[i] = (i == 0) ? a1[8] : a0[8];
        p0[i] = (i == 0) ? 1'b0  : a1[8];
      end
      a0_7  = {1'b0, a[59:56]} + {1'b0, bi[59:56]};
      a1_7  = {1'b0, a[59:56]} + {1'b0, bi[59:56]} + 5'd1;
      s0_7  = a0_7[3:0];
      s1_7  = a1_7[3:0];
      g0[7] = a0_7[4];
      p0[7] = a1_7[4];
      for (int i = 0; i < 8; i++) begin
        g1[i] = (i >= 1) ? (g0[i] | (p0[i] & g0[i - 1])) : g0[i];
        p1[i] = (i >= 1) ? (p0[i] & p0[i - 1])           : p0[i];
      end
      for (int i = 0; i < 8; i++) begin
        g2[i] = (i >= 2) ? (g1[i] | (p1[i] & g1[i - 2])) : g1[i];
        p2[i] = (i >= 2) ? (p1[i] & p1[i - 2])           : p1[i];
      end
      for (int i = 0; i < 8; i++) begin
        g3[i] = (i >= 4) ? (g2[i] | (p2[i] & g2[i - 4])) : g2[i];
      end
      sub_v[7:0] = s1[0];
      for (int i = 1; i < 7; i++) begin
        sub_v[i*8 +: 8] = g3[i - 1] ? s1[i] : s0[i];
      end
      sub_v[59:56] = g3[6] ? s1_7 : s0_7;
      return {g3[7], sub_v};
    end
  endfunction

  // Fast 4x14-bit parallel 53-bit unsigned compare ({gt, lt, eq})
  function automatic logic [2:0] fpu_cmp53_fast(input logic [52:0] a,
                                                input logic [52:0] b);
    logic [3:0] gt_k, lt_k, eq_k;
    logic       gt_v, lt_v, eq_v;
    begin
      for (int k = 0; k < 4; k++) begin
        logic [13:0] ak, bk;
        ak      = (k == 3) ? {3'b000, a[52:42]} : a[k*14 +: 14];
        bk      = (k == 3) ? {3'b000, b[52:42]} : b[k*14 +: 14];
        gt_k[k] = (ak > bk);
        lt_k[k] = (ak < bk);
        eq_k[k] = (ak == bk);
      end
      eq_v = &eq_k;
      gt_v = gt_k[3] | (eq_k[3] & gt_k[2]) | (eq_k[3] & eq_k[2] & gt_k[1]) | (eq_k[3] & eq_k[2] & eq_k[1] & gt_k[0]);
      lt_v = lt_k[3] | (eq_k[3] & lt_k[2]) | (eq_k[3] & eq_k[2] & lt_k[1]) | (eq_k[3] & eq_k[2] & eq_k[1] & lt_k[0]);
      return {gt_v, lt_v, eq_v};
    end
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  typedef enum logic [2:0] {
    DS_IDLE  = 3'd0,
    DS_DIV   = 3'd1,
    DS_SQRT  = 3'd2,
    DS_PREP1 = 3'd3,
    DS_PREP2 = 3'd4,
    DS_FIN   = 3'd5
  } ds_state_e;

  // Control / valid / counter registers (cleanly reset on rst_i).
  ds_state_e   ds_state_r;
  logic        res_valid_r;
  logic [7:0]  lat_r;
  logic [6:0]  iter_r;
  logic        ds_special_r;
  logic [31:0] accepted_r, completed_r, cancelled_r, killed_r;

  // Bulk datapath payload registers (unreset, always written before read).
  logic [FPU_ROB_INDEX_W-1:0] res_rob_r;
  logic [FPU_ROB_GEN_W-1:0]   res_gen_r;
  logic [FPU_UOP_INDEX_W-1:0] res_uop_r;
  logic [63:0]                res_data_r;
  logic [4:0]                 res_flags_r;
  logic [15:0]                res_hi16_out_c;
  logic [3:0]                 res_cc_out_c;

  // Shared DIV/SQRT working datapath + metadata registers (unreset).
  logic [2:0]                 ds_rm_r;
  logic [FPU_ROB_INDEX_W-1:0] ds_rob_r;
  logic [FPU_ROB_GEN_W-1:0]   ds_gen_r;
  logic [FPU_UOP_INDEX_W-1:0] ds_uop_r;
  logic [63:0]                ds_special_bits_r;
  logic [4:0]                 ds_special_flags_r;
  logic                       ds_sign_r;
  logic                       ds_qlead_r;
  logic                       ds_tail_nz_r;

  // Parameterized DIV/SQRT registers for !USE_PIPE_DEEP (single shared engine!).
  /* verilator lint_off UNUSEDSIGNAL */
  logic [2:0]                 ds_fmt3_r;
  logic [1:0]                 ds_pc_r;
  logic                       ds_is_fp80_r;
  logic                       ds_fp80_cc_en_r;
  logic                       ds_is_int_r;
  logic                       ds_int_is_rem_r;
  logic                       ds_int_w_r;
  logic                       ds_int_rneg_r;
  logic [15:0]                ds_special_hi16_r;
  logic [3:0]                 ds_special_cc_r;
  logic [DS_REM_W-1:0]        ds_rem_w_r;
  logic [DS_QUOT_W-1:0]       ds_quot_w_r;
  logic [DS_AUX_W-1:0]        ds_aux_w_r;
  logic signed [EXP_W-1:0]    ds_exp_w_r;
  /* verilator lint_on UNUSEDSIGNAL */

  // --------------------------------------------------- format & op decode
  logic [1:0] op_fmt_c, src_fmt_c, dst_fmt_c;
  logic       op_is_addsub_c, op_is_mul_c, op_is_fma4_c, op_uses_fma_c;
  logic       op_is_div_c, op_is_sqrt_c;
  logic       op_is_cvt_if_c, op_is_cvt_ff_c, op_is_round_c, op_uses_rnd_pipe_c;
  logic       op_is_cvtmod_c;
  logic       fma_neg_p_c, fma_neg_c_c;

  // W4 v3.1 FP80 & Integer Borrow unified decode
  /* verilator lint_off UNUSEDSIGNAL */
  logic       int_borrow_eff_c, int_is_mul_c, int_is_div_c;
  logic       fp80_en_eff_c, fp80_aux_rndint_c, fp80_aux_fscale_c, fp80_aux_cvt_c, fp80_aux_any_c;
  logic [1:0] narrow_fmt_c;
  logic [2:0] op_fmt3_c, src_fmt3_c, dst_fmt3_c;
  logic [1:0] fp80_pc_eff_c;
  logic       fp80_cc_en_c, fp80_i16_c;
  logic       op_is_addsub_w_c, op_is_mul_w_c, op_uses_fma_w_c;
  logic       op_is_div_w_c, op_is_sqrt_w_c;
  logic       op_is_cvt_if_w_c, op_is_round_w_c, op_uses_rnd_pipe_w_c, op_is_cvtmod_w_c;
  /* verilator lint_on UNUSEDSIGNAL */

  assign op_fmt_c  = fpuc_op_fmt(req_op_i, req_fmt_i, req_fmt_ext_en_i, req_fmt_ext_i);
  assign src_fmt_c = fpuc_src_fmt(req_op_i, op_fmt_c, req_fmt_ext_en_i, req_fmt_ext_i);
  assign dst_fmt_c = fpuc_dst_fmt(req_op_i, op_fmt_c, req_fmt_ext_en_i, req_fmt_ext_i);

  assign op_is_addsub_c = (req_op_i == mosaic_pkg::FP_ADD) ||
                          (req_op_i == mosaic_pkg::FP_SUB);
  assign op_is_mul_c    = (req_op_i == mosaic_pkg::FP_MUL);
  assign op_is_fma4_c   = (req_op_i == mosaic_pkg::FP_MADD)    ||
                          (req_op_i == mosaic_pkg::FP_MSUB)    ||
                          (req_op_i == mosaic_pkg::FP_NMADD)   ||
                          (req_op_i == mosaic_pkg::FP_NMSUB)   ||
                          (req_op_i == mosaic_pkg::FP_MADD_H)  ||
                          (req_op_i == mosaic_pkg::FP_MSUB_H)  ||
                          (req_op_i == mosaic_pkg::FP_NMADD_H) ||
                          (req_op_i == mosaic_pkg::FP_NMSUB_H);
  assign op_uses_fma_c  = op_is_addsub_c || op_is_mul_c || op_is_fma4_c;

  assign op_is_div_c    = (req_op_i == mosaic_pkg::FP_DIV) ||
                          (req_op_i == mosaic_pkg::FP_DIV_H);
  assign op_is_sqrt_c   = (req_op_i == mosaic_pkg::FP_SQRT) ||
                          (req_op_i == mosaic_pkg::FP_SQRT_H);

  assign op_is_cvt_if_c = (req_op_i == mosaic_pkg::FP_CVT_IF);
  assign op_is_cvt_ff_c = (req_op_i == mosaic_pkg::FP_CVT_FS)  ||
                          (req_op_i == mosaic_pkg::FP_CVT_SF)  ||
                          (req_op_i == mosaic_pkg::FP_CVT_S_H) ||
                          (req_op_i == mosaic_pkg::FP_CVT_D_H) ||
                          (req_op_i == mosaic_pkg::FP_CVT_H_S) ||
                          (req_op_i == mosaic_pkg::FP_CVT_H_D);
  assign op_is_round_c  = (req_op_i == mosaic_pkg::FP_ROUND) ||
                          (req_op_i == mosaic_pkg::FP_ROUNDNX);
  assign op_uses_rnd_pipe_c = op_is_cvt_if_c || op_is_cvt_ff_c || op_is_round_c;
  assign op_is_cvtmod_c = (req_op_i == mosaic_pkg::FP_CVTMOD);

  assign fma_neg_p_c = (req_op_i == mosaic_pkg::FP_NMADD)   ||
                       (req_op_i == mosaic_pkg::FP_NMSUB)   ||
                       (req_op_i == mosaic_pkg::FP_NMADD_H) ||
                       (req_op_i == mosaic_pkg::FP_NMSUB_H);
  assign fma_neg_c_c = (req_op_i == mosaic_pkg::FP_SUB)     ||
                       (req_op_i == mosaic_pkg::FP_MSUB)    ||
                       (req_op_i == mosaic_pkg::FP_NMADD)   ||
                       (req_op_i == mosaic_pkg::FP_MSUB_H)  ||
                       (req_op_i == mosaic_pkg::FP_NMADD_H);

  assign int_borrow_eff_c  = USE_FP80 && req_int_borrow_en_i;
  assign int_is_mul_c      = int_borrow_eff_c && !req_int_borrow_op_i[2];
  assign int_is_div_c      = int_borrow_eff_c &&  req_int_borrow_op_i[2];
  assign fp80_en_eff_c     = USE_FP80 && req_fp80_en_i && !int_borrow_eff_c;
  assign fp80_aux_rndint_c = fp80_en_eff_c && (req_fp80_aux_op_i == 2'd1);
  assign fp80_aux_fscale_c = fp80_en_eff_c && (req_fp80_aux_op_i == 2'd2);
  assign fp80_aux_cvt_c    = fp80_en_eff_c && (req_fp80_aux_op_i == 2'd3);
  assign fp80_aux_any_c    = fp80_aux_rndint_c || fp80_aux_fscale_c || fp80_aux_cvt_c;
  assign narrow_fmt_c      = req_fmt_ext_en_i ? req_fmt_ext_i
                                              : (req_fmt_i ? FPU_FMT_S : FPU_FMT_D);
  assign op_fmt3_c         = fp80_en_eff_c ? FPU_FMT3_FP80 : {1'b0, op_fmt_c};
  assign src_fmt3_c        = fp80_aux_cvt_c
                             ? (req_fp80_to_narrow_i ? FPU_FMT3_FP80 : {1'b0, narrow_fmt_c})
                             : (fp80_en_eff_c ? FPU_FMT3_FP80 : {1'b0, src_fmt_c});
  assign dst_fmt3_c        = fp80_aux_cvt_c
                             ? (req_fp80_to_narrow_i ? {1'b0, narrow_fmt_c} : FPU_FMT3_FP80)
                             : (fp80_en_eff_c ? FPU_FMT3_FP80 : {1'b0, dst_fmt_c});

  assign op_is_addsub_w_c     = !int_borrow_eff_c && !fp80_aux_any_c && op_is_addsub_c;
  assign op_is_mul_w_c        = !int_borrow_eff_c && !fp80_aux_any_c && op_is_mul_c;
  assign op_uses_fma_w_c      = int_is_mul_c ||
                                (!int_borrow_eff_c && !fp80_aux_any_c && op_uses_fma_c);
  assign op_is_div_w_c        = int_is_div_c ||
                                (!int_borrow_eff_c && !fp80_aux_any_c && op_is_div_c);
  assign op_is_sqrt_w_c       = !int_borrow_eff_c && !fp80_aux_any_c && op_is_sqrt_c;
  assign op_is_cvt_if_w_c     = !int_borrow_eff_c && !fp80_aux_any_c && op_is_cvt_if_c;
  assign op_is_round_w_c      = !int_borrow_eff_c && !fp80_aux_any_c && op_is_round_c;
  assign op_uses_rnd_pipe_w_c = !int_borrow_eff_c &&
                                (fp80_aux_any_c || op_uses_rnd_pipe_c);
  assign op_is_cvtmod_w_c     = !int_borrow_eff_c && !fp80_aux_any_c && op_is_cvtmod_c;
  // x87 FCW.PC applies strictly to FP80 arithmetic ops (FADD/FSUB/FMUL/FMA/FDIV/FSQRT).
  assign fp80_pc_eff_c        = (fp80_en_eff_c && !fp80_aux_any_c &&
                                 (op_uses_fma_c || op_is_div_c || op_is_sqrt_c))
                                ? req_fp80_pc_i : 2'b11;
  assign fp80_cc_en_c         = fp80_en_eff_c;
  assign fp80_i16_c           = fp80_en_eff_c && !fp80_aux_any_c &&
                                req_fmt_ext_en_i && (req_fmt_ext_i == FPU_FMT_H) && !req_iw_i;

  // ------------------------------------------------ 3 shared unpackers total
  logic [63:0] c_in_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [15:0] c_hi16_in_c;
  /* verilator lint_on UNUSEDSIGNAL */
  assign c_in_c      = (op_is_fma4_c && MutFmaRs3Ignored) ? 64'd0 : req_c_i;
  assign c_hi16_in_c = (op_is_fma4_c && MutFmaRs3Ignored) ? 16'd0 : req_c_hi16_i;

  /* verilator lint_off UNUSEDSIGNAL */
  fp_unpack_w_t ua_w_c, ub_w_c, uc_w_c;
  fp_unpack_w_t fma_ub_w_c, fma_uc_w_c;
  logic [63:0]  fma_c_raw_w_c;
  /* verilator lint_on UNUSEDSIGNAL */
  generate
    if (!USE_PIPE_DEEP) begin : g_unp_std
      assign ua_w_c = fpuc_unpack_w(req_a_i, req_a_hi16_i, src_fmt3_c);
      assign ub_w_c = fpuc_unpack_w(req_b_i, req_b_hi16_i, op_fmt3_c);
      assign uc_w_c = fpuc_unpack_w(c_in_c,  c_hi16_in_c,  op_fmt3_c);
      always_comb begin
        if (op_is_addsub_w_c) begin
          fma_ub_w_c      = '0;
          fma_ub_w_c.mant = {1'b1, {FRAC_W{1'b0}}}; // exact +1.0
          fma_uc_w_c      = ub_w_c;
          fma_c_raw_w_c   = req_b_i;
        end else begin
          fma_ub_w_c      = ub_w_c;
          fma_uc_w_c      = uc_w_c;
          fma_c_raw_w_c   = c_in_c;
        end
      end
    end else begin : g_unp_deep_stub
      assign ua_w_c        = '0;
      assign ub_w_c        = '0;
      assign uc_w_c        = '0;
      assign fma_ub_w_c    = '0;
      assign fma_uc_w_c    = '0;
      assign fma_c_raw_w_c = 64'd0;
    end
  endgenerate

  // ----------------------------------------------- Stage 1 shared inputs
  /* verilator lint_off UNUSEDSIGNAL */
  // Legacy 53b Stage-1 wires (driven exclusively by g_pipe_deep; tied to '0 when !USE_PIPE_DEEP)
  fp_unpack_t         s1_ua_c, s1_ub_c, s1_fma_ub_c, s1_fma_uc_c;
  logic [63:0]        s1_a_c, s1_b_c, s1_fma_c_raw_c;
  mosaic_pkg::fp_op_e s1_op_c;
  logic               s1_fmt_s_c, s1_ext_en_c, s1_iw_c, s1_is_c;
  logic [1:0]         s1_src_fmt_c, s1_dst_fmt_c, s1_op_fmt_c;
  logic [2:0]         s1_rm_c;
  logic               s1_fma_neg_p_c, s1_fma_neg_c_c;
  logic               s1_op_is_addsub_c, s1_op_is_mul_c;
  logic               s1_op_is_cvt_if_c, s1_op_is_round_c, s1_op_is_cvtmod_c;

  // Parameterized FMA Stage 1 & Stage 2 (!USE_PIPE_DEEP ONLY -> single shared multiplier!)
  fma_s1_w_t          fma_s1_w_comb;
  fma_s1_w_t          fma_s2_w_in_c;
  fma_s2_w_t          fma_s2_w_comb;
  /* verilator lint_on UNUSEDSIGNAL */
  generate
    if (!USE_PIPE_DEEP) begin : g_fma_s2_std
      assign s1_ua_c           = '0;
      assign s1_ub_c           = '0;
      assign s1_fma_ub_c       = '0;
      assign s1_fma_uc_c       = '0;
      assign s1_a_c            = 64'd0;
      assign s1_b_c            = 64'd0;
      assign s1_fma_c_raw_c    = 64'd0;
      assign s1_op_c           = mosaic_pkg::FP_ADD;
      assign s1_fmt_s_c        = 1'b0;
      assign s1_ext_en_c       = 1'b0;
      assign s1_iw_c           = 1'b0;
      assign s1_is_c           = 1'b0;
      assign s1_src_fmt_c      = 2'd0;
      assign s1_dst_fmt_c      = 2'd0;
      assign s1_op_fmt_c       = 2'd0;
      assign s1_rm_c           = 3'd0;
      assign s1_fma_neg_p_c    = 1'b0;
      assign s1_fma_neg_c_c    = 1'b0;
      assign s1_op_is_addsub_c = 1'b0;
      assign s1_op_is_mul_c    = 1'b0;
      assign s1_op_is_cvt_if_c = 1'b0;
      assign s1_op_is_round_c  = 1'b0;
      assign s1_op_is_cvtmod_c = 1'b0;

      assign fma_s1_w_comb = fp_fma_stage1_w(
          ua_w_c, fma_ub_w_c, fma_uc_w_c, req_a_i, req_b_i, fma_c_raw_w_c,
          dst_fmt3_c, req_rm_i, fma_neg_p_c, fma_neg_c_c,
          op_is_addsub_w_c, op_is_mul_w_c,
          int_is_mul_c, req_int_borrow_op_i, req_iw_i
      );
      assign fma_s2_w_comb = fp_fma_stage2_w(fma_s2_w_in_c);
    end else begin : g_fma_s2_deep_stub
      assign fma_s1_w_comb = '0;
      assign fma_s2_w_comb = '0;
    end
  endgenerate

  // ----------------------------------------------- Shared FP->Int, FROUND & FRNDINT prep
  /* verilator lint_off UNUSEDSIGNAL */
  fp_fi_shared_w_t fi_shared_w_c;
  /* verilator lint_on UNUSEDSIGNAL */
  generate
    if (!USE_PIPE_DEEP) begin : g_fi_std
      assign fi_shared_w_c = fp_fi_shared_w(
          ua_w_c, src_fmt3_c, req_rm_i, req_iw_i, req_is_i, fp80_i16_c, op_is_cvtmod_w_c
      );
    end else begin : g_fi_deep_stub
      assign fi_shared_w_c = '0;
    end
  endgenerate

  // ----------------------------------------------- Shared CVT_IF / CVT_FF / FROUND / FRNDINT / FSCALE prep
  /* verilator lint_off UNUSEDSIGNAL */
  fma_s2_w_t cvt_rnd_prep_w_c;
  logic      cvt_needs_norm_w_c;
  /* verilator lint_on UNUSEDSIGNAL */
  generate
    if (!USE_PIPE_DEEP) begin : g_cvt_rnd_std
      always_comb begin : cvt_rnd_prep
        logic [63:0]                 int_src, int_mag;
        logic                        int_sign;
        logic                        round_nx_v;
        logic signed [EXP_EXT_W-1:0] scale_k, scale_exp;
        logic [16:0]                 scale_mag17;
        logic signed [63:0]          b_signed64;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [63:0]                 ub_m64;
        /* verilator lint_on UNUSEDSIGNAL */

        cvt_rnd_prep_w_c   = '0;
        cvt_needs_norm_w_c = 1'b0;
        scale_k            = exp_ext_s_t'(0);
        scale_exp          = exp_ext_s_t'(0);
        scale_mag17        = 17'd0;
        b_signed64         = 64'sd0;
        ub_m64             = 64'd0;
        if (fp80_i16_c) begin
          int_src = req_is_i ? {{48{req_a_i[15]}}, req_a_i[15:0]}
                             : {48'd0, req_a_i[15:0]};
        end else begin
          int_src = req_iw_i ? req_a_i
                             : (req_is_i ? {{32{req_a_i[31]}}, req_a_i[31:0]}
                                         : {32'd0, req_a_i[31:0]});
        end
        if (op_is_round_w_c || fp80_aux_rndint_c) begin
          int_sign = ua_w_c.sign;
          int_mag  = fi_shared_w_c.round_ip;
        end else if (req_is_i && int_src[63]) begin
          int_sign = 1'b1;
          int_mag  = (~int_src) + 64'd1;
        end else begin
          int_sign = 1'b0;
          int_mag  = int_src;
        end

        if (fp80_aux_rndint_c) begin
          round_nx_v = MutDropNx ? 1'b0 : fi_shared_w_c.round_inex;
        end else begin
          round_nx_v = MutRoundNx ? fi_shared_w_c.round_inex
                                  : ((req_op_i == mosaic_pkg::FP_ROUNDNX) & fi_shared_w_c.round_inex);
        end

        if (op_is_cvt_if_w_c) begin
          if (int_mag == 64'd0) begin
            cvt_rnd_prep_w_c.special = 1'b1;
            cvt_rnd_prep_w_c.sp_bits = fpuc_zero_lo(1'b0, dst_fmt3_c);
            cvt_rnd_prep_w_c.sp_hi16 = fpuc_zero_hi16(1'b0, dst_fmt3_c);
          end else begin
            cvt_needs_norm_w_c        = 1'b1;
            cvt_rnd_prep_w_c.sign_res = int_sign;
            cvt_rnd_prep_w_c.t_s      = exp_ext_s_t'(SUM_W - 2);
            cvt_rnd_prep_w_c.sum      = {{(SUM_W - 64){1'b0}}, int_mag};
            cvt_rnd_prep_w_c.sticky   = 1'b0;
          end
        end else if (op_is_round_w_c || fp80_aux_rndint_c) begin
          if (ua_w_c.is_nan) begin
            cvt_rnd_prep_w_c.special  = 1'b1;
            cvt_rnd_prep_w_c.sp_flags = {ua_w_c.is_snan, 4'b0000};
            cvt_rnd_prep_w_c.sp_bits  = fpuc_canon_nan_lo(dst_fmt3_c);
            cvt_rnd_prep_w_c.sp_hi16  = fpuc_canon_nan_hi16(dst_fmt3_c);
          end else if (ua_w_c.is_zero) begin
            cvt_rnd_prep_w_c.special = 1'b1;
            cvt_rnd_prep_w_c.sp_bits = fpuc_zero_lo(ua_w_c.sign, dst_fmt3_c);
            cvt_rnd_prep_w_c.sp_hi16 = fpuc_zero_hi16(ua_w_c.sign, dst_fmt3_c);
          end else if (ua_w_c.is_inf) begin
            cvt_rnd_prep_w_c.special = 1'b1;
            cvt_rnd_prep_w_c.sp_bits = fpuc_inf_lo(ua_w_c.sign, dst_fmt3_c);
            cvt_rnd_prep_w_c.sp_hi16 = fpuc_inf_hi16(ua_w_c.sign, dst_fmt3_c);
          end else if (fi_shared_w_c.round_pass) begin
            cvt_rnd_prep_w_c.special = 1'b1;
            cvt_rnd_prep_w_c.sp_bits = (USE_FP80 && dst_fmt3_c[2])
                                       ? req_a_i
                                       : fpuc_with_sign(req_a_i, ua_w_c.sign, dst_fmt3_c[1:0]);
            cvt_rnd_prep_w_c.sp_hi16 = (USE_FP80 && dst_fmt3_c[2]) ? req_a_hi16_i : 16'd0;
          end else if (int_mag == 64'd0) begin
            cvt_rnd_prep_w_c.special  = 1'b1;
            cvt_rnd_prep_w_c.sp_flags = {4'b0000, round_nx_v};
            cvt_rnd_prep_w_c.sp_bits  = fpuc_zero_lo(ua_w_c.sign, dst_fmt3_c);
            cvt_rnd_prep_w_c.sp_hi16  = fpuc_zero_hi16(ua_w_c.sign, dst_fmt3_c);
          end else begin
            cvt_needs_norm_w_c        = 1'b1;
            cvt_rnd_prep_w_c.sign_res = ua_w_c.sign;
            cvt_rnd_prep_w_c.t_s      = exp_ext_s_t'(SUM_W - 2);
            cvt_rnd_prep_w_c.sum      = {{(SUM_W - 64){1'b0}}, int_mag};
            cvt_rnd_prep_w_c.sticky   = 1'b0;
            cvt_rnd_prep_w_c.nx_ovr   = 1'b1;
            cvt_rnd_prep_w_c.nx_val   = round_nx_v;
            cvt_rnd_prep_w_c.c1_ovr   = fp80_aux_rndint_c;
            cvt_rnd_prep_w_c.c1_val   = fi_shared_w_c.round_inc;
          end
        end else if (USE_FP80 && fp80_aux_fscale_c) begin
          // x87 FSCALE: scale FP80 `a` by 2^k, where k is either:
          //   req_is_i == 0: truncated FP80 `b` ({req_b_hi16_i, req_b_i}) per Intel SDM
          //   req_is_i == 1: signed 64-bit integer in req_b_i
          b_signed64         = $signed(req_b_i);
          ub_m64             = 64'd0;
          ub_m64[MANT_W-1:0] = ub_w_c.mant;
          scale_k            = exp_ext_s_t'(0);
          scale_mag17        = 17'd0;
          if (!req_is_i) begin
            if (ua_w_c.is_nan || ub_w_c.is_nan) begin
              cvt_rnd_prep_w_c.special  = 1'b1;
              cvt_rnd_prep_w_c.sp_flags = {ua_w_c.is_snan | ub_w_c.is_snan, 4'b0000};
              cvt_rnd_prep_w_c.sp_bits  = fpuc_canon_nan_lo(FPU_FMT3_FP80);
              cvt_rnd_prep_w_c.sp_hi16  = fpuc_canon_nan_hi16(FPU_FMT3_FP80);
            end else if (ub_w_c.is_inf) begin
              cvt_rnd_prep_w_c.special = 1'b1;
              if ((ua_w_c.is_zero && !ub_w_c.sign) || (ua_w_c.is_inf && ub_w_c.sign)) begin
                cvt_rnd_prep_w_c.sp_flags = 5'b10000;
                cvt_rnd_prep_w_c.sp_bits  = fpuc_canon_nan_lo(FPU_FMT3_FP80);
                cvt_rnd_prep_w_c.sp_hi16  = fpuc_canon_nan_hi16(FPU_FMT3_FP80);
              end else if (!ub_w_c.sign) begin
                cvt_rnd_prep_w_c.sp_bits  = fpuc_inf_lo(ua_w_c.sign, FPU_FMT3_FP80);
                cvt_rnd_prep_w_c.sp_hi16  = fpuc_inf_hi16(ua_w_c.sign, FPU_FMT3_FP80);
              end else begin
                cvt_rnd_prep_w_c.sp_bits  = fpuc_zero_lo(ua_w_c.sign, FPU_FMT3_FP80);
                cvt_rnd_prep_w_c.sp_hi16  = fpuc_zero_hi16(ua_w_c.sign, FPU_FMT3_FP80);
              end
            end else if (ua_w_c.is_inf) begin
              cvt_rnd_prep_w_c.special = 1'b1;
              cvt_rnd_prep_w_c.sp_bits = fpuc_inf_lo(ua_w_c.sign, FPU_FMT3_FP80);
              cvt_rnd_prep_w_c.sp_hi16 = fpuc_inf_hi16(ua_w_c.sign, FPU_FMT3_FP80);
            end else if (ua_w_c.is_zero) begin
              cvt_rnd_prep_w_c.special = 1'b1;
              cvt_rnd_prep_w_c.sp_bits = fpuc_zero_lo(ua_w_c.sign, FPU_FMT3_FP80);
              cvt_rnd_prep_w_c.sp_hi16 = fpuc_zero_hi16(ua_w_c.sign, FPU_FMT3_FP80);
            end else begin
              if (ub_w_c.is_zero || (fp_sext_exp(ub_w_c.exp) < exp_ext_s_t'(0))) begin
                scale_k = exp_ext_s_t'(0);
              end else if (fp_sext_exp(ub_w_c.exp) >= exp_ext_s_t'(17)) begin
                scale_k = ub_w_c.sign ? -exp_ext_s_t'(65536) : exp_ext_s_t'(65536);
              end else begin
                scale_mag17 = ub_m64[63:47] >> (5'd16 - ub_w_c.exp[4:0]);
                scale_k     = ub_w_c.sign ? -exp_ext_s_t'({1'b0, scale_mag17})
                                          :  exp_ext_s_t'({1'b0, scale_mag17});
              end
              scale_exp                     = fp_sext_exp(ua_w_c.exp) + scale_k;
              cvt_rnd_prep_w_c.sign_res     = ua_w_c.sign;
              cvt_rnd_prep_w_c.t_s          = scale_exp;
              cvt_rnd_prep_w_c.sum[SIG_W-1:0] = {ua_w_c.mant, 3'b000};
              cvt_rnd_prep_w_c.sticky       = 1'b0;
            end
          end else begin
            // Signed int64 exponent scale in req_b_i
            if (ua_w_c.is_nan) begin
              cvt_rnd_prep_w_c.special  = 1'b1;
              cvt_rnd_prep_w_c.sp_flags = {ua_w_c.is_snan, 4'b0000};
              cvt_rnd_prep_w_c.sp_bits  = fpuc_canon_nan_lo(FPU_FMT3_FP80);
              cvt_rnd_prep_w_c.sp_hi16  = fpuc_canon_nan_hi16(FPU_FMT3_FP80);
            end else if (ua_w_c.is_inf) begin
              cvt_rnd_prep_w_c.special = 1'b1;
              cvt_rnd_prep_w_c.sp_bits = fpuc_inf_lo(ua_w_c.sign, FPU_FMT3_FP80);
              cvt_rnd_prep_w_c.sp_hi16 = fpuc_inf_hi16(ua_w_c.sign, FPU_FMT3_FP80);
            end else if (ua_w_c.is_zero) begin
              cvt_rnd_prep_w_c.special = 1'b1;
              cvt_rnd_prep_w_c.sp_bits = fpuc_zero_lo(ua_w_c.sign, FPU_FMT3_FP80);
              cvt_rnd_prep_w_c.sp_hi16 = fpuc_zero_hi16(ua_w_c.sign, FPU_FMT3_FP80);
            end else begin
              if (b_signed64 > 64'sd65536)       scale_k =  exp_ext_s_t'(65536);
              else if (b_signed64 < -64'sd65536) scale_k = -exp_ext_s_t'(65536);
              else                               scale_k =  exp_ext_s_t'(req_b_i[EXP_EXT_W-1:0]);
              scale_exp                     = fp_sext_exp(ua_w_c.exp) + scale_k;
              cvt_rnd_prep_w_c.sign_res     = ua_w_c.sign;
              cvt_rnd_prep_w_c.t_s          = scale_exp;
              cvt_rnd_prep_w_c.sum[SIG_W-1:0] = {ua_w_c.mant, 3'b000};
              cvt_rnd_prep_w_c.sticky       = 1'b0;
            end
          end
        end else begin
          // Cross-format FP -> FP conversions (D<->S, H<->S/D, BF16<->S/D, FP80<->D/S/H/BF16)
          if (ua_w_c.is_nan) begin
            cvt_rnd_prep_w_c.special  = 1'b1;
            cvt_rnd_prep_w_c.sp_flags = {ua_w_c.is_snan, 4'b0000};
            cvt_rnd_prep_w_c.sp_bits  = fpuc_canon_nan_lo(dst_fmt3_c);
            cvt_rnd_prep_w_c.sp_hi16  = fpuc_canon_nan_hi16(dst_fmt3_c);
          end else if (ua_w_c.is_inf) begin
            cvt_rnd_prep_w_c.special = 1'b1;
            cvt_rnd_prep_w_c.sp_bits = fpuc_inf_lo(ua_w_c.sign, dst_fmt3_c);
            cvt_rnd_prep_w_c.sp_hi16 = fpuc_inf_hi16(ua_w_c.sign, dst_fmt3_c);
          end else if (ua_w_c.is_zero) begin
            cvt_rnd_prep_w_c.special = 1'b1;
            cvt_rnd_prep_w_c.sp_bits = fpuc_zero_lo(ua_w_c.sign, dst_fmt3_c);
            cvt_rnd_prep_w_c.sp_hi16 = fpuc_zero_hi16(ua_w_c.sign, dst_fmt3_c);
          end else begin
            cvt_rnd_prep_w_c.sign_res       = ua_w_c.sign;
            cvt_rnd_prep_w_c.t_s            = fp_sext_exp(ua_w_c.exp);
            cvt_rnd_prep_w_c.sum[SIG_W-1:0] = {ua_w_c.mant, 3'b000};
            cvt_rnd_prep_w_c.sticky         = 1'b0;
          end
        end
      end
    end else begin : g_cvt_rnd_deep_stub
      assign cvt_rnd_prep_w_c   = '0;
      assign cvt_needs_norm_w_c = 1'b0;
    end
  endgenerate

  // ----------------------------------------------- Shared DIV/SQRT prep & step
  logic fast_div_eff_c;
  assign fast_div_eff_c = FAST_DIV_SQRT && fast_div_en_i;

  // Latency table:
  //   PIPE_FMA=0 (legacy): DIV=66, SQRT=58, all others=1.
  //   PIPE_FMA=1 (II=1 3-stage pipeline):
  //     All non-DIV/SQRT ops = uniform 3 cycles (p1 -> p2 -> res, II=1)
  //     DIV  = 30 cycles (fast Radix-4) or 66 cycles (legacy 1-step)
  //     SQRT = 31 cycles (fast Radix-4) or 59 cycles (legacy 1-step)
  //     FP80 DIV  = 35 (fast) / 68 (slow); FP80 SQRT = 36 (fast) / 69 (slow)
  //     INT  DIV  = 34 (fast) / 66 (slow)
  localparam logic [7:0] FPU_LAT_PIPE3        = 8'd3;
  localparam logic [7:0] FPU_LAT_PIPE11       = 8'd11;
  localparam logic [7:0] FPU_LAT_DIV_R4       = 8'd30;
  localparam logic [7:0] FPU_LAT_DIV_R4D      = 8'd34;
  localparam logic [7:0] FPU_LAT_DIV_R2D      = 8'd70;
  localparam logic [7:0] FPU_LAT_SQRT_R4      = 8'd31;
  localparam logic [7:0] FPU_LAT_SQRT_R4D     = 8'd35;
  localparam logic [7:0] FPU_LAT_SQRT_R2D     = 8'd63;
  localparam logic [7:0] FPU_LAT_SQRT_P1      = 8'd59;
  localparam logic [7:0] FPU_LAT_FP80_DIV_R4  = 8'd35;
  localparam logic [7:0] FPU_LAT_FP80_DIV_R2  = 8'd68;
  localparam logic [7:0] FPU_LAT_FP80_SQRT_R4 = 8'd36;
  localparam logic [7:0] FPU_LAT_FP80_SQRT_R2 = 8'd69;
  localparam logic [7:0] FPU_LAT_INT_DIV_R4   = 8'd34;
  localparam logic [7:0] FPU_LAT_INT_DIV_R2   = 8'd66;

  logic                 ds_active_c;
  logic                 ds_is_sqrt_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic                 ds_shift_q0_c;
  logic                 ds_shift_q0_w_c;
  fp_ds_prep_w_t        ds_prep_w_c;
  fp_ds_step_w_t        ds_step0_w_c;
  logic [DS_REM_W-1:0]  ds_rem_w_n_c;
  logic [DS_QUOT_W-1:0] ds_quot_w_n_c;
  logic [DS_AUX_W-1:0]  ds_aux_w_n_c;
  logic                 ds_tail_nz_n_c;
  fma_s2_w_t            ds_rnd_prep_w_c;
  /* verilator lint_on UNUSEDSIGNAL */

  assign ds_active_c     = (ds_state_r != DS_IDLE);
  assign ds_is_sqrt_c    = (ds_state_r == DS_SQRT);
  assign ds_shift_q0_c   = ds_is_sqrt_c || fast_div_eff_c || (iter_r < 7'd56);
  assign ds_shift_q0_w_c = ds_is_sqrt_c || (USE_FP80 && (ds_is_int_r || ds_is_fp80_r)) ||
                           fast_div_eff_c || (iter_r < 7'd56);

  generate
    if (!USE_PIPE_DEEP) begin : g_ds_std
      assign ds_prep_w_c  = (USE_FP80 && int_is_div_c)
                            ? fp_int_div_prep_w(req_int_borrow_op_i, req_iw_i, req_a_i, req_b_i)
                            : (op_is_sqrt_w_c ? fp_sqrt_prep_w(ua_w_c, dst_fmt3_c)
                                              : fp_div_prep_w(ua_w_c, ub_w_c, dst_fmt3_c));
      assign ds_step0_w_c = fp_ds_step_w(ds_is_sqrt_c, USE_FP80 && ds_is_int_r, ds_shift_q0_w_c,
                                         ds_rem_w_r, ds_quot_w_r, ds_aux_w_r);
      if (FAST_DIV_SQRT) begin : g_ds_r4
        logic          ds_step_2x_c;
        logic          ds_shift_q1_c;
        fp_ds_step_w_t ds_step1_w_c;
        assign ds_step_2x_c   = fast_div_eff_c &&
                                ((USE_FP80 && ds_is_int_r)  ? (iter_r < 7'd32) :
                                 (USE_FP80 && ds_is_fp80_r) ? (iter_r < 7'd33) :
                                                              (iter_r < 7'd28));
        assign ds_shift_q1_c  = ds_is_sqrt_c || (USE_FP80 && (ds_is_int_r || ds_is_fp80_r)) || fast_div_eff_c;
        assign ds_step1_w_c   = fp_ds_step_w(ds_is_sqrt_c, USE_FP80 && ds_is_int_r, ds_shift_q1_c,
                                             ds_step0_w_c.rem, ds_step0_w_c.quot, ds_step0_w_c.aux);
        assign ds_rem_w_n_c   = ds_step_2x_c ? ds_step1_w_c.rem  : ds_step0_w_c.rem;
        assign ds_quot_w_n_c  = ds_step_2x_c ? ds_step1_w_c.quot : ds_step0_w_c.quot;
        assign ds_aux_w_n_c   = ds_step_2x_c ? ds_step1_w_c.aux  : ds_step0_w_c.aux;
        assign ds_tail_nz_n_c = ds_tail_nz_r |
                                ((!ds_is_sqrt_c && !(USE_FP80 && ds_is_int_r) && !ds_shift_q0_w_c) ? ds_step0_w_c.ge : 1'b0) |
                                ((!ds_is_sqrt_c && !(USE_FP80 && ds_is_int_r) && ds_step_2x_c && !ds_shift_q1_c) ? ds_step1_w_c.ge : 1'b0);
      end else begin : g_ds_r2
        assign ds_rem_w_n_c   = ds_step0_w_c.rem;
        assign ds_quot_w_n_c  = ds_step0_w_c.quot;
        assign ds_aux_w_n_c   = ds_step0_w_c.aux;
        assign ds_tail_nz_n_c = ds_tail_nz_r |
                                ((!ds_is_sqrt_c && !(USE_FP80 && ds_is_int_r) && !ds_shift_q0_w_c) ? ds_step0_w_c.ge : 1'b0);
      end

      always_comb begin : ds_rnd_prep
        logic [56:0]                 q57;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [66:0]                 q67, quot67_v, sig67_v;
        logic [67:0]                 rem68_v;
        /* verilator lint_on UNUSEDSIGNAL */
        logic [63:0]                 int_mag_v, int_val_v, int_res_v;
        logic                        int_neg_v;
        logic signed [EXP_EXT_W-1:0] dexp;
        logic                        rem_nz, div_st, sqrt_st;
        ds_rnd_prep_w_c          = '0;
        q57                      = 57'd0;
        q67                      = 67'd0;
        quot67_v                 = 67'd0;
        quot67_v[DS_QUOT_W-1:0]  = ds_quot_w_n_c;
        rem68_v                  = 68'd0;
        rem68_v[DS_REM_W-1:0]    = ds_rem_w_n_c;
        sig67_v                  = 67'd0;
        int_mag_v                = 64'd0;
        int_val_v                = 64'd0;
        int_res_v                = 64'd0;
        int_neg_v                = 1'b0;
        dexp                     = exp_ext_s_t'(0);
        div_st                   = 1'b0;
        sqrt_st                  = 1'b0;
        ds_rnd_prep_w_c.special  = ds_special_r;
        ds_rnd_prep_w_c.sp_bits  = ds_special_bits_r;
        ds_rnd_prep_w_c.sp_hi16  = ds_special_hi16_r;
        ds_rnd_prep_w_c.sp_cc    = ds_special_cc_r;
        ds_rnd_prep_w_c.sp_flags = ds_special_flags_r;
        rem_nz                   = (ds_rem_w_n_c != '0);

        if (USE_FP80 && ds_is_int_r) begin
          int_mag_v = ds_int_is_rem_r ? rem68_v[63:0] : quot67_v[63:0];
          int_neg_v = ds_int_is_rem_r ? ds_int_rneg_r : ds_sign_r;
          int_val_v = int_neg_v ? ((~int_mag_v) + 64'd1) : int_mag_v;
          int_res_v = ds_special_r
                      ? ds_special_bits_r
                      : (ds_int_w_r ? {{32{int_val_v[31]}}, int_val_v[31:0]} : int_val_v);
          ds_rnd_prep_w_c.special  = 1'b1;
          ds_rnd_prep_w_c.sp_bits  = MutIntBorrowBad ? (int_res_v ^ 64'd1) : int_res_v;
          ds_rnd_prep_w_c.sp_hi16  = 16'd0;
          ds_rnd_prep_w_c.sp_cc    = 4'd0;
          ds_rnd_prep_w_c.sp_flags = 5'd0;
        end else if (ds_is_sqrt_c) begin
          ds_rnd_prep_w_c.sign_res = 1'b0;
          ds_rnd_prep_w_c.t_s      = fp_sext_exp(ds_exp_w_r);
          if (USE_FP80 && ds_is_fp80_r) begin
            ds_rnd_prep_w_c.sum[SIG_W-1:0] = quot67_v[SIG_W-1:0];
            ds_rnd_prep_w_c.sticky         = MutSqrtDropRem ? 1'b0 : rem_nz;
          end else begin
            sqrt_st = quot67_v[0] | (MutSqrtDropRem ? 1'b0 : rem_nz);
            ds_rnd_prep_w_c.sum[SIG_W-1 -: 56] = quot67_v[56:1];
            ds_rnd_prep_w_c.sticky             = sqrt_st;
          end
        end else begin
          dexp = fp_sext_exp(ds_exp_w_r) + (ds_qlead_r ? exp_ext_s_t'(0) : -exp_ext_s_t'(1));
          ds_rnd_prep_w_c.sign_res = ds_sign_r;
          ds_rnd_prep_w_c.t_s      = dexp;
          if (USE_FP80 && ds_is_fp80_r) begin
            q67     = {ds_qlead_r, quot67_v[65:0]};
            div_st  = (ds_qlead_r ? q67[0] : 1'b0) | rem_nz;
            sig67_v = ds_qlead_r ? {q67[66:1], 1'b0} : {q67[65:0], 1'b0};
            ds_rnd_prep_w_c.sum[SIG_W-1:0] = sig67_v[SIG_W-1:0];
            ds_rnd_prep_w_c.sticky         = MutDivDropSticky ? 1'b0 : div_st;
          end else begin
            q57    = {ds_qlead_r, quot67_v[55:0]};
            div_st = (ds_qlead_r ? q57[0] : 1'b0) | ds_tail_nz_n_c | rem_nz;
            ds_rnd_prep_w_c.sum[SIG_W-1 -: 56] = ds_qlead_r ? q57[56:1] : q57[55:0];
            ds_rnd_prep_w_c.sticky             = MutDivDropSticky ? 1'b0 : div_st;
          end
        end
      end
    end else begin : g_ds_deep_stub
      assign ds_prep_w_c     = '0;
      assign ds_step0_w_c    = '0;
      assign ds_rem_w_n_c    = '0;
      assign ds_quot_w_n_c   = '0;
      assign ds_aux_w_n_c    = '0;
      assign ds_tail_nz_n_c  = 1'b0;
      assign ds_rnd_prep_w_c = '0;
    end
  endgenerate

  // ----------------------------------------- SINGLE SHARED ROUNDER STAGE!
  // Legacy 53b rounder wires (used exclusively by g_pipe_deep; tied to '0 when !USE_PIPE_DEEP)
  /* verilator lint_off UNUSEDSIGNAL */
  fma_s2_t            s3_in_c;
  logic               s3_is_fma_c;
  logic [1:0]         s3_fc_c;
  logic [2:0]         s3_rm_c;
  fma_norm_t          s3_norm_c;
  logic [55:0]        rnd_sig_c;
  logic               rnd_sticky_c;
  logic signed [13:0] rnd_exp_c;
  logic               rnd_in_sign_c;
  logic signed [13:0] rnd_in_exp_c;
  logic [55:0]        rnd_in_sig_c;
  logic               rnd_in_sticky_c;
  logic [1:0]         rnd_in_fc_c;
  logic [2:0]         rnd_in_rm_c;
  logic               rnd_in_special_c;
  logic [63:0]        rnd_in_sp_bits_c;
  logic [4:0]         rnd_in_sp_flags_c;
  logic               rnd_in_exact_zero_c;
  logic               rnd_in_nx_ovr_c;
  logic               rnd_in_nx_val_c;
  fp_round_t          rnd_out_c;
  fp_result_t         s3_res_c;
  fma_norm_t          s3_norm_deep_c;
  fp_round_t          rnd_deep_out_c;

  // Parameterized 5-format rounder wires (active ONLY when !USE_PIPE_DEEP!)
  fma_s2_w_t                 s3_in_w_c;
  logic                      s3_is_fma_w_c;
  logic [2:0]                s3_fc3_w_c;
  logic [1:0]                s3_pc_w_c;
  logic [2:0]                s3_rm_w_c;
  logic                      s3_fp80_cc_en_w_c;
  fma_norm_w_t               s3_norm_w_c;
  logic [SIG_W-1:0]          rnd_sig_w_c;
  logic                      rnd_sticky_w_c;
  logic signed [EXP_W-1:0]   rnd_exp_w_c;
  fp_round_w_t               rnd_out_w_c;
  fp_result_w_t              s3_res_w_c;
  /* verilator lint_on UNUSEDSIGNAL */

  generate
    if (!USE_PIPE_DEEP) begin : g_s3_std
      assign s3_norm_c           = '0;
      assign rnd_sig_c           = 56'd0;
      assign rnd_sticky_c        = 1'b0;
      assign rnd_exp_c           = 14'sd0;
      assign rnd_out_c           = '0;
      assign s3_res_c            = '0;
      assign s3_in_c             = '0;
      assign s3_is_fma_c         = 1'b0;
      assign s3_fc_c             = 2'd0;
      assign s3_rm_c             = 3'd0;
      assign rnd_in_sign_c       = 1'b0;
      assign rnd_in_exp_c        = 14'sd0;
      assign rnd_in_sig_c        = 56'd0;
      assign rnd_in_sticky_c     = 1'b0;
      assign rnd_in_fc_c         = 2'd0;
      assign rnd_in_rm_c         = 3'd0;
      assign rnd_in_special_c    = 1'b0;
      assign rnd_in_sp_bits_c    = 64'd0;
      assign rnd_in_sp_flags_c   = 5'd0;
      assign rnd_in_exact_zero_c = 1'b0;
      assign rnd_in_nx_ovr_c     = 1'b0;
      assign rnd_in_nx_val_c     = 1'b0;
      assign rnd_deep_out_c      = '0;
      assign s3_norm_deep_c      = '0;

      assign s3_norm_w_c    = fp_fma_stage3_norm_w(s3_in_w_c);
      assign rnd_sig_w_c    = s3_is_fma_w_c ? s3_norm_w_c.sig    : s3_in_w_c.sum[SIG_W-1:0];
      assign rnd_sticky_w_c = s3_is_fma_w_c ? s3_norm_w_c.sticky : s3_in_w_c.sticky;
      assign rnd_exp_w_c    = s3_is_fma_w_c ? s3_norm_w_c.exp    : s3_in_w_c.t_s[EXP_W-1:0];
      assign rnd_out_w_c    = fpuc_round_pack_w(
          s3_in_w_c.sign_res, rnd_exp_w_c, rnd_sig_w_c, rnd_sticky_w_c,
          s3_fc3_w_c, s3_pc_w_c, s3_rm_w_c
      );

      always_comb begin : s3_result_mux_w
        logic zsign_v, c1_eff_v;
        s3_res_w_c = '0;
        zsign_v    = (s3_rm_w_c == mosaic_pkg::FP_RM_RDN);
        c1_eff_v   = s3_in_w_c.c1_ovr ? s3_in_w_c.c1_val : rnd_out_w_c.c1;
        if (s3_in_w_c.special) begin
          s3_res_w_c.bits = s3_in_w_c.sp_bits;
          s3_res_w_c.hi16 = s3_in_w_c.sp_hi16;
          s3_res_w_c.cc   = s3_in_w_c.sp_cc;
          s3_res_w_c.nv   = s3_in_w_c.sp_flags[4];
          s3_res_w_c.dz   = s3_in_w_c.sp_flags[3];
          s3_res_w_c.of   = s3_in_w_c.sp_flags[2];
          s3_res_w_c.uf   = s3_in_w_c.sp_flags[1];
          s3_res_w_c.nx   = s3_in_w_c.sp_flags[0];
        end else if (s3_is_fma_w_c && s3_in_w_c.exact_zero) begin
          s3_res_w_c.bits = fpuc_zero_lo(zsign_v, s3_fc3_w_c);
          s3_res_w_c.hi16 = fpuc_zero_hi16(zsign_v, s3_fc3_w_c);
          s3_res_w_c.cc   = 4'd0;
        end else begin
          s3_res_w_c.bits = rnd_out_w_c.bits;
          s3_res_w_c.hi16 = rnd_out_w_c.hi16;
          s3_res_w_c.of   = rnd_out_w_c.of;
          s3_res_w_c.uf   = rnd_out_w_c.uf;
          s3_res_w_c.nx   = s3_in_w_c.nx_ovr ? s3_in_w_c.nx_val : rnd_out_w_c.nx;
          s3_res_w_c.cc   = (USE_FP80 && s3_fp80_cc_en_w_c) ? {2'b00, c1_eff_v, 1'b0} : 4'd0;
        end
      end
    end else begin : g_s3_deep_bind
      assign s3_norm_w_c    = '0;
      assign rnd_sig_w_c    = '0;
      assign rnd_sticky_w_c = 1'b0;
      assign rnd_exp_w_c    = '0;
      assign rnd_out_w_c    = '0;
      assign s3_res_w_c     = '0;

      assign s3_norm_c      = s3_norm_deep_c;
      assign rnd_sig_c      = s3_is_fma_c ? s3_norm_c.sig    : s3_in_c.sum[55:0];
      assign rnd_sticky_c   = s3_is_fma_c ? s3_norm_c.sticky : s3_in_c.sticky;
      assign rnd_exp_c      = s3_is_fma_c ? s3_norm_c.exp    : s3_in_c.t_s[13:0];
      assign rnd_out_c      = rnd_deep_out_c;

      always_comb begin : s3_result_mux
        s3_res_c = '0;
        if (rnd_in_special_c) begin
          s3_res_c.bits = rnd_in_sp_bits_c;
          s3_res_c.nv   = rnd_in_sp_flags_c[4];
          s3_res_c.dz   = rnd_in_sp_flags_c[3];
          s3_res_c.of   = rnd_in_sp_flags_c[2];
          s3_res_c.uf   = rnd_in_sp_flags_c[1];
          s3_res_c.nx   = rnd_in_sp_flags_c[0];
        end else if (rnd_in_exact_zero_c) begin
          s3_res_c.bits = fpuc_zero(rnd_in_rm_c == mosaic_pkg::FP_RM_RDN, rnd_in_fc_c);
        end else begin
          s3_res_c.bits = rnd_out_c.bits;
          s3_res_c.of   = rnd_out_c.of;
          s3_res_c.uf   = rnd_out_c.uf;
          s3_res_c.nx   = rnd_in_nx_ovr_c ? rnd_in_nx_val_c : rnd_out_c.nx;
        end
      end
    end
  endgenerate

  // ----------------------------------------------- Non-FMA/non-rounding ops
  /* verilator lint_off UNUSEDSIGNAL */
  fp_result_t   cmp_minmax_res_c, class_res_c, sgnj_res_c, mv_res_c, fli_res_c;
  fp_result_t   rod_res_c, rec7_res_c, rsqrt7_res_c, fast_res_c;
  fp_result_w_t fast_res_w_c;
  /* verilator lint_on UNUSEDSIGNAL */

  generate
    if (!USE_PIPE_DEEP) begin : g_fast_std
      fp_result_w_t cmp_minmax_w_c, class_w_c, sgnj_w_c, mv_w_c;
      fp_result_t   fli_53_c, rod_53_c, rec7_53_c, rsqrt7_53_c;
      fp_unpack_t   ua_53_c;

      assign cmp_minmax_res_c = '0;
      assign class_res_c      = '0;
      assign sgnj_res_c       = '0;
      assign mv_res_c         = '0;
      assign fli_res_c        = '0;
      assign rod_res_c        = '0;
      assign rec7_res_c       = '0;
      assign rsqrt7_res_c     = '0;
      assign fast_res_c       = '0;

      assign ua_53_c        = fp_unpack_w_to_53(ua_w_c);
      assign cmp_minmax_w_c = fp_cmp_minmax_w(ua_w_c, ub_w_c, req_a_i, req_a_hi16_i,
                                              req_b_i, req_b_hi16_i, dst_fmt3_c, req_op_i,
                                              req_fmt_ext_en_i);
      assign class_w_c      = fp_classify_w(ua_w_c, op_fmt3_c);
      assign sgnj_w_c       = fp_sgnj_w(req_a_i, req_a_hi16_i, req_b_i, req_b_hi16_i,
                                        dst_fmt3_c, req_op_i);
      assign mv_w_c         = SLIM_VPU_FP64 ? '0
                                            : fp_move_w(req_a_i, req_a_hi16_i, op_fmt3_c,
                                                        (req_op_i == mosaic_pkg::FP_MV_X) ||
                                                        (req_op_i == mosaic_pkg::FP_MV_X_H));
      assign fli_53_c       = SLIM_VPU_FP64 ? '0 : fp_fli_u(req_a_i[4:0], dst_fmt_c);
      assign rod_53_c       = fp_cvt_f_f_rod(ua_53_c, 1'b1);
      assign rec7_53_c      = fp_rec7(ua_53_c, req_fmt_i, req_rm_i);
      assign rsqrt7_53_c    = fp_rsqrt7(ua_53_c, req_fmt_i);

      always_comb begin : fast_op_mux_w
        fast_res_w_c = '0;
        if (!PIPE_FMA && (op_uses_fma_w_c || op_uses_rnd_pipe_w_c)) begin
          fast_res_w_c = s3_res_w_c;
        end else begin
          unique case (req_op_i)
            mosaic_pkg::FP_SGNJ, mosaic_pkg::FP_SGNJN, mosaic_pkg::FP_SGNJX:
              fast_res_w_c = sgnj_w_c;
            mosaic_pkg::FP_MIN, mosaic_pkg::FP_MAX, mosaic_pkg::FP_MINM, mosaic_pkg::FP_MAXM,
            mosaic_pkg::FP_CMP_EQ, mosaic_pkg::FP_CMP_LT, mosaic_pkg::FP_CMP_LE,
            mosaic_pkg::FP_CMP_LEQ, mosaic_pkg::FP_CMP_LTQ:
              fast_res_w_c = cmp_minmax_w_c;
            mosaic_pkg::FP_CLASS:
              fast_res_w_c = class_w_c;
            mosaic_pkg::FP_MV_X, mosaic_pkg::FP_MV_W,
            mosaic_pkg::FP_MV_X_H, mosaic_pkg::FP_MV_H_X:
              fast_res_w_c = mv_w_c;
            mosaic_pkg::FP_CVT_FI, mosaic_pkg::FP_CVTMOD:
              fast_res_w_c = fi_shared_w_c.cvt_res;
            mosaic_pkg::FP_FLI: begin
              fast_res_w_c.bits = fli_53_c.bits;
              fast_res_w_c.nv   = fli_53_c.nv;
              fast_res_w_c.dz   = fli_53_c.dz;
              fast_res_w_c.of   = fli_53_c.of;
              fast_res_w_c.uf   = fli_53_c.uf;
              fast_res_w_c.nx   = fli_53_c.nx;
            end
            mosaic_pkg::FP_CVT_F_F_ROD: begin
              fast_res_w_c.bits = rod_53_c.bits;
              fast_res_w_c.nv   = rod_53_c.nv;
              fast_res_w_c.dz   = rod_53_c.dz;
              fast_res_w_c.of   = rod_53_c.of;
              fast_res_w_c.uf   = rod_53_c.uf;
              fast_res_w_c.nx   = rod_53_c.nx;
            end
            mosaic_pkg::FP_REC7: begin
              fast_res_w_c.bits = rec7_53_c.bits;
              fast_res_w_c.nv   = rec7_53_c.nv;
              fast_res_w_c.dz   = rec7_53_c.dz;
              fast_res_w_c.of   = rec7_53_c.of;
              fast_res_w_c.uf   = rec7_53_c.uf;
              fast_res_w_c.nx   = rec7_53_c.nx;
            end
            mosaic_pkg::FP_RSQRT7: begin
              fast_res_w_c.bits = rsqrt7_53_c.bits;
              fast_res_w_c.nv   = rsqrt7_53_c.nv;
              fast_res_w_c.dz   = rsqrt7_53_c.dz;
              fast_res_w_c.of   = rsqrt7_53_c.of;
              fast_res_w_c.uf   = rsqrt7_53_c.uf;
              fast_res_w_c.nx   = rsqrt7_53_c.nx;
            end
            default: begin
              fast_res_w_c.bits = fpuc_canon_nan_lo(dst_fmt3_c);
              fast_res_w_c.hi16 = fpuc_canon_nan_hi16(dst_fmt3_c);
              fast_res_w_c.nv   = 1'b1;
            end
          endcase
        end
      end
    end else begin : g_fast_deep
      assign fast_res_w_c     = '0;
      assign cmp_minmax_res_c = '0;
      assign class_res_c      = fp_classify_u(s1_ua_c);
      assign sgnj_res_c       = fp_sgnj_u(s1_a_c, s1_b_c, s1_dst_fmt_c, s1_op_c);
      assign mv_res_c         = SLIM_VPU_FP64 ? '0
                                              : fp_move_u(s1_a_c, s1_op_fmt_c,
                                                          (s1_op_c == mosaic_pkg::FP_MV_X) ||
                                                          (s1_op_c == mosaic_pkg::FP_MV_X_H));
      assign fli_res_c        = SLIM_VPU_FP64 ? '0 : fp_fli_u(s1_a_c[4:0], s1_dst_fmt_c);
      assign rod_res_c        = '0;
      assign rec7_res_c       = '0;
      assign rsqrt7_res_c     = '0;

      always_comb begin : fast_op_mux
        unique case (s1_op_c)
          mosaic_pkg::FP_SGNJ, mosaic_pkg::FP_SGNJN, mosaic_pkg::FP_SGNJX:
            fast_res_c = sgnj_res_c;
          mosaic_pkg::FP_MIN, mosaic_pkg::FP_MAX, mosaic_pkg::FP_MINM, mosaic_pkg::FP_MAXM,
          mosaic_pkg::FP_CMP_EQ, mosaic_pkg::FP_CMP_LT, mosaic_pkg::FP_CMP_LE,
          mosaic_pkg::FP_CMP_LEQ, mosaic_pkg::FP_CMP_LTQ:
            fast_res_c = cmp_minmax_res_c;
          mosaic_pkg::FP_CLASS:
            fast_res_c = class_res_c;
          mosaic_pkg::FP_MV_X, mosaic_pkg::FP_MV_W,
          mosaic_pkg::FP_MV_X_H, mosaic_pkg::FP_MV_H_X:
            fast_res_c = mv_res_c;
          mosaic_pkg::FP_FLI:
            fast_res_c = fli_res_c;
          default: begin
            fast_res_c      = '0;
            fast_res_c.bits = fpuc_canon_nan(s1_dst_fmt_c);
            fast_res_c.nv   = 1'b1;
          end
        endcase
      end
    end
  endgenerate

  // Terminal iteration counts for DIV and SQRT:
  logic [6:0] div_last_iter_c, sqrt_last_iter_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [6:0] div_last_iter_w_c, sqrt_last_iter_w_c;
  /* verilator lint_on UNUSEDSIGNAL */
  assign div_last_iter_c    = fast_div_eff_c ? 7'd27
                                             : (PIPE_FMA ? 7'd63 : 7'(FPU_DIV_STEPS - 1));
  assign sqrt_last_iter_c   = fast_div_eff_c ? 7'd28
                                             : 7'(FPU_SQRT_BITS - 1);
  assign div_last_iter_w_c  = (USE_FP80 && ds_is_int_r)  ? (fast_div_eff_c ? 7'd31 : 7'd63) :
                              (USE_FP80 && ds_is_fp80_r) ? (fast_div_eff_c ? 7'd32 : 7'd65) :
                                                           div_last_iter_c;
  assign sqrt_last_iter_w_c = (USE_FP80 && ds_is_fp80_r) ? (fast_div_eff_c ? 7'd33 : 7'd66) :
                                                           sqrt_last_iter_c;

  /* verilator lint_off UNUSEDSIGNAL */
  logic div_done_c, sqrt_done_c;
  logic div_done_w_c, sqrt_done_w_c;
  /* verilator lint_on UNUSEDSIGNAL */
  assign div_done_c    = (ds_state_r == DS_DIV)  && (iter_r == div_last_iter_c);
  assign sqrt_done_c   = (ds_state_r == DS_SQRT) && (iter_r == sqrt_last_iter_c);
  assign div_done_w_c  = (ds_state_r == DS_DIV)  && (iter_r == div_last_iter_w_c);
  assign sqrt_done_w_c = (ds_state_r == DS_SQRT) && (iter_r == sqrt_last_iter_w_c);

  logic flush_cancel, res_pflush_c, ds_pflush_c, accept_fire_c;
  assign flush_cancel  = flush_i;
  assign res_pflush_c  = res_valid_r && fpu_rob_younger(res_rob_r);
  assign ds_pflush_c   = ds_active_c && fpu_rob_younger(ds_rob_r);
  assign res_valid_o   = res_valid_r && !flush_cancel && !res_pflush_c;
  assign accept_fire_c = req_valid_i && req_ready_o;

  assign res_data_o       = res_data_r;
  assign res_data_hi16_o  = res_hi16_out_c;
  assign res_fp80_cc_o    = res_cc_out_c;
  assign res_fflags_o     = res_flags_r;
  assign res_rob_index_o  = res_rob_r;
  assign res_rob_gen_o    = res_gen_r;
  assign res_uop_index_o  = res_uop_r;
  assign o_latency_o      = o_busy ? lat_r : 8'd0;
  assign o_iter           = iter_r;
  assign o_accepted_ctr   = accepted_r;
  assign o_completed_ctr  = completed_r;
  assign o_cancelled_ctr  = cancelled_r;
  assign o_killed_res_ctr = killed_r;

  // ------------------------------------------------ Pipeline / Legacy Control
  generate
    if (USE_PIPE_DEEP) begin : g_pipe_deep
      // Dedicated 53b DIV/SQRT registers for USE_PIPE_DEEP
      logic [1:0]         ds_fmt_r;
      logic [56:0]        ds_quot_r;
      logic [53:0]        ds_aux_r;
      logic signed [13:0] ds_exp_r;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [34:0]        unused_fp80_deep_c;
      assign unused_fp80_deep_c = {req_a_hi16_i, req_b_hi16_i, req_int_borrow_op_i};
      /* verilator lint_on UNUSEDSIGNAL */
      assign ds_is_fp80_r      = 1'b0;
      assign ds_is_int_r       = 1'b0;
      assign res_hi16_out_c    = 16'd0;
      assign res_cc_out_c      = 4'd0;
      assign fma_s2_w_in_c     = '0;
      assign s3_in_w_c         = '0;
      assign s3_is_fma_w_c     = 1'b0;
      assign s3_fc3_w_c        = 3'd0;
      assign s3_pc_w_c         = 2'b11;
      assign s3_rm_w_c         = 3'd0;
      assign s3_fp80_cc_en_w_c = 1'b0;
      // Ultra-high-Fmax 11-stage II=1 15-FO4 split-multiply pipeline (Wave 15A-2):
      //   * True polarity x distinct-enable FF replication (immune to Yosys opt_merge!)
      //   * Per-stage & per-subblock functionally distinct DE enables (<= 140 FFs/net on Sky130HD!)
      //   * 3x(18x53) pure 6-level Wallace CSA Phase A (ZERO CPAs!) -> 3-lvl 106b CSA + 13x8+2 csel CPA Phase B
      //   * sp_bits folded into pa/big_op/op_a/sum/v (-320 FFs) & zero-DE DIV/SQRT datapath FFs!

      typedef struct packed {
        logic               special;
        logic [4:0]         sp_flags;
        logic               sign_res;
        logic signed [15:0] t_s;
        logic [107:0]       big_op;   // carries sp_bits[63:0] in [63:0] when special==1
        logic [107:0]       sml_c;
        logic               st_c;
        logic               nx_ovr;
        logic               nx_val;
        logic               needs_norm;
      } fma_s2a1_t;

      typedef struct packed {
        logic               special;
        logic [4:0]         sp_flags;
        logic               sign_res;
        logic signed [15:0] t_s;
        logic [107:0]       op_a;     // carries sp_bits[63:0] in [63:0] when special==1
        logic [107:0]       op_b_eff;
        logic               add_cin;
        logic               eff_sub;
        logic               sticky;
        logic               nx_ovr;
        logic               nx_val;
        logic               needs_norm;
      } fma_s2a_t;

      typedef struct packed {
        logic               special;
        logic [4:0]         sp_flags;
        logic               sign_res;
        logic signed [15:0] t_s;
        logic [108:0]       sum;      // carries sp_bits[63:0] in [63:0] when special==1
        logic               sticky;
        logic               exact_zero;
        logic               nx_ovr;
        logic               nx_val;
      } fma_s2_slim_t;

      // ECE 551/552 Teaching Note — 11-Stage 15-FO4 Deep Scalar FPU Pipeline (`USE_PIPE_DEEP=1`):
      //   - Bottleneck: Merging unpack+LZC, 53x53 mul, 109b align+add, LZC+normalize, and 53b/64b
      //     rounding into 3 stages caps Fmax at ~258-451 MHz N45 / ~66-100 MHz Sky130HD. Also,
      //     synthesis merges identical non-inverted control FFs (`opt_merge`), creating >200-load
      //     enable nets and slow Sky130HD drive-0 enable buffers (`*_0` / `clkdlybuf`).
      //   - Structural Partition & Stage Contract (all non-DIV/SQRT = uniform 11 cycles, II = 1.00):
      //     * p0a -> p0b : Split IEEE unpack (coarse LZC in p0a, subnormal shift + ROM idx in p0b)
      //     * p1a -> p1b : 2-phase split 53x53 mul (3x 18x53 CSA -> 106b CSA + Kogge-Stone csel CPA)
      //     * p2a1-> p2a2: Split 109b FMA addend alignment (coarse shift -> fine shift + swap)
      //     * p2b        : 109-bit carry-select significand add/subtract + leading-zero pre-encode
      //     * p3a -> p3b : Split normalization (coarse shift + LZC -> fine shift + exponent update)
      //     * p3c -> res : Subnormal right-shift + sticky -> parallel speculative round + pack
      //   - Backpressure & Squash: Global downstream backpressure (`!res_stall_c`) freezes every
      //     stage atomically; `flush_i` clears all valid bits in 1 cycle; `pflush_valid_i` squashes
      //     only ROB-younger entries per stage via `fpu_rob_younger`.
      //   - Active-Low Companion Control FFs (`*_n_r`, reset=1): Prevent `opt_merge`, cap enable
      //     fanout < 60, and map Sky130HD data-enable gates to fast `a21oi_1` instead of `*_0`.
      // Control registers (cleanly reset for slang-tidy [RegisterHasNoReset])
      logic p0a_valid_r,  p0a_is_fma_r,  p0a_uses_rnd_r, p0a_is_fi_r, p0a_is_cmp_r, p0a_is_rod_r;
      logic p0b_valid_r,  p0b_is_fma_r,  p0b_uses_rnd_r, p0b_is_fi_r, p0b_is_cmp_r, p0b_is_rod_r;
      logic p1a_valid_r,  p1a_is_fma_r,  p1a_is_fi_r,    p1a_is_cmp_r, p1a_is_rod_r, p1a_is_est_r;
      logic p1b_valid_r,  p1b_is_fma_r,  p1b_is_fi_r;
      logic p2a1_valid_r, p2a1_is_fma_r;
      logic p2a2_valid_r, p2a2_is_fma_r;
      logic p2b_valid_r,  p2b_is_fma_r;
      logic p3a_valid_r,  p3a_is_fma_r;
      logic p3b_valid_r,  p3c_valid_r;

      // Active-low companion control FFs (reset=1): guarantees Sky130HD maps every subblock DE
      // to a21oi_1 (NEVER and2_0/or2_0!) AND bounds p0b_is_fma_r/p1a_is_fma_r fanout < 60!
      logic p0a_valid_n_r,  p0a_is_fma_n_r, p0a_fma_cmp_n_r, p0a_is_fi_n_r;
      logic p0b_valid_n_r,  p0b_is_fma_n_r, p0b_fma_cmp_n_r;
      logic p1a_valid_n_r,  p1a_is_fma_n_r;
      logic p1b_valid_n_r,  p1b_is_fma_n_r;
      logic p2a1_valid_n_r, p2a1_is_fma_n_r;
      logic p2a2_valid_n_r, p2b_valid_n_r, p3a_valid_n_r, p3b_valid_n_r, p3c_valid_n_r;

      // Low-fanout DIV/SQRT control FFs:
      // 4 unmergeable copies of ds_is_sqrt (polarity x distinct-EN -> fanout <= 75 each!)
      // plus registered ds_last_iter_r (zero *_0 DE cell!) and ds_pipe_empty_r (decouples p3b!).
      logic ds_is_sqrt_r, ds_is_sqrt_n_r, ds_is_sqrt_c12_r, ds_is_sqrt_c3_n_r;
      logic ds_last_iter_r, ds_pipe_empty_r, ds_pipe_empty_n_r;
      logic ds_is_fin_n_r, ds_is_fin2_r;
      /* verilator lint_off UNUSEDSIGNAL */
      logic ds_step2x_r;
      /* verilator lint_on UNUSEDSIGNAL */

      // Stage p0a payload registers (clock-only unreset)
      fp_unp_p0a_t        p0a_ua_r, p0a_ub_r, p0a_uc_r;
      logic [63:0]        p0a_a_r, p0a_b_r, p0a_c_raw_r;
      mosaic_pkg::fp_op_e p0a_op_r;
      logic               p0a_fmt_s_r, p0a_ext_en_r, p0a_iw_r, p0a_is_r;
      logic [1:0]         p0a_src_fmt_r, p0a_dst_fmt_r, p0a_op_fmt_r;
      logic               p0a_fma_neg_p_r, p0a_fma_neg_c_r;
      logic               p0a_op_is_addsub_r, p0a_op_is_addsub_n_r, p0a_op_is_addsub_d_r, p0a_op_is_addsub_dn_r;
      logic               p0a_op_is_mul_r;
      logic               p0a_op_is_cvt_if_r, p0a_op_is_round_r, p0a_op_is_cvtmod_r;

      // Stage p0b payload registers (4 unmergeable copies of mul operands a/b: fanout <= 18!)
      fp_unpack_t         p0b_ua_r, p0b_fma_ub_r, p0b_fma_uc_r;
      logic [52:0]        p0b_ma_c0_n_r, p0b_ma_c1_n_r, p0b_ma_c2_r;
      logic [52:0]        p0b_mb_c1_n_r, p0b_mb_c2_r;
      logic [63:0]        p0b_a_r, p0b_b_r;
      logic               p0b_if_sign_r, p0b_if_zero_r;
      // Inverted ua flag copy + isolated 7b estimate-ROM index under p0b_en_nfma_c:
      //   - Bottleneck (R11 Sky130HD): p0b_ua_r.mant[51:45] drove both the 128/64-entry
      //     REC7/RSQRT7 lookup tables AND the 56b FI shifter -> double clkdlybuf4s50_1 (+1.31ns).
      //   - Fix: Dedicated 7-bit `(* keep *)` p0b_est_addr7_r isolates ROM fanout from p0b_ua_r.
      logic [4:0]         p0b_ua_fl_n_r;
      (* keep *) logic [6:0] p0b_est_addr7_r;
      logic               p0b_is_fma_d_r, p0b_is_cmp_n_r;
      mosaic_pkg::fp_op_e p0b_op_r;
      logic               p0b_fmt_s_r, p0b_ext_en_r, p0b_iw_r, p0b_is_r;
      logic [1:0]         p0b_src_fmt_r, p0b_dst_fmt_r, p0b_op_fmt_r;
      logic               p0b_fma_neg_p_r, p0b_fma_neg_c_r;
      logic               p0b_op_is_addsub_r, p0b_op_is_mul_r;
      logic               p0b_op_is_cvt_if_r, p0b_op_is_round_r, p0b_op_is_cvtmod_r;
      logic               p0b_fma_sp_r, p0b_p_sign_r, p0b_c_sign_r, p0b_c_is_zero_r;
      logic [4:0]         p0b_fma_sp_flags_r;
      logic [63:0]        p0b_fma_sp_bits_r;
      // 4 unmergeable copies of p0b_fi_sh (fanout <= 14!)
      logic [5:0]         p0b_fi_sh0_r, p0b_fi_sh1_n_r, p0b_fi_sh2_r, p0b_fi_sh3_n_r;
      logic               p0b_fi_ge52_r, p0b_fi_sh_ge56_r;
      logic [3:0]         p0b_fi_lsh4_r;
      logic [4:0]         p0b_fi_mod_lsh5_r;
      logic               p0b_fi_rpass_r, p0b_fi_ge64_r, p0b_fi_modz_r;

      // Stage p1a payload registers (3x 18x53 pure Wallace CSA carry-save outputs + non-FMA prep)
      logic               p1a_sp_r, p1a_p_sign_r, p1a_c_sign_r, p1a_c_is_zero_r;
      logic [4:0]         p1a_sp_flags_r;
      logic [63:0]        p1a_sp_bits_r;
      logic signed [15:0] p1a_ep_base_r, p1a_ediff0_r;
      logic signed [13:0] p1a_ec_r;
      logic [52:0]        p1a_mc_r;
      logic [70:0]        p1a_s0_r, p1a_c0_r, p1a_s1_r, p1a_c1_r;
      logic [69:0]        p1a_s2_r, p1a_c2_r;
      // Dedicated low-fanout copies of rod_sh_ovf & fi_is_rnd (eliminates 308-FO p1a_aux_r[13] edfxtp_1!)
      logic               p1a_rod_ovf0_r, p1a_rod_ovf1_n_r;
      logic               p1a_fi_rnd0_r,  p1a_fi_rnd1_n_r;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [15:0]        p1a_aux_r;
      /* verilator lint_on UNUSEDSIGNAL */

      // Stage p1b payload registers (sp_bits folded into pa[63:0] for non-FI special!)
      /* verilator lint_off UNUSEDSIGNAL */
      fma_s1_t            p1b_s1_r;
      /* verilator lint_on UNUSEDSIGNAL */
      // 4 unmergeable copies of p1b coarse-align controls (fanout <= 27!)
      logic               p1b_pa105_0_r, p1b_pa105_1n_r, p1b_pa105_2_r, p1b_pa105_3n_r;
      logic               p1b_ptop_0_r,  p1b_ptop_1n_r,  p1b_ptop_2_r,  p1b_ptop_3n_r;
      logic               p1b_shovf_0_r, p1b_shovf_1n_r, p1b_shovf_2_r, p1b_shovf_3n_r;
      logic [2:0]         p1b_sh_hi_0_r, p1b_sh_hi_1n_r, p1b_sh_hi_2_r, p1b_sh_hi_3n_r;
      logic               p1b_eq_r;
      logic [3:0]         p1b_sh_lo_r;
      logic signed [15:0] p1b_ts_r;

      // Stage p2a1 payload registers + 4 unmergeable copies of fine-align controls (fanout <= 27!)
      fma_s2a1_t          p2a1_r;
      logic [3:0]         p2a1_sh_lo_0_r, p2a1_sh_lo_1n_r, p2a1_sh_lo_2_r, p2a1_sh_lo_3n_r;
      logic               p2a1_swap_0_r,  p2a1_swap_1n_r,  p2a1_swap_2_r,  p2a1_swap_3n_r;
      logic               p2a1_esub_0_r,  p2a1_esub_1n_r,  p2a1_esub_2_r,  p2a1_esub_3n_r;

      fma_s2a_t           p2a2_r;
      fma_s2_slim_t       p2b_s2_r;

      logic               p3a_special_r, p3a_exact_zero_r, p3a_sign_r;
      logic               p3a_sticky_r,  p3a_nx_ovr_r,     p3a_nx_val_r;
      logic [4:0]         p3a_sp_flags_r;
      // Pre-computed format-bias exponent deltas (eliminates ds_fmt_r fanout + base 16b sub in p3b!):
      //   - Bottleneck (R10 Sky130HD): ds_fmt_r -> fanout9 (+0.70ns) -> fmt mux (+0.87ns) ->
      //     emin/tiny decode -> 16b sub -> +/- lzc_lo -> p3b_sh_gr3_n_r hit 6.001ns (166.6 MHz).
      //   - Fix: Pre-compute (exp - emin), (tiny_const - exp), and norm_sh_gr inside p3a and DS_FIN
      //     using keep-protected ds_fmt_fin_r / ds_fmt_p3b_r copies; p3b only applies 4b lzc_lo.
      //   - Contract: Zero extra pipeline stages, zero latency change, bit-exact two's-complement math.
      logic signed [15:0] p3a_d_emin_base_r, p3a_sh_tiny_base_r;
      logic [5:0]         p3a_norm_sh_gr_r;
      logic [127:0]       p3a_v_r;       // carries sp_bits[63:0] in [63:0] when special==1

      logic               p3b_special_r, p3b_exact_zero_r, p3b_sign_r;
      logic               p3b_sticky_r,  p3b_nx_ovr_r,     p3b_nx_val_r;
      logic               p3b_is_tiny_r;
      // 4 unmergeable copies of p3b_sh_gr (fanout <= 14!)
      logic [5:0]         p3b_sh_gr0_r, p3b_sh_gr1_n_r, p3b_sh_gr2_r, p3b_sh_gr3_n_r;
      logic [63:0]        p3b_sp_bits_r;
      logic [4:0]         p3b_sp_flags_r;
      logic [55:0]        p3b_sig_r;
      logic signed [15:0] p3b_exp_base_r;

      logic               p3c_special_r, p3c_exact_zero_r, p3c_sign_r;
      logic               p3c_is_tiny_r, p3c_nx_ovr_r,     p3c_nx_val_r;
      logic [63:0]        p3c_sp_bits_r;
      logic [4:0]         p3c_sp_flags_r;
      logic [53:0]        p3c_q_r;
      logic               p3c_g_r, p3c_rb_r, p3c_sb_r;
      logic signed [15:0] p3c_exp_p1_r, p3c_exp_p2_r;
      logic               p3c_ovf_p1_r, p3c_ovf_p2_r;
      logic               p3c_q_hi_r, p3c_q_hid_r, p3c_all1_q_r, p3c_all1_m_r;

      // Pre-registered DIV/SQRT subtractor operands (zero input mux before fpu_sub60_raw!)
      // plus deferred DS_FIN remainder capture (moves 58b OR-reduction out of DS loop!).
      /* verilator lint_off UNUSEDSIGNAL */
      fp_unpack_t         ds_ua_r, ds_ub_r;
      logic [59:0]        ds_rem_in_r, ds_c1_r, ds_c2_r, ds_c3_r;
      logic [58:0]        ds_q3_r, ds_q3p2_r;
      /* verilator lint_on UNUSEDSIGNAL */
      logic [55:0]        ds_fin_sig_r;
      logic [57:0]        ds_fin_rem_r;
      logic signed [15:0] ds_fin_d_emin_r, ds_fin_sh_tiny_r;
      logic [5:0]         ds_fin_norm_sh_gr_r;
      logic               ds_fin_sticky_r, ds_fin_sign_r;
      (* keep *) logic [1:0] ds_fmt_fin_r, ds_fmt_p3b_r;

      // Per-stage format / rounding mode / ROB tags (clock-only unreset)
      logic [1:0]                 p1a_fmt_r, p1b_fmt_r, p2a1_fmt_r, p2a2_fmt_r, p2b_fmt_r, p3a_fmt_r, p3b_fmt_r, p3c_fmt_r;
      logic [2:0]                 p0a_rm_r,  p0b_rm_r,  p1a_rm_r,   p1b_rm_r,   p2a1_rm_r, p2a2_rm_r, p2b_rm_r,  p3a_rm_r, p3b_rm_r, p3c_rm_r;
      logic [FPU_ROB_INDEX_W-1:0] p0a_rob_r, p0b_rob_r, p1a_rob_r,  p1b_rob_r,  p2a1_rob_r, p2a2_rob_r, p2b_rob_r, p3a_rob_r, p3b_rob_r, p3c_rob_r;
      logic [FPU_ROB_GEN_W-1:0]   p0a_gen_r, p0b_gen_r, p1a_gen_r,  p1b_gen_r,  p2a1_gen_r, p2a2_gen_r, p2b_gen_r, p3a_gen_r, p3b_gen_r, p3c_gen_r;
      logic [FPU_UOP_INDEX_W-1:0] p0a_uop_r, p0b_uop_r, p1a_uop_r,  p1b_uop_r,  p2a1_uop_r, p2a2_uop_r, p2b_uop_r, p3a_uop_r, p3b_uop_r, p3c_uop_r;

      logic p0a_pflush_c, p0b_pflush_c, p1a_pflush_c, p1b_pflush_c;
      logic p2a1_pflush_c, p2a2_pflush_c, p2b_pflush_c, p3a_pflush_c, p3b_pflush_c, p3c_pflush_c;
      logic p0a_live_c, p0b_live_c, p1a_live_c, p1b_live_c;
      logic p2a1_live_c, p2a2_live_c, p2b_live_c, p3a_live_c, p3b_live_c, p3c_live_c;
      logic res_live_c, ds_live_c;
      logic stall_c, accept_pipe_c, accept_ds_c, ds_sel_p3b_c, ds_sel_p3b_exp_c, ds_sel_p3b_sig_c, ds_to_p3b_c, op_is_cmp_c, op_is_rod_c;

      // Per-stage & per-subblock clock enables using a21oi_1 / nand2_1 / and3_1 (NEVER *_0 on Sky130HD!)
      logic p0a_en_c, p0a_en_a_c, p0a_en_b_c, p0a_en_c_c;
      logic p0b_en_c, p0b_en_ua_c, p0b_en_ma_c, p0b_en_mb_c, p0b_en_nfma_c, p0b_en_fi_c;
      logic p1a_en_c, p1a_en_s0_c, p1a_en_s1_c, p1a_en_s2_c;
      logic p1b_en_c, p1b_en_pa_c, p1b_en_fma_c;
      logic p2a1_en_c, p2a1_en_big_c, p2a1_en_sml_c;
      logic p2a2_en_c, p2a2_en_opa_c, p2a2_en_opb_c;
      logic p2b_en_c, p2b_en_sum_c;
      logic p3a_en_c, p3a_en_v_c;
      logic p3b_en_c, p3b_en_sig_c;
      logic p3c_en_c, p3c_en_q_c;
      logic res_en_c, res_en_d_c;
      logic ds_fin_en_c;

      assign p0a_pflush_c  = !p0a_valid_n_r  && fpu_rob_younger(p0a_rob_r);
      assign p0b_pflush_c  = !p0b_valid_n_r  && fpu_rob_younger(p0b_rob_r);
      assign p1a_pflush_c  = !p1a_valid_n_r  && fpu_rob_younger(p1a_rob_r);
      assign p1b_pflush_c  = !p1b_valid_n_r  && fpu_rob_younger(p1b_rob_r);
      assign p2a1_pflush_c = !p2a1_valid_n_r && fpu_rob_younger(p2a1_rob_r);
      assign p2a2_pflush_c = !p2a2_valid_n_r && fpu_rob_younger(p2a2_rob_r);
      assign p2b_pflush_c  = !p2b_valid_n_r  && fpu_rob_younger(p2b_rob_r);
      assign p3a_pflush_c  = !p3a_valid_n_r  && fpu_rob_younger(p3a_rob_r);
      assign p3b_pflush_c  = !p3b_valid_n_r  && fpu_rob_younger(p3b_rob_r);
      assign p3c_pflush_c  = !p3c_valid_n_r  && fpu_rob_younger(p3c_rob_r);

      assign res_live_c  = res_valid_r  && !res_pflush_c;
      assign p3c_live_c  = p3c_valid_r  && !p3c_pflush_c;
      assign p3b_live_c  = p3b_valid_r  && !p3b_pflush_c;
      assign p3a_live_c  = p3a_valid_r  && !p3a_pflush_c;
      assign p2b_live_c  = p2b_valid_r  && !p2b_pflush_c;
      assign p2a2_live_c = p2a2_valid_r && !p2a2_pflush_c;
      assign p2a1_live_c = p2a1_valid_r && !p2a1_pflush_c;
      assign p1b_live_c  = p1b_valid_r  && !p1b_pflush_c;
      assign p1a_live_c  = p1a_valid_r  && !p1a_pflush_c;
      assign p0b_live_c  = p0b_valid_r  && !p0b_pflush_c;
      assign p0a_live_c  = p0a_valid_r  && !p0a_pflush_c;
      assign ds_live_c   = ds_active_c  && !ds_pflush_c;

      assign stall_c     = res_valid_r && !res_ready_i;
      assign req_ready_o = !ds_active_c && !stall_c && !flush_cancel && !pflush_valid_i;
      assign o_busy      = p0a_valid_r  || p0b_valid_r  || p1a_valid_r  || p1b_valid_r ||
                           p2a1_valid_r || p2a2_valid_r || p2b_valid_r  ||
                           p3a_valid_r  || p3b_valid_r  || p3c_valid_r  ||
                           res_valid_r  || ds_active_c;

      assign op_is_cmp_c = (req_op_i == mosaic_pkg::FP_MIN)     || (req_op_i == mosaic_pkg::FP_MAX)     ||
                           (req_op_i == mosaic_pkg::FP_MINM)    || (req_op_i == mosaic_pkg::FP_MAXM)    ||
                           (req_op_i == mosaic_pkg::FP_CMP_EQ)  || (req_op_i == mosaic_pkg::FP_CMP_LT)  ||
                           (req_op_i == mosaic_pkg::FP_CMP_LE)  || (req_op_i == mosaic_pkg::FP_CMP_LEQ) ||
                           (req_op_i == mosaic_pkg::FP_CMP_LTQ);
      assign op_is_rod_c = (req_op_i == mosaic_pkg::FP_CVT_F_F_ROD);

      assign accept_pipe_c    = accept_fire_c && !op_is_div_c && !op_is_sqrt_c;
      assign accept_ds_c      = accept_fire_c && (op_is_div_c || op_is_sqrt_c);
      assign ds_sel_p3b_c     = (ds_state_r == DS_FIN) && ds_pipe_empty_r;
      assign ds_sel_p3b_exp_c = !ds_is_fin_n_r && !ds_pipe_empty_n_r;
      assign ds_sel_p3b_sig_c = ds_is_fin2_r && ds_pipe_empty_r;
      assign ds_to_p3b_c      = ds_sel_p3b_c && !stall_c;
      assign ds_fin_en_c   = ds_last_iter_r;

      // Functionally distinct per-stage & per-subblock DE enables (OI-1):
      // Every subblock stays distinct (<= 140 FFs/net) while gating off all
      // idle/integer cycles via req_valid_i (p0a) and p_prev_valid_r (p0b..res).
      // Note: DIV/SQRT uses p0a_ua_r/p0a_ub_r in DS_PREP1, so p0a_en_a_c and
      // p0a_en_b_c enable on req_valid_i && !ds_active_c && !stall_c (both
      // pipe and div/sqrt), while p0a_en_c/p0a_en_c_c gate off DIV/SQRT too.
      assign p0a_en_c      = req_valid_i && !op_is_div_c && !op_is_sqrt_c && !ds_active_c && !stall_c;
      assign p0a_en_a_c    = req_valid_i && !ds_active_c && !stall_c;
      assign p0a_en_b_c    = req_valid_i && !op_is_cvt_if_c && !ds_active_c && !stall_c;
      assign p0a_en_c_c    = req_valid_i && !op_is_mul_c && !op_is_div_c && !op_is_sqrt_c && !ds_active_c && !stall_c;

      assign p0b_en_c      = !stall_c && p0a_valid_r;
      assign p0b_en_ua_c   = !((p0b_valid_r && stall_c) || p0a_valid_n_r);
      assign p0b_en_ma_c   = !((p0b_valid_r && stall_c) || p0a_is_fma_n_r);
      assign p0b_en_mb_c   = !((p0b_valid_r && stall_c) || p0a_fma_cmp_n_r);
      assign p0b_en_nfma_c = !((p0b_valid_r && stall_c) || p0a_is_fma_r || p0a_valid_n_r);
      assign p0b_en_fi_c   = !((p0b_valid_r && stall_c) || p0a_is_fi_n_r);

      assign p1a_en_c      = !stall_c && p0b_valid_r;
      assign p1a_en_s0_c   = !((p1a_valid_r && stall_c) || p0b_valid_n_r);
      assign p1a_en_s1_c   = !((p1a_valid_r && stall_c) || p0b_fma_cmp_n_r);
      assign p1a_en_s2_c   = !((p1a_valid_r && stall_c) || p0b_is_fma_n_r);

      assign p1b_en_c      = !stall_c && p1a_valid_r;
      assign p1b_en_pa_c   = !((p1b_valid_r && stall_c) || p1a_valid_n_r);
      assign p1b_en_fma_c  = !((p1b_valid_r && stall_c) || p1a_is_fma_n_r);

      assign p2a1_en_c     = !stall_c && p1b_valid_r;
      assign p2a1_en_big_c = !((p2a1_valid_r && stall_c) || p1b_valid_n_r);
      assign p2a1_en_sml_c = !((p2a1_valid_r && stall_c) || p1b_is_fma_n_r);

      assign p2a2_en_c     = !stall_c && p2a1_valid_r;
      assign p2a2_en_opa_c = !((p2a2_valid_r && stall_c) || p2a1_valid_n_r);
      assign p2a2_en_opb_c = !((p2a2_valid_r && stall_c) || p2a1_is_fma_n_r);

      assign p2b_en_c      = !stall_c && p2a2_valid_r;
      assign p2b_en_sum_c  = !((p2b_valid_r && stall_c) || p2a2_valid_n_r);

      assign p3a_en_c      = !stall_c && p2b_valid_r;
      assign p3a_en_v_c    = !((p3a_valid_r && stall_c) || p2b_valid_n_r);

      assign p3b_en_c      = !stall_c && (p3a_valid_r || ds_sel_p3b_c);
      assign p3b_en_sig_c  = !((p3b_valid_r && stall_c) || (p3a_valid_n_r && !ds_sel_p3b_c));

      assign p3c_en_c      = !stall_c && p3b_valid_r;
      assign p3c_en_q_c    = !((p3c_valid_r && stall_c) || p3b_valid_n_r);

      assign res_en_c      = !stall_c && p3c_valid_r;
      assign res_en_d_c    = !((res_valid_r && stall_c) || p3c_valid_n_r);

      // Unused standard S2/S3 stubs tied cleanly
      assign s3_in_c        = '0;
      assign s3_is_fma_c    = 1'b0;
      assign s3_fc_c        = 2'd0;
      assign s3_rm_c        = 3'd0;
      assign s3_norm_deep_c = '0;

      // ---------------- Stage p0a: Format Extract + 7x8b Chunk nz/lzc3 (~7 levels from inputs!)
      fp_unp_p0a_t p0a_ua_in_c, p0a_ub_in_c, p0a_uc_in_c;
      assign p0a_ua_in_c = fpuc_unpack_p0a(req_a_i, src_fmt_c);
      assign p0a_ub_in_c = fpuc_unpack_p0a(req_b_i, op_fmt_c);
      assign p0a_uc_in_c = fpuc_unpack_p0a(c_in_c,  op_fmt_c);

      // ---------------- Stage p0b: Subnormal Left-Shift + FMA Special + Single-Sub FI Shift + CVT_IF Abs
      fp_unpack_t  p0b_ua_c, p0b_ub_c, p0b_uc_c, p0b_fma_ub_c, p0b_fma_uc_c;
      logic        p0b_fma_sp_c, p0b_p_sign_c, p0b_c_sign_c, p0b_c_is_zero_c;
      logic [4:0]  p0b_fma_sp_flags_c;
      logic [63:0] p0b_fma_sp_bits_c;
      logic [63:0] p0b_if_mag_c;
      logic        p0b_if_sign_c, p0b_if_zero_c;
      logic [5:0]  p0b_fi_sh_next_c;
      logic        p0b_fi_ge52_next_c, p0b_fi_sh_ge56_next_c;
      logic [3:0]  p0b_fi_lsh4_next_c;
      logic [4:0]  p0b_fi_mod_lsh5_next_c;
      logic        p0b_fi_rpass_next_c, p0b_fi_ge64_next_c, p0b_fi_modz_next_c;

      assign p0b_ua_c = fpuc_unpack_p0b(p0a_ua_r);
      assign p0b_ub_c = fpuc_unpack_p0b(p0a_ub_r);
      assign p0b_uc_c = fpuc_unpack_p0b(p0a_uc_r);

      always_comb begin : p0b_route_special_and_fi_pre
        logic               zero_sign_v;
        logic [63:0]        fma_c_raw_v, if_src_v;
        /* verilator lint_off UNUSEDSIGNAL */
        logic signed [15:0] exp_raw_s, bias_s, fi_fw_s, fi_exp_norm_s, fi_sh_norm_s, fi_lsh_s;
        /* verilator lint_on UNUSEDSIGNAL */
        logic               addsub0, addsub1, addsub2, addsub3;

        // Precompute INT->FP sign-extend + 64b carry-select abs in p0b (removes 64b CPA from p1a!)
        if_src_v      = p0a_iw_r ? p0a_a_r
                                 : (p0a_is_r ? {{32{p0a_a_r[31]}}, p0a_a_r[31:0]}
                                             : {32'd0, p0a_a_r[31:0]});
        p0b_if_sign_c = p0a_is_r && if_src_v[63];
        p0b_if_zero_c = (if_src_v == 64'd0);
        p0b_if_mag_c  = p0b_if_sign_c ? fpu_inc64_csel(~if_src_v, 1'b1)[63:0] : if_src_v;

        addsub0 =  p0a_op_is_addsub_r;
        addsub1 = ~p0a_op_is_addsub_n_r;
        addsub2 =  p0a_op_is_addsub_d_r;
        addsub3 = ~p0a_op_is_addsub_dn_r;

        if (addsub0) begin
          p0b_fma_ub_c      = '0;
          p0b_fma_ub_c.mant = {1'b1, 52'd0};
        end else begin
          p0b_fma_ub_c = p0b_ub_c;
        end
        p0b_fma_uc_c = addsub1 ? p0b_ub_c : p0b_uc_c;
        fma_c_raw_v  = addsub2 ? p0a_b_r  : p0a_c_raw_r;

        p0b_p_sign_c       = p0a_ua_r.sign ^ (addsub3 ? 1'b0 : p0a_ub_r.sign) ^ p0a_fma_neg_p_r;
        p0b_c_sign_c       = p0a_op_is_mul_r
                             ? p0b_p_sign_c
                             : ((addsub3 ? p0a_ub_r.sign : p0a_uc_r.sign) ^ p0a_fma_neg_c_r);
        p0b_c_is_zero_c    = p0a_op_is_mul_r ? 1'b1
                                             : (addsub3 ? p0a_ub_r.is_zero : p0a_uc_r.is_zero);
        p0b_fma_sp_c       = 1'b0;
        p0b_fma_sp_flags_c = 5'd0;
        p0b_fma_sp_bits_c  = 64'd0;
        zero_sign_v        = 1'b0;

        if ((p0b_ua_c.is_inf && p0b_fma_ub_c.is_zero) || (p0b_ua_c.is_zero && p0b_fma_ub_c.is_inf)) begin
          p0b_fma_sp_c       = 1'b1;
          p0b_fma_sp_flags_c = 5'b10000;
          p0b_fma_sp_bits_c  = fpuc_canon_nan(p0a_dst_fmt_r);
        end else if (p0b_ua_c.is_nan || p0b_fma_ub_c.is_nan || (!p0a_op_is_mul_r && p0b_fma_uc_c.is_nan)) begin
          p0b_fma_sp_c       = 1'b1;
          p0b_fma_sp_flags_c = {p0b_ua_c.is_snan | p0b_fma_ub_c.is_snan | (!p0a_op_is_mul_r && p0b_fma_uc_c.is_snan), 4'b0000};
          p0b_fma_sp_bits_c  = fpuc_canon_nan(p0a_dst_fmt_r);
        end else if (p0b_ua_c.is_inf || p0b_fma_ub_c.is_inf) begin
          p0b_fma_sp_c = 1'b1;
          if (!p0a_op_is_mul_r && p0b_fma_uc_c.is_inf && (p0b_c_sign_c != p0b_p_sign_c)) begin
            p0b_fma_sp_flags_c = 5'b10000;
            p0b_fma_sp_bits_c  = fpuc_canon_nan(p0a_dst_fmt_r);
          end else begin
            p0b_fma_sp_bits_c  = fpuc_inf(p0b_p_sign_c, p0a_dst_fmt_r);
          end
        end else if (!p0a_op_is_mul_r && p0b_fma_uc_c.is_inf) begin
          p0b_fma_sp_c      = 1'b1;
          p0b_fma_sp_bits_c = fpuc_inf(p0b_c_sign_c, p0a_dst_fmt_r);
        end else if (p0b_ua_c.is_zero || p0b_fma_ub_c.is_zero) begin
          p0b_fma_sp_c = 1'b1;
          if (p0a_op_is_mul_r || p0b_fma_uc_c.is_zero) begin
            zero_sign_v       = (p0b_p_sign_c == p0b_c_sign_c) ? p0b_p_sign_c
                                                               : (p0a_rm_r == mosaic_pkg::FP_RM_RDN);
            p0b_fma_sp_bits_c = fpuc_zero(zero_sign_v, p0a_dst_fmt_r);
          end else begin
            p0b_fma_sp_bits_c = fpuc_with_sign(fma_c_raw_v, p0b_c_sign_c, p0a_dst_fmt_r);
          end
        end else if (addsub3 && p0b_fma_uc_c.is_zero) begin
          p0b_fma_sp_c      = 1'b1;
          p0b_fma_sp_bits_c = fpuc_with_sign(p0a_a_r, p0b_ua_c.sign, p0a_dst_fmt_r);
        end

        exp_raw_s = {5'd0, p0a_ua_r.exp_raw};
        bias_s    = fp_sext14(p0a_ua_r.bias);
        unique case (p0a_src_fmt_r)
          FPU_FMT_D: fi_fw_s = 16'sd52;
          FPU_FMT_S: fi_fw_s = 16'sd23;
          FPU_FMT_H: fi_fw_s = 16'sd10;
          default:   fi_fw_s = 16'sd7;
        endcase
        fi_exp_norm_s          = exp_raw_s - bias_s;
        fi_sh_norm_s           = (16'sd52 + bias_s) - exp_raw_s;
        fi_lsh_s               = exp_raw_s - (16'sd52 + bias_s);
        p0b_fi_ge52_next_c     = !p0a_ua_r.is_zero && !p0a_ua_r.is_sub && !p0a_ua_r.is_inf && !p0a_ua_r.is_nan &&
                                 (exp_raw_s >= (bias_s + 16'sd52));
        p0b_fi_sh_ge56_next_c  = p0a_ua_r.is_zero || p0a_ua_r.is_sub ||
                                 (!p0a_ua_r.is_inf && !p0a_ua_r.is_nan && (fi_sh_norm_s >= 16'sd56));
        p0b_fi_sh_next_c       = fi_sh_norm_s[5:0];
        p0b_fi_lsh4_next_c     = fi_exp_norm_s[3:0] - 4'd4;
        p0b_fi_mod_lsh5_next_c = fi_lsh_s[4:0];
        p0b_fi_rpass_next_c    = !p0a_ua_r.is_zero && !p0a_ua_r.is_sub && !p0a_ua_r.is_inf && !p0a_ua_r.is_nan &&
                                 (exp_raw_s >= (bias_s + fi_fw_s));
        p0b_fi_ge64_next_c     = !p0a_ua_r.is_zero && !p0a_ua_r.is_sub && !p0a_ua_r.is_inf && !p0a_ua_r.is_nan &&
                                 (exp_raw_s >= (bias_s + 16'sd64));
        p0b_fi_modz_next_c     = p0a_ua_r.is_nan || p0a_ua_r.is_inf || p0a_ua_r.is_zero || p0a_ua_r.is_sub ||
                                 (exp_raw_s < bias_s) || (exp_raw_s >= (bias_s + 16'sd84));
      end

      // Bind shared Stage-1 helpers (`cvt_rnd_prep`, `fast_res_c`) to p0b_*_r FFs!
      assign s1_ua_c           = p0b_ua_r;
      assign s1_ub_c           = p0b_fma_ub_r;
      assign s1_fma_ub_c       = p0b_fma_ub_r;
      assign s1_fma_uc_c       = p0b_fma_uc_r;
      assign s1_a_c            = p0b_a_r;
      assign s1_b_c            = p0b_b_r;
      assign s1_fma_c_raw_c    = 64'd0;
      assign s1_op_c           = p0b_op_r;
      assign s1_fmt_s_c        = p0b_fmt_s_r;
      assign s1_ext_en_c       = p0b_ext_en_r;
      assign s1_iw_c           = p0b_iw_r;
      assign s1_is_c           = p0b_is_r;
      assign s1_src_fmt_c      = p0b_src_fmt_r;
      assign s1_dst_fmt_c      = p0b_dst_fmt_r;
      assign s1_op_fmt_c       = p0b_op_fmt_r;
      assign s1_rm_c           = p0b_rm_r;
      assign s1_fma_neg_p_c    = p0b_fma_neg_p_r;
      assign s1_fma_neg_c_c    = p0b_fma_neg_c_r;
      assign s1_op_is_addsub_c = p0b_op_is_addsub_r;
      assign s1_op_is_mul_c    = p0b_op_is_mul_r;
      assign s1_op_is_cvt_if_c = p0b_op_is_cvt_if_r;
      assign s1_op_is_round_c  = p0b_op_is_round_r;
      assign s1_op_is_cvtmod_c = p0b_op_is_cvtmod_r;

      // ---------------- Stage p1a: 3x (18x53) Pure 6-Level Wallace CSA (ZERO CPAs!)
      //                  || 4-slice FI Shift + fi_inc || 4x14b Parallel CMP Phase A || Fast Ops
      logic [70:0]        p1a_s0_next_c, p1a_c0_next_c, p1a_s1_next_c, p1a_c1_next_c;
      logic [69:0]        p1a_s2_next_c, p1a_c2_next_c;
      logic [15:0]        p1a_aux_next_c;
      logic               p1a_sp_next_c, p1a_psgn_next_c;
      logic [4:0]         p1a_sp_flags_next_c;
      logic [63:0]        p1a_sp_bits_next_c;
      logic signed [15:0] p1a_ep_base_next_c, p1a_ediff0_next_c;
      logic [52:0]        p1a_mc_next_c;
      logic               p1a_rod_ovf_next_c, p1a_fi_rnd_next_c;
      logic               p0b_is_est_c;
      assign p0b_is_est_c = (p0b_op_r == mosaic_pkg::FP_REC7) || (p0b_op_r == mosaic_pkg::FP_RSQRT7);

      always_comb begin : p1a_split_mul_and_mux
        fpu_csa71_t   sl0, sl1, sl2;
        logic [52:0]  ma_c1, mb_c1;
        logic [5:0]   fsh [4];
        /* verilator lint_off UNUSEDSIGNAL */
        logic [55:0]  fi_s0, fi_s1, fi_s2, fi_s3, fi_s4, fi_s5, fi_s6;
        /* verilator lint_on UNUSEDSIGNAL */
        logic         fi_st;
        logic [63:0]  fi_q64;
        logic [31:0]  fi_mod_lo;
        logic         fi_g, fi_rb, fi_sb, fi_inex, fi_inc;
        logic [2:0]   fi_rm_e;
        logic [2:0]   mcmp;
        logic         exp_lt, exp_gt, exp_eq, mag_lt, mag_gt, cmp_lt, cmp_eq;
        logic         cmp_is_min, cmp_is_m, cmp_nv, cmp_sign, cmp_bit;
        logic [2:0]   cmp_sel;
        /* verilator lint_off UNUSEDSIGNAL */
        logic signed [15:0] rod_e_s, rod_expf_s, rod_shn_s;
        /* verilator lint_on UNUSEDSIGNAL */
        logic         rod_is_norm, rod_ovf, rod_sh_ovf;
        logic         est_is_rec7, est_odd, est_ovf, est_sub, est_sub_is0;
        logic [6:0]   est_addr7, est_rec_sig, est_rsq_sig, est_sig7;
        logic [5:0]   est_addr6;
        /* verilator lint_off UNUSEDSIGNAL */
        logic signed [15:0] est_e_s, est_onorm_s, est_obias_s;
        /* verilator lint_on UNUSEDSIGNAL */
        logic [10:0]  est_exp11;
        logic         ua_snan_n, ua_nan_n, ua_inf_n, ua_zero_n, ua_sign_n;
        logic [63:0]  rnd_sp_bits;
        logic [4:0]   rnd_sp_flags;
        logic         rnd_sp;

        // Low-fanout ua flag copy (under p0b_en_nfma_c) isolates rec7/rsqrt7/rod/cvt_ff from p0b_ua_r!
        {ua_snan_n, ua_nan_n, ua_inf_n, ua_zero_n, ua_sign_n} = ~p0b_ua_fl_n_r;

        // Unmergeable 4-copy mul operands (isolates p0b_ua_r.mant from sl0 -> fanout <= 18 per FF!)
        ma_c1 = ~p0b_ma_c1_n_r;
        mb_c1 = ~p0b_mb_c1_n_r;
        sl0 = fpu_mul18x53_csa(~p0b_ma_c0_n_r, p0b_fma_ub_r.mant[17:0],  mb_c1[17:0],  p0b_mb_c2_r[17:0]);
        sl1 = fpu_mul18x53_csa(ma_c1,         p0b_fma_ub_r.mant[35:18], mb_c1[35:18], p0b_mb_c2_r[35:18]);
        sl2 = fpu_mul18x53_csa(p0b_ma_c2_r,   {1'b0, p0b_fma_ub_r.mant[52:36]},
                                              {1'b0, mb_c1[52:36]},
                                              {1'b0, p0b_mb_c2_r[52:36]});

        // 4 unmergeable copies of FI shift amount (fanout <= 14 per FF!)
        fsh[0] =  p0b_fi_sh0_r;
        fsh[1] = ~p0b_fi_sh1_n_r;
        fsh[2] =  p0b_fi_sh2_r;
        fsh[3] = ~p0b_fi_sh3_n_r;

        fi_s0 = {1'b0, p0b_ua_r.mant, 2'b00};
        fi_st = 1'b0;
        if (p0b_fi_sh_ge56_r) begin
          fi_s6 = 56'd0;
          fi_st = |fi_s0;
        end else begin
          fi_st = fi_st | (fsh[0][5] & (|fi_s0[31:0]));
          for (int j = 0; j < 56; j++) begin
            fi_s1[j] = fsh[j / 14][5] ? ((j < 24) ? fi_s0[j + 32] : 1'b0) : fi_s0[j];
          end
          fi_st = fi_st | (fsh[1][4] & (|fi_s1[15:0]));
          for (int j = 0; j < 56; j++) begin
            fi_s2[j] = fsh[j / 14][4] ? ((j < 40) ? fi_s1[j + 16] : 1'b0) : fi_s1[j];
          end
          fi_st = fi_st | (fsh[2][3] & (|fi_s2[7:0]));
          for (int j = 0; j < 56; j++) begin
            fi_s3[j] = fsh[j / 14][3] ? ((j < 48) ? fi_s2[j + 8] : 1'b0) : fi_s2[j];
          end
          fi_st = fi_st | (fsh[3][2] & (|fi_s3[3:0]));
          for (int j = 0; j < 56; j++) begin
            fi_s4[j] = fsh[j / 14][2] ? ((j < 52) ? fi_s3[j + 4] : 1'b0) : fi_s3[j];
          end
          fi_st = fi_st | (fsh[0][1] & (|fi_s4[1:0]));
          for (int j = 0; j < 56; j++) begin
            fi_s5[j] = fsh[j / 14][1] ? ((j < 54) ? fi_s4[j + 2] : 1'b0) : fi_s4[j];
          end
          fi_st = fi_st | (fsh[1][0] & fi_s5[0]);
          for (int j = 0; j < 56; j++) begin
            fi_s6[j] = fsh[j / 14][0] ? ((j < 55) ? fi_s5[j + 1] : 1'b0) : fi_s5[j];
          end
        end

        if (p0b_fi_ge52_r) begin
          fi_q64    = {11'd0, p0b_ua_r.mant} << p0b_fi_lsh4_r;
          fi_g      = 1'b0;
          fi_rb     = 1'b0;
          fi_sb     = 1'b0;
          fi_mod_lo = p0b_ua_r.mant[31:0] << p0b_fi_mod_lsh5_r;
        end else begin
          fi_q64    = {11'd0, fi_s6[54:2]};
          fi_g      = fi_s6[1];
          fi_rb     = fi_s6[0];
          fi_sb     = fi_st;
          fi_mod_lo = fi_s6[33:2];
        end
        fi_inex = fi_g | fi_rb | fi_sb;
        fi_rm_e = p0b_op_is_cvtmod_r ? mosaic_pkg::FP_RM_RTZ : p0b_rm_r;
        unique case (fi_rm_e)
          mosaic_pkg::FP_RM_RNE: fi_inc = fi_g & (fi_rb | fi_sb | fi_q64[0]);
          mosaic_pkg::FP_RM_RTZ: fi_inc = 1'b0;
          mosaic_pkg::FP_RM_RDN: fi_inc = p0b_ua_r.sign & fi_inex;
          mosaic_pkg::FP_RM_RUP: fi_inc = (~p0b_ua_r.sign) & fi_inex;
          mosaic_pkg::FP_RM_RMM: fi_inc = fi_g;
          default:               fi_inc = fi_g & (fi_rb | fi_sb | fi_q64[0]);
        endcase

        // Split CMP/MINMAX Phase A: 4x14b parallel compare -> 6-bit decision
        mcmp   = fpu_cmp53_fast(p0b_ua_r.mant, p0b_fma_ub_r.mant);
        exp_lt = ($signed(p0b_ua_r.exp) < $signed(p0b_fma_ub_r.exp));
        exp_gt = ($signed(p0b_ua_r.exp) > $signed(p0b_fma_ub_r.exp));
        exp_eq = (p0b_ua_r.exp == p0b_fma_ub_r.exp);
        mag_lt = exp_lt || (exp_eq && mcmp[1]);
        mag_gt = exp_gt || (exp_eq && mcmp[2]);

        if (p0b_ua_r.is_inf || p0b_fma_ub_r.is_inf) begin
          cmp_eq = p0b_ua_r.is_inf & p0b_fma_ub_r.is_inf & (p0b_ua_r.sign == p0b_fma_ub_r.sign);
        end else if (p0b_ua_r.is_zero || p0b_fma_ub_r.is_zero) begin
          cmp_eq = p0b_ua_r.is_zero & p0b_fma_ub_r.is_zero;
        end else begin
          cmp_eq = (p0b_ua_r.sign == p0b_fma_ub_r.sign) && exp_eq && mcmp[0];
        end

        if (p0b_ext_en_r && p0b_ua_r.is_zero && p0b_fma_ub_r.is_zero) begin
          cmp_lt = 1'b0;
        end else if (p0b_ua_r.is_inf && p0b_fma_ub_r.is_inf) begin
          cmp_lt = p0b_ua_r.sign & ~p0b_fma_ub_r.sign;
        end else if (p0b_ua_r.is_inf) begin
          cmp_lt = p0b_ua_r.sign;
        end else if (p0b_fma_ub_r.is_inf) begin
          cmp_lt = ~p0b_fma_ub_r.sign;
        end else if (p0b_ua_r.sign != p0b_fma_ub_r.sign) begin
          cmp_lt = p0b_ua_r.sign;
        end else if (p0b_ua_r.sign) begin
          cmp_lt = p0b_ext_en_r ? mag_gt : ~mag_lt;
        end else begin
          cmp_lt = mag_lt;
        end

        cmp_sel  = 3'd0;
        cmp_nv   = 1'b0;
        cmp_sign = 1'b0;
        cmp_bit  = 1'b0;
        if ((p0b_op_r == mosaic_pkg::FP_CMP_EQ)  || (p0b_op_r == mosaic_pkg::FP_CMP_LT) ||
            (p0b_op_r == mosaic_pkg::FP_CMP_LE)  || (p0b_op_r == mosaic_pkg::FP_CMP_LEQ) ||
            (p0b_op_r == mosaic_pkg::FP_CMP_LTQ)) begin
          if (p0b_ua_r.is_nan || p0b_fma_ub_r.is_nan) begin
            if (p0b_op_r == mosaic_pkg::FP_CMP_EQ) begin
              cmp_nv = p0b_ua_r.is_snan | p0b_fma_ub_r.is_snan;
            end else if ((p0b_op_r == mosaic_pkg::FP_CMP_LEQ) || (p0b_op_r == mosaic_pkg::FP_CMP_LTQ)) begin
              cmp_nv = MutFleqSignalling ? 1'b1 : (p0b_ua_r.is_snan | p0b_fma_ub_r.is_snan);
            end else begin
              cmp_nv = 1'b1;
            end
            cmp_sel = 3'd0;
          end else begin
            cmp_sel = 3'd1;
            unique case (p0b_op_r)
              mosaic_pkg::FP_CMP_EQ:  cmp_bit = cmp_eq;
              mosaic_pkg::FP_CMP_LT,
              mosaic_pkg::FP_CMP_LTQ: cmp_bit = cmp_lt;
              default:                cmp_bit = cmp_lt | cmp_eq;
            endcase
          end
        end else begin
          cmp_is_min = (p0b_op_r == mosaic_pkg::FP_MIN)  || (p0b_op_r == mosaic_pkg::FP_MINM);
          cmp_is_m   = ((p0b_op_r == mosaic_pkg::FP_MINM) || (p0b_op_r == mosaic_pkg::FP_MAXM)) && !MutFminmNan;
          if (p0b_ua_r.is_nan && p0b_fma_ub_r.is_nan) begin
            cmp_nv  = p0b_ua_r.is_snan | p0b_fma_ub_r.is_snan;
            cmp_sel = 3'd2;
          end else if (cmp_is_m && (p0b_ua_r.is_nan || p0b_fma_ub_r.is_nan)) begin
            cmp_nv  = p0b_ua_r.is_snan | p0b_fma_ub_r.is_snan;
            cmp_sel = 3'd2;
          end else if (p0b_ua_r.is_nan) begin
            cmp_nv   = p0b_ua_r.is_snan;
            cmp_sel  = 3'd5;
            cmp_sign = p0b_fma_ub_r.sign;
          end else if (p0b_fma_ub_r.is_nan) begin
            cmp_nv   = p0b_fma_ub_r.is_snan;
            cmp_sel  = 3'd4;
            cmp_sign = p0b_ua_r.sign;
          end else if (p0b_ua_r.is_zero && p0b_fma_ub_r.is_zero) begin
            cmp_sel  = 3'd3;
            if (cmp_is_m && MutMinmZeroSign) begin
              cmp_sign = cmp_is_min ? (p0b_ua_r.sign & p0b_fma_ub_r.sign)
                                    : (p0b_ua_r.sign | p0b_fma_ub_r.sign);
            end else begin
              cmp_sign = cmp_is_min ? (p0b_ua_r.sign | p0b_fma_ub_r.sign)
                                    : (p0b_ua_r.sign & p0b_fma_ub_r.sign);
            end
          end else if (cmp_is_min) begin
            cmp_sel  = cmp_lt ? 3'd4 : 3'd5;
            cmp_sign = cmp_lt ? p0b_ua_r.sign : p0b_fma_ub_r.sign;
          end else begin
            cmp_sel  = cmp_lt ? 3'd5 : 3'd4;
            cmp_sign = cmp_lt ? p0b_fma_ub_r.sign : p0b_ua_r.sign;
          end
        end

        // Split CVT_F_F_ROD Phase A (exp/shift precompute in p1a -> barrel shift in p1b!)
        rod_e_s     = fp_sext14(p0b_ua_r.exp);
        rod_is_norm = (rod_e_s >= -16'sd126);
        rod_expf_s  = rod_e_s + 16'sd127;
        rod_ovf     = (rod_e_s >= 16'sd128);
        rod_shn_s   = (-16'sd97) - rod_e_s;
        rod_sh_ovf  = (rod_shn_s >= 16'sd56);

        // Split rec7/rsqrt7 Phase A: parallel 7b/6b ROM lookup + direct exp sub & range flags (~0.7ns!)
        est_is_rec7 = (p0b_op_r == mosaic_pkg::FP_REC7);
        est_e_s     = fp_sext14(p0b_ua_r.exp);
        est_onorm_s = (p0b_fmt_s_r ? 16'sd126 : 16'sd1022) - est_e_s;
        est_obias_s = ((p0b_fmt_s_r ? 16'sd253 : 16'sd2045) - est_e_s) >>> 1;
        est_ovf     = est_e_s < (p0b_fmt_s_r ? -16'sd128 : -16'sd1024);
        est_sub     = est_e_s >= (p0b_fmt_s_r ? 16'sd126 : 16'sd1022);
        est_sub_is0 = (est_e_s == (p0b_fmt_s_r ? 16'sd126 : 16'sd1022));
        est_exp11   = est_is_rec7 ? est_onorm_s[10:0] : est_obias_s[10:0];
        est_addr7   = MutRec7Addr ? 7'(p0b_est_addr7_r + 7'd1) : p0b_est_addr7_r;
        est_addr6   = p0b_est_addr7_r[6:1];
        est_odd     = ~p0b_ua_r.exp[0];
        est_rec_sig = FPU_REC7_TBL[est_addr7];
        est_rsq_sig = MutRsqrt7HalfSwap
                      ? (est_odd ? FPU_RSQRT7_EVEN[est_addr6] : FPU_RSQRT7_ODD[est_addr6])
                      : (est_odd ? FPU_RSQRT7_ODD[est_addr6]  : FPU_RSQRT7_EVEN[est_addr6]);
        est_sig7    = est_is_rec7 ? est_rec_sig : est_rsq_sig;

        // Precompute CVT_IF/CVT_FF special flags
        rnd_sp       = 1'b0;
        rnd_sp_flags = 5'd0;
        rnd_sp_bits  = 64'd0;
        if (p0b_op_is_cvt_if_r) begin
          if (p0b_if_zero_r) begin
            rnd_sp      = 1'b1;
            rnd_sp_bits = fpuc_zero(1'b0, p0b_dst_fmt_r);
          end
        end else begin
          if (ua_nan_n) begin
            rnd_sp       = 1'b1;
            rnd_sp_flags = {ua_snan_n, 4'b0000};
            rnd_sp_bits  = fpuc_canon_nan(p0b_dst_fmt_r);
          end else if (ua_inf_n) begin
            rnd_sp      = 1'b1;
            rnd_sp_bits = fpuc_inf(ua_sign_n, p0b_dst_fmt_r);
          end else if (ua_zero_n) begin
            rnd_sp      = 1'b1;
            rnd_sp_bits = fpuc_zero(ua_sign_n, p0b_dst_fmt_r);
          end
        end

        // Independent per-field muxes (prevents p0b_is_fma_r/p0b_is_rod_r/p0b_is_cmp_r fanout cascade!)
        p1a_c0_next_c       = sl0.c;
        p1a_s2_next_c       = sl2.s[69:0];
        p1a_c2_next_c       = sl2.c[69:0];
        p1a_rod_ovf_next_c  = rod_sh_ovf;
        p1a_fi_rnd_next_c   = p0b_op_is_round_r;

        // p1a_s0: only overridden by fi / uses_rnd (mutually exclusive with fma/cmp/rod!)
        if (p0b_is_fi_r) begin
          p1a_s0_next_c = {7'd0, fi_q64};
        end else if (p0b_uses_rnd_r) begin
          p1a_s0_next_c = p0b_op_is_cvt_if_r ? {7'd0, p0b_a_r} : {15'd0, p0b_ua_r.mant, 3'b000};
        end else begin
          p1a_s0_next_c = sl0.s;
        end

        // p1a_s1 / p1a_c1: only overridden by cmp (split p0b_is_cmp_r vs ~p0b_is_cmp_n_r!)
        p1a_s1_next_c = p0b_is_cmp_r      ? {7'd0, p0b_a_r} : sl1.s;
        p1a_c1_next_c = (~p0b_is_cmp_n_r) ? {7'd0, p0b_b_r} : sl1.c;

        // p1a_mc: only overridden by rod / fi
        if (p0b_is_rod_r) begin
          p1a_mc_next_c = p0b_ua_r.mant;
        end else if (p0b_is_fi_r) begin
          p1a_mc_next_c = {21'd0, fi_mod_lo};
        end else begin
          p1a_mc_next_c = p0b_op_is_mul_r ? 53'd0 : p0b_fma_uc_r.mant;
        end

        // p1a_ep_base + precomputed p1a_ediff0 = ep_base - ec (eliminates serial exp-diff in p1b!)
        p1a_ep_base_next_c = fp_sext14(p0b_ua_r.exp) + fp_sext14(p0b_fma_ub_r.exp);
        p1a_ediff0_next_c  = p1a_ep_base_next_c - fp_sext14(p0b_fma_uc_r.exp);
        if (p0b_uses_rnd_r && !p0b_is_fi_r) begin
          p1a_ep_base_next_c = p0b_op_is_cvt_if_r ? 16'sd107 : fp_sext14(p0b_ua_r.exp);
        end

        p1a_psgn_next_c = p0b_is_fma_d_r ? p0b_p_sign_r
                                         : (p0b_op_is_cvt_if_r ? p0b_if_sign_r : ua_sign_n);

        // p1a_aux (16b)
        if (p0b_is_rod_r) begin
          p1a_aux_next_c = {3'b000, rod_ovf, rod_is_norm, ua_sign_n,
                            ua_zero_n, ua_inf_n, ua_nan_n, ua_snan_n, rod_shn_s[5:0]};
        end else if (p0b_is_cmp_r) begin
          p1a_aux_next_c = {10'd0, cmp_bit, cmp_sign, cmp_nv, cmp_sel};
        end else if (p0b_is_fi_r) begin
          p1a_aux_next_c = {1'b0,
                            (p0b_op_r == mosaic_pkg::FP_ROUNDNX),
                            1'b0, // fi_is_rnd carried on dedicated low-FO p1a_fi_rnd0/1_r!
                            p0b_op_is_cvtmod_r,
                            p0b_is_r,
                            p0b_iw_r,
                            ua_snan_n,
                            ua_zero_n,
                            ua_inf_n,
                            ua_nan_n,
                            ua_sign_n,
                            p0b_fi_modz_r,
                            p0b_fi_ge64_r,
                            p0b_fi_rpass_r,
                            fi_inex,
                            fi_inc};
        end else if (p0b_uses_rnd_r) begin
          p1a_aux_next_c = (p0b_op_is_cvt_if_r && !p0b_if_zero_r) ? 16'h0008 : 16'd0;
        end else begin
          p1a_aux_next_c = 16'd0;
        end

        // p1a_sp / p1a_sp_flags / p1a_sp_bits (uses p0b_is_fma_d_r to isolate fanout!)
        if (p0b_is_fma_d_r) begin
          p1a_sp_next_c       = p0b_fma_sp_r;
          p1a_sp_flags_next_c = p0b_fma_sp_flags_r;
          p1a_sp_bits_next_c  = p0b_fma_sp_bits_r;
        end else if (p0b_is_rod_r) begin
          p1a_sp_next_c       = 1'b0;
          p1a_sp_flags_next_c = 5'd0;
          p1a_sp_bits_next_c  = {56'd0, rod_expf_s[7:0]};
        end else if (p0b_is_cmp_r) begin
          p1a_sp_next_c       = 1'b0;
          p1a_sp_flags_next_c = 5'd0;
          p1a_sp_bits_next_c  = 64'd0;
        end else if (p0b_is_fi_r) begin
          p1a_sp_next_c       = 1'b0;
          p1a_sp_flags_next_c = 5'd0;
          p1a_sp_bits_next_c  = p0b_a_r;
        end else if (p0b_uses_rnd_r) begin
          p1a_sp_next_c       = rnd_sp;
          p1a_sp_flags_next_c = rnd_sp_flags;
          p1a_sp_bits_next_c  = rnd_sp_bits;
        end else if (p0b_is_est_c) begin
          p1a_sp_next_c       = 1'b0;
          p1a_sp_flags_next_c = 5'd0;
          p1a_sp_bits_next_c  = {35'd0, est_is_rec7, p0b_fmt_s_r, ~p0b_fmt_s_r, ua_sign_n, ua_nan_n,
                                 ua_snan_n, ua_zero_n, ua_inf_n, est_ovf, est_sub, est_sub_is0,
                                 est_sig7, est_exp11};
        end else begin
          p1a_sp_next_c       = 1'b1;
          p1a_sp_flags_next_c = {fast_res_c.nv, fast_res_c.dz, fast_res_c.of,
                                 fast_res_c.uf, fast_res_c.nx};
          p1a_sp_bits_next_c  = fast_res_c.bits;
        end
      end

      // ---------------- Stage p1b: Split 53x53 Mul Phase B (3-lvl 106b CSA + 13x8+2 csel CPA)
      //                  + Precomputed Exp Diff + FI fast 64b inc + CMP + ROD Phase B!
      fma_s1_t            p1b_s1_next_c;
      logic               p1b_pa105_next_c, p1b_ptop_next_c, p1b_eq_next_c, p1b_shovf_next_c;
      logic [2:0]         p1b_sh_hi_next_c;
      logic [3:0]         p1b_sh_lo_next_c;
      logic signed [15:0] p1b_ts_next_c;

      always_comb begin : p1b_mul_compress_and_prep
        logic [105:0]       w0, w1, w2, w3, w4, w5, pa_full;
        fpu_csa106_t        cs_a, cs_b, cs_c, cs_d;
        logic signed [15:0] ep0, ep1, ec_s, d0_s, d1_s, abs0, abs1, ts0, ts1;
        logic               ptop0, ptop1, eq0, eq1, shovf0, shovf1;
        logic [6:0]         sh0, sh1, sh_sel;
        logic [64:0]        fi_mag65;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [64:0]        fi_neg65;
        /* verilator lint_on UNUSEDSIGNAL */
        logic [31:0]        fi_mod_lo_s;
        logic [63:0]        fi_sp_bits;
        logic               fi_inc, fi_inex, fi_sgn, fi_iw, fi_is, fi_is_mod, fi_is_rndnx;
        logic               fi_iw_e, fi_is_e, fi_rnd_nx;
        logic [2:0]         cmp_sel;
        logic               cmp_nv, cmp_sign, cmp_bit;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [56:0]        rod_sh_raw;
        /* verilator lint_on UNUSEDSIGNAL */
        logic               rod_snan, rod_nan, rod_inf, rod_zero, rod_sgn, rod_norm, rod_ovf;
        logic               rod_drop, rod_q0, rod_sub_drop, rod_f0;
        logic [11:0]        rod_sub_lo;
        logic [10:0]        rod_sub_hi;
        fp_result_t         rod_res, est_res;
        logic               est_is_rec7, est_fmt_s, est_fmt_s_n, est_sign, est_nan, est_snan, est_zero, est_inf;
        logic               est_ovf, est_sub, est_sub_is0, est_rm_max;
        logic [6:0]         est_sig7;
        logic [10:0]        est_exp11;
        logic [31:0]        est_s_bits;
        logic [63:0]        est_d_bits;

        w0      = {35'd0, p1a_s0_r};
        w1      = {35'd0, p1a_c0_r};
        w2      = {17'd0, p1a_s1_r, 18'd0};
        w3      = {17'd0, p1a_c1_r, 18'd0};
        w4      = {p1a_s2_r, 36'd0};
        w5      = {p1a_c2_r, 36'd0};
        cs_a    = fpu_csa3_106(w0, w1, w2);
        cs_b    = fpu_csa3_106(w3, w4, w5);
        cs_c    = fpu_csa3_106(cs_a.s, cs_a.c, cs_b.s);
        cs_d    = fpu_csa3_106(cs_c.s, cs_c.c, cs_b.c);
        pa_full = fpu_add106_csel(cs_d.s, cs_d.c);

        // Precomputed d0_s = ep0 - ec_s -> -(d0_s + 1) == ~d0_s (single 16b inc, ~0.65ns!)
        ep0    = p1a_ep_base_r;
        ep1    = ep0 + 16'sd1;
        ec_s   = fp_sext14(p1a_ec_r);
        d0_s   = p1a_ediff0_r;
        d1_s   = d0_s + 16'sd1;
        ptop0  = p1a_c_is_zero_r || !d0_s[15];
        ts0    = ptop0 ? ep0 : ec_s;
        eq0    = (d0_s == 16'sd0);
        abs0   = p1a_c_is_zero_r ? 16'sd0 : (d0_s[15] ? (-d0_s) : d0_s);
        shovf0 = !p1a_c_is_zero_r && (abs0 >= 16'sd108);
        sh0    = abs0[6:0];

        ptop1  = p1a_c_is_zero_r || !d1_s[15];
        ts1    = ptop1 ? ep1 : ec_s;
        eq1    = (d1_s == 16'sd0);
        abs1   = p1a_c_is_zero_r ? 16'sd0 : (d1_s[15] ? (~d0_s) : d1_s);
        shovf1 = !p1a_c_is_zero_r && (abs1 >= 16'sd108);
        sh1    = abs1[6:0];

        p1b_pa105_next_c = pa_full[105];
        p1b_ptop_next_c  = pa_full[105] ? ptop1  : ptop0;
        p1b_ts_next_c    = pa_full[105] ? ts1    : ts0;
        p1b_eq_next_c    = pa_full[105] ? eq1    : eq0;
        p1b_shovf_next_c = pa_full[105] ? shovf1 : shovf0;
        sh_sel           = pa_full[105] ? sh1    : sh0;
        p1b_sh_hi_next_c = sh_sel[6:4];
        p1b_sh_lo_next_c = p1b_shovf_next_c ? 4'd0 : sh_sel[3:0];

        fi_inc      = p1a_aux_r[0];
        fi_inex     = p1a_aux_r[1];
        fi_sgn      = p1a_aux_r[5];
        fi_iw       = p1a_aux_r[10];
        fi_is       = p1a_aux_r[11];
        fi_is_mod   = p1a_aux_r[12];
        fi_is_rndnx = p1a_aux_r[14];
        fi_iw_e     = fi_is_mod ? 1'b0 : fi_iw;
        fi_is_e     = fi_is_mod ? 1'b1 : fi_is;
        fi_mag65    = fpu_inc64_csel(p1a_s0_r[63:0], fi_inc);
        fi_neg65    = fpu_inc64_csel(~p1a_s0_r[63:0], ~fi_inc);
        fi_rnd_nx   = MutRoundNx ? fi_inex : (fi_is_rndnx & fi_inex);
        fi_mod_lo_s = fi_sgn ? ((~p1a_mc_r[31:0]) + 32'd1) : p1a_mc_r[31:0];
        fi_sp_bits  = {(~p1a_fi_rnd1_n_r) ? p1a_sp_bits_r[63:32] : fi_neg65[63:32],
                       p1a_fi_rnd0_r      ? p1a_sp_bits_r[31:0]  : fi_neg65[31:0]};

        cmp_sel  = p1a_aux_r[2:0];
        cmp_nv   = p1a_aux_r[3];
        cmp_sign = p1a_aux_r[4];
        cmp_bit  = p1a_aux_r[5];

        // Split CVT_F_F_ROD Phase B (ovf applied at 23b output via dedicated low-FO p1a_rod_ovf0/1_r!)
        {rod_ovf, rod_norm, rod_sgn, rod_zero, rod_inf, rod_nan, rod_snan} = p1a_aux_r[12:6];
        rod_sh_raw   = fp_rshift56_sticky({3'd0, p1a_mc_r}, p1a_aux_r[5:0], 1'b0);
        rod_sub_drop = p1a_rod_ovf0_r ? (|p1a_mc_r) : rod_sh_raw[56];
        rod_sub_lo   = p1a_rod_ovf0_r ? 12'd0 : rod_sh_raw[11:0];
        rod_sub_hi   = (~p1a_rod_ovf1_n_r) ? 11'd0 : rod_sh_raw[22:12];
        rod_drop     = |p1a_mc_r[28:0];
        rod_q0       = p1a_mc_r[29] | (rod_drop & !MutRodTrunc);
        rod_f0       = rod_sub_lo[0] | (rod_sub_drop & !MutRodTrunc);
        rod_res      = '0;
        if (rod_nan) begin
          rod_res.nv   = rod_snan;
          rod_res.bits = fpuc_canon_nan(FPU_FMT_S);
        end else if (rod_inf) begin
          rod_res.bits = fpuc_inf(rod_sgn, FPU_FMT_S);
        end else if (rod_zero) begin
          rod_res.bits = fpuc_zero(rod_sgn, FPU_FMT_S);
        end else if (rod_norm) begin
          if (rod_ovf) begin
            rod_res.of   = 1'b1;
            rod_res.nx   = 1'b1;
            rod_res.bits = fpuc_max(rod_sgn, FPU_FMT_S);
          end else begin
            rod_res.nx   = rod_drop;
            rod_res.bits = {32'd0, rod_sgn, p1a_sp_bits_r[7:0], p1a_mc_r[51:30], rod_q0};
          end
        end else begin
          rod_res.uf   = rod_sub_drop;
          rod_res.nx   = rod_sub_drop;
          rod_res.bits = {32'd0, rod_sgn, 8'd0, rod_sub_hi, rod_sub_lo[11:1], rod_f0};
        end

        // Split rec7/rsqrt7 Phase B: zero-adder IEEE bit pack (complementary fmt_s / fmt_s_n -> FO <= 32!)
        {est_is_rec7, est_fmt_s, est_fmt_s_n, est_sign, est_nan, est_snan, est_zero, est_inf,
         est_ovf, est_sub, est_sub_is0, est_sig7, est_exp11} = p1a_sp_bits_r[28:0];
        est_rm_max = (p1a_rm_r == mosaic_pkg::FP_RM_RTZ) ||
                     ((p1a_rm_r == mosaic_pkg::FP_RM_RUP) && (est_sign == 1'b1)) ||
                     ((p1a_rm_r == mosaic_pkg::FP_RM_RDN) && (est_sign == 1'b0));
        est_res    = '0;
        est_s_bits = 32'd0;
        est_d_bits = 64'd0;
        if (est_is_rec7) begin
          if (est_nan) begin
            est_res.nv = est_snan;
            est_s_bits = 32'h7FC0_0000;
            est_d_bits = 64'h7FF8_0000_0000_0000;
          end else if (est_zero) begin
            est_res.dz = 1'b1;
            est_s_bits = {est_sign, 8'hFF, 23'd0};
            est_d_bits = {est_sign, 11'h7FF, 52'd0};
          end else if (est_inf) begin
            est_s_bits = {est_sign, 31'd0};
            est_d_bits = {est_sign, 63'd0};
          end else if (est_ovf) begin
            est_res.of = 1'b1;
            est_res.nx = 1'b1;
            est_s_bits = est_rm_max ? {est_sign, 8'hFE, 23'h7FFFFF} : {est_sign, 8'hFF, 23'd0};
            est_d_bits = est_rm_max ? {est_sign, 11'h7FE, 52'hF_FFFF_FFFF_FFFF} : {est_sign, 11'h7FF, 52'd0};
          end else if (est_sub) begin
            est_s_bits = est_sub_is0 ? {est_sign, 8'd0, 1'b1, est_sig7, 15'd0}
                                     : {est_sign, 8'd0, 1'b0, 1'b1, est_sig7, 14'd0};
            est_d_bits = est_sub_is0 ? {est_sign, 11'd0, 1'b1, est_sig7, 44'd0}
                                     : {est_sign, 11'd0, 1'b0, 1'b1, est_sig7, 43'd0};
          end else begin
            est_s_bits = {est_sign, est_exp11[7:0], est_sig7, 16'b0};
            est_d_bits = {est_sign, est_exp11, est_sig7, 45'b0};
          end
        end else begin
          if (est_nan) begin
            est_res.nv = est_snan;
            est_s_bits = 32'h7FC0_0000;
            est_d_bits = 64'h7FF8_0000_0000_0000;
          end else if (est_zero) begin
            est_res.dz = 1'b1;
            est_s_bits = {est_sign, 8'hFF, 23'd0};
            est_d_bits = {est_sign, 11'h7FF, 52'd0};
          end else if (est_inf) begin
            if (est_sign) begin
              est_res.nv = 1'b1;
              est_s_bits = 32'h7FC0_0000;
              est_d_bits = 64'h7FF8_0000_0000_0000;
            end else begin
              est_s_bits = 32'd0;
              est_d_bits = 64'd0;
            end
          end else if (est_sign) begin
            est_res.nv = 1'b1;
            est_s_bits = 32'h7FC0_0000;
            est_d_bits = 64'h7FF8_0000_0000_0000;
          end else begin
            est_s_bits = {est_sign, est_exp11[7:0], est_sig7, 16'b0};
            est_d_bits = {est_sign, est_exp11, est_sig7, 45'b0};
          end
        end
        est_res.bits = {est_fmt_s_n ? est_d_bits[63:32] : 32'd0,
                        est_fmt_s   ? est_s_bits        : est_d_bits[31:0]};

        p1b_s1_next_c = '0;
        if (p1a_is_fma_r) begin
          p1b_s1_next_c.special   = p1a_sp_r;
          p1b_s1_next_c.sp_flags  = p1a_sp_flags_r;
          p1b_s1_next_c.sp_bits   = p1a_sp_bits_r;
          p1b_s1_next_c.p_sign    = p1a_p_sign_r;
          p1b_s1_next_c.c_sign    = p1a_c_sign_r;
          p1b_s1_next_c.c_is_zero = p1a_c_is_zero_r;
          p1b_s1_next_c.e_p_base  = p1a_ep_base_r[14:0];
          p1b_s1_next_c.ec        = p1a_ec_r;
          p1b_s1_next_c.pa        = pa_full;
          p1b_s1_next_c.mc        = p1a_mc_r;
        end else if (p1a_is_rod_r) begin
          p1b_s1_next_c.special  = 1'b1;
          p1b_s1_next_c.sp_bits  = rod_res.bits;
          p1b_s1_next_c.sp_flags = {rod_res.nv, rod_res.dz, rod_res.of, rod_res.uf, rod_res.nx};
        end else if (p1a_is_est_r) begin
          p1b_s1_next_c.special  = 1'b1;
          p1b_s1_next_c.sp_bits  = est_res.bits;
          p1b_s1_next_c.sp_flags = {est_res.nv, est_res.dz, est_res.of, est_res.uf, est_res.nx};
        end else if (p1a_is_cmp_r) begin
          p1b_s1_next_c.special  = 1'b1;
          p1b_s1_next_c.sp_flags = {cmp_nv, 4'b0000};
          unique case (cmp_sel)
            3'd0:    p1b_s1_next_c.sp_bits = 64'd0;
            3'd1:    p1b_s1_next_c.sp_bits = {63'd0, cmp_bit};
            3'd2:    p1b_s1_next_c.sp_bits = fpuc_canon_nan(p1a_fmt_r);
            3'd3:    p1b_s1_next_c.sp_bits = fpuc_zero(cmp_sign, p1a_fmt_r);
            3'd4:    p1b_s1_next_c.sp_bits = fpuc_with_sign(p1a_s1_r[63:0], cmp_sign, p1a_fmt_r);
            default: p1b_s1_next_c.sp_bits = fpuc_with_sign(p1a_c1_r[63:0], cmp_sign, p1a_fmt_r);
          endcase
        end else if (p1a_is_fi_r) begin
          p1b_s1_next_c.pa[64:0]   = fi_mag65;
          p1b_s1_next_c.pa[96:65]  = fi_mod_lo_s;
          p1b_s1_next_c.pa[105:97] = {p1a_aux_r[2], p1a_aux_r[3], p1a_aux_r[4],
                                      fi_sgn, p1a_aux_r[6], p1a_aux_r[7], p1a_aux_r[8],
                                      p1a_aux_r[9], fi_inex};
          p1b_s1_next_c.mc[4:0]    = {fi_iw_e, fi_is_e, fi_is_mod, p1a_fi_rnd0_r, fi_rnd_nx};
          p1b_s1_next_c.sp_bits    = fi_sp_bits;
        end else begin
          p1b_s1_next_c.special   = p1a_sp_r;
          p1b_s1_next_c.sp_flags  = p1a_sp_flags_r;
          p1b_s1_next_c.sp_bits   = p1a_sp_bits_r;
          p1b_s1_next_c.p_sign    = p1a_p_sign_r;
          p1b_s1_next_c.e_p_base  = p1a_ep_base_r[14:0];
          p1b_s1_next_c.pa[63:0]  = p1a_s0_r[63:0];
          p1b_s1_next_c.pa[67:64] = p1a_aux_r[3:0];
        end
      end

      // ---------------- Stage p2a1: 4-Slice Coarse Align Right-Shift + Fast 53b Swap Compare
      //                  || FI Saturate/Clamp/FROUND/FCVTMOD (folds sp_bits into big_op[63:0]!)
      fma_s2a1_t  p2a1_next_c;
      logic [3:0] p2a1_sh_lo_next_c;
      logic       p2a1_swap_next_c, p2a1_eff_sub_next_c;

      always_comb begin : p2a1_coarse_align_and_fi_clamp
        logic [107:0] pa_top, c_top, big_op, sml_in, v1, v2, v3;
        logic         big_sign, sml_sign, eff_sub, swap_ab, st;
        logic [3:0]   pa105_4, ptop_4, shovf_4;
        logic [2:0]   sh_hi_4 [4];
        /* verilator lint_off UNUSEDSIGNAL */
        logic [2:0]   swap_cmp;
        /* verilator lint_on UNUSEDSIGNAL */
        logic [64:0]  fi_mag65;
        logic [63:0]  fi_neg64, fi_smax, fi_smin, fi_umax;
        logic [31:0]  fi_mod_lo_s;
        logic         fi_rpass, fi_ge64, fi_modz, fi_sgn, fi_nan, fi_inf, fi_zero, fi_snan, fi_inex;
        logic         fi_iw_e, fi_is_e, fi_is_mod, fi_is_rnd, fi_rnd_nx;
        /* verilator lint_off UNUSEDSIGNAL */
        fp_result_t   fi_res;
        /* verilator lint_on UNUSEDSIGNAL */

        pa105_4    = {~p1b_pa105_3n_r, p1b_pa105_2_r, ~p1b_pa105_1n_r, p1b_pa105_0_r};
        ptop_4     = {~p1b_ptop_3n_r,  p1b_ptop_2_r,  ~p1b_ptop_1n_r,  p1b_ptop_0_r};
        shovf_4    = {~p1b_shovf_3n_r, p1b_shovf_2_r, ~p1b_shovf_1n_r, p1b_shovf_0_r};
        sh_hi_4[0] =  p1b_sh_hi_0_r;
        sh_hi_4[1] = ~p1b_sh_hi_1n_r;
        sh_hi_4[2] =  p1b_sh_hi_2_r;
        sh_hi_4[3] = ~p1b_sh_hi_3n_r;

        p2a1_next_c         = '0;
        p2a1_sh_lo_next_c   = 4'd0;
        p2a1_swap_next_c    = 1'b0;
        p2a1_eff_sub_next_c = 1'b0;

        c_top = p1b_s1_r.c_is_zero ? 108'd0 : {p1b_s1_r.mc, 55'd0};
        for (int j = 0; j < 108; j++) begin
          logic pa_j0, pa_j1;
          pa_j1     = (j >= 2) ? p1b_s1_r.pa[j - 2] : 1'b0;
          pa_j0     = (j >= 3) ? p1b_s1_r.pa[j - 3] : 1'b0;
          pa_top[j] = pa105_4[j / 27] ? pa_j1 : pa_j0;
          big_op[j] = ptop_4[j / 27]  ? pa_top[j] : c_top[j];
          sml_in[j] = ptop_4[j / 27]  ? c_top[j]  : pa_top[j];
        end

        big_sign = ptop_4[0] ? p1b_s1_r.p_sign : p1b_s1_r.c_sign;
        sml_sign = ptop_4[0] ? p1b_s1_r.c_sign : p1b_s1_r.p_sign;
        eff_sub  = !p1b_s1_r.c_is_zero && (big_sign != sml_sign);
        swap_cmp = fpu_cmp53_fast(p1b_s1_r.mc, pa_top[107:55]);
        swap_ab  = eff_sub && p1b_eq_r && swap_cmp[2];

        st = 1'b0;
        if (shovf_4[0]) begin
          st = |sml_in;
        end else begin
          st = st | (sh_hi_4[0][2] & (|sml_in[63:0]));
        end
        for (int j = 0; j < 108; j++) begin
          v1[j] = sh_hi_4[j / 27][2] ? ((j < 44) ? sml_in[j + 64] : 1'b0) : sml_in[j];
        end
        if (!shovf_4[1]) st = st | (sh_hi_4[1][1] & (|v1[31:0]));
        for (int j = 0; j < 108; j++) begin
          v2[j] = sh_hi_4[j / 27][1] ? ((j < 76) ? v1[j + 32] : 1'b0) : v1[j];
        end
        if (!shovf_4[2]) st = st | (sh_hi_4[2][0] & (|v2[15:0]));
        for (int j = 0; j < 108; j++) begin
          logic v_sh;
          v_sh  = sh_hi_4[j / 27][0] ? ((j < 92) ? v2[j + 16] : 1'b0) : v2[j];
          v3[j] = shovf_4[j / 27] ? 1'b0 : v_sh;
        end

        fi_mag65    = p1b_s1_r.pa[64:0];
        fi_mod_lo_s = p1b_s1_r.pa[96:65];
        {fi_rpass, fi_ge64, fi_modz, fi_sgn, fi_nan, fi_inf, fi_zero, fi_snan, fi_inex} = p1b_s1_r.pa[105:97];
        {fi_iw_e, fi_is_e, fi_is_mod, fi_is_rnd, fi_rnd_nx} = p1b_s1_r.mc[4:0];
        fi_neg64    = p1b_s1_r.sp_bits;
        fi_smax     = fi_iw_e ? 64'h7FFF_FFFF_FFFF_FFFF : 64'h0000_0000_7FFF_FFFF;
        fi_smin     = fi_iw_e ? 64'h8000_0000_0000_0000 : 64'hFFFF_FFFF_8000_0000;
        fi_umax     = fi_iw_e ? 64'hFFFF_FFFF_FFFF_FFFF : 64'h0000_0000_FFFF_FFFF;
        fi_res      = '0;

        if (p1b_is_fma_r) begin
          p2a1_next_c.special    = p1b_s1_r.special;
          p2a1_next_c.sp_flags   = p1b_s1_r.sp_flags;
          p2a1_next_c.sign_res   = eff_sub ? (swap_ab ? sml_sign : big_sign) : big_sign;
          p2a1_next_c.t_s        = p1b_ts_r;
          p2a1_next_c.big_op     = p1b_s1_r.special ? {44'd0, p1b_s1_r.sp_bits} : big_op;
          p2a1_next_c.sml_c      = p1b_s1_r.special ? 108'd0 : v3;
          p2a1_next_c.st_c       = st;
          p2a1_next_c.needs_norm = 1'b1;
          p2a1_sh_lo_next_c      = p1b_s1_r.special ? 4'd0 : p1b_sh_lo_r;
          p2a1_swap_next_c       = p1b_s1_r.special ? 1'b0 : swap_ab;
          p2a1_eff_sub_next_c    = p1b_s1_r.special ? 1'b0 : eff_sub;
        end else if (p1b_is_fi_r) begin
          if (fi_is_rnd && !SLIM_VPU_FP64) begin
            if (fi_nan) begin
              p2a1_next_c.special  = 1'b1;
              p2a1_next_c.sp_flags = {fi_snan, 4'b0000};
              p2a1_next_c.big_op   = {44'd0, fpuc_canon_nan(p1b_fmt_r)};
            end else if (fi_zero) begin
              p2a1_next_c.special = 1'b1;
              p2a1_next_c.big_op  = {44'd0, fpuc_zero(fi_sgn, p1b_fmt_r)};
            end else if (fi_inf) begin
              p2a1_next_c.special = 1'b1;
              p2a1_next_c.big_op  = {44'd0, fpuc_inf(fi_sgn, p1b_fmt_r)};
            end else if (fi_rpass) begin
              p2a1_next_c.special = 1'b1;
              p2a1_next_c.big_op  = {44'd0, fpuc_with_sign(p1b_s1_r.sp_bits, fi_sgn, p1b_fmt_r)};
            end else if (fi_mag65[63:0] == 64'd0) begin
              p2a1_next_c.special  = 1'b1;
              p2a1_next_c.sp_flags = {4'b0000, fi_rnd_nx};
              p2a1_next_c.big_op   = {44'd0, fpuc_zero(fi_sgn, p1b_fmt_r)};
            end else begin
              p2a1_next_c.sign_res   = fi_sgn;
              p2a1_next_c.t_s        = 16'sd107;
              p2a1_next_c.big_op     = {44'd0, fi_mag65[63:0]};
              p2a1_next_c.st_c       = 1'b0;
              p2a1_next_c.nx_ovr     = 1'b1;
              p2a1_next_c.nx_val     = fi_rnd_nx;
              p2a1_next_c.needs_norm = 1'b1;
            end
          end else begin
            if (fi_nan) begin
              fi_res.nv   = 1'b1;
              fi_res.bits = fi_is_e ? fi_smax : fi_umax;
            end else if (fi_inf || fi_ge64) begin
              fi_res.nv   = 1'b1;
              fi_res.bits = fi_is_e ? (fi_sgn ? fi_smin : fi_smax)
                                    : (fi_sgn ? 64'd0   : fi_umax);
            end else if (fi_zero) begin
              fi_res.bits = 64'd0;
            end else if (!fi_is_e) begin
              if (fi_sgn) begin
                if (fi_mag65 != 65'd0) fi_res.nv = 1'b1;
                fi_res.bits = 64'd0;
              end else if (fi_iw_e) begin
                if (fi_mag65[64]) begin fi_res.nv = 1'b1; fi_res.bits = fi_umax; end
                else begin fi_res.bits = fi_mag65[63:0]; fi_res.nx = fi_inex; end
              end else begin
                if (fi_mag65[64:32] != 33'd0) begin fi_res.nv = 1'b1; fi_res.bits = fi_umax; end
                else begin fi_res.bits = {32'd0, fi_mag65[31:0]}; fi_res.nx = fi_inex; end
              end
            end else begin
              if (fi_sgn) begin
                if (fi_iw_e ? (fi_mag65[64] || (fi_mag65[63] && (fi_mag65[62:0] != 63'd0)))
                            : ((fi_mag65[64:32] != 33'd0) || (fi_mag65[31] && (fi_mag65[30:0] != 31'd0)))) begin
                  fi_res.nv   = 1'b1;
                  fi_res.bits = fi_smin;
                end else begin
                  fi_res.bits = fi_iw_e ? fi_neg64 : {{32{fi_neg64[31]}}, fi_neg64[31:0]};
                  fi_res.nx   = fi_inex;
                end
              end else begin
                if (fi_iw_e ? (fi_mag65[64:63] != 2'd0)
                            : (fi_mag65[64:31] != 34'd0)) begin
                  fi_res.nv   = 1'b1;
                  fi_res.bits = fi_smax;
                end else begin
                  fi_res.bits = fi_iw_e ? fi_mag65[63:0] : {32'd0, fi_mag65[31:0]};
                  fi_res.nx   = fi_inex;
                end
              end
            end
            if (fi_is_mod && !SLIM_VPU_FP64 && !MutCvtmodSaturate) begin
              fi_res.bits = fi_modz ? 64'd0 : {{32{fi_mod_lo_s[31]}}, fi_mod_lo_s};
            end
            p2a1_next_c.special  = 1'b1;
            p2a1_next_c.big_op   = {44'd0, fi_res.bits};
            p2a1_next_c.sp_flags = {fi_res.nv, 3'b000, fi_res.nx};
          end
        end else begin
          p2a1_next_c.special    = p1b_s1_r.special;
          p2a1_next_c.sp_flags   = p1b_s1_r.sp_flags;
          p2a1_next_c.sign_res   = p1b_s1_r.p_sign;
          p2a1_next_c.t_s        = {p1b_s1_r.e_p_base[14], p1b_s1_r.e_p_base};
          p2a1_next_c.big_op     = p1b_s1_r.special ? {44'd0, p1b_s1_r.sp_bits} : {44'd0, p1b_s1_r.pa[63:0]};
          p2a1_next_c.st_c       = p1b_s1_r.pa[64];
          p2a1_next_c.nx_ovr     = p1b_s1_r.pa[65];
          p2a1_next_c.nx_val     = p1b_s1_r.pa[66];
          p2a1_next_c.needs_norm = p1b_s1_r.pa[67];
        end
      end

      // ---------------- Stage p2a2: 4-Slice Fine Align Right-Shift + Swap + Pre-Invert
      fma_s2a_t p2a2_next_c;
      always_comb begin : p2a2_fine_align
        logic [107:0] v1, v2, v3, v4;
        logic [3:0]   sh4 [4];
        logic [3:0]   sw4, es4;
        logic         st, sub_b_v;

        sh4[0] =  p2a1_sh_lo_0_r;
        sh4[1] = ~p2a1_sh_lo_1n_r;
        sh4[2] =  p2a1_sh_lo_2_r;
        sh4[3] = ~p2a1_sh_lo_3n_r;
        sw4    = {~p2a1_swap_3n_r, p2a1_swap_2_r, ~p2a1_swap_1n_r, p2a1_swap_0_r};
        es4    = {~p2a1_esub_3n_r, p2a1_esub_2_r, ~p2a1_esub_1n_r, p2a1_esub_0_r};

        p2a2_next_c            = '0;
        p2a2_next_c.special    = p2a1_r.special;
        p2a2_next_c.sp_flags   = p2a1_r.sp_flags;
        p2a2_next_c.sign_res   = p2a1_r.sign_res;
        p2a2_next_c.t_s        = p2a1_r.t_s;
        p2a2_next_c.nx_ovr     = p2a1_r.nx_ovr;
        p2a2_next_c.nx_val     = p2a1_r.nx_val;
        p2a2_next_c.needs_norm = p2a1_r.needs_norm;

        st = p2a1_r.st_c;
        st = st | (sh4[0][3] & (|p2a1_r.sml_c[7:0]));
        for (int j = 0; j < 108; j++) begin
          v1[j] = sh4[j / 27][3] ? ((j < 100) ? p2a1_r.sml_c[j + 8] : 1'b0) : p2a1_r.sml_c[j];
        end
        st = st | (sh4[1][2] & (|v1[3:0]));
        for (int j = 0; j < 108; j++) begin
          v2[j] = sh4[j / 27][2] ? ((j < 104) ? v1[j + 4] : 1'b0) : v1[j];
        end
        st = st | (sh4[2][1] & (|v2[1:0]));
        for (int j = 0; j < 108; j++) begin
          v3[j] = sh4[j / 27][1] ? ((j < 106) ? v2[j + 2] : 1'b0) : v2[j];
        end
        st = st | (sh4[3][0] & v3[0]);
        for (int j = 0; j < 108; j++) begin
          v4[j] = sh4[j / 27][0] ? ((j < 107) ? v3[j + 1] : 1'b0) : v3[j];
        end

        for (int j = 0; j < 108; j++) begin
          logic b_raw_j;
          p2a2_next_c.op_a[j]     = sw4[j / 27] ? v4[j] : p2a1_r.big_op[j];
          b_raw_j                 = sw4[j / 27] ? p2a1_r.big_op[j] : v4[j];
          p2a2_next_c.op_b_eff[j] = es4[j / 27] ? ~b_raw_j : b_raw_j;
        end
        sub_b_v             = sw4[0] ? 1'b0 : st;
        p2a2_next_c.add_cin = es4[0] ? ~sub_b_v : 1'b0;
        p2a2_next_c.eff_sub = es4[0];
        p2a2_next_c.sticky  = es4[0] ? sub_b_v : st;
      end

      // ---------------- Stage p2b: Pure FF-to-FF 109-bit (13x8+4) Carry-Select KS Adder + Exact Zero
      logic [108:0] p2b_sum_raw_c;
      fma_s2_slim_t p2b_s2_next_c;
      assign p2b_sum_raw_c = fpu_add109_csel(p2a2_r.op_a, p2a2_r.op_b_eff, p2a2_r.add_cin);

      always_comb begin : p2b_deep_add
        logic [108:0] fma_sum_v;
        p2b_s2_next_c          = '0;
        p2b_s2_next_c.special  = p2a2_r.special;
        p2b_s2_next_c.sp_flags = p2a2_r.sp_flags;
        p2b_s2_next_c.sign_res = p2a2_r.sign_res;
        p2b_s2_next_c.t_s      = p2a2_r.t_s;
        p2b_s2_next_c.sticky   = p2a2_r.sticky;
        p2b_s2_next_c.nx_ovr   = p2a2_r.nx_ovr;
        p2b_s2_next_c.nx_val   = p2a2_r.nx_val;
        fma_sum_v              = {p2a2_r.eff_sub ? 1'b0 : p2b_sum_raw_c[108],
                                  p2b_sum_raw_c[107:0]};
        if (p2a2_is_fma_r && !p2a2_r.special) begin
          p2b_s2_next_c.sum        = fma_sum_v;
          p2b_s2_next_c.exact_zero = (fma_sum_v == 109'd0) && !p2a2_r.sticky;
        end else begin
          p2b_s2_next_c.sum        = {45'd0, p2a2_r.op_a[63:0]};
          p2b_s2_next_c.exact_zero = 1'b0;
        end
      end

      // ---------------- Stage p3a: Coarse 109-bit LZC (8x16b chunks) + 16b Left-Shift
      //                  + Pre-computed Format-Biased Exponent Deltas (removes 16b sub from p3b!)
      logic [127:0]       p3a_v_next_c;
      logic signed [15:0] p3a_d_emin_base_next_c, p3a_sh_tiny_base_next_c;
      logic [5:0]         p3a_norm_sh_gr_next_c;
      always_comb begin : p3a_coarse_norm
        logic [127:0]       v128, v_sh;
        logic [7:1]         nz16;
        logic [2:0]         lzc_hi;
        logic signed [15:0] emin_s, tiny_const_s, t_eff_s, d_emin_0_s, sh_tiny_0_s;
        logic [5:0]         norm_sh_gr;
        v128 = {p2b_s2_r.sum, 19'd0};
        for (int k = 1; k < 8; k++) begin
          nz16[k] = |v128[k*16 +: 16];
        end
        if      (nz16[7]) lzc_hi = 3'd0;
        else if (nz16[6]) lzc_hi = 3'd1;
        else if (nz16[5]) lzc_hi = 3'd2;
        else if (nz16[4]) lzc_hi = 3'd3;
        else if (nz16[3]) lzc_hi = 3'd4;
        else if (nz16[2]) lzc_hi = 3'd5;
        else if (nz16[1]) lzc_hi = 3'd6;
        else              lzc_hi = 3'd7;

        unique case (lzc_hi)
          3'd0: v_sh = v128;
          3'd1: v_sh = {v128[111:0], 16'd0};
          3'd2: v_sh = {v128[95:0],  32'd0};
          3'd3: v_sh = {v128[79:0],  48'd0};
          3'd4: v_sh = {v128[63:0],  64'd0};
          3'd5: v_sh = {v128[47:0],  80'd0};
          3'd6: v_sh = {v128[31:0],  96'd0};
          3'd7: v_sh = {v128[15:0], 112'd0};
        endcase

        if (SLIM_VPU_FP64) begin
          if (p2b_fmt_r == FPU_FMT_S) begin
            emin_s = -16'sd126; norm_sh_gr = 6'd30; tiny_const_s = -16'sd96;
          end else begin
            emin_s = -16'sd1022; norm_sh_gr = 6'd1; tiny_const_s = -16'sd1021;
          end
        end else begin
          unique case (p2b_fmt_r)
            FPU_FMT_D: begin emin_s = -16'sd1022; norm_sh_gr = 6'd1;  tiny_const_s = -16'sd1021; end
            FPU_FMT_S: begin emin_s = -16'sd126;  norm_sh_gr = 6'd30; tiny_const_s = -16'sd96;   end
            FPU_FMT_H: begin emin_s = -16'sd14;   norm_sh_gr = 6'd43; tiny_const_s =  16'sd29;   end
            default:   begin emin_s = -16'sd126;  norm_sh_gr = 6'd46; tiny_const_s = -16'sd80;   end
          endcase
        end

        t_eff_s     = (p2b_is_fma_r && !p2b_s2_r.special) ? (p2b_s2_r.t_s + 16'sd1) : p2b_s2_r.t_s;
        d_emin_0_s  = t_eff_s - emin_s;
        sh_tiny_0_s = tiny_const_s - t_eff_s;
        p3a_norm_sh_gr_next_c = norm_sh_gr;

        if (p2b_is_fma_r && !p2b_s2_r.special) begin
          p3a_v_next_c            = v_sh;
          // Subtract/add 16*lzc_hi on bits [15:4] only (zero carry from [3:0] -> fast 12b op!)
          p3a_d_emin_base_next_c  = {d_emin_0_s[15:4]  - {9'd0, lzc_hi}, d_emin_0_s[3:0]};
          p3a_sh_tiny_base_next_c = {sh_tiny_0_s[15:4] + {9'd0, lzc_hi}, sh_tiny_0_s[3:0]};
        end else begin
          p3a_v_next_c            = {64'd0, p2b_s2_r.sum[63:0]};
          p3a_d_emin_base_next_c  = d_emin_0_s;
          p3a_sh_tiny_base_next_c = sh_tiny_0_s;
        end
      end

      // ---------------- Registered DIV/SQRT Prep, Pre-Registered Raw Subtractor & Deferred DS_FIN
      fp_ds_prep_t deep_ds_prep_c;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [59:0] deep_ds_aux3_c;
      /* verilator lint_on UNUSEDSIGNAL */
      assign deep_ds_prep_c = ds_is_sqrt_r ? fp_sqrt_prep_u(ds_ua_r, ds_fmt_r)
                                           : fp_div_prep_u(ds_ua_r, ds_ub_r, ds_fmt_r);
      // Direct 3*divisor from registered ds_ub_r.mant (decouples ds_c3_r from ds_is_sqrt_r & prep mux!)
      assign deep_ds_aux3_c = FAST_DIV_SQRT ? fpu_add60_csel({6'd0, ds_ub_r.mant, 1'b0},
                                                             {7'd0, ds_ub_r.mant})
                                            : 60'd0;

      logic [59:0] ds_prep_rem_in_c, ds_prep_c1_c, ds_prep_c2_c, ds_prep_c3_c;
      logic [53:0] ds_prep_aux_c;
      always_comb begin : ds_prep_init_mux
        if (ds_is_sqrt_r) begin
          ds_prep_rem_in_c = fast_div_eff_c ? {deep_ds_prep_c.rem_init[55:0], deep_ds_prep_c.aux_init[53:50]}
                                            : {deep_ds_prep_c.rem_init[57:0], deep_ds_prep_c.aux_init[53:52]};
          ds_prep_c1_c     = 60'd1;
          ds_prep_c2_c     = 60'd4;
          ds_prep_c3_c     = 60'd9;
          ds_prep_aux_c    = fast_div_eff_c ? {deep_ds_prep_c.aux_init[49:0], 4'b0000}
                                            : {deep_ds_prep_c.aux_init[51:0], 2'b00};
        end else begin
          ds_prep_rem_in_c = fast_div_eff_c ? {5'd0, deep_ds_prep_c.rem_init[52:0], 2'b00}
                                            : {6'd0, deep_ds_prep_c.rem_init[52:0], 1'b0};
          ds_prep_c1_c     = {7'd0, ds_ub_r.mant};
          ds_prep_c2_c     = {6'd0, ds_ub_r.mant, 1'b0};
          ds_prep_c3_c     = FAST_DIV_SQRT ? {5'd0, deep_ds_aux3_c[54:0]} : 60'd0;
          ds_prep_aux_c    = {1'b0, ds_ub_r.mant};
        end
      end

      logic [57:0] deep_ds_rem_n_c;
      logic [59:0] deep_ds_rem_in_n_c, deep_ds_c1_n_c, deep_ds_c2_n_c, deep_ds_c3_n_c;
      logic [56:0] deep_ds_quot_n_c;
      logic [53:0] deep_ds_aux_n_c;
      logic        deep_ds_tail_nz_n_c;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [58:0] deep_ds_q3_n_c, deep_ds_q3p2_n_c;
      /* verilator lint_on UNUSEDSIGNAL */
      logic        ds_next_step2x_c;
      assign ds_next_step2x_c = fast_div_eff_c && (iter_r < 7'd27);

      if (FAST_DIV_SQRT) begin : g_deep_ds_r4
        always_comb begin : deep_ds_step_r4
          /* verilator lint_off UNUSEDSIGNAL */
          logic [60:0] s1, s2, s3;
          /* verilator lint_on UNUSEDSIGNAL */
          logic        ge3, ge2, ge1;
          logic [1:0]  q2;
          logic [54:0] q3p1_cur;
          logic [56:0] q3p1_nxt;

          // Zero input mux before subtractors: ds_rem_in_r / ds_c1_r / ds_c2_r / ds_c3_r launch direct from FFs!
          s1 = fpu_sub60_raw(ds_rem_in_r, ds_c1_r);
          s2 = fpu_sub60_raw(ds_rem_in_r, ds_c2_r);
          s3 = fpu_sub60_raw(ds_rem_in_r, ds_c3_r);

          ge3 = ds_step2x_r & s3[60];
          ge2 = ds_step2x_r & s2[60];
          ge1 = s1[60];

          if      (ge3) deep_ds_rem_n_c = s3[57:0];
          else if (ge2) deep_ds_rem_n_c = s2[57:0];
          else if (ge1) deep_ds_rem_n_c = s1[57:0];
          else          deep_ds_rem_n_c = ds_rem_in_r[57:0];

          // Monotonicity identity (c3 > c2 > c1 => ge3 -> ge2 -> ge1) splits fanout across ge3/ge2/ge1!
          q2       = {ge2, ge2 ? ge3 : ge1};
          q3p1_cur = ds_c3_r[57:3];

          deep_ds_q3_n_c      = 59'd0;
          deep_ds_q3p2_n_c    = 59'd0;
          deep_ds_q3_n_c[56:2]   = ge3 ? ds_q3p2_r[54:0] : (ge2 ? q3p1_cur : ds_q3_r[54:0]);
          deep_ds_q3_n_c[1:0]    = ge3 ? 2'b01 : (ge2 ? 2'b10 : (ge1 ? 2'b11 : 2'b00));
          q3p1_nxt[56:2]         = ge3 ? ds_q3p2_r[54:0] : (ge1 ? q3p1_cur : ds_q3_r[54:0]);
          q3p1_nxt[1:0]          = ge3 ? 2'b10 : (ge2 ? 2'b11 : (ge1 ? 2'b00 : 2'b01));
          deep_ds_q3p2_n_c[56:2] = ge2 ? ds_q3p2_r[54:0] : (ge1 ? q3p1_cur : ds_q3_r[54:0]);
          deep_ds_q3p2_n_c[1:0]  = ge2 ? {ge3, ge3} : (ge1 ? 2'b01 : 2'b10);

          if (ds_step2x_r) begin
            deep_ds_quot_n_c    = {ds_quot_r[54:0], q2};
            deep_ds_tail_nz_n_c = ds_tail_nz_r;
          end else begin
            deep_ds_quot_n_c    = ds_shift_q0_c ? {ds_quot_r[55:0], ge1} : ds_quot_r;
            deep_ds_tail_nz_n_c = ds_tail_nz_r | ((!ds_is_sqrt_r && !ds_shift_q0_c) ? ge1 : 1'b0);
          end

          // Use 4 unmergeable ds_is_sqrt copies (fanout <= 75 each!):
          //   ds_is_sqrt_n_r  -> rem_in & aux
          //   ds_is_sqrt_c12_r -> c1 & c2
          //   ds_is_sqrt_c3_n_r -> c3
          if (!ds_is_sqrt_n_r) begin
            deep_ds_rem_in_n_c = ds_next_step2x_c ? {deep_ds_rem_n_c[55:0], ds_aux_r[53:50]}
                                                  : {deep_ds_rem_n_c[57:0], ds_aux_r[53:52]};
            deep_ds_aux_n_c    = ds_next_step2x_c ? {ds_aux_r[49:0], 4'b0000}
                                                  : {ds_aux_r[51:0], 2'b00};
          end else begin
            deep_ds_rem_in_n_c = ds_next_step2x_c ? {5'd0, deep_ds_rem_n_c[52:0], 2'b00}
                                                  : {6'd0, deep_ds_rem_n_c[52:0], 1'b0};
            deep_ds_aux_n_c    = ds_aux_r;
          end

          if (ds_is_sqrt_c12_r) begin
            deep_ds_c1_n_c = ds_next_step2x_c ? {deep_ds_quot_n_c[56:0], 3'b001}
                                              : {1'b0, deep_ds_quot_n_c[56:0], 2'b01};
            deep_ds_c2_n_c = {deep_ds_quot_n_c[55:0], 4'b0100};
          end else begin
            deep_ds_c1_n_c = ds_c1_r;
            deep_ds_c2_n_c = ds_c2_r;
          end

          deep_ds_c3_n_c = (!ds_is_sqrt_c3_n_r) ? {q3p1_nxt[56:0], 3'b001} : ds_c3_r;
        end
      end else begin : g_deep_ds_r2
        always_comb begin : deep_ds_step_r2
          /* verilator lint_off UNUSEDSIGNAL */
          logic [60:0] s1;
          /* verilator lint_on UNUSEDSIGNAL */
          s1                  = fpu_sub60_raw(ds_rem_in_r, ds_c1_r);
          deep_ds_rem_n_c     = s1[60] ? s1[57:0] : ds_rem_in_r[57:0];
          deep_ds_quot_n_c    = ds_shift_q0_c ? {ds_quot_r[55:0], s1[60]} : ds_quot_r;
          deep_ds_tail_nz_n_c = ds_tail_nz_r | ((!ds_is_sqrt_r && !ds_shift_q0_c) ? s1[60] : 1'b0);
          deep_ds_rem_in_n_c  = (!ds_is_sqrt_n_r) ? {deep_ds_rem_n_c[57:0], ds_aux_r[53:52]}
                                                  : {6'd0, deep_ds_rem_n_c[52:0], 1'b0};
          deep_ds_c1_n_c      = ds_is_sqrt_c12_r ? {1'b0, deep_ds_quot_n_c[56:0], 2'b01} : ds_c1_r;
          deep_ds_c2_n_c      = 60'd0;
          deep_ds_c3_n_c      = 60'd0;
          deep_ds_aux_n_c     = (!ds_is_sqrt_c3_n_r) ? {ds_aux_r[51:0], 2'b00} : ds_aux_r;
          deep_ds_q3_n_c      = 59'd0;
          deep_ds_q3p2_n_c    = 59'd0;
        end
      end

      // Capture DS_FIN result + raw 58b remainder + pre-biased exponent deltas
      logic [55:0]        ds_fin_sig_next_c;
      logic signed [15:0] ds_fin_d_emin_next_c, ds_fin_sh_tiny_next_c;
      logic [5:0]         ds_fin_norm_sh_gr_next_c;
      logic               ds_fin_sticky_next_c, ds_fin_sign_next_c;
      always_comb begin : ds_fin_capture_comb
        logic [56:0]        q57;
        logic               div_st, sqrt_st;
        logic signed [15:0] ds_exp_v, emin_s, tiny_const_s;
        logic [5:0]         norm_sh_gr;
        q57     = {ds_qlead_r, deep_ds_quot_n_c[55:0]};
        sqrt_st = deep_ds_quot_n_c[0];
        div_st  = (ds_qlead_r ? q57[0] : 1'b0) | deep_ds_tail_nz_n_c;
        if (!ds_is_sqrt_c3_n_r) begin
          ds_fin_sign_next_c   = 1'b0;
          ds_exp_v             = fp_sext14(ds_exp_r);
          ds_fin_sig_next_c    = deep_ds_quot_n_c[56:1];
          ds_fin_sticky_next_c = sqrt_st;
        end else begin
          ds_fin_sign_next_c   = ds_sign_r;
          ds_exp_v             = fp_sext14(ds_exp_r) + (ds_qlead_r ? 16'sd0 : -16'sd1);
          ds_fin_sig_next_c    = ds_qlead_r ? q57[56:1] : q57[55:0];
          ds_fin_sticky_next_c = MutDivDropSticky ? 1'b0 : div_st;
        end
        if (SLIM_VPU_FP64) begin
          if (ds_fmt_fin_r == FPU_FMT_S) begin
            emin_s = -16'sd126; norm_sh_gr = 6'd30; tiny_const_s = -16'sd96;
          end else begin
            emin_s = -16'sd1022; norm_sh_gr = 6'd1; tiny_const_s = -16'sd1021;
          end
        end else begin
          unique case (ds_fmt_fin_r)
            FPU_FMT_D: begin emin_s = -16'sd1022; norm_sh_gr = 6'd1;  tiny_const_s = -16'sd1021; end
            FPU_FMT_S: begin emin_s = -16'sd126;  norm_sh_gr = 6'd30; tiny_const_s = -16'sd96;   end
            FPU_FMT_H: begin emin_s = -16'sd14;   norm_sh_gr = 6'd43; tiny_const_s =  16'sd29;   end
            default:   begin emin_s = -16'sd126;  norm_sh_gr = 6'd46; tiny_const_s = -16'sd80;   end
          endcase
        end
        ds_fin_d_emin_next_c     = ds_exp_v - emin_s;
        ds_fin_sh_tiny_next_c    = tiny_const_s - ds_exp_v;
        ds_fin_norm_sh_gr_next_c = norm_sh_gr;
      end

      // ---------------- Stage p3b: Direct Parallel 16-bit LZC + Pre-Biased 4b Exp-Adjust + 4-stage Shift
      logic [55:0]        p3b_sig_next_c;
      logic               p3b_sticky_next_c, p3b_is_tiny_next_c;
      logic [5:0]         p3b_sh_gr_next_c;
      logic signed [15:0] p3b_exp_base_next_c;

      always_comb begin : p3b_fine_norm_and_sh_pre
        /* verilator lint_off UNUSEDSIGNAL */
        logic [127:0]       v8, v4, v2, v1;
        logic signed [15:0] d_emin_p3a_s, sh_tiny_p3a_s, d_emin_s, sh_tiny_s;
        logic [3:0]         top4;
        /* verilator lint_on UNUSEDSIGNAL */
        logic [15:0]        top16;
        logic [7:0]         top8;
        logic [3:0]         lzc_lo;
        logic               hi8, hi4, hi2, hi1;
        logic [55:0]        sig_raw;
        logic               st_raw, ds_rem_nz, sh_ovf_v;
        logic [5:0]         norm_sh_gr;

        // Direct 16-bit LZC (depends ONLY on p3a_v_r[127:112] -> ready in ~0.22ns!)
        top16  = p3a_v_r[127:112];
        hi8    = |top16[15:8];
        top8   = hi8 ? top16[15:8] : top16[7:0];
        hi4    = |top8[7:4];
        top4   = hi4 ? top8[7:4]   : top8[3:0];
        hi2    = |top4[3:2];
        hi1    = hi2 ? top4[3]     : top4[1];
        lzc_lo = {!hi8, !hi4, !hi2, !hi1};

        // 128-bit fine shift in parallel with exponent math
        v8 = lzc_lo[3] ? {p3a_v_r[119:0], 8'd0} : p3a_v_r;
        v4 = lzc_lo[2] ? {v8[123:0],      4'd0} : v8;
        v2 = lzc_lo[1] ? {v4[125:0],      2'd0} : v4;
        v1 = lzc_lo[0] ? {v2[126:0],      1'd0} : v2;

        ds_rem_nz = !ds_is_sqrt_n_r
                    ? (MutSqrtDropRem ? 1'b0 : (|ds_fin_rem_r))
                    : (MutDivDropSticky ? 1'b0 : (|ds_fin_rem_r));

        if (ds_sel_p3b_sig_c) begin
          sig_raw = ds_fin_sig_r;
          st_raw  = ds_fin_sticky_r | ds_rem_nz;
        end else if (p3a_is_fma_r) begin
          sig_raw = v1[127:72];
          st_raw  = p3a_sticky_r | (|v1[71:19]);
        end else begin
          sig_raw = p3a_v_r[55:0];
          st_raw  = p3a_sticky_r;
        end

        // Pre-biased deltas eliminate ds_fmt_r + emin_s decode + 16b base sub from p3b!
        d_emin_p3a_s  = p3a_is_fma_r ? (p3a_d_emin_base_r  - $signed({12'd0, lzc_lo})) : p3a_d_emin_base_r;
        sh_tiny_p3a_s = p3a_is_fma_r ? (p3a_sh_tiny_base_r + $signed({12'd0, lzc_lo})) : p3a_sh_tiny_base_r;

        d_emin_s      = ds_sel_p3b_exp_c ? ds_fin_d_emin_r     : d_emin_p3a_s;
        sh_tiny_s     = ds_sel_p3b_exp_c ? ds_fin_sh_tiny_r    : sh_tiny_p3a_s;
        norm_sh_gr    = ds_sel_p3b_exp_c ? ds_fin_norm_sh_gr_r : p3a_norm_sh_gr_r;

        p3b_is_tiny_next_c  = d_emin_s[15];
        sh_ovf_v            = d_emin_s[15] && (!sh_tiny_s[15]) && ((|sh_tiny_s[14:6]) || (sh_tiny_s[5:3] == 3'b111));
        p3b_sig_next_c      = sh_ovf_v ? 56'd0 : sig_raw;
        p3b_sticky_next_c   = st_raw | (sh_ovf_v & (|sig_raw));
        p3b_sh_gr_next_c    = sh_ovf_v ? 6'd0 : (d_emin_s[15] ? sh_tiny_s[5:0] : norm_sh_gr);
        p3b_exp_base_next_c = d_emin_s[15] ? 16'sd0 : d_emin_s;
      end

      // ---------------- Stage p3c: 4-Slice 56b Denorm Shift + Exp+1/+2 + All-1 Carry Precompute
      logic [53:0]        p3c_q_next_c;
      logic               p3c_g_next_c, p3c_rb_next_c, p3c_sb_next_c;
      logic signed [15:0] p3c_exp_p1_next_c, p3c_exp_p2_next_c;
      logic               p3c_ovf_p1_next_c, p3c_ovf_p2_next_c;
      logic               p3c_q_hi_next_c, p3c_q_hid_next_c, p3c_all1_q_next_c, p3c_all1_m_next_c;

      always_comb begin : p3c_denorm_shift
        logic [55:0]        s1, s2, s3, s4, s5, s6;
        logic [5:0]         sh4 [4];
        logic               st;
        logic signed [15:0] max_s;

        sh4[0] =  p3b_sh_gr0_r;
        sh4[1] = ~p3b_sh_gr1_n_r;
        sh4[2] =  p3b_sh_gr2_r;
        sh4[3] = ~p3b_sh_gr3_n_r;

        st = p3b_sticky_r;
        st = st | (sh4[0][5] & (|p3b_sig_r[31:0]));
        for (int j = 0; j < 56; j++) begin
          s1[j] = sh4[j / 14][5] ? ((j < 24) ? p3b_sig_r[j + 32] : 1'b0) : p3b_sig_r[j];
        end
        st = st | (sh4[1][4] & (|s1[15:0]));
        for (int j = 0; j < 56; j++) begin
          s2[j] = sh4[j / 14][4] ? ((j < 40) ? s1[j + 16] : 1'b0) : s1[j];
        end
        st = st | (sh4[2][3] & (|s2[7:0]));
        for (int j = 0; j < 56; j++) begin
          s3[j] = sh4[j / 14][3] ? ((j < 48) ? s2[j + 8] : 1'b0) : s2[j];
        end
        st = st | (sh4[3][2] & (|s3[3:0]));
        for (int j = 0; j < 56; j++) begin
          s4[j] = sh4[j / 14][2] ? ((j < 52) ? s3[j + 4] : 1'b0) : s3[j];
        end
        st = st | (sh4[0][1] & (|s4[1:0]));
        for (int j = 0; j < 56; j++) begin
          s5[j] = sh4[j / 14][1] ? ((j < 54) ? s4[j + 2] : 1'b0) : s4[j];
        end
        st = st | (sh4[1][0] & s5[0]);
        for (int j = 0; j < 56; j++) begin
          s6[j] = sh4[j / 14][0] ? ((j < 55) ? s5[j + 1] : 1'b0) : s5[j];
        end

        p3c_q_next_c  = s6[55:2];
        p3c_g_next_c  = s6[1];
        p3c_rb_next_c = s6[0];
        p3c_sb_next_c = st;

        if (SLIM_VPU_FP64) begin
          if (p3b_fmt_r == FPU_FMT_S) begin
            max_s             = 16'sd255;
            p3c_q_hi_next_c   = p3c_q_next_c[24];
            p3c_q_hid_next_c  = p3c_q_next_c[23];
            p3c_all1_q_next_c = &p3c_q_next_c[23:0];
            p3c_all1_m_next_c = &p3c_q_next_c[22:0];
          end else begin
            max_s             = 16'sd2047;
            p3c_q_hi_next_c   = p3c_q_next_c[53];
            p3c_q_hid_next_c  = p3c_q_next_c[52];
            p3c_all1_q_next_c = &p3c_q_next_c[52:0];
            p3c_all1_m_next_c = &p3c_q_next_c[51:0];
          end
        end else begin
          unique case (p3b_fmt_r)
            FPU_FMT_D: begin
              max_s             = 16'sd2047;
              p3c_q_hi_next_c   = p3c_q_next_c[53];
              p3c_q_hid_next_c  = p3c_q_next_c[52];
              p3c_all1_q_next_c = &p3c_q_next_c[52:0];
              p3c_all1_m_next_c = &p3c_q_next_c[51:0];
            end
            FPU_FMT_S: begin
              max_s             = 16'sd255;
              p3c_q_hi_next_c   = p3c_q_next_c[24];
              p3c_q_hid_next_c  = p3c_q_next_c[23];
              p3c_all1_q_next_c = &p3c_q_next_c[23:0];
              p3c_all1_m_next_c = &p3c_q_next_c[22:0];
            end
            FPU_FMT_H: begin
              max_s             = 16'sd31;
              p3c_q_hi_next_c   = p3c_q_next_c[11];
              p3c_q_hid_next_c  = p3c_q_next_c[10];
              p3c_all1_q_next_c = &p3c_q_next_c[10:0];
              p3c_all1_m_next_c = &p3c_q_next_c[9:0];
            end
            default: begin
              max_s             = 16'sd255;
              p3c_q_hi_next_c   = p3c_q_next_c[8];
              p3c_q_hid_next_c  = p3c_q_next_c[7];
              p3c_all1_q_next_c = &p3c_q_next_c[7:0];
              p3c_all1_m_next_c = &p3c_q_next_c[6:0];
            end
          endcase
        end
        p3c_exp_p1_next_c = p3b_exp_base_r + 16'sd1;
        p3c_exp_p2_next_c = p3b_exp_base_r + 16'sd2;
        p3c_ovf_p1_next_c = (p3c_exp_p1_next_c >= max_s);
        p3c_ovf_p2_next_c = (p3c_exp_p2_next_c >= max_s);
      end

      // ---------------- Stage res: 7-Block Carry-Select 54b Inc + 2-Gate Carry/Hidden Pack!
      always_comb begin : res_deep_round_pack
        /* verilator lint_off UNUSEDSIGNAL */
        logic signed [15:0] exp_field_s;
        logic [54:0]        sum55;
        /* verilator lint_on UNUSEDSIGNAL */
        logic               inexact, inc, carry, hidden, is_ovf;
        logic [2:0]         rm_eff;

        rnd_deep_out_c = '0;
        rm_eff  = (MutCvtHAlwaysRne && (p3c_fmt_r == FPU_FMT_H)) ? mosaic_pkg::FP_RM_RNE : p3c_rm_r;
        inexact = p3c_g_r | p3c_rb_r | p3c_sb_r;
        unique case (rm_eff)
          mosaic_pkg::FP_RM_RNE: inc = MutTieAway ? p3c_g_r : (p3c_g_r & (p3c_rb_r | p3c_sb_r | p3c_q_r[0]));
          mosaic_pkg::FP_RM_RTZ: inc = 1'b0;
          mosaic_pkg::FP_RM_RDN: inc = (p3c_sign_r == 1'b1) & inexact;
          mosaic_pkg::FP_RM_RUP: inc = (p3c_sign_r == 1'b0) & inexact;
          mosaic_pkg::FP_RM_RMM: inc = p3c_g_r;
          default:               inc = MutTieAway ? p3c_g_r : (p3c_g_r & (p3c_rb_r | p3c_sb_r | p3c_q_r[0]));
        endcase

        sum55  = fpu_inc54_csel(p3c_q_r, inc);
        carry  = p3c_q_hi_r  | (inc & p3c_all1_q_r);
        hidden = p3c_q_hid_r | (inc & p3c_all1_m_r);

        if (carry) begin
          exp_field_s = p3c_exp_p2_r;
          is_ovf      = p3c_ovf_p2_r;
        end else if (hidden) begin
          exp_field_s = p3c_exp_p1_r;
          is_ovf      = p3c_ovf_p1_r;
        end else begin
          exp_field_s = 16'sd0;
          is_ovf      = 1'b0;
        end

        if (is_ovf) begin
          rnd_deep_out_c.of = 1'b1;
          rnd_deep_out_c.nx = 1'b1;
          rnd_deep_out_c.uf = 1'b0;
          if ((rm_eff == mosaic_pkg::FP_RM_RTZ) ||
              ((rm_eff == mosaic_pkg::FP_RM_RUP) && (p3c_sign_r == 1'b1)) ||
              ((rm_eff == mosaic_pkg::FP_RM_RDN) && (p3c_sign_r == 1'b0))) begin
            rnd_deep_out_c.bits = fpuc_max(p3c_sign_r, p3c_fmt_r);
          end else begin
            rnd_deep_out_c.bits = fpuc_inf(p3c_sign_r, p3c_fmt_r);
          end
        end else begin
          rnd_deep_out_c.of = 1'b0;
          rnd_deep_out_c.nx = MutDropNx ? 1'b0 : inexact;
          rnd_deep_out_c.uf = (MutTininessBefore ? p3c_is_tiny_r : (!carry && !hidden)) & inexact;
          if (MutFlushSub && !carry && !hidden && inexact) begin
            rnd_deep_out_c.bits = fpuc_zero(p3c_sign_r, p3c_fmt_r);
          end else if (SLIM_VPU_FP64) begin
            if (p3c_fmt_r == FPU_FMT_S) begin
              rnd_deep_out_c.bits = {32'd0, p3c_sign_r, exp_field_s[7:0], sum55[22:0]};
            end else begin
              rnd_deep_out_c.bits = {p3c_sign_r, exp_field_s[10:0], sum55[51:0]};
            end
          end else begin
            unique case (p3c_fmt_r)
              FPU_FMT_D: rnd_deep_out_c.bits = {p3c_sign_r, exp_field_s[10:0], sum55[51:0]};
              FPU_FMT_S: rnd_deep_out_c.bits = {32'd0, p3c_sign_r, exp_field_s[7:0], sum55[22:0]};
              FPU_FMT_H: rnd_deep_out_c.bits = {48'd0, p3c_sign_r, exp_field_s[4:0], sum55[9:0]};
              default:   rnd_deep_out_c.bits = {48'd0, p3c_sign_r, exp_field_s[7:0], sum55[6:0]};
            endcase
          end
        end
      end

      // Bind s3_result_mux inputs to p3c_*_r FFs
      assign rnd_in_sign_c       = p3c_sign_r;
      assign rnd_in_exp_c        = 14'sd0;
      assign rnd_in_sig_c        = 56'd0;
      assign rnd_in_sticky_c     = 1'b0;
      assign rnd_in_fc_c         = p3c_fmt_r;
      assign rnd_in_rm_c         = p3c_rm_r;
      assign rnd_in_special_c    = p3c_special_r;
      assign rnd_in_sp_bits_c    = p3c_sp_bits_r;
      assign rnd_in_sp_flags_c   = p3c_sp_flags_r;
      assign rnd_in_exact_zero_c = p3c_exact_zero_r;
      assign rnd_in_nx_ovr_c     = p3c_nx_ovr_r;
      assign rnd_in_nx_val_c     = p3c_nx_val_r;

      logic [31:0] killed_p1_c, completed_p1_c, accepted_p1_c;
      assign killed_p1_c    = killed_r    + 32'd1;
      assign completed_p1_c = completed_r + 32'd1;
      assign accepted_p1_c  = accepted_r  + 32'd1;

      // Balanced 4x3b CSA popcount + 3:2 CSA compress into cancelled_r[3:0] + split carry-select:
      //   - Bottleneck (R11 Sky130HD): Serial (cp_h0 + cp_h1) + cancelled_r[3:0] + 28b mux hit 5.84ns.
      //   - Fix: 4-bit 3:2 CSA fuses cp_h0 + cp_h1 + cancelled_r[3:0] into one 5-bit adder, and two
      //     keep-protected carry copies drive 14b/14b upper slices (cycle-exact, zero extra latency).
      logic [11:0] cancel_vec_c;
      logic [1:0]  cp_g0_c, cp_g1_c, cp_g2_c, cp_g3_c;
      logic [2:0]  cp_h0_c, cp_h1_c;
      logic [3:0]  cancel_csa_s_c, cancel_csa_c_c;
      logic [27:0] cancel_hi_p1_c;
      logic [4:0]  cancel_lo_sum_c;
      (* keep *) logic cancel_cry_lo_c, cancel_cry_hi_c;
      logic [31:0] cancelled_next_c;
      assign cancel_vec_c    = flush_cancel
                               ? {ds_active_c, res_valid_r, !p3c_valid_n_r, !p3b_valid_n_r,
                                  !p3a_valid_n_r, !p2b_valid_n_r, !p2a2_valid_n_r, !p2a1_valid_n_r,
                                  !p1b_valid_n_r, !p1a_valid_n_r, !p0b_valid_n_r, !p0a_valid_n_r}
                               : {ds_pflush_c, res_pflush_c, p3c_pflush_c, p3b_pflush_c,
                                  p3a_pflush_c, p2b_pflush_c, p2a2_pflush_c, p2a1_pflush_c,
                                  p1b_pflush_c, p1a_pflush_c, p0b_pflush_c, p0a_pflush_c};
      assign cp_g0_c         = {1'b0, cancel_vec_c[0]} + {1'b0, cancel_vec_c[1]} + {1'b0, cancel_vec_c[2]};
      assign cp_g1_c         = {1'b0, cancel_vec_c[3]} + {1'b0, cancel_vec_c[4]} + {1'b0, cancel_vec_c[5]};
      assign cp_g2_c         = {1'b0, cancel_vec_c[6]} + {1'b0, cancel_vec_c[7]} + {1'b0, cancel_vec_c[8]};
      assign cp_g3_c         = {1'b0, cancel_vec_c[9]} + {1'b0, cancel_vec_c[10]} + {1'b0, cancel_vec_c[11]};
      assign cp_h0_c         = {1'b0, cp_g0_c} + {1'b0, cp_g1_c};
      assign cp_h1_c         = {1'b0, cp_g2_c} + {1'b0, cp_g3_c};
      assign cancel_csa_s_c  = {1'b0, cp_h0_c} ^ {1'b0, cp_h1_c} ^ cancelled_r[3:0];
      assign cancel_csa_c_c  = ({1'b0, cp_h0_c} & {1'b0, cp_h1_c}) |
                               ({1'b0, cp_h0_c} & cancelled_r[3:0]) |
                               ({1'b0, cp_h1_c} & cancelled_r[3:0]);
      assign cancel_lo_sum_c = {1'b0, cancel_csa_s_c} + {cancel_csa_c_c, 1'b0};
      assign cancel_hi_p1_c  = cancelled_r[31:4] + 28'd1;
      assign cancel_cry_lo_c = cancel_lo_sum_c[4];
      assign cancel_cry_hi_c = cancel_lo_sum_c[4];
      assign cancelled_next_c = {cancel_cry_hi_c ? cancel_hi_p1_c[27:14] : cancelled_r[31:18],
                                 cancel_cry_lo_c ? cancel_hi_p1_c[13:0]  : cancelled_r[17:4],
                                 cancel_lo_sum_c[3:0]};

      // Next-value wires for unmergeable 4-copy ds_is_sqrt & ds_step2x
      logic ds_sqrt_next_c, ds_step2x_next_c, ds_ctrl_en_c;
      assign ds_ctrl_en_c = accept_ds_c || ds_active_c;
      always_comb begin : ds_rep_next_comb
        ds_sqrt_next_c   = ds_is_sqrt_r;
        ds_step2x_next_c = ds_step2x_r;
        if (accept_ds_c) begin
          ds_sqrt_next_c   = op_is_sqrt_c;
          ds_step2x_next_c = 1'b0;
        end else if (ds_pflush_c || ds_to_p3b_c) begin
          ds_sqrt_next_c   = 1'b0;
          ds_step2x_next_c = 1'b0;
        end else if (ds_live_c) begin
          if (ds_state_r == DS_PREP2) begin
            ds_step2x_next_c = fast_div_eff_c;
          end else if ((ds_state_r == DS_DIV) || (ds_state_r == DS_SQRT)) begin
            ds_step2x_next_c = (div_done_c || sqrt_done_c) ? 1'b0 : ds_next_step2x_c;
          end
        end
      end

      // Control / valid / counter registers (cleanly reset)
      always_ff @(posedge clk_i) begin : pipe_deep_ctrl
        if (rst_i) begin
          p0a_valid_r     <= 1'b0;
          p0a_is_fma_r    <= 1'b0;
          p0a_uses_rnd_r  <= 1'b0;
          p0a_is_fi_r     <= 1'b0;
          p0a_is_cmp_r    <= 1'b0;
          p0a_is_rod_r    <= 1'b0;
          p0b_valid_r     <= 1'b0;
          p0b_is_fma_r    <= 1'b0;
          p0b_uses_rnd_r  <= 1'b0;
          p0b_is_fi_r     <= 1'b0;
          p0b_is_cmp_r    <= 1'b0;
          p0b_is_rod_r    <= 1'b0;
          p1a_valid_r     <= 1'b0;
          p1a_is_fma_r    <= 1'b0;
          p1a_is_fi_r     <= 1'b0;
          p1a_is_cmp_r    <= 1'b0;
          p1a_is_rod_r    <= 1'b0;
          p1a_is_est_r    <= 1'b0;
          p1b_valid_r     <= 1'b0;
          p1b_is_fma_r    <= 1'b0;
          p1b_is_fi_r     <= 1'b0;
          p2a1_valid_r    <= 1'b0;
          p2a1_is_fma_r   <= 1'b0;
          p2a2_valid_r    <= 1'b0;
          p2a2_is_fma_r   <= 1'b0;
          p2b_valid_r     <= 1'b0;
          p2b_is_fma_r    <= 1'b0;
          p3a_valid_r     <= 1'b0;
          p3a_is_fma_r    <= 1'b0;
          p3b_valid_r     <= 1'b0;
          p3c_valid_r     <= 1'b0;
          res_valid_r     <= 1'b0;
          p0a_valid_n_r   <= 1'b1;
          p0a_is_fma_n_r  <= 1'b1;
          p0a_fma_cmp_n_r <= 1'b1;
          p0a_is_fi_n_r   <= 1'b1;
          p0b_valid_n_r   <= 1'b1;
          p0b_is_fma_n_r  <= 1'b1;
          p0b_fma_cmp_n_r <= 1'b1;
          p1a_valid_n_r   <= 1'b1;
          p1a_is_fma_n_r  <= 1'b1;
          p1b_valid_n_r   <= 1'b1;
          p1b_is_fma_n_r  <= 1'b1;
          p2a1_valid_n_r  <= 1'b1;
          p2a1_is_fma_n_r <= 1'b1;
          p2a2_valid_n_r  <= 1'b1;
          p2b_valid_n_r   <= 1'b1;
          p3a_valid_n_r   <= 1'b1;
          p3b_valid_n_r   <= 1'b1;
          p3c_valid_n_r   <= 1'b1;
          ds_state_r        <= DS_IDLE;
          ds_is_sqrt_r      <= 1'b0;
          ds_is_sqrt_n_r    <= 1'b1;
          ds_is_sqrt_c12_r  <= 1'b0;
          ds_is_sqrt_c3_n_r <= 1'b1;
          ds_last_iter_r    <= 1'b0;
          ds_pipe_empty_r   <= 1'b1;
          ds_pipe_empty_n_r <= 1'b0;
          ds_is_fin_n_r     <= 1'b1;
          ds_is_fin2_r      <= 1'b0;
          ds_step2x_r       <= 1'b0;
          lat_r           <= 8'd0;
          iter_r          <= 7'd0;
          ds_special_r    <= 1'b0;
          accepted_r      <= 32'd0;
          completed_r     <= 32'd0;
          cancelled_r     <= 32'd0;
          killed_r        <= 32'd0;
        end else if (flush_cancel) begin
          if (!SLIM_VPU_FP64) begin
            cancelled_r <= cancelled_next_c;
            if (res_valid_r) killed_r <= killed_p1_c;
          end
          p0a_valid_r     <= 1'b0;
          p0a_is_fma_r    <= 1'b0;
          p0a_uses_rnd_r  <= 1'b0;
          p0a_is_fi_r     <= 1'b0;
          p0a_is_cmp_r    <= 1'b0;
          p0a_is_rod_r    <= 1'b0;
          p0b_valid_r     <= 1'b0;
          p0b_is_fma_r    <= 1'b0;
          p0b_uses_rnd_r  <= 1'b0;
          p0b_is_fi_r     <= 1'b0;
          p0b_is_cmp_r    <= 1'b0;
          p0b_is_rod_r    <= 1'b0;
          p1a_valid_r     <= 1'b0;
          p1a_is_fma_r    <= 1'b0;
          p1a_is_fi_r     <= 1'b0;
          p1a_is_cmp_r    <= 1'b0;
          p1a_is_rod_r    <= 1'b0;
          p1a_is_est_r    <= 1'b0;
          p1b_valid_r     <= 1'b0;
          p1b_is_fma_r    <= 1'b0;
          p1b_is_fi_r     <= 1'b0;
          p2a1_valid_r    <= 1'b0;
          p2a1_is_fma_r   <= 1'b0;
          p2a2_valid_r    <= 1'b0;
          p2a2_is_fma_r   <= 1'b0;
          p2b_valid_r     <= 1'b0;
          p2b_is_fma_r    <= 1'b0;
          p3a_valid_r     <= 1'b0;
          p3a_is_fma_r    <= 1'b0;
          p3b_valid_r     <= 1'b0;
          p3c_valid_r     <= 1'b0;
          res_valid_r     <= 1'b0;
          p0a_valid_n_r   <= 1'b1;
          p0a_is_fma_n_r  <= 1'b1;
          p0a_fma_cmp_n_r <= 1'b1;
          p0a_is_fi_n_r   <= 1'b1;
          p0b_valid_n_r   <= 1'b1;
          p0b_is_fma_n_r  <= 1'b1;
          p0b_fma_cmp_n_r <= 1'b1;
          p1a_valid_n_r   <= 1'b1;
          p1a_is_fma_n_r  <= 1'b1;
          p1b_valid_n_r   <= 1'b1;
          p1b_is_fma_n_r  <= 1'b1;
          p2a1_valid_n_r  <= 1'b1;
          p2a1_is_fma_n_r <= 1'b1;
          p2a2_valid_n_r  <= 1'b1;
          p2b_valid_n_r   <= 1'b1;
          p3a_valid_n_r   <= 1'b1;
          p3b_valid_n_r   <= 1'b1;
          p3c_valid_n_r   <= 1'b1;
          ds_state_r        <= DS_IDLE;
          ds_is_sqrt_r      <= 1'b0;
          ds_is_sqrt_n_r    <= 1'b1;
          ds_is_sqrt_c12_r  <= 1'b0;
          ds_is_sqrt_c3_n_r <= 1'b1;
          ds_last_iter_r    <= 1'b0;
          ds_pipe_empty_r   <= 1'b1;
          ds_pipe_empty_n_r <= 1'b0;
          ds_is_fin_n_r     <= 1'b1;
          ds_is_fin2_r      <= 1'b0;
          ds_step2x_r       <= 1'b0;
          iter_r          <= 7'd0;
          ds_special_r    <= 1'b0;
        end else begin
          if (!SLIM_VPU_FP64) begin
            cancelled_r <= cancelled_next_c;
            if (res_pflush_c) killed_r <= killed_p1_c;
            if (res_live_c && res_ready_i) begin
              completed_r <= completed_p1_c;
            end
          end

          if (accept_fire_c) begin
            if (!SLIM_VPU_FP64) accepted_r <= accepted_p1_c;
            if (op_is_div_c) begin
              lat_r <= fast_div_eff_c ? FPU_LAT_DIV_R4D : FPU_LAT_DIV_R2D;
            end else if (op_is_sqrt_c) begin
              lat_r <= fast_div_eff_c ? FPU_LAT_SQRT_R4D : FPU_LAT_SQRT_R2D;
            end else begin
              lat_r <= FPU_LAT_PIPE11;
            end
          end

          if (!stall_c) begin
            res_valid_r     <= p3c_live_c;
            p3c_valid_r     <= p3b_live_c;
            p3c_valid_n_r   <= ~p3b_live_c;
            p3b_valid_r     <= p3a_live_c || (ds_to_p3b_c && !ds_pflush_c);
            p3b_valid_n_r   <= ~(p3a_live_c || (ds_to_p3b_c && !ds_pflush_c));
            p3a_valid_r     <= p2b_live_c;
            p3a_valid_n_r   <= ~p2b_live_c;
            p3a_is_fma_r    <= p2b_live_c && p2b_is_fma_r;
            p2b_valid_r     <= p2a2_live_c;
            p2b_valid_n_r   <= ~p2a2_live_c;
            p2b_is_fma_r    <= p2a2_live_c && (p2a2_is_fma_r ? 1'b1 : p2a2_r.needs_norm);
            p2a2_valid_r    <= p2a1_live_c;
            p2a2_valid_n_r  <= ~p2a1_live_c;
            p2a2_is_fma_r   <= p2a1_live_c && p2a1_is_fma_r;
            p2a1_valid_r    <= p1b_live_c;
            p2a1_valid_n_r  <= ~p1b_live_c;
            p2a1_is_fma_r   <= p1b_live_c && p1b_is_fma_r;
            p2a1_is_fma_n_r <= ~(p1b_live_c && p1b_is_fma_r);
            p1b_valid_r     <= p1a_live_c;
            p1b_valid_n_r   <= ~p1a_live_c;
            p1b_is_fma_r    <= p1a_live_c && p1a_is_fma_r;
            p1b_is_fma_n_r  <= ~(p1a_live_c && p1a_is_fma_r);
            p1b_is_fi_r     <= p1a_live_c && p1a_is_fi_r;
            p1a_valid_r     <= p0b_live_c;
            p1a_valid_n_r   <= ~p0b_live_c;
            p1a_is_fma_r    <= p0b_live_c && p0b_is_fma_r;
            p1a_is_fma_n_r  <= ~(p0b_live_c && p0b_is_fma_r);
            p1a_is_fi_r     <= p0b_live_c && p0b_is_fi_r;
            p1a_is_cmp_r    <= p0b_live_c && p0b_is_cmp_r;
            p1a_is_rod_r    <= p0b_live_c && p0b_is_rod_r;
            p1a_is_est_r    <= p0b_live_c && p0b_is_est_c;
            p0b_valid_r     <= p0a_live_c;
            p0b_valid_n_r   <= ~p0a_live_c;
            p0b_is_fma_r    <= p0a_live_c && p0a_is_fma_r;
            p0b_is_fma_n_r  <= ~(p0a_live_c && p0a_is_fma_r);
            p0b_fma_cmp_n_r <= ~(p0a_live_c && (p0a_is_fma_r || p0a_is_cmp_r));
            p0b_uses_rnd_r  <= p0a_live_c && p0a_uses_rnd_r;
            p0b_is_fi_r     <= p0a_live_c && p0a_is_fi_r;
            p0b_is_cmp_r    <= p0a_live_c && p0a_is_cmp_r;
            p0b_is_rod_r    <= p0a_live_c && p0a_is_rod_r;
            p0a_valid_r     <= accept_pipe_c;
            p0a_valid_n_r   <= ~accept_pipe_c;
            p0a_is_fma_r    <= accept_pipe_c && op_uses_fma_c;
            p0a_is_fma_n_r  <= ~(accept_pipe_c && op_uses_fma_c);
            p0a_fma_cmp_n_r <= ~(accept_pipe_c && (op_uses_fma_c || op_is_cmp_c));
            p0a_uses_rnd_r  <= accept_pipe_c && op_uses_rnd_pipe_c;
            p0a_is_fi_r     <= accept_pipe_c && (op_is_round_c || op_is_cvtmod_c || (req_op_i == mosaic_pkg::FP_CVT_FI));
            p0a_is_fi_n_r   <= ~(accept_pipe_c && (op_is_round_c || op_is_cvtmod_c || (req_op_i == mosaic_pkg::FP_CVT_FI)));
            p0a_is_cmp_r    <= accept_pipe_c && op_is_cmp_c;
            p0a_is_rod_r    <= accept_pipe_c && op_is_rod_c;
          end else begin
            if (res_pflush_c)  res_valid_r  <= 1'b0;
            if (p3c_pflush_c)  begin p3c_valid_r  <= 1'b0; p3c_valid_n_r  <= 1'b1; end
            if (p3b_pflush_c)  begin p3b_valid_r  <= 1'b0; p3b_valid_n_r  <= 1'b1; end
            if (p3a_pflush_c)  begin p3a_valid_r  <= 1'b0; p3a_valid_n_r  <= 1'b1; p3a_is_fma_r <= 1'b0; end
            if (p2b_pflush_c)  begin p2b_valid_r  <= 1'b0; p2b_valid_n_r  <= 1'b1; p2b_is_fma_r <= 1'b0; end
            if (p2a2_pflush_c) begin p2a2_valid_r <= 1'b0; p2a2_valid_n_r <= 1'b1; p2a2_is_fma_r <= 1'b0; end
            if (p2a1_pflush_c) begin p2a1_valid_r <= 1'b0; p2a1_valid_n_r <= 1'b1; p2a1_is_fma_r <= 1'b0; p2a1_is_fma_n_r <= 1'b1; end
            if (p1b_pflush_c)  begin p1b_valid_r  <= 1'b0; p1b_valid_n_r  <= 1'b1; p1b_is_fma_r  <= 1'b0; p1b_is_fma_n_r  <= 1'b1; p1b_is_fi_r <= 1'b0; end
            if (p1a_pflush_c)  begin p1a_valid_r  <= 1'b0; p1a_valid_n_r  <= 1'b1; p1a_is_fma_r  <= 1'b0; p1a_is_fma_n_r  <= 1'b1; p1a_is_fi_r <= 1'b0; p1a_is_cmp_r <= 1'b0; p1a_is_rod_r <= 1'b0; p1a_is_est_r <= 1'b0; end
            if (p0b_pflush_c)  begin p0b_valid_r  <= 1'b0; p0b_valid_n_r  <= 1'b1; p0b_is_fma_r  <= 1'b0; p0b_is_fma_n_r  <= 1'b1; p0b_fma_cmp_n_r <= 1'b1; p0b_uses_rnd_r <= 1'b0; p0b_is_fi_r <= 1'b0; p0b_is_cmp_r <= 1'b0; p0b_is_rod_r <= 1'b0; end
            if (p0a_pflush_c)  begin p0a_valid_r  <= 1'b0; p0a_valid_n_r  <= 1'b1; p0a_is_fma_r  <= 1'b0; p0a_is_fma_n_r  <= 1'b1; p0a_fma_cmp_n_r <= 1'b1; p0a_uses_rnd_r <= 1'b0; p0a_is_fi_r <= 1'b0; p0a_is_fi_n_r <= 1'b1; p0a_is_cmp_r <= 1'b0; p0a_is_rod_r <= 1'b0; end
          end

          ds_is_sqrt_r   <=  ds_sqrt_next_c;
          ds_is_sqrt_n_r <= ~ds_sqrt_next_c;
          if (ds_ctrl_en_c) begin
            ds_is_sqrt_c12_r  <=  ds_sqrt_next_c;
            ds_is_sqrt_c3_n_r <= ~ds_sqrt_next_c;
          end
          ds_step2x_r <= ds_step2x_next_c;

          // Registered pipeline-empty flag for ds_to_p3b_c (decouples p0a..p3a_valid_r from p3b!)
          ds_pipe_empty_r   <= !accept_pipe_c &&
                               !(p0a_valid_r || p0b_valid_r || p1a_valid_r || p1b_valid_r ||
                                 p2a1_valid_r || p2a2_valid_r || p2b_valid_r || p3a_valid_r);
          ds_pipe_empty_n_r <= accept_pipe_c ||
                               p0a_valid_r || p0b_valid_r || p1a_valid_r || p1b_valid_r ||
                               p2a1_valid_r || p2a2_valid_r || p2b_valid_r || p3a_valid_r;

          if (accept_ds_c) begin
            ds_state_r     <= DS_PREP1;
            ds_is_fin_n_r  <= 1'b1;
            ds_is_fin2_r   <= 1'b0;
            iter_r         <= 7'd0;
            ds_special_r   <= 1'b0;
            ds_last_iter_r <= 1'b0;
          end else if (ds_pflush_c || ds_to_p3b_c) begin
            ds_state_r     <= DS_IDLE;
            ds_is_fin_n_r  <= 1'b1;
            ds_is_fin2_r   <= 1'b0;
            iter_r         <= 7'd0;
            ds_special_r   <= 1'b0;
            ds_last_iter_r <= 1'b0;
          end else if (ds_live_c) begin
            if (ds_state_r == DS_PREP1) begin
              ds_state_r     <= DS_PREP2;
              ds_last_iter_r <= 1'b0;
            end else if (ds_state_r == DS_PREP2) begin
              ds_state_r     <= ds_is_sqrt_r ? DS_SQRT : DS_DIV;
              iter_r         <= 7'd0;
              ds_special_r   <= deep_ds_prep_c.special;
              ds_last_iter_r <= 1'b0;
            end else if ((ds_state_r == DS_DIV) || (ds_state_r == DS_SQRT)) begin
              if (div_done_c || sqrt_done_c) begin
                ds_state_r     <= DS_FIN;
                ds_is_fin_n_r  <= 1'b0;
                ds_is_fin2_r   <= 1'b1;
                ds_last_iter_r <= 1'b0;
              end else begin
                iter_r         <= iter_r + 7'd1;
                ds_last_iter_r <= (iter_r == (ds_is_sqrt_r ? (sqrt_last_iter_c - 7'd1)
                                                           : (div_last_iter_c  - 7'd1)));
              end
            end
          end
        end
      end

      // Bulk datapath / pipeline payload registers: functionally distinct DE per subblock (<= 140 FFs/net!)
      always_ff @(posedge clk_i) begin : pipe_deep_dp_payload
        // p0a: 4 distinct nand2_1/a21oi_1 DE nets (ZERO *_0 or lpflow_* cells!)
        if (p0a_en_a_c) begin
          p0a_ua_r              <= p0a_ua_in_c;
          p0a_a_r               <= req_a_i;
          p0a_op_is_addsub_d_r  <=  op_is_addsub_c;
          p0a_op_is_addsub_dn_r <= ~op_is_addsub_c;
        end
        if (p0a_en_b_c) begin
          p0a_ub_r <= p0a_ub_in_c;
          p0a_b_r  <= req_b_i;
        end
        if (p0a_en_c_c) begin
          p0a_uc_r    <= p0a_uc_in_c;
          p0a_c_raw_r <= c_in_c;
        end
        if (p0a_en_c) begin
          p0a_op_r             <= req_op_i;
          p0a_fmt_s_r          <= req_fmt_i;
          p0a_ext_en_r         <= req_fmt_ext_en_i;
          p0a_iw_r             <= req_iw_i;
          p0a_is_r             <= req_is_i;
          p0a_src_fmt_r        <= src_fmt_c;
          p0a_dst_fmt_r        <= dst_fmt_c;
          p0a_op_fmt_r         <= op_fmt_c;
          p0a_rm_r             <= req_rm_i;
          p0a_fma_neg_p_r      <= fma_neg_p_c;
          p0a_fma_neg_c_r      <= fma_neg_c_c;
          p0a_op_is_addsub_r   <=  op_is_addsub_c;
          p0a_op_is_addsub_n_r <= ~op_is_addsub_c;
          p0a_op_is_mul_r      <= op_is_mul_c;
          p0a_op_is_cvt_if_r   <= op_is_cvt_if_c;
          p0a_op_is_round_r    <= op_is_round_c;
          p0a_op_is_cvtmod_r   <= op_is_cvtmod_c;
          p0a_rob_r            <= SLIM_VPU_FP64 ? '0 : req_rob_index_i;
          p0a_gen_r            <= SLIM_VPU_FP64 ? '0 : req_rob_gen_i;
          p0a_uop_r            <= SLIM_VPU_FP64 ? '0 : req_uop_index_i;
        end

        // p0b: 6 distinct a21oi_1/nand2_1 DE nets (<= 179 FFs each, ZERO *_0 cells!)
        if (p0b_en_ua_c) begin
          p0b_ua_r     <= p0b_ua_c;
          p0b_fma_ub_r <= p0b_fma_ub_c;
        end
        if (p0b_en_ma_c) begin
          p0b_ma_c1_n_r <= ~p0b_ua_c.mant;
          p0b_ma_c2_r   <=  p0b_ua_c.mant;
        end
        if (p0b_en_mb_c) begin
          p0b_fma_uc_r  <= p0b_fma_uc_c;
          p0b_ma_c0_n_r <= ~p0b_ua_c.mant;
          p0b_mb_c1_n_r <= ~p0b_fma_ub_c.mant;
          p0b_mb_c2_r   <=  p0b_fma_ub_c.mant;
        end
        if (p0b_en_nfma_c) begin
          p0b_a_r        <= p0a_op_is_cvt_if_r ? p0b_if_mag_c : p0a_a_r;
          p0b_b_r        <= p0a_b_r;
          p0b_if_sign_r  <= p0b_if_sign_c;
          p0b_if_zero_r  <= p0b_if_zero_c;
          p0b_ua_fl_n_r   <= ~{p0b_ua_c.is_snan, p0b_ua_c.is_nan, p0b_ua_c.is_inf,
                               p0b_ua_c.is_zero, p0b_ua_c.sign};
          p0b_est_addr7_r <= p0b_ua_c.mant[51 -: 7];
        end
        if (p0b_en_fi_c) begin
          p0b_fi_sh2_r      <=  p0b_fi_sh_next_c;
          p0b_fi_sh3_n_r    <= ~p0b_fi_sh_next_c;
          p0b_fi_ge52_r     <= p0b_fi_ge52_next_c;
          p0b_fi_sh_ge56_r  <= p0b_fi_sh_ge56_next_c;
          p0b_fi_lsh4_r     <= p0b_fi_lsh4_next_c;
          p0b_fi_mod_lsh5_r <= p0b_fi_mod_lsh5_next_c;
          p0b_fi_rpass_r    <= p0b_fi_rpass_next_c;
          p0b_fi_ge64_r     <= p0b_fi_ge64_next_c;
          p0b_fi_modz_r     <= p0b_fi_modz_next_c;
        end
        if (p0b_en_c) begin
          p0b_is_fma_d_r     <=  p0a_is_fma_r;
          p0b_is_cmp_n_r     <= ~p0a_is_cmp_r;
          p0b_fi_sh0_r       <=  p0b_fi_sh_next_c;
          p0b_fi_sh1_n_r     <= ~p0b_fi_sh_next_c;
          p0b_op_r           <= p0a_op_r;
          p0b_fmt_s_r        <= p0a_fmt_s_r;
          p0b_ext_en_r       <= p0a_ext_en_r;
          p0b_iw_r           <= p0a_iw_r;
          p0b_is_r           <= p0a_is_r;
          p0b_src_fmt_r      <= p0a_src_fmt_r;
          p0b_dst_fmt_r      <= p0a_dst_fmt_r;
          p0b_op_fmt_r       <= p0a_op_fmt_r;
          p0b_rm_r           <= p0a_rm_r;
          p0b_fma_neg_p_r    <= p0a_fma_neg_p_r;
          p0b_fma_neg_c_r    <= p0a_fma_neg_c_r;
          p0b_op_is_addsub_r <= p0a_op_is_addsub_r;
          p0b_op_is_mul_r    <= p0a_op_is_mul_r;
          p0b_op_is_cvt_if_r <= p0a_op_is_cvt_if_r;
          p0b_op_is_round_r  <= p0a_op_is_round_r;
          p0b_op_is_cvtmod_r <= p0a_op_is_cvtmod_r;
          p0b_fma_sp_r       <= p0b_fma_sp_c;
          p0b_fma_sp_flags_r <= p0b_fma_sp_flags_c;
          p0b_fma_sp_bits_r  <= p0b_fma_sp_bits_c;
          p0b_p_sign_r       <= p0b_p_sign_c;
          p0b_c_sign_r       <= p0b_c_sign_c;
          p0b_c_is_zero_r    <= p0b_c_is_zero_c;
          p0b_rob_r          <= SLIM_VPU_FP64 ? '0 : p0a_rob_r;
          p0b_gen_r          <= SLIM_VPU_FP64 ? '0 : p0a_gen_r;
          p0b_uop_r          <= SLIM_VPU_FP64 ? '0 : p0a_uop_r;
        end

        // p1a: 4 distinct DE nets (~140 FFs each)
        if (p1a_en_s0_c) begin
          p1a_s0_r         <= p1a_s0_next_c;
          p1a_c0_r         <= p1a_c0_next_c;
          p1a_rod_ovf1_n_r <= ~p1a_rod_ovf_next_c;
          p1a_fi_rnd1_n_r  <= ~p1a_fi_rnd_next_c;
        end
        if (p1a_en_s1_c) begin
          p1a_s1_r <= p1a_s1_next_c;
          p1a_c1_r <= p1a_c1_next_c;
        end
        if (p1a_en_s2_c) begin
          p1a_s2_r     <= p1a_s2_next_c;
          p1a_c2_r     <= p1a_c2_next_c;
          p1a_ediff0_r <= p1a_ediff0_next_c;
        end
        if (p1a_en_c) begin
          p1a_aux_r       <= p1a_aux_next_c;
          p1a_rod_ovf0_r  <= p1a_rod_ovf_next_c;
          p1a_fi_rnd0_r   <= p1a_fi_rnd_next_c;
          p1a_sp_r        <= p1a_sp_next_c;
          p1a_sp_flags_r  <= p1a_sp_flags_next_c;
          p1a_sp_bits_r   <= p1a_sp_bits_next_c;
          p1a_p_sign_r    <= p1a_psgn_next_c;
          p1a_c_sign_r    <= p0b_c_sign_r;
          p1a_c_is_zero_r <= p0b_c_is_zero_r;
          p1a_ep_base_r   <= p1a_ep_base_next_c;
          p1a_ec_r        <= p0b_fma_uc_r.exp;
          p1a_mc_r        <= p1a_mc_next_c;
          p1a_fmt_r       <= p0b_dst_fmt_r;
          p1a_rm_r        <= p0b_rm_r;
          p1a_rob_r       <= SLIM_VPU_FP64 ? '0 : p0b_rob_r;
          p1a_gen_r       <= SLIM_VPU_FP64 ? '0 : p0b_gen_r;
          p1a_uop_r       <= SLIM_VPU_FP64 ? '0 : p0b_uop_r;
        end

        // p1b: 3 distinct DE nets
        if (p1b_en_pa_c) begin
          p1b_s1_r.pa <= p1b_s1_next_c.pa;
        end
        if (p1b_en_fma_c) begin
          p1b_pa105_2_r  <=  p1b_pa105_next_c;
          p1b_pa105_3n_r <= ~p1b_pa105_next_c;
          p1b_ptop_2_r   <=  p1b_ptop_next_c;
          p1b_ptop_3n_r  <= ~p1b_ptop_next_c;
          p1b_shovf_2_r  <=  p1b_shovf_next_c;
          p1b_shovf_3n_r <= ~p1b_shovf_next_c;
          p1b_sh_hi_2_r  <=  p1b_sh_hi_next_c;
          p1b_sh_hi_3n_r <= ~p1b_sh_hi_next_c;
          p1b_eq_r       <= p1b_eq_next_c;
          p1b_sh_lo_r    <= p1b_sh_lo_next_c;
          p1b_ts_r       <= p1b_ts_next_c;
        end
        if (p1b_en_c) begin
          p1b_s1_r.sp_bits   <= p1b_s1_next_c.sp_bits;
          p1b_s1_r.mc        <= p1b_s1_next_c.mc;
          p1b_s1_r.special   <= p1b_s1_next_c.special;
          p1b_s1_r.sp_flags  <= p1b_s1_next_c.sp_flags;
          p1b_s1_r.p_sign    <= p1b_s1_next_c.p_sign;
          p1b_s1_r.c_sign    <= p1b_s1_next_c.c_sign;
          p1b_s1_r.c_is_zero <= p1b_s1_next_c.c_is_zero;
          p1b_s1_r.e_p_base  <= p1b_s1_next_c.e_p_base;
          p1b_s1_r.ec        <= p1b_s1_next_c.ec;
          p1b_pa105_0_r      <=  p1b_pa105_next_c;
          p1b_pa105_1n_r     <= ~p1b_pa105_next_c;
          p1b_ptop_0_r       <=  p1b_ptop_next_c;
          p1b_ptop_1n_r      <= ~p1b_ptop_next_c;
          p1b_shovf_0_r      <=  p1b_shovf_next_c;
          p1b_shovf_1n_r     <= ~p1b_shovf_next_c;
          p1b_sh_hi_0_r      <=  p1b_sh_hi_next_c;
          p1b_sh_hi_1n_r     <= ~p1b_sh_hi_next_c;
          p1b_fmt_r          <= p1a_fmt_r;
          p1b_rm_r           <= p1a_rm_r;
          p1b_rob_r          <= SLIM_VPU_FP64 ? '0 : p1a_rob_r;
          p1b_gen_r          <= SLIM_VPU_FP64 ? '0 : p1a_gen_r;
          p1b_uop_r          <= SLIM_VPU_FP64 ? '0 : p1a_uop_r;
        end

        // p2a1: 3 distinct DE nets
        if (p2a1_en_big_c) begin
          p2a1_r.big_op   <= p2a1_next_c.big_op;
          p2a1_sh_lo_2_r  <=  p2a1_sh_lo_next_c;
          p2a1_sh_lo_3n_r <= ~p2a1_sh_lo_next_c;
          p2a1_swap_2_r   <=  p2a1_swap_next_c;
          p2a1_swap_3n_r  <= ~p2a1_swap_next_c;
          p2a1_esub_2_r   <=  p2a1_eff_sub_next_c;
          p2a1_esub_3n_r  <= ~p2a1_eff_sub_next_c;
        end
        if (p2a1_en_sml_c) begin
          p2a1_r.sml_c <= p2a1_next_c.sml_c;
        end
        if (p2a1_en_c) begin
          p2a1_r.special    <= p2a1_next_c.special;
          p2a1_r.sp_flags   <= p2a1_next_c.sp_flags;
          p2a1_r.sign_res   <= p2a1_next_c.sign_res;
          p2a1_r.t_s        <= p2a1_next_c.t_s;
          p2a1_r.st_c       <= p2a1_next_c.st_c;
          p2a1_r.nx_ovr     <= p2a1_next_c.nx_ovr;
          p2a1_r.nx_val     <= p2a1_next_c.nx_val;
          p2a1_r.needs_norm <= p2a1_next_c.needs_norm;
          p2a1_sh_lo_0_r    <=  p2a1_sh_lo_next_c;
          p2a1_sh_lo_1n_r   <= ~p2a1_sh_lo_next_c;
          p2a1_swap_0_r     <=  p2a1_swap_next_c;
          p2a1_swap_1n_r    <= ~p2a1_swap_next_c;
          p2a1_esub_0_r     <=  p2a1_eff_sub_next_c;
          p2a1_esub_1n_r    <= ~p2a1_eff_sub_next_c;
          p2a1_fmt_r        <= p1b_fmt_r;
          p2a1_rm_r         <= p1b_rm_r;
          p2a1_rob_r        <= SLIM_VPU_FP64 ? '0 : p1b_rob_r;
          p2a1_gen_r        <= SLIM_VPU_FP64 ? '0 : p1b_gen_r;
          p2a1_uop_r        <= SLIM_VPU_FP64 ? '0 : p1b_uop_r;
        end

        // p2a2: 3 distinct DE nets
        if (p2a2_en_opa_c) begin
          p2a2_r.op_a <= p2a2_next_c.op_a;
        end
        if (p2a2_en_opb_c) begin
          p2a2_r.op_b_eff <= p2a2_next_c.op_b_eff;
        end
        if (p2a2_en_c) begin
          p2a2_r.special    <= p2a2_next_c.special;
          p2a2_r.sp_flags   <= p2a2_next_c.sp_flags;
          p2a2_r.sign_res   <= p2a2_next_c.sign_res;
          p2a2_r.t_s        <= p2a2_next_c.t_s;
          p2a2_r.add_cin    <= p2a2_next_c.add_cin;
          p2a2_r.eff_sub    <= p2a2_next_c.eff_sub;
          p2a2_r.sticky     <= p2a2_next_c.sticky;
          p2a2_r.nx_ovr     <= p2a2_next_c.nx_ovr;
          p2a2_r.nx_val     <= p2a2_next_c.nx_val;
          p2a2_r.needs_norm <= p2a2_next_c.needs_norm;
          p2a2_fmt_r        <= p2a1_fmt_r;
          p2a2_rm_r         <= p2a1_rm_r;
          p2a2_rob_r        <= SLIM_VPU_FP64 ? '0 : p2a1_rob_r;
          p2a2_gen_r        <= SLIM_VPU_FP64 ? '0 : p2a1_gen_r;
          p2a2_uop_r        <= SLIM_VPU_FP64 ? '0 : p2a1_uop_r;
        end

        // p2b: 2 distinct DE nets
        if (p2b_en_sum_c) begin
          p2b_s2_r.sum <= p2b_s2_next_c.sum;
        end
        if (p2b_en_c) begin
          p2b_s2_r.special    <= p2b_s2_next_c.special;
          p2b_s2_r.sp_flags   <= p2b_s2_next_c.sp_flags;
          p2b_s2_r.sign_res   <= p2b_s2_next_c.sign_res;
          p2b_s2_r.t_s        <= p2b_s2_next_c.t_s;
          p2b_s2_r.sticky     <= p2b_s2_next_c.sticky;
          p2b_s2_r.exact_zero <= p2b_s2_next_c.exact_zero;
          p2b_s2_r.nx_ovr     <= p2b_s2_next_c.nx_ovr;
          p2b_s2_r.nx_val     <= p2b_s2_next_c.nx_val;
          p2b_fmt_r           <= p2a2_fmt_r;
          p2b_rm_r            <= p2a2_rm_r;
          p2b_rob_r           <= SLIM_VPU_FP64 ? '0 : p2a2_rob_r;
          p2b_gen_r           <= SLIM_VPU_FP64 ? '0 : p2a2_gen_r;
          p2b_uop_r           <= SLIM_VPU_FP64 ? '0 : p2a2_uop_r;
        end

        // p3a: 2 distinct DE nets
        if (p3a_en_v_c) begin
          p3a_v_r <= p3a_v_next_c;
        end
        if (p3a_en_c) begin
          p3a_special_r    <= p2b_s2_r.special;
          p3a_sp_flags_r   <= p2b_s2_r.sp_flags;
          p3a_exact_zero_r <= p2b_is_fma_r && p2b_s2_r.exact_zero;
          p3a_sign_r       <= p2b_s2_r.sign_res;
          p3a_sticky_r     <= p2b_s2_r.sticky;
          p3a_nx_ovr_r     <= p2b_s2_r.nx_ovr;
          p3a_nx_val_r       <= p2b_s2_r.nx_val;
          p3a_d_emin_base_r  <= p3a_d_emin_base_next_c;
          p3a_sh_tiny_base_r <= p3a_sh_tiny_base_next_c;
          p3a_norm_sh_gr_r   <= p3a_norm_sh_gr_next_c;
          p3a_fmt_r          <= p2b_fmt_r;
          p3a_rm_r         <= p2b_rm_r;
          p3a_rob_r        <= SLIM_VPU_FP64 ? '0 : p2b_rob_r;
          p3a_gen_r        <= SLIM_VPU_FP64 ? '0 : p2b_gen_r;
          p3a_uop_r        <= SLIM_VPU_FP64 ? '0 : p2b_uop_r;
        end

        // p3b: 2 distinct DE nets
        if (p3b_en_sig_c) begin
          p3b_sig_r      <= p3b_sig_next_c;
          p3b_sticky_r   <= p3b_sticky_next_c;
          p3b_is_tiny_r  <= p3b_is_tiny_next_c;
          p3b_sh_gr2_r   <=  p3b_sh_gr_next_c;
          p3b_sh_gr3_n_r <= ~p3b_sh_gr_next_c;
          p3b_exp_base_r <= p3b_exp_base_next_c;
        end
        if (p3b_en_c) begin
          p3b_sh_gr0_r   <=  p3b_sh_gr_next_c;
          p3b_sh_gr1_n_r <= ~p3b_sh_gr_next_c;
          if (ds_sel_p3b_c) begin
            p3b_special_r    <= ds_special_r;
            p3b_sp_bits_r    <= ds_special_bits_r;
            p3b_sp_flags_r   <= ds_special_flags_r;
            p3b_exact_zero_r <= 1'b0;
            p3b_sign_r       <= ds_fin_sign_r;
            p3b_nx_ovr_r     <= 1'b0;
            p3b_nx_val_r     <= 1'b0;
            p3b_fmt_r        <= ds_fmt_p3b_r;
            p3b_rm_r         <= ds_rm_r;
            p3b_rob_r        <= SLIM_VPU_FP64 ? '0 : ds_rob_r;
            p3b_gen_r        <= SLIM_VPU_FP64 ? '0 : ds_gen_r;
            p3b_uop_r        <= SLIM_VPU_FP64 ? '0 : ds_uop_r;
          end else begin
            p3b_special_r    <= p3a_special_r;
            p3b_sp_bits_r    <= p3a_v_r[63:0];
            p3b_sp_flags_r   <= p3a_sp_flags_r;
            p3b_exact_zero_r <= p3a_exact_zero_r;
            p3b_sign_r       <= p3a_sign_r;
            p3b_nx_ovr_r     <= p3a_nx_ovr_r;
            p3b_nx_val_r     <= p3a_nx_val_r;
            p3b_fmt_r        <= p3a_fmt_r;
            p3b_rm_r         <= p3a_rm_r;
            p3b_rob_r        <= SLIM_VPU_FP64 ? '0 : p3a_rob_r;
            p3b_gen_r        <= SLIM_VPU_FP64 ? '0 : p3a_gen_r;
            p3b_uop_r        <= SLIM_VPU_FP64 ? '0 : p3a_uop_r;
          end
        end

        // p3c: 2 distinct DE nets
        if (p3c_en_q_c) begin
          p3c_q_r      <= p3c_q_next_c;
          p3c_g_r      <= p3c_g_next_c;
          p3c_rb_r     <= p3c_rb_next_c;
          p3c_sb_r     <= p3c_sb_next_c;
          p3c_exp_p1_r <= p3c_exp_p1_next_c;
          p3c_exp_p2_r <= p3c_exp_p2_next_c;
          p3c_ovf_p1_r <= p3c_ovf_p1_next_c;
          p3c_ovf_p2_r <= p3c_ovf_p2_next_c;
          p3c_q_hi_r   <= p3c_q_hi_next_c;
          p3c_q_hid_r  <= p3c_q_hid_next_c;
          p3c_all1_q_r <= p3c_all1_q_next_c;
          p3c_all1_m_r <= p3c_all1_m_next_c;
        end
        if (p3c_en_c) begin
          p3c_special_r    <= p3b_special_r;
          p3c_sp_bits_r    <= p3b_sp_bits_r;
          p3c_sp_flags_r   <= p3b_sp_flags_r;
          p3c_exact_zero_r <= p3b_exact_zero_r;
          p3c_sign_r       <= p3b_sign_r;
          p3c_is_tiny_r    <= p3b_is_tiny_r;
          p3c_nx_ovr_r     <= p3b_nx_ovr_r;
          p3c_nx_val_r     <= p3b_nx_val_r;
          p3c_fmt_r        <= p3b_fmt_r;
          p3c_rm_r         <= p3b_rm_r;
          p3c_rob_r        <= SLIM_VPU_FP64 ? '0 : p3b_rob_r;
          p3c_gen_r        <= SLIM_VPU_FP64 ? '0 : p3b_gen_r;
          p3c_uop_r        <= SLIM_VPU_FP64 ? '0 : p3b_uop_r;
        end

        // res: 2 distinct DE nets
        if (res_en_d_c) begin
          res_data_r <= s3_res_c.bits;
        end
        if (res_en_c) begin
          res_flags_r <= {s3_res_c.nv, s3_res_c.dz, s3_res_c.of,
                          s3_res_c.uf, s3_res_c.nx};
          res_rob_r   <= SLIM_VPU_FP64 ? '0 : p3c_rob_r;
          res_gen_r   <= SLIM_VPU_FP64 ? '0 : p3c_gen_r;
          res_uop_r   <= SLIM_VPU_FP64 ? '0 : p3c_uop_r;
        end

        // DIV/SQRT working loop: ZERO DE enables and pre-registered subtractor operands!
        ds_rem_in_r  <= (ds_state_r == DS_PREP2) ? ds_prep_rem_in_c : deep_ds_rem_in_n_c;
        ds_c1_r      <= (ds_state_r == DS_PREP2) ? ds_prep_c1_c     : deep_ds_c1_n_c;
        ds_c2_r      <= (ds_state_r == DS_PREP2) ? ds_prep_c2_c     : deep_ds_c2_n_c;
        ds_c3_r      <= (ds_state_r == DS_PREP2) ? ds_prep_c3_c     : deep_ds_c3_n_c;
        ds_quot_r    <= (ds_state_r == DS_PREP2) ? 57'd0            : deep_ds_quot_n_c;
        ds_aux_r     <= (ds_state_r == DS_PREP2) ? ds_prep_aux_c    : deep_ds_aux_n_c;
        ds_tail_nz_r <= (ds_state_r == DS_PREP2) ? 1'b0             : deep_ds_tail_nz_n_c;
        ds_q3_r      <= (ds_state_r == DS_PREP2) ? 59'd0            : deep_ds_q3_n_c;
        ds_q3p2_r    <= (ds_state_r == DS_PREP2) ? 59'd2            : deep_ds_q3p2_n_c;

        if (accept_ds_c) begin
          ds_fmt_r     <= dst_fmt_c;
          ds_fmt_fin_r <= dst_fmt_c;
          ds_fmt_p3b_r <= dst_fmt_c;
          ds_rm_r      <= req_rm_i;
          ds_rob_r     <= SLIM_VPU_FP64 ? '0 : req_rob_index_i;
          ds_gen_r     <= SLIM_VPU_FP64 ? '0 : req_rob_gen_i;
          ds_uop_r     <= SLIM_VPU_FP64 ? '0 : req_uop_index_i;
        end
        if (ds_state_r == DS_PREP1) begin
          ds_ua_r <= p0b_ua_c;
          ds_ub_r <= p0b_ub_c;
        end
        if (ds_state_r == DS_PREP2) begin
          ds_sign_r          <= deep_ds_prep_c.sign;
          ds_qlead_r         <= deep_ds_prep_c.qlead;
          ds_exp_r           <= deep_ds_prep_c.exp_init;
          ds_special_bits_r  <= deep_ds_prep_c.result.bits;
          ds_special_flags_r <= {deep_ds_prep_c.result.nv, deep_ds_prep_c.result.dz,
                                 deep_ds_prep_c.result.of, deep_ds_prep_c.result.uf,
                                 deep_ds_prep_c.result.nx};
        end
        if (ds_fin_en_c) begin
          ds_fin_sig_r        <= ds_fin_sig_next_c;
          ds_fin_rem_r        <= deep_ds_rem_n_c;
          ds_fin_d_emin_r     <= ds_fin_d_emin_next_c;
          ds_fin_sh_tiny_r    <= ds_fin_sh_tiny_next_c;
          ds_fin_norm_sh_gr_r <= ds_fin_norm_sh_gr_next_c;
          ds_fin_sticky_r     <= ds_fin_sticky_next_c;
          ds_fin_sign_r       <= ds_fin_sign_next_c;
        end
      end
    end else if (PIPE_FMA) begin : g_pipe3
      // Elastic 3-stage II=1 pipeline registers (single shared datapath for
      // FP80/FP64/FP32/FP16/BF16 AND idle integer 64x64 MUL/DIV borrow!):
      //   Control (reset): p1_valid_r, p1_is_fma_r, p2_valid_r, p2_is_fma_r
      //   Payload (unreset): p1_s1_w_r, p2_s2_w_r, stage metadata (fmt3/pc/rm/id)
      localparam int unsigned CVT_PACK_W = USE_FP80 ? SIG_W : 64;

      logic                       p1_valid_r, p1_is_fma_r;
      logic                       p2_valid_r, p2_is_fma_r;
      fma_s1_w_t                  p1_s1_w_r;
      fma_s2_w_t                  p2_s2_w_r;
      logic [2:0]                 p1_fmt3_r, p2_fmt3_r;
      logic [1:0]                 p1_pc_r,   p2_pc_r;
      logic                       p1_cc_en_r, p2_cc_en_r;
      logic [2:0]                 p1_rm_r,   p2_rm_r;
      logic [FPU_ROB_INDEX_W-1:0] p1_rob_r,  p2_rob_r;
      logic [FPU_ROB_GEN_W-1:0]   p1_gen_r,  p2_gen_r;
      logic [FPU_UOP_INDEX_W-1:0] p1_uop_r,  p2_uop_r;
      logic [15:0]                res_hi16_r;
      logic [3:0]                 res_cc_r;

      logic p1_pflush_c, p2_pflush_c;
      logic p1_live_c, p2_live_c, res_live_c, ds_live_c;
      logic res_can_accept_c, p2_can_accept_c, p1_can_accept_c;
      logic accept_pipe_c, accept_ds_c;
      logic p1_to_p2_c, ds_to_p2_c, p2_to_res_c;

      assign p1_pflush_c = p1_valid_r && fpu_rob_younger(p1_rob_r);
      assign p2_pflush_c = p2_valid_r && fpu_rob_younger(p2_rob_r);

      assign res_live_c = res_valid_r && !res_pflush_c;
      assign p2_live_c  = p2_valid_r  && !p2_pflush_c;
      assign p1_live_c  = p1_valid_r  && !p1_pflush_c;
      assign ds_live_c  = ds_active_c && !ds_pflush_c;

      assign res_can_accept_c = !res_live_c || res_ready_i;
      assign p2_can_accept_c  = !p2_live_c  || res_can_accept_c;
      assign p1_can_accept_c  = !p1_live_c  || p2_can_accept_c;

      assign req_ready_o = !ds_active_c && p1_can_accept_c && !flush_cancel && !pflush_valid_i;
      assign o_busy      = p1_valid_r || p2_valid_r || res_valid_r || ds_active_c;

      assign accept_pipe_c = accept_fire_c && !op_is_div_w_c && !op_is_sqrt_w_c;
      assign accept_ds_c   = accept_fire_c && (op_is_div_w_c || op_is_sqrt_w_c);
      assign p1_to_p2_c    = p1_live_c && p2_can_accept_c;
      assign ds_to_p2_c    = ds_live_c && (div_done_w_c || sqrt_done_w_c) && !p1_live_c && p2_can_accept_c;
      assign p2_to_res_c   = p2_live_c && res_can_accept_c;

      // Stage 2 & Stage 3 datapath bindings (strictly register-bounded!).
      assign fma_s2_w_in_c     = p1_s1_w_r;
      assign s3_in_w_c         = p2_s2_w_r;
      assign s3_is_fma_w_c     = p2_is_fma_r;
      assign s3_fc3_w_c        = p2_fmt3_r;
      assign s3_pc_w_c         = p2_pc_r;
      assign s3_rm_w_c         = p2_rm_r;
      assign s3_fp80_cc_en_w_c = p2_cc_en_r;
      assign res_hi16_out_c    = USE_FP80 ? res_hi16_r : 16'd0;
      assign res_cc_out_c      = USE_FP80 ? res_cc_r   : 4'd0;

      // Pack CVT/FROUND/FRNDINT/FSCALE or fast-op payload into `fma_s1_w_t` (zero extra FFs!).
      fma_s1_w_t p1_s1_w_load_c;
      always_comb begin : p1_payload_mux
        if (op_uses_fma_w_c) begin
          p1_s1_w_load_c = fma_s1_w_comb;
        end else if (op_uses_rnd_pipe_w_c) begin
          p1_s1_w_load_c                    = '0;
          p1_s1_w_load_c.special            = cvt_rnd_prep_w_c.special;
          p1_s1_w_load_c.sp_bits            = cvt_rnd_prep_w_c.sp_bits;
          p1_s1_w_load_c.sp_hi16            = cvt_rnd_prep_w_c.sp_hi16;
          p1_s1_w_load_c.sp_cc              = cvt_rnd_prep_w_c.sp_cc;
          p1_s1_w_load_c.sp_flags           = cvt_rnd_prep_w_c.sp_flags;
          p1_s1_w_load_c.p_sign             = cvt_rnd_prep_w_c.sign_res;
          p1_s1_w_load_c.e_p_base           = cvt_rnd_prep_w_c.t_s;
          p1_s1_w_load_c.pa[CVT_PACK_W-1:0] = cvt_rnd_prep_w_c.sum[CVT_PACK_W-1:0];
          p1_s1_w_load_c.pa[CVT_PACK_W]     = cvt_rnd_prep_w_c.sticky;
          p1_s1_w_load_c.pa[CVT_PACK_W + 1] = cvt_rnd_prep_w_c.nx_ovr;
          p1_s1_w_load_c.pa[CVT_PACK_W + 2] = cvt_rnd_prep_w_c.nx_val;
          p1_s1_w_load_c.pa[CVT_PACK_W + 3] = cvt_needs_norm_w_c;
          p1_s1_w_load_c.pa[CVT_PACK_W + 4] = cvt_rnd_prep_w_c.c1_ovr;
          p1_s1_w_load_c.pa[CVT_PACK_W + 5] = cvt_rnd_prep_w_c.c1_val;
        end else begin
          p1_s1_w_load_c          = '0;
          p1_s1_w_load_c.special  = 1'b1;
          p1_s1_w_load_c.sp_bits  = fast_res_w_c.bits;
          p1_s1_w_load_c.sp_hi16  = fast_res_w_c.hi16;
          p1_s1_w_load_c.sp_cc    = fast_res_w_c.cc;
          p1_s1_w_load_c.sp_flags = {fast_res_w_c.nv, fast_res_w_c.dz, fast_res_w_c.of,
                                     fast_res_w_c.uf, fast_res_w_c.nx};
        end
      end

      // Unpack non-FMA payload from `p1_s1_w_r` directly into `p2_s2_w_r` (bypasses FMA S2).
      fma_s2_w_t p2_rnd_unpack_c;
      always_comb begin : p2_unpack_mux
        p2_rnd_unpack_c                     = '0;
        p2_rnd_unpack_c.special             = p1_s1_w_r.special;
        p2_rnd_unpack_c.sp_bits             = p1_s1_w_r.sp_bits;
        p2_rnd_unpack_c.sp_hi16             = p1_s1_w_r.sp_hi16;
        p2_rnd_unpack_c.sp_cc               = p1_s1_w_r.sp_cc;
        p2_rnd_unpack_c.sp_flags            = p1_s1_w_r.sp_flags;
        p2_rnd_unpack_c.sign_res            = p1_s1_w_r.p_sign;
        p2_rnd_unpack_c.t_s                 = p1_s1_w_r.e_p_base;
        p2_rnd_unpack_c.sum[CVT_PACK_W-1:0] = p1_s1_w_r.pa[CVT_PACK_W-1:0];
        p2_rnd_unpack_c.sticky              = p1_s1_w_r.pa[CVT_PACK_W];
        p2_rnd_unpack_c.nx_ovr              = p1_s1_w_r.pa[CVT_PACK_W + 1];
        p2_rnd_unpack_c.nx_val              = p1_s1_w_r.pa[CVT_PACK_W + 2];
        p2_rnd_unpack_c.c1_ovr              = p1_s1_w_r.pa[CVT_PACK_W + 4];
        p2_rnd_unpack_c.c1_val              = p1_s1_w_r.pa[CVT_PACK_W + 5];
      end

      // Control / valid / counter registers (cleanly reset).
      always_ff @(posedge clk_i) begin : pipe_ctrl
        if (rst_i) begin
          p1_valid_r   <= 1'b0;
          p1_is_fma_r  <= 1'b0;
          p2_valid_r   <= 1'b0;
          p2_is_fma_r  <= 1'b0;
          res_valid_r  <= 1'b0;
          ds_state_r   <= DS_IDLE;
          lat_r        <= 8'd0;
          iter_r       <= 7'd0;
          ds_special_r <= 1'b0;
          accepted_r   <= 32'd0;
          completed_r  <= 32'd0;
          cancelled_r  <= 32'd0;
          killed_r     <= 32'd0;
        end else if (flush_cancel) begin
          cancelled_r  <= cancelled_r + {31'd0, p1_valid_r} + {31'd0, p2_valid_r} +
                                        {31'd0, res_valid_r} + {31'd0, ds_active_c};
          if (res_valid_r) killed_r <= killed_r + 32'd1;
          p1_valid_r   <= 1'b0;
          p1_is_fma_r  <= 1'b0;
          p2_valid_r   <= 1'b0;
          p2_is_fma_r  <= 1'b0;
          res_valid_r  <= 1'b0;
          ds_state_r   <= DS_IDLE;
          iter_r       <= 7'd0;
          ds_special_r <= 1'b0;
        end else begin
          // Partial flush accounting
          if (p1_pflush_c || p2_pflush_c || res_pflush_c || ds_pflush_c) begin
            cancelled_r <= cancelled_r + {31'd0, p1_pflush_c} + {31'd0, p2_pflush_c} +
                                         {31'd0, res_pflush_c} + {31'd0, ds_pflush_c};
            if (res_pflush_c) killed_r <= killed_r + 32'd1;
          end

          // Completion accounting
          if (res_live_c && res_ready_i) begin
            completed_r <= completed_r + 32'd1;
          end

          // Admission accounting & declared latency
          if (accept_fire_c) begin
            accepted_r <= accepted_r + 32'd1;
            if (int_is_div_c) begin
              lat_r <= fast_div_eff_c ? FPU_LAT_INT_DIV_R4 : FPU_LAT_INT_DIV_R2;
            end else if (op_is_div_w_c) begin
              lat_r <= fp80_en_eff_c
                       ? (fast_div_eff_c ? FPU_LAT_FP80_DIV_R4 : FPU_LAT_FP80_DIV_R2)
                       : (fast_div_eff_c ? FPU_LAT_DIV_R4      : FPU_LAT_DIV);
            end else if (op_is_sqrt_w_c) begin
              lat_r <= fp80_en_eff_c
                       ? (fast_div_eff_c ? FPU_LAT_FP80_SQRT_R4 : FPU_LAT_FP80_SQRT_R2)
                       : (fast_div_eff_c ? FPU_LAT_SQRT_R4      : FPU_LAT_SQRT_P1);
            end else begin
              lat_r <= FPU_LAT_PIPE3;
            end
          end

          // Stage 3 -> res valid
          if (p2_to_res_c) begin
            res_valid_r <= 1'b1;
          end else if (res_can_accept_c) begin
            res_valid_r <= 1'b0;
          end

          // Stage 2 valid
          if (p1_to_p2_c) begin
            p2_valid_r  <= 1'b1;
            p2_is_fma_r <= p1_is_fma_r ? !p1_s1_w_r.is_int_mul : p1_s1_w_r.pa[CVT_PACK_W + 3];
          end else if (ds_to_p2_c) begin
            p2_valid_r  <= 1'b1;
            p2_is_fma_r <= 1'b0;
          end else if (p2_can_accept_c) begin
            p2_valid_r  <= 1'b0;
          end

          // Stage 1 valid
          if (accept_pipe_c) begin
            p1_valid_r  <= 1'b1;
            p1_is_fma_r <= op_uses_fma_w_c;
          end else if (p1_can_accept_c) begin
            p1_valid_r  <= 1'b0;
          end

          // Shared DIV/SQRT FSM
          if (accept_ds_c) begin
            ds_state_r   <= op_is_div_w_c ? DS_DIV : DS_SQRT;
            iter_r       <= 7'd0;
            ds_special_r <= ds_prep_w_c.special;
          end else if (ds_pflush_c || ds_to_p2_c) begin
            ds_state_r   <= DS_IDLE;
            iter_r       <= 7'd0;
            ds_special_r <= 1'b0;
          end else if (ds_live_c && !(div_done_w_c || sqrt_done_w_c)) begin
            iter_r <= iter_r + 7'd1;
          end
        end
      end

      // Bulk datapath / pipeline payload registers (no reset, written before read).
      always_ff @(posedge clk_i) begin : pipe_dp_payload
        if (accept_pipe_c) begin
          p1_s1_w_r  <= p1_s1_w_load_c;
          p1_fmt3_r  <= dst_fmt3_c;
          p1_pc_r    <= fp80_pc_eff_c;
          p1_cc_en_r <= fp80_cc_en_c;
          p1_rm_r    <= req_rm_i;
          p1_rob_r   <= req_rob_index_i;
          p1_gen_r   <= req_rob_gen_i;
          p1_uop_r   <= req_uop_index_i;
        end

        if (p1_to_p2_c) begin
          p2_s2_w_r  <= p1_is_fma_r ? fma_s2_w_comb : p2_rnd_unpack_c;
          p2_fmt3_r  <= p1_fmt3_r;
          p2_pc_r    <= p1_pc_r;
          p2_cc_en_r <= p1_cc_en_r;
          p2_rm_r    <= p1_rm_r;
          p2_rob_r   <= p1_rob_r;
          p2_gen_r   <= p1_gen_r;
          p2_uop_r   <= p1_uop_r;
        end else if (ds_to_p2_c) begin
          p2_s2_w_r  <= ds_rnd_prep_w_c;
          p2_fmt3_r  <= ds_fmt3_r;
          p2_pc_r    <= ds_pc_r;
          p2_cc_en_r <= ds_fp80_cc_en_r;
          p2_rm_r    <= ds_rm_r;
          p2_rob_r   <= ds_rob_r;
          p2_gen_r   <= ds_gen_r;
          p2_uop_r   <= ds_uop_r;
        end

        if (p2_to_res_c) begin
          res_data_r  <= s3_res_w_c.bits;
          res_hi16_r  <= s3_res_w_c.hi16;
          res_cc_r    <= s3_res_w_c.cc;
          res_flags_r <= {s3_res_w_c.nv, s3_res_w_c.dz, s3_res_w_c.of,
                          s3_res_w_c.uf, s3_res_w_c.nx};
          res_rob_r   <= p2_rob_r;
          res_gen_r   <= p2_gen_r;
          res_uop_r   <= p2_uop_r;
        end

        if (accept_ds_c) begin
          ds_fmt3_r          <= dst_fmt3_c;
          ds_pc_r            <= fp80_pc_eff_c;
          ds_is_fp80_r       <= fp80_en_eff_c;
          ds_fp80_cc_en_r    <= fp80_cc_en_c;
          ds_is_int_r        <= int_is_div_c;
          ds_int_is_rem_r    <= (req_int_borrow_op_i == mosaic_pkg::MD_REM) ||
                                (req_int_borrow_op_i == mosaic_pkg::MD_REMU);
          ds_int_w_r         <= req_iw_i;
          ds_int_rneg_r      <= ds_prep_w_c.r_neg;
          ds_rm_r            <= req_rm_i;
          ds_rob_r           <= req_rob_index_i;
          ds_gen_r           <= req_rob_gen_i;
          ds_uop_r           <= req_uop_index_i;
          ds_sign_r          <= ds_prep_w_c.sign;
          ds_qlead_r         <= ds_prep_w_c.qlead;
          ds_tail_nz_r       <= 1'b0;
          ds_rem_w_r         <= ds_prep_w_c.rem_init;
          ds_quot_w_r        <= ds_prep_w_c.quot_init;
          ds_aux_w_r         <= ds_prep_w_c.aux_init;
          ds_exp_w_r         <= ds_prep_w_c.exp_init;
          ds_special_bits_r  <= ds_prep_w_c.result.bits;
          ds_special_hi16_r  <= ds_prep_w_c.result.hi16;
          ds_special_cc_r    <= ds_prep_w_c.result.cc;
          ds_special_flags_r <= {ds_prep_w_c.result.nv, ds_prep_w_c.result.dz,
                                 ds_prep_w_c.result.of, ds_prep_w_c.result.uf,
                                 ds_prep_w_c.result.nx};
        end else if (ds_live_c && !(div_done_w_c || sqrt_done_w_c)) begin
          ds_rem_w_r   <= ds_rem_w_n_c;
          ds_quot_w_r  <= ds_quot_w_n_c;
          ds_aux_w_r   <= ds_aux_w_n_c;
          ds_tail_nz_r <= ds_tail_nz_n_c;
        end
      end
    end else begin : g_legacy1
      // Legacy 1/66/58-cycle mode: zero intermediate FMA pipeline FFs, exact
      // same single shared datapath & rounder.
      logic        ds_live_c, res_live_c;
      logic [15:0] res_hi16_r;
      logic [3:0]  res_cc_r;

      assign ds_live_c      = ds_active_c && !ds_pflush_c;
      assign res_live_c     = res_valid_r && !res_pflush_c;
      assign req_ready_o    = !ds_active_c && (!res_live_c || res_ready_i) &&
                              !flush_cancel && !pflush_valid_i;
      assign o_busy         = res_valid_r || ds_active_c;
      assign fma_s2_w_in_c  = fma_s1_w_comb;
      assign res_hi16_out_c = USE_FP80 ? res_hi16_r : 16'd0;
      assign res_cc_out_c   = USE_FP80 ? res_cc_r   : 4'd0;

      always_comb begin : leg_rnd_mux
        if (ds_active_c) begin
          s3_in_w_c         = ds_rnd_prep_w_c;
          s3_is_fma_w_c     = 1'b0;
          s3_fc3_w_c        = ds_fmt3_r;
          s3_pc_w_c         = ds_pc_r;
          s3_rm_w_c         = ds_rm_r;
          s3_fp80_cc_en_w_c = ds_fp80_cc_en_r;
        end else if (op_uses_fma_w_c) begin
          s3_in_w_c         = fma_s2_w_comb;
          s3_is_fma_w_c     = !int_is_mul_c;
          s3_fc3_w_c        = dst_fmt3_c;
          s3_pc_w_c         = fp80_pc_eff_c;
          s3_rm_w_c         = req_rm_i;
          s3_fp80_cc_en_w_c = fp80_cc_en_c;
        end else begin
          s3_in_w_c         = cvt_rnd_prep_w_c;
          s3_is_fma_w_c     = cvt_needs_norm_w_c;
          s3_fc3_w_c        = dst_fmt3_c;
          s3_pc_w_c         = fp80_pc_eff_c;
          s3_rm_w_c         = req_rm_i;
          s3_fp80_cc_en_w_c = fp80_cc_en_c;
        end
      end

      always_ff @(posedge clk_i) begin : leg_ctrl
        if (rst_i) begin
          ds_state_r   <= DS_IDLE;
          res_valid_r  <= 1'b0;
          lat_r        <= 8'd0;
          iter_r       <= 7'd0;
          ds_special_r <= 1'b0;
          accepted_r   <= 32'd0;
          completed_r  <= 32'd0;
          cancelled_r  <= 32'd0;
          killed_r     <= 32'd0;
        end else if (flush_cancel) begin
          cancelled_r  <= cancelled_r + {31'd0, res_valid_r} + {31'd0, ds_active_c};
          if (res_valid_r) killed_r <= killed_r + 32'd1;
          ds_state_r   <= DS_IDLE;
          res_valid_r  <= 1'b0;
          iter_r       <= 7'd0;
          ds_special_r <= 1'b0;
        end else begin
          if (res_pflush_c || ds_pflush_c) begin
            cancelled_r <= cancelled_r + {31'd0, res_pflush_c} + {31'd0, ds_pflush_c};
            if (res_pflush_c) killed_r <= killed_r + 32'd1;
          end

          if (res_live_c && res_ready_i) begin
            completed_r <= completed_r + 32'd1;
            if (!req_valid_i) res_valid_r <= 1'b0;
          end else if (res_pflush_c) begin
            res_valid_r <= 1'b0;
          end

          if (accept_fire_c) begin
            accepted_r <= accepted_r + 32'd1;
            if (int_is_div_c) begin
              ds_state_r   <= DS_DIV;
              iter_r       <= 7'd0;
              ds_special_r <= ds_prep_w_c.special;
              lat_r        <= fast_div_eff_c ? 8'd33 : 8'd65;
              res_valid_r  <= 1'b0;
            end else if (op_is_div_w_c) begin
              ds_state_r   <= DS_DIV;
              iter_r       <= 7'd0;
              ds_special_r <= ds_prep_w_c.special;
              lat_r        <= fp80_en_eff_c
                              ? (fast_div_eff_c ? 8'd34 : 8'd67)
                              : (fast_div_eff_c ? 8'd29 : FPU_LAT_DIV);
              res_valid_r  <= 1'b0;
            end else if (op_is_sqrt_w_c) begin
              ds_state_r   <= DS_SQRT;
              iter_r       <= 7'd0;
              ds_special_r <= ds_prep_w_c.special;
              lat_r        <= fp80_en_eff_c
                              ? (fast_div_eff_c ? 8'd35 : 8'd68)
                              : (fast_div_eff_c ? 8'd30 : FPU_LAT_SQRT);
              res_valid_r  <= 1'b0;
            end else begin
              ds_state_r   <= DS_IDLE;
              lat_r        <= FPU_LAT_FAST;
              res_valid_r  <= 1'b1;
            end
          end else if (ds_pflush_c) begin
            ds_state_r   <= DS_IDLE;
            iter_r       <= 7'd0;
            ds_special_r <= 1'b0;
          end else if (ds_live_c) begin
            if (div_done_w_c || sqrt_done_w_c) begin
              ds_state_r   <= DS_IDLE;
              res_valid_r  <= 1'b1;
            end else begin
              iter_r <= iter_r + 7'd1;
            end
          end
        end
      end

      // Bulk datapath payload registers (no reset, written before read).
      always_ff @(posedge clk_i) begin : leg_dp_payload
        if (accept_fire_c) begin
          if (op_is_div_w_c || op_is_sqrt_w_c) begin
            ds_fmt3_r          <= dst_fmt3_c;
            ds_pc_r            <= fp80_pc_eff_c;
            ds_is_fp80_r       <= fp80_en_eff_c;
            ds_fp80_cc_en_r    <= fp80_cc_en_c;
            ds_is_int_r        <= int_is_div_c;
            ds_int_is_rem_r    <= (req_int_borrow_op_i == mosaic_pkg::MD_REM) ||
                                  (req_int_borrow_op_i == mosaic_pkg::MD_REMU);
            ds_int_w_r         <= req_iw_i;
            ds_int_rneg_r      <= ds_prep_w_c.r_neg;
            ds_rm_r            <= req_rm_i;
            ds_rob_r           <= req_rob_index_i;
            ds_gen_r           <= req_rob_gen_i;
            ds_uop_r           <= req_uop_index_i;
            ds_sign_r          <= ds_prep_w_c.sign;
            ds_qlead_r         <= ds_prep_w_c.qlead;
            ds_tail_nz_r       <= 1'b0;
            ds_rem_w_r         <= ds_prep_w_c.rem_init;
            ds_quot_w_r        <= ds_prep_w_c.quot_init;
            ds_aux_w_r         <= ds_prep_w_c.aux_init;
            ds_exp_w_r         <= ds_prep_w_c.exp_init;
            ds_special_bits_r  <= ds_prep_w_c.result.bits;
            ds_special_hi16_r  <= ds_prep_w_c.result.hi16;
            ds_special_cc_r    <= ds_prep_w_c.result.cc;
            ds_special_flags_r <= {ds_prep_w_c.result.nv, ds_prep_w_c.result.dz,
                                   ds_prep_w_c.result.of, ds_prep_w_c.result.uf,
                                   ds_prep_w_c.result.nx};
          end else begin
            res_data_r  <= fast_res_w_c.bits;
            res_hi16_r  <= fast_res_w_c.hi16;
            res_cc_r    <= fast_res_w_c.cc;
            res_flags_r <= {fast_res_w_c.nv, fast_res_w_c.dz, fast_res_w_c.of,
                            fast_res_w_c.uf, fast_res_w_c.nx};
            res_rob_r   <= req_rob_index_i;
            res_gen_r   <= req_rob_gen_i;
            res_uop_r   <= req_uop_index_i;
          end
        end else if (ds_live_c) begin
          if (div_done_w_c || sqrt_done_w_c) begin
            res_data_r  <= s3_res_w_c.bits;
            res_hi16_r  <= s3_res_w_c.hi16;
            res_cc_r    <= s3_res_w_c.cc;
            res_flags_r <= {s3_res_w_c.nv, s3_res_w_c.dz, s3_res_w_c.of,
                            s3_res_w_c.uf, s3_res_w_c.nx};
            res_rob_r   <= ds_rob_r;
            res_gen_r   <= ds_gen_r;
            res_uop_r   <= ds_uop_r;
          end else begin
            ds_rem_w_r   <= ds_rem_w_n_c;
            ds_quot_w_r  <= ds_quot_w_n_c;
            ds_aux_w_r   <= ds_aux_w_n_c;
            ds_tail_nz_r <= ds_tail_nz_n_c;
          end
        end
      end
    end
  endgenerate

endmodule : mosaic_fpu

`resetall
`default_nettype wire
