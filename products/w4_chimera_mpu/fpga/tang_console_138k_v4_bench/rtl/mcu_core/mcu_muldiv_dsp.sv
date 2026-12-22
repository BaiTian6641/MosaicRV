// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_muldiv_dsp.sv -- 12-Tile Karatsuba 2-Cycle 64x64 Multiplier + Divider
// ============================================================================
// Pin-compatible with `mosaic_muldiv`. Uses 1-level Karatsuba (`3 x 32b`-class
// products decomposed into `12` `16x16`/`17x17`/`18x18` DSP/LUT tiles instead
// of `16`, saving 25% multiplier area/DSPs with identical 2-cycle latency and
// 1.00 MUL/cyc NPIPE throughput!) while delegating `DIV/DIVU/REM/REMU/DIVW/
// DIVUW/REMW/REMUW` to unmodified canonical `mosaic_muldiv #(.PIPE_MUL_EN(1'b0))`.
// ============================================================================

`default_nettype none

module mcu_muldiv_dsp #(
    parameter bit PIPE_MUL_EN   = 1'b1,
    parameter bit FAST_MUL_2CYC = 1'b1
) (
    input  logic                clk_i,
    input  logic                rst_i,

    input  logic                req_valid_i,
    output logic                req_ready_o,
    input  mosaic_pkg::md_op_e  req_op_i,
    input  logic                req_w_i,
    input  logic [63:0]         req_a_i,
    input  logic [63:0]         req_b_i,
    input  logic                flush_i = 1'b0,

    output logic                res_valid_o,
    input  logic                res_ready_i,
    output logic [63:0]         res_data_o,

    // Zero-Stall 2-Stage Pipelined NPIPE Fast-MUL Port (EX -> MEM, 1.00 MUL/cyc!)
    input  logic                np_mul_fire_i,
    output logic [63:0]         np_mul_res_o
);

  logic is_mul_req_c;
  assign is_mul_req_c = PIPE_MUL_EN && !req_op_i[2];

  // Canonical iterative divider (`PIPE_MUL_EN=0`, ~1,450 LUTs, 0 `$div`/`$mod`)
  logic        div_req_r_w, div_res_v_w;
  logic [63:0] div_res_data_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [3:0]  div_rob_i_w;
  logic [1:0]  div_rob_g_w;
  logic [2:0]  div_uop_i_w;
  logic        div_busy_w;
  logic [7:0]  div_iter_w;
  logic [31:0] div_c0_w, div_c1_w, div_c2_w, div_c3_w;
  /* verilator lint_on UNUSEDSIGNAL */

  // Local 1-cycle DIV request pipeline register
  logic               div_req_q;
  mosaic_pkg::md_op_e div_op_q;
  logic               div_w_q;
  logic [63:0]        div_a_q;
  logic [63:0]        div_b_q;

  always_ff @(posedge clk_i) begin : ff_div_req_pipe
    if (rst_i || flush_i) begin
      div_req_q <= 1'b0;
      div_op_q  <= mosaic_pkg::MD_MUL;
      div_w_q   <= 1'b0;
      div_a_q   <= 64'd0;
      div_b_q   <= 64'd0;
    end else begin
      if (div_req_q && div_req_r_w) begin
        div_req_q <= 1'b0;
      end
      if (req_valid_i && !is_mul_req_c && req_ready_o) begin
        div_req_q <= 1'b1;
        div_op_q  <= req_op_i;
        div_w_q   <= req_w_i;
        div_a_q   <= req_a_i;
        div_b_q   <= req_b_i;
      end
    end
  end

  mosaic_muldiv #(.PIPE_MUL_EN(1'b0)) u_div (
      .clk_i            (clk_i),
      .rst_i            (rst_i),
      .req_valid_i      (div_req_q),
      .req_ready_o      (div_req_r_w),
      .req_op_i         (div_op_q),
      .req_w_i          (div_w_q),
      .req_a_i          (div_a_q),
      .req_b_i          (div_b_q),
      .req_rob_index_i  (4'd0),
      .req_rob_gen_i    (2'd0),
      .req_uop_index_i  (3'd0),
      .flush_i          (flush_i),
      .res_valid_o      (div_res_v_w),
      .res_ready_i      (res_ready_i),
      .res_data_o       (div_res_data_w),
      .res_rob_index_o  (div_rob_i_w),
      .res_rob_gen_o    (div_rob_g_w),
      .res_uop_index_o  (div_uop_i_w),
      .o_busy           (div_busy_w),
      .o_iter           (div_iter_w),
      .o_accepted_ctr   (div_c0_w),
      .o_completed_ctr  (div_c1_w),
      .o_cancelled_ctr  (div_c2_w),
      .o_killed_res_ctr (div_c3_w),
      .fast_mul_en_i    (1'b0),
      .pipe_kill_i      (3'b000)
  );

  // =========================================================================
  // 12-Tile 1-Level Karatsuba Signed/Unsigned 64x64 -> 128b Multiplier
  //   A = a_hi * 2^32 + a_lo, B = b_hi * 2^32 + b_lo
  //   P0 = a_lo * b_lo (32u x 32u), P2 = a_hi * b_hi (33s x 33s),
  //   P1 = (a_hi + a_lo) * (b_hi + b_lo) (34s x 34s)
  //   P  = P0 + ((P1 - P2 - P0) << 32) + (P2 << 64)
  // =========================================================================
  logic        m1_v_q, m2_v_q, m3_v_q;
  logic [1:0]  m1_op_q, m2_op_q, np_m1_op_q;
  logic        m1_w_q,  m2_w_q,  np_m1_w_q;
  logic [63:0] m3_res_q;

  logic [31:0]        p0_00_q, p0_01_q, p0_10_q, p0_11_q;
  logic [31:0]        p2_00_q;
  logic signed [33:0] p2_01_q, p2_10_q, p2_11_q;
  logic [31:0]        p1_00_q;
  logic signed [34:0] p1_01_q, p1_10_q;
  logic signed [35:0] p1_11_q;
  logic [127:0]       prod2_q;

  wire a_sgn_c = (req_op_i == mosaic_pkg::MD_MULH) || (req_op_i == mosaic_pkg::MD_MULHSU);
  wire b_sgn_c = (req_op_i == mosaic_pkg::MD_MULH);

  wire [15:0]        al0_c = req_a_i[15:0];
  wire [15:0]        al1_c = req_a_i[31:16];
  wire [15:0]        bl0_c = req_b_i[15:0];
  wire [15:0]        bl1_c = req_b_i[31:16];
  wire [15:0]        ah0_c = req_a_i[47:32];
  wire [15:0]        bh0_c = req_b_i[47:32];
  wire signed [16:0] ah1_c = $signed({a_sgn_c & req_a_i[63], req_a_i[63:48]});
  wire signed [16:0] bh1_c = $signed({b_sgn_c & req_b_i[63], req_b_i[63:48]});

  wire signed [32:0] a_hi_c = $signed({a_sgn_c & req_a_i[63], req_a_i[63:32]});
  wire signed [32:0] b_hi_c = $signed({b_sgn_c & req_b_i[63], req_b_i[63:32]});
  wire signed [33:0] sa_c   = $signed({a_hi_c[32], a_hi_c}) + $signed({2'b00, req_a_i[31:0]});
  wire signed [33:0] sb_c   = $signed({b_hi_c[32], b_hi_c}) + $signed({2'b00, req_b_i[31:0]});
  wire [15:0]        sa0_c  = sa_c[15:0];
  wire [15:0]        sb0_c  = sb_c[15:0];
  wire signed [17:0] sa1_c  = $signed(sa_c[33:16]);
  wire signed [17:0] sb1_c  = $signed(sb_c[33:16]);

  // Stage-1 exact Karatsuba recombination (100% combinational, 0 extra pipeline latency!)
  wire [32:0]        p0_mid_c    = {1'b0, p0_01_q} + {1'b0, p0_10_q};
  wire [63:0]        p0_64_c     = {p0_11_q, p0_00_q} + {15'd0, p0_mid_c, 16'd0};

  wire signed [34:0] p2_mid_c    = $signed({p2_01_q[33], p2_01_q}) + $signed({p2_10_q[33], p2_10_q});
  wire signed [65:0] p2_66_c     = $signed({p2_11_q, p2_00_q}) + $signed({{15{p2_mid_c[34]}}, p2_mid_c, 16'd0});

  wire signed [35:0] p1_mid_c    = $signed({p1_01_q[34], p1_01_q}) + $signed({p1_10_q[34], p1_10_q});
  wire signed [67:0] p1_68_c     = $signed({p1_11_q, p1_00_q}) + $signed({{16{p1_mid_c[35]}}, p1_mid_c, 16'd0});

  wire signed [67:0] mid_s_c     = p1_68_c - $signed({{2{p2_66_c[65]}}, p2_66_c}) - $signed({4'd0, p0_64_c});
  wire [95:0]        prod_hi96_c = {p2_66_c[63:0], p0_64_c[63:32]} + {{28{mid_s_c[67]}}, mid_s_c};
  wire [127:0]       prod128_c   = {prod_hi96_c, p0_64_c[31:0]};

  wire [127:0] sum_prod_c = FAST_MUL_2CYC ? prod128_c : prod2_q;
  wire         sum_w_c    = FAST_MUL_2CYC ? m1_w_q    : m2_w_q;
  wire [1:0]   sum_op_c   = FAST_MUL_2CYC ? m1_op_q   : m2_op_q;

  wire [63:0] m_sel_c = sum_w_c            ? {{32{sum_prod_c[31]}}, sum_prod_c[31:0]}
                      : (sum_op_c == 2'd0) ? sum_prod_c[63:0]
                                           : sum_prod_c[127:64];

  assign np_mul_res_o = np_m1_w_q            ? {{32{prod128_c[31]}}, prod128_c[31:0]}
                      : (np_m1_op_q == 2'd0) ? prod128_c[63:0]
                                             : prod128_c[127:64];

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_mul_bits_w = &{1'b0, m2_v_q, m2_op_q, m2_w_q, prod2_q};
  /* verilator lint_on UNUSEDSIGNAL */

  logic mul_busy_c;
  assign mul_busy_c = m1_v_q || m2_v_q || m3_v_q;

  // Reset-free 12-tile partial-product register bank (strictly write-before-read!)
  always_ff @(posedge clk_i) begin : ff_karat12_pp
    if (np_mul_fire_i || (req_valid_i && is_mul_req_c && req_ready_o)) begin
      p0_00_q <= al0_c * bl0_c;
      p0_01_q <= al0_c * bl1_c;
      p0_10_q <= al1_c * bl0_c;
      p0_11_q <= al1_c * bl1_c;

      p2_00_q <= ah0_c * bh0_c;
      p2_01_q <= $signed({1'b0, ah0_c}) * bh1_c;
      p2_10_q <= ah1_c * $signed({1'b0, bh0_c});
      p2_11_q <= ah1_c * bh1_c;

      p1_00_q <= sa0_c * sb0_c;
      p1_01_q <= $signed({1'b0, sa0_c}) * sb1_c;
      p1_10_q <= sa1_c * $signed({1'b0, sb0_c});
      p1_11_q <= sa1_c * sb1_c;
    end
  end

  always_ff @(posedge clk_i) begin : ff_dsp_mul_data
    if (FAST_MUL_2CYC) begin
      if (m1_v_q && !res_ready_i) begin
        m3_res_q <= m_sel_c;
      end
    end else begin
      if (m2_v_q) begin
        m3_res_q <= m_sel_c;
      end
      if (m1_v_q) begin
        prod2_q <= prod128_c;
      end
    end
  end

  always_ff @(posedge clk_i) begin : ff_dsp_mul
    if (rst_i || flush_i) begin
      m1_v_q     <= 1'b0;
      m2_v_q     <= 1'b0;
      m3_v_q     <= 1'b0;
      m1_op_q    <= 2'd0;
      m2_op_q    <= 2'd0;
      np_m1_op_q <= 2'd0;
      m1_w_q     <= 1'b0;
      m2_w_q     <= 1'b0;
      np_m1_w_q  <= 1'b0;
    end else begin
      if (m3_v_q && res_ready_i) begin
        m3_v_q <= 1'b0;
      end

      if (FAST_MUL_2CYC) begin
        if (m1_v_q) begin
          m1_v_q <= 1'b0;
          if (!res_ready_i) begin
            m3_v_q <= 1'b1;
          end
        end
      end else begin
        if (m2_v_q) begin
          m2_v_q <= 1'b0;
          m3_v_q <= 1'b1;
        end
        if (m1_v_q) begin
          m1_v_q  <= 1'b0;
          m2_v_q  <= 1'b1;
          m2_op_q <= m1_op_q;
          m2_w_q  <= m1_w_q;
        end
      end

      if (np_mul_fire_i) begin
        np_m1_op_q <= req_op_i[1:0];
        np_m1_w_q  <= req_w_i;
      end else if (req_valid_i && is_mul_req_c && req_ready_o) begin
        m1_v_q  <= 1'b1;
        m1_op_q <= req_op_i[1:0];
        m1_w_q  <= req_w_i;
      end
    end
  end

  wire fast_m1_rdy_c = FAST_MUL_2CYC && m1_v_q;
  assign req_ready_o = !mul_busy_c && !div_req_q && !div_busy_w && !div_res_v_w;
  assign res_valid_o = fast_m1_rdy_c || m3_v_q || div_res_v_w;
  assign res_data_o  = fast_m1_rdy_c ? m_sel_c : (m3_v_q ? m3_res_q : div_res_data_w);

endmodule : mcu_muldiv_dsp

`default_nettype wire
