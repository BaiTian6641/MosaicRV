// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_l1_tlb -- W4 Chimera-Omni v3.1 Phase 1A Fast 1-Cycle Fully-Associative
// L1 TLB (L1-ITLB: ENTRIES=32, DUAL_PORT=0; L1-DTLB: ENTRIES=32, DUAL_PORT=1).
//
// Features:
//   - 1-cycle registered hit response + 0-cycle combinational probe outputs.
//   - Optional parallel Port 1 (`DUAL_PORT=1`) for dual-port L1-DTLB serving
//     LSU0 and LSU1/speculative probe simultaneously in 1 cycle.
//   - Native 8-size variable-mask superpage matching & PA composition
//     (`4K/16K/64K/2M/32M/512M/1G/512G`, ZERO 4KB cracking).
//   - Full canonical VA check (`39b/48b/57b/32b unsigned`) & G-stage GPA range.
//   - Full isolation across `{V, VMID[13:0], ASID[15:0], G, TID, PG16K, width}`
//     plus dynamic permission re-evaluation on every hit (VS+G `leaf_perm_ok`,
//     SUM, MXR, A/D, Zicfiss shadow-stack PTE, Svpbmt, PMP-in-TLB).
//   - Exact 1-cycle masked invalidations: all 4 SFENCE.VMA forms (with exact
//     global exclusion on rs2!=0 and canonical VA check), HFENCE.VVMA,
//     HFENCE.GVMA (with exact GPA superpage mask), `satp_write_i`,
//     `pmp_csr_flush_i`, `tid_flush_valid_i`, and `flush_all_i`.
//   - Parameterized binary Tree-PLRU replacement with in-place dedup update.
// ============================================================================

`ifndef MOSAIC_L1_TLB_SV_
`define MOSAIC_L1_TLB_SV_

`default_nettype none

`include "mosaic_pkg.sv"
`include "mosaic_htlb_pkg.sv"

module mosaic_l1_tlb #(
    parameter int unsigned ENTRIES       = 32,
    parameter bit          DUAL_PORT     = 1'b0,
    parameter bit          PMP_IN_TLB_EN = 1'b1,
    parameter bit          HAS_PMP       = 1'b1,
    parameter bit          ENABLE_PG16K  = 1'b1
) (
    input  logic        clk,
    input  logic        rst,

    // ------------------------------------------------------------- Port 0 Lookup
    input  logic        p0_req_valid_i,
    input  logic [63:0] p0_va_i,
    input  logic [1:0]  p0_kind_i,
    input  logic [1:0]  p0_perm_kind_i,
    input  logic [1:0]  p0_priv_i,
    input  logic        p0_v_i,
    input  logic        p0_vs_paged_i,
    input  logic        p0_g_paged_i,
    input  logic [1:0]  p0_va_width_i,
    input  logic [1:0]  p0_g_va_width_i,
    input  logic [15:0] p0_asid_i,
    input  logic [13:0] p0_vmid_i,
    input  logic        p0_tid_i,
    input  logic        p0_pg16k_i,
    input  logic        p0_g_pg16k_i,
    input  logic        p0_sum_i,
    input  logic        p0_mxr_i,
    input  logic        p0_vs_sum_i,
    input  logic        p0_vs_mxr_i,
    input  logic        p0_pbmte_i,
    input  logic        p0_vs_pbmte_i,
    input  logic        p0_sse_en_i,
    input  logic        p0_vs_sse_en_i,
    input  logic        p0_bypass_pbmt_chk_i,

    // Port 0 combinational (0-cycle) outputs
    output logic        p0_comb_hit_o,
    output logic        p0_comb_miss_o,
    output logic        p0_comb_perm_fault_o,
    output logic        p0_comb_noncanon_o,
    output logic        p0_comb_bypass_o,
    output logic [63:0] p0_comb_pa_o,
    output logic [4:0]  p0_comb_cause_o,
    output logic [1:0]  p0_comb_pbmt_o,
    output logic [3:0]  p0_comb_perms_o,
    output logic        p0_comb_pte_ss_o,
    output logic [2:0]  p0_comb_pg_sz_o,
    output logic        p0_comb_pmp_known_o,
    output logic        p0_comb_pmp_allow_o,

    // Port 0 registered (1-cycle) outputs
    output logic        p0_rsp_valid_o,
    output logic        p0_rsp_hit_o,
    output logic        p0_rsp_miss_o,
    output logic        p0_rsp_perm_fault_o,
    output logic        p0_rsp_noncanon_o,
    output logic        p0_rsp_bypass_o,
    output logic [63:0] p0_rsp_pa_o,
    output logic [4:0]  p0_rsp_cause_o,
    output logic [1:0]  p0_rsp_pbmt_o,
    output logic [3:0]  p0_rsp_perms_o,
    output logic        p0_rsp_pte_ss_o,
    output logic [2:0]  p0_rsp_pg_sz_o,
    output logic        p0_rsp_pmp_known_o,
    output logic        p0_rsp_pmp_allow_o,

    // ------------------------------------------------------------- Port 1 Lookup
    // Active when DUAL_PORT=1 (parallel LSU1 / speculative probe port).
    input  logic        p1_req_valid_i,
    input  logic [63:0] p1_va_i,
    input  logic [1:0]  p1_kind_i,
    input  logic [1:0]  p1_perm_kind_i,
    input  logic [1:0]  p1_priv_i,
    input  logic        p1_v_i,
    input  logic        p1_vs_paged_i,
    input  logic        p1_g_paged_i,
    input  logic [1:0]  p1_va_width_i,
    input  logic [1:0]  p1_g_va_width_i,
    input  logic [15:0] p1_asid_i,
    input  logic [13:0] p1_vmid_i,
    input  logic        p1_tid_i,
    input  logic        p1_pg16k_i,
    input  logic        p1_g_pg16k_i,
    input  logic        p1_sum_i,
    input  logic        p1_mxr_i,
    input  logic        p1_vs_sum_i,
    input  logic        p1_vs_mxr_i,
    input  logic        p1_pbmte_i,
    input  logic        p1_vs_pbmte_i,
    input  logic        p1_sse_en_i,
    input  logic        p1_vs_sse_en_i,
    input  logic        p1_bypass_pbmt_chk_i,

    output logic        p1_comb_hit_o,
    output logic        p1_comb_miss_o,
    output logic        p1_comb_perm_fault_o,
    output logic        p1_comb_noncanon_o,
    output logic        p1_comb_bypass_o,
    output logic [63:0] p1_comb_pa_o,
    output logic [4:0]  p1_comb_cause_o,
    output logic [1:0]  p1_comb_pbmt_o,
    output logic [3:0]  p1_comb_perms_o,
    output logic        p1_comb_pte_ss_o,
    output logic [2:0]  p1_comb_pg_sz_o,
    output logic        p1_comb_pmp_known_o,
    output logic        p1_comb_pmp_allow_o,

    output logic        p1_rsp_valid_o,
    output logic        p1_rsp_hit_o,
    output logic        p1_rsp_miss_o,
    output logic        p1_rsp_perm_fault_o,
    output logic        p1_rsp_noncanon_o,
    output logic        p1_rsp_bypass_o,
    output logic [63:0] p1_rsp_pa_o,
    output logic [4:0]  p1_rsp_cause_o,
    output logic [1:0]  p1_rsp_pbmt_o,
    output logic [3:0]  p1_rsp_perms_o,
    output logic        p1_rsp_pte_ss_o,
    output logic [2:0]  p1_rsp_pg_sz_o,
    output logic        p1_rsp_pmp_known_o,
    output logic        p1_rsp_pmp_allow_o,

    // --------------------------------------------------------------- Fill Port
    input  logic        fill_valid_i,
    input  logic [46:0] fill_vpn_i,        // va[58:12]
    input  logic [46:0] fill_gpa_i,        // gpa[58:12] (V=1)
    input  logic [43:0] fill_ppn_i,        // pa[55:12]
    input  logic [2:0]  fill_pg_sz_i,
    input  logic [2:0]  fill_g_pg_sz_i,
    input  logic        fill_v_i,
    input  logic        fill_vs_paged_i,
    input  logic        fill_g_paged_i,
    input  logic [1:0]  fill_va_width_i,
    input  logic [1:0]  fill_g_va_width_i,
    input  logic [15:0] fill_asid_i,
    input  logic [13:0] fill_vmid_i,
    input  logic        fill_g_i,
    input  logic        fill_tid_i,
    input  logic        fill_vs_pg16k_i,
    input  logic        fill_g_pg16k_i,
    input  logic [3:0]  fill_perms_i,
    input  logic        fill_a_i,
    input  logic        fill_d_i,
    input  logic [1:0]  fill_pbmt_i,
    input  logic [3:0]  fill_g_perms_i,
    input  logic        fill_g_a_i,
    input  logic        fill_g_d_i,
    input  logic [1:0]  fill_g_pbmt_i,
    input  logic        fill_pmp_valid_i,
    input  logic [2:0]  fill_pmp_rwx_i,
    input  logic        fill_pmp_l_i,
    input  logic        fill_pmp_m_i,

    // ------------------------------------------------------------ Invalidations
    input  logic        tid_tag_en_i,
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
    input  logic        tid_flush_valid_i,
    input  logic        tid_flush_id_i,
    input  logic        flush_all_i,

    // Optional multi-architecture permission/PBMT qualifiers (default 0 = pure RV)
    input  logic        non_rv_guest_i  = 1'b0,
    input  logic        x86_wp_bypass_i = 1'b0,
    input  logic        la_mode_i       = 1'b0,

    // ------------------------------------------------------------ Observability
    output logic [ENTRIES-1:0] o_valid_vec,
    output logic [31:0]        o_hit_ctr,
    output logic [31:0]        o_miss_ctr,
    output logic [31:0]        o_fill_ctr,
    output logic [31:0]        o_evict_ctr
);

  import mosaic_htlb_pkg::*;

  localparam int unsigned IDX_W = (ENTRIES <= 1) ? 1 : $clog2(ENTRIES);

`ifdef MOSAIC_HTLB_MUTANT_ASID_LEAK
  localparam bit CHECK_ASID = 1'b0;
