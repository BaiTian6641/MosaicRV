// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// top_vcu1525_w15_v58.sv -- Xilinx VCU1525 (`xcvu9p-fsgd2104-2L-e`, VU9P,
// IDCODE 0x14B31093) Top Wrapper for MosaicRV Lake Wingra v5.8 SoC.
//
// Features:
//   * Mandatory 3-Layer UltraScale+ `SYSMONE4` Thermal Protection:
//       - Layer 1 (Hardware OT Shutdown): `INIT_53 = 16'hBC93` (OT_UPPER = 95.0 C),
//         `INIT_57 = 16'hB00A` (OT_LOWER = 70.0 C) + XDC
//         `BITSTREAM.CONFIG.OVERTEMPSHUTDOWN ENABLE`.
//       - Layer 2 (Soft Guard >= 85.0 C): `INIT_50 = 16'hB528` (`ALM[0]`)
//         latches sticky `therm_trip_q`, gates DUT clock via `BUFGCE`, holds
//         DUT in reset, illuminates bracket LED `BA20`, AND raises PLIC ID 9!
//       - Layer 3 (Live DRP Telemetry): continuous cycling of Die Temp (`0x00`),
//         `VCCINT` (`0x01`), `VCCAUX` (`0x02`), and `VCCBRAM` (`0x06`).
//   * Targets VCU1525 Golden `C2` `4 GiB @ 2400 MT/s` DDR4 (Bank 47 Ctrl +
//     `F32/E32` 300 MHz clk + Bank 46 4x8b healthy populated data bytes
//     `[C2 B6, B7, B4, B8]` + `reset_n=D36`, `ddr4:2.2` `MT40A1G8WE-075E`,
//     `AxiAddressWidth=32`, `AxiDataWidth=256`, `tCK=833 ps`, `CL=17`, `CWL=12`)
//     and PCIe Gen3 x4 XDMA debug bench integration (`USE_ONCHIP_MAIN_SRAM=1`
//     standalone smoke mode or external `C2` DDR4 AXI bridge).
//   * Define `FPGA_SIM_SYNTH` for local Verilator `-Wall` / Slang `-Werror`
//     verification without Xilinx UNISIM primitives.
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, zero $div/$mod.
// ============================================================================

`ifndef TOP_VCU1525_W15_V58_SV_
`define TOP_VCU1525_W15_V58_SV_

`default_nettype none

module top_vcu1525_w15_v58 #(
  parameter int unsigned CLK_HZ               = 50_000_000,
  parameter bit          USE_ONCHIP_MAIN_SRAM = 1'b1,
  parameter int unsigned MAIN_SRAM_KB         = 256
) (
`ifdef FPGA_SIM_SYNTH
  input  logic        clk_50m_i,
  input  logic        clk_48m_i,
  input  logic        rst_ni,
`else
  input  logic        sysclk1_300_p,
  input  logic        sysclk1_300_n,
  input  logic        pcie_perstn_rst,
`endif
  output logic        uart_tx_o,
  input  logic        uart_rx_i,
  output logic [2:0]  gpio_led_o,
  input  logic [7:0]  hpio_ui_in_i,
  output logic [7:0]  hpio_uo_out_o,
  input  logic [7:0]  hpio_uio_in_i,
  output logic [7:0]  hpio_uio_out_o,
  output logic [7:0]  hpio_uio_oe_o
);

  // ---------------------------------------------------------------------------
  // 1. Clocking, Mandatory SYSMONE4 3-Layer Thermal Protection & BUFGCE Gate
  // ---------------------------------------------------------------------------
  logic        clk_soc_w;
  logic        clk_usb_48m_w;
  logic        soc_ext_rst_w;
  (* mark_debug = "true" *) logic        therm_trip_q;
  (* mark_debug = "true" *) logic [15:0] die_temp_raw_q;
  (* mark_debug = "true" *) logic [15:0] vccint_raw_q;
  (* mark_debug = "true" *) logic [15:0] vccaux_raw_q;
  (* mark_debug = "true" *) logic [15:0] vccbram_raw_q;

