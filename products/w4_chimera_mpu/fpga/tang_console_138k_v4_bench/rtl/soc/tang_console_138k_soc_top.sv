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
    parameter int unsigned BSRAM_UOC_ENTRIES = 1024,
    parameter bit          CHIMERA_V32_NANO_EN = 1'b1,
    parameter int unsigned UOC_KB            = 8,
    parameter bit          PIPE_MUL_EN       = 1'b1,
    parameter bit          ICG_EN            = 1'b1,
    parameter bit          OPT1_AGU_EN       = 1'b1,
    parameter bit          OPT2_FILLOPT_EN   = 1'b1,
    parameter bit          OPT3_RESCHED_EN   = 1'b1,
    parameter bit          OPT4_FRAME_EN     = 1'b1,
    parameter bit          OPT5_TRACE_UOC_EN = 1'b1,
    parameter bit          MMU_EN            = 1'b1,
    parameter bit          PMP_EN            = 1'b1,
    parameter bit          L1D_CACHE_EN      = 1'b1,
    parameter int unsigned TLB_SETS          = 8,
    parameter bit          USE_ONCHIP_MAIN_SRAM = 1'b0,
    parameter int unsigned MAIN_SRAM_KB      = 64,
    parameter bit          FPGA_PSRAM_ON_OCSRAM = 1'b0,
    parameter int unsigned POR_CYCLES        = 255,
    parameter int unsigned BTN_DEBOUNCE_CYC  = 100_000,
    parameter int unsigned BTN_SOFTRST_CYC   = 20_000_000,
    parameter int unsigned WS2812_RST_CYC    = 3000,
    parameter int unsigned LCD_SPI_HALF_DIV  = 1,
    parameter int unsigned USB_RST_CYCLES    = 120,
    parameter bit          EXT_DMA_EN        = 1'b1  // v5.6 M3 External Write-DMA + HW snoop coherence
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
    input  logic        flash_miso,

    // v5.6 External Write-DMA AXI4 Master (M3 -> SLV0 Main SRAM / L2 only;
    // 64-bit INCR bursts; B returned only after HW snoop-invalidate of every
    // written 32B line in CPU L1D + Tile-L0). Defaults = idle.
    input  logic        ext_dma_awvalid_i = 1'b0,
    output logic        ext_dma_awready_o,
    input  logic [63:0] ext_dma_awaddr_i  = 64'd0,
    input  logic [7:0]  ext_dma_awlen_i   = 8'd0,
    input  logic [2:0]  ext_dma_awsize_i  = 3'd3,
    input  logic [1:0]  ext_dma_awburst_i = 2'b01,
    input  logic        ext_dma_wvalid_i  = 1'b0,
    output logic        ext_dma_wready_o,
    input  logic [63:0] ext_dma_wdata_i   = 64'd0,
    input  logic [7:0]  ext_dma_wstrb_i   = 8'd0,
    input  logic        ext_dma_wlast_i   = 1'b0,
    output logic        ext_dma_bvalid_o,
    input  logic        ext_dma_bready_i  = 1'b1,
    output logic [1:0]  ext_dma_bresp_o,
    output logic [63:0] ext_dma_snoop_invs_o,

    // v5.8 HyperPIO v2.1 Pad Interface & External PLIC Expansion IRQs (IDs 9..15)
    input  logic [7:0]  hpio_ui_in_i      = 8'd0,
    output logic [7:0]  hpio_uo_out_o,
    input  logic [7:0]  hpio_uio_in_i     = 8'd0,
    output logic [7:0]  hpio_uio_out_o,
    output logic [7:0]  hpio_uio_oe_o,
    input  logic [6:0]  soc_ext_irq_i     = 7'd0,

    // v5.8 Optional FPGA SYSMONE4 Live Telemetry Inputs (readable at 0x1005_0100..0x1005_0108)
    input  logic        sysmon_therm_trip_i  = 1'b0,
    input  logic [15:0] sysmon_temp_raw_i    = 16'd0,
    input  logic [15:0] sysmon_vccint_raw_i  = 16'd0,
    input  logic [15:0] sysmon_vccaux_raw_i  = 16'd0,
    input  logic [15:0] sysmon_vccbram_raw_i = 16'd0
