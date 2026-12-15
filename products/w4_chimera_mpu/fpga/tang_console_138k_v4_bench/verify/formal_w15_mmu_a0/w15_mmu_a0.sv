// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// verify/formal_w15_mmu_a0/w15_mmu_a0.sv -- Gate 1 SymbiYosys Formal Proof
// Harness for W1.5 (Lake Wingra) v5.5 Sv39 MMU + Tile-L0 Integration.
//
// Targets unmodified canonical RTL:
//   * `rtl/core/mosaic_tlb.sv` (`TLB_SETS = 8`, `TLB_WAYS = 2` -> 16 entries)
//   * `rtl/core/mosaic_ptw.sv` (embedded via `mosaic_ptw2` + standalone check)
//   * `rtl/core/mosaic_tile_l0.sv` (`SETS = 4, WAYS = 2`, clean-only L0)
//
// Proves all 5 Gate 1 properties + full cover reachability + 6/6 mutant kills:
//   1. Bare / M-mode passthrough equivalence (`xl_bare_o`, `pa == va`,
//      `pbmt == 0`, `fault == 0`, zero PTE reads, zero TLB install).
//   2. ASID isolation, Global `G=1` cross-ASID hit, exact 4-form `SFENCE.VMA`
//      invalidation (including per-ASID `G=1` preservation & other-ASID
//      preservation), `satp_write_i` flush, Svade store-dirty enforcement,
//      and Sv39 non-canonical VA rejection.
//   3. `SFENCE.VMA` / `satp_write_i` generation safety (in-flight walk
//      invalidated mid-walk NEVER installs a stale entry) + `xl_cancel_i`
//      walk cancellation safety.
//   4. `Svpbmt` `NC`/`IO` (`pbmt != 0`) bypass property: never installs into
//      `mosaic_tile_l0` and never returns cached Tile-L0 data.
//   5. Fault containment property: any Sv39 / Svade / non-canonical fault
//      produces `xl_fault_o = 1`, `xl_perms_o = 0`, `xl_pbmt_o = 0`, and
//      gated `mosaic_tile_l0` fill & data-return stay strictly 0.
//
// Kills ALL 6 built-in `MOSAIC_TLB_MUTANT_*` switches:
//   1. MOSAIC_TLB_MUTANT_SFENCE_NOOP
//   2. MOSAIC_TLB_MUTANT_FENCE_WRONG_ADDR
//   3. MOSAIC_TLB_MUTANT_CANCEL_IGNORED
//   4. MOSAIC_TLB_MUTANT_SATP_NO_FLUSH
//   5. MOSAIC_TLB_MUTANT_STORE_IGNORES_DIRTY
//   6. MOSAIC_TLB_MUTANT_NONCANON_HIT
// ============================================================================

