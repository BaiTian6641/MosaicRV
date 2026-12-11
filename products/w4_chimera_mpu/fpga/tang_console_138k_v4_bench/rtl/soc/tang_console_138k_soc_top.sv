// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_console_138k_soc_top.sv -- Clean Structural SoC Top-Level for Sipeed
// Tang Console 138K (`GW5AST-LV138PG484AC1/I0`) Mini Mosaic RV v4 Benchmark
// & Stress Showcase.
//
// 3-Layer Modular Architecture:
//   * `rtl/mcu_core/*` : Modular 6-Stage RV64IMAC + Experimental RVV Integer/SIMD
//                        + Canonical Chimera-Nano Multi-ISA MCU Core (`u_cpu`)
//   * `rtl/mem/*`      : 16 KiB Stage-0 BootROM (8 DPB) + 32 KiB L1 I-Cache
//                        + Hardware SPI Flash XIP + 2 KiB Canonical
//                        `mosaic_tile_l0` (2-cyc hit) + 64 KiB Write-Back L2
//                        (configurable 5-cyc hit lat) + Real 1 GiB DDR3 EMIF
//   * `rtl/soc/*`      : 2-Master Wishbone Interconnect, CLINT, UART+USB CDC,
//                        ST7735S SPI DMA, GPIO/LED, WS2812, W25Q64 SPI Flash.
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
// ============================================================================

`ifndef TANG_CONSOLE_138K_SOC_TOP_SV_
`define TANG_CONSOLE_138K_SOC_TOP_SV_

