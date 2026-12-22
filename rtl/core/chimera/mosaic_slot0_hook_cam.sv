// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 Chimera-Omni v3.1 -- Slot-0 Escapement Hook CAM
// (`rtl/core/chimera/mosaic_slot0_hook_cam.sv`)
// ============================================================================
// 16-entry programmable mask-match Escapement Hook CAM attached alongside the
// 1-cycle hardwired native Slot-0 decoder. Allows post-silicon patches,
// extension hooks, and custom encoding redirection cleanly into programmable
// Slots 1..3 without adding latency to the native Slot-0 decode path.
//
// Features:
//   - M-mode configuration write port with 32-bit care mask + match pattern,
//     2-bit target slot selector, 10-bit rule tag, and per-entry U/S privilege
//     gating (`cfg_allow_u_i`, `cfg_allow_s_i`).
//   - Sticky one-time write-lock (`cfg_lock_i` -> `cfg_locked_o == 1'b1` until
//     reset); once locked, all subsequent config writes are ignored.
//   - Privilege fail-closed lookup: matches in U-mode (2'b00) only when
//     `allow_u == 1'b1`, in S-mode (2'b01) only when `allow_s == 1'b1`, and
//     never matches in M-mode (2'b11) or reserved encoding (2'b10).
//   - 4-wide combinational lookup with 4x4 two-level balanced lowest-index
//     priority selection (< 4 logic levels).
//
// Strictly R01-clean (zero external ISA identifiers or opcode constants),
// zero latches, zero `$div/$mod`, Verilator -Wall and slang 1800-2017 clean.
//
// Active negative-control mutants (NEVER set in shipping builds):
//   - MOSAIC_HOOK_MUTANT_LOCK_BYPASS : allows config writes while locked
//   - MOSAIC_HOOK_MUTANT_PRIV_IGNORE : bypasses privilege-level gating
// ============================================================================

`ifndef MOSAIC_SLOT0_HOOK_CAM_SV_
`define MOSAIC_SLOT0_HOOK_CAM_SV_

`resetall
`default_nettype none

module mosaic_slot0_hook_cam #(
    parameter int unsigned ENTRIES = 16,
    parameter int unsigned LANES   = 4,
    parameter int unsigned TAG_W   = 10,
    localparam int unsigned IDX_W  = (ENTRIES <= 1) ? 1 : $clog2(ENTRIES)
) (
    input  logic                        clk_i,
    input  logic                        rst_n_i,

    // M-mode configuration write port & sticky one-time write-lock
    input  logic                        cfg_we_i,
    input  logic [IDX_W-1:0]            cfg_idx_i,
    input  logic                        cfg_valid_i,
    input  logic [31:0]                 cfg_mask_i,
    input  logic [31:0]                 cfg_match_i,
    input  logic [1:0]                  cfg_target_slot_i,
    input  logic [TAG_W-1:0]            cfg_rule_tag_i,
    input  logic                        cfg_allow_u_i,
    input  logic                        cfg_allow_s_i,
    input  logic                        cfg_lock_i,
    output logic                        cfg_locked_o,

    // 4-wide combinational lookup port
    input  logic [LANES-1:0]            insn_valid_i,
    input  logic [LANES-1:0][31:0]      insn_i,
    input  logic [1:0]                  priv_i,
    output logic [LANES-1:0]            hook_hit_o,
    output logic [LANES-1:0][1:0]       hook_target_slot_o,
    output logic [LANES-1:0][TAG_W-1:0] hook_rule_tag_o,
    output logic [LANES-1:0][IDX_W-1:0] hook_match_idx_o
);

