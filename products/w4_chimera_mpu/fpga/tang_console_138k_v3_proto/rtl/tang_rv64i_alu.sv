// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_rv64i_alu.sv -- High-Fmax Carry-Chain RV64I ALU for GW5AST-138B FPGA
// ============================================================================
// Replaces the 3-operand `+ add_cin` + Zba/Zbb/Zbs multi-extension mux tree
// on the FPGA critical paths (`ST_NPIPE`, `ST_GPIPE`, `ST_EXEC`) with pure
// 2-operand GW5A carry-chain primitives (`+`, `-`, `<`, signed `<`) and
// explicit 6-stage logarithmic barrel shifters (~10 ns total, > 85 MHz).
// 100% bit-exact with `mosaic_pkg::alu_op_e` RV64I operations (`0..15`).
// ============================================================================

`default_nettype none

module tang_rv64i_alu (
    input  logic [63:0] a,
    input  logic [63:0] b,
    input  logic [5:0]  op,
    output logic [63:0] result
);

  // Pure 2-operand GW5A hardware carry chains (65-bit sub shares SUB + SLTU + SLT!)
  logic [63:0] add_res_c;
  logic [64:0] sub65_c;
  logic [63:0] sub_res_c;
  logic        lt_u_c;
  logic        lt_s_c;

  assign add_res_c = a + b;
  assign sub65_c   = {1'b0, a} - {1'b0, b};
  assign sub_res_c = sub65_c[63:0];
  assign lt_u_c    = sub65_c[64];
  assign lt_s_c    = (a[63] != b[63]) ? a[63] : sub65_c[64];

  // Bitwise logic plane (1 LUT4 level)
  logic [63:0] and_res_c, or_res_c, xor_res_c;
  assign and_res_c = a & b;
  assign or_res_c  = a | b;
  assign xor_res_c = a ^ b;

  // Explicit 6-stage logarithmic left shifter (shared SLL + SLLW)
  logic        is_word_c;
  logic        is_arith_c;
  logic [5:0]  shamt_c;
  logic [63:0] sl0, sl1, sl2, sl3, sl4, sll_res_c;

  assign is_word_c  = (op == mosaic_pkg::ALU_SLLW) ||
                      (op == mosaic_pkg::ALU_SRLW) ||
                      (op == mosaic_pkg::ALU_SRAW);
  assign is_arith_c = (op == mosaic_pkg::ALU_SRA) ||
                      (op == mosaic_pkg::ALU_SRAW);
  assign shamt_c    = is_word_c ? {1'b0, b[4:0]} : b[5:0];

  assign sl0       = shamt_c[0] ? {a[62:0],   1'b0} : a;
  assign sl1       = shamt_c[1] ? {sl0[61:0], 2'd0} : sl0;
  assign sl2       = shamt_c[2] ? {sl1[59:0], 4'd0} : sl1;
  assign sl3       = shamt_c[3] ? {sl2[55:0], 8'd0} : sl2;
  assign sl4       = shamt_c[4] ? {sl3[47:0], 16'd0} : sl3;
  assign sll_res_c = shamt_c[5] ? {sl4[31:0], 32'd0} : sl4;

  // Explicit 6-stage logarithmic right shifter (shared SRL + SRA + SRLW + SRAW)
  logic        sr_fill_c;
  logic [63:0] sr_in_c, sr0, sr1, sr2, sr3, sr4, sr_res_c;

  assign sr_fill_c = is_arith_c ? (is_word_c ? a[31] : a[63]) : 1'b0;
  assign sr_in_c   = is_word_c ? {{32{sr_fill_c}}, a[31:0]} : a;

  assign sr0       = shamt_c[0] ? {{1{sr_fill_c}},  sr_in_c[63:1]} : sr_in_c;
  assign sr1       = shamt_c[1] ? {{2{sr_fill_c}},  sr0[63:2]}     : sr0;
  assign sr2       = shamt_c[2] ? {{4{sr_fill_c}},  sr1[63:4]}     : sr1;
  assign sr3       = shamt_c[3] ? {{8{sr_fill_c}},  sr2[63:8]}     : sr2;
  assign sr4       = shamt_c[4] ? {{16{sr_fill_c}}, sr3[63:16]}    : sr3;
  assign sr_res_c  = shamt_c[5] ? {{32{sr_fill_c}}, sr4[63:32]}    : sr4;

  // Balanced final result mux (RV64I 0..15)
  always_comb begin : comb_alu_mux
    case (op)
      mosaic_pkg::ALU_ADD:   result = add_res_c;
      mosaic_pkg::ALU_SUB:   result = sub_res_c;
      mosaic_pkg::ALU_SLL:   result = sll_res_c;
      mosaic_pkg::ALU_SLT:   result = {63'd0, lt_s_c};
      mosaic_pkg::ALU_SLTU:  result = {63'd0, lt_u_c};
      mosaic_pkg::ALU_XOR:   result = xor_res_c;
      mosaic_pkg::ALU_SRL,
      mosaic_pkg::ALU_SRA:   result = sr_res_c;
      mosaic_pkg::ALU_OR:    result = or_res_c;
      mosaic_pkg::ALU_AND:   result = and_res_c;
      mosaic_pkg::ALU_ADDW:  result = {{32{add_res_c[31]}}, add_res_c[31:0]};
      mosaic_pkg::ALU_SUBW:  result = {{32{sub_res_c[31]}}, sub_res_c[31:0]};
      mosaic_pkg::ALU_SLLW:  result = {{32{sll_res_c[31]}}, sll_res_c[31:0]};
      mosaic_pkg::ALU_SRLW,
      mosaic_pkg::ALU_SRAW:  result = {{32{sr_res_c[31]}},  sr_res_c[31:0]};
      mosaic_pkg::ALU_PASSB: result = b;
      default:               result = 64'd0;
    endcase
  end

endmodule

`default_nettype wire
