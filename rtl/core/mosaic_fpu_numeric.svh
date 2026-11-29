// ============================================================================
// mosaic_fpu_numeric.svh -- Unified 4-format (D/S/H/BF16) arithmetic, 3-stage
// FMA core, shared restoring div/sqrt engine, and vector numeric helpers for
// `mosaic_fpu` (Wave 13C-1).
//
// This file is `include`d inside the body of `mosaic_fpu`, after the mutant
// localparams and core typedefs (`fp_unpack_t`, `fp_round_t`, `fp_result_t`,
// `fp_sext14`). It is not a standalone compilation unit.
//
// Key architectural invariants:
//   * ONE single 53x53-bit significand multiplier shared across FADD/FSUB/FMUL
//     and all four R4 FMA variants across FP64 (D), FP32 (S), FP16 (H / Zfh),
//     and BF16 (Zfbfmin).
//   * ONE single 108-bit alignment right-shifter (sticky-accumulating), ONE
//     109-bit add/sub, ONE balanced 7-level LZC + 109-bit left normalizer,
//     and ONE unified 4-format `fpuc_round_pack` rounder across the entire FPU.
//   * ONE shared 60-bit restoring subtractor & register bank serving both
//     division and square root across D/S/H/BF16 with zero `$div`/`$mod`.
//   * Zero double rounding anywhere; tininess detected strictly after rounding.
// ============================================================================

  // ------------------------------------------------------- format plumbing
  localparam int unsigned FPU_SQRT_BITS = 57;    // 57 root bits (bit 56 = 1)
  localparam logic [7:0]  FPU_LAT_SQRT  = 8'd58; // legacy 57 steps + accept

  typedef enum logic [1:0] {
    FPU_FMT_D    = 2'd0,
    FPU_FMT_S    = 2'd1,
    FPU_FMT_H    = 2'd2,
    FPU_FMT_BF16 = 2'd3
  } fpuc_fmt_e;

  // Base operation format: honours optional 2-bit extended format port
  // (`req_fmt_ext_en_i`/`req_fmt_ext_i`) for full Zfh (H) and Zfbfmin (BF16)
  // while preserving 100% legacy behavior when `req_fmt_ext_en_i == 1'b0`.
  function automatic logic [1:0] fpuc_op_fmt(input mosaic_pkg::fp_op_e op,
                                             input logic               fmt,
                                             input logic               ext_en,
                                             input logic [1:0]         ext_fmt);
    logic [1:0] base_fc;
    begin
      base_fc = ext_en ? ext_fmt : (fmt ? FPU_FMT_S : FPU_FMT_D);
      unique case (op)
        mosaic_pkg::FP_DIV_H, mosaic_pkg::FP_SQRT_H,
        mosaic_pkg::FP_MADD_H, mosaic_pkg::FP_MSUB_H,
        mosaic_pkg::FP_NMADD_H, mosaic_pkg::FP_NMSUB_H,
        mosaic_pkg::FP_MV_X_H, mosaic_pkg::FP_MV_H_X:
          fpuc_op_fmt = (ext_en && (ext_fmt == FPU_FMT_BF16)) ? FPU_FMT_BF16 : FPU_FMT_H;
        default: fpuc_op_fmt = base_fc;
      endcase
    end
  endfunction

  // Source format for the shared unpackers (differs from op_fmt only for
  // cross-format conversions, ROD, and fcvtmod.w.d).
  function automatic logic [1:0] fpuc_src_fmt(input mosaic_pkg::fp_op_e op,
                                              input logic [1:0]         op_fc,
                                              input logic               ext_en,
                                              input logic [1:0]         ext_fmt);
    logic is_bf16_ext;
    begin
      is_bf16_ext = ext_en && (ext_fmt == FPU_FMT_BF16);
      unique case (op)
        mosaic_pkg::FP_CVT_FS:      fpuc_src_fmt = is_bf16_ext ? FPU_FMT_S    : FPU_FMT_D;
        mosaic_pkg::FP_CVT_SF:      fpuc_src_fmt = is_bf16_ext ? FPU_FMT_BF16 : FPU_FMT_S;
        mosaic_pkg::FP_CVT_S_H:     fpuc_src_fmt = is_bf16_ext ? FPU_FMT_BF16 : FPU_FMT_H;
        mosaic_pkg::FP_CVT_D_H:     fpuc_src_fmt = is_bf16_ext ? FPU_FMT_BF16 : FPU_FMT_H;
        mosaic_pkg::FP_CVT_H_S:     fpuc_src_fmt = FPU_FMT_S;
        mosaic_pkg::FP_CVT_H_D:     fpuc_src_fmt = FPU_FMT_D;
        mosaic_pkg::FP_CVT_F_F_ROD: fpuc_src_fmt = FPU_FMT_D;
        mosaic_pkg::FP_CVTMOD:      fpuc_src_fmt = FPU_FMT_D;
        default:                    fpuc_src_fmt = op_fc;
      endcase
    end
  endfunction

  // Destination format for packing / rounding.
  function automatic logic [1:0] fpuc_dst_fmt(input mosaic_pkg::fp_op_e op,
                                              input logic [1:0]         op_fc,
                                              input logic               ext_en,
                                              input logic [1:0]         ext_fmt);
    logic is_bf16_ext;
    begin
      is_bf16_ext = ext_en && (ext_fmt == FPU_FMT_BF16);
      unique case (op)
        mosaic_pkg::FP_CVT_FS:      fpuc_dst_fmt = is_bf16_ext ? FPU_FMT_BF16 : FPU_FMT_S;
        mosaic_pkg::FP_CVT_SF:      fpuc_dst_fmt = is_bf16_ext ? FPU_FMT_S    : FPU_FMT_D;
        mosaic_pkg::FP_CVT_S_H:     fpuc_dst_fmt = FPU_FMT_S;
        mosaic_pkg::FP_CVT_D_H:     fpuc_dst_fmt = FPU_FMT_D;
        mosaic_pkg::FP_CVT_H_S:     fpuc_dst_fmt = is_bf16_ext ? FPU_FMT_BF16 : FPU_FMT_H;
        mosaic_pkg::FP_CVT_H_D:     fpuc_dst_fmt = is_bf16_ext ? FPU_FMT_BF16 : FPU_FMT_H;
        mosaic_pkg::FP_CVT_F_F_ROD: fpuc_dst_fmt = FPU_FMT_S;
        mosaic_pkg::FP_CVTMOD:      fpuc_dst_fmt = FPU_FMT_D;
        default:                    fpuc_dst_fmt = op_fc;
      endcase
    end
  endfunction

  // ------------------------------------------------ balanced O(log N) trees
  function automatic logic [5:0] fp_lzc64(input logic [63:0] v);
    logic [31:0] v32;
    logic [15:0] v16;
    logic [7:0]  v8;
    logic [3:0]  v4;
    logic [1:0]  v2;
    logic        hi32, hi16, hi8, hi4, hi2;
    begin
      hi32 = |v[63:32];
      v32  = hi32 ? v[63:32] : v[31:0];
      hi16 = |v32[31:16];
      v16  = hi16 ? v32[31:16] : v32[15:0];
      hi8  = |v16[15:8];
      v8   = hi8  ? v16[15:8]  : v16[7:0];
      hi4  = |v8[7:4];
      v4   = hi4  ? v8[7:4]    : v8[3:0];
      hi2  = |v4[3:2];
      v2   = hi2  ? v4[3:2]    : v4[1:0];
      fp_lzc64 = {!hi32, !hi16, !hi8, !hi4, !hi2, !v2[1]};
    end
  endfunction

  function automatic logic [5:0] fp_lzc52(input logic [51:0] v);
    fp_lzc52 = fp_lzc64({v, 12'd0});
  endfunction

  function automatic logic [6:0] fp_lzc109(input logic [108:0] v);
    logic [127:0] v128;
    logic         hi64;
    logic [63:0]  v64;
    begin
      v128 = {v, 19'd0};
      hi64 = |v128[127:64];
      v64  = hi64 ? v128[127:64] : v128[63:0];
      fp_lzc109 = {!hi64, fp_lzc64(v64)};
    end
  endfunction

  // 6-stage sticky-accumulating barrel right shifter over 56 bits.
  // Returns {sticky_bit, shifted_value[55:0]}.
  function automatic logic [56:0] fp_rshift56_sticky(input logic [55:0] v_in,
                                                     input logic [5:0]  sh,
                                                     input logic        ovf);
    logic [55:0] v;
    logic        st;
    begin
      if (ovf) begin
        v  = 56'd0;
        st = |v_in;
      end else begin
        v  = v_in;
        st = 1'b0;
        if (sh[5]) begin st = st | (|v[31:0]); v = {32'd0, v[55:32]}; end
        if (sh[4]) begin st = st | (|v[15:0]); v = {16'd0, v[55:16]}; end
        if (sh[3]) begin st = st | (|v[7:0]);  v = {8'd0,  v[55:8]};  end
        if (sh[2]) begin st = st | (|v[3:0]);  v = {4'd0,  v[55:4]};  end
        if (sh[1]) begin st = st | (|v[1:0]);  v = {2'd0,  v[55:2]};  end
        if (sh[0]) begin st = st | v[0];       v = {1'b0,  v[55:1]};  end
      end
      fp_rshift56_sticky = {st, v};
    end
  endfunction

  // 7-stage sticky-accumulating barrel right shifter over 108 bits.
  // Returns {sticky_bit, shifted_value[107:0]}.
  function automatic logic [108:0] fp_rshift108_sticky(input logic [107:0] v_in,
                                                       input logic [6:0]   sh,
                                                       input logic         ovf);
    logic [107:0] v;
    logic         st;
    begin
      if (ovf) begin
        v  = 108'd0;
        st = |v_in;
      end else begin
        v  = v_in;
        st = 1'b0;
        if (sh[6]) begin st = st | (|v[63:0]); v = {64'd0, v[107:64]}; end
        if (sh[5]) begin st = st | (|v[31:0]); v = {32'd0, v[107:32]}; end
        if (sh[4]) begin st = st | (|v[15:0]); v = {16'd0, v[107:16]}; end
        if (sh[3]) begin st = st | (|v[7:0]);  v = {8'd0,  v[107:8]};  end
        if (sh[2]) begin st = st | (|v[3:0]);  v = {4'd0,  v[107:4]};  end
        if (sh[1]) begin st = st | (|v[1:0]);  v = {2'd0,  v[107:2]};  end
        if (sh[0]) begin st = st | v[0];       v = {1'b0,  v[107:1]};  end
      end
      fp_rshift108_sticky = {st, v};
    end
  endfunction

  // ------------------------------------------- unified 4-format constructors
  function automatic logic [63:0] fpuc_canon_nan(input logic [1:0] fc);
    unique case (fc)
      FPU_FMT_D:    fpuc_canon_nan = MutNonCanon ? 64'h7FF8_0000_0000_0001
                                                 : 64'h7FF8_0000_0000_0000;
      FPU_FMT_S:    fpuc_canon_nan = MutNonCanon ? 64'h0000_0000_7FC0_0001
                                                 : 64'h0000_0000_7FC0_0000;
      FPU_FMT_H:    fpuc_canon_nan = MutNonCanon ? 64'h0000_0000_0000_7E01
                                                 : 64'h0000_0000_0000_7E00;
      default:      fpuc_canon_nan = MutNonCanon ? 64'h0000_0000_0000_7FC1
                                                 : 64'h0000_0000_0000_7FC0; // BF16
    endcase
  endfunction

  function automatic logic [63:0] fpuc_inf(input logic sign, input logic [1:0] fc);
    unique case (fc)
      FPU_FMT_D:    fpuc_inf = {sign, 11'h7FF, 52'd0};
      FPU_FMT_S:    fpuc_inf = {32'd0, sign, 8'hFF, 23'd0};
      FPU_FMT_H:    fpuc_inf = {48'd0, sign, 5'h1F, 10'd0};
      default:      fpuc_inf = {48'd0, sign, 8'hFF, 7'd0}; // BF16
    endcase
  endfunction

  function automatic logic [63:0] fpuc_zero(input logic sign, input logic [1:0] fc);
    unique case (fc)
      FPU_FMT_D:    fpuc_zero = {sign, 63'd0};
      FPU_FMT_S:    fpuc_zero = {32'd0, sign, 31'd0};
      FPU_FMT_H:    fpuc_zero = {48'd0, sign, 15'd0};
      default:      fpuc_zero = {48'd0, sign, 15'd0}; // BF16
    endcase
  endfunction

  function automatic logic [63:0] fpuc_max(input logic sign, input logic [1:0] fc);
    unique case (fc)
      FPU_FMT_D:    fpuc_max = {sign, 11'h7FE, 52'hF_FFFF_FFFF_FFFF};
      FPU_FMT_S:    fpuc_max = {32'd0, sign, 8'hFE, 23'h7FFFFF};
      FPU_FMT_H:    fpuc_max = {48'd0, sign, 5'h1E, 10'h3FF};
      default:      fpuc_max = {48'd0, sign, 8'hFE, 7'h7F}; // BF16 (0x7F7F / 0xFF7F)
    endcase
  endfunction

  function automatic logic [63:0] fpuc_with_sign(input logic [63:0] bits,
                                                 input logic        sign,
                                                 input logic [1:0]  fc);
    unique case (fc)
      FPU_FMT_D:    fpuc_with_sign = {sign, bits[62:0]};
      FPU_FMT_S:    fpuc_with_sign = {32'd0, sign, bits[30:0]};
      FPU_FMT_H:    fpuc_with_sign = {48'd0, sign, bits[14:0]};
      default:      fpuc_with_sign = {48'd0, sign, bits[14:0]}; // BF16
    endcase
  endfunction

  // ------------------------------------------------ unified 4-format unpack
  // Left-aligns every format's fraction to bit 51 so that:
  //   * frac_zero, is_snan (!frac52[51]), normal mant ({1'b1, frac52}), and
  //     subnormal normalization ({1'b0, frac52} << (lzc + 1)) are identical
  //     across D, S, H, and BF16 with ZERO format-dependent barrel shifters.
  function automatic fp_unpack_t fpuc_unpack(input logic [63:0] bits,
                                             input logic [1:0]  fc);
    fp_unpack_t         r;
    logic [10:0]        exp_raw, exp_max;
    logic signed [13:0] bias;
    logic [51:0]        frac52;
    logic               frac_zero;
    logic [5:0]         lzc;
    begin
      unique case (fc)
        FPU_FMT_D: begin
          r.sign  = bits[63];
          exp_raw = bits[62:52];
          exp_max = 11'd2047;
          bias    = 14'sd1023;
          frac52  = bits[51:0];
        end
        FPU_FMT_S: begin
          r.sign  = bits[31];
          exp_raw = {3'b000, bits[30:23]};
          exp_max = 11'd255;
          bias    = 14'sd127;
          frac52  = {bits[22:0], 29'd0};
        end
        FPU_FMT_H: begin
          r.sign  = bits[15];
          exp_raw = {6'b000000, bits[14:10]};
          exp_max = 11'd31;
          bias    = 14'sd15;
          frac52  = {bits[9:0], 42'd0};
        end
        default: begin // FPU_FMT_BF16
          r.sign  = bits[15];
          exp_raw = {3'b000, bits[14:7]};
          exp_max = 11'd255;
          bias    = 14'sd127;
          frac52  = {bits[6:0], 45'd0};
        end
      endcase

      frac_zero = (frac52 == 52'd0);
      lzc       = fp_lzc52(frac52);

      r.is_zero = 1'b0;
      r.is_sub  = 1'b0;
      r.is_inf  = 1'b0;
      r.is_nan  = 1'b0;
      r.is_snan = 1'b0;
      r.exp     = 14'sd0;
      r.mant    = 53'd0;

      if (exp_raw == 11'd0) begin
        if (frac_zero) begin
          r.is_zero = 1'b1;
          r.exp     = -14'sd4096;
        end else begin
          r.is_sub = 1'b1;
          r.mant   = {1'b0, frac52} << (lzc + 6'd1);
          r.exp    = -bias - $signed({8'b0, lzc});
        end
      end else if (exp_raw == exp_max) begin
        r.is_inf  = frac_zero;
        r.is_nan  = !frac_zero;
        r.is_snan = !frac_zero && !frac52[51];
        r.mant    = {1'b0, frac52};
      end else begin
        r.mant = {1'b1, frac52};
        r.exp  = $signed({3'b000, exp_raw}) - bias;
      end
      return r;
    end
  endfunction

  // ----------------------------------------- unified 4-format round & pack
  // Single rounding boundary for the entire FPU (D, S, H, BF16).
  // Input invariant: sig[55] == 1'b1 (value = 2^exp * sig / 2^55 + sticky).
  // Every format has base_drop = 55 - fw >= 3, so sh_gr = drop - 2 >= 1
  // ALWAYS; guard sits at v[1], round at v[0], sticky from barrel shift.
  function automatic fp_round_t fpuc_round_pack(input logic               sign,
                                                input logic signed [13:0] exp,
                                                input logic [55:0]        sig,
                                                input logic               sticky,
                                                input logic [1:0]         fc,
                                                input logic [2:0]         rm);
    fp_round_t          r;
    logic [5:0]         norm_sh_gr;
    logic signed [15:0] exp_s, emin_s, max_s, tiny_const_s, sh_gr_tiny_s;
    logic signed [15:0] exp_field_s, exp_norm_base_s;
    logic               is_tiny_in, sh_ovf;
    logic [5:0]         sh_gr;
    logic [56:0]        sh_res;
    logic [53:0]        q;
    logic [54:0]        sum55;
    logic               g, rb, sb, inexact, inc, carry, hidden;
    logic [2:0]         rm_eff;
    begin
      rm_eff = (MutCvtHAlwaysRne && (fc == FPU_FMT_H)) ? mosaic_pkg::FP_RM_RNE : rm;
      // Pre-folded format constants:
      //   norm_sh_gr   = base_drop - 2 = (55 - fw) - 2
      //   tiny_const_s = emin + norm_sh_gr
      unique case (fc)
        FPU_FMT_D:    begin emin_s = -16'sd1022; max_s = 16'sd2047; norm_sh_gr = 6'd1;  tiny_const_s = -16'sd1021; end
        FPU_FMT_S:    begin emin_s = -16'sd126;  max_s = 16'sd255;  norm_sh_gr = 6'd30; tiny_const_s = -16'sd96;   end
        FPU_FMT_H:    begin emin_s = -16'sd14;   max_s = 16'sd31;   norm_sh_gr = 6'd43; tiny_const_s =  16'sd29;   end
        default:      begin emin_s = -16'sd126;  max_s = 16'sd255;  norm_sh_gr = 6'd46; tiny_const_s = -16'sd80;   end
      endcase

      exp_s        = fp_sext14(exp);
      is_tiny_in   = (exp_s < emin_s);
      sh_gr_tiny_s = tiny_const_s - exp_s;
      sh_ovf       = is_tiny_in && (sh_gr_tiny_s >= 16'sd56);
      sh_gr        = is_tiny_in ? sh_gr_tiny_s[5:0] : norm_sh_gr;

      sh_res = fp_rshift56_sticky(sig, sh_gr, sh_ovf);
      q      = sh_res[55:2];
      g      = sh_res[1];
      rb     = sh_res[0];
      sb     = sh_res[56] | sticky;

      inexact = g | rb | sb;
      unique case (rm_eff)
        mosaic_pkg::FP_RM_RNE: inc = MutTieAway ? g : (g & (rb | sb | q[0]));
        mosaic_pkg::FP_RM_RTZ: inc = 1'b0;
        mosaic_pkg::FP_RM_RDN: inc = (sign == 1'b1) & inexact;
        mosaic_pkg::FP_RM_RUP: inc = (sign == 1'b0) & inexact;
        mosaic_pkg::FP_RM_RMM: inc = g;
        default:               inc = MutTieAway ? g : (g & (rb | sb | q[0]));
      endcase

      sum55 = {1'b0, q} + {54'd0, inc};
      unique case (fc)
        FPU_FMT_D:    begin carry = sum55[53]; hidden = sum55[52]; end
        FPU_FMT_S:    begin carry = sum55[24]; hidden = sum55[23]; end
        FPU_FMT_H:    begin carry = sum55[11]; hidden = sum55[10]; end
        default:      begin carry = sum55[8];  hidden = sum55[7];  end
      endcase

      exp_norm_base_s = is_tiny_in ? 16'sd0 : (exp_s - emin_s);
      if (carry) begin
        exp_field_s = exp_norm_base_s + 16'sd2;
      end else if (hidden) begin
        exp_field_s = exp_norm_base_s + 16'sd1;
      end else begin
        exp_field_s = 16'sd0;
      end

      if (exp_field_s >= max_s) begin
        r.of = 1'b1;
        r.nx = 1'b1;
        r.uf = 1'b0;
        if ((rm_eff == mosaic_pkg::FP_RM_RTZ) ||
            ((rm_eff == mosaic_pkg::FP_RM_RUP) && (sign == 1'b1)) ||
            ((rm_eff == mosaic_pkg::FP_RM_RDN) && (sign == 1'b0))) begin
          r.bits = fpuc_max(sign, fc);
        end else begin
          r.bits = fpuc_inf(sign, fc);
        end
      end else begin
        r.of = 1'b0;
        r.nx = MutDropNx ? 1'b0 : inexact;
        r.uf = (MutTininessBefore ? is_tiny_in : (exp_field_s == 16'sd0)) & inexact;
        if (MutFlushSub && (exp_field_s == 16'sd0) && inexact) begin
          r.bits = fpuc_zero(sign, fc);
        end else begin
          unique case (fc)
            FPU_FMT_D:    r.bits = {sign, exp_field_s[10:0], sum55[51:0]};
            FPU_FMT_S:    r.bits = {32'd0, sign, exp_field_s[7:0], sum55[22:0]};
            FPU_FMT_H:    r.bits = {48'd0, sign, exp_field_s[4:0], sum55[9:0]};
            default:      r.bits = {48'd0, sign, exp_field_s[7:0], sum55[6:0]};
          endcase
        end
      end
      return r;
    end
  endfunction

  // ==========================================================================
  // Unified 3-Stage FMA Datapath (handles FADD, FSUB, FMUL, FMADD/MSUB/NMADD/
  // NMSUB across D, S, H, and BF16 using ONE single 53x53 multiplier).
  // ==========================================================================
  typedef struct packed {
    logic               special;
    logic [4:0]         sp_flags;
    logic [63:0]        sp_bits;
    logic               p_sign;
    logic               c_sign;
    logic               c_is_zero;
    logic signed [14:0] e_p_base;  // ea + eb (15-bit signed, covers [-2148..+2046])
    logic signed [13:0] ec;
    logic [105:0]       pa;        // exact 53x53 significand product
    logic [52:0]        mc;        // addend 53-bit significand
  } fma_s1_t;

  typedef struct packed {
    logic               special;
    logic [4:0]         sp_flags;
    logic [63:0]        sp_bits;
    logic               exact_zero;
    logic               sign_res;
    logic signed [15:0] t_s;       // window anchor exp (or pre-norm exp[13:0])
    logic [108:0]       sum;       // 109-bit FMA sum (or [55:0] pre-norm sig56)
    logic               sticky;
    logic               nx_ovr;    // 1 = override rounder NX (fround/froundnx)
    logic               nx_val;
  } fma_s2_t;

  // Stage 1: special-case detection + single 53x53 significand multiply.
  function automatic fma_s1_t fp_fma_stage1(input fp_unpack_t  ua,
                                            input fp_unpack_t  ub_mul,
                                            input fp_unpack_t  uc_add,
                                            input logic [63:0] a_raw,
                                            input logic [63:0] c_raw,
                                            input logic [1:0]  fc,
                                            input logic [2:0]  rm,
                                            input logic        neg_p,
                                            input logic        neg_c,
                                            input logic        is_addsub,
                                            input logic        is_mul);
    fma_s1_t            s1;
    logic               p_sign, c_sign, zero_sign;
    logic signed [15:0] epb;
    begin
      s1         = '0;
      p_sign     = ua.sign ^ ub_mul.sign ^ neg_p;
      c_sign     = is_mul ? p_sign : (uc_add.sign ^ neg_c);
      s1.p_sign  = p_sign;
      s1.c_sign  = c_sign;
      s1.c_is_zero = is_mul ? 1'b1 : uc_add.is_zero;

      epb         = fp_sext14(ua.exp) + fp_sext14(ub_mul.exp);
      s1.e_p_base = epb[14:0];
      s1.ec       = uc_add.exp;
      s1.mc       = is_mul ? 53'd0 : uc_add.mant;
      // ONE single 53x53 unsigned significand multiplier for the whole FPU!
      s1.pa       = ua.mant * ub_mul.mant;

      if ((ua.is_inf && ub_mul.is_zero) || (ua.is_zero && ub_mul.is_inf)) begin
        // 0 * inf raises NV even when the addend is a quiet NaN.
        s1.special  = 1'b1;
        s1.sp_flags = 5'b10000;
        s1.sp_bits  = fpuc_canon_nan(fc);
      end else if (ua.is_nan || ub_mul.is_nan || (!is_mul && uc_add.is_nan)) begin
        s1.special  = 1'b1;
        s1.sp_flags = {ua.is_snan | ub_mul.is_snan | (!is_mul && uc_add.is_snan), 4'b0000};
        s1.sp_bits  = fpuc_canon_nan(fc);
      end else if (ua.is_inf || ub_mul.is_inf) begin
        s1.special = 1'b1;
        if (!is_mul && uc_add.is_inf && (c_sign != p_sign)) begin
          s1.sp_flags = 5'b10000;
          s1.sp_bits  = fpuc_canon_nan(fc);
        end else begin
          s1.sp_bits  = fpuc_inf(p_sign, fc);
        end
      end else if (!is_mul && uc_add.is_inf) begin
        s1.special = 1'b1;
        s1.sp_bits = fpuc_inf(c_sign, fc);
      end else if (ua.is_zero || ub_mul.is_zero) begin
        s1.special = 1'b1;
        if (is_mul || uc_add.is_zero) begin
          zero_sign  = (p_sign == c_sign) ? p_sign
                                          : (rm == mosaic_pkg::FP_RM_RDN);
          s1.sp_bits = fpuc_zero(zero_sign, fc);
        end else begin
          s1.sp_bits = fpuc_with_sign(c_raw, c_sign, fc);
        end
      end else if (is_addsub && uc_add.is_zero) begin
        // Finite nonzero + (+/-0) = exact a_raw with ua.sign, no flags.
        s1.special = 1'b1;
        s1.sp_bits = fpuc_with_sign(a_raw, ua.sign, fc);
      end
      return s1;
    end
  endfunction

  // Stage 2: single 108-bit sticky-accumulating alignment right-shifter +
  // single 109-bit add/subtractor.
  function automatic fma_s2_t fp_fma_stage2(input fma_s1_t s1);
    fma_s2_t            s2;
    logic signed [15:0] e_pm, ec_s, t_s, diff_s;
    logic [107:0]       pa_top, c_top, big_op, sml_in, sml_sh, op_a, op_b;
    logic [108:0]       sh_res, sum;
    logic               p_top_sel, sh_ovf, sml_sticky, big_sign, sml_sign;
    logic               eff_sub, swap_ab, sub_borrow;
    begin
      s2          = '0;
      s2.special  = s1.special;
      s2.sp_flags = s1.sp_flags;
      s2.sp_bits  = s1.sp_bits;

      e_pm   = {s1.e_p_base[14], s1.e_p_base} + (s1.pa[105] ? 16'sd1 : 16'sd0);
      ec_s   = fp_sext14(s1.ec);
      pa_top = s1.pa[105] ? {s1.pa, 2'b00} : {s1.pa[104:0], 3'b000};
      c_top  = s1.c_is_zero ? 108'd0 : {s1.mc, 55'd0};

      p_top_sel = s1.c_is_zero || (e_pm >= ec_s);
      t_s       = p_top_sel ? e_pm : ec_s;
      diff_s    = s1.c_is_zero ? 16'sd0 : (p_top_sel ? (e_pm - ec_s) : (ec_s - e_pm));
      sh_ovf    = !s1.c_is_zero && (diff_s >= 16'sd108);

      big_op = p_top_sel ? pa_top : c_top;
      sml_in = p_top_sel ? c_top  : pa_top;

      sh_res     = fp_rshift108_sticky(sml_in, diff_s[6:0], sh_ovf);
      sml_sh     = sh_res[107:0];
      sml_sticky = sh_res[108];

      big_sign = p_top_sel ? s1.p_sign : s1.c_sign;
      sml_sign = p_top_sel ? s1.c_sign : s1.p_sign;
      eff_sub  = !s1.c_is_zero && (big_sign != sml_sign);

      // Magnitude swap can only happen when e_pm == ec_s (diff_s == 0, sml_sticky == 0):
      // comparing s1.mc > pa_top[107:55] runs in 53 bits IN PARALLEL with the shifter!
      swap_ab    = eff_sub && (e_pm == ec_s) && (s1.mc > pa_top[107:55]);
      op_a       = swap_ab ? sml_sh : big_op;
      op_b       = swap_ab ? big_op : sml_sh;
      sub_borrow = swap_ab ? 1'b0   : sml_sticky;

      // Single shared 109-bit adder/subtractor using 2's complement carry-in.
      sum = {1'b0, op_a} + {1'b0, eff_sub ? ~op_b : op_b} +
            {108'd0, eff_sub ? ~sub_borrow : 1'b0};
      if (eff_sub) begin
        sum[108]    = 1'b0;
        s2.sticky   = sub_borrow;
        s2.sign_res = swap_ab ? sml_sign : big_sign;
      end else begin
        s2.sticky   = sml_sticky;
        s2.sign_res = big_sign;
      end

      s2.t_s        = t_s;
      s2.sum        = sum;
      s2.exact_zero = (sum == 109'd0) && !s2.sticky;
      return s2;
    end
  endfunction

  // Stage 3 normalization helper (feeds the single shared `fpuc_round_pack`).
  typedef struct packed {
    logic [55:0]        sig;
    logic               sticky;
    logic signed [13:0] exp;
  } fma_norm_t;

  function automatic fma_norm_t fp_fma_stage3_norm(input fma_s2_t s2);
    fma_norm_t          n;
    logic [6:0]         lzc;
    logic [108:0]       norm;
    logic signed [15:0] exp_s;
    begin
      lzc      = fp_lzc109(s2.sum);
      norm     = s2.sum << lzc;
      exp_s    = s2.t_s + 16'sd1 - $signed({9'b0, lzc});
      n.sig    = norm[108:53];
      n.sticky = s2.sticky | (|norm[52:0]);
      n.exp    = exp_s[13:0];
      return n;
    end
  endfunction

  // ==========================================================================
  // Shared Restoring Division & Square Root Engine (D / S / H / BF16).
  // Both operations share the exact same 60-bit restoring subtractor and
  // working state registers (`ds_rem_r`, `ds_quot_r`, `ds_aux_r`).
  // ==========================================================================
  typedef struct packed {
    logic               special;
    fp_result_t         result;
    logic               sign;
    logic               qlead;
    logic [57:0]        rem_init;
    logic [53:0]        aux_init;  // div: {1'b0, mb[52:0]}; sqrt: a2[53:0]
    logic signed [13:0] exp_init;  // div: ea - eb;          sqrt: final exp
  } fp_ds_prep_t;

  function automatic fp_ds_prep_t fp_div_prep_u(input fp_unpack_t ua,
                                                input fp_unpack_t ub,
                                                input logic [1:0] fc);
    fp_ds_prep_t        p;
    logic               sign_res;
    logic signed [15:0] ediff;
    begin
      p        = '0;
      sign_res = ua.sign ^ ub.sign;
      p.sign   = sign_res;
      ediff    = fp_sext14(ua.exp) - fp_sext14(ub.exp);
      p.exp_init = ediff[13:0];
      p.aux_init = {1'b0, ub.mant};

      if (ua.mant >= ub.mant) begin
        p.qlead    = 1'b1;
        p.rem_init = {5'd0, ua.mant - ub.mant};
      end else begin
        p.qlead    = 1'b0;
        p.rem_init = {5'd0, ua.mant};
      end

      if (ua.is_nan || ub.is_nan) begin
        p.special     = 1'b1;
        p.result.nv   = ua.is_snan | ub.is_snan;
        p.result.bits = fpuc_canon_nan(fc);
      end else if ((ua.is_inf && ub.is_inf) || (ua.is_zero && ub.is_zero)) begin
        p.special     = 1'b1;
        p.result.nv   = 1'b1;
        p.result.bits = fpuc_canon_nan(fc);
      end else if (ua.is_inf) begin
        p.special     = 1'b1;
        p.result.bits = fpuc_inf(sign_res, fc);
      end else if (ub.is_inf) begin
        p.special     = 1'b1;
        p.result.bits = fpuc_zero(sign_res, fc);
      end else if (ub.is_zero) begin
        p.special     = 1'b1;
        p.result.dz   = 1'b1;
        p.result.bits = fpuc_inf(sign_res, fc);
      end else if (ua.is_zero) begin
        p.special     = 1'b1;
        p.result.bits = fpuc_zero(sign_res, fc);
      end
      return p;
    end
  endfunction

  function automatic fp_ds_prep_t fp_sqrt_prep_u(input fp_unpack_t ua,
                                                 input logic [1:0] fc);
    fp_ds_prep_t        p;
    logic signed [15:0] g, eout;
    logic               r;
    begin
      p      = '0;
      p.sign = 1'b0;

      if (ua.is_nan) begin
        p.special     = 1'b1;
        p.result.nv   = ua.is_snan;
        p.result.bits = fpuc_canon_nan(fc);
      end else if (ua.is_inf) begin
        p.special = 1'b1;
        if (ua.sign) begin
          p.result.nv   = 1'b1;
          p.result.bits = fpuc_canon_nan(fc);
        end else begin
          p.result.bits = fpuc_inf(1'b0, fc);
        end
      end else if (ua.is_zero) begin
        p.special     = 1'b1;
        p.result.bits = fpuc_zero(ua.sign, fc);
      end else if (ua.sign) begin
        p.special     = 1'b1;
        p.result.nv   = 1'b1;
        p.result.bits = fpuc_canon_nan(fc);
      end else begin
        // x = mant53 * 2^(exp - 52). Make exponent even -> a2 in [2^52, 2^54).
        // Scaled radicand R = a2 * 2^60 in [2^112, 2^114), so 57-step integer
        // root is guaranteed in [2^56, 2^57) with root[56] == 1'b1 ALWAYS.
        g          = fp_sext14(ua.exp) - 16'sd52;
        r          = g[0];
        p.aux_init = r ? {ua.mant, 1'b0} : {1'b0, ua.mant};
        eout       = 16'sd26 + ((g - (r ? 16'sd1 : 16'sd0)) >>> 1);
        p.exp_init = eout[13:0];
      end
      return p;
    end
  endfunction

  typedef struct packed {
    logic [57:0] rem;
    logic [56:0] quot;
    logic [53:0] aux;
    logic        ge;
  } fp_ds_step_t;

  // One shared restoring step for either DIV (`is_sqrt == 0`) or SQRT (`is_sqrt == 1`).
  // `shift_q` allows DIV to freeze `quot[55:0]` after 56 quotient bits during
  // legacy 65-step constant-time tail cycles while tracking remainder sticky.
  function automatic fp_ds_step_t fp_ds_step(input logic        is_sqrt,
                                             input logic        shift_q,
                                             input logic [57:0] rem,
                                             input logic [56:0] quot,
                                             input logic [53:0] aux);
    fp_ds_step_t s;
    logic [59:0] rem2, cand, diff;
    logic        ge;
    begin
      rem2 = is_sqrt ? {rem, aux[53:52]} : {6'd0, rem[52:0], 1'b0};
      cand = is_sqrt ? {1'b0, quot, 2'b01} : {7'd0, aux[52:0]};
      ge   = (rem2 >= cand);
      diff = ge ? (rem2 - cand) : rem2;

      s.rem  = diff[57:0];
      s.quot = shift_q ? {quot[55:0], ge} : quot;
      s.aux  = is_sqrt ? {aux[51:0], 2'b00} : aux;
      s.ge   = ge;
      return s;
    end
  endfunction

  // ==========================================================================
  // Internal vector-operation helpers (fp_op_e 44..46).
  // Mutant hooks live here so the control runner's occurrence check sees them.
  // ==========================================================================
`ifdef MOSAIC_FPU_MUTANT_ROD_TRUNC
  localparam bit MutRodTrunc = 1'b1;
`else
  localparam bit MutRodTrunc = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_REC7_ADDR
  localparam bit MutRec7Addr = 1'b1;
`else
  localparam bit MutRec7Addr = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_RSQRT7_HALF_SWAP
  localparam bit MutRsqrt7HalfSwap = 1'b1;
`else
  localparam bit MutRsqrt7HalfSwap = 1'b0;
`endif

  localparam logic [6:0] FPU_REC7_TBL [128] = '{
    127,125,123,121,119,117,116,114,112,110,109,107,105,104,102,100,
     99, 97, 96, 94, 93, 91, 90, 88, 87, 85, 84, 83, 81, 80, 79, 77,
     76, 75, 74, 72, 71, 70, 69, 68, 66, 65, 64, 63, 62, 61, 60, 59,
     58, 57, 56, 55, 54, 53, 52, 51, 50, 49, 48, 47, 46, 45, 44, 43,
     42, 41, 40, 40, 39, 38, 37, 36, 35, 35, 34, 33, 32, 31, 31, 30,
     29, 28, 28, 27, 26, 25, 25, 24, 23, 23, 22, 21, 21, 20, 19, 19,
     18, 17, 17, 16, 15, 15, 14, 14, 13, 12, 12, 11, 11, 10,  9,  9,
      8,  8,  7,  7,  6,  5,  5,  4,  4,  3,  3,  2,  2,  1,  1,  0
  };

  localparam logic [6:0] FPU_RSQRT7_EVEN [64] = '{
     52, 51, 50, 48, 47, 46, 44, 43, 42, 41, 40, 39, 38, 36, 35, 34,
     33, 32, 31, 30, 30, 29, 28, 27, 26, 25, 24, 23, 23, 22, 21, 20,
     19, 19, 18, 17, 16, 16, 15, 14, 14, 13, 12, 12, 11, 10, 10,  9,
      9,  8,  7,  7,  6,  6,  5,  4,  4,  3,  3,  2,  2,  1,  1,  0
  };

  localparam logic [6:0] FPU_RSQRT7_ODD [64] = '{
    127,125,123,121,119,118,116,114,113,111,109,108,106,105,103,102,
    100, 99, 97, 96, 95, 93, 92, 91, 90, 88, 87, 86, 85, 84, 83, 82,
     80, 79, 78, 77, 76, 75, 74, 73, 72, 71, 70, 70, 69, 68, 67, 66,
     65, 64, 63, 63, 62, 61, 60, 59, 59, 58, 57, 56, 56, 55, 54, 53
  };

  // Round-to-odd D -> S narrowing conversion (vfncvt.rod.f.f.w), consuming
  // already-unpacked `ua` with zero `$mul` and sticky-accumulating shifter.
  function automatic fp_result_t fp_cvt_f_f_rod(input fp_unpack_t ua,
                                                input logic       fmt_dst);
    fp_result_t         r;
    logic [5:0]         sh;
    logic signed [15:0] bias_d, two_bias_d, emin_d, e_s, expf_s, shn_s;
    logic [56:0]        sh_res;
    logic [55:0]        q, field;
    logic               dropped;
    logic [1:0]         dst_fc;
    begin
      r      = '0;
      dst_fc = fmt_dst ? FPU_FMT_S : FPU_FMT_D;
      if (ua.is_nan) begin
        r.nv   = ua.is_snan;
        r.bits = fpuc_canon_nan(dst_fc);
      end else if (ua.is_inf) begin
        r.bits = fpuc_inf(ua.sign, dst_fc);
      end else if (ua.is_zero) begin
        r.bits = fpuc_zero(ua.sign, dst_fc);
      end else begin
        e_s        = fp_sext14(ua.exp);
        bias_d     = fmt_dst ? 16'sd127 : 16'sd1023;
        two_bias_d = {bias_d[14:0], 1'b0};
        emin_d     = 16'sd1 - bias_d;
        sh         = fmt_dst ? 6'd29 : 6'd0;
        if (e_s >= emin_d) begin
          q       = fmt_dst ? {32'd0, ua.mant[52:29]} : {3'd0, ua.mant[52:0]};
          dropped = fmt_dst ? (|ua.mant[28:0]) : 1'b0;
          if (dropped && !MutRodTrunc) begin
            q[0] = 1'b1;
          end
          expf_s = e_s + bias_d;
          if (expf_s >= two_bias_d + 16'sd1) begin
            r.of   = 1'b1;
            r.nx   = 1'b1;
            r.bits = fpuc_max(ua.sign, dst_fc);
          end else if (fmt_dst) begin
            r.bits = {32'd0, ua.sign, expf_s[7:0], q[22:0]};
            r.nx   = dropped;
          end else begin
            r.bits = {ua.sign, expf_s[10:0], q[51:0]};
            r.nx   = dropped;
          end
        end else begin
          shn_s   = (emin_d - e_s) + $signed({10'b0, sh});
          sh_res  = fp_rshift56_sticky({3'd0, ua.mant}, shn_s[5:0], (shn_s >= 16'sd56));
          field   = sh_res[55:0];
          dropped = sh_res[56];
          if (dropped && !MutRodTrunc) begin
            field[0] = 1'b1;
          end
          r.uf = dropped;
          r.nx = dropped;
          if (fmt_dst) begin
            r.bits = {32'd0, ua.sign, 8'd0, field[22:0]};
          end else begin
            r.bits = {ua.sign, 11'd0, field[51:0]};
          end
        end
      end
      return r;
    end
  endfunction

  typedef struct packed {
    logic [6:0]         addr7;
    logic [5:0]         addr6;
    logic signed [15:0] e_norm;
  } fp_est_norm_t;

  function automatic fp_est_norm_t fp_est_norm(input fp_unpack_t ua,
                                               input logic       fmt);
    fp_est_norm_t       n;
    logic signed [15:0] bias_s, k_s;
    begin
      // Leading 1 of ua.mant is at bit 52.
      n.addr7 = ua.mant[51 -: 7];
      n.addr6 = ua.mant[51 -: 6];
      bias_s  = fmt ? 16'sd127 : 16'sd1023;
      if (ua.is_sub) begin
        k_s      = -bias_s - fp_sext14(ua.exp);
        n.e_norm = -k_s;
      end else begin
        n.e_norm = fp_sext14(ua.exp) + bias_s;
      end
      return n;
    end
  endfunction

  // vfrec7.v: consumes already-unpacked `ua`, zero `$mul`, 2:1 subnormal mux.
  function automatic fp_result_t fp_rec7(input fp_unpack_t ua,
                                         input logic       fmt,
                                         input logic [2:0] rm);
    fp_result_t         r;
    fp_est_norm_t       n;
    logic [6:0]         addr, sig7;
    logic signed [15:0] bias_s, two_bias_s, onorm_s;
    logic [1:0]         fc;
    begin
      r  = '0;
      fc = fmt ? FPU_FMT_S : FPU_FMT_D;
      if (ua.is_nan) begin
        r.nv   = ua.is_snan;
        r.bits = fpuc_canon_nan(fc);
      end else if (ua.is_zero) begin
        r.dz   = 1'b1;
        r.bits = fpuc_inf(ua.sign, fc);
      end else if (ua.is_inf) begin
        r.bits = fpuc_zero(ua.sign, fc);
      end else begin
        n          = fp_est_norm(ua, fmt);
        addr       = MutRec7Addr ? 7'(n.addr7 + 7'd1) : n.addr7;
        sig7       = FPU_REC7_TBL[addr];
        bias_s     = fmt ? 16'sd127 : 16'sd1023;
        two_bias_s = {bias_s[14:0], 1'b0};
        onorm_s    = two_bias_s - 16'sd1 - n.e_norm;
        if (onorm_s > two_bias_s) begin
          r.of = 1'b1;
          r.nx = 1'b1;
          if ((rm == mosaic_pkg::FP_RM_RTZ) ||
              ((rm == mosaic_pkg::FP_RM_RUP) && (ua.sign == 1'b1)) ||
              ((rm == mosaic_pkg::FP_RM_RDN) && (ua.sign == 1'b0))) begin
            r.bits = fpuc_max(ua.sign, fc);
          end else begin
            r.bits = fpuc_inf(ua.sign, fc);
          end
        end else if (onorm_s <= 16'sd0) begin
          // onorm_s is 0 or -1 for valid finite normal inputs.
          if (fmt) begin
            r.bits = (onorm_s == 16'sd0)
                ? {32'd0, ua.sign, 8'd0, 1'b1, sig7, 15'd0}
                : {32'd0, ua.sign, 8'd0, 1'b0, 1'b1, sig7, 14'd0};
          end else begin
            r.bits = (onorm_s == 16'sd0)
                ? {ua.sign, 11'd0, 1'b1, sig7, 44'd0}
                : {ua.sign, 11'd0, 1'b0, 1'b1, sig7, 43'd0};
          end
        end else if (fmt) begin
          r.bits = {32'd0, ua.sign, onorm_s[7:0], sig7, 16'b0};
        end else begin
          r.bits = {ua.sign, onorm_s[10:0], sig7, 45'b0};
        end
      end
      return r;
    end
  endfunction

  // vfrsqrt7.v: consumes already-unpacked `ua`, zero `$mul`.
  function automatic fp_result_t fp_rsqrt7(input fp_unpack_t ua,
                                           input logic       fmt);
    fp_result_t         r;
    fp_est_norm_t       n;
    logic [5:0]         sig6;
    logic [6:0]         sig7;
    logic signed [15:0] bias_s, three_bias_s, obias_s;
    logic               odd;
    logic [1:0]         fc;
    begin
      r  = '0;
      fc = fmt ? FPU_FMT_S : FPU_FMT_D;
      if (ua.is_nan) begin
        r.nv   = ua.is_snan;
        r.bits = fpuc_canon_nan(fc);
      end else if (ua.is_zero) begin
        r.dz   = 1'b1;
        r.bits = fpuc_inf(ua.sign, fc);
      end else if (ua.is_inf) begin
        if (ua.sign) begin
          r.nv   = 1'b1;
          r.bits = fpuc_canon_nan(fc);
        end else begin
          r.bits = fpuc_zero(1'b0, fc);
        end
      end else if (ua.sign) begin
        r.nv   = 1'b1;
        r.bits = fpuc_canon_nan(fc);
      end else begin
        n            = fp_est_norm(ua, fmt);
        sig6         = n.addr6;
        odd          = n.e_norm[0];
        sig7         = MutRsqrt7HalfSwap
            ? (odd ? FPU_RSQRT7_EVEN[sig6] : FPU_RSQRT7_ODD[sig6])
            : (odd ? FPU_RSQRT7_ODD[sig6]  : FPU_RSQRT7_EVEN[sig6]);
        bias_s       = fmt ? 16'sd127 : 16'sd1023;
        three_bias_s = bias_s + {bias_s[14:0], 1'b0};
        obias_s      = (three_bias_s - 16'sd1 - n.e_norm) >>> 1;
        if (fmt) begin
          r.bits = {32'd0, ua.sign, obias_s[7:0], sig7, 16'b0};
        end else begin
          r.bits = {ua.sign, obias_s[10:0], sig7, 45'b0};
        end
      end
      return r;
    end
  endfunction

// ============================================================================
// End of mosaic_fpu_numeric.svh
// ============================================================================
