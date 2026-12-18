// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// vcu_host_router.sv -- Clean Synchronous Host Router on `clk_sys`:
//   * Accepts:
//       1. `s_axil_bar0_*` : 32-bit AXI4-Lite from PCIe BAR0 (`xdma_0/M_AXI_LITE`)
//       2. `s_axi_full_*`  : 64-bit AXI4 (`0x0000_0000 .. 0xFFFF_FFFF` = 4 GiB)
//                            merged from `xdma_0/M_AXI` and `jtag_axi_0/M_AXI`
//   * Routes:
//       - `addr[31:20] == 12'h000` (`0x0000_0000..0x000F_FFFF`, single-beat)
//         from EITHER `s_axil_bar0_*` OR `s_axi_full_*` (with proper 64b<->32b
//         narrow lane steering on `addr[2]`!) -> `m_axil_*` (32-bit Control BAR)
//       - `addr[31:20] != 12'h000` (`0x2000_0000..0x8FFF_FFFF`, 1..256-beat
//         64-bit INCR bursts) from `s_axi_full_*` -> `m_axi_*` (64-bit Bulk Mem)
// ============================================================================

`ifndef VCU_HOST_ROUTER_SV_
`define VCU_HOST_ROUTER_SV_

`default_nettype none

module vcu_host_router (
    input  logic        clk_i,
    input  logic        rst_i,

    // Port A: 32-Bit AXI4-Lite from PCIe BAR0 (`0x0000_0000 .. 0x000F_FFFF`)
    input  logic        s_bar0_awvalid_i,
    output logic        s_bar0_awready_o,
    input  logic [31:0] s_bar0_awaddr_i,
    input  logic        s_bar0_wvalid_i,
    output logic        s_bar0_wready_o,
    input  logic [31:0] s_bar0_wdata_i,
    input  logic [3:0]  s_bar0_wstrb_i,
    output logic        s_bar0_bvalid_o,
    input  logic        s_bar0_bready_i,
    output logic [1:0]  s_bar0_bresp_o,

    input  logic        s_bar0_arvalid_i,
    output logic        s_bar0_arready_o,
    input  logic [31:0] s_bar0_araddr_i,
    output logic        s_bar0_rvalid_o,
    input  logic        s_bar0_rready_i,
    output logic [31:0] s_bar0_rdata_o,
    output logic [1:0]  s_bar0_rresp_o,

    // Port B: 64-Bit AXI4 Full 4 GiB Space (`xdma_0/M_AXI` + `jtag_axi_0/M_AXI`)
    input  logic        s_full_awvalid_i,
    output logic        s_full_awready_o,
    input  logic [31:0] s_full_awaddr_i,
    input  logic [7:0]  s_full_awlen_i,
    input  logic        s_full_wvalid_i,
    output logic        s_full_wready_o,
    input  logic [63:0] s_full_wdata_i,
    input  logic [7:0]  s_full_wstrb_i,
    input  logic        s_full_wlast_i,
    output logic        s_full_bvalid_o,
    input  logic        s_full_bready_i,
    output logic [1:0]  s_full_bresp_o,

    input  logic        s_full_arvalid_i,
    output logic        s_full_arready_o,
    input  logic [31:0] s_full_araddr_i,
    input  logic [7:0]  s_full_arlen_i,
    output logic        s_full_rvalid_o,
    input  logic        s_full_rready_i,
    output logic [63:0] s_full_rdata_o,
    output logic [1:0]  s_full_rresp_o,
    output logic        s_full_rlast_o,

    // Downstream Master 0: 32-Bit AXI4-Lite Control BAR (`vcu_bench_core.s_axil_*`)
    output logic        m_axil_awvalid_o,
    input  logic        m_axil_awready_i,
    output logic [31:0] m_axil_awaddr_o,
    output logic        m_axil_wvalid_o,
    input  logic        m_axil_wready_i,
    output logic [31:0] m_axil_wdata_o,
    output logic [3:0]  m_axil_wstrb_o,
    input  logic        m_axil_bvalid_i,
    output logic        m_axil_bready_o,
    input  logic [1:0]  m_axil_bresp_i,

    output logic        m_axil_arvalid_o,
    input  logic        m_axil_arready_i,
    output logic [31:0] m_axil_araddr_o,
    input  logic        m_axil_rvalid_i,
    output logic        m_axil_rready_o,
    input  logic [31:0] m_axil_rdata_i,
    input  logic [1:0]  m_axil_rresp_i,

    // Downstream Master 1: 64-Bit AXI4 Bulk Memory (`vcu_bench_core.s_axi_*`)
    output logic        m_axi_awvalid_o,
    input  logic        m_axi_awready_i,
    output logic [31:0] m_axi_awaddr_o,
    output logic [7:0]  m_axi_awlen_o,
    output logic        m_axi_wvalid_o,
    input  logic        m_axi_wready_i,
    output logic [63:0] m_axi_wdata_o,
    output logic [7:0]  m_axi_wstrb_o,
    output logic        m_axi_wlast_o,
    input  logic        m_axi_bvalid_i,
    output logic        m_axi_bready_o,
    input  logic [1:0]  m_axi_bresp_i,

    output logic        m_axi_arvalid_o,
    input  logic        m_axi_arready_i,
    output logic [31:0] m_axi_araddr_o,
    output logic [7:0]  m_axi_arlen_o,
    input  logic        m_axi_rvalid_i,
    output logic        m_axi_rready_o,
    input  logic [63:0] m_axi_rdata_i,
    input  logic [1:0]  m_axi_rresp_i,
    input  logic        m_axi_rlast_i
);

  // --------------------------------------------------------------------------
  // 1. Read Channel Router (1 active `s_full` read + independent `s_bar0` arb)
  // --------------------------------------------------------------------------
  logic full_rd_busy_q, full_rd_is_ctrl_q;
  logic ctrl_rd_busy_q, ctrl_rd_from_full_q;

  wire full_ar_is_ctrl_c = (s_full_araddr_i[31:20] == 12'h000);

  // Arbitrate `m_axil_ar`: BAR0 takes priority if both request simultaneously
  wire bar0_ar_win_c = !ctrl_rd_busy_q && s_bar0_arvalid_i;
  wire full_ctrl_ar_win_c = !ctrl_rd_busy_q && !s_bar0_arvalid_i &&
                            !full_rd_busy_q && s_full_arvalid_i && full_ar_is_ctrl_c;

  assign m_axil_arvalid_o = bar0_ar_win_c || full_ctrl_ar_win_c;
  assign m_axil_araddr_o  = bar0_ar_win_c ? s_bar0_araddr_i : s_full_araddr_i;
  assign s_bar0_arready_o = bar0_ar_win_c && m_axil_arready_i;

  assign m_axi_arvalid_o  = !full_rd_busy_q && s_full_arvalid_i && !full_ar_is_ctrl_c;
  assign m_axi_araddr_o   = s_full_araddr_i;
  assign m_axi_arlen_o    = s_full_arlen_i;

  assign s_full_arready_o = !full_rd_busy_q &&
                            (full_ar_is_ctrl_c ? (full_ctrl_ar_win_c && m_axil_arready_i)
                                               : m_axi_arready_i);

  assign s_bar0_rvalid_o  = ctrl_rd_busy_q && !ctrl_rd_from_full_q && m_axil_rvalid_i;
  assign s_bar0_rdata_o   = m_axil_rdata_i;
  assign s_bar0_rresp_o   = m_axil_rresp_i;

  assign s_full_rvalid_o  = full_rd_busy_q &&
                            (full_rd_is_ctrl_q ? (ctrl_rd_busy_q && ctrl_rd_from_full_q && m_axil_rvalid_i)
                                               : m_axi_rvalid_i);
  // Replicate 32-bit rdata across both 32-bit lanes of the 64-bit AXI bus!
  assign s_full_rdata_o   = full_rd_is_ctrl_q ? {m_axil_rdata_i, m_axil_rdata_i} : m_axi_rdata_i;
  assign s_full_rresp_o   = full_rd_is_ctrl_q ? m_axil_rresp_i : m_axi_rresp_i;
  assign s_full_rlast_o   = full_rd_is_ctrl_q ? 1'b1 : m_axi_rlast_i;

  assign m_axil_rready_o  = ctrl_rd_busy_q && (ctrl_rd_from_full_q ? s_full_rready_i : s_bar0_rready_i);
  assign m_axi_rready_o   = full_rd_busy_q && !full_rd_is_ctrl_q && s_full_rready_i;

  // --------------------------------------------------------------------------
  // 2. Write Channel Router
  // --------------------------------------------------------------------------
  logic full_wr_busy_q, full_wr_is_ctrl_q, full_wr_w_done_q, full_wr_hi_lane_q;
  logic ctrl_wr_busy_q, ctrl_wr_from_full_q, ctrl_wr_aw_done_q, ctrl_wr_w_done_q;

  wire full_aw_is_ctrl_c = (s_full_awaddr_i[31:20] == 12'h000);

  // Start a new control write only when `ctrl_wr_busy_q == 0`
  wire bar0_aw_start_c      = !ctrl_wr_busy_q && s_bar0_awvalid_i;
  wire full_ctrl_aw_start_c = !ctrl_wr_busy_q && !s_bar0_awvalid_i &&
                              !full_wr_busy_q && s_full_awvalid_i && full_aw_is_ctrl_c;

  // Note: `vcu_bench_core` accepts `s_axil_aw` immediately in `AXIL_IDLE`!
  assign m_axil_awvalid_o = bar0_aw_start_c || full_ctrl_aw_start_c ||
                            (ctrl_wr_busy_q && !ctrl_wr_aw_done_q &&
                             (ctrl_wr_from_full_q ? s_full_awvalid_i : s_bar0_awvalid_i));
  assign m_axil_awaddr_o  = (bar0_aw_start_c || (ctrl_wr_busy_q && !ctrl_wr_from_full_q))
                            ? s_bar0_awaddr_i : s_full_awaddr_i;

  assign s_bar0_awready_o = (bar0_aw_start_c || (ctrl_wr_busy_q && !ctrl_wr_from_full_q && !ctrl_wr_aw_done_q))
                            && m_axil_awready_i;

  assign m_axi_awvalid_o  = !full_wr_busy_q && s_full_awvalid_i && !full_aw_is_ctrl_c;
  assign m_axi_awaddr_o   = s_full_awaddr_i;
  assign m_axi_awlen_o    = s_full_awlen_i;

  assign s_full_awready_o = !full_wr_busy_q &&
                            (full_aw_is_ctrl_c ? (full_ctrl_aw_start_c && m_axil_awready_i)
                                               : m_axi_awready_i);

  // Write Data (`W`) Routing (require AW accepted so target & lane `addr[2]` are latched!)
  wire ctrl_w_from_bar0_c = ctrl_wr_busy_q && !ctrl_wr_from_full_q && !ctrl_wr_w_done_q;
  wire ctrl_w_from_full_c = ctrl_wr_busy_q &&  ctrl_wr_from_full_q && !ctrl_wr_w_done_q;

  assign m_axil_wvalid_o  = (ctrl_w_from_bar0_c && s_bar0_wvalid_i) ||
                            (ctrl_w_from_full_c && s_full_wvalid_i);
  assign m_axil_wdata_o   = ctrl_w_from_bar0_c ? s_bar0_wdata_i :
                            (full_wr_hi_lane_q ? s_full_wdata_i[63:32] : s_full_wdata_i[31:0]);
  assign m_axil_wstrb_o   = ctrl_w_from_bar0_c ? s_bar0_wstrb_i :
                            (full_wr_hi_lane_q ? s_full_wstrb_i[7:4]   : s_full_wstrb_i[3:0]);

  assign s_bar0_wready_o  = ctrl_w_from_bar0_c && m_axil_wready_i;

  assign m_axi_wvalid_o   = full_wr_busy_q && !full_wr_is_ctrl_q && !full_wr_w_done_q && s_full_wvalid_i;
  assign m_axi_wdata_o    = s_full_wdata_i;
  assign m_axi_wstrb_o    = s_full_wstrb_i;
  assign m_axi_wlast_o    = s_full_wlast_i;

  assign s_full_wready_o  = full_wr_busy_q && !full_wr_w_done_q &&
                            (full_wr_is_ctrl_q ? (ctrl_w_from_full_c && m_axil_wready_i)
                                               : m_axi_wready_i);

  // Write Response (`B`) Routing
  assign s_bar0_bvalid_o  = ctrl_wr_busy_q && !ctrl_wr_from_full_q && m_axil_bvalid_i;
  assign s_bar0_bresp_o   = m_axil_bresp_i;

  assign s_full_bvalid_o  = full_wr_busy_q &&
                            (full_wr_is_ctrl_q ? (ctrl_wr_busy_q && ctrl_wr_from_full_q && m_axil_bvalid_i)
                                               : m_axi_bvalid_i);
  assign s_full_bresp_o   = full_wr_is_ctrl_q ? m_axil_bresp_i : m_axi_bresp_i;

  assign m_axil_bready_o  = ctrl_wr_busy_q && (ctrl_wr_from_full_q ? s_full_bready_i : s_bar0_bready_i);
  assign m_axi_bready_o   = full_wr_busy_q && !full_wr_is_ctrl_q && s_full_bready_i;

  // --------------------------------------------------------------------------
  // 3. Tracker Registers
  // --------------------------------------------------------------------------
  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      full_rd_busy_q      <= 1'b0;
      full_rd_is_ctrl_q   <= 1'b0;
      ctrl_rd_busy_q      <= 1'b0;
      ctrl_rd_from_full_q <= 1'b0;
      full_wr_busy_q      <= 1'b0;
      full_wr_is_ctrl_q   <= 1'b0;
      full_wr_w_done_q    <= 1'b0;
      full_wr_hi_lane_q   <= 1'b0;
      ctrl_wr_busy_q      <= 1'b0;
      ctrl_wr_from_full_q <= 1'b0;
      ctrl_wr_aw_done_q   <= 1'b0;
      ctrl_wr_w_done_q    <= 1'b0;
    end else begin
      // Read state
      if (!ctrl_rd_busy_q) begin
        if (bar0_ar_win_c && m_axil_arready_i) begin
          ctrl_rd_busy_q      <= 1'b1;
          ctrl_rd_from_full_q <= 1'b0;
        end else if (full_ctrl_ar_win_c && m_axil_arready_i) begin
          ctrl_rd_busy_q      <= 1'b1;
          ctrl_rd_from_full_q <= 1'b1;
        end
      end else if (m_axil_rvalid_i && m_axil_rready_o) begin
        ctrl_rd_busy_q <= 1'b0;
      end

      if (!full_rd_busy_q) begin
        if (s_full_arvalid_i && s_full_arready_o) begin
          full_rd_busy_q    <= 1'b1;
          full_rd_is_ctrl_q <= full_ar_is_ctrl_c;
        end
      end else if (s_full_rvalid_o && s_full_rready_i && s_full_rlast_o) begin
        full_rd_busy_q <= 1'b0;
      end

      // Write state
      if (!ctrl_wr_busy_q) begin
        if (bar0_aw_start_c && m_axil_awready_i) begin
          ctrl_wr_busy_q      <= 1'b1;
          ctrl_wr_from_full_q <= 1'b0;
          ctrl_wr_aw_done_q   <= 1'b1;
          ctrl_wr_w_done_q    <= 1'b0;
        end else if (full_ctrl_aw_start_c && m_axil_awready_i) begin
          ctrl_wr_busy_q      <= 1'b1;
          ctrl_wr_from_full_q <= 1'b1;
          ctrl_wr_aw_done_q   <= 1'b1;
          ctrl_wr_w_done_q    <= 1'b0;
        end
      end else begin
        if (m_axil_wvalid_o && m_axil_wready_i) ctrl_wr_w_done_q <= 1'b1;
        if (m_axil_bvalid_i && m_axil_bready_o) begin
          ctrl_wr_busy_q    <= 1'b0;
          ctrl_wr_aw_done_q <= 1'b0;
          ctrl_wr_w_done_q  <= 1'b0;
        end
      end

      if (!full_wr_busy_q) begin
        if (s_full_awvalid_i && s_full_awready_o) begin
          full_wr_busy_q    <= 1'b1;
          full_wr_is_ctrl_q <= full_aw_is_ctrl_c;
          full_wr_hi_lane_q <= s_full_awaddr_i[2];
          full_wr_w_done_q  <= 1'b0;
        end
      end else begin
        if (s_full_wvalid_i && s_full_wready_o && (full_wr_is_ctrl_q || s_full_wlast_i)) begin
          full_wr_w_done_q <= 1'b1;
        end
        if (s_full_bvalid_o && s_full_bready_i) begin
          full_wr_busy_q   <= 1'b0;
          full_wr_w_done_q <= 1'b0;
        end
      end
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_hr_len_w = |{s_full_awlen_i, s_full_arlen_i};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : vcu_host_router

`default_nettype wire
`endif // VCU_HOST_ROUTER_SV_
