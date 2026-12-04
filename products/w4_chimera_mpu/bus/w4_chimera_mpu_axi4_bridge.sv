// ============================================================================
// w4_chimera_mpu_axi4_bridge.sv -- Production 64-bit AMBA AXI4 Master Bridge
// for MosaicRV W4-Chimera-MPU (I-fetch + D-load/store/AMO/Zacas arbitration).
//
// Features:
//   - Full 64-bit AXI4 Master (AW/W/B/AR/R, ID_W=4, BURST, SIZE, LEN, LOCK,
//     CACHE, PROT, QOS, WSTRB, BRESP/RRESP fault propagation).
//   - Fair round-robin I/D arbitration with zero starvation and zero deadlock.
//   - Strictly registered AXI4 outputs: VALID and payload remain 100% stable
//     until READY handshake (AMBA AXI4 Spec Section A3.2.1).
//   - Decoupled AW and W channel handshakes (supports AW-first, W-first, or
//     simultaneous AW+W acceptance).
//   - Exclusive LOCK propagation (ARLOCK/AWLOCK) for Zacas/Zabha/RV64A atomics.
//   - Zero $mod/$div operators; synthesizable; Verilator -Wall & slang-tidy clean.
//
// Negative-control formal mutant hook:
//   -DW4_AXI4_MUTANT_DROP_VALID_HOLD drops ARVALID after 1 stalled cycle before
//   ARREADY, proved KILLED by verify/axi4_bridge.sby.
// ============================================================================

`ifndef W4_CHIMERA_MPU_AXI4_BRIDGE_SV_
`define W4_CHIMERA_MPU_AXI4_BRIDGE_SV_

`default_nettype none

module w4_chimera_mpu_axi4_bridge #(
    parameter int unsigned ADDR_W      = 64,
    parameter int unsigned DATA_W      = 64,
    parameter int unsigned ID_W        = 4,
    parameter int unsigned REQ_ID_W    = 2,
    parameter int unsigned EPOCH_W     = 7,
    parameter logic [ID_W-1:0] AXI_ID_IMEM = {{(ID_W-1){1'b0}}, 1'b0},
    parameter logic [ID_W-1:0] AXI_ID_DMEM = {{(ID_W-1){1'b0}}, 1'b1},
    // AMBA AXI4 A4.4/A4.7 attribute hygiene controls (default RAM >= 0x8000_0000)
    parameter logic [ADDR_W-1:0] CACHEABLE_BASE        = {{(ADDR_W-32){1'b0}}, 32'h8000_0000},
    parameter logic [ADDR_W-1:0] CACHEABLE_END         = {ADDR_W{1'b1}},
    parameter bit                AXI_CACHE_WB_ALLOC_EN = 1'b1,
    parameter bit                AXI_PROT_NONSECURE    = 1'b0,
    parameter bit                AXI_PROT_PRIV         = 1'b1,
    localparam int unsigned STRB_W     = DATA_W / 8
) (
    input  logic                 clk_i,
    input  logic                 rst_i,

    // ----------------------------------------- Native Instruction Port (Core)
    input  logic                 imem_req_valid_i,
    output logic                 imem_req_ready_o,
    input  logic [ADDR_W-1:0]    imem_req_addr_i,
    input  logic [2:0]           imem_req_size_i,
    input  logic [REQ_ID_W-1:0]  imem_req_id_i,
    input  logic [EPOCH_W-1:0]   imem_req_epoch_i,
    output logic                 imem_rsp_valid_o,
    input  logic                 imem_rsp_ready_i,
    output logic [DATA_W-1:0]    imem_rsp_rdata_o,
    output logic                 imem_rsp_fault_o,
    output logic [REQ_ID_W-1:0]  imem_rsp_id_o,
    output logic [EPOCH_W-1:0]   imem_rsp_epoch_o,
    output logic [2:0]           imem_rsp_len_o,

    // ------------------------------------------------ Native Data Port (Core)
    input  logic                 dmem_req_valid_i,
    output logic                 dmem_req_ready_o,
    input  logic                 dmem_req_we_i,
    input  logic [ADDR_W-1:0]    dmem_req_addr_i,
    input  logic [2:0]           dmem_req_size_i,
    input  logic [STRB_W-1:0]    dmem_req_wstrb_i,
    input  logic [DATA_W-1:0]    dmem_req_wdata_i,
    input  logic                 dmem_req_amo_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [3:0]           dmem_req_amo_op_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic                 dmem_req_aq_i,
    input  logic                 dmem_req_rl_i,
    output logic                 dmem_rsp_valid_o,
    input  logic                 dmem_rsp_ready_i,
    output logic [DATA_W-1:0]    dmem_rsp_rdata_o,
    output logic                 dmem_rsp_fault_o,

    // --------------------------------------------------- AMBA AXI4 Master Bus
    // Write Address Channel (AW)
    output logic [ID_W-1:0]      m_axi_awid_o,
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

    // Write Data Channel (W)
    output logic [DATA_W-1:0]    m_axi_wdata_o,
    output logic [STRB_W-1:0]    m_axi_wstrb_o,
    output logic                 m_axi_wlast_o,
    output logic                 m_axi_wvalid_o,
    input  logic                 m_axi_wready_i,

    // Write Response Channel (B)
    input  logic [ID_W-1:0]      m_axi_bid_i,
    input  logic [1:0]           m_axi_bresp_i,
    input  logic                 m_axi_bvalid_i,
    output logic                 m_axi_bready_o,

    // Read Address Channel (AR)
    output logic [ID_W-1:0]      m_axi_arid_o,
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

    // Read Data Channel (R)
    input  logic [ID_W-1:0]      m_axi_rid_i,
    input  logic [DATA_W-1:0]    m_axi_rdata_i,
    input  logic [1:0]           m_axi_rresp_i,
    input  logic                 m_axi_rlast_i,
    input  logic                 m_axi_rvalid_i,
    output logic                 m_axi_rready_o
`ifdef FORMAL
    ,
    output logic [2:0]           f_state_o,
    output logic                 f_aw_pending_o,
    output logic                 f_w_pending_o,
    output logic                 f_req_is_imem_o,
    output logic                 f_req_split_o,
    output logic                 f_req_beat2_o,
    output logic [2:0]           f_req_addr_low_o,
    output logic [2:0]           f_req_size_o,
    output logic [15:0]          f_rsp_lo16_o,
    output logic [REQ_ID_W-1:0]  f_req_id_o,
    output logic [EPOCH_W-1:0]   f_req_epoch_o,
    output logic                 f_rsp_fault_o
