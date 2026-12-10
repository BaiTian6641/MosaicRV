// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_amo_alu.sv -- High-Fmax Single-Carry-Chain RV64A + Zabha + Zacas ALU
// ============================================================================
// Pin-compatible with `mosaic_amo_alu`. Shares one 64-bit carry-chain adder,
// one signed `<`, one unsigned `<`, and one equality compare across all four
// widths (`SZ_BYTE`, `SZ_HALF`, `SZ_WORD`, `SZ_DBL`), eliminating Gowin
// Synthesis's multi-comparator LUT4 ripple degradation (~9 ns, > 95 MHz).
// ============================================================================

`default_nettype none

module tang_amo_alu (
    input  mosaic_pkg::amo_op_e op_i,
    input  logic [2:0]          size_i,
    input  logic [2:0]          lane_i,
    input  logic [63:0]         old_win_i,
    input  logic [63:0]         operand_i,
    output logic [63:0]         new_win_o,
    input  logic                cas_en_i,
    input  logic [63:0]         cas_exp_i
);

  logic [63:0] old_field_c;
  logic [63:0] a_u_c, b_u_c, exp_u_c;
  logic [63:0] a_s_c, b_s_c;
  logic [63:0] mask_c;

  assign old_field_c = old_win_i >> {lane_i, 3'b000};

  always_comb begin : comb_width_ext
    case (size_i)
      mosaic_pkg::SZ_BYTE: begin
        mask_c  = 64'h0000_0000_0000_00FF;
        a_u_c   = {56'd0, old_field_c[7:0]};
        b_u_c   = {56'd0, operand_i[7:0]};
        exp_u_c = {56'd0, cas_exp_i[7:0]};
        a_s_c   = {{56{old_field_c[7]}}, old_field_c[7:0]};
        b_s_c   = {{56{operand_i[7]}},   operand_i[7:0]};
      end
      mosaic_pkg::SZ_HALF: begin
        mask_c  = 64'h0000_0000_0000_FFFF;
        a_u_c   = {48'd0, old_field_c[15:0]};
        b_u_c   = {48'd0, operand_i[15:0]};
        exp_u_c = {48'd0, cas_exp_i[15:0]};
        a_s_c   = {{48{old_field_c[15]}}, old_field_c[15:0]};
        b_s_c   = {{48{operand_i[15]}},   operand_i[15:0]};
      end
      mosaic_pkg::SZ_WORD: begin
        mask_c  = 64'h0000_0000_FFFF_FFFF;
        a_u_c   = {32'd0, old_field_c[31:0]};
        b_u_c   = {32'd0, operand_i[31:0]};
        exp_u_c = {32'd0, cas_exp_i[31:0]};
        a_s_c   = {{32{old_field_c[31]}}, old_field_c[31:0]};
        b_s_c   = {{32{operand_i[31]}},   operand_i[31:0]};
      end
      default: begin
        mask_c  = 64'hFFFF_FFFF_FFFF_FFFF;
        a_u_c   = old_field_c;
        b_u_c   = operand_i;
        exp_u_c = cas_exp_i;
        a_s_c   = old_field_c;
        b_s_c   = operand_i;
      end
    endcase
  end

  // Pure 2-operand GW5A hardware carry chains (65-bit sub MSB guarantees ALU carry chain!)
  logic [63:0] add_res_c;
  logic [64:0] sub_u_c;
  logic [64:0] sub_s_c;
  logic        lt_s_c;
  logic        lt_u_c;
  logic        cas_match_c;

  assign add_res_c   = a_u_c + b_u_c;
  assign sub_u_c     = {1'b0, a_u_c} - {1'b0, b_u_c};
  assign sub_s_c     = {1'b0, ~a_s_c[63], a_s_c[62:0]} - {1'b0, ~b_s_c[63], b_s_c[62:0]};
  assign lt_u_c      = sub_u_c[64];
  assign lt_s_c      = sub_s_c[64];
  assign cas_match_c = (a_u_c == exp_u_c);

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_amo_sub_w = &{1'b0, sub_u_c[63:0], sub_s_c[63:0]};
  /* verilator lint_on UNUSEDSIGNAL */

  logic [63:0] amo_res_c;
  logic [63:0] new_field_c;

  always_comb begin : comb_amo_mux
    case (op_i)
      mosaic_pkg::AMO_ADD:  amo_res_c = add_res_c;
      mosaic_pkg::AMO_SWAP: amo_res_c = b_u_c;
      mosaic_pkg::AMO_XOR:  amo_res_c = a_u_c ^ b_u_c;
      mosaic_pkg::AMO_AND:  amo_res_c = a_u_c & b_u_c;
      mosaic_pkg::AMO_OR:   amo_res_c = a_u_c | b_u_c;
      mosaic_pkg::AMO_MIN:  amo_res_c = lt_s_c ? a_u_c : b_u_c;
      mosaic_pkg::AMO_MAX:  amo_res_c = lt_s_c ? b_u_c : a_u_c;
      mosaic_pkg::AMO_MINU: amo_res_c = lt_u_c ? a_u_c : b_u_c;
      mosaic_pkg::AMO_MAXU: amo_res_c = lt_u_c ? b_u_c : a_u_c;
      default:              amo_res_c = a_u_c;
    endcase
    new_field_c = cas_en_i ? (cas_match_c ? b_u_c : a_u_c) : amo_res_c;
  end

  assign new_win_o = (old_win_i & ~(mask_c << {lane_i, 3'b000})) |
                     ((new_field_c & mask_c) << {lane_i, 3'b000});

endmodule

`default_nettype wire
