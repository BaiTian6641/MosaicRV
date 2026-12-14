// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_amo_alu_a0.sv -- Formal Equivalence Harness for `mcu_amo_alu.sv`
//
// Proves exhaustive combinational equivalence of the single-subtractor
// `mcu_amo_alu` against an independent behavioral RV64A + Zabha + Zacas
// reference across ALL naturally-aligned architectural widths (`.B/.H/.W/.D`),
// ALL legal aligned lanes, ALL 9 AMO ops (`ADD/SWAP/XOR/AND/OR/MIN/MAX/MINU/
// MAXU`), and `AMOCAS`, explicitly asserting:
//   1. Full 8b/16b/32b/64b width preservation with ZERO byte clipping
//      (fixes the [A0-P0-04]/[A0-P2-02] mirrored shift-truncation bug!)
//   2. Exact preservation of all non-target bytes in the 64-bit window
//   3. Exact `cas_no_wr_o == (cas_en_i && !cas_match)` and zero memory mutation
//      when `AMOCAS` fails (`dut_new_win_w == old_win_i`).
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

  // Independent naturally-aligned behavioral RV64A + Zabha + Zacas reference
  // (explicit aligned slice indexing -- ZERO shift-mask truncation mirroring!)
  logic [7:0]  ref_res8;
  logic [15:0] ref_res16;
  logic [31:0] ref_res32;
  logic [63:0] ref_res64;
  logic [63:0] ref_new_win;
  logic        ref_cas_match;
  logic        ref_cas_no_wr;

  wire [5:0] bit_off_b_c = {lane_i,        3'b000};
  wire [5:0] bit_off_h_c = {lane_i[2:1],   4'b0000};
  wire [5:0] bit_off_w_c = {lane_i[2],     5'b00000};
  wire [5:0] bit_off_w_other_c = {~lane_i[2], 5'b00000};

  always_comb begin : comb_ref
    logic [7:0]  a8,  b8,  e8,  r8;
    logic [15:0] a16, b16, e16, r16;
    logic [31:0] a32, b32, e32, r32;
    logic [63:0] a64, b64, e64, r64;

    a8  = old_win_i[bit_off_b_c +: 8];   b8  = operand_i[7:0];   e8  = cas_exp_i[7:0];
    a16 = old_win_i[bit_off_h_c +: 16];  b16 = operand_i[15:0];  e16 = cas_exp_i[15:0];
    a32 = old_win_i[bit_off_w_c +: 32];  b32 = operand_i[31:0];  e32 = cas_exp_i[31:0];
    a64 = old_win_i[63:0];               b64 = operand_i[63:0];  e64 = cas_exp_i[63:0];

    r8  = a8;  r16 = a16; r32 = a32; r64 = a64;
    ref_res8      = a8;
    ref_res16     = a16;
    ref_res32     = a32;
    ref_res64     = a64;
    ref_cas_match = 1'b0;
    ref_new_win   = old_win_i;

    case (size_i)
      SZ_BYTE: begin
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
        ref_res8 = cas_en_i ? (ref_cas_match ? b8 : a8) : r8;
        ref_new_win[bit_off_b_c +: 8] = ref_res8;
      end
      SZ_HALF: begin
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
        ref_res16 = cas_en_i ? (ref_cas_match ? b16 : a16) : r16;
        ref_new_win[bit_off_h_c +: 16] = ref_res16;
      end
      SZ_WORD: begin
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
        ref_res32 = cas_en_i ? (ref_cas_match ? b32 : a32) : r32;
        ref_new_win[bit_off_w_c +: 32] = ref_res32;
      end
      default: begin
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
        ref_res64   = cas_en_i ? (ref_cas_match ? b64 : a64) : r64;
        ref_new_win = ref_res64;
      end
    endcase

    ref_cas_no_wr = cas_en_i && !ref_cas_match;
  end

`ifdef FORMAL
  always_comb begin
    // Architectural RV64A/Zabha/Zacas sizes AND mandatory natural alignment!
    assume((size_i == SZ_BYTE) || (size_i == SZ_HALF) || (size_i == SZ_WORD) || (size_i == SZ_DBL));
    if (size_i == SZ_HALF) assume(lane_i[0] == 1'b0);
    if (size_i == SZ_WORD) assume(lane_i[1:0] == 2'b00);
    if (size_i == SZ_DBL)  assume(lane_i == 3'd0);

    // 1. Exhaustive window & AMOCAS flag equivalence
    assert(dut_new_win_w   == ref_new_win);
    assert(dut_cas_no_wr_w == ref_cas_no_wr);
    if (dut_cas_no_wr_w) begin
      assert(dut_new_win_w == old_win_i);
    end

    // 2. Explicit full-width preservation & zero byte clipping assertions
    if (size_i == SZ_DBL) begin
      assert(dut_new_win_w[63:32] == ref_res64[63:32]);
      assert(dut_new_win_w[31:0]  == ref_res64[31:0]);
    end else if (size_i == SZ_WORD) begin
      assert(dut_new_win_w[bit_off_w_c +: 32]       == ref_res32);
      assert(dut_new_win_w[bit_off_w_other_c +: 32] == old_win_i[bit_off_w_other_c +: 32]);
    end else if (size_i == SZ_HALF) begin
      assert(dut_new_win_w[bit_off_h_c +: 16] == ref_res16);
      for (int bi = 0; bi < 8; bi = bi + 1) begin
        if ((bi[2:1] != lane_i[2:1])) begin
          assert(dut_new_win_w[bi*8 +: 8] == old_win_i[bi*8 +: 8]);
        end
      end
    end else begin
      assert(dut_new_win_w[bit_off_b_c +: 8] == ref_res8);
      for (int bi = 0; bi < 8; bi = bi + 1) begin
        if (bi[2:0] != lane_i) begin
          assert(dut_new_win_w[bi*8 +: 8] == old_win_i[bi*8 +: 8]);
        end
      end
    end

`ifdef FORMAL_COVER
    // Non-vacuity covers across aligned widths, signed overflow, carry across bit 31->32, & AMOCAS
    cover(!cas_en_i && (size_i == SZ_DBL)  && (op_c == AMO_ADD)  && (lane_i == 3'd0) &&
          (old_win_i == 64'h0000_0000_FFFF_FFFF) && (operand_i == 64'h0000_0001_0000_0001) &&
          (dut_new_win_w == 64'h0000_0002_0000_0000));
    cover(!cas_en_i && (size_i == SZ_DBL)  && (op_c == AMO_MIN)  && (lane_i == 3'd0) &&
          (old_win_i == 64'h8000_0000_0000_0000) && (operand_i == 64'h7FFF_FFFF_FFFF_FFFF));
    cover(!cas_en_i && (size_i == SZ_WORD) && (op_c == AMO_MAX)  && (lane_i == 3'd4) &&
          (old_win_i[63:32] == 32'h8000_0000) && (operand_i[31:0] == 32'h7FFF_FFFF));
    cover(!cas_en_i && (size_i == SZ_HALF) && (op_c == AMO_MINU) && (lane_i == 3'd6) &&
          (old_win_i[63:48] == 16'h8000) && (operand_i[15:0] == 16'h0001));
    cover(!cas_en_i && (size_i == SZ_BYTE) && (op_c == AMO_ADD)  && (lane_i == 3'd7) &&
          (old_win_i[63:56] == 8'hFF) && (operand_i[7:0] == 8'h02));
    cover( cas_en_i && (size_i == SZ_WORD) && (lane_i == 3'd4) &&  dut_cas_no_wr_w && (operand_i[31:0] != old_win_i[63:32]));
    cover( cas_en_i && (size_i == SZ_DBL)  && (lane_i == 3'd0) && !dut_cas_no_wr_w && (operand_i != old_win_i));
`endif
  end
`endif

endmodule
`default_nettype wire
