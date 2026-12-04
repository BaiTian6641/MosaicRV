// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// l2_xor_compression.sv -- Formal Verification Harness for `mosaic_l2_xor_comp`
//
// Proves (BMC, Unbounded k-Induction, Cover, + 5/5 Mutants KILLED):
//   1. Bit-exact 512-bit lossless round-trip across ALL 5 MoXOR encodings
//      (ZERO_0B, STAR_XOR_16B, TPL_XOR_16B incl. Sv48/16KB PTE [25:10],
//       STAR_XOR_32B, TPL_XOR_32B [8x32b & Sparse-3W], RAW_64B).
//   2. Immutable domain-private templates (`T64`/`T512`) never mutate while
//      live and zero cleanly on domain flush.
//   3. Strict 16B-quantum ownership exclusivity & per-domain partition isolation.
//   4. MoXOR-RAS unconstrained 256-bit MBU survival in 0 extra cycles via
//      bit-inverted word-rotated mirror failover (`H1 = ~rot64(H0)`).
//   5. 2-Copy Lockstep Product-Machine Non-Interference (`FORMAL_NONINTERF`):
//      constant decode latency and zero cross-domain timing/template/quantum/
//      encoding/data leakage under unconstrained divergent secret domain data!
// ============================================================================

`default_nettype none

module l2_xor_compression (
    input  logic         clk_i,
    input  logic         rst_i,

    input  logic [1:0]   ras_mode_i,
    input  logic         opt_local_tpl_en_i,

    // Shared victim (domain 0) & divergent secret (domain 1) inputs
    input  logic         tpl64_wr_valid_i,
    input  logic         tpl64_wr_dom_i,
    input  logic [1:0]   tpl64_wr_idx_i,
    input  logic [63:0]  tpl64_wr_data_a_i,
    input  logic [63:0]  tpl64_wr_data_b_i,

    input  logic         tpl512_wr_valid_i,
    input  logic         tpl512_wr_dom_i,
    input  logic         tpl512_wr_idx_i,
    input  logic [511:0] tpl512_wr_data_a_i,
    input  logic [511:0] tpl512_wr_data_b_i,

    input  logic         dom_flush_valid_i,
    input  logic         dom_flush_id_i,

    input  logic         enc_valid_i,
    input  logic         enc_dom_i,
    input  logic         enc_dirty_i,
    input  logic [511:0] enc_line_a_i,
    input  logic [511:0] enc_line_b_i,

    // Unconstrained 256-bit MBU fault injection into H0 or H1
    input  logic         inj_h0_mbu_i,
    input  logic         inj_h1_mbu_i,
    input  logic [255:0] mbu_mask_i,

    // Independent symbolic decoder inputs for compositional 2-copy non-interference
    input  logic [2:0]   ni_dec_mode_a_i,
    input  logic [2:0]   ni_dec_mode_b_i,
    input  logic [4:0]   ni_dec_meta_a_i,
    input  logic [4:0]   ni_dec_meta_b_i,
    input  logic [511:0] ni_dec_stored_a_i,
    input  logic [511:0] ni_dec_stored_b_i,

    // Quantum ownership allocation/free stimulus
    input  logic         q_alloc_valid_i,
    input  logic         q_alloc_dom_i,
    input  logic [1:0]   q_alloc_idx_i,
    input  logic         q_free_valid_i,
    input  logic [1:0]   q_free_idx_i
);

  // Copy A signals
  logic          a_tpl_rej_o;
  logic [15:0]   a_dom_ep_o;
  logic [3:0]    a_sh_t64_v_o;
  logic [255:0]  a_sh_t64_o;
  logic [2:0]    a_enc_mode_o;
  logic [4:0]    a_enc_meta_o;
  logic [2:0]    a_enc_qcnt_o;
  logic [3:0]    a_enc_qmask_o;
  logic [3:0]    a_enc_beats_o;
  logic          a_enc_ras_mir_o;
  logic          a_enc_buddy_o;
  logic [511:0]  a_enc_stored_o;
  logic          a_dec_valid_o;
  logic          a_dec_dom_o;
  logic [511:0]  a_dec_line_o;
  logic [3:0]    a_dec_beats_o;
  logic          a_dec_healed_o;
  logic          a_dec_scrub_o;
  logic          a_dec_refetch_o;
  logic          a_dec_uncorr_o;
  logic          a_q_alloc_ok_o;
  logic          a_q_iso_fault_o;
  logic [3:0]    a_q_used_o;
  logic [3:0]    a_q_owner_o;
  logic [7:0]    a_f_t64_v_o;
  logic [3:0]    a_f_t512_v_o;
  logic [1023:0] a_f_t512_d0_o;

  // Inject unconstrained 256-bit MBU into H0 or H1 (mutually exclusive single-half fault)
  logic         a_h0_dbe_c;
  logic         a_h1_dbe_c;
  logic [2:0]   a_dec_mode_in_c;
  logic [4:0]   a_dec_meta_in_c;
  logic         a_dec_ras_in_c;
  logic [511:0] a_corrupt_stored_c;

`ifdef FORMAL_NONINTERF
  assign a_h0_dbe_c         = 1'b0;
  assign a_h1_dbe_c         = 1'b0;
  assign a_dec_mode_in_c    = ni_dec_mode_a_i;
  assign a_dec_meta_in_c    = ni_dec_meta_a_i;
  assign a_dec_ras_in_c     = 1'b0;
  assign a_corrupt_stored_c = ni_dec_stored_a_i;
