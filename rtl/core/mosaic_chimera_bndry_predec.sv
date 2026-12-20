// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 Chimera-Omni v3.1 -- 4-Cycle Streaming 64B Boundary Predecoder
// & 8 KiB Sideband Tag Array (`rtl/core/mosaic_chimera_bndry_predec.sv`)
// ============================================================================
// Streams 16B/cycle across 4 beats during L2 -> L1I cache-line refill with
// zero extra refill bubbles, computing 64-bit instruction-start boundary
// bitmasks (`bndry_bits[63:0]`) and storing them into a 2-bank 8 KiB sideband
// array (`LINES=1024`, 1024 x 64b = 8 KiB).
//
// Hard-SRAM / Behavioral Parity (`H0 == H1`):
//   - Default (`USE_HARD_SRAM=0` and `USE_ICS55_SRAM_MACROS` undefined): uses
//     a 2-bank 1-cycle synchronous-read behavioral 1RW SRAM fallback.
//   - Hard-SRAM (`USE_HARD_SRAM=1` or `` `ifdef USE_ICS55_SRAM_MACROS `` with
//     `LINES==1024`): instantiates `2x w4_sram_1rw_ics55 #(.DEPTH(512),
//     .DATA_W(64), .USE_HARD_SRAM(1'b1))` mapping directly onto official
//     `2x ics55_ecos_sram_512x64_m4` macros with 100% cycle-exact, bit-exact
//     parity (`H0 == H1`).
//
// 100% R01 == 0 Programmable Mode & Length/Prefix Descriptor Table (`LenLUT`):
//   - `mode_i == 2'd0` (FIXED32)    : 4B boundaries (`64'h1111_1111_1111_1111`)
//   - `mode_i == 2'd1` (FIXED16)    : 2B boundaries (`64'h5555_5555_5555_5555`)
//   - `mode_i == 2'd2` (VAR_LUT)    : software-loaded 256 x 6b descriptor table
//                                     `{is_prefix, has_aux_len, base_len[3:0]}`
//   - `mode_i == 2'd3` (FIXED32_BE) : 4B big-endian (`64'h1111_1111_1111_1111`)
//
// Coherence & Repair:
//   - `slot_switch_i` / `flush_all_i` clears all `LINES` valid bits in 1 cycle
//     and updates `bndry_slot_id_q`.
//   - `smc_inv_valid_i` clears `bndry_valid_q[smc_inv_line_idx_i]` in 1 cycle
//     and bypasses same-cycle read returns + poisons matching in-flight fills.
//   - `repair_valid_i` writes repaired `bndry_bits` from D0 in-place.
//
// Strictly R01-clean (zero external ISA identifiers or opcode constants),
// zero latches, zero `$div/$mod`, Verilator -Wall and slang 1800-2017 clean.
//
// Active negative-control mutants (NEVER set in shipping builds):
//   - MOSAIC_BNDRY_MUTANT_SMC_NOOP  : drops single-line SMC invalidation/bypass
//   - MOSAIC_BNDRY_MUTANT_SLOT_MIX  : fails to clear/qualify across slot switch
// ============================================================================

`ifndef MOSAIC_CHIMERA_BNDRY_PREDEC_SV_
`define MOSAIC_CHIMERA_BNDRY_PREDEC_SV_

`resetall
`default_nettype none

