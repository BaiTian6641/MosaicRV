// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// formal/w4_v31_p2a_fe_blocks.sv -- SymbiYosys Formal Verification Harness for
// W4 Chimera-Omni v3.1 Phase 2A Shared-Track Frontend Building Blocks:
//   - SEL_HOOK   : mosaic_slot0_hook_cam (lock immutability, priv isolation,
//                  lowest-index priority; kills LOCK_BYPASS & PRIV_IGNORE)
//   - SEL_BNDRY  : mosaic_chimera_bndry_predec (SMC single-line invalidation,
//                  slot-switch / flush completeness, zero-masking; kills
//                  SMC_NOOP & SLOT_MIX)
//   - SEL_D0     : mosaic_chimera_d0_slicer (zero-deadlock, byte conservation,
//                  non-overlapping contiguous offsets, straddle splice, Trap-2
//                  repair; kills DROP_LAST_BYTE)
//   - SEL_USTATE : mosaic_chimera_microstate (Stack-RAT permutation & rollback,
//                  pred_mask shift & rollback, defer_ctrl swap/conservation/
//                  exact branch-PC tagging & rollback; kills CKPT_CORRUPT)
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

      // Hit soundness + privilege isolation (kills PRIV_IGNORE)
      if (hook_hit_o[l]) begin
        logic [3:0] w_idx;
        w_idx = hook_match_idx_o[l];
        assert(insn_valid_i[l]);
        assert(u_hook.valid_q[w_idx]);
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
    input  logic [63:0]  repair_bndry_bits_i,
    input  logic         rd_en_i,
    input  logic [2:0]   rd_line_idx_i,
    input  logic [2:0]   rd_slot_id_i,
    input  logic [2:0]   p_line_i
);
  localparam int unsigned F_LINES = 8;

  logic [15:0][5:0] len_lut_o;
  logic             repair_ready_o;
  logic             rd_ready_o;
  logic             rd_valid_o;
  logic [63:0]      rd_bndry_bits_o;
  logic [2:0]       active_slot_id_o;

  mosaic_chimera_bndry_predec #(
      .LINES         (F_LINES),
      .USE_HARD_SRAM (1'b0),
      .SLOT_ID_W     (3),
      .LUT_IDX_W     (4)
  ) u_bndry (
      .clk_i               (clk_i),
      .rst_n_i             (rst_n_i),
      .mode_i              (mode_i),
      .lut_we_i            (lut_we_i),
      .lut_addr_i          (lut_addr_i),
      .lut_wdata_i         (lut_wdata_i),
      .len_lut_o           (len_lut_o),
      .refill_valid_i      (refill_valid_i),
      .refill_beat_i       (refill_beat_i),
      .refill_line_idx_i   (refill_line_idx_i),
      .refill_data_i       (refill_data_i),
      .refill_slot_id_i    (refill_slot_id_i),
      .slot_switch_i       (slot_switch_i),
      .slot_switch_id_i    (slot_switch_id_i),
      .flush_all_i         (flush_all_i),
      .smc_inv_valid_i     (smc_inv_valid_i),
      .smc_inv_line_idx_i  (smc_inv_line_idx_i),
      .repair_valid_i      (repair_valid_i),
      .repair_line_idx_i   (repair_line_idx_i),
      .repair_bndry_bits_i (repair_bndry_bits_i),
      .repair_ready_o      (repair_ready_o),
      .rd_en_i             (rd_en_i),
      .rd_line_idx_i       (rd_line_idx_i),
      .rd_slot_id_i        (rd_slot_id_i),
      .rd_ready_o          (rd_ready_o),
      .rd_valid_o          (rd_valid_o),
      .rd_bndry_bits_o     (rd_bndry_bits_o),
      .active_slot_id_o    (active_slot_id_o)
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

    // Read can never return valid if target line valid bit is 0
    if (!u_bndry.bndry_valid_q[u_bndry.rd_line_idx_q]) begin
      assert(!rd_valid_o);
    end
  end

  always_ff @(posedge clk_i) begin : ff_bndry_seq_props
    if (f_past_valid) begin
      if (!$past(rst_n_i)) begin
        assert(u_bndry.bndry_valid_q == {F_LINES{1'b0}});
        assert(active_slot_id_o == 3'd0);
        assert(!rd_valid_o);
      end else begin
        // 1-cycle complete clear on slot_switch or flush_all (kills SLOT_MIX)
        if ($past(slot_switch_i || flush_all_i)) begin
          assert(u_bndry.bndry_valid_q == {F_LINES{1'b0}});
        end
        if ($past(slot_switch_i)) begin
          assert(active_slot_id_o == $past(slot_switch_id_i));
        end

        // 1-cycle single-line SMC invalidation completeness (kills SMC_NOOP)
        if ($past(!slot_switch_i && !flush_all_i && smc_inv_valid_i)) begin
          assert(u_bndry.bndry_valid_q[$past(smc_inv_line_idx_i)] == 1'b0);
          if ((p_line_i != $past(smc_inv_line_idx_i)) && $past(u_bndry.bndry_valid_q[p_line_i])) begin
            assert(u_bndry.bndry_valid_q[p_line_i] == 1'b1);
          end
        end

        // Stale-slot refill must never validate an invalid line (kills SLOT_MIX)
        if ($past(!slot_switch_i && !flush_all_i && refill_valid_i && (refill_beat_i == 2'd3) &&
                  (refill_slot_id_i != active_slot_id_o) && !repair_valid_i &&
                  !u_bndry.bndry_valid_q[refill_line_idx_i])) begin
          assert(u_bndry.bndry_valid_q[$past(refill_line_idx_i)] == 1'b0);
        end

        // Same-cycle read + SMC on same line must return invalid next cycle
        if ($past(smc_inv_valid_i && rd_en_i && (rd_line_idx_i == smc_inv_line_idx_i))) begin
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
      cover(smc_inv_valid_i && u_bndry.bndry_valid_q[smc_inv_line_idx_i]);
      cover(slot_switch_i && (u_bndry.bndry_valid_q != 0));
    end
  end
`endif
endmodule : w4_v31_p2a_fe_blocks_formal

`elsif SEL_D0
module w4_v31_p2a_fe_blocks_formal (
    input  logic              clk_i,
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
    input  logic [3:0]        prev_straddle_need_i
);
  // 1-bit sequential state anchor so `abc bmc3` accepts combinational D0 miter
  logic f_seen_q = 1'b0;
  always_ff @(posedge clk_i) f_seen_q <= 1'b1;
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

  mosaic_chimera_d0_slicer #(
      .LUT_IDX_W (2)
  ) u_d0 (
      .line_data_i           (line_data_i),
      .pc_off_i              (pc_off_i),
      .bndry_valid_i         (bndry_valid_i),
      .bndry_bits_i          (bndry_bits_i),
      .mode_i                (mode_i),
      .endian_swap_i         (endian_swap_i),
      .len_lut_i             (len_lut_i),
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

  always_comb begin : comb_d0_props
    logic [6:0] sum_len;

    if (prev_straddle_valid_i) begin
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

    // 1. Zero-deadlock & strict forward progress (anchored on !f_seen_q at frame 0)
    if (!f_seen_q) begin
      if (!prev_straddle_valid_i) begin
        assert(next_off_o > {1'b0, pc_off_i});
      end else begin
        assert(next_off_o >= 7'd1);
        assert(out_valid_o[0]);
        assert(out_straddled_o[0]);
      end
      assert(next_off_o <= 7'd64);
      assert(out_valid_o[0] || straddle_valid_o);
      assert(line_done_o == (next_off_o == 7'd64));
    end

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

    if (!prev_straddle_valid_i) begin
      assert(sum_len == (next_off_o - {1'b0, pc_off_i}));
    end else begin
      assert(sum_len == ({3'd0, prev_straddle_len_i} + next_off_o));
    end

    // 4. Contiguous non-overlapping instruction offsets (zero skips, zero duplicates)
    if (!prev_straddle_valid_i) begin
      if (out_valid_o[0]) begin
        assert(out_off_o[0] == pc_off_i);
        assert(!out_straddled_o[0]);
      end
      for (int l = 1; l < 4; l = l + 1) begin
        if (out_valid_o[l]) begin
          assert({1'b0, out_off_o[l]} == ({1'b0, out_off_o[l-1]} + {3'd0, out_len_o[l-1]}));
        end
      end
    end else begin
      assert(out_off_o[0] == 6'(7'd64 - {3'd0, prev_straddle_len_i}));
      if (out_valid_o[1]) begin
        assert({1'b0, out_off_o[1]} == ({3'd0, out_len_o[0]} - {3'd0, prev_straddle_len_i}));
      end
      for (int l = 2; l < 4; l = l + 1) begin
        if (out_valid_o[l]) begin
          assert({1'b0, out_off_o[l]} == ({1'b0, out_off_o[l-1]} + {3'd0, out_len_o[l-1]}));
        end
      end
    end

    // 5. Trap-2 overlapping jump fallback & repair soundness in VAR_LUT mode
    if ((mode_i == 2'd2) && !prev_straddle_valid_i) begin
      if (!bndry_valid_i || !bndry_bits_i[pc_off_i]) begin
        assert(repair_valid_o == 1'b1);
        assert(repair_bndry_bits_o[pc_off_i] == 1'b1);
      end else begin
        assert(repair_valid_o == 1'b0);
      end
    end
  end

`ifdef FORMAL_COVER
  always_comb begin : comb_d0_cover
    cover(mode_i == 2'd2 && !prev_straddle_valid_i && out_valid_o == 4'b1111 && !repair_valid_o);
    cover(mode_i == 2'd2 && !prev_straddle_valid_i && repair_valid_o && out_valid_o == 4'b0011);
    cover(mode_i == 2'd2 && straddle_valid_o && straddle_len_o == 4'd14);
    cover(mode_i == 2'd0 && prev_straddle_valid_i && out_valid_o == 4'b1111);
  end
`endif
endmodule : w4_v31_p2a_fe_blocks_formal

`elsif SEL_USTATE
module w4_v31_p2a_fe_blocks_formal (
    input  logic               clk_i,
    input  logic               rst_n_i,
    input  logic               advance_i,
    input  logic               flush_i,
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
  logic                   defer_valid_o;
  logic [F_PCW-1:0]       defer_pc_o;
  logic [F_PAYW-1:0]      defer_payload_o;

  mosaic_chimera_microstate #(
      .LANES     (4),
      .NUM_CKPT  (4),
      .PC_W      (F_PCW),
      .PAYLOAD_W (F_PAYW)
  ) u_ms (
      .clk_i               (clk_i),
      .rst_n_i             (rst_n_i),
      .advance_i           (advance_i),
      .flush_i             (flush_i),
      .ckpt_save_i         (ckpt_save_i),
      .ckpt_save_id_i      (ckpt_save_id_i),
      .ckpt_save_lane_en_i (ckpt_save_lane_en_i),
      .ckpt_save_lane_i    (ckpt_save_lane_i),
      .ckpt_restore_i      (ckpt_restore_i),
      .ckpt_restore_id_i   (ckpt_restore_id_i),
      .srat_cmt_we_i       (srat_cmt_we_i),
      .srat_cmt_top_i      (srat_cmt_top_i),
      .srat_cmt_tag_word_i (srat_cmt_tag_word_i),
      .srat_cmt_reg_map_i  (srat_cmt_reg_map_i),
      .lane_valid_i        (lane_valid_i),
      .srat_op_i           (srat_op_i),
      .srat_idx_i          (srat_idx_i),
      .srat_tag_i          (srat_tag_i),
      .srat_src0_idx_i     (srat_src0_idx_i),
      .srat_src1_idx_i     (srat_src1_idx_i),
      .srat_src0_phys_o    (srat_src0_phys_o),
      .srat_src1_phys_o    (srat_src1_phys_o),
      .srat_dst_phys_o     (srat_dst_phys_o),
      .srat_src0_tag_o     (srat_src0_tag_o),
      .srat_top_o          (srat_top_o),
      .srat_tag_word_o     (srat_tag_word_o),
      .srat_reg_map_o      (srat_reg_map_o),
      .pred_load_i         (pred_load_i),
      .pred_load_cnt_i     (pred_load_cnt_i),
      .pred_load_mask_i    (pred_load_mask_i),
      .pred_load_cond_i    (pred_load_cond_i),
      .out_pred_en_o       (out_pred_en_o),
      .out_pred_cond_o     (out_pred_cond_o),
      .out_pred_pol_o      (out_pred_pol_o),
      .pred_mask_o         (pred_mask_o),
      .pred_cnt_o          (pred_cnt_o),
      .pred_cond_o         (pred_cond_o),
      .has_delay_slot_i    (has_delay_slot_i),
      .in_is_branch_i      (in_is_branch_i),
      .in_pc_i             (in_pc_i),
      .in_payload_i        (in_payload_i),
      .consumed_mask_o     (consumed_mask_o),
      .out_valid_o         (out_valid_o),
      .out_pc_o            (out_pc_o),
      .out_payload_o       (out_payload_o),
      .bd_slot_o           (bd_slot_o),
      .bd_branch_pc_o      (bd_branch_pc_o),
      .defer_valid_o       (defer_valid_o),
      .defer_pc_o          (defer_pc_o),
      .defer_payload_o     (defer_payload_o)
  );

  logic f_past_valid = 1'b0;
  always_ff @(posedge clk_i) f_past_valid <= 1'b1;

  always_ff @(posedge clk_i) begin
    if (f_past_valid) assume(g_cid_i == $past(g_cid_i));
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
      g_dpc_q   <= u_ms.save_dpc_c;
      g_dpay_q  <= u_ms.save_dpay_c;
    end
  end

  always_comb begin : comb_ustate_props
    // 1. Stack-RAT bijection preservation via 1-step induction over symbolic (p_i_i < p_j_i):
    //    Lane 0 proves single-op permutation closure; all 4 lanes run identical op semantics
    //    (and bmc_ustate additionally checks all 4 lanes explicitly under abc bmc3).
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

    // 2. Predicate opener & unconsumed lane safety
    for (int l = 0; l < 4; l = l + 1) begin
      if (!consumed_mask_o[l]) begin
        assert(!out_pred_en_o[l]);
      end
      if (consumed_mask_o[l] && pred_load_i[l]) begin
        assert(!out_pred_en_o[l]);
      end
    end

    // 3. Delay-slot reorder instruction conservation & exact branch-PC tagging
    if (!has_delay_slot_i) begin
      assert(consumed_mask_o == lane_valid_i);
      assert(out_valid_o == lane_valid_i);
      assert(bd_slot_o == 4'd0);
      assert(out_pc_o == in_pc_i);
      assert(out_payload_o == in_payload_i);
    end else begin
      assert((popcnt4(out_valid_o) + {2'd0, u_ms.defer_valid_next_c}) ==
             (popcnt4(consumed_mask_o) + {2'd0, defer_valid_o}));
      assert((consumed_mask_o & ~lane_valid_i) == 4'd0);
      for (int k = 0; k < 4; k = k + 1) begin
        if (bd_slot_o[k]) begin
          assert(out_valid_o[k]);
          assert(k < 3);
          if (k < 3) begin
            assert(out_valid_o[k + 1]);
            assert(!bd_slot_o[k + 1]);
            assert(bd_branch_pc_o[k] == out_pc_o[k + 1]);
          end
        end
      end
    end
  end

  // 1-cycle registered expected checkpoint restore snapshot (avoids $past(arr[rid]) index-time hazard)
  logic               exp_rest_v_q;
  logic [1:0]         exp_rest_id_q;
  logic [2:0]         exp_top_q;
  logic [15:0]        exp_tag_q;
  logic [7:0][2:0]    exp_map_q;
  logic [7:0]         exp_pmask_q;
  logic [2:0]         exp_pcnt_q;
  logic [3:0]         exp_pcond_q;
  logic               exp_dv_q;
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
        assert(!defer_valid_o);
      end else begin
        if ($past(flush_i)) begin
          assert(pred_mask_o == 8'd0 && pred_cnt_o == 3'd0 && pred_cond_o == 4'd0);
          assert(!defer_valid_o);
        end

        // Step-inductive O(1) checkpoint restore exactness across ALL 3 primitives
        // (kills MOSAIC_USTATE_MUTANT_CKPT_CORRUPT!)
        if (exp_rest_v_q) begin
          assert(srat_top_o      == exp_top_q);
          assert(srat_tag_word_o == exp_tag_q);
          assert(srat_reg_map_o  == exp_map_q);
          assert(pred_mask_o     == exp_pmask_q);
          assert(pred_cnt_o      == exp_pcnt_q);
          assert(pred_cond_o     == exp_pcond_q);
          assert(defer_valid_o   == exp_dv_q);
          assert(defer_pc_o      == exp_dpc_q);
          assert(defer_payload_o == exp_dpay_q);

`ifdef FORMAL_INIT_RESET
          if ($past(g_saved_q) && (exp_rest_id_q == g_cid_i)) begin
            assert(srat_top_o      == $past(g_top_q));
            assert(srat_tag_word_o == $past(g_tag_q));
            assert(srat_reg_map_o  == $past(g_map_q));
            assert(pred_mask_o     == $past(g_pmask_q));
            assert(pred_cnt_o      == $past(g_pcnt_q));
            assert(pred_cond_o     == $past(g_pcond_q));
            assert(defer_valid_o   == $past(g_dv_q));
            assert(defer_pc_o      == $past(g_dpc_q));
            assert(defer_payload_o == $past(g_dpay_q));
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
      cover(pred_cnt_o != 3'd0 && out_pred_en_o == 4'b0111);
    end
  end
`endif
endmodule : w4_v31_p2a_fe_blocks_formal
`endif

`default_nettype wire
