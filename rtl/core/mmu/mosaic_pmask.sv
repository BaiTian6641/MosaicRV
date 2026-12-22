// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// rtl/core/mmu/mosaic_pmask.sv -- Reusable Pointer-Masking Engine (W4 v3.1)
//
// Implements RVA23 mandatory Supm / Ssnpm / Smnpm (PMLEN = 0, 7, 16) plus
// ARMv8-A Top-Byte-Ignore (TBI, PMLEN = 8) and JS/Python 16-bit tag erase
// in a single pure-combinational block (0 latches, 0 guest opcodes).
//
// Specification (RISC-V Zjpm/Supm 17.1.2.2 & ARMv8-A TCR_EL1.TBI):
//   * When enable_i == 0 or pmlen_i == 0: passthrough (va_out_o = va_in_i).
//   * When paged_mode_i == 1 (virtual/paged translation active):
//       Signed canonical extension -- top PMLEN bits are replaced with copies
//       of bit (63 - PMLEN):
//         PMLEN = 7:  {{ 7{va[56]}}, va[56:0]}
//         PMLEN = 8:  {{ 8{va[55]}}, va[55:0]}
//         PMLEN = 16: {{16{va[47]}}, va[47:0]}
//   * When paged_mode_i == 0 (Bare / physical mode per RVA23 Zjpm/Supm):
//       Unsigned zero extension -- top PMLEN bits are cleared to zero:
//         PMLEN = 7:  { 7'd0, va[56:0]}
//         PMLEN = 8:  { 8'd0, va[55:0]}
//         PMLEN = 16: {16'd0, va[47:0]}
//   * Unsupported PMLEN values fail safely to passthrough (masked_o = 1'b0).
// ============================================================================

`ifndef MOSAIC_PMASK_SV_
`define MOSAIC_PMASK_SV_

module mosaic_pmask (
    input  logic [63:0] va_in_i,
    input  logic [4:0]  pmlen_i,       // 0=off, 7=RV7, 8=ARM64 TBI, 16=RV16/tag
    input  logic        paged_mode_i,  // 1=sign-extend (paged), 0=zero-extend (Bare)
    input  logic        enable_i,      // 1=apply pointer masking, 0=bypass
    output logic [63:0] va_out_o,
    output logic        masked_o
);

  localparam logic [4:0] PMLEN_OFF  = 5'd0;
  localparam logic [4:0] PMLEN_RV7  = 5'd7;
  localparam logic [4:0] PMLEN_ARM8 = 5'd8;
  localparam logic [4:0] PMLEN_RV16 = 5'd16;

  always_comb begin
    va_out_o = va_in_i;
    masked_o = 1'b0;
    if (enable_i) begin
      case (pmlen_i)
        PMLEN_RV7: begin
          va_out_o = paged_mode_i ? {{7{va_in_i[56]}},  va_in_i[56:0]}
                                  : {7'd0,              va_in_i[56:0]};
          masked_o = 1'b1;
        end
        PMLEN_ARM8: begin
          va_out_o = paged_mode_i ? {{8{va_in_i[55]}},  va_in_i[55:0]}
                                  : {8'd0,              va_in_i[55:0]};
          masked_o = 1'b1;
        end
        PMLEN_RV16: begin
          va_out_o = paged_mode_i ? {{16{va_in_i[47]}}, va_in_i[47:0]}
                                  : {16'd0,             va_in_i[47:0]};
          masked_o = 1'b1;
        end
        PMLEN_OFF: begin
          va_out_o = va_in_i;
          masked_o = 1'b0;
        end
        default: begin
          va_out_o = va_in_i;
          masked_o = 1'b0;
        end
      endcase
    end
  end

endmodule

`endif  // MOSAIC_PMASK_SV_
