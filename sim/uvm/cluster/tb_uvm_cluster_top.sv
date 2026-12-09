// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/uvm/cluster/tb_uvm_cluster_top.sv
//
// Top-Level IEEE 1800.2-Aligned Cluster/Bus/RAS UVM Verification Harness
// running natively on Verilator 5.052.
//
// Instantiates 14 live MosaicRV RTL DUTs:
//   - mosaic_l2_coh_dir (4M/2B) + mosaic_l2_coh_dir (6M/4B 3-Pod non-pow2)
//   - mosaic_l2_bank    (2M with live MBIST 256-bit MBU injection)
//   - w4_chimera_mpu_axi4_bridge (64-bit AMBA AXI4 8-beat burst)
//   - w4_chimera_mpu_tilelink_bridge (TileLink 1.8.1 TL-C 8-beat burst)
//   - mosaic_aclint + mosaic_plic + mosaic_aplic + mosaic_imsic (6-hart AIA)
//   - mosaic_jtag_dtm + mosaic_debug_dm (IEEE 1149.1 TAP + async CDC + 6-hart DM)
//   - mosaic_trimode_dcls_ctrl + mosaic_cluster_xver_ras (6-core) + mosaic_coh_sentinel (4-bank)
//
// Plusargs:
//   +BASE_SEED=<N>    (default 1)
//   +NUM_SEEDS=<K>    (default 108)
//   +SUITE=<0|1|2|3>  (0=ALL, 1=COH, 2=BUS_IRQ_DBG, 3=DCLS_TMR)
//   +NEG_CTRL=<0|1>   (1 = run 6-probe non-vacuous negative-control proof)
//   +COV_OUT=<path>   (default "cluster_uvm_coverage.json")
// ============================================================================

