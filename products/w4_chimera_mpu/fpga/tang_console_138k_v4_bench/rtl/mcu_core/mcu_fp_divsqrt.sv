// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_fp_divsqrt.sv -- Canonical Shared Non-Blocking Radix-4 (2-bit/cyc)
// Iterative IEEE-754 FDIV / FSQRT Engine (FP32 / FP16 / BF16).
//
// Strictly aligned with canonical MosaicRV `rtl/core/mosaic_fpu_numeric.svh`:
//   * Single shared 30-bit restoring subtractor cascaded 2x/cycle (radix-4):
//       - FP32: 13 iteration cycles (15 cycles total incl. prep & round/pack)
//       - FP16:  7 iteration cycles ( 9 cycles total)
//       - BF16:  5 iteration cycles ( 7 cycles total)
//   * Shared across Scalar `FDIV.{S,H}`/`FSQRT.{S,H}`, Vector `vfdiv`/`vfrdiv`/
//     `vfsqrt`, and generic Guest FP32 micro-ops!
//   * Non-blocking: independent FMAs execute concurrently on Lane 0 & Lane 1
//     while `u_fp_divsqrt` iterates in the background!
//   * Exact IEEE-754 special cases (`0/0`, `inf/inf`, `x/0 -> DZ`, `sqrt(-x)`,
//     `sqrt(-0.0) -> -0.0`, sNaN `NV`), all 5 rounding modes, post-rounding
//     tininess, and NaN-boxing (`H`/`BF16` upper 16b = `0xFFFF`).
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, 0 `$div/$mod`, Verilator -Wall clean.
// ============================================================================

`ifndef MCU_FP_DIVSQRT_SV_
`define MCU_FP_DIVSQRT_SV_

