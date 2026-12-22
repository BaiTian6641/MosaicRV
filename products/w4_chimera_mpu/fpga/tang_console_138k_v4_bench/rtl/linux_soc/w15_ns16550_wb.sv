// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// w15_ns16550_wb.sv -- OpenSBI / Linux `earlycon=uart8250,mmio32` Compatible
// NS16550A Wishbone B4 Register Overlay (`0x1000_1000`, `reg-shift = 2`,
// `reg-io-width = 4`) bridging directly to `tang_uart_console`'s live TX/RX
// FIFOs (+ internal MCR[4] loopback FIFO) and driving PLIC Source ID 1!
//
// Register Map (`0x1000_1000 .. 0x1000_1FFF`, 32-bit stride):
//   +0x00 RBR (R) / THR (W) / DLL (RW when LCR[7]=1)
//   +0x04 IER (RW)          / DLM (RW when LCR[7]=1)
//   +0x08 IIR (R: 0xC1/0xC2/0xC4 16550A FIFO signature) / FCR (W: FIFO en/rst)
//   +0x0C LCR (RW: default 8'h03 = 8N1, bit[7]=DLAB)
//   +0x10 MCR (RW: bit[4]=local loopback mode)
//   +0x14 LSR (RO: [0]=DR, [5]=THRE, [6]=TEMT)
//   +0x18 MSR (RO: DCD|DSR|CTS ready = 8'hB0, or MCR loopback bits)
//   +0x1C SCR (RW: 8-bit scratch register for 16550A auto-detection)
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, zero $div/$mod.
// Clean under Verilator `-Wall`, Slang `-Werror`, Yosys GW5A, and SymbiYosys.
// ============================================================================

`ifndef W15_NS16550_WB_SV_
`define W15_NS16550_WB_SV_

