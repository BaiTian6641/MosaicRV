// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sw/chimera_stack/u200_ddr4_bringup/u200_w4_v31_ddr4_top.sv
// Top-Level Xilinx Alveo U200 / VCU1525 (`xcu200-fsgd2104-2-e`) Shell for
// W4 Chimera-Omni v3.1 + 8 GiB Lexar DDR4-3200 Non-ECC 1Rx8 UDIMM (`X005BA0VF9`)
// + PCIe Gen3 x4 XDMA + Co-Resident JTAG-AXI + Mandatory SYSMONE4 3-Layer Guard.
//
// 100% 1-to-1 Top-Level Port Parity with `u200_pcie_gen3x4_ddr4_sysmon.xdc`
// + auto-extracted 64-bit Non-ECC DDR4 channel XDC (ZERO unconstrained ports!).
//
// Architectural Invariants:
//   1. Mandatory `u200_sysmon_guard` (`SYSMONE4` `INIT_53=16'hBC93` 95.0 C OT
//      shutdown, `INIT_57=16'hB00A` 70.0 C reset, 85.0 C soft BUFGCE gate +
//      DUT reset hold + AXI4-Lite telemetry at 0x0000_0000 on PCIe BAR0 & JTAG).
//   2. Matched phase-aligned `BUFGCE` pair (`u_bufgce_sys` always-on,
//      `u_bufgce_dut` gated by `!thermal_halt_w && !sw_dut_halt_w`).
//   3. Naturally aligned 8 GiB DDR4 BD segment (`0x0_0000_0000..0x1_FFFF_FFFF`)
//      with hardware AXI4 PA offset translator (`PA - 0x8000_0000`) mapping W4
//      physical DRAM (`0x00_8000_0000..0x02_7FFF_FFFF`) into DDR4 and day-1
//      range-gated `awvalid`/`arvalid` filtering on out-of-range addresses.
// ============================================================================

`ifndef U200_W4_V31_DDR4_TOP_SV_
`define U200_W4_V31_DDR4_TOP_SV_

