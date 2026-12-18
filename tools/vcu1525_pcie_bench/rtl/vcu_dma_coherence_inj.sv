// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// vcu_dma_coherence_inj.sv -- Host-Controlled External Write-DMA (M3) Hardware
// Cache-Coherence Injector for VCU1525 Silicon & Verilator Verification.
//
// AXI-Lite Register Map (offset within 0x0001_8000..0x0001_FFFF):
//   +0x00 DMA_CTRL       (RW): W[0]=start_pulse, W[1]=clear_status,
//                              W[3:2]=pattern_mode (0: (seq<<32)|pa[31:0],
//                              1: seed ^ pa, 2: LFSR64 PRBS), W[16]=update_mode
//                              R[0]=busy, R[1]=done, R[3:2]=pattern_mode,
//                              R[5:4]=last_bresp, R[6]=err_sticky
//   +0x08 DMA_BASE_LO    (RW): Target base PA [31:0]  (default 0x4000_8000)
//   +0x0C DMA_BASE_HI    (RW): Target base PA [63:32] (default 0x0000_0000)
//   +0x10 DMA_BURST_CFG  (RW): [7:0]=awlen (0..255 -> 1..256 beats/burst),
//                              [10:8]=awsize (default 3 = 8B),
//                              [12:11]=awburst (default 2'b01 = INCR),
//                              [31:16]=burst_count (1..65535, default 1)
//   +0x14 DMA_STRIDE_GAP (RW): [15:0]=stride_bytes between bursts,
//                              [31:16]=gap_cycles between bursts
//   +0x18 DMA_SEED_LO    (RW): Pattern seed / initial sequence [31:0]
//   +0x1C DMA_SEED_HI    (RW): Pattern seed [63:32]
//   +0x20 DMA_ELAPSED    (R) : Cycles elapsed from start to final B handshake
//   +0x24 DMA_BEATS_DONE (R) : Total 64-bit W beats accepted
//   +0x28 DMA_BURSTS_DONE(R) : Total bursts completed (BVALID && BREADY)
//   +0x2C DMA_SNOOP_DELTA(R) : Hardware snoop invalidations observed during run
// ============================================================================

`ifndef VCU_DMA_COHERENCE_INJ_SV_
`define VCU_DMA_COHERENCE_INJ_SV_

