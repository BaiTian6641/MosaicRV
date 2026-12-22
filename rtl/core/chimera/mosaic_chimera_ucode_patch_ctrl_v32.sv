// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Chimera v3.2 -- Unified Programmable Microcode, Pack v3.2 Loader,
// Capability Negotiator, Hardware CRC-32C Verifier & Restartable upc[3:0]
// Sequencer (`rtl/core/chimera/mosaic_chimera_ucode_patch_ctrl_v32.sv`)
// ============================================================================
// Central trust-anchor and microcode sequencer for BOTH Profile A (Nano MCU)
// and Profile B (Omni MPU / Pod):
//   1. Hardware 1-cycle GF(2) Castagnoli CRC-32C verifier (`0x82F6_3B78`)
//      over the universal signed `"CP32"` header (words 0..6 + word 7 lo 4B,
//      write-once before any section payload) and all section config writes
//      (`v32_crc32c_cfg_step`, pre-rewrite raw payload bytes) PLUS exact
//      `hdr.payload_byte_len` length verification preventing truncated loads.
//   2. Load-time capability negotiation:
//        ((req_profile_flags & ~HW_CAP_MASK) & ~opt_fallback_flags) == 0
//      with automatic on-the-fly `SOFT_FP64_BAILOUT` template rewriting via
//      `v32_tpl_uses_fp64()` / `v32_rewrite_tpl_soft_fp64()` and fail-closed
//      rejection via `v32_tpl_illegal_fp64()`, guaranteeing `FP64_INSNS == 0`
//      on Profile A Nano while running hardware FP64 on Profile B Omni from
//      the identical `"CP32"` binary.
//   3. Strict M-mode-only config/command/lock/invalidate (`priv_cur_i == 2'b11`),
//      atomic `patch_locked_q` + permanent `sticky_lock_q` (`P0-CHIM-01`),
//      same-cycle `cfg_valid && xcmd_valid` TOCTOU rejection, post-validate
//      tamper fail-closed, fail-closed `written` bitmap over `TPL_SRAM` with
//      full-range `[start_upc .. uop_cnt_m1]` pre-check before `upc == 0`,
//      and monotonic `patch_epoch_o[7:0]` + 1-cycle `uoc_inv_pulse_o`.
//   4. Restartable `CSR_CHIM_USTATE.upc[3:0]` micro-PC sequencer & exception /
//      IRQ preemption controller with 1-cycle preemption acknowledgement
//      (`<= 8`-cycle bounded ISR entry), idempotent final-uop base-register
//      writeback (`seq_base_wb_en_o`) with zero final-uop IRQ SP-drop race,
//      ISR-safe `resume_pend_q` (armed strictly on `trap_ret_i`), and
//      M/S-only `csr_upc_we_i` privilege & range gating (`0..7`).
//
// Strictly R01 == 0, zero latches, zero `$div/$mod`, Verilator `-Wall` and
// `slang --std 1800-2017 -Werror` clean.
//
// Negative-control formal mutants (NEVER set in shipping builds):
//   - V32_MUTANT_SKIP_CRC          : bypasses CRC-32C check for pack_ready_o
//   - V32_MUTANT_ALLOW_UMODE_PATCH : bypasses M-mode-only config/xcmd/upc gate
//   - V32_MUTANT_DROP_UPC_RESUME   : drops/zeroes saved upc[3:0] on preemption
//   - V32_MUTANT_NO_EPOCH_BUMP     : suppresses patch_epoch bump & uoc_inv_pulse
//   - V32_MUTANT_LOCK_TOCTOU       : permits cfg writes while locked or TOCTOU
// ============================================================================

`ifndef MOSAIC_CHIMERA_UCODE_PATCH_CTRL_V32_SV_
`define MOSAIC_CHIMERA_UCODE_PATCH_CTRL_V32_SV_

`resetall
`default_nettype none

module mosaic_chimera_ucode_patch_ctrl_v32
  import mosaic_chimera_v32_pkg::*;
