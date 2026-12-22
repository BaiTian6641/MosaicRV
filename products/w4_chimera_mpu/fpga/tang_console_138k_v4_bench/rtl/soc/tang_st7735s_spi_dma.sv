// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_st7735s_spi_dma.sv -- ST7735S Color SPI LCD Controller + Wishbone B4
// Master DDR3 Framebuffer DMA Streamer for Sipeed Tang Console 138K.
//
// Verified Tang Console 138K PMOD0 Pinout:
//   * lcd_sck_o   = C22 (PMOD0_IO6, SPI SCLK, up to clk/2 = 25 MHz)
//   * lcd_rst_no  = B22 (PMOD0_IO7, Active-Low Panel Reset)
//   * lcd_dc_o    = F18 (PMOD0_IO4, 0=Command, 1=Data)
//   * lcd_sda_o   = G21 (PMOD0_IO2, SPI MOSI)
//   * lcd_cs_no   = V18 (PMOD0_IO0, Active-Low Chip Select)
//
// Architecture:
//   * Slave MMIO (`0x1001_0000`, 8-byte aligned):
//       +0x00 LCD_CTRL     (RW): [0]=rst_n (1=running, 0=panel reset),
//                                [1]=cs_n_manual (1=deasserted, 0=asserted during manual TX),
//                                [2]=dc_manual (0=CMD, 1=DATA),
//                                [15:8]=sck_half_div (min 1 -> 25 MHz @ 50 MHz sys_clk)
//       +0x08 LCD_TXBYTE   (W) : [7:0]=byte to send manually, [8]=dc_override, [9]=use_dc_override
//                          (R) : [0]=spi_busy, [1]=dma_busy
//       +0x10 DMA_BASE     (RW): 64-bit DDR3 framebuffer base address (e.g. 0x4000_0000 or 0x4001_0000)
//       +0x18 DMA_LEN      (RW): [23:0]=transfer length in bytes (multiple of 8, e.g. 128*160*2=40960)
//       +0x20 DMA_GO       (W) : [0]=1 starts hardware DMA framebuffer stream (asserts CS=0, DC=1,
//                                reads 64-bit words from DDR3, byte-swaps each RGB565 pixel to
//                                big-endian ST7735S wire order, streams continuously at SCK rate)
//                                [1]=swap_rgb565_bytes (default 1: LE mem -> BE SPI wire)
//                          (R) : [0]=dma_busy, [1]=spi_busy, [31:16]=dma_frames_done,
//                                [63:32]=dma_bytes_sent_total
//
//   * Master Wishbone B4 Read Port (`dma_wb_*`):
//       Double-buffered 64-bit prefetch overlaps the next DDR3 read with
//       shifting the current 4 RGB565 pixels (64 SPI bits), achieving 100%
//       gap-free 25 MHz SPI wire throughput (~13.1 ms/frame = 76 FPS ceiling!).
//
// Zero latches, zero $div/$mod, Verilator -Wall and Yosys GW5A clean.
// ============================================================================

`ifndef TANG_ST7735S_SPI_DMA_SV_
`define TANG_ST7735S_SPI_DMA_SV_

