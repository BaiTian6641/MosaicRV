// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Chimera v3.2 -- Post-Silicon Errata & Extension Slot-0 Hook CAM
// (`rtl/core/chimera/mosaic_slot0_hook_cam_v32.sv`)
// ============================================================================
// Programmable mask-match & PC-guarded Hook CAM attached alongside the native
// Slot-0 decoder (`16` entries Profile A Nano / `32` entries Profile B Omni).
//
// Key Architectural & Security Properties:
//   - 0-cycle combinational bypass on non-matching native instructions.
//   - Full match tuple: {mask32, match32, priv_mask[3:0], mode_mask[1:0],
//     pc_guard_en, pc_lo, pc_hi}.
//   - Dual dispatch actions:
//       * V32_HOOK_ACT_INLINE_UCODE (1): Sequences 1..8 replacement uops from
//         signed TPL_SRAM via restartable upc[3:0] (0 trap overhead, exact
//         minstret += 1 provenance, D3 macro-fusion suppression across hooked
//         boundaries, verified `tpl_base + uop_cnt_m1 < TPL_DEPTH`).
//       * V32_HOOK_ACT_MILLI_TRAP   (2): Vectors to signed 16 KiB Millicode
//         ROM (`milli_base_i + {off[13:2], 2'b00}`) or 4B-aligned non-zero
//         M-mode patch handler.
//   - Fail-closed staged isolation (`hooks_active_q`): staged entries CANNOT
//     match until an explicit M-mode `xcmd_activate_i` commits them; cleared
//     on reset, `cfg_clear_all_i`, or any config write.
//   - Anti-recursive suppression (`in_hook_seq_i`): suppresses lookup while
//     inline hook uops execute, preventing recursive hook livelock.
//   - Strict caller-privilege execution (`exec_priv_o == lookup_priv_i`;
//     zero U/S-mode privilege escalation; reserved privilege 2'b10 fail-closed).
//   - M-mode-only config, lock, clear, and activation (`priv_cur_i == 2'b11`).
//   - Atomic write-lock (`P0-CHIM-01`): sticky `cfg_locked_q` / `patch_lock_i`
//     blocks all subsequent writes, clears, AND re-activations (freezing
//     `patch_epoch_o` until reset), and blocks same-cycle `cfg_we &&
//     xcmd_activate` or `cfg_we && cfg_lock` TOCTOU races.
//   - Per-entry subword `written` bitmap fail-closed: an entry cannot match
//     until mask/match, ctrl, optional PC bounds (with pc_lo <= pc_hi), and
//     optional Millicode target PC are all explicitly programmed.
//   - Monotonic `patch_epoch_o[7:0]` + 1-cycle `uoc_inv_pulse_o` on every
//     activation or clear, preventing stale unpatched UOC execution.
//
// Strictly R01 == 0, zero latches, zero `$div/$mod`, Verilator `-Wall` and
// `slang --std 1800-2017 -Werror` clean.
//
// Negative-control formal mutants (NEVER set in shipping builds):
//   - V32_MUTANT_ALLOW_UMODE_PATCH : bypasses M-mode-only config/lock/epoch gate
//   - V32_MUTANT_LOCK_TOCTOU       : permits writes/activate while locked or TOCTOU
//   - V32_MUTANT_NO_EPOCH_BUMP     : suppresses patch_epoch bump & uoc_inv_pulse
// ============================================================================

`ifndef MOSAIC_SLOT0_HOOK_CAM_V32_SV_
`define MOSAIC_SLOT0_HOOK_CAM_V32_SV_

`resetall
`default_nettype none

module mosaic_slot0_hook_cam_v32
  import mosaic_chimera_v32_pkg::*;
