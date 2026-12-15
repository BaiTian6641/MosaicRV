// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_fp_lane.sv -- Canonical 3-Stage Pipelined IEEE-754 FP32 / FP16 / BF16
// Execution Lane (II = 1, Latency = 3 Cycles, Shared 2x MULTALU27X18 DSPs).
//
// Strictly aligned with canonical MosaicRV `rtl/core/mosaic_fpu.sv`,
// `rtl/core/mosaic_fpu_numeric.svh`, `rtl/core/mosaic_fp_unit.sv`, and
// `rtl/core/mosaic_vec_fp.sv`:
//   * Single-rounding IEEE-754 FMA (`FMADD/FMSUB/FNMSUB/FNMADD/FADD/FSUB/FMUL`)
//     across binary32 (S), binary16 (H / Zfh), and bfloat16 (BF16 / Zfbfmin).
//   * All 5 IEEE-754 rounding modes (`RNE/RTZ/RDN/RUP/RMM`), exact post-rounding
//     tininess (`UF`/`NX`), canonical quiet NaNs (`0x7FC00000`, `0x7E00`, `0x7FC0`),
//     exact signed-zero semantics, `0*inf+qNaN -> NV`, exact `FMIN/FMAX`,
//     `FSGNJ/N/X`, `FEQ/FNE/FLT/FLE/FGT/FGE`, `FCLASS`, `FMV`, and optional
//     (`HAS_SCALAR_CVT=1`) `FCVT` (FP<->Int32/64 & FP32<->FP16/BF16).
//   * Instantiated 2x inside `mcu_vpu_128` for Zero-Dark-Silicon Dual-Mode use:
//       - Vector Lockstep Mode: 2 elements/cycle (`4xFP32` in 2 issue beats!)
//       - Scalar Disaggregated Mode: 2 independent scalar FP ops/cycle (`4 FLOP/cyc`!)
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, 0 `$div/$mod`, Verilator -Wall clean.
// ============================================================================

`ifndef MCU_FP_LANE_SV_
`define MCU_FP_LANE_SV_
`ifdef GOWIN_FPGA_FIT
`ifndef GOWIN_NO_FP_DSP
`define MCU_FP_LANE_USE_DSP
`endif
`endif

`default_nettype none

