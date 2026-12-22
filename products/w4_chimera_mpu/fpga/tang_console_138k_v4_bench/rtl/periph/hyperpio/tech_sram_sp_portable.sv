// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tech_sram_sp_portable.sv -- Portable Single-Port Dual 256x16 (256x32b)
// Byte-Masked Synchronous SRAM Wrapper for HyperPIO v2.1 DMEM.
//
// Targets:
//   * Default (`SYNTHESIS` / FPGA / Verilator / Generic ASIC):
//       Clean synchronous 1-cycle-read single-port dual 256x16 byte-masked RAM
//       split into 4 byte lanes (`lo_b0, lo_b1, hi_b0, hi_b1`) for zero-latch
//       Block RAM inference on Gowin GW5A BSRAM, Xilinx UltraScale+ RAMB18E2,
//       and generic SRAM compilers.
//   * `HYPERPIO_ASIC_IHP130`:
//       Dual parallel IHP SG13CMOS5L `RM_IHPSG13_1P_256x16_c2_bm_bist` macros.
//   * `FORMAL` (unless `FORMAL_DMEM_EXACT` is defined):
//       Sound `(* anyseq *)` over-approximation preventing 8,192-bit array
//       state explosion during unbounded k-induction proofs.
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, zero $div/$mod.
// ============================================================================

`ifndef TECH_SRAM_SP_PORTABLE_SV_
`define TECH_SRAM_SP_PORTABLE_SV_