`else
  localparam bit CHECK_ASID = 1'b1;
`endif

`ifdef MOSAIC_HTLB_MUTANT_VMID_LEAK
  localparam bit CHECK_VMID = 1'b0;
`else
  localparam bit CHECK_VMID = 1'b1;
`endif

`ifdef MOSAIC_HTLB_MUTANT_NONCANON_HIT
  localparam bit CHECK_CANON = 1'b0;
`else
  localparam bit CHECK_CANON = 1'b1;
`endif

`ifdef MOSAIC_HTLB_MUTANT_STORE_IGNORES_DIRTY
  localparam bit CHECK_DIRTY = 1'b0;
`else
  localparam bit CHECK_DIRTY = 1'b1;
`endif

  // ------------------------------------------------------------------ Storage
  // Parallel arrays for clean Yosys/Verilator elaboration with zero latches.
  logic [ENTRIES-1:0] ent_valid_q;
  logic [ENTRIES-1:0] ent_v_q;
  logic [ENTRIES-1:0] ent_vs_paged_q;
  logic [ENTRIES-1:0] ent_g_paged_q;
  logic [ENTRIES-1:0] ent_g_q;
  logic [ENTRIES-1:0] ent_tid_q;
  logic [ENTRIES-1:0] ent_vs_pg16k_q;
  logic [ENTRIES-1:0] ent_g_pg16k_q;
  logic [1:0]         ent_va_width_q   [0:ENTRIES-1];
  logic [1:0]         ent_g_va_width_q [0:ENTRIES-1];
  logic [15:0]        ent_asid_q       [0:ENTRIES-1];
  logic [13:0]        ent_vmid_q       [0:ENTRIES-1];
  logic [2:0]         ent_pg_sz_q      [0:ENTRIES-1];
  logic [2:0]         ent_g_pg_sz_q    [0:ENTRIES-1];
  logic [46:0]        ent_vpn_q        [0:ENTRIES-1];
  logic [46:0]        ent_gpa_q        [0:ENTRIES-1];
  logic [43:0]        ent_ppn_q        [0:ENTRIES-1];
  logic [3:0]         ent_perms_q      [0:ENTRIES-1];
  logic [ENTRIES-1:0] ent_a_q;
  logic [ENTRIES-1:0] ent_d_q;
  logic [1:0]         ent_pbmt_q       [0:ENTRIES-1];
  logic [3:0]         ent_g_perms_q    [0:ENTRIES-1];
  logic [ENTRIES-1:0] ent_g_a_q;
  logic [ENTRIES-1:0] ent_g_d_q;
  logic [1:0]         ent_g_pbmt_q     [0:ENTRIES-1];
  logic [ENTRIES-1:0] ent_pmp_valid_q;
  logic [2:0]         ent_pmp_rwx_q    [0:ENTRIES-1];
  logic [ENTRIES-1:0] ent_pmp_l_q;
  logic [ENTRIES-1:0] ent_pmp_m_q;

  // Binary Tree-PLRU state (`ENTRIES - 1` internal nodes; node 1 = root at bit 0)
  logic [(ENTRIES > 1 ? ENTRIES-1 : 1)-1:0] plru_q;

  // Counters
  logic [31:0] hit_ctr_q, miss_ctr_q, fill_ctr_q, evict_ctr_q;

  // Unused low address bits of fence VAs/GPAs
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_fence_lo_c;
  assign unused_fence_lo_c = (^sfence_va_i[11:0]) ^ (^hfence_vvma_va_i[11:0]) ^
                             (^hfence_gvma_gpa_i[11:0]);
  /* verilator lint_on UNUSEDSIGNAL */

  // ------------------------------------------------------------- Invalidations
  logic               sfence_canon_c, sfence_eff_c;
  logic               hf_vvma_canon_c, hf_vvma_eff_c;
  logic               hf_gvma_canon_c, hf_gvma_eff_c;
  logic               tid_flush_eff_c;
  logic               invalidate_any_c;
  logic [46:0]        sfence_vpn_c;
  logic [ENTRIES-1:0] entry_kill_c;
  logic               flush_all_eff_c;

  assign sfence_canon_c  = htlb_va_is_canonical(sfence_va_i, sfence_va_width_i, 1'b0);
  assign sfence_eff_c    = sfence_valid_i && !(sfence_has_va_i && !sfence_canon_c);

  assign hf_vvma_canon_c = htlb_va_is_canonical(hfence_vvma_va_i, hfence_vvma_va_width_i, 1'b0);
  assign hf_vvma_eff_c   = hfence_vvma_valid_i && !(hfence_vvma_has_va_i && !hf_vvma_canon_c);

  assign hf_gvma_canon_c = htlb_va_is_canonical(hfence_gvma_gpa_i, hfence_gvma_va_width_i, 1'b1);
  assign hf_gvma_eff_c   = hfence_gvma_valid_i && !(hfence_gvma_has_gpa_i && !hf_gvma_canon_c);

  assign tid_flush_eff_c = tid_tag_en_i && tid_flush_valid_i;
  assign flush_all_eff_c = satp_write_i || flush_all_i || (PMP_IN_TLB_EN && pmp_csr_flush_i);

`ifdef MOSAIC_HTLB_MUTANT_SFENCE_NOOP
  assign invalidate_any_c = hf_vvma_eff_c || hf_gvma_eff_c || tid_flush_eff_c || flush_all_eff_c;
`else
  assign invalidate_any_c = sfence_eff_c || hf_vvma_eff_c || hf_gvma_eff_c ||
                            tid_flush_eff_c || flush_all_eff_c;
`endif

`ifdef MOSAIC_HTLB_MUTANT_FENCE_WRONG_ADDR
  assign sfence_vpn_c = sfence_va_i[58:12] + 47'd1;
`else
  assign sfence_vpn_c = sfence_va_i[58:12];
