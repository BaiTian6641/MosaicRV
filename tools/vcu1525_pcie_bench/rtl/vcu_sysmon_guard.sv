// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// vcu_sysmon_guard.sv -- Mandatory UltraScale+ SYSMONE4 Thermal Protection &
// Live Telemetry Guard for Xilinx VCU1525 (xcvu9p-fsgd2104-2L-e).
//
// Two Independent Hardware Protection Layers:
//   1. Hard Silicon Over-Temperature Shutdown (OT <= 95.0 C):
//      SYSMONE4 primitive configured with INIT_53 = 16'hBC93 (95.0 C trigger,
//      auto-OT mode [3:0]=4'h3) and INIT_57 = 16'hB00A (70.0 C reset), paired
//      with XDC `BITSTREAM.CONFIG.OVERTEMPSHUTDOWN Enable` so VU9P configuration
//      logic immediately shuts down the die if T >= 95.0 C even if all clocks fail.
//   2. Soft Hardware Thermal Guard (T >= 85.0 C, clamped <= 85.0 C):
//      Continuously polls SYSMONE4 DRP registers 0x00 (TEMP), 0x01 (VCCINT),
//      0x02 (VCCAUX), 0x06 (VCCBRAM), 0x20 (MAX_TEMP), and monitors ALM[0]/OT.
//      If live TEMP >= soft_thresh_q (default 85.0 C = 16'hB794, max 16'hB794)
//      or OT asserts:
//        - Immediately asserts `thermal_halt_o` (gates DUT BUFGCE clock!)
//        - Immediately asserts `thermal_rst_o`  (holds DUT in reset!)
//        - Latches `thermal_trip_sticky_o` + increments `thermal_trip_cnt_o`
//        - Raises `thermal_irq_o` (routed to PCIe MSI / status)
//      `thermal_trip_sticky_o` remains asserted (keeping DUT halted & in reset)
//      until live die temperature cools <= 75.0 C (16'hB28C) AND host writes
//      explicit thermal clear acknowledgement (`ack_clear_i`).
// ============================================================================

`ifndef VCU_SYSMON_GUARD_SV_
`define VCU_SYSMON_GUARD_SV_

