// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_fpr_rf.sv (ICsprout55 55nm ASIC FF Register-File Override)
//
// 100% port- and cycle-exact 6R2W `32 x 32b` Architectural Floating-Point
// Register File (`f0..f31`, 1,024 FFs) replacing the 12-copy FPGA LVT-BSRAM
// structure with a single compact stdcell FF bank on 55nm ASIC (zero redundant
// storage copies, zero `$mem_v2`, exact 1-cycle registered read + same-cycle
// write-to-read bypass semantics).
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
// ============================================================================

`ifndef MCU_FPR_RF_SV_
`define MCU_FPR_RF_SV_

`default_nettype none

module mcu_fpr_rf (
    input  logic        clk_i,
    input  logic        rst_i,

    // Synchronous 6-Port Read Interface (Sampled on `re_i`, held across stalls!)
    input  logic        re_i,
    input  logic [4:0]  r0a_addr_i,
    input  logic [4:0]  r0b_addr_i,
    input  logic [4:0]  r0c_addr_i,
    input  logic [4:0]  r1a_addr_i,
    input  logic [4:0]  r1b_addr_i,
    input  logic [4:0]  r1c_addr_i,

    output logic [31:0] r0a_data_o,
    output logic [31:0] r0b_data_o,
    output logic [31:0] r0c_data_o,
    output logic [31:0] r1a_data_o,
    output logic [31:0] r1b_data_o,
    output logic [31:0] r1c_data_o,

    // Dual Concurrent Write Ports (W1 > W0 priority on same address)
    input  logic        w0_we_i,
    input  logic [4:0]  w0_addr_i,
    input  logic [31:0] w0_data_i,
    input  logic        w1_we_i,
    input  logic [4:0]  w1_addr_i,
    input  logic [31:0] w1_data_i,

    // [R2-A0-P3-01]: ASIC FF-based FPR resets in 1 cycle (always 0!)
    output logic        fpr_scrub_busy_o
);

  logic [31:0] fpr_q [0:31];
  logic [31:0] r0a_q, r0b_q, r0c_q, r1a_q, r1b_q, r1c_q;

  function automatic logic [31:0] read_with_byp(input logic [4:0] a);
    if (w1_we_i && (w1_addr_i == a)) return w1_data_i;
    if (w0_we_i && (w0_addr_i == a)) return w0_data_i;
    return fpr_q[a];
  endfunction

  always_ff @(posedge clk_i) begin : ff_fpr_array
    if (rst_i) begin
      for (int i = 0; i < 32; i = i + 1) fpr_q[i] <= 32'd0;
      r0a_q <= 32'd0;
      r0b_q <= 32'd0;
      r0c_q <= 32'd0;
      r1a_q <= 32'd0;
      r1b_q <= 32'd0;
      r1c_q <= 32'd0;
    end else begin
      if (w0_we_i) fpr_q[w0_addr_i] <= w0_data_i;
      if (w1_we_i) fpr_q[w1_addr_i] <= w1_data_i;
      if (re_i) begin
        r0a_q <= read_with_byp(r0a_addr_i);
        r0b_q <= read_with_byp(r0b_addr_i);
        r0c_q <= read_with_byp(r0c_addr_i);
        r1a_q <= read_with_byp(r1a_addr_i);
        r1b_q <= read_with_byp(r1b_addr_i);
        r1c_q <= read_with_byp(r1c_addr_i);
      end
    end
  end

  assign r0a_data_o = r0a_q;
  assign r0b_data_o = r0b_q;
  assign r0c_data_o = r0c_q;
  assign r1a_data_o = r1a_q;
  assign r1b_data_o = r1b_q;
  assign r1c_data_o = r1c_q;
  assign fpr_scrub_busy_o = 1'b0;

endmodule : mcu_fpr_rf

`default_nettype wire
`endif // MCU_FPR_RF_SV_