`endif

  always_comb begin : comb_inval_mask
    entry_kill_c = {ENTRIES{1'b0}};
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      logic sf_va_m, sf_asid_m;
      logic vv_va_m, vv_asid_m;
      logic gv_vmid_m, gv_gpa_m;

      sf_va_m   = !sfence_has_va_i || htlb_vpn_match(ent_vpn_q[i], sfence_vpn_c, ent_pg_sz_q[i]);
      sf_asid_m = !sfence_has_asid_i || (!ent_g_q[i] && (ent_asid_q[i] == sfence_asid_i));

      vv_va_m   = !hfence_vvma_has_va_i ||
                  htlb_vpn_match(ent_vpn_q[i], hfence_vvma_va_i[58:12], ent_pg_sz_q[i]);
      vv_asid_m = !hfence_vvma_has_asid_i ||
                  (!ent_g_q[i] && (ent_asid_q[i] == hfence_vvma_asid_i));

      gv_vmid_m = !hfence_gvma_has_vmid_i || (ent_vmid_q[i] == hfence_gvma_vmid_i);
      gv_gpa_m  = !hfence_gvma_has_gpa_i ||
                  (ent_g_paged_q[i] &&
                   htlb_vpn_match(ent_vs_paged_q[i] ? ent_gpa_q[i] : ent_vpn_q[i],
                                  hfence_gvma_gpa_i[58:12], ent_g_pg_sz_q[i]));

      if (flush_all_eff_c) begin
        entry_kill_c[i] = 1'b1;
      end else begin
`ifndef MOSAIC_HTLB_MUTANT_SFENCE_NOOP
        if (sfence_eff_c && ent_valid_q[i] && !ent_v_q[i] && sf_va_m && sf_asid_m)
          entry_kill_c[i] = 1'b1;