`default_nettype none

module tang_console_138k_soc_top #(
    parameter int unsigned CLK_HZ            = 25_000_000,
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
    parameter int unsigned BSRAM_UOC_ENTRIES = 512,
    parameter bit          PIPE_MUL_EN       = 1'b1,
    parameter bit          ICG_EN            = 1'b1,
    parameter int unsigned POR_CYCLES        = 255,
    parameter int unsigned BTN_DEBOUNCE_CYC  = 250_000,
    parameter int unsigned BTN_SOFTRST_CYC   = 50_000_000,
    parameter int unsigned WS2812_RST_CYC    = 7500,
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

  localparam logic [3:0] SLV_BRAM    = 4'd1;
  localparam logic [3:0] SLV_DDR3    = 4'd2;
  localparam logic [3:0] SLV_CLINT   = 4'd3;
  localparam logic [3:0] SLV_CONSOLE = 4'd4;
  localparam logic [3:0] SLV_LCD     = 4'd5;
  localparam logic [3:0] SLV_GPIO    = 4'd6;
  localparam logic [3:0] SLV_WS2812  = 4'd7;
  localparam logic [3:0] SLV_FLASH     = 4'd8;
  localparam logic [3:0] SLV_L0        = 4'd9;
  localparam logic [3:0] SLV_FLASH_XIP = 4'd10;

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
  // 2. Modular MCU Core (`mcu_core_top`)
  // =========================================================================
  logic [63:0] mtime_q, mtimecmp_q;
  logic        msip_q, irq_mtip_q, gpio_irq_w;

  logic        cpu_wb_cyc, cpu_wb_stb, cpu_wb_we, cpu_wb_stall, cpu_wb_ack, cpu_wb_err;
  logic [63:0] cpu_wb_adr, cpu_wb_dat_o, cpu_wb_dat_i;
  logic [7:0]  cpu_wb_sel;
  logic        cpu_bram_if_en;
  logic [31:0] cpu_bram_if_adr;
  logic [63:0] cpu_bram_if_dat;

  /* verilator lint_off UNUSEDSIGNAL */
  logic        chim_guest_active_w, chim_native_bypass_w, chim_warm_clk_en_w;
  logic [2:0]  chim_pack_state_w;
  logic [63:0] chim_oob_traps_w, chim_cstack_ops_w, arch_pc_w, mcycle_w, minstret_w;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] ic_pmu_hits_w, ic_pmu_misses_w;

  mcu_core_top #(
      .RESET_PC          (64'h0000_0000_8000_0000),
      .NANO_UOC_ENTRIES  (NANO_UOC_ENTRIES),
      .BSRAM_UOC_EN      (BSRAM_UOC_EN),
      .BSRAM_UOC_ENTRIES (BSRAM_UOC_ENTRIES),
      .PIPE_MUL_EN       (PIPE_MUL_EN),
      .ICG_EN            (ICG_EN)
  ) u_cpu (
      .clk_i                (sys_clk),
      .rst_i                (soc_rst_q),
      .wb_cyc_o             (cpu_wb_cyc),
      .wb_stb_o             (cpu_wb_stb),
      .wb_we_o              (cpu_wb_we),
      .wb_adr_o             (cpu_wb_adr),
      .wb_dat_o             (cpu_wb_dat_o),
      .wb_sel_o             (cpu_wb_sel),
      .wb_stall_i           (cpu_wb_stall),
      .wb_ack_i             (cpu_wb_ack),
      .wb_err_i             (cpu_wb_err),
      .wb_dat_i             (cpu_wb_dat_i),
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
      .minstret_o           (minstret_w)
  );

  // =========================================================================
  // 3. Wishbone B4 2-Master Interconnect (`tang_wb_interconnect`)
  // =========================================================================
  logic        dma_wb_cyc, dma_wb_stb, dma_wb_we, dma_wb_stall, dma_wb_ack, dma_wb_err;
  logic [63:0] dma_wb_adr, dma_wb_dat_o, dma_wb_dat_i;
  logic [7:0]  dma_wb_sel;

  logic        req_active_c, bus_we_c, bus_is_dma_c, bus_stall_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] bus_adr_c, bus_dat_m2s_c;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [7:0]  bus_sel_c;
  logic [3:0]  slv_sel_c;

  /* verilator lint_off UNUSEDSIGNAL */
  logic        bram_stall, con_stall, lcd_stall, gpio_stall, ws_stall, fl_stall;
  /* verilator lint_on UNUSEDSIGNAL */
  logic        bram_ack, bram_err;  logic [63:0] bram_dat;
  logic        ddr_stall, ddr_ack, ddr_err; logic [63:0] ddr_dat;
  logic        clint_ack;           logic [63:0] clint_dat;
  logic        con_ack, con_err;    logic [63:0] con_dat;
  logic        lcd_ack, lcd_err;    logic [63:0] lcd_dat;
  logic        gpio_ack, gpio_err;  logic [63:0] gpio_dat;
  logic        ws_ack, ws_err;      logic [63:0] ws_dat;
  logic        fl_ack, fl_err;      logic [63:0] fl_dat;
  logic        l0_mmio_ack;         logic [63:0] l0_mmio_dat;
  logic        xip_ack, xip_err;    logic [63:0] xip_dat;

  tang_wb_interconnect u_wb_ic (
      .clk_i            (sys_clk),
      .rst_i            (soc_rst_q),
      .cpu_wb_cyc_i     (cpu_wb_cyc),
      .cpu_wb_stb_i     (cpu_wb_stb),
      .cpu_wb_we_i      (cpu_wb_we),
      .cpu_wb_adr_i     (cpu_wb_adr),
      .cpu_wb_dat_i     (cpu_wb_dat_o),
      .cpu_wb_sel_i     (cpu_wb_sel),
      .cpu_wb_stall_o   (cpu_wb_stall),
      .cpu_wb_ack_o     (cpu_wb_ack),
      .cpu_wb_err_o     (cpu_wb_err),
      .cpu_wb_dat_o     (cpu_wb_dat_i),
      .dma_wb_cyc_i     (dma_wb_cyc),
      .dma_wb_stb_i     (dma_wb_stb),
      .dma_wb_we_i      (dma_wb_we),
      .dma_wb_adr_i     (dma_wb_adr),
      .dma_wb_dat_i     (dma_wb_dat_o),
      .dma_wb_sel_i     (dma_wb_sel),
      .dma_wb_stall_o   (dma_wb_stall),
      .dma_wb_ack_o     (dma_wb_ack),
      .dma_wb_err_o     (dma_wb_err),
      .dma_wb_dat_o     (dma_wb_dat_i),
      .bus_req_active_o (req_active_c),
      .bus_we_o         (bus_we_c),
      .bus_adr_o        (bus_adr_c),
      .bus_dat_o        (bus_dat_m2s_c),
      .bus_sel_o        (bus_sel_c),
      .bus_is_dma_o     (bus_is_dma_c),
      .slv_sel_o        (slv_sel_c),
      .bus_stall_o      (bus_stall_c),
      .ddr_stall_i      (ddr_stall),
      .bram_ack_i       (bram_ack),    .bram_err_i (bram_err), .bram_dat_i    (bram_dat),
      .ddr_ack_i        (ddr_ack),     .ddr_err_i  (ddr_err),  .ddr_dat_i     (ddr_dat),
      .clint_ack_i      (clint_ack),                           .clint_dat_i   (clint_dat),
      .con_ack_i        (con_ack),     .con_err_i  (con_err),  .con_dat_i     (con_dat),
      .lcd_ack_i        (lcd_ack),     .lcd_err_i  (lcd_err),  .lcd_dat_i     (lcd_dat),
      .gpio_ack_i       (gpio_ack),    .gpio_err_i (gpio_err), .gpio_dat_i    (gpio_dat),
      .ws_ack_i         (ws_ack),      .ws_err_i   (ws_err),   .ws_dat_i      (ws_dat),
      .fl_ack_i         (fl_ack),      .fl_err_i   (fl_err),   .fl_dat_i      (fl_dat),
      .l0_mmio_ack_i    (l0_mmio_ack),                         .l0_mmio_dat_i (l0_mmio_dat),
      .xip_ack_i        (xip_ack),     .xip_err_i  (xip_err),  .xip_dat_i     (xip_dat)
  );

  // =========================================================================
  // 4. CLINT (`0x0200_0000`) & L0/L2/DDR3 Control + 64b PMU MMIO (`0x1005_0000`)
  // =========================================================================
  logic        l0_en_q, l0_flash_inv_q, l0_clear_ctrs_q;
  logic [5:0]  ddr_lat_cyc_q;
  logic [3:0]  l0_domain_id_q;
  logic [63:0] l0_pmu_hits_w, l0_pmu_misses_w, l0_pmu_flash_invs_w, l0_pmu_scrubs_w;
  logic        l0_scrub_busy_w;

  logic        l2_en_q, l2_flush_wb_q, l2_clear_ctrs_q;
  logic [3:0]  l2_lat_cyc_q;
  logic        l2_busy_w, ddr_is_real_emif_w, ddr_calib_done_w;
  logic [63:0] l2_pmu_hits_w, l2_pmu_misses_w, l2_pmu_wb_w;
  logic [63:0] l2_pmu_word_txns_w, l2_pmu_ddr_rd_w, l2_pmu_ddr_wr_w;

  always_ff @(posedge sys_clk) begin : ff_clint_and_l0_mmio
    if (soc_rst_q) begin
      mtime_q         <= 64'd0;
      mtimecmp_q      <= 64'hFFFF_FFFF_FFFF_FFFF;
      msip_q          <= 1'b0;
      irq_mtip_q      <= 1'b0;
      clint_ack       <= 1'b0;
      clint_dat       <= 64'd0;
      l0_mmio_ack     <= 1'b0;
      l0_mmio_dat     <= 64'd0;
      l0_en_q         <= 1'b1;
      l0_flash_inv_q  <= 1'b0;
      l0_clear_ctrs_q <= 1'b0;
      ddr_lat_cyc_q   <= 6'd16;
      l0_domain_id_q  <= 4'd0;
      l2_en_q         <= 1'b1;
      l2_flush_wb_q   <= 1'b0;
      l2_clear_ctrs_q <= 1'b0;
      l2_lat_cyc_q    <= 4'd5;
    end else begin
      mtime_q         <= mtime_q + 64'd1;
      irq_mtip_q      <= (mtime_q >= mtimecmp_q);
      clint_ack       <= 1'b0;
      l0_mmio_ack     <= 1'b0;
      l0_flash_inv_q  <= 1'b0;
      l0_clear_ctrs_q <= 1'b0;
      l2_flush_wb_q   <= 1'b0;
      l2_clear_ctrs_q <= 1'b0;

      if (req_active_c && !bus_stall_c) begin
        if (slv_sel_c == SLV_CLINT) begin
          clint_ack <= 1'b1;
          if (bus_we_c) begin
            clint_dat <= 64'd0;
            if (bus_adr_c[15:3] == 13'h0000) begin
              if (bus_sel_c[0]) msip_q <= bus_dat_m2s_c[0];
            end else if (bus_adr_c[15:3] == 13'h0800) begin
              for (int b = 0; b < 8; b = b + 1)
                if (bus_sel_c[b]) mtimecmp_q[b*8 +: 8] <= bus_dat_m2s_c[b*8 +: 8];
            end else if (bus_adr_c[15:3] == 13'h17FF) begin
              for (int b = 0; b < 8; b = b + 1)
                if (bus_sel_c[b]) mtime_q[b*8 +: 8] <= bus_dat_m2s_c[b*8 +: 8];
            end
          end else begin
            if (bus_adr_c[15:3] == 13'h0000)      clint_dat <= {63'd0, msip_q};
            else if (bus_adr_c[15:3] == 13'h0800) clint_dat <= mtimecmp_q;
            else if (bus_adr_c[15:3] == 13'h17FF) clint_dat <= mtime_q;
            else                                  clint_dat <= 64'd0;
          end
        end else if (slv_sel_c == SLV_L0) begin
          l0_mmio_ack <= 1'b1;
          if (bus_we_c) begin
            l0_mmio_dat <= 64'd0;
            if (bus_adr_c[7:0] == 8'h00) begin
              l0_en_q         <= bus_dat_m2s_c[0];
              l0_flash_inv_q  <= bus_dat_m2s_c[1];
              ddr_lat_cyc_q   <= bus_dat_m2s_c[13:8];
              l0_domain_id_q  <= bus_dat_m2s_c[19:16];
              l0_clear_ctrs_q <= bus_dat_m2s_c[24];
            end else if (bus_adr_c[7:0] == 8'h40) begin
              l2_en_q         <= bus_dat_m2s_c[0];
              l2_flush_wb_q   <= bus_dat_m2s_c[1];
              l2_lat_cyc_q    <= bus_dat_m2s_c[11:8];
              l2_clear_ctrs_q <= bus_dat_m2s_c[24];
            end
          end else begin
            unique case (bus_adr_c[7:0])
              8'h00:   l0_mmio_dat <= {32'd0, l0_scrub_busy_w, 11'd0,
                                       l0_domain_id_q, 2'd0, ddr_lat_cyc_q, 7'd0, l0_en_q};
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
              default: l0_mmio_dat <= 64'd0;
            endcase
          end
        end
      end
    end
  end

  // =========================================================================
  // 5. True 3-Tier Physical Memory Hierarchy (`rtl/mem/*`)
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
      .wb_cyc_i     (req_active_c && (slv_sel_c == SLV_BRAM)),
      .wb_stb_i     (req_active_c && (slv_sel_c == SLV_BRAM)),
      .wb_we_i      (bus_we_c),
      .wb_adr_i     (bus_adr_c[31:0]),
      .wb_dat_i     (bus_dat_m2s_c),
      .wb_sel_i     (bus_sel_c),
      .wb_stall_o   (bram_stall),
      .wb_ack_o     (bram_ack),
      .wb_err_o     (bram_err),
      .wb_dat_o     (bram_dat)
  );

  logic         l0_ddr_cyc, l0_ddr_stb, l0_ddr_we, l0_ddr_is_dma;
  logic [29:0]  l0_ddr_adr;
  logic [63:0]  l0_ddr_dat_o, l0_ddr_dat_i;
  logic [7:0]   l0_ddr_sel;
  logic         l0_ddr_stall, l0_ddr_ack, l0_ddr_err;

  logic         l2_mem_req_v, l2_mem_req_r, l2_mem_req_we, l2_mem_req_dma;
  logic [24:0]  l2_mem_req_adr32;
  logic [255:0] l2_mem_req_wdata, l2_mem_rsp_rdata;
  logic [31:0]  l2_mem_req_wstrb;
  logic         l2_mem_rsp_v;

  tang_tile_l0_wb_bridge #(
      .SETS           (16),         // 2 KiB Unmodified Canonical mosaic_tile_l0 (2-cyc warm hit!)
      .WAYS           (2),
      .NUM_BANKS      (2),
      .LINES_PER_PAGE (16)
  ) u_tile_l0 (
      .clk_i          (sys_clk),
      .rst_i          (soc_rst_q),
      .l0_en_i        (l0_en_q),
      .l0_flash_inv_i (l0_flash_inv_q),
      .domain_id_i    (l0_domain_id_q),
      .clear_ctrs_i   (l0_clear_ctrs_q),
      .is_dma_i       (bus_is_dma_c),
      .wb_cyc_i       (req_active_c && (slv_sel_c == SLV_DDR3)),
      .wb_stb_i       (req_active_c && (slv_sel_c == SLV_DDR3)),
      .wb_we_i        (bus_we_c),
      .wb_adr_i       (bus_adr_c[29:0]),
      .wb_dat_i       (bus_dat_m2s_c),
      .wb_sel_i       (bus_sel_c),
      .wb_stall_o     (ddr_stall),
      .wb_ack_o       (ddr_ack),
      .wb_err_o       (ddr_err),
      .wb_dat_o       (ddr_dat),
      .ddr_cyc_o      (l0_ddr_cyc),
      .ddr_stb_o      (l0_ddr_stb),
      .ddr_we_o       (l0_ddr_we),
      .ddr_adr_o      (l0_ddr_adr),
      .ddr_dat_o      (l0_ddr_dat_o),
      .ddr_sel_o      (l0_ddr_sel),
      .ddr_is_dma_o   (l0_ddr_is_dma),
      .ddr_stall_i    (l0_ddr_stall),
      .ddr_ack_i      (l0_ddr_ack),
      .ddr_err_i      (l0_ddr_err),
      .ddr_dat_i      (l0_ddr_dat_i),
      .pmu_hits_o     (l0_pmu_hits_w),
      .pmu_misses_o   (l0_pmu_misses_w),
      .pmu_invs_o     (l0_pmu_flash_invs_w),
      .pmu_scrubs_o   (l0_pmu_scrubs_w),
      .scrub_busy_o   (l0_scrub_busy_w)
  );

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
      .wb_cyc_i            (l0_ddr_cyc),
      .wb_stb_i            (l0_ddr_stb),
      .wb_we_i             (l0_ddr_we),
      .wb_adr_i            (l0_ddr_adr),
      .wb_dat_i            (l0_ddr_dat_o),
      .wb_sel_i            (l0_ddr_sel),
      .is_dma_i            (l0_ddr_is_dma),
      .wb_stall_o          (l0_ddr_stall),
      .wb_ack_o            (l0_ddr_ack),
      .wb_err_o            (l0_ddr_err),
      .wb_dat_o            (l0_ddr_dat_i),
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

  // =========================================================================
  // 6. Board Peripherals (`rtl/soc/*`)
  // =========================================================================
  logic       usb_dp_o_w, usb_dn_o_w, usb_oe_w;
  logic       usb_tx_v_w, usb_tx_r_w, usb_rx_v_w, usb_rx_r_w, usb_cfgd_w;
  logic [7:0] usb_tx_d_w, usb_rx_d_w, usb_enum_w, usb_sof_w, usb_cerr_w;
  logic [6:0] usb_addr_w;

  assign usb_dp = usb_oe_w ? usb_dp_o_w : 1'bz;
  assign usb_dn = usb_oe_w ? usb_dn_o_w : 1'bz;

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

  tang_uart_console #(
      .CLK_HZ            (CLK_HZ),
      .BAUD_RATE         (UART_BAUD),
      .BAUD_DIV_OVERRIDE (UART_BAUD_DIV)
  ) u_console (
      .clk_i             (sys_clk),
      .rst_i             (soc_rst_q),
      .wb_cyc_i          (req_active_c && (slv_sel_c == SLV_CONSOLE)),
      .wb_stb_i          (req_active_c && (slv_sel_c == SLV_CONSOLE)),
      .wb_we_i           (bus_we_c),
      .wb_adr_i          (bus_adr_c[7:0]),
      .wb_dat_i          (bus_dat_m2s_c),
      .wb_sel_i          (bus_sel_c),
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
      .wb_cyc_i       (req_active_c && (slv_sel_c == SLV_LCD)),
      .wb_stb_i       (req_active_c && (slv_sel_c == SLV_LCD)),
      .wb_we_i        (bus_we_c),
      .wb_adr_i       (bus_adr_c[7:0]),
      .wb_dat_i       (bus_dat_m2s_c),
      .wb_sel_i       (bus_sel_c),
      .wb_stall_o     (lcd_stall),
      .wb_ack_o       (lcd_ack),
      .wb_err_o       (lcd_err),
      .wb_dat_o       (lcd_dat),
      .dma_wb_cyc_o   (dma_wb_cyc),
      .dma_wb_stb_o   (dma_wb_stb),
      .dma_wb_we_o    (dma_wb_we),
      .dma_wb_adr_o   (dma_wb_adr),
      .dma_wb_dat_o   (dma_wb_dat_o),
      .dma_wb_sel_o   (dma_wb_sel),
      .dma_wb_stall_i (dma_wb_stall),
      .dma_wb_ack_i   (dma_wb_ack),
      .dma_wb_err_i   (dma_wb_err),
      .dma_wb_dat_i   (dma_wb_dat_i),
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
      .wb_cyc_i       (req_active_c && (slv_sel_c == SLV_GPIO)),
      .wb_stb_i       (req_active_c && (slv_sel_c == SLV_GPIO)),
      .wb_we_i        (bus_we_c),
      .wb_adr_i       (bus_adr_c[7:0]),
      .wb_dat_i       (bus_dat_m2s_c),
      .wb_sel_i       (bus_sel_c),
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
      .T0H_CYCLES   (((CLK_HZ / 1_000_000) * 35) / 100),
      .T1H_CYCLES   (((CLK_HZ / 1_000_000) * 80) / 100),
      .BIT_CYCLES   (((CLK_HZ / 1_000_000) * 120) / 100),
      .RESET_CYCLES (WS2812_RST_CYC)
  ) u_ws2812 (
      .clk_i         (sys_clk),
      .rst_i         (soc_rst_q),
      .wb_cyc_i      (req_active_c && (slv_sel_c == SLV_WS2812)),
      .wb_stb_i      (req_active_c && (slv_sel_c == SLV_WS2812)),
      .wb_we_i       (bus_we_c),
      .wb_adr_i      (bus_adr_c[7:0]),
      .wb_dat_i      (bus_dat_m2s_c),
      .wb_sel_i      (bus_sel_c),
      .wb_stall_o    (ws_stall),
      .wb_ack_o      (ws_ack),
      .wb_err_o      (ws_err),
      .wb_dat_o      (ws_dat),
      .ws2812_dout_o (ws2812_dout)
  );

  tang_spi_flash #(.DEFAULT_HALF_DIV(2), .XIP_HALF_DIV(1)) u_spi_flash (
      .clk_i        (sys_clk),
      .rst_i        (soc_rst_q),
      .wb_cyc_i     (req_active_c && (slv_sel_c == SLV_FLASH)),
      .wb_stb_i     (req_active_c && (slv_sel_c == SLV_FLASH)),
      .wb_we_i      (bus_we_c),
      .wb_adr_i     (bus_adr_c[7:0]),
      .wb_dat_i     (bus_dat_m2s_c),
      .wb_sel_i     (bus_sel_c),
      .wb_stall_o   (fl_stall),
      .wb_ack_o     (fl_ack),
      .wb_err_o     (fl_err),
      .wb_dat_o     (fl_dat),
      .xip_wb_cyc_i (req_active_c && (slv_sel_c == SLV_FLASH_XIP)),
      .xip_wb_stb_i (req_active_c && (slv_sel_c == SLV_FLASH_XIP)),
      .xip_wb_we_i  (bus_we_c),
      .xip_wb_adr_i (bus_adr_c[22:0]),
      .xip_wb_ack_o (xip_ack),
      .xip_wb_err_o (xip_err),
      .xip_wb_dat_o (xip_dat),
      .flash_sck_o  (flash_sck),
      .flash_cs_no  (flash_cs_n),
      .flash_mosi_o (flash_mosi),
      .flash_miso_i (flash_miso)
  );

endmodule : tang_console_138k_soc_top

`default_nettype wire
`endif // TANG_CONSOLE_138K_SOC_TOP_SV_