#(
    parameter bit          PROFILE_NANO = 1'b0,
    parameter logic [31:0] HW_CAP_MASK  = (PROFILE_NANO ? V32_CAP_MASK_NANO : V32_CAP_MASK_OMNI),
    parameter int unsigned TPL_DEPTH    = (PROFILE_NANO ? 512 : 2048),
    parameter int unsigned HOOK_ENTRIES = (PROFILE_NANO ? 16 : 32),
    localparam int unsigned TPL_ADDR_W  = (TPL_DEPTH <= 1) ? 1 : $clog2(TPL_DEPTH),
    localparam int unsigned HOOK_IDX_W  = (HOOK_ENTRIES <= 1) ? 1 : $clog2(HOOK_ENTRIES)
) (
    input  logic                        clk_i,
    input  logic                        rst_n_i,
    input  logic [1:0]                  priv_cur_i,
    input  logic                        macro_inflight_i,

    // Pack / Patch Configuration Write Port
    input  logic                        cfg_valid_i,
    input  logic [4:0]                  cfg_op_i,
    input  logic [10:0]                 cfg_idx_i,
    input  logic [63:0]                 cfg_data_i,
    output logic                        cfg_ready_o,
    output logic                        cfg_reject_o,

    // Pack / Patch Lifecycle Command Port
    input  logic                        xcmd_valid_i,
    input  logic [2:0]                  xcmd_op_i,
    input  logic [63:0]                 xcmd_arg_i,
    output logic                        xcmd_ready_o,
    output logic                        xcmd_ok_o,
    output logic                        xcmd_reject_o,
    output logic [7:0]                  xcmd_fault_code_o,

    // Verified Table Write Fanouts (1-cycle registered pulses after security checks)
    output logic                        out_tier0_we_o,
    output logic [9:0]                  out_tier0_idx_o,
    output logic [15:0]                 out_tier0_wdata_o,

    output logic                        out_tier1_we_o,
    output logic                        out_tier1_hi_o,
    output logic [5:0]                  out_tier1_idx_o,
    output logic [63:0]                 out_tier1_wdata_o,

    output logic                        out_fmt_we_o,
    output logic                        out_fmt_hi_o,
    output logic [3:0]                  out_fmt_idx_o,
    output logic [63:0]                 out_fmt_wdata_o,

    output logic                        out_regmap_we_o,
    output logic [5:0]                  out_regmap_idx_o,
    output logic [7:0]                  out_regmap_wdata_o,

    output logic                        out_len_lut_we_o,
    output logic [9:0]                  out_len_lut_idx_o,
    output logic [7:0]                  out_len_lut_wdata_o,

    output logic                        out_aux_len_we_o,
    output logic [4:0]                  out_aux_len_idx_o,
    output logic [5:0]                  out_aux_len_wdata_o,

    output logic                        out_pfx_lut_we_o,
    output logic [7:0]                  out_pfx_lut_idx_o,
    output logic [7:0]                  out_pfx_lut_wdata_o,

    output logic                        out_tpl_we_o,
    output logic [TPL_ADDR_W-1:0]       out_tpl_addr_o,
    output logic [63:0]                 out_tpl_wdata_o,
    output logic                        out_tpl_rewritten_fp64_o,

    output logic                        out_tag_ic_we_o,
    output logic [3:0]                  out_tag_ic_idx_o,
    output logic [63:0]                 out_tag_ic_wdata_o,

    output logic                        out_hook_we_o,
    output logic [2:0]                  out_hook_word_sel_o,
    output logic [HOOK_IDX_W-1:0]       out_hook_idx_o,
    output logic [63:0]                 out_hook_wdata_o,
    output logic                        out_hook_lock_o,

    output logic                        out_tables_clear_o,

    // Pack / Patch Status & Coherence Outputs
    output logic [2:0]                  pack_state_o,
    output logic                        pack_ready_o,
    output logic                        patch_locked_o,
    output logic                        crc_ok_o,
    output logic [31:0]                 crc32c_live_o,
    output logic [7:0]                  active_pack_id_o,
    output logic [7:0]                  isa_class_flags_o,
    output logic [7:0]                  patch_epoch_o,
    output logic                        uoc_inv_pulse_o,
    output logic [TPL_DEPTH-1:0]        tpl_written_bitmap_o,

    // Restartable upc[3:0] Micro-PC Sequencer & Preemption Interface
    input  logic                        seq_start_i,
    input  logic [TPL_ADDR_W-1:0]       seq_tpl_base_i,
    input  logic [2:0]                  seq_uop_cnt_m1_i,
    input  logic                        seq_is_hook_i,
    input  logic [4:0]                  seq_hook_idx_i,
    input  logic                        seq_step_fire_i,
    input  logic                        irq_pend_i,
    input  logic                        fault_pend_i,
    input  logic                        trap_ret_i,
    input  logic [3:0]                  csr_upc_restore_i,
    input  logic                        csr_upc_we_i,

    output logic                        seq_active_o,
    output logic [3:0]                  seq_upc_o,
    output logic [TPL_ADDR_W-1:0]       seq_tpl_addr_o,
    output logic                        seq_mfirst_o,
    output logic                        seq_mlast_o,
    output logic                        seq_preempt_ack_o,
    output logic                        seq_base_wb_en_o,
    output logic                        seq_is_hook_o,
    output logic [4:0]                  seq_hook_idx_o
);

  // =========================================================================
  // 1. Lifecycle, Header, CRC-32C, Capability & Security Registers
  // =========================================================================
  v32_pack_state_e       pack_state_q;
  logic                  patch_locked_q;   // Active write-lock (set on ACTIVATE or LOCK_PATCH)
  logic                  sticky_lock_q;    // Permanent reset-only lock (blocks INVALIDATE too)
  logic                  crc_ok_q;         // True hardware CRC-32C match result
  logic                  caps_ok_q;        // Capability negotiation pass result
  logic [31:0]           crc32c_q;         // Running inverted Castagnoli CRC-32C state
  logic [7:0]            hdr_written_q;    // Per-word [0..7] write-once header bitmap
  logic                  sec_written_q;    // At least one section payload word written
  logic [27:0]           cfg_write_cnt_q;  // Exact non-header config write counter (P0-UC-4)
  logic                  hook_written_q;   // At least one hook entry written
  logic                  fp64_unhandled_q; // Attempted FP64 template without HW or fallback
  logic                  regmap_bad_q;     // Attempted illegal non-zero-sink reg 0 mapping
  logic [TPL_DEPTH-1:0]  tpl_written_q;

  // Latched "CP32" 64-byte header fields
  logic [31:0]           hdr_magic_q;
  logic [15:0]           hdr_schema_q;
  logic [7:0]            hdr_pack_id_q;
  logic [7:0]            hdr_isa_flags_q;
  logic [31:0]           hdr_req_caps_q;
  logic [31:0]           hdr_opt_fallback_q;
  logic [31:0]           hdr_sec_dir_off_q;
  logic [31:0]           hdr_payload_len_q;
  logic [31:0]           hdr_rsvd_zero_q;
  logic [31:0]           hdr_exp_crc_q;

  // Published active pack metadata & monotonic epoch
  logic [7:0]            active_pack_id_q;
  logic [7:0]            isa_class_flags_q;
  logic [7:0]            patch_epoch_q;
  logic                  uoc_inv_pulse_q;

  // Command/config status pulses
  logic                  cfg_reject_q;
  logic                  xcmd_ok_q;
  logic                  xcmd_reject_q;
  logic [7:0]            xcmd_fault_q;

  // Registered verified table write fanouts
  logic                  out_tier0_we_q;
  logic [9:0]            out_tier0_idx_q;
  logic [15:0]           out_tier0_wdata_q;

  logic                  out_tier1_we_q;
  logic                  out_tier1_hi_q;
  logic [5:0]            out_tier1_idx_q;
  logic [63:0]           out_tier1_wdata_q;

  logic                  out_fmt_we_q;
  logic                  out_fmt_hi_q;
  logic [3:0]            out_fmt_idx_q;
  logic [63:0]           out_fmt_wdata_q;

  logic                  out_regmap_we_q;
  logic [5:0]            out_regmap_idx_q;
  logic [7:0]            out_regmap_wdata_q;

  logic                  out_len_lut_we_q;
  logic [9:0]            out_len_lut_idx_q;
  logic [7:0]            out_len_lut_wdata_q;

  logic                  out_aux_len_we_q;
  logic [4:0]            out_aux_len_idx_q;
  logic [5:0]            out_aux_len_wdata_q;

  logic                  out_pfx_lut_we_q;
  logic [7:0]            out_pfx_lut_idx_q;
  logic [7:0]            out_pfx_lut_wdata_q;

  logic                  out_tpl_we_q;
  logic [TPL_ADDR_W-1:0] out_tpl_addr_q;
  logic [63:0]           out_tpl_wdata_q;
  logic                  out_tpl_rewritten_fp64_q;

  logic                  out_tag_ic_we_q;
  logic [3:0]            out_tag_ic_idx_q;
  logic [63:0]           out_tag_ic_wdata_q;

  logic                  out_hook_we_q;
  logic [2:0]            out_hook_word_sel_q;
  logic [HOOK_IDX_W-1:0] out_hook_idx_q;
  logic [63:0]           out_hook_wdata_q;
  logic                  out_hook_lock_q;

  logic                  out_tables_clear_q;

  // =========================================================================
  // 2. Restartable upc[3:0] Micro-PC Sequencer State
  // =========================================================================
  logic                  seq_active_q;
  logic                  seq_was_resumed_q;
  logic [3:0]            seq_upc_q;
  logic [3:0]            saved_upc_q;
  logic                  resume_pend_q;
  logic [TPL_ADDR_W-1:0] seq_base_q;
  logic [2:0]            seq_cnt_m1_q;
  logic                  seq_is_hook_q;
  logic [4:0]            seq_hook_idx_q;
  logic                  seq_preempt_ack_q;

  // =========================================================================
  // 3. Combinational Trust, CRC-32C, Capability & Soft-FP64 Rewrite Helpers
  // =========================================================================
  logic priv_m_ok_c;
  logic priv_ms_ok_c;
`ifdef V32_MUTANT_ALLOW_UMODE_PATCH
  assign priv_m_ok_c  = 1'b1;
  assign priv_ms_ok_c = 1'b1;
`else
  assign priv_m_ok_c  = (priv_cur_i == V32_PRIV_M);
  assign priv_ms_ok_c = (priv_cur_i == V32_PRIV_M) || (priv_cur_i == V32_PRIV_S);