#(
    parameter bit          PROFILE_NANO = 1'b0,
    parameter int unsigned ENTRIES      = (PROFILE_NANO ? 16 : 32),
    parameter int unsigned LANES        = (PROFILE_NANO ? 1 : 4),
    parameter int unsigned PC_GUARD_W   = 64,
    parameter int unsigned TPL_DEPTH    = (PROFILE_NANO ? 512 : 2048),
    localparam int unsigned IDX_W       = (ENTRIES <= 1) ? 1 : $clog2(ENTRIES)
) (
    input  logic                        clk_i,
    input  logic                        rst_n_i,

    // Trust-boundary privilege, lock, and activation controls
    input  logic [1:0]                  priv_cur_i,
    input  logic                        patch_lock_i,
    input  logic                        xcmd_activate_i,

    // M-mode configuration write port
    // cfg_word_sel_i:
    //   3'd0 = LO:{match32[63:32], mask32[31:0]}
    //   3'd1 = PC_LO[63:0]
    //   3'd2 = PC_HI[63:0]
    //   3'd3 = CTRL (v32_hook_ctrl_word_t)
    //   3'd4 = MILLI_PC[63:0] (4B-aligned target address or 16 KiB ROM offset)
    input  logic                        cfg_we_i,
    input  logic [2:0]                  cfg_word_sel_i,
    input  logic [IDX_W-1:0]            cfg_idx_i,
    input  logic [63:0]                 cfg_wdata_i,
    input  logic                        cfg_lock_i,
    input  logic                        cfg_clear_all_i,

    // Optional anti-recursive sequence suppression & signed 16 KiB Millicode base
    input  logic                        in_hook_seq_i = 1'b0,
    input  logic [63:0]                 milli_base_i  = 64'd0,

    // Status & coherence outputs
    output logic                        cfg_locked_o,
    output logic                        cfg_reject_o,
    output logic [ENTRIES-1:0]          written_bitmap_o,
    output logic [7:0]                  patch_epoch_o,
    output logic                        uoc_inv_pulse_o,

    // Combinational 0-cycle lookup port (1-wide Nano / 4-wide Omni)
    input  logic [LANES-1:0]            insn_valid_i,
    input  logic [LANES-1:0][31:0]      insn_i,
    input  logic [LANES-1:0][63:0]      pc_i,
    input  logic [1:0]                  lookup_priv_i,
    input  logic                        in_guest_mode_i,

    output logic [LANES-1:0]            hook_hit_o,
    output logic [LANES-1:0][1:0]       hook_action_o,
    output logic [LANES-1:0][10:0]      hook_tpl_base_o,
    output logic [LANES-1:0][2:0]       hook_uop_cnt_o,    // uop_cnt_m1 (0..7 => 1..8 uops)
    output logic [LANES-1:0][63:0]      hook_milli_pc_o,
    output logic [LANES-1:0][IDX_W-1:0] hook_match_idx_o,
    output logic [LANES-1:0]            suppress_d3_fusion_o,
    output logic [LANES-1:0][1:0]       exec_priv_o
);

  // =========================================================================
  // 1. Storage Arrays (Data Payload Reset-Free; Control/Written Bitmaps Reset)
  // =========================================================================
  logic [ENTRIES-1:0]                 valid_q;
  logic [ENTRIES-1:0]                 wr_lo_q;
  logic [ENTRIES-1:0]                 wr_pclo_q;
  logic [ENTRIES-1:0]                 wr_pchi_q;
  logic [ENTRIES-1:0]                 wr_ctrl_q;
  logic [ENTRIES-1:0]                 wr_milli_q;

  logic [ENTRIES-1:0][31:0]           mask_q;
  logic [ENTRIES-1:0][31:0]           match_q;
  logic [ENTRIES-1:0][3:0]            priv_mask_q;
  logic [ENTRIES-1:0][1:0]            mode_mask_q;
  logic [ENTRIES-1:0]                 pc_guard_en_q;
  logic [ENTRIES-1:0][PC_GUARD_W-1:0] pc_lo_q;
  logic [ENTRIES-1:0][PC_GUARD_W-1:0] pc_hi_q;
  logic [ENTRIES-1:0][1:0]            action_q;
  logic [ENTRIES-1:0][2:0]            uop_cnt_m1_q;
  logic [ENTRIES-1:0][10:0]           tpl_base_q;
  logic [ENTRIES-1:0][63:0]           milli_pc_q;

  logic                               hooks_active_q;
  logic                               cfg_locked_q;
  logic                               cfg_reject_q;
  logic [7:0]                         patch_epoch_q;
  logic                               uoc_inv_pulse_q;

  // =========================================================================
  // 2. Privilege, Lock, & Same-Cycle TOCTOU Enforcement (`P0-CHIM-01`)
  // =========================================================================
  logic priv_m_ok_c;
