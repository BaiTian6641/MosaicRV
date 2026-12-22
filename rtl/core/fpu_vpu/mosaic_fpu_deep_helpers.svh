// SPDX-License-Identifier: Apache-2.0
// High-Fmax 15-FO4 & Wide 64b/18b/130b/70b Helper Primitives
// Used exclusively by `mosaic_fpu_pipe_deep` (USE_PIPE_DEEP=1).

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

  // -------------------------------------- Wide 64b/18b/130b/70b Deep Primitives
  // Active when USE_PIPE_DEEP=1 && USE_FP80=1 (dead-stripped when USE_FP80=0).
  localparam int unsigned P0A_EXP_W  = USE_FP80 ? 15 : 11;
  localparam int unsigned P0A_NZ_W   = USE_FP80 ? 8  : 7;
  localparam int unsigned P0A_LZC3_W = P0A_NZ_W * 3;
  localparam int unsigned DS_Q3_W    = USE_FP80 ? 69 : 59;

  typedef struct packed {
    logic                    sign;
    logic [P0A_EXP_W-1:0]    exp_raw;
    logic signed [EXP_W-1:0] bias;
    logic [FRAC_W-1:0]       frac;
    logic                    j_bit;
    logic                    is_fp80;
    logic [P0A_NZ_W-1:0]     nz8;
    logic [P0A_LZC3_W-1:0]   lzc3_packed;
    logic                    is_zero;
    logic                    is_sub;
    logic                    is_pseudo_den;
    logic                    is_unnormal;
    logic                    is_inf;
    logic                    is_nan;
    logic                    is_snan;
  } fp_unp_p0a_w_t;

  typedef struct packed {
    logic [79:0] s;
    logic [79:0] c;
  } fpu_csa80_t;

  typedef struct packed {
    logic [127:0] s;
    logic [127:0] c;
  } fpu_csa128_t;

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic fp_unp_p0a_w_t fpuc_unpack_p0a_w(input logic [63:0] bits_lo,
                                                      input logic [15:0] bits_hi,
                                                      input logic [2:0]  fc3);
    fp_unp_p0a_w_t        r;
    logic [P0A_EXP_W-1:0] exp_max;
    logic [63:0]          f64;
    logic [55:0]          f56;
    logic [51:0]          frac52;
    logic                 frac_zero, exp_is_zero, exp_is_max;
    begin
      r           = '0;
      exp_max     = '0;
      f64         = 64'd0;
      f56         = 56'd0;
      frac52      = 52'd0;
      if (USE_FP80 && fc3[2]) begin
        r.is_fp80 = 1'b1;
        r.sign    = bits_hi[15];
        r.exp_raw = bits_hi[P0A_EXP_W-1:0];
        exp_max   = {P0A_EXP_W{1'b1}};
        r.bias    = exp_s_t'(16383);
        r.j_bit   = bits_lo[63];
        r.frac    = bits_lo[FRAC_W-1:0];
      end else begin
        r.is_fp80 = 1'b0;
        if (SLIM_VPU_FP64) begin
          if (fc3[1:0] == FPU_FMT_S) begin
            r.sign    = bits_lo[31];
            r.exp_raw = {{(P0A_EXP_W-8){1'b0}}, bits_lo[30:23]};
            exp_max   = P0A_EXP_W'(255);
            r.bias    = exp_s_t'(127);
            frac52    = {bits_lo[22:0], 29'd0};
          end else begin
            r.sign    = bits_lo[63];
            r.exp_raw = {{(P0A_EXP_W-11){1'b0}}, bits_lo[62:52]};
            exp_max   = P0A_EXP_W'(2047);
            r.bias    = exp_s_t'(1023);
            frac52    = bits_lo[51:0];
          end
        end else begin
          unique case (fc3[1:0])
            FPU_FMT_D: begin
              r.sign    = bits_lo[63];
              r.exp_raw = {{(P0A_EXP_W-11){1'b0}}, bits_lo[62:52]};
              exp_max   = P0A_EXP_W'(2047);
              r.bias    = exp_s_t'(1023);
              frac52    = bits_lo[51:0];
            end
            FPU_FMT_S: begin
              r.sign    = bits_lo[31];
              r.exp_raw = {{(P0A_EXP_W-8){1'b0}}, bits_lo[30:23]};
              exp_max   = P0A_EXP_W'(255);
              r.bias    = exp_s_t'(127);
              frac52    = {bits_lo[22:0], 29'd0};
            end
            FPU_FMT_H: begin
              r.sign    = bits_lo[15];
              r.exp_raw = {{(P0A_EXP_W-5){1'b0}}, bits_lo[14:10]};
              exp_max   = P0A_EXP_W'(31);
              r.bias    = exp_s_t'(15);
              frac52    = {bits_lo[9:0], 42'd0};
            end
            default: begin
              r.sign    = bits_lo[15];
              r.exp_raw = {{(P0A_EXP_W-8){1'b0}}, bits_lo[14:7]};
              exp_max   = P0A_EXP_W'(255);
              r.bias    = exp_s_t'(127);
              frac52    = {bits_lo[6:0], 45'd0};
            end
          endcase
        end
        r.frac  = '0;
        r.frac[FRAC_W-1 -: 52] = frac52;
        r.j_bit = (r.exp_raw != '0) && (r.exp_raw != exp_max);
      end

      if (USE_FP80) begin
        f64 = 64'({r.frac[FRAC_W-1:0], 1'b0});
        for (int k = 0; k < 8; k++) begin
          r.nz8[k]                = |f64[k*8 +: 8];
          r.lzc3_packed[k*3 +: 3] = fpu_lzc8(f64[k*8 +: 8]);
        end
      end else begin
        f56 = {r.frac[51:0], 4'b0000};
        for (int k = 0; k < 7; k++) begin
          r.nz8[k]                = |f56[k*8 +: 8];
          r.lzc3_packed[k*3 +: 3] = fpu_lzc8(f56[k*8 +: 8]);
        end
      end

      frac_zero   = ~(|r.nz8);
      exp_is_zero = (r.exp_raw == '0);
      exp_is_max  = (r.exp_raw == exp_max);

      if (USE_FP80 && r.is_fp80) begin
        if (exp_is_zero) begin
          if (!r.j_bit && frac_zero) r.is_zero       = 1'b1;
          else if (!r.j_bit)         r.is_sub        = 1'b1;
          else                       r.is_pseudo_den = 1'b1;
        end else if (!r.j_bit) begin
          if (!MutFp80UnnormalOk) begin
            r.is_unnormal = 1'b1;
            r.is_nan      = 1'b1;
            r.is_snan     = 1'b1;
          end else begin
            if (exp_is_max && frac_zero) r.is_inf      = 1'b1;
            else if (frac_zero)          r.is_zero     = 1'b1;
            else                         r.is_unnormal = 1'b1;
          end
        end else if (exp_is_max) begin
          r.is_inf  = frac_zero;
          r.is_nan  = !frac_zero;
          r.is_snan = !frac_zero && !r.frac[FRAC_W-1];
        end
      end else begin
        r.is_zero = exp_is_zero && frac_zero;
        r.is_sub  = exp_is_zero && !frac_zero;
        r.is_inf  = exp_is_max  && frac_zero;
        r.is_nan  = exp_is_max  && !frac_zero;
        r.is_snan = r.is_nan    && !r.frac[FRAC_W-1];
      end
      return r;
    end
  endfunction

  function automatic fp_unpack_w_t fpuc_unpack_p0b_w(input fp_unp_p0a_w_t u0);
    fp_unpack_w_t r;
    logic [5:0]   lzc;
    begin
      r               = '0;
      r.sign          = u0.sign;
      r.is_zero       = u0.is_zero;
      r.is_sub        = u0.is_sub;
      r.is_pseudo_den = USE_FP80 && u0.is_pseudo_den;
      r.is_unnormal   = USE_FP80 && u0.is_unnormal && !MutFp80UnnormalOk;
      r.is_inf        = u0.is_inf;
      r.is_nan        = u0.is_nan;
      r.is_snan       = u0.is_snan;
      if (USE_FP80) begin
        if      (u0.nz8[P0A_NZ_W-1]) lzc = {3'd0, u0.lzc3_packed[P0A_LZC3_W-1 -: 3]};
        else if (u0.nz8[6])          lzc = {3'd1, u0.lzc3_packed[20:18]};
        else if (u0.nz8[5])          lzc = {3'd2, u0.lzc3_packed[17:15]};
        else if (u0.nz8[4])          lzc = {3'd3, u0.lzc3_packed[14:12]};
        else if (u0.nz8[3])          lzc = {3'd4, u0.lzc3_packed[11:9]};
        else if (u0.nz8[2])          lzc = {3'd5, u0.lzc3_packed[8:6]};
        else if (u0.nz8[1])          lzc = {3'd6, u0.lzc3_packed[5:3]};
        else if (u0.nz8[0])          lzc = {3'd7, u0.lzc3_packed[2:0]};
        else                         lzc = 6'd63;
      end else begin
        if      (u0.nz8[6]) lzc = {3'd0, u0.lzc3_packed[20:18]};
        else if (u0.nz8[5]) lzc = {3'd1, u0.lzc3_packed[17:15]};
        else if (u0.nz8[4]) lzc = {3'd2, u0.lzc3_packed[14:12]};
        else if (u0.nz8[3]) lzc = {3'd3, u0.lzc3_packed[11:9]};
        else if (u0.nz8[2]) lzc = {3'd4, u0.lzc3_packed[8:6]};
        else if (u0.nz8[1]) lzc = {3'd5, u0.lzc3_packed[5:3]};
        else if (u0.nz8[0]) lzc = {3'd6, u0.lzc3_packed[2:0]};
        else                lzc = 6'd52;
      end

      if (u0.is_zero) begin
        r.exp  = (USE_FP80 && u0.is_fp80) ? -exp_s_t'(20000) : -exp_s_t'(4096);
        r.mant = '0;
      end else if (u0.is_sub) begin
        r.mant = {1'b0, u0.frac} << (lzc + 6'd1);
        r.exp  = -u0.bias - $signed({{(EXP_W-6){1'b0}}, lzc});
      end else if (USE_FP80 && u0.is_pseudo_den) begin
        r.mant = {1'b1, u0.frac};
        r.exp  = -exp_s_t'(16382);
      end else if (USE_FP80 && u0.is_unnormal && MutFp80UnnormalOk) begin
        r.mant = {1'b0, u0.frac} << (lzc + 6'd1);
        r.exp  = $signed({{(EXP_W-P0A_EXP_W){1'b0}}, u0.exp_raw}) - exp_s_t'(16384) -
                 $signed({{(EXP_W-6){1'b0}}, lzc});
      end else if (u0.is_inf || u0.is_nan) begin
        r.exp  = '0;
        r.mant = (USE_FP80 && u0.is_fp80) ? {u0.j_bit, u0.frac} : {1'b0, u0.frac};
      end else begin
        r.mant = {1'b1, u0.frac};
        r.exp  = $signed({{(EXP_W-P0A_EXP_W){1'b0}}, u0.exp_raw}) - u0.bias;
      end
      return r;
    end
  endfunction

  function automatic fpu_csa80_t fpu_csa3_80(input logic [79:0] a,
                                             input logic [79:0] b,
                                             input logic [79:0] c);
    fpu_csa80_t r;
    begin
      r.s = a ^ b ^ c;
      r.c = {((a[78:0] & b[78:0]) | (a[78:0] & c[78:0]) | (b[78:0] & c[78:0])), 1'b0};
      return r;
    end
  endfunction

  // 16x64 pure 6-level 3:2 Wallace CSA slice (4 slices -> exact 64x64 product in 2 phases!)
  function automatic fpu_csa80_t fpu_mul16x64_csa(input logic [63:0] a,
                                                  input logic [15:0] b_q0,
                                                  input logic [15:0] b_q1,
                                                  input logic [15:0] b_q2,
                                                  input logic [15:0] b_q3);
    logic [79:0] l0 [16];
    logic [79:0] l1 [11];
    logic [79:0] l2 [8];
    logic [79:0] l3 [6];
    logic [79:0] l4 [4];
    logic [79:0] l5 [3];
    fpu_csa80_t  t;
    begin
      for (int k = 0; k < 16; k++) begin
        logic [63:0] row_a;
        row_a = {b_q3[k] ? a[63:48] : 16'd0,
                 b_q2[k] ? a[47:32] : 16'd0,
                 b_q1[k] ? a[31:16] : 16'd0,
                 b_q0[k] ? a[15:0]  : 16'd0};
        l0[k] = {16'd0, row_a} << k;
      end
      for (int i = 0; i < 5; i++) begin
        t           = fpu_csa3_80(l0[3*i], l0[3*i + 1], l0[3*i + 2]);
        l1[2*i]     = t.s;
        l1[2*i + 1] = t.c;
      end
      l1[10] = l0[15];
      for (int i = 0; i < 3; i++) begin
        t           = fpu_csa3_80(l1[3*i], l1[3*i + 1], l1[3*i + 2]);
        l2[2*i]     = t.s;
        l2[2*i + 1] = t.c;
      end
      l2[6] = l1[9];
      l2[7] = l1[10];
      for (int i = 0; i < 2; i++) begin
        t           = fpu_csa3_80(l2[3*i], l2[3*i + 1], l2[3*i + 2]);
        l3[2*i]     = t.s;
        l3[2*i + 1] = t.c;
      end
      l3[4] = l2[6];
      l3[5] = l2[7];
      for (int i = 0; i < 2; i++) begin
        t           = fpu_csa3_80(l3[3*i], l3[3*i + 1], l3[3*i + 2]);
        l4[2*i]     = t.s;
        l4[2*i + 1] = t.c;
      end
      t     = fpu_csa3_80(l4[0], l4[1], l4[2]);
      l5[0] = t.s;
      l5[1] = t.c;
      l5[2] = l4[3];
      return fpu_csa3_80(l5[0], l5[1], l5[2]);
    end
  endfunction

  function automatic fpu_csa128_t fpu_csa3_128(input logic [127:0] a,
                                               input logic [127:0] b,
                                               input logic [127:0] c);
    fpu_csa128_t r;
    begin
      r.s = a ^ b ^ c;
      r.c = {((a[126:0] & b[126:0]) | (a[126:0] & c[126:0]) | (b[126:0] & c[126:0])), 1'b0};
      return r;
    end
  endfunction

  // 32x4-bit Carry-Select + 5-Level Kogge-Stone Prefix 128-bit CPA
  function automatic logic [127:0] fpu_add128_csel(input logic [127:0] a,
                                                   input logic [127:0] b);
    logic [127:0] sum_v;
    logic [3:0]   s0 [32], s1 [32];
    logic [31:0]  g0, p0, g1, p1, g2, p2, g3, p3, g4, p4, g5;
    begin
      sum_v = 128'd0;
      for (int i = 0; i < 32; i++) begin
        logic [4:0] a0, a1;
        a0    = {1'b0, a[i*4 +: 4]} + {1'b0, b[i*4 +: 4]};
        a1    = {1'b0, a[i*4 +: 4]} + {1'b0, b[i*4 +: 4]} + 5'd1;
        s0[i] = a0[3:0];
        s1[i] = a1[3:0];
        g0[i] = a0[4];
        p0[i] = (i == 0) ? 1'b0 : a1[4];
      end
      for (int i = 0; i < 32; i++) begin
        g1[i] = (i >= 1) ? (g0[i] | (p0[i] & g0[i - 1])) : g0[i];
        p1[i] = (i >= 1) ? (p0[i] & p0[i - 1])           : p0[i];
      end
      for (int i = 0; i < 32; i++) begin
        g2[i] = (i >= 2) ? (g1[i] | (p1[i] & g1[i - 2])) : g1[i];
        p2[i] = (i >= 2) ? (p1[i] & p1[i - 2])           : p1[i];
      end
      for (int i = 0; i < 32; i++) begin
        g3[i] = (i >= 4) ? (g2[i] | (p2[i] & g2[i - 4])) : g2[i];
        p3[i] = (i >= 4) ? (p2[i] & p2[i - 4])           : p2[i];
      end
      for (int i = 0; i < 32; i++) begin
        g4[i] = (i >= 8) ? (g3[i] | (p3[i] & g3[i - 8])) : g3[i];
        p4[i] = (i >= 8) ? (p3[i] & p3[i - 8])           : p3[i];
      end
      for (int i = 0; i < 32; i++) begin
        g5[i] = (i >= 16) ? (g4[i] | (p4[i] & g4[i - 16])) : g4[i];
      end
      sum_v[3:0] = s0[0];
      for (int i = 1; i < 32; i++) begin
        sum_v[i*4 +: 4] = g5[i - 1] ? s1[i] : s0[i];
      end
      return sum_v;
    end
  endfunction

  // 16x8 + 1x2 Carry-Select + 5-Level Kogge-Stone Prefix 131-bit Adder
  function automatic logic [130:0] fpu_add131_csel(input logic [129:0] a,
                                                   input logic [129:0] b,
                                                   input logic         cin);
    logic [130:0] sum_v;
    logic [7:0]   s0 [16], s1 [16];
    logic [1:0]   s0_16, s1_16;
    logic [16:0]  g0, p0, g1, p1, g2, p2, g3, p3, g4, p4, g5;
    logic [2:0]   a0_16, a1_16;
    begin
      sum_v = 131'd0;
      for (int i = 0; i < 16; i++) begin
        logic [8:0] a0, a1;
        a0    = {1'b0, a[i*8 +: 8]} + {1'b0, b[i*8 +: 8]};
        a1    = {1'b0, a[i*8 +: 8]} + {1'b0, b[i*8 +: 8]} + 9'd1;
        s0[i] = a0[7:0];
        s1[i] = a1[7:0];
        g0[i] = (i == 0) ? (cin ? a1[8] : a0[8]) : a0[8];
        p0[i] = (i == 0) ? 1'b0                  : a1[8];
      end
      a0_16  = {1'b0, a[129:128]} + {1'b0, b[129:128]};
      a1_16  = {1'b0, a[129:128]} + {1'b0, b[129:128]} + 3'd1;
      s0_16  = a0_16[1:0];
      s1_16  = a1_16[1:0];
      g0[16] = a0_16[2];
      p0[16] = a1_16[2];
      for (int i = 0; i < 17; i++) begin
        g1[i] = (i >= 1) ? (g0[i] | (p0[i] & g0[i - 1])) : g0[i];
        p1[i] = (i >= 1) ? (p0[i] & p0[i - 1])           : p0[i];
      end
      for (int i = 0; i < 17; i++) begin
        g2[i] = (i >= 2) ? (g1[i] | (p1[i] & g1[i - 2])) : g1[i];
        p2[i] = (i >= 2) ? (p1[i] & p1[i - 2])           : p1[i];
      end
      for (int i = 0; i < 17; i++) begin
        g3[i] = (i >= 4) ? (g2[i] | (p2[i] & g2[i - 4])) : g2[i];
        p3[i] = (i >= 4) ? (p2[i] & p2[i - 4])           : p2[i];
      end
      for (int i = 0; i < 17; i++) begin
        g4[i] = (i >= 8) ? (g3[i] | (p3[i] & g3[i - 8])) : g3[i];
        p4[i] = (i >= 8) ? (p3[i] & p3[i - 8])           : p3[i];
      end
      for (int i = 0; i < 17; i++) begin
        g5[i] = (i >= 16) ? (g4[i] | (p4[i] & g4[i - 16])) : g4[i];
      end
      sum_v[7:0] = cin ? s1[0] : s0[0];
      for (int i = 1; i < 16; i++) begin
        sum_v[i*8 +: 8] = g5[i - 1] ? s1[i] : s0[i];
      end
      sum_v[129:128] = g5[15] ? s1_16 : s0_16;
      sum_v[130]     = g5[16];
      return sum_v;
    end
  endfunction

  // 8x8 + 1-bit Carry-Select 65-bit Incrementer ({cout, q+inc})
  function automatic logic [65:0] fpu_inc65_csel(input logic [64:0] q,
                                                 input logic        inc);
    logic [7:0]  bp1 [8];
    logic [7:0]  all1, cin_b;
    logic        c64;
    logic [65:0] r;
    begin
      r = 66'd0;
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
      c64      = inc & (&all1[7:0]);
      for (int i = 0; i < 8; i++) begin
        r[i*8 +: 8] = cin_b[i] ? bp1[i] : q[i*8 +: 8];
      end
      r[64] = c64 ^ q[64];
      r[65] = c64 & q[64];
      return r;
    end
  endfunction

  // 8x8 + 6-bit Carry-Select 70-bit Unsigned Adder (for 3*divisor in DS_PREP2)
  function automatic logic [69:0] fpu_add70_csel(input logic [69:0] a,
                                                 input logic [69:0] b);
    logic [69:0] sum_v;
    logic [7:0]  s0 [8], s1 [8];
    logic [5:0]  s0_8, s1_8;
    logic [8:0]  g0, p0, g1, p1, g2, p2, g3, p3, g4;
    logic [6:0]  a0_8, a1_8;
    begin
      sum_v = 70'd0;
      for (int i = 0; i < 8; i++) begin
        logic [8:0] a0, a1;
        a0    = {1'b0, a[i*8 +: 8]} + {1'b0, b[i*8 +: 8]};
        a1    = {1'b0, a[i*8 +: 8]} + {1'b0, b[i*8 +: 8]} + 9'd1;
        s0[i] = a0[7:0];
        s1[i] = a1[7:0];
        g0[i] = a0[8];
        p0[i] = (i == 0) ? 1'b0 : a1[8];
      end
      a0_8  = {1'b0, a[69:64]} + {1'b0, b[69:64]};
      a1_8  = {1'b0, a[69:64]} + {1'b0, b[69:64]} + 7'd1;
      s0_8  = a0_8[5:0];
      s1_8  = a1_8[5:0];
      g0[8] = a0_8[6];
      p0[8] = a1_8[6];
      for (int i = 0; i < 9; i++) begin
        g1[i] = (i >= 1) ? (g0[i] | (p0[i] & g0[i - 1])) : g0[i];
        p1[i] = (i >= 1) ? (p0[i] & p0[i - 1])           : p0[i];
      end
      for (int i = 0; i < 9; i++) begin
        g2[i] = (i >= 2) ? (g1[i] | (p1[i] & g1[i - 2])) : g1[i];
        p2[i] = (i >= 2) ? (p1[i] & p1[i - 2])           : p1[i];
      end
      for (int i = 0; i < 9; i++) begin
        g3[i] = (i >= 4) ? (g2[i] | (p2[i] & g2[i - 4])) : g2[i];
        p3[i] = (i >= 4) ? (p2[i] & p2[i - 4])           : p2[i];
      end
      for (int i = 0; i < 9; i++) begin
        g4[i] = (i >= 8) ? (g3[i] | (p3[i] & g3[i - 8])) : g3[i];
      end
      sum_v[7:0] = s0[0];
      for (int i = 1; i < 8; i++) begin
        sum_v[i*8 +: 8] = g4[i - 1] ? s1[i] : s0[i];
      end
      sum_v[69:64] = g4[7] ? s1_8 : s0_8;
      return sum_v;
    end
  endfunction

  // 8x8 + 6-bit Carry-Select 70-bit Raw Subtractor ({ge, a - b})
  function automatic logic [70:0] fpu_sub70_raw(input logic [69:0] a,
                                                input logic [69:0] b);
    logic [69:0] bi, sub_v;
    logic [7:0]  s0 [8], s1 [8];
    logic [5:0]  s0_8, s1_8;
    logic [8:0]  g0, p0, g1, p1, g2, p2, g3, p3, g4;
    logic [6:0]  a0_8, a1_8;
    begin
      bi = ~b;
      for (int i = 0; i < 8; i++) begin
        logic [8:0] a0, a1;
        a0    = {1'b0, a[i*8 +: 8]} + {1'b0, bi[i*8 +: 8]};
        a1    = {1'b0, a[i*8 +: 8]} + {1'b0, bi[i*8 +: 8]} + 9'd1;
        s0[i] = a0[7:0];
        s1[i] = a1[7:0];
        g0[i] = (i == 0) ? a1[8] : a0[8];
        p0[i] = (i == 0) ? 1'b0  : a1[8];
      end
      a0_8  = {1'b0, a[69:64]} + {1'b0, bi[69:64]};
      a1_8  = {1'b0, a[69:64]} + {1'b0, bi[69:64]} + 7'd1;
      s0_8  = a0_8[5:0];
      s1_8  = a1_8[5:0];
      g0[8] = a0_8[6];
      p0[8] = a1_8[6];
      for (int i = 0; i < 9; i++) begin
        g1[i] = (i >= 1) ? (g0[i] | (p0[i] & g0[i - 1])) : g0[i];
        p1[i] = (i >= 1) ? (p0[i] & p0[i - 1])           : p0[i];
      end
      for (int i = 0; i < 9; i++) begin
        g2[i] = (i >= 2) ? (g1[i] | (p1[i] & g1[i - 2])) : g1[i];
        p2[i] = (i >= 2) ? (p1[i] & p1[i - 2])           : p1[i];
      end
      for (int i = 0; i < 9; i++) begin
        g3[i] = (i >= 4) ? (g2[i] | (p2[i] & g2[i - 4])) : g2[i];
        p3[i] = (i >= 4) ? (p2[i] & p2[i - 4])           : p2[i];
      end
      for (int i = 0; i < 9; i++) begin
        g4[i] = (i >= 8) ? (g3[i] | (p3[i] & g3[i - 8])) : g3[i];
      end
      sub_v[7:0] = s1[0];
      for (int i = 1; i < 8; i++) begin
        sub_v[i*8 +: 8] = g4[i - 1] ? s1[i] : s0[i];
      end
      sub_v[69:64] = g4[7] ? s1_8 : s0_8;
      return {g4[8], sub_v};
    end
  endfunction

  // Fast 4x16-bit parallel 64-bit unsigned compare ({gt, lt, eq})
  function automatic logic [2:0] fpu_cmp64_fast(input logic [63:0] a,
                                                input logic [63:0] b);
    logic [3:0] gt_k, lt_k, eq_k;
    logic       gt_v, lt_v, eq_v;
    begin
      for (int k = 0; k < 4; k++) begin
        logic [15:0] ak, bk;
        ak      = a[k*16 +: 16];
        bk      = b[k*16 +: 16];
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