`endif

  logic busy_quiesce_c;
  assign busy_quiesce_c = macro_inflight_i || seq_active_q;

  logic same_cyc_toctou_c;
  assign same_cyc_toctou_c = cfg_valid_i && xcmd_valid_i;

  v32_cfg_op_e cfg_op_e_c;
  assign cfg_op_e_c = v32_cfg_op_e'(cfg_op_i);

  v32_xcmd_op_e xcmd_op_e_c;
  assign xcmd_op_e_c = v32_xcmd_op_e'(xcmd_op_i);

  // P0-UC-3: Full FP64 detection via v32_tpl_uses_fp64 / v32_tpl_illegal_fp64
  v32_tpl_word_t tpl_raw_c;
  v32_tpl_word_t tpl_rewritten_c;
  logic          tpl_soft_fp64_rewrote_c;
  logic          tpl_fp64_unhandled_c;
  assign tpl_raw_c       = v32_tpl_word_t'(cfg_data_i);
  assign tpl_rewritten_c = v32_rewrite_tpl_soft_fp64(
      tpl_raw_c,
      HW_CAP_MASK[V32_CAP_BIT_FP64],
      hdr_opt_fallback_q[V32_CAP_BIT_FP64]
  );
  assign tpl_soft_fp64_rewrote_c = v32_tpl_uses_fp64(tpl_raw_c) &&
                                   !HW_CAP_MASK[V32_CAP_BIT_FP64] &&
                                   hdr_opt_fallback_q[V32_CAP_BIT_FP64];
  assign tpl_fp64_unhandled_c    = v32_tpl_illegal_fp64(
      tpl_raw_c,
      HW_CAP_MASK[V32_CAP_BIT_FP64],
      hdr_opt_fallback_q[V32_CAP_BIT_FP64]
  );

  v32_regmap_entry_t regmap_in_c;
  logic              regmap_illegal_x0_c;
  assign regmap_in_c         = v32_regmap_entry_t'(cfg_data_i[7:0]);
  assign regmap_illegal_x0_c = !regmap_in_c.mem_spill_slot &&
                               !regmap_in_c.zero_sink &&
                               (regmap_in_c.host_reg == 6'd0);

  // Per-op index bounds (includes V32_TIC_MILLI_BASE = 4'd9)
  logic cfg_op_valid_c;
  logic cfg_idx_in_range_c;
  always_comb begin : comb_cfg_bounds
    cfg_op_valid_c     = (cfg_op_i <= 5'(V32_CFG_HOOK_MILLI));
    cfg_idx_in_range_c = 1'b1;
    unique case (cfg_op_e_c)
      V32_CFG_HDR_WORD:     cfg_idx_in_range_c = (cfg_idx_i[10:3] == 8'd0);
      V32_CFG_TIER0_LUT:    cfg_idx_in_range_c = (cfg_idx_i[10] == 1'b0);
      V32_CFG_TIER1_CAM_LO,
      V32_CFG_TIER1_CAM_HI: cfg_idx_in_range_c = (cfg_idx_i[10:6] == 5'd0);
      V32_CFG_FMT_LO,
      V32_CFG_FMT_HI:       cfg_idx_in_range_c = (cfg_idx_i[10:4] == 7'd0);
      V32_CFG_REG_MAP:      cfg_idx_in_range_c = (cfg_idx_i[10:6] == 5'd0);
      V32_CFG_LEN_LUT:      cfg_idx_in_range_c = (cfg_idx_i[10] == 1'b0);
      V32_CFG_AUX_LEN_TBL:  cfg_idx_in_range_c = (cfg_idx_i[10:5] == 6'd0);
      V32_CFG_PFX_LUT:      cfg_idx_in_range_c = (cfg_idx_i[10:8] == 3'd0);
      V32_CFG_TPL_SRAM:     cfg_idx_in_range_c = ({1'b0, cfg_idx_i} < 12'(TPL_DEPTH));
      V32_CFG_TAG_IC_CSR:   cfg_idx_in_range_c = (cfg_idx_i <= 11'd9);
      V32_CFG_HOOK_LO,
      V32_CFG_HOOK_PC_LO,
      V32_CFG_HOOK_PC_HI,
      V32_CFG_HOOK_CTRL,
      V32_CFG_HOOK_MILLI:   cfg_idx_in_range_c = ({1'b0, cfg_idx_i} < 12'(HOOK_ENTRIES));
      default:              cfg_idx_in_range_c = 1'b0;
    endcase
  end

  // P0-UC-4: Header words 0..7 are strictly write-once BEFORE any section payload;
  // all section payload writes require hdr_written_q == 8'hFF first so
  // opt_fallback_flags is locked before TPL_SRAM Soft-FP64 rewriting.
  logic cfg_hdr_order_ok_c;
  assign cfg_hdr_order_ok_c = (cfg_op_e_c == V32_CFG_HDR_WORD)
      ? (!sec_written_q && !hdr_written_q[cfg_idx_i[2:0]])
      : (hdr_written_q == 8'hFF);

  // Reject illegal REG_MAP x0 aliasing and unhandled FP64 templates immediately
  logic cfg_sem_ok_c;
  assign cfg_sem_ok_c = !((cfg_op_e_c == V32_CFG_REG_MAP) && regmap_illegal_x0_c) &&
                        !((cfg_op_e_c == V32_CFG_TPL_SRAM) && tpl_fp64_unhandled_c);

  logic cfg_accept_c;
`ifdef V32_MUTANT_LOCK_TOCTOU
  // NEGATIVE CONTROL: allows writes while locked or racing xcmd_valid_i
  assign cfg_accept_c = priv_m_ok_c && cfg_valid_i && !busy_quiesce_c &&
                        cfg_op_valid_c && cfg_idx_in_range_c &&
                        cfg_hdr_order_ok_c && cfg_sem_ok_c;
