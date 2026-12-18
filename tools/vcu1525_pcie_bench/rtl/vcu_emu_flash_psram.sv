// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// vcu_emu_flash_psram.sv -- Emulated Dual-CS Storage Hierarchy for VCU1525:
//   * CS0# (0x2000_0000 .. 0x200F_FFFF): 1 MiB Emulated XIP SPI Flash (RO to DUT)
//   * CS1# (0x3000_0000 .. 0x300F_FFFF): 1 MiB Emulated QSPI PSRAM    (RW to DUT)
//
// Backed by VU9P UltraRAM (`vcu_uram_bank64`: 32 + 32 = 64 URAM288 total = 6.7%).
// Features:
//   * Connects cleanly to W1.5 `tang_xip_cache_prefetch`'s downstream 64-bit
//     `xip_*` stream interface (supporting demand misses, autonomous next-line
//     prefetch aborts `xip_abort_i`, and 32B dirty PSRAM eviction writebacks!).
//   * Independent configurable wait-state latency injection for CS0# Flash
//     (`flash_lat_cyc_i = 0..63`) and CS1# PSRAM (`psram_lat_cyc_i = 0..63`).
//   * Dual-access Host PCIe / JTAG-AXI 64-bit Bulk Memory Slave (`h_axi_*`,
//     bit[28] selects 0=Flash 0x20xx_xxxx, 1=PSRAM 0x30xx_xxxx) for instant
//     preload, live inspection, and verification without slow SPI bit-banging.
//   * Also provides clean Wishbone MMIO responder for `0x1004_0000` (`SLV_FLASH`).
// ============================================================================

`ifndef VCU_EMU_FLASH_PSRAM_SV_
`define VCU_EMU_FLASH_PSRAM_SV_