`default_nettype none

module vcu_dma_coherence_inj
  import vcu_bench_pkg::*;
(
    input  logic        clk_i,
    input  logic        rst_i,

    // Register Slice Interface (from Control BAR decoder, 1-cycle req pulse)
    input  logic        reg_req_i,
    input  logic        reg_we_i,
    input  logic [7:0]  reg_addr_i,
    input  logic [31:0] reg_wdata_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [3:0]  reg_wstrb_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [31:0] reg_rdata_o,

    // Live DUT Hardware Snoop Counter (to measure exact snoop delta per run)
    input  logic [63:0] dut_snoop_invs_i,

    // AXI4 Write-Only Master (drives W1.5 v5.6 M3 `ext_dma_*`)
    output logic        m_axi_awvalid_o,
    input  logic        m_axi_awready_i,
    output logic [63:0] m_axi_awaddr_o,
    output logic [7:0]  m_axi_awlen_o,
    output logic [2:0]  m_axi_awsize_o,
    output logic [1:0]  m_axi_awburst_o,
    output logic        m_axi_wvalid_o,
    input  logic        m_axi_wready_i,
    output logic [63:0] m_axi_wdata_o,
    output logic [7:0]  m_axi_wstrb_o,
    output logic        m_axi_wlast_o,
    input  logic        m_axi_bvalid_i,
    output logic        m_axi_bready_o,
    input  logic [1:0]  m_axi_bresp_i,

    // Status Flags
    output logic        busy_o,
    output logic        done_o
);

  typedef enum logic [2:0] {
    INJ_IDLE  = 3'd0,
    INJ_ISS   = 3'd1,
    INJ_WAITB = 3'd2,
    INJ_GAP   = 3'd3
  } inj_state_e;

  inj_state_e  state_q;
  logic [1:0]  pat_mode_q;
  logic [63:0] cfg_base_q;
  logic [7:0]  cfg_awlen_q;
  logic [2:0]  cfg_awsize_q;
  logic [1:0]  cfg_awburst_q;
  logic [15:0] cfg_burst_cnt_q;
  logic [15:0] cfg_stride_q;
  logic [15:0] cfg_gap_q;
  logic [63:0] cfg_seed_q;

  // Run-time state
  logic [63:0] cur_burst_pa_q;
  logic [63:0] cur_beat_pa_q;
  logic [63:0] cur_seq_q;
  logic [63:0] lfsr_q;
  logic [7:0]  beat_idx_q;
  logic [15:0] bursts_rem_q;
  logic [15:0] gap_cnt_q;
  logic        aw_sent_q;
  logic        w_done_q;

  // Telemetry & Status
  logic        done_q;
  logic        err_sticky_q;
  logic [1:0]  last_bresp_q;
  logic [31:0] elapsed_cyc_q;
  logic [31:0] beats_done_q;
  logic [31:0] bursts_done_q;
  logic [63:0] snoop_start_q;
  logic [31:0] snoop_delta_q;

  // Pattern generator
  logic [63:0] beat_wdata_c;
  always_comb begin
    unique case (pat_mode_q)
      2'd0:    beat_wdata_c = {cur_seq_q[31:0], cur_beat_pa_q[31:0]};
      2'd1:    beat_wdata_c = cfg_seed_q ^ cur_beat_pa_q;
      default: beat_wdata_c = lfsr_q;
    endcase
  end

  assign m_axi_awvalid_o = (state_q == INJ_ISS) && !aw_sent_q;
  assign m_axi_awaddr_o  = cur_burst_pa_q;
  assign m_axi_awlen_o   = cfg_awlen_q;
  assign m_axi_awsize_o  = cfg_awsize_q;
  assign m_axi_awburst_o = cfg_awburst_q;

  assign m_axi_wvalid_o  = (state_q == INJ_ISS) && !w_done_q;
  assign m_axi_wdata_o   = beat_wdata_c;
  assign m_axi_wstrb_o   = 8'hFF;
  assign m_axi_wlast_o   = (beat_idx_q == cfg_awlen_q);

  assign m_axi_bready_o  = (state_q == INJ_ISS) || (state_q == INJ_WAITB);

  assign busy_o = (state_q != INJ_IDLE);
  assign done_o = done_q;

  wire aw_fire_c = m_axi_awvalid_o && m_axi_awready_i;
  wire w_fire_c  = m_axi_wvalid_o  && m_axi_wready_i;
  wire b_fire_c  = m_axi_bvalid_i  && m_axi_bready_o;

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      state_q         <= INJ_IDLE;
      pat_mode_q      <= 2'd0;
      cfg_base_q      <= 64'h0000_0000_4000_8000;
      cfg_awlen_q     <= 8'd3;    // Default 4-beat (32B line) burst
      cfg_awsize_q    <= 3'd3;    // 8-byte 64-bit beat
      cfg_awburst_q   <= 2'b01;   // INCR
      cfg_burst_cnt_q <= 16'd1;
      cfg_stride_q    <= 16'd32;
      cfg_gap_q       <= 16'd0;
      cfg_seed_q      <= 64'h0000_0000_0000_0001;
      cur_burst_pa_q  <= 64'd0;
      cur_beat_pa_q   <= 64'd0;
      cur_seq_q       <= 64'd0;
      lfsr_q          <= 64'h9E37_79B9_7F4A_7C15;
      beat_idx_q      <= 8'd0;
      bursts_rem_q    <= 16'd0;
      gap_cnt_q       <= 16'd0;
      aw_sent_q       <= 1'b0;
      w_done_q        <= 1'b0;
      done_q          <= 1'b0;
      err_sticky_q    <= 1'b0;
      last_bresp_q    <= 2'b00;
      elapsed_cyc_q   <= 32'd0;
      beats_done_q    <= 32'd0;
      bursts_done_q   <= 32'd0;
      snoop_start_q   <= 64'd0;
      snoop_delta_q   <= 32'd0;
    end else begin
      if (state_q != INJ_IDLE) begin
        elapsed_cyc_q <= elapsed_cyc_q + 32'd1;
        snoop_delta_q <= 32'(dut_snoop_invs_i - snoop_start_q);
      end

      // Configuration & Trigger Writes (only modifiable while IDLE)
      if (reg_req_i && reg_we_i) begin
        unique case (reg_addr_i[7:2])
          6'h00: begin // +0x00 DMA_CTRL
            if (reg_wdata_i[1] && (state_q == INJ_IDLE)) begin
              done_q        <= 1'b0;
              err_sticky_q  <= 1'b0;
              last_bresp_q  <= 2'b00;
              elapsed_cyc_q <= 32'd0;
              beats_done_q  <= 32'd0;
              bursts_done_q <= 32'd0;
              snoop_delta_q <= 32'd0;
            end
            if (reg_wdata_i[16] && (state_q == INJ_IDLE)) begin
              pat_mode_q <= reg_wdata_i[3:2];
            end
            if (reg_wdata_i[0] && (state_q == INJ_IDLE)) begin
              cur_burst_pa_q <= cfg_base_q;
              cur_beat_pa_q  <= cfg_base_q;
              cur_seq_q      <= cfg_seed_q;
              lfsr_q         <= (cfg_seed_q == 64'd0) ? 64'h9E37_79B9_7F4A_7C15 : cfg_seed_q;
              beat_idx_q     <= 8'd0;
              bursts_rem_q   <= (cfg_burst_cnt_q == 16'd0) ? 16'd1 : cfg_burst_cnt_q;
              aw_sent_q      <= 1'b0;
              w_done_q       <= 1'b0;
              done_q         <= 1'b0;
              err_sticky_q   <= 1'b0;
              last_bresp_q   <= 2'b00;
              elapsed_cyc_q  <= 32'd0;
              beats_done_q   <= 32'd0;
              bursts_done_q  <= 32'd0;
              snoop_start_q  <= dut_snoop_invs_i;
              snoop_delta_q  <= 32'd0;
              state_q        <= INJ_ISS;
            end
          end
          6'h02: if (state_q == INJ_IDLE) cfg_base_q[31:0]  <= reg_wdata_i;
          6'h03: if (state_q == INJ_IDLE) cfg_base_q[63:32] <= reg_wdata_i;
          6'h04: if (state_q == INJ_IDLE) begin
            cfg_awlen_q     <= reg_wdata_i[7:0];
            cfg_awsize_q    <= reg_wdata_i[10:8];
            cfg_awburst_q   <= reg_wdata_i[12:11];
            cfg_burst_cnt_q <= reg_wdata_i[31:16];
          end
          6'h05: if (state_q == INJ_IDLE) begin
            cfg_stride_q <= reg_wdata_i[15:0];
            cfg_gap_q    <= reg_wdata_i[31:16];
          end
          6'h06: if (state_q == INJ_IDLE) cfg_seed_q[31:0]  <= reg_wdata_i;
          6'h07: if (state_q == INJ_IDLE) cfg_seed_q[63:32] <= reg_wdata_i;
          default: ;
        endcase
      end

      // DMA Burst FSM
      unique case (state_q)
        INJ_IDLE: ;

        INJ_ISS: begin
          if (aw_fire_c) begin
            aw_sent_q <= 1'b1;
          end
          if (w_fire_c) begin
            beats_done_q  <= beats_done_q + 32'd1;
            cur_beat_pa_q <= cur_beat_pa_q + 64'd8;
            lfsr_q        <= {lfsr_q[62:0], lfsr_q[63] ^ lfsr_q[62] ^ lfsr_q[60] ^ lfsr_q[59]};
            if (beat_idx_q == cfg_awlen_q) begin
              w_done_q <= 1'b1;
            end else begin
              beat_idx_q <= beat_idx_q + 8'd1;
            end
          end

          if (b_fire_c) begin
            // B arrived same cycle as last W (if slave responds fast)
            last_bresp_q  <= m_axi_bresp_i;
            if (m_axi_bresp_i != AXI_RESP_OKAY) err_sticky_q <= 1'b1;
            bursts_done_q <= bursts_done_q + 32'd1;
            snoop_delta_q <= 32'(dut_snoop_invs_i - snoop_start_q);
            if (bursts_rem_q <= 16'd1) begin
              bursts_rem_q <= 16'd0;
              done_q       <= 1'b1;
              state_q      <= INJ_IDLE;
            end else begin
              bursts_rem_q   <= bursts_rem_q - 16'd1;
              cur_burst_pa_q <= cur_burst_pa_q + 64'(cfg_stride_q);
              cur_beat_pa_q  <= cur_burst_pa_q + 64'(cfg_stride_q);
              cur_seq_q      <= cur_seq_q + 64'd1;
              beat_idx_q     <= 8'd0;
              aw_sent_q      <= 1'b0;
              w_done_q       <= 1'b0;
              if (cfg_gap_q == 16'd0) begin
                state_q <= INJ_ISS;
              end else begin
                gap_cnt_q <= cfg_gap_q;
                state_q   <= INJ_GAP;
              end
            end
          end else if ((aw_sent_q || aw_fire_c) && (w_done_q || (w_fire_c && (beat_idx_q == cfg_awlen_q)))) begin
            state_q <= INJ_WAITB;
          end
        end

        INJ_WAITB: begin
          if (b_fire_c) begin
            last_bresp_q  <= m_axi_bresp_i;
            if (m_axi_bresp_i != AXI_RESP_OKAY) err_sticky_q <= 1'b1;
            bursts_done_q <= bursts_done_q + 32'd1;
            snoop_delta_q <= 32'(dut_snoop_invs_i - snoop_start_q);
            if (bursts_rem_q <= 16'd1) begin
              bursts_rem_q <= 16'd0;
              done_q       <= 1'b1;
              state_q      <= INJ_IDLE;
            end else begin
              bursts_rem_q   <= bursts_rem_q - 16'd1;
              cur_burst_pa_q <= cur_burst_pa_q + 64'(cfg_stride_q);
              cur_beat_pa_q  <= cur_burst_pa_q + 64'(cfg_stride_q);
              cur_seq_q      <= cur_seq_q + 64'd1;
              beat_idx_q     <= 8'd0;
              aw_sent_q      <= 1'b0;
              w_done_q       <= 1'b0;
              if (cfg_gap_q == 16'd0) begin
                state_q <= INJ_ISS;
              end else begin
                gap_cnt_q <= cfg_gap_q;
                state_q   <= INJ_GAP;
              end
            end
          end
        end

        INJ_GAP: begin
          if (gap_cnt_q <= 16'd1) begin
            gap_cnt_q <= 16'd0;
            state_q   <= INJ_ISS;
          end else begin
            gap_cnt_q <= gap_cnt_q - 16'd1;
          end
        end

        default: state_q <= INJ_IDLE;
      endcase
    end
  end

  // Combinational Register Read Mux
  always_comb begin
    unique case (reg_addr_i[7:2])
      6'h00:   reg_rdata_o = {25'd0, err_sticky_q, last_bresp_q, pat_mode_q, done_q, (state_q != INJ_IDLE)};
      6'h02:   reg_rdata_o = cfg_base_q[31:0];
      6'h03:   reg_rdata_o = cfg_base_q[63:32];
      6'h04:   reg_rdata_o = {cfg_burst_cnt_q, 3'd0, cfg_awburst_q, cfg_awsize_q, cfg_awlen_q};
      6'h05:   reg_rdata_o = {cfg_gap_q, cfg_stride_q};
      6'h06:   reg_rdata_o = cfg_seed_q[31:0];
      6'h07:   reg_rdata_o = cfg_seed_q[63:32];
      6'h08:   reg_rdata_o = elapsed_cyc_q;
      6'h09:   reg_rdata_o = beats_done_q;
      6'h0A:   reg_rdata_o = bursts_done_q;
      6'h0B:   reg_rdata_o = snoop_delta_q;
      default: reg_rdata_o = 32'd0;
    endcase
  end

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_reg_adr_lo_w = |reg_addr_i[1:0];
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : vcu_dma_coherence_inj

`default_nettype wire
`endif // VCU_DMA_COHERENCE_INJ_SV_
