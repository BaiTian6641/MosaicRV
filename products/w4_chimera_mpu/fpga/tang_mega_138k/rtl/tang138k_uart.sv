// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang138k_uart.sv -- Synthesizable 115200 8N1 UART TX/RX with 16-Byte
// TX/RX FIFOs on 64-bit Wishbone B4 Pipelined MMIO (`0x1000_0000`).
//
// Target: Sipeed Tang Mega 138K (GW5AST-LV138FPG676A) + Tang Console
//   txp = U15, rxp = V14 (v31004+; Y14 on v31002), sys_clk = V22 (50 MHz).
//
// Register Map (8-byte aligned offsets from 0x1000_0000):
//   +0x00 TXDATA  (W: push wdata[7:0] to TX FIFO; R: {32'd0, tx_full, 23'd0, last_tx})
//   +0x08 RXDATA  (R: {32'd0, rx_empty, 23'd0, rx_byte}, pops RX FIFO when !rx_empty)
//   +0x10 STATUS  (R: [0]=tx_full, [1]=tx_empty, [2]=rx_empty, [3]=rx_full,
//                     [4]=tx_busy, [12:8]=tx_cnt, [20:16]=rx_cnt)
//   +0x18 BAUDDIV (RW: [15:0] clock cycles per bit, default CLK_HZ/BAUD_RATE, min 4)
//
// Zero $div/$mod runtime operators; 2-FF rxp synchronizer; Verilator -Wall,
// slang-tidy, and Yosys synth_gowin -family gw5a clean.
// ============================================================================

`ifndef TANG138K_UART_SV_
`define TANG138K_UART_SV_