`endif
        if (hf_vvma_eff_c && ent_valid_q[i] && ent_v_q[i] &&
            (ent_vmid_q[i] == hfence_vvma_vmid_i) && vv_va_m && vv_asid_m)
          entry_kill_c[i] = 1'b1;
        if (hf_gvma_eff_c && ent_valid_q[i] && ent_v_q[i] && gv_vmid_m && gv_gpa_m)
          entry_kill_c[i] = 1'b1;
        if (tid_flush_eff_c && ent_valid_q[i] && (ent_tid_q[i] == tid_flush_id_i))
          entry_kill_c[i] = 1'b1;
      end
    end
  end

  // ------------------------------------------------------- Tag Match Function
  function automatic logic l1_tag_match_at(
      input logic [IDX_W-1:0] e,
      input logic             req_v,
      input logic        req_vs_paged,
      input logic        req_g_paged,
      input logic [1:0]  req_va_width,
      input logic [1:0]  req_g_va_width,
      input logic [15:0] req_asid,
      input logic [13:0] req_vmid,
      input logic        req_tid,
      input logic        req_pg16k,
      input logic        req_g_pg16k,
      input logic [46:0] req_vpn
  );
    logic ctx_ok;
    if (!ent_valid_q[e] || (ent_v_q[e] != req_v) ||
        (tid_tag_en_i && (ent_tid_q[e] != req_tid))) begin
      ctx_ok = 1'b0;
    end else if (!req_v) begin
      ctx_ok = (ent_va_width_q[e] == req_va_width) &&
               (!ENABLE_PG16K || (ent_vs_pg16k_q[e] == req_pg16k)) &&
               (!CHECK_ASID || ent_g_q[e] || (ent_asid_q[e] == req_asid));
    end else begin
      ctx_ok = (!CHECK_VMID || (ent_vmid_q[e] == req_vmid)) &&
               (ent_vs_paged_q[e] == req_vs_paged) &&
               (ent_g_paged_q[e]  == req_g_paged) &&
               (!req_vs_paged || (ent_va_width_q[e] == req_va_width)) &&
               (!req_g_paged  || (ent_g_va_width_q[e] == req_g_va_width)) &&
               (!req_vs_paged || !ENABLE_PG16K || (ent_vs_pg16k_q[e] == req_pg16k)) &&
               (!req_g_paged  || !ENABLE_PG16K || (ent_g_pg16k_q[e]  == req_g_pg16k)) &&
               (!req_vs_paged || !CHECK_ASID || ent_g_q[e] || (ent_asid_q[e] == req_asid));
    end
    l1_tag_match_at = ctx_ok && htlb_vpn_match(ent_vpn_q[e], req_vpn, ent_pg_sz_q[e]);
  endfunction

  // ----------------------------------------------------------- Port 0 Lookup
  logic             p0_bypass_c;
  logic             p0_is_gpa_only_c;
  logic             p0_va_canon_c;
  logic             p0_noncanon_c;
  logic [1:0]       p0_eff_perm_kind_c;
  logic             p0_tag_hit_c;
  logic [IDX_W-1:0] p0_hit_idx_c;
  logic             p0_pte_ss_c;
  logic             p0_la_rplv_recheck_c;
  logic             p0_vs_perm_ok_c, p0_g_perm_ok_c, p0_a_ok_c, p0_d_ok_c;
  logic [1:0]       p0_pbmt_c;
  logic             p0_pmp_known_c, p0_pmp_allow_c;
  logic             p0_hit_c, p0_perm_fault_c, p0_miss_c;
  logic [63:0]      p0_pa_c;
  logic [4:0]       p0_cause_c;
  logic [3:0]       p0_perms_c;
  logic [2:0]       p0_pg_sz_c;

  assign p0_bypass_c        = (p0_priv_i == HTLB_PRIV_M) ||
                              (p0_v_i ? (!p0_vs_paged_i && !p0_g_paged_i) : !p0_vs_paged_i);
  assign p0_is_gpa_only_c   = p0_v_i && !p0_vs_paged_i && p0_g_paged_i;
  assign p0_va_canon_c      = htlb_va_is_canonical(
                                p0_va_i,
                                p0_is_gpa_only_c ? p0_g_va_width_i : p0_va_width_i,
                                p0_is_gpa_only_c);
  assign p0_noncanon_c      = CHECK_CANON && !p0_bypass_c && !p0_va_canon_c;
  assign p0_eff_perm_kind_c = (p0_perm_kind_i == 2'b11) ? p0_kind_i : p0_perm_kind_i;

  // Balanced binary-tree priority encoder (lowest-index wins, O(log2 ENTRIES) depth).
  function automatic logic [IDX_W:0] l1_pri_enc(input logic [ENTRIES-1:0] vec);
    logic [ENTRIES-1:0] val_lvl   [0:IDX_W];
    logic [IDX_W-1:0]   idx_lvl   [0:IDX_W][0:ENTRIES-1];
    for (int unsigned d = 0; d <= IDX_W; d++) begin
      val_lvl[d] = {ENTRIES{1'b0}};
      for (int unsigned i = 0; i < ENTRIES; i++) begin
        idx_lvl[d][i] = {IDX_W{1'b0}};
      end
    end
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      val_lvl[0][i] = vec[i];
      idx_lvl[0][i] = IDX_W'(i);
    end
    for (int unsigned d = 0; d < IDX_W; d++) begin
      int unsigned pairs;
      pairs = ENTRIES >> (d + 1);
      for (int unsigned k = 0; k < pairs; k++) begin
        logic l_v, r_v;
        l_v = val_lvl[d][2 * k];
        r_v = val_lvl[d][2 * k + 1];
        val_lvl[d + 1][k] = l_v | r_v;
        idx_lvl[d + 1][k] = l_v ? idx_lvl[d][2 * k] : idx_lvl[d][2 * k + 1];
      end
    end
    l1_pri_enc = {val_lvl[IDX_W][0], idx_lvl[IDX_W][0]};
  endfunction

  logic [ENTRIES-1:0] p0_match_vec_c;
  always_comb begin : comb_p0_cam
    logic [IDX_W:0] enc;
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      p0_match_vec_c[i] = !p0_bypass_c && !p0_noncanon_c && !invalidate_any_c &&
                          l1_tag_match_at(IDX_W'(i), p0_v_i, p0_vs_paged_i, p0_g_paged_i,
                                          p0_va_width_i, p0_g_va_width_i, p0_asid_i, p0_vmid_i,
                                          p0_tid_i, ENABLE_PG16K && p0_pg16k_i,
                                          ENABLE_PG16K && p0_g_pg16k_i, p0_va_i[58:12]);
    end
    enc          = l1_pri_enc(p0_match_vec_c);
    p0_tag_hit_c = enc[IDX_W];
    p0_hit_idx_c = enc[IDX_W-1:0];
  end

  assign p0_pte_ss_c = !non_rv_guest_i && (!p0_v_i || p0_vs_paged_i) &&
                       (ent_perms_q[p0_hit_idx_c][3:1] == 3'b010);
  assign p0_la_rplv_recheck_c = la_mode_i && (!p0_v_i || p0_vs_paged_i) &&
                                (p0_priv_i == HTLB_PRIV_S) && ent_perms_q[p0_hit_idx_c][0];

  always_comb begin : comb_p0_perm
    logic [3:0] eff_perms_v;
    logic       nonrv_wo_ld_deny_v;
    eff_perms_v = {ent_perms_q[p0_hit_idx_c][3],
                   ent_perms_q[p0_hit_idx_c][2] |
                     (x86_wp_bypass_i && (p0_priv_i == HTLB_PRIV_S)),
                   ent_perms_q[p0_hit_idx_c][1:0]};
    nonrv_wo_ld_deny_v = non_rv_guest_i && (p0_eff_perm_kind_c == HTLB_KIND_LOAD) &&
                         (ent_perms_q[p0_hit_idx_c][3:1] == 3'b010);
    if (!p0_v_i) begin
      p0_vs_perm_ok_c = mosaic_pkg::leaf_perm_ok(eff_perms_v, p0_kind_i,
                                                 p0_eff_perm_kind_c, p0_priv_i,
                                                 p0_sum_i, p0_mxr_i) &&
                        !nonrv_wo_ld_deny_v &&
                        (p0_sse_en_i || !p0_pte_ss_c) &&
                        (p0_bypass_pbmt_chk_i || p0_pbmte_i || (ent_pbmt_q[p0_hit_idx_c] == 2'd0));
      p0_g_perm_ok_c  = 1'b1;
      p0_a_ok_c       = ent_a_q[p0_hit_idx_c];
      p0_d_ok_c       = !CHECK_DIRTY || (p0_kind_i != HTLB_KIND_STORE) || ent_d_q[p0_hit_idx_c];
      p0_pbmt_c       = ent_pbmt_q[p0_hit_idx_c];
    end else begin
      p0_vs_perm_ok_c = !p0_vs_paged_i ||
                        (mosaic_pkg::leaf_perm_ok(eff_perms_v, p0_kind_i,
                                                  p0_eff_perm_kind_c, p0_priv_i,
                                                  p0_vs_sum_i, p0_vs_mxr_i | p0_mxr_i) &&
                         !nonrv_wo_ld_deny_v &&
                         (p0_vs_sse_en_i || !p0_pte_ss_c) &&
                         (p0_bypass_pbmt_chk_i || p0_vs_pbmte_i || (ent_pbmt_q[p0_hit_idx_c] == 2'd0)));
      p0_g_perm_ok_c  = !p0_g_paged_i ||
                        (mosaic_pkg::leaf_perm_ok(ent_g_perms_q[p0_hit_idx_c], p0_kind_i,
                                                  p0_eff_perm_kind_c, HTLB_PRIV_U,
                                                  1'b0, p0_mxr_i) &&
                         (p0_pbmte_i || (ent_g_pbmt_q[p0_hit_idx_c] == 2'd0)));
      p0_a_ok_c       = (!p0_vs_paged_i || ent_a_q[p0_hit_idx_c]) &&
                        (!p0_g_paged_i  || ent_g_a_q[p0_hit_idx_c]);
      p0_d_ok_c       = !CHECK_DIRTY || (p0_kind_i != HTLB_KIND_STORE) ||
                        ((!p0_vs_paged_i || ent_d_q[p0_hit_idx_c]) &&
                         (!p0_g_paged_i  || ent_g_d_q[p0_hit_idx_c]));
      if (non_rv_guest_i && p0_vs_paged_i && p0_g_paged_i) begin
        p0_pbmt_c = htlb_max_pbmt(ent_pbmt_q[p0_hit_idx_c], ent_g_pbmt_q[p0_hit_idx_c]);
      end else begin
        p0_pbmt_c = (p0_vs_paged_i && (ent_pbmt_q[p0_hit_idx_c] != 2'd0))
                    ? ent_pbmt_q[p0_hit_idx_c]
                    : (p0_g_paged_i ? ent_g_pbmt_q[p0_hit_idx_c] : ent_pbmt_q[p0_hit_idx_c]);
      end
    end
  end

  assign p0_pmp_known_c  = (!PMP_IN_TLB_EN || !HAS_PMP) ? 1'b1 : ent_pmp_valid_q[p0_hit_idx_c];
  assign p0_pmp_allow_c  = (!PMP_IN_TLB_EN || !HAS_PMP) ? 1'b1
                         : htlb_pmp_allow(HAS_PMP, ent_pmp_m_q[p0_hit_idx_c],
                                          ent_pmp_l_q[p0_hit_idx_c],
                                          ent_pmp_rwx_q[p0_hit_idx_c],
                                          p0_kind_i, p0_eff_perm_kind_c, p0_priv_i);

  assign p0_hit_c        = p0_tag_hit_c && !p0_la_rplv_recheck_c && p0_vs_perm_ok_c &&
                           p0_g_perm_ok_c && p0_a_ok_c && p0_d_ok_c;
  assign p0_perm_fault_c = p0_tag_hit_c && !p0_la_rplv_recheck_c && !p0_vs_perm_ok_c;
  assign p0_miss_c       = !p0_bypass_c && !p0_noncanon_c && !p0_hit_c && !p0_perm_fault_c;
  assign p0_pa_c         = p0_bypass_c ? p0_va_i
                         : htlb_compose_pa(ent_ppn_q[p0_hit_idx_c], p0_va_i,
                                           ent_pg_sz_q[p0_hit_idx_c]);
  assign p0_cause_c      = p0_noncanon_c   ? htlb_page_cause(p0_kind_i, p0_is_gpa_only_c) :
                           p0_perm_fault_c ? htlb_page_cause(p0_kind_i, 1'b0) :
                           (p0_hit_c && p0_pmp_known_c && !p0_pmp_allow_c)
                                           ? htlb_access_cause(p0_kind_i) : 5'd0;
  assign p0_perms_c      = ent_perms_q[p0_hit_idx_c];
  assign p0_pg_sz_c      = ent_pg_sz_q[p0_hit_idx_c];

  assign p0_comb_hit_o        = p0_hit_c;
  assign p0_comb_miss_o       = p0_miss_c;
  assign p0_comb_perm_fault_o = p0_perm_fault_c;
  assign p0_comb_noncanon_o   = p0_noncanon_c;
  assign p0_comb_bypass_o     = p0_bypass_c;
  assign p0_comb_pa_o         = p0_pa_c;
  assign p0_comb_cause_o      = p0_cause_c;
  assign p0_comb_pbmt_o       = p0_hit_c ? p0_pbmt_c : 2'd0;
  assign p0_comb_perms_o      = p0_hit_c ? p0_perms_c : 4'd0;
  assign p0_comb_pte_ss_o     = p0_hit_c && p0_pte_ss_c;
  assign p0_comb_pg_sz_o      = p0_hit_c ? p0_pg_sz_c : PG_SZ_4K;
  assign p0_comb_pmp_known_o  = p0_hit_c ? p0_pmp_known_c : 1'b0;
  assign p0_comb_pmp_allow_o  = p0_hit_c ? p0_pmp_allow_c : 1'b1;

  // ----------------------------------------------------------- Port 1 Lookup
  logic             p1_hit_for_plru_c;
  logic [IDX_W-1:0] p1_hit_idx_for_plru_c;

  generate
    if (DUAL_PORT) begin : g_dual_port
      logic             p1_bypass_c;
      logic             p1_is_gpa_only_c;
      logic             p1_va_canon_c;
      logic             p1_noncanon_c;
      logic [1:0]       p1_eff_perm_kind_c;
      logic             p1_tag_hit_c;
      logic [IDX_W-1:0] p1_hit_idx_c;
      logic             p1_pte_ss_c;
      logic             p1_la_rplv_recheck_c;
      logic             p1_vs_perm_ok_c, p1_g_perm_ok_c, p1_a_ok_c, p1_d_ok_c;
      logic [1:0]       p1_pbmt_c;
      logic             p1_pmp_known_c, p1_pmp_allow_c;
      logic             p1_hit_c, p1_perm_fault_c, p1_miss_c;
      logic [63:0]      p1_pa_c;
      logic [4:0]       p1_cause_c;
      logic [3:0]       p1_perms_c;
      logic [2:0]       p1_pg_sz_c;

      assign p1_bypass_c        = (p1_priv_i == HTLB_PRIV_M) ||
                                  (p1_v_i ? (!p1_vs_paged_i && !p1_g_paged_i) : !p1_vs_paged_i);
      assign p1_is_gpa_only_c   = p1_v_i && !p1_vs_paged_i && p1_g_paged_i;
      assign p1_va_canon_c      = htlb_va_is_canonical(
                                    p1_va_i,
                                    p1_is_gpa_only_c ? p1_g_va_width_i : p1_va_width_i,
                                    p1_is_gpa_only_c);
      assign p1_noncanon_c      = CHECK_CANON && !p1_bypass_c && !p1_va_canon_c;
      assign p1_eff_perm_kind_c = (p1_perm_kind_i == 2'b11) ? p1_kind_i : p1_perm_kind_i;

      logic [ENTRIES-1:0] p1_match_vec_c;
      always_comb begin : comb_p1_cam
        logic [IDX_W:0] enc;
        for (int unsigned i = 0; i < ENTRIES; i++) begin
          p1_match_vec_c[i] = !p1_bypass_c && !p1_noncanon_c && !invalidate_any_c &&
                              l1_tag_match_at(IDX_W'(i), p1_v_i, p1_vs_paged_i, p1_g_paged_i,
                                              p1_va_width_i, p1_g_va_width_i, p1_asid_i, p1_vmid_i,
                                              p1_tid_i, ENABLE_PG16K && p1_pg16k_i,
                                              ENABLE_PG16K && p1_g_pg16k_i, p1_va_i[58:12]);
        end
        enc          = l1_pri_enc(p1_match_vec_c);
        p1_tag_hit_c = enc[IDX_W];
        p1_hit_idx_c = enc[IDX_W-1:0];
      end

      assign p1_pte_ss_c = !non_rv_guest_i && (!p1_v_i || p1_vs_paged_i) &&
                           (ent_perms_q[p1_hit_idx_c][3:1] == 3'b010);
      assign p1_la_rplv_recheck_c = la_mode_i && (!p1_v_i || p1_vs_paged_i) &&
                                    (p1_priv_i == HTLB_PRIV_S) && ent_perms_q[p1_hit_idx_c][0];

      always_comb begin : comb_p1_perm
        logic [3:0] eff_perms_v;
        logic       nonrv_wo_ld_deny_v;
        eff_perms_v = {ent_perms_q[p1_hit_idx_c][3],
                       ent_perms_q[p1_hit_idx_c][2] |
                         (x86_wp_bypass_i && (p1_priv_i == HTLB_PRIV_S)),
                       ent_perms_q[p1_hit_idx_c][1:0]};
        nonrv_wo_ld_deny_v = non_rv_guest_i && (p1_eff_perm_kind_c == HTLB_KIND_LOAD) &&
                             (ent_perms_q[p1_hit_idx_c][3:1] == 3'b010);
        if (!p1_v_i) begin
          p1_vs_perm_ok_c = mosaic_pkg::leaf_perm_ok(eff_perms_v, p1_kind_i,
                                                     p1_eff_perm_kind_c, p1_priv_i,
                                                     p1_sum_i, p1_mxr_i) &&
                            !nonrv_wo_ld_deny_v &&
                            (p1_sse_en_i || !p1_pte_ss_c) &&
                            (p1_bypass_pbmt_chk_i || p1_pbmte_i ||
                             (ent_pbmt_q[p1_hit_idx_c] == 2'd0));
          p1_g_perm_ok_c  = 1'b1;
          p1_a_ok_c       = ent_a_q[p1_hit_idx_c];
          p1_d_ok_c       = !CHECK_DIRTY || (p1_kind_i != HTLB_KIND_STORE) || ent_d_q[p1_hit_idx_c];
          p1_pbmt_c       = ent_pbmt_q[p1_hit_idx_c];
        end else begin
          p1_vs_perm_ok_c = !p1_vs_paged_i ||
                            (mosaic_pkg::leaf_perm_ok(eff_perms_v, p1_kind_i,
                                                      p1_eff_perm_kind_c, p1_priv_i,
                                                      p1_vs_sum_i, p1_vs_mxr_i | p1_mxr_i) &&
                             !nonrv_wo_ld_deny_v &&
                             (p1_vs_sse_en_i || !p1_pte_ss_c) &&
                             (p1_bypass_pbmt_chk_i || p1_vs_pbmte_i ||
                              (ent_pbmt_q[p1_hit_idx_c] == 2'd0)));
          p1_g_perm_ok_c  = !p1_g_paged_i ||
                            (mosaic_pkg::leaf_perm_ok(ent_g_perms_q[p1_hit_idx_c], p1_kind_i,
                                                      p1_eff_perm_kind_c, HTLB_PRIV_U,
                                                      1'b0, p1_mxr_i) &&
                             (p1_pbmte_i || (ent_g_pbmt_q[p1_hit_idx_c] == 2'd0)));
          p1_a_ok_c       = (!p1_vs_paged_i || ent_a_q[p1_hit_idx_c]) &&
                            (!p1_g_paged_i  || ent_g_a_q[p1_hit_idx_c]);
          p1_d_ok_c       = !CHECK_DIRTY || (p1_kind_i != HTLB_KIND_STORE) ||
                            ((!p1_vs_paged_i || ent_d_q[p1_hit_idx_c]) &&
                             (!p1_g_paged_i  || ent_g_d_q[p1_hit_idx_c]));
          if (non_rv_guest_i && p1_vs_paged_i && p1_g_paged_i) begin
            p1_pbmt_c = htlb_max_pbmt(ent_pbmt_q[p1_hit_idx_c], ent_g_pbmt_q[p1_hit_idx_c]);
          end else begin
            p1_pbmt_c = (p1_vs_paged_i && (ent_pbmt_q[p1_hit_idx_c] != 2'd0))
                        ? ent_pbmt_q[p1_hit_idx_c]
                        : (p1_g_paged_i ? ent_g_pbmt_q[p1_hit_idx_c]
                                        : ent_pbmt_q[p1_hit_idx_c]);
          end
        end
      end

      assign p1_pmp_known_c  = (!PMP_IN_TLB_EN || !HAS_PMP) ? 1'b1 : ent_pmp_valid_q[p1_hit_idx_c];
      assign p1_pmp_allow_c  = (!PMP_IN_TLB_EN || !HAS_PMP) ? 1'b1
                             : htlb_pmp_allow(HAS_PMP, ent_pmp_m_q[p1_hit_idx_c],
                                              ent_pmp_l_q[p1_hit_idx_c],
                                              ent_pmp_rwx_q[p1_hit_idx_c],
                                              p1_kind_i, p1_eff_perm_kind_c, p1_priv_i);

      assign p1_hit_c        = p1_tag_hit_c && !p1_la_rplv_recheck_c && p1_vs_perm_ok_c &&
                               p1_g_perm_ok_c && p1_a_ok_c && p1_d_ok_c;
      assign p1_perm_fault_c = p1_tag_hit_c && !p1_la_rplv_recheck_c && !p1_vs_perm_ok_c;
      assign p1_miss_c       = !p1_bypass_c && !p1_noncanon_c && !p1_hit_c && !p1_perm_fault_c;
      assign p1_pa_c         = p1_bypass_c ? p1_va_i
                             : htlb_compose_pa(ent_ppn_q[p1_hit_idx_c], p1_va_i,
                                               ent_pg_sz_q[p1_hit_idx_c]);
      assign p1_cause_c      = p1_noncanon_c   ? htlb_page_cause(p1_kind_i, p1_is_gpa_only_c) :
                               p1_perm_fault_c ? htlb_page_cause(p1_kind_i, 1'b0) :
                               (p1_hit_c && p1_pmp_known_c && !p1_pmp_allow_c)
                                               ? htlb_access_cause(p1_kind_i) : 5'd0;
      assign p1_perms_c      = ent_perms_q[p1_hit_idx_c];
      assign p1_pg_sz_c      = ent_pg_sz_q[p1_hit_idx_c];

      assign p1_comb_hit_o        = p1_hit_c;
      assign p1_comb_miss_o       = p1_miss_c;
      assign p1_comb_perm_fault_o = p1_perm_fault_c;
      assign p1_comb_noncanon_o   = p1_noncanon_c;
      assign p1_comb_bypass_o     = p1_bypass_c;
      assign p1_comb_pa_o         = p1_pa_c;
      assign p1_comb_cause_o      = p1_cause_c;
      assign p1_comb_pbmt_o       = p1_hit_c ? p1_pbmt_c : 2'd0;
      assign p1_comb_perms_o      = p1_hit_c ? p1_perms_c : 4'd0;
      assign p1_comb_pte_ss_o     = p1_hit_c && p1_pte_ss_c;
      assign p1_comb_pg_sz_o      = p1_hit_c ? p1_pg_sz_c : PG_SZ_4K;
      assign p1_comb_pmp_known_o  = p1_hit_c ? p1_pmp_known_c : 1'b0;
      assign p1_comb_pmp_allow_o  = p1_hit_c ? p1_pmp_allow_c : 1'b1;

      assign p1_hit_for_plru_c     = p1_req_valid_i && p1_hit_c;
      assign p1_hit_idx_for_plru_c = p1_hit_idx_c;

      logic        p1_rsp_valid_q, p1_rsp_hit_q, p1_rsp_miss_q;
      logic        p1_rsp_perm_fault_q, p1_rsp_noncanon_q, p1_rsp_bypass_q;
      logic [63:0] p1_rsp_pa_q;
      logic [4:0]  p1_rsp_cause_q;
      logic [1:0]  p1_rsp_pbmt_q;
      logic [3:0]  p1_rsp_perms_q;
      logic        p1_rsp_pte_ss_q;
      logic [2:0]  p1_rsp_pg_sz_q;
      logic        p1_rsp_pmp_known_q, p1_rsp_pmp_allow_q;

      always_ff @(posedge clk) begin : ff_p1_rsp
        if (rst) begin
          p1_rsp_valid_q      <= 1'b0;
          p1_rsp_hit_q        <= 1'b0;
          p1_rsp_miss_q       <= 1'b0;
          p1_rsp_perm_fault_q <= 1'b0;
          p1_rsp_noncanon_q   <= 1'b0;
          p1_rsp_bypass_q     <= 1'b0;
          p1_rsp_pa_q         <= 64'd0;
          p1_rsp_cause_q      <= 5'd0;
          p1_rsp_pbmt_q       <= 2'd0;
          p1_rsp_perms_q      <= 4'd0;
          p1_rsp_pte_ss_q     <= 1'b0;
          p1_rsp_pg_sz_q      <= PG_SZ_4K;
          p1_rsp_pmp_known_q  <= 1'b0;
          p1_rsp_pmp_allow_q  <= 1'b1;
        end else begin
          p1_rsp_valid_q <= p1_req_valid_i;
          if (p1_req_valid_i) begin
            p1_rsp_hit_q        <= p1_hit_c;
            p1_rsp_miss_q       <= p1_miss_c;
            p1_rsp_perm_fault_q <= p1_perm_fault_c;
            p1_rsp_noncanon_q   <= p1_noncanon_c;
            p1_rsp_bypass_q     <= p1_bypass_c;
            p1_rsp_pa_q         <= p1_pa_c;
            p1_rsp_cause_q      <= p1_cause_c;
            p1_rsp_pbmt_q       <= p1_hit_c ? p1_pbmt_c : 2'd0;
            p1_rsp_perms_q      <= p1_hit_c ? p1_perms_c : 4'd0;
            p1_rsp_pte_ss_q     <= p1_hit_c && p1_pte_ss_c;
            p1_rsp_pg_sz_q      <= p1_hit_c ? p1_pg_sz_c : PG_SZ_4K;
            p1_rsp_pmp_known_q  <= p1_hit_c ? p1_pmp_known_c : 1'b0;
            p1_rsp_pmp_allow_q  <= p1_hit_c ? p1_pmp_allow_c : 1'b1;
          end
        end
      end

      assign p1_rsp_valid_o      = p1_rsp_valid_q;
      assign p1_rsp_hit_o        = p1_rsp_hit_q;
      assign p1_rsp_miss_o       = p1_rsp_miss_q;
      assign p1_rsp_perm_fault_o = p1_rsp_perm_fault_q;
      assign p1_rsp_noncanon_o   = p1_rsp_noncanon_q;
      assign p1_rsp_bypass_o     = p1_rsp_bypass_q;
      assign p1_rsp_pa_o         = p1_rsp_pa_q;
      assign p1_rsp_cause_o      = p1_rsp_cause_q;
      assign p1_rsp_pbmt_o       = p1_rsp_pbmt_q;
      assign p1_rsp_perms_o      = p1_rsp_perms_q;
      assign p1_rsp_pte_ss_o     = p1_rsp_pte_ss_q;
      assign p1_rsp_pg_sz_o      = p1_rsp_pg_sz_q;
      assign p1_rsp_pmp_known_o  = p1_rsp_pmp_known_q;
      assign p1_rsp_pmp_allow_o  = p1_rsp_pmp_allow_q;
    end else begin : g_single_port
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_p1_c;
      assign unused_p1_c = p1_req_valid_i ^ (^p1_va_i) ^ (^p1_kind_i) ^ (^p1_perm_kind_i) ^
                           (^p1_priv_i) ^ p1_v_i ^ p1_vs_paged_i ^ p1_g_paged_i ^
                           (^p1_va_width_i) ^ (^p1_g_va_width_i) ^ (^p1_asid_i) ^
                           (^p1_vmid_i) ^ p1_tid_i ^ p1_pg16k_i ^ p1_g_pg16k_i ^
                           p1_sum_i ^ p1_mxr_i ^ p1_vs_sum_i ^ p1_vs_mxr_i ^
                           p1_pbmte_i ^ p1_vs_pbmte_i ^ p1_sse_en_i ^ p1_vs_sse_en_i ^
                           p1_bypass_pbmt_chk_i;
      /* verilator lint_on UNUSEDSIGNAL */

      assign p1_comb_hit_o        = 1'b0;
      assign p1_comb_miss_o       = 1'b0;
      assign p1_comb_perm_fault_o = 1'b0;
      assign p1_comb_noncanon_o   = 1'b0;
      assign p1_comb_bypass_o     = 1'b0;
      assign p1_comb_pa_o         = 64'd0;
      assign p1_comb_cause_o      = 5'd0;
      assign p1_comb_pbmt_o       = 2'd0;
      assign p1_comb_perms_o      = 4'd0;
      assign p1_comb_pte_ss_o     = 1'b0;
      assign p1_comb_pg_sz_o      = PG_SZ_4K;
      assign p1_comb_pmp_known_o  = 1'b0;
      assign p1_comb_pmp_allow_o  = 1'b1;

      assign p1_rsp_valid_o       = 1'b0;
      assign p1_rsp_hit_o         = 1'b0;
      assign p1_rsp_miss_o        = 1'b0;
      assign p1_rsp_perm_fault_o  = 1'b0;
      assign p1_rsp_noncanon_o    = 1'b0;
      assign p1_rsp_bypass_o      = 1'b0;
      assign p1_rsp_pa_o          = 64'd0;
      assign p1_rsp_cause_o       = 5'd0;
      assign p1_rsp_pbmt_o        = 2'd0;
      assign p1_rsp_perms_o       = 4'd0;
      assign p1_rsp_pte_ss_o      = 1'b0;
      assign p1_rsp_pg_sz_o       = PG_SZ_4K;
      assign p1_rsp_pmp_known_o   = 1'b0;
      assign p1_rsp_pmp_allow_o   = 1'b1;

      assign p1_hit_for_plru_c     = 1'b0;
      assign p1_hit_idx_for_plru_c = {IDX_W{1'b0}};
    end
  endgenerate

  // ------------------------------------------------ Tree-PLRU & Fill Selection
  logic [IDX_W-1:0] plru_victim_c;
  logic             fill_dup_found_c;
  logic [IDX_W-1:0] fill_dup_idx_c;
  logic             fill_free_found_c;
  logic [IDX_W-1:0] fill_free_idx_c;
  logic [IDX_W-1:0] fill_idx_c;
  logic             fill_is_evict_c;
  logic             fill_do_c;

  // Walk Tree-PLRU from root (node=1) down IDX_W levels to choose victim.
  always_comb begin : comb_plru_victim
    int unsigned node;
    plru_victim_c = {IDX_W{1'b0}};
    if (ENTRIES > 1) begin
      node = 1;
      for (int unsigned d = 0; d < IDX_W; d++) begin
        logic dir;
        dir = plru_q[node - 1];
        plru_victim_c[IDX_W - 1 - d] = dir;
        node = (node << 1) | int'(dir);
      end
    end
  end

  always_comb begin : comb_fill_slot
    logic [ENTRIES-1:0] dup_vec, free_vec;
    logic [IDX_W:0]     dup_enc, free_enc;
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      dup_vec[i] = ent_valid_q[i] &&
                   (ent_v_q[i] == fill_v_i) &&
                   (!tid_tag_en_i || (ent_tid_q[i] == fill_tid_i)) &&
                   (ent_vs_paged_q[i] == fill_vs_paged_i) &&
                   (ent_g_paged_q[i]  == fill_g_paged_i) &&
                   ((fill_v_i && !fill_vs_paged_i) || (ent_va_width_q[i] == fill_va_width_i)) &&
                   (!fill_v_i || !fill_g_paged_i || (ent_g_va_width_q[i] == fill_g_va_width_i)) &&
                   (!fill_v_i || (ent_vmid_q[i] == fill_vmid_i)) &&
                   ((fill_v_i && !fill_vs_paged_i) || fill_g_i || (ent_asid_q[i] == fill_asid_i)) &&
                   (ent_g_q[i] == fill_g_i) &&
                   ((fill_v_i && !fill_vs_paged_i) || (ent_vs_pg16k_q[i] == (ENABLE_PG16K && fill_vs_pg16k_i))) &&
                   (!fill_v_i || !fill_g_paged_i || (ent_g_pg16k_q[i] == (ENABLE_PG16K && fill_g_pg16k_i))) &&
                   (ent_pg_sz_q[i] == fill_pg_sz_i) &&
                   htlb_vpn_match(ent_vpn_q[i], fill_vpn_i, fill_pg_sz_i);
      free_vec[i] = !ent_valid_q[i];
    end
    dup_enc           = l1_pri_enc(dup_vec);
    free_enc          = l1_pri_enc(free_vec);
    fill_dup_found_c  = dup_enc[IDX_W];
    fill_dup_idx_c    = dup_enc[IDX_W-1:0];
    fill_free_found_c = free_enc[IDX_W];
    fill_free_idx_c   = free_enc[IDX_W-1:0];

    if (fill_dup_found_c)       fill_idx_c = fill_dup_idx_c;
    else if (fill_free_found_c) fill_idx_c = fill_free_idx_c;
    else                        fill_idx_c = plru_victim_c;

    fill_is_evict_c = !fill_dup_found_c && !fill_free_found_c;
    fill_do_c       = fill_valid_i && !invalidate_any_c;
  end

  // Helper to update Tree-PLRU bits for a touched entry index
  function automatic logic [(ENTRIES > 1 ? ENTRIES-1 : 1)-1:0] plru_touch(
      input logic [(ENTRIES > 1 ? ENTRIES-1 : 1)-1:0] cur_plru,
      input logic [IDX_W-1:0]                         idx
  );
    logic [(ENTRIES > 1 ? ENTRIES-1 : 1)-1:0] nxt;
    int unsigned node;
    nxt = cur_plru;
    if (ENTRIES > 1) begin
      node = 1;
      for (int unsigned d = 0; d < IDX_W; d++) begin
        logic b;
        b = idx[IDX_W - 1 - d];
        nxt[node - 1] = ~b;
        node = (node << 1) | int'(b);
      end
    end
    plru_touch = nxt;
  endfunction

  // --------------------------------------------------- Registered P0 & State
  logic        p0_rsp_valid_q, p0_rsp_hit_q, p0_rsp_miss_q;
  logic        p0_rsp_perm_fault_q, p0_rsp_noncanon_q, p0_rsp_bypass_q;
  logic [63:0] p0_rsp_pa_q;
  logic [4:0]  p0_rsp_cause_q;
  logic [1:0]  p0_rsp_pbmt_q;
  logic [3:0]  p0_rsp_perms_q;
  logic        p0_rsp_pte_ss_q;
  logic [2:0]  p0_rsp_pg_sz_q;
  logic        p0_rsp_pmp_known_q, p0_rsp_pmp_allow_q;

  always_ff @(posedge clk) begin : ff_l1_state
    if (rst) begin
      ent_valid_q         <= {ENTRIES{1'b0}};
      ent_v_q             <= {ENTRIES{1'b0}};
      ent_vs_paged_q      <= {ENTRIES{1'b0}};
      ent_g_paged_q       <= {ENTRIES{1'b0}};
      ent_g_q             <= {ENTRIES{1'b0}};
      ent_tid_q           <= {ENTRIES{1'b0}};
      ent_vs_pg16k_q      <= {ENTRIES{1'b0}};
      ent_g_pg16k_q       <= {ENTRIES{1'b0}};
      ent_a_q             <= {ENTRIES{1'b0}};
      ent_d_q             <= {ENTRIES{1'b0}};
      ent_g_a_q           <= {ENTRIES{1'b0}};
      ent_g_d_q           <= {ENTRIES{1'b0}};
      ent_pmp_valid_q     <= {ENTRIES{1'b0}};
      ent_pmp_l_q         <= {ENTRIES{1'b0}};
      ent_pmp_m_q         <= {ENTRIES{1'b0}};
      plru_q              <= '0;
      for (int unsigned i = 0; i < ENTRIES; i++) begin
        ent_va_width_q[i]   <= VA_W_39B;
        ent_g_va_width_q[i] <= VA_W_39B;
        ent_asid_q[i]       <= 16'd0;
        ent_vmid_q[i]       <= 14'd0;
        ent_pg_sz_q[i]      <= PG_SZ_4K;
        ent_g_pg_sz_q[i]    <= PG_SZ_4K;
        ent_vpn_q[i]        <= 47'd0;
        ent_gpa_q[i]        <= 47'd0;
        ent_ppn_q[i]        <= 44'd0;
        ent_perms_q[i]      <= 4'd0;
        ent_pbmt_q[i]       <= 2'd0;
        ent_g_perms_q[i]    <= 4'hF;
        ent_g_pbmt_q[i]     <= 2'd0;
        ent_pmp_rwx_q[i]    <= 3'b111;
      end
      p0_rsp_valid_q      <= 1'b0;
      p0_rsp_hit_q        <= 1'b0;
      p0_rsp_miss_q       <= 1'b0;
      p0_rsp_perm_fault_q <= 1'b0;
      p0_rsp_noncanon_q   <= 1'b0;
      p0_rsp_bypass_q     <= 1'b0;
      p0_rsp_pa_q         <= 64'd0;
      p0_rsp_cause_q      <= 5'd0;
      p0_rsp_pbmt_q       <= 2'd0;
      p0_rsp_perms_q      <= 4'd0;
      p0_rsp_pte_ss_q     <= 1'b0;
      p0_rsp_pg_sz_q      <= PG_SZ_4K;
      p0_rsp_pmp_known_q  <= 1'b0;
      p0_rsp_pmp_allow_q  <= 1'b1;
      hit_ctr_q           <= 32'd0;
      miss_ctr_q          <= 32'd0;
      fill_ctr_q          <= 32'd0;
      evict_ctr_q         <= 32'd0;
    end else begin
      // Register Port 0 lookup response (1-cycle latency)
      p0_rsp_valid_q <= p0_req_valid_i;
      if (p0_req_valid_i) begin
        p0_rsp_hit_q        <= p0_hit_c;
        p0_rsp_miss_q       <= p0_miss_c;
        p0_rsp_perm_fault_q <= p0_perm_fault_c;
        p0_rsp_noncanon_q   <= p0_noncanon_c;
        p0_rsp_bypass_q     <= p0_bypass_c;
        p0_rsp_pa_q         <= p0_pa_c;
        p0_rsp_cause_q      <= p0_cause_c;
        p0_rsp_pbmt_q       <= p0_hit_c ? p0_pbmt_c : 2'd0;
        p0_rsp_perms_q      <= p0_hit_c ? p0_perms_c : 4'd0;
        p0_rsp_pte_ss_q     <= p0_hit_c && p0_pte_ss_c;
        p0_rsp_pg_sz_q      <= p0_hit_c ? p0_pg_sz_c : PG_SZ_4K;
        p0_rsp_pmp_known_q  <= p0_hit_c ? p0_pmp_known_c : 1'b0;
        p0_rsp_pmp_allow_q  <= p0_hit_c ? p0_pmp_allow_c : 1'b1;
        if (p0_hit_c)       hit_ctr_q  <= hit_ctr_q + 32'd1;
        else if (p0_miss_c) miss_ctr_q <= miss_ctr_q + 32'd1;
      end

      // Apply invalidations (1-cycle masked CAM clear)
      if (invalidate_any_c) begin
        ent_valid_q <= ent_valid_q & ~entry_kill_c;
        if (PMP_IN_TLB_EN && pmp_csr_flush_i) begin
          ent_pmp_valid_q <= {ENTRIES{1'b0}};
        end
      end

      // Apply fill (blocked on invalidation cycle to avoid stale install race)
      if (fill_do_c) begin
        ent_valid_q[fill_idx_c]      <= 1'b1;
        ent_v_q[fill_idx_c]          <= fill_v_i;
        ent_vs_paged_q[fill_idx_c]   <= fill_v_i ? fill_vs_paged_i : 1'b1;
        ent_g_paged_q[fill_idx_c]    <= fill_v_i ? fill_g_paged_i  : 1'b0;
        ent_va_width_q[fill_idx_c]   <= fill_va_width_i;
        ent_g_va_width_q[fill_idx_c] <= fill_v_i ? fill_g_va_width_i : VA_W_39B;
        ent_asid_q[fill_idx_c]       <= fill_asid_i;
        ent_vmid_q[fill_idx_c]       <= fill_v_i ? fill_vmid_i : 14'd0;
        ent_g_q[fill_idx_c]          <= fill_g_i;
        ent_tid_q[fill_idx_c]        <= fill_tid_i;
        ent_vs_pg16k_q[fill_idx_c]   <= ENABLE_PG16K && fill_vs_pg16k_i;
        ent_g_pg16k_q[fill_idx_c]    <= ENABLE_PG16K && fill_v_i && fill_g_pg16k_i;
        ent_pg_sz_q[fill_idx_c]      <= fill_pg_sz_i;
        ent_g_pg_sz_q[fill_idx_c]    <= fill_g_pg_sz_i;
        ent_vpn_q[fill_idx_c]        <= fill_vpn_i;
        ent_gpa_q[fill_idx_c]        <= fill_gpa_i;
        ent_ppn_q[fill_idx_c]        <= fill_ppn_i;
        ent_perms_q[fill_idx_c]      <= fill_perms_i;
        ent_a_q[fill_idx_c]          <= fill_a_i;
        ent_d_q[fill_idx_c]          <= fill_d_i;
        ent_pbmt_q[fill_idx_c]       <= fill_pbmt_i;
        ent_g_perms_q[fill_idx_c]    <= fill_g_perms_i;
        ent_g_a_q[fill_idx_c]        <= fill_g_a_i;
        ent_g_d_q[fill_idx_c]        <= fill_g_d_i;
        ent_g_pbmt_q[fill_idx_c]     <= fill_g_pbmt_i;
        ent_pmp_valid_q[fill_idx_c]  <= (!PMP_IN_TLB_EN || !HAS_PMP) ? 1'b1 : fill_pmp_valid_i;
        ent_pmp_rwx_q[fill_idx_c]    <= (!PMP_IN_TLB_EN || !HAS_PMP) ? 3'b111 : fill_pmp_rwx_i;
        ent_pmp_l_q[fill_idx_c]      <= (!PMP_IN_TLB_EN || !HAS_PMP) ? 1'b0 : fill_pmp_l_i;
        ent_pmp_m_q[fill_idx_c]      <= (!PMP_IN_TLB_EN || !HAS_PMP) ? 1'b0 : fill_pmp_m_i;
        fill_ctr_q                   <= fill_ctr_q + 32'd1;
        if (fill_is_evict_c) evict_ctr_q <= evict_ctr_q + 32'd1;
      end

      // Tree-PLRU update priority: fill > Port 0 hit > Port 1 hit
      if (fill_do_c) begin
        plru_q <= plru_touch(plru_q, fill_idx_c);
      end else if (p0_req_valid_i && p0_hit_c) begin
        plru_q <= plru_touch(plru_q, p0_hit_idx_c);
      end else if (p1_hit_for_plru_c) begin
        plru_q <= plru_touch(plru_q, p1_hit_idx_for_plru_c);
      end
    end
  end

  assign p0_rsp_valid_o      = p0_rsp_valid_q;
  assign p0_rsp_hit_o        = p0_rsp_hit_q;
  assign p0_rsp_miss_o       = p0_rsp_miss_q;
  assign p0_rsp_perm_fault_o = p0_rsp_perm_fault_q;
  assign p0_rsp_noncanon_o   = p0_rsp_noncanon_q;
  assign p0_rsp_bypass_o     = p0_rsp_bypass_q;
  assign p0_rsp_pa_o         = p0_rsp_pa_q;
  assign p0_rsp_cause_o      = p0_rsp_cause_q;
  assign p0_rsp_pbmt_o       = p0_rsp_pbmt_q;
  assign p0_rsp_perms_o      = p0_rsp_perms_q;
  assign p0_rsp_pte_ss_o     = p0_rsp_pte_ss_q;
  assign p0_rsp_pg_sz_o      = p0_rsp_pg_sz_q;
  assign p0_rsp_pmp_known_o  = p0_rsp_pmp_known_q;
  assign p0_rsp_pmp_allow_o  = p0_rsp_pmp_allow_q;

  assign o_valid_vec         = ent_valid_q;
  assign o_hit_ctr           = hit_ctr_q;
  assign o_miss_ctr          = miss_ctr_q;
  assign o_fill_ctr          = fill_ctr_q;
  assign o_evict_ctr         = evict_ctr_q;

endmodule : mosaic_l1_tlb

`default_nettype wire
`endif // MOSAIC_L1_TLB_SV_
