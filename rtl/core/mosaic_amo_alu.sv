// ============================================================================
// mosaic_amo_alu -- work package I-039: the atomic read-modify-write datapath.
//
// Pure combinational. Given the aligned doubleword the memory returned, the
// operand and the operation, it produces the doubleword to write back with the
// accessed field replaced. It knows the two things that decide the result and
// nothing else:
//
//   * the *width* (SZ_WORD / SZ_DBL) -- AMO*.W is a 32-bit operation whose
//     operand is the low 32 bits of rs2; AMO*.D is 64-bit;
//   * the *signedness of the comparison*, which is a property of the operation
//     and not of the access: AMOMIN/AMOMAX compare their operands as signed
//     two's-complement, AMOMINU/AMOMAXU as unsigned. Folding the two together
//     is the signed/unsigned-boundary defect the case names, and it is the
//     reason `amo_op` carries the operation rather than a single "signed" bit.
//
// The field is extracted by its lane, replaced, and shifted back, so a
// neighbouring byte of the doubleword is never disturbed.
// ============================================================================

`ifndef MOSAIC_AMO_ALU_SV_
`define MOSAIC_AMO_ALU_SV_

`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */

module mosaic_amo_alu (
    input  mosaic_pkg::amo_op_e op_i,
    input  logic [2:0]          size_i,     // mosaic_pkg::SZ_BYTE / SZ_HALF / SZ_WORD / SZ_DBL
    input  logic [2:0]          lane_i,     // addr[2:0], the field's byte offset
    input  logic [63:0]         old_win_i,  // the aligned doubleword read back
    input  logic [63:0]         operand_i,  // rs2, at lane 0 (swap value for Zacas)
    output logic [63:0]         new_win_o,  // old_win with the field replaced
    // Wave 13B-5 (Zacas): optional compare-and-swap inputs with safe defaults so
    // existing callers (mosaic_lsu_endpoint, standalone TBs) remain unchanged.
    input  logic                cas_en_i  = 1'b0,
    input  logic [63:0]         cas_exp_i = 64'd0
);

  // The arithmetic (non-comparison) operations, shared across all four Zabha/A widths.
  function automatic logic [7:0] arith_b(input mosaic_pkg::amo_op_e op,
                                         input logic [7:0] a,
                                         input logic [7:0] b);
    begin
      case (op)
        mosaic_pkg::AMO_ADD:  arith_b = a + b;
        mosaic_pkg::AMO_SWAP: arith_b = b;
        mosaic_pkg::AMO_XOR:  arith_b = a ^ b;
        mosaic_pkg::AMO_AND:  arith_b = a & b;
        mosaic_pkg::AMO_OR:   arith_b = a | b;
        default:              arith_b = a;
      endcase
    end
  endfunction

  function automatic logic [15:0] arith_h(input mosaic_pkg::amo_op_e op,
                                          input logic [15:0] a,
                                          input logic [15:0] b);
    begin
      case (op)
        mosaic_pkg::AMO_ADD:  arith_h = a + b;
        mosaic_pkg::AMO_SWAP: arith_h = b;
        mosaic_pkg::AMO_XOR:  arith_h = a ^ b;
        mosaic_pkg::AMO_AND:  arith_h = a & b;
        mosaic_pkg::AMO_OR:   arith_h = a | b;
        default:              arith_h = a;
      endcase
    end
  endfunction

  function automatic logic [31:0] arith_w(input mosaic_pkg::amo_op_e op,
                                          input logic [31:0] a,
                                          input logic [31:0] b);
    begin
      case (op)
        mosaic_pkg::AMO_ADD:  arith_w = a + b;
        mosaic_pkg::AMO_SWAP: arith_w = b;
        mosaic_pkg::AMO_XOR:  arith_w = a ^ b;
        mosaic_pkg::AMO_AND:  arith_w = a & b;
        mosaic_pkg::AMO_OR:   arith_w = a | b;
        default:              arith_w = a;
      endcase
    end
  endfunction

  function automatic logic [63:0] arith_d(input mosaic_pkg::amo_op_e op,
                                          input logic [63:0] a,
                                          input logic [63:0] b);
    begin
      case (op)
        mosaic_pkg::AMO_ADD:  arith_d = a + b;
        mosaic_pkg::AMO_SWAP: arith_d = b;
        mosaic_pkg::AMO_XOR:  arith_d = a ^ b;
        mosaic_pkg::AMO_AND:  arith_d = a & b;
        mosaic_pkg::AMO_OR:   arith_d = a | b;
        default:              arith_d = a;
      endcase
    end
  endfunction

`ifdef MOSAIC_AMO_MUTANT_MINMAX_SIGNED
  // NEGATIVE CONTROL: the signed and unsigned comparison operations are
  // exchanged, so AMOMIN/AMOMAX compare as unsigned and AMOMINU/AMOMAXU as
  // signed. The defect is invisible until an operand's top bit is set -- which
  // is exactly the boundary CASE=amo.linearization drives.
  function automatic logic [7:0] amo_b(input mosaic_pkg::amo_op_e op,
                                       input logic [7:0] a,
                                       input logic [7:0] b);
    begin
      case (op)
        mosaic_pkg::AMO_MIN:  amo_b = (a < b) ? a : b;
        mosaic_pkg::AMO_MAX:  amo_b = (a > b) ? a : b;
        mosaic_pkg::AMO_MINU: amo_b = ($signed(a) < $signed(b)) ? a : b;
        mosaic_pkg::AMO_MAXU: amo_b = ($signed(a) > $signed(b)) ? a : b;
        default:              amo_b = arith_b(op, a, b);
      endcase
    end
  endfunction

  function automatic logic [15:0] amo_h(input mosaic_pkg::amo_op_e op,
                                        input logic [15:0] a,
                                        input logic [15:0] b);
    begin
      case (op)
        mosaic_pkg::AMO_MIN:  amo_h = (a < b) ? a : b;
        mosaic_pkg::AMO_MAX:  amo_h = (a > b) ? a : b;
        mosaic_pkg::AMO_MINU: amo_h = ($signed(a) < $signed(b)) ? a : b;
        mosaic_pkg::AMO_MAXU: amo_h = ($signed(a) > $signed(b)) ? a : b;
        default:              amo_h = arith_h(op, a, b);
      endcase
    end
  endfunction

  function automatic logic [31:0] amo_w(input mosaic_pkg::amo_op_e op,
                                        input logic [31:0] a,
                                        input logic [31:0] b);
    begin
      case (op)
        mosaic_pkg::AMO_MIN:  amo_w = (a < b) ? a : b;
        mosaic_pkg::AMO_MAX:  amo_w = (a > b) ? a : b;
        mosaic_pkg::AMO_MINU: amo_w = ($signed(a) < $signed(b)) ? a : b;
        mosaic_pkg::AMO_MAXU: amo_w = ($signed(a) > $signed(b)) ? a : b;
        default:              amo_w = arith_w(op, a, b);
      endcase
    end
  endfunction

  function automatic logic [63:0] amo_d(input mosaic_pkg::amo_op_e op,
                                        input logic [63:0] a,
                                        input logic [63:0] b);
    begin
      case (op)
        mosaic_pkg::AMO_MIN:  amo_d = (a < b) ? a : b;
        mosaic_pkg::AMO_MAX:  amo_d = (a > b) ? a : b;
        mosaic_pkg::AMO_MINU: amo_d = ($signed(a) < $signed(b)) ? a : b;
        mosaic_pkg::AMO_MAXU: amo_d = ($signed(a) > $signed(b)) ? a : b;
        default:              amo_d = arith_d(op, a, b);
      endcase
    end
  endfunction
