// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_gpio_btn_led.sv -- Debounced Pushbuttons (`AA13`, `AB13`), Edge IRQ,
// Dual-Button 2s Soft-Reset, and 8-Bit LED PMOD1 (`W19..D21`) Controller.
//
// Wishbone B4 MMIO Register Map (`0x1002_0000`, 8-byte aligned):
//   +0x00 LED_OUT    (RW): [7:0] = PMOD1 LED output state, [15:8] = PWM duty (0..255, default 255),
//                          [16] = hw_heartbeat_en (overlays LED[7] with 2 Hz heartbeat if 1)
//   +0x08 BTN_STATUS (R) : [0] = btn_a_pressed (AA13 active-high debounced),
//                          [1] = btn_b_pressed (AB13 active-high debounced),
//                          [2] = ddr_calib_done,
//                          [3] = usb_configured,
//                          [7:4] = 4'd0,
//                          [15:8] = btn_a_press_cnt,
//                          [23:16] = btn_b_press_cnt
//   +0x10 BTN_IRQ    (RW): R: [0]=btn_a_edge_pend, [1]=btn_b_edge_pend,
//                             [8]=btn_a_irq_en, [9]=btn_b_irq_en
//                          W: [0]=W1C btn_a_edge_pend, [1]=W1C btn_b_edge_pend,
//                             [8]=btn_a_irq_en, [9]=btn_b_irq_en (if W[16]=1 updates enables)
//   +0x18 BOARD_ID   (R) : 64'h5443_3133_384B_4E41 ("TC138KNA" = Tang Console 138K Nano)
//   +0x20 SOFT_RST   (W) : writing 32'h5A5A_A5A5 triggers clean synchronous soft-reset pulse
//
// Zero latches, zero $div/$mod, Verilator -Wall and Yosys GW5A clean.
// ============================================================================

`ifndef TANG_GPIO_BTN_LED_SV_
`define TANG_GPIO_BTN_LED_SV_

