// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_main_sram_axi.sv -- Configurable 64 KiB .. 1 MiB On-Chip 256-Bit-Wide
// Main SRAM with Native AXI4 Slave Interface (`SLV0`: `0x4000_0000+`) and
// Direct 1-Cycle 256-Bit Sector Fill Return (`s0_fill256_*`) for Tile-L0/L1D.
//
// Features:
//   * Parameter `MAIN_SRAM_KB` cleanly supports 64, 128, 256, 512, 1024 KiB.
//   * Organized as 4 parallel 64-bit byte-enabled synchronous BSRAM banks
//     (256-bit / 32-byte wide):
//       - Single-beat (`ARLEN=0`) and 4-beat (`ARLEN=3`) reads assert
//         `s0_fill256_valid_o` + `s0_fill256_data_o[255:0]` in 1 cycle!
//       - Byte-accurate 64-bit AXI4 writes (`AW/W/B`, `BRESP=OKAY`) complete
//         in 1 cycle with decoupled AW/W ordering support.
//   * Strict Out-of-Bounds Protection: any read or write beat at
//     `offset >= MAIN_SRAM_KB * 1024` returns clean `DECERR` (`2'b11`) with
//     ZERO silent wraparound and ZERO memory corruption.
//   * 64-bit Hardware PMU Counters: `pmu_rd_txns_o`, `pmu_wr_txns_o`,
//     `pmu_oob_errs_o`.
//   * Pin-compatible defaulted MBIST collar ports matching the ICS55 55nm
//     hard-SRAM ASIC override (`pnr/icsprout55_v5_asic/rtl_asic_overrides/`).
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, zero $div/$mod,
// Clean under Verilator `-Wall`, Yosys, and GowinSynthesis SV2017.
// ============================================================================

`ifndef TANG_MAIN_SRAM_AXI_SV_
`define TANG_MAIN_SRAM_AXI_SV_

`default_nettype none

module tang_main_sram_axi #(
    parameter int unsigned MAIN_SRAM_KB = 64 // Supported: 64, 128, 256, 512, 1024
) (
    input  logic         clk_i,
    input  logic         rst_i,
    input  logic         clear_ctrs_i = 1'b0,

    // Upstream AXI4 Slave (`SLV0`: `0x4000_0000 .. 0x4000_0000 + MAIN_SRAM_KB*1024 - 1`)
    input  logic         s_axi_arvalid_i,
    output logic         s_axi_arready_o,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [29:0]  s_axi_araddr_i,
    input  logic [7:0]   s_axi_arlen_i,
    input  logic [1:0]   s_axi_arid_i,
    input  logic         s_axi_aruser_dma_i = 1'b0,
    /* verilator lint_on UNUSEDSIGNAL */

    output logic         s_axi_rvalid_o,
    input  logic         s_axi_rready_i,
    output logic [63:0]  s_axi_rdata_o,
    output logic [1:0]   s_axi_rresp_o,
    output logic         s_axi_rlast_o,
    output logic [1:0]   s_axi_rid_o,

    // Direct 1-Cycle 256-Bit Wide Line Return Sideband (valid with s_axi_rvalid_o!)
    output logic         s0_fill256_valid_o,
    output logic [255:0] s0_fill256_data_o,

    input  logic         s_axi_awvalid_i,
    output logic         s_axi_awready_o,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [29:0]  s_axi_awaddr_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [1:0]   s_axi_awid_i,

    input  logic         s_axi_wvalid_i,
    output logic         s_axi_wready_o,
    input  logic [63:0]  s_axi_wdata_i,
    input  logic [7:0]   s_axi_wstrb_i,

    output logic         s_axi_bvalid_o,
    input  logic         s_axi_bready_i,
    output logic [1:0]   s_axi_bresp_o,
    output logic [1:0]   s_axi_bid_o,

    // 64-Bit Hardware PMU Counters
    output logic [63:0]  pmu_rd_txns_o,
    output logic [63:0]  pmu_wr_txns_o,
    output logic [63:0]  pmu_oob_errs_o,

    // Optional MBIST Collar (pin-compatible with ICS55 55nm hard-SRAM override)
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic         mbist_en_i        = 1'b0,
    input  logic         mbist_we_i        = 1'b0,
    input  logic [7:0]   mbist_macro_sel_i = 8'd0,
    input  logic [8:0]   mbist_addr_i      = 9'd0,
    input  logic [63:0]  mbist_din_i       = 64'd0,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [63:0]  mbist_dout_o
);

  localparam int unsigned SRAM_BYTES = MAIN_SRAM_KB * 1024;
  localparam int unsigned SRAM_WORDS = SRAM_BYTES / 8;
`ifdef GOWIN_FPGA_FIT
  localparam int unsigned WORD_W     = (SRAM_WORDS <= 1) ? 1 : $clog2(SRAM_WORDS);