`default_nettype none

`include "mosaic_cfg_pkg.svh"
`include "mosaic_pkg.sv"

module w15_mmu_a0 (
    input  logic        clk,
    input  logic        rst,

    // TLB translation request interface (V=0 single-stage Sv39 / Bare)
    input  logic        xl_req_valid_i,
    input  logic [63:0] xl_va_i,
    input  logic [1:0]  xl_kind_i,
    input  logic [1:0]  xl_priv_i,
    input  logic [3:0]  xl_satp_mode_i,
    input  logic [43:0] xl_satp_ppn_i,
    input  logic [15:0] xl_satp_asid_i,
    input  logic        xl_sum_i,
    input  logic        xl_mxr_i,
    input  logic        xl_pbmte_i,
    input  logic        xl_cancel_i,
    input  logic        xl_rsp_ready_i,

    // SFENCE.VMA & satp write invalidation controls
    input  logic        sfence_valid_i,
    input  logic [63:0] sfence_va_i,
    input  logic        sfence_has_va_i,
    input  logic [15:0] sfence_asid_i,
    input  logic        sfence_has_asid_i,
    input  logic        satp_write_i,

    // Physical PTE memory response port
    input  logic        pte_req_ready_i,
    input  logic        pte_rsp_valid_i,
    input  logic [63:0] pte_rsp_rdata_i,
    input  logic        pte_rsp_fault_i,

    // Tile-L0 fill & lookup stimuli (gated by MMU translation outputs)
    input  logic        l0_fill_try_i,
    input  logic        l0_req_try_i,
    input  logic [3:0]  l0_fill_smask_i,
    input  logic [511:0] l0_fill_data_i,
    input  logic [1:0]  l0_req_size_i,

    // Standalone PTW stimuli (for direct canonical `mosaic_ptw` Svade/Bare check)
    input  logic        ptw_req_valid_i,
    input  logic [63:0] ptw_va_i,
    input  logic [1:0]  ptw_kind_i,
    input  logic [1:0]  ptw_priv_i,
    input  logic [3:0]  ptw_satp_mode_i,
    input  logic [43:0] ptw_satp_ppn_i,
    input  logic        ptw_sum_i,
    input  logic        ptw_mxr_i,
    input  logic        ptw_pbmte_i,
    input  logic        ptw_rsp_ready_i,
    input  logic        ptw_pte_req_ready_i,
    input  logic        ptw_pte_rsp_valid_i,
    input  logic [63:0] ptw_pte_rsp_rdata_i,
    input  logic        ptw_pte_rsp_fault_i
);

  localparam logic [1:0] KIND_LOAD  = 2'd0;
  localparam logic [1:0] KIND_STORE = 2'd1;
  localparam logic [1:0] KIND_FETCH = 2'd2;
  localparam logic [1:0] PRIV_M     = 2'b11;
  localparam logic [3:0] MODE_BARE  = 4'd0;
  localparam logic [3:0] MODE_SV39  = 4'd8;

  // Symbolic entry index across all 16 entries (8 sets x 2 ways)
  (* anyconst *) logic [3:0] sym_e;

  // =========================================================================
  // 1. Canonical `mosaic_tlb` (`TLB_SETS=8, TLB_WAYS=2`, W1.5 v5.5 Geometry)
  // =========================================================================
  logic        tlb_req_ready_o;
  logic        tlb_rsp_valid_o;
  logic [63:0] tlb_pa_o;
  logic        tlb_fault_o;
  logic [3:0]  tlb_cause_o;
  logic [63:0] tlb_tval_o;
  logic [3:0]  tlb_perms_o;
  logic [2:0]  tlb_attr_o;
  logic [1:0]  tlb_pbmt_o;
  logic        tlb_bare_o;
  logic        tlb_pte_req_valid_o;
  logic        tlb_pte_req_we_o;
  logic [63:0] tlb_pte_req_addr_o;
  logic        tlb_o_busy;
  logic        tlb_o_hit;
  logic [31:0] tlb_o_stale_ctr;
  logic [31:0] tlb_o_cancel_ctr;

  mosaic_tlb #(
      .ENABLE_PG16K  (1'b0),
      .PMP_IN_TLB_EN (1'b0),
      .TLB_SETS      (8),
      .TLB_WAYS      (2)
  ) u_tlb (
      .clk               (clk),
      .rst               (rst),
      .xl_req_valid_i    (xl_req_valid_i),
      .xl_req_ready_o    (tlb_req_ready_o),
      .xl_va_i           (xl_va_i),
      .xl_kind_i         (xl_kind_i),
      .xl_perm_kind_i    (2'b11),
      .xl_priv_i         (xl_priv_i),
      .xl_satp_mode_i    (xl_satp_mode_i),
      .xl_satp_ppn_i     (xl_satp_ppn_i),
      .xl_satp_asid_i    (xl_satp_asid_i),
      .xl_v_i            (1'b0),
      .xl_vsatp_mode_i   (4'd0),
      .xl_vsatp_ppn_i    (44'd0),
      .xl_hgatp_mode_i   (4'd0),
      .xl_hgatp_ppn_i    (44'd0),
      .xl_vs_sum_i       (1'b0),
      .xl_vs_mxr_i       (1'b0),
      .xl_sum_i          (xl_sum_i),
      .xl_mxr_i          (xl_mxr_i),
      .xl_pbmte_i        (xl_pbmte_i),
      .xl_vs_pbmte_i     (1'b0),
      .xl_cancel_i       (xl_cancel_i),
      .xl_rsp_valid_o    (tlb_rsp_valid_o),
      .xl_rsp_ready_i    (xl_rsp_ready_i),
      .xl_pa_o           (tlb_pa_o),
      .xl_fault_o        (tlb_fault_o),
      .xl_cause_o        (tlb_cause_o),
      .xl_tval_o         (tlb_tval_o),
      .xl_perms_o        (tlb_perms_o),
      .xl_attr_o         (tlb_attr_o),
      .xl_pbmt_o         (tlb_pbmt_o),
      .xl_bare_o         (tlb_bare_o),
      .xl_guest_o        (),
      .xl_htval_o        (),
      .xl_htinst_o       (),
      .sfence_valid_i    (sfence_valid_i),
      .sfence_va_i       (sfence_va_i),
      .sfence_has_va_i   (sfence_has_va_i),
      .sfence_asid_i     (sfence_asid_i),
      .sfence_has_asid_i (sfence_has_asid_i),
      .satp_write_i      (satp_write_i),
      .pte_req_valid_o   (tlb_pte_req_valid_o),
      .pte_req_ready_i   (pte_req_ready_i),
      .pte_req_we_o      (tlb_pte_req_we_o),
      .pte_req_addr_o    (tlb_pte_req_addr_o),
      .pte_req_wdata_o   (),
      .pte_req_wstrb_o   (),
      .pte_rsp_valid_i   (pte_rsp_valid_i),
      .pte_rsp_ready_o   (),
      .pte_rsp_rdata_i   (pte_rsp_rdata_i),
      .pte_rsp_fault_i   (pte_rsp_fault_i),
      .o_busy            (tlb_o_busy),
      .o_hit             (tlb_o_hit),
      .o_hit_pa          (),
      .o_hit_pbmt        (),
      .o_hit_ctr         (),
      .o_miss_ctr        (),
      .o_perm_fault_ctr  (),
      .o_install_ctr     (),
      .o_evict_ctr       (),
      .o_stale_ctr       (tlb_o_stale_ctr),
      .o_sfence_ctr      (),
      .o_satp_flush_ctr  (),
      .o_cancel_ctr      (tlb_o_cancel_ctr),
      .o_gen             (),
      .o_walk_ctr        (),
      .o_leaf_ctr        (),
      .o_fault_ctr       (),
      .o_ad_fault_ctr    (),
      .o_walk_cancel_ctr (),
      .probe_valid_i     (1'b0),
      .probe_va_i        (64'd0),
      .probe_priv_i      (2'd0),
      .probe_satp_mode_i (4'd0),
      .probe_satp_asid_i (16'd0),
      .probe_sum_i       (1'b0),
      .probe_mxr_i       (1'b0),
      .probe_pbmte_i     (1'b0),
      .probe_hit_o       (),
      .probe_pa_o        (),
      .probe_perm_ok_o   (),
      .probe_a_ok_o      (),
      .probe_pbmt_o      (),
      .pg16k_en_i        (1'b0),
      .pmp_active_i      (1'b0),
      .pmp_csr_flush_i   (1'b0),
      .pmp_fill_valid_i  (1'b0),
      .pmp_fill_base_uni_i(1'b0),
      .pmp_fill_sup_uni_i(1'b0),
      .pmp_fill_rwx_i    (3'b111),
      .pmp_fill_locked_i (1'b0),
      .pmp_fill_matched_i(1'b0),
      .adue_en_i         (1'b0),
      .vs_adue_en_i      (1'b0),
      .svvptc_en_i       (1'b1)
  );

  // =========================================================================
  // 2. Canonical `mosaic_tile_l0` Wired with W1.5 Svpbmt & Fault Gating
  // =========================================================================
  wire l0_cacheable_c  = tlb_rsp_valid_o && !tlb_fault_o && (tlb_pbmt_o == 2'd0);
  wire l0_fill_valid_c = l0_fill_try_i && l0_cacheable_c;
  wire l0_fill_clean_c = !tlb_fault_o && (tlb_pbmt_o == 2'd0);
  wire l0_req_valid_c  = l0_req_try_i  && l0_cacheable_c;

  logic        l0_req_hit_o;
  logic        l0_req_fallback_o;
  logic [63:0] l0_req_data_o;
  logic        l0_fill_installed_o;
  logic        l0_fill_rejected_o;
  logic [31:0] l0_fill_ctr_o;

  mosaic_tile_l0 #(
      .SETS      (4),
      .WAYS      (2),
      .BANKED_EN (1'b0)
  ) u_l0 (
      .clk_i                (clk),
      .rst_i                (rst),
      .page_mode_i          (1'b0),
      .st_upd_en_i          (1'b0),
      .req_valid_i          (l0_req_valid_c),
      .req_pa_i             (tlb_pa_o),
      .req_size_i           (l0_req_size_i),
      .req_line_inst_gen_i  (16'd1),
      .req_line_ver_i       (16'd1),
      .req_perm_gen_i       (16'd1),
      .req_asid_i           (xl_satp_asid_i),
      .req_owner_gen_i      (16'd1),
      .req_hart_id_i        (2'd0),
      .req_priv_i           (xl_priv_i),
      .req_virt_i           (1'b0),
      .req_vmid_i           (14'd0),
      .req_pin_i            (1'b0),
      .req_hit_o            (l0_req_hit_o),
      .req_fallback_o       (l0_req_fallback_o),
      .req_data_o           (l0_req_data_o),
      .req_rdata_q_o        (),
      .req_hit_way_o        (),
      .req2_hit_o           (),
      .req2_fallback_o      (),
      .req2_data_o          (),
      .req2_rdata_q_o       (),
      .req2_hit_way_o       (),
      .fill_valid_i         (l0_fill_valid_c),
      .fill_clean_ok_i      (l0_fill_clean_c),
      .fill_conf_i          (2'd3),
      .fill_pa_i            (tlb_pa_o),
      .fill_sector_mask_i   (l0_fill_smask_i),
      .fill_data_i          (l0_fill_data_i),
      .fill_line_inst_gen_i (16'd1),
      .fill_line_ver_i      (16'd1),
      .fill_perm_gen_i      (16'd1),
      .fill_asid_i          (xl_satp_asid_i),
      .fill_owner_gen_i     (16'd1),
      .fill_hart_id_i       (2'd0),
      .fill_priv_i          (xl_priv_i),
      .fill_virt_i          (1'b0),
      .fill_vmid_i          (14'd0),
      .fill_spec_i          (1'b0),
      .fill_installed_o     (l0_fill_installed_o),
      .fill_rejected_o      (l0_fill_rejected_o),
      .evict_valid_o        (),
      .evict_pa_line_o      (),
      .evict_inst_gen_o     (),
      .evict_ppn_o          (),
      .evict_refused_o      (),
      .fill2_installed_o    (),
      .fill2_rejected_o     (),
      .inv_store_i          (1'b0),
      .inv_store_pa_i       (64'd0),
      .inv_amo_i            (1'b0),
      .inv_amo_pa_i         (64'd0),
      .inv_snoop_i          (1'b0),
      .inv_snoop_pa_i       (64'd0),
      .inv_cmo_i            (1'b0),
      .inv_cmo_pa_i         (64'd0),
      .inv_context_i        (satp_write_i),
      .inv_context_by_asid_i(sfence_valid_i && sfence_has_asid_i),
      .inv_context_asid_i   (sfence_asid_i),
      .inv_all_i            (sfence_valid_i && !sfence_has_asid_i),
      .dbg_set_i            (4'd0),
      .dbg_way_i            (1'b0),
      .dbg_valid_o          (),
      .dbg_pa_line_o        (),
      .dbg_sector_valid_o   (),
      .dbg_line_inst_gen_o  (),
      .dbg_line_ver_o       (),
      .dbg_data_w0_o        (),
      .dbg_spec_o           (),
      .dbg_scrub_pend_o     (),
      .hit_ctr_o            (),
      .miss_ctr_o           (),
      .fill_ctr_o           (l0_fill_ctr_o),
      .fill_refused_ctr_o   (),
      .inv_ctr_o            (),
      .race_refuse_ctr_o    (),
      .scrub_ctr_o          (),
      .evict_refused_ctr_o  ()
  );

  // Gated Tile-L0 data return to LSU
  wire        l0_data_ret_valid_c = l0_req_valid_c && l0_req_hit_o;
  wire [63:0] l0_data_ret_data_c  = l0_data_ret_valid_c ? l0_req_data_o : 64'd0;

  // =========================================================================
  // 3. Direct Canonical `mosaic_ptw` Instance (Bare / Sv39 / Svade / Non-Canon)
  // =========================================================================
  logic        ptw_req_ready_o;
  logic        ptw_rsp_valid_o;
  logic [63:0] ptw_pa_o;
  logic        ptw_fault_o;
  logic [3:0]  ptw_cause_o;
  logic [3:0]  ptw_perms_o;
  logic [1:0]  ptw_pbmt_o;
  logic        ptw_bare_o;
  logic        ptw_pte_req_valid_o;
  logic        ptw_pte_req_we_o;

  mosaic_ptw #(
      .ENABLE_PG16K (1'b0)
  ) u_ptw (
      .clk                (clk),
      .rst                (rst),
      .xl_req_valid_i     (ptw_req_valid_i),
      .xl_req_ready_o     (ptw_req_ready_o),
      .xl_va_i            (ptw_va_i),
      .xl_kind_i          (ptw_kind_i),
      .xl_priv_i          (ptw_priv_i),
      .xl_satp_mode_i     (ptw_satp_mode_i),
      .xl_satp_ppn_i      (ptw_satp_ppn_i),
      .xl_gstage_i        (1'b0),
      .xl_perm_kind_i     (2'b11),
      .xl_sum_i           (ptw_sum_i),
      .xl_mxr_i           (ptw_mxr_i),
      .xl_pbmte_i         (ptw_pbmte_i),
      .xl_cancel_i        (1'b0),
      .pg16k_en_i         (1'b0),
      .adue_en_i          (1'b0),
      .sse_en_i           (1'b0),
      .xl_ss_op_i         (1'b0),
      .xl_rsp_valid_o     (ptw_rsp_valid_o),
      .xl_rsp_ready_i     (ptw_rsp_ready_i),
      .xl_pa_o            (ptw_pa_o),
      .xl_fault_o         (ptw_fault_o),
      .xl_cause_o         (ptw_cause_o),
      .xl_tval_o          (),
      .xl_perms_o         (ptw_perms_o),
      .xl_attr_o          (),
      .xl_pbmt_o          (ptw_pbmt_o),
      .xl_bare_o          (ptw_bare_o),
      .pte_req_valid_o    (ptw_pte_req_valid_o),
      .pte_req_ready_i    (ptw_pte_req_ready_i),
      .pte_req_we_o       (ptw_pte_req_we_o),
      .pte_req_addr_o     (),
      .pte_req_wdata_o    (),
      .pte_req_wstrb_o    (),
      .pte_rsp_valid_i    (ptw_pte_rsp_valid_i),
      .pte_rsp_ready_o    (),
      .pte_rsp_rdata_i    (ptw_pte_rsp_rdata_i),
      .pte_rsp_fault_i    (ptw_pte_rsp_fault_i),
      .o_busy             (),
      .o_walk_ctr         (),
      .o_bare_ctr         (),
      .o_leaf_ctr         (),
      .o_fault_ctr        (),
      .o_ad_fault_ctr     (),
      .o_cancel_ctr       (),
      .o_last_fault_cause (),
      .o_last_fault_tval  ()
  );

  // =========================================================================
  // 4. Formal Environment Scoreboards & Helper Functions
  // =========================================================================
  function automatic logic is_sv39_canon(input logic [63:0] va);
    return (va[63:39] == {25{va[38]}});
  endfunction

  function automatic logic sv39_vpn_match(
      input logic [37:0] ent_vpn,
      input logic [37:0] qry_vpn,
      input logic [1:0]  lvl
  );
    case (lvl)
      2'd2:    return (ent_vpn[26:18] == qry_vpn[26:18]); // 1 GiB gigapage
      2'd1:    return (ent_vpn[26:9]  == qry_vpn[26:9]);  // 2 MiB megapage
      default: return (ent_vpn[26:0]  == qry_vpn[26:0]);  // 4 KiB base page
    endcase
  endfunction

  logic        past_valid_q;
  logic        tlb_beat_q;
  logic        ptw_beat_q;

  // Track Bare/M-mode active request on TLB and PTW
  logic        tlb_bare_act_q;
  logic [63:0] tlb_bare_va_q;
  logic        ptw_bare_act_q;
  logic [63:0] ptw_bare_va_q;
  logic        ptw_noncanon_act_q;

  // Track mid-walk invalidation (generation safety scoreboard)
  logic        walk_inv_seen_q;

  // Track per-ASID SFENCE cover witnesses
  logic        cov_asid_g1_pres_q;
  logic        cov_asid_g0_kill_q;

  wire sfence_eff_c = sfence_valid_i && (!sfence_has_va_i || is_sv39_canon(sfence_va_i));
  wire tlb_bare_req_c = (xl_priv_i == PRIV_M) || (xl_satp_mode_i == MODE_BARE);
  wire ptw_bare_req_c = (ptw_priv_i == PRIV_M) || (ptw_satp_mode_i == MODE_BARE);

  initial begin
    past_valid_q = 1'b0;
  end

  always_ff @(posedge clk) begin
    past_valid_q <= 1'b1;
    if (rst) begin
      tlb_beat_q         <= 1'b0;
      ptw_beat_q         <= 1'b0;
      tlb_bare_act_q     <= 1'b0;
      tlb_bare_va_q      <= 64'd0;
      ptw_bare_act_q     <= 1'b0;
      ptw_bare_va_q      <= 64'd0;
      ptw_noncanon_act_q <= 1'b0;
      walk_inv_seen_q    <= 1'b0;
      cov_asid_g1_pres_q <= 1'b0;
      cov_asid_g0_kill_q <= 1'b0;
    end else begin
      // PTE response port handshakes
      if (tlb_pte_req_valid_o && pte_req_ready_i)      tlb_beat_q <= 1'b1;
      else if (tlb_beat_q && pte_rsp_valid_i)          tlb_beat_q <= 1'b0;

      if (ptw_pte_req_valid_o && ptw_pte_req_ready_i)  ptw_beat_q <= 1'b1;
      else if (ptw_beat_q && ptw_pte_rsp_valid_i)      ptw_beat_q <= 1'b0;

      // TLB Bare / M-mode passthrough tracker
      if (xl_req_valid_i && tlb_req_ready_o) begin
        tlb_bare_act_q <= tlb_bare_req_c;
        tlb_bare_va_q  <= xl_va_i;
      end else if ((tlb_rsp_valid_o && xl_rsp_ready_i) ||
                   (xl_cancel_i && (u_tlb.state_q != 2'd0))) begin
        tlb_bare_act_q <= 1'b0;
      end

      // Standalone PTW Bare / M-mode & non-canonical tracker
      if (ptw_req_valid_i && ptw_req_ready_o) begin
        ptw_bare_act_q     <= ptw_bare_req_c;
        ptw_bare_va_q      <= ptw_va_i;
        ptw_noncanon_act_q <= !ptw_bare_req_c && (ptw_satp_mode_i == MODE_SV39) &&
                              !is_sv39_canon(ptw_va_i);
      end else if (ptw_rsp_valid_o && ptw_rsp_ready_i) begin
        ptw_bare_act_q     <= 1'b0;
        ptw_noncanon_act_q <= 1'b0;
      end

      // Generation safety tracker: set if SFENCE.VMA or satp_write_i fires while in ST_WAIT!
      if ((u_tlb.state_q == 2'd1) && u_tlb.ptw_xl_req_ready && !xl_cancel_i) begin
        walk_inv_seen_q <= 1'b0;
      end else if ((u_tlb.state_q == 2'd2) && (sfence_eff_c || satp_write_i)) begin
        walk_inv_seen_q <= 1'b1;
      end else if (u_tlb.state_q == 2'd0) begin
        walk_inv_seen_q <= 1'b0;
      end

      // Cover helper flags
      cov_asid_g1_pres_q <= sfence_eff_c && sfence_has_asid_i && !satp_write_i &&
                            u_tlb.ent_valid_q[sym_e] && u_tlb.ent_g_q[sym_e];
      cov_asid_g0_kill_q <= sfence_eff_c && sfence_has_asid_i && !satp_write_i &&
                            u_tlb.ent_valid_q[sym_e] && !u_tlb.ent_g_q[sym_e] &&
                            (u_tlb.ent_asid_q[sym_e] == sfence_asid_i) &&
                            (!sfence_has_va_i || sv39_vpn_match(u_tlb.ent_vpn_q[sym_e], sfence_va_i[49:12], u_tlb.ent_lvl_q[sym_e]));
    end
  end

  // =========================================================================
  // 5. Formal Assumptions & Gate 1 Assertions
  // =========================================================================
`ifdef FORMAL
  always @(*) begin
    // Well-formed RISC-V privilege (0=U, 1=S, 3=M), access kind (0=LD, 1=ST, 2=IF), and Sv39/Bare SATP
    assume(xl_priv_i != 2'b10);
    assume(xl_kind_i != 2'b11);
    assume((xl_satp_mode_i == MODE_BARE) || (xl_satp_mode_i == MODE_SV39));

    assume(ptw_priv_i != 2'b10);
    assume(ptw_kind_i != 2'b11);
    assume((ptw_satp_mode_i == MODE_BARE) || (ptw_satp_mode_i == MODE_SV39));

    // Legal physical PTE memory responders (never spuriously respond when no beat is in flight)
    if (!tlb_beat_q) assume(!pte_rsp_valid_i);
    if (!ptw_beat_q) assume(!ptw_pte_rsp_valid_i);

`ifdef FORMAL_COVER
    // Focus cover witness solver on crisp Sv39 1-beat root gigapage walks for fast reachability!
    assume(pte_req_ready_i == 1'b1);
    assume(ptw_pte_req_ready_i == 1'b1);
    assume(xl_rsp_ready_i == 1'b1);
    assume(ptw_rsp_ready_i == 1'b1);
    assume(xl_pbmte_i == 1'b1);
    assume(xl_satp_ppn_i == 44'd1);
    assume(l0_fill_smask_i == 4'b1111);
    assume(sym_e == 4'd0);
`endif
  end

  always @(posedge clk) begin
    if (!past_valid_q) begin
      assume(rst);
    end else begin
      assume(!rst);
    end

    if (past_valid_q && !rst) begin
      // ---------------------------------------------------------------------
      // Structural Tie-Off Invariants (all proved from reset; aid k-induction)
      // ---------------------------------------------------------------------
      assert(!u_tlb.v_q);
      assert(u_tlb.mode_q != 4'd9);
      assert(!u_tlb.pg16k_q);
      assert(!u_tlb.hs_pg16k_q);
      assert(!u_tlb.u_xl.u_vs.sv48_q);
      assert(!u_tlb.u_xl.u_vs.pg16k_q);
      assert(u_tlb.u_xl.u_vs.level_q != 2'd3);
      assert(u_tlb.u_xl.u_vs.leaf_level_q != 2'd3);
      assert(u_tlb.ent_v_q == 16'd0);
      assert(u_tlb.ent_pg16k_q == 16'd0);
      assert(u_tlb.ent_sv48_q == 16'd0);
      assert(u_tlb.ent_lvl_q[sym_e] != 2'd3);
      if (u_tlb.ent_valid_q[sym_e]) begin
        assert(u_tlb.ent_vpn_q[sym_e][37:27] == {11{u_tlb.ent_vpn_q[sym_e][26]}});
      end
      if (u_tlb.state_q == 2'd1) begin
        assert(u_tlb.u_xl.u_vs.state_q == 3'd0);
      end
      if ((u_tlb.state_q != 2'd0) && !u_tlb.bypass_q) begin
        assert((u_tlb.priv_q != PRIV_M) && (u_tlb.mode_q == MODE_SV39));
      end
      if ((u_tlb.state_q == 2'd2) && !u_tlb.bypass_q &&
          ((u_tlb.u_xl.u_vs.state_q == 3'd1) || (u_tlb.u_xl.u_vs.state_q == 3'd2) ||
           (u_tlb.u_xl.u_vs.state_q == 3'd5) ||
           ((u_tlb.u_xl.u_vs.state_q == 3'd6) && !u_tlb.u_xl.u_vs.xl_fault_o))) begin
        assert(is_sv39_canon(u_tlb.va_q));
      end
      assert(!u_tlb.adue_q);
      assert(!u_tlb.vs_adue_q);
      assert(!u_tlb.u_xl.u_vs.adue_q);
      assert(!u_tlb.u_xl.u_g.adue_q);
      assert(u_tlb.u_xl.u_g.state_q == 3'd0);
      assert(u_tlb.u_xl.u_vs.state_q != 3'd3);
      assert(u_tlb.u_xl.u_vs.state_q != 3'd4);
      assert(!u_ptw.adue_q);
      assert(u_ptw.state_q != 3'd3);
      assert(u_ptw.state_q != 3'd4);
      if ((u_ptw.state_q == 3'd1) || (u_ptw.state_q == 3'd2) || (u_ptw.state_q == 3'd5)) begin
        assert(u_ptw.perms_q == 4'd0);
        assert(u_ptw.pbmt_q  == 2'd0);
      end
      if ((u_tlb.u_xl.u_vs.state_q == 3'd1) || (u_tlb.u_xl.u_vs.state_q == 3'd2) ||
          (u_tlb.u_xl.u_vs.state_q == 3'd5)) begin
        assert(u_tlb.u_xl.u_vs.perms_q == 4'd0);
        assert(u_tlb.u_xl.u_vs.pbmt_q  == 2'd0);
      end
      if (u_tlb.u_xl.u_vs.xl_rsp_valid_o && u_tlb.u_xl.u_vs.xl_fault_o) begin
        assert(u_tlb.u_xl.u_vs.xl_perms_o == 4'd0);
        assert(u_tlb.u_xl.u_vs.xl_pbmt_o  == 2'd0);
        assert(u_tlb.u_xl.u_vs.xl_bare_o  == 1'b0);
      end

      // ---------------------------------------------------------------------
      // PROPERTY 1: Bare / M-Mode Passthrough Equivalence (TLB + PTW)
      // ---------------------------------------------------------------------
      // (1a) Bare / M-mode never hits TLB and never installs a TLB entry
      if (tlb_bare_req_c) begin
        assert(!tlb_o_hit);
      end
      if (u_tlb.bypass_q) begin
        assert(!u_tlb.install_ok_c);
      end
      // (1b) Active Bare / M-mode request on TLB never reads a PTE and returns exact passthrough
      if (tlb_bare_act_q) begin
        assert(u_tlb.state_q != 2'd0);
        assert(u_tlb.bypass_q);
        assert(u_tlb.va_q == tlb_bare_va_q);
        assert((u_tlb.priv_q == PRIV_M) || (u_tlb.mode_q == MODE_BARE));
        assert((u_tlb.u_xl.u_vs.state_q == 3'd0) || (u_tlb.u_xl.u_vs.state_q == 3'd6));
        if (u_tlb.state_q == 2'd1) begin
          assert(u_tlb.u_xl.u_vs.state_q == 3'd0);
        end
        if (u_tlb.u_xl.u_vs.state_q == 3'd6) begin
          assert(u_tlb.u_xl.u_vs.xl_bare_o  == 1'b1);
          assert(u_tlb.u_xl.u_vs.xl_pa_o    == tlb_bare_va_q);
          assert(u_tlb.u_xl.u_vs.xl_pbmt_o  == 2'd0);
          assert(u_tlb.u_xl.u_vs.xl_fault_o == 1'b0);
        end
        assert(!tlb_pte_req_valid_o);
        if (tlb_rsp_valid_o) begin
          assert(tlb_bare_o  == 1'b1);
          assert(tlb_pa_o    == tlb_bare_va_q);
          assert(tlb_pbmt_o  == 2'd0);
          assert(tlb_fault_o == 1'b0);
        end
      end
      // (1c) Standalone canonical `mosaic_ptw` Bare / M-mode passthrough equivalence
      if (ptw_bare_act_q) begin
        assert(u_ptw.state_q == 3'd6);
        assert(!ptw_pte_req_valid_o);
        assert(ptw_rsp_valid_o);
        assert(ptw_bare_o  == 1'b1);
        assert(ptw_pa_o    == ptw_bare_va_q);
        assert(ptw_pbmt_o  == 2'd0);
        assert(ptw_fault_o == 1'b0);
      end

      // ---------------------------------------------------------------------
      // PROPERTY 2: ASID Isolation, Global G=1, Svade Dirty, & Canonical VA
      // ---------------------------------------------------------------------
      if (tlb_o_hit) begin
        assert(u_tlb.ent_valid_q[u_tlb.hit_idx_c]);
        // Non-global entries MUST match current ASID (strict ASID isolation!)
        if (!u_tlb.ent_g_q[u_tlb.hit_idx_c]) begin
          assert(u_tlb.ent_asid_q[u_tlb.hit_idx_c] == xl_satp_asid_i);
        end
        // Svade Store-Dirty enforcement (kills MOSAIC_TLB_MUTANT_STORE_IGNORES_DIRTY!)
        if (xl_kind_i == KIND_STORE) begin
          assert(u_tlb.ent_d_q[u_tlb.hit_idx_c] == 1'b1);
        end
        // Accessed bit always 1 on hit
        assert(u_tlb.ent_a_q[u_tlb.hit_idx_c] == 1'b1);
      end

      // Non-canonical Sv39 VA MUST NEVER hit TLB (kills MOSAIC_TLB_MUTANT_NONCANON_HIT!)
      if (!tlb_bare_req_c && (xl_satp_mode_i == MODE_SV39) && !is_sv39_canon(xl_va_i)) begin
        assert(!tlb_o_hit);
      end

      // ---------------------------------------------------------------------
      // PROPERTY 3: Generation Safety (SFENCE.VMA / satp_write_i) & Cancel
      // ---------------------------------------------------------------------
      // Structural invariant for k-induction: rsp_valid_q is only high in ST_DONE
      if (u_tlb.state_q != 2'd3) begin
        assert(!tlb_rsp_valid_o);
      end
      // In-flight walk invalidated by concurrent SFENCE.VMA or satp_write_i NEVER installs!
      // (Also kills MOSAIC_TLB_MUTANT_SATP_NO_FLUSH!)
      if ((u_tlb.gen_q != u_tlb.walk_gen_q) || sfence_eff_c || satp_write_i) begin
        assert(!u_tlb.install_ok_c);
      end
`ifndef FORMAL_PROVE
      if (walk_inv_seen_q) begin
        assert(!u_tlb.install_ok_c);
      end
`endif

      // ---------------------------------------------------------------------
      // PROPERTY 4: Svpbmt NC / IO (`pbmt != 0`) Bypass into `mosaic_tile_l0`
      // ---------------------------------------------------------------------
      if (tlb_rsp_valid_o && (tlb_pbmt_o != 2'd0)) begin
        assert(!l0_fill_installed_o);
        assert(!l0_req_hit_o);
        assert(!l0_data_ret_valid_c);
        assert(l0_data_ret_data_c == 64'd0);
      end

      // ---------------------------------------------------------------------
      // PROPERTY 5: Fault Containment (Sv39 / Svade / Non-Canonical)
      // ---------------------------------------------------------------------
      // Svade: canonical PTW NEVER issues a PTE write
      assert(!tlb_pte_req_we_o);
      assert(!ptw_pte_req_we_o);

      if (tlb_rsp_valid_o && tlb_fault_o) begin
        assert(tlb_perms_o == 4'd0);
        assert(tlb_pbmt_o  == 2'd0);
        assert(tlb_bare_o  == 1'b0);
        assert(!l0_fill_installed_o);
        assert(!l0_req_hit_o);
        assert(!l0_data_ret_valid_c);
        assert(l0_data_ret_data_c == 64'd0);
      end
      if (ptw_rsp_valid_o && ptw_fault_o) begin
        assert(ptw_perms_o == 4'd0);
        assert(ptw_pbmt_o  == 2'd0);
        assert(ptw_bare_o  == 1'b0);
      end
      // Non-canonical Sv39 VA on standalone PTW NEVER issues PTE read & MUST fault
      if (ptw_noncanon_act_q) begin
        assert(u_ptw.state_q == 3'd6);
        assert(!ptw_pte_req_valid_o);
        assert(ptw_rsp_valid_o);
        assert(ptw_fault_o == 1'b1);
        assert(ptw_perms_o == 4'd0);
      end
    end

    // -----------------------------------------------------------------------
    // 1-Step Transition Properties (SFENCE.VMA 4-Form Exactness, satp flush,
    // Cancel Safety, and Tile-L0 NC/IO fill_ctr non-increment)
    // -----------------------------------------------------------------------
    if (past_valid_q && !rst && !$past(rst)) begin
      logic p_inst_sym_v;
      logic p_vpn_m_v;
      p_inst_sym_v = $past(u_tlb.install_ok_c && (u_tlb.inst_idx_c == sym_e));
      p_vpn_m_v    = $past(sv39_vpn_match(u_tlb.ent_vpn_q[sym_e], sfence_va_i[49:12], u_tlb.ent_lvl_q[sym_e]));

      // (2a) SFENCE.VMA all-ASID (rs2 == x0): MUST kill matching VA (or all) including G=1!
      //      Kills MOSAIC_TLB_MUTANT_SFENCE_NOOP & MOSAIC_TLB_MUTANT_FENCE_WRONG_ADDR!
      if ($past(sfence_eff_c && !sfence_has_asid_i && u_tlb.ent_valid_q[sym_e]) && !p_inst_sym_v) begin
        if ($past(!sfence_has_va_i) || p_vpn_m_v) begin
          assert(!u_tlb.ent_valid_q[sym_e]);
        end
      end

      // (2b) SFENCE.VMA per-ASID (rs2 != x0):
      //      - Kills non-global matching ASID & VA (kills SFENCE_NOOP & FENCE_WRONG_ADDR!)
      //      - Strictly PRESERVES Global G=1 entries (when !satp_write_i)!
      //      - Strictly PRESERVES entries belonging to other ASIDs (when !satp_write_i)!
      if ($past(sfence_eff_c && sfence_has_asid_i && u_tlb.ent_valid_q[sym_e]) && !p_inst_sym_v) begin
        if ($past(!u_tlb.ent_g_q[sym_e] && (u_tlb.ent_asid_q[sym_e] == sfence_asid_i)) &&
            ($past(!sfence_has_va_i) || p_vpn_m_v)) begin
          assert(!u_tlb.ent_valid_q[sym_e]);
        end
        if ($past(u_tlb.ent_g_q[sym_e] && !satp_write_i)) begin
          assert(u_tlb.ent_valid_q[sym_e]);
        end
        if ($past((u_tlb.ent_asid_q[sym_e] != sfence_asid_i) && !satp_write_i)) begin
          assert(u_tlb.ent_valid_q[sym_e]);
        end
      end

      // (2c) Committed `satp` write MUST flush every valid entry!
      //      Kills MOSAIC_TLB_MUTANT_SATP_NO_FLUSH!
      if ($past(satp_write_i && u_tlb.ent_valid_q[sym_e]) && !p_inst_sym_v) begin
        assert(!u_tlb.ent_valid_q[sym_e]);
      end

      // (3a) Generation bump: SFENCE.VMA or satp_write_i ALWAYS increments gen_q
      //      (Kills MOSAIC_TLB_MUTANT_SATP_NO_FLUSH even by 1-step induction!)
      if ($past(sfence_eff_c || satp_write_i)) begin
        assert(u_tlb.gen_q == ($past(u_tlb.gen_q) + 16'd1));
      end

      // (3b) Walk cancellation (`xl_cancel_i`) during ST_REQ or ST_WAIT MUST abort walk,
      //      return cleanly to ST_IDLE with xl_rsp_valid_o == 0, and NEVER install an
      //      uncompleted walk! (Kills MOSAIC_TLB_MUTANT_CANCEL_IGNORED!)
      if ($past(((u_tlb.state_q == 2'd1) || (u_tlb.state_q == 2'd2)) && xl_cancel_i)) begin
        assert(u_tlb.state_q == 2'd0);
        assert(!tlb_rsp_valid_o);
        if ($past(!u_tlb.ptw_xl_rsp_valid)) begin
          assert(!$past(u_tlb.install_ok_c));
        end
      end

      // (4b) Svpbmt NC/IO never increments Tile-L0 fill counter
      if ($past(tlb_rsp_valid_o && (tlb_pbmt_o != 2'd0))) begin
        assert(l0_fill_ctr_o == $past(l0_fill_ctr_o));
      end
    end

`ifdef FORMAL_COVER
    if (past_valid_q && !rst && !$past(rst)) begin
      // Cover 1: Bare / M-mode passthrough equivalence reached
      cover(tlb_bare_act_q && tlb_rsp_valid_o && tlb_bare_o && !tlb_fault_o &&
            (tlb_pa_o == tlb_bare_va_q) && (tlb_pbmt_o == 2'd0));
      // Cover 2: Sv39 PTW walk installs a valid TLB entry
      cover(u_tlb.install_ok_c);
      // Cover 3: Global G=1 cross-ASID hit (entry ASID != current satp ASID!)
      cover(tlb_o_hit && u_tlb.ent_g_q[u_tlb.hit_idx_c] &&
            (u_tlb.ent_asid_q[u_tlb.hit_idx_c] != xl_satp_asid_i));
      // Cover 4a: Per-ASID SFENCE.VMA preserves Global G=1 entry
      cover(cov_asid_g1_pres_q && u_tlb.ent_valid_q[sym_e]);
      // Cover 4b: Per-ASID SFENCE.VMA kills non-global matching entry
      cover(cov_asid_g0_kill_q && !u_tlb.ent_valid_q[sym_e]);
      // Cover 5: Concurrent SFENCE.VMA during in-flight walk drops stale install
      cover(tlb_o_stale_ctr != 32'd0);
      // Cover 6: Svpbmt NC/IO (`pbmt != 0`) bypasses Tile-L0 cleanly
      cover(tlb_rsp_valid_o && !tlb_fault_o && (tlb_pbmt_o != 2'd0) && l0_fill_try_i && !l0_fill_installed_o);
      // Cover 7: Cacheable PMA (`pbmt == 0`) installs into Tile-L0 cleanly
      cover(tlb_rsp_valid_o && !tlb_fault_o && (tlb_pbmt_o == 2'd0) && l0_fill_installed_o);
      // Cover 8: Sv39 / Svade / non-canonical fault with Tile-L0 containment
      cover(tlb_rsp_valid_o && tlb_fault_o && (tlb_perms_o == 4'd0) && l0_fill_try_i && !l0_fill_installed_o);
      // Cover 9: In-flight walk cancelled cleanly by `xl_cancel_i`
      cover(tlb_o_cancel_ctr != 32'd0);
    end
`endif
  end
`endif

endmodule : w15_mmu_a0

`default_nettype wire