`default_nettype none

module tang_st7735s_spi_dma #(
    parameter int unsigned DEFAULT_HALF_DIV = 1 // 1 -> SCK = clk/2 = 25 MHz @ 50 MHz
) (
    input  logic        clk_i,
    input  logic        rst_i,

    // 64-bit Wishbone B4 Slave (Control MMIO @ 0x1001_0000)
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

    // 64-bit AXI4 Read-Only Master (DMA from DDR3 FB0/FB1)
    output logic        dma_arvalid_o,
    input  logic        dma_arready_i,
    output logic [63:0] dma_araddr_o,
    input  logic        dma_rvalid_i,
    output logic        dma_rready_o,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [1:0]  dma_rresp_i,
    input  logic        dma_rlast_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [63:0] dma_rdata_i,

    // Physical ST7735S PMOD0 Pins
    output logic        lcd_sck_o,
    output logic        lcd_rst_no,
    output logic        lcd_dc_o,
    output logic        lcd_sda_o,
    output logic        lcd_cs_no,
    output logic        dma_done_irq_o
);

  // Control registers
  logic        lcd_rst_n_q;
  logic        cs_n_man_q;
  logic        dc_man_q;
  logic [7:0]  half_div_q;
  logic [63:0] dma_base_q;
  logic [23:0] dma_len_q;
  logic        dma_swap16_q;

  // SPI byte shifter
  logic        spi_busy_q;
  logic        sck_q;
  logic [7:0]  div_cnt_q;
  logic [2:0]  bit_rem_q;
  logic [7:0]  shift_q;
  logic        dc_active_q;
  logic        cs_n_active_q;

  // DMA engine with 1-word (64b = 8B) lookahead prefetch buffer
  logic        dma_active_q;
  logic [63:0] dma_rd_adr_q;
  logic [23:0] dma_rd_rem_q;    // bytes remaining to request from DDR3
  logic [23:0] dma_tx_rem_q;    // bytes remaining to push to SPI
  logic        dma_req_inflight_q;
  logic        dma_req_stb_q;

  logic        buf_valid_q;     // currently shifting 64b word
  logic [63:0] buf_data_q;
  logic [2:0]  buf_byte_idx_q;  // 0..7

  logic        pref_valid_q;    // prefetched next 64b word
  logic [63:0] pref_data_q;

  logic [15:0] dma_frames_done_q;
  logic [31:0] dma_bytes_sent_q;
  logic        dma_done_irq_q;

  logic        wb_ack_q;
  logic [63:0] wb_dat_q;

  logic        wb_req_c;
  logic [2:0]  reg_sel_c;

  assign wb_req_c   = wb_cyc_i && wb_stb_i;
  assign reg_sel_c  = wb_adr_i[5:3];
  assign wb_stall_o = 1'b0;
  assign wb_ack_o   = wb_ack_q;
  assign wb_err_o   = 1'b0;
  assign wb_dat_o   = wb_dat_q;

  // Master DMA AXI4 Read signals
  assign dma_arvalid_o = dma_active_q && dma_req_stb_q;
  assign dma_araddr_o  = dma_rd_adr_q;
  assign dma_rready_o  = dma_active_q && !dma_req_stb_q && dma_req_inflight_q;

  // Physical pins
  assign lcd_sck_o  = sck_q;
  assign lcd_rst_no = lcd_rst_n_q;
  assign lcd_dc_o   = dma_active_q ? 1'b1 : dc_active_q;
  assign lcd_sda_o      = shift_q[7];
  assign lcd_cs_no      = dma_active_q ? 1'b0 : cs_n_active_q;
  assign dma_done_irq_o = dma_done_irq_q;

  // Helper: select byte from 64-bit little-endian RGB565 word with optional 16-bit byte swap
  function automatic logic [7:0] pick_dma_byte(
      input logic [63:0] word64,
      input logic [2:0]  bidx,
      input logic        swap16
  );
    logic [2:0] eff_idx;
    eff_idx = swap16 ? {bidx[2:1], ~bidx[0]} : bidx;
    pick_dma_byte = word64[eff_idx*8 +: 8];
  endfunction

  logic [7:0] div_reload_c;
  assign div_reload_c = (half_div_q <= 8'd1) ? 8'd0 : (half_div_q - 8'd1);

  // Detect SPI byte completion pulse on falling edge of final bit & simultaneous DMA push/pop
  logic spi_finishing_c;
  logic dma_push_c;
  logic buf_pop_c;
  assign spi_finishing_c = spi_busy_q && (div_cnt_q == 8'd0) && sck_q && (bit_rem_q == 3'd0);
  assign dma_push_c      = dma_active_q && !dma_req_stb_q && dma_req_inflight_q && dma_rvalid_i;
  assign buf_pop_c       = dma_active_q && (!spi_busy_q || spi_finishing_c) &&
                           (dma_tx_rem_q != 24'd0) && buf_valid_q && (buf_byte_idx_q == 3'd7);

`ifdef GOWIN_FPGA_FIT
  // GW5AST-138B FPGA-Fit: reset-free 64b DMA/MMIO data FFs (-256 FFs off soc_rst_q!)
  wire dma_start_fit_c = wb_req_c && wb_we_i && (reg_sel_c == 3'd4) &&
                         wb_dat_i[0] && !dma_active_q && !spi_busy_q && (dma_len_q != 24'd0);
  always_ff @(posedge clk_i) begin : ff_st7735s_data_fit
    if (dma_start_fit_c) begin
      dma_rd_adr_q <= dma_base_q;
    end else if (dma_push_c) begin
      dma_rd_adr_q <= dma_rd_adr_q + 64'd8;
    end
    if (dma_push_c && (!buf_valid_q || (buf_pop_c && !pref_valid_q))) begin
      buf_data_q <= dma_rdata_i;
    end else if (buf_pop_c && pref_valid_q) begin
      buf_data_q <= pref_data_q;
    end
    if (dma_push_c && !(!buf_valid_q || (buf_pop_c && !pref_valid_q))) begin
      pref_data_q <= dma_rdata_i;
    end
    if (wb_req_c) begin
      if (wb_we_i) begin
        wb_dat_q <= 64'd0;
      end else begin
        unique case (reg_sel_c)
          3'd0: wb_dat_q <= {48'd0, half_div_q, 5'd0, dc_man_q, cs_n_man_q, lcd_rst_n_q};
          3'd1: wb_dat_q <= {62'd0, dma_active_q, spi_busy_q};
          3'd2: wb_dat_q <= dma_base_q;
          3'd3: wb_dat_q <= {40'd0, dma_len_q};
          3'd4: wb_dat_q <= {dma_bytes_sent_q, dma_frames_done_q, 14'd0, spi_busy_q, dma_active_q};
          default: wb_dat_q <= 64'd0;
        endcase
      end
    end
  end
