// ============================================================================
// mosaic_uart16550.sv -- Industry-Standard 16550A UART with 16-Byte TX/RX FIFOs
// and Clean Host-Byte Stream Bridge (Verilator Console & FPGA OCL/Bridge Ready)
//
// Register Map (offset = reg_idx << REG_SHIFT, default REG_SHIFT=2 -> 4B stride):
//   reg 0 (DLAB=0) : RBR (RO, pops RX FIFO) / THR (WO, pushes TX FIFO)
//   reg 0 (DLAB=1) : DLL (RW, Baud Divisor Latch LSB)
//   reg 1 (DLAB=0) : IER (RW, [3:0]: EDSSI, ELSI, ETBEI, ERBFI)
//   reg 1 (DLAB=1) : DLM (RW, Baud Divisor Latch MSB)
//   reg 2          : IIR (RO, prioritized IRQ ID + FIFO enable status [7:6])
//                    FCR (WO, FIFO enable, RX/TX reset, RX trigger 1/4/8/14)
//   reg 3          : LCR (RW, [7]=DLAB, [6:0]=frame format, reset 8N1=0x03)
//   reg 4          : MCR (RW, [4]=LOOP internal loopback, [3:0]=modem ctrl)
//   reg 5          : LSR (RO, [6]=TEMT, [5]=THRE, [1]=OE, [0]=DR)
//   reg 6          : MSR (RO, modem status & delta flags)
//   reg 7          : SCR (RW, scratchpad byte)
//
// Zero latches, Verilator -Wall & slang-tidy clean.
// ============================================================================

`ifndef MOSAIC_UART16550_SV_
`define MOSAIC_UART16550_SV_

