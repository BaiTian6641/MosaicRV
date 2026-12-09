// ============================================================================
// mosaic_muldiv -- work package I-012 / Wave 13C-2 / Wave 26 Track A (W26-2):
// True II=1 3-Stage Pipelined 64x64 Radix-4 Booth-CSA Multiplier &
// Compact Iterative Restoring Divider (0 `$mul`, 0 `$div`, 0 `$mod`, 0 `$dlatch`).
//
// Preserves 100% of the I-012 port interface, exact RV64M edge cases
// (div-by-0, INT64_MIN/-1, INT32_MIN/-1, MULW/DIVW/REMW sign-extension),
// operand-independent DIEL timing (Zkt), counter conservation, and every
// `MOSAIC_MULDIV_MUTANT_*` / `MOSAIC_FAST_MUL_MUTANT_*` negative-control hook.
//
// Wave 26 W26-2 3-Stage II=1 Pipelined 64x64 Multiplier (`PIPE_MUL_EN=1 && fast_mul_en_i=1`):
//   * Stage M1: 65-bit signed/unsigned extension + 33 Radix-4 Booth partial
//     products partitioned into 4 parallel 64x16 sign-extension-eliminated
//     slices (each reduced 9->2 via a 4-level 3:2 CSA tree) -> registered.
//   * Stage M2: 9->2 128-bit CSA reduction (with constant Booth bias fix
//     `64'hFFFD_FFFD_FFFE_0000 << 64`) + lower 64-bit CPA (`P[63:0]` +
//     `carry_64`) -> registered.
//   * Stage M3: upper 64-bit CPA (`P[127:64] = S_hi + C_hi + carry_64`) +
//     `MULW` sign-extension + output select -> registered.
//   * Strictly constant 3-cycle operand-independent latency (DIEL / Zkt) for
//     ALL `MUL`, `MULH`, `MULHSU`, `MULHU`, `MULW`, with true `II=1` streaming,
//     clean `res_ready_i` backpressure, full `flush_i` and per-stage
//     `pipe_kill_i[2:0]` cancellation, and exact counter conservation.
//   * When `fast_mul_en_i == 1'b0`, preserves the legacy 64/32-cycle DIEL
//     shift-add path 100% bit-exact.
//   * `DIV/DIVU/REM/REMU/DIVW/DIVUW/REMW/REMUW` remain on the compact
//     iterative restoring divider (`u_add1`), draining cleanly with zero
//     collision against the 3-stage multiply pipeline.
// ============================================================================

`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_pkg.sv"
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on UNUSEDPARAM */

localparam int unsigned MD_ROB_INDEX_W = mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX;
localparam int unsigned MD_ROB_GEN_W   = mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN;
localparam int unsigned MD_UOP_INDEX_W = mosaic_id_pkg::MOSAIC_ID_W_UOP_INDEX;

module mosaic_muldiv #(
    parameter bit PIPE_MUL_EN = 1'b1
) (
    input  logic                                clk_i,
    input  logic                                rst_i,

    input  logic                                req_valid_i,
    output logic                                req_ready_o,
    input  mosaic_pkg::md_op_e                  req_op_i,
    input  logic                                req_w_i,
    input  logic [63:0]                         req_a_i,
    input  logic [63:0]                         req_b_i,
    input  logic [MD_ROB_INDEX_W-1:0]           req_rob_index_i,
    input  logic [MD_ROB_GEN_W-1:0]             req_rob_gen_i,
    input  logic [MD_UOP_INDEX_W-1:0]           req_uop_index_i,

    input  logic                                flush_i,

    output logic                                res_valid_o,
    input  logic                                res_ready_i,
    output logic [63:0]                         res_data_o,
    output logic [MD_ROB_INDEX_W-1:0]           res_rob_index_o,
    output logic [MD_ROB_GEN_W-1:0]             res_rob_gen_o,
    output logic [MD_UOP_INDEX_W-1:0]           res_uop_index_o,

    output logic                                o_busy,
    output logic [7:0]                          o_iter,
    output logic [31:0]                         o_accepted_ctr,
    output logic [31:0]                         o_completed_ctr,
    output logic [31:0]                         o_cancelled_ctr,
    output logic [31:0]                         o_killed_res_ctr,
    input  logic                                fast_mul_en_i = 1'b0,
    input  logic [2:0]                          pipe_kill_i   = 3'b000
);

  // ---------------------------------------------------------------- mutants
`ifdef MOSAIC_MULDIV_MUTANT_FLUSH_IGNORED
  localparam bit MutFlushIgnore = 1'b1;   // flush_i has no effect at all
`else
  localparam bit MutFlushIgnore = 1'b0;
`endif
`ifdef MOSAIC_MULDIV_MUTANT_DROP_UNREADY
  localparam bit MutDropUnready = 1'b1;   // a result leaves DONE/M3 without res_ready_i
`else
  localparam bit MutDropUnready = 1'b0;
`endif
`ifdef MOSAIC_MULDIV_MUTANT_RES_STUCK
  localparam bit MutResStuck    = 1'b1;   // the delivered result is never released
`else
  localparam bit MutResStuck    = 1'b0;
`endif
`ifdef MOSAIC_MULDIV_MUTANT_DIV0_ZERO
  localparam bit MutDiv0Zero    = 1'b1;   // divide by zero answers 0, not all ones
`else
  localparam bit MutDiv0Zero    = 1'b0;
`endif
`ifdef MOSAIC_MULDIV_MUTANT_IGNORE_W
  localparam bit MutIgnoreW     = 1'b1;   // a W form runs as a 64-bit operation
