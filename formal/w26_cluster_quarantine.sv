// SPDX-License-Identifier: Apache-2.0
// End-to-end Bank -> Directory -> NC/SBA Bypass Quarantine formal proof (P1-L2-03).
// Instantiates production `mosaic_l2_coh_dir` with 2 real `mosaic_l2_bank` instances
// and proves:
//   1. Exact bijective XOR bank-hash routing for concurrent NC (q=0) & SBA (q=1) lookups.
//   2. Single-line failure poisons ONLY that line in its owning bank; peer bank is untouched.
//   3. Two distinct failed lines in one bank escalate to `wb_poison_all_q` for that bank
//      while keeping the healthy peer bank 100% unpoisoned (zero collateral kills).
//   4. Sticky monotonicity of quarantine records across all subsequent cycles until reset.
`default_nettype none

module w26_cluster_quarantine (
    input logic        clk_i,
    input logic        rst_i,
    input logic [1:0]  tl_a_valid_i,
    input logic [5:0]  tl_a_opcode_i,
    input logic [1:0]  tl_a_dirty_wb_i,
    input logic [1:0]  tl_a_deny_dirty_wb_i,
    input logic [5:0]  tl_a_param_i,
    input logic [5:0]  tl_a_size_i,
    input logic [7:0]  tl_a_source_i,
    input logic [47:0] tl_a_addr_i,
    input logic [15:0] tl_a_mask_i,
    input logic [127:0] tl_a_data_i,
    input logic [1:0]  tl_a_dom_i,
    input logic [1:0]  tl_a_pg16k_i,
    input logic [1:0]  tl_a_cas_i,
    input logic [127:0] tl_a_cas_cmp_i,
    input logic [1:0]  tl_b_ready_i,
    input logic [1:0]  tl_c_valid_i,
    input logic [5:0]  tl_c_opcode_i,
    input logic [5:0]  tl_c_param_i,
    input logic [5:0]  tl_c_size_i,
    input logic [7:0]  tl_c_source_i,
    input logic [47:0] tl_c_addr_i,
    input logic [1023:0] tl_c_line_i,
    input logic [1:0]  tl_c_dom_i,
    input logic [1:0]  tl_d_ready_i,
    input logic [1:0]  tl_e_valid_i,
    input logic [7:0]  tl_e_sink_i,
    input logic [1:0]  axi_arready_i,
    input logic [1:0]  axi_rvalid_i,
    input logic [127:0] axi_rdata_i,
    input logic [3:0]  axi_rresp_i,
    input logic [1:0]  axi_rlast_i,
    input logic [1:0]  axi_awready_i,
    input logic [1:0]  axi_wready_i,
    input logic [1:0]  axi_bvalid_i,
    input logic [3:0]  axi_bresp_i,
    input logic [35:0] bypass_line_i
);
  localparam int unsigned PA_W = 24;
  localparam int unsigned LINE_W = PA_W - 6; // 18

  logic [1:0]   bypass_poison_o;
  logic [1:0]   tl_a_ready_o, tl_b_valid_o, tl_c_ready_o, tl_d_valid_o, tl_d_denied_o, tl_d_corrupt_o, tl_e_ready_o;
  logic [1:0]   axi_arvalid_o, axi_rready_o, axi_awvalid_o, axi_wvalid_o, axi_wlast_o, axi_bready_o;
  logic [1:0]   bank_ras_uncorr_o;
  logic [1:0]          f_bank_poison_valid_o;
  logic [1:0]          f_bank_poison_all_o;
  logic [2*LINE_W-1:0] f_bank_poison_addr_o;
  logic [1:0]          f_bank_custody_fail_o;
  logic [2*LINE_W-1:0] f_bank_failed_line_o;

  mosaic_l2_coh_dir #(
      .NUM_MASTERS    (2),
      .NUM_BANKS      (2),
      .NUM_SETS       (2),
      .TAG_WAYS       (2),
      .DATA_WAYS      (2),
      .PRCT_ENTRIES   (2),
      .SLO_ENTRIES    (2),
      .NUM_DOMAINS    (2),
      .PA_W           (PA_W),
      .SRC_W          (4),
      .SINK_W         (4),
      .AXI_DATA_W     (64),
      .ECC_EN         (1'b0),
      .ICG_EN         (1'b0),
      .STRICT_DOM_ISO (1'b0),
      .CONST_LAT_EN   (1'b0)
  ) dut (
      .clk_i                  (clk_i),
      .rst_i                  (rst_i),
      .test_en_i              (1'b0),
      .ras_mode_i             (2'b00),
      .strict_dom_iso_i       (1'b0),
      .const_lat_en_i         (1'b0),
      .opt_local_tpl_en_i     (1'b0),
      .pod_fused_en_i         (1'b0),
      .pod_home_master_i      (1'b0),
      .pod_mode_rebind_i      (1'b0),
      .pod_rebind_owner_i     (1'b0),
      .pod_rebind_old_mask_i  (2'b11),
      .cmo_req_valid_i        (1'b0),
      .cmo_req_all_i          (1'b0),
      .cmo_req_op_i           (2'd0),
      .cmo_req_pa_i           ({PA_W{1'b0}}),
      .cmo_req_ready_o        (),
      .bypass_line_i          (bypass_line_i),
      .bypass_poison_o        (bypass_poison_o),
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
      .tpl_wr_reject_o        (),
      .barrier_req_valid_i    (1'b0),
      .barrier_req_kind_i     (2'd0),
      .barrier_req_ppn_i      (12'd0),
      .barrier_req_pg16k_i    (1'b0),
      .barrier_req_exec_i     (1'b0),
      .page_inv_bcast_valid_o (),
      .page_inv_ppn_o         (),
      .page_inv_pg16k_o       (),
      .page_inv_epoch_o       (),
      .coh_inv_uoc_valid_o    (),
      .coh_inv_uoc_all_o      (),
      .coh_inv_uoc_pa_o       (),
      .preview_hint_valid_o   (),
      .preview_hint_pa_o      (),
      .preview_hint_dom_o     (),
      .ztso_snoop_valid_o     (),
      .ztso_snoop_all_o       (),
      .ztso_snoop_pa_o        (),
      .ztso_snoop_busy_i      (2'b00),
      .tl_a_valid_i           (tl_a_valid_i),
      .tl_a_ready_o           (tl_a_ready_o),
      .tl_a_opcode_i          (tl_a_opcode_i),
      .tl_a_dirty_wb_i        (tl_a_dirty_wb_i),
      .tl_a_deny_dirty_wb_i   (tl_a_deny_dirty_wb_i),
      .tl_a_param_i           (tl_a_param_i),
      .tl_a_size_i            (tl_a_size_i),
      .tl_a_source_i          (tl_a_source_i),
      .tl_a_addr_i            (tl_a_addr_i),
      .tl_a_mask_i            (tl_a_mask_i),
      .tl_a_data_i            (tl_a_data_i),
      .tl_a_dom_i             (tl_a_dom_i),
      .tl_a_pg16k_i           (tl_a_pg16k_i),
      .tl_a_cas_i             (tl_a_cas_i),
      .tl_a_cas_cmp_i         (tl_a_cas_cmp_i),
      .tl_b_valid_o           (tl_b_valid_o),
      .tl_b_ready_i           (tl_b_ready_i),
      .tl_b_opcode_o          (),
      .tl_b_param_o           (),
      .tl_b_size_o            (),
      .tl_b_source_o          (),
      .tl_b_addr_o            (),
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
      .tl_d_opcode_o          (),
      .tl_d_param_o           (),
      .tl_d_size_o            (),
      .tl_d_source_o          (),
      .tl_d_sink_o            (),
      .tl_d_line_o            (),
      .tl_d_data_o            (),
      .tl_d_link_beats_o      (),
      .tl_d_enc_mode_o        (),
      .tl_d_denied_o          (tl_d_denied_o),
      .tl_d_corrupt_o         (tl_d_corrupt_o),
      .tl_e_valid_i           (tl_e_valid_i),
      .tl_e_ready_o           (tl_e_ready_o),
      .tl_e_sink_i            (tl_e_sink_i),
      .axi_arvalid_o          (axi_arvalid_o),
      .axi_arready_i          (axi_arready_i),
      .axi_araddr_o           (),
      .axi_arlen_o            (),
      .axi_arsize_o           (),
      .axi_arburst_o          (),
      .axi_rvalid_i           (axi_rvalid_i),
      .axi_rready_o           (axi_rready_o),
      .axi_rdata_i            (axi_rdata_i),
      .axi_rresp_i            (axi_rresp_i),
      .axi_rlast_i            (axi_rlast_i),
      .axi_awvalid_o          (axi_awvalid_o),
      .axi_awready_i          (axi_awready_i),
      .axi_awaddr_o           (),
      .axi_awlen_o            (),
      .axi_awsize_o           (),
      .axi_awburst_o          (),
      .axi_wvalid_o           (axi_wvalid_o),
      .axi_wready_i           (axi_wready_i),
      .axi_wdata_o            (),
      .axi_wstrb_o            (),
      .axi_wlast_o            (axi_wlast_o),
      .axi_bvalid_i           (axi_bvalid_i),
      .axi_bready_o           (axi_bready_o),
      .axi_bresp_i            (axi_bresp_i),
      .bank_fastlane_hit_o    (),
      .bank_ras_healed_o      (),
      .bank_ras_refetch_o     (),
      .bank_ras_uncorr_o      (bank_ras_uncorr_o),
      .bank_sentinel_swmr_ok_o(),
      .bank_sentinel_dom_ok_o (),
      .bank_sentinel_mshr_act_o(),
      .bank_tag_parity_err_o  (),
      .bank_prct_parity_err_o (),
      .bank_par_inj_err_i     (4'd0),
      .total_hits_o           (),
      .total_misses_o         (),
      .total_probes_o         (),
      .total_zero_hits_o      (),
      .total_comp_16b_o       (),
      .total_comp_32b_o       (),
      .total_fastlane_hits_o  (),
      .f_bank_poison_valid_o  (f_bank_poison_valid_o),
      .f_bank_poison_all_o    (f_bank_poison_all_o),
      .f_bank_poison_addr_o   (f_bank_poison_addr_o),
      .f_bank_custody_fail_o  (f_bank_custody_fail_o),
      .f_bank_failed_line_o   (f_bank_failed_line_o)
  );

  // Live quarantine state from both real banks.
  wire              b0_pv  = f_bank_poison_valid_o[0];
  wire              b0_pa  = f_bank_poison_all_o[0];
  wire [LINE_W-1:0] b0_ad  = f_bank_poison_addr_o[0 +: LINE_W];
  wire              b0_cf  = f_bank_custody_fail_o[0];
  wire [LINE_W-1:0] b0_fl  = f_bank_failed_line_o[0 +: LINE_W];

  wire              b1_pv  = f_bank_poison_valid_o[1];
  wire              b1_pa  = f_bank_poison_all_o[1];
  wire [LINE_W-1:0] b1_ad  = f_bank_poison_addr_o[LINE_W +: LINE_W];
  wire              b1_cf  = f_bank_custody_fail_o[1];
  wire [LINE_W-1:0] b1_fl  = f_bank_failed_line_o[LINE_W +: LINE_W];

  wire [LINE_W-1:0] nc_line  = bypass_line_i[0 +: LINE_W];
  wire [LINE_W-1:0] sba_line = bypass_line_i[LINE_W +: LINE_W];
  // Bijective XOR hash on {line, 6'd0}: bit6=line[0], bit12=line[6], bit18=line[12]
  wire nc_bank  = nc_line[0]  ^ nc_line[6]  ^ nc_line[12];
  wire sba_bank = sba_line[0] ^ sba_line[6] ^ sba_line[12];

  wire exp_nc_poison  = nc_bank  ? (b1_pa || (b1_pv && (b1_ad == nc_line)))
                                 : (b0_pa || (b0_pv && (b0_ad == nc_line)));
  wire exp_sba_poison = sba_bank ? (b1_pa || (b1_pv && (b1_ad == sba_line)))
                                 : (b0_pa || (b0_pv && (b0_ad == sba_line)));

  logic f_past_valid;
  initial begin
    f_past_valid = 1'b0;
    assume(rst_i == 1'b1);
  end

  always @(posedge clk_i) begin
    f_past_valid <= 1'b1;

    if (!rst_i) begin
      // 1. Exact Bank -> Directory -> NC/SBA routing equivalence.
      nc_route_exact:  assert(bypass_poison_o[0] == exp_nc_poison);
      sba_route_exact: assert(bypass_poison_o[1] == exp_sba_poison);

      // 2. Zero collateral kills on a healthy peer bank even when the other bank is poisoned-all.
      if (!b1_pv && !b1_pa) begin
        if (nc_bank  == 1'b1) peer_nc_healthy:  assert(!bypass_poison_o[0]);
        if (sba_bank == 1'b1) peer_sba_healthy: assert(!bypass_poison_o[1]);
      end
      if (!b0_pv && !b0_pa) begin
        if (nc_bank  == 1'b0) bank0_nc_healthy:  assert(!bypass_poison_o[0]);
        if (sba_bank == 1'b0) bank0_sba_healthy: assert(!bypass_poison_o[1]);
      end

      // 3. Monotonic stickiness and 2-line escalation to wb_poison_all_q.
      if (f_past_valid && !$past(rst_i)) begin
        if ($past(b0_pv)) begin
          b0_sticky_v: assert(b0_pv && (b0_ad == $past(b0_ad)));
        end
        if ($past(b0_pa)) begin
          b0_sticky_all: assert(b0_pa);
        end
        if ($past(b0_cf && b0_pv && (b0_fl != b0_ad))) begin
          b0_escalates_all: assert(b0_pa);
        end
        if ($past(b1_pv)) begin
          b1_sticky_v: assert(b1_pv && (b1_ad == $past(b1_ad)));
        end
        if ($past(b1_pa)) begin
          b1_sticky_all: assert(b1_pa);
        end
        if ($past(b1_cf && b1_pv && (b1_fl != b1_ad))) begin
          b1_escalates_all: assert(b1_pa);
        end
      end
    end

`ifdef FORMAL_COVER
    if (!rst_i) begin
      // Reachability: 2-line same-bank failure escalates Bank 0 to wb_poison_all_q
      // while Bank 1 stays completely healthy, AND concurrent NC (Bank 0) + SBA (Bank 1)
      // return independent verdicts (2'b01) and vice versa (2'b10)!
      cover(b0_pv && !b0_pa && !b1_pv && !b1_pa && (bypass_poison_o == 2'b01));
      cover(b0_pa && !b1_pv && !b1_pa && (nc_bank == 1'b0) && (sba_bank == 1'b1) && (bypass_poison_o == 2'b01));
      cover(b0_pa && !b1_pv && !b1_pa && (nc_bank == 1'b1) && (sba_bank == 1'b0) && (bypass_poison_o == 2'b10));
      cover(b0_pa && !b1_pv && !b1_pa && (|tl_d_valid_o) && (|tl_d_denied_o));
    end
`endif
  end
endmodule : w26_cluster_quarantine

`default_nettype wire