`endif
);

  localparam logic [2:0] ST_IDLE    = 3'd0;
  localparam logic [2:0] ST_RD_REQ  = 3'd1;
  localparam logic [2:0] ST_RD_WAIT = 3'd2;
  localparam logic [2:0] ST_WR_REQ  = 3'd3;
  localparam logic [2:0] ST_WR_WAIT = 3'd4;
  localparam logic [2:0] ST_RSP     = 3'd5;

  localparam logic [1:0] AXI_BURST_INCR  = 2'b01;
  localparam logic [1:0] AXI_RESP_SLVERR = 2'b10;
  localparam logic [1:0] AXI_RESP_DECERR = 2'b11;

  // AMBA AXI4 Section A4.4 Table A4-5 memory type encodings
  localparam logic [3:0] AXI_CACHE_DEV_NB    = 4'b0000; // Device Non-bufferable (MMIO/CLINT/PLIC/UART)
  localparam logic [3:0] AXI_CACHE_NORM_NCNB = 4'b0010; // Normal Non-cacheable Non-bufferable
  localparam logic [3:0] AXI_CACHE_NORM_NCB  = 4'b0011; // Normal Non-cacheable Bufferable
  localparam logic [3:0] AXI_CACHE_WB_RAWA   = 4'b1111; // Write-Back Read & Write-Allocate

  // ----------------------------------------------------------------- State
  logic [2:0]           state_q;
  logic                 rr_dmem_q;       // 1 = prefer DMEM on tie, 0 = prefer IMEM
  logic                 aw_pending_q;
  logic                 w_pending_q;

  // Latched active transaction fields
  logic                 req_is_imem_q;
  logic [ADDR_W-1:0]    req_addr_q;
  logic [2:0]           req_addr_low_q;
  logic [2:0]           req_size_q;
  logic                 req_split_q;     // 2-beat cross-8B narrow IMEM fetch active
  logic                 req_beat2_q;     // 0 = first 8B beat, 1 = second 8B beat
  logic [STRB_W-1:0]    req_wstrb_q;
  logic [DATA_W-1:0]    req_wdata_q;
  logic                 req_amo_q;
  logic                 req_aq_q;
  logic                 req_rl_q;
  logic [REQ_ID_W-1:0]  req_id_q;
  logic [EPOCH_W-1:0]   req_epoch_q;

  // Latched response fields
  logic [DATA_W-1:0]    rsp_rdata_q;
  logic                 rsp_fault_q;

`ifdef W4_AXI4_MUTANT_DROP_VALID_HOLD
  // NEGATIVE CONTROL: drops ARVALID after 1 stalled cycle without ARREADY.
  logic                 mutant_ar_stalled_q;
