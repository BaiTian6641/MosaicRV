// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// vcu1525_pcie_shell_top.sv -- Xilinx VCU1525 (`xcvu9p-fsgd2104-2L-e`) Top-Level
// Dual-Transport PCIe Gen3 x4 XDMA + Co-Resident JTAG-to-AXI Shell.
//
// Top-Level Ports Verified 1-to-1 Against Official Xilinx `vcu1525/1.3` Board
// Store (`part0_pins.xml` + `board.xml` + `preset.xml` + UG1268):
//   * PCIe Gen3 x4 (`PCIE40E4_X1Y2` + `GTY_Quad_227`):
//       - `pcie_mgt_clkp/n`  : AM11 / AM10 (`MGTREFCLK0_226`)
//       - `pcie_perstn_rst`  : BD21 (`LVCMOS12`, Bank 64)
//       - `pci_exp_rxp[3:0]` : AJ4, AH2, AG4, AF2 (`[0]=AF2 .. [3]=AJ4`)
//       - `pci_exp_rxn[3:0]` : AJ3, AH1, AG3, AF1 (`[0]=AF1 .. [3]=AJ3`)
//       - `pci_exp_txp[3:0]` : AJ9, AH7, AG9, AF7 (`[0]=AF7 .. [3]=AJ9`)
//       - `pci_exp_txn[3:0]` : AJ8, AH6, AG8, AF6 (`[0]=AF6 .. [3]=AJ8`)
//   * Free-Running 300 MHz System Oscillator (`default_300mhz_clk1`, Bank 64):
//       - `sysclk1_300_p/n`  : AW20 / AW19 (`LVDS`, `DQS_BIAS = TRUE`)
//   * FTDI FT4232HQ USB-UART Bridge (`Bank 64`, `LVCMOS12`):
//       - `usb_uart_txd`     : BB20 (`USB_UART_TX` output from FPGA)
//       - `usb_uart_rxd`     : BF18 (`USB_UART_RX` input to FPGA)
//   * Bracket Triple-Stack Status LEDs (`Bank 64`, `LVCMOS12`):
//       - `gpio_led[2:0]`    : BA20, BB21, BC21
// ============================================================================

`ifndef VCU1525_PCIE_SHELL_TOP_SV_
`define VCU1525_PCIE_SHELL_TOP_SV_

