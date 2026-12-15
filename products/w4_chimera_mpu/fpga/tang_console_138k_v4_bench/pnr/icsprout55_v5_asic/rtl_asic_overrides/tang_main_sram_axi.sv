// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_main_sram_axi.sv (ICS55 55nm ASIC Hard-SRAM Override) -- Configurable
// 64 KiB .. 1 MiB On-Chip 256-Bit-Wide Main SRAM Mapped Directly to Foundry
// `ics55_ecos_sram_512x64_m4` Hard-SRAM Macros + Zero-Overhead MBIST Collar!
//
// Macro Geometry (`512 x 64b` = `4 KiB` per `ics55_ecos_sram_512x64_m4`):
//   * 4 parallel 64-bit banks (256-bit / 32-byte wide) x `MACRO_ROWS` rows:
//       - MAIN_SRAM_KB =   64 ->  4 rows x 4 banks =  16 ECOS macros (default!)
//       - MAIN_SRAM_KB =  128 ->  8 rows x 4 banks =  32 ECOS macros
//       - MAIN_SRAM_KB =  256 -> 16 rows x 4 banks =  64 ECOS macros
//       - MAIN_SRAM_KB =  512 -> 32 rows x 4 banks = 128 ECOS macros
//       - MAIN_SRAM_KB = 1024 -> 64 rows x 4 banks = 256 ECOS macros
//   * Active-low `CEB` gating activates ONLY the addressed row (all 4 banks
//     on reads for 1-cycle `s0_fill256_data_o`, single bank on writes); all
//     idle macros stay in `CEB=1` low-power standby.
//   * Optional MBIST Collar (`mbist_en_i`, `mbist_we_i`, `mbist_macro_sel_i`,
//     `mbist_addr_i[8:0]`, `mbist_din_i[63:0]`, `mbist_dout_o[63:0]`) provides
//     100% direct read/write observability of every `ics55_ecos_sram_512x64_m4`
//     macro (`macro_id = row * 4 + bank`).
//   * 100% cycle-exact & pin-exact with `rtl/mem/tang_main_sram_axi.sv`!
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, zero $div/$mod,
// Clean under Verilator `-Wall` and Yosys/OpenROAD ASIC synthesis.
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

    // ICS55 Hard-SRAM MBIST Collar (16 macros @ 64 KiB, up to 256 @ 1 MiB)
    input  logic         mbist_en_i        = 1'b0,
    input  logic         mbist_we_i        = 1'b0,
    input  logic [7:0]   mbist_macro_sel_i = 8'd0,
    input  logic [8:0]   mbist_addr_i      = 9'd0,
    input  logic [63:0]  mbist_din_i       = 64'd0,
    output logic [63:0]  mbist_dout_o
);

  localparam int unsigned SRAM_BYTES = MAIN_SRAM_KB * 1024;
  localparam int unsigned SRAM_WORDS = SRAM_BYTES / 8;
  localparam int unsigned NUM_LINES  = SRAM_BYTES / 32;
  localparam int unsigned LINE_W     = (NUM_LINES <= 1) ? 1 : $clog2(NUM_LINES);
  localparam int unsigned MACRO_ROWS = NUM_LINES / 512; // 4 rows @ 64 KiB -> 16 macros!
  localparam int unsigned ROW_W      = (MACRO_ROWS <= 1) ? 1 : $clog2(MACRO_ROWS);

  localparam logic [1:0] AXI_RESP_OKAY   = 2'b00;
  localparam logic [1:0] AXI_RESP_DECERR = 2'b11;

  // =========================================================================
  // 1. Read & Write State Registers
  // =========================================================================
  logic               rd_active_q;
  logic               rd_fresh_q;
  logic               rd_oob_q;
  logic               rd_oob_cntd_q;
  logic [26:0]        rd_word_q;
  logic [7:0]         rd_len_q;
  logic [7:0]         rd_beat_q;
  logic [1:0]         rd_id_q;
  logic [ROW_W-1:0]   rd_row_q;
  logic [255:0]       rd_buf_q;

  logic               aw_hold_q;
  logic [26:0]        aw_word_q;
  logic [1:0]         aw_id_q;
  logic               w_hold_q;
  logic [63:0]        w_data_q;
  logic [7:0]         w_strb_q;
  logic               wr_prio_q;

  logic               bvalid_q;
  logic [1:0]         bresp_q;
  logic [1:0]         bid_q;

  logic [63:0]        pmu_rd_txns_q;
  logic [63:0]        pmu_wr_txns_q;
  logic [63:0]        pmu_oob_errs_q;

  logic [7:0]         mbist_sel_q;

  // =========================================================================
  // 2. Handshake & 1RW Hard-SRAM Arbitration (Zero Combinational Ready Loops!)
  // =========================================================================
  wire [26:0] ar_word_c      = s_axi_araddr_i[29:3];
  wire        ar_oob_c       = (ar_word_c >= 27'(SRAM_WORDS));

  assign s_axi_arready_o     = !rd_active_q && !wr_prio_q && !mbist_en_i;
  assign s_axi_awready_o     = !aw_hold_q && !bvalid_q && !mbist_en_i;
  assign s_axi_wready_o      = !w_hold_q  && !bvalid_q && !mbist_en_i;

  wire        ar_go_c        = s_axi_arvalid_i && s_axi_arready_o;
  wire        rd_is_last_c   = (rd_beat_q == rd_len_q);
  wire        rd_beat_hs_c   = rd_active_q && s_axi_rready_i;
  wire [26:0] rd_next_word_c = rd_word_q + 27'd1;
  wire        rd_next_oob_c  = (rd_next_word_c >= 27'(SRAM_WORDS));
  wire        rd_cross_c     = rd_beat_hs_c && !rd_is_last_c && (rd_word_q[1:0] == 2'b11);
  wire        rd_refetch_c   = rd_cross_c && !rd_next_oob_c && !mbist_en_i;

  wire        aw_hs_c        = s_axi_awvalid_i && s_axi_awready_o;
  wire        w_hs_c         = s_axi_wvalid_i  && s_axi_wready_o;
  wire        wr_have_aw_c   = aw_hold_q || aw_hs_c;
  wire        wr_have_w_c    = w_hold_q  || w_hs_c;
  wire        wr_want_c      = wr_have_aw_c && wr_have_w_c && !bvalid_q && !mbist_en_i;

  wire [26:0] eff_wr_word_c  = aw_hold_q ? aw_word_q : s_axi_awaddr_i[29:3];
  wire [1:0]  eff_awid_c     = aw_hold_q ? aw_id_q   : s_axi_awid_i;
  wire [63:0] eff_wdata_c    = w_hold_q  ? w_data_q  : s_axi_wdata_i;
  wire [7:0]  eff_wstrb_c    = w_hold_q  ? w_strb_q  : s_axi_wstrb_i;
  wire        eff_wr_oob_c   = (eff_wr_word_c >= 27'(SRAM_WORDS));

  wire        sram_rd_en_c   = (ar_go_c && !ar_oob_c) || rd_refetch_c;
  wire        wr_exec_c      = wr_want_c && !sram_rd_en_c;
  wire        sram_wr_en_c   = wr_exec_c && !eff_wr_oob_c;

  wire [LINE_W-1:0] rd_line_addr_c = rd_refetch_c ? rd_next_word_c[LINE_W+1:2]
                                                  : ar_word_c[LINE_W+1:2];
  wire [LINE_W-1:0] wr_line_addr_c = eff_wr_word_c[LINE_W+1:2];
  wire [1:0]        wr_bank_sel_c  = eff_wr_word_c[1:0];

  wire [8:0]        rd_sub_addr_c  = rd_line_addr_c[8:0];
  wire [8:0]        wr_sub_addr_c  = wr_line_addr_c[8:0];
  wire [ROW_W-1:0]  rd_row_sel_c   = rd_line_addr_c[LINE_W-1:9];
  wire [ROW_W-1:0]  wr_row_sel_c   = wr_line_addr_c[LINE_W-1:9];

  // Expand 8-bit active-high byte strobes to 64-bit active-low ECOS WEB mask
  logic [63:0] wr_web64_c;
  always_comb begin : comb_web64
    for (int b = 0; b < 8; b = b + 1) begin
      wr_web64_c[b*8 +: 8] = eff_wstrb_c[b] ? 8'h00 : 8'hFF;
    end
  end

  // =========================================================================
  // 3. ICsprout55 ECOS Hard-SRAM Array (`MACRO_ROWS x 4 x ics55_ecos_sram_512x64_m4`)
  // =========================================================================
  logic [63:0] macro_q_w [0:MACRO_ROWS-1][0:3];

  genvar gr, gb;
  generate
    for (gr = 0; gr < MACRO_ROWS; gr = gr + 1) begin : g_row
      for (gb = 0; gb < 4; gb = gb + 1) begin : g_bank
        localparam int unsigned MACRO_ID = gr * 4 + gb;

        wire mbist_hit_c = mbist_en_i && (mbist_macro_sel_i == 8'(MACRO_ID));
        wire func_we_c   = sram_wr_en_c && (wr_row_sel_c == ROW_W'(gr)) && (wr_bank_sel_c == 2'(gb));
        wire func_re_c   = sram_rd_en_c && (rd_row_sel_c == ROW_W'(gr));
        wire func_act_c  = func_we_c || func_re_c;

        wire        ceb_c  = mbist_en_i ? ~mbist_hit_c : ~func_act_c;
        wire        gweb_c = mbist_en_i ? ~mbist_we_i  : ~func_we_c;
        wire [63:0] web_c  = mbist_en_i ? 64'd0        : wr_web64_c;
        wire [8:0]  adr_c  = mbist_en_i ? mbist_addr_i : (func_we_c ? wr_sub_addr_c : rd_sub_addr_c);
        wire [63:0] din_c  = mbist_en_i ? mbist_din_i  : eff_wdata_c;

        ics55_ecos_sram_512x64_m4 u_sram (
            .CLK  (clk_i),
            .CEB  (ceb_c),
            .GWEB (gweb_c),
            .WEB  (web_c),
            .A    (adr_c),
            .D    (din_c),
            .Q    (macro_q_w[gr][gb]),
            .MARE (1'b0),
            .MAR  (4'b1000)
        );
      end
    end
  endgenerate

  // Read-row output mux & MBIST output mux
  logic [255:0] rd_row_line256_c;
  always_comb begin : comb_rd_row_mux
    rd_row_line256_c = {
        macro_q_w[rd_row_q][3],
        macro_q_w[rd_row_q][2],
        macro_q_w[rd_row_q][1],
        macro_q_w[rd_row_q][0]
    };
  end

  logic [63:0] mbist_dout_c;
  always_comb begin : comb_mbist_dout
    mbist_dout_c = 64'd0;
    for (int unsigned r = 0; r < MACRO_ROWS; r = r + 1) begin
      for (int unsigned b = 0; b < 4; b = b + 1) begin
        if (mbist_sel_q == 8'(r * 4 + b)) begin
          mbist_dout_c = macro_q_w[r][b];
        end
      end
    end
  end
  assign mbist_dout_o = mbist_dout_c;

  // =========================================================================
  // 4. AXI4 Read & Write Response Outputs
  // =========================================================================
  wire [255:0] rd_line256_c = rd_fresh_q ? rd_row_line256_c : rd_buf_q;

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

  assign s_axi_bvalid_o     = bvalid_q;
  assign s_axi_bresp_o      = bresp_q;
  assign s_axi_bid_o        = bid_q;

  assign pmu_rd_txns_o      = pmu_rd_txns_q;
  assign pmu_wr_txns_o      = pmu_wr_txns_q;
  assign pmu_oob_errs_o     = pmu_oob_errs_q;

  // =========================================================================
  // 5. Sequential Control, MBIST Select & 64-Bit PMU Counters
  // =========================================================================
  always_ff @(posedge clk_i) begin : ff_main_sram_ctrl
    if (rst_i) begin
      rd_active_q    <= 1'b0;
      rd_fresh_q     <= 1'b0;
      rd_oob_q       <= 1'b0;
      rd_oob_cntd_q  <= 1'b0;
      rd_word_q      <= 27'd0;
      rd_len_q       <= 8'd0;
      rd_beat_q      <= 8'd0;
      rd_id_q        <= 2'd0;
      rd_row_q       <= {ROW_W{1'b0}};
      rd_buf_q       <= 256'd0;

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

      pmu_rd_txns_q  <= 64'd0;
      pmu_wr_txns_q  <= 64'd0;
      pmu_oob_errs_q <= 64'd0;

      mbist_sel_q    <= 8'd0;
    end else begin
      automatic logic [1:0] oob_inc_v = 2'd0;

      if (mbist_en_i) begin
        mbist_sel_q <= mbist_macro_sel_i;
      end

      // Read Channel FSM
      if (!rd_active_q) begin
        if (ar_go_c) begin
          rd_active_q   <= 1'b1;
          rd_fresh_q    <= !ar_oob_c;
          rd_oob_q      <= ar_oob_c;
          rd_oob_cntd_q <= ar_oob_c;
          rd_word_q     <= ar_word_c;
          rd_len_q      <= s_axi_arlen_i;
          rd_beat_q     <= 8'd0;
          rd_id_q       <= s_axi_arid_i;
          rd_row_q      <= rd_row_sel_c;
          if (ar_oob_c) oob_inc_v = oob_inc_v + 2'd1;
        end
      end else begin
        if (rd_fresh_q) begin
          rd_buf_q   <= rd_line256_c;
          rd_fresh_q <= 1'b0;
        end
        if (s_axi_rready_i) begin
          if (rd_is_last_c) begin
            rd_active_q   <= 1'b0;
            rd_fresh_q    <= 1'b0;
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
            if (rd_cross_c) begin
              rd_fresh_q <= !rd_next_oob_c;
              rd_row_q   <= rd_next_word_c[LINE_W+1:11];
            end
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
        pmu_rd_txns_q  <= 64'd0;
        pmu_wr_txns_q  <= 64'd0;
        pmu_oob_errs_q <= 64'd0;
      end else begin
        if (ar_go_c)   pmu_rd_txns_q <= pmu_rd_txns_q + 64'd1;
        if (wr_exec_c) pmu_wr_txns_q <= pmu_wr_txns_q + 64'd1;
        if (oob_inc_v != 2'd0) pmu_oob_errs_q <= pmu_oob_errs_q + {62'd0, oob_inc_v};
      end
    end
  end

endmodule : tang_main_sram_axi

`default_nettype wire
`endif // TANG_MAIN_SRAM_AXI_SV_
