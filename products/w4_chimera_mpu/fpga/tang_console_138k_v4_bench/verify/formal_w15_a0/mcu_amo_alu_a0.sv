// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_amo_alu_a0.sv -- Formal Equivalence Harness for `mcu_amo_alu.sv`
//
// Proves exhaustive combinational equivalence of the single-subtractor
// `mcu_amo_alu` against an independent behavioral RV64A + Zabha + Zacas
// reference across ALL widths (`.B/.H/.W/.D`), ALL lanes (`0..7`), ALL 9
// AMO ops (`ADD/SWAP/XOR/AND/OR/MIN/MAX/MINU/MAXU`), and `AMOCAS` + exact
// `cas_no_wr_o == (cas_en_i && !cas_match)`.
// ============================================================================
`default_nettype none

module mcu_amo_alu_a0 (
    input  logic [3:0]  op_raw_i,
    input  logic [2:0]  size_i,
    input  logic [2:0]  lane_i,
    input  logic [63:0] old_win_i,
    input  logic [63:0] operand_i,
    input  logic        cas_en_i,
    input  logic [63:0] cas_exp_i
);
  import mosaic_pkg::*;

  wire amo_op_e op_c = amo_op_e'(op_raw_i);

  logic [63:0] dut_new_win_w;
  logic        dut_cas_no_wr_w;

  mcu_amo_alu u_dut (
      .op_i        (op_c),
      .size_i      (size_i),
      .lane_i      (lane_i),
      .old_win_i   (old_win_i),
      .operand_i   (operand_i),
      .new_win_o   (dut_new_win_w),
      .cas_en_i    (cas_en_i),
      .cas_exp_i   (cas_exp_i),
      .cas_no_wr_o (dut_cas_no_wr_w)
  );

  // Independent behavioral RV64A + Zabha + Zacas reference model
  logic [63:0] ref_old_sh;
  logic [63:0] ref_new_field;
  logic [63:0] ref_new_win;
  logic        ref_cas_match;
  logic        ref_cas_no_wr;

  always_comb begin : comb_ref
    logic [7:0]  a8,  b8,  e8,  r8;
    logic [15:0] a16, b16, e16, r16;
    logic [31:0] a32, b32, e32, r32;
    logic [63:0] a64, b64, e64, r64;
    logic [7:0]  bmask;

    ref_old_sh = old_win_i >> {lane_i, 3'b000};
    a8  = ref_old_sh[7:0];   b8  = operand_i[7:0];   e8  = cas_exp_i[7:0];
    a16 = ref_old_sh[15:0];  b16 = operand_i[15:0];  e16 = cas_exp_i[15:0];
    a32 = ref_old_sh[31:0];  b32 = operand_i[31:0];  e32 = cas_exp_i[31:0];
    a64 = ref_old_sh;        b64 = operand_i;        e64 = cas_exp_i;

    r8  = a8;  r16 = a16; r32 = a32; r64 = a64;
    ref_cas_match = 1'b0;
    ref_new_field = 64'd0;
    bmask         = 8'hFF;

    case (size_i)
      SZ_BYTE: begin
        bmask         = 8'h01 << lane_i;
        ref_cas_match = (a8 == e8);
        case (op_c)
          AMO_ADD:  r8 = a8 + b8;
          AMO_SWAP: r8 = b8;
          AMO_XOR:  r8 = a8 ^ b8;
          AMO_AND:  r8 = a8 & b8;
          AMO_OR:   r8 = a8 | b8;
          AMO_MIN:  r8 = ($signed(a8) < $signed(b8)) ? a8 : b8;
          AMO_MAX:  r8 = ($signed(a8) > $signed(b8)) ? a8 : b8;
          AMO_MINU: r8 = (a8 < b8) ? a8 : b8;
          AMO_MAXU: r8 = (a8 > b8) ? a8 : b8;
          default:  r8 = a8;
        endcase
        ref_new_field = {56'd0, cas_en_i ? (ref_cas_match ? b8 : a8) : r8};
      end
      SZ_HALF: begin
        bmask         = 8'h03 << lane_i;
        ref_cas_match = (a16 == e16);
        case (op_c)
          AMO_ADD:  r16 = a16 + b16;
          AMO_SWAP: r16 = b16;
          AMO_XOR:  r16 = a16 ^ b16;
          AMO_AND:  r16 = a16 & b16;
          AMO_OR:   r16 = a16 | b16;
          AMO_MIN:  r16 = ($signed(a16) < $signed(b16)) ? a16 : b16;
          AMO_MAX:  r16 = ($signed(a16) > $signed(b16)) ? a16 : b16;
          AMO_MINU: r16 = (a16 < b16) ? a16 : b16;
          AMO_MAXU: r16 = (a16 > b16) ? a16 : b16;
          default:  r16 = a16;
        endcase
        ref_new_field = {48'd0, cas_en_i ? (ref_cas_match ? b16 : a16) : r16};
      end
      SZ_WORD: begin
        bmask         = 8'h0F << lane_i;
        ref_cas_match = (a32 == e32);
        case (op_c)
          AMO_ADD:  r32 = a32 + b32;
          AMO_SWAP: r32 = b32;
          AMO_XOR:  r32 = a32 ^ b32;
          AMO_AND:  r32 = a32 & b32;
          AMO_OR:   r32 = a32 | b32;
          AMO_MIN:  r32 = ($signed(a32) < $signed(b32)) ? a32 : b32;
          AMO_MAX:  r32 = ($signed(a32) > $signed(b32)) ? a32 : b32;
          AMO_MINU: r32 = (a32 < b32) ? a32 : b32;
          AMO_MAXU: r32 = (a32 > b32) ? a32 : b32;
          default:  r32 = a32;
        endcase
        ref_new_field = {32'd0, cas_en_i ? (ref_cas_match ? b32 : a32) : r32};
      end
      default: begin
        bmask         = 8'hFF << lane_i;
        ref_cas_match = (a64 == e64);
        case (op_c)
          AMO_ADD:  r64 = a64 + b64;
          AMO_SWAP: r64 = b64;
          AMO_XOR:  r64 = a64 ^ b64;
          AMO_AND:  r64 = a64 & b64;
          AMO_OR:   r64 = a64 | b64;
          AMO_MIN:  r64 = ($signed(a64) < $signed(b64)) ? a64 : b64;
          AMO_MAX:  r64 = ($signed(a64) > $signed(b64)) ? a64 : b64;
          AMO_MINU: r64 = (a64 < b64) ? a64 : b64;
          AMO_MAXU: r64 = (a64 > b64) ? a64 : b64;
          default:  r64 = a64;
        endcase
        ref_new_field = cas_en_i ? (ref_cas_match ? b64 : a64) : r64;
      end
    endcase

    ref_cas_no_wr = cas_en_i && !ref_cas_match;
    for (int bi = 0; bi < 8; bi = bi + 1) begin
      logic [63:0] sh_v;
      sh_v = ref_new_field << {lane_i, 3'b000};
      ref_new_win[bi*8 +: 8] = bmask[bi] ? sh_v[bi*8 +: 8] : old_win_i[bi*8 +: 8];
    end
  end

`ifdef FORMAL
  always_comb begin
    // Constrain to architectural RV64A/Zabha/Zacas sizes
    assume((size_i == SZ_BYTE) || (size_i == SZ_HALF) || (size_i == SZ_WORD) || (size_i == SZ_DBL));

    // Exhaustive equivalence assertions
    assert(dut_new_win_w   == ref_new_win);
    assert(dut_cas_no_wr_w == ref_cas_no_wr);
    if (dut_cas_no_wr_w) begin
      assert(dut_new_win_w == old_win_i);
    end

