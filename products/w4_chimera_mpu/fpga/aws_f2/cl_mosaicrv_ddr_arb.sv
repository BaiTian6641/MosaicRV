// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// cl_mosaicrv_ddr_arb.sv -- 2-to-1 512-bit AMBA AXI4 Arbiter & FLR Quiesce
// Boundary for AWS EC2 F2 Shell DDR/HBM Channel.
//
// Arbitrates:
//   * Slave 0 (Priority): AWS F2 Shell Host DMA PCIS (`sh_cl_dma_pcis_*`)
//     for host-to-DRAM RV64 ELF loading and golden signature readback.
//   * Slave 1: MosaicRV Core 512-bit Bridge (`cl_mosaicrv_axi_bridge`).
//
// Guarantees:
//   * Independent Read & Write channels (concurrent 512b Read + 512b Write).
//   * 100% registered downstream `m_axi_*` outputs (strict AMBA AXI4 A3.2.1:
//     VALID and payload NEVER drop or change once asserted until READY).
//   * HARDWIRED ZERO `m_axi_awlock_o` / `m_axi_arlock_o` + live SVA.
//   * FLR-Safe Quiesce (`flr_quiesce_i`): blocks new Slave 0/1 admissions,
//     holds active `cl_sh_ddr_*` handshakes strictly stable until DDR responds,
//     drains in-flight responses cleanly, and signals `ddr_busy_o == 1'b0`
//     ONLY once every outstanding DDR read and write has fully completed!
//
// Strictly synthesizable SystemVerilog; zero $mod/$div/$dlatch;
// Lint-clean under -Wall and slang-tidy.
// ============================================================================

`ifndef CL_MOSAICRV_DDR_ARB_SV_
`define CL_MOSAICRV_DDR_ARB_SV_