`default_nettype none

module w15_ns16550_wb (
  input  logic        clk_i,
  input  logic        rst_i,

  // 64-Bit Wishbone B4 Slave (`0x1000_1000 .. 0x1000_1FFF`)
  input  logic        wb_cyc_i,
  input  logic        wb_stb_i,
  input  logic        wb_we_i,
  input  logic [11:0] wb_adr_i,
  input  logic [63:0] wb_dat_i,
  input  logic [7:0]  wb_sel_i,
  output logic        wb_stall_o,
  output logic        wb_ack_o,
  output logic        wb_err_o,
  output logic [63:0] wb_dat_o,

  // Direct FIFO Bridge to `tang_uart_console`
  output logic        con_tx_push_o,
  output logic [7:0]  con_tx_data_o,
  output logic        con_rx_pop_o,
  output logic        con_tx_clr_o,
  output logic        con_rx_clr_o,
  input  logic [7:0]  con_rx_data_i,
  input  logic        con_rx_empty_i,
  input  logic        con_tx_full_i,
  input  logic        con_tx_empty_i,
  input  logic        con_tx_busy_i,

  // Level-High Interrupt Output -> PLIC Source ID 1
  output logic        uart_irq_o
);

  logic [7:0] dll_q, dlm_q;
  logic [3:0] ier_q;
  logic       fcr_en_q;
  logic [7:0] lcr_q;
  logic [4:0] mcr_q;
  logic [7:0] scr_q;
  logic       thre_ip_q;
  logic       prev_tx_empty_q;
  logic       lb_push_d1_q;

  // Internal 16-byte MCR[4] Loopback FIFO (self-test & Linux 8250 loopback probe!)
  logic [7:0] lb_fifo_q [0:15];
  logic [3:0] lb_wr_q, lb_rd_q;
  logic [4:0] lb_cnt_q;
  wire        lb_empty_c = (lb_cnt_q == 5'd0);
  wire        lb_full_c  = (lb_cnt_q == 5'd16);

  logic        wb_ack_q;
  logic [63:0] wb_dat_q;

  assign wb_stall_o = wb_ack_q;
  assign wb_ack_o   = wb_ack_q && wb_cyc_i;
  assign wb_err_o   = 1'b0;
  assign wb_dat_o   = wb_dat_q;

  wire req_fire_c = wb_cyc_i && wb_stb_i && !wb_stall_o;

  // 32-bit lane decode (`reg-shift = 2`, 32-bit stride +0x00..+0x1C)
  wire        wr_hi_lane_c = wb_we_i && (wb_sel_i[7:4] != 4'h0) && (wb_sel_i[3:0] == 4'h0);
  wire        eff_word_hi  = wb_we_i ? (wr_hi_lane_c ? 1'b1 : wb_adr_i[2]) : wb_adr_i[2];
  wire [2:0]  reg_idx_c    = {wb_adr_i[4:3], eff_word_hi};
  wire [7:0]  eff_wbyte_c  = wr_hi_lane_c ? wb_dat_i[39:32] : wb_dat_i[7:0];
  wire        eff_wsel0_c  = wr_hi_lane_c ? wb_sel_i[4]     : wb_sel_i[0];
  wire        dlab_c       = lcr_q[7];
  wire        loopback_c   = mcr_q[4];

  wire        eff_rx_empty_c = loopback_c ? lb_empty_c     : con_rx_empty_i;
  wire [7:0]  eff_rx_data_c  = loopback_c ? lb_fifo_q[lb_rd_q] : con_rx_data_i;
  wire        eff_tx_full_c  = loopback_c ? lb_full_c      : con_tx_full_i;
  wire        eff_tx_empty_c = loopback_c ? 1'b1           : con_tx_empty_i;
  wire        eff_tx_busy_c  = loopback_c ? 1'b0           : con_tx_busy_i;

  wire        irq_rx_c = ier_q[0] && !eff_rx_empty_c;
  wire        irq_tx_c = ier_q[1] && thre_ip_q;
  assign      uart_irq_o = irq_rx_c || irq_tx_c;

  wire [7:0] iir_val_c = {fcr_en_q ? 2'b11 : 2'b00, 2'b00,
                          irq_rx_c ? 4'b0100 :
                          irq_tx_c ? 4'b0010 : 4'b0001};
  wire [7:0] lsr_val_c = {1'b0, (eff_tx_empty_c && !eff_tx_busy_c), !eff_tx_full_c,
                          4'b0000, !eff_rx_empty_c};
  wire [7:0] msr_val_c = loopback_c ? {mcr_q[3], mcr_q[2], mcr_q[0], mcr_q[1], 4'b0000}
                                    : 8'hB0; // DCD | DSR | CTS

  // Direct combinational FIFO strobes gated strictly by `req_fire_c`
  wire thr_wr_c  = req_fire_c &&  wb_we_i && eff_wsel0_c && (reg_idx_c == 3'd0) && !dlab_c;
  wire rbr_rd_c  = req_fire_c && !wb_we_i && (reg_idx_c == 3'd0) && !dlab_c;
  wire iir_rd_c  = req_fire_c && !wb_we_i && (reg_idx_c == 3'd2);
  wire fcr_wr_c  = req_fire_c &&  wb_we_i && eff_wsel0_c && (reg_idx_c == 3'd2);
  wire ier_wr_c  = req_fire_c &&  wb_we_i && eff_wsel0_c && (reg_idx_c == 3'd1) && !dlab_c;

  assign con_tx_push_o = thr_wr_c && !loopback_c;
  assign con_tx_data_o = eff_wbyte_c;
  assign con_rx_pop_o  = rbr_rd_c && !loopback_c && !con_rx_empty_i;
  assign con_rx_clr_o  = fcr_wr_c && eff_wbyte_c[1];
  assign con_tx_clr_o  = fcr_wr_c && eff_wbyte_c[2];

  logic [7:0] rbyte_c;
  always_comb begin : comb_16550_rd
    case (reg_idx_c)
      3'd0:    rbyte_c = dlab_c ? dll_q : (eff_rx_empty_c ? 8'd0 : eff_rx_data_c);
      3'd1:    rbyte_c = dlab_c ? dlm_q : {4'd0, ier_q};
      3'd2:    rbyte_c = iir_val_c;
      3'd3:    rbyte_c = lcr_q;
      3'd4:    rbyte_c = {3'd0, mcr_q};
      3'd5:    rbyte_c = lsr_val_c;
      3'd6:    rbyte_c = msr_val_c;
      default: rbyte_c = scr_q;
    endcase
  end

  wire lb_push_c = thr_wr_c && loopback_c && !lb_full_c;
  wire lb_pop_c  = rbr_rd_c && loopback_c && !lb_empty_c;

  always_ff @(posedge clk_i) begin : ff_ns16550
    if (rst_i) begin
      dll_q           <= 8'h01;
      dlm_q           <= 8'h00;
      ier_q           <= 4'h0;
      fcr_en_q        <= 1'b1;
      lcr_q           <= 8'h03; // 8N1
      mcr_q           <= 5'h00;
      scr_q           <= 8'h00;
      thre_ip_q       <= 1'b0;
      prev_tx_empty_q <= 1'b1;
      lb_push_d1_q    <= 1'b0;
      lb_wr_q         <= 4'd0;
      lb_rd_q         <= 4'd0;
      lb_cnt_q        <= 5'd0;
      wb_ack_q        <= 1'b0;
      wb_dat_q        <= 64'd0;
    end else begin
      prev_tx_empty_q <= eff_tx_empty_c;
      lb_push_d1_q    <= lb_push_c;

      // NS16550A THRE interrupt pending latch:
      //   - Sets when TX becomes empty, when MCR[4] loopback completes a push,
      //     or when software enables IER[1] while TX is empty
      //   - Clears on THR write or when IIR reports THRE (and RX IRQ is not higher prio)
      if (thr_wr_c) begin
        thre_ip_q <= 1'b0;
      end else if (ier_wr_c && eff_wbyte_c[1] && !ier_q[1] && eff_tx_empty_c) begin
        thre_ip_q <= 1'b1;
      end else if ((eff_tx_empty_c && !prev_tx_empty_q) || (loopback_c && lb_push_d1_q && !lb_full_c)) begin
        thre_ip_q <= 1'b1;
      end else if (iir_rd_c && !irq_rx_c && irq_tx_c) begin
        thre_ip_q <= 1'b0;
      end

      // Loopback FIFO
      if (fcr_wr_c && eff_wbyte_c[1]) begin
        lb_wr_q  <= 4'd0;
        lb_rd_q  <= 4'd0;
        lb_cnt_q <= 5'd0;
      end else begin
        if (lb_push_c) begin
          lb_fifo_q[lb_wr_q] <= eff_wbyte_c;
          lb_wr_q            <= lb_wr_q + 4'd1;
        end
        if (lb_pop_c) lb_rd_q <= lb_rd_q + 4'd1;
        case ({lb_push_c, lb_pop_c})
          2'b10:   lb_cnt_q <= lb_cnt_q + 5'd1;
          2'b01:   lb_cnt_q <= lb_cnt_q - 5'd1;
          default: lb_cnt_q <= lb_cnt_q;
        endcase
      end

      // Wishbone handshake & CSR writes
      wb_ack_q <= 1'b0;
      if (wb_cyc_i && req_fire_c) begin
        wb_ack_q <= 1'b1;
        wb_dat_q <= wb_we_i ? 64'd0 : {24'd0, rbyte_c, 24'd0, rbyte_c};

        if (wb_we_i && eff_wsel0_c) begin
          case (reg_idx_c)
            3'd0: if (dlab_c) dll_q <= eff_wbyte_c;
            3'd1: begin
              if (dlab_c) dlm_q <= eff_wbyte_c;
              else        ier_q <= eff_wbyte_c[3:0];
            end
            3'd2: fcr_en_q <= eff_wbyte_c[0];
            3'd3: lcr_q    <= eff_wbyte_c;
            3'd4: mcr_q    <= eff_wbyte_c[4:0];
            3'd7: scr_q    <= eff_wbyte_c;
            default: ;
          endcase
        end
      end
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  wire _unused_16550 = &{1'b0, wb_adr_i[11:5], wb_adr_i[1:0], wb_dat_i[63:40],
                         wb_dat_i[31:8], wb_sel_i[7:5], wb_sel_i[3:1]};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : w15_ns16550_wb

`default_nettype wire
`endif // W15_NS16550_WB_SV_
