// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// vcu1525_w15_v58_c2_top.sv -- Top-Level Xilinx VCU1525 (`xcvu9p-fsgd2104-2L-e`)
// Real-Silicon Verification Shell for MosaicRV Lake Wingra W1.5 v5.8
// (`Chimera-Nano v3.2 UOC_KB=8` + `128-bit VPU` + `HyperPIO v2.1` +
//  `CLINT/PLIC/NS16550A` + `Sv39` Micro-MMU + `64 KiB WB L2`)
// backed by live-silicon-verified `C2` `4 GiB @ 2400 MT/s` DDR4 + Mandatory
// 3-Layer `SYSMONE4` Thermal Protection Guard (`95/70/85 C`, 8-cycle BUFGCE)!
// ============================================================================

`timescale 1ns / 1ps
`default_nettype wire

module vcu1525_w15_v58_c2_top #(
    parameter int unsigned CLK_HZ         = 50_000_000,
    parameter logic [15:0] ADC_DIV_INIT42 = 16'h0A00
) (
    input  wire        sysclk0_300_p,
    input  wire        sysclk0_300_n,
    input  wire        c2_sys_clk_p,
    input  wire        c2_sys_clk_n,
    output wire        c2_ddr4_act_n,
    output wire [16:0] c2_ddr4_adr,
    output wire [1:0]  c2_ddr4_ba,
    output wire [1:0]  c2_ddr4_bg,
    output wire [0:0]  c2_ddr4_ck_c,
    output wire [0:0]  c2_ddr4_ck_t,
    output wire [0:0]  c2_ddr4_cke,
    output wire [0:0]  c2_ddr4_cs_n,
    inout  wire [3:0]  c2_ddr4_dm_dbi_n,
    inout  wire [31:0] c2_ddr4_dq,
    inout  wire [3:0]  c2_ddr4_dqs_c,
    inout  wire [3:0]  c2_ddr4_dqs_t,
    output wire [0:0]  c2_ddr4_odt,
    output wire        c2_ddr4_reset_n,
    output wire [2:0]  gpio_led
);
    wire        clk_raw_w, mmcm_locked_w, clk_sys_w, clk_dut_gated_w;
    wire [0:0]  sys_rst_vec_w;
    wire        sys_rst_w = sys_rst_vec_w[0] || !mmcm_locked_w;
    wire        c2_cal_done_w;
    wire        thermal_halt_w, thermal_rst_w, thermal_trip_sticky_w, thermal_irq_w;
    wire        dut_clk_en_w, dut_rst_w;
    wire        w15_running_w;

    wire [15:0] sm_temp_raw_w, sm_vccint_raw_w, sm_vccaux_raw_w, sm_vccbram_raw_w;

    // Matched phase-aligned BUFGCE pair (always-on Sys + 8-cycle sync-reset gated DUT)
    (* CLOCK_DELAY_GROUP = "VCU1525_W15_CLK_GRP" *)
    BUFGCE u_bufgce_sys (.I(clk_raw_w), .CE(1'b1),         .O(clk_sys_w));
    (* CLOCK_DELAY_GROUP = "VCU1525_W15_CLK_GRP" *)
    BUFGCE u_bufgce_dut (.I(clk_raw_w), .CE(dut_clk_en_w), .O(clk_dut_gated_w));

    reg [25:0] hb_cnt = 26'd0;
    always @(posedge clk_dut_gated_w) begin
        if (dut_rst_w) hb_cnt <= 26'd0;
        else           hb_cnt <= hb_cnt + 26'd1;
    end
    assign gpio_led[0] = hb_cnt[25] ^ w15_running_w;
    assign gpio_led[1] = c2_cal_done_w;
    assign gpio_led[2] = thermal_trip_sticky_w | thermal_halt_w;

    // BD <-> Control BAR AXI4-Lite
    wire [31:0] m_axil_awaddr, m_axil_wdata, m_axil_araddr, m_axil_rdata;
    wire [2:0]  m_axil_awprot, m_axil_arprot;
    wire [3:0]  m_axil_wstrb;
    wire [1:0]  m_axil_bresp, m_axil_rresp;
    wire        m_axil_awvalid, m_axil_awready, m_axil_wvalid, m_axil_wready;
    wire        m_axil_bvalid, m_axil_bready, m_axil_arvalid, m_axil_arready;
    wire        m_axil_rvalid, m_axil_rready;

    // Split AXI4-Lite: M0 -> w15_sysmon_guard (0x00..0x3C), M1 -> W1.5 SoC (0x40..0xFFFF)
    wire [31:0] sm_awaddr, sm_wdata, sm_araddr, sm_rdata;
    wire [3:0]  sm_wstrb;
    wire [1:0]  sm_bresp, sm_rresp;
    wire        sm_awvalid, sm_awready, sm_wvalid, sm_wready;
    wire        sm_bvalid, sm_bready, sm_arvalid, sm_arready;
    wire        sm_rvalid, sm_rready;

    wire [31:0] soc_awaddr, soc_wdata, soc_araddr, soc_rdata;
    wire [3:0]  soc_wstrb;
    wire [1:0]  soc_bresp, soc_rresp;
    wire        soc_awvalid, soc_awready, soc_wvalid, soc_wready;
    wire        soc_bvalid, soc_bready, soc_arvalid, soc_arready;
    wire        soc_rvalid, soc_rready;

    // W1.5 DUT L2 <-> BD SmartConnect 256-bit Native AXI4 (4 GiB C2 DDR4)
    wire [1:0]   ddr_awid, ddr_bid, ddr_arid, ddr_rid;
    wire [31:0]  ddr_awaddr, ddr_araddr;
    wire [7:0]   ddr_awlen, ddr_arlen;
    wire [2:0]   ddr_awsize, ddr_awprot, ddr_arsize, ddr_arprot;
    wire [1:0]   ddr_awburst, ddr_bresp, ddr_arburst, ddr_rresp;
    wire [3:0]   ddr_awcache, ddr_awqos, ddr_arcache, ddr_arqos;
    wire [255:0] ddr_wdata, ddr_rdata;
    wire [31:0]  ddr_wstrb;
    wire         ddr_awlock, ddr_awvalid, ddr_awready;
    wire         ddr_wlast, ddr_wvalid, ddr_wready;
    wire         ddr_bvalid, ddr_bready;
    wire         ddr_arlock, ddr_arvalid, ddr_arready;
    wire         ddr_rlast, ddr_rvalid, ddr_rready;

    w15_vcu1525_axil_split u_axil_split (
        .clk_i             (clk_sys_w),
        .rst_i             (sys_rst_w),
        .s_axil_awaddr_i   (m_axil_awaddr),
        .s_axil_awvalid_i  (m_axil_awvalid),
        .s_axil_awready_o  (m_axil_awready),
        .s_axil_wdata_i    (m_axil_wdata),
        .s_axil_wstrb_i    (m_axil_wstrb),
        .s_axil_wvalid_i   (m_axil_wvalid),
        .s_axil_wready_o   (m_axil_wready),
        .s_axil_bresp_o    (m_axil_bresp),
        .s_axil_bvalid_o   (m_axil_bvalid),
        .s_axil_bready_i   (m_axil_bready),
        .s_axil_araddr_i   (m_axil_araddr),
        .s_axil_arvalid_i  (m_axil_arvalid),
        .s_axil_arready_o  (m_axil_arready),
        .s_axil_rdata_o    (m_axil_rdata),
        .s_axil_rresp_o    (m_axil_rresp),
        .s_axil_rvalid_o   (m_axil_rvalid),
        .s_axil_rready_i   (m_axil_rready),

        .m0_axil_awaddr_o  (sm_awaddr),
        .m0_axil_awvalid_o (sm_awvalid),
        .m0_axil_awready_i (sm_awready),
        .m0_axil_wdata_o   (sm_wdata),
        .m0_axil_wstrb_o   (sm_wstrb),
        .m0_axil_wvalid_o  (sm_wvalid),
        .m0_axil_wready_i  (sm_wready),
        .m0_axil_bresp_i   (sm_bresp),
        .m0_axil_bvalid_i  (sm_bvalid),
        .m0_axil_bready_o  (sm_bready),
        .m0_axil_araddr_o  (sm_araddr),
        .m0_axil_arvalid_o (sm_arvalid),
        .m0_axil_arready_i (sm_arready),
        .m0_axil_rdata_i   (sm_rdata),
        .m0_axil_rresp_i   (sm_rresp),
        .m0_axil_rvalid_i  (sm_rvalid),
        .m0_axil_rready_o  (sm_rready),

        .m1_axil_awaddr_o  (soc_awaddr),
        .m1_axil_awvalid_o (soc_awvalid),
        .m1_axil_awready_i (soc_awready),
        .m1_axil_wdata_o   (soc_wdata),
        .m1_axil_wstrb_o   (soc_wstrb),
        .m1_axil_wvalid_o  (soc_wvalid),
        .m1_axil_wready_i  (soc_wready),
        .m1_axil_bresp_i   (soc_bresp),
        .m1_axil_bvalid_i  (soc_bvalid),
        .m1_axil_bready_o  (soc_bready),
        .m1_axil_araddr_o  (soc_araddr),
        .m1_axil_arvalid_o (soc_arvalid),
        .m1_axil_arready_i (soc_arready),
        .m1_axil_rdata_i   (soc_rdata),
        .m1_axil_rresp_i   (soc_rresp),
        .m1_axil_rvalid_i  (soc_rvalid),
        .m1_axil_rready_o  (soc_rready)
    );

    w15_sysmon_guard #(
        .ADC_DIV_INIT42 (ADC_DIV_INIT42)
    ) u_sysmon_guard (
        .clk_i                 (clk_sys_w),
        .rst_i                 (sys_rst_w),
        .pcie_lnk_up_i         (1'b0),
        .ddr4_calib_done_i     (c2_cal_done_w),
        .mmcm_locked_i         (mmcm_locked_w),
        .s_axil_awaddr_i       (sm_awaddr),
        .s_axil_awvalid_i      (sm_awvalid),
        .s_axil_awready_o      (sm_awready),
        .s_axil_wdata_i        (sm_wdata),
        .s_axil_wstrb_i        (sm_wstrb),
        .s_axil_wvalid_i       (sm_wvalid),
        .s_axil_wready_o       (sm_wready),
        .s_axil_bresp_o        (sm_bresp),
        .s_axil_bvalid_o       (sm_bvalid),
        .s_axil_bready_i       (sm_bready),
        .s_axil_araddr_i       (sm_araddr),
        .s_axil_arvalid_i      (sm_arvalid),
        .s_axil_arready_o      (sm_arready),
        .s_axil_rdata_o        (sm_rdata),
        .s_axil_rresp_o        (sm_rresp),
        .s_axil_rvalid_o       (sm_rvalid),
        .s_axil_rready_i       (sm_rready),
        .thermal_halt_o        (thermal_halt_w),
        .thermal_rst_o         (thermal_rst_w),
        .thermal_trip_sticky_o (thermal_trip_sticky_w),
        .thermal_irq_o         (thermal_irq_w),
        .dut_clk_en_o          (dut_clk_en_w),
        .dut_rst_o             (dut_rst_w),
        .temp_raw_o            (sm_temp_raw_w),
        .vccint_raw_o          (sm_vccint_raw_w),
        .vccaux_raw_o          (sm_vccaux_raw_w),
        .vccbram_raw_o         (sm_vccbram_raw_w)
    );

    w15_vcu1525_soc_shell #(
        .CLK_HZ (CLK_HZ)
    ) u_w15_subsys (
        .clk_sys_i             (clk_sys_w),
        .clk_dut_i             (clk_dut_gated_w),
        .sys_rst_i             (sys_rst_w),
        .dut_ext_rst_i         (dut_rst_w),
        .ddr4_calib_done_i     (c2_cal_done_w),
        .sysmon_therm_trip_i   (thermal_trip_sticky_w | thermal_halt_w),
        .sysmon_temp_raw_i     (sm_temp_raw_w),
        .sysmon_vccint_raw_i   (sm_vccint_raw_w),
        .sysmon_vccaux_raw_i   (sm_vccaux_raw_w),
        .sysmon_vccbram_raw_i  (sm_vccbram_raw_w),
        .w15_running_o         (w15_running_w),

        .s_axil_awaddr_i       (soc_awaddr),
        .s_axil_awvalid_i      (soc_awvalid),
        .s_axil_awready_o      (soc_awready),
        .s_axil_wdata_i        (soc_wdata),
        .s_axil_wstrb_i        (soc_wstrb),
        .s_axil_wvalid_i       (soc_wvalid),
        .s_axil_wready_o       (soc_wready),
        .s_axil_bresp_o        (soc_bresp),
        .s_axil_bvalid_o       (soc_bvalid),
        .s_axil_bready_i       (soc_bready),
        .s_axil_araddr_i       (soc_araddr),
        .s_axil_arvalid_i      (soc_arvalid),
        .s_axil_arready_o      (soc_arready),
        .s_axil_rdata_o        (soc_rdata),
        .s_axil_rresp_o        (soc_rresp),
        .s_axil_rvalid_o       (soc_rvalid),
        .s_axil_rready_i       (soc_rready),

        .m_axi_ddr_awid_o      (ddr_awid),
        .m_axi_ddr_awaddr_o    (ddr_awaddr),
        .m_axi_ddr_awlen_o     (ddr_awlen),
        .m_axi_ddr_awsize_o    (ddr_awsize),
        .m_axi_ddr_awburst_o   (ddr_awburst),
        .m_axi_ddr_awlock_o    (ddr_awlock),
        .m_axi_ddr_awcache_o   (ddr_awcache),
        .m_axi_ddr_awprot_o    (ddr_awprot),
        .m_axi_ddr_awqos_o     (ddr_awqos),
        .m_axi_ddr_awvalid_o   (ddr_awvalid),
        .m_axi_ddr_awready_i   (ddr_awready),
        .m_axi_ddr_wdata_o     (ddr_wdata),
        .m_axi_ddr_wstrb_o     (ddr_wstrb),
        .m_axi_ddr_wlast_o     (ddr_wlast),
        .m_axi_ddr_wvalid_o    (ddr_wvalid),
        .m_axi_ddr_wready_i    (ddr_wready),
        .m_axi_ddr_bid_i       (ddr_bid),
        .m_axi_ddr_bresp_i     (ddr_bresp),
        .m_axi_ddr_bvalid_i    (ddr_bvalid),
        .m_axi_ddr_bready_o    (ddr_bready),
        .m_axi_ddr_arid_o      (ddr_arid),
        .m_axi_ddr_araddr_o    (ddr_araddr),
        .m_axi_ddr_arlen_o     (ddr_arlen),
        .m_axi_ddr_arsize_o    (ddr_arsize),
        .m_axi_ddr_arburst_o   (ddr_arburst),
        .m_axi_ddr_arlock_o    (ddr_arlock),
        .m_axi_ddr_arcache_o   (ddr_arcache),
        .m_axi_ddr_arprot_o    (ddr_arprot),
        .m_axi_ddr_arqos_o     (ddr_arqos),
        .m_axi_ddr_arvalid_o   (ddr_arvalid),
        .m_axi_ddr_arready_i   (ddr_arready),
        .m_axi_ddr_rid_i       (ddr_rid),
        .m_axi_ddr_rdata_i     (ddr_rdata),
        .m_axi_ddr_rresp_i     (ddr_rresp),
        .m_axi_ddr_rlast_i     (ddr_rlast),
        .m_axi_ddr_rvalid_i    (ddr_rvalid),
        .m_axi_ddr_rready_o    (ddr_rready)
    );

    c2_w15_v58_bd u_bd (
        .sysclk0_300_clk_p     (sysclk0_300_p),
        .sysclk0_300_clk_n     (sysclk0_300_n),
        .c2_sys_clk_clk_p      (c2_sys_clk_p),
        .c2_sys_clk_clk_n      (c2_sys_clk_n),
        .c2_ddr4_act_n         (c2_ddr4_act_n),
        .c2_ddr4_adr           (c2_ddr4_adr),
        .c2_ddr4_ba            (c2_ddr4_ba),
        .c2_ddr4_bg            (c2_ddr4_bg),
        .c2_ddr4_ck_c          (c2_ddr4_ck_c),
        .c2_ddr4_ck_t          (c2_ddr4_ck_t),
        .c2_ddr4_cke           (c2_ddr4_cke),
        .c2_ddr4_cs_n          (c2_ddr4_cs_n),
        .c2_ddr4_dm_n          (c2_ddr4_dm_dbi_n),
        .c2_ddr4_dq            (c2_ddr4_dq),
        .c2_ddr4_dqs_c         (c2_ddr4_dqs_c),
        .c2_ddr4_dqs_t         (c2_ddr4_dqs_t),
        .c2_ddr4_odt           (c2_ddr4_odt),
        .c2_ddr4_reset_n       (c2_ddr4_reset_n),

        .M_AXIL_CTRL_awaddr    (m_axil_awaddr),
        .M_AXIL_CTRL_awprot    (m_axil_awprot),
        .M_AXIL_CTRL_awvalid   (m_axil_awvalid),
        .M_AXIL_CTRL_awready   (m_axil_awready),
        .M_AXIL_CTRL_wdata     (m_axil_wdata),
        .M_AXIL_CTRL_wstrb     (m_axil_wstrb),
        .M_AXIL_CTRL_wvalid    (m_axil_wvalid),
        .M_AXIL_CTRL_wready    (m_axil_wready),
        .M_AXIL_CTRL_bresp     (m_axil_bresp),
        .M_AXIL_CTRL_bvalid    (m_axil_bvalid),
        .M_AXIL_CTRL_bready    (m_axil_bready),
        .M_AXIL_CTRL_araddr    (m_axil_araddr),
        .M_AXIL_CTRL_arprot    (m_axil_arprot),
        .M_AXIL_CTRL_arvalid   (m_axil_arvalid),
        .M_AXIL_CTRL_arready   (m_axil_arready),
        .M_AXIL_CTRL_rdata     (m_axil_rdata),
        .M_AXIL_CTRL_rresp     (m_axil_rresp),
        .M_AXIL_CTRL_rvalid    (m_axil_rvalid),
        .M_AXIL_CTRL_rready    (m_axil_rready),

        .S_AXI_W15_DUT_awid    (ddr_awid),
        .S_AXI_W15_DUT_awaddr  (ddr_awaddr),
        .S_AXI_W15_DUT_awlen   (ddr_awlen),
        .S_AXI_W15_DUT_awsize  (ddr_awsize),
        .S_AXI_W15_DUT_awburst (ddr_awburst),
        .S_AXI_W15_DUT_awlock  (ddr_awlock),
        .S_AXI_W15_DUT_awcache (ddr_awcache),
        .S_AXI_W15_DUT_awprot  (ddr_awprot),
        .S_AXI_W15_DUT_awqos   (ddr_awqos),
        .S_AXI_W15_DUT_awvalid (ddr_awvalid),
        .S_AXI_W15_DUT_awready (ddr_awready),
        .S_AXI_W15_DUT_wdata   (ddr_wdata),
        .S_AXI_W15_DUT_wstrb   (ddr_wstrb),
        .S_AXI_W15_DUT_wlast   (ddr_wlast),
        .S_AXI_W15_DUT_wvalid  (ddr_wvalid),
        .S_AXI_W15_DUT_wready  (ddr_wready),
        .S_AXI_W15_DUT_bid     (ddr_bid),
        .S_AXI_W15_DUT_bresp   (ddr_bresp),
        .S_AXI_W15_DUT_bvalid  (ddr_bvalid),
        .S_AXI_W15_DUT_bready  (ddr_bready),
        .S_AXI_W15_DUT_arid    (ddr_arid),
        .S_AXI_W15_DUT_araddr  (ddr_araddr),
        .S_AXI_W15_DUT_arlen   (ddr_arlen),
        .S_AXI_W15_DUT_arsize  (ddr_arsize),
        .S_AXI_W15_DUT_arburst (ddr_arburst),
        .S_AXI_W15_DUT_arlock  (ddr_arlock),
        .S_AXI_W15_DUT_arcache (ddr_arcache),
        .S_AXI_W15_DUT_arprot  (ddr_arprot),
        .S_AXI_W15_DUT_arqos   (ddr_arqos),
        .S_AXI_W15_DUT_arvalid (ddr_arvalid),
        .S_AXI_W15_DUT_arready (ddr_arready),
        .S_AXI_W15_DUT_rid     (ddr_rid),
        .S_AXI_W15_DUT_rdata   (ddr_rdata),
        .S_AXI_W15_DUT_rresp   (ddr_rresp),
        .S_AXI_W15_DUT_rlast   (ddr_rlast),
        .S_AXI_W15_DUT_rvalid  (ddr_rvalid),
        .S_AXI_W15_DUT_rready  (ddr_rready),

        .clk_raw_out           (clk_raw_w),
        .mmcm_locked_out       (mmcm_locked_w),
        .clk_sys_in            (clk_sys_w),
        .sys_rst_out           (sys_rst_vec_w),
        .c2_cal_done           (c2_cal_done_w)
    );
endmodule
