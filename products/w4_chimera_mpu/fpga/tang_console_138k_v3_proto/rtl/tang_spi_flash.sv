// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_spi_flash.sv -- Standard Mode-0 SPI Flash Master Controller for
// Sipeed Tang Console 138K (`0x1004_0000`, 128 Mbit / 16 MiB QSPI/SPI Flash).
//
// Supports full-duplex byte transfers (JEDEC ID 0x9F, Read 0x03, RDSR 0x05,
// WREN 0x06, Page Program 0x02, Sector Erase 0x20) for Stage-0 BootROM
// Flash boot verification and persistent `.wasm` container storage.
//
// Wishbone B4 MMIO Register Map (`0x1004_0000`, 8-byte aligned):
//   +0x00 SPI_TXRX   (RW): W[7:0] starts 8-bit full-duplex transfer (MSB first);
//                          R[7:0] = last RX byte, R[8] = busy
//   +0x08 SPI_CTRL   (RW): [0] = cs_assert (1 drives flash_cs_no LOW, 0 HIGH),
//                          [15:8] = half_period_div (min 1 -> SCK = clk/(2*(div)))
//   +0x10 SPI_STATUS (R) : [0] = busy, [1] = cs_asserted, [15:8] = half_period_div
//
// Zero latches, zero $div/$mod, Verilator -Wall and Yosys GW5A clean.
// ============================================================================

`ifndef TANG_SPI_FLASH_SV_
`define TANG_SPI_FLASH_SV_

`default_nettype none

module tang_spi_flash #(
    parameter int unsigned DEFAULT_HALF_DIV = 2 // 50 MHz / 4 = 12.5 MHz SCK
) (
    input  logic        clk_i,
    input  logic        rst_i,

    // 64-bit Wishbone B4 Pipelined Slave
    input  logic        wb_cyc_i,
    input  logic        wb_stb_i,
    input  logic        wb_we_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [7:0]  wb_adr_i,
    input  logic [63:0] wb_dat_i,
    input  logic [7:0]  wb_sel_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic        wb_stall_o,
    output logic        wb_ack_o,
    output logic        wb_err_o,
    output logic [63:0] wb_dat_o,

    // SPI Flash Pins (Mode 0: CPOL=0, CPHA=0)
    output logic        flash_sck_o,
    output logic        flash_cs_no,
    output logic        flash_mosi_o,
    input  logic        flash_miso_i
);

  logic       cs_assert_q;
  logic [7:0] half_div_q;
  logic       busy_q;
  logic       sck_q;
  logic [7:0] div_cnt_q;
  logic [2:0] bit_rem_q;
  logic [7:0] tx_shift_q;
  logic [7:0] rx_shift_q;
  logic [7:0] rx_data_q;

  logic       wb_ack_q;
  logic [63:0] wb_dat_q;

  logic       wb_req_c;
  logic [2:0] reg_sel_c;

  assign wb_req_c     = wb_cyc_i && wb_stb_i;
  assign reg_sel_c    = wb_adr_i[5:3];
  assign wb_stall_o   = 1'b0;
  assign wb_ack_o     = wb_ack_q;
  assign wb_err_o     = 1'b0;
  assign wb_dat_o     = wb_dat_q;

  assign flash_sck_o  = sck_q;
  assign flash_cs_no  = !cs_assert_q;
  assign flash_mosi_o = tx_shift_q[7];

  always_ff @(posedge clk_i) begin : ff_spi_flash
    if (rst_i) begin
      cs_assert_q <= 1'b0;
      half_div_q  <= 8'(DEFAULT_HALF_DIV);
      busy_q      <= 1'b0;
      sck_q       <= 1'b0;
      div_cnt_q   <= 8'd0;
      bit_rem_q   <= 3'd0;
      tx_shift_q  <= 8'hFF;
      rx_shift_q  <= 8'd0;
      rx_data_q   <= 8'd0;
      wb_ack_q    <= 1'b0;
      wb_dat_q    <= 64'd0;
    end else begin
      wb_ack_q <= wb_req_c;

      // SPI Mode-0 Shift Engine
      if (busy_q) begin
        if (div_cnt_q != 8'd0) begin
          div_cnt_q <= div_cnt_q - 8'd1;
        end else begin
          div_cnt_q <= (half_div_q == 8'd0) ? 8'd0 : (half_div_q - 8'd1);
          if (!sck_q) begin
            // Rising edge: sample MISO
            sck_q      <= 1'b1;
            rx_shift_q <= {rx_shift_q[6:0], flash_miso_i};
          end else begin
            // Falling edge: advance MOSI or finish byte
            sck_q <= 1'b0;
            if (bit_rem_q == 3'd0) begin
              busy_q    <= 1'b0;
              rx_data_q <= rx_shift_q;
            end else begin
              bit_rem_q  <= bit_rem_q - 3'd1;
              tx_shift_q <= {tx_shift_q[6:0], 1'b1};
            end
          end
        end
      end

      // Wishbone MMIO
      if (wb_req_c) begin
        if (wb_we_i) begin
          wb_dat_q <= 64'd0;
          unique case (reg_sel_c)
            3'd0: begin
              if (!busy_q) begin
                tx_shift_q <= wb_dat_i[7:0];
                rx_shift_q <= 8'd0;
                bit_rem_q  <= 3'd7;
                sck_q      <= 1'b0;
                div_cnt_q  <= (half_div_q == 8'd0) ? 8'd0 : (half_div_q - 8'd1);
                busy_q     <= 1'b1;
              end
            end
            3'd1: begin
              if (wb_sel_i[0]) cs_assert_q <= wb_dat_i[0];
              if (wb_sel_i[1]) half_div_q  <= (wb_dat_i[15:8] == 8'd0) ? 8'd1 : wb_dat_i[15:8];
            end
            default: ;
          endcase
        end else begin
          unique case (reg_sel_c)
            3'd0: wb_dat_q <= {55'd0, busy_q, rx_data_q};
            3'd1: wb_dat_q <= {48'd0, half_div_q, 7'd0, cs_assert_q};
            3'd2: wb_dat_q <= {48'd0, half_div_q, 6'd0, cs_assert_q, busy_q};
            default: wb_dat_q <= 64'd0;
          endcase
        end
      end
    end
  end

endmodule : tang_spi_flash

`default_nettype wire
`endif // TANG_SPI_FLASH_SV_
