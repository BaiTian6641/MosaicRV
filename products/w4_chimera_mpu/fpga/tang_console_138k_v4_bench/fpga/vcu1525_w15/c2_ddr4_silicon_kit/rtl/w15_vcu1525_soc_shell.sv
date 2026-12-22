// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// w15_vcu1525_soc_shell.sv -- Synthesizable Lake Wingra W1.5 v5.8 SoC Shell
// for Xilinx VCU1525 (`xcvu9p-fsgd2104-2L-e`) + Verified `C2` 4 GiB @ 2400 MT/s
// DDR4 + JTAG-AXI Control BAR + Mandatory `SYSMONE4` Telemetry Integration.
//
// Zero edits to canonical Lake Wingra v5.8 RTL (`feat/w15-v5.8-edge-hyperpio-linux @ 593067ba`).
// Zero Xilinx primitives inside this file -> 100% Verilator `-Wall` clean and
// cycle-accurately verified BEFORE Vivado 2026.2 synthesis & PnR!
// ============================================================================

`ifndef W15_VCU1525_SOC_SHELL_SV_
`define W15_VCU1525_SOC_SHELL_SV_

`default_nettype none

// ============================================================================
// 1. 32-Bit AXI4-Lite Control BAR Splitter
//    M0 (`0x0000..0x003C`): w15_sysmon_guard
//    M1 (`0x0040..0xFFFF`): W1.5 SoC Control/Status/PMU + 8 KiB UART Capture BRAM
// ============================================================================
module w15_vcu1525_axil_split (
    input  logic        clk_i,
    input  logic        rst_i,

    input  logic [31:0] s_axil_awaddr_i,
    input  logic        s_axil_awvalid_i,
    output logic        s_axil_awready_o,
    input  logic [31:0] s_axil_wdata_i,
    input  logic [3:0]  s_axil_wstrb_i,
    input  logic        s_axil_wvalid_i,
    output logic        s_axil_wready_o,
    output logic [1:0]  s_axil_bresp_o,
    output logic        s_axil_bvalid_o,
    input  logic        s_axil_bready_i,

    input  logic [31:0] s_axil_araddr_i,
    input  logic        s_axil_arvalid_i,
    output logic        s_axil_arready_o,
    output logic [31:0] s_axil_rdata_o,
    output logic [1:0]  s_axil_rresp_o,
    output logic        s_axil_rvalid_o,
    input  logic        s_axil_rready_i,

    // Master 0: w15_sysmon_guard (0x0000..0x003C)
    output logic [31:0] m0_axil_awaddr_o,
    output logic        m0_axil_awvalid_o,
    input  logic        m0_axil_awready_i,
    output logic [31:0] m0_axil_wdata_o,
    output logic [3:0]  m0_axil_wstrb_o,
    output logic        m0_axil_wvalid_o,
    input  logic        m0_axil_wready_i,
    input  logic [1:0]  m0_axil_bresp_i,
    input  logic        m0_axil_bvalid_i,
    output logic        m0_axil_bready_o,

    output logic [31:0] m0_axil_araddr_o,
    output logic        m0_axil_arvalid_o,
    input  logic        m0_axil_arready_i,
    input  logic [31:0] m0_axil_rdata_i,
    input  logic [1:0]  m0_axil_rresp_i,
    input  logic        m0_axil_rvalid_i,
    output logic        m0_axil_rready_o,

    // Master 1: W1.5 SoC Control BAR + 8 KiB UART Capture BRAM (0x0040..0xFFFF)
    output logic [31:0] m1_axil_awaddr_o,
    output logic        m1_axil_awvalid_o,
    input  logic        m1_axil_awready_i,
    output logic [31:0] m1_axil_wdata_o,
    output logic [3:0]  m1_axil_wstrb_o,
    output logic        m1_axil_wvalid_o,
    input  logic        m1_axil_wready_i,
    input  logic [1:0]  m1_axil_bresp_i,
    input  logic        m1_axil_bvalid_i,
    output logic        m1_axil_bready_o,

    output logic [31:0] m1_axil_araddr_o,
    output logic        m1_axil_arvalid_o,
    input  logic        m1_axil_arready_i,
    input  logic [31:0] m1_axil_rdata_i,
    input  logic [1:0]  m1_axil_rresp_i,
    input  logic        m1_axil_rvalid_i,
    output logic        m1_axil_rready_o
);

  typedef enum logic [1:0] {
    AXW_IDLE = 2'd0,
    AXW_FWD  = 2'd1,
    AXW_B    = 2'd2
  } axw_state_e;

  axw_state_e  w_state_q;
  logic        w_aw_seen_q, w_w_seen_q;
  logic [31:0] w_addr_q, w_data_q;
  logic [3:0]  w_strb_q;
  logic        w_sel_m1_q;
  logic        w_m_aw_pend_q, w_m_w_pend_q;
  logic [1:0]  w_bresp_q;

  assign s_axil_awready_o = (w_state_q == AXW_IDLE) && !w_aw_seen_q;
  assign s_axil_wready_o  = (w_state_q == AXW_IDLE) && !w_w_seen_q;

  wire w_aw_now_c = w_aw_seen_q || (s_axil_awvalid_i && s_axil_awready_o);
  wire w_w_now_c  = w_w_seen_q  || (s_axil_wvalid_i  && s_axil_wready_o);
  wire [31:0] w_addr_eff_c = w_aw_seen_q ? w_addr_q : s_axil_awaddr_i;
  wire [31:0] w_data_eff_c = w_w_seen_q  ? w_data_q : s_axil_wdata_i;
  wire [3:0]  w_strb_eff_c = w_w_seen_q  ? w_strb_q : s_axil_wstrb_i;
  wire w_is_m1_c  = (w_addr_eff_c[15:6] != 10'd0);

  assign m0_axil_awaddr_o  = w_addr_q;
  assign m0_axil_awvalid_o = (w_state_q == AXW_FWD) && !w_sel_m1_q && w_m_aw_pend_q;
  assign m0_axil_wdata_o   = w_data_q;
  assign m0_axil_wstrb_o   = w_strb_q;
  assign m0_axil_wvalid_o  = (w_state_q == AXW_FWD) && !w_sel_m1_q && w_m_w_pend_q;
  assign m0_axil_bready_o  = (w_state_q == AXW_FWD) && !w_sel_m1_q && !w_m_aw_pend_q && !w_m_w_pend_q;

  assign m1_axil_awaddr_o  = w_addr_q;
  assign m1_axil_awvalid_o = (w_state_q == AXW_FWD) &&  w_sel_m1_q && w_m_aw_pend_q;
  assign m1_axil_wdata_o   = w_data_q;
  assign m1_axil_wstrb_o   = w_strb_q;
  assign m1_axil_wvalid_o  = (w_state_q == AXW_FWD) &&  w_sel_m1_q && w_m_w_pend_q;
  assign m1_axil_bready_o  = (w_state_q == AXW_FWD) &&  w_sel_m1_q && !w_m_aw_pend_q && !w_m_w_pend_q;

  assign s_axil_bvalid_o   = (w_state_q == AXW_B);
  assign s_axil_bresp_o    = w_bresp_q;

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      w_state_q     <= AXW_IDLE;
      w_aw_seen_q   <= 1'b0;
      w_w_seen_q    <= 1'b0;
      w_addr_q      <= 32'd0;
      w_data_q      <= 32'd0;
      w_strb_q      <= 4'd0;
      w_sel_m1_q    <= 1'b0;
      w_m_aw_pend_q <= 1'b0;
      w_m_w_pend_q  <= 1'b0;
      w_bresp_q     <= 2'b00;
    end else begin
      unique case (w_state_q)
        AXW_IDLE: begin
          if (s_axil_awvalid_i && s_axil_awready_o) begin
            w_aw_seen_q <= 1'b1;
            w_addr_q    <= s_axil_awaddr_i;
          end
          if (s_axil_wvalid_i && s_axil_wready_o) begin
            w_w_seen_q <= 1'b1;
            w_data_q   <= s_axil_wdata_i;
            w_strb_q   <= s_axil_wstrb_i;
          end
          if (w_aw_now_c && w_w_now_c) begin
            w_aw_seen_q   <= 1'b0;
            w_w_seen_q    <= 1'b0;
            w_addr_q      <= w_addr_eff_c;
            w_data_q      <= w_data_eff_c;
            w_strb_q      <= w_strb_eff_c;
            w_sel_m1_q    <= w_is_m1_c;
            w_m_aw_pend_q <= 1'b1;
            w_m_w_pend_q  <= 1'b1;
            w_state_q     <= AXW_FWD;
          end
        end
        AXW_FWD: begin
          if (!w_sel_m1_q) begin
            if (w_m_aw_pend_q && m0_axil_awready_i) w_m_aw_pend_q <= 1'b0;
            if (w_m_w_pend_q  && m0_axil_wready_i)  w_m_w_pend_q  <= 1'b0;
            if (!w_m_aw_pend_q && !w_m_w_pend_q && m0_axil_bvalid_i) begin
              w_bresp_q <= m0_axil_bresp_i;
              w_state_q <= AXW_B;
            end
          end else begin
            if (w_m_aw_pend_q && m1_axil_awready_i) w_m_aw_pend_q <= 1'b0;
            if (w_m_w_pend_q  && m1_axil_wready_i)  w_m_w_pend_q  <= 1'b0;
            if (!w_m_aw_pend_q && !w_m_w_pend_q && m1_axil_bvalid_i) begin
              w_bresp_q <= m1_axil_bresp_i;
              w_state_q <= AXW_B;
            end
          end
        end
        AXW_B: begin
          if (s_axil_bready_i) w_state_q <= AXW_IDLE;
        end
        default: w_state_q <= AXW_IDLE;
      endcase
    end
  end

  typedef enum logic [1:0] {
    AXR_IDLE = 2'd0,
    AXR_AR   = 2'd1,
    AXR_R    = 2'd2,
    AXR_RET  = 2'd3
  } axr_state_e;

  axr_state_e  r_state_q;
  logic [31:0] r_addr_q, r_data_q;
  logic [1:0]  r_resp_q;
  logic        r_sel_m1_q;

  assign s_axil_arready_o  = (r_state_q == AXR_IDLE);
  assign m0_axil_araddr_o  = r_addr_q;
  assign m0_axil_arvalid_o = (r_state_q == AXR_AR) && !r_sel_m1_q;
  assign m0_axil_rready_o  = (r_state_q == AXR_R)  && !r_sel_m1_q;
  assign m1_axil_araddr_o  = r_addr_q;
  assign m1_axil_arvalid_o = (r_state_q == AXR_AR) &&  r_sel_m1_q;
  assign m1_axil_rready_o  = (r_state_q == AXR_R)  &&  r_sel_m1_q;
  assign s_axil_rvalid_o   = (r_state_q == AXR_RET);
  assign s_axil_rdata_o    = r_data_q;
  assign s_axil_rresp_o    = r_resp_q;

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      r_state_q  <= AXR_IDLE;
      r_addr_q   <= 32'd0;
      r_data_q   <= 32'd0;
      r_resp_q   <= 2'b00;
      r_sel_m1_q <= 1'b0;
    end else begin
      unique case (r_state_q)
        AXR_IDLE: begin
          if (s_axil_arvalid_i) begin
            r_addr_q   <= s_axil_araddr_i;
            r_sel_m1_q <= (s_axil_araddr_i[15:6] != 10'd0);
            r_state_q  <= AXR_AR;
          end
        end
        AXR_AR: begin
          if ((!r_sel_m1_q && m0_axil_arready_i) || (r_sel_m1_q && m1_axil_arready_i)) begin
            r_state_q <= AXR_R;
          end
        end
        AXR_R: begin
          if (!r_sel_m1_q && m0_axil_rvalid_i) begin
            r_data_q  <= m0_axil_rdata_i;
            r_resp_q  <= m0_axil_rresp_i;
            r_state_q <= AXR_RET;
          end else if (r_sel_m1_q && m1_axil_rvalid_i) begin
            r_data_q  <= m1_axil_rdata_i;
            r_resp_q  <= m1_axil_rresp_i;
            r_state_q <= AXR_RET;
          end
        end
        AXR_RET: begin
          if (s_axil_rready_i) r_state_q <= AXR_IDLE;
        end
        default: r_state_q <= AXR_IDLE;
      endcase
    end
  end

endmodule : w15_vcu1525_axil_split

// ============================================================================
// 2. Stage-0 BootROM (`0x8000_0000..0x8000_3FFF`, 16 KiB Dual-Port BRAM)
//    Word 0 (`0x8000_0000`) is hardwired to:
//      0x8000_0000: lui t0, 0x40000  (32'h4000_02B7)
//      0x8000_0004: jr  t0           (32'h0002_8067)
//    so every reset immediately jumps cleanly to `0x4000_0000` in real C2 DDR4!
//    Words 1..2047 (`0x8000_0008..0x8000_3FFF`) are full R/W BRAM.
// ============================================================================
module w15_vcu1525_bootrom (
    input  logic        clk_i,
    input  logic        rst_i,

    input  logic        ifetch_en_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [31:0] ifetch_adr_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [63:0] ifetch_dat_o,

    input  logic        wb_cyc_i,
    input  logic        wb_stb_i,
    input  logic        wb_we_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [31:0] wb_adr_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [63:0] wb_dat_i,
    input  logic [7:0]  wb_sel_i,
    output logic        wb_stall_o,
    output logic        wb_ack_o,
    output logic        wb_err_o,
    output logic [63:0] wb_dat_o
);

  localparam logic [63:0] BOOT_TRAMP_W0 = 64'h0002_8067_4000_02B7; // lui t0,0x40000; jr t0

  wire [10:0] if_idx_c  = ifetch_adr_i[13:3];
  wire [10:0] wb_idx_c  = wb_adr_i[13:3];
  wire        req_c     = wb_cyc_i && wb_stb_i;
  wire        wr_ok_c   = req_c && wb_we_i && (wb_idx_c != 11'd0);

  logic [63:0] if_ram_q, wb_ram_q;
  logic        if_is_w0_q, wb_is_w0_q, ack_q;

  genvar b;
  generate
    for (b = 0; b < 8; b = b + 1) begin : g_byte
      (* ram_style = "block" *) logic [7:0] mem_q [0:2047];
      always @(posedge clk_i) begin
        if (ifetch_en_i) begin
          if_ram_q[b*8 +: 8] <= mem_q[if_idx_c];
        end
      end
      always @(posedge clk_i) begin
        if (req_c) begin
          if (wr_ok_c && wb_sel_i[b]) begin
            mem_q[wb_idx_c]    <= wb_dat_i[b*8 +: 8];
            wb_ram_q[b*8 +: 8] <= wb_dat_i[b*8 +: 8];
          end else begin
            wb_ram_q[b*8 +: 8] <= mem_q[wb_idx_c];
          end
        end
      end
    end
  endgenerate

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      if_is_w0_q <= 1'b1;
      wb_is_w0_q <= 1'b0;
      ack_q      <= 1'b0;
    end else begin
      if (ifetch_en_i) if_is_w0_q <= (if_idx_c == 11'd0);
      ack_q <= req_c;
      if (req_c) wb_is_w0_q <= (wb_idx_c == 11'd0);
    end
  end

  assign ifetch_dat_o = if_is_w0_q ? BOOT_TRAMP_W0 : if_ram_q;
  assign wb_stall_o   = 1'b0;
  assign wb_ack_o     = ack_q;
  assign wb_err_o     = 1'b0;
  assign wb_dat_o     = wb_is_w0_q ? BOOT_TRAMP_W0 : wb_ram_q;

endmodule : w15_vcu1525_bootrom

// ============================================================================
// 3. Quiesce-Safe Native 256-Bit L2 -> AXI4 Master Bridge (`S_AXI_W15_DUT`)
//    Maps `tang_l2_cache_64k` 32B requests (`0x4000_0000..0x7FFF_FFFF`) 1-to-1
//    into `C2` 4 GiB @ 2400 MT/s DDR4 (`0x0000_0000..0x3FFF_FFE0`, zero narrow bursts!).
// ============================================================================
module w15_l2_to_axi4_256 (
    input  logic         clk_i,
    input  logic         sys_rst_i,
    input  logic         dut_rst_i,
    input  logic         quiesce_req_i,
    input  logic         clear_ctrs_i,
    input  logic         ddr4_calib_done_i,

    output logic         axi_idle_o,
    output logic [31:0]  ddr_rd_cnt_o,
    output logic [31:0]  ddr_wr_cnt_o,
    output logic [31:0]  axi_rd_err_o,
    output logic [31:0]  axi_wr_err_o,

    // Upstream 256-bit interface from `tang_l2_cache_64k`
    input  logic         mem_req_valid_i,
    output logic         mem_req_ready_o,
    input  logic         mem_req_we_i,
    input  logic [24:0]  mem_req_addr32_i,
    input  logic [255:0] mem_req_wdata_i,
    input  logic [31:0]  mem_req_wstrb_i,
    output logic         mem_rsp_valid_o,
    output logic [255:0] mem_rsp_rdata_o,

    // Downstream 256-bit AXI4 Master -> Vivado BD `S_AXI_W15_DUT`
    output logic [1:0]   m_axi_awid_o,
    output logic [31:0]  m_axi_awaddr_o,
    output logic [7:0]   m_axi_awlen_o,
    output logic [2:0]   m_axi_awsize_o,
    output logic [1:0]   m_axi_awburst_o,
    output logic         m_axi_awlock_o,
    output logic [3:0]   m_axi_awcache_o,
    output logic [2:0]   m_axi_awprot_o,
    output logic [3:0]   m_axi_awqos_o,
    output logic         m_axi_awvalid_o,
    input  logic         m_axi_awready_i,
    output logic [255:0] m_axi_wdata_o,
    output logic [31:0]  m_axi_wstrb_o,
    output logic         m_axi_wlast_o,
    output logic         m_axi_wvalid_o,
    input  logic         m_axi_wready_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [1:0]   m_axi_bid_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [1:0]   m_axi_bresp_i,
    input  logic         m_axi_bvalid_i,
    output logic         m_axi_bready_o,

    output logic [1:0]   m_axi_arid_o,
    output logic [31:0]  m_axi_araddr_o,
    output logic [7:0]   m_axi_arlen_o,
    output logic [2:0]   m_axi_arsize_o,
    output logic [1:0]   m_axi_arburst_o,
    output logic         m_axi_arlock_o,
    output logic [3:0]   m_axi_arcache_o,
    output logic [2:0]   m_axi_arprot_o,
    output logic [3:0]   m_axi_arqos_o,
    output logic         m_axi_arvalid_o,
    input  logic         m_axi_arready_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [1:0]   m_axi_rid_i,
    input  logic         m_axi_rlast_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [255:0] m_axi_rdata_i,
    input  logic [1:0]   m_axi_rresp_i,
    input  logic         m_axi_rvalid_i,
    output logic         m_axi_rready_o
);

  typedef enum logic [1:0] {
    AX_IDLE = 2'd0,
    AX_WR   = 2'd1,
    AX_RD   = 2'd2
  } ax_st_e;

  ax_st_e       st_q;
  logic [31:0]  addr_q;
  logic [255:0] wdata_q;
  logic [31:0]  wstrb_q;
  logic         aw_pend_q, w_pend_q, ar_pend_q;
  logic         rsp_valid_q;
  logic [255:0] rsp_rdata_q;
  logic [31:0]  rd_cnt_q, wr_cnt_q, rd_err_q, wr_err_q;

  assign axi_idle_o      = (st_q == AX_IDLE);
  assign mem_req_ready_o = (st_q == AX_IDLE) && !quiesce_req_i && !dut_rst_i && ddr4_calib_done_i && !rsp_valid_q;
  assign mem_rsp_valid_o = rsp_valid_q && !dut_rst_i;
  assign mem_rsp_rdata_o = rsp_rdata_q;

  assign m_axi_awid_o    = 2'd0;
  assign m_axi_awaddr_o  = addr_q;
  assign m_axi_awlen_o   = 8'd0;
  assign m_axi_awsize_o  = 3'd5; // 32 bytes (full 256-bit bus width, zero narrow bursts!)
  assign m_axi_awburst_o = 2'b01;
  assign m_axi_awlock_o  = 1'b0;
  assign m_axi_awcache_o = 4'b0011;
  assign m_axi_awprot_o  = 3'b000;
  assign m_axi_awqos_o   = 4'd0;
  assign m_axi_awvalid_o = (st_q == AX_WR) && aw_pend_q;

  assign m_axi_wdata_o   = wdata_q;
  assign m_axi_wstrb_o   = wstrb_q;
  assign m_axi_wlast_o   = 1'b1;
  assign m_axi_wvalid_o  = (st_q == AX_WR) && w_pend_q;
  assign m_axi_bready_o  = (st_q == AX_WR) && !aw_pend_q && !w_pend_q;

  assign m_axi_arid_o    = 2'd0;
  assign m_axi_araddr_o  = addr_q;
  assign m_axi_arlen_o   = 8'd0;
  assign m_axi_arsize_o  = 3'd5; // 32 bytes
  assign m_axi_arburst_o = 2'b01;
  assign m_axi_arlock_o  = 1'b0;
  assign m_axi_arcache_o = 4'b0011;
  assign m_axi_arprot_o  = 3'b000;
  assign m_axi_arqos_o   = 4'd0;
  assign m_axi_arvalid_o = (st_q == AX_RD) && ar_pend_q;
  assign m_axi_rready_o  = (st_q == AX_RD) && !ar_pend_q;

  assign ddr_rd_cnt_o = rd_cnt_q;
  assign ddr_wr_cnt_o = wr_cnt_q;
  assign axi_rd_err_o = rd_err_q;
  assign axi_wr_err_o = wr_err_q;

  always_ff @(posedge clk_i) begin
    if (sys_rst_i) begin
      st_q        <= AX_IDLE;
      addr_q      <= 32'd0;
      wdata_q     <= 256'd0;
      wstrb_q     <= 32'd0;
      aw_pend_q   <= 1'b0;
      w_pend_q    <= 1'b0;
      ar_pend_q   <= 1'b0;
      rsp_valid_q <= 1'b0;
      rsp_rdata_q <= 256'd0;
      rd_cnt_q    <= 32'd0;
      wr_cnt_q    <= 32'd0;
      rd_err_q    <= 32'd0;
      wr_err_q    <= 32'd0;
    end else begin
      rsp_valid_q <= 1'b0;
      if (clear_ctrs_i) begin
        rd_cnt_q <= 32'd0;
        wr_cnt_q <= 32'd0;
        rd_err_q <= 32'd0;
        wr_err_q <= 32'd0;
      end

      unique case (st_q)
        AX_IDLE: begin
          if (mem_req_valid_i && mem_req_ready_o) begin
            addr_q  <= {2'b00, mem_req_addr32_i, 5'b00000};
            wdata_q <= mem_req_wdata_i;
            wstrb_q <= mem_req_wstrb_i;
            if (mem_req_we_i) begin
              aw_pend_q <= 1'b1;
              w_pend_q  <= 1'b1;
              st_q      <= AX_WR;
            end else begin
              ar_pend_q <= 1'b1;
              st_q      <= AX_RD;
            end
          end
        end
        AX_WR: begin
          if (aw_pend_q && m_axi_awready_i) aw_pend_q <= 1'b0;
          if (w_pend_q  && m_axi_wready_i)  w_pend_q  <= 1'b0;
          if (!aw_pend_q && !w_pend_q && m_axi_bvalid_i) begin
            wr_cnt_q    <= wr_cnt_q + 32'd1;
            if (m_axi_bresp_i != 2'b00) wr_err_q <= wr_err_q + 32'd1;
            rsp_valid_q <= !dut_rst_i;
            rsp_rdata_q <= 256'd0;
            st_q        <= AX_IDLE;
          end
        end
        AX_RD: begin
          if (ar_pend_q && m_axi_arready_i) ar_pend_q <= 1'b0;
          if (!ar_pend_q && m_axi_rvalid_i) begin
            rd_cnt_q    <= rd_cnt_q + 32'd1;
            if (m_axi_rresp_i != 2'b00) rd_err_q <= rd_err_q + 32'd1;
            rsp_valid_q <= !dut_rst_i;
            rsp_rdata_q <= m_axi_rdata_i;
            st_q        <= AX_IDLE;
          end
        end
        default: st_q <= AX_IDLE;
      endcase
    end
  end

endmodule : w15_l2_to_axi4_256

// ============================================================================
// 4. Synthesizable HyperPIO v2.1 Wire-Level Loopback & Protocol Verifier
//    Software-controlled via SoC MMIO `0x1005_0118` (`mode_i[2:0]`):
//      0 = Idle (`ui_in=0x10`, `uio_in=0xFF`)
//      1 = 10BASE-T Wire Monitor on `uo_out[4:3]` (Clause 14 NLP + 576b
//          Manchester + 0-jitter + 16-clk TP_IDL + HW IEEE 802.3 CRC-32 FCS)
//      2 = Open-Drain I2C Target + 37-Cycle SCL Clock-Stretch Responder on
//          `uio[1:0]` (checks `(uio_oe & uio_out) == 0` every cycle, ACKs
//          `0xA0`/`0x5C`/`0xA1`, drives `0xE7` on Sr-Read, NACKs `0xEE`)
//      3 = Full-Duplex UART Pin Loopback (`ui_in[4] <= uo_out[5]` + 20-clk/bit
//          wire monitor capturing transmitted byte count & last 4 bytes)
// ============================================================================
module w15_hpio_wire_bench (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        cfg_wr_i,
    input  logic [2:0]  mode_i,

    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [7:0]  hpio_uo_out_i,
    input  logic [7:0]  hpio_uio_out_i,
    input  logic [7:0]  hpio_uio_oe_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [7:0]  hpio_ui_in_o,
    output logic [7:0]  hpio_uio_in_o,

    output logic [63:0] stat0_o,
    output logic [63:0] stat1_o,
    output logic [31:0] eth_fcs_o,
    output logic [31:0] i2c_rx32_o,
    output logic [31:0] uart_echo32_o
);

  // ---- Mode 1: 10BASE-T Manchester + NLP + TP_IDL + Streaming IEEE CRC-32 ----
  logic        eth_in_burst_q;
  logic [1:0]  eth_burst_idx_q;
  logic [15:0] eth_burst_clks_q;
  logic [7:0]  eth_nlp_len_q;
  logic        eth_nlp_ok_q;
  logic        eth_nlp_all01_q;
  logic [2:0]  eth_sub_q;
  logic [1:0]  eth_first_half_q;
  logic [15:0] eth_bits_q;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [7:0]  eth_cur_byte_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [6:0]  eth_byte_idx_q;
  logic        eth_pre_ok_q;
  logic [31:0] eth_crc_q;
  logic [31:0] eth_rx_fcs_q;
  logic [15:0] eth_jitter_errs_q;
  logic [7:0]  eth_tpidl_len_q;
  logic        eth_tpidl_ok_q;
  logic        eth_frame_ok_q;

  wire [1:0] eth_td_c = hpio_uo_out_i[4:3];

  // ---- Mode 2: I2C Open-Drain + 37-Cycle SCL Clock-Stretch Target FSM ----
  typedef enum logic [3:0] {
    I2C_WAIT_START      = 4'd0,
    I2C_WAIT_FIRST_FALL = 4'd1,
    I2C_RX_WAIT_RISE    = 4'd2,
    I2C_RX_WAIT_FALL    = 4'd3,
    I2C_STRETCH_HOLD    = 4'd4,
    I2C_ACK_WAIT_RISE   = 4'd5,
    I2C_ACK_WAIT_FALL   = 4'd6,
    I2C_TX_WAIT_RISE    = 4'd7,
    I2C_TX_WAIT_FALL    = 4'd8,
    I2C_MNACK_WAIT_RISE = 4'd9,
    I2C_MNACK_WAIT_FALL = 4'd10,
    I2C_DONE            = 4'd11
  } i2c_st_e;

  i2c_st_e     i2c_st_q;
  logic [2:0]  i2c_phase_q;
  logic [3:0]  i2c_bit_q;
  logic [5:0]  i2c_stretch_rem_q;
  logic [7:0]  i2c_cur_byte_q;
  logic        i2c_prev_sda_q, i2c_prev_scl_q;
  logic        i2c_tgt_sda_low_q, i2c_tgt_scl_low_q;
  logic [15:0] i2c_od_viols_q;
  logic [15:0] i2c_stretch_cnt_q;
  logic [31:0] i2c_rx32_q;
  logic [7:0]  i2c_rx_cnt_q;
  logic        i2c_mnack_seen_q;

  localparam logic [7:0] I2C_READ_DATA = 8'hE7;

  wire i2c_m_sda_low_c = hpio_uio_oe_i[0] && !hpio_uio_out_i[0];
  wire i2c_m_scl_low_c = hpio_uio_oe_i[1] && !hpio_uio_out_i[1];
  wire i2c_sda_c       = !(i2c_m_sda_low_c || i2c_tgt_sda_low_q);
  wire i2c_scl_c       = !(i2c_m_scl_low_c || i2c_tgt_scl_low_q);
  wire i2c_scl_rise_c  = !i2c_prev_scl_q &&  i2c_scl_c;
  wire i2c_scl_fall_c  =  i2c_prev_scl_q && !i2c_scl_c;
  wire i2c_start_c     =  i2c_prev_sda_q && !i2c_sda_c && i2c_scl_c;
  wire i2c_od_bad_c    = (hpio_uio_out_i[1:0] != 2'b00) || ((hpio_uio_oe_i[1:0] & hpio_uio_out_i[1:0]) != 2'b00);

  // ---- Mode 3: Full-Duplex Wire-Level UART Loopback & 20-clk/bit Monitor ----
  logic [1:0]  u_rx_st_q;
  logic [4:0]  u_rx_cnt_q;
  logic [2:0]  u_rx_bit_q;
  logic [7:0]  u_rx_cur_q;
  logic        u_rx_prev_q;
  logic [15:0] u_tx_cnt_q;
  logic [31:0] u_echo32_q;

  wire hpio_uart_tx_pin_c = hpio_uo_out_i[5];

  // Combinational Pad Mux driven into `u_hyperpio`
  assign hpio_ui_in_o  = (mode_i == 3'd3) ? {3'b000, hpio_uart_tx_pin_c, 4'b0000} : 8'h10;
  assign hpio_uio_in_o = (mode_i == 3'd2) ? {6'b111111, i2c_scl_c, i2c_sda_c} : 8'hFF;

  always_ff @(posedge clk_i) begin
    if (rst_i || cfg_wr_i) begin
      eth_in_burst_q    <= 1'b0;
      eth_burst_idx_q   <= 2'd0;
      eth_burst_clks_q  <= 16'd0;
      eth_nlp_len_q     <= 8'd0;
      eth_nlp_ok_q      <= 1'b0;
      eth_nlp_all01_q   <= 1'b1;
      eth_sub_q         <= 3'd0;
      eth_first_half_q  <= 2'd0;
      eth_bits_q        <= 16'd0;
      eth_cur_byte_q    <= 8'd0;
      eth_byte_idx_q    <= 7'd0;
      eth_pre_ok_q      <= 1'b1;
      eth_crc_q         <= 32'hFFFF_FFFF;
      eth_rx_fcs_q      <= 32'd0;
      eth_jitter_errs_q <= 16'd0;
      eth_tpidl_len_q   <= 8'd0;
      eth_tpidl_ok_q    <= 1'b1;
      eth_frame_ok_q    <= 1'b0;

      i2c_st_q          <= I2C_WAIT_START;
      i2c_phase_q       <= 3'd0;
      i2c_bit_q         <= 4'd0;
      i2c_stretch_rem_q <= 6'd0;
      i2c_cur_byte_q    <= 8'd0;
      i2c_prev_sda_q    <= 1'b1;
      i2c_prev_scl_q    <= 1'b1;
      i2c_tgt_sda_low_q <= 1'b0;
      i2c_tgt_scl_low_q <= 1'b0;
      i2c_od_viols_q    <= 16'd0;
      i2c_stretch_cnt_q <= 16'd0;
      i2c_rx32_q        <= 32'd0;
      i2c_rx_cnt_q      <= 8'd0;
      i2c_mnack_seen_q  <= 1'b0;

      u_rx_st_q         <= 2'd0;
      u_rx_cnt_q        <= 5'd0;
      u_rx_bit_q        <= 3'd0;
      u_rx_cur_q        <= 8'd0;
      u_rx_prev_q       <= 1'b1;
      u_tx_cnt_q        <= 16'd0;
      u_echo32_q        <= 32'd0;
    end else begin
      // ---- Mode 1: 10BASE-T Wire Decoder ----
      if (mode_i == 3'd1) begin
        if (!eth_in_burst_q) begin
          if (eth_td_c != 2'b00) begin
            eth_in_burst_q   <= 1'b1;
            eth_burst_clks_q <= 16'd1;
            if (eth_burst_idx_q == 2'd0) begin
              eth_nlp_all01_q <= (eth_td_c == 2'b01);
            end else if (eth_burst_idx_q == 2'd1) begin
              eth_sub_q        <= 3'd1;
              eth_first_half_q <= eth_td_c;
              if (eth_td_c != 2'b01 && eth_td_c != 2'b10) begin
                eth_jitter_errs_q <= eth_jitter_errs_q + 16'd1;
              end
            end
          end
        end else begin
          if (eth_td_c != 2'b00) begin
            eth_burst_clks_q <= eth_burst_clks_q + 16'd1;
            if (eth_burst_idx_q == 2'd0) begin
              if (eth_td_c != 2'b01) eth_nlp_all01_q <= 1'b0;
            end else if (eth_burst_idx_q == 2'd1) begin
              if (eth_bits_q < 16'd576) begin
                logic [1:0] exp_sec_v;
                exp_sec_v = (eth_first_half_q == 2'b10) ? 2'b01 : 2'b10;
                if (eth_sub_q == 3'd0) begin
                  eth_first_half_q <= eth_td_c;
                  if (eth_td_c != 2'b01 && eth_td_c != 2'b10) begin
                    eth_jitter_errs_q <= eth_jitter_errs_q + 16'd1;
                  end
                  eth_sub_q <= 3'd1;
                end else if (eth_sub_q == 3'd1 || eth_sub_q == 3'd2) begin
                  if (eth_td_c != eth_first_half_q) eth_jitter_errs_q <= eth_jitter_errs_q + 16'd1;
                  eth_sub_q <= eth_sub_q + 3'd1;
                end else if (eth_sub_q == 3'd3 || eth_sub_q == 3'd4) begin
                  if (eth_td_c != exp_sec_v) eth_jitter_errs_q <= eth_jitter_errs_q + 16'd1;
                  eth_sub_q <= eth_sub_q + 3'd1;
                end else begin
                  // sub_q == 5: complete 1 Manchester bit!
                  logic dec_bit_v;
                  logic [7:0] next_byte_v;
                  if (eth_td_c != exp_sec_v) eth_jitter_errs_q <= eth_jitter_errs_q + 16'd1;
                  dec_bit_v   = (eth_first_half_q == 2'b10) ? 1'b1 : 1'b0;
                  next_byte_v = {dec_bit_v, eth_cur_byte_q[7:1]};
                  eth_cur_byte_q <= next_byte_v;
                  eth_sub_q      <= 3'd0;
                  eth_bits_q     <= eth_bits_q + 16'd1;

                  // Streaming IEEE 802.3 CRC-32 across 60B ARP payload (bits 64..543)
                  if (eth_bits_q >= 16'd64 && eth_bits_q < 16'd544) begin
                    if (eth_crc_q[0] ^ dec_bit_v)
                      eth_crc_q <= (eth_crc_q >> 1) ^ 32'hEDB8_8320;
                    else
                      eth_crc_q <= (eth_crc_q >> 1);
                  end

                  // On 8th bit of each byte (bits_q[2:0] == 3'd7)
                  if (eth_bits_q[2:0] == 3'd7) begin
                    if (eth_byte_idx_q < 7'd7) begin
                      if (next_byte_v != 8'h55) eth_pre_ok_q <= 1'b0;
                    end else if (eth_byte_idx_q == 7'd7) begin
                      if (next_byte_v != 8'hD5) eth_pre_ok_q <= 1'b0;
                    end else if (eth_byte_idx_q >= 7'd68 && eth_byte_idx_q <= 7'd71) begin
                      eth_rx_fcs_q <= {next_byte_v, eth_rx_fcs_q[31:8]};
                    end
                    eth_byte_idx_q <= eth_byte_idx_q + 7'd1;
                  end
                end
              end else begin
                // TP_IDL after 576 bits (expects 16 clocks of 2'b01)
                eth_tpidl_len_q <= eth_tpidl_len_q + 8'd1;
                if (eth_td_c != 2'b01) eth_tpidl_ok_q <= 1'b0;
              end
            end
          end else begin
            // Burst ended (td == 2'b00)
            eth_in_burst_q <= 1'b0;
            if (eth_burst_idx_q == 2'd0) begin
              eth_nlp_len_q <= eth_burst_clks_q[7:0];
              eth_nlp_ok_q  <= eth_nlp_all01_q && (eth_burst_clks_q == 16'd6);
              eth_burst_idx_q <= 2'd1;
            end else if (eth_burst_idx_q == 2'd1) begin
              eth_frame_ok_q <= eth_pre_ok_q && eth_tpidl_ok_q &&
                                (eth_bits_q == 16'd576) &&
                                (eth_tpidl_len_q == 8'd16) &&
                                (eth_jitter_errs_q == 16'd0) &&
                                (eth_rx_fcs_q == ~eth_crc_q);
              eth_burst_idx_q <= 2'd2;
            end
          end
        end
      end

      // ---- Mode 2: I2C Open-Drain Target + 37-Cycle SCL Clock-Stretch ----
      if (mode_i == 3'd2) begin
        if (i2c_od_bad_c && i2c_od_viols_q != 16'hFFFF) begin
          i2c_od_viols_q <= i2c_od_viols_q + 16'd1;
        end
        i2c_prev_sda_q <= i2c_sda_c;
        i2c_prev_scl_q <= i2c_scl_c;

        unique case (i2c_st_q)
          I2C_WAIT_START: begin
            if (i2c_start_c) i2c_st_q <= I2C_WAIT_FIRST_FALL;
          end
          I2C_WAIT_FIRST_FALL: begin
            if (i2c_scl_fall_c) begin
              i2c_bit_q      <= 4'd0;
              i2c_cur_byte_q <= 8'd0;
              i2c_st_q       <= I2C_RX_WAIT_RISE;
            end
          end
          I2C_RX_WAIT_RISE: begin
            if (i2c_scl_rise_c) begin
              i2c_cur_byte_q <= {i2c_cur_byte_q[6:0], i2c_sda_c};
              i2c_st_q       <= I2C_RX_WAIT_FALL;
            end
          end
          I2C_RX_WAIT_FALL: begin
            if (i2c_scl_fall_c) begin
              if (i2c_bit_q == 4'd3 && i2c_phase_q == 3'd1) begin
                // Bit 4 of byte 1 (0x5C): hold SCL low for exact 37 cycles!
                i2c_bit_q         <= 4'd4;
                i2c_tgt_scl_low_q <= 1'b1;
                i2c_stretch_rem_q <= 6'd37;
                i2c_st_q          <= I2C_STRETCH_HOLD;
              end else if (i2c_bit_q < 4'd7) begin
                i2c_bit_q <= i2c_bit_q + 4'd1;
                i2c_st_q  <= I2C_RX_WAIT_RISE;
              end else begin
                i2c_bit_q    <= 4'd8;
                i2c_rx32_q   <= {i2c_cur_byte_q, i2c_rx32_q[31:8]};
                i2c_rx_cnt_q <= i2c_rx_cnt_q + 8'd1;
                i2c_tgt_sda_low_q <= (i2c_phase_q != 3'd4); // ACK phases 0,1,2; NACK phase 4 (0xEE)
                i2c_st_q     <= I2C_ACK_WAIT_RISE;
              end
            end
          end
          I2C_STRETCH_HOLD: begin
            i2c_stretch_cnt_q <= i2c_stretch_cnt_q + 16'd1;
            if (i2c_stretch_rem_q <= 6'd1) begin
              i2c_tgt_scl_low_q <= 1'b0;
              i2c_stretch_rem_q <= 6'd0;
              i2c_st_q          <= I2C_RX_WAIT_RISE;
            end else begin
              i2c_stretch_rem_q <= i2c_stretch_rem_q - 6'd1;
            end
          end
          I2C_ACK_WAIT_RISE: begin
            if (i2c_scl_rise_c) i2c_st_q <= I2C_ACK_WAIT_FALL;
          end
          I2C_ACK_WAIT_FALL: begin
            if (i2c_scl_fall_c) begin
              i2c_tgt_sda_low_q <= 1'b0;
              if (i2c_phase_q == 3'd0) begin
                i2c_phase_q    <= 3'd1;
                i2c_bit_q      <= 4'd0;
                i2c_cur_byte_q <= 8'd0;
                i2c_st_q       <= I2C_RX_WAIT_RISE;
              end else if (i2c_phase_q == 3'd1) begin
                i2c_phase_q <= 3'd2;
                i2c_st_q    <= I2C_WAIT_START; // Wait Repeated-START
              end else if (i2c_phase_q == 3'd2) begin
                i2c_phase_q       <= 3'd3;
                i2c_bit_q         <= 4'd0;
                i2c_tgt_sda_low_q <= !I2C_READ_DATA[7]; // Drive MSB of 0xE7 while SCL is low
                i2c_st_q          <= I2C_TX_WAIT_RISE;
              end else begin
                i2c_st_q <= I2C_DONE;
              end
            end
          end
          I2C_TX_WAIT_RISE: begin
            if (i2c_scl_rise_c) i2c_st_q <= I2C_TX_WAIT_FALL;
          end
          I2C_TX_WAIT_FALL: begin
            if (i2c_scl_fall_c) begin
              if (i2c_bit_q < 4'd7) begin
                logic [2:0] next_b_v;
                next_b_v          = 3'(4'd6 - i2c_bit_q);
                i2c_bit_q         <= i2c_bit_q + 4'd1;
                i2c_tgt_sda_low_q <= !I2C_READ_DATA[next_b_v];
                i2c_st_q          <= I2C_TX_WAIT_RISE;
              end else begin
                i2c_tgt_sda_low_q <= 1'b0;
                i2c_st_q          <= I2C_MNACK_WAIT_RISE;
              end
            end
          end
          I2C_MNACK_WAIT_RISE: begin
            if (i2c_scl_rise_c) begin
              if (i2c_sda_c) i2c_mnack_seen_q <= 1'b1;
              i2c_st_q <= I2C_MNACK_WAIT_FALL;
            end
          end
          I2C_MNACK_WAIT_FALL: begin
            if (i2c_scl_fall_c) begin
              i2c_phase_q <= 3'd4;
              i2c_st_q    <= I2C_WAIT_START;
            end
          end
          default: i2c_st_q <= I2C_DONE;
        endcase
      end

      // ---- Mode 3: HyperPIO UART Wire TX Monitor (20 clks/bit on uo_out[5]) ----
      if (mode_i == 3'd3) begin
        u_rx_prev_q <= hpio_uart_tx_pin_c;
        unique case (u_rx_st_q)
          2'd0: begin
            if (u_rx_prev_q && !hpio_uart_tx_pin_c) begin
              u_rx_st_q  <= 2'd1;
              u_rx_cnt_q <= 5'd10;
            end
          end
          2'd1: begin
            if (u_rx_cnt_q <= 5'd1) begin
              u_rx_st_q  <= !hpio_uart_tx_pin_c ? 2'd2 : 2'd0;
              u_rx_bit_q <= 3'd0;
              u_rx_cnt_q <= 5'd20;
            end else begin
              u_rx_cnt_q <= u_rx_cnt_q - 5'd1;
            end
          end
          2'd2: begin
            if (u_rx_cnt_q <= 5'd1) begin
              u_rx_cur_q <= {hpio_uart_tx_pin_c, u_rx_cur_q[7:1]};
              u_rx_cnt_q <= 5'd20;
              if (u_rx_bit_q == 3'd7) u_rx_st_q <= 2'd3;
              else                    u_rx_bit_q <= u_rx_bit_q + 3'd1;
            end else begin
              u_rx_cnt_q <= u_rx_cnt_q - 5'd1;
            end
          end
          2'd3: begin
            if (u_rx_cnt_q <= 5'd1) begin
              if (hpio_uart_tx_pin_c) begin
                u_tx_cnt_q <= u_tx_cnt_q + 16'd1;
                u_echo32_q <= {u_rx_cur_q, u_echo32_q[31:8]};
              end
              u_rx_st_q <= 2'd0;
            end else begin
              u_rx_cnt_q <= u_rx_cnt_q - 5'd1;
            end
          end
          default: u_rx_st_q <= 2'd0;
        endcase
      end
    end
  end

  always_comb begin
    unique case (mode_i)
      3'd1: begin
        stat0_o = {eth_rx_fcs_q, eth_jitter_errs_q, eth_nlp_len_q,
                   eth_frame_ok_q, eth_nlp_ok_q, eth_pre_ok_q, eth_tpidl_ok_q, 4'd0};
        stat1_o = {~eth_crc_q, eth_bits_q, eth_tpidl_len_q, 1'b0, eth_byte_idx_q};
      end
      3'd2: begin
        stat0_o = {i2c_rx32_q, i2c_stretch_cnt_q, i2c_od_viols_q};
        stat1_o = {48'd0, 7'd0, i2c_mnack_seen_q, i2c_rx_cnt_q};
      end
      3'd3: begin
        stat0_o = {u_echo32_q, 16'd0, u_tx_cnt_q};
        stat1_o = {61'd0, mode_i};
      end
      default: begin
        stat0_o = 64'd0;
        stat1_o = 64'd0;
      end
    endcase
  end

  assign eth_fcs_o     = eth_rx_fcs_q;
  assign i2c_rx32_o    = i2c_rx32_q;
  assign uart_echo32_o = u_echo32_q;

endmodule : w15_hpio_wire_bench

// ============================================================================
// 5. Main Lake Wingra W1.5 v5.8 VCU1525 Real-Silicon SoC Shell
// ============================================================================
module w15_vcu1525_soc_shell #(
    parameter int unsigned CLK_HZ = 25_000_000
) (
    input  logic         clk_sys_i,
    input  logic         clk_dut_i,
    input  logic         sys_rst_i,
    input  logic         dut_ext_rst_i,
    input  logic         ddr4_calib_done_i,
    input  logic         sysmon_therm_trip_i,
    input  logic [15:0]  sysmon_temp_raw_i,
    input  logic [15:0]  sysmon_vccint_raw_i,
    input  logic [15:0]  sysmon_vccaux_raw_i,
    input  logic [15:0]  sysmon_vccbram_raw_i,
    output logic         w15_running_o,

    // Control BAR 32-bit AXI4-Lite Slave (`0x0040..0xFFFF`)
    input  logic [31:0]  s_axil_awaddr_i,
    input  logic         s_axil_awvalid_i,
    output logic         s_axil_awready_o,
    input  logic [31:0]  s_axil_wdata_i,
    input  logic [3:0]   s_axil_wstrb_i,
    input  logic         s_axil_wvalid_i,
    output logic         s_axil_wready_o,
    output logic [1:0]   s_axil_bresp_o,
    output logic         s_axil_bvalid_o,
    input  logic         s_axil_bready_i,

    input  logic [31:0]  s_axil_araddr_i,
    input  logic         s_axil_arvalid_i,
    output logic         s_axil_arready_o,
    output logic [31:0]  s_axil_rdata_o,
    output logic [1:0]   s_axil_rresp_o,
    output logic         s_axil_rvalid_o,
    input  logic         s_axil_rready_i,

    // Native 256-bit AXI4 Master -> Vivado BD `S_AXI_W15_DUT` (`C2` 4 GiB DDR4)
    output logic [1:0]   m_axi_ddr_awid_o,
    output logic [31:0]  m_axi_ddr_awaddr_o,
    output logic [7:0]   m_axi_ddr_awlen_o,
    output logic [2:0]   m_axi_ddr_awsize_o,
    output logic [1:0]   m_axi_ddr_awburst_o,
    output logic         m_axi_ddr_awlock_o,
    output logic [3:0]   m_axi_ddr_awcache_o,
    output logic [2:0]   m_axi_ddr_awprot_o,
    output logic [3:0]   m_axi_ddr_awqos_o,
    output logic         m_axi_ddr_awvalid_o,
    input  logic         m_axi_ddr_awready_i,
    output logic [255:0] m_axi_ddr_wdata_o,
    output logic [31:0]  m_axi_ddr_wstrb_o,
    output logic         m_axi_ddr_wlast_o,
    output logic         m_axi_ddr_wvalid_o,
    input  logic         m_axi_ddr_wready_i,
    input  logic [1:0]   m_axi_ddr_bid_i,
    input  logic [1:0]   m_axi_ddr_bresp_i,
    input  logic         m_axi_ddr_bvalid_i,
    output logic         m_axi_ddr_bready_o,

    output logic [1:0]   m_axi_ddr_arid_o,
    output logic [31:0]  m_axi_ddr_araddr_o,
    output logic [7:0]   m_axi_ddr_arlen_o,
    output logic [2:0]   m_axi_ddr_arsize_o,
    output logic [1:0]   m_axi_ddr_arburst_o,
    output logic         m_axi_ddr_arlock_o,
    output logic [3:0]   m_axi_ddr_arcache_o,
    output logic [2:0]   m_axi_ddr_arprot_o,
    output logic [3:0]   m_axi_ddr_arqos_o,
    output logic         m_axi_ddr_arvalid_o,
    input  logic         m_axi_ddr_arready_i,
    input  logic [1:0]   m_axi_ddr_rid_i,
    input  logic [255:0] m_axi_ddr_rdata_i,
    input  logic [1:0]   m_axi_ddr_rresp_i,
    input  logic         m_axi_ddr_rlast_i,
    input  logic         m_axi_ddr_rvalid_i,
    output logic         m_axi_ddr_rready_o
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
  // 1. Quiesce-Safe Reset Controller (Always-on clk_sys_i)
  // =========================================================================
  logic       ctrl_dut_run_q;
  logic       ctrl_clr_uart_q;
  logic       ctrl_clr_ctrs_q;
  logic       axi_idle_w;
  logic       soc_rst_q;
  logic [3:0] por_cnt_q;

  wire want_run_c = ctrl_dut_run_q && !dut_ext_rst_i && ddr4_calib_done_i;
  wire quiesce_req_c = !want_run_c;

  always_ff @(posedge clk_sys_i) begin
    if (sys_rst_i) begin
      soc_rst_q <= 1'b1;
      por_cnt_q <= 4'd0;
    end else if (!want_run_c) begin
      por_cnt_q <= 4'd0;
      if (axi_idle_w) soc_rst_q <= 1'b1;
    end else begin
      if (por_cnt_q < 4'd12) begin
        por_cnt_q <= por_cnt_q + 4'd1;
        soc_rst_q <= 1'b1;
      end else begin
        soc_rst_q <= 1'b0;
      end
    end
  end

  assign w15_running_o = !soc_rst_q;

  // =========================================================================
  // 2. Canonical Lake Wingra W1.5 v5.8 Core (`mcu_core_top`, UNMODIFIED!)
  // =========================================================================
  logic [63:0] clint_mtime_w;
  logic        clint_msip_w, clint_mtip_w;
  logic        plic_meip_w, plic_seip_w;
  logic        gpio_irq_w, lcd_dma_irq_w, uart16550_irq_w;
  logic        hpio_irq_w, hpio_irq0_w, hpio_irq1_w;
  logic [7:0]  hpio_ext_evt_o_w;
  logic        soft_rst_req_w;

  // M0: CPU I-Side AXI4 Read-Only
  logic        m0_arvalid, m0_arready, m0_rvalid, m0_rready, m0_rlast;
  logic [63:0] m0_araddr, m0_rdata;
  logic [7:0]  m0_arlen;
  logic [1:0]  m0_rresp;

  // M1: CPU D-Side Split-Channel AXI4 + 256b Tile-L0 fill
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

  // M3: External Write-DMA Coherence Injector
  logic        ext_dma_awvalid_w, ext_dma_awready_w;
  logic [63:0] ext_dma_awaddr_w;
  logic        ext_dma_wvalid_w, ext_dma_wready_w;
  logic [63:0] ext_dma_wdata_w;
  logic        ext_dma_bvalid_w;
  logic [1:0]  ext_dma_bresp_w;
  logic [63:0] ext_dma_snoop_invs_w;

  // Port-A Stage-0 BootROM I-Fetch
  logic        cpu_bram_if_en;
  logic [31:0] cpu_bram_if_adr;
  logic [63:0] cpu_bram_if_dat;

  // L0 / L2 / XIP Control & PMUs
  logic        l0_en_q, l0_dtcm_en_q, l0_flash_inv_q, l0_clear_ctrs_q;
  logic [5:0]  ddr_lat_cyc_q;
  logic [3:0]  l0_domain_id_q;
  logic [63:0] l0_pmu_hits_w, l0_pmu_misses_w, l0_pmu_flash_invs_w, l0_pmu_scrubs_w;
  logic        l0_scrub_busy_w;

  logic        l2_en_q, l2_flush_wb_q, l2_clear_ctrs_q;
  logic [3:0]  l2_lat_cyc_q;
  logic        l2_busy_w;
  logic [63:0] l2_pmu_hits_w, l2_pmu_misses_w, l2_pmu_wb_w;
  logic [63:0] l2_pmu_word_txns_w, l2_pmu_ddr_rd_w, l2_pmu_ddr_wr_w;

  logic        xip_clear_ctrs_q, xip_flush_q;
  logic        xip_flush_busy_w;
  logic [63:0] xip_pmu_hits_w, xip_pmu_misses_w, xip_pmu_pref_iss_w, xip_pmu_pref_hits_w;
  logic [63:0] xip_pmu_psram_wb_w;
  logic [63:0] hub_txn_cnt_w, hub_err_cnt_w;
  logic        hub_timeout_alert_w;

  /* verilator lint_off UNUSEDSIGNAL */
  logic        chim_guest_active_w, chim_native_bypass_w, chim_warm_clk_en_w;
  logic [2:0]  chim_pack_state_w;
  logic [63:0] chim_oob_traps_w, chim_cstack_ops_w, arch_pc_w, mcycle_w, minstret_w;
  logic [127:0] cpu_mbist_dout_w;
  logic [63:0] ext_dma_beats_w, ext_dma_snoops_hub_w;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] ic_pmu_hits_w, ic_pmu_misses_w;
  logic [63:0] l1d_pmu_hits_w, l1d_pmu_misses_w;
  logic [63:0] mmu_pmu_hits_w, mmu_pmu_misses_w, mmu_pmu_walks_w, mmu_pmu_faults_w;

  logic        snoop_inv_valid_w, snoop_inv_ready_w;
  logic [63:0] snoop_inv_pa_w;

  mcu_core_top #(
      .RESET_PC            (64'h0000_0000_8000_0000),
      .NANO_UOC_ENTRIES    (0),
      .BSRAM_UOC_EN        (1'b1),
      .BSRAM_UOC_ENTRIES   (1024),
      .CHIMERA_V32_NANO_EN (1'b1),
      .UOC_KB              (8),
      .PIPE_MUL_EN         (1'b1),
      .ICG_EN              (1'b0), // Clean single-clock FPGA build (0 gated-clock skew!)
      .OPT1_AGU_EN         (1'b1),
      .OPT2_FILLOPT_EN     (1'b1),
      .OPT3_RESCHED_EN     (1'b1),
      .OPT4_FRAME_EN       (1'b1),
      .OPT5_TRACE_UOC_EN   (1'b1),
      .MMU_EN              (1'b1),
      .PMP_EN              (1'b1),
      .L1D_CACHE_EN        (1'b1),
      .TLB_SETS            (8)
  ) u_cpu (
      .clk_i                (clk_dut_i),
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
      .snoop_pmu_invs_o     (ext_dma_snoop_invs_w),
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

  // Clean 16 KiB Millicode ROM/RAM window remap (`0x0001_0000..0x0001_3FFF` ->
  // `0x7FFF_0000..0x7FFF_3FFF` in SLV0 / C2 DDR4) so `rv64_errata_patch_v32`
  // Hook 1 `ACT_MILLI_TRAP` executes natively with zero canonical RTL edits!
  wire [63:0] m0_araddr_hub_w = (m0_araddr[63:14] == 50'd4) ? {32'd0, 18'h1FFFC, m0_araddr[13:0]} : m0_araddr;
  wire [63:0] m1_araddr_hub_w = (m1_araddr[63:14] == 50'd4) ? {32'd0, 18'h1FFFC, m1_araddr[13:0]} : m1_araddr;
  wire [63:0] m1_awaddr_hub_w = (m1_awaddr[63:14] == 50'd4) ? {32'd0, 18'h1FFFC, m1_awaddr[13:0]} : m1_awaddr;

  // =========================================================================
  // 3. Canonical Split-Channel AXI4 Smart Hub (`tang_axi4_smart_hub`)
  // =========================================================================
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

  logic         s1_arvalid, s1_arready, s1_rvalid, s1_rready, s1_rlast, s1_fill256_valid;
  logic [24:0]  s1_araddr, s1_awaddr;
  logic [7:0]   s1_arlen, s1_wstrb;
  logic [1:0]   s1_arid, s1_rresp, s1_rid, s1_awid, s1_bresp, s1_bid;
  logic [63:0]  s1_rdata, s1_wdata;
  logic [255:0] s1_fill256_data;
  logic         s1_awvalid, s1_awready, s1_wvalid, s1_wready, s1_bvalid, s1_bready;

  logic         bram_wb_cyc, bram_wb_stb, bram_wb_we, bram_ack, bram_err;
  logic [31:0]  bram_wb_adr;
  logic [63:0]  bram_wb_dat_o, bram_dat;
  logic [7:0]   bram_wb_sel;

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
      .PIPE_MASTER    (1'b1),
      .PIPE_MASTER_WR (1'b1),
      .PIPE_SLAVE     (1'b1),
      .AGING_MAX      (16),
      .TIMEOUT_CYCLES (262144),
      .EXT_DMA_EN     (1'b1)
  ) u_axi_hub (
      .clk_i              (clk_dut_i),
      .rst_i              (soc_rst_q),
      .clear_ctrs_i       (xip_clear_ctrs_q),
      .m0_arvalid_i       (m0_arvalid),
      .m0_arready_o       (m0_arready),
      .m0_araddr_i        (m0_araddr_hub_w),
      .m0_arlen_i         (m0_arlen),
      .m0_rvalid_o        (m0_rvalid),
      .m0_rready_i        (m0_rready),
      .m0_rdata_o         (m0_rdata),
      .m0_rresp_o         (m0_rresp),
      .m0_rlast_o         (m0_rlast),
      .m1_arvalid_i       (m1_arvalid),
      .m1_arready_o       (m1_arready),
      .m1_araddr_i        (m1_araddr_hub_w),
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
      .m1_awaddr_i        (m1_awaddr_hub_w),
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
      .m3_awvalid_i       (ext_dma_awvalid_w),
      .m3_awready_o       (ext_dma_awready_w),
      .m3_awaddr_i        (ext_dma_awaddr_w),
      .m3_awlen_i         (8'd0),
      .m3_awsize_i        (3'd3),
      .m3_awburst_i       (2'b01),
      .m3_wvalid_i        (ext_dma_wvalid_w),
      .m3_wready_o        (ext_dma_wready_w),
      .m3_wdata_i         (ext_dma_wdata_w),
      .m3_wstrb_i         (8'hFF),
      .m3_wlast_i         (1'b1),
      .m3_bvalid_o        (ext_dma_bvalid_w),
      .m3_bready_i        (1'b1),
      .m3_bresp_o         (ext_dma_bresp_w),
      .snoop_inv_valid_o  (snoop_inv_valid_w),
      .snoop_inv_pa_o     (snoop_inv_pa_w),
      .snoop_inv_ready_i  (snoop_inv_ready_w),
      .ext_dma_beats_o    (ext_dma_beats_w),
      .ext_dma_snoops_o   (ext_dma_snoops_hub_w),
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
      .s0_fill256_valid_i (s0_fill256_valid),
      .s0_fill256_data_i  (s0_fill256_data),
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
      .s1_fill256_valid_i (s1_fill256_valid),
      .s1_fill256_data_i  (s1_fill256_data),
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
  // 4. Canonical 64 KiB WB L2 Cache -> Native 256-Bit AXI4 -> Real C2 DDR4!
  // =========================================================================
  logic         l2_mem_req_v, l2_mem_req_r, l2_mem_req_we, l2_mem_req_dma;
  logic [24:0]  l2_mem_req_adr32;
  logic [255:0] l2_mem_req_wdata, l2_mem_rsp_rdata;
  logic [31:0]  l2_mem_req_wstrb;
  logic         l2_mem_rsp_v;
  logic [31:0]  ddr_rd_cnt_w, ddr_wr_cnt_w, axi_rd_err_w, axi_wr_err_w;

  tang_l2_cache_64k u_l2_cache (
      .clk_i               (clk_dut_i),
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

  w15_l2_to_axi4_256 u_l2_axi_bridge (
      .clk_i              (clk_sys_i),
      .sys_rst_i          (sys_rst_i),
      .dut_rst_i          (soc_rst_q),
      .quiesce_req_i      (quiesce_req_c),
      .clear_ctrs_i       (ctrl_clr_ctrs_q),
      .ddr4_calib_done_i  (ddr4_calib_done_i),
      .axi_idle_o         (axi_idle_w),
      .ddr_rd_cnt_o       (ddr_rd_cnt_w),
      .ddr_wr_cnt_o       (ddr_wr_cnt_w),
      .axi_rd_err_o       (axi_rd_err_w),
      .axi_wr_err_o       (axi_wr_err_w),
      .mem_req_valid_i    (l2_mem_req_v),
      .mem_req_ready_o    (l2_mem_req_r),
      .mem_req_we_i       (l2_mem_req_we),
      .mem_req_addr32_i   (l2_mem_req_adr32),
      .mem_req_wdata_i    (l2_mem_req_wdata),
      .mem_req_wstrb_i    (l2_mem_req_wstrb),
      .mem_rsp_valid_o    (l2_mem_rsp_v),
      .mem_rsp_rdata_o    (l2_mem_rsp_rdata),
      .m_axi_awid_o       (m_axi_ddr_awid_o),
      .m_axi_awaddr_o     (m_axi_ddr_awaddr_o),
      .m_axi_awlen_o      (m_axi_ddr_awlen_o),
      .m_axi_awsize_o     (m_axi_ddr_awsize_o),
      .m_axi_awburst_o    (m_axi_ddr_awburst_o),
      .m_axi_awlock_o     (m_axi_ddr_awlock_o),
      .m_axi_awcache_o    (m_axi_ddr_awcache_o),
      .m_axi_awprot_o     (m_axi_ddr_awprot_o),
      .m_axi_awqos_o      (m_axi_ddr_awqos_o),
      .m_axi_awvalid_o    (m_axi_ddr_awvalid_o),
      .m_axi_awready_i    (m_axi_ddr_awready_i),
      .m_axi_wdata_o      (m_axi_ddr_wdata_o),
      .m_axi_wstrb_o      (m_axi_ddr_wstrb_o),
      .m_axi_wlast_o      (m_axi_ddr_wlast_o),
      .m_axi_wvalid_o     (m_axi_ddr_wvalid_o),
      .m_axi_wready_i     (m_axi_ddr_wready_i),
      .m_axi_bid_i        (m_axi_ddr_bid_i),
      .m_axi_bresp_i      (m_axi_ddr_bresp_i),
      .m_axi_bvalid_i     (m_axi_ddr_bvalid_i),
      .m_axi_bready_o     (m_axi_ddr_bready_o),
      .m_axi_arid_o       (m_axi_ddr_arid_o),
      .m_axi_araddr_o     (m_axi_ddr_araddr_o),
      .m_axi_arlen_o      (m_axi_ddr_arlen_o),
      .m_axi_arsize_o     (m_axi_ddr_arsize_o),
      .m_axi_arburst_o    (m_axi_ddr_arburst_o),
      .m_axi_arlock_o     (m_axi_ddr_arlock_o),
      .m_axi_arcache_o    (m_axi_ddr_arcache_o),
      .m_axi_arprot_o     (m_axi_ddr_arprot_o),
      .m_axi_arqos_o      (m_axi_ddr_arqos_o),
      .m_axi_arvalid_o    (m_axi_ddr_arvalid_o),
      .m_axi_arready_i    (m_axi_ddr_arready_i),
      .m_axi_rid_i        (m_axi_ddr_rid_i),
      .m_axi_rdata_i      (m_axi_ddr_rdata_i),
      .m_axi_rresp_i      (m_axi_ddr_rresp_i),
      .m_axi_rlast_i      (m_axi_ddr_rlast_i),
      .m_axi_rvalid_i     (m_axi_ddr_rvalid_i),
      .m_axi_rready_o     (m_axi_ddr_rready_o)
  );

  // =========================================================================
  // 5. Stage-0 BootROM (`0x8000_0000`) & XIP Cache (`0x2000_0000`)
  // =========================================================================
  w15_vcu1525_bootrom u_bram (
      .clk_i        (clk_dut_i),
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

  logic        xip_cyc, xip_stb, xip_we, xip_cs_sel, xip_abort, xip_ack, xip_err, xip_busy, spi_mmio_active;
  logic [23:0] xip_adr;
  logic [63:0] xip_wdata, xip_dat;
  logic [7:0]  xip_wstrb;

  tang_xip_cache_prefetch #(.LINES(1024), .RO_XIP_ONLY(1'b0)) u_xip_cache (
      .clk_i                 (clk_dut_i),
      .rst_i                 (soc_rst_q),
      .clear_ctrs_i          (xip_clear_ctrs_q),
      .flush_i               (xip_flush_q),
      .s_axi_arvalid_i       (s1_arvalid),
      .s_axi_arready_o       (s1_arready),
      .s_axi_araddr_i        (s1_araddr),
      .s_axi_arlen_i         (s1_arlen),
      .s_axi_arid_i          (s1_arid),
      .s_axi_rvalid_o        (s1_rvalid),
      .s_axi_rready_i        (s1_rready),
      .s_axi_rdata_o         (s1_rdata),
      .s_axi_rresp_o         (s1_rresp),
      .s_axi_rlast_o         (s1_rlast),
      .s_axi_rid_o           (s1_rid),
      .s_axi_fill256_valid_o (s1_fill256_valid),
      .s_axi_fill256_data_o  (s1_fill256_data),
      .s_axi_awvalid_i       (s1_awvalid),
      .s_axi_awready_o       (s1_awready),
      .s_axi_awaddr_i        (s1_awaddr),
      .s_axi_awid_i          (s1_awid),
      .s_axi_wvalid_i        (s1_wvalid),
      .s_axi_wready_o        (s1_wready),
      .s_axi_wdata_i         (s1_wdata),
      .s_axi_wstrb_i         (s1_wstrb),
      .s_axi_bvalid_o        (s1_bvalid),
      .s_axi_bready_i        (s1_bready),
      .s_axi_bresp_o         (s1_bresp),
      .s_axi_bid_o           (s1_bid),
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
  // 6. Canonical Linux-RT Peripherals (CLINT, PLIC, NS16550A) & HyperPIO v2.1
  // =========================================================================
  wire clint_stb_w = mmio_req_active_w && (mmio_slv_sel_w == SLV_CLINT);
  wire clint_cyc_w = clint_stb_w || (mmio_busy_w && (mmio_busy_slv_w == SLV_CLINT));
  w15_clint u_clint (
      .clk_i      (clk_dut_i),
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

  // Hardware Async PLIC ID 10 RT-IRQ Generator (strictly keeps PLIC ID 9 = SYSMONE4 thermal alarm!)
  // Triggered when pmod_led_w == 8'hC4 at exact mtime % 512 == 0; ACKed on 8'hC5 / 8'h00!
  logic [7:0] pmod_led_w;
  logic       rt_plic_irq_q;
  always_ff @(posedge clk_dut_i) begin
    if (soc_rst_q) begin
      rt_plic_irq_q <= 1'b0;
    end else if (pmod_led_w == 8'hC4) begin
      if (!rt_plic_irq_q && (clint_mtime_w[8:0] == 9'd0)) begin
        rt_plic_irq_q <= 1'b1;
      end
    end else if (pmod_led_w == 8'hC5 || pmod_led_w == 8'h00) begin
      rt_plic_irq_q <= 1'b0;
    end
  end

  wire ext_dma_irq_w = ext_dma_bvalid_w;
  wire [15:1] plic_irq_src_w = {
      5'd0,
      rt_plic_irq_q,        // PLIC ID 10: Hardware PREEMPT_RT Periodic mtime%512 IRQ
      sysmon_therm_trip_i,  // PLIC ID  9: Mandatory SYSMONE4 >= 85 C Thermal Alarm
      hub_timeout_alert_w,  // PLIC ID  8: SmartHub Watchdog
      ext_dma_irq_w,        // PLIC ID  7: M3 External Write-DMA Complete
      gpio_irq_w,           // PLIC ID  6: GPIO Buttons
      1'b0,                 // PLIC ID  5: USB-CDC (disabled on VCU1525)
      lcd_dma_irq_w,        // PLIC ID  4: ST7735S LCD SPI DMA Complete
      hpio_irq1_w,          // PLIC ID  3: HyperPIO IRQ1 / PINMASK conflict
      hpio_irq0_w,          // PLIC ID  2: HyperPIO IRQ0
      uart16550_irq_w       // PLIC ID  1: NS16550A UART
  };

  wire plic_stb_w = mmio_req_active_w && (mmio_slv_sel_w == SLV_PLIC);
  wire plic_cyc_w = plic_stb_w || (mmio_busy_w && (mmio_busy_slv_w == SLV_PLIC));
  w15_plic #(.NUM_SRCS(15), .PRIO_W(3)) u_plic (
      .clk_i      (clk_dut_i),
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

  // UART + NS16550A (BAUD_DIV=16 -> ~6.4 us/char @ 25 MHz, captured directly into 8 KiB BRAM!)
  logic       u16550_tx_push_w, u16550_rx_pop_w, u16550_tx_clr_w, u16550_rx_clr_w;
  logic [7:0] u16550_tx_data_w, u16550_rx_data_w;
  logic       u16550_rx_empty_w, u16550_tx_full_w, u16550_tx_empty_w, u16550_tx_busy_w;
  logic       soc_uart_txp_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic       usb_tx_v_u, usb_rx_r_u;
  logic [7:0] usb_tx_d_u;
  /* verilator lint_on UNUSEDSIGNAL */

  tang_uart_console #(
      .CLK_HZ            (CLK_HZ),
      .BAUD_RATE         (115_200),
      .BAUD_DIV_OVERRIDE (16)
  ) u_console (
      .clk_i             (clk_dut_i),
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
      .txp_o             (soc_uart_txp_w),
      .rxp_i             (1'b1),
      .usb_tx_valid_o    (usb_tx_v_u),
      .usb_tx_ready_i    (1'b0),
      .usb_tx_data_o     (usb_tx_d_u),
      .usb_rx_valid_i    (1'b0),
      .usb_rx_ready_o    (usb_rx_r_u),
      .usb_rx_data_i     (8'd0),
      .usb_configured_i  (1'b0),
      .usb_dev_addr_i    (7'd0),
      .usb_enum_cnt_i    (8'd0),
      .usb_sof_cnt_i     (8'd0),
      .usb_crc_err_cnt_i (8'd0),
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
      .clk_i          (clk_dut_i),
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

  // HyperPIO v2.1 + Synthesizable Wire-Level Loopback & Protocol Verifier
  logic [7:0]  hpio_ui_in_w, hpio_uo_out_w, hpio_uio_in_w, hpio_uio_out_w, hpio_uio_oe_w;
  logic [2:0]  hpio_bench_mode_q;
  logic        hpio_bench_cfg_wr_q;
  logic [63:0] hpio_bench_stat0_w, hpio_bench_stat1_w;
  logic [31:0] hpio_eth_fcs_w, hpio_i2c_rx32_w, hpio_uart_echo32_w;

  w15_hpio_wire_bench u_hpio_bench (
      .clk_i          (clk_dut_i),
      .rst_i          (soc_rst_q),
      .cfg_wr_i       (hpio_bench_cfg_wr_q),
      .mode_i         (hpio_bench_mode_q),
      .hpio_uo_out_i  (hpio_uo_out_w),
      .hpio_uio_out_i (hpio_uio_out_w),
      .hpio_uio_oe_i  (hpio_uio_oe_w),
      .hpio_ui_in_o   (hpio_ui_in_w),
      .hpio_uio_in_o  (hpio_uio_in_w),
      .stat0_o        (hpio_bench_stat0_w),
      .stat1_o        (hpio_bench_stat1_w),
      .eth_fcs_o      (hpio_eth_fcs_w),
      .i2c_rx32_o     (hpio_i2c_rx32_w),
      .uart_echo32_o  (hpio_uart_echo32_w)
  );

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
      .clk_i      (clk_dut_i),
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
      .ui_in_i    (hpio_ui_in_w),
      .uo_out_o   (hpio_uo_out_w),
      .uio_in_i   (hpio_uio_in_w),
      .uio_out_o  (hpio_uio_out_w),
      .uio_oe_o   (hpio_uio_oe_w),
      .ext_evt_i  (8'd0),
      .ext_evt_o  (hpio_ext_evt_o_w),
      .pio_irq_o  (hpio_irq_w),
      .pio_irq0_o (hpio_irq0_w),
      .pio_irq1_o (hpio_irq1_w)
  );

  // Legacy SoC Peripherals (ST7735S LCD DMA, GPIO, WS2812, SPI Flash)
  /* verilator lint_off UNUSEDSIGNAL */
  logic lcd_sck_w, lcd_rst_n_w, lcd_dc_w, lcd_sda_w, lcd_cs_n_w;
  logic ws2812_dout_w;
  logic flash_sck_w, flash_cs_n_w, psram_cs_n_w, flash_mosi_w;
  logic [3:0] qspi_io_o_u, qspi_io_oe_o_u;
  /* verilator lint_on UNUSEDSIGNAL */

  tang_st7735s_spi_dma #(.DEFAULT_HALF_DIV(1)) u_st7735s (
      .clk_i          (clk_dut_i),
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
      .lcd_sck_o      (lcd_sck_w),
      .lcd_rst_no     (lcd_rst_n_w),
      .lcd_dc_o       (lcd_dc_w),
      .lcd_sda_o      (lcd_sda_w),
      .lcd_cs_no      (lcd_cs_n_w),
      .dma_done_irq_o (lcd_dma_irq_w)
  );

  tang_gpio_btn_led #(
      .DEBOUNCE_CYCLES (8),
      .SOFT_RST_CYCLES (10_000_000)
  ) u_gpio (
      .clk_i          (clk_dut_i),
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
      .btn_a_ni       (1'b1),
      .btn_b_ni       (1'b1),
      .pmod_led_o     (pmod_led_w),
      .ddr_calib_i    (ddr4_calib_done_i),
      .usb_cfgd_i     (1'b0),
      .gpio_irq_o     (gpio_irq_w),
      .soft_rst_req_o (soft_rst_req_w)
  );

  tang_ws2812_ctrl #(
      .T0H_CYCLES   ((((CLK_HZ / 1_000) * 380) + 500_000) / 1_000_000),
      .T1H_CYCLES   ((((CLK_HZ / 1_000) * 830) + 500_000) / 1_000_000),
      .BIT_CYCLES   ((((CLK_HZ / 1_000) * 1280) + 500_000) / 1_000_000),
      .RESET_CYCLES (400)
  ) u_ws2812 (
      .clk_i         (clk_dut_i),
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
      .ws2812_dout_o (ws2812_dout_w)
  );

  tang_spi_flash #(.DEFAULT_HALF_DIV(2), .XIP_HALF_DIV(1), .ENABLE_QSPI(1'b0)) u_spi_flash (
      .clk_i         (clk_dut_i),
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
      .flash_sck_o   (flash_sck_w),
      .flash_cs_no   (flash_cs_n_w),
      .psram_cs_no   (psram_cs_n_w),
      .flash_mosi_o  (flash_mosi_w),
      .flash_miso_i  (1'b1),
      .qspi_io_o     (qspi_io_o_u),
      .qspi_io_oe_o  (qspi_io_oe_o_u),
      .qspi_io_i     (4'd0)
  );

  // =========================================================================
  // 7. Hardware M3 External Write-DMA Coherence Injector (triggered on pmod_led==0xD3)
  // =========================================================================
  typedef enum logic [1:0] {
    DMA_IDLE = 2'd0,
    DMA_SEND = 2'd1,
    DMA_WAIT = 2'd2,
    DMA_HOLD = 2'd3
  } m3_dma_st_e;

  m3_dma_st_e  m3_st_q;
  logic        m3_aw_sent_q, m3_w_sent_q;
  logic        m3_done_q;
  logic [63:0] m3_target_pa_q;
  logic [63:0] m3_wdata_q;

  assign ext_dma_awvalid_w = (m3_st_q == DMA_SEND) && !m3_aw_sent_q;
  assign ext_dma_awaddr_w  = m3_target_pa_q;
  assign ext_dma_wvalid_w  = (m3_st_q == DMA_SEND) && !m3_w_sent_q;
  assign ext_dma_wdata_w   = m3_wdata_q;

  always_ff @(posedge clk_dut_i) begin
    if (soc_rst_q) begin
      m3_st_q      <= DMA_IDLE;
      m3_aw_sent_q <= 1'b0;
      m3_w_sent_q  <= 1'b0;
      m3_done_q    <= 1'b0;
    end else begin
      unique case (m3_st_q)
        DMA_IDLE: begin
          if (pmod_led_w == 8'hD3) begin
            m3_aw_sent_q <= 1'b0;
            m3_w_sent_q  <= 1'b0;
            m3_done_q    <= 1'b0;
            m3_st_q      <= DMA_SEND;
          end
        end
        DMA_SEND: begin
          if (!m3_aw_sent_q && ext_dma_awready_w) m3_aw_sent_q <= 1'b1;
          if (!m3_w_sent_q  && ext_dma_wready_w)  m3_w_sent_q  <= 1'b1;
          if ((m3_aw_sent_q || ext_dma_awready_w) && (m3_w_sent_q || ext_dma_wready_w)) begin
            m3_st_q <= DMA_WAIT;
          end
        end
        DMA_WAIT: begin
          if (ext_dma_bvalid_w) begin
            m3_done_q <= 1'b1;
            m3_st_q   <= DMA_HOLD;
          end
        end
        DMA_HOLD: begin
          if (pmod_led_w != 8'hD3) m3_st_q <= DMA_IDLE;
        end
        default: m3_st_q <= DMA_IDLE;
      endcase
    end
  end

  // =========================================================================
  // 8. SLV_L0 (`0x1005_0000..0x1005_0FFF`): PMUs + SYSMONE4 + TOHOST + Bench
  // =========================================================================
  logic        tohost_seen_q;
  logic [63:0] tohost_val_q;
  logic [63:0] tohost_cyc_q;
  logic [63:0] tohost_ins_q;
  logic [63:0] tohost_pc_q;

  always_ff @(posedge clk_dut_i) begin : ff_l0_mmio
    if (soc_rst_q) begin
      l0_mmio_ack         <= 1'b0;
      l0_mmio_dat         <= 64'd0;
      l0_en_q             <= 1'b1;
      l0_dtcm_en_q        <= 1'b0;
      l0_flash_inv_q      <= 1'b0;
      l0_clear_ctrs_q     <= 1'b0;
      ddr_lat_cyc_q       <= 6'd16;
      l0_domain_id_q      <= 4'd0;
      l2_en_q             <= 1'b1;
      l2_flush_wb_q       <= 1'b0;
      l2_clear_ctrs_q     <= 1'b0;
      l2_lat_cyc_q        <= 4'd2;
      xip_clear_ctrs_q    <= 1'b0;
      xip_flush_q         <= 1'b0;
      hpio_bench_mode_q   <= 3'd0;
      hpio_bench_cfg_wr_q <= 1'b0;
      m3_target_pa_q      <= 64'h0000_0000_4041_0000;
      m3_wdata_q          <= 64'hDEAD_BEEF_CAFE_BABE;
    end else begin
      l0_mmio_ack         <= 1'b0;
      l0_flash_inv_q      <= 1'b0;
      l0_clear_ctrs_q     <= 1'b0;
      l2_flush_wb_q       <= 1'b0;
      l2_clear_ctrs_q     <= 1'b0;
      xip_clear_ctrs_q    <= 1'b0;
      xip_flush_q         <= 1'b0;
      hpio_bench_cfg_wr_q <= 1'b0;

      if (mmio_req_active_w && (mmio_slv_sel_w == SLV_L0)) begin
        l0_mmio_ack <= 1'b1;
        if (mmio_we_w) begin
          l0_mmio_dat <= 64'd0;
          if (mmio_adr_w[11:8] == 4'h0) begin
            if ({mmio_adr_w[7:3], 3'b000} == 8'h00) begin
              l0_en_q         <= mmio_dat_w[0];
              l0_flash_inv_q  <= mmio_dat_w[1] || (mmio_dat_w[19:16] != l0_domain_id_q);
              l0_dtcm_en_q    <= mmio_dat_w[2];
              ddr_lat_cyc_q   <= mmio_dat_w[13:8];
              l0_domain_id_q  <= mmio_dat_w[19:16];
              l0_clear_ctrs_q <= mmio_dat_w[24];
            end else if ({mmio_adr_w[7:3], 3'b000} == 8'h40) begin
              l2_en_q         <= mmio_dat_w[0];
              l2_flush_wb_q   <= mmio_dat_w[1];
              l2_lat_cyc_q    <= mmio_dat_w[11:8];
              l2_clear_ctrs_q <= mmio_dat_w[24];
            end else if ({mmio_adr_w[7:3], 3'b000} == 8'h88) begin
              xip_clear_ctrs_q <= mmio_dat_w[0];
              xip_flush_q      <= mmio_dat_w[1];
            end
          end else if (mmio_adr_w[11:8] == 4'h1) begin
            if ({mmio_adr_w[7:3], 3'b000} == 8'h18) begin
              hpio_bench_mode_q   <= mmio_dat_w[2:0];
              hpio_bench_cfg_wr_q <= 1'b1;
            end else if ({mmio_adr_w[7:3], 3'b000} == 8'h30) begin
              m3_target_pa_q <= mmio_dat_w;
            end else if ({mmio_adr_w[7:3], 3'b000} == 8'h38) begin
              m3_wdata_q <= mmio_dat_w;
            end
          end
        end else if (mmio_adr_w[11:8] == 4'h1) begin
          unique case ({mmio_adr_w[7:3], 3'b000})
            8'h00:   l0_mmio_dat <= {sysmon_vccbram_raw_i, sysmon_vccaux_raw_i,
                                     sysmon_vccint_raw_i,  sysmon_temp_raw_i};
            8'h08:   l0_mmio_dat <= {63'd0, sysmon_therm_trip_i};
            8'h10:   l0_mmio_dat <= tohost_val_q;
            8'h18:   l0_mmio_dat <= {61'd0, hpio_bench_mode_q};
            8'h20:   l0_mmio_dat <= hpio_bench_stat0_w;
            8'h28:   l0_mmio_dat <= hpio_bench_stat1_w;
            8'h30:   l0_mmio_dat <= m3_target_pa_q;
            8'h38:   l0_mmio_dat <= {ext_dma_snoop_invs_w[31:0], 30'd0, (m3_st_q != DMA_IDLE && m3_st_q != DMA_HOLD), m3_done_q};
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
            8'h38:   l0_mmio_dat <= {32'd0, 16'd0, 10'd0, xip_flush_busy_w, 1'b0, 1'b0, 1'b1, 1'b1, 1'b1};
            8'h40:   l0_mmio_dat <= {32'd0, l2_busy_w, ddr4_calib_done_i, 1'b1,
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
            default: l0_mmio_dat <= 64'd0;
          endcase
        end else begin
          l0_mmio_dat <= 64'd0;
        end
      end
    end
  end

  // Persistent TOHOST Latch (stays valid after holding W1.5 in reset until host clears!)
  wire tohost_wr_fire_c = !soc_rst_q && mmio_req_active_w && (mmio_slv_sel_w == SLV_L0) &&
                          mmio_we_w && (mmio_adr_w[11:3] == 9'h022); // 0x1005_0110
  always_ff @(posedge clk_sys_i) begin
    if (sys_rst_i || ctrl_clr_ctrs_q) begin
      tohost_seen_q <= 1'b0;
      tohost_val_q  <= 64'd0;
      tohost_cyc_q  <= 64'd0;
      tohost_ins_q  <= 64'd0;
      tohost_pc_q   <= 64'd0;
    end else if (tohost_wr_fire_c) begin
      tohost_seen_q <= 1'b1;
      tohost_val_q  <= mmio_dat_w;
      tohost_cyc_q  <= mcycle_w;
      tohost_ins_q  <= minstret_w;
      tohost_pc_q   <= arch_pc_w;
    end
  end

  // =========================================================================
  // 9. Hardware Console UART TX Deserializer -> 8 KiB Capture BRAM (`0x1000..0x2FFF`)
  //    Monitors `soc_uart_txp_w` at exact `BAUD_DIV = 16` cycles/bit!
  // =========================================================================
  logic [1:0]  cap_st_q;
  logic [4:0]  cap_cnt_q;
  logic [2:0]  cap_bit_q;
  logic [7:0]  cap_cur_q;
  logic        cap_prev_q;
  logic        cap_byte_v_q;
  logic [7:0]  cap_byte_d_q;
  logic [13:0] uart_len_q;

  always_ff @(posedge clk_sys_i) begin
    if (sys_rst_i || ctrl_clr_uart_q) begin
      cap_st_q     <= 2'd0;
      cap_cnt_q    <= 5'd0;
      cap_bit_q    <= 3'd0;
      cap_cur_q    <= 8'd0;
      cap_prev_q   <= 1'b1;
      cap_byte_v_q <= 1'b0;
      cap_byte_d_q <= 8'd0;
      uart_len_q   <= 14'd0;
    end else begin
      cap_byte_v_q <= 1'b0;
      if (soc_rst_q) begin
        cap_st_q   <= 2'd0;
        cap_prev_q <= 1'b1;
      end else begin
        cap_prev_q <= soc_uart_txp_w;
        unique case (cap_st_q)
          2'd0: begin
            if (cap_prev_q && !soc_uart_txp_w) begin
              cap_st_q  <= 2'd1;
              cap_cnt_q <= 5'd8;
            end
          end
          2'd1: begin
            if (cap_cnt_q <= 5'd1) begin
              cap_st_q  <= !soc_uart_txp_w ? 2'd2 : 2'd0;
              cap_bit_q <= 3'd0;
              cap_cnt_q <= 5'd16;
            end else begin
              cap_cnt_q <= cap_cnt_q - 5'd1;
            end
          end
          2'd2: begin
            if (cap_cnt_q <= 5'd1) begin
              cap_cur_q <= {soc_uart_txp_w, cap_cur_q[7:1]};
              cap_cnt_q <= 5'd16;
              if (cap_bit_q == 3'd7) cap_st_q <= 2'd3;
              else                   cap_bit_q <= cap_bit_q + 3'd1;
            end else begin
              cap_cnt_q <= cap_cnt_q - 5'd1;
            end
          end
          2'd3: begin
            if (cap_cnt_q <= 5'd1) begin
              if (soc_uart_txp_w) begin
                cap_byte_v_q <= 1'b1;
                cap_byte_d_q <= cap_cur_q;
                if (uart_len_q < 14'd8192) uart_len_q <= uart_len_q + 14'd1;
              end
              cap_st_q <= 2'd0;
            end else begin
              cap_cnt_q <= cap_cnt_q - 5'd1;
            end
          end
          default: cap_st_q <= 2'd0;
        endcase
      end
    end
  end

  // 8 KiB (`2048 x 32b`) 4-byte-lane UART Capture BRAM
  logic [31:0] uart_bram_rd_q;
  logic [13:0] uart_wr_idx_q;
  always_ff @(posedge clk_sys_i) begin
    if (sys_rst_i || ctrl_clr_uart_q) uart_wr_idx_q <= 14'd0;
    else if (cap_byte_v_q && uart_wr_idx_q < 14'd8192) uart_wr_idx_q <= uart_wr_idx_q + 14'd1;
  end

  wire         ar_in_uart_c      = (s_axil_araddr_i[15:12] == 4'h1) || (s_axil_araddr_i[15:12] == 4'h2);
  // Exact linear 8 KiB offset from 0x1000: (addr[13:0] - 14'h1000) >> 2
  wire [13:0]  uart_byte_off_c   = s_axil_araddr_i[13:0] - 14'h1000;
  wire [10:0]  uart_rd_idx_c     = uart_byte_off_c[12:2];

  genvar ub;
  generate
    for (ub = 0; ub < 4; ub = ub + 1) begin : g_uart_b
      (* ram_style = "block" *) logic [7:0] u_mem_q [0:2047];
      always @(posedge clk_sys_i) begin
        if (cap_byte_v_q && (uart_wr_idx_q < 14'd8192) && (uart_wr_idx_q[1:0] == ub[1:0])) begin
          u_mem_q[uart_wr_idx_q[12:2]] <= cap_byte_d_q;
        end
        if (s_axil_arvalid_i && s_axil_arready_o) begin
          uart_bram_rd_q[ub*8 +: 8] <= u_mem_q[uart_rd_idx_c];
        end
      end
    end
  endgenerate

  // =========================================================================
  // 10. Control BAR 32-bit AXI4-Lite Slave (`0x0040..0xFFFF`)
  // =========================================================================
  logic        aw_seen_q, w_seen_q, bvalid_q;
  logic [15:0] aw_addr_q;
  logic [31:0] w_data_q;
  logic [3:0]  w_strb_q;

  logic        rvalid_q, r_is_uart_q;
  logic [31:0] r_reg_dat_q;

  assign s_axil_awready_o = !aw_seen_q && !bvalid_q;
  assign s_axil_wready_o  = !w_seen_q  && !bvalid_q;
  assign s_axil_bvalid_o  = bvalid_q;
  assign s_axil_bresp_o   = 2'b00;

  wire wr_fire_c = (aw_seen_q || (s_axil_awvalid_i && s_axil_awready_o)) &&
                   (w_seen_q  || (s_axil_wvalid_i  && s_axil_wready_o))  &&
                   !bvalid_q;
  wire [15:0] wr_addr_c = aw_seen_q ? aw_addr_q : s_axil_awaddr_i[15:0];
  wire [31:0] wr_data_c = w_seen_q  ? w_data_q  : s_axil_wdata_i;
  wire [3:0]  wr_strb_c = w_seen_q  ? w_strb_q  : s_axil_wstrb_i;

  assign s_axil_arready_o = !rvalid_q;
  assign s_axil_rvalid_o  = rvalid_q;
  assign s_axil_rdata_o   = r_is_uart_q ? uart_bram_rd_q : r_reg_dat_q;
  assign s_axil_rresp_o   = 2'b00;

  // Latch live counters when W1.5 is running so they survive hold_reset inspection cleanly
  logic [63:0] live_mcycle_q, live_minstret_q, live_arch_pc_q;
  logic [31:0] live_l2_hits_q, live_l2_misses_q, live_l1d_hits_q, live_ic_hits_q;
  logic [31:0] live_mmu_hits_q, live_mmu_walks_q, live_dma_snoops_q;
  logic [31:0] live_eth_fcs_q, live_i2c_rx32_q, live_uart_echo32_q;

  always_ff @(posedge clk_sys_i) begin
    if (sys_rst_i || ctrl_clr_ctrs_q) begin
      live_mcycle_q      <= 64'd0;
      live_minstret_q    <= 64'd0;
      live_arch_pc_q     <= 64'd0;
      live_l2_hits_q     <= 32'd0;
      live_l2_misses_q   <= 32'd0;
      live_l1d_hits_q    <= 32'd0;
      live_ic_hits_q     <= 32'd0;
      live_mmu_hits_q    <= 32'd0;
      live_mmu_walks_q   <= 32'd0;
      live_dma_snoops_q  <= 32'd0;
      live_eth_fcs_q     <= 32'd0;
      live_i2c_rx32_q    <= 32'd0;
      live_uart_echo32_q <= 32'd0;
    end else if (!soc_rst_q) begin
      live_mcycle_q      <= mcycle_w;
      live_minstret_q    <= minstret_w;
      live_arch_pc_q     <= arch_pc_w;
      live_l2_hits_q     <= l2_pmu_hits_w[31:0];
      live_l2_misses_q   <= l2_pmu_misses_w[31:0];
      live_l1d_hits_q    <= l1d_pmu_hits_w[31:0];
      live_ic_hits_q     <= ic_pmu_hits_w[31:0];
      live_mmu_hits_q    <= mmu_pmu_hits_w[31:0];
      live_mmu_walks_q   <= mmu_pmu_walks_w[31:0];
      live_dma_snoops_q  <= ext_dma_snoop_invs_w[31:0];
      live_eth_fcs_q     <= hpio_eth_fcs_w;
      live_i2c_rx32_q    <= hpio_i2c_rx32_w;
      live_uart_echo32_q <= hpio_uart_echo32_w;
    end
  end

  always_ff @(posedge clk_sys_i) begin
    if (sys_rst_i) begin
      aw_seen_q       <= 1'b0;
      w_seen_q        <= 1'b0;
      aw_addr_q       <= 16'd0;
      w_data_q        <= 32'd0;
      w_strb_q        <= 4'd0;
      bvalid_q        <= 1'b0;
      ctrl_dut_run_q  <= 1'b0;
      ctrl_clr_uart_q <= 1'b0;
      ctrl_clr_ctrs_q <= 1'b0;
      rvalid_q        <= 1'b0;
      r_is_uart_q     <= 1'b0;
      r_reg_dat_q     <= 32'd0;
    end else begin
      ctrl_clr_uart_q <= 1'b0;
      ctrl_clr_ctrs_q <= 1'b0;

      if (s_axil_awvalid_i && s_axil_awready_o && !wr_fire_c) begin
        aw_seen_q <= 1'b1;
        aw_addr_q <= s_axil_awaddr_i[15:0];
      end
      if (s_axil_wvalid_i && s_axil_wready_o && !wr_fire_c) begin
        w_seen_q <= 1'b1;
        w_data_q <= s_axil_wdata_i;
        w_strb_q <= s_axil_wstrb_i;
      end
      if (wr_fire_c) begin
        aw_seen_q <= 1'b0;
        w_seen_q  <= 1'b0;
        bvalid_q  <= 1'b1;
        if ((wr_addr_c[7:0] == 8'h40) && (wr_addr_c[15:8] == 8'h00) && wr_strb_c[0]) begin
          ctrl_dut_run_q  <= wr_data_c[0];
          ctrl_clr_uart_q <= wr_data_c[1];
          ctrl_clr_ctrs_q <= wr_data_c[2];
        end
      end else if (bvalid_q && s_axil_bready_i) begin
        bvalid_q <= 1'b0;
      end

      // 1-cycle BRAM-aligned read path (BRAM read gated by arvalid && arready)
      if (s_axil_arvalid_i && s_axil_arready_o) begin
        rvalid_q    <= 1'b1;
        r_is_uart_q <= ar_in_uart_c;
        unique case (s_axil_araddr_i[7:0])
          8'h40: r_reg_dat_q <= {29'd0, 2'd0, ctrl_dut_run_q};
          8'h44: r_reg_dat_q <= {2'd0, uart_wr_idx_q, pmod_led_w,
                                 1'b0, sysmon_therm_trip_i, hub_timeout_alert_w,
                                 ddr4_calib_done_i, l2_busy_w, axi_idle_w,
                                 tohost_seen_q, !soc_rst_q};
          8'h48: r_reg_dat_q <= tohost_val_q[31:0];
          8'h4C: r_reg_dat_q <= tohost_val_q[63:32];
          8'h50: r_reg_dat_q <= tohost_cyc_q[31:0];
          8'h54: r_reg_dat_q <= tohost_cyc_q[63:32];
          8'h58: r_reg_dat_q <= tohost_ins_q[31:0];
          8'h5C: r_reg_dat_q <= tohost_ins_q[63:32];
          8'h60: r_reg_dat_q <= live_arch_pc_q[31:0];
          8'h64: r_reg_dat_q <= live_arch_pc_q[63:32];
          8'h68: r_reg_dat_q <= live_mcycle_q[31:0];
          8'h6C: r_reg_dat_q <= live_mcycle_q[63:32];
          8'h70: r_reg_dat_q <= live_minstret_q[31:0];
          8'h74: r_reg_dat_q <= live_minstret_q[63:32];
          8'h78: r_reg_dat_q <= ddr_rd_cnt_w;
          8'h7C: r_reg_dat_q <= ddr_wr_cnt_w;
          8'h80: r_reg_dat_q <= axi_rd_err_w;
          8'h84: r_reg_dat_q <= axi_wr_err_w;
          8'h88: r_reg_dat_q <= 32'h4C57_3538; // "LW58" Product ID
          8'h8C: r_reg_dat_q <= 32'h0008_0128; // UOC_KB=8, VLEN=128
          8'h90: r_reg_dat_q <= live_l2_hits_q[31:0];
          8'h94: r_reg_dat_q <= live_l2_misses_q[31:0];
          8'h98: r_reg_dat_q <= live_l1d_hits_q[31:0];
          8'h9C: r_reg_dat_q <= live_ic_hits_q[31:0];
          8'hA0: r_reg_dat_q <= live_mmu_hits_q[31:0];
          8'hA4: r_reg_dat_q <= live_mmu_walks_q[31:0];
          8'hA8: r_reg_dat_q <= live_dma_snoops_q[31:0];
          8'hAC: r_reg_dat_q <= live_eth_fcs_q;
          8'hB0: r_reg_dat_q <= live_i2c_rx32_q;
          8'hB4: r_reg_dat_q <= live_uart_echo32_q;
          8'hB8: r_reg_dat_q <= tohost_pc_q[31:0];
          8'hBC: r_reg_dat_q <= tohost_pc_q[63:32];
          default: r_reg_dat_q <= 32'd0;
        endcase
      end else if (rvalid_q && s_axil_rready_i) begin
        rvalid_q <= 1'b0;
      end
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  wire _unused_shell_w = &{1'b0, soft_rst_req_w, bram_stall, con_stall, lcd_stall, gpio_stall,
                           ws_stall, clint_stall, clint_err, plic_stall, plic_err, u16550_stall,
                           u16550_err, hpio_irq_w, hpio_ext_evt_o_w, l2_mem_req_dma,
                           ext_dma_bresp_w, ext_dma_beats_w, ext_dma_snoops_hub_w,
                           ext_dma_snoop_invs_w[63:32],
                           s_axil_awaddr_i[31:16], s_axil_araddr_i[31:16],
                           uart_byte_off_c[13], uart_byte_off_c[1:0],
                           wr_data_c[31:3], wr_strb_c[3:1],
                           lcd_sck_w, lcd_rst_n_w, lcd_dc_w, lcd_sda_w, lcd_cs_n_w,
                           ws2812_dout_w, flash_sck_w, flash_cs_n_w, psram_cs_n_w, flash_mosi_w,
                           qspi_io_o_u, qspi_io_oe_o_u, usb_tx_v_u, usb_rx_r_u, usb_tx_d_u,
                           uart_len_q};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : w15_vcu1525_soc_shell

`default_nettype wire
`endif // W15_VCU1525_SOC_SHELL_SV_
