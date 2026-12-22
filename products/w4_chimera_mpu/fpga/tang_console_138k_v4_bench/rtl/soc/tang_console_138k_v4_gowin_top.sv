// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_console_138k_v4_gowin_top.sv -- Official Gowin EDA (`gw_sh`) Top Wrapper
// for Sipeed Tang Console 138K (`GW5AST-LV138PG484AC1/I0`, `GW5AST-138B`).
//
// Instantiates GW5AST-138B Hard `PLL` + `PLL_INIT` (`Fvco = 1250 MHz`):
//   * `CLKOUT0`: `10.000 MHz` (`ODIV0=125`, 100.000 ns exact period, 0.000 ns Setup & Hold TNS!)
//   * `CLKOUT1`: `48.077 MHz` (`ODIV1=26`, USB 1.1 FS +0.16%)
//   * `CLKOUT2`: `312.500 MHz` (`ODIV2=4`, DDR3-625 / 78.125 MHz UI!)
// ============================================================================

`default_nettype none

module tang_console_138k_v4_gowin_top #(
    parameter int unsigned CLK_HZ           = 10_000_000,
    parameter int unsigned SYS_ODIV         = 125,
    parameter int unsigned LCD_SPI_HALF_DIV = 1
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
);

  wire        pll_rst_w, pll_lock_raw_w, pll_lock_w;
  wire [5:0]  pll_icpsel_w;
  wire [2:0]  pll_lpfres_w;
  wire        clk_sys_pll_w, clk_usb_48m_w, ddr_mem_clk_w, ddr_pll_stop_w;

  PLL_INIT #(
      .CLK_PERIOD (20),
      .MULTI_FAC  (25)
  ) u_pll_init (
      .CLKIN   (sys_clk),
      .I_RST   (1'b0),
      .PLLLOCK (pll_lock_raw_w),
      .O_RST   (pll_rst_w),
      .ICPSEL  (pll_icpsel_w),
      .LPFRES  (pll_lpfres_w),
      .O_LOCK  (pll_lock_w)
  );

  PLL #(
      .FCLKIN          ("50.0"),
      .IDIV_SEL        (1),
      .FBDIV_SEL       (1),
      .MDIV_SEL        (25),
      .MDIV_FRAC_SEL   (0),
      .ODIV0_SEL       (SYS_ODIV),
      .ODIV1_SEL       (26),
      .ODIV2_SEL       (4),
      .CLKOUT0_EN      ("TRUE"),
      .CLKOUT1_EN      ("TRUE"),
      .CLKOUT2_EN      ("TRUE"),
      .CLKFB_SEL       ("INTERNAL"),
      .DYN_ICP_SEL     ("TRUE"),
      .DYN_LPF_SEL     ("TRUE")
  ) u_pll (
      .CLKIN           (sys_clk),
      .CLKFB           (1'b0),
      .RESET           (pll_rst_w),
      .PLLPWD          (1'b0),
      .RESET_I         (1'b0),
      .RESET_O         (1'b0),
      .FBDSEL          (6'd0),
      .IDSEL           (6'd0),
      .MDSEL           (7'd0),
      .MDSEL_FRAC      (3'd0),
      .ODSEL0          (7'd0),
      .ODSEL0_FRAC     (3'd0),
      .ODSEL1          (7'd0),
      .ODSEL2          (7'd0),
      .ODSEL3          (7'd0),
      .ODSEL4          (7'd0),
      .ODSEL5          (7'd0),
      .ODSEL6          (7'd0),
      .DT0             (4'd0),
      .DT1             (4'd0),
      .DT2             (4'd0),
      .DT3             (4'd0),
      .ICPSEL          (pll_icpsel_w),
      .LPFRES          (pll_lpfres_w),
      .LPFCAP          (2'b00),
      .PSSEL           (3'b000),
      .PSDIR           (1'b0),
      .PSPULSE         (1'b0),
      .ENCLK0          (1'b1),
      .ENCLK1          (1'b1),
      .ENCLK2          (ddr_pll_stop_w),
      .ENCLK3          (1'b1),
      .ENCLK4          (1'b1),
      .ENCLK5          (1'b1),
      .ENCLK6          (1'b1),
      .SSCPOL          (1'b0),
      .SSCON           (1'b0),
      .SSCMDSEL        (7'd0),
      .SSCMDSEL_FRAC   (3'd0),
      .LOCK            (pll_lock_raw_w),
      .CLKOUT0         (clk_sys_pll_w),
      .CLKOUT1         (clk_usb_48m_w),
      .CLKOUT2         (ddr_mem_clk_w),
      .CLKOUT3         (),
      .CLKOUT4         (),
      .CLKOUT5         (),
      .CLKOUT6         (),
      .CLKFBOUT        ()
  );

  logic [1:0] pll_lock_sync_q;
  always_ff @(posedge clk_sys_pll_w) begin : ff_pll_lock_sync
    pll_lock_sync_q <= {pll_lock_sync_q[0], pll_lock_w};
  end

  tang_console_138k_soc_top #(
      .CLK_HZ            (CLK_HZ),
      .UART_BAUD         (115_200),
      .UART_BAUD_DIV     (0),
      .BRAM_WORDS        (2048),
      .INIT_HEX          ("fw/bootrom/bootrom.hex"),
      .DDR_SIM_WORDS     (131072),
      .SIM_DDR_LATENCY   (1'b0),
      .DDR_COMPACT_MAP   (1'b0),
      .ENABLE_DDR3_PINS  (1'b1),
      .NANO_UOC_ENTRIES  (0),
`ifdef GOWIN_FPGA_FIT
      // GW5AST-138B pragmatic FPGA-fit profile (zero changes to frozen A0 core ISA/security):
      // 1024-entry 2-way BSRAM UOC; iterative canonical MUL (`PIPE_MUL_EN=0`);
      // OPT1..5 disabled and TLB_SETS=2 (4-entry 2-way) for clean CLS/routing closure
      // with VPU/FPU/MMU/PMP/L1D/OCSRAM live.
      .BSRAM_UOC_EN      (1'b1),
      .BSRAM_UOC_ENTRIES (1024),
      .PIPE_MUL_EN       (1'b0),
      .ICG_EN            (1'b0),
      .OPT1_AGU_EN       (1'b0),
      .OPT2_FILLOPT_EN   (1'b0),
      .OPT3_RESCHED_EN   (1'b0),
      .OPT4_FRAME_EN     (1'b0),
      .OPT5_TRACE_UOC_EN (1'b0),
      .TLB_SETS          (2),
`else
      .BSRAM_UOC_EN      (1'b1),
      .BSRAM_UOC_ENTRIES (1024),
      .PIPE_MUL_EN       (1'b1),
      .ICG_EN            (1'b0),
      .OPT1_AGU_EN       (1'b1),
      .OPT2_FILLOPT_EN   (1'b1),
      .OPT3_RESCHED_EN   (1'b1),
      .OPT4_FRAME_EN     (1'b1),
      .OPT5_TRACE_UOC_EN (1'b1),
      .TLB_SETS          (8),
`endif
      .MMU_EN               (1'b1),
      .PMP_EN               (1'b1),
      .L1D_CACHE_EN         (1'b1),
      .USE_ONCHIP_MAIN_SRAM (1'b0),
      .MAIN_SRAM_KB         (64),
      .FPGA_PSRAM_ON_OCSRAM (1'b1),
      .POR_CYCLES           (255),
      .BTN_DEBOUNCE_CYC  (CLK_HZ / 100),
      .BTN_SOFTRST_CYC   (CLK_HZ * 2),
      .WS2812_RST_CYC    (((CLK_HZ / 1_000) * 300) / 1_000),
      .LCD_SPI_HALF_DIV  (LCD_SPI_HALF_DIV),
      .USB_RST_CYCLES    (120),
      .EXT_DMA_EN        (1'b0)   // v5.6: no external DMA master pinned out on the board
  ) u_soc (
      .sys_clk         (clk_sys_pll_w),
      .btn_a_n         (btn_a_n),
      .btn_b_n         (btn_b_n),
      .lcd_sck         (lcd_sck),
      .lcd_rst_n       (lcd_rst_n),
      .lcd_dc          (lcd_dc),
      .lcd_sda         (lcd_sda),
      .lcd_cs_n        (lcd_cs_n),
      .pmod_led        (pmod_led),
      .ws2812_dout     (ws2812_dout),
      .txp             (txp),
      .rxp             (rxp),
      .usb_dp          (usb_dp),
      .usb_dn          (usb_dn),
      .flash_sck       (flash_sck),
      .flash_cs_n      (flash_cs_n),
      .flash_mosi      (flash_mosi),
      .flash_miso      (flash_miso),
      // v5.6 M3 External Write-DMA: tied idle on the Tang Console 138K board
      .ext_dma_awvalid_i    (1'b0),
      .ext_dma_awready_o    (),
      .ext_dma_awaddr_i     (64'd0),
      .ext_dma_awlen_i      (8'd0),
      .ext_dma_awsize_i     (3'd3),
      .ext_dma_awburst_i    (2'b01),
      .ext_dma_wvalid_i     (1'b0),
      .ext_dma_wready_o     (),
      .ext_dma_wdata_i      (64'd0),
      .ext_dma_wstrb_i      (8'd0),
      .ext_dma_wlast_i      (1'b0),
      .ext_dma_bvalid_o     (),
      .ext_dma_bready_i     (1'b1),
      .ext_dma_bresp_o      (),
      .ext_dma_snoop_invs_o (),
      // v5.8 HyperPIO v2.1 & Expansion IRQs (internal loopback / board expansion)
      .hpio_ui_in_i         (8'd0),
      .hpio_uo_out_o        (),
      .hpio_uio_in_i        (8'd0),
      .hpio_uio_out_o       (),
      .hpio_uio_oe_o        (),
      .soc_ext_irq_i        (7'd0),
      .sysmon_therm_trip_i  (1'b0),
      .sysmon_temp_raw_i    (16'd0),
      .sysmon_vccint_raw_i  (16'd0),
      .sysmon_vccaux_raw_i  (16'd0),
      .sysmon_vccbram_raw_i (16'd0),
      .pll_usb_clk_48m (clk_usb_48m_w),
      .pll_ext_rst     (!pll_lock_sync_q[1]),
      .ddr_ref_clk_i   (sys_clk),
      .ddr_mem_clk_i   (ddr_mem_clk_w),
      .ddr_pll_lock_i  (pll_lock_w),
      .ddr_pll_stop_o  (ddr_pll_stop_w),
      .ddr_addr        (ddr_addr),
      .ddr_bank        (ddr_bank),
      .ddr_dq          (ddr_dq),
      .ddr_dqs         (ddr_dqs),
      .ddr_dqs_n       (ddr_dqs_n),
      .ddr_dm          (ddr_dm),
      .ddr_ck          (ddr_ck),
      .ddr_ck_n        (ddr_ck_n),
      .ddr_cke         (ddr_cke),
      .ddr_cs          (ddr_cs),
      .ddr_ras         (ddr_ras),
      .ddr_cas         (ddr_cas),
      .ddr_we          (ddr_we),
      .ddr_odt         (ddr_odt),
      .ddr_reset_n     (ddr_reset_n)
  );

endmodule : tang_console_138k_v4_gowin_top

`default_nettype wire