`ifdef TANG_DUAL_CS_PSRAM
    ,
    output logic        psram_cs_n
`endif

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

  localparam logic [3:0] SLV_CLINT     = 4'd3;
  localparam logic [3:0] SLV_CONSOLE   = 4'd4;
  localparam logic [3:0] SLV_LCD       = 4'd5;
  localparam logic [3:0] SLV_GPIO      = 4'd6;
  localparam logic [3:0] SLV_WS2812    = 4'd7;
  localparam logic [3:0] SLV_FLASH     = 4'd8;
  localparam logic [3:0] SLV_L0        = 4'd9;
  localparam logic [3:0] SLV_PLIC      = 4'd11;
  localparam logic [3:0] SLV_UART16550 = 4'd12;
  localparam logic [3:0] SLV_HYPERPIO  = 4'd13;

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
  logic [63:0] clint_mtime_w;
  logic        clint_msip_w, clint_mtip_w;
  logic        plic_meip_w, plic_seip_w;
  logic        gpio_irq_w, lcd_dma_irq_w, uart16550_irq_w;
  logic        hpio_irq_w, hpio_irq0_w, hpio_irq1_w;
  logic [7:0]  hpio_ext_evt_o_w;
  logic        usb_tx_v_w, usb_tx_r_w, usb_rx_v_w, usb_rx_r_w, usb_cfgd_w;

  // M0: CPU I-Side AXI4 Read-Only
  logic        m0_arvalid, m0_arready, m0_rvalid, m0_rready, m0_rlast;
  logic [63:0] m0_araddr, m0_rdata;
  logic [7:0]  m0_arlen;
  logic [1:0]  m0_rresp;

  // M1: CPU D-Side Split-Channel AXI4 (R + W decoupled + 256b Tile-L0 fill!)
  logic        m1_arvalid, m1_arready, m1_rvalid, m1_rready, m1_rlast, m1_fill256_valid;
  logic [63:0] m1_araddr, m1_rdata;
  logic [7:0]  m1_arlen;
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

  logic        xip_clear_ctrs_q, xip_flush_q, sram_clear_ctrs_q;
  logic        xip_flush_busy_w;
  logic [63:0] xip_pmu_hits_w, xip_pmu_misses_w, xip_pmu_pref_iss_w, xip_pmu_pref_hits_w;
  logic [63:0] xip_pmu_psram_wb_w;
  logic [63:0] sram_pmu_rd_w, sram_pmu_wr_w, sram_pmu_oob_w;
  logic [63:0] hub_txn_cnt_w, hub_err_cnt_w;
  logic        hub_timeout_alert_w;

  /* verilator lint_off UNUSEDSIGNAL */
  logic        chim_guest_active_w, chim_native_bypass_w, chim_warm_clk_en_w;
  logic [2:0]  chim_pack_state_w;
  logic [63:0] chim_oob_traps_w, chim_cstack_ops_w, arch_pc_w, mcycle_w, minstret_w;
  logic [127:0] cpu_mbist_dout_w;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] ic_pmu_hits_w, ic_pmu_misses_w;
  logic [63:0] l1d_pmu_hits_w, l1d_pmu_misses_w;
  logic [63:0] mmu_pmu_hits_w, mmu_pmu_misses_w, mmu_pmu_walks_w, mmu_pmu_faults_w;

  // v5.6 Hub -> CPU External Write-DMA Snoop-Invalidate (valid/ready)
  logic        snoop_inv_valid_w, snoop_inv_ready_w;
  logic [63:0] snoop_inv_pa_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] ext_dma_beats_w, ext_dma_snoops_w;
  /* verilator lint_on UNUSEDSIGNAL */

  mcu_core_top #(
      .RESET_PC          (64'h0000_0000_8000_0000),
      .NANO_UOC_ENTRIES    (NANO_UOC_ENTRIES),
      .BSRAM_UOC_EN        (BSRAM_UOC_EN),
      .BSRAM_UOC_ENTRIES   (BSRAM_UOC_ENTRIES),
      .CHIMERA_V32_NANO_EN (CHIMERA_V32_NANO_EN),
      .UOC_KB              (UOC_KB),
      .PIPE_MUL_EN         (PIPE_MUL_EN),
      .ICG_EN            (ICG_EN),
      .OPT1_AGU_EN       (OPT1_AGU_EN),
      .OPT2_FILLOPT_EN   (OPT2_FILLOPT_EN),
      .OPT3_RESCHED_EN   (OPT3_RESCHED_EN),
      .OPT4_FRAME_EN     (OPT4_FRAME_EN),
      .OPT5_TRACE_UOC_EN (OPT5_TRACE_UOC_EN),
      .MMU_EN            (MMU_EN),
      .PMP_EN            (PMP_EN),
      .L1D_CACHE_EN      (L1D_CACHE_EN),
      .TLB_SETS          (TLB_SETS)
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
      .l0_clear_ctrs_i      (l0_clear_ctrs_q),
      .l0_pmu_hits_o        (l0_pmu_hits_w),
      .l0_pmu_misses_o      (l0_pmu_misses_w),
      .l0_pmu_invs_o        (l0_pmu_flash_invs_w),
      .l0_pmu_scrubs_o      (l0_pmu_scrubs_w),
      .l0_scrub_busy_o      (l0_scrub_busy_w),
      .snoop_inv_valid_i    (snoop_inv_valid_w),
      .snoop_inv_pa_i       (snoop_inv_pa_w),
      .snoop_inv_ready_o    (snoop_inv_ready_w),
      .snoop_pmu_invs_o     (ext_dma_snoop_invs_o),
      .bram_if_en_o         (cpu_bram_if_en),
      .bram_if_adr_o        (cpu_bram_if_adr),
      .bram_if_dat_i        (cpu_bram_if_dat),
      .irq_msip_i           (clint_msip_w),
      .irq_mtip_i           (clint_mtip_w),
      .irq_meip_i           (plic_meip_w),
      .irq_seip_i           (plic_seip_w),
      .mtime_i              (clint_mtime_w),
      .chim_guest_active_o  (chim_guest_active_w),
      .chim_native_bypass_o (chim_native_bypass_w),
      .chim_warm_clk_en_o   (chim_warm_clk_en_w),
      .chim_pack_state_o    (chim_pack_state_w),
      .chim_oob_traps_o     (chim_oob_traps_w),
      .chim_cstack_ops_o    (chim_cstack_ops_w),
      .ic_pmu_hits_o        (ic_pmu_hits_w),
      .ic_pmu_misses_o      (ic_pmu_misses_w),
      .l1d_pmu_hits_o       (l1d_pmu_hits_w),
      .l1d_pmu_misses_o     (l1d_pmu_misses_w),
      .mmu_pmu_hits_o       (mmu_pmu_hits_w),
      .mmu_pmu_misses_o     (mmu_pmu_misses_w),
      .mmu_pmu_walks_o      (mmu_pmu_walks_w),
      .mmu_pmu_faults_o     (mmu_pmu_faults_w),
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

  // S1: Dual-CS Hardware XIP Flash / QSPI PSRAM Cache+Prefetcher AXI4 (25-bit {cs_sel, off[23:0]})
  logic         s1_arvalid, s1_arready, s1_rvalid, s1_rready, s1_rlast, s1_fill256_valid;
  logic [24:0]  s1_araddr, s1_awaddr;
  logic [7:0]   s1_arlen, s1_wstrb;
  logic [1:0]   s1_arid, s1_rresp, s1_rid, s1_awid, s1_bresp, s1_bid;
  logic [63:0]  s1_rdata, s1_wdata;
  logic [255:0] s1_fill256_data;
  logic         s1_awvalid, s1_awready, s1_wvalid, s1_wready, s1_bvalid, s1_bready;

  // S2: Stage-0 BRAM Port B (Thin WB)
  logic         bram_wb_cyc, bram_wb_stb, bram_wb_we, bram_ack, bram_err;
  logic [31:0]  bram_wb_adr;
  logic [63:0]  bram_wb_dat_o, bram_dat;
  logic [7:0]   bram_wb_sel;

  // S3: Low-Speed MMIO Peripherals (Thin WB)
  logic         mmio_req_active_w, mmio_busy_w, mmio_we_w, spi_mmio_req_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0]  mmio_adr_w, mmio_dat_w;
  logic         bram_stall, con_stall, lcd_stall, gpio_stall, ws_stall;
  logic         clint_stall, clint_err, plic_stall, plic_err, u16550_stall, u16550_err;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [7:0]   mmio_sel_w;
  logic [3:0]   mmio_slv_sel_w, mmio_busy_slv_w;
  logic         fl_stall, hpio_stall;

  logic         clint_ack;           logic [63:0] clint_dat;
  logic         con_ack, con_err;    logic [63:0] con_dat;
  logic         lcd_ack, lcd_err;    logic [63:0] lcd_dat;
  logic         gpio_ack, gpio_err;  logic [63:0] gpio_dat;
  logic         ws_ack, ws_err;      logic [63:0] ws_dat;
  logic         fl_ack, fl_err;      logic [63:0] fl_dat;
  logic         l0_mmio_ack;         logic [63:0] l0_mmio_dat;
  logic         plic_ack;            logic [63:0] plic_dat;
  logic         u16550_ack;          logic [63:0] u16550_dat;
  logic         hpio_ack, hpio_err;  logic [63:0] hpio_dat;

  tang_axi4_smart_hub #(
