// ============================================================================
// mosaic_fpu_numeric.svh -- the fused multiply-add, the square root, and the
// half-precision division / square-root instances for `mosaic_fpu`.
//
// This file is `include`d *inside* the body of `mosaic_fpu`, after the shared
// unpack/round helpers and before the combinational dispatch, so the functions
// below see `fp_unpack_t`, `fp_result_t`, `fp_round_t`, `fp_unpack`,
// `fp_unpack_h`, `fp_round_pack`, `fp_round_pack_h`, `fp_canon_nan`,
// `fp_inf_bits`, `fp_zero_bits`, `fp_max_bits`, `fp_inf_h`, `fp_zero_h`,
// `fp_max_h`, `fp_with_sign` and `fp_sext14` exactly as the rest of the module
// does. It is not a compilation unit of its own and is listed by no manifest
// until the integration edits land.
//
// --------------------------------------------------------------- the formats
//
// The request/response interface keeps its one-bit `req_fmt_i` for every
// operation with a single format, and names a half-precision operation in the
// operation itself -- the same convention Zfhmin/Zfa already use for
// `FP_CVT_S_H` and friends. Internally the arithmetic below works in a two-bit
// format code so that one datapath serves D, S and H; every difference between
// the three formats lives in the unpack, round, infinity/zero/NaN constructors
// and the sign mask, and nothing else.
//
// ------------------------------------------------------------ the FMA rule
//
// fmadd/fmsub/fnmadd/fnmsub are R4-type operations: they compute `a*b + c`
// with **one** rounding of the infinitely precise sum, never a rounded product
// followed by a rounded add. The datapath below enforces that structurally: the
// full 128-bit product of the two 64-bit significands is formed, the third
// operand is aligned against it in a fixed 130-bit window with a single sticky
// bit for everything shifted out, the window is added or subtracted once, and
// the result is normalised and handed to the *same* `fp_round_pack` /
// `fp_round_pack_h` the other arithmetic paths use. There is no code path that
// rounds the product first.
//
// The four sign variants are the ISA's:
//
//   fmadd   a*b + c
//   fmsub   a*b - c
//   fnmadd  -(a*b) - c
//   fnmsub  -(a*b) + c
//
// which is `neg_prod`/`neg_c` = (0,0), (0,1), (1,1), (1,0).
//
// The window is 130 bits, anchored with the larger term's leading one at the
// top. Both significands are 64 bits wide, so the exact product spans 128 bits
// and the third operand spans 64. The smaller term is right-shifted, with one
// sticky bit for what falls out, only when it lies below the window -- and then
// it is far below the larger term and cannot move the result's leading one.
// A cancellation can therefore reach the smaller term's last place only while
// that place is still inside the window, so the guard and round bits -- at most
// 54 bits (double) below the result's leading one -- are always present, and
// everything below the window is folded into the one sticky bit with the
// borrow-correcting `-1` the existing add/sub path uses.
//
// ------------------------------------------------------------ the sqrt rule
//
// The square root is a restoring digit-by-digit integer square root, one root
// bit per cycle, over a 114-bit radicand: the significand is shifted left by 48
// (so the root carries 57 significant bits -- more than the 55 double needs),
// and the remainder of that integer root is exactly the sticky bit the single
// rounding needs. `root < sqrt < root+1`, so the true value differs from the
// computed root by `f in [0,1)` in the root's last place, and `f != 0` iff the
// integer remainder is nonzero.
//
// The exponent is made even before the radicand is formed, so the root's
// exponent halves exactly, exactly as the reference does. A negative nonzero
// operand is invalid (`NV`, canonical NaN); a negative zero returns minus zero.
//
// ------------------------------------------------------- the division rule
//
// The restoring loop in `mosaic_fpu` already produces a truncated quotient and
// a nonzero-remainder sticky bit and rounds once. `fp_div_prep_fmt` extends the
// special-case table to H by reusing the same normalised (exponent, 64-bit
// significand) record `fp_unpack_h` produces, so the loop is unchanged and only
// the packer changes format.
// ============================================================================

  // ------------------------------------------------------- FMA/sqrt mutants
  // The three mutation hooks this file's functions read --
  // `MutFmaRs3Ignored`, `MutSqrtDropRem` and `MutDivDropSticky` -- are declared
  // with the module's other `MOSAIC_FPU_MUTANT_*` localparams in
  // `mosaic_fpu.sv`, so the control runner's occurrence check (which reads that
  // file) sees every define it claims to build.

  // ------------------------------------------------------- format plumbing
  localparam int unsigned FPU_FMA_W     = 130;   // FMA alignment window
  localparam int unsigned FPU_SQRT_W    = 114;   // sqrt radicand width
  localparam int unsigned FPU_SQRT_BITS = 57;    // sqrt root bits
  localparam int unsigned FPU_SQRT_SH   = 48;    // sqrt radicand scale (2^48)
  localparam logic [7:0]  FPU_LAT_SQRT  = 8'd58; // FPU_SQRT_BITS + 1

  typedef enum logic [1:0] {
    FPU_FMT_D = 2'd0,
    FPU_FMT_S = 2'd1,
    FPU_FMT_H = 2'd2
  } fpuc_fmt_e;

  // The format of an operation given the request's `req_fmt_i`. Only the
  // half-named operations are H; every other operation is single or double by
  // the side-band bit, as before.
  function automatic logic [1:0] fpuc_op_fmt(input mosaic_pkg::fp_op_e op,
                                             input logic            fmt);
    unique case (op)
      mosaic_pkg::FP_DIV_H, mosaic_pkg::FP_SQRT_H,
      mosaic_pkg::FP_MADD_H, mosaic_pkg::FP_MSUB_H,
      mosaic_pkg::FP_NMADD_H, mosaic_pkg::FP_NMSUB_H: fpuc_op_fmt = FPU_FMT_H;
      default: fpuc_op_fmt = fmt ? FPU_FMT_S : FPU_FMT_D;
    endcase
  endfunction

  function automatic fp_unpack_t fpuc_unpack(input logic [63:0] bits,
                                             input logic [1:0]  fc);
    fpuc_unpack = (fc == FPU_FMT_H) ? fp_unpack_h(bits) : fp_unpack(bits, fc[0]);
  endfunction

  function automatic logic [63:0] fpuc_canon_nan(input logic [1:0] fc);
    fpuc_canon_nan = (fc == FPU_FMT_H) ? {48'd0, 16'h7E00}
                                       : fp_canon_nan(fc[0]);
  endfunction

  function automatic logic [63:0] fpuc_inf(input logic sign, input logic [1:0] fc);
    fpuc_inf = (fc == FPU_FMT_H) ? fp_inf_h(sign) : fp_inf_bits(sign, fc[0]);
  endfunction

  function automatic logic [63:0] fpuc_zero(input logic sign, input logic [1:0] fc);
    fpuc_zero = (fc == FPU_FMT_H) ? fp_zero_h(sign) : fp_zero_bits(sign, fc[0]);
  endfunction

  // The half result is 16 bits wide and the upper 48 are the consumer's NaN
  // box, exactly as `fp_with_sign` treats the single form's ignored upper half.
  function automatic logic [63:0] fpuc_with_sign(input logic [63:0] bits,
                                                 input logic        sign,
                                                 input logic [1:0]  fc);
    fpuc_with_sign = (fc == FPU_FMT_H) ? {48'd0, sign, bits[14:0]}
                                       : fp_with_sign(bits, sign, fc[0]);
  endfunction

  function automatic fp_round_t fpuc_round(input logic               sign,
                                           input logic signed [13:0] exp,
                                           input logic [65:0]        sig,
                                           input logic               sticky,
                                           input logic [1:0]         fc,
                                           input logic [2:0]         rm);
    fpuc_round = (fc == FPU_FMT_H)
        ? fp_round_pack_h(sign, exp, sig, sticky, rm)
        : fp_round_pack(sign, exp, sig, sticky, fc[0], rm);
  endfunction

  // ==========================================================================
  // Fused multiply-add / subtract. `fc` selects the destination and operand
  // format. `neg_p` negates the product and `neg_c` the addend, which is the
  // four-variant sign table above.
  // ==========================================================================
  function automatic fp_result_t fp_fma(input logic [63:0] a_bits,
                                        input logic [63:0] b_bits,
                                        input logic [63:0] c_bits,
                                        input logic [1:0]  fc,
                                        input logic [2:0]  rm,
                                        input logic        neg_p,
                                        input logic        neg_c);
    fp_result_t r;
    fp_unpack_t ua, ub, uc;
    fp_round_t  rnd;
    logic [63:0] c_eff;
    logic        p_sign, c_sign, sign_res, zero_sign, found;
    logic [127:0] pa;
    logic signed [15:0] ea_s, eb_s, ec_s, ep_lsb, e_pm, lc_s, t_s;
    logic signed [15:0] pshift, cshift, rs;
    logic [6:0]  pm, sh7;
    logic [7:0]  h; // The 131-bit sum can lead at bit130.
    logic [FPU_FMA_W-1:0] pwin, cwin;
    logic [FPU_FMA_W:0]   sum, norm;
    logic        psticky, csticky, sticky, p_ge_c;
    logic [65:0] sig;
    logic signed [15:0] exp_s;
    begin
      // MUTANT control: the third operand never reaches the datapath.
      c_eff = MutFmaRs3Ignored ? 64'd0 : c_bits;

      ua = fpuc_unpack(a_bits, fc);
      ub = fpuc_unpack(b_bits, fc);
      uc = fpuc_unpack(c_eff, fc);
      p_sign = ua.sign ^ ub.sign ^ neg_p;
      c_sign = uc.sign ^ neg_c;

      r.bits = 64'd0; r.nv = 1'b0; r.dz = 1'b0;
      r.of = 1'b0; r.uf = 1'b0; r.nx = 1'b0;

      if ((ua.is_inf && ub.is_zero) || (ua.is_zero && ub.is_inf)) begin
        // 0 * inf is the invalid operation whatever the addend is: a quiet-NaN
        // third operand must not suppress NV.  This check therefore comes
        // *before* the NaN propagation below.
        r.nv   = 1'b1;
        r.bits = fpuc_canon_nan(fc);
      end else if (ua.is_nan || ub.is_nan || uc.is_nan) begin
        // No 0*inf in the multiplicands: NaN propagation, with NV only for a
        // signalling NaN.
        r.nv   = ua.is_snan | ub.is_snan | uc.is_snan;
        r.bits = fpuc_canon_nan(fc);
      end else if (ua.is_inf || ub.is_inf) begin
        // The product is an infinity. It survives unless the third operand is
        // an infinity of the opposite effective sign, which is inf + (-inf).
        if (uc.is_inf && (c_sign != p_sign)) begin
          r.nv   = 1'b1;
          r.bits = fpuc_canon_nan(fc);
        end else begin
          r.bits = fpuc_inf(p_sign, fc);
        end
      end else if (uc.is_inf) begin
        // The product is finite; an infinite addend is the answer.
        r.bits = fpuc_inf(c_sign, fc);
      end else if (ua.is_zero || ub.is_zero) begin
        // The exact product is a signed zero.
        if (uc.is_zero) begin
          // Sum of two zeros: the sign agrees, or the round-down mode makes an
          // exact cancellation -0.
          zero_sign = (p_sign == c_sign) ? p_sign
                                         : (rm == mosaic_pkg::FP_RM_RDN);
          r.bits = fpuc_zero(zero_sign, fc);
        end else begin
          // Adding an exact zero to a finite nonzero addend is the addend.
          r.bits = fpuc_with_sign(c_eff, c_sign, fc);
        end
      end else begin
        // ---- exact 128-bit product, aligned with the addend ---------------
        pa     = ua.mant * ub.mant;                     // in [2^126, 2^128)
        ea_s   = fp_sext14(ua.exp);
        eb_s   = fp_sext14(ub.exp);
        ec_s   = fp_sext14(uc.exp);
        ep_lsb = ea_s + eb_s - 16'sd126;                // exponent of pa[0]
        pm     = pa[127] ? 7'd127 : 7'd126;             // product's leading bit
        e_pm   = ep_lsb + $signed({9'b0, pm});          // product's top exponent
        lc_s   = ec_s - 16'sd63;                        // exponent of uc.mant[0]
        t_s = (uc.is_zero || e_pm >= ec_s) ? e_pm : ec_s;
        // The window's bit 0 is at 2^(t_s - (FPU_FMA_W-1)); each operand is
        // placed with its own last place at that scale. A negative shift means
        // the operand lies below the window and is folded into sticky.
        pshift = ep_lsb - t_s + 16'sd129;
        cshift = lc_s - t_s + 16'sd129;

        if (pshift >= 16'sd0) begin
          pwin    = {{(FPU_FMA_W-128){1'b0}}, pa} << pshift[6:0];
          psticky = 1'b0;
        end else begin
          rs = -pshift;
          if (rs >= 16'sd128) begin
            pwin    = '0;
            psticky = |pa;
          end else begin
            pwin    = {{(FPU_FMA_W-128){1'b0}}, pa} >> rs[6:0];
            psticky = |(pa & ((128'd1 << rs[6:0]) - 128'd1));
          end
        end

        if (cshift >= 16'sd0) begin
          cwin    = {{(FPU_FMA_W-64){1'b0}}, uc.mant} << cshift[6:0];
          csticky = 1'b0;
        end else begin
          rs = -cshift;
          if (rs >= 16'sd64) begin
            cwin    = '0;
            csticky = |uc.mant;
          end else begin
            cwin    = {{(FPU_FMA_W-64){1'b0}}, uc.mant} >> rs[6:0];
            csticky = |(uc.mant & ((64'd1 << rs[6:0]) - 64'd1));
          end
        end

        // Which operand is the larger magnitude. Only the lower one can be
        // truncated (an operand is truncated only when its leading bit lies
        // below the window top), so when the windows tie the sticky decides.
        p_ge_c = (pwin > cwin) || ((pwin == cwin) && psticky && !csticky);

        if (p_sign == c_sign) begin
          sum    = {1'b0, pwin} + {1'b0, cwin};
          sticky = psticky | csticky;
          sign_res = p_sign;
        end else if (p_ge_c) begin
          // Effective subtraction: subtracting the shifted-out remainder as one
          // last-place unit turns the truncated difference into a lower bound,
          // which is the guard/round/sticky convention every other path uses.
          sum    = {1'b0, pwin} - {1'b0, cwin} - {{FPU_FMA_W{1'b0}}, csticky};
          sticky = csticky;
          sign_res = p_sign;
        end else begin
          sum    = {1'b0, cwin} - {1'b0, pwin} - {{FPU_FMA_W{1'b0}}, psticky};
          sticky = psticky;
          sign_res = c_sign;
        end

        if (sum == 0 && !sticky) begin
          // Exact cancellation of two equal magnitudes: the sign is the
          // round-down rule, as in the add/sub path.
          r.bits = fpuc_zero(rm == mosaic_pkg::FP_RM_RDN, fc);
        end else begin
          // Normalise: find the window's leading one, shift it to bit 64 of
          // the 66-bit significand the rounder wants, and fold everything that
          // falls off the bottom into sticky.
          h = 8'd0;
          found = 1'b0;
          for (int i = FPU_FMA_W; i >= 0; i--) begin
            if (!found && sum[i]) begin
              h     = 8'(i);
              found = 1'b1;
            end
          end
          exp_s = t_s - 16'sd129 + $signed({8'b0, h});
          if (h >= 8'd64) begin
            sh7 = 7'(h - 8'd64);
            norm = sum >> sh7;
            sig = norm[65:0];
            sticky = sticky | (|(sum & ((131'd1 << sh7) - 131'd1)));
          end else begin
            norm = sum << (8'd64 - h);
            sig = norm[65:0];
          end
          rnd = fpuc_round(sign_res, exp_s[13:0], sig, sticky, fc, rm);
          r.bits = rnd.bits;
          r.of   = rnd.of;
          r.uf   = rnd.uf;
          r.nx   = rnd.nx;
        end
      end
      return r;
    end
  endfunction

  // ==========================================================================
  // Square root: special cases and radicand/exponent preparation.
  // ==========================================================================
  typedef struct packed {
    logic               special;
    fp_result_t         result;
    logic [64:0]        a2;      // A' = M << r, in [2^63, 2^65)
    logic signed [13:0] lroot;   // exponent of the root's last place
  } fp_sqrt_prep_t;

  function automatic fp_sqrt_prep_t fp_sqrt_prep(input logic [63:0] a_bits,
                                                 input logic [1:0]  fc);
    fp_sqrt_prep_t p;
    fp_unpack_t ua;
    logic signed [15:0] g, lr;
    logic r;
    begin
      ua = fpuc_unpack(a_bits, fc);
      p.special     = 1'b0;
      p.result.bits = 64'd0;
      p.result.nv   = 1'b0; p.result.dz = 1'b0; p.result.of = 1'b0;
      p.result.uf   = 1'b0; p.result.nx = 1'b0;
      p.a2          = 65'd0;
      p.lroot       = 14'sd0;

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
        // sqrt of a negative nonzero value is invalid.
        p.special     = 1'b1;
        p.result.nv   = 1'b1;
        p.result.bits = fpuc_canon_nan(fc);
      end else begin
        // x = M * 2^g. Make the exponent even by taking one more bit of
        // significand when it is odd; the root's last place is then E'/2 - 24
        // after the radicand is scaled by 2^48 (FPU_SQRT_SH).
        g = fp_sext14(ua.exp) - 16'sd63;
        r = g[0];
        p.a2 = r ? ({1'b0, ua.mant} << 1) : {1'b0, ua.mant};
        lr   = ((g - (r ? 16'sd1 : 16'sd0)) >>> 1) - 16'sd24;
        p.lroot = lr[13:0];
      end
      return p;
    end
  endfunction

  // The radicand is A' << 48, padded to FPU_SQRT_W so its width is even.
  function automatic logic [FPU_SQRT_W-1:0] fp_sqrt_radicand(input logic [64:0] a2);
    fp_sqrt_radicand = {1'b0, a2, {FPU_SQRT_SH{1'b0}}};
  endfunction

  typedef struct packed {
    logic [63:0] rem;
    logic [63:0] root;
  } fp_sqrt_step_t;

  // One restoring step: consume the top two radicand bits, try root*4+1.
  function automatic fp_sqrt_step_t fp_sqrt_step(input logic [FPU_SQRT_W-1:0] rad,
                                                 input logic [63:0] rem,
                                                 input logic [63:0] root);
    fp_sqrt_step_t s;
    logic [65:0] rem2, cand, diff;
    begin
      rem2  = ({2'b00, rem} << 6'd2)
              | {64'd0, rad[FPU_SQRT_W-1], rad[FPU_SQRT_W-2]};
      cand  = ({2'b00, root} << 6'd2) | 66'd1;
      if (rem2 >= cand) begin
        diff    = rem2 - cand;
        s.rem   = diff[63:0];
        s.root  = (root << 1) | 64'd1;
      end else begin
        s.rem   = rem2[63:0];
        s.root  = root << 1;
      end
      return s;
    end
  endfunction

  // The single rounding of a square root: the computed root is the true root
  // truncated at its last place, the integer remainder is exactly the sticky
  // bit, and the root's own low bits are the guard and round bits.
  function automatic fp_result_t fp_sqrt_pack(input logic [63:0] root,
                                              input logic [63:0] rem,
                                              input logic signed [13:0] lroot,
                                              input logic [1:0]  fc,
                                              input logic [2:0]  rm);
    fp_result_t r;
    fp_round_t  rnd;
    logic [6:0] h;
    logic       found;
    logic [65:0] sig;
    logic [65:0] norm;
    logic       sticky;
    logic signed [15:0] exp_s;
    begin
      h = 7'd0;
      found = 1'b0;
      for (int i = 63; i >= 0; i--) begin
        if (!found && root[i]) begin
          h     = 7'(i);
          found = 1'b1;
        end
      end
      exp_s  = fp_sext14(lroot) + $signed({9'b0, h});
      norm   = {2'b00, root} << (7'd64 - h);
      sig    = norm[65:0];
      sticky = MutSqrtDropRem ? 1'b0 : (rem != 64'd0);
      rnd    = fpuc_round(1'b0, exp_s[13:0], sig, sticky, fc, rm);
      r.bits = rnd.bits;
      r.nv   = 1'b0; r.dz = 1'b0;
      r.of   = rnd.of; r.uf = rnd.uf; r.nx = rnd.nx;
      return r;
    end
  endfunction

  // ==========================================================================
  // Division preparation for all three formats. The D/S path is the existing
  // `fp_div_prep`; the H path is the same special-case table over the half
  // unpack, so the restoring loop in the module body is shared unchanged.
  // ==========================================================================
  function automatic fp_div_prep_t fp_div_prep_h(input logic [63:0] a_bits,
                                                 input logic [63:0] b_bits);
    fp_div_prep_t p;
    fp_unpack_t   ua, ub;
    logic         sign_res;
    begin
      ua = fp_unpack_h(a_bits);
      ub = fp_unpack_h(b_bits);
      sign_res = ua.sign ^ ub.sign;

      p.special     = 1'b0;
      p.result.bits = 64'd0;
      p.result.nv   = 1'b0; p.result.dz = 1'b0; p.result.of = 1'b0;
      p.result.uf   = 1'b0; p.result.nx = 1'b0;
      p.sign        = sign_res;
      p.ma          = ua.mant;
      p.mb          = ub.mant;
      p.ea          = ua.exp;
      p.eb          = ub.exp;

      if (ua.is_nan || ub.is_nan) begin
        p.special     = 1'b1;
        p.result.nv   = ua.is_snan | ub.is_snan;
        p.result.bits = {48'd0, 16'h7E00};
      end else if ((ua.is_inf && ub.is_inf) || (ua.is_zero && ub.is_zero)) begin
        p.special     = 1'b1;
        p.result.nv   = 1'b1;
        p.result.bits = {48'd0, 16'h7E00};
      end else if (ua.is_inf) begin
        p.special     = 1'b1;
        p.result.bits = fp_inf_h(sign_res);
      end else if (ub.is_inf) begin
        p.special     = 1'b1;
        p.result.bits = fp_zero_h(sign_res);
      end else if (ub.is_zero) begin
        p.special     = 1'b1;
        p.result.dz   = 1'b1;
        p.result.bits = fp_inf_h(sign_res);
      end else if (ua.is_zero) begin
        p.special     = 1'b1;
        p.result.bits = fp_zero_h(sign_res);
      end
      return p;
    end
  endfunction

  function automatic fp_div_prep_t fp_div_prep_fmt(input logic [63:0] a_bits,
                                                   input logic [63:0] b_bits,
                                                   input logic [1:0]  fc);
    fp_div_prep_fmt = (fc == FPU_FMT_H)
        ? fp_div_prep_h(a_bits, b_bits)
        : fp_div_prep(a_bits, b_bits, fc[0]);
  endfunction

  // ==========================================================================
  // Internal vector-operation helpers (fp_op_e 44..46). These carry **no
  // scalar instruction encoding**: only mosaic_vec_fp issues them, one element
  // at a time, through the same request/response handshake as every other
  // operation. They reuse the shared unpack/round/NaN constructors above, so
  // "one rounding per operation" and the canonical-NaN rule stay checkable in
  // exactly one place.
  //
  // Mutant hooks. Declared here (module scope, like the FMA/sqrt hooks the
  // module body declares) so the control runner's occurrence check, which
  // reads this file, sees every define these functions consume.
  //
  //   MOSAIC_FPU_MUTANT_ROD_TRUNC        round-to-odd degrades to plain
  //                                      truncation toward zero (the odd LSB
  //                                      is never set)
  //   MOSAIC_FPU_MUTANT_REC7_ADDR        the vfrec7 table is addressed one
  //                                      entry above the normative index
  //   MOSAIC_FPU_MUTANT_RSQRT7_HALF_SWAP the vfrsqrt7 exponent-parity table
  //                                      halves are swapped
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

  // vfrec7.v lookup table (pinned isa-manual 1e0debba,
  // src/unpriv/images/wavedrom/vfrec7.edn): the seven MSBs of the normalized
  // output significand, indexed by the seven MSBs of the normalized input
  // significand taken after its leading one. Format-independent.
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
  // vfrsqrt7.v lookup tables (same pinned source, vfrsqrt7.edn), indexed by
  // the six MSBs after the input's leading one; the normalized input
  // exponent's low bit selects the half.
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

  // ---------------------------------------------------------------- fp -> fp
  // round-to-odd conversion (vfncvt.rod.f.f.w, norm:sec-vector-float): the
  // value is truncated toward zero and, when anything was truncated, the
  // result's last place is set to odd. A finite source beyond the destination
  // range saturates to the destination's largest finite value with the same
  // sign and raises NX|OF (so a multi-step halving chain raises exactly the
  // flags of the direct conversion, which is the property the specification's
  // narrowing note requires); an inexact subnormal result is NX|UF (tininess
  // after rounding, the same convention fp_round_pack uses).
  function automatic fp_result_t fp_cvt_f_f_rod(input logic [63:0] a_bits,
                                                input logic        fmt_src,
                                                input logic        fmt_dst);
    fp_result_t r;
    fp_unpack_t ua;
    logic [5:0]  fw_d;
    logic signed [15:0] bias_d, emin_d, e_s, expf_s, shn_s;
    logic [5:0]  sh, shn6;
    logic [63:0] q, field;
    logic        dropped;
    begin
      ua   = fp_unpack(a_bits, fmt_src);
      fw_d = fmt_dst ? 6'd23 : 6'd52;
      r.bits = 64'd0; r.nv = 1'b0; r.dz = 1'b0;
      r.of = 1'b0; r.uf = 1'b0; r.nx = 1'b0;
      if (ua.is_nan) begin
        r.nv   = ua.is_snan;
        r.bits = fp_canon_nan(fmt_dst);
      end else if (ua.is_inf) begin
        r.bits = fp_inf_bits(ua.sign, fmt_dst);
      end else if (ua.is_zero) begin
        r.bits = fp_zero_bits(ua.sign, fmt_dst);
      end else begin
        e_s     = fp_sext14(ua.exp);
        bias_d  = fmt_dst ? 16'sd127 : 16'sd1023;
        emin_d  = 16'sd1 - bias_d;
        sh      = 6'd63 - fw_d;
        dropped = 1'b0;
        if (e_s >= emin_d) begin
          // Normal result: keep the top fw_d+1 significand bits.
          q       = ua.mant >> sh;
          dropped = |(ua.mant & ((64'd1 << sh) - 64'd1));
          if (dropped && !MutRodTrunc) begin
            q[0] = 1'b1;
          end
          expf_s = e_s + bias_d;
          if (expf_s >= (2 * bias_d) + 16'sd1) begin
            // Beyond the destination range: saturate, NX|OF.
            r.of   = 1'b1;
            r.nx   = 1'b1;
            r.bits = fp_max_bits(ua.sign, fmt_dst);
          end else if (fmt_dst) begin
            r.bits = {{32{1'b0}}, ua.sign, expf_s[7:0], q[22:0]};
            r.nx   = dropped;
          end else begin
            r.bits = {ua.sign, expf_s[10:0], q[51:0]};
            r.nx   = dropped;
          end
        end else begin
          // Subnormal result: the destination precision is the subnormal one.
          shn_s = (emin_d - e_s) + $signed({10'b0, sh});
          if (shn_s >= 16'sd64) begin
            field   = 64'd0;
            dropped = |ua.mant;
          end else begin
            shn6    = shn_s[5:0];
            field   = ua.mant >> shn6;
            dropped = |(ua.mant & ((64'd1 << shn6) - 64'd1));
          end
          if (dropped && !MutRodTrunc) begin
            field[0] = 1'b1;
          end
          r.uf   = dropped;                    // tininess after rounding
          r.nx   = dropped;
          if (fmt_dst) begin
            r.bits = {{32{1'b0}}, ua.sign, 8'd0, field[22:0]};
          end else begin
            r.bits = {ua.sign, 11'd0, field[51:0]};
          end
        end
      end
      return r;
    end
  endfunction

  // Shared normalization for the two estimate instructions: the unpacked
  // significand always carries its leading one at bit 63, so the seven (six)
  // normative address bits are simply the bits below it, and the normative
  // "normalized input exponent" is the raw field value for a normal input and
  // minus the field's leading-zero count for a subnormal input.
  typedef struct packed {
    logic [6:0]  addr7;    // seven MSBs below the leading one
    logic [5:0]  addr6;    // six MSBs below the leading one
    logic signed [15:0] e_norm;  // normative normalized input exponent
  } fp_est_norm_t;

  function automatic fp_est_norm_t fp_est_norm(input fp_unpack_t ua,
                                               input logic        fmt);
    fp_est_norm_t n;
    logic signed [15:0] bias_s, k_s;
    begin
      n.addr7 = ua.mant[62 -: 7];
      n.addr6 = ua.mant[62 -: 6];
      bias_s  = fmt ? 16'sd127 : 16'sd1023;
      if (ua.is_sub) begin
        k_s     = -bias_s - fp_sext14(ua.exp);   // leading zeros of the field
        n.e_norm = -k_s;
      end else begin
        n.e_norm = fp_sext14(ua.exp) + bias_s;   // the raw exponent field
      end
      return n;
    end
  endfunction

  // vfrec7.v: 1/x accurate to seven bits. The special cases and the
  // rounding-mode-dependent tiny-subnormal overflow follow the pinned
  // normative table; every other output is subnormal-or-normal with the
  // table's seven MSBs and the exponent 2*B - 1 - E_norm, denormalized when
  // that exponent is 0 or -1.
  function automatic fp_result_t fp_rec7(input logic [63:0] a_bits,
                                         input logic        fmt,
                                         input logic [2:0]  rm);
    fp_result_t r;
    fp_unpack_t ua;
    fp_est_norm_t n;
    logic [6:0]  addr, sig7;
    logic [5:0]  fw;
    logic signed [15:0] bias_s, onorm_s;
    logic [63:0] field;
    begin
      ua = fp_unpack(a_bits, fmt);
      fw = fmt ? 6'd23 : 6'd52;
      r.bits = 64'd0; r.nv = 1'b0; r.dz = 1'b0;
      r.of = 1'b0; r.uf = 1'b0; r.nx = 1'b0;
      if (ua.is_nan) begin
        r.nv   = ua.is_snan;
        r.bits = fp_canon_nan(fmt);
      end else if (ua.is_zero) begin
        r.dz   = 1'b1;
        r.bits = fp_inf_bits(ua.sign, fmt);
      end else if (ua.is_inf) begin
        r.bits = fp_zero_bits(ua.sign, fmt);
      end else begin
        n    = fp_est_norm(ua, fmt);
        addr = MutRec7Addr ? (7'(n.addr7 + 7'd1)) : n.addr7;
        sig7 = FPU_REC7_TBL[addr];
        bias_s  = fmt ? 16'sd127 : 16'sd1023;
        onorm_s = 2 * bias_s - 16'sd1 - n.e_norm;
        if (onorm_s > 2 * bias_s) begin
          // Tiny subnormal source: the exact reciprocal overflows. NX|OF, and
          // the delivered value is the mode-directed overflow result.
          r.of = 1'b1;
          r.nx = 1'b1;
          if ((rm == mosaic_pkg::FP_RM_RTZ) ||
              ((rm == mosaic_pkg::FP_RM_RUP) && (ua.sign == 1'b1)) ||
              ((rm == mosaic_pkg::FP_RM_RDN) && (ua.sign == 1'b0))) begin
            r.bits = fp_max_bits(ua.sign, fmt);
          end else begin
            r.bits = fp_inf_bits(ua.sign, fmt);
          end
        end else if (onorm_s <= 16'sd0) begin
          // Subnormal output: the 8-bit (1:sig7) value left-aligned at the
          // field's top, then halved once when onorm is -1 (the normative
          // "shift right by 1 - onorm" of the denormalization rule).
          field = {{56{1'b0}}, 1'b1, sig7} << (fp_sext14(14'(fw - 6'd8)) + onorm_s);
          if (fmt) begin
            r.bits = {{32{1'b0}}, ua.sign, 8'd0, field[22:0]};
          end else begin
            r.bits = {ua.sign, 11'd0, field[51:0]};
          end
        end else if (fmt) begin
          r.bits = {{32{1'b0}}, ua.sign, onorm_s[7:0], sig7, 16'b0};
        end else begin
          r.bits = {ua.sign, onorm_s[10:0], sig7, 45'b0};
        end
      end
      return r;
    end
  endfunction

  // vfrsqrt7.v: 1/sqrt(x) accurate to seven bits. The exponent-parity table
  // halves and the output exponent floor((3*B - 1 - E_norm) / 2) follow the
  // pinned normative text; the output is always a normal number for a
  // non-exceptional input and is independent of the rounding mode.
  function automatic fp_result_t fp_rsqrt7(input logic [63:0] a_bits,
                                           input logic        fmt);
    fp_result_t r;
    fp_unpack_t ua;
    fp_est_norm_t n;
    logic [5:0]  sig6;
    logic [6:0]  sig7;
    logic signed [15:0] bias_s, obias_s;
    logic        odd;
    begin
      ua = fp_unpack(a_bits, fmt);
      r.bits = 64'd0; r.nv = 1'b0; r.dz = 1'b0;
      r.of = 1'b0; r.uf = 1'b0; r.nx = 1'b0;
      if (ua.is_nan) begin
        r.nv   = ua.is_snan;
        r.bits = fp_canon_nan(fmt);
      end else if (ua.is_zero) begin
        r.dz   = 1'b1;
        r.bits = fp_inf_bits(ua.sign, fmt);
      end else if (ua.is_inf) begin
        if (ua.sign) begin
          r.nv   = 1'b1;
          r.bits = fp_canon_nan(fmt);
        end else begin
          r.bits = fp_zero_bits(1'b0, fmt);
        end
      end else if (ua.sign) begin
        // A negative nonzero source is invalid.
        r.nv   = 1'b1;
        r.bits = fp_canon_nan(fmt);
      end else begin
        n     = fp_est_norm(ua, fmt);
        sig6  = n.addr6;
        odd   = n.e_norm[0];
        sig7  = MutRsqrt7HalfSwap
            ? (odd ? FPU_RSQRT7_EVEN[sig6] : FPU_RSQRT7_ODD[sig6])
            : (odd ? FPU_RSQRT7_ODD[sig6] : FPU_RSQRT7_EVEN[sig6]);
        bias_s  = fmt ? 16'sd127 : 16'sd1023;
        obias_s = (3 * bias_s - 16'sd1 - n.e_norm) >>> 1;
        if (fmt) begin
          r.bits = {{32{1'b0}}, ua.sign, obias_s[7:0], sig7, 16'b0};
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