`ifdef FORMAL_COVER
    // Non-vacuity cover points across sizes, signed/unsigned overflow corners, and AMOCAS
    cover(!cas_en_i && (size_i == SZ_DBL)  && (op_c == AMO_MIN)  && (old_win_i == 64'h8000_0000_0000_0000) && (operand_i == 64'h7FFF_FFFF_FFFF_FFFF) && (lane_i == 3'd0));
    cover(!cas_en_i && (size_i == SZ_WORD) && (op_c == AMO_MAX)  && (old_win_i[63:32] == 32'h8000_0000) && (operand_i[31:0] == 32'h7FFF_FFFF) && (lane_i == 3'd4));
    cover(!cas_en_i && (size_i == SZ_HALF) && (op_c == AMO_MINU) && (lane_i == 3'd2) && (old_win_i[31:16] == 16'h8000) && (operand_i[15:0] == 16'h0001));
    cover(!cas_en_i && (size_i == SZ_BYTE) && (op_c == AMO_ADD)  && (lane_i == 3'd5) && (old_win_i[47:40] == 8'hFF) && (operand_i[7:0] == 8'h02));
    cover( cas_en_i && (size_i == SZ_WORD) && (lane_i == 3'd4) &&  dut_cas_no_wr_w);
    cover( cas_en_i && (size_i == SZ_DBL)  && (lane_i == 3'd0) && !dut_cas_no_wr_w && (operand_i != old_win_i));
`endif
  end
`endif

endmodule
`default_nettype wire