`else
  localparam bit MutIgnoreW     = 1'b0;
`endif

  // ----------------------------------------------------------------- state
  typedef enum logic [1:0] {
    ST_IDLE = 2'd0,
    ST_MUL  = 2'd1,
    ST_DIV  = 2'd2,
    ST_DONE = 2'd3
  } state_e;

  state_e             state_r;
  mosaic_pkg::md_op_e op_r;
  logic               w_r;              // working width: 1 = 32-bit W form
  logic [5:0]         last_iter_r;      // terminal iter index (1, 3, 31, or 63)
  logic               last_step_r;      // 1-bit pre-registered terminal-cycle flag
  logic               fast_mul_r;       // latched fast 64x16 mode (only when !PIPE_MUL_EN)
  logic               sig_b_r;          // multiplier b signedness
  logic               booth_prev_r;     // previous Booth-4 overlap bit (!PIPE_MUL_EN)
  logic               c_shift_r;        // 1-bit carry out of shifted-off chunk (!PIPE_MUL_EN)
  logic               q_neg_r, r_neg_r, div_zero_r;
  logic [6:0]         iter_r;           // iterations completed

  logic [MD_ROB_INDEX_W-1:0] id_rob_index_r;
  logic [MD_ROB_GEN_W-1:0]   id_rob_gen_r;
  logic [MD_UOP_INDEX_W-1:0] id_uop_index_r;

  // Compact shared reset-free iterative datapath registers:
  //   op_a_r    : signed 65b multiplicand A (MUL) / {1'b0, divisor} (DIV)
  //   csa_s_r   : 66b carry-save sum / signed acc (1b MUL) / rem (DIV)
  //   csa_c_r   : 66b carry-save carry (0 when PIPE_MUL_EN=1 or 1b MUL)
  //   prod_lo_r : 64b finalized lower product (MUL) / quotient (DIV)
  //   mplier_r  : 64b multiplier shifting right (MUL) / dividend shifting left (DIV)
  logic [64:0]        op_a_r;
  logic [65:0]        csa_s_r;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [65:0]        csa_c_r;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0]        prod_lo_r;
  logic [63:0]        mplier_r;

  // 3-stage II=1 pipelined multiplier state (active only when PIPE_MUL_EN=1)
  logic                       m1_v_r, m2_v_r, m3_v_r;
  logic [63:0]                m3_res_r;
  logic [MD_ROB_INDEX_W-1:0]  m3_rob_index_r;
  logic [MD_ROB_GEN_W-1:0]    m3_rob_gen_r;
  logic [MD_UOP_INDEX_W-1:0]  m3_uop_index_r;

  // ------------------------------------------------------------ helpers
  function automatic logic [63:0] mask_w(input logic [63:0] value,
                                         input logic        word);
    mask_w = word ? {32'd0, value[31:0]} : value;
  endfunction

  function automatic logic [63:0] sext32(input logic [31:0] value);
    sext32 = {{32{value[31]}}, value};
  endfunction

  // Compact 82-bit 3:2 Carry-Save Adder (zero carry propagation)
  function automatic logic [81:0] csa32_sum(input logic [81:0] x,
                                            input logic [81:0] y,
                                            input logic [81:0] z);
    csa32_sum = x ^ y ^ z;
  endfunction

  function automatic logic [81:0] csa32_carry(input logic [80:0] x,
                                              input logic [80:0] y,
                                              input logic [80:0] z);
    logic [80:0] maj;
    maj = (x & y) | (y & z) | (x & z);
    csa32_carry = {maj, 1'b0};
  endfunction

  // 128-bit 3:2 Carry-Save Adder (zero carry propagation)
  function automatic logic [127:0] csa32_sum128(input logic [127:0] x,
                                                input logic [127:0] y,
                                                input logic [127:0] z);
    csa32_sum128 = x ^ y ^ z;
  endfunction

  function automatic logic [127:0] csa32_carry128(input logic [126:0] x,
                                                  input logic [126:0] y,
                                                  input logic [126:0] z);
    logic [126:0] maj;
    maj = (x & y) | (y & z) | (x & z);
    csa32_carry128 = {maj, 1'b0};
  endfunction

  // ------------------------------------------------- acceptance arithmetic
  logic        acc_w;
  logic        acc_is_mul;
  logic        acc_sig_a, acc_sig_b;
  logic        acc_a_sign, acc_b_sign;
  logic        acc_a_neg, acc_b_neg;
  logic [63:0] acc_a_eff, acc_b_eff;
  logic [63:0] acc_a_inv, acc_a_mag, acc_b_inv, acc_b_mag;
  logic [63:0] acc_dsh;
  logic [64:0] acc_mul_a;
  logic [63:0] acc_mul_b;
  logic        acc_q_neg, acc_r_neg, acc_div_zero;
  logic [5:0]  acc_last_iter;

  assign acc_w = MutIgnoreW ? 1'b0 : req_w_i;

  always_comb begin : op_signedness
    unique case (req_op_i)
      mosaic_pkg::MD_MUL,
      mosaic_pkg::MD_MULH,
      mosaic_pkg::MD_DIV,
      mosaic_pkg::MD_REM:    begin acc_sig_a = 1'b1; acc_sig_b = 1'b1; end
      mosaic_pkg::MD_MULHSU: begin acc_sig_a = 1'b1; acc_sig_b = 1'b0; end
      default:               begin acc_sig_a = 1'b0; acc_sig_b = 1'b0; end
    endcase
  end

  assign acc_is_mul = (req_op_i == mosaic_pkg::MD_MUL)    ||
                      (req_op_i == mosaic_pkg::MD_MULH)   ||
                      (req_op_i == mosaic_pkg::MD_MULHSU) ||
                      (req_op_i == mosaic_pkg::MD_MULHU);

  // ------------------------------------------------------- flush & pipe control
  logic       flush_cancel;
  logic [2:0] pipe_kill_eff;
  logic       pipe_any_v;
  logic       m3_leave_c, pipe_adv_c, pipe_mode_c;
  logic       req_fire, res_fire, pipe_accept_c, iter_accept_c;

  assign flush_cancel  = flush_i && !MutFlushIgnore;
  assign pipe_kill_eff = (PIPE_MUL_EN && !MutFlushIgnore) ? pipe_kill_i : 3'b000;
  assign pipe_any_v    = PIPE_MUL_EN ? (m1_v_r || m2_v_r || m3_v_r) : 1'b0;
  assign m3_leave_c    = (res_ready_i || MutDropUnready) && !MutResStuck;
  assign pipe_adv_c    = !m3_v_r || pipe_kill_eff[2] || m3_leave_c;
  assign pipe_mode_c   = PIPE_MUL_EN && fast_mul_en_i && acc_is_mul;

  assign req_ready_o   = !flush_cancel && (state_r == ST_IDLE) &&
                         (pipe_mode_c ? pipe_adv_c : !pipe_any_v);
  assign res_valid_o   = !flush_cancel &&
                         ((state_r == ST_DONE) || (PIPE_MUL_EN && m3_v_r && !pipe_kill_eff[2]));

  assign req_fire      = req_valid_i && req_ready_o;
  assign res_fire      = res_valid_o && res_ready_i;
  assign pipe_accept_c = req_fire && pipe_mode_c;
  assign iter_accept_c = req_fire && !pipe_mode_c;

  assign o_busy        = (state_r != ST_IDLE) || pipe_any_v;
  assign o_iter        = pipe_any_v
                         ? (m3_v_r ? 8'd3 : (m2_v_r ? 8'd2 : 8'd1))
                         : {1'b0, iter_r};

  assign res_rob_index_o = (PIPE_MUL_EN && m3_v_r) ? m3_rob_index_r : id_rob_index_r;
  assign res_rob_gen_o   = (PIPE_MUL_EN && m3_v_r) ? m3_rob_gen_r   : id_rob_gen_r;
  assign res_uop_index_o = (PIPE_MUL_EN && m3_v_r) ? m3_uop_index_r : id_uop_index_r;

  // Operand isolation (OI-5): gate req_a_i/req_b_i at acceptance so idle and
  // busy iterative cycles do not toggle negation adders or Booth trees.
  logic        acc_en_c;
  logic [63:0] acc_req_a_c, acc_req_b_c;
  assign acc_en_c     = req_valid_i && (state_r == ST_IDLE);
  assign acc_req_a_c  = acc_en_c ? req_a_i : 64'd0;
  assign acc_req_b_c  = acc_en_c ? req_b_i : 64'd0;

  assign acc_a_eff    = acc_w ? {32'd0, acc_req_a_c[31:0]} : acc_req_a_c;
  assign acc_b_eff    = acc_w ? {32'd0, acc_req_b_c[31:0]} : acc_req_b_c;
  assign acc_a_sign   = acc_w ? acc_req_a_c[31] : acc_req_a_c[63];
  assign acc_b_sign   = acc_w ? acc_req_b_c[31] : acc_req_b_c[63];
  assign acc_a_neg    = acc_sig_a && acc_a_sign;
  assign acc_b_neg    = acc_sig_b && acc_b_sign;
  assign acc_mul_a    = acc_w ? {{33{acc_a_neg}}, acc_req_a_c[31:0]} : {acc_a_neg, acc_req_a_c};
  assign acc_mul_b    = acc_w ? {{32{acc_b_neg}}, acc_req_b_c[31:0]} : acc_req_b_c;
  assign acc_a_inv    = acc_w ? {32'd0, ~acc_req_a_c[31:0]} : ~acc_req_a_c;
  assign acc_b_inv    = acc_w ? {32'd0, ~acc_req_b_c[31:0]} : ~acc_req_b_c;
  assign acc_a_mag    = acc_a_neg ? mask_w(acc_a_inv + 64'd1, acc_w) : acc_a_eff;
  assign acc_b_mag    = acc_b_neg ? mask_w(acc_b_inv + 64'd1, acc_w) : acc_b_eff;
  assign acc_dsh      = acc_w ? {acc_a_mag[31:0], 32'd0} : acc_a_mag;
  assign acc_q_neg    = acc_sig_a && (acc_a_sign ^ acc_b_sign);
  assign acc_r_neg    = acc_sig_a && acc_a_sign;
  assign acc_div_zero = (acc_b_eff == 64'd0);

  assign acc_last_iter = (!PIPE_MUL_EN && fast_mul_en_i && acc_is_mul)
                         ? (acc_w ? 6'd1 : 6'd3)
                         : (acc_w ? 6'd31 : 6'd63);

  // =========================================================================
  // WAVE 26 W26-2: TRUE II=1 3-STAGE PIPELINED 64x64 MULTIPLIER (0 $mul)
  //   Stage M1: 4 parallel 64x16 Radix-4 Booth-CSA slices (33 partial prods)
  //   Stage M2: 9->2 128-bit CSA reduction + lower 64b CPA (`P[63:0]`, `c64`)
  //   Stage M3: upper 64b CPA (`P[127:64]`) + MULW sign-ext + output select
  // =========================================================================
  generate
    if (PIPE_MUL_EN) begin : g_pipe_mul
      logic        m1_en_c;
      logic [64:0] m1_op_a_c;
      logic [63:0] m1_op_b_c;
      logic        m1_sig_b_c;

      assign m1_en_c    = req_valid_i && (state_r == ST_IDLE) && pipe_mode_c;
      assign m1_op_a_c  = m1_en_c ? acc_mul_a : 65'd0;
      assign m1_op_b_c  = m1_en_c ? acc_mul_b : 64'd0;
      assign m1_sig_b_c = m1_en_c ? acc_sig_b : 1'b0;

      logic [81:0] m1_sl_s_c [4];
      logic [81:0] m1_sl_c_c [4];

      for (genvar sl = 0; sl < 4; sl++) begin : g_m1_slice
        logic [15:0] b_slice_c;
        logic        prev_bit_c;
        logic        pp8_en_c;
        logic [65:0] pp8_val_c;
        logic [65:0] inv_pp_c [8];
        logic [7:0]  cin_pp_c;
        logic [7:0]  sgn_pp_c;

        assign b_slice_c  = m1_op_b_c[16*sl +: 16];
        assign prev_bit_c = (sl == 0) ? 1'b0 : m1_op_b_c[16*sl - 1];
        assign pp8_en_c   = (sl == 3) && m1_en_c && !m1_sig_b_c && m1_op_b_c[63];
        assign pp8_val_c  = pp8_en_c ? {m1_op_a_c[64], m1_op_a_c[64:0]} : 66'd0;

        for (genvar k = 0; k < 8; k++) begin : g_booth
          logic [2:0]  y_v;
          logic        neg_v, one_v, two_v;
          logic [65:0] mag_v;
          assign y_v   = {b_slice_c[2*k + 1], b_slice_c[2*k],
                          (k == 0) ? prev_bit_c : b_slice_c[2*k - 1]};
          assign neg_v = y_v[2] & ~(y_v[1] & y_v[0]);
          assign one_v = y_v[1] ^ y_v[0];
          assign two_v = (~y_v[2] & y_v[1] & y_v[0]) | (y_v[2] & ~y_v[1] & ~y_v[0]);
          assign mag_v = one_v ? {m1_op_a_c[64], m1_op_a_c[64:0]}
                               : (two_v ? {m1_op_a_c[64:0], 1'b0} : 66'd0);
          assign inv_pp_c[k] = neg_v ? ~mag_v : mag_v;
          assign cin_pp_c[k] = neg_v;
          assign sgn_pp_c[k] = inv_pp_c[k][65];
        end

        logic [81:0] r0, r1, r2, r3, r4, r5, r6, r7, r8;
        logic [81:0] s1a, c1a, s1b, c1b, s1c, c1c;
        logic [81:0] s2a, c2a, s2b, c2b;
        logic [81:0] s3a, c3a;

        assign r0  = {14'd0, ~sgn_pp_c[0], sgn_pp_c[0], sgn_pp_c[0], inv_pp_c[0][64:0]};
        assign r1  = {13'd0, 1'b1, ~sgn_pp_c[1], inv_pp_c[1][64:0], 1'b0, cin_pp_c[0]};
        assign r2  = {11'd0, 1'b1, ~sgn_pp_c[2], inv_pp_c[2][64:0], 1'b0, cin_pp_c[1], 2'd0};
        assign r3  = { 9'd0, 1'b1, ~sgn_pp_c[3], inv_pp_c[3][64:0], 1'b0, cin_pp_c[2], 4'd0};
        assign r4  = { 7'd0, 1'b1, ~sgn_pp_c[4], inv_pp_c[4][64:0], 1'b0, cin_pp_c[3], 6'd0};
        assign r5  = { 5'd0, 1'b1, ~sgn_pp_c[5], inv_pp_c[5][64:0], 1'b0, cin_pp_c[4], 8'd0};
        assign r6  = { 3'd0, 1'b1, ~sgn_pp_c[6], inv_pp_c[6][64:0], 1'b0, cin_pp_c[5], 10'd0};
        assign r7  = { 1'b0, 1'b1, ~sgn_pp_c[7], inv_pp_c[7][64:0], 1'b0, cin_pp_c[6], 12'd0};
        assign r8  = {pp8_val_c, 1'b0, cin_pp_c[7], 14'd0};

        // 4-level 9->2 3:2 CSA reduction per 64x16 slice
        assign s1a = csa32_sum  (r0, r1, r2);
        assign c1a = csa32_carry(r0[80:0], r1[80:0], r2[80:0]);
        assign s1b = csa32_sum  (r3, r4, r5);
        assign c1b = csa32_carry(r3[80:0], r4[80:0], r5[80:0]);
        assign s1c = csa32_sum  (r6, r7, r8);
        assign c1c = csa32_carry(r6[80:0], r7[80:0], r8[80:0]);

        assign s2a = csa32_sum  (s1a, c1a, s1b);
        assign c2a = csa32_carry(s1a[80:0], c1a[80:0], s1b[80:0]);
        assign s2b = csa32_sum  (c1b, s1c, c1c);
        assign c2b = csa32_carry(c1b[80:0], s1c[80:0], c1c[80:0]);

        assign s3a = csa32_sum  (s2a, c2a, s2b);
        assign c3a = csa32_carry(s2a[80:0], c2a[80:0], s2b[80:0]);

        assign m1_sl_s_c[sl] = csa32_sum  (s3a, c3a, c2b);
        assign m1_sl_c_c[sl] = csa32_carry(s3a[80:0], c3a[80:0], c2b[80:0]);
      end

      /* verilator lint_off UNUSEDSIGNAL */
      logic [3:0] unused_m1_sl3_hi;
      assign unused_m1_sl3_hi = {m1_sl_s_c[3][81:80], m1_sl_c_c[3][81:80]};
      /* verilator lint_on UNUSEDSIGNAL */

      // Stage M1 -> M2 reset-free pipeline registers
      logic [81:0]               m1_g0_s_r, m1_g0_c_r;
      logic [81:0]               m1_g1_s_r, m1_g1_c_r;
      logic [81:0]               m1_g2_s_r, m1_g2_c_r;
      logic [79:0]               m1_g3_s_r, m1_g3_c_r;
      logic                      m1_is_lo_r, m1_w_r;
      logic [MD_ROB_INDEX_W-1:0] m1_rob_index_r;
      logic [MD_ROB_GEN_W-1:0]   m1_rob_gen_r;
      logic [MD_UOP_INDEX_W-1:0] m1_uop_index_r;

      // Stage M2 combinational: 9->2 128b CSA + lower 64b CPA
      logic [127:0] m2_r0, m2_r1, m2_r2, m2_r3, m2_r4, m2_r5, m2_r6, m2_r7, m2_r8;
      logic [127:0] m2_s1a, m2_c1a, m2_s1b, m2_c1b, m2_s1c, m2_c1c;
      logic [127:0] m2_s2a, m2_c2a, m2_s2b, m2_c2b;
      logic [127:0] m2_s3a, m2_c3a;
      logic [127:0] m2_sum128_c, m2_car128_c;
      logic [64:0]  m2_lo65_c;

      assign m2_r0 = {46'd0, m1_g0_s_r};
      assign m2_r1 = {46'd0, m1_g0_c_r};
      assign m2_r2 = {30'd0, m1_g1_s_r, 16'd0};
      assign m2_r3 = {30'd0, m1_g1_c_r, 16'd0};
      assign m2_r4 = {14'd0, m1_g2_s_r, 32'd0};
      assign m2_r5 = {14'd0, m1_g2_c_r, 32'd0};
      assign m2_r6 = {m1_g3_s_r, 48'd0};
      assign m2_r7 = {m1_g3_c_r, 48'd0};
      // Constant cancellation for cumulative +(2^81 + 2^97 + 2^113) Booth slice bias
      assign m2_r8 = {64'hFFFD_FFFD_FFFE_0000, 64'd0};

      assign m2_s1a = csa32_sum128  (m2_r0, m2_r1, m2_r2);
      assign m2_c1a = csa32_carry128(m2_r0[126:0], m2_r1[126:0], m2_r2[126:0]);
      assign m2_s1b = csa32_sum128  (m2_r3, m2_r4, m2_r5);
      assign m2_c1b = csa32_carry128(m2_r3[126:0], m2_r4[126:0], m2_r5[126:0]);
      assign m2_s1c = csa32_sum128  (m2_r6, m2_r7, m2_r8);
      assign m2_c1c = csa32_carry128(m2_r6[126:0], m2_r7[126:0], m2_r8[126:0]);

      assign m2_s2a = csa32_sum128  (m2_s1a, m2_c1a, m2_s1b);
      assign m2_c2a = csa32_carry128(m2_s1a[126:0], m2_c1a[126:0], m2_s1b[126:0]);
      assign m2_s2b = csa32_sum128  (m2_c1b, m2_s1c, m2_c1c);
      assign m2_c2b = csa32_carry128(m2_c1b[126:0], m2_s1c[126:0], m2_c1c[126:0]);

      assign m2_s3a = csa32_sum128  (m2_s2a, m2_c2a, m2_s2b);
      assign m2_c3a = csa32_carry128(m2_s2a[126:0], m2_c2a[126:0], m2_s2b[126:0]);

      assign m2_sum128_c = csa32_sum128  (m2_s3a, m2_c3a, m2_c2b);
      assign m2_car128_c = csa32_carry128(m2_s3a[126:0], m2_c3a[126:0], m2_c2b[126:0]);
      assign m2_lo65_c   = {1'b0, m2_sum128_c[63:0]} + {1'b0, m2_car128_c[63:0]};

      // Stage M2 -> M3 reset-free pipeline registers
      logic [63:0]               m2_sum_hi_r, m2_car_hi_r, m2_prod_lo_r;
      logic                      m2_carry64_r, m2_is_lo_r, m2_w_r;
      logic [MD_ROB_INDEX_W-1:0] m2_rob_index_r;
      logic [MD_ROB_GEN_W-1:0]   m2_rob_gen_r;
      logic [MD_UOP_INDEX_W-1:0] m2_uop_index_r;

      // Stage M3 combinational: upper 64b CPA + MULW sign-ext + output select
      logic [63:0] m3_hi64_c, m3_res_c;
      assign m3_hi64_c = m2_sum_hi_r + m2_car_hi_r + {63'd0, m2_carry64_r};

      always_comb begin : pipe_m3_sel
        logic [31:0] w_raw32;
        w_raw32 = m2_is_lo_r ? m2_prod_lo_r[31:0] : m2_prod_lo_r[63:32];
        if (m2_w_r)          m3_res_c = sext32(w_raw32);
        else if (m2_is_lo_r) m3_res_c = m2_prod_lo_r;
        else                 m3_res_c = m3_hi64_c;
      end

      // Negative-control hook: data-dependent zero-operand early-out bypasses M2/M3
      logic pipe_earlyout_c;
`ifdef MOSAIC_MULDIV_MUTANT_DATA_EARLYOUT
      assign pipe_earlyout_c = pipe_accept_c && !m1_v_r && !m2_v_r &&
                               ((acc_a_eff == 64'd0) || (acc_b_eff == 64'd0));
`elsif MOSAIC_FAST_MUL_MUTANT_EARLYOUT
      assign pipe_earlyout_c = pipe_accept_c && !m1_v_r && !m2_v_r &&
                               ((acc_a_eff == 64'd0) || (acc_b_eff == 64'd0));
`else
      assign pipe_earlyout_c = 1'b0;
`endif

      always_ff @(posedge clk_i) begin : pipe_mul_valid_ff
        if (rst_i || flush_cancel) begin
          m1_v_r <= 1'b0;
          m2_v_r <= 1'b0;
          m3_v_r <= 1'b0;
        end else if (pipe_adv_c) begin
          if (pipe_earlyout_c) begin
            m3_v_r <= 1'b1;
            m2_v_r <= 1'b0;
            m1_v_r <= 1'b0;
          end else begin
            m3_v_r <= m2_v_r && !pipe_kill_eff[1];
            m2_v_r <= m1_v_r && !pipe_kill_eff[0];
            m1_v_r <= pipe_accept_c;
          end
        end else begin
          // Stalled at M3 (m3_v_r == 1 && !pipe_kill_eff[2] && !m3_leave_c)
          m3_v_r <= 1'b1;
          m2_v_r <= m2_v_r && !pipe_kill_eff[1];
          m1_v_r <= m1_v_r && !pipe_kill_eff[0];
        end
      end

      always_ff @(posedge clk_i) begin : pipe_mul_data_ff
        if (!rst_i && !flush_cancel && pipe_adv_c) begin
          if (pipe_accept_c && !pipe_earlyout_c) begin
            m1_g0_s_r      <= m1_sl_s_c[0];
            m1_g0_c_r      <= m1_sl_c_c[0];
            m1_g1_s_r      <= m1_sl_s_c[1];
            m1_g1_c_r      <= m1_sl_c_c[1];
            m1_g2_s_r      <= m1_sl_s_c[2];
            m1_g2_c_r      <= m1_sl_c_c[2];
            m1_g3_s_r      <= m1_sl_s_c[3][79:0];
            m1_g3_c_r      <= m1_sl_c_c[3][79:0];
            m1_is_lo_r     <= (req_op_i == mosaic_pkg::MD_MUL);
            m1_w_r         <= acc_w;
            m1_rob_index_r <= req_rob_index_i;
            m1_rob_gen_r   <= req_rob_gen_i;
            m1_uop_index_r <= req_uop_index_i;
          end
          if (m1_v_r && !pipe_kill_eff[0]) begin
            m2_sum_hi_r    <= m2_sum128_c[127:64];
            m2_car_hi_r    <= m2_car128_c[127:64];
            m2_prod_lo_r   <= m2_lo65_c[63:0];
            m2_carry64_r   <= m2_lo65_c[64];
            m2_is_lo_r     <= m1_is_lo_r;
            m2_w_r         <= m1_w_r;
            m2_rob_index_r <= m1_rob_index_r;
            m2_rob_gen_r   <= m1_rob_gen_r;
            m2_uop_index_r <= m1_uop_index_r;
          end
          if (pipe_earlyout_c) begin
            m3_res_r       <= 64'd0;
            m3_rob_index_r <= req_rob_index_i;
            m3_rob_gen_r   <= req_rob_gen_i;
            m3_uop_index_r <= req_uop_index_i;
          end else if (m2_v_r && !pipe_kill_eff[1]) begin
            m3_res_r       <= m3_res_c;
            m3_rob_index_r <= m2_rob_index_r;
            m3_rob_gen_r   <= m2_rob_gen_r;
            m3_uop_index_r <= m2_uop_index_r;
          end
        end
      end
    end else begin : g_no_pipe_mul
      /* verilator lint_off UNUSEDSIGNAL */
      logic [63:0] unused_acc_mul_b;
      logic [3:0]  unused_pipe_kill;
      assign unused_acc_mul_b = acc_mul_b;
      assign unused_pipe_kill = {pipe_accept_c, pipe_kill_i};
      /* verilator lint_on UNUSEDSIGNAL */
      assign m1_v_r         = 1'b0;
      assign m2_v_r         = 1'b0;
      assign m3_v_r         = 1'b0;
      assign m3_res_r       = 64'd0;
      assign m3_rob_index_r = {MD_ROB_INDEX_W{1'b0}};
      assign m3_rob_gen_r   = {MD_ROB_GEN_W{1'b0}};
      assign m3_uop_index_r = {MD_UOP_INDEX_W{1'b0}};
    end
  endgenerate

  // =========================================================================
  // SINGLE SHARED 67-BIT CARRY-IN ADDER (`u_add1`) FOR LEGACY MUL & DIV/REM
  // =========================================================================
  logic        is_mul, is_rem, div_neg;
  logic [63:0] div_d, div_mag_raw, div_mag;
  logic [64:0] div_rem1;

  assign is_mul = (op_r == mosaic_pkg::MD_MUL)    ||
                  (op_r == mosaic_pkg::MD_MULH)   ||
                  (op_r == mosaic_pkg::MD_MULHSU) ||
                  (op_r == mosaic_pkg::MD_MULHU);
  assign is_rem = (op_r == mosaic_pkg::MD_REM)    ||
                  (op_r == mosaic_pkg::MD_REMU);

  assign div_d       = op_a_r[63:0];
  assign div_rem1    = {csa_s_r[63:0], mplier_r[63]};
  assign div_mag_raw = is_rem ? csa_s_r[63:0] : prod_lo_r[63:0];
  assign div_mag     = w_r ? {32'd0, div_mag_raw[31:0]} : div_mag_raw;
  assign div_neg     = is_rem ? r_neg_r : q_neg_r;

  logic [63:0] bias_fix_c, done_csa_s, done_csa_c;
  assign bias_fix_c = (!PIPE_MUL_EN && fast_mul_r && !w_r) ? 64'hFFFD_FFFD_FFFE_0000 : 64'd0;
  assign done_csa_s = csa_s_r[63:0] ^ csa_c_r[63:0] ^ bias_fix_c;
  assign done_csa_c = {((csa_s_r[62:0] & csa_c_r[62:0]) |
                        (csa_c_r[62:0] & bias_fix_c[62:0]) |
                        (csa_s_r[62:0] & bias_fix_c[62:0])), 1'b0};

  // Legacy 1-bit multiply operand (+/- A when mplier_r[0]==1, else 0)
  logic        mul1_en, mul1_sub;
  logic [66:0] mul1_b;
  assign mul1_en  = mplier_r[0];
  assign mul1_sub = last_step_r && sig_b_r && mplier_r[0];
  assign mul1_b   = mul1_en
                    ? (mul1_sub ? ~{{2{op_a_r[64]}}, op_a_r}
                                :  {{2{op_a_r[64]}}, op_a_r})
                    : 67'd0;

  logic [66:0] add1_a, add1_b;
  logic        add1_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [67:0] add1_full;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [66:0] add1_s;

  always_comb begin : shared_add1_mux
    case (state_r)
      ST_MUL: begin
        add1_a = {csa_s_r[65], csa_s_r[65:0]};
        add1_b = mul1_b;
        add1_c = mul1_sub;
      end
      ST_DIV: begin
        add1_a = {2'b00, div_rem1};
        add1_b = ~{3'b000, div_d};
        add1_c = 1'b1;
      end
      default: begin
        add1_a = {3'b000, is_mul ? done_csa_s : (div_neg ? ~div_mag : div_mag)};
        add1_b = {3'b000, is_mul ? done_csa_c : 64'd0};
        add1_c = is_mul ? c_shift_r : div_neg;
      end
    endcase
  end

  assign add1_full = {add1_a, add1_c} + {add1_b, 1'b1};
  assign add1_s    = add1_full[67:1];

  logic        div_q1;
  logic [63:0] div_r1;
  assign div_q1    = ~add1_s[65];
  assign div_r1    = div_q1 ? add1_s[63:0] : div_rem1[63:0];

  // =========================================================================
  // LEGACY 4-CYCLE 64x16 BOOTH-CSA MULTIPLIER (elaborated ONLY if !PIPE_MUL_EN)
  // =========================================================================
  /* verilator lint_off UNUSEDSIGNAL */
  logic [81:0] mul_ns, mul_nc;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [16:0] mul_lo17;

  generate
    if (!PIPE_MUL_EN) begin : g_iter_fast_mul
      always_comb begin : booth_csa_mul_step
        logic        mul_fast_en;
        logic [15:0] b_slice;
        logic        booth_prev_eff;
        logic [64:0] op_a_eff;
        logic [65:0] csa_s_eff, csa_c_eff;
        logic        c_shift_eff;
        logic [65:0] inv_pp [8];
        logic [7:0]  cin_pp;
        logic [7:0]  sgn_pp;
        logic        pp8_en;
        logic [65:0] pp8_val;
        logic [81:0] r0, r1, r2, r3, r4, r5, r6, r7, r8, cur_s, cur_c;
        logic [81:0] s1a, c1a, s1b, c1b, s1c, c1c;
        logic [81:0] s2a, c2a, s2b, c2b;
        logic [81:0] s3a, c3a, s3b, c3b;
        logic [81:0] s4a, c4a;

        mul_fast_en    = (state_r == ST_MUL) && fast_mul_r;
        b_slice        = mul_fast_en ? mplier_r[15:0] : 16'd0;
        booth_prev_eff = mul_fast_en ? booth_prev_r   : 1'b0;
        op_a_eff       = mul_fast_en ? op_a_r         : 65'd0;
        csa_s_eff      = mul_fast_en ? csa_s_r        : 66'd0;
        csa_c_eff      = mul_fast_en ? csa_c_r        : 66'd0;
        c_shift_eff    = mul_fast_en ? c_shift_r      : 1'b0;

        for (int k = 0; k < 8; k++) begin
          logic [2:0]  y_v;
          logic        neg_v, one_v, two_v;
          logic [65:0] mag_v;
          y_v   = {b_slice[2*k + 1], b_slice[2*k], (k == 0) ? booth_prev_eff : b_slice[2*k - 1]};
          neg_v = y_v[2] & ~(y_v[1] & y_v[0]);
          one_v = y_v[1] ^ y_v[0];
          two_v = (~y_v[2] & y_v[1] & y_v[0]) | (y_v[2] & ~y_v[1] & ~y_v[0]);

          if (one_v)      mag_v = {op_a_eff[64], op_a_eff[64:0]};
          else if (two_v) mag_v = {op_a_eff[64:0], 1'b0};
          else            mag_v = 66'd0;

          inv_pp[k] = neg_v ? ~mag_v : mag_v;
          cin_pp[k] = neg_v;
          sgn_pp[k] = inv_pp[k][65];
        end

        pp8_en  = mul_fast_en && last_step_r && !sig_b_r && b_slice[15];
        pp8_val = pp8_en ? {op_a_eff[64], op_a_eff[64:0]} : 66'd0;

        r0    = {14'd0, ~sgn_pp[0], sgn_pp[0], sgn_pp[0], inv_pp[0][64:0]};
        r1    = {13'd0, 1'b1, ~sgn_pp[1], inv_pp[1][64:0], 1'b0, cin_pp[0]};
        r2    = {11'd0, 1'b1, ~sgn_pp[2], inv_pp[2][64:0], 1'b0, cin_pp[1], 2'd0};
        r3    = { 9'd0, 1'b1, ~sgn_pp[3], inv_pp[3][64:0], 1'b0, cin_pp[2], 4'd0};
        r4    = { 7'd0, 1'b1, ~sgn_pp[4], inv_pp[4][64:0], 1'b0, cin_pp[3], 6'd0};
        r5    = { 5'd0, 1'b1, ~sgn_pp[5], inv_pp[5][64:0], 1'b0, cin_pp[4], 8'd0};
        r6    = { 3'd0, 1'b1, ~sgn_pp[6], inv_pp[6][64:0], 1'b0, cin_pp[5], 10'd0};
        r7    = { 1'b0, 1'b1, ~sgn_pp[7], inv_pp[7][64:0], 1'b0, cin_pp[6], 12'd0};
        r8    = {pp8_val, 1'b0, cin_pp[7], 13'd0, c_shift_eff};
        cur_s = {16'd0, csa_s_eff};
        cur_c = {16'd0, csa_c_eff};

        s1a    = csa32_sum  (cur_s, cur_c, r8);
        c1a    = csa32_carry(cur_s[80:0], cur_c[80:0], r8[80:0]);
        s1b    = csa32_sum  (r0, r1, r2);
        c1b    = csa32_carry(r0[80:0], r1[80:0], r2[80:0]);
        s1c    = csa32_sum  (r3, r4, r5);
        c1c    = csa32_carry(r3[80:0], r4[80:0], r5[80:0]);

        s2a    = csa32_sum  (s1a, c1a, s1b);
        c2a    = csa32_carry(s1a[80:0], c1a[80:0], s1b[80:0]);
        s2b    = csa32_sum  (c1b, s1c, r6);
        c2b    = csa32_carry(c1b[80:0], s1c[80:0], r6[80:0]);

        s3a    = csa32_sum  (s2a, c2a, s2b);
        c3a    = csa32_carry(s2a[80:0], c2a[80:0], s2b[80:0]);
        s3b    = csa32_sum  (c2b, c1c, r7);
        c3b    = csa32_carry(c2b[80:0], c1c[80:0], r7[80:0]);

        s4a    = csa32_sum  (s3a, c3a, s3b);
        c4a    = csa32_carry(s3a[80:0], c3a[80:0], s3b[80:0]);

        mul_ns = csa32_sum  (s4a, c4a, c3b);
        mul_nc = csa32_carry(s4a[80:0], c4a[80:0], c3b[80:0]);

        mul_lo17 = {1'b0, mul_ns[15:0]} + {1'b0, mul_nc[15:0]};
      end
    end else begin : g_no_iter_fast_mul
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_booth_prev;
      assign unused_booth_prev = booth_prev_r;
      /* verilator lint_on UNUSEDSIGNAL */
      assign mul_ns   = 82'd0;
      assign mul_nc   = 82'd0;
      assign mul_lo17 = 17'd0;
    end
  endgenerate

  // ------------------------------------------------------ result arithmetic
  logic [63:0] out_sum, mul_w, div_w, res_calc, iter_res_c, res_data_raw_c;
  assign out_sum = add1_s[63:0];

  assign mul_w = (op_r == mosaic_pkg::MD_MUL)
                 ? (w_r ? {32'd0, prod_lo_r[63:32]} : prod_lo_r[63:0])
                 : (w_r ? {32'd0, out_sum[31:0]}    : out_sum);
  assign div_w = (!is_rem && div_zero_r)
                 ? (MutDiv0Zero ? 64'd0
                                : (w_r ? 64'h0000_0000_FFFF_FFFF
                                       : 64'hFFFF_FFFF_FFFF_FFFF))
                 : mask_w(out_sum, w_r);

  assign res_calc       = mask_w(is_mul ? mul_w : div_w, w_r);
  assign iter_res_c     = w_r ? sext32(res_calc[31:0]) : res_calc;
  assign res_data_raw_c = (PIPE_MUL_EN && m3_v_r) ? m3_res_r : iter_res_c;

`ifdef MOSAIC_MULDIV_MUTANT_UNSTABLE_RESULT
  assign res_data_o = res_data_raw_c ^ req_a_i;
`else
  assign res_data_o = res_data_raw_c;
`endif

  // ----------------------------------------------------------- counters & FSM
  logic [6:0]  iter_next_c;
  logic [31:0] cancel_inc_c, kill_inc_c;
  assign iter_next_c = iter_r + 7'd1;

  always_comb begin : ctr_delta_comb
    logic pk0, pk1, pk2;
    pk0 = PIPE_MUL_EN && m1_v_r && pipe_kill_eff[0];
    pk1 = PIPE_MUL_EN && m2_v_r && pipe_kill_eff[1];
    pk2 = PIPE_MUL_EN && m3_v_r && pipe_kill_eff[2];
    if (flush_cancel) begin
      cancel_inc_c = (state_r != ST_IDLE)
                     ? 32'd1
                     : ({30'd0, (PIPE_MUL_EN && m1_v_r)} +
                        {30'd0, (PIPE_MUL_EN && m2_v_r)} +
                        {30'd0, (PIPE_MUL_EN && m3_v_r)});
      kill_inc_c   = ((state_r == ST_DONE) || (PIPE_MUL_EN && m3_v_r)) ? 32'd1 : 32'd0;
    end else begin
      cancel_inc_c = {30'd0, pk0} + {30'd0, pk1} + {30'd0, pk2};
      kill_inc_c   = {31'd0, pk2};
    end
  end

  always_ff @(posedge clk_i) begin : md_state
    if (rst_i) begin
      state_r          <= ST_IDLE;
      iter_r           <= 7'd0;
      last_step_r      <= 1'b0;
      fast_mul_r       <= 1'b0;
      o_accepted_ctr   <= 32'd0;
      o_completed_ctr  <= 32'd0;
      o_cancelled_ctr  <= 32'd0;
      o_killed_res_ctr <= 32'd0;
    end else begin
      if (req_fire) begin
        o_accepted_ctr <= o_accepted_ctr + 32'd1;
      end
      if (res_fire) begin
        o_completed_ctr <= o_completed_ctr + 32'd1;
      end
      if (cancel_inc_c != 32'd0) begin
        o_cancelled_ctr <= o_cancelled_ctr + cancel_inc_c;
      end
      if (kill_inc_c != 32'd0) begin
        o_killed_res_ctr <= o_killed_res_ctr + kill_inc_c;
      end

      if (flush_cancel) begin
        state_r     <= ST_IDLE;
        iter_r      <= 7'd0;
        last_step_r <= 1'b0;
      end else begin
        case (state_r)
          // ------------------------------------------------------- accept
          ST_IDLE: begin
            if (iter_accept_c) begin
              op_r           <= req_op_i;
              w_r            <= acc_w;
              last_iter_r    <= acc_last_iter;
              last_step_r    <= 1'b0;
              fast_mul_r     <= (!PIPE_MUL_EN) && fast_mul_en_i;
              sig_b_r        <= acc_sig_b;
              booth_prev_r   <= 1'b0;
              c_shift_r      <= 1'b0;
              q_neg_r        <= acc_q_neg;
              r_neg_r        <= acc_r_neg;
              div_zero_r     <= acc_div_zero;
              id_rob_index_r <= req_rob_index_i;
              id_rob_gen_r   <= req_rob_gen_i;
              id_uop_index_r <= req_uop_index_i;
              op_a_r         <= acc_is_mul ? acc_mul_a : {1'b0, acc_b_mag};
              csa_s_r        <= 66'd0;
              csa_c_r        <= 66'd0;
              prod_lo_r      <= 64'd0;
              mplier_r       <= acc_is_mul ? acc_b_eff : acc_dsh;
              iter_r         <= 7'd0;
              state_r        <= acc_is_mul ? ST_MUL : ST_DIV;
`ifdef MOSAIC_FAST_MUL_MUTANT_EARLYOUT
              if (!PIPE_MUL_EN && fast_mul_en_i && acc_is_mul && ((acc_a_eff == 64'd0) || (acc_b_eff == 64'd0))) begin
                iter_r  <= acc_w ? 7'd2 : 7'd4;
                state_r <= ST_DONE;
              end
`endif
`ifdef MOSAIC_MULDIV_MUTANT_DATA_EARLYOUT
              if (acc_is_mul && ((acc_a_eff == 64'd0) || (acc_b_eff == 64'd0))) begin
                iter_r  <= acc_w ? 7'd32 : 7'd64;
                state_r <= ST_DONE;
              end
`endif
            end
          end

          // ---------------------------------------------------- multiply
          ST_MUL: begin
            if (!PIPE_MUL_EN && fast_mul_r) begin
              prod_lo_r    <= {mul_lo17[15:0], prod_lo_r[63:16]};
              c_shift_r    <= mul_lo17[16];
              csa_s_r      <= mul_ns[81:16];
              csa_c_r      <= mul_nc[81:16];
              booth_prev_r <= mplier_r[15];
              mplier_r     <= {16'd0, mplier_r[63:16]};
            end else begin
              // Legacy 1-bit DIEL mode reuses u_add1 with csa_c_r=0, c_shift_r=0
              prod_lo_r    <= {add1_s[0], prod_lo_r[63:1]};
              csa_s_r      <= add1_s[66:1];
              mplier_r     <= {1'b0, mplier_r[63:1]};
            end
            iter_r      <= iter_next_c;
            last_step_r <= (iter_next_c[5:0] == last_iter_r);
            if (last_step_r) begin
              state_r <= ST_DONE;
            end
          end

          // ------------------------------------------------------ divide
          // Clean iterative restoring divider sharing u_add1 (0 $div/$mod, DIEL)
          ST_DIV: begin
            csa_s_r     <= {2'b00, div_r1};
            prod_lo_r   <= {prod_lo_r[62:0], div_q1};
            mplier_r    <= {mplier_r[62:0], 1'b0};
            iter_r      <= iter_next_c;
            last_step_r <= (iter_next_c[5:0] == last_iter_r);
            if (last_step_r) begin
              state_r <= ST_DONE;
            end
          end

          // --------------------------------------------------------- hold
          ST_DONE: begin
            if (res_ready_i || MutDropUnready) begin
              if (!MutResStuck) begin
                state_r     <= ST_IDLE;
                iter_r      <= 7'd0;
                last_step_r <= 1'b0;
              end
            end
          end

          default: state_r <= ST_IDLE;
        endcase
      end
    end
  end

endmodule

`resetall
`default_nettype wire