`else
  function automatic logic [7:0] amo_b(input mosaic_pkg::amo_op_e op,
                                       input logic [7:0] a,
                                       input logic [7:0] b);
    begin
      case (op)
        mosaic_pkg::AMO_MIN:  amo_b = ($signed(a) < $signed(b)) ? a : b;
        mosaic_pkg::AMO_MAX:  amo_b = ($signed(a) > $signed(b)) ? a : b;
        mosaic_pkg::AMO_MINU: amo_b = (a < b) ? a : b;
        mosaic_pkg::AMO_MAXU: amo_b = (a > b) ? a : b;
        default:              amo_b = arith_b(op, a, b);
      endcase
    end
  endfunction

  function automatic logic [15:0] amo_h(input mosaic_pkg::amo_op_e op,
                                        input logic [15:0] a,
                                        input logic [15:0] b);
    begin
      case (op)
        mosaic_pkg::AMO_MIN:  amo_h = ($signed(a) < $signed(b)) ? a : b;
        mosaic_pkg::AMO_MAX:  amo_h = ($signed(a) > $signed(b)) ? a : b;
        mosaic_pkg::AMO_MINU: amo_h = (a < b) ? a : b;
        mosaic_pkg::AMO_MAXU: amo_h = (a > b) ? a : b;
        default:              amo_h = arith_h(op, a, b);
      endcase
    end
  endfunction

  function automatic logic [31:0] amo_w(input mosaic_pkg::amo_op_e op,
                                        input logic [31:0] a,
                                        input logic [31:0] b);
    begin
      case (op)
        mosaic_pkg::AMO_MIN:  amo_w = ($signed(a) < $signed(b)) ? a : b;
        mosaic_pkg::AMO_MAX:  amo_w = ($signed(a) > $signed(b)) ? a : b;
        mosaic_pkg::AMO_MINU: amo_w = (a < b) ? a : b;
        mosaic_pkg::AMO_MAXU: amo_w = (a > b) ? a : b;
        default:              amo_w = arith_w(op, a, b);
      endcase
    end
  endfunction

  function automatic logic [63:0] amo_d(input mosaic_pkg::amo_op_e op,
                                        input logic [63:0] a,
                                        input logic [63:0] b);
    begin
      case (op)
        mosaic_pkg::AMO_MIN:  amo_d = ($signed(a) < $signed(b)) ? a : b;
        mosaic_pkg::AMO_MAX:  amo_d = ($signed(a) > $signed(b)) ? a : b;
        mosaic_pkg::AMO_MINU: amo_d = (a < b) ? a : b;
        mosaic_pkg::AMO_MAXU: amo_d = (a > b) ? a : b;
        default:              amo_d = arith_d(op, a, b);
      endcase
    end
  endfunction
`endif

  logic [63:0] old_field_c;
  logic [63:0] new_field_c;
  logic [63:0] mask_c;
  logic        cas_match_c;

  assign old_field_c = old_win_i >> {lane_i, 3'b000};

  always_comb begin
    cas_match_c = 1'b0;
    case (size_i)
      mosaic_pkg::SZ_BYTE: begin
        mask_c      = 64'h0000_0000_0000_00FF;
        cas_match_c = (old_field_c[7:0] == cas_exp_i[7:0]);
        if (cas_en_i) begin
          new_field_c = cas_match_c ? {56'd0, operand_i[7:0]} : {56'd0, old_field_c[7:0]};
        end else begin
          new_field_c = {56'd0, amo_b(op_i, old_field_c[7:0], operand_i[7:0])};
        end
      end
      mosaic_pkg::SZ_HALF: begin
        mask_c      = 64'h0000_0000_0000_FFFF;
        cas_match_c = (old_field_c[15:0] == cas_exp_i[15:0]);
        if (cas_en_i) begin
          new_field_c = cas_match_c ? {48'd0, operand_i[15:0]} : {48'd0, old_field_c[15:0]};
        end else begin
          new_field_c = {48'd0, amo_h(op_i, old_field_c[15:0], operand_i[15:0])};
        end
      end
      mosaic_pkg::SZ_WORD: begin
        mask_c      = 64'h0000_0000_FFFF_FFFF;
        cas_match_c = (old_field_c[31:0] == cas_exp_i[31:0]);
        if (cas_en_i) begin
          new_field_c = cas_match_c ? {32'd0, operand_i[31:0]} : {32'd0, old_field_c[31:0]};
        end else begin
          new_field_c = {32'd0, amo_w(op_i, old_field_c[31:0], operand_i[31:0])};
        end
      end
      default: begin
        mask_c      = 64'hFFFF_FFFF_FFFF_FFFF;
        cas_match_c = (old_field_c == cas_exp_i);
        if (cas_en_i) begin
          new_field_c = cas_match_c ? operand_i : old_field_c;
        end else begin
          new_field_c = amo_d(op_i, old_field_c, operand_i);
        end
      end
    endcase
  end

  assign new_win_o = (old_win_i & ~(mask_c << {lane_i, 3'b000})) |
                     ((new_field_c & mask_c) << {lane_i, 3'b000});

endmodule

`endif  // MOSAIC_AMO_ALU_SV_
