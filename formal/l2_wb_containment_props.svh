`ifdef FORMAL_SCRUB_REVOKE
// Local port/ownership transitions are proved independently of the queued
// payload and arbitrary tracked-line invariants below.
wire f_c_fire = |(tl_c_ready_o & tl_c_valid_i);
wire f_revoke_scrub = scrub_pend_q &&
    ((dom_flush_valid_i && dom_flush_id_i == scrub_dom_q) ||
     (cmo_can_accept_c && cmo_req_op_i[0] &&
      (cmo_req_all_i || (cmo_set_c == scrub_set_q && cmo_tag_c == scrub_tag_q))) ||
     (f_c_fire && c_has_data_c && c_set_c == scrub_set_q &&
      ((c_target_tway_c == scrub_tway_q) || wr_evict_tways_c[scrub_tway_q])));
wire [SET_W+TWAY_W+DWAY_W+TAG_W+DOM_W+8:0] f_scrub_identity =
    {scrub_set_q, scrub_tway_q, scrub_dway_q, scrub_tag_q, scrub_dom_q, scrub_half_q, scrub_ver_q};
logic f_scrub_past;
initial begin
  f_scrub_past = 1'b0;
  assume (rst_i);
end
always @(posedge clk_i) begin
  f_scrub_past <= 1'b1;
  if (!rst_i) begin
    if (f_revoke_scrub) assert (!scrub_exec_c);
    if (scrub_exec_c && scrub_footprint_ok_c) begin
      assert (data_we_c && data_set_c == scrub_set_q && data_way_c == scrub_dway_q);
      assert (tag_we_c && tag_wset_c == scrub_set_q && tag_wway_c == scrub_tway_q);
      assert (tag_valid_q[scrub_set_q][scrub_tway_q] &&
              tag_ver_q[scrub_set_q][scrub_tway_q] == scrub_ver_q);
    end
    if (f_scrub_past && !$past(rst_i) && $past(f_revoke_scrub))
      assert (!scrub_pend_q || f_scrub_identity != $past(f_scrub_identity));
    if (f_scrub_past && !$past(rst_i)) begin
      if ($past(wb_b_fire_c && wb_wait_q && probe_got_dirty_q && (axi_bresp_i != 2'b00)))
        assert (wb_err_rsp_q);
      if ($past(axi_arvalid_o && !axi_arready_i))
        assert (axi_arvalid_o && $stable(axi_araddr_o));
    end
  end
end
`else
// Included only in the dedicated bank writeback proof. Remember failures at
// the public AW/B interface independently of the implementation's poison CAM.
(* anyconst *) logic [LINE_ADDR_W-1:0] f_watched_line;
(* anyconst *) logic [8:0] f_payload_bit;
logic [LINE_ADDR_W-1:0] f_aw_addr;
logic [LINE_ADDR_W-1:0] f_a_addr;
logic f_a_dirty_put;
logic f_watch_failed, f_other_failed, f_denied_request, f_wb_past, f_owner_supplied;
wire f_a_fire = |(tl_a_ready_o & tl_a_valid_i);
logic [NUM_MASTERS-1:0] f_clamp_grants;
logic [LINE_ADDR_W-1:0] f_clamp_addr;
always @* begin
  f_clamp_grants = '0;
  f_clamp_addr = '0;
  for (int m = 0; m < NUM_MASTERS; m++) begin
    if (tl_a_valid_i[m] && tl_a_ready_o[m] && tl_a_dirty_wb_i[m] && tl_a_deny_dirty_wb_i[m] &&
        (tl_a_opcode_i[3*m +: 3] == OP_A_PUT_FULL || tl_a_opcode_i[3*m +: 3] == OP_A_PUT_PARTIAL)) begin
      f_clamp_grants[m] = 1'b1;
      f_clamp_addr = tl_a_addr_i[PA_W*m+6 +: LINE_ADDR_W];
    end
  end
