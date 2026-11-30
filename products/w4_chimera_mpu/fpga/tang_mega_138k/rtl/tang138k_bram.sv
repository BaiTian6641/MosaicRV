// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang138k_bram.sv -- True Gowin GW5A BSRAM-Inferrable Synchronous 1RW 64-bit
// BootROM + Bare-Metal SRAM on Wishbone B4 (`0x8000_0000`, default 64 KiB =
// 8192 x 64b words = 32 x 18 Kb Gowin BSRAM blocks).
//
// Properties:
//   * Single synchronous 1RW port with byte-enable writes and `no_change`
//     read-write policy (matches Gowin GW5A `SP` BSRAM `WRITE_MODE=0` cleanly!).
//   * ZERO reset loops on the bulk memory array (clock-only `always_ff`).
//   * Supports `$readmemh(INIT_HEX, mem_q)` for instant bare-metal BootROM
//     preloading in simulation and Gowin BSRAM `INIT_RAM_*` synthesis.
//   * Verilator -Wall, slang-tidy, and Yosys synth_gowin -family gw5a clean.
// ============================================================================

`ifndef TANG138K_BRAM_SV_
`define TANG138K_BRAM_SV_

`default_nettype none

module tang138k_bram #(
    parameter int unsigned DEPTH_WORDS = 8192, // 8192 x 8B = 64 KiB
    parameter              INIT_HEX    = "fw/boot_monitor.hex",
    parameter bit          READ_ONLY   = 1'b0
) (
    input  logic        clk_i,
    input  logic        rst_i,

    // 64-bit Wishbone B4 Pipelined Slave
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

  (* ram_style = "block" *) logic [63:0] mem_q [0:DEPTH_WORDS-1];

  initial begin
    if (INIT_HEX != "") begin
      $readmemh(INIT_HEX, mem_q);
    end
  end

  logic [ADDR_W-1:0] word_addr_c;
  logic              req_c;
  logic              wr_err_c;
  logic              mem_en_c;
  logic              mem_we_c;
  logic [63:0]       rdata_q;
  logic              ack_q;
  logic              err_q;

  assign word_addr_c = wb_adr_i[ADDR_W+2 : 3];
  assign req_c       = wb_cyc_i && wb_stb_i;
  assign wr_err_c    = READ_ONLY && wb_we_i;
  assign mem_en_c    = req_c && !wr_err_c;
  assign mem_we_c    = !READ_ONLY && wb_we_i;

  // Clock-only unreset synchronous 1RW BSRAM (Gowin GW5A SP `no_change` mode).
  // Uses `always @(posedge clk_i)` so `$readmemh` initial preload complies
  // with IEEE 1800-2017 single-driver rules for `always_ff` under slang-tidy.
  always @(posedge clk_i) begin : ff_bram_1rw
    if (mem_en_c) begin
      if (mem_we_c) begin
        for (int unsigned b = 0; b < 8; b = b + 1) begin
          if (wb_sel_i[b]) begin
            mem_q[word_addr_c][b*8 +: 8] <= wb_dat_i[b*8 +: 8];
          end
        end
      end else begin
        rdata_q <= mem_q[word_addr_c];
      end
    end
  end

  // Resettable Wishbone B4 handshake registers
  always_ff @(posedge clk_i) begin : ff_bram_wb
    if (rst_i) begin
      ack_q <= 1'b0;
      err_q <= 1'b0;
    end else begin
      ack_q <= req_c && !wr_err_c;
      err_q <= req_c && wr_err_c;
    end
  end

  assign wb_stall_o = 1'b0;
  assign wb_ack_o   = ack_q;
  assign wb_err_o   = err_q;
  assign wb_dat_o   = rdata_q;

endmodule : tang138k_bram

`default_nettype wire
`endif // TANG138K_BRAM_SV_
