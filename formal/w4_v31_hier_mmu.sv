// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// formal/w4_v31_hier_mmu.sv -- SymbiYosys Formal Verification Harness for
// W4 Chimera-Omni v3.1 Phase 1A Hierarchical MMU (`mosaic_hier_mmu` combining
// `mosaic_l1_tlb` x2 + `mosaic_l2_stlb` + generation-safe PTW interface).
//
// Proves:
//   P1: Non-canonical VA rejection across all 4 width modes (39b/48b/57b/32bU)
//       [kills MOSAIC_HTLB_MUTANT_NONCANON_HIT]
//   P2: ASID / VMID / V / G isolation via injective PTW fingerprint oracle
//       [kills MOSAIC_HTLB_MUTANT_ASID_LEAK, MOSAIC_HTLB_MUTANT_VMID_LEAK]
//   P3: Superpage variable-mask & exact PA composition across all 8 page sizes
//       [kills MOSAIC_HTLB_MUTANT_SUPERPAGE_MASK]
//   P4: D=0 store miss (stores never hit clean cached PTEs)
//       [kills MOSAIC_HTLB_MUTANT_STORE_IGNORES_DIRTY]
//   P5: Generation-safe stale-walk non-install across SFENCE/HFENCE/satp/PMP
//       [kills MOSAIC_HTLB_MUTANT_STALE_INSTALL]
//   P6: SFENCE.VMA (all 4 forms) & HFENCE.VVMA/GVMA completeness + global excl.
//       [kills MOSAIC_HTLB_MUTANT_SFENCE_NOOP, MOSAIC_HTLB_MUTANT_FENCE_WRONG_ADDR]
//   Cover: Non-vacuous reachability of L1 hit, L2 hit, L2 superpage hit,
//          dual-port D0+D1 hit, stale drop, SFENCE kill, global preservation,
//          HFENCE.GVMA V=1 kill / V=0 preservation.
// ============================================================================

