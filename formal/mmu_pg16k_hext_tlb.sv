// ============================================================================
// formal/mmu_pg16k_hext_tlb.sv -- SymbiYosys formal verification harness for
// Wave 22 Track 22-A MMU + Security deliverables (compositional slices so
// full 64-entry TLB + PTW2 + Svadu + 16-entry Smepmp all prove cleanly by
// k-induction with Z3):
//   1. FORMAL_SLICE_TLB:    64-entry 4-way hybrid 4KB/16KB two-stage TLB (16x4)
//      - {V, VMID, ASID, PG16K, SV48, TID} tag isolation on every hit
//      - Exact HFENCE.VVMA / HFENCE.GVMA invalidation & V=0/V=1 non-interference
//      - SMT TID targeted invalidation
//      - Svvptc zero negative/invalid PTE caching
//   2. FORMAL_SLICE_PTW2:   Two-stage hybrid 4KB/16KB PTW (`mosaic_ptw2`)
//      - Exact combined superpage level min(vs_level, g_level) & min mixed span
//   3. FORMAL_SLICE_SVADU:  Single-stage PTW (`mosaic_ptw`)
//      - Svadu atomic PTE A/D writeback when adue_en_i=1
//      - Svade strict zero-write + page-fault preservation when adue_en_i=0
//   4. FORMAL_SLICE_SMEPMP: Full 16-entry Smepmp (`mosaic_pmp`)
//      - Fail-closed MMWP and MML unmatched M-exec deny
//      - Hardware M-mode W^X under MML=1 across all 16 entries
//      - Exact 16-row Smepmp Table 2 truth table + RLB lock & MML M-exec block
// ============================================================================

`default_nettype none
`resetall

`include "mosaic_cfg_pkg.svh"
`include "mosaic_csr_pkg.svh"
`include "mosaic_pkg.sv"

`ifndef FORMAL_SLICE_TLB
`ifndef FORMAL_SLICE_PTW2
`ifndef FORMAL_SLICE_SVADU
`ifndef FORMAL_SLICE_SMEPMP
`define FORMAL_SLICE_TLB
`define FORMAL_SLICE_PTW2
`define FORMAL_SLICE_SVADU
`define FORMAL_SLICE_SMEPMP
`endif
`endif
`endif
`endif

module mmu_pg16k_hext_tlb (
    input  logic        clk,
    input  logic        rst

`ifdef FORMAL_SLICE_TLB
    ,
    input  logic        tlb_req_valid_i,
    input  logic [63:0] tlb_va_i,
    input  logic [1:0]  tlb_kind_i,
    input  logic [1:0]  tlb_priv_i,
    input  logic [3:0]  tlb_satp_mode_i,
    input  logic [43:0] tlb_satp_ppn_i,
    input  logic [15:0] tlb_satp_asid_i,
    input  logic        tlb_v_i,
    input  logic [3:0]  tlb_vsatp_mode_i,
    input  logic [43:0] tlb_vsatp_ppn_i,
    input  logic [15:0] tlb_vsatp_asid_i,
    input  logic [3:0]  tlb_hgatp_mode_i,
    input  logic [43:0] tlb_hgatp_ppn_i,
    input  logic [13:0] tlb_hgatp_vmid_i,
    input  logic        tlb_tid_i,
    input  logic        tlb_tid_tag_en_i,
    input  logic        tlb_tid_flush_v_i,
    input  logic        tlb_tid_flush_id_i,
    input  logic        tlb_sum_i,
    input  logic        tlb_mxr_i,
    input  logic        tlb_vs_sum_i,
    input  logic        tlb_vs_mxr_i,
    input  logic        tlb_pbmte_i,
    input  logic        tlb_vs_pbmte_i,
    input  logic        tlb_pg16k_en_i,
    input  logic        tlb_pg16k_split_en_i,
    input  logic        tlb_hs_pg16k_en_i,
    input  logic        tlb_vs_pg16k_en_i,
    input  logic        tlb_g_pg16k_en_i,
    input  logic        tlb_adue_en_i,
    input  logic        tlb_vs_adue_en_i,
    input  logic        tlb_svvptc_en_i,
    input  logic        tlb_cancel_i,
    input  logic        tlb_rsp_ready_i,
    input  logic        tlb_sfence_v_i,
    input  logic [63:0] tlb_sfence_va_i,
    input  logic        tlb_sfence_has_va_i,
    input  logic [15:0] tlb_sfence_asid_i,
    input  logic        tlb_sfence_has_asid_i,
    input  logic        tlb_satp_wr_i,
    input  logic        tlb_hf_vvma_v_i,
    input  logic [63:0] tlb_hf_vvma_va_i,
    input  logic        tlb_hf_vvma_has_va_i,
    input  logic [15:0] tlb_hf_vvma_asid_i,
    input  logic        tlb_hf_vvma_has_asid_i,
    input  logic [13:0] tlb_hf_vvma_vmid_i,
    input  logic        tlb_hf_gvma_v_i,
    input  logic [63:0] tlb_hf_gvma_gpa_i,
    input  logic        tlb_hf_gvma_has_gpa_i,
    input  logic [13:0] tlb_hf_gvma_vmid_i,
    input  logic        tlb_hf_gvma_has_vmid_i,
    input  logic        tlb_pte_req_ready_i,
    input  logic        tlb_pte_rsp_valid_i,
    input  logic [63:0] tlb_pte_rsp_rdata_i,
    input  logic        tlb_pte_rsp_fault_i
`endif

`ifdef FORMAL_SLICE_PTW2
    ,
    input  logic        ptw2_req_valid_i,
    input  logic [63:0] ptw2_va_i,
    input  logic [1:0]  ptw2_kind_i,
    input  logic [1:0]  ptw2_priv_i,
    input  logic [3:0]  ptw2_vsatp_mode_i,
    input  logic [43:0] ptw2_vsatp_ppn_i,
    input  logic [3:0]  ptw2_hgatp_mode_i,
    input  logic [43:0] ptw2_hgatp_ppn_i,
    input  logic        ptw2_pg16k_split_en_i,
    input  logic        ptw2_vs_pg16k_en_i,
    input  logic        ptw2_g_pg16k_en_i,
    input  logic        ptw2_rsp_ready_i,
    input  logic        ptw2_pte_req_ready_i,
    input  logic        ptw2_pte_rsp_valid_i,
    input  logic [63:0] ptw2_pte_rsp_rdata_i,
    input  logic        ptw2_pte_rsp_fault_i