`else
  localparam int unsigned NUM_LINES  = SRAM_BYTES / 32;
  localparam int unsigned LINE_W     = (NUM_LINES <= 1) ? 1 : $clog2(NUM_LINES);
`endif

  localparam logic [1:0] AXI_RESP_OKAY   = 2'b00;
  localparam logic [1:0] AXI_RESP_DECERR = 2'b11;

  // =========================================================================
  // 1. Read & Write State Registers
  // =========================================================================
  logic        rd_active_q;
`ifndef GOWIN_FPGA_FIT
  logic        rd_fresh_q;
  logic [255:0] rd_buf_q;
`endif
  logic        rd_oob_q;
  logic        rd_oob_cntd_q;
  logic [26:0] rd_word_q;
  logic [7:0]  rd_len_q;
  logic [7:0]  rd_beat_q;
  logic [1:0]  rd_id_q;

  logic        aw_hold_q;
  logic [26:0] aw_word_q;
  logic [1:0]  aw_id_q;
  logic        w_hold_q;
  logic [63:0] w_data_q;
  logic [7:0]  w_strb_q;
  logic        wr_prio_q;

  logic        bvalid_q;
  logic [1:0]  bresp_q;
  logic [1:0]  bid_q;

`ifdef GOWIN_FPGA_FIT
  localparam int unsigned SRAM_PMU_W = 32;
`else
  localparam int unsigned SRAM_PMU_W = 64;
`endif
  logic [SRAM_PMU_W-1:0] pmu_rd_txns_q;
  logic [SRAM_PMU_W-1:0] pmu_wr_txns_q;
  logic [SRAM_PMU_W-1:0] pmu_oob_errs_q;

  // =========================================================================
  // 2. Handshake & 1RW Bank Arbitration (Zero Combinational Ready Loops!)
  // =========================================================================
  wire [26:0] ar_word_c      = s_axi_araddr_i[29:3];
  wire        ar_oob_c       = (ar_word_c >= 27'(SRAM_WORDS));

  assign s_axi_arready_o     = !rd_active_q && !wr_prio_q;
  assign s_axi_awready_o     = !aw_hold_q && !bvalid_q;
  assign s_axi_wready_o      = !w_hold_q  && !bvalid_q;

  wire        ar_go_c        = s_axi_arvalid_i && s_axi_arready_o;
  wire        rd_is_last_c   = (rd_beat_q == rd_len_q);
  wire        rd_beat_hs_c   = rd_active_q && s_axi_rready_i;
  wire [26:0] rd_next_word_c = rd_word_q + 27'd1;
  wire        rd_next_oob_c  = (rd_next_word_c >= 27'(SRAM_WORDS));
`ifdef GOWIN_FPGA_FIT
  wire        rd_refetch_c   = rd_beat_hs_c && !rd_is_last_c && !rd_next_oob_c;
