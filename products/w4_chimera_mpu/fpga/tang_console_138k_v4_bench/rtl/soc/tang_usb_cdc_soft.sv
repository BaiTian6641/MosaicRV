// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_usb_cdc_soft.sv -- Pure-Verilog Full-Speed 12 Mbps USB CDC-ACM Virtual
// Serial Core for Sipeed Tang Console 138K (`usb_dp = H13`, `usb_dn = G13`).
//
// Zero proprietary IP, zero latches, zero $div/$mod.
//
// Features:
//   * 48 MHz 4x-oversampled Full-Speed (12 Mbps) PHY:
//       - 2-FF DP/DN synchronizers, edge-locked DPLL sampling, SE0 reset & EOP
//       - NRZI decoder/encoder, 6-ones bit unstuffing & stuffing
//       - Exact USB 1.1 CRC5 (poly 0x05, residual 0x0C) and CRC16 (poly 0x8005,
//         residual 0x800D) verification & generation
//   * Hardware EP0 Control Enumeration Engine:
//       - Standard Device Descriptor (18B, CDC class 0x02, VID=0x1D50, PID=0x614E)
//       - Complete 67B CDC-ACM Configuration Descriptor (Comm IF0 + Data IF1 +
//         EP2 INT IN + EP1 BULK OUT + EP1 BULK IN)
//       - String Descriptors (LangID 0x0409, "MosaicRV", "Chimera-Nano")
//       - SET_ADDRESS, SET_CONFIGURATION, GET_STATUS, CDC SET/GET_LINE_CODING,
//         SET_CONTROL_LINE_STATE
//   * Hardware EP1 Bulk Serial FIFOs (32B RX / 32B TX) + safe 2-FF toggle CDC
//     bridge to the 50 MHz system clock domain (`sys_clk_i`).
// ============================================================================

`ifndef TANG_USB_CDC_SOFT_SV_
`define TANG_USB_CDC_SOFT_SV_

