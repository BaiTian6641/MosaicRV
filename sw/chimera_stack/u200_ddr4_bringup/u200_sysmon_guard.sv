// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sw/chimera_stack/u200_ddr4_bringup/u200_sysmon_guard.sv
// Mandatory UltraScale+ SYSMONE4 3-Layer Thermal Protection Guard + AXI4-Lite
// Live Telemetry & Control Register Block for Xilinx Alveo U200 / VCU1525
// (`xcu200-fsgd2104-2-e`).
//
// Protection Layers:
//   Layer 1 -- Hard Silicon Over-Temperature Shutdown (OT <= 95.0 C):
//     SYSMONE4 primitive with INIT_53 = 16'hBC93 (95.0 C OT_UPPER, [3:0]=4'h3
//     automatic shutdown) and INIT_57 = 16'hB00A (70.0 C OT_LOWER reset),
//     paired with XDC `BITSTREAM.CONFIG.OVERTEMPSHUTDOWN Enable`.
//   Layer 2 -- Soft Hardware Thermal Guard (>= 85.0 C, clamped <= 85.0 C):
//     Autonomous DRP poller reading TEMP (0x00), VCCINT (0x01), VCCAUX (0x02),
//     VCCBRAM (0x06), MAX_TEMP (0x20), plus ALM[0] & OT pins. If live temp
//     reaches >= soft_thresh_q (default/max 85.0 C = 16'hB794) or OT asserts:
//       - Immediately asserts `thermal_halt_o` (gates DUT BUFGCE clock)
//       - Immediately asserts `thermal_rst_o`  (holds DUT in reset)
//       - Latches `thermal_trip_sticky_o` + increments `trip_count_o`
//       - Raises `thermal_irq_o`
//     Sticky trip clears ONLY after live temp cools <= 75.0 C (16'hB28C) AND
//     host writes explicit acknowledgement key 32'h5448_4D43 ("THMC") to 0x24.
//   Layer 3 -- AXI4-Lite Telemetry Register Map (accessible via PCIe BAR0 AND
//     co-resident JTAG-AXI at 0x0000_0000..0x0000_FFFF):
//     0x00 RO : MAGIC         = 32'h5532_3030 ("U200")
//     0x04 RO : VERSION       = 32'h0003_0100 (W4 v3.1.0)
//     0x08 RO : STATUS        = {trip_count[7:0], 14'd0, sw_dut_halt, sw_dut_rst,
//                                eoc_seen, ot_alarm, user_temp_alarm,
//                                thermal_trip_sticky, thermal_halt,
//                                mmcm_locked, ddr4_calib_done, pcie_lnk_up}
//     0x0C RO : TEMP_ADC16    = {max_temp_adc16[15:0], temp_adc16[15:0]}
//     0x10 RO : VCCINT_AUX    = {vccaux_adc16[15:0],   vccint_adc16[15:0]}
//     0x14 RO : VCCBRAM_THR   = {soft_thresh[15:0],    vccbram_adc16[15:0]}
//     0x18 RO : OT_CFG_RO     = {16'hB00A, 16'hBC93} (OT_LOWER, OT_UPPER)
//     0x20 WO : SOFT_THRESH_W = write {16'h5448 ("TH"), new_thresh[15:0]}
//                               (clamped strictly <= 16'hB794 [85.0 C]!;
//                                read back active soft_thresh at 0x14[31:16])
//     0x24 WO : THERMAL_ACK   = write 32'h5448_4D43 ("THMC") to clear sticky trip
//     0x28 RW : DUT_CTRL      = [0]=sw_dut_rst (reset 1), [1]=sw_dut_halt (reset 0)
// ============================================================================

`ifndef U200_SYSMON_GUARD_SV_
`define U200_SYSMON_GUARD_SV_

