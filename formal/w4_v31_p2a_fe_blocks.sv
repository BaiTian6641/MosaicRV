// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// formal/w4_v31_p2a_fe_blocks.sv -- SymbiYosys Formal Verification Harness for
// W4 Chimera-Omni v3.1 Phase 2A Shared-Track Frontend Building Blocks (v2):
//   - SEL_HOOK   : mosaic_slot0_hook_cam (lock immutability, priv isolation,
//                  P2-3 target_slot != 0 guard, lowest-index priority; kills
//                  LOCK_BYPASS & PRIV_IGNORE)
//   - SEL_BNDRY  : mosaic_chimera_bndry_predec (P0-2 epoch/slot/in-flight
//                  repair immunity, P1-4 beat-order abort, P2-3 valid+slot
//                  SRAM gating, SMC/slot-switch/flush completeness; kills
//                  SMC_NOOP & SLOT_MIX)
//   - SEL_D0     : mosaic_chimera_d0_slicer (2-stage II=1 + 1B/cycle micro-FSM,
//                  zero-deadlock, byte conservation, contiguous offsets,
//                  P0-1 mathematically sound `repair_bndry_bits_o` invariant;
//                  kills DROP_LAST_BYTE)
//   - SEL_USTATE : mosaic_chimera_microstate (2-stage II=1 output-lane aligned
//                  Stack-RAT/pred/defer, P0-3 illegal branch-in-delay-slot,
//                  P0-4 output-lane ckpt, P1-3 advance_i==0 guard & partial
//                  accept, P2-2 zero-residue pred_mask; kills CKPT_CORRUPT)
// ============================================================================

`resetall
`default_nettype none

`ifdef SEL_HOOK
module w4_v31_p2a_fe_blocks_formal #(
    parameter int unsigned F_LANES = 4
) (
    input  logic                     clk_i,
    input  logic                     rst_n_i,
    input  logic                     cfg_we_i,
    input  logic [3:0]               cfg_idx_i,
    input  logic                     cfg_valid_i,
    input  logic [31:0]              cfg_mask_i,
    input  logic [31:0]              cfg_match_i,
    input  logic [1:0]               cfg_target_slot_i,
    input  logic [9:0]               cfg_rule_tag_i,
    input  logic                     cfg_allow_u_i,
    input  logic                     cfg_allow_s_i,
    input  logic                     cfg_lock_i,
    input  logic [F_LANES-1:0]       insn_valid_i,
    input  logic [F_LANES-1:0][31:0] insn_i,
    input  logic [1:0]               priv_i,
    input  logic [3:0]               p_idx_i,
    input  logic [1:0]               p_lane_i
);
  logic                     cfg_locked_o;
  logic [F_LANES-1:0]       hook_hit_o;
  logic [F_LANES-1:0][1:0]  hook_target_slot_o;
  logic [F_LANES-1:0][9:0]  hook_rule_tag_o;
  logic [F_LANES-1:0][3:0]  hook_match_idx_o;

  mosaic_slot0_hook_cam #(
      .ENTRIES (16),
      .LANES   (F_LANES),
      .TAG_W   (10)
  ) u_hook (
      .clk_i              (clk_i),
      .rst_n_i            (rst_n_i),
      .cfg_we_i           (cfg_we_i),
      .cfg_idx_i          (cfg_idx_i),
      .cfg_valid_i        (cfg_valid_i),
      .cfg_mask_i         (cfg_mask_i),
      .cfg_match_i        (cfg_match_i),
      .cfg_target_slot_i  (cfg_target_slot_i),
      .cfg_rule_tag_i     (cfg_rule_tag_i),
      .cfg_allow_u_i      (cfg_allow_u_i),
      .cfg_allow_s_i      (cfg_allow_s_i),
      .cfg_lock_i         (cfg_lock_i),
      .cfg_locked_o       (cfg_locked_o),
      .insn_valid_i       (insn_valid_i),
      .insn_i             (insn_i),
      .priv_i             (priv_i),
      .hook_hit_o         (hook_hit_o),
      .hook_target_slot_o (hook_target_slot_o),
      .hook_rule_tag_o    (hook_rule_tag_o),
      .hook_match_idx_o   (hook_match_idx_o)
  );

  logic f_past_valid = 1'b0;
  always_ff @(posedge clk_i) f_past_valid <= 1'b1;

  always_ff @(posedge clk_i) begin
    if (f_past_valid) assume(p_idx_i == $past(p_idx_i));
  end

`ifdef FORMAL_INIT_RESET
  always_comb begin
    if (!f_past_valid) assume(!rst_n_i);
  end
`endif

  always_comb begin : comb_hook_props
    for (int l = 0; l < int'(F_LANES); l = l + 1) begin
      if (!insn_valid_i[l]) begin
        assert(!hook_hit_o[l]);
        assert(hook_target_slot_o[l] == 2'd0);
        assert(hook_rule_tag_o[l] == 10'd0);
        assert(hook_match_idx_o[l] == 4'd0);
      end

      // Privilege fail-closed: M-mode (2'b11) and reserved (2'b10) NEVER match
      if (priv_i == 2'b10 || priv_i == 2'b11) begin
        assert(!hook_hit_o[l]);
      end

      // Hit soundness + privilege isolation + P2-3 target_slot != 0 (kills PRIV_IGNORE)
      if (hook_hit_o[l]) begin
        logic [3:0] w_idx;
        w_idx = hook_match_idx_o[l];
        assert(insn_valid_i[l]);
        assert(u_hook.valid_q[w_idx]);
        assert(hook_target_slot_o[l] != 2'b00);
        if (priv_i == 2'b00) assert(u_hook.allow_u_q[w_idx]);
        if (priv_i == 2'b01) assert(u_hook.allow_s_q[w_idx]);
        assert(priv_i == 2'b00 || priv_i == 2'b01);
        assert(((insn_i[l] ^ u_hook.match_q[w_idx]) & u_hook.mask_q[w_idx]) == 32'd0);
        assert(hook_target_slot_o[l] == u_hook.target_slot_q[w_idx]);
        assert(hook_rule_tag_o[l] == u_hook.rule_tag_q[w_idx]);
      end else begin
        assert(hook_target_slot_o[l] == 2'd0);
        assert(hook_rule_tag_o[l] == 10'd0);
        assert(hook_match_idx_o[l] == 4'd0);
      end

      // Completeness & strict lowest-index priority checked on symbolic lane `p_lane_i`
      if ((F_LANES == 1) || (2'(l) == p_lane_i)) begin
        for (int e = 0; e < 16; e = e + 1) begin
          logic e_priv_ok;
          logic e_matches;
          e_priv_ok = ((priv_i == 2'b00) && u_hook.allow_u_q[e]) ||
                      ((priv_i == 2'b01) && u_hook.allow_s_q[e]);
          e_matches = insn_valid_i[l] && u_hook.valid_q[e] && e_priv_ok &&
                      (u_hook.target_slot_q[e] != 2'b00) &&
                      (((insn_i[l] ^ u_hook.match_q[e]) & u_hook.mask_q[e]) == 32'd0);
          if (e_matches) begin
            assert(hook_hit_o[l]);
            assert(hook_match_idx_o[l] <= 4'(e));
          end
        end
      end
    end
  end

  always_ff @(posedge clk_i) begin : ff_hook_seq_props
    if (f_past_valid) begin
      if (!$past(rst_n_i)) begin
        assert(!cfg_locked_o);
        assert(u_hook.valid_q == 16'd0);
      end else begin
        // Sticky lock monotonicity & entry immutability (kills LOCK_BYPASS)
        if ($past(cfg_locked_o)) begin
          assert(cfg_locked_o == 1'b1);
          assert(u_hook.valid_q[p_idx_i]       == $past(u_hook.valid_q[p_idx_i]));
          assert(u_hook.mask_q[p_idx_i]        == $past(u_hook.mask_q[p_idx_i]));
          assert(u_hook.match_q[p_idx_i]       == $past(u_hook.match_q[p_idx_i]));
          assert(u_hook.target_slot_q[p_idx_i] == $past(u_hook.target_slot_q[p_idx_i]));
          assert(u_hook.rule_tag_q[p_idx_i]    == $past(u_hook.rule_tag_q[p_idx_i]));
          assert(u_hook.allow_u_q[p_idx_i]     == $past(u_hook.allow_u_q[p_idx_i]));
          assert(u_hook.allow_s_q[p_idx_i]     == $past(u_hook.allow_s_q[p_idx_i]));
        end
        if ($past(cfg_lock_i)) begin
          assert(cfg_locked_o == 1'b1);
        end
        // P2-3: Writing target_slot==0 never activates entry
        if ($past(!cfg_locked_o && cfg_we_i && (cfg_target_slot_i == 2'b00))) begin
          assert(!u_hook.valid_q[$past(cfg_idx_i)]);
        end
      end
    end
  end

`ifdef FORMAL_COVER
  always_ff @(posedge clk_i) begin : ff_hook_cover
    if (f_past_valid && rst_n_i) begin
      cover(cfg_locked_o && cfg_we_i);
      cover(hook_hit_o == 4'b1111 && priv_i == 2'b00);
      cover(hook_hit_o[0] && hook_match_idx_o[0] == 4'd15 && priv_i == 2'b01);
    end
  end