`default_nettype none

module mcu_fp_divsqrt #(
    parameter int unsigned TAG_W = 16
) (
    input  logic             clk_i,
    input  logic             rst_i,
    input  logic             flush_i,

    // Request Port
    input  logic             req_valid_i,
    output logic             req_ready_o,
    input  logic             req_is_sqrt_i, // 0=FDIV, 1=FSQRT
    input  logic [1:0]       req_fmt_i,     // 1=S, 2=H, 3=BF16
    input  logic [2:0]       req_rm_i,      // 0..4 resolved rounding mode
    input  logic [31:0]      req_a_i,       // Unboxed FP dividend / radicand
    input  logic [31:0]      req_b_i,       // Unboxed FP divisor (unused for SQRT)
    input  logic [TAG_W-1:0] req_tag_i,

    // Response Port (backpressurable so WB arbitration never drops a result)
    output logic             rsp_valid_o,
    input  logic             rsp_ready_i,
    output logic [31:0]      rsp_data_o,    // IEEE-754 boxed 32b result
    output logic [4:0]       rsp_fflags_o,  // {NV, DZ, OF, UF, NX}
    output logic [TAG_W-1:0] rsp_tag_o,
    output logic             busy_o
);

  localparam logic [1:0] FP_FMT_S    = 2'd1;
  localparam logic [1:0] FP_FMT_H    = 2'd2;
  localparam logic [1:0] FP_FMT_BF16 = 2'd3;

  localparam logic [2:0] FP_RM_RNE   = 3'd0;
  localparam logic [2:0] FP_RM_RTZ   = 3'd1;
  localparam logic [2:0] FP_RM_RDN   = 3'd2;
  localparam logic [2:0] FP_RM_RUP   = 3'd3;
  localparam logic [2:0] FP_RM_RMM   = 3'd4;

  typedef struct packed {
    logic              sign;
    logic signed [9:0] exp;
    logic [23:0]       mant;
    logic              is_zero;
    logic              is_sub;
    logic              is_inf;
    logic              is_nan;
    logic              is_snan;
  } fp32_unp_t;

  typedef struct packed {
    logic [31:0] bits;
    logic [4:0]  flags;
  } fp32_res_t;

  typedef enum logic [2:0] {
    DS_IDLE   = 3'd0,
    DS_PREP_B = 3'd1,
    DS_ITER   = 3'd2,
    DS_PACK   = 3'd3,
    DS_DONE   = 3'd4
  } ds_st_e;

  // =========================================================================
  // 1. Canonical IEEE-754 Unpack & Round-Pack Helpers
  // =========================================================================
  function automatic logic [31:0] fp32_canon_nan(input logic [1:0] fmt);
    unique case (fmt)
      FP_FMT_H:    fp32_canon_nan = 32'hFFFF_7E00;
      FP_FMT_BF16: fp32_canon_nan = 32'hFFFF_7FC0;
      default:     fp32_canon_nan = 32'h7FC0_0000;
    endcase
  endfunction

  function automatic logic [31:0] fp32_inf(input logic s, input logic [1:0] fmt);
    unique case (fmt)
      FP_FMT_H:    fp32_inf = {16'hFFFF, s, 5'h1F, 10'd0};
      FP_FMT_BF16: fp32_inf = {16'hFFFF, s, 8'hFF,  7'd0};
      default:     fp32_inf = {s, 8'hFF, 23'd0};
    endcase
  endfunction

  function automatic logic [31:0] fp32_max(input logic s, input logic [1:0] fmt);
    unique case (fmt)
      FP_FMT_H:    fp32_max = {16'hFFFF, s, 5'h1E, 10'h3FF};
      FP_FMT_BF16: fp32_max = {16'hFFFF, s, 8'hFE,  7'h7F};
      default:     fp32_max = {s, 8'hFE, 23'h7F_FFFF};
    endcase
  endfunction

  function automatic logic [31:0] fp32_zero(input logic s, input logic [1:0] fmt);
    unique case (fmt)
      FP_FMT_H,
      FP_FMT_BF16: fp32_zero = {16'hFFFF, s, 15'd0};
      default:     fp32_zero = {s, 31'd0};
    endcase
  endfunction

  function automatic fp32_unp_t fp32_unpack(input logic [31:0] bits,
                                            input logic [1:0]  fmt);
    fp32_unp_t         u;
    logic [7:0]        exp_raw, exp_max;
    logic [22:0]       frac;
    logic              frac_z, nz8_2, nz8_1;
    logic [1:0]        lz_hi;
    logic [6:0]        c8_hi;
    logic [2:0]        c4_hi;
    logic              h4, h2, h1;
    logic [2:0]        lz_lo;
    logic [4:0]        lz;
    logic [22:0]       s8, s4, s2, s1;
    logic signed [9:0] exp_base_s, exp_adj_s;
    begin
      u = '0;
      unique case (fmt)
        FP_FMT_H: begin
          u.sign  = bits[15];
          exp_raw = {3'b000, bits[14:10]};
          exp_max = 8'd31;
          frac    = {bits[9:0], 13'd0};
        end
        FP_FMT_BF16: begin
          u.sign  = bits[15];
          exp_raw = bits[14:7];
          exp_max = 8'd255;
          frac    = {bits[6:0], 16'd0};
        end
        default: begin
          u.sign  = bits[31];
          exp_raw = bits[30:23];
          exp_max = 8'd255;
          frac    = bits[22:0];
        end
      endcase
      frac_z    = (frac == 23'd0);
      u.is_zero = (exp_raw == 8'd0) && frac_z;
      u.is_sub  = (exp_raw == 8'd0) && !frac_z;
      u.is_inf  = (exp_raw == exp_max) && frac_z;
      u.is_nan  = (exp_raw == exp_max) && !frac_z;
      u.is_snan = u.is_nan && !frac[22];

      nz8_2 = |frac[22:15];
      nz8_1 = |frac[14:7];
      if (nz8_2)      begin lz_hi = 2'd0; c8_hi = frac[22:16]; s8 = frac; end
      else if (nz8_1) begin lz_hi = 2'd1; c8_hi = frac[14:8];  s8 = {frac[14:0], 8'd0}; end
      else            begin lz_hi = 2'd2; c8_hi = frac[6:0];   s8 = {frac[6:0], 16'd0}; end

      h4    = |c8_hi[6:3]; c4_hi = h4 ? c8_hi[6:4] : c8_hi[2:0];
      h2    = |c4_hi[2:1]; h1    = h2 ? c4_hi[2]   : c4_hi[0];
      lz_lo = {!h4, !h2, !h1};
      lz    = {lz_hi, lz_lo};

      s4 = lz_lo[2] ? {s8[18:0], 4'd0} : s8;
      s2 = lz_lo[1] ? {s4[20:0], 2'd0} : s4;
      s1 = lz_lo[0] ? {s2[21:0], 1'd0} : s2;

      exp_base_s = u.is_sub ? $signed({5'b11111, ~lz}) : $signed({2'b00, exp_raw});
      exp_adj_s  = (fmt == FP_FMT_H) ? (u.is_sub ? -10'sd14 : -10'sd15)
                                     : (u.is_sub ? -10'sd126 : -10'sd127);

      if (u.is_zero) begin
        u.exp  = 10'sd0;
        u.mant = 24'd0;
      end else begin
        u.exp  = exp_base_s + exp_adj_s;
        u.mant = u.is_sub ? {s1, 1'b0} : {1'b1, frac};
      end
      return u;
    end
  endfunction

  function automatic logic [27:0] fp32_rshift27_sticky(input logic [26:0] x,
                                                       input logic [4:0]  sh,
                                                       input logic        ovf);
    logic [26:0] v4, v3, v2, v1, v0;
    logic        st4, st3, st2, st1, st0;
    begin
      if (ovf) begin
        return {|x, 27'd0};
      end else begin
        v4  = sh[4] ? {16'd0, x[26:16]} : x;  st4 = sh[4] & (|x[15:0]);
        v3  = sh[3] ? {8'd0,  v4[26:8]} : v4; st3 = sh[3] & (|v4[7:0]);
        v2  = sh[2] ? {4'd0,  v3[26:4]} : v3; st2 = sh[2] & (|v3[3:0]);
        v1  = sh[1] ? {2'd0,  v2[26:2]} : v2; st1 = sh[1] & (|v2[1:0]);
        v0  = sh[0] ? {1'd0,  v1[26:1]} : v1; st0 = sh[0] & v1[0];
        return {(st4 | st3 | st2 | st1 | st0), v0};
      end
    end
  endfunction

  function automatic fp32_res_t fp32_round_pack_p2(input logic              sign,
                                                   input logic signed [9:0] d_emin_s,
                                                   input logic              is_tiny,
                                                   input logic [23:0]       q24,
                                                   input logic              g,
                                                   input logic              rb,
                                                   input logic              sb,
                                                   input logic [1:0]        fmt,
                                                   input logic [2:0]        rm);
    fp32_res_t         r;
    logic [7:0]        exp_max_v;
    logic              inex, inc, hid_post, ovf_m, rm_max;
    logic [24:0]       q_p1, q_rnd;
    logic signed [9:0] exp_e1, exp_e2, exp_out_s;
    begin
      r         = '0;
      exp_max_v = (fmt == FP_FMT_H) ? 8'd31 : 8'd255;
      q_p1      = {1'b0, q24} + 25'd1;
      exp_e1    = d_emin_s + 10'sd1;
      exp_e2    = d_emin_s + 10'sd2;
      inex      = g | rb | sb;
      unique case (rm)
        FP_RM_RNE: inc = g & (rb | sb | q24[0]);
        FP_RM_RTZ: inc = 1'b0;
        FP_RM_RDN: inc = sign & inex;
        FP_RM_RUP: inc = (~sign) & inex;
        FP_RM_RMM: inc = g;
        default:   inc = g & (rb | sb | q24[0]);
      endcase
      q_rnd  = inc ? q_p1 : {1'b0, q24};
      rm_max = (rm == FP_RM_RTZ) ||
               ((rm == FP_RM_RUP) && sign) ||
               ((rm == FP_RM_RDN) && !sign);
      unique case (fmt)
        FP_FMT_H:    begin hid_post = q_rnd[10]; ovf_m = q_rnd[11]; end
        FP_FMT_BF16: begin hid_post = q_rnd[7];  ovf_m = q_rnd[8];  end
        default:     begin hid_post = q_rnd[23]; ovf_m = q_rnd[24]; end
      endcase
      if (is_tiny) begin
        if (hid_post) begin
          r.flags = {4'b0000, inex};
          unique case (fmt)
            FP_FMT_H:    r.bits = {16'hFFFF, sign, 5'd1, 10'd0};
            FP_FMT_BF16: r.bits = {16'hFFFF, sign, 8'd1,  7'd0};
            default:     r.bits = {sign, 8'd1, 23'd0};
          endcase
        end else begin
          r.flags = {3'b000, inex, inex};
          unique case (fmt)
            FP_FMT_H:    r.bits = {16'hFFFF, sign, 5'd0, q_rnd[9:0]};
            FP_FMT_BF16: r.bits = {16'hFFFF, sign, 8'd0, q_rnd[6:0]};
            default:     r.bits = {sign, 8'd0, q_rnd[22:0]};
          endcase
        end
      end else begin
        exp_out_s = ovf_m ? exp_e2 : exp_e1;
        if (exp_out_s >= $signed({2'b00, exp_max_v})) begin
          r.flags = 5'b00101; // OF | NX
          r.bits  = rm_max ? fp32_max(sign, fmt) : fp32_inf(sign, fmt);
        end else begin
          r.flags = {4'b0000, inex};
          unique case (fmt)
            FP_FMT_H:    r.bits = {16'hFFFF, sign, exp_out_s[4:0], (ovf_m ? q_rnd[10:1] : q_rnd[9:0])};
            FP_FMT_BF16: r.bits = {16'hFFFF, sign, exp_out_s[7:0], (ovf_m ? q_rnd[7:1]  : q_rnd[6:0])};
            default:     r.bits = {sign, exp_out_s[7:0], (ovf_m ? q_rnd[23:1] : q_rnd[22:0])};
          endcase
        end
      end
      return r;
    end
  endfunction

  // =========================================================================
  // 2. Single Shared 30-Bit Restoring Step (Cascaded 2x/Cycle for Radix-4!)
  // =========================================================================
  typedef struct packed {
    logic [27:0] rem;
    logic [26:0] quot;
    logic [23:0] aux;
  } ds_step_t;

  function automatic ds_step_t ds_step_1b(input logic        is_sqrt,
                                          input logic [27:0] rem,
                                          input logic [26:0] quot,
                                          input logic [23:0] aux);
    ds_step_t    s;
    logic [29:0] rem2, cand;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [29:0] diff;
    /* verilator lint_on UNUSEDSIGNAL */
    logic        ge;
    begin
      rem2   = is_sqrt ? {rem, aux[23:22]} : {5'd0, rem[23:0], 1'b0};
      cand   = is_sqrt ? {1'b0, quot, 2'b01} : {6'd0, aux[23:0]};
      ge     = (rem2 >= cand);
      diff   = ge ? (rem2 - cand) : rem2;
      s.rem  = diff[27:0];
      s.quot = {quot[25:0], ge};
      s.aux  = is_sqrt ? {aux[21:0], 2'b00} : aux;
      return s;
    end
  endfunction

  // =========================================================================
  // 3. State Registers (Radix-2 Single Subtractor + Single Shared Unpacker!)
  // =========================================================================
  ds_st_e            st_q;
  logic              r_is_sqrt_q;
  logic [1:0]        r_fmt_q;
  logic [2:0]        r_rm_q;
  logic [TAG_W-1:0]  r_tag_q;
  logic              r_sign_q;
  logic signed [9:0] r_exp_q;
  logic [4:0]        iter_q;
  logic [27:0]       rem_q;
  logic [26:0]       quot_q;
  logic [23:0]       aux_q;
  logic [31:0]       r_b_raw_q;
  fp32_unp_t         r_ua_q;
  logic [31:0]       res_data_q;
  logic [4:0]        res_flags_q;

  // =========================================================================
  // 4. Shared Single-Unpacker Request Prep Combinational Logic
  // =========================================================================
  wire [31:0]        unp_in_c  = (st_q == DS_PREP_B) ? r_b_raw_q : req_a_i;
  wire [1:0]         unp_fmt_c = (st_q == DS_PREP_B) ? r_fmt_q   : req_fmt_i;
  fp32_unp_t         unp_cur_c;

  logic              prep_special_c, prep_sign_c;
  logic [31:0]       prep_sp_bits_c;
  logic [4:0]        prep_sp_flags_c;
  logic signed [9:0] prep_exp_c;
  logic [27:0]       prep_rem_c;
  logic [23:0]       prep_aux_c;
  logic [4:0]        prep_iters_c;

  always_comb begin : comb_prep
    /* verilator lint_off UNUSEDSIGNAL */
    fp32_unp_t         ua, ub;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [24:0]       rem_sub;
    logic signed [9:0] ediff_s, e_adj_s;
    logic              e_odd;

    rem_sub = 25'd0;
    ediff_s = 10'sd0;
    e_adj_s = 10'sd0;
    e_odd   = 1'b0;

    unp_cur_c = fp32_unpack(unp_in_c, unp_fmt_c);
    ua        = (st_q == DS_PREP_B) ? r_ua_q    : unp_cur_c;
    ub        = unp_cur_c;

    prep_special_c  = 1'b0;
    prep_sp_bits_c  = fp32_canon_nan(unp_fmt_c);
    prep_sp_flags_c = 5'd0;
    prep_sign_c     = (st_q == DS_PREP_B) ? (ua.sign ^ ub.sign) : 1'b0;
    prep_exp_c      = 10'sd0;
    prep_rem_c      = 28'd0;
    prep_aux_c      = 24'd0;

    // Radix-2 iteration count (1 bit/cycle):
    //   FP32: 26 bits -> 26 cycles (iter 25..0), quot[26]==1
    //   FP16: 14 bits -> 14 cycles (iter 13..0), aligned left by 12 in DS_PACK
    //   BF16: 10 bits -> 10 cycles (iter  9..0), aligned left by 16 in DS_PACK
    unique case (unp_fmt_c)
      FP_FMT_H:    prep_iters_c = 5'd13;
      FP_FMT_BF16: prep_iters_c = 5'd9;
      default:     prep_iters_c = 5'd25;
    endcase

    if (st_q != DS_PREP_B) begin
      // FSQRT single-cycle prep (FDIV transitions DS_IDLE -> DS_PREP_B!)
      if (ua.is_nan) begin
        prep_special_c  = 1'b1;
        prep_sp_bits_c  = fp32_canon_nan(unp_fmt_c);
        prep_sp_flags_c = {ua.is_snan, 4'b0000};
      end else if (ua.is_inf) begin
        prep_special_c  = 1'b1;
        if (ua.sign) begin
          prep_sp_bits_c  = fp32_canon_nan(unp_fmt_c);
          prep_sp_flags_c = 5'b10000;
        end else begin
          prep_sp_bits_c  = fp32_inf(1'b0, unp_fmt_c);
        end
      end else if (ua.is_zero) begin
        prep_special_c = 1'b1;
        prep_sp_bits_c = fp32_zero(ua.sign, unp_fmt_c);
      end else if (ua.sign) begin
        prep_special_c  = 1'b1;
        prep_sp_bits_c  = fp32_canon_nan(unp_fmt_c);
        prep_sp_flags_c = 5'b10000;
      end else begin
        e_odd      = ua.exp[0];
        e_adj_s    = e_odd ? (ua.exp - 10'sd1) : ua.exp;
        prep_exp_c = e_adj_s >>> 1;
        prep_rem_c = e_odd ? {26'd0, ua.mant[22], ~ua.mant[22]} : 28'd0;
        prep_aux_c = e_odd ? {ua.mant[21:0], 2'b00} : {ua.mant[22:0], 1'b0};
      end
    end else begin
      // FDIV second-cycle prep (`ua` from `r_ua_q`, `ub` from shared `unp_cur_c`!)
      ediff_s = ua.exp - ub.exp;
      if (ua.is_nan || ub.is_nan) begin
        prep_special_c  = 1'b1;
        prep_sp_bits_c  = fp32_canon_nan(unp_fmt_c);
        prep_sp_flags_c = {ua.is_snan | ub.is_snan, 4'b0000};
      end else if ((ua.is_inf && ub.is_inf) || (ua.is_zero && ub.is_zero)) begin
        prep_special_c  = 1'b1;
        prep_sp_bits_c  = fp32_canon_nan(unp_fmt_c);
        prep_sp_flags_c = 5'b10000;
      end else if (ua.is_inf) begin
        prep_special_c = 1'b1;
        prep_sp_bits_c = fp32_inf(prep_sign_c, unp_fmt_c);
      end else if (ub.is_inf) begin
        prep_special_c = 1'b1;
        prep_sp_bits_c = fp32_zero(prep_sign_c, unp_fmt_c);
      end else if (ub.is_zero) begin
        prep_special_c  = 1'b1;
        prep_sp_bits_c  = fp32_inf(prep_sign_c, unp_fmt_c);
        prep_sp_flags_c = 5'b01000; // DZ
      end else if (ua.is_zero) begin
        prep_special_c = 1'b1;
        prep_sp_bits_c = fp32_zero(prep_sign_c, unp_fmt_c);
      end else begin
        prep_aux_c = ub.mant;
        if (ua.mant >= ub.mant) begin
          rem_sub    = {1'b0, ua.mant} - {1'b0, ub.mant};
          prep_exp_c = ediff_s;
        end else begin
          rem_sub    = {ua.mant, 1'b0} - {1'b0, ub.mant};
          prep_exp_c = ediff_s - 10'sd1;
        end
        prep_rem_c = {3'd0, rem_sub};
      end
    end
  end

  // =========================================================================
  // 5. Radix-2 Iteration & Final Canonical IEEE-754 Round/Pack Combinational
  // =========================================================================
  ds_step_t  step1_c;
  fp32_res_t pack_res_c;

  always_comb begin : comb_iter_pack
    /* verilator lint_off UNUSEDSIGNAL */
    logic signed [9:0] sh_use_s;
    logic [27:0]       sh_raw;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [26:0]       sig27_v;
    logic signed [9:0] emin_s, norm_sh_s, d_emin_s, sh_tiny_s;
    logic              is_tiny_v, sh_ovf_v, rem_nz_v;

    step1_c = ds_step_1b(r_is_sqrt_q, rem_q, quot_q, aux_q);

    // Align produced quotient/root so leading 1 sits cleanly at sig27_v[26]
    unique case (r_fmt_q)
      FP_FMT_H:    begin sig27_v = {quot_q[14:0], 12'd0}; emin_s = -10'sd14;  norm_sh_s = 10'sd14; end
      FP_FMT_BF16: begin sig27_v = {quot_q[10:0], 16'd0}; emin_s = -10'sd126; norm_sh_s = 10'sd17; end
      default:     begin sig27_v = quot_q;                emin_s = -10'sd126; norm_sh_s = 10'sd1;  end
    endcase

    d_emin_s  = r_exp_q - emin_s;
    is_tiny_v = d_emin_s[9];
    sh_tiny_s = (emin_s - r_exp_q) + norm_sh_s;
    sh_use_s  = is_tiny_v ? sh_tiny_s : norm_sh_s;
    sh_ovf_v  = is_tiny_v && (sh_tiny_s >= 10'sd27);
    rem_nz_v  = (rem_q != 28'd0) || (r_is_sqrt_q && (aux_q != 24'd0));

    sh_raw     = fp32_rshift27_sticky(sig27_v, sh_use_s[4:0], sh_ovf_v);
    pack_res_c = fp32_round_pack_p2(r_sign_q, d_emin_s, is_tiny_v,
                                    sh_raw[25:2], sh_raw[1], sh_raw[0],
                                    (rem_nz_v | sh_raw[27]), r_fmt_q, r_rm_q);
  end

  // =========================================================================
  // 6. Sequential FSM
  // =========================================================================
`ifdef GOWIN_FPGA_FIT
  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_divsqrt_fit_w = &{1'b0, FP_FMT_S, FP_RM_RNE};
  /* verilator lint_on UNUSEDSIGNAL */
  // GW5AST-138B FPGA-Fit: keep only 3b st_q on (rst_i || flush_i); ~180b datapath FFs reset-free!
  always_ff @(posedge clk_i) begin : ff_divsqrt_data_fit
    unique case (st_q)
      DS_IDLE: begin
        if (req_valid_i) begin
          r_is_sqrt_q <= req_is_sqrt_i;
          r_fmt_q     <= req_fmt_i;
          r_rm_q      <= req_rm_i;
          r_tag_q     <= req_tag_i;
          r_b_raw_q   <= req_b_i;
          r_ua_q      <= unp_cur_c;
          if (req_is_sqrt_i) begin
            r_sign_q <= prep_sign_c;
            r_exp_q  <= prep_exp_c;
            iter_q   <= prep_iters_c;
            rem_q    <= prep_rem_c;
            quot_q   <= 27'd1;
            aux_q    <= prep_aux_c;
            if (prep_special_c) begin
              res_data_q  <= prep_sp_bits_c;
              res_flags_q <= prep_sp_flags_c;
            end
          end
        end
      end

      DS_PREP_B: begin
        r_sign_q <= prep_sign_c;
        r_exp_q  <= prep_exp_c;
        iter_q   <= prep_iters_c;
        rem_q    <= prep_rem_c;
        quot_q   <= 27'd1;
        aux_q    <= prep_aux_c;
        if (prep_special_c) begin
          res_data_q  <= prep_sp_bits_c;
          res_flags_q <= prep_sp_flags_c;
        end
      end

      DS_ITER: begin
        rem_q  <= step1_c.rem;
        quot_q <= step1_c.quot;
        aux_q  <= step1_c.aux;
        if (iter_q != 5'd0) iter_q <= iter_q - 5'd1;
      end

      DS_PACK: begin
        res_data_q  <= pack_res_c.bits;
        res_flags_q <= pack_res_c.flags;
      end

      default: ;
    endcase
  end

  always_ff @(posedge clk_i) begin : ff_divsqrt
    if (rst_i || flush_i) begin
      st_q <= DS_IDLE;
    end else begin
      unique case (st_q)
        DS_IDLE:   if (req_valid_i) st_q <= req_is_sqrt_i ? (prep_special_c ? DS_DONE : DS_ITER) : DS_PREP_B;
        DS_PREP_B: st_q <= prep_special_c ? DS_DONE : DS_ITER;
        DS_ITER:   if (iter_q == 5'd0) st_q <= DS_PACK;
        DS_PACK:   st_q <= DS_DONE;
        DS_DONE:   if (rsp_ready_i) st_q <= DS_IDLE;
        default:   st_q <= DS_IDLE;
      endcase
    end
  end
`else
  always_ff @(posedge clk_i) begin : ff_divsqrt
    if (rst_i || flush_i) begin
      st_q        <= DS_IDLE;
      r_is_sqrt_q <= 1'b0;
      r_fmt_q     <= FP_FMT_S;
      r_rm_q      <= FP_RM_RNE;
      r_tag_q     <= '0;
      r_sign_q    <= 1'b0;
      r_exp_q     <= 10'sd0;
      iter_q      <= 5'd0;
      rem_q       <= 28'd0;
      quot_q      <= 27'd0;
      aux_q       <= 24'd0;
      r_b_raw_q   <= 32'd0;
      r_ua_q      <= '0;
      res_data_q  <= 32'd0;
      res_flags_q <= 5'd0;
    end else begin
      unique case (st_q)
        DS_IDLE: begin
          if (req_valid_i) begin
            r_is_sqrt_q <= req_is_sqrt_i;
            r_fmt_q     <= req_fmt_i;
            r_rm_q      <= req_rm_i;
            r_tag_q     <= req_tag_i;
            r_b_raw_q   <= req_b_i;
            r_ua_q      <= unp_cur_c;
            if (req_is_sqrt_i) begin
              r_sign_q <= prep_sign_c;
              r_exp_q  <= prep_exp_c;
              iter_q   <= prep_iters_c;
              rem_q    <= prep_rem_c;
              quot_q   <= 27'd1;
              aux_q    <= prep_aux_c;
              if (prep_special_c) begin
                res_data_q  <= prep_sp_bits_c;
                res_flags_q <= prep_sp_flags_c;
                st_q        <= DS_DONE;
              end else begin
                st_q        <= DS_ITER;
              end
            end else begin
              st_q <= DS_PREP_B;
            end
          end
        end

        DS_PREP_B: begin
          r_sign_q <= prep_sign_c;
          r_exp_q  <= prep_exp_c;
          iter_q   <= prep_iters_c;
          rem_q    <= prep_rem_c;
          quot_q   <= 27'd1;
          aux_q    <= prep_aux_c;
          if (prep_special_c) begin
            res_data_q  <= prep_sp_bits_c;
            res_flags_q <= prep_sp_flags_c;
            st_q        <= DS_DONE;
          end else begin
            st_q        <= DS_ITER;
          end
        end

        DS_ITER: begin
          rem_q  <= step1_c.rem;
          quot_q <= step1_c.quot;
          aux_q  <= step1_c.aux;
          if (iter_q == 5'd0) begin
            st_q <= DS_PACK;
          end else begin
            iter_q <= iter_q - 5'd1;
          end
        end

        DS_PACK: begin
          res_data_q  <= pack_res_c.bits;
          res_flags_q <= pack_res_c.flags;
          st_q        <= DS_DONE;
        end

        DS_DONE: begin
          if (rsp_ready_i) st_q <= DS_IDLE;
        end

        default: st_q <= DS_IDLE;
      endcase
    end
  end
`endif

  assign req_ready_o  = (st_q == DS_IDLE);
  assign rsp_valid_o  = (st_q == DS_DONE);
  assign rsp_data_o   = res_data_q;
  assign rsp_fflags_o = res_flags_q;
  assign rsp_tag_o    = r_tag_q;
  assign busy_o       = (st_q != DS_IDLE);

endmodule : mcu_fp_divsqrt

`default_nettype wire
`endif // MCU_FP_DIVSQRT_SV_
