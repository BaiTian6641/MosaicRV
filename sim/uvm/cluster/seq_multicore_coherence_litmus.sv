// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/uvm/cluster/seq_multicore_coherence_litmus.sv
//
// Wave 23 Track 23-B Suite 1: Multicore Coherence Litmus, PRCT/SLO,
// MoXOR-L2 5-Mode Lossless Compression & MoXOR-RAS 256-bit MBU Self-Healing.
//
// Drives live RTL:
//   - mosaic_l2_coh_dir (4M/2B)
//   - mosaic_l2_coh_dir (6M/4B non-power-of-2 3-Pod!)
//   - mosaic_l2_bank    (2M with live MBIST 256-bit MBU injection & Pod-Elastic)
//
// Verifies RVWMO / Ztso litmus patterns (MP, SB, LB, IRIW, WRC, CoRR, LR/SC,
// Far Atomics [all 10 ops incl. Zacas CAS], FENCE.I / SFENCE.VMA / HFENCE /
// PG16K barriers), MoXOR 5-mode lossless round-trip + domain isolation, and
// MoXOR-RAS H0/H1 256-bit MBU 0-cycle mirror failover + clean RAW DBE refetch
// against a live coherent golden memory & SWMR directory scoreboard + live SVA.
// ============================================================================

`ifndef SEQ_MULTICORE_COHERENCE_LITMUS_SV_
`define SEQ_MULTICORE_COHERENCE_LITMUS_SV_