`default_nettype none

module tang_gpio_btn_led #(
    parameter int unsigned DEBOUNCE_CYCLES = 500_000,     // 10 ms @ 50 MHz
    parameter int unsigned SOFT_RST_CYCLES = 100_000_000  // 2.0 s @ 50 MHz (both buttons held)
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

    // Physical Board Pins
    input  logic        btn_a_ni,       // AA13 active-low (internal PULL_MODE=UP)
    input  logic        btn_b_ni,       // AB13 active-low (internal PULL_MODE=UP)
    output logic [7:0]  pmod_led_o,     // PMOD1_IO0..7 = W19,W20,F19,F20,E22,D22,E21,D21

    // Sideband Status & Interrupts
    input  logic        ddr_calib_i,
    input  logic        usb_cfgd_i,
    output logic        gpio_irq_o,
    output logic        soft_rst_req_o
);

  localparam logic [63:0] BOARD_MAGIC_ID = 64'h5443_3133_384B_4E41; // "TC138KNA"

  // 2-FF input synchronizers (active-low -> active-high pressed)
  logic [1:0] btn_a_sync_q;
  logic [1:0] btn_b_sync_q;

  logic        btn_a_deb_q;
  logic        btn_b_deb_q;
  logic        btn_a_prev_q;
  logic        btn_b_prev_q;
  logic [19:0] deb_a_cnt_q;
  logic [19:0] deb_b_cnt_q;

  logic [7:0]  btn_a_cnt_q;
  logic [7:0]  btn_b_cnt_q;
  logic        irq_a_pend_q;
  logic        irq_b_pend_q;
  logic        irq_a_en_q;
  logic        irq_b_en_q;

  logic [27:0] dual_hold_cnt_q;
  logic        soft_rst_req_q;

  // LED & PWM registers
  logic [7:0]  led_val_q;
  logic [7:0]  pwm_duty_q;
  logic        hw_hb_en_q;
  logic [7:0]  pwm_cnt_q;
  logic [23:0] hb_cnt_q;

  logic        wb_ack_q;
  logic [63:0] wb_dat_q;

  logic        wb_req_c;
  logic [2:0]  reg_sel_c;

  assign wb_req_c       = wb_cyc_i && wb_stb_i;
  assign reg_sel_c      = wb_adr_i[5:3];
  assign wb_stall_o     = 1'b0;
  assign wb_ack_o       = wb_ack_q;
  assign wb_err_o       = 1'b0;
  assign wb_dat_o       = wb_dat_q;
  assign gpio_irq_o     = (irq_a_pend_q && irq_a_en_q) || (irq_b_pend_q && irq_b_en_q);
  assign soft_rst_req_o = soft_rst_req_q;

  logic        pwm_on_c;
  logic [7:0]  led_raw_c;
  assign pwm_on_c  = (pwm_duty_q == 8'hFF) || (pwm_cnt_q < pwm_duty_q);
  assign led_raw_c = {hw_hb_en_q ? (led_val_q[7] ^ hb_cnt_q[23]) : led_val_q[7], led_val_q[6:0]};
  assign pmod_led_o = pwm_on_c ? led_raw_c : 8'h00;

  logic btn_a_raw_c;
  logic btn_b_raw_c;
  assign btn_a_raw_c = !btn_a_sync_q[1];
  assign btn_b_raw_c = !btn_b_sync_q[1];

  always_ff @(posedge clk_i) begin : ff_gpio
    if (rst_i) begin
      btn_a_sync_q    <= 2'b11;
      btn_b_sync_q    <= 2'b11;
      btn_a_deb_q     <= 1'b0;
      btn_b_deb_q     <= 1'b0;
      btn_a_prev_q    <= 1'b0;
      btn_b_prev_q    <= 1'b0;
      deb_a_cnt_q     <= 20'd0;
      deb_b_cnt_q     <= 20'd0;
      btn_a_cnt_q     <= 8'd0;
      btn_b_cnt_q     <= 8'd0;
      irq_a_pend_q    <= 1'b0;
      irq_b_pend_q    <= 1'b0;
      irq_a_en_q      <= 1'b0;
      irq_b_en_q      <= 1'b0;
      dual_hold_cnt_q <= 28'd0;
      soft_rst_req_q  <= 1'b0;
      led_val_q       <= 8'h01;
      pwm_duty_q      <= 8'hFF;
      hw_hb_en_q      <= 1'b0;
      pwm_cnt_q       <= 8'd0;
      hb_cnt_q        <= 24'd0;
      wb_ack_q        <= 1'b0;
      wb_dat_q        <= 64'd0;
    end else begin
      btn_a_sync_q   <= {btn_a_sync_q[0], btn_a_ni};
      btn_b_sync_q   <= {btn_b_sync_q[0], btn_b_ni};
      btn_a_prev_q   <= btn_a_deb_q;
      btn_b_prev_q   <= btn_b_deb_q;
      pwm_cnt_q      <= pwm_cnt_q + 8'd1;
      hb_cnt_q       <= hb_cnt_q + 24'd1;
      soft_rst_req_q <= 1'b0;

      // Glitch-filtering debouncer A (AA13)
      if (btn_a_raw_c != btn_a_deb_q) begin
        if (deb_a_cnt_q + 20'd1 >= 20'(DEBOUNCE_CYCLES)) begin
          btn_a_deb_q <= btn_a_raw_c;
          deb_a_cnt_q <= 20'd0;
        end else begin
          deb_a_cnt_q <= deb_a_cnt_q + 20'd1;
        end
      end else begin
        deb_a_cnt_q <= 20'd0;
      end

      // Glitch-filtering debouncer B (AB13)
      if (btn_b_raw_c != btn_b_deb_q) begin
        if (deb_b_cnt_q + 20'd1 >= 20'(DEBOUNCE_CYCLES)) begin
          btn_b_deb_q <= btn_b_raw_c;
          deb_b_cnt_q <= 20'd0;
        end else begin
          deb_b_cnt_q <= deb_b_cnt_q + 20'd1;
        end
      end else begin
        deb_b_cnt_q <= 20'd0;
      end

      // Rising edge of debounced "pressed" state latches IRQ & increments count
      if (btn_a_deb_q && !btn_a_prev_q) begin
        irq_a_pend_q <= 1'b1;
        btn_a_cnt_q  <= btn_a_cnt_q + 8'd1;
      end
      if (btn_b_deb_q && !btn_b_prev_q) begin
        irq_b_pend_q <= 1'b1;
        btn_b_cnt_q  <= btn_b_cnt_q + 8'd1;
      end

      // Dual-button >= 2s hold -> clean hardware soft-reset request
      if (btn_a_deb_q && btn_b_deb_q) begin
        if (dual_hold_cnt_q + 28'd1 >= 28'(SOFT_RST_CYCLES)) begin
          soft_rst_req_q  <= 1'b1;
          dual_hold_cnt_q <= 28'd0;
        end else begin
          dual_hold_cnt_q <= dual_hold_cnt_q + 28'd1;
        end
      end else begin
        dual_hold_cnt_q <= 28'd0;
      end

      // Wishbone MMIO
      wb_ack_q <= wb_req_c;
      if (wb_req_c) begin
        if (wb_we_i) begin
          wb_dat_q <= 64'd0;
          unique case (reg_sel_c)
            3'd0: begin
              if (wb_sel_i[0]) led_val_q  <= wb_dat_i[7:0];
              if (wb_sel_i[1]) pwm_duty_q <= wb_dat_i[15:8];
              if (wb_sel_i[2]) hw_hb_en_q <= wb_dat_i[16];
            end
            3'd2: begin
              if (wb_dat_i[0]) irq_a_pend_q <= 1'b0;
              if (wb_dat_i[1]) irq_b_pend_q <= 1'b0;
              if (wb_dat_i[16]) begin
                irq_a_en_q <= wb_dat_i[8];
                irq_b_en_q <= wb_dat_i[9];
              end
            end
            3'd4: begin
              if (wb_dat_i[31:0] == 32'h5A5A_A5A5) begin
                soft_rst_req_q <= 1'b1;
              end
            end
            default: ;
          endcase
        end else begin
          unique case (reg_sel_c)
            3'd0: wb_dat_q <= {47'd0, hw_hb_en_q, pwm_duty_q, led_val_q};
            3'd1: wb_dat_q <= {40'd0, btn_b_cnt_q, btn_a_cnt_q, 4'd0,
                               usb_cfgd_i, ddr_calib_i, btn_b_deb_q, btn_a_deb_q};
            3'd2: wb_dat_q <= {54'd0, irq_b_en_q, irq_a_en_q, 6'd0, irq_b_pend_q, irq_a_pend_q};
            3'd3: wb_dat_q <= BOARD_MAGIC_ID;
            default: wb_dat_q <= 64'd0;
          endcase
        end
      end
    end
  end

endmodule : tang_gpio_btn_led

`default_nettype wire
`endif // TANG_GPIO_BTN_LED_SV_
