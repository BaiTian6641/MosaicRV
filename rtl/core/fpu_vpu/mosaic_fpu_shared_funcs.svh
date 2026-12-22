// SPDX-License-Identifier: Apache-2.0
// Shared types, numeric helpers (`mosaic_fpu_numeric.svh`), and non-FMA
// helper functions included by both `mosaic_fpu` and `mosaic_fpu_pipe_deep`.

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
          else                out.cvt_res.nx = inexact;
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
        // Intel x87 FIST/FISTP/FISTTP signed indefinite is smin (0x8000...);
        // RISC-V signed saturating FP64/32/16/BF16 returns smax.
        out.cvt_res.bits = is_eff ? (is_fp80 ? smin : smax) : umax;
      end else if (ua.is_inf || (exp_s >= exp_ext_s_t'(64))) begin
        out.cvt_res.nv = 1'b1;
        if (is_eff) begin
          out.cvt_res.bits = (is_fp80 || ua.sign) ? smin : smax;
        end else begin
          out.cvt_res.bits = ua.sign ? 64'd0 : umax;
        end
      end else if (ua.is_zero) begin
        out.cvt_res.bits = 64'd0;
      end else if (!is_eff) begin
        if (ua.sign) begin
          if (mag65 != 65'd0) out.cvt_res.nv = 1'b1;
          else                out.cvt_res.nx = inexact;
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
            out.cvt_res.bits = is_fp80 ? smin : smax;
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
