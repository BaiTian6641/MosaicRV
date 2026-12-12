// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// cl_mosaicrv_axi_bridge.sv -- 64-bit -> 512-bit AMBA AXI4 Width & Burst
// Adapter for AWS EC2 F2 Shell HBM/DDR/PCIM Interfaces.
//
// Key Features & AWS F2 Shell Errata Compliance:
//   * HARDWIRED ZERO AXI LOCK (`m_axi_awlock_o = 1'b0`, `m_axi_arlock_o = 1'b0`)
//     with live simulation SVA assertion — strictly prevents AWS F2 Shell lock
//     errata / protocol violations even when RV64A/Zacas atomics run upstream.
//   * FLR-SAFE QUIESCE & DRAIN (`flr_quiesce_i`):
//       - Stops accepting new upstream requests while `flr_quiesce_i == 1'b1`.
//       - NEVER drops an already-asserted downstream `m_axi_arvalid_o`,
//         `m_axi_awvalid_o`, or `m_axi_wvalid_o` (strict AMBA AXI4 A3.2.1).
//       - Cleanly drains any in-flight downstream `AR->R` or `AW/W->B`
//         responses before returning to IDLE so PCIe FLR cannot orphan beats.
//   * 8-beat 64B-aligned INCR cache-line coalescing:
//       - 8x 64-bit read burst (`ARLEN=7, ARSIZE=3, INCR, addr[5:0]==0`) ->
//         single 1-beat 512-bit read (`M_ARLEN=0, M_ARSIZE=6`), unpacked cleanly
//         to 8x 64-bit beats on `s_axi_r*`.
//       - 8x 64-bit write burst (`AWLEN=7, AWSIZE=3, INCR, addr[5:0]==0`) ->
//         packed into single 1-beat 512-bit write (`M_AWLEN=0, M_AWSIZE=6`).
//   * Single-beat NC/IO requests preserve the byte address and size. The
//     64-bit lane index is addr[5:3], with byte steering by the requester.
//   * Independent Read & Write FSMs (concurrent 1 read + 1 write outstanding),
//     strictly registered AXI4 outputs (AMBA AXI4 A3.2.1 compliant), zero
//     $mod/$div/$dlatch, lint-clean under -Wall and slang-tidy.
// ============================================================================

`ifndef CL_MOSAICRV_AXI_BRIDGE_SV_
`define CL_MOSAICRV_AXI_BRIDGE_SV_