`endif
endmodule : w4_v31_p2a_fe_blocks_formal

`elsif SEL_BNDRY
module w4_v31_p2a_fe_blocks_formal (
    input  logic         clk_i,
    input  logic         rst_n_i,
    input  logic [1:0]   mode_i,
    input  logic         lut_we_i,
    input  logic [3:0]   lut_addr_i,
    input  logic [5:0]   lut_wdata_i,
    input  logic         d0_lut_req_i,
    input  logic [3:0]   d0_lut_addr0_i,
    input  logic         refill_valid_i,
    input  logic [1:0]   refill_beat_i,
    input  logic [2:0]   refill_line_idx_i,
    input  logic [127:0] refill_data_i,
    input  logic [2:0]   refill_slot_id_i,
    input  logic         slot_switch_i,
    input  logic [2:0]   slot_switch_id_i,
    input  logic         flush_all_i,
    input  logic         smc_inv_valid_i,
    input  logic [2:0]   smc_inv_line_idx_i,
    input  logic         repair_valid_i,
    input  logic [2:0]   repair_line_idx_i,
    input  logic [2:0]   repair_slot_id_i,
    input  logic [7:0]   repair_epoch_i,
    input  logic [63:0]  repair_bndry_bits_i,
    input  logic         rd_en_i,
    input  logic [2:0]   rd_line_idx_i,
    input  logic [2:0]   rd_slot_id_i,
    input  logic [2:0]   p_line_i
);
  localparam int unsigned F_LINES = 8;

  logic [5:0]  d0_lut_desc0_o;
  logic        refill_busy_o;
  logic        refill_ready_o;
  logic        refill_drop_o;
  logic        refill_commit_o;
  logic        repair_ready_o;
  logic        rd_ready_o;
  logic        rd_valid_o;
  logic [63:0] rd_bndry_bits_o;
  logic [7:0]  rd_epoch_o;
  logic [2:0]  active_slot_id_o;
  logic [7:0]  active_epoch_o;

  mosaic_chimera_bndry_predec #(
      .LINES         (F_LINES),
      .USE_HARD_SRAM (1'b0),
      .SLOT_ID_W     (3),
      .LUT_IDX_W     (4),
      .EPOCH_W       (8)
  ) u_bndry (
      .clk_i               (clk_i),
      .rst_n_i             (rst_n_i),
      .mode_i              (mode_i),
      .lut_we_i            (lut_we_i),
      .lut_addr_i          (lut_addr_i),
      .lut_wdata_i         (lut_wdata_i),
      .d0_lut_req_i        (d0_lut_req_i),
      .d0_lut_addr0_i      (d0_lut_addr0_i),
      .d0_lut_desc0_o      (d0_lut_desc0_o),
      .refill_valid_i      (refill_valid_i),
      .refill_beat_i       (refill_beat_i),
      .refill_line_idx_i   (refill_line_idx_i),
      .refill_data_i       (refill_data_i),
      .refill_slot_id_i    (refill_slot_id_i),
      .refill_busy_o       (refill_busy_o),
      .refill_ready_o      (refill_ready_o),
      .refill_drop_o       (refill_drop_o),
      .refill_commit_o     (refill_commit_o),
      .slot_switch_i       (slot_switch_i),
      .slot_switch_id_i    (slot_switch_id_i),
      .flush_all_i         (flush_all_i),
      .smc_inv_valid_i     (smc_inv_valid_i),
      .smc_inv_line_idx_i  (smc_inv_line_idx_i),
      .repair_valid_i      (repair_valid_i),
      .repair_line_idx_i   (repair_line_idx_i),
      .repair_slot_id_i    (repair_slot_id_i),
      .repair_epoch_i      (repair_epoch_i),
      .repair_bndry_bits_i (repair_bndry_bits_i),
      .repair_ready_o      (repair_ready_o),
      .rd_en_i             (rd_en_i),
      .rd_line_idx_i       (rd_line_idx_i),
      .rd_slot_id_i        (rd_slot_id_i),
      .rd_ready_o          (rd_ready_o),
      .rd_valid_o          (rd_valid_o),
      .rd_bndry_bits_o     (rd_bndry_bits_o),
      .rd_epoch_o          (rd_epoch_o),
      .active_slot_id_o    (active_slot_id_o),
      .active_epoch_o      (active_epoch_o)
  );

  logic f_past_valid = 1'b0;
  always_ff @(posedge clk_i) f_past_valid <= 1'b1;

  always_ff @(posedge clk_i) begin
    if (f_past_valid) assume(p_line_i == $past(p_line_i));
  end