`default_nettype none

module cl_mosaicrv_ddr_arb #(
    parameter int unsigned ADDR_W   = 64,
    parameter int unsigned DATA_W   = 512,
    parameter int unsigned S0_ID_W  = 6,   // AWS F2 sh_cl_dma_pcis_* ID width
    parameter int unsigned S1_ID_W  = 16,  // Core bridge ID width (uses lower bits)
    parameter int unsigned M_ID_W   = 16,  // AWS F2 cl_sh_ddr_* ID width
    localparam int unsigned STRB_W  = DATA_W / 8
) (
    input  logic                 clk_i,
    input  logic                 rst_ni,
    input  logic                 flr_quiesce_i,

    // ----------------------------------------- Slave 0: AWS F2 Host DMA PCIS
    input  logic [S0_ID_W-1:0]   s0_awid_i,
    input  logic [ADDR_W-1:0]    s0_awaddr_i,
    input  logic [7:0]           s0_awlen_i,
    input  logic [2:0]           s0_awsize_i,
    input  logic                 s0_awvalid_i,
    output logic                 s0_awready_o,

    input  logic [DATA_W-1:0]    s0_wdata_i,
    input  logic [STRB_W-1:0]    s0_wstrb_i,
    input  logic                 s0_wlast_i,
    input  logic                 s0_wvalid_i,
    output logic                 s0_wready_o,

    output logic [S0_ID_W-1:0]   s0_bid_o,
    output logic [1:0]           s0_bresp_o,
    output logic                 s0_bvalid_o,
    input  logic                 s0_bready_i,

    input  logic [S0_ID_W-1:0]   s0_arid_i,
    input  logic [ADDR_W-1:0]    s0_araddr_i,
    input  logic [7:0]           s0_arlen_i,
    input  logic [2:0]           s0_arsize_i,
    input  logic                 s0_arvalid_i,
    output logic                 s0_arready_o,

    output logic [S0_ID_W-1:0]   s0_rid_o,
    output logic [DATA_W-1:0]    s0_rdata_o,
    output logic [1:0]           s0_rresp_o,
    output logic                 s0_rlast_o,
    output logic                 s0_rvalid_o,
    input  logic                 s0_rready_i,

    // ----------------------------------------- Slave 1: MosaicRV Core 512b Bridge
    input  logic [S1_ID_W-1:0]   s1_awid_i,
    input  logic [ADDR_W-1:0]    s1_awaddr_i,
    input  logic [7:0]           s1_awlen_i,
    input  logic [2:0]           s1_awsize_i,
    input  logic [1:0]           s1_awburst_i,
    input  logic [3:0]           s1_awcache_i,
    input  logic [2:0]           s1_awprot_i,
    input  logic [3:0]           s1_awqos_i,
    input  logic                 s1_awvalid_i,
    output logic                 s1_awready_o,

    input  logic [DATA_W-1:0]    s1_wdata_i,
    input  logic [STRB_W-1:0]    s1_wstrb_i,
    input  logic                 s1_wlast_i,
    input  logic                 s1_wvalid_i,
    output logic                 s1_wready_o,

    output logic [S1_ID_W-1:0]   s1_bid_o,
    output logic [1:0]           s1_bresp_o,
    output logic                 s1_bvalid_o,
    input  logic                 s1_bready_i,

    input  logic [S1_ID_W-1:0]   s1_arid_i,
    input  logic [ADDR_W-1:0]    s1_araddr_i,
    input  logic [7:0]           s1_arlen_i,
    input  logic [2:0]           s1_arsize_i,
    input  logic [1:0]           s1_arburst_i,
    input  logic [3:0]           s1_arcache_i,
    input  logic [2:0]           s1_arprot_i,
    input  logic [3:0]           s1_arqos_i,
    input  logic                 s1_arvalid_i,
    output logic                 s1_arready_o,

    output logic [S1_ID_W-1:0]   s1_rid_o,
    output logic [DATA_W-1:0]    s1_rdata_o,
    output logic [1:0]           s1_rresp_o,
    output logic                 s1_rlast_o,
    output logic                 s1_rvalid_o,
    input  logic                 s1_rready_i,

    // ----------------------------------------- Master: AWS F2 Shell DDR/HBM 512b
    output logic [M_ID_W-1:0]    m_awid_o,
    output logic [ADDR_W-1:0]    m_awaddr_o,
    output logic [7:0]           m_awlen_o,
    output logic [2:0]           m_awsize_o,
    output logic [1:0]           m_awburst_o,
    output logic                 m_awlock_o,
    output logic [3:0]           m_awcache_o,
    output logic [2:0]           m_awprot_o,
    output logic [3:0]           m_awqos_o,
    output logic                 m_awvalid_o,
    input  logic                 m_awready_i,

    output logic [DATA_W-1:0]    m_wdata_o,
    output logic [STRB_W-1:0]    m_wstrb_o,
    output logic                 m_wlast_o,
    output logic                 m_wvalid_o,
    input  logic                 m_wready_i,

    input  logic [M_ID_W-1:0]    m_bid_i,
    input  logic [1:0]           m_bresp_i,
    input  logic                 m_bvalid_i,
    output logic                 m_bready_o,

    output logic [M_ID_W-1:0]    m_arid_o,
    output logic [ADDR_W-1:0]    m_araddr_o,
    output logic [7:0]           m_arlen_o,
    output logic [2:0]           m_arsize_o,
    output logic [1:0]           m_arburst_o,
    output logic                 m_arlock_o,
    output logic [3:0]           m_arcache_o,
    output logic [2:0]           m_arprot_o,
    output logic [3:0]           m_arqos_o,
    output logic                 m_arvalid_o,
    input  logic                 m_arready_i,

    input  logic [M_ID_W-1:0]    m_rid_i,
    input  logic [DATA_W-1:0]    m_rdata_i,
    input  logic [1:0]           m_rresp_i,
    input  logic                 m_rlast_i,
    input  logic                 m_rvalid_i,
    output logic                 m_rready_o,

    // ----------------------------------------- Status & FLR Quiesce Telemetry
    output logic                 ddr_busy_o,
    output logic                 pcis_busy_o,
    output logic [15:0]          inflight_cnt_o
);

  localparam logic [1:0] AXI_BURST_INCR = 2'b01;
  localparam logic [1:0] AXI_RESP_OKAY  = 2'b00;

  /* verilator lint_off UNUSEDSIGNAL */
  logic [M_ID_W-1:0] unused_m_bid_c;
  logic [M_ID_W-1:0] unused_m_rid_c;
  logic              unused_s1_awid_top_c;
  logic              unused_s1_arid_top_c;
  /* verilator lint_on UNUSEDSIGNAL */
  assign unused_m_bid_c       = m_bid_i;
  assign unused_m_rid_c       = m_rid_i;
  assign unused_s1_awid_top_c = s1_awid_i[S1_ID_W-1];
  assign unused_s1_arid_top_c = s1_arid_i[S1_ID_W-1];

  // Hardwired ZERO AXI LOCK per AWS F2 Shell Errata
  assign m_awlock_o = 1'b0;
  assign m_arlock_o = 1'b0;

  // =========================================================================
  // 1. READ ARBITER FSM (100% Registered Master & Slave Outputs)
  // =========================================================================
  typedef enum logic [1:0] {
    RA_IDLE   = 2'd0,
    RA_FWD_AR = 2'd1,
    RA_WAIT_R = 2'd2,
    RA_RET_R  = 2'd3
  } ra_state_e;

  ra_state_e           ra_state_q;
  logic                ra_sel_q;      // 0 = PCIS (s0), 1 = Core (s1)
  logic [M_ID_W-1:0]   ra_id_q;
  logic [ADDR_W-1:0]   ra_addr_q;
  logic [7:0]          ra_len_q;
  logic [2:0]          ra_size_q;
  logic [1:0]          ra_burst_q;
  logic [3:0]          ra_cache_q;
  logic [2:0]          ra_prot_q;
  logic [3:0]          ra_qos_q;
  logic [DATA_W-1:0]   ra_rdata_q;
  logic [1:0]          ra_rresp_q;
  logic                ra_rlast_q;

  assign s0_arready_o = (ra_state_q == RA_IDLE) && !flr_quiesce_i;
  assign s1_arready_o = (ra_state_q == RA_IDLE) && !flr_quiesce_i && !s0_arvalid_i;

  assign m_arid_o     = ra_id_q;
  assign m_araddr_o   = ra_addr_q;
  assign m_arlen_o    = ra_len_q;
  assign m_arsize_o   = ra_size_q;
  assign m_arburst_o  = ra_burst_q;
  assign m_arcache_o  = ra_cache_q;
  assign m_arprot_o   = ra_prot_q;
  assign m_arqos_o    = ra_qos_q;
  assign m_arvalid_o  = (ra_state_q == RA_FWD_AR);
  assign m_rready_o   = (ra_state_q == RA_WAIT_R);

  assign s0_rid_o     = ra_id_q[S0_ID_W-1:0];
  assign s0_rdata_o   = ra_rdata_q;
  assign s0_rresp_o   = ra_rresp_q;
  assign s0_rlast_o   = ra_rlast_q;
  assign s0_rvalid_o  = (ra_state_q == RA_RET_R) && (ra_sel_q == 1'b0);

  assign s1_rid_o     = {1'b0, ra_id_q[S1_ID_W-2:0]};
  assign s1_rdata_o   = ra_rdata_q;
  assign s1_rresp_o   = ra_rresp_q;
  assign s1_rlast_o   = ra_rlast_q;
  assign s1_rvalid_o  = (ra_state_q == RA_RET_R) && (ra_sel_q == 1'b1) && !flr_quiesce_i;

  // =========================================================================
  // 2. WRITE ARBITER FSM (100% Registered Master & Slave Outputs, Multi-Beat)
  // =========================================================================
  typedef enum logic [1:0] {
    WA_IDLE   = 2'd0,
    WA_FWD    = 2'd1,
    WA_WAIT_B = 2'd2,
    WA_RET_B  = 2'd3
  } wa_state_e;

  wa_state_e           wa_state_q;
  logic                wa_sel_q;      // 0 = PCIS (s0), 1 = Core (s1)
  logic [M_ID_W-1:0]   wa_id_q;
  logic [ADDR_W-1:0]   wa_addr_q;
  logic [7:0]          wa_len_q;
  logic [2:0]          wa_size_q;
  logic [1:0]          wa_burst_q;
  logic [3:0]          wa_cache_q;
  logic [2:0]          wa_prot_q;
  logic [3:0]          wa_qos_q;

  logic                wa_m_aw_valid_q;
  logic                wa_m_w_valid_q;
  logic [DATA_W-1:0]   wa_m_wdata_q;
  logic [STRB_W-1:0]   wa_m_wstrb_q;
  logic                wa_m_wlast_q;
  logic                wa_w_last_cap_q;
  logic                wa_w_last_sent_q;
  logic [1:0]          wa_bresp_q;

  logic                w_buf_can_take_c;
  logic                s_sel_wvalid_c;
  logic [DATA_W-1:0]   s_sel_wdata_c;
  logic [STRB_W-1:0]   s_sel_wstrb_c;
  logic                s_sel_wlast_c;

  assign s0_awready_o = (wa_state_q == WA_IDLE) && !flr_quiesce_i;
  assign s1_awready_o = (wa_state_q == WA_IDLE) && !flr_quiesce_i && !s0_awvalid_i;

  assign w_buf_can_take_c = !wa_w_last_cap_q && (!wa_m_w_valid_q || m_wready_i);
  assign s0_wready_o      = (wa_state_q == WA_FWD) && (wa_sel_q == 1'b0) && w_buf_can_take_c;
  assign s1_wready_o      = (wa_state_q == WA_FWD) && (wa_sel_q == 1'b1) && w_buf_can_take_c;

  assign s_sel_wvalid_c   = (wa_sel_q == 1'b0) ? s0_wvalid_i : s1_wvalid_i;
  assign s_sel_wdata_c    = (wa_sel_q == 1'b0) ? s0_wdata_i  : s1_wdata_i;
  assign s_sel_wstrb_c    = (wa_sel_q == 1'b0) ? s0_wstrb_i  : s1_wstrb_i;
  assign s_sel_wlast_c    = (wa_sel_q == 1'b0) ? s0_wlast_i  : s1_wlast_i;

  assign m_awid_o     = wa_id_q;
  assign m_awaddr_o   = wa_addr_q;
  assign m_awlen_o    = wa_len_q;
  assign m_awsize_o   = wa_size_q;
  assign m_awburst_o  = wa_burst_q;
  assign m_awcache_o  = wa_cache_q;
  assign m_awprot_o   = wa_prot_q;
  assign m_awqos_o    = wa_qos_q;
  assign m_awvalid_o  = (wa_state_q == WA_FWD) && wa_m_aw_valid_q;

  assign m_wdata_o    = wa_m_wdata_q;
  assign m_wstrb_o    = wa_m_wstrb_q;
  assign m_wlast_o    = wa_m_wlast_q;
  assign m_wvalid_o   = (wa_state_q == WA_FWD) && wa_m_w_valid_q;
  assign m_bready_o   = (wa_state_q == WA_WAIT_B);

  assign s0_bid_o     = wa_id_q[S0_ID_W-1:0];
  assign s0_bresp_o   = wa_bresp_q;
  assign s0_bvalid_o  = (wa_state_q == WA_RET_B) && (wa_sel_q == 1'b0);

  assign s1_bid_o     = {1'b0, wa_id_q[S1_ID_W-2:0]};
  assign s1_bresp_o   = wa_bresp_q;
  assign s1_bvalid_o  = (wa_state_q == WA_RET_B) && (wa_sel_q == 1'b1) && !flr_quiesce_i;

  // =========================================================================
  // 3. Status & FLR Quiesce Reporting
  // =========================================================================
  logic rd_active_c;
  logic wr_active_c;
  assign rd_active_c    = (ra_state_q != RA_IDLE);
  assign wr_active_c    = (wa_state_q != WA_IDLE);
  assign ddr_busy_o     = rd_active_c || wr_active_c;
  assign pcis_busy_o    = (rd_active_c && (ra_sel_q == 1'b0)) ||
                          (wr_active_c && (wa_sel_q == 1'b0));
  assign inflight_cnt_o = {14'd0, wr_active_c, rd_active_c};

  // =========================================================================
  // 4. Sequential Logic
  // =========================================================================
  always_ff @(posedge clk_i or negedge rst_ni) begin : ff_ddr_arb
    if (!rst_ni) begin
      ra_state_q       <= RA_IDLE;
      ra_sel_q         <= 1'b0;
      ra_id_q          <= '0;
      ra_addr_q        <= '0;
      ra_len_q         <= 8'd0;
      ra_size_q        <= 3'd6;
      ra_burst_q       <= AXI_BURST_INCR;
      ra_cache_q       <= 4'd0;
      ra_prot_q        <= 3'd0;
      ra_qos_q         <= 4'd0;
      ra_rdata_q       <= '0;
      ra_rresp_q       <= AXI_RESP_OKAY;
      ra_rlast_q       <= 1'b0;

      wa_state_q       <= WA_IDLE;
      wa_sel_q         <= 1'b0;
      wa_id_q          <= '0;
      wa_addr_q        <= '0;
      wa_len_q         <= 8'd0;
      wa_size_q        <= 3'd6;
      wa_burst_q       <= AXI_BURST_INCR;
      wa_cache_q       <= 4'd0;
      wa_prot_q        <= 3'd0;
      wa_qos_q         <= 4'd0;
      wa_m_aw_valid_q  <= 1'b0;
      wa_m_w_valid_q   <= 1'b0;
      wa_m_wdata_q     <= '0;
      wa_m_wstrb_q     <= '0;
      wa_m_wlast_q     <= 1'b0;
      wa_w_last_cap_q  <= 1'b0;
      wa_w_last_sent_q <= 1'b0;
      wa_bresp_q       <= AXI_RESP_OKAY;
    end else begin
      // -------------------- Read Arbiter --------------------
      case (ra_state_q)
        RA_IDLE: begin
          if (!flr_quiesce_i) begin
            if (s0_arvalid_i) begin
              ra_sel_q   <= 1'b0;
              ra_id_q    <= {1'b1, {(M_ID_W-1-S0_ID_W){1'b0}}, s0_arid_i};
              ra_addr_q  <= s0_araddr_i;
              ra_len_q   <= s0_arlen_i;
              ra_size_q  <= s0_arsize_i;
              ra_burst_q <= AXI_BURST_INCR;
              ra_cache_q <= 4'd0;
              ra_prot_q  <= 3'd0;
              ra_qos_q   <= 4'd0;
              ra_state_q <= RA_FWD_AR;
            end else if (s1_arvalid_i) begin
              ra_sel_q   <= 1'b1;
              ra_id_q    <= {1'b0, s1_arid_i[M_ID_W-2:0]};
              ra_addr_q  <= s1_araddr_i;
              ra_len_q   <= s1_arlen_i;
              ra_size_q  <= s1_arsize_i;
              ra_burst_q <= s1_arburst_i;
              ra_cache_q <= s1_arcache_i;
              ra_prot_q  <= s1_arprot_i;
              ra_qos_q   <= s1_arqos_i;
              ra_state_q <= RA_FWD_AR;
            end
          end
        end

        RA_FWD_AR: begin
          // Hold m_arvalid_o stable until m_arready_i even under FLR quiesce
          if (m_arready_i) begin
            ra_state_q <= RA_WAIT_R;
          end
        end

        RA_WAIT_R: begin
          if (m_rvalid_i) begin
            ra_rdata_q <= m_rdata_i;
            ra_rresp_q <= m_rresp_i;
            ra_rlast_q <= m_rlast_i;
            if (flr_quiesce_i && (ra_sel_q == 1'b1)) begin
              // Drain Core beats directly without waiting for Core rready
              if (m_rlast_i) begin
                ra_state_q <= RA_IDLE;
              end
            end else begin
              ra_state_q <= RA_RET_R;
            end
          end
        end

        RA_RET_R: begin
          if (flr_quiesce_i && (ra_sel_q == 1'b1)) begin
            ra_state_q <= ra_rlast_q ? RA_IDLE : RA_WAIT_R;
          end else if ((ra_sel_q == 1'b0) ? s0_rready_i : s1_rready_i) begin
            ra_state_q <= ra_rlast_q ? RA_IDLE : RA_WAIT_R;
          end
        end

        default: ra_state_q <= RA_IDLE;
      endcase

      // -------------------- Write Arbiter --------------------
      case (wa_state_q)
        WA_IDLE: begin
          if (!flr_quiesce_i) begin
            if (s0_awvalid_i) begin
              wa_sel_q         <= 1'b0;
              wa_id_q          <= {1'b1, {(M_ID_W-1-S0_ID_W){1'b0}}, s0_awid_i};
              wa_addr_q        <= s0_awaddr_i;
              wa_len_q         <= s0_awlen_i;
              wa_size_q        <= s0_awsize_i;
              wa_burst_q       <= AXI_BURST_INCR;
              wa_cache_q       <= 4'd0;
              wa_prot_q        <= 3'd0;
              wa_qos_q         <= 4'd0;
              wa_m_aw_valid_q  <= 1'b1;
              wa_m_w_valid_q   <= 1'b0;
              wa_w_last_cap_q  <= 1'b0;
              wa_w_last_sent_q <= 1'b0;
              wa_state_q       <= WA_FWD;
            end else if (s1_awvalid_i) begin
              wa_sel_q         <= 1'b1;
              wa_id_q          <= {1'b0, s1_awid_i[M_ID_W-2:0]};
              wa_addr_q        <= s1_awaddr_i;
              wa_len_q         <= s1_awlen_i;
              wa_size_q        <= s1_awsize_i;
              wa_burst_q       <= s1_awburst_i;
              wa_cache_q       <= s1_awcache_i;
              wa_prot_q        <= s1_awprot_i;
              wa_qos_q         <= s1_awqos_i;
              wa_m_aw_valid_q  <= 1'b1;
              wa_m_w_valid_q   <= 1'b0;
              wa_w_last_cap_q  <= 1'b0;
              wa_w_last_sent_q <= 1'b0;
              wa_state_q       <= WA_FWD;
            end
          end
        end

        WA_FWD: begin
          logic aw_done_next_c;
          logic w_last_sent_next_c;

          aw_done_next_c     = !wa_m_aw_valid_q || m_awready_i;
          w_last_sent_next_c = wa_w_last_sent_q || (wa_m_w_valid_q && m_wready_i && wa_m_wlast_q);

          if (wa_m_aw_valid_q && m_awready_i) begin
            wa_m_aw_valid_q <= 1'b0;
          end

          if (wa_m_w_valid_q && m_wready_i && wa_m_wlast_q) begin
            wa_w_last_sent_q <= 1'b1;
          end

          if (w_buf_can_take_c && s_sel_wvalid_c) begin
            wa_m_w_valid_q <= 1'b1;
            wa_m_wdata_q   <= s_sel_wdata_c;
            wa_m_wstrb_q   <= s_sel_wstrb_c;
            wa_m_wlast_q   <= s_sel_wlast_c;
            if (s_sel_wlast_c) begin
              wa_w_last_cap_q <= 1'b1;
            end
          end else if (wa_m_w_valid_q && m_wready_i) begin
            wa_m_w_valid_q <= 1'b0;
          end

          if (aw_done_next_c && w_last_sent_next_c) begin
            wa_state_q <= WA_WAIT_B;
          end
        end

        WA_WAIT_B: begin
          if (m_bvalid_i) begin
            wa_bresp_q <= m_bresp_i;
            if (flr_quiesce_i && (wa_sel_q == 1'b1)) begin
              wa_state_q <= WA_IDLE;
            end else begin
              wa_state_q <= WA_RET_B;
            end
          end
        end

        WA_RET_B: begin
          if (flr_quiesce_i && (wa_sel_q == 1'b1)) begin
            wa_state_q <= WA_IDLE;
          end else if ((wa_sel_q == 1'b0) ? s0_bready_i : s1_bready_i) begin
            wa_state_q <= WA_IDLE;
          end
        end

        default: wa_state_q <= WA_IDLE;
      endcase
    end
  end

  // =========================================================================
  // SVA Enforcement: ZERO AXI AWLOCK / ARLOCK (AWS EC2 F2 Shell Errata)
  // =========================================================================
`ifndef SYNTHESIS
  always_ff @(posedge clk_i) begin : p_sva_f2_arb_zero_lock
    if (rst_ni) begin
      if (m_awvalid_o) begin
        assert (m_awlock_o === 1'b0)
          else $fatal(1, "cl_mosaicrv_ddr_arb: AWS F2 errata violation -- m_awlock_o != 0");
      end
      if (m_arvalid_o) begin
        assert (m_arlock_o === 1'b0)
          else $fatal(1, "cl_mosaicrv_ddr_arb: AWS F2 errata violation -- m_arlock_o != 0");
      end
    end
  end
`endif

endmodule : cl_mosaicrv_ddr_arb

`default_nettype wire
`endif // CL_MOSAICRV_DDR_ARB_SV_
