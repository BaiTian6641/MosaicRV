// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// vcu_sim_top.sv -- Stage 1 Verilator Top-Level Wrapper Around `vcu_bench_core`.
//
// Models the exact FPGA `BUFGCE` latch-based glitch-free clock gate on `clk_dut`
// so `dut_clk_en_o` (controlled by `run_en`, N-cycle `DUT_STEP`, and SYSMONE4
// `>= 85.0 C` soft thermal protection) gates `clk_dut` cycle-identically to
// UltraScale+ VU9P silicon!
// ============================================================================

`ifndef VCU_SIM_TOP_SV_
`define VCU_SIM_TOP_SV_

`default_nettype none

module vcu_sim_top #(
    parameter int unsigned CLK_HZ            = 25_000_000,
    parameter int unsigned MAIN_RAM_KB       = 4096,
    parameter int unsigned FLASH_KB          = 1024,
    parameter int unsigned PSRAM_KB          = 1024,
    parameter int unsigned BSRAM_UOC_ENTRIES = 1024,
    parameter bit          MMU_EN            = 1'b1,
    parameter bit          PMP_EN            = 1'b1,
    parameter bit          L1D_CACHE_EN      = 1'b1
) (
    input  logic        clk_sys_i,
    input  logic        sys_rst_i,
    output logic        dut_clk_en_o,

    // Host 32-Bit AXI4-Lite Control Slave (`0x0000_0000 .. 0x000F_FFFF`)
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

    // Host 64-Bit AXI4 Bulk Memory Slave (`0x2000_0000 .. 0x8FFF_FFFF`)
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

    // Physical UART / LEDs / MSI
    output logic        usb_uart_txd_o,
    input  logic        usb_uart_rxd_i,
    output logic [2:0]  status_leds_o,
    output logic [1:0]  usr_irq_o,

    // Stage 1 Simulation SYSMONE4 Sensor Injection
    input  logic        sim_inject_en_i,
    input  logic [15:0] sim_temp_adc16_i,
    input  logic [15:0] sim_vccint_adc16_i,
    input  logic [15:0] sim_vccaux_adc16_i,
    input  logic [15:0] sim_vccbram_adc16_i,
    input  logic        sim_ot_i
);

  // Reuse repo-canonical `mosaic_icg` latch-based clock gate to model BUFGCE cleanly!
  logic clk_dut_w;
  logic dut_clk_en_w;
  assign dut_clk_en_o = dut_clk_en_w;

  mosaic_icg u_dut_bufgce_sim (
      .clk_i     (clk_sys_i),
      .en_i      (dut_clk_en_w),
      .test_en_i (1'b0),
      .gclk_o    (clk_dut_w)
  );

  // Include `vcu_host_router` in Verilator top so Stage 1 verifies the EXACT
  // dual-transport BAR0 + 64-bit Full-Space router used in `vcu1525_pcie_shell_top`!
  logic        c_axil_awvalid, c_axil_awready, c_axil_wvalid, c_axil_wready;
  logic [31:0] c_axil_awaddr,  c_axil_wdata;
  logic [3:0]  c_axil_wstrb;
  logic        c_axil_bvalid,  c_axil_bready;
  logic [1:0]  c_axil_bresp;
  logic        c_axil_arvalid, c_axil_arready, c_axil_rvalid, c_axil_rready;
  logic [31:0] c_axil_araddr,  c_axil_rdata;
  logic [1:0]  c_axil_rresp;

  logic        c_axi_awvalid, c_axi_awready, c_axi_wvalid, c_axi_wready, c_axi_wlast;
  logic [31:0] c_axi_awaddr;
  logic [7:0]  c_axi_awlen, c_axi_wstrb;
  logic [63:0] c_axi_wdata;
  logic        c_axi_bvalid, c_axi_bready;
  logic [1:0]  c_axi_bresp;
  logic        c_axi_arvalid, c_axi_arready, c_axi_rvalid, c_axi_rready, c_axi_rlast;
  logic [31:0] c_axi_araddr;
  logic [7:0]  c_axi_arlen;
  logic [63:0] c_axi_rdata;
  logic [1:0]  c_axi_rresp;

  vcu_host_router u_host_router (
      .clk_i            (clk_sys_i),
      .rst_i            (sys_rst_i),
      .s_bar0_awvalid_i (s_axil_awvalid_i),
      .s_bar0_awready_o (s_axil_awready_o),
      .s_bar0_awaddr_i  (s_axil_awaddr_i),
      .s_bar0_wvalid_i  (s_axil_wvalid_i),
      .s_bar0_wready_o  (s_axil_wready_o),
      .s_bar0_wdata_i   (s_axil_wdata_i),
      .s_bar0_wstrb_i   (s_axil_wstrb_i),
      .s_bar0_bvalid_o  (s_axil_bvalid_o),
      .s_bar0_bready_i  (s_axil_bready_i),
      .s_bar0_bresp_o   (s_axil_bresp_o),
      .s_bar0_arvalid_i (s_axil_arvalid_i),
      .s_bar0_arready_o (s_axil_arready_o),
      .s_bar0_araddr_i  (s_axil_araddr_i),
      .s_bar0_rvalid_o  (s_axil_rvalid_o),
      .s_bar0_rready_i  (s_axil_rready_i),
      .s_bar0_rdata_o   (s_axil_rdata_o),
      .s_bar0_rresp_o   (s_axil_rresp_o),
      .s_full_awvalid_i (s_axi_awvalid_i),
      .s_full_awready_o (s_axi_awready_o),
      .s_full_awaddr_i  (s_axi_awaddr_i),
      .s_full_awlen_i   (s_axi_awlen_i),
      .s_full_wvalid_i  (s_axi_wvalid_i),
      .s_full_wready_o  (s_axi_wready_o),
      .s_full_wdata_i   (s_axi_wdata_i),
      .s_full_wstrb_i   (s_axi_wstrb_i),
      .s_full_wlast_i   (s_axi_wlast_i),
      .s_full_bvalid_o  (s_axi_bvalid_o),
      .s_full_bready_i  (s_axi_bready_i),
      .s_full_bresp_o   (s_axi_bresp_o),
      .s_full_arvalid_i (s_axi_arvalid_i),
      .s_full_arready_o (s_axi_arready_o),
      .s_full_araddr_i  (s_axi_araddr_i),
      .s_full_arlen_i   (s_axi_arlen_i),
      .s_full_rvalid_o  (s_axi_rvalid_o),
      .s_full_rready_i  (s_axi_rready_i),
      .s_full_rdata_o   (s_axi_rdata_o),
      .s_full_rresp_o   (s_axi_rresp_o),
      .s_full_rlast_o   (s_axi_rlast_o),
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
      .MMU_EN            (MMU_EN),
      .PMP_EN            (PMP_EN),
      .L1D_CACHE_EN      (L1D_CACHE_EN)
  ) u_core (
      .clk_sys_i           (clk_sys_i),
      .clk_dut_i           (clk_dut_w),
      .sys_rst_i           (sys_rst_i),
      .dut_clk_en_o        (dut_clk_en_w),
      .s_axil_awvalid_i    (c_axil_awvalid),
      .s_axil_awready_o    (c_axil_awready),
      .s_axil_awaddr_i     (c_axil_awaddr),
      .s_axil_wvalid_i     (c_axil_wvalid),
      .s_axil_wready_o     (c_axil_wready),
      .s_axil_wdata_i      (c_axil_wdata),
      .s_axil_wstrb_i      (c_axil_wstrb),
      .s_axil_bvalid_o     (c_axil_bvalid),
      .s_axil_bready_i     (c_axil_bready),
      .s_axil_bresp_o      (c_axil_bresp),
      .s_axil_arvalid_i    (c_axil_arvalid),
      .s_axil_arready_o    (c_axil_arready),
      .s_axil_araddr_i     (c_axil_araddr),
      .s_axil_rvalid_o     (c_axil_rvalid),
      .s_axil_rready_i     (c_axil_rready),
      .s_axil_rdata_o      (c_axil_rdata),
      .s_axil_rresp_o      (c_axil_rresp),
      .s_axi_awvalid_i     (c_axi_awvalid),
      .s_axi_awready_o     (c_axi_awready),
      .s_axi_awaddr_i      (c_axi_awaddr),
      .s_axi_awlen_i       (c_axi_awlen),
      .s_axi_wvalid_i      (c_axi_wvalid),
      .s_axi_wready_o      (c_axi_wready),
      .s_axi_wdata_i       (c_axi_wdata),
      .s_axi_wstrb_i       (c_axi_wstrb),
      .s_axi_wlast_i       (c_axi_wlast),
      .s_axi_bvalid_o      (c_axi_bvalid),
      .s_axi_bready_i      (c_axi_bready),
      .s_axi_bresp_o       (c_axi_bresp),
      .s_axi_arvalid_i     (c_axi_arvalid),
      .s_axi_arready_o     (c_axi_arready),
      .s_axi_araddr_i      (c_axi_araddr),
      .s_axi_arlen_i       (c_axi_arlen),
      .s_axi_rvalid_o      (c_axi_rvalid),
      .s_axi_rready_i      (c_axi_rready),
      .s_axi_rdata_o       (c_axi_rdata),
      .s_axi_rresp_o       (c_axi_rresp),
      .s_axi_rlast_o       (c_axi_rlast),
      .usb_uart_txd_o      (usb_uart_txd_o),
      .usb_uart_rxd_i      (usb_uart_rxd_i),
      .status_leds_o       (status_leds_o),
      .usr_irq_o           (usr_irq_o),
      .sim_inject_en_i     (sim_inject_en_i),
      .sim_temp_adc16_i    (sim_temp_adc16_i),
      .sim_vccint_adc16_i  (sim_vccint_adc16_i),
      .sim_vccaux_adc16_i  (sim_vccaux_adc16_i),
      .sim_vccbram_adc16_i (sim_vccbram_adc16_i),
      .sim_ot_i            (sim_ot_i)
  );

endmodule : vcu_sim_top

`default_nettype wire
`endif // VCU_SIM_TOP_SV_
