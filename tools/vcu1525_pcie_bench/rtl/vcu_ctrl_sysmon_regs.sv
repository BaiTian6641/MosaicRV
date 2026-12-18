// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// vcu_ctrl_sysmon_regs.sv -- Control, DUT Execution/Single-Step, SYSMON4 Live
// Telemetry, 64-Bit Shadowed PMUs, Driverless Indirect Memory Window, and
// 1024-Entry BRAM Circular PC/AXI Trace Capture (`0x0000_0000 .. 0x0000_7FFF`).
//
// Register Map (`0x0000_0000 .. 0x0000_7FFF`):
//   0x0000 MAGIC               (R) : 0x5643_5531 ("VCU1")
//   0x0004 VERSION             (R) : 0x0001_0056 (v1.56)
//   0x0008 BOARD_ID_LO         (R) : 0x3135_3235 ("1525")
//   0x000C BOARD_ID_HI         (R) : 0x5643_555F ("VCU_")
//   0x0010 DUT_ID_LO           (R) : 0x5F56_3536 ("_V56")
//   0x0014 DUT_ID_HI           (R) : 0x5731_3530 ("W150")
//   0x0018 CLK_HZ              (R) : Platform clock frequency in Hz
//   0x001C CAPABILITIES        (R) : {8'd0, 8'(FLASH_MB+PSRAM_MB), 8'(RAM_MB), 8'h3F}
//   0x0020 DUT_CTRL            (RW): [0]=soft_rst (default 1), [1]=run_en (default 0),
//                                    [2]=uart_fast_mode (default 1), [3]=boot_from_ram,
//                                    [8]=W1P clear_pmu, [9]=W1P xip_flush
//   0x0024 DUT_STATUS          (R) : [0]=eff_dut_rst, [1]=eff_dut_clk_en, [2]=step_busy,
//                                    [3]=thermal_halt, [4]=thermal_trip_sticky,
//                                    [5]=ot_alarm, [6]=chim_guest_active,
//                                    [7]=xip_flush_busy, [10:8]=chim_pack_state,
//                                    [16]=uart_tx_avail, [17]=dma_busy, [18]=dma_done
//   0x0028 DUT_STEP            (RW): W: N-cycle burst single-step (when run_en==0);
//                                    R: remaining step cycles
//   0x002C MEM_LAT_CFG         (RW): [4:0]=ram_lat (0..31), [13:8]=flash_lat (0..63),
//                                    [21:16]=psram_lat (0..63)
//   0x0030 SYSMON_TEMP_RAW     (R) : [15:0]=temp_adc16, [31:16]=max_temp_adc16
//   0x0034 SYSMON_TEMP_MC      (R) : Signed 32-bit live temp in millidegrees C
//   0x0038 SYSMON_VCC_RAW      (R) : [15:0]=vccint_adc16, [31:16]=vccaux_adc16
//   0x003C SYSMON_VBRAM_MV     (R) : [15:0]=vccbram_adc16, [31:16]=vccint_mv
//   0x0040 THERMAL_STATUS      (R) : [15:0]=soft_thresh_adc16, [16]=user_temp_alarm,
//                                    [17]=ot_alarm, [18]=trip_sticky, [19]=eoc_seen,
//                                    [31:24]=trip_count
//   0x0044 THERMAL_ACK_CFG     (W) : 0x5448_4D43 ("THMC") clears sticky trip (when <=75C);
//                                    {16'h5448, adc16} sets soft threshold (clamped <=85C)
//   0x0048..0x00DF             (R) : 64-bit Telemetry Pairs (LO read latches HI!)
//   0x0100..0x010C             (RW): Driverless Indirect Bulk Memory Window
//   0x0200 TRACE_CTRL          (RW): [0]=en, [1]=W1P clear, [3:2]=mode, [4]=stop_on_wrap
//   0x0204 TRACE_STATUS        (R) : [9:0]=wr_ptr, [10]=wrapped, [26:16]=count
//   0x4000..0x5FFF             (R) : 1024 x 64b Trace Word 0 ({mcycle[15:0], pc[47:0]})
//   0x6000..0x7FFF             (R) : 1024 x 64b Trace Word 1 ({flags[15:0], axi_pa[47:0]})
// ============================================================================