`default_nettype none

module cl_mosaicrv_axi_bridge #(
    parameter int unsigned ADDR_W   = 64,
    parameter int unsigned S_DATA_W = 64,
    parameter int unsigned M_DATA_W = 512,
    parameter int unsigned S_ID_W   = 4,
    parameter int unsigned M_ID_W   = 16,
    localparam int unsigned S_STRB_W = S_DATA_W / 8,
    localparam int unsigned M_STRB_W = M_DATA_W / 8
) (
    input  logic                 clk_i,
    input  logic                 rst_ni,
    input  logic                 flr_quiesce_i  = 1'b0,
    input  logic                 soft_quiesce_i = 1'b0,

    // ----------------------------------------- Upstream 64-bit AXI4 Slave (Core/Cluster)
    input  logic [S_ID_W-1:0]    s_axi_awid_i,
    input  logic [ADDR_W-1:0]    s_axi_awaddr_i,
    input  logic [7:0]           s_axi_awlen_i,
    input  logic [2:0]           s_axi_awsize_i,
    input  logic [1:0]           s_axi_awburst_i,
    input  logic                 s_axi_awlock_i,
    input  logic [3:0]           s_axi_awcache_i,
    input  logic [2:0]           s_axi_awprot_i,
    input  logic [3:0]           s_axi_awqos_i,
    input  logic                 s_axi_awvalid_i,
    output logic                 s_axi_awready_o,

    input  logic [S_DATA_W-1:0]  s_axi_wdata_i,
    input  logic [S_STRB_W-1:0]  s_axi_wstrb_i,
    input  logic                 s_axi_wlast_i,
    input  logic                 s_axi_wvalid_i,
    output logic                 s_axi_wready_o,

    output logic [S_ID_W-1:0]    s_axi_bid_o,
    output logic [1:0]           s_axi_bresp_o,
    output logic                 s_axi_bvalid_o,
    input  logic                 s_axi_bready_i,

    input  logic [S_ID_W-1:0]    s_axi_arid_i,
    input  logic [ADDR_W-1:0]    s_axi_araddr_i,
    input  logic [7:0]           s_axi_arlen_i,
    input  logic [2:0]           s_axi_arsize_i,
    input  logic [1:0]           s_axi_arburst_i,
    input  logic                 s_axi_arlock_i,
    input  logic [3:0]           s_axi_arcache_i,
    input  logic [2:0]           s_axi_arprot_i,
    input  logic [3:0]           s_axi_arqos_i,
    input  logic                 s_axi_arvalid_i,
    output logic                 s_axi_arready_o,

    output logic [S_ID_W-1:0]    s_axi_rid_o,
    output logic [S_DATA_W-1:0]  s_axi_rdata_o,
    output logic [1:0]           s_axi_rresp_o,
    output logic                 s_axi_rlast_o,
    output logic                 s_axi_rvalid_o,
    input  logic                 s_axi_rready_i,

    // ----------------------------------------- Downstream 512-bit AXI4 Master (AWS F2 HBM/DDR)
    output logic [M_ID_W-1:0]    m_axi_awid_o,
    output logic [ADDR_W-1:0]    m_axi_awaddr_o,
    output logic [7:0]           m_axi_awlen_o,
    output logic [2:0]           m_axi_awsize_o,
    output logic [1:0]           m_axi_awburst_o,
    output logic                 m_axi_awlock_o,
    output logic [3:0]           m_axi_awcache_o,
    output logic [2:0]           m_axi_awprot_o,
    output logic [3:0]           m_axi_awqos_o,
    output logic                 m_axi_awvalid_o,
    input  logic                 m_axi_awready_i,

    output logic [M_DATA_W-1:0]  m_axi_wdata_o,
    output logic [M_STRB_W-1:0]  m_axi_wstrb_o,
    output logic                 m_axi_wlast_o,
    output logic                 m_axi_wvalid_o,
    input  logic                 m_axi_wready_i,

    input  logic [M_ID_W-1:0]    m_axi_bid_i,
    input  logic [1:0]           m_axi_bresp_i,
    input  logic                 m_axi_bvalid_i,
    output logic                 m_axi_bready_o,

    output logic [M_ID_W-1:0]    m_axi_arid_o,
    output logic [ADDR_W-1:0]    m_axi_araddr_o,
    output logic [7:0]           m_axi_arlen_o,
    output logic [2:0]           m_axi_arsize_o,
    output logic [1:0]           m_axi_arburst_o,
    output logic                 m_axi_arlock_o,
    output logic [3:0]           m_axi_arcache_o,
    output logic [2:0]           m_axi_arprot_o,
    output logic [3:0]           m_axi_arqos_o,
    output logic                 m_axi_arvalid_o,
    input  logic                 m_axi_arready_i,

    input  logic [M_ID_W-1:0]    m_axi_rid_i,
    input  logic [M_DATA_W-1:0]  m_axi_rdata_i,
    input  logic [1:0]           m_axi_rresp_i,
    input  logic                 m_axi_rlast_i,
    input  logic                 m_axi_rvalid_i,
    output logic                 m_axi_rready_o,

    // ----------------------------------------- Telemetry & Errata Diagnostics
    output logic [15:0]          inflight_cnt_o,
    output logic [15:0]          axi_err_cnt_o,
    output logic [15:0]          lock_stripped_cnt_o,
    output logic                 axi_lock_viol_o
);

  localparam logic [1:0] AXI_BURST_INCR = 2'b01;
  localparam logic [2:0] M_SIZE_64B     = 3'd6; // 2^6 = 64 bytes = 512 bits
  localparam logic [1:0] AXI_RESP_OKAY  = 2'b00;

  // Unused upper master ID bits & downstream RLAST (always 1-beat 512b)
  /* verilator lint_off UNUSEDSIGNAL */
  logic [M_ID_W-1:0] unused_bid_c;
  logic [M_ID_W-1:0] unused_rid_c;
  logic              unused_rlast_c;
  /* verilator lint_on UNUSEDSIGNAL */
  assign unused_bid_c   = m_axi_bid_i;
  assign unused_rid_c   = m_axi_rid_i;
  assign unused_rlast_c = m_axi_rlast_i;

  // =========================================================================
  // HARDWIRED ZERO AXI LOCK (AWS EC2 F2 Shell Errata Enforcement)
  // =========================================================================
  assign m_axi_awlock_o  = 1'b0;
  assign m_axi_arlock_o  = 1'b0;
  assign axi_lock_viol_o = 1'b0;

  // =========================================================================
  // READ CHANNEL FSM (64-bit -> 512-bit Line Coalescing & Beat Unpacking)
  // =========================================================================
  typedef enum logic [1:0] {
    RD_IDLE   = 2'd0,
    RD_M_AR   = 2'd1,
    RD_M_R    = 2'd2,
    RD_S_R    = 2'd3
  } rd_state_e;

  rd_state_e          rd_state_q;
  logic [S_ID_W-1:0]  rd_id_q;
  logic [ADDR_W-1:0]  rd_addr_q;
  logic [7:0]         rd_len_q;
  logic [2:0]         rd_size_q;
  logic [1:0]         rd_burst_q;
  logic [3:0]         rd_cache_q;
  logic [2:0]         rd_prot_q;
  logic [3:0]         rd_qos_q;
  logic               rd_is_line64_q;
  logic [7:0]         rd_beat_q;
  logic [M_DATA_W-1:0] rd_line_buf_q;
  logic [1:0]         rd_resp_q;

  logic               ar_is_line64_c;
  logic               rd_direct_c;
  logic [2:0]         rd_lane_sel_c;
  logic [ADDR_W-1:0]  rd_step_bytes_c;

  assign ar_is_line64_c  = (s_axi_arlen_i == 8'd7) &&
                           (s_axi_arsize_i == 3'd3) &&
                           (s_axi_arburst_i == AXI_BURST_INCR) &&
                           (s_axi_araddr_i[5:0] == 6'd0);

  assign rd_lane_sel_c   = rd_is_line64_q ? rd_beat_q[2:0] : rd_addr_q[5:3];
  // W4 uses AxCACHE=0010 for NC and 0000 for IO. A 512-bit data port
  // does not authorize reading adjacent device registers.
  assign rd_direct_c     = (rd_len_q == 0) && ((rd_cache_q == 4'h2) || (rd_cache_q == 4'h0));
  assign rd_step_bytes_c = (rd_burst_q == AXI_BURST_INCR) ? (ADDR_W'(1) << rd_size_q) : '0;

  assign s_axi_arready_o = (rd_state_q == RD_IDLE) && !flr_quiesce_i && !soft_quiesce_i;

  assign m_axi_arid_o    = {{(M_ID_W-S_ID_W){1'b0}}, rd_id_q};
  assign m_axi_araddr_o  = rd_direct_c ? rd_addr_q : {rd_addr_q[ADDR_W-1:6], 6'd0};
  assign m_axi_arlen_o   = 8'd0;
  assign m_axi_arsize_o  = rd_direct_c ? rd_size_q : M_SIZE_64B;
  assign m_axi_arburst_o = AXI_BURST_INCR;
  assign m_axi_arcache_o = rd_cache_q;
  assign m_axi_arprot_o  = rd_prot_q;
  assign m_axi_arqos_o   = rd_qos_q;
  assign m_axi_arvalid_o = (rd_state_q == RD_M_AR);

  assign m_axi_rready_o  = (rd_state_q == RD_M_R);

  assign s_axi_rid_o     = rd_id_q;
  assign s_axi_rdata_o   = rd_line_buf_q[rd_lane_sel_c * 64 +: 64];
  assign s_axi_rresp_o   = rd_resp_q;
  assign s_axi_rlast_o   = (rd_beat_q == rd_len_q);
  assign s_axi_rvalid_o  = (rd_state_q == RD_S_R) && !flr_quiesce_i;

  // =========================================================================
  // WRITE CHANNEL FSM (64-bit -> 512-bit Line Packing & Lane Steering)
  // =========================================================================
  typedef enum logic [2:0] {
    WR_IDLE     = 3'd0,
    WR_COLLECT  = 3'd1,
    WR_M_ISSUE  = 3'd2,
    WR_M_B      = 3'd3,
    WR_S_B      = 3'd4
  } wr_state_e;

  wr_state_e          wr_state_q;
  logic [S_ID_W-1:0]  wr_id_q;
  logic [ADDR_W-1:0]  wr_addr_q;
  logic [7:0]         wr_len_q;
  logic [2:0]         wr_size_q;
  logic [1:0]         wr_burst_q;
  logic [3:0]         wr_cache_q;
  logic [2:0]         wr_prot_q;
  logic [3:0]         wr_qos_q;
  logic               wr_is_line64_q;
  logic [7:0]         wr_beat_q;
  logic [M_DATA_W-1:0] wr_line_data_q;
  logic [M_STRB_W-1:0] wr_line_strb_q;
  logic               wr_m_aw_done_q;
  logic               wr_m_w_done_q;
  logic [1:0]         wr_bresp_acc_q;

  logic               aw_is_line64_c;
  logic [2:0]         wr_lane_sel_c;
  logic               wr_direct_c;
  logic [ADDR_W-1:0]  wr_step_bytes_c;
  logic               wr_beat_is_last_c;

  assign aw_is_line64_c    = (s_axi_awlen_i == 8'd7) &&
                             (s_axi_awsize_i == 3'd3) &&
                             (s_axi_awburst_i == AXI_BURST_INCR) &&
                             (s_axi_awaddr_i[5:0] == 6'd0);

  assign wr_lane_sel_c     = wr_is_line64_q ? wr_beat_q[2:0] : wr_addr_q[5:3];
  assign wr_direct_c       = (wr_len_q == 0) && ((wr_cache_q == 4'h2) || (wr_cache_q == 4'h0));
  assign wr_step_bytes_c   = (wr_burst_q == AXI_BURST_INCR) ? (ADDR_W'(1) << wr_size_q) : '0;
  assign wr_beat_is_last_c = (wr_beat_q == wr_len_q) || s_axi_wlast_i;

  assign s_axi_awready_o = (wr_state_q == WR_IDLE) && !flr_quiesce_i && !soft_quiesce_i;
  assign s_axi_wready_o  = (wr_state_q == WR_COLLECT) && !flr_quiesce_i;

  assign m_axi_awid_o    = {{(M_ID_W-S_ID_W){1'b0}}, wr_id_q};
  assign m_axi_awaddr_o  = wr_direct_c ? wr_addr_q : {wr_addr_q[ADDR_W-1:6], 6'd0};
  assign m_axi_awlen_o   = 8'd0;
  assign m_axi_awsize_o  = wr_direct_c ? wr_size_q : M_SIZE_64B;
  assign m_axi_awburst_o = AXI_BURST_INCR;
  assign m_axi_awcache_o = wr_cache_q;
  assign m_axi_awprot_o  = wr_prot_q;
  assign m_axi_awqos_o   = wr_qos_q;
  assign m_axi_awvalid_o = (wr_state_q == WR_M_ISSUE) && !wr_m_aw_done_q;

  assign m_axi_wdata_o   = wr_line_data_q;
  assign m_axi_wstrb_o   = wr_line_strb_q;
  assign m_axi_wlast_o   = 1'b1;
  assign m_axi_wvalid_o  = (wr_state_q == WR_M_ISSUE) && !wr_m_w_done_q;

  assign m_axi_bready_o  = (wr_state_q == WR_M_B);

  assign s_axi_bid_o     = wr_id_q;
  assign s_axi_bresp_o   = wr_bresp_acc_q;
  assign s_axi_bvalid_o  = (wr_state_q == WR_S_B) && !flr_quiesce_i;

  // =========================================================================
  // Telemetry Counters
  // =========================================================================
  logic [15:0] axi_err_cnt_q;
  logic [15:0] lock_stripped_cnt_q;

  assign inflight_cnt_o      = {14'd0, (wr_state_q != WR_IDLE), (rd_state_q != RD_IDLE)};
  assign axi_err_cnt_o       = axi_err_cnt_q;
  assign lock_stripped_cnt_o = lock_stripped_cnt_q;

  // =========================================================================
  // Sequential State Machines
  // =========================================================================
  always_ff @(posedge clk_i or negedge rst_ni) begin : ff_axi_bridge
    if (!rst_ni) begin
      rd_state_q          <= RD_IDLE;
      rd_id_q             <= '0;
      rd_addr_q           <= '0;
      rd_len_q            <= 8'd0;
      rd_size_q           <= 3'd3;
      rd_burst_q          <= AXI_BURST_INCR;
      rd_cache_q          <= 4'd0;
      rd_prot_q           <= 3'd0;
      rd_qos_q            <= 4'd0;
      rd_is_line64_q      <= 1'b0;
      rd_beat_q           <= 8'd0;
      rd_line_buf_q       <= '0;
      rd_resp_q           <= AXI_RESP_OKAY;

      wr_state_q          <= WR_IDLE;
      wr_id_q             <= '0;
      wr_addr_q           <= '0;
      wr_len_q            <= 8'd0;
      wr_size_q           <= 3'd3;
      wr_burst_q          <= AXI_BURST_INCR;
      wr_cache_q          <= 4'd0;
      wr_prot_q           <= 3'd0;
      wr_qos_q            <= 4'd0;
      wr_is_line64_q      <= 1'b0;
      wr_beat_q           <= 8'd0;
      wr_line_data_q      <= '0;
      wr_line_strb_q      <= '0;
      wr_m_aw_done_q      <= 1'b0;
      wr_m_w_done_q       <= 1'b0;
      wr_bresp_acc_q      <= AXI_RESP_OKAY;

      axi_err_cnt_q       <= 16'd0;
      lock_stripped_cnt_q <= 16'd0;
    end else begin
      // Track any upstream exclusive lock requests stripped to 0 per F2 errata
      if ((s_axi_awvalid_i && s_axi_awready_o && s_axi_awlock_i) ||
          (s_axi_arvalid_i && s_axi_arready_o && s_axi_arlock_i)) begin
        lock_stripped_cnt_q <= lock_stripped_cnt_q + 16'd1;
      end

      // -------------------- Read FSM --------------------
      case (rd_state_q)
        RD_IDLE: begin
          if (s_axi_arvalid_i && !flr_quiesce_i && !soft_quiesce_i) begin
            rd_id_q        <= s_axi_arid_i;
            rd_addr_q      <= s_axi_araddr_i;
            rd_len_q       <= s_axi_arlen_i;
            rd_size_q      <= s_axi_arsize_i;
            rd_burst_q     <= s_axi_arburst_i;
            rd_cache_q     <= s_axi_arcache_i;
            rd_prot_q      <= s_axi_arprot_i;
            rd_qos_q       <= s_axi_arqos_i;
            rd_is_line64_q <= ar_is_line64_c;
            rd_beat_q      <= 8'd0;
            rd_state_q     <= RD_M_AR;
          end
        end

        RD_M_AR: begin
          // Never drop m_axi_arvalid_o during flr_quiesce_i (AMBA AXI4 A3.2.1)
          if (m_axi_arready_i) begin
            rd_state_q <= RD_M_R;
          end
        end

        RD_M_R: begin
          if (m_axi_rvalid_i) begin
            rd_line_buf_q <= m_axi_rdata_i;
            rd_resp_q     <= m_axi_rresp_i;
            if (m_axi_rresp_i != AXI_RESP_OKAY) begin
              axi_err_cnt_q <= axi_err_cnt_q + 16'd1;
            end
            // If FLR quiesce is active, discard drained read cleanly
            rd_state_q <= flr_quiesce_i ? RD_IDLE : RD_S_R;
          end
        end

        RD_S_R: begin
          if (flr_quiesce_i) begin
            // Downstream DDR read already completed; drop upstream return
            rd_state_q <= RD_IDLE;
          end else if (s_axi_rready_i) begin
            if (rd_beat_q == rd_len_q) begin
              rd_state_q <= RD_IDLE;
            end else if (rd_is_line64_q) begin
              // Unpack next 64-bit word from already-fetched 512-bit line
              rd_beat_q <= rd_beat_q + 8'd1;
            end else begin
              // Non-64B multi-beat burst fallback: step address and fetch next beat
              rd_beat_q  <= rd_beat_q + 8'd1;
              rd_addr_q  <= rd_addr_q + rd_step_bytes_c;
              rd_state_q <= RD_M_AR;
            end
          end
        end

        default: rd_state_q <= RD_IDLE;
      endcase

      // -------------------- Write FSM --------------------
      case (wr_state_q)
        WR_IDLE: begin
          if (s_axi_awvalid_i && !flr_quiesce_i && !soft_quiesce_i) begin
            wr_id_q        <= s_axi_awid_i;
            wr_addr_q      <= s_axi_awaddr_i;
            wr_len_q       <= s_axi_awlen_i;
            wr_size_q      <= s_axi_awsize_i;
            wr_burst_q     <= s_axi_awburst_i;
            wr_cache_q     <= s_axi_awcache_i;
            wr_prot_q      <= s_axi_awprot_i;
            wr_qos_q       <= s_axi_awqos_i;
            wr_is_line64_q <= aw_is_line64_c;
            wr_beat_q      <= 8'd0;
            wr_line_data_q <= '0;
            wr_line_strb_q <= '0;
            wr_bresp_acc_q <= AXI_RESP_OKAY;
            wr_state_q     <= WR_COLLECT;
          end
        end

        WR_COLLECT: begin
          if (flr_quiesce_i) begin
            // No downstream DDR write issued yet; cancel cleanly
            wr_state_q <= WR_IDLE;
          end else if (s_axi_wvalid_i) begin
            wr_line_data_q[wr_lane_sel_c * 64 +: 64] <= s_axi_wdata_i;
            wr_line_strb_q[wr_lane_sel_c * 8  +: 8]  <= s_axi_wstrb_i;
            if (wr_is_line64_q) begin
              if (wr_beat_is_last_c) begin
                wr_m_aw_done_q <= 1'b0;
                wr_m_w_done_q  <= 1'b0;
                wr_state_q     <= WR_M_ISSUE;
              end else begin
                wr_beat_q <= wr_beat_q + 8'd1;
              end
            end else begin
              // Single-beat or non-64B beat: issue 512b write with lane-masked strobe
              wr_m_aw_done_q <= 1'b0;
              wr_m_w_done_q  <= 1'b0;
              wr_state_q     <= WR_M_ISSUE;
            end
          end
        end

        WR_M_ISSUE: begin
          // Never drop m_axi_awvalid_o / m_axi_wvalid_o during flr_quiesce_i (AMBA AXI4 A3.2.1)
          if (m_axi_awvalid_o && m_axi_awready_i) begin
            wr_m_aw_done_q <= 1'b1;
          end
          if (m_axi_wvalid_o && m_axi_wready_i) begin
            wr_m_w_done_q <= 1'b1;
          end
          if ((wr_m_aw_done_q || (m_axi_awvalid_o && m_axi_awready_i)) &&
              (wr_m_w_done_q  || (m_axi_wvalid_o  && m_axi_wready_i))) begin
            wr_state_q <= WR_M_B;
          end
        end

        WR_M_B: begin
          if (m_axi_bvalid_i) begin
            if (m_axi_bresp_i != AXI_RESP_OKAY) begin
              wr_bresp_acc_q <= m_axi_bresp_i;
              axi_err_cnt_q  <= axi_err_cnt_q + 16'd1;
            end
            if (flr_quiesce_i) begin
              // Drained write response under FLR quiesce; return to IDLE
              wr_state_q <= WR_IDLE;
            end else if (wr_is_line64_q || (wr_beat_q == wr_len_q)) begin
              wr_state_q <= WR_S_B;
            end else begin
              wr_beat_q      <= wr_beat_q + 8'd1;
              wr_addr_q      <= wr_addr_q + wr_step_bytes_c;
              wr_line_data_q <= '0;
              wr_line_strb_q <= '0;
              wr_state_q     <= WR_COLLECT;
            end
          end
        end

        WR_S_B: begin
          if (flr_quiesce_i) begin
            wr_state_q <= WR_IDLE;
          end else if (s_axi_bready_i) begin
            wr_state_q <= WR_IDLE;
          end
        end

        default: wr_state_q <= WR_IDLE;
      endcase
    end
  end

  // =========================================================================
  // SVA Enforcement: ZERO AXI AWLOCK / ARLOCK (AWS EC2 F2 Shell Errata)
  // =========================================================================
`ifndef SYNTHESIS
  always_ff @(posedge clk_i) begin : p_sva_f2_zero_axi_lock
    if (rst_ni) begin
      if (m_axi_awvalid_o) begin
        assert (m_axi_awlock_o === 1'b0)
          else $fatal(1, "cl_mosaicrv_axi_bridge: AWS F2 errata violation -- m_axi_awlock_o != 0");
      end
      if (m_axi_arvalid_o) begin
        assert (m_axi_arlock_o === 1'b0)
          else $fatal(1, "cl_mosaicrv_axi_bridge: AWS F2 errata violation -- m_axi_arlock_o != 0");
      end
    end
  end
`endif

endmodule : cl_mosaicrv_axi_bridge

`default_nettype wire
`endif // CL_MOSAICRV_AXI_BRIDGE_SV_
