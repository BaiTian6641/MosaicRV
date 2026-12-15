// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_console_138k_soc_top.sv -- Clean Structural SoC Top-Level for Sipeed
// Tang Console 138K (`GW5AST-LV138PG484AC1/I0`) Mini Mosaic RV v4.1 Benchmark
// & Stress Showcase.
//
// v4.1 Canonical High-IPC + Split-Channel AXI4 + XIP Cache+Prefetcher Topology:
//   * `rtl/mcu_core/*` : Modular High-IPC RV64IMACB + Zicond + Experimental RVV
//                        + Pipelined Chimera-Nano MCU Core (`u_cpu`) with
//                        CORE-INTERNAL UNMODIFIED Canonical `mosaic_tile_l0`
//                        (2 KiB, 0-stall 1-cyc hit!) + 32 KiB L1 I-Cache
//   * `rtl/soc/tang_axi4_xbar.sv` : 3-Master x 4-Slave Split-Channel AXI4
//                        Crossbar (M0 I-Side R, M1 D-Side Split R/W, M2 LCD DMA R)
//   * `rtl/mem/*`      : 16 KiB Stage-0 BootROM (8 DPB) + 32 KiB Hardware XIP
//                        Cache + Autonomous Next-Line Stream Prefetcher +
//                        64 KiB 256-Bit-Wide Write-Back L2 Cache (direct 256b
//                        wide fill to core-internal L0!) + Real 1 GiB DDR3 EMIF
//   * `rtl/soc/*`      : CLINT, UART+USB CDC, AXI4 ST7735S SPI DMA, GPIO/LED,
//                        WS2812, W25Q64 Mode-0 SPI Flash (MMIO + XIP abort).
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
// ============================================================================

`ifndef TANG_CONSOLE_138K_SOC_TOP_SV_
`define TANG_CONSOLE_138K_SOC_TOP_SV_

`default_nettype none

module tang_console_138k_soc_top #(
    parameter int unsigned CLK_HZ            = 10_000_000,
    parameter int unsigned UART_BAUD         = 115_200,
    parameter int unsigned UART_BAUD_DIV     = 0,
    parameter int unsigned BRAM_WORDS        = 2048,       // 16 KiB Stage-0 BootROM (8 x DPB)
    parameter              INIT_HEX          = "fw/bootrom/bootrom.hex",
    parameter int unsigned DDR_SIM_WORDS     = 524288,     // 4 MiB in sim (1 GiB on FPGA)
    parameter bit          SIM_DDR_LATENCY   = 1'b1,
    parameter bit          DDR_COMPACT_MAP   = 1'b0,
    parameter bit          ENABLE_DDR3_PINS  = 1'b0,
    parameter int unsigned NANO_UOC_ENTRIES  = 0,
    parameter bit          BSRAM_UOC_EN      = 1'b1,
    parameter int unsigned BSRAM_UOC_ENTRIES = 4096,
    parameter bit          PIPE_MUL_EN       = 1'b1,
    parameter bit          ICG_EN            = 1'b1,
    parameter bit          OPT1_AGU_EN       = 1'b1,
    parameter bit          OPT2_FILLOPT_EN   = 1'b1,
    parameter bit          OPT3_RESCHED_EN   = 1'b1,
    parameter bit          OPT4_FRAME_EN     = 1'b1,
    parameter bit          OPT5_TRACE_UOC_EN = 1'b1,
    parameter int unsigned POR_CYCLES        = 255,
    parameter int unsigned BTN_DEBOUNCE_CYC  = 100_000,
    parameter int unsigned BTN_SOFTRST_CYC   = 20_000_000,
    parameter int unsigned WS2812_RST_CYC    = 3000,
    parameter int unsigned LCD_SPI_HALF_DIV  = 1,
    parameter int unsigned USB_RST_CYCLES    = 120
) (
    input  logic        sys_clk,

    input  logic        btn_a_n,
    input  logic        btn_b_n,

    output logic        lcd_sck,
    output logic        lcd_rst_n,
    output logic        lcd_dc,
    output logic        lcd_sda,
    output logic        lcd_cs_n,

    output logic [7:0]  pmod_led,
    output logic        ws2812_dout,

    output logic        txp,
    input  logic        rxp,

    inout  wire         usb_dp,
    inout  wire         usb_dn,

    output logic        flash_sck,
    output logic        flash_cs_n,
    output logic        flash_mosi,
    input  logic        flash_miso

`ifdef SIM_EXT_USB_CLK
    ,
    input  logic        sim_usb_clk_48m,
    input  logic        sim_ext_rst
`elsif GOWIN_EXT_PLL
    ,
    input  logic        pll_usb_clk_48m,
    input  logic        pll_ext_rst
`endif

`ifdef GOWIN_DDR3_EMIF
    ,
    input  logic        ddr_ref_clk_i,
    input  logic        ddr_mem_clk_i,
    input  logic        ddr_pll_lock_i,
    output logic        ddr_pll_stop_o
`endif

`ifdef TANG138K_ENABLE_DDR3_PINS
    ,
    output logic [14:0] ddr_addr,
    output logic [2:0]  ddr_bank,
    inout  wire  [31:0] ddr_dq,
    inout  wire  [3:0]  ddr_dqs,
    inout  wire  [3:0]  ddr_dqs_n,
    output logic [3:0]  ddr_dm,
    output logic        ddr_ck,
    output logic        ddr_ck_n,
    output logic        ddr_cke,
    output logic        ddr_cs,
    output logic        ddr_ras,
    output logic        ddr_cas,
    output logic        ddr_we,
    output logic        ddr_odt,
    output logic        ddr_reset_n
`endif
);

  localparam logic [3:0] SLV_CLINT   = 4'd3;
  localparam logic [3:0] SLV_CONSOLE = 4'd4;
  localparam logic [3:0] SLV_LCD     = 4'd5;
  localparam logic [3:0] SLV_GPIO    = 4'd6;
  localparam logic [3:0] SLV_WS2812  = 4'd7;
  localparam logic [3:0] SLV_FLASH   = 4'd8;
  localparam logic [3:0] SLV_L0      = 4'd9;

  // =========================================================================
  // 1. Synchronous Power-On Reset + Dual-Button Soft-Reset + USB Clock Sync
  // =========================================================================
  /* verilator lint_off PROCASSINIT */
  logic [7:0] por_cnt_q = 8'd0;
  logic       soc_rst_q = 1'b1;
  /* verilator lint_on PROCASSINIT */
  logic       soft_rst_req_w;
  logic       ext_rst_c;

