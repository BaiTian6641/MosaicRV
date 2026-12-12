// ============================================================================
// w4_chimera_mpu_axi4_bridge.sv -- Production 64-bit AMBA AXI4 Master Bridge
// for MosaicRV W4-Chimera-MPU (I-fetch + D-load/store/AMO/Zacas arbitration).
//
// Features:
//   - Full 64-bit AXI4 Master (AW/W/B/AR/R, ID_W=4, BURST, SIZE, LEN, LOCK,
//     CACHE, PROT, QOS, WSTRB, BRESP/RRESP fault propagation).
//   - 8-beat 64B INCR burst mode (`ARLEN=7` / `AWLEN=7`, `AxSIZE=3'd3`) for
//     cacheable 64B-aligned line refills and dirty writebacks, with strict
//     single-beat (`ARLEN=0` / `AWLEN=0`) fallback for MMIO, BootROM, AMO,
//     acquire/release, partial-strobe, narrow, and unaligned accesses.
//   - Multi-outstanding AXI4 concurrency: independent IMEM (`ARID=0`) and
//     DMEM (`ARID=1`) read streams + independent DMEM write channel (`AWID=1`),
//     up to 2 concurrent outstanding AXI4 reads + 1 concurrent AXI4 write with
//     exact 64B line-level coherence / RAW hazard interlocking.
//   - Strictly registered AXI4 AR/AW/W outputs: VALID and payload remain 100%
//     stable until READY handshake (AMBA AXI4 Spec Section A3.2.1).
//   - Decoupled AW and W channel handshakes (supports AW-first, W-first, or
//     simultaneous AW+W acceptance across single-beat and 8-beat write bursts).
//   - Exclusive LOCK propagation (ARLOCK/AWLOCK) for Zacas/Zabha/RV64A atomics.
//   - Full AMBA AXI4 A4.4/A4.7/A7.2 AxCACHE/AxPROT memory-attribute hygiene.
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
    // 8-beat 64B INCR burst read/write coalescing enable (default enabled)
    parameter bit                BURST_64B_EN          = 1'b1,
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
    output logic                 m_axi_rready_o,

    // --------------------------------- Wave 24 P0-19: Coherent Snoop Sideband
    // Invalidates the 64B IMEM/DMEM prefetch line buffers on external snoop.
    input  logic                 snoop_inv_valid_i = 1'b0,
    input  logic                 snoop_inv_all_i   = 1'b0,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [ADDR_W-1:0]    snoop_inv_pa_i    = {ADDR_W{1'b0}},
    /* verilator lint_on UNUSEDSIGNAL */
    // Wave 24 P0-18: Svpbmt attribute for DMEM requests (0=PMA/WB, 1=NC, 2=IO)
    input  logic [1:0]           dmem_req_pbmt_i   = 2'd0
`ifdef FORMAL
    ,
    output logic [1:0]           f_im_state_o,
    output logic [1:0]           f_dm_rd_state_o,
    output logic [2:0]           f_wr_state_o,
    output logic                 f_ar_valid_o,
    output logic                 f_ar_is_imem_o,
    output logic                 f_im_ar_pending_o,
    output logic                 f_dm_ar_pending_o,
    output logic                 f_im_ar_burst_o,
    output logic                 f_dm_ar_burst_o,
    output logic                 f_im_axi_rd_busy_o,
    output logic                 f_dm_axi_rd_busy_o,
    output logic                 f_im_axi_burst_o,
    output logic                 f_dm_axi_burst_o,
    output logic [2:0]           f_im_axi_beat_o,
    output logic [2:0]           f_dm_axi_beat_o,
    output logic                 f_im_lbuf_valid_o,
    output logic                 f_dm_lbuf_valid_o,
    output logic [7:0]           f_im_lbuf_beat_v_o,
    output logic [7:0]           f_dm_lbuf_beat_v_o,
    output logic                 f_aw_pending_o,
    output logic                 f_w_pending_o,
    output logic [2:0]           f_wr_len_o,
    output logic [2:0]           f_w_beat_o,
    output logic [3:0]           f_wr_cnt_o,
    output logic [3:0]           f_wr_rsp_rem_o,
    output logic                 f_im_split_o,
    output logic                 f_im_beat2_o,
    output logic [2:0]           f_im_addr_low_o,
    output logic [2:0]           f_im_size_o,
    output logic [15:0]          f_im_rsp_lo16_o,
    output logic [REQ_ID_W-1:0]  f_im_id_o,
    output logic [EPOCH_W-1:0]   f_im_epoch_o,
    output logic                 f_im_rsp_fault_o,
    output logic                 f_dm_rsp_fault_o,
    output logic                 f_wr_rsp_fault_o,
    output logic                 f_im_burst_attrs_ok_o,
    output logic                 f_dm_burst_attrs_ok_o,
    output logic                 f_wr_burst_attrs_ok_o,
    output logic                 f_dm_cache_match_o,
    output logic                 f_wr_cache_match_o
`endif
);

  // --------------------------------------------------------- Local Constants
  localparam logic [1:0] IM_IDLE     = 2'd0;
  localparam logic [1:0] IM_RD_WAIT  = 2'd1;
  localparam logic [1:0] IM_BUF_WAIT = 2'd2;
  localparam logic [1:0] IM_RSP      = 2'd3;

  localparam logic [1:0] DM_RD_IDLE     = 2'd0;
  localparam logic [1:0] DM_RD_WAIT     = 2'd1;
  localparam logic [1:0] DM_RD_BUF_WAIT = 2'd2;
  localparam logic [1:0] DM_RD_RSP      = 2'd3;

  localparam logic [2:0] WR_IDLE    = 3'd0;
  localparam logic [2:0] WR_COLLECT = 3'd1;
  localparam logic [2:0] WR_REQ     = 3'd2;
  localparam logic [2:0] WR_WAIT    = 3'd3;
  localparam logic [2:0] WR_RSP     = 3'd4;

  localparam logic [1:0] AXI_BURST_INCR  = 2'b01;
  localparam logic [1:0] AXI_RESP_OKAY   = 2'b00;
  localparam logic [1:0] AXI_RESP_EXOKAY = 2'b01;
  localparam logic [1:0] AXI_RESP_SLVERR = 2'b10;
  localparam logic [1:0] AXI_RESP_DECERR = 2'b11;

  // AMBA AXI4 Section A4.4 Table A4-5 memory type encodings
  localparam logic [3:0] AXI_CACHE_DEV_NB    = 4'b0000; // Device Non-bufferable (MMIO)
  localparam logic [3:0] AXI_CACHE_NORM_NCNB = 4'b0010; // Normal Non-cacheable Non-bufferable
  localparam logic [3:0] AXI_CACHE_NORM_NCB  = 4'b0011; // Normal Non-cacheable Bufferable
  localparam logic [3:0] AXI_CACHE_WB_RAWA   = 4'b1111; // Write-Back Read & Write-Allocate

  localparam int unsigned LINE_HI_W = ADDR_W - 6;

  // --------------------------------------------------- Bulk Data Buffers (Unreset)
  logic [DATA_W-1:0] im_lbuf_data_q [0:7];
  logic [DATA_W-1:0] dm_lbuf_data_q [0:7];
  logic [DATA_W-1:0] wr_buf_data_q  [0:7];

  // --------------------------------------------------- IMEM Read Engine State
  logic [1:0]          im_state_q;
  logic [ADDR_W-1:0]   im_addr_q;
  logic [2:0]          im_addr_low_q;
  logic [2:0]          im_size_q;
  logic                im_split_q;
  logic                im_beat2_q;
  logic [REQ_ID_W-1:0] im_id_q;
  logic [EPOCH_W-1:0]  im_epoch_q;
  logic [2:0]          im_req_beat_q;
  logic [DATA_W-1:0]   im_rsp_rdata_q;
  logic                im_rsp_fault_q;

  logic                im_ar_pending_q;
  logic                im_ar_burst_q;
  logic                im_axi_rd_busy_q;
  logic                im_axi_burst_q;
  logic [2:0]          im_axi_beat_q;

  logic                im_lbuf_valid_q;
  logic [LINE_HI_W-1:0] im_lbuf_line_q;
  logic [2:0]          im_lbuf_next_beat_q;
  logic [7:0]          im_lbuf_beat_v_q;
  logic [7:0]          im_lbuf_fault_q;

  // --------------------------------------------------- DMEM Read Engine State
  logic [1:0]          dm_rd_state_q;
  logic [ADDR_W-1:0]   dm_rd_addr_q;
  logic [2:0]          dm_rd_size_q;
  logic                dm_rd_amo_q;
  logic                dm_rd_aq_q;
  logic                dm_rd_rl_q;
  logic                dm_rd_cacheable_q;
  logic [1:0]          dm_rd_pbmt_q;
  logic [2:0]          dm_rd_req_beat_q;
  logic [DATA_W-1:0]   dm_rsp_rdata_q;
  logic                dm_rsp_fault_q;

  logic                dm_ar_pending_q;
  logic                dm_ar_burst_q;
  logic                dm_axi_rd_busy_q;
  logic                dm_axi_burst_q;
  logic [2:0]          dm_axi_beat_q;

  logic                dm_lbuf_valid_q;
  logic [LINE_HI_W-1:0] dm_lbuf_line_q;
  logic [2:0]          dm_lbuf_next_beat_q;
  logic [7:0]          dm_lbuf_beat_v_q;
  logic [7:0]          dm_lbuf_fault_q;

  // -------------------------------------------------- DMEM Write Engine State
  logic [2:0]          wr_state_q;
  logic                aw_pending_q;
  logic                w_pending_q;
  logic [ADDR_W-1:0]   wr_addr_q;
  logic [2:0]          wr_size_q;
  logic [STRB_W-1:0]   wr_wstrb_q;
  logic                wr_amo_q;
  logic                wr_aq_q;
  logic                wr_rl_q;
  logic                wr_cacheable_q;
  logic [1:0]          wr_pbmt_q;
  logic [3:0]          wr_cnt_q;      // 1..8 collected beats
  logic [2:0]          wr_len_q;      // 0..7 = AXI4 AWLEN
  logic [2:0]          w_beat_q;      // 0..wr_len_q current W beat
  logic [3:0]          wr_rsp_rem_q;  // remaining dmem_rsp acks to emit
  logic [1:0]          wr_wait_q;     // idle cycles waiting for sequential beat
  logic                wr_rsp_fault_q;
  logic                wr_rsp_exfail_q; // AWLOCK=1 write received OKAY (exclusive contention fail != bus error)

  // ---------------------------------------- Registered Shared AR Output Stage
  logic                ar_valid_q;
  logic                ar_is_imem_q;
  logic [ADDR_W-1:0]   ar_addr_q;
  logic [2:0]          ar_len_q;
  logic [2:0]          ar_size_q;
  logic                ar_lock_q;
  logic [3:0]          ar_cache_q;
  logic [2:0]          ar_prot_q;
  logic [3:0]          ar_qos_q;
  logic                rr_ar_dmem_q;