module mosaic_chimera_bndry_predec #(
    parameter int unsigned LINES         = 1024,
    parameter bit          USE_HARD_SRAM = 1'b0,
    parameter int unsigned SLOT_ID_W     = 3,
    parameter int unsigned LUT_IDX_W     = 8,
    localparam int unsigned LINE_IDX_W   = (LINES <= 1) ? 1 : $clog2(LINES),
    localparam int unsigned LUT_ENTRIES  = (1 << LUT_IDX_W)
) (
    input  logic                        clk_i,
    input  logic                        rst_n_i,

    // Programmable mode & LenLUT software load port (`{is_prefix, has_aux_len, base_len[3:0]}`)
    input  logic [1:0]                  mode_i,
    input  logic                        lut_we_i,
    input  logic [LUT_IDX_W-1:0]        lut_addr_i,
    input  logic [5:0]                  lut_wdata_i,
    output logic [LUT_ENTRIES-1:0][5:0] len_lut_o,

    // L2 -> L1I 4-beat streaming refill port (16B/cycle, beat 0..3 -> zero bubbles)
    input  logic                        refill_valid_i,
    input  logic [1:0]                  refill_beat_i,
    input  logic [LINE_IDX_W-1:0]       refill_line_idx_i,
    input  logic [127:0]                refill_data_i,
    input  logic [SLOT_ID_W-1:0]        refill_slot_id_i,

    // Coherence: slot switch, full flush, single-line SMC invalidation
    input  logic                        slot_switch_i,
    input  logic [SLOT_ID_W-1:0]        slot_switch_id_i,
    input  logic                        flush_all_i,
    input  logic                        smc_inv_valid_i,
    input  logic [LINE_IDX_W-1:0]       smc_inv_line_idx_i,

    // In-place repair writeback port from D0 slicer
    input  logic                        repair_valid_i,
    input  logic [LINE_IDX_W-1:0]       repair_line_idx_i,
    input  logic [63:0]                 repair_bndry_bits_i,
    output logic                        repair_ready_o,

    // Lookup read port (1-cycle synchronous read qualified by valid/slot/SMC)
    input  logic                        rd_en_i,
    input  logic [LINE_IDX_W-1:0]       rd_line_idx_i,
    input  logic [SLOT_ID_W-1:0]        rd_slot_id_i,
    output logic                        rd_ready_o,
    output logic                        rd_valid_o,
    output logic [63:0]                 rd_bndry_bits_o,

    // Active slot status
    output logic [SLOT_ID_W-1:0]        active_slot_id_o
);

`ifdef USE_ICS55_SRAM_MACROS
  localparam bit HARD_SRAM_EN = 1'b1;
`else
  localparam bit HARD_SRAM_EN = USE_HARD_SRAM;
