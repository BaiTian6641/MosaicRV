// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_l2_coh_dir.sv -- Parameterized Multi-Bank MoXOR-L2 & PRCT/SLO
// Coherence Directory Top-Level Interconnect.
//
// Features:
//   - Decoupled `NUM_MASTERS` (`1, 2, 3, 4, 6 [3-Pod], 8`, ZERO `$mod`/`$div`)
//     from power-of-2 `NUM_BANKS` (`1, 2, 4, 8`).
//   - Bijective XOR Bank Hash: `bank[k] = pa[6+k] ^ pa[12+k] ^ pa[18+k]`
//     eliminating stride-power-of-two bank conflicts across 4KB/16KB pages.
//   - Independent non-blocking TL-C channels (`E > C > B/D > A`) across banks
//     (zero TL-C channel priority inversion deadlock).
//   - Unified 1-cycle `{ppn, pg16k, page_epoch}` barrier broadcast, line-level
//     UOC invalidation, Ztso snoop export, Preview-Hint stream, and Pod-Elastic
//     3-cycle local home-bank fast-lane telemetry.
//   - Live per-bank `Coh-Sentinel` & `MoXOR-RAS` status aggregation.
//   - 100% synthesizable SV; Verilator `-Wall` & `slang-tidy` clean.
// ============================================================================

`ifndef MOSAIC_L2_COH_DIR_SV_
`define MOSAIC_L2_COH_DIR_SV_

`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*cmo_req_ready_o*"
lint_off -rule PINMISSING -file "*" -match "*bypass_poison_o*"
lint_off -rule PINMISSING -file "*" -match "*coh_inv_uoc_all_o*"
lint_off -rule PINMISSING -file "*" -match "*ztso_snoop_all_o*"
lint_off -rule PINMISSING -file "*" -match "*bank_tag_parity_err_o*"
lint_off -rule PINMISSING -file "*" -match "*bank_prct_parity_err_o*"
`verilog
`endif

`default_nettype none

