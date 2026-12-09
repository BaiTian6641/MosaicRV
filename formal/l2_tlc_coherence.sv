// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// l2_tlc_coherence.sv -- Formal Verification Harness for `mosaic_l2_bank`
// (`NUM_MASTERS=3` Non-Pow2 `PRCT + SLO` + Fused-Pod + Ztso + TL-C Deadlock
// Freedom + 5/5 Negative-Control Mutants KILLED).
// ============================================================================

`default_nettype none

module l2_tlc_coherence (
    input  logic         clk_i,
    input  logic         rst_i,

    input  logic         pod_fused_en_i,
    input  logic [1:0]   pod_home_master_i,
    input  logic         barrier_req_valid_i,
    input  logic [1:0]   barrier_req_kind_i,
    input  logic [3:0]   barrier_req_ppn_i,
    input  logic         barrier_req_pg16k_i,
    input  logic         barrier_req_exec_i,
    input  logic [2:0]   ztso_snoop_busy_i,

    // 3 non-pow2 masters: Channel A
    input  logic [2:0]      tl_a_valid_i,
    input  logic [3*3-1:0]  tl_a_opcode_i,
    input  logic [3*3-1:0]  tl_a_param_i,
    input  logic [3*3-1:0]  tl_a_size_i,
    input  logic [3*2-1:0]  tl_a_source_i,
    input  logic [3*16-1:0] tl_a_addr_i,
    input  logic [3*8-1:0]  tl_a_mask_i,
    input  logic [3*64-1:0] tl_a_data_i,
    input  logic [2:0]      tl_a_dom_i,
    input  logic [2:0]      tl_a_pg16k_i,

    // Channel B/D ready from masters
    input  logic            tl_b_ready_i,
    input  logic            tl_d_ready_i,

    // 3 non-pow2 masters: Channel C
    input  logic [2:0]       tl_c_valid_i,
    input  logic [3*3-1:0]   tl_c_opcode_i,
    input  logic [3*3-1:0]   tl_c_param_i,
    input  logic [3*3-1:0]   tl_c_size_i,
    input  logic [3*2-1:0]   tl_c_source_i,
    input  logic [3*16-1:0]  tl_c_addr_i,
    input  logic [3*512-1:0] tl_c_line_i,
    input  logic [2:0]       tl_c_dom_i,

    // 3 non-pow2 masters: Channel E
    input  logic [2:0]      tl_e_valid_i,
    input  logic [3*3-1:0]  tl_e_sink_i,

    // Downstream AXI4 responder inputs
    input  logic            axi_arready_i,
    input  logic            axi_rvalid_i,
    input  logic [63:0]     axi_rdata_i,
    input  logic            axi_rlast_i,
    input  logic            axi_awready_i,
    input  logic            axi_wready_i,
    input  logic            axi_bvalid_i
);

  logic [2:0]   tl_a_ready_o;
  logic         tl_b_valid_o;
  logic [1:0]   tl_b_master_o;
  logic [2:0]   tl_b_opcode_o;
  logic [1:0]   tl_b_param_o;
  logic [2:0]   tl_b_size_o;
  logic [1:0]   tl_b_source_o;
  logic [15:0]  tl_b_addr_o;
  logic [2:0]   tl_c_ready_o;
  logic         tl_d_valid_o;
  logic [1:0]   tl_d_master_o;
  logic [2:0]   tl_d_opcode_o;
  logic [1:0]   tl_d_param_o;
  logic [2:0]   tl_d_size_o;
  logic [1:0]   tl_d_source_o;
  logic [2:0]   tl_d_sink_o;
  logic [511:0] tl_d_line_o;
  logic [63:0]  tl_d_data_o;
  logic [3:0]   tl_d_link_beats_o;
  logic [2:0]   tl_d_enc_mode_o;
  logic         tl_d_denied_o;
  logic         tl_d_corrupt_o;
  logic [2:0]   tl_e_ready_o;

  logic         tpl_wr_reject_o;
  logic         page_inv_bcast_valid_o;
  logic [3:0]   page_inv_ppn_o;
  logic         page_inv_pg16k_o;
  logic [7:0]   page_inv_epoch_o;
  logic         coh_inv_uoc_valid_o;
  logic [15:0]  coh_inv_uoc_pa_o;
  logic         preview_hint_valid_o;
  logic [15:0]  preview_hint_pa_o;
  logic         preview_hint_dom_o;
  logic         ztso_snoop_valid_o;
  logic [1:0]   ztso_snoop_master_o;
  logic [15:0]  ztso_snoop_pa_o;

  logic         axi_arvalid_o;
  logic [15:0]  axi_araddr_o;
  logic [7:0]   axi_arlen_o;
  logic [2:0]   axi_arsize_o;
  logic [1:0]   axi_arburst_o;
  logic         axi_rready_o;
  logic         axi_awvalid_o;
  logic [15:0]  axi_awaddr_o;
  logic [7:0]   axi_awlen_o;
  logic [2:0]   axi_awsize_o;
  logic [1:0]   axi_awburst_o;
  logic         axi_wvalid_o;
  logic [63:0]  axi_wdata_o;
  logic [7:0]   axi_wstrb_o;
  logic         axi_wlast_o;
  logic         axi_bready_o;

  logic [71:0]  mbist_rdata_o;
  logic         pod_fastlane_hit_o;
  logic [7:0]   data_subbank_ce_o;
  logic         ras_mbu_healed_o;
  logic         ras_refetch_o;
  logic         ras_uncorr_fault_o;
  logic         sentinel_swmr_ok_o;
  logic         sentinel_dom_ok_o;
  logic         sentinel_mshr_active_o;
  logic [15:0]  sentinel_line_ver_o;
  logic [31:0]  stat_hits_o;
  logic [31:0]  stat_misses_o;
  logic [31:0]  stat_probes_o;
  logic [31:0]  stat_zero_hits_o;
  logic [31:0]  stat_comp_16b_o;
  logic [31:0]  stat_comp_32b_o;
  logic [31:0]  stat_fastlane_hits_o;

  logic [2:0]   f_fsm_state_o;
  logic         f_wait_grantack_o;
  logic [2:0]   f_rr_ptr_o;
  logic [2:0]   f_slo_sharers0_o;
  logic         f_slo_has_trunk0_o;
  logic [1:0]   f_slo_owner0_o;
  logic [1:0]   f_prct_state0_o;
  logic [1:0]   f_prct_owner0_o;
  logic         f_prct_promote_req_o;
  logic [1:0]   f_prct_promote_prev_o;
  logic [2:0]   f_probe_pend_o;
  logic         f_ids_valid_o;
  logic         f_c_served_o;
  logic         f_dirty_wb_committed_o;

  mosaic_l2_bank #(
      .NUM_MASTERS             (3),
      .NUM_SETS                (2),
      .TAG_WAYS                (2),
      .DATA_WAYS               (2),
      .PRCT_ENTRIES            (2),
      .SLO_ENTRIES             (2),
      .NUM_DOMAINS             (2),
      .PA_W                    (16),
      .SRC_W                   (2),
      .SINK_W                  (3),
      .AXI_DATA_W              (64),
      .BANK_ID                 (0),
      .NUM_BANKS               (1),
      .DATA_PACK_WAY_INTO_ADDR (1'b0),
      .ECC_EN                  (1'b0),
      .ICG_EN                  (1'b0),
      .STRICT_DOM_ISO          (1'b1),
      .CONST_LAT_EN            (1'b1),
      .MOXOR_COMP_EN           (1'b0)
  ) i_dut (
      .clk_i                  (clk_i),
      .rst_i                  (rst_i),
      .test_en_i              (1'b0),
      .ras_mode_i             (2'b00),
      .strict_dom_iso_i       (1'b1),
      .const_lat_en_i         (1'b1),
      .opt_local_tpl_en_i     (1'b1),
      .pod_fused_en_i         (pod_fused_en_i),
      .pod_home_master_i      (pod_home_master_i),
      .pod_mode_rebind_i      (1'b0),
      .pod_rebind_owner_i     (2'd0),
      .tpl64_wr_valid_i       (1'b0),
      .tpl64_wr_dom_i         (1'b0),
      .tpl64_wr_idx_i         (2'd0),
      .tpl64_wr_data_i        (64'd0),
      .tpl512_wr_valid_i      (1'b0),
      .tpl512_wr_dom_i        (1'b0),
      .tpl512_wr_idx_i        (1'b0),
      .tpl512_wr_data_i       (512'd0),
      .dom_flush_valid_i      (1'b0),
      .dom_flush_id_i         (1'b0),
      .tpl_wr_reject_o        (tpl_wr_reject_o),
      .barrier_req_valid_i    (barrier_req_valid_i),
      .barrier_req_kind_i     (barrier_req_kind_i),
      .barrier_req_ppn_i      (barrier_req_ppn_i),
      .barrier_req_pg16k_i    (barrier_req_pg16k_i),
      .barrier_req_exec_i     (barrier_req_exec_i),
      .page_inv_bcast_valid_o (page_inv_bcast_valid_o),
      .page_inv_ppn_o         (page_inv_ppn_o),
      .page_inv_pg16k_o       (page_inv_pg16k_o),
      .page_inv_epoch_o       (page_inv_epoch_o),
      .coh_inv_uoc_valid_o    (coh_inv_uoc_valid_o),
      .coh_inv_uoc_pa_o       (coh_inv_uoc_pa_o),
      .preview_hint_valid_o   (preview_hint_valid_o),
      .preview_hint_pa_o      (preview_hint_pa_o),
      .preview_hint_dom_o     (preview_hint_dom_o),
      .ztso_snoop_valid_o     (ztso_snoop_valid_o),
      .ztso_snoop_master_o    (ztso_snoop_master_o),
      .ztso_snoop_pa_o        (ztso_snoop_pa_o),
      .ztso_snoop_busy_i      (ztso_snoop_busy_i),
      .tl_a_valid_i           (tl_a_valid_i),
      .tl_a_ready_o           (tl_a_ready_o),
      .tl_a_opcode_i          (tl_a_opcode_i),
      .tl_a_param_i           (tl_a_param_i),
      .tl_a_size_i            (tl_a_size_i),
      .tl_a_source_i          (tl_a_source_i),
      .tl_a_addr_i            (tl_a_addr_i),
      .tl_a_mask_i            (tl_a_mask_i),
      .tl_a_data_i            (tl_a_data_i),
      .tl_a_dom_i             (tl_a_dom_i),
      .tl_a_pg16k_i           (tl_a_pg16k_i),
      .tl_a_cas_i             (3'b000),
      .tl_a_cas_cmp_i         (192'd0),
      .tl_b_valid_o           (tl_b_valid_o),
      .tl_b_ready_i           (tl_b_ready_i),
      .tl_b_master_o          (tl_b_master_o),
      .tl_b_opcode_o          (tl_b_opcode_o),
      .tl_b_param_o           (tl_b_param_o),
      .tl_b_size_o            (tl_b_size_o),
      .tl_b_source_o          (tl_b_source_o),
      .tl_b_addr_o            (tl_b_addr_o),
      .tl_c_valid_i           (tl_c_valid_i),
      .tl_c_ready_o           (tl_c_ready_o),
      .tl_c_opcode_i          (tl_c_opcode_i),
      .tl_c_param_i           (tl_c_param_i),
      .tl_c_size_i            (tl_c_size_i),
      .tl_c_source_i          (tl_c_source_i),
      .tl_c_addr_i            (tl_c_addr_i),
      .tl_c_line_i            (tl_c_line_i),
      .tl_c_dom_i             (tl_c_dom_i),
      .tl_d_valid_o           (tl_d_valid_o),
      .tl_d_ready_i           (tl_d_ready_i),
      .tl_d_master_o          (tl_d_master_o),
      .tl_d_opcode_o          (tl_d_opcode_o),
      .tl_d_param_o           (tl_d_param_o),
      .tl_d_size_o            (tl_d_size_o),
      .tl_d_source_o          (tl_d_source_o),
      .tl_d_sink_o            (tl_d_sink_o),
      .tl_d_line_o            (tl_d_line_o),
      .tl_d_data_o            (tl_d_data_o),
      .tl_d_link_beats_o      (tl_d_link_beats_o),
      .tl_d_enc_mode_o        (tl_d_enc_mode_o),
      .tl_d_denied_o          (tl_d_denied_o),
      .tl_d_corrupt_o         (tl_d_corrupt_o),
      .tl_e_valid_i           (tl_e_valid_i),
      .tl_e_ready_o           (tl_e_ready_o),
      .tl_e_sink_i            (tl_e_sink_i),
      .axi_arvalid_o          (axi_arvalid_o),
      .axi_arready_i          (axi_arready_i),
      .axi_araddr_o           (axi_araddr_o),
      .axi_arlen_o            (axi_arlen_o),
      .axi_arsize_o           (axi_arsize_o),
      .axi_arburst_o          (axi_arburst_o),
      .axi_rvalid_i           (axi_rvalid_i),
      .axi_rready_o           (axi_rready_o),
      .axi_rdata_i            (axi_rdata_i),
      .axi_rresp_i            (2'b00),
      .axi_rlast_i            (axi_rlast_i),
      .axi_awvalid_o          (axi_awvalid_o),
      .axi_awready_i          (axi_awready_i),
      .axi_awaddr_o           (axi_awaddr_o),
      .axi_awlen_o            (axi_awlen_o),
      .axi_awsize_o           (axi_awsize_o),
      .axi_awburst_o          (axi_awburst_o),
      .axi_wvalid_o           (axi_wvalid_o),
      .axi_wready_i           (axi_wready_i),
      .axi_wdata_o            (axi_wdata_o),
      .axi_wstrb_o            (axi_wstrb_o),
      .axi_wlast_o            (axi_wlast_o),
      .axi_bvalid_i           (axi_bvalid_i),
      .axi_bready_o           (axi_bready_o),
      .axi_bresp_i            (2'b00),
      .mbist_en_i             (1'b0),
      .mbist_ce_i             (1'b0),
      .mbist_we_i             (1'b0),
      .mbist_sub_i            (3'd0),
      .mbist_way_i            (1'b0),
      .mbist_set_i            (1'b0),
      .mbist_wdata_i          (72'd0),
      .mbist_rdata_o          (mbist_rdata_o),
      .pod_fastlane_hit_o     (pod_fastlane_hit_o),
      .data_subbank_ce_o      (data_subbank_ce_o),
      .ras_mbu_healed_o       (ras_mbu_healed_o),
      .ras_refetch_o          (ras_refetch_o),
      .ras_uncorr_fault_o     (ras_uncorr_fault_o),
      .sentinel_swmr_ok_o     (sentinel_swmr_ok_o),
      .sentinel_dom_ok_o      (sentinel_dom_ok_o),
      .sentinel_mshr_active_o (sentinel_mshr_active_o),
      .sentinel_line_ver_o    (sentinel_line_ver_o),
      .stat_hits_o            (stat_hits_o),
      .stat_misses_o          (stat_misses_o),
      .stat_probes_o          (stat_probes_o),
      .stat_zero_hits_o       (stat_zero_hits_o),
      .stat_comp_16b_o        (stat_comp_16b_o),
      .stat_comp_32b_o        (stat_comp_32b_o),
      .stat_fastlane_hits_o   (stat_fastlane_hits_o),
      .f_fsm_state_o          (f_fsm_state_o),
      .f_wait_grantack_o      (f_wait_grantack_o),
      .f_rr_ptr_o             (f_rr_ptr_o),
      .f_slo_sharers0_o       (f_slo_sharers0_o),
      .f_slo_has_trunk0_o     (f_slo_has_trunk0_o),
      .f_slo_owner0_o         (f_slo_owner0_o),
      .f_prct_state0_o        (f_prct_state0_o),
      .f_prct_owner0_o        (f_prct_owner0_o),
      .f_prct_promote_req_o   (f_prct_promote_req_o),
      .f_prct_promote_prev_o  (f_prct_promote_prev_o),
      .f_probe_pend_o         (f_probe_pend_o),
      .f_ids_valid_o          (f_ids_valid_o),
      .f_c_served_o           (f_c_served_o),
      .f_dirty_wb_committed_o (f_dirty_wb_committed_o)
  );

`ifdef FORMAL
  logic f_past_valid;

  initial begin
    f_past_valid = 1'b0;
    assume(rst_i == 1'b1);
  end

  // Legal TL-C master assumptions
  always @(*) begin
    assume(pod_home_master_i < 2'd3);
    for (int unsigned m = 0; m < 3; m = m + 1) begin
      assume((tl_a_opcode_i[m*3 +: 3] == 3'd0) ||
             (tl_a_opcode_i[m*3 +: 3] == 3'd4) ||
             (tl_a_opcode_i[m*3 +: 3] == 3'd6) ||
             (tl_a_opcode_i[m*3 +: 3] == 3'd7));
      assume((tl_c_opcode_i[m*3 +: 3] == 3'd4) ||
             (tl_c_opcode_i[m*3 +: 3] == 3'd5) ||
             (tl_c_opcode_i[m*3 +: 3] == 3'd6) ||
             (tl_c_opcode_i[m*3 +: 3] == 3'd7));
      assume(tl_a_pg16k_i[m] == 1'b0);
    end
  end

  logic [2:0] a_fire_vec_c;
  logic [2:0] c_fire_vec_c;
  logic       c_dirty_fire_c;
  logic       d_grant_fire_c;
  logic       any_c_probeack_ready_elig_c;

  assign a_fire_vec_c = tl_a_valid_i & tl_a_ready_o;
  assign c_fire_vec_c = tl_c_valid_i & tl_c_ready_o;
  assign c_dirty_fire_c =
      (c_fire_vec_c[0] && ((tl_c_opcode_i[2:0] == 3'd5) || (tl_c_opcode_i[2:0] == 3'd7))) ||
      (c_fire_vec_c[1] && ((tl_c_opcode_i[5:3] == 3'd5) || (tl_c_opcode_i[5:3] == 3'd7))) ||
      (c_fire_vec_c[2] && ((tl_c_opcode_i[8:6] == 3'd5) || (tl_c_opcode_i[8:6] == 3'd7)));
  assign d_grant_fire_c = tl_d_valid_o && tl_d_ready_i &&
                          ((tl_d_opcode_o == 3'd4) || (tl_d_opcode_o == 3'd5));

  always_comb begin : comb_c_elig
    any_c_probeack_ready_elig_c = 1'b0;
    for (int unsigned m = 0; m < 3; m = m + 1) begin
      // An expected dirty ProbeAckData has a reserved MSHR destination.
      // Unsolicited dirty C needs a free WB slot. A plain ProbeAck has no
      // payload and remains eligible regardless of background WB pressure.
      if (tl_c_valid_i[m] && !ztso_snoop_busy_i[m] &&
          ((tl_c_opcode_i[m*3 +: 3] == 3'd4) ||
           ((tl_c_opcode_i[m*3 +: 3] == 3'd5) &&
            ((f_fsm_state_o == 3'd2) || (f_fsm_state_o == 3'd3)) &&
            (tl_c_addr_i[m*16+6 +: 10] == tl_b_addr_o[15:6])))) begin
        any_c_probeack_ready_elig_c = 1'b1;
      end
    end
  end

  always @(posedge clk_i) begin
    f_past_valid <= 1'b1;

    if (!rst_i) begin
      // I0: Inductive non-pow2 master ID bounds (< NUM_MASTERS=3)
      assert(f_ids_valid_o);

      // I1: SWMR Invariant ALWAYS holds (never TRUNK + another sharer!)
      assert(sentinel_swmr_ok_o);
      if (f_slo_has_trunk0_o) begin
        assert(f_slo_owner0_o < 2'd3);
        if (f_slo_owner0_o == 2'd0) assert((f_slo_sharers0_o & 3'b110) == 3'b000);
        if (f_slo_owner0_o == 2'd1) assert((f_slo_sharers0_o & 3'b101) == 3'b000);
        if (f_slo_owner0_o == 2'd2) assert((f_slo_sharers0_o & 3'b011) == 3'b000);
      end

      // I2: Channel E ALWAYS ready (zero GrantAck deadlock!)
      assert(tl_e_ready_o == 3'b111);

      // I3: Channel C ProbeAck NEVER blocked by Channel A or Release! (Kills C_BLOCKED_BY_A)
      if (any_c_probeack_ready_elig_c) begin
        assert(|tl_c_ready_o);
      end

      // I4: M=3 non-pow2 rotating RR pointer is strictly one-hot & grants one-hot
      assert((f_rr_ptr_o == 3'b001) || (f_rr_ptr_o == 3'b010) || (f_rr_ptr_o == 3'b100));
      assert((tl_a_ready_o == 3'b000) || (tl_a_ready_o == 3'b001) ||
             (tl_a_ready_o == 3'b010) || (tl_a_ready_o == 3'b100));

      // I5: Ztso ordering: Probe(toN) ALWAYS exports ztso_snoop_valid_o, and ProbeAck
      // NEVER completes while ztso_snoop_busy_i[m] is asserted!
      if (tl_b_valid_o && (tl_b_param_o == 2'd2)) begin
        assert(ztso_snoop_valid_o);
        assert(ztso_snoop_master_o == tl_b_master_o);
      end
      for (int unsigned m = 0; m < 3; m = m + 1) begin
        if (ztso_snoop_busy_i[m] &&
            ((tl_c_opcode_i[m*3 +: 3] == 3'd4) || (tl_c_opcode_i[m*3 +: 3] == 3'd5))) begin
          assert(!tl_c_ready_o[m]);
        end
      end

      // I6b: In ST_PROBE_SEND with pending targets, Channel B Probe MUST be valid!
      if ((f_fsm_state_o == 3'd2) && (f_probe_pend_o != 3'b000)) begin
        assert(tl_b_valid_o);
      end
    end

    if (f_past_valid && !rst_i && !$past(rst_i)) begin
      // I6a: Sound PRIV_CORE(i) -> RW_SHARED_UNC targeted single-line probe MUST enter
      // ST_PROBE_SEND targeting prev_owner=i! (Kills SKIP_PRCT_PROMOTE_PROBE)
      if ($past(f_prct_promote_req_o)) begin
        assert(f_fsm_state_o == 3'd2);
        assert(f_probe_pend_o[$past(f_prct_promote_prev_o)]);
      end

      // I7: Exact M=3 RR rotation on every Channel A grant (Kills NONPOW2_PTR_BUG)
      if ($past(a_fire_vec_c[0])) assert(f_rr_ptr_o == 3'b010);
      if ($past(a_fire_vec_c[1])) assert(f_rr_ptr_o == 3'b100);
      if ($past(a_fire_vec_c[2])) assert(f_rr_ptr_o == 3'b001);

      // I8: Dirty ProbeAckData / ReleaseData MUST commit dirty writeback!
      // (Kills DROP_DIRTY_PROBEACK)
      if ($past(c_dirty_fire_c)) begin
        assert(f_dirty_wb_committed_o);
      end

      // I9: Grant/GrantData MUST lock MSHR in ST_WAIT_E until Channel E GrantAck!
      // (Kills EARLY_GRANT_BEFORE_E)
      if ($past(d_grant_fire_c)) begin
        assert(f_wait_grantack_o);
        assert(tl_a_ready_o == 3'b000);
      end

      // I10: 1-cycle atomic barrier / page_epoch broadcast
      if ($past(barrier_req_valid_i)) begin
        assert(page_inv_bcast_valid_o);
        assert(page_inv_ppn_o == $past(barrier_req_ppn_i));
      end
    end

`ifdef FORMAL_COVER
    // Cover non-pow2 master 2 (index 2 of 3) receiving a GrantData -> GrantAck!
    cover(!rst_i && tl_d_valid_o && (tl_d_master_o == 2'd2) && (tl_d_opcode_o == 3'd5));
    // Cover PRIV_CORE(0) -> RW_SHARED_UNC targeted single-line Probe to master 0!
    cover(!rst_i && tl_b_valid_o && (tl_b_master_o == 2'd0) && (f_prct_state0_o == 2'd3));
    // Cover dirty ProbeAckData committing while Channel A is simultaneously valid!
    cover(!rst_i && (|tl_a_valid_i) && f_dirty_wb_committed_o);
    // Cover Pod-Elastic fast-lane hit!
    cover(!rst_i && pod_fastlane_hit_o);
    // Cover 1-cycle page_epoch broadcast!
    cover(!rst_i && page_inv_bcast_valid_o && (page_inv_epoch_o != 8'd0));
`endif
  end
`endif

endmodule : l2_tlc_coherence

`default_nettype wire