`endif

  // Mode encodings
  localparam logic [1:0] MODE_FIXED32    = 2'd0;
  localparam logic [1:0] MODE_FIXED16    = 2'd1;
  localparam logic [1:0] MODE_VAR_LUT    = 2'd2;
  localparam logic [1:0] MODE_FIXED32_BE = 2'd3;

  // Byte-stream scanner FSM states (causal across 16B beats)
  localparam logic [1:0] SC_START  = 2'd0;
  localparam logic [1:0] SC_PREFIX = 2'd1;
  localparam logic [1:0] SC_AUX    = 2'd2;
  localparam logic [1:0] SC_SKIP   = 2'd3;

  // 2-bank geometry: 2 x (LINES/2) x 64b (2 x 512 x 64b at LINES=1024)
  localparam int unsigned BANK_DEPTH  = (LINES >= 2) ? (LINES >> 1) : 1;
  localparam int unsigned BANK_ADDR_W = (BANK_DEPTH <= 1) ? 1 : $clog2(BANK_DEPTH);
  localparam int unsigned BANK_BIT    = LINE_IDX_W - 1;

  // Guard metadata (FFs)
  logic [LINES-1:0]            bndry_valid_q;
  logic [SLOT_ID_W-1:0]        bndry_slot_id_q;
  logic [LUT_ENTRIES-1:0][5:0] len_lut_q;

  assign len_lut_o        = len_lut_q;
  assign active_slot_id_o = bndry_slot_id_q;

  // Streaming predecode pipeline state across beats 0..3
  logic [47:0]           bndry_accum_q;
  logic [1:0]            sc_st_q;
  logic [3:0]            sc_rem_q;
  logic [2:0]            sc_pfx_cnt_q;
  logic [3:0]            sc_pfx_extra_q;
  logic [4:0]            sc_base_tot_q;
  logic [LINE_IDX_W-1:0] refill_line_q;
  logic                  refill_active_q;
  logic                  refill_poison_q;

  // Saturate 6-bit length sum to [1, 15]
  function automatic logic [3:0] clamp15(input logic [5:0] v);
    if (v >= 6'd15) begin
      return 4'd15;
    end else if (v == 6'd0) begin
      return 4'd1;
    end else begin
      return v[3:0];
    end
  endfunction

  // Saturate 5-bit prefix-extra accumulator to 15
  function automatic logic [3:0] sat15_5(input logic [4:0] v);
    if (v >= 5'd15) begin
      return 4'd15;
    end else begin
      return v[3:0];
    end
  endfunction

  // Parallel LenLUT lookup for the 16 incoming refill bytes
  logic [15:0][5:0] beat_desc_c;
  always_comb begin : comb_beat_lut_rd
    for (int j = 0; j < 16; j = j + 1) begin
      logic [7:0] b_c;
      b_c            = refill_data_i[j*8 +: 8];
      beat_desc_c[j] = len_lut_q[b_c[LUT_IDX_W-1:0]];
    end
  end

  // Combinational 16-byte causal scan for current beat
  logic [15:0] beat_bndry_c;
  logic [1:0]  sc_st_next_c;
  logic [3:0]  sc_rem_next_c;
  logic [2:0]  sc_pfx_cnt_next_c;
  logic [3:0]  sc_pfx_extra_next_c;
  logic [4:0]  sc_base_tot_next_c;

  always_comb begin : comb_beat_scan
    logic [1:0] cur_st;
    logic [3:0] cur_rem;
    logic [2:0] cur_pcnt;
    logic [3:0] cur_pext;
    logic [4:0] cur_btot;

    // Beat 0 always starts fresh at byte 0 of the 64B cache line
    if (refill_beat_i == 2'd0) begin
      cur_st   = SC_START;
      cur_rem  = 4'd0;
      cur_pcnt = 3'd0;
      cur_pext = 4'd0;
      cur_btot = 5'd0;
    end else begin
      cur_st   = sc_st_q;
      cur_rem  = sc_rem_q;
      cur_pcnt = sc_pfx_cnt_q;
      cur_pext = sc_pfx_extra_q;
      cur_btot = sc_base_tot_q;
    end

    beat_bndry_c = 16'd0;

    case (mode_i)
      MODE_FIXED32,
      MODE_FIXED32_BE: begin
        beat_bndry_c = 16'h1111;
        cur_st       = SC_START;
        cur_rem      = 4'd0;
        cur_pcnt     = 3'd0;
        cur_pext     = 4'd0;
        cur_btot     = 5'd0;
      end

      MODE_FIXED16: begin
        beat_bndry_c = 16'h5555;
        cur_st       = SC_START;
        cur_rem      = 4'd0;
        cur_pcnt     = 3'd0;
        cur_pext     = 4'd0;
        cur_btot     = 5'd0;
      end

      MODE_VAR_LUT: begin // Programmable 256 x 6b LenLUT mode
        for (int j = 0; j < 16; j = j + 1) begin
          logic       d_pfx;
          logic       d_aux;
          logic [3:0] d_base_raw;
          logic [3:0] d_base;
          logic [3:0] d_base_aux;
          logic [3:0] tot_c;
          logic [3:0] cons_c;

          d_pfx      = beat_desc_c[j][5];
          d_aux      = beat_desc_c[j][4];
          d_base_raw = beat_desc_c[j][3:0];
          d_base     = (d_base_raw == 4'd0) ? 4'd1 : d_base_raw;
          d_base_aux = (d_base < 4'd2) ? 4'd2 : d_base;
          tot_c      = 4'd1;
          cons_c     = 4'd1;

          unique case (cur_st)
            SC_START: begin
              beat_bndry_c[j] = 1'b1;
              if (d_pfx) begin
                cur_st   = SC_PREFIX;
                cur_rem  = 4'd0;
                cur_pcnt = 3'd1;
                cur_pext = d_base_raw;
                cur_btot = 5'd0;
              end else if (d_aux) begin
                cur_st   = SC_AUX;
                cur_rem  = 4'd0;
                cur_pcnt = 3'd0;
                cur_pext = 4'd0;
                cur_btot = {1'b0, d_base_aux};
              end else begin
                tot_c    = d_base;
                cur_pcnt = 3'd0;
                cur_pext = 4'd0;
                cur_btot = 5'd0;
                if (tot_c <= 4'd1) begin
                  cur_st  = SC_START;
                  cur_rem = 4'd0;
                end else begin
                  cur_st  = SC_SKIP;
                  cur_rem = tot_c - 4'd1;
                end
              end
            end

            SC_PREFIX: begin
              beat_bndry_c[j] = 1'b0;
              if (d_pfx && (cur_pcnt < 3'd4)) begin
                cur_st   = SC_PREFIX;
                cur_pcnt = cur_pcnt + 3'd1;
                cur_pext = sat15_5({1'b0, cur_pext} + {1'b0, d_base_raw});
              end else if (!d_pfx && d_aux) begin
                cur_st   = SC_AUX;
                cur_rem  = 4'd0;
                cur_btot = {1'b0, clamp15({3'd0, cur_pcnt} + {2'd0, d_base_aux} + {2'd0, cur_pext})};
              end else begin
                tot_c    = clamp15({3'd0, cur_pcnt} + {2'd0, d_base} + {2'd0, cur_pext});
                cons_c   = {1'b0, cur_pcnt} + 4'd1;
                cur_pcnt = 3'd0;
                cur_pext = 4'd0;
                cur_btot = 5'd0;
                if (tot_c <= cons_c) begin
                  cur_st  = SC_START;
                  cur_rem = 4'd0;
                end else begin
                  cur_st  = SC_SKIP;
                  cur_rem = tot_c - cons_c;
                end
              end
            end

            SC_AUX: begin
              beat_bndry_c[j] = 1'b0;
              tot_c           = clamp15({1'b0, cur_btot} + {2'd0, d_base_raw});
              cons_c          = {1'b0, cur_pcnt} + 4'd2;
              cur_pcnt        = 3'd0;
              cur_pext        = 4'd0;
              cur_btot        = 5'd0;
              if (tot_c <= cons_c) begin
                cur_st  = SC_START;
                cur_rem = 4'd0;
              end else begin
                cur_st  = SC_SKIP;
                cur_rem = tot_c - cons_c;
              end
            end

            default: begin // SC_SKIP
              beat_bndry_c[j] = 1'b0;
              cur_pcnt        = 3'd0;
              cur_pext        = 4'd0;
              cur_btot        = 5'd0;
              if (cur_rem <= 4'd1) begin
                cur_st  = SC_START;
                cur_rem = 4'd0;
              end else begin
                cur_st  = SC_SKIP;
                cur_rem = cur_rem - 4'd1;
              end
            end
          endcase
        end
      end
    endcase

    sc_st_next_c        = cur_st;
    sc_rem_next_c       = cur_rem;
    sc_pfx_cnt_next_c   = cur_pcnt;
    sc_pfx_extra_next_c = cur_pext;
    sc_base_tot_next_c  = cur_btot;
  end

  // Assemble full 64-bit boundary mask on beat 3 (zero extra refill bubbles)
  logic [63:0] refill_bndry_word_c;
  assign refill_bndry_word_c = {beat_bndry_c, bndry_accum_q};

  // Coherence qualification for beat-3 commit & repair writeback
  logic smc_hit_refill_c;
  logic smc_hit_repair_c;
  logic refill_slot_match_c;
  logic refill_commit_c;
  logic repair_commit_c;

`ifdef MOSAIC_BNDRY_MUTANT_SMC_NOOP
  // NEGATIVE CONTROL: ignores SMC invalidation on refill/repair/valid/read
  assign smc_hit_refill_c = 1'b0;
  assign smc_hit_repair_c = 1'b0;
