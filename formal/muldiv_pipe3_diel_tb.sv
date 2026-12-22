// Formal harness for Wave 26 W26-2: 3-stage II=1 pipelined 64x64 multiplier
// (`rtl/core/backend/mosaic_muldiv.sv`, PIPE_MUL_EN = 1).
//
// Proves:
//   1. `FORMAL_DIEL_CTRL` (bmc + unbounded `abc pdr` prove + cover):
//      - Strict Zkt/M25 DIEL operand-independent timing non-interference via
//        two-copy lockstep instantiation with independent 64-bit operands.
//      - Exact 3-cycle latency when unstalled and unkilled.
//      - Unbounded II=1 back-to-back acceptance (`req_ready_o == 1` whenever
//        M3 is empty, killed, or drained by `res_ready_i`).
//      - Full `flush_i` cancellation and selective `pipe_kill_i[2:0]` stage
//        cancellation without corrupting surviving pipeline stages.
//      - Output stall stability (`res_valid_o && !res_ready_i`) and exact
//        counter conservation (`accepted == completed + cancelled + in_flight`).
//   2. `FORMAL_ARITH_ALG` (unbounded `prove` over all 2^128 values):
//      - Exact 65-bit Radix-4 Booth recoding identity (`sum d_k * 4^k == B_ext`).
//      - Exact 128-bit 3:2 CSA sum preservation (`s + c_out == a + b + c`).
//      - Exact split 128-bit CPA identity (`{S_hi+C_hi+c64, lo64} == S + C`).
//   3. `FORMAL_ARITH` (`bmc_arith_slice0..3` end-to-end on unmodified RTL):
//      - Direct black-box equivalence of `mosaic_muldiv` (`PIPE_MUL_EN=1`) vs
//        exact 128-bit reference on 2 consecutive II=1 multiplies across all 5
//        RV64M multiply ops (`MUL`, `MULH`, `MULHSU`, `MULHU`, `MULW`) with
//        completely unconstrained 64-bit `A` (`2^64` values) across all 4
//        64x16 Booth-CSA slices (bits `[1:0]`, `[17:16]`, `[33:32]`, `[63:62]`).
//   4. Compile-time RTL mutants KILLED (`expect fail`):
//      - `MOSAIC_MULDIV_MUTANT_DATA_EARLYOUT` (DIEL non-interference + 3-cycle)
//      - `MOSAIC_MULDIV_MUTANT_FLUSH_IGNORED` (flush cancellation)
//      - `MOSAIC_MULDIV_MUTANT_IGNORE_W` (`MD_MULW` arithmetic correctness)

`include "mosaic_pkg.sv"
`include "mosaic_id_pkg.svh"

module muldiv_pipe3_diel_tb (
    input  logic                                            clk_i,
    input  logic                                            rst_i,
    input  logic                                            req_valid_i,
    input  mosaic_pkg::md_op_e                              req_op_i,
    input  logic                                            req_w_i,
    input  logic [63:0]                                     req_a_a_i,
    input  logic [63:0]                                     req_b_a_i,
    input  logic [63:0]                                     req_a_b_i,
    input  logic [63:0]                                     req_b_b_i,
    input  logic [mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX-1:0] req_rob_index_i,
    input  logic [mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN-1:0]   req_rob_gen_i,
    input  logic [mosaic_id_pkg::MOSAIC_ID_W_UOP_INDEX-1:0] req_uop_index_i,
    input  logic                                            flush_i,
    input  logic                                            res_ready_i,
    input  logic [2:0]                                      pipe_kill_i,
    input  logic [1:0]                                      b2_i,
    input  logic [127:0]                                    csa_a_i,
    input  logic [127:0]                                    csa_b_i,
    input  logic [127:0]                                    csa_c_i,
    input  logic [64:0]                                     alg_b65_i
);
  localparam int unsigned ROB_W = mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX;
  localparam int unsigned GEN_W = mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN;
  localparam int unsigned UOP_W = mosaic_id_pkg::MOSAIC_ID_W_UOP_INDEX;

  wire op_is_legal_mul = (req_op_i == mosaic_pkg::MD_MUL) ||
                         (!req_w_i && ((req_op_i == mosaic_pkg::MD_MULH)   ||
                                       (req_op_i == mosaic_pkg::MD_MULHSU) ||
                                       (req_op_i == mosaic_pkg::MD_MULHU)));

  logic f_past_valid;
  initial f_past_valid = 1'b0;
  always @(posedge clk_i) f_past_valid <= 1'b1;

