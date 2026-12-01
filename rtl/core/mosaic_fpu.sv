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
    // High-Fmax 6-stage II=1 pipelined FMA (p0 unpack -> p1 53x53 mul ->
    // p2a 108b align -> p2b 109b add -> p3 109b norm -> res round/pack) for
    // mosaic_vpu_pipe128; default 0 preserves exact 3-cycle PIPE_FMA=1 latency.
    parameter bit          PIPE_FMA_DEEP = 1'b0,
    // ROB entry count for per-stage partial flush distance checks.
    parameter int unsigned ROB_N         = (1 << FPU_ROB_INDEX_W)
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
    input  logic [$clog2(ROB_N + 1)-1:0] pflush_keep_i   = '0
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
  /* verilator lint_on UNUSEDSIGNAL */

  // ==========================================================================
  // Unified Datapath Wiring & Elastic II=1 3-Stage Pipeline / Legacy FSM
  // ==========================================================================
  localparam int unsigned FPU_PFLUSH_OCC_W = $clog2(ROB_N + 1);

  function automatic logic fpu_rob_younger(input logic [FPU_ROB_INDEX_W-1:0] idx);
    logic [FPU_PFLUSH_OCC_W-1:0] dist_v;
    if (idx >= pflush_head_i) begin
      dist_v = FPU_PFLUSH_OCC_W'(idx) - FPU_PFLUSH_OCC_W'(pflush_head_i);
    end else begin
      dist_v = (FPU_PFLUSH_OCC_W'(ROB_N) - FPU_PFLUSH_OCC_W'(pflush_head_i)) +
               FPU_PFLUSH_OCC_W'(idx);
    end
    fpu_rob_younger = pflush_valid_i && (dist_v >= pflush_keep_i);
  endfunction

  typedef enum logic [1:0] {
    DS_IDLE = 2'd0,
    DS_DIV  = 2'd1,
    DS_SQRT = 2'd2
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

  // Shared DIV/SQRT working datapath + metadata registers (unreset).
  logic [1:0]                 ds_fmt_r;
  logic [2:0]                 ds_rm_r;
  logic [FPU_ROB_INDEX_W-1:0] ds_rob_r;
  logic [FPU_ROB_GEN_W-1:0]   ds_gen_r;
  logic [FPU_UOP_INDEX_W-1:0] ds_uop_r;
  logic [63:0]                ds_special_bits_r;
  logic [4:0]                 ds_special_flags_r;
  logic                       ds_sign_r;
  logic                       ds_qlead_r;
  logic                       ds_tail_nz_r;
  logic [57:0]                ds_rem_r;
  logic [56:0]                ds_quot_r;
  logic [53:0]                ds_aux_r;
  logic signed [13:0]         ds_exp_r;

  // --------------------------------------------------- format & op decode
  logic [1:0] op_fmt_c, src_fmt_c, dst_fmt_c;
  logic       op_is_addsub_c, op_is_mul_c, op_is_fma4_c, op_uses_fma_c;
  logic       op_is_div_c, op_is_sqrt_c;
  logic       op_is_cvt_if_c, op_is_cvt_ff_c, op_is_round_c, op_uses_rnd_pipe_c;
  logic       op_is_cvtmod_c;
  logic       fma_neg_p_c, fma_neg_c_c;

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

  // ------------------------------------------------ 3 shared unpackers total
  logic [63:0] c_in_c;
  assign c_in_c = (op_is_fma4_c && MutFmaRs3Ignored) ? 64'd0 : req_c_i;

  fp_unpack_t ua_c, ub_c, uc_c;
  assign ua_c = fpuc_unpack(req_a_i, src_fmt_c);
  // All cross-format conversions (where src_fmt_c != op_fmt_c) are unary on `a`,
  // so `b` and `c` unpack directly from `op_fmt_c` (shaves fpuc_src_fmt + cuts fanout 3x!).
  assign ub_c = fpuc_unpack(req_b_i, op_fmt_c);
  assign uc_c = fpuc_unpack(c_in_c,  op_fmt_c);

  // FMA operand routing: FADD/FSUB routes a*1.0 +/- b; FMUL routes a*b + 0.
  /* verilator lint_off UNUSEDSIGNAL */
  fp_unpack_t  fma_ub_c, fma_uc_c;
  logic [63:0] fma_c_raw_c;
  /* verilator lint_on UNUSEDSIGNAL */
  always_comb begin
    if (op_is_addsub_c) begin
      fma_ub_c      = '0;
      fma_ub_c.mant = {1'b1, 52'd0}; // exact +1.0
      fma_uc_c      = ub_c;
      fma_c_raw_c   = req_b_i;
    end else begin
      fma_ub_c      = ub_c;
      fma_uc_c      = uc_c;
      fma_c_raw_c   = c_in_c;
    end
  end

  // ----------------------------------------------- Stage 1 shared inputs
  // In standard modes (PIPE_FMA_DEEP=0), s1_*_c connect directly to unpack/req
  // (0 extra gates). In PIPE_FMA_DEEP=1, s1_*_c are driven by p0_*_r FFs so
  // fpuc_unpack (p0) and 53x53 mul / fp_fi_shared_u / fast_res (p1) run in
  // separate balanced high-Fmax stages with ZERO duplicate hardware.
  /* verilator lint_off UNUSEDSIGNAL */
  fp_unpack_t         s1_ua_c, s1_ub_c, s1_fma_ub_c, s1_fma_uc_c;
  logic [63:0]        s1_a_c, s1_b_c, s1_fma_c_raw_c;
  mosaic_pkg::fp_op_e s1_op_c;
  logic               s1_fmt_s_c, s1_ext_en_c, s1_iw_c, s1_is_c;
  logic [1:0]         s1_src_fmt_c, s1_dst_fmt_c, s1_op_fmt_c;
  logic [2:0]         s1_rm_c;
  logic               s1_fma_neg_p_c, s1_fma_neg_c_c;
  logic               s1_op_is_addsub_c, s1_op_is_mul_c;
  logic               s1_op_is_cvt_if_c, s1_op_is_round_c, s1_op_is_cvtmod_c;

  // FMA Stage 1 (ONE single 53x53 mul across ALL modes!)
  fma_s1_t fma_s1_comb;
  assign fma_s1_comb = fp_fma_stage1(
      s1_ua_c, s1_fma_ub_c, s1_fma_uc_c, s1_a_c, s1_fma_c_raw_c,
      s1_dst_fmt_c, s1_rm_c, s1_fma_neg_p_c, s1_fma_neg_c_c,
      s1_op_is_addsub_c, s1_op_is_mul_c
  );

  // FMA Stage 2 (standard 1/3-stage modes; guarded so PIPE_FMA_DEEP=1 has ONLY ONE
  // 108-bit alignment shifter and ONE 109-bit adder across the entire module).
  fma_s1_t fma_s2_in_c;
  fma_s2_t fma_s2_comb;
  /* verilator lint_on UNUSEDSIGNAL */
  generate
    if (!(PIPE_FMA && PIPE_FMA_DEEP)) begin : g_fma_s2_std
      assign s1_ua_c           = ua_c;
      assign s1_ub_c           = ub_c;
      assign s1_fma_ub_c       = fma_ub_c;
      assign s1_fma_uc_c       = fma_uc_c;
      assign s1_a_c            = req_a_i;
      assign s1_b_c            = req_b_i;
      assign s1_fma_c_raw_c    = fma_c_raw_c;
      assign s1_op_c           = req_op_i;
      assign s1_fmt_s_c        = req_fmt_i;
      assign s1_ext_en_c       = req_fmt_ext_en_i;
      assign s1_iw_c           = req_iw_i;
      assign s1_is_c           = req_is_i;
      assign s1_src_fmt_c      = src_fmt_c;
      assign s1_dst_fmt_c      = dst_fmt_c;
      assign s1_op_fmt_c       = op_fmt_c;
      assign s1_rm_c           = req_rm_i;
      assign s1_fma_neg_p_c    = fma_neg_p_c;
      assign s1_fma_neg_c_c    = fma_neg_c_c;
      assign s1_op_is_addsub_c = op_is_addsub_c;
      assign s1_op_is_mul_c    = op_is_mul_c;
      assign s1_op_is_cvt_if_c = op_is_cvt_if_c;
      assign s1_op_is_round_c  = op_is_round_c;
      assign s1_op_is_cvtmod_c = op_is_cvtmod_c;
      assign fma_s2_comb       = fp_fma_stage2(fma_s2_in_c);
    end else begin : g_fma_s2_deep_stub
      assign fma_s2_comb = '0;
    end
  endgenerate

  // ----------------------------------------------- Shared FP->Int & FROUND prep
  // Guarded so PIPE_FMA_DEEP=1 uses its 2-stage p1(shift)->p2a(round/clamp) split
  // with ZERO duplicate 56-bit shifters or 65-bit adders!
  /* verilator lint_off UNUSEDSIGNAL */
  fp_fi_shared_t fi_shared_c;
  /* verilator lint_on UNUSEDSIGNAL */
  generate
    if (!(PIPE_FMA && PIPE_FMA_DEEP)) begin : g_fi_std
      assign fi_shared_c = fp_fi_shared_u(
          s1_ua_c, s1_src_fmt_c, s1_rm_c, s1_iw_c, s1_is_c, s1_op_is_cvtmod_c
      );
    end else begin : g_fi_deep_stub
      assign fi_shared_c = '0;
    end
  endgenerate

  // ----------------------------------------------- Shared CVT_IF / CVT_FF / FROUND -> rounder prep
  // Reuses Stage 3's existing `lzc109 + 109-bit left normalizer` for int->fp
  // and fround magnitudes (`sum = {45'd0, int_mag}`, `t_s = 107`), removing
  // the redundant LZC64 + 64-bit barrel shifter from Stage 1's critical path!
  /* verilator lint_off UNUSEDSIGNAL */
  fma_s2_t cvt_rnd_prep_c;
  /* verilator lint_on UNUSEDSIGNAL */
  logic    cvt_needs_norm_c;
  always_comb begin : cvt_rnd_prep
    logic [63:0] int_src, int_mag;
    logic        int_sign;
    logic        round_nx_v;

    cvt_rnd_prep_c   = '0;
    cvt_needs_norm_c = 1'b0;
    int_src = s1_iw_c ? s1_a_c
                      : (s1_is_c ? {{32{s1_a_c[31]}}, s1_a_c[31:0]}
                                 : {32'd0, s1_a_c[31:0]});
    if (s1_op_is_round_c) begin
      int_sign = s1_ua_c.sign;
      int_mag  = fi_shared_c.round_ip;
    end else if (s1_is_c && int_src[63]) begin
      int_sign = 1'b1;
      int_mag  = (~int_src) + 64'd1;
    end else begin
      int_sign = 1'b0;
      int_mag  = int_src;
    end

    round_nx_v = MutRoundNx ? fi_shared_c.round_inex
                            : ((s1_op_c == mosaic_pkg::FP_ROUNDNX) & fi_shared_c.round_inex);

    if (s1_op_is_cvt_if_c) begin
      if (int_mag == 64'd0) begin
        cvt_rnd_prep_c.special = 1'b1;
        cvt_rnd_prep_c.sp_bits = fpuc_zero(1'b0, s1_dst_fmt_c);
      end else begin
        cvt_needs_norm_c        = 1'b1;
        cvt_rnd_prep_c.sign_res = int_sign;
        cvt_rnd_prep_c.t_s      = 16'sd107;
        cvt_rnd_prep_c.sum      = {45'd0, int_mag};
        cvt_rnd_prep_c.sticky   = 1'b0;
      end
    end else if (s1_op_is_round_c) begin
      if (s1_ua_c.is_nan) begin
        cvt_rnd_prep_c.special  = 1'b1;
        cvt_rnd_prep_c.sp_flags = {s1_ua_c.is_snan, 4'b0000};
        cvt_rnd_prep_c.sp_bits  = fpuc_canon_nan(s1_dst_fmt_c);
      end else if (s1_ua_c.is_zero) begin
        cvt_rnd_prep_c.special = 1'b1;
        cvt_rnd_prep_c.sp_bits = fpuc_zero(s1_ua_c.sign, s1_dst_fmt_c);
      end else if (s1_ua_c.is_inf) begin
        cvt_rnd_prep_c.special = 1'b1;
        cvt_rnd_prep_c.sp_bits = fpuc_inf(s1_ua_c.sign, s1_dst_fmt_c);
      end else if (fi_shared_c.round_pass) begin
        cvt_rnd_prep_c.special = 1'b1;
        cvt_rnd_prep_c.sp_bits = fpuc_with_sign(s1_a_c, s1_ua_c.sign, s1_dst_fmt_c);
      end else if (int_mag == 64'd0) begin
        cvt_rnd_prep_c.special  = 1'b1;
        cvt_rnd_prep_c.sp_flags = {4'b0000, round_nx_v};
        cvt_rnd_prep_c.sp_bits  = fpuc_zero(s1_ua_c.sign, s1_dst_fmt_c);
      end else begin
        cvt_needs_norm_c        = 1'b1;
        cvt_rnd_prep_c.sign_res = s1_ua_c.sign;
        cvt_rnd_prep_c.t_s      = 16'sd107;
        cvt_rnd_prep_c.sum      = {45'd0, int_mag};
        cvt_rnd_prep_c.sticky   = 1'b0;
        cvt_rnd_prep_c.nx_ovr   = 1'b1;
        cvt_rnd_prep_c.nx_val   = round_nx_v;
      end
    end else begin
      // Cross-format FP -> FP conversions (D<->S, H<->S/D, BF16<->S/D)
      if (s1_ua_c.is_nan) begin
        cvt_rnd_prep_c.special  = 1'b1;
        cvt_rnd_prep_c.sp_flags = {s1_ua_c.is_snan, 4'b0000};
        cvt_rnd_prep_c.sp_bits  = fpuc_canon_nan(s1_dst_fmt_c);
      end else if (s1_ua_c.is_inf) begin
        cvt_rnd_prep_c.special = 1'b1;
        cvt_rnd_prep_c.sp_bits = fpuc_inf(s1_ua_c.sign, s1_dst_fmt_c);
      end else if (s1_ua_c.is_zero) begin
        cvt_rnd_prep_c.special = 1'b1;
        cvt_rnd_prep_c.sp_bits = fpuc_zero(s1_ua_c.sign, s1_dst_fmt_c);
      end else begin
        cvt_rnd_prep_c.sign_res  = s1_ua_c.sign;
        cvt_rnd_prep_c.t_s       = fp_sext14(s1_ua_c.exp);
        cvt_rnd_prep_c.sum[55:0] = {s1_ua_c.mant, 3'b000};
        cvt_rnd_prep_c.sticky    = 1'b0;
      end
    end
  end

  // ----------------------------------------------- Shared DIV/SQRT prep & step
  fp_ds_prep_t ds_prep_c;
  assign ds_prep_c = op_is_sqrt_c ? fp_sqrt_prep_u(ua_c, dst_fmt_c)
                                  : fp_div_prep_u(ua_c, ub_c, dst_fmt_c);

  logic fast_div_eff_c;
  assign fast_div_eff_c = FAST_DIV_SQRT && fast_div_en_i;

  // Latency table:
  //   PIPE_FMA=0 (legacy): DIV=66, SQRT=58, all others=1.
  //   PIPE_FMA=1 (II=1 3-stage pipeline):
  //     All non-DIV/SQRT ops = uniform 3 cycles (p1 -> p2 -> res, II=1)
  //     DIV  = 30 cycles (fast Radix-4: 1 accept + 28x2 steps + p2 -> res)
  //            or 66 cycles (legacy 1-step: 1 accept + 64 steps + p2 -> res)
  //     SQRT = 31 cycles (fast Radix-4: 1 accept + 28x2 + 1 step + p2 -> res)
  //            or 59 cycles (legacy 1-step: 1 accept + 57 steps + p2 -> res)
  localparam logic [7:0] FPU_LAT_PIPE3    = 8'd3;
  localparam logic [7:0] FPU_LAT_PIPE7    = 8'd7;
  localparam logic [7:0] FPU_LAT_DIV_R4   = 8'd30;
  localparam logic [7:0] FPU_LAT_DIV_R4D  = 8'd31;
  localparam logic [7:0] FPU_LAT_SQRT_R4  = 8'd31;
  localparam logic [7:0] FPU_LAT_SQRT_R4D = 8'd32;
  localparam logic [7:0] FPU_LAT_SQRT_P1  = 8'd59;

  logic        ds_active_c;
  logic        ds_is_sqrt_c;
  logic        ds_shift_q0_c;
  fp_ds_step_t ds_step0_c;
  logic [57:0] ds_rem_n_c;
  logic [56:0] ds_quot_n_c;
  logic [53:0] ds_aux_n_c;
  logic        ds_tail_nz_n_c;

  assign ds_active_c   = (ds_state_r != DS_IDLE);
  assign ds_is_sqrt_c  = (ds_state_r == DS_SQRT);
  // DIV shifts into ds_quot_r for the first 56 quotient bits only; remaining
  // constant-time steps (56..64 in legacy mode) accumulate tail_nz sticky.
  assign ds_shift_q0_c = ds_is_sqrt_c || fast_div_eff_c || (iter_r < 7'd56);

  // Step 0: ONE shared 60-bit restoring subtractor for both DIV and SQRT.
  assign ds_step0_c = fp_ds_step(ds_is_sqrt_c, ds_shift_q0_c,
                                 ds_rem_r, ds_quot_r, ds_aux_r);

  // Optional Step 1 (Radix-4): second shared 60-bit subtractor when FAST_DIV_SQRT=1.
  generate
    if (FAST_DIV_SQRT) begin : g_ds_r4
      logic        ds_step_2x_c;
      logic        ds_shift_q1_c;
      fp_ds_step_t ds_step1_c;
      // In Radix-4 fast mode: DIV runs 28 cycles x 2 steps = 56 steps (iters 0..27);
      // SQRT runs 28 cycles x 2 steps (iters 0..27) + 1 final single step (iter 28) = 57 steps.
      assign ds_step_2x_c   = fast_div_eff_c && (iter_r < 7'd28);
      assign ds_shift_q1_c  = ds_is_sqrt_c || fast_div_eff_c;
      assign ds_step1_c     = fp_ds_step(ds_is_sqrt_c, ds_shift_q1_c,
                                         ds_step0_c.rem, ds_step0_c.quot, ds_step0_c.aux);
      assign ds_rem_n_c     = ds_step_2x_c ? ds_step1_c.rem  : ds_step0_c.rem;
      assign ds_quot_n_c    = ds_step_2x_c ? ds_step1_c.quot : ds_step0_c.quot;
      assign ds_aux_n_c     = ds_step_2x_c ? ds_step1_c.aux  : ds_step0_c.aux;
      assign ds_tail_nz_n_c = ds_tail_nz_r |
                              ((!ds_is_sqrt_c && !ds_shift_q0_c) ? ds_step0_c.ge : 1'b0) |
                              ((!ds_is_sqrt_c && ds_step_2x_c && !ds_shift_q1_c) ? ds_step1_c.ge : 1'b0);
    end else begin : g_ds_r2
      assign ds_rem_n_c     = ds_step0_c.rem;
      assign ds_quot_n_c    = ds_step0_c.quot;
      assign ds_aux_n_c     = ds_step0_c.aux;
      assign ds_tail_nz_n_c = ds_tail_nz_r |
                              ((!ds_is_sqrt_c && !ds_shift_q0_c) ? ds_step0_c.ge : 1'b0);
    end
  endgenerate

  // Build normalized rounder payload at DIV / SQRT completion.
  /* verilator lint_off UNUSEDSIGNAL */
  fma_s2_t ds_rnd_prep_c;
  /* verilator lint_on UNUSEDSIGNAL */
  always_comb begin : ds_rnd_prep
    logic [56:0]        q57;
    logic signed [15:0] dexp;
    logic               rem_nz, div_st, sqrt_st;
    ds_rnd_prep_c          = '0;
    q57                    = 57'd0;
    dexp                   = 16'sd0;
    div_st                 = 1'b0;
    sqrt_st                = 1'b0;
    ds_rnd_prep_c.special  = ds_special_r;
    ds_rnd_prep_c.sp_bits  = ds_special_bits_r;
    ds_rnd_prep_c.sp_flags = ds_special_flags_r;
    rem_nz                 = (ds_rem_n_c != 58'd0);

    if (ds_is_sqrt_c) begin
      // Leading 1 of 57-bit integer root is guaranteed at bit 56.
      sqrt_st                  = ds_quot_n_c[0] | (MutSqrtDropRem ? 1'b0 : rem_nz);
      ds_rnd_prep_c.sign_res   = 1'b0;
      ds_rnd_prep_c.t_s        = fp_sext14(ds_exp_r);
      ds_rnd_prep_c.sum[55:0]  = ds_quot_n_c[56:1];
      ds_rnd_prep_c.sticky     = sqrt_st;
    end else begin
      // 57-bit quotient {ds_qlead_r, ds_quot_n_c[55:0]} after >= 56 steps.
      q57    = {ds_qlead_r, ds_quot_n_c[55:0]};
      div_st = (ds_qlead_r ? q57[0] : 1'b0) | ds_tail_nz_n_c | rem_nz;
      dexp   = fp_sext14(ds_exp_r) + (ds_qlead_r ? 16'sd0 : -16'sd1);
      ds_rnd_prep_c.sign_res  = ds_sign_r;
      ds_rnd_prep_c.t_s       = dexp;
      ds_rnd_prep_c.sum[55:0] = ds_qlead_r ? q57[56:1] : q57[55:0];
      ds_rnd_prep_c.sticky    = MutDivDropSticky ? 1'b0 : div_st;
    end
  end

  // ----------------------------------------- SINGLE SHARED ROUNDER STAGE!
  // Only ONE `fpuc_round_pack` instance exists in the entire module.
  /* verilator lint_off UNUSEDSIGNAL */
  fma_s2_t    s3_in_c;
  /* verilator lint_on UNUSEDSIGNAL */
  logic       s3_is_fma_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [1:0] s3_fc_c;
  logic [2:0] s3_rm_c;
  /* verilator lint_on UNUSEDSIGNAL */

  fma_norm_t          s3_norm_c;
  logic [55:0]        rnd_sig_c;
  logic               rnd_sticky_c;
  logic signed [13:0] rnd_exp_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic               rnd_in_sign_c;
  logic signed [13:0] rnd_in_exp_c;
  logic [55:0]        rnd_in_sig_c;
  logic               rnd_in_sticky_c;
  /* verilator lint_on UNUSEDSIGNAL */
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

  /* verilator lint_off UNUSEDSIGNAL */
  fma_norm_t s3_norm_deep_c;
  /* verilator lint_on UNUSEDSIGNAL */
  generate
    if (!(PIPE_FMA && PIPE_FMA_DEEP)) begin : g_s3_norm_std
      assign s3_norm_c = fp_fma_stage3_norm(s3_in_c);
    end else begin : g_s3_norm_deep_bind
      assign s3_norm_c = s3_norm_deep_c;
    end
  endgenerate
  assign rnd_sig_c    = s3_is_fma_c ? s3_norm_c.sig    : s3_in_c.sum[55:0];
  assign rnd_sticky_c = s3_is_fma_c ? s3_norm_c.sticky : s3_in_c.sticky;
  assign rnd_exp_c    = s3_is_fma_c ? s3_norm_c.exp    : s3_in_c.t_s[13:0];

  // THE SINGLE SHARED `fpuc_round_pack` INSTANCE (or split p3b/res rounder in DEEP mode)!
  /* verilator lint_off UNUSEDSIGNAL */
  fp_round_t rnd_deep_out_c;
  /* verilator lint_on UNUSEDSIGNAL */
  generate
    if (!(PIPE_FMA && PIPE_FMA_DEEP)) begin : g_rnd_std
      assign rnd_out_c = fpuc_round_pack(
          rnd_in_sign_c, rnd_in_exp_c, rnd_in_sig_c, rnd_in_sticky_c, rnd_in_fc_c, rnd_in_rm_c
      );
    end else begin : g_rnd_deep_bind
      assign rnd_out_c = rnd_deep_out_c;
    end
  endgenerate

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

  // ----------------------------------------------- Non-FMA/non-rounding ops
  fp_result_t cmp_minmax_res_c, class_res_c, sgnj_res_c, mv_res_c, fli_res_c;
  fp_result_t rod_res_c, rec7_res_c, rsqrt7_res_c, fast_res_c;

  assign cmp_minmax_res_c = fp_cmp_minmax_u(s1_ua_c, s1_ub_c, s1_a_c, s1_b_c,
                                            s1_dst_fmt_c, s1_op_c, s1_ext_en_c);
  assign class_res_c      = fp_classify_u(s1_ua_c);
  assign sgnj_res_c       = fp_sgnj_u(s1_a_c, s1_b_c, s1_dst_fmt_c, s1_op_c);
  assign mv_res_c         = fp_move_u(s1_a_c, s1_op_fmt_c,
                                      (s1_op_c == mosaic_pkg::FP_MV_X) ||
                                      (s1_op_c == mosaic_pkg::FP_MV_X_H));
  assign fli_res_c        = fp_fli_u(s1_a_c[4:0], s1_dst_fmt_c);
  assign rod_res_c        = fp_cvt_f_f_rod(s1_ua_c, 1'b1);
  assign rec7_res_c       = fp_rec7(s1_ua_c, s1_fmt_s_c, s1_rm_c);
  assign rsqrt7_res_c     = fp_rsqrt7(s1_ua_c, s1_fmt_s_c);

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
      mosaic_pkg::FP_CVT_FI, mosaic_pkg::FP_CVTMOD:
        fast_res_c = fi_shared_c.cvt_res;
      mosaic_pkg::FP_FLI:
        fast_res_c = fli_res_c;
      mosaic_pkg::FP_CVT_F_F_ROD:
        fast_res_c = rod_res_c;
      mosaic_pkg::FP_REC7:
        fast_res_c = rec7_res_c;
      mosaic_pkg::FP_RSQRT7:
        fast_res_c = rsqrt7_res_c;
      default: begin
        if (!PIPE_FMA && (op_uses_fma_c || op_uses_rnd_pipe_c)) begin
          fast_res_c = s3_res_c;
        end else begin
          // Unimplemented opcode marker: canonical quiet NaN with NV set.
          fast_res_c      = '0;
          fast_res_c.bits = fpuc_canon_nan(s1_dst_fmt_c);
          fast_res_c.nv   = 1'b1;
        end
      end
    endcase
  end

  // Terminal iteration counts for DIV and SQRT:
  //   PIPE_FMA=0 (legacy): DIV finishes & packs on iter 64 (66 cyc); SQRT on iter 56 (58 cyc).
  //   PIPE_FMA=1 + fast:   DIV runs 28x2=56 steps (iter 27 -> p2 -> res = 30 cyc);
  //                        SQRT runs 28x2+1=57 steps (iter 28 -> p2 -> res = 31 cyc).
  //   PIPE_FMA=1 + slow:   DIV runs 64x1 steps (iter 63 -> p2 -> res = 66 cyc);
  //                        SQRT runs 57x1 steps (iter 56 -> p2 -> res = 59 cyc).
  logic [6:0] div_last_iter_c, sqrt_last_iter_c;
  assign div_last_iter_c  = fast_div_eff_c ? 7'd27
                                           : (PIPE_FMA ? 7'd63 : 7'(FPU_DIV_STEPS - 1));
  assign sqrt_last_iter_c = fast_div_eff_c ? 7'd28
                                           : 7'(FPU_SQRT_BITS - 1);

  logic div_done_c, sqrt_done_c;
  assign div_done_c  = (ds_state_r == DS_DIV)  && (iter_r == div_last_iter_c);
  assign sqrt_done_c = (ds_state_r == DS_SQRT) && (iter_r == sqrt_last_iter_c);

  logic flush_cancel, res_pflush_c, ds_pflush_c, accept_fire_c;
  assign flush_cancel  = flush_i;
  assign res_pflush_c  = res_valid_r && fpu_rob_younger(res_rob_r);
  assign ds_pflush_c   = ds_active_c && fpu_rob_younger(ds_rob_r);
  assign res_valid_o   = res_valid_r && !flush_cancel && !res_pflush_c;
  assign accept_fire_c = req_valid_i && req_ready_o;

  assign res_data_o       = res_data_r;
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
    if (PIPE_FMA && PIPE_FMA_DEEP) begin : g_pipe7
      // Ultra-high-Fmax 7-stage II=1 lockstep FMA pipeline (Wave 14C-1):
      //   p0  : 3x fpuc_unpack (isolated from 53x53 mul & fp_fi_shared_u)
      //   p1  : ONE 53x53 mul (fp_fma_stage1) || fp_fi_shared_u / cvt / fast_res
      //   p2a : 108-bit alignment right-shifter + op_b pre-invert
      //   p2b : pure FF-to-FF 109-bit add/sub + exact_zero
      //   p3  : 109-bit LZC + barrel left normalizer (shared fp_fma_stage3_norm)
      //   p3b : 56-bit denorm right-shifter + sticky (first half of rounder)
      //   res : 55-bit round increment + exp adjust + pack (second half of rounder)
      //   DIV/SQRT injects directly into p3 (31/32 cycles, zero duplicate units!).
      typedef struct packed {
        logic               special;
        logic [4:0]         sp_flags;
        logic [63:0]        sp_bits;
        logic               sign_res;
        logic signed [15:0] t_s;
        logic [107:0]       op_a;
        logic [107:0]       op_b_eff;
        logic               add_cin;
        logic               eff_sub;
        logic               sticky;
        logic               nx_ovr;
        logic               nx_val;
        logic               needs_norm;
      } fma_s2a_t;

      // Control registers (cleanly reset for slang-tidy [RegisterHasNoReset])
      logic p0_valid_r,  p0_is_fma_r, p0_uses_rnd_r, p0_is_fi_r;
      logic p1_valid_r,  p1_is_fma_r, p1_is_fma_n_r, p1_is_fi_r;
      logic p2a_valid_r, p2a_is_fma_r;
      logic p2b_valid_r, p2b_is_fma_r;
      logic p3_valid_r,  p3b_valid_r;

      // Stage p0 payload registers (clock-only unreset)
      fp_unpack_t         p0_ua_r, p0_ub_r, p0_fma_ub_r, p0_fma_uc_r;
      logic [63:0]        p0_a_r, p0_b_r, p0_fma_c_raw_r;
      logic signed [15:0] p0_ep_base_r;
      mosaic_pkg::fp_op_e p0_op_r;
      logic               p0_fmt_s_r, p0_ext_en_r, p0_iw_r, p0_is_r;
      logic [1:0]         p0_src_fmt_r, p0_dst_fmt_r, p0_op_fmt_r;
      logic               p0_fma_neg_p_r, p0_fma_neg_c_r;
      logic               p0_op_is_addsub_r, p0_op_is_mul_r;
      logic               p0_op_is_cvt_if_r, p0_op_is_round_r, p0_op_is_cvtmod_r;

      // Stage p1..p3b payload registers (clock-only unreset)
      /* verilator lint_off UNUSEDSIGNAL */
      fma_s1_t            p1_s1_r;
      /* verilator lint_on UNUSEDSIGNAL */
      logic               p1_ptop0_r, p1_ptop1_r, p1_eq0_r, p1_eq1_r;
      logic               p1_shovf0_r, p1_shovf1_r;
      logic [6:0]         p1_sh0_r, p1_sh1_r;
      logic signed [15:0] p1_ts0_r, p1_ts1_r;
      fma_s2a_t           p2a_r;
      fma_s2_t            p2b_s2_r;
      logic               p3_special_r, p3_exact_zero_r, p3_sign_r;
      logic               p3_sticky_r,  p3_nx_ovr_r,     p3_nx_val_r;
      logic [63:0]        p3_sp_bits_r;
      logic [4:0]         p3_sp_flags_r;
      logic signed [13:0] p3_exp_r;
      logic [55:0]        p3_sig_r;

      logic               p3b_special_r, p3b_exact_zero_r, p3b_sign_r;
      logic               p3b_is_tiny_r, p3b_nx_ovr_r,     p3b_nx_val_r;
      logic [63:0]        p3b_sp_bits_r;
      logic [4:0]         p3b_sp_flags_r;
      logic [53:0]        p3b_q_r;
      logic               p3b_g_r, p3b_rb_r, p3b_sb_r;
      logic signed [15:0] p3b_exp_base_r;

      logic [1:0]                 p1_fmt_r, p2a_fmt_r, p2b_fmt_r, p3_fmt_r, p3b_fmt_r;
      logic [2:0]                 p0_rm_r,  p1_rm_r,   p2a_rm_r,  p2b_rm_r, p3_rm_r,  p3b_rm_r;
      logic [FPU_ROB_INDEX_W-1:0] p0_rob_r, p1_rob_r,  p2a_rob_r, p2b_rob_r, p3_rob_r, p3b_rob_r;
      logic [FPU_ROB_GEN_W-1:0]   p0_gen_r, p1_gen_r,  p2a_gen_r, p2b_gen_r, p3_gen_r, p3b_gen_r;
      logic [FPU_UOP_INDEX_W-1:0] p0_uop_r, p1_uop_r,  p2a_uop_r, p2b_uop_r, p3_uop_r, p3b_uop_r;

      logic p0_pflush_c, p1_pflush_c, p2a_pflush_c, p2b_pflush_c, p3_pflush_c, p3b_pflush_c;
      logic p0_live_c, p1_live_c, p2a_live_c, p2b_live_c, p3_live_c, p3b_live_c, res_live_c, ds_live_c;
      logic stall_c, accept_pipe_c, accept_ds_c, ds_to_p3_c;
      logic p0_en_c, p1_en_c, p2a_en_c, p2b_en_c, p3_en_c, p3b_en_c, res_en_c;

      assign p0_pflush_c  = p0_valid_r  && fpu_rob_younger(p0_rob_r);
      assign p1_pflush_c  = p1_valid_r  && fpu_rob_younger(p1_rob_r);
      assign p2a_pflush_c = p2a_valid_r && fpu_rob_younger(p2a_rob_r);
      assign p2b_pflush_c = p2b_valid_r && fpu_rob_younger(p2b_rob_r);
      assign p3_pflush_c  = p3_valid_r  && fpu_rob_younger(p3_rob_r);
      assign p3b_pflush_c = p3b_valid_r && fpu_rob_younger(p3b_rob_r);

      assign res_live_c = res_valid_r && !res_pflush_c;
      assign p3b_live_c = p3b_valid_r && !p3b_pflush_c;
      assign p3_live_c  = p3_valid_r  && !p3_pflush_c;
      assign p2b_live_c = p2b_valid_r && !p2b_pflush_c;
      assign p2a_live_c = p2a_valid_r && !p2a_pflush_c;
      assign p1_live_c  = p1_valid_r  && !p1_pflush_c;
      assign p0_live_c  = p0_valid_r  && !p0_pflush_c;
      assign ds_live_c  = ds_active_c && !ds_pflush_c;

      // Single-level lockstep stall breaks the 6-deep can_accept / rob_younger cone!
      assign stall_c     = res_live_c && !res_ready_i;
      assign req_ready_o = !ds_active_c && !stall_c && !flush_cancel && !pflush_valid_i;
      assign o_busy      = p0_valid_r || p1_valid_r || p2a_valid_r || p2b_valid_r ||
                           p3_valid_r || p3b_valid_r || res_valid_r || ds_active_c;

      assign accept_pipe_c = accept_fire_c && !op_is_div_c && !op_is_sqrt_c;
      assign accept_ds_c   = accept_fire_c && (op_is_div_c || op_is_sqrt_c);
      assign ds_to_p3_c    = ds_live_c && (div_done_c || sqrt_done_c) &&
                             !p0_live_c && !p1_live_c && !p2a_live_c && !p2b_live_c && !stall_c;

      // Per-stage independent FF clock-enables (2-gate arrival, low Sky130 DE fanout!)
      assign p0_en_c  = !p0_valid_r  || !stall_c;
      assign p1_en_c  = !p1_valid_r  || !stall_c;
      assign p2a_en_c = !p2a_valid_r || !stall_c;
      assign p2b_en_c = !p2b_valid_r || !stall_c;
      assign p3_en_c  = !p3_valid_r  || !stall_c;
      assign p3b_en_c = !p3b_valid_r || !stall_c;
      assign res_en_c = !res_valid_r || !stall_c;

      // Unused standard S2 input cleanly tied off
      assign fma_s2_in_c = '0;

      // Bind Stage 1 shared units (fp_fma_stage1, fp_fi_shared_u, cvt, fast_op) to p0_*_r
      assign s1_ua_c           = p0_ua_r;
      assign s1_ub_c           = p0_ub_r;
      assign s1_a_c            = p0_a_r;
      assign s1_b_c            = p0_b_r;
      assign s1_op_c           = p0_op_r;
      assign s1_fmt_s_c        = p0_fmt_s_r;
      assign s1_ext_en_c       = p0_ext_en_r;
      assign s1_iw_c           = p0_iw_r;
      assign s1_is_c           = p0_is_r;
      assign s1_src_fmt_c      = p0_src_fmt_r;
      assign s1_dst_fmt_c      = p0_dst_fmt_r;
      assign s1_op_fmt_c       = p0_op_fmt_r;
      assign s1_rm_c           = p0_rm_r;
      assign s1_fma_neg_p_c    = p0_fma_neg_p_r;
      assign s1_fma_neg_c_c    = p0_fma_neg_c_r;
      assign s1_op_is_addsub_c = p0_op_is_addsub_r;
      assign s1_op_is_mul_c    = p0_op_is_mul_r;
      assign s1_op_is_cvt_if_c = p0_op_is_cvt_if_r;
      assign s1_op_is_round_c  = p0_op_is_round_r;
      assign s1_op_is_cvtmod_c = p0_op_is_cvtmod_r;

      assign s1_fma_ub_c    = p0_fma_ub_r;
      assign s1_fma_uc_c    = p0_fma_uc_r;
      assign s1_fma_c_raw_c = p0_fma_c_raw_r;

      // Pack Stage 1 outputs (53x53 mul vs FI-shift vs cvt vs fast_res) into p1_s1_r
      fma_s1_t p1_s1_load_c;
      always_comb begin : p1_deep_payload_mux
        logic signed [15:0] fi_exp_s, fi_sh_s, fi_fw_s;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [56:0]        fi_sh_res;
        /* verilator lint_on UNUSEDSIGNAL */
        logic [63:0]        fi_q64;
        logic [31:0]        fi_mod_lo;
        logic               fi_g, fi_rb, fi_sb;

        fi_exp_s = fp_sext14(p0_ua_r.exp);
        unique case (p0_src_fmt_r)
          FPU_FMT_D: fi_fw_s = 16'sd52;
          FPU_FMT_S: fi_fw_s = 16'sd23;
          FPU_FMT_H: fi_fw_s = 16'sd10;
          default:   fi_fw_s = 16'sd7;
        endcase
        fi_sh_s   = 16'sd52 - fi_exp_s;
        fi_sh_res = fp_rshift56_sticky({1'b0, p0_ua_r.mant, 2'b00},
                                       fi_sh_s[5:0], (fi_sh_s >= 16'sd56));
        if (fi_exp_s >= 16'sd52) begin
          fi_q64    = {11'd0, p0_ua_r.mant} << (fi_exp_s[3:0] - 4'd4);
          fi_g      = 1'b0;
          fi_rb     = 1'b0;
          fi_sb     = 1'b0;
          fi_mod_lo = p0_ua_r.mant[31:0] << 5'(fi_exp_s - 16'sd52);
        end else begin
          fi_q64    = {11'd0, fi_sh_res[54:2]};
          fi_g      = fi_sh_res[1];
          fi_rb     = fi_sh_res[0];
          fi_sb     = fi_sh_res[56];
          fi_mod_lo = fi_sh_res[33:2];
        end

        if (p0_is_fma_r) begin
          p1_s1_load_c = fma_s1_comb;
        end else if (p0_is_fi_r) begin
          // Stage 1 half of fp_fi_shared_u (shift ONLY; round/negate/clamp runs in p2a!)
          p1_s1_load_c          = '0;
          p1_s1_load_c.sp_bits  = p0_a_r;
          p1_s1_load_c.mc[31:0] = fi_mod_lo;
          p1_s1_load_c.pa[63:0] = fi_q64;
          p1_s1_load_c.pa[64]   = fi_g;
          p1_s1_load_c.pa[65]   = fi_rb;
          p1_s1_load_c.pa[66]   = fi_sb;
          p1_s1_load_c.pa[67]   = (fi_exp_s >= fi_fw_s);
          p1_s1_load_c.pa[68]   = (fi_exp_s >= 16'sd64);
          p1_s1_load_c.pa[69]   = p0_ua_r.is_nan || p0_ua_r.is_inf || p0_ua_r.is_zero ||
                                  (fi_exp_s < 16'sd0) || (fi_exp_s >= 16'sd84);
          p1_s1_load_c.pa[70]   = p0_ua_r.sign;
          p1_s1_load_c.pa[71]   = p0_ua_r.is_nan;
          p1_s1_load_c.pa[72]   = p0_ua_r.is_inf;
          p1_s1_load_c.pa[73]   = p0_ua_r.is_zero;
          p1_s1_load_c.pa[74]   = p0_ua_r.is_snan;
          p1_s1_load_c.pa[75]   = p0_iw_r;
          p1_s1_load_c.pa[76]   = p0_is_r;
          p1_s1_load_c.pa[77]   = p0_op_is_cvtmod_r;
          p1_s1_load_c.pa[78]   = p0_op_is_round_r;
          p1_s1_load_c.pa[79]   = (p0_op_r == mosaic_pkg::FP_ROUNDNX);
        end else if (p0_uses_rnd_r) begin
          p1_s1_load_c          = '0;
          p1_s1_load_c.special  = cvt_rnd_prep_c.special;
          p1_s1_load_c.sp_bits  = cvt_rnd_prep_c.sp_bits;
          p1_s1_load_c.sp_flags = cvt_rnd_prep_c.sp_flags;
          p1_s1_load_c.p_sign   = cvt_rnd_prep_c.sign_res;
          p1_s1_load_c.e_p_base = cvt_rnd_prep_c.t_s[14:0];
          p1_s1_load_c.pa[63:0] = cvt_rnd_prep_c.sum[63:0];
          p1_s1_load_c.pa[64]   = cvt_rnd_prep_c.sticky;
          p1_s1_load_c.pa[65]   = cvt_rnd_prep_c.nx_ovr;
          p1_s1_load_c.pa[66]   = cvt_rnd_prep_c.nx_val;
          p1_s1_load_c.pa[67]   = cvt_needs_norm_c;
        end else begin
          p1_s1_load_c          = '0;
          p1_s1_load_c.special  = 1'b1;
          p1_s1_load_c.sp_bits  = fast_res_c.bits;
          p1_s1_load_c.sp_flags = {fast_res_c.nv, fast_res_c.dz, fast_res_c.of,
                                   fast_res_c.uf, fast_res_c.nx};
        end
      end

      // Precompute FMA alignment shift params for pa[105]==0 and pa[105]==1 in p1
      // (in parallel with 53x53 mul, removing 16-bit subtractors from p2a's barrel shifter!)
      logic               p1_ptop0_c, p1_ptop1_c, p1_eq0_c, p1_eq1_c;
      logic               p1_shovf0_c, p1_shovf1_c;
      logic [6:0]         p1_sh0_c, p1_sh1_c;
      logic signed [15:0] p1_ts0_c, p1_ts1_c;
      always_comb begin : p1_exp_diff_pre
        logic signed [15:0] ep0, ep1, ec_s, d0, d1;
        logic               c_zero;
        ep0    = p0_ep_base_r;
        ep1    = ep0 + 16'sd1;
        ec_s   = fp_sext14(s1_fma_uc_c.exp);
        c_zero = p0_op_is_mul_r ? 1'b1 : s1_fma_uc_c.is_zero;

        p1_ptop0_c  = c_zero || (ep0 >= ec_s);
        p1_ts0_c    = p1_ptop0_c ? ep0 : ec_s;
        p1_eq0_c    = (ep0 == ec_s);
        d0          = c_zero ? 16'sd0 : (p1_ptop0_c ? (ep0 - ec_s) : (ec_s - ep0));
        p1_shovf0_c = !c_zero && (d0 >= 16'sd108);
        p1_sh0_c    = d0[6:0];

        p1_ptop1_c  = c_zero || (ep1 >= ec_s);
        p1_ts1_c    = p1_ptop1_c ? ep1 : ec_s;
        p1_eq1_c    = (ep1 == ec_s);
        d1          = c_zero ? 16'sd0 : (p1_ptop1_c ? (ep1 - ec_s) : (ec_s - ep1));
        p1_shovf1_c = !c_zero && (d1 >= 16'sd108);
        p1_sh1_c    = d1[6:0];
      end

      // Stage p2a: pure 2:1 mux on pa[105] + 108-bit sticky alignment right-shifter
      fma_s2a_t p2a_next_c;
      always_comb begin : p2a_deep_align
        logic signed [15:0] t_s;
        logic [6:0]         sh_amt;
        logic [107:0]       pa_top, c_top, big_op, sml_in, op_a_v;
        logic               sub_b_v;
        logic [108:0]       sh_res;
        logic               p_top_sel, eq_exp, sh_ovf, big_sign, sml_sign, eff_sub, swap_ab;
        logic [63:0]        fi_q64, fi_smax, fi_smin, fi_umax, fi_neg64;
        logic [64:0]        fi_mag65;
        logic [31:0]        fi_mod_lo;
        logic               fi_g, fi_rb, fi_sb, fi_rpass, fi_ge64, fi_modz;
        logic               fi_sgn, fi_nan, fi_inf, fi_zero, fi_snan;
        logic               fi_iw, fi_is, fi_is_mod, fi_is_rnd, fi_is_rndnx;
        logic               fi_iw_e, fi_is_e, fi_inex, fi_inc, fi_rnd_nx;
        logic [2:0]         fi_rm_e;
        /* verilator lint_off UNUSEDSIGNAL */
        fp_result_t         fi_res;
        /* verilator lint_on UNUSEDSIGNAL */

        p2a_next_c          = '0;
        op_a_v = '0; sub_b_v = 1'b0;
        fi_q64 = '0; fi_smax = '0; fi_smin = '0; fi_umax = '0; fi_neg64 = '0;
        fi_mag65 = '0; fi_mod_lo = '0; fi_res = '0; fi_rm_e = '0;
        fi_g = 1'b0; fi_rb = 1'b0; fi_sb = 1'b0; fi_rpass = 1'b0; fi_ge64 = 1'b0; fi_modz = 1'b0;
        fi_sgn = 1'b0; fi_nan = 1'b0; fi_inf = 1'b0; fi_zero = 1'b0; fi_snan = 1'b0;
        fi_iw = 1'b0; fi_is = 1'b0; fi_is_mod = 1'b0; fi_is_rnd = 1'b0; fi_is_rndnx = 1'b0;
        fi_iw_e = 1'b0; fi_is_e = 1'b0; fi_inex = 1'b0; fi_inc = 1'b0; fi_rnd_nx = 1'b0;
        p2a_next_c.special  = p1_s1_r.special;
        p2a_next_c.sp_flags = p1_s1_r.sp_flags;
        p2a_next_c.sp_bits  = p1_s1_r.sp_bits;

        p_top_sel = p1_s1_r.pa[105] ? p1_ptop1_r  : p1_ptop0_r;
        t_s       = p1_s1_r.pa[105] ? p1_ts1_r    : p1_ts0_r;
        eq_exp    = p1_s1_r.pa[105] ? p1_eq1_r    : p1_eq0_r;
        sh_ovf    = p1_s1_r.pa[105] ? p1_shovf1_r : p1_shovf0_r;
        sh_amt    = p1_s1_r.pa[105] ? p1_sh1_r    : p1_sh0_r;

        pa_top    = p1_s1_r.pa[105] ? {p1_s1_r.pa, 2'b00} : {p1_s1_r.pa[104:0], 3'b000};
        c_top     = p1_s1_r.c_is_zero ? 108'd0 : {p1_s1_r.mc, 55'd0};
        big_op    = p_top_sel ? pa_top : c_top;
        sml_in    = p_top_sel ? c_top  : pa_top;
        sh_res    = fp_rshift108_sticky(sml_in, sh_amt, sh_ovf);

        big_sign  = p_top_sel ? p1_s1_r.p_sign : p1_s1_r.c_sign;
        sml_sign  = p_top_sel ? p1_s1_r.c_sign : p1_s1_r.p_sign;
        eff_sub   = !p1_s1_r.c_is_zero && (big_sign != sml_sign);
        swap_ab   = eff_sub && eq_exp && (p1_s1_r.mc > pa_top[107:55]);

        if (p1_is_fma_r) begin
          op_a_v                = swap_ab ? sh_res[107:0] : big_op;
          sub_b_v               = swap_ab ? 1'b0          : sh_res[108];
          p2a_next_c.op_a       = op_a_v;
          p2a_next_c.add_cin    = eff_sub ? ~sub_b_v : 1'b0;
          p2a_next_c.eff_sub    = eff_sub;
          p2a_next_c.sticky     = eff_sub ? sub_b_v : sh_res[108];
          p2a_next_c.sign_res   = eff_sub ? (swap_ab ? sml_sign : big_sign) : big_sign;
          p2a_next_c.t_s        = t_s;
          p2a_next_c.needs_norm = 1'b1;
        end else if (p1_is_fi_r) begin
          // Stage 2 half of fp_fi_shared_u (round + parallel negate + saturate/cvtmod + fround prep)

          fi_q64      = p1_s1_r.pa[63:0];
          fi_g        = p1_s1_r.pa[64];
          fi_rb       = p1_s1_r.pa[65];
          fi_sb       = p1_s1_r.pa[66];
          fi_rpass    = p1_s1_r.pa[67];
          fi_ge64     = p1_s1_r.pa[68];
          fi_modz     = p1_s1_r.pa[69];
          fi_sgn      = p1_s1_r.pa[70];
          fi_nan      = p1_s1_r.pa[71];
          fi_inf      = p1_s1_r.pa[72];
          fi_zero     = p1_s1_r.pa[73];
          fi_snan     = p1_s1_r.pa[74];
          fi_iw       = p1_s1_r.pa[75];
          fi_is       = p1_s1_r.pa[76];
          fi_is_mod   = p1_s1_r.pa[77];
          fi_is_rnd   = p1_s1_r.pa[78];
          fi_is_rndnx = p1_s1_r.pa[79];

          fi_rm_e  = fi_is_mod ? mosaic_pkg::FP_RM_RTZ : p1_rm_r;
          fi_iw_e  = fi_is_mod ? 1'b0 : fi_iw;
          fi_is_e  = fi_is_mod ? 1'b1 : fi_is;
          fi_smax  = fi_iw_e ? 64'h7FFF_FFFF_FFFF_FFFF : 64'h0000_0000_7FFF_FFFF;
          fi_smin  = fi_iw_e ? 64'h8000_0000_0000_0000 : 64'hFFFF_FFFF_8000_0000;
          fi_umax  = fi_iw_e ? 64'hFFFF_FFFF_FFFF_FFFF : 64'h0000_0000_FFFF_FFFF;
          fi_inex  = fi_g | fi_rb | fi_sb;

          unique case (fi_rm_e)
            mosaic_pkg::FP_RM_RNE: fi_inc = fi_g & (fi_rb | fi_sb | fi_q64[0]);
            mosaic_pkg::FP_RM_RTZ: fi_inc = 1'b0;
            mosaic_pkg::FP_RM_RDN: fi_inc = fi_sgn & fi_inex;
            mosaic_pkg::FP_RM_RUP: fi_inc = (~fi_sgn) & fi_inex;
            mosaic_pkg::FP_RM_RMM: fi_inc = fi_g;
            default:               fi_inc = fi_g & (fi_rb | fi_sb | fi_q64[0]);
          endcase

          fi_mag65 = {1'b0, fi_q64} + {64'd0, fi_inc};
          fi_neg64 = (~fi_q64) + {63'd0, ~fi_inc};
          fi_rnd_nx = MutRoundNx ? fi_inex : (fi_is_rndnx & fi_inex);

          if (fi_is_rnd) begin
            p2a_next_c.special  = 1'b0;
            p2a_next_c.sp_flags = 5'd0;
            p2a_next_c.sp_bits  = 64'd0;
            if (fi_nan) begin
              p2a_next_c.special  = 1'b1;
              p2a_next_c.sp_flags = {fi_snan, 4'b0000};
              p2a_next_c.sp_bits  = fpuc_canon_nan(p1_fmt_r);
            end else if (fi_zero) begin
              p2a_next_c.special = 1'b1;
              p2a_next_c.sp_bits = fpuc_zero(fi_sgn, p1_fmt_r);
            end else if (fi_inf) begin
              p2a_next_c.special = 1'b1;
              p2a_next_c.sp_bits = fpuc_inf(fi_sgn, p1_fmt_r);
            end else if (fi_rpass) begin
              p2a_next_c.special = 1'b1;
              p2a_next_c.sp_bits = fpuc_with_sign(p1_s1_r.sp_bits, fi_sgn, p1_fmt_r);
            end else if (fi_mag65[63:0] == 64'd0) begin
              p2a_next_c.special  = 1'b1;
              p2a_next_c.sp_flags = {4'b0000, fi_rnd_nx};
              p2a_next_c.sp_bits  = fpuc_zero(fi_sgn, p1_fmt_r);
            end else begin
              p2a_next_c.sign_res   = fi_sgn;
              p2a_next_c.t_s        = 16'sd107;
              p2a_next_c.op_a       = {44'd0, fi_mag65[63:0]};
              p2a_next_c.sticky     = 1'b0;
              p2a_next_c.nx_ovr     = 1'b1;
              p2a_next_c.nx_val     = fi_rnd_nx;
              p2a_next_c.needs_norm = 1'b1;
            end
          end else begin
            fi_res = '0;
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
                if (fi_mag65 > 65'h0_0000_0000_FFFF_FFFF) begin fi_res.nv = 1'b1; fi_res.bits = fi_umax; end
                else begin fi_res.bits = {32'd0, fi_mag65[31:0]}; fi_res.nx = fi_inex; end
              end
            end else begin
              if (fi_sgn) begin
                if (fi_mag65 > (fi_iw_e ? 65'h0_8000_0000_0000_0000 : 65'h0_0000_0000_8000_0000)) begin
                  fi_res.nv   = 1'b1;
                  fi_res.bits = fi_smin;
                end else begin
                  fi_res.bits = fi_iw_e ? fi_neg64 : {{32{fi_neg64[31]}}, fi_neg64[31:0]};
                  fi_res.nx   = fi_inex;
                end
              end else begin
                if (fi_mag65 > (fi_iw_e ? 65'h0_7FFF_FFFF_FFFF_FFFF : 65'h0_0000_0000_7FFF_FFFF)) begin
                  fi_res.nv   = 1'b1;
                  fi_res.bits = fi_smax;
                end else begin
                  fi_res.bits = fi_iw_e ? fi_mag65[63:0] : {32'd0, fi_mag65[31:0]};
                  fi_res.nx   = fi_inex;
                end
              end
            end

            if (fi_is_mod && !MutCvtmodSaturate) begin
              if (fi_modz) begin
                fi_res.bits = 64'd0;
              end else begin
                fi_mod_lo   = fi_sgn ? ((~p1_s1_r.mc[31:0]) + 32'd1) : p1_s1_r.mc[31:0];
                fi_res.bits = {{32{fi_mod_lo[31]}}, fi_mod_lo};
              end
            end

            p2a_next_c.special  = 1'b1;
            p2a_next_c.sp_bits  = fi_res.bits;
            p2a_next_c.sp_flags = {fi_res.nv, 3'b000, fi_res.nx};
          end
        end else begin
          p2a_next_c.sign_res   = p1_s1_r.p_sign;
          p2a_next_c.t_s        = {p1_s1_r.e_p_base[14], p1_s1_r.e_p_base};
          p2a_next_c.op_a       = {44'd0, p1_s1_r.pa[63:0]};
          p2a_next_c.sticky     = p1_s1_r.pa[64];
          p2a_next_c.nx_ovr     = p1_s1_r.pa[65];
          p2a_next_c.nx_val     = p1_s1_r.pa[66];
          p2a_next_c.needs_norm = p1_s1_r.pa[67];
        end
        // Drive op_b_eff via complementary p1_is_fma_n_r to split p1_is_fma_r fanout in half!
        p2a_next_c.op_b_eff = (!p1_is_fma_n_r)
                              ? (eff_sub ? ~(swap_ab ? big_op : sh_res[107:0])
                                         :  (swap_ab ? big_op : sh_res[107:0]))
                              : 108'd0;
      end

      // Stage p2b: pure FF-to-FF 109-bit adder/subtractor + exact_zero (ZERO swap/invert fanout!)
      logic [108:0] p2b_sum_raw_c;
      fma_s2_t      p2b_s2_next_c;
      assign p2b_sum_raw_c = {1'b0, p2a_r.op_a} + {1'b0, p2a_r.op_b_eff} +
                             {108'd0, p2a_r.add_cin};
      always_comb begin : p2b_deep_add
        logic [108:0] fma_sum_v;
        p2b_s2_next_c          = '0;
        p2b_s2_next_c.special  = p2a_r.special;
        p2b_s2_next_c.sp_flags = p2a_r.sp_flags;
        p2b_s2_next_c.sp_bits  = p2a_r.sp_bits;
        p2b_s2_next_c.sign_res = p2a_r.sign_res;
        p2b_s2_next_c.t_s      = p2a_r.t_s;
        p2b_s2_next_c.sticky   = p2a_r.sticky;
        p2b_s2_next_c.nx_ovr   = p2a_r.nx_ovr;
        p2b_s2_next_c.nx_val   = p2a_r.nx_val;
        fma_sum_v              = {p2a_r.eff_sub ? 1'b0 : p2b_sum_raw_c[108],
                                  p2b_sum_raw_c[107:0]};
        if (p2a_is_fma_r) begin
          p2b_s2_next_c.sum        = fma_sum_v;
          p2b_s2_next_c.exact_zero = (fma_sum_v == 109'd0) && !p2a_r.sticky;
        end else begin
          p2b_s2_next_c.sum        = {45'd0, p2a_r.op_a[63:0]};
          p2b_s2_next_c.exact_zero = 1'b0;
        end
      end

      // Stage p3: Fused single-pass LZC + 109-bit left normalizer (eliminates serial LZC->shifter!)
      assign s3_in_c     = p2b_s2_r;
      assign s3_is_fma_c = p2b_is_fma_r;
      assign s3_fc_c     = p2b_fmt_r;
      assign s3_rm_c     = p2b_rm_r;
      always_comb begin : p3_fused_norm
        /* verilator lint_off UNUSEDSIGNAL */
        logic [127:0] v128, v64, v32, v16, v8, v4, v2, v1;
        logic signed [15:0] exp_s;
        /* verilator lint_on UNUSEDSIGNAL */
        logic hi64, hi32, hi16, hi8, hi4, hi2, hi1;
        logic [6:0] lzc;

        v128 = {p2b_s2_r.sum, 19'd0};
        hi64 = |v128[127:64];
        v64  = hi64 ? v128 : {v128[63:0], 64'd0};
        hi32 = |v64[127:96];
        v32  = hi32 ? v64  : {v64[95:0], 32'd0};
        hi16 = |v32[127:112];
        v16  = hi16 ? v32  : {v32[111:0], 16'd0};
        hi8  = |v16[127:120];
        v8   = hi8  ? v16  : {v16[119:0], 8'd0};
        hi4  = |v8[127:124];
        v4   = hi4  ? v8   : {v8[123:0], 4'd0};
        hi2  = |v4[127:126];
        v2   = hi2  ? v4   : {v4[125:0], 2'd0};
        hi1  =  v2[127];
        v1   = hi1  ? v2   : {v2[126:0], 1'd0};

        lzc                   = {!hi64, !hi32, !hi16, !hi8, !hi4, !hi2, !hi1};
        exp_s                 = p2b_s2_r.t_s + 16'sd1 - $signed({9'b0, lzc});
        s3_norm_deep_c.sig    = v1[127:72];
        s3_norm_deep_c.sticky = p2b_s2_r.sticky | (|v1[71:19]);
        s3_norm_deep_c.exp    = exp_s[13:0];
      end

      // Stage p3b: first half of fpuc_round_pack (subnormal shift + sticky)
      logic [53:0]        p3b_q_next_c;
      logic               p3b_g_next_c, p3b_rb_next_c, p3b_sb_next_c, p3b_is_tiny_next_c;
      logic signed [15:0] p3b_exp_base_next_c;
      always_comb begin : p3b_deep_rshift
        logic [5:0]         norm_sh_gr, sh_gr;
        logic signed [15:0] exp_s, emin_s, tiny_const_s, sh_gr_tiny_s;
        logic               is_tiny_in, sh_ovf;
        logic [56:0]        sh_res;

        unique case (p3_fmt_r)
          FPU_FMT_D: begin emin_s = -16'sd1022; norm_sh_gr = 6'd1;  tiny_const_s = -16'sd1021; end
          FPU_FMT_S: begin emin_s = -16'sd126;  norm_sh_gr = 6'd30; tiny_const_s = -16'sd96;   end
          FPU_FMT_H: begin emin_s = -16'sd14;   norm_sh_gr = 6'd43; tiny_const_s =  16'sd29;   end
          default:   begin emin_s = -16'sd126;  norm_sh_gr = 6'd46; tiny_const_s = -16'sd80;   end
        endcase

        exp_s               = fp_sext14(p3_exp_r);
        is_tiny_in          = (exp_s < emin_s);
        sh_gr_tiny_s        = tiny_const_s - exp_s;
        sh_ovf              = is_tiny_in && (sh_gr_tiny_s >= 16'sd56);
        sh_gr               = is_tiny_in ? sh_gr_tiny_s[5:0] : norm_sh_gr;
        sh_res              = fp_rshift56_sticky(p3_sig_r, sh_gr, sh_ovf);
        p3b_q_next_c        = sh_res[55:2];
        p3b_g_next_c        = sh_res[1];
        p3b_rb_next_c       = sh_res[0];
        p3b_sb_next_c       = sh_res[56] | p3_sticky_r;
        p3b_is_tiny_next_c  = is_tiny_in;
        p3b_exp_base_next_c = is_tiny_in ? 16'sd0 : (exp_s - emin_s);
      end

      // Stage res: second half of fpuc_round_pack (55-bit round inc + exp adjust + pack)
      always_comb begin : res_deep_round_pack
        logic signed [15:0] max_s, exp_field_s;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [54:0]        sum55;
        /* verilator lint_on UNUSEDSIGNAL */
        logic               inexact, inc, carry, hidden;
        logic [2:0]         rm_eff;

        rnd_deep_out_c = '0;
        rm_eff = (MutCvtHAlwaysRne && (p3b_fmt_r == FPU_FMT_H)) ? mosaic_pkg::FP_RM_RNE : p3b_rm_r;
        unique case (p3b_fmt_r)
          FPU_FMT_D: max_s = 16'sd2047;
          FPU_FMT_S: max_s = 16'sd255;
          FPU_FMT_H: max_s = 16'sd31;
          default:   max_s = 16'sd255;
        endcase

        inexact = p3b_g_r | p3b_rb_r | p3b_sb_r;
        unique case (rm_eff)
          mosaic_pkg::FP_RM_RNE: inc = MutTieAway ? p3b_g_r : (p3b_g_r & (p3b_rb_r | p3b_sb_r | p3b_q_r[0]));
          mosaic_pkg::FP_RM_RTZ: inc = 1'b0;
          mosaic_pkg::FP_RM_RDN: inc = (p3b_sign_r == 1'b1) & inexact;
          mosaic_pkg::FP_RM_RUP: inc = (p3b_sign_r == 1'b0) & inexact;
          mosaic_pkg::FP_RM_RMM: inc = p3b_g_r;
          default:               inc = MutTieAway ? p3b_g_r : (p3b_g_r & (p3b_rb_r | p3b_sb_r | p3b_q_r[0]));
        endcase

        sum55 = {1'b0, p3b_q_r} + {54'd0, inc};
        unique case (p3b_fmt_r)
          FPU_FMT_D: begin carry = sum55[53]; hidden = sum55[52]; end
          FPU_FMT_S: begin carry = sum55[24]; hidden = sum55[23]; end
          FPU_FMT_H: begin carry = sum55[11]; hidden = sum55[10]; end
          default:   begin carry = sum55[8];  hidden = sum55[7];  end
        endcase

        if (carry)       exp_field_s = p3b_exp_base_r + 16'sd2;
        else if (hidden) exp_field_s = p3b_exp_base_r + 16'sd1;
        else             exp_field_s = 16'sd0;

        if (exp_field_s >= max_s) begin
          rnd_deep_out_c.of = 1'b1;
          rnd_deep_out_c.nx = 1'b1;
          rnd_deep_out_c.uf = 1'b0;
          if ((rm_eff == mosaic_pkg::FP_RM_RTZ) ||
              ((rm_eff == mosaic_pkg::FP_RM_RUP) && (p3b_sign_r == 1'b1)) ||
              ((rm_eff == mosaic_pkg::FP_RM_RDN) && (p3b_sign_r == 1'b0))) begin
            rnd_deep_out_c.bits = fpuc_max(p3b_sign_r, p3b_fmt_r);
          end else begin
            rnd_deep_out_c.bits = fpuc_inf(p3b_sign_r, p3b_fmt_r);
          end
        end else begin
          rnd_deep_out_c.of = 1'b0;
          rnd_deep_out_c.nx = MutDropNx ? 1'b0 : inexact;
          rnd_deep_out_c.uf = (MutTininessBefore ? p3b_is_tiny_r : (exp_field_s == 16'sd0)) & inexact;
          if (MutFlushSub && (exp_field_s == 16'sd0) && inexact) begin
            rnd_deep_out_c.bits = fpuc_zero(p3b_sign_r, p3b_fmt_r);
          end else begin
            unique case (p3b_fmt_r)
              FPU_FMT_D: rnd_deep_out_c.bits = {p3b_sign_r, exp_field_s[10:0], sum55[51:0]};
              FPU_FMT_S: rnd_deep_out_c.bits = {32'd0, p3b_sign_r, exp_field_s[7:0], sum55[22:0]};
              FPU_FMT_H: rnd_deep_out_c.bits = {48'd0, p3b_sign_r, exp_field_s[4:0], sum55[9:0]};
              default:   rnd_deep_out_c.bits = {48'd0, p3b_sign_r, exp_field_s[7:0], sum55[6:0]};
            endcase
          end
        end
      end

      // Bind s3_result_mux inputs to p3b_*_r FFs
      assign rnd_in_sign_c       = p3b_sign_r;
      assign rnd_in_exp_c        = 14'sd0;
      assign rnd_in_sig_c        = 56'd0;
      assign rnd_in_sticky_c     = 1'b0;
      assign rnd_in_fc_c         = p3b_fmt_r;
      assign rnd_in_rm_c         = p3b_rm_r;
      assign rnd_in_special_c    = p3b_special_r;
      assign rnd_in_sp_bits_c    = p3b_sp_bits_r;
      assign rnd_in_sp_flags_c   = p3b_sp_flags_r;
      assign rnd_in_exact_zero_c = p3b_exact_zero_r;
      assign rnd_in_nx_ovr_c     = p3b_nx_ovr_r;
      assign rnd_in_nx_val_c     = p3b_nx_val_r;

      // Control / valid / counter registers (cleanly reset)
      always_ff @(posedge clk_i) begin : pipe7_ctrl
        if (rst_i) begin
          p0_valid_r    <= 1'b0;
          p0_is_fma_r   <= 1'b0;
          p0_uses_rnd_r <= 1'b0;
          p0_is_fi_r    <= 1'b0;
          p1_valid_r    <= 1'b0;
          p1_is_fma_r   <= 1'b0;
          p1_is_fma_n_r <= 1'b1;
          p1_is_fi_r    <= 1'b0;
          p2a_valid_r   <= 1'b0;
          p2a_is_fma_r  <= 1'b0;
          p2b_valid_r   <= 1'b0;
          p2b_is_fma_r  <= 1'b0;
          p3_valid_r    <= 1'b0;
          p3b_valid_r   <= 1'b0;
          res_valid_r   <= 1'b0;
          ds_state_r    <= DS_IDLE;
          lat_r         <= 8'd0;
          iter_r        <= 7'd0;
          ds_special_r  <= 1'b0;
          accepted_r    <= 32'd0;
          completed_r   <= 32'd0;
          cancelled_r   <= 32'd0;
          killed_r      <= 32'd0;
        end else if (flush_cancel) begin
          cancelled_r  <= cancelled_r + {31'd0, p0_valid_r}  + {31'd0, p1_valid_r} +
                                        {31'd0, p2a_valid_r} + {31'd0, p2b_valid_r} +
                                        {31'd0, p3_valid_r}  + {31'd0, p3b_valid_r} +
                                        {31'd0, res_valid_r} + {31'd0, ds_active_c};
          if (res_valid_r) killed_r <= killed_r + 32'd1;
          p0_valid_r    <= 1'b0;
          p0_is_fma_r   <= 1'b0;
          p0_uses_rnd_r <= 1'b0;
          p0_is_fi_r    <= 1'b0;
          p1_valid_r    <= 1'b0;
          p1_is_fma_r   <= 1'b0;
          p1_is_fma_n_r <= 1'b1;
          p1_is_fi_r    <= 1'b0;
          p2a_valid_r   <= 1'b0;
          p2a_is_fma_r  <= 1'b0;
          p2b_valid_r   <= 1'b0;
          p2b_is_fma_r  <= 1'b0;
          p3_valid_r    <= 1'b0;
          p3b_valid_r   <= 1'b0;
          res_valid_r   <= 1'b0;
          ds_state_r    <= DS_IDLE;
          iter_r        <= 7'd0;
          ds_special_r  <= 1'b0;
        end else begin
          if (p0_pflush_c || p1_pflush_c || p2a_pflush_c || p2b_pflush_c ||
              p3_pflush_c || p3b_pflush_c || res_pflush_c || ds_pflush_c) begin
            cancelled_r <= cancelled_r + {31'd0, p0_pflush_c}  + {31'd0, p1_pflush_c} +
                                         {31'd0, p2a_pflush_c} + {31'd0, p2b_pflush_c} +
                                         {31'd0, p3_pflush_c}  + {31'd0, p3b_pflush_c} +
                                         {31'd0, res_pflush_c} + {31'd0, ds_pflush_c};
            if (res_pflush_c) killed_r <= killed_r + 32'd1;
          end

          if (res_live_c && res_ready_i) begin
            completed_r <= completed_r + 32'd1;
          end

          if (accept_fire_c) begin
            accepted_r <= accepted_r + 32'd1;
            if (op_is_div_c) begin
              lat_r <= fast_div_eff_c ? FPU_LAT_DIV_R4D : FPU_LAT_DIV;
            end else if (op_is_sqrt_c) begin
              lat_r <= fast_div_eff_c ? FPU_LAT_SQRT_R4D : FPU_LAT_SQRT_P1;
            end else begin
              lat_r <= FPU_LAT_PIPE7;
            end
          end

          if (!stall_c) begin
            res_valid_r   <= p3b_live_c;
            p3b_valid_r   <= p3_live_c;
            p3_valid_r    <= p2b_live_c || ds_to_p3_c;
            p2b_valid_r   <= p2a_live_c;
            p2b_is_fma_r  <= p2a_is_fma_r ? 1'b1 : p2a_r.needs_norm;
            p2a_valid_r   <= p1_live_c;
            p2a_is_fma_r  <= p1_is_fma_r;
            p1_valid_r    <= p0_live_c;
            p1_is_fma_r   <= p0_is_fma_r;
            p1_is_fma_n_r <= !p0_is_fma_r;
            p1_is_fi_r    <= p0_is_fi_r;
            p0_valid_r    <= accept_pipe_c;
            p0_is_fma_r   <= op_uses_fma_c;
            p0_uses_rnd_r <= op_uses_rnd_pipe_c;
            p0_is_fi_r    <= op_is_round_c || op_is_cvtmod_c || (req_op_i == mosaic_pkg::FP_CVT_FI);
          end else begin
            if (p3b_pflush_c) p3b_valid_r <= 1'b0;
            if (p3_pflush_c)  p3_valid_r  <= 1'b0;
            if (p2b_pflush_c) p2b_valid_r <= 1'b0;
            if (p2a_pflush_c) p2a_valid_r <= 1'b0;
            if (p1_pflush_c)  p1_valid_r  <= 1'b0;
            if (p0_pflush_c)  p0_valid_r  <= 1'b0;
          end

          if (accept_ds_c) begin
            ds_state_r   <= op_is_div_c ? DS_DIV : DS_SQRT;
            iter_r       <= 7'd0;
            ds_special_r <= ds_prep_c.special;
          end else if (ds_pflush_c || ds_to_p3_c) begin
            ds_state_r   <= DS_IDLE;
            iter_r       <= 7'd0;
            ds_special_r <= 1'b0;
          end else if (ds_live_c && !(div_done_c || sqrt_done_c)) begin
            iter_r <= iter_r + 7'd1;
          end
        end
      end

      // Bulk datapath / pipeline payload registers (clock-only unreset, per-stage low-fanout enable)
      always_ff @(posedge clk_i) begin : pipe7_dp_payload
        if (p0_en_c) begin
          p0_ua_r           <= ua_c;
          p0_ub_r           <= ub_c;
          p0_fma_ub_r       <= fma_ub_c;
          p0_fma_uc_r       <= fma_uc_c;
          p0_a_r            <= req_a_i;
          p0_b_r            <= req_b_i;
          p0_fma_c_raw_r    <= fma_c_raw_c;
          p0_ep_base_r      <= fp_sext14(ua_c.exp) + fp_sext14(fma_ub_c.exp);
          p0_op_r           <= req_op_i;
          p0_fmt_s_r        <= req_fmt_i;
          p0_ext_en_r       <= req_fmt_ext_en_i;
          p0_iw_r           <= req_iw_i;
          p0_is_r           <= req_is_i;
          p0_src_fmt_r      <= src_fmt_c;
          p0_dst_fmt_r      <= dst_fmt_c;
          p0_op_fmt_r       <= op_fmt_c;
          p0_rm_r           <= req_rm_i;
          p0_fma_neg_p_r    <= fma_neg_p_c;
          p0_fma_neg_c_r    <= fma_neg_c_c;
          p0_op_is_addsub_r <= op_is_addsub_c;
          p0_op_is_mul_r    <= op_is_mul_c;
          p0_op_is_cvt_if_r <= op_is_cvt_if_c;
          p0_op_is_round_r  <= op_is_round_c;
          p0_op_is_cvtmod_r <= op_is_cvtmod_c;
          p0_rob_r          <= req_rob_index_i;
          p0_gen_r          <= req_rob_gen_i;
          p0_uop_r          <= req_uop_index_i;
        end

        if (p1_en_c) begin
          p1_s1_r     <= p1_s1_load_c;
          p1_ptop0_r  <= p1_ptop0_c;
          p1_ptop1_r  <= p1_ptop1_c;
          p1_eq0_r    <= p1_eq0_c;
          p1_eq1_r    <= p1_eq1_c;
          p1_shovf0_r <= p1_shovf0_c;
          p1_shovf1_r <= p1_shovf1_c;
          p1_sh0_r    <= p1_sh0_c;
          p1_sh1_r    <= p1_sh1_c;
          p1_ts0_r    <= p1_ts0_c;
          p1_ts1_r    <= p1_ts1_c;
          p1_fmt_r    <= p0_dst_fmt_r;
          p1_rm_r  <= p0_rm_r;
          p1_rob_r <= p0_rob_r;
          p1_gen_r <= p0_gen_r;
          p1_uop_r <= p0_uop_r;
        end

        if (p2a_en_c) begin
          p2a_r     <= p2a_next_c;
          p2a_fmt_r <= p1_fmt_r;
          p2a_rm_r  <= p1_rm_r;
          p2a_rob_r <= p1_rob_r;
          p2a_gen_r <= p1_gen_r;
          p2a_uop_r <= p1_uop_r;
        end

        if (p2b_en_c) begin
          p2b_s2_r  <= p2b_s2_next_c;
          p2b_fmt_r <= p2a_fmt_r;
          p2b_rm_r  <= p2a_rm_r;
          p2b_rob_r <= p2a_rob_r;
          p2b_gen_r <= p2a_gen_r;
          p2b_uop_r <= p2a_uop_r;
        end

        if (p3_en_c) begin
          if (ds_to_p3_c) begin
            p3_special_r    <= ds_rnd_prep_c.special;
            p3_sp_bits_r    <= ds_rnd_prep_c.sp_bits;
            p3_sp_flags_r   <= ds_rnd_prep_c.sp_flags;
            p3_exact_zero_r <= 1'b0;
            p3_sign_r       <= ds_rnd_prep_c.sign_res;
            p3_exp_r        <= ds_rnd_prep_c.t_s[13:0];
            p3_sig_r        <= ds_rnd_prep_c.sum[55:0];
            p3_sticky_r     <= ds_rnd_prep_c.sticky;
            p3_nx_ovr_r     <= 1'b0;
            p3_nx_val_r     <= 1'b0;
            p3_fmt_r        <= ds_fmt_r;
            p3_rm_r         <= ds_rm_r;
            p3_rob_r        <= ds_rob_r;
            p3_gen_r        <= ds_gen_r;
            p3_uop_r        <= ds_uop_r;
          end else begin
            p3_special_r    <= p2b_s2_r.special;
            p3_sp_bits_r    <= p2b_s2_r.sp_bits;
            p3_sp_flags_r   <= p2b_s2_r.sp_flags;
            p3_exact_zero_r <= p2b_is_fma_r && p2b_s2_r.exact_zero;
            p3_sign_r       <= p2b_s2_r.sign_res;
            p3_exp_r        <= rnd_exp_c;
            p3_sig_r        <= rnd_sig_c;
            p3_sticky_r     <= rnd_sticky_c;
            p3_nx_ovr_r     <= p2b_s2_r.nx_ovr;
            p3_nx_val_r     <= p2b_s2_r.nx_val;
            p3_fmt_r        <= p2b_fmt_r;
            p3_rm_r         <= p2b_rm_r;
            p3_rob_r        <= p2b_rob_r;
            p3_gen_r        <= p2b_gen_r;
            p3_uop_r        <= p2b_uop_r;
          end
        end

        if (p3b_en_c) begin
          p3b_special_r    <= p3_special_r;
          p3b_sp_bits_r    <= p3_sp_bits_r;
          p3b_sp_flags_r   <= p3_sp_flags_r;
          p3b_exact_zero_r <= p3_exact_zero_r;
          p3b_sign_r       <= p3_sign_r;
          p3b_q_r          <= p3b_q_next_c;
          p3b_g_r          <= p3b_g_next_c;
          p3b_rb_r         <= p3b_rb_next_c;
          p3b_sb_r         <= p3b_sb_next_c;
          p3b_is_tiny_r    <= p3b_is_tiny_next_c;
          p3b_exp_base_r   <= p3b_exp_base_next_c;
          p3b_nx_ovr_r     <= p3_nx_ovr_r;
          p3b_nx_val_r     <= p3_nx_val_r;
          p3b_fmt_r        <= p3_fmt_r;
          p3b_rm_r         <= p3_rm_r;
          p3b_rob_r        <= p3_rob_r;
          p3b_gen_r        <= p3_gen_r;
          p3b_uop_r        <= p3_uop_r;
        end

        if (res_en_c) begin
          res_data_r  <= s3_res_c.bits;
          res_flags_r <= {s3_res_c.nv, s3_res_c.dz, s3_res_c.of,
                          s3_res_c.uf, s3_res_c.nx};
          res_rob_r   <= p3b_rob_r;
          res_gen_r   <= p3b_gen_r;
          res_uop_r   <= p3b_uop_r;
        end

        if (accept_ds_c) begin
          ds_fmt_r           <= dst_fmt_c;
          ds_rm_r            <= req_rm_i;
          ds_rob_r           <= req_rob_index_i;
          ds_gen_r           <= req_rob_gen_i;
          ds_uop_r           <= req_uop_index_i;
          ds_sign_r          <= ds_prep_c.sign;
          ds_qlead_r         <= ds_prep_c.qlead;
          ds_tail_nz_r       <= 1'b0;
          ds_rem_r           <= ds_prep_c.rem_init;
          ds_quot_r          <= 57'd0;
          ds_aux_r           <= ds_prep_c.aux_init;
          ds_exp_r           <= ds_prep_c.exp_init;
          ds_special_bits_r  <= ds_prep_c.result.bits;
          ds_special_flags_r <= {ds_prep_c.result.nv, ds_prep_c.result.dz,
                                 ds_prep_c.result.of, ds_prep_c.result.uf,
                                 ds_prep_c.result.nx};
        end else if (ds_live_c && !(div_done_c || sqrt_done_c)) begin
          ds_rem_r     <= ds_rem_n_c;
          ds_quot_r    <= ds_quot_n_c;
          ds_aux_r     <= ds_aux_n_c;
          ds_tail_nz_r <= ds_tail_nz_n_c;
        end
      end
    end else if (PIPE_FMA) begin : g_pipe3
      // Elastic 3-stage II=1 pipeline registers:
      //   Control (reset): p1_valid_r, p1_is_fma_r, p2_valid_r, p2_is_fma_r
      //   Payload (unreset): p1_s1_r, p2_s2_r, stage metadata (fmt/rm/id)
      logic                       p1_valid_r, p1_is_fma_r;
      logic                       p2_valid_r, p2_is_fma_r;
      fma_s1_t                    p1_s1_r;
      fma_s2_t                    p2_s2_r;
      logic [1:0]                 p1_fmt_r, p2_fmt_r;
      logic [2:0]                 p1_rm_r,  p2_rm_r;
      logic [FPU_ROB_INDEX_W-1:0] p1_rob_r, p2_rob_r;
      logic [FPU_ROB_GEN_W-1:0]   p1_gen_r, p2_gen_r;
      logic [FPU_UOP_INDEX_W-1:0] p1_uop_r, p2_uop_r;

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

      assign accept_pipe_c = accept_fire_c && !op_is_div_c && !op_is_sqrt_c;
      assign accept_ds_c   = accept_fire_c && (op_is_div_c || op_is_sqrt_c);
      assign p1_to_p2_c    = p1_live_c && p2_can_accept_c;
      assign ds_to_p2_c    = ds_live_c && (div_done_c || sqrt_done_c) && !p1_live_c && p2_can_accept_c;
      assign p2_to_res_c   = p2_live_c && res_can_accept_c;

      // Stage 2 & Stage 3 datapath bindings (strictly register-bounded!).
      assign fma_s2_in_c         = p1_s1_r;
      assign s3_in_c             = p2_s2_r;
      assign s3_is_fma_c         = p2_is_fma_r;
      assign s3_fc_c             = p2_fmt_r;
      assign s3_rm_c             = p2_rm_r;
      assign rnd_in_sign_c       = s3_in_c.sign_res;
      assign rnd_in_exp_c        = rnd_exp_c;
      assign rnd_in_sig_c        = rnd_sig_c;
      assign rnd_in_sticky_c     = rnd_sticky_c;
      assign rnd_in_fc_c         = s3_fc_c;
      assign rnd_in_rm_c         = s3_rm_c;
      assign rnd_in_special_c    = s3_in_c.special;
      assign rnd_in_sp_bits_c    = s3_in_c.sp_bits;
      assign rnd_in_sp_flags_c   = s3_in_c.sp_flags;
      assign rnd_in_exact_zero_c = s3_is_fma_c && s3_in_c.exact_zero;
      assign rnd_in_nx_ovr_c     = s3_in_c.nx_ovr;
      assign rnd_in_nx_val_c     = s3_in_c.nx_val;
      assign rnd_deep_out_c      = '0;
      assign s3_norm_deep_c      = '0;

      // Pack CVT/FROUND or fast-op payload into `fma_s1_t` (zero extra FFs!).
      fma_s1_t p1_s1_load_c;
      always_comb begin : p1_payload_mux
        if (op_uses_fma_c) begin
          p1_s1_load_c = fma_s1_comb;
        end else if (op_uses_rnd_pipe_c) begin
          p1_s1_load_c          = '0;
          p1_s1_load_c.special  = cvt_rnd_prep_c.special;
          p1_s1_load_c.sp_bits  = cvt_rnd_prep_c.sp_bits;
          p1_s1_load_c.sp_flags = cvt_rnd_prep_c.sp_flags;
          p1_s1_load_c.p_sign   = cvt_rnd_prep_c.sign_res;
          p1_s1_load_c.e_p_base = cvt_rnd_prep_c.t_s[14:0];
          p1_s1_load_c.pa[63:0] = cvt_rnd_prep_c.sum[63:0];
          p1_s1_load_c.pa[64]   = cvt_rnd_prep_c.sticky;
          p1_s1_load_c.pa[65]   = cvt_rnd_prep_c.nx_ovr;
          p1_s1_load_c.pa[66]   = cvt_rnd_prep_c.nx_val;
          p1_s1_load_c.pa[67]   = cvt_needs_norm_c;
        end else begin
          p1_s1_load_c          = '0;
          p1_s1_load_c.special  = 1'b1;
          p1_s1_load_c.sp_bits  = fast_res_c.bits;
          p1_s1_load_c.sp_flags = {fast_res_c.nv, fast_res_c.dz, fast_res_c.of,
                                   fast_res_c.uf, fast_res_c.nx};
        end
      end

      // Unpack non-FMA payload from `p1_s1_r` directly into `p2_s2_r` (bypasses FMA S2).
      fma_s2_t p2_rnd_unpack_c;
      always_comb begin : p2_unpack_mux
        p2_rnd_unpack_c           = '0;
        p2_rnd_unpack_c.special   = p1_s1_r.special;
        p2_rnd_unpack_c.sp_bits   = p1_s1_r.sp_bits;
        p2_rnd_unpack_c.sp_flags  = p1_s1_r.sp_flags;
        p2_rnd_unpack_c.sign_res  = p1_s1_r.p_sign;
        p2_rnd_unpack_c.t_s       = {p1_s1_r.e_p_base[14], p1_s1_r.e_p_base};
        p2_rnd_unpack_c.sum[63:0] = p1_s1_r.pa[63:0];
        p2_rnd_unpack_c.sticky    = p1_s1_r.pa[64];
        p2_rnd_unpack_c.nx_ovr    = p1_s1_r.pa[65];
        p2_rnd_unpack_c.nx_val    = p1_s1_r.pa[66];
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
            if (op_is_div_c) begin
              lat_r <= fast_div_eff_c ? FPU_LAT_DIV_R4 : FPU_LAT_DIV;
            end else if (op_is_sqrt_c) begin
              lat_r <= fast_div_eff_c ? FPU_LAT_SQRT_R4 : FPU_LAT_SQRT_P1;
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
            p2_is_fma_r <= p1_is_fma_r ? 1'b1 : p1_s1_r.pa[67];
          end else if (ds_to_p2_c) begin
            p2_valid_r  <= 1'b1;
            p2_is_fma_r <= 1'b0;
          end else if (p2_can_accept_c) begin
            p2_valid_r  <= 1'b0;
          end

          // Stage 1 valid
          if (accept_pipe_c) begin
            p1_valid_r  <= 1'b1;
            p1_is_fma_r <= op_uses_fma_c;
          end else if (p1_can_accept_c) begin
            p1_valid_r  <= 1'b0;
          end

          // Shared DIV/SQRT FSM
          if (accept_ds_c) begin
            ds_state_r   <= op_is_div_c ? DS_DIV : DS_SQRT;
            iter_r       <= 7'd0;
            ds_special_r <= ds_prep_c.special;
          end else if (ds_pflush_c || ds_to_p2_c) begin
            ds_state_r   <= DS_IDLE;
            iter_r       <= 7'd0;
            ds_special_r <= 1'b0;
          end else if (ds_live_c && !(div_done_c || sqrt_done_c)) begin
            iter_r <= iter_r + 7'd1;
          end
        end
      end

      // Bulk datapath / pipeline payload registers (no reset, written before read).
      always_ff @(posedge clk_i) begin : pipe_dp_payload
        if (accept_pipe_c) begin
          p1_s1_r  <= p1_s1_load_c;
          p1_fmt_r <= dst_fmt_c;
          p1_rm_r  <= req_rm_i;
          p1_rob_r <= req_rob_index_i;
          p1_gen_r <= req_rob_gen_i;
          p1_uop_r <= req_uop_index_i;
        end

        if (p1_to_p2_c) begin
          p2_s2_r  <= p1_is_fma_r ? fma_s2_comb : p2_rnd_unpack_c;
          p2_fmt_r <= p1_fmt_r;
          p2_rm_r  <= p1_rm_r;
          p2_rob_r <= p1_rob_r;
          p2_gen_r <= p1_gen_r;
          p2_uop_r <= p1_uop_r;
        end else if (ds_to_p2_c) begin
          p2_s2_r  <= ds_rnd_prep_c;
          p2_fmt_r <= ds_fmt_r;
          p2_rm_r  <= ds_rm_r;
          p2_rob_r <= ds_rob_r;
          p2_gen_r <= ds_gen_r;
          p2_uop_r <= ds_uop_r;
        end

        if (p2_to_res_c) begin
          res_data_r  <= s3_res_c.bits;
          res_flags_r <= {s3_res_c.nv, s3_res_c.dz, s3_res_c.of,
                          s3_res_c.uf, s3_res_c.nx};
          res_rob_r   <= p2_rob_r;
          res_gen_r   <= p2_gen_r;
          res_uop_r   <= p2_uop_r;
        end

        if (accept_ds_c) begin
          ds_fmt_r           <= dst_fmt_c;
          ds_rm_r            <= req_rm_i;
          ds_rob_r           <= req_rob_index_i;
          ds_gen_r           <= req_rob_gen_i;
          ds_uop_r           <= req_uop_index_i;
          ds_sign_r          <= ds_prep_c.sign;
          ds_qlead_r         <= ds_prep_c.qlead;
          ds_tail_nz_r       <= 1'b0;
          ds_rem_r           <= ds_prep_c.rem_init;
          ds_quot_r          <= 57'd0;
          ds_aux_r           <= ds_prep_c.aux_init;
          ds_exp_r           <= ds_prep_c.exp_init;
          ds_special_bits_r  <= ds_prep_c.result.bits;
          ds_special_flags_r <= {ds_prep_c.result.nv, ds_prep_c.result.dz,
                                 ds_prep_c.result.of, ds_prep_c.result.uf,
                                 ds_prep_c.result.nx};
        end else if (ds_live_c && !(div_done_c || sqrt_done_c)) begin
          ds_rem_r     <= ds_rem_n_c;
          ds_quot_r    <= ds_quot_n_c;
          ds_aux_r     <= ds_aux_n_c;
          ds_tail_nz_r <= ds_tail_nz_n_c;
        end
      end
    end else begin : g_legacy1
      // Legacy 1/66/58-cycle mode: zero intermediate FMA pipeline FFs, exact
      // same single shared datapath & rounder.
      logic ds_live_c, res_live_c;
      assign ds_live_c   = ds_active_c && !ds_pflush_c;
      assign res_live_c  = res_valid_r && !res_pflush_c;
      assign req_ready_o = !ds_active_c && (!res_live_c || res_ready_i) &&
                           !flush_cancel && !pflush_valid_i;
      assign o_busy      = res_valid_r || ds_active_c;

      assign fma_s2_in_c         = fma_s1_comb;
      assign rnd_in_sign_c       = s3_in_c.sign_res;
      assign rnd_in_exp_c        = rnd_exp_c;
      assign rnd_in_sig_c        = rnd_sig_c;
      assign rnd_in_sticky_c     = rnd_sticky_c;
      assign rnd_in_fc_c         = s3_fc_c;
      assign rnd_in_rm_c         = s3_rm_c;
      assign rnd_in_special_c    = s3_in_c.special;
      assign rnd_in_sp_bits_c    = s3_in_c.sp_bits;
      assign rnd_in_sp_flags_c   = s3_in_c.sp_flags;
      assign rnd_in_exact_zero_c = s3_is_fma_c && s3_in_c.exact_zero;
      assign rnd_in_nx_ovr_c     = s3_in_c.nx_ovr;
      assign rnd_in_nx_val_c     = s3_in_c.nx_val;
      assign rnd_deep_out_c      = '0;
      assign s3_norm_deep_c      = '0;

      always_comb begin : leg_rnd_mux
        if (ds_active_c) begin
          s3_in_c     = ds_rnd_prep_c;
          s3_is_fma_c = 1'b0;
          s3_fc_c     = ds_fmt_r;
          s3_rm_c     = ds_rm_r;
        end else if (op_uses_fma_c) begin
          s3_in_c     = fma_s2_comb;
          s3_is_fma_c = 1'b1;
          s3_fc_c     = dst_fmt_c;
          s3_rm_c     = req_rm_i;
        end else begin
          s3_in_c     = cvt_rnd_prep_c;
          s3_is_fma_c = cvt_needs_norm_c;
          s3_fc_c     = dst_fmt_c;
          s3_rm_c     = req_rm_i;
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
            if (op_is_div_c) begin
              ds_state_r   <= DS_DIV;
              iter_r       <= 7'd0;
              ds_special_r <= ds_prep_c.special;
              lat_r        <= fast_div_eff_c ? FPU_LAT_DIV_R4 : FPU_LAT_DIV;
              res_valid_r  <= 1'b0;
            end else if (op_is_sqrt_c) begin
              ds_state_r   <= DS_SQRT;
              iter_r       <= 7'd0;
              ds_special_r <= ds_prep_c.special;
              lat_r        <= fast_div_eff_c ? FPU_LAT_SQRT_R4 : FPU_LAT_SQRT;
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
            if (div_done_c || sqrt_done_c) begin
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
          if (op_is_div_c || op_is_sqrt_c) begin
            ds_fmt_r           <= dst_fmt_c;
            ds_rm_r            <= req_rm_i;
            ds_rob_r           <= req_rob_index_i;
            ds_gen_r           <= req_rob_gen_i;
            ds_uop_r           <= req_uop_index_i;
            ds_sign_r          <= ds_prep_c.sign;
            ds_qlead_r         <= ds_prep_c.qlead;
            ds_tail_nz_r       <= 1'b0;
            ds_rem_r           <= ds_prep_c.rem_init;
            ds_quot_r          <= 57'd0;
            ds_aux_r           <= ds_prep_c.aux_init;
            ds_exp_r           <= ds_prep_c.exp_init;
            ds_special_bits_r  <= ds_prep_c.result.bits;
            ds_special_flags_r <= {ds_prep_c.result.nv, ds_prep_c.result.dz,
                                   ds_prep_c.result.of, ds_prep_c.result.uf,
                                   ds_prep_c.result.nx};
          end else begin
            res_data_r  <= fast_res_c.bits;
            res_flags_r <= {fast_res_c.nv, fast_res_c.dz, fast_res_c.of,
                            fast_res_c.uf, fast_res_c.nx};
            res_rob_r   <= req_rob_index_i;
            res_gen_r   <= req_rob_gen_i;
            res_uop_r   <= req_uop_index_i;
          end
        end else if (ds_live_c) begin
          if (div_done_c || sqrt_done_c) begin
            res_data_r  <= s3_res_c.bits;
            res_flags_r <= {s3_res_c.nv, s3_res_c.dz, s3_res_c.of,
                            s3_res_c.uf, s3_res_c.nx};
            res_rob_r   <= ds_rob_r;
            res_gen_r   <= ds_gen_r;
            res_uop_r   <= ds_uop_r;
          end else begin
            ds_rem_r     <= ds_rem_n_c;
            ds_quot_r    <= ds_quot_n_c;
            ds_aux_r     <= ds_aux_n_c;
            ds_tail_nz_r <= ds_tail_nz_n_c;
          end
        end
      end
    end
  endgenerate

endmodule : mosaic_fpu

`resetall
`default_nettype wire
