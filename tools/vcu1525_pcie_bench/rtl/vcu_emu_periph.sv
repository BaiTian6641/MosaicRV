// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// vcu_emu_periph.sv -- Virtual Peripherals over PCIe / JTAG-AXI for VCU1525:
//   1. Virtual UART Console (`0x1000_0000` DUT MMIO <-> `0x0001_0000` Host BAR):
//      - 1024-byte TX Capture FIFO + 1024-byte RX Injection FIFO (BRAM/LUTRAM).
//      - Fast-mode 0-wait virtual TX capture (never drops benchmark logs!)
//        PLUS simultaneous tee to physical VCU1525 FT4232HQ USB-UART (`BB20`).
//      - Single-byte (`VUART_TX_POP`) AND 4-byte batch (`VUART_TX_POP4`) host
//        pop registers for 4x faster JTAG/PCIe console readout!
//   2. Virtual GPIO / Buttons / LEDs (`0x1002_0000`) & WS2812 (`0x1003_0000`):
//      - 100% register-compatible with W1.5 `soc_regs.h` (`GPIO_LED_OUT`,
//        `GPIO_BTN_STATUS`, `GPIO_BTN_IRQ`, `GPIO_BOARD_ID`, `GPIO_SOFT_RST`,
//        `WS2812_LED0_GRB`, `WS2812_LED1_GRB`, `WS2812_CTRL`).
//      - Host writes virtual pushbuttons (`btn_a`, `btn_b`, `dip_sw[3:0]`) and
//        reads live DUT 8-bit LEDs, GPIO IRQ, and dual 24-bit WS2812 RGB state!
//   3. Virtual ST7735S 128x160 RGB565 LCD Framebuffer Capture (`0x0002_0000`..`0x0002_9FFF`):
//      - Snoops W1.5 `M2` (`tang_st7735s_spi_dma`) AXI4 framebuffer DMA reads
//        into a 40 KiB (5120 x 64b) dual-port BRAM so the host can read back a
//        complete bit-exact 128x160 RGB565 frame screenshot over PCIe/JTAG!
// ============================================================================

`ifndef VCU_EMU_PERIPH_SV_
`define VCU_EMU_PERIPH_SV_