`default_nettype none

module tang138k_uart #(
    parameter int unsigned CLK_HZ            = 50_000_000,
    parameter int unsigned BAUD_RATE         = 115_200,
    parameter int unsigned BAUD_DIV_OVERRIDE = 0,
    parameter int unsigned FIFO_DEPTH        = 16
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

    // Serial 8N1 Pins
    output logic        txp_o,
    input  logic        rxp_i
);

  localparam int unsigned PTR_W = (FIFO_DEPTH <= 1) ? 1 : $clog2(FIFO_DEPTH);
  localparam int unsigned CNT_W = PTR_W + 1;
  localparam int unsigned RAW_BAUD_DIV =
      (BAUD_DIV_OVERRIDE > 0) ? BAUD_DIV_OVERRIDE : (CLK_HZ / BAUD_RATE);
  localparam logic [15:0] DEFAULT_BAUD_DIV =
      (RAW_BAUD_DIV < 4) ? 16'd4 : 16'(RAW_BAUD_DIV);

  // ------------------------------------------------------- Control & FIFOs
  logic [15:0]       baud_div_q;
  logic [7:0]        last_tx_q;

  logic [7:0]        tx_fifo_q [0:FIFO_DEPTH-1];
  logic [PTR_W-1:0]  tx_wr_ptr_q;
  logic [PTR_W-1:0]  tx_rd_ptr_q;
  logic [CNT_W-1:0]  tx_cnt_q;

  logic [7:0]        rx_fifo_q [0:FIFO_DEPTH-1];
  logic [PTR_W-1:0]  rx_wr_ptr_q;
  logic [PTR_W-1:0]  rx_rd_ptr_q;
  logic [CNT_W-1:0]  rx_cnt_q;

  // ------------------------------------------------------- TX Shift Engine
  logic              tx_busy_q;
  logic [9:0]        tx_shift_q;
  logic [3:0]        tx_bit_cnt_q;
  logic [15:0]       tx_baud_cnt_q;

  // ------------------------------------------------------- RX Shift Engine
  logic [1:0]        rx_sync_q;
  logic              rx_prev_q;
  logic [1:0]        rx_state_q;
  logic [7:0]        rx_shift_q;
  logic [2:0]        rx_bit_idx_q;
  logic [15:0]       rx_baud_cnt_q;

  localparam logic [1:0] RX_IDLE  = 2'd0;
  localparam logic [1:0] RX_START = 2'd1;
  localparam logic [1:0] RX_DATA  = 2'd2;
  localparam logic [1:0] RX_STOP  = 2'd3;

  // ------------------------------------------------------- Wishbone Outputs
  logic              wb_ack_q;
  logic [63:0]       wb_dat_q;

  logic              tx_full_c;
  logic              tx_empty_c;
  logic              rx_full_c;
  logic              rx_empty_c;
  logic              wb_req_c;
  logic [2:0]        reg_sel_c;

  assign tx_full_c  = (tx_cnt_q == CNT_W'(FIFO_DEPTH));
  assign tx_empty_c = (tx_cnt_q == {CNT_W{1'b0}});
  assign rx_full_c  = (rx_cnt_q == CNT_W'(FIFO_DEPTH));
  assign rx_empty_c = (rx_cnt_q == {CNT_W{1'b0}});

  assign wb_req_c   = wb_cyc_i && wb_stb_i;
  assign reg_sel_c  = wb_adr_i[5:3];

  assign wb_stall_o = 1'b0;
  assign wb_ack_o   = wb_ack_q;
  assign wb_err_o   = 1'b0;
  assign wb_dat_o   = wb_dat_q;
  assign txp_o      = tx_busy_q ? tx_shift_q[0] : 1'b1;

  // Combinational FIFO push/pop coordination
  logic        tx_push_c;
  logic        tx_pop_c;
  logic        rx_push_c;
  logic        rx_pop_c;
  logic [15:0] baud_last_c;
  logic [15:0] baud_half_c;

  assign baud_last_c = (baud_div_q > 16'd1) ? (baud_div_q - 16'd1) : 16'd1;
  assign baud_half_c = (baud_div_q > 16'd3) ? ({1'b0, baud_div_q[15:1]} - 16'd1) : 16'd1;

  assign tx_push_c = wb_req_c && wb_we_i && (reg_sel_c == 3'd0) && wb_sel_i[0] && !tx_full_c;
  assign tx_pop_c  = !tx_busy_q && !tx_empty_c;
  assign rx_pop_c  = wb_req_c && !wb_we_i && (reg_sel_c == 3'd1) && !rx_empty_c;
  assign rx_push_c = (rx_state_q == RX_STOP) && (rx_baud_cnt_q == 16'd0) &&
                     rx_sync_q[1] && !rx_full_c;

  // ------------------------------------------------------- Sequential Logic
  always_ff @(posedge clk_i) begin : ff_uart
    if (rst_i) begin
      baud_div_q    <= DEFAULT_BAUD_DIV;
      last_tx_q     <= 8'd0;
      tx_wr_ptr_q   <= {PTR_W{1'b0}};
      tx_rd_ptr_q   <= {PTR_W{1'b0}};
      tx_cnt_q      <= {CNT_W{1'b0}};
      rx_wr_ptr_q   <= {PTR_W{1'b0}};
      rx_rd_ptr_q   <= {PTR_W{1'b0}};
      rx_cnt_q      <= {CNT_W{1'b0}};
      tx_busy_q     <= 1'b0;
      tx_shift_q    <= 10'h3FF;
      tx_bit_cnt_q  <= 4'd0;
      tx_baud_cnt_q <= 16'd0;
      rx_sync_q     <= 2'b11;
      rx_prev_q     <= 1'b1;
      rx_state_q    <= RX_IDLE;
      rx_shift_q    <= 8'd0;
      rx_bit_idx_q  <= 3'd0;
      rx_baud_cnt_q <= 16'd0;
      wb_ack_q      <= 1'b0;
      wb_dat_q      <= 64'd0;
      for (int unsigned i = 0; i < FIFO_DEPTH; i = i + 1) begin
        tx_fifo_q[i] <= 8'd0;
        rx_fifo_q[i] <= 8'd0;
      end
    end else begin
      // Synchronize async rxp pin (2-FF)
      rx_sync_q <= {rx_sync_q[0], rxp_i};
      rx_prev_q <= rx_sync_q[1];

      // Wishbone B4 single-cycle response
      wb_ack_q <= wb_req_c;
      if (wb_req_c) begin
        if (wb_we_i) begin
          wb_dat_q <= 64'd0;
          if ((reg_sel_c == 3'd0) && wb_sel_i[0]) begin
            last_tx_q <= wb_dat_i[7:0];
          end else if ((reg_sel_c == 3'd3) && wb_sel_i[0]) begin
            if (wb_dat_i[15:0] < 16'd4) begin
              baud_div_q <= 16'd4;
            end else begin
              baud_div_q <= wb_dat_i[15:0];
            end
          end
        end else begin
          case (reg_sel_c)
            3'd0: wb_dat_q <= {32'd0, tx_full_c, 23'd0, last_tx_q};
            3'd1: wb_dat_q <= {32'd0, rx_empty_c, 23'd0,
                               rx_empty_c ? 8'd0 : rx_fifo_q[rx_rd_ptr_q]};
            3'd2: wb_dat_q <= {43'd0,
                               rx_cnt_q[4:0],
                               3'd0,
                               tx_cnt_q[4:0],
                               3'd0,
                               tx_busy_q,
                               rx_full_c,
                               rx_empty_c,
                               tx_empty_c,
                               tx_full_c};
            3'd3: wb_dat_q <= {48'd0, baud_div_q};
            default: wb_dat_q <= 64'd0;
          endcase
        end
      end

      // TX FIFO push/pop
      if (tx_push_c) begin
        tx_fifo_q[tx_wr_ptr_q] <= wb_dat_i[7:0];
        tx_wr_ptr_q            <= tx_wr_ptr_q + {{(PTR_W-1){1'b0}}, 1'b1};
      end
      if (tx_pop_c) begin
        tx_rd_ptr_q <= tx_rd_ptr_q + {{(PTR_W-1){1'b0}}, 1'b1};
      end
      case ({tx_push_c, tx_pop_c})
        2'b10:   tx_cnt_q <= tx_cnt_q + {{(CNT_W-1){1'b0}}, 1'b1};
        2'b01:   tx_cnt_q <= tx_cnt_q - {{(CNT_W-1){1'b0}}, 1'b1};
        default: tx_cnt_q <= tx_cnt_q;
      endcase

      // TX 8N1 serializer
      if (!tx_busy_q) begin
        if (tx_pop_c) begin
          tx_busy_q     <= 1'b1;
          tx_shift_q    <= {1'b1, tx_fifo_q[tx_rd_ptr_q], 1'b0};
          tx_bit_cnt_q  <= 4'd9;
          tx_baud_cnt_q <= baud_last_c;
        end
      end else begin
        if (tx_baud_cnt_q != 16'd0) begin
          tx_baud_cnt_q <= tx_baud_cnt_q - 16'd1;
        end else begin
          tx_baud_cnt_q <= baud_last_c;
          tx_shift_q    <= {1'b1, tx_shift_q[9:1]};
          if (tx_bit_cnt_q == 4'd0) begin
            tx_busy_q <= 1'b0;
          end else begin
            tx_bit_cnt_q <= tx_bit_cnt_q - 4'd1;
          end
        end
      end

      // RX FIFO push/pop
      if (rx_push_c) begin
        rx_fifo_q[rx_wr_ptr_q] <= rx_shift_q;
        rx_wr_ptr_q            <= rx_wr_ptr_q + {{(PTR_W-1){1'b0}}, 1'b1};
      end
      if (rx_pop_c) begin
        rx_rd_ptr_q <= rx_rd_ptr_q + {{(PTR_W-1){1'b0}}, 1'b1};
      end
      case ({rx_push_c, rx_pop_c})
        2'b10:   rx_cnt_q <= rx_cnt_q + {{(CNT_W-1){1'b0}}, 1'b1};
        2'b01:   rx_cnt_q <= rx_cnt_q - {{(CNT_W-1){1'b0}}, 1'b1};
        default: rx_cnt_q <= rx_cnt_q;
      endcase

      // RX 8N1 deserializer
      case (rx_state_q)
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
            if (rx_bit_idx_q == 3'd7) begin
              rx_state_q <= RX_STOP;
            end else begin
              rx_bit_idx_q <= rx_bit_idx_q + 3'd1;
            end
          end
        end

        RX_STOP: begin
          if (rx_baud_cnt_q != 16'd0) begin
            rx_baud_cnt_q <= rx_baud_cnt_q - 16'd1;
          end else begin
            rx_state_q <= RX_IDLE;
          end
        end

        default: begin
          rx_state_q <= RX_IDLE;
        end
      endcase
    end
  end

endmodule : tang138k_uart

`default_nettype wire
`endif // TANG138K_UART_SV_