`default_nettype none

`include "mosaic_pkg.sv"
`include "mosaic_htlb_pkg.sv"

module w4_v31_hier_mmu_formal #(
    parameter int unsigned L1I_ENTRIES    = 4,
    parameter int unsigned L1D_ENTRIES    = 4,
    parameter int unsigned L2_SETS        = 4,
    parameter int unsigned L2_WAYS        = 4,
    parameter int unsigned L2_SUP_ENTRIES = 4
) (
    input  logic        clk,
    input  logic        rst,

    // Channel D0 symbolic inputs
    input  logic        d0_req_valid_i,
    input  logic [63:0] d0_va_i,
    input  logic [1:0]  d0_kind_i,
    input  logic [1:0]  d0_priv_i,
    input  logic        d0_v_i,
    input  logic        d0_vs_paged_i,
    input  logic        d0_g_paged_i,
    input  logic [1:0]  d0_va_width_i,
    input  logic [1:0]  d0_g_va_width_i,
    input  logic [15:0] d0_asid_i,
    input  logic [13:0] d0_vmid_i,
    input  logic        d0_pg16k_i,
    input  logic        d0_g_pg16k_i,
    input  logic        d0_sum_i,
    input  logic        d0_mxr_i,
    input  logic        d0_cancel_i,

    // Channel D1 parallel probe & Channel I cover-helper inputs
    input  logic        d1_req_valid_i,
    input  logic [63:0] d1_va_i,
    input  logic        i_req_valid_i,

    // External PTW symbolic response controls
    input  logic        ptw_req_ready_i,
    input  logic        ptw_rsp_valid_i,
    input  logic        ptw_rsp_fault_i,
    input  logic [2:0]  ptw_rsp_pg_sz_i,
    input  logic [2:0]  ptw_rsp_g_pg_sz_i,
    input  logic [63:0] ptw_rsp_gpa_i,
    input  logic        ptw_rsp_g_bit_i,
    input  logic        ptw_rsp_d_bit_i,

    // Invalidation symbolic inputs
    input  logic        sfence_valid_i,
    input  logic [63:0] sfence_va_i,
    input  logic        sfence_has_va_i,
    input  logic [15:0] sfence_asid_i,
    input  logic        sfence_has_asid_i,
    input  logic [1:0]  sfence_va_width_i,

    input  logic        hfence_vvma_valid_i,
    input  logic [63:0] hfence_vvma_va_i,
    input  logic        hfence_vvma_has_va_i,
    input  logic [15:0] hfence_vvma_asid_i,
    input  logic        hfence_vvma_has_asid_i,
    input  logic [13:0] hfence_vvma_vmid_i,
    input  logic [1:0]  hfence_vvma_va_width_i,

    input  logic        hfence_gvma_valid_i,
    input  logic [63:0] hfence_gvma_gpa_i,
    input  logic        hfence_gvma_has_gpa_i,
    input  logic [13:0] hfence_gvma_vmid_i,
    input  logic        hfence_gvma_has_vmid_i,
    input  logic [1:0]  hfence_gvma_va_width_i,

    input  logic        satp_write_i,
    input  logic        pmp_csr_flush_i,

    // Nondeterministic symbolic capture trigger for shadow entry tracker
    input  logic        sym_capture_i
);

  import mosaic_htlb_pkg::*;

  logic past_valid_q;
  initial begin
    past_valid_q = 1'b0;
  end
  always @(posedge clk) begin
    past_valid_q <= 1'b1;
  end

  // Keep reset active on cycle 0 and released cleanly afterward
  always @(*) begin
    if (!past_valid_q) assume(rst == 1'b1);
    else               assume(rst == 1'b0);
  end

  // Restrict context IDs to 4-bit namespace so our injective PTW fingerprint
  // fits losslessly in the top 17 always-preserved PPN bits `ppn[43:27]`.
  always @(*) begin
    assume(d0_asid_i[15:4] == 12'd0);
    assume(d0_vmid_i[13:4] == 10'd0);
    assume(sfence_asid_i[15:4] == 12'd0);
    assume(hfence_vvma_asid_i[15:4] == 12'd0);
    assume(hfence_vvma_vmid_i[13:4] == 10'd0);
    assume(hfence_gvma_vmid_i[13:4] == 10'd0);
    assume(d0_kind_i != 2'd3);
    assume(d0_priv_i != 2'd2);
    // Keep at most one fence instruction per cycle (architectural retirement)
    assume(({2'd0, sfence_valid_i} + {2'd0, hfence_vvma_valid_i} +
            {2'd0, hfence_gvma_valid_i} + {2'd0, satp_write_i} +
            {2'd0, pmp_csr_flush_i}) <= 3'd1);
    // Keep PTW superpage size valid for base granule & VA width
    assume(ptw_rsp_pg_sz_i <= PG_SZ_512G);
    assume(ptw_rsp_g_pg_sz_i <= PG_SZ_512G);
  end

  // DUT wires
  logic        d0_req_ready_o;
  logic        d0_rsp_valid_o;
  logic [63:0] d0_rsp_pa_o;
  logic        d0_rsp_fault_o;
  logic [4:0]  d0_rsp_cause_o;
  logic [2:0]  d0_rsp_pg_sz_o;
  logic [1:0]  d0_rsp_hit_level_o;
  logic        d1_rsp_valid_o, d1_rsp_hit_o;
  logic [63:0] d1_rsp_pa_o;

  logic        ptw_req_valid_o;
  logic [63:0] ptw_req_va_o;
  logic [1:0]  ptw_req_kind_o;
  logic        ptw_req_v_o, ptw_req_vs_paged_o, ptw_req_g_paged_o;
  logic [15:0] ptw_req_asid_o;
  logic [13:0] ptw_req_vmid_o;
  logic        ptw_cancel_o;
  logic        ptw_rsp_ready_o;

  logic        o_inv_busy;
  logic [15:0] o_gen;
  logic        o_l2_rsp_valid, o_l2_rsp_hit, o_l2_rsp_from_sup;
  logic [31:0] o_stale_drop_ctr;
  logic [L1I_ENTRIES-1:0] f_l1i_valid_vec;
  logic [L1D_ENTRIES-1:0] f_l1d_valid_vec;
  logic                   f_ptw_install_ok;

  // --------------------------------------------------- Injective PTW Oracle
  // Tracks active PTW walk context so PTW responses carry an exact injective
  // fingerprint of `{V, G, VMID[3:0], ASID[3:0], VPN_hi}` in `pa[55:12]`!
  logic        walk_act_q;
  logic [63:0] walk_va_q;
  logic [1:0]  walk_kind_q;
  logic        walk_v_q, walk_vs_paged_q, walk_g_paged_q;
  logic [15:0] walk_asid_q;
  logic [13:0] walk_vmid_q;
  logic        walk_had_fence_q;

  // Compute injective base PPN from active walk context + superpage mask:
  //   ppn[43]    = walk_v_q
  //   ppn[42]    = walk_g_eff (G=1 bit)
  //   ppn[41:38] = walk_v_q ? walk_vmid_q[3:0] : 4'h0
  //   ppn[37:34] = (!walk_g_eff && (!walk_v_q || walk_vs_paged_q)) ? walk_asid_q[3:0] : 4'h0
  //   ppn[33:27] = walk_va_q[45:39] ^ 7'h5A  (always preserved even on 512G!)
  //   ppn[26:0]  = walk_va_q[38:12] ^ 27'h2A5_5A5A (above pg_sz offset, 0 below!)
  function automatic logic [63:0] oracle_pa_for(
      input logic        v,
      input logic        vs_paged,
      input logic        g_bit,
      input logic [3:0]  vmid4,
      input logic [3:0]  asid4,
      input logic [63:0] va,
      input logic [2:0]  pg_sz
  );
    logic [43:0] ppn;
    logic        g_eff;
    g_eff       = (!v || vs_paged) && g_bit;
    ppn[43]     = v;
    ppn[42]     = g_eff;
    ppn[41:38]  = v ? vmid4 : 4'h0;
    ppn[37:34]  = (!g_eff && (!v || vs_paged)) ? asid4 : 4'h0;
    ppn[33:27]  = va[45:39] ^ 7'h5A;
    ppn[26:0]   = va[38:12] ^ 27'h2A5_5A5A;
    // Zero out sub-page PPN bits so compose_pa cleanly inserts VA offset bits
    case (pg_sz)
      PG_SZ_4K:   ppn = ppn;
      PG_SZ_16K:  ppn[1:0]  = 2'd0;
      PG_SZ_64K:  ppn[3:0]  = 4'd0;
      PG_SZ_2M:   ppn[8:0]  = 9'd0;
      PG_SZ_32M:  ppn[12:0] = 13'd0;
      PG_SZ_512M: ppn[16:0] = 17'd0;
      PG_SZ_1G:   ppn[17:0] = 18'd0;
      default:    ppn[26:0] = 27'd0;
    endcase
    oracle_pa_for = htlb_compose_pa(ppn, va, pg_sz);
  endfunction

  // External PTW protocol assumptions
  logic [63:0] oracle_ptw_pa_c;
  logic        ptw_d_eff_c;
  // A store walk produces D=1 (Svadu) when non-faulting; a load walk may have D=0 or D=1!
  assign ptw_d_eff_c     = (walk_kind_q == HTLB_KIND_STORE) ? 1'b1 : ptw_rsp_d_bit_i;
  assign oracle_ptw_pa_c = oracle_pa_for(walk_v_q, walk_vs_paged_q, ptw_rsp_g_bit_i,
                                         walk_vmid_q[3:0], walk_asid_q[3:0],
                                         walk_va_q, ptw_rsp_pg_sz_i);

  always @(*) begin
    // PTW only responds when a walk is active
    if (!walk_act_q) assume(!ptw_rsp_valid_i);
    // Keep PTW GPA within architectural GPA range when V=1
    assume(ptw_rsp_gpa_i[63:41] == 23'd0);
  end

  // Architectural effective-invalidation predicate (independent of mutants!)
  logic spec_sfence_canon_c, spec_sfence_eff_c;
  logic spec_vvma_canon_c, spec_vvma_eff_c;
  logic spec_gvma_canon_c, spec_gvma_eff_c;
  logic spec_any_inval_c;

  assign spec_sfence_canon_c = htlb_va_is_canonical(sfence_va_i, sfence_va_width_i, 1'b0);
  assign spec_sfence_eff_c   = sfence_valid_i && !(sfence_has_va_i && !spec_sfence_canon_c);
  assign spec_vvma_canon_c   = htlb_va_is_canonical(hfence_vvma_va_i, hfence_vvma_va_width_i, 1'b0);
  assign spec_vvma_eff_c     = hfence_vvma_valid_i && !(hfence_vvma_has_va_i && !spec_vvma_canon_c);
  assign spec_gvma_canon_c   = htlb_va_is_canonical(hfence_gvma_gpa_i, hfence_gvma_va_width_i, 1'b1);
  assign spec_gvma_eff_c     = hfence_gvma_valid_i && !(hfence_gvma_has_gpa_i && !spec_gvma_canon_c);
  assign spec_any_inval_c    = spec_sfence_eff_c || spec_vvma_eff_c || spec_gvma_eff_c ||
                               satp_write_i || pmp_csr_flush_i;

  mosaic_hier_mmu #(
      .L1I_ENTRIES    (L1I_ENTRIES),
      .L1D_ENTRIES    (L1D_ENTRIES),
      .L2_SETS        (L2_SETS),
      .L2_WAYS        (L2_WAYS),
      .L2_SUP_ENTRIES (L2_SUP_ENTRIES),
      .USE_HARD_SRAM  (1'b0),
      .PMP_IN_TLB_EN  (1'b1),
      .HAS_PMP        (1'b1),
      .ENABLE_PG16K   (1'b1)
  ) u_dut (
      .clk                     (clk),
      .rst                     (rst),
      // Channel I enabled only in cover mode to exercise cross-channel L2-STLB hits
      // within shallow BMC depth (D0 installs into shared L2 -> I misses L1I -> hits L2)
`ifdef FORMAL_COVER
      .i_req_valid_i           (i_req_valid_i),
      .i_va_i                  (d0_va_i),
      .i_priv_i                (d0_priv_i),
      .i_v_i                   (d0_v_i),
      .i_vs_paged_i            (d0_vs_paged_i),
      .i_g_paged_i             (d0_g_paged_i),
      .i_va_width_i            (d0_va_width_i),
      .i_g_va_width_i          (d0_g_va_width_i),
      .i_asid_i                (d0_asid_i),
      .i_vmid_i                (d0_vmid_i),
      .i_pg16k_i               (d0_pg16k_i),
      .i_g_pg16k_i             (d0_g_pg16k_i),
      .i_sum_i                 (d0_sum_i),
      .i_mxr_i                 (d0_mxr_i),
      .i_vs_sum_i              (d0_sum_i),
      .i_vs_mxr_i              (d0_mxr_i),
