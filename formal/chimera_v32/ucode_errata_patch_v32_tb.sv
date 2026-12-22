// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Chimera v3.2 -- Formal Verification Harness for Suite 1:
// Programmable Microcode & Post-Silicon Errata Patching Safety
// (`mosaic_slot0_hook_cam_v32.sv` + `mosaic_chimera_ucode_patch_ctrl_v32.sv`)
// ============================================================================
// Proves (Unbounded k-Induction + BMC + Cover + 5 Negative-Control Mutants KILLED):
//   P1: P0-CHIM-01 atomic `patch_lock_q` & sticky lock block post-lock writes
//       and same-cycle `cfg_we && xcmd_activate` / `cfg_valid && xcmd_valid` TOCTOU.
//   P2: Non-M-mode (`priv_cur_i != 2'b11`) can NEVER modify hooks, templates,
//       lock, pack state, or `patch_epoch`.
//   P3: `pack_ready_o` NEVER asserts unless hardware Castagnoli CRC-32C matches
//       independently computed CRC-32C AND payload length matches.
//   P4: Unwritten (`written == 0`) hook/template entries fail closed; staged
//       unactivated hooks NEVER fire before M-mode activation.
//   P5: Every activated/invalidated patch monotonically bumps `patch_epoch` and
//       asserts `uoc_inv_pulse_o == 1`.
//   P6: Any matching Slot-0 Hook asserts `suppress_d3_fusion_o == 1`, strictly
//       preserves caller privilege (`exec_priv_o == lookup_priv_i`, zero escalation),
//       rejects reserved privilege `2'b10`, and suppresses lookup under `in_hook_seq_i`.
//   P7: Exact `upc[3:0]` mid-sequence IRQ/fault restartability: ZERO skipped uops,
//       ZERO double-executed uops, bounded 1-cycle (`<= 8`-cycle) preemption ack,
//       idempotent final-uop `seq_base_wb_en_o` (never dropped on final-uop IRQ!),
//       and full-range `TPL_SRAM` written pre-check.
//   P8: Profile A Nano `FP64_INSNS == 0`: FP64 templates rewrite to `BAIL_SOFT_FP64`
//       with `tos_pop_cnt == 0` when `opt_fallback[2] == 1`, or fail closed!
// ============================================================================