`else
  wire        rd_cross_c     = rd_beat_hs_c && !rd_is_last_c && (rd_word_q[1:0] == 2'b11);
  wire        rd_refetch_c   = rd_cross_c && !rd_next_oob_c;
`endif

  wire        aw_hs_c        = s_axi_awvalid_i && s_axi_awready_o;
  wire        w_hs_c         = s_axi_wvalid_i  && s_axi_wready_o;
  wire        wr_have_aw_c   = aw_hold_q || aw_hs_c;
  wire        wr_have_w_c    = w_hold_q  || w_hs_c;
  wire        wr_want_c      = wr_have_aw_c && wr_have_w_c && !bvalid_q;

  wire [26:0] eff_wr_word_c  = aw_hold_q ? aw_word_q : s_axi_awaddr_i[29:3];
  wire [1:0]  eff_awid_c     = aw_hold_q ? aw_id_q   : s_axi_awid_i;
  wire [63:0] eff_wdata_c    = w_hold_q  ? w_data_q  : s_axi_wdata_i;
  wire [7:0]  eff_wstrb_c    = w_hold_q  ? w_strb_q  : s_axi_wstrb_i;
  wire        eff_wr_oob_c   = (eff_wr_word_c >= 27'(SRAM_WORDS));

  wire        sram_rd_en_c   = (ar_go_c && !ar_oob_c) || rd_refetch_c;
`ifdef GOWIN_FPGA_FIT
  wire        wr_exec_c      = wr_want_c && !sram_rd_en_c && !rd_active_q;
`else
  wire        wr_exec_c      = wr_want_c && !sram_rd_en_c;
`endif
  wire        sram_wr_en_c   = wr_exec_c && !eff_wr_oob_c;

`ifdef GOWIN_FPGA_FIT
  // GW5AST-138B FPGA-Fit: 64-bit wide unified 1RW byte-enabled BSRAM (32 SP/SDPB,
  // zero 256-bit fill256 bus / zero rd_buf_q[255:0] -> cuts 384 long routing wires & 256 FFs!)
  wire [WORD_W-1:0] fit_rd_addr_c   = rd_refetch_c ? rd_next_word_c[WORD_W-1:0] : ar_word_c[WORD_W-1:0];
  wire [WORD_W-1:0] fit_sram_addr_c = sram_wr_en_c ? eff_wr_word_c[WORD_W-1:0]  : fit_rd_addr_c;
  logic [63:0]      rd_word64_q;

  genvar by;
  generate
    for (by = 0; by < 8; by = by + 1) begin : gen_byte_fit
      (* ram_style = "block", syn_ramstyle = "block_ram" *)
      logic [7:0] mem_q [0:SRAM_WORDS-1];

      always @(posedge clk_i) begin : ff_sram_byte
        if (sram_wr_en_c) begin
          if (eff_wstrb_c[by]) begin
            mem_q[fit_sram_addr_c] <= eff_wdata_c[by*8 +: 8];
          end
        end else if (sram_rd_en_c) begin
          rd_word64_q[by*8 +: 8] <= mem_q[fit_sram_addr_c];
        end
      end
    end
  endgenerate

  assign s_axi_rvalid_o     = rd_active_q;
  assign s_axi_rdata_o      = rd_oob_q ? 64'hBAD0_DEC0_BAD0_DEC0 : rd_word64_q;
  assign s_axi_rresp_o      = rd_oob_q ? AXI_RESP_DECERR : AXI_RESP_OKAY;
  assign s_axi_rlast_o      = rd_is_last_c;
  assign s_axi_rid_o        = rd_id_q;

  assign s0_fill256_valid_o = 1'b0;
  assign s0_fill256_data_o  = 256'd0;
`else
  wire [LINE_W-1:0] rd_line_addr_c = rd_refetch_c ? rd_next_word_c[LINE_W+1:2]
                                                  : ar_word_c[LINE_W+1:2];
  wire [LINE_W-1:0] wr_line_addr_c = eff_wr_word_c[LINE_W+1:2];
  wire [1:0]        wr_bank_sel_c  = eff_wr_word_c[1:0];

  // =========================================================================
  // 3. 4 Parallel 64-Bit Byte-Enabled Synchronous BSRAM Banks (256b Wide!)
  // =========================================================================
  logic [63:0] bank_rdata_q [0:3];

  genvar gb, by;
  generate
    for (gb = 0; gb < 4; gb = gb + 1) begin : gen_bank
      wire bank_we_c = sram_wr_en_c && (wr_bank_sel_c == 2'(gb));
      wire [LINE_W-1:0] bank_addr_c = bank_we_c ? wr_line_addr_c : rd_line_addr_c;
      for (by = 0; by < 8; by = by + 1) begin : gen_byte
        (* ram_style = "block", syn_ramstyle = "block_ram" *)
        logic [7:0] mem_q [0:NUM_LINES-1];

        always @(posedge clk_i) begin : ff_sram_bank
          if (bank_we_c) begin
            if (eff_wstrb_c[by]) begin
              mem_q[bank_addr_c] <= eff_wdata_c[by*8 +: 8];
            end
          end else if (sram_rd_en_c) begin
            bank_rdata_q[gb][by*8 +: 8] <= mem_q[bank_addr_c];
          end
        end
      end
    end
  endgenerate

  // =========================================================================
  // 4. AXI4 Read & Write Response Outputs
  // =========================================================================
  wire [255:0] rd_line256_c = rd_fresh_q
      ? {bank_rdata_q[3], bank_rdata_q[2], bank_rdata_q[1], bank_rdata_q[0]}
      : rd_buf_q;

  logic [63:0] rd_word_mux_c;
  always_comb begin : comb_rd_word
    unique case (rd_word_q[1:0])
      2'd0: rd_word_mux_c = rd_line256_c[63:0];
      2'd1: rd_word_mux_c = rd_line256_c[127:64];
      2'd2: rd_word_mux_c = rd_line256_c[191:128];
      2'd3: rd_word_mux_c = rd_line256_c[255:192];
    endcase
  end

  assign s_axi_rvalid_o     = rd_active_q;
  assign s_axi_rdata_o      = rd_oob_q ? 64'hBAD0_DEC0_BAD0_DEC0 : rd_word_mux_c;
  assign s_axi_rresp_o      = rd_oob_q ? AXI_RESP_DECERR : AXI_RESP_OKAY;
  assign s_axi_rlast_o      = rd_is_last_c;
  assign s_axi_rid_o        = rd_id_q;

  assign s0_fill256_valid_o = rd_active_q && !rd_oob_q;
  assign s0_fill256_data_o  = rd_line256_c;
`endif

  assign s_axi_bvalid_o     = bvalid_q;
  assign s_axi_bresp_o      = bresp_q;
  assign s_axi_bid_o        = bid_q;

  assign pmu_rd_txns_o      = 64'(pmu_rd_txns_q);
  assign pmu_wr_txns_o      = 64'(pmu_wr_txns_q);
  assign pmu_oob_errs_o     = 64'(pmu_oob_errs_q);
  assign mbist_dout_o       = 64'd0;

  // =========================================================================
  // 5. Sequential Control & 64-Bit PMU Counters
  // =========================================================================
  always_ff @(posedge clk_i) begin : ff_main_sram_ctrl
    if (rst_i) begin
      rd_active_q    <= 1'b0;
`ifndef GOWIN_FPGA_FIT
      rd_fresh_q     <= 1'b0;
      rd_buf_q       <= 256'd0;
`endif
      rd_oob_q       <= 1'b0;
      rd_oob_cntd_q  <= 1'b0;
      rd_word_q      <= 27'd0;
      rd_len_q       <= 8'd0;
      rd_beat_q      <= 8'd0;
      rd_id_q        <= 2'd0;

      aw_hold_q      <= 1'b0;
      aw_word_q      <= 27'd0;
      aw_id_q        <= 2'd0;
      w_hold_q       <= 1'b0;
      w_data_q       <= 64'd0;
      w_strb_q       <= 8'd0;
      wr_prio_q      <= 1'b0;

      bvalid_q       <= 1'b0;
      bresp_q        <= AXI_RESP_OKAY;
      bid_q          <= 2'd0;

      pmu_rd_txns_q  <= '0;
      pmu_wr_txns_q  <= '0;
      pmu_oob_errs_q <= '0;
    end else begin
      automatic logic [1:0] oob_inc_v = 2'd0;

      // Read Channel FSM
      if (!rd_active_q) begin
        if (ar_go_c) begin
          rd_active_q   <= 1'b1;
`ifndef GOWIN_FPGA_FIT
          rd_fresh_q    <= !ar_oob_c;
`endif
          rd_oob_q      <= ar_oob_c;
          rd_oob_cntd_q <= ar_oob_c;
          rd_word_q     <= ar_word_c;
          rd_len_q      <= s_axi_arlen_i;
          rd_beat_q     <= 8'd0;
          rd_id_q       <= s_axi_arid_i;
          if (ar_oob_c) oob_inc_v = oob_inc_v + 2'd1;
        end
      end else begin
`ifndef GOWIN_FPGA_FIT
        if (rd_fresh_q) begin
          rd_buf_q   <= rd_line256_c;
          rd_fresh_q <= 1'b0;
        end
`endif
        if (s_axi_rready_i) begin
          if (rd_is_last_c) begin
            rd_active_q   <= 1'b0;
`ifndef GOWIN_FPGA_FIT
            rd_fresh_q    <= 1'b0;
`endif
            rd_oob_q      <= 1'b0;
            rd_oob_cntd_q <= 1'b0;
          end else begin
            rd_word_q <= rd_next_word_c;
            rd_beat_q <= rd_beat_q + 8'd1;
            rd_oob_q  <= rd_next_oob_c;
            if (rd_next_oob_c && !rd_oob_cntd_q) begin
              rd_oob_cntd_q <= 1'b1;
              oob_inc_v = oob_inc_v + 2'd1;
            end
`ifndef GOWIN_FPGA_FIT
            if (rd_cross_c) begin
              rd_fresh_q <= !rd_next_oob_c;
            end
`endif
          end
        end
      end

      // Write Channel FSM (Decoupled AW/W Staging + 1-Cycle Fast Commit)
      if (bvalid_q) begin
        if (s_axi_bready_i) begin
          bvalid_q <= 1'b0;
        end
      end else if (wr_exec_c) begin
        aw_hold_q <= 1'b0;
        w_hold_q  <= 1'b0;
        wr_prio_q <= 1'b0;
        bvalid_q  <= 1'b1;
        bresp_q   <= eff_wr_oob_c ? AXI_RESP_DECERR : AXI_RESP_OKAY;
        bid_q     <= eff_awid_c;
        if (eff_wr_oob_c) oob_inc_v = oob_inc_v + 2'd1;
      end else begin
        if (aw_hs_c) begin
          aw_hold_q <= 1'b1;
          aw_word_q <= s_axi_awaddr_i[29:3];
          aw_id_q   <= s_axi_awid_i;
        end
        if (w_hs_c) begin
          w_hold_q <= 1'b1;
          w_data_q <= s_axi_wdata_i;
          w_strb_q <= s_axi_wstrb_i;
        end
        if (wr_want_c) begin
          wr_prio_q <= 1'b1;
        end
      end

      // 64-Bit PMU Counters
      if (clear_ctrs_i) begin
        pmu_rd_txns_q  <= '0;
        pmu_wr_txns_q  <= '0;
        pmu_oob_errs_q <= '0;
      end else begin
        if (ar_go_c)   pmu_rd_txns_q <= pmu_rd_txns_q + SRAM_PMU_W'(1);
        if (wr_exec_c) pmu_wr_txns_q <= pmu_wr_txns_q + SRAM_PMU_W'(1);
        if (oob_inc_v != 2'd0) pmu_oob_errs_q <= pmu_oob_errs_q + SRAM_PMU_W'(oob_inc_v);
      end
    end
  end

endmodule : tang_main_sram_axi

`default_nettype wire
`endif // TANG_MAIN_SRAM_AXI_SV_