`ifdef V32_MUTANT_ALLOW_UMODE_PATCH
  assign priv_m_ok_c = 1'b1;
`else
  assign priv_m_ok_c = (priv_cur_i == V32_PRIV_M);
`endif

  logic eff_locked_c;
  assign eff_locked_c = cfg_locked_q || patch_lock_i;

  logic cfg_sel_ok_c;
  assign cfg_sel_ok_c = (cfg_word_sel_i <= 3'd4);

  logic cfg_idx_ok_c;
  assign cfg_idx_ok_c = ({1'b0, cfg_idx_i} < (IDX_W + 1)'(ENTRIES));

  logic same_cyc_toctou_c;
  assign same_cyc_toctou_c = cfg_we_i && (xcmd_activate_i || cfg_lock_i || cfg_clear_all_i);

  logic cfg_wr_accept_c;
`ifdef V32_MUTANT_LOCK_TOCTOU
  // NEGATIVE CONTROL: ignores lock and same-cycle activate/lock TOCTOU
  assign cfg_wr_accept_c = priv_m_ok_c && cfg_we_i && cfg_sel_ok_c && cfg_idx_ok_c;
`else
  assign cfg_wr_accept_c = priv_m_ok_c && !eff_locked_c && cfg_we_i &&
                           !same_cyc_toctou_c && cfg_sel_ok_c && cfg_idx_ok_c;
`endif

  logic lock_accept_c;
  assign lock_accept_c = priv_m_ok_c && cfg_lock_i;

  logic clear_accept_c;
`ifdef V32_MUTANT_LOCK_TOCTOU
  assign clear_accept_c = priv_m_ok_c && cfg_clear_all_i;
`else
  assign clear_accept_c = priv_m_ok_c && !eff_locked_c && cfg_clear_all_i && !cfg_we_i;
`endif

  // P0-UC-5: Post-lock activation is blocked (freezes patch_epoch_q until reset)
  logic activate_accept_c;
`ifdef V32_MUTANT_LOCK_TOCTOU
  assign activate_accept_c = priv_m_ok_c && xcmd_activate_i;