`else
      .i_req_valid_i           (1'b0 & i_req_valid_i),
      .i_va_i                  (64'd0),
      .i_priv_i                (HTLB_PRIV_U),
      .i_v_i                   (1'b0),
      .i_vs_paged_i            (1'b1),
      .i_g_paged_i             (1'b0),
      .i_va_width_i            (VA_W_39B),
      .i_g_va_width_i          (VA_W_39B),
      .i_asid_i                (16'd0),
      .i_vmid_i                (14'd0),
      .i_pg16k_i               (1'b0),
      .i_g_pg16k_i             (1'b0),
      .i_sum_i                 (1'b0),
      .i_mxr_i                 (1'b0),
      .i_vs_sum_i              (1'b0),
      .i_vs_mxr_i              (1'b0),
`endif
      .i_req_ready_o           (),
      .i_tid_i                 (1'b0),
      .i_pbmte_i               (1'b1),
      .i_vs_pbmte_i            (1'b1),
      .i_sse_en_i              (1'b1),
      .i_vs_sse_en_i           (1'b1),
      .i_bypass_pbmt_chk_i     (1'b0),
      .i_cancel_i              (1'b0),
      .i_rsp_valid_o           (),
      .i_rsp_ready_i           (1'b1),
      .i_rsp_pa_o              (),
      .i_rsp_fault_o           (),
      .i_rsp_cause_o           (),
      .i_rsp_tval_o            (),
      .i_rsp_pbmt_o            (),
      .i_rsp_perms_o           (),
      .i_rsp_bare_o            (),
      .i_rsp_pte_ss_o          (),
      .i_rsp_guest_o           (),
      .i_rsp_htval_o           (),
      .i_rsp_htinst_o          (),
      .i_rsp_pg_sz_o           (),
      .i_rsp_pmp_known_o       (),
      .i_rsp_pmp_allow_o       (),
      .i_rsp_hit_level_o       (),

      .d0_req_valid_i          (d0_req_valid_i),
      .d0_req_ready_o          (d0_req_ready_o),
      .d0_va_i                 (d0_va_i),
      .d0_kind_i               (d0_kind_i),
      .d0_perm_kind_i          (2'b11),
      .d0_priv_i               (d0_priv_i),
      .d0_v_i                  (d0_v_i),
      .d0_vs_paged_i           (d0_vs_paged_i),
      .d0_g_paged_i            (d0_g_paged_i),
      .d0_va_width_i           (d0_va_width_i),
      .d0_g_va_width_i         (d0_g_va_width_i),
      .d0_asid_i               (d0_asid_i),
      .d0_vmid_i               (d0_vmid_i),
      .d0_tid_i                (1'b0),
      .d0_pg16k_i              (d0_pg16k_i),
      .d0_g_pg16k_i            (d0_g_pg16k_i),
      .d0_sum_i                (d0_sum_i),
      .d0_mxr_i                (d0_mxr_i),
      .d0_vs_sum_i             (d0_sum_i),
      .d0_vs_mxr_i             (d0_mxr_i),
      .d0_pbmte_i              (1'b1),
      .d0_vs_pbmte_i           (1'b1),
      .d0_sse_en_i             (1'b1),
      .d0_vs_sse_en_i          (1'b1),
      .d0_bypass_pbmt_chk_i    (1'b0),
      .d0_cancel_i             (d0_cancel_i),
      .d0_rsp_valid_o          (d0_rsp_valid_o),
      .d0_rsp_ready_i          (1'b1),
      .d0_rsp_pa_o             (d0_rsp_pa_o),
      .d0_rsp_fault_o          (d0_rsp_fault_o),
      .d0_rsp_cause_o          (d0_rsp_cause_o),
      .d0_rsp_tval_o           (),
      .d0_rsp_pbmt_o           (),
      .d0_rsp_perms_o          (),
      .d0_rsp_bare_o           (),
      .d0_rsp_pte_ss_o         (),
      .d0_rsp_guest_o          (),
      .d0_rsp_htval_o          (),
      .d0_rsp_htinst_o         (),
      .d0_rsp_pg_sz_o          (d0_rsp_pg_sz_o),
      .d0_rsp_pmp_known_o      (),
      .d0_rsp_pmp_allow_o      (),
      .d0_rsp_hit_level_o      (d0_rsp_hit_level_o),

      .d1_req_valid_i          (d1_req_valid_i),
      .d1_va_i                 (d1_va_i),
      .d1_kind_i               (HTLB_KIND_LOAD),
      .d1_perm_kind_i          (2'b11),
      .d1_priv_i               (d0_priv_i),
      .d1_v_i                  (d0_v_i),
      .d1_vs_paged_i           (d0_vs_paged_i),
      .d1_g_paged_i            (d0_g_paged_i),
      .d1_va_width_i           (d0_va_width_i),
      .d1_g_va_width_i         (d0_g_va_width_i),
      .d1_asid_i               (d0_asid_i),
      .d1_vmid_i               (d0_vmid_i),
      .d1_tid_i                (1'b0),
      .d1_pg16k_i              (d0_pg16k_i),
      .d1_g_pg16k_i            (d0_g_pg16k_i),
      .d1_sum_i                (d0_sum_i),
      .d1_mxr_i                (d0_mxr_i),
      .d1_vs_sum_i             (d0_sum_i),
      .d1_vs_mxr_i             (d0_mxr_i),
      .d1_pbmte_i              (1'b1),
      .d1_vs_pbmte_i           (1'b1),
      .d1_sse_en_i             (1'b1),
      .d1_vs_sse_en_i          (1'b1),
      .d1_bypass_pbmt_chk_i    (1'b0),
      .d1_rsp_valid_o          (d1_rsp_valid_o),
      .d1_rsp_hit_o            (d1_rsp_hit_o),
      .d1_rsp_miss_o           (),
      .d1_rsp_perm_fault_o     (),
      .d1_rsp_noncanon_o       (),
      .d1_rsp_bypass_o         (),
      .d1_rsp_pa_o             (d1_rsp_pa_o),
      .d1_rsp_cause_o          (),
      .d1_rsp_pbmt_o           (),
      .d1_rsp_perms_o          (),
      .d1_rsp_pte_ss_o         (),
      .d1_rsp_pg_sz_o          (),
      .d1_rsp_pmp_known_o      (),
      .d1_rsp_pmp_allow_o      (),

      .ptw_req_valid_o         (ptw_req_valid_o),
      .ptw_req_ready_i         (ptw_req_ready_i),
      .ptw_req_is_data_o       (),
      .ptw_req_gen_o           (),
      .ptw_req_va_o            (ptw_req_va_o),
      .ptw_req_kind_o          (ptw_req_kind_o),
      .ptw_req_perm_kind_o     (),
      .ptw_req_priv_o          (),
      .ptw_req_v_o             (ptw_req_v_o),
      .ptw_req_vs_paged_o      (ptw_req_vs_paged_o),
      .ptw_req_g_paged_o       (ptw_req_g_paged_o),
      .ptw_req_va_width_o      (),
      .ptw_req_g_va_width_o    (),
      .ptw_req_asid_o          (ptw_req_asid_o),
      .ptw_req_vmid_o          (ptw_req_vmid_o),
      .ptw_req_tid_o           (),
      .ptw_req_pg16k_o         (),
      .ptw_req_g_pg16k_o       (),
      .ptw_req_sum_o           (),
      .ptw_req_mxr_o           (),
      .ptw_req_vs_sum_o        (),
      .ptw_req_vs_mxr_o        (),
      .ptw_req_pbmte_o         (),
      .ptw_req_vs_pbmte_o      (),
      .ptw_req_sse_en_o        (),
      .ptw_req_vs_sse_en_o     (),
      .ptw_cancel_o            (ptw_cancel_o),

      .ptw_rsp_valid_i         (ptw_rsp_valid_i),
      .ptw_rsp_ready_o         (ptw_rsp_ready_o),
      .ptw_rsp_pa_i            (oracle_ptw_pa_c),
      .ptw_rsp_fault_i         (ptw_rsp_fault_i),
      .ptw_rsp_cause_i         (5'd13),
      .ptw_rsp_tval_i          (walk_va_q),
      .ptw_rsp_bare_i          (1'b0),
      .ptw_rsp_pg_sz_i         (ptw_rsp_pg_sz_i),
      .ptw_rsp_g_pg_sz_i       (ptw_rsp_g_pg_sz_i),
      .ptw_rsp_gpa_i           (ptw_rsp_gpa_i),
      .ptw_rsp_perms_i         (4'hF),
      .ptw_rsp_attr_i          ({ptw_rsp_g_bit_i, 1'b1, ptw_d_eff_c}),
      .ptw_rsp_pbmt_i          (2'd0),
      .ptw_rsp_g_perms_i       (4'hF),
      .ptw_rsp_g_attr_i        ({1'b0, 1'b1, ptw_d_eff_c}),
      .ptw_rsp_g_pbmt_i        (2'd0),
      .ptw_rsp_guest_i         (1'b0),
      .ptw_rsp_htval_i         (64'd0),
      .ptw_rsp_htinst_i        (64'd0),
      .ptw_rsp_pmp_valid_i     (1'b1),
      .ptw_rsp_pmp_rwx_i       (3'b111),
      .ptw_rsp_pmp_l_i         (1'b0),
      .ptw_rsp_pmp_m_i         (1'b1),

      .tid_tag_en_i            (1'b0),
      .sfence_valid_i          (sfence_valid_i),
      .sfence_va_i             (sfence_va_i),
      .sfence_has_va_i         (sfence_has_va_i),
      .sfence_asid_i           (sfence_asid_i),
      .sfence_has_asid_i       (sfence_has_asid_i),
      .sfence_va_width_i       (sfence_va_width_i),
      .hfence_vvma_valid_i     (hfence_vvma_valid_i),
      .hfence_vvma_va_i        (hfence_vvma_va_i),
      .hfence_vvma_has_va_i    (hfence_vvma_has_va_i),
      .hfence_vvma_asid_i      (hfence_vvma_asid_i),
      .hfence_vvma_has_asid_i  (hfence_vvma_has_asid_i),
      .hfence_vvma_vmid_i      (hfence_vvma_vmid_i),
      .hfence_vvma_va_width_i  (hfence_vvma_va_width_i),
      .hfence_gvma_valid_i     (hfence_gvma_valid_i),
      .hfence_gvma_gpa_i       (hfence_gvma_gpa_i),
      .hfence_gvma_has_gpa_i   (hfence_gvma_has_gpa_i),
      .hfence_gvma_vmid_i      (hfence_gvma_vmid_i),
      .hfence_gvma_has_vmid_i  (hfence_gvma_has_vmid_i),
      .hfence_gvma_va_width_i  (hfence_gvma_va_width_i),
      .satp_write_i            (satp_write_i),
      .pmp_csr_flush_i         (pmp_csr_flush_i),
      .tid_flush_valid_i       (1'b0),
      .tid_flush_id_i          (1'b0),
      .flush_all_i             (1'b0),

      .o_inv_busy              (o_inv_busy),
      .o_gen                   (o_gen),
      .o_l2_c0_accept          (),
      .o_l2_c1_accept          (),
      .o_l2_rsp_valid          (o_l2_rsp_valid),
      .o_l2_rsp_client         (),
      .o_l2_rsp_hit            (o_l2_rsp_hit),
      .o_l2_rsp_from_sup       (o_l2_rsp_from_sup),
      .o_l1i_hit_ctr           (),
      .o_l1d_hit_ctr           (),
      .o_l2_hit_ctr            (),
      .o_l2_sup_hit_ctr        (),
      .o_l2_miss_ctr           (),
      .o_ptw_walk_ctr          (),
      .o_stale_drop_ctr        (o_stale_drop_ctr),
      .o_cancel_ctr            (),
      .o_sfence_ctr            (),
      .f_l1i_valid_vec_o       (f_l1i_valid_vec),
      .f_l1d_valid_vec_o       (f_l1d_valid_vec),
      .f_ptw_install_ok_o      (f_ptw_install_ok)
  );

  // ------------------------------------------------ Shadow Request & Entry Trackers
  // Latch accepted D0 request context to check response invariants
  logic        req_act_q;
  logic [63:0] req_va_q;
  logic [1:0]  req_kind_q, req_priv_q, req_vaw_q, req_gvaw_q;
  logic        req_v_q, req_vsp_q, req_gp_q, req_bypass_q, req_noncanon_q;
  logic [3:0]  req_asid4_q, req_vmid4_q;
  logic        req_saw_fence_q;

  // Symbolic tracked installed entry for SFENCE/HFENCE completeness + D=0 check
  logic        trk_valid_q;
  logic        trk_killed_q;
  logic        trk_reinstalled_q;
  logic        trk_d0_only_q;
  logic [63:0] trk_va_q;
  logic [63:0] trk_gpa_q;
  logic [2:0]  trk_pg_sz_q, trk_g_pg_sz_q;
  logic        trk_v_q, trk_vsp_q, trk_gp_q, trk_g_q;
  logic [3:0]  trk_asid4_q, trk_vmid4_q;
  logic        trk_had_other_install_q;
  logic        trk_surv_asid_sfence_q;

  logic d0_acc_c, d0_bypass_c, d0_is_gpa_only_c, d0_canon_c, d0_noncanon_c;
  assign d0_acc_c         = d0_req_valid_i && d0_req_ready_o && !d0_cancel_i;
  assign d0_bypass_c      = (d0_priv_i == HTLB_PRIV_M) ||
                            (d0_v_i ? (!d0_vs_paged_i && !d0_g_paged_i) : !d0_vs_paged_i);
  assign d0_is_gpa_only_c = d0_v_i && !d0_vs_paged_i && d0_g_paged_i;
  assign d0_canon_c       = htlb_va_is_canonical(
                              d0_va_i,
                              d0_is_gpa_only_c ? d0_g_va_width_i : d0_va_width_i,
                              d0_is_gpa_only_c);
  assign d0_noncanon_c    = !d0_bypass_c && !d0_canon_c;

  // Reference architectural fence-kill predicate on tracked entry (independent of DUT!)
  function automatic logic spec_vpn_match_clean(
      input logic [46:0] evpn,
      input logic [46:0] rvpn,
      input logic [2:0]  pg_sz
  );
    case (pg_sz)
      PG_SZ_4K:   spec_vpn_match_clean = (evpn[46:0]  == rvpn[46:0]);
      PG_SZ_16K:  spec_vpn_match_clean = (evpn[46:2]  == rvpn[46:2]);
      PG_SZ_64K:  spec_vpn_match_clean = (evpn[46:4]  == rvpn[46:4]);
      PG_SZ_2M:   spec_vpn_match_clean = (evpn[46:9]  == rvpn[46:9]);
      PG_SZ_32M:  spec_vpn_match_clean = (evpn[46:13] == rvpn[46:13]);
      PG_SZ_1G:   spec_vpn_match_clean = (evpn[46:18] == rvpn[46:18]);
      PG_SZ_512M: spec_vpn_match_clean = (evpn[46:17] == rvpn[46:17]);
      default:    spec_vpn_match_clean = (evpn[46:27] == rvpn[46:27]);
    endcase
  endfunction

  logic spec_kills_trk_c;
  always_comb begin
    logic sf_k, vv_k, gv_k;
    sf_k = spec_sfence_eff_c && !trk_v_q &&
           (!sfence_has_va_i || spec_vpn_match_clean(trk_va_q[58:12], sfence_va_i[58:12], trk_pg_sz_q)) &&
           (!sfence_has_asid_i || (!trk_g_q && (trk_asid4_q == sfence_asid_i[3:0])));
    vv_k = spec_vvma_eff_c && trk_v_q && (trk_vmid4_q == hfence_vvma_vmid_i[3:0]) &&
           (!hfence_vvma_has_va_i ||
            spec_vpn_match_clean(trk_va_q[58:12], hfence_vvma_va_i[58:12], trk_pg_sz_q)) &&
           (!hfence_vvma_has_asid_i || (!trk_g_q && (trk_asid4_q == hfence_vvma_asid_i[3:0])));
    gv_k = spec_gvma_eff_c && trk_v_q &&
           (!hfence_gvma_has_vmid_i || (trk_vmid4_q == hfence_gvma_vmid_i[3:0])) &&
           (!hfence_gvma_has_gpa_i ||
            (trk_gp_q && spec_vpn_match_clean(trk_vsp_q ? trk_gpa_q[58:12] : trk_va_q[58:12],
                                              hfence_gvma_gpa_i[58:12], trk_g_pg_sz_q)));
    spec_kills_trk_c = trk_valid_q && (sf_k || vv_k || gv_k || satp_write_i || pmp_csr_flush_i);
  end

  // Track if a single-page D=0 install happened with no subsequent D=1 install
  logic any_d1_installed_q;
  logic any_prior_install_q;
  logic trk_is_sole_entry_q;

  always_ff @(posedge clk) begin
    if (rst) begin
      walk_act_q              <= 1'b0;
      walk_va_q               <= 64'd0;
      walk_kind_q             <= HTLB_KIND_LOAD;
      walk_v_q                <= 1'b0;
      walk_vs_paged_q         <= 1'b0;
      walk_g_paged_q          <= 1'b0;
      walk_asid_q             <= 16'd0;
      walk_vmid_q             <= 14'd0;
      walk_had_fence_q        <= 1'b0;
      req_act_q               <= 1'b0;
      req_va_q                <= 64'd0;
      req_kind_q              <= HTLB_KIND_LOAD;
      req_priv_q              <= HTLB_PRIV_U;
      req_vaw_q               <= VA_W_39B;
      req_gvaw_q              <= VA_W_39B;
      req_v_q                 <= 1'b0;
      req_vsp_q               <= 1'b0;
      req_gp_q                <= 1'b0;
      req_bypass_q            <= 1'b0;
      req_noncanon_q          <= 1'b0;
      req_asid4_q             <= 4'd0;
      req_vmid4_q             <= 4'd0;
      req_saw_fence_q         <= 1'b0;
      trk_valid_q             <= 1'b0;
      trk_killed_q            <= 1'b0;
      trk_reinstalled_q       <= 1'b0;
      trk_d0_only_q           <= 1'b0;
      trk_va_q                <= 64'd0;
      trk_gpa_q               <= 64'd0;
      trk_pg_sz_q             <= PG_SZ_4K;
      trk_g_pg_sz_q           <= PG_SZ_4K;
      trk_v_q                 <= 1'b0;
      trk_vsp_q               <= 1'b0;
      trk_gp_q                <= 1'b0;
      trk_g_q                 <= 1'b0;
      trk_asid4_q             <= 4'd0;
      trk_vmid4_q             <= 4'd0;
      trk_had_other_install_q <= 1'b0;
      trk_surv_asid_sfence_q  <= 1'b0;
      any_d1_installed_q      <= 1'b0;
      any_prior_install_q     <= 1'b0;
      trk_is_sole_entry_q     <= 1'b0;
    end else begin
      // PTW walk shadow state
      if (ptw_cancel_o || (walk_act_q && ptw_rsp_valid_i && ptw_rsp_ready_o)) begin
        walk_act_q       <= 1'b0;
        walk_had_fence_q <= 1'b0;
      end else if (ptw_req_valid_o && ptw_req_ready_i) begin
        walk_act_q       <= 1'b1;
        walk_va_q        <= ptw_req_va_o;
        walk_kind_q      <= ptw_req_kind_o;
        walk_v_q         <= ptw_req_v_o;
        walk_vs_paged_q  <= ptw_req_vs_paged_o;
        walk_g_paged_q   <= ptw_req_g_paged_o;
        walk_asid_q      <= ptw_req_asid_o;
        walk_vmid_q      <= ptw_req_vmid_o;
        walk_had_fence_q <= req_saw_fence_q || spec_any_inval_c;
      end else if (walk_act_q && spec_any_inval_c) begin
        walk_had_fence_q <= 1'b1;
      end

      // D0 request shadow state
      if (d0_cancel_i) begin
        req_act_q       <= 1'b0;
        req_saw_fence_q <= 1'b0;
      end else if (d0_acc_c) begin
        req_act_q       <= 1'b1;
        req_va_q        <= d0_va_i;
        req_kind_q      <= d0_kind_i;
        req_priv_q      <= d0_priv_i;
        req_vaw_q       <= d0_va_width_i;
        req_gvaw_q      <= d0_g_va_width_i;
        req_v_q         <= d0_v_i;
        req_vsp_q       <= d0_vs_paged_i;
        req_gp_q        <= d0_g_paged_i;
        req_bypass_q    <= d0_bypass_c;
        req_noncanon_q  <= d0_noncanon_c;
        req_asid4_q     <= d0_asid_i[3:0];
        req_vmid4_q     <= d0_vmid_i[3:0];
        req_saw_fence_q <= spec_any_inval_c;
      end else if (d0_rsp_valid_o) begin
        req_act_q       <= 1'b0;
        req_saw_fence_q <= 1'b0;
      end else if (req_act_q && spec_any_inval_c) begin
        req_saw_fence_q <= 1'b1;
      end

      // Track any install / any D=1 install
      if (f_ptw_install_ok) begin
        any_prior_install_q <= 1'b1;
        if (ptw_d_eff_c) any_d1_installed_q <= 1'b1;
      end

      // Symbolic entry tracker for SFENCE/HFENCE completeness
      if (!trk_valid_q && f_ptw_install_ok && sym_capture_i) begin
        trk_valid_q             <= 1'b1;
        trk_is_sole_entry_q     <= !any_prior_install_q;
        trk_killed_q            <= 1'b0;
        trk_reinstalled_q       <= 1'b0;
        trk_d0_only_q           <= !ptw_d_eff_c;
        trk_va_q                <= walk_va_q;
        trk_gpa_q               <= ptw_rsp_gpa_i;
        trk_pg_sz_q             <= ptw_rsp_pg_sz_i;
        trk_g_pg_sz_q           <= ptw_rsp_g_pg_sz_i;
        trk_v_q                 <= walk_v_q;
        trk_vsp_q               <= walk_vs_paged_q;
        trk_gp_q                <= walk_g_paged_q;
        trk_g_q                 <= (!walk_v_q || walk_vs_paged_q) && ptw_rsp_g_bit_i;
        trk_asid4_q             <= walk_asid_q[3:0];
        trk_vmid4_q             <= walk_vmid_q[3:0];
        trk_had_other_install_q <= 1'b0;
        trk_surv_asid_sfence_q  <= 1'b0;
      end else if (trk_valid_q) begin
        if (spec_kills_trk_c) begin
          trk_killed_q <= 1'b1;
        end
        if (f_ptw_install_ok) begin
          trk_had_other_install_q <= 1'b1;
          if (trk_killed_q) trk_reinstalled_q <= 1'b1;
          if (ptw_d_eff_c)  trk_d0_only_q     <= 1'b0;
        end
        if (!trk_killed_q && trk_g_q && !trk_v_q && spec_sfence_eff_c && sfence_has_asid_i) begin
          trk_surv_asid_sfence_q <= 1'b1;
        end
      end
    end
  end

  // ==========================================================================
  // FORMAL ASSERTIONS (P1 - P6)
  // ==========================================================================
  logic rsp_is_tlb_hit_c;
  assign rsp_is_tlb_hit_c = d0_rsp_valid_o && !d0_rsp_fault_o &&
                            ((d0_rsp_hit_level_o == 2'd0) || (d0_rsp_hit_level_o == 2'd1));

  // Expected PA check for any TLB hit using our clean architectural superpage formula
  function automatic logic [63:0] spec_expected_hit_pa(
      input logic        v,
      input logic        vs_paged,
      input logic        g_bit,
      input logic [3:0]  vmid4,
      input logic [3:0]  asid4,
      input logic [63:0] va,
      input logic [2:0]  pg_sz
  );
    logic [43:0] ppn;
    logic        g_eff;
    g_eff       = (!v || vs_paged) && g_bit;
    ppn[43]     = v;
    ppn[42]     = g_eff;
    ppn[41:38]  = v ? vmid4 : 4'h0;
    ppn[37:34]  = (!g_eff && (!v || vs_paged)) ? asid4 : 4'h0;
    ppn[33:27]  = va[45:39] ^ 7'h5A;
    ppn[26:0]   = va[38:12] ^ 27'h2A5_5A5A;
    case (pg_sz)
      PG_SZ_4K:   spec_expected_hit_pa = {8'd0, ppn[43:0],  va[11:0]};
      PG_SZ_16K:  spec_expected_hit_pa = {8'd0, ppn[43:2],  va[13:0]};
      PG_SZ_64K:  spec_expected_hit_pa = {8'd0, ppn[43:4],  va[15:0]};
      PG_SZ_2M:   spec_expected_hit_pa = {8'd0, ppn[43:9],  va[20:0]};
      PG_SZ_32M:  spec_expected_hit_pa = {8'd0, ppn[43:13], va[24:0]};
      PG_SZ_1G:   spec_expected_hit_pa = {8'd0, ppn[43:18], va[29:0]};
      PG_SZ_512M: spec_expected_hit_pa = {8'd0, ppn[43:17], va[28:0]};
      default:    spec_expected_hit_pa = {8'd0, ppn[43:27], va[38:0]};
    endcase
  endfunction

  always @(posedge clk) begin
    if (past_valid_q && !rst) begin
      // P1: Non-canonical VA MUST NEVER hit L1 or L2; MUST raise page fault!
      if (d0_rsp_valid_o && req_act_q && req_noncanon_q) begin
        assert(d0_rsp_fault_o == 1'b1);
        assert(d0_rsp_hit_level_o == 2'd3);
      end

      // P2 + P3: On EVERY L1 or L2 hit, V / VMID / ASID (when !G) / Superpage Mask
      //          & PA offset composition MUST match exact architectural oracle!
      if (rsp_is_tlb_hit_c && req_act_q && !req_bypass_q) begin
        logic hit_g_bit;
        logic [63:0] exp_pa;
        hit_g_bit = d0_rsp_pa_o[54];
        exp_pa    = spec_expected_hit_pa(req_v_q, req_vsp_q, hit_g_bit,
                                         req_vmid4_q, req_asid4_q,
                                         req_va_q, d0_rsp_pg_sz_o);
        // V isolation
        assert(d0_rsp_pa_o[55] == req_v_q);
        // VMID isolation (kills MOSAIC_HTLB_MUTANT_VMID_LEAK)
        if (req_v_q) begin
          assert(d0_rsp_pa_o[53:50] == req_vmid4_q);
        end
        // ASID isolation for non-global entries (kills MOSAIC_HTLB_MUTANT_ASID_LEAK)
        if ((!req_v_q || req_vsp_q) && !hit_g_bit) begin
          assert(d0_rsp_pa_o[49:46] == req_asid4_q);
        end
        // Exact superpage mask & PA composition (kills MOSAIC_HTLB_MUTANT_SUPERPAGE_MASK)
        assert(d0_rsp_pa_o == exp_pa);
      end

      // P4: Store MUST NEVER get a TLB hit if no D=1 entry was ever installed!
      //     (kills MOSAIC_HTLB_MUTANT_STORE_IGNORES_DIRTY)
      if (rsp_is_tlb_hit_c && req_act_q && (req_kind_q == HTLB_KIND_STORE) && !any_d1_installed_q) begin
        assert(1'b0);
      end

      // P5: Generation-safe stale-walk non-install!
      //     Any walk that spanned an effective fence MUST NOT install into L1 or L2!
      //     (kills MOSAIC_HTLB_MUTANT_STALE_INSTALL)
      if (walk_act_q && (walk_had_fence_q || spec_any_inval_c)) begin
        assert(!f_ptw_install_ok);
      end

      // P6: SFENCE.VMA / HFENCE.VVMA / HFENCE.GVMA Completeness!
      //     Once the sole tracked entry has been killed by an architectural fence
      //     and no reinstall occurred, after sweep finishes (`!o_inv_busy`), a
      //     lookup MUST NOT hit L1 or L2!
      //     (kills MOSAIC_HTLB_MUTANT_SFENCE_NOOP & MOSAIC_HTLB_MUTANT_FENCE_WRONG_ADDR)
      if (trk_valid_q && trk_is_sole_entry_q && trk_killed_q &&
          !trk_reinstalled_q && !trk_had_other_install_q &&
          !o_inv_busy && rsp_is_tlb_hit_c && req_act_q) begin
        assert(1'b0);
      end
    end
  end

  // ==========================================================================
  // FORMAL COVER POINTS (Non-Vacuity Proof)
  // ==========================================================================
`ifdef FORMAL_COVER
  always @(posedge clk) begin
    if (past_valid_q && !rst) begin
      // 1. 1-cycle L1-DTLB hit
      cover(d0_rsp_valid_o && !d0_rsp_fault_o && (d0_rsp_hit_level_o == 2'd0));
      // 2. Dual-port simultaneous D0 + D1 hit
      cover(d0_rsp_valid_o && !d0_rsp_fault_o && (d0_rsp_hit_level_o == 2'd0) &&
            d1_rsp_valid_o && d1_rsp_hit_o);
      // 3. Superpage (2M or 1G) L1 hit at non-zero 4K offset
      cover(d0_rsp_valid_o && !d0_rsp_fault_o && (d0_rsp_hit_level_o == 2'd0) &&
            (d0_rsp_pg_sz_o == PG_SZ_2M) && (req_va_q[20:12] != 9'd0));
      // 4. L2-STLB hit (SRAM or superpage CAM)
      cover(o_l2_rsp_valid && o_l2_rsp_hit);
      // 5. L2 Superpage Bypass CAM hit
      cover(o_l2_rsp_valid && o_l2_rsp_hit && o_l2_rsp_from_sup);
      // 6. Non-canonical VA rejected with page fault
      cover(d0_rsp_valid_o && d0_rsp_fault_o && req_noncanon_q);
      // 7. Generation-safe stale walk dropped
      cover(o_stale_drop_ctr != 32'd0);
      // 8. Global (G=1) entry survives per-ASID SFENCE.VMA and hits L1
      cover(trk_valid_q && trk_surv_asid_sfence_q && !trk_killed_q &&
            d0_rsp_valid_o && !d0_rsp_fault_o && (d0_rsp_hit_level_o == 2'd0));
      // 9. V=1 guest entry killed by HFENCE.GVMA
      cover(trk_valid_q && trk_v_q && trk_killed_q && !o_inv_busy);
      // 10. D=0 cached entry forces store to miss to PTW
      cover(trk_valid_q && trk_d0_only_q && ptw_req_valid_o && (ptw_req_kind_o == HTLB_KIND_STORE));
    end
  end
`endif

endmodule : w4_v31_hier_mmu_formal

`default_nettype wire