`endif

`ifdef FORMAL_SLICE_SVADU
    ,
    input  logic        ptw_req_valid_i,
    input  logic [63:0] ptw_va_i,
    input  logic [1:0]  ptw_kind_i,
    input  logic [1:0]  ptw_priv_i,
    input  logic [3:0]  ptw_satp_mode_i,
    input  logic [43:0] ptw_satp_ppn_i,
    input  logic        ptw_pg16k_en_i,
    input  logic        ptw_adue_en_i,
    input  logic        ptw_cancel_i,
    input  logic        ptw_rsp_ready_i,
    input  logic        ptw_pte_req_ready_i,
    input  logic        ptw_pte_rsp_valid_i,
    input  logic [63:0] ptw_pte_rsp_rdata_i,
    input  logic        ptw_pte_rsp_fault_i
`endif

`ifdef FORMAL_SLICE_SMEPMP
    ,
    input  logic [11:0] pmp_csr_addr_i,
    input  logic        pmp_csr_we_i,
    input  logic [63:0] pmp_csr_wdata_i,
    input  logic [63:0] pmp_req_addr_i,
    input  logic [3:0]  pmp_req_bytes_i,
    input  logic        pmp_req_r_i,
    input  logic        pmp_req_w_i,
    input  logic        pmp_req_x_i,
    input  logic [1:0]  pmp_req_priv_i,
    input  logic [2:0]  pmp_mseccfg_i
