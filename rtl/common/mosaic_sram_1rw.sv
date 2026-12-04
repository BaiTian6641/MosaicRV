// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_sram_1rw.sv -- Unified Reset-Free 1D `$mem_v2` Synchronous 1RW SRAM
// Wrapper with Optional Byte/Word Write-Enable, MBIST Collar, Hamming(72,64)
// SECDED ECC, Glitch-Free ICG Bank Gating, and Way-Into-Address Packing.
//
// Architectural Modes (`DATA_PACK_WAY_INTO_ADDR`):
//   - Mode 0 (ASIC Low-Power Way-Gated Macros):
//       Instantiates `NUM_WAYS` independent 1D `$mem_v2` arrays of `DEPTH`
//       entries each, with per-way `ce` gating and per-way glitch-free
//       `mosaic_icg` clock gating so only the single winning way toggles.
//   - Mode 1 (Full-Depth Packed Single Macro, e.g. 4096x72b):
//       Packs all `NUM_WAYS` ways into one unified 1D `$mem_v2` array of
//       `DEPTH * NUM_WAYS` entries addressed by `{way_sel_i, addr_i}` with
//       optional native 72-bit Hamming(72,64) SECDED per 64-bit word.
//
// Hard Invariants:
//   - 100% reset-free bulk storage arrays (no array reset, no initial block).
//   - Zero `$mod`/`$div`/`$dlatch` (power-of-two bit-shifts only).
//   - Strict 1-cycle synchronous read latency (`rvalid_o`).
//   - Verilator `-Wall` and `slang-tidy` clean.
// ============================================================================

`ifndef MOSAIC_SRAM_1RW_SV_
`define MOSAIC_SRAM_1RW_SV_

`default_nettype none

`ifndef MOSAIC_ICG_SV_
`include "mosaic_icg.sv"
`endif

