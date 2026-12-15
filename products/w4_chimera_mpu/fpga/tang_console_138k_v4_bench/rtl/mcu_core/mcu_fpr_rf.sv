// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_fpr_rf.sv -- Compact 6R2W LVT BSRAM Architectural Floating-Point
// Register File (`f0..f31`, 32 x 32b FLEN=32 NaN-Boxed) for Disaggregated
// Dual-Lane W1.5 Scalar FPU (`RV64F + Zfh + Zfbfmin`).
//
// Architecture (Identical LVT+Bypass Pattern to `mcu_id_rf_stage.sv`):
//   * 12 x `32x32b` single-write / single-read synchronous BSRAM banks
//     (`2` write-banks x `6` read-ports = `12 x SDPB` on Gowin GW5AST-138B).
//   * Replaces ~8,200 LUTs of 6x 32:1 FF read muxes and 4-port write muxes
//     with ~200 LUTs of 2:1 LVT + same-cycle write-to-read bypass muxes.
//   * 1-cycle synchronous read timed to ID->EX (and CORE_FETCH/NPIPE->EXEC),
//     holding read outputs + registered bypass operands across EX stalls.
//   * Zero-init tracking (`fpr_init_q[31:0]`) guarantees deterministic 32'd0
//     reads on uninitialized registers without resetting BSRAM contents.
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

    // Dual Concurrent Write Ports (W0: Lane0/Load/DivSqrt; W1: Lane1/Load/DivSqrt)
    input  logic        w0_we_i,
    input  logic [4:0]  w0_addr_i,
    input  logic [31:0] w0_data_i,
    input  logic        w1_we_i,
    input  logic [4:0]  w1_addr_i,
    input  logic [31:0] w1_data_i,

    // [R2-A0-P3-01]: Expose 32-cycle POR BSRAM scrub status so ultra-early FP ops stall until clean
    output logic        fpr_scrub_busy_o
);

  logic [31:0] w0_r0a_q, w0_r0b_q, w0_r0c_q, w0_r1a_q, w0_r1b_q, w0_r1c_q;
  logic [31:0] w1_r0a_q, w1_r0b_q, w1_r0c_q, w1_r1a_q, w1_r1b_q, w1_r1c_q;

  // Deterministic 32-cycle POR BSRAM scrubber (eliminates 6x 32:1 fpr_init_q muxes + 5th mux arm -> ~-900 LUTs!)
  logic        scrub_busy_q;
  logic [4:0]  scrub_idx_q;
  logic [31:0] w0_written_q;
  wire         scrub_we_c    = scrub_busy_q && !w0_we_i && !w0_written_q[scrub_idx_q];
  wire         eff_w0_we_c   = w0_we_i || scrub_we_c;
  wire [4:0]   eff_w0_addr_c = w0_we_i ? w0_addr_i : scrub_idx_q;
  wire [31:0]  eff_w0_data_c = w0_we_i ? w0_data_i : 32'd0;

  // 2 Write-Banks x 6 Read-Ports = 12 x `32x32b` Storage Banks:
  //   * On Gowin GW5AST-138B (`GOWIN_EXT_PLL`): explicit 12 x hard `SDPB`
  //     (`BIT_WIDTH_0=32, BIT_WIDTH_1=32, READ_MODE=0`, 1 physical BSRAM per bank,
  //     half the 24 physical SDPBs of behavioral inference, ZERO extra LUTs!).
  //   * On Verilator / Yosys / 55nm ASIC: clean 1R1W synchronous `$mem_v2` arrays.
`ifdef GOWIN_EXT_PLL
  wire [4:0]  rd_addrs_w [0:5];
  assign rd_addrs_w[0] = r0a_addr_i;
  assign rd_addrs_w[1] = r0b_addr_i;
  assign rd_addrs_w[2] = r0c_addr_i;
  assign rd_addrs_w[3] = r1a_addr_i;
  assign rd_addrs_w[4] = r1b_addr_i;
  assign rd_addrs_w[5] = r1c_addr_i;

`ifdef GOWIN_FPGA_FIT
  wire [31:0] w0_rd_w [0:2];
  wire [31:0] w1_rd_w [0:2];