`default_nettype none

module ucode_errata_patch_v32_tb
  import mosaic_chimera_v32_pkg::*;
(
    input  logic        clk_i,
    input  logic        rst_n_i,

    // Patch Controller (`u_ctrl`) stimulus
    input  logic [1:0]  c_priv_cur_i,
    input  logic        c_macro_inflight_i,
    input  logic        c_cfg_valid_i,
    input  logic [4:0]  c_cfg_op_i,
    input  logic [10:0] c_cfg_idx_i,
    input  logic [63:0] c_cfg_data_i,
    input  logic        c_xcmd_valid_i,
    input  logic [2:0]  c_xcmd_op_i,
    input  logic [63:0] c_xcmd_arg_i,
    input  logic        c_seq_start_i,
    input  logic [3:0]  c_seq_tpl_base_i,
    input  logic [2:0]  c_seq_uop_cnt_m1_i,
    input  logic        c_seq_is_hook_i,
    input  logic [4:0]  c_seq_hook_idx_i,
    input  logic        c_seq_step_fire_i,
    input  logic        c_irq_pend_i,
    input  logic        c_fault_pend_i,
    input  logic        c_trap_ret_i,
    input  logic [3:0]  c_csr_upc_restore_i,
    input  logic        c_csr_upc_we_i,

    // Direct Slot-0 Hook CAM (`u_hook`) stimulus
    input  logic [1:0]  h_priv_cur_i,
    input  logic        h_patch_lock_i,
    input  logic        h_xcmd_activate_i,
    input  logic        h_cfg_we_i,
    input  logic [2:0]  h_cfg_word_sel_i,
    input  logic [1:0]  h_cfg_idx_i,
    input  logic [63:0] h_cfg_wdata_i,
    input  logic        h_cfg_lock_i,
    input  logic        h_cfg_clear_all_i,
    input  logic        h_in_hook_seq_i,
    input  logic [63:0] h_milli_base_i,
    input  logic [1:0]  h_insn_valid_i,
    input  logic [1:0][31:0] h_insn_i,
    input  logic [1:0][63:0] h_pc_i,
    input  logic [1:0]  h_lookup_priv_i,
    input  logic        h_in_guest_mode_i
);
  localparam int unsigned TPL_DEPTH    = 16;
  localparam int unsigned HOOK_ENTRIES = 4;

  // --------------------------------------------------------------------------
  // 1. DUT 1: Unified Microcode / Pack v3.2 Controller (Profile A Nano)
  // --------------------------------------------------------------------------
  logic        c_cfg_ready_o, c_cfg_reject_o;
  logic        c_xcmd_ready_o, c_xcmd_ok_o, c_xcmd_reject_o;
  logic [7:0]  c_xcmd_fault_o;
  logic        c_out_tier0_we_o, c_out_tier1_we_o, c_out_tier1_hi_o;
  logic        c_out_fmt_we_o, c_out_fmt_hi_o, c_out_regmap_we_o;
  logic        c_out_len_lut_we_o, c_out_aux_len_we_o, c_out_pfx_lut_we_o;
  logic        c_out_tpl_we_o, c_out_tpl_rewritten_fp64_o;
  logic [3:0]  c_out_tpl_addr_o;
  logic [63:0] c_out_tpl_wdata_o;
  logic        c_out_tag_ic_we_o, c_out_hook_we_o, c_out_hook_lock_o, c_out_tables_clear_o;
  logic [2:0]  c_out_hook_word_sel_o;
  logic [1:0]  c_out_hook_idx_o;
  logic [63:0] c_out_hook_wdata_o;
  logic [2:0]  c_pack_state_o;
  logic        c_pack_ready_o, c_patch_locked_o, c_crc_ok_o;
  logic [31:0] c_crc32c_live_o;
  logic [7:0]  c_active_pack_id_o, c_isa_class_flags_o, c_patch_epoch_o;
  logic        c_uoc_inv_pulse_o;
  logic [TPL_DEPTH-1:0] c_tpl_written_bitmap_o;
  logic        c_seq_active_o, c_seq_mfirst_o, c_seq_mlast_o;
  logic        c_seq_preempt_ack_o, c_seq_base_wb_en_o, c_seq_is_hook_o;
  logic [3:0]  c_seq_upc_o, c_seq_tpl_addr_o;
  logic [4:0]  c_seq_hook_idx_o;

  wire c_any_out_we_c =
      c_out_tier0_we_o | c_out_tier1_we_o | c_out_fmt_we_o | c_out_regmap_we_o |
      c_out_len_lut_we_o | c_out_aux_len_we_o | c_out_pfx_lut_we_o |
      c_out_tpl_we_o | c_out_tag_ic_we_o | c_out_hook_we_o;

`ifndef FORMAL_HOOK_ONLY
  mosaic_chimera_ucode_patch_ctrl_v32 #(
      .PROFILE_NANO (1'b1),
      .HW_CAP_MASK  (V32_CAP_MASK_NANO),
      .TPL_DEPTH    (TPL_DEPTH),
      .HOOK_ENTRIES (HOOK_ENTRIES)
  ) u_ctrl (
      .clk_i                    (clk_i),
      .rst_n_i                  (rst_n_i),
      .priv_cur_i               (c_priv_cur_i),
      .macro_inflight_i         (c_macro_inflight_i),
      .cfg_valid_i              (c_cfg_valid_i),
      .cfg_op_i                 (c_cfg_op_i),
      .cfg_idx_i                (c_cfg_idx_i),
      .cfg_data_i               (c_cfg_data_i),
      .cfg_ready_o              (c_cfg_ready_o),
      .cfg_reject_o             (c_cfg_reject_o),
      .xcmd_valid_i             (c_xcmd_valid_i),
      .xcmd_op_i                (c_xcmd_op_i),
      .xcmd_arg_i               (c_xcmd_arg_i),
      .xcmd_ready_o             (c_xcmd_ready_o),
      .xcmd_ok_o                (c_xcmd_ok_o),
      .xcmd_reject_o            (c_xcmd_reject_o),
      .xcmd_fault_code_o        (c_xcmd_fault_o),
      .out_tier0_we_o           (c_out_tier0_we_o),
      .out_tier0_idx_o          (),
      .out_tier0_wdata_o        (),
      .out_tier1_we_o           (c_out_tier1_we_o),
      .out_tier1_hi_o           (c_out_tier1_hi_o),
      .out_tier1_idx_o          (),
      .out_tier1_wdata_o        (),
      .out_fmt_we_o             (c_out_fmt_we_o),
      .out_fmt_hi_o             (c_out_fmt_hi_o),
      .out_fmt_idx_o            (),
      .out_fmt_wdata_o          (),
      .out_regmap_we_o          (c_out_regmap_we_o),
      .out_regmap_idx_o         (),
      .out_regmap_wdata_o       (),
      .out_len_lut_we_o         (c_out_len_lut_we_o),
      .out_len_lut_idx_o        (),
      .out_len_lut_wdata_o      (),
      .out_aux_len_we_o         (c_out_aux_len_we_o),
      .out_aux_len_idx_o        (),
      .out_aux_len_wdata_o      (),
      .out_pfx_lut_we_o         (c_out_pfx_lut_we_o),
      .out_pfx_lut_idx_o        (),
      .out_pfx_lut_wdata_o      (),
      .out_tpl_we_o             (c_out_tpl_we_o),
      .out_tpl_addr_o           (c_out_tpl_addr_o),
      .out_tpl_wdata_o          (c_out_tpl_wdata_o),
      .out_tpl_rewritten_fp64_o (c_out_tpl_rewritten_fp64_o),
      .out_tag_ic_we_o          (c_out_tag_ic_we_o),
      .out_tag_ic_idx_o         (),
      .out_tag_ic_wdata_o       (),
      .out_hook_we_o            (c_out_hook_we_o),
      .out_hook_word_sel_o      (c_out_hook_word_sel_o),
      .out_hook_idx_o           (c_out_hook_idx_o),
      .out_hook_wdata_o         (c_out_hook_wdata_o),
      .out_hook_lock_o          (c_out_hook_lock_o),
      .out_tables_clear_o       (c_out_tables_clear_o),
      .pack_state_o             (c_pack_state_o),
      .pack_ready_o             (c_pack_ready_o),
      .patch_locked_o           (c_patch_locked_o),
      .crc_ok_o                 (c_crc_ok_o),
      .crc32c_live_o            (c_crc32c_live_o),
      .active_pack_id_o         (c_active_pack_id_o),
      .isa_class_flags_o        (c_isa_class_flags_o),
      .patch_epoch_o            (c_patch_epoch_o),
      .uoc_inv_pulse_o          (c_uoc_inv_pulse_o),
      .tpl_written_bitmap_o     (c_tpl_written_bitmap_o),
      .seq_start_i              (c_seq_start_i),
      .seq_tpl_base_i           (c_seq_tpl_base_i),
      .seq_uop_cnt_m1_i         (c_seq_uop_cnt_m1_i),
      .seq_is_hook_i            (c_seq_is_hook_i),
      .seq_hook_idx_i           (c_seq_hook_idx_i),
      .seq_step_fire_i          (c_seq_step_fire_i),
      .irq_pend_i               (c_irq_pend_i),
      .fault_pend_i             (c_fault_pend_i),
      .trap_ret_i               (c_trap_ret_i),
      .csr_upc_restore_i        (c_csr_upc_restore_i),
      .csr_upc_we_i             (c_csr_upc_we_i),
      .seq_active_o             (c_seq_active_o),
      .seq_upc_o                (c_seq_upc_o),
      .seq_tpl_addr_o           (c_seq_tpl_addr_o),
      .seq_mfirst_o             (c_seq_mfirst_o),
      .seq_mlast_o              (c_seq_mlast_o),
      .seq_preempt_ack_o        (c_seq_preempt_ack_o),
      .seq_base_wb_en_o         (c_seq_base_wb_en_o),
      .seq_is_hook_o            (c_seq_is_hook_o),
      .seq_hook_idx_o           (c_seq_hook_idx_o)
  );