`default_nettype none

module u200_sysmon_guard (
    input  logic        clk_i,
    input  logic        rst_i,

    // Board / Link Status Inputs
    input  logic        pcie_lnk_up_i,
    input  logic        ddr4_calib_done_i,
    input  logic        mmcm_locked_i,

    // AXI4-Lite 32-bit Slave Interface (PCIe BAR0 + JTAG-AXI Control)
    input  logic [31:0] s_axil_awaddr_i,
    input  logic        s_axil_awvalid_i,
    output logic        s_axil_awready_o,
    input  logic [31:0] s_axil_wdata_i,
    input  logic [3:0]  s_axil_wstrb_i,
    input  logic        s_axil_wvalid_i,
    output logic        s_axil_wready_o,
    output logic [1:0]  s_axil_bresp_o,
    output logic        s_axil_bvalid_o,
    input  logic        s_axil_bready_i,

    input  logic [31:0] s_axil_araddr_i,
    input  logic        s_axil_arvalid_i,
    output logic        s_axil_arready_o,
    output logic [31:0] s_axil_rdata_o,
    output logic [1:0]  s_axil_rresp_o,
    output logic        s_axil_rvalid_o,
    input  logic        s_axil_rready_i,

    // Mandatory Hardware Thermal Protection & DUT Control Outputs
    output logic        thermal_halt_o,
    output logic        thermal_rst_o,
    output logic        thermal_trip_sticky_o,
    output logic        thermal_irq_o,
    output logic        dut_clk_en_o,
    output logic        dut_rst_o
);

  // UG580 Eq. 2-12 UltraScale+ SYSMONE4 ADC16 Constants
  localparam logic [31:0] REG_MAGIC              = 32'h5532_3030; // "U200"
  localparam logic [31:0] REG_VERSION            = 32'h0003_0100; // W4 v3.1.0
  localparam logic [31:0] THERMAL_ACK_KEY        = 32'h5448_4D43; // "THMC"
  localparam logic [15:0] THERMAL_CFG_KEY        = 16'h5448;      // "TH"
  localparam logic [15:0] SYSMON_ADC16_IDLE_31C  = 16'h9C72;
  localparam logic [15:0] SYSMON_ADC16_OT_70C    = 16'hB00A;
  localparam logic [15:0] SYSMON_ADC16_CLEAR_75C = 16'hB28C;
  localparam logic [15:0] SYSMON_ADC16_SOFT_85C  = 16'hB794;
  localparam logic [15:0] SYSMON_INIT53_OT_95C   = 16'hBC93;
  localparam logic [15:0] SYSMON_ADC16_VCCINT    = 16'h4888;      // ~0.85 V
  localparam logic [15:0] SYSMON_ADC16_VCCAUX    = 16'h9999;      // ~1.80 V
  localparam logic [15:0] SYSMON_ADC16_VCCBRAM   = 16'h4888;      // ~0.85 V

  // --------------------------------------------------------------------------
  // 1. Real UltraScale+ SYSMONE4 Hard Block (Vivado) / Deterministic Lint Stub
  // --------------------------------------------------------------------------
  logic [15:0] drp_do_w;
  logic        drp_drdy_w;
  logic        drp_den_q;
  logic [7:0]  drp_daddr_q;
  logic [15:0] sysmon_alm_w;
  logic        sysmon_ot_w;
  logic        sysmon_eoc_w;

  /* verilator lint_off UNUSEDSIGNAL */
  logic        unused_busy_w, unused_eos_w, unused_jtagbusy_w;
  logic        unused_jtaglocked_w, unused_jtagmodified_w;
  logic [5:0]  unused_channel_w;
  logic [4:0]  unused_muxaddr_w;
  logic        unused_i2c_sclk_ts_w, unused_i2c_sda_ts_w;
  /* verilator lint_on UNUSEDSIGNAL */

  SYSMONE4 #(
      .COMMON_N_SOURCE (16'hFFFF),
      .INIT_40         (16'h0000),
      .INIT_41         (16'h2F9C), // Continuous sequencer, OT & Temp alarms active
      .INIT_42         (16'h0A00), // ADCCLK = DCLK / 10 (5.0 MHz @ 50 MHz DCLK)
      .INIT_43         (16'h200F),
      .INIT_44         (16'h0000),
      .INIT_45         (16'hE200),
      .INIT_46         (16'h0000),
      .INIT_47         (16'h0000),
      .INIT_48         (16'h4F01), // Sequencer: Temp + VCCINT + VCCAUX + VCCBRAM + Calib
      .INIT_49         (16'h0000),
      .INIT_4A         (16'h4700), // 16-sample averaging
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
      .BUSY         (unused_busy_w),
      .CHANNEL      (unused_channel_w),
      .EOC          (sysmon_eoc_w),
      .EOS          (unused_eos_w),
      .JTAGBUSY     (unused_jtagbusy_w),
      .JTAGLOCKED   (unused_jtaglocked_w),
      .JTAGMODIFIED (unused_jtagmodified_w),
      .MUXADDR      (unused_muxaddr_w),
      .I2C_SCLK_TS  (unused_i2c_sclk_ts_w),
      .I2C_SDA_TS   (unused_i2c_sda_ts_w),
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

  // --------------------------------------------------------------------------
  // 2. Autonomous DRP Telemetry Poller (0x00, 0x01, 0x02, 0x06, 0x20)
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
      3'd0:    return 8'h00; // Die Temp
      3'd1:    return 8'h01; // VCCINT
      3'd2:    return 8'h02; // VCCAUX
      3'd3:    return 8'h06; // VCCBRAM
      default: return 8'h20; // Max Die Temp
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
      vccint_q           <= SYSMON_ADC16_VCCINT;
      vccaux_q           <= SYSMON_ADC16_VCCAUX;
      vccbram_q          <= SYSMON_ADC16_VCCBRAM;
      first_temp_valid_q <= 1'b0;
      eoc_seen_q         <= 1'b0;
    end else begin
      drp_den_q <= 1'b0;
      if (sysmon_eoc_w) begin
        eoc_seen_q <= 1'b1;
      end
      unique case (drp_state_q)
        DRP_DELAY: begin
          if (poll_wait_q >= 10'd255) begin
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
  // 3. Soft Thermal Protection FSM (>= 85.0 C trip, <= 75.0 C clear hysteresis)
  // --------------------------------------------------------------------------
  logic [15:0] soft_thresh_q;
  logic        trip_sticky_q;
  logic [7:0]  trip_cnt_q;
  logic [1:0]  ot_sync_q;
  logic [1:0]  alm0_sync_q;
  logic        sw_dut_rst_q;
  logic        sw_dut_halt_q;

  logic        cfg_thresh_we_c;
  logic [15:0] cfg_thresh_val_c;
  logic        ack_clear_c;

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

      // Software may lower soft trip threshold for testing, NEVER raise > 85.0 C!
      if (cfg_thresh_we_c) begin
        if (cfg_thresh_val_c > SYSMON_ADC16_SOFT_85C) begin
          soft_thresh_q <= SYSMON_ADC16_SOFT_85C;
        end else if (cfg_thresh_val_c < 16'h9000) begin
          soft_thresh_q <= 16'h9000;
        end else begin
          soft_thresh_q <= cfg_thresh_val_c;
        end
      end

      if (live_over_thresh_c) begin
        if (!trip_sticky_q) begin
          trip_sticky_q <= 1'b1;
          if (trip_cnt_q != 8'hFF) begin
            trip_cnt_q <= trip_cnt_q + 8'd1;
          end
        end
      end else if (ack_clear_c && cooled_below_hyst_c) begin
        trip_sticky_q <= 1'b0;
      end
    end
  end

  wire guard_active_c = live_over_thresh_c || trip_sticky_q;

  assign thermal_halt_o        = guard_active_c;
  assign thermal_rst_o         = guard_active_c;
  assign thermal_trip_sticky_o = trip_sticky_q;
  assign thermal_irq_o         = trip_sticky_q;
  assign dut_clk_en_o          = !guard_active_c && !sw_dut_halt_q;
  assign dut_rst_o             = rst_i || guard_active_c || sw_dut_rst_q;

  // --------------------------------------------------------------------------
  // 4. AXI4-Lite 32-bit Telemetry & Control Slave
  // --------------------------------------------------------------------------
  logic        aw_seen_q, w_seen_q;
  logic [7:0]  aw_addr_q;
  logic [31:0] w_data_q;
  logic [3:0]  w_strb_q;
  logic        bvalid_q;
  logic        rvalid_q;
  logic [31:0] rdata_q;

  assign s_axil_awready_o = !aw_seen_q && !bvalid_q;
  assign s_axil_wready_o  = !w_seen_q  && !bvalid_q;
  assign s_axil_bvalid_o  = bvalid_q;
  assign s_axil_bresp_o   = 2'b00; // OKAY

  assign s_axil_arready_o = !rvalid_q;
  assign s_axil_rvalid_o  = rvalid_q;
  assign s_axil_rdata_o   = rdata_q;
  assign s_axil_rresp_o   = 2'b00; // OKAY

  wire wr_fire_c = (aw_seen_q || (s_axil_awvalid_i && s_axil_awready_o)) &&
                   (w_seen_q  || (s_axil_wvalid_i  && s_axil_wready_o))  &&
                   !bvalid_q;
  wire [7:0]  wr_addr_c = aw_seen_q ? aw_addr_q : s_axil_awaddr_i[7:0];
  wire [31:0] wr_data_c = w_seen_q  ? w_data_q  : s_axil_wdata_i;
  wire [3:0]  wr_strb_c = w_seen_q  ? w_strb_q  : s_axil_wstrb_i;

  always_comb begin
    cfg_thresh_we_c  = 1'b0;
    cfg_thresh_val_c = 16'd0;
    ack_clear_c      = 1'b0;
    if (wr_fire_c && (&wr_strb_c)) begin
      if ((wr_addr_c == 8'h20) && (wr_data_c[31:16] == THERMAL_CFG_KEY)) begin
        cfg_thresh_we_c  = 1'b1;
        cfg_thresh_val_c = wr_data_c[15:0];
      end else if ((wr_addr_c == 8'h24) && (wr_data_c == THERMAL_ACK_KEY)) begin
        ack_clear_c = 1'b1;
      end
    end
  end

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      aw_seen_q     <= 1'b0;
      w_seen_q      <= 1'b0;
      aw_addr_q     <= 8'd0;
      w_data_q      <= 32'd0;
      w_strb_q      <= 4'd0;
      bvalid_q      <= 1'b0;
      rvalid_q      <= 1'b0;
      rdata_q       <= 32'd0;
      sw_dut_rst_q  <= 1'b1; // Hold DUT in reset until host loads ELF/kernel
      sw_dut_halt_q <= 1'b0;
    end else begin
      if (s_axil_awvalid_i && s_axil_awready_o && !wr_fire_c) begin
        aw_seen_q <= 1'b1;
        aw_addr_q <= s_axil_awaddr_i[7:0];
      end
      if (s_axil_wvalid_i && s_axil_wready_o && !wr_fire_c) begin
        w_seen_q <= 1'b1;
        w_data_q <= s_axil_wdata_i;
        w_strb_q <= s_axil_wstrb_i;
      end
      if (wr_fire_c) begin
        aw_seen_q <= 1'b0;
        w_seen_q  <= 1'b0;
        bvalid_q  <= 1'b1;
        if ((wr_addr_c == 8'h28) && wr_strb_c[0]) begin
          sw_dut_rst_q  <= wr_data_c[0];
          sw_dut_halt_q <= wr_data_c[1];
        end
      end else if (bvalid_q && s_axil_bready_i) begin
        bvalid_q <= 1'b0;
      end

      if (s_axil_arvalid_i && s_axil_arready_o) begin
        rvalid_q <= 1'b1;
        unique case (s_axil_araddr_i[7:0])
          8'h00: rdata_q <= REG_MAGIC;
          8'h04: rdata_q <= REG_VERSION;
          8'h08: rdata_q <= {trip_cnt_q, 14'd0, sw_dut_halt_q, sw_dut_rst_q,
                             eoc_seen_q, ot_sync_q[1], live_over_thresh_c,
                             trip_sticky_q, guard_active_c,
                             mmcm_locked_i, ddr4_calib_done_i, pcie_lnk_up_i};
          8'h0C: rdata_q <= {max_temp_q, temp_q};
          8'h10: rdata_q <= {vccaux_q,   vccint_q};
          8'h14: rdata_q <= {soft_thresh_q, vccbram_q};
          8'h18: rdata_q <= {SYSMON_ADC16_OT_70C, SYSMON_INIT53_OT_95C};
          8'h28: rdata_q <= {30'd0, sw_dut_halt_q, sw_dut_rst_q};
          default: rdata_q <= 32'd0;
        endcase
      end else if (rvalid_q && s_axil_rready_i) begin
        rvalid_q <= 1'b0;
      end
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_hi_bits_w = (|sysmon_alm_w[15:1]) ^ (^s_axil_awaddr_i[31:8]) ^
                          (^s_axil_araddr_i[31:8]);
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : u200_sysmon_guard

`default_nettype wire
`endif // U200_SYSMON_GUARD_SV_
