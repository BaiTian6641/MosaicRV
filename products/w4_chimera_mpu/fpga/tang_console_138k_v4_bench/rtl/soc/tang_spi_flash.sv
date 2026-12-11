// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_spi_flash.sv -- Dual-Interface Mode-0 SPI Flash Master + Hardware XIP
// Read-Only Controller for Sipeed Tang Console 138K (`Winbond W25Q64`, 8 MiB).
//
// Interface 1 — MMIO Register Port (`0x1004_0000`, 8-byte aligned):
//   +0x00 SPI_TXRX   (RW): W[7:0] starts 8-bit full-duplex transfer (MSB first);
//                          R[7:0] = last RX byte, R[8] = busy
//   +0x08 SPI_CTRL   (RW): [0] = cs_assert (1 drives flash_cs_no LOW, 0 HIGH),
//                          [15:8] = half_period_div (min 1 -> SCK = clk/(2*div))
//   +0x10 SPI_STATUS (R) : [0] = busy, [1] = cs_asserted, [15:8] = half_period_div
//
// Interface 2 — Hardware XIP Read-Only Stream Port (backed by `tang_xip_cache_prefetch`):
//   * 64-bit read issues Mode-0 SPI Read Data (`0x03`, SCK = clk/2)
//     returning 8 little-endian bytes per beat (`byte 0 -> [7:0]`, ..., `byte 7 -> [63:56]`).
//   * Continuous Sequential Burst: keeps `CS#` asserted across sequential
//     `adr == next_adr` beats (skipping 32-bit `0x03 + addr24` header overhead!),
//     ideal for 32B XIP Cache refills and autonomous next-line stream prefetch!
//   * Clean Prefetch Abort (`xip_abort_i`): finishes the active SPI byte cleanly,
//     deasserts `CS#`, and returns to `XIP_IDLE` within <= 16 cycles so new
//     demand misses or MMIO `0x1004_0000` commands never contend or corrupt SPI.
//
// Zero latches, zero $div/$mod, Verilator -Wall and GowinSynthesis clean.
// ============================================================================

`ifndef TANG_SPI_FLASH_SV_
`define TANG_SPI_FLASH_SV_

