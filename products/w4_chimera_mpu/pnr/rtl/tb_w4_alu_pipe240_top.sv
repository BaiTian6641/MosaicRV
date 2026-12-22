// ============================================================================
// tb_w4_alu_pipe240_top.sv -- Side-by-side equivalence harness comparing
// 2-stage II=1 `w4_alu_pipe240` against canonical `rtl/core/backend/mosaic_alu.sv`
// in both full-extension (Zbc+Zbkb+Zbkx+FlagTaps) and product-default configs.
// ============================================================================

`default_nettype none

module tb_w4_alu_pipe240_top (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        valid_i,
    input  logic [63:0] a_i,
    input  logic [63:0] b_i,
    input  logic [5:0]  op_i,
    input  logic        ext_valid_i,
    input  logic [4:0]  ext_op_i,
    input  logic        cin_i,
    input  logic [1:0]  flag_sz_i,

    // Full-extension config (ZBC=1, ZBKB=1, ZBKX=1, FLAG_TAPS=1)
    output logic [63:0] ref_full_res_o,
    output logic        ref_full_zero_o,
    output logic        dut_full_valid_o,
    output logic [63:0] dut_full_res_o,
    output logic        dut_full_zero_o,

    // Product-default config (ZBC=0, ZBKB=1, ZBKX=0, FLAG_TAPS=1)
    output logic [63:0] ref_prod_res_o,
    output logic        ref_prod_zero_o,
    output logic        dut_prod_valid_o,
    output logic [63:0] dut_prod_res_o,
    output logic        dut_prod_zero_o
);

  mosaic_alu #(
      .XLEN             (64),
      .ENABLE_ZBC       (1'b1),
      .ENABLE_ZBKB      (1'b1),
      .ENABLE_ZBKX      (1'b1),
      .ENABLE_FLAG_TAPS (1'b1)
  ) u_ref_full (
      .a           (a_i),
      .b           (b_i),
      .op          (op_i),
      .result      (ref_full_res_o),
      .zero        (ref_full_zero_o),
      .ext_valid_i (ext_valid_i),
      .ext_op_i    (ext_op_i),
      .cin_i       (cin_i),
      .flag_sz_i   (flag_sz_i)
  );

  w4_alu_pipe240 #(
      .XLEN             (64),
      .ENABLE_ZBC       (1'b1),
      .ENABLE_ZBKB      (1'b1),
      .ENABLE_ZBKX      (1'b1),
      .ENABLE_FLAG_TAPS (1'b1)
  ) u_dut_full (
      .clk_i       (clk_i),
      .rst_i       (rst_i),
      .valid_i     (valid_i),
      .a_i         (a_i),
      .b_i         (b_i),
      .op_i        (op_i),
      .ext_valid_i (ext_valid_i),
      .ext_op_i    (ext_op_i),
      .cin_i       (cin_i),
      .flag_sz_i   (flag_sz_i),
      .valid_o     (dut_full_valid_o),
      .result_o    (dut_full_res_o),
      .zero_o      (dut_full_zero_o)
  );

  mosaic_alu #(
      .XLEN             (64),
      .ENABLE_ZBC       (1'b0),
      .ENABLE_ZBKB      (1'b1),
      .ENABLE_ZBKX      (1'b0),
      .ENABLE_FLAG_TAPS (1'b1)
  ) u_ref_prod (
      .a           (a_i),
      .b           (b_i),
      .op          (op_i),
      .result      (ref_prod_res_o),
      .zero        (ref_prod_zero_o),
      .ext_valid_i (ext_valid_i),
      .ext_op_i    (ext_op_i),
      .cin_i       (cin_i),
      .flag_sz_i   (flag_sz_i)
  );

  w4_alu_pipe240 #(
      .XLEN             (64),
      .ENABLE_ZBC       (1'b0),
      .ENABLE_ZBKB      (1'b1),
      .ENABLE_ZBKX      (1'b0),
      .ENABLE_FLAG_TAPS (1'b1)
  ) u_dut_prod (
      .clk_i       (clk_i),
      .rst_i       (rst_i),
      .valid_i     (valid_i),
      .a_i         (a_i),
      .b_i         (b_i),
      .op_i        (op_i),
      .ext_valid_i (ext_valid_i),
      .ext_op_i    (ext_op_i),
      .cin_i       (cin_i),
      .flag_sz_i   (flag_sz_i),
      .valid_o     (dut_prod_valid_o),
      .result_o    (dut_prod_res_o),
      .zero_o      (dut_prod_zero_o)
  );

endmodule : tb_w4_alu_pipe240_top

`default_nettype wire
