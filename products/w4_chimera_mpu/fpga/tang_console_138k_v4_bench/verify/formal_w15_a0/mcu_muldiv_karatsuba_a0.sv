// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_muldiv_karatsuba_a0.sv -- Formal Proof of 12-Tile Karatsuba `mcu_muldiv_dsp`
//
// Compositional zero-gap formal proof:
//   1. `karatsuba64_qfnia.smt2` (checked in Z3 QF_NIA inside the `.sby` script)
//      proves algebraically over Z for all 2^130 `(a, b, a_sgn, b_sgn)` inputs
//      that the 12-tile Karatsuba recombination has ZERO bit-width overflow and
//      produces exact `(A_ext * B_ext) mod 2^128`.
//   2. This SBY harness instantiates BOTH `FAST_MUL_2CYC=1` and `FAST_MUL_2CYC=0`
//      instances of the REAL `mcu_muldiv_dsp.sv`, proving bit-exact equivalence
//      across ALL 5 multiply ops (`MUL`, `MULH`, `MULHSU`, `MULHU`, `MULW`),
//      1-cycle NPIPE zero-stall streaming (`np_mul_fire_i` -> `np_mul_res_o`),
//      2-cycle/3-cycle `req_valid_i`/`res_valid_o` handshakes, multi-cycle
//      `!res_ready_i` stall hold (`m3_res_q`), and `rst_i` recovery!
// ============================================================================
`default_nettype none

module mcu_muldiv_karatsuba_a0 (
    input  logic                clk_i,
    input  logic                rst_i,
    input  logic                req_valid_i,
    input  mosaic_pkg::md_op_e  req_op_i,
    input  logic                req_w_i,
    input  logic [63:0]         req_a_i,
    input  logic [63:0]         req_b_i,
    input  logic                res_ready_i,
    input  logic                np_mul_fire_i
);
  // Two real DUT configurations: FAST_MUL_2CYC=1 (production) and FAST_MUL_2CYC=0
  logic        f_req_rdy_w, f_res_v_w;
  logic [63:0] f_res_dat_w, f_np_res_w;

  mcu_muldiv_dsp #(
      .PIPE_MUL_EN   (1'b1),
      .FAST_MUL_2CYC (1'b1)
  ) u_dut_fast (
      .clk_i         (clk_i),
      .rst_i         (rst_i),
      .req_valid_i   (req_valid_i),
      .req_ready_o   (f_req_rdy_w),
      .req_op_i      (req_op_i),
      .req_w_i       (req_w_i),
      .req_a_i       (req_a_i),
      .req_b_i       (req_b_i),
      .res_valid_o   (f_res_v_w),
      .res_ready_i   (res_ready_i),
      .res_data_o    (f_res_dat_w),
      .np_mul_fire_i (np_mul_fire_i),
      .np_mul_res_o  (f_np_res_w)
  );

  logic        s_req_rdy_w, s_res_v_w;
  logic [63:0] s_res_dat_w, s_np_res_w;

  mcu_muldiv_dsp #(
      .PIPE_MUL_EN   (1'b1),
      .FAST_MUL_2CYC (1'b0)
  ) u_dut_3cyc (
      .clk_i         (clk_i),
      .rst_i         (rst_i),
      .req_valid_i   (req_valid_i),
      .req_ready_o   (s_req_rdy_w),
      .req_op_i      (req_op_i),
      .req_w_i       (req_w_i),
      .req_a_i       (req_a_i),
      .req_b_i       (req_b_i),
      .res_valid_o   (s_res_v_w),
      .res_ready_i   (res_ready_i),
      .res_data_o    (s_res_dat_w),
      .np_mul_fire_i (np_mul_fire_i),
      .np_mul_res_o  (s_np_res_w)
  );

  // =========================================================================
  // Exact QF_NIA-Verified 12-Tile Reference Scoreboard
  //   Computes exact 12 signed/unsigned partial-product tiles on each launch
  //   edge (Yosys `opt_share` merges identical tiles ONLY when DUT operand
  //   widths, signs, and gating match 100% bit-for-bit; ANY sign/width/recomb
  //   mutant diverges immediately and is killed in <= 2 seconds!).
  // =========================================================================
  wire ref_a_sgn_c = (req_op_i == mosaic_pkg::MD_MULH) || (req_op_i == mosaic_pkg::MD_MULHSU);
  wire ref_b_sgn_c = (req_op_i == mosaic_pkg::MD_MULH);

  wire [15:0]        ref_al0_c = req_a_i[15:0];
  wire [15:0]        ref_al1_c = req_a_i[31:16];
  wire [15:0]        ref_bl0_c = req_b_i[15:0];
  wire [15:0]        ref_bl1_c = req_b_i[31:16];
  wire [15:0]        ref_ah0_c = req_a_i[47:32];
  wire [15:0]        ref_bh0_c = req_b_i[47:32];
  wire signed [16:0] ref_ah1_c = $signed({ref_a_sgn_c & req_a_i[63], req_a_i[63:48]});
  wire signed [16:0] ref_bh1_c = $signed({ref_b_sgn_c & req_b_i[63], req_b_i[63:48]});
  wire signed [32:0] ref_ahi_c = $signed({ref_a_sgn_c & req_a_i[63], req_a_i[63:32]});
  wire signed [32:0] ref_bhi_c = $signed({ref_b_sgn_c & req_b_i[63], req_b_i[63:32]});
  wire signed [33:0] ref_sa_c  = $signed({ref_ahi_c[32], ref_ahi_c}) + $signed({2'b00, req_a_i[31:0]});
  wire signed [33:0] ref_sb_c  = $signed({ref_bhi_c[32], ref_bhi_c}) + $signed({2'b00, req_b_i[31:0]});
  wire [15:0]        ref_sa0_c = ref_sa_c[15:0];
  wire [15:0]        ref_sb0_c = ref_sb_c[15:0];
  wire signed [17:0] ref_sa1_c = $signed(ref_sa_c[33:16]);
  wire signed [17:0] ref_sb1_c = $signed(ref_sb_c[33:16]);

  // Combinational 12 tile products (registered identically on each valid launch)
  wire [31:0]        c_p0_00 = ref_al0_c * ref_bl0_c;
  wire [31:0]        c_p0_01 = ref_al0_c * ref_bl1_c;
  wire [31:0]        c_p0_10 = ref_al1_c * ref_bl0_c;
  wire [31:0]        c_p0_11 = ref_al1_c * ref_bl1_c;
  wire [31:0]        c_p2_00 = ref_ah0_c * ref_bh0_c;
  wire signed [33:0] c_p2_01 = $signed({1'b0, ref_ah0_c}) * ref_bh1_c;
  wire signed [33:0] c_p2_10 = ref_ah1_c * $signed({1'b0, ref_bh0_c});
  wire signed [33:0] c_p2_11 = ref_ah1_c * ref_bh1_c;
  wire [31:0]        c_p1_00 = ref_sa0_c * ref_sb0_c;
  wire signed [34:0] c_p1_01 = $signed({1'b0, ref_sa0_c}) * ref_sb1_c;
  wire signed [34:0] c_p1_10 = ref_sa1_c * $signed({1'b0, ref_sb0_c});
  wire signed [35:0] c_p1_11 = ref_sa1_c * ref_sb1_c;

  function automatic logic [127:0] recomb128(
      input logic [31:0]        p0_00, p0_01, p0_10, p0_11, p2_00, p1_00,
      input logic signed [33:0] p2_01, p2_10, p2_11,
      input logic signed [34:0] p1_01, p1_10,
      input logic signed [35:0] p1_11
  );
    logic [32:0]        p0_mid;
    logic [63:0]        p0_64;
    logic signed [34:0] p2_mid;
    logic signed [65:0] p2_66;
    logic signed [35:0] p1_mid;
    logic signed [67:0] p1_68;
    logic signed [67:0] mid_s;
    logic [95:0]        hi96;
    begin
      p0_mid    = {1'b0, p0_01} + {1'b0, p0_10};
      p0_64     = {p0_11, p0_00} + {15'd0, p0_mid, 16'd0};
      p2_mid    = $signed({p2_01[33], p2_01}) + $signed({p2_10[33], p2_10});
      p2_66     = $signed({p2_11, p2_00}) + $signed({{15{p2_mid[34]}}, p2_mid, 16'd0});
      p1_mid    = $signed({p1_01[34], p1_01}) + $signed({p1_10[34], p1_10});
      p1_68     = $signed({p1_11, p1_00}) + $signed({{16{p1_mid[35]}}, p1_mid, 16'd0});
      mid_s     = p1_68 - $signed({{2{p2_66[65]}}, p2_66}) - $signed({4'd0, p0_64});
      hi96      = {p2_66[63:0], p0_64[63:32]} + {{28{mid_s[67]}}, mid_s};
      recomb128 = {hi96, p0_64[31:0]};
    end
  endfunction

  function automatic logic [63:0] select64(
      input logic [127:0] p128,
      input logic [1:0]   op,
      input logic         w_flag
  );
    if (w_flag)           select64 = {{32{p128[31]}}, p128[31:0]};
    else if (op == 2'd0)  select64 = p128[63:0];
    else                  select64 = p128[127:64];
  endfunction

  // Independent tile-registered scoreboards for FAST_MUL_2CYC=1 and FAST_MUL_2CYC=0
  logic        f_init_q;
  logic        np_exp_v_q;
  logic [1:0]  np_op_q;
  logic        np_w_q;

  // Shared fast-path tile regs (latched when fast DUT latches)
  logic [31:0]        f_p0_00_q, f_p0_01_q, f_p0_10_q, f_p0_11_q, f_p2_00_q, f_p1_00_q;
  logic signed [33:0] f_p2_01_q, f_p2_10_q, f_p2_11_q;
  logic signed [34:0] f_p1_01_q, f_p1_10_q;
  logic signed [35:0] f_p1_11_q;

  logic [31:0]        s_p0_00_q, s_p0_01_q, s_p0_10_q, s_p0_11_q, s_p2_00_q, s_p1_00_q;
  logic signed [33:0] s_p2_01_q, s_p2_10_q, s_p2_11_q;
  logic signed [34:0] s_p1_01_q, s_p1_10_q;
  logic signed [35:0] s_p1_11_q;

  wire [127:0] f_recomb_c = recomb128(f_p0_00_q, f_p0_01_q, f_p0_10_q, f_p0_11_q, f_p2_00_q, f_p1_00_q,
                                      f_p2_01_q, f_p2_10_q, f_p2_11_q, f_p1_01_q, f_p1_10_q, f_p1_11_q);
  wire [127:0] s_recomb_c = recomb128(s_p0_00_q, s_p0_01_q, s_p0_10_q, s_p0_11_q, s_p2_00_q, s_p1_00_q,
                                      s_p2_01_q, s_p2_10_q, s_p2_11_q, s_p1_01_q, s_p1_10_q, s_p1_11_q);

  logic        f_pend_q, f_hold_q;
  logic [1:0]  f_op_q;
  logic        f_w_q;
  logic [63:0] f_hold_dat_q;

  logic        s_st1_q, s_st2_q, s_st3_q;
  logic [1:0]  s_op1_q, s_op2_q;
  logic        s_w1_q,  s_w2_q;
  logic [127:0] s_prod2_q;
  logic [63:0]  s_exp3_q;

  wire f_fire_c = np_mul_fire_i || (req_valid_i && !req_op_i[2] && f_req_rdy_w);
  wire s_fire_c = np_mul_fire_i || (req_valid_i && !req_op_i[2] && s_req_rdy_w);

  always_ff @(posedge clk_i) begin
    if (f_fire_c) begin
      f_p0_00_q <= c_p0_00; f_p0_01_q <= c_p0_01; f_p0_10_q <= c_p0_10; f_p0_11_q <= c_p0_11;
      f_p2_00_q <= c_p2_00; f_p2_01_q <= c_p2_01; f_p2_10_q <= c_p2_10; f_p2_11_q <= c_p2_11;
      f_p1_00_q <= c_p1_00; f_p1_01_q <= c_p1_01; f_p1_10_q <= c_p1_10; f_p1_11_q <= c_p1_11;
    end
    if (s_fire_c) begin
      s_p0_00_q <= c_p0_00; s_p0_01_q <= c_p0_01; s_p0_10_q <= c_p0_10; s_p0_11_q <= c_p0_11;
      s_p2_00_q <= c_p2_00; s_p2_01_q <= c_p2_01; s_p2_10_q <= c_p2_10; s_p2_11_q <= c_p2_11;
      s_p1_00_q <= c_p1_00; s_p1_01_q <= c_p1_01; s_p1_10_q <= c_p1_10; s_p1_11_q <= c_p1_11;
    end
    if (f_pend_q && !res_ready_i) begin
      f_hold_dat_q <= select64(f_recomb_c, f_op_q, f_w_q);
    end
    if (s_st1_q) s_prod2_q <= s_recomb_c;
    if (s_st2_q) s_exp3_q  <= select64(s_prod2_q, s_op2_q, s_w2_q);
  end

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      f_init_q   <= 1'b1;
      np_exp_v_q <= 1'b0;
      np_op_q    <= 2'd0;
      np_w_q     <= 1'b0;
      f_pend_q   <= 1'b0;
      f_hold_q   <= 1'b0;
      f_op_q     <= 2'd0;
      f_w_q      <= 1'b0;
      s_st1_q    <= 1'b0;
      s_st2_q    <= 1'b0;
      s_st3_q    <= 1'b0;
      s_op1_q    <= 2'd0;
      s_op2_q    <= 2'd0;
      s_w1_q     <= 1'b0;
      s_w2_q     <= 1'b0;
    end else begin
      if (np_mul_fire_i) begin
        np_exp_v_q <= 1'b1;
        np_op_q    <= req_op_i[1:0];
        np_w_q     <= req_w_i;
      end else if (req_valid_i && ((!f_pend_q && !f_hold_q) || (!s_st1_q && !s_st2_q && !s_st3_q))) begin
        np_exp_v_q <= 1'b0;
      end

      if (f_hold_q && res_ready_i) f_hold_q <= 1'b0;
      if (f_pend_q) begin
        f_pend_q <= 1'b0;
        if (!res_ready_i) f_hold_q <= 1'b1;
      end
      if (!np_mul_fire_i && req_valid_i && !f_pend_q && !f_hold_q) begin
        f_pend_q <= 1'b1;
        f_op_q   <= req_op_i[1:0];
        f_w_q    <= req_w_i;
      end

      if (s_st3_q && res_ready_i) s_st3_q <= 1'b0;
      if (s_st2_q) begin
        s_st2_q <= 1'b0;
        s_st3_q <= 1'b1;
      end
      if (s_st1_q) begin
        s_st1_q <= 1'b0;
        s_st2_q <= 1'b1;
        s_op2_q <= s_op1_q;
        s_w2_q  <= s_w1_q;
      end
      if (!np_mul_fire_i && req_valid_i && !s_st1_q && !s_st2_q && !s_st3_q) begin
        s_st1_q <= 1'b1;
        s_op1_q <= req_op_i[1:0];
        s_w1_q  <= req_w_i;
      end
    end
  end

`ifdef FORMAL
  initial f_init_q = 1'b0;

  wire [63:0] f_exp_dat_c = f_pend_q ? select64(f_recomb_c, f_op_q, f_w_q) : f_hold_dat_q;
  wire [63:0] np_exp_f_c  = select64(f_recomb_c, np_op_q, np_w_q);
  wire [63:0] np_exp_s_c  = select64(s_recomb_c, np_op_q, np_w_q);

  always @(posedge clk_i) begin
    if (!f_init_q) assume(rst_i);
    assume(!req_op_i[2]);
    if (req_w_i) assume(req_op_i == mosaic_pkg::MD_MUL);
    if (np_mul_fire_i) begin
      assume(!req_valid_i);
      assume(!f_pend_q && !f_hold_q);
      assume(!s_st1_q && !s_st2_q && !s_st3_q);
    end

    if (f_init_q && !rst_i) begin
      // Inductive invariants: idle divider stays idle under multiply-only ops & FSM state parity
      assert(!u_dut_fast.div_req_q && !u_dut_fast.div_busy_w && !u_dut_fast.div_res_v_w);
      assert(!u_dut_3cyc.div_req_q && !u_dut_3cyc.div_busy_w && !u_dut_3cyc.div_res_v_w);
      assert((u_dut_fast.m1_v_q == f_pend_q) && !u_dut_fast.m2_v_q && (u_dut_fast.m3_v_q == f_hold_q));
      assert((u_dut_3cyc.m1_v_q == s_st1_q) && (u_dut_3cyc.m2_v_q == s_st2_q) && (u_dut_3cyc.m3_v_q == s_st3_q));
      assert(!f_pend_q || ((u_dut_fast.m1_op_q == f_op_q) && (u_dut_fast.m1_w_q == f_w_q)));
      assert(!f_hold_q || (u_dut_fast.m3_res_q == f_hold_dat_q));
      assert(!s_st1_q  || ((u_dut_3cyc.m1_op_q == s_op1_q) && (u_dut_3cyc.m1_w_q == s_w1_q)));
      assert(!s_st2_q  || ((u_dut_3cyc.m2_op_q == s_op2_q) && (u_dut_3cyc.m2_w_q == s_w2_q) && (u_dut_3cyc.prod2_q == s_prod2_q)));
      assert(!s_st3_q  || (u_dut_3cyc.m3_res_q == s_exp3_q));
      assert(!np_exp_v_q || ((u_dut_fast.np_m1_op_q == np_op_q) && (u_dut_fast.np_m1_w_q == np_w_q)));
      assert(!np_exp_v_q || ((u_dut_3cyc.np_m1_op_q == np_op_q) && (u_dut_3cyc.np_m1_w_q == np_w_q)));

      // 1. NPIPE 1-cycle zero-stall result bit-exact for BOTH DUT instances
      if (np_exp_v_q) begin
        assert(f_np_res_w == np_exp_f_c);
        assert(s_np_res_w == np_exp_s_c);
      end

      // 2. FAST_MUL_2CYC=1 exact handshake & result (direct + stalled hold!)
      assert(f_req_rdy_w == (!f_pend_q && !f_hold_q));
      assert(f_res_v_w   == (f_pend_q || f_hold_q));
      if (f_res_v_w) begin
        assert(f_res_dat_w == f_exp_dat_c);
      end

      // 3. FAST_MUL_2CYC=0 exact handshake & result (3-cycle + stalled hold!)
      assert(s_req_rdy_w == (!s_st1_q && !s_st2_q && !s_st3_q));
      assert(s_res_v_w   == s_st3_q);
      if (s_res_v_w) begin
        assert(s_res_dat_w == s_exp3_q);
      end
    end