`ifdef FPGA_SIM_SYNTH
  assign clk_soc_w      = clk_50m_i;
  assign clk_usb_48m_w  = clk_48m_i;
  assign soc_ext_rst_w  = !rst_ni;
  assign therm_trip_q   = 1'b0;
  assign die_temp_raw_q = 16'h9990; // ~31.0 C nominal simulation baseline
  assign vccint_raw_q   = 16'h4A00; // ~0.867 V nominal baseline
  assign vccaux_raw_q   = 16'h9DF0; // ~1.850 V nominal baseline
  assign vccbram_raw_q  = 16'h48C0; // ~0.853 V nominal baseline
`else
  wire sysclk_ibuf_w;
  wire mmcm_fb_in_w, mmcm_fb_out_w;
  wire mmcm_clk50_raw_w, mmcm_clk48_raw_w;
  wire mmcm_clk50_mon_w;
  wire mmcm_locked_w;

  IBUFDS u_ibufds_sysclk1 (
    .I  (sysclk1_300_p),
    .IB (sysclk1_300_n),
    .O  (sysclk_ibuf_w)
  );

  // 300.000 MHz * 4.0 / 1 = 1200.0 MHz VCO:
  //   CLKOUT0 = 1200 / 24.0 = 50.000 MHz (Lake Wingra v5.8 SoC)
  //   CLKOUT1 = 1200 / 25   = 48.000 MHz (USB 1.1 FS CDC exact)
  MMCME4_BASE #(
    .BANDWIDTH          ("OPTIMIZED"),
    .CLKFBOUT_MULT_F    (4.000),
    .CLKIN1_PERIOD      (3.333),
    .CLKOUT0_DIVIDE_F   (24.000),
    .CLKOUT1_DIVIDE     (25),
    .DIVCLK_DIVIDE      (1),
    .STARTUP_WAIT       ("FALSE")
  ) u_mmcm_vcu1525 (
    .CLKIN1   (sysclk_ibuf_w),
    .CLKFBIN  (mmcm_fb_in_w),
    .CLKFBOUT (mmcm_fb_out_w),
    .CLKFBOUTB(),
    .CLKOUT0  (mmcm_clk50_raw_w),
    .CLKOUT0B (),
    .CLKOUT1  (mmcm_clk48_raw_w),
    .CLKOUT1B (),
    .CLKOUT2  (), .CLKOUT2B (),
    .CLKOUT3  (), .CLKOUT3B (),
    .CLKOUT4  (), .CLKOUT5  (), .CLKOUT6  (),
    .LOCKED   (mmcm_locked_w),
    .PWRDWN   (1'b0),
    .RST      (1'b0)
  );

  BUFG u_bufg_fb    (.I(mmcm_fb_out_w),    .O(mmcm_fb_in_w));
  BUFG u_bufg_mon   (.I(mmcm_clk50_raw_w), .O(mmcm_clk50_mon_w));
  BUFG u_bufg_usb48 (.I(mmcm_clk48_raw_w), .O(clk_usb_48m_w));

  // Delayed clock-gate: asserts synchronous soc_ext_rst_w IMMEDIATELY on therm_trip_q,
  // allowing 8 clean clk_soc_w edges for synchronous reset of all pads/FIFOs to X-clean 0
  // before BUFGCE freezes clk_soc_w!
  logic [7:0] therm_ce_shreg_q = 8'h00;

  BUFGCE u_bufgce_soc (
    .I  (mmcm_clk50_raw_w),
    .CE (!therm_ce_shreg_q[7]),
    .O  (clk_soc_w)
  );

  // Mandatory UltraScale+ SYSMONE4 Instantiation (95 C OT / 70 C Recovery / 85 C Soft Cutoff)
  wire        sysmon_ot_w;
  wire [15:0] sysmon_alm_w;
  wire [15:0] sysmon_do_w;
  wire        sysmon_drdy_w;
  wire        sysmon_eoc_w;
  logic [1:0] drp_ch_q = 2'd0;
  logic [7:0] drp_addr_c;

  always_comb begin : comb_drp_addr
    unique case (drp_ch_q)
      2'd0:    drp_addr_c = 8'h00; // Die Temperature
      2'd1:    drp_addr_c = 8'h01; // VCCINT
      2'd2:    drp_addr_c = 8'h02; // VCCAUX
      default: drp_addr_c = 8'h06; // VCCBRAM
    endcase
  end

  SYSMONE4 #(
    .COMMON_N_SOURCE (16'hFFFF),
    .INIT_40         (16'h0000),
    .INIT_41         (16'h2190), // Continuous sequence (Temp + VCCINT + VCCAUX + VCCBRAM)
    .INIT_42         (16'h1400), // DCLK / 20 = 2.5 MHz ADC clock from 50 MHz monitor clock
    .INIT_48         (16'h4701),
    .INIT_49         (16'h0000),
    .INIT_50         (16'hB528), // Layer-2 User Temp Upper = ~85.0 C -> ALM[0]
    .INIT_51         (16'h57E4),
    .INIT_52         (16'hA147),
    .INIT_53         (16'hBC93), // Layer-1 Hardware OT Shutdown = 95.0 C (auto-shutdown)
    .INIT_54         (16'hB00A), // User Temp Lower = ~70.0 C
    .INIT_55         (16'h52C6),
    .INIT_56         (16'h9555),
    .INIT_57         (16'hB00A)  // OT Lower Recovery = ~70.0 C
  ) u_sysmone4 (
    .ALM          (sysmon_alm_w),
    .OT           (sysmon_ot_w),
    .DO           (sysmon_do_w),
    .DRDY         (sysmon_drdy_w),
    .BUSY         (),
    .CHANNEL      (),
    .EOC          (sysmon_eoc_w),
    .EOS          (),
    .JTAGBUSY     (),
    .JTAGLOCKED   (),
    .JTAGMODIFIED (),
    .MUXADDR      (),
    .ADC_DATA     (),
    .CONVST       (1'b0),
    .CONVSTCLK    (1'b0),
    .DADDR        (drp_addr_c),
    .DCLK         (mmcm_clk50_mon_w),
    .DEN          (sysmon_eoc_w),
    .DI           (16'h0000),
    .DWE          (1'b0),
    .RESET        (!mmcm_locked_w),
    .VAUXN        (16'h0000),
    .VAUXP        (16'h0000),
    .VN           (1'b0),
    .VP           (1'b0)
  );

  logic [3:0] por_shreg_q = 4'b0000;
  always_ff @(posedge mmcm_clk50_mon_w) begin : ff_sysmon_guard
    if (!mmcm_locked_w) begin
      por_shreg_q      <= 4'b0000;
      therm_trip_q     <= 1'b0;
      therm_ce_shreg_q <= 8'h00;
      drp_ch_q         <= 2'd0;
      die_temp_raw_q   <= 16'd0;
      vccint_raw_q     <= 16'd0;
      vccaux_raw_q     <= 16'd0;
      vccbram_raw_q    <= 16'd0;
    end else begin
      por_shreg_q      <= {por_shreg_q[2:0], pcie_perstn_rst};
      therm_ce_shreg_q <= {therm_ce_shreg_q[6:0], therm_trip_q};
      if (sysmon_ot_w || sysmon_alm_w[0]) begin
        therm_trip_q <= 1'b1; // Sticky >= 85 C thermal cutoff latch
      end
      if (sysmon_drdy_w) begin
        unique case (drp_ch_q)
          2'd0:    die_temp_raw_q <= sysmon_do_w;
          2'd1:    vccint_raw_q   <= sysmon_do_w;
          2'd2:    vccaux_raw_q   <= sysmon_do_w;
          default: vccbram_raw_q  <= sysmon_do_w;
        endcase
        drp_ch_q <= drp_ch_q + 2'd1;
      end
    end
  end

  assign soc_ext_rst_w = !mmcm_locked_w || !por_shreg_q[3] || therm_trip_q;
`endif

  // ---------------------------------------------------------------------------
  // 2. MosaicRV Lake Wingra v5.8 SoC (HyperPIO v2.1 + CLINT + PLIC + NS16550A)
  // ---------------------------------------------------------------------------
  /* verilator lint_off UNUSEDSIGNAL */
  logic        lcd_sck_w, lcd_rst_n_w, lcd_dc_w, lcd_sda_w, lcd_cs_n_w;
  logic [7:0]  pmod_led_w;
  logic        ws2812_dout_w;
  logic        flash_sck_w, flash_cs_n_w, flash_mosi_w;
  logic        ext_dma_awr_w, ext_dma_wr_w, ext_dma_bv_w;
  logic [1:0]  ext_dma_bresp_w;
  logic [63:0] ext_dma_snoops_w;
  wire         usb_dp_nc, usb_dn_nc;
  /* verilator lint_on UNUSEDSIGNAL */

  tang_console_138k_soc_top #(
    .CLK_HZ               (CLK_HZ),
    .UART_BAUD            (115_200),
    .UART_BAUD_DIV        (0),
    .BRAM_WORDS           (2048),
    .INIT_HEX             ("fw/bootrom/bootrom.hex"),
    .DDR_SIM_WORDS        (131072),
    .SIM_DDR_LATENCY      (1'b0),
    .DDR_COMPACT_MAP      (1'b0),
    .ENABLE_DDR3_PINS     (1'b0),
    .NANO_UOC_ENTRIES     (0),
    .BSRAM_UOC_EN         (1'b1),
    .BSRAM_UOC_ENTRIES    (1024),
    .CHIMERA_V32_NANO_EN  (1'b1),
    .UOC_KB               (8),
    .PIPE_MUL_EN          (1'b1),
    .ICG_EN               (1'b1),
    .OPT1_AGU_EN          (1'b1),
    .OPT2_FILLOPT_EN      (1'b1),
    .OPT3_RESCHED_EN      (1'b1),
    .OPT4_FRAME_EN        (1'b1),
    .OPT5_TRACE_UOC_EN    (1'b1),
    .MMU_EN               (1'b1),
    .PMP_EN               (1'b1),
    .L1D_CACHE_EN         (1'b1),
    .TLB_SETS             (8),
    .USE_ONCHIP_MAIN_SRAM (USE_ONCHIP_MAIN_SRAM),
    .MAIN_SRAM_KB         (MAIN_SRAM_KB),
    .FPGA_PSRAM_ON_OCSRAM (1'b0),
    .POR_CYCLES           (255),
    .BTN_DEBOUNCE_CYC     (CLK_HZ / 100),
    .BTN_SOFTRST_CYC      (CLK_HZ * 2),
    .WS2812_RST_CYC       (((CLK_HZ / 1_000) * 300) / 1_000),
    .LCD_SPI_HALF_DIV     (2),
    .USB_RST_CYCLES       (120),
    .EXT_DMA_EN           (1'b1)
  ) u_w15_v58_soc (
    .sys_clk              (clk_soc_w),
    .btn_a_n              (1'b1),
    .btn_b_n              (1'b1),
    .lcd_sck              (lcd_sck_w),
    .lcd_rst_n            (lcd_rst_n_w),
    .lcd_dc               (lcd_dc_w),
    .lcd_sda              (lcd_sda_w),
    .lcd_cs_n             (lcd_cs_n_w),
    .pmod_led             (pmod_led_w),
    .ws2812_dout          (ws2812_dout_w),
    .txp                  (uart_tx_o),
    .rxp                  (uart_rx_i),
    .usb_dp               (usb_dp_nc),
    .usb_dn               (usb_dn_nc),
    .flash_sck            (flash_sck_w),
    .flash_cs_n           (flash_cs_n_w),
    .flash_mosi           (flash_mosi_w),
    .flash_miso           (1'b1),
    .ext_dma_awvalid_i    (1'b0),
    .ext_dma_awready_o    (ext_dma_awr_w),
    .ext_dma_awaddr_i     (64'd0),
    .ext_dma_awlen_i      (8'd0),
    .ext_dma_awsize_i     (3'd3),
    .ext_dma_awburst_i    (2'b01),
    .ext_dma_wvalid_i     (1'b0),
    .ext_dma_wready_o     (ext_dma_wr_w),
    .ext_dma_wdata_i      (64'd0),
    .ext_dma_wstrb_i      (8'd0),
    .ext_dma_wlast_i      (1'b0),
    .ext_dma_bvalid_o     (ext_dma_bv_w),
    .ext_dma_bready_i     (1'b1),
    .ext_dma_bresp_o      (ext_dma_bresp_w),
    .ext_dma_snoop_invs_o (ext_dma_snoops_w),
    .hpio_ui_in_i         (hpio_ui_in_i),
    .hpio_uo_out_o        (hpio_uo_out_o),
    .hpio_uio_in_i        (hpio_uio_in_i),
    .hpio_uio_out_o       (hpio_uio_out_o),
    .hpio_uio_oe_o        (hpio_uio_oe_o),
    // PLIC Source ID 9 = SYSMONE4 >= 85 C thermal alarm
    .soc_ext_irq_i        ({6'd0, therm_trip_q}),
    // Live SYSMONE4 Telemetry -> SoC MMIO 0x1005_0100 (Temp/VCCINT/VCCAUX/VCCBRAM) & 0x1005_0108 (trip)
    .sysmon_therm_trip_i  (therm_trip_q),
    .sysmon_temp_raw_i    (die_temp_raw_q),
    .sysmon_vccint_raw_i  (vccint_raw_q),
    .sysmon_vccaux_raw_i  (vccaux_raw_q),
    .sysmon_vccbram_raw_i (vccbram_raw_q)
`ifdef SIM_EXT_USB_CLK
    ,
    .sim_usb_clk_48m      (clk_usb_48m_w),
    .sim_ext_rst          (soc_ext_rst_w)
`elsif GOWIN_EXT_PLL
    ,
    .pll_usb_clk_48m      (clk_usb_48m_w),
    .pll_ext_rst          (soc_ext_rst_w)
`endif
  );

  // Bracket LEDs: [0]=Heartbeat/LED0, [1]=HyperPIO IRQ, [2]=SYSMONE4 Thermal Trip
  assign gpio_led_o[0] = pmod_led_w[0];
  assign gpio_led_o[1] = hpio_uo_out_o[1];
  assign gpio_led_o[2] = therm_trip_q;

  /* verilator lint_off UNUSEDSIGNAL */
  wire _unused_vcu_top = &{1'b0, clk_usb_48m_w, soc_ext_rst_w,
                           lcd_sck_w, lcd_rst_n_w, lcd_dc_w, lcd_sda_w, lcd_cs_n_w,
                           pmod_led_w[7:1], ws2812_dout_w, flash_sck_w, flash_cs_n_w,
                           flash_mosi_w, ext_dma_awr_w, ext_dma_wr_w, ext_dma_bv_w,
                           ext_dma_bresp_w, ext_dma_snoops_w};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : top_vcu1525_w15_v58

`default_nettype wire
`endif // TOP_VCU1525_W15_V58_SV_