`else
  assign smc_hit_refill_c = smc_inv_valid_i && (smc_inv_line_idx_i == refill_line_idx_i);
  assign smc_hit_repair_c = smc_inv_valid_i && (smc_inv_line_idx_i == repair_line_idx_i);
`endif

`ifdef MOSAIC_BNDRY_MUTANT_SLOT_MIX
  // NEGATIVE CONTROL: ignores slot ID match across slot switches
  assign refill_slot_match_c = 1'b1;
`else
  assign refill_slot_match_c = (refill_slot_id_i == bndry_slot_id_q);
`endif

  assign refill_commit_c = refill_valid_i && (refill_beat_i == 2'd3) &&
                           !slot_switch_i && !flush_all_i &&
                           !refill_poison_q && !smc_hit_refill_c &&
                           refill_slot_match_c &&
                           refill_active_q && (refill_line_idx_i == refill_line_q);

  assign repair_ready_o  = !refill_commit_c;
  assign repair_commit_c = repair_valid_i && !refill_commit_c &&
                           !slot_switch_i && !flush_all_i &&
                           !smc_hit_repair_c;

  // Unified SRAM write command (refill beat-3 has priority over repair)
  logic                  wr_en_c;
  logic [LINE_IDX_W-1:0] wr_line_idx_c;
  logic [63:0]           wr_data_c;

  assign wr_en_c       = refill_commit_c || repair_commit_c;
  assign wr_line_idx_c = refill_commit_c ? refill_line_idx_i   : repair_line_idx_i;
  assign wr_data_c     = refill_commit_c ? refill_bndry_word_c : repair_bndry_bits_i;

  // 2-bank 1RW SRAM bank addressing & conflict-free bypass control
  logic                   wr_bank_c;
  logic                   rd_bank_c;
  logic [BANK_ADDR_W-1:0] wr_row_c;
  logic [BANK_ADDR_W-1:0] rd_row_c;
  logic                   same_line_wr_rd_c;
  logic                   bank_conflict_c;
  logic                   rd_accept_c;

  assign wr_bank_c         = wr_line_idx_c[BANK_BIT];
  assign rd_bank_c         = rd_line_idx_i[BANK_BIT];
  assign wr_row_c          = wr_line_idx_c[BANK_ADDR_W-1:0];
  assign rd_row_c          = rd_line_idx_i[BANK_ADDR_W-1:0];
  assign same_line_wr_rd_c = wr_en_c && rd_en_i && (wr_line_idx_c == rd_line_idx_i);
  assign bank_conflict_c   = wr_en_c && rd_en_i && (wr_bank_c == rd_bank_c) && !same_line_wr_rd_c;
  assign rd_ready_o        = !bank_conflict_c;
  assign rd_accept_c       = rd_en_i && !bank_conflict_c;

  logic [1:0]                   bank_ce_c;
  logic [1:0]                   bank_we_c;
  logic [1:0][BANK_ADDR_W-1:0]  bank_addr_c;
  logic [1:0][63:0]             bank_rdata_w;

  always_comb begin : comb_bank_ctrl
    for (int b = 0; b < 2; b = b + 1) begin
      bank_we_c[b]   = wr_en_c && (wr_bank_c == b[0]);
      bank_ce_c[b]   = bank_we_c[b] || (rd_accept_c && !same_line_wr_rd_c && (rd_bank_c == b[0]));
      bank_addr_c[b] = bank_we_c[b] ? wr_row_c : rd_row_c;
    end
  end

  // -------------------------------------------------------------------------
  // 2-Bank 1RW 64b Sideband SRAM Storage (`H0 == H1` Bit-Exact)
  // -------------------------------------------------------------------------
  for (genvar b = 0; b < 2; b = b + 1) begin : g_bank
    if (HARD_SRAM_EN && (LINES == 1024)) begin : g_hard_512x64
      w4_sram_1rw_ics55 #(
          .DEPTH         (512),
          .DATA_W        (64),
          .USE_HARD_SRAM (1'b1)
      ) u_bndry_sram (
          .clk_i   (clk_i),
          .ce_i    (bank_ce_c[b]),
          .we_i    (bank_we_c[b]),
          .wmask_i (8'hFF),
          .addr_i  (bank_addr_c[b][8:0]),
          .wdata_i (wr_data_c),
          .rdata_o (bank_rdata_w[b])
      );
    end else begin : g_behav_1rw
      (* ram_style = "block" *) logic [63:0] mem_q [0:BANK_DEPTH-1];
      logic [63:0] rdata_q;

      always_ff @(posedge clk_i) begin : ff_behav_sram
        if (bank_ce_c[b]) begin
          if (bank_we_c[b]) begin
            mem_q[bank_addr_c[b]] <= wr_data_c;
          end else begin
            rdata_q <= mem_q[bank_addr_c[b]];
          end
        end
      end

      assign bank_rdata_w[b] = rdata_q;
    end
  end

  // 1-cycle read pipeline registers
  logic                  rd_pending_q;
  logic [LINE_IDX_W-1:0] rd_line_idx_q;
  logic [SLOT_ID_W-1:0]  rd_slot_id_q;
  logic                  rd_bank_q;
  logic                  rd_bypass_q;
  logic [63:0]           rd_bypass_data_q;

  // Sequential control, valid bitvector, LenLUT, refill stream, and read pipe
  always_ff @(posedge clk_i) begin : ff_predec_ctrl
    if (!rst_n_i) begin
      bndry_valid_q    <= '0;
      bndry_slot_id_q  <= '0;
      len_lut_q        <= '0;
      bndry_accum_q    <= 48'd0;
      sc_st_q          <= SC_START;
      sc_rem_q         <= 4'd0;
      sc_pfx_cnt_q     <= 3'd0;
      sc_pfx_extra_q   <= 4'd0;
      sc_base_tot_q    <= 5'd0;
      refill_line_q    <= '0;
      refill_active_q  <= 1'b0;
      refill_poison_q  <= 1'b0;
      rd_pending_q     <= 1'b0;
      rd_line_idx_q    <= '0;
      rd_slot_id_q     <= '0;
      rd_bank_q        <= 1'b0;
      rd_bypass_q      <= 1'b0;
      rd_bypass_data_q <= 64'd0;
    end else begin
      // Programmable LenLUT write port
      if (lut_we_i) begin
        len_lut_q[lut_addr_i] <= lut_wdata_i;
      end

      // 1-cycle synchronous read pipeline capture
      rd_pending_q     <= rd_accept_c;
      rd_line_idx_q    <= rd_line_idx_i;
      rd_slot_id_q     <= rd_slot_id_i;
      rd_bank_q        <= rd_bank_c;
      rd_bypass_q      <= same_line_wr_rd_c;
      rd_bypass_data_q <= wr_data_c;

      // Global flush / slot switch vs normal streaming + SMC invalidation
      if (slot_switch_i || flush_all_i) begin
`ifdef MOSAIC_BNDRY_MUTANT_SLOT_MIX
        // NEGATIVE CONTROL: fails to clear valid bits on slot switch
        if (flush_all_i) begin
          bndry_valid_q <= '0;
        end
