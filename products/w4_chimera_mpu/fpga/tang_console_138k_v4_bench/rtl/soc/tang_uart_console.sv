// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_uart_console.sv -- Unified Console MMIO Tee combining BL616 Hardware
// UART (115200 8N1, `txp = U15`, `rxp = V14`) AND USB Full-Speed CDC-ACM
// Virtual Serial (`tang_usb_cdc_soft`, `H13`/`G13`) at `0x1000_0000`.
//
// Register Map (`0x1000_0000`, 8-byte aligned):
//   +0x00 CON_TXDATA  (W: tee wdata[7:0] to UART TX FIFO & USB CDC TX FIFO;
//                      R: {32'd0, uart_tx_full, 23'd0, last_tx})
//   +0x08 CON_RXDATA  (R: {32'd0, rx_empty, 23'd0, rx_byte}, pops unified RX FIFO)
//   +0x10 CON_STATUS  (R: [0]=uart_tx_full, [1]=uart_tx_empty, [2]=rx_empty,
//                         [3]=rx_full, [4]=uart_tx_busy, [5]=usb_configured,
//                         [6]=usb_tx_full, [12:8]=uart_tx_cnt, [21:16]=rx_cnt)
//   +0x18 UART_BAUD   (RW: [15:0] clock cycles per bit, default 50M/115200=434)
//   +0x20 USB_STATUS  (R: [0]=configured, [7:1]=dev_addr, [15:8]=enum_cnt,
//                         [23:16]=sof_cnt, [31:24]=crc_err_cnt,
//                         [39:32]=usb_tx_cnt, [47:40]=usb_rx_total)
//
// Zero latches, zero $div/$mod, Verilator -Wall and Yosys GW5A clean.
// ============================================================================

`ifndef TANG_UART_CONSOLE_SV_
`define TANG_UART_CONSOLE_SV_

`default_nettype none

module tang_uart_console #(
    parameter int unsigned CLK_HZ            = 50_000_000,
    parameter int unsigned BAUD_RATE         = 115_200,
    parameter int unsigned BAUD_DIV_OVERRIDE = 0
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

    // Hardware UART Pins (`U15`, `V14`)
    output logic        txp_o,
    input  logic        rxp_i,

    // USB CDC-ACM Virtual Serial Tee Interface (50 MHz domain)
    output logic        usb_tx_valid_o,
    input  logic        usb_tx_ready_i,
    output logic [7:0]  usb_tx_data_o,

    input  logic        usb_rx_valid_i,
    output logic        usb_rx_ready_o,
    input  logic [7:0]  usb_rx_data_i,

    input  logic        usb_configured_i,
    input  logic [6:0]  usb_dev_addr_i,
    input  logic [7:0]  usb_enum_cnt_i,
    input  logic [7:0]  usb_sof_cnt_i,
    input  logic [7:0]  usb_crc_err_cnt_i,

    // Optional NS16550A Shared-FIFO Bridge Sideband (default idle for standalone TBs)
    input  logic        ext_tx_push_i  = 1'b0,
    input  logic [7:0]  ext_tx_data_i  = 8'd0,
    input  logic        ext_rx_pop_i   = 1'b0,
    input  logic        ext_tx_clr_i   = 1'b0,
    input  logic        ext_rx_clr_i   = 1'b0,
    output logic [7:0]  ext_rx_data_o,
    output logic        ext_rx_empty_o,
    output logic        ext_tx_full_o,
    output logic        ext_tx_empty_o,
    output logic        ext_tx_busy_o
);

  localparam int unsigned RAW_BAUD_DIV =
      (BAUD_DIV_OVERRIDE > 0) ? BAUD_DIV_OVERRIDE :
      ((CLK_HZ + (BAUD_RATE / 2)) / BAUD_RATE);
  localparam logic [15:0] DEFAULT_BAUD_DIV =
      (RAW_BAUD_DIV < 4) ? 16'd4 : 16'(RAW_BAUD_DIV);

  logic [15:0] baud_div_q;
  logic [7:0]  last_tx_q;

  // UART TX FIFO (16B)
  (* syn_ramstyle = "registers" *) logic [7:0]  utx_fifo_q [0:15];
  logic [3:0]  utx_wr_q, utx_rd_q;
  logic [4:0]  utx_cnt_q;

  // USB TX Tee FIFO (64B, fed by registered tx_push_q to cut Wishbone CE path!)
`ifdef GOWIN_FPGA_FIT
  (* ram_style = "distributed", syn_ramstyle = "distributed_ram" *) logic [7:0]  usbtx_fifo_q [0:63];