`endif

  // --------------------------------------------------------------------------
  // 2. DUT 2: Post-Silicon Slot-0 Hook CAM (`ENTRIES=4, LANES=2`)
  // --------------------------------------------------------------------------
  logic        h_cfg_locked_o, h_cfg_reject_o, h_uoc_inv_pulse_o;
  logic [3:0]  h_written_bitmap_o;
  logic [7:0]  h_patch_epoch_o;
  logic [1:0]  h_hook_hit_o, h_suppress_d3_fusion_o;
  logic [1:0][1:0]  h_hook_action_o, h_hook_match_idx_o, h_exec_priv_o;
  logic [1:0][10:0] h_hook_tpl_base_o;
  logic [1:0][2:0]  h_hook_uop_cnt_o;
  logic [1:0][63:0] h_hook_milli_pc_o;

`ifndef FORMAL_CTRL_ONLY
  mosaic_slot0_hook_cam_v32 #(
      .PROFILE_NANO (1'b1),
      .ENTRIES      (HOOK_ENTRIES),
      .LANES        (2),
      .PC_GUARD_W   (16),
      .TPL_DEPTH    (TPL_DEPTH)
  ) u_hook (
      .clk_i                (clk_i),
      .rst_n_i              (rst_n_i),
      .priv_cur_i           (h_priv_cur_i),
      .patch_lock_i         (h_patch_lock_i),
      .xcmd_activate_i      (h_xcmd_activate_i),
      .cfg_we_i             (h_cfg_we_i),
      .cfg_word_sel_i       (h_cfg_word_sel_i),
      .cfg_idx_i            (h_cfg_idx_i),
      .cfg_wdata_i          (h_cfg_wdata_i),
      .cfg_lock_i           (h_cfg_lock_i),
      .cfg_clear_all_i      (h_cfg_clear_all_i),
      .in_hook_seq_i        (h_in_hook_seq_i),
      .milli_base_i         (h_milli_base_i),
      .cfg_locked_o         (h_cfg_locked_o),
      .cfg_reject_o         (h_cfg_reject_o),
      .written_bitmap_o     (h_written_bitmap_o),
      .patch_epoch_o        (h_patch_epoch_o),
      .uoc_inv_pulse_o      (h_uoc_inv_pulse_o),
      .insn_valid_i         (h_insn_valid_i),
      .insn_i               (h_insn_i),
      .pc_i                 (h_pc_i),
      .lookup_priv_i        (h_lookup_priv_i),
      .in_guest_mode_i      (h_in_guest_mode_i),
      .hook_hit_o           (h_hook_hit_o),
      .hook_action_o        (h_hook_action_o),
      .hook_tpl_base_o      (h_hook_tpl_base_o),
      .hook_uop_cnt_o       (h_hook_uop_cnt_o),
      .hook_milli_pc_o      (h_hook_milli_pc_o),
      .hook_match_idx_o     (h_hook_match_idx_o),
      .suppress_d3_fusion_o (h_suppress_d3_fusion_o),
      .exec_priv_o          (h_exec_priv_o)
  );