`ifdef FORMAL_INIT_RESET
  always_comb begin
    if (!f_past_valid) assume(!rst_n_i);
  end
`endif

  always_comb begin : comb_bndry_props
    // Zero-masking of invalid reads (H0 == H1 safety invariant)
    if (!rd_valid_o) begin
      assert(rd_bndry_bits_o == 64'd0);
    end

    // Live SMC single-line read bypass (kills SMC_NOOP)
    if (smc_inv_valid_i && (smc_inv_line_idx_i == u_bndry.rd_line_idx_q)) begin
      assert(!rd_valid_o);
      assert(rd_bndry_bits_o == 64'd0);
    end

    // R2-P0-1: Live capacity-eviction beat-0 kills returning read response to evicted line
    if (u_bndry.refill_evict_c && (refill_line_idx_i == u_bndry.rd_line_idx_q)) begin
      assert(!rd_valid_o);
      assert(rd_bndry_bits_o == 64'd0);
    end

    // R2-P0-2: refill_ready_o is exact complement of refill_busy_o
    assert(refill_ready_o == !refill_busy_o);

    // Live slot_switch / flush_all read kill
    if (slot_switch_i || flush_all_i) begin
      assert(!rd_valid_o);
      assert(rd_bndry_bits_o == 64'd0);
    end

    // Slot isolation on read return (kills SLOT_MIX)
    if (u_bndry.rd_slot_id_q != active_slot_id_o) begin
      assert(!rd_valid_o);
      assert(rd_bndry_bits_o == 64'd0);
    end

    // Shared LenLUT port priority guarantee: D0 always gets exact descriptor when requesting
    if (d0_lut_req_i || !u_bndry.sc_active_q) begin
      assert(d0_lut_desc0_o == u_bndry.len_lut_q[d0_lut_addr0_i]);
    end

    // P0-2 + R2-P0-1: Stale-slot, stale-epoch, in-flight, evicted, or SMC-hit repair MUST NEVER commit!
    if (repair_valid_i) begin
      if ((repair_slot_id_i != active_slot_id_o) ||
          (repair_epoch_i != active_epoch_o) ||
          u_bndry.repair_line_inflight_c ||
          (u_bndry.refill_evict_c && (refill_line_idx_i == repair_line_idx_i)) ||
          (smc_inv_valid_i && (smc_inv_line_idx_i == repair_line_idx_i)) ||
          slot_switch_i || flush_all_i) begin
        assert(!u_bndry.repair_commit_c);
      end
    end

    // P2-3: Invalid or mismatched-slot read NEVER triggers bank conflict or SRAM CE
    if (rd_en_i && (!u_bndry.bndry_eff_valid_w[rd_line_idx_i] || (rd_slot_id_i != active_slot_id_o))) begin
      assert(rd_ready_o == 1'b1);
      if (!u_bndry.bank_we_c[u_bndry.rd_bank_c]) begin
        assert(!u_bndry.bank_ce_c[u_bndry.rd_bank_c]);
      end
    end
  end

  always_ff @(posedge clk_i) begin : ff_bndry_seq_props
    if (f_past_valid) begin
      if (!$past(rst_n_i)) begin
        assert(u_bndry.bndry_eff_valid_w == {F_LINES{1'b0}});
        assert(active_slot_id_o == 3'd0);
        assert(active_epoch_o == 8'd0);
        assert(!rd_valid_o);
        assert(!refill_drop_o);
      end else begin
        // Inductive read-pending valid invariant (holds after every post-reset clock edge!)
        if (u_bndry.rd_pending_q) begin
          assert(u_bndry.bndry_eff_valid_w[u_bndry.rd_line_idx_q]);
        end

        // P0-2 + R2-P0-1: Monotonic coherence epoch bump on SMC / slot_switch / flush_all / beat-0 evict
        if ($past(smc_inv_valid_i || slot_switch_i || flush_all_i || u_bndry.refill_evict_c)) begin
          assert(active_epoch_o == ($past(active_epoch_o) + 8'd1));
        end else begin
          assert(active_epoch_o == $past(active_epoch_o));
        end

        // R2-P0-1: Active-slot beat-0 capacity eviction clears target line valid bit in 1 cycle
        if ($past(u_bndry.refill_evict_c)) begin
          assert(u_bndry.bndry_eff_valid_w[$past(refill_line_idx_i)] == 1'b0);
        end

        // R2-P0-2: refill_drop_o is exact 1-cycle pulse on overlapping VAR_LUT beat-0 while busy
        assert(refill_drop_o == $past(!slot_switch_i && !flush_all_i && u_bndry.var_drop_c));

        // R2-P1-1: Stale-slot refill beats NEVER bump epoch, drop, or kill active scan!
        if ($past(!slot_switch_i && !flush_all_i && !smc_inv_valid_i &&
                  refill_valid_i && (refill_slot_id_i != active_slot_id_o))) begin
          assert(active_epoch_o == $past(active_epoch_o));
          assert(!refill_drop_o);
          if ($past(u_bndry.sc_active_q && !(u_bndry.sc_issue_c && (u_bndry.sc_byte_q == 6'd63)))) begin
            assert(u_bndry.sc_active_q);
            assert(u_bndry.sc_line_q == $past(u_bndry.sc_line_q));
          end
        end

        // R2-P2-1: Same-cycle VAR_LUT byte-63 + FIXED beat-3 collision holds S1 for T+1 commit!
        if ($past(u_bndry.var_commit_stall_c && !slot_switch_i && !flush_all_i)) begin
          assert(u_bndry.s1_valid_q);
          assert(u_bndry.s1_byte_q == 6'd63);
          assert(u_bndry.s1_line_q == $past(u_bndry.s1_line_q));
        end

        // 1-cycle complete clear on slot_switch or flush_all (kills SLOT_MIX)
        if ($past(slot_switch_i || flush_all_i)) begin
          assert(u_bndry.bndry_eff_valid_w == {F_LINES{1'b0}});
        end
        if ($past(slot_switch_i)) begin
          assert(active_slot_id_o == $past(slot_switch_id_i));
        end

        // 1-cycle single-line SMC invalidation completeness (kills SMC_NOOP)
        if ($past(!slot_switch_i && !flush_all_i && smc_inv_valid_i)) begin
          assert(u_bndry.bndry_eff_valid_w[$past(smc_inv_line_idx_i)] == 1'b0);
          if ((p_line_i != $past(smc_inv_line_idx_i)) &&
              !$past(u_bndry.refill_evict_c && (refill_line_idx_i == p_line_i)) &&
              $past(u_bndry.bndry_eff_valid_w[p_line_i])) begin
            assert(u_bndry.bndry_eff_valid_w[p_line_i] == 1'b1);
          end
        end

        // Stale-slot refill must never validate an invalid line (kills SLOT_MIX)
        if ($past(!slot_switch_i && !flush_all_i && refill_valid_i && (refill_beat_i == 2'd3) &&
                  (refill_slot_id_i != active_slot_id_o) && !u_bndry.repair_commit_c &&
                  !u_bndry.var_commit_c && !u_bndry.bndry_eff_valid_w[refill_line_idx_i])) begin
          assert(u_bndry.bndry_eff_valid_w[$past(refill_line_idx_i)] == 1'b0);
        end

        // P1-4: Unexpected/interleaved beat during active capture aborts immediately
        if ($past(!slot_switch_i && !flush_all_i && u_bndry.refill_active_in_c &&
                  (refill_beat_i != 2'd0) && u_bndry.in_active_q && !u_bndry.in_beat_ok_c)) begin
          assert(!u_bndry.in_active_q);
          if ($past(u_bndry.in_mode_q == 2'd2)) begin
            assert(!u_bndry.sc_active_q && !u_bndry.s1_valid_q);
          end
          assert(!$past(u_bndry.fixed_commit_c));
        end

        // Same-cycle read + SMC or eviction on same line must return invalid next cycle
        if ($past((smc_inv_valid_i && rd_en_i && (rd_line_idx_i == smc_inv_line_idx_i)) ||
                  (u_bndry.refill_evict_c && rd_en_i && (rd_line_idx_i == refill_line_idx_i)))) begin
          assert(!rd_valid_o);
        end
      end
    end
  end

`ifdef FORMAL_COVER
  always_ff @(posedge clk_i) begin : ff_bndry_cover
    if (f_past_valid && rst_n_i) begin
      cover(rd_valid_o && rd_bndry_bits_o == 64'h1111_1111_1111_1111);
      cover(rd_valid_o && rd_bndry_bits_o == 64'h5555_5555_5555_5555);
      cover(smc_inv_valid_i && u_bndry.bndry_eff_valid_w[smc_inv_line_idx_i]);
      cover(slot_switch_i && (u_bndry.bndry_eff_valid_w != 0));
      cover(u_bndry.repair_commit_c);
      cover(refill_drop_o);
    end
  end
`endif
endmodule : w4_v31_p2a_fe_blocks_formal

`elsif SEL_D0
module w4_v31_p2a_fe_blocks_formal (
    input  logic              clk_i,
    input  logic              rst_n_i,
    input  logic              req_valid_i,
    input  logic              resp_ready_i,
    input  logic              flush_i,
    input  logic [511:0]      line_data_i,
    input  logic [5:0]        pc_off_i,
    input  logic              bndry_valid_i,
    input  logic [63:0]       bndry_bits_i,
    input  logic [1:0]        mode_i,
    input  logic              endian_swap_i,
    input  logic [3:0][5:0]   len_lut_i,
    input  logic              prev_straddle_valid_i,
    input  logic [119:0]      prev_straddle_bytes_i,
    input  logic [3:0]        prev_straddle_len_i,
    input  logic [3:0]        prev_straddle_need_i,
    input  logic [5:0]        p_a_i,
    input  logic [5:0]        p_b_i
);
  logic              busy_o;
  logic              resp_valid_o;
  logic              lut_rd_req_o;
  logic [1:0]        lut_rd_addr0_o;
  logic [5:0]        lut_rd_desc0_i;
  logic [3:0]        out_valid_o;
  logic [3:0]        out_straddled_o;
  logic [3:0][5:0]   out_off_o;
  logic [3:0][3:0]   out_len_o;
  logic [3:0][127:0] out_bytes_o;
  logic [6:0]        next_off_o;
  logic              line_done_o;
  logic              straddle_valid_o;
  logic [119:0]      straddle_bytes_o;
  logic [3:0]        straddle_len_o;
  logic [3:0]        straddle_need_o;
  logic              repair_valid_o;
  logic [63:0]       repair_bndry_bits_o;

  assign lut_rd_desc0_i = len_lut_i[lut_rd_addr0_o];

  mosaic_chimera_d0_slicer #(
      .LUT_IDX_W (2)
  ) u_d0 (
      .clk_i                 (clk_i),
      .rst_n_i               (rst_n_i),
      .req_valid_i           (req_valid_i),
      .resp_ready_i          (resp_ready_i),
      .flush_i               (flush_i),
      .busy_o                (busy_o),
      .resp_valid_o          (resp_valid_o),
      .line_data_i           (line_data_i),
      .pc_off_i              (pc_off_i),
      .bndry_valid_i         (bndry_valid_i),
      .bndry_bits_i          (bndry_bits_i),
      .mode_i                (mode_i),
      .endian_swap_i         (endian_swap_i),
      .lut_rd_req_o          (lut_rd_req_o),
      .lut_rd_addr0_o        (lut_rd_addr0_o),
      .lut_rd_desc0_i        (lut_rd_desc0_i),
      .prev_straddle_valid_i (prev_straddle_valid_i),
      .prev_straddle_bytes_i (prev_straddle_bytes_i),
      .prev_straddle_len_i   (prev_straddle_len_i),
      .prev_straddle_need_i  (prev_straddle_need_i),
      .out_valid_o           (out_valid_o),
      .out_straddled_o       (out_straddled_o),
      .out_off_o             (out_off_o),
      .out_len_o             (out_len_o),
      .out_bytes_o           (out_bytes_o),
      .next_off_o            (next_off_o),
      .line_done_o           (line_done_o),
      .straddle_valid_o      (straddle_valid_o),
      .straddle_bytes_o      (straddle_bytes_o),
      .straddle_len_o        (straddle_len_o),
      .straddle_need_o       (straddle_need_o),
      .repair_valid_o        (repair_valid_o),
      .repair_bndry_bits_o   (repair_bndry_bits_o)
  );

  logic f_past_valid = 1'b0;
  always_ff @(posedge clk_i) f_past_valid <= 1'b1;

  always_comb begin
    if (!f_past_valid) assume(!rst_n_i);
  end

  // Keep symbolic LUT & pair (p_a_i, p_b_i) stable across multi-cycle micro-FSM trace
  always_ff @(posedge clk_i) begin
    if (f_past_valid) begin
      assume(len_lut_i == $past(len_lut_i));
      assume(p_a_i == $past(p_a_i));
      assume(p_b_i == $past(p_b_i));
    end
  end

  // Legal request preconditions when launching a new slice
`ifdef CHECK_P01_SOUND_REPAIR
  logic [3:0] f_cyc_q = 4'd0;
  always_ff @(posedge clk_i) begin
    if (f_cyc_q != 4'hF) f_cyc_q <= f_cyc_q + 4'd1;
  end
  always_comb begin : comb_d0_p01_focus
    if (f_cyc_q == 4'd0) begin
      assume(!rst_n_i);
    end else begin
      assume(rst_n_i);
      assume(!flush_i);
      assume(resp_ready_i);
      assume(mode_i == 2'd2);
      assume(!prev_straddle_valid_i);
      assume(req_valid_i == (f_cyc_q == 4'd1));
      // Only low 2 bits per byte index LUT_IDX_W=2; zero upper 6 bits to keep SAT miter lean
      for (int b = 0; b < 64; b = b + 1) begin
        assume(line_data_i[b*8 + 2 +: 6] == 6'd0);
      end
    end
  end
`endif

  always_comb begin : comb_d0_assumes
    if (rst_n_i && req_valid_i && !busy_o && !flush_i && prev_straddle_valid_i) begin
      assume(pc_off_i == 6'd0);
      assume(prev_straddle_len_i >= 4'd1 && prev_straddle_len_i <= 4'd14);
      assume((prev_straddle_need_i == 4'd0) ||
             (({1'b0, prev_straddle_len_i} + {1'b0, prev_straddle_need_i}) <= 5'd15));
      if (mode_i == 2'd0 || mode_i == 2'd3) begin
        assume(prev_straddle_len_i <= 4'd3);
      end
      if (mode_i == 2'd1) begin
        assume(prev_straddle_len_i == 4'd1);
      end
    end
  end

  // Ghost request metadata snapshot captured on every launch (`req_valid_i && !busy_o && !flush_i`)
  logic [511:0] g_line_q;
  logic [5:0]   g_pc_off_q;
  logic         g_bndry_v_q;
  logic [63:0]  g_bndry_bits_q;
  logic [1:0]   g_mode_q;
  logic         g_prev_v_q;
  logic [3:0]   g_prev_len_q;

  always_ff @(posedge clk_i) begin : ff_d0_ghost
    if (!rst_n_i || flush_i) begin
      g_line_q       <= 512'd0;
      g_pc_off_q     <= 6'd0;
      g_bndry_v_q    <= 1'b0;
      g_bndry_bits_q <= 64'd0;
      g_mode_q       <= 2'd0;
      g_prev_v_q     <= 1'b0;
      g_prev_len_q   <= 4'd0;
    end else if (req_valid_i && !busy_o) begin
      g_line_q       <= line_data_i;
      g_pc_off_q     <= pc_off_i;
      g_bndry_v_q    <= bndry_valid_i;
      g_bndry_bits_q <= bndry_bits_i;
      g_mode_q       <= mode_i;
      g_prev_v_q     <= prev_straddle_valid_i;
      g_prev_len_q   <= prev_straddle_len_i;
    end
  end

  // R2-P2-2: Response backpressure (`resp_valid_o && !resp_ready_i`) holds Stage D0b bit-exact!
  always_ff @(posedge clk_i) begin : ff_d0_backpressure_prop
    if (f_past_valid && rst_n_i && !flush_i && $past(rst_n_i && !flush_i && resp_valid_o && !resp_ready_i)) begin
      assert(resp_valid_o);
      assert(out_valid_o         == $past(out_valid_o));
      assert(out_off_o           == $past(out_off_o));
      assert(out_len_o           == $past(out_len_o));
      assert(next_off_o          == $past(next_off_o));
      assert(straddle_valid_o    == $past(straddle_valid_o));
      assert(repair_valid_o      == $past(repair_valid_o));
      assert(repair_bndry_bits_o == $past(repair_bndry_bits_o));
    end
  end

`ifdef CHECK_P01_SOUND_REPAIR
  // Golden 14-prefix + has_aux length model for P0-1 repair soundness proof
  // Single pre-shift extraction of 15x2b window slashes SAT miter depth ~5x!
  function automatic logic [4:0] golden_var_len4(
      input logic [511:0]    line_w,
      input logic [5:0]      pos,
      input logic [3:0][5:0] lut
  );
    logic [6:0]       avail;
    logic [14:0][1:0] win_a;
    logic [14:0][5:0] desc_a;
    logic [3:0]       pcnt;
    logic [3:0]       pext;
    logic             done;
    logic             known;
    logic [3:0]       len_r;
    logic [5:0]       d;
    logic [3:0]       braw, base_c, base_aux_c;
    logic [5:0]       sum_btot, sum_tot;
    logic [4:0]       sum_pext;
    logic [5:0]       aux_d;

    avail = 7'd64 - {1'b0, pos};
    for (int i = 0; i < 15; i = i + 1) begin
      logic [6:0] idx;
      idx       = {1'b0, pos} + 7'(i);
      win_a[i]  = (idx < 7'd64) ? line_w[idx[5:0]*8 +: 2] : 2'd0;
      desc_a[i] = lut[win_a[i]];
    end

    pcnt  = 4'd0;
    pext  = 4'd0;
    done  = 1'b0;
    known = 1'b0;
    len_r = 4'd15;

    for (int p = 0; p < 15; p = p + 1) begin
      if (!done) begin
        if (7'(p) >= avail) begin
          done  = 1'b1;
          known = 1'b0;
          len_r = 4'd15;
        end else begin
          d    = desc_a[p];
          braw = d[3:0];
          if (d[5] && (p < 14)) begin
            pcnt     = pcnt + 4'd1;
            sum_pext = {1'b0, pext} + {1'b0, braw};
            pext     = (sum_pext >= 5'd15) ? 4'd15 : sum_pext[3:0];
          end else begin
            base_c     = (braw == 4'd0) ? 4'd1 : braw;
            base_aux_c = (base_c < 4'd2) ? 4'd2 : base_c;
            if (!d[5] && d[4] && (p < 14)) begin
              if (7'(p + 1) >= avail) begin
                done  = 1'b1;
                known = 1'b0;
                len_r = 4'd15;
              end else begin
                sum_btot = {2'd0, pcnt} + {2'd0, base_aux_c} + {2'd0, pext};
                if (sum_btot >= 6'd15) sum_btot = 6'd15;
                aux_d    = desc_a[p + 1];
                sum_tot  = sum_btot + {2'd0, aux_d[3:0]};
                done     = 1'b1;
                known    = 1'b1;
                len_r    = (sum_tot >= 6'd15) ? 4'd15 : ((sum_tot == 6'd0) ? 4'd1 : sum_tot[3:0]);
              end
            end else begin
              sum_tot = {2'd0, pcnt} + {2'd0, base_c} + {2'd0, pext};
              done    = 1'b1;
              known   = 1'b1;
              len_r   = (sum_tot >= 6'd15) ? 4'd15 : ((sum_tot == 6'd0) ? 4'd1 : sum_tot[3:0]);
            end
          end
        end
      end
    end
    return {known, len_r};
  endfunction
`endif

  always_comb begin : comb_d0_props
    logic [6:0] sum_len;
    sum_len = 7'd0;

    if (f_past_valid && resp_valid_o) begin
      // 1. Zero-deadlock & strict forward progress
      if (!g_prev_v_q) begin
        assert(next_off_o > {1'b0, g_pc_off_q});
      end else begin
        assert(next_off_o >= 7'd1);
        assert(out_valid_o[0]);
        assert(out_straddled_o[0]);
      end
      assert(next_off_o <= 7'd64);
      assert(out_valid_o[0] || straddle_valid_o);
      assert(line_done_o == (next_off_o == 7'd64));

      // 2. Contiguous valid mask & valid length bounds (1..15)
      assert(out_valid_o == 4'b0000 || out_valid_o == 4'b0001 ||
             out_valid_o == 4'b0011 || out_valid_o == 4'b0111 ||
             out_valid_o == 4'b1111);
      for (int l = 0; l < 4; l = l + 1) begin
        if (out_valid_o[l]) begin
          assert(out_len_o[l] >= 4'd1 && out_len_o[l] <= 4'd15);
        end else begin
          assert(out_len_o[l] == 4'd0);
`ifdef CHECK_D0_BYTES
          assert(out_bytes_o[l] == 128'd0);
`endif
        end
        if (l > 0) begin
          assert(!out_straddled_o[l]);
        end
      end

      if (straddle_valid_o) begin
        assert(line_done_o);
        assert(next_off_o == 7'd64);
        assert(straddle_len_o >= 4'd1 && straddle_len_o <= 4'd14);
      end else begin
        assert(straddle_len_o == 4'd0);
      end

      // 3. Exact Byte-Conservation (kills MOSAIC_D0_MUTANT_DROP_LAST_BYTE!)
      sum_len = (out_valid_o[0] ? {3'd0, out_len_o[0]} : 7'd0) +
                (out_valid_o[1] ? {3'd0, out_len_o[1]} : 7'd0) +
                (out_valid_o[2] ? {3'd0, out_len_o[2]} : 7'd0) +
                (out_valid_o[3] ? {3'd0, out_len_o[3]} : 7'd0) +
                (straddle_valid_o ? {3'd0, straddle_len_o} : 7'd0);

      if (!g_prev_v_q) begin
        assert(sum_len == (next_off_o - {1'b0, g_pc_off_q}));
      end else begin
        assert(sum_len == ({3'd0, g_prev_len_q} + next_off_o));
      end

      // 4. Contiguous non-overlapping instruction offsets (zero skips, zero duplicates)
      if (!g_prev_v_q) begin
        if (out_valid_o[0]) begin
          assert(out_off_o[0] == g_pc_off_q);
          assert(!out_straddled_o[0]);
        end
        for (int l = 1; l < 4; l = l + 1) begin
          if (out_valid_o[l]) begin
            assert({1'b0, out_off_o[l]} == ({1'b0, out_off_o[l-1]} + {3'd0, out_len_o[l-1]}));
          end
        end
      end else begin
        assert(out_off_o[0] == 6'(7'd64 - {3'd0, g_prev_len_q}));
        if (out_valid_o[1]) begin
          assert({1'b0, out_off_o[1]} == ({3'd0, out_len_o[0]} - {3'd0, g_prev_len_q}));
        end
        for (int l = 2; l < 4; l = l + 1) begin
          if (out_valid_o[l]) begin
            assert({1'b0, out_off_o[l]} == ({1'b0, out_off_o[l-1]} + {3'd0, out_len_o[l-1]}));
          end
        end
      end

      // 5. P0-1 Sound `repair_bndry_bits_o` Proof
      if (repair_valid_o) begin
        assert(g_mode_q == 2'd2 && !g_prev_v_q);
        assert(repair_bndry_bits_o[g_pc_off_q] == 1'b1);
`ifdef CHECK_P01_SOUND_REPAIR
        if ((p_a_i < p_b_i) && (({1'b0, p_b_i} - {1'b0, p_a_i}) <= 7'd15)) begin
          logic adj_in_rep;
          logic adj_in_orig;
          logic [4:0] gl;
          adj_in_rep  = repair_bndry_bits_o[p_a_i] && repair_bndry_bits_o[p_b_i];
          adj_in_orig = g_bndry_v_q && g_bndry_bits_q[p_a_i] && g_bndry_bits_q[p_b_i];
          for (int k = 0; k < 64; k = k + 1) begin
            if ((6'(k) > p_a_i) && (6'(k) < p_b_i)) begin
              if (repair_bndry_bits_o[k]) adj_in_rep  = 1'b0;
              if (g_bndry_bits_q[k])      adj_in_orig = 1'b0;
            end
          end
          gl = golden_var_len4(g_line_q, p_a_i, len_lut_i);
          // Soundness preservation: assuming input `g_bndry_bits_q` had no unsound adjacent pairs,
          // EVERY adjacent pair `(p_a_i, p_b_i)` (`<= 15B`) in `repair_bndry_bits_o` is 100% sound!
          if (adj_in_orig) begin
            assume(gl == {1'b1, 4'(p_b_i - p_a_i)});
          end
          if (adj_in_rep) begin
            assert(gl == {1'b1, 4'(p_b_i - p_a_i)});
          end
        end
`endif
      end
    end else if (f_past_valid) begin
      assert(out_valid_o == 4'b0000);
      assert(!straddle_valid_o);
      assert(!repair_valid_o);
    end
  end

`ifdef FORMAL_COVER
  always_ff @(posedge clk_i) begin : ff_d0_cover
    if (f_past_valid && rst_n_i) begin
      cover(resp_valid_o && g_mode_q == 2'd2 && !g_prev_v_q && out_valid_o == 4'b1111 && !repair_valid_o);
      cover(resp_valid_o && g_mode_q == 2'd2 && !g_prev_v_q && repair_valid_o && out_valid_o == 4'b0011);
      cover(resp_valid_o && g_mode_q == 2'd2 && !g_prev_v_q && repair_valid_o && u_d0.fb_pk_found_q && u_d0.fb_pk_exact_q);
      cover(resp_valid_o && g_mode_q == 2'd2 && !g_prev_v_q && repair_valid_o && u_d0.fb_pk_found_q && !u_d0.fb_pk_exact_q);
      cover(resp_valid_o && g_mode_q == 2'd2 && straddle_valid_o && straddle_len_o == 4'd14);
      cover(resp_valid_o && g_mode_q == 2'd0 && g_prev_v_q && out_valid_o == 4'b1111);
      cover(resp_valid_o && !resp_ready_i && busy_o);
    end
  end
`endif
endmodule : w4_v31_p2a_fe_blocks_formal

`elsif SEL_USTATE
module w4_v31_p2a_fe_blocks_formal (
    input  logic               clk_i,
    input  logic               rst_n_i,
    input  logic               advance_i,
    input  logic               flush_i,
    input  logic [2:0]         out_accept_cnt_i,
    input  logic               ckpt_save_i,
    input  logic [1:0]         ckpt_save_id_i,
    input  logic               ckpt_save_lane_en_i,
    input  logic [1:0]         ckpt_save_lane_i,
    input  logic               ckpt_restore_i,
    input  logic [1:0]         ckpt_restore_id_i,
    input  logic               srat_cmt_we_i,
    input  logic [2:0]         srat_cmt_top_i,
    input  logic [15:0]        srat_cmt_tag_word_i,
    input  logic [7:0][2:0]    srat_cmt_reg_map_i,
    input  logic [3:0]         lane_valid_i,
    input  logic [3:0][2:0]    srat_op_i,
    input  logic [3:0][2:0]    srat_idx_i,
    input  logic [3:0][1:0]    srat_tag_i,
    input  logic [3:0][2:0]    srat_src0_idx_i,
    input  logic [3:0][2:0]    srat_src1_idx_i,
    input  logic [3:0]         pred_load_i,
    input  logic [3:0][2:0]    pred_load_cnt_i,
    input  logic [3:0][7:0]    pred_load_mask_i,
    input  logic [3:0][3:0]    pred_load_cond_i,
    input  logic               has_delay_slot_i,
    input  logic [3:0]         in_is_branch_i,
    input  logic [3:0][7:0]    in_pc_i,
    input  logic [3:0][7:0]    in_payload_i,
    input  logic [1:0]         g_cid_i,
    input  logic [2:0]         p_i_i,
    input  logic [2:0]         p_j_i
);
  localparam int unsigned F_PCW  = 8;
  localparam int unsigned F_PAYW = 8;

  logic [3:0][2:0]        srat_src0_phys_o;
  logic [3:0][2:0]        srat_src1_phys_o;
  logic [3:0][2:0]        srat_dst_phys_o;
  logic [3:0][1:0]        srat_src0_tag_o;
  logic [2:0]             srat_top_o;
  logic [15:0]            srat_tag_word_o;
  logic [7:0][2:0]        srat_reg_map_o;
  logic [3:0]             out_pred_en_o;
  logic [3:0][3:0]        out_pred_cond_o;
  logic [3:0]             out_pred_pol_o;
  logic [7:0]             pred_mask_o;
  logic [2:0]             pred_cnt_o;
  logic [3:0]             pred_cond_o;
  logic [3:0]             consumed_mask_o;
  logic [3:0]             out_valid_o;
  logic [3:0][F_PCW-1:0]  out_pc_o;
  logic [3:0][F_PAYW-1:0] out_payload_o;
  logic [3:0]             bd_slot_o;
  logic [3:0][F_PCW-1:0]  bd_branch_pc_o;
  logic [3:0]             out_bd_illegal_slot_o;
  logic                   defer_valid_o;
  logic                   defer_bd_done_o;
  logic [F_PCW-1:0]       defer_pc_o;
  logic [F_PAYW-1:0]      defer_payload_o;

  mosaic_chimera_microstate #(
      .LANES     (4),
      .NUM_CKPT  (4),
      .PC_W      (F_PCW),
      .PAYLOAD_W (F_PAYW)
  ) u_ms (
      .clk_i                 (clk_i),
      .rst_n_i               (rst_n_i),
      .advance_i             (advance_i),
      .flush_i               (flush_i),
      .out_accept_cnt_i      (out_accept_cnt_i),
      .ckpt_save_i           (ckpt_save_i),
      .ckpt_save_id_i        (ckpt_save_id_i),
      .ckpt_save_lane_en_i   (ckpt_save_lane_en_i),
      .ckpt_save_lane_i      (ckpt_save_lane_i),
      .ckpt_restore_i        (ckpt_restore_i),
      .ckpt_restore_id_i     (ckpt_restore_id_i),
      .srat_cmt_we_i         (srat_cmt_we_i),
      .srat_cmt_top_i        (srat_cmt_top_i),
      .srat_cmt_tag_word_i   (srat_cmt_tag_word_i),
      .srat_cmt_reg_map_i    (srat_cmt_reg_map_i),
      .lane_valid_i          (lane_valid_i),
      .srat_op_i             (srat_op_i),
      .srat_idx_i            (srat_idx_i),
      .srat_tag_i            (srat_tag_i),
      .srat_src0_idx_i       (srat_src0_idx_i),
      .srat_src1_idx_i       (srat_src1_idx_i),
      .srat_src0_phys_o      (srat_src0_phys_o),
      .srat_src1_phys_o      (srat_src1_phys_o),
      .srat_dst_phys_o       (srat_dst_phys_o),
      .srat_src0_tag_o       (srat_src0_tag_o),
      .srat_top_o            (srat_top_o),
      .srat_tag_word_o       (srat_tag_word_o),
      .srat_reg_map_o        (srat_reg_map_o),
      .pred_load_i           (pred_load_i),
      .pred_load_cnt_i       (pred_load_cnt_i),
      .pred_load_mask_i      (pred_load_mask_i),
      .pred_load_cond_i      (pred_load_cond_i),
      .out_pred_en_o         (out_pred_en_o),
      .out_pred_cond_o       (out_pred_cond_o),
      .out_pred_pol_o        (out_pred_pol_o),
      .pred_mask_o           (pred_mask_o),
      .pred_cnt_o            (pred_cnt_o),
      .pred_cond_o           (pred_cond_o),
      .has_delay_slot_i      (has_delay_slot_i),
      .in_is_branch_i        (in_is_branch_i),
      .in_pc_i               (in_pc_i),
      .in_payload_i          (in_payload_i),
      .consumed_mask_o       (consumed_mask_o),
      .out_valid_o           (out_valid_o),
      .out_pc_o              (out_pc_o),
      .out_payload_o         (out_payload_o),
      .bd_slot_o             (bd_slot_o),
      .bd_branch_pc_o        (bd_branch_pc_o),
      .out_bd_illegal_slot_o (out_bd_illegal_slot_o),
      .defer_valid_o         (defer_valid_o),
      .defer_bd_done_o       (defer_bd_done_o),
      .defer_pc_o            (defer_pc_o),
      .defer_payload_o       (defer_payload_o)
  );

  logic f_past_valid = 1'b0;
  always_ff @(posedge clk_i) f_past_valid <= 1'b1;

  always_ff @(posedge clk_i) begin
    if (f_past_valid) assume(g_cid_i == $past(g_cid_i));
  end

  // Legal out_accept_cnt_i domain: 0..4
  always_comb begin
    assume(out_accept_cnt_i <= 3'd4);
  end

`ifdef FORMAL_INIT_RESET
  always_comb begin
    if (!f_past_valid) assume(!rst_n_i);
  end
`endif

  function automatic logic is_perm8(input logic [7:0][2:0] m);
    logic ok;
    ok = 1'b1;
    for (int i = 0; i < 8; i = i + 1) begin
      for (int j = i + 1; j < 8; j = j + 1) begin
        if (m[i] == m[j]) ok = 1'b0;
      end
    end
    return ok;
  endfunction

  function automatic logic [2:0] popcnt4(input logic [3:0] v);
    return {2'd0, v[0]} + {2'd0, v[1]} + {2'd0, v[2]} + {2'd0, v[3]};
  endfunction

  // Ghost end-to-end checkpoint observer for symbolic slot `g_cid_i`
  logic               g_saved_q;
  logic [2:0]         g_top_q;
  logic [15:0]        g_tag_q;
  logic [7:0][2:0]    g_map_q;
  logic [7:0]         g_pmask_q;
  logic [2:0]         g_pcnt_q;
  logic [3:0]         g_pcond_q;
  logic               g_dv_q;
  logic               g_dbd_q;
  logic [F_PCW-1:0]   g_dpc_q;
  logic [F_PAYW-1:0]  g_dpay_q;

  always_ff @(posedge clk_i) begin : ff_ghost_ckpt
    if (!rst_n_i) begin
      g_saved_q <= 1'b0;
      g_top_q   <= 3'd0;
      g_tag_q   <= 16'hFFFF;
      g_map_q   <= '0;
      g_pmask_q <= 8'd0;
      g_pcnt_q  <= 3'd0;
      g_pcond_q <= 4'd0;
      g_dv_q    <= 1'b0;
      g_dbd_q   <= 1'b0;
      g_dpc_q   <= '0;
      g_dpay_q  <= '0;
    end else if (!flush_i && !ckpt_restore_i && ckpt_save_i && (ckpt_save_id_i == g_cid_i)) begin
      g_saved_q <= 1'b1;
      g_top_q   <= u_ms.save_top_c;
      g_tag_q   <= u_ms.save_tag_c;
      g_map_q   <= u_ms.save_map_c;
      g_pmask_q <= u_ms.save_pmask_c;
      g_pcnt_q  <= u_ms.save_pcnt_c;
      g_pcond_q <= u_ms.save_pcond_c;
      g_dv_q    <= u_ms.save_dv_c;
      g_dbd_q   <= u_ms.save_dbd_c;
      g_dpc_q   <= u_ms.save_dpc_c;
      g_dpay_q  <= u_ms.save_dpay_c;
    end
  end

  always_comb begin : comb_ustate_props
`ifdef FORMAL_INIT_RESET
    if (f_past_valid) begin
      assert(~u_ms.defer_valid_ctrl_n_q == u_ms.defer_valid_q);
      assert(~u_ms.s1_valid_srat_n_q == u_ms.s1_valid_q);
      assert(~u_ms.top_swap_n_q == u_ms.top_q);
    end
`endif

    // 1. Stack-RAT bijection preservation via 1-step induction over symbolic (p_i_i < p_j_i)
    if (p_i_i < p_j_i) begin
      if (is_perm8(srat_reg_map_o)) begin
        assert(u_ms.srat_map_lane_c[0][p_i_i] != u_ms.srat_map_lane_c[0][p_j_i]);
      end
`ifdef CHECK_ALL_4_PERM
      if (is_perm8(u_ms.srat_map_lane_c[0])) begin
        assert(u_ms.srat_map_lane_c[1][p_i_i] != u_ms.srat_map_lane_c[1][p_j_i]);
      end
      if (is_perm8(u_ms.srat_map_lane_c[1])) begin
        assert(u_ms.srat_map_lane_c[2][p_i_i] != u_ms.srat_map_lane_c[2][p_j_i]);
      end
      if (is_perm8(u_ms.srat_map_lane_c[2])) begin
        assert(u_ms.srat_map_lane_c[3][p_i_i] != u_ms.srat_map_lane_c[3][p_j_i]);
      end
`endif
    end

    // 2. Stage-2 Predicate opener & inactive output-lane safety + P2-2 zero-residue
    if (~u_ms.s1_valid_srat_n_q == u_ms.s1_valid_q) begin
      for (int o = 0; o < 4; o = o + 1) begin
        if (!out_valid_o[o]) begin
          assert(!out_pred_en_o[o]);
        end
        if (out_valid_o[o] && u_ms.s1_pred_q[o][15]) begin
          assert(!out_pred_en_o[o]);
        end
      end
    end
    if ((u_ms.pred_cnt_next_c == 3'd0) &&
        ((pred_cnt_o != 3'd0) || (pred_mask_o == 8'd0 && pred_cond_o == 4'd0))) begin
      assert(u_ms.pred_mask_next_c == 8'd0);
      assert(u_ms.pred_cond_next_c == 4'd0);
    end

    // 3. Stage-1 Delay-slot reorder conservation, partial backpressure, & P0-3 illegal BD safety
    assert((consumed_mask_o & ~lane_valid_i) == 4'd0);
    assert(popcnt4(u_ms.s1_v_acc_c) <= out_accept_cnt_i);
    if (!has_delay_slot_i) begin
      assert(u_ms.s1_v_acc_c == consumed_mask_o);
      assert(u_ms.s1_bd_c == 4'd0);
      assert(!u_ms.defer_valid_next_c);
    end else if (~u_ms.defer_valid_ctrl_n_q == u_ms.defer_valid_q) begin
      assert((popcnt4(u_ms.s1_v_acc_c) + {2'd0, u_ms.defer_valid_next_c}) ==
             (popcnt4(consumed_mask_o) + {2'd0, defer_valid_o}));
      // P0-3: Branch in delay slot at lane 0 with defer_valid && !defer_bd_done MUST flag illegal & halt!
      if (defer_valid_o && !defer_bd_done_o && lane_valid_i[0] && in_is_branch_i[0] &&
          (out_accept_cnt_i >= 3'd2)) begin
        assert(u_ms.s1_v_acc_c[1:0] == 2'b11);
        assert(u_ms.s1_illegal_c[1:0] == 2'b11);
        assert(!u_ms.defer_valid_next_c);
      end
    end

    // 4. P1-3: advance_i == 0 MUST snapshot committed pre-Stage-2 state (zero speculative leak!)
    if (!advance_i) begin
      assert(u_ms.save_top_c   == srat_top_o);
      assert(u_ms.save_tag_c   == srat_tag_word_o);
      assert(u_ms.save_map_c   == srat_reg_map_o);
      assert(u_ms.save_pmask_c == pred_mask_o);
      assert(u_ms.save_pcnt_c  == pred_cnt_o);
      assert(u_ms.save_pcond_c == pred_cond_o);
      assert(u_ms.save_dv_c    == u_ms.s2_pre_def_v_q);
      assert(u_ms.save_dbd_c   == u_ms.s2_pre_def_bd_q);
    end

    // 5. P0-4: Output-lane checkpoint at non-delay-slot lane MUST yield save_dv_c == 0
    if (advance_i && ckpt_save_lane_en_i &&
        (!out_valid_o[ckpt_save_lane_i] || !bd_slot_o[ckpt_save_lane_i] ||
         out_bd_illegal_slot_o[ckpt_save_lane_i])) begin
      assert(!u_ms.save_dv_c);
    end
  end

  // 1-cycle registered expected checkpoint restore snapshot
  logic               exp_rest_v_q;
  logic [1:0]         exp_rest_id_q;
  logic [2:0]         exp_top_q;
  logic [15:0]        exp_tag_q;
  logic [7:0][2:0]    exp_map_q;
  logic [7:0]         exp_pmask_q;
  logic [2:0]         exp_pcnt_q;
  logic [3:0]         exp_pcond_q;
  logic               exp_dv_q;
  logic               exp_dbd_q;
  logic [F_PCW-1:0]   exp_dpc_q;
  logic [F_PAYW-1:0]  exp_dpay_q;

  always_ff @(posedge clk_i) begin : ff_exp_restore
    if (!rst_n_i) begin
      exp_rest_v_q  <= 1'b0;
      exp_rest_id_q <= 2'd0;
      exp_top_q     <= 3'd0;
      exp_tag_q     <= 16'hFFFF;
      exp_map_q     <= '0;
      exp_pmask_q   <= 8'd0;
      exp_pcnt_q    <= 3'd0;
      exp_pcond_q   <= 4'd0;
      exp_dv_q      <= 1'b0;
      exp_dbd_q     <= 1'b0;
      exp_dpc_q     <= '0;
      exp_dpay_q    <= '0;
    end else begin
      exp_rest_v_q  <= !flush_i && ckpt_restore_i;
      exp_rest_id_q <= ckpt_restore_id_i;
      exp_top_q     <= u_ms.ckpt_top_q[ckpt_restore_id_i];
      exp_tag_q     <= u_ms.ckpt_tag_word_q[ckpt_restore_id_i];
      exp_map_q     <= u_ms.ckpt_reg_map_q[ckpt_restore_id_i];
      exp_pmask_q   <= u_ms.ckpt_pred_mask_q[ckpt_restore_id_i];
      exp_pcnt_q    <= u_ms.ckpt_pred_cnt_q[ckpt_restore_id_i];
      exp_pcond_q   <= u_ms.ckpt_pred_cond_q[ckpt_restore_id_i];
      exp_dv_q      <= u_ms.ckpt_defer_valid_q[ckpt_restore_id_i];
      exp_dbd_q     <= u_ms.ckpt_defer_bd_done_q[ckpt_restore_id_i];
      exp_dpc_q     <= u_ms.ckpt_defer_pc_q[ckpt_restore_id_i];
      exp_dpay_q    <= u_ms.ckpt_defer_payload_q[ckpt_restore_id_i];
    end
  end

  always_ff @(posedge clk_i) begin : ff_ustate_seq_props
    if (f_past_valid) begin
      if (!$past(rst_n_i)) begin
        assert(srat_top_o == 3'd0);
        assert(srat_tag_word_o == 16'hFFFF);
        assert(is_perm8(srat_reg_map_o));
        assert(pred_mask_o == 8'd0 && pred_cnt_o == 3'd0 && pred_cond_o == 4'd0);
        assert(!defer_valid_o && !defer_bd_done_o);
        assert(out_valid_o == 4'b0000);
      end else begin
        if ($past(flush_i)) begin
          assert(pred_mask_o == 8'd0 && pred_cnt_o == 3'd0 && pred_cond_o == 4'd0);
          assert(!defer_valid_o && !defer_bd_done_o);
          assert(out_valid_o == 4'b0000);
        end

        // Inductive replica equivalence & P2-2 zero-residue invariant
        if ($past(~u_ms.defer_valid_ctrl_n_q == u_ms.defer_valid_q)) begin
          assert(~u_ms.defer_valid_ctrl_n_q == u_ms.defer_valid_q);
        end
        if ($past(~u_ms.s1_valid_srat_n_q == u_ms.s1_valid_q)) begin
          assert(~u_ms.s1_valid_srat_n_q == u_ms.s1_valid_q);
        end
        if ($past(~u_ms.top_swap_n_q == u_ms.top_q)) begin
          assert(~u_ms.top_swap_n_q == u_ms.top_q);
        end
`ifdef FORMAL_INIT_RESET
        if (pred_cnt_o == 3'd0) begin
          assert(pred_mask_o == 8'd0 && pred_cond_o == 4'd0);
        end
`endif

        // Step-inductive O(1) checkpoint restore exactness across ALL 3 primitives
        // (kills MOSAIC_USTATE_MUTANT_CKPT_CORRUPT!)
        if (exp_rest_v_q) begin
          assert(out_valid_o     == 4'b0000);
          assert(srat_top_o      == exp_top_q);
          assert(srat_tag_word_o == exp_tag_q);
          assert(srat_reg_map_o  == exp_map_q);
          assert(pred_mask_o     == exp_pmask_q);
          assert(pred_cnt_o      == exp_pcnt_q);
          assert(pred_cond_o     == exp_pcond_q);
          assert(defer_valid_o   == exp_dv_q);
          assert(defer_bd_done_o == exp_dbd_q);
          if (exp_dv_q) begin
            assert(defer_pc_o      == exp_dpc_q);
            assert(defer_payload_o == exp_dpay_q);
          end else begin
            assert(defer_pc_o      == '0);
            assert(defer_payload_o == '0);
          end

`ifdef FORMAL_INIT_RESET
          if ($past(g_saved_q) && (exp_rest_id_q == g_cid_i)) begin
            assert(srat_top_o      == $past(g_top_q));
            assert(srat_tag_word_o == $past(g_tag_q));
            assert(srat_reg_map_o  == $past(g_map_q));
            assert(pred_mask_o     == $past(g_pmask_q));
            assert(pred_cnt_o      == $past(g_pcnt_q));
            assert(pred_cond_o     == $past(g_pcond_q));
            assert(defer_valid_o   == $past(g_dv_q));
            assert(defer_bd_done_o == $past(g_dbd_q));
            if ($past(g_dv_q)) begin
              assert(defer_pc_o      == $past(g_dpc_q));
              assert(defer_payload_o == $past(g_dpay_q));
            end
          end
`endif
        end
      end
    end
  end

`ifdef FORMAL_COVER
  always_ff @(posedge clk_i) begin : ff_ustate_cover
    if (f_past_valid && rst_n_i) begin
      cover(g_saved_q && ckpt_restore_i && (ckpt_restore_id_i == g_cid_i) && (srat_top_o != g_top_q));
      cover(has_delay_slot_i && defer_valid_o && bd_slot_o[0]);
      cover(out_bd_illegal_slot_o == 4'b0011);
      cover(defer_valid_o && defer_bd_done_o);
      cover(pred_cnt_o != 3'd0 && out_pred_en_o == 4'b0111);
    end
  end
`endif
endmodule : w4_v31_p2a_fe_blocks_formal
`endif

`default_nettype wire