end
wire f_clamp_fire = |f_clamp_grants;
wire f_c_fire = |(tl_c_ready_o & tl_c_valid_i);
wire f_bg_c = f_c_fire && c_has_data_c && !c_matches_active_probe_c;
wire f_a_response = tl_d_valid_o && (tl_d_opcode_o != OP_D_RELEASE_ACK);
wire f_failed_b = axi_bvalid_i && axi_bready_o && (axi_bresp_i != 2'b00) &&
                  (!wb_wait_q || f_owner_supplied || f_a_dirty_put);
wire f_dirty_put_read_error = f_a_dirty_put &&
    ((axi_rvalid_i && axi_rready_o && axi_rresp_i != 0) ||
     (fsm_q == ST_DECODE_RSP && dec_uncorr_eff_c && !dec_refetch_eff_c));
initial begin
  f_wb_past = 1'b0;
  assume (rst_i);
end

always @(posedge clk_i) begin
  f_wb_past <= 1'b1;
  if (rst_i) begin
    f_aw_addr <= '0;
    f_a_addr <= '0;
    f_a_dirty_put <= 1'b0;
    f_watch_failed <= 1'b0;
    f_other_failed <= 1'b0;
    f_denied_request <= 1'b0;
    f_owner_supplied <= 1'b0;
  end else begin
    if (axi_awvalid_o && axi_awready_i) f_aw_addr <= axi_awaddr_o[PA_W-1:6];
    if (f_failed_b) begin
      if (f_aw_addr == f_watched_line) f_watch_failed <= 1'b1;
      else                             f_other_failed <= 1'b1;
    end
    if (f_dirty_put_read_error) begin
      if (f_a_addr == f_watched_line) f_watch_failed <= 1'b1;
      else                            f_other_failed <= 1'b1;
    end
    if (f_clamp_fire) begin
      if (f_clamp_addr == f_watched_line) f_watch_failed <= 1'b1;
      else                                f_other_failed <= 1'b1;
    end
    if (f_a_fire) begin
      f_denied_request <= f_clamp_fire || (f_watch_failed && ((a_line_addr_c == f_watched_line) || f_other_failed));
      f_owner_supplied <= 1'b0;
      assert (a_quarantined_c == (f_clamp_fire || wb_poison_all_q ||
              (wb_poison_valid_q && wb_poison_addr_q == a_line_addr_c)));
    end
    for (int m = 0; m < NUM_MASTERS; m++) begin
      if (tl_a_valid_i[m] && tl_a_ready_o[m]) begin
        f_a_addr <= tl_a_addr_i[PA_W*m+6 +: LINE_ADDR_W];
        f_a_dirty_put <= tl_a_dirty_wb_i[m] &&
            (tl_a_opcode_i[3*m +: 3] == OP_A_PUT_FULL || tl_a_opcode_i[3*m +: 3] == OP_A_PUT_PARTIAL);
      end
    end
    if (f_c_fire && c_has_data_c && c_matches_active_probe_c) f_owner_supplied <= 1'b1;
    if (f_a_response && tl_d_ready_i) f_denied_request <= 1'b0;

    assert (!wb_pend_q || wb_active_q);
    assert (f_clamp_fire == a_clamp_fail_c);
    assert (f_a_addr == req_line_addr_c && f_a_dirty_put == req_dirty_put_c);
    assert (f_owner_supplied == probe_got_dirty_q);
    assert (!wb_poison_all_q || wb_poison_valid_q);
    if (wb_aw_sent_q && wb_active_q) assert (f_aw_addr == wb_addr_q);
    if (f_watch_failed) assert (wb_poison_all_q ||
                                (wb_poison_valid_q && wb_poison_addr_q == f_watched_line));
    if (f_other_failed) assert (wb_poison_all_q ||
                                (wb_poison_valid_q && wb_poison_addr_q != f_watched_line));
    if (f_failed_b && !wb_poison_all_q && f_aw_addr == f_watched_line &&
        a_line_addr_c == f_watched_line) assert (!f_a_fire || f_clamp_fire);
    if (f_bg_c && fsm_q != ST_IDLE) assert (c_addr_c[PA_W-1:6] != req_addr_q[PA_W-1:6]);
    // No earlier same-line A can be refilling or offering D while an
    // independent write to that line awaits B. All-bank containment can
    // admit an already-denied A even while background C continues draining.
    if (fsm_q != ST_IDLE && !wb_poison_all_q && !(f_denied_request && req_dirty_put_c)) begin
      if (wb_active_q && !wb_wait_q) assert (wb_addr_q != req_line_addr_c);
      if (wb_pend_q) assert (wb_pend_addr_q != req_line_addr_c);
    end

    // A poisoned request has a registered, stable D response without a
    // backing read, coherent probe, data write, or new AXI write enqueue.
    if (f_denied_request) begin
      assert (fsm_q == ST_DECODE_RSP && mshr_line_valid_q && wb_err_rsp_q);
      assert (!s3_sram_valid_q && !rel_ack_pend_q && !need_data_wr_q && !wb_wait_q);
      assert (f_a_response && tl_d_denied_o && tl_d_line_o == 0 && tl_d_data_o == 0);
      assert (tl_d_corrupt_o == ((tl_d_opcode_o == OP_D_ACCESS_ACK_DATA) ||
                                (tl_d_opcode_o == OP_D_GRANT_DATA)));
      assert (!axi_arvalid_o && !tl_b_valid_o && !mshr_data_write_c && !pod_fastlane_hit_o);
    end
    if (f_wb_past && !$past(rst_i)) begin
      if ($past(f_failed_b || f_dirty_put_read_error || f_clamp_fire)) assert (ras_uncorr_fault_o);
      if ($past(f_failed_b && f_dirty_put_read_error && f_a_addr != f_aw_addr)) assert (wb_poison_all_q);
      if ($past(f_failed_b && f_clamp_fire && f_clamp_addr != f_aw_addr)) assert (wb_poison_all_q);
      if ($past(f_clamp_fire)) assert (f_denied_request && tl_d_opcode_o == OP_D_ACCESS_ACK);
      if ($past(f_clamp_fire && (!wb_active_q || (wb_b_fire_c && !wb_pend_q))))
        assert (!wb_active_q && !wb_pend_q && !axi_awvalid_o && !axi_wvalid_o);
      if ($past(f_clamp_fire && wb_active_q && !wb_b_fire_c)) begin
        assert (wb_active_q && $stable(wb_addr_q) && $stable(wb_pend_q));
        assert (wb_line_q[f_payload_bit] == $past(wb_line_q[f_payload_bit]));
      end
      if ($past(f_denied_request && !tl_d_ready_i)) begin
        assert (f_a_response && tl_d_denied_o && $stable(tl_d_source_o) &&
                $stable(tl_d_opcode_o) && $stable(tl_d_master_o) && $stable(tl_d_sink_o));
      end
      // A completing B and a new C may both fire. A full tail gets promoted
      // before the new C occupies it. Each payload bit is independently watched.
      if ($past(wb_b_fire_c && wb_pend_q)) begin
        assert (wb_active_q && wb_addr_q == $past(wb_pend_addr_q));
        assert (wb_line_q[f_payload_bit] == $past(wb_pend_line_q[f_payload_bit]));
      end
      if ($past(f_bg_c)) begin
        if ($past(!wb_active_q || (wb_b_fire_c && !wb_pend_q))) begin
          assert (wb_active_q && wb_addr_q == $past(c_addr_c[PA_W-1:6]));
          assert (wb_line_q[f_payload_bit] == $past(c_line_c[f_payload_bit]));
        end else begin
          assert (wb_pend_q && wb_pend_addr_q == $past(c_addr_c[PA_W-1:6]));
          assert (wb_pend_line_q[f_payload_bit] == $past(c_line_c[f_payload_bit]));
        end
      end
    end
  end
end

`ifdef FORMAL_WB_COVER
// Reachability on legal, non-overlapping releases. B is offered only after
// AW and all four 128-bit W beats. The proof above admits arbitrary stalls.
logic [4:0] f_wb_cycle;
logic f_ack_before_b, f_saw_slverr, f_saw_decerr, f_saw_ok;
always @* begin
  if (f_wb_past) assume (!rst_i);
  assume (f_watched_line == '0);
  assume (axi_awready_i && axi_wready_i && tl_d_ready_i);
  assume (axi_bvalid_i == axi_bready_o);
  assume (tl_c_line_i == 0 && tl_c_param_i == 1 && tl_c_size_i == 6 && tl_c_source_i == 0);
  assume (tl_a_param_i == 0 && tl_a_size_i == 3 && tl_a_source_i == 0 && tl_a_pg16k_i == 0);
  assume (ras_mode_i == 0 && par_inj_err_i == 0 && !pod_fused_en_i && !barrier_req_valid_i);
  assume (!axi_rvalid_i && !tpl64_wr_valid_i && !tpl512_wr_valid_i);
  assume (!mbist_en_i && !dom_flush_valid_i && !cmo_req_valid_i);
  assume (tl_b_ready_i && tl_e_valid_i == 0 && ztso_snoop_busy_i == 0);
  assume (tl_c_valid_i == ((f_wb_cycle == 0 || f_wb_cycle == 12) ? 1 : 0));
  assume (tl_c_opcode_i[2:0] == OP_C_RELEASE_DATA && tl_c_dom_i == 0);
  assume (tl_c_addr_i[PA_W-1:0] == ((f_wb_cycle == 12) ? 16'h1080 : 0));
  assume (tl_a_valid_i == ((f_wb_cycle == 7 || f_wb_cycle == 20) ? 1 : 0));
  assume (tl_a_opcode_i[2:0] == OP_A_GET && !tl_a_cas_i[0] && tl_a_dom_i == 0);
  assume (tl_a_addr_i[PA_W-1:0] == ((f_wb_cycle == 20) ? 16'h2100 : 0));
end
always @(posedge clk_i) begin
  if (rst_i) begin
    f_wb_cycle <= 0;
    f_ack_before_b <= 0;
    f_saw_slverr <= 0;
    f_saw_decerr <= 0;
    f_saw_ok <= 0;
  end else begin
    if (f_wb_cycle != 31) f_wb_cycle <= f_wb_cycle + 1'b1;
    if (f_wb_cycle < 6 && tl_d_valid_o && tl_d_opcode_o == OP_D_RELEASE_ACK)
      f_ack_before_b <= 1;
    if (wb_b_fire_c && f_aw_addr == f_watched_line && f_ack_before_b) begin
      f_saw_slverr <= axi_bresp_i == 2'b10;
      f_saw_decerr <= axi_bresp_i == 2'b11;
      f_saw_ok <= axi_bresp_i == 2'b00;
    end
    cover (f_wb_cycle < 12 && f_saw_slverr && f_denied_request && f_a_response && tl_d_denied_o);
    cover (f_wb_cycle < 12 && f_saw_decerr && f_denied_request && f_a_response && tl_d_denied_o);
    cover (f_wb_cycle < 12 && f_saw_ok && f_a_response && !tl_d_denied_o);
    cover (f_wb_cycle > 20 && f_watch_failed && f_other_failed &&
           req_addr_q[PA_W-1:6] != f_watched_line && f_a_response && tl_d_denied_o);
  end
end
`endif
`endif

`ifdef FORMAL_WB_TAGGED_COVER
// A tagged L1 Put merges one word into a cold line. A separate Get by the
// same requester observes the final success or containment via public D.
logic [5:0] f_put_cycle;
logic [2:0] f_rbeats;
logic f_put_b_slv, f_put_b_dec, f_put_r_slv, f_put_r_dec, f_put_ok;
wire f_follow_get = f_put_cycle > 22 && req_opcode_q == OP_A_GET && tl_d_valid_o;
always @* begin
  if (f_wb_past) assume (!rst_i);
  assume (f_watched_line == 0);
  assume (tl_a_valid_i == ((f_put_cycle == 0 || f_put_cycle == 22) ? 1 : 0));
  assume (tl_a_opcode_i[2:0] == (f_put_cycle == 0 ? OP_A_PUT_FULL : OP_A_GET));
  assume (tl_a_dirty_wb_i == (f_put_cycle == 0 ? 1 : 0));
  assume (tl_a_deny_dirty_wb_i == 0);
  assume (tl_a_addr_i[PA_W-1:0] == 16'h18 && tl_a_mask_i[7:0] == 8'hff);
  assume (tl_a_data_i[63:0] == 64'h81fb2394c5e7a60d && tl_a_dom_i == 0);
  assume (tl_a_size_i == 3 && tl_a_param_i == 0 && tl_a_source_i == 0 && tl_a_cas_i == 0 && tl_a_pg16k_i == 0);
  assume (tl_c_valid_i == 0 && tl_e_valid_i == 0 && tl_b_ready_i && tl_d_ready_i);
  assume (axi_arready_i && axi_awready_i && axi_wready_i && axi_bvalid_i == axi_bready_o);
  assume (axi_rvalid_i == (f_rbeats != 0) && axi_rlast_i == (f_rbeats == 1) && axi_rdata_i == 0);
  if (f_rbeats != 1) assume (axi_rresp_i == 0);
  assume (!pod_fused_en_i && !const_lat_en_i && ras_mode_i == 0 && par_inj_err_i == 0);
  assume (!barrier_req_valid_i && !cmo_req_valid_i && !dom_flush_valid_i && !mbist_en_i);
  assume (!tpl64_wr_valid_i && !tpl512_wr_valid_i && ztso_snoop_busy_i == 0);
end
always @(posedge clk_i) begin
  if (rst_i) begin
    f_put_cycle <= 0; f_rbeats <= 0;
    f_put_b_slv <= 0; f_put_b_dec <= 0; f_put_r_slv <= 0; f_put_r_dec <= 0; f_put_ok <= 0;
  end else begin
    if (f_put_cycle != 63) f_put_cycle <= f_put_cycle + 1'b1;
    if (axi_arvalid_o && axi_arready_i) f_rbeats <= 4;
    else if (axi_rvalid_i && axi_rready_o) f_rbeats <= f_rbeats - 1'b1;
    if (f_a_dirty_put && wb_b_fire_c) begin
      f_put_b_slv <= axi_bresp_i == 2; f_put_b_dec <= axi_bresp_i == 3; f_put_ok <= axi_bresp_i == 0;
    end
    if (f_a_dirty_put && axi_rvalid_i && axi_rready_o && axi_rlast_i) begin
      f_put_r_slv <= axi_rresp_i == 2; f_put_r_dec <= axi_rresp_i == 3;
    end
    cover (f_follow_get && f_put_b_slv && tl_d_denied_o && tl_d_corrupt_o);
    cover (f_follow_get && f_put_b_dec && tl_d_denied_o && tl_d_corrupt_o);
    cover (f_follow_get && f_put_r_slv && tl_d_denied_o && tl_d_corrupt_o);
    cover (f_follow_get && f_put_r_dec && tl_d_denied_o && tl_d_corrupt_o);
    cover (f_follow_get && f_put_ok && !tl_d_denied_o && tl_d_data_o == 64'h81fb2394c5e7a60d);
  end
end
`endif

`ifdef FORMAL_SCRUB_REVOKE
// A DIR lookup has not yet bound the current MSHR to a physical data way.
// Check the external handshake, including an eligible different-set sender.
for (genvar m = 0; m < NUM_MASTERS; m++) begin : g_lookup_collision_check
  always @(posedge clk_i) begin
    if (!rst_i && fsm_q == ST_TAG_DIR && tl_c_valid_i[m] &&
        tl_c_opcode_i[3*m +: 3] == OP_C_PROBE_ACK_DATA) begin
      if (tl_c_addr_i[PA_W*m+6 +: SET_W] == req_addr_q[6 +: SET_W])
        assert (!tl_c_ready_o[m]);
      else if (tl_c_valid_i == idx_to_oh(MID_W'(m)) && !ztso_snoop_busy_i[m] &&
               (!wb_pend_q || wb_b_fire_c))
        assert (tl_c_ready_o[m]);
    end
  end
end
always @(posedge clk_i) begin
  if (!rst_i && axi_arvalid_o) begin
    assert (axi_arburst_o == 2'b10);
    if (AXI_DATA_W == 128) begin
      assert (axi_arsize_o == 4 && axi_arlen_o == 3);
      assert (axi_araddr_o == {req_addr_q[PA_W-1:4], 4'b0000});
    end else begin
      assert (axi_arsize_o == 3 && axi_arlen_o == 7);
      assert (axi_araddr_o == {req_addr_q[PA_W-1:3], 3'b000});
    end
  end
end
`endif

`ifdef FORMAL_WB_CLAMP_COVER
// Mode 0 submits two rejected words of X, a rejected Y, then a Get to Z.
// Mode 1 sends X by ReleaseData and rejects Y on the exact erroneous B edge.
(* anyconst *) logic f_clamp_bg_mode;
logic [4:0] f_clamp_step;
logic f_first_clamp_ack, f_repeat_single, f_seen_clamp_pair;
wire f_background_b = axi_bvalid_i && axi_bready_o;
wire f_send_clamp = f_clamp_bg_mode ? f_background_b :
                    (f_clamp_step == 0 || f_clamp_step == 4 || f_clamp_step == 8);
always @* begin
  if (f_wb_past) assume (!rst_i);
  assume (tl_a_valid_i == ((f_send_clamp || f_clamp_step == 12) ? 1 : 0));
  assume (tl_a_opcode_i == (f_clamp_step == 12 ? OP_A_GET : OP_A_PUT_FULL));
  assume (tl_a_dirty_wb_i == (f_send_clamp ? 1 : 0) && tl_a_deny_dirty_wb_i == (f_send_clamp ? 1 : 0));
  assume (tl_a_addr_i[PA_W-1:0] == (f_clamp_step == 12 ? 16'h300 :
          (f_clamp_bg_mode || f_clamp_step == 8 ? 16'h200 : (f_clamp_step == 4 ? 16'h108 : 16'h100))));
  assume (tl_a_param_i == 0 && tl_a_source_i == 0 && tl_a_size_i == 3 && tl_a_mask_i == 8'hff);
  assume (tl_a_cas_i == 0 && tl_a_pg16k_i == 0 && tl_a_dom_i == 0 && tl_a_data_i == 0);
  assume (tl_c_valid_i == ((f_clamp_bg_mode && f_clamp_step == 0) ? 1 : 0));
  assume (tl_c_opcode_i == OP_C_RELEASE_DATA && tl_c_param_i == 1 && tl_c_size_i == 6);
  assume (tl_c_addr_i[PA_W-1:0] == 16'h100 && tl_c_line_i == 0 && tl_c_source_i == 0 && tl_c_dom_i == 0);
  assume (tl_b_ready_i && tl_d_ready_i && tl_e_valid_i == 0 && ztso_snoop_busy_i == 0);
  assume (axi_awready_i && axi_wready_i && axi_bvalid_i == axi_bready_o && axi_bresp_i == 3);
  assume (axi_arready_i && !axi_rvalid_i && ras_mode_i == 0 && par_inj_err_i == 0);
  assume (!cmo_req_valid_i && !barrier_req_valid_i && !dom_flush_valid_i && !mbist_en_i);
  assume (!tpl64_wr_valid_i && !tpl512_wr_valid_i && !pod_fused_en_i);
end
always @(posedge clk_i) begin
  if (rst_i) begin
    f_clamp_step <= 0; f_first_clamp_ack <= 0; f_repeat_single <= 0; f_seen_clamp_pair <= 0;
  end else begin
    if (f_clamp_step != 31) f_clamp_step <= f_clamp_step + 1'b1;
    if (f_clamp_step == 1 && tl_d_valid_o && tl_d_opcode_o == OP_D_ACCESS_ACK && tl_d_denied_o && !tl_d_corrupt_o)
      f_first_clamp_ack <= 1;
    if (f_clamp_step == 5 && f_first_clamp_ack && tl_d_valid_o && tl_d_denied_o &&
        wb_poison_valid_q && !wb_poison_all_q) f_repeat_single <= 1;
    if (f_clamp_fire && f_failed_b && f_clamp_addr != f_aw_addr) f_seen_clamp_pair <= 1;
    cover (!f_clamp_bg_mode && f_repeat_single && wb_poison_all_q && f_clamp_step == 13 &&
           tl_d_valid_o && tl_d_denied_o && tl_d_corrupt_o && tl_d_line_o == 0);
    cover (f_clamp_bg_mode && f_seen_clamp_pair && wb_poison_all_q && f_clamp_step == 13 &&
           tl_d_valid_o && tl_d_denied_o && tl_d_corrupt_o && tl_d_line_o == 0);
  end
end
`endif