`default_nettype none

module mosaic_uart16550 #(
    parameter int unsigned FIFO_DEPTH = 16,
    parameter int unsigned REG_SHIFT  = 2,
    localparam int unsigned PTR_W     = (FIFO_DEPTH > 1) ? $clog2(FIFO_DEPTH) : 1,
    localparam int unsigned CNT_W     = $clog2(FIFO_DEPTH + 1)
) (
    input  logic             clk_i,
    input  logic             rst_ni,

    // 32-bit MMIO slave port
    input  logic             mmio_req_valid_i,
    output logic             mmio_req_ready_o,
    input  logic             mmio_req_we_i,
    input  logic [7:0]       mmio_req_addr_i,
    input  logic [31:0]      mmio_req_wdata_i,

    output logic             mmio_rsp_valid_o,
    input  logic             mmio_rsp_ready_i,
    output logic [31:0]      mmio_rsp_rdata_o,
    output logic             mmio_rsp_err_o,

    // Clean host-byte stream interface (TX: device->host, RX: host->device)
    output logic             tx_valid_o,
    input  logic             tx_ready_i,
    output logic [7:0]       tx_data_o,

    input  logic             rx_valid_i,
    output logic             rx_ready_o,
    input  logic [7:0]       rx_data_i,

    // Interrupt & FIFO observability
    output logic             irq_o,
    output logic [CNT_W-1:0] tx_fifo_level_o,
    output logic [CNT_W-1:0] rx_fifo_level_o
);

  // 16550A registers are 8-bit wide; upper 24 bits of 32-bit MMIO writes are ignored
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_wdata_hi;
  assign unused_wdata_hi = |mmio_req_wdata_i[31:8];
  /* verilator lint_on UNUSEDSIGNAL */

  // ------------------------------------------------ Registers & FIFOs
  logic [7:0]       tx_mem_q [0:FIFO_DEPTH-1];
  logic [PTR_W-1:0] tx_head_q;
  logic [PTR_W-1:0] tx_tail_q;
  logic [CNT_W-1:0] tx_cnt_q;

  logic [7:0]       rx_mem_q [0:FIFO_DEPTH-1];
  logic [PTR_W-1:0] rx_head_q;
  logic [PTR_W-1:0] rx_tail_q;
  logic [CNT_W-1:0] rx_cnt_q;

  logic [3:0]       ier_q;
  logic             fifo_en_q;
  logic [1:0]       rx_trig_sel_q;
  logic [7:0]       lcr_q;
  logic [4:0]       mcr_q;
  logic [7:0]       dll_q;
  logic [7:0]       dlm_q;
  logic [7:0]       scr_q;

  logic             lsr_oe_q;
  logic             thre_ip_q;
  logic [3:0]       msr_prev_q;
  logic [3:0]       msr_delta_q;
  logic [7:0]       rx_idle_cnt_q;

  // MMIO response staging
  logic             rsp_valid_q;
  logic [31:0]      rsp_rdata_q;
  logic             rsp_err_q;

  assign mmio_req_ready_o = !rsp_valid_q || mmio_rsp_ready_i;
  assign mmio_rsp_valid_o = rsp_valid_q;
  assign mmio_rsp_rdata_o = rsp_rdata_q;
  assign mmio_rsp_err_o   = rsp_err_q;

  logic req_fire_c;
  assign req_fire_c = mmio_req_valid_i && mmio_req_ready_o;

  // Address decode
  logic [2:0] reg_idx_c;
  logic       addr_err_c;
  logic       dlab_c;
  logic       loop_en_c;

  assign reg_idx_c = mmio_req_addr_i[REG_SHIFT +: 3];
  assign dlab_c    = lcr_q[7];
  assign loop_en_c = mcr_q[4];

  always_comb begin : comb_addr_err
    logic [7:0] mask_lo;
    logic [7:0] mask_hi;
    mask_lo    = (8'd1 << REG_SHIFT) - 8'd1;
    mask_hi    = ~(8'h07 << REG_SHIFT) & ~mask_lo;
    addr_err_c = (|(mmio_req_addr_i & mask_lo)) || (|(mmio_req_addr_i & mask_hi));
  end

  // Effective FIFO capacity (1 byte when FCR[0]==0, FIFO_DEPTH when FCR[0]==1)
  logic [CNT_W-1:0] eff_cap_c;
  logic [CNT_W-1:0] rx_trig_lvl_c;

  always_comb begin : comb_fifo_cfg
    eff_cap_c = fifo_en_q ? CNT_W'(FIFO_DEPTH) : CNT_W'(1);
    if (!fifo_en_q) begin
      rx_trig_lvl_c = CNT_W'(1);
    end else begin
      case (rx_trig_sel_q)
        2'b00:   rx_trig_lvl_c = CNT_W'(1);
        2'b01:   rx_trig_lvl_c = (FIFO_DEPTH >= 4)  ? CNT_W'(4)  : CNT_W'(FIFO_DEPTH);
        2'b10:   rx_trig_lvl_c = (FIFO_DEPTH >= 8)  ? CNT_W'(8)  : CNT_W'(FIFO_DEPTH);
        default: rx_trig_lvl_c = (FIFO_DEPTH >= 14) ? CNT_W'(14) : CNT_W'(FIFO_DEPTH);
      endcase
    end
  end

  // Modem status inputs (loopback maps MCR[1,0,2,3] -> CTS,DSR,RI,DCD)
  logic [3:0] msr_live_c;
  assign msr_live_c = loop_en_c ? {mcr_q[3], mcr_q[2], mcr_q[0], mcr_q[1]} : 4'b1011;

  // Interrupt prioritization (16550A spec)
  logic       irq_rls_c;
  logic       irq_rda_c;
  logic       irq_cto_c;
  logic       irq_thre_c;
  logic       irq_ms_c;
  logic [3:0] iir_id_c;
  logic [7:0] iir_val_c;
  logic [7:0] lsr_val_c;
  logic [7:0] msr_val_c;

  assign irq_rls_c  = ier_q[2] && lsr_oe_q;
  assign irq_rda_c  = ier_q[0] && (rx_cnt_q >= rx_trig_lvl_c);
  assign irq_cto_c  = ier_q[0] && fifo_en_q && (rx_cnt_q > '0) && (rx_idle_cnt_q >= 8'd32);
  assign irq_thre_c = ier_q[1] && thre_ip_q && (tx_cnt_q == '0);
  assign irq_ms_c   = ier_q[3] && (|msr_delta_q);

  always_comb begin : comb_iir_lsr
    if (irq_rls_c) begin
      iir_id_c = 4'b0110;
    end else if (irq_rda_c) begin
      iir_id_c = 4'b0100;
    end else if (irq_cto_c) begin
      iir_id_c = 4'b1100;
    end else if (irq_thre_c) begin
      iir_id_c = 4'b0010;
    end else if (irq_ms_c) begin
      iir_id_c = 4'b0000;
    end else begin
      iir_id_c = 4'b0001;
    end

    iir_val_c = {fifo_en_q, fifo_en_q, 2'b00, iir_id_c};
    lsr_val_c = {1'b0, (tx_cnt_q == '0), (tx_cnt_q == '0), 3'b000, lsr_oe_q, (rx_cnt_q != '0)};
    msr_val_c = {msr_live_c, msr_delta_q};
  end

  assign irq_o           = !iir_val_c[0];
  assign tx_fifo_level_o = tx_cnt_q;
  assign rx_fifo_level_o = rx_cnt_q;

  // Host stream connections
  assign tx_valid_o = !loop_en_c && (tx_cnt_q != '0);
  assign tx_data_o  = tx_mem_q[tx_head_q];
  assign rx_ready_o = !loop_en_c && (rx_cnt_q < eff_cap_c);

  // MMIO read mux
  logic [7:0] mmio_rd_byte_c;
  always_comb begin : comb_mmio_rd
    mmio_rd_byte_c = 8'h00;
    case (reg_idx_c)
      3'd0: mmio_rd_byte_c = dlab_c ? dll_q : ((rx_cnt_q != '0) ? rx_mem_q[rx_head_q] : 8'h00);
      3'd1: mmio_rd_byte_c = dlab_c ? dlm_q : {4'd0, ier_q};
      3'd2: mmio_rd_byte_c = iir_val_c;
      3'd3: mmio_rd_byte_c = lcr_q;
      3'd4: mmio_rd_byte_c = {3'd0, mcr_q};
      3'd5: mmio_rd_byte_c = lsr_val_c;
      3'd6: mmio_rd_byte_c = msr_val_c;
      3'd7: mmio_rd_byte_c = scr_q;
      default: mmio_rd_byte_c = 8'h00;
    endcase
  end

  // Combinational FIFO push/pop control
  logic       mmio_rd_fire_c;
  logic       mmio_wr_fire_c;
  logic       fcr_wr_c;
  logic       tx_flush_c;
  logic       rx_flush_c;
  logic       tx_push_c;
  logic       tx_pop_c;
  logic       rx_push_c;
  logic       rx_pop_c;
  logic [7:0] rx_push_byte_c;
  logic       rx_overrun_c;
  logic       loop_xfer_c;

  assign mmio_rd_fire_c = req_fire_c && !mmio_req_we_i && !addr_err_c;
  assign mmio_wr_fire_c = req_fire_c &&  mmio_req_we_i && !addr_err_c;
  assign fcr_wr_c       = mmio_wr_fire_c && (reg_idx_c == 3'd2);
  assign tx_flush_c     = fcr_wr_c && (mmio_req_wdata_i[2] || (mmio_req_wdata_i[0] != fifo_en_q));
  assign rx_flush_c     = fcr_wr_c && (mmio_req_wdata_i[1] || (mmio_req_wdata_i[0] != fifo_en_q));

  assign loop_xfer_c = loop_en_c && (tx_cnt_q != '0);
  assign tx_pop_c    = !tx_flush_c && (loop_xfer_c || (tx_valid_o && tx_ready_i));
  assign tx_push_c   = !tx_flush_c && mmio_wr_fire_c && (reg_idx_c == 3'd0) && !dlab_c &&
                       ((tx_cnt_q < eff_cap_c) || tx_pop_c);

  assign rx_pop_c       = !rx_flush_c && mmio_rd_fire_c && (reg_idx_c == 3'd0) && !dlab_c &&
                          (rx_cnt_q != '0);
  assign rx_push_byte_c = loop_en_c ? tx_mem_q[tx_head_q] : rx_data_i;

  always_comb begin : comb_rx_push
    logic src_valid;
    logic has_room;
    src_valid    = loop_en_c ? loop_xfer_c : rx_valid_i;
    has_room     = (rx_cnt_q < eff_cap_c) || rx_pop_c;
    rx_push_c    = !rx_flush_c && src_valid && has_room;
    rx_overrun_c = !rx_flush_c && src_valid && !has_room;
  end

  // Next pointer wrap helpers (FIFO_DEPTH is power of 2 = 16)
  logic [PTR_W-1:0] tx_head_nxt_c;
  logic [PTR_W-1:0] tx_tail_nxt_c;
  logic [PTR_W-1:0] rx_head_nxt_c;
  logic [PTR_W-1:0] rx_tail_nxt_c;

  assign tx_head_nxt_c = (int'(tx_head_q) == FIFO_DEPTH - 1) ? '0 : (tx_head_q + PTR_W'(1));
  assign tx_tail_nxt_c = (int'(tx_tail_q) == FIFO_DEPTH - 1) ? '0 : (tx_tail_q + PTR_W'(1));
  assign rx_head_nxt_c = (int'(rx_head_q) == FIFO_DEPTH - 1) ? '0 : (rx_head_q + PTR_W'(1));
  assign rx_tail_nxt_c = (int'(rx_tail_q) == FIFO_DEPTH - 1) ? '0 : (rx_tail_q + PTR_W'(1));

  // ------------------------------------------------ Sequential Logic
  always_ff @(posedge clk_i or negedge rst_ni) begin : ff_uart_state
    if (!rst_ni) begin
      tx_head_q     <= '0;
      tx_tail_q     <= '0;
      tx_cnt_q      <= '0;
      rx_head_q     <= '0;
      rx_tail_q     <= '0;
      rx_cnt_q      <= '0;
      ier_q         <= 4'h0;
      fifo_en_q     <= 1'b0;
      rx_trig_sel_q <= 2'b00;
      lcr_q         <= 8'h03;  // 8N1
      mcr_q         <= 5'h00;
      dll_q         <= 8'h01;
      dlm_q         <= 8'h00;
      scr_q         <= 8'h00;
      lsr_oe_q      <= 1'b0;
      thre_ip_q     <= 1'b1;   // TX starts empty
      msr_prev_q    <= 4'b1011;
      msr_delta_q   <= 4'b0000;
      rx_idle_cnt_q <= 8'd0;
      rsp_valid_q   <= 1'b0;
      rsp_rdata_q   <= 32'd0;
      rsp_err_q     <= 1'b0;
      for (int i = 0; i < FIFO_DEPTH; i = i + 1) begin
        tx_mem_q[i] <= 8'h00;
        rx_mem_q[i] <= 8'h00;
      end
    end else begin
      // MMIO response staging
      if (rsp_valid_q && mmio_rsp_ready_i && !req_fire_c) begin
        rsp_valid_q <= 1'b0;
      end
      if (req_fire_c) begin
        rsp_valid_q <= 1'b1;
        rsp_rdata_q <= mmio_req_we_i ? 32'd0 : {24'd0, mmio_rd_byte_c};
        rsp_err_q   <= addr_err_c;
      end

      // Modem status change tracking
      msr_prev_q <= msr_live_c;
      if (mmio_rd_fire_c && (reg_idx_c == 3'd6)) begin
        msr_delta_q <= 4'b0000;
      end else begin
        msr_delta_q <= msr_delta_q | (msr_live_c ^ msr_prev_q);
      end

      // TX FIFO
      if (tx_flush_c) begin
        tx_head_q <= '0;
        tx_tail_q <= '0;
        tx_cnt_q  <= '0;
        thre_ip_q <= 1'b1;
      end else begin
        if (tx_push_c) begin
          tx_mem_q[tx_tail_q] <= mmio_req_wdata_i[7:0];
          tx_tail_q           <= tx_tail_nxt_c;
          thre_ip_q           <= 1'b0;
        end
        if (tx_pop_c) begin
          tx_head_q <= tx_head_nxt_c;
          if (!tx_push_c && (tx_cnt_q == CNT_W'(1))) begin
            thre_ip_q <= 1'b1;
          end
        end
        if (tx_push_c && !tx_pop_c) begin
          tx_cnt_q <= tx_cnt_q + CNT_W'(1);
        end else if (!tx_push_c && tx_pop_c) begin
          tx_cnt_q <= tx_cnt_q - CNT_W'(1);
        end
      end

      // Reading IIR when THRE is reported clears thre_ip_q (16550A spec)
      if (mmio_rd_fire_c && (reg_idx_c == 3'd2) && (iir_id_c == 4'b0010)) begin
        thre_ip_q <= 1'b0;
      end

      // RX FIFO
      if (rx_flush_c) begin
        rx_head_q     <= '0;
        rx_tail_q     <= '0;
        rx_cnt_q      <= '0;
        lsr_oe_q      <= 1'b0;
        rx_idle_cnt_q <= 8'd0;
      end else begin
        if (rx_push_c) begin
          rx_mem_q[rx_tail_q] <= rx_push_byte_c;
          rx_tail_q           <= rx_tail_nxt_c;
        end
        if (rx_pop_c) begin
          rx_head_q <= rx_head_nxt_c;
        end
        if (rx_push_c && !rx_pop_c) begin
          rx_cnt_q <= rx_cnt_q + CNT_W'(1);
        end else if (!rx_push_c && rx_pop_c) begin
          rx_cnt_q <= rx_cnt_q - CNT_W'(1);
        end

        if (rx_overrun_c) begin
          lsr_oe_q <= 1'b1;
        end else if (mmio_rd_fire_c && (reg_idx_c == 3'd5)) begin
          lsr_oe_q <= 1'b0;
        end

        if (rx_push_c || rx_pop_c || (rx_cnt_q == '0)) begin
          rx_idle_cnt_q <= 8'd0;
        end else if (rx_idle_cnt_q < 8'hFF) begin
          rx_idle_cnt_q <= rx_idle_cnt_q + 8'd1;
        end
      end

      // MMIO register writes
      if (mmio_wr_fire_c) begin
        case (reg_idx_c)
          3'd0: begin
            if (dlab_c) dll_q <= mmio_req_wdata_i[7:0];
          end
          3'd1: begin
            if (dlab_c) begin
              dlm_q <= mmio_req_wdata_i[7:0];
            end else begin
              ier_q <= mmio_req_wdata_i[3:0];
              // Enabling ETBEI while TX is already empty arms THRE interrupt
              if (mmio_req_wdata_i[1] && !ier_q[1] && (tx_cnt_q == '0)) begin
                thre_ip_q <= 1'b1;
              end
            end
          end
          3'd2: begin
            fifo_en_q <= mmio_req_wdata_i[0];
            if (mmio_req_wdata_i[0]) begin
              rx_trig_sel_q <= mmio_req_wdata_i[7:6];
            end
          end
          3'd3: lcr_q <= mmio_req_wdata_i[7:0];
          3'd4: mcr_q <= mmio_req_wdata_i[4:0];
          3'd7: scr_q <= mmio_req_wdata_i[7:0];
          default: ;
        endcase
      end
    end
  end

endmodule : mosaic_uart16550

`default_nettype wire
`endif // MOSAIC_UART16550_SV_