`endif

  // ------------------------------------------------ Native Port Arbitration
  logic pick_dmem_c;
  logic pick_imem_c;

  always_comb begin : comb_arb
    pick_dmem_c = 1'b0;
    pick_imem_c = 1'b0;
    if (state_q == ST_IDLE) begin
      if (dmem_req_valid_i && (!imem_req_valid_i || rr_dmem_q)) begin
        pick_dmem_c = 1'b1;
      end else if (imem_req_valid_i) begin
        pick_imem_c = 1'b1;
      end
    end
  end

  assign dmem_req_ready_o = pick_dmem_c;
  assign imem_req_ready_o = pick_imem_c;

  // ---------------------------------------------------- AXI4 Channel Outputs
  logic [2:0]        axi_size_c;
  logic              req_is_cacheable_c;
  logic [3:0]        axi_arcache_c;
  logic [3:0]        axi_awcache_c;
  logic [2:0]        axi_arprot_c;
  logic [2:0]        axi_awprot_c;
  logic [3:0]        axi_qos_c;
  logic [ID_W-1:0]   expected_rd_id_c;
  logic              aw_done_c;
  logic              w_done_c;
  logic              imem_crosses_8b_c;
  logic [DATA_W-1:0] imem_shifted_rdata_c;
  logic [DATA_W-1:0] imem_stitched_rdata_c;
  logic              rd_beat_fault_c;

  // Narrow instruction fetches (SZ_WORD at addr[2:0] in {5,6,7}, notably RV32
  // at PC%8==6 under RVC, or SZ_HALF at addr[2:0]==7) straddle an 8-byte AXI4
  // doubleword boundary. Split them into two aligned 64-bit single-beat reads
  // (ARLEN=0, ARSIZE=3'd3) so AXI4 4 KiB burst boundaries are never crossed
  // and upper instruction bytes are stitched accurately.
  assign imem_crosses_8b_c =
      ((imem_req_size_i == 3'd2) && imem_req_addr_i[2] &&
       (imem_req_addr_i[1] || imem_req_addr_i[0])) ||
      ((imem_req_size_i == 3'd1) && (&imem_req_addr_i[2:0]));

  generate
    if (CACHEABLE_END == {ADDR_W{1'b1}}) begin : g_cache_upper_open
      assign req_is_cacheable_c = (req_addr_q >= CACHEABLE_BASE);
    end else begin : g_cache_upper_bounded
      assign req_is_cacheable_c = (req_addr_q >= CACHEABLE_BASE) &&
                                  (req_addr_q <= CACHEABLE_END);
    end
  endgenerate

  // AMBA AXI4 Section A4.4 & A7.2 memory-attribute hygiene:
  //   - Exclusive atomics (`req_amo_q`): Normal Non-cacheable Non-bufferable (4'b0010)
  //     so exclusive monitors receive non-buffered, non-Device transactions.
  //   - Non-cacheable / MMIO data (`!req_is_cacheable_c && !req_is_imem_q`):
  //     Device Non-bufferable (4'b0000) to prevent buffering/merging/prefetch on MMIO.
  //   - Non-cacheable BootROM fetch (`!req_is_cacheable_c && req_is_imem_q`):
  //     Normal Non-cacheable Non-bufferable (4'b0010, idempotent read-only fetch).
  //   - Acquire/Release ordered RAM (`req_aq_q || req_rl_q`):
  //     Normal Non-cacheable Non-bufferable (4'b0010) to avoid early write buffering.
  //   - Normal cacheable RAM: Write-Back Read/Write-Allocate (4'b1111) when enabled.
  always_comb begin : comb_axi_attrs
    if (!req_is_imem_q && req_amo_q) begin
      axi_arcache_c = AXI_CACHE_NORM_NCNB;
    end else if (!req_is_cacheable_c) begin
      axi_arcache_c = req_is_imem_q ? AXI_CACHE_NORM_NCNB : AXI_CACHE_DEV_NB;
    end else if (!req_is_imem_q && (req_aq_q || req_rl_q)) begin
      axi_arcache_c = AXI_CACHE_NORM_NCNB;
    end else begin
      axi_arcache_c = AXI_CACHE_WB_ALLOC_EN ? AXI_CACHE_WB_RAWA : AXI_CACHE_NORM_NCB;
    end

    if (req_amo_q) begin
      axi_awcache_c = AXI_CACHE_NORM_NCNB;
    end else if (!req_is_cacheable_c) begin
      axi_awcache_c = AXI_CACHE_DEV_NB;
    end else if (req_aq_q || req_rl_q) begin
      axi_awcache_c = AXI_CACHE_NORM_NCNB;
    end else begin
      axi_awcache_c = AXI_CACHE_WB_ALLOC_EN ? AXI_CACHE_WB_RAWA : AXI_CACHE_NORM_NCB;
    end

    // AMBA AXI4 Section A4.7: AxPROT = {Instruction/Data, Non-Secure, Privileged}
    axi_awprot_c = {1'b0,          AXI_PROT_NONSECURE, AXI_PROT_PRIV};
    axi_arprot_c = {req_is_imem_q, AXI_PROT_NONSECURE, AXI_PROT_PRIV};
  end

  assign axi_size_c           = (req_size_q <= 3'd3) ? req_size_q : 3'd3;
  assign axi_qos_c            = req_amo_q ? 4'hF : 4'h0;
  assign expected_rd_id_c     = req_is_imem_q ? AXI_ID_IMEM : AXI_ID_DMEM;
  assign aw_done_c            = !aw_pending_q || m_axi_awready_i;
  assign w_done_c             = !w_pending_q  || m_axi_wready_i;
  assign imem_shifted_rdata_c = m_axi_rdata_i >> {req_addr_low_q, 3'b000};
  assign rd_beat_fault_c      = (m_axi_rresp_i == AXI_RESP_SLVERR) ||
                                (m_axi_rresp_i == AXI_RESP_DECERR) ||
                                (m_axi_rid_i != expected_rd_id_c);

  always_comb begin : comb_imem_stitch
    case (req_addr_low_q)
      3'd5:    imem_stitched_rdata_c = {32'd0, m_axi_rdata_i[7:0],  rsp_rdata_q[23:0]};
      3'd6:    imem_stitched_rdata_c = {32'd0, m_axi_rdata_i[15:0], rsp_rdata_q[15:0]};
      default: imem_stitched_rdata_c = {32'd0, m_axi_rdata_i[23:0], rsp_rdata_q[7:0]};
    endcase
  end

  // Write Address Channel (AW) — single-beat INCR matching native 64b core port
  assign m_axi_awvalid_o = (state_q == ST_WR_REQ) && aw_pending_q;
  assign m_axi_awid_o    = AXI_ID_DMEM;
  assign m_axi_awaddr_o  = req_addr_q;
  assign m_axi_awlen_o   = 8'd0;
  assign m_axi_awsize_o  = axi_size_c;
  assign m_axi_awburst_o = AXI_BURST_INCR;
  assign m_axi_awlock_o  = req_amo_q;
  assign m_axi_awcache_o = axi_awcache_c;
  assign m_axi_awprot_o  = axi_awprot_c;
  assign m_axi_awqos_o   = axi_qos_c;

  // Write Data Channel (W)
  assign m_axi_wvalid_o  = (state_q == ST_WR_REQ) && w_pending_q;
  assign m_axi_wdata_o   = req_wdata_q;
  assign m_axi_wstrb_o   = req_wstrb_q;
  assign m_axi_wlast_o   = 1'b1;

  // Write Response Channel (B)
  assign m_axi_bready_o  = (state_q == ST_WR_WAIT);

  // Read Address Channel (AR) — single-beat INCR (2-beat split on PC%8 in {5,6,7})
`ifdef W4_AXI4_MUTANT_DROP_VALID_HOLD
  assign m_axi_arvalid_o = (state_q == ST_RD_REQ) && !mutant_ar_stalled_q;