`default_nettype none

module tang_spi_flash #(
    parameter int unsigned DEFAULT_HALF_DIV = 2, // MMIO default: clk / 4
    parameter int unsigned XIP_HALF_DIV     = 1  // XIP fast read: clk / 2 (<= 50 MHz W25Q64)
) (
    input  logic        clk_i,
    input  logic        rst_i,

    // Port A: 64-bit Wishbone B4 MMIO Slave (`0x1004_0000`)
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

    // Port B: 64-bit Read-Only Hardware XIP Stream Slave (from `tang_xip_cache_prefetch`)
    input  logic        xip_wb_cyc_i,
    input  logic        xip_wb_stb_i,
    input  logic        xip_wb_we_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [22:0] xip_wb_adr_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic        xip_abort_i  = 1'b0,
    output logic        xip_wb_ack_o,
    output logic        xip_wb_err_o,
    output logic [63:0] xip_wb_dat_o,
    output logic        xip_busy_o,
    output logic        mmio_active_o,

    // SPI Flash Pins (Mode 0: CPOL=0, CPHA=0)
    output logic        flash_sck_o,
    output logic        flash_cs_no,
    output logic        flash_mosi_o,
    input  logic        flash_miso_i
);

  typedef enum logic [2:0] {
    XIP_IDLE    = 3'd0,
    XIP_CS_GAP  = 3'd1,
    XIP_SEND_H  = 3'd2,
    XIP_READ_B  = 3'd3
  } xip_st_e;

  // Shared Mode-0 SPI byte shifter
  logic       mmio_cs_q;
  logic [7:0] half_div_q;
  logic       busy_q;
  logic       sck_q;
  logic [7:0] div_cnt_q;
  logic [2:0] bit_rem_q;
  logic [7:0] tx_shift_q;
  logic [7:0] rx_shift_q;
  logic [7:0] rx_data_q;
  logic       cur_is_xip_q;

  // Hardware XIP burst state
  xip_st_e     xip_st_q;
  logic        xip_cs_active_q;
  logic [22:0] xip_req_adr_q;
  logic [22:0] xip_next_adr_q;
  logic [2:0]  xip_gap_cnt_q;
  logic [2:0]  xip_byte_idx_q;
  logic [63:0] xip_dat_q;
  logic        xip_ack_q;
  logic        xip_err_q;

  // MMIO Wishbone responses
  logic        wb_ack_q;
  logic [63:0] wb_dat_q;

  wire        wb_req_c   = wb_cyc_i && wb_stb_i;
  wire [2:0]  reg_sel_c  = wb_adr_i[5:3];
  wire        xip_req_c  = xip_wb_cyc_i && xip_wb_stb_i;
  wire [7:0]  eff_div_c  = cur_is_xip_q ? 8'(XIP_HALF_DIV) : half_div_q;
  wire [7:0]  div_load_c = (eff_div_c == 8'd0) ? 8'd0 : (eff_div_c - 8'd1);
  wire [7:0]  xip_div_c  = (XIP_HALF_DIV <= 1) ? 8'd0 : 8'(XIP_HALF_DIV - 1);

  assign xip_busy_o    = (xip_st_q != XIP_IDLE) || (busy_q && cur_is_xip_q);
  assign mmio_active_o = mmio_cs_q || (busy_q && !cur_is_xip_q);

  assign wb_stall_o   = xip_busy_o;
  assign wb_ack_o     = wb_ack_q;
  assign wb_err_o     = 1'b0;
  assign wb_dat_o     = wb_dat_q;

  assign xip_wb_ack_o = xip_ack_q;
  assign xip_wb_err_o = xip_err_q;
  assign xip_wb_dat_o = xip_dat_q;

  assign flash_sck_o  = sck_q;
  assign flash_cs_no  = !(xip_cs_active_q || mmio_cs_q);
  assign flash_mosi_o = tx_shift_q[7];

  always_ff @(posedge clk_i) begin : ff_spi_flash
    if (rst_i) begin
      mmio_cs_q       <= 1'b0;
      half_div_q      <= 8'(DEFAULT_HALF_DIV);
      busy_q          <= 1'b0;
      sck_q           <= 1'b0;
      div_cnt_q       <= 8'd0;
      bit_rem_q       <= 3'd0;
      tx_shift_q      <= 8'hFF;
      rx_shift_q      <= 8'd0;
      rx_data_q       <= 8'd0;
      cur_is_xip_q    <= 1'b0;

      xip_st_q        <= XIP_IDLE;
      xip_cs_active_q <= 1'b0;
      xip_req_adr_q   <= 23'd0;
      xip_next_adr_q  <= 23'd0;
      xip_gap_cnt_q   <= 3'd0;
      xip_byte_idx_q  <= 3'd0;
      xip_dat_q       <= 64'd0;
      xip_ack_q       <= 1'b0;
      xip_err_q       <= 1'b0;

      wb_ack_q        <= 1'b0;
      wb_dat_q        <= 64'd0;
    end else begin
      wb_ack_q  <= wb_req_c && !xip_busy_o;
      xip_ack_q <= 1'b0;
      xip_err_q <= 1'b0;

      // ---------------------------------------------------------------------
      // 1. Shared Mode-0 SPI Byte Shift Engine
      // ---------------------------------------------------------------------
      if (busy_q) begin
        if (div_cnt_q != 8'd0) begin
          div_cnt_q <= div_cnt_q - 8'd1;
        end else begin
          div_cnt_q <= div_load_c;
          if (!sck_q) begin
            // Rising edge: sample MISO
            sck_q      <= 1'b1;
            rx_shift_q <= {rx_shift_q[6:0], flash_miso_i};
          end else begin
            // Falling edge: shift MOSI or finish byte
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

      // ---------------------------------------------------------------------
      // 2. Port B: Hardware XIP Read-Only Burst FSM (`0x2000_0000..0x207F_FFFF`)
      // ---------------------------------------------------------------------
      unique case (xip_st_q)
        XIP_IDLE: begin
          if (xip_abort_i) begin
            xip_cs_active_q <= 1'b0;
          end else if (xip_req_c && !xip_ack_q && !xip_err_q && !wb_req_c) begin
            if (xip_wb_we_i) begin
              xip_err_q <= 1'b1;
            end else begin
              logic [22:0] aligned_adr_v;
              aligned_adr_v = {xip_wb_adr_i[22:3], 3'b000};
              xip_req_adr_q <= aligned_adr_v;
              mmio_cs_q     <= 1'b0;
              if (xip_cs_active_q && (aligned_adr_v == xip_next_adr_q)) begin
                // Continuous sequential XIP burst! Keep CS# low & clock byte 0 immediately!
                xip_byte_idx_q <= 3'd0;
                cur_is_xip_q   <= 1'b1;
                tx_shift_q     <= 8'hFF;
                rx_shift_q     <= 8'd0;
                bit_rem_q      <= 3'd7;
                sck_q          <= 1'b0;
                div_cnt_q      <= xip_div_c;
                busy_q         <= 1'b1;
                xip_st_q       <= XIP_READ_B;
              end else begin
                // Non-sequential jump: deassert CS# for 4 cycles (tSHSL >= 134 ns > 50 ns)
                xip_cs_active_q <= 1'b0;
                xip_gap_cnt_q   <= 3'd4;
                xip_st_q        <= XIP_CS_GAP;
              end
            end
          end
        end

        XIP_CS_GAP: begin
          if (xip_abort_i && !busy_q) begin
            xip_cs_active_q <= 1'b0;
            xip_st_q        <= XIP_IDLE;
          end else if (!busy_q) begin
            if (xip_gap_cnt_q != 3'd0) begin
              xip_gap_cnt_q <= xip_gap_cnt_q - 3'd1;
            end else begin
              // Assert CS# and send command byte 0x03 (Standard Read Data)
              xip_cs_active_q <= 1'b1;
              xip_byte_idx_q  <= 3'd0;
              cur_is_xip_q    <= 1'b1;
              tx_shift_q      <= 8'h03;
              rx_shift_q      <= 8'd0;
              bit_rem_q       <= 3'd7;
              sck_q           <= 1'b0;
              div_cnt_q       <= xip_div_c;
              busy_q          <= 1'b1;
              xip_st_q        <= XIP_SEND_H;
            end
          end
        end

        XIP_SEND_H: begin
          if (!busy_q) begin
            if (xip_abort_i) begin
              xip_cs_active_q <= 1'b0;
              xip_st_q        <= XIP_IDLE;
            end else if (xip_byte_idx_q < 3'd3) begin
              xip_byte_idx_q <= xip_byte_idx_q + 3'd1;
              cur_is_xip_q   <= 1'b1;
              unique case (xip_byte_idx_q)
                3'd0:    tx_shift_q <= {1'b0, xip_req_adr_q[22:16]};
                3'd1:    tx_shift_q <= xip_req_adr_q[15:8];
                default: tx_shift_q <= xip_req_adr_q[7:0];
              endcase
              rx_shift_q <= 8'd0;
              bit_rem_q  <= 3'd7;
              sck_q      <= 1'b0;
              div_cnt_q  <= xip_div_c;
              busy_q     <= 1'b1;
            end else begin
              // 4-byte {0x03, addr24} header sent -> clock first data byte!
              xip_byte_idx_q <= 3'd0;
              cur_is_xip_q   <= 1'b1;
              tx_shift_q     <= 8'hFF;
              rx_shift_q     <= 8'd0;
              bit_rem_q      <= 3'd7;
              sck_q          <= 1'b0;
              div_cnt_q      <= xip_div_c;
              busy_q         <= 1'b1;
              xip_st_q       <= XIP_READ_B;
            end
          end
        end

        XIP_READ_B: begin
          if (!busy_q) begin
            if (xip_abort_i) begin
              xip_cs_active_q <= 1'b0;
              xip_st_q        <= XIP_IDLE;
            end else begin
              // Capture just-finished byte into little-endian 64-bit word
              xip_dat_q[xip_byte_idx_q * 8 +: 8] <= rx_data_q;
              if (xip_byte_idx_q == 3'd7) begin
                xip_next_adr_q <= xip_req_adr_q + 23'd8;
                xip_ack_q      <= 1'b1;
                xip_st_q       <= XIP_IDLE;
              end else begin
                xip_byte_idx_q <= xip_byte_idx_q + 3'd1;
                cur_is_xip_q   <= 1'b1;
                tx_shift_q     <= 8'hFF;
                rx_shift_q     <= 8'd0;
                bit_rem_q      <= 3'd7;
                sck_q          <= 1'b0;
                div_cnt_q      <= xip_div_c;
                busy_q         <= 1'b1;
              end
            end
          end
        end

        default: xip_st_q <= XIP_IDLE;
      endcase

      // ---------------------------------------------------------------------
      // 3. Port A: Wishbone MMIO (`0x1004_0000`) — auto-releases XIP CS#
      // ---------------------------------------------------------------------
      if (wb_req_c && !xip_busy_o) begin
        xip_cs_active_q <= 1'b0;
        if (wb_we_i) begin
          wb_dat_q <= 64'd0;
          unique case (reg_sel_c)
            3'd0: begin
              if (!busy_q) begin
                cur_is_xip_q <= 1'b0;
                tx_shift_q   <= wb_dat_i[7:0];
                rx_shift_q   <= 8'd0;
                bit_rem_q    <= 3'd7;
                sck_q        <= 1'b0;
                div_cnt_q    <= (half_div_q == 8'd0) ? 8'd0 : (half_div_q - 8'd1);
                busy_q       <= 1'b1;
              end
            end
            3'd1: begin
              if (wb_sel_i[0]) mmio_cs_q  <= wb_dat_i[0];
              if (wb_sel_i[1]) half_div_q <= (wb_dat_i[15:8] == 8'd0) ? 8'd1 : wb_dat_i[15:8];
            end
            default: ;
          endcase
        end else begin
          unique case (reg_sel_c)
            3'd0: wb_dat_q <= {55'd0, busy_q, rx_data_q};
            3'd1: wb_dat_q <= {48'd0, half_div_q, 7'd0, mmio_cs_q};
            3'd2: wb_dat_q <= {48'd0, half_div_q, 6'd0, mmio_cs_q, busy_q};
            default: wb_dat_q <= 64'd0;
          endcase
        end
      end
    end
  end

endmodule : tang_spi_flash

`default_nettype wire
`endif // TANG_SPI_FLASH_SV_
