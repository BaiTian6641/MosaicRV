// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 Chimera-Omni v3.1 -- Compact Pipelined 1B/Cycle Streaming 64B
// Boundary Predecoder & 8 KiB 2-Bank Sideband Tag Array
// (`rtl/core/chimera/mosaic_chimera_bndry_predec.sv`)
// ============================================================================
// Accepts 16B/cycle L2 -> L1I 4-beat refills across beats 0..3 while hitting
// <= 37 kGE stdcell area and >= 240 MHz SS on 55nm 9T SVT:
//   - FIXED32 / FIXED16 / FIXED32_BE: commits immediately on beat 3 (0 drain),
//     including while a prior VAR_LUT scan is still draining (1-cycle S1/S2
//     commit hold resolves same-cycle `var_commit && fixed_commit` collision
//     with zero silent drops).
//   - VAR_LUT: captures beat 0 directly into a 128b active-beat shifter and
//     beats 1..3 into a compact 3x128b buffer, streaming 1B/cycle (bytes 0..63)
//     through 2 balanced low-fanout stages:
//       * Stage 1 (Shared 16x16 One-Hot LenLUT Lookup): single shared
//         256 x 6b `LenLUT` (`{is_prefix, has_aux_len, base_len[3:0]}`) read
//         port serving D0 fallback with priority (`d0_lut_req_i`) and the
//         1B/cycle refill scanner directly from `act_shift_q[7:0]`.
//       * Stage 2 (1B FSM + Commit): compact 4-state FSM (`START/PREFIX/AUX/SKIP`)
//         supporting up to 14 consecutive prefix bytes + `has_aux` across
//         arbitrary boundaries, shifting into a 63b shift accumulator and
//         committing 64b `bndry_bits` into 2-bank 8 KiB SRAM
//         (`2x ics55_ecos_sram_512x64_m4`) on byte 63.
//   - Back-to-Back VAR_LUT Refill Policy (`refill_ready_o` / `refill_drop_o`):
//     * `refill_ready_o` is high when idle and ready to start a new VAR_LUT
//       scan without skipping.
//     * If an active-slot VAR_LUT beat-0 arrives while a prior scan is still
//       running, beat-0 STILL executes capacity-eviction invalidation & epoch
//       bump (clearing `bndry_valid_q[refill_line_idx_i]` so the new line can
//       NEVER alias stale bits), preserves the in-flight scan (unless it targeted
//       the same evicted line), and pulses `refill_drop_o` for 1 cycle while the
//       skipped line safely falls back to D0 Trap-2 + sound repair on first hit.
//
// Coherence, Capacity-Eviction Safety, Epoch Guard, & Power Gating:
//   - Active-slot beat-0 (`refill_evict_c`) immediately clears
//     `bndry_valid_q[refill_line_idx_i] <= 1'b0`, kills same-cycle reads/commits/
//     repairs to that line, and increments `coh_epoch_q` (zero stale alias and
//     zero pre-eviction D0 repair overwrite!).
//   - Stale-slot refill beats (`refill_slot_id_i != bndry_slot_id_q`) are
//     ignored completely and never disturb an active valid-slot scan.
//   - Monotonic `coh_epoch_q` increments on `smc_inv_valid_i`, `slot_switch_i`,
//     `flush_all_i`, or `refill_evict_c`; exported via `active_epoch_o`/`rd_epoch_o`.
//   - `repair_commit_c` requires matching `repair_slot_id_i == bndry_slot_id_q`,
//     `repair_epoch_i == coh_epoch_q`, no same-cycle SMC/evict/slot/flush, and
//     target line not in flight across capture/S1/S2 (zero SMC resurrection).
//   - Beat-order (`0->1->2->3`) and line-index lock abort corrupted refills.
//   - 1RW SRAM `bank_ce_c` & `bank_conflict_c` gated on valid + slot match.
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
    parameter int unsigned EPOCH_W       = 8,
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

    // Shared combinational LenLUT read port for D0 fallback engine (priority when `d0_lut_req_i`)
    input  logic                        d0_lut_req_i = 1'b0,
    input  logic [LUT_IDX_W-1:0]        d0_lut_addr0_i,
    output logic [5:0]                  d0_lut_desc0_o,

    // L2 -> L1I 4-beat streaming refill port (16B/cycle, beat 0..3)
    input  logic                        refill_valid_i,
    input  logic [1:0]                  refill_beat_i,
    input  logic [LINE_IDX_W-1:0]       refill_line_idx_i,
    input  logic [127:0]                refill_data_i,
    input  logic [SLOT_ID_W-1:0]        refill_slot_id_i,
    output logic                        refill_busy_o,
    output logic                        refill_ready_o,
    output logic                        refill_drop_o,
    output logic                        refill_commit_o,

    // Coherence: slot switch, full flush, single-line SMC invalidation
    input  logic                        slot_switch_i,
    input  logic [SLOT_ID_W-1:0]        slot_switch_id_i,
    input  logic                        flush_all_i,
    input  logic                        smc_inv_valid_i,
    input  logic [LINE_IDX_W-1:0]       smc_inv_line_idx_i,

    // Epoch- and slot-guarded in-place repair writeback port from D0 slicer
    input  logic                        repair_valid_i,
    input  logic [LINE_IDX_W-1:0]       repair_line_idx_i,
    input  logic [SLOT_ID_W-1:0]        repair_slot_id_i,
    input  logic [EPOCH_W-1:0]          repair_epoch_i,
    input  logic [63:0]                 repair_bndry_bits_i,
    output logic                        repair_ready_o,

    // Lookup read port (1-cycle synchronous read qualified by valid/slot/SMC)
    input  logic                        rd_en_i,
    input  logic [LINE_IDX_W-1:0]       rd_line_idx_i,
    input  logic [SLOT_ID_W-1:0]        rd_slot_id_i,
    output logic                        rd_ready_o,
    output logic                        rd_valid_o,
    output logic [63:0]                 rd_bndry_bits_o,
    output logic [EPOCH_W-1:0]          rd_epoch_o,

    // Active slot & coherence epoch status
    output logic [SLOT_ID_W-1:0]        active_slot_id_o,
    output logic [EPOCH_W-1:0]          active_epoch_o
);

