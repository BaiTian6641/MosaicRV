// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Chimera v3.2 -- Unified 2B/Cycle Boundary Predecoder, Multi-Map
// LenLUT + AUX_LEN_TBL, Continuation VarInt Scanner & Compact Branch-Target CAM
// (`rtl/core/chimera/mosaic_chimera_bndry_predec_v32.sv`)
// ============================================================================
// Upgrades v3.1 `mosaic_chimera_bndry_predec` to close `CO-P0-03` (C3),
// `CO-P1-02` (2B/cycle cold scan assist), `CN-P1-04` (`br_target` barrier),
// `P0-FE-4` (15B hard instruction span cap, `SC_HW_ESC` 2nd-byte length lookup,
// and exact `rd_tail_strad_o` cross-line marker), and `P1-FE-5` (compact
// 64-entry branch-target barrier table + unified 1RW `bndry_mem_q` write port).
//
// Strictly R01 == 0, zero `$dlatch`, zero `$div/$mod`, Verilator `-Wall` and
// `slang -Werror` clean.
// ============================================================================

`ifndef MOSAIC_CHIMERA_BNDRY_PREDEC_V32_SV_
`define MOSAIC_CHIMERA_BNDRY_PREDEC_V32_SV_

`resetall
`default_nettype none

module mosaic_chimera_bndry_predec_v32
  import mosaic_chimera_v32_pkg::*;