`default_nettype none

module tang_usb_cdc_soft #(
    parameter int unsigned BUS_RESET_CYCLES = 120 // >=2.5 us SE0 @ 48 MHz
) (
    // 48 MHz USB Full-Speed PHY clock domain
    input  logic       usb_clk_i,
    input  logic       usb_rst_i,

    // Differential USB 1.1 Full-Speed PHY pins (wired to IOBUF at top)
    input  logic       usb_dp_i,
    input  logic       usb_dn_i,
    output logic       usb_dp_o,
    output logic       usb_dn_o,
    output logic       usb_oe_o,

    // 50 MHz System Clock domain byte stream interface (to Console MMIO Tee)
    input  logic       sys_clk_i,
    input  logic       sys_rst_i,

    // System -> USB Host (EP1 IN)
    input  logic       sys_tx_valid_i,
    output logic       sys_tx_ready_o,
    input  logic [7:0] sys_tx_data_i,

    // USB Host -> System (EP1 OUT)
    output logic       sys_rx_valid_o,
    input  logic       sys_rx_ready_i,
    output logic [7:0] sys_rx_data_o,

    // Synchronized status telemetry in sys_clk_i domain
    output logic       usb_configured_o,
    output logic [6:0] usb_dev_addr_o,
    output logic [7:0] usb_enum_cnt_o,
    output logic [7:0] usb_sof_cnt_o,
    output logic [7:0] usb_crc_err_cnt_o
);

  // =========================================================================
  // 1. USB 1.1 Constants (PIDs, Line States, Descriptors)
  // =========================================================================
  localparam logic [7:0] PID_OUT   = 8'hE1;
  localparam logic [7:0] PID_IN    = 8'h69;
  localparam logic [7:0] PID_SOF   = 8'hA5;
  localparam logic [7:0] PID_SETUP = 8'h2D;
  localparam logic [7:0] PID_DATA0 = 8'hC3;
  localparam logic [7:0] PID_DATA1 = 8'h4B;
  localparam logic [7:0] PID_ACK   = 8'hD2;
  localparam logic [7:0] PID_NAK   = 8'h5A;

  // Full-Speed line states: J = {DP=1, DN=0}, K = {DP=0, DN=1}, SE0 = {0, 0}
  localparam logic [1:0] LINE_SE0 = 2'b00;
  localparam logic [1:0] LINE_K   = 2'b01;
  localparam logic [1:0] LINE_J   = 2'b10;

  // Combinational USB CDC-ACM Descriptor ROM (Device 18B + Config 67B + Strings + LineCoding 7B)
  // Offsets:
  //   0..17    : Device Descriptor (18 bytes)
  //   18..84   : Configuration Descriptor (67 bytes: Config + CDC Comm + CDC Data + EPs)
  //   85..88   : String 0 LangID (4 bytes)
  //   89..106  : String 1 "MosaicRV" (18 bytes)
  //   107..132 : String 2 "Chimera-Nano" (26 bytes)
  //   133..139 : CDC Line Coding 115200 8N1 (7 bytes)
  function automatic logic [7:0] desc_rom(input logic [7:0] addr);
    case (addr)
      // ---- Device Descriptor (18 bytes @ 0) ----
      8'd0:   desc_rom = 8'h12; // bLength = 18
      8'd1:   desc_rom = 8'h01; // bDescriptorType = DEVICE
      8'd2:   desc_rom = 8'h10; // bcdUSB = 1.10
      8'd3:   desc_rom = 8'h01;
      8'd4:   desc_rom = 8'h02; // bDeviceClass = CDC (0x02)
      8'd5:   desc_rom = 8'h00; // bDeviceSubClass
      8'd6:   desc_rom = 8'h00; // bDeviceProtocol
      8'd7:   desc_rom = 8'h08; // bMaxPacketSize0 = 8
      8'd8:   desc_rom = 8'h50; // idVendor = 0x1D50 (OpenMoko/OpenHW)
      8'd9:   desc_rom = 8'h1D;
      8'd10:  desc_rom = 8'h4E; // idProduct = 0x614E ("aN")
      8'd11:  desc_rom = 8'h61;
      8'd12:  desc_rom = 8'h00; // bcdDevice = 1.00
      8'd13:  desc_rom = 8'h01;
      8'd14:  desc_rom = 8'h01; // iManufacturer
      8'd15:  desc_rom = 8'h02; // iProduct
      8'd16:  desc_rom = 8'h00; // iSerialNumber
      8'd17:  desc_rom = 8'h01; // bNumConfigurations = 1

      // ---- Configuration Descriptor (67 bytes @ 18) ----
      // Config (9B)
      8'd18:  desc_rom = 8'h09; // bLength
      8'd19:  desc_rom = 8'h02; // CONFIGURATION
      8'd20:  desc_rom = 8'h43; // wTotalLength = 67 (0x0043)
      8'd21:  desc_rom = 8'h00;
      8'd22:  desc_rom = 8'h02; // bNumInterfaces = 2
      8'd23:  desc_rom = 8'h01; // bConfigurationValue = 1
      8'd24:  desc_rom = 8'h00; // iConfiguration
      8'd25:  desc_rom = 8'h80; // bmAttributes (bus powered)
      8'd26:  desc_rom = 8'h32; // bMaxPower = 100 mA
      // Interface 0: CDC Comm (9B)
      8'd27:  desc_rom = 8'h09;
      8'd28:  desc_rom = 8'h04; // INTERFACE
      8'd29:  desc_rom = 8'h00; // bInterfaceNumber = 0
      8'd30:  desc_rom = 8'h00;
      8'd31:  desc_rom = 8'h01; // bNumEndpoints = 1 (EP2 INT IN)
      8'd32:  desc_rom = 8'h02; // CDC Comm Class
      8'd33:  desc_rom = 8'h02; // ACM Subclass
      8'd34:  desc_rom = 8'h01; // AT commands
      8'd35:  desc_rom = 8'h00;
      // CDC Header Functional (5B)
      8'd36:  desc_rom = 8'h05;
      8'd37:  desc_rom = 8'h24;
      8'd38:  desc_rom = 8'h00;
      8'd39:  desc_rom = 8'h10;
      8'd40:  desc_rom = 8'h01;
      // CDC Call Management Functional (5B)
      8'd41:  desc_rom = 8'h05;
      8'd42:  desc_rom = 8'h24;
      8'd43:  desc_rom = 8'h01;
      8'd44:  desc_rom = 8'h00;
      8'd45:  desc_rom = 8'h01;
      // CDC ACM Functional (4B)
      8'd46:  desc_rom = 8'h04;
      8'd47:  desc_rom = 8'h24;
      8'd48:  desc_rom = 8'h02;
      8'd49:  desc_rom = 8'h02;
      // CDC Union Functional (5B)
      8'd50:  desc_rom = 8'h05;
      8'd51:  desc_rom = 8'h24;
      8'd52:  desc_rom = 8'h06;
      8'd53:  desc_rom = 8'h00;
      8'd54:  desc_rom = 8'h01;
      // EP2 Interrupt IN (7B)
      8'd55:  desc_rom = 8'h07;
      8'd56:  desc_rom = 8'h05; // ENDPOINT
      8'd57:  desc_rom = 8'h82; // EP2 IN
      8'd58:  desc_rom = 8'h03; // Interrupt
      8'd59:  desc_rom = 8'h08; // wMaxPacketSize = 8
      8'd60:  desc_rom = 8'h00;
      8'd61:  desc_rom = 8'hFF; // bInterval
      // Interface 1: CDC Data (9B)
      8'd62:  desc_rom = 8'h09;
      8'd63:  desc_rom = 8'h04; // INTERFACE
      8'd64:  desc_rom = 8'h01; // bInterfaceNumber = 1
      8'd65:  desc_rom = 8'h00;
      8'd66:  desc_rom = 8'h02; // bNumEndpoints = 2 (EP1 OUT + EP1 IN)
      8'd67:  desc_rom = 8'h0A; // CDC Data Class
      8'd68:  desc_rom = 8'h00;
      8'd69:  desc_rom = 8'h00;
      8'd70:  desc_rom = 8'h00;
      // EP1 Bulk OUT (7B)
      8'd71:  desc_rom = 8'h07;
      8'd72:  desc_rom = 8'h05; // ENDPOINT
      8'd73:  desc_rom = 8'h01; // EP1 OUT
      8'd74:  desc_rom = 8'h02; // Bulk
      8'd75:  desc_rom = 8'h08; // wMaxPacketSize = 8 (compact, high-reliability FS)
      8'd76:  desc_rom = 8'h00;
      8'd77:  desc_rom = 8'h00;
      // EP1 Bulk IN (7B)
      8'd78:  desc_rom = 8'h07;
      8'd79:  desc_rom = 8'h05; // ENDPOINT
      8'd80:  desc_rom = 8'h81; // EP1 IN
      8'd81:  desc_rom = 8'h02; // Bulk
      8'd82:  desc_rom = 8'h08; // wMaxPacketSize = 8
      8'd83:  desc_rom = 8'h00;
      8'd84:  desc_rom = 8'h00;

      // ---- String 0: LangID US-EN (4B @ 85) ----
      8'd85:  desc_rom = 8'h04;
      8'd86:  desc_rom = 8'h03;
      8'd87:  desc_rom = 8'h09;
      8'd88:  desc_rom = 8'h04;

      // ---- String 1: "MosaicRV" (18B @ 89) ----
      8'd89:  desc_rom = 8'h12;
      8'd90:  desc_rom = 8'h03;
      8'd91:  desc_rom = "M";  8'd92:  desc_rom = 8'h00;
      8'd93:  desc_rom = "o";  8'd94:  desc_rom = 8'h00;
      8'd95:  desc_rom = "s";  8'd96:  desc_rom = 8'h00;
      8'd97:  desc_rom = "a";  8'd98:  desc_rom = 8'h00;
      8'd99:  desc_rom = "i";  8'd100: desc_rom = 8'h00;
      8'd101: desc_rom = "c";  8'd102: desc_rom = 8'h00;
      8'd103: desc_rom = "R";  8'd104: desc_rom = 8'h00;
      8'd105: desc_rom = "V";  8'd106: desc_rom = 8'h00;

      // ---- String 2: "Chimera-Nano" (26B @ 107) ----
      8'd107: desc_rom = 8'h1A;
      8'd108: desc_rom = 8'h03;
      8'd109: desc_rom = "C";  8'd110: desc_rom = 8'h00;
      8'd111: desc_rom = "h";  8'd112: desc_rom = 8'h00;
      8'd113: desc_rom = "i";  8'd114: desc_rom = 8'h00;
      8'd115: desc_rom = "m";  8'd116: desc_rom = 8'h00;
      8'd117: desc_rom = "e";  8'd118: desc_rom = 8'h00;
      8'd119: desc_rom = "r";  8'd120: desc_rom = 8'h00;
      8'd121: desc_rom = "a";  8'd122: desc_rom = 8'h00;
      8'd123: desc_rom = "-";  8'd124: desc_rom = 8'h00;
      8'd125: desc_rom = "N";  8'd126: desc_rom = 8'h00;
      8'd127: desc_rom = "a";  8'd128: desc_rom = 8'h00;
      8'd129: desc_rom = "n";  8'd130: desc_rom = 8'h00;
      8'd131: desc_rom = "o";  8'd132: desc_rom = 8'h00;

      // ---- Default CDC Line Coding: 115200 (0x0001C200), 1 stop, no parity, 8 bits (7B @ 133) ----
      8'd133: desc_rom = 8'h00;
      8'd134: desc_rom = 8'hC2;
      8'd135: desc_rom = 8'h01;
      8'd136: desc_rom = 8'h00;
      8'd137: desc_rom = 8'h00;
      8'd138: desc_rom = 8'h00;
      8'd139: desc_rom = 8'h08;
      default: desc_rom = 8'h00;
    endcase
  endfunction

  // =========================================================================
  // 2. CRC5 & CRC16 Pure Bit-Step Helpers
  // =========================================================================
  function automatic logic [4:0] crc5_step(input logic [4:0] c, input logic d);
    logic inv;
    inv = d ^ c[4];
    crc5_step = {c[3:0], 1'b0} ^ (inv ? 5'b00101 : 5'b00000);
  endfunction

  function automatic logic [15:0] crc16_step(input logic [15:0] c, input logic d);
    logic inv;
    inv = d ^ c[15];
    crc16_step = {c[14:0], 1'b0} ^ (inv ? 16'h8005 : 16'h0000);
  endfunction

  // =========================================================================
  // 3. 48 MHz USB PHY Domain: Sync, Reset, RX Engine, TX Engine, Protocol FSM
  // =========================================================================
  logic [1:0] dp_sync_q, dn_sync_q;
  logic [1:0] line_prev_q;
  logic [1:0] dpll_q;
  logic [7:0] se0_cnt_q;
  logic       bus_reset_c;

  logic [1:0] line_cur_c;
  assign line_cur_c  = {dp_sync_q[1], dn_sync_q[1]};
  assign bus_reset_c = (se0_cnt_q >= 8'(BUS_RESET_CYCLES));

  // TX Engine state
  typedef enum logic [2:0] {
    TX_IDLE   = 3'd0,
    TX_TURN   = 3'd1,
    TX_SYNC   = 3'd2,
    TX_BYTES  = 3'd3,
    TX_CRC    = 3'd4,
    TX_EOP0   = 3'd5,
    TX_EOP1   = 3'd6,
    TX_EOPJ   = 3'd7
  } tx_st_e;

  tx_st_e     tx_st_q;
  logic [1:0] tx_div_q;
  logic [2:0] tx_bit_q;
  logic [2:0] tx_ones_q;
  logic       tx_nrzi_q; // 1 = J, 0 = K
  logic       tx_oe_q;
  logic       tx_dp_q, tx_dn_q;
  logic [7:0] tx_cur_byte_q;  // Current TX byte being shifted out (PID first, then streamed data bytes!)
  logic [1:0] tx_src_q;       // 0=handshake/ZLP, 1=EP0 desc_rom, 2=EP0 zeros, 3=EP1 u_tx_fifo_q
  logic [3:0] tx_len_q;       // total bytes (1 for handshake, 1..9 for DATA)
  logic [3:0] tx_idx_q;
  logic       tx_has_crc_q;
  logic [15:0] tx_crc16_q;
  logic [3:0] tx_crc_bit_q;
  logic [3:0] tx_turn_cnt_q;

  assign usb_oe_o = tx_oe_q;
  assign usb_dp_o = tx_dp_q;
  assign usb_dn_o = tx_dn_q;

  // RX Engine state
  typedef enum logic [1:0] {
    RX_IDLE = 2'd0,
    RX_SYNC = 2'd1,
    RX_PKT  = 2'd2
  } rx_st_e;

  rx_st_e      rx_st_q;
  logic        rx_last_j_q;
  logic [2:0]  rx_ones_q;
  logic        rx_unstuff_q;
  logic [2:0]  rx_sync_zeros_q;
  logic [6:0]  rx_sh_q;
  logic [2:0]  rx_bit_q;
  logic [7:0]  rx_pkt_q [0:11]; // PID + up to 8B data + 2B CRC + spare
  logic [3:0]  rx_len_q;
  logic [4:0]  rx_crc5_q;
  logic [15:0] rx_crc16_q;

  // Protocol & Endpoint state (48 MHz domain)
  logic [6:0]  dev_addr_q;
  logic [6:0]  pend_addr_q;
  logic        pend_set_addr_q;
  logic        configured_q;
  logic [7:0]  enum_cnt_q;
  logic [7:0]  sof_cnt_q;
  logic [7:0]  crc_err_cnt_q;

  // Last valid token
  logic [7:0]  tok_pid_q;
  logic [3:0]  tok_ep_q;
  logic        tok_mine_q;

  // EP0 Control Transfer state
  logic [7:0]  ep0_desc_ptr_q;
  logic [7:0]  ep0_rem_len_q;
  logic        ep0_in_toggle_q;
  logic        ep0_status_zlp_q;
  logic        ep0_send_zeros_q;

  // EP1 Bulk FIFOs (32 bytes each, 1R1W reset-free LUTRAM in 48 MHz domain!)
  logic [7:0]  u_rx_fifo_q [0:31];
  logic [4:0]  u_rx_wr_q, u_rx_rd_q;
  logic [5:0]  u_rx_cnt_q;
  logic [3:0]  rx_push_rem_q;
  logic [3:0]  rx_push_idx_q;

  logic [7:0]  u_tx_fifo_q [0:31];
  logic [4:0]  u_tx_wr_q, u_tx_rd_q;
  logic [5:0]  u_tx_cnt_q;
  logic [3:0]  ep1_tx_inflight_q;
  logic        ep1_in_toggle_q;

  // CDC Toggle Handshake registers:
  // sys_clk -> usb_clk (TX byte)
  logic        sys_tx_req_tog_q;
  logic [7:0]  sys_tx_cdc_dat_q;
  logic [2:0]  usb_tx_req_sync_q;
  logic        usb_tx_ack_tog_q;
  logic [1:0]  sys_tx_ack_sync_q;

  // usb_clk -> sys_clk (RX byte)
  logic        usb_rx_req_tog_q;
  logic [7:0]  usb_rx_cdc_dat_q;
  logic [2:0]  sys_rx_req_sync_q;
  logic        sys_rx_ack_tog_q;
  logic [1:0]  usb_rx_ack_sync_q;

  // Combinational RX packet completion & 1R1W FIFO write-enable helpers
  logic rx_sample_c;
  logic rx_edge_c;
  logic tx_cdc_push_c;
  logic rx_cdc_pop_c;
  logic rx_push_c;
  logic [7:0] tx_fifo_rd_byte_c;
  logic [7:0] rx_fifo_rd_byte_c;
  assign rx_edge_c         = (line_cur_c != line_prev_q);
  assign rx_sample_c       = !tx_oe_q && (dpll_q == 2'd1);
  assign tx_cdc_push_c     = !usb_rst_i && (usb_tx_req_sync_q[2] != usb_tx_ack_tog_q) && (u_tx_cnt_q < 6'd32);
  assign rx_cdc_pop_c      = !usb_rst_i && (usb_rx_req_tog_q == usb_rx_ack_sync_q[1]) && (u_rx_cnt_q != 6'd0);
  assign rx_push_c         = !usb_rst_i && !bus_reset_c && (rx_push_rem_q != 4'd0);
  assign tx_fifo_rd_byte_c = u_tx_fifo_q[u_tx_rd_q + {1'b0, tx_idx_q}];
  assign rx_fifo_rd_byte_c = u_rx_fifo_q[u_rx_rd_q];

  // Clean 1R1W reset-free LUTRAM for RX/TX bulk FIFOs & RX packet buffer (zero 8-port FF mux bloat!)
  always_ff @(posedge usb_clk_i) begin : ff_usb_fifo_ram
    if (tx_cdc_push_c) u_tx_fifo_q[u_tx_wr_q] <= sys_tx_cdc_dat_q;
    if (rx_push_c)     u_rx_fifo_q[u_rx_wr_q] <= rx_pkt_q[rx_push_idx_q];
    if (!usb_rst_i && !bus_reset_c && rx_sample_c && (rx_st_q == RX_PKT) &&
        (line_cur_c != LINE_SE0) && !rx_unstuff_q && (rx_bit_q == 3'd7) && (rx_len_q < 4'd12)) begin
      rx_pkt_q[rx_len_q] <= {((line_cur_c == LINE_J) == rx_last_j_q), rx_sh_q};
    end
  end

  always_ff @(posedge usb_clk_i) begin : ff_usb_core
    if (usb_rst_i) begin
      dp_sync_q         <= 2'b11;
      dn_sync_q         <= 2'b00;
      line_prev_q       <= LINE_J;
      dpll_q            <= 2'd0;
      se0_cnt_q         <= 8'd0;

      tx_st_q           <= TX_IDLE;
      tx_div_q          <= 2'd0;
      tx_bit_q          <= 3'd0;
      tx_ones_q         <= 3'd0;
      tx_nrzi_q         <= 1'b1;
      tx_oe_q           <= 1'b0;
      tx_dp_q           <= 1'b1;
      tx_dn_q           <= 1'b0;
      tx_cur_byte_q     <= 8'd0;
      tx_src_q          <= 2'd0;
      tx_len_q          <= 4'd0;
      tx_idx_q          <= 4'd0;
      tx_has_crc_q      <= 1'b0;
      tx_crc16_q        <= 16'hFFFF;
      tx_crc_bit_q      <= 4'd0;
      tx_turn_cnt_q     <= 4'd0;

      rx_st_q           <= RX_IDLE;
      rx_last_j_q       <= 1'b1;
      rx_ones_q         <= 3'd0;
      rx_unstuff_q      <= 1'b0;
      rx_sync_zeros_q   <= 3'd0;
      rx_sh_q           <= 7'd0;
      rx_bit_q          <= 3'd0;
      rx_len_q          <= 4'd0;
      rx_crc5_q         <= 5'h1F;
      rx_crc16_q        <= 16'hFFFF;

      dev_addr_q        <= 7'd0;
      pend_addr_q       <= 7'd0;
      pend_set_addr_q   <= 1'b0;
      configured_q      <= 1'b0;
      enum_cnt_q        <= 8'd0;
      sof_cnt_q         <= 8'd0;
      crc_err_cnt_q     <= 8'd0;

      tok_pid_q         <= 8'd0;
      tok_ep_q          <= 4'd0;
      tok_mine_q        <= 1'b0;

      ep0_desc_ptr_q    <= 8'd0;
      ep0_rem_len_q     <= 8'd0;
      ep0_in_toggle_q   <= 1'b1;
      ep0_status_zlp_q  <= 1'b0;
      ep0_send_zeros_q  <= 1'b0;

      u_rx_wr_q         <= 5'd0;
      u_rx_rd_q         <= 5'd0;
      u_rx_cnt_q        <= 6'd0;
      rx_push_rem_q     <= 4'd0;
      rx_push_idx_q     <= 4'd0;
      u_tx_wr_q         <= 5'd0;
      u_tx_rd_q         <= 5'd0;
      u_tx_cnt_q        <= 6'd0;
      ep1_tx_inflight_q <= 4'd0;
      ep1_in_toggle_q   <= 1'b0;

      usb_tx_req_sync_q <= 3'd0;
      usb_tx_ack_tog_q  <= 1'b0;
      usb_rx_req_tog_q  <= 1'b0;
      usb_rx_cdc_dat_q  <= 8'd0;
      usb_rx_ack_sync_q <= 2'd0;
    end else begin
      // Synchronize pins & CDC toggles
      dp_sync_q         <= {dp_sync_q[0], usb_dp_i};
      dn_sync_q         <= {dn_sync_q[0], usb_dn_i};
      line_prev_q       <= line_cur_c;
      usb_tx_req_sync_q <= {usb_tx_req_sync_q[1:0], sys_tx_req_tog_q};
      usb_rx_ack_sync_q <= {usb_rx_ack_sync_q[0], sys_rx_ack_tog_q};

      // DPLL 4x oversampling phase lock
      if (tx_oe_q) begin
        dpll_q <= 2'd0;
      end else if (rx_edge_c) begin
        dpll_q <= 2'd0;
      end else begin
        dpll_q <= dpll_q + 2'd1;
      end

      // Bus Reset (SE0) detection
      if (!tx_oe_q && (line_cur_c == LINE_SE0)) begin
        if (se0_cnt_q != 8'hFF) se0_cnt_q <= se0_cnt_q + 8'd1;
      end else begin
        se0_cnt_q <= 8'd0;
      end

      // CDC Bridge & 1B/cycle RX Bulk FIFO Drain
      begin
        if (tx_cdc_push_c) begin
          u_tx_wr_q        <= u_tx_wr_q + 5'd1;
          u_tx_cnt_q       <= u_tx_cnt_q + 6'd1;
          usb_tx_ack_tog_q <= usb_tx_req_sync_q[2];
        end

        if (rx_push_c) begin
          u_rx_wr_q     <= u_rx_wr_q + 5'd1;
          rx_push_idx_q <= rx_push_idx_q + 4'd1;
          rx_push_rem_q <= rx_push_rem_q - 4'd1;
        end

        if (rx_cdc_pop_c) begin
          usb_rx_cdc_dat_q <= rx_fifo_rd_byte_c;
          u_rx_rd_q        <= u_rx_rd_q + 5'd1;
          usb_rx_req_tog_q <= ~usb_rx_req_tog_q;
        end

        if (rx_push_c && !rx_cdc_pop_c)      u_rx_cnt_q <= u_rx_cnt_q + 6'd1;
        else if (!rx_push_c && rx_cdc_pop_c) u_rx_cnt_q <= u_rx_cnt_q - 6'd1;

        if (bus_reset_c) begin
          dev_addr_q        <= 7'd0;
          pend_addr_q       <= 7'd0;
          pend_set_addr_q   <= 1'b0;
          configured_q      <= 1'b0;
          ep0_rem_len_q     <= 8'd0;
          ep0_in_toggle_q   <= 1'b1;
          ep0_status_zlp_q  <= 1'b0;
          ep1_in_toggle_q   <= 1'b0;
          ep1_tx_inflight_q <= 4'd0;
          rx_push_rem_q     <= 4'd0;
          tok_mine_q        <= 1'b0;
          rx_st_q           <= RX_IDLE;
          tx_st_q           <= TX_IDLE;
          tx_oe_q           <= 1'b0;
        end else begin
          // -------------------------------------------------- TX Engine (12 Mbps)
          if (tx_st_q != TX_IDLE) begin
            if (tx_st_q == TX_TURN) begin
              tx_oe_q <= 1'b0;
              if (tx_turn_cnt_q == 4'd0) begin
                tx_oe_q   <= 1'b1;
                tx_dp_q   <= 1'b0; // First SYNC bit is K
                tx_dn_q   <= 1'b1;
                tx_nrzi_q <= 1'b0;
                tx_div_q  <= 2'd0;
                tx_bit_q  <= 3'd0;
                tx_ones_q <= 3'd0;
                tx_st_q   <= TX_SYNC;
              end else begin
                tx_turn_cnt_q <= tx_turn_cnt_q - 4'd1;
              end
            end else begin
              tx_div_q <= tx_div_q + 2'd1;
              if (tx_div_q == 2'd3) begin
                logic send_bit_v;
                logic next_nrzi_v;
                unique case (tx_st_q)
                  TX_SYNC: begin
                    // Already sent bit 0 (K) on entry to TX_SYNC; send bits 1..7 of 0x80
                    if (tx_bit_q == 3'd7) begin
                      // First bit of PID (`tx_cur_byte_q[0]`)
                      send_bit_v  = tx_cur_byte_q[0];
                      next_nrzi_v = send_bit_v ? tx_nrzi_q : ~tx_nrzi_q;
                      tx_nrzi_q   <= next_nrzi_v;
                      tx_dp_q     <= next_nrzi_v;
                      tx_dn_q     <= ~next_nrzi_v;
                      tx_ones_q   <= send_bit_v ? (tx_ones_q + 3'd1) : 3'd0;
                      tx_idx_q    <= 4'd0;
                      tx_bit_q    <= 3'd1;
                      tx_crc16_q  <= 16'hFFFF;
                      tx_st_q     <= TX_BYTES;
                    end else begin
                      send_bit_v  = (tx_bit_q == 3'd6); // bit 7 (last sync bit) is '1' -> KK
                      next_nrzi_v = send_bit_v ? tx_nrzi_q : ~tx_nrzi_q;
                      tx_nrzi_q   <= next_nrzi_v;
                      tx_dp_q     <= next_nrzi_v;
                      tx_dn_q     <= ~next_nrzi_v;
                      tx_ones_q   <= send_bit_v ? 3'd1 : 3'd0;
                      tx_bit_q    <= tx_bit_q + 3'd1;
                    end
                  end

                  TX_BYTES: begin
                    if (tx_ones_q == 3'd6) begin
                      // Bit-stuffing: insert 0 (toggle NRZI)
                      next_nrzi_v = ~tx_nrzi_q;
                      tx_nrzi_q   <= next_nrzi_v;
                      tx_dp_q     <= next_nrzi_v;
                      tx_dn_q     <= ~next_nrzi_v;
                      tx_ones_q   <= 3'd0;
                    end else if (tx_idx_q >= tx_len_q) begin
                      if (tx_has_crc_q) begin
                        send_bit_v  = ~tx_crc16_q[15];
                        next_nrzi_v = send_bit_v ? tx_nrzi_q : ~tx_nrzi_q;
                        tx_nrzi_q   <= next_nrzi_v;
                        tx_dp_q     <= next_nrzi_v;
                        tx_dn_q     <= ~next_nrzi_v;
                        tx_ones_q   <= send_bit_v ? (tx_ones_q + 3'd1) : 3'd0;
                        tx_crc_bit_q <= 4'd1;
                        tx_st_q     <= TX_CRC;
                      end else begin
                        tx_dp_q <= 1'b0;
                        tx_dn_q <= 1'b0;
                        tx_st_q <= TX_EOP0;
                      end
                    end else begin
                      send_bit_v  = tx_cur_byte_q[tx_bit_q];
                      next_nrzi_v = send_bit_v ? tx_nrzi_q : ~tx_nrzi_q;
                      tx_nrzi_q   <= next_nrzi_v;
                      tx_dp_q     <= next_nrzi_v;
                      tx_dn_q     <= ~next_nrzi_v;
                      tx_ones_q   <= send_bit_v ? (tx_ones_q + 3'd1) : 3'd0;
                      if (tx_idx_q != 4'd0) begin
                        tx_crc16_q <= crc16_step(tx_crc16_q, send_bit_v);
                      end
                      if (tx_bit_q == 3'd7) begin
                        tx_bit_q <= 3'd0;
                        tx_idx_q <= tx_idx_q + 4'd1;
                        if ((tx_idx_q + 4'd1) < tx_len_q) begin
                          unique case (tx_src_q)
                            2'd1:    tx_cur_byte_q <= desc_rom(ep0_desc_ptr_q + {4'd0, tx_idx_q});
                            2'd3:    tx_cur_byte_q <= tx_fifo_rd_byte_c;
                            default: tx_cur_byte_q <= 8'h00;
                          endcase
                        end
                      end else begin
                        tx_bit_q <= tx_bit_q + 3'd1;
                      end
                    end
                  end

                  TX_CRC: begin
                    if (tx_ones_q == 3'd6) begin
                      next_nrzi_v = ~tx_nrzi_q;
                      tx_nrzi_q   <= next_nrzi_v;
                      tx_dp_q     <= next_nrzi_v;
                      tx_dn_q     <= ~next_nrzi_v;
                      tx_ones_q   <= 3'd0;
                    end else if (tx_crc_bit_q == 4'd0) begin
                      // All 16 CRC bits sent (wrapped 1..15 -> 0)
                      tx_dp_q <= 1'b0;
                      tx_dn_q <= 1'b0;
                      tx_st_q <= TX_EOP0;
                    end else begin
                      send_bit_v  = ~tx_crc16_q[4'd15 - tx_crc_bit_q];
                      next_nrzi_v = send_bit_v ? tx_nrzi_q : ~tx_nrzi_q;
                      tx_nrzi_q   <= next_nrzi_v;
                      tx_dp_q     <= next_nrzi_v;
                      tx_dn_q     <= ~next_nrzi_v;
                      tx_ones_q   <= send_bit_v ? (tx_ones_q + 3'd1) : 3'd0;
                      tx_crc_bit_q <= tx_crc_bit_q + 4'd1;
                    end
                  end

                  TX_EOP0: begin
                    tx_dp_q <= 1'b0;
                    tx_dn_q <= 1'b0;
                    tx_st_q <= TX_EOP1;
                  end
                  TX_EOP1: begin
                    tx_dp_q <= 1'b1; // Drive J for 1 bit time
                    tx_dn_q <= 1'b0;
                    tx_st_q <= TX_EOPJ;
                  end
                  TX_EOPJ: begin
                    tx_oe_q <= 1'b0;
                    tx_st_q <= TX_IDLE;
                  end
                  default: begin
                    tx_oe_q <= 1'b0;
                    tx_st_q <= TX_IDLE;
                  end
                endcase
              end
            end
          end

          // -------------------------------------------------- RX Engine (4x Oversampled)
          if (rx_sample_c) begin
            unique case (rx_st_q)
              RX_IDLE: begin
                if (line_cur_c == LINE_K) begin
                  rx_st_q         <= RX_SYNC;
                  rx_last_j_q     <= 1'b0;
                  rx_sync_zeros_q <= 3'd1; // First J->K edge is SYNC bit 0 ('0')
                end
              end

              RX_SYNC: begin
                if (line_cur_c == LINE_SE0) begin
                  rx_st_q <= RX_IDLE;
                end else begin
                  logic is_j_v, dec_bit_v;
                  is_j_v      = (line_cur_c == LINE_J);
                  dec_bit_v   = (is_j_v == rx_last_j_q);
                  rx_last_j_q <= is_j_v;
                  if (!dec_bit_v) begin
                    if (rx_sync_zeros_q != 3'd7) rx_sync_zeros_q <= rx_sync_zeros_q + 3'd1;
                  end else if (rx_sync_zeros_q >= 3'd3) begin
                    // Saw >=3 NRZI transitions followed by K-K ('1') -> end of SYNC byte!
                    rx_st_q      <= RX_PKT;
                    rx_ones_q    <= 3'd1;
                    rx_unstuff_q <= 1'b0;
                    rx_bit_q     <= 3'd0;
                    rx_len_q     <= 4'd0;
                    rx_crc5_q    <= 5'h1F;
                    rx_crc16_q   <= 16'hFFFF;
                  end else begin
                    rx_st_q <= RX_IDLE;
                  end
                end
              end

              RX_PKT: begin
                if (line_cur_c == LINE_SE0) begin
                  // EOP! Process completed packet
                  rx_st_q <= RX_IDLE;
                  if (rx_len_q >= 4'd1) begin
                    logic [7:0] pid_v;
                    pid_v = rx_pkt_q[0];
                    // Validate PID complement nibble
                    if (pid_v[3:0] == ~pid_v[7:4]) begin
                      // -------- Token Packets (3 bytes: PID + 2B + CRC5==0x0C)
                      if ((pid_v == PID_OUT) || (pid_v == PID_IN) ||
                          (pid_v == PID_SETUP) || (pid_v == PID_SOF)) begin
                        if ((rx_len_q == 4'd3) && (rx_crc5_q == 5'h0C)) begin
                          logic [6:0] addr_v;
                          logic [3:0] ep_v;
                          addr_v = rx_pkt_q[1][6:0];
                          ep_v   = {rx_pkt_q[2][2:0], rx_pkt_q[1][7]};
                          if (pid_v == PID_SOF) begin
                            sof_cnt_q <= sof_cnt_q + 8'd1;
                          end else if (addr_v == dev_addr_q) begin
                            tok_pid_q  <= pid_v;
                            tok_ep_q   <= ep_v;
                            tok_mine_q <= 1'b1;
                            if (pid_v == PID_IN) begin
                              // Respond to IN immediately!
                              if (ep_v == 4'd0) begin
                                // EP0 IN (descriptor chunk or ZLP status)
                                tx_cur_byte_q <= ep0_in_toggle_q ? PID_DATA1 : PID_DATA0;
                                tx_has_crc_q  <= 1'b1;
                                if (ep0_status_zlp_q) begin
                                  tx_len_q <= 4'd1; // ZLP
                                  tx_src_q <= 2'd0;
                                end else begin
                                  logic [3:0] chunk_v;
                                  chunk_v  = (ep0_rem_len_q > 8'd8) ? 4'd8 : ep0_rem_len_q[3:0];
                                  tx_len_q <= 4'd1 + chunk_v;
                                  tx_src_q <= ep0_send_zeros_q ? 2'd2 : 2'd1;
                                end
                                tx_turn_cnt_q <= 4'd4;
                                tx_st_q       <= TX_TURN;
                              end else if ((ep_v == 4'd1) && configured_q) begin
                                // EP1 Bulk IN (Device -> Host virtual serial TX)
                                if (u_tx_cnt_q != 6'd0) begin
                                  logic [3:0] cnt_v;
                                  cnt_v             = (u_tx_cnt_q > 6'd8) ? 4'd8 : u_tx_cnt_q[3:0];
                                  tx_cur_byte_q     <= ep1_in_toggle_q ? PID_DATA1 : PID_DATA0;
                                  tx_src_q          <= 2'd3;
                                  tx_len_q          <= 4'd1 + cnt_v;
                                  tx_has_crc_q      <= 1'b1;
                                  ep1_tx_inflight_q <= cnt_v;
                                  tx_turn_cnt_q     <= 4'd4;
                                  tx_st_q           <= TX_TURN;
                                end else begin
                                  tx_cur_byte_q <= PID_NAK;
                                  tx_src_q      <= 2'd0;
                                  tx_len_q      <= 4'd1;
                                  tx_has_crc_q  <= 1'b0;
                                  tx_turn_cnt_q <= 4'd4;
                                  tx_st_q       <= TX_TURN;
                                end
                              end else begin
                                // EP2 INT IN or unconfigured EP1 -> NAK
                                tx_cur_byte_q <= PID_NAK;
                                tx_src_q      <= 2'd0;
                                tx_len_q      <= 4'd1;
                                tx_has_crc_q  <= 1'b0;
                                tx_turn_cnt_q <= 4'd4;
                                tx_st_q       <= TX_TURN;
                              end
                            end
                          end else begin
                            tok_mine_q <= 1'b0;
                          end
                        end else begin
                          crc_err_cnt_q <= crc_err_cnt_q + 8'd1;
                        end
                      end
                      // -------- Data Packets (DATA0/DATA1, CRC16 == 0x800D)
                      else if ((pid_v == PID_DATA0) || (pid_v == PID_DATA1)) begin
                        if (tok_mine_q) begin
                          if ((rx_len_q >= 4'd3) && (rx_crc16_q == 16'h800D)) begin
                            logic [3:0] pay_len_v;
                            pay_len_v = rx_len_q - 4'd3; // exclude PID + 2B CRC16
                            if ((tok_pid_q == PID_SETUP) && (tok_ep_q == 4'd0) && (pay_len_v == 4'd8)) begin
                              // Decode 8-byte SETUP packet in rx_pkt_q[1..8]
                              logic [7:0] breq_v, wval_lo_v, wval_hi_v;
                              logic [15:0] wlen_v;
                              breq_v    = rx_pkt_q[2];
                              wval_lo_v = rx_pkt_q[3];
                              wval_hi_v = rx_pkt_q[4];
                              wlen_v    = {rx_pkt_q[8], rx_pkt_q[7]};

                              ep0_in_toggle_q  <= 1'b1; // DATA1 for first IN packet
                              ep0_status_zlp_q <= 1'b0;
                              ep0_send_zeros_q <= 1'b0;
                              pend_set_addr_q  <= 1'b0;

                              unique case (breq_v)
                                8'h06: begin // GET_DESCRIPTOR
                                  logic [7:0] max_l_v;
                                  unique case (wval_hi_v)
                                    8'h01: begin // DEVICE (18B @ 0)
                                      ep0_desc_ptr_q <= 8'd0;
                                      max_l_v = 8'd18;
                                    end
                                    8'h02: begin // CONFIGURATION (67B @ 18)
                                      ep0_desc_ptr_q <= 8'd18;
                                      max_l_v = 8'd67;
                                    end
                                    8'h03: begin // STRING
                                      if (wval_lo_v == 8'd0) begin
                                        ep0_desc_ptr_q <= 8'd85;
                                        max_l_v = 8'd4;
                                      end else if (wval_lo_v == 8'd1) begin
                                        ep0_desc_ptr_q <= 8'd89;
                                        max_l_v = 8'd18;
                                      end else begin
                                        ep0_desc_ptr_q <= 8'd107;
                                        max_l_v = 8'd26;
                                      end
                                    end
                                    default: begin
                                      ep0_desc_ptr_q <= 8'd0;
                                      max_l_v = 8'd18;
                                    end
                                  endcase
                                  ep0_rem_len_q <= (wlen_v < {8'd0, max_l_v}) ? wlen_v[7:0] : max_l_v;
                                  enum_cnt_q    <= enum_cnt_q + 8'd1;
                                end
                                8'h05: begin // SET_ADDRESS
                                  pend_addr_q      <= wval_lo_v[6:0];
                                  pend_set_addr_q  <= 1'b1;
                                  ep0_status_zlp_q <= 1'b1;
                                  ep0_rem_len_q    <= 8'd0;
                                  enum_cnt_q       <= enum_cnt_q + 8'd1;
                                end
                                8'h09: begin // SET_CONFIGURATION
                                  configured_q     <= (wval_lo_v != 8'd0);
                                  ep1_in_toggle_q  <= 1'b0;
                                  ep0_status_zlp_q <= 1'b1;
                                  ep0_rem_len_q    <= 8'd0;
                                  enum_cnt_q       <= enum_cnt_q + 8'd1;
                                end
                                8'h21: begin // CDC GET_LINE_CODING (7B @ 133)
                                  ep0_desc_ptr_q <= 8'd133;
                                  ep0_rem_len_q  <= (wlen_v < 16'd7) ? wlen_v[7:0] : 8'd7;
                                end
                                8'h00: begin // GET_STATUS (2 zero bytes)
                                  ep0_send_zeros_q <= 1'b1;
                                  ep0_rem_len_q    <= 8'd2;
                                end
                                default: begin // SET_LINE_CODING (0x20), SET_CONTROL_LINE_STATE (0x22), etc.
                                  ep0_status_zlp_q <= 1'b1;
                                  ep0_rem_len_q    <= 8'd0;
                                end
                              endcase
                              tx_cur_byte_q <= PID_ACK;
                              tx_src_q      <= 2'd0;
                              tx_len_q      <= 4'd1;
                              tx_has_crc_q  <= 1'b0;
                              tx_turn_cnt_q <= 4'd4;
                              tx_st_q       <= TX_TURN;
                            end else if ((tok_pid_q == PID_OUT) && (tok_ep_q == 4'd0)) begin
                              // EP0 OUT (status stage ZLP or SET_LINE_CODING data) -> ACK
                              tx_cur_byte_q <= PID_ACK;
                              tx_src_q      <= 2'd0;
                              tx_len_q      <= 4'd1;
                              tx_has_crc_q  <= 1'b0;
                              tx_turn_cnt_q <= 4'd4;
                              tx_st_q       <= TX_TURN;
                            end else if ((tok_pid_q == PID_OUT) && (tok_ep_q == 4'd1) && configured_q) begin
                              // EP1 Bulk OUT (Host -> Device virtual serial RX, drained 1B/cyc!)
                              if ((rx_push_rem_q == 4'd0) && ((6'd32 - u_rx_cnt_q) >= {2'd0, pay_len_v})) begin
                                rx_push_rem_q <= pay_len_v;
                                rx_push_idx_q <= 4'd1;
                                tx_cur_byte_q <= PID_ACK;
                              end else begin
                                tx_cur_byte_q <= PID_NAK;
                              end
                              tx_src_q      <= 2'd0;
                              tx_len_q      <= 4'd1;
                              tx_has_crc_q  <= 1'b0;
                              tx_turn_cnt_q <= 4'd4;
                              tx_st_q       <= TX_TURN;
                            end
                          end else begin
                            crc_err_cnt_q <= crc_err_cnt_q + 8'd1;
                          end
                          tok_mine_q <= 1'b0;
                        end
                      end
                      // -------- Handshake ACK from Host (after our IN DATA packet)
                      else if (pid_v == PID_ACK) begin
                        if (tok_mine_q && (tok_pid_q == PID_IN)) begin
                          if (tok_ep_q == 4'd0) begin
                            if (ep0_status_zlp_q) begin
                              ep0_status_zlp_q <= 1'b0;
                              if (pend_set_addr_q) begin
                                dev_addr_q      <= pend_addr_q;
                                pend_set_addr_q <= 1'b0;
                              end
                            end else begin
                              logic [7:0] sent_v;
                              sent_v = (ep0_rem_len_q > 8'd8) ? 8'd8 : ep0_rem_len_q;
                              ep0_desc_ptr_q  <= ep0_desc_ptr_q + sent_v;
                              ep0_rem_len_q   <= ep0_rem_len_q - sent_v;
                              ep0_in_toggle_q <= ~ep0_in_toggle_q;
                            end
                          end else if ((tok_ep_q == 4'd1) && (ep1_tx_inflight_q != 4'd0)) begin
                            u_tx_rd_q         <= u_tx_rd_q + {1'b0, ep1_tx_inflight_q};
                            u_tx_cnt_q        <= u_tx_cnt_q - {2'd0, ep1_tx_inflight_q} + (tx_cdc_push_c ? 6'd1 : 6'd0);
                            ep1_tx_inflight_q <= 4'd0;
                            ep1_in_toggle_q   <= ~ep1_in_toggle_q;
                          end
                          tok_mine_q <= 1'b0;
                        end
                      end
                    end
                  end
                end else begin
                  // Active data bit sampling
                  logic is_j_v, dec_bit_v;
                  is_j_v      = (line_cur_c == LINE_J);
                  dec_bit_v   = (is_j_v == rx_last_j_q);
                  rx_last_j_q <= is_j_v;

                  if (rx_unstuff_q) begin
                    // Discard stuffed 0 bit
                    rx_unstuff_q <= 1'b0;
                    rx_ones_q    <= 3'd0;
                  end else begin
                    if (dec_bit_v) begin
                      if (rx_ones_q == 3'd5) begin
                        rx_unstuff_q <= 1'b1;
                        rx_ones_q    <= 3'd0;
                      end else begin
                        rx_ones_q <= rx_ones_q + 3'd1;
                      end
                    end else begin
                      rx_ones_q <= 3'd0;
                    end

                    // Update CRCs on payload bits (after PID byte rx_len_q > 0)
                    if (rx_len_q != 4'd0) begin
                      rx_crc5_q  <= crc5_step(rx_crc5_q, dec_bit_v);
                      rx_crc16_q <= crc16_step(rx_crc16_q, dec_bit_v);
                    end

                    // Shift LSB first into byte buffer (byte capture in reset-free ff_usb_fifo_ram)
                    if (rx_bit_q == 3'd7) begin
                      if (rx_len_q < 4'd12) begin
                        rx_len_q <= rx_len_q + 4'd1;
                      end
                      rx_bit_q <= 3'd0;
                    end else begin
                      rx_sh_q  <= {dec_bit_v, rx_sh_q[6:1]};
                      rx_bit_q <= rx_bit_q + 3'd1;
                    end
                  end
                end
              end

              default: rx_st_q <= RX_IDLE;
            endcase
          end
        end
      end
    end
  end

  // =========================================================================
  // 4. 50 MHz System Clock Domain CDC Bridge & Status Synchronizers
  // =========================================================================
  logic [1:0]  cfg_sync_q;
  logic [6:0]  addr_sync0_q, addr_sync1_q;
  logic [7:0]  enum_sync0_q, enum_sync1_q;
  logic [7:0]  sof_sync0_q,  sof_sync1_q;
  logic [7:0]  cerr_sync0_q, cerr_sync1_q;

  logic        sys_rx_valid_q;
  logic [7:0]  sys_rx_data_q;

  assign sys_tx_ready_o   = (sys_tx_req_tog_q == sys_tx_ack_sync_q[1]);
  assign sys_rx_valid_o   = sys_rx_valid_q;
  assign sys_rx_data_o    = sys_rx_data_q;
  assign usb_configured_o = cfg_sync_q[1];
  assign usb_dev_addr_o   = addr_sync1_q;
  assign usb_enum_cnt_o   = enum_sync1_q;
  assign usb_sof_cnt_o    = sof_sync1_q;
  assign usb_crc_err_cnt_o = cerr_sync1_q;

  always_ff @(posedge sys_clk_i) begin : ff_sys_cdc
    if (sys_rst_i) begin
      sys_tx_req_tog_q  <= 1'b0;
      sys_tx_cdc_dat_q  <= 8'd0;
      sys_tx_ack_sync_q <= 2'd0;
      sys_rx_req_sync_q <= 3'd0;
      sys_rx_ack_tog_q  <= 1'b0;
      sys_rx_valid_q    <= 1'b0;
      sys_rx_data_q     <= 8'd0;
      cfg_sync_q        <= 2'd0;
      addr_sync0_q      <= 7'd0;
      addr_sync1_q      <= 7'd0;
      enum_sync0_q      <= 8'd0;
      enum_sync1_q      <= 8'd0;
      sof_sync0_q       <= 8'd0;
      sof_sync1_q       <= 8'd0;
      cerr_sync0_q      <= 8'd0;
      cerr_sync1_q      <= 8'd0;
    end else begin
      sys_tx_ack_sync_q <= {sys_tx_ack_sync_q[0], usb_tx_ack_tog_q};
      sys_rx_req_sync_q <= {sys_rx_req_sync_q[1:0], usb_rx_req_tog_q};
      cfg_sync_q        <= {cfg_sync_q[0], configured_q};
      addr_sync0_q      <= dev_addr_q;
      addr_sync1_q      <= addr_sync0_q;
      enum_sync0_q      <= enum_cnt_q;
      enum_sync1_q      <= enum_sync0_q;
      sof_sync0_q       <= sof_cnt_q;
      sof_sync1_q       <= sof_sync0_q;
      cerr_sync0_q      <= crc_err_cnt_q;
      cerr_sync1_q      <= cerr_sync0_q;

      // System -> USB byte push
      if (sys_tx_valid_i && sys_tx_ready_o) begin
        sys_tx_cdc_dat_q <= sys_tx_data_i;
        sys_tx_req_tog_q <= ~sys_tx_req_tog_q;
      end

      // USB -> System byte pull
      if (sys_rx_valid_q && sys_rx_ready_i) begin
        sys_rx_valid_q <= 1'b0;
      end else if (!sys_rx_valid_q && (sys_rx_req_sync_q[2] != sys_rx_ack_tog_q)) begin
        sys_rx_data_q    <= usb_rx_cdc_dat_q;
        sys_rx_valid_q   <= 1'b1;
        sys_rx_ack_tog_q <= sys_rx_req_sync_q[2];
      end
    end
  end

endmodule : tang_usb_cdc_soft

`default_nettype wire
`endif // TANG_USB_CDC_SOFT_SV_