`default_nettype none

module vcu_sysmon_guard
  import vcu_bench_pkg::*;
(
    input  logic        clk_i,          // Always-on system clock (e.g. 50 MHz)
    input  logic        rst_i,          // System reset

    // Host Threshold Configuration (clamped strictly <= 85.0 C = 16'hB794!)
    input  logic        cfg_thresh_we_i,
    input  logic [15:0] cfg_thresh_adc16_i,
    input  logic        ack_clear_i,

    // Simulation Injection Ports (used ONLY under `ifdef VERILATOR`)
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic        sim_inject_en_i,
    input  logic [15:0] sim_temp_adc16_i,
    input  logic [15:0] sim_vccint_adc16_i,
    input  logic [15:0] sim_vccaux_adc16_i,
    input  logic [15:0] sim_vccbram_adc16_i,
    input  logic        sim_ot_i,
    /* verilator lint_on UNUSEDSIGNAL */

    // Mandatory Hardware Protection Outputs
    output logic        thermal_halt_o,
    output logic        thermal_rst_o,
    output logic        thermal_trip_sticky_o,
    output logic        thermal_irq_o,

    // Live Telemetry Outputs
    output logic [15:0] temp_adc16_o,
    output logic [15:0] max_temp_adc16_o,
    output logic [15:0] vccint_adc16_o,
    output logic [15:0] vccaux_adc16_o,
    output logic [15:0] vccbram_adc16_o,
    output logic [15:0] soft_thresh_adc16_o,
    output logic        user_temp_alarm_o,
    output logic        ot_alarm_o,
    output logic        eoc_seen_o,
    output logic [7:0]  trip_count_o
);

  // --------------------------------------------------------------------------
  // 1. SYSMONE4 Primitive (FPGA) vs Deterministic Sensor Model (Verilator)
  // --------------------------------------------------------------------------
  logic [15:0] drp_do_w;
  logic        drp_drdy_w;
  logic        drp_den_q;
  logic [7:0]  drp_daddr_q;
  logic [15:0] sysmon_alm_w;
  logic        sysmon_ot_w;
  logic        sysmon_eoc_w;

`ifdef VERILATOR
  // Deterministic cycle-accurate DRP responder for Stage 1 Verilator BFM
  logic [15:0] eff_temp_c, eff_vccint_c, eff_vccaux_c, eff_vccbram_c;
  assign eff_temp_c    = sim_inject_en_i ? sim_temp_adc16_i    : SYSMON_ADC16_IDLE_31C;
  assign eff_vccint_c  = sim_inject_en_i ? sim_vccint_adc16_i  : SYSMON_ADC16_VCCINT_0V85;
  assign eff_vccaux_c  = sim_inject_en_i ? sim_vccaux_adc16_i  : SYSMON_ADC16_VCCAUX_1V80;
  assign eff_vccbram_c = sim_inject_en_i ? sim_vccbram_adc16_i : SYSMON_ADC16_VCCBRAM_0V85;

  logic        sim_drdy_q;
  logic [15:0] sim_do_q;
  logic [15:0] sim_max_temp_q;

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      sim_drdy_q     <= 1'b0;
      sim_do_q       <= 16'd0;
      sim_max_temp_q <= SYSMON_ADC16_IDLE_31C;
    end else begin
      if (eff_temp_c > sim_max_temp_q) begin
        sim_max_temp_q <= eff_temp_c;
      end
      sim_drdy_q <= drp_den_q;
      if (drp_den_q) begin
        unique case (drp_daddr_q)
          8'h00:   sim_do_q <= eff_temp_c;
          8'h01:   sim_do_q <= eff_vccint_c;
          8'h02:   sim_do_q <= eff_vccaux_c;
          8'h06:   sim_do_q <= eff_vccbram_c;
          8'h20:   sim_do_q <= sim_max_temp_q;
          default: sim_do_q <= 16'd0;
        endcase
      end
    end
  end

  assign drp_do_w     = sim_do_q;
  assign drp_drdy_w   = sim_drdy_q;
  assign sysmon_ot_w  = (sim_inject_en_i && sim_ot_i) || (eff_temp_c >= 16'hBC90);
  assign sysmon_alm_w = {15'd0, (eff_temp_c >= SYSMON_ADC16_SOFT_85C)};
  assign sysmon_eoc_w = 1'b1;

`else
  // Real UltraScale+ SYSMONE4 Hard Block (verified with Vivado 2026.2 sysmon_wiz)
  /* verilator lint_off PINMISSING */
  logic        unused_sysmon_busy_w, unused_sysmon_eos_w, unused_sysmon_jtagbusy_w;
  logic        unused_sysmon_jtaglocked_w, unused_sysmon_jtagmodified_w;
  logic [5:0]  unused_sysmon_channel_w;
  logic [15:0] unused_sysmon_muxaddr_w;
  logic [7:0]  unused_sysmon_i2c_sclk_ts_w, unused_sysmon_i2c_sda_ts_w;

  SYSMONE4 #(
      .COMMON_N_SOURCE (16'hFFFF),
      .INIT_40         (16'h0000),
      .INIT_41         (16'h2F9C), // Continuous sequencer mode, OT & Temp alarms active
      .INIT_42         (16'h0A00), // ADCCLK = DCLK / 10 (2.5 MHz @ 25 MHz DCLK; 5.0 MHz @ 50 MHz DCLK)
      .INIT_43         (16'h200F),
      .INIT_44         (16'h0000),
      .INIT_45         (16'hE200),
      .INIT_46         (16'h0000),
      .INIT_47         (16'h0000),
      .INIT_48         (16'h4F01), // Sequencer: Temp + VCCINT + VCCAUX + VCCBRAM + Calib
      .INIT_49         (16'h0000),
      .INIT_4A         (16'h4700), // 16-sample averaging on Temp/VCC channels
      .INIT_4B         (16'h0000),
      .INIT_4C         (16'h0000),
      .INIT_4D         (16'h0000),
      .INIT_4E         (16'h0000),
      .INIT_4F         (16'h0000),
      .INIT_50         (16'hB794), // User Temp Alarm Trigger = 85.0 C
      .INIT_51         (16'h4E81),
      .INIT_52         (16'hA147),
      .INIT_53         (16'hBC93), // Hardware OT Upper = 95.0 C + Automatic OT Shutdown ([3:0]=4'h3)
      .INIT_54         (16'hB28C), // User Temp Alarm Reset   = 75.0 C
      .INIT_55         (16'h4963),
      .INIT_56         (16'h9555),
      .INIT_57         (16'hB00A), // Hardware OT Lower Reset = 70.0 C
      .INIT_58         (16'h4E81),
      .INIT_5C         (16'h4963),
      .SIM_DEVICE      ("ULTRASCALE_PLUS")
  ) u_sysmone4 (
      .ALM          (sysmon_alm_w),
      .OT           (sysmon_ot_w),
      .DO           (drp_do_w),
      .DRDY         (drp_drdy_w),
      .BUSY         (unused_sysmon_busy_w),
      .CHANNEL      (unused_sysmon_channel_w),
      .EOC          (sysmon_eoc_w),
      .EOS          (unused_sysmon_eos_w),
      .JTAGBUSY     (unused_sysmon_jtagbusy_w),
      .JTAGLOCKED   (unused_sysmon_jtaglocked_w),
      .JTAGMODIFIED (unused_sysmon_jtagmodified_w),
      .MUXADDR      (unused_sysmon_muxaddr_w),
      .I2C_SCLK_TS  (unused_sysmon_i2c_sclk_ts_w),
      .I2C_SDA_TS   (unused_sysmon_i2c_sda_ts_w),
      .CONVST       (1'b0),
      .CONVSTCLK    (1'b0),
      .DADDR        (drp_daddr_q),
      .DCLK         (clk_i),
      .DEN          (drp_den_q),
      .DI           (16'd0),
      .DWE          (1'b0),
      .RESET        (rst_i),
      .VAUXN        (16'd0),
      .VAUXP        (16'd0),
      .VN           (1'b0),
      .VP           (1'b0),
      .I2C_SCLK     (1'b0),
      .I2C_SDA      (1'b0)
  );
  /* verilator lint_on PINMISSING */
`endif

  // --------------------------------------------------------------------------
  // 2. Autonomous DRP Polling Sequencer (0x00, 0x01, 0x02, 0x06, 0x20)
  // --------------------------------------------------------------------------
  typedef enum logic [1:0] {
    DRP_DELAY = 2'd0,
    DRP_ISSUE = 2'd1,
    DRP_WAIT  = 2'd2
  } drp_state_e;

  drp_state_e  drp_state_q;
  logic [2:0]  poll_idx_q;
  logic [9:0]  poll_wait_q;
  logic [15:0] temp_q, max_temp_q, vccint_q, vccaux_q, vccbram_q;
  logic        first_temp_valid_q;
  logic        eoc_seen_q;

  function automatic logic [7:0] idx_to_daddr(input logic [2:0] idx);
    unique case (idx)
      3'd0:    return 8'h00; // Measured Temp
      3'd1:    return 8'h01; // Measured VCCINT
      3'd2:    return 8'h02; // Measured VCCAUX
      3'd3:    return 8'h06; // Measured VCCBRAM
      default: return 8'h20; // Max Measured Temp
    endcase
  endfunction

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      drp_state_q        <= DRP_DELAY;
      poll_idx_q         <= 3'd0;
      poll_wait_q        <= 10'd0;
      drp_den_q          <= 1'b0;
      drp_daddr_q        <= 8'h00;
      temp_q             <= SYSMON_ADC16_IDLE_31C;
      max_temp_q         <= SYSMON_ADC16_IDLE_31C;
      vccint_q           <= SYSMON_ADC16_VCCINT_0V85;
      vccaux_q           <= SYSMON_ADC16_VCCAUX_1V80;
      vccbram_q          <= SYSMON_ADC16_VCCBRAM_0V85;
      first_temp_valid_q <= 1'b0;
      eoc_seen_q         <= 1'b0;
    end else begin
      drp_den_q <= 1'b0;
      if (sysmon_eoc_w) begin
        eoc_seen_q <= 1'b1;
      end

      unique case (drp_state_q)
        DRP_DELAY: begin
          // Poll every 16 cycles in sim, every 256 cycles (~5 us @ 50 MHz) on FPGA
`ifdef VERILATOR
          if (poll_wait_q >= 10'd8) begin
`else
          if (poll_wait_q >= 10'd255) begin
`endif
            poll_wait_q <= 10'd0;
            drp_state_q <= DRP_ISSUE;
          end else begin
            poll_wait_q <= poll_wait_q + 10'd1;
          end
        end

        DRP_ISSUE: begin
          drp_daddr_q <= idx_to_daddr(poll_idx_q);
          drp_den_q   <= 1'b1;
          drp_state_q <= DRP_WAIT;
          poll_wait_q <= 10'd0;
        end

        DRP_WAIT: begin
          if (drp_drdy_w) begin
            unique case (poll_idx_q)
              3'd0: begin
                temp_q             <= drp_do_w;
                first_temp_valid_q <= 1'b1;
                if (!first_temp_valid_q || (drp_do_w > max_temp_q)) begin
                  max_temp_q <= drp_do_w;
                end
              end
              3'd1:    vccint_q  <= drp_do_w;
              3'd2:    vccaux_q  <= drp_do_w;
              3'd3:    vccbram_q <= drp_do_w;
              default: begin
                if (drp_do_w > max_temp_q) begin
                  max_temp_q <= drp_do_w;
                end
              end
            endcase
            poll_idx_q  <= (poll_idx_q >= 3'd4) ? 3'd0 : (poll_idx_q + 3'd1);
            drp_state_q <= DRP_DELAY;
          end else if (poll_wait_q >= 10'd511) begin
            // Watchdog timeout recovery if JTAG temporarily locks SYSMON DRP
            poll_wait_q <= 10'd0;
            drp_state_q <= DRP_DELAY;
          end else begin
            poll_wait_q <= poll_wait_q + 10'd1;
          end
        end

        default: drp_state_q <= DRP_DELAY;
      endcase
    end
  end

  // --------------------------------------------------------------------------
  // 3. Soft Thermal Protection FSM (Clamped <= 85.0 C, Hysteresis <= 75.0 C)
  // --------------------------------------------------------------------------
  logic [15:0] soft_thresh_q;
  logic        trip_sticky_q;
  logic [7:0]  trip_cnt_q;
  logic [1:0]  ot_sync_q;
  logic [1:0]  alm0_sync_q;

  wire live_over_thresh_c =
      (first_temp_valid_q && (temp_q >= soft_thresh_q)) ||
      alm0_sync_q[1] ||
      ot_sync_q[1];

  wire cooled_below_hyst_c =
      first_temp_valid_q &&
      (temp_q <= SYSMON_ADC16_CLEAR_75C) &&
      (temp_q < soft_thresh_q) &&
      !alm0_sync_q[1] &&
      !ot_sync_q[1];

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      soft_thresh_q <= SYSMON_ADC16_SOFT_85C;
      trip_sticky_q <= 1'b0;
      trip_cnt_q    <= 8'd0;
      ot_sync_q     <= 2'b00;
      alm0_sync_q   <= 2'b00;
    end else begin
      ot_sync_q   <= {ot_sync_q[0],   sysmon_ot_w};
      alm0_sync_q <= {alm0_sync_q[0], sysmon_alm_w[0]};

      // Software may lower soft threshold for testing, NEVER raise > 85.0 C!
      if (cfg_thresh_we_i) begin
        if (cfg_thresh_adc16_i > SYSMON_ADC16_SOFT_85C) begin
          soft_thresh_q <= SYSMON_ADC16_SOFT_85C;
        end else if (cfg_thresh_adc16_i < 16'h9000) begin
          soft_thresh_q <= 16'h9000; // Clamp floor ~6 C to prevent bogus 0 writes
        end else begin
          soft_thresh_q <= cfg_thresh_adc16_i;
        end
      end

      if (live_over_thresh_c) begin
        if (!trip_sticky_q) begin
          trip_sticky_q <= 1'b1;
          if (trip_cnt_q != 8'hFF) begin
            trip_cnt_q <= trip_cnt_q + 8'd1;
          end
        end
      end else if (ack_clear_i && cooled_below_hyst_c) begin
        trip_sticky_q <= 1'b0;
      end
    end
  end

  wire guard_active_c = live_over_thresh_c || trip_sticky_q;

  assign thermal_halt_o        = guard_active_c;
  assign thermal_rst_o         = guard_active_c;
  assign thermal_trip_sticky_o = trip_sticky_q;
  assign thermal_irq_o         = trip_sticky_q;

  assign temp_adc16_o          = temp_q;
  assign max_temp_adc16_o      = max_temp_q;
  assign vccint_adc16_o        = vccint_q;
  assign vccaux_adc16_o        = vccaux_q;
  assign vccbram_adc16_o       = vccbram_q;
  assign soft_thresh_adc16_o   = soft_thresh_q;
  assign user_temp_alarm_o     = live_over_thresh_c;
  assign ot_alarm_o            = ot_sync_q[1];
  assign eoc_seen_o            = eoc_seen_q;
  assign trip_count_o          = trip_cnt_q;

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_alm_hi_w = |sysmon_alm_w[15:1];
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : vcu_sysmon_guard

`default_nettype wire
`endif // VCU_SYSMON_GUARD_SV_