`else
  assign cfg_accept_c = priv_m_ok_c && cfg_valid_i && !same_cyc_toctou_c &&
                        !patch_locked_q && !sticky_lock_q && !busy_quiesce_c &&
                        (pack_state_q == V32_PACK_STAGED) &&
                        cfg_op_valid_c && cfg_idx_in_range_c &&
                        cfg_hdr_order_ok_c && cfg_sem_ok_c;
`endif

  // Validate predicates (pure combinational, zero $div/$mod)
  // Matches pack_v32_compiler.py: payload_byte_len = 64 + 128 + 16*N when sec_dir_off==64,
  // or 64 + 16*N when sec_dir_off==0 (compact direct streams).
  logic [31:0] exp_payload_len_c;
  assign exp_payload_len_c = (hdr_sec_dir_off_q == 32'd64)
      ? (32'd192 + {cfg_write_cnt_q, 4'b0000})
      : (32'd64  + {cfg_write_cnt_q, 4'b0000});

  logic val_len_ok_c;
  assign val_len_ok_c = ((hdr_sec_dir_off_q == 32'd64) || (hdr_sec_dir_off_q == 32'd0)) &&
                        (hdr_payload_len_q == exp_payload_len_c);

  logic val_hdr_ok_c;
  logic val_pack_id_ok_c;
  logic val_caps_ok_c;
  logic val_crc_actual_c;
  logic val_crc_gate_c;

  assign val_hdr_ok_c     = (hdr_written_q == 8'hFF) && sec_written_q &&
                            (hdr_magic_q == V32_PACK_MAGIC) &&
                            (hdr_schema_q == V32_SCHEMA_VER) &&
                            (hdr_rsvd_zero_q == 32'd0) &&
                            val_len_ok_c;

  assign val_pack_id_ok_c = ((hdr_pack_id_q >= 8'd1) && (hdr_pack_id_q <= V32_PACK_ID_MAX_VALID)) ||
                            ((hdr_pack_id_q == V32_PACK_ID_NATIVE) &&
                             hdr_req_caps_q[V32_CAP_BIT_HOOK_PATCH] && hook_written_q);

  assign val_caps_ok_c    = (((hdr_req_caps_q & ~HW_CAP_MASK) & ~hdr_opt_fallback_q) == 32'd0) &&
                            !fp64_unhandled_q && !regmap_bad_q;

  assign val_crc_actual_c = ((~crc32c_q) == hdr_exp_crc_q);

`ifdef V32_MUTANT_SKIP_CRC
  // NEGATIVE CONTROL: skips CRC-32C validation check
  assign val_crc_gate_c = 1'b1;
`else
  assign val_crc_gate_c = val_crc_actual_c;
`endif

  // =========================================================================
  // 4. Ready & Active Pack Outputs (Strictly Gated by CRC + Lock + Written)
  // =========================================================================
  assign cfg_ready_o          = !busy_quiesce_c;
  assign xcmd_ready_o         = !busy_quiesce_c;
  assign cfg_reject_o         = cfg_reject_q;
  assign xcmd_ok_o            = xcmd_ok_q;
  assign xcmd_reject_o        = xcmd_reject_q;
  assign xcmd_fault_code_o    = xcmd_fault_q;

  assign pack_state_o         = pack_state_q;
  assign patch_locked_o       = patch_locked_q || sticky_lock_q;
  assign crc_ok_o             = crc_ok_q;
  assign crc32c_live_o        = ~crc32c_q;
  assign active_pack_id_o     = active_pack_id_q;
  assign isa_class_flags_o    = isa_class_flags_q;
  assign patch_epoch_o        = patch_epoch_q;
  assign uoc_inv_pulse_o      = uoc_inv_pulse_q;
  assign tpl_written_bitmap_o = tpl_written_q;

`ifdef V32_MUTANT_SKIP_CRC
  assign pack_ready_o = (pack_state_q == V32_PACK_ACTIVE) &&
                        caps_ok_q && patch_locked_q && sec_written_q;
`else
  assign pack_ready_o = (pack_state_q == V32_PACK_ACTIVE) &&
                        crc_ok_q && caps_ok_q && patch_locked_q && sec_written_q;
`endif

  // Fanout outputs
  assign out_tier0_we_o           = out_tier0_we_q;
  assign out_tier0_idx_o          = out_tier0_idx_q;
  assign out_tier0_wdata_o        = out_tier0_wdata_q;
  assign out_tier1_we_o           = out_tier1_we_q;
  assign out_tier1_hi_o           = out_tier1_hi_q;
  assign out_tier1_idx_o          = out_tier1_idx_q;
  assign out_tier1_wdata_o        = out_tier1_wdata_q;
  assign out_fmt_we_o             = out_fmt_we_q;
  assign out_fmt_hi_o             = out_fmt_hi_q;
  assign out_fmt_idx_o            = out_fmt_idx_q;
  assign out_fmt_wdata_o          = out_fmt_wdata_q;
  assign out_regmap_we_o          = out_regmap_we_q;
  assign out_regmap_idx_o         = out_regmap_idx_q;
  assign out_regmap_wdata_o       = out_regmap_wdata_q;
  assign out_len_lut_we_o         = out_len_lut_we_q;
  assign out_len_lut_idx_o        = out_len_lut_idx_q;
  assign out_len_lut_wdata_o      = out_len_lut_wdata_q;
  assign out_aux_len_we_o         = out_aux_len_we_q;
  assign out_aux_len_idx_o        = out_aux_len_idx_q;
  assign out_aux_len_wdata_o      = out_aux_len_wdata_q;
  assign out_pfx_lut_we_o         = out_pfx_lut_we_q;
  assign out_pfx_lut_idx_o        = out_pfx_lut_idx_q;
  assign out_pfx_lut_wdata_o      = out_pfx_lut_wdata_q;
  assign out_tpl_we_o             = out_tpl_we_q;
  assign out_tpl_addr_o           = out_tpl_addr_q;
  assign out_tpl_wdata_o          = out_tpl_wdata_q;
  assign out_tpl_rewritten_fp64_o = out_tpl_rewritten_fp64_q;
  assign out_tag_ic_we_o          = out_tag_ic_we_q;
  assign out_tag_ic_idx_o         = out_tag_ic_idx_q;
  assign out_tag_ic_wdata_o       = out_tag_ic_wdata_q;
  assign out_hook_we_o            = out_hook_we_q;
  assign out_hook_word_sel_o      = out_hook_word_sel_q;
  assign out_hook_idx_o           = out_hook_idx_q;
  assign out_hook_wdata_o         = out_hook_wdata_q;
  assign out_hook_lock_o          = out_hook_lock_q;
  assign out_tables_clear_o       = out_tables_clear_q;

  // =========================================================================
  // 5. Sequencer Full-Range Pre-Check & Fail-Closed Written Checks (P0-UC-2)
  // =========================================================================
  logic [3:0]          start_upc_c;
  logic                start_range_ok_c;
  logic                xcmd_inv_fire_c;
  logic                seq_can_start_c;

  logic [TPL_ADDR_W:0] cur_addr_ext_c;
  logic                cur_addr_ok_c;
  logic                cur_tpl_written_c;
  logic                seq_step_valid_c;

`ifdef V32_MUTANT_LOCK_TOCTOU
  assign xcmd_inv_fire_c = xcmd_valid_i && priv_m_ok_c && !busy_quiesce_c &&
                           !sticky_lock_q && (xcmd_op_e_c == V32_XCMD_INVALIDATE);
`else
  assign xcmd_inv_fire_c = xcmd_valid_i && priv_m_ok_c && !same_cyc_toctou_c &&
                           !busy_quiesce_c && !sticky_lock_q &&
                           (xcmd_op_e_c == V32_XCMD_INVALIDATE);
`endif

  assign start_upc_c = resume_pend_q ? saved_upc_q : 4'd0;

  // P0-UC-2 / P0-A3: Verify zero wraparound (base + cnt_m1 < TPL_DEPTH) AND
  // every remaining slot k in [start_upc_c .. seq_uop_cnt_m1_i] is written
  // BEFORE issuing upc==0 (never partially retire uops then fail mid-macro!).
  always_comb begin : comb_start_range_ok
    logic [TPL_ADDR_W:0] end_ext_v;
    logic [TPL_ADDR_W:0] idx_k_v;
    end_ext_v        = {1'b0, seq_tpl_base_i} + {{(TPL_ADDR_W + 1 - 3){1'b0}}, seq_uop_cnt_m1_i};
    idx_k_v          = '0;
    start_range_ok_c = (start_upc_c <= {1'b0, seq_uop_cnt_m1_i}) &&
                       (end_ext_v < (TPL_ADDR_W + 1)'(TPL_DEPTH));
    for (int unsigned k = 0; k < 8; k = k + 1) begin
      idx_k_v = {1'b0, seq_tpl_base_i} + (TPL_ADDR_W + 1)'(k);
      if ((k >= int'(start_upc_c)) && (k <= int'(seq_uop_cnt_m1_i))) begin
        if ((idx_k_v >= (TPL_ADDR_W + 1)'(TPL_DEPTH)) ||
            !tpl_written_q[idx_k_v[TPL_ADDR_W-1:0]]) begin
          start_range_ok_c = 1'b0;
        end
      end
    end
  end

  assign seq_can_start_c   = seq_start_i && !seq_active_q && pack_ready_o &&
                             start_range_ok_c && !irq_pend_i && !fault_pend_i &&
                             !xcmd_inv_fire_c;

  assign cur_addr_ext_c    = {1'b0, seq_base_q} + {{(TPL_ADDR_W + 1 - 4){1'b0}}, seq_upc_q};
  assign cur_addr_ok_c     = (seq_upc_q <= {1'b0, seq_cnt_m1_q}) &&
                             (cur_addr_ext_c < (TPL_ADDR_W + 1)'(TPL_DEPTH));
  assign cur_tpl_written_c = cur_addr_ok_c &&
                             tpl_written_q[cur_addr_ext_c[TPL_ADDR_W-1:0]];
  assign seq_step_valid_c  = seq_active_q && pack_ready_o && cur_tpl_written_c;

  assign seq_active_o      = seq_step_valid_c;
  assign seq_upc_o         = seq_active_q ? seq_upc_q : saved_upc_q;
  assign seq_tpl_addr_o    = cur_addr_ok_c ? cur_addr_ext_c[TPL_ADDR_W-1:0] : '0;
  assign seq_mfirst_o      = seq_step_valid_c && (seq_upc_q == 4'd0);
  assign seq_mlast_o       = seq_step_valid_c && (seq_upc_q == {1'b0, seq_cnt_m1_q});
  assign seq_preempt_ack_o = seq_preempt_ack_q;
  // Idempotent base-register writeback rule: commit base update ONLY on final
  // non-faulting, non-preempted micro-op (paired with final-uop IRQ preempt
  // below so SP writeback can NEVER be dropped!).
  assign seq_base_wb_en_o  = seq_mlast_o && !irq_pend_i && !fault_pend_i;
  assign seq_is_hook_o     = seq_is_hook_q;
  assign seq_hook_idx_o    = seq_hook_idx_q;

  // =========================================================================
  // 6. Main Sequential Pack Lifecycle, Config Fanout & Sequencer State Machine
  // =========================================================================
  always_ff @(posedge clk_i) begin : ff_patch_ctrl_main
    if (!rst_n_i) begin
      pack_state_q             <= V32_PACK_EMPTY;
      patch_locked_q           <= 1'b0;
      sticky_lock_q            <= 1'b0;
      crc_ok_q                 <= 1'b0;
      caps_ok_q                <= 1'b0;
      crc32c_q                 <= V32_CRC32C_INIT;
      hdr_written_q            <= 8'd0;
      sec_written_q            <= 1'b0;
      cfg_write_cnt_q          <= 28'd0;
      hook_written_q           <= 1'b0;
      fp64_unhandled_q         <= 1'b0;
      regmap_bad_q             <= 1'b0;
      tpl_written_q            <= '0;

      hdr_magic_q              <= 32'd0;
      hdr_schema_q             <= 16'd0;
      hdr_pack_id_q            <= 8'd0;
      hdr_isa_flags_q          <= 8'd0;
      hdr_req_caps_q           <= 32'd0;
      hdr_opt_fallback_q       <= 32'd0;
      hdr_sec_dir_off_q        <= 32'd0;
      hdr_payload_len_q        <= 32'd0;
      hdr_rsvd_zero_q          <= 32'd0;
      hdr_exp_crc_q            <= 32'd0;

      active_pack_id_q         <= 8'd0;
      isa_class_flags_q        <= 8'd0;
      patch_epoch_q            <= 8'd0;
      uoc_inv_pulse_q          <= 1'b0;

      cfg_reject_q             <= 1'b0;
      xcmd_ok_q                <= 1'b0;
      xcmd_reject_q            <= 1'b0;
      xcmd_fault_q             <= V32_FAULT_NONE;

      out_tier0_we_q           <= 1'b0;
      out_tier0_idx_q          <= 10'd0;
      out_tier0_wdata_q        <= 16'd0;
      out_tier1_we_q           <= 1'b0;
      out_tier1_hi_q           <= 1'b0;
      out_tier1_idx_q          <= 6'd0;
      out_tier1_wdata_q        <= 64'd0;
      out_fmt_we_q             <= 1'b0;
      out_fmt_hi_q             <= 1'b0;
      out_fmt_idx_q            <= 4'd0;
      out_fmt_wdata_q          <= 64'd0;
      out_regmap_we_q          <= 1'b0;
      out_regmap_idx_q         <= 6'd0;
      out_regmap_wdata_q       <= 8'd0;
      out_len_lut_we_q         <= 1'b0;
      out_len_lut_idx_q        <= 10'd0;
      out_len_lut_wdata_q      <= 8'd0;
      out_aux_len_we_q         <= 1'b0;
      out_aux_len_idx_q        <= 5'd0;
      out_aux_len_wdata_q      <= 6'd0;
      out_pfx_lut_we_q         <= 1'b0;
      out_pfx_lut_idx_q        <= 8'd0;
      out_pfx_lut_wdata_q      <= 8'd0;
      out_tpl_we_q             <= 1'b0;
      out_tpl_addr_q           <= '0;
      out_tpl_wdata_q          <= 64'd0;
      out_tpl_rewritten_fp64_q <= 1'b0;
      out_tag_ic_we_q          <= 1'b0;
      out_tag_ic_idx_q         <= 4'd0;
      out_tag_ic_wdata_q       <= 64'd0;
      out_hook_we_q            <= 1'b0;
      out_hook_word_sel_q      <= 3'd0;
      out_hook_idx_q           <= '0;
      out_hook_wdata_q         <= 64'd0;
      out_hook_lock_q          <= 1'b0;
      out_tables_clear_q       <= 1'b0;

      seq_active_q             <= 1'b0;
      seq_was_resumed_q        <= 1'b0;
      seq_upc_q                <= 4'd0;
      saved_upc_q              <= 4'd0;
      resume_pend_q            <= 1'b0;
      seq_base_q               <= '0;
      seq_cnt_m1_q             <= 3'd0;
      seq_is_hook_q            <= 1'b0;
      seq_hook_idx_q           <= 5'd0;
      seq_preempt_ack_q        <= 1'b0;
    end else begin
      // Single-cycle pulse defaults
      cfg_reject_q             <= 1'b0;
      xcmd_ok_q                <= 1'b0;
      xcmd_reject_q            <= 1'b0;
      xcmd_fault_q             <= V32_FAULT_NONE;
      uoc_inv_pulse_q          <= 1'b0;
      out_tier0_we_q           <= 1'b0;
      out_tier1_we_q           <= 1'b0;
      out_fmt_we_q             <= 1'b0;
      out_regmap_we_q          <= 1'b0;
      out_len_lut_we_q         <= 1'b0;
      out_aux_len_we_q         <= 1'b0;
      out_pfx_lut_we_q         <= 1'b0;
      out_tpl_we_q             <= 1'b0;
      out_tpl_rewritten_fp64_q <= 1'b0;
      out_tag_ic_we_q          <= 1'b0;
      out_hook_we_q            <= 1'b0;
      out_hook_lock_q          <= 1'b0;
      out_tables_clear_q       <= 1'b0;
      seq_preempt_ack_q        <= 1'b0;

      // ------------------------------------------------ Config Write Path
      if (cfg_valid_i) begin
        if (!cfg_accept_c) begin
          cfg_reject_q <= 1'b1;
          // M-mode semantic violation inside STAGED poisons validation fail-closed
          if (priv_m_ok_c && (pack_state_q == V32_PACK_STAGED) && !same_cyc_toctou_c &&
              !patch_locked_q && !sticky_lock_q) begin
            if ((cfg_op_e_c == V32_CFG_REG_MAP) && regmap_illegal_x0_c) begin
              regmap_bad_q <= 1'b1;
            end
            if ((cfg_op_e_c == V32_CFG_TPL_SRAM) && tpl_fp64_unhandled_c) begin
              fp64_unhandled_q <= 1'b1;
            end
          end else if (priv_m_ok_c && (pack_state_q == V32_PACK_VALIDATED) &&
                       !patch_locked_q && !sticky_lock_q) begin
            // P0-A4: Post-validate M-mode write attempt clears validation fail-closed
            pack_state_q       <= V32_PACK_EMPTY;
            crc_ok_q           <= 1'b0;
            caps_ok_q          <= 1'b0;
            hdr_written_q      <= 8'd0;
            sec_written_q      <= 1'b0;
            cfg_write_cnt_q    <= 28'd0;
            tpl_written_q      <= '0;
            out_tables_clear_q <= 1'b1;
          end
        end else begin
          unique case (cfg_op_e_c)
            V32_CFG_HDR_WORD: begin
              hdr_written_q[cfg_idx_i[2:0]] <= 1'b1;
              unique case (cfg_idx_i[2:0])
                3'd0: begin
                  hdr_magic_q     <= cfg_data_i[31:0];
                  hdr_schema_q    <= cfg_data_i[47:32];
                  hdr_pack_id_q   <= cfg_data_i[55:48];
                  hdr_isa_flags_q <= cfg_data_i[63:56];
                  crc32c_q        <= v32_crc32c_word64(crc32c_q, cfg_data_i);
                end
                3'd1: begin
                  hdr_req_caps_q     <= cfg_data_i[31:0];
                  hdr_opt_fallback_q <= cfg_data_i[63:32];
                  crc32c_q           <= v32_crc32c_word64(crc32c_q, cfg_data_i);
                end
                3'd2: begin
                  hdr_sec_dir_off_q <= cfg_data_i[31:0];
                  hdr_payload_len_q <= cfg_data_i[63:32];
                  crc32c_q          <= v32_crc32c_word64(crc32c_q, cfg_data_i);
                end
                3'd3, 3'd4, 3'd5, 3'd6: begin
                  crc32c_q <= v32_crc32c_word64(crc32c_q, cfg_data_i);
                end
                3'd7: begin
                  hdr_rsvd_zero_q <= cfg_data_i[31:0];
                  hdr_exp_crc_q   <= cfg_data_i[63:32];
                  crc32c_q        <= v32_crc32c_word32(crc32c_q, cfg_data_i[31:0]);
                end
              endcase
            end

            V32_CFG_TIER0_LUT: begin
              crc32c_q          <= v32_crc32c_cfg_step(crc32c_q, cfg_op_i, cfg_idx_i, cfg_data_i);
              sec_written_q     <= 1'b1;
              cfg_write_cnt_q   <= cfg_write_cnt_q + 28'd1;
              out_tier0_we_q    <= 1'b1;
              out_tier0_idx_q   <= cfg_idx_i[9:0];
              out_tier0_wdata_q <= cfg_data_i[15:0];
            end

            V32_CFG_TIER1_CAM_LO, V32_CFG_TIER1_CAM_HI: begin
              crc32c_q          <= v32_crc32c_cfg_step(crc32c_q, cfg_op_i, cfg_idx_i, cfg_data_i);
              sec_written_q     <= 1'b1;
              cfg_write_cnt_q   <= cfg_write_cnt_q + 28'd1;
              out_tier1_we_q    <= 1'b1;
              out_tier1_hi_q    <= (cfg_op_e_c == V32_CFG_TIER1_CAM_HI);
              out_tier1_idx_q   <= cfg_idx_i[5:0];
              out_tier1_wdata_q <= cfg_data_i;
            end

            V32_CFG_FMT_LO, V32_CFG_FMT_HI: begin
              crc32c_q        <= v32_crc32c_cfg_step(crc32c_q, cfg_op_i, cfg_idx_i, cfg_data_i);
              sec_written_q   <= 1'b1;
              cfg_write_cnt_q <= cfg_write_cnt_q + 28'd1;
              out_fmt_we_q    <= 1'b1;
              out_fmt_hi_q    <= (cfg_op_e_c == V32_CFG_FMT_HI);
              out_fmt_idx_q   <= cfg_idx_i[3:0];
              out_fmt_wdata_q <= cfg_data_i;
            end

            V32_CFG_REG_MAP: begin
              crc32c_q           <= v32_crc32c_cfg_step(crc32c_q, cfg_op_i, cfg_idx_i, cfg_data_i);
              sec_written_q      <= 1'b1;
              cfg_write_cnt_q    <= cfg_write_cnt_q + 28'd1;
              out_regmap_we_q    <= 1'b1;
              out_regmap_idx_q   <= cfg_idx_i[5:0];
              out_regmap_wdata_q <= cfg_data_i[7:0];
            end

            V32_CFG_LEN_LUT: begin
              crc32c_q            <= v32_crc32c_cfg_step(crc32c_q, cfg_op_i, cfg_idx_i, cfg_data_i);
              sec_written_q       <= 1'b1;
              cfg_write_cnt_q     <= cfg_write_cnt_q + 28'd1;
              out_len_lut_we_q    <= 1'b1;
              out_len_lut_idx_q   <= cfg_idx_i[9:0];
              out_len_lut_wdata_q <= cfg_data_i[7:0];
            end

            V32_CFG_AUX_LEN_TBL: begin
              crc32c_q            <= v32_crc32c_cfg_step(crc32c_q, cfg_op_i, cfg_idx_i, cfg_data_i);
              sec_written_q       <= 1'b1;
              cfg_write_cnt_q     <= cfg_write_cnt_q + 28'd1;
              out_aux_len_we_q    <= 1'b1;
              out_aux_len_idx_q   <= cfg_idx_i[4:0];
              out_aux_len_wdata_q <= cfg_data_i[5:0];
            end

            V32_CFG_PFX_LUT: begin
              crc32c_q            <= v32_crc32c_cfg_step(crc32c_q, cfg_op_i, cfg_idx_i, cfg_data_i);
              sec_written_q       <= 1'b1;
              cfg_write_cnt_q     <= cfg_write_cnt_q + 28'd1;
              out_pfx_lut_we_q    <= 1'b1;
              out_pfx_lut_idx_q   <= cfg_idx_i[7:0];
              out_pfx_lut_wdata_q <= cfg_data_i[7:0];
            end

            V32_CFG_TPL_SRAM: begin
              // Hash raw pre-rewrite template bytes so CRC-32C matches universally on Nano & Omni
              crc32c_q                                 <= v32_crc32c_cfg_step(crc32c_q, cfg_op_i, cfg_idx_i, cfg_data_i);
              sec_written_q                            <= 1'b1;
              cfg_write_cnt_q                          <= cfg_write_cnt_q + 28'd1;
              tpl_written_q[cfg_idx_i[TPL_ADDR_W-1:0]] <= 1'b1;
              out_tpl_we_q                             <= 1'b1;
              out_tpl_addr_q                           <= cfg_idx_i[TPL_ADDR_W-1:0];
              out_tpl_wdata_q                          <= 64'(tpl_rewritten_c);
              out_tpl_rewritten_fp64_q                 <= tpl_soft_fp64_rewrote_c;
            end

            V32_CFG_TAG_IC_CSR: begin
              crc32c_q           <= v32_crc32c_cfg_step(crc32c_q, cfg_op_i, cfg_idx_i, cfg_data_i);
              sec_written_q      <= 1'b1;
              cfg_write_cnt_q    <= cfg_write_cnt_q + 28'd1;
              out_tag_ic_we_q    <= 1'b1;
              out_tag_ic_idx_q   <= cfg_idx_i[3:0];
              out_tag_ic_wdata_q <= cfg_data_i;
            end

            V32_CFG_HOOK_LO, V32_CFG_HOOK_PC_LO, V32_CFG_HOOK_PC_HI,
            V32_CFG_HOOK_CTRL, V32_CFG_HOOK_MILLI: begin
              crc32c_q            <= v32_crc32c_cfg_step(crc32c_q, cfg_op_i, cfg_idx_i, cfg_data_i);
              sec_written_q       <= 1'b1;
              cfg_write_cnt_q     <= cfg_write_cnt_q + 28'd1;
              hook_written_q      <= 1'b1;
              out_hook_we_q       <= 1'b1;
              out_hook_word_sel_q <= 3'(cfg_op_i - 5'(V32_CFG_HOOK_LO));
              out_hook_idx_q      <= cfg_idx_i[HOOK_IDX_W-1:0];
              out_hook_wdata_q    <= cfg_data_i;
            end

            default: ;
          endcase
        end
      end

      // --------------------------------------------- Lifecycle XCMD Path
      if (xcmd_valid_i) begin
        if (!priv_m_ok_c) begin
          xcmd_reject_q <= 1'b1;
          xcmd_fault_q  <= V32_FAULT_PRIV_DENIED;
`ifndef V32_MUTANT_LOCK_TOCTOU
        end else if (same_cyc_toctou_c) begin
          xcmd_reject_q <= 1'b1;
          xcmd_fault_q  <= V32_FAULT_INTEGRITY_TOCTOU;
`endif
        end else if (busy_quiesce_c && (xcmd_op_e_c != V32_XCMD_QUERY)) begin
          xcmd_reject_q <= 1'b1;
          xcmd_fault_q  <= V32_FAULT_BAD_STATE;
        end else begin
          unique case (xcmd_op_e_c)
            V32_XCMD_QUERY: begin
              xcmd_ok_q <= 1'b1;
            end

            V32_XCMD_STAGE: begin
              if (sticky_lock_q || patch_locked_q) begin
                xcmd_reject_q <= 1'b1;
                xcmd_fault_q  <= V32_FAULT_LOCKED;
              end else if (pack_state_q == V32_PACK_ACTIVE) begin
                xcmd_reject_q <= 1'b1;
                xcmd_fault_q  <= V32_FAULT_BAD_STATE;
              end else begin
                pack_state_q       <= V32_PACK_STAGED;
                crc_ok_q           <= 1'b0;
                caps_ok_q          <= 1'b0;
                crc32c_q           <= V32_CRC32C_INIT;
                hdr_written_q      <= 8'd0;
                sec_written_q      <= 1'b0;
                cfg_write_cnt_q    <= 28'd0;
                hook_written_q     <= 1'b0;
                fp64_unhandled_q   <= 1'b0;
                regmap_bad_q       <= 1'b0;
                tpl_written_q      <= '0;
                saved_upc_q        <= 4'd0;
                resume_pend_q      <= 1'b0;
                out_tables_clear_q <= 1'b1;
                xcmd_ok_q          <= 1'b1;
              end
            end

            V32_XCMD_VALIDATE: begin
              if (sticky_lock_q || patch_locked_q) begin
                xcmd_reject_q <= 1'b1;
                xcmd_fault_q  <= V32_FAULT_LOCKED;
              end else if (pack_state_q != V32_PACK_STAGED) begin
                xcmd_reject_q <= 1'b1;
                xcmd_fault_q  <= V32_FAULT_BAD_STATE;
              end else if (!val_hdr_ok_c || !val_pack_id_ok_c) begin
                pack_state_q       <= V32_PACK_EMPTY;
                crc_ok_q           <= 1'b0;
                caps_ok_q          <= 1'b0;
                hdr_written_q      <= 8'd0;
                sec_written_q      <= 1'b0;
                cfg_write_cnt_q    <= 28'd0;
                tpl_written_q      <= '0;
                saved_upc_q        <= 4'd0;
                resume_pend_q      <= 1'b0;
                out_tables_clear_q <= 1'b1;
                xcmd_reject_q      <= 1'b1;
                xcmd_fault_q       <= V32_FAULT_BAD_MAGIC;
              end else if (!val_caps_ok_c) begin
                pack_state_q       <= V32_PACK_EMPTY;
                crc_ok_q           <= 1'b0;
                caps_ok_q          <= 1'b0;
                hdr_written_q      <= 8'd0;
                sec_written_q      <= 1'b0;
                cfg_write_cnt_q    <= 28'd0;
                tpl_written_q      <= '0;
                saved_upc_q        <= 4'd0;
                resume_pend_q      <= 1'b0;
                out_tables_clear_q <= 1'b1;
                xcmd_reject_q      <= 1'b1;
                xcmd_fault_q       <= regmap_bad_q ? V32_FAULT_REGMAP_X0_ALIAS : V32_FAULT_CAPS_MISMATCH;
              end else if (!val_crc_gate_c) begin
                pack_state_q       <= V32_PACK_EMPTY;
                crc_ok_q           <= 1'b0;
                caps_ok_q          <= 1'b0;
                hdr_written_q      <= 8'd0;
                sec_written_q      <= 1'b0;
                cfg_write_cnt_q    <= 28'd0;
                tpl_written_q      <= '0;
                saved_upc_q        <= 4'd0;
                resume_pend_q      <= 1'b0;
                out_tables_clear_q <= 1'b1;
                xcmd_reject_q      <= 1'b1;
                xcmd_fault_q       <= V32_FAULT_BAD_CRC;
              end else begin
                pack_state_q <= V32_PACK_VALIDATED;
                crc_ok_q     <= val_crc_actual_c;
                caps_ok_q    <= 1'b1;
                xcmd_ok_q    <= 1'b1;
              end
            end

            V32_XCMD_ACTIVATE: begin
              // P0-UC-5: Sticky lock or active lock blocks re-activation until reset
              if (sticky_lock_q || patch_locked_q) begin
                xcmd_reject_q <= 1'b1;
                xcmd_fault_q  <= V32_FAULT_LOCKED;
              end else if ((pack_state_q != V32_PACK_VALIDATED) || !caps_ok_q
`ifndef V32_MUTANT_SKIP_CRC
                           || !crc_ok_q
`endif
              ) begin
                xcmd_reject_q <= 1'b1;
                xcmd_fault_q  <= V32_FAULT_BAD_STATE;
              end else begin
                pack_state_q      <= V32_PACK_ACTIVE;
                patch_locked_q    <= 1'b1;
                active_pack_id_q  <= hdr_pack_id_q;
                isa_class_flags_q <= hdr_isa_flags_q;
                if (xcmd_arg_i[0]) begin
                  sticky_lock_q   <= 1'b1;
                  out_hook_lock_q <= 1'b1;
                end
`ifndef V32_MUTANT_NO_EPOCH_BUMP
                patch_epoch_q     <= patch_epoch_q + 8'd1;
                uoc_inv_pulse_q   <= 1'b1;
`endif
                xcmd_ok_q         <= 1'b1;
              end
            end

            V32_XCMD_ENTER: begin
              if (pack_ready_o) begin
                xcmd_ok_q <= 1'b1;
              end else begin
                xcmd_reject_q <= 1'b1;
                xcmd_fault_q  <= V32_FAULT_PACK_INACTIVE;
              end
            end

            V32_XCMD_LEAVE: begin
              xcmd_ok_q <= 1'b1;
            end

            V32_XCMD_INVALIDATE: begin
              if (sticky_lock_q) begin
                xcmd_reject_q <= 1'b1;
                xcmd_fault_q  <= V32_FAULT_LOCKED;
              end else begin
                pack_state_q       <= V32_PACK_EMPTY;
                patch_locked_q     <= 1'b0;
                crc_ok_q           <= 1'b0;
                caps_ok_q          <= 1'b0;
                hdr_written_q      <= 8'd0;
                sec_written_q      <= 1'b0;
                cfg_write_cnt_q    <= 28'd0;
                hook_written_q     <= 1'b0;
                fp64_unhandled_q   <= 1'b0;
                regmap_bad_q       <= 1'b0;
                tpl_written_q      <= '0;
                saved_upc_q        <= 4'd0;
                resume_pend_q      <= 1'b0;
                active_pack_id_q   <= 8'd0;
                isa_class_flags_q  <= 8'd0;
                out_tables_clear_q <= 1'b1;
`ifndef V32_MUTANT_NO_EPOCH_BUMP
                patch_epoch_q      <= patch_epoch_q + 8'd1;
                uoc_inv_pulse_q    <= 1'b1;
`endif
                xcmd_ok_q          <= 1'b1;
              end
            end

            V32_XCMD_LOCK_PATCH: begin
              patch_locked_q  <= 1'b1;
              // Always engage permanent sticky lock until reset on LOCK_PATCH
              sticky_lock_q   <= 1'b1;
              out_hook_lock_q <= 1'b1;
              xcmd_ok_q       <= 1'b1;
            end

            default: begin
              xcmd_reject_q <= 1'b1;
              xcmd_fault_q  <= V32_FAULT_BAD_STATE;
            end
          endcase
        end
      end

      // --------------------------------- Restartable upc[3:0] Sequencer
      if (seq_active_q) begin
        if (!pack_ready_o || !cur_tpl_written_c) begin
          // Fail closed if pack became inactive or hit an unwritten TPL slot
          seq_active_q      <= 1'b0;
          seq_was_resumed_q <= 1'b0;
          seq_upc_q         <= 4'd0;
          saved_upc_q       <= 4'd0;
          resume_pend_q     <= 1'b0;
          seq_preempt_ack_q <= 1'b1;
        end else if (fault_pend_i) begin
          // Precise mid-sequence fault: current uop did NOT retire -> save seq_upc_q,
          // keep resume_pend_q=0 until trap_ret_i (prevents ISR hijack, P0-UC-2).
          seq_active_q      <= 1'b0;
          seq_was_resumed_q <= 1'b0;
          resume_pend_q     <= 1'b0;
          seq_preempt_ack_q <= 1'b1;
`ifdef V32_MUTANT_DROP_UPC_RESUME
          saved_upc_q       <= 4'd0;
`else
          saved_upc_q       <= seq_upc_q;
`endif
        end else if (irq_pend_i) begin
          // Bounded 1-cycle IRQ preemption (P0-UC-2):
          //   - If non-final uop retires this cycle (`seq_step_fire_i && upc < last`),
          //     advance resume point to `seq_upc_q + 1`.
          //   - If final uop (`upc == last`), `seq_base_wb_en_o` was suppressed by
          //     `!irq_pend_i`, so preempt BEFORE retiring final uop (`saved_upc_q <= last`)
          //     so base-register writeback commits cleanly upon trap_ret_i!
          //   - Keep `resume_pend_q <= 1'b0` until `trap_ret_i` so ISR hooks start at 0!
          seq_active_q      <= 1'b0;
          seq_was_resumed_q <= 1'b0;
          resume_pend_q     <= 1'b0;
          seq_preempt_ack_q <= 1'b1;
`ifdef V32_MUTANT_DROP_UPC_RESUME
          saved_upc_q       <= 4'd0;
`else
          if (seq_step_fire_i && (seq_upc_q < {1'b0, seq_cnt_m1_q})) begin
            saved_upc_q <= seq_upc_q + 4'd1;
          end else begin
            saved_upc_q <= seq_upc_q;
          end
`endif
        end else if (seq_step_fire_i) begin
          if (seq_upc_q == {1'b0, seq_cnt_m1_q}) begin
            seq_active_q      <= 1'b0;
            seq_was_resumed_q <= 1'b0;
            seq_upc_q         <= 4'd0;
            resume_pend_q     <= 1'b0;
            // Only clear saved_upc_q if this sequence consumed it (preserves a
            // preempted task's saved_upc_q if an ISR runs a hook before saving CSR).
            if (seq_was_resumed_q) begin
              saved_upc_q <= 4'd0;
            end
          end else begin
            seq_upc_q <= seq_upc_q + 4'd1;
          end
        end
      end else begin
        // Idle sequencer: M/S-gated CSR restore, trap_ret_i resume arm, or new launch
        if (csr_upc_we_i) begin
          if (priv_ms_ok_c && (csr_upc_restore_i <= 4'd7)) begin
`ifdef V32_MUTANT_DROP_UPC_RESUME
            saved_upc_q   <= 4'd0;
            resume_pend_q <= 1'b0;
`else
            saved_upc_q   <= csr_upc_restore_i;
            // Do not arm resume_pend_q yet; trap_ret_i arms resume upon mret/sret!
            resume_pend_q <= 1'b0;
`endif
          end
        end else if (trap_ret_i) begin
`ifdef V32_MUTANT_DROP_UPC_RESUME
          saved_upc_q   <= 4'd0;
          resume_pend_q <= 1'b0;
`else
          resume_pend_q <= (saved_upc_q != 4'd0);
`endif
        end else if (seq_can_start_c) begin
          seq_active_q      <= 1'b1;
          seq_was_resumed_q <= resume_pend_q;
          seq_upc_q         <= start_upc_c;
          seq_base_q        <= seq_tpl_base_i;
          seq_cnt_m1_q      <= seq_uop_cnt_m1_i;
          seq_is_hook_q     <= seq_is_hook_i;
          seq_hook_idx_q    <= seq_hook_idx_i;
          resume_pend_q     <= 1'b0;
        end
      end
    end
  end

  // Clean lint sink for unused upper bits / mutant configurations
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_patch_ctrl_ok;
  assign unused_patch_ctrl_ok = (^priv_cur_i) ^ (^xcmd_arg_i[63:1]) ^
                                (^csr_upc_restore_i) ^ trap_ret_i ^
                                (^hdr_opt_fallback_q) ^ (^hdr_req_caps_q) ^
                                (^hdr_payload_len_q) ^ (^hdr_exp_crc_q) ^
                                val_crc_actual_c ^ val_crc_gate_c ^
                                priv_ms_ok_c ^ same_cyc_toctou_c;
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : mosaic_chimera_ucode_patch_ctrl_v32

`default_nettype wire
`endif // MOSAIC_CHIMERA_UCODE_PATCH_CTRL_V32_SV_