`else
  (* syn_ramstyle = "registers" *) logic [7:0]  usbtx_fifo_q [0:63];
`endif
  logic [5:0]  usbtx_wr_q, usbtx_rd_q;
  logic [6:0]  usbtx_cnt_q;

  // Unified RX FIFO (128B BSRAM + syn_preserve wb_dat_q output reg!)
  (* syn_ramstyle = "block_ram" *) logic [7:0]  rx_fifo_q [0:127];
  logic [6:0]  rx_wr_q, rx_rd_q;
  logic [7:0]  rx_cnt_q;
  logic [7:0]  usb_rx_total_q;

  // UART TX Serializer
  logic        tx_busy_q;
  logic [9:0]  tx_shift_q;
  logic [3:0]  tx_bit_cnt_q;
  logic [15:0] tx_baud_cnt_q;

  // UART RX Deserializer
  logic [1:0]  rx_sync_q;
  logic        rx_prev_q;
  logic [1:0]  rx_state_q;
  logic [7:0]  rx_shift_q;
  logic [2:0]  rx_bit_idx_q;
  logic [15:0] rx_baud_cnt_q;

  localparam logic [1:0] RX_IDLE  = 2'd0;
  localparam logic [1:0] RX_START = 2'd1;
  localparam logic [1:0] RX_DATA  = 2'd2;
  localparam logic [1:0] RX_STOP  = 2'd3;

  // Local Wishbone Request Pipeline Stage (severs CPU/bus decode from RX/TX FIFOs!)
  logic        wb_req_q;
  logic        wb_we_q;
  logic        wb_sel0_q;
  logic [2:0]  wb_reg_q;
  logic [15:0] wb_wdat_q;
  logic        wb_ack_q;
  (* syn_preserve = 1 *) logic [63:0] wb_dat_q;
  logic        tx_push_q;
  logic [7:0]  tx_push_dat_q;

  logic        wb_req_c;
  logic [2:0]  reg_sel_c;

  logic        utx_full_c, utx_empty_c;
  logic        usbtx_full_c, usbtx_empty_c;
  logic        rx_full_c, rx_empty_c;

  assign wb_req_c      = wb_cyc_i && wb_stb_i;
  assign reg_sel_c     = wb_adr_i[5:3];
  assign utx_full_c    = (utx_cnt_q == 5'd16);
  assign utx_empty_c   = (utx_cnt_q == 5'd0);
  assign usbtx_full_c  = (usbtx_cnt_q == 7'd64);
  assign usbtx_empty_c = (usbtx_cnt_q == 7'd0);
  assign rx_full_c     = (rx_cnt_q == 8'd128);
  assign rx_empty_c    = (rx_cnt_q == 8'd0);

  assign wb_stall_o = 1'b0;
  assign wb_ack_o   = wb_ack_q;
  assign wb_err_o   = 1'b0;
  assign wb_dat_o   = wb_dat_q;
  assign txp_o      = tx_busy_q ? tx_shift_q[0] : 1'b1;

  assign usb_tx_valid_o = !usbtx_empty_c && usb_configured_i;
  assign usb_tx_data_o  = usbtx_fifo_q[usbtx_rd_q];

  assign ext_rx_data_o  = rx_empty_c ? 8'd0 : rx_fifo_q[rx_rd_q];
  assign ext_rx_empty_o = rx_empty_c;
  assign ext_tx_full_o  = utx_full_c;
  assign ext_tx_empty_o = utx_empty_c;
  assign ext_tx_busy_o  = tx_busy_q;

  logic [15:0] baud_last_c, baud_half_c;
  assign baud_last_c = (baud_div_q > 16'd1) ? (baud_div_q - 16'd1) : 16'd1;
  assign baud_half_c = (baud_div_q > 16'd3) ? ({1'b0, baud_div_q[15:1]} - 16'd1) : 16'd1;

  logic utx_push_c, utx_pop_c;
  logic usbtx_push_c, usbtx_pop_c;
  logic uart_rx_done_c, usb_rx_take_c, rx_push_c, rx_pop_c;
  logic [7:0] rx_push_byte_c;

  wire       any_tx_push_c = tx_push_q || ext_tx_push_i;
  wire [7:0] any_tx_dat_c  = ext_tx_push_i ? ext_tx_data_i : tx_push_dat_q;

  assign utx_push_c     = any_tx_push_c && !utx_full_c && !ext_tx_clr_i;
  assign utx_pop_c      = !tx_busy_q && !utx_empty_c && !ext_tx_clr_i;
  assign usbtx_push_c   = any_tx_push_c && usb_configured_i && !usbtx_full_c && !ext_tx_clr_i;
  assign usbtx_pop_c    = usb_tx_valid_o && usb_tx_ready_i && !ext_tx_clr_i;

  assign uart_rx_done_c = (rx_state_q == RX_STOP) && (rx_baud_cnt_q == 16'd0) && rx_sync_q[1];
  assign usb_rx_take_c  = usb_rx_valid_i && !uart_rx_done_c && !rx_full_c;
  assign usb_rx_ready_o = usb_rx_take_c;
  assign rx_push_c      = ((uart_rx_done_c && !rx_full_c) || usb_rx_take_c) && !ext_rx_clr_i;
  assign rx_push_byte_c = uart_rx_done_c ? rx_shift_q : usb_rx_data_i;
  assign rx_pop_c       = ((wb_req_q && !wb_we_q && (wb_reg_q == 3'd1)) || ext_rx_pop_i) &&
                          !rx_empty_c && !ext_rx_clr_i;

  always_ff @(posedge clk_i) begin : ff_console
    if (rst_i) begin
      baud_div_q     <= DEFAULT_BAUD_DIV;
      last_tx_q      <= 8'd0;
      utx_wr_q       <= 4'd0;
      utx_rd_q       <= 4'd0;
      utx_cnt_q      <= 5'd0;
      usbtx_wr_q     <= 6'd0;
      usbtx_rd_q     <= 6'd0;
      usbtx_cnt_q    <= 7'd0;
      rx_wr_q        <= 7'd0;
      rx_rd_q        <= 7'd0;
      rx_cnt_q       <= 8'd0;
      usb_rx_total_q <= 8'd0;
      tx_busy_q      <= 1'b0;
      tx_shift_q     <= 10'h3FF;
      tx_bit_cnt_q   <= 4'd0;
      tx_baud_cnt_q  <= 16'd0;
      rx_sync_q      <= 2'b11;
      rx_prev_q      <= 1'b1;
      rx_state_q     <= RX_IDLE;
      rx_shift_q     <= 8'd0;
      rx_bit_idx_q   <= 3'd0;
      rx_baud_cnt_q  <= 16'd0;
      wb_req_q       <= 1'b0;
      wb_we_q        <= 1'b0;
      wb_sel0_q      <= 1'b0;
      wb_reg_q       <= 3'd0;
      wb_wdat_q      <= 16'd0;
      wb_ack_q       <= 1'b0;
      wb_dat_q       <= 64'd0;
      tx_push_q      <= 1'b0;
      tx_push_dat_q  <= 8'd0;
    end else begin
      rx_sync_q <= {rx_sync_q[0], rxp_i};
      rx_prev_q <= rx_sync_q[1];

      // Stage 1: Capture incoming Wishbone request locally (~22 FFs)
      wb_req_q  <= wb_req_c;
      if (wb_req_c) begin
        wb_we_q   <= wb_we_i;
        wb_sel0_q <= wb_sel_i[0];
        wb_reg_q  <= reg_sel_c;
        wb_wdat_q <= wb_dat_i[15:0];
      end

      // Stage 2: Execute MMIO Read/Write purely from local FFs!
      wb_ack_q  <= wb_req_q;
      tx_push_q <= wb_req_q && wb_we_q && (wb_reg_q == 3'd0) && wb_sel0_q;
      if (wb_req_q && wb_we_q && (wb_reg_q == 3'd0) && wb_sel0_q) begin
        tx_push_dat_q <= wb_wdat_q[7:0];
      end

      // MMIO Read/Write
      if (wb_req_q) begin
        if (wb_we_q) begin
          wb_dat_q <= 64'd0;
          if ((wb_reg_q == 3'd0) && wb_sel0_q) begin
            last_tx_q <= wb_wdat_q[7:0];
          end else if ((wb_reg_q == 3'd3) && wb_sel0_q) begin
            baud_div_q <= (wb_wdat_q < 16'd4) ? 16'd4 : wb_wdat_q;
          end
        end else begin
          unique case (wb_reg_q)
            3'd0: wb_dat_q <= {32'd0, utx_full_c, 23'd0, last_tx_q};
            3'd1: wb_dat_q <= {32'd0, rx_empty_c, 23'd0,
                               rx_empty_c ? 8'd0 : rx_fifo_q[rx_rd_q]};
            3'd2: wb_dat_q <= {40'd0,
                               rx_cnt_q,
                               3'd0,
                               utx_cnt_q,
                               1'b0,
                               usbtx_full_c,
                               usb_configured_i,
                               tx_busy_q,
                               rx_full_c,
                               rx_empty_c,
                               utx_empty_c,
                               utx_full_c};
            3'd3: wb_dat_q <= {48'd0, baud_div_q};
            3'd4: wb_dat_q <= {16'd0,
                               usb_rx_total_q,
                               1'b0, usbtx_cnt_q,
                               usb_crc_err_cnt_i,
                               usb_sof_cnt_i,
                               usb_enum_cnt_i,
                               usb_dev_addr_i,
                               usb_configured_i};
            default: wb_dat_q <= 64'd0;
          endcase
        end
      end

      if (ext_tx_push_i) last_tx_q <= ext_tx_data_i;

      // UART TX FIFO
      if (ext_tx_clr_i) begin
        utx_wr_q  <= 4'd0;
        utx_rd_q  <= 4'd0;
        utx_cnt_q <= 5'd0;
      end else begin
        if (utx_push_c) begin
          utx_fifo_q[utx_wr_q] <= any_tx_dat_c;
          utx_wr_q             <= utx_wr_q + 4'd1;
        end
        if (utx_pop_c) utx_rd_q <= utx_rd_q + 4'd1;
        case ({utx_push_c, utx_pop_c})
          2'b10:   utx_cnt_q <= utx_cnt_q + 5'd1;
          2'b01:   utx_cnt_q <= utx_cnt_q - 5'd1;
          default: utx_cnt_q <= utx_cnt_q;
        endcase
      end

      // USB TX Tee FIFO
      if (!usb_configured_i || ext_tx_clr_i) begin
        usbtx_wr_q  <= 6'd0;
        usbtx_rd_q  <= 6'd0;
        usbtx_cnt_q <= 7'd0;
      end else begin
        if (usbtx_push_c) begin
          usbtx_fifo_q[usbtx_wr_q] <= any_tx_dat_c;
          usbtx_wr_q               <= usbtx_wr_q + 6'd1;
        end
        if (usbtx_pop_c) usbtx_rd_q <= usbtx_rd_q + 6'd1;
        case ({usbtx_push_c, usbtx_pop_c})
          2'b10:   usbtx_cnt_q <= usbtx_cnt_q + 7'd1;
          2'b01:   usbtx_cnt_q <= usbtx_cnt_q - 7'd1;
          default: usbtx_cnt_q <= usbtx_cnt_q;
        endcase
      end

      // UART TX Serializer
      if (!tx_busy_q) begin
        if (utx_pop_c) begin
          tx_busy_q     <= 1'b1;
          tx_shift_q    <= {1'b1, utx_fifo_q[utx_rd_q], 1'b0};
          tx_bit_cnt_q  <= 4'd9;
          tx_baud_cnt_q <= baud_last_c;
        end
      end else begin
        if (tx_baud_cnt_q != 16'd0) begin
          tx_baud_cnt_q <= tx_baud_cnt_q - 16'd1;
        end else begin
          tx_baud_cnt_q <= baud_last_c;
          tx_shift_q    <= {1'b1, tx_shift_q[9:1]};
          if (tx_bit_cnt_q == 4'd0) tx_busy_q    <= 1'b0;
          else                      tx_bit_cnt_q <= tx_bit_cnt_q - 4'd1;
        end
      end

      // Unified RX FIFO
      if (ext_rx_clr_i) begin
        rx_wr_q  <= 7'd0;
        rx_rd_q  <= 7'd0;
        rx_cnt_q <= 8'd0;
      end else begin
        if (rx_push_c) begin
          rx_fifo_q[rx_wr_q] <= rx_push_byte_c;
          rx_wr_q            <= rx_wr_q + 7'd1;
        end
        if (usb_rx_take_c) usb_rx_total_q <= usb_rx_total_q + 8'd1;
        if (rx_pop_c) rx_rd_q <= rx_rd_q + 7'd1;
        case ({rx_push_c, rx_pop_c})
          2'b10:   rx_cnt_q <= rx_cnt_q + 8'd1;
          2'b01:   rx_cnt_q <= rx_cnt_q - 8'd1;
          default: rx_cnt_q <= rx_cnt_q;
        endcase
      end

      // UART RX FSM
      unique case (rx_state_q)
        RX_IDLE: begin
          if (rx_prev_q && !rx_sync_q[1]) begin
            rx_state_q    <= RX_START;
            rx_baud_cnt_q <= baud_half_c;
          end
        end
        RX_START: begin
          if (rx_baud_cnt_q != 16'd0) begin
            rx_baud_cnt_q <= rx_baud_cnt_q - 16'd1;
          end else if (!rx_sync_q[1]) begin
            rx_state_q    <= RX_DATA;
            rx_bit_idx_q  <= 3'd0;
            rx_baud_cnt_q <= baud_last_c;
          end else begin
            rx_state_q <= RX_IDLE;
          end
        end
        RX_DATA: begin
          if (rx_baud_cnt_q != 16'd0) begin
            rx_baud_cnt_q <= rx_baud_cnt_q - 16'd1;
          end else begin
            rx_shift_q    <= {rx_sync_q[1], rx_shift_q[7:1]};
            rx_baud_cnt_q <= baud_last_c;
            if (rx_bit_idx_q == 3'd7) rx_state_q   <= RX_STOP;
            else                      rx_bit_idx_q <= rx_bit_idx_q + 3'd1;
          end
        end
        RX_STOP: begin
          if (rx_baud_cnt_q != 16'd0) begin
            rx_baud_cnt_q <= rx_baud_cnt_q - 16'd1;
          end else begin
            rx_state_q <= RX_IDLE;
          end
        end
        default: rx_state_q <= RX_IDLE;
      endcase
    end
  end

endmodule : tang_uart_console

`default_nettype wire
`endif // TANG_UART_CONSOLE_SV_
