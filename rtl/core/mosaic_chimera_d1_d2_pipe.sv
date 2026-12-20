// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 Chimera-Omni v3.1 -- Full-Frequency 4-Wide II=1 Table-Driven
// Programmable Decoder Pipeline (`D1a -> D1b -> D2`,
// `rtl/core/mosaic_chimera_d1_d2_pipe.sv`)
// ============================================================================
// True 3-stage II=1 pipelined decoder meeting >= 200 MHz SS on ICS55 9T SVT
// while sustaining full 4-wide II=1 cold-code throughput (`>= 3.5` fixed32,
// `>= 2.5` var-len insns/cyc) and bit-exact `H0 == H1` parity against official
// `4x ics55_ecos_sram_512x64_m4`:
//   - Stage D1a (Input -> `d1b_*_q`):
//       * Configurable per-slot primary opcode key (`byte_sel[1:0]`,
//         `shift[2:0]`, `mask[7:0]`) with compact narrowing right-shifter.
//       * 4-way banked `256 x 3b` L1 descriptor table (`4 banks x 64 x 3b`,
//         bank = `key[1:0]`) + `8 x 3b` group page map (`l1_grp_page_q`),
//         addressing all 2048 SRAM templates.
//       * 16-entry programmable mask-match extended TCAM (`{mask[31:0],
//         match[31:0], desc_idx[10:0], uop_cnt[2:0]}`) using 4-wide 8b
//         prefilter + shared 1-port upper-24b TCAM + 4x4 priority tree.
//       * Parallel per-bank L0 fill-until-full hot-opcode tag lookup
//         (zero eviction hazard across pipeline stages!).
//   - Stage D1b (`d1b_*_q` -> `4x w4_sram_1rw_ics55` + `s2_*_q` -> `d2_*_q`):
//       * 1-port-per-bank L0 output with automatic SRAM fallback when two
//         lanes hit distinct ways of the same bank (eliminates 4x 8:1 mux!).
//       * Bank-centric conflict detector & unshifted direct SRAM bank arbiter.
//       * Multi-uop (2..4 uops) and bank/L1/CAM collisions serialize cleanly
//         in strict program order with exact backpressure & `mfirst`/`mlast`.
//       * Registered `d2_tpl_q` isolates `ics55_ecos_sram_512x64_m4` CLK->Q
//         from D2 field extraction so both stages clear >= 230 MHz SS.
//   - Stage D2 (`d2_*_q` -> `out_uop_o`):
//       * Pack-configured bit-field descriptors (`fmt_desc_q`) driving compact
//         narrowing `32b -> 6b` reg and `32b -> 32b` imm extractors on
//         pre-aligned lane registers (zero 4:1 lane muxes in D2!).
//
// Strictly R01-clean (zero hardcoded external ISA opcodes or identifiers),
// zero latches, zero `$div/$mod`, Verilator -Wall and slang 1800-2017 clean.
//
// Active negative-control mutants (NEVER set in shipping builds):
//   - MOSAIC_D1D2_MUTANT_DROP_UOP    : drops last uop of multi-uop macro
//   - MOSAIC_D1D2_MUTANT_BAD_MBOUND  : corrupts mlast on multi-uop macro
// ============================================================================

`ifndef MOSAIC_CHIMERA_D1_D2_PIPE_SV_
`define MOSAIC_CHIMERA_D1_D2_PIPE_SV_

`resetall
`default_nettype none

module mosaic_chimera_d1_d2_pipe #(
    parameter bit          USE_HARD_SRAM = 1'b0,
    parameter int unsigned LANES         = 4,
    parameter int unsigned NUM_SLOTS     = 4,
    parameter int unsigned CAM_ENTRIES   = 16,
    parameter int unsigned FMT_ENTRIES   = 4,
    parameter int unsigned TPL_DEPTH     = 2048,
    parameter int unsigned L0_WAYS       = 2,
    localparam int unsigned CAM_IDX_W    = (CAM_ENTRIES <= 1) ? 1 : $clog2(CAM_ENTRIES),
    localparam int unsigned TPL_ADDR_W   = (TPL_DEPTH <= 1) ? 1 : $clog2(TPL_DEPTH),
    localparam int unsigned BANK_DEPTH   = (TPL_DEPTH >= 4) ? (TPL_DEPTH >> 2) : 1,
    localparam int unsigned BANK_ADDR_W  = (BANK_DEPTH <= 1) ? 1 : $clog2(BANK_DEPTH),
    localparam int unsigned SLOT_IDX_W   = (NUM_SLOTS <= 1) ? 1 : $clog2(NUM_SLOTS)
) (
    input  logic                        clk_i,
    input  logic                        rst_n_i,
    input  logic                        flush_i,

    // Software-loaded per-slot primary opcode key config
    input  logic                        slot_cfg_we_i,
    input  logic [SLOT_IDX_W-1:0]       slot_cfg_id_i,
    input  logic [1:0]                  slot_cfg_byte_sel_i,
    input  logic [2:0]                  slot_cfg_shift_i,
    input  logic [7:0]                  slot_cfg_mask_i,

    // Software-loaded 256-entry L1 opcode descriptor table
    input  logic                        l1_cfg_clear_i,
    input  logic                        l1_cfg_we_i,
    input  logic [7:0]                  l1_cfg_addr_i,
    input  logic                        l1_cfg_valid_i,
    input  logic [2:0]                  l1_cfg_uop_cnt_i,   // 0=trap/millicode, 1..4=uops
    input  logic [2:0]                  l1_cfg_tpl_page_i,  // page 0..7 in 2048-entry store

    // Software-loaded 16-entry extended mask-match CAM
    input  logic                        cam_cfg_we_i,
    input  logic [CAM_IDX_W-1:0]        cam_cfg_idx_i,
    input  logic                        cam_cfg_valid_i,
    input  logic [31:0]                 cam_cfg_mask_i,
    input  logic [31:0]                 cam_cfg_match_i,
    input  logic [TPL_ADDR_W-1:0]       cam_cfg_desc_idx_i,
    input  logic [2:0]                  cam_cfg_uop_cnt_i,

    // Software-loaded 2048-entry 64-bit Uop Template SRAM write port
    input  logic                        tpl_cfg_we_i,
    input  logic [TPL_ADDR_W-1:0]       tpl_cfg_addr_i,
    input  logic [63:0]                 tpl_cfg_wdata_i,

    // Software-loaded D2 bit-field format descriptor table (indices 0..3; bit3 = e-reg namespace)
    input  logic                        fmt_cfg_we_i,
    input  logic [3:0]                  fmt_cfg_idx_i,
    input  logic [40:0]                 fmt_cfg_data_i,

    // 4-wide sliced guest instruction input bundle (from D0 / Microstate)
    input  logic [LANES-1:0]            in_valid_i,
    input  logic [LANES-1:0][63:0]      in_pc_i,
    input  logic [LANES-1:0][3:0]       in_len_i,
    input  logic [LANES-1:0][127:0]     in_bytes_i,
    input  logic [2:0]                  slot_id_i,

    // Optional micro-state sideband (default 0 for standalone use)
    input  logic [LANES-1:0]            in_pred_en_i         = '0,
    input  logic [LANES-1:0][3:0]       in_pred_cond_i       = '0,
    input  logic [LANES-1:0]            in_pred_pol_i        = '0,
    input  logic [LANES-1:0][2:0]       in_srat_src0_phys_i  = '0,
    input  logic [LANES-1:0][2:0]       in_srat_src1_phys_i  = '0,
    input  logic [LANES-1:0][2:0]       in_srat_dst_phys_i   = '0,
    input  logic [LANES-1:0]            in_bd_slot_i         = '0,

    output logic                        in_ready_o,

    // 4-wide unified 112-bit Superset Uop output stream (Stage D2)
    input  logic                        out_ready_i,
    output logic [LANES-1:0]            out_valid_o,
    output logic [LANES-1:0][111:0]     out_uop_o,
    output logic [LANES-1:0][63:0]      out_pc_o,
    output logic [LANES-1:0]            out_mfirst_o,
    output logic [LANES-1:0]            out_mlast_o,
    output logic [2:0]                  out_slot_id_o,
    output logic [LANES-1:0]            out_trap_o,
    output logic                        busy_o
);

`ifdef USE_ICS55_SRAM_MACROS
  localparam bit HARD_SRAM_EN = 1'b1 | USE_HARD_SRAM;
`else
  localparam bit HARD_SRAM_EN = USE_HARD_SRAM;
