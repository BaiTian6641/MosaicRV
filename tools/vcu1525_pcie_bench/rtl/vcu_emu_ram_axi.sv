// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// vcu_emu_ram_axi.sv -- 4 MiB VU9P UltraRAM (URAM288) Dual-Access Emulated
// Main RAM (0x4000_0000 .. 0x403F_FFFF) with:
//   * 4 Parallel 64-Bit Byte-Enabled UltraRAM Banks (256-Bit / 32B Line Wide):
//     Maps cleanly to 128 x URAM288 on xcvu9p (13.3% of VU9P UltraRAM).
//   * DUT Port (SLV0 AXI4 64-bit + Direct 256-bit `fill256` Sector Sideband):
//     - Serves single-beat (ARLEN=0) and multi-beat INCR bursts (e.g. ARLEN=3)
//       with simultaneous 256-bit `s0_fill256_valid_o`/`s0_fill256_data_o`!
//     - Host-configurable wait-state latency register (`lat_cycles_i = 0..31`)
//       modeling SRAM / L3 / external DRAM access latency.
//     - Strict OOB protection (`offset >= MAIN_RAM_KB*1024` -> `DECERR`).
//   * Host Port (PCIe XDMA / JTAG-to-AXI 64-bit AXI4 Bulk DMA Slave):
//     - Supports 1..256-beat INCR read & write bursts for millisecond ELF load
//       and live memory dump/compare even while DUT is running or halted.
// ============================================================================

`ifndef VCU_EMU_RAM_AXI_SV_
`define VCU_EMU_RAM_AXI_SV_