`default_nettype none

module vcu_emu_periph
  import vcu_bench_pkg::*;
#(
    parameter int unsigned CLK_HZ    = 25_000_000,
    parameter int unsigned BAUD_RATE = 115_200
) (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        dut_rst_i,
    input  logic        uart_fast_mode_i,

    // ------------------------------------------------------------------------
    // Host Control BAR Register Access (`0x0001_0000 .. 0x0001_7FFF`)
    // ------------------------------------------------------------------------
    input  logic        reg_req_i,
    input  logic        reg_we_i,
    input  logic [7:0]  reg_addr_i,
    input  logic [31:0] reg_wdata_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [3:0]  reg_wstrb_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [31:0] reg_rdata_o,

    // ------------------------------------------------------------------------
    // Host Virtual LCD Framebuffer Read Port (`0x0002_0000 .. 0x0002_9FFF`, 1-cyc)
    // ------------------------------------------------------------------------
    input  logic        fb_rd_en_i,
    input  logic [13:0] fb_rd_word32_i, // 0..10239 (32-bit word index into 40 KiB FB)
    output logic [31:0] fb_rd_data_o,

    // ------------------------------------------------------------------------
    // DUT Wishbone MMIO Slaves (`0x1000_0000`, `0x1002_0000`, `0x1003_0000`)
    // ------------------------------------------------------------------------
    input  logic        con_wb_cyc_i,
    input  logic        con_wb_stb_i,
    input  logic        con_wb_we_i,
    input  logic [7:0]  con_wb_adr_i,
    input  logic [63:0] con_wb_dat_i,
    input  logic [7:0]  con_wb_sel_i,
    output logic        con_wb_ack_o,
    output logic        con_wb_err_o,
    output logic [63:0] con_wb_dat_o,

    input  logic        gpio_wb_cyc_i,
    input  logic        gpio_wb_stb_i,
    input  logic        gpio_wb_we_i,
    input  logic [7:0]  gpio_wb_adr_i,
    input  logic [63:0] gpio_wb_dat_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [7:0]  gpio_wb_sel_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic        gpio_wb_ack_o,
    output logic        gpio_wb_err_o,
    output logic [63:0] gpio_wb_dat_o,
    output logic        gpio_irq_o,
    output logic        gpio_soft_rst_o,

    input  logic        ws_wb_cyc_i,
    input  logic        ws_wb_stb_i,
    input  logic        ws_wb_we_i,
    input  logic [7:0]  ws_wb_adr_i,
    input  logic [63:0] ws_wb_dat_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [7:0]  ws_wb_sel_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic        ws_wb_ack_o,
    output logic        ws_wb_err_o,
    output logic [63:0] ws_wb_dat_o,

    // ------------------------------------------------------------------------
    // ST7735S LCD DMA Snoop Tap (captures `M2` framebuffer DMA stream!)
    // ------------------------------------------------------------------------
    input  logic        lcd_mmio_we_i,
    input  logic [7:0]  lcd_mmio_adr_i,
    input  logic [63:0] lcd_mmio_wdat_i,
    input  logic        lcd_dma_rfire_i,
    input  logic [63:0] lcd_dma_rdata_i,

    // ------------------------------------------------------------------------
    // Physical VCU1525 FT4232HQ USB-UART Pins & Status Indicators
    // ------------------------------------------------------------------------
    output logic        phy_uart_txd_o,
    input  logic        phy_uart_rxd_i,
    output logic        tx_avail_o,
    output logic [7:0]  led_mirror_o
);

  // ==========================================================================
  // 1. Virtual UART Console (1024-Byte TX FIFO + 1024-Byte RX FIFO + Phy Tee)
  // ==========================================================================
  localparam int unsigned DEFAULT_BAUD_DIV =
      ((CLK_HZ + (BAUD_RATE / 2)) / BAUD_RATE < 4) ? 4 : ((CLK_HZ + (BAUD_RATE / 2)) / BAUD_RATE);

  logic [7:0]  vtx_mem_q [0:1023];
  logic [9:0]  vtx_wr_q, vtx_rd_q;
  logic [10:0] vtx_cnt_q;
  logic        vtx_ovf_q;
  logic [31:0] vtx_total_q;

  logic [7:0]  vrx_mem_q [0:1023];
  logic [9:0]  vrx_wr_q, vrx_rd_q;
  logic [10:0] vrx_cnt_q;

  // Physical UART 8N1 TX Tee FIFO (64B) & Serializer
  logic [7:0]  ptx_mem_q [0:63];
  logic [5:0]  ptx_wr_q, ptx_rd_q;
  logic [6:0]  ptx_cnt_q;
  logic [15:0] baud_div_q;
  logic [7:0]  last_tx_q;
  logic        ptx_busy_q;
  logic [9:0]  ptx_shift_q;
  logic [3:0]  ptx_bit_q;
  logic [15:0] ptx_cnt_cyc_q;

  // Physical UART 8N1 RX Deserializer
  logic [1:0]  prx_sync_q;
  logic        prx_prev_q;
  logic [1:0]  prx_st_q;
  logic [7:0]  prx_shift_q;
  logic [2:0]  prx_bit_q;
  logic [15:0] prx_cnt_cyc_q;
  logic        prx_push_c;
  logic [7:0]  prx_byte_c;

  assign phy_uart_txd_o = ptx_busy_q ? ptx_shift_q[0] : 1'b1;
  assign tx_avail_o     = (vtx_cnt_q != 11'd0);

  // Physical UART RX state machine
  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      prx_sync_q    <= 2'b11;
      prx_prev_q    <= 1'b1;
      prx_st_q      <= 2'd0;
      prx_shift_q   <= 8'd0;
      prx_bit_q     <= 3'd0;
      prx_cnt_cyc_q <= 16'd0;
    end else begin
      prx_sync_q <= {prx_sync_q[0], phy_uart_rxd_i};
      prx_prev_q <= prx_sync_q[1];
      unique case (prx_st_q)
        2'd0: begin
          if (prx_prev_q && !prx_sync_q[1]) begin
            prx_st_q      <= 2'd1;
            prx_cnt_cyc_q <= {1'b0, baud_div_q[15:1]};
          end
        end
        2'd1: begin
          if (prx_cnt_cyc_q <= 16'd1) begin
            if (!prx_sync_q[1]) begin
              prx_st_q      <= 2'd2;
              prx_bit_q     <= 3'd0;
              prx_cnt_cyc_q <= baud_div_q;
            end else begin
              prx_st_q <= 2'd0;
            end
          end else begin
            prx_cnt_cyc_q <= prx_cnt_cyc_q - 16'd1;
          end
        end
        2'd2: begin
          if (prx_cnt_cyc_q <= 16'd1) begin
            prx_shift_q   <= {prx_sync_q[1], prx_shift_q[7:1]};
            prx_cnt_cyc_q <= baud_div_q;
            if (prx_bit_q == 3'd7) prx_st_q <= 2'd3;
            else                   prx_bit_q <= prx_bit_q + 3'd1;
          end else begin
            prx_cnt_cyc_q <= prx_cnt_cyc_q - 16'd1;
          end
        end
        2'd3: begin
          if (prx_cnt_cyc_q <= 16'd1) begin
            prx_st_q <= 2'd0;
          end else begin
            prx_cnt_cyc_q <= prx_cnt_cyc_q - 16'd1;
          end
        end
      endcase
    end
  end

  assign prx_push_c = (prx_st_q == 2'd3) && (prx_cnt_cyc_q <= 16'd1) && prx_sync_q[1];
  assign prx_byte_c = prx_shift_q;

  // DUT Console Wishbone & Host FIFO Operations
  logic        con_ack_q;
  logic [63:0] con_dat_q;

  wire dut_con_req_c  = con_wb_cyc_i && con_wb_stb_i && !con_ack_q;
  wire dut_tx_write_c = dut_con_req_c && con_wb_we_i && (con_wb_adr_i[5:3] == 3'd0) && con_wb_sel_i[0];
  wire dut_rx_read_c  = dut_con_req_c && !con_wb_we_i && (con_wb_adr_i[5:3] == 3'd1);

  wire host_pop1_c    = reg_req_i && !reg_we_i && (reg_addr_i[7:2] == 6'h01);
  wire host_pop4_c    = reg_req_i && !reg_we_i && (reg_addr_i[7:2] == 6'h02);
  wire host_rx_push_c = reg_req_i && reg_we_i  && (reg_addr_i[7:2] == 6'h03) && !reg_wdata_i[8];
  wire host_fifo_clr_c= reg_req_i && reg_we_i  && (reg_addr_i[7:2] == 6'h03) &&  reg_wdata_i[8];

  // Report tx_full to DUT ONLY when virtual TX FIFO is nearly full (or in slow baud mode when phy FIFO full)
  wire dut_tx_full_c  = uart_fast_mode_i ? (vtx_cnt_q >= 11'd1020) : (ptx_cnt_q >= 7'd60);

  logic [2:0] pop_n_c;
  always_comb begin
    if (host_pop1_c && (vtx_cnt_q != 11'd0)) begin
      pop_n_c = 3'd1;
    end else if (host_pop4_c) begin
      pop_n_c = (vtx_cnt_q >= 11'd4) ? 3'd4 : vtx_cnt_q[2:0];
    end else begin
      pop_n_c = 3'd0;
    end
  end

  wire [9:0] vtx_rd0_c = vtx_rd_q;
  wire [9:0] vtx_rd1_c = vtx_rd_q + 10'd1;
  wire [9:0] vtx_rd2_c = vtx_rd_q + 10'd2;
  wire [9:0] vtx_rd3_c = vtx_rd_q + 10'd3;

  wire do_vtx_push_c      = dut_tx_write_c && (vtx_cnt_q < 11'd1024);
  wire do_vrx_push_host_c = host_rx_push_c && (vrx_cnt_q < 11'd1024);
  wire do_vrx_push_phy_c  = !do_vrx_push_host_c && prx_push_c && (vrx_cnt_q < 11'd1024);
  wire do_vrx_pop_c       = dut_rx_read_c && (vrx_cnt_q != 11'd0);
  wire ptx_push_c         = dut_tx_write_c && (ptx_cnt_q < 7'd64);
  wire ptx_pop_c          = !ptx_busy_q && (ptx_cnt_q != 7'd0);

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      vtx_wr_q      <= 10'd0;
      vtx_rd_q      <= 10'd0;
      vtx_cnt_q     <= 11'd0;
      vtx_ovf_q     <= 1'b0;
      vtx_total_q   <= 32'd0;
      vrx_wr_q      <= 10'd0;
      vrx_rd_q      <= 10'd0;
      vrx_cnt_q     <= 11'd0;
      ptx_wr_q      <= 6'd0;
      ptx_rd_q      <= 6'd0;
      ptx_cnt_q     <= 7'd0;
      baud_div_q    <= 16'(DEFAULT_BAUD_DIV);
      last_tx_q     <= 8'd0;
      ptx_busy_q    <= 1'b0;
      ptx_shift_q   <= 10'h3FF;
      ptx_bit_q     <= 4'd0;
      ptx_cnt_cyc_q <= 16'd0;
      con_ack_q     <= 1'b0;
      con_dat_q     <= 64'd0;
    end else begin
      con_ack_q <= 1'b0;

      if (host_fifo_clr_c) begin
        vtx_wr_q  <= 10'd0;
        vtx_rd_q  <= 10'd0;
        vtx_cnt_q <= 11'd0;
        vtx_ovf_q <= 1'b0;
        vrx_wr_q  <= 10'd0;
        vrx_rd_q  <= 10'd0;
        vrx_cnt_q <= 11'd0;
      end else begin
        // Virtual TX FIFO push/pop
        if (dut_tx_write_c && (vtx_cnt_q >= 11'd1024)) begin
          vtx_ovf_q <= 1'b1;
        end
        if (do_vtx_push_c) begin
          vtx_mem_q[vtx_wr_q] <= con_wb_dat_i[7:0];
          vtx_wr_q            <= vtx_wr_q + 10'd1;
          vtx_total_q         <= vtx_total_q + 32'd1;
          last_tx_q           <= con_wb_dat_i[7:0];
        end
        if (pop_n_c != 3'd0) begin
          vtx_rd_q <= vtx_rd_q + 10'(pop_n_c);
        end
        vtx_cnt_q <= vtx_cnt_q + (do_vtx_push_c ? 11'd1 : 11'd0) - 11'(pop_n_c);

        // Virtual RX FIFO push (Host or Physical UART) / pop (DUT)
        if (do_vrx_push_host_c) begin
          vrx_mem_q[vrx_wr_q] <= reg_wdata_i[7:0];
          vrx_wr_q            <= vrx_wr_q + 10'd1;
        end else if (do_vrx_push_phy_c) begin
          vrx_mem_q[vrx_wr_q] <= prx_byte_c;
          vrx_wr_q            <= vrx_wr_q + 10'd1;
        end
        if (do_vrx_pop_c) begin
          vrx_rd_q <= vrx_rd_q + 10'd1;
        end
        vrx_cnt_q <= vrx_cnt_q
                   + ((do_vrx_push_host_c || do_vrx_push_phy_c) ? 11'd1 : 11'd0)
                   - (do_vrx_pop_c ? 11'd1 : 11'd0);
      end

      // Physical UART TX Tee FIFO & Shifter
      if (ptx_push_c) begin
        ptx_mem_q[ptx_wr_q] <= con_wb_dat_i[7:0];
        ptx_wr_q            <= ptx_wr_q + 6'd1;
      end
      if (ptx_pop_c) begin
        ptx_shift_q   <= {1'b1, ptx_mem_q[ptx_rd_q], 1'b0};
        ptx_rd_q      <= ptx_rd_q + 6'd1;
        ptx_busy_q    <= 1'b1;
        ptx_bit_q     <= 4'd0;
        ptx_cnt_cyc_q <= baud_div_q;
      end else if (ptx_busy_q) begin
        if (ptx_cnt_cyc_q <= 16'd1) begin
          ptx_cnt_cyc_q <= baud_div_q;
          ptx_shift_q   <= {1'b1, ptx_shift_q[9:1]};
          if (ptx_bit_q == 4'd9) ptx_busy_q <= 1'b0;
          else                   ptx_bit_q  <= ptx_bit_q + 4'd1;
        end else begin
          ptx_cnt_cyc_q <= ptx_cnt_cyc_q - 16'd1;
        end
      end
      ptx_cnt_q <= ptx_cnt_q + (ptx_push_c ? 7'd1 : 7'd0) - (ptx_pop_c ? 7'd1 : 7'd0);

      // DUT Console Wishbone Response
      if (dut_con_req_c) begin
        con_ack_q <= 1'b1;
        if (con_wb_we_i) begin
          con_dat_q <= 64'd0;
          if ((con_wb_adr_i[5:3] == 3'd3) && con_wb_sel_i[0]) begin
            baud_div_q <= (con_wb_dat_i[15:0] < 16'd4) ? 16'd4 : con_wb_dat_i[15:0];
          end
        end else begin
          unique case (con_wb_adr_i[5:3])
            3'd0:    con_dat_q <= {32'd0, dut_tx_full_c, 23'd0, last_tx_q};
            3'd1:    con_dat_q <= {32'd0, (vrx_cnt_q == 11'd0), 23'd0,
                                   (vrx_cnt_q == 11'd0) ? 8'd0 : vrx_mem_q[vrx_rd_q]};
            3'd2:    con_dat_q <= {42'd0, vrx_cnt_q[5:0], 3'd0, ptx_cnt_q[4:0],
                                   1'b0, 1'b0, 1'b1, ptx_busy_q, (vrx_cnt_q >= 11'd1024),
                                   (vrx_cnt_q == 11'd0), (vtx_cnt_q == 11'd0), dut_tx_full_c};
            3'd3:    con_dat_q <= {48'd0, baud_div_q};
            default: con_dat_q <= 64'h0000_0000_0000_0001; // USB virtual console configured=1
          endcase
        end
      end
    end
  end

  assign con_wb_ack_o = con_ack_q;
  assign con_wb_err_o = 1'b0;
  assign con_wb_dat_o = con_dat_q;

  // ==========================================================================
  // 2. Virtual GPIO / Buttons / LEDs (`0x1002_0000`) & WS2812 (`0x1003_0000`)
  // ==========================================================================
  localparam logic [63:0] VCU_GPIO_BOARD_MAGIC = 64'h5643_5531_3532_3550; // "VCU1525P"

  logic        vbtn_a_q, vbtn_b_q, vbtn_a_prev_q, vbtn_b_prev_q;
  logic [3:0]  vdip_sw_q;
  logic [7:0]  btn_a_cnt_q, btn_b_cnt_q;
  logic        irq_a_pend_q, irq_b_pend_q, irq_a_en_q, irq_b_en_q;
  logic [7:0]  led_val_q, pwm_duty_q;
  logic        hw_hb_en_q;
  logic        gpio_soft_rst_q;
  logic        gpio_ack_q;
  logic [63:0] gpio_dat_q;

  logic [23:0] ws_led0_q, ws_led1_q;
  logic        ws_auto_tx_q;
  logic [15:0] ws_frame_cnt_q;
  logic        ws_ack_q;
  logic [63:0] ws_dat_q;

  assign gpio_irq_o      = (irq_a_pend_q && irq_a_en_q) || (irq_b_pend_q && irq_b_en_q);
  assign gpio_soft_rst_o = gpio_soft_rst_q;
  assign led_mirror_o    = led_val_q;

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      vbtn_a_q       <= 1'b0;
      vbtn_b_q       <= 1'b0;
      vbtn_a_prev_q  <= 1'b0;
      vbtn_b_prev_q  <= 1'b0;
      vdip_sw_q      <= 4'd0;
      btn_a_cnt_q    <= 8'd0;
      btn_b_cnt_q    <= 8'd0;
      irq_a_pend_q   <= 1'b0;
      irq_b_pend_q   <= 1'b0;
      irq_a_en_q     <= 1'b0;
      irq_b_en_q     <= 1'b0;
      led_val_q      <= 8'h01;
      pwm_duty_q     <= 8'hFF;
      hw_hb_en_q     <= 1'b1;
      gpio_soft_rst_q<= 1'b0;
      gpio_ack_q     <= 1'b0;
      gpio_dat_q     <= 64'd0;
      ws_led0_q      <= 24'd0;
      ws_led1_q      <= 24'd0;
      ws_auto_tx_q   <= 1'b1;
      ws_frame_cnt_q <= 16'd0;
      ws_ack_q       <= 1'b0;
      ws_dat_q       <= 64'd0;
    end else begin
      gpio_soft_rst_q <= 1'b0;
      gpio_ack_q      <= 1'b0;
      ws_ack_q        <= 1'b0;

      // Host writes to VGPIO_IN (+0x20)
      if (reg_req_i && reg_we_i && (reg_addr_i[7:2] == 6'h08)) begin
        vbtn_a_q  <= reg_wdata_i[0];
        vbtn_b_q  <= reg_wdata_i[1];
        vdip_sw_q <= reg_wdata_i[7:4];
      end

      vbtn_a_prev_q <= vbtn_a_q;
      vbtn_b_prev_q <= vbtn_b_q;
      if (vbtn_a_q && !vbtn_a_prev_q) begin
        btn_a_cnt_q  <= btn_a_cnt_q + 8'd1;
        irq_a_pend_q <= 1'b1;
      end
      if (vbtn_b_q && !vbtn_b_prev_q) begin
        btn_b_cnt_q  <= btn_b_cnt_q + 8'd1;
        irq_b_pend_q <= 1'b1;
      end

      // Reset DUT-side latches when DUT resets, preserving host virtual button state
      if (dut_rst_i) begin
        irq_a_pend_q <= 1'b0;
        irq_b_pend_q <= 1'b0;
        irq_a_en_q   <= 1'b0;
        irq_b_en_q   <= 1'b0;
      end else begin
        // DUT GPIO Wishbone
        if (gpio_wb_cyc_i && gpio_wb_stb_i && !gpio_ack_q) begin
          gpio_ack_q <= 1'b1;
          if (gpio_wb_we_i) begin
            gpio_dat_q <= 64'd0;
            unique case (gpio_wb_adr_i[5:3])
              3'd0: begin
                led_val_q  <= gpio_wb_dat_i[7:0];
                pwm_duty_q <= gpio_wb_dat_i[15:8];
                hw_hb_en_q <= gpio_wb_dat_i[16];
              end
              3'd2: begin
                if (gpio_wb_dat_i[0]) irq_a_pend_q <= 1'b0;
                if (gpio_wb_dat_i[1]) irq_b_pend_q <= 1'b0;
                if (gpio_wb_dat_i[16]) begin
                  irq_a_en_q <= gpio_wb_dat_i[8];
                  irq_b_en_q <= gpio_wb_dat_i[9];
                end
              end
              3'd4: begin
                if (gpio_wb_dat_i[31:0] == 32'h5A5A_A5A5) begin
                  gpio_soft_rst_q <= 1'b1;
                end
              end
              default: ;
            endcase
          end else begin
            unique case (gpio_wb_adr_i[5:3])
              3'd0:    gpio_dat_q <= {47'd0, hw_hb_en_q, pwm_duty_q, led_val_q};
              3'd1:    gpio_dat_q <= {40'd0, btn_b_cnt_q, btn_a_cnt_q, vdip_sw_q, 1'b1, 1'b1, vbtn_b_q, vbtn_a_q};
              3'd2:    gpio_dat_q <= {54'd0, irq_b_en_q, irq_a_en_q, 6'd0, irq_b_pend_q, irq_a_pend_q};
              3'd3:    gpio_dat_q <= VCU_GPIO_BOARD_MAGIC;
              default: gpio_dat_q <= 64'd0;
            endcase
          end
        end

        // DUT WS2812 Wishbone
        if (ws_wb_cyc_i && ws_wb_stb_i && !ws_ack_q) begin
          ws_ack_q <= 1'b1;
          if (ws_wb_we_i) begin
            ws_dat_q <= 64'd0;
            unique case (ws_wb_adr_i[5:3])
              3'd0: begin
                ws_led0_q <= ws_wb_dat_i[23:0];
                if (ws_auto_tx_q) ws_frame_cnt_q <= ws_frame_cnt_q + 16'd1;
              end
              3'd1: begin
                ws_led1_q <= ws_wb_dat_i[23:0];
                if (ws_auto_tx_q) ws_frame_cnt_q <= ws_frame_cnt_q + 16'd1;
              end
              3'd2: begin
                ws_auto_tx_q <= ws_wb_dat_i[1];
                if (ws_wb_dat_i[0]) ws_frame_cnt_q <= ws_frame_cnt_q + 16'd1;
              end
              default: ;
            endcase
          end else begin
            unique case (ws_wb_adr_i[5:3])
              3'd0:    ws_dat_q <= {40'd0, ws_led0_q};
              3'd1:    ws_dat_q <= {40'd0, ws_led1_q};
              3'd2:    ws_dat_q <= {32'd0, ws_frame_cnt_q, 14'd0, ws_auto_tx_q, 1'b0};
              default: ws_dat_q <= 64'd0;
            endcase
          end
        end
      end
    end
  end

  assign gpio_wb_ack_o = gpio_ack_q;
  assign gpio_wb_err_o = 1'b0;
  assign gpio_wb_dat_o = gpio_dat_q;

  assign ws_wb_ack_o   = ws_ack_q;
  assign ws_wb_err_o   = 1'b0;
  assign ws_wb_dat_o   = ws_dat_q;

  // ==========================================================================
  // 3. Virtual ST7735S 128x160 RGB565 Framebuffer Capture (40 KiB = 10240 x 32b)
  // ==========================================================================
  (* ram_style = "block" *)
  logic [63:0] fb_bram_q [0:5119]; // 5120 x 64-bit = 40,960 bytes
  logic [63:0] fb_rd64_q;
  logic        fb_rd_hi_q;

  logic [12:0] fb_wr_idx_q;
  logic [15:0] fb_frames_q;
  logic [31:0] lcd_base_shadow_q;
  logic [23:0] lcd_len_shadow_q;
  logic        lcd_rst_n_shadow_q;

  always_ff @(posedge clk_i) begin
    if (lcd_dma_rfire_i && (fb_wr_idx_q < 13'd5120)) begin
      fb_bram_q[fb_wr_idx_q] <= lcd_dma_rdata_i;
    end
    if (fb_rd_en_i) begin
      fb_rd64_q  <= (fb_rd_word32_i[13:1] < 13'd5120) ? fb_bram_q[fb_rd_word32_i[13:1]] : 64'd0;
      fb_rd_hi_q <= fb_rd_word32_i[0];
    end
  end

  assign fb_rd_data_o = fb_rd_hi_q ? fb_rd64_q[63:32] : fb_rd64_q[31:0];

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      fb_wr_idx_q        <= 13'd0;
      fb_frames_q        <= 16'd0;
      lcd_base_shadow_q  <= 32'h4000_0000;
      lcd_len_shadow_q   <= 24'd40960;
      lcd_rst_n_shadow_q <= 1'b0;
    end else begin
      if (lcd_mmio_we_i) begin
        unique case (lcd_mmio_adr_i[5:3])
          3'd0: lcd_rst_n_shadow_q <= lcd_mmio_wdat_i[0];
          3'd2: lcd_base_shadow_q  <= lcd_mmio_wdat_i[31:0];
          3'd3: lcd_len_shadow_q   <= lcd_mmio_wdat_i[23:0];
          3'd4: if (lcd_mmio_wdat_i[0]) begin
            fb_wr_idx_q <= 13'd0;
            fb_frames_q <= fb_frames_q + 16'd1;
          end
          default: ;
        endcase
      end else if (lcd_dma_rfire_i && (fb_wr_idx_q < 13'd5120)) begin
        fb_wr_idx_q <= fb_wr_idx_q + 13'd1;
      end
    end
  end

  // ==========================================================================
  // 4. Host Control BAR Read Mux (`0x0001_0000 .. 0x0001_003F`)
  // ==========================================================================
  always_comb begin
    unique case (reg_addr_i[7:2])
      6'h00: reg_rdata_o = {3'd0, vtx_ovf_q, (vrx_cnt_q >= 11'd1024), (vrx_cnt_q == 11'd0),
                            (vtx_cnt_q >= 11'd1024), (vtx_cnt_q == 11'd0),
                            1'b0, vrx_cnt_q, 1'b0, vtx_cnt_q};
      6'h01: reg_rdata_o = (vtx_cnt_q != 11'd0)
                            ? {1'b1, 23'd0, vtx_mem_q[vtx_rd0_c]}
                            : 32'd0;
      6'h02: reg_rdata_o = {
                (vtx_cnt_q >= 11'd4) ? vtx_mem_q[vtx_rd3_c] : 8'd0,
                (vtx_cnt_q >= 11'd3) ? vtx_mem_q[vtx_rd2_c] : 8'd0,
                (vtx_cnt_q >= 11'd2) ? vtx_mem_q[vtx_rd1_c] : 8'd0,
                (vtx_cnt_q >= 11'd1) ? vtx_mem_q[vtx_rd0_c] : 8'd0
             };
      6'h04: reg_rdata_o = vtx_total_q;
      6'h08: reg_rdata_o = {24'd0, vdip_sw_q, 2'd0, vbtn_b_q, vbtn_a_q};
      6'h09: reg_rdata_o = {13'd0, gpio_soft_rst_q, gpio_irq_o, hw_hb_en_q, pwm_duty_q, led_val_q};
      6'h0A: reg_rdata_o = {8'd0, ws_led0_q};
      6'h0B: reg_rdata_o = {ws_frame_cnt_q[7:0], ws_led1_q};
      6'h0C: reg_rdata_o = {fb_frames_q, 2'd0, fb_wr_idx_q, lcd_rst_n_shadow_q};
      6'h0D: reg_rdata_o = lcd_base_shadow_q;
      6'h0E: reg_rdata_o = {8'd0, lcd_len_shadow_q};
      default: reg_rdata_o = 32'd0;
    endcase
  end

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_periph_bits_w = |{reg_addr_i[1:0], reg_wdata_i[31:9],
                                con_wb_adr_i[7:6], con_wb_adr_i[2:0], con_wb_dat_i[63:16], con_wb_sel_i[7:1],
                                gpio_wb_adr_i[7:6], gpio_wb_adr_i[2:0], gpio_wb_dat_i[63:32],
                                ws_wb_adr_i[7:6], ws_wb_adr_i[2:0], ws_wb_dat_i[63:24],
                                lcd_mmio_adr_i[7:6], lcd_mmio_adr_i[2:0], lcd_mmio_wdat_i[63:32]};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : vcu_emu_periph

`default_nettype wire
`endif // VCU_EMU_PERIPH_SV_