`else
        bndry_valid_q <= '0;
`endif
        if (slot_switch_i) begin
          bndry_slot_id_q <= slot_switch_id_i;
        end
        refill_active_q <= 1'b0;
        refill_poison_q <= 1'b0;
        sc_st_q         <= SC_START;
        sc_rem_q        <= 4'd0;
        sc_pfx_cnt_q    <= 3'd0;
        sc_pfx_extra_q  <= 4'd0;
        sc_base_tot_q   <= 5'd0;
      end else begin
        // Streaming refill beat progression (0 -> 1 -> 2 -> 3)
        if (refill_valid_i) begin
          case (refill_beat_i)
            2'd0: begin
              bndry_accum_q[15:0] <= beat_bndry_c;
              refill_line_q       <= refill_line_idx_i;
              refill_active_q     <= 1'b1;
              refill_poison_q     <= smc_hit_refill_c || !refill_slot_match_c;
              sc_st_q             <= sc_st_next_c;
              sc_rem_q            <= sc_rem_next_c;
              sc_pfx_cnt_q        <= sc_pfx_cnt_next_c;
              sc_pfx_extra_q      <= sc_pfx_extra_next_c;
              sc_base_tot_q       <= sc_base_tot_next_c;
            end
            2'd1: begin
              bndry_accum_q[31:16] <= beat_bndry_c;
              if (smc_hit_refill_c || !refill_slot_match_c) begin
                refill_poison_q <= 1'b1;
              end
              sc_st_q        <= sc_st_next_c;
              sc_rem_q       <= sc_rem_next_c;
              sc_pfx_cnt_q   <= sc_pfx_cnt_next_c;
              sc_pfx_extra_q <= sc_pfx_extra_next_c;
              sc_base_tot_q  <= sc_base_tot_next_c;
            end
            2'd2: begin
              bndry_accum_q[47:32] <= beat_bndry_c;
              if (smc_hit_refill_c || !refill_slot_match_c) begin
                refill_poison_q <= 1'b1;
              end
              sc_st_q        <= sc_st_next_c;
              sc_rem_q       <= sc_rem_next_c;
              sc_pfx_cnt_q   <= sc_pfx_cnt_next_c;
              sc_pfx_extra_q <= sc_pfx_extra_next_c;
              sc_base_tot_q  <= sc_base_tot_next_c;
            end
            default: begin // 2'd3
              refill_active_q <= 1'b0;
              refill_poison_q <= 1'b0;
              sc_st_q         <= SC_START;
              sc_rem_q        <= 4'd0;
              sc_pfx_cnt_q    <= 3'd0;
              sc_pfx_extra_q  <= 4'd0;
              sc_base_tot_q   <= 5'd0;
            end
          endcase
        end else if (smc_inv_valid_i && refill_active_q && (smc_inv_line_idx_i == refill_line_q)) begin