`default_nettype none

module vcu1525_pcie_shell_top #(
    parameter int unsigned CLK_HZ            = 25_000_000,
    parameter int unsigned MAIN_RAM_KB       = 4096,
    parameter int unsigned FLASH_KB          = 1024,
    parameter int unsigned PSRAM_KB          = 1024,
    parameter int unsigned BSRAM_UOC_ENTRIES = 1024
) (
    // PCIe Gen3 x4 Edge Connector (GTY Quad 227 + Bank 226 RefClk + Bank 64 PERST#)
    input  wire        pcie_mgt_clkp,
    input  wire        pcie_mgt_clkn,
    input  wire        pcie_perstn_rst,
    input  wire [3:0]  pci_exp_rxp,
    input  wire [3:0]  pci_exp_rxn,
    output wire [3:0]  pci_exp_txp,
    output wire [3:0]  pci_exp_txn,

    // 300 MHz Differential Free-Running Clock (Bank 64 AW20/AW19)
    input  wire        sysclk1_300_p,
    input  wire        sysclk1_300_n,

    // FT4232HQ USB-UART Bridge (Bank 64 BB20/BF18)
    output wire        usb_uart_txd,
    input  wire        usb_uart_rxd,

    // Bracket Status LEDs (Bank 64 BC21, BB21, BA20)
    output wire [2:0]  gpio_led
);

  // --------------------------------------------------------------------------
  // 1. Matched Phase-Aligned BUFGCE Pair for `clk_sys` (always-on) & `clk_dut`
  //    (gated by SYSMONE4 >= 85 C thermal guard + SW halt/single-step!)
  // --------------------------------------------------------------------------
  wire clk_raw_unbuf_w;
  wire mmcm_locked_w;
  wire clk_sys_w;
  wire clk_dut_w;
  wire dut_clk_en_w;
  wire [0:0] sys_rst_vec_w;
  wire sys_rst_w = sys_rst_vec_w[0];

  (* CLOCK_DELAY_GROUP = "VCU_SYS_DUT_CLK_GRP" *)
  BUFGCE u_bufgce_sys (
      .I  (clk_raw_unbuf_w),
      .CE (1'b1),
      .O  (clk_sys_w)
  );

  (* CLOCK_DELAY_GROUP = "VCU_SYS_DUT_CLK_GRP" *)
  BUFGCE u_bufgce_dut (
      .I  (clk_raw_unbuf_w),
      .CE (dut_clk_en_w),
      .O  (clk_dut_w)
  );

  // --------------------------------------------------------------------------
  // 2. Vivado Block Design (`vcu_host_bd`):
  //    XDMA Gen3 x4 + Co-Resident `jtag_axi` -> Dual-Clock `smartconnect` ->
  //    `M_AXIL_CTRL` (32-bit, 0x0000_0000..0x000F_FFFF) &
  //    `M_AXI_MEM`   (64-bit, 0x2000_0000..0x8FFF_FFFF)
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

  wire [31:0] m_axi_awaddr;
  wire [7:0]  m_axi_awlen;
  wire [2:0]  m_axi_awsize_u;
  wire [1:0]  m_axi_awburst_u;
  wire [0:0]  m_axi_awlock_u;
  wire [3:0]  m_axi_awcache_u;
  wire [2:0]  m_axi_awprot_u;
  wire [3:0]  m_axi_awqos_u;
  wire        m_axi_awvalid;
  wire        m_axi_awready;
  wire [63:0] m_axi_wdata;
  wire [7:0]  m_axi_wstrb;
  wire        m_axi_wlast;
  wire        m_axi_wvalid;
  wire        m_axi_wready;
  wire [1:0]  m_axi_bresp;
  wire        m_axi_bvalid;
  wire        m_axi_bready;
  wire [31:0] m_axi_araddr;
  wire [7:0]  m_axi_arlen;
  wire [2:0]  m_axi_arsize_u;
  wire [1:0]  m_axi_arburst_u;
  wire [0:0]  m_axi_arlock_u;
  wire [3:0]  m_axi_arcache_u;
  wire [2:0]  m_axi_arprot_u;
  wire [3:0]  m_axi_arqos_u;
  wire        m_axi_arvalid;
  wire        m_axi_arready;
  wire [63:0] m_axi_rdata;
  wire [1:0]  m_axi_rresp;
  wire        m_axi_rlast;
  wire        m_axi_rvalid;
  wire        m_axi_rready;

  wire [1:0]  usr_irq_w;
  wire        pcie_user_lnk_up_w;
  wire [2:0]  core_leds_w;

  vcu_host_bd u_host_bd (
      .pcie_mgt_rxn         (pci_exp_rxn),
      .pcie_mgt_rxp         (pci_exp_rxp),
      .pcie_mgt_txn         (pci_exp_txn),
      .pcie_mgt_txp         (pci_exp_txp),
      .pcie_refclk_clk_n    (pcie_mgt_clkn),
      .pcie_refclk_clk_p    (pcie_mgt_clkp),
      .pcie_perstn          (pcie_perstn_rst),
      .pcie_user_lnk_up     (pcie_user_lnk_up_w),
      .usr_irq_req          (usr_irq_w),

      .sysclk1_300_clk_n    (sysclk1_300_n),
      .sysclk1_300_clk_p    (sysclk1_300_p),
      .clk_raw_out          (clk_raw_unbuf_w),
      .mmcm_locked_out      (mmcm_locked_w),
      .clk_sys_in           (clk_sys_w),
      .sys_rst_out          (sys_rst_vec_w),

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

      .M_AXI_MEM_awaddr     (m_axi_awaddr),
      .M_AXI_MEM_awlen      (m_axi_awlen),
      .M_AXI_MEM_awsize     (m_axi_awsize_u),
      .M_AXI_MEM_awburst    (m_axi_awburst_u),
      .M_AXI_MEM_awlock     (m_axi_awlock_u),
      .M_AXI_MEM_awcache    (m_axi_awcache_u),
      .M_AXI_MEM_awprot     (m_axi_awprot_u),
      .M_AXI_MEM_awqos      (m_axi_awqos_u),
      .M_AXI_MEM_awvalid    (m_axi_awvalid),
      .M_AXI_MEM_awready    (m_axi_awready),
      .M_AXI_MEM_wdata      (m_axi_wdata),
      .M_AXI_MEM_wstrb      (m_axi_wstrb),
      .M_AXI_MEM_wlast      (m_axi_wlast),
      .M_AXI_MEM_wvalid     (m_axi_wvalid),
      .M_AXI_MEM_wready     (m_axi_wready),
      .M_AXI_MEM_bresp      (m_axi_bresp),
      .M_AXI_MEM_bvalid     (m_axi_bvalid),
      .M_AXI_MEM_bready     (m_axi_bready),
      .M_AXI_MEM_araddr     (m_axi_araddr),
      .M_AXI_MEM_arlen      (m_axi_arlen),
      .M_AXI_MEM_arsize     (m_axi_arsize_u),
      .M_AXI_MEM_arburst    (m_axi_arburst_u),
      .M_AXI_MEM_arlock     (m_axi_arlock_u),
      .M_AXI_MEM_arcache    (m_axi_arcache_u),
      .M_AXI_MEM_arprot     (m_axi_arprot_u),
      .M_AXI_MEM_arqos      (m_axi_arqos_u),
      .M_AXI_MEM_arvalid    (m_axi_arvalid),
      .M_AXI_MEM_arready    (m_axi_arready),
      .M_AXI_MEM_rdata      (m_axi_rdata),
      .M_AXI_MEM_rresp      (m_axi_rresp),
      .M_AXI_MEM_rlast      (m_axi_rlast),
      .M_AXI_MEM_rvalid     (m_axi_rvalid),
      .M_AXI_MEM_rready     (m_axi_rready)
  );

  // --------------------------------------------------------------------------
  // 3. Synchronous Host Router + Reusable VCU1525 Verification Platform Core
  // --------------------------------------------------------------------------
  wire        c_axil_awvalid, c_axil_awready, c_axil_wvalid, c_axil_wready;
  wire [31:0] c_axil_awaddr,  c_axil_wdata;
  wire [3:0]  c_axil_wstrb;
  wire        c_axil_bvalid,  c_axil_bready;
  wire [1:0]  c_axil_bresp;
  wire        c_axil_arvalid, c_axil_arready, c_axil_rvalid, c_axil_rready;
  wire [31:0] c_axil_araddr,  c_axil_rdata;
  wire [1:0]  c_axil_rresp;

  wire        c_axi_awvalid, c_axi_awready, c_axi_wvalid, c_axi_wready, c_axi_wlast;
  wire [31:0] c_axi_awaddr;
  wire [7:0]  c_axi_awlen, c_axi_wstrb;
  wire [63:0] c_axi_wdata;
  wire        c_axi_bvalid, c_axi_bready;
  wire [1:0]  c_axi_bresp;
  wire        c_axi_arvalid, c_axi_arready, c_axi_rvalid, c_axi_rready, c_axi_rlast;
  wire [31:0] c_axi_araddr;
  wire [7:0]  c_axi_arlen;
  wire [63:0] c_axi_rdata;
  wire [1:0]  c_axi_rresp;

  wire        core_sys_rst_w = sys_rst_w || !mmcm_locked_w;

  vcu_host_router u_host_router (
      .clk_i            (clk_sys_w),
      .rst_i            (core_sys_rst_w),
      .s_bar0_awvalid_i (m_axil_awvalid),
      .s_bar0_awready_o (m_axil_awready),
      .s_bar0_awaddr_i  (m_axil_awaddr),
      .s_bar0_wvalid_i  (m_axil_wvalid),
      .s_bar0_wready_o  (m_axil_wready),
      .s_bar0_wdata_i   (m_axil_wdata),
      .s_bar0_wstrb_i   (m_axil_wstrb),
      .s_bar0_bvalid_o  (m_axil_bvalid),
      .s_bar0_bready_i  (m_axil_bready),
      .s_bar0_bresp_o   (m_axil_bresp),
      .s_bar0_arvalid_i (m_axil_arvalid),
      .s_bar0_arready_o (m_axil_arready),
      .s_bar0_araddr_i  (m_axil_araddr),
      .s_bar0_rvalid_o  (m_axil_rvalid),
      .s_bar0_rready_i  (m_axil_rready),
      .s_bar0_rdata_o   (m_axil_rdata),
      .s_bar0_rresp_o   (m_axil_rresp),

      .s_full_awvalid_i (m_axi_awvalid),
      .s_full_awready_o (m_axi_awready),
      .s_full_awaddr_i  (m_axi_awaddr),
      .s_full_awlen_i   (m_axi_awlen),
      .s_full_wvalid_i  (m_axi_wvalid),
      .s_full_wready_o  (m_axi_wready),
      .s_full_wdata_i   (m_axi_wdata),
      .s_full_wstrb_i   (m_axi_wstrb),
      .s_full_wlast_i   (m_axi_wlast),
      .s_full_bvalid_o  (m_axi_bvalid),
      .s_full_bready_i  (m_axi_bready),
      .s_full_bresp_o   (m_axi_bresp),
      .s_full_arvalid_i (m_axi_arvalid),
      .s_full_arready_o (m_axi_arready),
      .s_full_araddr_i  (m_axi_araddr),
      .s_full_arlen_i   (m_axi_arlen),
      .s_full_rvalid_o  (m_axi_rvalid),
      .s_full_rready_i  (m_axi_rready),
      .s_full_rdata_o   (m_axi_rdata),
      .s_full_rresp_o   (m_axi_rresp),
      .s_full_rlast_o   (m_axi_rlast),

      .m_axil_awvalid_o (c_axil_awvalid),
      .m_axil_awready_i (c_axil_awready),
      .m_axil_awaddr_o  (c_axil_awaddr),
      .m_axil_wvalid_o  (c_axil_wvalid),
      .m_axil_wready_i  (c_axil_wready),
      .m_axil_wdata_o   (c_axil_wdata),
      .m_axil_wstrb_o   (c_axil_wstrb),
      .m_axil_bvalid_i  (c_axil_bvalid),
      .m_axil_bready_o  (c_axil_bready),
      .m_axil_bresp_i   (c_axil_bresp),
      .m_axil_arvalid_o (c_axil_arvalid),
      .m_axil_arready_i (c_axil_arready),
      .m_axil_araddr_o  (c_axil_araddr),
      .m_axil_rvalid_i  (c_axil_rvalid),
      .m_axil_rready_o  (c_axil_rready),
      .m_axil_rdata_i   (c_axil_rdata),
      .m_axil_rresp_i   (c_axil_rresp),

      .m_axi_awvalid_o  (c_axi_awvalid),
      .m_axi_awready_i  (c_axi_awready),
      .m_axi_awaddr_o   (c_axi_awaddr),
      .m_axi_awlen_o    (c_axi_awlen),
      .m_axi_wvalid_o   (c_axi_wvalid),
      .m_axi_wready_i   (c_axi_wready),
      .m_axi_wdata_o    (c_axi_wdata),
      .m_axi_wstrb_o    (c_axi_wstrb),
      .m_axi_wlast_o    (c_axi_wlast),
      .m_axi_bvalid_i   (c_axi_bvalid),
      .m_axi_bready_o   (c_axi_bready),
      .m_axi_bresp_i    (c_axi_bresp),
      .m_axi_arvalid_o  (c_axi_arvalid),
      .m_axi_arready_i  (c_axi_arready),
      .m_axi_araddr_o   (c_axi_araddr),
      .m_axi_arlen_o    (c_axi_arlen),
      .m_axi_rvalid_i   (c_axi_rvalid),
      .m_axi_rready_o   (c_axi_rready),
      .m_axi_rdata_i    (c_axi_rdata),
      .m_axi_rresp_i    (c_axi_rresp),
      .m_axi_rlast_i    (c_axi_rlast)
  );

  vcu_bench_core #(
      .CLK_HZ            (CLK_HZ),
      .MAIN_RAM_KB       (MAIN_RAM_KB),
      .FLASH_KB          (FLASH_KB),
      .PSRAM_KB          (PSRAM_KB),
      .BSRAM_UOC_ENTRIES (BSRAM_UOC_ENTRIES),
      .MMU_EN            (1'b1),
      .PMP_EN            (1'b1),
      .L1D_CACHE_EN      (1'b1)
  ) u_bench_core (
      .clk_sys_i        (clk_sys_w),
      .clk_dut_i        (clk_dut_w),
      .sys_rst_i        (core_sys_rst_w),
      .dut_clk_en_o     (dut_clk_en_w),

      .s_axil_awvalid_i (c_axil_awvalid),
      .s_axil_awready_o (c_axil_awready),
      .s_axil_awaddr_i  (c_axil_awaddr),
      .s_axil_wvalid_i  (c_axil_wvalid),
      .s_axil_wready_o  (c_axil_wready),
      .s_axil_wdata_i   (c_axil_wdata),
      .s_axil_wstrb_i   (c_axil_wstrb),
      .s_axil_bvalid_o  (c_axil_bvalid),
      .s_axil_bready_i  (c_axil_bready),
      .s_axil_bresp_o   (c_axil_bresp),
      .s_axil_arvalid_i (c_axil_arvalid),
      .s_axil_arready_o (c_axil_arready),
      .s_axil_araddr_i  (c_axil_araddr),
      .s_axil_rvalid_o  (c_axil_rvalid),
      .s_axil_rready_i  (c_axil_rready),
      .s_axil_rdata_o   (c_axil_rdata),
      .s_axil_rresp_o   (c_axil_rresp),

      .s_axi_awvalid_i  (c_axi_awvalid),
      .s_axi_awready_o  (c_axi_awready),
      .s_axi_awaddr_i   (c_axi_awaddr),
      .s_axi_awlen_i    (c_axi_awlen),
      .s_axi_wvalid_i   (c_axi_wvalid),
      .s_axi_wready_o   (c_axi_wready),
      .s_axi_wdata_i    (c_axi_wdata),
      .s_axi_wstrb_i    (c_axi_wstrb),
      .s_axi_wlast_i    (c_axi_wlast),
      .s_axi_bvalid_o   (c_axi_bvalid),
      .s_axi_bready_i   (c_axi_bready),
      .s_axi_bresp_o    (c_axi_bresp),
      .s_axi_arvalid_i  (c_axi_arvalid),
      .s_axi_arready_o  (c_axi_arready),
      .s_axi_araddr_i   (c_axi_araddr),
      .s_axi_arlen_i    (c_axi_arlen),
      .s_axi_rvalid_o   (c_axi_rvalid),
      .s_axi_rready_i   (c_axi_rready),
      .s_axi_rdata_o    (c_axi_rdata),
      .s_axi_rresp_o    (c_axi_rresp),
      .s_axi_rlast_o    (c_axi_rlast),

      .usb_uart_txd_o   (usb_uart_txd),
      .usb_uart_rxd_i   (usb_uart_rxd),
      .status_leds_o    (core_leds_w),
      .usr_irq_o        (usr_irq_w)
  );

  // LED[0]: PCIe link up OR DUT LED0; LED[1]: DUT clock active; LED[2]: Thermal alarm!
  assign gpio_led = {core_leds_w[2], core_leds_w[1], (pcie_user_lnk_up_w ^ core_leds_w[0])};

endmodule : vcu1525_pcie_shell_top

`default_nettype wire
`endif // VCU1525_PCIE_SHELL_TOP_SV_