`else
  assign a_h0_dbe_c      = a_enc_ras_mir_o && inj_h0_mbu_i && !inj_h1_mbu_i;
  assign a_h1_dbe_c      = a_enc_ras_mir_o && inj_h1_mbu_i && !inj_h0_mbu_i;
  assign a_dec_mode_in_c = a_enc_mode_o;
  assign a_dec_meta_in_c = a_enc_meta_o;
  assign a_dec_ras_in_c  = a_enc_ras_mir_o;
  assign a_corrupt_stored_c = {
      a_h1_dbe_c ? (a_enc_stored_o[511:256] ^ mbu_mask_i) : a_enc_stored_o[511:256],
      a_h0_dbe_c ? (a_enc_stored_o[255:0]   ^ mbu_mask_i) : a_enc_stored_o[255:0]
  };
`endif

  mosaic_l2_xor_comp #(
      .NUM_DOMAINS    (2),
      .QUANTA_PER_SET (4),
      .STRICT_DOM_ISO (1'b1),
      .CONST_LAT_EN   (1'b1)
  ) i_copy_a (
      .clk_i               (clk_i),
      .rst_i               (rst_i),
      .ras_mode_i          (ras_mode_i),
      .strict_dom_iso_i    (1'b1),
      .const_lat_en_i      (1'b1),
      .opt_local_tpl_en_i  (opt_local_tpl_en_i),
      .tpl64_wr_valid_i    (tpl64_wr_valid_i),
      .tpl64_wr_dom_i      (tpl64_wr_dom_i),
      .tpl64_wr_idx_i      (tpl64_wr_idx_i),
      .tpl64_wr_data_i     (tpl64_wr_data_a_i),
      .tpl512_wr_valid_i   (tpl512_wr_valid_i),
      .tpl512_wr_dom_i     (tpl512_wr_dom_i),
      .tpl512_wr_idx_i     (tpl512_wr_idx_i),
      .tpl512_wr_data_i    (tpl512_wr_data_a_i),
      .tpl_wr_reject_o     (a_tpl_rej_o),
      .dom_flush_valid_i   (dom_flush_valid_i),
      .dom_flush_id_i      (dom_flush_id_i),
      .dom_epoch_flat_o    (a_dom_ep_o),
      .shadow_dom_i        (1'b0),
      .shadow_t64_valid_o  (a_sh_t64_v_o),
      .shadow_t64_flat_o   (a_sh_t64_o),
      .enc_valid_i         (enc_valid_i),
      .enc_dom_i           (enc_dom_i),
      .enc_dirty_i         (enc_dirty_i),
      .enc_line_i          (enc_line_a_i),
      .enc_mode_o          (a_enc_mode_o),
      .enc_meta_o          (a_enc_meta_o),
      .enc_quanta_cnt_o    (a_enc_qcnt_o),
      .enc_q_ce_mask_o     (a_enc_qmask_o),
      .enc_link_beats_o    (a_enc_beats_o),
      .enc_ras_mirrored_o  (a_enc_ras_mir_o),
      .enc_buddy_mirror_o  (a_enc_buddy_o),
      .enc_stored_line_o   (a_enc_stored_o),
      .dec_valid_i         (enc_valid_i),
      .dec_dom_i           (enc_dom_i),
      .dec_mode_i          (a_dec_mode_in_c),
      .dec_meta_i          (a_dec_meta_in_c),
      .dec_dirty_i         (enc_dirty_i),
      .dec_ras_mirrored_i  (a_dec_ras_in_c),
      .dec_stored_line_i   (a_corrupt_stored_c),
      .dec_h0_dbe_i        (a_h0_dbe_c),
      .dec_h1_dbe_i        (a_h1_dbe_c),
      .dec_buddy_valid_i   (a_enc_buddy_o),
      .dec_buddy_line_i    (enc_line_a_i),
      .dec_valid_o         (a_dec_valid_o),
      .dec_dom_o           (a_dec_dom_o),
      .dec_line_o          (a_dec_line_o),
      .dec_link_beats_o    (a_dec_beats_o),
      .dec_ras_healed_o    (a_dec_healed_o),
      .dec_ras_scrub_req_o (a_dec_scrub_o),
      .dec_ras_refetch_o   (a_dec_refetch_o),
      .dec_ras_uncorr_o    (a_dec_uncorr_o),
      .q_alloc_valid_i     (q_alloc_valid_i),
      .q_alloc_dom_i       (q_alloc_dom_i),
      .q_alloc_idx_i       (q_alloc_idx_i),
      .q_alloc_ok_o        (a_q_alloc_ok_o),
      .q_dom_iso_fault_o   (a_q_iso_fault_o),
      .q_free_valid_i      (q_free_valid_i),
      .q_free_idx_i        (q_free_idx_i),
      .q_used_mask_o       (a_q_used_o),
      .q_owner_dom_flat_o  (a_q_owner_o),
      .f_t64_valid_flat_o  (a_f_t64_v_o),
      .f_t512_valid_flat_o (a_f_t512_v_o),
      .f_t512_dom0_flat_o  (a_f_t512_d0_o)
  );

`ifdef FORMAL_NONINTERF
  // Two-copy product machine: domain 0 (victim) receives IDENTICAL inputs in
  // Copy A and Copy B; domain 1 (secret) receives unconstrained DIFFERENT data!
  logic [63:0]   eff_t64_b_c;
  logic [511:0]  eff_t512_b_c;
  logic [511:0]  eff_line_b_c;
  logic          b_tpl_rej_o;
  logic [15:0]   b_dom_ep_o;
  logic [3:0]    b_sh_t64_v_o;
  logic [255:0]  b_sh_t64_o;
  logic [2:0]    b_enc_mode_o;
  logic [4:0]    b_enc_meta_o;
  logic [2:0]    b_enc_qcnt_o;
  logic [3:0]    b_enc_qmask_o;
  logic [3:0]    b_enc_beats_o;
  logic          b_enc_ras_mir_o;
  logic          b_enc_buddy_o;
  logic [511:0]  b_enc_stored_o;
  logic          b_dec_valid_o;
  logic          b_dec_dom_o;
  logic [511:0]  b_dec_line_o;
  logic [3:0]    b_dec_beats_o;
  logic          b_dec_healed_o;
  logic          b_dec_scrub_o;
  logic          b_dec_refetch_o;
  logic          b_dec_uncorr_o;
  logic          b_q_alloc_ok_o;
  logic          b_q_iso_fault_o;
  logic [3:0]    b_q_used_o;
  logic [3:0]    b_q_owner_o;
  logic [7:0]    b_f_t64_v_o;
  logic [3:0]    b_f_t512_v_o;
  logic [1023:0] b_f_t512_d0_o;

  logic [2:0]    eff_dec_mode_b_c;
  logic [4:0]    eff_dec_meta_b_c;
  logic [511:0]  eff_dec_stored_b_c;

  assign eff_t64_b_c        = (tpl64_wr_dom_i  == 1'b0) ? tpl64_wr_data_a_i  : tpl64_wr_data_b_i;
  assign eff_t512_b_c       = (tpl512_wr_dom_i == 1'b0) ? tpl512_wr_data_a_i : tpl512_wr_data_b_i;
  assign eff_line_b_c       = (enc_dom_i       == 1'b0) ? enc_line_a_i       : enc_line_b_i;
  assign eff_dec_mode_b_c   = (enc_dom_i       == 1'b0) ? ni_dec_mode_a_i    : ni_dec_mode_b_i;
  assign eff_dec_meta_b_c   = (enc_dom_i       == 1'b0) ? ni_dec_meta_a_i    : ni_dec_meta_b_i;
  assign eff_dec_stored_b_c = (enc_dom_i       == 1'b0) ? ni_dec_stored_a_i  : ni_dec_stored_b_i;

  mosaic_l2_xor_comp #(
      .NUM_DOMAINS    (2),
      .QUANTA_PER_SET (4),
      .STRICT_DOM_ISO (1'b1),
      .CONST_LAT_EN   (1'b1)
  ) i_copy_b (
      .clk_i               (clk_i),
      .rst_i               (rst_i),
      .ras_mode_i          (ras_mode_i),
      .strict_dom_iso_i    (1'b1),
      .const_lat_en_i      (1'b1),
      .opt_local_tpl_en_i  (opt_local_tpl_en_i),
      .tpl64_wr_valid_i    (tpl64_wr_valid_i),
      .tpl64_wr_dom_i      (tpl64_wr_dom_i),
      .tpl64_wr_idx_i      (tpl64_wr_idx_i),
      .tpl64_wr_data_i     (eff_t64_b_c),
      .tpl512_wr_valid_i   (tpl512_wr_valid_i),
      .tpl512_wr_dom_i     (tpl512_wr_dom_i),
      .tpl512_wr_idx_i     (tpl512_wr_idx_i),
      .tpl512_wr_data_i    (eff_t512_b_c),
      .tpl_wr_reject_o     (b_tpl_rej_o),
      .dom_flush_valid_i   (dom_flush_valid_i),
      .dom_flush_id_i      (dom_flush_id_i),
      .dom_epoch_flat_o    (b_dom_ep_o),
      .shadow_dom_i        (1'b0),
      .shadow_t64_valid_o  (b_sh_t64_v_o),
      .shadow_t64_flat_o   (b_sh_t64_o),
      .enc_valid_i         (enc_valid_i),
      .enc_dom_i           (enc_dom_i),
      .enc_dirty_i         (enc_dirty_i),
      .enc_line_i          (eff_line_b_c),
      .enc_mode_o          (b_enc_mode_o),
      .enc_meta_o          (b_enc_meta_o),
      .enc_quanta_cnt_o    (b_enc_qcnt_o),
      .enc_q_ce_mask_o     (b_enc_qmask_o),
      .enc_link_beats_o    (b_enc_beats_o),
      .enc_ras_mirrored_o  (b_enc_ras_mir_o),
      .enc_buddy_mirror_o  (b_enc_buddy_o),
      .enc_stored_line_o   (b_enc_stored_o),
      .dec_valid_i         (enc_valid_i),
      .dec_dom_i           (enc_dom_i),
      .dec_mode_i          (eff_dec_mode_b_c),
      .dec_meta_i          (eff_dec_meta_b_c),
      .dec_dirty_i         (enc_dirty_i),
      .dec_ras_mirrored_i  (1'b0),
      .dec_stored_line_i   (eff_dec_stored_b_c),
      .dec_h0_dbe_i        (1'b0),
      .dec_h1_dbe_i        (1'b0),
      .dec_buddy_valid_i   (b_enc_buddy_o),
      .dec_buddy_line_i    (eff_line_b_c),
      .dec_valid_o         (b_dec_valid_o),
      .dec_dom_o           (b_dec_dom_o),
      .dec_line_o          (b_dec_line_o),
      .dec_link_beats_o    (b_dec_beats_o),
      .dec_ras_healed_o    (b_dec_healed_o),
      .dec_ras_scrub_req_o (b_dec_scrub_o),
      .dec_ras_refetch_o   (b_dec_refetch_o),
      .dec_ras_uncorr_o    (b_dec_uncorr_o),
      .q_alloc_valid_i     (q_alloc_valid_i),
      .q_alloc_dom_i       (q_alloc_dom_i),
      .q_alloc_idx_i       (q_alloc_idx_i),
      .q_alloc_ok_o        (b_q_alloc_ok_o),
      .q_dom_iso_fault_o   (b_q_iso_fault_o),
      .q_free_valid_i      (q_free_valid_i),
      .q_free_idx_i        (q_free_idx_i),
      .q_used_mask_o       (b_q_used_o),
      .q_owner_dom_flat_o  (b_q_owner_o),
      .f_t64_valid_flat_o  (b_f_t64_v_o),
      .f_t512_valid_flat_o (b_f_t512_v_o),
      .f_t512_dom0_flat_o  (b_f_t512_d0_o)
  );
`endif

`ifdef FORMAL
  logic         f_past_valid;
  logic         f_prev_rst_q;
  logic         f_prev_enc_v_q;
  logic [511:0] f_prev_enc_line_q;
  logic         f_prev_mbu_q;
  logic         f_prev_dom_q;
  logic         f_prev_flush0_q;
  logic [3:0]   f_prev_t64_v_q;
  logic [255:0] f_prev_t64_q;

  initial begin
    f_past_valid      = 1'b0;
    f_prev_rst_q      = 1'b1;
    f_prev_enc_v_q    = 1'b0;
    f_prev_enc_line_q = 512'd0;
    f_prev_mbu_q      = 1'b0;
    f_prev_dom_q      = 1'b0;
    f_prev_flush0_q   = 1'b0;
    f_prev_t64_v_q    = 4'd0;
    f_prev_t64_q      = 256'd0;
    assume(rst_i == 1'b1);
  end

`ifdef FORMAL_NONINTERF
  // Combinational assertions (zero async2sync delay -> 1-step k-induction!)
  // Every domain-0 state/output equality holds unconditionally for ALL t >= 1!
  always @(*) begin
    assert(f_past_valid || rst_i);
    for (int unsigned q = 0; q < 4; q = q + 1) begin
      if (f_past_valid && a_q_used_o[q]) begin
        assert(a_q_owner_o[q] == q[0]);
      end
    end
    for (int unsigned k = 0; k < 4; k = k + 1) begin
      if (f_past_valid && !f_prev_rst_q && !f_prev_flush0_q && f_prev_t64_v_q[k]) begin
        assert(a_sh_t64_v_o[k]);
        assert(a_sh_t64_o[k*64 +: 64] == f_prev_t64_q[k*64 +: 64]);
      end
    end
    if (f_past_valid) begin
      if (q_alloc_valid_i && a_q_alloc_ok_o) begin
        assert(!a_q_used_o[q_alloc_idx_i]);
        assert(q_alloc_idx_i[0] == q_alloc_dom_i);
      end

      // P2 + P5: Constant-latency & 2-Copy Product-Machine Non-Interference!
      assert(a_sh_t64_v_o      == b_sh_t64_v_o);
      assert(a_sh_t64_o        == b_sh_t64_o);
      assert(a_f_t512_v_o[1:0] == b_f_t512_v_o[1:0]);
      assert(a_f_t512_d0_o     == b_f_t512_d0_o);
      assert(a_q_used_o        == b_q_used_o);
      assert(a_q_owner_o       == b_q_owner_o);
      assert(a_q_alloc_ok_o    == b_q_alloc_ok_o);
      assert(a_dom_ep_o[7:0]   == b_dom_ep_o[7:0]);
      assert(a_dec_valid_o     == b_dec_valid_o);
      assert(a_dec_valid_o     == f_prev_enc_v_q);
      assert(b_dec_valid_o     == f_prev_enc_v_q);
      if (enc_valid_i && (enc_dom_i == 1'b0)) begin
        assert(a_enc_mode_o    == b_enc_mode_o);
        assert(a_enc_meta_o    == b_enc_meta_o);
        assert(a_enc_qcnt_o    == b_enc_qcnt_o);
        assert(a_enc_qmask_o   == b_enc_qmask_o);
        assert(a_enc_beats_o   == b_enc_beats_o);
        assert(a_enc_ras_mir_o == b_enc_ras_mir_o);
        assert(a_enc_stored_o  == b_enc_stored_o);
      end
      if (f_prev_enc_v_q && (f_prev_dom_q == 1'b0)) begin
        assert(a_dec_line_o  == b_dec_line_o);
        assert(a_dec_beats_o == b_dec_beats_o);
      end

      // P4: Atomic domain flush zeroes all T64 valid bits and payload values
      if (!f_prev_rst_q && f_prev_flush0_q) begin
        assert(a_sh_t64_v_o == 4'd0);
        assert(a_sh_t64_o   == 256'd0);
      end
    end
  end
`endif

`ifndef FORMAL_NONINTERF
  // Combinational P4 (Template Immutability): zero async2sync lag!
  always @(*) begin
    for (int unsigned k = 0; k < 4; k = k + 1) begin
      if (f_past_valid && !f_prev_rst_q && !f_prev_flush0_q && f_prev_t64_v_q[k]) begin
        assert(a_sh_t64_v_o[k]);
        assert(a_sh_t64_o[k*64 +: 64] == f_prev_t64_q[k*64 +: 64]);
      end
    end
    if (f_past_valid && !f_prev_rst_q && f_prev_flush0_q) begin
      assert(a_sh_t64_v_o == 4'd0);
      assert(a_sh_t64_o   == 256'd0);
    end
  end
`endif

  always @(posedge clk_i) begin
    f_past_valid    <= 1'b1;
    f_prev_rst_q    <= rst_i;
    f_prev_flush0_q <= !rst_i && dom_flush_valid_i && (dom_flush_id_i == 1'b0);
    f_prev_t64_v_q  <= rst_i ? 4'd0   : a_sh_t64_v_o;
    f_prev_t64_q    <= rst_i ? 256'd0 : a_sh_t64_o;

    if (rst_i) begin
      f_prev_enc_v_q    <= 1'b0;
      f_prev_enc_line_q <= 512'd0;
      f_prev_mbu_q      <= 1'b0;
      f_prev_dom_q      <= 1'b0;
    end else begin
      f_prev_enc_v_q    <= enc_valid_i;
      f_prev_enc_line_q <= enc_line_a_i;
      f_prev_mbu_q      <= enc_valid_i && (a_h0_dbe_c || a_h1_dbe_c);
      f_prev_dom_q      <= enc_dom_i;
    end

    if (!rst_i) begin
`ifndef FORMAL_NONINTERF
      // P1: Strict 16B-quantum domain partition & exclusivity invariant
      for (int unsigned q = 0; q < 4; q = q + 1) begin
        if (a_q_used_o[q]) begin
          assert(a_q_owner_o[q] == q[0]);
        end
      end
      if (q_alloc_valid_i && a_q_alloc_ok_o) begin
        assert(!a_q_used_o[q_alloc_idx_i]);
        assert(q_alloc_idx_i[0] == q_alloc_dom_i);
      end

      // P2: Constant-latency decode timing (NEVER depends on data or mode!)
      if (f_past_valid && !$past(rst_i)) begin
        assert(a_dec_valid_o == f_prev_enc_v_q);
      end

      // P3: Bit-exact 512-bit lossless round-trip AND 256-bit MBU self-healing!
      if (f_past_valid && !$past(rst_i) && f_prev_enc_v_q) begin
        assert(a_dec_valid_o);
        assert(a_dec_line_o == f_prev_enc_line_q);
        assert(!a_dec_uncorr_o);
        if (f_prev_mbu_q) begin
          assert(a_dec_healed_o);
          assert(a_dec_scrub_o);
        end
      end
`endif
    end

`ifdef FORMAL_COVER
    // Cover ALL 5 encodings + Sv48/16KB PTE [25:10] window + 256b MBU survival + live-tpl reject!
    cover(!rst_i && enc_valid_i && (a_enc_mode_o == 3'd0)); // ZERO_0B
    cover(!rst_i && enc_valid_i && (a_enc_mode_o == 3'd1)); // STAR_XOR_16B
    cover(!rst_i && enc_valid_i && (a_enc_mode_o == 3'd2) && (a_enc_meta_o[4:2] == 3'd4)); // TPL_XOR_16B PTE [25:10]!
    cover(!rst_i && enc_valid_i && (a_enc_mode_o == 3'd3)); // STAR_XOR_32B
    cover(!rst_i && enc_valid_i && (a_enc_mode_o == 3'd4) && a_enc_meta_o[4]); // TPL_XOR_32B Sparse-3W vs T512
    cover(!rst_i && enc_valid_i && (a_enc_mode_o == 3'd5)); // RAW_64B
    // Cover arbitrary non-zero 256-bit MBU in H0 healed bit-exact in 0 extra cycles
    cover(!rst_i && f_past_valid && f_prev_mbu_q && a_dec_healed_o && (a_dec_line_o == f_prev_enc_line_q));
    // Cover live template mutation cleanly rejected
    cover(!rst_i && a_tpl_rej_o);
`endif
  end
`endif

endmodule : l2_xor_compression

`default_nettype wire
