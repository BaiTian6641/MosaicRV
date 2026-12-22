`timescale 1ns / 1ps
`default_nettype wire

module vcu1525_c2_32b_2400_top (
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
    wire        sys_rst_w = sys_rst_vec_w[0];
    wire        c2_cal_done_w;
    wire        thermal_halt_w, thermal_rst_w, thermal_trip_sticky_w, thermal_irq_w;
    wire        dut_clk_en_w, dut_rst_w;

    wire [31:0] m_axil_awaddr, m_axil_wdata, m_axil_araddr, m_axil_rdata;
    wire [2:0]  m_axil_awprot, m_axil_arprot;
    wire [3:0]  m_axil_wstrb;
    wire [1:0]  m_axil_bresp, m_axil_rresp;
    wire        m_axil_awvalid, m_axil_awready, m_axil_wvalid, m_axil_wready;
    wire        m_axil_bvalid, m_axil_bready, m_axil_arvalid, m_axil_arready;
    wire        m_axil_rvalid, m_axil_rready;

    BUFGCE u_bufgce_sys (.I(clk_raw_w), .CE(1'b1),         .O(clk_sys_w));
    BUFGCE u_bufgce_dut (.I(clk_raw_w), .CE(dut_clk_en_w),   .O(clk_dut_gated_w));

    reg [25:0] hb_cnt = 26'd0;
    always @(posedge clk_dut_gated_w) begin
        if (dut_rst_w) hb_cnt <= 26'd0;
        else           hb_cnt <= hb_cnt + 26'd1;
    end
    assign gpio_led[0] = hb_cnt[25];
    assign gpio_led[1] = c2_cal_done_w;
    assign gpio_led[2] = thermal_trip_sticky_w | thermal_halt_w;

    u200_sysmon_guard u_sysmon_guard (
        .clk_i                 (clk_sys_w),
        .rst_i                 (sys_rst_w),
        .pcie_lnk_up_i         (1'b0),
        .ddr4_calib_done_i     (c2_cal_done_w),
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

    c2_32b_2400_bd u_bd (
        .sysclk0_300_clk_p   (sysclk0_300_p),
        .sysclk0_300_clk_n   (sysclk0_300_n),
        .c2_sys_clk_clk_p    (c2_sys_clk_p),
        .c2_sys_clk_clk_n    (c2_sys_clk_n),
        .c2_ddr4_act_n       (c2_ddr4_act_n),
        .c2_ddr4_adr         (c2_ddr4_adr),
        .c2_ddr4_ba          (c2_ddr4_ba),
        .c2_ddr4_bg          (c2_ddr4_bg),
        .c2_ddr4_ck_c        (c2_ddr4_ck_c),
        .c2_ddr4_ck_t        (c2_ddr4_ck_t),
        .c2_ddr4_cke         (c2_ddr4_cke),
        .c2_ddr4_cs_n        (c2_ddr4_cs_n),
        .c2_ddr4_dm_n        (c2_ddr4_dm_dbi_n),
        .c2_ddr4_dq          (c2_ddr4_dq),
        .c2_ddr4_dqs_c       (c2_ddr4_dqs_c),
        .c2_ddr4_dqs_t       (c2_ddr4_dqs_t),
        .c2_ddr4_odt         (c2_ddr4_odt),
        .c2_ddr4_reset_n     (c2_ddr4_reset_n),
        .M_AXIL_CTRL_awaddr  (m_axil_awaddr),
        .M_AXIL_CTRL_awprot  (m_axil_awprot),
        .M_AXIL_CTRL_awvalid (m_axil_awvalid),
        .M_AXIL_CTRL_awready (m_axil_awready),
        .M_AXIL_CTRL_wdata   (m_axil_wdata),
        .M_AXIL_CTRL_wstrb   (m_axil_wstrb),
        .M_AXIL_CTRL_wvalid  (m_axil_wvalid),
        .M_AXIL_CTRL_wready  (m_axil_wready),
        .M_AXIL_CTRL_bresp   (m_axil_bresp),
        .M_AXIL_CTRL_bvalid  (m_axil_bvalid),
        .M_AXIL_CTRL_bready  (m_axil_bready),
        .M_AXIL_CTRL_araddr  (m_axil_araddr),
        .M_AXIL_CTRL_arprot  (m_axil_arprot),
        .M_AXIL_CTRL_arvalid (m_axil_arvalid),
        .M_AXIL_CTRL_arready (m_axil_arready),
        .M_AXIL_CTRL_rdata   (m_axil_rdata),
        .M_AXIL_CTRL_rresp   (m_axil_rresp),
        .M_AXIL_CTRL_rvalid  (m_axil_rvalid),
        .M_AXIL_CTRL_rready  (m_axil_rready),
        .clk_raw_out         (clk_raw_w),
        .mmcm_locked_out     (mmcm_locked_w),
        .clk_sys_in          (clk_sys_w),
        .sys_rst_out         (sys_rst_vec_w),
        .c2_cal_done         (c2_cal_done_w)
    );
endmodule
