// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// vcu_dut_w15_adapter.sv -- Clean Read-Only DUT Adapter Instantiating Unmodified
// W1.5 v5.6 (`Lake Wingra`: `mcu_core_top` + `tang_axi4_smart_hub` with
// `EXT_DMA_EN=1` + `tang_xip_cache_prefetch` + `tang_st7735s_spi_dma` + CLINT +
// L0/PMU MMIO + Dual-Access 16 KiB Stage-0 BootROM) inside the Reusable VCU1525
// Verification Platform.
//
// ZERO modifications to `rtl/core/*` or `tang_console_138k_v4_bench/rtl/*`!
// Future W4 (`Chimera-Omni`) drops in via an identical `vcu_dut_w4_adapter.sv`!
// ============================================================================

`ifndef VCU_DUT_W15_ADAPTER_SV_
`define VCU_DUT_W15_ADAPTER_SV_

`default_nettype none

module vcu_dut_w15_adapter #(
    parameter int unsigned BSRAM_UOC_ENTRIES = 1024,
    parameter bit          MMU_EN            = 1'b1,
    parameter bit          PMP_EN            = 1'b1,
    parameter bit          L1D_CACHE_EN      = 1'b1,
    parameter int unsigned MAIN_RAM_KB       = 4096
) (
    input  logic         clk_dut_i,       // Gated DUT clock (`BUFGCE`)
    input  logic         clk_sys_i,       // Always-on host clock for BootROM preload
    input  logic         sys_rst_i,
    input  logic         dut_rst_i,
    input  logic         boot_from_ram_i,
    input  logic         host_clr_pmu_i,
    input  logic         host_xip_flush_i,

    // ------------------------------------------------------------------------
    // SLV0: Emulated 4 MiB Main RAM (`0x4000_0000+`, 64-bit AXI4 + 256-bit fill)
    // ------------------------------------------------------------------------
    output logic         s0_arvalid_o,
    input  logic         s0_arready_i,
    output logic [29:0]  s0_araddr_o,
    output logic [7:0]   s0_arlen_o,
    output logic [1:0]   s0_arid_o,
    output logic         s0_aruser_dma_o,
    input  logic         s0_rvalid_i,
    output logic         s0_rready_o,
    input  logic [63:0]  s0_rdata_i,
    input  logic [1:0]   s0_rresp_i,
    input  logic         s0_rlast_i,
    input  logic [1:0]   s0_rid_i,
    input  logic         s0_fill256_valid_i,
    input  logic [255:0] s0_fill256_data_i,

    output logic         s0_awvalid_o,
    input  logic         s0_awready_i,
    output logic [29:0]  s0_awaddr_o,
    output logic [1:0]   s0_awid_o,
    output logic         s0_wvalid_o,
    input  logic         s0_wready_i,
    output logic [63:0]  s0_wdata_o,
    output logic [7:0]   s0_wstrb_o,
    input  logic         s0_bvalid_i,
    output logic         s0_bready_o,
    input  logic [1:0]   s0_bresp_i,
    input  logic [1:0]   s0_bid_i,

    input  logic [63:0]  sram_pmu_rd_i,
    input  logic [63:0]  sram_pmu_wr_i,
    input  logic [63:0]  sram_pmu_oob_i,
    output logic         sram_clear_ctrs_o,

    // ------------------------------------------------------------------------
    // Downstream Dual-CS XIP Flash (`CS0#`) + QSPI PSRAM (`CS1#`) Stream
    // ------------------------------------------------------------------------
    output logic         xip_cyc_o,
    output logic         xip_stb_o,
    output logic         xip_we_o,
    output logic         xip_cs_sel_o,
    output logic [23:0]  xip_adr_o,
    output logic [63:0]  xip_wdata_o,
    output logic [7:0]   xip_wstrb_o,
    output logic         xip_abort_o,
    input  logic         xip_ack_i,
    input  logic         xip_err_i,
    input  logic [63:0]  xip_dat_i,
    input  logic         xip_busy_i,
    input  logic         spi_mmio_active_i,

    // ------------------------------------------------------------------------
    // Host Bulk AXI4 Access to 16 KiB Stage-0 BootROM (`0x8000_0000..0x8000_3FFF`)
    // ------------------------------------------------------------------------
    input  logic         h_rom_en_i,
    input  logic [7:0]   h_rom_we_i,
    input  logic [10:0]  h_rom_addr_i,
    input  logic [63:0]  h_rom_wdata_i,
    output logic [63:0]  h_rom_rdata_o,

    // ------------------------------------------------------------------------
    // Virtual Peripheral Wishbone MMIO Ports & LCD DMA Tap
    // ------------------------------------------------------------------------
    output logic         con_wb_cyc_o,
    output logic         con_wb_stb_o,
    output logic         con_wb_we_o,
    output logic [7:0]   con_wb_adr_o,
    output logic [63:0]  con_wb_dat_o,
    output logic [7:0]   con_wb_sel_o,
    input  logic         con_wb_ack_i,
    input  logic         con_wb_err_i,
    input  logic [63:0]  con_wb_dat_i,

    output logic         gpio_wb_cyc_o,
    output logic         gpio_wb_stb_o,
    output logic         gpio_wb_we_o,
    output logic [7:0]   gpio_wb_adr_o,
    output logic [63:0]  gpio_wb_dat_o,
    output logic [7:0]   gpio_wb_sel_o,
    input  logic         gpio_wb_ack_i,
    input  logic         gpio_wb_err_i,
    input  logic [63:0]  gpio_wb_dat_i,
    input  logic         gpio_irq_i,

    output logic         ws_wb_cyc_o,
    output logic         ws_wb_stb_o,
    output logic         ws_wb_we_o,
    output logic [7:0]   ws_wb_adr_o,
    output logic [63:0]  ws_wb_dat_o,
    output logic [7:0]   ws_wb_sel_o,
    input  logic         ws_wb_ack_i,
    input  logic         ws_wb_err_i,
    input  logic [63:0]  ws_wb_dat_i,

    output logic         fl_wb_cyc_o,
    output logic         fl_wb_stb_o,
    output logic         fl_wb_we_o,
    output logic [7:0]   fl_wb_adr_o,
    output logic [63:0]  fl_wb_dat_o,
    output logic [7:0]   fl_wb_sel_o,
    input  logic         fl_wb_stall_i,
    input  logic         fl_wb_ack_i,
    input  logic         fl_wb_err_i,
    input  logic [63:0]  fl_wb_dat_i,

    output logic         lcd_mmio_we_o,
    output logic [7:0]   lcd_mmio_adr_o,
    output logic [63:0]  lcd_mmio_wdat_o,
    output logic         lcd_dma_rfire_o,
    output logic [63:0]  lcd_dma_rdata_o,

    // ------------------------------------------------------------------------
    // M3 External Write-DMA Port (from `vcu_dma_coherence_inj`)
    // ------------------------------------------------------------------------
    input  logic         ext_dma_awvalid_i,
    output logic         ext_dma_awready_o,
    input  logic [63:0]  ext_dma_awaddr_i,
    input  logic [7:0]   ext_dma_awlen_i,
    input  logic [2:0]   ext_dma_awsize_i,
    input  logic [1:0]   ext_dma_awburst_i,
    input  logic         ext_dma_wvalid_i,
    output logic         ext_dma_wready_o,
    input  logic [63:0]  ext_dma_wdata_i,
    input  logic [7:0]   ext_dma_wstrb_i,
    input  logic         ext_dma_wlast_i,
    output logic         ext_dma_bvalid_o,
    input  logic         ext_dma_bready_i,
    output logic [1:0]   ext_dma_bresp_o,

    // ------------------------------------------------------------------------
    // Live Observability, PMU & Bus Trace Outputs
    // ------------------------------------------------------------------------
    output logic         chim_guest_active_o,
    output logic [2:0]   chim_pack_state_o,
    output logic         xip_flush_busy_o,
    output logic [63:0]  arch_pc_o,
    output logic [63:0]  mcycle_o,
    output logic [63:0]  minstret_o,
    output logic [63:0]  l0_hits_o,
    output logic [63:0]  l0_misses_o,
    output logic [63:0]  l1d_hits_o,
    output logic [63:0]  l1d_misses_o,
    output logic [63:0]  ic_hits_o,
    output logic [63:0]  ic_misses_o,
    output logic [63:0]  mmu_hits_o,
    output logic [63:0]  mmu_walks_o,
    output logic [63:0]  xip_hits_o,
    output logic [63:0]  xip_misses_o,
    output logic [63:0]  xip_psram_wb_o,
    output logic [63:0]  snoop_invs_o,
    output logic [63:0]  hub_snoops_o,

    output logic         trace_m0_ar_o,
    output logic         trace_m1_ar_o,
    output logic         trace_m1_aw_o,
    output logic         trace_m3_aw_o,
    output logic         trace_snoop_o,
    output logic [63:0]  trace_axi_pa_o
);

  localparam logic [3:0] SLV_CLINT   = 4'd3;
  localparam logic [3:0] SLV_CONSOLE = 4'd4;
  localparam logic [3:0] SLV_LCD     = 4'd5;
  localparam logic [3:0] SLV_GPIO    = 4'd6;
  localparam logic [3:0] SLV_WS2812  = 4'd7;
  localparam logic [3:0] SLV_FLASH   = 4'd8;
  localparam logic [3:0] SLV_L0      = 4'd9;

  // RISC-V jump trampolines at 0x8000_0000:
  //   XIP Flash boot: `lui t0, 0x20000; jalr zero, 0(t0)`
  //   Main RAM  boot: `lui t0, 0x40000; jalr zero, 0(t0)`
  localparam logic [63:0] TRAMP_XIP_FLASH = 64'h0002_8067_2000_02B7;
  localparam logic [63:0] TRAMP_MAIN_RAM  = 64'h0002_8067_4000_02B7;

  // --------------------------------------------------------------------------
  // 1. CPU & Hub Internal Wires
  // --------------------------------------------------------------------------
  logic [63:0] mtime_q, mtimecmp_q;
  logic        msip_q, irq_mtip_q;

  logic        m0_arvalid, m0_arready, m0_rvalid, m0_rready, m0_rlast;
  logic [63:0] m0_araddr, m0_rdata;
  logic [7:0]  m0_arlen;
  logic [1:0]  m0_rresp;

  logic        m1_arvalid, m1_arready, m1_rvalid, m1_rready, m1_rlast, m1_fill256_valid;
  logic [63:0] m1_araddr, m1_rdata;
  logic [7:0]  m1_arlen;
  logic [1:0]  m1_rresp;
  logic [255:0] m1_fill256_data;
  logic        m1_awvalid, m1_awready, m1_wvalid, m1_wready, m1_wlast, m1_bvalid, m1_bready;
  logic [63:0] m1_awaddr, m1_wdata;
  logic [7:0]  m1_wstrb;
  logic [1:0]  m1_bresp;

  logic        m2_arvalid, m2_arready, m2_rvalid, m2_rready, m2_rlast;
  logic [63:0] m2_araddr, m2_rdata;
  logic [1:0]  m2_rresp;

  logic        cpu_bram_if_en;
  logic [31:0] cpu_bram_if_adr;
  logic [63:0] cpu_bram_if_dat;

  logic        l0_en_q, l0_dtcm_en_q, l0_flash_inv_q, l0_clear_ctrs_q;
  logic [5:0]  ddr_lat_cyc_q;
  logic [3:0]  l0_domain_id_q;
  logic [63:0] l0_pmu_flash_invs_w, l0_pmu_scrubs_w;
  logic        l0_scrub_busy_w;

  logic        l2_en_q;
  logic [3:0]  l2_lat_cyc_q;
  logic        xip_clear_ctrs_q, xip_flush_q, sram_clear_ctrs_q;
  logic [63:0] xip_pmu_pref_iss_w, xip_pmu_pref_hits_w;
  logic [63:0] hub_txn_cnt_w, hub_err_cnt_w;
  logic        hub_timeout_alert_w;
  logic [63:0] mmu_pmu_misses_w, mmu_pmu_faults_w;

  logic        snoop_inv_valid_w, snoop_inv_ready_w;
  logic [63:0] snoop_inv_pa_w;

  /* verilator lint_off UNUSEDSIGNAL */
  logic        chim_native_bypass_w, chim_warm_clk_en_w;
  logic [63:0] chim_oob_traps_w, chim_cstack_ops_w, ext_dma_beats_w;
  logic [127:0] cpu_mbist_dout_w;
  /* verilator lint_on UNUSEDSIGNAL */

  // --------------------------------------------------------------------------
  // 2. Unmodified W1.5 v5.6 Core (`mcu_core_top`)
  // --------------------------------------------------------------------------
  mcu_core_top #(
      .RESET_PC          (64'h0000_0000_8000_0000),
      .NANO_UOC_ENTRIES  (0),
      .BSRAM_UOC_EN      (1'b1),
      .BSRAM_UOC_ENTRIES (BSRAM_UOC_ENTRIES),
      .PIPE_MUL_EN       (1'b1),
      .ICG_EN            (1'b1),
      .OPT1_AGU_EN       (1'b1),
      .OPT2_FILLOPT_EN   (1'b1),
      .OPT3_RESCHED_EN   (1'b1),
      .OPT4_FRAME_EN     (1'b1),
      .OPT5_TRACE_UOC_EN (1'b1),
      .MMU_EN            (MMU_EN),
      .PMP_EN            (PMP_EN),
      .L1D_CACHE_EN      (L1D_CACHE_EN),
      .TLB_SETS          (8)
  ) u_cpu (
      .clk_i                (clk_dut_i),
      .rst_i                (dut_rst_i),
      .imem_arvalid_o       (m0_arvalid),
      .imem_arready_i       (m0_arready),
      .imem_araddr_o        (m0_araddr),
      .imem_arlen_o         (m0_arlen),
      .imem_rvalid_i        (m0_rvalid),
      .imem_rready_o        (m0_rready),
      .imem_rdata_i         (m0_rdata),
      .imem_rresp_i         (m0_rresp),
      .imem_rlast_i         (m0_rlast),
      .dmem_arvalid_o       (m1_arvalid),
      .dmem_arready_i       (m1_arready),
      .dmem_araddr_o        (m1_araddr),
      .dmem_arlen_o         (m1_arlen),
      .dmem_rvalid_i        (m1_rvalid),
      .dmem_rready_o        (m1_rready),
      .dmem_rdata_i         (m1_rdata),
      .dmem_rresp_i         (m1_rresp),
      .dmem_rlast_i         (m1_rlast),
      .dmem_fill256_valid_i (m1_fill256_valid),
      .dmem_fill256_data_i  (m1_fill256_data),
      .dmem_awvalid_o       (m1_awvalid),
      .dmem_awready_i       (m1_awready),
      .dmem_awaddr_o        (m1_awaddr),
      .dmem_wvalid_o        (m1_wvalid),
      .dmem_wready_i        (m1_wready),
      .dmem_wdata_o         (m1_wdata),
      .dmem_wstrb_o         (m1_wstrb),
      .dmem_wlast_o         (m1_wlast),
      .dmem_bvalid_i        (m1_bvalid),
      .dmem_bready_o        (m1_bready),
      .dmem_bresp_i         (m1_bresp),
      .l0_en_i              (l0_en_q),
      .l0_dtcm_en_i         (l0_dtcm_en_q),
      .l0_flash_inv_i       (l0_flash_inv_q),
      .l0_domain_id_i       (l0_domain_id_q),
      .l0_clear_ctrs_i      (l0_clear_ctrs_q || host_clr_pmu_i),
      .l0_pmu_hits_o        (l0_hits_o),
      .l0_pmu_misses_o      (l0_misses_o),
      .l0_pmu_invs_o        (l0_pmu_flash_invs_w),
      .l0_pmu_scrubs_o      (l0_pmu_scrubs_w),
      .l0_scrub_busy_o      (l0_scrub_busy_w),
      .snoop_inv_valid_i    (snoop_inv_valid_w),
      .snoop_inv_pa_i       (snoop_inv_pa_w),
      .snoop_inv_ready_o    (snoop_inv_ready_w),
      .snoop_pmu_invs_o     (snoop_invs_o),
      .bram_if_en_o         (cpu_bram_if_en),
      .bram_if_adr_o        (cpu_bram_if_adr),
      .bram_if_dat_i        (cpu_bram_if_dat),
      .irq_msip_i           (msip_q),
      .irq_mtip_i           (irq_mtip_q),
      .irq_meip_i           (gpio_irq_i),
      .mtime_i              (mtime_q),
      .chim_guest_active_o  (chim_guest_active_o),
      .chim_native_bypass_o (chim_native_bypass_w),
      .chim_warm_clk_en_o   (chim_warm_clk_en_w),
      .chim_pack_state_o    (chim_pack_state_o),
      .chim_oob_traps_o     (chim_oob_traps_w),
      .chim_cstack_ops_o    (chim_cstack_ops_w),
      .ic_pmu_hits_o        (ic_hits_o),
      .ic_pmu_misses_o      (ic_misses_o),
      .l1d_pmu_hits_o       (l1d_hits_o),
      .l1d_pmu_misses_o     (l1d_misses_o),
      .mmu_pmu_hits_o       (mmu_hits_o),
      .mmu_pmu_misses_o     (mmu_pmu_misses_w),
      .mmu_pmu_walks_o      (mmu_walks_o),
      .mmu_pmu_faults_o     (mmu_pmu_faults_w),
      .arch_pc_o            (arch_pc_o),
      .mcycle_o             (mcycle_o),
      .minstret_o           (minstret_o),
      .dft_scan_en_i        (1'b0),
      .dft_test_mode_i      (1'b0),
      .mbist_en_i           (1'b0),
      .mbist_we_i           (1'b0),
      .mbist_sel_i          (6'd0),
      .mbist_addr_i         (11'd0),
      .mbist_din_i          (128'd0),
      .mbist_dout_o         (cpu_mbist_dout_w)
  );

  // --------------------------------------------------------------------------
  // 3. Unmodified W1.5 v5.6 64-Bit AXI4 Smart Bus Hub (`EXT_DMA_EN = 1`)
  // --------------------------------------------------------------------------
  logic         s1_arvalid, s1_arready, s1_rvalid, s1_rready, s1_rlast, s1_fill256_valid;
  logic [24:0]  s1_araddr, s1_awaddr;
  logic [7:0]   s1_arlen, s1_wstrb;
  logic [1:0]   s1_arid, s1_rresp, s1_rid, s1_awid, s1_bresp, s1_bid;
  logic [63:0]  s1_rdata, s1_wdata;
  logic [255:0] s1_fill256_data;
  logic         s1_awvalid, s1_awready, s1_wvalid, s1_wready, s1_bvalid, s1_bready;

  logic         bram_wb_cyc, bram_wb_stb, bram_wb_we, bram_ack;
  logic [31:0]  bram_wb_adr;
  logic [63:0]  bram_wb_dat_o, bram_dat;
  logic [7:0]   bram_wb_sel;

  logic         mmio_req_active_w, mmio_we_w, spi_mmio_req_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0]  mmio_adr_w, mmio_dat_w;
  logic         lcd_stall_u;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [7:0]   mmio_sel_w;
  logic [3:0]   mmio_slv_sel_w;

  logic         clint_ack, l0_mmio_ack, lcd_ack, lcd_err;
  logic [63:0]  clint_dat, l0_mmio_dat, lcd_dat;

  tang_axi4_smart_hub #(
      .PIPE_MASTER    (1'b1),
      .PIPE_MASTER_WR (1'b1),
      .PIPE_SLAVE     (1'b1),
      .AGING_MAX      (16),
      .TIMEOUT_CYCLES (262144),
      .EXT_DMA_EN     (1'b1)
  ) u_axi_hub (
      .clk_i              (clk_dut_i),
      .rst_i              (dut_rst_i),
      .clear_ctrs_i       (xip_clear_ctrs_q || host_clr_pmu_i),
      .m0_arvalid_i       (m0_arvalid),
      .m0_arready_o       (m0_arready),
      .m0_araddr_i        (m0_araddr),
      .m0_arlen_i         (m0_arlen),
      .m0_rvalid_o        (m0_rvalid),
      .m0_rready_i        (m0_rready),
      .m0_rdata_o         (m0_rdata),
      .m0_rresp_o         (m0_rresp),
      .m0_rlast_o         (m0_rlast),
      .m1_arvalid_i       (m1_arvalid),
      .m1_arready_o       (m1_arready),
      .m1_araddr_i        (m1_araddr),
      .m1_arlen_i         (m1_arlen),
      .m1_rvalid_o        (m1_rvalid),
      .m1_rready_i        (m1_rready),
      .m1_rdata_o         (m1_rdata),
      .m1_rresp_o         (m1_rresp),
      .m1_rlast_o         (m1_rlast),
      .m1_fill256_valid_o (m1_fill256_valid),
      .m1_fill256_data_o  (m1_fill256_data),
      .m1_awvalid_i       (m1_awvalid),
      .m1_awready_o       (m1_awready),
      .m1_awaddr_i        (m1_awaddr),
      .m1_wvalid_i        (m1_wvalid),
      .m1_wready_o        (m1_wready),
      .m1_wdata_i         (m1_wdata),
      .m1_wstrb_i         (m1_wstrb),
      .m1_wlast_i         (m1_wlast),
      .m1_bvalid_o        (m1_bvalid),
      .m1_bready_i        (m1_bready),
      .m1_bresp_o         (m1_bresp),
      .m2_arvalid_i       (m2_arvalid),
      .m2_arready_o       (m2_arready),
      .m2_araddr_i        (m2_araddr),
      .m2_rvalid_o        (m2_rvalid),
      .m2_rready_i        (m2_rready),
      .m2_rdata_o         (m2_rdata),
      .m2_rresp_o         (m2_rresp),
      .m2_rlast_o         (m2_rlast),
      .m3_awvalid_i       (ext_dma_awvalid_i),
      .m3_awready_o       (ext_dma_awready_o),
      .m3_awaddr_i        (ext_dma_awaddr_i),
      .m3_awlen_i         (ext_dma_awlen_i),
      .m3_awsize_i        (ext_dma_awsize_i),
      .m3_awburst_i       (ext_dma_awburst_i),
      .m3_wvalid_i        (ext_dma_wvalid_i),
      .m3_wready_o        (ext_dma_wready_o),
      .m3_wdata_i         (ext_dma_wdata_i),
      .m3_wstrb_i         (ext_dma_wstrb_i),
      .m3_wlast_i         (ext_dma_wlast_i),
      .m3_bvalid_o        (ext_dma_bvalid_o),
      .m3_bready_i        (ext_dma_bready_i),
      .m3_bresp_o         (ext_dma_bresp_o),
      .snoop_inv_valid_o  (snoop_inv_valid_w),
      .snoop_inv_pa_o     (snoop_inv_pa_w),
      .snoop_inv_ready_i  (snoop_inv_ready_w),
      .ext_dma_beats_o    (ext_dma_beats_w),
      .ext_dma_snoops_o   (hub_snoops_o),
      .s0_arvalid_o       (s0_arvalid_o),
      .s0_arready_i       (s0_arready_i),
      .s0_araddr_o        (s0_araddr_o),
      .s0_arlen_o         (s0_arlen_o),
      .s0_arid_o          (s0_arid_o),
      .s0_aruser_dma_o    (s0_aruser_dma_o),
      .s0_rvalid_i        (s0_rvalid_i),
      .s0_rready_o        (s0_rready_o),
      .s0_rdata_i         (s0_rdata_i),
      .s0_rresp_i         (s0_rresp_i),
      .s0_rlast_i         (s0_rlast_i),
      .s0_rid_i           (s0_rid_i),
      .s0_fill256_valid_i (s0_fill256_valid_i),
      .s0_fill256_data_i  (s0_fill256_data_i),
      .s0_awvalid_o       (s0_awvalid_o),
      .s0_awready_i       (s0_awready_i),
      .s0_awaddr_o        (s0_awaddr_o),
      .s0_awid_o          (s0_awid_o),
      .s0_wvalid_o        (s0_wvalid_o),
      .s0_wready_i        (s0_wready_i),
      .s0_wdata_o         (s0_wdata_o),
      .s0_wstrb_o         (s0_wstrb_o),
      .s0_bvalid_i        (s0_bvalid_i),
      .s0_bready_o        (s0_bready_o),
      .s0_bresp_i         (s0_bresp_i),
      .s0_bid_i           (s0_bid_i),
      .s1_arvalid_o       (s1_arvalid),
      .s1_arready_i       (s1_arready),
      .s1_araddr_o        (s1_araddr),
      .s1_arlen_o         (s1_arlen),
      .s1_arid_o          (s1_arid),
      .s1_rvalid_i        (s1_rvalid),
      .s1_rready_o        (s1_rready),
      .s1_rdata_i         (s1_rdata),
      .s1_rresp_i         (s1_rresp),
      .s1_rlast_i         (s1_rlast),
      .s1_rid_i           (s1_rid),
      .s1_fill256_valid_i (s1_fill256_valid),
      .s1_fill256_data_i  (s1_fill256_data),
      .s1_awvalid_o       (s1_awvalid),
      .s1_awready_i       (s1_awready),
      .s1_awaddr_o        (s1_awaddr),
      .s1_awid_o          (s1_awid),
      .s1_wvalid_o        (s1_wvalid),
      .s1_wready_i        (s1_wready),
      .s1_wdata_o         (s1_wdata),
      .s1_wstrb_o         (s1_wstrb),
      .s1_bvalid_i        (s1_bvalid),
      .s1_bready_o        (s1_bready),
      .s1_bresp_i         (s1_bresp),
      .s1_bid_i           (s1_bid),
      .bram_wb_cyc_o      (bram_wb_cyc),
      .bram_wb_stb_o      (bram_wb_stb),
      .bram_wb_we_o       (bram_wb_we),
      .bram_wb_adr_o      (bram_wb_adr),
      .bram_wb_dat_o      (bram_wb_dat_o),
      .bram_wb_sel_o      (bram_wb_sel),
      .bram_wb_ack_i      (bram_ack),
      .bram_wb_err_i      (1'b0),
      .bram_wb_dat_i      (bram_dat),
      .mmio_req_active_o  (mmio_req_active_w),
      .mmio_we_o          (mmio_we_w),
      .mmio_adr_o         (mmio_adr_w),
      .mmio_dat_o         (mmio_dat_w),
      .mmio_sel_o         (mmio_sel_w),
      .mmio_slv_sel_o     (mmio_slv_sel_w),
      .spi_mmio_req_o     (spi_mmio_req_w),
      .fl_stall_i         (fl_wb_stall_i),
      .clint_ack_i        (clint_ack),                             .clint_dat_i   (clint_dat),
      .con_ack_i          (con_wb_ack_i),  .con_err_i (con_wb_err_i),  .con_dat_i (con_wb_dat_i),
      .lcd_ack_i          (lcd_ack),       .lcd_err_i (lcd_err),       .lcd_dat_i (lcd_dat),
      .gpio_ack_i         (gpio_wb_ack_i), .gpio_err_i(gpio_wb_err_i), .gpio_dat_i(gpio_wb_dat_i),
      .ws_ack_i           (ws_wb_ack_i),   .ws_err_i  (ws_wb_err_i),   .ws_dat_i  (ws_wb_dat_i),
      .fl_ack_i           (fl_wb_ack_i),   .fl_err_i  (fl_wb_err_i),   .fl_dat_i  (fl_wb_dat_i),
      .l0_mmio_ack_i      (l0_mmio_ack),                           .l0_mmio_dat_i (l0_mmio_dat),
      .perf_txn_cnt_o     (hub_txn_cnt_w),
      .perf_err_cnt_o     (hub_err_cnt_w),
      .timeout_alert_o    (hub_timeout_alert_w)
  );

  // --------------------------------------------------------------------------
  // 4. Unmodified 32 KiB 2-Way Dual-CS XIP Flash / QSPI PSRAM Cache+Prefetcher
  // --------------------------------------------------------------------------
  tang_xip_cache_prefetch #(
      .LINES       (1024),
      .RO_XIP_ONLY (1'b0)
  ) u_xip_cache (
      .clk_i                 (clk_dut_i),
      .rst_i                 (dut_rst_i),
      .clear_ctrs_i          (xip_clear_ctrs_q || host_clr_pmu_i),
      .flush_i               (xip_flush_q || host_xip_flush_i),
      .s_axi_arvalid_i       (s1_arvalid),
      .s_axi_arready_o       (s1_arready),
      .s_axi_araddr_i        (s1_araddr),
      .s_axi_arlen_i         (s1_arlen),
      .s_axi_arid_i          (s1_arid),
      .s_axi_rvalid_o        (s1_rvalid),
      .s_axi_rready_i        (s1_rready),
      .s_axi_rdata_o         (s1_rdata),
      .s_axi_rresp_o         (s1_rresp),
      .s_axi_rlast_o         (s1_rlast),
      .s_axi_rid_o           (s1_rid),
      .s_axi_fill256_valid_o (s1_fill256_valid),
      .s_axi_fill256_data_o  (s1_fill256_data),
      .s_axi_awvalid_i       (s1_awvalid),
      .s_axi_awready_o       (s1_awready),
      .s_axi_awaddr_i        (s1_awaddr),
      .s_axi_awid_i          (s1_awid),
      .s_axi_wvalid_i        (s1_wvalid),
      .s_axi_wready_o        (s1_wready),
      .s_axi_wdata_i         (s1_wdata),
      .s_axi_wstrb_i         (s1_wstrb),
      .s_axi_bvalid_o        (s1_bvalid),
      .s_axi_bready_i        (s1_bready),
      .s_axi_bresp_o         (s1_bresp),
      .s_axi_bid_o           (s1_bid),
      .spi_mmio_req_i        (spi_mmio_req_w),
      .spi_mmio_active_i     (spi_mmio_active_i),
      .xip_cyc_o             (xip_cyc_o),
      .xip_stb_o             (xip_stb_o),
      .xip_we_o              (xip_we_o),
      .xip_cs_sel_o          (xip_cs_sel_o),
      .xip_adr_o             (xip_adr_o),
      .xip_wdata_o           (xip_wdata_o),
      .xip_wstrb_o           (xip_wstrb_o),
      .xip_abort_o           (xip_abort_o),
      .xip_ack_i             (xip_ack_i),
      .xip_err_i             (xip_err_i),
      .xip_dat_i             (xip_dat_i),
      .xip_busy_i            (xip_busy_i),
      .pmu_hits_o            (xip_hits_o),
      .pmu_misses_o          (xip_misses_o),
      .pmu_pref_issued_o     (xip_pmu_pref_iss_w),
      .pmu_pref_hits_o       (xip_pmu_pref_hits_w),
      .pmu_psram_wb_o        (xip_psram_wb_o),
      .xip_flush_busy_o      (xip_flush_busy_o)
  );

  // --------------------------------------------------------------------------
  // 5. Dual-Access 16 KiB Stage-0 BootROM (`0x8000_0000 .. 0x8000_3FFF`)
  //    Serves built-in XIP/RAM jump trampoline at word 0 until host writes word 0!
  // --------------------------------------------------------------------------
  (* ram_style = "block" *)
  logic [63:0] bootrom_mem_q [0:2047];
  logic        word0_custom_q;
  logic [63:0] rom_if_rd_q;
  logic        rom_if_is0_q;
  logic [63:0] rom_wb_rd_q;
  logic        rom_wb_is0_q;
  logic        rom_wb_ack_q;
  logic [63:0] rom_host_rd_q;
  logic        rom_host_is0_q;

  wire [63:0] default_tramp_c = boot_from_ram_i ? TRAMP_MAIN_RAM : TRAMP_XIP_FLASH;

  // Port A (CPU I-Fetch on `clk_dut_i`)
  always_ff @(posedge clk_dut_i) begin
    if (cpu_bram_if_en) begin
      rom_if_rd_q  <= bootrom_mem_q[cpu_bram_if_adr[13:3]];
      rom_if_is0_q <= (cpu_bram_if_adr[13:3] == 11'd0);
    end
  end
  assign cpu_bram_if_dat = (rom_if_is0_q && !word0_custom_q) ? default_tramp_c : rom_if_rd_q;

  // Port B (Arbitrated between Host preload on `clk_sys_i` and DUT WB on `clk_dut_i`;
  // note `clk_sys_i` and `clk_dut_i` are phase-aligned matched BUFGCE clocks!)
  wire dut_rom_req_c = bram_wb_cyc && bram_wb_stb && !rom_wb_ack_q;
  always_ff @(posedge clk_sys_i) begin
    if (sys_rst_i) begin
      word0_custom_q <= 1'b0;
      rom_host_is0_q <= 1'b0;
    end else if (h_rom_en_i) begin
      for (int b = 0; b < 8; b++) begin
        if (h_rom_we_i[b]) begin
          bootrom_mem_q[h_rom_addr_i][b*8 +: 8] <= h_rom_wdata_i[b*8 +: 8];
        end
      end
      if ((|h_rom_we_i) && (h_rom_addr_i == 11'd0)) begin
        word0_custom_q <= 1'b1;
      end
      rom_host_rd_q  <= bootrom_mem_q[h_rom_addr_i];
      rom_host_is0_q <= (h_rom_addr_i == 11'd0);
    end else if (dut_rom_req_c) begin
      if (bram_wb_we) begin
        for (int b = 0; b < 8; b++) begin
          if (bram_wb_sel[b]) begin
            bootrom_mem_q[bram_wb_adr[13:3]][b*8 +: 8] <= bram_wb_dat_o[b*8 +: 8];
          end
        end
        if ((|bram_wb_sel) && (bram_wb_adr[13:3] == 11'd0)) begin
          word0_custom_q <= 1'b1;
        end
      end
    end
  end

  always_ff @(posedge clk_dut_i) begin
    if (dut_rst_i) begin
      rom_wb_ack_q <= 1'b0;
      rom_wb_rd_q  <= 64'd0;
      rom_wb_is0_q <= 1'b0;
    end else begin
      rom_wb_ack_q <= 1'b0;
      if (dut_rom_req_c && !h_rom_en_i) begin
        rom_wb_ack_q <= 1'b1;
        rom_wb_rd_q  <= bootrom_mem_q[bram_wb_adr[13:3]];
        rom_wb_is0_q <= (bram_wb_adr[13:3] == 11'd0);
      end
    end
  end

  assign bram_ack      = rom_wb_ack_q;
  assign bram_dat      = (rom_wb_is0_q && !word0_custom_q) ? default_tramp_c : rom_wb_rd_q;
  assign h_rom_rdata_o = (rom_host_is0_q && !word0_custom_q) ? default_tramp_c : rom_host_rd_q;

  // --------------------------------------------------------------------------
  // 6. Unmodified ST7735S LCD SPI DMA Streamer (`0x1001_0000`, Master `M2`)
  // --------------------------------------------------------------------------
  /* verilator lint_off UNUSEDSIGNAL */
  logic lcd_sck_u, lcd_rst_n_u, lcd_dc_u, lcd_sda_u, lcd_cs_n_u;
  /* verilator lint_on UNUSEDSIGNAL */

  tang_st7735s_spi_dma #(.DEFAULT_HALF_DIV(1)) u_st7735s (
      .clk_i         (clk_dut_i),
      .rst_i         (dut_rst_i),
      .wb_cyc_i      (mmio_req_active_w && (mmio_slv_sel_w == SLV_LCD)),
      .wb_stb_i      (mmio_req_active_w && (mmio_slv_sel_w == SLV_LCD)),
      .wb_we_i       (mmio_we_w),
      .wb_adr_i      (mmio_adr_w[7:0]),
      .wb_dat_i      (mmio_dat_w),
      .wb_sel_i      (mmio_sel_w),
      .wb_stall_o    (lcd_stall_u),
      .wb_ack_o      (lcd_ack),
      .wb_err_o      (lcd_err),
      .wb_dat_o      (lcd_dat),
      .dma_arvalid_o (m2_arvalid),
      .dma_arready_i (m2_arready),
      .dma_araddr_o  (m2_araddr),
      .dma_rvalid_i  (m2_rvalid),
      .dma_rready_o  (m2_rready),
      .dma_rresp_i   (m2_rresp),
      .dma_rlast_i   (m2_rlast),
      .dma_rdata_i   (m2_rdata),
      .lcd_sck_o     (lcd_sck_u),
      .lcd_rst_no    (lcd_rst_n_u),
      .lcd_dc_o      (lcd_dc_u),
      .lcd_sda_o     (lcd_sda_u),
      .lcd_cs_no     (lcd_cs_n_u)
  );

  assign lcd_mmio_we_o   = mmio_req_active_w && (mmio_slv_sel_w == SLV_LCD) && mmio_we_w;
  assign lcd_mmio_adr_o  = mmio_adr_w[7:0];
  assign lcd_mmio_wdat_o = mmio_dat_w;
  assign lcd_dma_rfire_o = m2_rvalid && m2_rready;
  assign lcd_dma_rdata_o = m2_rdata;

  // --------------------------------------------------------------------------
  // 7. CLINT (`0x0200_0000`) & L0/PMU MMIO (`0x1005_0000`) matching `soc_regs.h`
  // --------------------------------------------------------------------------
  always_ff @(posedge clk_dut_i) begin
    if (dut_rst_i) begin
      mtime_q           <= 64'd0;
      mtimecmp_q        <= 64'hFFFF_FFFF_FFFF_FFFF;
      msip_q            <= 1'b0;
      irq_mtip_q        <= 1'b0;
      clint_ack         <= 1'b0;
      clint_dat         <= 64'd0;
      l0_mmio_ack       <= 1'b0;
      l0_mmio_dat       <= 64'd0;
      l0_en_q           <= 1'b1;
      l0_dtcm_en_q      <= 1'b0;
      l0_flash_inv_q    <= 1'b0;
      l0_clear_ctrs_q   <= 1'b0;
      ddr_lat_cyc_q     <= 6'd16;
      l0_domain_id_q    <= 4'd0;
      l2_en_q           <= 1'b1;
      l2_lat_cyc_q      <= 4'd5;
      xip_clear_ctrs_q  <= 1'b0;
      xip_flush_q       <= 1'b0;
      sram_clear_ctrs_q <= 1'b0;
    end else begin
      mtime_q           <= mtime_q + 64'd1;
      irq_mtip_q        <= (mtime_q >= mtimecmp_q);
      clint_ack         <= 1'b0;
      l0_mmio_ack       <= 1'b0;
      l0_flash_inv_q    <= 1'b0;
      l0_clear_ctrs_q   <= 1'b0;
      xip_clear_ctrs_q  <= 1'b0;
      xip_flush_q       <= 1'b0;
      sram_clear_ctrs_q <= 1'b0;

      if (mmio_req_active_w) begin
        if (mmio_slv_sel_w == SLV_CLINT) begin
          clint_ack <= 1'b1;
          if (mmio_we_w) begin
            clint_dat <= 64'd0;
            if (mmio_adr_w[15:3] == 13'h0000) begin
              if (mmio_sel_w[0]) msip_q <= mmio_dat_w[0];
            end else if (mmio_adr_w[15:3] == 13'h0800) begin
              for (int b = 0; b < 8; b++)
                if (mmio_sel_w[b]) mtimecmp_q[b*8 +: 8] <= mmio_dat_w[b*8 +: 8];
            end else if (mmio_adr_w[15:3] == 13'h17FF) begin
              for (int b = 0; b < 8; b++)
                if (mmio_sel_w[b]) mtime_q[b*8 +: 8] <= mmio_dat_w[b*8 +: 8];
            end
          end else begin
            if (mmio_adr_w[15:3] == 13'h0000)      clint_dat <= {63'd0, msip_q};
            else if (mmio_adr_w[15:3] == 13'h0800) clint_dat <= mtimecmp_q;
            else if (mmio_adr_w[15:3] == 13'h17FF) clint_dat <= mtime_q;
            else                                   clint_dat <= 64'd0;
          end
        end else if (mmio_slv_sel_w == SLV_L0) begin
          l0_mmio_ack <= 1'b1;
          if (mmio_we_w) begin
            l0_mmio_dat <= 64'd0;
            if (mmio_adr_w[7:0] == 8'h00) begin
              l0_en_q         <= mmio_dat_w[0];
              l0_flash_inv_q  <= mmio_dat_w[1] || (mmio_dat_w[19:16] != l0_domain_id_q);
              l0_dtcm_en_q    <= mmio_dat_w[2];
              ddr_lat_cyc_q   <= mmio_dat_w[13:8];
              l0_domain_id_q  <= mmio_dat_w[19:16];
              l0_clear_ctrs_q <= mmio_dat_w[24];
            end else if (mmio_adr_w[7:0] == 8'h38) begin
              sram_clear_ctrs_q <= mmio_dat_w[0];
            end else if (mmio_adr_w[7:0] == 8'h40) begin
              l2_en_q           <= mmio_dat_w[0];
              l2_lat_cyc_q      <= mmio_dat_w[11:8];
              sram_clear_ctrs_q <= mmio_dat_w[24];
            end else if (mmio_adr_w[7:0] == 8'h88) begin
              xip_clear_ctrs_q  <= mmio_dat_w[0];
              xip_flush_q       <= mmio_dat_w[1];
            end
          end else begin
            unique case (mmio_adr_w[7:0])
              8'h00:   l0_mmio_dat <= {32'd0, l0_scrub_busy_w, 11'd0,
                                       l0_domain_id_q, 2'd0, ddr_lat_cyc_q, 5'd0, l0_dtcm_en_q, 1'b0, l0_en_q};
              8'h08:   l0_mmio_dat <= l0_hits_o;
              8'h10:   l0_mmio_dat <= l0_misses_o;
              8'h18:   l0_mmio_dat <= l0_pmu_flash_invs_w;
              8'h20:   l0_mmio_dat <= l0_pmu_scrubs_w;
              8'h28:   l0_mmio_dat <= l1d_hits_o;
              8'h30:   l0_mmio_dat <= l1d_misses_o;
              8'h38:   l0_mmio_dat <= {32'd0, 16'(MAIN_RAM_KB), 10'd0, xip_flush_busy_o,
                                       1'b0, 1'b1, L1D_CACHE_EN, PMP_EN, MMU_EN};
              8'h40:   l0_mmio_dat <= {32'd0, 1'b0, 1'b1, 1'b0, 17'd0, l2_lat_cyc_q, 7'd0, l2_en_q};
              8'h48:   l0_mmio_dat <= sram_pmu_rd_i;
              8'h50:   l0_mmio_dat <= 64'd0;
              8'h58:   l0_mmio_dat <= 64'd0;
              8'h60:   l0_mmio_dat <= sram_pmu_rd_i + sram_pmu_wr_i;
              8'h68:   l0_mmio_dat <= sram_pmu_rd_i;
              8'h70:   l0_mmio_dat <= sram_pmu_wr_i;
              8'h78:   l0_mmio_dat <= ic_hits_o;
              8'h80:   l0_mmio_dat <= ic_misses_o;
              8'h88:   l0_mmio_dat <= xip_hits_o;
              8'h90:   l0_mmio_dat <= xip_misses_o;
              8'h98:   l0_mmio_dat <= xip_pmu_pref_iss_w;
              8'hA0:   l0_mmio_dat <= xip_pmu_pref_hits_w;
              8'hA8:   l0_mmio_dat <= hub_txn_cnt_w;
              8'hB0:   l0_mmio_dat <= hub_err_cnt_w;
              8'hB8:   l0_mmio_dat <= {62'd0, xip_flush_busy_o, hub_timeout_alert_w};
              8'hC0:   l0_mmio_dat <= xip_psram_wb_o;
              8'hC8:   l0_mmio_dat <= mmu_hits_o;
              8'hD0:   l0_mmio_dat <= mmu_pmu_misses_w;
              8'hD8:   l0_mmio_dat <= mmu_walks_o;
              8'hE0:   l0_mmio_dat <= mmu_pmu_faults_w;
              8'hE8:   l0_mmio_dat <= sram_pmu_rd_i;
              8'hF0:   l0_mmio_dat <= sram_pmu_wr_i;
              8'hF8:   l0_mmio_dat <= sram_pmu_oob_i;
              default: l0_mmio_dat <= 64'd0;
            endcase
          end
        end
      end
    end
  end

  assign sram_clear_ctrs_o = sram_clear_ctrs_q || host_clr_pmu_i;

  // Virtual Peripheral Wishbone Routing
  assign con_wb_cyc_o  = mmio_req_active_w && (mmio_slv_sel_w == SLV_CONSOLE);
  assign con_wb_stb_o  = con_wb_cyc_o;
  assign con_wb_we_o   = mmio_we_w;
  assign con_wb_adr_o  = mmio_adr_w[7:0];
  assign con_wb_dat_o  = mmio_dat_w;
  assign con_wb_sel_o  = mmio_sel_w;

  assign gpio_wb_cyc_o = mmio_req_active_w && (mmio_slv_sel_w == SLV_GPIO);
  assign gpio_wb_stb_o = gpio_wb_cyc_o;
  assign gpio_wb_we_o  = mmio_we_w;
  assign gpio_wb_adr_o = mmio_adr_w[7:0];
  assign gpio_wb_dat_o = mmio_dat_w;
  assign gpio_wb_sel_o = mmio_sel_w;

  assign ws_wb_cyc_o   = mmio_req_active_w && (mmio_slv_sel_w == SLV_WS2812);
  assign ws_wb_stb_o   = ws_wb_cyc_o;
  assign ws_wb_we_o    = mmio_we_w;
  assign ws_wb_adr_o   = mmio_adr_w[7:0];
  assign ws_wb_dat_o   = mmio_dat_w;
  assign ws_wb_sel_o   = mmio_sel_w;

  assign fl_wb_cyc_o   = mmio_req_active_w && (mmio_slv_sel_w == SLV_FLASH);
  assign fl_wb_stb_o   = fl_wb_cyc_o;
  assign fl_wb_we_o    = mmio_we_w;
  assign fl_wb_adr_o   = mmio_adr_w[7:0];
  assign fl_wb_dat_o   = mmio_dat_w;
  assign fl_wb_sel_o   = mmio_sel_w;

  // Bus Trace Taps
  assign trace_m0_ar_o = m0_arvalid && m0_arready;
  assign trace_m1_ar_o = m1_arvalid && m1_arready;
  assign trace_m1_aw_o = m1_awvalid && m1_awready;
  assign trace_m3_aw_o = ext_dma_awvalid_i && ext_dma_awready_o;
  assign trace_snoop_o = snoop_inv_valid_w && snoop_inv_ready_w;
  assign trace_axi_pa_o = trace_snoop_o ? snoop_inv_pa_w :
                          trace_m3_aw_o ? ext_dma_awaddr_i :
                          trace_m1_aw_o ? m1_awaddr :
                          trace_m1_ar_o ? m1_araddr : m0_araddr;

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_w15_ad_w = |{cpu_bram_if_adr[31:14], cpu_bram_if_adr[2:0],
                           bram_wb_adr[31:14], bram_wb_adr[2:0]};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : vcu_dut_w15_adapter

`default_nettype wire
`endif // VCU_DUT_W15_ADAPTER_SV_