module mosaic_sram_1rw #(
    parameter int unsigned DATA_W                  = 64,
    parameter int unsigned DEPTH                   = 256,
    parameter int unsigned NUM_WAYS                = 1,
    parameter bit          DATA_PACK_WAY_INTO_ADDR = 1'b0,
    parameter bit          BYTE_WE_EN              = 1'b1,
    parameter bit          ECC_EN                  = 1'b0,
    parameter bit          ICG_EN                  = 1'b1,
    localparam int unsigned ADDR_W                 = (DEPTH <= 1) ? 1 : $clog2(DEPTH),
    localparam int unsigned WAY_W                  = (NUM_WAYS <= 1) ? 1 : $clog2(NUM_WAYS),
    localparam bit          ECC_ACTIVE             = ECC_EN && (DATA_W >= 64) && ((DATA_W & 32'h3F) == 0),
    localparam int unsigned ECC_WORDS              = ECC_ACTIVE ? (DATA_W >> 6) : 1,
    localparam int unsigned STOR_W                 = ECC_ACTIVE ? (DATA_W + (ECC_WORDS << 3)) : DATA_W,
    localparam bit          BYTE_WE_ACTIVE         = BYTE_WE_EN && !ECC_ACTIVE && (DATA_W >= 8) && ((DATA_W & 32'h7) == 0),
    localparam int unsigned MASK_W                 = (DATA_W >= 8) ? (DATA_W >> 3) : 1,
    localparam int unsigned PACKED_DEPTH           = DEPTH * NUM_WAYS,
    localparam int unsigned PACKED_ADDR_W          = (PACKED_DEPTH <= 1) ? 1 : $clog2(PACKED_DEPTH)
) (
    input  logic                 clk_i,
    input  logic                 rst_i,
    input  logic                 test_en_i      = 1'b0,

    // Functional 1RW port
    input  logic                 ce_i,
    input  logic                 we_i,
    input  logic [WAY_W-1:0]     way_sel_i      = {WAY_W{1'b0}},
    input  logic [ADDR_W-1:0]    addr_i,
    input  logic [MASK_W-1:0]    wmask_i        = {MASK_W{1'b1}},
    input  logic [DATA_W-1:0]    wdata_i,
    output logic [DATA_W-1:0]    rdata_o,
    output logic                 rvalid_o,

    // Power-management pins (active-high)
    input  logic                 slp_i          = 1'b0,
    input  logic                 sd_i           = 1'b0,

    // MBIST collar hooks (raw STOR_W codeword access)
    input  logic                 mbist_en_i     = 1'b0,
    input  logic                 mbist_ce_i     = 1'b0,
    input  logic                 mbist_we_i     = 1'b0,
    input  logic [WAY_W-1:0]     mbist_way_i    = {WAY_W{1'b0}},
    input  logic [ADDR_W-1:0]    mbist_addr_i   = {ADDR_W{1'b0}},
    input  logic [STOR_W-1:0]    mbist_wdata_i  = {STOR_W{1'b0}},
    output logic [STOR_W-1:0]    mbist_rdata_o,

    // SECDED ECC runtime enable & status (zero when ECC_EN == 0)
    input  logic                 ecc_en_i       = 1'b1,
    output logic                 ecc_sbe_o,
    output logic                 ecc_dbe_o,
    output logic [7:0]           ecc_syndrome_o
);

  // -------------------------------------------------------------------------
  // Hamming(72,64) SECDED helper functions (pure combinational XOR trees)
  // Maps data bit i (0..63) to non-power-of-two codeword position (3..71).
  // -------------------------------------------------------------------------
  function automatic logic [6:0] ecc_bit_pos(input int unsigned i);
    begin
      if (i == 0) begin
        ecc_bit_pos = 7'd3;
      end else if (i <= 3) begin
        ecc_bit_pos = 7'(i + 4);
      end else if (i <= 10) begin
        ecc_bit_pos = 7'(i + 5);
      end else if (i <= 25) begin
        ecc_bit_pos = 7'(i + 6);
      end else if (i <= 56) begin
        ecc_bit_pos = 7'(i + 7);
      end else begin
        ecc_bit_pos = 7'(i + 8);
      end
    end
  endfunction

  function automatic logic [7:0] ecc_encode64(input logic [63:0] d);
    logic [7:0] p;
    logic [6:0] pos;
    begin
      p = 8'd0;
      for (int unsigned b = 0; b < 7; b = b + 1) begin
        for (int unsigned i = 0; i < 64; i = i + 1) begin
          pos = ecc_bit_pos(i);
          if (pos[b]) begin
            p[b] = p[b] ^ d[i];
          end
        end
      end
      p[7] = (^d) ^ (^p[6:0]);
      ecc_encode64 = p;
    end
  endfunction

  // -------------------------------------------------------------------------
  // MBIST / Functional / Power-Management Input Muxing
  // -------------------------------------------------------------------------
  logic                 eff_ce_c;
  logic                 eff_we_c;
  logic [WAY_W-1:0]     eff_way_c;
  logic [ADDR_W-1:0]    eff_addr_c;
  logic [MASK_W-1:0]    eff_wmask_c;
  logic [STOR_W-1:0]    func_wdata_enc_c;
  logic [STOR_W-1:0]    eff_wdata_c;

  assign eff_ce_c    = !(slp_i || sd_i) && (mbist_en_i ? mbist_ce_i : ce_i);
  assign eff_we_c    = mbist_en_i ? mbist_we_i   : we_i;
  assign eff_way_c   = mbist_en_i ? mbist_way_i  : way_sel_i;
  assign eff_addr_c  = mbist_en_i ? mbist_addr_i : addr_i;
  assign eff_wmask_c = mbist_en_i ? {MASK_W{1'b1}} : wmask_i;

  if (ECC_ACTIVE) begin : g_ecc_enc
    always_comb begin : comb_ecc_encode
      func_wdata_enc_c = {STOR_W{1'b0}};
      for (int unsigned w = 0; w < ECC_WORDS; w = w + 1) begin
        logic [63:0] dw;
        logic [7:0]  pw;
        dw = wdata_i[w*64 +: 64];
        pw = ecc_encode64(dw);
        func_wdata_enc_c[w*72 +: 72] = {pw, dw};
      end
    end
  end else begin : g_no_ecc_enc
    assign func_wdata_enc_c = wdata_i;
  end

  assign eff_wdata_c = mbist_en_i ? mbist_wdata_i : func_wdata_enc_c;

  // -------------------------------------------------------------------------
  // Resettable 1-Cycle Read Control Pipeline (array itself is 100% reset-free)
  // -------------------------------------------------------------------------
  logic             rd_valid_q;
  logic [WAY_W-1:0] rd_way_q;

  always_ff @(posedge clk_i) begin : ff_rd_ctrl
    if (rst_i) begin
      rd_valid_q <= 1'b0;
      rd_way_q   <= {WAY_W{1'b0}};
    end else begin
      rd_valid_q <= eff_ce_c && !eff_we_c && !mbist_en_i;
      if (eff_ce_c && !eff_we_c) begin
        rd_way_q <= eff_way_c;
      end
    end
  end

  // -------------------------------------------------------------------------
  // Storage Core: Mode 1 (Full-Depth Packed) vs Mode 0 (Way-Gated Macros)
  // -------------------------------------------------------------------------
  logic [STOR_W-1:0] raw_rdata_c;

  if (DATA_PACK_WAY_INTO_ADDR || (NUM_WAYS == 1)) begin : g_packed_sram
    logic [PACKED_ADDR_W-1:0] packed_addr_c;
    logic                     clk_mem_g;
    logic [STOR_W-1:0]        mem_q [0:PACKED_DEPTH-1];
    logic [STOR_W-1:0]        rdata_q;

    if (NUM_WAYS > 1) begin : g_cat_addr
      /* verilator lint_off UNUSEDSIGNAL */
      logic [WAY_W-1:0] unused_rd_way;
      assign unused_rd_way = rd_way_q;
      /* verilator lint_on UNUSEDSIGNAL */
      assign packed_addr_c = {eff_way_c, eff_addr_c};
    end else begin : g_flat_addr
      /* verilator lint_off UNUSEDSIGNAL */
      logic [WAY_W-1:0] unused_way_sel;
      assign unused_way_sel = eff_way_c ^ rd_way_q;
      /* verilator lint_on UNUSEDSIGNAL */
      assign packed_addr_c = eff_addr_c;
    end

    if (ICG_EN) begin : g_icg
`ifdef FORMAL
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_icg_pins;
      assign unused_icg_pins = test_en_i;
      /* verilator lint_on UNUSEDSIGNAL */
      assign clk_mem_g = clk_i;
`else
      mosaic_icg i_icg_mem (
          .clk_i     (clk_i),
          .en_i      (eff_ce_c),
          .test_en_i (test_en_i),
          .gclk_o    (clk_mem_g)
      );
`endif
    end else begin : g_no_icg
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_test_en;
      assign unused_test_en = test_en_i;
      /* verilator lint_on UNUSEDSIGNAL */
      assign clk_mem_g = clk_i;
    end

    // Reset-free 1D $mem_v2 synchronous 1RW SRAM
    if (BYTE_WE_ACTIVE) begin : g_mem_byte_we
      always_ff @(posedge clk_mem_g) begin : ff_sram_1rw
        if (eff_ce_c) begin
          if (eff_we_c) begin
            for (int unsigned b = 0; b < MASK_W; b = b + 1) begin
              if (eff_wmask_c[b]) begin
                mem_q[packed_addr_c][b*8 +: 8] <= eff_wdata_c[b*8 +: 8];
              end
            end
          end else begin
            rdata_q <= mem_q[packed_addr_c];
          end
        end
      end
    end else if (ECC_ACTIVE && BYTE_WE_EN && (ECC_WORDS > 1)) begin : g_mem_ecc_word_we
      always_ff @(posedge clk_mem_g) begin : ff_sram_1rw
        if (eff_ce_c) begin
          if (eff_we_c) begin
            for (int unsigned w = 0; w < ECC_WORDS; w = w + 1) begin
              if (|eff_wmask_c[w*8 +: 8]) begin
                mem_q[packed_addr_c][w*72 +: 72] <= eff_wdata_c[w*72 +: 72];
              end
            end
          end else begin
            rdata_q <= mem_q[packed_addr_c];
          end
        end
      end
    end else begin : g_mem_full_we
      always_ff @(posedge clk_mem_g) begin : ff_sram_1rw
        if (eff_ce_c) begin
          if (eff_we_c) begin
            mem_q[packed_addr_c] <= eff_wdata_c;
          end else begin
            rdata_q <= mem_q[packed_addr_c];
          end
        end
      end
    end

    assign raw_rdata_c = sd_i ? {STOR_W{1'b0}} : rdata_q;
  end else begin : g_way_gated_sram
    logic [STOR_W-1:0] way_rdata_c [0:NUM_WAYS-1];

    for (genvar w_idx = 0; w_idx < NUM_WAYS; w_idx = w_idx + 1) begin : g_way
      logic              way_ce_c;
      logic              clk_way_g;
      logic [STOR_W-1:0] way_mem_q [0:DEPTH-1];
      logic [STOR_W-1:0] way_rdata_local_q;

      assign way_ce_c = eff_ce_c && (eff_way_c == WAY_W'(w_idx));

      if (ICG_EN) begin : g_way_icg
`ifdef FORMAL
        /* verilator lint_off UNUSEDSIGNAL */
        logic unused_way_test_en;
        assign unused_way_test_en = test_en_i;
        /* verilator lint_on UNUSEDSIGNAL */
        assign clk_way_g = clk_i;
`else
        mosaic_icg i_icg_way (
            .clk_i     (clk_i),
            .en_i      (way_ce_c),
            .test_en_i (test_en_i),
            .gclk_o    (clk_way_g)
        );
`endif
      end else begin : g_no_way_icg
        /* verilator lint_off UNUSEDSIGNAL */
        logic unused_way_test_en;
        assign unused_way_test_en = test_en_i;
        /* verilator lint_on UNUSEDSIGNAL */
        assign clk_way_g = clk_i;
      end

      // Per-way reset-free 1D $mem_v2 synchronous 1RW SRAM
      if (BYTE_WE_ACTIVE) begin : g_way_byte_we
        always_ff @(posedge clk_way_g) begin : ff_way_sram
          if (way_ce_c) begin
            if (eff_we_c) begin
              for (int unsigned b = 0; b < MASK_W; b = b + 1) begin
                if (eff_wmask_c[b]) begin
                  way_mem_q[eff_addr_c][b*8 +: 8] <= eff_wdata_c[b*8 +: 8];
                end
              end
            end else begin
              way_rdata_local_q <= way_mem_q[eff_addr_c];
            end
          end
        end
      end else if (ECC_ACTIVE && BYTE_WE_EN && (ECC_WORDS > 1)) begin : g_way_ecc_word_we
        always_ff @(posedge clk_way_g) begin : ff_way_sram
          if (way_ce_c) begin
            if (eff_we_c) begin
              for (int unsigned ew = 0; ew < ECC_WORDS; ew = ew + 1) begin
                if (|eff_wmask_c[ew*8 +: 8]) begin
                  way_mem_q[eff_addr_c][ew*72 +: 72] <= eff_wdata_c[ew*72 +: 72];
                end
              end
            end else begin
              way_rdata_local_q <= way_mem_q[eff_addr_c];
            end
          end
        end
      end else begin : g_way_full_we
        always_ff @(posedge clk_way_g) begin : ff_way_sram
          if (way_ce_c) begin
            if (eff_we_c) begin
              way_mem_q[eff_addr_c] <= eff_wdata_c;
            end else begin
              way_rdata_local_q <= way_mem_q[eff_addr_c];
            end
          end
        end
      end

      assign way_rdata_c[w_idx] = way_rdata_local_q;
    end

    logic [STOR_W-1:0] way_mux_c;
    always_comb begin : comb_way_rdata_mux
      way_mux_c = {STOR_W{1'b0}};
      for (int unsigned w = 0; w < NUM_WAYS; w = w + 1) begin
        if (rd_way_q == WAY_W'(w)) begin
          way_mux_c = way_rdata_c[w];
        end
      end
    end

    assign raw_rdata_c = sd_i ? {STOR_W{1'b0}} : way_mux_c;
  end

  // -------------------------------------------------------------------------
  // Optional Hamming(72,64) SECDED Decode & Single-Bit Correction
  // -------------------------------------------------------------------------
  if (ECC_ACTIVE) begin : g_ecc_dec
    logic [DATA_W-1:0] corr_data_c;
    logic              any_sbe_c;
    logic              any_dbe_c;
    logic [7:0]        first_syn_c;

    always_comb begin : comb_ecc_decode
      corr_data_c = {DATA_W{1'b0}};
      any_sbe_c   = 1'b0;
      any_dbe_c   = 1'b0;
      first_syn_c = 8'd0;

      for (int unsigned w = 0; w < ECC_WORDS; w = w + 1) begin
        logic [63:0] raw_d;
        logic [7:0]  raw_p;
        logic [6:0]  syn;
        logic        ov_err;
        logic [6:0]  pos;
        logic        w_sbe;
        logic        w_dbe;

        raw_d = raw_rdata_c[w*72 +: 64];
        raw_p = raw_rdata_c[w*72 + 64 +: 8];
        syn   = 7'd0;

        for (int unsigned b = 0; b < 7; b = b + 1) begin
          syn[b] = raw_p[b];
          for (int unsigned i = 0; i < 64; i = i + 1) begin
            pos = ecc_bit_pos(i);
            if (pos[b]) begin
              syn[b] = syn[b] ^ raw_d[i];
            end
          end
        end
        ov_err = (^raw_d) ^ (^raw_p);

        for (int unsigned i = 0; i < 64; i = i + 1) begin
          corr_data_c[w*64 + i] = raw_d[i] ^ (ecc_en_i && ov_err && (syn == ecc_bit_pos(i)));
        end

        w_sbe = ov_err;
        w_dbe = !ov_err && (syn != 7'd0);
        if (w_sbe) any_sbe_c = 1'b1;
        if (w_dbe) any_dbe_c = 1'b1;
        if ((w_sbe || w_dbe) && (first_syn_c == 8'd0)) begin
          first_syn_c = {ov_err, syn};
        end
      end
    end

    assign rdata_o        = sd_i ? {DATA_W{1'b0}} : corr_data_c;
    assign ecc_sbe_o      = rd_valid_q && ecc_en_i && !sd_i && any_sbe_c;
    assign ecc_dbe_o      = rd_valid_q && ecc_en_i && !sd_i && any_dbe_c;
    assign ecc_syndrome_o = (rd_valid_q && !sd_i) ? first_syn_c : 8'd0;
  end else begin : g_no_ecc_dec
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_ecc_en;
    assign unused_ecc_en = ecc_en_i;
    /* verilator lint_on UNUSEDSIGNAL */
    assign rdata_o        = sd_i ? {DATA_W{1'b0}} : raw_rdata_c;
    assign ecc_sbe_o      = 1'b0;
    assign ecc_dbe_o      = 1'b0;
    assign ecc_syndrome_o = 8'd0;
  end

  if (!BYTE_WE_ACTIVE && !(ECC_ACTIVE && BYTE_WE_EN && (ECC_WORDS > 1))) begin : g_unused_wmask
    /* verilator lint_off UNUSEDSIGNAL */
    logic [MASK_W-1:0] unused_wmask;
    assign unused_wmask = eff_wmask_c;
    /* verilator lint_on UNUSEDSIGNAL */
  end

  assign rvalid_o      = rd_valid_q && !sd_i;
  assign mbist_rdata_o = raw_rdata_c;

endmodule : mosaic_sram_1rw

`default_nettype wire
`endif // MOSAIC_SRAM_1RW_SV_