`else
  assign activate_accept_c = priv_m_ok_c && !eff_locked_c && xcmd_activate_i &&
                             !cfg_we_i && !cfg_clear_all_i;
`endif

  logic any_req_c;
  assign any_req_c = cfg_we_i || cfg_lock_i || cfg_clear_all_i || xcmd_activate_i;

  logic req_reject_c;
  assign req_reject_c =
      (any_req_c && !priv_m_ok_c) ||
      (cfg_we_i && !cfg_wr_accept_c) ||
      (cfg_clear_all_i && !clear_accept_c) ||
      (xcmd_activate_i && !activate_accept_c);

  v32_hook_ctrl_word_t ctrl_in_c;
  assign ctrl_in_c = v32_hook_ctrl_word_t'(cfg_wdata_i);

  logic ctrl_action_valid_c;
  assign ctrl_action_valid_c = (ctrl_in_c.action == V32_HOOK_ACT_INLINE_UCODE) ||
                               (ctrl_in_c.action == V32_HOOK_ACT_MILLI_TRAP);

  // =========================================================================
  // 3. Sequential Payload & Control Updates
  // =========================================================================
  always_ff @(posedge clk_i) begin : ff_hook_payload
    if (cfg_wr_accept_c) begin
      unique case (cfg_word_sel_i)
        3'd0: begin
          mask_q[cfg_idx_i]  <= cfg_wdata_i[31:0];
          // Pre-mask match pattern at write time to save a logic level in lookup
          match_q[cfg_idx_i] <= cfg_wdata_i[63:32] & cfg_wdata_i[31:0];
        end
        3'd1: begin
          pc_lo_q[cfg_idx_i] <= cfg_wdata_i[PC_GUARD_W-1:0];
        end
        3'd2: begin
          pc_hi_q[cfg_idx_i] <= cfg_wdata_i[PC_GUARD_W-1:0];
        end
        3'd3: begin
          // Force reserved privilege bit [2] to 0 (fail-closed for 2'b10)
          priv_mask_q[cfg_idx_i]   <= {ctrl_in_c.priv_mask[3], 1'b0, ctrl_in_c.priv_mask[1:0]};
          mode_mask_q[cfg_idx_i]   <= ctrl_in_c.mode_mask;
          tpl_base_q[cfg_idx_i]    <= ctrl_in_c.tpl_base;
          uop_cnt_m1_q[cfg_idx_i]  <= ctrl_in_c.uop_cnt_m1;
          action_q[cfg_idx_i]      <= ctrl_in_c.action;
          pc_guard_en_q[cfg_idx_i] <= ctrl_in_c.pc_guard_en;
          // P1-UC-6: check aligned upper 30 bits so unaligned 32'h0000_0003 never marks valid
          if (ctrl_in_c.milli_pc_lo[31:2] != 30'd0) begin
            milli_pc_q[cfg_idx_i] <= {32'd0, ctrl_in_c.milli_pc_lo[31:2], 2'b00};
          end
        end
        3'd4: begin
          // Enforce 4-byte alignment on Millicode target PC / 16 KiB ROM offset
          milli_pc_q[cfg_idx_i] <= {cfg_wdata_i[63:2], 2'b00};
        end
        default: ;
      endcase
    end
  end

  always_ff @(posedge clk_i) begin : ff_hook_ctrl
    if (!rst_n_i) begin
      valid_q         <= '0;
      wr_lo_q         <= '0;
      wr_pclo_q       <= '0;
      wr_pchi_q       <= '0;
      wr_ctrl_q       <= '0;
      wr_milli_q      <= '0;
      hooks_active_q  <= 1'b0;
      cfg_locked_q    <= 1'b0;
      cfg_reject_q    <= 1'b0;
      patch_epoch_q   <= 8'd0;
      uoc_inv_pulse_q <= 1'b0;
    end else begin
      cfg_reject_q    <= req_reject_c;
      uoc_inv_pulse_q <= 1'b0;

      if (clear_accept_c) begin
        valid_q        <= '0;
        wr_lo_q        <= '0;
        wr_pclo_q      <= '0;
        wr_pchi_q      <= '0;
        wr_ctrl_q      <= '0;
        wr_milli_q     <= '0;
        hooks_active_q <= 1'b0;
`ifndef V32_MUTANT_NO_EPOCH_BUMP
        patch_epoch_q   <= patch_epoch_q + 8'd1;
        uoc_inv_pulse_q <= 1'b1;
`endif
      end else if (cfg_wr_accept_c) begin
        // P0-UC-1: Staged writes keep hooks inactive until explicit M-mode activate
        hooks_active_q <= 1'b0;
        unique case (cfg_word_sel_i)
          3'd0: wr_lo_q[cfg_idx_i]   <= 1'b1;
          3'd1: wr_pclo_q[cfg_idx_i] <= 1'b1;
          3'd2: wr_pchi_q[cfg_idx_i] <= 1'b1;
          3'd3: begin
            wr_ctrl_q[cfg_idx_i] <= 1'b1;
            valid_q[cfg_idx_i]   <= ctrl_in_c.valid && ctrl_action_valid_c;
            if (ctrl_in_c.milli_pc_lo[31:2] != 30'd0) begin
              wr_milli_q[cfg_idx_i] <= 1'b1;
            end
          end
          3'd4: begin
            wr_milli_q[cfg_idx_i] <= (milli_base_i != 64'd0) || (cfg_wdata_i[63:2] != 62'd0);
          end
          default: ;
        endcase
      end

      if (activate_accept_c) begin
        hooks_active_q <= 1'b1;
`ifndef V32_MUTANT_NO_EPOCH_BUMP
        patch_epoch_q   <= patch_epoch_q + 8'd1;
        uoc_inv_pulse_q <= 1'b1;
`endif
      end

      if (lock_accept_c) begin
        cfg_locked_q <= 1'b1;
      end
    end
  end

  assign cfg_locked_o    = eff_locked_c;
  assign cfg_reject_o    = cfg_reject_q;
  assign patch_epoch_o   = patch_epoch_q;
  assign uoc_inv_pulse_o = uoc_inv_pulse_q;

  // =========================================================================
  // 4. Per-Entry Fail-Closed Written Qualification, Privilege & Mode Gating
  // =========================================================================
  logic [ENTRIES-1:0]       entry_written_c;
  logic [ENTRIES-1:0]       entry_en_c;
  logic [ENTRIES-1:0][63:0] eff_milli_pc_c;

  always_comb begin : comb_entry_qual
    for (int e = 0; e < int'(ENTRIES); e = e + 1) begin
      logic        pc_cfg_ok_v;
      logic        tpl_rng_ok_v;
      logic        milli_cfg_ok_v;
      logic        act_ok_v;
      logic        priv_ok_v;
      logic        mode_ok_v;
      logic [11:0] tpl_end_v;
      logic [63:0] mpc_v;

      // P2-UC-8: Bound ACT_MILLI_TRAP strictly inside non-wrapping 16 KiB aligned
      // signed Millicode ROM window when milli_base_i != 0 (prevents 64-bit wrap to 0x0!)
      mpc_v = (milli_base_i != 64'd0)
            ? {milli_base_i[63:14], milli_pc_q[e][13:2], 2'b00}
            : milli_pc_q[e];
      eff_milli_pc_c[e] = mpc_v;

      tpl_end_v      = {1'b0, tpl_base_q[e]} + {9'd0, uop_cnt_m1_q[e]};
      tpl_rng_ok_v   = (action_q[e] != V32_HOOK_ACT_INLINE_UCODE) ||
                       (tpl_end_v < 12'(TPL_DEPTH));
      pc_cfg_ok_v    = !pc_guard_en_q[e] ||
                       (wr_pclo_q[e] && wr_pchi_q[e] && (pc_lo_q[e] <= pc_hi_q[e]));
      milli_cfg_ok_v = (action_q[e] != V32_HOOK_ACT_MILLI_TRAP) ||
                       (wr_milli_q[e] && (mpc_v != 64'd0));
      act_ok_v       = (action_q[e] == V32_HOOK_ACT_INLINE_UCODE) ||
                       (action_q[e] == V32_HOOK_ACT_MILLI_TRAP);

      entry_written_c[e] = wr_lo_q[e] && wr_ctrl_q[e] &&
                           pc_cfg_ok_v && tpl_rng_ok_v && milli_cfg_ok_v;

      // Fail-closed on reserved privilege 2'b10
      unique case (lookup_priv_i)
        V32_PRIV_U: priv_ok_v = priv_mask_q[e][0];
        V32_PRIV_S: priv_ok_v = priv_mask_q[e][1];
        V32_PRIV_M: priv_ok_v = priv_mask_q[e][3];
        default:    priv_ok_v = 1'b0;
      endcase

      mode_ok_v = in_guest_mode_i ? mode_mask_q[e][1] : mode_mask_q[e][0];

      // P0-UC-1 + P1-UC-6: strictly gated by hooks_active_q and !in_hook_seq_i
      entry_en_c[e] = hooks_active_q && !in_hook_seq_i &&
                      valid_q[e] && entry_written_c[e] &&
                      act_ok_v && priv_ok_v && mode_ok_v;
    end
  end

  assign written_bitmap_o = entry_written_c;

  // =========================================================================
  // 5. Multi-Lane Combinational 0-Cycle Mask/Match + PC-Guard + Priority Select
  // =========================================================================
  for (genvar l = 0; l < int'(LANES); l = l + 1) begin : g_lane
    logic [ENTRIES-1:0] hit_vec_c;

    always_comb begin : comb_cam_match
      for (int e = 0; e < int'(ENTRIES); e = e + 1) begin
        logic pc_in_range_v;
        pc_in_range_v = !pc_guard_en_q[e] ||
                        ((pc_i[l][PC_GUARD_W-1:0] >= pc_lo_q[e]) &&
                         (pc_i[l][PC_GUARD_W-1:0] <= pc_hi_q[e]));
        hit_vec_c[e]  = insn_valid_i[l] && entry_en_c[e] && pc_in_range_v &&
                        (((insn_i[l] ^ match_q[e]) & mask_q[e]) == 32'd0);
      end
    end

    // Strictly preserve caller privilege (ZERO escalation)
    assign exec_priv_o[l] = lookup_priv_i;

    // Balanced two-level priority encoder for 16 & 32 entries, generic fallback otherwise
    if (ENTRIES == 16) begin : g_prio_16
      logic [3:0]        grp_hit_c;
      logic [3:0][1:0]   grp_act_c;
      logic [3:0][10:0]  grp_tpl_c;
      logic [3:0][2:0]   grp_cnt_c;
      logic [3:0][63:0]  grp_mpc_c;
      logic [3:0][3:0]   grp_idx_c;

      for (genvar g = 0; g < 4; g = g + 1) begin : g_grp
        localparam int unsigned BASE = g * 4;
        always_comb begin : comb_grp4
          grp_hit_c[g] = |hit_vec_c[BASE +: 4];
          grp_act_c[g] = V32_HOOK_ACT_NONE;
          grp_tpl_c[g] = 11'd0;
          grp_cnt_c[g] = 3'd0;
          grp_mpc_c[g] = 64'd0;
          grp_idx_c[g] = 4'd0;
          if (hit_vec_c[BASE + 0]) begin
            grp_act_c[g] = action_q[BASE + 0];
            grp_tpl_c[g] = tpl_base_q[BASE + 0];
            grp_cnt_c[g] = uop_cnt_m1_q[BASE + 0];
            grp_mpc_c[g] = eff_milli_pc_c[BASE + 0];
            grp_idx_c[g] = 4'(BASE + 0);
          end else if (hit_vec_c[BASE + 1]) begin
            grp_act_c[g] = action_q[BASE + 1];
            grp_tpl_c[g] = tpl_base_q[BASE + 1];
            grp_cnt_c[g] = uop_cnt_m1_q[BASE + 1];
            grp_mpc_c[g] = eff_milli_pc_c[BASE + 1];
            grp_idx_c[g] = 4'(BASE + 1);
          end else if (hit_vec_c[BASE + 2]) begin
            grp_act_c[g] = action_q[BASE + 2];
            grp_tpl_c[g] = tpl_base_q[BASE + 2];
            grp_cnt_c[g] = uop_cnt_m1_q[BASE + 2];
            grp_mpc_c[g] = eff_milli_pc_c[BASE + 2];
            grp_idx_c[g] = 4'(BASE + 2);
          end else if (hit_vec_c[BASE + 3]) begin
            grp_act_c[g] = action_q[BASE + 3];
            grp_tpl_c[g] = tpl_base_q[BASE + 3];
            grp_cnt_c[g] = uop_cnt_m1_q[BASE + 3];
            grp_mpc_c[g] = eff_milli_pc_c[BASE + 3];
            grp_idx_c[g] = 4'(BASE + 3);
          end
        end
      end

      always_comb begin : comb_top4
        hook_hit_o[l]       = |grp_hit_c;
        hook_action_o[l]    = V32_HOOK_ACT_NONE;
        hook_tpl_base_o[l]  = 11'd0;
        hook_uop_cnt_o[l]   = 3'd0;
        hook_milli_pc_o[l]  = 64'd0;
        hook_match_idx_o[l] = '0;
        if (grp_hit_c[0]) begin
          hook_action_o[l]    = grp_act_c[0];
          hook_tpl_base_o[l]  = grp_tpl_c[0];
          hook_uop_cnt_o[l]   = grp_cnt_c[0];
          hook_milli_pc_o[l]  = grp_mpc_c[0];
          hook_match_idx_o[l] = grp_idx_c[0][IDX_W-1:0];
        end else if (grp_hit_c[1]) begin
          hook_action_o[l]    = grp_act_c[1];
          hook_tpl_base_o[l]  = grp_tpl_c[1];
          hook_uop_cnt_o[l]   = grp_cnt_c[1];
          hook_milli_pc_o[l]  = grp_mpc_c[1];
          hook_match_idx_o[l] = grp_idx_c[1][IDX_W-1:0];
        end else if (grp_hit_c[2]) begin
          hook_action_o[l]    = grp_act_c[2];
          hook_tpl_base_o[l]  = grp_tpl_c[2];
          hook_uop_cnt_o[l]   = grp_cnt_c[2];
          hook_milli_pc_o[l]  = grp_mpc_c[2];
          hook_match_idx_o[l] = grp_idx_c[2][IDX_W-1:0];
        end else if (grp_hit_c[3]) begin
          hook_action_o[l]    = grp_act_c[3];
          hook_tpl_base_o[l]  = grp_tpl_c[3];
          hook_uop_cnt_o[l]   = grp_cnt_c[3];
          hook_milli_pc_o[l]  = grp_mpc_c[3];
          hook_match_idx_o[l] = grp_idx_c[3][IDX_W-1:0];
        end
      end
    end else if (ENTRIES == 32) begin : g_prio_32
      logic [7:0]        grp_hit_c;
      logic [7:0][1:0]   grp_act_c;
      logic [7:0][10:0]  grp_tpl_c;
      logic [7:0][2:0]   grp_cnt_c;
      logic [7:0][63:0]  grp_mpc_c;
      logic [7:0][4:0]   grp_idx_c;

      for (genvar g = 0; g < 8; g = g + 1) begin : g_grp
        localparam int unsigned BASE = g * 4;
        always_comb begin : comb_grp4
          grp_hit_c[g] = |hit_vec_c[BASE +: 4];
          grp_act_c[g] = V32_HOOK_ACT_NONE;
          grp_tpl_c[g] = 11'd0;
          grp_cnt_c[g] = 3'd0;
          grp_mpc_c[g] = 64'd0;
          grp_idx_c[g] = 5'd0;
          if (hit_vec_c[BASE + 0]) begin
            grp_act_c[g] = action_q[BASE + 0];
            grp_tpl_c[g] = tpl_base_q[BASE + 0];
            grp_cnt_c[g] = uop_cnt_m1_q[BASE + 0];
            grp_mpc_c[g] = eff_milli_pc_c[BASE + 0];
            grp_idx_c[g] = 5'(BASE + 0);
          end else if (hit_vec_c[BASE + 1]) begin
            grp_act_c[g] = action_q[BASE + 1];
            grp_tpl_c[g] = tpl_base_q[BASE + 1];
            grp_cnt_c[g] = uop_cnt_m1_q[BASE + 1];
            grp_mpc_c[g] = eff_milli_pc_c[BASE + 1];
            grp_idx_c[g] = 5'(BASE + 1);
          end else if (hit_vec_c[BASE + 2]) begin
            grp_act_c[g] = action_q[BASE + 2];
            grp_tpl_c[g] = tpl_base_q[BASE + 2];
            grp_cnt_c[g] = uop_cnt_m1_q[BASE + 2];
            grp_mpc_c[g] = eff_milli_pc_c[BASE + 2];
            grp_idx_c[g] = 5'(BASE + 2);
          end else if (hit_vec_c[BASE + 3]) begin
            grp_act_c[g] = action_q[BASE + 3];
            grp_tpl_c[g] = tpl_base_q[BASE + 3];
            grp_cnt_c[g] = uop_cnt_m1_q[BASE + 3];
            grp_mpc_c[g] = eff_milli_pc_c[BASE + 3];
            grp_idx_c[g] = 5'(BASE + 3);
          end
        end
      end

      always_comb begin : comb_top8
        hook_hit_o[l]       = |grp_hit_c;
        hook_action_o[l]    = V32_HOOK_ACT_NONE;
        hook_tpl_base_o[l]  = 11'd0;
        hook_uop_cnt_o[l]   = 3'd0;
        hook_milli_pc_o[l]  = 64'd0;
        hook_match_idx_o[l] = '0;
        for (int g = 7; g >= 0; g = g - 1) begin
          if (grp_hit_c[g]) begin
            hook_action_o[l]    = grp_act_c[g];
            hook_tpl_base_o[l]  = grp_tpl_c[g];
            hook_uop_cnt_o[l]   = grp_cnt_c[g];
            hook_milli_pc_o[l]  = grp_mpc_c[g];
            hook_match_idx_o[l] = grp_idx_c[g][IDX_W-1:0];
          end
        end
      end
    end else begin : g_prio_generic
      always_comb begin : comb_gen_sel
        hook_hit_o[l]       = 1'b0;
        hook_action_o[l]    = V32_HOOK_ACT_NONE;
        hook_tpl_base_o[l]  = 11'd0;
        hook_uop_cnt_o[l]   = 3'd0;
        hook_milli_pc_o[l]  = 64'd0;
        hook_match_idx_o[l] = '0;
        for (int e = int'(ENTRIES) - 1; e >= 0; e = e - 1) begin
          if (hit_vec_c[e]) begin
            hook_hit_o[l]       = 1'b1;
            hook_action_o[l]    = action_q[e];
            hook_tpl_base_o[l]  = tpl_base_q[e];
            hook_uop_cnt_o[l]   = uop_cnt_m1_q[e];
            hook_milli_pc_o[l]  = eff_milli_pc_c[e];
            hook_match_idx_o[l] = IDX_W'(e);
          end
        end
      end
    end

    // Suppress D3 macro-fusion on every hooked instruction boundary
    assign suppress_d3_fusion_o[l] = hook_hit_o[l];
  end

  // Clean lint sink for reserved bits & narrow PC_GUARD_W / mutant configurations
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_hook_v32_ok;
  assign unused_hook_v32_ok = (^priv_cur_i) ^ (^ctrl_in_c.reserved) ^ ctrl_in_c.priv_mask[2] ^
                              (^ctrl_in_c.milli_pc_lo[1:0]) ^ (^cfg_wdata_i) ^ (^pc_i) ^
                              (^milli_base_i[13:0]) ^ xcmd_activate_i ^ same_cyc_toctou_c;
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : mosaic_slot0_hook_cam_v32

`default_nettype wire
`endif // MOSAIC_SLOT0_HOOK_CAM_V32_SV_