`endif

  always_ff @(posedge clk_i) begin : ff_st7735s
    if (rst_i) begin
      lcd_rst_n_q        <= 1'b1;
      cs_n_man_q         <= 1'b1;
      dc_man_q           <= 1'b0;
      half_div_q         <= 8'(DEFAULT_HALF_DIV);
      dma_base_q         <= 64'h0000_0000_4000_0000;
      dma_len_q          <= 24'd40960; // 128 * 160 * 2
      dma_swap16_q       <= 1'b1;

      spi_busy_q         <= 1'b0;
      sck_q              <= 1'b0;
      div_cnt_q          <= 8'd0;
      bit_rem_q          <= 3'd0;
      shift_q            <= 8'd0;
      dc_active_q        <= 1'b0;
      cs_n_active_q      <= 1'b1;

      dma_active_q       <= 1'b0;
`ifndef GOWIN_FPGA_FIT
      dma_rd_adr_q       <= 64'd0;
`endif
      dma_rd_rem_q       <= 24'd0;
      dma_tx_rem_q       <= 24'd0;
      dma_req_inflight_q <= 1'b0;
      dma_req_stb_q      <= 1'b0;

      buf_valid_q        <= 1'b0;
`ifndef GOWIN_FPGA_FIT
      buf_data_q         <= 64'd0;
`endif
      buf_byte_idx_q     <= 3'd0;
      pref_valid_q       <= 1'b0;
`ifndef GOWIN_FPGA_FIT
      pref_data_q        <= 64'd0;
`endif

      dma_frames_done_q  <= 16'd0;
      dma_bytes_sent_q   <= 32'd0;
      dma_done_irq_q     <= 1'b0;

      wb_ack_q           <= 1'b0;
`ifndef GOWIN_FPGA_FIT
      wb_dat_q           <= 64'd0;
`endif
    end else begin
      wb_ack_q       <= wb_req_c;
      dma_done_irq_q <= 1'b0;

      // ------------------------------------------------ SPI Shift Engine
      if (spi_busy_q) begin
        if (div_cnt_q != 8'd0) begin
          div_cnt_q <= div_cnt_q - 8'd1;
        end else begin
          div_cnt_q <= div_reload_c;
          if (!sck_q) begin
            sck_q <= 1'b1;
          end else begin
            sck_q <= 1'b0;
            if (bit_rem_q == 3'd0) begin
              spi_busy_q <= 1'b0;
            end else begin
              bit_rem_q <= bit_rem_q - 3'd1;
              shift_q   <= {shift_q[6:0], 1'b0};
            end
          end
        end
      end else if (!dma_active_q) begin
        cs_n_active_q <= cs_n_man_q;
        dc_active_q   <= dc_man_q;
      end

      // ------------------------------------------------ DMA Prefetch & Feeder
      if (dma_active_q) begin
        // 1. AXI4 Master read state
        if (dma_req_stb_q) begin
          if (dma_arready_i) begin
            dma_req_stb_q      <= 1'b0;
            dma_req_inflight_q <= 1'b1;
          end
        end else if (dma_req_inflight_q) begin
          if (dma_rvalid_i) begin
            dma_req_inflight_q <= 1'b0;
`ifndef GOWIN_FPGA_FIT
            dma_rd_adr_q       <= dma_rd_adr_q + 64'd8;
`endif
            dma_rd_rem_q       <= (dma_rd_rem_q >= 24'd8) ? (dma_rd_rem_q - 24'd8) : 24'd0;
            if (!buf_valid_q || (buf_pop_c && !pref_valid_q)) begin
              buf_valid_q    <= 1'b1;
`ifndef GOWIN_FPGA_FIT
              buf_data_q     <= dma_rdata_i;
`endif
              buf_byte_idx_q <= 3'd0;
            end else begin
              pref_valid_q <= 1'b1;
`ifndef GOWIN_FPGA_FIT
              pref_data_q  <= dma_rdata_i;