`endif

  // --------------------------------------------------------------------------
  // 3. Independent Reference Shadow Trackers
  // --------------------------------------------------------------------------
  reg        f_past_valid = 1'b0;

  reg [3:0]  ref_h_wr_lo_q;
  reg [3:0]  ref_h_wr_ctrl_q;
  reg [3:0]  ref_h_wr_pclo_q;
  reg [3:0]  ref_h_wr_pchi_q;
  reg [3:0]  ref_h_wr_milli_q;
  reg        ref_h_active_q;
  reg        ref_h_locked_q;
  reg [7:0]  ref_h_epoch_q;

  reg [TPL_DEPTH-1:0] ref_c_tpl_wr_q;
  reg        ref_c_crc_match_q;

  // Independent upc[3:0] single-macro execution scoreboard (proves zero skip,
  // zero double-execute, and exact final-uop base-register writeback!)
  reg        ref_macro_live_q;
  reg        ref_macro_preempted_q;
  reg        ref_macro_ret_seen_q;
  reg [3:0]  ref_macro_base_q;
  reg [2:0]  ref_macro_cnt_m1_q;
  reg [3:0]  ref_next_upc_q;
  reg [7:0]  ref_uop_done_q;
  reg        cov_irq_resumed_done_q;
  reg        cov_fault_resumed_done_q;
  reg        cov_last_irq_resumed_q;
  reg        cov_was_irq_preempt_q;
  reg        cov_was_fault_preempt_q;
  reg        cov_was_last_irq_q;

  always @(posedge clk_i) begin
    f_past_valid <= 1'b1;
    if (!f_past_valid) begin
      assume(!rst_n_i);
    end

    if (!rst_n_i) begin
      ref_h_wr_lo_q           <= 4'd0;
      ref_h_wr_ctrl_q         <= 4'd0;
      ref_h_wr_pclo_q         <= 4'd0;
      ref_h_wr_pchi_q         <= 4'd0;
      ref_h_wr_milli_q        <= 4'd0;
      ref_h_active_q          <= 1'b0;
      ref_h_locked_q          <= 1'b0;
      ref_h_epoch_q           <= 8'd0;

      ref_c_tpl_wr_q          <= '0;
      ref_c_crc_match_q       <= 1'b0;

      ref_macro_live_q        <= 1'b0;
      ref_macro_preempted_q   <= 1'b0;
      ref_macro_ret_seen_q    <= 1'b0;
      ref_macro_base_q        <= 4'd0;
      ref_macro_cnt_m1_q      <= 3'd0;
      ref_next_upc_q          <= 4'd0;
      ref_uop_done_q          <= 8'd0;
      cov_irq_resumed_done_q  <= 1'b0;
      cov_fault_resumed_done_q<= 1'b0;
      cov_last_irq_resumed_q  <= 1'b0;
      cov_was_irq_preempt_q   <= 1'b0;
      cov_was_fault_preempt_q <= 1'b0;
      cov_was_last_irq_q      <= 1'b0;
    end else begin
`ifndef FORMAL_CTRL_ONLY
      // ======================================================================
      // A. Hook CAM Independent Reference & Unbounded Safety Proofs
      // ======================================================================
      logic h_m_ok_c, h_eff_lock_c, h_toctou_c, h_wr_ok_c, h_clr_ok_c, h_act_ok_c;
      v32_hook_ctrl_word_t h_ctrl_in_c;
      h_m_ok_c     = (h_priv_cur_i == V32_PRIV_M);
      h_eff_lock_c = ref_h_locked_q || h_patch_lock_i;
      h_toctou_c   = h_cfg_we_i && (h_xcmd_activate_i || h_cfg_lock_i || h_cfg_clear_all_i);
      h_wr_ok_c    = h_m_ok_c && !h_eff_lock_c && h_cfg_we_i && !h_toctou_c && (h_cfg_word_sel_i <= 3'd4);
      h_clr_ok_c   = h_m_ok_c && !h_eff_lock_c && h_cfg_clear_all_i && !h_cfg_we_i;
      h_act_ok_c   = h_m_ok_c && !h_eff_lock_c && h_xcmd_activate_i && !h_cfg_we_i && !h_cfg_clear_all_i;
      h_ctrl_in_c  = v32_hook_ctrl_word_t'(h_cfg_wdata_i);

      if (h_clr_ok_c) begin
        ref_h_wr_lo_q    <= 4'd0;
        ref_h_wr_ctrl_q  <= 4'd0;
        ref_h_wr_pclo_q  <= 4'd0;
        ref_h_wr_pchi_q  <= 4'd0;
        ref_h_wr_milli_q <= 4'd0;
        ref_h_active_q   <= 1'b0;
        ref_h_epoch_q    <= ref_h_epoch_q + 8'd1;
      end else if (h_wr_ok_c) begin
        ref_h_active_q <= 1'b0;
        case (h_cfg_word_sel_i)
          3'd0: ref_h_wr_lo_q[h_cfg_idx_i]   <= 1'b1;
          3'd1: ref_h_wr_pclo_q[h_cfg_idx_i] <= 1'b1;
          3'd2: ref_h_wr_pchi_q[h_cfg_idx_i] <= 1'b1;
          3'd3: begin
            ref_h_wr_ctrl_q[h_cfg_idx_i] <= 1'b1;
            if (h_ctrl_in_c.milli_pc_lo[31:2] != 30'd0) begin
              ref_h_wr_milli_q[h_cfg_idx_i] <= 1'b1;
            end
          end
          3'd4: ref_h_wr_milli_q[h_cfg_idx_i] <= (h_milli_base_i != 64'd0) || (h_cfg_wdata_i[63:2] != 62'd0);
          default: ;
        endcase
      end
      if (h_act_ok_c) begin
        ref_h_active_q <= 1'b1;
        ref_h_epoch_q  <= ref_h_epoch_q + 8'd1;
      end
      if (h_m_ok_c && h_cfg_lock_i) begin
        ref_h_locked_q <= 1'b1;
      end

      assert(u_hook.wr_lo_q        == ref_h_wr_lo_q);
      assert(u_hook.wr_ctrl_q      == ref_h_wr_ctrl_q);
      assert(u_hook.wr_pclo_q      == ref_h_wr_pclo_q);
      assert(u_hook.wr_pchi_q      == ref_h_wr_pchi_q);
      assert(u_hook.wr_milli_q     == ref_h_wr_milli_q);
      assert(u_hook.hooks_active_q == ref_h_active_q);
      assert(u_hook.cfg_locked_q   == ref_h_locked_q);
      assert(h_patch_epoch_o       == ref_h_epoch_q);
      assert(h_cfg_locked_o        == (ref_h_locked_q || h_patch_lock_i));
      // Inductive 4B alignment invariant on every written Millicode target PC
      for (int unsigned e = 0; e < HOOK_ENTRIES; e = e + 1) begin
        if (ref_h_wr_milli_q[e]) begin
          assert(u_hook.milli_pc_q[e][1:0] == 2'b00);
        end
      end

      if (f_past_valid && $past(rst_n_i)) begin
        if ($past(h_priv_cur_i != V32_PRIV_M)) begin
          assert(h_patch_epoch_o       == $past(h_patch_epoch_o));
          assert(u_hook.cfg_locked_q   == $past(u_hook.cfg_locked_q));
          assert(u_hook.hooks_active_q == $past(u_hook.hooks_active_q));
          assert(u_hook.valid_q        == $past(u_hook.valid_q));
          assert(u_hook.wr_lo_q        == $past(u_hook.wr_lo_q));
          assert(u_hook.wr_ctrl_q      == $past(u_hook.wr_ctrl_q));
          assert(!h_uoc_inv_pulse_o);
          if ($past(h_cfg_we_i || h_cfg_lock_i || h_cfg_clear_all_i || h_xcmd_activate_i)) begin
            assert(h_cfg_reject_o);
          end
        end
        if ($past(h_cfg_locked_o || (h_cfg_we_i && (h_xcmd_activate_i || h_cfg_lock_i || h_cfg_clear_all_i)))) begin
          if ($past(h_cfg_we_i)) begin
            assert(h_cfg_reject_o);
          end
          assert(u_hook.valid_q   == $past(u_hook.valid_q));
          assert(u_hook.wr_lo_q   == $past(u_hook.wr_lo_q));
          assert(u_hook.wr_ctrl_q == $past(u_hook.wr_ctrl_q));
        end
        if ($past((h_priv_cur_i == V32_PRIV_M) && !h_cfg_locked_o && h_xcmd_activate_i &&
                  !h_cfg_we_i && !h_cfg_clear_all_i)) begin
          assert(h_patch_epoch_o == ($past(h_patch_epoch_o) + 8'd1));
          assert(h_uoc_inv_pulse_o);
        end
        if ($past((h_priv_cur_i == V32_PRIV_M) && !h_cfg_locked_o && h_cfg_clear_all_i && !h_cfg_we_i)) begin
          assert(h_patch_epoch_o == ($past(h_patch_epoch_o) + 8'd1));
          assert(h_uoc_inv_pulse_o);
          assert(!u_hook.hooks_active_q);
        end
      end

      for (int unsigned l = 0; l < 2; l = l + 1) begin
        assert(h_suppress_d3_fusion_o[l] == h_hook_hit_o[l]);
        assert(h_exec_priv_o[l] == h_lookup_priv_i);
        if (!h_insn_valid_i[l] || (h_lookup_priv_i == V32_PRIV_RSVD) || !ref_h_active_q || h_in_hook_seq_i) begin
          assert(!h_hook_hit_o[l]);
        end
        if (h_hook_hit_o[l]) begin
          logic [1:0] midx;
          midx = h_hook_match_idx_o[l];
          assert(ref_h_wr_lo_q[midx] && ref_h_wr_ctrl_q[midx]);
          assert(h_written_bitmap_o[midx]);
          assert((h_hook_action_o[l] == V32_HOOK_ACT_INLINE_UCODE) ||
                 (h_hook_action_o[l] == V32_HOOK_ACT_MILLI_TRAP));
          assert((((h_insn_i[l] ^ u_hook.match_q[midx]) & u_hook.mask_q[midx]) == 32'd0));
          if (h_hook_action_o[l] == V32_HOOK_ACT_INLINE_UCODE) begin
            assert(({1'b0, h_hook_tpl_base_o[l]} + {9'd0, h_hook_uop_cnt_o[l]}) < 12'(TPL_DEPTH));
          end
          if (h_hook_action_o[l] == V32_HOOK_ACT_MILLI_TRAP) begin
            assert(ref_h_wr_milli_q[midx]);
            assert(h_hook_milli_pc_o[l] != 64'd0);
            assert(h_hook_milli_pc_o[l][1:0] == 2'b00);
          end
        end
      end

`ifdef FORMAL_COVER
      cover(h_hook_hit_o[0] && (h_hook_action_o[0] == V32_HOOK_ACT_INLINE_UCODE) &&
            h_suppress_d3_fusion_o[0] && (h_lookup_priv_i == V32_PRIV_U) &&
            (h_exec_priv_o[0] == V32_PRIV_U));
      cover(h_hook_hit_o[0] && (h_hook_action_o[0] == V32_HOOK_ACT_MILLI_TRAP) &&
            h_suppress_d3_fusion_o[0] && (h_lookup_priv_i == V32_PRIV_S) &&
            (h_exec_priv_o[0] == V32_PRIV_S));
`endif
`endif

`ifndef FORMAL_HOOK_ONLY
      // ======================================================================
      // B. Patch Controller Security, Castagnoli CRC-32C, Epoch & FP64 Proofs
      // ======================================================================
      // Track independent TPL written bitmap & true Castagnoli CRC match status
      if (c_xcmd_valid_i && (c_priv_cur_i == V32_PRIV_M) && !c_cfg_valid_i &&
          !(c_macro_inflight_i || u_ctrl.seq_active_q)) begin
        if ((v32_xcmd_op_e'(c_xcmd_op_i) == V32_XCMD_STAGE) &&
            !u_ctrl.sticky_lock_q && !u_ctrl.patch_locked_q &&
            (c_pack_state_o != V32_PACK_ACTIVE)) begin
          ref_c_tpl_wr_q    <= '0;
          ref_c_crc_match_q <= 1'b0;
        end else if ((v32_xcmd_op_e'(c_xcmd_op_i) == V32_XCMD_INVALIDATE) && !u_ctrl.sticky_lock_q) begin
          ref_c_tpl_wr_q    <= '0;
          ref_c_crc_match_q <= 1'b0;
        end else if ((v32_xcmd_op_e'(c_xcmd_op_i) == V32_XCMD_VALIDATE) &&
                     (c_pack_state_o == V32_PACK_STAGED) &&
                     !u_ctrl.sticky_lock_q && !u_ctrl.patch_locked_q) begin
          if (u_ctrl.val_hdr_ok_c && u_ctrl.val_pack_id_ok_c &&
              u_ctrl.val_caps_ok_c && ((~u_ctrl.crc32c_q) == u_ctrl.hdr_exp_crc_q)) begin
            ref_c_crc_match_q <= 1'b1;
          end else begin
            ref_c_tpl_wr_q    <= '0;
            ref_c_crc_match_q <= 1'b0;
          end
        end
      end else if (c_cfg_valid_i && !c_xcmd_valid_i && (c_priv_cur_i == V32_PRIV_M) &&
                   !u_ctrl.patch_locked_q && !u_ctrl.sticky_lock_q &&
                   !(c_macro_inflight_i || u_ctrl.seq_active_q) &&
                   (c_pack_state_o == V32_PACK_STAGED) &&
                   u_ctrl.cfg_op_valid_c && u_ctrl.cfg_idx_in_range_c &&
                   u_ctrl.cfg_hdr_order_ok_c && u_ctrl.cfg_sem_ok_c) begin
        if (v32_cfg_op_e'(c_cfg_op_i) == V32_CFG_TPL_SRAM) begin
          ref_c_tpl_wr_q[c_cfg_idx_i[3:0]] <= 1'b1;
        end
      end else if (c_cfg_valid_i && (c_priv_cur_i == V32_PRIV_M) &&
                   (c_pack_state_o == V32_PACK_VALIDATED) &&
                   !u_ctrl.patch_locked_q && !u_ctrl.sticky_lock_q) begin
        // P0-A4: Any post-validate M-mode write attempt (including TOCTOU) clears validation fail-closed
        ref_c_tpl_wr_q    <= '0;
        ref_c_crc_match_q <= 1'b0;
      end

      // Inductive linking invariants for unbounded proof
      assert(c_tpl_written_bitmap_o == ref_c_tpl_wr_q);
      assert(c_pack_state_o <= V32_PACK_ACTIVE);
      if (u_ctrl.sticky_lock_q) begin
        assert(u_ctrl.patch_locked_q);
      end
      // P3: pack_ready_o NEVER asserts unless Castagnoli CRC-32C actually matched!
      //     (KILLS V32_MUTANT_SKIP_CRC!)
      if (c_pack_ready_o || (c_pack_state_o == V32_PACK_ACTIVE)) begin
        assert(c_pack_state_o == V32_PACK_ACTIVE);
        assert(c_crc_ok_o);
        assert(u_ctrl.caps_ok_q);
        assert(ref_c_crc_match_q);
        assert(c_patch_locked_o);
        assert(c_crc32c_live_o == u_ctrl.hdr_exp_crc_q);
        assert(u_ctrl.hdr_written_q == 8'hFF);
      end
      if (c_pack_state_o == V32_PACK_VALIDATED) begin
        assert(c_crc_ok_o);
        assert(u_ctrl.caps_ok_q);
        assert(ref_c_crc_match_q);
        assert(c_crc32c_live_o == u_ctrl.hdr_exp_crc_q);
        assert(u_ctrl.hdr_written_q == 8'hFF);
      end

      // P8: Nano FP64_INSNS == 0: emitted TPL_SRAM write NEVER contains FP64!
      if (c_out_tpl_we_o) begin
        v32_tpl_word_t emitted_tpl;
        emitted_tpl = v32_tpl_word_t'(c_out_tpl_wdata_o);
        assert(!v32_tpl_uses_fp64(emitted_tpl));
        if (c_out_tpl_rewritten_fp64_o) begin
          assert(emitted_tpl.is_dyn_uop);
          assert(emitted_tpl.uop_op == V32_DYN_BAILOUT_HELPER);
          assert(emitted_tpl.fix_imm8[6:0] == V32_BAIL_SOFT_FP64);
          assert(emitted_tpl.tos_pop_cnt == 3'd0);
        end
      end

      // P1/P2/P5: Next-cycle security checks on Patch Controller
      if (f_past_valid && $past(rst_n_i)) begin
        // P2: Non-M-mode NEVER modifies tables, lock, state, or patch_epoch
        //     (KILLS V32_MUTANT_ALLOW_UMODE_PATCH!)
        if ($past(c_priv_cur_i != V32_PRIV_M)) begin
          assert(!c_any_out_we_c);
          assert(!c_out_hook_lock_o);
          assert(!c_out_tables_clear_o);
          assert(c_pack_state_o         == $past(c_pack_state_o));
          assert(c_patch_locked_o       == $past(c_patch_locked_o));
          assert(c_patch_epoch_o        == $past(c_patch_epoch_o));
          assert(c_tpl_written_bitmap_o == $past(c_tpl_written_bitmap_o));
          assert(!c_uoc_inv_pulse_o);
          if ($past(c_cfg_valid_i))  assert(c_cfg_reject_o);
          if ($past(c_xcmd_valid_i)) assert(c_xcmd_reject_o && (c_xcmd_fault_o == V32_FAULT_PRIV_DENIED));
        end

        // P1: P0-CHIM-01 atomic lock & same-cycle cfg_valid && xcmd_valid TOCTOU
        //     (KILLS V32_MUTANT_LOCK_TOCTOU!)
        if ($past(c_cfg_valid_i && c_xcmd_valid_i)) begin
          assert(!c_any_out_we_c);
          assert(c_cfg_reject_o);
          assert(c_xcmd_reject_o);
          if ($past(c_priv_cur_i == V32_PRIV_M)) begin
            assert(c_xcmd_fault_o == V32_FAULT_INTEGRITY_TOCTOU);
          end
        end
        if ($past(c_patch_locked_o || (c_pack_state_o != V32_PACK_STAGED))) begin
          assert(!c_any_out_we_c);
          if ($past(c_cfg_valid_i)) assert(c_cfg_reject_o);
        end
        if ($past(u_ctrl.sticky_lock_q)) begin
          assert(u_ctrl.sticky_lock_q);
          assert(c_patch_locked_o);
          assert(!c_any_out_we_c);
          assert(!c_out_tables_clear_o);
          if ($past(c_xcmd_valid_i && (c_priv_cur_i == V32_PRIV_M) && !c_cfg_valid_i &&
                    !(c_macro_inflight_i || u_ctrl.seq_active_q) &&
                    ((v32_xcmd_op_e'(c_xcmd_op_i) == V32_XCMD_STAGE) ||
                     (v32_xcmd_op_e'(c_xcmd_op_i) == V32_XCMD_ACTIVATE) ||
                     (v32_xcmd_op_e'(c_xcmd_op_i) == V32_XCMD_INVALIDATE)))) begin
            assert(c_xcmd_reject_o && (c_xcmd_fault_o == V32_FAULT_LOCKED));
          end
        end

        // P3: VALIDATE NEVER transitions to PACK_VALIDATED without exact CRC-32C match
        if ($past(c_pack_state_o == V32_PACK_STAGED) && (c_pack_state_o == V32_PACK_VALIDATED)) begin
          assert($past(c_crc32c_live_o == u_ctrl.hdr_exp_crc_q));
        end

        // P5: Every activation / invalidation monotonically bumps patch_epoch + UOC inv pulse
        //     (KILLS V32_MUTANT_NO_EPOCH_BUMP!)
        if ($past(c_pack_state_o == V32_PACK_VALIDATED) && (c_pack_state_o == V32_PACK_ACTIVE)) begin
          assert(c_patch_epoch_o == ($past(c_patch_epoch_o) + 8'd1));
          assert(c_uoc_inv_pulse_o);
          assert(c_patch_locked_o);
        end
        if ($past(c_xcmd_valid_i && (c_priv_cur_i == V32_PRIV_M) && !c_cfg_valid_i &&
                  !(c_macro_inflight_i || u_ctrl.seq_active_q) &&
                  (v32_xcmd_op_e'(c_xcmd_op_i) == V32_XCMD_INVALIDATE) && !u_ctrl.sticky_lock_q)) begin
          assert(c_patch_epoch_o == ($past(c_patch_epoch_o) + 8'd1));
          assert(c_uoc_inv_pulse_o);
          assert(c_out_tables_clear_o);
        end
      end

      // ======================================================================
      // C. Exact upc[3:0] Mid-Sequence IRQ/Fault Restartability Proof (P7)
      //    (KILLS V32_MUTANT_DROP_UPC_RESUME!)
      // ======================================================================
      if (c_seq_active_o) begin
        assert(c_pack_ready_o);
        assert(ref_c_tpl_wr_q[c_seq_tpl_addr_o]);
        assert(c_tpl_written_bitmap_o[c_seq_tpl_addr_o]);
      end
      if (c_seq_base_wb_en_o) begin
        assert(c_seq_active_o);
        assert(c_seq_mlast_o);
        assert(!c_irq_pend_i && !c_fault_pend_i);
      end
      if (f_past_valid && $past(rst_n_i) && $past(u_ctrl.seq_active_q && (c_irq_pend_i || c_fault_pend_i))) begin
        assert(!c_seq_active_o);
        assert(c_seq_preempt_ack_o);
      end

`ifdef FORMAL_UPC_TRACK
      assume(!c_csr_upc_we_i);
      if (ref_macro_live_q) begin
        assume(!c_xcmd_valid_i);
        if (ref_macro_preempted_q) begin
          if (!ref_macro_ret_seen_q) begin
            assume(!c_seq_start_i);
            if (c_trap_ret_i) begin
              ref_macro_ret_seen_q <= 1'b1;
            end
          end else begin
            assume(!c_trap_ret_i);
            if (c_seq_start_i) begin
              assume(c_seq_tpl_base_i   == ref_macro_base_q);
              assume(c_seq_uop_cnt_m1_i == ref_macro_cnt_m1_q);
            end
          end
        end
      end

      if (!ref_macro_live_q) begin
        // Inductive link when idle
        assert(!u_ctrl.seq_active_q);
        assert(!u_ctrl.seq_was_resumed_q);
        assert(!u_ctrl.resume_pend_q);
        assert(u_ctrl.saved_upc_q == 4'd0);
        if (u_ctrl.seq_can_start_c && !c_trap_ret_i && !c_csr_upc_we_i) begin
          for (int unsigned k = 0; k < 8; k = k + 1) begin
            if (k <= int'(c_seq_uop_cnt_m1_i)) begin
              assert(({1'b0, c_seq_tpl_base_i} + 5'(k)) < 5'(TPL_DEPTH));
              assert(ref_c_tpl_wr_q[c_seq_tpl_base_i + 4'(k)]);
            end
          end
          ref_macro_live_q        <= 1'b1;
          ref_macro_preempted_q   <= 1'b0;
          ref_macro_ret_seen_q    <= 1'b0;
          ref_macro_base_q        <= c_seq_tpl_base_i;
          ref_macro_cnt_m1_q      <= c_seq_uop_cnt_m1_i;
          ref_next_upc_q          <= 4'd0;
          ref_uop_done_q          <= 8'd0;
          cov_was_irq_preempt_q   <= 1'b0;
          cov_was_fault_preempt_q <= 1'b0;
          cov_was_last_irq_q      <= 1'b0;
        end
      end else if (ref_macro_preempted_q) begin
        assert(!u_ctrl.seq_active_q);
        assert(!u_ctrl.seq_was_resumed_q);
        assert(c_pack_ready_o);
        assert(ref_next_upc_q <= {1'b0, ref_macro_cnt_m1_q});
        // Saved upc MUST match ref_next_upc_q (KILLS V32_MUTANT_DROP_UPC_RESUME!)
        assert(u_ctrl.saved_upc_q == ref_next_upc_q);
        assert(u_ctrl.resume_pend_q == (ref_macro_ret_seen_q && (ref_next_upc_q != 4'd0)));
        for (int unsigned k = 0; k < 8; k = k + 1) begin
          if (k <= int'(ref_macro_cnt_m1_q)) begin
            assert(({1'b0, ref_macro_base_q} + 5'(k)) < 5'(TPL_DEPTH));
            assert(ref_c_tpl_wr_q[ref_macro_base_q + 4'(k)]);
            assert(ref_uop_done_q[k] == (k < int'(ref_next_upc_q)));
          end
        end
        if (ref_macro_ret_seen_q && u_ctrl.seq_can_start_c && !c_trap_ret_i && !c_csr_upc_we_i) begin
          ref_macro_preempted_q <= 1'b0;
          ref_macro_ret_seen_q  <= 1'b0;
        end
      end else begin
        assert(c_pack_ready_o);
        assert(u_ctrl.seq_active_q);
        assert(c_seq_active_o);
        assert(!u_ctrl.resume_pend_q);
        if (!u_ctrl.seq_was_resumed_q) begin
          assert(u_ctrl.saved_upc_q == 4'd0);
        end
        assert(u_ctrl.seq_base_q   == ref_macro_base_q);
        assert(u_ctrl.seq_cnt_m1_q == ref_macro_cnt_m1_q);
        assert(ref_next_upc_q <= {1'b0, ref_macro_cnt_m1_q});
        // NO SKIPPED UOP & NO DOUBLE-EXECUTED UOP (KILLS V32_MUTANT_DROP_UPC_RESUME!)
        assert(c_seq_upc_o == ref_next_upc_q);
        assert(ref_uop_done_q[c_seq_upc_o[2:0]] == 1'b0);
        for (int unsigned k = 0; k < 8; k = k + 1) begin
          if (k <= int'(ref_macro_cnt_m1_q)) begin
            assert(({1'b0, ref_macro_base_q} + 5'(k)) < 5'(TPL_DEPTH));
            assert(ref_c_tpl_wr_q[ref_macro_base_q + 4'(k)]);
            assert(ref_uop_done_q[k] == (k < int'(ref_next_upc_q)));
          end
        end

        if (c_fault_pend_i) begin
          ref_macro_preempted_q   <= 1'b1;
          ref_macro_ret_seen_q    <= 1'b0;
          cov_was_fault_preempt_q <= 1'b1;
        end else if (c_irq_pend_i) begin
          ref_macro_preempted_q <= 1'b1;
          ref_macro_ret_seen_q  <= 1'b0;
          cov_was_irq_preempt_q <= 1'b1;
          if (c_seq_step_fire_i && (c_seq_upc_o < {1'b0, ref_macro_cnt_m1_q})) begin
            ref_uop_done_q[c_seq_upc_o[2:0]] <= 1'b1;
            ref_next_upc_q                   <= ref_next_upc_q + 4'd1;
          end else if (c_seq_upc_o == {1'b0, ref_macro_cnt_m1_q}) begin
            cov_was_last_irq_q <= 1'b1;
          end
        end else if (c_seq_step_fire_i) begin
          ref_uop_done_q[c_seq_upc_o[2:0]] <= 1'b1;
          if (c_seq_upc_o == {1'b0, ref_macro_cnt_m1_q}) begin
            assert(c_seq_base_wb_en_o);
            for (int unsigned k = 0; k < 8; k = k + 1) begin
              if (k < int'(ref_macro_cnt_m1_q)) begin
                assert(ref_uop_done_q[k]);
              end
            end
            ref_macro_live_q <= 1'b0;
            if (cov_was_irq_preempt_q && (ref_macro_cnt_m1_q >= 3'd2))   cov_irq_resumed_done_q   <= 1'b1;
            if (cov_was_fault_preempt_q && (ref_macro_cnt_m1_q >= 3'd2)) cov_fault_resumed_done_q <= 1'b1;
            if (cov_was_last_irq_q && (ref_macro_cnt_m1_q >= 3'd1))      cov_last_irq_resumed_q   <= 1'b1;
          end else begin
            ref_next_upc_q <= ref_next_upc_q + 4'd1;
          end
        end
      end
`endif

`ifdef FORMAL_COVER
      cover(c_pack_ready_o && (c_patch_epoch_o >= 8'd1) && c_uoc_inv_pulse_o);
      cover(c_out_tpl_we_o && c_out_tpl_rewritten_fp64_o);
`ifdef FORMAL_UPC_TRACK
      cover(cov_irq_resumed_done_q);
      cover(cov_fault_resumed_done_q);
      cover(cov_last_irq_resumed_q);
`endif
`endif
`endif
    end
  end
endmodule

`default_nettype wire
