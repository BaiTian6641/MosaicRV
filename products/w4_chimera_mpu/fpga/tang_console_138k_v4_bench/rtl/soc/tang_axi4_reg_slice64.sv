// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_axi4_reg_slice64.sv -- Full-Throughput Zero-Bubble 64-Bit 5-Channel
// AXI4 Register Slice (`DATA_W = 64`, `STRB_W = 8`, `ADDR_W = 64`).
//
// Directly adapted from BaiTian6641/SoC_IPs (`interconnect/slices/axi4_reg_slice.sv`,
// Apache-2.0) widened to 64-bit data/address with independent per-channel
// `skid_buffer` bypass parameters (`BYPASS_AW/W/B/AR/R`) and optional 256-bit
// L0 line-fill sideband transport on the R channel (`R01 == 0`, 0 latches).
// ============================================================================

`ifndef TANG_AXI4_REG_SLICE64_SV_
`define TANG_AXI4_REG_SLICE64_SV_

`default_nettype none

module tang_axi4_reg_slice64 #(
    parameter int unsigned ADDR_W     = 64,
    parameter int unsigned DATA_W     = 64,
    parameter int unsigned ID_W       = 4,
    parameter int unsigned R_USER_W   = 1,
    parameter bit          BYPASS     = 1'b0,
    parameter bit          BYPASS_AW  = BYPASS,
    parameter bit          BYPASS_W   = BYPASS,
    parameter bit          BYPASS_B   = BYPASS,
    parameter bit          BYPASS_AR  = BYPASS,
    parameter bit          BYPASS_R   = BYPASS
) (
    input  logic                  clk_i,
    input  logic                  rst_ni,

    // Upstream (from Master)
    input  logic [ID_W-1:0]       s_awid_i,
    input  logic [ADDR_W-1:0]     s_awaddr_i,
    input  logic [7:0]            s_awlen_i,
    input  logic [2:0]            s_awsize_i,
    input  logic [1:0]            s_awburst_i,
    input  logic [3:0]            s_awqos_i,
    input  logic                  s_awvalid_i,
    output logic                  s_awready_o,

    input  logic [DATA_W-1:0]     s_wdata_i,
    input  logic [(DATA_W/8)-1:0] s_wstrb_i,
    input  logic                  s_wlast_i,
    input  logic                  s_wvalid_i,
    output logic                  s_wready_o,

    output logic [ID_W-1:0]       s_bid_o,
    output logic [1:0]            s_bresp_o,
    output logic                  s_bvalid_o,
    input  logic                  s_bready_i,

    input  logic [ID_W-1:0]       s_arid_i,
    input  logic [ADDR_W-1:0]     s_araddr_i,
    input  logic [7:0]            s_arlen_i,
    input  logic [2:0]            s_arsize_i,
    input  logic [1:0]            s_arburst_i,
    input  logic [3:0]            s_arqos_i,
    input  logic                  s_arvalid_i,
    output logic                  s_arready_o,

    output logic [ID_W-1:0]       s_rid_o,
    output logic [DATA_W-1:0]     s_rdata_o,
    output logic [1:0]            s_rresp_o,
    output logic                  s_rlast_o,
    output logic [R_USER_W-1:0]   s_ruser_o,
    output logic                  s_rvalid_o,
    input  logic                  s_rready_i,

    // Downstream (to Slave)
    output logic [ID_W-1:0]       m_awid_o,
    output logic [ADDR_W-1:0]     m_awaddr_o,
    output logic [7:0]            m_awlen_o,
    output logic [2:0]            m_awsize_o,
    output logic [1:0]            m_awburst_o,
    output logic [3:0]            m_awqos_o,
    output logic                  m_awvalid_o,
    input  logic                  m_awready_i,

    output logic [DATA_W-1:0]     m_wdata_o,
    output logic [(DATA_W/8)-1:0] m_wstrb_o,
    output logic                  m_wlast_o,
    output logic                  m_wvalid_o,
    input  logic                  m_wready_i,

    input  logic [ID_W-1:0]       m_bid_i,
    input  logic [1:0]            m_bresp_i,
    input  logic                  m_bvalid_i,
    output logic                  m_bready_o,

    output logic [ID_W-1:0]       m_arid_o,
    output logic [ADDR_W-1:0]     m_araddr_o,
    output logic [7:0]            m_arlen_o,
    output logic [2:0]            m_arsize_o,
    output logic [1:0]            m_arburst_o,
    output logic [3:0]            m_arqos_o,
    output logic                  m_arvalid_o,
    input  logic                  m_arready_i,

    input  logic [ID_W-1:0]       m_rid_i,
    input  logic [DATA_W-1:0]     m_rdata_i,
    input  logic [1:0]            m_rresp_i,
    input  logic                  m_rlast_i,
    input  logic [R_USER_W-1:0]   m_ruser_i,
    input  logic                  m_rvalid_i,
    output logic                  m_rready_o
);

  localparam int unsigned STRB_W = DATA_W / 8;
  localparam int unsigned AX_W   = ID_W + ADDR_W + 8 + 3 + 2 + 4;
  localparam int unsigned W_W    = DATA_W + STRB_W + 1;
  localparam int unsigned B_W    = ID_W + 2;
  localparam int unsigned R_W    = ID_W + DATA_W + 2 + 1 + R_USER_W;

  // AW Channel
  generate
    if (BYPASS_AW) begin : gen_aw_byp
      assign m_awid_o    = s_awid_i;
      assign m_awaddr_o  = s_awaddr_i;
      assign m_awlen_o   = s_awlen_i;
      assign m_awsize_o  = s_awsize_i;
      assign m_awburst_o = s_awburst_i;
      assign m_awqos_o   = s_awqos_i;
      assign m_awvalid_o = s_awvalid_i;
      assign s_awready_o = m_awready_i;
    end else begin : gen_aw_reg
      logic [AX_W-1:0] aw_in, aw_out;
      assign aw_in = {s_awid_i, s_awaddr_i, s_awlen_i, s_awsize_i, s_awburst_i, s_awqos_i};
      skid_buffer #(.WIDTH(AX_W)) u_aw (
          .clk_i     (clk_i),
          .rst_ni    (rst_ni),
          .s_valid_i (s_awvalid_i),
          .s_ready_o (s_awready_o),
          .s_data_i  (aw_in),
          .m_valid_o (m_awvalid_o),
          .m_ready_i (m_awready_i),
          .m_data_o  (aw_out)
      );
      assign {m_awid_o, m_awaddr_o, m_awlen_o, m_awsize_o, m_awburst_o, m_awqos_o} = aw_out;
    end
  endgenerate

  // W Channel
  generate
    if (BYPASS_W) begin : gen_w_byp
      assign m_wdata_o  = s_wdata_i;
      assign m_wstrb_o  = s_wstrb_i;
      assign m_wlast_o  = s_wlast_i;
      assign m_wvalid_o = s_wvalid_i;
      assign s_wready_o = m_wready_i;
    end else begin : gen_w_reg
      logic [W_W-1:0] w_in, w_out;
      assign w_in = {s_wdata_i, s_wstrb_i, s_wlast_i};
      skid_buffer #(.WIDTH(W_W)) u_w (
          .clk_i     (clk_i),
          .rst_ni    (rst_ni),
          .s_valid_i (s_wvalid_i),
          .s_ready_o (s_wready_o),
          .s_data_i  (w_in),
          .m_valid_o (m_wvalid_o),
          .m_ready_i (m_wready_i),
          .m_data_o  (w_out)
      );
      assign {m_wdata_o, m_wstrb_o, m_wlast_o} = w_out;
    end
  endgenerate

  // B Channel
  generate
    if (BYPASS_B) begin : gen_b_byp
      assign s_bid_o    = m_bid_i;
      assign s_bresp_o  = m_bresp_i;
      assign s_bvalid_o = m_bvalid_i;
      assign m_bready_o = s_bready_i;
    end else begin : gen_b_reg
      logic [B_W-1:0] b_in, b_out;
      assign b_in = {m_bid_i, m_bresp_i};
      skid_buffer #(.WIDTH(B_W)) u_b (
          .clk_i     (clk_i),
          .rst_ni    (rst_ni),
          .s_valid_i (m_bvalid_i),
          .s_ready_o (m_bready_o),
          .s_data_i  (b_in),
          .m_valid_o (s_bvalid_o),
          .m_ready_i (s_bready_i),
          .m_data_o  (b_out)
      );
      assign {s_bid_o, s_bresp_o} = b_out;
    end
  endgenerate

  // AR Channel
  generate
    if (BYPASS_AR) begin : gen_ar_byp
      assign m_arid_o    = s_arid_i;
      assign m_araddr_o  = s_araddr_i;
      assign m_arlen_o   = s_arlen_i;
      assign m_arsize_o  = s_arsize_i;
      assign m_arburst_o = s_arburst_i;
      assign m_arqos_o   = s_arqos_i;
      assign m_arvalid_o = s_arvalid_i;
      assign s_arready_o = m_arready_i;
    end else begin : gen_ar_reg
      logic [AX_W-1:0] ar_in, ar_out;
      assign ar_in = {s_arid_i, s_araddr_i, s_arlen_i, s_arsize_i, s_arburst_i, s_arqos_i};
      skid_buffer #(.WIDTH(AX_W)) u_ar (
          .clk_i     (clk_i),
          .rst_ni    (rst_ni),
          .s_valid_i (s_arvalid_i),
          .s_ready_o (s_arready_o),
          .s_data_i  (ar_in),
          .m_valid_o (m_arvalid_o),
          .m_ready_i (m_arready_i),
          .m_data_o  (ar_out)
      );
      assign {m_arid_o, m_araddr_o, m_arlen_o, m_arsize_o, m_arburst_o, m_arqos_o} = ar_out;
    end
  endgenerate

  // R Channel
  generate
    if (BYPASS_R) begin : gen_r_byp
      assign s_rid_o    = m_rid_i;
      assign s_rdata_o  = m_rdata_i;
      assign s_rresp_o  = m_rresp_i;
      assign s_rlast_o  = m_rlast_i;
      assign s_ruser_o  = m_ruser_i;
      assign s_rvalid_o = m_rvalid_i;
      assign m_rready_o = s_rready_i;
    end else begin : gen_r_reg
      logic [R_W-1:0] r_in, r_out;
      assign r_in = {m_rid_i, m_rdata_i, m_rresp_i, m_rlast_i, m_ruser_i};
      skid_buffer #(.WIDTH(R_W)) u_r (
          .clk_i     (clk_i),
          .rst_ni    (rst_ni),
          .s_valid_i (m_rvalid_i),
          .s_ready_o (m_rready_o),
          .s_data_i  (r_in),
          .m_valid_o (s_rvalid_o),
          .m_ready_i (s_rready_i),
          .m_data_o  (r_out)
      );
      assign {s_rid_o, s_rdata_o, s_rresp_o, s_rlast_o, s_ruser_o} = r_out;
    end
  endgenerate

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_slice_ok_w = &{1'b0, clk_i, rst_ni};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : tang_axi4_reg_slice64

`default_nettype wire
`endif // TANG_AXI4_REG_SLICE64_SV_
