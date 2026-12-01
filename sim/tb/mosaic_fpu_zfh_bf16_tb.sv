// ============================================================================
// mosaic_fpu_zfh_bf16_tb.sv -- Standalone Verilator self-checking testbench
// for Wave 13C-1 unified 3-stage pipelined FMA `mosaic_fpu` + `mosaic_fp_unit`
// covering FP64 (D), FP32 (S), Zfa, full Zfh (FP16), and Zfbfmin (BF16).
//
// Run via Verilator --binary --timing with -Ibuild/p3/rtl -Irtl/core -Irtl/common.
// ============================================================================

`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
/* verilator lint_off MODDUP */
`include "mosaic_cfg_pkg.svh"
`include "mosaic_id_pkg.svh"
`include "mosaic_pkg.sv"
`include "mosaic_uop_pkg.sv"
/* verilator lint_on MODDUP */
/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on UNUSEDPARAM */

module mosaic_fpu_zfh_bf16_tb #(
    parameter bit TB_PIPE_FMA      = 1'b1,
    parameter bit TB_PIPE_FMA_DEEP = 1'b0,
    parameter bit TB_FAST_DIV      = 1'b1
);

  localparam int unsigned LAT_FAST = TB_PIPE_FMA ? (TB_PIPE_FMA_DEEP ? 11 : 3) : 1;
  localparam int unsigned LAT_DIV  = TB_PIPE_FMA
                                     ? (TB_PIPE_FMA_DEEP ? (TB_FAST_DIV ? 34 : 70)
                                                         : (TB_FAST_DIV ? 30 : 66))
                                     : (TB_FAST_DIV ? 29 : 66);
  localparam int unsigned LAT_SQRT = TB_PIPE_FMA
                                     ? (TB_PIPE_FMA_DEEP ? (TB_FAST_DIV ? 35 : 63)
                                                         : (TB_FAST_DIV ? 31 : 59))
                                     : (TB_FAST_DIV ? 30 : 58);

  localparam logic [1:0] FMT_D    = 2'd0;
  localparam logic [1:0] FMT_S    = 2'd1;
  localparam logic [1:0] FMT_H    = 2'd2;
  localparam logic [1:0] FMT_BF16 = 2'd3;

  localparam logic [2:0] RM_RNE = 3'b000;
  localparam logic [2:0] RM_RTZ = 3'b001;
  localparam logic [2:0] RM_RDN = 3'b010;
  localparam logic [2:0] RM_RUP = 3'b011;
  localparam logic [2:0] RM_RMM = 3'b100;
  localparam logic [2:0] RM_DYN = 3'b111;

  localparam logic [4:0] FL_NONE = 5'b00000;
  localparam logic [4:0] FL_NX   = 5'b00001;
  localparam logic [4:0] FL_UF   = 5'b00010;
  localparam logic [4:0] FL_OF   = 5'b00100;
  localparam logic [4:0] FL_DZ   = 5'b01000;
  localparam logic [4:0] FL_NV   = 5'b10000;

  localparam logic [47:0] BOX_16 = 48'hFFFF_FFFF_FFFF;
  localparam logic [31:0] BOX_32 = 32'hFFFF_FFFF;

  localparam int unsigned TB_ROB_W  = mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX;
  localparam int unsigned TB_RGEN_W = mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN;
  localparam int unsigned TB_UOP_W  = mosaic_id_pkg::MOSAIC_ID_W_UOP_INDEX;
  localparam int unsigned TB_TAG_W  = mosaic_id_pkg::MOSAIC_ID_W_PRF_TAG;
  localparam int unsigned TB_IGEN_W = mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W;

  logic clk = 1'b0;
  logic rst = 1'b1;

  // --- DUT 1: mosaic_fpu (3-stage pipelined FMA + Radix-4 DIV/SQRT) ---
  logic                 fpu_req_valid = 1'b0;
  logic                 fpu_req_ready;
  mosaic_pkg::fp_op_e   fpu_req_op    = mosaic_pkg::FP_ADD;
  logic                 fpu_req_fmt   = 1'b0;
  logic [2:0]           fpu_req_rm    = RM_RNE;
  logic                 fpu_req_iw    = 1'b0;
  logic                 fpu_req_is    = 1'b0;
  logic [63:0]          fpu_req_a     = 64'd0;
  logic [63:0]          fpu_req_b     = 64'd0;
  logic [63:0]          fpu_req_c     = 64'd0;
  logic [TB_ROB_W-1:0]  fpu_req_rob   = '0;
  logic [TB_RGEN_W-1:0] fpu_req_rgen  = '0;
  logic [TB_UOP_W-1:0]  fpu_req_uop   = '0;
  logic                 fpu_flush     = 1'b0;
  logic                 fpu_res_valid;
  logic                 fpu_res_ready = 1'b1;
  logic [63:0]          fpu_res_data;
  logic [4:0]           fpu_res_fflags;
  logic [TB_ROB_W-1:0]  fpu_res_rob;
  logic [TB_RGEN_W-1:0] fpu_res_rgen;
  logic [TB_UOP_W-1:0]  fpu_res_uop;
  logic                 fpu_busy;
  logic [7:0]           fpu_latency;
  logic [31:0]          fpu_acc_ctr, fpu_cmp_ctr, fpu_can_ctr, fpu_kil_ctr;
  logic                 fpu_ext_en    = 1'b0;
  logic [1:0]           fpu_ext_fmt   = FMT_D;

  /* verilator lint_off PINCONNECTEMPTY */
  mosaic_fpu #(
      .FAST_DIV_SQRT (TB_FAST_DIV),
      .PIPE_FMA      (TB_PIPE_FMA),
      .PIPE_FMA_DEEP (TB_PIPE_FMA_DEEP)
  ) u_fpu_pipe (
      .clk_i            (clk),
      .rst_i            (rst),
      .req_valid_i      (fpu_req_valid),
      .req_ready_o      (fpu_req_ready),
      .req_op_i         (fpu_req_op),
      .req_fmt_i        (fpu_req_fmt),
      .req_rm_i         (fpu_req_rm),
      .req_iw_i         (fpu_req_iw),
      .req_is_i         (fpu_req_is),
      .req_a_i          (fpu_req_a),
      .req_b_i          (fpu_req_b),
      .req_c_i          (fpu_req_c),
      .req_rob_index_i  (fpu_req_rob),
      .req_rob_gen_i    (fpu_req_rgen),
      .req_uop_index_i  (fpu_req_uop),
      .flush_i          (fpu_flush),
      .res_valid_o      (fpu_res_valid),
      .res_ready_i      (fpu_res_ready),
      .res_data_o       (fpu_res_data),
      .res_fflags_o     (fpu_res_fflags),
      .res_rob_index_o  (fpu_res_rob),
      .res_rob_gen_o    (fpu_res_rgen),
      .res_uop_index_o  (fpu_res_uop),
      .o_busy           (fpu_busy),
      .o_latency_o      (fpu_latency),
      .o_iter           (),
      .o_accepted_ctr   (fpu_acc_ctr),
      .o_completed_ctr  (fpu_cmp_ctr),
      .o_cancelled_ctr  (fpu_can_ctr),
      .o_killed_res_ctr (fpu_kil_ctr),
      .fast_div_en_i    (1'b1),
      .req_fmt_ext_en_i (fpu_ext_en),
      .req_fmt_ext_i    (fpu_ext_fmt)
  );

  // --- DUT 2: mosaic_fp_unit (NaN-boxing + dynamic frm + pipelined FMA) ---
  logic                      u_req_valid  = 1'b0;
  logic                      u_req_ready;
  mosaic_pkg::fp_op_e        u_req_op     = mosaic_pkg::FP_ADD;
  logic                      u_req_fmt    = 1'b0;
  logic [2:0]                u_req_rm     = RM_RNE;
  logic                      u_req_dst_fp = 1'b1;
  logic                      u_req_s1_fp  = 1'b1;
  logic                      u_req_s2_fp  = 1'b1;
  logic [63:0]               u_req_a      = 64'd0;
  logic [63:0]               u_req_b      = 64'd0;
  logic [63:0]               u_req_c      = 64'd0;
  logic [2:0]                u_frm        = RM_RNE;
  logic                      u_ext_en     = 1'b0;
  logic [1:0]                u_ext_fmt    = FMT_D;
  /* verilator lint_off UNUSEDSIGNAL */
  mosaic_uop_pkg::wb_event_t u_wb_ev;
  /* verilator lint_on UNUSEDSIGNAL */
  logic                      u_wb_valid;
  logic [4:0]                u_wb_fflags;

  mosaic_fp_unit #(
      .HART_ID       (0),
      .FAST_DIV_SQRT (1'b1),
      .PIPE_FMA      (1'b1)
  ) u_fp_unit (
      .clk              (clk),
      .rst              (rst),
      .req_valid        (u_req_valid),
      .req_ready        (u_req_ready),
      .req_op           (u_req_op),
      .req_fmt          (u_req_fmt),
      .req_rm           (u_req_rm),
      .req_dst_fp       (u_req_dst_fp),
      .req_src1_fp      (u_req_s1_fp),
      .req_src2_fp      (u_req_s2_fp),
      .req_iw           (1'b0),
      .req_is           (1'b0),
      .req_a            (u_req_a),
      .req_b            (u_req_b),
      .req_c            (u_req_c),
      .req_rob_index    ({TB_ROB_W{1'b0}}),
      .req_rob_gen      ({TB_RGEN_W{1'b0}}),
      .req_uop_index    ({TB_UOP_W{1'b0}}),
      .req_dst_tag      ({{(TB_TAG_W-1){1'b0}}, 1'b1}),
      .req_dst_gen      ({TB_IGEN_W{1'b0}}),
      .frm_i            (u_frm),
      .flush_i          (1'b0),
      .wb_ev            (u_wb_ev),
      .wb_valid         (u_wb_valid),
      .wb_ready         (1'b1),
      .wb_fflags        (u_wb_fflags),
      .wb_modifies_fs   (),
      .o_busy           (),
      .o_issue_ctr      (),
      .o_commit_ctr     (),
      .o_flags_ctr      (),
      .fast_div_en_i    (1'b1),
      .req_fmt_ext_en_i (u_ext_en),
      .req_fmt_ext_i    (u_ext_fmt)
  );
  /* verilator lint_on PINCONNECTEMPTY */

  int unsigned checks = 0;
  int unsigned fails  = 0;

  task automatic tick();
    begin
      #5; clk = 1'b1;
      #5; clk = 1'b0;
    end
  endtask

  task automatic check_fpu(
      input string              name,
      input mosaic_pkg::fp_op_e op,
      input logic               fmt,
      input logic               ext_en,
      input logic [1:0]         ext_fmt,
      input logic [2:0]         rm,
      input logic               iw,
      input logic               is_s,
      input logic [63:0]        a,
      input logic [63:0]        b,
      input logic [63:0]        c,
      input logic [63:0]        exp_bits,
      input logic [4:0]         exp_flags,
      input int unsigned        exp_lat_in
  );
    int unsigned cyc;
    int unsigned exp_lat;
    logic [7:0]  decl_lat;
    begin
      exp_lat = (exp_lat_in == 30) ? LAT_DIV : ((exp_lat_in == 31) ? LAT_SQRT : LAT_FAST);
      fpu_req_valid = 1'b1;
      fpu_req_op    = op;
      fpu_req_fmt   = fmt;
      fpu_ext_en    = ext_en;
      fpu_ext_fmt   = ext_fmt;
      fpu_req_rm    = rm;
      fpu_req_iw    = iw;
      fpu_req_is    = is_s;
      fpu_req_a     = a;
      fpu_req_b     = b;
      fpu_req_c     = c;
      fpu_req_rob   = TB_ROB_W'(checks + 1);
      fpu_req_rgen  = TB_RGEN_W'((checks >> 1) + 1);
      fpu_req_uop   = TB_UOP_W'(checks + 2);
      fpu_res_ready = 1'b1;
      fpu_flush     = 1'b0;
      #1;
      if (!fpu_req_ready) begin
        $display("FAIL [%s]: req_ready=0 while idle", name);
        fails = fails + 1;
      end
      tick();
      fpu_req_valid = 1'b0;
      decl_lat      = fpu_latency;
      cyc           = 1;
      while (!fpu_res_valid && cyc < 100) begin
        tick();
        cyc = cyc + 1;
      end
      checks = checks + 1;
      if (!fpu_res_valid) begin
        $display("FAIL [%s]: timeout waiting for res_valid", name);
        fails = fails + 1;
      end else begin
        if (fpu_res_data !== exp_bits || fpu_res_fflags !== exp_flags ||
            cyc !== exp_lat || int'(decl_lat) !== exp_lat ||
            fpu_res_rob !== fpu_req_rob || fpu_res_rgen !== fpu_req_rgen ||
            fpu_res_uop !== fpu_req_uop) begin
          $display("FAIL [%s]: got data=%016h flags=%05b lat=%0d(decl=%0d) exp data=%016h flags=%05b lat=%0d",
                   name, fpu_res_data, fpu_res_fflags, cyc, decl_lat,
                   exp_bits, exp_flags, exp_lat);
          fails = fails + 1;
        end
        tick(); // consume result
      end
      if (fpu_acc_ctr !== (fpu_cmp_ctr + fpu_can_ctr + {31'd0, fpu_busy})) begin
        $display("FAIL [%s]: conservation acc=%0d cmp=%0d can=%0d busy=%0d",
                 name, fpu_acc_ctr, fpu_cmp_ctr, fpu_can_ctr, fpu_busy);
        fails = fails + 1;
      end
    end
  endtask

  task automatic check_unit(
      input string              name,
      input mosaic_pkg::fp_op_e op,
      input logic               fmt,
      input logic               ext_en,
      input logic [1:0]         ext_fmt,
      input logic [2:0]         rm,
      input logic [2:0]         frm_v,
      input logic               dst_fp,
      input logic               s1_fp,
      input logic               s2_fp,
      input logic [63:0]        a,
      input logic [63:0]        b,
      input logic [63:0]        c,
      input logic [63:0]        exp_val,
      input logic [4:0]         exp_flags
  );
    int unsigned cyc;
    begin
      u_req_valid  = 1'b1;
      u_req_op     = op;
      u_req_fmt    = fmt;
      u_ext_en     = ext_en;
      u_ext_fmt    = ext_fmt;
      u_req_rm     = rm;
      u_frm        = frm_v;
      u_req_dst_fp = dst_fp;
      u_req_s1_fp  = s1_fp;
      u_req_s2_fp  = s2_fp;
      u_req_a      = a;
      u_req_b      = b;
      u_req_c      = c;
      #1;
      if (!u_req_ready) begin
        $display("FAIL [%s]: unit req_ready=0", name);
        fails = fails + 1;
      end
      tick();
      u_req_valid = 1'b0;
      cyc = 1;
      while (!u_wb_valid && cyc < 100) begin
        tick();
        cyc = cyc + 1;
      end
      checks = checks + 1;
      if (!u_wb_valid || u_wb_ev.value !== exp_val || u_wb_fflags !== exp_flags) begin
        $display("FAIL [%s]: unit got val=%016h flags=%05b exp val=%016h flags=%05b",
                 name, u_wb_ev.value, u_wb_fflags, exp_val, exp_flags);
        fails = fails + 1;
      end
      tick();
    end
  endtask

  initial begin
    // Reset
    rst = 1'b1;
    repeat (4) tick();
    rst = 1'b0;
    tick();

    // ========================================================================
    // 1. Zfh (FP16) Arithmetic, Ties across ALL 5 rounding modes, Single-Round FMA
    // ========================================================================
    // Even tie: 1.0 (0x3C00) + 2^-11 (0x1000) -> exact midpoint between 0x3C00 and 0x3C01
    check_fpu("zfh.add.tie_even.rne", mosaic_pkg::FP_ADD, 1'b0, 1'b1, FMT_H, RM_RNE, 1'b0, 1'b0, 64'h3C00, 64'h1000, 64'd0, 64'h3C00, FL_NX, 3);
    check_fpu("zfh.add.tie_even.rtz", mosaic_pkg::FP_ADD, 1'b0, 1'b1, FMT_H, RM_RTZ, 1'b0, 1'b0, 64'h3C00, 64'h1000, 64'd0, 64'h3C00, FL_NX, 3);
    check_fpu("zfh.add.tie_even.rdn", mosaic_pkg::FP_ADD, 1'b0, 1'b1, FMT_H, RM_RDN, 1'b0, 1'b0, 64'h3C00, 64'h1000, 64'd0, 64'h3C00, FL_NX, 3);
    check_fpu("zfh.add.tie_even.rup", mosaic_pkg::FP_ADD, 1'b0, 1'b1, FMT_H, RM_RUP, 1'b0, 1'b0, 64'h3C00, 64'h1000, 64'd0, 64'h3C01, FL_NX, 3);
    check_fpu("zfh.add.tie_even.rmm", mosaic_pkg::FP_ADD, 1'b0, 1'b1, FMT_H, RM_RMM, 1'b0, 1'b0, 64'h3C00, 64'h1000, 64'd0, 64'h3C01, FL_NX, 3);

    // Odd tie: (1+2^-10) (0x3C01) + 2^-11 (0x1000) -> RNE rounds up to even 0x3C02
    check_fpu("zfh.add.tie_odd.rne",  mosaic_pkg::FP_ADD, 1'b0, 1'b1, FMT_H, RM_RNE, 1'b0, 1'b0, 64'h3C01, 64'h1000, 64'd0, 64'h3C02, FL_NX, 3);
    check_fpu("zfh.add.tie_odd.rtz",  mosaic_pkg::FP_ADD, 1'b0, 1'b1, FMT_H, RM_RTZ, 1'b0, 1'b0, 64'h3C01, 64'h1000, 64'd0, 64'h3C01, FL_NX, 3);
    check_fpu("zfh.add.tie_odd.rdn",  mosaic_pkg::FP_ADD, 1'b0, 1'b1, FMT_H, RM_RDN, 1'b0, 1'b0, 64'h3C01, 64'h1000, 64'd0, 64'h3C01, FL_NX, 3);
    check_fpu("zfh.add.tie_odd.rup",  mosaic_pkg::FP_ADD, 1'b0, 1'b1, FMT_H, RM_RUP, 1'b0, 1'b0, 64'h3C01, 64'h1000, 64'd0, 64'h3C02, FL_NX, 3);
    check_fpu("zfh.add.tie_odd.rmm",  mosaic_pkg::FP_ADD, 1'b0, 1'b1, FMT_H, RM_RMM, 1'b0, 1'b0, 64'h3C01, 64'h1000, 64'd0, 64'h3C02, FL_NX, 3);

    // Negative tie: -1.0 (0xBC00) - 2^-11 (0x1000)
    check_fpu("zfh.sub.ntie.rne",     mosaic_pkg::FP_SUB, 1'b0, 1'b1, FMT_H, RM_RNE, 1'b0, 1'b0, 64'hBC00, 64'h1000, 64'd0, 64'hBC00, FL_NX, 3);
    check_fpu("zfh.sub.ntie.rdn",     mosaic_pkg::FP_SUB, 1'b0, 1'b1, FMT_H, RM_RDN, 1'b0, 1'b0, 64'hBC00, 64'h1000, 64'd0, 64'hBC01, FL_NX, 3);
    check_fpu("zfh.sub.ntie.rup",     mosaic_pkg::FP_SUB, 1'b0, 1'b1, FMT_H, RM_RUP, 1'b0, 1'b0, 64'hBC00, 64'h1000, 64'd0, 64'hBC00, FL_NX, 3);
    check_fpu("zfh.sub.ntie.rmm",     mosaic_pkg::FP_SUB, 1'b0, 1'b1, FMT_H, RM_RMM, 1'b0, 1'b0, 64'hBC00, 64'h1000, 64'd0, 64'hBC01, FL_NX, 3);

    // Single-rounding FMA proof in FP16:
    //   a = 1 + 2^-10 (0x3C01), b = 1 - 2^-10 (0x3BFE), c = -1.0 (0xBC00).
    //   Exact a*b - 1 = -2^-20 = -16 * 2^-24 = 0x8010 (exact subnormal, NO flags!).
    check_fpu("zfh.fma.single_round", mosaic_pkg::FP_MADD_H, 1'b0, 1'b0, FMT_D, RM_RNE, 1'b0, 1'b0, 64'h3C01, 64'h3BFE, 64'hBC00, 64'h8010, FL_NONE, 3);
    check_fpu("zfh.fma.ext_fmt",      mosaic_pkg::FP_MADD,   1'b0, 1'b1, FMT_H, RM_RNE, 1'b0, 1'b0, 64'h3C01, 64'h3BFE, 64'hBC00, 64'h8010, FL_NONE, 3);
    check_fpu("zfh.fnmadd.0inf_qnan", mosaic_pkg::FP_NMADD,  1'b0, 1'b1, FMT_H, RM_RNE, 1'b0, 1'b0, 64'h0000, 64'h7C00, 64'h7E00, 64'h7E00, FL_NV, 3);

    // FP16 subnormal & tininess-after-rounding:
    //   0x03FF (max subnormal = (1 - 2^-10)*2^-14) * (1 + 2^-10 = 0x3C01)
    //   = (1 - 2^-20)*2^-14 -> in RNE/RUP/RMM rounds up to min normal 0x0400 -> NX ONLY (UF=0)!
    //   In RTZ/RDN stays 0x03FF -> UF|NX!
    check_fpu("zfh.mul.tiny_after.rne", mosaic_pkg::FP_MUL, 1'b0, 1'b1, FMT_H, RM_RNE, 1'b0, 1'b0, 64'h03FF, 64'h3C01, 64'd0, 64'h0400, FL_NX, 3);
    check_fpu("zfh.mul.tiny_after.rtz", mosaic_pkg::FP_MUL, 1'b0, 1'b1, FMT_H, RM_RTZ, 1'b0, 1'b0, 64'h03FF, 64'h3C01, 64'd0, 64'h03FF, FL_UF | FL_NX, 3);
    check_fpu("zfh.mul.underflow.rne",  mosaic_pkg::FP_MUL, 1'b0, 1'b1, FMT_H, RM_RNE, 1'b0, 1'b0, 64'h0001, 64'h0001, 64'd0, 64'h0000, FL_UF | FL_NX, 3);
    check_fpu("zfh.mul.underflow.rup",  mosaic_pkg::FP_MUL, 1'b0, 1'b1, FMT_H, RM_RUP, 1'b0, 1'b0, 64'h0001, 64'h0001, 64'd0, 64'h0001, FL_UF | FL_NX, 3);

    // FP16 overflow across all 5 modes: 0x7BFF + 0x7BFF
    check_fpu("zfh.add.ovf.rne", mosaic_pkg::FP_ADD, 1'b0, 1'b1, FMT_H, RM_RNE, 1'b0, 1'b0, 64'h7BFF, 64'h7BFF, 64'd0, 64'h7C00, FL_OF | FL_NX, 3);
    check_fpu("zfh.add.ovf.rtz", mosaic_pkg::FP_ADD, 1'b0, 1'b1, FMT_H, RM_RTZ, 1'b0, 1'b0, 64'h7BFF, 64'h7BFF, 64'd0, 64'h7BFF, FL_OF | FL_NX, 3);
    check_fpu("zfh.add.ovf.rdn", mosaic_pkg::FP_ADD, 1'b0, 1'b1, FMT_H, RM_RDN, 1'b0, 1'b0, 64'h7BFF, 64'h7BFF, 64'd0, 64'h7BFF, FL_OF | FL_NX, 3);
    check_fpu("zfh.add.ovf.rup", mosaic_pkg::FP_ADD, 1'b0, 1'b1, FMT_H, RM_RUP, 1'b0, 1'b0, 64'h7BFF, 64'h7BFF, 64'd0, 64'h7C00, FL_OF | FL_NX, 3);
    check_fpu("zfh.add.ovf.rmm", mosaic_pkg::FP_ADD, 1'b0, 1'b1, FMT_H, RM_RMM, 1'b0, 1'b0, 64'h7BFF, 64'h7BFF, 64'd0, 64'h7C00, FL_OF | FL_NX, 3);

    // FP16 signed zeros & inf - inf
    check_fpu("zfh.add.cancel.rne", mosaic_pkg::FP_ADD, 1'b0, 1'b1, FMT_H, RM_RNE, 1'b0, 1'b0, 64'h3C00, 64'hBC00, 64'd0, 64'h0000, FL_NONE, 3);
    check_fpu("zfh.add.cancel.rdn", mosaic_pkg::FP_ADD, 1'b0, 1'b1, FMT_H, RM_RDN, 1'b0, 1'b0, 64'h3C00, 64'hBC00, 64'd0, 64'h8000, FL_NONE, 3);
    check_fpu("zfh.add.inf_ninf",   mosaic_pkg::FP_ADD, 1'b0, 1'b1, FMT_H, RM_RNE, 1'b0, 1'b0, 64'h7C00, 64'hFC00, 64'd0, 64'h7E00, FL_NV,   3);

    // FP16 Radix-4 DIV (30 cyc) & SQRT (31 cyc)
    check_fpu("zfh.div.1_3.rne",  mosaic_pkg::FP_DIV,    1'b0, 1'b1, FMT_H, RM_RNE, 1'b0, 1'b0, 64'h3C00, 64'h4200, 64'd0, 64'h3555, FL_NX,   30);
    check_fpu("zfh.div.1_3.rup",  mosaic_pkg::FP_DIV,    1'b0, 1'b1, FMT_H, RM_RUP, 1'b0, 1'b0, 64'h3C00, 64'h4200, 64'd0, 64'h3556, FL_NX,   30);
    check_fpu("zfh.div.dz",       mosaic_pkg::FP_DIV_H,  1'b0, 1'b0, FMT_D, RM_RNE, 1'b0, 1'b0, 64'h3C00, 64'h0000, 64'd0, 64'h7C00, FL_DZ,   30);
    check_fpu("zfh.sqrt.2.rne",   mosaic_pkg::FP_SQRT,   1'b0, 1'b1, FMT_H, RM_RNE, 1'b0, 1'b0, 64'h4000, 64'd0,    64'd0, 64'h3DA8, FL_NX,   31);
    check_fpu("zfh.sqrt.2.rup",   mosaic_pkg::FP_SQRT,   1'b0, 1'b1, FMT_H, RM_RUP, 1'b0, 1'b0, 64'h4000, 64'd0,    64'd0, 64'h3DA9, FL_NX,   31);
    check_fpu("zfh.sqrt.sub_ex",  mosaic_pkg::FP_SQRT_H, 1'b0, 1'b0, FMT_D, RM_RNE, 1'b0, 1'b0, 64'h0004, 64'd0,    64'd0, 64'h1000, FL_NONE, 31);
    check_fpu("zfh.sqrt.neg",     mosaic_pkg::FP_SQRT,   1'b0, 1'b1, FMT_H, RM_RNE, 1'b0, 1'b0, 64'hBC00, 64'd0,    64'd0, 64'h7E00, FL_NV,   31);
    check_fpu("zfh.sqrt.nzero",   mosaic_pkg::FP_SQRT,   1'b0, 1'b1, FMT_H, RM_RNE, 1'b0, 1'b0, 64'h8000, 64'd0,    64'd0, 64'h8000, FL_NONE, 31);

    // FP16 Cmp / MinMax / Class / Sgnj / Cvt / Zfa-Zfh (uniform 3-cyc II=1 pipe)
    check_fpu("zfh.flt.nz_pz",    mosaic_pkg::FP_CMP_LT,  1'b0, 1'b1, FMT_H, RM_RNE, 1'b0, 1'b0, 64'h8000, 64'h0000, 64'd0, 64'd0, FL_NONE, 3);
    check_fpu("zfh.feq.nz_pz",    mosaic_pkg::FP_CMP_EQ,  1'b0, 1'b1, FMT_H, RM_RNE, 1'b0, 1'b0, 64'h8000, 64'h0000, 64'd0, 64'd1, FL_NONE, 3);
    check_fpu("zfh.flt.n1_n1",    mosaic_pkg::FP_CMP_LT,  1'b0, 1'b1, FMT_H, RM_RNE, 1'b0, 1'b0, 64'hBC00, 64'hBC00, 64'd0, 64'd0, FL_NONE, 3);
    check_fpu("zfh.fleq.qnan",    mosaic_pkg::FP_CMP_LEQ, 1'b0, 1'b1, FMT_H, RM_RNE, 1'b0, 1'b0, 64'h7E00, 64'h3C00, 64'd0, 64'd0, FL_NONE, 3);
    check_fpu("zfh.fmin.nz_pz",   mosaic_pkg::FP_MIN,     1'b0, 1'b1, FMT_H, RM_RNE, 1'b0, 1'b0, 64'h0000, 64'h8000, 64'd0, 64'h8000, FL_NONE, 3);
    check_fpu("zfh.fminm.qnan",   mosaic_pkg::FP_MINM,    1'b0, 1'b1, FMT_H, RM_RNE, 1'b0, 1'b0, 64'h7E00, 64'h3C00, 64'd0, 64'h7E00, FL_NONE, 3);
    check_fpu("zfh.class.nsub",   mosaic_pkg::FP_CLASS,   1'b0, 1'b1, FMT_H, RM_RNE, 1'b0, 1'b0, 64'h8001, 64'd0,    64'd0, 64'h0004, FL_NONE, 3);
    check_fpu("zfh.class.snan",   mosaic_pkg::FP_CLASS,   1'b0, 1'b1, FMT_H, RM_RNE, 1'b0, 1'b0, 64'h7C01, 64'd0,    64'd0, 64'h0100, FL_NONE, 3);
    check_fpu("zfh.sgnjn",        mosaic_pkg::FP_SGNJN,   1'b0, 1'b1, FMT_H, RM_RNE, 1'b0, 1'b0, 64'h3C00, 64'h3C00, 64'd0, 64'hBC00, FL_NONE, 3);
    check_fpu("zfh.cvt.w.h.rne",  mosaic_pkg::FP_CVT_FI,  1'b0, 1'b1, FMT_H, RM_RNE, 1'b0, 1'b1, 64'h3E00, 64'd0,    64'd0, 64'd2, FL_NX, 3);
    check_fpu("zfh.cvt.w.h.rtz",  mosaic_pkg::FP_CVT_FI,  1'b0, 1'b1, FMT_H, RM_RTZ, 1'b0, 1'b1, 64'hBE00, 64'd0,    64'd0, 64'hFFFF_FFFF_FFFF_FFFF, FL_NX, 3);
    check_fpu("zfh.cvt.h.w.ovf",  mosaic_pkg::FP_CVT_IF,  1'b0, 1'b1, FMT_H, RM_RNE, 1'b0, 1'b1, 64'd65536, 64'd0,   64'd0, 64'h7C00, FL_OF | FL_NX, 3);
    check_fpu("zfh.cvt.h.w.rtz",  mosaic_pkg::FP_CVT_IF,  1'b0, 1'b1, FMT_H, RM_RTZ, 1'b0, 1'b1, 64'd65536, 64'd0,   64'd0, 64'h7BFF, FL_OF | FL_NX, 3);
    check_fpu("zfh.fli.h.29",     mosaic_pkg::FP_FLI,     1'b0, 1'b1, FMT_H, RM_RNE, 1'b0, 1'b0, 64'd29,  64'd0,    64'd0, 64'h7C00, FL_NONE, 3);
    check_fpu("zfh.fround.h",     mosaic_pkg::FP_ROUND,   1'b0, 1'b1, FMT_H, RM_RNE, 1'b0, 1'b0, 64'h3E00, 64'd0,    64'd0, 64'h4000, FL_NONE, 3);
    check_fpu("zfh.froundnx.h",   mosaic_pkg::FP_ROUNDNX, 1'b0, 1'b1, FMT_H, RM_RNE, 1'b0, 1'b0, 64'h3E00, 64'd0,    64'd0, 64'h4000, FL_NX,   3);

    // ========================================================================
    // 2. Zfbfmin (BF16): fcvt.s.bf16 & fcvt.bf16.s across all 5 modes & edges
    // ========================================================================
    // fcvt.s.bf16 (via FP_CVT_S_H & FP_CVT_SF with ext_fmt = BF16)
    check_fpu("bf16.to_s.one",    mosaic_pkg::FP_CVT_S_H, 1'b0, 1'b1, FMT_BF16, RM_RNE, 1'b0, 1'b0, 64'h3F80, 64'd0, 64'd0, 64'h3F80_0000, FL_NONE, 3);
    check_fpu("bf16.to_s.sub",    mosaic_pkg::FP_CVT_SF,  1'b0, 1'b1, FMT_BF16, RM_RNE, 1'b0, 1'b0, 64'h0001, 64'd0, 64'd0, 64'h0001_0000, FL_NONE, 3);
    check_fpu("bf16.to_s.nsub",   mosaic_pkg::FP_CVT_S_H, 1'b0, 1'b1, FMT_BF16, RM_RNE, 1'b0, 1'b0, 64'h807F, 64'd0, 64'd0, 64'h807F_0000, FL_NONE, 3);
    check_fpu("bf16.to_s.nzero",  mosaic_pkg::FP_CVT_S_H, 1'b0, 1'b1, FMT_BF16, RM_RNE, 1'b0, 1'b0, 64'h8000, 64'd0, 64'd0, 64'h8000_0000, FL_NONE, 3);
    check_fpu("bf16.to_s.ninf",   mosaic_pkg::FP_CVT_S_H, 1'b0, 1'b1, FMT_BF16, RM_RNE, 1'b0, 1'b0, 64'hFF80, 64'd0, 64'd0, 64'hFF80_0000, FL_NONE, 3);
    check_fpu("bf16.to_s.qnan",   mosaic_pkg::FP_CVT_S_H, 1'b0, 1'b1, FMT_BF16, RM_RNE, 1'b0, 1'b0, 64'h7FC1, 64'd0, 64'd0, 64'h7FC0_0000, FL_NONE, 3);
    check_fpu("bf16.to_s.snan",   mosaic_pkg::FP_CVT_S_H, 1'b0, 1'b1, FMT_BF16, RM_RNE, 1'b0, 1'b0, 64'h7F81, 64'd0, 64'd0, 64'h7FC0_0000, FL_NV,   3);

    // fcvt.bf16.s: exact ties (even & odd LSB, pos & neg) across all 5 rounding modes
    check_fpu("bf16.from_s.etie.rne", mosaic_pkg::FP_CVT_H_S, 1'b0, 1'b1, FMT_BF16, RM_RNE, 1'b0, 1'b0, 64'h3F80_8000, 64'd0, 64'd0, 64'h3F80, FL_NX, 3);
    check_fpu("bf16.from_s.etie.rtz", mosaic_pkg::FP_CVT_H_S, 1'b0, 1'b1, FMT_BF16, RM_RTZ, 1'b0, 1'b0, 64'h3F80_8000, 64'd0, 64'd0, 64'h3F80, FL_NX, 3);
    check_fpu("bf16.from_s.etie.rdn", mosaic_pkg::FP_CVT_H_S, 1'b0, 1'b1, FMT_BF16, RM_RDN, 1'b0, 1'b0, 64'h3F80_8000, 64'd0, 64'd0, 64'h3F80, FL_NX, 3);
    check_fpu("bf16.from_s.etie.rup", mosaic_pkg::FP_CVT_H_S, 1'b0, 1'b1, FMT_BF16, RM_RUP, 1'b0, 1'b0, 64'h3F80_8000, 64'd0, 64'd0, 64'h3F81, FL_NX, 3);
    check_fpu("bf16.from_s.etie.rmm", mosaic_pkg::FP_CVT_H_S, 1'b0, 1'b1, FMT_BF16, RM_RMM, 1'b0, 1'b0, 64'h3F80_8000, 64'd0, 64'd0, 64'h3F81, FL_NX, 3);

    check_fpu("bf16.from_s.otie.rne", mosaic_pkg::FP_CVT_FS,  1'b0, 1'b1, FMT_BF16, RM_RNE, 1'b0, 1'b0, 64'h3F81_8000, 64'd0, 64'd0, 64'h3F82, FL_NX, 3);
    check_fpu("bf16.from_s.ntie.rne", mosaic_pkg::FP_CVT_H_S, 1'b0, 1'b1, FMT_BF16, RM_RNE, 1'b0, 1'b0, 64'hBF80_8000, 64'd0, 64'd0, 64'hBF80, FL_NX, 3);
    check_fpu("bf16.from_s.ntie.rdn", mosaic_pkg::FP_CVT_H_S, 1'b0, 1'b1, FMT_BF16, RM_RDN, 1'b0, 1'b0, 64'hBF80_8000, 64'd0, 64'd0, 64'hBF81, FL_NX, 3);
    check_fpu("bf16.from_s.ntie.rup", mosaic_pkg::FP_CVT_H_S, 1'b0, 1'b1, FMT_BF16, RM_RUP, 1'b0, 1'b0, 64'hBF80_8000, 64'd0, 64'd0, 64'hBF80, FL_NX, 3);
    check_fpu("bf16.from_s.ntie.rmm", mosaic_pkg::FP_CVT_H_S, 1'b0, 1'b1, FMT_BF16, RM_RMM, 1'b0, 1'b0, 64'hBF80_8000, 64'd0, 64'd0, 64'hBF81, FL_NX, 3);

    // fcvt.bf16.s subnormal tininess-after-rounding, underflow, overflow, NaN
    check_fpu("bf16.from_s.tiny_norm.rne", mosaic_pkg::FP_CVT_H_S, 1'b0, 1'b1, FMT_BF16, RM_RNE, 1'b0, 1'b0, 64'h007F_FFFF, 64'd0, 64'd0, 64'h0080, FL_NX, 3);
    check_fpu("bf16.from_s.tiny_sub.rtz",  mosaic_pkg::FP_CVT_H_S, 1'b0, 1'b1, FMT_BF16, RM_RTZ, 1'b0, 1'b0, 64'h007F_FFFF, 64'd0, 64'd0, 64'h007F, FL_UF | FL_NX, 3);
    check_fpu("bf16.from_s.sub_exact",     mosaic_pkg::FP_CVT_H_S, 1'b0, 1'b1, FMT_BF16, RM_RNE, 1'b0, 1'b0, 64'h0001_0000, 64'd0, 64'd0, 64'h0001, FL_NONE, 3);
    check_fpu("bf16.from_s.uf.rne",        mosaic_pkg::FP_CVT_H_S, 1'b0, 1'b1, FMT_BF16, RM_RNE, 1'b0, 1'b0, 64'h0000_0001, 64'd0, 64'd0, 64'h0000, FL_UF | FL_NX, 3);
    check_fpu("bf16.from_s.uf.rup",        mosaic_pkg::FP_CVT_H_S, 1'b0, 1'b1, FMT_BF16, RM_RUP, 1'b0, 1'b0, 64'h0000_0001, 64'd0, 64'd0, 64'h0001, FL_UF | FL_NX, 3);
    // IEEE-754 overflow boundary: 0x7F7F_8000 rounds to 2^128 (OF|NX) under RNE/RUP/RMM,
    // and truncates to max finite 0x7F7F (NX only, no OF) under RTZ/RDN.
    check_fpu("bf16.from_s.ovf.rne",       mosaic_pkg::FP_CVT_H_S, 1'b0, 1'b1, FMT_BF16, RM_RNE, 1'b0, 1'b0, 64'h7F7F_8000, 64'd0, 64'd0, 64'h7F80, FL_OF | FL_NX, 3);
    check_fpu("bf16.from_s.max_inex.rtz",  mosaic_pkg::FP_CVT_H_S, 1'b0, 1'b1, FMT_BF16, RM_RTZ, 1'b0, 1'b0, 64'h7F7F_8000, 64'd0, 64'd0, 64'h7F7F, FL_NX,         3);
    check_fpu("bf16.from_s.nmax_inex.rup", mosaic_pkg::FP_CVT_H_S, 1'b0, 1'b1, FMT_BF16, RM_RUP, 1'b0, 1'b0, 64'hFF7F_8000, 64'd0, 64'd0, 64'hFF7F, FL_NX,         3);
    check_fpu("bf16.from_s.novf.rdn",      mosaic_pkg::FP_CVT_H_S, 1'b0, 1'b1, FMT_BF16, RM_RDN, 1'b0, 1'b0, 64'hFF7F_8000, 64'd0, 64'd0, 64'hFF80, FL_OF | FL_NX, 3);
    // True out-of-range overflow in RTZ/RDN via fcvt.bf16.d(2^128 = 0x47F0_0000_0000_0000):
    check_fpu("bf16.from_d.ovf.rtz",       mosaic_pkg::FP_CVT_H_D, 1'b0, 1'b1, FMT_BF16, RM_RTZ, 1'b0, 1'b0, 64'h47F0_0000_0000_0000, 64'd0, 64'd0, 64'h7F7F, FL_OF | FL_NX, 3);
    check_fpu("bf16.from_d.novf.rup",      mosaic_pkg::FP_CVT_H_D, 1'b0, 1'b1, FMT_BF16, RM_RUP, 1'b0, 1'b0, 64'hC7F0_0000_0000_0000, 64'd0, 64'd0, 64'hFF7F, FL_OF | FL_NX, 3);
    check_fpu("bf16.from_s.qnan",          mosaic_pkg::FP_CVT_H_S, 1'b0, 1'b1, FMT_BF16, RM_RNE, 1'b0, 1'b0, 64'h7FC0_1234, 64'd0, 64'd0, 64'h7FC0, FL_NONE, 3);
    check_fpu("bf16.from_s.snan",          mosaic_pkg::FP_CVT_H_S, 1'b0, 1'b1, FMT_BF16, RM_RNE, 1'b0, 1'b0, 64'h7F80_0001, 64'd0, 64'd0, 64'h7FC0, FL_NV,   3);

    // Bonus: BF16 native FMA single rounding in unified FPU
    check_fpu("bf16.fma.one_plus_two",     mosaic_pkg::FP_MADD,    1'b0, 1'b1, FMT_BF16, RM_RNE, 1'b0, 1'b0, 64'h3FC0, 64'h4000, 64'h3F80, 64'h4080, FL_NONE, 3);

    // ========================================================================
    // 3. FP64 / FP32 / Zfa Pipelined 3-Stage FMA & Radix-4 DIV/SQRT checks
    // ========================================================================
    // FP64 single-rounding FMA: (1+2^-52)*(1-2^-52) - 1 = -2^-104 = 0xB970_0000_0000_0000
    check_fpu("d.fma.single_round", mosaic_pkg::FP_MADD,   1'b0, 1'b0, FMT_D, RM_RNE, 1'b0, 1'b0,
              64'h3FF0_0000_0000_0001, 64'h3FEF_FFFF_FFFF_FFFE, 64'hBFF0_0000_0000_0000,
              64'hB970_0000_0000_0000, FL_NONE, 3);
    check_fpu("d.div.1_3.r4",       mosaic_pkg::FP_DIV,    1'b0, 1'b0, FMT_D, RM_RNE, 1'b0, 1'b0,
              64'h3FF0_0000_0000_0000, 64'h4008_0000_0000_0000, 64'd0,
              64'h3FD5_5555_5555_5555, FL_NX, 30);
    check_fpu("d.sqrt.2.r4",        mosaic_pkg::FP_SQRT,   1'b0, 1'b0, FMT_D, RM_RNE, 1'b0, 1'b0,
              64'h4000_0000_0000_0000, 64'd0, 64'd0,
              64'h3FF6_A09E_667F_3BCD, FL_NX, 31);
    check_fpu("s.fma.single_round", mosaic_pkg::FP_MADD,   1'b1, 1'b0, FMT_D, RM_RNE, 1'b0, 1'b0,
              64'h3F80_0001, 64'h3F7F_FFFE, 64'hBF80_0000,
              64'hA880_0000, FL_NONE, 3);
    check_fpu("s.fma.ext_fmt_s",    mosaic_pkg::FP_MADD,   1'b0, 1'b1, FMT_S, RM_RNE, 1'b0, 1'b0,
              64'h3F80_0001, 64'h3F7F_FFFE, 64'hBF80_0000,
              64'hA880_0000, FL_NONE, 3);
    check_fpu("zfa.cvtmod.2p31",    mosaic_pkg::FP_CVTMOD, 1'b0, 1'b0, FMT_D, RM_RTZ, 1'b0, 1'b1,
              64'h41E0_0000_0000_0000, 64'd0, 64'd0,
              64'hFFFF_FFFF_8000_0000, FL_NV, 3);

    // ========================================================================
    // 3b. Back-to-back II=1 Pipelined Throughput Burst (8 consecutive ops)
    // ========================================================================
    begin : pipe_burst_ii1
      int unsigned rx_cnt;
      logic [63:0] exp_burst [8];
      exp_burst[0] = 64'h4000_0000_0000_0000; // 1+1 = 2.0 (D)
      exp_burst[1] = 64'h4008_0000_0000_0000; // 1+2 = 3.0 (D)
      exp_burst[2] = 64'h4010_0000_0000_0000; // 2+2 = 4.0 (D)
      exp_burst[3] = 64'h4014_0000_0000_0000; // 2*2+1 = 5.0 (D)
      exp_burst[4] = 64'h0000_0000_0000_4200; // 1+2 = 3.0 (H)
      exp_burst[5] = 64'h0000_0000_3F80_0000; // bf16(1.0) -> s(1.0)
      exp_burst[6] = 64'h0000_0000_0000_3F80; // s(1.0) -> bf16(1.0)
      exp_burst[7] = 64'h0000_0000_4040_0000; // 1+2 = 3.0 (S)
      rx_cnt        = 0;
      fpu_res_ready = 1'b1;
      for (int unsigned k = 0; k < (8 + LAT_FAST); k++) begin
        if (k < 8) begin
          fpu_req_valid = 1'b1;
          fpu_req_rm    = RM_RNE;
          fpu_req_rob   = TB_ROB_W'(k + 10);
          unique case (k)
            0: begin fpu_req_op = mosaic_pkg::FP_ADD;     fpu_req_fmt = 1'b0; fpu_ext_en = 1'b0; fpu_ext_fmt = FMT_D;    fpu_req_a = 64'h3FF0_0000_0000_0000; fpu_req_b = 64'h3FF0_0000_0000_0000; fpu_req_c = 64'd0; end
            1: begin fpu_req_op = mosaic_pkg::FP_ADD;     fpu_req_fmt = 1'b0; fpu_ext_en = 1'b0; fpu_ext_fmt = FMT_D;    fpu_req_a = 64'h3FF0_0000_0000_0000; fpu_req_b = 64'h4000_0000_0000_0000; fpu_req_c = 64'd0; end
            2: begin fpu_req_op = mosaic_pkg::FP_ADD;     fpu_req_fmt = 1'b0; fpu_ext_en = 1'b0; fpu_ext_fmt = FMT_D;    fpu_req_a = 64'h4000_0000_0000_0000; fpu_req_b = 64'h4000_0000_0000_0000; fpu_req_c = 64'd0; end
            3: begin fpu_req_op = mosaic_pkg::FP_MADD;    fpu_req_fmt = 1'b0; fpu_ext_en = 1'b0; fpu_ext_fmt = FMT_D;    fpu_req_a = 64'h4000_0000_0000_0000; fpu_req_b = 64'h4000_0000_0000_0000; fpu_req_c = 64'h3FF0_0000_0000_0000; end
            4: begin fpu_req_op = mosaic_pkg::FP_ADD;     fpu_req_fmt = 1'b0; fpu_ext_en = 1'b1; fpu_ext_fmt = FMT_H;    fpu_req_a = 64'h3C00; fpu_req_b = 64'h4000; fpu_req_c = 64'd0; end
            5: begin fpu_req_op = mosaic_pkg::FP_CVT_S_H; fpu_req_fmt = 1'b0; fpu_ext_en = 1'b1; fpu_ext_fmt = FMT_BF16; fpu_req_a = 64'h3F80; fpu_req_b = 64'd0; fpu_req_c = 64'd0; end
            6: begin fpu_req_op = mosaic_pkg::FP_CVT_H_S; fpu_req_fmt = 1'b0; fpu_ext_en = 1'b1; fpu_ext_fmt = FMT_BF16; fpu_req_a = 64'h3F80_0000; fpu_req_b = 64'd0; fpu_req_c = 64'd0; end
            default: begin fpu_req_op = mosaic_pkg::FP_ADD; fpu_req_fmt = 1'b1; fpu_ext_en = 1'b0; fpu_ext_fmt = FMT_D;  fpu_req_a = 64'h3F80_0000; fpu_req_b = 64'h4000_0000; fpu_req_c = 64'd0; end
          endcase
          #1;
          if (!fpu_req_ready) begin
            $display("FAIL [burst.ii1]: req_ready=0 at issue %0d", k);
            fails = fails + 1;
          end
        end else begin
          fpu_req_valid = 1'b0;
        end
        #1;
        if (fpu_res_valid) begin
          checks = checks + 1;
          if (fpu_res_data !== exp_burst[rx_cnt] || fpu_res_rob !== TB_ROB_W'(rx_cnt + 10)) begin
            $display("FAIL [burst.ii1.%0d]: got=%016h rob=%0d exp=%016h rob=%0d",
                     rx_cnt, fpu_res_data, fpu_res_rob, exp_burst[rx_cnt], rx_cnt + 10);
            fails = fails + 1;
          end
          rx_cnt = rx_cnt + 1;
        end
        tick();
      end
      checks = checks + 1;
      if (rx_cnt !== 8) begin
        $display("FAIL [burst.ii1]: expected 8 completions in %0d cycles, got %0d", 8 + LAT_FAST, rx_cnt);
        fails = fails + 1;
      end
    end

    // ========================================================================
    // 4. Mid-pipeline Flush across ST_FMA1, ST_FMA2, ST_DIV, ST_DONE
    // ========================================================================
    begin : mid_pipe_flush
      logic [31:0] can0, kil0;
      can0 = fpu_can_ctr;
      kil0 = fpu_kil_ctr;
      // Launch FMA (or DIV in 1-cyc mode) -> flush after 1 cycle (mid-flight)
      fpu_req_valid = 1'b1;
      fpu_req_op    = (LAT_FAST > 1) ? mosaic_pkg::FP_MADD : mosaic_pkg::FP_DIV;
      fpu_req_fmt   = 1'b0;
      fpu_ext_en    = 1'b0; fpu_req_a = 64'h3FF0_0000_0000_0000;
      fpu_req_b     = 64'h4000_0000_0000_0000; fpu_req_c = 64'h4008_0000_0000_0000;
      tick();
      fpu_req_valid = 1'b0;
      fpu_flush = 1'b1;
      tick();
      fpu_flush = 1'b0;
      checks = checks + 1;
      if (fpu_busy || fpu_res_valid || fpu_can_ctr !== can0 + 32'd1 || fpu_kil_ctr !== kil0) begin
        $display("FAIL [flush.fma1]: busy=%0b rv=%0b can=%0d kil=%0d", fpu_busy, fpu_res_valid, fpu_can_ctr, fpu_kil_ctr);
        fails = fails + 1;
      end
      // Launch FMA (or SQRT in 1-cyc mode) -> flush after 2 cycles (mid-flight)
      fpu_req_valid = 1'b1;
      fpu_req_op    = (LAT_FAST > 2) ? mosaic_pkg::FP_MADD : mosaic_pkg::FP_SQRT;
      tick();
      fpu_req_valid = 1'b0;
      tick();
      fpu_flush = 1'b1;
      tick();
      fpu_flush = 1'b0;
      checks = checks + 1;
      if (fpu_busy || fpu_res_valid || fpu_can_ctr !== can0 + 32'd2 || fpu_kil_ctr !== kil0) begin
        $display("FAIL [flush.fma2]: busy=%0b rv=%0b can=%0d kil=%0d", fpu_busy, fpu_res_valid, fpu_can_ctr, fpu_kil_ctr);
        fails = fails + 1;
      end
      // Launch FMA -> hold in ST_DONE -> kill
      fpu_req_valid = 1'b1; fpu_req_op = mosaic_pkg::FP_MADD; fpu_res_ready = 1'b0;
      tick();
      fpu_req_valid = 1'b0;
      repeat (LAT_FAST - 1) tick();
      fpu_flush = 1'b1;
      tick();
      fpu_flush = 1'b0; fpu_res_ready = 1'b1;
      checks = checks + 1;
      if (fpu_busy || fpu_res_valid || fpu_can_ctr !== can0 + 32'd3 || fpu_kil_ctr !== kil0 + 32'd1) begin
        $display("FAIL [flush.done_kill]: busy=%0b rv=%0b can=%0d kil=%0d", fpu_busy, fpu_res_valid, fpu_can_ctr, fpu_kil_ctr);
        fails = fails + 1;
      end
    end

    // ========================================================================
    // 5. mosaic_fp_unit Zfh & Zfbfmin NaN-boxing + Dynamic frm Verification
    // ========================================================================
    check_unit("unit.zfh.boxed_add",     mosaic_pkg::FP_ADD,     1'b0, 1'b1, FMT_H,    RM_RNE, RM_RNE, 1'b1, 1'b1, 1'b1,
               {BOX_16, 16'h3C00}, {BOX_16, 16'h4000}, 64'd0, {BOX_16, 16'h4200}, FL_NONE);
    check_unit("unit.zfh.unboxed_qnan",  mosaic_pkg::FP_ADD,     1'b0, 1'b1, FMT_H,    RM_RNE, RM_RNE, 1'b1, 1'b1, 1'b1,
               {48'd0,  16'h3C00}, {BOX_16, 16'h4000}, 64'd0, {BOX_16, 16'h7E00}, FL_NONE);
    check_unit("unit.bf16.to_s.boxed",   mosaic_pkg::FP_CVT_S_H, 1'b0, 1'b1, FMT_BF16, RM_RNE, RM_RNE, 1'b1, 1'b1, 1'b0,
               {BOX_16, 16'h3F80}, 64'd0, 64'd0, {BOX_32, 32'h3F80_0000}, FL_NONE);
    check_unit("unit.bf16.to_s.unboxed", mosaic_pkg::FP_CVT_S_H, 1'b0, 1'b1, FMT_BF16, RM_RNE, RM_RNE, 1'b1, 1'b1, 1'b0,
               {48'h0000_FFFF_FFFF, 16'h3F80}, 64'd0, 64'd0, {BOX_32, 32'h7FC0_0000}, FL_NONE);
    check_unit("unit.bf16.from_s.dyn_rup", mosaic_pkg::FP_CVT_H_S, 1'b1, 1'b1, FMT_BF16, RM_DYN, RM_RUP, 1'b1, 1'b1, 1'b0,
               {BOX_32, 32'h3F80_8000}, 64'd0, 64'd0, {BOX_16, 16'h3F81}, FL_NX);
    check_unit("unit.bf16.from_s.unbox_s", mosaic_pkg::FP_CVT_H_S, 1'b1, 1'b1, FMT_BF16, RM_RNE, RM_RNE, 1'b1, 1'b1, 1'b0,
               {32'd0,  32'h3F80_0000}, 64'd0, 64'd0, {BOX_16, 16'h7FC0}, FL_NONE);

    if (fails == 0) begin
      $display("PASS mosaic_fpu_zfh_bf16_tb: %0d/%0d checks passed (0 failures)", checks, checks);
    end else begin
      $display("FAIL mosaic_fpu_zfh_bf16_tb: %0d/%0d checks failed", fails, checks);
      $fatal(1, "mosaic_fpu_zfh_bf16_tb failed");
    end
    $finish;
  end

endmodule : mosaic_fpu_zfh_bf16_tb

`resetall
`default_nettype wire
