// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_muldiv_dsp.sv -- 16-DSP 3-Stage 64x64 Multiplier + Canonical Divider
// ============================================================================
// Pin-compatible with `mosaic_muldiv`. Replaces the 9,313-LUT soft Booth/CSA
// multiplier array (`PIPE_MUL_EN=1`) with 16 x GW5AST-138B `MULTALU27X18`
// hard DSP blocks (~650 LUTs, 3-cycle latency, > 110 MHz) while delegating all
// `DIV/DIVU/REM/REMU/DIVW/DIVUW/REMW/REMUW` operations to unmodified canonical
// `mosaic_muldiv #(.PIPE_MUL_EN(1'b0))`.
// ============================================================================

`default_nettype none

module tang_muldiv_dsp #(
    parameter bit PIPE_MUL_EN = 1'b1
) (
    input  logic                clk_i,
    input  logic                rst_i,

    input  logic                req_valid_i,
    output logic                req_ready_o,
    input  mosaic_pkg::md_op_e  req_op_i,
    input  logic                req_w_i,
    input  logic [63:0]         req_a_i,
    input  logic [63:0]         req_b_i,

    output logic                res_valid_o,
    input  logic                res_ready_i,
    output logic [63:0]         res_data_o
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

  // Local 1-cycle DIV request pipeline register (severs CPU FSM -> 230-fanout u_div CE!)
  logic               div_req_q;
  mosaic_pkg::md_op_e div_op_q;
  logic               div_w_q;
  logic [63:0]        div_a_q;
  logic [63:0]        div_b_q;

  always_ff @(posedge clk_i) begin : ff_div_req_pipe
    if (rst_i) begin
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
      .flush_i          (1'b0),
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
  // 3-Stage 16-DSP (17x17 -> 34b) Signed/Unsigned 64x64 -> 128b Multiplier
  // =========================================================================
  // Maps directly to 16 x GW5AST-138B MULTALU27X18 hard DSP primitives!
  logic        m1_v_q, m2_v_q, m3_v_q;
  logic [1:0]  m1_op_q, m2_op_q;
  logic        m1_w_q,  m2_w_q;
  logic [63:0] m3_res_q;

  logic signed [33:0] pp_q [0:15];
  logic [127:0]       even_q;
  logic [127:0]       odd_q;

  // Stage 1 inputs: 4 x 17-bit limbs per operand (top limb carries sign bit)
  logic a_sgn_c, b_sgn_c;
  assign a_sgn_c = (req_op_i == mosaic_pkg::MD_MULH) || (req_op_i == mosaic_pkg::MD_MULHSU);
  assign b_sgn_c = (req_op_i == mosaic_pkg::MD_MULH);

  logic signed [16:0] al_c [0:3];
  logic signed [16:0] bl_c [0:3];
  assign al_c[0] = $signed({1'b0, req_a_i[15:0]});
  assign al_c[1] = $signed({1'b0, req_a_i[31:16]});
  assign al_c[2] = $signed({1'b0, req_a_i[47:32]});
  assign al_c[3] = $signed({a_sgn_c & req_a_i[63], req_a_i[63:48]});
  assign bl_c[0] = $signed({1'b0, req_b_i[15:0]});
  assign bl_c[1] = $signed({1'b0, req_b_i[31:16]});
  assign bl_c[2] = $signed({1'b0, req_b_i[47:32]});
  assign bl_c[3] = $signed({b_sgn_c & req_b_i[63], req_b_i[63:48]});

  // Stage 2: diagonal column reduction into two 128-bit terms (pure 2-op adders!)
  logic [32:0]        d1_c;
  logic [33:0]        d2_c;
  logic signed [35:0] d3_c, d4_c;
  logic signed [34:0] d5_c;
  logic [63:0]        even_hi_c;
  logic [111:0]       odd_hi_c;
  logic [127:0]       even_c, odd_c;

  always_comb begin : comb_dsp_reduce
    logic signed [35:0] d3_a_v, d3_b_v, d4_a_v;
    logic [33:0]        d2_a_v;
    logic [63:0]        c4_hi_v, c6_hi_v, c46_v;
    logic [79:0]        o3_v, o5_v, o35_v;

    // Unsigned columns d1 (shift 16), d2 (shift 32)
    d1_c   = {1'b0, pp_q[1][31:0]} + {1'b0, pp_q[4][31:0]};
    d2_a_v = {2'd0, pp_q[2][31:0]} + {2'd0, pp_q[5][31:0]};
    d2_c   = d2_a_v + {2'd0, pp_q[8][31:0]};

    // Signed columns d3 (shift 48), d4 (shift 64), d5 (shift 80)
    d3_a_v = $signed({{2{pp_q[3][33]}},  pp_q[3]})  + $signed({{2{pp_q[6][33]}},  pp_q[6]});
    d3_b_v = $signed({{2{pp_q[9][33]}},  pp_q[9]})  + $signed({{2{pp_q[12][33]}}, pp_q[12]});
    d3_c   = d3_a_v + d3_b_v;

    d4_a_v = $signed({{2{pp_q[7][33]}},  pp_q[7]})  + $signed({{2{pp_q[10][33]}}, pp_q[10]});
    d4_c   = d4_a_v + $signed({{2{pp_q[13][33]}}, pp_q[13]});

    d5_c   = $signed({pp_q[11][33], pp_q[11]}) + $signed({pp_q[14][33], pp_q[14]});

    // Even vector = c0[31:0] + (c2<<32) + (c4<<64) + (c6<<96)
    c4_hi_v   = {{28{d4_c[35]}}, d4_c};
    c6_hi_v   = {pp_q[15][31:0], 32'd0};
    c46_v     = c4_hi_v + c6_hi_v;
    even_hi_c = c46_v + {62'd0, d2_c[33:32]};
    even_c    = {even_hi_c, d2_c[31:0], pp_q[0][31:0]};

    // Odd vector = (d1<<16) + (d3<<48) + (d5<<80)
    o3_v      = {{44{d3_c[35]}}, d3_c};
    o5_v      = {{13{d5_c[34]}}, d5_c, 32'd0};
    o35_v     = o3_v + o5_v;
    odd_hi_c  = {o35_v + {79'd0, d1_c[32]}, d1_c[31:0]};
    odd_c     = {odd_hi_c, 16'd0};
  end

  // Stage 3: split 64+64 final product sum (pure 2-op carry-in -> > 120 MHz!)
  logic [64:0] prod_lo_c;
  logic [64:0] prod_hi65_c;
  logic [63:0] prod_hi_c;
  logic [63:0] m3_sel_c;

  assign prod_lo_c   = {1'b0, even_q[63:0]} + {1'b0, odd_q[63:0]};
  assign prod_hi65_c = {even_q[127:64], prod_lo_c[64]} + {odd_q[127:64], prod_lo_c[64]};
  assign prod_hi_c   = prod_hi65_c[64:1];
  assign m3_sel_c    = m2_w_q ? {{32{prod_lo_c[31]}}, prod_lo_c[31:0]}
                     : (m2_op_q == 2'd0) ? prod_lo_c[63:0]
                     : prod_hi_c;

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_mul_bits_w = &{1'b0, prod_hi65_c[0],
      pp_q[0][33:32], pp_q[1][33:32], pp_q[2][33:32], pp_q[4][33:32],
      pp_q[5][33:32], pp_q[8][33:32], pp_q[15][33:32]};
  /* verilator lint_on UNUSEDSIGNAL */

  logic mul_busy_c;
  assign mul_busy_c = m1_v_q || m2_v_q || m3_v_q;

  always_ff @(posedge clk_i) begin : ff_dsp_mul
    if (rst_i) begin
      m1_v_q   <= 1'b0;
      m2_v_q   <= 1'b0;
      m3_v_q   <= 1'b0;
      m1_op_q  <= 2'd0;
      m2_op_q  <= 2'd0;
      m1_w_q   <= 1'b0;
      m2_w_q   <= 1'b0;
      m3_res_q <= 64'd0;
      even_q   <= 128'd0;
      odd_q    <= 128'd0;
      for (int k = 0; k < 16; k = k + 1) pp_q[k] <= 34'sd0;
    end else begin
      if (m3_v_q && res_ready_i) begin
        m3_v_q <= 1'b0;
      end
      if (m2_v_q) begin
        m3_v_q   <= 1'b1;
        m3_res_q <= m3_sel_c;
        m2_v_q   <= 1'b0;
      end
      if (m1_v_q) begin
        m2_v_q  <= 1'b1;
        m2_op_q <= m1_op_q;
        m2_w_q  <= m1_w_q;
        even_q  <= even_c;
        odd_q   <= odd_c;
        m1_v_q  <= 1'b0;
      end
      if (req_valid_i && is_mul_req_c && req_ready_o) begin
        m1_v_q  <= 1'b1;
        m1_op_q <= req_op_i[1:0];
        m1_w_q  <= req_w_i;
        for (int i = 0; i < 4; i = i + 1) begin
          for (int j = 0; j < 4; j = j + 1) begin
            pp_q[i*4 + j] <= al_c[i] * bl_c[j];
          end
        end
      end
    end
  end

  assign req_ready_o = !mul_busy_c && !div_req_q && div_req_r_w;
  assign res_valid_o = m3_v_q || div_res_v_w;
  assign res_data_o  = m3_v_q ? m3_res_q : div_res_data_w;

endmodule

`default_nettype wire