`ifndef MOSAIC_HOOK_MUTANT_PRIV_IGNORE
  // Privilege encodings (fail-closed for 2'b10 reserved and 2'b11 M-mode)
  localparam logic [1:0] PRIV_U = 2'b00;
  localparam logic [1:0] PRIV_S = 2'b01;
`endif

  // Configuration register array
  logic [ENTRIES-1:0]            valid_q;
  logic [ENTRIES-1:0][31:0]      mask_q;
  logic [ENTRIES-1:0][31:0]      match_q;
  logic [ENTRIES-1:0][1:0]       target_slot_q;
  logic [ENTRIES-1:0][TAG_W-1:0] rule_tag_q;
  logic [ENTRIES-1:0]            allow_u_q;
  logic [ENTRIES-1:0]            allow_s_q;
  logic                          cfg_locked_q;

  assign cfg_locked_o = cfg_locked_q;

  logic cfg_wr_accept_c;
`ifdef MOSAIC_HOOK_MUTANT_LOCK_BYPASS
  // NEGATIVE CONTROL: ignores sticky lock and permits post-lock writes
  assign cfg_wr_accept_c = cfg_we_i;
`else
  assign cfg_wr_accept_c = cfg_we_i && !cfg_locked_q;
`endif

  // Data-only CAM entry payload storage (NO synchronous reset overhead: `valid_q` gates all reads!)
  always_ff @(posedge clk_i) begin : ff_hook_cfg_data
    if (cfg_wr_accept_c) begin
      mask_q[cfg_idx_i]        <= cfg_mask_i;
      // Pre-mask match value at write time to remove one gate level on lookup
      match_q[cfg_idx_i]       <= cfg_match_i & cfg_mask_i;
      target_slot_q[cfg_idx_i] <= cfg_target_slot_i;
      rule_tag_q[cfg_idx_i]    <= cfg_rule_tag_i;
      allow_u_q[cfg_idx_i]     <= cfg_allow_u_i;
      allow_s_q[cfg_idx_i]     <= cfg_allow_s_i;
    end
  end

  // Control registers (only 17 FFs reset!)
  always_ff @(posedge clk_i) begin : ff_hook_cfg_ctrl
    if (!rst_n_i) begin
      valid_q      <= '0;
      cfg_locked_q <= 1'b0;
    end else begin
      if (cfg_wr_accept_c) begin
        // P2-3 guard: reject target_slot == 2'b00 to prevent Slot-0 self-redirect loop
        valid_q[cfg_idx_i] <= cfg_valid_i && (cfg_target_slot_i != 2'b00);
      end
      if (cfg_lock_i) begin
        cfg_locked_q <= 1'b1;
      end
    end
  end

  // Shared privilege and non-zero target-slot qualification across all lanes
  logic [ENTRIES-1:0] entry_en_c;
  always_comb begin : comb_priv_gate
    for (int e = 0; e < int'(ENTRIES); e = e + 1) begin
`ifdef MOSAIC_HOOK_MUTANT_PRIV_IGNORE
      // NEGATIVE CONTROL: ignores privilege gating completely
      entry_en_c[e] = valid_q[e] && (target_slot_q[e] != 2'b00);
`else
      logic priv_ok_c;
      priv_ok_c     = ((priv_i == PRIV_U) && allow_u_q[e]) ||
                      ((priv_i == PRIV_S) && allow_s_q[e]);
      entry_en_c[e] = valid_q[e] && (target_slot_q[e] != 2'b00) && priv_ok_c;
`endif
    end
  end

  // Suppress unused warning on priv_i under PRIV_IGNORE mutant
`ifdef MOSAIC_HOOK_MUTANT_PRIV_IGNORE
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_priv_mut;
  assign unused_priv_mut = ^priv_i ^ (^allow_u_q) ^ (^allow_s_q);
  /* verilator lint_on UNUSEDSIGNAL */
`endif

  // 4-wide combinational mask-match and shallow lowest-index priority select
  for (genvar l = 0; l < int'(LANES); l = l + 1) begin : g_lane
    logic [ENTRIES-1:0] hit_vec_c;

    always_comb begin : comb_cam_match
      for (int e = 0; e < int'(ENTRIES); e = e + 1) begin
        hit_vec_c[e] = insn_valid_i[l] && entry_en_c[e] &&
                       (((insn_i[l] ^ match_q[e]) & mask_q[e]) == 32'd0);
      end
    end

    // Fast balanced 4x4 two-level lowest-index priority encoder for ENTRIES==16,
    // with general lowest-index fallback for arbitrary parameterized ENTRIES.
    if (ENTRIES == 16) begin : g_prio_4x4
      logic [3:0]            grp_hit_c;
      logic [3:0][1:0]       grp_slot_c;
      logic [3:0][TAG_W-1:0] grp_tag_c;
      logic [3:0][3:0]       grp_idx_c;

      for (genvar g = 0; g < 4; g = g + 1) begin : g_grp
        localparam int unsigned BASE = g * 4;
        always_comb begin : comb_grp_sel
          grp_hit_c[g]  = |hit_vec_c[BASE +: 4];
          grp_slot_c[g] = 2'd0;
          grp_tag_c[g]  = '0;
          grp_idx_c[g]  = 4'd0;
          if (hit_vec_c[BASE + 0]) begin
            grp_slot_c[g] = target_slot_q[BASE + 0];
            grp_tag_c[g]  = rule_tag_q[BASE + 0];
            grp_idx_c[g]  = 4'(BASE + 0);
          end else if (hit_vec_c[BASE + 1]) begin
            grp_slot_c[g] = target_slot_q[BASE + 1];
            grp_tag_c[g]  = rule_tag_q[BASE + 1];
            grp_idx_c[g]  = 4'(BASE + 1);
          end else if (hit_vec_c[BASE + 2]) begin
            grp_slot_c[g] = target_slot_q[BASE + 2];
            grp_tag_c[g]  = rule_tag_q[BASE + 2];
            grp_idx_c[g]  = 4'(BASE + 2);
          end else if (hit_vec_c[BASE + 3]) begin
            grp_slot_c[g] = target_slot_q[BASE + 3];
            grp_tag_c[g]  = rule_tag_q[BASE + 3];
            grp_idx_c[g]  = 4'(BASE + 3);
          end
        end
      end

      always_comb begin : comb_top_sel
        hook_hit_o[l]         = |grp_hit_c;
        hook_target_slot_o[l] = 2'd0;
        hook_rule_tag_o[l]    = '0;
        hook_match_idx_o[l]   = '0;
        if (grp_hit_c[0]) begin
          hook_target_slot_o[l] = grp_slot_c[0];
          hook_rule_tag_o[l]    = grp_tag_c[0];
          hook_match_idx_o[l]   = grp_idx_c[0][IDX_W-1:0];
        end else if (grp_hit_c[1]) begin
          hook_target_slot_o[l] = grp_slot_c[1];
          hook_rule_tag_o[l]    = grp_tag_c[1];
          hook_match_idx_o[l]   = grp_idx_c[1][IDX_W-1:0];
        end else if (grp_hit_c[2]) begin
          hook_target_slot_o[l] = grp_slot_c[2];
          hook_rule_tag_o[l]    = grp_tag_c[2];
          hook_match_idx_o[l]   = grp_idx_c[2][IDX_W-1:0];
        end else if (grp_hit_c[3]) begin
          hook_target_slot_o[l] = grp_slot_c[3];
          hook_rule_tag_o[l]    = grp_tag_c[3];
          hook_match_idx_o[l]   = grp_idx_c[3][IDX_W-1:0];
        end
      end
    end else begin : g_prio_generic
      always_comb begin : comb_gen_sel
        hook_hit_o[l]         = 1'b0;
        hook_target_slot_o[l] = 2'd0;
        hook_rule_tag_o[l]    = '0;
        hook_match_idx_o[l]   = '0;
        for (int e = int'(ENTRIES) - 1; e >= 0; e = e - 1) begin
          if (hit_vec_c[e]) begin
            hook_hit_o[l]         = 1'b1;
            hook_target_slot_o[l] = target_slot_q[e];
            hook_rule_tag_o[l]    = rule_tag_q[e];
            hook_match_idx_o[l]   = IDX_W'(e);
          end
        end
      end
    end
  end

endmodule : mosaic_slot0_hook_cam

`default_nettype wire
`endif // MOSAIC_SLOT0_HOOK_CAM_SV_