`else
  assign m_axi_arvalid_o = (state_q == ST_RD_REQ);
`endif
  assign m_axi_arid_o    = expected_rd_id_c;
  assign m_axi_araddr_o  = req_addr_q;
  assign m_axi_arlen_o   = 8'd0;
  assign m_axi_arsize_o  = req_is_imem_q ? 3'd3 : axi_size_c;
  assign m_axi_arburst_o = AXI_BURST_INCR;
  assign m_axi_arlock_o  = (!req_is_imem_q) && req_amo_q;
  assign m_axi_arcache_o = axi_arcache_c;
  assign m_axi_arprot_o  = axi_arprot_c;
  assign m_axi_arqos_o   = axi_qos_c;

  // Read Data Channel (R)
  assign m_axi_rready_o  = (state_q == ST_RD_WAIT);

  // ------------------------------------------------ Native Response Outputs
  assign imem_rsp_valid_o = (state_q == ST_RSP) && req_is_imem_q;
  assign imem_rsp_rdata_o = rsp_rdata_q;
  assign imem_rsp_fault_o = rsp_fault_q;
  assign imem_rsp_id_o    = req_id_q;
  assign imem_rsp_epoch_o = req_epoch_q;
  assign imem_rsp_len_o   = (req_size_q >= 3'd3)
                          ? 3'd4
                          : ((rsp_rdata_q[1:0] == 2'b11) ? 3'd4 : 3'd2);

  assign dmem_rsp_valid_o = (state_q == ST_RSP) && !req_is_imem_q;
  assign dmem_rsp_rdata_o = rsp_rdata_q;
  assign dmem_rsp_fault_o = rsp_fault_q;

`ifdef FORMAL
  assign f_state_o        = state_q;
  assign f_aw_pending_o   = aw_pending_q;
  assign f_w_pending_o    = w_pending_q;
  assign f_req_is_imem_o  = req_is_imem_q;
  assign f_req_split_o    = req_split_q;
  assign f_req_beat2_o    = req_beat2_q;
  assign f_req_addr_low_o = req_addr_low_q;
  assign f_req_size_o     = req_size_q;
  assign f_rsp_lo16_o     = rsp_rdata_q[15:0];
  assign f_req_id_o       = req_id_q;
  assign f_req_epoch_o    = req_epoch_q;
  assign f_rsp_fault_o    = rsp_fault_q;
`endif

  // ------------------------------------------------------------ FSM Updates
  always_ff @(posedge clk_i) begin : ff_axi4_fsm
    if (rst_i) begin
      state_q       <= ST_IDLE;
      rr_dmem_q     <= 1'b1;
      aw_pending_q  <= 1'b0;
      w_pending_q   <= 1'b0;
      req_is_imem_q  <= 1'b0;
      req_addr_q     <= {ADDR_W{1'b0}};
      req_addr_low_q <= 3'd0;
      req_size_q     <= 3'd0;
      req_split_q    <= 1'b0;
      req_beat2_q    <= 1'b0;
      req_wstrb_q   <= {STRB_W{1'b0}};
      req_wdata_q   <= {DATA_W{1'b0}};
      req_amo_q     <= 1'b0;
      req_aq_q      <= 1'b0;
      req_rl_q      <= 1'b0;
      req_id_q      <= {REQ_ID_W{1'b0}};
      req_epoch_q   <= {EPOCH_W{1'b0}};
      rsp_rdata_q   <= {DATA_W{1'b0}};
      rsp_fault_q   <= 1'b0;
`ifdef W4_AXI4_MUTANT_DROP_VALID_HOLD
      mutant_ar_stalled_q <= 1'b0;
`endif
    end else begin
`ifdef W4_AXI4_MUTANT_DROP_VALID_HOLD
      if ((state_q == ST_RD_REQ) && !m_axi_arready_i) begin
        mutant_ar_stalled_q <= 1'b1;
      end else begin
        mutant_ar_stalled_q <= 1'b0;
      end
`endif

      case (state_q)
        ST_IDLE: begin
          aw_pending_q <= 1'b0;
          w_pending_q  <= 1'b0;
          if (pick_dmem_c) begin
            req_is_imem_q  <= 1'b0;
            req_addr_q     <= dmem_req_addr_i;
            req_addr_low_q <= dmem_req_addr_i[2:0];
            req_size_q     <= dmem_req_size_i;
            req_split_q    <= 1'b0;
            req_beat2_q    <= 1'b0;
            req_wstrb_q    <= dmem_req_wstrb_i;
            req_wdata_q    <= dmem_req_wdata_i;
            req_amo_q      <= dmem_req_amo_i;
            req_aq_q       <= dmem_req_aq_i;
            req_rl_q       <= dmem_req_rl_i;
            rr_dmem_q      <= 1'b0;
            if (dmem_req_we_i) begin
              aw_pending_q <= 1'b1;
              w_pending_q  <= 1'b1;
              state_q      <= ST_WR_REQ;
            end else begin
              state_q      <= ST_RD_REQ;
            end
          end else if (pick_imem_c) begin
            req_is_imem_q  <= 1'b1;
            req_addr_q     <= {imem_req_addr_i[ADDR_W-1:3], 3'b000};
            req_addr_low_q <= imem_req_addr_i[2:0];
            req_size_q     <= imem_req_size_i;
            req_split_q    <= imem_crosses_8b_c;
            req_beat2_q    <= 1'b0;
            req_wstrb_q    <= {STRB_W{1'b0}};
            req_wdata_q    <= {DATA_W{1'b0}};
            req_amo_q      <= 1'b0;
            req_aq_q       <= 1'b0;
            req_rl_q       <= 1'b0;
            req_id_q       <= imem_req_id_i;
            req_epoch_q    <= imem_req_epoch_i;
            rr_dmem_q      <= 1'b1;
            state_q        <= ST_RD_REQ;
          end
        end

        ST_RD_REQ: begin
          if (m_axi_arvalid_o && m_axi_arready_i) begin
            state_q <= ST_RD_WAIT;
          end
        end

        ST_RD_WAIT: begin
          if (m_axi_rvalid_i && m_axi_rready_o && m_axi_rlast_i) begin
            if (req_is_imem_q && req_split_q && !req_beat2_q && !rd_beat_fault_c) begin
              rsp_rdata_q <= imem_shifted_rdata_c;
              req_addr_q  <= {req_addr_q[ADDR_W-1:3] + {{(ADDR_W-4){1'b0}}, 1'b1}, 3'b000};
              req_beat2_q <= 1'b1;
              state_q     <= ST_RD_REQ;
            end else begin
              if (req_is_imem_q && req_split_q && req_beat2_q) begin
                rsp_rdata_q <= imem_stitched_rdata_c;
              end else if (req_is_imem_q && (req_size_q < 3'd3)) begin
                rsp_rdata_q <= imem_shifted_rdata_c;
              end else begin
                rsp_rdata_q <= m_axi_rdata_i;
              end
              rsp_fault_q <= rd_beat_fault_c;
              req_split_q <= 1'b0;
              req_beat2_q <= 1'b0;
              state_q     <= ST_RSP;
            end
          end
        end

        ST_WR_REQ: begin
          if (aw_pending_q && m_axi_awready_i) begin
            aw_pending_q <= 1'b0;
          end
          if (w_pending_q && m_axi_wready_i) begin
            w_pending_q <= 1'b0;
          end
          if (aw_done_c && w_done_c) begin
            state_q <= ST_WR_WAIT;
          end
        end

        ST_WR_WAIT: begin
          if (m_axi_bvalid_i && m_axi_bready_o) begin
            rsp_rdata_q <= {DATA_W{1'b0}};
            rsp_fault_q <= (m_axi_bresp_i == AXI_RESP_SLVERR) ||
                           (m_axi_bresp_i == AXI_RESP_DECERR) ||
                           (m_axi_bid_i != AXI_ID_DMEM);
            state_q     <= ST_RSP;
          end
        end

        ST_RSP: begin
          if ((req_is_imem_q && imem_rsp_ready_i) ||
              (!req_is_imem_q && dmem_rsp_ready_i)) begin
            state_q <= ST_IDLE;
          end
        end

        default: begin
          state_q      <= ST_IDLE;
          aw_pending_q <= 1'b0;
          w_pending_q  <= 1'b0;
        end
      endcase
    end
  end

endmodule : w4_chimera_mpu_axi4_bridge

`default_nettype wire
`endif // W4_CHIMERA_MPU_AXI4_BRIDGE_SV_