`default_nettype none

module vcu_uram_bank64 #(
    parameter int unsigned DEPTH = 131072,
    parameter int unsigned ADDR_W = $clog2(DEPTH)
) (
    input  logic              clk_i,
    input  logic              en_i,
    input  logic [7:0]        we_i,
    input  logic [ADDR_W-1:0] addr_i,
    input  logic [63:0]       wdata_i,
    output logic [63:0]       rdata_o
);
  (* ram_style = "ultra" *)
  logic [63:0] mem_q [0:DEPTH-1];
  logic [63:0] rdata_q;

  always_ff @(posedge clk_i) begin
    if (en_i) begin
      for (int b = 0; b < 8; b++) begin
        if (we_i[b]) begin
          mem_q[addr_i][b*8 +: 8] <= wdata_i[b*8 +: 8];
        end
      end
      rdata_q <= mem_q[addr_i];
    end
  end

  assign rdata_o = rdata_q;
endmodule : vcu_uram_bank64

module vcu_emu_ram_axi
  import vcu_bench_pkg::*;
#(
    parameter int unsigned MAIN_RAM_KB = 4096 // Default 4 MiB = 128 x URAM288
) (
    input  logic         clk_i,
    input  logic         rst_i,
    input  logic         clear_ctrs_i,
    input  logic [4:0]   lat_cycles_i,        // 0..31 configurable wait cycles

    // ------------------------------------------------------------------------
    // Port 1: DUT SLV0 AXI4 Slave (0x4000_0000 + offset[29:0])
    // ------------------------------------------------------------------------
    input  logic         s_axi_arvalid_i,
    output logic         s_axi_arready_o,
    input  logic [29:0]  s_axi_araddr_i,
    input  logic [7:0]   s_axi_arlen_i,
    input  logic [1:0]   s_axi_arid_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic         s_axi_aruser_dma_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic         s_axi_rvalid_o,
    input  logic         s_axi_rready_i,
    output logic [63:0]  s_axi_rdata_o,
    output logic [1:0]   s_axi_rresp_o,
    output logic         s_axi_rlast_o,
    output logic [1:0]   s_axi_rid_o,
    output logic         s0_fill256_valid_o,
    output logic [255:0] s0_fill256_data_o,

    input  logic         s_axi_awvalid_i,
    output logic         s_axi_awready_o,
    input  logic [29:0]  s_axi_awaddr_i,
    input  logic [1:0]   s_axi_awid_i,
    input  logic         s_axi_wvalid_i,
    output logic         s_axi_wready_o,
    input  logic [63:0]  s_axi_wdata_i,
    input  logic [7:0]   s_axi_wstrb_i,
    output logic         s_axi_bvalid_o,
    input  logic         s_axi_bready_i,
    output logic [1:0]   s_axi_bresp_o,
    output logic [1:0]   s_axi_bid_o,

    // ------------------------------------------------------------------------
    // Port 2: Host PCIe / JTAG-AXI Bulk Memory Port (64-bit INCR bursts)
    // ------------------------------------------------------------------------
    input  logic         h_axi_arvalid_i,
    output logic         h_axi_arready_o,
    input  logic [29:0]  h_axi_araddr_i,
    input  logic [7:0]   h_axi_arlen_i,
    output logic         h_axi_rvalid_o,
    input  logic         h_axi_rready_i,
    output logic [63:0]  h_axi_rdata_o,
    output logic [1:0]   h_axi_rresp_o,
    output logic         h_axi_rlast_o,

    input  logic         h_axi_awvalid_i,
    output logic         h_axi_awready_o,
    input  logic [29:0]  h_axi_awaddr_i,
    input  logic [7:0]   h_axi_awlen_i,
    input  logic         h_axi_wvalid_i,
    output logic         h_axi_wready_o,
    input  logic [63:0]  h_axi_wdata_i,
    input  logic [7:0]   h_axi_wstrb_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic         h_axi_wlast_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic         h_axi_bvalid_o,
    input  logic         h_axi_bready_i,
    output logic [1:0]   h_axi_bresp_o,

    // ------------------------------------------------------------------------
    // 64-Bit Hardware PMU Telemetry
    // ------------------------------------------------------------------------
    output logic [63:0]  pmu_rd_txns_o,
    output logic [63:0]  pmu_wr_txns_o,
    output logic [63:0]  pmu_oob_errs_o
);

  localparam int unsigned RAM_BYTES = MAIN_RAM_KB * 1024;
  localparam int unsigned RAM_WORDS = RAM_BYTES / 8;
  localparam int unsigned NUM_LINES = RAM_BYTES / 32;
  localparam int unsigned LINE_W    = (NUM_LINES <= 1) ? 1 : $clog2(NUM_LINES);

  // Unified UltraRAM Request Arbiter FSM (clean 1RW access, zero hazards)
  typedef enum logic [3:0] {
    ST_IDLE       = 4'd0,
    ST_DUT_RLAT   = 4'd1,
    ST_DUT_RRAM   = 4'd2,
    ST_DUT_RRESP  = 4'd3,
    ST_DUT_WLAT   = 4'd4,
    ST_DUT_WRESP  = 4'd5,
    ST_HOST_RRAM  = 4'd6,
    ST_HOST_RRESP = 4'd7,
    ST_HOST_WDATA = 4'd8,
    ST_HOST_WRESP = 4'd9
  } ram_state_e;

  ram_state_e   state_q;
  logic [4:0]   lat_cnt_q;
  logic [1:0]   rr_ptr_q; // Round-robin fairness between Host & DUT R/W

  // Captured DUT transaction state
  logic [26:0]  dut_word_q;
  logic [7:0]   dut_len_q;
  logic [7:0]   dut_beat_q;
  logic [1:0]   dut_id_q;
  logic         dut_oob_q;
  logic [255:0] line_buf_q;
  logic         line_latched_q;

  // Decoupled DUT AW / W holding latches (DUT SLV0 sends single-beat writes)
  logic         dut_aw_hold_q;
  logic [26:0]  dut_aw_word_q;
  logic [1:0]   dut_aw_id_q;
  logic         dut_w_hold_q;
  logic [63:0]  dut_w_data_q;
  logic [7:0]   dut_w_strb_q;

  // Captured Host burst state
  logic [26:0]  host_word_q;
  logic [7:0]   host_len_q;
  logic [7:0]   host_beat_q;
  logic         host_oob_q;
  logic         host_err_seen_q;

  // PMU Counters
  logic [63:0]  pmu_rd_q, pmu_wr_q, pmu_oob_q;

  // --------------------------------------------------------------------------
  // 4 Parallel 64-Bit UltraRAM Banks (256-Bit Line Width)
  // --------------------------------------------------------------------------
  logic              bank_en_c;
  logic [7:0]        bank_we_c [0:3];
  logic [LINE_W-1:0] bank_addr_c;
  logic [63:0]       bank_wdata_c;
  logic [63:0]       bank_rdata_w [0:3];

  genvar gb;
  generate
    for (gb = 0; gb < 4; gb++) begin : gen_uram_bank
      vcu_uram_bank64 #(
          .DEPTH  (NUM_LINES),
          .ADDR_W (LINE_W)
      ) u_bank (
          .clk_i   (clk_i),
          .en_i    (bank_en_c),
          .we_i    (bank_we_c[gb]),
          .addr_i  (bank_addr_c),
          .wdata_i (bank_wdata_c),
          .rdata_o (bank_rdata_w[gb])
      );
    end
  endgenerate

  wire [255:0] live_line256_c = line_latched_q
      ? line_buf_q
      : {bank_rdata_w[3], bank_rdata_w[2], bank_rdata_w[1], bank_rdata_w[0]};

  function automatic logic [63:0] sel_word64(input logic [255:0] ln, input logic [1:0] idx);
    unique case (idx)
      2'd0:    return ln[63:0];
      2'd1:    return ln[127:64];
      2'd2:    return ln[191:128];
      default: return ln[255:192];
    endcase
  endfunction

  // DUT AW/W capture handshakes
  assign s_axi_awready_o = !dut_aw_hold_q && (state_q != ST_DUT_WRESP);
  assign s_axi_wready_o  = !dut_w_hold_q  && (state_q != ST_DUT_WRESP);

  wire dut_aw_fire_c = s_axi_awvalid_i && s_axi_awready_o;
  wire dut_w_fire_c  = s_axi_wvalid_i  && s_axi_wready_o;
  wire dut_wr_rdy_c  = (dut_aw_hold_q || dut_aw_fire_c) && (dut_w_hold_q || dut_w_fire_c);

  wire [26:0] eff_dut_wr_word_c = dut_aw_hold_q ? dut_aw_word_q : s_axi_awaddr_i[29:3];
  wire [1:0]  eff_dut_wr_id_c   = dut_aw_hold_q ? dut_aw_id_q   : s_axi_awid_i;
  wire [63:0] eff_dut_wdata_c   = dut_w_hold_q  ? dut_w_data_q  : s_axi_wdata_i;
  wire [7:0]  eff_dut_wstrb_c   = dut_w_hold_q  ? dut_w_strb_q  : s_axi_wstrb_i;
  wire        eff_dut_wr_oob_c  = (eff_dut_wr_word_c >= 27'(RAM_WORDS));

  // Idle request selection (4 requesters: 0=Host W, 1=Host R, 2=DUT W, 3=DUT R)
  logic [1:0] win_sel_c;
  logic       win_valid_c;
  wire [3:0]  req_vec_c = {s_axi_arvalid_i, dut_wr_rdy_c, h_axi_arvalid_i, h_axi_awvalid_i};

  always_comb begin
    win_valid_c = 1'b0;
    win_sel_c   = 2'd0;
    for (int i = 0; i < 4; i++) begin
      logic [1:0] idx;
      idx = rr_ptr_q + 2'(i);
      if (!win_valid_c && req_vec_c[idx]) begin
        win_valid_c = 1'b1;
        win_sel_c   = idx;
      end
    end
  end

  assign h_axi_awready_o = (state_q == ST_IDLE) && win_valid_c && (win_sel_c == 2'd0);
  assign h_axi_arready_o = (state_q == ST_IDLE) && win_valid_c && (win_sel_c == 2'd1);
  assign s_axi_arready_o = (state_q == ST_IDLE) && win_valid_c && (win_sel_c == 2'd3);

  assign h_axi_wready_o  = (state_q == ST_HOST_WDATA);

  // Read & Write Response Signals
  wire dut_rd_last_c  = (dut_beat_q == dut_len_q);
  wire host_rd_last_c = (host_beat_q == host_len_q);

  assign s_axi_rvalid_o     = (state_q == ST_DUT_RRESP);
  assign s_axi_rdata_o      = dut_oob_q ? 64'hBAD0_DEC0_BAD0_DEC0 : sel_word64(live_line256_c, dut_word_q[1:0]);
  assign s_axi_rresp_o      = dut_oob_q ? AXI_RESP_DECERR : AXI_RESP_OKAY;
  assign s_axi_rlast_o      = dut_rd_last_c;
  assign s_axi_rid_o        = dut_id_q;
  assign s0_fill256_valid_o = (state_q == ST_DUT_RRESP) && !dut_oob_q;
  assign s0_fill256_data_o  = live_line256_c;

  assign s_axi_bvalid_o     = (state_q == ST_DUT_WRESP);
  assign s_axi_bresp_o      = dut_oob_q ? AXI_RESP_DECERR : AXI_RESP_OKAY;
  assign s_axi_bid_o        = dut_id_q;

  assign h_axi_rvalid_o     = (state_q == ST_HOST_RRESP);
  assign h_axi_rdata_o      = host_oob_q ? 64'hBAD0_DEC0_BAD0_DEC0 : sel_word64(live_line256_c, host_word_q[1:0]);
  assign h_axi_rresp_o      = host_oob_q ? AXI_RESP_DECERR : AXI_RESP_OKAY;
  assign h_axi_rlast_o      = host_rd_last_c;

  assign h_axi_bvalid_o     = (state_q == ST_HOST_WRESP);
  assign h_axi_bresp_o      = host_err_seen_q ? AXI_RESP_DECERR : AXI_RESP_OKAY;

  // Combinational UltraRAM Bank Control
  wire [26:0] dut_next_word_c  = dut_word_q  + 27'd1;
  wire [26:0] host_next_word_c = host_word_q + 27'd1;

  always_comb begin
    bank_en_c    = 1'b0;
    bank_addr_c  = '0;
    bank_wdata_c = 64'd0;
    for (int b = 0; b < 4; b++) bank_we_c[b] = 8'd0;

    unique case (state_q)
      ST_IDLE: begin
        if (win_valid_c) begin
          unique case (win_sel_c)
            2'd1: begin // Host AR: immediate RAM read
              if (h_axi_araddr_i[29:3] < 27'(RAM_WORDS)) begin
                bank_en_c   = 1'b1;
                bank_addr_c = h_axi_araddr_i[LINE_W+4:5];
              end
            end
            2'd2: begin // DUT AW+W: immediate RAM write if lat==0
              if ((lat_cycles_i == 5'd0) && !eff_dut_wr_oob_c) begin
                bank_en_c    = 1'b1;
                bank_addr_c  = eff_dut_wr_word_c[LINE_W+1:2];
                bank_wdata_c = eff_dut_wdata_c;
                bank_we_c[eff_dut_wr_word_c[1:0]] = eff_dut_wstrb_c;
              end
            end
            2'd3: begin // DUT AR: immediate RAM read if lat==0
              if ((lat_cycles_i == 5'd0) && (s_axi_araddr_i[29:3] < 27'(RAM_WORDS))) begin
                bank_en_c   = 1'b1;
                bank_addr_c = s_axi_araddr_i[LINE_W+4:5];
              end
            end
            default: ;
          endcase
        end
      end

      ST_DUT_RLAT: begin
        if ((lat_cnt_q <= 5'd1) && !dut_oob_q) begin
          bank_en_c   = 1'b1;
          bank_addr_c = dut_word_q[LINE_W+1:2];
        end
      end

      ST_DUT_RRESP: begin
        // Cross 32B line boundary on multi-beat read
        if (s_axi_rready_i && !dut_rd_last_c && (dut_word_q[1:0] == 2'b11) &&
            (dut_next_word_c < 27'(RAM_WORDS))) begin
          bank_en_c   = 1'b1;
          bank_addr_c = dut_next_word_c[LINE_W+1:2];
        end
      end

      ST_DUT_WLAT: begin
        if ((lat_cnt_q <= 5'd1) && !dut_oob_q) begin
          bank_en_c    = 1'b1;
          bank_addr_c  = dut_word_q[LINE_W+1:2];
          bank_wdata_c = dut_w_data_q;
          bank_we_c[dut_word_q[1:0]] = dut_w_strb_q;
        end
      end

      ST_HOST_RRESP: begin
        if (h_axi_rready_i && !host_rd_last_c && (host_word_q[1:0] == 2'b11) &&
            (host_next_word_c < 27'(RAM_WORDS))) begin
          bank_en_c   = 1'b1;
          bank_addr_c = host_next_word_c[LINE_W+1:2];
        end
      end

      ST_HOST_WDATA: begin
        if (h_axi_wvalid_i && (host_word_q < 27'(RAM_WORDS))) begin
          bank_en_c    = 1'b1;
          bank_addr_c  = host_word_q[LINE_W+1:2];
          bank_wdata_c = h_axi_wdata_i;
          bank_we_c[host_word_q[1:0]] = h_axi_wstrb_i;
        end
      end

      default: ;
    endcase
  end

  // Sequential State Machine
  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      state_q         <= ST_IDLE;
      lat_cnt_q       <= 5'd0;
      rr_ptr_q        <= 2'd0;
      dut_word_q      <= 27'd0;
      dut_len_q       <= 8'd0;
      dut_beat_q      <= 8'd0;
      dut_id_q        <= 2'd0;
      dut_oob_q       <= 1'b0;
      line_buf_q      <= 256'd0;
      line_latched_q  <= 1'b0;
      dut_aw_hold_q   <= 1'b0;
      dut_aw_word_q   <= 27'd0;
      dut_aw_id_q     <= 2'd0;
      dut_w_hold_q    <= 1'b0;
      dut_w_data_q    <= 64'd0;
      dut_w_strb_q    <= 8'd0;
      host_word_q     <= 27'd0;
      host_len_q      <= 8'd0;
      host_beat_q     <= 8'd0;
      host_oob_q      <= 1'b0;
      host_err_seen_q <= 1'b0;
      pmu_rd_q        <= 64'd0;
      pmu_wr_q        <= 64'd0;
      pmu_oob_q       <= 64'd0;
    end else begin
      if (clear_ctrs_i) begin
        pmu_rd_q  <= 64'd0;
        pmu_wr_q  <= 64'd0;
        pmu_oob_q <= 64'd0;
      end

      // Capture decoupled DUT AW / W
      if (dut_aw_fire_c) begin
        dut_aw_hold_q <= 1'b1;
        dut_aw_word_q <= s_axi_awaddr_i[29:3];
        dut_aw_id_q   <= s_axi_awid_i;
      end
      if (dut_w_fire_c) begin
        dut_w_hold_q  <= 1'b1;
        dut_w_data_q  <= s_axi_wdata_i;
        dut_w_strb_q  <= s_axi_wstrb_i;
      end

      unique case (state_q)
        ST_IDLE: begin
          line_latched_q <= 1'b0;
          if (win_valid_c) begin
            rr_ptr_q <= win_sel_c + 2'd1;
            unique case (win_sel_c)
              2'd0: begin // Host AW
                host_word_q     <= h_axi_awaddr_i[29:3];
                host_len_q      <= h_axi_awlen_i;
                host_beat_q     <= 8'd0;
                host_err_seen_q <= 1'b0;
                state_q         <= ST_HOST_WDATA;
              end

              2'd1: begin // Host AR
                host_word_q <= h_axi_araddr_i[29:3];
                host_len_q  <= h_axi_arlen_i;
                host_beat_q <= 8'd0;
                host_oob_q  <= (h_axi_araddr_i[29:3] >= 27'(RAM_WORDS));
                state_q     <= ST_HOST_RRESP; // RAM read issued in comb above, rdata ready next cycle!
              end

              2'd2: begin // DUT AW+W
                dut_word_q    <= eff_dut_wr_word_c;
                dut_id_q      <= eff_dut_wr_id_c;
                dut_w_data_q  <= eff_dut_wdata_c;
                dut_w_strb_q  <= eff_dut_wstrb_c;
                dut_oob_q     <= eff_dut_wr_oob_c;
                dut_aw_hold_q <= 1'b0;
                dut_w_hold_q  <= 1'b0;
                if (!clear_ctrs_i) begin
                  pmu_wr_q <= pmu_wr_q + 64'd1;
                  if (eff_dut_wr_oob_c) pmu_oob_q <= pmu_oob_q + 64'd1;
                end
                if (lat_cycles_i == 5'd0) begin
                  state_q <= ST_DUT_WRESP;
                end else begin
                  lat_cnt_q <= lat_cycles_i;
                  state_q   <= ST_DUT_WLAT;
                end
              end

              2'd3: begin // DUT AR
                dut_word_q <= s_axi_araddr_i[29:3];
                dut_len_q  <= s_axi_arlen_i;
                dut_beat_q <= 8'd0;
                dut_id_q   <= s_axi_arid_i;
                dut_oob_q  <= (s_axi_araddr_i[29:3] >= 27'(RAM_WORDS));
                if (!clear_ctrs_i) begin
                  pmu_rd_q <= pmu_rd_q + 64'd1;
                  if (s_axi_araddr_i[29:3] >= 27'(RAM_WORDS)) pmu_oob_q <= pmu_oob_q + 64'd1;
                end
                if (lat_cycles_i == 5'd0) begin
                  state_q <= ST_DUT_RRESP;
                end else begin
                  lat_cnt_q <= lat_cycles_i;
                  state_q   <= ST_DUT_RLAT;
                end
              end
            endcase
          end
        end

        ST_DUT_RLAT: begin
          if (lat_cnt_q <= 5'd1) begin
            lat_cnt_q <= 5'd0;
            state_q   <= ST_DUT_RRESP;
          end else begin
            lat_cnt_q <= lat_cnt_q - 5'd1;
          end
        end

        ST_DUT_RRAM: begin
          line_latched_q <= 1'b0;
          state_q        <= ST_DUT_RRESP;
        end

        ST_DUT_RRESP: begin
          if (!line_latched_q) begin
            line_buf_q     <= live_line256_c;
            line_latched_q <= 1'b1;
          end
          if (s_axi_rready_i) begin
            if (dut_rd_last_c) begin
              line_latched_q <= 1'b0;
              state_q        <= ST_IDLE;
            end else begin
              dut_beat_q <= dut_beat_q + 8'd1;
              dut_word_q <= dut_next_word_c;
              dut_oob_q  <= (dut_next_word_c >= 27'(RAM_WORDS));
              if ((dut_next_word_c >= 27'(RAM_WORDS)) && !dut_oob_q && !clear_ctrs_i) begin
                pmu_oob_q <= pmu_oob_q + 64'd1;
              end
              if (dut_word_q[1:0] == 2'b11) begin
                // Next 32B line already issued to URAM in comb above -> ready next cycle!
                line_latched_q <= 1'b0;
              end
            end
          end
        end

        ST_DUT_WLAT: begin
          if (lat_cnt_q <= 5'd1) begin
            lat_cnt_q <= 5'd0;
            state_q   <= ST_DUT_WRESP;
          end else begin
            lat_cnt_q <= lat_cnt_q - 5'd1;
          end
        end

        ST_DUT_WRESP: begin
          if (s_axi_bready_i) begin
            state_q <= ST_IDLE;
          end
        end

        ST_HOST_RRAM: begin
          line_latched_q <= 1'b0;
          state_q        <= ST_HOST_RRESP;
        end

        ST_HOST_RRESP: begin
          if (!line_latched_q) begin
            line_buf_q     <= live_line256_c;
            line_latched_q <= 1'b1;
          end
          if (h_axi_rready_i) begin
            if (host_rd_last_c) begin
              line_latched_q <= 1'b0;
              state_q        <= ST_IDLE;
            end else begin
              host_beat_q <= host_beat_q + 8'd1;
              host_word_q <= host_next_word_c;
              host_oob_q  <= (host_next_word_c >= 27'(RAM_WORDS));
              if (host_word_q[1:0] == 2'b11) begin
                line_latched_q <= 1'b0;
              end
            end
          end
        end

        ST_HOST_WDATA: begin
          if (h_axi_wvalid_i) begin
            if (host_word_q >= 27'(RAM_WORDS)) begin
              host_err_seen_q <= 1'b1;
            end
            if (host_beat_q == host_len_q) begin
              state_q <= ST_HOST_WRESP;
            end else begin
              host_beat_q <= host_beat_q + 8'd1;
              host_word_q <= host_next_word_c;
            end
          end
        end

        ST_HOST_WRESP: begin
          if (h_axi_bready_i) begin
            state_q <= ST_IDLE;
          end
        end

        default: state_q <= ST_IDLE;
      endcase
    end
  end

  assign pmu_rd_txns_o  = pmu_rd_q;
  assign pmu_wr_txns_o  = pmu_wr_q;
  assign pmu_oob_errs_o = pmu_oob_q;

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_adr_lo_w = |{s_axi_araddr_i[2:0], s_axi_awaddr_i[2:0],
                           h_axi_araddr_i[2:0], h_axi_awaddr_i[2:0]};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : vcu_emu_ram_axi

`default_nettype wire
`endif // VCU_EMU_RAM_AXI_SV_
