// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// vcu_bench_core.sv -- Unified Reusable VCU1525 Platform Core (Identical Across
// Stage 1 Verilator BFM Simulation and Stage 2 Vivado VU9P Silicon!).
//
// Integrates:
//   * `vcu_sysmon_guard`      : UltraScale+ SYSMONE4 (OT<=95C, Soft>=85C guard)
//   * `vcu_ctrl_sysmon_regs`  : Control, N-cycle stepper, PMUs, 1024-entry trace
//   * `vcu_emu_ram_axi`       : 4 MiB 256-bit UltraRAM Main RAM (0x4000_0000+)
//   * `vcu_emu_flash_psram`   : 1 MiB XIP Flash + 1 MiB PSRAM (0x2000/0x3000+)
//   * `vcu_emu_periph`        : Virtual UART (1KB FIFOs), GPIO/LED/WS2812, 40KB LCD FB
//   * `vcu_dma_coherence_inj` : Host-triggered M3 External Write-DMA Snoop Injector
//   * `vcu_dut_w15_adapter`   : Read-only unmodified W1.5 v5.6 (`Lake Wingra`) DUT
// ============================================================================

`ifndef VCU_BENCH_CORE_SV_
`define VCU_BENCH_CORE_SV_

`default_nettype none

module vcu_bench_core
  import vcu_bench_pkg::*;
#(
    parameter int unsigned CLK_HZ            = 25_000_000,
    parameter int unsigned MAIN_RAM_KB       = 4096,
    parameter int unsigned FLASH_KB          = 1024,
    parameter int unsigned PSRAM_KB          = 1024,
    parameter int unsigned BSRAM_UOC_ENTRIES = 1024,
    parameter bit          MMU_EN            = 1'b1,
    parameter bit          PMP_EN            = 1'b1,
    parameter bit          L1D_CACHE_EN      = 1'b1
) (
    input  logic        clk_sys_i,      // Always-on platform & host AXI clock
    input  logic        clk_dut_i,      // BUFGCE-gated DUT clock (phase-aligned to clk_sys_i)
    input  logic        sys_rst_i,
    output logic        dut_clk_en_o,   // Drives top-level BUFGCE CE!

    // ------------------------------------------------------------------------
    // Host 32-Bit AXI4-Lite Control Slave (`0x0000_0000 .. 0x000F_FFFF`)
    // ------------------------------------------------------------------------
    input  logic        s_axil_awvalid_i,
    output logic        s_axil_awready_o,
    input  logic [31:0] s_axil_awaddr_i,
    input  logic        s_axil_wvalid_i,
    output logic        s_axil_wready_o,
    input  logic [31:0] s_axil_wdata_i,
    input  logic [3:0]  s_axil_wstrb_i,
    output logic        s_axil_bvalid_o,
    input  logic        s_axil_bready_i,
    output logic [1:0]  s_axil_bresp_o,

    input  logic        s_axil_arvalid_i,
    output logic        s_axil_arready_o,
    input  logic [31:0] s_axil_araddr_i,
    output logic        s_axil_rvalid_o,
    input  logic        s_axil_rready_i,
    output logic [31:0] s_axil_rdata_o,
    output logic [1:0]  s_axil_rresp_o,

    // ------------------------------------------------------------------------
    // Host 64-Bit AXI4 Bulk Memory Slave (`0x2000_0000 .. 0x8FFF_FFFF`)
    // ------------------------------------------------------------------------
    input  logic        s_axi_awvalid_i,
    output logic        s_axi_awready_o,
    input  logic [31:0] s_axi_awaddr_i,
    input  logic [7:0]  s_axi_awlen_i,
    input  logic        s_axi_wvalid_i,
    output logic        s_axi_wready_o,
    input  logic [63:0] s_axi_wdata_i,
    input  logic [7:0]  s_axi_wstrb_i,
    input  logic        s_axi_wlast_i,
    output logic        s_axi_bvalid_o,
    input  logic        s_axi_bready_i,
    output logic [1:0]  s_axi_bresp_o,

    input  logic        s_axi_arvalid_i,
    output logic        s_axi_arready_o,
    input  logic [31:0] s_axi_araddr_i,
    input  logic [7:0]  s_axi_arlen_i,
    output logic        s_axi_rvalid_o,
    input  logic        s_axi_rready_i,
    output logic [63:0] s_axi_rdata_o,
    output logic [1:0]  s_axi_rresp_o,
    output logic        s_axi_rlast_o,

    // ------------------------------------------------------------------------
    // Physical Board I/O & MSI Interrupt Requests
    // ------------------------------------------------------------------------
    output logic        usb_uart_txd_o,
    input  logic        usb_uart_rxd_i,
    output logic [2:0]  status_leds_o,
    output logic [1:0]  usr_irq_o,

    // ------------------------------------------------------------------------
    // Simulation-Only Thermal Injection Ports (tied 0 in FPGA Shell)
    // ------------------------------------------------------------------------
    input  logic        sim_inject_en_i     = 1'b0,
    input  logic [15:0] sim_temp_adc16_i    = 16'h9C72,
    input  logic [15:0] sim_vccint_adc16_i  = 16'h4888,
    input  logic [15:0] sim_vccaux_adc16_i  = 16'h9999,
    input  logic [15:0] sim_vccbram_adc16_i = 16'h4888,
    input  logic        sim_ot_i            = 1'b0
);

  // ==========================================================================
  // 1. Mandatory SYSMONE4 Thermal Guard
  // ==========================================================================
  logic        thermal_halt_w, thermal_rst_w, thermal_trip_sticky_w, thermal_irq_w;
  logic [15:0] temp_adc16_w, max_temp_adc16_w, vccint_adc16_w, vccaux_adc16_w, vccbram_adc16_w;
  logic [15:0] soft_thresh_adc16_w, cfg_thresh_adc16_w;
  logic        cfg_thresh_we_w, thermal_ack_clear_w;
  logic        user_temp_alarm_w, ot_alarm_w, eoc_seen_w;
  logic [7:0]  trip_count_w;

  vcu_sysmon_guard u_sysmon_guard (
      .clk_i                 (clk_sys_i),
      .rst_i                 (sys_rst_i),
      .cfg_thresh_we_i       (cfg_thresh_we_w),
      .cfg_thresh_adc16_i    (cfg_thresh_adc16_w),
      .ack_clear_i           (thermal_ack_clear_w),
      .sim_inject_en_i       (sim_inject_en_i),
      .sim_temp_adc16_i      (sim_temp_adc16_i),
      .sim_vccint_adc16_i    (sim_vccint_adc16_i),
      .sim_vccaux_adc16_i    (sim_vccaux_adc16_i),
      .sim_vccbram_adc16_i   (sim_vccbram_adc16_i),
      .sim_ot_i              (sim_ot_i),
      .thermal_halt_o        (thermal_halt_w),
      .thermal_rst_o         (thermal_rst_w),
      .thermal_trip_sticky_o (thermal_trip_sticky_w),
      .thermal_irq_o         (thermal_irq_w),
      .temp_adc16_o          (temp_adc16_w),
      .max_temp_adc16_o      (max_temp_adc16_w),
      .vccint_adc16_o        (vccint_adc16_w),
      .vccaux_adc16_o        (vccaux_adc16_w),
      .vccbram_adc16_o       (vccbram_adc16_w),
      .soft_thresh_adc16_o   (soft_thresh_adc16_w),
      .user_temp_alarm_o     (user_temp_alarm_w),
      .ot_alarm_o            (ot_alarm_w),
      .eoc_seen_o            (eoc_seen_w),
      .trip_count_o          (trip_count_w)
  );

  // ==========================================================================
  // 2. Clean 32-Bit AXI4-Lite Slave Bridge -> Sub-Block Register Pulses
  //    Sub-Blocks inside `0x0000_0000 .. 0x000F_FFFF`:
  //      0x0_0000..0x0_7FFF : `vcu_ctrl_sysmon_regs` (1-cycle BRAM read)
  //      0x1_0000..0x1_7FFF : `vcu_emu_periph`       (comb read)
  //      0x1_8000..0x1_FFFF : `vcu_dma_coherence_inj`(comb read)
  //      0x2_0000..0x2_9FFF : 40 KiB Virtual LCD FB  (1-cycle BRAM read)
  // ==========================================================================
  typedef enum logic [1:0] {
    AXIL_IDLE = 2'd0,
    AXIL_RD1  = 2'd1,
    AXIL_RVAL = 2'd2,
    AXIL_BVAL = 2'd3
  } axil_state_e;

  axil_state_e axil_st_q;
  logic        axil_aw_hold_q, axil_w_hold_q;
  logic [19:0] axil_awaddr_q;
  logic [4:0]  axil_arsel_q;
  logic [31:0] axil_wdata_q, axil_rdata_q;
  logic [3:0]  axil_wstrb_q;

  assign s_axil_awready_o = (axil_st_q == AXIL_IDLE) && !axil_aw_hold_q;
  assign s_axil_wready_o  = (axil_st_q == AXIL_IDLE) && !axil_w_hold_q;

  wire axil_aw_fire_c = s_axil_awvalid_i && s_axil_awready_o;
  wire axil_w_fire_c  = s_axil_wvalid_i  && s_axil_wready_o;
  wire axil_wr_go_c   = (axil_st_q == AXIL_IDLE) &&
                        (axil_aw_hold_q || axil_aw_fire_c) &&
                        (axil_w_hold_q  || axil_w_fire_c);

  assign s_axil_arready_o = (axil_st_q == AXIL_IDLE) && !axil_wr_go_c &&
                            !axil_aw_hold_q && !axil_w_hold_q;
  wire axil_rd_go_c       = s_axil_arvalid_i && s_axil_arready_o;

  wire [19:0] eff_axil_waddr_c = axil_aw_hold_q ? axil_awaddr_q : s_axil_awaddr_i[19:0];
  wire [31:0] eff_axil_wdata_c = axil_w_hold_q  ? axil_wdata_q  : s_axil_wdata_i;
  wire [3:0]  eff_axil_wstrb_c = axil_w_hold_q  ? axil_wstrb_q  : s_axil_wstrb_i;

  wire [19:0] req_addr_c = axil_wr_go_c ? eff_axil_waddr_c : s_axil_araddr_i[19:0];
  wire        req_fire_c = axil_wr_go_c || axil_rd_go_c;
  wire        req_we_c   = axil_wr_go_c;

  wire sel_ctrl_c   = (req_addr_c[19:16] == 4'h0) && !req_addr_c[15]; // 0x0_0000..0x0_7FFF
  wire sel_periph_c = (req_addr_c[19:16] == 4'h1) && !req_addr_c[15]; // 0x1_0000..0x1_7FFF
  wire sel_dma_c    = (req_addr_c[19:16] == 4'h1) &&  req_addr_c[15]; // 0x1_8000..0x1_FFFF
  wire sel_fb_c     = (req_addr_c[19:16] == 4'h2);                    // 0x2_0000..0x2_FFFF

  /* verilator lint_off UNUSEDSIGNAL */
  logic        ctrl_rvalid_u;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [31:0] ctrl_rdata_w, periph_rdata_w, dma_rdata_w, fb_rdata_w;

  always_ff @(posedge clk_sys_i) begin
    if (sys_rst_i) begin
      axil_st_q      <= AXIL_IDLE;
      axil_aw_hold_q <= 1'b0;
      axil_w_hold_q  <= 1'b0;
      axil_awaddr_q  <= 20'd0;
      axil_arsel_q   <= 5'd0;
      axil_wdata_q   <= 32'd0;
      axil_wstrb_q   <= 4'd0;
      axil_rdata_q   <= 32'd0;
    end else begin
      if (axil_aw_fire_c) begin
        axil_aw_hold_q <= 1'b1;
        axil_awaddr_q  <= s_axil_awaddr_i[19:0];
      end
      if (axil_w_fire_c) begin
        axil_w_hold_q <= 1'b1;
        axil_wdata_q  <= s_axil_wdata_i;
        axil_wstrb_q  <= s_axil_wstrb_i;
      end

      unique case (axil_st_q)
        AXIL_IDLE: begin
          if (axil_wr_go_c) begin
            axil_aw_hold_q <= 1'b0;
            axil_w_hold_q  <= 1'b0;
            axil_st_q      <= AXIL_BVAL;
          end else if (axil_rd_go_c) begin
            axil_arsel_q <= s_axil_araddr_i[19:15];
            if (sel_periph_c) begin
              axil_rdata_q <= periph_rdata_w;
              axil_st_q    <= AXIL_RVAL;
            end else if (sel_dma_c) begin
              axil_rdata_q <= dma_rdata_w;
              axil_st_q    <= AXIL_RVAL;
            end else begin
              // `ctrl_rdata_w` and `fb_rdata_w` have 1-cycle synchronous BRAM latency
              axil_st_q    <= AXIL_RD1;
            end
          end
        end

        AXIL_RD1: begin
          if ((axil_arsel_q[4:1] == 4'h0) && !axil_arsel_q[0]) begin
            axil_rdata_q <= ctrl_rdata_w;
          end else if (axil_arsel_q[4:1] == 4'h2) begin
            axil_rdata_q <= fb_rdata_w;
          end else begin
            axil_rdata_q <= 32'd0;
          end
          axil_st_q <= AXIL_RVAL;
        end

        AXIL_RVAL: begin
          if (s_axil_rready_i) axil_st_q <= AXIL_IDLE;
        end

        AXIL_BVAL: begin
          if (s_axil_bready_i) axil_st_q <= AXIL_IDLE;
        end
      endcase
    end
  end

  assign s_axil_bvalid_o = (axil_st_q == AXIL_BVAL);
  assign s_axil_bresp_o  = AXI_RESP_OKAY;
  assign s_axil_rvalid_o = (axil_st_q == AXIL_RVAL);
  assign s_axil_rdata_o  = axil_rdata_q;
  assign s_axil_rresp_o  = AXI_RESP_OKAY;

  // ==========================================================================
  // 3. Interconnect Wires Between Subsystems
  // ==========================================================================
  logic        dut_rst_w, dut_clk_en_w, uart_fast_mode_w, boot_from_ram_w;
  logic        clr_pmu_pulse_w, xip_flush_pulse_w, gpio_soft_rst_w;
  logic [4:0]  ram_lat_cyc_w;
  logic [5:0]  flash_lat_cyc_w, psram_lat_cyc_w;

  logic        uart_tx_avail_w, dma_inj_busy_w, dma_inj_done_w;
  logic        chim_guest_active_w, xip_flush_busy_w;
  logic [2:0]  chim_pack_state_w;
  logic [63:0] arch_pc_w, mcycle_w, minstret_w;
  logic [63:0] l0_hits_w, l0_misses_w, l1d_hits_w, l1d_misses_w;
  logic [63:0] ic_hits_w, ic_misses_w, mmu_hits_w, mmu_walks_w;
  logic [63:0] xip_hits_w, xip_misses_w, xip_psram_wb_w;
  logic [63:0] snoop_invs_w, hub_snoops_w;
  logic [63:0] ram_rd_txns_w, ram_wr_txns_w, ram_oob_errs_w;
  logic        sram_clear_ctrs_w;

  logic        trace_m0_ar_w, trace_m1_ar_w, trace_m1_aw_w, trace_m3_aw_w, trace_snoop_w;
  logic [63:0] trace_axi_pa_w;

  logic        ind_req_valid_w, ind_req_we_w, ind_rsp_valid_w, ind_rsp_err_w;
  logic [31:0] ind_req_addr_w;
  logic [63:0] ind_req_wdata_w, ind_rsp_rdata_w;

  assign dut_clk_en_o = dut_clk_en_w;

  vcu_ctrl_sysmon_regs #(
      .CLK_HZ      (CLK_HZ),
      .MAIN_RAM_MB (MAIN_RAM_KB / 1024),
      .STORAGE_MB  ((FLASH_KB + PSRAM_KB) / 1024)
  ) u_ctrl_regs (
      .clk_i                 (clk_sys_i),
      .rst_i                 (sys_rst_i),
      .reg_req_i             (req_fire_c && sel_ctrl_c),
      .reg_we_i              (req_we_c),
      .reg_addr_i            (req_addr_c[14:0]),
      .reg_wdata_i           (eff_axil_wdata_c),
      .reg_wstrb_i           (eff_axil_wstrb_c),
      .reg_rvalid_o          (ctrl_rvalid_u),
      .reg_rdata_o           (ctrl_rdata_w),
      .thermal_halt_i        (thermal_halt_w),
      .thermal_rst_i         (thermal_rst_w),
      .thermal_trip_sticky_i (thermal_trip_sticky_w),
      .temp_adc16_i          (temp_adc16_w),
      .max_temp_adc16_i      (max_temp_adc16_w),
      .vccint_adc16_i        (vccint_adc16_w),
      .vccaux_adc16_i        (vccaux_adc16_w),
      .vccbram_adc16_i       (vccbram_adc16_w),
      .soft_thresh_adc16_i   (soft_thresh_adc16_w),
      .user_temp_alarm_i     (user_temp_alarm_w),
      .ot_alarm_i            (ot_alarm_w),
      .eoc_seen_i            (eoc_seen_w),
      .trip_count_i          (trip_count_w),
      .cfg_thresh_we_o       (cfg_thresh_we_w),
      .cfg_thresh_adc16_o    (cfg_thresh_adc16_w),
      .thermal_ack_clear_o   (thermal_ack_clear_w),
      .gpio_soft_rst_i       (gpio_soft_rst_w),
      .dut_rst_o             (dut_rst_w),
      .dut_clk_en_o          (dut_clk_en_w),
      .uart_fast_mode_o      (uart_fast_mode_w),
      .boot_from_ram_o       (boot_from_ram_w),
      .clear_pmu_pulse_o     (clr_pmu_pulse_w),
      .xip_flush_pulse_o     (xip_flush_pulse_w),
      .ram_lat_cyc_o         (ram_lat_cyc_w),
      .flash_lat_cyc_o       (flash_lat_cyc_w),
      .psram_lat_cyc_o       (psram_lat_cyc_w),
      .uart_tx_avail_i       (uart_tx_avail_w),
      .dma_inj_busy_i        (dma_inj_busy_w),
      .dma_inj_done_i        (dma_inj_done_w),
      .chim_guest_active_i   (chim_guest_active_w),
      .chim_pack_state_i     (chim_pack_state_w),
      .xip_flush_busy_i      (xip_flush_busy_w),
      .arch_pc_i             (arch_pc_w),
      .mcycle_i              (mcycle_w),
      .minstret_i            (minstret_w),
      .l0_hits_i             (l0_hits_w),
      .l0_misses_i           (l0_misses_w),
      .l1d_hits_i            (l1d_hits_w),
      .l1d_misses_i          (l1d_misses_w),
      .ic_hits_i             (ic_hits_w),
      .ic_misses_i           (ic_misses_w),
      .mmu_hits_i            (mmu_hits_w),
      .mmu_walks_i           (mmu_walks_w),
      .xip_hits_i            (xip_hits_w),
      .xip_misses_i          (xip_misses_w),
      .xip_psram_wb_i        (xip_psram_wb_w),
      .snoop_invs_i          (snoop_invs_w),
      .hub_snoops_i          (hub_snoops_w),
      .ram_rd_txns_i         (ram_rd_txns_w),
      .ram_wr_txns_i         (ram_wr_txns_w),
      .trace_m0_ar_i         (trace_m0_ar_w),
      .trace_m1_ar_i         (trace_m1_ar_w),
      .trace_m1_aw_i         (trace_m1_aw_w),
      .trace_m3_aw_i         (trace_m3_aw_w),
      .trace_snoop_i         (trace_snoop_w),
      .trace_axi_pa_i        (trace_axi_pa_w),
      .ind_req_valid_o       (ind_req_valid_w),
      .ind_req_we_o          (ind_req_we_w),
      .ind_req_addr_o        (ind_req_addr_w),
      .ind_req_wdata_o       (ind_req_wdata_w),
      .ind_rsp_valid_i       (ind_rsp_valid_w),
      .ind_rsp_err_i         (ind_rsp_err_w),
      .ind_rsp_rdata_i       (ind_rsp_rdata_w)
  );

  // ==========================================================================
  // 4. Host 64-Bit Bulk Memory Interconnect (Muxing `s_axi_*` + Indirect Window
  //    into Main RAM `0x4000_0000+`, XIP/PSRAM `0x2000/3000_0000+`, BootROM `0x8000_0000+`)
  // ==========================================================================
  typedef enum logic [1:0] {
    TGT_RAM  = 2'd0, // 0x4000_0000 .. 0x7FFF_FFFF
    TGT_XIP  = 2'd1, // 0x2000_0000 .. 0x3FFF_FFFF
    TGT_ROM  = 2'd2, // 0x8000_0000 .. 0x8000_3FFF
    TGT_ERR  = 2'd3
  } mem_tgt_e;

  function automatic mem_tgt_e decode_mem_tgt(input logic [17:0] a_hi);
    if ((a_hi[17:14] >= 4'h4) && (a_hi[17:14] <= 4'h7))      return TGT_RAM;
    else if ((a_hi[17:14] == 4'h2) || (a_hi[17:14] == 4'h3)) return TGT_XIP;
    else if ((a_hi == 18'h20000))                            return TGT_ROM; // 0x8000_0000..0x8000_3FFF
    else                                                     return TGT_ERR;
  endfunction

  // Indirect single-beat request pending latch
  logic        ind_pend_q, ind_pend_we_q, ind_active_rd_q, ind_active_wr_q;
  logic [31:0] ind_pend_addr_q;
  logic [63:0] ind_pend_wdata_q;

  // Multiplexed upstream 64-bit host channels (`um_*`)
  wire use_ind_aw_c = ind_pend_q &&  ind_pend_we_q && !ind_active_wr_q;
  wire use_ind_ar_c = ind_pend_q && !ind_pend_we_q && !ind_active_rd_q;

  logic        um_awvalid, um_awready, um_wvalid, um_wready, um_wlast, um_bvalid, um_bready;
  logic [31:0] um_awaddr;
  logic [7:0]  um_awlen, um_wstrb;
  logic [63:0] um_wdata;
  logic [1:0]  um_bresp;

  logic        um_arvalid, um_arready, um_rvalid, um_rready, um_rlast;
  logic [31:0] um_araddr;
  logic [7:0]  um_arlen;
  logic [63:0] um_rdata;
  logic [1:0]  um_rresp;

  // Track active read & write transactions (1 outstanding read + 1 outstanding write)
  logic        wr_busy_q, wr_is_ind_q, wr_aw_done_q, wr_w_done_q;
  mem_tgt_e    wr_tgt_q;
  logic [10:0] wr_rom_word_q;
  logic [7:0]  wr_len_q, wr_beat_q;
  logic        wr_rom_bval_q, wr_err_bval_q;

  logic        rd_busy_q, rd_is_ind_q;
  mem_tgt_e    rd_tgt_q;
  logic [10:0] rd_rom_word_q;
  logic [7:0]  rd_len_q, rd_beat_q;
  logic        rd_rom_rval_q, rd_err_rval_q;

  assign um_awvalid = use_ind_aw_c ? 1'b1             : s_axi_awvalid_i;
  assign um_awaddr  = use_ind_aw_c ? ind_pend_addr_q  : s_axi_awaddr_i;
  assign um_awlen   = use_ind_aw_c ? 8'd0             : s_axi_awlen_i;
  assign s_axi_awready_o = !use_ind_aw_c && um_awready;

  wire wr_w_from_ind_c = wr_busy_q ? wr_is_ind_q : use_ind_aw_c;
  assign um_wvalid  = wr_w_from_ind_c ? 1'b1             : s_axi_wvalid_i;
  assign um_wdata   = wr_w_from_ind_c ? ind_pend_wdata_q : s_axi_wdata_i;
  assign um_wstrb   = wr_w_from_ind_c ? 8'hFF            : s_axi_wstrb_i;
  assign um_wlast   = wr_w_from_ind_c ? 1'b1             : s_axi_wlast_i;
  assign s_axi_wready_o = !wr_w_from_ind_c && um_wready;

  assign s_axi_bvalid_o = !wr_is_ind_q && um_bvalid;
  assign s_axi_bresp_o  = um_bresp;
  assign um_bready      = wr_is_ind_q ? 1'b1 : s_axi_bready_i;

  assign um_arvalid = use_ind_ar_c ? 1'b1            : s_axi_arvalid_i;
  assign um_araddr  = use_ind_ar_c ? ind_pend_addr_q : s_axi_araddr_i;
  assign um_arlen   = use_ind_ar_c ? 8'd0            : s_axi_arlen_i;
  assign s_axi_arready_o = !use_ind_ar_c && um_arready;

  assign s_axi_rvalid_o = !rd_is_ind_q && um_rvalid;
  assign s_axi_rdata_o  = um_rdata;
  assign s_axi_rresp_o  = um_rresp;
  assign s_axi_rlast_o  = um_rlast;
  assign um_rready      = rd_is_ind_q ? 1'b1 : s_axi_rready_i;

  assign ind_rsp_valid_w = (wr_is_ind_q && um_bvalid) || (rd_is_ind_q && um_rvalid && um_rlast);
  assign ind_rsp_err_w   = wr_is_ind_q ? (um_bresp != AXI_RESP_OKAY) : (um_rresp != AXI_RESP_OKAY);
  assign ind_rsp_rdata_w = um_rdata;

  // Slave wires for RAM, XIP/PSRAM, and BootROM
  logic        ram_h_arvalid, ram_h_arready, ram_h_rvalid, ram_h_rready, ram_h_rlast;
  logic [63:0] ram_h_rdata;
  logic [1:0]  ram_h_rresp;
  logic        ram_h_awvalid, ram_h_awready, ram_h_wvalid, ram_h_wready, ram_h_bvalid, ram_h_bready;
  logic [1:0]  ram_h_bresp;

  logic        xip_h_arvalid, xip_h_arready, xip_h_rvalid, xip_h_rready, xip_h_rlast;
  logic [63:0] xip_h_rdata;
  logic [1:0]  xip_h_rresp;
  logic        xip_h_awvalid, xip_h_awready, xip_h_wvalid, xip_h_wready, xip_h_bvalid, xip_h_bready;
  logic [1:0]  xip_h_bresp;

  logic        h_rom_en_c;
  logic [7:0]  h_rom_we_c;
  logic [10:0] h_rom_addr_c;
  logic [63:0] h_rom_rdata_w;

  mem_tgt_e ar_tgt_c, aw_tgt_c;
  assign ar_tgt_c = decode_mem_tgt(um_araddr[31:14]);
  assign aw_tgt_c = decode_mem_tgt(um_awaddr[31:14]);

  // Read Demux
  assign ram_h_arvalid = !rd_busy_q && um_arvalid && (ar_tgt_c == TGT_RAM);
  assign xip_h_arvalid = !rd_busy_q && um_arvalid && (ar_tgt_c == TGT_XIP);
  always_comb begin
    if (rd_busy_q) begin
      um_arready = 1'b0;
    end else begin
      unique case (ar_tgt_c)
        TGT_RAM: um_arready = ram_h_arready;
        TGT_XIP: um_arready = xip_h_arready;
        default: um_arready = 1'b1; // ROM & ERR accept immediately
      endcase
    end
  end

  always_comb begin
    um_rvalid = 1'b0;
    um_rdata  = 64'd0;
    um_rresp  = AXI_RESP_OKAY;
    um_rlast  = 1'b1;
    if (rd_busy_q) begin
      unique case (rd_tgt_q)
        TGT_RAM: begin
          um_rvalid = ram_h_rvalid;
          um_rdata  = ram_h_rdata;
          um_rresp  = ram_h_rresp;
          um_rlast  = ram_h_rlast;
        end
        TGT_XIP: begin
          um_rvalid = xip_h_rvalid;
          um_rdata  = xip_h_rdata;
          um_rresp  = xip_h_rresp;
          um_rlast  = xip_h_rlast;
        end
        TGT_ROM: begin
          um_rvalid = rd_rom_rval_q;
          um_rdata  = h_rom_rdata_w;
          um_rresp  = AXI_RESP_OKAY;
          um_rlast  = (rd_beat_q == rd_len_q);
        end
        default: begin
          um_rvalid = rd_err_rval_q;
          um_rdata  = 64'hBAD0_DEC0_BAD0_DEC0;
          um_rresp  = AXI_RESP_DECERR;
          um_rlast  = (rd_beat_q == rd_len_q);
        end
      endcase
    end
  end

  assign ram_h_rready = rd_busy_q && (rd_tgt_q == TGT_RAM) && um_rready;
  assign xip_h_rready = rd_busy_q && (rd_tgt_q == TGT_XIP) && um_rready;

  // Write Demux (require AW handshake first or concurrently before W so target is known)
  wire wr_can_aw_c = !wr_busy_q;
  assign ram_h_awvalid = wr_can_aw_c && um_awvalid && (aw_tgt_c == TGT_RAM);
  assign xip_h_awvalid = wr_can_aw_c && um_awvalid && (aw_tgt_c == TGT_XIP);

  always_comb begin
    if (!wr_can_aw_c) begin
      um_awready = 1'b0;
    end else begin
      unique case (aw_tgt_c)
        TGT_RAM: um_awready = ram_h_awready;
        TGT_XIP: um_awready = xip_h_awready;
        default: um_awready = 1'b1;
      endcase
    end
  end

  assign ram_h_wvalid = wr_busy_q && !wr_w_done_q && (wr_tgt_q == TGT_RAM) && um_wvalid;
  assign xip_h_wvalid = wr_busy_q && !wr_w_done_q && (wr_tgt_q == TGT_XIP) && um_wvalid;

  always_comb begin
    if (!wr_busy_q || wr_w_done_q) begin
      um_wready = 1'b0;
    end else begin
      unique case (wr_tgt_q)
        TGT_RAM: um_wready = ram_h_wready;
        TGT_XIP: um_wready = xip_h_wready;
        TGT_ROM: um_wready = !(rd_busy_q && (rd_tgt_q == TGT_ROM)); // yield ROM 1RW port if reading
        default: um_wready = 1'b1;
      endcase
    end
  end

  always_comb begin
    um_bvalid = 1'b0;
    um_bresp  = AXI_RESP_OKAY;
    if (wr_busy_q) begin
      unique case (wr_tgt_q)
        TGT_RAM: begin um_bvalid = ram_h_bvalid;   um_bresp = ram_h_bresp;     end
        TGT_XIP: begin um_bvalid = xip_h_bvalid;   um_bresp = xip_h_bresp;     end
        TGT_ROM: begin um_bvalid = wr_rom_bval_q;  um_bresp = AXI_RESP_OKAY;   end
        default: begin um_bvalid = wr_err_bval_q;  um_bresp = AXI_RESP_DECERR; end
      endcase
    end
  end

  assign ram_h_bready = wr_busy_q && (wr_tgt_q == TGT_RAM) && um_bready;
  assign xip_h_bready = wr_busy_q && (wr_tgt_q == TGT_XIP) && um_bready;

  // BootROM Host Port signals
  wire rom_ar_start_c = !rd_busy_q && um_arvalid && um_arready && (ar_tgt_c == TGT_ROM);
  wire rom_rd_next_c  = rd_busy_q && (rd_tgt_q == TGT_ROM) && rd_rom_rval_q && um_rready && (rd_beat_q != rd_len_q);
  wire rom_wr_beat_c  = wr_busy_q && !wr_w_done_q && (wr_tgt_q == TGT_ROM) && um_wvalid && um_wready;

  always_comb begin
    h_rom_en_c   = 1'b0;
    h_rom_we_c   = 8'd0;
    h_rom_addr_c = 11'd0;
    if (rom_ar_start_c) begin
      h_rom_en_c   = 1'b1;
      h_rom_addr_c = um_araddr[13:3];
    end else if (rom_rd_next_c) begin
      h_rom_en_c   = 1'b1;
      h_rom_addr_c = rd_rom_word_q + 11'd1;
    end else if (rom_wr_beat_c) begin
      h_rom_en_c   = 1'b1;
      h_rom_we_c   = um_wstrb;
      h_rom_addr_c = wr_rom_word_q;
    end
  end

  always_ff @(posedge clk_sys_i) begin
    if (sys_rst_i) begin
      ind_pend_q       <= 1'b0;
      ind_pend_we_q    <= 1'b0;
      ind_active_rd_q  <= 1'b0;
      ind_active_wr_q  <= 1'b0;
      ind_pend_addr_q  <= 32'd0;
      ind_pend_wdata_q <= 64'd0;
      wr_busy_q        <= 1'b0;
      wr_is_ind_q      <= 1'b0;
      wr_aw_done_q     <= 1'b0;
      wr_w_done_q      <= 1'b0;
      wr_tgt_q         <= TGT_RAM;
      wr_rom_word_q    <= 11'd0;
      wr_len_q         <= 8'd0;
      wr_beat_q        <= 8'd0;
      wr_rom_bval_q    <= 1'b0;
      wr_err_bval_q    <= 1'b0;
      rd_busy_q        <= 1'b0;
      rd_is_ind_q      <= 1'b0;
      rd_tgt_q         <= TGT_RAM;
      rd_rom_word_q    <= 11'd0;
      rd_len_q         <= 8'd0;
      rd_beat_q        <= 8'd0;
      rd_rom_rval_q    <= 1'b0;
      rd_err_rval_q    <= 1'b0;
    end else begin
      if (ind_req_valid_w) begin
        ind_pend_q       <= 1'b1;
        ind_pend_we_q    <= ind_req_we_w;
        ind_pend_addr_q  <= ind_req_addr_w;
        ind_pend_wdata_q <= ind_req_wdata_w;
      end
      if (ind_rsp_valid_w) begin
        ind_pend_q      <= 1'b0;
        ind_active_rd_q <= 1'b0;
        ind_active_wr_q <= 1'b0;
      end

      // Read Tracker
      if (!rd_busy_q) begin
        if (um_arvalid && um_arready) begin
          rd_busy_q     <= 1'b1;
          rd_is_ind_q   <= use_ind_ar_c;
          if (use_ind_ar_c) ind_active_rd_q <= 1'b1;
          rd_tgt_q      <= ar_tgt_c;
          rd_rom_word_q <= um_araddr[13:3];
          rd_len_q      <= um_arlen;
          rd_beat_q     <= 8'd0;
          rd_rom_rval_q <= (ar_tgt_c == TGT_ROM);
          rd_err_rval_q <= (ar_tgt_c == TGT_ERR);
        end
      end else if (um_rvalid && um_rready) begin
        if (um_rlast) begin
          rd_busy_q     <= 1'b0;
          rd_is_ind_q   <= 1'b0;
          rd_rom_rval_q <= 1'b0;
          rd_err_rval_q <= 1'b0;
        end else begin
          rd_beat_q     <= rd_beat_q + 8'd1;
          rd_rom_word_q <= rd_rom_word_q + 11'd1;
        end
      end

      // Write Tracker
      if (!wr_busy_q) begin
        if (um_awvalid && um_awready) begin
          wr_busy_q     <= 1'b1;
          wr_is_ind_q   <= use_ind_aw_c;
          if (use_ind_aw_c) ind_active_wr_q <= 1'b1;
          wr_aw_done_q  <= 1'b1;
          wr_w_done_q   <= 1'b0;
          wr_tgt_q      <= aw_tgt_c;
          wr_rom_word_q <= um_awaddr[13:3];
          wr_len_q      <= um_awlen;
          wr_beat_q     <= 8'd0;
          wr_rom_bval_q <= 1'b0;
          wr_err_bval_q <= 1'b0;
        end
      end else begin
        if (!wr_w_done_q && um_wvalid && um_wready) begin
          if ((wr_beat_q == wr_len_q) || um_wlast) begin
            wr_w_done_q   <= 1'b1;
            wr_rom_bval_q <= (wr_tgt_q == TGT_ROM);
            wr_err_bval_q <= (wr_tgt_q == TGT_ERR);
          end else begin
            wr_beat_q     <= wr_beat_q + 8'd1;
            wr_rom_word_q <= wr_rom_word_q + 11'd1;
          end
        end
        if (um_bvalid && um_bready) begin
          wr_busy_q     <= 1'b0;
          wr_is_ind_q   <= 1'b0;
          wr_aw_done_q  <= 1'b0;
          wr_w_done_q   <= 1'b0;
          wr_rom_bval_q <= 1'b0;
          wr_err_bval_q <= 1'b0;
        end
      end
    end
  end

  // ==========================================================================
  // 5. Emulated Memory, Storage, Virtual Peripherals, M3 DMA Injector & W1.5 DUT
  // ==========================================================================
  logic         s0_arvalid, s0_arready, s0_aruser_dma, s0_rvalid, s0_rready, s0_rlast, s0_fill256_valid;
  logic [29:0]  s0_araddr, s0_awaddr;
  logic [7:0]   s0_arlen, s0_wstrb;
  logic [1:0]   s0_arid, s0_rresp, s0_rid, s0_awid, s0_bresp, s0_bid;
  logic [63:0]  s0_rdata, s0_wdata;
  logic [255:0] s0_fill256_data;
  logic         s0_awvalid, s0_awready, s0_wvalid, s0_wready, s0_bvalid, s0_bready;

  vcu_emu_ram_axi #(.MAIN_RAM_KB(MAIN_RAM_KB)) u_emu_ram (
      .clk_i              (clk_sys_i),
      .rst_i              (sys_rst_i),
      .clear_ctrs_i       (sram_clear_ctrs_w),
      .lat_cycles_i       (ram_lat_cyc_w),
      .s_axi_arvalid_i    (s0_arvalid),
      .s_axi_arready_o    (s0_arready),
      .s_axi_araddr_i     (s0_araddr),
      .s_axi_arlen_i      (s0_arlen),
      .s_axi_arid_i       (s0_arid),
      .s_axi_aruser_dma_i (s0_aruser_dma),
      .s_axi_rvalid_o     (s0_rvalid),
      .s_axi_rready_i     (s0_rready),
      .s_axi_rdata_o      (s0_rdata),
      .s_axi_rresp_o      (s0_rresp),
      .s_axi_rlast_o      (s0_rlast),
      .s_axi_rid_o        (s0_rid),
      .s0_fill256_valid_o (s0_fill256_valid),
      .s0_fill256_data_o  (s0_fill256_data),
      .s_axi_awvalid_i    (s0_awvalid),
      .s_axi_awready_o    (s0_awready),
      .s_axi_awaddr_i     (s0_awaddr),
      .s_axi_awid_i       (s0_awid),
      .s_axi_wvalid_i     (s0_wvalid),
      .s_axi_wready_o     (s0_wready),
      .s_axi_wdata_i      (s0_wdata),
      .s_axi_wstrb_i      (s0_wstrb),
      .s_axi_bvalid_o     (s0_bvalid),
      .s_axi_bready_i     (s0_bready),
      .s_axi_bresp_o      (s0_bresp),
      .s_axi_bid_o        (s0_bid),
      .h_axi_arvalid_i    (ram_h_arvalid),
      .h_axi_arready_o    (ram_h_arready),
      .h_axi_araddr_i     (um_araddr[29:0]),
      .h_axi_arlen_i      (um_arlen),
      .h_axi_rvalid_o     (ram_h_rvalid),
      .h_axi_rready_i     (ram_h_rready),
      .h_axi_rdata_o      (ram_h_rdata),
      .h_axi_rresp_o      (ram_h_rresp),
      .h_axi_rlast_o      (ram_h_rlast),
      .h_axi_awvalid_i    (ram_h_awvalid),
      .h_axi_awready_o    (ram_h_awready),
      .h_axi_awaddr_i     (um_awaddr[29:0]),
      .h_axi_awlen_i      (um_awlen),
      .h_axi_wvalid_i     (ram_h_wvalid),
      .h_axi_wready_o     (ram_h_wready),
      .h_axi_wdata_i      (um_wdata),
      .h_axi_wstrb_i      (um_wstrb),
      .h_axi_wlast_i      (um_wlast),
      .h_axi_bvalid_o     (ram_h_bvalid),
      .h_axi_bready_i     (ram_h_bready),
      .h_axi_bresp_o      (ram_h_bresp),
      .pmu_rd_txns_o      (ram_rd_txns_w),
      .pmu_wr_txns_o      (ram_wr_txns_w),
      .pmu_oob_errs_o     (ram_oob_errs_w)
  );

  logic        xip_cyc_w, xip_stb_w, xip_we_w, xip_cs_sel_w, xip_abort_w;
  logic        xip_ack_w, xip_err_w, xip_busy_w, spi_mmio_active_w;
  logic [23:0] xip_adr_w;
  logic [63:0] xip_wdata_w, xip_dat_w;
  logic [7:0]  xip_wstrb_w;

  logic        fl_wb_cyc, fl_wb_stb, fl_wb_we, fl_wb_stall, fl_wb_ack, fl_wb_err;
  logic [7:0]  fl_wb_adr, fl_wb_sel;
  logic [63:0] fl_wb_dat_o, fl_wb_dat_i;

  vcu_emu_flash_psram #(.FLASH_KB(FLASH_KB), .PSRAM_KB(PSRAM_KB)) u_emu_flash_psram (
      .clk_i             (clk_sys_i),
      .rst_i             (sys_rst_i),
      .flash_lat_cyc_i   (flash_lat_cyc_w),
      .psram_lat_cyc_i   (psram_lat_cyc_w),
      .xip_cyc_i         (xip_cyc_w),
      .xip_stb_i         (xip_stb_w),
      .xip_we_i          (xip_we_w),
      .xip_cs_sel_i      (xip_cs_sel_w),
      .xip_adr_i         (xip_adr_w),
      .xip_wdata_i       (xip_wdata_w),
      .xip_wstrb_i       (xip_wstrb_w),
      .xip_abort_i       (xip_abort_w),
      .xip_ack_o         (xip_ack_w),
      .xip_err_o         (xip_err_w),
      .xip_dat_o         (xip_dat_w),
      .xip_busy_o        (xip_busy_w),
      .mmio_wb_cyc_i     (fl_wb_cyc),
      .mmio_wb_stb_i     (fl_wb_stb),
      .mmio_wb_we_i      (fl_wb_we),
      .mmio_wb_adr_i     (fl_wb_adr),
      .mmio_wb_dat_i     (fl_wb_dat_o),
      .mmio_wb_sel_i     (fl_wb_sel),
      .mmio_wb_stall_o   (fl_wb_stall),
      .mmio_wb_ack_o     (fl_wb_ack),
      .mmio_wb_err_o     (fl_wb_err),
      .mmio_wb_dat_o     (fl_wb_dat_i),
      .spi_mmio_active_o (spi_mmio_active_w),
      .h_axi_arvalid_i   (xip_h_arvalid),
      .h_axi_arready_o   (xip_h_arready),
      .h_axi_arcs_i      (um_araddr[28]),
      .h_axi_araddr_i    (um_araddr[23:0]),
      .h_axi_arlen_i     (um_arlen),
      .h_axi_rvalid_o    (xip_h_rvalid),
      .h_axi_rready_i    (xip_h_rready),
      .h_axi_rdata_o     (xip_h_rdata),
      .h_axi_rresp_o     (xip_h_rresp),
      .h_axi_rlast_o     (xip_h_rlast),
      .h_axi_awvalid_i   (xip_h_awvalid),
      .h_axi_awready_o   (xip_h_awready),
      .h_axi_awcs_i      (um_awaddr[28]),
      .h_axi_awaddr_i    (um_awaddr[23:0]),
      .h_axi_awlen_i     (um_awlen),
      .h_axi_wvalid_i    (xip_h_wvalid),
      .h_axi_wready_o    (xip_h_wready),
      .h_axi_wdata_i     (um_wdata),
      .h_axi_wstrb_i     (um_wstrb),
      .h_axi_wlast_i     (um_wlast),
      .h_axi_bvalid_o    (xip_h_bvalid),
      .h_axi_bready_i    (xip_h_bready),
      .h_axi_bresp_o     (xip_h_bresp)
  );

  logic        con_wb_cyc, con_wb_stb, con_wb_we, con_wb_ack, con_wb_err;
  logic [7:0]  con_wb_adr, con_wb_sel;
  logic [63:0] con_wb_dat_o, con_wb_dat_i;

  logic        gpio_wb_cyc, gpio_wb_stb, gpio_wb_we, gpio_wb_ack, gpio_wb_err, gpio_irq_w;
  logic [7:0]  gpio_wb_adr, gpio_wb_sel;
  logic [63:0] gpio_wb_dat_o, gpio_wb_dat_i;

  logic        ws_wb_cyc, ws_wb_stb, ws_wb_we, ws_wb_ack, ws_wb_err;
  logic [7:0]  ws_wb_adr, ws_wb_sel;
  logic [63:0] ws_wb_dat_o, ws_wb_dat_i;

  logic        lcd_mmio_we_w, lcd_dma_rfire_w;
  logic [7:0]  lcd_mmio_adr_w, led_mirror_w;
  logic [63:0] lcd_mmio_wdat_w, lcd_dma_rdata_w;

  vcu_emu_periph #(.CLK_HZ(CLK_HZ), .BAUD_RATE(115_200)) u_emu_periph (
      .clk_i            (clk_sys_i),
      .rst_i            (sys_rst_i),
      .dut_rst_i        (dut_rst_w),
      .uart_fast_mode_i (uart_fast_mode_w),
      .reg_req_i        (req_fire_c && sel_periph_c),
      .reg_we_i         (req_we_c),
      .reg_addr_i       (req_addr_c[7:0]),
      .reg_wdata_i      (eff_axil_wdata_c),
      .reg_wstrb_i      (eff_axil_wstrb_c),
      .reg_rdata_o      (periph_rdata_w),
      .fb_rd_en_i       (axil_rd_go_c && sel_fb_c),
      .fb_rd_word32_i   (s_axil_araddr_i[15:2]),
      .fb_rd_data_o     (fb_rdata_w),
      .con_wb_cyc_i     (con_wb_cyc),
      .con_wb_stb_i     (con_wb_stb),
      .con_wb_we_i      (con_wb_we),
      .con_wb_adr_i     (con_wb_adr),
      .con_wb_dat_i     (con_wb_dat_o),
      .con_wb_sel_i     (con_wb_sel),
      .con_wb_ack_o     (con_wb_ack),
      .con_wb_err_o     (con_wb_err),
      .con_wb_dat_o     (con_wb_dat_i),
      .gpio_wb_cyc_i    (gpio_wb_cyc),
      .gpio_wb_stb_i    (gpio_wb_stb),
      .gpio_wb_we_i     (gpio_wb_we),
      .gpio_wb_adr_i    (gpio_wb_adr),
      .gpio_wb_dat_i    (gpio_wb_dat_o),
      .gpio_wb_sel_i    (gpio_wb_sel),
      .gpio_wb_ack_o    (gpio_wb_ack),
      .gpio_wb_err_o    (gpio_wb_err),
      .gpio_wb_dat_o    (gpio_wb_dat_i),
      .gpio_irq_o       (gpio_irq_w),
      .gpio_soft_rst_o  (gpio_soft_rst_w),
      .ws_wb_cyc_i      (ws_wb_cyc),
      .ws_wb_stb_i      (ws_wb_stb),
      .ws_wb_we_i       (ws_wb_we),
      .ws_wb_adr_i      (ws_wb_adr),
      .ws_wb_dat_i      (ws_wb_dat_o),
      .ws_wb_sel_i      (ws_wb_sel),
      .ws_wb_ack_o      (ws_wb_ack),
      .ws_wb_err_o      (ws_wb_err),
      .ws_wb_dat_o      (ws_wb_dat_i),
      .lcd_mmio_we_i    (lcd_mmio_we_w),
      .lcd_mmio_adr_i   (lcd_mmio_adr_w),
      .lcd_mmio_wdat_i  (lcd_mmio_wdat_w),
      .lcd_dma_rfire_i  (lcd_dma_rfire_w),
      .lcd_dma_rdata_i  (lcd_dma_rdata_w),
      .phy_uart_txd_o   (usb_uart_txd_o),
      .phy_uart_rxd_i   (usb_uart_rxd_i),
      .tx_avail_o       (uart_tx_avail_w),
      .led_mirror_o     (led_mirror_w)
  );

  logic        m3_awvalid, m3_awready, m3_wvalid, m3_wready, m3_wlast, m3_bvalid, m3_bready;
  logic [63:0] m3_awaddr, m3_wdata;
  logic [7:0]  m3_awlen, m3_wstrb;
  logic [2:0]  m3_awsize;
  logic [1:0]  m3_awburst, m3_bresp;

  vcu_dma_coherence_inj u_dma_inj (
      .clk_i            (clk_sys_i),
      .rst_i            (sys_rst_i),
      .reg_req_i        (req_fire_c && sel_dma_c),
      .reg_we_i         (req_we_c),
      .reg_addr_i       (req_addr_c[7:0]),
      .reg_wdata_i      (eff_axil_wdata_c),
      .reg_wstrb_i      (eff_axil_wstrb_c),
      .reg_rdata_o      (dma_rdata_w),
      .dut_snoop_invs_i (snoop_invs_w),
      .m_axi_awvalid_o  (m3_awvalid),
      .m_axi_awready_i  (m3_awready),
      .m_axi_awaddr_o   (m3_awaddr),
      .m_axi_awlen_o    (m3_awlen),
      .m_axi_awsize_o   (m3_awsize),
      .m_axi_awburst_o  (m3_awburst),
      .m_axi_wvalid_o   (m3_wvalid),
      .m_axi_wready_i   (m3_wready),
      .m_axi_wdata_o    (m3_wdata),
      .m_axi_wstrb_o    (m3_wstrb),
      .m_axi_wlast_o    (m3_wlast),
      .m_axi_bvalid_i   (m3_bvalid),
      .m_axi_bready_o   (m3_bready),
      .m_axi_bresp_i    (m3_bresp),
      .busy_o           (dma_inj_busy_w),
      .done_o           (dma_inj_done_w)
  );

  vcu_dut_w15_adapter #(
      .BSRAM_UOC_ENTRIES (BSRAM_UOC_ENTRIES),
      .MMU_EN            (MMU_EN),
      .PMP_EN            (PMP_EN),
      .L1D_CACHE_EN      (L1D_CACHE_EN),
      .MAIN_RAM_KB       (MAIN_RAM_KB)
  ) u_dut_w15 (
      .clk_dut_i           (clk_dut_i),
      .clk_sys_i           (clk_sys_i),
      .sys_rst_i           (sys_rst_i),
      .dut_rst_i           (dut_rst_w),
      .boot_from_ram_i     (boot_from_ram_w),
      .host_clr_pmu_i      (clr_pmu_pulse_w),
      .host_xip_flush_i    (xip_flush_pulse_w),
      .s0_arvalid_o        (s0_arvalid),
      .s0_arready_i        (s0_arready),
      .s0_araddr_o         (s0_araddr),
      .s0_arlen_o          (s0_arlen),
      .s0_arid_o           (s0_arid),
      .s0_aruser_dma_o     (s0_aruser_dma),
      .s0_rvalid_i         (s0_rvalid),
      .s0_rready_o         (s0_rready),
      .s0_rdata_i          (s0_rdata),
      .s0_rresp_i          (s0_rresp),
      .s0_rlast_i          (s0_rlast),
      .s0_rid_i            (s0_rid),
      .s0_fill256_valid_i  (s0_fill256_valid),
      .s0_fill256_data_i   (s0_fill256_data),
      .s0_awvalid_o        (s0_awvalid),
      .s0_awready_i        (s0_awready),
      .s0_awaddr_o         (s0_awaddr),
      .s0_awid_o           (s0_awid),
      .s0_wvalid_o         (s0_wvalid),
      .s0_wready_i         (s0_wready),
      .s0_wdata_o          (s0_wdata),
      .s0_wstrb_o          (s0_wstrb),
      .s0_bvalid_i         (s0_bvalid),
      .s0_bready_o         (s0_bready),
      .s0_bresp_i          (s0_bresp),
      .s0_bid_i            (s0_bid),
      .sram_pmu_rd_i       (ram_rd_txns_w),
      .sram_pmu_wr_i       (ram_wr_txns_w),
      .sram_pmu_oob_i      (ram_oob_errs_w),
      .sram_clear_ctrs_o   (sram_clear_ctrs_w),
      .xip_cyc_o           (xip_cyc_w),
      .xip_stb_o           (xip_stb_w),
      .xip_we_o            (xip_we_w),
      .xip_cs_sel_o        (xip_cs_sel_w),
      .xip_adr_o           (xip_adr_w),
      .xip_wdata_o         (xip_wdata_w),
      .xip_wstrb_o         (xip_wstrb_w),
      .xip_abort_o         (xip_abort_w),
      .xip_ack_i           (xip_ack_w),
      .xip_err_i           (xip_err_w),
      .xip_dat_i           (xip_dat_w),
      .xip_busy_i          (xip_busy_w),
      .spi_mmio_active_i   (spi_mmio_active_w),
      .h_rom_en_i          (h_rom_en_c),
      .h_rom_we_i          (h_rom_we_c),
      .h_rom_addr_i        (h_rom_addr_c),
      .h_rom_wdata_i       (um_wdata),
      .h_rom_rdata_o       (h_rom_rdata_w),
      .con_wb_cyc_o        (con_wb_cyc),
      .con_wb_stb_o        (con_wb_stb),
      .con_wb_we_o         (con_wb_we),
      .con_wb_adr_o        (con_wb_adr),
      .con_wb_dat_o        (con_wb_dat_o),
      .con_wb_sel_o        (con_wb_sel),
      .con_wb_ack_i        (con_wb_ack),
      .con_wb_err_i        (con_wb_err),
      .con_wb_dat_i        (con_wb_dat_i),
      .gpio_wb_cyc_o       (gpio_wb_cyc),
      .gpio_wb_stb_o       (gpio_wb_stb),
      .gpio_wb_we_o        (gpio_wb_we),
      .gpio_wb_adr_o       (gpio_wb_adr),
      .gpio_wb_dat_o       (gpio_wb_dat_o),
      .gpio_wb_sel_o       (gpio_wb_sel),
      .gpio_wb_ack_i       (gpio_wb_ack),
      .gpio_wb_err_i       (gpio_wb_err),
      .gpio_wb_dat_i       (gpio_wb_dat_i),
      .gpio_irq_i          (gpio_irq_w),
      .ws_wb_cyc_o         (ws_wb_cyc),
      .ws_wb_stb_o         (ws_wb_stb),
      .ws_wb_we_o          (ws_wb_we),
      .ws_wb_adr_o         (ws_wb_adr),
      .ws_wb_dat_o         (ws_wb_dat_o),
      .ws_wb_sel_o         (ws_wb_sel),
      .ws_wb_ack_i         (ws_wb_ack),
      .ws_wb_err_i         (ws_wb_err),
      .ws_wb_dat_i         (ws_wb_dat_i),
      .fl_wb_cyc_o         (fl_wb_cyc),
      .fl_wb_stb_o         (fl_wb_stb),
      .fl_wb_we_o          (fl_wb_we),
      .fl_wb_adr_o         (fl_wb_adr),
      .fl_wb_dat_o         (fl_wb_dat_o),
      .fl_wb_sel_o         (fl_wb_sel),
      .fl_wb_stall_i       (fl_wb_stall),
      .fl_wb_ack_i         (fl_wb_ack),
      .fl_wb_err_i         (fl_wb_err),
      .fl_wb_dat_i         (fl_wb_dat_i),
      .lcd_mmio_we_o       (lcd_mmio_we_w),
      .lcd_mmio_adr_o      (lcd_mmio_adr_w),
      .lcd_mmio_wdat_o     (lcd_mmio_wdat_w),
      .lcd_dma_rfire_o     (lcd_dma_rfire_w),
      .lcd_dma_rdata_o     (lcd_dma_rdata_w),
      .ext_dma_awvalid_i   (m3_awvalid),
      .ext_dma_awready_o   (m3_awready),
      .ext_dma_awaddr_i    (m3_awaddr),
      .ext_dma_awlen_i     (m3_awlen),
      .ext_dma_awsize_i    (m3_awsize),
      .ext_dma_awburst_i   (m3_awburst),
      .ext_dma_wvalid_i    (m3_wvalid),
      .ext_dma_wready_o    (m3_wready),
      .ext_dma_wdata_i     (m3_wdata),
      .ext_dma_wstrb_i     (m3_wstrb),
      .ext_dma_wlast_i     (m3_wlast),
      .ext_dma_bvalid_o    (m3_bvalid),
      .ext_dma_bready_i    (m3_bready),
      .ext_dma_bresp_o     (m3_bresp),
      .chim_guest_active_o (chim_guest_active_w),
      .chim_pack_state_o   (chim_pack_state_w),
      .xip_flush_busy_o    (xip_flush_busy_w),
      .arch_pc_o           (arch_pc_w),
      .mcycle_o            (mcycle_w),
      .minstret_o          (minstret_w),
      .l0_hits_o           (l0_hits_w),
      .l0_misses_o         (l0_misses_w),
      .l1d_hits_o          (l1d_hits_w),
      .l1d_misses_o        (l1d_misses_w),
      .ic_hits_o           (ic_hits_w),
      .ic_misses_o         (ic_misses_w),
      .mmu_hits_o          (mmu_hits_w),
      .mmu_walks_o         (mmu_walks_w),
      .xip_hits_o          (xip_hits_w),
      .xip_misses_o        (xip_misses_w),
      .xip_psram_wb_o      (xip_psram_wb_w),
      .snoop_invs_o        (snoop_invs_w),
      .hub_snoops_o        (hub_snoops_w),
      .trace_m0_ar_o       (trace_m0_ar_w),
      .trace_m1_ar_o       (trace_m1_ar_w),
      .trace_m1_aw_o       (trace_m1_aw_w),
      .trace_m3_aw_o       (trace_m3_aw_w),
      .trace_snoop_o       (trace_snoop_w),
      .trace_axi_pa_o      (trace_axi_pa_w)
  );

  // Bracket Status LEDs:
  //   LED0 = ~thermal_trip & heartbeat/alive
  //   LED1 = DUT clock running
  //   LED2 = Thermal trip / OT alarm indicator!
  assign status_leds_o = {thermal_halt_w, dut_clk_en_w, led_mirror_w[0]};
  assign usr_irq_o     = {uart_tx_avail_w || dma_inj_done_w, thermal_irq_w};

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_core_top_w = |{s_axil_awaddr_i[31:20], s_axil_araddr_i[31:20],
                             led_mirror_w[7:1], wr_aw_done_q};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : vcu_bench_core

`default_nettype wire
`endif // VCU_BENCH_CORE_SV_