`endif
            end
          end
        end else if ((dma_rd_rem_q != 24'd0) && (!buf_valid_q || !pref_valid_q)) begin
          dma_req_stb_q <= 1'b1;
        end

        // 2. Feed SPI shifter seamlessly (zero-gap back-to-back bytes!)
        if ((!spi_busy_q || spi_finishing_c) && (dma_tx_rem_q != 24'd0) && buf_valid_q) begin
          shift_q          <= pick_dma_byte(buf_data_q, buf_byte_idx_q, dma_swap16_q);
          bit_rem_q        <= 3'd7;
          sck_q            <= 1'b0;
          div_cnt_q        <= div_reload_c;
          spi_busy_q       <= 1'b1;
          dma_tx_rem_q     <= dma_tx_rem_q - 24'd1;
          dma_bytes_sent_q <= dma_bytes_sent_q + 32'd1;

          if (buf_byte_idx_q == 3'd7) begin
            buf_byte_idx_q <= 3'd0;
            if (pref_valid_q) begin
              buf_valid_q  <= 1'b1;
`ifndef GOWIN_FPGA_FIT
              buf_data_q   <= pref_data_q;
`endif
              if (!dma_push_c) pref_valid_q <= 1'b0;
            end else if (!dma_push_c) begin
              buf_valid_q <= 1'b0;
            end
          end else begin
            buf_byte_idx_q <= buf_byte_idx_q + 3'd1;
          end
        end else if ((dma_tx_rem_q == 24'd0) && !spi_busy_q && !dma_req_stb_q && !dma_req_inflight_q) begin
          dma_active_q      <= 1'b0;
          buf_valid_q       <= 1'b0;
          pref_valid_q      <= 1'b0;
          dma_frames_done_q <= dma_frames_done_q + 16'd1;
          dma_done_irq_q    <= 1'b1;
        end
      end

      // ------------------------------------------------ Slave MMIO Registers
      if (wb_req_c) begin
        if (wb_we_i) begin
`ifndef GOWIN_FPGA_FIT
          wb_dat_q <= 64'd0;
`endif
          unique case (reg_sel_c)
            3'd0: begin
              if (wb_sel_i[0]) begin
                lcd_rst_n_q <= wb_dat_i[0];
                cs_n_man_q  <= wb_dat_i[1];
                dc_man_q    <= wb_dat_i[2];
                if (!dma_active_q && !spi_busy_q) begin
                  cs_n_active_q <= wb_dat_i[1];
                  dc_active_q   <= wb_dat_i[2];
                end
              end
              if (wb_sel_i[1]) begin
                half_div_q <= (wb_dat_i[15:8] == 8'd0) ? 8'd1 : wb_dat_i[15:8];
              end
            end
            3'd1: begin
              if (!dma_active_q && !spi_busy_q) begin
                shift_q       <= wb_dat_i[7:0];
                dc_active_q   <= wb_dat_i[9] ? wb_dat_i[8] : dc_man_q;
                cs_n_active_q <= 1'b0;
                bit_rem_q     <= 3'd7;
                sck_q         <= 1'b0;
                div_cnt_q     <= div_reload_c;
                spi_busy_q    <= 1'b1;
              end
            end
            3'd2: dma_base_q <= {wb_dat_i[63:3], 3'b000};
            3'd3: dma_len_q  <= wb_dat_i[23:0];
            3'd4: begin
              dma_swap16_q <= wb_dat_i[1];
              if (wb_dat_i[0] && !dma_active_q && !spi_busy_q && (dma_len_q != 24'd0)) begin
                dma_active_q       <= 1'b1;
`ifndef GOWIN_FPGA_FIT
                dma_rd_adr_q       <= dma_base_q;
`endif
                dma_rd_rem_q       <= dma_len_q;
                dma_tx_rem_q       <= dma_len_q;
                dma_req_stb_q      <= 1'b1;
                dma_req_inflight_q <= 1'b0;
                buf_valid_q        <= 1'b0;
                pref_valid_q       <= 1'b0;
                buf_byte_idx_q     <= 3'd0;
              end
            end
            default: ;
          endcase
`ifndef GOWIN_FPGA_FIT
        end else begin
          unique case (reg_sel_c)
            3'd0: wb_dat_q <= {48'd0, half_div_q, 5'd0, dc_man_q, cs_n_man_q, lcd_rst_n_q};
            3'd1: wb_dat_q <= {62'd0, dma_active_q, spi_busy_q};
            3'd2: wb_dat_q <= dma_base_q;
            3'd3: wb_dat_q <= {40'd0, dma_len_q};
            3'd4: wb_dat_q <= {dma_bytes_sent_q, dma_frames_done_q, 14'd0, spi_busy_q, dma_active_q};
            default: wb_dat_q <= 64'd0;
          endcase
`endif
        end
      end
    end
  end

endmodule : tang_st7735s_spi_dma

`default_nettype wire
`endif // TANG_ST7735S_SPI_DMA_SV_