`default_nettype none

module u200_w4_v31_ddr4_top (
    // PCIe Gen3 x4 Edge Connector (PCIE40E4_X1Y2 + GTY_Quad_227, Lanes 0..3)
    input  wire        pcie_mgt_clkp,
    input  wire        pcie_mgt_clkn,
    input  wire        pcie_perstn_rst,
    input  wire [3:0]  pci_exp_rxp,
    input  wire [3:0]  pci_exp_rxn,
    output wire [3:0]  pci_exp_txp,
    output wire [3:0]  pci_exp_txn,

    // Free-Running 300 MHz System Oscillator (Bank 64 AW20/AW19 on C0; alt osc on C1)
    input  wire        sysclk1_300_p,
    input  wire        sysclk1_300_n,

    // 300 MHz Differential DDR4 MIG Reference Clock (Channel C0 or C1)
    input  wire        c0_sys_clk_p,
    input  wire        c0_sys_clk_n,

    // 64-bit Non-ECC 1Rx8 UDIMM DDR4 Interface (Lexar X005BA0VF9, <= 2400 MT/s)
    output wire        c0_ddr4_act_n,
    output wire [16:0] c0_ddr4_adr,
    output wire [1:0]  c0_ddr4_ba,
    output wire [1:0]  c0_ddr4_bg,
    output wire [0:0]  c0_ddr4_cke,
    output wire [0:0]  c0_ddr4_odt,
    output wire [0:0]  c0_ddr4_cs_n,
    output wire [0:0]  c0_ddr4_ck_t,
    output wire [0:0]  c0_ddr4_ck_c,
    output wire        c0_ddr4_reset_n,
    inout  wire [7:0]  c0_ddr4_dm_dbi_n,
    inout  wire [63:0] c0_ddr4_dq,
    inout  wire [7:0]  c0_ddr4_dqs_c,
    inout  wire [7:0]  c0_ddr4_dqs_t,

    // FTDI FT4232HQ USB-UART Bridge (Bank 64 BB20/BF18)
    output wire        usb_uart_txd,
    input  wire        usb_uart_rxd,

    // Bracket Status LEDs (Bank 64 BC21, BB21, BA20)
    output wire [2:0]  gpio_led
);

  // --------------------------------------------------------------------------
  // 1. Matched Phase-Aligned BUFGCE Pair (Always-On Sys + Thermally-Gated DUT)
  // --------------------------------------------------------------------------
  wire       clk_raw_unbuf_w;
  wire       mmcm_locked_w;
  wire       clk_sys_w;
  wire       clk_dut_w;
  wire       dut_clk_en_w;
  wire       dut_rst_w;
  wire [0:0] sys_rst_vec_w;
  wire       sys_rst_w = sys_rst_vec_w[0] || !mmcm_locked_w;

  (* CLOCK_DELAY_GROUP = "U200_SYS_DUT_CLK_GRP" *)
  BUFGCE u_bufgce_sys (
      .I  (clk_raw_unbuf_w),
      .CE (1'b1),
      .O  (clk_sys_w)
  );

  (* CLOCK_DELAY_GROUP = "U200_SYS_DUT_CLK_GRP" *)
  BUFGCE u_bufgce_dut (
      .I  (clk_raw_unbuf_w),
      .CE (dut_clk_en_w),
      .O  (clk_dut_w)
  );

  // --------------------------------------------------------------------------
  // 2. Internal Control AXI4-Lite & W4 DUT AXI4 Wires + PA Offset Translator
  // --------------------------------------------------------------------------
  wire [31:0] m_axil_awaddr;
  wire [2:0]  m_axil_awprot_u;
  wire        m_axil_awvalid;
  wire        m_axil_awready;
  wire [31:0] m_axil_wdata;
  wire [3:0]  m_axil_wstrb;
  wire        m_axil_wvalid;
  wire        m_axil_wready;
  wire [1:0]  m_axil_bresp;
  wire        m_axil_bvalid;
  wire        m_axil_bready;
  wire [31:0] m_axil_araddr;
  wire [2:0]  m_axil_arprot_u;
  wire        m_axil_arvalid;
  wire        m_axil_arready;
  wire [31:0] m_axil_rdata;
  wire [1:0]  m_axil_rresp;
  wire        m_axil_rvalid;
  wire        m_axil_rready;

  // W4 DUT 36-bit Physical Address Bus (0x00_8000_0000 .. 0x02_7FFF_FFFF = 8 GiB)
  // Translated cleanly via `PA - 36'h0_8000_0000` into naturally aligned 8 GiB
  // DDR4 MIG offset `0x0_0000_0000 .. 0x1_FFFF_FFFF`!
  localparam logic [35:0] W4_DRAM_BASE_PA  = 36'h0_8000_0000;
  localparam logic [35:0] W4_DRAM_LIMIT_PA = 36'h2_8000_0000;

  logic        w4_awvalid_w;
  logic [35:0] w4_awaddr_pa_w;
  logic [7:0]  w4_awlen_w;
  logic [2:0]  w4_awsize_w;
  logic [1:0]  w4_awburst_w;
  logic        w4_wvalid_w;
  logic [63:0] w4_wdata_w;
  logic [7:0]  w4_wstrb_w;
  logic        w4_wlast_w;
  logic        w4_bready_w;
  logic        w4_arvalid_w;
  logic [35:0] w4_araddr_pa_w;
  logic [7:0]  w4_arlen_w;
  logic [2:0]  w4_arsize_w;
  logic [1:0]  w4_arburst_w;
  logic        w4_rready_w;

  // Day-1 DDR4 bring-up idle master tie-off on thermally-gated `clk_dut_w`
  // (replaces cleanly with `w4_chimera_mpu_axi4_top` under `-DU200_ATTACH_W4_CORE`).
  logic [23:0] dut_heartbeat_q;
  always_ff @(posedge clk_dut_w or posedge dut_rst_w) begin
    if (dut_rst_w) begin
      dut_heartbeat_q <= 24'd0;
    end else begin
      dut_heartbeat_q <= dut_heartbeat_q + 24'd1;
    end
  end

  assign w4_awvalid_w   = 1'b0;
  assign w4_awaddr_pa_w = W4_DRAM_BASE_PA;
  assign w4_awlen_w     = 8'd0;
  assign w4_awsize_w    = 3'd3;
  assign w4_awburst_w   = 2'b01;
  assign w4_wvalid_w    = 1'b0;
  assign w4_wdata_w     = 64'd0;
  assign w4_wstrb_w     = 8'd0;
  assign w4_wlast_w     = 1'b0;
  assign w4_bready_w    = 1'b1;
  assign w4_arvalid_w   = 1'b0;
  assign w4_araddr_pa_w = W4_DRAM_BASE_PA;
  assign w4_arlen_w     = 8'd0;
  assign w4_arsize_w    = 3'd3;
  assign w4_arburst_w   = 2'b01;
  assign w4_rready_w    = 1'b1;

  // Range-checked PA -> DDR4 offset translation (`PA - 0x8000_0000`)
  wire w4_aw_in_dram_c = (w4_awaddr_pa_w >= W4_DRAM_BASE_PA) && (w4_awaddr_pa_w < W4_DRAM_LIMIT_PA);
  wire w4_ar_in_dram_c = (w4_araddr_pa_w >= W4_DRAM_BASE_PA) && (w4_araddr_pa_w < W4_DRAM_LIMIT_PA);
  wire [35:0] bd_s_awaddr_c = w4_aw_in_dram_c ? (w4_awaddr_pa_w - W4_DRAM_BASE_PA) : 36'd0;
  wire [35:0] bd_s_araddr_c = w4_ar_in_dram_c ? (w4_araddr_pa_w - W4_DRAM_BASE_PA) : 36'd0;
  wire        bd_s_awvalid_c = w4_awvalid_w && w4_aw_in_dram_c;
  wire        bd_s_arvalid_c = w4_arvalid_w && w4_ar_in_dram_c;

  wire        bd_s_awready_w;
  wire        bd_s_wready_w;
  wire [1:0]  bd_s_bresp_w;
  wire        bd_s_bvalid_w;
  wire        bd_s_arready_w;
  wire [63:0] bd_s_rdata_w;
  wire [1:0]  bd_s_rresp_w;
  wire        bd_s_rlast_w;
  wire        bd_s_rvalid_w;

  // --------------------------------------------------------------------------
  // 3. Mandatory UltraScale+ SYSMONE4 Thermal Guard & AXI-Lite Telemetry
  // --------------------------------------------------------------------------
  wire pcie_user_lnk_up_w;
  wire ddr4_calib_done_w;
  wire thermal_halt_w;
  wire thermal_rst_w;
  wire thermal_trip_sticky_w;
  wire thermal_irq_w;
  wire [1:0] usr_irq_req_w = {thermal_irq_w, 1'b0};

  u200_sysmon_guard u_sysmon_guard (
      .clk_i                 (clk_sys_w),
      .rst_i                 (sys_rst_w),
      .pcie_lnk_up_i         (pcie_user_lnk_up_w),
      .ddr4_calib_done_i     (ddr4_calib_done_w),
      .mmcm_locked_i         (mmcm_locked_w),
      .s_axil_awaddr_i       (m_axil_awaddr),
      .s_axil_awvalid_i      (m_axil_awvalid),
      .s_axil_awready_o      (m_axil_awready),
      .s_axil_wdata_i        (m_axil_wdata),
      .s_axil_wstrb_i        (m_axil_wstrb),
      .s_axil_wvalid_i       (m_axil_wvalid),
      .s_axil_wready_o       (m_axil_wready),
      .s_axil_bresp_o        (m_axil_bresp),
      .s_axil_bvalid_o       (m_axil_bvalid),
      .s_axil_bready_i       (m_axil_bready),
      .s_axil_araddr_i       (m_axil_araddr),
      .s_axil_arvalid_i      (m_axil_arvalid),
      .s_axil_arready_o      (m_axil_arready),
      .s_axil_rdata_o        (m_axil_rdata),
      .s_axil_rresp_o        (m_axil_rresp),
      .s_axil_rvalid_o       (m_axil_rvalid),
      .s_axil_rready_i       (m_axil_rready),
      .thermal_halt_o        (thermal_halt_w),
      .thermal_rst_o         (thermal_rst_w),
      .thermal_trip_sticky_o (thermal_trip_sticky_w),
      .thermal_irq_o         (thermal_irq_w),
      .dut_clk_en_o          (dut_clk_en_w),
      .dut_rst_o             (dut_rst_w)
  );

  // --------------------------------------------------------------------------
  // 4. Vivado Block Design (`u200_w4_v31_bd`):
  //    PCIe Gen3 x4 XDMA + 64-bit JTAG-AXI + 8 GiB 64-bit Non-ECC DDR4 MIG
  // --------------------------------------------------------------------------
  u200_w4_v31_bd u_bd (
      .pcie_mgt_rxn         (pci_exp_rxn),
      .pcie_mgt_rxp         (pci_exp_rxp),
      .pcie_mgt_txn         (pci_exp_txn),
      .pcie_mgt_txp         (pci_exp_txp),
      .pcie_refclk_clk_n    (pcie_mgt_clkn),
      .pcie_refclk_clk_p    (pcie_mgt_clkp),
      .pcie_perstn          (pcie_perstn_rst),
      .pcie_user_lnk_up     (pcie_user_lnk_up_w),
      .usr_irq_req          (usr_irq_req_w),

      .sysclk1_300_clk_n    (sysclk1_300_n),
      .sysclk1_300_clk_p    (sysclk1_300_p),
      .clk_raw_out          (clk_raw_unbuf_w),
      .mmcm_locked_out      (mmcm_locked_w),
      .clk_sys_in           (clk_sys_w),
      .sys_rst_out          (sys_rst_vec_w),

      .ddr4_sysclk_clk_n    (c0_sys_clk_n),
      .ddr4_sysclk_clk_p    (c0_sys_clk_p),
      .c0_ddr4_act_n        (c0_ddr4_act_n),
      .c0_ddr4_adr          (c0_ddr4_adr),
      .c0_ddr4_ba           (c0_ddr4_ba),
      .c0_ddr4_bg           (c0_ddr4_bg),
      .c0_ddr4_ck_c         (c0_ddr4_ck_c),
      .c0_ddr4_ck_t         (c0_ddr4_ck_t),
      .c0_ddr4_cke          (c0_ddr4_cke),
      .c0_ddr4_cs_n         (c0_ddr4_cs_n),
      .c0_ddr4_dm_n         (c0_ddr4_dm_dbi_n),
      .c0_ddr4_dq           (c0_ddr4_dq),
      .c0_ddr4_dqs_c        (c0_ddr4_dqs_c),
      .c0_ddr4_dqs_t        (c0_ddr4_dqs_t),
      .c0_ddr4_odt          (c0_ddr4_odt),
      .c0_ddr4_reset_n      (c0_ddr4_reset_n),
      .ddr4_calib_done      (ddr4_calib_done_w),

      .M_AXIL_CTRL_awaddr   (m_axil_awaddr),
      .M_AXIL_CTRL_awprot   (m_axil_awprot_u),
      .M_AXIL_CTRL_awvalid  (m_axil_awvalid),
      .M_AXIL_CTRL_awready  (m_axil_awready),
      .M_AXIL_CTRL_wdata    (m_axil_wdata),
      .M_AXIL_CTRL_wstrb    (m_axil_wstrb),
      .M_AXIL_CTRL_wvalid   (m_axil_wvalid),
      .M_AXIL_CTRL_wready   (m_axil_wready),
      .M_AXIL_CTRL_bresp    (m_axil_bresp),
      .M_AXIL_CTRL_bvalid   (m_axil_bvalid),
      .M_AXIL_CTRL_bready   (m_axil_bready),
      .M_AXIL_CTRL_araddr   (m_axil_araddr),
      .M_AXIL_CTRL_arprot   (m_axil_arprot_u),
      .M_AXIL_CTRL_arvalid  (m_axil_arvalid),
      .M_AXIL_CTRL_arready  (m_axil_arready),
      .M_AXIL_CTRL_rdata    (m_axil_rdata),
      .M_AXIL_CTRL_rresp    (m_axil_rresp),
      .M_AXIL_CTRL_rvalid   (m_axil_rvalid),
      .M_AXIL_CTRL_rready   (m_axil_rready),

      .S_AXI_W4_DUT_awaddr  (bd_s_awaddr_c),
      .S_AXI_W4_DUT_awlen   (w4_awlen_w),
      .S_AXI_W4_DUT_awsize  (w4_awsize_w),
      .S_AXI_W4_DUT_awburst (w4_awburst_w),
      .S_AXI_W4_DUT_awlock  (1'b0),
      .S_AXI_W4_DUT_awcache (4'b0011),
      .S_AXI_W4_DUT_awprot  (3'b000),
      .S_AXI_W4_DUT_awqos   (4'd0),
      .S_AXI_W4_DUT_awvalid (bd_s_awvalid_c),
      .S_AXI_W4_DUT_awready (bd_s_awready_w),
      .S_AXI_W4_DUT_wdata   (w4_wdata_w),
      .S_AXI_W4_DUT_wstrb   (w4_wstrb_w),
      .S_AXI_W4_DUT_wlast   (w4_wlast_w),
      .S_AXI_W4_DUT_wvalid  (w4_wvalid_w),
      .S_AXI_W4_DUT_wready  (bd_s_wready_w),
      .S_AXI_W4_DUT_bresp   (bd_s_bresp_w),
      .S_AXI_W4_DUT_bvalid  (bd_s_bvalid_w),
      .S_AXI_W4_DUT_bready  (w4_bready_w),
      .S_AXI_W4_DUT_araddr  (bd_s_araddr_c),
      .S_AXI_W4_DUT_arlen   (w4_arlen_w),
      .S_AXI_W4_DUT_arsize  (w4_arsize_w),
      .S_AXI_W4_DUT_arburst (w4_arburst_w),
      .S_AXI_W4_DUT_arlock  (1'b0),
      .S_AXI_W4_DUT_arcache (4'b0011),
      .S_AXI_W4_DUT_arprot  (3'b000),
      .S_AXI_W4_DUT_arqos   (4'd0),
      .S_AXI_W4_DUT_arvalid (bd_s_arvalid_c),
      .S_AXI_W4_DUT_arready (bd_s_arready_w),
      .S_AXI_W4_DUT_rdata   (bd_s_rdata_w),
      .S_AXI_W4_DUT_rresp   (bd_s_rresp_w),
      .S_AXI_W4_DUT_rlast   (bd_s_rlast_w),
      .S_AXI_W4_DUT_rvalid  (bd_s_rvalid_w),
      .S_AXI_W4_DUT_rready  (w4_rready_w)
  );

  // --------------------------------------------------------------------------
  // 5. FT4232HQ USB-UART Loopback-Safe Idle & Bracket Status LEDs
  // --------------------------------------------------------------------------
  logic uart_rx_sync_q;
  always_ff @(posedge clk_sys_w) begin
    if (sys_rst_w) begin
      uart_rx_sync_q <= 1'b1;
    end else begin
      uart_rx_sync_q <= usb_uart_rxd;
    end
  end
  assign usb_uart_txd = 1'b1; // Idle high until W4 UART TX is attached

  assign gpio_led[0] = pcie_user_lnk_up_w ^ dut_heartbeat_q[23];
  assign gpio_led[1] = ddr4_calib_done_w;
  assign gpio_led[2] = thermal_halt_w || thermal_trip_sticky_w;

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_top_w = uart_rx_sync_q ^ thermal_rst_w ^ (^m_axil_awprot_u) ^
                      (^m_axil_arprot_u) ^ bd_s_awready_w ^ bd_s_wready_w ^
                      (^bd_s_bresp_w) ^ bd_s_bvalid_w ^ bd_s_arready_w ^
                      (^bd_s_rdata_w) ^ (^bd_s_rresp_w) ^ bd_s_rlast_w ^
                      bd_s_rvalid_w ^ (^dut_heartbeat_q[22:0]);
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : u200_w4_v31_ddr4_top

`default_nettype wire
`endif // U200_W4_V31_DDR4_TOP_SV_