`ifndef MOSAIC_BNDRY_MUTANT_SMC_NOOP
          refill_poison_q <= 1'b1;
`endif
        end

        // Valid bit updates (commit / repair, with SMC invalidation taking strict priority)
        if (refill_commit_c) begin
          bndry_valid_q[refill_line_idx_i] <= 1'b1;
        end else if (repair_commit_c) begin
          bndry_valid_q[repair_line_idx_i] <= 1'b1;
        end

`ifndef MOSAIC_BNDRY_MUTANT_SMC_NOOP
        if (smc_inv_valid_i) begin
          bndry_valid_q[smc_inv_line_idx_i] <= 1'b0;
        end
`endif
      end
    end
  end

  // Suppress unused signal warnings under mutant builds
`ifdef MOSAIC_BNDRY_MUTANT_SMC_NOOP
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_smc_mut;
  assign unused_smc_mut = smc_inv_valid_i ^ (^smc_inv_line_idx_i);
  /* verilator lint_on UNUSEDSIGNAL */
`endif
`ifdef MOSAIC_BNDRY_MUTANT_SLOT_MIX
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_slot_mut;
  assign unused_slot_mut = (^refill_slot_id_i) ^ (^rd_slot_id_q);
  /* verilator lint_on UNUSEDSIGNAL */
`endif

  // Read response output: 1-cycle latency, qualified by valid, slot match, and live SMC bypass
  logic rd_slot_ok_c;
  logic rd_smc_kill_c;
  logic rd_valid_int_c;
  logic [63:0] rd_raw_data_c;