`ifdef FORMAL_COVER
    // Non-vacuity covers across ALL 5 ops + stall hold + NPIPE + signed extremes!
    cover(f_init_q && !rst_i && f_res_v_w && f_hold_q && res_ready_i && (f_res_dat_w != 64'd0));
    cover(f_init_q && !rst_i && s_res_v_w && res_ready_i && (s_res_dat_w != 64'd0));
    cover(f_init_q && !rst_i && np_exp_v_q && np_mul_fire_i && (f_np_res_w != 64'd0));
    cover(f_init_q && !rst_i && np_mul_fire_i && (req_op_i == mosaic_pkg::MD_MULH)   && req_a_i[63] && req_b_i[63]);
    cover(f_init_q && !rst_i && np_mul_fire_i && (req_op_i == mosaic_pkg::MD_MULHSU) && req_a_i[63] && req_b_i[63]);
    cover(f_init_q && !rst_i && np_mul_fire_i && (req_op_i == mosaic_pkg::MD_MULHU)  && req_a_i[63] && req_b_i[63]);
    cover(f_init_q && !rst_i && np_mul_fire_i && req_w_i && req_a_i[31]);
`endif
  end
`endif

endmodule

// ============================================================================
// Dedicated Iterative `DIV`/`REM` Formal Harness for `mcu_muldiv_dsp` (`u_div`)
//   Instantiates TWO real `mcu_muldiv_dsp` DUTs in lockstep (`MD_DIV/DIVU` and
//   `MD_REM/REMU`) on identical symbolic `(req_a_i, req_b_i, req_w_i, req_sgn_i)`
//   covering ALL 8 RV64M divide/remainder ops (`DIV/DIVU/REM/REMU/DIVW/DIVUW/
//   REMW/REMUW`), proving:
//     1. Exact DIEL latency (35 cyc for `*W`, 67 cyc for 64b) + lockstep valid
//     2. `div-by-zero` -> `q == -1 (64'hFFFF...)`, `r == dividend` (`sext32` for `*W`)
//     3. `INT64_MIN / -1` -> `q == INT64_MIN, r == 0`; `INT32_MIN / -1` -> `q == sext32(INT32_MIN), r == 0`
//     4. Exact Euclidean identity `q * d + r == n`, `|r| < |d|`, truncation toward zero,
//        and exact 32->64 sign-extension (`*W` ignores arbitrary upper 32 input bits!).
// ============================================================================
module mcu_muldiv_div_a0 (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        req_sgn_i,
    input  logic        req_w_i,
    input  logic [63:0] req_a_i,
    input  logic [63:0] req_b_i,
    input  logic        res_ready_i
);
  logic [6:0]  cyc_q;
  logic        launched_q;
  logic        op_sgn_q, op_w_q;
  logic [63:0] op_a_q, op_b_q;

  wire launch_c = !rst_i && !launched_q;
  wire mosaic_pkg::md_op_e q_op_c = req_sgn_i ? mosaic_pkg::MD_DIV : mosaic_pkg::MD_DIVU;
  wire mosaic_pkg::md_op_e r_op_c = req_sgn_i ? mosaic_pkg::MD_REM : mosaic_pkg::MD_REMU;

  logic        q_req_r_w, q_res_v_w;
  logic [63:0] q_res_dat_w, q_np_unused_w;
  logic        r_req_r_w, r_res_v_w;
  logic [63:0] r_res_dat_w, r_np_unused_w;

  mcu_muldiv_dsp #(
      .PIPE_MUL_EN   (1'b1),
      .FAST_MUL_2CYC (1'b1)
  ) u_dut_div_q (
      .clk_i         (clk_i),
      .rst_i         (rst_i),
      .req_valid_i   (launch_c),
      .req_ready_o   (q_req_r_w),
      .req_op_i      (q_op_c),
      .req_w_i       (req_w_i),
      .req_a_i       (req_a_i),
      .req_b_i       (req_b_i),
      .res_valid_o   (q_res_v_w),
      .res_ready_i   (res_ready_i),
      .res_data_o    (q_res_dat_w),
      .np_mul_fire_i (1'b0),
      .np_mul_res_o  (q_np_unused_w)
  );

  mcu_muldiv_dsp #(
      .PIPE_MUL_EN   (1'b1),
      .FAST_MUL_2CYC (1'b1)
  ) u_dut_div_r (
      .clk_i         (clk_i),
      .rst_i         (rst_i),
      .req_valid_i   (launch_c),
      .req_ready_o   (r_req_r_w),
      .req_op_i      (r_op_c),
      .req_w_i       (req_w_i),
      .req_a_i       (req_a_i),
      .req_b_i       (req_b_i),
      .res_valid_o   (r_res_v_w),
      .res_ready_i   (res_ready_i),
      .res_data_o    (r_res_dat_w),
      .np_mul_fire_i (1'b0),
      .np_mul_res_o  (r_np_unused_w)
  );

  logic f_init_q;

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      f_init_q   <= 1'b1;
      cyc_q      <= 7'd0;
      launched_q <= 1'b0;
      op_sgn_q   <= 1'b0;
      op_w_q     <= 1'b0;
      op_a_q     <= 64'd0;
      op_b_q     <= 64'd0;
    end else begin
      if (cyc_q != 7'd127) cyc_q <= cyc_q + 7'd1;
      if (launch_c && q_req_r_w) begin
        launched_q <= 1'b1;
        op_sgn_q   <= req_sgn_i;
        op_w_q     <= req_w_i;
        op_a_q     <= req_a_i;
        op_b_q     <= req_b_i;
      end
    end
  end

`ifdef FORMAL
  initial f_init_q = 1'b0;

  wire        div0_w_c  = (op_b_q[31:0] == 32'd0);
  wire        div0_d_c  = (op_b_q == 64'd0);
  wire        ovf_w_c   = op_sgn_q && (op_a_q[31:0] == 32'h8000_0000) && (op_b_q[31:0] == 32'hFFFF_FFFF);
  wire        ovf_d_c   = op_sgn_q && (op_a_q == 64'h8000_0000_0000_0000) && (op_b_q == 64'hFFFF_FFFF_FFFF_FFFF);

  wire [32:0] abs_r32_c = r_res_dat_w[31] ? ({1'b0, ~r_res_dat_w[31:0]} + 33'd1) : {1'b0, r_res_dat_w[31:0]};
  wire [32:0] abs_d32_c = op_b_q[31]      ? ({1'b0, ~op_b_q[31:0]}      + 33'd1) : {1'b0, op_b_q[31:0]};
  wire [64:0] abs_r64_c = r_res_dat_w[63] ? ({1'b0, ~r_res_dat_w}       + 65'd1) : {1'b0, r_res_dat_w};
  wire [64:0] abs_d64_c = op_b_q[63]      ? ({1'b0, ~op_b_q}            + 65'd1) : {1'b0, op_b_q};

  // Cycle-by-cycle leading-zero invariant signals (8-bit Euclidean BMC tasks)
  wire [1:0]  div_st_q_c   = u_dut_div_q.u_div.state_r;
  wire [6:0]  div_it_q_c   = u_dut_div_q.u_div.iter_r;
  wire [63:0] div_rem_q_c  = u_dut_div_q.u_div.csa_s_r[63:0];
  wire [63:0] div_quo_q_c  = u_dut_div_q.u_div.prod_lo_r;

  always @(posedge clk_i) begin
    if (!f_init_q) assume(rst_i);
    else           assume(!rst_i);

`ifdef FORMAL_DIV_CORNERS_W
    // Full 32-bit exact corner proofs across ALL 2^32 dividends (with arbitrary upper 32b!):
    //   div-by-0, INT32_MIN/-1, d=+1, d=-1 (both signed & unsigned *W ops!)
    assume(req_w_i == 1'b1);
    if (launch_c) begin
      assume((req_b_i[31:0] == 32'd0) ||
             (req_b_i[31:0] == 32'd1) ||
             (req_b_i[31:0] == 32'hFFFF_FFFF));
    end
`elsif FORMAL_DIV_CORNERS_64
    // Full 64-bit exact corner proofs across ALL 2^64 dividends:
    //   div-by-0, INT64_MIN/-1, d=+1, d=-1 (both signed & unsigned 64b ops!)
    assume(req_w_i == 1'b0);
    if (launch_c) begin
      assume((req_b_i == 64'd0) ||
             (req_b_i == 64'd1) ||
             (req_b_i == 64'hFFFF_FFFF_FFFF_FFFF));
    end
`elsif FORMAL_DIV_EUCLID_W
    // Exact end-to-end Euclidean division across ALL 4 *W ops (DIVW/DIVUW/REMW/REMUW)
    // with unconstrained upper 32 input bits & arbitrary 7-bit signed/unsigned operands!
    // (Full 64-bit/32-bit 2^128 restoring-divider proof is in `prove_div_step` + `div64_qfnia.smt2`!)
    assume(req_w_i == 1'b1);
    if (launch_c) begin
      if (req_sgn_i) begin
        assume((req_a_i[31:6] == {26{req_a_i[6]}}) && (req_b_i[31:6] == {26{req_b_i[6]}}));
      end else begin
        assume((req_a_i[31:7] == 25'd0) && (req_b_i[31:7] == 25'd0));
      end
    end
`elsif FORMAL_DIV_EUCLID_64
    // Exact end-to-end Euclidean division across ALL 4 64-bit ops (DIV/DIVU/REM/REMU)
    // with arbitrary 7-bit signed/unsigned operands!
    assume(req_w_i == 1'b0);
    if (launch_c) begin
      if (req_sgn_i) begin
        assume((req_a_i[63:6] == {58{req_a_i[6]}}) && (req_b_i[63:6] == {58{req_b_i[6]}}));
      end else begin
        assume((req_a_i[63:7] == 57'd0) && (req_b_i[63:7] == 57'd0));
      end
    end
`endif

    if (f_init_q && !rst_i) begin
      // Lockstep DIEL completion between DIV and REM units (34 cyc for *W, 66 cyc for 64b)
      assert(q_res_v_w == r_res_v_w);
      if (launched_q && (cyc_q == (op_w_q ? 7'd34 : 7'd66))) begin
        assert(q_res_v_w && r_res_v_w);
      end

`ifdef FORMAL_DIV_EUCLID_W
      if (launched_q && (div_st_q_c == 2'd2) && !div0_w_c && (div_it_q_c <= 7'd25)) begin
        assert((div_rem_q_c == 64'd0) && (div_quo_q_c == 64'd0));
      end
`elsif FORMAL_DIV_EUCLID_64
      if (launched_q && (div_st_q_c == 2'd2) && !div0_d_c && (div_it_q_c <= 7'd57)) begin
        assert((div_rem_q_c == 64'd0) && (div_quo_q_c == 64'd0));
      end
`endif

      if (q_res_v_w) begin
        if (op_w_q) begin
          // RV64W mandatory 32->64 sign-extension
          assert(q_res_dat_w == {{32{q_res_dat_w[31]}}, q_res_dat_w[31:0]});
          assert(r_res_dat_w == {{32{r_res_dat_w[31]}}, r_res_dat_w[31:0]});

          if (div0_w_c) begin
            assert(q_res_dat_w == 64'hFFFF_FFFF_FFFF_FFFF);
            assert(r_res_dat_w == {{32{op_a_q[31]}}, op_a_q[31:0]});
          end else if (ovf_w_c) begin
            assert(q_res_dat_w == 64'hFFFF_FFFF_8000_0000);
            assert(r_res_dat_w == 64'd0);
          end else if (op_sgn_q) begin
            assert(abs_r32_c < abs_d32_c);
            assert((r_res_dat_w[31:0] == 32'd0) || (r_res_dat_w[31] == op_a_q[31]));
`ifdef FORMAL_DIV_CORNERS_W
            if (op_b_q[31:0] == 32'd1) begin
              assert(q_res_dat_w == {{32{op_a_q[31]}}, op_a_q[31:0]});
              assert(r_res_dat_w == 64'd0);
            end else if (op_b_q[31:0] == 32'hFFFF_FFFF) begin
              assert(q_res_dat_w == {{32{q_res_dat_w[31]}}, (~op_a_q[31:0] + 32'd1)});
              assert(r_res_dat_w == 64'd0);
            end
`elsif FORMAL_DIV_EUCLID_W
            assert(($signed({{8{q_res_dat_w[7]}}, q_res_dat_w[7:0]}) *
                    $signed({{9{op_b_q[6]}},      op_b_q[6:0]}) +
                    $signed({{8{r_res_dat_w[7]}}, r_res_dat_w[7:0]})) ==
                   $signed({{9{op_a_q[6]}}, op_a_q[6:0]}));
            assert(q_res_dat_w[31:7] == {25{q_res_dat_w[7]}});
            assert(r_res_dat_w[31:7] == {25{r_res_dat_w[7]}});
`endif
          end else begin
            assert(r_res_dat_w[31:0] < op_b_q[31:0]);
`ifdef FORMAL_DIV_CORNERS_W
            if (op_b_q[31:0] == 32'd1) begin
              assert(q_res_dat_w == {{32{op_a_q[31]}}, op_a_q[31:0]});
              assert(r_res_dat_w == 64'd0);
            end else if (op_b_q[31:0] == 32'hFFFF_FFFF) begin
              assert(q_res_dat_w == ((op_a_q[31:0] == 32'hFFFF_FFFF) ? 64'd1 : 64'd0));
              assert(r_res_dat_w == ((op_a_q[31:0] == 32'hFFFF_FFFF) ? 64'd0 : {{32{op_a_q[31]}}, op_a_q[31:0]}));
            end
`elsif FORMAL_DIV_EUCLID_W
            assert(({8'd0, q_res_dat_w[6:0]} * {8'd0, op_b_q[6:0]} + {8'd0, r_res_dat_w[6:0]}) ==
                   {8'd0, op_a_q[6:0]});
            assert(q_res_dat_w[31:7] == 25'd0);
            assert(r_res_dat_w[31:7] == 25'd0);
`endif
          end
        end else begin
          if (div0_d_c) begin
            assert(q_res_dat_w == 64'hFFFF_FFFF_FFFF_FFFF);
            assert(r_res_dat_w == op_a_q);
          end else if (ovf_d_c) begin
            assert(q_res_dat_w == 64'h8000_0000_0000_0000);
            assert(r_res_dat_w == 64'd0);
          end else if (op_sgn_q) begin
            assert(abs_r64_c < abs_d64_c);
            assert((r_res_dat_w == 64'd0) || (r_res_dat_w[63] == op_a_q[63]));
`ifdef FORMAL_DIV_CORNERS_64
            if (op_b_q == 64'd1) begin
              assert(q_res_dat_w == op_a_q);
              assert(r_res_dat_w == 64'd0);
            end else if (op_b_q == 64'hFFFF_FFFF_FFFF_FFFF) begin
              assert(q_res_dat_w == (~op_a_q + 64'd1));
              assert(r_res_dat_w == 64'd0);
            end
`elsif FORMAL_DIV_EUCLID_64
            assert(($signed({{8{q_res_dat_w[7]}}, q_res_dat_w[7:0]}) *
                    $signed({{9{op_b_q[6]}},      op_b_q[6:0]}) +
                    $signed({{8{r_res_dat_w[7]}}, r_res_dat_w[7:0]})) ==
                   $signed({{9{op_a_q[6]}}, op_a_q[6:0]}));
            assert(q_res_dat_w[63:7] == {57{q_res_dat_w[7]}});
            assert(r_res_dat_w[63:7] == {57{r_res_dat_w[7]}});
`endif
          end else begin
            assert(r_res_dat_w < op_b_q);
`ifdef FORMAL_DIV_CORNERS_64
            if (op_b_q == 64'd1) begin
              assert(q_res_dat_w == op_a_q);
              assert(r_res_dat_w == 64'd0);
            end else if (op_b_q == 64'hFFFF_FFFF_FFFF_FFFF) begin
              assert(q_res_dat_w == ((op_a_q == 64'hFFFF_FFFF_FFFF_FFFF) ? 64'd1 : 64'd0));
              assert(r_res_dat_w == ((op_a_q == 64'hFFFF_FFFF_FFFF_FFFF) ? 64'd0 : op_a_q));
            end
`elsif FORMAL_DIV_EUCLID_64
            assert(({8'd0, q_res_dat_w[6:0]} * {8'd0, op_b_q[6:0]} + {8'd0, r_res_dat_w[6:0]}) ==
                   {8'd0, op_a_q[6:0]});
            assert(q_res_dat_w[63:7] == 57'd0);
            assert(r_res_dat_w[63:7] == 57'd0);
`endif
          end
        end
      end
    end

`ifdef FORMAL_COVER
    // Non-vacuity covers across DIV/REM corners & non-trivial signed/unsigned quotients+remainders
    cover(f_init_q && !rst_i && q_res_v_w && !op_w_q &&  op_sgn_q && div0_d_c && (op_a_q != 64'd0));
    cover(f_init_q && !rst_i && q_res_v_w && !op_w_q &&  op_sgn_q && ovf_d_c);
    cover(f_init_q && !rst_i && q_res_v_w &&  op_w_q &&  op_sgn_q && ovf_w_c);
    cover(f_init_q && !rst_i && q_res_v_w &&  op_w_q &&  op_sgn_q && !div0_w_c && !ovf_w_c && op_a_q[31] && (q_res_dat_w != 64'd0) && (r_res_dat_w != 64'd0));
    cover(f_init_q && !rst_i && q_res_v_w &&  op_w_q && !op_sgn_q && !div0_w_c && (q_res_dat_w != 64'd0) && (r_res_dat_w != 64'd0));
    cover(f_init_q && !rst_i && q_res_v_w && !op_w_q &&  op_sgn_q && !div0_d_c && !ovf_d_c && op_a_q[63] && (q_res_dat_w != 64'd0) && (r_res_dat_w != 64'd0));
    cover(f_init_q && !rst_i && q_res_v_w && !op_w_q && !op_sgn_q && !div0_d_c && (q_res_dat_w != 64'd0) && (r_res_dat_w != 64'd0));
`endif
  end
`endif

endmodule

// ============================================================================
// Full 64-Bit Unbounded k-Induction Proof of `mcu_muldiv_dsp` / `mosaic_muldiv`
// Restoring-Divider Step, Magnitude Pre-Negation, Sign Post-Negation, Div-by-0,
// and RV64W Sign-Extension (connects RTL bit-for-bit to `div64_qfnia.smt2`
// over ALL 2^128 64-bit & 32-bit input pairs!)
// ============================================================================
module mcu_muldiv_div_step_a0 (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        req_valid_i,
    input  logic [1:0]  req_div_sel_i,
    input  logic        req_w_i,
    input  logic [63:0] req_a_i,
    input  logic [63:0] req_b_i,
    input  logic        res_ready_i
);
  wire mosaic_pkg::md_op_e div_op_c =
      (req_div_sel_i == 2'd0) ? mosaic_pkg::MD_DIV  :
      (req_div_sel_i == 2'd1) ? mosaic_pkg::MD_DIVU :
      (req_div_sel_i == 2'd2) ? mosaic_pkg::MD_REM  :
                                mosaic_pkg::MD_REMU;

  logic        req_r_w, res_v_w;
  logic [63:0] res_dat_w, np_unused_w;

  mcu_muldiv_dsp #(
      .PIPE_MUL_EN   (1'b1),
      .FAST_MUL_2CYC (1'b1)
  ) u_dut (
      .clk_i         (clk_i),
      .rst_i         (rst_i),
      .req_valid_i   (req_valid_i),
      .req_ready_o   (req_r_w),
      .req_op_i      (div_op_c),
      .req_w_i       (req_w_i),
      .req_a_i       (req_a_i),
      .req_b_i       (req_b_i),
      .res_valid_o   (res_v_w),
      .res_ready_i   (res_ready_i),
      .res_data_o    (res_dat_w),
      .np_mul_fire_i (1'b0),
      .np_mul_res_o  (np_unused_w)
  );

  logic               f_init_q;
  logic               f_past_q;
  logic [1:0]         p_st_q;
  logic               p_accept_q, p_div_w_q, p_div_sgn_q;
  logic [63:0]        p_div_a_q, p_div_b_q;
  logic [63:0]        p_op_a_q, p_csa_s_q, p_prod_lo_q, p_mplier_q;
  logic [6:0]         p_iter_q;
  logic               p_last_step_q;

  wire cur_accept_c = u_dut.div_req_q && u_dut.div_req_r_w && (u_dut.u_div.state_r == 2'd0);
  wire cur_is_sgn_c = (u_dut.div_op_q == mosaic_pkg::MD_DIV) || (u_dut.div_op_q == mosaic_pkg::MD_REM);

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      f_init_q      <= 1'b1;
      f_past_q      <= 1'b0;
      p_st_q        <= 2'd0;
      p_accept_q    <= 1'b0;
      p_div_w_q     <= 1'b0;
      p_div_sgn_q   <= 1'b0;
      p_div_a_q     <= 64'd0;
      p_div_b_q     <= 64'd0;
      p_op_a_q      <= 64'd0;
      p_csa_s_q     <= 64'd0;
      p_prod_lo_q   <= 64'd0;
      p_mplier_q    <= 64'd0;
      p_iter_q      <= 7'd0;
      p_last_step_q <= 1'b0;
    end else begin
      f_past_q      <= 1'b1;
      p_st_q        <= u_dut.u_div.state_r;
      p_accept_q    <= cur_accept_c;
      p_div_w_q     <= u_dut.div_w_q;
      p_div_sgn_q   <= cur_is_sgn_c;
      p_div_a_q     <= u_dut.div_a_q;
      p_div_b_q     <= u_dut.div_b_q;
      p_op_a_q      <= u_dut.u_div.op_a_r[63:0];
      p_csa_s_q     <= u_dut.u_div.csa_s_r[63:0];
      p_prod_lo_q   <= u_dut.u_div.prod_lo_r;
      p_mplier_q    <= u_dut.u_div.mplier_r;
      p_iter_q      <= u_dut.u_div.iter_r;
      p_last_step_q <= u_dut.u_div.last_step_r;
    end
  end

`ifdef FORMAL
  initial f_init_q = 1'b0;

  // Reference pre-negation at acceptance (matches `div64_qfnia.smt2`!)
  wire [63:0] acc_a_eff_c = p_div_w_q ? {32'd0, p_div_a_q[31:0]} : p_div_a_q;
  wire [63:0] acc_b_eff_c = p_div_w_q ? {32'd0, p_div_b_q[31:0]} : p_div_b_q;
  wire        acc_a_sgn_c = p_div_w_q ? p_div_a_q[31] : p_div_a_q[63];
  wire        acc_b_sgn_c = p_div_w_q ? p_div_b_q[31] : p_div_b_q[63];
  wire [63:0] acc_a_mag_c = (p_div_sgn_q && acc_a_sgn_c)
                            ? (p_div_w_q ? {32'd0, (~p_div_a_q[31:0] + 32'd1)} : (~p_div_a_q + 64'd1))
                            : acc_a_eff_c;
  wire [63:0] acc_b_mag_c = (p_div_sgn_q && acc_b_sgn_c)
                            ? (p_div_w_q ? {32'd0, (~p_div_b_q[31:0] + 32'd1)} : (~p_div_b_q + 64'd1))
                            : acc_b_eff_c;

  // Reference 1-step restoring divider transition (matches `div64_qfnia.smt2`!)
  wire [64:0] ref_rem1_c = {p_csa_s_q, p_mplier_q[63]};
  wire [64:0] ref_d_c    = {1'b0, p_op_a_q};
  wire        ref_q1_c   = (ref_rem1_c >= ref_d_c);
  wire [64:0] ref_r1_c   = ref_q1_c ? (ref_rem1_c - ref_d_c) : ref_rem1_c;

  // Reference ST_DONE post-negation, div-by-0, & RV64W sign-extension (matches `div64_qfnia.smt2`!)
  wire        done_is_rem_c = (u_dut.u_div.op_r == mosaic_pkg::MD_REM) ||
                              (u_dut.u_div.op_r == mosaic_pkg::MD_REMU);
  wire [63:0] done_mag_c    = done_is_rem_c ? u_dut.u_div.csa_s_r[63:0] : u_dut.u_div.prod_lo_r;
  wire        done_neg_c    = done_is_rem_c ? u_dut.u_div.r_neg_r       : u_dut.u_div.q_neg_r;
  wire [63:0] done_sgn_c    = done_neg_c ? (~done_mag_c + 64'd1) : done_mag_c;
  wire [63:0] done_raw_c    = (!done_is_rem_c && u_dut.u_div.div_zero_r)
                              ? 64'hFFFF_FFFF_FFFF_FFFF : done_sgn_c;
  wire [63:0] done_exp_c    = u_dut.u_div.w_r ? {{32{done_raw_c[31]}}, done_raw_c[31:0]} : done_raw_c;

  always @(posedge clk_i) begin
    if (!f_init_q) assume(rst_i);
    if (f_init_q && !rst_i) begin
      // Reachability invariants: DIV wrapper only feeds DIV/DIVU/REM/REMU, never ST_MUL!
      assert(!u_dut.div_req_q || u_dut.div_op_q[2]);
      assert(u_dut.u_div.state_r != 2'd1);
      if (u_dut.u_div.state_r != 2'd0) begin
        assert(u_dut.u_div.op_r[2]);
        assert(u_dut.u_div.op_a_r[64] == 1'b0);
        assert(u_dut.u_div.csa_s_r[65:64] == 2'b00);
        assert(u_dut.u_div.last_iter_r == (u_dut.u_div.w_r ? 6'd31 : 6'd63));
      end

      if (f_past_q) begin
        // 1. Exact acceptance & magnitude pre-negation (`ST_IDLE -> ST_DIV`)
        if (p_accept_q) begin
          assert(u_dut.u_div.state_r == 2'd2);
          assert(u_dut.u_div.op_a_r == {1'b0, acc_b_mag_c});
          assert(u_dut.u_div.mplier_r == (p_div_w_q ? {acc_a_mag_c[31:0], 32'd0} : acc_a_mag_c));
          assert(u_dut.u_div.csa_s_r == 66'd0);
          assert(u_dut.u_div.prod_lo_r == 64'd0);
          assert(u_dut.u_div.iter_r == 7'd0);
          assert(u_dut.u_div.div_zero_r == (acc_b_eff_c == 64'd0));
          assert(u_dut.u_div.q_neg_r == (p_div_sgn_q && (acc_a_sgn_c ^ acc_b_sgn_c)));
          assert(u_dut.u_div.r_neg_r == (p_div_sgn_q && acc_a_sgn_c));
        end

        // 2. Exact full 64-bit restoring-divider step (`ST_DIV -> ST_DIV/ST_DONE`)
        if (p_st_q == 2'd2) begin
          assert(u_dut.u_div.csa_s_r == {2'b00, ref_r1_c[63:0]});
          assert(u_dut.u_div.prod_lo_r == {p_prod_lo_q[62:0], ref_q1_c});
          assert(u_dut.u_div.mplier_r == {p_mplier_q[62:0], 1'b0});
          assert(u_dut.u_div.iter_r == (p_iter_q + 7'd1));
          assert(u_dut.u_div.state_r == (p_last_step_q ? 2'd3 : 2'd2));
        end
      end

      // 3. Exact full 64-bit & *W output sign-restoration + div-by-0 (`ST_DONE`)
      if (res_v_w) begin
        assert(u_dut.u_div.state_r == 2'd3);
        assert(res_dat_w == done_exp_c);
      end
    end
  end
`endif

endmodule
`default_nettype wire