`ifdef SIM_EXT_USB_CLK
  assign ext_rst_c = sim_ext_rst;
`elsif GOWIN_EXT_PLL
  assign ext_rst_c = pll_ext_rst;
`else
  assign ext_rst_c = 1'b0;
`endif

  always_ff @(posedge sys_clk) begin : ff_por
    if (ext_rst_c || soft_rst_req_w) begin
      por_cnt_q <= 8'd0;
      soc_rst_q <= 1'b1;
    end else if (por_cnt_q < 8'(POR_CYCLES)) begin
      por_cnt_q <= por_cnt_q + 8'd1;
      soc_rst_q <= 1'b1;
    end else begin
      soc_rst_q <= 1'b0;
    end
  end

  logic       usb_clk_48m_w, usb_pll_lock_w;
  logic [1:0] usb_rst_sync_q;
`ifdef GOWIN_EXT_PLL
  assign usb_clk_48m_w  = pll_usb_clk_48m;
  assign usb_pll_lock_w = !pll_ext_rst;
`elsif SIM_EXT_USB_CLK
  assign usb_clk_48m_w  = sim_usb_clk_48m;
  assign usb_pll_lock_w = 1'b1;
`else
  assign usb_clk_48m_w  = sys_clk;
  assign usb_pll_lock_w = 1'b1;
`endif

  always_ff @(posedge usb_clk_48m_w) begin : ff_usb_rst_sync
    if (soc_rst_q || !usb_pll_lock_w) usb_rst_sync_q <= 2'b11;
    else                              usb_rst_sync_q <= {usb_rst_sync_q[0], 1'b0};
  end
  wire usb_rst_c = usb_rst_sync_q[1];

  // =========================================================================
  // 2. Modular High-IPC MCU Core (`mcu_core_top` + Core-Internal Tile-L0!)
  // =========================================================================
  logic [63:0] mtime_q, mtimecmp_q;
  logic        msip_q, irq_mtip_q, gpio_irq_w;

  // M0: CPU I-Side AXI4 Read-Only
  logic        m0_arvalid, m0_arready, m0_rvalid, m0_rready, m0_rlast;
  logic [63:0] m0_araddr, m0_rdata;
  logic [7:0]  m0_arlen;
  logic [1:0]  m0_rresp;

  // M1: CPU D-Side Split-Channel AXI4 (R + W decoupled + 256b Tile-L0 fill!)
  logic        m1_arvalid, m1_arready, m1_rvalid, m1_rready, m1_rlast, m1_fill256_valid;
  logic [63:0] m1_araddr, m1_rdata;
  logic [1:0]  m1_rresp;
  logic [255:0] m1_fill256_data;
  logic        m1_awvalid, m1_awready, m1_wvalid, m1_wready, m1_wlast, m1_bvalid, m1_bready;
  logic [63:0] m1_awaddr, m1_wdata;
  logic [7:0]  m1_wstrb;
  logic [1:0]  m1_bresp;

  // M2: ST7735S LCD DMA AXI4 Read-Only
  logic        m2_arvalid, m2_arready, m2_rvalid, m2_rready, m2_rlast;
  logic [63:0] m2_araddr, m2_rdata;
  logic [1:0]  m2_rresp;

  // Port-A Stage-0 BRAM I-Fetch
  logic        cpu_bram_if_en;
  logic [31:0] cpu_bram_if_adr;
  logic [63:0] cpu_bram_if_dat;

  // L0 / L2 / XIP Control & PMU Telemetry
  logic        l0_en_q, l0_dtcm_en_q, l0_flash_inv_q, l0_clear_ctrs_q;
  logic [5:0]  ddr_lat_cyc_q;
  logic [3:0]  l0_domain_id_q;
  logic [63:0] l0_pmu_hits_w, l0_pmu_misses_w, l0_pmu_flash_invs_w, l0_pmu_scrubs_w;
  logic        l0_scrub_busy_w;

  logic        l2_en_q, l2_flush_wb_q, l2_clear_ctrs_q;
  logic [3:0]  l2_lat_cyc_q;
  logic        l2_busy_w, ddr_is_real_emif_w, ddr_calib_done_w;
  logic [63:0] l2_pmu_hits_w, l2_pmu_misses_w, l2_pmu_wb_w;
  logic [63:0] l2_pmu_word_txns_w, l2_pmu_ddr_rd_w, l2_pmu_ddr_wr_w;

  logic        xip_clear_ctrs_q, xip_flush_q;
  logic [63:0] xip_pmu_hits_w, xip_pmu_misses_w, xip_pmu_pref_iss_w, xip_pmu_pref_hits_w;
  logic [63:0] hub_txn_cnt_w, hub_err_cnt_w;
  logic        hub_timeout_alert_w;

  /* verilator lint_off UNUSEDSIGNAL */
  logic        chim_guest_active_w, chim_native_bypass_w, chim_warm_clk_en_w;
  logic [2:0]  chim_pack_state_w;
  logic [63:0] chim_oob_traps_w, chim_cstack_ops_w, arch_pc_w, mcycle_w, minstret_w;
  logic [127:0] cpu_mbist_dout_w;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] ic_pmu_hits_w, ic_pmu_misses_w;

  mcu_core_top #(
      .RESET_PC          (64'h0000_0000_8000_0000),
      .NANO_UOC_ENTRIES  (NANO_UOC_ENTRIES),
      .BSRAM_UOC_EN      (BSRAM_UOC_EN),
      .BSRAM_UOC_ENTRIES (BSRAM_UOC_ENTRIES),
      .PIPE_MUL_EN       (PIPE_MUL_EN),
      .ICG_EN            (ICG_EN),
      .OPT1_AGU_EN       (OPT1_AGU_EN),
      .OPT2_FILLOPT_EN   (OPT2_FILLOPT_EN),
      .OPT3_RESCHED_EN   (OPT3_RESCHED_EN),
      .OPT4_FRAME_EN     (OPT4_FRAME_EN),
      .OPT5_TRACE_UOC_EN (OPT5_TRACE_UOC_EN)
  ) u_cpu (
      .clk_i                (sys_clk),
      .rst_i                (soc_rst_q),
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
      .l0_clear_ctrs_i      (l0_clear_ctrs_q),
      .l0_pmu_hits_o        (l0_pmu_hits_w),
      .l0_pmu_misses_o      (l0_pmu_misses_w),
      .l0_pmu_invs_o        (l0_pmu_flash_invs_w),
      .l0_pmu_scrubs_o      (l0_pmu_scrubs_w),
      .l0_scrub_busy_o      (l0_scrub_busy_w),
      .bram_if_en_o         (cpu_bram_if_en),
      .bram_if_adr_o        (cpu_bram_if_adr),
      .bram_if_dat_i        (cpu_bram_if_dat),
      .irq_msip_i           (msip_q),
      .irq_mtip_i           (irq_mtip_q),
      .irq_meip_i           (gpio_irq_w),
      .mtime_i              (mtime_q),
      .chim_guest_active_o  (chim_guest_active_w),
      .chim_native_bypass_o (chim_native_bypass_w),
      .chim_warm_clk_en_o   (chim_warm_clk_en_w),
      .chim_pack_state_o    (chim_pack_state_w),
      .chim_oob_traps_o     (chim_oob_traps_w),
      .chim_cstack_ops_o    (chim_cstack_ops_w),
      .ic_pmu_hits_o        (ic_pmu_hits_w),
      .ic_pmu_misses_o      (ic_pmu_misses_w),
      .arch_pc_o            (arch_pc_w),
      .mcycle_o             (mcycle_w),
      .minstret_o           (minstret_w),
      .dft_scan_en_i        (1'b0),
      .dft_test_mode_i      (1'b0),
      .mbist_en_i           (1'b0),
      .mbist_we_i           (1'b0),
      .mbist_sel_i          (6'd0),
      .mbist_addr_i         (11'd0),
      .mbist_din_i          (128'd0),
      .mbist_dout_o         (cpu_mbist_dout_w)
  );

  // =========================================================================
  // 3. Split-Channel 3-Master x 4-Slave AXI4 Crossbar (`tang_axi4_xbar`)
  // =========================================================================
  // S0: L2/DDR3 AXI4
  logic         s0_arvalid, s0_arready, s0_aruser_dma;
  logic [29:0]  s0_araddr;
  logic [7:0]   s0_arlen;
  logic [1:0]   s0_arid;
  logic         s0_rvalid, s0_rready, s0_rlast, s0_fill256_valid;
  logic [63:0]  s0_rdata;
  logic [1:0]   s0_rresp, s0_rid;
  logic [255:0] s0_fill256_data;
  logic         s0_awvalid, s0_awready, s0_wvalid, s0_wready, s0_bvalid, s0_bready;
  logic [29:0]  s0_awaddr;
  logic [1:0]   s0_awid, s0_bresp, s0_bid;
  logic [63:0]  s0_wdata;
  logic [7:0]   s0_wstrb;

  // S1: Hardware XIP Cache+Prefetcher AXI4
  logic         s1_arvalid, s1_arready, s1_rvalid, s1_rready, s1_rlast;
  logic [22:0]  s1_araddr;
  logic [7:0]   s1_arlen;
  logic [1:0]   s1_arid, s1_rresp, s1_rid;
  logic [63:0]  s1_rdata;
  logic         s1_awvalid, s1_awready, s1_wvalid, s1_wready, s1_bvalid, s1_bready;
  logic [1:0]   s1_bresp;

  // S2: Stage-0 BRAM Port B (Thin WB)
  logic         bram_wb_cyc, bram_wb_stb, bram_wb_we, bram_ack, bram_err;
  logic [31:0]  bram_wb_adr;
  logic [63:0]  bram_wb_dat_o, bram_dat;
  logic [7:0]   bram_wb_sel;

  // S3: Low-Speed MMIO Peripherals (Thin WB)
  logic         mmio_req_active_w, mmio_we_w, spi_mmio_req_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0]  mmio_adr_w, mmio_dat_w;
  logic         bram_stall, con_stall, lcd_stall, gpio_stall, ws_stall;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [7:0]   mmio_sel_w;
  logic [3:0]   mmio_slv_sel_w;
  logic         fl_stall;

  logic         clint_ack;           logic [63:0] clint_dat;
  logic         con_ack, con_err;    logic [63:0] con_dat;
  logic         lcd_ack, lcd_err;    logic [63:0] lcd_dat;
  logic         gpio_ack, gpio_err;  logic [63:0] gpio_dat;
  logic         ws_ack, ws_err;      logic [63:0] ws_dat;
  logic         fl_ack, fl_err;      logic [63:0] fl_dat;
  logic         l0_mmio_ack;         logic [63:0] l0_mmio_dat;

  tang_axi4_smart_hub #(
      .PIPE_MASTER    (1'b1),
      .PIPE_MASTER_WR (1'b1),
      .PIPE_SLAVE     (1'b1),
      .AGING_MAX      (16),
      .TIMEOUT_CYCLES (262144)
  ) u_axi_hub (
      .clk_i              (sys_clk),
      .rst_i              (soc_rst_q),
      .clear_ctrs_i       (xip_clear_ctrs_q),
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
      .m1_arlen_i         (8'd0),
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
      .s0_arvalid_o       (s0_arvalid),
      .s0_arready_i       (s0_arready),
      .s0_araddr_o        (s0_araddr),
      .s0_arlen_o         (s0_arlen),
      .s0_arid_o          (s0_arid),
      .s0_aruser_dma_o    (s0_aruser_dma),
      .s0_rvalid_i        (s0_rvalid),
      .s0_rready_o        (s0_rready),
      .s0_rdata_i         (s0_rdata),
      .s0_rresp_i         (s0_rresp),
      .s0_rlast_i         (s0_rlast),
      .s0_rid_i           (s0_rid),
      .s0_fill256_valid_i (s0_fill256_valid),
      .s0_fill256_data_i  (s0_fill256_data),
      .s0_awvalid_o       (s0_awvalid),
      .s0_awready_i       (s0_awready),
      .s0_awaddr_o        (s0_awaddr),
      .s0_awid_o          (s0_awid),
      .s0_wvalid_o        (s0_wvalid),
      .s0_wready_i        (s0_wready),
      .s0_wdata_o         (s0_wdata),
      .s0_wstrb_o         (s0_wstrb),
      .s0_bvalid_i        (s0_bvalid),
      .s0_bready_o        (s0_bready),
      .s0_bresp_i         (s0_bresp),
      .s0_bid_i           (s0_bid),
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
      .s1_awvalid_o       (s1_awvalid),
      .s1_awready_i       (s1_awready),
      .s1_wvalid_o        (s1_wvalid),
      .s1_wready_i        (s1_wready),
      .s1_bvalid_i        (s1_bvalid),
      .s1_bready_o        (s1_bready),
      .s1_bresp_i         (s1_bresp),
      .bram_wb_cyc_o      (bram_wb_cyc),
      .bram_wb_stb_o      (bram_wb_stb),
      .bram_wb_we_o       (bram_wb_we),
      .bram_wb_adr_o      (bram_wb_adr),
      .bram_wb_dat_o      (bram_wb_dat_o),
      .bram_wb_sel_o      (bram_wb_sel),
      .bram_wb_ack_i      (bram_ack),
      .bram_wb_err_i      (bram_err),
      .bram_wb_dat_i      (bram_dat),
      .mmio_req_active_o  (mmio_req_active_w),
      .mmio_we_o          (mmio_we_w),
      .mmio_adr_o         (mmio_adr_w),
      .mmio_dat_o         (mmio_dat_w),
      .mmio_sel_o         (mmio_sel_w),
      .mmio_slv_sel_o     (mmio_slv_sel_w),
      .spi_mmio_req_o     (spi_mmio_req_w),
      .fl_stall_i         (fl_stall),
      .clint_ack_i        (clint_ack),                             .clint_dat_i   (clint_dat),
      .con_ack_i          (con_ack),     .con_err_i  (con_err),    .con_dat_i     (con_dat),
      .lcd_ack_i          (lcd_ack),     .lcd_err_i  (lcd_err),    .lcd_dat_i     (lcd_dat),
      .gpio_ack_i         (gpio_ack),    .gpio_err_i (gpio_err),   .gpio_dat_i    (gpio_dat),
      .ws_ack_i           (ws_ack),      .ws_err_i   (ws_err),     .ws_dat_i      (ws_dat),
      .fl_ack_i           (fl_ack),      .fl_err_i   (fl_err),     .fl_dat_i      (fl_dat),
      .l0_mmio_ack_i      (l0_mmio_ack),                           .l0_mmio_dat_i (l0_mmio_dat),
      .perf_txn_cnt_o     (hub_txn_cnt_w),
      .perf_err_cnt_o     (hub_err_cnt_w),
      .timeout_alert_o    (hub_timeout_alert_w)
  );

  // =========================================================================
  // 4. CLINT (`0x0200_0000`) & L0/L2/IC/XIP Control + 64b PMU MMIO (`0x1005_0000`)
  // =========================================================================
  always_ff @(posedge sys_clk) begin : ff_clint_and_l0_mmio
    if (soc_rst_q) begin
      mtime_q          <= 64'd0;
      mtimecmp_q       <= 64'hFFFF_FFFF_FFFF_FFFF;
      msip_q           <= 1'b0;
      irq_mtip_q       <= 1'b0;
      clint_ack        <= 1'b0;
      clint_dat        <= 64'd0;
      l0_mmio_ack      <= 1'b0;
      l0_mmio_dat      <= 64'd0;
      l0_en_q          <= 1'b1;
      l0_dtcm_en_q     <= 1'b0;
      l0_flash_inv_q   <= 1'b0;
      l0_clear_ctrs_q  <= 1'b0;
      ddr_lat_cyc_q    <= 6'd16;
      l0_domain_id_q   <= 4'd0;
      l2_en_q          <= 1'b1;
      l2_flush_wb_q    <= 1'b0;
      l2_clear_ctrs_q  <= 1'b0;
      l2_lat_cyc_q     <= 4'd5;
      xip_clear_ctrs_q <= 1'b0;
      xip_flush_q      <= 1'b0;
    end else begin
      mtime_q          <= mtime_q + 64'd1;
      irq_mtip_q       <= (mtime_q >= mtimecmp_q);
      clint_ack        <= 1'b0;
      l0_mmio_ack      <= 1'b0;
      l0_flash_inv_q   <= 1'b0;
      l0_clear_ctrs_q  <= 1'b0;
      l2_flush_wb_q    <= 1'b0;
      l2_clear_ctrs_q  <= 1'b0;
      xip_clear_ctrs_q <= 1'b0;
      xip_flush_q      <= 1'b0;

      if (mmio_req_active_w) begin
        if (mmio_slv_sel_w == SLV_CLINT) begin
          clint_ack <= 1'b1;
          if (mmio_we_w) begin
            clint_dat <= 64'd0;
            if (mmio_adr_w[15:3] == 13'h0000) begin
              if (mmio_sel_w[0]) msip_q <= mmio_dat_w[0];
            end else if (mmio_adr_w[15:3] == 13'h0800) begin
              for (int b = 0; b < 8; b = b + 1)
                if (mmio_sel_w[b]) mtimecmp_q[b*8 +: 8] <= mmio_dat_w[b*8 +: 8];
            end else if (mmio_adr_w[15:3] == 13'h17FF) begin
              for (int b = 0; b < 8; b = b + 1)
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
            end else if (mmio_adr_w[7:0] == 8'h40) begin
              l2_en_q         <= mmio_dat_w[0];
              l2_flush_wb_q   <= mmio_dat_w[1];
              l2_lat_cyc_q    <= mmio_dat_w[11:8];
              l2_clear_ctrs_q <= mmio_dat_w[24];
            end else if (mmio_adr_w[7:0] == 8'h88) begin
              xip_clear_ctrs_q <= mmio_dat_w[0];
              xip_flush_q      <= mmio_dat_w[1];
            end
          end else begin
            unique case (mmio_adr_w[7:0])
              8'h00:   l0_mmio_dat <= {32'd0, l0_scrub_busy_w, 11'd0,
                                       l0_domain_id_q, 2'd0, ddr_lat_cyc_q, 5'd0, l0_dtcm_en_q, 1'b0, l0_en_q};
              8'h08:   l0_mmio_dat <= l0_pmu_hits_w;
              8'h10:   l0_mmio_dat <= l0_pmu_misses_w;
              8'h18:   l0_mmio_dat <= l0_pmu_flash_invs_w;
              8'h20:   l0_mmio_dat <= l0_pmu_scrubs_w;
              8'h40:   l0_mmio_dat <= {32'd0, l2_busy_w, ddr_calib_done_w, ddr_is_real_emif_w,
                                       17'd0, l2_lat_cyc_q, 7'd0, l2_en_q};
              8'h48:   l0_mmio_dat <= l2_pmu_hits_w;
              8'h50:   l0_mmio_dat <= l2_pmu_misses_w;
              8'h58:   l0_mmio_dat <= l2_pmu_wb_w;
              8'h60:   l0_mmio_dat <= l2_pmu_word_txns_w;
              8'h68:   l0_mmio_dat <= l2_pmu_ddr_rd_w;
              8'h70:   l0_mmio_dat <= l2_pmu_ddr_wr_w;
              8'h78:   l0_mmio_dat <= ic_pmu_hits_w;
              8'h80:   l0_mmio_dat <= ic_pmu_misses_w;
              8'h88:   l0_mmio_dat <= xip_pmu_hits_w;
              8'h90:   l0_mmio_dat <= xip_pmu_misses_w;
              8'h98:   l0_mmio_dat <= xip_pmu_pref_iss_w;
              8'hA0:   l0_mmio_dat <= xip_pmu_pref_hits_w;
              8'hA8:   l0_mmio_dat <= hub_txn_cnt_w;
              8'hB0:   l0_mmio_dat <= hub_err_cnt_w;
              8'hB8:   l0_mmio_dat <= {63'd0, hub_timeout_alert_w};
              default: l0_mmio_dat <= 64'd0;
            endcase
          end
        end
      end
    end
  end

  // =========================================================================
  // 5. True 3-Tier Physical Memory + 32 KiB Hardware XIP Cache+Prefetcher
  // =========================================================================
  (* syn_hier = "hard" *) tang_bram_bootrom #(
      .DEPTH_WORDS (BRAM_WORDS),
      .INIT_HEX    (INIT_HEX),
      .READ_ONLY   (1'b0)
  ) u_bram (
      .clk_i        (sys_clk),
      .rst_i        (soc_rst_q),
      .ifetch_en_i  (cpu_bram_if_en),
      .ifetch_adr_i (cpu_bram_if_adr),
      .ifetch_dat_o (cpu_bram_if_dat),
      .wb_cyc_i     (bram_wb_cyc),
      .wb_stb_i     (bram_wb_stb),
      .wb_we_i      (bram_wb_we),
      .wb_adr_i     (bram_wb_adr),
      .wb_dat_i     (bram_wb_dat_o),
      .wb_sel_i     (bram_wb_sel),
      .wb_stall_o   (bram_stall),
      .wb_ack_o     (bram_ack),
      .wb_err_o     (bram_err),
      .wb_dat_o     (bram_dat)
  );

  logic         l2_mem_req_v, l2_mem_req_r, l2_mem_req_we, l2_mem_req_dma;
  logic [24:0]  l2_mem_req_adr32;
  logic [255:0] l2_mem_req_wdata, l2_mem_rsp_rdata;
  logic [31:0]  l2_mem_req_wstrb;
  logic         l2_mem_rsp_v;

  tang_l2_cache_64k u_l2_cache (
      .clk_i               (sys_clk),
      .rst_i               (soc_rst_q),
      .l2_en_i             (l2_en_q),
      .l2_flush_wb_i       (l2_flush_wb_q),
      .l2_clear_ctrs_i     (l2_clear_ctrs_q),
      .l2_lat_cyc_i        (l2_lat_cyc_q),
      .l2_busy_o           (l2_busy_w),
      .pmu_hits_o          (l2_pmu_hits_w),
      .pmu_misses_o        (l2_pmu_misses_w),
      .pmu_wb_evicts_o     (l2_pmu_wb_w),
      .pmu_word_txns_o     (l2_pmu_word_txns_w),
      .pmu_ddr_rd_bursts_o (l2_pmu_ddr_rd_w),
      .pmu_ddr_wr_bursts_o (l2_pmu_ddr_wr_w),
      .s_axi_arvalid_i     (s0_arvalid),
      .s_axi_arready_o     (s0_arready),
      .s_axi_araddr_i      (s0_araddr),
      .s_axi_arlen_i       (s0_arlen),
      .s_axi_arid_i        (s0_arid),
      .s_axi_aruser_dma_i  (s0_aruser_dma),
      .s_axi_rvalid_o      (s0_rvalid),
      .s_axi_rready_i      (s0_rready),
      .s_axi_rdata_o       (s0_rdata),
      .s_axi_rresp_o       (s0_rresp),
      .s_axi_rlast_o       (s0_rlast),
      .s_axi_rid_o         (s0_rid),
      .l2_fill256_valid_o  (s0_fill256_valid),
      .l2_fill256_data_o   (s0_fill256_data),
      .s_axi_awvalid_i     (s0_awvalid),
      .s_axi_awready_o     (s0_awready),
      .s_axi_awaddr_i      (s0_awaddr),
      .s_axi_awid_i        (s0_awid),
      .s_axi_wvalid_i      (s0_wvalid),
      .s_axi_wready_o      (s0_wready),
      .s_axi_wdata_i       (s0_wdata),
      .s_axi_wstrb_i       (s0_wstrb),
      .s_axi_bvalid_o      (s0_bvalid),
      .s_axi_bready_i      (s0_bready),
      .s_axi_bresp_o       (s0_bresp),
      .s_axi_bid_o         (s0_bid),
      .mem_req_valid_o     (l2_mem_req_v),
      .mem_req_ready_i     (l2_mem_req_r),
      .mem_req_we_o        (l2_mem_req_we),
      .mem_req_addr32_o    (l2_mem_req_adr32),
      .mem_req_wdata_o     (l2_mem_req_wdata),
      .mem_req_wstrb_o     (l2_mem_req_wstrb),
      .mem_req_is_dma_o    (l2_mem_req_dma),
      .mem_rsp_valid_i     (l2_mem_rsp_v),
      .mem_rsp_rdata_i     (l2_mem_rsp_rdata)
  );

  tang_ddr3_subsys #(
      .SIM_WORDS         (DDR_SIM_WORDS),
      .SIM_DDR_LATENCY   (SIM_DDR_LATENCY),
      .ENABLE_DDR3_PINS  (ENABLE_DDR3_PINS),
      .COMPACT_BSRAM_MAP (DDR_COMPACT_MAP)
  ) u_ddr3_subsys (
      .clk_i              (sys_clk),
      .rst_i              (soc_rst_q),
      .mem_req_valid_i    (l2_mem_req_v),
      .mem_req_ready_o    (l2_mem_req_r),
      .mem_req_we_i       (l2_mem_req_we),
      .mem_req_addr32_i   (l2_mem_req_adr32),
      .mem_req_wdata_i    (l2_mem_req_wdata),
      .mem_req_wstrb_i    (l2_mem_req_wstrb),
      .ddr_lat_cyc_i      (ddr_lat_cyc_q),
      .is_dma_i           (l2_mem_req_dma),
      .mem_rsp_valid_o    (l2_mem_rsp_v),
      .mem_rsp_rdata_o    (l2_mem_rsp_rdata),
      .ddr_calib_done_o   (ddr_calib_done_w),
      .ddr_is_real_emif_o (ddr_is_real_emif_w)
`ifdef GOWIN_DDR3_EMIF
      ,
      .ddr_ref_clk_i      (ddr_ref_clk_i),
      .ddr_mem_clk_i      (ddr_mem_clk_i),
      .ddr_pll_lock_i     (ddr_pll_lock_i),
      .ddr_pll_stop_o     (ddr_pll_stop_o)
`endif
`ifdef TANG138K_ENABLE_DDR3_PINS
      ,
      .ddr_addr_o         (ddr_addr),
      .ddr_bank_o         (ddr_bank),
      .ddr_dq_io          (ddr_dq),
      .ddr_dqs_io         (ddr_dqs),
      .ddr_dqs_nio        (ddr_dqs_n),
      .ddr_dm_o           (ddr_dm),
      .ddr_ck_o           (ddr_ck),
      .ddr_ck_no          (ddr_ck_n),
      .ddr_cke_o          (ddr_cke),
      .ddr_cs_o           (ddr_cs),
      .ddr_ras_o          (ddr_ras),
      .ddr_cas_o          (ddr_cas),
      .ddr_we_o           (ddr_we),
      .ddr_odt_o          (ddr_odt),
      .ddr_reset_no       (ddr_reset_n)
`endif
  );

  // 32 KiB Hardware XIP Cache + Autonomous Next-Line Stream Prefetcher
  logic        xip_cyc, xip_stb, xip_we, xip_abort, xip_ack, xip_err, xip_busy, spi_mmio_active;
  logic [22:0] xip_adr;
  logic [63:0] xip_dat;

  tang_xip_cache_prefetch #(.LINES(1024)) u_xip_cache (
      .clk_i             (sys_clk),
      .rst_i             (soc_rst_q),
      .clear_ctrs_i      (xip_clear_ctrs_q),
      .flush_i           (xip_flush_q),
      .s_axi_arvalid_i   (s1_arvalid),
      .s_axi_arready_o   (s1_arready),
      .s_axi_araddr_i    (s1_araddr),
      .s_axi_arlen_i     (s1_arlen),
      .s_axi_arid_i      (s1_arid),
      .s_axi_rvalid_o    (s1_rvalid),
      .s_axi_rready_i    (s1_rready),
      .s_axi_rdata_o     (s1_rdata),
      .s_axi_rresp_o     (s1_rresp),
      .s_axi_rlast_o     (s1_rlast),
      .s_axi_rid_o       (s1_rid),
      .s_axi_awvalid_i   (s1_awvalid),
      .s_axi_awready_o   (s1_awready),
      .s_axi_wvalid_i    (s1_wvalid),
      .s_axi_wready_o    (s1_wready),
      .s_axi_bvalid_o    (s1_bvalid),
      .s_axi_bready_i    (s1_bready),
      .s_axi_bresp_o     (s1_bresp),
      .spi_mmio_req_i    (spi_mmio_req_w),
      .spi_mmio_active_i (spi_mmio_active),
      .xip_cyc_o         (xip_cyc),
      .xip_stb_o         (xip_stb),
      .xip_we_o          (xip_we),
      .xip_adr_o         (xip_adr),
      .xip_abort_o       (xip_abort),
      .xip_ack_i         (xip_ack),
      .xip_err_i         (xip_err),
      .xip_dat_i         (xip_dat),
      .xip_busy_i        (xip_busy),
      .pmu_hits_o        (xip_pmu_hits_w),
      .pmu_misses_o      (xip_pmu_misses_w),
      .pmu_pref_issued_o (xip_pmu_pref_iss_w),
      .pmu_pref_hits_o   (xip_pmu_pref_hits_w)
  );

  // =========================================================================
  // 6. Board Peripherals (`rtl/soc/*`)
  // =========================================================================
  logic       usb_dp_o_w, usb_dn_o_w, usb_oe_w;
  logic       usb_tx_v_w, usb_tx_r_w, usb_rx_v_w, usb_rx_r_w, usb_cfgd_w;
  logic [7:0] usb_tx_d_w, usb_rx_d_w, usb_enum_w, usb_sof_w, usb_cerr_w;
  logic [6:0] usb_addr_w;

  assign usb_dp = usb_oe_w ? usb_dp_o_w : 1'bz;
  assign usb_dn = usb_oe_w ? usb_dn_o_w : 1'bz;

`ifdef GOWIN_DISABLE_USB_CDC
  assign usb_dp_o_w = 1'b0;
  assign usb_dn_o_w = 1'b0;
  assign usb_oe_w   = 1'b0;
  assign usb_tx_r_w = 1'b0;
  assign usb_rx_v_w = 1'b0;
  assign usb_rx_d_w = 8'd0;
  assign usb_cfgd_w = 1'b0;
  assign usb_addr_w = 7'd0;
  assign usb_enum_w = 8'd0;
  assign usb_sof_w  = 8'd0;
  assign usb_cerr_w = {6'd0, usb_dp, usb_dn};
  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_usb_dis_w = |{USB_RST_CYCLES[0], usb_clk_48m_w, usb_rst_c, usb_tx_v_w, usb_tx_d_w, usb_rx_r_w};
  /* verilator lint_on UNUSEDSIGNAL */
`else
  tang_usb_cdc_soft #(.BUS_RESET_CYCLES(USB_RST_CYCLES)) u_usb_cdc (
      .usb_clk_i         (usb_clk_48m_w),
      .usb_rst_i         (usb_rst_c),
      .usb_dp_i          (usb_dp),
      .usb_dn_i          (usb_dn),
      .usb_dp_o          (usb_dp_o_w),
      .usb_dn_o          (usb_dn_o_w),
      .usb_oe_o          (usb_oe_w),
      .sys_clk_i         (sys_clk),
      .sys_rst_i         (soc_rst_q),
      .sys_tx_valid_i    (usb_tx_v_w),
      .sys_tx_ready_o    (usb_tx_r_w),
      .sys_tx_data_i     (usb_tx_d_w),
      .sys_rx_valid_o    (usb_rx_v_w),
      .sys_rx_ready_i    (usb_rx_r_w),
      .sys_rx_data_o     (usb_rx_d_w),
      .usb_configured_o  (usb_cfgd_w),
      .usb_dev_addr_o    (usb_addr_w),
      .usb_enum_cnt_o    (usb_enum_w),
      .usb_sof_cnt_o     (usb_sof_w),
      .usb_crc_err_cnt_o (usb_cerr_w)
  );
`endif

  tang_uart_console #(
      .CLK_HZ            (CLK_HZ),
      .BAUD_RATE         (UART_BAUD),
      .BAUD_DIV_OVERRIDE (UART_BAUD_DIV)
  ) u_console (
      .clk_i             (sys_clk),
      .rst_i             (soc_rst_q),
      .wb_cyc_i          (mmio_req_active_w && (mmio_slv_sel_w == SLV_CONSOLE)),
      .wb_stb_i          (mmio_req_active_w && (mmio_slv_sel_w == SLV_CONSOLE)),
      .wb_we_i           (mmio_we_w),
      .wb_adr_i          (mmio_adr_w[7:0]),
      .wb_dat_i          (mmio_dat_w),
      .wb_sel_i          (mmio_sel_w),
      .wb_stall_o        (con_stall),
      .wb_ack_o          (con_ack),
      .wb_err_o          (con_err),
      .wb_dat_o          (con_dat),
      .txp_o             (txp),
      .rxp_i             (rxp),
      .usb_tx_valid_o    (usb_tx_v_w),
      .usb_tx_ready_i    (usb_tx_r_w),
      .usb_tx_data_o     (usb_tx_d_w),
      .usb_rx_valid_i    (usb_rx_v_w),
      .usb_rx_ready_o    (usb_rx_r_w),
      .usb_rx_data_i     (usb_rx_d_w),
      .usb_configured_i  (usb_cfgd_w),
      .usb_dev_addr_i    (usb_addr_w),
      .usb_enum_cnt_i    (usb_enum_w),
      .usb_sof_cnt_i     (usb_sof_w),
      .usb_crc_err_cnt_i (usb_cerr_w)
  );

  tang_st7735s_spi_dma #(.DEFAULT_HALF_DIV(LCD_SPI_HALF_DIV)) u_st7735s (
      .clk_i          (sys_clk),
      .rst_i          (soc_rst_q),
      .wb_cyc_i       (mmio_req_active_w && (mmio_slv_sel_w == SLV_LCD)),
      .wb_stb_i       (mmio_req_active_w && (mmio_slv_sel_w == SLV_LCD)),
      .wb_we_i        (mmio_we_w),
      .wb_adr_i       (mmio_adr_w[7:0]),
      .wb_dat_i       (mmio_dat_w),
      .wb_sel_i       (mmio_sel_w),
      .wb_stall_o     (lcd_stall),
      .wb_ack_o       (lcd_ack),
      .wb_err_o       (lcd_err),
      .wb_dat_o       (lcd_dat),
      .dma_arvalid_o  (m2_arvalid),
      .dma_arready_i  (m2_arready),
      .dma_araddr_o   (m2_araddr),
      .dma_rvalid_i   (m2_rvalid),
      .dma_rready_o   (m2_rready),
      .dma_rresp_i    (m2_rresp),
      .dma_rlast_i    (m2_rlast),
      .dma_rdata_i    (m2_rdata),
      .lcd_sck_o      (lcd_sck),
      .lcd_rst_no     (lcd_rst_n),
      .lcd_dc_o       (lcd_dc),
      .lcd_sda_o      (lcd_sda),
      .lcd_cs_no      (lcd_cs_n)
  );

  tang_gpio_btn_led #(
      .DEBOUNCE_CYCLES (BTN_DEBOUNCE_CYC),
      .SOFT_RST_CYCLES (BTN_SOFTRST_CYC)
  ) u_gpio (
      .clk_i          (sys_clk),
      .rst_i          (soc_rst_q),
      .wb_cyc_i       (mmio_req_active_w && (mmio_slv_sel_w == SLV_GPIO)),
      .wb_stb_i       (mmio_req_active_w && (mmio_slv_sel_w == SLV_GPIO)),
      .wb_we_i        (mmio_we_w),
      .wb_adr_i       (mmio_adr_w[7:0]),
      .wb_dat_i       (mmio_dat_w),
      .wb_sel_i       (mmio_sel_w),
      .wb_stall_o     (gpio_stall),
      .wb_ack_o       (gpio_ack),
      .wb_err_o       (gpio_err),
      .wb_dat_o       (gpio_dat),
      .btn_a_ni       (btn_a_n),
      .btn_b_ni       (btn_b_n),
      .pmod_led_o     (pmod_led),
      .ddr_calib_i    (ddr_calib_done_w),
      .usb_cfgd_i     (usb_cfgd_w),
      .gpio_irq_o     (gpio_irq_w),
      .soft_rst_req_o (soft_rst_req_w)
  );

  tang_ws2812_ctrl #(
      .T0H_CYCLES   ((((CLK_HZ / 1_000) * 380) + 500_000) / 1_000_000),
      .T1H_CYCLES   ((((CLK_HZ / 1_000) * 830) + 500_000) / 1_000_000),
      .BIT_CYCLES   ((((CLK_HZ / 1_000) * 1280) + 500_000) / 1_000_000),
      .RESET_CYCLES (WS2812_RST_CYC)
  ) u_ws2812 (
      .clk_i         (sys_clk),
      .rst_i         (soc_rst_q),
      .wb_cyc_i      (mmio_req_active_w && (mmio_slv_sel_w == SLV_WS2812)),
      .wb_stb_i      (mmio_req_active_w && (mmio_slv_sel_w == SLV_WS2812)),
      .wb_we_i       (mmio_we_w),
      .wb_adr_i      (mmio_adr_w[7:0]),
      .wb_dat_i      (mmio_dat_w),
      .wb_sel_i      (mmio_sel_w),
      .wb_stall_o    (ws_stall),
      .wb_ack_o      (ws_ack),
      .wb_err_o      (ws_err),
      .wb_dat_o      (ws_dat),
      .ws2812_dout_o (ws2812_dout)
  );

  tang_spi_flash #(.DEFAULT_HALF_DIV(2), .XIP_HALF_DIV(1)) u_spi_flash (
      .clk_i         (sys_clk),
      .rst_i         (soc_rst_q),
      .wb_cyc_i      (mmio_req_active_w && (mmio_slv_sel_w == SLV_FLASH)),
      .wb_stb_i      (mmio_req_active_w && (mmio_slv_sel_w == SLV_FLASH)),
      .wb_we_i       (mmio_we_w),
      .wb_adr_i      (mmio_adr_w[7:0]),
      .wb_dat_i      (mmio_dat_w),
      .wb_sel_i      (mmio_sel_w),
      .wb_stall_o    (fl_stall),
      .wb_ack_o      (fl_ack),
      .wb_err_o      (fl_err),
      .wb_dat_o      (fl_dat),
      .xip_wb_cyc_i  (xip_cyc),
      .xip_wb_stb_i  (xip_stb),
      .xip_wb_we_i   (xip_we),
      .xip_wb_adr_i  (xip_adr),
      .xip_abort_i   (xip_abort),
      .xip_wb_ack_o  (xip_ack),
      .xip_wb_err_o  (xip_err),
      .xip_wb_dat_o  (xip_dat),
      .xip_busy_o    (xip_busy),
      .mmio_active_o (spi_mmio_active),
      .flash_sck_o   (flash_sck),
      .flash_cs_no   (flash_cs_n),
      .flash_mosi_o  (flash_mosi),
      .flash_miso_i  (flash_miso)
  );

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_soc_ok_w = &{1'b0, bram_stall, con_stall, lcd_stall, gpio_stall, ws_stall};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : tang_console_138k_soc_top

`default_nettype wire
`endif // TANG_CONSOLE_138K_SOC_TOP_SV_