module mcu_fp_lane #(
    parameter bit          HAS_SCALAR_CVT = 1'b0,
    parameter int unsigned TAG_W          = 16
) (
    input  logic             clk_i,
    input  logic             rst_i,
    input  logic             s1_squash_i,      // Squash S1 op (e.g., older Pipe-0 MEM trap!)

    // Stage-0 Issue Port (II = 1)
    input  logic             req_valid_i,
    input  logic [4:0]       req_op_i,         // FOP_* encoding
    input  logic [1:0]       req_src_fmt_i,    // 1=S, 2=H, 3=BF16
    input  logic [1:0]       req_dst_fmt_i,    // 1=S, 2=H, 3=BF16
    input  logic [2:0]       req_rm_i,         // 0=RNE,1=RTZ,2=RDN,3=RUP,4=RMM
    input  logic [31:0]      req_a_i,          // Unboxed FP operand A (or raw bits for FMV_X)
    input  logic [31:0]      req_b_i,          // Unboxed FP operand B
    input  logic [31:0]      req_c_i,          // Unboxed FP operand C (FMA addend)
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]      req_int_a_i,      // Integer source for FCVT_IF / FMV_F
    input  logic             req_cvt_is64_i,   // 1=64-bit int (L/LU), 0=32-bit int (W/WU)
    input  logic             req_cvt_signed_i, // 1=signed (W/L), 0=unsigned (WU/LU)
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic             req_nan_prop_i = 1'b0, // 1=canonical NaN propagation on MIN/MAX & 0 on CVT_FI(NaN)
    input  logic [TAG_W-1:0] req_tag_i,

    // Stage-3 Output Port (exact 3-cycle latency, always accepted)
    output logic             rsp_valid_o,
    output logic [63:0]      rsp_data_o,       // Low 32b FP (boxed) or 64b Int/Cmp/Class
    output logic [4:0]       rsp_fflags_o,     // {NV, DZ, OF, UF, NX}
    output logic [TAG_W-1:0] rsp_tag_o,
    output logic             busy_o
);

  // =========================================================================
  // 0. Canonical Format, Rounding Mode & Operation Constants
  // =========================================================================
  localparam logic [1:0] FP_FMT_S    = 2'd1;
  localparam logic [1:0] FP_FMT_H    = 2'd2;
  localparam logic [1:0] FP_FMT_BF16 = 2'd3;

  localparam logic [2:0] FP_RM_RNE   = 3'd0;
  localparam logic [2:0] FP_RM_RTZ   = 3'd1;
  localparam logic [2:0] FP_RM_RDN   = 3'd2;
  localparam logic [2:0] FP_RM_RUP   = 3'd3;
  localparam logic [2:0] FP_RM_RMM   = 3'd4;

  localparam logic [4:0] FOP_ADD     = 5'd0;
  localparam logic [4:0] FOP_SUB     = 5'd1;
  /* verilator lint_off UNUSEDPARAM */
  localparam logic [4:0] FOP_RSUB    = 5'd2;
  /* verilator lint_on UNUSEDPARAM */
  localparam logic [4:0] FOP_MUL     = 5'd3;
  localparam logic [4:0] FOP_MADD    = 5'd4;
  localparam logic [4:0] FOP_MSUB    = 5'd5;
  localparam logic [4:0] FOP_NMADD   = 5'd6;
  localparam logic [4:0] FOP_NMSUB   = 5'd7;
  localparam logic [4:0] FOP_MIN     = 5'd8;
  localparam logic [4:0] FOP_MAX     = 5'd9;
  localparam logic [4:0] FOP_SGNJ    = 5'd10;
  localparam logic [4:0] FOP_SGNJN   = 5'd11;
  localparam logic [4:0] FOP_SGNJX   = 5'd12;
  localparam logic [4:0] FOP_FEQ     = 5'd13;
  localparam logic [4:0] FOP_FNE     = 5'd14;
  localparam logic [4:0] FOP_FLT     = 5'd15;
  localparam logic [4:0] FOP_FLE     = 5'd16;
  localparam logic [4:0] FOP_FGT     = 5'd17;
  /* verilator lint_off UNUSEDPARAM */
  localparam logic [4:0] FOP_FGE     = 5'd18;
  /* verilator lint_on UNUSEDPARAM */
  localparam logic [4:0] FOP_CLASS   = 5'd19;
  localparam logic [4:0] FOP_MV_X    = 5'd20;
  localparam logic [4:0] FOP_MV_F    = 5'd21;
  localparam logic [4:0] FOP_CVT_FI  = 5'd22;
  localparam logic [4:0] FOP_CVT_IF  = 5'd23;
  localparam logic [4:0] FOP_CVT_FF  = 5'd24;
  localparam logic [4:0] FOP_ABS     = 5'd25;
  localparam logic [4:0] FOP_NEG     = 5'd26;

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

  // =========================================================================
  // 1. Canonical IEEE-754 Helper Functions (Bit-Exact `mosaic_fpu_numeric.svh`)
  // =========================================================================
  function automatic logic [3:0] fp_lzc16(input logic [15:0] x);
    logic [7:0] t8;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [3:0] t4;
    /* verilator lint_on UNUSEDSIGNAL */
    logic       h8, h4, h2, h1;
    begin
      h8 = |x[15:8];  t8 = h8 ? x[15:8]  : x[7:0];
      h4 = |t8[7:4];  t4 = h4 ? t8[7:4]  : t8[3:0];
      h2 = |t4[3:2];  h1 = h2 ? t4[3]    : t4[1];
      return {!h8, !h4, !h2, !h1};
    end
  endfunction

  function automatic logic [5:0] fp_lzc64(input logic [63:0] v);
    logic [31:0] v32;
    logic [15:0] v16;
    logic [7:0]  v8;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [3:0]  v4;
    /* verilator lint_on UNUSEDSIGNAL */
    logic        v2_hi;
    logic        hi32, hi16, hi8, hi4, hi2;
    begin
      hi32 = |v[63:32]; v32 = hi32 ? v[63:32] : v[31:0];
      hi16 = |v32[31:16]; v16 = hi16 ? v32[31:16] : v32[15:0];
      hi8  = |v16[15:8];  v8  = hi8  ? v16[15:8]  : v16[7:0];
      hi4  = |v8[7:4];    v4  = hi4  ? v8[7:4]    : v8[3:0];
      hi2  = |v4[3:2];    v2_hi = hi2 ? v4[3]     : v4[1];
      return {!hi32, !hi16, !hi8, !hi4, !hi2, !v2_hi};
    end
  endfunction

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

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [31:0] fp32_with_sign(input logic [31:0] raw,
                                                 input logic        s,
                                                 input logic [1:0]  fmt);
    unique case (fmt)
      FP_FMT_H,
      FP_FMT_BF16: fp32_with_sign = {16'hFFFF, s, raw[14:0]};
      default:     fp32_with_sign = {s, raw[30:0]};
    endcase
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

`ifndef MCU_FP_LANE_USE_DSP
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
        default: begin // FP_FMT_S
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
`else
  typedef struct packed {
    fp32_unp_t   u;
    logic [22:0] s8;
    logic [2:0]  lz_lo;
  } fp32_unp_pre_t;

  function automatic fp32_unp_pre_t fp32_unpack_pre(input logic [31:0] bits,
                                                    input logic [1:0]  fmt);
    fp32_unp_pre_t     p;
    logic [7:0]        exp_raw, exp_max;
    logic [22:0]       frac;
    logic              frac_z, nz8_2, nz8_1;
    logic [1:0]        lz_hi;
    logic [6:0]        c8_hi;
    logic [2:0]        c4_hi;
    logic              h4, h2, h1;
    logic [4:0]        lz;
    logic signed [9:0] exp_base_s, exp_adj_s;
    begin
      p = '0;
      unique case (fmt)
        FP_FMT_H: begin
          p.u.sign = bits[15];
          exp_raw  = {3'b000, bits[14:10]};
          exp_max  = 8'd31;
          frac     = {bits[9:0], 13'd0};
        end
        FP_FMT_BF16: begin
          p.u.sign = bits[15];
          exp_raw  = bits[14:7];
          exp_max  = 8'd255;
          frac     = {bits[6:0], 16'd0};
        end
        default: begin
          p.u.sign = bits[31];
          exp_raw  = bits[30:23];
          exp_max  = 8'd255;
          frac     = bits[22:0];
        end
      endcase
      frac_z      = (frac == 23'd0);
      p.u.is_zero = (exp_raw == 8'd0) && frac_z;
      p.u.is_sub  = (exp_raw == 8'd0) && !frac_z;
      p.u.is_inf  = (exp_raw == exp_max) && frac_z;
      p.u.is_nan  = (exp_raw == exp_max) && !frac_z;
      p.u.is_snan = p.u.is_nan && !frac[22];

      nz8_2 = |frac[22:15];
      nz8_1 = |frac[14:7];
      if (nz8_2)      begin lz_hi = 2'd0; c8_hi = frac[22:16]; p.s8 = frac; end
      else if (nz8_1) begin lz_hi = 2'd1; c8_hi = frac[14:8];  p.s8 = {frac[14:0], 8'd0}; end
      else            begin lz_hi = 2'd2; c8_hi = frac[6:0];   p.s8 = {frac[6:0], 16'd0}; end

      h4      = |c8_hi[6:3]; c4_hi = h4 ? c8_hi[6:4] : c8_hi[2:0];
      h2      = |c4_hi[2:1]; h1    = h2 ? c4_hi[2]   : c4_hi[0];
      p.lz_lo = {!h4, !h2, !h1};
      lz      = {lz_hi, p.lz_lo};

      exp_base_s = p.u.is_sub ? $signed({5'b11111, ~lz}) : $signed({2'b00, exp_raw});
      exp_adj_s  = (fmt == FP_FMT_H) ? (p.u.is_sub ? -10'sd14 : -10'sd15)
                                     : (p.u.is_sub ? -10'sd126 : -10'sd127);

      if (p.u.is_zero) begin
        p.u.exp  = 10'sd0;
        p.u.mant = 24'd0;
      end else begin
        p.u.exp  = exp_base_s + exp_adj_s;
        p.u.mant = {1'b1, frac};
      end
      return p;
    end
  endfunction
`endif

  // Subnormal-shifter-free unpack for FMA addend `C`: leaves subnormals unnormalized
  // (`mant = {1'b0, frac}`, `exp = E_min`) and eliminates 2x 23-bit LZC+barrel-shifters
  // across Lanes 0 & 1; Stage-1 `sub_neg_v` handles exact borrow when `pa > subnormal C`!
  function automatic fp32_unp_t fp32_unpack_nosub(input logic [31:0] bits,
                                                  input logic [1:0]  fmt);
    fp32_unp_t         u;
    logic [7:0]        exp_raw, exp_max;
    logic [22:0]       frac;
    logic              frac_z;
    logic signed [9:0] exp_bias_s, exp_min_s;
    begin
      u = '0;
      unique case (fmt)
        FP_FMT_H: begin
          u.sign     = bits[15];
          exp_raw    = {3'b000, bits[14:10]};
          exp_max    = 8'd31;
          frac       = {bits[9:0], 13'd0};
          exp_bias_s = -10'sd15;
          exp_min_s  = -10'sd14;
        end
        FP_FMT_BF16: begin
          u.sign     = bits[15];
          exp_raw    = bits[14:7];
          exp_max    = 8'd255;
          frac       = {bits[6:0], 16'd0};
          exp_bias_s = -10'sd127;
          exp_min_s  = -10'sd126;
        end
        default: begin // FP_FMT_S
          u.sign     = bits[31];
          exp_raw    = bits[30:23];
          exp_max    = 8'd255;
          frac       = bits[22:0];
          exp_bias_s = -10'sd127;
          exp_min_s  = -10'sd126;
        end
      endcase
      frac_z    = (frac == 23'd0);
      u.is_zero = (exp_raw == 8'd0) && frac_z;
      u.is_sub  = (exp_raw == 8'd0) && !frac_z;
      u.is_inf  = (exp_raw == exp_max) && frac_z;
      u.is_nan  = (exp_raw == exp_max) && !frac_z;
      u.is_snan = u.is_nan && !frac[22];
      if (u.is_zero) begin
        u.exp  = 10'sd0;
        u.mant = 24'd0;
      end else if (u.is_sub) begin
        u.exp  = exp_min_s;
        u.mant = {1'b0, frac};
      end else begin
        u.exp  = $signed({2'b00, exp_raw}) + exp_bias_s;
        u.mant = {1'b1, frac};
      end
      return u;
    end
  endfunction

`ifndef MCU_FP_LANE_USE_DSP
  function automatic logic [50:0] fp32_rshift50_sticky(input logic [49:0] x,
                                                       input logic [5:0]  sh,
                                                       input logic        ovf);
    logic [49:0] v5, v4, v3, v2, v1, v0;
    logic        st5, st4, st3, st2, st1, st0;
    begin
      if (ovf) begin
        return {|x, 50'd0};
      end else begin
        v5  = sh[5] ? {32'd0, x[49:32]}  : x;  st5 = sh[5] & (|x[31:0]);
        v4  = sh[4] ? {16'd0, v5[49:16]} : v5; st4 = sh[4] & (|v5[15:0]);
        v3  = sh[3] ? {8'd0,  v4[49:8]}  : v4; st3 = sh[3] & (|v4[7:0]);
        v2  = sh[2] ? {4'd0,  v3[49:4]}  : v3; st2 = sh[2] & (|v3[3:0]);
        v1  = sh[1] ? {2'd0,  v2[49:2]}  : v2; st1 = sh[1] & (|v2[1:0]);
        v0  = sh[0] ? {1'd0,  v1[49:1]}  : v1; st0 = sh[0] & v1[0];
        return {(st5 | st4 | st3 | st2 | st1 | st0), v0};
      end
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
`endif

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
  // 2. Stage-0 Combinational: Unpack, Fast Ops, Special Cases, Mul Prep
  // =========================================================================
  logic              s0_is_addsub_c, s0_is_mul_c, s0_is_fma_c, s0_is_fast_c;
  logic              s0_is_cvt_fi_c, s0_is_cvt_if_c, s0_is_cvt_ff_c;
  logic              s0_neg_p_c, s0_neg_c_c;
  logic [31:0]       s0_raw_a_c, s0_raw_b_c, s0_raw_c_c;
  fp32_unp_t         s0_ua_c, s0_ub_c, s0_uc_c;
  logic              s0_bypass_c;
  logic [63:0]       s0_byp_data_c;
  logic [4:0]        s0_byp_flags_c;
  logic [23:0]       s0_ma_c, s0_mb_c, s0_mc_c;
  logic signed [9:0] s0_ep_c, s0_ec_c;
  logic              s0_psgn_c, s0_csgn_c, s0_czero_c;
  logic              s0_if_sign_c;
  logic [63:0]       s0_if_abs64_c;

`ifdef MCU_FP_LANE_USE_DSP
  // Stage-0 Subnormal Left-Shifters offloaded to 2 x MULTALU27X18 DSPs (strictly acyclic!)
  wire fp32_unp_pre_t s0_ua_pre_c = fp32_unpack_pre(req_a_i, req_src_fmt_i);
  wire fp32_unp_pre_t s0_ub_pre_c = fp32_unpack_pre(req_b_i, req_src_fmt_i);
  wire [7:0]          s0_unp_a_oh8_c = 8'd1 << s0_ua_pre_c.lz_lo;
  wire [7:0]          s0_unp_b_oh8_c = 8'd1 << s0_ub_pre_c.lz_lo;
  (* syn_dspstyle = "dsp" *) logic [30:0] s0_unp_a_p_c, s0_unp_b_p_c;
  assign s0_unp_a_p_c = {8'd0, s0_ua_pre_c.s8} * {23'd0, s0_unp_a_oh8_c};
  assign s0_unp_b_p_c = {8'd0, s0_ub_pre_c.s8} * {23'd0, s0_unp_b_oh8_c};
  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_s0_unp_dsp_w = &{1'b0, s0_unp_a_p_c[30:23], s0_unp_b_p_c[30:23], s0_raw_b_c};
  /* verilator lint_on UNUSEDSIGNAL */
`endif
  always_comb begin : comb_s0
    /* verilator lint_off UNUSEDSIGNAL */
    fp32_unp_t   ua_v, ub_v, uc_v, ub_eff_v, uc_eff_v;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [30:0] ma31, mb31;
    logic [31:0] diff_m, mm_bits;
    logic        both_zero, mag_lt, mag_eq, eq, lt, any_nan, any_snan;
    logic        s_new, cmp_v, p_sgn, c_sgn, z_sgn, sp_nv, sp_sgn, sp_hit;
    logic [2:0]  sp_kind;
    logic [31:0] sp_bits;
    logic [9:0]  cls_mask;
    logic [63:0] int_ext_v;

    s0_is_addsub_c = (req_op_i == FOP_ADD) || (req_op_i == FOP_SUB);
    s0_is_mul_c    = (req_op_i == FOP_MUL);
    s0_is_fma_c    = (req_op_i == FOP_MADD) || (req_op_i == FOP_MSUB) ||
                     (req_op_i == FOP_NMADD) || (req_op_i == FOP_NMSUB);
    s0_is_cvt_fi_c = HAS_SCALAR_CVT && (req_op_i == FOP_CVT_FI);
    s0_is_cvt_if_c = HAS_SCALAR_CVT && (req_op_i == FOP_CVT_IF);
    s0_is_cvt_ff_c = HAS_SCALAR_CVT && (req_op_i == FOP_CVT_FF);
    s0_is_fast_c   = !(s0_is_addsub_c || s0_is_mul_c || s0_is_fma_c ||
                       s0_is_cvt_fi_c || s0_is_cvt_if_c || s0_is_cvt_ff_c);

    s0_neg_p_c = (req_op_i == FOP_NMADD) || (req_op_i == FOP_NMSUB);
    s0_neg_c_c = (req_op_i == FOP_SUB)   || (req_op_i == FOP_MSUB)  || (req_op_i == FOP_NMADD);

    // Direct operands (VFOP_RSUB swapped upstream in `mcu_vpu_128` -> saves 2x32b muxes/lane!)
    s0_raw_a_c = req_a_i;
    s0_raw_b_c = req_b_i;
    s0_raw_c_c = s0_is_addsub_c ? req_b_i : req_c_i;

`ifdef MCU_FP_LANE_USE_DSP
    ua_v = s0_ua_pre_c.u;
    if (ua_v.is_sub) ua_v.mant = {s0_unp_a_p_c[22:0], 1'b0};
    ub_v = s0_ub_pre_c.u;
    if (ub_v.is_sub) ub_v.mant = {s0_unp_b_p_c[22:0], 1'b0};
`else
    ua_v = fp32_unpack(s0_raw_a_c, req_src_fmt_i);
    ub_v = fp32_unpack(s0_raw_b_c, req_src_fmt_i);
`endif
    uc_v = fp32_unpack_nosub(req_c_i, req_src_fmt_i);

    s0_ua_c = ua_v;
    s0_ub_c = ub_v;
    s0_uc_c = uc_v;

    // Effective B and C for unified single-rounding FMA core
    if (s0_is_addsub_c || s0_is_cvt_ff_c) begin
      ub_eff_v      = '0;
      ub_eff_v.mant = 24'h80_0000; // exact +1.0
    end else begin
      ub_eff_v = ub_v;
    end

    if (s0_is_mul_c || s0_is_cvt_ff_c) begin
      uc_eff_v         = '0;
      uc_eff_v.is_zero = 1'b1;
    end else if (s0_is_addsub_c) begin
      uc_eff_v = ub_v;
    end else begin
      uc_eff_v = uc_v;
    end

    // ---- Fast Ops: MIN/MAX, SGNJ, ABS/NEG, CMP, CLASS, MV_X, MV_F ----
    ma31      = (req_src_fmt_i == FP_FMT_S) ? req_a_i[30:0] : {16'd0, req_a_i[14:0]};
    mb31      = (req_src_fmt_i == FP_FMT_S) ? req_b_i[30:0] : {16'd0, req_b_i[14:0]};
    diff_m    = {1'b0, ma31} - {1'b0, mb31};
    mag_lt    = diff_m[31];
    mag_eq    = (diff_m[30:0] == 31'd0);
    both_zero = ua_v.is_zero && ub_v.is_zero;
    eq        = both_zero || ((ua_v.sign == ub_v.sign) && mag_eq);
    lt        = !both_zero &&
                ((ua_v.sign != ub_v.sign) ? ua_v.sign : (ua_v.sign ? (!mag_lt && !mag_eq) : mag_lt));
    any_nan   = ua_v.is_nan | ub_v.is_nan;
    any_snan  = ua_v.is_snan | ub_v.is_snan;

    s_new = (req_op_i == FOP_SGNJN) ? (~ub_v.sign)
          : (req_op_i == FOP_SGNJX) ? (ua_v.sign ^ ub_v.sign)
          : (req_op_i == FOP_ABS)   ? 1'b0
          : (req_op_i == FOP_NEG)   ? (~ua_v.sign)
                                    : ub_v.sign;

    if ((ua_v.is_nan && ub_v.is_nan) || (req_nan_prop_i && any_nan))
                                    mm_bits = fp32_canon_nan(req_dst_fmt_i);
    else if (ua_v.is_nan)           mm_bits = fp32_with_sign(req_b_i, ub_v.sign, req_dst_fmt_i);
    else if (ub_v.is_nan)           mm_bits = fp32_with_sign(req_a_i, ua_v.sign, req_dst_fmt_i);
    else if (both_zero)             mm_bits = fp32_zero((req_op_i == FOP_MIN) ? (ua_v.sign | ub_v.sign)
                                                                              : (ua_v.sign & ub_v.sign), req_dst_fmt_i);
    else                            mm_bits = ((req_op_i == FOP_MIN) ^ lt)
                                            ? fp32_with_sign(req_b_i, ub_v.sign, req_dst_fmt_i)
                                            : fp32_with_sign(req_a_i, ua_v.sign, req_dst_fmt_i);

    unique case (req_op_i)
      FOP_FEQ: cmp_v = (!any_nan) && eq;
      FOP_FNE: cmp_v = any_nan || (!eq);
      FOP_FLT: cmp_v = (!any_nan) && lt;
      FOP_FLE: cmp_v = (!any_nan) && (lt || eq);
      FOP_FGT: cmp_v = (!any_nan) && (!lt) && (!eq);
      default: cmp_v = (!any_nan) && (!lt); // FOP_FGE
    endcase

    cls_mask = 10'd0;
    if (HAS_SCALAR_CVT) begin
      cls_mask[0] =  ua_v.sign &&  ua_v.is_inf;
      cls_mask[1] =  ua_v.sign && !ua_v.is_zero && !ua_v.is_sub && !ua_v.is_inf && !ua_v.is_nan;
      cls_mask[2] =  ua_v.sign &&  ua_v.is_sub;
      cls_mask[3] =  ua_v.sign &&  ua_v.is_zero;
      cls_mask[4] = !ua_v.sign &&  ua_v.is_zero;
      cls_mask[5] = !ua_v.sign &&  ua_v.is_sub;
      cls_mask[6] = !ua_v.sign && !ua_v.is_zero && !ua_v.is_sub && !ua_v.is_inf && !ua_v.is_nan;
      cls_mask[7] = !ua_v.sign &&  ua_v.is_inf;
      cls_mask[8] =  ua_v.is_nan &&  ua_v.is_snan;
      cls_mask[9] =  ua_v.is_nan && !ua_v.is_snan;
    end

    // ---- Special-Case Classifier for FMA / ADD / SUB / MUL / CVT_FF ----
    p_sgn  = ua_v.sign ^ ub_eff_v.sign ^ s0_neg_p_c;
    c_sgn  = (s0_is_mul_c || s0_is_cvt_ff_c) ? p_sgn : (uc_eff_v.sign ^ s0_neg_c_c);
    z_sgn  = (p_sgn == c_sgn) ? p_sgn : (req_rm_i == FP_RM_RDN);

    sp_hit  = 1'b0;
    sp_nv   = 1'b0;
    sp_kind = 3'd0;
    sp_sgn  = 1'b0;

    if (s0_is_cvt_ff_c) begin
      if (ua_v.is_nan) begin
        sp_hit = 1'b1; sp_nv = ua_v.is_snan; sp_kind = 3'd0;
      end else if (ua_v.is_inf) begin
        sp_hit = 1'b1; sp_kind = 3'd1; sp_sgn = ua_v.sign;
      end else if (ua_v.is_zero) begin
        sp_hit = 1'b1; sp_kind = 3'd2; sp_sgn = ua_v.sign;
      end
    end else if (!s0_is_fast_c && !s0_is_cvt_fi_c && !s0_is_cvt_if_c) begin
      if ((ua_v.is_inf && ub_eff_v.is_zero) || (ua_v.is_zero && ub_eff_v.is_inf)) begin
        sp_hit = 1'b1; sp_nv = 1'b1; sp_kind = 3'd0;
      end else if (ua_v.is_nan || ub_eff_v.is_nan || (!s0_is_mul_c && uc_eff_v.is_nan)) begin
        sp_hit = 1'b1; sp_nv = ua_v.is_snan | ub_eff_v.is_snan | (!s0_is_mul_c && uc_eff_v.is_snan); sp_kind = 3'd0;
      end else if (ua_v.is_inf || ub_eff_v.is_inf) begin
        sp_hit = 1'b1;
        if (!s0_is_mul_c && uc_eff_v.is_inf && (c_sgn != p_sgn)) begin
          sp_nv = 1'b1; sp_kind = 3'd0;
        end else begin
          sp_kind = 3'd1; sp_sgn = p_sgn;
        end
      end else if (!s0_is_mul_c && uc_eff_v.is_inf) begin
        sp_hit = 1'b1; sp_kind = 3'd1; sp_sgn = c_sgn;
      end else if (ua_v.is_zero || ub_eff_v.is_zero) begin
        sp_hit = 1'b1;
        if (s0_is_mul_c || uc_eff_v.is_zero) begin sp_kind = 3'd2; sp_sgn = z_sgn; end
        else                                 begin sp_kind = 3'd3; sp_sgn = c_sgn; end
      end else if (s0_is_addsub_c && uc_eff_v.is_zero) begin
        sp_hit = 1'b1; sp_kind = 3'd4; sp_sgn = p_sgn;
      end
    end

    unique case (sp_kind)
      3'd0:    sp_bits = fp32_canon_nan(req_dst_fmt_i);
      3'd1:    sp_bits = fp32_inf(sp_sgn, req_dst_fmt_i);
      3'd2:    sp_bits = fp32_zero(sp_sgn, req_dst_fmt_i);
      3'd3:    sp_bits = fp32_with_sign(s0_raw_c_c, sp_sgn, req_dst_fmt_i);
      default: sp_bits = fp32_with_sign(s0_raw_a_c, sp_sgn, req_dst_fmt_i);
    endcase

    // ---- Integer -> FP Prep (HAS_SCALAR_CVT=1 only!) ----
    int_ext_v     = 64'd0;
    s0_if_sign_c  = 1'b0;
    s0_if_abs64_c = 64'd0;
    if (HAS_SCALAR_CVT) begin
      if (req_cvt_is64_i) begin
        int_ext_v = req_int_a_i;
      end else if (req_cvt_signed_i) begin
        int_ext_v = {{32{req_int_a_i[31]}}, req_int_a_i[31:0]};
      end else begin
        int_ext_v = {32'd0, req_int_a_i[31:0]};
      end
      s0_if_sign_c  = req_cvt_signed_i && int_ext_v[63];
      s0_if_abs64_c = s0_if_sign_c ? (~int_ext_v + 64'd1) : int_ext_v;
    end

    // ---- Combine Stage-0 Bypass Result ----
    s0_bypass_c    = 1'b0;
    s0_byp_data_c  = 64'd0;
    s0_byp_flags_c = 5'd0;

    if (s0_is_fast_c) begin
      s0_bypass_c = 1'b1;
      unique case (req_op_i)
        FOP_SGNJ, FOP_SGNJN, FOP_SGNJX, FOP_ABS, FOP_NEG: begin
          s0_byp_data_c  = {32'd0, fp32_with_sign(req_a_i, s_new, req_dst_fmt_i)};
          s0_byp_flags_c = 5'd0;
        end
        FOP_MIN, FOP_MAX: begin
          s0_byp_data_c  = {32'd0, mm_bits};
          s0_byp_flags_c = {any_snan, 4'b0000};
        end
        FOP_CLASS: begin
          s0_byp_data_c  = HAS_SCALAR_CVT ? {54'd0, cls_mask} : 64'd0;
          s0_byp_flags_c = 5'd0;
        end
        FOP_MV_X: begin
          s0_byp_data_c  = HAS_SCALAR_CVT
                         ? ((req_src_fmt_i == FP_FMT_S) ? {{32{req_a_i[31]}}, req_a_i[31:0]}
                                                        : {{48{req_a_i[15]}}, req_a_i[15:0]})
                         : 64'd0;
          s0_byp_flags_c = 5'd0;
        end
        FOP_MV_F: begin
          s0_byp_data_c  = HAS_SCALAR_CVT
                         ? ((req_dst_fmt_i == FP_FMT_S) ? {32'd0, req_int_a_i[31:0]}
                                                        : {32'd0, 16'hFFFF, req_int_a_i[15:0]})
                         : 64'd0;
          s0_byp_flags_c = 5'd0;
        end
        default: begin // FEQ/FNE/FLT/FLE/FGT/FGE
          s0_byp_data_c  = {63'd0, cmp_v};
          s0_byp_flags_c = {(((req_op_i == FOP_FEQ) || (req_op_i == FOP_FNE)) ? any_snan : any_nan), 4'b0000};
        end
      endcase
    end else if (s0_is_cvt_if_c && (int_ext_v == 64'd0)) begin
      s0_bypass_c    = 1'b1;
      s0_byp_data_c  = {32'd0, fp32_zero(1'b0, req_dst_fmt_i)};
      s0_byp_flags_c = 5'd0;
    end else if (sp_hit) begin
      s0_bypass_c    = 1'b1;
      s0_byp_data_c  = {32'd0, sp_bits};
      s0_byp_flags_c = {sp_nv, 4'b0000};
    end

    s0_ma_c    = ua_v.mant;
    s0_mb_c    = ub_eff_v.mant;
    s0_mc_c    = uc_eff_v.mant;
    s0_ep_c    = ua_v.exp + ub_eff_v.exp;
    s0_ec_c    = uc_eff_v.exp;
    s0_psgn_c  = p_sgn;
    s0_csgn_c  = c_sgn;
    s0_czero_c = s0_is_mul_c || s0_is_cvt_ff_c || uc_eff_v.is_zero;
  end

  // =========================================================================
  // 3. Stage-1 Registers + 2x Hard MULTALU27X18 DSP Mantissa Multiplier
  // =========================================================================
  logic              s1_v_q, s1_byp_q, s1_cvt_fi_q, s1_cvt_if_q;
  logic [1:0]        s1_dst_fmt_q;
  logic [2:0]        s1_rm_q;
  logic [TAG_W-1:0]  s1_tag_q;
  logic [63:0]       s1_byp_data_q;
  logic [4:0]        s1_byp_flags_q;
  logic [35:0]       s1_mul_lo_q, s1_mul_hi_q;
  logic [23:0]       s1_mc_q;
  logic signed [9:0] s1_ep_q, s1_ec_q, s1_ediff0_q;
  logic              s1_psgn_q, s1_csgn_q, s1_czero_q;
  // Optional conversion registers (pruned to 0 gates when HAS_SCALAR_CVT=0!)
  fp32_unp_t         s1_ua_q;
  logic              s1_cvt_is64_q, s1_cvt_signed_q, s1_if_sign_q, s1_nan_prop_q;
  logic [63:0]       s1_if_abs64_q;

  // Two 24x12 unsigned partial products -> 2x MULTALU27X18 hard DSPs per lane!
  wire [35:0] dsp_mul_lo_c = {12'd0, s0_ma_c} * {24'd0, s0_mb_c[11:0]};
  wire [35:0] dsp_mul_hi_c = {12'd0, s0_ma_c} * {24'd0, s0_mb_c[23:12]};

  // =========================================================================
  // 4. Stage-1 Combinational: 48b Product Combine + Align + 51b Add/Sub + CVT_FI/IF
  // =========================================================================
  logic              s1_out_byp_c;
  logic [63:0]       s1_out_byp_data_c;
  logic [4:0]        s1_out_byp_flags_c;
  logic [50:0]       s1_out_sum_c;
  logic signed [9:0] s1_out_ts_c;
  logic              s1_out_st_c, s1_out_sign_c, s1_out_eff_sub_c;

`ifdef MCU_FP_LANE_USE_DSP
  // Stage-1 Prep -> Hard MULTALU27X18 DSP Shifters -> Stage-1 Finish (strictly acyclic!)
  logic [49:0]       s1_pa_top_c, s1_c_top_c;
  logic signed [9:0] s1_ts_v_c, s1_exp_s_c;
  logic              s1_eq_v_c, s1_swap_eq_c, s1_swap_ab_c;
  logic [5:0]        s1_lz64_c;
  logic [49:0]       s1_rsh50_in_c;
  logic [5:0]        s1_rsh50_sh_c;
  logic              s1_rsh50_ovf_c;
  logic [63:0]       s1_cvt_lsh_in_c;
  logic [5:0]        s1_cvt_lsh_amt_c;

  always_comb begin : comb_s1_prep
    logic [47:0]       pa48_v, pa_norm_v;
    logic signed [9:0] ep_v, d_v, abs_v, sh_s;
    logic              ptop_v, shovf_v, use_fi_rsh;
    logic [5:0]        sh_v, lsh_f;
    logic [49:0]       sml_in;

    pa48_v    = {12'd0, s1_mul_lo_q} + {s1_mul_hi_q, 12'd0};
    pa_norm_v = pa48_v[47] ? pa48_v : {pa48_v[46:0], 1'b0};

    ep_v      = s1_ep_q     + {9'd0, pa48_v[47]};
    d_v       = s1_ediff0_q + {9'd0, pa48_v[47]};
    ptop_v    = s1_czero_q || !d_v[9];
    s1_ts_v_c = ptop_v ? ep_v : s1_ec_q;
    s1_eq_v_c = !s1_czero_q && (d_v == 10'sd0);
    abs_v     = s1_czero_q ? 10'sd0 : (d_v[9] ? (-d_v) : d_v);
    shovf_v   = !s1_czero_q && (abs_v >= 10'sd50);
    sh_v      = shovf_v ? 6'd0 : abs_v[5:0];

    s1_pa_top_c  = {pa_norm_v, 2'b00};
    s1_c_top_c   = {s1_mc_q, 26'd0};
    s1_swap_eq_c = (s1_pa_top_c[49:26] < s1_mc_q);
    s1_swap_ab_c = s1_eq_v_c ? s1_swap_eq_c : !ptop_v;
    sml_in       = ptop_v ? s1_c_top_c : s1_pa_top_c;

    s1_exp_s_c     = s1_ua_q.exp;
    sh_s           = 10'sd23 - s1_exp_s_c;
    use_fi_rsh     = HAS_SCALAR_CVT && !s1_byp_q && s1_cvt_fi_q;
    s1_rsh50_in_c  = use_fi_rsh ? {1'b0, s1_ua_q.mant, 25'd0} : sml_in;
    s1_rsh50_sh_c  = use_fi_rsh ? {1'b0, sh_s[4:0]}           : sh_v;
    s1_rsh50_ovf_c = use_fi_rsh ? (sh_s >= 10'sd27)           : shovf_v;

    s1_lz64_c        = 6'd0;
    s1_cvt_lsh_in_c  = 64'd0;
    s1_cvt_lsh_amt_c = 6'd0;
    if (HAS_SCALAR_CVT) begin
      s1_lz64_c        = fp_lzc64(s1_if_abs64_q);
      lsh_f            = 6'(s1_exp_s_c - 10'sd23);
      s1_cvt_lsh_in_c  = s1_cvt_if_q ? s1_if_abs64_q : {40'd0, s1_ua_q.mant};
      s1_cvt_lsh_amt_c = s1_cvt_if_q ? s1_lz64_c     : lsh_f;
    end
  end

  logic [49:0]       s1_rsh50_c50_c;
  logic              s1_rsh50_stc_c;
  wire  [15:0]       s1_rsh50_oh16_c = 16'd1 << (~s1_rsh50_sh_c[3:0]);
  (* syn_dspstyle = "dsp" *) logic [40:0] s1_rsh50_p0_c, s1_rsh50_p1_c;

  always_comb begin : comb_s1_rsh50_coarse
    unique case (s1_rsh50_sh_c[5:4])
      2'd0:    begin s1_rsh50_c50_c = s1_rsh50_in_c;                  s1_rsh50_stc_c = 1'b0; end
      2'd1:    begin s1_rsh50_c50_c = {16'd0, s1_rsh50_in_c[49:16]};  s1_rsh50_stc_c = |s1_rsh50_in_c[15:0]; end
      2'd2:    begin s1_rsh50_c50_c = {32'd0, s1_rsh50_in_c[49:32]};  s1_rsh50_stc_c = |s1_rsh50_in_c[31:0]; end
      default: begin s1_rsh50_c50_c = {48'd0, s1_rsh50_in_c[49:48]};  s1_rsh50_stc_c = |s1_rsh50_in_c[47:0]; end
    endcase
  end
  assign s1_rsh50_p0_c = {16'd0, s1_rsh50_c50_c[24:0]}  * {25'd0, s1_rsh50_oh16_c};
  assign s1_rsh50_p1_c = {16'd0, s1_rsh50_c50_c[49:25]} * {25'd0, s1_rsh50_oh16_c};
  wire [49:0] s1_rsh50_v0_c  = {s1_rsh50_p1_c[39:15], s1_rsh50_p0_c[39:25] | s1_rsh50_p1_c[14:0], s1_rsh50_p0_c[24:15]};
  wire [50:0] s1_rsh50_res_c = s1_rsh50_ovf_c
                             ? {|s1_rsh50_in_c, 50'd0}
                             : {(s1_rsh50_stc_c | (|s1_rsh50_p0_c[14:0])), s1_rsh50_v0_c};

  logic [63:0]       s1_cvt_lsh_out_c;
  if (HAS_SCALAR_CVT) begin : g_cvt_lsh_dsp
    logic [63:0] cvt_c64_c;
    wire  [15:0] cvt_oh16_c = 16'd1 << s1_cvt_lsh_amt_c[3:0];
    (* syn_dspstyle = "dsp" *) logic [37:0] cvt_p0_c, cvt_p1_c;
    (* syn_dspstyle = "dsp" *) logic [35:0] cvt_p2_c;
    always_comb begin : comb_cvt_lsh_coarse
      unique case (s1_cvt_lsh_amt_c[5:4])
        2'd0:    cvt_c64_c = s1_cvt_lsh_in_c;
        2'd1:    cvt_c64_c = {s1_cvt_lsh_in_c[47:0], 16'd0};
        2'd2:    cvt_c64_c = {s1_cvt_lsh_in_c[31:0], 32'd0};
        default: cvt_c64_c = {s1_cvt_lsh_in_c[15:0], 48'd0};
      endcase
    end
    assign cvt_p0_c = {16'd0, cvt_c64_c[21:0]}  * {22'd0, cvt_oh16_c};
    assign cvt_p1_c = {16'd0, cvt_c64_c[43:22]} * {22'd0, cvt_oh16_c};
    assign cvt_p2_c = {16'd0, cvt_c64_c[63:44]} * {20'd0, cvt_oh16_c};
    assign s1_cvt_lsh_out_c = {26'd0, cvt_p0_c} | {4'd0, cvt_p1_c, 22'd0} | {cvt_p2_c[19:0], 44'd0};
    /* verilator lint_off UNUSEDSIGNAL */
    wire unused_cvt_dsp_w = &{1'b0, cvt_p2_c[35:20]};
    /* verilator lint_on UNUSEDSIGNAL */
  end else begin : g_no_cvt_lsh_dsp
    assign s1_cvt_lsh_out_c = 64'd0;
  end
  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_s1_dsp_w = &{1'b0, s1_rsh50_p0_c[40], s1_rsh50_p1_c[40], s1_cvt_lsh_in_c, s1_cvt_lsh_amt_c};
  /* verilator lint_on UNUSEDSIGNAL */
`endif
  always_comb begin : comb_s1_exec
`ifdef MCU_FP_LANE_USE_DSP
    logic signed [9:0] ts_v, exp_s;
    logic              eq_v, swap_eq, swap_ab, eff_sub, st_v, cin_v, sub_neg_v;
    logic [49:0]       pa_top, c_top, big_op, sml_sh, sml_eff, op_b;
    logic [50:0]       sh_res, sum_raw, sum51;
    logic [5:0]        lz64;
    logic [63:0]       cvt_lsh_out;
    logic [63:0]       q64, smax, smin, umax, res_fi, neg64, fi_raw_v;
    logic [64:0]       mag65;
    logic [2:0]        fi_sel_v;
    logic              g_f, r_f, s_f, inex_f, inc_f, nv_f, nx_f;
`else
    logic [47:0]       pa48_v, pa_norm_v;
    logic signed [9:0] ep_v, d_v, abs_v, ts_v;
    logic              ptop_v, eq_v, shovf_v, swap_eq, swap_ab, eff_sub, st_v, cin_v, sub_neg_v;
    logic [5:0]        sh_v, rsh50_sh;
    logic              rsh50_ovf, use_fi_rsh;
    logic [49:0]       pa_top, c_top, big_op, sml_in, rsh50_in, sml_sh, sml_eff, op_b;
    logic [50:0]       sh_res, sum_raw, sum51;
    // Scalar conversion temporaries (initialized cleanly to prevent latch inference)
    logic [5:0]        lz64, lsh_f, cvt_lsh_amt;
    logic [63:0]       cvt_lsh_in, cvt_lsh_out;
    logic signed [9:0] exp_s, sh_s;
    logic [63:0]       q64, smax, smin, umax, res_fi, neg64, fi_raw_v;
    logic [64:0]       mag65;
    logic [2:0]        fi_sel_v;
    logic              g_f, r_f, s_f, inex_f, inc_f, nv_f, nx_f;
`endif

`ifndef MCU_FP_LANE_USE_DSP
    lz64   = 6'd0;  lsh_f  = 6'd0;  cvt_lsh_amt = 6'd0;
    cvt_lsh_in = 64'd0; cvt_lsh_out = 64'd0;
    exp_s  = 10'sd0; sh_s  = 10'sd0;
`endif
    q64    = 64'd0; smax   = 64'd0;  smin   = 64'd0;
    umax   = 64'd0; res_fi = 64'd0; neg64  = 64'd0;  fi_raw_v = 64'd0; mag65 = 65'd0;
    fi_sel_v = 3'd0;
    g_f    = 1'b0;  r_f    = 1'b0;  s_f    = 1'b0;   inex_f = 1'b0;
    inc_f  = 1'b0;  nv_f   = 1'b0;  nx_f   = 1'b0;

`ifdef MCU_FP_LANE_USE_DSP
    pa_top      = s1_pa_top_c;
    c_top       = s1_c_top_c;
    ts_v        = s1_ts_v_c;
    eq_v        = s1_eq_v_c;
    swap_eq     = s1_swap_eq_c;
    swap_ab     = s1_swap_ab_c;
    exp_s       = s1_exp_s_c;
    sh_res      = s1_rsh50_res_c;
    lz64        = s1_lz64_c;
    cvt_lsh_out = s1_cvt_lsh_out_c;
`else
    pa48_v    = {12'd0, s1_mul_lo_q} + {s1_mul_hi_q, 12'd0};
    pa_norm_v = pa48_v[47] ? pa48_v : {pa48_v[46:0], 1'b0};

    // Compact single exponent-alignment path (cleanly meets 12.5 MHz STA, saves ~400 LUTs across 2 lanes!)
    ep_v      = s1_ep_q     + {9'd0, pa48_v[47]};
    d_v       = s1_ediff0_q + {9'd0, pa48_v[47]};
    ptop_v    = s1_czero_q || !d_v[9];
    ts_v      = ptop_v ? ep_v : s1_ec_q;
    eq_v      = !s1_czero_q && (d_v == 10'sd0);
    abs_v     = s1_czero_q ? 10'sd0 : (d_v[9] ? (-d_v) : d_v);
    shovf_v   = !s1_czero_q && (abs_v >= 10'sd50);
    sh_v      = shovf_v ? 6'd0 : abs_v[5:0];

    pa_top    = {pa_norm_v, 2'b00};
    c_top     = {s1_mc_q, 26'd0};
    swap_eq   = (pa_top[49:26] < s1_mc_q);
    swap_ab   = eq_v ? swap_eq : !ptop_v;
    sml_in    = ptop_v ? c_top : pa_top;

    // Share single 50-bit sticky right shifter between FMA alignment and FOP_CVT_FI (HAS_SCALAR_CVT=1)!
    exp_s      = s1_ua_q.exp;
    sh_s       = 10'sd23 - exp_s;
    use_fi_rsh = HAS_SCALAR_CVT && !s1_byp_q && s1_cvt_fi_q;
    rsh50_in   = use_fi_rsh ? {1'b0, s1_ua_q.mant, 25'd0} : sml_in;
    rsh50_sh   = use_fi_rsh ? {1'b0, sh_s[4:0]}           : sh_v;
    rsh50_ovf  = use_fi_rsh ? (sh_s >= 10'sd27)           : shovf_v;
    sh_res     = fp32_rshift50_sticky(rsh50_in, rsh50_sh, rsh50_ovf);
`endif

    st_v      = eq_v ? 1'b0 : sh_res[50];
    sml_sh    = sh_res[49:0];
    big_op    = swap_ab ? c_top : pa_top;
    sml_eff   = eq_v ? (swap_eq ? pa_top : c_top) : sml_sh;
    eff_sub   = !s1_czero_q && (s1_psgn_q ^ s1_csgn_q);
    op_b      = eff_sub ? (~sml_eff) : sml_eff;
    cin_v     = eff_sub & (~st_v);
    sum_raw   = {1'b0, big_op} + {1'b0, op_b} + {50'd0, cin_v};
    sub_neg_v = eff_sub && !sum_raw[50];
    sum51     = !eff_sub  ? sum_raw
              : sub_neg_v ? {1'b0, (~sum_raw[49:0]) + {49'd0, ~st_v}}
                          : {1'b0, sum_raw[49:0]};

    s1_out_byp_c       = s1_byp_q;
    s1_out_byp_data_c  = s1_byp_data_q;
    s1_out_byp_flags_c = s1_byp_flags_q;
    s1_out_sum_c       = sum51;
    s1_out_ts_c        = ts_v;
    s1_out_st_c        = st_v;
    s1_out_sign_c      = (swap_ab ? s1_csgn_q : s1_psgn_q) ^ sub_neg_v;
    s1_out_eff_sub_c   = eff_sub;
`ifndef MCU_FP_LANE_USE_DSP

    // Optional Scalar Conversions (`HAS_SCALAR_CVT=1`, Lane 0 only; single shared 64b left shifter!)
    if (HAS_SCALAR_CVT) begin
      lz64        = fp_lzc64(s1_if_abs64_q);
      lsh_f       = 6'(exp_s - 10'sd23);
      cvt_lsh_in  = s1_cvt_if_q ? s1_if_abs64_q : {40'd0, s1_ua_q.mant};
      cvt_lsh_amt = s1_cvt_if_q ? lz64          : lsh_f;
      cvt_lsh_out = cvt_lsh_in << cvt_lsh_amt;
    end
`endif

    if (HAS_SCALAR_CVT && !s1_byp_q && s1_cvt_if_q) begin
      // Int64/32 -> FP: normalize 64b magnitude and feed shared Stage-2 rounder!
      s1_out_sum_c     = {1'b0, cvt_lsh_out[63:14]};
      s1_out_ts_c      = 10'sd63 - $signed({4'd0, lz64});
      s1_out_st_c      = |cvt_lsh_out[13:0];
      s1_out_sign_c    = s1_if_sign_q;
      s1_out_eff_sub_c = 1'b0;
    end else if (HAS_SCALAR_CVT && !s1_byp_q && s1_cvt_fi_q) begin
      // FP -> Int32/64 (exact canonical `mosaic_fpu.sv` `fp_fi_shared_u` + RV64F W/WU sext!)
      smax  = s1_cvt_is64_q ? 64'h7FFF_FFFF_FFFF_FFFF : 64'h0000_0000_7FFF_FFFF;
      smin  = s1_cvt_is64_q ? 64'h8000_0000_0000_0000 : 64'hFFFF_FFFF_8000_0000;
      umax  = 64'hFFFF_FFFF_FFFF_FFFF;

      if (exp_s >= 10'sd23) begin
        q64 = cvt_lsh_out;
        g_f = 1'b0; r_f = 1'b0; s_f = 1'b0;
      end else begin
        q64 = {40'd0, sh_res[48:25]};
        g_f = sh_res[24];
        r_f = sh_res[23];
        s_f = sh_res[50] | (|sh_res[22:0]);
      end

      inex_f = g_f | r_f | s_f;
      unique case (s1_rm_q)
        FP_RM_RNE: inc_f = g_f & (r_f | s_f | q64[0]);
        FP_RM_RTZ: inc_f = 1'b0;
        FP_RM_RDN: inc_f = s1_ua_q.sign & inex_f;
        FP_RM_RUP: inc_f = (~s1_ua_q.sign) & inex_f;
        FP_RM_RMM: inc_f = g_f;
        default:   inc_f = g_f & (r_f | s_f | q64[0]);
      endcase
      mag65  = {1'b0, q64} + {64'd0, inc_f};
      // Compact single-select FP->Int32/64 saturation/sign-extension (flattens 6-level 64b mux tree!)
      fi_sel_v = 3'd0; // 0:zero, 1:smax, 2:smin, 3:umax, 4:mag65, 5:neg64
      neg64    = (~q64) + {63'd0, ~inc_f};
      nv_f     = 1'b0;
      nx_f     = 1'b0;

      if (s1_ua_q.is_nan) begin
        nv_f     = 1'b1;
        fi_sel_v = s1_nan_prop_q ? 3'd0 : (s1_cvt_signed_q ? 3'd1 : 3'd3);
      end else if (s1_ua_q.is_inf || (exp_s >= 10'sd64)) begin
        nv_f     = 1'b1;
        fi_sel_v = s1_cvt_signed_q ? (s1_ua_q.sign ? 3'd2 : 3'd1) : (s1_ua_q.sign ? 3'd0 : 3'd3);
      end else if (s1_ua_q.is_zero) begin
        fi_sel_v = 3'd0;
      end else if (!s1_cvt_signed_q) begin
        if (s1_ua_q.sign) begin
          if (|mag65) nv_f = 1'b1; else nx_f = inex_f;
          fi_sel_v = 3'd0;
        end else if (s1_cvt_is64_q ? mag65[64] : (|mag65[64:32])) begin
          nv_f     = 1'b1;
          fi_sel_v = 3'd3;
        end else begin
          nx_f     = inex_f;
          fi_sel_v = 3'd4;
        end
      end else if (s1_ua_q.sign) begin
        if (s1_cvt_is64_q ? (mag65[64] || (mag65[63] && (|mag65[62:0])))
                          : ((|mag65[64:32]) || (mag65[31] && (|mag65[30:0])))) begin
          nv_f     = 1'b1;
          fi_sel_v = 3'd2;
        end else begin
          nx_f     = inex_f;
          fi_sel_v = 3'd5;
        end
      end else begin
        if (s1_cvt_is64_q ? (|mag65[64:63]) : (|mag65[64:31])) begin
          nv_f     = 1'b1;
          fi_sel_v = 3'd1;
        end else begin
          nx_f     = inex_f;
          fi_sel_v = 3'd4;
        end
      end

      unique case (fi_sel_v)
        3'd0:    fi_raw_v = 64'd0;
        3'd1:    fi_raw_v = smax;
        3'd2:    fi_raw_v = smin;
        3'd3:    fi_raw_v = umax;
        3'd4:    fi_raw_v = mag65[63:0];
        default: fi_raw_v = neg64;
      endcase
      res_fi = (s1_cvt_is64_q || (fi_sel_v == 3'd3)) ? fi_raw_v : {{32{fi_raw_v[31]}}, fi_raw_v[31:0]};

      s1_out_byp_c       = 1'b1;
      s1_out_byp_data_c  = res_fi;
      s1_out_byp_flags_c = {nv_f, 3'b000, nx_f};
    end
  end

  // =========================================================================
  // 5. Stage-2 Registers + Stage-2 Combinational (LZC + Norm + Denorm + Pack)
  // =========================================================================
  logic              s2_v_q, s2_byp_q;
  logic [1:0]        s2_dst_fmt_q;
  logic [2:0]        s2_rm_q;
  logic [TAG_W-1:0]  s2_tag_q;
  logic [63:0]       s2_byp_data_q;
  logic [4:0]        s2_byp_flags_q;
  logic [50:0]       s2_sum_q;
  logic signed [9:0] s2_ts_q;
  logic              s2_st_q, s2_sign_q, s2_eff_sub_q;

  logic [63:0]       s2_fin_data_c;
  logic [4:0]        s2_fin_flags_c;

`ifdef MCU_FP_LANE_USE_DSP
  // Stage-2 Prep -> Hard MULTALU27X18 DSP Shifters -> Stage-2 Pack (strictly acyclic!)
  logic [41:0]       s2_w0_c;
  logic [3:0]        s2_lzc_lo_c;
  logic [4:0]        s2_r27_sh_c;
  logic              s2_r27_ovf_c;
  logic signed [9:0] s2_d_emin_c;
  logic              s2_exact_zero_c, s2_is_tiny_c, s2_vsh_lo_st_c;

  always_comb begin : comb_s2_prep
    logic [3:0]        nz16;
    logic [15:0]       c16_v;
    logic [1:0]        lzc_hi;
    logic [50:0]       v_sh;
    /* verilator lint_off UNUSEDSIGNAL */
    logic signed [9:0] exp_fin_s, emin_s, norm_sh_s, sh_tiny_s, sh_use_s;
    /* verilator lint_on UNUSEDSIGNAL */

    nz16[3] = |s2_sum_q[50:35];
    nz16[2] = |s2_sum_q[34:19];
    nz16[1] = |s2_sum_q[18:3];
    nz16[0] = |s2_sum_q[2:0];

    if (nz16[3])      begin lzc_hi = 2'd0; c16_v = s2_sum_q[50:35];        v_sh = s2_sum_q;                end
    else if (nz16[2]) begin lzc_hi = 2'd1; c16_v = s2_sum_q[34:19];        v_sh = {s2_sum_q[34:0], 16'd0}; end
    else if (nz16[1]) begin lzc_hi = 2'd2; c16_v = s2_sum_q[18:3];         v_sh = {s2_sum_q[18:0], 32'd0}; end
    else              begin lzc_hi = 2'd3; c16_v = {s2_sum_q[2:0], 13'd0}; v_sh = {s2_sum_q[2:0],  48'd0}; end

    s2_lzc_lo_c    = fp_lzc16(c16_v);
    s2_w0_c        = v_sh[50:9];
    s2_vsh_lo_st_c = |v_sh[8:0];

    unique case (s2_dst_fmt_q)
      FP_FMT_H:    begin emin_s = -10'sd14;  norm_sh_s = 10'sd14; end
      FP_FMT_BF16: begin emin_s = -10'sd126; norm_sh_s = 10'sd17; end
      default:     begin emin_s = -10'sd126; norm_sh_s = 10'sd1;  end
    endcase

    exp_fin_s       = (s2_ts_q + 10'sd1) - $signed({4'd0, lzc_hi, s2_lzc_lo_c});
    s2_d_emin_c     = exp_fin_s - emin_s;
    s2_exact_zero_c = !(|nz16) && !s2_st_q;
    s2_is_tiny_c    = s2_d_emin_c[9];
    sh_tiny_s       = (emin_s - exp_fin_s) + norm_sh_s;
    sh_use_s        = s2_is_tiny_c ? sh_tiny_s : norm_sh_s;
    s2_r27_sh_c     = sh_use_s[4:0];
    s2_r27_ovf_c    = s2_is_tiny_c && (sh_tiny_s >= 10'sd27);
  end

  wire  [15:0] s2_norm_oh16_c = 16'd1 << s2_lzc_lo_c;
  (* syn_dspstyle = "dsp" *) logic [36:0] s2_norm_q0_c, s2_norm_q1_c;
  assign s2_norm_q0_c = {16'd0, s2_w0_c[20:0]}  * {21'd0, s2_norm_oh16_c};
  assign s2_norm_q1_c = {16'd0, s2_w0_c[41:21]} * {21'd0, s2_norm_oh16_c};
  wire  [41:0] s2_norm_sh_c = {s2_norm_q1_c[20:0] | {6'd0, s2_norm_q0_c[35:21]}, s2_norm_q0_c[20:0]};
  wire  [26:0] s2_w1_dsp_c  = s2_norm_sh_c[41:15];
  wire         s2_st_fine_c = |s2_norm_sh_c[14:0];

  wire  [26:0] s2_r27_c27_c  = s2_r27_sh_c[4] ? {16'd0, s2_w1_dsp_c[26:16]} : s2_w1_dsp_c;
  wire         s2_r27_stc_c  = s2_r27_sh_c[4] & (|s2_w1_dsp_c[15:0]);
  wire  [15:0] s2_r27_oh16_c = 16'd1 << (~s2_r27_sh_c[3:0]);
  (* syn_dspstyle = "dsp" *) logic [41:0] s2_r27_p_c;
  assign s2_r27_p_c = {16'd0, s2_r27_c27_c[25:0]} * {26'd0, s2_r27_oh16_c};
  wire  [26:0] s2_r27_v_c   = {1'b0, s2_r27_p_c[40:15]} | (s2_r27_c27_c[26] ? {s2_r27_oh16_c, 11'd0} : 27'd0);
  wire  [27:0] s2_r27_res_c = s2_r27_ovf_c
                            ? {|s2_w1_dsp_c, 27'd0}
                            : {(s2_r27_stc_c | (|s2_r27_p_c[14:0])), s2_r27_v_c};
  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_s2_dsp_w = &{1'b0, s2_norm_q0_c[36], s2_norm_q1_c[36:21], s2_r27_p_c[41]};
  /* verilator lint_on UNUSEDSIGNAL */

  always_comb begin : comb_s2_norm_pack
    /* verilator lint_off UNUSEDSIGNAL */
    logic [27:0] sh_raw;
    /* verilator lint_on UNUSEDSIGNAL */
    logic        norm_st, z_sgn;
    fp32_res_t   rnd_v;

    norm_st = s2_st_q | s2_vsh_lo_st_c | s2_st_fine_c;
    sh_raw  = s2_r27_res_c;
    rnd_v   = fp32_round_pack_p2(s2_sign_q, s2_d_emin_c, s2_is_tiny_c,
                                 sh_raw[25:2], sh_raw[1], sh_raw[0],
                                 (norm_st | sh_raw[27]), s2_dst_fmt_q, s2_rm_q);
    z_sgn   = s2_eff_sub_q ? (s2_rm_q == FP_RM_RDN) : s2_sign_q;

    if (s2_byp_q) begin
      s2_fin_data_c  = s2_byp_data_q;
      s2_fin_flags_c = s2_byp_flags_q;
    end else if (s2_exact_zero_c) begin
      s2_fin_data_c  = {32'd0, fp32_zero(z_sgn, s2_dst_fmt_q)};
      s2_fin_flags_c = 5'd0;
    end else begin
      s2_fin_data_c  = {32'd0, rnd_v.bits};
      s2_fin_flags_c = rnd_v.flags;
    end
  end
`else
  always_comb begin : comb_s2_norm_pack
    /* verilator lint_off UNUSEDSIGNAL */
    logic signed [9:0] sh_use_s;
    logic [27:0]       sh_raw;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [3:0]        nz16, lzc_lo;
    logic [15:0]       c16_v;
    logic [1:0]        lzc_hi;
    logic [50:0]       v_sh;
    logic [41:0]       w0;
    logic [33:0]       w8;
    logic [29:0]       w4;
    logic [27:0]       w2;
    logic [26:0]       w1;
    logic              st_fine;
    logic signed [9:0] exp_fin_s, emin_s, norm_sh_s, d_emin_s, sh_tiny_s;
    logic              exact_zero, is_tiny, sh_ovf, norm_st, z_sgn;
    fp32_res_t         rnd_v;

    nz16[3] = |s2_sum_q[50:35];
    nz16[2] = |s2_sum_q[34:19];
    nz16[1] = |s2_sum_q[18:3];
    nz16[0] = |s2_sum_q[2:0];

    // Single shared `fp_lzc16` (saves 6x LZC16 trees across 2 lanes!) + 4-stage incremental sticky
    if (nz16[3])      begin lzc_hi = 2'd0; c16_v = s2_sum_q[50:35];        v_sh = s2_sum_q;                end
    else if (nz16[2]) begin lzc_hi = 2'd1; c16_v = s2_sum_q[34:19];        v_sh = {s2_sum_q[34:0], 16'd0}; end
    else if (nz16[1]) begin lzc_hi = 2'd2; c16_v = s2_sum_q[18:3];         v_sh = {s2_sum_q[18:0], 32'd0}; end
    else              begin lzc_hi = 2'd3; c16_v = {s2_sum_q[2:0], 13'd0}; v_sh = {s2_sum_q[2:0],  48'd0}; end

    lzc_lo  = fp_lzc16(c16_v);
    w0      = v_sh[50:9];
    w8      = lzc_lo[3] ? w0[33:0] : w0[41:8];
    w4      = lzc_lo[2] ? w8[29:0] : w8[33:4];
    w2      = lzc_lo[1] ? w4[27:0] : w4[29:2];
    w1      = lzc_lo[0] ? w2[26:0] : w2[27:1];
    st_fine = (!lzc_lo[3] & (|w0[7:0])) | (!lzc_lo[2] & (|w8[3:0])) |
              (!lzc_lo[1] & (|w4[1:0])) | (!lzc_lo[0] & w2[0]);

    unique case (s2_dst_fmt_q)
      FP_FMT_H:    begin emin_s = -10'sd14;  norm_sh_s = 10'sd14; end
      FP_FMT_BF16: begin emin_s = -10'sd126; norm_sh_s = 10'sd17; end
      default:     begin emin_s = -10'sd126; norm_sh_s = 10'sd1;  end
    endcase

    exp_fin_s  = (s2_ts_q + 10'sd1) - $signed({4'd0, lzc_hi, lzc_lo});
    d_emin_s   = exp_fin_s - emin_s;
    exact_zero = !(|nz16) && !s2_st_q;
    is_tiny    = d_emin_s[9];
    sh_tiny_s  = (emin_s - exp_fin_s) + norm_sh_s;
    sh_use_s   = is_tiny ? sh_tiny_s : norm_sh_s;
    sh_ovf     = is_tiny && (sh_tiny_s >= 10'sd27);
    norm_st    = s2_st_q | (|v_sh[8:0]) | st_fine;

    sh_raw = fp32_rshift27_sticky(w1, sh_use_s[4:0], sh_ovf);
    rnd_v  = fp32_round_pack_p2(s2_sign_q, d_emin_s, is_tiny,
                                sh_raw[25:2], sh_raw[1], sh_raw[0],
                                (norm_st | sh_raw[27]), s2_dst_fmt_q, s2_rm_q);
    z_sgn  = s2_eff_sub_q ? (s2_rm_q == FP_RM_RDN) : s2_sign_q;

    if (s2_byp_q) begin
      s2_fin_data_c  = s2_byp_data_q;
      s2_fin_flags_c = s2_byp_flags_q;
    end else if (exact_zero) begin
      s2_fin_data_c  = {32'd0, fp32_zero(z_sgn, s2_dst_fmt_q)};
      s2_fin_flags_c = 5'd0;
    end else begin
      s2_fin_data_c  = {32'd0, rnd_v.bits};
      s2_fin_flags_c = rnd_v.flags;
    end
  end
`endif

  // =========================================================================
  // 6. Stage-3 Output Registers (Clean Pure-FF Output)
  // =========================================================================
  logic             s3_v_q;
  logic [63:0]      s3_data_q;
  logic [4:0]       s3_flags_q;
  logic [TAG_W-1:0] s3_tag_q;

  // Reset-Free Pipeline Data Registers (gated strictly by resettable s1_v_q / s2_v_q / s3_v_q;
  // absorbs s1_mul_lo_q / s1_mul_hi_q into hard MULTALU27X18 OREG & prunes upper 32b when !HAS_SCALAR_CVT!)
  always_ff @(posedge clk_i) begin : ff_fp_lane_data
    // Stage 0 -> Stage 1
    if (req_valid_i) begin
      s1_byp_q        <= s0_bypass_c;
      s1_cvt_fi_q     <= s0_is_cvt_fi_c;
      s1_cvt_if_q     <= s0_is_cvt_if_c;
      s1_dst_fmt_q    <= req_dst_fmt_i;
      s1_rm_q         <= req_rm_i;
      s1_tag_q        <= req_tag_i;
      s1_byp_data_q   <= HAS_SCALAR_CVT ? s0_byp_data_c : {32'd0, s0_byp_data_c[31:0]};
      s1_byp_flags_q  <= s0_byp_flags_c;
      s1_mul_lo_q     <= dsp_mul_lo_c;
      s1_mul_hi_q     <= dsp_mul_hi_c;
      s1_mc_q         <= s0_mc_c;
      s1_ep_q         <= s0_ep_c;
      s1_ec_q         <= s0_ec_c;
      s1_ediff0_q     <= s0_ep_c - s0_ec_c;
      s1_psgn_q       <= s0_psgn_c;
      s1_csgn_q       <= s0_csgn_c;
      s1_czero_q      <= s0_czero_c;
      if (HAS_SCALAR_CVT) begin
        s1_ua_q         <= s0_ua_c;
        s1_cvt_is64_q   <= req_cvt_is64_i;
        s1_cvt_signed_q <= req_cvt_signed_i;
        s1_nan_prop_q   <= req_nan_prop_i;
        s1_if_sign_q    <= s0_if_sign_c;
        s1_if_abs64_q   <= s0_if_abs64_c;
      end
    end

    // Stage 1 -> Stage 2
    if (s1_v_q && !s1_squash_i) begin
      s2_byp_q       <= s1_out_byp_c;
      s2_dst_fmt_q   <= s1_dst_fmt_q;
      s2_rm_q        <= s1_rm_q;
      s2_tag_q       <= s1_tag_q;
      s2_byp_data_q  <= HAS_SCALAR_CVT ? s1_out_byp_data_c : {32'd0, s1_out_byp_data_c[31:0]};
      s2_byp_flags_q <= s1_out_byp_flags_c;
      s2_sum_q       <= s1_out_sum_c;
      s2_ts_q        <= s1_out_ts_c;
      s2_st_q        <= s1_out_st_c;
      s2_sign_q      <= s1_out_sign_c;
      s2_eff_sub_q   <= s1_out_eff_sub_c;
    end

    // Stage 2 -> Stage 3
    if (s2_v_q) begin
      s3_data_q  <= HAS_SCALAR_CVT ? s2_fin_data_c : {32'd0, s2_fin_data_c[31:0]};
      s3_flags_q <= s2_fin_flags_c;
      s3_tag_q   <= s2_tag_q;
    end
  end

  always_ff @(posedge clk_i) begin : ff_fp_lane_valid
    if (rst_i) begin
      s1_v_q <= 1'b0;
      s2_v_q <= 1'b0;
      s3_v_q <= 1'b0;
    end else begin
      s1_v_q <= req_valid_i;
      s2_v_q <= s1_v_q && !s1_squash_i;
      s3_v_q <= s2_v_q;
    end
  end

  assign rsp_valid_o  = s3_v_q;
  assign rsp_data_o   = s3_data_q;
  assign rsp_fflags_o = s3_flags_q;
  assign rsp_tag_o    = s3_tag_q;
  assign busy_o       = s1_v_q || s2_v_q || s3_v_q;

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_fplane_ok_w = &{1'b0, s0_ub_c, s0_uc_c, s1_ua_q, s1_cvt_is64_q, s1_cvt_signed_q,
                              s1_if_sign_q, s1_if_abs64_q, s1_cvt_fi_q, s1_cvt_if_q};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : mcu_fp_lane

`default_nettype wire
`ifdef MCU_FP_LANE_USE_DSP
`undef MCU_FP_LANE_USE_DSP
`endif
`endif // MCU_FP_LANE_SV_