`ifdef GOWIN_FPGA_FIT
      .PIPE_MASTER    (1'b0),
      .PIPE_MASTER_WR (1'b0),
      .PIPE_SLAVE     (1'b0),
`else
      .PIPE_MASTER    (1'b1),
      .PIPE_MASTER_WR (1'b1),
      .PIPE_SLAVE     (1'b1),
`endif
      .AGING_MAX      (16),
      .TIMEOUT_CYCLES (262144),
      .EXT_DMA_EN     (EXT_DMA_EN)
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
      .ext_dma_snoops_o   (ext_dma_snoops_w),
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
`ifdef GOWIN_FPGA_FIT
      .s0_fill256_valid_i (1'b0),
      .s0_fill256_data_i  (256'd0),
`else
      .s0_fill256_valid_i (s0_fill256_valid),
      .s0_fill256_data_i  (s0_fill256_data),
`endif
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
`ifdef GOWIN_FPGA_FIT
      .s1_fill256_valid_i (1'b0),
      .s1_fill256_data_i  (256'd0),
`else
      .s1_fill256_valid_i (s1_fill256_valid),
      .s1_fill256_data_i  (s1_fill256_data),
`endif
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
      .bram_wb_err_i      (bram_err),
      .bram_wb_dat_i      (bram_dat),
      .mmio_req_active_o  (mmio_req_active_w),
      .mmio_busy_o        (mmio_busy_w),
      .mmio_busy_slv_o    (mmio_busy_slv_w),
      .mmio_we_o          (mmio_we_w),
      .mmio_adr_o         (mmio_adr_w),
      .mmio_dat_o         (mmio_dat_w),
      .mmio_sel_o         (mmio_sel_w),
      .mmio_slv_sel_o     (mmio_slv_sel_w),
      .spi_mmio_req_o     (spi_mmio_req_w),
      .fl_stall_i         (fl_stall),
      .hpio_stall_i       (hpio_stall),
      .clint_ack_i        (clint_ack),                             .clint_dat_i   (clint_dat),
      .con_ack_i          (con_ack),     .con_err_i  (con_err),    .con_dat_i     (con_dat),
      .lcd_ack_i          (lcd_ack),     .lcd_err_i  (lcd_err),    .lcd_dat_i     (lcd_dat),
      .gpio_ack_i         (gpio_ack),    .gpio_err_i (gpio_err),   .gpio_dat_i    (gpio_dat),
      .ws_ack_i           (ws_ack),      .ws_err_i   (ws_err),     .ws_dat_i      (ws_dat),
      .fl_ack_i           (fl_ack),      .fl_err_i   (fl_err),     .fl_dat_i      (fl_dat),
      .l0_mmio_ack_i      (l0_mmio_ack),                           .l0_mmio_dat_i (l0_mmio_dat),
      .plic_ack_i         (plic_ack),                              .plic_dat_i    (plic_dat),
      .u16550_ack_i       (u16550_ack),                            .u16550_dat_i  (u16550_dat),
      .hpio_ack_i         (hpio_ack),    .hpio_err_i (hpio_err),   .hpio_dat_i    (hpio_dat),
      .perf_txn_cnt_o     (hub_txn_cnt_w),
      .perf_err_cnt_o     (hub_err_cnt_w),
      .timeout_alert_o    (hub_timeout_alert_w)
  );

  // =========================================================================
  // 4. Linux-RT CLINT (`0x0200_0000`), PLIC v1.0 (`0x0C00_0000`),
  //    & L0/L2/IC/XIP Control + 64b PMU MMIO (`0x1005_0000`)
  // =========================================================================
  wire clint_stb_w  = mmio_req_active_w && (mmio_slv_sel_w == SLV_CLINT);
  wire clint_cyc_w  = clint_stb_w || (mmio_busy_w && (mmio_busy_slv_w == SLV_CLINT));
  w15_clint u_clint (
      .clk_i      (sys_clk),
      .rst_i      (soc_rst_q),
      .wb_cyc_i   (clint_cyc_w),
      .wb_stb_i   (clint_stb_w),
      .wb_we_i    (mmio_we_w),
      .wb_adr_i   (mmio_adr_w[15:0]),
      .wb_dat_i   (mmio_dat_w),
      .wb_sel_i   (mmio_sel_w),
      .wb_stall_o (clint_stall),
      .wb_ack_o   (clint_ack),
      .wb_err_o   (clint_err),
      .wb_dat_o   (clint_dat),
      .mtime_o    (clint_mtime_w),
      .mtip_o     (clint_mtip_w),
      .msip_o     (clint_msip_w)
  );

  // PLIC v1.0 Source ID Mapping (IDs 1..15; ID 0 reserved hardwired 0):
  //   1: NS16550A UART       2: HyperPIO IRQ0        3: HyperPIO IRQ1
  //   4: ST7735S LCD DMA     5: USB-CDC RX           6: GPIO Buttons
  //   7: M3 Ext Write-DMA    8: SmartHub Watchdog    9..15: soc_ext_irq_i
  wire ext_dma_irq_w = ext_dma_bvalid_o && ext_dma_bready_i;
  wire [15:1] plic_irq_src_w = {
      soc_ext_irq_i,
      hub_timeout_alert_w,
      ext_dma_irq_w,
      gpio_irq_w,
      usb_rx_v_w,
      lcd_dma_irq_w,
      hpio_irq1_w,
      hpio_irq0_w,
      uart16550_irq_w
  };

  wire plic_stb_w = mmio_req_active_w && (mmio_slv_sel_w == SLV_PLIC);
  wire plic_cyc_w = plic_stb_w || (mmio_busy_w && (mmio_busy_slv_w == SLV_PLIC));
  w15_plic #(
      .NUM_SRCS (15),
      .PRIO_W   (3)
  ) u_plic (
      .clk_i      (sys_clk),
      .rst_i      (soc_rst_q),
      .wb_cyc_i   (plic_cyc_w),
      .wb_stb_i   (plic_stb_w),
      .wb_we_i    (mmio_we_w),
      .wb_adr_i   (mmio_adr_w[21:0]),
      .wb_dat_i   (mmio_dat_w),
      .wb_sel_i   (mmio_sel_w),
      .wb_stall_o (plic_stall),
      .wb_ack_o   (plic_ack),
      .wb_err_o   (plic_err),
      .wb_dat_o   (plic_dat),
      .irq_src_i  (plic_irq_src_w),
      .meip_o     (plic_meip_w),
      .seip_o     (plic_seip_w)
  );

`ifdef GOWIN_FPGA_FIT
  always_ff @(posedge sys_clk) begin : ff_mmio_dat_fit
    if (mmio_req_active_w && (mmio_slv_sel_w == SLV_L0)) begin
      if (mmio_we_w) begin
        l0_mmio_dat <= 64'd0;
      end else if (mmio_adr_w[11:8] == 4'h1) begin
        unique case ({mmio_adr_w[7:3], 3'b000})
          8'h00:   l0_mmio_dat <= {sysmon_vccbram_raw_i, sysmon_vccaux_raw_i,
                                   sysmon_vccint_raw_i, sysmon_temp_raw_i};
          8'h08:   l0_mmio_dat <= {63'd0, sysmon_therm_trip_i};
          default: l0_mmio_dat <= 64'd0;
        endcase
      end else if (mmio_adr_w[11:8] == 4'h0) begin
        unique case ({mmio_adr_w[7:3], 3'b000})
          8'h00:   l0_mmio_dat <= {32'd0, l0_scrub_busy_w, 11'd0,
                                   l0_domain_id_q, 2'd0, ddr_lat_cyc_q, 5'd0, l0_dtcm_en_q, 1'b0, l0_en_q};
          8'h08:   l0_mmio_dat <= l0_pmu_hits_w;
          8'h10:   l0_mmio_dat <= l0_pmu_misses_w;
          8'h18:   l0_mmio_dat <= l0_pmu_flash_invs_w;
          8'h20:   l0_mmio_dat <= l0_pmu_scrubs_w;
          8'h28:   l0_mmio_dat <= l1d_pmu_hits_w;
          8'h30:   l0_mmio_dat <= l1d_pmu_misses_w;
          8'h38:   l0_mmio_dat <= {32'd0, 16'(MAIN_SRAM_KB), 10'd0, xip_flush_busy_w,
                                   FPGA_PSRAM_ON_OCSRAM, USE_ONCHIP_MAIN_SRAM, L1D_CACHE_EN, PMP_EN, MMU_EN};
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
          8'hB8:   l0_mmio_dat <= {62'd0, xip_flush_busy_w, hub_timeout_alert_w};
          8'hC0:   l0_mmio_dat <= xip_pmu_psram_wb_w;
          8'hC8:   l0_mmio_dat <= mmu_pmu_hits_w;
          8'hD0:   l0_mmio_dat <= mmu_pmu_misses_w;
          8'hD8:   l0_mmio_dat <= mmu_pmu_walks_w;
          8'hE0:   l0_mmio_dat <= mmu_pmu_faults_w;
          8'hE8:   l0_mmio_dat <= sram_pmu_rd_w;
          8'hF0:   l0_mmio_dat <= sram_pmu_wr_w;
          8'hF8:   l0_mmio_dat <= sram_pmu_oob_w;
          default: l0_mmio_dat <= 64'd0;
        endcase
      end else begin
        l0_mmio_dat <= 64'd0;
      end
    end
  end
`endif

  always_ff @(posedge sys_clk) begin : ff_l0_mmio
    if (soc_rst_q) begin
      l0_mmio_ack      <= 1'b0;
`ifndef GOWIN_FPGA_FIT
      l0_mmio_dat      <= 64'd0;
`endif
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
      xip_clear_ctrs_q  <= 1'b0;
      xip_flush_q       <= 1'b0;
      sram_clear_ctrs_q <= 1'b0;
    end else begin
      l0_mmio_ack       <= 1'b0;
      l0_flash_inv_q    <= 1'b0;
      l0_clear_ctrs_q   <= 1'b0;
      l2_flush_wb_q     <= 1'b0;
      l2_clear_ctrs_q   <= 1'b0;
      xip_clear_ctrs_q  <= 1'b0;
      xip_flush_q       <= 1'b0;
      sram_clear_ctrs_q <= 1'b0;

      if (mmio_req_active_w && (mmio_slv_sel_w == SLV_L0)) begin
        l0_mmio_ack <= 1'b1;
        if (mmio_we_w) begin
`ifndef GOWIN_FPGA_FIT
          l0_mmio_dat <= 64'd0;
`endif
          if (mmio_adr_w[11:8] == 4'h0) begin
            if ({mmio_adr_w[7:3], 3'b000} == 8'h00) begin
              l0_en_q         <= mmio_dat_w[0];
              l0_flash_inv_q  <= mmio_dat_w[1] || (mmio_dat_w[19:16] != l0_domain_id_q);
              l0_dtcm_en_q    <= mmio_dat_w[2];
              ddr_lat_cyc_q   <= mmio_dat_w[13:8];
              l0_domain_id_q  <= mmio_dat_w[19:16];
              l0_clear_ctrs_q <= mmio_dat_w[24];
            end else if ({mmio_adr_w[7:3], 3'b000} == 8'h38) begin
              sram_clear_ctrs_q <= mmio_dat_w[0];
            end else if ({mmio_adr_w[7:3], 3'b000} == 8'h40) begin
              l2_en_q           <= mmio_dat_w[0];
              l2_flush_wb_q     <= mmio_dat_w[1];
              l2_lat_cyc_q      <= mmio_dat_w[11:8];
              l2_clear_ctrs_q   <= mmio_dat_w[24];
              sram_clear_ctrs_q <= mmio_dat_w[24];
            end else if ({mmio_adr_w[7:3], 3'b000} == 8'h88) begin
              xip_clear_ctrs_q  <= mmio_dat_w[0];
              xip_flush_q       <= mmio_dat_w[1];
            end
          end
`ifndef GOWIN_FPGA_FIT
        end else if (mmio_adr_w[11:8] == 4'h1) begin
          unique case ({mmio_adr_w[7:3], 3'b000})
            8'h00:   l0_mmio_dat <= {sysmon_vccbram_raw_i, sysmon_vccaux_raw_i,
                                     sysmon_vccint_raw_i, sysmon_temp_raw_i};
            8'h08:   l0_mmio_dat <= {63'd0, sysmon_therm_trip_i};
            default: l0_mmio_dat <= 64'd0;
          endcase
        end else if (mmio_adr_w[11:8] == 4'h0) begin
          unique case ({mmio_adr_w[7:3], 3'b000})
            8'h00:   l0_mmio_dat <= {32'd0, l0_scrub_busy_w, 11'd0,
                                     l0_domain_id_q, 2'd0, ddr_lat_cyc_q, 5'd0, l0_dtcm_en_q, 1'b0, l0_en_q};
            8'h08:   l0_mmio_dat <= l0_pmu_hits_w;
            8'h10:   l0_mmio_dat <= l0_pmu_misses_w;
            8'h18:   l0_mmio_dat <= l0_pmu_flash_invs_w;
            8'h20:   l0_mmio_dat <= l0_pmu_scrubs_w;
            8'h28:   l0_mmio_dat <= l1d_pmu_hits_w;
            8'h30:   l0_mmio_dat <= l1d_pmu_misses_w;
            8'h38:   l0_mmio_dat <= {32'd0, 16'(MAIN_SRAM_KB), 10'd0, xip_flush_busy_w,
                                     FPGA_PSRAM_ON_OCSRAM, USE_ONCHIP_MAIN_SRAM, L1D_CACHE_EN, PMP_EN, MMU_EN};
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
            8'hB8:   l0_mmio_dat <= {62'd0, xip_flush_busy_w, hub_timeout_alert_w};
            8'hC0:   l0_mmio_dat <= xip_pmu_psram_wb_w;
            8'hC8:   l0_mmio_dat <= mmu_pmu_hits_w;
            8'hD0:   l0_mmio_dat <= mmu_pmu_misses_w;
            8'hD8:   l0_mmio_dat <= mmu_pmu_walks_w;
            8'hE0:   l0_mmio_dat <= mmu_pmu_faults_w;
            8'hE8:   l0_mmio_dat <= sram_pmu_rd_w;
            8'hF0:   l0_mmio_dat <= sram_pmu_wr_w;
            8'hF8:   l0_mmio_dat <= sram_pmu_oob_w;
            default: l0_mmio_dat <= 64'd0;
          endcase
        end else begin
          l0_mmio_dat <= 64'd0;
`endif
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

  // SLV0 (`0x4000_0000+`): Either DDR3-Free On-Chip Main SRAM (`USE_ONCHIP_MAIN_SRAM=1`)
  // OR Legacy Tang 138K 64 KiB Write-Back L2 + DDR3 Subsystem (`USE_ONCHIP_MAIN_SRAM=0`).
  generate
    if (USE_ONCHIP_MAIN_SRAM) begin : g_slv0_main_sram
      /* verilator lint_off UNUSEDSIGNAL */
      logic [63:0] main_sram_mbist_dout_u;
      wire unused_l2_ddr_cfg_w = &{1'b0, l2_en_q, l2_flush_wb_q, l2_clear_ctrs_q, l2_lat_cyc_q,
                                   ddr_lat_cyc_q, DDR_SIM_WORDS[0], SIM_DDR_LATENCY,
                                   DDR_COMPACT_MAP, ENABLE_DDR3_PINS};
      /* verilator lint_on UNUSEDSIGNAL */

      tang_main_sram_axi #(
          .MAIN_SRAM_KB (MAIN_SRAM_KB)
      ) u_main_sram (
          .clk_i              (sys_clk),
          .rst_i              (soc_rst_q),
          .clear_ctrs_i       (sram_clear_ctrs_q),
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
          .pmu_rd_txns_o      (sram_pmu_rd_w),
          .pmu_wr_txns_o      (sram_pmu_wr_w),
          .pmu_oob_errs_o     (sram_pmu_oob_w),
          .mbist_en_i         (1'b0),
          .mbist_we_i         (1'b0),
          .mbist_macro_sel_i  (8'd0),
          .mbist_addr_i       (9'd0),
          .mbist_din_i        (64'd0),
          .mbist_dout_o       (main_sram_mbist_dout_u)
      );

      assign l2_busy_w          = 1'b0;
      assign ddr_calib_done_w   = 1'b1;
      assign ddr_is_real_emif_w = 1'b0;
      assign l2_pmu_hits_w      = 64'd0;
      assign l2_pmu_misses_w    = 64'd0;
      assign l2_pmu_wb_w        = 64'd0;
      assign l2_pmu_word_txns_w = 64'd0;
      assign l2_pmu_ddr_rd_w    = 64'd0;
      assign l2_pmu_ddr_wr_w    = 64'd0;

`ifdef GOWIN_DDR3_EMIF
      assign ddr_pll_stop_o     = 1'b0;
`endif
`ifdef TANG138K_ENABLE_DDR3_PINS
      assign ddr_addr           = 15'd0;
      assign ddr_bank           = 3'd0;
      assign ddr_dq             = 32'bz;
      assign ddr_dqs            = 4'bz;
      assign ddr_dqs_n          = 4'bz;
      assign ddr_dm             = 4'd0;
      assign ddr_ck             = 1'b0;
      assign ddr_ck_n           = 1'b1;
      assign ddr_cke            = 1'b0;
      assign ddr_cs             = 1'b1;
      assign ddr_ras            = 1'b1;
      assign ddr_cas            = 1'b1;
      assign ddr_we             = 1'b1;
      assign ddr_odt            = 1'b0;
      assign ddr_reset_n        = 1'b0;
`endif
    end else begin : g_slv0_l2_ddr3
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
    end
  endgenerate

  // SLV1 (`0x2000_0000` Flash CS0# + `0x3000_0000` PSRAM CS1# OR Optional 64 KiB On-Chip SRAM)
  logic         xip_s1_arvalid, xip_s1_arready, xip_s1_rvalid, xip_s1_rready, xip_s1_rlast;
  logic         xip_s1_fill256_valid;
  logic [24:0]  xip_s1_araddr, xip_s1_awaddr;
  logic [7:0]   xip_s1_arlen, xip_s1_wstrb;
  logic [1:0]   xip_s1_arid, xip_s1_rresp, xip_s1_rid, xip_s1_awid, xip_s1_bresp, xip_s1_bid;
  logic [63:0]  xip_s1_rdata, xip_s1_wdata;
  logic [255:0] xip_s1_fill256_data;
  logic         xip_s1_awvalid, xip_s1_awready, xip_s1_wvalid, xip_s1_wready, xip_s1_bvalid, xip_s1_bready;

  generate
    if (!USE_ONCHIP_MAIN_SRAM && FPGA_PSRAM_ON_OCSRAM) begin : g_slv1_fpga_ocsram_mux
      logic         oc_arvalid, oc_arready, oc_rvalid, oc_rready, oc_rlast, oc_fill256_valid;
      logic [63:0]  oc_rdata;
      logic [1:0]   oc_rresp, oc_rid;
      logic [255:0] oc_fill256_data;
      logic         oc_awvalid, oc_awready, oc_wvalid, oc_wready, oc_bvalid, oc_bready;
      logic [1:0]   oc_bresp, oc_bid;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [63:0]  oc_mbist_dout_u;
      /* verilator lint_on UNUSEDSIGNAL */

      logic s1_rd_busy_q, s1_rd_ocsram_q;
      logic s1_wr_busy_q, s1_wr_ocsram_q, s1_wr_aw_done_q, s1_wr_w_done_q;

      // Read 1-to-2 AXI4 demux: bit[24]==0 -> XIP Flash, bit[24]==1 -> 64 KiB On-Chip SRAM
      assign xip_s1_arvalid = !s1_rd_busy_q && s1_arvalid && !s1_araddr[24];
      assign oc_arvalid     = !s1_rd_busy_q && s1_arvalid &&  s1_araddr[24];
      assign s1_arready     = !s1_rd_busy_q && (s1_araddr[24] ? oc_arready : xip_s1_arready);
      assign xip_s1_araddr  = s1_araddr;
      assign xip_s1_arlen   = s1_arlen;
      assign xip_s1_arid    = s1_arid;

      assign s1_rvalid        = s1_rd_busy_q && (s1_rd_ocsram_q ? oc_rvalid        : xip_s1_rvalid);
      assign s1_rdata         = s1_rd_ocsram_q ? oc_rdata         : xip_s1_rdata;
      assign s1_rresp         = s1_rd_ocsram_q ? oc_rresp         : xip_s1_rresp;
      assign s1_rlast         = s1_rd_ocsram_q ? oc_rlast         : xip_s1_rlast;
      assign s1_rid           = s1_rd_ocsram_q ? oc_rid           : xip_s1_rid;
`ifdef GOWIN_FPGA_FIT
      assign s1_fill256_valid = 1'b0;
      assign s1_fill256_data  = 256'd0;
      /* verilator lint_off UNUSEDSIGNAL */
      wire unused_s1_f256_fit_w = &{1'b0, oc_fill256_valid, oc_fill256_data, xip_s1_fill256_valid, xip_s1_fill256_data};
      /* verilator lint_on UNUSEDSIGNAL */
`else
      assign s1_fill256_valid = s1_rd_busy_q && (s1_rd_ocsram_q ? oc_fill256_valid : xip_s1_fill256_valid);
      assign s1_fill256_data  = s1_rd_ocsram_q ? oc_fill256_data  : xip_s1_fill256_data;
`endif
      assign oc_rready        = s1_rd_busy_q &&  s1_rd_ocsram_q && s1_rready;
      assign xip_s1_rready    = s1_rd_busy_q && !s1_rd_ocsram_q && s1_rready;

      // Write 1-to-2 AXI4 demux (requires AWVALID to decode target bit[24], supports same-cycle or staggered AW/W)
      wire wr_sel_c     = s1_wr_busy_q ? s1_wr_ocsram_q : s1_awaddr[24];
      wire wr_aw_gate_c = s1_wr_busy_q ? !s1_wr_aw_done_q : 1'b1;
      wire wr_w_gate_c  = s1_wr_busy_q ? !s1_wr_w_done_q  : s1_awvalid;

      assign xip_s1_awvalid = wr_aw_gate_c && s1_awvalid && !wr_sel_c;
      assign oc_awvalid     = wr_aw_gate_c && s1_awvalid &&  wr_sel_c;
      assign s1_awready     = wr_aw_gate_c && (wr_sel_c ? oc_awready : xip_s1_awready);
      assign xip_s1_awaddr  = s1_awaddr;
      assign xip_s1_awid    = s1_awid;

      assign xip_s1_wvalid  = wr_w_gate_c && s1_wvalid && !wr_sel_c;
      assign oc_wvalid      = wr_w_gate_c && s1_wvalid &&  wr_sel_c;
      assign s1_wready      = wr_w_gate_c && (wr_sel_c ? oc_wready : xip_s1_wready);
      assign xip_s1_wdata   = s1_wdata;
      assign xip_s1_wstrb   = s1_wstrb;

      assign s1_bvalid      = s1_wr_busy_q && (s1_wr_ocsram_q ? oc_bvalid : xip_s1_bvalid);
      assign s1_bresp       = s1_wr_ocsram_q ? oc_bresp : xip_s1_bresp;
      assign s1_bid         = s1_wr_ocsram_q ? oc_bid   : xip_s1_bid;
      assign oc_bready      = s1_wr_busy_q &&  s1_wr_ocsram_q && s1_bready;
      assign xip_s1_bready  = s1_wr_busy_q && !s1_wr_ocsram_q && s1_bready;

      wire s1_aw_fire_c = s1_awvalid && s1_awready;
      wire s1_w_fire_c  = s1_wvalid  && s1_wready;

      always_ff @(posedge sys_clk) begin : ff_s1_ocsram_mux
        if (soc_rst_q) begin
          s1_rd_busy_q    <= 1'b0;
          s1_rd_ocsram_q  <= 1'b0;
          s1_wr_busy_q    <= 1'b0;
          s1_wr_ocsram_q  <= 1'b0;
          s1_wr_aw_done_q <= 1'b0;
          s1_wr_w_done_q  <= 1'b0;
        end else begin
          if (!s1_rd_busy_q) begin
            if (s1_arvalid && s1_arready) begin
              s1_rd_busy_q   <= 1'b1;
              s1_rd_ocsram_q <= s1_araddr[24];
            end
          end else if (s1_rvalid && s1_rready && s1_rlast) begin
            s1_rd_busy_q <= 1'b0;
          end

          if (!s1_wr_busy_q) begin
            if (s1_aw_fire_c || s1_w_fire_c) begin
              s1_wr_busy_q    <= 1'b1;
              s1_wr_ocsram_q  <= s1_awaddr[24];
              s1_wr_aw_done_q <= s1_aw_fire_c;
              s1_wr_w_done_q  <= s1_w_fire_c;
            end
          end else begin
            if (s1_aw_fire_c) s1_wr_aw_done_q <= 1'b1;
            if (s1_w_fire_c)  s1_wr_w_done_q  <= 1'b1;
            if (s1_bvalid && s1_bready) begin
              s1_wr_busy_q    <= 1'b0;
              s1_wr_aw_done_q <= 1'b0;
              s1_wr_w_done_q  <= 1'b0;
            end
          end
        end
      end

      tang_main_sram_axi #(
          .MAIN_SRAM_KB (64)
      ) u_fpga_ocsram (
          .clk_i              (sys_clk),
          .rst_i              (soc_rst_q),
          .clear_ctrs_i       (sram_clear_ctrs_q),
          .s_axi_arvalid_i    (oc_arvalid),
          .s_axi_arready_o    (oc_arready),
          .s_axi_araddr_i     ({6'd0, s1_araddr[23:0]}),
          .s_axi_arlen_i      (s1_arlen),
          .s_axi_arid_i       (s1_arid),
          .s_axi_aruser_dma_i (1'b0),
          .s_axi_rvalid_o     (oc_rvalid),
          .s_axi_rready_i     (oc_rready),
          .s_axi_rdata_o      (oc_rdata),
          .s_axi_rresp_o      (oc_rresp),
          .s_axi_rlast_o      (oc_rlast),
          .s_axi_rid_o        (oc_rid),
          .s0_fill256_valid_o (oc_fill256_valid),
          .s0_fill256_data_o  (oc_fill256_data),
          .s_axi_awvalid_i    (oc_awvalid),
          .s_axi_awready_o    (oc_awready),
          .s_axi_awaddr_i     ({6'd0, s1_awaddr[23:0]}),
          .s_axi_awid_i       (s1_awid),
          .s_axi_wvalid_i     (oc_wvalid),
          .s_axi_wready_o     (oc_wready),
          .s_axi_wdata_i      (s1_wdata),
          .s_axi_wstrb_i      (s1_wstrb),
          .s_axi_bvalid_o     (oc_bvalid),
          .s_axi_bready_i     (oc_bready),
          .s_axi_bresp_o      (oc_bresp),
          .s_axi_bid_o        (oc_bid),
          .pmu_rd_txns_o      (sram_pmu_rd_w),
          .pmu_wr_txns_o      (sram_pmu_wr_w),
          .pmu_oob_errs_o     (sram_pmu_oob_w),
          .mbist_en_i         (1'b0),
          .mbist_we_i         (1'b0),
          .mbist_macro_sel_i  (8'd0),
          .mbist_addr_i       (9'd0),
          .mbist_din_i        (64'd0),
          .mbist_dout_o       (oc_mbist_dout_u)
      );
    end else begin : g_slv1_direct_xip
      assign xip_s1_arvalid   = s1_arvalid;
      assign s1_arready       = xip_s1_arready;
      assign xip_s1_araddr    = s1_araddr;
      assign xip_s1_arlen     = s1_arlen;
      assign xip_s1_arid      = s1_arid;
      assign s1_rvalid        = xip_s1_rvalid;
      assign xip_s1_rready    = s1_rready;
      assign s1_rdata         = xip_s1_rdata;
      assign s1_rresp         = xip_s1_rresp;
      assign s1_rlast         = xip_s1_rlast;
      assign s1_rid           = xip_s1_rid;
      assign s1_fill256_valid = xip_s1_fill256_valid;
      assign s1_fill256_data  = xip_s1_fill256_data;
      assign xip_s1_awvalid   = s1_awvalid;
      assign s1_awready       = xip_s1_awready;
      assign xip_s1_awaddr    = s1_awaddr;
      assign xip_s1_awid      = s1_awid;
      assign xip_s1_wvalid    = s1_wvalid;
      assign s1_wready        = xip_s1_wready;
      assign xip_s1_wdata     = s1_wdata;
      assign xip_s1_wstrb     = s1_wstrb;
      assign s1_bvalid        = xip_s1_bvalid;
      assign xip_s1_bready    = s1_bready;
      assign s1_bresp         = xip_s1_bresp;
      assign s1_bid           = xip_s1_bid;

      if (!USE_ONCHIP_MAIN_SRAM) begin : g_no_ocsram_pmu
        /* verilator lint_off UNUSEDSIGNAL */
        wire unused_sram_clr_w = sram_clear_ctrs_q;
        /* verilator lint_on UNUSEDSIGNAL */
        assign sram_pmu_rd_w  = 64'd0;
        assign sram_pmu_wr_w  = 64'd0;
        assign sram_pmu_oob_w = 64'd0;
      end
    end
  endgenerate

  // 32 KiB Dual-CS Hardware XIP Flash (CS0#) / QSPI PSRAM (CS1#) Cache + Prefetcher
  logic        xip_cyc, xip_stb, xip_we, xip_cs_sel, xip_abort, xip_ack, xip_err, xip_busy, spi_mmio_active;
  logic [23:0] xip_adr;
  logic [63:0] xip_wdata, xip_dat;
  logic [7:0]  xip_wstrb;

`ifdef GOWIN_FPGA_FIT
  localparam bit XIP_RO_ONLY_LP = FPGA_PSRAM_ON_OCSRAM;
`else
  localparam bit XIP_RO_ONLY_LP = 1'b0;
`endif
  tang_xip_cache_prefetch #(.LINES(1024), .RO_XIP_ONLY(XIP_RO_ONLY_LP)) u_xip_cache (
      .clk_i                 (sys_clk),
      .rst_i                 (soc_rst_q),
      .clear_ctrs_i          (xip_clear_ctrs_q),
      .flush_i               (xip_flush_q),
      .s_axi_arvalid_i       (xip_s1_arvalid),
      .s_axi_arready_o       (xip_s1_arready),
      .s_axi_araddr_i        (xip_s1_araddr),
      .s_axi_arlen_i         (xip_s1_arlen),
      .s_axi_arid_i          (xip_s1_arid),
      .s_axi_rvalid_o        (xip_s1_rvalid),
      .s_axi_rready_i        (xip_s1_rready),
      .s_axi_rdata_o         (xip_s1_rdata),
      .s_axi_rresp_o         (xip_s1_rresp),
      .s_axi_rlast_o         (xip_s1_rlast),
      .s_axi_rid_o           (xip_s1_rid),
      .s_axi_fill256_valid_o (xip_s1_fill256_valid),
      .s_axi_fill256_data_o  (xip_s1_fill256_data),
      .s_axi_awvalid_i       (xip_s1_awvalid),
      .s_axi_awready_o       (xip_s1_awready),
      .s_axi_awaddr_i        (xip_s1_awaddr),
      .s_axi_awid_i          (xip_s1_awid),
      .s_axi_wvalid_i        (xip_s1_wvalid),
      .s_axi_wready_o        (xip_s1_wready),
      .s_axi_wdata_i         (xip_s1_wdata),
      .s_axi_wstrb_i         (xip_s1_wstrb),
      .s_axi_bvalid_o        (xip_s1_bvalid),
      .s_axi_bready_i        (xip_s1_bready),
      .s_axi_bresp_o         (xip_s1_bresp),
      .s_axi_bid_o           (xip_s1_bid),
      .spi_mmio_req_i        (spi_mmio_req_w),
      .spi_mmio_active_i     (spi_mmio_active),
      .xip_cyc_o             (xip_cyc),
      .xip_stb_o             (xip_stb),
      .xip_we_o              (xip_we),
      .xip_cs_sel_o          (xip_cs_sel),
      .xip_adr_o             (xip_adr),
      .xip_wdata_o           (xip_wdata),
      .xip_wstrb_o           (xip_wstrb),
      .xip_abort_o           (xip_abort),
      .xip_ack_i             (xip_ack),
      .xip_err_i             (xip_err),
      .xip_dat_i             (xip_dat),
      .xip_busy_i            (xip_busy),
      .pmu_hits_o            (xip_pmu_hits_w),
      .pmu_misses_o          (xip_pmu_misses_w),
      .pmu_pref_issued_o     (xip_pmu_pref_iss_w),
      .pmu_pref_hits_o       (xip_pmu_pref_hits_w),
      .pmu_psram_wb_o        (xip_pmu_psram_wb_w),
      .xip_flush_busy_o      (xip_flush_busy_w)
  );

  // =========================================================================
  // 6. Board Peripherals (`rtl/soc/*`)
  // =========================================================================
  logic       usb_dp_o_w, usb_dn_o_w, usb_oe_w;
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

  // Shared UART FIFO bridge wires between `u_uart16550` (0x1000_1000) & `u_console` (0x1000_0000)
  logic       u16550_tx_push_w, u16550_rx_pop_w, u16550_tx_clr_w, u16550_rx_clr_w;
  logic [7:0] u16550_tx_data_w, u16550_rx_data_w;
  logic       u16550_rx_empty_w, u16550_tx_full_w, u16550_tx_empty_w, u16550_tx_busy_w;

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
      .usb_crc_err_cnt_i (usb_cerr_w),
      .ext_tx_push_i     (u16550_tx_push_w),
      .ext_tx_data_i     (u16550_tx_data_w),
      .ext_rx_pop_i      (u16550_rx_pop_w),
      .ext_tx_clr_i      (u16550_tx_clr_w),
      .ext_rx_clr_i      (u16550_rx_clr_w),
      .ext_rx_data_o     (u16550_rx_data_w),
      .ext_rx_empty_o    (u16550_rx_empty_w),
      .ext_tx_full_o     (u16550_tx_full_w),
      .ext_tx_empty_o    (u16550_tx_empty_w),
      .ext_tx_busy_o     (u16550_tx_busy_w)
  );

  wire u16550_stb_w = mmio_req_active_w && (mmio_slv_sel_w == SLV_UART16550);
  wire u16550_cyc_w = u16550_stb_w || (mmio_busy_w && (mmio_busy_slv_w == SLV_UART16550));
  w15_ns16550_wb u_uart16550 (
      .clk_i          (sys_clk),
      .rst_i          (soc_rst_q),
      .wb_cyc_i       (u16550_cyc_w),
      .wb_stb_i       (u16550_stb_w),
      .wb_we_i        (mmio_we_w),
      .wb_adr_i       (mmio_adr_w[11:0]),
      .wb_dat_i       (mmio_dat_w),
      .wb_sel_i       (mmio_sel_w),
      .wb_stall_o     (u16550_stall),
      .wb_ack_o       (u16550_ack),
      .wb_err_o       (u16550_err),
      .wb_dat_o       (u16550_dat),
      .con_tx_push_o  (u16550_tx_push_w),
      .con_tx_data_o  (u16550_tx_data_w),
      .con_rx_pop_o   (u16550_rx_pop_w),
      .con_tx_clr_o   (u16550_tx_clr_w),
      .con_rx_clr_o   (u16550_rx_clr_w),
      .con_rx_data_i  (u16550_rx_data_w),
      .con_rx_empty_i (u16550_rx_empty_w),
      .con_tx_full_i  (u16550_tx_full_w),
      .con_tx_empty_i (u16550_tx_empty_w),
      .con_tx_busy_i  (u16550_tx_busy_w),
      .uart_irq_o     (uart16550_irq_w)
  );

  // HyperPIO v2.1 Native Wishbone B4 Programmable I/O Peripheral (`0x1006_0000`)
  wire hpio_stb_w = mmio_req_active_w && (mmio_slv_sel_w == SLV_HYPERPIO);
  wire hpio_cyc_w = hpio_stb_w || (mmio_busy_w && (mmio_busy_slv_w == SLV_HYPERPIO));
  tang_hyperpio_wb_bridge #(
      .NUM_SM           (3),
      .PIO_PINS         (16),
      .IMEM_DEPTH       (64),
      .DMEM_WORDS       (256),
      .FIFO_DEPTH       (4),
      .IMEM_RD_EN       (1'b1),
      .CFG_SHADOW_RD_EN (1'b1)
  ) u_hyperpio (
      .clk_i      (sys_clk),
      .rst_i      (soc_rst_q),
      .wb_cyc_i   (hpio_cyc_w),
      .wb_stb_i   (hpio_stb_w),
      .wb_we_i    (mmio_we_w),
      .wb_adr_i   (mmio_adr_w[11:0]),
      .wb_dat_i   (mmio_dat_w),
      .wb_sel_i   (mmio_sel_w),
      .wb_stall_o (hpio_stall),
      .wb_ack_o   (hpio_ack),
      .wb_err_o   (hpio_err),
      .wb_dat_o   (hpio_dat),
      .ui_in_i    (hpio_ui_in_i),
      .uo_out_o   (hpio_uo_out_o),
      .uio_in_i   (hpio_uio_in_i),
      .uio_out_o  (hpio_uio_out_o),
      .uio_oe_o   (hpio_uio_oe_o),
      .ext_evt_i  (8'd0),
      .ext_evt_o  (hpio_ext_evt_o_w),
      .pio_irq_o  (hpio_irq_w),
      .pio_irq0_o (hpio_irq0_w),
      .pio_irq1_o (hpio_irq1_w)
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
      .lcd_cs_no      (lcd_cs_n),
      .dma_done_irq_o (lcd_dma_irq_w)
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

  logic psram_cs_n_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [3:0] qspi_io_o_u, qspi_io_oe_o_u;
  /* verilator lint_on UNUSEDSIGNAL */

  tang_spi_flash #(.DEFAULT_HALF_DIV(2), .XIP_HALF_DIV(1), .ENABLE_QSPI(1'b0)) u_spi_flash (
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
      .xip_cs_sel_i  (xip_cs_sel),
      .xip_we_i      (xip_we),
      .xip_wdata_i   (xip_wdata),
      .xip_wstrb_i   (xip_wstrb),
      .xip_abort_i   (xip_abort),
      .xip_wb_ack_o  (xip_ack),
      .xip_wb_err_o  (xip_err),
      .xip_wb_dat_o  (xip_dat),
      .xip_busy_o    (xip_busy),
      .mmio_active_o (spi_mmio_active),
      .flash_sck_o   (flash_sck),
      .flash_cs_no   (flash_cs_n),
      .psram_cs_no   (psram_cs_n_w),
      .flash_mosi_o  (flash_mosi),
      .flash_miso_i  (flash_miso),
      .qspi_io_o     (qspi_io_o_u),
      .qspi_io_oe_o  (qspi_io_oe_o_u),
      .qspi_io_i     (4'd0)
  );

`ifdef TANG_DUAL_CS_PSRAM
  assign psram_cs_n = psram_cs_n_w;
`endif

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_soc_ok_w = &{1'b0, bram_stall, con_stall, lcd_stall, gpio_stall, ws_stall, psram_cs_n_w,
                           clint_stall, clint_err, plic_stall, plic_err, u16550_stall, u16550_err,
                           hpio_irq_w, hpio_ext_evt_o_w
`ifdef GOWIN_FPGA_FIT
                           , s0_fill256_valid, s0_fill256_data, s1_fill256_valid, s1_fill256_data
`endif
                           };
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : tang_console_138k_soc_top

`default_nettype wire
`endif // TANG_CONSOLE_138K_SOC_TOP_SV_
