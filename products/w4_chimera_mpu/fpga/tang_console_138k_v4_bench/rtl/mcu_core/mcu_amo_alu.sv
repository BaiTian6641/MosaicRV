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

module mcu_amo_alu (
    input  mosaic_pkg::amo_op_e op_i,
    input  logic [2:0]          size_i,
    input  logic [2:0]          lane_i,
    input  logic [63:0]         old_win_i,
    input  logic [63:0]         operand_i,
    output logic [63:0]         new_win_o,
    input  logic                cas_en_i,
    input  logic [63:0]         cas_exp_i,
    output logic                cas_no_wr_o
);

  logic [63:0] old_field_c;
  logic [63:0] a_u_c, b_u_c, exp_u_c;
  logic        a_sgn_c, b_sgn_c;
  logic [7:0]  byte_mask_c;

  always_comb begin : comb_old_shift
    unique case (lane_i)
      3'd0:    old_field_c = old_win_i;
      3'd1:    old_field_c = {8'd0,  old_win_i[63:8]};
      3'd2:    old_field_c = {16'd0, old_win_i[63:16]};
      3'd3:    old_field_c = {24'd0, old_win_i[63:24]};
      3'd4:    old_field_c = {32'd0, old_win_i[63:32]};
      3'd5:    old_field_c = {40'd0, old_win_i[63:40]};
      3'd6:    old_field_c = {48'd0, old_win_i[63:48]};
      default: old_field_c = {56'd0, old_win_i[63:56]};
    endcase
  end

  always_comb begin : comb_width_ext
    case (size_i)
      mosaic_pkg::SZ_BYTE: begin
        byte_mask_c = 8'h01;
        a_u_c       = {56'd0, old_field_c[7:0]};
        b_u_c       = {56'd0, operand_i[7:0]};
        exp_u_c     = {56'd0, cas_exp_i[7:0]};
        a_sgn_c     = old_field_c[7];
        b_sgn_c     = operand_i[7];
      end
      mosaic_pkg::SZ_HALF: begin
        byte_mask_c = 8'h03;
        a_u_c       = {48'd0, old_field_c[15:0]};
        b_u_c       = {48'd0, operand_i[15:0]};
        exp_u_c     = {48'd0, cas_exp_i[15:0]};
        a_sgn_c     = old_field_c[15];
        b_sgn_c     = operand_i[15];
      end
      mosaic_pkg::SZ_WORD: begin
        byte_mask_c = 8'h0F;
        a_u_c       = {32'd0, old_field_c[31:0]};
        b_u_c       = {32'd0, operand_i[31:0]};
        exp_u_c     = {32'd0, cas_exp_i[31:0]};
        a_sgn_c     = old_field_c[31];
        b_sgn_c     = operand_i[31];
      end
      default: begin
        byte_mask_c = 8'hFF;
        a_u_c       = old_field_c;
        b_u_c       = operand_i;
        exp_u_c     = cas_exp_i;
        a_sgn_c     = old_field_c[63];
        b_sgn_c     = operand_i[63];
      end
    endcase
  end

  // Single shared 65-bit unsigned carry-chain subtractor derives BOTH `<_u` and `<_s`!
  logic [63:0] add_res_c;
  logic [64:0] sub_u_c;
  logic        lt_s_c;
  logic        lt_u_c;
  logic        cas_match_c;

  assign add_res_c   = a_u_c + b_u_c;
  assign sub_u_c     = {1'b0, a_u_c} - {1'b0, b_u_c};
  assign lt_u_c      = sub_u_c[64];
  assign lt_s_c      = (a_sgn_c != b_sgn_c) ? a_sgn_c : lt_u_c;
  assign cas_match_c = (a_u_c == exp_u_c);

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_amo_sub_w = &{1'b0, sub_u_c[63:0]};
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

  wire [7:0] lane_bmask_c = byte_mask_c << lane_i;
  logic [63:0] shifted_new_c;
  always_comb begin : comb_new_shift
    unique case (lane_i)
      3'd0:    shifted_new_c = new_field_c;
      3'd1:    shifted_new_c = {new_field_c[55:0], 8'd0};
      3'd2:    shifted_new_c = {new_field_c[47:0], 16'd0};
      3'd3:    shifted_new_c = {new_field_c[39:0], 24'd0};
      3'd4:    shifted_new_c = {new_field_c[31:0], 32'd0};
      3'd5:    shifted_new_c = {new_field_c[23:0], 40'd0};
      3'd6:    shifted_new_c = {new_field_c[15:0], 48'd0};
      default: shifted_new_c = {new_field_c[7:0],  56'd0};
    endcase
  end

  always_comb begin : comb_merge_win
    for (int bi = 0; bi < 8; bi = bi + 1) begin
      new_win_o[bi*8 +: 8] = lane_bmask_c[bi] ? shifted_new_c[bi*8 +: 8] : old_win_i[bi*8 +: 8];
    end
  end
  assign cas_no_wr_o = cas_en_i && !cas_match_c;

endmodule

`default_nettype wire
