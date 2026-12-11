// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_ws2812_ctrl.sv -- Hardware 800 kHz NZR WS2812 Dual RGB LED Controller
// for Sipeed Tang Console 138K (`ws2812_dout` = `J16`, 2x chained GRB LEDs).
//
// Exact Timing at 50 MHz (`T_clk = 20 ns`, fits both WS2812B & WS2812B-V5):
//   * Bit '0': T0H = 18 cycles (360 ns), T0L = 42 cycles (840 ns) -> 1200 ns
//   * Bit '1': T1H = 40 cycles (800 ns), T1L = 20 cycles (400 ns) -> 1200 ns
//   * Latch/Reset (RET): 15,000 cycles (300 us, >280 us V5 spec)
//   * Bit Order: GRB MSB-first, LED0[23:0] then LED1[23:0] (48 bits total)
//
// Wishbone B4 MMIO Register Map (`0x1003_0000`, 8-byte aligned):
//   +0x00 LED0_GRB (RW): [23:0] = {G[7:0], R[7:0], B[7:0]} for LED 0 (Container Health)
//   +0x08 LED1_GRB (RW): [23:0] = {G[7:0], R[7:0], B[7:0]} for LED 1 (RTOS Heartbeat)
//   +0x10 CTRL     (RW): W[0]=trigger transmit pulse, W[1]=auto_tx_on_write (default 1)
//                        R[0]=busy, R[1]=auto_tx, R[31:16]=frame_tx_cnt
//
// Zero latches, zero $div/$mod, Verilator -Wall and Yosys GW5A clean.
// ============================================================================

`ifndef TANG_WS2812_CTRL_SV_
`define TANG_WS2812_CTRL_SV_

`default_nettype none

module tang_ws2812_ctrl #(
    parameter int unsigned T0H_CYCLES   = 18,     // 360 ns @ 50 MHz
    parameter int unsigned T1H_CYCLES   = 40,     // 800 ns @ 50 MHz
    parameter int unsigned BIT_CYCLES   = 60,     // 1200 ns @ 50 MHz (833 kHz)
    parameter int unsigned RESET_CYCLES = 15000   // 300 us @ 50 MHz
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

    // Physical WS2812 Data Out (`J16`)
    output logic        ws2812_dout_o
);

  typedef enum logic [1:0] {
    WS_IDLE  = 2'd0,
    WS_SEND  = 2'd1,
    WS_RESET = 2'd2
  } ws_state_e;

  ws_state_e   st_q;
  logic [23:0] led0_grb_q;
  logic [23:0] led1_grb_q;
  logic        auto_tx_q;
  logic        pending_tx_q;
  logic [47:0] shift_q;
  logic [5:0]  bit_rem_q;
  logic [14:0] cyc_cnt_q;
  logic        dout_q;
  logic [15:0] frame_cnt_q;

  logic        wb_ack_q;
  logic [63:0] wb_dat_q;

  logic        wb_req_c;
  logic [2:0]  reg_sel_c;

  assign wb_req_c      = wb_cyc_i && wb_stb_i;
  assign reg_sel_c     = wb_adr_i[5:3];
  assign wb_stall_o    = 1'b0;
  assign wb_ack_o      = wb_ack_q;
  assign wb_err_o      = 1'b0;
  assign wb_dat_o      = wb_dat_q;
  assign ws2812_dout_o = dout_q;

  logic [14:0] cur_high_c;
  assign cur_high_c = shift_q[47] ? 15'(T1H_CYCLES) : 15'(T0H_CYCLES);

  always_ff @(posedge clk_i) begin : ff_ws2812
    if (rst_i) begin
      st_q         <= WS_IDLE;
      led0_grb_q   <= 24'h00_00_00;
      led1_grb_q   <= 24'h00_00_00;
      auto_tx_q    <= 1'b1;
      pending_tx_q <= 1'b0;
      shift_q      <= 48'd0;
      bit_rem_q    <= 6'd0;
      cyc_cnt_q    <= 15'd0;
      dout_q       <= 1'b0;
      frame_cnt_q  <= 16'd0;
      wb_ack_q     <= 1'b0;
      wb_dat_q     <= 64'd0;
    end else begin
      wb_ack_q <= wb_req_c;

      // Wishbone MMIO
      if (wb_req_c) begin
        if (wb_we_i) begin
          wb_dat_q <= 64'd0;
          unique case (reg_sel_c)
            3'd0: begin
              led0_grb_q <= wb_dat_i[23:0];
              if (auto_tx_q) pending_tx_q <= 1'b1;
            end
            3'd1: begin
              led1_grb_q <= wb_dat_i[23:0];
              if (auto_tx_q) pending_tx_q <= 1'b1;
            end
            3'd2: begin
              auto_tx_q <= wb_dat_i[1];
              if (wb_dat_i[0]) pending_tx_q <= 1'b1;
            end
            default: ;
          endcase
        end else begin
          unique case (reg_sel_c)
            3'd0:    wb_dat_q <= {40'd0, led0_grb_q};
            3'd1:    wb_dat_q <= {40'd0, led1_grb_q};
            3'd2:    wb_dat_q <= {32'd0, frame_cnt_q, 14'd0, auto_tx_q, (st_q != WS_IDLE)};
            default: wb_dat_q <= 64'd0;
          endcase
        end
      end

      // Hardware NZR Serializer FSM
      unique case (st_q)
        WS_IDLE: begin
          dout_q <= 1'b0;
          if (pending_tx_q) begin
            pending_tx_q <= 1'b0;
            shift_q      <= {led0_grb_q, led1_grb_q};
            bit_rem_q    <= 6'd47;
            cyc_cnt_q    <= 15'd0;
            dout_q       <= 1'b1;
            st_q         <= WS_SEND;
          end
        end

        WS_SEND: begin
          if (cyc_cnt_q + 15'd1 >= 15'(BIT_CYCLES)) begin
            cyc_cnt_q <= 15'd0;
            if (bit_rem_q == 6'd0) begin
              dout_q <= 1'b0;
              st_q   <= WS_RESET;
            end else begin
              bit_rem_q <= bit_rem_q - 6'd1;
              shift_q   <= {shift_q[46:0], 1'b0};
              dout_q    <= 1'b1;
            end
          end else begin
            cyc_cnt_q <= cyc_cnt_q + 15'd1;
            dout_q    <= ((cyc_cnt_q + 15'd1) < cur_high_c);
          end
        end

        WS_RESET: begin
          dout_q <= 1'b0;
          if (cyc_cnt_q + 15'd1 >= 15'(RESET_CYCLES)) begin
            cyc_cnt_q   <= 15'd0;
            frame_cnt_q <= frame_cnt_q + 16'd1;
            st_q        <= WS_IDLE;
          end else begin
            cyc_cnt_q <= cyc_cnt_q + 15'd1;
          end
        end

        default: begin
          dout_q <= 1'b0;
          st_q   <= WS_IDLE;
        end
      endcase
    end
  end

endmodule : tang_ws2812_ctrl

`default_nettype wire
`endif // TANG_WS2812_CTRL_SV_