`default_nettype none

module vcu_emu_flash_psram
  import vcu_bench_pkg::*;
#(
    parameter int unsigned FLASH_KB = 1024, // 1 MiB CS0# XIP Flash
    parameter int unsigned PSRAM_KB = 1024  // 1 MiB CS1# QSPI PSRAM
) (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic [5:0]  flash_lat_cyc_i,
    input  logic [5:0]  psram_lat_cyc_i,

    // ------------------------------------------------------------------------
    // Port 1A: Downstream 64-Bit Stream Slave from `tang_xip_cache_prefetch`
    // ------------------------------------------------------------------------
    input  logic        xip_cyc_i,
    input  logic        xip_stb_i,
    input  logic        xip_we_i,
    input  logic        xip_cs_sel_i,   // 0 = CS0# Flash, 1 = CS1# PSRAM
    input  logic [23:0] xip_adr_i,      // Byte offset within 16 MiB CS window
    input  logic [63:0] xip_wdata_i,
    input  logic [7:0]  xip_wstrb_i,
    input  logic        xip_abort_i,
    output logic        xip_ack_o,
    output logic        xip_err_o,
    output logic [63:0] xip_dat_o,
    output logic        xip_busy_o,

    // ------------------------------------------------------------------------
    // Port 1B: SPI Flash MMIO Wishbone Slave (`0x1004_0000`)
    // ------------------------------------------------------------------------
    input  logic        mmio_wb_cyc_i,
    input  logic        mmio_wb_stb_i,
    input  logic        mmio_wb_we_i,
    input  logic [7:0]  mmio_wb_adr_i,
    input  logic [63:0] mmio_wb_dat_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [7:0]  mmio_wb_sel_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic        mmio_wb_stall_o,
    output logic        mmio_wb_ack_o,
    output logic        mmio_wb_err_o,
    output logic [63:0] mmio_wb_dat_o,
    output logic        spi_mmio_active_o,

    // ------------------------------------------------------------------------
    // Port 2: Host PCIe / JTAG-AXI Bulk Memory Port
    //   `h_cs_sel_*` = 0 -> CS0# Flash (0x2000_0000+), 1 -> CS1# PSRAM (0x3000_0000+)
    // ------------------------------------------------------------------------
    input  logic        h_axi_arvalid_i,
    output logic        h_axi_arready_o,
    input  logic        h_axi_arcs_i,
    input  logic [23:0] h_axi_araddr_i,
    input  logic [7:0]  h_axi_arlen_i,
    output logic        h_axi_rvalid_o,
    input  logic        h_axi_rready_i,
    output logic [63:0] h_axi_rdata_o,
    output logic [1:0]  h_axi_rresp_o,
    output logic        h_axi_rlast_o,

    input  logic        h_axi_awvalid_i,
    output logic        h_axi_awready_o,
    input  logic        h_axi_awcs_i,
    input  logic [23:0] h_axi_awaddr_i,
    input  logic [7:0]  h_axi_awlen_i,
    input  logic        h_axi_wvalid_i,
    output logic        h_axi_wready_o,
    input  logic [63:0] h_axi_wdata_i,
    input  logic [7:0]  h_axi_wstrb_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic        h_axi_wlast_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic        h_axi_bvalid_o,
    input  logic        h_axi_bready_i,
    output logic [1:0]  h_axi_bresp_o
);

  localparam int unsigned FLASH_WORDS = (FLASH_KB * 1024) / 8; // 131072
  localparam int unsigned PSRAM_WORDS = (PSRAM_KB * 1024) / 8; // 131072
  localparam int unsigned FL_W        = $clog2(FLASH_WORDS);   // 17
  localparam int unsigned PS_W        = $clog2(PSRAM_WORDS);   // 17

  // --------------------------------------------------------------------------
  // 1. Two Dedicated 64-Bit UltraRAM Arrays (CS0# Flash + CS1# PSRAM)
  // --------------------------------------------------------------------------
  logic            fl_en_c, ps_en_c;
  logic [7:0]      fl_we_c, ps_we_c;
  logic [FL_W-1:0] fl_addr_c;
  logic [PS_W-1:0] ps_addr_c;
  logic [63:0]     fl_wdata_c, ps_wdata_c;
  logic [63:0]     fl_rdata_w, ps_rdata_w;

  vcu_uram_bank64 #(.DEPTH(FLASH_WORDS), .ADDR_W(FL_W)) u_flash_uram (
      .clk_i   (clk_i),
      .en_i    (fl_en_c),
      .we_i    (fl_we_c),
      .addr_i  (fl_addr_c),
      .wdata_i (fl_wdata_c),
      .rdata_o (fl_rdata_w)
  );

  vcu_uram_bank64 #(.DEPTH(PSRAM_WORDS), .ADDR_W(PS_W)) u_psram_uram (
      .clk_i   (clk_i),
      .en_i    (ps_en_c),
      .we_i    (ps_we_c),
      .addr_i  (ps_addr_c),
      .wdata_i (ps_wdata_c),
      .rdata_o (ps_rdata_w)
  );

  // --------------------------------------------------------------------------
  // 2. Unified Access FSM (Arbitrates Host AXI4 Bursts vs DUT XIP/PSRAM Stream)
  // --------------------------------------------------------------------------
  typedef enum logic [2:0] {
    FP_IDLE       = 3'd0,
    FP_XIP_LAT    = 3'd1,
    FP_XIP_ACK    = 3'd2,
    FP_HOST_RRESP = 3'd3,
    FP_HOST_WDATA = 3'd4,
    FP_HOST_WRESP = 3'd5
  } fp_state_e;

  fp_state_e   state_q;
  logic [5:0]  lat_cnt_q;
  logic        xip_cs_q;
  logic        xip_we_q;
  logic [20:0] xip_word_q;
  logic [63:0] xip_wdata_q;
  logic [7:0]  xip_wstrb_q;
  logic        xip_oob_q;

  logic        host_cs_q;
  logic [20:0] host_word_q;
  logic [7:0]  host_len_q;
  logic [7:0]  host_beat_q;
  logic        host_oob_q;
  logic        host_err_seen_q;
  logic [63:0] host_rbuf_q;
  logic        host_rlatched_q;

  wire xip_req_c = xip_cyc_i && xip_stb_i && !xip_abort_i;
  wire [5:0] xip_eff_lat_c = xip_cs_sel_i ? psram_lat_cyc_i : flash_lat_cyc_i;

  // Priority: Host AW -> Host AR -> DUT XIP/PSRAM
  assign h_axi_awready_o = (state_q == FP_IDLE) && h_axi_awvalid_i;
  assign h_axi_arready_o = (state_q == FP_IDLE) && !h_axi_awvalid_i && h_axi_arvalid_i;
  assign h_axi_wready_o  = (state_q == FP_HOST_WDATA);

  wire host_rd_last_c      = (host_beat_q == host_len_q);
  wire [20:0] host_next_w  = host_word_q + 21'd1;
  wire [20:0] max_host_w_c = host_cs_q ? 21'(PSRAM_WORDS) : 21'(FLASH_WORDS);

  wire [63:0] cur_ram_rdata_c = host_cs_q ? ps_rdata_w : fl_rdata_w;

  assign h_axi_rvalid_o = (state_q == FP_HOST_RRESP);
  assign h_axi_rdata_o  = host_oob_q ? 64'hBAD0_DEC0_BAD0_DEC0
                                     : (host_rlatched_q ? host_rbuf_q : cur_ram_rdata_c);
  assign h_axi_rresp_o  = host_oob_q ? AXI_RESP_DECERR : AXI_RESP_OKAY;
  assign h_axi_rlast_o  = host_rd_last_c;

  assign h_axi_bvalid_o = (state_q == FP_HOST_WRESP);
  assign h_axi_bresp_o  = host_err_seen_q ? AXI_RESP_DECERR : AXI_RESP_OKAY;

  // XIP outputs (Note: out-of-bounds Flash reads return 0xFFFF_FFFF_FFFF_FFFF
  // like erased NOR flash; writes to CS0# Flash from DUT are ignored/blocked)
  assign xip_ack_o  = (state_q == FP_XIP_ACK) && !xip_abort_i;
  assign xip_err_o  = 1'b0;
  assign xip_dat_o  = xip_oob_q ? 64'hFFFF_FFFF_FFFF_FFFF
                                : (xip_cs_q ? ps_rdata_w : fl_rdata_w);
  assign xip_busy_o = (state_q == FP_XIP_LAT) || (state_q == FP_XIP_ACK);

  // Combinational UltraRAM Enables
  always_comb begin
    fl_en_c    = 1'b0;
    fl_we_c    = 8'd0;
    fl_addr_c  = '0;
    fl_wdata_c = 64'd0;

    ps_en_c    = 1'b0;
    ps_we_c    = 8'd0;
    ps_addr_c  = '0;
    ps_wdata_c = 64'd0;

    unique case (state_q)
      FP_IDLE: begin
        if (h_axi_awvalid_i) begin
          // Wait for WDATA in FP_HOST_WDATA
        end else if (h_axi_arvalid_i) begin
          if (!h_axi_arcs_i && (h_axi_araddr_i[23:3] < 21'(FLASH_WORDS))) begin
            fl_en_c   = 1'b1;
            fl_addr_c = h_axi_araddr_i[FL_W+2:3];
          end else if (h_axi_arcs_i && (h_axi_araddr_i[23:3] < 21'(PSRAM_WORDS))) begin
            ps_en_c   = 1'b1;
            ps_addr_c = h_axi_araddr_i[PS_W+2:3];
          end
        end else if (xip_req_c) begin
          if (xip_eff_lat_c == 6'd0) begin
            if (!xip_cs_sel_i && (xip_adr_i[23:3] < 21'(FLASH_WORDS))) begin
              fl_en_c   = 1'b1;
              fl_addr_c = xip_adr_i[FL_W+2:3];
              fl_we_c   = 8'd0; // CS0# Flash is strictly Read-Only to DUT!
            end else if (xip_cs_sel_i && (xip_adr_i[23:3] < 21'(PSRAM_WORDS))) begin
              ps_en_c    = 1'b1;
              ps_addr_c  = xip_adr_i[PS_W+2:3];
              ps_wdata_c = xip_wdata_i;
              ps_we_c    = xip_we_i ? xip_wstrb_i : 8'd0;
            end
          end
        end
      end

      FP_XIP_LAT: begin
        if (!xip_abort_i && (lat_cnt_q <= 6'd1) && !xip_oob_q) begin
          if (!xip_cs_q) begin
            fl_en_c   = 1'b1;
            fl_addr_c = xip_word_q[FL_W-1:0];
            fl_we_c   = 8'd0;
          end else begin
            ps_en_c    = 1'b1;
            ps_addr_c  = xip_word_q[PS_W-1:0];
            ps_wdata_c = xip_wdata_q;
            ps_we_c    = xip_we_q ? xip_wstrb_q : 8'd0;
          end
        end
      end

      FP_HOST_RRESP: begin
        if (h_axi_rready_i && !host_rd_last_c && (host_next_w < max_host_w_c)) begin
          if (!host_cs_q) begin
            fl_en_c   = 1'b1;
            fl_addr_c = host_next_w[FL_W-1:0];
          end else begin
            ps_en_c   = 1'b1;
            ps_addr_c = host_next_w[PS_W-1:0];
          end
        end
      end

      FP_HOST_WDATA: begin
        if (h_axi_wvalid_i && (host_word_q < max_host_w_c)) begin
          if (!host_cs_q) begin
            fl_en_c    = 1'b1;
            fl_addr_c  = host_word_q[FL_W-1:0];
            fl_wdata_c = h_axi_wdata_i;
            fl_we_c    = h_axi_wstrb_i; // Host CAN preload/patch CS0# Flash!
          end else begin
            ps_en_c    = 1'b1;
            ps_addr_c  = host_word_q[PS_W-1:0];
            ps_wdata_c = h_axi_wdata_i;
            ps_we_c    = h_axi_wstrb_i;
          end
        end
      end

      default: ;
    endcase
  end

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      state_q         <= FP_IDLE;
      lat_cnt_q       <= 6'd0;
      xip_cs_q        <= 1'b0;
      xip_we_q        <= 1'b0;
      xip_word_q      <= 21'd0;
      xip_wdata_q     <= 64'd0;
      xip_wstrb_q     <= 8'd0;
      xip_oob_q       <= 1'b0;
      host_cs_q       <= 1'b0;
      host_word_q     <= 21'd0;
      host_len_q      <= 8'd0;
      host_beat_q     <= 8'd0;
      host_oob_q      <= 1'b0;
      host_err_seen_q <= 1'b0;
      host_rbuf_q     <= 64'd0;
      host_rlatched_q <= 1'b0;
    end else begin
      unique case (state_q)
        FP_IDLE: begin
          host_rlatched_q <= 1'b0;
          if (h_axi_awvalid_i) begin
            host_cs_q       <= h_axi_awcs_i;
            host_word_q     <= h_axi_awaddr_i[23:3];
            host_len_q      <= h_axi_awlen_i;
            host_beat_q     <= 8'd0;
            host_err_seen_q <= 1'b0;
            state_q         <= FP_HOST_WDATA;
          end else if (h_axi_arvalid_i) begin
            host_cs_q   <= h_axi_arcs_i;
            host_word_q <= h_axi_araddr_i[23:3];
            host_len_q  <= h_axi_arlen_i;
            host_beat_q <= 8'd0;
            host_oob_q  <= (h_axi_araddr_i[23:3] >= (h_axi_arcs_i ? 21'(PSRAM_WORDS) : 21'(FLASH_WORDS)));
            state_q     <= FP_HOST_RRESP;
          end else if (xip_req_c) begin
            xip_cs_q    <= xip_cs_sel_i;
            xip_we_q    <= xip_we_i;
            xip_word_q  <= xip_adr_i[23:3];
            xip_wdata_q <= xip_wdata_i;
            xip_wstrb_q <= xip_wstrb_i;
            xip_oob_q   <= (xip_adr_i[23:3] >= (xip_cs_sel_i ? 21'(PSRAM_WORDS) : 21'(FLASH_WORDS)));
            if (xip_eff_lat_c == 6'd0) begin
              state_q <= FP_XIP_ACK;
            end else begin
              lat_cnt_q <= xip_eff_lat_c;
              state_q   <= FP_XIP_LAT;
            end
          end
        end

        FP_XIP_LAT: begin
          if (xip_abort_i || !xip_cyc_i) begin
            state_q <= FP_IDLE;
          end else if (lat_cnt_q <= 6'd1) begin
            lat_cnt_q <= 6'd0;
            state_q   <= FP_XIP_ACK;
          end else begin
            lat_cnt_q <= lat_cnt_q - 6'd1;
          end
        end

        FP_XIP_ACK: begin
          state_q <= FP_IDLE;
        end

        FP_HOST_RRESP: begin
          if (!host_rlatched_q) begin
            host_rbuf_q     <= cur_ram_rdata_c;
            host_rlatched_q <= 1'b1;
          end
          if (h_axi_rready_i) begin
            if (host_rd_last_c) begin
              host_rlatched_q <= 1'b0;
              state_q         <= FP_IDLE;
            end else begin
              host_beat_q     <= host_beat_q + 8'd1;
              host_word_q     <= host_next_w;
              host_oob_q      <= (host_next_w >= max_host_w_c);
              host_rlatched_q <= 1'b0;
            end
          end
        end

        FP_HOST_WDATA: begin
          if (h_axi_wvalid_i) begin
            if (host_word_q >= max_host_w_c) begin
              host_err_seen_q <= 1'b1;
            end
            if (host_beat_q == host_len_q) begin
              state_q <= FP_HOST_WRESP;
            end else begin
              host_beat_q <= host_beat_q + 8'd1;
              host_word_q <= host_next_w;
            end
          end
        end

        FP_HOST_WRESP: begin
          if (h_axi_bready_i) begin
            state_q <= FP_IDLE;
          end
        end

        default: state_q <= FP_IDLE;
      endcase
    end
  end

  // --------------------------------------------------------------------------
  // 3. Lightweight SPI Flash MMIO Responder (`0x1004_0000`)
  // --------------------------------------------------------------------------
  logic        mmio_ack_q;
  logic [63:0] mmio_dat_q;
  logic [7:0]  spi_txrx_q;
  logic [15:0] spi_ctrl_q;

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      mmio_ack_q <= 1'b0;
      mmio_dat_q <= 64'd0;
      spi_txrx_q <= 8'hFF;
      spi_ctrl_q <= 16'h0201; // CS# high, div=2
    end else begin
      mmio_ack_q <= 1'b0;
      if (mmio_wb_cyc_i && mmio_wb_stb_i && !mmio_ack_q) begin
        mmio_ack_q <= 1'b1;
        if (mmio_wb_we_i) begin
          mmio_dat_q <= 64'd0;
          if (mmio_wb_adr_i[4:3] == 2'd0) spi_txrx_q <= mmio_wb_dat_i[7:0];
          if (mmio_wb_adr_i[4:3] == 2'd1) spi_ctrl_q <= mmio_wb_dat_i[15:0];
        end else begin
          unique case (mmio_wb_adr_i[4:3])
            2'd0:    mmio_dat_q <= {56'd0, spi_txrx_q};
            2'd1:    mmio_dat_q <= {48'd0, spi_ctrl_q};
            default: mmio_dat_q <= 64'h0000_0000_0000_0000; // busy=0
          endcase
        end
      end
    end
  end

  assign mmio_wb_stall_o   = 1'b0;
  assign mmio_wb_ack_o     = mmio_ack_q;
  assign mmio_wb_err_o     = 1'b0;
  assign mmio_wb_dat_o     = mmio_dat_q;
  assign spi_mmio_active_o = mmio_wb_cyc_i && mmio_wb_stb_i;

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_fp_bits_w = |{xip_adr_i[2:0], xip_word_q[20:17], h_axi_araddr_i[2:0], h_axi_awaddr_i[2:0],
                            mmio_wb_adr_i[7:5], mmio_wb_adr_i[2:0], mmio_wb_dat_i[63:16]};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : vcu_emu_flash_psram

`default_nettype wire
`endif // VCU_EMU_FLASH_PSRAM_SV_