`endif

  localparam int unsigned FMT_IDX_W = (FMT_ENTRIES <= 1) ? 1 : $clog2(FMT_ENTRIES);
  localparam int unsigned L0_PTR_W  = (L0_WAYS <= 1) ? 1 : $clog2(L0_WAYS);
  localparam int unsigned L0_W1_IDX = (L0_WAYS > 1) ? 1 : 0;

  /* verilator lint_off UNUSEDSIGNAL */
  logic [LANES-1:0][7:0] unused_in_bytes_hi;
  always_comb begin : comb_unused
    for (int l = 0; l < int'(LANES); l = l + 1) begin
      unused_in_bytes_hi[l] = in_bytes_i[l][127:120];
    end
  end
  /* verilator lint_on UNUSEDSIGNAL */

  // -------------------------------------------------------------------------
  // 1. Software-Loaded Pack Tables (4-Way Banked L1 + 16-Entry TCAM + FMT)
  // -------------------------------------------------------------------------
  logic [NUM_SLOTS-1:0][1:0] slot_byte_sel_q;
  logic [NUM_SLOTS-1:0][2:0] slot_shift_q;
  logic [NUM_SLOTS-1:0][7:0] slot_mask_q;

  // 4-Way Banked 256-entry L1 table (P1-2: per-entry 3b tpl_page eliminates group clobbering!)
  logic [3:0][63:0]          l1_bk_valid_q;
  logic [3:0][63:0][1:0]     l1_bk_cm1_q;
  logic [3:0][63:0][2:0]     l1_bk_page_q;

  logic [CAM_ENTRIES-1:0]                 cam_valid_q;
  logic [CAM_ENTRIES-1:0][31:0]           cam_mask_q;
  logic [CAM_ENTRIES-1:0][31:0]           cam_match_q;
  logic [CAM_ENTRIES-1:0][TPL_ADDR_W-1:0] cam_desc_idx_q;
  logic [CAM_ENTRIES-1:0][2:0]            cam_uop_cnt_q;

  // P1-1: Full 41-bit format descriptors (6b reg pos, 4b imm_boff, 3b imm_bitoff, 3b wc, 1b sext)
  logic [FMT_ENTRIES-1:0][40:0]           fmt_desc_q;

  logic [3:0][63:0]       l1_wr_oh_c;
  logic                   l1_wr_v_c;
  logic [1:0]             l1_wr_cnt_m1_c;
  logic [CAM_ENTRIES-1:0] cam_wr_oh_c;
  logic [FMT_ENTRIES-1:0] fmt_wr_oh_c;

  always_comb begin : comb_cfg_dec
    l1_wr_oh_c  = '0;
    cam_wr_oh_c = '0;
    fmt_wr_oh_c = '0;

    if (l1_cfg_we_i) begin
      l1_wr_oh_c[l1_cfg_addr_i[1:0]][l1_cfg_addr_i[7:2]] = 1'b1;
    end
    if (cam_cfg_we_i) begin
      cam_wr_oh_c[cam_cfg_idx_i] = 1'b1;
    end
    // P2-2: Guard fmt_cfg_idx_i upper bits so indices >= FMT_ENTRIES never alias 0..3
    if (fmt_cfg_we_i && (fmt_cfg_idx_i[3:FMT_IDX_W] == '0)) begin
      fmt_wr_oh_c[fmt_cfg_idx_i[FMT_IDX_W-1:0]] = 1'b1;
    end

    l1_wr_v_c = l1_cfg_valid_i && (l1_cfg_uop_cnt_i != 3'd0);
    if (l1_cfg_uop_cnt_i >= 3'd4) begin
      l1_wr_cnt_m1_c = 2'd3;
    end else if (l1_cfg_uop_cnt_i == 3'd0) begin
      l1_wr_cnt_m1_c = 2'd0;
    end else begin
      l1_wr_cnt_m1_c = 2'(l1_cfg_uop_cnt_i - 3'd1);
    end
  end

  always_ff @(posedge clk_i) begin : ff_cfg_data
    for (int b = 0; b < 4; b = b + 1) begin
      for (int r = 0; r < 64; r = r + 1) begin
        if (l1_wr_oh_c[b][r]) begin
          l1_bk_cm1_q[b][r]  <= l1_wr_cnt_m1_c;
          l1_bk_page_q[b][r] <= l1_cfg_tpl_page_i;
        end
      end
    end

    for (int e = 0; e < int'(CAM_ENTRIES); e = e + 1) begin
      if (cam_wr_oh_c[e]) begin
        cam_mask_q[e]     <= cam_cfg_mask_i;
        cam_match_q[e]    <= cam_cfg_match_i;
        cam_desc_idx_q[e] <= cam_cfg_desc_idx_i;
        cam_uop_cnt_q[e]  <= (cam_cfg_uop_cnt_i > 3'd4) ? 3'd4 : cam_cfg_uop_cnt_i;
      end
    end

    for (int f = 0; f < int'(FMT_ENTRIES); f = f + 1) begin
      if (fmt_wr_oh_c[f]) begin
        fmt_desc_q[f] <= fmt_cfg_data_i;
      end
    end
  end

  logic l1_clr_all_c;
  assign l1_clr_all_c = !rst_n_i || l1_cfg_clear_i;

  always_ff @(posedge clk_i) begin : ff_cfg_ctrl
    if (!rst_n_i) begin
      for (int s = 0; s < int'(NUM_SLOTS); s = s + 1) begin
        slot_byte_sel_q[s] <= 2'd0;
        slot_shift_q[s]    <= 3'd0;
        slot_mask_q[s]     <= 8'hFF;
      end
    end else if (slot_cfg_we_i) begin
      slot_byte_sel_q[slot_cfg_id_i] <= slot_cfg_byte_sel_i;
      slot_shift_q[slot_cfg_id_i]    <= slot_cfg_shift_i;
      slot_mask_q[slot_cfg_id_i]     <= slot_cfg_mask_i;
    end

    for (int b = 0; b < 4; b = b + 1) begin
      for (int r = 0; r < 64; r = r + 1) begin
        if (l1_clr_all_c) begin
          l1_bk_valid_q[b][r] <= 1'b0;
        end else if (l1_wr_oh_c[b][r]) begin
          l1_bk_valid_q[b][r] <= l1_wr_v_c;
        end
      end
    end
    for (int e = 0; e < int'(CAM_ENTRIES); e = e + 1) begin
      if (l1_clr_all_c) begin
        cam_valid_q[e] <= 1'b0;
      end else if (cam_wr_oh_c[e]) begin
        cam_valid_q[e] <= cam_cfg_valid_i;
      end
    end
  end

  // -------------------------------------------------------------------------
  // 2. Per-Bank Fill-Until-Full L0 Hot-Opcode Cache (0 Eviction Hazard!)
  // -------------------------------------------------------------------------
  logic [3:0][L0_WAYS-1:0]       l0_valid_q;
  logic [3:0][L0_WAYS-1:0][5:0]  l0_tag_q;   // key[7:2] (templates depend purely on key[7:0])
  logic [3:0][L0_WAYS-1:0][63:0] l0_data_q;

  // -------------------------------------------------------------------------
  // 3. Clean II=1 Pipeline Registers (`d1k_q -> d1b_q -> s2_q -> d2_q`)
  // -------------------------------------------------------------------------
  // Stage D1k register (output of Stage D1a key-extract + 8b CAM prefilter)
  logic                               d1k_v_q;
  logic [LANES-1:0]                   d1k_valid_q;
  logic [2:0]                         d1k_slot_q;
  logic [LANES-1:0][7:0]              d1k_key_q;
  logic [LANES-1:0][3:0]              d1k_bk_oh_q;
  logic [LANES-1:0]                   d1k_cam_may_q;
  logic [1:0]                         d1k_cam_lane_q;
  logic [LANES-1:0][119:0]            d1k_bytes_q;
  logic [51:0]                        d1k_pc_hi_a_q;
  logic [51:0]                        d1k_pc_hi_b_q;
  logic [LANES-1:0][12:0]             d1k_pc_lo_q;
  logic [LANES-1:0][3:0]              d1k_len_q;
  logic [LANES-1:0]                   d1k_pred_en_q;
  logic [LANES-1:0][3:0]              d1k_pred_cond_q;
  logic [LANES-1:0]                   d1k_pred_pol_q;
  logic [LANES-1:0][2:0]              d1k_srat_src0_q;
  logic [LANES-1:0][2:0]              d1k_srat_src1_q;
  logic [LANES-1:0][2:0]              d1k_srat_dst_q;
  logic [LANES-1:0]                   d1k_bd_slot_q;

  // Stage D1b input register (output of Stage D1l 4-way banked L1 + 16x32b CAM)
  logic                               d1b_v_q;
  logic [LANES-1:0]                   d1b_valid_q;
  logic [LANES-1:0]                   d1b_done_q;
  logic [2:0]                         d1b_slot_q;
  logic [LANES-1:0][7:0]              d1b_key_q;
  logic [LANES-1:0]                   d1b_l1_v_q;
  logic [LANES-1:0][1:0]              d1b_l1_cm1_q;
  logic [LANES-1:0][2:0]              d1b_l1_page_q;
  logic [LANES-1:0]                   d1b_cam_pend_q;
  logic                               d1b_cam_any_q;
  logic [LANES-1:0]                   d1b_l1_pend_q;
  logic                               d1b_l1_any_q;
  logic [LANES-1:0]                   d1b_l0_hit_q;
  logic [LANES-1:0][L0_PTR_W-1:0]     d1b_l0_way_q;
  logic [LANES-1:0]                   d1b_cam_hit_q;
  logic [TPL_ADDR_W-1:0]              d1b_cam_base_q;
  logic [2:0]                         d1b_cam_cnt_q;
  logic [LANES-1:0][119:0]            d1b_bytes_q;
  logic [51:0]                        d1b_pc_hi_a_q;
  logic [51:0]                        d1b_pc_hi_b_q;
  logic [LANES-1:0][12:0]             d1b_pc_lo_q;
  logic [LANES-1:0][3:0]              d1b_len_q;
  logic [LANES-1:0]                   d1b_pred_en_q;
  logic [LANES-1:0][3:0]              d1b_pred_cond_q;
  logic [LANES-1:0]                   d1b_pred_pol_q;
  logic [LANES-1:0][2:0]              d1b_srat_src0_q;
  logic [LANES-1:0][2:0]              d1b_srat_src1_q;
  logic [LANES-1:0][2:0]              d1b_srat_dst_q;
  logic [LANES-1:0]                   d1b_bd_slot_q;

  // Stage S2 register (aligned alongside 1-cycle hard SRAM read + P0-4 write-through hold reg)
  logic                               s2_v_q;
  logic                               s2_sram_hold_v_q;
  logic [3:0][63:0]                   s2_sram_hold_data_q;
  logic [2:0]                         s2_slot_q;
  logic [LANES-1:0]                   s2_out_v_q;
  logic [LANES-1:0][1:0]              s2_bk_q;
  logic [LANES-1:0]                   s2_mfirst_q;
  logic [LANES-1:0]                   s2_mlast_q;
  logic [LANES-1:0]                   s2_trap_q;
  logic [LANES-1:0]                   s2_l0_hit_q;
  logic [LANES-1:0][L0_PTR_W-1:0]     s2_l0_way_q;
  logic [3:0]                         s2_l0_fill_v_q;
  logic [3:0][5:0]                    s2_l0_fill_tag_q;
  logic [LANES-1:0][119:0]            s2_bytes_q;
  logic [51:0]                        s2_pc_hi_a_q;
  logic [51:0]                        s2_pc_hi_b_q;
  logic [LANES-1:0][12:0]             s2_pc_lo_q;
  logic [LANES-1:0][3:0]              s2_len_q;
  logic [LANES-1:0]                   s2_pred_en_q;
  logic [LANES-1:0][3:0]              s2_pred_cond_q;
  logic [LANES-1:0]                   s2_pred_pol_q;
  logic [LANES-1:0][2:0]              s2_srat_src0_q;
  logic [LANES-1:0][2:0]              s2_srat_src1_q;
  logic [LANES-1:0][2:0]              s2_srat_dst_q;
  logic [LANES-1:0]                   s2_bd_slot_q;

  // Stage D2 register (registered after 4:1 SRAM/L0 mux -> cleanly breaks SRAM Q!)
  logic                               d2_v_q;
  logic [2:0]                         d2_slot_q;
  logic [LANES-1:0]                   d2_out_v_q;
  logic [LANES-1:0]                   d2_mfirst_q;
  logic [LANES-1:0]                   d2_mlast_q;
  logic [LANES-1:0]                   d2_trap_q;
  logic [LANES-1:0][63:0]             d2_tpl_q;
  logic [LANES-1:0][10:0]             d2_imm_fd_q;
  logic [LANES-1:0][119:0]            d2_bytes_q;
  logic [51:0]                        d2_pc_hi_a_q;
  logic [51:0]                        d2_pc_hi_b_q;
  logic [LANES-1:0][12:0]             d2_pc_lo_q;
  logic [LANES-1:0][3:0]              d2_len_q;
  logic [LANES-1:0]                   d2_pred_en_q;
  logic [LANES-1:0][3:0]              d2_pred_cond_q;
  logic [LANES-1:0]                   d2_pred_pol_q;
  logic [LANES-1:0][2:0]              d2_srat_src0_q;
  logic [LANES-1:0][2:0]              d2_srat_src1_q;
  logic [LANES-1:0][2:0]              d2_srat_dst_q;
  logic [LANES-1:0]                   d2_bd_slot_q;

  // Pipeline control signals
  logic       cfg_block_c;
  logic       d2_can_accept_c;
  logic       s2_advancing_c;
  logic       s2_can_accept_c;
  logic [3:0] d1b_rem_c;
  logic [1:0] d1b_first_l_c;
  logic       d1b_cam_resolving_c;
  logic       d1b_l1_bg_en_c;
  logic       d1b_active_c;
  logic       d1b_all_done_c;
  logic       d1b_can_accept_c;
  logic       d1k_advancing_c;
  logic       d1k_can_accept_c;
  logic       in_accept_c;

  // P2-2: Include fmt_cfg_we_i in cfg_block_c so pack format updates never race live pipeline
  assign cfg_block_c      = tpl_cfg_we_i || l1_cfg_clear_i || l1_cfg_we_i ||
                            cam_cfg_we_i || slot_cfg_we_i || fmt_cfg_we_i;
  assign d2_can_accept_c  = !d2_v_q || out_ready_i;
  assign s2_advancing_c   = s2_v_q && d2_can_accept_c;
  assign s2_can_accept_c  = !s2_v_q || d2_can_accept_c;
  assign d1b_rem_c        = d1b_valid_q & ~d1b_done_q;

  always_comb begin : comb_d1b_first_l
    if (d1b_rem_c[0]) begin
      d1b_first_l_c = 2'd0;
    end else if (d1b_rem_c[1]) begin
      d1b_first_l_c = 2'd1;
    end else if (d1b_rem_c[2]) begin
      d1b_first_l_c = 2'd2;
    end else begin
      d1b_first_l_c = 2'd3;
    end
  end

  assign d1b_cam_resolving_c = !flush_i && !cfg_block_c && d1b_v_q && (|d1b_rem_c) && d1b_cam_pend_q[d1b_first_l_c];
  assign d1b_l1_bg_en_c      = !flush_i && !cfg_block_c && d1b_l1_any_q;
  assign d1b_active_c        = d1b_v_q && !d1b_cam_pend_q[d1b_first_l_c] && !d1b_l1_pend_q[d1b_first_l_c];
  assign d1b_can_accept_c    = !d1b_v_q || (d1b_active_c && d1b_all_done_c && s2_can_accept_c);
  assign d1k_advancing_c     = !flush_i && !cfg_block_c && d1k_v_q && d1b_can_accept_c;
  assign d1k_can_accept_c    = !d1k_v_q || d1b_can_accept_c;
  assign in_ready_o          = d1k_can_accept_c && !cfg_block_c && !flush_i;
  assign in_accept_c         = in_ready_o && (|in_valid_i);
  assign busy_o              = d1k_v_q || d1b_v_q || s2_v_q || d2_v_q;

  // -------------------------------------------------------------------------
  // 4A. Stage D1k: Pure Key Extraction + One-Hot Bank + 8b CAM Prefilter (~2.3 ns!)
  // -------------------------------------------------------------------------
  logic [LANES-1:0][7:0]          d1k_key_c;
  logic [LANES-1:0][3:0]          d1k_bk_oh_c;
  logic [LANES-1:0]               d1k_cam_may_c;
  logic [1:0]                     d1k_cam_lane_c;

  for (genvar l = 0; l < int'(LANES); l = l + 1) begin : g_d1k_lane
    logic [1:0]             l_byte_sel_c;
    logic [2:0]             l_shift_c;
    logic [7:0]             l_mask_c;
    logic [14:0]            key_win_c;
    logic [10:0]            sh2_c;
    logic [8:0]             sh1_c;
    logic [7:0]             sh0_c;
    logic [CAM_ENTRIES-1:0] pre_hit_c;

    always_comb begin : comb_key_extract
      l_byte_sel_c = slot_byte_sel_q[slot_id_i[1:0]];
      l_shift_c    = slot_shift_q[slot_id_i[1:0]];
      l_mask_c     = slot_mask_q[slot_id_i[1:0]];

      case (l_byte_sel_c)
        2'd0:    key_win_c = in_bytes_i[l][14:0];
        2'd1:    key_win_c = in_bytes_i[l][22:8];
        2'd2:    key_win_c = in_bytes_i[l][30:16];
        default: key_win_c = {7'd0, in_bytes_i[l][31:24]};
      endcase
      // Compact narrowing 3-stage right-shifter (15b -> 11b -> 9b -> 8b)
      sh2_c          = l_shift_c[2] ? key_win_c[14:4] : key_win_c[10:0];
      sh1_c          = l_shift_c[1] ? sh2_c[10:2]     : sh2_c[8:0];
      sh0_c          = l_shift_c[0] ? sh1_c[8:1]      : sh1_c[7:0];
      d1k_key_c[l]   = sh0_c & l_mask_c;
      d1k_bk_oh_c[l] = 4'b0001 << d1k_key_c[l][1:0];
    end

    always_comb begin : comb_cam_prefilter
      for (int e = 0; e < int'(CAM_ENTRIES); e = e + 1) begin
        pre_hit_c[e] = in_valid_i[l] && cam_valid_q[e] &&
                       (((in_bytes_i[l][7:0] ^ cam_match_q[e][7:0]) & cam_mask_q[e][7:0]) == 8'd0);
      end
      d1k_cam_may_c[l] = |pre_hit_c;
    end
  end

  always_comb begin : comb_d1k_cam_lane
    if (d1k_cam_may_c[0]) begin
      d1k_cam_lane_c = 2'd0;
    end else if (d1k_cam_may_c[1]) begin
      d1k_cam_lane_c = 2'd1;
    end else if (d1k_cam_may_c[2]) begin
      d1k_cam_lane_c = 2'd2;
    end else begin
      d1k_cam_lane_c = 2'd3;
    end
  end

  // P0-5: Exact 2-entry 4 KiB page table per bundle (exact for ANY 2 distinct 4 KiB pages,
  // including delay-slot {P+1, P} boundary reorder and arbitrary page straddles, 0 adders!)
  logic [51:0] in_pc_hi_a_c;
  logic [51:0] in_pc_hi_b_c;
  always_comb begin : comb_base_pc
    if (in_valid_i[0]) begin
      in_pc_hi_a_c = in_pc_i[0][63:12];
    end else if (in_valid_i[1]) begin
      in_pc_hi_a_c = in_pc_i[1][63:12];
    end else if (in_valid_i[2]) begin
      in_pc_hi_a_c = in_pc_i[2][63:12];
    end else begin
      in_pc_hi_a_c = in_pc_i[3][63:12];
    end

    if (in_valid_i[1] && (in_pc_i[1][63:12] != in_pc_hi_a_c)) begin
      in_pc_hi_b_c = in_pc_i[1][63:12];
    end else if (in_valid_i[2] && (in_pc_i[2][63:12] != in_pc_hi_a_c)) begin
      in_pc_hi_b_c = in_pc_i[2][63:12];
    end else if (in_valid_i[3] && (in_pc_i[3][63:12] != in_pc_hi_a_c)) begin
      in_pc_hi_b_c = in_pc_i[3][63:12];
    end else begin
      in_pc_hi_b_c = in_pc_hi_a_c;
    end
  end

  // -------------------------------------------------------------------------
  // 4B. Stage D1l: Registered 4-Way Banked L1 + Direct-Bank L0 + 16x32b CAM (~3.6 ns!)
  // -------------------------------------------------------------------------
  logic [LANES-1:0]               d1l_l0_hit_c;
  logic [LANES-1:0][L0_PTR_W-1:0] d1l_l0_way_c;
  logic [LANES-1:0]               d1l_need_l1_c;
  logic [3:0][5:0]                l1_rd_row_c;
  logic [3:0]                     l1_bk_rd_v_c;
  logic [3:0][1:0]                l1_bk_rd_cm1_c;
  logic [3:0][2:0]                l1_bk_rd_page_c;
  logic [LANES-1:0]               d1l_l1_conf_c;
  logic [LANES-1:0]               d1l_l1_v_c;
  logic [LANES-1:0][1:0]          d1l_l1_cm1_c;
  logic [LANES-1:0][2:0]          d1l_l1_page_c;
  logic [LANES-1:0]               d1b_l1_bg_hit_c;

  always_comb begin : comb_d1l_banked_l1
    logic [LANES-1:0] bg_pend_c;
    logic [1:0]       kbk, bbk;
    logic [5:0]       krow;
    logic [3:0]       w0_m, w1_m;
    bg_pend_c = d1b_l1_pend_q;
    kbk       = 2'd0;
    bbk       = 2'd0;
    krow      = 6'd0;
    w0_m      = 4'd0;
    w1_m      = 4'd0;

    // Direct constant-bank 2-way L0 tag compare (zero MX4 before XNOR2, zero bank-bit fanout!)
    for (int l = 0; l < int'(LANES); l = l + 1) begin
      krow = d1k_key_q[l][7:2];
      for (int b = 0; b < 4; b = b + 1) begin
        w0_m[b] = d1k_bk_oh_q[l][b] && l0_valid_q[b][0] && (l0_tag_q[b][0] == krow);
        if (L0_WAYS > 1) begin
          w1_m[b] = d1k_bk_oh_q[l][b] && l0_valid_q[b][L0_W1_IDX] && (l0_tag_q[b][L0_W1_IDX] == krow);
        end else begin
          w1_m[b] = 1'b0;
        end
      end
      d1l_l0_hit_c[l]  = d1k_valid_q[l] && ((|w0_m) || (|w1_m));
      d1l_l0_way_c[l]  = (|w0_m) ? L0_PTR_W'(0) : L0_PTR_W'(L0_W1_IDX);
      d1l_need_l1_c[l] = d1k_valid_q[l] && !(|w0_m) && !(|w1_m);
    end

    for (int b = 0; b < 4; b = b + 1) begin
      if (d1b_l1_any_q) begin
        if (bg_pend_c[0] && (d1b_key_q[0][1:0] == 2'(b))) begin
          l1_rd_row_c[b] = d1b_key_q[0][7:2];
        end else if (bg_pend_c[1] && (d1b_key_q[1][1:0] == 2'(b))) begin
          l1_rd_row_c[b] = d1b_key_q[1][7:2];
        end else if (bg_pend_c[2] && (d1b_key_q[2][1:0] == 2'(b))) begin
          l1_rd_row_c[b] = d1b_key_q[2][7:2];
        end else begin
          l1_rd_row_c[b] = d1b_key_q[3][7:2];
        end
      end else begin
        if (d1l_need_l1_c[0] && d1k_bk_oh_q[0][b]) begin
          l1_rd_row_c[b] = d1k_key_q[0][7:2];
        end else if (d1l_need_l1_c[1] && d1k_bk_oh_q[1][b]) begin
          l1_rd_row_c[b] = d1k_key_q[1][7:2];
        end else if (d1l_need_l1_c[2] && d1k_bk_oh_q[2][b]) begin
          l1_rd_row_c[b] = d1k_key_q[2][7:2];
        end else begin
          l1_rd_row_c[b] = d1k_key_q[3][7:2];
        end
      end

      l1_bk_rd_v_c[b]    = l1_bk_valid_q[b][l1_rd_row_c[b]];
      l1_bk_rd_cm1_c[b]  = l1_bk_cm1_q[b][l1_rd_row_c[b]];
      l1_bk_rd_page_c[b] = l1_bk_page_q[b][l1_rd_row_c[b]];
    end

    for (int l = 0; l < int'(LANES); l = l + 1) begin
      kbk = d1k_key_q[l][1:0];
      bbk = d1b_key_q[l][1:0];
      d1b_l1_bg_hit_c[l] = d1b_l1_bg_en_c && bg_pend_c[l] && (d1b_key_q[l][7:2] == l1_rd_row_c[bbk]);
      d1l_l1_conf_c[l]   = d1l_need_l1_c[l] && (d1k_key_q[l][7:2] != l1_rd_row_c[kbk]);
      d1l_l1_v_c[l]      = l1_bk_rd_v_c[kbk];
      d1l_l1_cm1_c[l]    = l1_bk_rd_cm1_c[kbk];
      d1l_l1_page_c[l]   = l1_bk_rd_page_c[kbk];
    end
  end

  // Shared 1-Port 16-Entry 32-Bit Extended CAM:
  // Registered `d1b_cam_any_q` FF + 4x4 hierarchical data mux (zero 16:1 index fanout!)
  logic [LANES-1:0]       d1l_cam_hit_c;
  logic [LANES-1:0]       d1l_cam_conf_c;
  logic [1:0]             d1b_cam_pend_l_c;
  logic [31:0]            cam_probe_b32_c;
  logic [CAM_ENTRIES-1:0] cam_full_vec_c;
  logic                   cam_one_hit_c;
  logic [TPL_ADDR_W-1:0]  cam_one_base_c;
  logic [2:0]             cam_one_cnt_c;

  always_comb begin : comb_cam_match_shared
    if (d1b_cam_pend_q[0]) begin
      d1b_cam_pend_l_c = 2'd0;
    end else if (d1b_cam_pend_q[1]) begin
      d1b_cam_pend_l_c = 2'd1;
    end else if (d1b_cam_pend_q[2]) begin
      d1b_cam_pend_l_c = 2'd2;
    end else begin
      d1b_cam_pend_l_c = 2'd3;
    end
    cam_probe_b32_c = d1b_cam_any_q ? d1b_bytes_q[d1b_cam_pend_l_c][31:0] : d1k_bytes_q[d1k_cam_lane_q][31:0];
    for (int e = 0; e < int'(CAM_ENTRIES); e = e + 1) begin
      cam_full_vec_c[e] = cam_valid_q[e] &&
                          (((cam_probe_b32_c ^ cam_match_q[e]) & cam_mask_q[e]) == 32'd0);
    end
  end

  if (CAM_ENTRIES == 16) begin : g_cam_prio_4x4
    logic [3:0]                 grp_hit_c;
    logic [3:0][TPL_ADDR_W-1:0] grp_base_c;
    logic [3:0][2:0]            grp_cnt_c;

    for (genvar g = 0; g < 4; g = g + 1) begin : g_grp
      localparam int unsigned BASE = g * 4;
      always_comb begin : comb_grp
        grp_hit_c[g] = |cam_full_vec_c[BASE +: 4];
        if (cam_full_vec_c[BASE + 0]) begin
          grp_base_c[g] = cam_desc_idx_q[BASE + 0];
          grp_cnt_c[g]  = cam_uop_cnt_q[BASE + 0];
        end else if (cam_full_vec_c[BASE + 1]) begin
          grp_base_c[g] = cam_desc_idx_q[BASE + 1];
          grp_cnt_c[g]  = cam_uop_cnt_q[BASE + 1];
        end else if (cam_full_vec_c[BASE + 2]) begin
          grp_base_c[g] = cam_desc_idx_q[BASE + 2];
          grp_cnt_c[g]  = cam_uop_cnt_q[BASE + 2];
        end else begin
          grp_base_c[g] = cam_desc_idx_q[BASE + 3];
          grp_cnt_c[g]  = cam_uop_cnt_q[BASE + 3];
        end
      end
    end

    always_comb begin : comb_top
      cam_one_hit_c = |grp_hit_c;
      if (grp_hit_c[0]) begin
        cam_one_base_c = grp_base_c[0];
        cam_one_cnt_c  = grp_cnt_c[0];
      end else if (grp_hit_c[1]) begin
        cam_one_base_c = grp_base_c[1];
        cam_one_cnt_c  = grp_cnt_c[1];
      end else if (grp_hit_c[2]) begin
        cam_one_base_c = grp_base_c[2];
        cam_one_cnt_c  = grp_cnt_c[2];
      end else begin
        cam_one_base_c = grp_base_c[3];
        cam_one_cnt_c  = grp_cnt_c[3];
      end
    end
  end else begin : g_cam_prio_gen
    always_comb begin : comb_gen
      cam_one_hit_c  = 1'b0;
      cam_one_base_c = '0;
      cam_one_cnt_c  = 3'd0;
      for (int e = int'(CAM_ENTRIES) - 1; e >= 0; e = e - 1) begin
        if (cam_full_vec_c[e]) begin
          cam_one_hit_c  = 1'b1;
          cam_one_base_c = cam_desc_idx_q[e];
          cam_one_cnt_c  = cam_uop_cnt_q[e];
        end
      end
    end
  end

  always_comb begin : comb_d1l_cam_flags
    for (int l = 0; l < int'(LANES); l = l + 1) begin
      d1l_cam_hit_c[l]  = d1k_cam_may_q[l] && (2'(l) == d1k_cam_lane_q) && cam_one_hit_c;
      d1l_cam_conf_c[l] = d1k_cam_may_q[l] && (2'(l) != d1k_cam_lane_q);
    end
  end

  // -------------------------------------------------------------------------
  // 5. Stage D1b: Registered Beat Scheduler + Bank-Centric Direct SRAM Arb
  // -------------------------------------------------------------------------
  logic                               launch_v_c;
  logic                               launch_is_multi_c;
  logic [1:0]                         launch_first_l_c;
  logic [LANES-1:0]                   beat_done_mask_c;
  logic [LANES-1:0]                   d1b_done_next_c;
  logic [LANES-1:0]                   launch_out_v_c;
  logic [LANES-1:0][1:0]              launch_bk_c;
  logic [LANES-1:0]                   launch_mfirst_c;
  logic [LANES-1:0]                   launch_mlast_c;
  logic [LANES-1:0]                   launch_trap_c;
  logic [LANES-1:0]                   launch_l0_hit_c;
  logic [LANES-1:0][L0_PTR_W-1:0]     launch_l0_way_c;

  logic [3:0]                         bank_ce_c;
  logic [3:0]                         bank_we_c;
  logic [3:0]                         bank_rd_en_c;
  logic [3:0][BANK_ADDR_W-1:0]        bank_rd_row_c;
  logic [3:0][BANK_ADDR_W-1:0]        bank_addr_c;
  logic [3:0]                         l0_fill_v_c;
  logic [3:0][5:0]                    l0_fill_tag_c;

  always_comb begin : comb_d1b_sched_and_sram
    logic [LANES-1:0]                 rem_c;
    logic [LANES-1:0]                 pend_any_c;
    logic [LANES-1:0]                 l0_eff_c;
    logic [LANES-1:0][L0_PTR_W-1:0]   l0_way_c;
    logic [LANES-1:0]                 need_sram_c;
    logic [LANES-1:0]                 sgl_sram_c;
    logic [LANES-1:0][TPL_ADDR_W-1:0] l1_tpl_base_c;
    logic [LANES-1:0]                 l1_v_eff_c;
    logic [LANES-1:0][1:0]            l1_cm1_eff_c;
    logic [LANES-1:0]                 l1_is_multi_c;
    logic [LANES-1:0]                 is_sgl_ok_c;
    logic                             fl_is_cam_c;
    logic                             pconf01, pconf02, pconf03, pconf12, pconf13, pconf23;
    logic [LANES-1:0]                 sram_conf_c;
    logic [1:0]                       first_l;
    logic [2:0]                       fl_cnt;
    logic [TPL_ADDR_W-1:0]            fl_base;
    logic [1:0]                       p1, p2;
    logic [3:0]                       lane_ok_c;
    logic [3:0]                       run_take_c;
    logic [LANES-1:0]                 take_mask_c;
    logic [LANES-1:0]                 rem_after_c;
    logic [2:0]                       page_l;
    logic [1:0]                       src_l;
    logic [TPL_ADDR_W-1:0]            mu_addr;

    rem_c       = d1b_rem_c;
    pend_any_c  = d1b_cam_pend_q | d1b_l1_pend_q;
    first_l     = d1b_first_l_c;
    fl_is_cam_c = d1b_cam_hit_q[first_l];
    l0_eff_c    = 4'b0000;
    l0_way_c    = '0;
    page_l      = 3'd0;
    src_l       = 2'd0;
    mu_addr     = '0;

    // Compact L1 tpl_base reconstruction (P1-2 per-entry page!) & registered D1l L0 hit/way
    for (int l = 0; l < int'(LANES); l = l + 1) begin
      page_l           = d1b_l1_page_q[l];
      l1_v_eff_c[l]    = d1b_l0_hit_q[l] || d1b_l1_v_q[l];
      l1_cm1_eff_c[l]  = d1b_l0_hit_q[l] ? 2'd0 : d1b_l1_cm1_q[l];
      l1_is_multi_c[l] = l1_v_eff_c[l] && (l1_cm1_eff_c[l] != 2'd0);
      l1_tpl_base_c[l] = l1_is_multi_c[l] ? TPL_ADDR_W'({page_l, d1b_key_q[l][5:0], 2'b00})
                                          : TPL_ADDR_W'({page_l, d1b_key_q[l]});

      l0_eff_c[l]    = rem_c[l] && !d1b_cam_hit_q[l] && !pend_any_c[l] && d1b_l0_hit_q[l];
      l0_way_c[l]    = d1b_l0_way_q[l];
      need_sram_c[l] = rem_c[l] && !d1b_cam_hit_q[l] && !pend_any_c[l] && l1_v_eff_c[l] && !l0_eff_c[l];
      is_sgl_ok_c[l] = rem_c[l] && !l1_is_multi_c[l] && !d1b_cam_hit_q[l] && !pend_any_c[l];
      sgl_sram_c[l]  = need_sram_c[l] && !l1_is_multi_c[l];
    end

    // Parallel 6-pair same-bank / different-row conflict matrix (purely from d1b_key_q -> 0 CAM dep!)
    pconf01 = (l1_tpl_base_c[0][1:0] == l1_tpl_base_c[1][1:0]) && (l1_tpl_base_c[0][TPL_ADDR_W-1:2] != l1_tpl_base_c[1][TPL_ADDR_W-1:2]);
    pconf02 = (l1_tpl_base_c[0][1:0] == l1_tpl_base_c[2][1:0]) && (l1_tpl_base_c[0][TPL_ADDR_W-1:2] != l1_tpl_base_c[2][TPL_ADDR_W-1:2]);
    pconf03 = (l1_tpl_base_c[0][1:0] == l1_tpl_base_c[3][1:0]) && (l1_tpl_base_c[0][TPL_ADDR_W-1:2] != l1_tpl_base_c[3][TPL_ADDR_W-1:2]);
    pconf12 = (l1_tpl_base_c[1][1:0] == l1_tpl_base_c[2][1:0]) && (l1_tpl_base_c[1][TPL_ADDR_W-1:2] != l1_tpl_base_c[2][TPL_ADDR_W-1:2]);
    pconf13 = (l1_tpl_base_c[1][1:0] == l1_tpl_base_c[3][1:0]) && (l1_tpl_base_c[1][TPL_ADDR_W-1:2] != l1_tpl_base_c[3][TPL_ADDR_W-1:2]);
    pconf23 = (l1_tpl_base_c[2][1:0] == l1_tpl_base_c[3][1:0]) && (l1_tpl_base_c[2][TPL_ADDR_W-1:2] != l1_tpl_base_c[3][TPL_ADDR_W-1:2]);

    sram_conf_c[0] = 1'b0;
    sram_conf_c[1] = sgl_sram_c[1] && (sgl_sram_c[0] && pconf01);
    sram_conf_c[2] = sgl_sram_c[2] && ((sgl_sram_c[0] && pconf02) || (sgl_sram_c[1] && pconf12));
    sram_conf_c[3] = sgl_sram_c[3] && ((sgl_sram_c[0] && pconf03) || (sgl_sram_c[1] && pconf13) || (sgl_sram_c[2] && pconf23));

    fl_cnt  = fl_is_cam_c ? d1b_cam_cnt_q
                          : (l1_v_eff_c[first_l] ? ({1'b0, l1_cm1_eff_c[first_l]} + 3'd1) : 3'd0);
    fl_base = fl_is_cam_c ? d1b_cam_base_q : l1_tpl_base_c[first_l];
    p1      = first_l + 2'd1;
    p2      = first_l + 2'd2;

    // Flat parallel run_take prefix-AND (CAM hits always launch cleanly on single-lane/multi path!)
    lane_ok_c[0] = (|rem_c) && !fl_is_cam_c && !l1_is_multi_c[first_l];
    lane_ok_c[1] = (first_l <= 2'd2) && is_sgl_ok_c[p1] && !sram_conf_c[p1];
    lane_ok_c[2] = (first_l <= 2'd1) && is_sgl_ok_c[p2] && !sram_conf_c[p2];
    lane_ok_c[3] = (first_l == 2'd0) && is_sgl_ok_c[3]  && !sram_conf_c[3];

    run_take_c[0] = lane_ok_c[0];
    run_take_c[1] = lane_ok_c[0] && lane_ok_c[1];
    run_take_c[2] = lane_ok_c[0] && lane_ok_c[1] && lane_ok_c[2];
    run_take_c[3] = lane_ok_c[0] && lane_ok_c[1] && lane_ok_c[2] && lane_ok_c[3];

    launch_v_c        = !flush_i && !cfg_block_c && d1b_active_c && s2_can_accept_c && (|rem_c);
    // Dedicated single-lane path handles BOTH multi-uop L1 AND CAM hits (zero CAM on fast-path!)
    launch_is_multi_c = fl_is_cam_c || l1_is_multi_c[first_l];
    launch_first_l_c  = first_l;
    beat_done_mask_c  = 4'b0000;
    take_mask_c       = 4'b0000;
    launch_out_v_c    = '0;
    launch_bk_c       = '0;
    launch_mfirst_c   = '0;
    launch_mlast_c    = '0;
    launch_trap_c     = '0;
    launch_l0_hit_c   = '0;
    launch_l0_way_c   = '0;
    // Speculative SRAM read enable decoupled from take_mask/sram_conf/L0 -> cuts -2.5 ns off u_macro/CEB!
    // Unselected banks return harmless read data ignored by S2; l0_fill_v_c stays exact (FF-only endpoint).
    bank_rd_en_c      = {4{launch_v_c}};
    bank_rd_row_c     = '0;
    l0_fill_v_c       = 4'b0000;
    l0_fill_tag_c     = '0;

    if (launch_is_multi_c) begin
      beat_done_mask_c[first_l] = 1'b1;
      if (fl_cnt == 3'd0) begin
        // CAM explicit 0-uop trap
        launch_out_v_c[0]  = 1'b1;
        launch_mfirst_c[0] = 1'b1;
        launch_mlast_c[0]  = 1'b1;
        launch_trap_c[0]   = 1'b1;
      end else begin
        for (int u = 0; u < 4; u = u + 1) begin
          if (3'(u) < fl_cnt) begin
            mu_addr                      = fl_base + TPL_ADDR_W'(u);
            launch_out_v_c[u]            = 1'b1;
            launch_bk_c[u]               = mu_addr[1:0];
            launch_mfirst_c[u]           = (u == 0);
            launch_mlast_c[u]            = (3'(u) == (fl_cnt - 3'd1));
            launch_trap_c[u]             = 1'b0;
            bank_rd_row_c[mu_addr[1:0]]  = mu_addr[TPL_ADDR_W-1:2];
`ifdef MOSAIC_D1D2_MUTANT_DROP_UOP
            if ((fl_cnt > 3'd1) && (3'(u) == (fl_cnt - 3'd1))) begin
              launch_out_v_c[u] = 1'b0;
            end
`endif
`ifdef MOSAIC_D1D2_MUTANT_BAD_MBOUND
            if ((fl_cnt > 3'd1) && (u == 0)) begin
              launch_mlast_c[u] = 1'b1;
            end
`endif
          end
        end
      end
    end else begin
      for (int k = 0; k < 4; k = k + 1) begin
        src_l = first_l + 2'(k);
        if (run_take_c[k]) begin
          launch_out_v_c[k]       = 1'b1;
          launch_bk_c[k]          = l1_tpl_base_c[src_l][1:0];
          launch_mfirst_c[k]      = 1'b1;
          launch_mlast_c[k]       = 1'b1;
          launch_trap_c[k]        = !l1_v_eff_c[src_l];
          launch_l0_hit_c[k]      = l0_eff_c[src_l];
          launch_l0_way_c[k]      = l0_way_c[src_l];
          beat_done_mask_c[src_l] = 1'b1;
          take_mask_c[src_l]      = 1'b1;
        end
      end

      // Decoupled fast-path SRAM address & L0-fill row select:
      // Any winning single-uop lane on bank `b` is ALWAYS the lowest `sgl_sram_c[l]` on bank `b`!
      // Removing `take_mask_c`/`run_take_c`/`launch_v_c` from `bank_rd_row_c` cuts -1.5 ns off SRAM A[8:0]!
      for (int b = 0; b < 4; b = b + 1) begin
        if (sgl_sram_c[0] && (l1_tpl_base_c[0][1:0] == 2'(b))) begin
          bank_rd_row_c[b] = l1_tpl_base_c[0][TPL_ADDR_W-1:2];
          l0_fill_tag_c[b] = d1b_key_q[0][7:2];
        end else if (sgl_sram_c[1] && (l1_tpl_base_c[1][1:0] == 2'(b))) begin
          bank_rd_row_c[b] = l1_tpl_base_c[1][TPL_ADDR_W-1:2];
          l0_fill_tag_c[b] = d1b_key_q[1][7:2];
        end else if (sgl_sram_c[2] && (l1_tpl_base_c[2][1:0] == 2'(b))) begin
          bank_rd_row_c[b] = l1_tpl_base_c[2][TPL_ADDR_W-1:2];
          l0_fill_tag_c[b] = d1b_key_q[2][7:2];
        end else begin
          bank_rd_row_c[b] = l1_tpl_base_c[3][TPL_ADDR_W-1:2];
          l0_fill_tag_c[b] = d1b_key_q[3][7:2];
        end

        l0_fill_v_c[b] = launch_v_c && (
            (take_mask_c[0] && need_sram_c[0] && (l1_tpl_base_c[0][1:0] == 2'(b))) ||
            (take_mask_c[1] && need_sram_c[1] && (l1_tpl_base_c[1][1:0] == 2'(b))) ||
            (take_mask_c[2] && need_sram_c[2] && (l1_tpl_base_c[2][1:0] == 2'(b))) ||
            (take_mask_c[3] && need_sram_c[3] && (l1_tpl_base_c[3][1:0] == 2'(b))));
      end
    end

    for (int b = 0; b < 4; b = b + 1) begin
      bank_we_c[b]   = tpl_cfg_we_i && (tpl_cfg_addr_i[1:0] == 2'(b));
      bank_ce_c[b]   = bank_we_c[b] || bank_rd_en_c[b];
      bank_addr_c[b] = bank_we_c[b] ? tpl_cfg_addr_i[TPL_ADDR_W-1:2] : bank_rd_row_c[b];
    end

    d1b_done_next_c = d1b_done_q | beat_done_mask_c;
    rem_after_c     = d1b_valid_q & ~d1b_done_next_c;
    d1b_all_done_c  = (rem_after_c == 4'b0000);
  end

  // -------------------------------------------------------------------------
  // 6. 4-Bank x 512 x 64b Hard SRAM Template Store (`w4_sram_1rw_ics55`)
  // -------------------------------------------------------------------------
  logic [3:0][63:0] bank_rdata_w;

  for (genvar b = 0; b < 4; b = b + 1) begin : g_tpl_bank
    if (HARD_SRAM_EN && (TPL_DEPTH == 2048)) begin : g_hard_512x64
      w4_sram_1rw_ics55 #(
          .DEPTH         (512),
          .DATA_W        (64),
          .USE_HARD_SRAM (1'b1)
      ) u_tpl_sram (
          .clk_i   (clk_i),
          .ce_i    (bank_ce_c[b]),
          .we_i    (bank_we_c[b]),
          .wmask_i (8'hFF),
          .addr_i  (bank_addr_c[b][8:0]),
          .wdata_i (tpl_cfg_wdata_i),
          .rdata_o (bank_rdata_w[b])
      );
    end else begin : g_behav_1rw
      (* ram_style = "block" *) logic [63:0] mem_q [0:BANK_DEPTH-1];
      logic [63:0] rdata_q;

      always_ff @(posedge clk_i) begin : ff_behav_tpl_sram
        if (bank_ce_c[b]) begin
          if (bank_we_c[b]) begin
            mem_q[bank_addr_c[b]] <= tpl_cfg_wdata_i;
          end else begin
            rdata_q <= mem_q[bank_addr_c[b]];
          end
        end
      end

      assign bank_rdata_w[b] = rdata_q;
    end
  end

  // -------------------------------------------------------------------------
  // 7. Stage D1b-rd: Per-Lane L0 + 4:1 SRAM/Hold Mux -> Registered `d2_tpl_q`
  // -------------------------------------------------------------------------
  logic [LANES-1:0][63:0] s2_resolved_tpl_c;
  logic [3:0][63:0]       s2_eff_bank_rdata_c;

  always_comb begin : comb_s2_tpl_mux
    logic [63:0] raw_sram_sel_c;
    logic [63:0] hold_sram_sel_c;
    logic [63:0] sram_sel_c;
    logic [63:0] l0_sel_c;
    logic [1:0]  bk;
    raw_sram_sel_c  = 64'd0;
    hold_sram_sel_c = 64'd0;
    sram_sel_c      = 64'd0;
    l0_sel_c        = 64'd0;
    bk              = 2'd0;

    // P0-4: S2 SRAM output hold register shields stalled read from H1 hard-SRAM write-through!
    for (int b = 0; b < 4; b = b + 1) begin
      s2_eff_bank_rdata_c[b] = s2_sram_hold_v_q ? s2_sram_hold_data_q[b] : bank_rdata_w[b];
    end

    for (int k = 0; k < int'(LANES); k = k + 1) begin
      bk = s2_bk_q[k];
      case (bk)
        2'd0: begin
          raw_sram_sel_c  = bank_rdata_w[0];
          hold_sram_sel_c = s2_sram_hold_data_q[0];
        end
        2'd1: begin
          raw_sram_sel_c  = bank_rdata_w[1];
          hold_sram_sel_c = s2_sram_hold_data_q[1];
        end
        2'd2: begin
          raw_sram_sel_c  = bank_rdata_w[2];
          hold_sram_sel_c = s2_sram_hold_data_q[2];
        end
        default: begin
          raw_sram_sel_c  = bank_rdata_w[3];
          hold_sram_sel_c = s2_sram_hold_data_q[3];
        end
      endcase
      sram_sel_c           = s2_sram_hold_v_q ? hold_sram_sel_c : raw_sram_sel_c;
      l0_sel_c             = l0_data_q[bk][s2_l0_way_q[k]];
      s2_resolved_tpl_c[k] = s2_l0_hit_q[k] ? l0_sel_c : sram_sel_c;
    end
  end

  // Fill-until-full L0 write triggers (0 eviction, 0 thrash!)
  logic [3:0] l0_fill_w0_c;
  logic [3:0] l0_fill_w1_c;
  always_comb begin : comb_l0_fill
    for (int b = 0; b < 4; b = b + 1) begin
      l0_fill_w0_c[b] = !flush_i && !cfg_block_c && s2_advancing_c &&
                        s2_l0_fill_v_q[b] && !l0_valid_q[b][0];
      if (L0_WAYS > 1) begin
        l0_fill_w1_c[b] = !flush_i && !cfg_block_c && s2_advancing_c &&
                          s2_l0_fill_v_q[b] && l0_valid_q[b][0] && !l0_valid_q[b][L0_W1_IDX] &&
                          (l0_tag_q[b][0] != s2_l0_fill_tag_q[b]);
      end else begin
        l0_fill_w1_c[b] = 1'b0;
      end
    end
  end

  // -------------------------------------------------------------------------
  // 8. Sequential Pipeline & L0 Updates
  // -------------------------------------------------------------------------
  always_ff @(posedge clk_i) begin : ff_pipe_data
    // Stage D1k capture (from primary inputs; P0-5 2-entry page table + P1-1 full 15B bytes!)
    if (in_accept_c) begin
      d1k_slot_q     <= slot_id_i;
      d1k_key_q      <= d1k_key_c;
      d1k_bk_oh_q    <= d1k_bk_oh_c;
      d1k_cam_may_q  <= d1k_cam_may_c;
      d1k_cam_lane_q <= d1k_cam_lane_c;
      d1k_pc_hi_a_q  <= in_pc_hi_a_c;
      d1k_pc_hi_b_q  <= in_pc_hi_b_c;
      for (int l = 0; l < int'(LANES); l = l + 1) begin
        d1k_bytes_q[l]     <= in_bytes_i[l][119:0];
        d1k_pc_lo_q[l]     <= {(in_pc_i[l][63:12] != in_pc_hi_a_c), in_pc_i[l][11:0]};
        d1k_len_q[l]       <= in_len_i[l];
        d1k_pred_en_q[l]   <= in_pred_en_i[l];
        d1k_pred_cond_q[l] <= in_pred_cond_i[l];
        d1k_pred_pol_q[l]  <= in_pred_pol_i[l];
        d1k_srat_src0_q[l] <= in_srat_src0_phys_i[l];
        d1k_srat_src1_q[l] <= in_srat_src1_phys_i[l];
        d1k_srat_dst_q[l]  <= in_srat_dst_phys_i[l];
        d1k_bd_slot_q[l]   <= in_bd_slot_i[l];
      end
    end else if (cam_cfg_we_i && d1k_v_q) begin
      // Force full CAM re-check for in-flight D1k bundle after mid-stream CAM update
      d1k_cam_may_q  <= d1k_valid_q;
      d1k_cam_lane_q <= d1k_valid_q[0] ? 2'd0 :
                        (d1k_valid_q[1] ? 2'd1 : (d1k_valid_q[2] ? 2'd2 : 2'd3));
    end

    // Stage D1l -> D1b capture OR D1b background L1 + pending CAM resolution
    if (d1k_advancing_c) begin
      d1b_slot_q      <= d1k_slot_q;
      d1b_key_q       <= d1k_key_q;
      d1b_l1_v_q      <= d1l_l1_v_c;
      d1b_l1_cm1_q    <= d1l_l1_cm1_c;
      d1b_l1_page_q   <= d1l_l1_page_c;
      d1b_l0_way_q    <= d1l_l0_way_c;
      d1b_cam_hit_q   <= d1l_cam_hit_c;
      d1b_cam_base_q  <= cam_one_base_c;
      d1b_cam_cnt_q   <= cam_one_cnt_c;
      d1b_pc_hi_a_q   <= d1k_pc_hi_a_q;
      d1b_pc_hi_b_q   <= d1k_pc_hi_b_q;
      d1b_bytes_q     <= d1k_bytes_q;
      d1b_pc_lo_q     <= d1k_pc_lo_q;
      d1b_len_q       <= d1k_len_q;
      d1b_pred_en_q   <= d1k_pred_en_q;
      d1b_pred_cond_q <= d1k_pred_cond_q;
      d1b_pred_pol_q  <= d1k_pred_pol_q;
      d1b_srat_src0_q <= d1k_srat_src0_q;
      d1b_srat_src1_q <= d1k_srat_src1_q;
      d1b_srat_dst_q  <= d1k_srat_dst_q;
      d1b_bd_slot_q   <= d1k_bd_slot_q;
    end else begin
      if (cam_cfg_we_i || l1_cfg_clear_i) begin
        d1b_cam_hit_q <= 4'b0000;
      end
      for (int l = 0; l < int'(LANES); l = l + 1) begin
        if (d1b_l1_bg_hit_c[l]) begin
          logic [1:0] bbk;
          bbk = d1b_key_q[l][1:0];
          d1b_l1_v_q[l]    <= l1_bk_rd_v_c[bbk];
          d1b_l1_cm1_q[l]  <= l1_bk_rd_cm1_c[bbk];
          d1b_l1_page_q[l] <= l1_bk_rd_page_c[bbk];
        end
      end
      if (d1b_cam_resolving_c) begin
        if (cam_one_hit_c) begin
          d1b_cam_hit_q  <= (4'b0001 << d1b_first_l_c);
          d1b_cam_base_q <= cam_one_base_c;
          d1b_cam_cnt_q  <= cam_one_cnt_c;
        end else begin
          d1b_cam_hit_q[d1b_first_l_c] <= 1'b0;
        end
      end
    end

    // Stage D1b -> S2 capture (lane-align payload ONCE here so D2 has ZERO 4:1 lane muxes!)
    if (launch_v_c) begin
      s2_slot_q        <= d1b_slot_q;
      s2_out_v_q       <= launch_out_v_c;
      s2_bk_q          <= launch_bk_c;
      s2_mfirst_q      <= launch_mfirst_c;
      s2_mlast_q       <= launch_mlast_c;
      s2_trap_q        <= launch_trap_c;
      s2_l0_hit_q      <= launch_l0_hit_c;
      s2_l0_way_q      <= launch_l0_way_c;
      s2_l0_fill_tag_q <= l0_fill_tag_c;
      s2_pc_hi_a_q     <= d1b_pc_hi_a_q;
      s2_pc_hi_b_q     <= d1b_pc_hi_b_q;
      for (int k = 0; k < int'(LANES); k = k + 1) begin
        logic [1:0] sl;
        sl = launch_is_multi_c ? launch_first_l_c : (launch_first_l_c + 2'(k));
        s2_bytes_q[k]     <= d1b_bytes_q[sl];
        s2_pc_lo_q[k]     <= d1b_pc_lo_q[sl];
        s2_len_q[k]       <= d1b_len_q[sl];
        s2_pred_en_q[k]   <= d1b_pred_en_q[sl];
        s2_pred_cond_q[k] <= d1b_pred_cond_q[sl];
        s2_pred_pol_q[k]  <= d1b_pred_pol_q[sl];
        s2_srat_src0_q[k] <= d1b_srat_src0_q[sl];
        s2_srat_src1_q[k] <= d1b_srat_src1_q[sl];
        s2_srat_dst_q[k]  <= d1b_srat_dst_q[sl];
        s2_bd_slot_q[k]   <= d1b_bd_slot_q[sl];
      end
    end

    // P0-4: Capture SRAM read outputs on first stalled cycle of S2 (100% H0 == H1 parity!)
    if (!flush_i && s2_v_q && !d2_can_accept_c && !s2_sram_hold_v_q) begin
      s2_sram_hold_data_q <= bank_rdata_w;
    end

    // Stage S2 -> D2 capture (direct wire copy + resolved 64b template + pre-muxed 11b imm_fd!)
    if (s2_advancing_c && !flush_i) begin
      d2_slot_q      <= s2_slot_q;
      d2_out_v_q     <= s2_out_v_q;
      d2_mfirst_q    <= s2_mfirst_q;
      d2_mlast_q     <= s2_mlast_q;
      d2_trap_q      <= s2_trap_q;
      d2_tpl_q       <= s2_resolved_tpl_c;
      for (int k = 0; k < int'(LANES); k = k + 1) begin
        d2_imm_fd_q[k] <= fmt_desc_q[s2_resolved_tpl_c[k][34 +: FMT_IDX_W]][40:30];
      end
      d2_bytes_q     <= s2_bytes_q;
      d2_pc_hi_a_q   <= s2_pc_hi_a_q;
      d2_pc_hi_b_q   <= s2_pc_hi_b_q;
      d2_pc_lo_q     <= s2_pc_lo_q;
      d2_len_q       <= s2_len_q;
      d2_pred_en_q   <= s2_pred_en_q;
      d2_pred_cond_q <= s2_pred_cond_q;
      d2_pred_pol_q  <= s2_pred_pol_q;
      d2_srat_src0_q <= s2_srat_src0_q;
      d2_srat_src1_q <= s2_srat_src1_q;
      d2_srat_dst_q  <= s2_srat_dst_q;
      d2_bd_slot_q   <= s2_bd_slot_q;
    end

    // Fill-until-full L0 data & tag writes (uses P0-4 held SRAM data when stalled!)
    for (int b = 0; b < 4; b = b + 1) begin
      if (l0_fill_w0_c[b]) begin
        l0_tag_q[b][0]  <= s2_l0_fill_tag_q[b];
        l0_data_q[b][0] <= s2_eff_bank_rdata_c[b];
      end
      if (L0_WAYS > 1) begin
        if (l0_fill_w1_c[b]) begin
          l0_tag_q[b][L0_W1_IDX]  <= s2_l0_fill_tag_q[b];
          l0_data_q[b][L0_W1_IDX] <= s2_eff_bank_rdata_c[b];
        end
      end
    end
  end

  always_ff @(posedge clk_i) begin : ff_pipe_ctrl
    if (!rst_n_i) begin
      d1k_v_q          <= 1'b0;
      d1k_valid_q      <= 4'b0000;
      d1b_v_q          <= 1'b0;
      d1b_valid_q      <= 4'b0000;
      d1b_done_q       <= 4'b0000;
      d1b_cam_pend_q   <= 4'b0000;
      d1b_cam_any_q    <= 1'b0;
      d1b_l1_pend_q    <= 4'b0000;
      d1b_l1_any_q     <= 1'b0;
      d1b_l0_hit_q     <= 4'b0000;
      s2_v_q           <= 1'b0;
      s2_sram_hold_v_q <= 1'b0;
      s2_l0_fill_v_q   <= 4'b0000;
      d2_v_q           <= 1'b0;
      l0_valid_q       <= '0;
    end else begin
      // P0-3: Invalidate L0 on ANY pack/template/format reconfig
      if (l1_cfg_clear_i || l1_cfg_we_i || cam_cfg_we_i || slot_cfg_we_i || fmt_cfg_we_i) begin
        l0_valid_q <= '0;
      end else if (tpl_cfg_we_i) begin
        l0_valid_q[tpl_cfg_addr_i[1:0]] <= '0;
      end else begin
        for (int b = 0; b < 4; b = b + 1) begin
          if (l0_fill_w0_c[b]) begin
            l0_valid_q[b][0] <= 1'b1;
          end
          if (L0_WAYS > 1) begin
            if (l0_fill_w1_c[b]) begin
              l0_valid_q[b][L0_W1_IDX] <= 1'b1;
            end
          end
        end
      end

      if (flush_i) begin
        d1k_v_q          <= 1'b0;
        d1k_valid_q      <= 4'b0000;
        d1b_v_q          <= 1'b0;
        d1b_valid_q      <= 4'b0000;
        d1b_done_q       <= 4'b0000;
        d1b_cam_pend_q   <= 4'b0000;
        d1b_cam_any_q    <= 1'b0;
        d1b_l1_pend_q    <= 4'b0000;
        d1b_l1_any_q     <= 1'b0;
        d1b_l0_hit_q     <= 4'b0000;
        s2_v_q           <= 1'b0;
        s2_sram_hold_v_q <= 1'b0;
        s2_l0_fill_v_q   <= 4'b0000;
        d2_v_q           <= 1'b0;
      end else begin
        // D1k control transitions
        if (in_accept_c) begin
          d1k_v_q     <= 1'b1;
          d1k_valid_q <= in_valid_i;
        end else if (d1k_advancing_c) begin
          d1k_v_q     <= 1'b0;
          d1k_valid_q <= 4'b0000;
        end

        // D1b control transitions (P0-3: re-lookup in-flight D1b entries after pack/tpl reconfig!)
        if (d1k_advancing_c) begin
          d1b_v_q        <= 1'b1;
          d1b_valid_q    <= d1k_valid_q;
          d1b_done_q     <= 4'b0000;
          d1b_cam_pend_q <= d1l_cam_conf_c;
          d1b_cam_any_q  <= |d1l_cam_conf_c;
          d1b_l1_pend_q  <= d1l_l1_conf_c;
          d1b_l1_any_q   <= |d1l_l1_conf_c;
          d1b_l0_hit_q   <= d1l_l0_hit_c;
        end else begin
          if (d1b_v_q && (l1_cfg_clear_i || l1_cfg_we_i)) begin
            d1b_l0_hit_q  <= 4'b0000;
            d1b_l1_pend_q <= d1b_rem_c;
            d1b_l1_any_q  <= |d1b_rem_c;
            if (l1_cfg_clear_i) begin
              d1b_cam_pend_q <= 4'b0000;
              d1b_cam_any_q  <= 1'b0;
            end
          end else if (d1b_v_q && cam_cfg_we_i) begin
            logic [LANES-1:0] next_l1_pend_c;
            next_l1_pend_c = d1b_l1_pend_q | (d1b_rem_c & d1b_l0_hit_q);
            d1b_l0_hit_q   <= 4'b0000;
            d1b_l1_pend_q  <= next_l1_pend_c;
            d1b_l1_any_q   <= |next_l1_pend_c;
            d1b_cam_pend_q <= d1b_rem_c;
            d1b_cam_any_q  <= |d1b_rem_c;
          end else if (d1b_v_q && (tpl_cfg_we_i || slot_cfg_we_i || fmt_cfg_we_i)) begin
            logic [LANES-1:0] next_l1_pend_c;
            next_l1_pend_c = d1b_l1_pend_q | (d1b_rem_c & d1b_l0_hit_q);
            d1b_l0_hit_q   <= 4'b0000;
            d1b_l1_pend_q  <= next_l1_pend_c;
            d1b_l1_any_q   <= |next_l1_pend_c;
          end else begin
            if (d1b_l1_bg_en_c) begin
              logic [LANES-1:0] next_l1_pend_c;
              next_l1_pend_c = d1b_l1_pend_q & ~d1b_l1_bg_hit_c;
              d1b_l1_pend_q <= next_l1_pend_c;
              d1b_l1_any_q  <= |next_l1_pend_c;
            end
            if (d1b_cam_resolving_c) begin
              logic [LANES-1:0] next_cam_pend_c;
              next_cam_pend_c = d1b_cam_pend_q & ~(4'b0001 << d1b_first_l_c);
              d1b_cam_pend_q <= next_cam_pend_c;
              d1b_cam_any_q  <= |next_cam_pend_c;
            end
            if (launch_v_c) begin
              if (d1b_all_done_c) begin
                d1b_v_q        <= 1'b0;
                d1b_done_q     <= 4'b0000;
                d1b_cam_pend_q <= 4'b0000;
                d1b_cam_any_q  <= 1'b0;
                d1b_l1_pend_q  <= 4'b0000;
                d1b_l1_any_q   <= 1'b0;
                d1b_l0_hit_q   <= 4'b0000;
              end else begin
                d1b_done_q     <= d1b_done_next_c;
              end
            end
          end
        end

        // S2 control transitions (P0-3: squash zombie L0 fills on ANY config write; P0-4 hold latch!)
        if (launch_v_c) begin
          s2_v_q           <= 1'b1;
          s2_sram_hold_v_q <= 1'b0;
        end else if (s2_advancing_c) begin
          s2_v_q           <= 1'b0;
          s2_sram_hold_v_q <= 1'b0;
        end else if (s2_v_q && !d2_can_accept_c) begin
          s2_sram_hold_v_q <= 1'b1;
        end

        if (l1_cfg_clear_i || l1_cfg_we_i || cam_cfg_we_i || slot_cfg_we_i || fmt_cfg_we_i) begin
          s2_l0_fill_v_q <= 4'b0000;
        end else if (tpl_cfg_we_i) begin
          s2_l0_fill_v_q[tpl_cfg_addr_i[1:0]] <= 1'b0;
        end else if (launch_v_c) begin
          s2_l0_fill_v_q <= l0_fill_v_c;
        end else if (s2_advancing_c) begin
          s2_l0_fill_v_q <= 4'b0000;
        end

        // D2 control transitions
        if (s2_advancing_c) begin
          d2_v_q <= 1'b1;
        end else if (d2_v_q && out_ready_i) begin
          d2_v_q <= 1'b0;
        end
      end
    end
  end

  // -------------------------------------------------------------------------
  // 9. Stage D2: Full 15-Byte Field Extractors & 112-Bit Uop Emitter (P1-1)
  // -------------------------------------------------------------------------
  function automatic logic [5:0] extract_reg6_64(
      input logic [63:0] raw64,
      input logic [5:0]  pos,
      input logic [1:0]  w_code,
      input logic [1:0]  base_mode,
      input logic        ns_e_override
  );
    logic [36:0] s5;
    logic [20:0] s4;
    logic [12:0] s3;
    logic [8:0]  s2;
    logic [6:0]  s1;
    logic [5:0]  s0;
    logic [4:0]  masked;
    logic [5:0]  reg_out;

    s5 = pos[5] ? {5'd0, raw64[63:32]} : raw64[36:0];
    s4 = pos[4] ? s5[36:16] : s5[20:0];
    s3 = pos[3] ? s4[20:8]  : s4[12:0];
    s2 = pos[2] ? s3[12:4]  : s3[8:0];
    s1 = pos[1] ? s2[8:2]   : s2[6:0];
    s0 = pos[0] ? s1[6:1]   : s1[5:0];

    case (w_code)
      2'd0:    masked = {2'd0, s0[2:0]};
      2'd1:    masked = {1'd0, s0[3:0]};
      default: masked = s0[4:0];
    endcase
    if (ns_e_override) begin
      reg_out = {2'b10, masked[3:0]};
    end else begin
      case (base_mode)
        2'd0:    reg_out = (w_code == 2'd3) ? s0[5:0] : {1'b0, masked[4:0]};
        2'd1:    reg_out = {2'b00, masked[3:0]};
        2'd2:    reg_out = {2'b10, masked[3:0]};
        default: reg_out = {3'b101, masked[2:0]};
      endcase
    end
    return reg_out;
  endfunction

  function automatic logic [31:0] extract_imm32_120(
      input logic [119:0] raw120_in,
      input logic [3:0]   byte_off,
      input logic [2:0]   bit_off,
      input logic [2:0]   w_code,
      input logic         do_sext
  );
    logic [62:0] b8_win;
    logic [38:0] b1_win;
    logic [34:0] bs2;
    logic [32:0] bs1;
    logic [31:0] raw32;
    logic [31:0] out32;
    logic        sign_b;

    // P1-1: Compact 2-level 4:1 byte-aligned window over full 15-byte guest insn + 3b bit shift
    case (byte_off[3:2])
      2'd0:    b8_win = raw120_in[62:0];
      2'd1:    b8_win = raw120_in[94:32];
      2'd2:    b8_win = {7'd0,  raw120_in[119:64]};
      default: b8_win = {39'd0, raw120_in[119:96]};
    endcase

    case (byte_off[1:0])
      2'd0:    b1_win = b8_win[38:0];
      2'd1:    b1_win = b8_win[46:8];
      2'd2:    b1_win = b8_win[54:16];
      default: b1_win = b8_win[62:24];
    endcase

    bs2   = bit_off[2] ? b1_win[38:4] : b1_win[34:0];
    bs1   = bit_off[1] ? bs2[34:2]    : bs2[32:0];
    raw32 = bit_off[0] ? bs1[32:1]    : bs1[31:0];

    case (w_code)
      3'd0:    sign_b = do_sext && raw32[3];
      3'd1:    sign_b = do_sext && raw32[7];
      3'd2:    sign_b = do_sext && raw32[11];
      3'd3:    sign_b = do_sext && raw32[15];
      3'd4:    sign_b = do_sext && raw32[19];
      3'd5:    sign_b = do_sext && raw32[23];
      3'd6:    sign_b = do_sext && raw32[25];
      default: sign_b = 1'b0;
    endcase
    out32[3:0]   = raw32[3:0];
    out32[7:4]   = (w_code >= 3'd1) ? raw32[7:4]   : {4{sign_b}};
    out32[11:8]  = (w_code >= 3'd2) ? raw32[11:8]  : {4{sign_b}};
    out32[15:12] = (w_code >= 3'd3) ? raw32[15:12] : {4{sign_b}};
    out32[19:16] = (w_code >= 3'd4) ? raw32[19:16] : {4{sign_b}};
    out32[23:20] = (w_code >= 3'd5) ? raw32[23:20] : {4{sign_b}};
    out32[25:24] = (w_code >= 3'd6) ? raw32[25:24] : {2{sign_b}};
    out32[31:26] = (w_code == 3'd7) ? raw32[31:26] : {6{sign_b}};
    return out32;
  endfunction

  logic d2_eff_v_c;
  assign d2_eff_v_c    = d2_v_q && !flush_i;
  assign out_slot_id_o = d2_slot_q;

  for (genvar k = 0; k < int'(LANES); k = k + 1) begin : g_d2_lane
    always_comb begin : comb_d2_emit
      logic [119:0] raw_b;
      logic [63:0]  tpl;
      logic [3:0]   ffmt;
      logic [29:0]  fd;
      logic [5:0]   f_rd, f_rs1, f_rs2;
      logic [31:0]  f_imm;
      logic [5:0]   u_rd, u_rs1, u_rs2;
      logic [31:0]  u_imm;
      logic [5:0]   fix_a, fix_b;
      logic [7:0]   fix_imm8;
      logic [111:0] uop;

      raw_b    = d2_bytes_q[k];
      tpl      = d2_tpl_q[k];
      ffmt     = tpl[37:34];
      fd       = fmt_desc_q[ffmt[FMT_IDX_W-1:0]][29:0];
      fix_a    = tpl[45:40];
      fix_b    = tpl[51:46];
      fix_imm8 = tpl[59:52];

      f_rd  = extract_reg6_64(raw_b[63:0], fd[5:0],   fd[7:6],   fd[9:8],   ffmt[3]);
      f_rs1 = extract_reg6_64(raw_b[63:0], fd[15:10], fd[17:16], fd[19:18], ffmt[3]);
      f_rs2 = extract_reg6_64(raw_b[63:0], fd[25:20], fd[27:26], fd[29:28], ffmt[3]);
      f_imm = extract_imm32_120(raw_b, d2_imm_fd_q[k][3:0], d2_imm_fd_q[k][6:4],
                                d2_imm_fd_q[k][9:7], d2_imm_fd_q[k][10] ^ ffmt[2]);

      case (tpl[11:9])
        3'd0:    u_rd = 6'd0;
        3'd1:    u_rd = f_rd;
        3'd2:    u_rd = f_rs1;
        3'd3:    u_rd = fix_a;
        3'd4:    u_rd = {3'b100, d2_srat_dst_q[k]};
        3'd5:    u_rd = fix_b;
        default: u_rd = f_rs2;
      endcase

      case (tpl[14:12])
        3'd0:    u_rs1 = 6'd0;
        3'd1:    u_rs1 = f_rs1;
        3'd2:    u_rs1 = f_rd;
        3'd3:    u_rs1 = fix_a;
        3'd4:    u_rs1 = {3'b100, d2_srat_src0_q[k]};
        3'd5:    u_rs1 = fix_b;
        default: u_rs1 = f_rs2;
      endcase

      case (tpl[17:15])
        3'd0:    u_rs2 = 6'd0;
        3'd1:    u_rs2 = f_rs2;
        3'd2:    u_rs2 = f_rd;
        3'd3:    u_rs2 = fix_a;
        3'd4:    u_rs2 = {3'b100, d2_srat_src1_q[k]};
        3'd5:    u_rs2 = fix_b;
        default: u_rs2 = f_rs1;
      endcase

      // Flat single-level 3-bit immediate select (saves 2 serial mux levels on out_uop_o!)
      case (tpl[20:18])
        3'd0:    u_imm = 32'd0;
        3'd1:    u_imm = f_imm;
        3'd2:    u_imm = {{24{fix_imm8[7]}}, fix_imm8};
        3'd3:    u_imm = {24'd0, fix_imm8};
        3'd4:    u_imm = {{24{fix_imm8[7]}}, fix_imm8};
        3'd5:    u_imm = {f_imm[19:0], 12'd0};
        3'd6:    u_imm = {f_imm[30:0], 1'b0};
        default: u_imm = {f_imm[29:0], 2'b00};
      endcase

      uop = 112'd0;
      if (!d2_trap_q[k]) begin
        uop[2:0]    = tpl[2:0];
        uop[8:3]    = tpl[8:3];
        uop[14:9]   = u_rd;
        uop[20:15]  = u_rs1;
        uop[26:21]  = u_rs2;
        uop[32:27]  = 6'd0;
        uop[33]     = tpl[31];
        uop[35:34]  = tpl[22:21];
        uop[37:36]  = tpl[24:23];
        uop[38]     = tpl[25];
        uop[39]     = tpl[26];
        uop[40]     = tpl[27];
        uop[41]     = tpl[28];
        uop[42]     = tpl[29];
        uop[43]     = tpl[30];
        uop[45:44]  = tpl[39:38];
        uop[46]     = tpl[33];
        uop[47]     = tpl[32];
        uop[51:48]  = d2_pred_cond_q[k];
        uop[52]     = d2_pred_en_q[k];
        uop[53]     = d2_pred_pol_q[k];
        uop[57:54]  = d2_len_q[k];
        uop[61:58]  = tpl[63:60];
        uop[63:62]  = {d2_bd_slot_q[k], 1'b0};
        uop[95:64]  = u_imm;
        uop[111:96] = 16'd0;
      end else begin
        uop[2:0]    = 3'd5;
        uop[57:54]  = d2_len_q[k];
        uop[63:62]  = {d2_bd_slot_q[k], 1'b0};
      end

      out_valid_o[k]  = d2_eff_v_c && d2_out_v_q[k];
      out_uop_o[k]    = uop;
      out_pc_o[k]     = {d2_pc_lo_q[k][12] ? d2_pc_hi_b_q : d2_pc_hi_a_q, d2_pc_lo_q[k][11:0]};
      out_mfirst_o[k] = d2_mfirst_q[k];
      out_mlast_o[k]  = d2_mlast_q[k];
      out_trap_o[k]   = d2_trap_q[k];
    end
  end

endmodule : mosaic_chimera_d1_d2_pipe

`default_nettype wire
`endif // MOSAIC_CHIMERA_D1_D2_PIPE_SV_