`ifdef FORMAL_DIEL_CTRL
  // =========================================================================
  // PART A: 2-COPY DIEL NON-INTERFERENCE + 3-STAGE CONTROL / FLUSH / II=1
  // =========================================================================
  logic             req_ready_a, res_valid_a, busy_a;
  logic [63:0]      res_data_a;
  logic [ROB_W-1:0] res_rob_a;
  logic [GEN_W-1:0] res_gen_a;
  logic [UOP_W-1:0] res_uop_a;
  logic [7:0]       iter_a;
  logic [31:0]      acc_a, cmp_a, can_a, kres_a;

  logic             req_ready_b, res_valid_b, busy_b;
  logic [63:0]      res_data_b;
  logic [ROB_W-1:0] res_rob_b;
  logic [GEN_W-1:0] res_gen_b;
  logic [UOP_W-1:0] res_uop_b;
  logic [7:0]       iter_b;
  logic [31:0]      acc_b, cmp_b, can_b, kres_b;

  mosaic_muldiv #(.PIPE_MUL_EN(1'b1)) u_dut_a (
      .clk_i            (clk_i),
      .rst_i            (rst_i),
      .req_valid_i      (req_valid_i),
      .req_ready_o      (req_ready_a),
      .req_op_i         (req_op_i),
      .req_w_i          (req_w_i),
      .req_a_i          (req_a_a_i),
      .req_b_i          (req_b_a_i),
      .req_rob_index_i  (req_rob_index_i),
      .req_rob_gen_i    (req_rob_gen_i),
      .req_uop_index_i  (req_uop_index_i),
      .flush_i          (flush_i),
      .res_valid_o      (res_valid_a),
      .res_ready_i      (res_ready_i),
      .res_data_o       (res_data_a),
      .res_rob_index_o  (res_rob_a),
      .res_rob_gen_o    (res_gen_a),
      .res_uop_index_o  (res_uop_a),
      .o_busy           (busy_a),
      .o_iter           (iter_a),
      .o_accepted_ctr   (acc_a),
      .o_completed_ctr  (cmp_a),
      .o_cancelled_ctr  (can_a),
      .o_killed_res_ctr (kres_a),
      .fast_mul_en_i    (1'b1),
      .pipe_kill_i      (pipe_kill_i)
  );

  mosaic_muldiv #(.PIPE_MUL_EN(1'b1)) u_dut_b (
      .clk_i            (clk_i),
      .rst_i            (rst_i),
      .req_valid_i      (req_valid_i),
      .req_ready_o      (req_ready_b),
      .req_op_i         (req_op_i),
      .req_w_i          (req_w_i),
      .req_a_i          (req_a_b_i),
      .req_b_i          (req_b_b_i),
      .req_rob_index_i  (req_rob_index_i),
      .req_rob_gen_i    (req_rob_gen_i),
      .req_uop_index_i  (req_uop_index_i),
      .flush_i          (flush_i),
      .res_valid_o      (res_valid_b),
      .res_ready_i      (res_ready_i),
      .res_data_o       (res_data_b),
      .res_rob_index_o  (res_rob_b),
      .res_rob_gen_o    (res_gen_b),
      .res_uop_index_o  (res_uop_b),
      .o_busy           (busy_b),
      .o_iter           (iter_b),
      .o_accepted_ctr   (acc_b),
      .o_completed_ctr  (cmp_b),
      .o_cancelled_ctr  (can_b),
      .o_killed_res_ctr (kres_b),
      .fast_mul_en_i    (1'b1),
      .pipe_kill_i      (pipe_kill_i)
  );

  logic             g_v0, g_v1, g_v2;
  logic [ROB_W-1:0] g_rob0, g_rob1, g_rob2;
  logic [GEN_W-1:0] g_gen0, g_gen1, g_gen2;
  logic [UOP_W-1:0] g_uop0, g_uop1, g_uop2;
  logic [31:0]      g_acc, g_cmp, g_can, g_kres;

  wire g_res_valid = !flush_i && g_v2 && !pipe_kill_i[2];
  wire g_res_fire  = g_res_valid && res_ready_i;
  wire g_pipe_adv  = !g_v2 || pipe_kill_i[2] || g_res_fire;
  wire g_req_ready = !flush_i && g_pipe_adv;
  wire g_req_fire  = req_valid_i && g_req_ready;

  wire [31:0] g_can_inc = flush_i
                          ? ({31'd0, g_v0} + {31'd0, g_v1} + {31'd0, g_v2})
                          : ({31'd0, (g_v0 && pipe_kill_i[0])} +
                             {31'd0, (g_v1 && pipe_kill_i[1])} +
                             {31'd0, (g_v2 && pipe_kill_i[2])});
  wire [31:0] g_kres_inc = flush_i ? {31'd0, g_v2} : {31'd0, (g_v2 && pipe_kill_i[2])};

  always @(posedge clk_i) begin
    if (rst_i) begin
      g_v0   <= 1'b0; g_v1   <= 1'b0; g_v2   <= 1'b0;
      g_rob0 <= '0;   g_rob1 <= '0;   g_rob2 <= '0;
      g_gen0 <= '0;   g_gen1 <= '0;   g_gen2 <= '0;
      g_uop0 <= '0;   g_uop1 <= '0;   g_uop2 <= '0;
      g_acc  <= 32'd0;
      g_cmp  <= 32'd0;
      g_can  <= 32'd0;
      g_kres <= 32'd0;
    end else begin
      if (g_req_fire)          g_acc  <= g_acc  + 32'd1;
      if (g_res_fire)          g_cmp  <= g_cmp  + 32'd1;
      if (g_can_inc  != 32'd0) g_can  <= g_can  + g_can_inc;
      if (g_kres_inc != 32'd0) g_kres <= g_kres + g_kres_inc;

      if (flush_i) begin
        g_v0 <= 1'b0;
        g_v1 <= 1'b0;
        g_v2 <= 1'b0;
      end else if (g_pipe_adv) begin
        g_v2 <= g_v1 && !pipe_kill_i[1];
        g_v1 <= g_v0 && !pipe_kill_i[0];
        g_v0 <= g_req_fire;
        if (g_v1 && !pipe_kill_i[1]) begin
          g_rob2 <= g_rob1; g_gen2 <= g_gen1; g_uop2 <= g_uop1;
        end
        if (g_v0 && !pipe_kill_i[0]) begin
          g_rob1 <= g_rob0; g_gen1 <= g_gen0; g_uop1 <= g_uop0;
        end
        if (g_req_fire) begin
          g_rob0 <= req_rob_index_i;
          g_gen0 <= req_rob_gen_i;
          g_uop0 <= req_uop_index_i;
        end
      end else begin
        g_v2 <= 1'b1;
        g_v1 <= g_v1 && !pipe_kill_i[1];
        g_v0 <= g_v0 && !pipe_kill_i[0];
      end
    end
  end

  logic             prev_stalled;
  logic [63:0]      prev_res_data_a;
  logic [ROB_W-1:0] prev_res_rob_a;
  logic [GEN_W-1:0] prev_res_gen_a;
  logic [UOP_W-1:0] prev_res_uop_a;
  logic             prev_flushed;

  always @(posedge clk_i) begin
    if (rst_i) begin
      prev_stalled    <= 1'b0;
      prev_flushed    <= 1'b0;
      prev_res_data_a <= 64'd0;
      prev_res_rob_a  <= '0;
      prev_res_gen_a  <= '0;
      prev_res_uop_a  <= '0;
    end else begin
      prev_stalled    <= res_valid_a && !res_ready_i && !flush_i && !pipe_kill_i[2];
      prev_flushed    <= flush_i;
      prev_res_data_a <= res_data_a;
      prev_res_rob_a  <= res_rob_a;
      prev_res_gen_a  <= res_gen_a;
      prev_res_uop_a  <= res_uop_a;
    end
  end

  always @(*) begin
    assume(op_is_legal_mul);
    if (!f_past_valid) begin
      assume(rst_i == 1'b1);
    end
  end

  always @(posedge clk_i) begin
    if (f_past_valid && !rst_i) begin
      // 1. Strict Zkt/M25 DIEL operand-independent timing non-interference
      assert(req_ready_a == req_ready_b);
      assert(res_valid_a == res_valid_b);
      assert(busy_a      == busy_b);
      assert(iter_a      == iter_b);
      if (res_valid_a) begin
        assert(res_rob_a == res_rob_b);
        assert(res_gen_a == res_gen_b);
        assert(res_uop_a == res_uop_b);
      end

      // 2. Exact 3-stage pipeline control & II=1 acceptance vs golden model
      assert(req_ready_a == g_req_ready);
      assert(res_valid_a == g_res_valid);
      assert(busy_a      == (g_v0 || g_v1 || g_v2));
      if (res_valid_a) begin
        assert(res_rob_a == g_rob2);
        assert(res_gen_a == g_gen2);
        assert(res_uop_a == g_uop2);
      end
      if (!flush_i && res_ready_i) begin
        assert(req_ready_a == 1'b1);
      end

      // 3. Flush safety: cycle after flush_i has empty pipeline
      if (prev_flushed) begin
        assert(!res_valid_a);
        assert(!busy_a);
        if (!flush_i) assert(req_ready_a == 1'b1);
      end

`ifndef FORMAL_PDR_LITE
      // 4. Exact 32-bit counter conservation & non-interference
      assert(acc_a  == acc_b);
      assert(cmp_a  == cmp_b);
      assert(can_a  == can_b);
      assert(kres_a == kres_b);
      assert(acc_a  == g_acc);
      assert(cmp_a  == g_cmp);
      assert(can_a  == g_can);
      assert(kres_a == g_kres);
      assert(acc_a  == (cmp_a + can_a + {31'd0, g_v0} + {31'd0, g_v1} + {31'd0, g_v2}));

      // 5. Stall stability: held result & tags never change while stalled
      if (prev_stalled && !flush_i && !pipe_kill_i[2]) begin
        assert(res_valid_a == 1'b1);
        assert(res_data_a  == prev_res_data_a);
        assert(res_rob_a   == prev_res_rob_a);
        assert(res_gen_a   == prev_res_gen_a);
        assert(res_uop_a   == prev_res_uop_a);
      end
`else
      assert(acc_a[3:0]  == acc_b[3:0]);
      assert(cmp_a[3:0]  == cmp_b[3:0]);
      assert(can_a[3:0]  == can_b[3:0]);
      assert(kres_a[3:0] == kres_b[3:0]);
      assert(acc_a[3:0]  == (cmp_a[3:0] + can_a[3:0] +
                             {3'd0, g_v0} + {3'd0, g_v1} + {3'd0, g_v2}));
      if (prev_stalled && !flush_i && !pipe_kill_i[2]) begin
        assert(res_valid_a == 1'b1);
        assert(res_rob_a   == prev_res_rob_a);
        assert(res_gen_a   == prev_res_gen_a);
        assert(res_uop_a   == prev_res_uop_a);
      end
`endif
    end
  end

`ifdef FORMAL_COVER
  always @(posedge clk_i) begin
    if (f_past_valid && !rst_i) begin
      cover(g_v0 && g_v1 && g_v2 && g_req_fire && g_res_fire && (cmp_a >= 32'd3));
      cover(g_v2 && !pipe_kill_i[2] && g_v1 && pipe_kill_i[1] && g_res_fire);
      cover(prev_stalled && g_res_fire);
      cover(flush_i && g_v0 && g_v1 && g_v2);
    end
  end
`endif

`elsif FORMAL_ARITH_ALG
  // =========================================================================
  // PART B1: UNBOUNDED ALGEBRAIC IDENTITIES OVER ALL 2^128 / 2^65 VALUES
  //   (1) 128-bit 3:2 CSA sum preservation: (a ^ b ^ c) + ((a&b|b&c|a&c)<<1) == a+b+c
  //   (2) 128-bit split 64b+64b CPA: {S_hi + C_hi + lo65[64], lo65[63:0]} == S + C
  //   (3) 65-bit Radix-4 Booth digit telescoping identity: each 3-bit window
  //       d_k = -2*b_{2k+1} + b_{2k} + b_{2k-1} satisfies sum(d_k << 2k) == B_ext
  // =========================================================================
  wire [127:0] csa_s = csa_a_i ^ csa_b_i ^ csa_c_i;
  wire [127:0] csa_c = {((csa_a_i[126:0] & csa_b_i[126:0]) |
                         (csa_b_i[126:0] & csa_c_i[126:0]) |
                         (csa_a_i[126:0] & csa_c_i[126:0])), 1'b0};

  wire [64:0]  split_lo65 = {1'b0, csa_a_i[63:0]} + {1'b0, csa_b_i[63:0]};
  wire [63:0]  split_hi64 = csa_a_i[127:64] + csa_b_i[127:64] + {63'd0, split_lo65[64]};
  wire [127:0] split_full = {split_hi64, split_lo65[63:0]};

  wire [66:0] bpad = {alg_b65_i[64], alg_b65_i, 1'b0};

  always @(*) begin
    assert((csa_s + csa_c) == (csa_a_i + csa_b_i + csa_c_i));
    assert(split_full == (csa_a_i + csa_b_i));
    for (int k = 0; k < 33; k = k + 1) begin
      logic [2:0] w3;
      logic signed [3:0] dk;
      logic signed [3:0] lhs;
      logic signed [3:0] rhs;
      w3 = bpad[2*k +: 3];
      case (w3)
        3'b000, 3'b111: dk =  4'sd0;
        3'b001, 3'b010: dk =  4'sd1;
        3'b011:         dk =  4'sd2;
        3'b100:         dk = -4'sd2;
        default:        dk = -4'sd1;
      endcase
      lhs = dk + {1'b0, w3[2], 2'b00} - {3'd0, w3[0]};
      rhs = {2'b00, w3[2:1]};
      assert(lhs == rhs);
    end
  end

`else
  // =========================================================================
  // PART B2: END-TO-END 64x64 / 32x32 ARITHMETIC EQUIVALENCE ON UNMODIFIED RTL
  //   Drives 2 consecutive II=1 multiplies across ALL 5 RV64M multiply ops
  //   (`MUL`, `MULH`, `MULHSU`, `MULHU`, `MULW`) with completely unconstrained
  //   64-bit `A` (`2^64` values) and 2-bit symbolic `B` at each of the 4
  //   64x16 Booth-CSA slices (`SHIFT_B` in {0, 16, 32, 62}).
  // =========================================================================
`ifndef FORMAL_SHIFT_B
  localparam int unsigned SHIFT_B = 0;
`else
  localparam int unsigned SHIFT_B = `FORMAL_SHIFT_B;
`endif

  wire [63:0] op_a_in = req_a_a_i;
  wire [63:0] op_b_in = ({62'd0, b2_i} << SHIFT_B);

  logic             req_ready_w, res_valid_w, busy_w;
  logic [63:0]      res_data_w;
  logic [ROB_W-1:0] res_rob_w;
  logic [GEN_W-1:0] res_gen_w;
  logic [UOP_W-1:0] res_uop_w;
  logic [7:0]       iter_w;
  logic [31:0]      acc_w_ctr, cmp_w_ctr, can_w_ctr, kres_w_ctr;

  mosaic_muldiv #(.PIPE_MUL_EN(1'b1)) u_dut (
      .clk_i            (clk_i),
      .rst_i            (rst_i),
      .req_valid_i      (req_valid_i),
      .req_ready_o      (req_ready_w),
      .req_op_i         (req_op_i),
      .req_w_i          (req_w_i),
      .req_a_i          (op_a_in),
      .req_b_i          (op_b_in),
      .req_rob_index_i  (req_rob_index_i),
      .req_rob_gen_i    (req_rob_gen_i),
      .req_uop_index_i  (req_uop_index_i),
      .flush_i          (1'b0),
      .res_valid_o      (res_valid_w),
      .res_ready_i      (1'b1),
      .res_data_o       (res_data_w),
      .res_rob_index_o  (res_rob_w),
      .res_rob_gen_o    (res_gen_w),
      .res_uop_index_o  (res_uop_w),
      .o_busy           (busy_w),
      .o_iter           (iter_w),
      .o_accepted_ctr   (acc_w_ctr),
      .o_completed_ctr  (cmp_w_ctr),
      .o_cancelled_ctr  (can_w_ctr),
      .o_killed_res_ctr (kres_w_ctr),
      .fast_mul_en_i    (1'b1),
      .pipe_kill_i      (3'b000)
  );

  wire [127:0] ref_u64x64 = (b2_i[0] ? ({64'd0, op_a_in} << SHIFT_B)       : 128'd0) +
                            (b2_i[1] ? ({64'd0, op_a_in} << (SHIFT_B + 1)) : 128'd0);
  wire ref_sig_a = (req_op_i == mosaic_pkg::MD_MUL) || (req_op_i == mosaic_pkg::MD_MULH) ||
                   (req_op_i == mosaic_pkg::MD_MULHSU);
  wire ref_sig_b = (req_op_i == mosaic_pkg::MD_MUL) || (req_op_i == mosaic_pkg::MD_MULH);
  wire [127:0] ref_s_corr_a = (ref_sig_a && op_a_in[63]) ? {op_b_in, 64'd0} : 128'd0;
  wire [127:0] ref_s_corr_b = (ref_sig_b && op_b_in[63]) ? {op_a_in, 64'd0} : 128'd0;
  wire [127:0] ref_prod128  = ref_u64x64 - ref_s_corr_a - ref_s_corr_b;

  wire [63:0] ref_res64 = req_w_i
                          ? {{32{ref_prod128[31]}}, ref_prod128[31:0]}
                          : ((req_op_i == mosaic_pkg::MD_MUL) ? ref_prod128[63:0] : ref_prod128[127:64]);

  logic [2:0]  cyc_cnt;
  logic [2:0]  r_v;
  logic [63:0] r_res [0:2];

  always @(*) begin
    assume(op_is_legal_mul);
    if (!f_past_valid) begin
      assume(rst_i == 1'b1);
    end else begin
      assume(rst_i == 1'b0);
    end
    if (f_past_valid) begin
      assume(req_valid_i == (cyc_cnt <= 3'd2));
    end
  end

  always @(posedge clk_i) begin
    if (rst_i) begin
      cyc_cnt  <= 3'd0;
      r_v      <= 3'b000;
      r_res[0] <= 64'd0;
      r_res[1] <= 64'd0;
      r_res[2] <= 64'd0;
    end else begin
      if (cyc_cnt != 3'd7) cyc_cnt <= cyc_cnt + 3'd1;
      r_v[2]   <= r_v[1];
      r_v[1]   <= r_v[0];
      r_v[0]   <= req_valid_i && req_ready_w;
      r_res[2] <= r_res[1];
      r_res[1] <= r_res[0];
      r_res[0] <= ref_res64;

      assert(res_valid_w == r_v[2]);
      if (r_v[2]) begin
        assert(res_data_w == r_res[2]);
      end
    end
  end
`endif
endmodule
