// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_console_138k_v3_gowin_top.sv -- Official Gowin EDA (`gw_sh`) Top Wrapper
// for Sipeed Tang Console 138K (`GW5AST-LV138PG484AC1/I0`, `GW5AST-138B`).
//
// Instantiates ONE GW5AST-138B Hard `PLL` (`PLL_L[0]`) + `PLL_INIT`
// (`Fvco = 1200 MHz` from 50.000 MHz `V22`):
//   * `CLKOUT0`: `sys_clk_pll` on PRIMARY global spine (`ODIV0=24`->50MHz, `20`->60MHz)
//   * `CLKOUT1`: `48.000 MHz` (`ODIV1=25`) exact USB 1.1 Soft-PHY CDC-ACM!
//   * `CLKOUT2`: `400.000 MHz` (`ODIV2=3`, `ENCLK2 = ddr_pll_stop_w`) -> REAL 1 GiB
//                DDR3 SDRAM (`2x SK hynix H5TQ4G63EFR-RDC`, 32-bit DQ, 100 MHz UI)!
//
// Full 3-Tier Physical Memory Hierarchy + 6-Stage Pipelined 1.5-LSU Core:
//   * 6-stage overlapped RV64IMACV + 4-entry Posted Store Buffer (1.5-LSU)
//   * 16 x MULTALU27X18 Hard GW5AST DSPs inside `tang_vpu_128_fpga`
//   * 128 KiB True Dual-Port BSRAM BootROM (`64 x DPB`) pre-initialized
//   * 4 KiB Unmodified Canonical Banked `mosaic_tile_l0` (`SETS=32`)
//   * 64 KiB On-Chip BSRAM Write-Back / Write-Allocate L2 (`33 BSRAMs`)
//   * REAL Physical 1 GiB DDR3 SDRAM (`DDR3_Memory_Interface_Top` v5.9)
//   * `ICG_EN = 0` (0 latches, 0 derived gated clocks!)
// ============================================================================

`default_nettype none

module tang_console_138k_v3_gowin_top #(
    parameter int unsigned CLK_HZ           = 30_487_805,
    parameter int unsigned SYS_ODIV         = 41,       // 1250 MHz / 41 = 30.488 MHz (beats v2 29.49 MHz!)
    parameter int unsigned LCD_SPI_HALF_DIV = 1         // 15.2 MHz SPI SCK (<= 25 MHz)
) (
    input  logic        sys_clk,        // V22 (50 MHz board crystal)
    input  logic        btn_a_n,        // AA13
    input  logic        btn_b_n,        // AB13
    output logic        lcd_sck,        // C22
    output logic        lcd_rst_n,      // B22
    output logic        lcd_dc,         // F18
    output logic        lcd_sda,        // G21
    output logic        lcd_cs_n,       // V18
    output logic [7:0]  pmod_led,       // PMOD1
    output logic        ws2812_dout,    // J16
    output logic        txp,            // U15
    input  logic        rxp,            // V14
    inout  wire         usb_dp,         // H13
    inout  wire         usb_dn,         // G13
    output logic        flash_sck,      // L12 (MSPI CCLK)
    output logic        flash_cs_n,     // T19
    output logic        flash_mosi,     // P22
    input  logic        flash_miso,     // R22

    // REAL Physical 1 GiB DDR3 SDRAM (2x SK hynix H5TQ4G63EFR-RDC, 32-bit SSTL15)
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

  // =========================================================================
  // 1. GW5AST-138B Hard PLL (`PLL_L[0]`) + Official Gowin PLL_INIT Calibration
  //    Fclkin = 50.0 MHz, IDIV=1 (Fpfd=50 MHz), FBDIV=1, MDIV=25 -> Fvco = 1250.0 MHz
  //      CLKOUT0 = 1250 / 41 = 30.488 MHz SoC (beats v2 29.49 MHz!)
  //      CLKOUT1 = 1250 / 26 = 48.077 MHz USB 1.1 FS (+0.16%, inside +-0.25% spec!)
  //      CLKOUT2 = 1250 / 4  = 312.500 MHz DDR3-625 (tCK=3200ps, 78.125 MHz UI!)
  // =========================================================================
  wire        pll_rst_w;
  wire        pll_lock_raw_w;
  wire        pll_lock_w;
  wire [5:0]  pll_icpsel_w;
  wire [2:0]  pll_lpfres_w;
  wire        clk_sys_pll_w;
  wire        clk_usb_48m_w;
  wire        ddr_mem_clk_w;
  wire        ddr_pll_stop_w;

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
      .ODIV1_SEL       (26),            // 48.077 MHz USB FS (+0.16%, USB 1.1 spec-legal!)
      .ODIV2_SEL       (4),             // 312.500 MHz DDR3-625 memory_clk (78.125 MHz UI)!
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
      .ENCLK2          (ddr_pll_stop_w), // Directly wired to DDR3 IP pll_stop (per Sipeed ref!)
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

  // Synchronize PLL lock release cleanly into clk_sys_pll_w domain
  logic [1:0] pll_lock_sync_q;
  always_ff @(posedge clk_sys_pll_w) begin : ff_pll_lock_sync
    pll_lock_sync_q <= {pll_lock_sync_q[0], pll_lock_w};
  end

  // =========================================================================
  // 2. Mini Mosaic RV v3 Flagship SoC (Real 1 GiB DDR3 + 64K L2 + 4K L0)
  // =========================================================================
  tang_console_138k_demo_top #(
      .CLK_HZ            (CLK_HZ),
      .UART_BAUD         (115_200),
      .UART_BAUD_DIV     (0),
      .BRAM_WORDS        (16384),       // 128 KiB True Dual-Port BootROM/SRAM (`64 DPB`)
      .INIT_HEX          ("fw/rtos/firmware.hex"),
      .DDR_SIM_WORDS     (131072),
      .SIM_DDR_LATENCY   (1'b0),
      .DDR_COMPACT_MAP   (1'b0),        // Real 1 GiB Physical DDR3 SDRAM (no BSRAM remap!)
      .ENABLE_DDR3_PINS  (1'b1),
      .NANO_UOC_ENTRIES  (0),
      .BSRAM_UOC_EN      (1'b1),
      .BSRAM_UOC_ENTRIES (512),
      .PIPE_MUL_EN       (1'b1),
      .ICG_EN            (1'b0),        // 0 latches, 0 derived gated clocks
      .POR_CYCLES        (255),
      .BTN_DEBOUNCE_CYC  (CLK_HZ / 100),
      .BTN_SOFTRST_CYC   (CLK_HZ * 2),
      .WS2812_RST_CYC    ((CLK_HZ / 1_000_000) * 300),
      .LCD_SPI_HALF_DIV  (LCD_SPI_HALF_DIV),
      .USB_RST_CYCLES    (120)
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

endmodule : tang_console_138k_v3_gowin_top

`default_nettype wire