#(
    parameter bit          PROFILE_NANO   = 1'b0,
    parameter int unsigned LINES          = PROFILE_NANO ? 0 : 1024,
    parameter int unsigned LUT_MAPS       = PROFILE_NANO ? 2 : 4,
    parameter int unsigned BR_TGT_ENTRIES = 64,
    parameter int unsigned SLOT_ID_W      = 3,
    parameter int unsigned EPOCH_W        = 8,
    localparam int unsigned LINE_IDX_W    = (LINES <= 1) ? 1 : $clog2(LINES),
    localparam int unsigned MAP_IDX_W     = (LUT_MAPS <= 1) ? 1 : $clog2(LUT_MAPS),
    localparam int unsigned BR_IDX_W      = (BR_TGT_ENTRIES <= 1) ? 1 : $clog2(BR_TGT_ENTRIES)
) (
    input  logic                        clk_i,
    input  logic                        rst_n_i,

    // Pack mode & Pack-configured tables
    input  logic [1:0]                  mode_i,
    input  logic [2:0]                  aux2_disp4_code_i     = 3'd5,
    input  logic                        lut_clear_i           = 1'b0,
    input  logic                        lut_we_i              = 1'b0,
    input  logic [1:0]                  lut_map_i             = 2'd0,
    input  logic [7:0]                  lut_addr_i            = 8'd0,
    input  logic [7:0]                  lut_wdata_i           = 8'd0,
    input  logic                        aux_we_i              = 1'b0,
    input  logic [4:0]                  aux_addr_i            = 5'd0,
    input  logic [5:0]                  aux_wdata_i           = 6'd0,

    // Shared dual-byte combinational LenLUT + AUX_LEN_TBL port for D0_v32
    input  logic [1:0]                  d0_lut_map_i          = 2'd0,
    input  logic [7:0]                  d0_lut_addr0_i        = 8'd0,
    input  logic [7:0]                  d0_lut_addr1_i        = 8'd0,
    output logic [7:0]                  d0_lut_desc0_o,
    output logic [7:0]                  d0_lut_desc1_o,
    input  logic [4:0]                  d0_aux_addr_i         = 5'd0,
    output logic [5:0]                  d0_aux_desc_o,

    // L2 -> L1I 4-beat streaming refill port (16B/cycle, beat 0..3)
    input  logic                        refill_valid_i        = 1'b0,
    input  logic [1:0]                  refill_beat_i         = 2'd0,
    input  logic [LINE_IDX_W-1:0]       refill_line_idx_i     = '0,
    input  logic [127:0]                refill_data_i         = 128'd0,
    input  logic [SLOT_ID_W-1:0]        refill_slot_id_i      = '0,
    output logic                        refill_busy_o,
    output logic                        refill_ready_o,
    output logic                        refill_drop_o,
    output logic                        refill_commit_o,

    // Coherence: slot switch, full flush, patch epoch inv, single-line SMC inv
    input  logic                        slot_switch_i         = 1'b0,
    input  logic [SLOT_ID_W-1:0]        slot_switch_id_i      = '0,
    input  logic                        flush_all_i           = 1'b0,
    input  logic                        patch_inv_i           = 1'b0,
    input  logic                        smc_inv_valid_i       = 1'b0,
    input  logic [LINE_IDX_W-1:0]       smc_inv_line_idx_i    = '0,

    // Branch-target CFG barrier marker port (CN-P1-04)
    input  logic                        br_tgt_mark_valid_i   = 1'b0,
    input  logic [LINE_IDX_W-1:0]       br_tgt_mark_line_i    = '0,
    input  logic [5:0]                  br_tgt_mark_off_i     = 6'd0,

    // Epoch- and slot-guarded repair writeback from D0_v32
    input  logic                        repair_valid_i        = 1'b0,
    input  logic [LINE_IDX_W-1:0]       repair_line_idx_i     = '0,
    input  logic [SLOT_ID_W-1:0]        repair_slot_id_i      = '0,
    input  logic [EPOCH_W-1:0]          repair_epoch_i        = '0,
    input  logic [63:0]                 repair_bndry_bits_i   = 64'd0,
    output logic                        repair_ready_o,

    // Lookup read port (1-cycle synchronous read qualified by valid/slot/SMC)
    input  logic                        rd_en_i               = 1'b0,
    input  logic [LINE_IDX_W-1:0]       rd_line_idx_i         = '0,
    input  logic [SLOT_ID_W-1:0]        rd_slot_id_i          = '0,
    output logic                        rd_ready_o,
    output logic                        rd_valid_o,
    output logic [63:0]                 rd_bndry_bits_o,
    output logic [63:0]                 rd_br_tgt_bits_o,
    output logic                        rd_tail_strad_o,
    output logic [EPOCH_W-1:0]          rd_epoch_o,

    // Status
    output logic [SLOT_ID_W-1:0]        active_slot_id_o,
    output logic [EPOCH_W-1:0]          active_epoch_o
);

  // --------------------------------------------------------------------------
  // 1. Programmable Multi-Map LenLUT (LUT_MAPS x 256 x 8b) & 32 x 6b AUX_LEN_TBL
  // --------------------------------------------------------------------------
  logic [7:0] len_lut_q [0:LUT_MAPS-1][0:255];
  logic [5:0] aux_lut_q [0:31];

  always_ff @(posedge clk_i) begin : ff_tables
    if (!rst_n_i || lut_clear_i) begin
      for (int unsigned m = 0; m < LUT_MAPS; m = m + 1) begin
        for (int unsigned i = 0; i < 256; i = i + 1) begin
          len_lut_q[m][i] <= {V32_LEN_FIXED, 5'd1};
        end
      end
      for (int unsigned a = 0; a < 32; a = a + 1) begin
        aux_lut_q[a] <= 6'd0;
      end
    end else begin
      if (lut_we_i && (int'(lut_map_i) < int'(LUT_MAPS))) begin
        len_lut_q[lut_map_i[MAP_IDX_W-1:0]][lut_addr_i] <= lut_wdata_i;
      end
      if (aux_we_i) begin
        aux_lut_q[aux_addr_i] <= aux_wdata_i;
      end
    end
  end

  logic [MAP_IDX_W-1:0] d0_map_clamped_c;
  assign d0_map_clamped_c = (int'(d0_lut_map_i) < int'(LUT_MAPS)) ? d0_lut_map_i[MAP_IDX_W-1:0] : '0;
  assign d0_lut_desc0_o   = (int'(d0_lut_map_i) < int'(LUT_MAPS)) ? len_lut_q[d0_map_clamped_c][d0_lut_addr0_i] : {V32_LEN_FIXED, 5'd1};
  assign d0_lut_desc1_o   = (int'(d0_lut_map_i) < int'(LUT_MAPS)) ? len_lut_q[d0_map_clamped_c][d0_lut_addr1_i] : {V32_LEN_FIXED, 5'd1};
  assign d0_aux_desc_o    = aux_lut_q[d0_aux_addr_i];

  // --------------------------------------------------------------------------
  // 2. Active Slot & Monotonic Coherence Epoch
  // --------------------------------------------------------------------------
  logic [SLOT_ID_W-1:0] active_slot_q;
  logic [EPOCH_W-1:0]   coh_epoch_q;

  assign active_slot_id_o = active_slot_q;
  assign active_epoch_o   = coh_epoch_q;

  // --------------------------------------------------------------------------
  // 3. Profile Branch: LINES == 0 (Nano, 0 Sideband Macros) vs LINES > 0 (Omni)
  // --------------------------------------------------------------------------
  if (LINES == 0) begin : g_nano_no_bndry
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_nano_sigs;
    assign unused_nano_sigs = (^mode_i) ^ (^aux2_disp4_code_i) ^ refill_valid_i ^
                              (^refill_beat_i) ^ (^refill_line_idx_i) ^ (^refill_data_i) ^
                              (^refill_slot_id_i) ^ smc_inv_valid_i ^ (^smc_inv_line_idx_i) ^
                              br_tgt_mark_valid_i ^ (^br_tgt_mark_line_i) ^ (^br_tgt_mark_off_i) ^
                              repair_valid_i ^ (^repair_line_idx_i) ^ (^repair_slot_id_i) ^
                              (^repair_epoch_i) ^ (^repair_bndry_bits_i) ^ rd_en_i ^
                              (^rd_line_idx_i) ^ (^rd_slot_id_i);
    /* verilator lint_on UNUSEDSIGNAL */

    always_ff @(posedge clk_i) begin : ff_nano_epoch
      if (!rst_n_i) begin
        active_slot_q <= SLOT_ID_W'(1);
        coh_epoch_q   <= '0;
      end else begin
        if (slot_switch_i) begin
          active_slot_q <= slot_switch_id_i;
          coh_epoch_q   <= coh_epoch_q + EPOCH_W'(1);
        end else if (flush_all_i || patch_inv_i || lut_clear_i) begin
          coh_epoch_q   <= coh_epoch_q + EPOCH_W'(1);
        end
      end
    end

    assign refill_busy_o    = 1'b0;
    assign refill_ready_o   = 1'b1;
    assign refill_drop_o    = 1'b0;
    assign refill_commit_o  = 1'b0;
    assign repair_ready_o   = 1'b1;
    assign rd_ready_o       = 1'b1;
    assign rd_valid_o       = 1'b0;
    assign rd_bndry_bits_o  = 64'd0;
    assign rd_br_tgt_bits_o = 64'd0;
    assign rd_tail_strad_o  = 1'b0;
    assign rd_epoch_o       = coh_epoch_q;
  end else begin : g_omni_bndry
    // 7-state 2B/cycle scanner FSM with SC_HW_ESC and hard 15B span cap
    typedef enum logic [2:0] {
      SC_START  = 3'd0,
      SC_PREFIX = 3'd1,
      SC_AUX1   = 3'd2,
      SC_AUX2   = 3'd3,
      SC_VARINT = 3'd4,
      SC_SKIP   = 3'd5,
      SC_HW_ESC = 3'd6
    } sc_state_e;

    // 1RW Sideband Boundary Array (`LINES x 64b`, unified single write port!)
    logic [LINES-1:0]  bndry_valid_q;
    logic [LINES-1:0]  bndry_tail_strad_q;
    logic [63:0]       bndry_mem_q [0:LINES-1];

    // P1-FE-5: Compact 64-entry Branch-Target Barrier Table (~1.1k FFs vs 65k FFs!)
    // Sound overflow guard: if table saturates, `br_tgt_ovf_q` conservatively marks
    // all offsets as fold barriers until global invalidation!
    logic [BR_TGT_ENTRIES-1:0]                 br_tgt_v_q;
    logic [BR_TGT_ENTRIES-1:0][LINE_IDX_W-1:0] br_tgt_line_q;
    logic [BR_TGT_ENTRIES-1:0][5:0]            br_tgt_off_q;
    logic [BR_IDX_W-1:0]                       br_tgt_wr_ptr_q;
    logic                                      br_tgt_ovf_q;

    // Refill capture buffer (beats 0..2 = 384b)
    logic                  cap_active_q;
    logic [1:0]            cap_exp_beat_q;
    logic [LINE_IDX_W-1:0] cap_line_q;
    logic [383:0]          cap_buf_q;
    logic                  refill_drop_q;
    logic                  refill_commit_q;

    // 2B/cycle scanner state with hard 15B instruction span cap (`scan_ilen_q`)
    logic                  scan_active_q;
    logic [LINE_IDX_W-1:0] scan_line_q;
    logic [511:0]          scan_buf_q;
    logic [63:0]           scan_bndry_q;
    logic [6:0]            scan_pos_q;
    sc_state_e             scan_st_q;
    logic [1:0]            scan_map_q;
    logic                  scan_opsize16_q;
    logic                  scan_allow16_q;    // 1 only for unprefixed 16B fixed wide slot
    logic [3:0]            scan_ilen_q;       // elapsed bytes inside current insn (0..15)
    logic [3:0]            scan_skip_rem_q;
    logic [2:0]            scan_pend_imm_q;
    logic                  scan_aux2_allow_q;
    logic                  scan_aux2_cond4_q;
    logic [3:0]            scan_aux2_disp_q;
    logic                  scan_varint_two_q;
    logic [3:0]            scan_varint_post_q;
    logic [3:0]            scan_varint_cnt_q;

    // Registered lookup output
    logic                  rd_valid_q;
    logic [63:0]           rd_bndry_q;
    logic [63:0]           rd_br_tgt_q;
    logic                  rd_tail_strad_q;
    logic [EPOCH_W-1:0]    rd_epoch_q;

    function automatic logic [63:0] fixed_bndry_pattern(input logic [1:0] m);
      case (m)
        V32_MODE_FIXED16:    return 64'h5555_5555_5555_5555;
        V32_MODE_FIXED32,
        V32_MODE_FIXED32_BE: return 64'h1111_1111_1111_1111;
        default:             return 64'hFFFF_FFFF_FFFF_FFFF;
      endcase
    endfunction

    logic is_var_mode_c;
    assign is_var_mode_c = (mode_i == V32_MODE_VAR_LUT);

    logic refill_slot_match_c;
    assign refill_slot_match_c = refill_valid_i && (refill_slot_id_i == active_slot_q);

    logic refill_evict_c;
    assign refill_evict_c = refill_slot_match_c && (refill_beat_i == 2'd0);

    logic global_inv_c;
    assign global_inv_c = slot_switch_i || flush_all_i || patch_inv_i || lut_clear_i;

    logic repair_accept_c;
    assign repair_accept_c = repair_valid_i &&
                             !global_inv_c &&
                             (repair_slot_id_i == active_slot_q) &&
                             (repair_epoch_i == coh_epoch_q) &&
                             !(smc_inv_valid_i && (smc_inv_line_idx_i == repair_line_idx_i)) &&
                             !(refill_evict_c && (refill_line_idx_i == repair_line_idx_i)) &&
                             !(scan_active_q && (scan_line_q == repair_line_idx_i)) &&
                             !(cap_active_q && (cap_line_q == repair_line_idx_i));

    // Combinational 2-byte/cycle scanner step
    logic [63:0]   n_scan_bndry_c;
    logic [6:0]    n_scan_pos_c;
    sc_state_e     n_scan_st_c;
    logic [1:0]    n_scan_map_c;
    logic          n_scan_opsize16_c;
    logic          n_scan_allow16_c;
    logic [3:0]    n_scan_ilen_c;
    logic [3:0]    n_scan_skip_rem_c;
    logic [2:0]    n_scan_pend_imm_c;
    logic          n_scan_aux2_allow_c;
    logic          n_scan_aux2_cond4_c;
    logic [3:0]    n_scan_aux2_disp_c;
    logic          n_scan_varint_two_c;
    logic [3:0]    n_scan_varint_post_c;
    logic [3:0]    n_scan_varint_cnt_c;
    logic          scan_finish_c;

    task automatic step_one_byte(
        input  logic [7:0]           cur_b,
        input  logic [1:0]           cur_map,
        input  logic                 cur_op16,
        input  logic                 cur_allow16,
        input  logic [3:0]           cur_ilen,
        input  sc_state_e            cur_st,
        input  logic [3:0]           cur_skip,
        input  logic [2:0]           cur_pimm,
        input  logic                 cur_a2allow,
        input  logic                 cur_a2cond4,
        input  logic [3:0]           cur_a2disp,
        input  logic                 cur_vtwo,
        input  logic [3:0]           cur_vpost,
        input  logic [3:0]           cur_vcnt,
        output logic                 set_bndry_bit,
        output sc_state_e            nxt_st,
        output logic [1:0]           nxt_map,
        output logic                 nxt_op16,
        output logic                 nxt_allow16,
        output logic [3:0]           nxt_ilen,
        output logic [3:0]           nxt_skip,
        output logic [2:0]           nxt_pimm,
        output logic                 nxt_a2allow,
        output logic                 nxt_a2cond4,
        output logic [3:0]           nxt_a2disp,
        output logic                 nxt_vtwo,
        output logic [3:0]           nxt_vpost,
        output logic [3:0]           nxt_vcnt
    );
      v32_len_lut_entry_t   lde;
      v32_aux_len_entry_t   ade;
      logic [MAP_IDX_W-1:0] m_idx;
      logic [4:0]           total_tail;
      logic [2:0]           eff_imm;
      logic [3:0]           eff_fix;
      logic                 hit_cap;

      m_idx     = (int'(cur_map) < int'(LUT_MAPS)) ? cur_map[MAP_IDX_W-1:0] : '0;
      lde       = (int'(cur_map) < int'(LUT_MAPS)) ?
                  v32_len_lut_entry_t'(len_lut_q[m_idx][cur_b]) :
                  v32_len_lut_entry_t'({V32_LEN_FIXED, 5'd1});
      ade       = v32_aux_len_entry_t'(aux_lut_q[{cur_b[7:6], cur_b[2:0]}]);
      // P0-FE-4: hard 15B cap for variable/prefix chains; 16B allowed only for unprefixed 16B fixed slot
      hit_cap   = cur_allow16 ? (cur_ilen >= 4'd15) : (cur_ilen >= 4'd14);

      set_bndry_bit = 1'b0;
      nxt_st        = cur_st;
      nxt_map       = cur_map;
      nxt_op16      = cur_op16;
      nxt_allow16   = 1'b0;
      nxt_ilen      = (cur_st == SC_START) ? 4'd1 : (cur_ilen + 4'd1);
      nxt_skip      = cur_skip;
      nxt_pimm      = cur_pimm;
      nxt_a2allow   = cur_a2allow;
      nxt_a2cond4   = cur_a2cond4;
      nxt_a2disp    = cur_a2disp;
      nxt_vtwo      = cur_vtwo;
      nxt_vpost     = cur_vpost;
      nxt_vcnt      = cur_vcnt;

      unique case (cur_st)
        SC_START, SC_PREFIX: begin
          if (cur_st == SC_START) begin
            set_bndry_bit = 1'b1;
            nxt_ilen      = 4'd1;
          end
          if (hit_cap && (cur_st == SC_PREFIX)) begin
            nxt_st   = SC_START;
            nxt_map  = 2'd0;
            nxt_op16 = 1'b0;
            nxt_ilen = 4'd0;
          end else begin
            unique case (lde.len_class)
              V32_LEN_PFX: begin
                nxt_st   = SC_PREFIX;
                nxt_op16 = cur_op16 | lde.param[2];
                if (lde.param[4]) begin
                  nxt_map = lde.param[1:0];
                end
              end

              V32_LEN_FIXED, V32_LEN_FIXED_OPSIZE: begin
                if ((cur_st == SC_START) && (lde.len_class == V32_LEN_FIXED) && (lde.param == 5'd16)) begin
                  nxt_st      = SC_SKIP;
                  nxt_skip    = 4'd15;
                  nxt_map     = 2'd0;
                  nxt_op16    = 1'b0;
                  nxt_allow16 = 1'b1;
                end else begin
                  eff_fix = (lde.param[3:0] == 4'd0) ? 4'd1 : lde.param[3:0];
                  if ((lde.len_class == V32_LEN_FIXED_OPSIZE) && cur_op16 && (eff_fix >= 4'd3)) begin
                    eff_fix = eff_fix - 4'd2;
                  end
                  if (eff_fix <= 4'd1) begin
                    nxt_st   = SC_START;
                    nxt_map  = 2'd0;
                    nxt_op16 = 1'b0;
                    nxt_ilen = 4'd0;
                  end else begin
                    nxt_st   = SC_SKIP;
                    nxt_skip = eff_fix - 4'd1;
                    nxt_map  = 2'd0;
                    nxt_op16 = 1'b0;
                  end
                end
              end

              V32_LEN_AUX_MOD: begin
                eff_imm = lde.param[2:0];
                if (lde.param[3] && cur_op16 && (eff_imm == 3'd4)) begin
                  eff_imm = 3'd2;
                end
                nxt_st      = SC_AUX1;
                nxt_pimm    = eff_imm;
                nxt_a2allow = lde.param[4];
                nxt_map     = 2'd0;
                nxt_op16    = 1'b0;
              end

              V32_LEN_VARINT_1, V32_LEN_VARINT_2: begin
                nxt_st    = SC_VARINT;
                nxt_vtwo  = (lde.len_class == V32_LEN_VARINT_2);
                nxt_vpost = lde.param[3:0];
                nxt_vcnt  = 4'd0;
                nxt_map   = 2'd0;
                nxt_op16  = 1'b0;
              end

              V32_LEN_HALFWORD_ESC: begin
                // Inspect byte 1 in target map `lde.param[1:0]` (supports mixed 2B/4B ISAs!)
                nxt_st   = SC_HW_ESC;
                nxt_map  = lde.param[1:0];
                nxt_op16 = 1'b0;
              end

              default: begin
                nxt_st   = SC_START;
                nxt_map  = 2'd0;
                nxt_op16 = 1'b0;
                nxt_ilen = 4'd0;
              end
            endcase
          end
        end

        SC_HW_ESC: begin
          // Look up byte 1 in `cur_map`: L<=2 completes 2B insn now; L>2 skips (L-2) more bytes!
          eff_fix = (lde.param[3:0] >= 4'd2) ? lde.param[3:0] : 4'd2;
          if ((eff_fix <= 4'd2) || hit_cap) begin
            nxt_st   = SC_START;
            nxt_map  = 2'd0;
            nxt_ilen = 4'd0;
          end else begin
            nxt_st   = SC_SKIP;
            nxt_skip = eff_fix - 4'd2;
            nxt_map  = 2'd0;
          end
        end

        SC_AUX1: begin
          if (hit_cap) begin
            nxt_st   = SC_START;
            nxt_ilen = 4'd0;
          end else if (cur_a2allow && ade.has_aux2) begin
            nxt_st      = SC_AUX2;
            nxt_a2cond4 = ade.aux2_cond_disp4;
            nxt_a2disp  = ade.disp_bytes;
          end else begin
            total_tail = {1'b0, ade.disp_bytes} + {2'b00, cur_pimm};
            if (total_tail == 5'd0) begin
              nxt_st   = SC_START;
              nxt_ilen = 4'd0;
            end else begin
              nxt_st   = SC_SKIP;
              nxt_skip = (total_tail > 5'd15) ? 4'd15 : total_tail[3:0];
            end
          end
        end

        SC_AUX2: begin
          logic [3:0] extra_disp;
          extra_disp = (cur_a2cond4 && (cur_b[2:0] == aux2_disp4_code_i)) ? 4'd4 : 4'd0;
          total_tail = {1'b0, cur_a2disp} + {1'b0, extra_disp} + {2'b00, cur_pimm};
          if (hit_cap || (total_tail == 5'd0)) begin
            nxt_st   = SC_START;
            nxt_ilen = 4'd0;
          end else begin
            nxt_st   = SC_SKIP;
            nxt_skip = (total_tail > 5'd15) ? 4'd15 : total_tail[3:0];
          end
        end

        SC_VARINT: begin
          if (hit_cap) begin
            nxt_st   = SC_START;
            nxt_ilen = 4'd0;
            nxt_vcnt = 4'd0;
          end else if (cur_b[7] && (cur_vcnt < 4'd9)) begin
            nxt_st   = SC_VARINT;
            nxt_vcnt = cur_vcnt + 4'd1;
          end else if (cur_vtwo) begin
            nxt_st   = SC_VARINT;
            nxt_vtwo = 1'b0;
            nxt_vcnt = 4'd0;
          end else if (cur_vpost != 4'd0) begin
            nxt_st   = SC_SKIP;
            nxt_skip = cur_vpost;
            nxt_vcnt = 4'd0;
          end else begin
            nxt_st   = SC_START;
            nxt_ilen = 4'd0;
            nxt_vcnt = 4'd0;
          end
        end

        SC_SKIP: begin
          if (hit_cap || (cur_skip <= 4'd1)) begin
            nxt_st      = SC_START;
            nxt_skip    = 4'd0;
            nxt_ilen    = 4'd0;
            nxt_allow16 = 1'b0;
          end else begin
            nxt_st      = SC_SKIP;
            nxt_skip    = cur_skip - 4'd1;
            nxt_allow16 = cur_allow16;
          end
        end

        default: begin
          nxt_st   = SC_START;
          nxt_ilen = 4'd0;
        end
      endcase
    endtask

    always_comb begin : comb_scan_2b
      logic [7:0] b0, b1;
      logic [5:0] pos1;
      logic       sb0, sb1;
      sc_state_e  st1;
      logic [1:0] map1;
      logic       op16_1, allow16_1;
      logic [3:0] ilen1, skip1, a2disp1, vpost1, vcnt1;
      logic [2:0] pimm1;
      logic       a2allow1, a2cond4_1, vtwo1;

      b0                   = 8'd0;
      b1                   = 8'd0;
      pos1                 = 6'd0;
      sb0                  = 1'b0;
      sb1                  = 1'b0;
      st1                  = scan_st_q;
      map1                 = scan_map_q;
      op16_1               = scan_opsize16_q;
      allow16_1            = scan_allow16_q;
      ilen1                = scan_ilen_q;
      skip1                = scan_skip_rem_q;
      pimm1                = scan_pend_imm_q;
      a2allow1             = scan_aux2_allow_q;
      a2cond4_1            = scan_aux2_cond4_q;
      a2disp1              = scan_aux2_disp_q;
      vtwo1                = scan_varint_two_q;
      vpost1               = scan_varint_post_q;
      vcnt1                = scan_varint_cnt_q;

      n_scan_bndry_c       = scan_bndry_q;
      n_scan_pos_c         = scan_pos_q;
      n_scan_st_c          = scan_st_q;
      n_scan_map_c         = scan_map_q;
      n_scan_opsize16_c    = scan_opsize16_q;
      n_scan_allow16_c     = scan_allow16_q;
      n_scan_ilen_c        = scan_ilen_q;
      n_scan_skip_rem_c    = scan_skip_rem_q;
      n_scan_pend_imm_c    = scan_pend_imm_q;
      n_scan_aux2_allow_c  = scan_aux2_allow_q;
      n_scan_aux2_cond4_c  = scan_aux2_cond4_q;
      n_scan_aux2_disp_c   = scan_aux2_disp_q;
      n_scan_varint_two_c  = scan_varint_two_q;
      n_scan_varint_post_c = scan_varint_post_q;
      n_scan_varint_cnt_c  = scan_varint_cnt_q;
      scan_finish_c        = 1'b0;

      if (scan_active_q && (scan_pos_q < 7'd64)) begin
        b0 = scan_buf_q[{scan_pos_q[5:0], 3'b000} +: 8];
        step_one_byte(
            b0, scan_map_q, scan_opsize16_q, scan_allow16_q, scan_ilen_q, scan_st_q,
            scan_skip_rem_q, scan_pend_imm_q, scan_aux2_allow_q,
            scan_aux2_cond4_q, scan_aux2_disp_q, scan_varint_two_q,
            scan_varint_post_q, scan_varint_cnt_q,
            sb0, st1, map1, op16_1, allow16_1, ilen1, skip1, pimm1, a2allow1, a2cond4_1,
            a2disp1, vtwo1, vpost1, vcnt1
        );
        if (sb0) begin
          n_scan_bndry_c[scan_pos_q[5:0]] = 1'b1;
        end

        if (scan_pos_q < 7'd63) begin
          pos1 = scan_pos_q[5:0] + 6'd1;
          b1   = scan_buf_q[{pos1, 3'b000} +: 8];
          step_one_byte(
              b1, map1, op16_1, allow16_1, ilen1, st1, skip1, pimm1, a2allow1,
              a2cond4_1, a2disp1, vtwo1, vpost1, vcnt1,
              sb1, n_scan_st_c, n_scan_map_c, n_scan_opsize16_c, n_scan_allow16_c, n_scan_ilen_c,
              n_scan_skip_rem_c, n_scan_pend_imm_c, n_scan_aux2_allow_c,
              n_scan_aux2_cond4_c, n_scan_aux2_disp_c, n_scan_varint_two_c,
              n_scan_varint_post_c, n_scan_varint_cnt_c
          );
          if (sb1) begin
            n_scan_bndry_c[pos1] = 1'b1;
          end
          n_scan_pos_c  = scan_pos_q + 7'd2;
          scan_finish_c = (n_scan_pos_c >= 7'd64);
        end else begin
          n_scan_st_c          = st1;
          n_scan_map_c         = map1;
          n_scan_opsize16_c    = op16_1;
          n_scan_allow16_c     = allow16_1;
          n_scan_ilen_c        = ilen1;
          n_scan_skip_rem_c    = skip1;
          n_scan_pend_imm_c    = pimm1;
          n_scan_aux2_allow_c  = a2allow1;
          n_scan_aux2_cond4_c  = a2cond4_1;
          n_scan_aux2_disp_c   = a2disp1;
          n_scan_varint_two_c  = vtwo1;
          n_scan_varint_post_c = vpost1;
          n_scan_varint_cnt_c  = vcnt1;
          n_scan_pos_c         = 7'd64;
          scan_finish_c        = 1'b1;
        end
      end
    end

    // Unified single 1RW write port for `bndry_mem_q` (P1-FE-5 SRAM-mappable!)
    logic                  bmem_we_c;
    logic [LINE_IDX_W-1:0] bmem_waddr_c;
    logic [63:0]           bmem_wdata_c;
    logic                  bmem_wstrad_c;
    logic                  fixed_commit_c;
    logic                  var_commit_c;

    assign var_commit_c   = !global_inv_c && scan_active_q && scan_finish_c &&
                            !(smc_inv_valid_i && (smc_inv_line_idx_i == scan_line_q)) &&
                            !(refill_evict_c && (refill_line_idx_i == scan_line_q));
    assign fixed_commit_c = !global_inv_c && !is_var_mode_c && refill_slot_match_c &&
                            cap_active_q && (refill_line_idx_i == cap_line_q) &&
                            (refill_beat_i == 2'd3) && (cap_exp_beat_q == 2'd3);

    always_comb begin : comb_bmem_1rw_wr
      bmem_we_c     = 1'b0;
      bmem_waddr_c  = '0;
      bmem_wdata_c  = 64'd0;
      bmem_wstrad_c = 1'b0;
      if (var_commit_c) begin
        bmem_we_c     = 1'b1;
        bmem_waddr_c  = scan_line_q;
        bmem_wdata_c  = n_scan_bndry_c;
        bmem_wstrad_c = (n_scan_st_c != SC_START);
      end else if (fixed_commit_c) begin
        bmem_we_c     = 1'b1;
        bmem_waddr_c  = cap_line_q;
        bmem_wdata_c  = fixed_bndry_pattern(mode_i);
        bmem_wstrad_c = 1'b0;
      end else if (repair_accept_c) begin
        bmem_we_c     = 1'b1;
        bmem_waddr_c  = repair_line_idx_i;
        bmem_wdata_c  = repair_bndry_bits_i;
        // Preserve existing tail-straddle bit on converged boundary repair!
        bmem_wstrad_c = bndry_tail_strad_q[repair_line_idx_i];
      end
    end

    // Clock-only 1RW memory array write (maps cleanly to 2x 512x64 hard SRAM)
    always_ff @(posedge clk_i) begin : ff_bndry_sram
      if (bmem_we_c) begin
        bndry_mem_q[bmem_waddr_c] <= bmem_wdata_c;
      end
    end

    // Compact 64-entry branch-target CAM lookup for `rd_line_idx_i`
    logic [63:0] br_tgt_rd_vec_c;
    always_comb begin : comb_br_tgt_rd
      if (br_tgt_ovf_q) begin
        br_tgt_rd_vec_c = 64'hFFFF_FFFF_FFFF_FFFF;
      end else begin
        br_tgt_rd_vec_c = 64'd0;
        for (int unsigned i = 0; i < BR_TGT_ENTRIES; i = i + 1) begin
          if (br_tgt_v_q[i] && (br_tgt_line_q[i] == rd_line_idx_i)) begin
            br_tgt_rd_vec_c[br_tgt_off_q[i]] = 1'b1;
          end
        end
      end
    end

    always_ff @(posedge clk_i) begin : ff_omni_ctrl
      if (!rst_n_i) begin
        active_slot_q       <= SLOT_ID_W'(1);
        coh_epoch_q         <= '0;
        bndry_valid_q       <= '0;
        bndry_tail_strad_q  <= '0;
        br_tgt_v_q          <= '0;
        br_tgt_wr_ptr_q     <= '0;
        br_tgt_ovf_q        <= 1'b0;
        cap_active_q        <= 1'b0;
        cap_exp_beat_q      <= 2'd0;
        cap_line_q          <= '0;
        cap_buf_q           <= '0;
        scan_active_q       <= 1'b0;
        scan_line_q         <= '0;
        scan_buf_q          <= '0;
        scan_bndry_q        <= 64'd0;
        scan_pos_q          <= 7'd0;
        scan_st_q           <= SC_START;
        scan_map_q          <= 2'd0;
        scan_opsize16_q     <= 1'b0;
        scan_allow16_q      <= 1'b0;
        scan_ilen_q         <= 4'd0;
        scan_skip_rem_q     <= 4'd0;
        scan_pend_imm_q     <= 3'd0;
        scan_aux2_allow_q   <= 1'b0;
        scan_aux2_cond4_q   <= 1'b0;
        scan_aux2_disp_q    <= 4'd0;
        scan_varint_two_q   <= 1'b0;
        scan_varint_post_q  <= 4'd0;
        scan_varint_cnt_q   <= 4'd0;
        refill_drop_q       <= 1'b0;
        refill_commit_q     <= 1'b0;
        rd_valid_q          <= 1'b0;
        rd_bndry_q          <= 64'd0;
        rd_br_tgt_q         <= 64'd0;
        rd_tail_strad_q     <= 1'b0;
        rd_epoch_q          <= '0;
      end else begin
        refill_drop_q   <= 1'b0;
        refill_commit_q <= 1'b0;

        if (global_inv_c) begin
          bndry_valid_q      <= '0;
          bndry_tail_strad_q <= '0;
          br_tgt_v_q         <= '0;
          br_tgt_wr_ptr_q    <= '0;
          br_tgt_ovf_q       <= 1'b0;
          cap_active_q       <= 1'b0;
          scan_active_q      <= 1'b0;
          rd_valid_q         <= 1'b0;
          coh_epoch_q        <= coh_epoch_q + EPOCH_W'(1);
          if (slot_switch_i) begin
            active_slot_q <= slot_switch_id_i;
          end
        end else begin
          if (smc_inv_valid_i || refill_evict_c) begin
            coh_epoch_q <= coh_epoch_q + EPOCH_W'(1);
          end

          if (smc_inv_valid_i) begin
            bndry_valid_q[smc_inv_line_idx_i]      <= 1'b0;
            bndry_tail_strad_q[smc_inv_line_idx_i] <= 1'b0;
            for (int unsigned i = 0; i < BR_TGT_ENTRIES; i = i + 1) begin
              if (br_tgt_v_q[i] && (br_tgt_line_q[i] == smc_inv_line_idx_i)) begin
                br_tgt_v_q[i] <= 1'b0;
              end
            end
            if (cap_active_q && (cap_line_q == smc_inv_line_idx_i)) begin
              cap_active_q <= 1'b0;
            end
            if (scan_active_q && (scan_line_q == smc_inv_line_idx_i)) begin
              scan_active_q <= 1'b0;
            end
          end

          // Commit valid & tail_strad from unified 1RW write
          if (bmem_we_c) begin
            bndry_valid_q[bmem_waddr_c]      <= 1'b1;
            bndry_tail_strad_q[bmem_waddr_c] <= bmem_wstrad_c;
          end

          if (scan_active_q && !(smc_inv_valid_i && (smc_inv_line_idx_i == scan_line_q)) &&
              !(refill_evict_c && (refill_line_idx_i == scan_line_q))) begin
            if (scan_finish_c) begin
              scan_active_q   <= 1'b0;
              refill_commit_q <= 1'b1;
            end else begin
              scan_bndry_q       <= n_scan_bndry_c;
              scan_pos_q         <= n_scan_pos_c;
              scan_st_q          <= n_scan_st_c;
              scan_map_q         <= n_scan_map_c;
              scan_opsize16_q    <= n_scan_opsize16_c;
              scan_allow16_q     <= n_scan_allow16_c;
              scan_ilen_q        <= n_scan_ilen_c;
              scan_skip_rem_q    <= n_scan_skip_rem_c;
              scan_pend_imm_q    <= n_scan_pend_imm_c;
              scan_aux2_allow_q  <= n_scan_aux2_allow_c;
              scan_aux2_cond4_q  <= n_scan_aux2_cond4_c;
              scan_aux2_disp_q   <= n_scan_aux2_disp_c;
              scan_varint_two_q  <= n_scan_varint_two_c;
              scan_varint_post_q <= n_scan_varint_post_c;
              scan_varint_cnt_q  <= n_scan_varint_cnt_c;
            end
          end

          // Refill beat capture
          if (refill_slot_match_c) begin
            if (refill_beat_i == 2'd0) begin
              bndry_valid_q[refill_line_idx_i]      <= 1'b0;
              bndry_tail_strad_q[refill_line_idx_i] <= 1'b0;
              for (int unsigned i = 0; i < BR_TGT_ENTRIES; i = i + 1) begin
                if (br_tgt_v_q[i] && (br_tgt_line_q[i] == refill_line_idx_i)) begin
                  br_tgt_v_q[i] <= 1'b0;
                end
              end
              if (scan_active_q && (scan_line_q == refill_line_idx_i)) begin
                scan_active_q <= 1'b0;
              end
              if (!is_var_mode_c || !scan_active_q) begin
                cap_active_q     <= 1'b1;
                cap_exp_beat_q   <= 2'd1;
                cap_line_q       <= refill_line_idx_i;
                cap_buf_q[127:0] <= refill_data_i;
              end else begin
                cap_active_q  <= 1'b0;
                refill_drop_q <= 1'b1;
              end
            end else if (cap_active_q && (refill_line_idx_i == cap_line_q) &&
                         (refill_beat_i == cap_exp_beat_q)) begin
              case (refill_beat_i)
                2'd1: begin
                  cap_buf_q[255:128] <= refill_data_i;
                  cap_exp_beat_q     <= 2'd2;
                end
                2'd2: begin
                  cap_buf_q[383:256] <= refill_data_i;
                  cap_exp_beat_q     <= 2'd3;
                end
                default: begin
                  cap_active_q <= 1'b0;
                  if (!is_var_mode_c) begin
                    refill_commit_q <= 1'b1;
                  end else if (!scan_active_q) begin
                    scan_active_q      <= 1'b1;
                    scan_line_q        <= cap_line_q;
                    scan_buf_q         <= {refill_data_i, cap_buf_q[383:0]};
                    scan_bndry_q       <= 64'd0;
                    scan_pos_q         <= 7'd0;
                    scan_st_q          <= SC_START;
                    scan_map_q         <= 2'd0;
                    scan_opsize16_q    <= 1'b0;
                    scan_allow16_q     <= 1'b0;
                    scan_ilen_q        <= 4'd0;
                    scan_skip_rem_q    <= 4'd0;
                    scan_pend_imm_q    <= 3'd0;
                    scan_aux2_allow_q  <= 1'b0;
                    scan_aux2_cond4_q  <= 1'b0;
                    scan_aux2_disp_q   <= 4'd0;
                    scan_varint_two_q  <= 1'b0;
                    scan_varint_post_q <= 4'd0;
                    scan_varint_cnt_q  <= 4'd0;
                  end else begin
                    refill_drop_q <= 1'b1;
                  end
                end
              endcase
            end else begin
              cap_active_q <= 1'b0;
            end
          end

          // Compact 64-entry branch-target barrier insert
          if (br_tgt_mark_valid_i && bndry_valid_q[br_tgt_mark_line_i] &&
              !(smc_inv_valid_i && (smc_inv_line_idx_i == br_tgt_mark_line_i)) &&
              !(refill_evict_c && (refill_line_idx_i == br_tgt_mark_line_i))) begin
            logic already_in;
            already_in = 1'b0;
            for (int unsigned i = 0; i < BR_TGT_ENTRIES; i = i + 1) begin
              if (br_tgt_v_q[i] && (br_tgt_line_q[i] == br_tgt_mark_line_i) &&
                  (br_tgt_off_q[i] == br_tgt_mark_off_i)) begin
                already_in = 1'b1;
              end
            end
            if (!already_in) begin
              if (br_tgt_v_q[br_tgt_wr_ptr_q]) begin
                br_tgt_ovf_q <= 1'b1;
              end
              br_tgt_v_q[br_tgt_wr_ptr_q]    <= 1'b1;
              br_tgt_line_q[br_tgt_wr_ptr_q] <= br_tgt_mark_line_i;
              br_tgt_off_q[br_tgt_wr_ptr_q]  <= br_tgt_mark_off_i;
              br_tgt_wr_ptr_q                <= br_tgt_wr_ptr_q + BR_IDX_W'(1);
            end
          end

          // 1-cycle synchronous lookup read
          if (rd_en_i && (rd_slot_id_i == active_slot_q) &&
              bndry_valid_q[rd_line_idx_i] &&
              !(smc_inv_valid_i && (smc_inv_line_idx_i == rd_line_idx_i)) &&
              !(refill_evict_c && (refill_line_idx_i == rd_line_idx_i))) begin
            rd_valid_q      <= 1'b1;
            rd_bndry_q      <= bndry_mem_q[rd_line_idx_i];
            rd_br_tgt_q     <= br_tgt_rd_vec_c;
            rd_tail_strad_q <= bndry_tail_strad_q[rd_line_idx_i];
            rd_epoch_q      <= coh_epoch_q;
          end else begin
            rd_valid_q      <= 1'b0;
            rd_bndry_q      <= 64'd0;
            rd_br_tgt_q     <= 64'd0;
            rd_tail_strad_q <= 1'b0;
            rd_epoch_q      <= coh_epoch_q;
          end
        end
      end
    end

    assign refill_busy_o    = cap_active_q || scan_active_q;
    assign refill_ready_o   = !is_var_mode_c || (!cap_active_q && !scan_active_q);
    assign refill_drop_o    = refill_drop_q;
    assign refill_commit_o  = refill_commit_q;
    assign repair_ready_o   = !(var_commit_c || fixed_commit_c);
    assign rd_ready_o       = !bmem_we_c;
    assign rd_valid_o       = rd_valid_q;
    assign rd_bndry_bits_o  = rd_bndry_q;
    assign rd_br_tgt_bits_o = rd_br_tgt_q;
    assign rd_tail_strad_o  = rd_tail_strad_q;
    assign rd_epoch_o       = rd_epoch_q;
  end

endmodule : mosaic_chimera_bndry_predec_v32

`default_nettype wire
`endif // MOSAIC_CHIMERA_BNDRY_PREDEC_V32_SV_