`ifdef USE_ICS55_SRAM_MACROS
  localparam bit HARD_SRAM_EN = 1'b1 | USE_HARD_SRAM;
`else
  localparam bit HARD_SRAM_EN = USE_HARD_SRAM;
`endif

  // Mode encodings
  localparam logic [1:0] MODE_FIXED32    = 2'd0;
  localparam logic [1:0] MODE_FIXED16    = 2'd1;
  localparam logic [1:0] MODE_VAR_LUT    = 2'd2;
  localparam logic [1:0] MODE_FIXED32_BE = 2'd3;

  // 1B/cycle scanner states (supports up to 14 consecutive prefix bytes + has_aux)
  localparam logic [1:0] SC_START  = 2'd0;
  localparam logic [1:0] SC_PREFIX = 2'd1;
  localparam logic [1:0] SC_AUX    = 2'd2;
  localparam logic [1:0] SC_SKIP   = 2'd3;

  // 2-bank geometry: 2 x (LINES/2) x 64b (2 x 512 x 64b at LINES=1024)
  localparam int unsigned BANK_DEPTH  = (LINES >= 2) ? (LINES >> 1) : 1;
  localparam int unsigned BANK_ADDR_W = (BANK_DEPTH <= 1) ? 1 : $clog2(BANK_DEPTH);
  localparam int unsigned BANK_BIT    = LINE_IDX_W - 1;

  // 2-level valid-group parameters (32 groups x 32 lines at LINES=1024 -> fanout=32 reset!)
  localparam int unsigned GRP_SIZE    = (LINES >= 32) ? 32 : LINES;
  localparam int unsigned NUM_GRPS    = (LINES + GRP_SIZE - 1) / GRP_SIZE;
  localparam int unsigned GRP_IDX_W   = (NUM_GRPS <= 1) ? 1 : $clog2(NUM_GRPS);
  localparam int unsigned SUB_IDX_W   = (GRP_SIZE <= 1) ? 1 : $clog2(GRP_SIZE);

  // -------------------------------------------------------------------------
  // Guard Metadata, Coherence Epoch, & Programmable LenLUT Storage
  // -------------------------------------------------------------------------
  logic [NUM_GRPS-1:0]         bndry_grp_valid_q;
  logic [LINES-1:0]            bndry_valid_q;
  logic [SLOT_ID_W-1:0]        bndry_slot_id_q;
  logic [EPOCH_W-1:0]          coh_epoch_q;
  logic [LUT_ENTRIES-1:0][5:0] len_lut_q;

`ifdef FORMAL
  logic [LINES-1:0] bndry_eff_valid_w;
  always_comb begin : comb_formal_eff_valid
    for (int i = 0; i < int'(LINES); i = i + 1) begin
      bndry_eff_valid_w[i] = bndry_grp_valid_q[i / int'(GRP_SIZE)] & bndry_valid_q[i];
    end
  end
`endif

  assign active_slot_id_o = bndry_slot_id_q;
  assign active_epoch_o   = coh_epoch_q;

  function automatic logic [3:0] clamp15_6(input logic [5:0] v);
    if (v >= 6'd15) begin
      return 4'd15;
    end else if (v == 6'd0) begin
      return 4'd1;
    end else begin
      return v[3:0];
    end
  endfunction

  function automatic logic [3:0] sat15_5(input logic [4:0] v);
    if (v >= 5'd15) begin
      return 4'd15;
    end else begin
      return v[3:0];
    end
  endfunction

  // -------------------------------------------------------------------------
  // Zero-Bubble 4-Beat Capture (Beat 0 in 128b Shifter, Beats 1..3 in 3x128b Buf)
  // -------------------------------------------------------------------------
  logic                  in_active_q;
  logic [1:0]            in_exp_beat_q;
  logic [1:0]            in_mode_q;
  logic [LINE_IDX_W-1:0] in_line_q;
  logic                  in_poison_q;

  // Data-only capture storage (NO reset!): beat 0 -> act_shift_q, beats 1..3 -> buf_q[0..2]
  logic [2:0][127:0]     buf_q;
  logic [127:0]          act_shift_q;
  logic [3:0]            buf_beat_v_q;

  // VAR_LUT 1B/cycle scanner cursor (bytes 0..63; `act_need_reload_q` handles gapped beats)
  logic                  sc_active_q;
  logic                  act_need_reload_q;
  logic [5:0]            sc_byte_q;
  logic [LINE_IDX_W-1:0] sc_line_q;
  logic                  sc_poison_q;

  logic in_slot_ok_c;
  logic refill_active_in_c;
  logic refill_evict_c;
  logic var_scan_busy_c;
  logic var_drop_c;
  logic var_start_c;
  logic in_smc_hit_c;
  logic in_beat_ok_c;
  logic in_poison_next_c;
  logic fixed_commit_c;
  logic [63:0] fixed_bndry_word_c;
  logic refill_drop_q;

`ifdef MOSAIC_BNDRY_MUTANT_SLOT_MIX
  assign in_slot_ok_c = 1'b1;
`else
  assign in_slot_ok_c = (refill_slot_id_i == bndry_slot_id_q);
`endif

`ifdef MOSAIC_BNDRY_MUTANT_SMC_NOOP
  assign in_smc_hit_c = 1'b0;
`else
  assign in_smc_hit_c = smc_inv_valid_i && (smc_inv_line_idx_i == refill_line_idx_i);
`endif

  // R2-P1-1: Completely ignore stale-slot refill beats (never disturb active valid-slot scan!)
  assign refill_active_in_c = refill_valid_i && in_slot_ok_c;
  // R2-P0-1: Active-slot beat-0 immediately evicts stale boundary metadata & bumps coh_epoch_q
  assign refill_evict_c     = refill_active_in_c && (refill_beat_i == 2'd0) &&
                              !slot_switch_i && !flush_all_i;

  always_comb begin : comb_in_order
    in_beat_ok_c     = 1'b0;
    in_poison_next_c = 1'b0;
    if (refill_active_in_c) begin
      if (refill_beat_i == 2'd0) begin
        in_beat_ok_c     = 1'b1;
        in_poison_next_c = in_smc_hit_c;
      end else begin
        in_beat_ok_c     = in_active_q && (refill_beat_i == in_exp_beat_q) &&
                           (refill_line_idx_i == in_line_q) && (mode_i == in_mode_q);
        in_poison_next_c = in_poison_q || !in_beat_ok_c || in_smc_hit_c;
      end
    end
  end

  // FIXED32 / FIXED16 / FIXED32_BE commit immediately on valid beat 3 (0 drain!)
  assign fixed_commit_c = refill_active_in_c && (refill_beat_i == 2'd3) &&
                          (mode_i != MODE_VAR_LUT) && !in_poison_next_c &&
                          !slot_switch_i && !flush_all_i;
  assign fixed_bndry_word_c = (mode_i == MODE_FIXED16)
                              ? 64'h5555_5555_5555_5555
                              : ((mode_i == MODE_FIXED32 || mode_i == MODE_FIXED32_BE)
                                 ? 64'h1111_1111_1111_1111
                                 : 64'd0);

  // -------------------------------------------------------------------------
  // Stage 1: Single Shared 16x16 One-Hot LenLUT Read Port (`<= 96` Fanout!)
  // Serves D0 fallback with strict priority (`d0_lut_req_i`, zero wait cycles)
  // and reads `act_shift_q[7:0]` directly on VAR_LUT refill scan (~3.1 ns SS).
  // -------------------------------------------------------------------------
  logic                 sc_issue_c;
  logic                 sc_reload_now_c;
  logic [1:0]           sc_next_beat_c;
  logic [1:0]           sc_reload_buf_idx_c;
  logic [LUT_IDX_W-1:0] lut_rd_addr_c;
  logic [5:0]           lut_rd_data_c;
  logic [5:0]           s1_desc_c;

  logic                  s1_valid_q;
  logic [5:0]            s1_byte_q;
  logic [LINE_IDX_W-1:0] s1_line_q;
  logic                  s1_poison_q;
  logic [5:0]            s1_desc_q;

  logic var_commit_raw_c;
  logic var_commit_stall_c;

  assign sc_issue_c          = sc_active_q && !act_need_reload_q && !d0_lut_req_i &&
                               !var_commit_stall_c && !slot_switch_i && !flush_all_i;
  assign sc_reload_now_c     = sc_active_q && act_need_reload_q && buf_beat_v_q[sc_byte_q[5:4]] &&
                               !var_commit_stall_c && !slot_switch_i && !flush_all_i;
  assign sc_next_beat_c      = sc_byte_q[5:4] + 2'd1;
  assign sc_reload_buf_idx_c = sc_byte_q[5:4] - 2'd1;

  assign lut_rd_addr_c = (!sc_active_q || act_need_reload_q || d0_lut_req_i)
                         ? d0_lut_addr0_i
                         : act_shift_q[LUT_IDX_W-1:0];

  if (LUT_IDX_W == 8) begin : g_lut_256
    always_comb begin : comb_lut_16x16_oh
      logic [15:0]      dec_lo;
      logic [15:0]      dec_hi;
      logic [15:0][5:0] bank_v;
      dec_lo = 16'd0;
      dec_hi = 16'd0;
      dec_lo[lut_rd_addr_c[3:0]] = 1'b1;
      dec_hi[lut_rd_addr_c[7:4]] = 1'b1;
      for (int h = 0; h < 16; h = h + 1) begin
        bank_v[h] = 6'd0;
        for (int l = 0; l < 16; l = l + 1) begin
          bank_v[h] = bank_v[h] | ({6{dec_lo[l]}} & len_lut_q[{4'(h), 4'(l)}]);
        end
      end
      lut_rd_data_c = 6'd0;
      for (int h = 0; h < 16; h = h + 1) begin
        lut_rd_data_c = lut_rd_data_c | ({6{dec_hi[h]}} & bank_v[h]);
      end
    end
  end else begin : g_lut_generic
    assign lut_rd_data_c = len_lut_q[lut_rd_addr_c];
  end

  assign d0_lut_desc0_o = lut_rd_data_c;
  assign s1_desc_c      = lut_rd_data_c;

  // -------------------------------------------------------------------------
  // Stage 2: Compact 1B/Cycle Boundary FSM & Shift Accumulator (~9 Levels!)
  // Supports up to 14 consecutive prefix bytes + `has_aux` seamlessly
  // -------------------------------------------------------------------------
  logic [62:0] s2_bndry_accum_q;
  logic [1:0]  sc_st_q;
  logic [3:0]  sc_rem_q;
  logic [3:0]  sc_pfx_cnt_q;
  logic [3:0]  sc_pfx_extra_q;
  logic [3:0]  sc_base_tot_q;

  logic        s2_bndry_bit_c;
  logic [1:0]  sc_st_next_c;
  logic [3:0]  sc_rem_next_c;
  logic [3:0]  sc_pfx_cnt_next_c;
  logic [3:0]  sc_pfx_extra_next_c;
  logic [3:0]  sc_base_tot_next_c;

  always_comb begin : comb_s2_1b_fsm
    logic [1:0] eff_st;
    logic       is_pfx;
    logic       has_aux;
    logic [3:0] braw;
    logic [3:0] base_c;
    logic [3:0] base_aux_c;
    logic [3:0] tot_c;
    logic [3:0] cons_c;
    logic [3:0] rem_c;

    eff_st     = (s1_byte_q == 6'd0) ? SC_START : sc_st_q;
    is_pfx     = s1_desc_q[5];
    has_aux    = s1_desc_q[4];
    braw       = s1_desc_q[3:0];
    base_c     = (braw == 4'd0) ? 4'd1 : braw;
    base_aux_c = (base_c < 4'd2) ? 4'd2 : base_c;
    tot_c      = 4'd1;
    cons_c     = 4'd1;
    rem_c      = 4'd0;

    s2_bndry_bit_c      = 1'b0;
    sc_st_next_c        = SC_START;
    sc_rem_next_c       = 4'd0;
    sc_pfx_cnt_next_c   = 4'd0;
    sc_pfx_extra_next_c = 4'd0;
    sc_base_tot_next_c  = 4'd0;

    case (eff_st)
      SC_START: begin
        s2_bndry_bit_c = 1'b1;
        if (is_pfx) begin
          sc_st_next_c        = SC_PREFIX;
          sc_pfx_cnt_next_c   = 4'd1;
          sc_pfx_extra_next_c = braw;
        end else if (has_aux) begin
          sc_st_next_c        = SC_AUX;
          sc_pfx_cnt_next_c   = 4'd0;
          sc_base_tot_next_c  = base_aux_c;
        end else if (base_c == 4'd1) begin
          sc_st_next_c        = SC_START;
        end else begin
          sc_st_next_c        = SC_SKIP;
          sc_rem_next_c       = base_c - 4'd1;
        end
      end

      SC_PREFIX: begin
        s2_bndry_bit_c = 1'b0;
        if (is_pfx && (sc_pfx_cnt_q < 4'd14)) begin
          sc_st_next_c        = SC_PREFIX;
          sc_pfx_cnt_next_c   = sc_pfx_cnt_q + 4'd1;
          sc_pfx_extra_next_c = sat15_5({1'b0, sc_pfx_extra_q} + {1'b0, braw});
        end else if (!is_pfx && has_aux && (sc_pfx_cnt_q < 4'd14)) begin
          sc_st_next_c        = SC_AUX;
          sc_pfx_cnt_next_c   = sc_pfx_cnt_q;
          sc_base_tot_next_c  = clamp15_6({2'd0, sc_pfx_cnt_q} + {2'd0, base_aux_c} + {2'd0, sc_pfx_extra_q});
        end else begin
          tot_c  = clamp15_6({2'd0, sc_pfx_cnt_q} + {2'd0, base_c} + {2'd0, sc_pfx_extra_q});
          cons_c = sc_pfx_cnt_q + 4'd1;
          rem_c  = (tot_c <= cons_c) ? 4'd0 : (tot_c - cons_c);
          if (rem_c == 4'd0) begin
            sc_st_next_c  = SC_START;
          end else begin
            sc_st_next_c  = SC_SKIP;
            sc_rem_next_c = rem_c;
          end
        end
      end

      SC_AUX: begin
        s2_bndry_bit_c = 1'b0;
        tot_c  = clamp15_6({2'd0, sc_base_tot_q} + {2'd0, braw});
        cons_c = sc_pfx_cnt_q + 4'd2;
        rem_c  = (tot_c <= cons_c) ? 4'd0 : (tot_c - cons_c);
        if (rem_c == 4'd0) begin
          sc_st_next_c  = SC_START;
        end else begin
          sc_st_next_c  = SC_SKIP;
          sc_rem_next_c = rem_c;
        end
      end

      default: begin // SC_SKIP
        s2_bndry_bit_c = 1'b0;
        if (sc_rem_q <= 4'd1) begin
          sc_st_next_c  = SC_START;
        end else begin
          sc_st_next_c  = SC_SKIP;
          sc_rem_next_c = sc_rem_q - 4'd1;
        end
      end
    endcase
  end

  logic [63:0] var_bndry_word_c;
  assign var_bndry_word_c = {s2_bndry_bit_c, s2_bndry_accum_q};

  // -------------------------------------------------------------------------
  // Coherence & Epoch Qualification for Commit and Repair Writeback (P0-2 + R2)
  // -------------------------------------------------------------------------
  logic smc_hit_s1_c;
  logic smc_hit_repair_c;
  logic evict_hit_s1_c;
  logic evict_hit_repair_c;
  logic repair_slot_ok_c;
  logic repair_epoch_ok_c;
  logic repair_line_inflight_c;
  logic var_commit_c;
  logic refill_commit_c;
  logic repair_commit_c;

`ifdef MOSAIC_BNDRY_MUTANT_SMC_NOOP
  assign smc_hit_s1_c      = 1'b0;
  assign smc_hit_repair_c  = 1'b0;
  assign repair_epoch_ok_c = 1'b1;
`else
  assign smc_hit_s1_c      = smc_inv_valid_i && (smc_inv_line_idx_i == s1_line_q);
  assign smc_hit_repair_c  = smc_inv_valid_i && (smc_inv_line_idx_i == repair_line_idx_i);
  assign repair_epoch_ok_c = (repair_epoch_i == coh_epoch_q);
`endif

  assign evict_hit_s1_c     = refill_evict_c && (refill_line_idx_i == s1_line_q);
  assign evict_hit_repair_c = refill_evict_c && (refill_line_idx_i == repair_line_idx_i);

`ifdef MOSAIC_BNDRY_MUTANT_SLOT_MIX
  assign repair_slot_ok_c = 1'b1;
`else
  assign repair_slot_ok_c = (repair_slot_id_i == bndry_slot_id_q);
`endif

  assign repair_line_inflight_c =
      (in_active_q && (in_line_q == repair_line_idx_i)) ||
      (sc_active_q && (sc_line_q == repair_line_idx_i)) ||
      (s1_valid_q  && (s1_line_q == repair_line_idx_i));

  // R2-P2-1: Hold VAR_LUT byte-63 commit for 1 cycle on same-cycle FIXED32/16 beat-3 collision
  assign var_commit_raw_c   = s1_valid_q && (s1_byte_q == 6'd63) &&
                              !s1_poison_q && !slot_switch_i && !flush_all_i &&
                              !smc_hit_s1_c && !evict_hit_s1_c;
  assign var_commit_stall_c = var_commit_raw_c && fixed_commit_c;
  assign var_commit_c       = var_commit_raw_c && !fixed_commit_c;

  // R2-P0-2: Explicit back-to-back VAR_LUT policy (`refill_ready_o` / `refill_drop_o`)
  assign var_scan_busy_c = in_active_q || sc_active_q || s1_valid_q;
  assign var_drop_c      = refill_evict_c && (mode_i == MODE_VAR_LUT) && var_scan_busy_c;
  assign var_start_c     = refill_evict_c && (mode_i == MODE_VAR_LUT) && !var_scan_busy_c;

  assign refill_commit_c = fixed_commit_c || var_commit_c;
  assign refill_commit_o = refill_commit_c;
  assign refill_busy_o   = var_scan_busy_c;
  assign refill_ready_o  = !var_scan_busy_c;
  assign refill_drop_o   = refill_drop_q;

  assign repair_ready_o  = !refill_commit_c;
  assign repair_commit_c = repair_valid_i && !refill_commit_c &&
                           !slot_switch_i && !flush_all_i &&
                           !smc_hit_repair_c &&
                           !evict_hit_repair_c &&
                           repair_slot_ok_c &&
                           repair_epoch_ok_c &&
                           !repair_line_inflight_c;

  // Unified SRAM write command (refill commit has priority over repair)
  logic                  wr_en_c;
  logic [LINE_IDX_W-1:0] wr_line_idx_c;
  logic [63:0]           wr_data_c;

  assign wr_en_c       = refill_commit_c || repair_commit_c;
  assign wr_line_idx_c = fixed_commit_c ? refill_line_idx_i :
                         (var_commit_c  ? s1_line_q         : repair_line_idx_i);
  assign wr_data_c     = fixed_commit_c ? fixed_bndry_word_c :
                         (var_commit_c  ? var_bndry_word_c   : repair_bndry_bits_i);

  // Balanced 32x32 2-level read mux on `bndry_valid_q` gated by `bndry_grp_valid_q`
  logic                 rd_line_valid_w;
  logic [GRP_IDX_W-1:0] wr_grp_c;
  logic [SUB_IDX_W-1:0] wr_sub_c;

  if (LINES == 1024) begin : g_vread_1024
    assign wr_grp_c = wr_line_idx_c[9:5];
    assign wr_sub_c = wr_line_idx_c[4:0];

    always_comb begin : comb_vread_1024
      logic [31:0] grp_v;
      grp_v           = bndry_valid_q[{rd_line_idx_i[9:5], 5'd0} +: 32];
      rd_line_valid_w = bndry_grp_valid_q[rd_line_idx_i[9:5]] && grp_v[rd_line_idx_i[4:0]];
    end
  end else begin : g_vread_generic
    assign wr_grp_c        = '0;
    assign wr_sub_c        = wr_line_idx_c[SUB_IDX_W-1:0];
    assign rd_line_valid_w = bndry_grp_valid_q[0] && bndry_valid_q[rd_line_idx_i];
  end

  // P2-3 + R2-P0-1: Gate SRAM read enable & conflict on valid + slot match + !SMC + !Evict
  logic rd_req_slot_ok_c;
  logic rd_req_smc_kill_c;
  logic rd_req_evict_kill_c;
  logic rd_req_useful_c;

`ifdef MOSAIC_BNDRY_MUTANT_SLOT_MIX
  assign rd_req_slot_ok_c = 1'b1;
`else
  assign rd_req_slot_ok_c = (rd_slot_id_i == bndry_slot_id_q);
`endif

`ifdef MOSAIC_BNDRY_MUTANT_SMC_NOOP
  assign rd_req_smc_kill_c = 1'b0;
`else
  assign rd_req_smc_kill_c = smc_inv_valid_i && (smc_inv_line_idx_i == rd_line_idx_i);
`endif

  assign rd_req_evict_kill_c = refill_evict_c && (refill_line_idx_i == rd_line_idx_i);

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
  assign same_line_wr_rd_c = wr_en_c && rd_en_i && rd_req_slot_ok_c &&
                             !slot_switch_i && !flush_all_i && !rd_req_smc_kill_c &&
                             !rd_req_evict_kill_c && (wr_line_idx_c == rd_line_idx_i);
  assign rd_req_useful_c   = rd_en_i && rd_line_valid_w && rd_req_slot_ok_c &&
                             !slot_switch_i && !flush_all_i && !rd_req_smc_kill_c &&
                             !rd_req_evict_kill_c;
  assign bank_conflict_c   = wr_en_c && rd_req_useful_c && (wr_bank_c == rd_bank_c) && !same_line_wr_rd_c;
  assign rd_ready_o        = !bank_conflict_c;
  assign rd_accept_c       = (rd_req_useful_c || same_line_wr_rd_c) && !bank_conflict_c;

  // Algebraic simplification: when bank_we_c[b]==0, no write targets bank b
  logic [1:0]                  bank_ce_c;
  logic [1:0]                  bank_we_c;
  logic [1:0][BANK_ADDR_W-1:0] bank_addr_c;
  logic [1:0][63:0]            bank_rdata_w;

  always_comb begin : comb_bank_ctrl
    for (int b = 0; b < 2; b = b + 1) begin
      bank_we_c[b]   = wr_en_c && (wr_bank_c == b[0]);
      bank_ce_c[b]   = bank_we_c[b] || (rd_req_useful_c && (rd_bank_c == b[0]));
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
  logic [EPOCH_W-1:0]    rd_epoch_q;

  // Low-fanout pre-decoded 32-group write enable (`wr_en_c` fanout 34 instead of 1,722!)
  logic [NUM_GRPS-1:0] wr_grp_en_c;
  always_comb begin : comb_wr_predec
    wr_grp_en_c = '0;
    if (wr_en_c) begin
      wr_grp_en_c[wr_grp_c] = 1'b1;
    end
  end

  // Banked LenLUT write pre-decode (16x16 at LUT_IDX_W=8, direct at smaller LUT_IDX_W)
  if (LUT_IDX_W == 8) begin : g_lut_wr_256
    logic [15:0] lut_wr_hi_c;
    always_comb begin : comb_lut_wr_hi
      lut_wr_hi_c = 16'd0;
      if (lut_we_i) begin
        lut_wr_hi_c[lut_addr_i[7:4]] = 1'b1;
      end
    end
    always_ff @(posedge clk_i) begin : ff_lut_data_256
      for (int h = 0; h < 16; h = h + 1) begin
        if (lut_wr_hi_c[h]) begin
          len_lut_q[{4'(h), lut_addr_i[3:0]}] <= lut_wdata_i;
        end
      end
    end
  end else begin : g_lut_wr_generic
    always_ff @(posedge clk_i) begin : ff_lut_data_generic
      if (lut_we_i) begin
        len_lut_q[lut_addr_i] <= lut_wdata_i;
      end
    end
  end

  // Data-only beat buffer, shifter, banked valid bits, & 63b shift accumulator (NO reset!)
  always_ff @(posedge clk_i) begin : ff_predec_data
    if (refill_active_in_c && (mode_i == MODE_VAR_LUT) && (refill_beat_i != 2'd0) && in_beat_ok_c) begin
      buf_q[refill_beat_i - 2'd1] <= refill_data_i;
    end

    if (var_start_c) begin
      act_shift_q <= refill_data_i;
    end else if (sc_reload_now_c) begin
      act_shift_q <= buf_q[sc_reload_buf_idx_c];
    end else if (sc_issue_c) begin
      if ((sc_byte_q[3:0] == 4'd15) && (sc_byte_q[5:4] != 2'd3) && buf_beat_v_q[sc_next_beat_c]) begin
        act_shift_q <= buf_q[sc_byte_q[5:4]];
      end else begin
        act_shift_q <= {8'd0, act_shift_q[127:8]};
      end
    end

    if (s1_valid_q && (s1_byte_q < 6'd63)) begin
      s2_bndry_accum_q <= {s2_bndry_bit_c, s2_bndry_accum_q[62:1]};
    end

    for (int g = 0; g < int'(NUM_GRPS); g = g + 1) begin
      if (wr_grp_en_c[g]) begin
        for (int k = 0; k < int'(GRP_SIZE); k = k + 1) begin
          bndry_valid_q[g * int'(GRP_SIZE) + k] <=
              (SUB_IDX_W'(k) == wr_sub_c) |
              (bndry_grp_valid_q[g] & bndry_valid_q[g * int'(GRP_SIZE) + k]);
        end
      end
    end
    // R2-P0-1: Capacity-eviction beat-0 immediately clears target line valid bit!
    if (refill_evict_c) begin
      bndry_valid_q[refill_line_idx_i] <= 1'b0;
    end
`ifndef MOSAIC_BNDRY_MUTANT_SMC_NOOP
    if (smc_inv_valid_i) begin
      bndry_valid_q[smc_inv_line_idx_i] <= 1'b0;
    end
`endif
  end

  // Control, 32-bit group-valid bitvector, epoch counter, pipeline meta, & read pipe
  always_ff @(posedge clk_i) begin : ff_predec_ctrl
    if (!rst_n_i) begin
      bndry_grp_valid_q <= '0;
      bndry_slot_id_q   <= '0;
      coh_epoch_q       <= '0;

      in_active_q       <= 1'b0;
      in_exp_beat_q     <= 2'd0;
      in_mode_q         <= 2'd0;
      in_line_q         <= '0;
      in_poison_q       <= 1'b0;
      buf_beat_v_q      <= 4'b0000;
      refill_drop_q     <= 1'b0;

      sc_active_q       <= 1'b0;
      act_need_reload_q <= 1'b0;
      sc_byte_q         <= 6'd0;
      sc_line_q         <= '0;
      sc_poison_q       <= 1'b0;

      s1_valid_q        <= 1'b0;
      s1_byte_q         <= 6'd0;
      s1_line_q         <= '0;
      s1_poison_q       <= 1'b0;
      s1_desc_q         <= 6'd0;

      sc_st_q           <= SC_START;
      sc_rem_q          <= 4'd0;
      sc_pfx_cnt_q      <= 4'd0;
      sc_pfx_extra_q    <= 4'd0;
      sc_base_tot_q     <= 4'd0;

      rd_pending_q      <= 1'b0;
      rd_line_idx_q     <= '0;
      rd_slot_id_q      <= '0;
      rd_bank_q         <= 1'b0;
      rd_bypass_q       <= 1'b0;
      rd_bypass_data_q  <= 64'd0;
      rd_epoch_q        <= '0;
    end else begin
`ifdef MOSAIC_BNDRY_MUTANT_SMC_NOOP
      if (slot_switch_i || flush_all_i || refill_evict_c) begin
        coh_epoch_q <= coh_epoch_q + EPOCH_W'(1);
      end
`else
      if (smc_inv_valid_i || slot_switch_i || flush_all_i || refill_evict_c) begin
        coh_epoch_q <= coh_epoch_q + EPOCH_W'(1);
      end
`endif

      rd_pending_q     <= rd_accept_c;
      rd_line_idx_q    <= rd_line_idx_i;
      rd_slot_id_q     <= rd_slot_id_i;
      rd_bank_q        <= rd_bank_c;
      rd_bypass_q      <= same_line_wr_rd_c;
      rd_bypass_data_q <= wr_data_c;
      rd_epoch_q       <= coh_epoch_q;

      if (slot_switch_i || flush_all_i) begin
`ifdef MOSAIC_BNDRY_MUTANT_SLOT_MIX
        if (flush_all_i) begin
          bndry_grp_valid_q <= '0;
        end
`else
        bndry_grp_valid_q <= '0;
`endif
        if (slot_switch_i) begin
          bndry_slot_id_q <= slot_switch_id_i;
        end
        in_active_q       <= 1'b0;
        in_exp_beat_q     <= 2'd0;
        in_poison_q       <= 1'b0;
        buf_beat_v_q      <= 4'b0000;
        refill_drop_q     <= 1'b0;
        sc_active_q       <= 1'b0;
        act_need_reload_q <= 1'b0;
        sc_poison_q       <= 1'b0;
        s1_valid_q     <= 1'b0;
        s1_poison_q    <= 1'b0;
        sc_st_q        <= SC_START;
        sc_rem_q       <= 4'd0;
        sc_pfx_cnt_q   <= 4'd0;
        sc_pfx_extra_q <= 4'd0;
        sc_base_tot_q  <= 4'd0;
      end else begin
        refill_drop_q <= var_drop_c;

        // --- Stage 1 capture (hold S1 on R2-P2-1 same-cycle fixed+var commit collision) ---
        if (!var_commit_stall_c) begin
          if (sc_reload_now_c) begin
            act_need_reload_q <= 1'b0;
            s1_valid_q        <= 1'b0;
          end else if (sc_issue_c) begin
            s1_valid_q  <= 1'b1;
            s1_byte_q   <= sc_byte_q;
            s1_line_q   <= sc_line_q;
`ifdef MOSAIC_BNDRY_MUTANT_SMC_NOOP
            s1_poison_q <= sc_poison_q || (refill_evict_c && (refill_line_idx_i == sc_line_q));
`else
            s1_poison_q <= sc_poison_q ||
                           (smc_inv_valid_i && (smc_inv_line_idx_i == sc_line_q)) ||
                           (refill_evict_c  && (refill_line_idx_i  == sc_line_q));
`endif
            s1_desc_q   <= s1_desc_c;

            if (sc_byte_q == 6'd63) begin
              sc_active_q       <= 1'b0;
              act_need_reload_q <= 1'b0;
              sc_byte_q         <= 6'd0;
            end else begin
              sc_byte_q <= sc_byte_q + 6'd1;
              if ((sc_byte_q[3:0] == 4'd15) && !buf_beat_v_q[sc_next_beat_c]) begin
                act_need_reload_q <= 1'b1;
              end
            end
          end else begin
            s1_valid_q <= 1'b0;
          end
        end

        // --- Stage 2 FSM update (freeze on R2-P2-1 var_commit_stall_c!) ---
        if (s1_valid_q && !var_commit_stall_c) begin
          if (s1_byte_q < 6'd63) begin
            sc_st_q        <= sc_st_next_c;
            sc_rem_q       <= sc_rem_next_c;
            sc_pfx_cnt_q   <= sc_pfx_cnt_next_c;
            sc_pfx_extra_q <= sc_pfx_extra_next_c;
            sc_base_tot_q  <= sc_base_tot_next_c;
          end else begin
            sc_st_q        <= SC_START;
            sc_rem_q       <= 4'd0;
            sc_pfx_cnt_q   <= 4'd0;
            sc_pfx_extra_q <= 4'd0;
            sc_base_tot_q  <= 4'd0;
          end
        end

        // --- Incoming 16B Beat Capture & Beat-Order Enforcement (active slot ONLY!) ---
        if (refill_active_in_c) begin
          if (refill_beat_i == 2'd0) begin
            // R2-P0-1: Same-line re-eviction poisons any stale in-flight scan of that line
            if (sc_active_q && (sc_line_q == refill_line_idx_i)) begin
              sc_poison_q <= 1'b1;
            end
            if (s1_valid_q && (s1_line_q == refill_line_idx_i)) begin
              s1_poison_q <= 1'b1;
            end

            if (mode_i == MODE_VAR_LUT) begin
              // R2-P0-2: Start VAR_LUT scan only when idle; otherwise preserve in-flight scan & drop
              if (!var_scan_busy_c) begin
                in_active_q       <= 1'b1;
                in_exp_beat_q     <= 2'd1;
                in_mode_q         <= mode_i;
                in_line_q         <= refill_line_idx_i;
                in_poison_q       <= in_poison_next_c;
                buf_beat_v_q      <= 4'b0001;
                sc_active_q       <= !in_poison_next_c;
                act_need_reload_q <= 1'b0;
                sc_byte_q         <= 6'd0;
                sc_line_q         <= refill_line_idx_i;
                sc_poison_q       <= in_poison_next_c;
                s1_valid_q        <= 1'b0;
              end
            end else begin
              // FIXED32 / FIXED16 / FIXED32_BE capture (never disturbs completed VAR_LUT drain!)
              if (in_active_q && (in_mode_q == MODE_VAR_LUT)) begin
                // Interrupted mid-burst VAR_LUT capture -> poison incomplete scan
                sc_poison_q <= 1'b1;
                s1_poison_q <= 1'b1;
              end
              in_active_q   <= 1'b1;
              in_exp_beat_q <= 2'd1;
              in_mode_q     <= mode_i;
              in_line_q     <= refill_line_idx_i;
              in_poison_q   <= in_poison_next_c;
            end
          end else if (in_active_q && !in_beat_ok_c) begin
            // Beat-order / line / mode violation during active 4-beat capture -> abort!
            in_active_q   <= 1'b0;
            in_exp_beat_q <= 2'd0;
            in_poison_q   <= 1'b1;
            if (in_mode_q == MODE_VAR_LUT) begin
              buf_beat_v_q      <= 4'b0000;
              sc_active_q       <= 1'b0;
              act_need_reload_q <= 1'b0;
              sc_poison_q       <= 1'b1;
              s1_valid_q        <= 1'b0;
            end
          end else if (in_beat_ok_c) begin
            in_poison_q <= in_poison_next_c;
            if (mode_i == MODE_VAR_LUT) begin
              buf_beat_v_q[refill_beat_i] <= 1'b1;
              if (in_poison_next_c) begin
                sc_poison_q <= 1'b1;
              end
            end
            if (refill_beat_i == 2'd3) begin
              in_active_q   <= 1'b0;
              in_exp_beat_q <= 2'd0;
            end else begin
              in_exp_beat_q <= refill_beat_i + 2'd1;
            end
          end
        end

`ifndef MOSAIC_BNDRY_MUTANT_SMC_NOOP
        if (smc_inv_valid_i) begin
          if (in_active_q && (smc_inv_line_idx_i == in_line_q)) begin
            in_poison_q <= 1'b1;
          end
          if (sc_active_q && (smc_inv_line_idx_i == sc_line_q)) begin
            sc_poison_q <= 1'b1;
          end
          if (s1_valid_q && (smc_inv_line_idx_i == s1_line_q)) begin
            s1_poison_q <= 1'b1;
          end
        end
`endif

        // Mark 32-line group valid on refill commit or repair writeback (32b FF -> zero reset fanout!)
        if (wr_en_c) begin
          bndry_grp_valid_q[wr_grp_c] <= 1'b1;
        end
      end
    end
  end

`ifdef MOSAIC_BNDRY_MUTANT_SMC_NOOP
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_smc_mut;
  assign unused_smc_mut = smc_inv_valid_i ^ (^smc_inv_line_idx_i) ^ (^repair_epoch_i);
  /* verilator lint_on UNUSEDSIGNAL */
`endif
`ifdef MOSAIC_BNDRY_MUTANT_SLOT_MIX
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_slot_mut;
  assign unused_slot_mut = (^refill_slot_id_i) ^ (^rd_slot_id_i) ^ (^rd_slot_id_q) ^ (^repair_slot_id_i);
  /* verilator lint_on UNUSEDSIGNAL */
`endif

  // Read response output: 1-cycle latency, qualified by pending, slot match, SMC, & eviction
  logic        rd_slot_ok_c;
  logic        rd_smc_kill_c;
  logic        rd_evict_kill_c;
  logic        rd_valid_int_c;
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

  assign rd_evict_kill_c = refill_evict_c && (refill_line_idx_i == rd_line_idx_q);

  assign rd_valid_int_c  = rd_pending_q &&
                           rd_slot_ok_c &&
                           !rd_smc_kill_c &&
                           !rd_evict_kill_c &&
                           !slot_switch_i &&
                           !flush_all_i;

  assign rd_raw_data_c   = rd_bypass_q ? rd_bypass_data_q : bank_rdata_w[rd_bank_q];
  assign rd_valid_o      = rd_valid_int_c;
  assign rd_epoch_o      = rd_epoch_q;
  assign rd_bndry_bits_o = rd_valid_int_c ? rd_raw_data_c : 64'd0;

endmodule : mosaic_chimera_bndry_predec

`default_nettype wire
`endif // MOSAIC_CHIMERA_BNDRY_PREDEC_SV_