`ifdef MOSAIC_BNDRY_MUTANT_SLOT_MIX
  assign rd_slot_ok_c = 1'b1;
`else
  assign rd_slot_ok_c = (rd_slot_id_q == bndry_slot_id_q);
`endif

`ifdef MOSAIC_BNDRY_MUTANT_SMC_NOOP
  assign rd_smc_kill_c = 1'b0;
`else
  assign rd_smc_kill_c = smc_inv_valid_i && (smc_inv_line_idx_i == rd_line_idx_q);
`endif

  assign rd_valid_int_c = rd_pending_q &&
                          bndry_valid_q[rd_line_idx_q] &&
                          rd_slot_ok_c &&
                          !rd_smc_kill_c &&
                          !slot_switch_i &&
                          !flush_all_i;

  assign rd_raw_data_c   = rd_bypass_q ? rd_bypass_data_q : bank_rdata_w[rd_bank_q];
  assign rd_valid_o      = rd_valid_int_c;
  // Zero-mask invalid reads so uninitialized SRAM outputs never diverge between H0 and H1
  assign rd_bndry_bits_o = rd_valid_int_c ? rd_raw_data_c : 64'd0;

endmodule : mosaic_chimera_bndry_predec

`default_nettype wire
`endif // MOSAIC_CHIMERA_BNDRY_PREDEC_SV_