`ifdef W4_AXI4_MUTANT_DROP_VALID_HOLD
  // NEGATIVE CONTROL: drops ARVALID after 1 stalled cycle without ARREADY.
  logic                mutant_ar_stalled_q;
`endif

  // --------------------------------------------------- Cacheability Decoding
  logic imem_in_cacheable_c;
  logic dmem_in_cacheable_c;
  logic im_q_cacheable_c;

  generate
    if (CACHEABLE_END == {ADDR_W{1'b1}}) begin : g_cache_upper_open
      assign imem_in_cacheable_c = (imem_req_addr_i >= CACHEABLE_BASE);
      assign dmem_in_cacheable_c = (dmem_req_addr_i >= CACHEABLE_BASE);
      assign im_q_cacheable_c    = (im_addr_q >= CACHEABLE_BASE);
    end else begin : g_cache_upper_bounded
      assign imem_in_cacheable_c = (imem_req_addr_i >= CACHEABLE_BASE) &&
                                   (imem_req_addr_i <= CACHEABLE_END);
      assign dmem_in_cacheable_c = (dmem_req_addr_i >= CACHEABLE_BASE) &&
                                   (dmem_req_addr_i <= CACHEABLE_END);
      assign im_q_cacheable_c    = (im_addr_q >= CACHEABLE_BASE) &&
                                   (im_addr_q <= CACHEABLE_END);
    end
  endgenerate

  // Narrow instruction fetches (SZ_WORD at addr[2:0] in {5,6,7}, notably RV32
  // at PC%8==6 under RVC, or SZ_HALF at addr[2:0]==7) straddle an 8-byte AXI4
  // doubleword boundary -> 2 aligned single-beat reads stitched cleanly.
  logic imem_crosses_8b_c;
  assign imem_crosses_8b_c =
      ((imem_req_size_i == 3'd2) && imem_req_addr_i[2] &&
       (imem_req_addr_i[1] || imem_req_addr_i[0])) ||
      ((imem_req_size_i == 3'd1) && (&imem_req_addr_i[2:0]));

  // Burst eligibility (strictly 64B-aligned cacheable full doubleword, non-AMO/aq/rl)
  logic im_req_burst_elig_c;
  logic dm_rd_burst_elig_c;
  logic wr_burst_elig_c;

  assign im_req_burst_elig_c = BURST_64B_EN && imem_in_cacheable_c &&
                               (imem_req_addr_i[5:0] == 6'd0) &&
                               (imem_req_size_i == 3'd3) &&
                               !imem_crosses_8b_c;

  assign dm_rd_burst_elig_c  = BURST_64B_EN && dmem_in_cacheable_c &&
                               (dmem_req_pbmt_i == 2'd0) &&
                               (dmem_req_addr_i[5:0] == 6'd0) &&
                               (dmem_req_size_i == 3'd3) &&
                               !dmem_req_amo_i && !dmem_req_aq_i && !dmem_req_rl_i;

  assign wr_burst_elig_c     = BURST_64B_EN && dmem_in_cacheable_c &&
                               (dmem_req_pbmt_i == 2'd0) &&
                               (dmem_req_addr_i[5:0] == 6'd0) &&
                               (dmem_req_size_i == 3'd3) &&
                               (&dmem_req_wstrb_i) &&
                               !dmem_req_amo_i && !dmem_req_aq_i && !dmem_req_rl_i;

  // ----------------------------------------------- Line-Buffer Hit & Hazards
  logic im_ar_on_wire_c;
  logic dm_ar_on_wire_c;
  logic wr_busy_c;
  logic im_wr_line_hazard_c;

  assign im_ar_on_wire_c     = ar_valid_q && ar_is_imem_q;
  assign dm_ar_on_wire_c     = ar_valid_q && !ar_is_imem_q;
  assign wr_busy_c           = (wr_state_q != WR_IDLE);
  assign im_wr_line_hazard_c = wr_busy_c && (imem_req_addr_i[ADDR_W-1:6] == wr_addr_q[ADDR_W-1:6]);

  // Wave 24 P0-19: Snoop invalidation matching for 64B prefetch buffers
  logic snoop_im_hit_c;
  logic snoop_dm_hit_c;
  logic snoop_im_new_hit_c;
  logic snoop_dm_new_hit_c;
  assign snoop_im_hit_c     = snoop_inv_all_i ||
                              (snoop_inv_valid_i && (snoop_inv_pa_i[ADDR_W-1:6] == im_lbuf_line_q));
  assign snoop_dm_hit_c     = snoop_inv_all_i ||
                              (snoop_inv_valid_i && (snoop_inv_pa_i[ADDR_W-1:6] == dm_lbuf_line_q));
  assign snoop_im_new_hit_c = snoop_inv_all_i ||
                              (snoop_inv_valid_i && (snoop_inv_pa_i[ADDR_W-1:6] == imem_req_addr_i[ADDR_W-1:6]));
  assign snoop_dm_new_hit_c = snoop_inv_all_i ||
                              (snoop_inv_valid_i && (snoop_inv_pa_i[ADDR_W-1:6] == dmem_req_addr_i[ADDR_W-1:6]));

  logic im_lbuf_hit_c;
  assign im_lbuf_hit_c = im_lbuf_valid_q && !snoop_im_hit_c &&
                         (imem_req_addr_i[ADDR_W-1:6] == im_lbuf_line_q) &&
                         (imem_req_addr_i[5:3] == im_lbuf_next_beat_q) &&
                         (imem_req_addr_i[2:0] == 3'd0) &&
                         (imem_req_size_i == 3'd3);

  logic dm_lbuf_hit_c;
  assign dm_lbuf_hit_c = dm_lbuf_valid_q && !snoop_dm_hit_c &&
                         (dmem_req_pbmt_i == 2'd0) &&
                         (dmem_req_addr_i[ADDR_W-1:6] == dm_lbuf_line_q) &&
                         (dmem_req_addr_i[5:3] == dm_lbuf_next_beat_q) &&
                         (dmem_req_addr_i[2:0] == 3'd0) &&
                         (dmem_req_size_i == 3'd3) &&
                         !dmem_req_amo_i && !dmem_req_aq_i && !dmem_req_rl_i;

  // Sequential write beat matching current WR_COLLECT 64B line
  logic wr_seq_addr_ok_c;
  assign wr_seq_addr_ok_c = dmem_req_we_i &&
                            (dmem_req_pbmt_i == 2'd0) &&
                            !dmem_req_amo_i && !dmem_req_aq_i && !dmem_req_rl_i &&
                            (dmem_req_size_i == 3'd3) && (&dmem_req_wstrb_i) &&
                            (wr_cnt_q < 4'd8) &&
                            (dmem_req_addr_i == {wr_addr_q[ADDR_W-1:6], wr_cnt_q[2:0], 3'b000});

  // ------------------------------------------------ Native Request Readiness
  logic dm_rd_can_accept_c;
  logic dm_wr_can_accept_idle_c;
  logic dm_accept_wr_c;

  // DMEM read requires write engine idle; can hit dm_lbuf while previous R-burst streams,
  // or issue a new AXI4 read once previous DMEM AXI4 read finishes RLAST.
  assign dm_rd_can_accept_c =
      (wr_state_q == WR_IDLE) && (dm_rd_state_q == DM_RD_IDLE) &&
      (dm_lbuf_hit_c || (!dm_axi_rd_busy_q && !dm_ar_pending_q && !dm_ar_on_wire_c));

  // DMEM write requires DMEM read engine & DMEM AXI4 R-stream completely idle
  // (preserves strict DMEM ordering and prevents RAW/WAR hazards).
  assign dm_wr_can_accept_idle_c =
      (wr_state_q == WR_IDLE) && (dm_rd_state_q == DM_RD_IDLE) &&
      !dm_axi_rd_busy_q && !dm_ar_pending_q && !dm_ar_on_wire_c;

  always_comb begin : comb_dmem_ready
    if (wr_state_q == WR_COLLECT) begin
      dmem_req_ready_o = wr_seq_addr_ok_c;
    end else if (dmem_req_we_i) begin
      dmem_req_ready_o = dm_wr_can_accept_idle_c;
    end else begin
      dmem_req_ready_o = dm_rd_can_accept_c;
    end
  end

  assign dm_accept_wr_c = dmem_req_valid_i && dmem_req_ready_o && dmem_req_we_i;

  // IMEM runs concurrently with DMEM reads and non-conflicting DMEM writes!
  // Hold off IMEM on the single cycle a DMEM write is being accepted (clean
  // coherence interlock so im_lbuf invalidation never races an IMEM hit).
  assign imem_req_ready_o =
      (im_state_q == IM_IDLE) &&
      !im_wr_line_hazard_c &&
      !dm_accept_wr_c &&
      (im_lbuf_hit_c || (!im_axi_rd_busy_q && !im_ar_pending_q && !im_ar_on_wire_c));

  // ----------------------------------------------- AMBA AXI4 Attribute Helpers
  logic [3:0] im_arcache_c;
  logic [3:0] dm_arcache_c;
  logic [3:0] wr_awcache_c;
  logic [2:0] im_arprot_c;
  logic [2:0] dm_arprot_c;
  logic [2:0] wr_awprot_c;
  logic [2:0] dm_rd_axi_size_c;
  logic [2:0] wr_axi_size_c;
  logic [3:0] dm_rd_qos_c;
  logic [3:0] wr_qos_c;

  always_comb begin : comb_axi_attrs
    // IMEM read cacheability (BootROM NC-NB 4'b0010, RAM WB-RAWA 4'b1111)
    if (!im_q_cacheable_c) begin
      im_arcache_c = AXI_CACHE_NORM_NCNB;
    end else begin
      im_arcache_c = AXI_CACHE_WB_ALLOC_EN ? AXI_CACHE_WB_RAWA : AXI_CACHE_NORM_NCB;
    end

    // DMEM read cacheability (Wave 24 P0-18: Svpbmt IO=4'b0000, Svpbmt NC=4'b0010,
    // AMO/aq/rl NC-NB 4'b0010, MMIO Device-NB 4'b0000, RAM PMA WB-RAWA 4'b1111)
    if (dm_rd_amo_q) begin
      dm_arcache_c = AXI_CACHE_NORM_NCNB;
`ifdef W4_AXI4_MUTANT_IGNORE_PBMT
    end else if (!dm_rd_cacheable_q) begin
      dm_arcache_c = AXI_CACHE_DEV_NB;
    end else if (dm_rd_aq_q || dm_rd_rl_q) begin
      dm_arcache_c = AXI_CACHE_NORM_NCNB;
`else
    end else if (!dm_rd_cacheable_q || dm_rd_pbmt_q[1]) begin
      dm_arcache_c = AXI_CACHE_DEV_NB;
    end else if ((dm_rd_pbmt_q == 2'd1) || dm_rd_aq_q || dm_rd_rl_q) begin
      dm_arcache_c = AXI_CACHE_NORM_NCNB;
`endif
    end else begin
      dm_arcache_c = AXI_CACHE_WB_ALLOC_EN ? AXI_CACHE_WB_RAWA : AXI_CACHE_NORM_NCB;
    end

    // DMEM write cacheability (Wave 24 P0-18: Svpbmt IO=4'b0000, Svpbmt NC=4'b0010,
    // AMO/aq/rl NC-NB 4'b0010, MMIO Device-NB 4'b0000, RAM PMA WB-RAWA 4'b1111)
    if (wr_amo_q) begin
      wr_awcache_c = AXI_CACHE_NORM_NCNB;
`ifdef W4_AXI4_MUTANT_IGNORE_PBMT
    end else if (!wr_cacheable_q) begin
      wr_awcache_c = AXI_CACHE_DEV_NB;
    end else if (wr_aq_q || wr_rl_q) begin
      wr_awcache_c = AXI_CACHE_NORM_NCNB;
`else
    end else if (!wr_cacheable_q || wr_pbmt_q[1]) begin
      wr_awcache_c = AXI_CACHE_DEV_NB;
    end else if ((wr_pbmt_q == 2'd1) || wr_aq_q || wr_rl_q) begin
      wr_awcache_c = AXI_CACHE_NORM_NCNB;
`endif
    end else begin
      wr_awcache_c = AXI_CACHE_WB_ALLOC_EN ? AXI_CACHE_WB_RAWA : AXI_CACHE_NORM_NCB;
    end

    // AMBA AXI4 Section A4.7: AxPROT = {Instruction/Data, Non-Secure, Privileged}
    im_arprot_c = {1'b1, AXI_PROT_NONSECURE, AXI_PROT_PRIV};
    dm_arprot_c = {1'b0, AXI_PROT_NONSECURE, AXI_PROT_PRIV};
    wr_awprot_c = {1'b0, AXI_PROT_NONSECURE, AXI_PROT_PRIV};
  end

  assign dm_rd_axi_size_c = dm_ar_burst_q ? 3'd3 : ((dm_rd_size_q <= 3'd3) ? dm_rd_size_q : 3'd3);
  assign wr_axi_size_c    = (wr_len_q != 3'd0) ? 3'd3 : ((wr_size_q <= 3'd3) ? wr_size_q : 3'd3);
  assign dm_rd_qos_c      = dm_rd_amo_q ? 4'hF : 4'h0;
  assign wr_qos_c         = wr_amo_q ? 4'hF : 4'h0;

  // --------------------------------------------------- R-Channel Routing
  logic r_fire_c;
  logic r_for_imem_c;
  logic r_for_dmem_c;
  logic im_r_fault_c;
  logic dm_r_fault_c;
  logic [DATA_W-1:0] imem_shifted_rdata_c;
  logic [DATA_W-1:0] imem_stitched_rdata_c;

  assign m_axi_rready_o = im_axi_rd_busy_q || dm_axi_rd_busy_q;
  assign r_fire_c       = m_axi_rvalid_i && m_axi_rready_o;

  // Route R-beats by RID when both IDs are active; when only one ID is active,
  // route to that active engine so any mismatched RID is flagged as a fault.
  always_comb begin : comb_r_route
    r_for_imem_c = 1'b0;
    r_for_dmem_c = 1'b0;
    if (r_fire_c) begin
      if (im_axi_rd_busy_q && !dm_axi_rd_busy_q) begin
        r_for_imem_c = 1'b1;
      end else if (dm_axi_rd_busy_q && !im_axi_rd_busy_q) begin
        r_for_dmem_c = 1'b1;
      end else if (m_axi_rid_i == AXI_ID_IMEM) begin
        r_for_imem_c = 1'b1;
      end else if (m_axi_rid_i == AXI_ID_DMEM) begin
        r_for_dmem_c = 1'b1;
      end else begin
        // Unrecognized RID with both active: deliver fault to IMEM
        r_for_imem_c = 1'b1;
      end
    end
  end

  assign im_r_fault_c = (m_axi_rresp_i == AXI_RESP_SLVERR) ||
                        (m_axi_rresp_i == AXI_RESP_DECERR) ||
                        (m_axi_rid_i != AXI_ID_IMEM);

  assign dm_r_fault_c = (m_axi_rresp_i == AXI_RESP_SLVERR) ||
                        (m_axi_rresp_i == AXI_RESP_DECERR) ||
                        (m_axi_rid_i != AXI_ID_DMEM);

  assign imem_shifted_rdata_c = m_axi_rdata_i >> {im_addr_low_q, 3'b000};

  always_comb begin : comb_imem_stitch
    case (im_addr_low_q)
      3'd5:    imem_stitched_rdata_c = {32'd0, m_axi_rdata_i[7:0],  im_rsp_rdata_q[23:0]};
      3'd6:    imem_stitched_rdata_c = {32'd0, m_axi_rdata_i[15:0], im_rsp_rdata_q[15:0]};
      default: imem_stitched_rdata_c = {32'd0, m_axi_rdata_i[23:0], im_rsp_rdata_q[7:0]};
    endcase
  end

  // ------------------------------------------------ Shared AR Arbitration
  logic ar_slot_free_c;
  logic pick_ar_dmem_c;
  logic pick_ar_imem_c;

  assign ar_slot_free_c = !ar_valid_q || (m_axi_arvalid_o && m_axi_arready_i);

  always_comb begin : comb_ar_arb
    pick_ar_dmem_c = 1'b0;
    pick_ar_imem_c = 1'b0;
    if (ar_slot_free_c) begin
      if (dm_ar_pending_q && (!im_ar_pending_q || rr_ar_dmem_q)) begin
        pick_ar_dmem_c = 1'b1;
      end else if (im_ar_pending_q) begin
        pick_ar_imem_c = 1'b1;
      end
    end
  end

  // ---------------------------------------------------- AXI4 Channel Outputs
  // Write Address Channel (AW)
  assign m_axi_awvalid_o = (wr_state_q == WR_REQ) && aw_pending_q;
  assign m_axi_awid_o    = AXI_ID_DMEM;
  assign m_axi_awaddr_o  = wr_addr_q;
  assign m_axi_awlen_o   = {5'd0, wr_len_q};
  assign m_axi_awsize_o  = wr_axi_size_c;
  assign m_axi_awburst_o = AXI_BURST_INCR;
  assign m_axi_awlock_o  = wr_amo_q;
  assign m_axi_awcache_o = wr_awcache_c;
  assign m_axi_awprot_o  = wr_awprot_c;
  assign m_axi_awqos_o   = wr_qos_c;

  // Write Data Channel (W)
  assign m_axi_wvalid_o  = (wr_state_q == WR_REQ) && w_pending_q;
  assign m_axi_wdata_o   = wr_buf_data_q[w_beat_q];
  assign m_axi_wstrb_o   = (wr_len_q != 3'd0) ? {STRB_W{1'b1}} : wr_wstrb_q;
  assign m_axi_wlast_o   = (w_beat_q == wr_len_q);

  // Write Response Channel (B)
  assign m_axi_bready_o  = (wr_state_q == WR_WAIT);

  // Read Address Channel (AR) — strictly registered outputs
`ifdef W4_AXI4_MUTANT_DROP_VALID_HOLD
  assign m_axi_arvalid_o = ar_valid_q && !mutant_ar_stalled_q;
`else
  assign m_axi_arvalid_o = ar_valid_q;
`endif
  assign m_axi_arid_o    = ar_is_imem_q ? AXI_ID_IMEM : AXI_ID_DMEM;
  assign m_axi_araddr_o  = ar_addr_q;
  assign m_axi_arlen_o   = {5'd0, ar_len_q};
  assign m_axi_arsize_o  = ar_size_q;
  assign m_axi_arburst_o = AXI_BURST_INCR;
  assign m_axi_arlock_o  = ar_lock_q;
  assign m_axi_arcache_o = ar_cache_q;
  assign m_axi_arprot_o  = ar_prot_q;
  assign m_axi_arqos_o   = ar_qos_q;

  // ------------------------------------------------ Native Response Outputs
  assign imem_rsp_valid_o = (im_state_q == IM_RSP);
  assign imem_rsp_rdata_o = im_rsp_rdata_q;
  assign imem_rsp_fault_o = im_rsp_fault_q;
  assign imem_rsp_id_o    = im_id_q;
  assign imem_rsp_epoch_o = im_epoch_q;
  assign imem_rsp_len_o   = (im_size_q >= 3'd3)
                          ? 3'd4
                          : ((im_rsp_rdata_q[1:0] == 2'b11) ? 3'd4 : 3'd2);

  assign dmem_rsp_valid_o = (dm_rd_state_q == DM_RD_RSP) || (wr_state_q == WR_RSP);
  // AMBA AXI4 A7.2.4 exclusive write status propagation:
  //   EXOKAY (2'b01) on AWLOCK=1 -> dmem_rsp_fault_o=0, dmem_rsp_rdata_o=64'd0 (exclusive succeed)
  //   OKAY   (2'b00) on AWLOCK=1 -> dmem_rsp_fault_o=0, dmem_rsp_rdata_o=64'd1 (exclusive fail != bus error)
  //   SLVERR/DECERR/bad BID      -> dmem_rsp_fault_o=1, dmem_rsp_rdata_o=64'd0 (bus error)
  assign dmem_rsp_rdata_o = (dm_rd_state_q == DM_RD_RSP) ? dm_rsp_rdata_q :
                            (wr_rsp_exfail_q ? {{(DATA_W-1){1'b0}}, 1'b1} : {DATA_W{1'b0}});
  assign dmem_rsp_fault_o = (dm_rd_state_q == DM_RD_RSP) ? dm_rsp_fault_q : wr_rsp_fault_q;

`ifdef FORMAL
  assign f_im_state_o       = im_state_q;
  assign f_dm_rd_state_o    = dm_rd_state_q;
  assign f_wr_state_o       = wr_state_q;
  assign f_ar_valid_o       = ar_valid_q;
  assign f_ar_is_imem_o     = ar_is_imem_q;
  assign f_im_ar_pending_o  = im_ar_pending_q;
  assign f_dm_ar_pending_o  = dm_ar_pending_q;
  assign f_im_ar_burst_o    = im_ar_burst_q;
  assign f_dm_ar_burst_o    = dm_ar_burst_q;
  assign f_im_axi_rd_busy_o = im_axi_rd_busy_q;
  assign f_dm_axi_rd_busy_o = dm_axi_rd_busy_q;
  assign f_im_axi_burst_o   = im_axi_burst_q;
  assign f_dm_axi_burst_o   = dm_axi_burst_q;
  assign f_im_axi_beat_o    = im_axi_beat_q;
  assign f_dm_axi_beat_o    = dm_axi_beat_q;
  assign f_im_lbuf_valid_o  = im_lbuf_valid_q;
  assign f_dm_lbuf_valid_o  = dm_lbuf_valid_q;
  assign f_im_lbuf_beat_v_o = im_lbuf_beat_v_q;
  assign f_dm_lbuf_beat_v_o = dm_lbuf_beat_v_q;
  assign f_aw_pending_o     = aw_pending_q;
  assign f_w_pending_o      = w_pending_q;
  assign f_wr_len_o         = wr_len_q;
  assign f_w_beat_o         = w_beat_q;
  assign f_wr_cnt_o         = wr_cnt_q;
  assign f_wr_rsp_rem_o     = wr_rsp_rem_q;
  assign f_im_split_o       = im_split_q;
  assign f_im_beat2_o       = im_beat2_q;
  assign f_im_addr_low_o    = im_addr_low_q;
  assign f_im_size_o        = im_size_q;
  assign f_im_rsp_lo16_o    = im_rsp_rdata_q[15:0];
  assign f_im_id_o          = im_id_q;
  assign f_im_epoch_o       = im_epoch_q;
  assign f_im_rsp_fault_o   = im_rsp_fault_q;
  assign f_dm_rsp_fault_o   = dm_rsp_fault_q;
  assign f_wr_rsp_fault_o   = wr_rsp_fault_q;
  assign f_im_burst_attrs_ok_o = (im_addr_q[5:0] == 6'd0) && im_q_cacheable_c && !im_split_q;
  assign f_dm_burst_attrs_ok_o = (dm_rd_addr_q[5:0] == 6'd0) && dm_rd_cacheable_q &&
                                 (dm_rd_pbmt_q == 2'd0) &&
                                 (dm_rd_size_q == 3'd3) && !dm_rd_amo_q && !dm_rd_aq_q && !dm_rd_rl_q;
  assign f_wr_burst_attrs_ok_o = (wr_addr_q[5:0] == 6'd0) && wr_cacheable_q &&
                                 (wr_pbmt_q == 2'd0) &&
                                 (wr_size_q == 3'd3) && (&wr_wstrb_q) && !wr_amo_q && !wr_aq_q && !wr_rl_q;
  assign f_dm_cache_match_o    = (dm_rd_cacheable_q ==
                                  ((dm_rd_addr_q >= CACHEABLE_BASE) && (dm_rd_addr_q <= CACHEABLE_END)));
  assign f_wr_cache_match_o    = (wr_cacheable_q ==
                                  ((wr_addr_q >= CACHEABLE_BASE) && (wr_addr_q <= CACHEABLE_END)));
`endif

  // --------------------------------------- Unreset Bulk Burst Data Storage
  always_ff @(posedge clk_i) begin : ff_burst_data_bufs
    if (r_for_imem_c && im_axi_burst_q) begin
      im_lbuf_data_q[im_axi_beat_q] <= m_axi_rdata_i;
    end
    if (r_for_dmem_c && dm_axi_burst_q) begin
      dm_lbuf_data_q[dm_axi_beat_q] <= m_axi_rdata_i;
    end
    if (dm_accept_wr_c) begin
      if (wr_state_q == WR_IDLE) begin
        wr_buf_data_q[0] <= dmem_req_wdata_i;
      end else if (wr_state_q == WR_COLLECT) begin
        wr_buf_data_q[wr_cnt_q[2:0]] <= dmem_req_wdata_i;
      end
    end
  end

  // ------------------------------------------------ Control & Multi-Engine FSM
  always_ff @(posedge clk_i) begin : ff_axi4_ctrl
    if (rst_i) begin
      im_state_q          <= IM_IDLE;
      im_addr_q           <= {ADDR_W{1'b0}};
      im_addr_low_q       <= 3'd0;
      im_size_q           <= 3'd0;
      im_split_q          <= 1'b0;
      im_beat2_q          <= 1'b0;
      im_id_q             <= {REQ_ID_W{1'b0}};
      im_epoch_q          <= {EPOCH_W{1'b0}};
      im_req_beat_q       <= 3'd0;
      im_rsp_rdata_q      <= {DATA_W{1'b0}};
      im_rsp_fault_q      <= 1'b0;
      im_ar_pending_q     <= 1'b0;
      im_ar_burst_q       <= 1'b0;
      im_axi_rd_busy_q    <= 1'b0;
      im_axi_burst_q      <= 1'b0;
      im_axi_beat_q       <= 3'd0;
      im_lbuf_valid_q     <= 1'b0;
      im_lbuf_line_q      <= {LINE_HI_W{1'b0}};
      im_lbuf_next_beat_q <= 3'd0;
      im_lbuf_beat_v_q    <= 8'd0;
      im_lbuf_fault_q     <= 8'd0;

      dm_rd_state_q       <= DM_RD_IDLE;
      dm_rd_addr_q        <= {ADDR_W{1'b0}};
      dm_rd_size_q        <= 3'd0;
      dm_rd_amo_q         <= 1'b0;
      dm_rd_aq_q          <= 1'b0;
      dm_rd_rl_q          <= 1'b0;
      dm_rd_cacheable_q   <= 1'b0;
      dm_rd_pbmt_q        <= 2'd0;
      dm_rd_req_beat_q    <= 3'd0;
      dm_rsp_rdata_q      <= {DATA_W{1'b0}};
      dm_rsp_fault_q      <= 1'b0;
      dm_ar_pending_q     <= 1'b0;
      dm_ar_burst_q       <= 1'b0;
      dm_axi_rd_busy_q    <= 1'b0;
      dm_axi_burst_q      <= 1'b0;
      dm_axi_beat_q       <= 3'd0;
      dm_lbuf_valid_q     <= 1'b0;
      dm_lbuf_line_q      <= {LINE_HI_W{1'b0}};
      dm_lbuf_next_beat_q <= 3'd0;
      dm_lbuf_beat_v_q    <= 8'd0;
      dm_lbuf_fault_q     <= 8'd0;

      wr_state_q          <= WR_IDLE;
      aw_pending_q        <= 1'b0;
      w_pending_q         <= 1'b0;
      wr_addr_q           <= {ADDR_W{1'b0}};
      wr_size_q           <= 3'd0;
      wr_wstrb_q          <= {STRB_W{1'b0}};
      wr_amo_q            <= 1'b0;
      wr_aq_q             <= 1'b0;
      wr_rl_q             <= 1'b0;
      wr_cacheable_q      <= 1'b0;
      wr_pbmt_q           <= 2'd0;
      wr_cnt_q            <= 4'd0;
      wr_len_q            <= 3'd0;
      w_beat_q            <= 3'd0;
      wr_rsp_rem_q        <= 4'd0;
      wr_wait_q           <= 2'd0;
      wr_rsp_fault_q      <= 1'b0;
      wr_rsp_exfail_q     <= 1'b0;

      ar_valid_q          <= 1'b0;
      ar_is_imem_q        <= 1'b0;
      ar_addr_q           <= {ADDR_W{1'b0}};
      ar_len_q            <= 3'd0;
      ar_size_q           <= 3'd0;
      ar_lock_q           <= 1'b0;
      ar_cache_q          <= AXI_CACHE_DEV_NB;
      ar_prot_q           <= 3'd0;
      ar_qos_q            <= 4'd0;
      rr_ar_dmem_q        <= 1'b1;
`ifdef W4_AXI4_MUTANT_DROP_VALID_HOLD
      mutant_ar_stalled_q <= 1'b0;
`endif
    end else begin
`ifdef W4_AXI4_MUTANT_DROP_VALID_HOLD
      if (ar_valid_q && !m_axi_arready_i) begin
        mutant_ar_stalled_q <= 1'b1;
      end else begin
        mutant_ar_stalled_q <= 1'b0;
      end
`endif

      // --------------------------------------- 1. Shared AR Channel Handshake
      if (m_axi_arvalid_o && m_axi_arready_i) begin
        if (ar_is_imem_q) begin
          im_axi_rd_busy_q <= 1'b1;
          im_axi_burst_q   <= (ar_len_q != 3'd0);
          im_axi_beat_q    <= 3'd0;
        end else begin
          dm_axi_rd_busy_q <= 1'b1;
          dm_axi_burst_q   <= (ar_len_q != 3'd0);
          dm_axi_beat_q    <= 3'd0;
        end
      end

      if (pick_ar_dmem_c) begin
        ar_valid_q      <= 1'b1;
        ar_is_imem_q    <= 1'b0;
        ar_addr_q       <= dm_rd_addr_q;
        ar_len_q        <= dm_ar_burst_q ? 3'd7 : 3'd0;
        ar_size_q       <= dm_rd_axi_size_c;
        ar_lock_q       <= dm_rd_amo_q;
        ar_cache_q      <= dm_arcache_c;
        ar_prot_q       <= dm_arprot_c;
        ar_qos_q        <= dm_rd_qos_c;
        dm_ar_pending_q <= 1'b0;
        rr_ar_dmem_q    <= 1'b0;
      end else if (pick_ar_imem_c) begin
        ar_valid_q      <= 1'b1;
        ar_is_imem_q    <= 1'b1;
        ar_addr_q       <= im_addr_q;
        ar_len_q        <= im_ar_burst_q ? 3'd7 : 3'd0;
        ar_size_q       <= 3'd3;
        ar_lock_q       <= 1'b0;
        ar_cache_q      <= im_arcache_c;
        ar_prot_q       <= im_arprot_c;
        ar_qos_q        <= 4'h0;
        im_ar_pending_q <= 1'b0;
        rr_ar_dmem_q    <= 1'b1;
      end else if (m_axi_arvalid_o && m_axi_arready_i) begin
        ar_valid_q      <= 1'b0;
      end

      // --------------------------------------- 2. IMEM R-Channel Reception
      if (r_for_imem_c) begin
        if (im_axi_burst_q) begin
          im_lbuf_beat_v_q[im_axi_beat_q] <= 1'b1;
          im_lbuf_fault_q[im_axi_beat_q]  <= im_r_fault_c;
          if (m_axi_rlast_i || (im_axi_beat_q == 3'd7)) begin
            im_axi_rd_busy_q <= 1'b0;
            im_axi_burst_q   <= 1'b0;
            if (im_axi_beat_q != 3'd7) begin
              // Defensive: early RLAST invalidates unreceived trailing beats
              im_lbuf_valid_q <= 1'b0;
            end
          end else begin
            im_axi_beat_q <= im_axi_beat_q + 3'd1;
          end

          // Beat 0 satisfies IM_RD_WAIT immediately while beats 1..7 keep streaming
          if ((im_state_q == IM_RD_WAIT) && (im_axi_beat_q == 3'd0)) begin
            im_rsp_rdata_q <= m_axi_rdata_i;
            im_rsp_fault_q <= im_r_fault_c;
            im_state_q     <= IM_RSP;
          end else if ((im_state_q == IM_BUF_WAIT) && (im_axi_beat_q == im_req_beat_q)) begin
            im_rsp_rdata_q <= m_axi_rdata_i;
            im_rsp_fault_q <= im_r_fault_c;
            im_state_q     <= IM_RSP;
          end else if ((im_state_q == IM_BUF_WAIT) && m_axi_rlast_i && (im_axi_beat_q < im_req_beat_q)) begin
            im_rsp_rdata_q <= {DATA_W{1'b0}};
            im_rsp_fault_q <= 1'b1;
            im_state_q     <= IM_RSP;
          end
        end else if (m_axi_rlast_i) begin
          im_axi_rd_busy_q <= 1'b0;
          if (im_state_q == IM_RD_WAIT) begin
            if (im_split_q && !im_beat2_q && !im_r_fault_c) begin
              im_rsp_rdata_q  <= imem_shifted_rdata_c;
              im_addr_q       <= {im_addr_q[ADDR_W-1:3] + {{(ADDR_W-4){1'b0}}, 1'b1}, 3'b000};
              im_beat2_q      <= 1'b1;
              im_ar_pending_q <= 1'b1;
              im_ar_burst_q   <= 1'b0;
            end else begin
              if (im_split_q && im_beat2_q) begin
                im_rsp_rdata_q <= imem_stitched_rdata_c;
              end else if (im_size_q < 3'd3) begin
                im_rsp_rdata_q <= imem_shifted_rdata_c;
              end else begin
                im_rsp_rdata_q <= m_axi_rdata_i;
              end
              im_rsp_fault_q <= im_r_fault_c;
              im_split_q     <= 1'b0;
              im_beat2_q     <= 1'b0;
              im_state_q     <= IM_RSP;
            end
          end
        end
      end

      // --------------------------------------- 3. IMEM Native Request / Response
      case (im_state_q)
        IM_IDLE: begin
          if (imem_req_valid_i && imem_req_ready_o) begin
            im_size_q      <= imem_req_size_i;
            im_id_q        <= imem_req_id_i;
            im_epoch_q     <= imem_req_epoch_i;
            im_addr_low_q  <= imem_req_addr_i[2:0];
            if (im_lbuf_hit_c) begin
              im_split_q    <= 1'b0;
              im_beat2_q    <= 1'b0;
              im_req_beat_q <= im_lbuf_next_beat_q;
              if (im_lbuf_next_beat_q == 3'd7) begin
                im_lbuf_valid_q <= 1'b0;
              end else begin
                im_lbuf_next_beat_q <= im_lbuf_next_beat_q + 3'd1;
              end
              if (im_lbuf_beat_v_q[im_lbuf_next_beat_q]) begin
                im_rsp_rdata_q <= im_lbuf_data_q[im_lbuf_next_beat_q];
                im_rsp_fault_q <= im_lbuf_fault_q[im_lbuf_next_beat_q];
                im_state_q     <= IM_RSP;
              end else if (r_for_imem_c && im_axi_burst_q &&
                           (im_axi_beat_q == im_lbuf_next_beat_q)) begin
                im_rsp_rdata_q <= m_axi_rdata_i;
                im_rsp_fault_q <= im_r_fault_c;
                im_state_q     <= IM_RSP;
              end else begin
                im_state_q <= IM_BUF_WAIT;
              end
            end else begin
              im_addr_q       <= {imem_req_addr_i[ADDR_W-1:3], 3'b000};
              im_split_q      <= imem_crosses_8b_c;
              im_beat2_q      <= 1'b0;
              im_ar_pending_q <= 1'b1;
              im_ar_burst_q   <= im_req_burst_elig_c;
              im_state_q      <= IM_RD_WAIT;
              if (im_req_burst_elig_c) begin
                im_lbuf_valid_q     <= 1'b1;
                im_lbuf_line_q      <= imem_req_addr_i[ADDR_W-1:6];
                im_lbuf_next_beat_q <= 3'd1;
                im_lbuf_beat_v_q    <= 8'd0;
                im_lbuf_fault_q     <= 8'd0;
              end else begin
                im_lbuf_valid_q     <= 1'b0;
                im_lbuf_beat_v_q    <= 8'd0;
                im_lbuf_fault_q     <= 8'd0;
              end
            end
          end
        end

        IM_BUF_WAIT: begin
          if (im_lbuf_beat_v_q[im_req_beat_q]) begin
            im_rsp_rdata_q <= im_lbuf_data_q[im_req_beat_q];
            im_rsp_fault_q <= im_lbuf_fault_q[im_req_beat_q];
            im_state_q     <= IM_RSP;
          end else if (!im_axi_rd_busy_q && !im_ar_pending_q && !im_ar_on_wire_c &&
                       !(r_for_imem_c && im_axi_burst_q && (im_axi_beat_q == im_req_beat_q))) begin
            im_rsp_rdata_q <= {DATA_W{1'b0}};
            im_rsp_fault_q <= 1'b1;
            im_state_q     <= IM_RSP;
          end
        end

        IM_RSP: begin
          if (imem_rsp_ready_i) begin
            im_state_q <= IM_IDLE;
          end
        end

        default: ; // IM_RD_WAIT handled by R-channel reception above
      endcase

      // --------------------------------------- 4. DMEM R-Channel Reception
      if (r_for_dmem_c) begin
        if (dm_axi_burst_q) begin
          dm_lbuf_beat_v_q[dm_axi_beat_q] <= 1'b1;
          dm_lbuf_fault_q[dm_axi_beat_q]  <= dm_r_fault_c;
          if (m_axi_rlast_i || (dm_axi_beat_q == 3'd7)) begin
            dm_axi_rd_busy_q <= 1'b0;
            dm_axi_burst_q   <= 1'b0;
            if (dm_axi_beat_q != 3'd7) begin
              dm_lbuf_valid_q <= 1'b0;
            end
          end else begin
            dm_axi_beat_q <= dm_axi_beat_q + 3'd1;
          end

          if ((dm_rd_state_q == DM_RD_WAIT) && (dm_axi_beat_q == 3'd0)) begin
            dm_rsp_rdata_q <= m_axi_rdata_i;
            dm_rsp_fault_q <= dm_r_fault_c;
            dm_rd_state_q  <= DM_RD_RSP;
          end else if ((dm_rd_state_q == DM_RD_BUF_WAIT) && (dm_axi_beat_q == dm_rd_req_beat_q)) begin
            dm_rsp_rdata_q <= m_axi_rdata_i;
            dm_rsp_fault_q <= dm_r_fault_c;
            dm_rd_state_q  <= DM_RD_RSP;
          end else if ((dm_rd_state_q == DM_RD_BUF_WAIT) && m_axi_rlast_i && (dm_axi_beat_q < dm_rd_req_beat_q)) begin
            dm_rsp_rdata_q <= {DATA_W{1'b0}};
            dm_rsp_fault_q <= 1'b1;
            dm_rd_state_q  <= DM_RD_RSP;
          end
        end else if (m_axi_rlast_i) begin
          dm_axi_rd_busy_q <= 1'b0;
          if (dm_rd_state_q == DM_RD_WAIT) begin
            dm_rsp_rdata_q   <= m_axi_rdata_i;
            dm_rsp_fault_q   <= dm_r_fault_c;
            dm_rd_state_q    <= DM_RD_RSP;
          end
        end
      end

      // --------------------------------------- 5. DMEM Native Read FSM
      case (dm_rd_state_q)
        DM_RD_IDLE: begin
          if (dmem_req_valid_i && dmem_req_ready_o && !dmem_req_we_i) begin
            dm_rd_size_q      <= dmem_req_size_i;
            dm_rd_amo_q       <= dmem_req_amo_i;
            dm_rd_aq_q        <= dmem_req_aq_i;
            dm_rd_rl_q        <= dmem_req_rl_i;
            dm_rd_cacheable_q <= dmem_in_cacheable_c;
            dm_rd_pbmt_q      <= dmem_req_pbmt_i;
            if (dm_lbuf_hit_c) begin
              dm_rd_req_beat_q <= dm_lbuf_next_beat_q;
              if (dm_lbuf_next_beat_q == 3'd7) begin
                dm_lbuf_valid_q <= 1'b0;
              end else begin
                dm_lbuf_next_beat_q <= dm_lbuf_next_beat_q + 3'd1;
              end
              if (dm_lbuf_beat_v_q[dm_lbuf_next_beat_q]) begin
                dm_rsp_rdata_q <= dm_lbuf_data_q[dm_lbuf_next_beat_q];
                dm_rsp_fault_q <= dm_lbuf_fault_q[dm_lbuf_next_beat_q];
                dm_rd_state_q  <= DM_RD_RSP;
              end else if (r_for_dmem_c && dm_axi_burst_q &&
                           (dm_axi_beat_q == dm_lbuf_next_beat_q)) begin
                dm_rsp_rdata_q <= m_axi_rdata_i;
                dm_rsp_fault_q <= dm_r_fault_c;
                dm_rd_state_q  <= DM_RD_RSP;
              end else begin
                dm_rd_state_q <= DM_RD_BUF_WAIT;
              end
            end else begin
              dm_rd_addr_q    <= dmem_req_addr_i;
              dm_ar_pending_q <= 1'b1;
              dm_ar_burst_q   <= dm_rd_burst_elig_c;
              dm_rd_state_q   <= DM_RD_WAIT;
              if (dm_rd_burst_elig_c) begin
                dm_lbuf_valid_q     <= 1'b1;
                dm_lbuf_line_q      <= dmem_req_addr_i[ADDR_W-1:6];
                dm_lbuf_next_beat_q <= 3'd1;
                dm_lbuf_beat_v_q    <= 8'd0;
                dm_lbuf_fault_q     <= 8'd0;
              end else begin
                dm_lbuf_valid_q     <= 1'b0;
                dm_lbuf_beat_v_q    <= 8'd0;
                dm_lbuf_fault_q     <= 8'd0;
              end
            end
          end
        end

        DM_RD_BUF_WAIT: begin
          if (dm_lbuf_beat_v_q[dm_rd_req_beat_q]) begin
            dm_rsp_rdata_q <= dm_lbuf_data_q[dm_rd_req_beat_q];
            dm_rsp_fault_q <= dm_lbuf_fault_q[dm_rd_req_beat_q];
            dm_rd_state_q  <= DM_RD_RSP;
          end else if (!dm_axi_rd_busy_q && !dm_ar_pending_q && !dm_ar_on_wire_c &&
                       !(r_for_dmem_c && dm_axi_burst_q && (dm_axi_beat_q == dm_rd_req_beat_q))) begin
            dm_rsp_rdata_q <= {DATA_W{1'b0}};
            dm_rsp_fault_q <= 1'b1;
            dm_rd_state_q  <= DM_RD_RSP;
          end
        end

        DM_RD_RSP: begin
          if (dmem_rsp_ready_i) begin
            dm_rd_state_q <= DM_RD_IDLE;
          end
        end

        default: ; // DM_RD_WAIT handled by R-channel reception above
      endcase

      // --------------------------------------- 6. DMEM Write Engine (1-beat & 8-beat Burst)
      // Any accepted DMEM write OR external snoop invalidates matching 64B prefetch buffers.
      if (dm_accept_wr_c) begin
        im_lbuf_valid_q <= 1'b0;
        dm_lbuf_valid_q <= 1'b0;
      end else begin
        if (snoop_im_hit_c ||
            ((im_state_q == IM_IDLE) && imem_req_valid_i && imem_req_ready_o &&
             !im_lbuf_hit_c && im_req_burst_elig_c && snoop_im_new_hit_c)) begin
          im_lbuf_valid_q <= 1'b0;
        end
        if (snoop_dm_hit_c ||
            ((dm_rd_state_q == DM_RD_IDLE) && dmem_req_valid_i && dmem_req_ready_o &&
             !dmem_req_we_i && !dm_lbuf_hit_c && dm_rd_burst_elig_c && snoop_dm_new_hit_c)) begin
          dm_lbuf_valid_q <= 1'b0;
        end
      end

      case (wr_state_q)
        WR_IDLE: begin
          aw_pending_q <= 1'b0;
          w_pending_q  <= 1'b0;
          if (dm_accept_wr_c) begin
            wr_addr_q      <= dmem_req_addr_i;
            wr_size_q      <= dmem_req_size_i;
            wr_wstrb_q     <= dmem_req_wstrb_i;
            wr_amo_q       <= dmem_req_amo_i;
            wr_aq_q        <= dmem_req_aq_i;
            wr_rl_q        <= dmem_req_rl_i;
            wr_cacheable_q <= dmem_in_cacheable_c;
            wr_pbmt_q      <= dmem_req_pbmt_i;
            wr_cnt_q       <= 4'd1;
            wr_rsp_rem_q   <= 4'd1;
            wr_wait_q      <= 2'd0;
            w_beat_q       <= 3'd0;
            if (wr_burst_elig_c) begin
              wr_len_q   <= 3'd0;
              wr_state_q <= WR_COLLECT;
            end else begin
              wr_len_q     <= 3'd0;
              aw_pending_q <= 1'b1;
              w_pending_q  <= 1'b1;
              wr_state_q   <= WR_REQ;
            end
          end
        end

        WR_COLLECT: begin
          if (dm_accept_wr_c) begin
            wr_cnt_q     <= wr_cnt_q + 4'd1;
            wr_rsp_rem_q <= wr_rsp_rem_q + 4'd1;
            wr_wait_q    <= 2'd0;
            if (wr_cnt_q == 4'd7) begin
              // Collected all 8 beats (64B line) -> launch 8-beat AXI4 write burst!
              wr_len_q     <= 3'd7;
              w_beat_q     <= 3'd0;
              aw_pending_q <= 1'b1;
              w_pending_q  <= 1'b1;
              wr_state_q   <= WR_REQ;
            end
          end else if (dmem_req_valid_i || (wr_wait_q == 2'd1)) begin
            // Non-sequential request arrived or 1-cycle idle timeout -> launch collected burst
            wr_len_q     <= wr_cnt_q[2:0] - 3'd1;
            w_beat_q     <= 3'd0;
            aw_pending_q <= 1'b1;
            w_pending_q  <= 1'b1;
            wr_state_q   <= WR_REQ;
          end else begin
            wr_wait_q <= wr_wait_q + 2'd1;
          end
        end

        WR_REQ: begin
          logic aw_done_v;
          logic w_done_v;
          aw_done_v = !aw_pending_q || m_axi_awready_i;
          w_done_v  = !w_pending_q  || (m_axi_wready_i && (w_beat_q == wr_len_q));

          if (aw_pending_q && m_axi_awready_i) begin
            aw_pending_q <= 1'b0;
          end
          if (w_pending_q && m_axi_wready_i) begin
            if (w_beat_q == wr_len_q) begin
              w_pending_q <= 1'b0;
            end else begin
              w_beat_q <= w_beat_q + 3'd1;
            end
          end
          if (aw_done_v && w_done_v) begin
            wr_state_q <= WR_WAIT;
          end
        end

        WR_WAIT: begin
          if (m_axi_bvalid_i && m_axi_bready_o) begin
            logic b_bus_err_v;
            b_bus_err_v = (m_axi_bresp_i == AXI_RESP_SLVERR) ||
                          (m_axi_bresp_i == AXI_RESP_DECERR) ||
                          (m_axi_bid_i != AXI_ID_DMEM);
            wr_rsp_fault_q  <= b_bus_err_v;
`ifdef W4_AXI4_MUTANT_IGNORE_EXCL_OKAY
            // Negative-control mutant: drops EXOKAY vs OKAY distinction on exclusive writes.
            wr_rsp_exfail_q <= 1'b0;
`else
            // AMBA AXI4 A7.2.4: exclusive write (AWLOCK=1) returning OKAY means
            // exclusive failure (contention; memory unmodified), distinct from
            // EXOKAY (exclusive succeed) and SLVERR/DECERR (bus error).
            wr_rsp_exfail_q <= wr_amo_q && !b_bus_err_v &&
                               (m_axi_bresp_i == AXI_RESP_OKAY) &&
                               (m_axi_bresp_i != AXI_RESP_EXOKAY);
`endif
            wr_state_q      <= WR_RSP;
          end
        end

        WR_RSP: begin
          if (dmem_rsp_ready_i) begin
            if (wr_rsp_rem_q <= 4'd1) begin
              wr_rsp_rem_q    <= 4'd0;
              wr_rsp_exfail_q <= 1'b0;
              wr_state_q      <= WR_IDLE;
            end else begin
              wr_rsp_rem_q <= wr_rsp_rem_q - 4'd1;
            end
          end
        end

        default: begin
          wr_state_q   <= WR_IDLE;
          aw_pending_q <= 1'b0;
          w_pending_q  <= 1'b0;
        end
      endcase
    end
  end

endmodule : w4_chimera_mpu_axi4_bridge

`default_nettype wire
`endif // W4_CHIMERA_MPU_AXI4_BRIDGE_SV_