`default_nettype none

module tb_uvm_cluster_top (
    input  logic clk_i,
    output logic sim_done_o,
    output logic sim_pass_o
);
  import mosaic_cluster_uvm_pkg::*;
  import seq_multicore_coherence_litmus_pkg::*;
  import seq_bus_irq_debug_rand_pkg::*;
  import seq_dcls_tmr_fault_inject_pkg::*;

  // ==========================================================================
  // 1. Live DUT Interfaces (carrying live SVA protocol & safety monitors)
  // ==========================================================================
  coh_cluster_if coh_if  (clk_i);
  bus_irq_dbg_if bus_if  (clk_i);
  dcls_tmr_if    dcls_if (clk_i);

  // ==========================================================================
  // 2. Suite 1 Live RTL DUTs: 4M/2B L2 Dir, 6M/4B 3-Pod L2 Dir & MoXOR-RAS Bank
  // ==========================================================================
  mosaic_l2_coh_dir #(
      .NUM_MASTERS    (4),
      .NUM_BANKS      (2),
      .NUM_SETS       (16),
      .TAG_WAYS       (4),
      .DATA_WAYS      (2),
      .PRCT_ENTRIES   (8),
      .SLO_ENTRIES    (8),
      .NUM_DOMAINS    (4),
      .PA_W           (48),
      .SRC_W          (4),
      .SINK_W         (4),
      .AXI_DATA_W     (64),
      .ECC_EN         (1'b1),
      .ICG_EN         (1'b0),
      .STRICT_DOM_ISO (1'b1),
      .CONST_LAT_EN   (1'b1)
  ) u_l2_4m2b (
      .clk_i                   (clk_i),
      .rst_i                   (coh_if.rst_i),
      .test_en_i               (1'b0),
      .ras_mode_i              (coh_if.l4_ras_mode_i),
      .strict_dom_iso_i        (coh_if.l4_strict_dom_iso_i),
      .const_lat_en_i          (coh_if.l4_const_lat_en_i),
      .opt_local_tpl_en_i      (coh_if.l4_opt_local_tpl_en_i),
      .pod_fused_en_i          (coh_if.l4_pod_fused_en_i),
      .pod_home_master_i       (coh_if.l4_pod_home_master_i),
      .pod_mode_rebind_i       (coh_if.l4_pod_mode_rebind_i),
      .pod_rebind_owner_i      (coh_if.l4_pod_rebind_owner_i),
      .tpl64_wr_valid_i        (coh_if.l4_tpl64_wr_valid_i),
      .tpl64_wr_dom_i          (coh_if.l4_tpl64_wr_dom_i),
      .tpl64_wr_idx_i          (coh_if.l4_tpl64_wr_idx_i),
      .tpl64_wr_data_i         (coh_if.l4_tpl64_wr_data_i),
      .tpl512_wr_valid_i       (coh_if.l4_tpl512_wr_valid_i),
      .tpl512_wr_dom_i         (coh_if.l4_tpl512_wr_dom_i),
      .tpl512_wr_idx_i         (coh_if.l4_tpl512_wr_idx_i),
      .tpl512_wr_data_i        (coh_if.l4_tpl512_wr_data_i),
      .dom_flush_valid_i       (coh_if.l4_dom_flush_valid_i),
      .dom_flush_id_i          (coh_if.l4_dom_flush_id_i),
      .tpl_wr_reject_o         (coh_if.l4_tpl_wr_reject_o),
      .barrier_req_valid_i     (coh_if.l4_barrier_req_valid_i),
      .barrier_req_kind_i      (coh_if.l4_barrier_req_kind_i),
      .barrier_req_ppn_i       (coh_if.l4_barrier_req_ppn_i),
      .barrier_req_pg16k_i     (coh_if.l4_barrier_req_pg16k_i),
      .barrier_req_exec_i      (coh_if.l4_barrier_req_exec_i),
      .page_inv_bcast_valid_o  (coh_if.l4_page_inv_bcast_valid_o),
      .page_inv_ppn_o          (coh_if.l4_page_inv_ppn_o),
      .page_inv_pg16k_o        (coh_if.l4_page_inv_pg16k_o),
      .page_inv_epoch_o        (coh_if.l4_page_inv_epoch_o),
      .coh_inv_uoc_valid_o     (coh_if.l4_coh_inv_uoc_valid_o),
      .coh_inv_uoc_pa_o        (coh_if.l4_coh_inv_uoc_pa_o),
      .preview_hint_valid_o    (coh_if.l4_preview_hint_valid_o),
      .preview_hint_pa_o       (coh_if.l4_preview_hint_pa_o),
      .preview_hint_dom_o      (coh_if.l4_preview_hint_dom_o),
      .ztso_snoop_valid_o      (coh_if.l4_ztso_snoop_valid_o),
      .ztso_snoop_pa_o         (coh_if.l4_ztso_snoop_pa_o),
      .ztso_snoop_busy_i       (coh_if.l4_ztso_snoop_busy_i),
      .tl_a_valid_i            (coh_if.l4_tl_a_valid_i),
      .tl_a_dirty_wb_i         ('0),
      .tl_a_deny_dirty_wb_i    ('0),
      .tl_a_ready_o            (coh_if.l4_tl_a_ready_o),
      .tl_a_opcode_i           (coh_if.l4_tl_a_opcode_i),
      .tl_a_param_i            (coh_if.l4_tl_a_param_i),
      .tl_a_size_i             (coh_if.l4_tl_a_size_i),
      .tl_a_source_i           (coh_if.l4_tl_a_source_i),
      .tl_a_addr_i             (coh_if.l4_tl_a_addr_i),
      .tl_a_mask_i             (coh_if.l4_tl_a_mask_i),
      .tl_a_data_i             (coh_if.l4_tl_a_data_i),
      .tl_a_dom_i              (coh_if.l4_tl_a_dom_i),
      .tl_a_pg16k_i            (coh_if.l4_tl_a_pg16k_i),
      .tl_a_cas_i              (coh_if.l4_tl_a_cas_i),
      .tl_a_cas_cmp_i          (coh_if.l4_tl_a_cas_cmp_i),
      .tl_b_valid_o            (coh_if.l4_tl_b_valid_o),
      .tl_b_ready_i            (coh_if.l4_tl_b_ready_i),
      .tl_b_opcode_o           (coh_if.l4_tl_b_opcode_o),
      .tl_b_param_o            (coh_if.l4_tl_b_param_o),
      .tl_b_size_o             (coh_if.l4_tl_b_size_o),
      .tl_b_source_o           (coh_if.l4_tl_b_source_o),
      .tl_b_addr_o             (coh_if.l4_tl_b_addr_o),
      .tl_c_valid_i            (coh_if.l4_tl_c_valid_i),
      .tl_c_ready_o            (coh_if.l4_tl_c_ready_o),
      .tl_c_opcode_i           (coh_if.l4_tl_c_opcode_i),
      .tl_c_param_i            (coh_if.l4_tl_c_param_i),
      .tl_c_size_i             (coh_if.l4_tl_c_size_i),
      .tl_c_source_i           (coh_if.l4_tl_c_source_i),
      .tl_c_addr_i             (coh_if.l4_tl_c_addr_i),
      .tl_c_line_i             (coh_if.l4_tl_c_line_i),
      .tl_c_dom_i              (coh_if.l4_tl_c_dom_i),
      .tl_d_valid_o            (coh_if.l4_tl_d_valid_o),
      .tl_d_ready_i            (coh_if.l4_tl_d_ready_i),
      .tl_d_opcode_o           (coh_if.l4_tl_d_opcode_o),
      .tl_d_param_o            (coh_if.l4_tl_d_param_o),
      .tl_d_size_o             (coh_if.l4_tl_d_size_o),
      .tl_d_source_o           (coh_if.l4_tl_d_source_o),
      .tl_d_sink_o             (coh_if.l4_tl_d_sink_o),
      .tl_d_line_o             (coh_if.l4_tl_d_line_o),
      .tl_d_data_o             (coh_if.l4_tl_d_data_o),
      .tl_d_link_beats_o       (coh_if.l4_tl_d_link_beats_o),
      .tl_d_enc_mode_o         (coh_if.l4_tl_d_enc_mode_o),
      .tl_d_denied_o           (coh_if.l4_tl_d_denied_o),
      .tl_d_corrupt_o          (coh_if.l4_tl_d_corrupt_o),
      .tl_e_valid_i            (coh_if.l4_tl_e_valid_i),
      .tl_e_ready_o            (coh_if.l4_tl_e_ready_o),
      .tl_e_sink_i             (coh_if.l4_tl_e_sink_i),
      .axi_arvalid_o           (coh_if.l4_axi_arvalid_o),
      .axi_arready_i           (coh_if.l4_axi_arready_i),
      .axi_araddr_o            (coh_if.l4_axi_araddr_o),
      .axi_arlen_o             (coh_if.l4_axi_arlen_o),
      .axi_arsize_o            (coh_if.l4_axi_arsize_o),
      .axi_arburst_o           (coh_if.l4_axi_arburst_o),
      .axi_rvalid_i            (coh_if.l4_axi_rvalid_i),
      .axi_rready_o            (coh_if.l4_axi_rready_o),
      .axi_rdata_i             (coh_if.l4_axi_rdata_i),
      .axi_rresp_i             (coh_if.l4_axi_rresp_i),
      .axi_rlast_i             (coh_if.l4_axi_rlast_i),
      .axi_awvalid_o           (coh_if.l4_axi_awvalid_o),
      .axi_awready_i           (coh_if.l4_axi_awready_i),
      .axi_awaddr_o            (coh_if.l4_axi_awaddr_o),
      .axi_awlen_o             (coh_if.l4_axi_awlen_o),
      .axi_awsize_o            (coh_if.l4_axi_awsize_o),
      .axi_awburst_o           (coh_if.l4_axi_awburst_o),
      .axi_wvalid_o            (coh_if.l4_axi_wvalid_o),
      .axi_wready_i            (coh_if.l4_axi_wready_i),
      .axi_wdata_o             (coh_if.l4_axi_wdata_o),
      .axi_wstrb_o             (coh_if.l4_axi_wstrb_o),
      .axi_wlast_o             (coh_if.l4_axi_wlast_o),
      .axi_bvalid_i            (coh_if.l4_axi_bvalid_i),
      .axi_bready_o            (coh_if.l4_axi_bready_o),
      .axi_bresp_i             (coh_if.l4_axi_bresp_i),
      .bank_fastlane_hit_o     (coh_if.l4_bank_fastlane_hit_o),
      .bank_ras_healed_o       (coh_if.l4_bank_ras_healed_o),
      .bank_ras_refetch_o      (coh_if.l4_bank_ras_refetch_o),
      .bank_ras_uncorr_o       (coh_if.l4_bank_ras_uncorr_o),
      .bank_sentinel_swmr_ok_o (coh_if.l4_bank_sentinel_swmr_ok_o),
      .bank_sentinel_dom_ok_o  (coh_if.l4_bank_sentinel_dom_ok_o),
      .bank_sentinel_mshr_act_o(coh_if.l4_bank_sentinel_mshr_act_o),
      .total_hits_o            (coh_if.l4_total_hits_o),
      .total_misses_o          (coh_if.l4_total_misses_o),
      .total_probes_o          (coh_if.l4_total_probes_o),
      .total_zero_hits_o       (coh_if.l4_total_zero_hits_o),
      .total_comp_16b_o        (coh_if.l4_total_comp_16b_o),
      .total_comp_32b_o        (coh_if.l4_total_comp_32b_o),
      .total_fastlane_hits_o   (coh_if.l4_total_fastlane_hits_o)
  );

  mosaic_l2_coh_dir #(
      .NUM_MASTERS    (6),
      .NUM_BANKS      (4),
      .NUM_SETS       (16),
      .TAG_WAYS       (4),
      .DATA_WAYS      (2),
      .PRCT_ENTRIES   (8),
      .SLO_ENTRIES    (8),
      .NUM_DOMAINS    (4),
      .PA_W           (48),
      .SRC_W          (4),
      .SINK_W         (4),
      .AXI_DATA_W     (64),
      .ECC_EN         (1'b1),
      .ICG_EN         (1'b0),
      .STRICT_DOM_ISO (1'b1),
      .CONST_LAT_EN   (1'b1)
  ) u_l2_6m4b (
      .clk_i                   (clk_i),
      .rst_i                   (coh_if.rst_i),
      .test_en_i               (1'b0),
      .ras_mode_i              (coh_if.l6_ras_mode_i),
      .strict_dom_iso_i        (coh_if.l6_strict_dom_iso_i),
      .const_lat_en_i          (coh_if.l6_const_lat_en_i),
      .opt_local_tpl_en_i      (coh_if.l6_opt_local_tpl_en_i),
      .pod_fused_en_i          (coh_if.l6_pod_fused_en_i),
      .pod_home_master_i       (coh_if.l6_pod_home_master_i),
      .pod_mode_rebind_i       (coh_if.l6_pod_mode_rebind_i),
      .pod_rebind_owner_i      (coh_if.l6_pod_rebind_owner_i),
      .tpl64_wr_valid_i        (coh_if.l6_tpl64_wr_valid_i),
      .tpl64_wr_dom_i          (coh_if.l6_tpl64_wr_dom_i),
      .tpl64_wr_idx_i          (coh_if.l6_tpl64_wr_idx_i),
      .tpl64_wr_data_i         (coh_if.l6_tpl64_wr_data_i),
      .tpl512_wr_valid_i       (coh_if.l6_tpl512_wr_valid_i),
      .tpl512_wr_dom_i         (coh_if.l6_tpl512_wr_dom_i),
      .tpl512_wr_idx_i         (coh_if.l6_tpl512_wr_idx_i),
      .tpl512_wr_data_i        (coh_if.l6_tpl512_wr_data_i),
      .dom_flush_valid_i       (coh_if.l6_dom_flush_valid_i),
      .dom_flush_id_i          (coh_if.l6_dom_flush_id_i),
      .tpl_wr_reject_o         (coh_if.l6_tpl_wr_reject_o),
      .barrier_req_valid_i     (coh_if.l6_barrier_req_valid_i),
      .barrier_req_kind_i      (coh_if.l6_barrier_req_kind_i),
      .barrier_req_ppn_i       (coh_if.l6_barrier_req_ppn_i),
      .barrier_req_pg16k_i     (coh_if.l6_barrier_req_pg16k_i),
      .barrier_req_exec_i      (coh_if.l6_barrier_req_exec_i),
      .page_inv_bcast_valid_o  (coh_if.l6_page_inv_bcast_valid_o),
      .page_inv_ppn_o          (coh_if.l6_page_inv_ppn_o),
      .page_inv_pg16k_o        (coh_if.l6_page_inv_pg16k_o),
      .page_inv_epoch_o        (coh_if.l6_page_inv_epoch_o),
      .coh_inv_uoc_valid_o     (coh_if.l6_coh_inv_uoc_valid_o),
      .coh_inv_uoc_pa_o        (coh_if.l6_coh_inv_uoc_pa_o),
      .preview_hint_valid_o    (coh_if.l6_preview_hint_valid_o),
      .preview_hint_pa_o       (coh_if.l6_preview_hint_pa_o),
      .preview_hint_dom_o      (coh_if.l6_preview_hint_dom_o),
      .ztso_snoop_valid_o      (coh_if.l6_ztso_snoop_valid_o),
      .ztso_snoop_pa_o         (coh_if.l6_ztso_snoop_pa_o),
      .ztso_snoop_busy_i       (coh_if.l6_ztso_snoop_busy_i),
      .tl_a_valid_i            (coh_if.l6_tl_a_valid_i),
      .tl_a_dirty_wb_i         ('0),
      .tl_a_deny_dirty_wb_i    ('0),
      .tl_a_ready_o            (coh_if.l6_tl_a_ready_o),
      .tl_a_opcode_i           (coh_if.l6_tl_a_opcode_i),
      .tl_a_param_i            (coh_if.l6_tl_a_param_i),
      .tl_a_size_i             (coh_if.l6_tl_a_size_i),
      .tl_a_source_i           (coh_if.l6_tl_a_source_i),
      .tl_a_addr_i             (coh_if.l6_tl_a_addr_i),
      .tl_a_mask_i             (coh_if.l6_tl_a_mask_i),
      .tl_a_data_i             (coh_if.l6_tl_a_data_i),
      .tl_a_dom_i              (coh_if.l6_tl_a_dom_i),
      .tl_a_pg16k_i            (coh_if.l6_tl_a_pg16k_i),
      .tl_a_cas_i              (coh_if.l6_tl_a_cas_i),
      .tl_a_cas_cmp_i          (coh_if.l6_tl_a_cas_cmp_i),
      .tl_b_valid_o            (coh_if.l6_tl_b_valid_o),
      .tl_b_ready_i            (coh_if.l6_tl_b_ready_i),
      .tl_b_opcode_o           (coh_if.l6_tl_b_opcode_o),
      .tl_b_param_o            (coh_if.l6_tl_b_param_o),
      .tl_b_size_o             (coh_if.l6_tl_b_size_o),
      .tl_b_source_o           (coh_if.l6_tl_b_source_o),
      .tl_b_addr_o             (coh_if.l6_tl_b_addr_o),
      .tl_c_valid_i            (coh_if.l6_tl_c_valid_i),
      .tl_c_ready_o            (coh_if.l6_tl_c_ready_o),
      .tl_c_opcode_i           (coh_if.l6_tl_c_opcode_i),
      .tl_c_param_i            (coh_if.l6_tl_c_param_i),
      .tl_c_size_i             (coh_if.l6_tl_c_size_i),
      .tl_c_source_i           (coh_if.l6_tl_c_source_i),
      .tl_c_addr_i             (coh_if.l6_tl_c_addr_i),
      .tl_c_line_i             (coh_if.l6_tl_c_line_i),
      .tl_c_dom_i              (coh_if.l6_tl_c_dom_i),
      .tl_d_valid_o            (coh_if.l6_tl_d_valid_o),
      .tl_d_ready_i            (coh_if.l6_tl_d_ready_i),
      .tl_d_opcode_o           (coh_if.l6_tl_d_opcode_o),
      .tl_d_param_o            (coh_if.l6_tl_d_param_o),
      .tl_d_size_o             (coh_if.l6_tl_d_size_o),
      .tl_d_source_o           (coh_if.l6_tl_d_source_o),
      .tl_d_sink_o             (coh_if.l6_tl_d_sink_o),
      .tl_d_line_o             (coh_if.l6_tl_d_line_o),
      .tl_d_data_o             (coh_if.l6_tl_d_data_o),
      .tl_d_link_beats_o       (coh_if.l6_tl_d_link_beats_o),
      .tl_d_enc_mode_o         (coh_if.l6_tl_d_enc_mode_o),
      .tl_d_denied_o           (coh_if.l6_tl_d_denied_o),
      .tl_d_corrupt_o          (coh_if.l6_tl_d_corrupt_o),
      .tl_e_valid_i            (coh_if.l6_tl_e_valid_i),
      .tl_e_ready_o            (coh_if.l6_tl_e_ready_o),
      .tl_e_sink_i             (coh_if.l6_tl_e_sink_i),
      .axi_arvalid_o           (coh_if.l6_axi_arvalid_o),
      .axi_arready_i           (coh_if.l6_axi_arready_i),
      .axi_araddr_o            (coh_if.l6_axi_araddr_o),
      .axi_arlen_o             (coh_if.l6_axi_arlen_o),
      .axi_arsize_o            (coh_if.l6_axi_arsize_o),
      .axi_arburst_o           (coh_if.l6_axi_arburst_o),
      .axi_rvalid_i            (coh_if.l6_axi_rvalid_i),
      .axi_rready_o            (coh_if.l6_axi_rready_o),
      .axi_rdata_i             (coh_if.l6_axi_rdata_i),
      .axi_rresp_i             (coh_if.l6_axi_rresp_i),
      .axi_rlast_i             (coh_if.l6_axi_rlast_i),
      .axi_awvalid_o           (coh_if.l6_axi_awvalid_o),
      .axi_awready_i           (coh_if.l6_axi_awready_i),
      .axi_awaddr_o            (coh_if.l6_axi_awaddr_o),
      .axi_awlen_o             (coh_if.l6_axi_awlen_o),
      .axi_awsize_o            (coh_if.l6_axi_awsize_o),
      .axi_awburst_o           (coh_if.l6_axi_awburst_o),
      .axi_wvalid_o            (coh_if.l6_axi_wvalid_o),
      .axi_wready_i            (coh_if.l6_axi_wready_i),
      .axi_wdata_o             (coh_if.l6_axi_wdata_o),
      .axi_wstrb_o             (coh_if.l6_axi_wstrb_o),
      .axi_wlast_o             (coh_if.l6_axi_wlast_o),
      .axi_bvalid_i            (coh_if.l6_axi_bvalid_i),
      .axi_bready_o            (coh_if.l6_axi_bready_o),
      .axi_bresp_i             (coh_if.l6_axi_bresp_i),
      .bank_fastlane_hit_o     (coh_if.l6_bank_fastlane_hit_o),
      .bank_ras_healed_o       (coh_if.l6_bank_ras_healed_o),
      .bank_ras_refetch_o      (coh_if.l6_bank_ras_refetch_o),
      .bank_ras_uncorr_o       (coh_if.l6_bank_ras_uncorr_o),
      .bank_sentinel_swmr_ok_o (coh_if.l6_bank_sentinel_swmr_ok_o),
      .bank_sentinel_dom_ok_o  (coh_if.l6_bank_sentinel_dom_ok_o),
      .bank_sentinel_mshr_act_o(coh_if.l6_bank_sentinel_mshr_act_o),
      .total_hits_o            (coh_if.l6_total_hits_o),
      .total_misses_o          (coh_if.l6_total_misses_o),
      .total_probes_o          (coh_if.l6_total_probes_o),
      .total_zero_hits_o       (coh_if.l6_total_zero_hits_o),
      .total_comp_16b_o        (coh_if.l6_total_comp_16b_o),
      .total_comp_32b_o        (coh_if.l6_total_comp_32b_o),
      .total_fastlane_hits_o   (coh_if.l6_total_fastlane_hits_o)
  );

  mosaic_l2_bank #(
      .NUM_MASTERS    (2),
      .NUM_SETS       (16),
      .TAG_WAYS       (4),
      .DATA_WAYS      (2),
      .PRCT_ENTRIES   (8),
      .SLO_ENTRIES    (8),
      .NUM_DOMAINS    (4),
      .PA_W           (48),
      .SRC_W          (4),
      .SINK_W         (4),
      .AXI_DATA_W     (64),
      .BANK_ID        (0),
      .NUM_BANKS      (1),
      .ECC_EN         (1'b1),
      .ICG_EN         (1'b0),
      .STRICT_DOM_ISO (1'b1),
      .CONST_LAT_EN   (1'b1),
      .MOXOR_COMP_EN  (1'b1)
  ) u_l2_ras_bank (
      .clk_i                   (clk_i),
      .rst_i                   (coh_if.rst_i),
      .test_en_i               (1'b0),
      .ras_mode_i              (coh_if.rb_ras_mode_i),
      .strict_dom_iso_i        (coh_if.rb_strict_dom_iso_i),
      .const_lat_en_i          (coh_if.rb_const_lat_en_i),
      .opt_local_tpl_en_i      (coh_if.rb_opt_local_tpl_en_i),
      .pod_fused_en_i          (coh_if.rb_pod_fused_en_i),
      .pod_home_master_i       (coh_if.rb_pod_home_master_i),
      .pod_mode_rebind_i       (coh_if.rb_pod_mode_rebind_i),
      .pod_rebind_owner_i      (coh_if.rb_pod_rebind_owner_i),
      .tpl64_wr_valid_i        (coh_if.rb_tpl64_wr_valid_i),
      .tpl64_wr_dom_i          (coh_if.rb_tpl64_wr_dom_i),
      .tpl64_wr_idx_i          (coh_if.rb_tpl64_wr_idx_i),
      .tpl64_wr_data_i         (coh_if.rb_tpl64_wr_data_i),
      .tpl512_wr_valid_i       (coh_if.rb_tpl512_wr_valid_i),
      .tpl512_wr_dom_i         (coh_if.rb_tpl512_wr_dom_i),
      .tpl512_wr_idx_i         (coh_if.rb_tpl512_wr_idx_i),
      .tpl512_wr_data_i        (coh_if.rb_tpl512_wr_data_i),
      .dom_flush_valid_i       (coh_if.rb_dom_flush_valid_i),
      .dom_flush_id_i          (coh_if.rb_dom_flush_id_i),
      .tpl_wr_reject_o         (coh_if.rb_tpl_wr_reject_o),
      .barrier_req_valid_i     (coh_if.rb_barrier_req_valid_i),
      .barrier_req_kind_i      (coh_if.rb_barrier_req_kind_i),
      .barrier_req_ppn_i       (coh_if.rb_barrier_req_ppn_i),
      .barrier_req_pg16k_i     (coh_if.rb_barrier_req_pg16k_i),
      .barrier_req_exec_i      (coh_if.rb_barrier_req_exec_i),
      .page_inv_bcast_valid_o  (coh_if.rb_page_inv_bcast_valid_o),
      .page_inv_ppn_o          (coh_if.rb_page_inv_ppn_o),
      .page_inv_pg16k_o        (coh_if.rb_page_inv_pg16k_o),
      .page_inv_epoch_o        (coh_if.rb_page_inv_epoch_o),
      .coh_inv_uoc_valid_o     (coh_if.rb_coh_inv_uoc_valid_o),
      .coh_inv_uoc_pa_o        (coh_if.rb_coh_inv_uoc_pa_o),
      .preview_hint_valid_o    (coh_if.rb_preview_hint_valid_o),
      .preview_hint_pa_o       (coh_if.rb_preview_hint_pa_o),
      .preview_hint_dom_o      (coh_if.rb_preview_hint_dom_o),
      .ztso_snoop_valid_o      (coh_if.rb_ztso_snoop_valid_o),
      .ztso_snoop_master_o     (coh_if.rb_ztso_snoop_master_o),
      .ztso_snoop_pa_o         (coh_if.rb_ztso_snoop_pa_o),
      .ztso_snoop_busy_i       (coh_if.rb_ztso_snoop_busy_i),
      .tl_a_valid_i            (coh_if.rb_tl_a_valid_i),
      .tl_a_dirty_wb_i         ('0),
      .tl_a_deny_dirty_wb_i    ('0),
      .tl_a_ready_o            (coh_if.rb_tl_a_ready_o),
      .tl_a_opcode_i           (coh_if.rb_tl_a_opcode_i),
      .tl_a_param_i            (coh_if.rb_tl_a_param_i),
      .tl_a_size_i             (coh_if.rb_tl_a_size_i),
      .tl_a_source_i           (coh_if.rb_tl_a_source_i),
      .tl_a_addr_i             (coh_if.rb_tl_a_addr_i),
      .tl_a_mask_i             (coh_if.rb_tl_a_mask_i),
      .tl_a_data_i             (coh_if.rb_tl_a_data_i),
      .tl_a_dom_i              (coh_if.rb_tl_a_dom_i),
      .tl_a_pg16k_i            (coh_if.rb_tl_a_pg16k_i),
      .tl_a_cas_i              (coh_if.rb_tl_a_cas_i),
      .tl_a_cas_cmp_i          (coh_if.rb_tl_a_cas_cmp_i),
      .tl_b_valid_o            (coh_if.rb_tl_b_valid_o),
      .tl_b_ready_i            (coh_if.rb_tl_b_ready_i),
      .tl_b_master_o           (coh_if.rb_tl_b_master_o),
      .tl_b_opcode_o           (coh_if.rb_tl_b_opcode_o),
      .tl_b_param_o            (coh_if.rb_tl_b_param_o),
      .tl_b_size_o             (coh_if.rb_tl_b_size_o),
      .tl_b_source_o           (coh_if.rb_tl_b_source_o),
      .tl_b_addr_o             (coh_if.rb_tl_b_addr_o),
      .tl_c_valid_i            (coh_if.rb_tl_c_valid_i),
      .tl_c_ready_o            (coh_if.rb_tl_c_ready_o),
      .tl_c_opcode_i           (coh_if.rb_tl_c_opcode_i),
      .tl_c_param_i            (coh_if.rb_tl_c_param_i),
      .tl_c_size_i             (coh_if.rb_tl_c_size_i),
      .tl_c_source_i           (coh_if.rb_tl_c_source_i),
      .tl_c_addr_i             (coh_if.rb_tl_c_addr_i),
      .tl_c_line_i             (coh_if.rb_tl_c_line_i),
      .tl_c_dom_i              (coh_if.rb_tl_c_dom_i),
      .tl_d_valid_o            (coh_if.rb_tl_d_valid_o),
      .tl_d_ready_i            (coh_if.rb_tl_d_ready_i),
      .tl_d_master_o           (coh_if.rb_tl_d_master_o),
      .tl_d_opcode_o           (coh_if.rb_tl_d_opcode_o),
      .tl_d_param_o            (coh_if.rb_tl_d_param_o),
      .tl_d_size_o             (coh_if.rb_tl_d_size_o),
      .tl_d_source_o           (coh_if.rb_tl_d_source_o),
      .tl_d_sink_o             (coh_if.rb_tl_d_sink_o),
      .tl_d_line_o             (coh_if.rb_tl_d_line_o),
      .tl_d_data_o             (coh_if.rb_tl_d_data_o),
      .tl_d_link_beats_o       (coh_if.rb_tl_d_link_beats_o),
      .tl_d_enc_mode_o         (coh_if.rb_tl_d_enc_mode_o),
      .tl_d_denied_o           (coh_if.rb_tl_d_denied_o),
      .tl_d_corrupt_o          (coh_if.rb_tl_d_corrupt_o),
      .tl_e_valid_i            (coh_if.rb_tl_e_valid_i),
      .tl_e_ready_o            (coh_if.rb_tl_e_ready_o),
      .tl_e_sink_i             (coh_if.rb_tl_e_sink_i),
      .axi_arvalid_o           (coh_if.rb_axi_arvalid_o),
      .axi_arready_i           (coh_if.rb_axi_arready_i),
      .axi_araddr_o            (coh_if.rb_axi_araddr_o),
      .axi_arlen_o             (coh_if.rb_axi_arlen_o),
      .axi_arsize_o            (coh_if.rb_axi_arsize_o),
      .axi_arburst_o           (coh_if.rb_axi_arburst_o),
      .axi_rvalid_i            (coh_if.rb_axi_rvalid_i),
      .axi_rready_o            (coh_if.rb_axi_rready_o),
      .axi_rdata_i             (coh_if.rb_axi_rdata_i),
      .axi_rresp_i             (coh_if.rb_axi_rresp_i),
      .axi_rlast_i             (coh_if.rb_axi_rlast_i),
      .axi_awvalid_o           (coh_if.rb_axi_awvalid_o),
      .axi_awready_i           (coh_if.rb_axi_awready_i),
      .axi_awaddr_o            (coh_if.rb_axi_awaddr_o),
      .axi_awlen_o             (coh_if.rb_axi_awlen_o),
      .axi_awsize_o            (coh_if.rb_axi_awsize_o),
      .axi_awburst_o           (coh_if.rb_axi_awburst_o),
      .axi_wvalid_o            (coh_if.rb_axi_wvalid_o),
      .axi_wready_i            (coh_if.rb_axi_wready_i),
      .axi_wdata_o             (coh_if.rb_axi_wdata_o),
      .axi_wstrb_o             (coh_if.rb_axi_wstrb_o),
      .axi_wlast_o             (coh_if.rb_axi_wlast_o),
      .axi_bvalid_i            (coh_if.rb_axi_bvalid_i),
      .axi_bready_o            (coh_if.rb_axi_bready_o),
      .axi_bresp_i             (coh_if.rb_axi_bresp_i),
      .mbist_en_i              (coh_if.rb_mbist_en_i),
      .mbist_ce_i              (coh_if.rb_mbist_ce_i),
      .mbist_we_i              (coh_if.rb_mbist_we_i),
      .mbist_sub_i             (coh_if.rb_mbist_sub_i),
      .mbist_way_i             (coh_if.rb_mbist_way_i),
      .mbist_set_i             (coh_if.rb_mbist_set_i),
      .mbist_wdata_i           (coh_if.rb_mbist_wdata_i),
      .mbist_rdata_o           (coh_if.rb_mbist_rdata_o),
      .pod_fastlane_hit_o      (coh_if.rb_pod_fastlane_hit_o),
      .data_subbank_ce_o       (coh_if.rb_data_subbank_ce_o),
      .ras_mbu_healed_o        (coh_if.rb_ras_mbu_healed_o),
      .ras_refetch_o           (coh_if.rb_ras_refetch_o),
      .ras_uncorr_fault_o      (coh_if.rb_ras_uncorr_fault_o),
      .sentinel_swmr_ok_o      (coh_if.rb_sentinel_swmr_ok_o),
      .sentinel_dom_ok_o       (coh_if.rb_sentinel_dom_ok_o),
      .sentinel_mshr_active_o  (coh_if.rb_sentinel_mshr_active_o),
      .sentinel_line_ver_o     (coh_if.rb_sentinel_line_ver_o),
      .stat_hits_o             (coh_if.rb_stat_hits_o),
      .stat_misses_o           (coh_if.rb_stat_misses_o),
      .stat_probes_o           (coh_if.rb_stat_probes_o),
      .stat_zero_hits_o        (coh_if.rb_stat_zero_hits_o),
      .stat_comp_16b_o         (coh_if.rb_stat_comp_16b_o),
      .stat_comp_32b_o         (coh_if.rb_stat_comp_32b_o),
      .stat_fastlane_hits_o    (coh_if.rb_stat_fastlane_hits_o)
  );

  // ==========================================================================
  // 3. Suite 2 Live RTL DUTs: AXI4 Bridge, TileLink Bridge, IRQ Fabric & Debug
  // ==========================================================================
  w4_chimera_mpu_axi4_bridge #(
      .ADDR_W       (64),
      .DATA_W       (64),
      .ID_W         (4),
      .REQ_ID_W     (2),
      .EPOCH_W      (7),
      .BURST_64B_EN (1'b1)
  ) u_axi4_bridge (
      .clk_i            (clk_i),
      .rst_i            (bus_if.rst_i),
      .imem_req_valid_i (bus_if.axi_imem_req_valid_i),
      .imem_req_ready_o (bus_if.axi_imem_req_ready_o),
      .imem_req_addr_i  (bus_if.axi_imem_req_addr_i),
      .imem_req_size_i  (bus_if.axi_imem_req_size_i),
      .imem_req_id_i    (bus_if.axi_imem_req_id_i),
      .imem_req_epoch_i (bus_if.axi_imem_req_epoch_i),
      .imem_rsp_valid_o (bus_if.axi_imem_rsp_valid_o),
      .imem_rsp_ready_i (bus_if.axi_imem_rsp_ready_i),
      .imem_rsp_rdata_o (bus_if.axi_imem_rsp_rdata_o),
      .imem_rsp_fault_o (bus_if.axi_imem_rsp_fault_o),
      .imem_rsp_id_o    (bus_if.axi_imem_rsp_id_o),
      .imem_rsp_epoch_o (bus_if.axi_imem_rsp_epoch_o),
      .imem_rsp_len_o   (bus_if.axi_imem_rsp_len_o),
      .dmem_req_valid_i (bus_if.axi_dmem_req_valid_i),
      .dmem_req_ready_o (bus_if.axi_dmem_req_ready_o),
      .dmem_req_we_i    (bus_if.axi_dmem_req_we_i),
      .dmem_req_addr_i  (bus_if.axi_dmem_req_addr_i),
      .dmem_req_size_i  (bus_if.axi_dmem_req_size_i),
      .dmem_req_wstrb_i (bus_if.axi_dmem_req_wstrb_i),
      .dmem_req_wdata_i (bus_if.axi_dmem_req_wdata_i),
      .dmem_req_amo_i   (bus_if.axi_dmem_req_amo_i),
      .dmem_req_amo_op_i(bus_if.axi_dmem_req_amo_op_i),
      .dmem_req_aq_i    (bus_if.axi_dmem_req_aq_i),
      .dmem_req_rl_i    (bus_if.axi_dmem_req_rl_i),
      .dmem_rsp_valid_o (bus_if.axi_dmem_rsp_valid_o),
      .dmem_rsp_ready_i (bus_if.axi_dmem_rsp_ready_i),
      .dmem_rsp_rdata_o (bus_if.axi_dmem_rsp_rdata_o),
      .dmem_rsp_fault_o (bus_if.axi_dmem_rsp_fault_o),
      .m_axi_awid_o     (bus_if.m_axi_awid_o),
      .m_axi_awaddr_o   (bus_if.m_axi_awaddr_o),
      .m_axi_awlen_o    (bus_if.m_axi_awlen_o),
      .m_axi_awsize_o   (bus_if.m_axi_awsize_o),
      .m_axi_awburst_o  (bus_if.m_axi_awburst_o),
      .m_axi_awlock_o   (bus_if.m_axi_awlock_o),
      .m_axi_awcache_o  (bus_if.m_axi_awcache_o),
      .m_axi_awprot_o   (bus_if.m_axi_awprot_o),
      .m_axi_awqos_o    (bus_if.m_axi_awqos_o),
      .m_axi_awvalid_o  (bus_if.m_axi_awvalid_o),
      .m_axi_awready_i  (bus_if.m_axi_awready_i),
      .m_axi_wdata_o    (bus_if.m_axi_wdata_o),
      .m_axi_wstrb_o    (bus_if.m_axi_wstrb_o),
      .m_axi_wlast_o    (bus_if.m_axi_wlast_o),
      .m_axi_wvalid_o   (bus_if.m_axi_wvalid_o),
      .m_axi_wready_i   (bus_if.m_axi_wready_i),
      .m_axi_bid_i      (bus_if.m_axi_bid_i),
      .m_axi_bresp_i    (bus_if.m_axi_bresp_i),
      .m_axi_bvalid_i   (bus_if.m_axi_bvalid_i),
      .m_axi_bready_o   (bus_if.m_axi_bready_o),
      .m_axi_arid_o     (bus_if.m_axi_arid_o),
      .m_axi_araddr_o   (bus_if.m_axi_araddr_o),
      .m_axi_arlen_o    (bus_if.m_axi_arlen_o),
      .m_axi_arsize_o   (bus_if.m_axi_arsize_o),
      .m_axi_arburst_o  (bus_if.m_axi_arburst_o),
      .m_axi_arlock_o   (bus_if.m_axi_arlock_o),
      .m_axi_arcache_o  (bus_if.m_axi_arcache_o),
      .m_axi_arprot_o   (bus_if.m_axi_arprot_o),
      .m_axi_arqos_o    (bus_if.m_axi_arqos_o),
      .m_axi_arvalid_o  (bus_if.m_axi_arvalid_o),
      .m_axi_arready_i  (bus_if.m_axi_arready_i),
      .m_axi_rid_i      (bus_if.m_axi_rid_i),
      .m_axi_rdata_i    (bus_if.m_axi_rdata_i),
      .m_axi_rresp_i    (bus_if.m_axi_rresp_i),
      .m_axi_rlast_i    (bus_if.m_axi_rlast_i),
      .m_axi_rvalid_i   (bus_if.m_axi_rvalid_i),
      .m_axi_rready_o   (bus_if.m_axi_rready_o)
  );

  w4_chimera_mpu_tilelink_bridge #(
      .ADDR_W           (64),
      .DATA_W           (64),
      .SRC_W            (4),
      .SINK_W           (4),
      .SIZE_W           (3),
      .REQ_ID_W         (2),
      .EPOCH_W          (7),
      .TL_C_COHERENT    (1'b1),
      .TL_UH_NATIVE_AMO (1'b1),
      .TL_C_ACQUIRE_EN  (1'b1),
      .TL_C_BURST64_EN  (1'b1)
  ) u_tlc_bridge (
      .clk_i             (clk_i),
      .rst_i             (bus_if.rst_i),
      .imem_req_valid_i  (bus_if.tl_imem_req_valid_i),
      .imem_req_ready_o  (bus_if.tl_imem_req_ready_o),
      .imem_req_addr_i   (bus_if.tl_imem_req_addr_i),
      .imem_req_size_i   (bus_if.tl_imem_req_size_i),
      .imem_req_id_i     (bus_if.tl_imem_req_id_i),
      .imem_req_epoch_i  (bus_if.tl_imem_req_epoch_i),
      .imem_rsp_valid_o  (bus_if.tl_imem_rsp_valid_o),
      .imem_rsp_ready_i  (bus_if.tl_imem_rsp_ready_i),
      .imem_rsp_rdata_o  (bus_if.tl_imem_rsp_rdata_o),
      .imem_rsp_fault_o  (bus_if.tl_imem_rsp_fault_o),
      .imem_rsp_id_o     (bus_if.tl_imem_rsp_id_o),
      .imem_rsp_epoch_o  (bus_if.tl_imem_rsp_epoch_o),
      .imem_rsp_len_o    (bus_if.tl_imem_rsp_len_o),
      .dmem_req_valid_i  (bus_if.tl_dmem_req_valid_i),
      .dmem_req_ready_o  (bus_if.tl_dmem_req_ready_o),
      .dmem_req_we_i     (bus_if.tl_dmem_req_we_i),
      .dmem_req_dirty_wb_i (1'b0),
      .dmem_req_deny_dirty_wb_i (1'b0),
      .dmem_req_addr_i   (bus_if.tl_dmem_req_addr_i),
      .dmem_req_size_i   (bus_if.tl_dmem_req_size_i),
      .dmem_req_wstrb_i  (bus_if.tl_dmem_req_wstrb_i),
      .dmem_req_wdata_i  (bus_if.tl_dmem_req_wdata_i),
      .dmem_req_amo_i    (bus_if.tl_dmem_req_amo_i),
      .dmem_req_amo_op_i (bus_if.tl_dmem_req_amo_op_i),
      .dmem_req_aq_i     (bus_if.tl_dmem_req_aq_i),
      .dmem_req_rl_i     (bus_if.tl_dmem_req_rl_i),
      .dmem_rsp_valid_o  (bus_if.tl_dmem_rsp_valid_o),
      .dmem_rsp_ready_i  (bus_if.tl_dmem_rsp_ready_i),
      .dmem_rsp_rdata_o  (bus_if.tl_dmem_rsp_rdata_o),
      .dmem_rsp_fault_o  (bus_if.tl_dmem_rsp_fault_o),
      .snoop_inv_valid_o (bus_if.tl_snoop_inv_valid_o),
      .snoop_inv_all_o   (bus_if.tl_snoop_inv_all_o),
      .snoop_inv_pa_o    (bus_if.tl_snoop_inv_pa_o),
      .ztso_snoop_busy_i (bus_if.tl_ztso_snoop_busy_i),
      .tl_a_valid_o      (bus_if.tl_a_valid_o),
      .tl_a_ready_i      (bus_if.tl_a_ready_i),
      .tl_a_opcode_o     (bus_if.tl_a_opcode_o),
      .tl_a_param_o      (bus_if.tl_a_param_o),
      .tl_a_size_o       (bus_if.tl_a_size_o),
      .tl_a_source_o     (bus_if.tl_a_source_o),
      .tl_a_address_o    (bus_if.tl_a_address_o),
      .tl_a_mask_o       (bus_if.tl_a_mask_o),
      .tl_a_data_o       (bus_if.tl_a_data_o),
      .tl_a_corrupt_o    (bus_if.tl_a_corrupt_o),
      .tl_a_dirty_wb_o   (),
      .tl_a_deny_dirty_wb_o (),
      .tl_b_valid_i      (bus_if.tl_b_valid_i),
      .tl_b_ready_o      (bus_if.tl_b_ready_o),
      .tl_b_opcode_i     (bus_if.tl_b_opcode_i),
      .tl_b_param_i      (bus_if.tl_b_param_i),
      .tl_b_size_i       (bus_if.tl_b_size_i),
      .tl_b_source_i     (bus_if.tl_b_source_i),
      .tl_b_address_i    (bus_if.tl_b_address_i),
      .tl_b_mask_i       (bus_if.tl_b_mask_i),
      .tl_b_corrupt_i    (bus_if.tl_b_corrupt_i),
      .tl_c_valid_o      (bus_if.tl_c_valid_o),
      .tl_c_ready_i      (bus_if.tl_c_ready_i),
      .tl_c_opcode_o     (bus_if.tl_c_opcode_o),
      .tl_c_param_o      (bus_if.tl_c_param_o),
      .tl_c_size_o       (bus_if.tl_c_size_o),
      .tl_c_source_o     (bus_if.tl_c_source_o),
      .tl_c_address_o    (bus_if.tl_c_address_o),
      .tl_c_data_o       (bus_if.tl_c_data_o),
      .tl_c_corrupt_o    (bus_if.tl_c_corrupt_o),
      .tl_d_valid_i      (bus_if.tl_d_valid_i),
      .tl_d_ready_o      (bus_if.tl_d_ready_o),
      .tl_d_opcode_i     (bus_if.tl_d_opcode_i),
      .tl_d_param_i      (bus_if.tl_d_param_i),
      .tl_d_size_i       (bus_if.tl_d_size_i),
      .tl_d_source_i     (bus_if.tl_d_source_i),
      .tl_d_sink_i       (bus_if.tl_d_sink_i),
      .tl_d_denied_i     (bus_if.tl_d_denied_i),
      .tl_d_data_i       (bus_if.tl_d_data_i),
      .tl_d_corrupt_i    (bus_if.tl_d_corrupt_i),
      .tl_e_valid_o      (bus_if.tl_e_valid_o),
      .tl_e_ready_i      (bus_if.tl_e_ready_i),
      .tl_e_sink_o       (bus_if.tl_e_sink_o),
      .probe_dirty_i     (bus_if.tl_probe_dirty_i),
      .probe_wb_line_i   (bus_if.tl_probe_wb_line_i),
      .rel_req_valid_i   (bus_if.tl_rel_req_valid_i),
      .rel_req_dirty_i   (bus_if.tl_rel_req_dirty_i),
      .rel_req_param_i   (bus_if.tl_rel_req_param_i),
      .rel_req_size_i    (bus_if.tl_rel_req_size_i),
      .rel_req_source_i  (bus_if.tl_rel_req_source_i),
      .rel_req_addr_i    (bus_if.tl_rel_req_addr_i),
      .rel_req_line_i    (bus_if.tl_rel_req_line_i)
  );

  mosaic_aclint #(
      .NUM_HARTS (6),
      .ASYNC_RTC (1'b0)
  ) u_aclint (
      .clk_i            (clk_i),
      .rst_ni           (bus_if.rst_ni),
      .rtc_tick_i       (bus_if.acl_rtc_tick_i),
      .rtc_clk_i        (1'b0),
      .rtc_rst_n_i      (1'b1),
      .mmio_req_valid_i (bus_if.acl_mmio_req_valid_i),
      .mmio_req_ready_o (bus_if.acl_mmio_req_ready_o),
      .mmio_req_we_i    (bus_if.acl_mmio_req_we_i),
      .mmio_req_addr_i  (bus_if.acl_mmio_req_addr_i),
      .mmio_req_wstrb_i (bus_if.acl_mmio_req_wstrb_i),
      .mmio_req_wdata_i (bus_if.acl_mmio_req_wdata_i),
      .mmio_rsp_valid_o (bus_if.acl_mmio_rsp_valid_o),
      .mmio_rsp_ready_i (bus_if.acl_mmio_rsp_ready_i),
      .mmio_rsp_rdata_o (bus_if.acl_mmio_rsp_rdata_o),
      .mmio_rsp_err_o   (bus_if.acl_mmio_rsp_err_o),
      .ssip_clr_i       (bus_if.acl_ssip_clr_i),
      .irq_msip_o       (bus_if.acl_irq_msip_o),
      .irq_mtip_o       (bus_if.acl_irq_mtip_o),
      .irq_ssip_set_o   (bus_if.acl_irq_ssip_set_o),
      .irq_ssip_o       (bus_if.acl_irq_ssip_o),
      .mtime_o          (bus_if.acl_mtime_o)
  );

  mosaic_plic #(
      .NUM_HARTS    (6),
      .NUM_SOURCES  (32),
      .NUM_CONTEXTS (12),
      .PRIO_BITS    (3)
  ) u_plic (
      .clk_i            (clk_i),
      .rst_ni           (bus_if.rst_ni),
      .irq_src_i        (bus_if.plic_irq_src_i),
      .irq_edge_i       (bus_if.plic_irq_edge_i),
      .mmio_req_valid_i (bus_if.plic_mmio_req_valid_i),
      .mmio_req_ready_o (bus_if.plic_mmio_req_ready_o),
      .mmio_req_we_i    (bus_if.plic_mmio_req_we_i),
      .mmio_req_addr_i  (bus_if.plic_mmio_req_addr_i),
      .mmio_req_wdata_i (bus_if.plic_mmio_req_wdata_i),
      .mmio_rsp_valid_o (bus_if.plic_mmio_rsp_valid_o),
      .mmio_rsp_ready_i (bus_if.plic_mmio_rsp_ready_i),
      .mmio_rsp_rdata_o (bus_if.plic_mmio_rsp_rdata_o),
      .mmio_rsp_err_o   (bus_if.plic_mmio_rsp_err_o),
      .irq_ctx_o        (bus_if.plic_irq_ctx_o),
      .irq_meip_o       (bus_if.plic_irq_meip_o),
      .irq_seip_o       (bus_if.plic_irq_seip_o)
  );

  // APLIC -> IMSIC live MSI bridge mux (allows both APLIC->IMSIC and direct IMSIC stress)
  logic        imsic_req_v_mux;
  logic        imsic_req_we_mux;
  logic [31:0] imsic_req_addr_mux;
  logic [31:0] imsic_req_wdata_mux;
  logic        aplic_msi_rdy_mux;

  assign imsic_req_v_mux     = bus_if.aplic_to_imsic_en ? bus_if.aplic_msi_req_valid_o : bus_if.imsic_mmio_req_valid_i;
  assign imsic_req_we_mux    = bus_if.aplic_to_imsic_en ? bus_if.aplic_msi_req_valid_o : bus_if.imsic_mmio_req_we_i;
  assign imsic_req_addr_mux  = bus_if.aplic_to_imsic_en ? bus_if.aplic_msi_req_addr_o  : bus_if.imsic_mmio_req_addr_i;
  assign imsic_req_wdata_mux = bus_if.aplic_to_imsic_en ? bus_if.aplic_msi_req_data_o  : bus_if.imsic_mmio_req_wdata_i;
  assign aplic_msi_rdy_mux   = bus_if.aplic_to_imsic_en ? bus_if.imsic_mmio_req_ready_o : bus_if.aplic_msi_req_ready_i;

  mosaic_aplic #(
      .NUM_SOURCES (32),
      .NUM_HARTS   (6),
      .GEILEN      (4)
  ) u_aplic (
      .clk_i            (clk_i),
      .rst_ni           (bus_if.rst_ni),
      .irq_src_i        (bus_if.aplic_irq_src_i),
      .mmio_req_valid_i (bus_if.aplic_mmio_req_valid_i),
      .mmio_req_ready_o (bus_if.aplic_mmio_req_ready_o),
      .mmio_req_we_i    (bus_if.aplic_mmio_req_we_i),
      .mmio_req_addr_i  (bus_if.aplic_mmio_req_addr_i),
      .mmio_req_wdata_i (bus_if.aplic_mmio_req_wdata_i),
      .mmio_rsp_valid_o (bus_if.aplic_mmio_rsp_valid_o),
      .mmio_rsp_ready_i (bus_if.aplic_mmio_rsp_ready_i),
      .mmio_rsp_rdata_o (bus_if.aplic_mmio_rsp_rdata_o),
      .mmio_rsp_err_o   (bus_if.aplic_mmio_rsp_err_o),
      .msi_req_valid_o  (bus_if.aplic_msi_req_valid_o),
      .msi_req_ready_i  (aplic_msi_rdy_mux),
      .msi_req_addr_o   (bus_if.aplic_msi_req_addr_o),
      .msi_req_data_o   (bus_if.aplic_msi_req_data_o),
      .direct_irq_o     (bus_if.aplic_direct_irq_o)
  );

  mosaic_imsic #(
      .NUM_HARTS (6),
      .GEILEN    (4),
      .NUM_IDS   (64)
  ) u_imsic (
      .clk_i               (clk_i),
      .rst_ni              (bus_if.rst_ni),
      .mmio_req_valid_i    (imsic_req_v_mux),
      .mmio_req_ready_o    (bus_if.imsic_mmio_req_ready_o),
      .mmio_req_we_i       (imsic_req_we_mux),
      .mmio_req_addr_i     (imsic_req_addr_mux),
      .mmio_req_wdata_i    (imsic_req_wdata_mux),
      .mmio_rsp_valid_o    (bus_if.imsic_mmio_rsp_valid_o),
      .mmio_rsp_ready_i    (bus_if.imsic_mmio_rsp_ready_i),
      .mmio_rsp_rdata_o    (bus_if.imsic_mmio_rsp_rdata_o),
      .mmio_rsp_err_o      (bus_if.imsic_mmio_rsp_err_o),
      .csr_req_valid_i     (bus_if.imsic_csr_req_valid_i),
      .csr_req_op_i        (bus_if.imsic_csr_req_op_i),
      .csr_req_hart_i      (bus_if.imsic_csr_req_hart_i),
      .csr_req_file_i      (bus_if.imsic_csr_req_file_i),
      .csr_req_iselect_i   (bus_if.imsic_csr_req_iselect_i),
      .csr_req_wdata_i     (bus_if.imsic_csr_req_wdata_i),
      .csr_rsp_rdata_o     (bus_if.imsic_csr_rsp_rdata_o),
      .csr_rsp_illegal_o   (bus_if.imsic_csr_rsp_illegal_o),
      .topei_claim_valid_i (bus_if.imsic_topei_claim_valid_i),
      .topei_claim_hart_i  (bus_if.imsic_topei_claim_hart_i),
      .topei_claim_file_i  (bus_if.imsic_topei_claim_file_i),
      .topei_claim_val_o   (bus_if.imsic_topei_claim_val_o),
      .vgein_flat_i        (bus_if.imsic_vgein_flat_i),
      .irq_meip_o          (bus_if.imsic_irq_meip_o),
      .irq_seip_o          (bus_if.imsic_irq_seip_o),
      .irq_vseip_o         (bus_if.imsic_irq_vseip_o),
      .hgeip_flat_o        (bus_if.imsic_hgeip_flat_o),
      .mtopei_flat_o       (bus_if.imsic_mtopei_flat_o),
      .stopei_flat_o       (bus_if.imsic_stopei_flat_o),
      .vstopei_flat_o      (bus_if.imsic_vstopei_flat_o)
  );

  // JTAG DTM <-> Debug DM live DMI link + glitch-free sys_clk gate for CDC overrun test
  logic        dbg_sys_clk;
  logic        dmi_req_v_w, dmi_req_r_w, dmi_rsp_v_w, dmi_rsp_r_w, dmi_hardrst_w;
  logic [6:0]  dmi_req_addr_w;
  logic [31:0] dmi_req_data_w, dmi_rsp_data_w;
  logic [1:0]  dmi_req_op_w, dmi_rsp_op_w;

  assign dbg_sys_clk = clk_i & ~bus_if.jtag_sys_clk_gate_i;

  mosaic_jtag_dtm #(
      .IDCODE_VAL (32'h1000_1F01),
      .ABITS      (7),
      .DATA_W     (32)
  ) u_jtag_dtm (
      .tck_i             (bus_if.jtag_tck_i),
      .trst_n_i          (bus_if.jtag_trst_n_i),
      .tms_i             (bus_if.jtag_tms_i),
      .tdi_i             (bus_if.jtag_tdi_i),
      .tdo_o             (bus_if.jtag_tdo_o),
      .tdo_oe_o          (bus_if.jtag_tdo_oe_o),
      .sys_clk_i         (dbg_sys_clk),
      .sys_rst_n_i       (bus_if.rst_ni),
      .dmi_req_valid_o   (dmi_req_v_w),
      .dmi_req_ready_i   (dmi_req_r_w),
      .dmi_req_addr_o    (dmi_req_addr_w),
      .dmi_req_data_o    (dmi_req_data_w),
      .dmi_req_op_o      (dmi_req_op_w),
      .dmi_rsp_valid_i   (dmi_rsp_v_w),
      .dmi_rsp_ready_o   (dmi_rsp_r_w),
      .dmi_rsp_data_i    (dmi_rsp_data_w),
      .dmi_rsp_op_i      (dmi_rsp_op_w),
      .dmi_hardreset_o   (dmi_hardrst_w),
      .dtm_busy_tck_o    (bus_if.dtm_busy_tck_o),
      .dtm_dmistat_tck_o (bus_if.dtm_dmistat_tck_o),
      .dtm_sys_busy_o    (bus_if.dtm_sys_busy_o)
  );

  mosaic_debug_dm #(
      .NUM_HARTS (6),
      .ABITS     (7)
  ) u_debug_dm (
      .clk_i               (dbg_sys_clk),
      .rst_ni              (bus_if.rst_ni),
      .dmi_hardreset_i     (dmi_hardrst_w),
      .dmi_req_valid_i     (dmi_req_v_w),
      .dmi_req_ready_o     (dmi_req_r_w),
      .dmi_req_addr_i      (dmi_req_addr_w),
      .dmi_req_data_i      (dmi_req_data_w),
      .dmi_req_op_i        (dmi_req_op_w),
      .dmi_rsp_valid_o     (dmi_rsp_v_w),
      .dmi_rsp_ready_i     (dmi_rsp_r_w),
      .dmi_rsp_data_o      (dmi_rsp_data_w),
      .dmi_rsp_op_o        (dmi_rsp_op_w),
      .hart_halted_i       (bus_if.dm_hart_halted_i),
      .hart_running_i      (bus_if.dm_hart_running_i),
      .hart_unavail_i      (bus_if.dm_hart_unavail_i),
      .hart_havereset_i    (bus_if.dm_hart_havereset_i),
      .hart_resumeack_i    (bus_if.dm_hart_resumeack_i),
      .hart_haltreq_o      (bus_if.dm_hart_haltreq_o),
      .hart_resumereq_o    (bus_if.dm_hart_resumereq_o),
      .hart_reset_o        (bus_if.dm_hart_reset_o),
      .hart_resethaltreq_o (bus_if.dm_hart_resethaltreq_o),
      .ndmreset_o          (bus_if.dm_ndmreset_o),
      .abs_reg_req_valid_o (bus_if.dm_abs_reg_req_valid_o),
      .abs_reg_req_ready_i (bus_if.dm_abs_reg_req_ready_i),
      .abs_reg_hart_o      (bus_if.dm_abs_reg_hart_o),
      .abs_reg_write_o     (bus_if.dm_abs_reg_write_o),
      .abs_reg_size_o      (bus_if.dm_abs_reg_size_o),
      .abs_reg_addr_o      (bus_if.dm_abs_reg_addr_o),
      .abs_reg_wdata_o     (bus_if.dm_abs_reg_wdata_o),
      .abs_reg_rsp_valid_i (bus_if.dm_abs_reg_rsp_valid_i),
      .abs_reg_rsp_rdata_i (bus_if.dm_abs_reg_rsp_rdata_i),
      .abs_reg_rsp_err_i   (bus_if.dm_abs_reg_rsp_err_i),
      .progbuf_exec_req_o  (bus_if.dm_progbuf_exec_req_o),
      .progbuf_exec_done_i (bus_if.dm_progbuf_exec_done_i),
      .progbuf_exec_err_i  (bus_if.dm_progbuf_exec_err_i),
      .progbuf_flat_o      (bus_if.dm_progbuf_flat_o),
      .sba_req_valid_o     (bus_if.dm_sba_req_valid_o),
      .sba_req_ready_i     (bus_if.dm_sba_req_ready_i),
      .sba_req_we_o        (bus_if.dm_sba_req_we_o),
      .sba_req_addr_o      (bus_if.dm_sba_req_addr_o),
      .sba_req_size_o      (bus_if.dm_sba_req_size_o),
      .sba_req_wstrb_o     (bus_if.dm_sba_req_wstrb_o),
      .sba_req_wdata_o     (bus_if.dm_sba_req_wdata_o),
      .sba_rsp_valid_i     (bus_if.dm_sba_rsp_valid_i),
      .sba_rsp_ready_o     (bus_if.dm_sba_rsp_ready_o),
      .sba_rsp_rdata_i     (bus_if.dm_sba_rsp_rdata_i),
      .sba_rsp_err_i       (bus_if.dm_sba_rsp_err_i)
  );

  // ==========================================================================
  // 4. Suite 3 Live RTL DUTs: Tri-Mode DCLS, 6-Core XVER/TMR & 4-Bank Sentinel
  // ==========================================================================
  mosaic_trimode_dcls_ctrl #(
      .TIME_SKEW (2),
      .IRQ_W     (16),
      .XLEN      (64),
      .RET_W     (1)
  ) u_dcls_ctrl (
      .clk_i                 (clk_i),
      .safety_rst_n_i        (dcls_if.dcls_safety_rst_n_i),
      .fuse_req_i            (dcls_if.dcls_fuse_req_i),
      .split_req_i           (dcls_if.dcls_split_req_i),
      .lockstep_req_i        (dcls_if.dcls_lockstep_req_i),
      .lockstep_exit_req_i   (dcls_if.dcls_lockstep_exit_req_i),
      .lockstep_hard_lock_i  (dcls_if.dcls_lockstep_hard_lock_i),
      .sw_coop_ack_i         (dcls_if.dcls_sw_coop_ack_i),
      .pending_obligations_i (dcls_if.dcls_pending_obligations_i),
      .h0_asid_i             (dcls_if.dcls_h0_asid_i),
      .h1_asid_i             (dcls_if.dcls_h1_asid_i),
      .s0_inflight_busy_i    (dcls_if.dcls_s0_inflight_busy_i),
      .s1_inflight_busy_i    (dcls_if.dcls_s1_inflight_busy_i),
      .sync_state_done_i     (dcls_if.dcls_sync_state_done_i),
      .pod_irq_vec_i         (dcls_if.dcls_pod_irq_vec_i),
      .pod_mtime_i           (dcls_if.dcls_pod_mtime_i),
      .pod_imem_rsp_v_i      (dcls_if.dcls_pod_imem_rsp_v_i),
      .pod_imem_rsp_data_i   (dcls_if.dcls_pod_imem_rsp_data_i),
      .pod_dmem_rsp_v_i      (dcls_if.dcls_pod_dmem_rsp_v_i),
      .pod_dmem_rsp_data_i   (dcls_if.dcls_pod_dmem_rsp_data_i),
      .s0_irq_vec_o          (dcls_if.dcls_s0_irq_vec_o),
      .s0_mtime_o            (dcls_if.dcls_s0_mtime_o),
      .s0_imem_rsp_v_o       (dcls_if.dcls_s0_imem_rsp_v_o),
      .s0_imem_rsp_data_o    (dcls_if.dcls_s0_imem_rsp_data_o),
      .s0_dmem_rsp_v_o       (dcls_if.dcls_s0_dmem_rsp_v_o),
      .s0_dmem_rsp_data_o    (dcls_if.dcls_s0_dmem_rsp_data_o),
      .s1_irq_vec_o          (dcls_if.dcls_s1_irq_vec_o),
      .s1_mtime_o            (dcls_if.dcls_s1_mtime_o),
      .s1_imem_rsp_v_o       (dcls_if.dcls_s1_imem_rsp_v_o),
      .s1_imem_rsp_data_o    (dcls_if.dcls_s1_imem_rsp_data_o),
      .s1_dmem_rsp_v_o       (dcls_if.dcls_s1_dmem_rsp_v_o),
      .s1_dmem_rsp_data_o    (dcls_if.dcls_s1_dmem_rsp_data_o),
      .s0_retire_valid_i     (dcls_if.dcls_s0_retire_valid_i),
      .s0_retire_pc_i        (dcls_if.dcls_s0_retire_pc_i),
      .s0_retire_rd_i        (dcls_if.dcls_s0_retire_rd_i),
      .s0_retire_val_i       (dcls_if.dcls_s0_retire_val_i),
      .s0_store_valid_i      (dcls_if.dcls_s0_store_valid_i),
      .s0_store_addr_i       (dcls_if.dcls_s0_store_addr_i),
      .s0_store_data_i       (dcls_if.dcls_s0_store_data_i),
      .s0_store_strb_i       (dcls_if.dcls_s0_store_strb_i),
      .s0_store_dirty_wb_i   (1'b0),
      .s0_csr_we_i           (dcls_if.dcls_s0_csr_we_i),
      .s0_csr_addr_i         (dcls_if.dcls_s0_csr_addr_i),
      .s0_csr_val_i          (dcls_if.dcls_s0_csr_val_i),
      .s0_trap_valid_i       (dcls_if.dcls_s0_trap_valid_i),
      .s0_trap_cause_i       (dcls_if.dcls_s0_trap_cause_i),
      .s0_chimera_oob_i      (dcls_if.dcls_s0_chimera_oob_i),
      .s1_retire_valid_i     (dcls_if.dcls_s1_retire_valid_i),
      .s1_retire_pc_i        (dcls_if.dcls_s1_retire_pc_i),
      .s1_retire_rd_i        (dcls_if.dcls_s1_retire_rd_i),
      .s1_retire_val_i       (dcls_if.dcls_s1_retire_val_i),
      .s1_store_valid_i      (dcls_if.dcls_s1_store_valid_i),
      .s1_store_addr_i       (dcls_if.dcls_s1_store_addr_i),
      .s1_store_data_i       (dcls_if.dcls_s1_store_data_i),
      .s1_store_strb_i       (dcls_if.dcls_s1_store_strb_i),
      .s1_store_dirty_wb_i   (1'b0),
      .s1_csr_we_i           (dcls_if.dcls_s1_csr_we_i),
      .s1_csr_addr_i         (dcls_if.dcls_s1_csr_addr_i),
      .s1_csr_val_i          (dcls_if.dcls_s1_csr_val_i),
      .s1_trap_valid_i       (dcls_if.dcls_s1_trap_valid_i),
      .s1_trap_cause_i       (dcls_if.dcls_s1_trap_cause_i),
      .s1_chimera_oob_i      (dcls_if.dcls_s1_chimera_oob_i),
      .ecc_dbe_i             (dcls_if.dcls_ecc_dbe_i),
      .selftest_en_i         (dcls_if.dcls_selftest_en_i),
      .inj_err_i             (dcls_if.dcls_inj_err_i),
      .inj_field_sel_i       (dcls_if.dcls_inj_field_sel_i),
      .inj_fsm_seu_i         (dcls_if.dcls_inj_fsm_seu_i),
      .ext_store_valid_o     (dcls_if.dcls_ext_store_valid_o),
      .ext_store_addr_o      (dcls_if.dcls_ext_store_addr_o),
      .ext_store_data_o      (dcls_if.dcls_ext_store_data_o),
      .ext_store_strb_o      (dcls_if.dcls_ext_store_strb_o),
      .fsm_state_code_o      (dcls_if.dcls_fsm_state_code_o),
      .legacy_fusion_state_o (dcls_if.dcls_legacy_fusion_state_o),
      .active_mode_o         (dcls_if.dcls_active_mode_o),
      .admit_hold_o          (dcls_if.dcls_admit_hold_o),
      .s0_admit_hold_o       (dcls_if.dcls_s0_admit_hold_o),
      .s1_admit_hold_o       (dcls_if.dcls_s1_admit_hold_o),
      .s0_uarch_rst_o        (dcls_if.dcls_s0_uarch_rst_o),
      .s1_uarch_rst_o        (dcls_if.dcls_s1_uarch_rst_o),
      .irq_mask_o            (dcls_if.dcls_irq_mask_o),
      .l0_flash_inv_o        (dcls_if.dcls_l0_flash_inv_o),
      .l0_snoop_en_o         (dcls_if.dcls_l0_snoop_en_o),
      .l0_lockstep_mode_o    (dcls_if.dcls_l0_lockstep_mode_o),
      .pred_lockstep_clear_o (dcls_if.dcls_pred_lockstep_clear_o),
      .bus_clamp_o           (dcls_if.dcls_bus_clamp_o),
      .safe_fault_o          (dcls_if.dcls_safe_fault_o),
      .lockstep_locked_o     (dcls_if.dcls_lockstep_locked_o),
      .protocol_reject_o     (dcls_if.dcls_protocol_reject_o),
      .err_dr_o              (dcls_if.dcls_err_dr_o),
      .fault_cause_mask_o    (dcls_if.dcls_fault_cause_mask_o),
      .o_lockstep_cyc_o      (dcls_if.dcls_lockstep_cyc_o),
      .o_fault_cnt_o         (dcls_if.dcls_fault_cnt_o)
  );

  mosaic_coh_sentinel #(
      .NUM_BANKS (4),
      .WDG_W     (12)
  ) u_coh_sentinel (
      .clk_i                  (clk_i),
      .safety_rst_n_i         (dcls_if.sent_safety_rst_n_i),
      .sentinel_en_i          (dcls_if.sent_en_i),
      .wdg_limit_i            (dcls_if.sent_wdg_limit_i),
      .bank_swmr_ok_i         (dcls_if.sent_bank_swmr_ok_i),
      .bank_dom_ok_i          (dcls_if.sent_bank_dom_ok_i),
      .bank_ras_uncorr_i      (dcls_if.sent_bank_ras_uncorr_i),
      .bank_mshr_active_i     (dcls_if.sent_bank_mshr_active_i),
      .bank_tag_parity_err_i  (dcls_if.sent_bank_tag_parity_err_i),
      .bank_prct_parity_err_i (dcls_if.sent_bank_prct_parity_err_i),
      .inj_fault_en_i         (dcls_if.sent_inj_fault_en_i),
      .inj_fault_sel_i        (dcls_if.sent_inj_fault_sel_i),
      .inj_dualrail_seu_i     (dcls_if.sent_inj_dualrail_seu_i),
      .sentinel_fault_o       (dcls_if.sent_fault_o),
      .bus_clamp_o            (dcls_if.sent_bus_clamp_o),
      .err_dr_o               (dcls_if.sent_err_dr_o),
      .fault_cause_mask_o     (dcls_if.sent_fault_cause_mask_o),
      .fault_bank_mask_o      (dcls_if.sent_fault_bank_mask_o),
      .fault_cnt_o            (dcls_if.sent_fault_cnt_o)
  );

  logic xver_sent_fault_w;
  assign xver_sent_fault_w = dcls_if.xver_couple_sentinel_i ? dcls_if.sent_fault_o : 1'b0;

  mosaic_cluster_xver_ras #(
      .NUM_CORES (6),
      .MAX_SKEW  (4),
      .XLEN      (64)
  ) u_xver_ras (
      .clk_i               (clk_i),
      .safety_rst_n_i      (dcls_if.xver_safety_rst_n_i),
      .xver_mode_i         (dcls_if.xver_mode_i),
      .skew_sel_i          (dcls_if.xver_skew_sel_i),
      .sentinel_fault_i    (xver_sent_fault_w),
      .audit_check_i       (dcls_if.xver_audit_check_i),
      .audit_reset_i       (dcls_if.xver_audit_reset_i),
      .audit_group_b_i     (dcls_if.xver_audit_group_b_i),
      .scrub_ack_i         (dcls_if.xver_scrub_ack_i),
      .core_valid_i        (dcls_if.xver_core_valid_i),
      .core_we_i           (dcls_if.xver_core_we_i),
      .core_pc_i           (dcls_if.xver_core_pc_i),
      .core_rd_i           (dcls_if.xver_core_rd_i),
      .core_val_i          (dcls_if.xver_core_val_i),
      .core_addr_i         (dcls_if.xver_core_addr_i),
      .core_data_i         (dcls_if.xver_core_data_i),
      .core_strb_i         (dcls_if.xver_core_strb_i),
      .vote_valid_o        (dcls_if.xver_vote_valid_o),
      .vote_we_o           (dcls_if.xver_vote_we_o),
      .vote_pc_o           (dcls_if.xver_vote_pc_o),
      .vote_addr_o         (dcls_if.xver_vote_addr_o),
      .vote_data_o         (dcls_if.xver_vote_data_o),
      .vote_strb_o         (dcls_if.xver_vote_strb_o),
      .tmr_fault_slice_o   (dcls_if.xver_tmr_fault_slice_o),
      .tmr_single_masked_o (dcls_if.xver_tmr_single_masked_o),
      .tmr_scrub_req_o     (dcls_if.xver_tmr_scrub_req_o),
      .tmr_uncorr_fault_o  (dcls_if.xver_tmr_uncorr_fault_o),
      .dcls_mismatch_o     (dcls_if.xver_dcls_mismatch_o),
      .audit_mismatch_o    (dcls_if.xver_audit_mismatch_o),
      .bus_clamp_o         (dcls_if.xver_bus_clamp_o),
      .core_misr_flat_o    (dcls_if.xver_core_misr_flat_o),
      .core_fenced_o       (dcls_if.xver_core_fenced_o),
      .core_bus_en_o       (dcls_if.xver_core_bus_en_o),
      .active_core_mask_o  (dcls_if.xver_active_core_mask_o),
      .ras_log_rd_idx_i    (dcls_if.xver_ras_log_rd_idx_i),
      .ras_log_valid_o     (dcls_if.xver_ras_log_valid_o),
      .ras_log_cause_o     (dcls_if.xver_ras_log_cause_o),
      .ras_log_core_id_o   (dcls_if.xver_ras_log_core_id_o),
      .ras_log_pc_o        (dcls_if.xver_ras_log_pc_o),
      .tmr_masked_cnt_o    (dcls_if.xver_tmr_masked_cnt_o),
      .ras_log_total_cnt_o (dcls_if.xver_ras_log_total_cnt_o)
  );

  // ==========================================================================
  // 5. IEEE 1800.2 UVM Environment & Top-Level Test Class
  // ==========================================================================
  class cluster_uvm_env extends uvm_env;
    cluster_cov_collector cov;
    coh_litmus_driver     coh_drv;
    bus_irq_dbg_driver    bus_drv;
    dcls_tmr_driver       dcls_drv;

    virtual coh_cluster_if v_coh;
    virtual bus_irq_dbg_if v_bus;
    virtual dcls_tmr_if    v_dcls;

    function new(
      string                 name,
      uvm_component          parent,
      virtual coh_cluster_if vc,
      virtual bus_irq_dbg_if vb,
      virtual dcls_tmr_if    vd
    );
      super.new(name, parent);
      v_coh  = vc;
      v_bus  = vb;
      v_dcls = vd;
    endfunction

    virtual function void build_phase();
      cov      = new("cov", this);
      coh_drv  = new("coh_drv", this, v_coh, cov);
      bus_drv  = new("bus_drv", this, v_bus, cov);
      dcls_drv = new("dcls_drv", this, v_dcls, cov);
    endfunction
  endclass

  class cluster_uvm_test extends uvm_test;
    cluster_uvm_env env;
    int unsigned    base_seed;
    int unsigned    num_seeds;
    int unsigned    suite_sel;
    bit             neg_ctrl_mode;
    string          cov_out_path;
    bit             test_passed;

    virtual coh_cluster_if v_coh;
    virtual bus_irq_dbg_if v_bus;
    virtual dcls_tmr_if    v_dcls;

    function new(
      string                 name,
      uvm_component          parent,
      virtual coh_cluster_if vc,
      virtual bus_irq_dbg_if vb,
      virtual dcls_tmr_if    vd
    );
      super.new(name, parent);
      v_coh         = vc;
      v_bus         = vb;
      v_dcls        = vd;
      base_seed     = 1;
      num_seeds     = 108;
      suite_sel     = 0;
      neg_ctrl_mode = 1'b0;
      cov_out_path  = "cluster_uvm_coverage.json";
      test_passed   = 1'b0;
    endfunction

    virtual function void build_phase();
      env = new("env", this, v_coh, v_bus, v_dcls);
    endfunction

    // Built-in 6-probe Non-Vacuous Negative-Control Self-Test!
    // Injects deliberate SWMR, AXI4-VALID-drop, TL-C-A-drop, MoXOR-corrupt,
    // DCLS-escaped-store, and TMR-bypass violations and verifies 6/6 KILLED!
    task run_negative_control();
      uvm_report_server srv;
      uvm_rng           rng;
      srv = uvm_report_server::get_server();
      rng = new(32'h1337);

      env.coh_drv.clear_and_reset();
      env.bus_drv.clear_and_reset();
      env.dcls_drv.clear_and_reset();

      srv.neg_ctrl_active      = 1'b1;
      srv.neg_ctrl_caught_mask = '0;
      srv.neg_ctrl_kills       = 0;

      // Probe 0: SWMR violation on live L2 coherence directory SVA
      srv.neg_ctrl_probe_id = NEG_SWMR_VIOL;
      @(negedge v_coh.clk_i);
      v_coh.neg_ctrl_inject_swmr_viol = 1'b1;
      @(posedge v_coh.clk_i);
      @(negedge v_coh.clk_i);
      v_coh.neg_ctrl_inject_swmr_viol = 1'b0;
      @(posedge v_coh.clk_i);

      // Probe 1: AXI4 ARVALID drop while !ARREADY (AMBA AXI4 A3.2.1)
      srv.neg_ctrl_probe_id = NEG_AXI4_VALID_DROP;
      @(negedge v_bus.clk_i);
      v_bus.axi_imem_req_valid_i = 1'b1;
      v_bus.axi_imem_req_addr_i  = 64'h8000_0000;
      v_bus.axi_imem_req_size_i  = 3'd3;
      v_bus.m_axi_arready_i      = 1'b0; // Stall AR!
      repeat (3) @(posedge v_bus.clk_i);
      @(negedge v_bus.clk_i);
      v_bus.neg_ctrl_inject_axi_drop = 1'b1; // Drop ARVALID before ARREADY!
      @(posedge v_bus.clk_i);
      @(negedge v_bus.clk_i);
      v_bus.neg_ctrl_inject_axi_drop = 1'b0;
      v_bus.axi_imem_req_valid_i     = 1'b0;
      v_bus.m_axi_arready_i          = 1'b1;
      env.bus_drv.clear_and_reset();

      // Probe 2: TileLink TL-C Channel A VALID drop while !A.ready
      srv.neg_ctrl_probe_id = NEG_TLC_VALID_DROP;
      @(negedge v_bus.clk_i);
      v_bus.tl_dmem_req_valid_i = 1'b1;
      v_bus.tl_dmem_req_we_i    = 1'b0;
      v_bus.tl_dmem_req_addr_i  = 64'h8000_0000;
      v_bus.tl_dmem_req_size_i  = 3'd6;
      v_bus.tl_a_ready_i        = 1'b0; // Stall Channel A!
      repeat (3) @(posedge v_bus.clk_i);
      @(negedge v_bus.clk_i);
      v_bus.neg_ctrl_inject_tlc_drop = 1'b1; // Drop A.valid before A.ready!
      @(posedge v_bus.clk_i);
      @(negedge v_bus.clk_i);
      v_bus.neg_ctrl_inject_tlc_drop = 1'b0;
      v_bus.tl_dmem_req_valid_i      = 1'b0;
      v_bus.tl_a_ready_i             = 1'b1;
      env.bus_drv.clear_and_reset();

      // Probe 3: MoXOR-L2 512-bit round-trip corruption
      srv.neg_ctrl_probe_id = NEG_MOXOR_CORRUPT;
      @(negedge v_coh.clk_i);
      v_coh.neg_ctrl_inject_moxor_corrupt = 1'b1;
      env.coh_drv.run_moxor_ras_stress(rng, 1);
      @(negedge v_coh.clk_i);
      v_coh.neg_ctrl_inject_moxor_corrupt = 1'b0;

      // Probe 4: MR-S-DCLS escaped-store violation during bus_clamp!
      srv.neg_ctrl_probe_id = NEG_DCLS_ESC_STORE;
      env.dcls_drv.reset_dcls();
      env.dcls_drv.dcls_enter_lockstep(1'b0);
      @(negedge v_dcls.clk_i);
      v_dcls.dcls_inj_fsm_seu_i        = 1'b1; // Clamps bus!
      v_dcls.neg_ctrl_inject_esc_store = 1'b1; // Force escaped store!
      @(posedge v_dcls.clk_i);
      @(negedge v_dcls.clk_i);
      v_dcls.dcls_inj_fsm_seu_i        = 1'b0;
      v_dcls.neg_ctrl_inject_esc_store = 1'b0;
      env.dcls_drv.reset_dcls();

      // Probe 5: CLUSTER_TMR 0-stall single-fault voter bypass
      srv.neg_ctrl_probe_id = NEG_TMR_BYPASS;
      env.dcls_drv.reset_xver_and_sentinel();
      @(negedge v_dcls.clk_i);
      v_dcls.xver_mode_i                = 2'b10; // CLUSTER_TMR
      v_dcls.xver_skew_sel_i            = 2'b00; // D=0
      v_dcls.xver_core_valid_i          = 6'b000_111;
      v_dcls.xver_core_data_i[0*64 +: 64] = 64'hDEAD_BEEF_0000_0001; // Faulty slice 0!
      v_dcls.xver_core_data_i[1*64 +: 64] = 64'h1111_2222_3333_4444;
      v_dcls.xver_core_data_i[2*64 +: 64] = 64'h1111_2222_3333_4444;
      v_dcls.neg_ctrl_inject_tmr_bypass   = 1'b1;
      @(posedge v_dcls.clk_i);
      @(negedge v_dcls.clk_i);
      v_dcls.neg_ctrl_inject_tmr_bypass = 1'b0;
      env.dcls_drv.reset_xver_and_sentinel();

      srv.neg_ctrl_active = 1'b0;
    endtask

    virtual task run_phase();
      uvm_report_server srv;
      srv = uvm_report_server::get_server();

      if (neg_ctrl_mode) begin
        run_negative_control();
        return;
      end

      for (int unsigned si = 0; si < num_seeds; si++) begin
        int unsigned cur_seed;
        cur_seed = base_seed + si;

        if (suite_sel == 0 || suite_sel == 1) begin
          seq_multicore_coherence_litmus s1;
          s1 = new("seq_coh", env.coh_drv, cur_seed, 10);
          s1.body();
        end
        if (suite_sel == 0 || suite_sel == 2) begin
          seq_bus_irq_debug_rand s2;
          s2 = new("seq_bus", env.bus_drv, cur_seed, 2);
          s2.body();
        end
        if (suite_sel == 0 || suite_sel == 3) begin
          seq_dcls_tmr_fault_inject s3;
          s3 = new("seq_dcls", env.dcls_drv, cur_seed, 1);
          s3.body();
        end

        srv.seeds_executed++;
        if (((si + 1) % 20 == 0) || ((si + 1) == num_seeds)) begin
          $display("[UVM_PROGRESS] seeds=%0d/%0d txns=%0d checks=%0d cov=%0.2f%% errs=%0d sva_viols=%0d",
                   si + 1, num_seeds, srv.txn_total_cnt, srv.sb_check_cnt,
                   env.cov.total_coverage_pct(), srv.error_cnt, srv.sva_viol_cnt);
        end
      end
    endtask

    virtual function void check_phase();
      uvm_report_server srv;
      real cov_pct;
      srv = uvm_report_server::get_server();

      if (neg_ctrl_mode) begin
        test_passed = (srv.neg_ctrl_kills == NEG_CTRL_NUM_PROBES) &&
                      (srv.neg_ctrl_caught_mask == {NEG_CTRL_NUM_PROBES{1'b1}}) &&
                      (srv.error_cnt == 0) && (srv.fatal_cnt == 0);
      end else begin
        cov_pct     = env.cov.total_coverage_pct();
        test_passed = (srv.error_cnt == 0) &&
                      (srv.fatal_cnt == 0) &&
                      (srv.sva_viol_cnt == 0) &&
                      (env.dcls_drv.escaped_stores_cnt == 0) &&
                      (env.dcls_drv.faults_injected_cnt == env.dcls_drv.faults_detected_cnt) &&
                      ((suite_sel != 0) || (num_seeds < 100) || (cov_pct >= 95.0));
      end
    endfunction

    virtual function void report_phase();
      uvm_report_server srv;
      int unsigned h1, t1, h2, t2, h3, t3;
      srv = uvm_report_server::get_server();

      $display("========================================================================");
      if (neg_ctrl_mode) begin
        $display("CLUSTER UVM NEGATIVE-CONTROL PROOF SUMMARY:");
        $display("  Probes Killed       : %0d / %0d (mask=0x%02x)",
                 srv.neg_ctrl_kills, NEG_CTRL_NUM_PROBES, srv.neg_ctrl_caught_mask);
        $display("  Unexpected Errors   : %0d", srv.error_cnt);
        $display("  Result              : %s", test_passed ? "PASS (NON-VACUOUS)" : "FAIL");
      end else begin
        env.cov.count_suite1(h1, t1);
        env.cov.count_suite2(h2, t2);
        env.cov.count_suite3(h3, t3);
        env.cov.write_json(cov_out_path, base_seed);
        $display("MOSAICRV WAVE 23 TRACK 23-B CLUSTER/BUS/RAS UVM SUMMARY:");
        $display("  Seeds Executed      : %0d (base=%0d)", srv.seeds_executed, base_seed);
        $display("  Total Transactions  : %0d (coh=%0d, bus_irq_dbg=%0d, dcls_tmr=%0d)",
                 srv.txn_total_cnt, srv.txn_coh_cnt, srv.txn_bus_cnt, srv.txn_dcls_cnt);
        $display("  Scoreboard Checks   : %0d", srv.sb_check_cnt);
        $display("  Active SVA Evals    : %0d (Total Monitor Ticks: %0d, Violations: %0d)",
                 srv.active_sva_eval_cnt, srv.monitor_tick_cnt, srv.sva_viol_cnt);
        $display("  DCLS Escaped Stores : %0d | Faults Detected: %0d/%0d | TMR 0-Stall Masks: %0d",
                 env.dcls_drv.escaped_stores_cnt,
                 env.dcls_drv.faults_detected_cnt,
                 env.dcls_drv.faults_injected_cnt,
                 env.dcls_drv.tmr_0stall_masked_cnt);
        $display("  Cross-Coverage      : %0d/%0d = %0.2f%% (S1=%0d/%0d, S2=%0d/%0d, S3=%0d/%0d)",
                 h1 + h2 + h3, t1 + t2 + t3, env.cov.total_coverage_pct(),
                 h1, t1, h2, t2, h3, t3);
        $display("  Coverage JSON       : %s", cov_out_path);
        $display("  UVM_ERROR / FATAL   : %0d / %0d", srv.error_cnt, srv.fatal_cnt);
        $display("  Result              : %s", test_passed ? "PASS" : "FAIL");
      end
      $display("========================================================================");
    endfunction
  endclass

  // ==========================================================================
  // 6. UVM Root Launch Entrypoint
  // ==========================================================================
  initial begin
    automatic uvm_root         root;
    automatic cluster_uvm_test test;
    automatic int              arg_val;
    automatic string           arg_str;

    sim_done_o = 1'b0;
    sim_pass_o = 1'b0;

    root = uvm_root::get();
    test = new("cluster_uvm_test", null, coh_if, bus_if, dcls_if);

    if ($value$plusargs("BASE_SEED=%d", arg_val)) test.base_seed     = arg_val;
    if ($value$plusargs("NUM_SEEDS=%d", arg_val)) test.num_seeds     = arg_val;
    if ($value$plusargs("SUITE=%d", arg_val))     test.suite_sel     = arg_val;
    if ($value$plusargs("NEG_CTRL=%d", arg_val))  test.neg_ctrl_mode = (arg_val != 0);
    if ($value$plusargs("COV_OUT=%s", arg_str))   test.cov_out_path  = arg_str;

    root.run_test(test);

    sim_pass_o = test.test_passed;
    sim_done_o = 1'b1;
    @(posedge clk_i);
    $finish;
  end

endmodule : tb_uvm_cluster_top

`default_nettype wire