`default_nettype none

module tech_sram_sp_portable #(
  parameter int unsigned DEPTH = 256,
  localparam int unsigned AW   = (DEPTH <= 2) ? 1 : $clog2(DEPTH)
) (
  input  logic          clk_i,
  input  logic          en_i,
  input  logic          we_i,
  input  logic [3:0]    wstrb_i,
  input  logic [AW-1:0] addr_i,
  input  logic [31:0]   wdata_i,
  output logic [31:0]   rdata_o
);

`ifdef HYPERPIO_ASIC_IHP130
  wire        sram_wen = en_i & we_i;
  wire        sram_ren = en_i & ~we_i;
  wire [15:0] bm_lo    = {{8{wstrb_i[1]}}, {8{wstrb_i[0]}}};
  wire [15:0] bm_hi    = {{8{wstrb_i[3]}}, {8{wstrb_i[2]}}};
  wire [7:0]  addr8_w  = 8'(addr_i);

  RM_IHPSG13_1P_256x16_c2_bm_bist u_sram_lo (
    .A_CLK       (clk_i),
    .A_MEN       (en_i),
    .A_WEN       (sram_wen),
    .A_REN       (sram_ren),
    .A_ADDR      (addr8_w),
    .A_DIN       (wdata_i[15:0]),
    .A_DLY       (1'b1),
    .A_DOUT      (rdata_o[15:0]),
    .A_BM        (bm_lo),
    .A_BIST_CLK  (1'b0),
    .A_BIST_EN   (1'b0),
    .A_BIST_MEN  (1'b0),
    .A_BIST_WEN  (1'b0),
    .A_BIST_REN  (1'b0),
    .A_BIST_ADDR (8'd0),
    .A_BIST_DIN  (16'd0),
    .A_BIST_BM   (16'd0)
  );

  RM_IHPSG13_1P_256x16_c2_bm_bist u_sram_hi (
    .A_CLK       (clk_i),
    .A_MEN       (en_i),
    .A_WEN       (sram_wen),
    .A_REN       (sram_ren),
    .A_ADDR      (addr8_w),
    .A_DIN       (wdata_i[31:16]),
    .A_DLY       (1'b1),
    .A_DOUT      (rdata_o[31:16]),
    .A_BM        (bm_hi),
    .A_BIST_CLK  (1'b0),
    .A_BIST_EN   (1'b0),
    .A_BIST_MEN  (1'b0),
    .A_BIST_WEN  (1'b0),
    .A_BIST_REN  (1'b0),
    .A_BIST_ADDR (8'd0),
    .A_BIST_DIN  (16'd0),
    .A_BIST_BM   (16'd0)
  );

`elsif FORMAL
`ifndef FORMAL_DMEM_EXACT
  (* anyseq *) logic [31:0] formal_sram_any_w;
  logic [31:0] rdata_q;
  always_ff @(posedge clk_i) begin
    if (en_i && !we_i) begin
      rdata_q <= formal_sram_any_w;
    end
  end
  /* verilator lint_off UNUSEDSIGNAL */
  wire _unused_formal_sram = &{1'b0, wstrb_i, addr_i, wdata_i};
  /* verilator lint_on UNUSEDSIGNAL */
  assign rdata_o = rdata_q;
`else
  logic [7:0] mem_lo_b0_q [0:DEPTH-1];
  logic [7:0] mem_lo_b1_q [0:DEPTH-1];
  logic [7:0] mem_hi_b0_q [0:DEPTH-1];
  logic [7:0] mem_hi_b1_q [0:DEPTH-1];
  logic [31:0] rdata_q;

  always_ff @(posedge clk_i) begin
    if (en_i) begin
      if (we_i) begin
        if (wstrb_i[0]) mem_lo_b0_q[addr_i] <= wdata_i[7:0];
        if (wstrb_i[1]) mem_lo_b1_q[addr_i] <= wdata_i[15:8];
        if (wstrb_i[2]) mem_hi_b0_q[addr_i] <= wdata_i[23:16];
        if (wstrb_i[3]) mem_hi_b1_q[addr_i] <= wdata_i[31:24];
      end else begin
        rdata_q <= {mem_hi_b1_q[addr_i], mem_hi_b0_q[addr_i],
                    mem_lo_b1_q[addr_i], mem_lo_b0_q[addr_i]};
      end
    end
  end
  assign rdata_o = rdata_q;
`endif

`else
  // Portable dual 256x16 (4 x DEPTH x 8b) synchronous 1RW SRAM
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [7:0] mem_lo_b0_q [0:DEPTH-1];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [7:0] mem_lo_b1_q [0:DEPTH-1];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [7:0] mem_hi_b0_q [0:DEPTH-1];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [7:0] mem_hi_b1_q [0:DEPTH-1];
  logic [7:0] rdata_b0_q, rdata_b1_q, rdata_b2_q, rdata_b3_q;

  always_ff @(posedge clk_i) begin : ff_sram_lo_b0
    if (en_i) begin
      if (we_i) begin
        if (wstrb_i[0]) mem_lo_b0_q[addr_i] <= wdata_i[7:0];
      end else begin
        rdata_b0_q <= mem_lo_b0_q[addr_i];
      end
    end
  end

  always_ff @(posedge clk_i) begin : ff_sram_lo_b1
    if (en_i) begin
      if (we_i) begin
        if (wstrb_i[1]) mem_lo_b1_q[addr_i] <= wdata_i[15:8];
      end else begin
        rdata_b1_q <= mem_lo_b1_q[addr_i];
      end
    end
  end

  always_ff @(posedge clk_i) begin : ff_sram_hi_b0
    if (en_i) begin
      if (we_i) begin
        if (wstrb_i[2]) mem_hi_b0_q[addr_i] <= wdata_i[23:16];
      end else begin
        rdata_b2_q <= mem_hi_b0_q[addr_i];
      end
    end
  end

  always_ff @(posedge clk_i) begin : ff_sram_hi_b1
    if (en_i) begin
      if (we_i) begin
        if (wstrb_i[3]) mem_hi_b1_q[addr_i] <= wdata_i[31:24];
      end else begin
        rdata_b3_q <= mem_hi_b1_q[addr_i];
      end
    end
  end

  assign rdata_o = {rdata_b3_q, rdata_b2_q, rdata_b1_q, rdata_b0_q};
`endif

endmodule : tech_sram_sp_portable

`default_nettype wire
`endif // TECH_SRAM_SP_PORTABLE_SV_