`default_nettype none

// ----------------------------------------------------------------------------
// Live Interface + SVA Protocol Monitors for 4M/2B, 6M/4B & MoXOR-RAS Bank
// ----------------------------------------------------------------------------
interface coh_cluster_if (input logic clk_i);
  import mosaic_cluster_uvm_pkg::*;

  /* verilator lint_off UNDRIVEN */
  /* verilator lint_off UNUSEDSIGNAL */
  logic rst_i;

  // Negative-control hooks (strictly 0 in normal runs)
  logic neg_ctrl_inject_swmr_viol;
  logic neg_ctrl_inject_moxor_corrupt;

  // ---- Shared config & template/barrier inputs (4M/2B) ----
  logic [1:0]  l4_ras_mode_i;
  logic        l4_strict_dom_iso_i;
  logic        l4_const_lat_en_i;
  logic        l4_opt_local_tpl_en_i;
  logic        l4_pod_fused_en_i;
  logic [1:0]  l4_pod_home_master_i;
  logic        l4_pod_mode_rebind_i;
  logic [1:0]  l4_pod_rebind_owner_i;
  logic        l4_tpl64_wr_valid_i;
  logic [1:0]  l4_tpl64_wr_dom_i;
  logic [1:0]  l4_tpl64_wr_idx_i;
  logic [63:0] l4_tpl64_wr_data_i;
  logic        l4_tpl512_wr_valid_i;
  logic [1:0]  l4_tpl512_wr_dom_i;
  logic        l4_tpl512_wr_idx_i;
  logic [511:0] l4_tpl512_wr_data_i;
  logic        l4_dom_flush_valid_i;
  logic [1:0]  l4_dom_flush_id_i;
  logic        l4_tpl_wr_reject_o;
  logic        l4_barrier_req_valid_i;
  logic [1:0]  l4_barrier_req_kind_i;
  logic [35:0] l4_barrier_req_ppn_i;
  logic        l4_barrier_req_pg16k_i;
  logic        l4_barrier_req_exec_i;
  logic        l4_page_inv_bcast_valid_o;
  logic [35:0] l4_page_inv_ppn_o;
  logic        l4_page_inv_pg16k_o;
  logic [7:0]  l4_page_inv_epoch_o;
  logic        l4_coh_inv_uoc_valid_o;
  logic [47:0] l4_coh_inv_uoc_pa_o;
  logic        l4_preview_hint_valid_o;
  logic [47:0] l4_preview_hint_pa_o;
  logic [1:0]  l4_preview_hint_dom_o;
  logic [3:0]  l4_ztso_snoop_valid_o;
  logic [4*48-1:0] l4_ztso_snoop_pa_o;
  logic [3:0]  l4_ztso_snoop_busy_i;

  // 4M/2B TileLink A/B/C/D/E
  logic [3:0]        l4_tl_a_valid_i;
  logic [3:0]        l4_tl_a_ready_o;
  logic [4*3-1:0]    l4_tl_a_opcode_i;
  logic [4*3-1:0]    l4_tl_a_param_i;
  logic [4*3-1:0]    l4_tl_a_size_i;
  logic [4*4-1:0]    l4_tl_a_source_i;
  logic [4*48-1:0]   l4_tl_a_addr_i;
  logic [4*8-1:0]    l4_tl_a_mask_i;
  logic [4*64-1:0]   l4_tl_a_data_i;
  logic [4*2-1:0]    l4_tl_a_dom_i;
  logic [3:0]        l4_tl_a_pg16k_i;
  logic [3:0]        l4_tl_a_cas_i;
  logic [4*64-1:0]   l4_tl_a_cas_cmp_i;
  logic [3:0]        l4_tl_b_valid_o;
  logic [3:0]        l4_tl_b_ready_i;
  logic [4*3-1:0]    l4_tl_b_opcode_o;
  logic [4*2-1:0]    l4_tl_b_param_o;
  logic [4*3-1:0]    l4_tl_b_size_o;
  logic [4*4-1:0]    l4_tl_b_source_o;
  logic [4*48-1:0]   l4_tl_b_addr_o;
  logic [3:0]        l4_tl_c_valid_i;
  logic [3:0]        l4_tl_c_ready_o;
  logic [4*3-1:0]    l4_tl_c_opcode_i;
  logic [4*3-1:0]    l4_tl_c_param_i;
  logic [4*3-1:0]    l4_tl_c_size_i;
  logic [4*4-1:0]    l4_tl_c_source_i;
  logic [4*48-1:0]   l4_tl_c_addr_i;
  logic [4*512-1:0]  l4_tl_c_line_i;
  logic [4*2-1:0]    l4_tl_c_dom_i;
  logic [3:0]        l4_tl_d_valid_o;
  logic [3:0]        l4_tl_d_ready_i;
  logic [4*3-1:0]    l4_tl_d_opcode_o;
  logic [4*2-1:0]    l4_tl_d_param_o;
  logic [4*3-1:0]    l4_tl_d_size_o;
  logic [4*4-1:0]    l4_tl_d_source_o;
  logic [4*4-1:0]    l4_tl_d_sink_o;
  logic [4*512-1:0]  l4_tl_d_line_o;
  logic [4*64-1:0]   l4_tl_d_data_o;
  logic [4*4-1:0]    l4_tl_d_link_beats_o;
  logic [4*3-1:0]    l4_tl_d_enc_mode_o;
  logic [3:0]        l4_tl_d_denied_o;
  logic [3:0]        l4_tl_d_corrupt_o;
  logic [3:0]        l4_tl_e_valid_i;
  logic [3:0]        l4_tl_e_ready_o;
  logic [4*4-1:0]    l4_tl_e_sink_i;

  // 4M/2B AXI4 downstream (2 banks)
  logic [1:0]        l4_axi_arvalid_o;
  logic [1:0]        l4_axi_arready_i;
  logic [2*48-1:0]   l4_axi_araddr_o;
  logic [2*8-1:0]    l4_axi_arlen_o;
  logic [2*3-1:0]    l4_axi_arsize_o;
  logic [2*2-1:0]    l4_axi_arburst_o;
  logic [1:0]        l4_axi_rvalid_i;
  logic [1:0]        l4_axi_rready_o;
  logic [2*64-1:0]   l4_axi_rdata_i;
  logic [2*2-1:0]    l4_axi_rresp_i;
  logic [1:0]        l4_axi_rlast_i;
  logic [1:0]        l4_axi_awvalid_o;
  logic [1:0]        l4_axi_awready_i;
  logic [2*48-1:0]   l4_axi_awaddr_o;
  logic [2*8-1:0]    l4_axi_awlen_o;
  logic [2*3-1:0]    l4_axi_awsize_o;
  logic [2*2-1:0]    l4_axi_awburst_o;
  logic [1:0]        l4_axi_wvalid_o;
  logic [1:0]        l4_axi_wready_i;
  logic [2*64-1:0]   l4_axi_wdata_o;
  logic [2*8-1:0]    l4_axi_wstrb_o;
  logic [1:0]        l4_axi_wlast_o;
  logic [1:0]        l4_axi_bvalid_i;
  logic [1:0]        l4_axi_bready_o;
  logic [2*2-1:0]    l4_axi_bresp_i;
  logic [1:0]        l4_bank_fastlane_hit_o;
  logic [1:0]        l4_bank_ras_healed_o;
  logic [1:0]        l4_bank_ras_refetch_o;
  logic [1:0]        l4_bank_ras_uncorr_o;
  logic [1:0]        l4_bank_sentinel_swmr_ok_o;
  logic [1:0]        l4_bank_sentinel_dom_ok_o;
  logic [1:0]        l4_bank_sentinel_mshr_act_o;
  logic [31:0]       l4_total_hits_o;
  logic [31:0]       l4_total_misses_o;
  logic [31:0]       l4_total_probes_o;
  logic [31:0]       l4_total_zero_hits_o;
  logic [31:0]       l4_total_comp_16b_o;
  logic [31:0]       l4_total_comp_32b_o;
  logic [31:0]       l4_total_fastlane_hits_o;

  // ---- 6M/4B (Non-Power-of-2 3-Pod!) ----
  logic [1:0]        l6_ras_mode_i;
  logic              l6_strict_dom_iso_i;
  logic              l6_const_lat_en_i;
  logic              l6_opt_local_tpl_en_i;
  logic              l6_pod_fused_en_i;
  logic [2:0]        l6_pod_home_master_i;
  logic              l6_pod_mode_rebind_i;
  logic [2:0]        l6_pod_rebind_owner_i;
  logic              l6_tpl64_wr_valid_i;
  logic [1:0]        l6_tpl64_wr_dom_i;
  logic [1:0]        l6_tpl64_wr_idx_i;
  logic [63:0]       l6_tpl64_wr_data_i;
  logic              l6_tpl512_wr_valid_i;
  logic [1:0]        l6_tpl512_wr_dom_i;
  logic              l6_tpl512_wr_idx_i;
  logic [511:0]      l6_tpl512_wr_data_i;
  logic              l6_dom_flush_valid_i;
  logic [1:0]        l6_dom_flush_id_i;
  logic              l6_tpl_wr_reject_o;
  logic              l6_barrier_req_valid_i;
  logic [1:0]        l6_barrier_req_kind_i;
  logic [35:0]       l6_barrier_req_ppn_i;
  logic              l6_barrier_req_pg16k_i;
  logic              l6_barrier_req_exec_i;
  logic              l6_page_inv_bcast_valid_o;
  logic [35:0]       l6_page_inv_ppn_o;
  logic              l6_page_inv_pg16k_o;
  logic [7:0]        l6_page_inv_epoch_o;
  logic              l6_coh_inv_uoc_valid_o;
  logic [47:0]       l6_coh_inv_uoc_pa_o;
  logic              l6_preview_hint_valid_o;
  logic [47:0]       l6_preview_hint_pa_o;
  logic [1:0]        l6_preview_hint_dom_o;
  logic [5:0]        l6_ztso_snoop_valid_o;
  logic [6*48-1:0]   l6_ztso_snoop_pa_o;
  logic [5:0]        l6_ztso_snoop_busy_i;

  logic [5:0]        l6_tl_a_valid_i;
  logic [5:0]        l6_tl_a_ready_o;
  logic [6*3-1:0]    l6_tl_a_opcode_i;
  logic [6*3-1:0]    l6_tl_a_param_i;
  logic [6*3-1:0]    l6_tl_a_size_i;
  logic [6*4-1:0]    l6_tl_a_source_i;
  logic [6*48-1:0]   l6_tl_a_addr_i;
  logic [6*8-1:0]    l6_tl_a_mask_i;
  logic [6*64-1:0]   l6_tl_a_data_i;
  logic [6*2-1:0]    l6_tl_a_dom_i;
  logic [5:0]        l6_tl_a_pg16k_i;
  logic [5:0]        l6_tl_a_cas_i;
  logic [6*64-1:0]   l6_tl_a_cas_cmp_i;
  logic [5:0]        l6_tl_b_valid_o;
  logic [5:0]        l6_tl_b_ready_i;
  logic [6*3-1:0]    l6_tl_b_opcode_o;
  logic [6*2-1:0]    l6_tl_b_param_o;
  logic [6*3-1:0]    l6_tl_b_size_o;
  logic [6*4-1:0]    l6_tl_b_source_o;
  logic [6*48-1:0]   l6_tl_b_addr_o;
  logic [5:0]        l6_tl_c_valid_i;
  logic [5:0]        l6_tl_c_ready_o;
  logic [6*3-1:0]    l6_tl_c_opcode_i;
  logic [6*3-1:0]    l6_tl_c_param_i;
  logic [6*3-1:0]    l6_tl_c_size_i;
  logic [6*4-1:0]    l6_tl_c_source_i;
  logic [6*48-1:0]   l6_tl_c_addr_i;
  logic [6*512-1:0]  l6_tl_c_line_i;
  logic [6*2-1:0]    l6_tl_c_dom_i;
  logic [5:0]        l6_tl_d_valid_o;
  logic [5:0]        l6_tl_d_ready_i;
  logic [6*3-1:0]    l6_tl_d_opcode_o;
  logic [6*2-1:0]    l6_tl_d_param_o;
  logic [6*3-1:0]    l6_tl_d_size_o;
  logic [6*4-1:0]    l6_tl_d_source_o;
  logic [6*4-1:0]    l6_tl_d_sink_o;
  logic [6*512-1:0]  l6_tl_d_line_o;
  logic [6*64-1:0]   l6_tl_d_data_o;
  logic [6*4-1:0]    l6_tl_d_link_beats_o;
  logic [6*3-1:0]    l6_tl_d_enc_mode_o;
  logic [5:0]        l6_tl_d_denied_o;
  logic [5:0]        l6_tl_d_corrupt_o;
  logic [5:0]        l6_tl_e_valid_i;
  logic [5:0]        l6_tl_e_ready_o;
  logic [6*4-1:0]    l6_tl_e_sink_i;

  logic [3:0]        l6_axi_arvalid_o;
  logic [3:0]        l6_axi_arready_i;
  logic [4*48-1:0]   l6_axi_araddr_o;
  logic [4*8-1:0]    l6_axi_arlen_o;
  logic [4*3-1:0]    l6_axi_arsize_o;
  logic [4*2-1:0]    l6_axi_arburst_o;
  logic [3:0]        l6_axi_rvalid_i;
  logic [3:0]        l6_axi_rready_o;
  logic [4*64-1:0]   l6_axi_rdata_i;
  logic [4*2-1:0]    l6_axi_rresp_i;
  logic [3:0]        l6_axi_rlast_i;
  logic [3:0]        l6_axi_awvalid_o;
  logic [3:0]        l6_axi_awready_i;
  logic [4*48-1:0]   l6_axi_awaddr_o;
  logic [4*8-1:0]    l6_axi_awlen_o;
  logic [4*3-1:0]    l6_axi_awsize_o;
  logic [4*2-1:0]    l6_axi_awburst_o;
  logic [3:0]        l6_axi_wvalid_o;
  logic [3:0]        l6_axi_wready_i;
  logic [4*64-1:0]   l6_axi_wdata_o;
  logic [4*8-1:0]    l6_axi_wstrb_o;
  logic [3:0]        l6_axi_wlast_o;
  logic [3:0]        l6_axi_bvalid_i;
  logic [3:0]        l6_axi_bready_o;
  logic [4*2-1:0]    l6_axi_bresp_i;
  logic [3:0]        l6_bank_fastlane_hit_o;
  logic [3:0]        l6_bank_ras_healed_o;
  logic [3:0]        l6_bank_ras_refetch_o;
  logic [3:0]        l6_bank_ras_uncorr_o;
  logic [3:0]        l6_bank_sentinel_swmr_ok_o;
  logic [3:0]        l6_bank_sentinel_dom_ok_o;
  logic [3:0]        l6_bank_sentinel_mshr_act_o;
  logic [31:0]       l6_total_hits_o;
  logic [31:0]       l6_total_misses_o;
  logic [31:0]       l6_total_probes_o;
  logic [31:0]       l6_total_zero_hits_o;
  logic [31:0]       l6_total_comp_16b_o;
  logic [31:0]       l6_total_comp_32b_o;
  logic [31:0]       l6_total_fastlane_hits_o;

  // ---- Direct MoXOR-RAS Bank (2M, Live MBIST 256-bit MBU Injection) ----
  logic [1:0]        rb_ras_mode_i;
  logic              rb_strict_dom_iso_i;
  logic              rb_const_lat_en_i;
  logic              rb_opt_local_tpl_en_i;
  logic              rb_pod_fused_en_i;
  logic              rb_pod_home_master_i;
  logic              rb_pod_mode_rebind_i;
  logic              rb_pod_rebind_owner_i;
  logic              rb_tpl64_wr_valid_i;
  logic [1:0]        rb_tpl64_wr_dom_i;
  logic [1:0]        rb_tpl64_wr_idx_i;
  logic [63:0]       rb_tpl64_wr_data_i;
  logic              rb_tpl512_wr_valid_i;
  logic [1:0]        rb_tpl512_wr_dom_i;
  logic              rb_tpl512_wr_idx_i;
  logic [511:0]      rb_tpl512_wr_data_i;
  logic              rb_dom_flush_valid_i;
  logic [1:0]        rb_dom_flush_id_i;
  logic              rb_tpl_wr_reject_o;
  logic              rb_barrier_req_valid_i;
  logic [1:0]        rb_barrier_req_kind_i;
  logic [35:0]       rb_barrier_req_ppn_i;
  logic              rb_barrier_req_pg16k_i;
  logic              rb_barrier_req_exec_i;
  logic              rb_page_inv_bcast_valid_o;
  logic [35:0]       rb_page_inv_ppn_o;
  logic              rb_page_inv_pg16k_o;
  logic [7:0]        rb_page_inv_epoch_o;
  logic              rb_coh_inv_uoc_valid_o;
  logic [47:0]       rb_coh_inv_uoc_pa_o;
  logic              rb_preview_hint_valid_o;
  logic [47:0]       rb_preview_hint_pa_o;
  logic [1:0]        rb_preview_hint_dom_o;
  logic              rb_ztso_snoop_valid_o;
  logic              rb_ztso_snoop_master_o;
  logic [47:0]       rb_ztso_snoop_pa_o;
  logic [1:0]        rb_ztso_snoop_busy_i;

  logic [1:0]        rb_tl_a_valid_i;
  logic [1:0]        rb_tl_a_ready_o;
  logic [2*3-1:0]    rb_tl_a_opcode_i;
  logic [2*3-1:0]    rb_tl_a_param_i;
  logic [2*3-1:0]    rb_tl_a_size_i;
  logic [2*4-1:0]    rb_tl_a_source_i;
  logic [2*48-1:0]   rb_tl_a_addr_i;
  logic [2*8-1:0]    rb_tl_a_mask_i;
  logic [2*64-1:0]   rb_tl_a_data_i;
  logic [2*2-1:0]    rb_tl_a_dom_i;
  logic [1:0]        rb_tl_a_pg16k_i;
  logic [1:0]        rb_tl_a_cas_i;
  logic [2*64-1:0]   rb_tl_a_cas_cmp_i;
  logic              rb_tl_b_valid_o;
  logic              rb_tl_b_ready_i;
  logic              rb_tl_b_master_o;
  logic [2:0]        rb_tl_b_opcode_o;
  logic [1:0]        rb_tl_b_param_o;
  logic [2:0]        rb_tl_b_size_o;
  logic [3:0]        rb_tl_b_source_o;
  logic [47:0]       rb_tl_b_addr_o;
  logic [1:0]        rb_tl_c_valid_i;
  logic [1:0]        rb_tl_c_ready_o;
  logic [2*3-1:0]    rb_tl_c_opcode_i;
  logic [2*3-1:0]    rb_tl_c_param_i;
  logic [2*3-1:0]    rb_tl_c_size_i;
  logic [2*4-1:0]    rb_tl_c_source_i;
  logic [2*48-1:0]   rb_tl_c_addr_i;
  logic [2*512-1:0]  rb_tl_c_line_i;
  logic [2*2-1:0]    rb_tl_c_dom_i;
  logic              rb_tl_d_valid_o;
  logic              rb_tl_d_ready_i;
  logic              rb_tl_d_master_o;
  logic [2:0]        rb_tl_d_opcode_o;
  logic [1:0]        rb_tl_d_param_o;
  logic [2:0]        rb_tl_d_size_o;
  logic [3:0]        rb_tl_d_source_o;
  logic [3:0]        rb_tl_d_sink_o;
  logic [511:0]      rb_tl_d_line_o;
  logic [63:0]       rb_tl_d_data_o;
  logic [3:0]        rb_tl_d_link_beats_o;
  logic [2:0]        rb_tl_d_enc_mode_o;
  logic              rb_tl_d_denied_o;
  logic              rb_tl_d_corrupt_o;
  logic [1:0]        rb_tl_e_valid_i;
  logic [1:0]        rb_tl_e_ready_o;
  logic [2*4-1:0]    rb_tl_e_sink_i;

  logic              rb_axi_arvalid_o;
  logic              rb_axi_arready_i;
  logic [47:0]       rb_axi_araddr_o;
  logic [7:0]        rb_axi_arlen_o;
  logic [2:0]        rb_axi_arsize_o;
  logic [1:0]        rb_axi_arburst_o;
  logic              rb_axi_rvalid_i;
  logic              rb_axi_rready_o;
  logic [63:0]       rb_axi_rdata_i;
  logic [1:0]        rb_axi_rresp_i;
  logic              rb_axi_rlast_i;
  logic              rb_axi_awvalid_o;
  logic              rb_axi_awready_i;
  logic [47:0]       rb_axi_awaddr_o;
  logic [7:0]        rb_axi_awlen_o;
  logic [2:0]        rb_axi_awsize_o;
  logic [1:0]        rb_axi_awburst_o;
  logic              rb_axi_wvalid_o;
  logic              rb_axi_wready_i;
  logic [63:0]       rb_axi_wdata_o;
  logic [7:0]        rb_axi_wstrb_o;
  logic              rb_axi_wlast_o;
  logic              rb_axi_bvalid_i;
  logic              rb_axi_bready_o;
  logic [1:0]        rb_axi_bresp_i;

  logic              rb_mbist_en_i;
  logic              rb_mbist_ce_i;
  logic              rb_mbist_we_i;
  logic [2:0]        rb_mbist_sub_i;
  logic              rb_mbist_way_i;
  logic [3:0]        rb_mbist_set_i;
  logic [71:0]       rb_mbist_wdata_i;
  logic [71:0]       rb_mbist_rdata_o;

  logic              rb_pod_fastlane_hit_o;
  logic [7:0]        rb_data_subbank_ce_o;
  logic              rb_ras_mbu_healed_o;
  logic              rb_ras_refetch_o;
  logic              rb_ras_uncorr_fault_o;
  logic              rb_sentinel_swmr_ok_o;
  logic              rb_sentinel_dom_ok_o;
  logic              rb_sentinel_mshr_active_o;
  logic [15:0]       rb_sentinel_line_ver_o;
  logic [31:0]       rb_stat_hits_o;
  logic [31:0]       rb_stat_misses_o;
  logic [31:0]       rb_stat_probes_o;
  logic [31:0]       rb_stat_zero_hits_o;
  logic [31:0]       rb_stat_comp_16b_o;
  logic [31:0]       rb_stat_comp_32b_o;
  logic [31:0]       rb_stat_fastlane_hits_o;
  /* verilator lint_on UNDRIVEN */
  /* verilator lint_on UNUSEDSIGNAL */

  // ---- Live SVA Protocol & Coherence Invariant Monitors ----
  logic [1:0] l4_ar_stall_q, l4_aw_stall_q, l4_w_stall_q;
  logic [2*48-1:0] l4_ar_addr_q, l4_aw_addr_q;
  logic [2*64-1:0] l4_w_data_q;
  logic [3:0] l6_ar_stall_q, l6_aw_stall_q, l6_w_stall_q;
  logic [4*48-1:0] l6_ar_addr_q, l6_aw_addr_q;
  logic [4*64-1:0] l6_w_data_q;

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      l4_ar_stall_q <= '0; l4_aw_stall_q <= '0; l4_w_stall_q <= '0;
      l4_ar_addr_q  <= '0; l4_aw_addr_q  <= '0; l4_w_data_q  <= '0;
      l6_ar_stall_q <= '0; l6_aw_stall_q <= '0; l6_w_stall_q <= '0;
      l6_ar_addr_q  <= '0; l6_aw_addr_q  <= '0; l6_w_data_q  <= '0;
    end else begin
      logic coh_active_v;
      coh_active_v = (|l4_tl_a_valid_i) || (|l4_tl_b_valid_o) || (|l4_tl_c_valid_i) ||
                     (|l4_tl_d_valid_o) || (|l4_tl_e_valid_i) ||
                     (|l4_axi_arvalid_o) || (|l4_axi_rvalid_i) || (|l4_axi_awvalid_o) ||
                     (|l4_axi_wvalid_o) || (|l4_axi_bvalid_i) ||
                     l4_barrier_req_valid_i || l4_page_inv_bcast_valid_o ||
                     (|l4_bank_ras_healed_o) || (|l4_bank_ras_refetch_o) || (|l4_bank_ras_uncorr_o) ||
                     (|l6_tl_a_valid_i) || (|l6_tl_b_valid_o) || (|l6_tl_c_valid_i) ||
                     (|l6_tl_d_valid_o) || (|l6_tl_e_valid_i) ||
                     (|l6_axi_arvalid_o) || (|l6_axi_rvalid_i) || (|l6_axi_awvalid_o) ||
                     (|l6_axi_wvalid_o) || (|l6_axi_bvalid_i) ||
                     l6_barrier_req_valid_i || l6_page_inv_bcast_valid_o ||
                     (|l6_bank_ras_healed_o) || (|l6_bank_ras_refetch_o) || (|l6_bank_ras_uncorr_o) ||
                     (|rb_tl_a_valid_i) || rb_tl_b_valid_o || (|rb_tl_c_valid_i) ||
                     rb_tl_d_valid_o || (|rb_tl_e_valid_i) ||
                     rb_axi_arvalid_o || rb_axi_rvalid_i || rb_axi_awvalid_o ||
                     rb_axi_wvalid_o || rb_axi_bvalid_i ||
                     rb_mbist_en_i || rb_ras_mbu_healed_o || rb_ras_refetch_o || rb_ras_uncorr_fault_o ||
                     neg_ctrl_inject_swmr_viol || neg_ctrl_inject_moxor_corrupt;
      uvm_sva_tick(coh_active_v);
      for (int b = 0; b < 2; b++) begin
        if (l4_ar_stall_q[b] && (!l4_axi_arvalid_o[b] || l4_axi_araddr_o[b*48 +: 48] !== l4_ar_addr_q[b*48 +: 48]))
          uvm_sva_fail("SVA_L2_4M_AXI_AR_STABLE", $sformatf("Bank %0d AR dropped/mutated while !ARREADY", b));
        if (l4_aw_stall_q[b] && (!l4_axi_awvalid_o[b] || l4_axi_awaddr_o[b*48 +: 48] !== l4_aw_addr_q[b*48 +: 48]))
          uvm_sva_fail("SVA_L2_4M_AXI_AW_STABLE", $sformatf("Bank %0d AW dropped/mutated while !AWREADY", b));
        if (l4_w_stall_q[b] && (!l4_axi_wvalid_o[b] || l4_axi_wdata_o[b*64 +: 64] !== l4_w_data_q[b*64 +: 64]))
          uvm_sva_fail("SVA_L2_4M_AXI_W_STABLE", $sformatf("Bank %0d W dropped/mutated while !WREADY", b));
        l4_ar_stall_q[b]          <= l4_axi_arvalid_o[b] && !l4_axi_arready_i[b];
        l4_ar_addr_q[b*48 +: 48]  <= l4_axi_araddr_o[b*48 +: 48];
        l4_aw_stall_q[b]          <= l4_axi_awvalid_o[b] && !l4_axi_awready_i[b];
        l4_aw_addr_q[b*48 +: 48]  <= l4_axi_awaddr_o[b*48 +: 48];
        l4_w_stall_q[b]           <= l4_axi_wvalid_o[b] && !l4_axi_wready_i[b];
        l4_w_data_q[b*64 +: 64]   <= l4_axi_wdata_o[b*64 +: 64];
      end
      for (int b = 0; b < 4; b++) begin
        if (l6_ar_stall_q[b] && (!l6_axi_arvalid_o[b] || l6_axi_araddr_o[b*48 +: 48] !== l6_ar_addr_q[b*48 +: 48]))
          uvm_sva_fail("SVA_L2_6M_AXI_AR_STABLE", $sformatf("6M Bank %0d AR dropped/mutated while !ARREADY", b));
        if (l6_aw_stall_q[b] && (!l6_axi_awvalid_o[b] || l6_axi_awaddr_o[b*48 +: 48] !== l6_aw_addr_q[b*48 +: 48]))
          uvm_sva_fail("SVA_L2_6M_AXI_AW_STABLE", $sformatf("6M Bank %0d AW dropped/mutated while !AWREADY", b));
        if (l6_w_stall_q[b] && (!l6_axi_wvalid_o[b] || l6_axi_wdata_o[b*64 +: 64] !== l6_w_data_q[b*64 +: 64]))
          uvm_sva_fail("SVA_L2_6M_AXI_W_STABLE", $sformatf("6M Bank %0d W dropped/mutated while !WREADY", b));
        l6_ar_stall_q[b]          <= l6_axi_arvalid_o[b] && !l6_axi_arready_i[b];
        l6_ar_addr_q[b*48 +: 48]  <= l6_axi_araddr_o[b*48 +: 48];
        l6_aw_stall_q[b]          <= l6_axi_awvalid_o[b] && !l6_axi_awready_i[b];
        l6_aw_addr_q[b*48 +: 48]  <= l6_axi_awaddr_o[b*48 +: 48];
        l6_w_stall_q[b]           <= l6_axi_wvalid_o[b] && !l6_axi_wready_i[b];
        l6_w_data_q[b*64 +: 64]   <= l6_axi_wdata_o[b*64 +: 64];
      end
    end
  end

  // Concurrent SVA properties for SWMR & Domain Isolation across all live L2 banks
  assert property (@(posedge clk_i) disable iff (rst_i)
    ((&l4_bank_sentinel_swmr_ok_o) && (&l6_bank_sentinel_swmr_ok_o) &&
     rb_sentinel_swmr_ok_o && !neg_ctrl_inject_swmr_viol))
  else
    uvm_sva_fail("SVA_TLC_SWMR", "SWMR invariant violated across live L2 coherence directory");

  assert property (@(posedge clk_i) disable iff (rst_i)
    ((&l4_bank_sentinel_dom_ok_o) && (&l6_bank_sentinel_dom_ok_o) && rb_sentinel_dom_ok_o))
  else
    uvm_sva_fail("SVA_MOXOR_DOM_ISO", "MoXOR domain isolation invariant violated");

  assert property (@(posedge clk_i) disable iff (rst_i)
    (!rb_ras_uncorr_fault_o && !(|l4_bank_ras_uncorr_o) && !(|l6_bank_ras_uncorr_o)))
  else
    uvm_sva_fail("SVA_MOXOR_RAS_UNCORR", "Unexpected uncorrectable MoXOR-RAS fault");
endinterface : coh_cluster_if

// ----------------------------------------------------------------------------
// Suite 1 UVM Package: Golden Scoreboard, Driver/Env & Constrained-Random Seq
// ----------------------------------------------------------------------------
package seq_multicore_coherence_litmus_pkg;
  import mosaic_cluster_uvm_pkg::*;

  // Golden coherent memory & per-master L1 cache shadow model
  class coh_golden_mem;
    logic [511:0] lines [logic [41:0]];

    function void clear();
      lines.delete();
    endfunction

    function void set_line(logic [47:0] pa, logic [511:0] line_val);
      /* verilator lint_off UNUSEDSIGNAL */
      logic [5:0] unused_off;
      unused_off = pa[5:0];
      /* verilator lint_on UNUSEDSIGNAL */
      lines[pa[47:6]] = line_val;
    endfunction

    function logic [511:0] get_line(logic [47:0] pa);
      /* verilator lint_off UNUSEDSIGNAL */
      logic [5:0] unused_off;
      unused_off = pa[5:0];
      /* verilator lint_on UNUSEDSIGNAL */
      if (lines.exists(pa[47:6])) return lines[pa[47:6]];
      return {
        64'hCAFE_0007_0000_0000 | {16'd0, pa[47:6], 6'd56},
        64'hCAFE_0006_0000_0000 | {16'd0, pa[47:6], 6'd48},
        64'hCAFE_0005_0000_0000 | {16'd0, pa[47:6], 6'd40},
        64'hCAFE_0004_0000_0000 | {16'd0, pa[47:6], 6'd32},
        64'hCAFE_0003_0000_0000 | {16'd0, pa[47:6], 6'd24},
        64'hCAFE_0002_0000_0000 | {16'd0, pa[47:6], 6'd16},
        64'hCAFE_0001_0000_0000 | {16'd0, pa[47:6], 6'd8},
        64'hCAFE_0000_0000_0000 | {16'd0, pa[47:6], 6'd0}
      };
    endfunction

    function logic [63:0] get_word(logic [47:0] pa);
      logic [511:0] l;
      l = get_line(pa);
      return l[pa[5:3]*64 +: 64];
    endfunction

    function void set_word(logic [47:0] pa, logic [63:0] w);
      logic [511:0] l;
      l = get_line(pa);
      l[pa[5:3]*64 +: 64] = w;
      lines[pa[47:6]] = l;
    endfunction
  endclass

  typedef struct {
    bit           dirty;
    bit           has_t;
    bit           has_b;
    bit           resv_valid;
    logic [47:0]  addr;
    logic [511:0] line;
    bit           c_pend;
    logic [47:0]  c_addr;
    logic [2:0]   c_op;
    logic [3:0]   c_src;
    bit           e_pend;
    logic [3:0]   e_sink;
  } master_l1_t;

  typedef struct {
    bit           r_active;
    logic [47:0]  r_base;
    logic [1:0]   r_burst;
    int unsigned  r_beat;
    bit           w_active;
    logic [47:0]  w_base;
    int unsigned  w_beat;
    bit           b_pend;
  } bank_axi_t;

  // Golden Far Atomic ALU reference matching mosaic_l2_bank.sv
  function automatic logic [63:0] golden_far_amo(
    int unsigned amo_op,
    logic [63:0] old_w,
    logic [63:0] new_w,
    logic [63:0] cmp_w
  );
    logic signed [63:0] so;
    logic signed [63:0] sn;
    so = $signed(old_w);
    sn = $signed(new_w);
    case (amo_op)
      0: return old_w + new_w;                 // ADD
      1: return (so < sn) ? old_w : new_w;     // MIN
      2: return (so > sn) ? old_w : new_w;     // MAX
      3: return (old_w < new_w) ? old_w : new_w; // MINU
      4: return (old_w > new_w) ? old_w : new_w; // MAXU
      5: return old_w ^ new_w;                 // XOR
      6: return old_w | new_w;                 // OR
      7: return old_w & new_w;                 // AND
      8: return new_w;                         // SWAP
      9: return (old_w == cmp_w) ? new_w : old_w; // ZACAS CAS
      default: return old_w;
    endcase
  endfunction

  // Suite 1 Driver + Live Coherent Scoreboard + Environment Component
  class coh_litmus_driver extends uvm_driver #(coh_litmus_item);
    virtual coh_cluster_if vif;
    cluster_cov_collector  cov;
    uvm_scoreboard         sb;

    coh_golden_mem mem4;
    coh_golden_mem mem6;
    coh_golden_mem mem_rb;
    coh_golden_mem golden4;
    coh_golden_mem golden6;

    master_l1_t mc4[4];
    master_l1_t mc6[6];
    bank_axi_t  baxi4[2];
    bank_axi_t  baxi6[4];
    bank_axi_t  baxi_rb;

    int unsigned probe_cnt4;
    int unsigned probe_cnt6;
    int unsigned dirty_pa_cnt4;
    int unsigned dirty_pa_cnt6;

    function new(
      string                 name,
      uvm_component          parent,
      virtual coh_cluster_if v,
      cluster_cov_collector  c
    );
      super.new(name, parent);
      vif     = v;
      cov     = c;
      sb      = new("coh_sb", this);
      mem4    = new();
      mem6    = new();
      mem_rb  = new();
      golden4 = new();
      golden6 = new();
    endfunction

    task clear_and_reset();
      mem4.clear();
      mem6.clear();
      mem_rb.clear();
      golden4.clear();
      golden6.clear();
      probe_cnt4    = 0;
      probe_cnt6    = 0;
      dirty_pa_cnt4 = 0;
      dirty_pa_cnt6 = 0;

      for (int m = 0; m < 4; m++) mc4[m] = '{default:'0};
      for (int m = 0; m < 6; m++) mc6[m] = '{default:'0};
      for (int b = 0; b < 2; b++) baxi4[b] = '{default:'0};
      for (int b = 0; b < 4; b++) baxi6[b] = '{default:'0};
      baxi_rb = '{default:'0};

      vif.rst_i = 1'b1;
      vif.neg_ctrl_inject_swmr_viol     = 1'b0;
      vif.neg_ctrl_inject_moxor_corrupt = 1'b0;

      // 4M/2B defaults
      vif.l4_ras_mode_i          = 2'd0;
      vif.l4_strict_dom_iso_i    = 1'b1;
      vif.l4_const_lat_en_i      = 1'b1;
      vif.l4_opt_local_tpl_en_i  = 1'b1;
      vif.l4_pod_fused_en_i      = 1'b0;
      vif.l4_pod_home_master_i   = 2'd0;
      vif.l4_pod_mode_rebind_i   = 1'b0;
      vif.l4_pod_rebind_owner_i  = 2'd0;
      vif.l4_tpl64_wr_valid_i    = 1'b0;
      vif.l4_tpl64_wr_dom_i      = 2'd0;
      vif.l4_tpl64_wr_idx_i      = 2'd0;
      vif.l4_tpl64_wr_data_i     = 64'd0;
      vif.l4_tpl512_wr_valid_i   = 1'b0;
      vif.l4_tpl512_wr_dom_i     = 2'd0;
      vif.l4_tpl512_wr_idx_i     = 1'b0;
      vif.l4_tpl512_wr_data_i    = 512'd0;
      vif.l4_dom_flush_valid_i   = 1'b0;
      vif.l4_dom_flush_id_i      = 2'd0;
      vif.l4_barrier_req_valid_i = 1'b0;
      vif.l4_barrier_req_kind_i  = 2'd0;
      vif.l4_barrier_req_ppn_i   = 36'd0;
      vif.l4_barrier_req_pg16k_i = 1'b0;
      vif.l4_barrier_req_exec_i  = 1'b0;
      vif.l4_ztso_snoop_busy_i   = 4'd0;
      vif.l4_tl_a_valid_i        = 4'd0;
      vif.l4_tl_a_opcode_i       = '0;
      vif.l4_tl_a_param_i        = '0;
      vif.l4_tl_a_size_i         = '0;
      vif.l4_tl_a_source_i       = '0;
      vif.l4_tl_a_addr_i         = '0;
      vif.l4_tl_a_mask_i         = '0;
      vif.l4_tl_a_data_i         = '0;
      vif.l4_tl_a_dom_i          = '0;
      vif.l4_tl_a_pg16k_i        = 4'd0;
      vif.l4_tl_a_cas_i          = 4'd0;
      vif.l4_tl_a_cas_cmp_i      = '0;
      vif.l4_tl_b_ready_i        = 4'hF;
      vif.l4_tl_c_valid_i        = 4'd0;
      vif.l4_tl_c_opcode_i       = '0;
      vif.l4_tl_c_param_i        = '0;
      vif.l4_tl_c_size_i         = '0;
      vif.l4_tl_c_source_i       = '0;
      vif.l4_tl_c_addr_i         = '0;
      vif.l4_tl_c_line_i         = '0;
      vif.l4_tl_c_dom_i          = '0;
      vif.l4_tl_d_ready_i        = 4'hF;
      vif.l4_tl_e_valid_i        = 4'd0;
      vif.l4_tl_e_sink_i         = '0;
      vif.l4_axi_arready_i       = 2'b11;
      vif.l4_axi_rvalid_i        = 2'b00;
      vif.l4_axi_rdata_i         = '0;
      vif.l4_axi_rresp_i         = '0;
      vif.l4_axi_rlast_i         = 2'b00;
      vif.l4_axi_awready_i       = 2'b11;
      vif.l4_axi_wready_i        = 2'b11;
      vif.l4_axi_bvalid_i        = 2'b00;
      vif.l4_axi_bresp_i         = '0;

      // 6M/4B defaults
      vif.l6_ras_mode_i          = 2'd0;
      vif.l6_strict_dom_iso_i    = 1'b1;
      vif.l6_const_lat_en_i      = 1'b1;
      vif.l6_opt_local_tpl_en_i  = 1'b1;
      vif.l6_pod_fused_en_i      = 1'b0;
      vif.l6_pod_home_master_i   = 3'd0;
      vif.l6_pod_mode_rebind_i   = 1'b0;
      vif.l6_pod_rebind_owner_i  = 3'd0;
      vif.l6_tpl64_wr_valid_i    = 1'b0;
      vif.l6_tpl64_wr_dom_i      = 2'd0;
      vif.l6_tpl64_wr_idx_i      = 2'd0;
      vif.l6_tpl64_wr_data_i     = 64'd0;
      vif.l6_tpl512_wr_valid_i   = 1'b0;
      vif.l6_tpl512_wr_dom_i     = 2'd0;
      vif.l6_tpl512_wr_idx_i     = 1'b0;
      vif.l6_tpl512_wr_data_i    = 512'd0;
      vif.l6_dom_flush_valid_i   = 1'b0;
      vif.l6_dom_flush_id_i      = 2'd0;
      vif.l6_barrier_req_valid_i = 1'b0;
      vif.l6_barrier_req_kind_i  = 2'd0;
      vif.l6_barrier_req_ppn_i   = 36'd0;
      vif.l6_barrier_req_pg16k_i = 1'b0;
      vif.l6_barrier_req_exec_i  = 1'b0;
      vif.l6_ztso_snoop_busy_i   = 6'd0;
      vif.l6_tl_a_valid_i        = 6'd0;
      vif.l6_tl_a_opcode_i       = '0;
      vif.l6_tl_a_param_i        = '0;
      vif.l6_tl_a_size_i         = '0;
      vif.l6_tl_a_source_i       = '0;
      vif.l6_tl_a_addr_i         = '0;
      vif.l6_tl_a_mask_i         = '0;
      vif.l6_tl_a_data_i         = '0;
      vif.l6_tl_a_dom_i          = '0;
      vif.l6_tl_a_pg16k_i        = 6'd0;
      vif.l6_tl_a_cas_i          = 6'd0;
      vif.l6_tl_a_cas_cmp_i      = '0;
      vif.l6_tl_b_ready_i        = 6'h3F;
      vif.l6_tl_c_valid_i        = 6'd0;
      vif.l6_tl_c_opcode_i       = '0;
      vif.l6_tl_c_param_i        = '0;
      vif.l6_tl_c_size_i         = '0;
      vif.l6_tl_c_source_i       = '0;
      vif.l6_tl_c_addr_i         = '0;
      vif.l6_tl_c_line_i         = '0;
      vif.l6_tl_c_dom_i          = '0;
      vif.l6_tl_d_ready_i        = 6'h3F;
      vif.l6_tl_e_valid_i        = 6'd0;
      vif.l6_tl_e_sink_i         = '0;
      vif.l6_axi_arready_i       = 4'hF;
      vif.l6_axi_rvalid_i        = 4'd0;
      vif.l6_axi_rdata_i         = '0;
      vif.l6_axi_rresp_i         = '0;
      vif.l6_axi_rlast_i         = 4'd0;
      vif.l6_axi_awready_i       = 4'hF;
      vif.l6_axi_wready_i        = 4'hF;
      vif.l6_axi_bvalid_i        = 4'd0;
      vif.l6_axi_bresp_i         = '0;

      // RAS Bank defaults
      vif.rb_ras_mode_i          = 2'd0;
      vif.rb_strict_dom_iso_i    = 1'b1;
      vif.rb_const_lat_en_i      = 1'b1;
      vif.rb_opt_local_tpl_en_i  = 1'b1;
      vif.rb_pod_fused_en_i      = 1'b0;
      vif.rb_pod_home_master_i   = 1'b0;
      vif.rb_pod_mode_rebind_i   = 1'b0;
      vif.rb_pod_rebind_owner_i  = 1'b0;
      vif.rb_tpl64_wr_valid_i    = 1'b0;
      vif.rb_tpl64_wr_dom_i      = 2'd0;
      vif.rb_tpl64_wr_idx_i      = 2'd0;
      vif.rb_tpl64_wr_data_i     = 64'd0;
      vif.rb_tpl512_wr_valid_i   = 1'b0;
      vif.rb_tpl512_wr_dom_i     = 2'd0;
      vif.rb_tpl512_wr_idx_i     = 1'b0;
      vif.rb_tpl512_wr_data_i    = 512'd0;
      vif.rb_dom_flush_valid_i   = 1'b0;
      vif.rb_dom_flush_id_i      = 2'd0;
      vif.rb_barrier_req_valid_i = 1'b0;
      vif.rb_barrier_req_kind_i  = 2'd0;
      vif.rb_barrier_req_ppn_i   = 36'd0;
      vif.rb_barrier_req_pg16k_i = 1'b0;
      vif.rb_barrier_req_exec_i  = 1'b0;
      vif.rb_ztso_snoop_busy_i   = 2'd0;
      vif.rb_tl_a_valid_i        = 2'd0;
      vif.rb_tl_a_opcode_i       = '0;
      vif.rb_tl_a_param_i        = '0;
      vif.rb_tl_a_size_i         = '0;
      vif.rb_tl_a_source_i       = '0;
      vif.rb_tl_a_addr_i         = '0;
      vif.rb_tl_a_mask_i         = '0;
      vif.rb_tl_a_data_i         = '0;
      vif.rb_tl_a_dom_i          = '0;
      vif.rb_tl_a_pg16k_i        = 2'd0;
      vif.rb_tl_a_cas_i          = 2'd0;
      vif.rb_tl_a_cas_cmp_i      = '0;
      vif.rb_tl_b_ready_i        = 1'b1;
      vif.rb_tl_c_valid_i        = 2'd0;
      vif.rb_tl_c_opcode_i       = '0;
      vif.rb_tl_c_param_i        = '0;
      vif.rb_tl_c_size_i         = '0;
      vif.rb_tl_c_source_i       = '0;
      vif.rb_tl_c_addr_i         = '0;
      vif.rb_tl_c_line_i         = '0;
      vif.rb_tl_c_dom_i          = '0;
      vif.rb_tl_d_ready_i        = 1'b1;
      vif.rb_tl_e_valid_i        = 2'd0;
      vif.rb_tl_e_sink_i         = '0;
      vif.rb_axi_arready_i       = 1'b1;
      vif.rb_axi_rvalid_i        = 1'b0;
      vif.rb_axi_rdata_i         = 64'd0;
      vif.rb_axi_rresp_i         = 2'd0;
      vif.rb_axi_rlast_i         = 1'b0;
      vif.rb_axi_awready_i       = 1'b1;
      vif.rb_axi_wready_i        = 1'b1;
      vif.rb_axi_bvalid_i        = 1'b0;
      vif.rb_axi_bresp_i         = 2'd0;
      vif.rb_mbist_en_i          = 1'b0;
      vif.rb_mbist_ce_i          = 1'b0;
      vif.rb_mbist_we_i          = 1'b0;
      vif.rb_mbist_sub_i         = 3'd0;
      vif.rb_mbist_way_i         = 1'b0;
      vif.rb_mbist_set_i         = 4'd0;
      vif.rb_mbist_wdata_i       = 72'd0;

      repeat (3) @(posedge vif.clk_i);
      @(negedge vif.clk_i);
      vif.rst_i = 1'b0;
      @(posedge vif.clk_i);
    endtask

    // Step 4M/2B AXI4 backing memory & L1 B->C/E responders for 1 clock cycle
    task step_4m(bit ztso_hold = 1'b0);
      logic [1:0]  ar_fire, r_fire, aw_fire, w_fire, b_fire;
      logic [47:0] ar_addr[2], aw_addr[2];
      logic [1:0]  ar_burst[2];
      logic [63:0] w_data[2];
      logic [3:0]  bp_fire, c_fire, e_fire;
      logic [47:0] bp_addr[4];
      logic [3:0]  bp_src[4];
      logic [1:0]  bp_param[4];

      @(negedge vif.clk_i);
      // Drive AXI4 R/B and TL C/E outputs before rising edge
      for (int b = 0; b < 2; b++) begin
        if (baxi4[b].r_active) begin
          logic [2:0] widx;
          widx = (baxi4[b].r_burst == 2'b10)
                 ? 3'((int'(baxi4[b].r_base[5:3]) + baxi4[b].r_beat) & 7)
                 : 3'(baxi4[b].r_beat & 7);
          vif.l4_axi_rvalid_i[b]        = 1'b1;
          vif.l4_axi_rdata_i[b*64 +: 64] = mem4.get_word({baxi4[b].r_base[47:6], widx, 3'b000});
          vif.l4_axi_rlast_i[b]         = (baxi4[b].r_beat == 7);
        end else begin
          vif.l4_axi_rvalid_i[b]        = 1'b0;
          vif.l4_axi_rlast_i[b]         = 1'b0;
        end
        vif.l4_axi_bvalid_i[b] = baxi4[b].b_pend;
      end
      for (int m = 0; m < 4; m++) begin
        vif.l4_ztso_snoop_busy_i[m] = ztso_hold && vif.l4_ztso_snoop_valid_o[m];
        if (mc4[m].c_pend) begin
          vif.l4_tl_c_valid_i[m]           = 1'b1;
          vif.l4_tl_c_opcode_i[m*3 +: 3]   = mc4[m].c_op;
          vif.l4_tl_c_param_i[m*3 +: 3]    = 3'd0;
          vif.l4_tl_c_size_i[m*3 +: 3]     = 3'd6;
          vif.l4_tl_c_source_i[m*4 +: 4]   = mc4[m].c_src;
          vif.l4_tl_c_addr_i[m*48 +: 48]   = mc4[m].c_addr;
          vif.l4_tl_c_line_i[m*512 +: 512] = mc4[m].line;
          vif.l4_tl_c_dom_i[m*2 +: 2]      = 2'd0;
        end else begin
          vif.l4_tl_c_valid_i[m] = 1'b0;
        end
        if (mc4[m].e_pend) begin
          vif.l4_tl_e_valid_i[m]        = 1'b1;
          vif.l4_tl_e_sink_i[m*4 +: 4]  = mc4[m].e_sink;
        end else begin
          vif.l4_tl_e_valid_i[m] = 1'b0;
        end
      end

      #1; // Settle combinational ready signals before posedge sample
      for (int b = 0; b < 2; b++) begin
        ar_fire[b]  = vif.l4_axi_arvalid_o[b] && vif.l4_axi_arready_i[b];
        ar_addr[b]  = vif.l4_axi_araddr_o[b*48 +: 48];
        ar_burst[b] = vif.l4_axi_arburst_o[b*2 +: 2];
        r_fire[b]   = vif.l4_axi_rvalid_i[b] && vif.l4_axi_rready_o[b];
        aw_fire[b]  = vif.l4_axi_awvalid_o[b] && vif.l4_axi_awready_i[b];
        aw_addr[b]  = vif.l4_axi_awaddr_o[b*48 +: 48];
        w_fire[b]   = vif.l4_axi_wvalid_o[b] && vif.l4_axi_wready_i[b];
        w_data[b]   = vif.l4_axi_wdata_o[b*64 +: 64];
        b_fire[b]   = vif.l4_axi_bvalid_i[b] && vif.l4_axi_bready_o[b];
      end
      for (int m = 0; m < 4; m++) begin
        bp_fire[m]  = vif.l4_tl_b_valid_o[m] && vif.l4_tl_b_ready_i[m];
        bp_addr[m]  = vif.l4_tl_b_addr_o[m*48 +: 48];
        bp_src[m]   = vif.l4_tl_b_source_o[m*4 +: 4];
        bp_param[m] = vif.l4_tl_b_param_o[m*2 +: 2];
        c_fire[m]   = vif.l4_tl_c_valid_i[m] && vif.l4_tl_c_ready_o[m];
        e_fire[m]   = vif.l4_tl_e_valid_i[m] && vif.l4_tl_e_ready_o[m];
      end

      @(posedge vif.clk_i);

      for (int b = 0; b < 2; b++) begin
        if (ar_fire[b]) begin
          baxi4[b].r_active = 1'b1;
          baxi4[b].r_base   = ar_addr[b];
          baxi4[b].r_burst  = ar_burst[b];
          baxi4[b].r_beat   = 0;
        end else if (r_fire[b]) begin
          if (baxi4[b].r_beat == 7) baxi4[b].r_active = 1'b0;
          else baxi4[b].r_beat++;
        end
        if (aw_fire[b]) begin
          baxi4[b].w_active = 1'b1;
          baxi4[b].w_base   = aw_addr[b];
          baxi4[b].w_beat   = 0;
        end
        if (w_fire[b] && baxi4[b].w_active) begin
          mem4.set_word({baxi4[b].w_base[47:6], 3'(baxi4[b].w_beat), 3'b000}, w_data[b]);
          if (baxi4[b].w_beat == 7) begin
            baxi4[b].w_active = 1'b0;
            baxi4[b].b_pend   = 1'b1;
          end else begin
            baxi4[b].w_beat++;
          end
        end
        if (b_fire[b]) baxi4[b].b_pend = 1'b0;
      end
      for (int m = 0; m < 4; m++) begin
        if (c_fire[m]) begin
          mc4[m].c_pend = 1'b0;
          if (mc4[m].c_op == 3'd5) begin
            mc4[m].dirty = 1'b0;
            dirty_pa_cnt4++;
          end
        end
        if (e_fire[m]) mc4[m].e_pend = 1'b0;
        if (bp_fire[m]) begin
          probe_cnt4++;
          mc4[m].c_pend = 1'b1;
          mc4[m].c_addr = bp_addr[m];
          mc4[m].c_src  = bp_src[m];
          // Probe breaks LR/SC reservation on matching line!
          if (mc4[m].addr[47:6] == bp_addr[m][47:6]) begin
            mc4[m].resv_valid = 1'b0;
            if (bp_param[m] == 2'd2) begin
              mc4[m].has_t = 1'b0;
              mc4[m].has_b = 1'b0;
            end else if (bp_param[m] == 2'd1) begin
              mc4[m].has_t = 1'b0;
              mc4[m].has_b = 1'b1;
            end
          end
          if (mc4[m].dirty && (mc4[m].addr[47:6] == bp_addr[m][47:6])) begin
            mc4[m].c_op = 3'd5; // ProbeAckData
          end else begin
            mc4[m].c_op = 3'd4; // ProbeAck
          end
        end
      end
    endtask

    // Step 6M/4B AXI4 backing memory & L1 B->C/E responders for 1 clock cycle
    task step_6m(bit ztso_hold = 1'b0);
      logic [3:0]  ar_fire, r_fire, aw_fire, w_fire, b_fire;
      logic [47:0] ar_addr[4], aw_addr[4];
      logic [1:0]  ar_burst[4];
      logic [63:0] w_data[4];
      logic [5:0]  bp_fire, c_fire, e_fire;
      logic [47:0] bp_addr[6];
      logic [3:0]  bp_src[6];
      logic [1:0]  bp_param[6];

      @(negedge vif.clk_i);
      for (int b = 0; b < 4; b++) begin
        if (baxi6[b].r_active) begin
          logic [2:0] widx;
          widx = (baxi6[b].r_burst == 2'b10)
                 ? 3'((int'(baxi6[b].r_base[5:3]) + baxi6[b].r_beat) & 7)
                 : 3'(baxi6[b].r_beat & 7);
          vif.l6_axi_rvalid_i[b]        = 1'b1;
          vif.l6_axi_rdata_i[b*64 +: 64] = mem6.get_word({baxi6[b].r_base[47:6], widx, 3'b000});
          vif.l6_axi_rlast_i[b]         = (baxi6[b].r_beat == 7);
        end else begin
          vif.l6_axi_rvalid_i[b]        = 1'b0;
          vif.l6_axi_rlast_i[b]         = 1'b0;
        end
        vif.l6_axi_bvalid_i[b] = baxi6[b].b_pend;
      end
      for (int m = 0; m < 6; m++) begin
        vif.l6_ztso_snoop_busy_i[m] = ztso_hold && vif.l6_ztso_snoop_valid_o[m];
        if (mc6[m].c_pend) begin
          vif.l6_tl_c_valid_i[m]           = 1'b1;
          vif.l6_tl_c_opcode_i[m*3 +: 3]   = mc6[m].c_op;
          vif.l6_tl_c_param_i[m*3 +: 3]    = 3'd0;
          vif.l6_tl_c_size_i[m*3 +: 3]     = 3'd6;
          vif.l6_tl_c_source_i[m*4 +: 4]   = mc6[m].c_src;
          vif.l6_tl_c_addr_i[m*48 +: 48]   = mc6[m].c_addr;
          vif.l6_tl_c_line_i[m*512 +: 512] = mc6[m].line;
          vif.l6_tl_c_dom_i[m*2 +: 2]      = 2'd0;
        end else begin
          vif.l6_tl_c_valid_i[m] = 1'b0;
        end
        if (mc6[m].e_pend) begin
          vif.l6_tl_e_valid_i[m]       = 1'b1;
          vif.l6_tl_e_sink_i[m*4 +: 4] = mc6[m].e_sink;
        end else begin
          vif.l6_tl_e_valid_i[m] = 1'b0;
        end
      end

      #1;
      for (int b = 0; b < 4; b++) begin
        ar_fire[b]  = vif.l6_axi_arvalid_o[b] && vif.l6_axi_arready_i[b];
        ar_addr[b]  = vif.l6_axi_araddr_o[b*48 +: 48];
        ar_burst[b] = vif.l6_axi_arburst_o[b*2 +: 2];
        r_fire[b]   = vif.l6_axi_rvalid_i[b] && vif.l6_axi_rready_o[b];
        aw_fire[b]  = vif.l6_axi_awvalid_o[b] && vif.l6_axi_awready_i[b];
        aw_addr[b]  = vif.l6_axi_awaddr_o[b*48 +: 48];
        w_fire[b]   = vif.l6_axi_wvalid_o[b] && vif.l6_axi_wready_i[b];
        w_data[b]   = vif.l6_axi_wdata_o[b*64 +: 64];
        b_fire[b]   = vif.l6_axi_bvalid_i[b] && vif.l6_axi_bready_o[b];
      end
      for (int m = 0; m < 6; m++) begin
        bp_fire[m]  = vif.l6_tl_b_valid_o[m] && vif.l6_tl_b_ready_i[m];
        bp_addr[m]  = vif.l6_tl_b_addr_o[m*48 +: 48];
        bp_src[m]   = vif.l6_tl_b_source_o[m*4 +: 4];
        bp_param[m] = vif.l6_tl_b_param_o[m*2 +: 2];
        c_fire[m]   = vif.l6_tl_c_valid_i[m] && vif.l6_tl_c_ready_o[m];
        e_fire[m]   = vif.l6_tl_e_valid_i[m] && vif.l6_tl_e_ready_o[m];
      end

      @(posedge vif.clk_i);

      for (int b = 0; b < 4; b++) begin
        if (ar_fire[b]) begin
          baxi6[b].r_active = 1'b1;
          baxi6[b].r_base   = ar_addr[b];
          baxi6[b].r_burst  = ar_burst[b];
          baxi6[b].r_beat   = 0;
        end else if (r_fire[b]) begin
          if (baxi6[b].r_beat == 7) baxi6[b].r_active = 1'b0;
          else baxi6[b].r_beat++;
        end
        if (aw_fire[b]) begin
          baxi6[b].w_active = 1'b1;
          baxi6[b].w_base   = aw_addr[b];
          baxi6[b].w_beat   = 0;
        end
        if (w_fire[b] && baxi6[b].w_active) begin
          mem6.set_word({baxi6[b].w_base[47:6], 3'(baxi6[b].w_beat), 3'b000}, w_data[b]);
          if (baxi6[b].w_beat == 7) begin
            baxi6[b].w_active = 1'b0;
            baxi6[b].b_pend   = 1'b1;
          end else begin
            baxi6[b].w_beat++;
          end
        end
        if (b_fire[b]) baxi6[b].b_pend = 1'b0;
      end
      for (int m = 0; m < 6; m++) begin
        if (c_fire[m]) begin
          mc6[m].c_pend = 1'b0;
          if (mc6[m].c_op == 3'd5) begin
            mc6[m].dirty = 1'b0;
            dirty_pa_cnt6++;
          end
        end
        if (e_fire[m]) mc6[m].e_pend = 1'b0;
        if (bp_fire[m]) begin
          probe_cnt6++;
          mc6[m].c_pend = 1'b1;
          mc6[m].c_addr = bp_addr[m];
          mc6[m].c_src  = bp_src[m];
          if (mc6[m].addr[47:6] == bp_addr[m][47:6]) begin
            mc6[m].resv_valid = 1'b0;
            if (bp_param[m] == 2'd2) begin
              mc6[m].has_t = 1'b0;
              mc6[m].has_b = 1'b0;
            end else if (bp_param[m] == 2'd1) begin
              mc6[m].has_t = 1'b0;
              mc6[m].has_b = 1'b1;
            end
          end
          if (mc6[m].dirty && (mc6[m].addr[47:6] == bp_addr[m][47:6])) begin
            mc6[m].c_op = 3'd5;
          end else begin
            mc6[m].c_op = 3'd4;
          end
        end
      end
    endtask

    // Issue TileLink-A transaction on 4M/2B or 6M/4B and complete D (+ E GrantAck)
    task do_tl_a_cluster(
      bit           is_6m,
      int unsigned  m,
      logic [2:0]   opcode,
      logic [2:0]   param,
      logic [47:0]  addr,
      logic [63:0]  wdata,
      logic [1:0]   dom,
      bit           is_cas,
      logic [63:0]  cas_cmp,
      bit           ztso_hold,
      output logic [63:0]  rdata_o,
      output logic [511:0] line_o,
      output logic [1:0]   d_param_o,
      output logic [2:0]   enc_mode_o,
      output bit           ok_o
    );
      bit          a_sent;
      bit          d_got;
      bit          a_fire;
      bit          d_fire;
      logic [2:0]  d_op;
      logic [3:0]  d_sink;
      int unsigned cyc;
      bit          hold_now;
      uvm_report_server srv;

      srv        = uvm_report_server::get_server();
      a_sent     = 1'b0;
      d_got      = 1'b0;
      rdata_o    = 64'd0;
      line_o     = 512'd0;
      d_param_o  = 2'd0;
      enc_mode_o = 3'd0;
      ok_o       = 1'b0;
      d_op       = 3'd0;
      d_sink     = 4'd0;
      cyc        = 0;

      while (!d_got && cyc < 180) begin
        hold_now = ztso_hold && (cyc < 6);
        @(negedge vif.clk_i);
        if (!is_6m) begin
          vif.l4_tl_a_valid_i = (!a_sent) ? (4'd1 << m) : 4'd0;
          if (!a_sent) begin
            vif.l4_tl_a_opcode_i[m*3 +: 3]   = opcode;
            vif.l4_tl_a_param_i[m*3 +: 3]    = param;
            vif.l4_tl_a_size_i[m*3 +: 3]     = (opcode == 3'd6 || opcode == 3'd7) ? 3'd6 : 3'd3;
            vif.l4_tl_a_source_i[m*4 +: 4]   = 4'(m);
            vif.l4_tl_a_addr_i[m*48 +: 48]   = addr;
            vif.l4_tl_a_mask_i[m*8 +: 8]     = 8'hFF;
            vif.l4_tl_a_data_i[m*64 +: 64]   = wdata;
            vif.l4_tl_a_dom_i[m*2 +: 2]      = dom;
            vif.l4_tl_a_pg16k_i              = 4'd0;
            vif.l4_tl_a_cas_i                = is_cas ? (4'd1 << m) : 4'd0;
            vif.l4_tl_a_cas_cmp_i[m*64 +: 64]= cas_cmp;
          end else begin
            vif.l4_tl_a_cas_i = 4'd0;
          end
        end else begin
          vif.l6_tl_a_valid_i = (!a_sent) ? (6'd1 << m) : 6'd0;
          if (!a_sent) begin
            vif.l6_tl_a_opcode_i[m*3 +: 3]   = opcode;
            vif.l6_tl_a_param_i[m*3 +: 3]    = param;
            vif.l6_tl_a_size_i[m*3 +: 3]     = (opcode == 3'd6 || opcode == 3'd7) ? 3'd6 : 3'd3;
            vif.l6_tl_a_source_i[m*4 +: 4]   = 4'(m);
            vif.l6_tl_a_addr_i[m*48 +: 48]   = addr;
            vif.l6_tl_a_mask_i[m*8 +: 8]     = 8'hFF;
            vif.l6_tl_a_data_i[m*64 +: 64]   = wdata;
            vif.l6_tl_a_dom_i[m*2 +: 2]      = dom;
            vif.l6_tl_a_pg16k_i              = 6'd0;
            vif.l6_tl_a_cas_i                = is_cas ? (6'd1 << m) : 6'd0;
            vif.l6_tl_a_cas_cmp_i[m*64 +: 64]= cas_cmp;
          end else begin
            vif.l6_tl_a_cas_i = 6'd0;
          end
        end

        // Sample A/D handshakes just before posedge inside step_4m/step_6m
        // Drive responders and advance 1 cycle cleanly
        #1;
        if (!is_6m) begin
          a_fire = !a_sent && vif.l4_tl_a_ready_o[m];
          d_fire = a_sent && vif.l4_tl_d_valid_o[m];
          if (d_fire) begin
            d_op       = vif.l4_tl_d_opcode_o[m*3 +: 3];
            d_param_o  = vif.l4_tl_d_param_o[m*2 +: 2];
            d_sink     = vif.l4_tl_d_sink_o[m*4 +: 4];
            rdata_o    = vif.l4_tl_d_data_o[m*64 +: 64];
            line_o     = vif.l4_tl_d_line_o[m*512 +: 512];
            enc_mode_o = vif.l4_tl_d_enc_mode_o[m*3 +: 3];
          end
        end else begin
          a_fire = !a_sent && vif.l6_tl_a_ready_o[m];
          d_fire = a_sent && vif.l6_tl_d_valid_o[m];
          if (d_fire) begin
            d_op       = vif.l6_tl_d_opcode_o[m*3 +: 3];
            d_param_o  = vif.l6_tl_d_param_o[m*2 +: 2];
            d_sink     = vif.l6_tl_d_sink_o[m*4 +: 4];
            rdata_o    = vif.l6_tl_d_data_o[m*64 +: 64];
            line_o     = vif.l6_tl_d_line_o[m*512 +: 512];
            enc_mode_o = vif.l6_tl_d_enc_mode_o[m*3 +: 3];
          end
        end

        // Advance clock with responder
        if (!is_6m) begin
          // Drive AXI + C/E for this posedge without double negedge wait
          step_4m_posedge(hold_now);
        end else begin
          step_6m_posedge(hold_now);
        end

        cyc++;
        if (a_fire) a_sent = 1'b1;
        if (d_fire) begin
          d_got = 1'b1;
          ok_o  = 1'b1;
          if (!is_6m) vif.l4_tl_a_valid_i = 4'd0;
          else        vif.l6_tl_a_valid_i = 6'd0;
          if (d_op == 3'd4 || d_op == 3'd5) begin
            if (!is_6m) begin
              mc4[m].e_pend = 1'b1;
              mc4[m].e_sink = d_sink;
              if (d_param_o == 2'd0) begin mc4[m].has_t = 1'b1; mc4[m].has_b = 1'b0; end
              else                   begin mc4[m].has_t = 1'b0; mc4[m].has_b = 1'b1; end
              for (int k = 0; k < 4 && mc4[m].e_pend; k++) step_4m(1'b0);
            end else begin
              mc6[m].e_pend = 1'b1;
              mc6[m].e_sink = d_sink;
              if (d_param_o == 2'd0) begin mc6[m].has_t = 1'b1; mc6[m].has_b = 1'b0; end
              else                   begin mc6[m].has_t = 1'b0; mc6[m].has_b = 1'b1; end
              for (int k = 0; k < 4 && mc6[m].e_pend; k++) step_6m(1'b0);
            end
          end
        end
      end

      @(negedge vif.clk_i);
      vif.l4_tl_a_valid_i = 4'd0;
      vif.l6_tl_a_valid_i = 6'd0;
      srv.txn_total_cnt++;
      srv.txn_coh_cnt++;
      driven_cnt++;
    endtask

    // Wave 23 (P1-8): Issue genuinely overlapping concurrent multi-master 2-step
    // TileLink-A sequences on 4M/2B or 6M/4B (both m0 & m1 drive Channel A on the
    // exact same cycles and race concurrently across banks / arbitration!).
    task do_tl_a_concurrent_litmus(
      bit          is_6m,
      int unsigned m0,
      int unsigned m1,
      logic [2:0]  op0_a, logic [47:0] addr0_a, logic [63:0] wdata0_a,
      logic [2:0]  op0_b, logic [47:0] addr0_b, logic [63:0] wdata0_b,
      logic [2:0]  op1_a, logic [47:0] addr1_a, logic [63:0] wdata1_a,
      logic [2:0]  op1_b, logic [47:0] addr1_b, logic [63:0] wdata1_b,
      logic [1:0]  dom,
      bit          ztso_hold,
      output logic [63:0] rd0_a_o,
      output logic [63:0] rd0_b_o,
      output logic [63:0] rd1_a_o,
      output logic [63:0] rd1_b_o,
      output bit          overlap_seen_o,
      output bit          ok_o
    );
      int unsigned st0, st1;
      bit          sent0, sent1;
      bit          a0_fire, a1_fire, d0_fire, d1_fire;
      logic [2:0]  d0_op, d1_op;
      logic [1:0]  d0_param, d1_param;
      logic [3:0]  d0_sink, d1_sink;
      logic [63:0] d0_data, d1_data;
      logic [2:0]  cur_op0, cur_op1;
      logic [47:0] cur_ad0, cur_ad1;
      logic [63:0] cur_wd0, cur_wd1;
      int unsigned cyc;
      bit          hold_now;
      uvm_report_server srv;

      srv            = uvm_report_server::get_server();
      st0            = 0;
      st1            = 0;
      sent0          = 1'b0;
      sent1          = 1'b0;
      rd0_a_o        = 64'd0;
      rd0_b_o        = 64'd0;
      rd1_a_o        = 64'd0;
      rd1_b_o        = 64'd0;
      overlap_seen_o = 1'b0;
      ok_o           = 1'b0;
      cyc            = 0;

      while ((st0 < 2 || st1 < 2) && cyc < 360) begin
        hold_now = ztso_hold && (cyc < 6);
        cur_op0  = (st0 == 0) ? op0_a   : op0_b;
        cur_ad0  = (st0 == 0) ? addr0_a : addr0_b;
        cur_wd0  = (st0 == 0) ? wdata0_a : wdata0_b;
        cur_op1  = (st1 == 0) ? op1_a   : op1_b;
        cur_ad1  = (st1 == 0) ? addr1_a : addr1_b;
        cur_wd1  = (st1 == 0) ? wdata1_a : wdata1_b;

        @(negedge vif.clk_i);
        if (!is_6m) begin
          vif.l4_tl_a_valid_i = 4'd0;
          vif.l4_tl_a_cas_i   = 4'd0;
          vif.l4_tl_a_pg16k_i = 4'd0;
          if (st0 < 2 && !sent0) begin
            vif.l4_tl_a_valid_i[m0]           = 1'b1;
            vif.l4_tl_a_opcode_i[m0*3 +: 3]   = cur_op0;
            vif.l4_tl_a_param_i[m0*3 +: 3]    = 3'd0;
            vif.l4_tl_a_size_i[m0*3 +: 3]     = (cur_op0 == 3'd6 || cur_op0 == 3'd7) ? 3'd6 : 3'd3;
            vif.l4_tl_a_source_i[m0*4 +: 4]   = 4'(m0);
            vif.l4_tl_a_addr_i[m0*48 +: 48]   = cur_ad0;
            vif.l4_tl_a_mask_i[m0*8 +: 8]     = 8'hFF;
            vif.l4_tl_a_data_i[m0*64 +: 64]   = cur_wd0;
            vif.l4_tl_a_dom_i[m0*2 +: 2]      = dom;
          end
          if (st1 < 2 && !sent1) begin
            vif.l4_tl_a_valid_i[m1]           = 1'b1;
            vif.l4_tl_a_opcode_i[m1*3 +: 3]   = cur_op1;
            vif.l4_tl_a_param_i[m1*3 +: 3]    = 3'd0;
            vif.l4_tl_a_size_i[m1*3 +: 3]     = (cur_op1 == 3'd6 || cur_op1 == 3'd7) ? 3'd6 : 3'd3;
            vif.l4_tl_a_source_i[m1*4 +: 4]   = 4'(m1);
            vif.l4_tl_a_addr_i[m1*48 +: 48]   = cur_ad1;
            vif.l4_tl_a_mask_i[m1*8 +: 8]     = 8'hFF;
            vif.l4_tl_a_data_i[m1*64 +: 64]   = cur_wd1;
            vif.l4_tl_a_dom_i[m1*2 +: 2]      = dom;
          end
        end else begin
          vif.l6_tl_a_valid_i = 6'd0;
          vif.l6_tl_a_cas_i   = 6'd0;
          vif.l6_tl_a_pg16k_i = 6'd0;
          if (st0 < 2 && !sent0) begin
            vif.l6_tl_a_valid_i[m0]           = 1'b1;
            vif.l6_tl_a_opcode_i[m0*3 +: 3]   = cur_op0;
            vif.l6_tl_a_param_i[m0*3 +: 3]    = 3'd0;
            vif.l6_tl_a_size_i[m0*3 +: 3]     = (cur_op0 == 3'd6 || cur_op0 == 3'd7) ? 3'd6 : 3'd3;
            vif.l6_tl_a_source_i[m0*4 +: 4]   = 4'(m0);
            vif.l6_tl_a_addr_i[m0*48 +: 48]   = cur_ad0;
            vif.l6_tl_a_mask_i[m0*8 +: 8]     = 8'hFF;
            vif.l6_tl_a_data_i[m0*64 +: 64]   = cur_wd0;
            vif.l6_tl_a_dom_i[m0*2 +: 2]      = dom;
          end
          if (st1 < 2 && !sent1) begin
            vif.l6_tl_a_valid_i[m1]           = 1'b1;
            vif.l6_tl_a_opcode_i[m1*3 +: 3]   = cur_op1;
            vif.l6_tl_a_param_i[m1*3 +: 3]    = 3'd0;
            vif.l6_tl_a_size_i[m1*3 +: 3]     = (cur_op1 == 3'd6 || cur_op1 == 3'd7) ? 3'd6 : 3'd3;
            vif.l6_tl_a_source_i[m1*4 +: 4]   = 4'(m1);
            vif.l6_tl_a_addr_i[m1*48 +: 48]   = cur_ad1;
            vif.l6_tl_a_mask_i[m1*8 +: 8]     = 8'hFF;
            vif.l6_tl_a_data_i[m1*64 +: 64]   = cur_wd1;
            vif.l6_tl_a_dom_i[m1*2 +: 2]      = dom;
          end
        end

        if ((st0 < 2) && (st1 < 2)) overlap_seen_o = 1'b1;

        #1;
        d0_op = 3'd0; d0_param = 2'd0; d0_sink = 4'd0; d0_data = 64'd0;
        d1_op = 3'd0; d1_param = 2'd0; d1_sink = 4'd0; d1_data = 64'd0;
        if (!is_6m) begin
          a0_fire = (st0 < 2) && !sent0 && vif.l4_tl_a_ready_o[m0];
          a1_fire = (st1 < 2) && !sent1 && vif.l4_tl_a_ready_o[m1];
          d0_fire = (st0 < 2) && sent0 && vif.l4_tl_d_valid_o[m0];
          d1_fire = (st1 < 2) && sent1 && vif.l4_tl_d_valid_o[m1];
          if (d0_fire) begin
            d0_op    = vif.l4_tl_d_opcode_o[m0*3 +: 3];
            d0_param = vif.l4_tl_d_param_o[m0*2 +: 2];
            d0_sink  = vif.l4_tl_d_sink_o[m0*4 +: 4];
            d0_data  = vif.l4_tl_d_data_o[m0*64 +: 64];
          end
          if (d1_fire) begin
            d1_op    = vif.l4_tl_d_opcode_o[m1*3 +: 3];
            d1_param = vif.l4_tl_d_param_o[m1*2 +: 2];
            d1_sink  = vif.l4_tl_d_sink_o[m1*4 +: 4];
            d1_data  = vif.l4_tl_d_data_o[m1*64 +: 64];
          end
          step_4m_posedge(hold_now);
        end else begin
          a0_fire = (st0 < 2) && !sent0 && vif.l6_tl_a_ready_o[m0];
          a1_fire = (st1 < 2) && !sent1 && vif.l6_tl_a_ready_o[m1];
          d0_fire = (st0 < 2) && sent0 && vif.l6_tl_d_valid_o[m0];
          d1_fire = (st1 < 2) && sent1 && vif.l6_tl_d_valid_o[m1];
          if (d0_fire) begin
            d0_op    = vif.l6_tl_d_opcode_o[m0*3 +: 3];
            d0_param = vif.l6_tl_d_param_o[m0*2 +: 2];
            d0_sink  = vif.l6_tl_d_sink_o[m0*4 +: 4];
            d0_data  = vif.l6_tl_d_data_o[m0*64 +: 64];
          end
          if (d1_fire) begin
            d1_op    = vif.l6_tl_d_opcode_o[m1*3 +: 3];
            d1_param = vif.l6_tl_d_param_o[m1*2 +: 2];
            d1_sink  = vif.l6_tl_d_sink_o[m1*4 +: 4];
            d1_data  = vif.l6_tl_d_data_o[m1*64 +: 64];
          end
          step_6m_posedge(hold_now);
        end

        cyc++;
        if (a0_fire) sent0 = 1'b1;
        if (a1_fire) sent1 = 1'b1;
        if (d0_fire) begin
          if (st0 == 0) rd0_a_o = d0_data;
          else          rd0_b_o = d0_data;
          if (d0_op == 3'd4 || d0_op == 3'd5) begin
            if (!is_6m) begin
              mc4[m0].e_pend = 1'b1; mc4[m0].e_sink = d0_sink;
              if (d0_param == 2'd0) begin mc4[m0].has_t = 1'b1; mc4[m0].has_b = 1'b0; end
              else                  begin mc4[m0].has_t = 1'b0; mc4[m0].has_b = 1'b1; end
            end else begin
              mc6[m0].e_pend = 1'b1; mc6[m0].e_sink = d0_sink;
              if (d0_param == 2'd0) begin mc6[m0].has_t = 1'b1; mc6[m0].has_b = 1'b0; end
              else                  begin mc6[m0].has_t = 1'b0; mc6[m0].has_b = 1'b1; end
            end
          end
          st0++;
          sent0 = 1'b0;
        end
        if (d1_fire) begin
          if (st1 == 0) rd1_a_o = d1_data;
          else          rd1_b_o = d1_data;
          if (d1_op == 3'd4 || d1_op == 3'd5) begin
            if (!is_6m) begin
              mc4[m1].e_pend = 1'b1; mc4[m1].e_sink = d1_sink;
              if (d1_param == 2'd0) begin mc4[m1].has_t = 1'b1; mc4[m1].has_b = 1'b0; end
              else                  begin mc4[m1].has_t = 1'b0; mc4[m1].has_b = 1'b1; end
            end else begin
              mc6[m1].e_pend = 1'b1; mc6[m1].e_sink = d1_sink;
              if (d1_param == 2'd0) begin mc6[m1].has_t = 1'b1; mc6[m1].has_b = 1'b0; end
              else                  begin mc6[m1].has_t = 1'b0; mc6[m1].has_b = 1'b1; end
            end
          end
          st1++;
          sent1 = 1'b0;
        end
      end

      ok_o = (st0 == 2) && (st1 == 2);
      @(negedge vif.clk_i);
      vif.l4_tl_a_valid_i = 4'd0;
      vif.l6_tl_a_valid_i = 6'd0;
      if (!is_6m) begin
        for (int k = 0; k < 4 && (mc4[m0].e_pend || mc4[m1].e_pend); k++) step_4m(1'b0);
      end else begin
        for (int k = 0; k < 4 && (mc6[m0].e_pend || mc6[m1].e_pend); k++) step_6m(1'b0);
      end
      srv.txn_total_cnt += 4;
      srv.txn_coh_cnt   += 4;
      driven_cnt        += 4;
    endtask

    // Inner helper: drive responders on already-entered negedge & clock 1 posedge
    task step_4m_posedge(bit ztso_hold);
      logic [1:0]  ar_fire, r_fire, aw_fire, w_fire, b_fire;
      logic [47:0] ar_addr[2], aw_addr[2];
      logic [1:0]  ar_burst[2];
      logic [63:0] w_data[2];
      logic [3:0]  bp_fire, c_fire, e_fire;
      logic [47:0] bp_addr[4];
      logic [3:0]  bp_src[4];
      logic [1:0]  bp_param[4];

      for (int b = 0; b < 2; b++) begin
        if (baxi4[b].r_active) begin
          logic [2:0] widx;
          widx = (baxi4[b].r_burst == 2'b10)
                 ? 3'((int'(baxi4[b].r_base[5:3]) + baxi4[b].r_beat) & 7)
                 : 3'(baxi4[b].r_beat & 7);
          vif.l4_axi_rvalid_i[b]        = 1'b1;
          vif.l4_axi_rdata_i[b*64 +: 64] = mem4.get_word({baxi4[b].r_base[47:6], widx, 3'b000});
          vif.l4_axi_rlast_i[b]         = (baxi4[b].r_beat == 7);
        end else begin
          vif.l4_axi_rvalid_i[b]        = 1'b0;
          vif.l4_axi_rlast_i[b]         = 1'b0;
        end
        vif.l4_axi_bvalid_i[b] = baxi4[b].b_pend;
      end
      for (int m = 0; m < 4; m++) begin
        vif.l4_ztso_snoop_busy_i[m] = ztso_hold && vif.l4_ztso_snoop_valid_o[m];
        if (mc4[m].c_pend) begin
          vif.l4_tl_c_valid_i[m]           = 1'b1;
          vif.l4_tl_c_opcode_i[m*3 +: 3]   = mc4[m].c_op;
          vif.l4_tl_c_param_i[m*3 +: 3]    = 3'd0;
          vif.l4_tl_c_size_i[m*3 +: 3]     = 3'd6;
          vif.l4_tl_c_source_i[m*4 +: 4]   = mc4[m].c_src;
          vif.l4_tl_c_addr_i[m*48 +: 48]   = mc4[m].c_addr;
          vif.l4_tl_c_line_i[m*512 +: 512] = mc4[m].line;
          vif.l4_tl_c_dom_i[m*2 +: 2]      = 2'd0;
        end else begin
          vif.l4_tl_c_valid_i[m] = 1'b0;
        end
        if (mc4[m].e_pend) begin
          vif.l4_tl_e_valid_i[m]       = 1'b1;
          vif.l4_tl_e_sink_i[m*4 +: 4] = mc4[m].e_sink;
        end else begin
          vif.l4_tl_e_valid_i[m] = 1'b0;
        end
      end

      #1;
      for (int b = 0; b < 2; b++) begin
        ar_fire[b]  = vif.l4_axi_arvalid_o[b] && vif.l4_axi_arready_i[b];
        ar_addr[b]  = vif.l4_axi_araddr_o[b*48 +: 48];
        ar_burst[b] = vif.l4_axi_arburst_o[b*2 +: 2];
        r_fire[b]   = vif.l4_axi_rvalid_i[b] && vif.l4_axi_rready_o[b];
        aw_fire[b]  = vif.l4_axi_awvalid_o[b] && vif.l4_axi_awready_i[b];
        aw_addr[b]  = vif.l4_axi_awaddr_o[b*48 +: 48];
        w_fire[b]   = vif.l4_axi_wvalid_o[b] && vif.l4_axi_wready_i[b];
        w_data[b]   = vif.l4_axi_wdata_o[b*64 +: 64];
        b_fire[b]   = vif.l4_axi_bvalid_i[b] && vif.l4_axi_bready_o[b];
      end
      for (int m = 0; m < 4; m++) begin
        bp_fire[m]  = vif.l4_tl_b_valid_o[m] && vif.l4_tl_b_ready_i[m];
        bp_addr[m]  = vif.l4_tl_b_addr_o[m*48 +: 48];
        bp_src[m]   = vif.l4_tl_b_source_o[m*4 +: 4];
        bp_param[m] = vif.l4_tl_b_param_o[m*2 +: 2];
        c_fire[m]   = vif.l4_tl_c_valid_i[m] && vif.l4_tl_c_ready_o[m];
        e_fire[m]   = vif.l4_tl_e_valid_i[m] && vif.l4_tl_e_ready_o[m];
      end

      @(posedge vif.clk_i);

      for (int b = 0; b < 2; b++) begin
        if (ar_fire[b]) begin
          baxi4[b].r_active = 1'b1;
          baxi4[b].r_base   = ar_addr[b];
          baxi4[b].r_burst  = ar_burst[b];
          baxi4[b].r_beat   = 0;
        end else if (r_fire[b]) begin
          if (baxi4[b].r_beat == 7) baxi4[b].r_active = 1'b0;
          else baxi4[b].r_beat++;
        end
        if (aw_fire[b]) begin
          baxi4[b].w_active = 1'b1;
          baxi4[b].w_base   = aw_addr[b];
          baxi4[b].w_beat   = 0;
        end
        if (w_fire[b] && baxi4[b].w_active) begin
          mem4.set_word({baxi4[b].w_base[47:6], 3'(baxi4[b].w_beat), 3'b000}, w_data[b]);
          if (baxi4[b].w_beat == 7) begin
            baxi4[b].w_active = 1'b0;
            baxi4[b].b_pend   = 1'b1;
          end else begin
            baxi4[b].w_beat++;
          end
        end
        if (b_fire[b]) baxi4[b].b_pend = 1'b0;
      end
      for (int m = 0; m < 4; m++) begin
        if (c_fire[m]) begin
          mc4[m].c_pend = 1'b0;
          if (mc4[m].c_op == 3'd5) begin
            mc4[m].dirty = 1'b0;
            dirty_pa_cnt4++;
          end
        end
        if (e_fire[m]) mc4[m].e_pend = 1'b0;
        if (bp_fire[m]) begin
          probe_cnt4++;
          mc4[m].c_pend = 1'b1;
          mc4[m].c_addr = bp_addr[m];
          mc4[m].c_src  = bp_src[m];
          if (mc4[m].addr[47:6] == bp_addr[m][47:6]) begin
            mc4[m].resv_valid = 1'b0;
            if (bp_param[m] == 2'd2) begin mc4[m].has_t = 1'b0; mc4[m].has_b = 1'b0; end
            else if (bp_param[m] == 2'd1) begin mc4[m].has_t = 1'b0; mc4[m].has_b = 1'b1; end
          end
          mc4[m].c_op = (mc4[m].dirty && (mc4[m].addr[47:6] == bp_addr[m][47:6])) ? 3'd5 : 3'd4;
        end
      end
    endtask

    task step_6m_posedge(bit ztso_hold);
      logic [3:0]  ar_fire, r_fire, aw_fire, w_fire, b_fire;
      logic [47:0] ar_addr[4], aw_addr[4];
      logic [1:0]  ar_burst[4];
      logic [63:0] w_data[4];
      logic [5:0]  bp_fire, c_fire, e_fire;
      logic [47:0] bp_addr[6];
      logic [3:0]  bp_src[6];
      logic [1:0]  bp_param[6];

      for (int b = 0; b < 4; b++) begin
        if (baxi6[b].r_active) begin
          logic [2:0] widx;
          widx = (baxi6[b].r_burst == 2'b10)
                 ? 3'((int'(baxi6[b].r_base[5:3]) + baxi6[b].r_beat) & 7)
                 : 3'(baxi6[b].r_beat & 7);
          vif.l6_axi_rvalid_i[b]        = 1'b1;
          vif.l6_axi_rdata_i[b*64 +: 64] = mem6.get_word({baxi6[b].r_base[47:6], widx, 3'b000});
          vif.l6_axi_rlast_i[b]         = (baxi6[b].r_beat == 7);
        end else begin
          vif.l6_axi_rvalid_i[b]        = 1'b0;
          vif.l6_axi_rlast_i[b]         = 1'b0;
        end
        vif.l6_axi_bvalid_i[b] = baxi6[b].b_pend;
      end
      for (int m = 0; m < 6; m++) begin
        vif.l6_ztso_snoop_busy_i[m] = ztso_hold && vif.l6_ztso_snoop_valid_o[m];
        if (mc6[m].c_pend) begin
          vif.l6_tl_c_valid_i[m]           = 1'b1;
          vif.l6_tl_c_opcode_i[m*3 +: 3]   = mc6[m].c_op;
          vif.l6_tl_c_param_i[m*3 +: 3]    = 3'd0;
          vif.l6_tl_c_size_i[m*3 +: 3]     = 3'd6;
          vif.l6_tl_c_source_i[m*4 +: 4]   = mc6[m].c_src;
          vif.l6_tl_c_addr_i[m*48 +: 48]   = mc6[m].c_addr;
          vif.l6_tl_c_line_i[m*512 +: 512] = mc6[m].line;
          vif.l6_tl_c_dom_i[m*2 +: 2]      = 2'd0;
        end else begin
          vif.l6_tl_c_valid_i[m] = 1'b0;
        end
        if (mc6[m].e_pend) begin
          vif.l6_tl_e_valid_i[m]       = 1'b1;
          vif.l6_tl_e_sink_i[m*4 +: 4] = mc6[m].e_sink;
        end else begin
          vif.l6_tl_e_valid_i[m] = 1'b0;
        end
      end

      #1;
      for (int b = 0; b < 4; b++) begin
        ar_fire[b]  = vif.l6_axi_arvalid_o[b] && vif.l6_axi_arready_i[b];
        ar_addr[b]  = vif.l6_axi_araddr_o[b*48 +: 48];
        ar_burst[b] = vif.l6_axi_arburst_o[b*2 +: 2];
        r_fire[b]   = vif.l6_axi_rvalid_i[b] && vif.l6_axi_rready_o[b];
        aw_fire[b]  = vif.l6_axi_awvalid_o[b] && vif.l6_axi_awready_i[b];
        aw_addr[b]  = vif.l6_axi_awaddr_o[b*48 +: 48];
        w_fire[b]   = vif.l6_axi_wvalid_o[b] && vif.l6_axi_wready_i[b];
        w_data[b]   = vif.l6_axi_wdata_o[b*64 +: 64];
        b_fire[b]   = vif.l6_axi_bvalid_i[b] && vif.l6_axi_bready_o[b];
      end
      for (int m = 0; m < 6; m++) begin
        bp_fire[m]  = vif.l6_tl_b_valid_o[m] && vif.l6_tl_b_ready_i[m];
        bp_addr[m]  = vif.l6_tl_b_addr_o[m*48 +: 48];
        bp_src[m]   = vif.l6_tl_b_source_o[m*4 +: 4];
        bp_param[m] = vif.l6_tl_b_param_o[m*2 +: 2];
        c_fire[m]   = vif.l6_tl_c_valid_i[m] && vif.l6_tl_c_ready_o[m];
        e_fire[m]   = vif.l6_tl_e_valid_i[m] && vif.l6_tl_e_ready_o[m];
      end

      @(posedge vif.clk_i);

      for (int b = 0; b < 4; b++) begin
        if (ar_fire[b]) begin
          baxi6[b].r_active = 1'b1;
          baxi6[b].r_base   = ar_addr[b];
          baxi6[b].r_burst  = ar_burst[b];
          baxi6[b].r_beat   = 0;
        end else if (r_fire[b]) begin
          if (baxi6[b].r_beat == 7) baxi6[b].r_active = 1'b0;
          else baxi6[b].r_beat++;
        end
        if (aw_fire[b]) begin
          baxi6[b].w_active = 1'b1;
          baxi6[b].w_base   = aw_addr[b];
          baxi6[b].w_beat   = 0;
        end
        if (w_fire[b] && baxi6[b].w_active) begin
          mem6.set_word({baxi6[b].w_base[47:6], 3'(baxi6[b].w_beat), 3'b000}, w_data[b]);
          if (baxi6[b].w_beat == 7) begin
            baxi6[b].w_active = 1'b0;
            baxi6[b].b_pend   = 1'b1;
          end else begin
            baxi6[b].w_beat++;
          end
        end
        if (b_fire[b]) baxi6[b].b_pend = 1'b0;
      end
      for (int m = 0; m < 6; m++) begin
        if (c_fire[m]) begin
          mc6[m].c_pend = 1'b0;
          if (mc6[m].c_op == 3'd5) begin
            mc6[m].dirty = 1'b0;
            dirty_pa_cnt6++;
          end
        end
        if (e_fire[m]) mc6[m].e_pend = 1'b0;
        if (bp_fire[m]) begin
          probe_cnt6++;
          mc6[m].c_pend = 1'b1;
          mc6[m].c_addr = bp_addr[m];
          mc6[m].c_src  = bp_src[m];
          if (mc6[m].addr[47:6] == bp_addr[m][47:6]) begin
            mc6[m].resv_valid = 1'b0;
            if (bp_param[m] == 2'd2) begin mc6[m].has_t = 1'b0; mc6[m].has_b = 1'b0; end
            else if (bp_param[m] == 2'd1) begin mc6[m].has_t = 1'b0; mc6[m].has_b = 1'b1; end
          end
          mc6[m].c_op = (mc6[m].dirty && (mc6[m].addr[47:6] == bp_addr[m][47:6])) ? 3'd5 : 3'd4;
        end
      end
    endtask

    // Flush any dirty L1 shadow on a line before starting a fresh litmus scenario
    function void seed_cluster_line(bit is_6m, logic [47:0] pa, logic [511:0] line_val);
      if (!is_6m) begin
        mem4.set_line(pa, line_val);
        golden4.set_line(pa, line_val);
      end else begin
        mem6.set_line(pa, line_val);
        golden6.set_line(pa, line_val);
      end
    endfunction

    // Execute one constrained-random RVWMO/Ztso Coherence Litmus item
    task execute_litmus_item(coh_litmus_item it);
      logic [63:0]  rd0, rd1, rd2, rd3;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [511:0] ln0, ln1, ln2, ln3;
      logic [1:0]   dp0, dp1, dp2, dp3;
      logic [2:0]   em0, em1, em2, em3;
      /* verilator lint_on UNUSEDSIGNAL */
      bit           ok0, ok1, ok2, ok3;
      int unsigned  cl;
      logic [511:0] init_x, init_y;
      logic [47:0]  px, py;
      logic [1:0]   bk_x;
      int unsigned  p_before, dp_before;
      bit           is6;
      logic [2:0]   amo_tl_op;
      logic [2:0]   amo_tl_param;
      bit           amo_is_cas;
      logic [63:0]  exp_old, exp_new, cas_cmp_v;

      is6 = it.cluster_is_6m;
      cl  = is6 ? 1 : 0;
      px  = it.addr_x;
      py  = it.addr_y;
      bk_x[0] = px[6] ^ px[12] ^ px[18];
      bk_x[1] = px[7] ^ px[13] ^ px[19];

      // Fresh clean baseline on px, py for deterministic litmus semantics
      init_x = {8{64'd0}};
      init_y = {8{64'd0}};
      seed_cluster_line(is6, px, init_x);
      seed_cluster_line(is6, py, init_y);
      // Sync backing memory & directory by clearing dirty shadows for these lines
      for (int m = 0; m < 4; m++) begin
        if (mc4[m].addr[47:6] == px[47:6] || mc4[m].addr[47:6] == py[47:6]) mc4[m].dirty = 1'b0;
      end
      for (int m = 0; m < 6; m++) begin
        if (mc6[m].addr[47:6] == px[47:6] || mc6[m].addr[47:6] == py[47:6]) mc6[m].dirty = 1'b0;
      end

      cov.sample_litmus(cl, int'(it.litmus_kind));
      cov.sample_order_snoop(int'(it.use_ztso), int'(it.ztso_holdoff));
      if (is6) begin
        cov.sample_6m4b_mb(int'(it.master_a), int'(bk_x));
        cov.sample_6m4b_mb(int'(it.master_b), int'(bk_x));
      end

      case (litmus_kind_e'(it.litmus_kind))
        // 1. MP (Message Passing): M_A acquires & dirties X=val_a, publishes flag Y=1;
        //    M_B observes Y==1 and acquires X -> MUST observe dirty X=val_a via ProbeAckData!
        LITMUS_MP: begin
          p_before  = is6 ? probe_cnt6 : probe_cnt4;
          dp_before = is6 ? dirty_pa_cnt6 : dirty_pa_cnt4;
          do_tl_a_cluster(is6, int'(it.master_a), 3'd6, 3'd0, px, 64'd0, it.dom_id, 1'b0, 64'd0,
                          it.ztso_holdoff, rd0, ln0, dp0, em0, ok0);
          sb.check_cond(ok0, "LITMUS_MP", "M_A AcquireBlock(X) completed");
          if (dp0 == 2'd0 && (is6 ? probe_cnt6 : probe_cnt4) == p_before)
            cov.sample_prct(cl, 0); // PRIV_0PROBE

          // M_A modifies X dirty in L1 shadow
          if (!is6) begin
            mc4[it.master_a[1:0]].dirty = 1'b1;
            mc4[it.master_a[1:0]].addr  = px;
            mc4[it.master_a[1:0]].line  = ln0;
            mc4[it.master_a[1:0]].line[63:0] = it.val_a;
          end else begin
            mc6[it.master_a].dirty = 1'b1;
            mc6[it.master_a].addr  = px;
            mc6[it.master_a].line  = ln0;
            mc6[it.master_a].line[63:0] = it.val_a;
          end

          // M_A publishes flag Y = val_b via PutFull
          do_tl_a_cluster(is6, int'(it.master_a), 3'd0, 3'd0, py, it.val_b, it.dom_id, 1'b0, 64'd0,
                          1'b0, rd1, ln1, dp1, em1, ok1);
          sb.check_cond(ok1, "LITMUS_MP", "M_A PutFull(Y=flag) completed");

          // M_B reads flag Y, then acquires X -> MUST pull M_A's dirty X via PRCT targeted probe!
          do_tl_a_cluster(is6, int'(it.master_b), 3'd4, 3'd0, py, 64'd0, it.dom_id, 1'b0, 64'd0,
                          1'b0, rd2, ln2, dp2, em2, ok2);
          sb.check_eq64(rd2, it.val_b, "LITMUS_MP_FLAG", "M_B observed published flag Y");

          do_tl_a_cluster(is6, int'(it.master_b), 3'd6, 3'd1, px, 64'd0, it.dom_id, 1'b0, 64'd0,
                          it.ztso_holdoff, rd3, ln3, dp3, em3, ok3);
          sb.check_cond(ok3, "LITMUS_MP", "M_B AcquireBlock(X, NtoT) completed");
          sb.check_eq64(ln3[63:0], it.val_a, "LITMUS_MP_DATA", "M_B observed M_A dirty payload X");
          if ((is6 ? dirty_pa_cnt6 : dirty_pa_cnt4) > dp_before)
            cov.sample_prct(cl, 1); // PROMOTE_DIRTY_PROBEACK
        end

        // 2. SB (Concurrent Store Buffering): M_A (PutFull X -> Get Y) || M_B (PutFull Y -> Get X)
        //    Issued with genuinely overlapping concurrent multi-master TileLink-A beats!
        LITMUS_SB: begin
          bit sb_ov, sb_ok;
          logic [63:0] va_nz, vb_nz;
          va_nz = (it.val_a == 64'd0) ? 64'h0000_0000_0000_00A1 : it.val_a;
          vb_nz = (it.val_b == 64'd0) ? 64'h0000_0000_0000_00B2 : it.val_b;
          // Ensure baseline [X]=0, [Y]=0 cleanly in L2 before concurrent race
          do_tl_a_cluster(is6, int'(it.master_a), 3'd0, 3'd0, px, 64'd0, it.dom_id, 1'b0, 64'd0, 1'b0, rd0, ln0, dp0, em0, ok0);
          do_tl_a_cluster(is6, int'(it.master_b), 3'd0, 3'd0, py, 64'd0, it.dom_id, 1'b0, 64'd0, 1'b0, rd1, ln1, dp1, em1, ok1);
          do_tl_a_concurrent_litmus(
            is6, int'(it.master_a), int'(it.master_b),
            3'd0, px, va_nz, 3'd4, py, 64'd0,
            3'd0, py, vb_nz, 3'd4, px, 64'd0,
            it.dom_id, it.ztso_holdoff,
            rd0, rd2, rd1, rd3, sb_ov, sb_ok
          );
          sb.check_cond(ok0 && ok1 && sb_ok && sb_ov, "LITMUS_SB", "Concurrent SB multi-master transactions completed with overlap");
          sb.check_cond(!(rd2 == 64'd0 && rd3 == 64'd0), "LITMUS_SB_GLOBAL_ORDER",
                        $sformatf("Concurrent SB forbids (0,0) global-order violation (rd_ay=0x%0h rd_bx=0x%0h)", rd2, rd3));
          sb.check_cond((rd2 == 64'd0 || rd2 == vb_nz) && (rd3 == 64'd0 || rd3 == va_nz),
                        "LITMUS_SB_COH_VALS",
                        $sformatf("Concurrent SB reads strictly coherent (rd_ay=0x%0h rd_bx=0x%0h)", rd2, rd3));
        end

        // 3. LB (Concurrent Load Buffering): M_A (Get X -> PutFull Y) || M_B (Get Y -> PutFull X)
        //    Issued with genuinely overlapping concurrent multi-master beats: forbids circular OOTA!
        LITMUS_LB: begin
          bit lb_ov, lb_ok;
          logic [63:0] va_nz, vb_nz;
          va_nz = (it.val_a == 64'd0) ? 64'h0000_0000_0000_00A1 : it.val_a;
          vb_nz = (it.val_b == 64'd0) ? 64'h0000_0000_0000_00B2 : it.val_b;
          do_tl_a_cluster(is6, int'(it.master_a), 3'd0, 3'd0, px, 64'd0, it.dom_id, 1'b0, 64'd0, 1'b0, rd0, ln0, dp0, em0, ok0);
          do_tl_a_cluster(is6, int'(it.master_b), 3'd0, 3'd0, py, 64'd0, it.dom_id, 1'b0, 64'd0, 1'b0, rd1, ln1, dp1, em1, ok1);
          do_tl_a_concurrent_litmus(
            is6, int'(it.master_a), int'(it.master_b),
            3'd4, px, 64'd0, 3'd0, py, va_nz,
            3'd4, py, 64'd0, 3'd0, px, vb_nz,
            it.dom_id, it.ztso_holdoff,
            rd0, rd1, rd2, rd3, lb_ov, lb_ok
          );
          sb.check_cond(ok0 && ok1 && lb_ok && lb_ov, "LITMUS_LB", "Concurrent LB multi-master transactions completed with overlap");
          sb.check_cond(!(rd0 == vb_nz && rd2 == va_nz), "LITMUS_LB_OOTA",
                        $sformatf("Concurrent LB forbids circular OOTA read (rd_ax=0x%0h rd_by=0x%0h)", rd0, rd2));
          sb.check_cond((rd0 == 64'd0 || rd0 == vb_nz) && (rd2 == 64'd0 || rd2 == va_nz),
                        "LITMUS_LB_COH_VALS",
                        $sformatf("Concurrent LB reads strictly coherent (rd_ax=0x%0h rd_by=0x%0h)", rd0, rd2));
        end

        // 4. IRIW (Independent Reads of Independent Writes across 3+ masters)
        LITMUS_IRIW: begin
          do_tl_a_cluster(is6, int'(it.master_a), 3'd0, 3'd0, px, it.val_a, it.dom_id, 1'b0, 64'd0, 1'b0, rd0, ln0, dp0, em0, ok0);
          do_tl_a_cluster(is6, int'(it.master_b), 3'd0, 3'd0, py, it.val_b, it.dom_id, 1'b0, 64'd0, 1'b0, rd1, ln1, dp1, em1, ok1);
          // Master C reads X then Y (shared NtoB AcquireBlock -> exercises SHARED_READ_TOB!)
          do_tl_a_cluster(is6, int'(it.master_c), 3'd6, 3'd0, px, 64'd0, it.dom_id, 1'b0, 64'd0, it.ztso_holdoff, rd2, ln2, dp2, em2, ok2);
          do_tl_a_cluster(is6, int'(it.master_c), 3'd6, 3'd0, py, 64'd0, it.dom_id, 1'b0, 64'd0, it.ztso_holdoff, rd3, ln3, dp3, em3, ok3);
          sb.check_cond(ok0 && ok1 && ok2 && ok3, "LITMUS_IRIW_OK", "IRIW transactions completed");
          sb.check_eq64(ln2[63:0], it.val_a, "LITMUS_IRIW_X", "IRIW observer M_C saw exact X");
          sb.check_eq64(ln3[63:0], it.val_b, "LITMUS_IRIW_Y", "IRIW observer M_C saw exact Y");
          if (dp2 == 2'd1 || dp3 == 2'd1 || dp2 == 2'd0)
            cov.sample_prct(cl, 2); // SHARED_READ_TOB
        end

        // 5. WRC (Write-to-Read Causality: M_A writes X -> M_B reads X & writes Y -> M_C reads Y & X)
        LITMUS_WRC: begin
          do_tl_a_cluster(is6, int'(it.master_a), 3'd0, 3'd0, px, it.val_a, it.dom_id, 1'b0, 64'd0, 1'b0, rd0, ln0, dp0, em0, ok0);
          do_tl_a_cluster(is6, int'(it.master_b), 3'd4, 3'd0, px, 64'd0, it.dom_id, 1'b0, 64'd0, 1'b0, rd1, ln1, dp1, em1, ok1);
          sb.check_eq64(rd1, it.val_a, "LITMUS_WRC_B", "WRC M_B observed M_A write");
          do_tl_a_cluster(is6, int'(it.master_b), 3'd0, 3'd0, py, rd1 ^ 64'h55AA, it.dom_id, 1'b0, 64'd0, 1'b0, rd2, ln2, dp2, em2, ok2);
          do_tl_a_cluster(is6, int'(it.master_c), 3'd4, 3'd0, py, 64'd0, it.dom_id, 1'b0, 64'd0, 1'b0, rd2, ln2, dp2, em2, ok2);
          do_tl_a_cluster(is6, int'(it.master_c), 3'd4, 3'd0, px, 64'd0, it.dom_id, 1'b0, 64'd0, 1'b0, rd3, ln3, dp3, em3, ok3);
          sb.check_eq64(rd2, it.val_a ^ 64'h55AA, "LITMUS_WRC_CY", "WRC M_C observed M_B causal Y");
          sb.check_eq64(rd3, it.val_a, "LITMUS_WRC_CX", "WRC M_C observed M_A original X");
        end

        // 6. CoRR (Coherence Read-Read: M_A writes X=v1 then X=v2; M_B reads monotonic order)
        LITMUS_CORR: begin
          do_tl_a_cluster(is6, int'(it.master_a), 3'd0, 3'd0, px, it.val_a, it.dom_id, 1'b0, 64'd0, 1'b0, rd0, ln0, dp0, em0, ok0);
          do_tl_a_cluster(is6, int'(it.master_b), 3'd6, 3'd0, px, 64'd0, it.dom_id, 1'b0, 64'd0, 1'b0, rd1, ln1, dp1, em1, ok1);
          sb.check_eq64(ln1[63:0], it.val_a, "LITMUS_CORR_1", "CoRR read #1 observed v1");
          // Now M_A updates X=val_b via AcquireBlock NtoT + dirty write, forcing Probe to M_B!
          do_tl_a_cluster(is6, int'(it.master_a), 3'd0, 3'd0, px, it.val_b, it.dom_id, 1'b0, 64'd0, it.ztso_holdoff, rd0, ln0, dp0, em0, ok0);
          do_tl_a_cluster(is6, int'(it.master_b), 3'd6, 3'd0, px, 64'd0, it.dom_id, 1'b0, 64'd0, 1'b0, rd2, ln2, dp2, em2, ok2);
          do_tl_a_cluster(is6, int'(it.master_b), 3'd4, 3'd0, px, 64'd0, it.dom_id, 1'b0, 64'd0, 1'b0, rd3, ln3, dp3, em3, ok3);
          sb.check_eq64(ln2[63:0], it.val_b, "LITMUS_CORR_2", "CoRR read #2 observed v2");
          sb.check_eq64(rd3, it.val_b, "LITMUS_CORR_3", "CoRR read #3 monotonic v2");
          cov.sample_prct(cl, 2);
        end

        // 7. LR/SC Reservation Invalidation via Contended Probe + Uncontested CAS Success
        LITMUS_LR_SC: begin
          // M_A LR: AcquireBlock NtoT on X -> set local reservation
          do_tl_a_cluster(is6, int'(it.master_a), 3'd6, 3'd1, px, 64'd0, it.dom_id, 1'b0, 64'd0, 1'b0, rd0, ln0, dp0, em0, ok0);
          if (!is6) begin mc4[it.master_a[1:0]].resv_valid = 1'b1; mc4[it.master_a[1:0]].addr = px; end
          else      begin mc6[it.master_a].resv_valid = 1'b1; mc6[it.master_a].addr = px; end
          // Peer M_B steals ownership (NtoT) -> Probe MUST break M_A's reservation!
          do_tl_a_cluster(is6, int'(it.master_b), 3'd6, 3'd1, px, 64'd0, it.dom_id, 1'b0, 64'd0, it.ztso_holdoff, rd1, ln1, dp1, em1, ok1);
          sb.check_cond(is6 ? !mc6[it.master_a].resv_valid : !mc4[it.master_a[1:0]].resv_valid,
                        "LITMUS_LR_SC_BREAK", "Peer NtoT Probe cleanly invalidated M_A LR/SC reservation");
          // Uncontested SC via Zacas CAS succeeds atomically
          do_tl_a_cluster(is6, int'(it.master_b), 3'd0, 3'd0, px, it.val_a, it.dom_id, 1'b0, 64'd0, 1'b0, rd2, ln2, dp2, em2, ok2);
          do_tl_a_cluster(is6, int'(it.master_b), 3'd3, 3'd3, px, it.val_b, it.dom_id, 1'b1, it.val_a, 1'b0, rd2, ln2, dp2, em2, ok2);
          sb.check_eq64(rd2, it.val_a, "LITMUS_LR_SC_CAS_OLD", "Uncontested CAS returned old value");
          do_tl_a_cluster(is6, int'(it.master_a), 3'd4, 3'd0, px, 64'd0, it.dom_id, 1'b0, 64'd0, 1'b0, rd3, ln3, dp3, em3, ok3);
          sb.check_eq64(rd3, it.val_b, "LITMUS_LR_SC_CAS_NEW", "Uncontested CAS committed new value");
        end

        // 8. Far Atomics (All 10 RV64A / Zacas ops verified against golden ALU!)
        LITMUS_FAR_AMO: begin
          // Write baseline val_a to px
          do_tl_a_cluster(is6, int'(it.master_a), 3'd0, 3'd0, px, it.val_a, it.dom_id, 1'b0, 64'd0, 1'b0, rd0, ln0, dp0, em0, ok0);
          exp_old    = it.val_a;
          amo_is_cas = (it.amo_op == 4'd9);
          cas_cmp_v  = it.use_ztso ? it.val_a : (it.val_a ^ 64'h1); // test both CAS match & mismatch!
          case (it.amo_op)
            4'd0: begin amo_tl_op = 3'd2; amo_tl_param = 3'd4; end // ADD
            4'd1: begin amo_tl_op = 3'd2; amo_tl_param = 3'd0; end // MIN
            4'd2: begin amo_tl_op = 3'd2; amo_tl_param = 3'd1; end // MAX
            4'd3: begin amo_tl_op = 3'd2; amo_tl_param = 3'd2; end // MINU
            4'd4: begin amo_tl_op = 3'd2; amo_tl_param = 3'd3; end // MAXU
            4'd5: begin amo_tl_op = 3'd3; amo_tl_param = 3'd0; end // XOR
            4'd6: begin amo_tl_op = 3'd3; amo_tl_param = 3'd1; end // OR
            4'd7: begin amo_tl_op = 3'd3; amo_tl_param = 3'd2; end // AND
            4'd8: begin amo_tl_op = 3'd3; amo_tl_param = 3'd3; end // SWAP
            default: begin amo_tl_op = 3'd3; amo_tl_param = 3'd3; end // ZACAS CAS
          endcase
          exp_new = golden_far_amo(int'(it.amo_op), exp_old, it.val_b, cas_cmp_v);

          do_tl_a_cluster(is6, int'(it.master_b), amo_tl_op, amo_tl_param, px, it.val_b,
                          it.dom_id, amo_is_cas, cas_cmp_v, 1'b0, rd1, ln1, dp1, em1, ok1);
          sb.check_eq64(rd1, exp_old, "FAR_AMO_OLD", "Far AMO returned exact old word");
          do_tl_a_cluster(is6, int'(it.master_a), 3'd4, 3'd0, px, 64'd0, it.dom_id, 1'b0, 64'd0, 1'b0, rd2, ln2, dp2, em2, ok2);
          sb.check_eq64(rd2, exp_new, "FAR_AMO_NEW", "Far AMO committed exact golden ALU result");
          cov.sample_far_amo(int'(it.amo_op));
        end

        // 9. FENCE.I / SFENCE.VMA / HFENCE / PG16K 1-Cycle Atomic Barrier Broadcast
        LITMUS_FENCE_I: begin
          logic [7:0] ep1, ep2;
          // Fire 2 consecutive 1-cycle barriers on same PPN -> verify broadcast & per-PRCT epoch +1!
          for (int bstep = 0; bstep < 2; bstep++) begin
            @(negedge vif.clk_i);
            if (!is6) begin
              vif.l4_barrier_req_valid_i = 1'b1;
              vif.l4_barrier_req_kind_i  = it.barrier_kind;
              vif.l4_barrier_req_ppn_i   = px[47:12];
              vif.l4_barrier_req_pg16k_i = (it.barrier_kind == 2'd3);
              vif.l4_barrier_req_exec_i  = (it.barrier_kind == 2'd0);
            end else begin
              vif.l6_barrier_req_valid_i = 1'b1;
              vif.l6_barrier_req_kind_i  = it.barrier_kind;
              vif.l6_barrier_req_ppn_i   = px[47:12];
              vif.l6_barrier_req_pg16k_i = (it.barrier_kind == 2'd3);
              vif.l6_barrier_req_exec_i  = (it.barrier_kind == 2'd0);
            end
            @(posedge vif.clk_i);
            #1;
            if (!is6) begin
              if (bstep == 0) ep1 = vif.l4_page_inv_epoch_o;
              else            ep2 = vif.l4_page_inv_epoch_o;
              sb.check_cond(vif.l4_page_inv_bcast_valid_o && (vif.l4_page_inv_ppn_o == px[47:12]),
                            "BARRIER_4M", "4M/2B 1-cycle page_epoch barrier broadcast fired");
            end else begin
              if (bstep == 0) ep1 = vif.l6_page_inv_epoch_o;
              else            ep2 = vif.l6_page_inv_epoch_o;
              sb.check_cond(vif.l6_page_inv_bcast_valid_o && (vif.l6_page_inv_ppn_o == px[47:12]),
                            "BARRIER_6M", "6M/4B 1-cycle page_epoch barrier broadcast fired");
            end
          end
          sb.check_cond(ep2 == (ep1 + 8'd1), "BARRIER_EPOCH_INC",
                        "Consecutive barrier incremented per-PRCT page_epoch by +1");
          @(negedge vif.clk_i);
          vif.l4_barrier_req_valid_i = 1'b0;
          vif.l6_barrier_req_valid_i = 1'b0;
          @(posedge vif.clk_i);
          cov.sample_dom_barrier(int'(it.dom_id), int'(it.barrier_kind));
        end

        default: ;
      endcase
    endtask

    // -----------------------------------------------------------------------
    // Direct MoXOR-RAS Bank Helpers (5-Mode Lossless + MBIST 256b MBU + Refetch)
    // -----------------------------------------------------------------------
    task step_rb();
      bit          ar_fire, r_fire, aw_fire, w_fire, b_fire;
      logic [47:0] ar_addr, aw_addr;
      logic [1:0]  ar_burst;
      logic [63:0] w_data;

      @(negedge vif.clk_i);
      if (baxi_rb.r_active) begin
        logic [2:0] widx;
        widx = (baxi_rb.r_burst == 2'b10)
               ? 3'((int'(baxi_rb.r_base[5:3]) + baxi_rb.r_beat) & 7)
               : 3'(baxi_rb.r_beat & 7);
        vif.rb_axi_rvalid_i = 1'b1;
        vif.rb_axi_rdata_i  = mem_rb.get_word({baxi_rb.r_base[47:6], widx, 3'b000});
        vif.rb_axi_rlast_i  = (baxi_rb.r_beat == 7);
      end else begin
        vif.rb_axi_rvalid_i = 1'b0;
        vif.rb_axi_rlast_i  = 1'b0;
      end
      vif.rb_axi_bvalid_i = baxi_rb.b_pend;

      #1;
      ar_fire  = vif.rb_axi_arvalid_o && vif.rb_axi_arready_i;
      ar_addr  = vif.rb_axi_araddr_o;
      ar_burst = vif.rb_axi_arburst_o;
      r_fire   = vif.rb_axi_rvalid_i && vif.rb_axi_rready_o;
      aw_fire  = vif.rb_axi_awvalid_o && vif.rb_axi_awready_i;
      aw_addr  = vif.rb_axi_awaddr_o;
      w_fire   = vif.rb_axi_wvalid_o && vif.rb_axi_wready_i;
      w_data   = vif.rb_axi_wdata_o;
      b_fire   = vif.rb_axi_bvalid_i && vif.rb_axi_bready_o;

      @(posedge vif.clk_i);

      if (ar_fire) begin
        baxi_rb.r_active = 1'b1;
        baxi_rb.r_base   = ar_addr;
        baxi_rb.r_burst  = ar_burst;
        baxi_rb.r_beat   = 0;
      end else if (r_fire) begin
        if (baxi_rb.r_beat == 7) baxi_rb.r_active = 1'b0;
        else baxi_rb.r_beat++;
      end
      if (aw_fire) begin
        baxi_rb.w_active = 1'b1;
        baxi_rb.w_base   = aw_addr;
        baxi_rb.w_beat   = 0;
      end
      if (w_fire && baxi_rb.w_active) begin
        mem_rb.set_word({baxi_rb.w_base[47:6], 3'(baxi_rb.w_beat), 3'b000}, w_data);
        if (baxi_rb.w_beat == 7) begin
          baxi_rb.w_active = 1'b0;
          baxi_rb.b_pend   = 1'b1;
        end else begin
          baxi_rb.w_beat++;
        end
      end
      if (b_fire) baxi_rb.b_pend = 1'b0;
    endtask

    task do_rb_get(
      logic [47:0]         addr,
      logic [1:0]          dom,
      output logic [511:0] line_o,
      output logic [2:0]   enc_mode_o,
      output logic [7:0]   max_ce_o,
      output bit           healed_o,
      output bit           refetch_o,
      output bit           fastlane_o,
      output bit           ok_o
    );
      bit          a_sent, a_fire, d_fire;
      int unsigned cyc;
      uvm_report_server srv;

      srv        = uvm_report_server::get_server();
      a_sent     = 1'b0;
      line_o     = 512'd0;
      enc_mode_o = 3'd0;
      max_ce_o   = 8'd0;
      healed_o   = 1'b0;
      refetch_o  = 1'b0;
      fastlane_o = 1'b0;
      ok_o       = 1'b0;
      cyc        = 0;

      while (!ok_o && cyc < 140) begin
        @(negedge vif.clk_i);
        if (!a_sent) begin
          vif.rb_tl_a_valid_i            = 2'b01;
          vif.rb_tl_a_opcode_i[2:0]      = 3'd4; // GET
          vif.rb_tl_a_param_i[2:0]       = 3'd0;
          vif.rb_tl_a_size_i[2:0]        = 3'd3;
          vif.rb_tl_a_source_i[3:0]      = 4'd1;
          vif.rb_tl_a_addr_i[47:0]       = addr;
          vif.rb_tl_a_mask_i[7:0]        = 8'hFF;
          vif.rb_tl_a_dom_i[1:0]         = dom;
        end else begin
          vif.rb_tl_a_valid_i = 2'b00;
        end
        if (baxi_rb.r_active) begin
          logic [2:0] widx;
          widx = (baxi_rb.r_burst == 2'b10)
                 ? 3'((int'(baxi_rb.r_base[5:3]) + baxi_rb.r_beat) & 7)
                 : 3'(baxi_rb.r_beat & 7);
          vif.rb_axi_rvalid_i = 1'b1;
          vif.rb_axi_rdata_i  = mem_rb.get_word({baxi_rb.r_base[47:6], widx, 3'b000});
          vif.rb_axi_rlast_i  = (baxi_rb.r_beat == 7);
        end else begin
          vif.rb_axi_rvalid_i = 1'b0;
          vif.rb_axi_rlast_i  = 1'b0;
        end

        #1;
        a_fire = !a_sent && vif.rb_tl_a_ready_o[0];
        d_fire = a_sent && vif.rb_tl_d_valid_o;
        if (a_sent) max_ce_o = max_ce_o | vif.rb_data_subbank_ce_o;
        if (d_fire) begin
          enc_mode_o = vif.rb_tl_d_enc_mode_o;
          line_o     = vif.rb_tl_d_line_o;
        end

        begin
          bit ar_f, r_f;
          logic [47:0] ar_a;
          logic [1:0]  ar_b;
          ar_f = vif.rb_axi_arvalid_o && vif.rb_axi_arready_i;
          ar_a = vif.rb_axi_araddr_o;
          ar_b = vif.rb_axi_arburst_o;
          r_f  = vif.rb_axi_rvalid_i && vif.rb_axi_rready_o;
          @(posedge vif.clk_i);
          if (ar_f) begin
            baxi_rb.r_active = 1'b1;
            baxi_rb.r_base   = ar_a;
            baxi_rb.r_burst  = ar_b;
            baxi_rb.r_beat   = 0;
          end else if (r_f) begin
            if (baxi_rb.r_beat == 7) baxi_rb.r_active = 1'b0;
            else baxi_rb.r_beat++;
          end
        end

        #1;
        if (vif.rb_ras_mbu_healed_o)   healed_o   = 1'b1;
        if (vif.rb_ras_refetch_o)      refetch_o  = 1'b1;
        if (vif.rb_pod_fastlane_hit_o) fastlane_o = 1'b1;
        if (a_fire) a_sent = 1'b1;
        if (d_fire) ok_o   = 1'b1;
        cyc++;
      end

      @(negedge vif.clk_i);
      vif.rb_tl_a_valid_i = 2'b00;
      step_rb();
      srv.txn_total_cnt++;
      srv.txn_coh_cnt++;
    endtask

    // Build constrained-random 512-bit line targeting exact MoXOR encoding mode 0..5
    static function logic [511:0] make_moxor_line(
      int unsigned enc_mode,
      logic [63:0] t64_base,
      logic [511:0] t512_base,
      uvm_rng      rng
    );
      logic [511:0] l;
      logic [63:0]  base64;
      l = 512'd0;
      case (enc_mode)
        0: begin // ENC_ZERO_0B
          l = 512'd0;
        end
        1: begin // ENC_STAR_XOR_16B: words differ only in byte 0
          base64 = (rng.next64() & 64'hFFFF_FFFF_FFFF_FF00) | 64'hFFFF_C080_0412_0000;
          for (int k = 0; k < 8; k++) begin
            l[k*64 +: 64] = base64 ^ {56'd0, 8'((rng.next32() & 32'hFF) ^ (k * 17 + 1))};
          end
        end
        2: begin // ENC_TPL_XOR_16B: Sv48/16KB PTE [25:10] window vs T64 (spans 2 bytes so not STAR_16B)
          for (int k = 0; k < 8; k++) begin
            logic [15:0] ppn16;
            ppn16 = 16'((k * 32'h0137 + (rng.next32() & 32'h00FF)) ^ 32'h0205);
            l[k*64 +: 64] = t64_base ^ {38'd0, ppn16, 10'd0};
          end
        end
        3: begin // ENC_STAR_XOR_32B: words differ across 3 bytes [23:0], not matching T64
          base64 = (rng.next64() | 64'h1357_9BDF_0000_0000) ^ 64'h0000_0000_0000_0000;
          for (int k = 0; k < 8; k++) begin
            logic [23:0] d24;
            d24 = 24'(((k + 1) * 32'h112233) ^ (rng.next32() & 32'hFFFFFF));
            if (d24[23:16] == 8'd0) d24[23:16] = 8'(k + 1);
            if (d24[7:0]   == 8'd0) d24[7:0]   = 8'(k + 3);
            l[k*64 +: 64] = {base64[63:24], base64[23:0] ^ d24};
          end
        end
        4: begin // ENC_TPL_XOR_32B: Sparse-3W vs T512 (2 words differ across all 64 bits!)
          l = t512_base;
          l[0*64 +: 64] = t512_base[0*64 +: 64] ^ (rng.next64() | 64'h8100_0001_0000_8101);
          l[5*64 +: 64] = t512_base[5*64 +: 64] ^ (rng.next64() | 64'h4200_0002_0000_4202);
        end
        default: begin // ENC_RAW_64B: high-entropy incompressible 8x64b
          for (int k = 0; k < 8; k++) begin
            l[k*64 +: 64] = rng.next64() ^ (64'h1234_5678_9ABC_DEF0 * 64'(k + 1));
          end
        end
      endcase
      return l;
    endfunction

    // Run full MoXOR 5-Mode Lossless + Write-Once Template + 256-bit MBU Self-Healing + DBE Refetch
    task run_moxor_ras_stress(uvm_rng rng, int unsigned seed_idx);
      logic [63:0]  t64_base;
      logic [511:0] t512_base;
      logic [511:0] exp_l, got_l;
      logic [2:0]   em;
      logic [7:0]   max_ce;
      bit           healed, refetch, fastlane, ok;
      logic [1:0]   dom;
      logic [47:0]  pa;
      int unsigned  ras_sel;
      int unsigned  mode_sel;
      logic [3:0]   set_id;

      dom      = 2'(seed_idx & 3);
      t64_base = 64'h0000_0000_2000_00CF ^ {48'd0, 8'(dom), 8'd0} ^ {24'd0, 8'(dom), 32'd0};
      for (int k = 0; k < 8; k++) begin
        t512_base[k*64 +: 64] = 64'hABCD_0000_1000_0000 ^ (64'h0102_0304_0506_0708 * 64'(k + 1)) ^ {62'd0, dom};
      end

      // Flush domain epoch then install write-once T64[dom][0] & T512[dom][0]
      @(negedge vif.clk_i);
      vif.rb_dom_flush_valid_i = 1'b1;
      vif.rb_dom_flush_id_i    = dom;
      step_rb();
      @(negedge vif.clk_i);
      vif.rb_dom_flush_valid_i = 1'b0;
      vif.rb_tpl64_wr_valid_i  = 1'b1;
      vif.rb_tpl64_wr_dom_i    = dom;
      vif.rb_tpl64_wr_idx_i    = 2'd0;
      vif.rb_tpl64_wr_data_i   = t64_base;
      step_rb();

      // Verify write-once immutability rejection
      @(negedge vif.clk_i);
      vif.rb_tpl64_wr_data_i = 64'hBADB_ADBA_DBAD_BAD0;
      #1;
      sb.check_cond(vif.rb_tpl_wr_reject_o == 1'b1, "MOXOR_TPL_WRITE_ONCE",
                    "Live T64 mutation rejected by write-once guard");
      if (vif.rb_tpl_wr_reject_o) cov.sample_moxor_ras(3);
      vif.rb_tpl64_wr_valid_i = 1'b0;

      // Install T512[dom][0]
      vif.rb_tpl512_wr_valid_i = 1'b1;
      vif.rb_tpl512_wr_dom_i   = dom;
      vif.rb_tpl512_wr_idx_i   = 1'b0;
      vif.rb_tpl512_wr_data_i  = t512_base;
      step_rb();
      @(negedge vif.clk_i);
      vif.rb_tpl512_wr_valid_i = 1'b0;
      step_rb();

      // Exercise 2 randomized encodings per seed across both PERF (0) & RAS_MIRROR (1)
      for (int iter = 0; iter < 2; iter++) begin
        ras_sel  = (seed_idx + iter) & 1;
        mode_sel = (seed_idx * 2 + iter) % 6;
        set_id   = 4'((iter * 3 + (seed_idx & 7)) & 15);
        pa       = {38'h0000_0001_00 + {30'd0, 8'(seed_idx)}, set_id, 6'd0};
        exp_l    = make_moxor_line(mode_sel, t64_base, t512_base, rng);
        mem_rb.set_line(pa, exp_l);

        @(negedge vif.clk_i);
        vif.rb_ras_mode_i        = (ras_sel != 0) ? 2'b01 : 2'b00;
        vif.rb_pod_fused_en_i    = (mode_sel == 1 && ras_sel == 0);
        vif.rb_pod_home_master_i = 1'b0;

        // Cold fill + warm hit round-trip verification
        do_rb_get(pa, dom, got_l, em, max_ce, healed, refetch, fastlane, ok);
        sb.check_cond(ok, "MOXOR_FILL", "MoXOR cold fill completed");
        do_rb_get(pa, dom, got_l, em, max_ce, healed, refetch, fastlane, ok);
        if (vif.neg_ctrl_inject_moxor_corrupt) got_l = got_l ^ 512'h1;
        sb.check_cond(ok && (got_l === exp_l), "MOXOR_ROUNDTRIP",
                      $sformatf("MoXOR mode=%0d ras=%0d lossless 512b round-trip bit-exact (obs_em=%0d)",
                                mode_sel, ras_sel, em));
        if (em == 3'd0) begin
          sb.check_cond(max_ce == 8'h00, "MOXOR_ZERO_CE", "ZERO_0B hit asserted 0 Data SRAM subbank CEs");
        end
        if (mode_sel == 1 && ras_sel == 0) begin
          sb.check_cond(fastlane, "MOXOR_POD_FASTLANE", "Pod-Elastic Fused 3c fast-lane hit asserted");
        end
        cov.sample_moxor_mode(int'(em), ras_sel);
      end

      // Live MBIST 256-bit MBU Fault Injection in MoXOR-RAS Mirror Mode (alternating H0 & H1!)
      begin
        bit inject_h1;
        logic [3:0] mbu_set;
        logic [47:0] mbu_pa;
        int sub_lo;

        inject_h1 = (seed_idx & 1) != 0;
        mbu_set   = 4'd11;
        mbu_pa    = {38'h0000_0003_00 + {30'd0, 8'(seed_idx)}, mbu_set, 6'd0};
        exp_l     = make_moxor_line(2, t64_base, t512_base, rng); // 4:1 TPL_XOR_16B -> mirrored in H1!
        mem_rb.set_line(mbu_pa, exp_l);

        @(negedge vif.clk_i);
        vif.rb_ras_mode_i     = 2'b01; // POD_DCLS mirror enabled
        vif.rb_pod_fused_en_i = 1'b0;
        do_rb_get(mbu_pa, dom, got_l, em, max_ce, healed, refetch, fastlane, ok);
        sb.check_cond(ok && (got_l === exp_l), "MOXOR_RAS_PREFILL", "MoXOR-RAS mirrored fill OK");

        // Corrupt ALL 4 64-bit sub-banks (256 bits!) of H0 (0..3) or H1 (4..7) via live MBIST
        sub_lo = inject_h1 ? 4 : 0;
        for (int sb_i = sub_lo; sb_i < sub_lo + 4; sb_i++) begin
          for (int w_i = 0; w_i < 2; w_i++) begin
            logic [71:0] raw72;
            @(negedge vif.clk_i);
            vif.rb_mbist_en_i  = 1'b1;
            vif.rb_mbist_ce_i  = 1'b1;
            vif.rb_mbist_we_i  = 1'b0;
            vif.rb_mbist_sub_i = 3'(sb_i);
            vif.rb_mbist_way_i = 1'(w_i);
            vif.rb_mbist_set_i = mbu_set;
            step_rb();
            #1;
            raw72 = vif.rb_mbist_rdata_o;
            // Flip 2 bits in data -> guaranteed SECDED DBE across entire 256b half!
            raw72[63:0] = raw72[63:0] ^ 64'h0000_0000_0000_0003;
            @(negedge vif.clk_i);
            vif.rb_mbist_wdata_i = raw72;
            vif.rb_mbist_we_i    = 1'b1;
            step_rb();
          end
        end
        @(negedge vif.clk_i);
        vif.rb_mbist_en_i = 1'b0;
        vif.rb_mbist_ce_i = 1'b0;
        vif.rb_mbist_we_i = 1'b0;
        step_rb();

        // Read back corrupted line -> MUST self-heal 100% bit-exact from mirror half!
        do_rb_get(mbu_pa, dom, got_l, em, max_ce, healed, refetch, fastlane, ok);
        sb.check_cond(ok && (got_l === exp_l) && healed, "MOXOR_RAS_MBU_HEAL",
                      $sformatf("MoXOR-RAS survived 256-bit %s MBU bit-exact (healed=%0b)",
                                inject_h1 ? "H1" : "H0", healed));
        if (!inject_h1 && healed) cov.sample_moxor_ras(0); // H0_256B_MBU_HEAL
        if (inject_h1 && healed)  cov.sample_moxor_ras(1); // H1_256B_MBU_HEAL
      end

      // Clean RAW_64B SECDED DBE -> Self-Healing Miss-Refetch!
      begin
        logic [3:0]  raw_set;
        logic [47:0] raw_pa;
        logic [71:0] raw72;
        raw_set = 4'd13;
        raw_pa  = {38'h0000_0005_00 + {30'd0, 8'(seed_idx)}, raw_set, 6'd0};
        exp_l   = make_moxor_line(5, t64_base, t512_base, rng);
        mem_rb.set_line(raw_pa, exp_l);

        do_rb_get(raw_pa, dom, got_l, em, max_ce, healed, refetch, fastlane, ok);
        sb.check_cond(ok && (got_l === exp_l), "MOXOR_RAW_PREFILL", "Clean RAW_64B fill OK");

        for (int w_i = 0; w_i < 2; w_i++) begin
          @(negedge vif.clk_i);
          vif.rb_mbist_en_i  = 1'b1;
          vif.rb_mbist_ce_i  = 1'b1;
          vif.rb_mbist_we_i  = 1'b0;
          vif.rb_mbist_sub_i = 3'd0;
          vif.rb_mbist_way_i = 1'(w_i);
          vif.rb_mbist_set_i = raw_set;
          step_rb();
          #1;
          raw72 = vif.rb_mbist_rdata_o;
          raw72[63:0] = raw72[63:0] ^ 64'h0000_0000_0000_0003;
          @(negedge vif.clk_i);
          vif.rb_mbist_wdata_i = raw72;
          vif.rb_mbist_we_i    = 1'b1;
          step_rb();
        end
        @(negedge vif.clk_i);
        vif.rb_mbist_en_i = 1'b0;
        vif.rb_mbist_ce_i = 1'b0;
        vif.rb_mbist_we_i = 1'b0;
        step_rb();

        do_rb_get(raw_pa, dom, got_l, em, max_ce, healed, refetch, fastlane, ok);
        sb.check_cond(ok && refetch && (got_l === exp_l), "MOXOR_RAW_DBE_REFETCH",
                      "Clean RAW_64B SECDED DBE self-healed via miss-refetch");
        if (refetch) cov.sample_moxor_ras(2);
      end
    endtask
  endclass

  // IEEE 1800.2 UVM Sequence for Multicore Coherence Litmus + MoXOR-RAS
  class seq_multicore_coherence_litmus extends uvm_sequence #(coh_litmus_item);
    coh_litmus_driver drv;
    int unsigned      items_per_seed;

    function new(
      string            name = "seq_multicore_coherence_litmus",
      coh_litmus_driver d    = null,
      int unsigned      s    = 1,
      int unsigned      n    = 12
    );
      super.new(name, s);
      drv            = d;
      items_per_seed = n;
    endfunction

    virtual task body();
      coh_litmus_item it;
      drv.clear_and_reset();

      for (int unsigned k = 0; k < items_per_seed; k++) begin
        it = new($sformatf("coh_it_%0d_%0d", seed, k));
        it.seed_id = seed;
        it.do_randomize(m_rng);
        // Guarantee diverse systematic sweep across litmus kinds & clusters
        if (k < 9) begin
          it.litmus_kind   = 4'(k);
          it.cluster_is_6m = ((seed + k) & 1) != 0;
          if (it.cluster_is_6m) begin
            it.master_a    = 3'((seed + k) % 6);
            it.master_b    = 3'((int'(it.master_a) + 1 + (k % 5)) % 6);
            it.master_c    = 3'((int'(it.master_b) + 1) % 6);
            if (it.master_c == it.master_a) it.master_c = 3'((int'(it.master_c) + 1) % 6);
            it.target_bank = 2'((seed + k) & 3);
            it.addr_x      = coh_litmus_item::make_bank_pa(it.target_bank, (k * 3 + seed) & 15, (seed & 15) + 1);
            it.addr_y      = coh_litmus_item::make_bank_pa(2'((int'(it.target_bank) + 1) & 3), (k * 3 + 5) & 15, (seed & 15) + 2);
          end else begin
            it.master_a    = 3'((seed + k) & 3);
            it.master_b    = 3'((int'(it.master_a) + 1 + (k % 3)) & 3);
            it.master_c    = 3'((int'(it.master_b) + 1) & 3);
            if (it.master_c == it.master_a) it.master_c = 3'((int'(it.master_c) + 1) & 3);
            it.target_bank = 2'((seed + k) & 1);
            it.addr_x      = coh_litmus_item::make_bank_pa(it.target_bank, (k * 3 + seed) & 15, (seed & 15) + 1);
            it.addr_y      = coh_litmus_item::make_bank_pa(2'((int'(it.target_bank) + 1) & 1), (k * 3 + 5) & 15, (seed & 15) + 2);
          end
        end
        if (it.litmus_kind == 4'(LITMUS_FAR_AMO)) begin
          it.amo_op = 4'((seed + k) % 10);
        end
        if (it.litmus_kind == 4'(LITMUS_FENCE_I)) begin
          it.dom_id       = 2'((seed) & 3);
          it.barrier_kind = 2'((seed >> 2) & 3);
        end
        drv.execute_litmus_item(it);
      end

      // Exercise MoXOR 5-Mode Codec + Domain Isolation + Live 256-bit MBU Self-Healing
      drv.run_moxor_ras_stress(m_rng, seed);
    endtask
  endclass

endpackage : seq_multicore_coherence_litmus_pkg

`default_nettype wire
`endif // SEQ_MULTICORE_COHERENCE_LITMUS_SV_