`ifndef VCU_CTRL_SYSMON_REGS_SV_
`define VCU_CTRL_SYSMON_REGS_SV_

`default_nettype none

module vcu_ctrl_sysmon_regs
  import vcu_bench_pkg::*;
#(
    parameter int unsigned CLK_HZ      = 25_000_000,
    parameter int unsigned MAIN_RAM_MB = 4,
    parameter int unsigned STORAGE_MB  = 2,
    parameter logic [31:0] DUT_ID_LO   = 32'h5F56_3536, // "_V56"
    parameter logic [31:0] DUT_ID_HI   = 32'h5731_3530  // "W150"
) (
    input  logic        clk_i,
    input  logic        rst_i,

    // Control BAR Slice (`0x0000_0000 .. 0x0000_7FFF`, 1-cycle latency for BRAM trace)
    input  logic        reg_req_i,
    input  logic        reg_we_i,
    input  logic [14:0] reg_addr_i,
    input  logic [31:0] reg_wdata_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [3:0]  reg_wstrb_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic        reg_rvalid_o,
    output logic [31:0] reg_rdata_o,

    // SYSMON4 Guard Interface
    input  logic        thermal_halt_i,
    input  logic        thermal_rst_i,
    input  logic        thermal_trip_sticky_i,
    input  logic [15:0] temp_adc16_i,
    input  logic [15:0] max_temp_adc16_i,
    input  logic [15:0] vccint_adc16_i,
    input  logic [15:0] vccaux_adc16_i,
    input  logic [15:0] vccbram_adc16_i,
    input  logic [15:0] soft_thresh_adc16_i,
    input  logic        user_temp_alarm_i,
    input  logic        ot_alarm_i,
    input  logic        eoc_seen_i,
    input  logic [7:0]  trip_count_i,
    output logic        cfg_thresh_we_o,
    output logic [15:0] cfg_thresh_adc16_o,
    output logic        thermal_ack_clear_o,

    // DUT Execution & Memory Controls
    input  logic        gpio_soft_rst_i,
    output logic        dut_rst_o,
    output logic        dut_clk_en_o,
    output logic        uart_fast_mode_o,
    output logic        boot_from_ram_o,
    output logic        clear_pmu_pulse_o,
    output logic        xip_flush_pulse_o,
    output logic [4:0]  ram_lat_cyc_o,
    output logic [5:0]  flash_lat_cyc_o,
    output logic [5:0]  psram_lat_cyc_o,

    // Live DUT & Platform Telemetry Inputs
    input  logic        uart_tx_avail_i,
    input  logic        dma_inj_busy_i,
    input  logic        dma_inj_done_i,
    input  logic        chim_guest_active_i,
    input  logic [2:0]  chim_pack_state_i,
    input  logic        xip_flush_busy_i,
    input  logic [63:0] arch_pc_i,
    input  logic [63:0] mcycle_i,
    input  logic [63:0] minstret_i,
    input  logic [63:0] l0_hits_i,
    input  logic [63:0] l0_misses_i,
    input  logic [63:0] l1d_hits_i,
    input  logic [63:0] l1d_misses_i,
    input  logic [63:0] ic_hits_i,
    input  logic [63:0] ic_misses_i,
    input  logic [63:0] mmu_hits_i,
    input  logic [63:0] mmu_walks_i,
    input  logic [63:0] xip_hits_i,
    input  logic [63:0] xip_misses_i,
    input  logic [63:0] xip_psram_wb_i,
    input  logic [63:0] snoop_invs_i,
    input  logic [63:0] hub_snoops_i,
    input  logic [63:0] ram_rd_txns_i,
    input  logic [63:0] ram_wr_txns_i,

    // Bus Trace Tap Signals
    input  logic        trace_m0_ar_i,
    input  logic        trace_m1_ar_i,
    input  logic        trace_m1_aw_i,
    input  logic        trace_m3_aw_i,
    input  logic        trace_snoop_i,
    input  logic [63:0] trace_axi_pa_i,

    // Driverless Indirect Bulk Memory Window Master
    output logic        ind_req_valid_o,
    output logic        ind_req_we_o,
    output logic [31:0] ind_req_addr_o,
    output logic [63:0] ind_req_wdata_o,
    input  logic        ind_rsp_valid_i,
    input  logic        ind_rsp_err_i,
    input  logic [63:0] ind_rsp_rdata_i
);

  // --------------------------------------------------------------------------
  // 1. DUT Execution Control, Clock Gate & Exact N-Cycle Single-Stepper
  // --------------------------------------------------------------------------
  logic        soft_rst_q;
  logic        run_en_q;
  logic        uart_fast_q;
  logic        boot_ram_q;
  logic        clr_pmu_q;
  logic        xip_flush_q;
  logic [3:0]  gpio_rst_stretch_q;
  logic [31:0] step_rem_q;

  logic [4:0]  ram_lat_q;
  logic [5:0]  flash_lat_q;
  logic [5:0]  psram_lat_q;

  logic [63:0] uptime_cyc_q;
  logic [31:0] shadow_hi_q;

  // Effective clock-enable & reset (thermal guard overrides EVERYTHING!)
  wire step_active_c = (step_rem_q != 32'd0);
  wire eff_clk_en_c  = !thermal_halt_i && (run_en_q || step_active_c || (gpio_rst_stretch_q != 4'd0));
  wire eff_dut_rst_c = thermal_rst_i || soft_rst_q || (gpio_rst_stretch_q != 4'd0);

  assign dut_rst_o         = eff_dut_rst_c;
  assign dut_clk_en_o      = eff_clk_en_c;
  assign uart_fast_mode_o  = uart_fast_q;
  assign boot_from_ram_o   = boot_ram_q;
  assign clear_pmu_pulse_o = clr_pmu_q;
  assign xip_flush_pulse_o = xip_flush_q;
  assign ram_lat_cyc_o     = ram_lat_q;
  assign flash_lat_cyc_o   = flash_lat_q;
  assign psram_lat_cyc_o   = psram_lat_q;

  // --------------------------------------------------------------------------
  // 2. Indirect Memory Window State (BAR0-only driverless fallback)
  // --------------------------------------------------------------------------
  logic [31:0] ind_addr_q;
  logic        ind_auto_inc_q;
  logic        ind_busy_q;
  logic        ind_err_q;
  logic [63:0] ind_data_q;
  logic        ind_req_v_q;
  logic        ind_req_we_q;

  assign ind_req_valid_o = ind_req_v_q;
  assign ind_req_we_o    = ind_req_we_q;
  assign ind_req_addr_o  = ind_addr_q;
  assign ind_req_wdata_o = ind_data_q;

  // --------------------------------------------------------------------------
  // 3. 1024-Entry BRAM Circular PC & AXI Bus Trace Ring Buffer
  // --------------------------------------------------------------------------
  (* ram_style = "block" *)
  logic [63:0] trace_w0_mem_q [0:1023];
  (* ram_style = "block" *)
  logic [63:0] trace_w1_mem_q [0:1023];

  logic [63:0] trace_w0_rd_q, trace_w1_rd_q;
  logic        trace_en_q;
  logic [1:0]  trace_mode_q;
  logic        trace_stop_wrap_q;
  logic [9:0]  trace_wr_ptr_q;
  logic        trace_wrapped_q;
  logic [10:0] trace_cnt_q;
  logic [63:0] prev_pc_q;

  wire axi_any_ev_c = trace_m0_ar_i || trace_m1_ar_i || trace_m1_aw_i || trace_m3_aw_i || trace_snoop_i;
  logic trace_sample_c;
  always_comb begin
    if (!trace_en_q || !eff_clk_en_c || (trace_stop_wrap_q && trace_wrapped_q)) begin
      trace_sample_c = 1'b0;
    end else begin
      unique case (trace_mode_q)
        2'd0:    trace_sample_c = (!eff_dut_rst_c && (arch_pc_i != prev_pc_q)) || trace_snoop_i;
        2'd1:    trace_sample_c = !eff_dut_rst_c;
        default: trace_sample_c = axi_any_ev_c;
      endcase
    end
  end

  wire [15:0] trace_flags_c = {
      trace_snoop_i, trace_m3_aw_i, trace_m1_aw_i, trace_m1_ar_i,
      trace_m0_ar_i, chim_guest_active_i, eff_dut_rst_c, 9'd0
  };

  always_ff @(posedge clk_i) begin
    if (trace_sample_c) begin
      trace_w0_mem_q[trace_wr_ptr_q] <= {mcycle_i[15:0], arch_pc_i[47:0]};
      trace_w1_mem_q[trace_wr_ptr_q] <= {trace_flags_c, trace_axi_pa_i[47:0]};
    end
    if (reg_req_i && !reg_we_i) begin
      trace_w0_rd_q <= trace_w0_mem_q[reg_addr_i[12:3]];
      trace_w1_rd_q <= trace_w1_mem_q[reg_addr_i[12:3]];
    end
  end

  // --------------------------------------------------------------------------
  // 4. Control Register Writes, Single-Step, Thermal Ack, & Registered Readout
  // --------------------------------------------------------------------------
  logic        rvalid_q;
  logic [31:0] rdata_comb_q;
  logic        rd_is_tw0_q, rd_is_tw1_q, rd_hi_dword_q;

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      soft_rst_q         <= 1'b1; // Start safely halted in reset until host runs
      run_en_q           <= 1'b0;
      uart_fast_q        <= 1'b1;
      boot_ram_q         <= 1'b0;
      clr_pmu_q          <= 1'b0;
      xip_flush_q        <= 1'b0;
      gpio_rst_stretch_q <= 4'd0;
      step_rem_q         <= 32'd0;
      ram_lat_q          <= 5'd0;
      flash_lat_q        <= 6'd2;
      psram_lat_q        <= 6'd2;
      uptime_cyc_q       <= 64'd0;
      shadow_hi_q        <= 32'd0;
      cfg_thresh_we_o    <= 1'b0;
      cfg_thresh_adc16_o <= SYSMON_ADC16_SOFT_85C;
      thermal_ack_clear_o<= 1'b0;
      ind_addr_q         <= 32'h4000_0000;
      ind_auto_inc_q     <= 1'b1;
      ind_busy_q         <= 1'b0;
      ind_err_q          <= 1'b0;
      ind_data_q         <= 64'd0;
      ind_req_v_q        <= 1'b0;
      ind_req_we_q       <= 1'b0;
      trace_en_q         <= 1'b1;
      trace_mode_q       <= 2'd0;
      trace_stop_wrap_q  <= 1'b0;
      trace_wr_ptr_q     <= 10'd0;
      trace_wrapped_q    <= 1'b0;
      trace_cnt_q        <= 11'd0;
      prev_pc_q          <= 64'd0;
      rvalid_q           <= 1'b0;
      rdata_comb_q       <= 32'd0;
      rd_is_tw0_q        <= 1'b0;
      rd_is_tw1_q        <= 1'b0;
      rd_hi_dword_q      <= 1'b0;
    end else begin
      uptime_cyc_q        <= uptime_cyc_q + 64'd1;
      clr_pmu_q           <= 1'b0;
      xip_flush_q         <= 1'b0;
      cfg_thresh_we_o     <= 1'b0;
      thermal_ack_clear_o <= 1'b0;
      ind_req_v_q         <= 1'b0;
      rvalid_q            <= 1'b0;

      if (gpio_soft_rst_i) begin
        gpio_rst_stretch_q <= 4'd8;
      end else if (gpio_rst_stretch_q != 4'd0) begin
        gpio_rst_stretch_q <= gpio_rst_stretch_q - 4'd1;
      end

      // Decrement single-stepper on active un-halted clock cycle
      if (!thermal_halt_i && !run_en_q && (step_rem_q != 32'd0)) begin
        step_rem_q <= step_rem_q - 32'd1;
      end
      if (thermal_halt_i) begin
        step_rem_q <= 32'd0; // Cancel any pending burst step on thermal trip!
      end

      // Indirect window completion
      if (ind_rsp_valid_i) begin
        ind_busy_q <= 1'b0;
        ind_err_q  <= ind_rsp_err_i;
        if (!ind_req_we_q) begin
          ind_data_q <= ind_rsp_rdata_i;
        end
        if (ind_auto_inc_q) begin
          ind_addr_q <= ind_addr_q + 32'd8;
        end
      end

      // Trace pointers
      if (eff_clk_en_c && !eff_dut_rst_c) begin
        prev_pc_q <= arch_pc_i;
      end
      if (trace_sample_c) begin
        trace_wr_ptr_q <= trace_wr_ptr_q + 10'd1;
        if (trace_wr_ptr_q == 10'h3FF) begin
          trace_wrapped_q <= 1'b1;
        end
        if (trace_cnt_q < 11'd1024) begin
          trace_cnt_q <= trace_cnt_q + 11'd1;
        end
      end

      // AXI-Lite Write Decode
      if (reg_req_i && reg_we_i) begin
        unique case (reg_addr_i[14:2])
          13'h0008: begin // 0x0020 DUT_CTRL
            soft_rst_q  <= reg_wdata_i[0];
            run_en_q    <= reg_wdata_i[1];
            uart_fast_q <= reg_wdata_i[2];
            boot_ram_q  <= reg_wdata_i[3];
            clr_pmu_q   <= reg_wdata_i[8];
            xip_flush_q <= reg_wdata_i[9];
          end
          13'h000A: begin // 0x0028 DUT_STEP
            if (!run_en_q && !thermal_halt_i) begin
              step_rem_q <= reg_wdata_i;
            end
          end
          13'h000B: begin // 0x002C MEM_LAT_CFG
            ram_lat_q   <= reg_wdata_i[4:0];
            flash_lat_q <= reg_wdata_i[13:8];
            psram_lat_q <= reg_wdata_i[21:16];
          end
          13'h0011: begin // 0x0044 THERMAL_ACK_CFG
            if (reg_wdata_i == VCU_THERMAL_ACK_KEY) begin
              thermal_ack_clear_o <= 1'b1;
            end else if (reg_wdata_i[31:16] == VCU_THERMAL_CFG_KEY) begin
              cfg_thresh_we_o    <= 1'b1;
              cfg_thresh_adc16_o <= reg_wdata_i[15:0];
            end
          end
          13'h0040: ind_addr_q <= {reg_wdata_i[31:3], 3'b000}; // 0x0100 IND_ADDR
          13'h0041: begin // 0x0104 IND_CTRL
            ind_auto_inc_q <= reg_wdata_i[0];
            if (reg_wdata_i[1] && !ind_busy_q) begin // Trigger 64b read
              ind_busy_q   <= 1'b1;
              ind_err_q    <= 1'b0;
              ind_req_v_q  <= 1'b1;
              ind_req_we_q <= 1'b0;
            end
          end
          13'h0042: ind_data_q[31:0] <= reg_wdata_i; // 0x0108 IND_DATA_LO
          13'h0043: begin // 0x010C IND_DATA_HI -> commits 64b write!
            ind_data_q[63:32] <= reg_wdata_i;
            if (!ind_busy_q) begin
              ind_busy_q   <= 1'b1;
              ind_err_q    <= 1'b0;
              ind_req_v_q  <= 1'b1;
              ind_req_we_q <= 1'b1;
            end
          end
          13'h0080: begin // 0x0200 TRACE_CTRL
            trace_en_q        <= reg_wdata_i[0];
            trace_mode_q      <= reg_wdata_i[3:2];
            trace_stop_wrap_q <= reg_wdata_i[4];
            if (reg_wdata_i[1]) begin
              trace_wr_ptr_q  <= 10'd0;
              trace_wrapped_q <= 1'b0;
              trace_cnt_q     <= 11'd0;
            end
          end
          default: ;
        endcase
      end

      // AXI-Lite Read Decode (1-cycle registered response)
      if (reg_req_i && !reg_we_i) begin
        rvalid_q      <= 1'b1;
        rd_is_tw0_q   <= (reg_addr_i[14:13] == 2'b10); // 0x4000..0x5FFF
        rd_is_tw1_q   <= (reg_addr_i[14:13] == 2'b11); // 0x6000..0x7FFF
        rd_hi_dword_q <= reg_addr_i[2];

        unique case (reg_addr_i[14:2])
          13'h0000: rdata_comb_q <= VCU_BENCH_MAGIC;
          13'h0001: rdata_comb_q <= VCU_BENCH_VERSION;
          13'h0002: rdata_comb_q <= VCU_BOARD_ID_LO;
          13'h0003: rdata_comb_q <= VCU_BOARD_ID_HI;
          13'h0004: rdata_comb_q <= DUT_ID_LO;
          13'h0005: rdata_comb_q <= DUT_ID_HI;
          13'h0006: rdata_comb_q <= 32'(CLK_HZ);
          13'h0007: rdata_comb_q <= {8'd0, 8'(STORAGE_MB), 8'(MAIN_RAM_MB), 8'h3F};
          13'h0008: rdata_comb_q <= {28'd0, boot_ram_q, uart_fast_q, run_en_q, soft_rst_q};
          13'h0009: rdata_comb_q <= {13'd0, dma_inj_done_i, dma_inj_busy_i, uart_tx_avail_i,
                                     5'd0, chim_pack_state_i, xip_flush_busy_i,
                                     chim_guest_active_i, ot_alarm_i, thermal_trip_sticky_i,
                                     thermal_halt_i, step_active_c, eff_clk_en_c, eff_dut_rst_c};
          13'h000A: rdata_comb_q <= step_rem_q;
          13'h000B: rdata_comb_q <= {10'd0, psram_lat_q, 2'd0, flash_lat_q, 3'd0, ram_lat_q};
          13'h000C: rdata_comb_q <= {max_temp_adc16_i, temp_adc16_i};
          13'h000D: rdata_comb_q <= 32'(adc16_to_temp_mc(temp_adc16_i));
          13'h000E: rdata_comb_q <= {vccaux_adc16_i, vccint_adc16_i};
          13'h000F: rdata_comb_q <= {adc16_to_mv(vccint_adc16_i), vccbram_adc16_i};
          13'h0010: rdata_comb_q <= {trip_count_i, 4'd0, eoc_seen_i, thermal_trip_sticky_i,
                                     ot_alarm_i, user_temp_alarm_i, soft_thresh_adc16_i};
          13'h0011: rdata_comb_q <= 32'd0;

          // 64-bit Atomic Shadowed Pairs (reading LO latches HI into shadow_hi_q!)
          13'h0012: begin rdata_comb_q <= arch_pc_i[31:0];      shadow_hi_q <= arch_pc_i[63:32];      end
          13'h0013: rdata_comb_q <= shadow_hi_q;
          13'h0014: begin rdata_comb_q <= mcycle_i[31:0];       shadow_hi_q <= mcycle_i[63:32];       end
          13'h0015: rdata_comb_q <= shadow_hi_q;
          13'h0016: begin rdata_comb_q <= minstret_i[31:0];     shadow_hi_q <= minstret_i[63:32];     end
          13'h0017: rdata_comb_q <= shadow_hi_q;
          13'h0018: begin rdata_comb_q <= l0_hits_i[31:0];      shadow_hi_q <= l0_hits_i[63:32];      end
          13'h0019: rdata_comb_q <= shadow_hi_q;
          13'h001A: begin rdata_comb_q <= l0_misses_i[31:0];    shadow_hi_q <= l0_misses_i[63:32];    end
          13'h001B: rdata_comb_q <= shadow_hi_q;
          13'h001C: begin rdata_comb_q <= l1d_hits_i[31:0];     shadow_hi_q <= l1d_hits_i[63:32];     end
          13'h001D: rdata_comb_q <= shadow_hi_q;
          13'h001E: begin rdata_comb_q <= l1d_misses_i[31:0];   shadow_hi_q <= l1d_misses_i[63:32];   end
          13'h001F: rdata_comb_q <= shadow_hi_q;
          13'h0020: begin rdata_comb_q <= ic_hits_i[31:0];      shadow_hi_q <= ic_hits_i[63:32];      end
          13'h0021: rdata_comb_q <= shadow_hi_q;
          13'h0022: begin rdata_comb_q <= ic_misses_i[31:0];    shadow_hi_q <= ic_misses_i[63:32];    end
          13'h0023: rdata_comb_q <= shadow_hi_q;
          13'h0024: begin rdata_comb_q <= mmu_hits_i[31:0];     shadow_hi_q <= mmu_hits_i[63:32];     end
          13'h0025: rdata_comb_q <= shadow_hi_q;
          13'h0026: begin rdata_comb_q <= mmu_walks_i[31:0];    shadow_hi_q <= mmu_walks_i[63:32];    end
          13'h0027: rdata_comb_q <= shadow_hi_q;
          13'h0028: begin rdata_comb_q <= xip_hits_i[31:0];     shadow_hi_q <= xip_hits_i[63:32];     end
          13'h0029: rdata_comb_q <= shadow_hi_q;
          13'h002A: begin rdata_comb_q <= xip_misses_i[31:0];   shadow_hi_q <= xip_misses_i[63:32];   end
          13'h002B: rdata_comb_q <= shadow_hi_q;
          13'h002C: begin rdata_comb_q <= xip_psram_wb_i[31:0]; shadow_hi_q <= xip_psram_wb_i[63:32]; end
          13'h002D: rdata_comb_q <= shadow_hi_q;
          13'h002E: begin rdata_comb_q <= snoop_invs_i[31:0];   shadow_hi_q <= snoop_invs_i[63:32];   end
          13'h002F: rdata_comb_q <= shadow_hi_q;
          13'h0030: begin rdata_comb_q <= hub_snoops_i[31:0];   shadow_hi_q <= hub_snoops_i[63:32];   end
          13'h0031: rdata_comb_q <= shadow_hi_q;
          13'h0032: begin rdata_comb_q <= ram_rd_txns_i[31:0];  shadow_hi_q <= ram_rd_txns_i[63:32];  end
          13'h0033: rdata_comb_q <= shadow_hi_q;
          13'h0034: begin rdata_comb_q <= ram_wr_txns_i[31:0];  shadow_hi_q <= ram_wr_txns_i[63:32];  end
          13'h0035: rdata_comb_q <= shadow_hi_q;
          13'h0036: begin rdata_comb_q <= uptime_cyc_q[31:0];   shadow_hi_q <= uptime_cyc_q[63:32];   end
          13'h0037: rdata_comb_q <= shadow_hi_q;

          // Indirect window
          13'h0040: rdata_comb_q <= ind_addr_q;
          13'h0041: rdata_comb_q <= {22'd0, ind_err_q, ind_busy_q, 7'd0, ind_auto_inc_q};
          13'h0042: rdata_comb_q <= ind_data_q[31:0];
          13'h0043: rdata_comb_q <= ind_data_q[63:32];

          // Trace control / status
          13'h0080: rdata_comb_q <= {27'd0, trace_stop_wrap_q, trace_mode_q, 1'b0, trace_en_q};
          13'h0081: rdata_comb_q <= {5'd0, trace_cnt_q, 5'd0, trace_wrapped_q, trace_wr_ptr_q};
          default:  rdata_comb_q <= 32'd0;
        endcase
      end
    end
  end

  assign reg_rvalid_o = rvalid_q;
  assign reg_rdata_o  = rd_is_tw0_q ? (rd_hi_dword_q ? trace_w0_rd_q[63:32] : trace_w0_rd_q[31:0]) :
                        rd_is_tw1_q ? (rd_hi_dword_q ? trace_w1_rd_q[63:32] : trace_w1_rd_q[31:0]) :
                                      rdata_comb_q;

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_ctrl_bits_w = |{reg_addr_i[1:0], arch_pc_i[63:48], trace_axi_pa_i[63:48]};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : vcu_ctrl_sysmon_regs

`default_nettype wire
`endif // VCU_CTRL_SYSMON_REGS_SV_
