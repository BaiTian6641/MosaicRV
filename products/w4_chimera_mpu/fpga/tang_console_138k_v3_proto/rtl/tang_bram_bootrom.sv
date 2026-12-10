// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_bram_bootrom.sv -- Gowin GW5A True Dual-Port BSRAM 128 KiB BootROM +
// Main RTOS SRAM (`0x8000_0000 .. 0x8001_FFFF`, `16384 x 64b` = `64 x DPB`!).
//
// Dual-Port Architecture (`+0` extra BSRAMs vs 1RW!):
//   * Port A: Dedicated Read-Only 64-bit I-Fetch port for the 6-stage
//             overlapped `RV64IMACV` pipeline (`ST_NPIPE`), eliminating ALL
//             fetch-vs-data structural hazards for native RV64IMAC & `wasm3`!
//   * Port B: 64-bit Wishbone B4 R/W slave with byte-granular write-enables.
//
// Zero reset loops on bulk memory array, zero latches, zero $div/$mod.
// Supports `$readmemh(INIT_HEX, mem_q)` for instant single-`.fs` boot.
// ============================================================================

`ifndef TANG_BRAM_BOOTROM_SV_
`define TANG_BRAM_BOOTROM_SV_

`default_nettype none

module tang_bram_bootrom #(
    parameter int unsigned DEPTH_WORDS = 16384, // 16384 x 8B = 128 KiB
    parameter              INIT_HEX    = "fw/rtos/firmware.hex",
    parameter bit          READ_ONLY   = 1'b0
) (
    input  logic        clk_i,
    input  logic        rst_i,

    // Port A: Dedicated Read-Only 64-bit I-Fetch Port (`+0` extra BSRAMs!)
    input  logic        ifetch_en_i  = 1'b0,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [31:0] ifetch_adr_i = 32'd0,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [63:0] ifetch_dat_o,

    // Port B: 64-bit Wishbone B4 Pipelined R/W Slave
    input  logic        wb_cyc_i,
    input  logic        wb_stb_i,
    input  logic        wb_we_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [31:0] wb_adr_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [63:0] wb_dat_i,
    input  logic [7:0]  wb_sel_i,
    output logic        wb_stall_o,
    output logic        wb_ack_o,
    output logic        wb_err_o,
    output logic [63:0] wb_dat_o
);

  localparam int unsigned ADDR_W = (DEPTH_WORDS <= 1) ? 1 : $clog2(DEPTH_WORDS);

  logic [ADDR_W-1:0] if_word_addr_c;
  logic [ADDR_W-1:0] word_addr_c;
  logic              req_c;
  logic              wr_err_c;
  logic              mem_en_c;
  logic              mem_we_c;
  logic [63:0]       if_rdata_q;
  logic [63:0]       rdata_q;
  logic [63:0]       wb_dat_q;
  logic              ack_q, ack2_q;
  logic              err_q, err2_q;

  assign if_word_addr_c = ifetch_adr_i[ADDR_W+2 : 3];
  assign word_addr_c    = wb_adr_i[ADDR_W+2 : 3];
  assign req_c          = wb_cyc_i && wb_stb_i;
  assign wr_err_c       = READ_ONLY && wb_we_i;
  assign mem_en_c       = req_c && !wr_err_c;
  assign mem_we_c       = !READ_ONLY && wb_we_i;

  (* ram_style = "block" *) logic [63:0] mem_q [0:DEPTH_WORDS-1];

`ifndef SYNTH_NO_INIT_HEX
  initial begin
    if (INIT_HEX != "") begin
      $readmemh(INIT_HEX, mem_q);
    end
  end
`endif

  // Port A: Clock-only synchronous read-only I-Fetch BSRAM port
  always @(posedge clk_i) begin : ff_bram_porta_ifetch
    if (ifetch_en_i) begin
      if_rdata_q <= mem_q[if_word_addr_c];
    end
  end

  // Port B: Clock-only synchronous Write-Through byte-enabled Wishbone BSRAM port
  always @(posedge clk_i) begin : ff_bram_portb_wb
    if (mem_en_c) begin
      for (int unsigned b = 0; b < 8; b = b + 1) begin
        if (mem_we_c && wb_sel_i[b]) begin
          mem_q[word_addr_c][b*8 +: 8] <= wb_dat_i[b*8 +: 8];
          rdata_q[b*8 +: 8]            <= wb_dat_i[b*8 +: 8];
        end else begin
          rdata_q[b*8 +: 8]            <= mem_q[word_addr_c][b*8 +: 8];
        end
      end
    end
  end

  always_ff @(posedge clk_i) begin : ff_bram_wb
    if (rst_i) begin
      ack_q    <= 1'b0;
      err_q    <= 1'b0;
      ack2_q   <= 1'b0;
      err2_q   <= 1'b0;
      wb_dat_q <= 64'd0;
    end else begin
      ack_q  <= req_c && !wr_err_c;
      err_q  <= req_c && wr_err_c;
      ack2_q <= ack_q;
      err2_q <= err_q;
      if (ack_q) wb_dat_q <= rdata_q;
    end
  end

  assign ifetch_dat_o = if_rdata_q;
  assign wb_stall_o   = 1'b0;
  assign wb_ack_o     = ack2_q;
  assign wb_err_o     = err2_q;
  assign wb_dat_o     = wb_dat_q;

endmodule : tang_bram_bootrom

`default_nettype wire
`endif // TANG_BRAM_BOOTROM_SV_