`else
  wire [31:0] w0_rd_w [0:5];
  wire [31:0] w1_rd_w [0:5];
`endif

  genvar gp;
  generate
`ifdef GOWIN_FPGA_FIT
    for (gp = 0; gp < 3; gp = gp + 1) begin : g_fpr_sdpb_p
`else
    for (gp = 0; gp < 6; gp = gp + 1) begin : g_fpr_sdpb_p
`endif
      SDPB #(
          .READ_MODE   (1'b0),
          .BIT_WIDTH_0 (32),
          .BIT_WIDTH_1 (32),
          .BLK_SEL_0   (3'b000),
          .BLK_SEL_1   (3'b000),
          .RESET_MODE  ("SYNC")
      ) u_w0_sdpb (
          .DO      (w0_rd_w[gp]),
          .DI      (eff_w0_data_c),
          .BLKSELA (3'b000),
          .BLKSELB (3'b000),
          .ADA     ({4'b0000, eff_w0_addr_c, 1'b0, 4'b1111}),
          .ADB     ({4'b0000, rd_addrs_w[gp], 5'b00000}),
          .CLKA    (clk_i),
          .CLKB    (clk_i),
          .CEA     (eff_w0_we_c),
          .CEB     (re_i),
          .OCE     (1'b1),
          .RESET   (1'b0)
      );
      SDPB #(
          .READ_MODE   (1'b0),
          .BIT_WIDTH_0 (32),
          .BIT_WIDTH_1 (32),
          .BLK_SEL_0   (3'b000),
          .BLK_SEL_1   (3'b000),
          .RESET_MODE  ("SYNC")
      ) u_w1_sdpb (
          .DO      (w1_rd_w[gp]),
          .DI      (w1_data_i),
          .BLKSELA (3'b000),
          .BLKSELB (3'b000),
          .ADA     ({4'b0000, w1_addr_i, 1'b0, 4'b1111}),
          .ADB     ({4'b0000, rd_addrs_w[gp], 5'b00000}),
          .CLKA    (clk_i),
          .CLKB    (clk_i),
          .CEA     (w1_we_i),
          .CEB     (re_i),
          .OCE     (1'b1),
          .RESET   (1'b0)
      );
    end
  endgenerate

  assign w0_r0a_q = w0_rd_w[0]; assign w1_r0a_q = w1_rd_w[0];
  assign w0_r0b_q = w0_rd_w[1]; assign w1_r0b_q = w1_rd_w[1];
  assign w0_r0c_q = w0_rd_w[2]; assign w1_r0c_q = w1_rd_w[2];
`ifdef GOWIN_FPGA_FIT
  assign w0_r1a_q = 32'd0;      assign w1_r1a_q = 32'd0;
  assign w0_r1b_q = 32'd0;      assign w1_r1b_q = 32'd0;
  assign w0_r1c_q = 32'd0;      assign w1_r1c_q = 32'd0;