`ifndef MOSAIC_L2_BANK_SV_
`include "mosaic_l2_bank.sv"
`endif

module mosaic_l2_coh_dir #(
    parameter int unsigned NUM_MASTERS             = 4,   // 1, 2, 3, 4, 6 (3-Pod), 8
    parameter int unsigned NUM_BANKS               = 4,   // Power of 2: 1, 2, 4, 8
    parameter int unsigned NUM_SETS                = 16,  // Sets per bank (power of 2)
    parameter int unsigned TAG_WAYS                = 4,
    parameter int unsigned DATA_WAYS               = 2,
    parameter int unsigned PRCT_ENTRIES            = 8,
    parameter int unsigned SLO_ENTRIES             = 8,
    parameter int unsigned NUM_DOMAINS             = 4,
    parameter int unsigned PA_W                    = 48,
    parameter int unsigned SRC_W                   = 4,
    parameter int unsigned SINK_W                  = 4,
    parameter int unsigned AXI_DATA_W              = 64,  // 64 or 128
    parameter bit          DATA_PACK_WAY_INTO_ADDR = 1'b0,
    parameter bit          ECC_EN                  = 1'b1,
    parameter bit          ICG_EN                  = 1'b1,
    parameter bit          STRICT_DOM_ISO          = 1'b1,
    parameter bit          CONST_LAT_EN            = 1'b1,
    localparam int unsigned MID_W                  = (NUM_MASTERS <= 1) ? 1 : $clog2(NUM_MASTERS),
    localparam int unsigned BANK_W                 = (NUM_BANKS <= 1) ? 1 : $clog2(NUM_BANKS),
    localparam int unsigned SET_W                  = (NUM_SETS <= 1) ? 1 : $clog2(NUM_SETS),
    localparam int unsigned DWAY_W                 = (DATA_WAYS <= 1) ? 1 : $clog2(DATA_WAYS),
    localparam int unsigned DOM_W                  = (NUM_DOMAINS <= 1) ? 1 : $clog2(NUM_DOMAINS),
    localparam int unsigned PPN_W                  = PA_W - 12,
    localparam int unsigned AXI_STRB_W             = AXI_DATA_W >> 3
) (
    input  logic                              clk_i,
    input  logic                              rst_i,
    input  logic                              test_en_i = 1'b0,

    // Runtime configuration
    input  logic [1:0]                        ras_mode_i,
    input  logic                              strict_dom_iso_i,
    input  logic                              const_lat_en_i,
    input  logic                              opt_local_tpl_en_i,
    input  logic                              pod_fused_en_i,
    input  logic [MID_W-1:0]                  pod_home_master_i,
    input  logic                              pod_mode_rebind_i,
    input  logic [MID_W-1:0]                  pod_rebind_owner_i,
    input  logic [NUM_MASTERS-1:0]            pod_rebind_old_mask_i = {NUM_MASTERS{1'b1}},

    // Wave 24 P0-17/18/22/P1-1: Physical L2 CMO (1=inval, 2=clean, 3=flush)
    input  logic                              cmo_req_valid_i = 1'b0,
    input  logic                              cmo_req_all_i   = 1'b0,
    input  logic [1:0]                        cmo_req_op_i    = 2'd0,
    input  logic [PA_W-1:0]                   cmo_req_pa_i    = {PA_W{1'b0}},
    output logic                              cmo_req_ready_o,
    input  logic [2*(PA_W-6)-1:0]             bypass_line_i = '0,
    output logic [1:0]                        bypass_poison_o,

    // Domain-private immutable template broadcast install & flush
    input  logic                              tpl64_wr_valid_i,
    input  logic [DOM_W-1:0]                  tpl64_wr_dom_i,
    input  logic [1:0]                        tpl64_wr_idx_i,
    input  logic [63:0]                       tpl64_wr_data_i,
    input  logic                              tpl512_wr_valid_i,
    input  logic [DOM_W-1:0]                  tpl512_wr_dom_i,
    input  logic                              tpl512_wr_idx_i,
    input  logic [511:0]                      tpl512_wr_data_i,
    input  logic                              dom_flush_valid_i,
    input  logic [DOM_W-1:0]                  dom_flush_id_i,
    output logic                              tpl_wr_reject_o,

    // 1-cycle atomic barrier / page-epoch broadcast
    input  logic                              barrier_req_valid_i,
    input  logic [1:0]                        barrier_req_kind_i,
    input  logic [PPN_W-1:0]                  barrier_req_ppn_i,
    input  logic                              barrier_req_pg16k_i,
    input  logic                              barrier_req_exec_i,
    output logic                              page_inv_bcast_valid_o,
    output logic [PPN_W-1:0]                  page_inv_ppn_o,
    output logic                              page_inv_pg16k_o,
    output logic [7:0]                        page_inv_epoch_o,

    // Precise line-level UOC invalidation & Preview-Hint export
    output logic                              coh_inv_uoc_valid_o,
    output logic                              coh_inv_uoc_all_o,
    output logic [PA_W-1:0]                   coh_inv_uoc_pa_o,
    output logic                              preview_hint_valid_o,
    output logic [PA_W-1:0]                   preview_hint_pa_o,
    output logic [DOM_W-1:0]                  preview_hint_dom_o,

    // Ztso snoop sideband per master
    output logic [NUM_MASTERS-1:0]            ztso_snoop_valid_o,
    output logic [NUM_MASTERS-1:0]            ztso_snoop_all_o,
    output logic [NUM_MASTERS*PA_W-1:0]       ztso_snoop_pa_o,
    input  logic [NUM_MASTERS-1:0]            ztso_snoop_busy_i,

    // ------------------------------------ TileLink 1.8.1 TL-C Master Ports
    // Channel A (NUM_MASTERS inputs)
    input  logic [NUM_MASTERS-1:0]            tl_a_valid_i,
    output logic [NUM_MASTERS-1:0]            tl_a_ready_o,
    input  logic [NUM_MASTERS*3-1:0]          tl_a_opcode_i,
    input  logic [NUM_MASTERS-1:0]            tl_a_dirty_wb_i = '0,
    input  logic [NUM_MASTERS-1:0]            tl_a_deny_dirty_wb_i = '0,
    input  logic [NUM_MASTERS*3-1:0]          tl_a_param_i,
    input  logic [NUM_MASTERS*3-1:0]          tl_a_size_i,
    input  logic [NUM_MASTERS*SRC_W-1:0]      tl_a_source_i,
    input  logic [NUM_MASTERS*PA_W-1:0]       tl_a_addr_i,
    input  logic [NUM_MASTERS*8-1:0]          tl_a_mask_i,
    input  logic [NUM_MASTERS*64-1:0]         tl_a_data_i,
    input  logic [NUM_MASTERS*DOM_W-1:0]      tl_a_dom_i,
    input  logic [NUM_MASTERS-1:0]            tl_a_pg16k_i,
    input  logic [NUM_MASTERS-1:0]            tl_a_cas_i,
    input  logic [NUM_MASTERS*64-1:0]         tl_a_cas_cmp_i,

    // Channel B (NUM_MASTERS outputs)
    output logic [NUM_MASTERS-1:0]            tl_b_valid_o,
    input  logic [NUM_MASTERS-1:0]            tl_b_ready_i,
    output logic [NUM_MASTERS*3-1:0]          tl_b_opcode_o,
    output logic [NUM_MASTERS*2-1:0]          tl_b_param_o,
    output logic [NUM_MASTERS*3-1:0]          tl_b_size_o,
    output logic [NUM_MASTERS*SRC_W-1:0]      tl_b_source_o,
    output logic [NUM_MASTERS*PA_W-1:0]       tl_b_addr_o,

    // Channel C (NUM_MASTERS inputs)
    input  logic [NUM_MASTERS-1:0]            tl_c_valid_i,
    output logic [NUM_MASTERS-1:0]            tl_c_ready_o,
    input  logic [NUM_MASTERS*3-1:0]          tl_c_opcode_i,
    input  logic [NUM_MASTERS*3-1:0]          tl_c_param_i,
    input  logic [NUM_MASTERS*3-1:0]          tl_c_size_i,
    input  logic [NUM_MASTERS*SRC_W-1:0]      tl_c_source_i,
    input  logic [NUM_MASTERS*PA_W-1:0]       tl_c_addr_i,
    input  logic [NUM_MASTERS*512-1:0]        tl_c_line_i,
    input  logic [NUM_MASTERS*DOM_W-1:0]      tl_c_dom_i,

    // Channel D (NUM_MASTERS outputs)
    output logic [NUM_MASTERS-1:0]            tl_d_valid_o,
    input  logic [NUM_MASTERS-1:0]            tl_d_ready_i,
    output logic [NUM_MASTERS*3-1:0]          tl_d_opcode_o,
    output logic [NUM_MASTERS*2-1:0]          tl_d_param_o,
    output logic [NUM_MASTERS*3-1:0]          tl_d_size_o,
    output logic [NUM_MASTERS*SRC_W-1:0]      tl_d_source_o,
    output logic [NUM_MASTERS*SINK_W-1:0]     tl_d_sink_o,
    output logic [NUM_MASTERS*512-1:0]        tl_d_line_o,
    output logic [NUM_MASTERS*64-1:0]         tl_d_data_o,
    output logic [NUM_MASTERS*4-1:0]          tl_d_link_beats_o,
    output logic [NUM_MASTERS*3-1:0]          tl_d_enc_mode_o,
    output logic [NUM_MASTERS-1:0]            tl_d_denied_o,
    output logic [NUM_MASTERS-1:0]            tl_d_corrupt_o,

    // Channel E (NUM_MASTERS inputs)
    input  logic [NUM_MASTERS-1:0]            tl_e_valid_i,
    output logic [NUM_MASTERS-1:0]            tl_e_ready_o,
    input  logic [NUM_MASTERS*SINK_W-1:0]     tl_e_sink_i,

    // ------------------------------- Per-Bank Downstream AXI4 Master Ports
    output logic [NUM_BANKS-1:0]              axi_arvalid_o,
    input  logic [NUM_BANKS-1:0]              axi_arready_i,
    output logic [NUM_BANKS*PA_W-1:0]         axi_araddr_o,
    output logic [NUM_BANKS*8-1:0]            axi_arlen_o,
    output logic [NUM_BANKS*3-1:0]            axi_arsize_o,
    output logic [NUM_BANKS*2-1:0]            axi_arburst_o,
    input  logic [NUM_BANKS-1:0]              axi_rvalid_i,
    output logic [NUM_BANKS-1:0]              axi_rready_o,
    input  logic [NUM_BANKS*AXI_DATA_W-1:0]   axi_rdata_i,
    input  logic [NUM_BANKS*2-1:0]            axi_rresp_i,
    input  logic [NUM_BANKS-1:0]              axi_rlast_i,

    output logic [NUM_BANKS-1:0]              axi_awvalid_o,
    input  logic [NUM_BANKS-1:0]              axi_awready_i,
    output logic [NUM_BANKS*PA_W-1:0]         axi_awaddr_o,
    output logic [NUM_BANKS*8-1:0]            axi_awlen_o,
    output logic [NUM_BANKS*3-1:0]            axi_awsize_o,
    output logic [NUM_BANKS*2-1:0]            axi_awburst_o,
    output logic [NUM_BANKS-1:0]              axi_wvalid_o,
    input  logic [NUM_BANKS-1:0]              axi_wready_i,
    output logic [NUM_BANKS*AXI_DATA_W-1:0]   axi_wdata_o,
    output logic [NUM_BANKS*AXI_STRB_W-1:0]   axi_wstrb_o,
    output logic [NUM_BANKS-1:0]              axi_wlast_o,
    input  logic [NUM_BANKS-1:0]              axi_bvalid_i,
    output logic [NUM_BANKS-1:0]              axi_bready_o,
    input  logic [NUM_BANKS*2-1:0]            axi_bresp_i,

    // ------------------------------- Aggregated RAS, Fast-Lane & Sentinel Taps
    output logic [NUM_BANKS-1:0]              bank_fastlane_hit_o,
    output logic [NUM_BANKS-1:0]              bank_ras_healed_o,
    output logic [NUM_BANKS-1:0]              bank_ras_refetch_o,
    output logic [NUM_BANKS-1:0]              bank_ras_uncorr_o,
    output logic [NUM_BANKS-1:0]              bank_sentinel_swmr_ok_o,
    output logic [NUM_BANKS-1:0]              bank_sentinel_dom_ok_o,
    output logic [NUM_BANKS-1:0]              bank_sentinel_mshr_act_o,
    output logic [NUM_BANKS-1:0]              bank_tag_parity_err_o,
    output logic [NUM_BANKS-1:0]              bank_prct_parity_err_o,
    input  logic [NUM_BANKS*2-1:0]            bank_par_inj_err_i = {(NUM_BANKS*2){1'b0}},
    output logic [31:0]                       total_hits_o,
    output logic [31:0]                       total_misses_o,
    output logic [31:0]                       total_probes_o,
    output logic [31:0]                       total_zero_hits_o,
    output logic [31:0]                       total_comp_16b_o,
    output logic [31:0]                       total_comp_32b_o,
    output logic [31:0]                       total_fastlane_hits_o
`ifdef MOSAIC_L2_CLUSTER_AUDIT_PORTS
    ,
    input  logic                              mbist_en_i    = 1'b0,
    input  logic [BANK_W-1:0]                 mbist_bank_i  = {BANK_W{1'b0}},
    input  logic                              mbist_ce_i    = 1'b0,
    input  logic                              mbist_we_i    = 1'b0,
    input  logic [2:0]                        mbist_sub_i   = 3'd0,
    input  logic [DWAY_W-1:0]                 mbist_way_i   = {DWAY_W{1'b0}},
    input  logic [SET_W-1:0]                  mbist_set_i   = {SET_W{1'b0}},
    input  logic [71:0]                       mbist_wdata_i = 72'd0,
    output logic [71:0]                       mbist_rdata_o,
    output logic [NUM_BANKS*8-1:0]            bank_data_subbank_ce_o
`endif
`ifdef FORMAL_QUARANTINE_OBS
    ,
    output logic [NUM_BANKS-1:0]              f_bank_poison_valid_o,
    output logic [NUM_BANKS-1:0]              f_bank_poison_all_o,
    output logic [NUM_BANKS*(PA_W-6)-1:0]     f_bank_poison_addr_o,
    output logic [NUM_BANKS-1:0]              f_bank_custody_fail_o,
    output logic [NUM_BANKS*(PA_W-6)-1:0]     f_bank_failed_line_o
`endif
);

  // -------------------------------------------------------------------------
  // Bijective XOR Bank Hash: bank[k] = pa[6+k] ^ pa[12+k] ^ pa[18+k]
  // -------------------------------------------------------------------------
  function automatic logic [BANK_W-1:0] xor_bank_hash(input logic [PA_W-1:0] pa);
    logic [BANK_W-1:0] h;
    begin
      h = {BANK_W{1'b0}};
      if (NUM_BANKS > 1) begin
        for (int unsigned k = 0; k < BANK_W; k = k + 1) begin
          logic b6;
          logic b12;
          logic b18;
          b6  = ((6  + k) < PA_W) ? pa[6  + k] : 1'b0;
          b12 = ((12 + k) < PA_W) ? pa[12 + k] : 1'b0;
          b18 = ((18 + k) < PA_W) ? pa[18 + k] : 1'b0;
          h[k] = b6 ^ b12 ^ b18;
        end
      end
      xor_bank_hash = h;
    end
  endfunction

  // Per-bank interconnect signals
  logic [NUM_MASTERS-1:0] b_a_valid_c    [0:NUM_BANKS-1];
  logic [NUM_MASTERS-1:0] b_a_ready_c    [0:NUM_BANKS-1];
  logic [NUM_MASTERS-1:0] b_c_valid_c    [0:NUM_BANKS-1];
  logic [NUM_MASTERS-1:0] b_c_ready_c    [0:NUM_BANKS-1];
  logic [NUM_MASTERS-1:0] b_e_valid_c    [0:NUM_BANKS-1];
  /* verilator lint_off UNUSEDSIGNAL */
  logic [NUM_MASTERS-1:0] b_e_ready_c    [0:NUM_BANKS-1];
  /* verilator lint_on UNUSEDSIGNAL */

  logic [NUM_BANKS-1:0]   b_b_valid_c;
  logic [NUM_BANKS-1:0]   b_b_ready_c;
  logic [MID_W-1:0]       b_b_master_c   [0:NUM_BANKS-1];
  logic [2:0]             b_b_opcode_c   [0:NUM_BANKS-1];
  logic [1:0]             b_b_param_c    [0:NUM_BANKS-1];
  logic [2:0]             b_b_size_c     [0:NUM_BANKS-1];
  logic [SRC_W-1:0]       b_b_source_c   [0:NUM_BANKS-1];
  logic [PA_W-1:0]        b_b_addr_c     [0:NUM_BANKS-1];

  logic [NUM_BANKS-1:0]   b_d_valid_c;
  logic [NUM_BANKS-1:0]   b_d_ready_c;
  logic [MID_W-1:0]       b_d_master_c   [0:NUM_BANKS-1];
  logic [2:0]             b_d_opcode_c   [0:NUM_BANKS-1];
  logic [1:0]             b_d_param_c    [0:NUM_BANKS-1];
  logic [2:0]             b_d_size_c     [0:NUM_BANKS-1];
  logic [SRC_W-1:0]       b_d_source_c   [0:NUM_BANKS-1];
  logic [SINK_W-1:0]      b_d_sink_c     [0:NUM_BANKS-1];
  logic [511:0]           b_d_line_c     [0:NUM_BANKS-1];
  logic [63:0]            b_d_data_c     [0:NUM_BANKS-1];
  logic [3:0]             b_d_beats_c    [0:NUM_BANKS-1];
  logic [2:0]             b_d_enc_mode_c [0:NUM_BANKS-1];
  logic [NUM_BANKS-1:0]   b_d_denied_c;
  logic [NUM_BANKS-1:0]   b_d_corrupt_c;

  logic [NUM_BANKS-1:0]   b_tpl_rej_c;
  logic [NUM_BANKS-1:0]   b_pinv_v_c;
  logic [PPN_W-1:0]       b_pinv_ppn_c   [0:NUM_BANKS-1];
  logic [NUM_BANKS-1:0]   b_pinv_pg16k_c;
  logic [7:0]             b_pinv_ep_c    [0:NUM_BANKS-1];
  logic [NUM_BANKS-1:0]   b_uoc_v_c;
  logic [PA_W-1:0]        b_uoc_pa_c     [0:NUM_BANKS-1];
  logic [NUM_BANKS-1:0]   b_ph_v_c;
  logic [PA_W-1:0]        b_ph_pa_c      [0:NUM_BANKS-1];
  logic [DOM_W-1:0]       b_ph_dom_c     [0:NUM_BANKS-1];
  logic [NUM_BANKS-1:0]   b_ztso_v_c;
  logic [MID_W-1:0]       b_ztso_mid_c   [0:NUM_BANKS-1];
  logic [PA_W-1:0]        b_ztso_pa_c    [0:NUM_BANKS-1];

  logic [31:0]            b_hits_c       [0:NUM_BANKS-1];
  logic [31:0]            b_misses_c     [0:NUM_BANKS-1];
  logic [31:0]            b_probes_c     [0:NUM_BANKS-1];
  logic [31:0]            b_zero_c       [0:NUM_BANKS-1];
  logic [31:0]            b_c16_c        [0:NUM_BANKS-1];
  logic [31:0]            b_c32_c        [0:NUM_BANKS-1];
  logic [31:0]            b_fl_c         [0:NUM_BANKS-1];

  // Channel A / C / E master-to-bank forward routing via bijective XOR bank hash
  always_comb begin : comb_ace_fwd_valid
    for (int unsigned b = 0; b < NUM_BANKS; b = b + 1) begin
      b_a_valid_c[b] = {NUM_MASTERS{1'b0}};
      b_c_valid_c[b] = {NUM_MASTERS{1'b0}};
      b_e_valid_c[b] = {NUM_MASTERS{1'b0}};
    end

    for (int unsigned m = 0; m < NUM_MASTERS; m = m + 1) begin
      logic [BANK_W-1:0] a_bank;
      logic [BANK_W-1:0] c_bank;
      logic [BANK_W-1:0] e_bank;

      a_bank = xor_bank_hash(tl_a_addr_i[m*PA_W +: PA_W]);
      c_bank = xor_bank_hash(tl_c_addr_i[m*PA_W +: PA_W]);
      e_bank = (NUM_BANKS > 1) ? tl_e_sink_i[m*SINK_W +: BANK_W] : {BANK_W{1'b0}};

      for (int unsigned b = 0; b < NUM_BANKS; b = b + 1) begin
        if (a_bank == BANK_W'(b)) b_a_valid_c[b][m] = tl_a_valid_i[m];
        if (c_bank == BANK_W'(b)) b_c_valid_c[b][m] = tl_c_valid_i[m];
        if (e_bank == BANK_W'(b)) b_e_valid_c[b][m] = tl_e_valid_i[m];
      end
    end
  end

  // Channel A / C / E bank-to-master backward ready routing (separate block, zero false loop)
  always_comb begin : comb_ace_bwd_ready
    tl_a_ready_o = {NUM_MASTERS{1'b0}};
    tl_c_ready_o = {NUM_MASTERS{1'b0}};
    tl_e_ready_o = {NUM_MASTERS{1'b1}};

    for (int unsigned m = 0; m < NUM_MASTERS; m = m + 1) begin
      logic [BANK_W-1:0] a_bank;
      logic [BANK_W-1:0] c_bank;

      a_bank = xor_bank_hash(tl_a_addr_i[m*PA_W +: PA_W]);
      c_bank = xor_bank_hash(tl_c_addr_i[m*PA_W +: PA_W]);

      for (int unsigned b = 0; b < NUM_BANKS; b = b + 1) begin
        if ((a_bank == BANK_W'(b)) && b_a_ready_c[b][m]) tl_a_ready_o[m] = 1'b1;
        if ((c_bank == BANK_W'(b)) && b_c_ready_c[b][m]) tl_c_ready_o[m] = 1'b1;
      end
    end
  end

  logic [71:0] b_mbist_rd_c [0:NUM_BANKS-1];
  logic [7:0]  b_sub_ce_c   [0:NUM_BANKS-1];

  // Wave 24 P0-17/18/22/P1-1: Multi-Bank Physical L2 CMO Routing
  logic [NUM_BANKS-1:0] b_cmo_valid_c;
  logic [NUM_BANKS-1:0] b_cmo_ready_c;
  logic [NUM_BANKS-1:0] cmo_all_done_q;
  logic [BANK_W-1:0]    cmo_target_bk_c;

  assign cmo_target_bk_c = xor_bank_hash(cmo_req_pa_i);

  // A second failed line may poison a whole bank. Only that bank's
  // verdict applies, even when NC and SBA are targeting different lines.
  logic [1:0] b_bypass_poison_c [0:NUM_BANKS-1];
  for (genvar q = 0; q < 2; q++) begin : g_bypass_route
    wire [BANK_W-1:0] target = xor_bank_hash({bypass_line_i[q*(PA_W-6) +: PA_W-6], 6'd0});
    assign bypass_poison_o[q] = b_bypass_poison_c[target][q];
  end

  always_comb begin : comb_cmo_route
    b_cmo_valid_c   = {NUM_BANKS{1'b0}};
    cmo_req_ready_o = 1'b0;
    if (cmo_req_all_i) begin
      for (int unsigned b = 0; b < NUM_BANKS; b = b + 1) begin
        b_cmo_valid_c[b] = cmo_req_valid_i && !cmo_all_done_q[b];
      end
      cmo_req_ready_o = &(cmo_all_done_q | b_cmo_ready_c);
    end else begin
      b_cmo_valid_c[cmo_target_bk_c] = cmo_req_valid_i;
      cmo_req_ready_o                = b_cmo_ready_c[cmo_target_bk_c];
    end
  end

  always_ff @(posedge clk_i) begin : ff_cmo_all_track
    if (rst_i) begin
      cmo_all_done_q <= {NUM_BANKS{1'b0}};
    end else if (!cmo_req_valid_i || !cmo_req_all_i || cmo_req_ready_o) begin
      cmo_all_done_q <= {NUM_BANKS{1'b0}};
    end else begin
      cmo_all_done_q <= cmo_all_done_q | (b_cmo_valid_c & b_cmo_ready_c);
    end
  end

  // Instantiate NUM_BANKS independent MoXOR-L2 Banks
  for (genvar bk = 0; bk < NUM_BANKS; bk = bk + 1) begin : g_l2_bank
    /* verilator lint_off UNUSEDSIGNAL */
    logic [15:0] bk_lver_c;
    /* verilator lint_on UNUSEDSIGNAL */
    logic        bk_mb_en_c;
`ifdef MOSAIC_L2_CLUSTER_AUDIT_PORTS
    assign bk_mb_en_c = mbist_en_i && (mbist_bank_i == BANK_W'(bk));
`else
    assign bk_mb_en_c = 1'b0;
`endif

    mosaic_l2_bank #(
        .NUM_MASTERS             (NUM_MASTERS),
        .NUM_SETS                (NUM_SETS),
        .TAG_WAYS                (TAG_WAYS),
        .DATA_WAYS               (DATA_WAYS),
        .PRCT_ENTRIES            (PRCT_ENTRIES),
        .SLO_ENTRIES             (SLO_ENTRIES),
        .NUM_DOMAINS             (NUM_DOMAINS),
        .PA_W                    (PA_W),
        .SRC_W                   (SRC_W),
        .SINK_W                  (SINK_W),
        .AXI_DATA_W              (AXI_DATA_W),
        .BANK_ID                 (bk),
        .NUM_BANKS               (NUM_BANKS),
        .DATA_PACK_WAY_INTO_ADDR (DATA_PACK_WAY_INTO_ADDR),
        .ECC_EN                  (ECC_EN),
        .ICG_EN                  (ICG_EN),
        .STRICT_DOM_ISO          (STRICT_DOM_ISO),
        .CONST_LAT_EN            (CONST_LAT_EN)
    ) i_l2_bank (
        .clk_i                  (clk_i),
        .rst_i                  (rst_i),
        .test_en_i              (test_en_i),
        .ras_mode_i             (ras_mode_i),
        .strict_dom_iso_i       (strict_dom_iso_i),
        .const_lat_en_i         (const_lat_en_i),
        .opt_local_tpl_en_i     (opt_local_tpl_en_i),
        .pod_fused_en_i         (pod_fused_en_i),
        .pod_home_master_i      (pod_home_master_i),
        .pod_mode_rebind_i      (pod_mode_rebind_i),
        .pod_rebind_owner_i     (pod_rebind_owner_i),
        .pod_rebind_old_mask_i  (pod_rebind_old_mask_i),
        .cmo_req_valid_i        (b_cmo_valid_c[bk]),
        .cmo_req_all_i          (cmo_req_all_i),
        .cmo_req_op_i           (cmo_req_op_i),
        .cmo_req_pa_i           (cmo_req_pa_i),
        .cmo_req_ready_o        (b_cmo_ready_c[bk]),
        .bypass_line_i          (bypass_line_i),
        .bypass_poison_o        (b_bypass_poison_c[bk]),
        .tpl64_wr_valid_i       (tpl64_wr_valid_i),
        .tpl64_wr_dom_i         (tpl64_wr_dom_i),
        .tpl64_wr_idx_i         (tpl64_wr_idx_i),
        .tpl64_wr_data_i        (tpl64_wr_data_i),
        .tpl512_wr_valid_i      (tpl512_wr_valid_i),
        .tpl512_wr_dom_i        (tpl512_wr_dom_i),
        .tpl512_wr_idx_i        (tpl512_wr_idx_i),
        .tpl512_wr_data_i       (tpl512_wr_data_i),
        .dom_flush_valid_i      (dom_flush_valid_i),
        .dom_flush_id_i         (dom_flush_id_i),
        .tpl_wr_reject_o        (b_tpl_rej_c[bk]),
        .barrier_req_valid_i    (barrier_req_valid_i),
        .barrier_req_kind_i     (barrier_req_kind_i),
        .barrier_req_ppn_i      (barrier_req_ppn_i),
        .barrier_req_pg16k_i    (barrier_req_pg16k_i),
        .barrier_req_exec_i     (barrier_req_exec_i),
        .page_inv_bcast_valid_o (b_pinv_v_c[bk]),
        .page_inv_ppn_o         (b_pinv_ppn_c[bk]),
        .page_inv_pg16k_o       (b_pinv_pg16k_c[bk]),
        .page_inv_epoch_o       (b_pinv_ep_c[bk]),
        .coh_inv_uoc_valid_o    (b_uoc_v_c[bk]),
        .coh_inv_uoc_pa_o       (b_uoc_pa_c[bk]),
        .preview_hint_valid_o   (b_ph_v_c[bk]),
        .preview_hint_pa_o      (b_ph_pa_c[bk]),
        .preview_hint_dom_o     (b_ph_dom_c[bk]),
        .ztso_snoop_valid_o     (b_ztso_v_c[bk]),
        .ztso_snoop_master_o    (b_ztso_mid_c[bk]),
        .ztso_snoop_pa_o        (b_ztso_pa_c[bk]),
        .ztso_snoop_busy_i      (ztso_snoop_busy_i),
        .tl_a_valid_i           (b_a_valid_c[bk]),
        .tl_a_ready_o           (b_a_ready_c[bk]),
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
        .tl_b_valid_o           (b_b_valid_c[bk]),
        .tl_b_ready_i           (b_b_ready_c[bk]),
        .tl_b_master_o          (b_b_master_c[bk]),
        .tl_b_opcode_o          (b_b_opcode_c[bk]),
        .tl_b_param_o           (b_b_param_c[bk]),
        .tl_b_size_o            (b_b_size_c[bk]),
        .tl_b_source_o          (b_b_source_c[bk]),
        .tl_b_addr_o            (b_b_addr_c[bk]),
        .tl_c_valid_i           (b_c_valid_c[bk]),
        .tl_c_ready_o           (b_c_ready_c[bk]),
        .tl_c_opcode_i          (tl_c_opcode_i),
        .tl_c_param_i           (tl_c_param_i),
        .tl_c_size_i            (tl_c_size_i),
        .tl_c_source_i          (tl_c_source_i),
        .tl_c_addr_i            (tl_c_addr_i),
        .tl_c_line_i            (tl_c_line_i),
        .tl_c_dom_i             (tl_c_dom_i),
        .tl_d_valid_o           (b_d_valid_c[bk]),
        .tl_d_ready_i           (b_d_ready_c[bk]),
        .tl_d_master_o          (b_d_master_c[bk]),
        .tl_d_opcode_o          (b_d_opcode_c[bk]),
        .tl_d_param_o           (b_d_param_c[bk]),
        .tl_d_size_o            (b_d_size_c[bk]),
        .tl_d_source_o          (b_d_source_c[bk]),
        .tl_d_sink_o            (b_d_sink_c[bk]),
        .tl_d_line_o            (b_d_line_c[bk]),
        .tl_d_data_o            (b_d_data_c[bk]),
        .tl_d_link_beats_o      (b_d_beats_c[bk]),
        .tl_d_enc_mode_o        (b_d_enc_mode_c[bk]),
        .tl_d_denied_o          (b_d_denied_c[bk]),
        .tl_d_corrupt_o         (b_d_corrupt_c[bk]),
        .tl_e_valid_i           (b_e_valid_c[bk]),
        .tl_e_ready_o           (b_e_ready_c[bk]),
        .tl_e_sink_i            (tl_e_sink_i),
        .axi_arvalid_o          (axi_arvalid_o[bk]),
        .axi_arready_i          (axi_arready_i[bk]),
        .axi_araddr_o           (axi_araddr_o[bk*PA_W +: PA_W]),
        .axi_arlen_o            (axi_arlen_o[bk*8 +: 8]),
        .axi_arsize_o           (axi_arsize_o[bk*3 +: 3]),
        .axi_arburst_o          (axi_arburst_o[bk*2 +: 2]),
        .axi_rvalid_i           (axi_rvalid_i[bk]),
        .axi_rready_o           (axi_rready_o[bk]),
        .axi_rdata_i            (axi_rdata_i[bk*AXI_DATA_W +: AXI_DATA_W]),
        .axi_rresp_i            (axi_rresp_i[bk*2 +: 2]),
        .axi_rlast_i            (axi_rlast_i[bk]),
        .axi_awvalid_o          (axi_awvalid_o[bk]),
        .axi_awready_i          (axi_awready_i[bk]),
        .axi_awaddr_o           (axi_awaddr_o[bk*PA_W +: PA_W]),
        .axi_awlen_o            (axi_awlen_o[bk*8 +: 8]),
        .axi_awsize_o           (axi_awsize_o[bk*3 +: 3]),
        .axi_awburst_o          (axi_awburst_o[bk*2 +: 2]),
        .axi_wvalid_o           (axi_wvalid_o[bk]),
        .axi_wready_i           (axi_wready_i[bk]),
        .axi_wdata_o            (axi_wdata_o[bk*AXI_DATA_W +: AXI_DATA_W]),
        .axi_wstrb_o            (axi_wstrb_o[bk*AXI_STRB_W +: AXI_STRB_W]),
        .axi_wlast_o            (axi_wlast_o[bk]),
        .axi_bvalid_i           (axi_bvalid_i[bk]),
        .axi_bready_o           (axi_bready_o[bk]),
        .axi_bresp_i            (axi_bresp_i[bk*2 +: 2]),
`ifdef MOSAIC_L2_CLUSTER_AUDIT_PORTS
        .mbist_en_i             (bk_mb_en_c),
        .mbist_ce_i             (mbist_ce_i),
        .mbist_we_i             (mbist_we_i),
        .mbist_sub_i            (mbist_sub_i),
        .mbist_way_i            (mbist_way_i),
        .mbist_set_i            (mbist_set_i),
        .mbist_wdata_i          (mbist_wdata_i),
`else
        .mbist_en_i             (bk_mb_en_c),
        .mbist_ce_i             (1'b0),
        .mbist_we_i             (1'b0),
        .mbist_sub_i            (3'd0),
        .mbist_way_i            ('0),
        .mbist_set_i            ('0),
        .mbist_wdata_i          (72'd0),
`endif
        .mbist_rdata_o          (b_mbist_rd_c[bk]),
        .pod_fastlane_hit_o     (bank_fastlane_hit_o[bk]),
        .data_subbank_ce_o      (b_sub_ce_c[bk]),
        .ras_mbu_healed_o       (bank_ras_healed_o[bk]),
        .ras_refetch_o          (bank_ras_refetch_o[bk]),
        .ras_uncorr_fault_o     (bank_ras_uncorr_o[bk]),
        .sentinel_swmr_ok_o     (bank_sentinel_swmr_ok_o[bk]),
        .sentinel_dom_ok_o      (bank_sentinel_dom_ok_o[bk]),
        .sentinel_mshr_active_o     (bank_sentinel_mshr_act_o[bk]),
        .sentinel_line_ver_o        (bk_lver_c),
        .sentinel_tag_parity_err_o  (bank_tag_parity_err_o[bk]),
        .sentinel_prct_parity_err_o (bank_prct_parity_err_o[bk]),
        .par_inj_err_i              (bank_par_inj_err_i[bk*2 +: 2]),
        .stat_hits_o                (b_hits_c[bk]),
        .stat_misses_o          (b_misses_c[bk]),
        .stat_probes_o          (b_probes_c[bk]),
        .stat_zero_hits_o       (b_zero_c[bk]),
        .stat_comp_16b_o        (b_c16_c[bk]),
        .stat_comp_32b_o        (b_c32_c[bk]),
        .stat_fastlane_hits_o   (b_fl_c[bk])
`ifdef FORMAL_QUARANTINE_OBS
        ,
        .f_wb_poison_valid_o    (f_bank_poison_valid_o[bk]),
        .f_wb_poison_all_o      (f_bank_poison_all_o[bk]),
        .f_wb_poison_addr_o     (f_bank_poison_addr_o[bk*(PA_W-6) +: (PA_W-6)]),
        .f_custody_fail_o       (f_bank_custody_fail_o[bk]),
        .f_failed_line_o        (f_bank_failed_line_o[bk*(PA_W-6) +: (PA_W-6)])
`endif
    );
  end

  // -------------------------------------------------------------------------
  // Bank-to-Master Routing for Channel B (Probes), Channel D (Responses), Ztso
  // Per-master rotating priority across power-of-2 NUM_BANKS (0 $mod/$div).
  // -------------------------------------------------------------------------
  logic [BANK_W-1:0] rr_b_q [0:NUM_MASTERS-1];
  logic [BANK_W-1:0] rr_d_q [0:NUM_MASTERS-1];

  always_ff @(posedge clk_i) begin : ff_bd_rr
    if (rst_i) begin
      for (int unsigned m = 0; m < NUM_MASTERS; m = m + 1) begin
        rr_b_q[m] <= {BANK_W{1'b0}};
        rr_d_q[m] <= {BANK_W{1'b0}};
      end
    end else begin
      for (int unsigned m = 0; m < NUM_MASTERS; m = m + 1) begin
        if (tl_b_valid_o[m] && tl_b_ready_i[m]) begin
          rr_b_q[m] <= rr_b_q[m] + {{(BANK_W-1){1'b0}}, 1'b1};
        end
        if (tl_d_valid_o[m] && tl_d_ready_i[m]) begin
          rr_d_q[m] <= rr_d_q[m] + {{(BANK_W-1){1'b0}}, 1'b1};
        end
      end
    end
  end

  always_comb begin : comb_bd_route
    tl_b_valid_o      = {NUM_MASTERS{1'b0}};
    tl_b_opcode_o     = {(NUM_MASTERS*3){1'b0}};
    tl_b_param_o      = {(NUM_MASTERS*2){1'b0}};
    tl_b_size_o       = {(NUM_MASTERS*3){1'b0}};
    tl_b_source_o     = {(NUM_MASTERS*SRC_W){1'b0}};
    tl_b_addr_o       = {(NUM_MASTERS*PA_W){1'b0}};
    b_b_ready_c       = {NUM_BANKS{1'b0}};

    tl_d_valid_o      = {NUM_MASTERS{1'b0}};
    tl_d_opcode_o     = {(NUM_MASTERS*3){1'b0}};
    tl_d_param_o      = {(NUM_MASTERS*2){1'b0}};
    tl_d_size_o       = {(NUM_MASTERS*3){1'b0}};
    tl_d_source_o     = {(NUM_MASTERS*SRC_W){1'b0}};
    tl_d_sink_o       = {(NUM_MASTERS*SINK_W){1'b0}};
    tl_d_line_o       = {(NUM_MASTERS*512){1'b0}};
    tl_d_data_o       = {(NUM_MASTERS*64){1'b0}};
    tl_d_link_beats_o = {(NUM_MASTERS*4){1'b0}};
    tl_d_enc_mode_o   = {(NUM_MASTERS*3){1'b0}};
    tl_d_denied_o     = {NUM_MASTERS{1'b0}};
    tl_d_corrupt_o    = {NUM_MASTERS{1'b0}};
    b_d_ready_c       = {NUM_BANKS{1'b0}};

    for (int unsigned m = 0; m < NUM_MASTERS; m = m + 1) begin
      logic found_b;
      logic found_d;
      found_b    = 1'b0;
      found_d    = 1'b0;

      for (int unsigned off = 0; off < NUM_BANKS; off = off + 1) begin
        logic [BANK_W-1:0] bk_b;
        logic [BANK_W-1:0] bk_d;
        bk_b = rr_b_q[m] + BANK_W'(off);
        bk_d = rr_d_q[m] + BANK_W'(off);

        if (!found_b && b_b_valid_c[bk_b] && (b_b_master_c[bk_b] == MID_W'(m))) begin
          found_b                   = 1'b1;
          tl_b_valid_o[m]           = 1'b1;
          tl_b_opcode_o[m*3 +: 3]   = b_b_opcode_c[bk_b];
          tl_b_param_o[m*2 +: 2]    = b_b_param_c[bk_b];
          tl_b_size_o[m*3 +: 3]     = b_b_size_c[bk_b];
          tl_b_source_o[m*SRC_W +: SRC_W] = b_b_source_c[bk_b];
          tl_b_addr_o[m*PA_W +: PA_W]     = b_b_addr_c[bk_b];
          if (tl_b_ready_i[m]) b_b_ready_c[bk_b] = 1'b1;
        end

        if (!found_d && b_d_valid_c[bk_d] && (b_d_master_c[bk_d] == MID_W'(m))) begin
          found_d                         = 1'b1;
          tl_d_valid_o[m]                 = 1'b1;
          tl_d_opcode_o[m*3 +: 3]         = b_d_opcode_c[bk_d];
          tl_d_param_o[m*2 +: 2]          = b_d_param_c[bk_d];
          tl_d_size_o[m*3 +: 3]           = b_d_size_c[bk_d];
          tl_d_source_o[m*SRC_W +: SRC_W] = b_d_source_c[bk_d];
          tl_d_sink_o[m*SINK_W +: SINK_W] = b_d_sink_c[bk_d];
          tl_d_line_o[m*512 +: 512]       = b_d_line_c[bk_d];
          tl_d_data_o[m*64 +: 64]         = b_d_data_c[bk_d];
          tl_d_link_beats_o[m*4 +: 4]     = b_d_beats_c[bk_d];
          tl_d_enc_mode_o[m*3 +: 3]       = b_d_enc_mode_c[bk_d];
          tl_d_denied_o[m]                = b_d_denied_c[bk_d];
          tl_d_corrupt_o[m]               = b_d_corrupt_c[bk_d];
          if (tl_d_ready_i[m]) b_d_ready_c[bk_d] = 1'b1;
        end
      end
    end
  end

  // Wave 24 P0-16: Separate Ztso snoop export block (no combinational coupling
  // to tl_b_ready_i; rotating RR + multi-bank conflict escalation to _all!)
  always_comb begin : comb_ztso_mux
    ztso_snoop_valid_o = {NUM_MASTERS{1'b0}};
    ztso_snoop_all_o   = {NUM_MASTERS{1'b0}};
    ztso_snoop_pa_o    = {(NUM_MASTERS*PA_W){1'b0}};

    for (int unsigned m = 0; m < NUM_MASTERS; m = m + 1) begin
      logic            found_z;
      logic [PA_W-7:0] first_z_ln;
      found_z    = 1'b0;
      first_z_ln = {(PA_W-6){1'b0}};

      for (int unsigned off = 0; off < NUM_BANKS; off = off + 1) begin
        logic [BANK_W-1:0] bk_b;
        bk_b = rr_b_q[m] + BANK_W'(off);
        if (b_ztso_v_c[bk_b] && (b_ztso_mid_c[bk_b] == MID_W'(m))) begin
          if (!found_z) begin
            found_z                         = 1'b1;
            first_z_ln                      = b_ztso_pa_c[bk_b][PA_W-1:6];
            ztso_snoop_valid_o[m]           = 1'b1;
            ztso_snoop_pa_o[m*PA_W +: PA_W] = b_ztso_pa_c[bk_b];
          end else if (b_ztso_pa_c[bk_b][PA_W-1:6] != first_z_ln) begin
            ztso_snoop_all_o[m] = 1'b1;
          end
        end
      end
    end
  end

  // -------------------------------------------------------------------------
  // Sideband Broadcasts & Telemetry Aggregation
  // -------------------------------------------------------------------------
  assign tpl_wr_reject_o        = |b_tpl_rej_c;
  assign page_inv_bcast_valid_o = b_pinv_v_c[0];
  assign page_inv_ppn_o         = b_pinv_ppn_c[0];
  assign page_inv_pg16k_o       = b_pinv_pg16k_c[0];
  assign page_inv_epoch_o       = b_pinv_ep_c[0];

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_dup_pinv;
  always_comb begin : comb_unused_pinv
    unused_dup_pinv = 1'b0;
    for (int unsigned b = 1; b < NUM_BANKS; b = b + 1) begin
      unused_dup_pinv = unused_dup_pinv ^ b_pinv_v_c[b] ^ b_pinv_pg16k_c[b] ^
                        (|b_pinv_ppn_c[b]) ^ (|b_pinv_ep_c[b]);
    end
  end
  /* verilator lint_on UNUSEDSIGNAL */

  // Wave 24 P0-16: Zero-Drop Multi-Bank UOC Invalidation Arbiter + Per-Bank Skid
  logic [NUM_BANKS-1:0] uoc_skid_v_q;
  logic [PA_W-1:0]      uoc_skid_pa_q [0:NUM_BANKS-1];
  logic [BANK_W-1:0]    uoc_rr_q;
  logic                 uoc_ovf_q;
  logic                 uoc_found_c;
  logic [BANK_W-1:0]    uoc_pick_bk_c;
  logic [PA_W-1:0]      uoc_pick_pa_c;

  always_comb begin : comb_uoc_pick
    uoc_found_c   = 1'b0;
    uoc_pick_bk_c = {BANK_W{1'b0}};
    uoc_pick_pa_c = {PA_W{1'b0}};
    for (int unsigned off = 0; off < NUM_BANKS; off = off + 1) begin
      logic [BANK_W-1:0] bk_u;
      bk_u = uoc_rr_q + BANK_W'(off);
      if (!uoc_found_c && (uoc_skid_v_q[bk_u] || b_uoc_v_c[bk_u])) begin
        uoc_found_c   = 1'b1;
        uoc_pick_bk_c = bk_u;
        uoc_pick_pa_c = uoc_skid_v_q[bk_u] ? uoc_skid_pa_q[bk_u] : b_uoc_pa_c[bk_u];
      end
    end
  end

  always_ff @(posedge clk_i) begin : ff_uoc_skid
    if (rst_i) begin
      uoc_skid_v_q <= {NUM_BANKS{1'b0}};
      uoc_rr_q     <= {BANK_W{1'b0}};
      uoc_ovf_q    <= 1'b0;
      for (int unsigned b = 0; b < NUM_BANKS; b = b + 1) begin
        uoc_skid_pa_q[b] <= {PA_W{1'b0}};
      end
    end else begin
      logic nxt_ovf;
      nxt_ovf = 1'b0;
      if (uoc_found_c) begin
        uoc_rr_q <= uoc_pick_bk_c + {{(BANK_W-1){1'b0}}, 1'b1};
      end
      for (int unsigned b = 0; b < NUM_BANKS; b = b + 1) begin
        if (uoc_found_c && (uoc_pick_bk_c == BANK_W'(b))) begin
          if (uoc_skid_v_q[b]) begin
            // Pop skid entry; capture simultaneous new pulse from same bank if any
            if (b_uoc_v_c[b]) begin
              uoc_skid_v_q[b]  <= 1'b1;
              uoc_skid_pa_q[b] <= b_uoc_pa_c[b];
            end else begin
              uoc_skid_v_q[b]  <= 1'b0;
            end
          end
        end else if (b_uoc_v_c[b]) begin
          if (uoc_skid_v_q[b]) begin
            // Skid full + another pulse on same unpicked bank -> escalate to all!
            nxt_ovf = 1'b1;
          end else begin
            uoc_skid_v_q[b]  <= 1'b1;
            uoc_skid_pa_q[b] <= b_uoc_pa_c[b];
          end
        end
      end
      uoc_ovf_q <= nxt_ovf;
    end
  end

  always_comb begin : comb_sideband_agg
    coh_inv_uoc_valid_o   = uoc_found_c || uoc_ovf_q;
    coh_inv_uoc_all_o     = uoc_ovf_q;
    coh_inv_uoc_pa_o      = uoc_pick_pa_c;
    preview_hint_valid_o  = 1'b0;
    preview_hint_pa_o     = {PA_W{1'b0}};
    preview_hint_dom_o    = {DOM_W{1'b0}};
    total_hits_o          = 32'd0;
    total_misses_o        = 32'd0;
    total_probes_o        = 32'd0;
    total_zero_hits_o     = 32'd0;
    total_comp_16b_o      = 32'd0;
    total_comp_32b_o      = 32'd0;
    total_fastlane_hits_o = 32'd0;

    for (int unsigned b = 0; b < NUM_BANKS; b = b + 1) begin
      if (b_ph_v_c[b] && !preview_hint_valid_o) begin
        preview_hint_valid_o = 1'b1;
        preview_hint_pa_o    = b_ph_pa_c[b];
        preview_hint_dom_o   = b_ph_dom_c[b];
      end
      total_hits_o          = total_hits_o          + b_hits_c[b];
      total_misses_o        = total_misses_o        + b_misses_c[b];
      total_probes_o        = total_probes_o        + b_probes_c[b];
      total_zero_hits_o     = total_zero_hits_o     + b_zero_c[b];
      total_comp_16b_o      = total_comp_16b_o      + b_c16_c[b];
      total_comp_32b_o      = total_comp_32b_o      + b_c32_c[b];
      total_fastlane_hits_o = total_fastlane_hits_o + b_fl_c[b];
    end
  end

`ifdef MOSAIC_L2_CLUSTER_AUDIT_PORTS
  assign mbist_rdata_o = b_mbist_rd_c[mbist_bank_i];
  always_comb begin : comb_sub_ce_pack
    bank_data_subbank_ce_o = {(NUM_BANKS*8){1'b0}};
    for (int unsigned b = 0; b < NUM_BANKS; b = b + 1) begin
      bank_data_subbank_ce_o[b*8 +: 8] = b_sub_ce_c[b];
    end
  end
`else
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_mb_sub_ce;
  always_comb begin : comb_unused_mb_sub_ce
    unused_mb_sub_ce = 1'b0;
    for (int unsigned b = 0; b < NUM_BANKS; b = b + 1) begin
      unused_mb_sub_ce = unused_mb_sub_ce ^ (|b_mbist_rd_c[b]) ^ (|b_sub_ce_c[b]) ^
                         (|SET_W'(0)) ^ (|DWAY_W'(0));
    end
  end
  /* verilator lint_on UNUSEDSIGNAL */
`endif

endmodule : mosaic_l2_coh_dir

`default_nettype wire
`endif // MOSAIC_L2_COH_DIR_SV_