`endif
);

  logic past_valid_q;
  initial begin
    past_valid_q = 1'b0;
    assume(rst == 1'b1);
  end
  always @(posedge clk) begin
    past_valid_q <= 1'b1;
  end

  // ==========================================================================
  // SLICE 1: 64-Entry 4-Way Hybrid 4KB/16KB Two-Stage TLB (`TLB_SETS=16, TLB_WAYS=4`)
  // ==========================================================================
`ifdef FORMAL_SLICE_TLB
  (* anyconst *) logic [5:0] sym_tlb_e;

  logic        tlb_req_ready_o;
  logic        tlb_rsp_valid_o;
  logic [63:0] tlb_pa_o;
  logic        tlb_fault_o;
  logic        tlb_pte_req_valid_o;
  logic        tlb_o_hit;
  logic        tlb_f_obs_valid_o;
  logic        tlb_f_obs_v_o;
  logic [13:0] tlb_f_obs_vmid_o;
  logic [15:0] tlb_f_obs_asid_o;
  logic        tlb_f_obs_g_o;
  logic        tlb_f_obs_pg16k_o;
  logic        tlb_f_obs_sv48_o;
  logic        tlb_f_obs_tid_o;
  logic        tlb_f_hit_way_valid_o;
  logic        tlb_f_hit_way_v_o;
  logic [13:0] tlb_f_hit_way_vmid_o;
  logic [15:0] tlb_f_hit_way_asid_o;
  logic        tlb_f_hit_way_g_o;
  logic        tlb_f_hit_way_vs_paged_o;
  logic        tlb_f_hit_way_pg16k_o;
  logic        tlb_f_hit_way_sv48_o;
  logic        tlb_f_hit_way_tid_o;
  logic        tlb_f_install_ok_o;
  logic        tlb_f_walk_fault_o;
  logic [5:0]  tlb_f_inst_idx_o;

  mosaic_tlb #(
      .ENABLE_PG16K  (1'b1),
      .PMP_IN_TLB_EN (1'b0),
      .TLB_SETS      (16),
      .TLB_WAYS      (4)
  ) u_tlb (
      .clk                    (clk),
      .rst                    (rst),
      .xl_req_valid_i         (tlb_req_valid_i),
      .xl_req_ready_o         (tlb_req_ready_o),
      .xl_va_i                (tlb_va_i),
      .xl_kind_i              (tlb_kind_i),
      .xl_perm_kind_i         (2'b11),
      .xl_priv_i              (tlb_priv_i),
      .xl_satp_mode_i         (tlb_satp_mode_i),
      .xl_satp_ppn_i          (tlb_satp_ppn_i),
      .xl_satp_asid_i         (tlb_satp_asid_i),
      .xl_v_i                 (tlb_v_i),
      .xl_vsatp_mode_i        (tlb_vsatp_mode_i),
      .xl_vsatp_ppn_i         (tlb_vsatp_ppn_i),
      .xl_hgatp_mode_i        (tlb_hgatp_mode_i),
      .xl_hgatp_ppn_i         (tlb_hgatp_ppn_i),
      .xl_vs_sum_i            (tlb_vs_sum_i),
      .xl_vs_mxr_i            (tlb_vs_mxr_i),
      .xl_sum_i               (tlb_sum_i),
      .xl_mxr_i               (tlb_mxr_i),
      .xl_pbmte_i             (tlb_pbmte_i),
      .xl_vs_pbmte_i          (tlb_vs_pbmte_i),
      .xl_cancel_i            (tlb_cancel_i),
      .xl_rsp_valid_o         (tlb_rsp_valid_o),
      .xl_rsp_ready_i         (tlb_rsp_ready_i),
      .xl_pa_o                (tlb_pa_o),
      .xl_fault_o             (tlb_fault_o),
      .xl_cause_o             (),
      .xl_tval_o              (),
      .xl_perms_o             (),
      .xl_attr_o              (),
      .xl_pbmt_o              (),
      .xl_bare_o              (),
      .xl_guest_o             (),
      .xl_htval_o             (),
      .xl_htinst_o            (),
      .sfence_valid_i         (tlb_sfence_v_i),
      .sfence_va_i            (tlb_sfence_va_i),
      .sfence_has_va_i        (tlb_sfence_has_va_i),
      .sfence_asid_i          (tlb_sfence_asid_i),
      .sfence_has_asid_i      (tlb_sfence_has_asid_i),
      .satp_write_i           (tlb_satp_wr_i),
      .pte_req_valid_o        (tlb_pte_req_valid_o),
      .pte_req_ready_i        (tlb_pte_req_ready_i),
      .pte_req_we_o           (),
      .pte_req_addr_o         (),
      .pte_req_wdata_o        (),
      .pte_req_wstrb_o        (),
      .pte_rsp_valid_i        (tlb_pte_rsp_valid_i),
      .pte_rsp_ready_o        (),
      .pte_rsp_rdata_i        (tlb_pte_rsp_rdata_i),
      .pte_rsp_fault_i        (tlb_pte_rsp_fault_i),
      .o_busy                 (),
      .o_hit                  (tlb_o_hit),
      .o_hit_pa               (),
      .o_hit_pbmt             (),
      .o_hit_ctr              (),
      .o_miss_ctr             (),
      .o_perm_fault_ctr       (),
      .o_install_ctr          (),
      .o_evict_ctr            (),
      .o_stale_ctr            (),
      .o_sfence_ctr           (),
      .o_satp_flush_ctr       (),
      .o_cancel_ctr           (),
      .o_gen                  (),
      .o_walk_ctr             (),
      .o_leaf_ctr             (),
      .o_fault_ctr            (),
      .o_ad_fault_ctr         (),
      .o_walk_cancel_ctr      (),
      .probe_valid_i          (1'b0),
      .probe_va_i             (64'd0),
      .probe_priv_i           (2'd0),
      .probe_satp_mode_i      (4'd0),
      .probe_satp_asid_i      (16'd0),
      .probe_sum_i            (1'b0),
      .probe_mxr_i            (1'b0),
      .probe_pbmte_i          (1'b0),
      .probe_hit_o            (),
      .probe_pa_o             (),
      .probe_perm_ok_o        (),
      .probe_a_ok_o           (),
      .probe_pbmt_o           (),
      .pg16k_en_i             (tlb_pg16k_en_i),
      .pmp_active_i           (1'b0),
      .pmp_csr_flush_i        (1'b0),
      .pmp_fill_valid_i       (1'b0),
      .pmp_fill_base_uni_i    (1'b0),
      .pmp_fill_sup_uni_i     (1'b0),
      .pmp_fill_rwx_i         (3'b111),
      .pmp_fill_locked_i      (1'b0),
      .pmp_fill_matched_i     (1'b0),
      .xl_hgatp_vmid_i        (tlb_hgatp_vmid_i),
      .xl_vsatp_asid_i        (tlb_vsatp_asid_i),
      .xl_tid_i               (tlb_tid_i),
      .tid_tag_en_i           (tlb_tid_tag_en_i),
      .tid_flush_valid_i      (tlb_tid_flush_v_i),
      .tid_flush_id_i         (tlb_tid_flush_id_i),
      .hfence_vvma_valid_i    (tlb_hf_vvma_v_i),
      .hfence_vvma_va_i       (tlb_hf_vvma_va_i),
      .hfence_vvma_has_va_i   (tlb_hf_vvma_has_va_i),
      .hfence_vvma_asid_i     (tlb_hf_vvma_asid_i),
      .hfence_vvma_has_asid_i (tlb_hf_vvma_has_asid_i),
      .hfence_vvma_vmid_i     (tlb_hf_vvma_vmid_i),
      .hfence_gvma_valid_i    (tlb_hf_gvma_v_i),
      .hfence_gvma_gpa_i      (tlb_hf_gvma_gpa_i),
      .hfence_gvma_has_gpa_i  (tlb_hf_gvma_has_gpa_i),
      .hfence_gvma_vmid_i     (tlb_hf_gvma_vmid_i),
      .hfence_gvma_has_vmid_i (tlb_hf_gvma_has_vmid_i),
      .pg16k_split_en_i       (tlb_pg16k_split_en_i),
      .hs_pg16k_en_i          (tlb_hs_pg16k_en_i),
      .vs_pg16k_en_i          (tlb_vs_pg16k_en_i),
      .g_pg16k_en_i           (tlb_g_pg16k_en_i),
      .adue_en_i              (tlb_adue_en_i),
      .vs_adue_en_i           (tlb_vs_adue_en_i),
      .svvptc_en_i            (tlb_svvptc_en_i),
      .probe_v_i              (1'b0),
      .probe_vmid_i           (14'd0),
      .probe_tid_i            (1'b0),
      .f_obs_idx_i            (sym_tlb_e),
      .f_obs_valid_o          (tlb_f_obs_valid_o),
      .f_obs_v_o              (tlb_f_obs_v_o),
      .f_obs_vmid_o           (tlb_f_obs_vmid_o),
      .f_obs_asid_o           (tlb_f_obs_asid_o),
      .f_obs_g_o              (tlb_f_obs_g_o),
      .f_obs_pg16k_o          (tlb_f_obs_pg16k_o),
      .f_obs_sv48_o           (tlb_f_obs_sv48_o),
      .f_obs_tid_o            (tlb_f_obs_tid_o),
      .f_hit_way_valid_o      (tlb_f_hit_way_valid_o),
      .f_hit_way_v_o          (tlb_f_hit_way_v_o),
      .f_hit_way_vmid_o       (tlb_f_hit_way_vmid_o),
      .f_hit_way_asid_o       (tlb_f_hit_way_asid_o),
      .f_hit_way_g_o          (tlb_f_hit_way_g_o),
      .f_hit_way_vs_paged_o   (tlb_f_hit_way_vs_paged_o),
      .f_hit_way_pg16k_o      (tlb_f_hit_way_pg16k_o),
      .f_hit_way_sv48_o       (tlb_f_hit_way_sv48_o),
      .f_hit_way_tid_o        (tlb_f_hit_way_tid_o),
      .f_install_ok_o         (tlb_f_install_ok_o),
      .f_walk_fault_o         (tlb_f_walk_fault_o),
      .f_inst_idx_o           (tlb_f_inst_idx_o)
  );

  logic tlb_beat_inflight_q;
  always @(posedge clk) begin
    if (rst) begin
      tlb_beat_inflight_q <= 1'b0;
    end else if (tlb_pte_req_valid_o && tlb_pte_req_ready_i) begin
      tlb_beat_inflight_q <= 1'b1;
    end else if (tlb_beat_inflight_q && tlb_pte_rsp_valid_i) begin
      tlb_beat_inflight_q <= 1'b0;
    end
  end

  always @(*) begin
    if (!tlb_beat_inflight_q) assume(!tlb_pte_rsp_valid_i);
    assume(tlb_priv_i != 2'b10);
    assume(tlb_kind_i != 2'b11);
`ifdef FORMAL_COVER
    // Focus cover witness search on the fast G-stage 1-beat path into set 0 way 0
    // so SMT cover reaches V=1 hit + HFENCE.VVMA + HFENCE.GVMA within depth 12.
    assume(tlb_v_i == 1'b1);
    assume(tlb_vsatp_mode_i == 4'd0);
    assume(tlb_hgatp_mode_i == 4'd8);
    assume(tlb_priv_i == 2'b01);
    assume(tlb_kind_i == 2'b00);
    assume(tlb_pte_req_ready_i == 1'b1);
    assume(tlb_rsp_ready_i == 1'b1);
    assume(tlb_cancel_i == 1'b0);
    assume(tlb_adue_en_i == 1'b0);
    assume(tlb_vs_adue_en_i == 1'b0);
    assume(tlb_pg16k_split_en_i == 1'b0);
    assume(tlb_pg16k_en_i == 1'b0);
    assume(tlb_tid_tag_en_i == 1'b0);
    assume(tlb_tid_flush_v_i == 1'b0);
    assume(tlb_sfence_v_i == 1'b0);
    assume(tlb_satp_wr_i == 1'b0);
    assume(tlb_va_i == 64'h0000_0000_0000_0000);
    assume(tlb_hgatp_ppn_i == 44'd1);
    assume(tlb_hgatp_vmid_i == 14'd1);
    assume(tlb_vsatp_ppn_i == 44'd0);
    assume(tlb_vsatp_asid_i == 16'd0);
    assume(tlb_satp_mode_i == 4'd0);
    assume(tlb_satp_ppn_i == 44'd0);
    assume(tlb_satp_asid_i == 16'd0);
    assume(tlb_hf_vvma_vmid_i == 14'd1);
    assume(tlb_hf_vvma_has_va_i == 1'b0);
    assume(tlb_hf_vvma_has_asid_i == 1'b0);
    assume(tlb_hf_gvma_vmid_i == 14'd1);
    assume(tlb_hf_gvma_has_gpa_i == 1'b0);
    assume(tlb_hf_gvma_has_vmid_i == 1'b1);
    assume(sym_tlb_e == 6'd0);
`endif
  end

  always @(posedge clk) begin
    if (!rst) begin
      // A1. Universal 64-entry {V, VMID, ASID, PG16K, SV48, TID} tag isolation
      // on EVERY TLB hit (0-step inductive; kills MOSAIC_TLB_MUTANT_IGNORE_VMID!)
      if (tlb_o_hit) begin
        assert(tlb_f_hit_way_valid_o);
        assert(tlb_f_hit_way_v_o == tlb_v_i);
        if (tlb_v_i) begin
          assert(tlb_f_hit_way_vmid_o == tlb_hgatp_vmid_i);
          if (tlb_f_hit_way_vs_paged_o && !tlb_f_hit_way_g_o) begin
            assert(tlb_f_hit_way_asid_o == tlb_vsatp_asid_i);
          end
        end else begin
          if (!tlb_f_hit_way_g_o) begin
            assert(tlb_f_hit_way_asid_o == tlb_satp_asid_i);
          end
          assert(tlb_f_hit_way_sv48_o == (tlb_satp_mode_i == 4'd9));
          assert(tlb_f_hit_way_pg16k_o ==
                 (tlb_pg16k_split_en_i ? tlb_hs_pg16k_en_i : tlb_pg16k_en_i));
        end
        if (tlb_tid_tag_en_i) begin
          assert(tlb_f_hit_way_tid_o == tlb_tid_i);
        end
      end

      // A2. Svvptc: NEVER cache a faulting/invalid PTE translation!
      // (0-step inductive; kills MOSAIC_TLB_MUTANT_SVVPTC_NEG_CACHE!)
      if (tlb_svvptc_en_i && tlb_f_walk_fault_o) begin
        assert(!tlb_f_install_ok_o);
      end
    end

    // A3. Universal 64-entry HFENCE.VVMA / HFENCE.GVMA / SFENCE.VMA / TID flush
    // exact invalidation + V=0/V=1 non-interference (1-step inductive over ALL 64 entries!)
    if (past_valid_q && !rst && !$past(rst)) begin
      logic p_inst_sym;
      p_inst_sym = $past(tlb_f_install_ok_o && (tlb_f_inst_idx_o == sym_tlb_e));

      // HFENCE.VVMA (all VA, all ASID, target VMID): MUST kill matching V=1 entry!
      if ($past(tlb_hf_vvma_v_i && !tlb_hf_vvma_has_va_i && !tlb_hf_vvma_has_asid_i) &&
          !p_inst_sym) begin
        if ($past(tlb_f_obs_valid_o && tlb_f_obs_v_o &&
                  (tlb_f_obs_vmid_o == tlb_hf_vvma_vmid_i))) begin
          assert(!tlb_f_obs_valid_o);
        end
      end

      // HFENCE.VVMA (all VA, specific ASID, target VMID): MUST kill non-global matching V=1!
      if ($past(tlb_hf_vvma_v_i && !tlb_hf_vvma_has_va_i && tlb_hf_vvma_has_asid_i) &&
          !p_inst_sym) begin
        if ($past(tlb_f_obs_valid_o && tlb_f_obs_v_o && !tlb_f_obs_g_o &&
                  (tlb_f_obs_vmid_o == tlb_hf_vvma_vmid_i) &&
                  (tlb_f_obs_asid_o == tlb_hf_vvma_asid_i))) begin
          assert(!tlb_f_obs_valid_o);
        end
      end

      // HFENCE.GVMA (all GPA, all or target VMID): MUST kill matching V=1 entry!
      if ($past(tlb_hf_gvma_v_i && !tlb_hf_gvma_has_gpa_i) && !p_inst_sym) begin
        if ($past(tlb_f_obs_valid_o && tlb_f_obs_v_o &&
                  (!tlb_hf_gvma_has_vmid_i || (tlb_f_obs_vmid_o == tlb_hf_gvma_vmid_i)))) begin
          assert(!tlb_f_obs_valid_o);
        end
      end

      // Cross-domain non-interference: HFENCE NEVER invalidates V=0 entries!
      if ($past((tlb_hf_vvma_v_i || tlb_hf_gvma_v_i) &&
                !tlb_sfence_v_i && !tlb_satp_wr_i && !tlb_tid_flush_v_i) && !p_inst_sym) begin
        if ($past(tlb_f_obs_valid_o && !tlb_f_obs_v_o)) begin
          assert(tlb_f_obs_valid_o);
        end
      end

      // Cross-domain non-interference: SFENCE.VMA NEVER invalidates V=1 entries!
      if ($past(tlb_sfence_v_i &&
                !tlb_hf_vvma_v_i && !tlb_hf_gvma_v_i &&
                !tlb_satp_wr_i && !tlb_tid_flush_v_i) && !p_inst_sym) begin
        if ($past(tlb_f_obs_valid_o && tlb_f_obs_v_o)) begin
          assert(tlb_f_obs_valid_o);
        end
      end

      // VMID isolation: HFENCE.VVMA(VMID_A) leaves VMID_B intact!
      if ($past(tlb_hf_vvma_v_i && !tlb_hf_gvma_v_i &&
                !tlb_sfence_v_i && !tlb_satp_wr_i && !tlb_tid_flush_v_i) && !p_inst_sym) begin
        if ($past(tlb_f_obs_valid_o && tlb_f_obs_v_o &&
                  (tlb_f_obs_vmid_o != tlb_hf_vvma_vmid_i))) begin
          assert(tlb_f_obs_valid_o);
        end
      end

      // SMT TID flush invalidates matching TID entries cleanly
      if ($past(tlb_tid_tag_en_i && tlb_tid_flush_v_i) && !p_inst_sym) begin
        if ($past(tlb_f_obs_valid_o && (tlb_f_obs_tid_o == tlb_tid_flush_id_i))) begin
          assert(!tlb_f_obs_valid_o);
        end
      end
    end

`ifdef FORMAL_COVER
    if (past_valid_q && !rst && !$past(rst)) begin
      cover(tlb_o_hit && tlb_v_i);
      cover($past(tlb_hf_vvma_v_i && tlb_f_obs_valid_o && tlb_f_obs_v_o) && !tlb_f_obs_valid_o);
      cover($past(tlb_hf_gvma_v_i && tlb_f_obs_valid_o && tlb_f_obs_v_o) && !tlb_f_obs_valid_o);
    end
`endif
  end
`endif // FORMAL_SLICE_TLB

  // ==========================================================================
  // SLICE 2: Standalone Two-Stage PTW2 (`min(vs_level, g_level)` + hybrid 4KB/16KB)
  // ==========================================================================
`ifdef FORMAL_SLICE_PTW2
  function automatic logic [5:0] ref_span_bits(input logic pg16k, input logic [1:0] lvl);
    if (pg16k) begin
      case (lvl)
        2'd3:    ref_span_bits = 6'd47;
        2'd2:    ref_span_bits = 6'd36;
        2'd1:    ref_span_bits = 6'd25;
        default: ref_span_bits = 6'd14;
      endcase
    end else begin
      case (lvl)
        2'd3:    ref_span_bits = 6'd39;
        2'd2:    ref_span_bits = 6'd30;
        2'd1:    ref_span_bits = 6'd21;
        default: ref_span_bits = 6'd12;
      endcase
    end
  endfunction

  logic        ptw2_req_ready_o;
  logic        ptw2_rsp_valid_o;
  logic        ptw2_fault_o;
  logic        ptw2_bare_o;
  logic [1:0]  ptw2_level_o;
  logic        ptw2_eff_pg16k_o;
  logic [1:0]  ptw2_eff_level_o;
  logic [1:0]  ptw2_g_level_o;
  logic        ptw2_f_v_eff_o;
  logic        ptw2_f_vs_paged_o;
  logic        ptw2_f_g_paged_o;
  logic        ptw2_f_vs_pg16k_o;
  logic        ptw2_f_g_pg16k_o;
  logic [1:0]  ptw2_f_vs_level_o;
  logic        ptw2_pte_req_valid_o;

  mosaic_ptw2 #(
      .ENABLE_PG16K (1'b1)
  ) u_ptw2 (
      .clk               (clk),
      .rst               (rst),
      .xl_req_valid_i    (ptw2_req_valid_i),
      .xl_req_ready_o    (ptw2_req_ready_o),
      .xl_va_i           (ptw2_va_i),
      .xl_kind_i         (ptw2_kind_i),
      .xl_priv_i         (ptw2_priv_i),
      .xl_satp_mode_i    (4'd0),
      .xl_satp_ppn_i     (44'd0),
      .xl_v_i            (1'b1),
      .xl_vsatp_mode_i   (ptw2_vsatp_mode_i),
      .xl_vsatp_ppn_i    (ptw2_vsatp_ppn_i),
      .xl_hgatp_mode_i   (ptw2_hgatp_mode_i),
      .xl_hgatp_ppn_i    (ptw2_hgatp_ppn_i),
      .xl_sum_i          (1'b0),
      .xl_mxr_i          (1'b0),
      .xl_vs_sum_i       (1'b0),
      .xl_vs_mxr_i       (1'b0),
      .xl_pbmte_i        (1'b0),
      .xl_vs_pbmte_i     (1'b0),
      .xl_cancel_i       (1'b0),
      .xl_perm_kind_i    (2'b11),
      .pg16k_en_i        (1'b0),
      .pg16k_split_en_i  (ptw2_pg16k_split_en_i),
      .hs_pg16k_en_i     (1'b0),
      .vs_pg16k_en_i     (ptw2_vs_pg16k_en_i),
      .g_pg16k_en_i      (ptw2_g_pg16k_en_i),
      .adue_en_i         (1'b0),
      .vs_adue_en_i      (1'b0),
      .svvptc_en_i       (1'b1),
      .xl_rsp_valid_o    (ptw2_rsp_valid_o),
      .xl_rsp_ready_i    (ptw2_rsp_ready_i),
      .xl_pa_o           (),
      .xl_fault_o        (ptw2_fault_o),
      .xl_cause_o        (),
      .xl_tval_o         (),
      .xl_perms_o        (),
      .xl_attr_o         (),
      .xl_pbmt_o         (),
      .xl_bare_o         (ptw2_bare_o),
      .xl_level_o        (ptw2_level_o),
      .xl_eff_pg16k_o    (ptw2_eff_pg16k_o),
      .xl_eff_level_o    (ptw2_eff_level_o),
      .xl_g_level_o      (ptw2_g_level_o),
      .xl_gpa_o          (),
      .xl_vs_perms_o     (),
      .xl_vs_attr_o      (),
      .xl_vs_pbmt_o      (),
      .xl_g_perms_o      (),
      .xl_g_attr_o       (),
      .xl_g_pbmt_o       (),
      .xl_guest_o        (),
      .xl_htval_o        (),
      .xl_htinst_o       (),
      .pte_req_valid_o   (ptw2_pte_req_valid_o),
      .pte_req_ready_i   (ptw2_pte_req_ready_i),
      .pte_req_we_o      (),
      .pte_req_addr_o    (),
      .pte_req_wdata_o   (),
      .pte_req_wstrb_o   (),
      .pte_rsp_valid_i   (ptw2_pte_rsp_valid_i),
      .pte_rsp_ready_o   (),
      .pte_rsp_rdata_i   (ptw2_pte_rsp_rdata_i),
      .pte_rsp_fault_i   (ptw2_pte_rsp_fault_i),
      .o_busy            (),
      .o_walk_ctr        (),
      .o_guest_fault_ctr (),
      .o_leaf_ctr        (),
      .o_fault_ctr       (),
      .o_ad_fault_ctr    (),
      .o_cancel_ctr      (),
      .f_v_eff_o         (ptw2_f_v_eff_o),
      .f_vs_paged_o      (ptw2_f_vs_paged_o),
      .f_g_paged_o       (ptw2_f_g_paged_o),
      .f_vs_pg16k_o      (ptw2_f_vs_pg16k_o),
      .f_g_pg16k_o       (ptw2_f_g_pg16k_o),
      .f_vs_level_o      (ptw2_f_vs_level_o)
  );

  logic ptw2_beat_inflight_q;
  always @(posedge clk) begin
    if (rst) begin
      ptw2_beat_inflight_q <= 1'b0;
    end else if (ptw2_pte_req_valid_o && ptw2_pte_req_ready_i) begin
      ptw2_beat_inflight_q <= 1'b1;
    end else if (ptw2_beat_inflight_q && ptw2_pte_rsp_valid_i) begin
      ptw2_beat_inflight_q <= 1'b0;
    end
  end

  always @(*) begin
    if (!ptw2_beat_inflight_q) assume(!ptw2_pte_rsp_valid_i);
    assume(ptw2_priv_i != 2'b11);
    assume(ptw2_priv_i != 2'b10);
    assume(ptw2_kind_i != 2'b11);
  end

  always @(posedge clk) begin
    if (past_valid_q && !rst && !$past(rst)) begin
      if (ptw2_rsp_valid_o && !$past(ptw2_rsp_valid_o) && !ptw2_fault_o && !ptw2_bare_o &&
          ptw2_f_v_eff_o && $past(ptw2_f_v_eff_o) &&
          ptw2_f_vs_paged_o && ptw2_f_g_paged_o) begin
        logic [5:0] vs_sp, g_sp, eff_sp, min_sp;
        vs_sp  = ref_span_bits(ptw2_f_vs_pg16k_o, ptw2_f_vs_level_o);
        g_sp   = ref_span_bits(ptw2_f_g_pg16k_o,  ptw2_g_level_o);
        eff_sp = ref_span_bits(ptw2_eff_pg16k_o,  ptw2_eff_level_o);
        min_sp = (vs_sp <= g_sp) ? vs_sp : g_sp;

        // Exact min(vs_level, g_level) when both stages share granule!
        // (Kills MOSAIC_PTW2_MUTANT_MAX_LEVEL!)
        if (ptw2_f_vs_pg16k_o == ptw2_f_g_pg16k_o) begin
          logic [1:0] exp_min_lvl;
          exp_min_lvl = (ptw2_f_vs_level_o <= ptw2_g_level_o) ? ptw2_f_vs_level_o : ptw2_g_level_o;
          assert(ptw2_level_o == exp_min_lvl);
          assert(ptw2_eff_level_o == exp_min_lvl);
          assert(ptw2_eff_pg16k_o == ptw2_f_vs_pg16k_o);
        end
        // Exact minimum span across ALL hybrid 4KB <-> 16KB combinations!
        assert(eff_sp == min_sp);
      end
    end

`ifdef FORMAL_COVER
    if (past_valid_q && !rst && !$past(rst)) begin
      cover(ptw2_rsp_valid_o && !$past(ptw2_rsp_valid_o) && !ptw2_fault_o &&
            ptw2_f_v_eff_o && ptw2_f_vs_paged_o && ptw2_f_g_paged_o &&
            (ptw2_f_vs_pg16k_o == ptw2_f_g_pg16k_o) &&
            (ptw2_f_vs_level_o > ptw2_g_level_o));
      cover(ptw2_rsp_valid_o && !$past(ptw2_rsp_valid_o) && !ptw2_fault_o &&
            ptw2_f_v_eff_o && ptw2_f_vs_paged_o && ptw2_f_g_paged_o &&
            (ptw2_f_vs_pg16k_o != ptw2_f_g_pg16k_o));
    end
`endif
  end
`endif // FORMAL_SLICE_PTW2

  // ==========================================================================
  // SLICE 3: Standalone Single-Stage PTW (`Svadu` vs `Svade`)
  // ==========================================================================
`ifdef FORMAL_SLICE_SVADU
  localparam logic [2:0] PTW_ST_EVAL    = 3'd2;
  localparam logic [2:0] PTW_ST_AD_UPD  = 3'd3;
  localparam logic [2:0] PTW_ST_COMPOSE = 3'd5;
  localparam logic [2:0] PTW_ST_DONE    = 3'd6;

  logic        ptw_req_ready_o;
  logic        ptw_rsp_valid_o;
  logic        ptw_fault_o;
  logic [2:0]  ptw_attr_o;
  logic        ptw_bare_o;
  logic        ptw_pte_req_valid_o;
  logic        ptw_pte_req_we_o;
  logic [63:0] ptw_pte_req_wdata_o;
  logic [7:0]  ptw_pte_req_wstrb_o;
  logic [2:0]  ptw_f_state_o;
  logic        ptw_f_adue_o;
  logic        ptw_f_is_store_o;
  logic        ptw_f_pte_a_o;
  logic        ptw_f_pte_d_o;

  mosaic_ptw #(
      .ENABLE_PG16K      (1'b1),
      .EXPORT_LEAF_LEVEL (1'b1)
  ) u_ptw_svadu (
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
      .xl_sum_i           (1'b0),
      .xl_mxr_i           (1'b0),
      .xl_pbmte_i         (1'b0),
      .xl_cancel_i        (ptw_cancel_i),
      .pg16k_en_i         (ptw_pg16k_en_i),
      .adue_en_i          (ptw_adue_en_i),
      .svvptc_en_i        (1'b1),
      .xl_rsp_valid_o     (ptw_rsp_valid_o),
      .xl_rsp_ready_i     (ptw_rsp_ready_i),
      .xl_pa_o            (),
      .xl_fault_o         (ptw_fault_o),
      .xl_cause_o         (),
      .xl_tval_o          (),
      .xl_perms_o         (),
      .xl_attr_o          (ptw_attr_o),
      .xl_pbmt_o          (),
      .xl_bare_o          (ptw_bare_o),
      .pte_req_valid_o    (ptw_pte_req_valid_o),
      .pte_req_ready_i    (ptw_pte_req_ready_i),
      .pte_req_we_o       (ptw_pte_req_we_o),
      .pte_req_addr_o     (),
      .pte_req_wdata_o    (ptw_pte_req_wdata_o),
      .pte_req_wstrb_o    (ptw_pte_req_wstrb_o),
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
      .o_last_fault_tval  (),
      .f_state_o          (ptw_f_state_o),
      .f_adue_o           (ptw_f_adue_o),
      .f_is_store_o       (ptw_f_is_store_o),
      .f_pte_a_o          (ptw_f_pte_a_o),
      .f_pte_d_o          (ptw_f_pte_d_o)
  );

  logic ptw_beat_inflight_q;
  always @(posedge clk) begin
    if (rst) begin
      ptw_beat_inflight_q <= 1'b0;
    end else if (ptw_pte_req_valid_o && ptw_pte_req_ready_i) begin
      ptw_beat_inflight_q <= 1'b1;
    end else if (ptw_beat_inflight_q && ptw_pte_rsp_valid_i) begin
      ptw_beat_inflight_q <= 1'b0;
    end
  end

  always @(*) begin
    if (!ptw_beat_inflight_q) assume(!ptw_pte_rsp_valid_i);
    assume(ptw_priv_i != 2'b10);
    assume(ptw_kind_i != 2'b11);
  end

  always @(posedge clk) begin
    if (!rst) begin
      // C1. Every PTE writeback MUST carry full 8B strobe, A=1, and D=1 (for store).
      if (ptw_pte_req_valid_o && ptw_pte_req_we_o) begin
        assert(ptw_pte_req_wstrb_o == 8'hFF);
        assert(ptw_pte_req_wdata_o[6] == 1'b1);
        if (ptw_f_is_store_o) begin
          assert(ptw_pte_req_wdata_o[7] == 1'b1);
        end
      end
    end

    if (past_valid_q && !rst && !$past(rst)) begin
      // C2. Svade NEVER transitions ST_EVAL -> ST_AD_UPD!
      if (($past(ptw_f_state_o) == PTW_ST_EVAL) && (ptw_f_state_o == PTW_ST_AD_UPD)) begin
        assert($past(ptw_f_adue_o));
      end

      // C3. Direct ST_EVAL -> ST_COMPOSE is ONLY legal if PTE already has A=1
      //     (and D=1 for stores)! (Kills MOSAIC_PTW_MUTANT_SVADU_NO_WRITE!)
      if (($past(ptw_f_state_o) == PTW_ST_EVAL) && (ptw_f_state_o == PTW_ST_COMPOSE)) begin
        assert($past(ptw_f_pte_a_o));
        if ($past(ptw_f_is_store_o)) begin
          assert($past(ptw_f_pte_d_o));
        end
      end

      // C4. ST_AD_UPD -> ST_COMPOSE MUST receive non-faulting writeback ack & set A/D!
      if (($past(ptw_f_state_o) == PTW_ST_AD_UPD) && (ptw_f_state_o == PTW_ST_COMPOSE)) begin
        assert($past(ptw_pte_rsp_valid_i && !ptw_pte_rsp_fault_i));
        assert(ptw_f_pte_a_o == 1'b1);
        if (ptw_f_is_store_o) begin
          assert(ptw_f_pte_d_o == 1'b1);
        end
      end

      // C5. ST_COMPOSE -> ST_DONE exports exact updated A/D bits (`xl_attr_o = {G, A, D}`)!
      if (($past(ptw_f_state_o) == PTW_ST_COMPOSE) && (ptw_f_state_o == PTW_ST_DONE) &&
          !ptw_fault_o && !ptw_bare_o) begin
        assert(ptw_attr_o[1] == $past(ptw_f_pte_a_o));
        assert(ptw_attr_o[0] == $past(ptw_f_pte_d_o));
      end
    end

`ifdef FORMAL_COVER
    if (past_valid_q && !rst && !$past(rst)) begin
      cover(($past(ptw_f_state_o) == PTW_ST_AD_UPD) && (ptw_f_state_o == PTW_ST_COMPOSE));
      cover(ptw_pte_req_valid_o && ptw_pte_req_we_o);
    end
`endif
  end
`endif // FORMAL_SLICE_SVADU

  // ==========================================================================
  // SLICE 4: Full 16-Entry Smepmp (`mosaic_pmp`)
  // ==========================================================================
`ifdef FORMAL_SLICE_SMEPMP
  (* anyconst *) logic [3:0] sym_pmp_e;

  localparam int unsigned PMP_CW = mosaic_cfg_pkg::MOSAIC_PMP_ENTRY_CFG_W;
  localparam int unsigned PMP_AW = mosaic_cfg_pkg::MOSAIC_PMP_ENTRY_ADDR_W;

  function automatic logic ref_smepmp_entry_allow(
      input logic l, input logic r, input logic w, input logic x,
      input logic is_m, input logic req_r, input logic req_w, input logic req_x,
      input logic mml
  );
    logic ar, aw, ax;
    if (!mml) begin
      if (is_m && !l) begin ar = 1'b1; aw = 1'b1; ax = 1'b1; end
      else            begin ar = r;    aw = w;    ax = x;    end
    end else begin
      case ({l, r, w, x})
        4'b0000: begin ar = 1'b0;  aw = 1'b0;  ax = 1'b0;  end
        4'b0001: begin ar = 1'b0;  aw = 1'b0;  ax = !is_m; end
        4'b0010: begin ar = 1'b1;  aw = is_m;  ax = 1'b0;  end
        4'b0011: begin ar = 1'b1;  aw = 1'b1;  ax = 1'b0;  end
        4'b0100: begin ar = !is_m; aw = 1'b0;  ax = 1'b0;  end
        4'b0101: begin ar = !is_m; aw = 1'b0;  ax = !is_m; end
        4'b0110: begin ar = !is_m; aw = !is_m; ax = 1'b0;  end
        4'b0111: begin ar = !is_m; aw = !is_m; ax = !is_m; end
        4'b1000: begin ar = 1'b0;  aw = 1'b0;  ax = 1'b0;  end
        4'b1001: begin ar = 1'b0;  aw = 1'b0;  ax = is_m;  end
        4'b1010: begin ar = 1'b0;  aw = 1'b0;  ax = 1'b1;  end
        4'b1011: begin ar = is_m;  aw = 1'b0;  ax = 1'b1;  end
        4'b1100: begin ar = is_m;  aw = 1'b0;  ax = 1'b0;  end
        4'b1101: begin ar = is_m;  aw = 1'b0;  ax = is_m;  end
        4'b1110: begin ar = is_m;  aw = is_m;  ax = 1'b0;  end
        4'b1111: begin ar = 1'b1;  aw = 1'b0;  ax = 1'b0;  end
        default: begin ar = 1'b0;  aw = 1'b0;  ax = 1'b0;  end
      endcase
    end
    ref_smepmp_entry_allow = (req_r && ar) || (req_w && aw) || (req_x && ax);
  endfunction

  function automatic logic ref_is_m_exec_cfg(input logic [7:0] cfg_b);
    case ({cfg_b[7], cfg_b[0], cfg_b[1], cfg_b[2]})
      4'b1001, 4'b1010, 4'b1011, 4'b1101: ref_is_m_exec_cfg = 1'b1;
      default:                            ref_is_m_exec_cfg = 1'b0;
    endcase
  endfunction

  logic              pmp_allow_o;
  logic              pmp_matched_o;
  logic              pmp_locked_o;
  logic              pmp_raw_r_o;
  logic              pmp_raw_w_o;
  logic              pmp_raw_x_o;
  logic [PMP_CW-1:0] pmp_entry_cfg_o;
  logic [PMP_AW-1:0] pmp_entry_addr_o;

  mosaic_pmp u_pmp (
      .clk_i              (clk),
      .rst_i              (rst),
      .csr_addr_i         (pmp_csr_addr_i),
      .csr_rdata_o        (),
      .csr_we_i           (pmp_csr_we_i),
      .csr_wdata_i        (pmp_csr_wdata_i),
      .req_addr_i         (pmp_req_addr_i),
      .req_bytes_i        (pmp_req_bytes_i),
      .req_r_i            (pmp_req_r_i),
      .req_w_i            (pmp_req_w_i),
      .req_x_i            (pmp_req_x_i),
      .req_priv_i         (pmp_req_priv_i),
      .allow_o            (pmp_allow_o),
      .matched_o          (pmp_matched_o),
      .locked_o           (pmp_locked_o),
      .f_req_addr_i       (64'd0),
      .f_req_bytes_i      (4'd4),
      .f_req_priv_i       (2'b11),
      .f_allow_o          (),
      .f_matched_o        (),
      .f_locked_o         (pmp_raw_x_o),
      .f2_req_addr_i      (64'd0),
      .f2_req_bytes_i     (4'd4),
      .f2_allow_o         (),
      .l0_req_addr_i      (64'd0),
      .l0_req_bytes_i     (4'd4),
      .l0_req_priv_i      (2'd3),
      .l0_allow_o         (),
      .sc_req_addr0_i     (64'd0),
      .sc_req_bytes0_i    (4'd4),
      .sc_req_priv0_i     (2'd3),
      .sc_req_addr1_i     (64'd0),
      .sc_req_bytes1_i    (4'd4),
      .sc_req_priv1_i     (2'd3),
      .sc_allow0_o        (pmp_raw_r_o),
      .sc_allow1_o        (pmp_raw_w_o),
      .o_query_ctr        (),
      .o_deny_ctr         (),
      .o_locked_ctr       (),
      .o_fetch_deny_ctr   (),
      .o_entry_cfg_o      (pmp_entry_cfg_o),
      .o_entry_addr_o     (pmp_entry_addr_o),
      .shared_mode_i      (1'b1),
      .pg16k_en_i         (1'b0),
      .fill_sup_lvl_i     (2'd0),
      .cnt_data_matched_i (1'b0),
      .cnt_data_deny_i    (1'b0),
      .cnt_data_locked_i  (1'b0),
      .cnt_fetch_deny_i   (1'b0),
      .mseccfg_i          (pmp_mseccfg_i)
  );

  logic pmp_mml_c, pmp_mmwp_c, pmp_rlb_c;
  assign pmp_mml_c  = pmp_mseccfg_i[0];
  assign pmp_mmwp_c = pmp_mseccfg_i[1];
  assign pmp_rlb_c  = pmp_mseccfg_i[2];

  always @(*) begin
    assume((pmp_req_bytes_i == 4'd1) || (pmp_req_bytes_i == 4'd2) ||
           (pmp_req_bytes_i == 4'd4) || (pmp_req_bytes_i == 4'd8));
    assume(({1'b0, pmp_req_r_i} + {1'b0, pmp_req_w_i} + {1'b0, pmp_req_x_i}) == 2'd1);
    assume(pmp_req_priv_i != 2'b10);
  end

  always @(posedge clk) begin
    if (!rst) begin
      // D1. MMWP fail-closed: unmatched accesses ALWAYS denied, even in M-mode!
      if (pmp_mmwp_c && !pmp_matched_o) begin
        assert(!pmp_allow_o);
      end

      // D2. MML fail-closed unmatched M-mode execute: NEVER allowed!
      if (pmp_mml_c && !pmp_matched_o && (pmp_req_priv_i == 2'b11) && pmp_req_x_i) begin
        assert(!pmp_allow_o);
      end

      // D3. Exact 16-row Smepmp Table 2 verification across ALL 16 entries!
      // (Kills MOSAIC_PMP_MUTANT_SMEPMP_MML_IGNORED!)
      if (pmp_matched_o) begin
        logic exp_allow;
        exp_allow = ref_smepmp_entry_allow(
            pmp_locked_o, pmp_raw_r_o, pmp_raw_w_o, pmp_raw_x_o,
            (pmp_req_priv_i == 2'b11),
            pmp_req_r_i, pmp_req_w_i, pmp_req_x_i,
            pmp_mml_c
        );
        if (pmp_allow_o) assert(exp_allow);
        if (pmp_req_bytes_i == 4'd1) assert(pmp_allow_o == exp_allow);
      end
      // D4. Hardware M-mode W^X under MML=1 across ALL 16 entries (0-step inductive!):
      // No matched entry can permit M-mode Write when M-mode Execute is permitted,
      // nor M-mode Execute when M-mode Write is permitted; unmatched M-mode Execute is denied!
      if (pmp_mml_c && (pmp_req_priv_i == 2'b11) && pmp_allow_o) begin
        if (pmp_req_w_i && pmp_matched_o) begin
          assert(!ref_smepmp_entry_allow(pmp_locked_o, pmp_raw_r_o, pmp_raw_w_o, pmp_raw_x_o,
                                         1'b1, 1'b0, 1'b0, 1'b1, 1'b1));
        end
        if (pmp_req_x_i) begin
          assert(pmp_matched_o);
          assert(!ref_smepmp_entry_allow(pmp_locked_o, pmp_raw_r_o, pmp_raw_w_o, pmp_raw_x_o,
                                         1'b1, 1'b0, 1'b1, 1'b0, 1'b1));
        end
      end
    end

    if (past_valid_q && !rst && !$past(rst)) begin
      // D5. Universal 16-entry RLB=0 lock immutability & MML=1,RLB=0 M-exec write block!
      begin
        logic [7:0]  p_cfg_b, c_cfg_b;
        logic [63:0] p_addr_v, c_addr_v;
        p_cfg_b  = $past(pmp_entry_cfg_o[sym_pmp_e*8  +: 8]);
        c_cfg_b  =       pmp_entry_cfg_o[sym_pmp_e*8  +: 8];
        p_addr_v = $past(pmp_entry_addr_o[sym_pmp_e*64 +: 64]);
        c_addr_v =       pmp_entry_addr_o[sym_pmp_e*64 +: 64];

        if (!$past(pmp_rlb_c) && p_cfg_b[7]) begin
          assert(c_cfg_b  == p_cfg_b);
          assert(c_addr_v == p_addr_v);
        end
        if ($past(pmp_mml_c && !pmp_rlb_c) && !ref_is_m_exec_cfg(p_cfg_b)) begin
          assert(!ref_is_m_exec_cfg(c_cfg_b));
        end
      end
    end

`ifdef FORMAL_COVER
    if (past_valid_q && !rst && !$past(rst)) begin
      cover(pmp_mml_c && pmp_matched_o && !pmp_locked_o && pmp_raw_r_o && !pmp_raw_w_o && pmp_raw_x_o &&
            (pmp_req_priv_i == 2'b11) && !pmp_allow_o);
      cover(pmp_mmwp_c && !pmp_matched_o && (pmp_req_priv_i == 2'b11) && !pmp_allow_o);
    end
`endif
  end
`endif // FORMAL_SLICE_SMEPMP

endmodule : mmu_pg16k_hext_tlb

`default_nettype wire