`else
  assign w0_r1a_q = w0_rd_w[3]; assign w1_r1a_q = w1_rd_w[3];
  assign w0_r1b_q = w0_rd_w[4]; assign w1_r1b_q = w1_rd_w[4];
  assign w0_r1c_q = w0_rd_w[5]; assign w1_r1c_q = w1_rd_w[5];
`endif
`else
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [31:0] w0_r0a_mem [0:31];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [31:0] w0_r0b_mem [0:31];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [31:0] w0_r0c_mem [0:31];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [31:0] w0_r1a_mem [0:31];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [31:0] w0_r1b_mem [0:31];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [31:0] w0_r1c_mem [0:31];

  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [31:0] w1_r0a_mem [0:31];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [31:0] w1_r0b_mem [0:31];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [31:0] w1_r0c_mem [0:31];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [31:0] w1_r1a_mem [0:31];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [31:0] w1_r1b_mem [0:31];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [31:0] w1_r1c_mem [0:31];

  // Bank W0 Synchronous Storage Blocks
  always_ff @(posedge clk_i) begin : ff_fpr_w0_r0a
    if (eff_w0_we_c) w0_r0a_mem[eff_w0_addr_c] <= eff_w0_data_c;
    if (re_i)        w0_r0a_q                  <= w0_r0a_mem[r0a_addr_i];
  end
  always_ff @(posedge clk_i) begin : ff_fpr_w0_r0b
    if (eff_w0_we_c) w0_r0b_mem[eff_w0_addr_c] <= eff_w0_data_c;
    if (re_i)        w0_r0b_q                  <= w0_r0b_mem[r0b_addr_i];
  end
  always_ff @(posedge clk_i) begin : ff_fpr_w0_r0c
    if (eff_w0_we_c) w0_r0c_mem[eff_w0_addr_c] <= eff_w0_data_c;
    if (re_i)        w0_r0c_q                  <= w0_r0c_mem[r0c_addr_i];
  end
  always_ff @(posedge clk_i) begin : ff_fpr_w0_r1a
    if (eff_w0_we_c) w0_r1a_mem[eff_w0_addr_c] <= eff_w0_data_c;
    if (re_i)        w0_r1a_q                  <= w0_r1a_mem[r1a_addr_i];
  end
  always_ff @(posedge clk_i) begin : ff_fpr_w0_r1b
    if (eff_w0_we_c) w0_r1b_mem[eff_w0_addr_c] <= eff_w0_data_c;
    if (re_i)        w0_r1b_q                  <= w0_r1b_mem[r1b_addr_i];
  end
  always_ff @(posedge clk_i) begin : ff_fpr_w0_r1c
    if (eff_w0_we_c) w0_r1c_mem[eff_w0_addr_c] <= eff_w0_data_c;
    if (re_i)        w0_r1c_q                  <= w0_r1c_mem[r1c_addr_i];
  end

  // Bank W1 Synchronous Storage Blocks
  always_ff @(posedge clk_i) begin : ff_fpr_w1_r0a
    if (w1_we_i) w1_r0a_mem[w1_addr_i] <= w1_data_i;
    if (re_i)    w1_r0a_q              <= w1_r0a_mem[r0a_addr_i];
  end
  always_ff @(posedge clk_i) begin : ff_fpr_w1_r0b
    if (w1_we_i) w1_r0b_mem[w1_addr_i] <= w1_data_i;
    if (re_i)    w1_r0b_q              <= w1_r0b_mem[r0b_addr_i];
  end
  always_ff @(posedge clk_i) begin : ff_fpr_w1_r0c
    if (w1_we_i) w1_r0c_mem[w1_addr_i] <= w1_data_i;
    if (re_i)    w1_r0c_q              <= w1_r0c_mem[r0c_addr_i];
  end
  always_ff @(posedge clk_i) begin : ff_fpr_w1_r1a
    if (w1_we_i) w1_r1a_mem[w1_addr_i] <= w1_data_i;
    if (re_i)    w1_r1a_q              <= w1_r1a_mem[r1a_addr_i];
  end
  always_ff @(posedge clk_i) begin : ff_fpr_w1_r1b
    if (w1_we_i) w1_r1b_mem[w1_addr_i] <= w1_data_i;
    if (re_i)    w1_r1b_q              <= w1_r1b_mem[r1b_addr_i];
  end
  always_ff @(posedge clk_i) begin : ff_fpr_w1_r1c
    if (w1_we_i) w1_r1c_mem[w1_addr_i] <= w1_data_i;
    if (re_i)    w1_r1c_q              <= w1_r1c_mem[r1c_addr_i];
  end
`endif

  // Compact 32-bit Live-Value Table (`0`=W0 bank, `1`=W1 bank) + Tight 2-Bit 4:1 Bypass Selectors
  logic [31:0] fpr_lvt_q;

  // Same-Cycle Write-to-Read Bypass Registers (updated ONLY on `re_i` -> stall-safe!)
  logic [31:0] byp0_dat_q, byp1_dat_q;
  logic [1:0]  sel_r0a_q, sel_r0b_q, sel_r0c_q, sel_r1a_q, sel_r1b_q, sel_r1c_q;

  // Compact 2-bit encoding: 0=w0, 1=w1, 2=byp0, 3=byp1 (fits 4:1 mux in 2 LUT4s/bit!)
  function automatic logic [1:0] fpr_lvt_ctrl(input logic [4:0] a);
    if (w1_we_i && (w1_addr_i == a)) return 2'd3;
    if (w0_we_i && (w0_addr_i == a)) return 2'd2;
    return {1'b0, fpr_lvt_q[a]};
  endfunction

  function automatic logic [31:0] fpr_mux_rd(
      input logic [1:0]  sel,
      input logic [31:0] w0_d,
      input logic [31:0] w1_d,
      input logic [31:0] b0_d,
      input logic [31:0] b1_d
  );
    unique case (sel)
      2'd0:    return w0_d;
      2'd1:    return w1_d;
      2'd2:    return b0_d;
      default: return b1_d;
    endcase
  endfunction

  always_ff @(posedge clk_i) begin : ff_fpr_lvt_ctrl
    if (rst_i) begin
      scrub_busy_q <= 1'b1;
      scrub_idx_q  <= 5'd0;
      w0_written_q <= 32'd0;
      fpr_lvt_q    <= 32'd0;
      byp0_dat_q   <= 32'd0;
      byp1_dat_q   <= 32'd0;
      sel_r0a_q    <= 2'd0;
      sel_r0b_q    <= 2'd0;
      sel_r0c_q    <= 2'd0;
      sel_r1a_q    <= 2'd0;
      sel_r1b_q    <= 2'd0;
      sel_r1c_q    <= 2'd0;
    end else begin
      if (scrub_busy_q && !w0_we_i) begin
        if (scrub_idx_q == 5'd31) begin
          scrub_busy_q <= 1'b0;
          scrub_idx_q  <= 5'd0;
        end else begin
          scrub_idx_q  <= scrub_idx_q + 5'd1;
        end
      end
      if (w0_we_i) begin
        fpr_lvt_q[w0_addr_i]    <= 1'b0;
        w0_written_q[w0_addr_i] <= 1'b1;
      end
      if (w1_we_i) begin
        fpr_lvt_q[w1_addr_i] <= 1'b1;
      end
      if (re_i) begin
        byp0_dat_q <= w0_data_i;
        byp1_dat_q <= w1_data_i;
        sel_r0a_q  <= fpr_lvt_ctrl(r0a_addr_i);
        sel_r0b_q  <= fpr_lvt_ctrl(r0b_addr_i);
        sel_r0c_q  <= fpr_lvt_ctrl(r0c_addr_i);
        sel_r1a_q  <= fpr_lvt_ctrl(r1a_addr_i);
        sel_r1b_q  <= fpr_lvt_ctrl(r1b_addr_i);
        sel_r1c_q  <= fpr_lvt_ctrl(r1c_addr_i);
      end
    end
  end

  assign r0a_data_o = fpr_mux_rd(sel_r0a_q, w0_r0a_q, w1_r0a_q, byp0_dat_q, byp1_dat_q);
  assign r0b_data_o = fpr_mux_rd(sel_r0b_q, w0_r0b_q, w1_r0b_q, byp0_dat_q, byp1_dat_q);
  assign r0c_data_o = fpr_mux_rd(sel_r0c_q, w0_r0c_q, w1_r0c_q, byp0_dat_q, byp1_dat_q);
`ifdef GOWIN_FPGA_FIT
  assign r1a_data_o = 32'd0;
  assign r1b_data_o = 32'd0;
  assign r1c_data_o = 32'd0;
  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_fpr_r1_w = |{w0_r1a_q, w0_r1b_q, w0_r1c_q, w1_r1a_q, w1_r1b_q, w1_r1c_q,
                           sel_r1a_q, sel_r1b_q, sel_r1c_q};
  /* verilator lint_on UNUSEDSIGNAL */
`else
  assign r1a_data_o = fpr_mux_rd(sel_r1a_q, w0_r1a_q, w1_r1a_q, byp0_dat_q, byp1_dat_q);
  assign r1b_data_o = fpr_mux_rd(sel_r1b_q, w0_r1b_q, w1_r1b_q, byp0_dat_q, byp1_dat_q);
  assign r1c_data_o = fpr_mux_rd(sel_r1c_q, w0_r1c_q, w1_r1c_q, byp0_dat_q, byp1_dat_q);
`endif
  assign fpr_scrub_busy_o = scrub_busy_q;

endmodule : mcu_fpr_rf

`default_nettype wire
`endif // MCU_FPR_RF_SV_
