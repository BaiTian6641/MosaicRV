// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_hier_mmu -- W4 Chimera-Omni v3.1 Phase 1A Unified Hierarchical MMU.
//
// Combines:
//   - `u_l1_itlb` (`mosaic_l1_tlb`, 32-entry 1-port fully-associative CAM)
//   - `u_l1_dtlb` (`mosaic_l1_tlb`, 32-entry 2-port fully-associative CAM:
//     main LSU0 channel `d0_*` + parallel 1-cycle LSU1/probe channel `d1_*`)
//   - `u_l2_stlb` (`mosaic_l2_stlb`, shared 512-entry 4-way 1RW ICS55 SRAM +
//     16-entry fully-associative Superpage Bypass CAM, fixed 3-cycle hit)
//   - Shared external PTW walk port (`ptw_req_*` / `ptw_rsp_*`, generation-
//     tagged for stale-walk rejection, `xl_cancel_i` safe, accepting native
//     `pg_sz_enc[2:0]` directly for Phase 1C `mosaic_ptw2` hookup).
//
// Negative-control mutant switches (verified KILLED by formal + unit tests):
//   - MOSAIC_HTLB_MUTANT_SFENCE_NOOP
//   - MOSAIC_HTLB_MUTANT_FENCE_WRONG_ADDR
//   - MOSAIC_HTLB_MUTANT_SUPERPAGE_MASK
//   - MOSAIC_HTLB_MUTANT_ASID_LEAK
//   - MOSAIC_HTLB_MUTANT_VMID_LEAK
//   - MOSAIC_HTLB_MUTANT_STALE_INSTALL
//   - MOSAIC_HTLB_MUTANT_NONCANON_HIT
//   - MOSAIC_HTLB_MUTANT_STORE_IGNORES_DIRTY
// ============================================================================

`ifndef MOSAIC_HIER_MMU_SV_
`define MOSAIC_HIER_MMU_SV_

`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*i_rsp_va_width_o*"
lint_off -rule PINMISSING -file "*" -match "*d0_rsp_va_width_o*"
lint_off -rule PINMISSING -file "*" -match "*i_comb_*"
lint_off -rule PINMISSING -file "*" -match "*d1_comb_*"
`verilog
`endif

`default_nettype none

`include "mosaic_pkg.sv"
`include "mosaic_htlb_pkg.sv"

module mosaic_hier_mmu #(
    parameter int unsigned L1I_ENTRIES    = 32,
    parameter int unsigned L1D_ENTRIES    = 32,
    parameter int unsigned L2_SETS        = 128,
    parameter int unsigned L2_WAYS        = 4,
    parameter int unsigned L2_SUP_ENTRIES = 16,
    parameter bit          USE_HARD_SRAM  = 1'b0,
    parameter bit          PMP_IN_TLB_EN  = 1'b1,
    parameter bit          HAS_PMP        = 1'b1,
    parameter bit          ENABLE_PG16K   = 1'b1
) (
    input  logic        clk,
    input  logic        rst,

    // --------------------------------------------------- Channel I (L1-ITLB)
    input  logic        i_req_valid_i,
    output logic        i_req_ready_o,
    input  logic [63:0] i_va_i,
    input  logic [1:0]  i_priv_i,
    input  logic        i_v_i,
    input  logic        i_vs_paged_i,
    input  logic        i_g_paged_i,
    input  logic [1:0]  i_va_width_i,
    input  logic [1:0]  i_g_va_width_i,
    input  logic [15:0] i_asid_i,
    input  logic [13:0] i_vmid_i,
    input  logic        i_tid_i,
    input  logic        i_pg16k_i,
    input  logic        i_g_pg16k_i,
    input  logic        i_sum_i,
    input  logic        i_mxr_i,
    input  logic        i_vs_sum_i,
    input  logic        i_vs_mxr_i,
    input  logic        i_pbmte_i,
    input  logic        i_vs_pbmte_i,
    input  logic        i_sse_en_i,
    input  logic        i_vs_sse_en_i,
    input  logic        i_bypass_pbmt_chk_i,
    input  logic        i_cancel_i,

    output logic        i_rsp_valid_o,
    input  logic        i_rsp_ready_i,
    output logic [63:0] i_rsp_pa_o,
    output logic        i_rsp_fault_o,
    output logic [4:0]  i_rsp_cause_o,
    output logic [63:0] i_rsp_tval_o,
    output logic [1:0]  i_rsp_pbmt_o,
    output logic [3:0]  i_rsp_perms_o,
    output logic        i_rsp_bare_o,
    output logic        i_rsp_pte_ss_o,
    output logic        i_rsp_guest_o,
    output logic [63:0] i_rsp_htval_o,
    output logic [63:0] i_rsp_htinst_o,
    output logic [2:0]  i_rsp_pg_sz_o,
    output logic [1:0]  i_rsp_va_width_o,
    output logic        i_rsp_pmp_known_o,
    output logic        i_rsp_pmp_allow_o,
    output logic [1:0]  i_rsp_hit_level_o,  // 0=L1, 1=L2, 2=PTW, 3=Bypass/Fault
    // 0-cycle combinational L1-ITLB fast-hit outputs (for zero-bubble fetch hits)
    output logic        i_comb_hit_o,
    output logic [63:0] i_comb_pa_o,
    output logic [1:0]  i_comb_pbmt_o,
    output logic        i_comb_pmp_known_o,
    output logic        i_comb_pmp_allow_o,

    // ------------------------------------------- Channel D0 (L1-DTLB Main Port)
    input  logic        d0_req_valid_i,
    output logic        d0_req_ready_o,
    input  logic [63:0] d0_va_i,
    input  logic [1:0]  d0_kind_i,
    input  logic [1:0]  d0_perm_kind_i,
    input  logic [1:0]  d0_priv_i,
    input  logic        d0_v_i,
    input  logic        d0_vs_paged_i,
    input  logic        d0_g_paged_i,
    input  logic [1:0]  d0_va_width_i,
    input  logic [1:0]  d0_g_va_width_i,
    input  logic [15:0] d0_asid_i,
    input  logic [13:0] d0_vmid_i,
    input  logic        d0_tid_i,
    input  logic        d0_pg16k_i,
    input  logic        d0_g_pg16k_i,
    input  logic        d0_sum_i,
    input  logic        d0_mxr_i,
    input  logic        d0_vs_sum_i,
    input  logic        d0_vs_mxr_i,
    input  logic        d0_pbmte_i,
    input  logic        d0_vs_pbmte_i,
    input  logic        d0_sse_en_i,
    input  logic        d0_vs_sse_en_i,
    input  logic        d0_bypass_pbmt_chk_i,
    input  logic        d0_cancel_i,

    output logic        d0_rsp_valid_o,
    input  logic        d0_rsp_ready_i,
    output logic [63:0] d0_rsp_pa_o,
    output logic        d0_rsp_fault_o,
    output logic [4:0]  d0_rsp_cause_o,
    output logic [63:0] d0_rsp_tval_o,
    output logic [1:0]  d0_rsp_pbmt_o,
    output logic [3:0]  d0_rsp_perms_o,
    output logic        d0_rsp_bare_o,
    output logic        d0_rsp_pte_ss_o,
    output logic        d0_rsp_guest_o,
    output logic [63:0] d0_rsp_htval_o,
    output logic [63:0] d0_rsp_htinst_o,
    output logic [2:0]  d0_rsp_pg_sz_o,
    output logic [1:0]  d0_rsp_va_width_o,
    output logic        d0_rsp_pmp_known_o,
    output logic        d0_rsp_pmp_allow_o,
    output logic [1:0]  d0_rsp_hit_level_o, // 0=L1, 1=L2, 2=PTW, 3=Bypass/Fault

    // -------------------------------------- Channel D1 (L1-DTLB Parallel Port 1)
    input  logic        d1_req_valid_i,
    input  logic [63:0] d1_va_i,
    input  logic [1:0]  d1_kind_i,
    input  logic [1:0]  d1_perm_kind_i,
    input  logic [1:0]  d1_priv_i,
    input  logic        d1_v_i,
    input  logic        d1_vs_paged_i,
    input  logic        d1_g_paged_i,
    input  logic [1:0]  d1_va_width_i,
    input  logic [1:0]  d1_g_va_width_i,
    input  logic [15:0] d1_asid_i,
    input  logic [13:0] d1_vmid_i,
    input  logic        d1_tid_i,
    input  logic        d1_pg16k_i,
    input  logic        d1_g_pg16k_i,
    input  logic        d1_sum_i,
    input  logic        d1_mxr_i,
    input  logic        d1_vs_sum_i,
    input  logic        d1_vs_mxr_i,
    input  logic        d1_pbmte_i,
    input  logic        d1_vs_pbmte_i,
    input  logic        d1_sse_en_i,
    input  logic        d1_vs_sse_en_i,
    input  logic        d1_bypass_pbmt_chk_i,

    output logic        d1_rsp_valid_o,
    output logic        d1_rsp_hit_o,
    output logic        d1_rsp_miss_o,
    output logic        d1_rsp_perm_fault_o,
    output logic        d1_rsp_noncanon_o,
    output logic        d1_rsp_bypass_o,
    output logic [63:0] d1_rsp_pa_o,
    output logic [4:0]  d1_rsp_cause_o,
    output logic [1:0]  d1_rsp_pbmt_o,
    output logic [3:0]  d1_rsp_perms_o,
    output logic        d1_rsp_pte_ss_o,
    output logic [2:0]  d1_rsp_pg_sz_o,
    output logic        d1_rsp_pmp_known_o,
    output logic        d1_rsp_pmp_allow_o,
    // 0-cycle combinational D1 L1-DTLB probe outputs (parallel post-decode MPP)
    output logic        d1_comb_hit_o,
    output logic        d1_comb_perm_fault_o,
    output logic        d1_comb_noncanon_o,
    output logic [63:0] d1_comb_pa_o,
    output logic [1:0]  d1_comb_pbmt_o,
    output logic        d1_comb_pmp_known_o,
    output logic        d1_comb_pmp_allow_o,

    // ----------------------------------------- External PTW Walk Port (Phase 1C)
    output logic        ptw_req_valid_o,
    input  logic        ptw_req_ready_i,
    output logic        ptw_req_is_data_o,
    output logic [15:0] ptw_req_gen_o,
    output logic [63:0] ptw_req_va_o,
    output logic [1:0]  ptw_req_kind_o,
    output logic [1:0]  ptw_req_perm_kind_o,
    output logic [1:0]  ptw_req_priv_o,
    output logic        ptw_req_v_o,
    output logic        ptw_req_vs_paged_o,
    output logic        ptw_req_g_paged_o,
    output logic [1:0]  ptw_req_va_width_o,
    output logic [1:0]  ptw_req_g_va_width_o,
    output logic [15:0] ptw_req_asid_o,
    output logic [13:0] ptw_req_vmid_o,
    output logic        ptw_req_tid_o,
    output logic        ptw_req_pg16k_o,
    output logic        ptw_req_g_pg16k_o,
    output logic        ptw_req_sum_o,
    output logic        ptw_req_mxr_o,
    output logic        ptw_req_vs_sum_o,
    output logic        ptw_req_vs_mxr_o,
    output logic        ptw_req_pbmte_o,
    output logic        ptw_req_vs_pbmte_o,
    output logic        ptw_req_sse_en_o,
    output logic        ptw_req_vs_sse_en_o,
    output logic        ptw_cancel_o,

    input  logic        ptw_rsp_valid_i,
    output logic        ptw_rsp_ready_o,
    input  logic [63:0] ptw_rsp_pa_i,
    input  logic        ptw_rsp_fault_i,
    input  logic [4:0]  ptw_rsp_cause_i,
    input  logic [63:0] ptw_rsp_tval_i,
    input  logic        ptw_rsp_bare_i,
    input  logic [2:0]  ptw_rsp_pg_sz_i,
    input  logic [2:0]  ptw_rsp_g_pg_sz_i,
    input  logic [1:0]  ptw_rsp_va_width_i       = 2'd0,
    input  logic        ptw_rsp_va_width_valid_i = 1'b0,
    input  logic        ptw_rsp_no_install_i     = 1'b0,
    input  logic [63:0] ptw_rsp_gpa_i,
    input  logic [3:0]  ptw_rsp_perms_i,
    input  logic [2:0]  ptw_rsp_attr_i,      // {G, A, D}
    input  logic [1:0]  ptw_rsp_pbmt_i,
    input  logic [3:0]  ptw_rsp_g_perms_i,
    input  logic [2:0]  ptw_rsp_g_attr_i,    // {G, A, D}
    input  logic [1:0]  ptw_rsp_g_pbmt_i,
    input  logic        ptw_rsp_guest_i,
    input  logic [63:0] ptw_rsp_htval_i,
    input  logic [63:0] ptw_rsp_htinst_i,
    input  logic        ptw_rsp_pmp_valid_i,
    input  logic [2:0]  ptw_rsp_pmp_rwx_i,
    input  logic        ptw_rsp_pmp_l_i,
    input  logic        ptw_rsp_pmp_m_i,

    // --------------------------------------------------- Shared Invalidations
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
    output logic        o_inv_busy,
    output logic [15:0] o_gen,
    output logic        o_l2_c0_accept,
    output logic        o_l2_c1_accept,
    output logic        o_l2_rsp_valid,
    output logic        o_l2_rsp_client,
    output logic        o_l2_rsp_hit,
    output logic        o_l2_rsp_from_sup,
    output logic [31:0] o_l1i_hit_ctr,
    output logic [31:0] o_l1d_hit_ctr,
    output logic [31:0] o_l2_hit_ctr,
    output logic [31:0] o_l2_sup_hit_ctr,
    output logic [31:0] o_l2_miss_ctr,
    output logic [31:0] o_ptw_walk_ctr,
    output logic [31:0] o_stale_drop_ctr,
    output logic [31:0] o_cancel_ctr,
    output logic [31:0] o_sfence_ctr
`ifdef MOSAIC_FORMAL_OBS
    ,
    output logic [L1I_ENTRIES-1:0] f_l1i_valid_vec_o,
    output logic [L1D_ENTRIES-1:0] f_l1d_valid_vec_o,
    output logic                   f_ptw_install_ok_o
`endif
);

  import mosaic_htlb_pkg::*;

  localparam logic [1:0] HIT_LVL_L1     = 2'd0;
  localparam logic [1:0] HIT_LVL_L2     = 2'd1;
  localparam logic [1:0] HIT_LVL_PTW    = 2'd2;
  localparam logic [1:0] HIT_LVL_BYPASS = 2'd3;

`ifdef MOSAIC_HTLB_MUTANT_STALE_INSTALL
  localparam bit CHECK_STALE_GEN = 1'b0;
`else
  localparam bit CHECK_STALE_GEN = 1'b1;
`endif

  // Unused upper bits of PTW addresses / unused G-stage global bit
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_ptw_bits_c;
  assign unused_ptw_bits_c = (^ptw_rsp_pa_i[63:56]) ^ (^ptw_rsp_pa_i[11:0]) ^
                             (^ptw_rsp_gpa_i[63:59]) ^ (^ptw_rsp_gpa_i[11:0]) ^
                             ptw_rsp_g_attr_i[2];
  /* verilator lint_on UNUSEDSIGNAL */

  // ------------------------------------------------ Generation & Invalidation
  logic        sfence_canon_c, sfence_eff_c;
  logic        hf_vvma_canon_c, hf_vvma_eff_c;
  logic        hf_gvma_canon_c, hf_gvma_eff_c;
  logic        tid_flush_eff_c, flush_all_eff_c;
  logic        invalidate_any_c;
  logic [15:0] gen_q;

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

  // ------------------------------------------------------ Channel FSM States
  typedef enum logic [2:0] {
    CH_IDLE     = 3'd0,
    CH_L2_REQ   = 3'd1,
    CH_L2_WAIT  = 3'd2,
    CH_PTW_REQ  = 3'd3,
    CH_PTW_WAIT = 3'd4,
    CH_RSP      = 3'd5
  } ch_state_e;

  ch_state_e i_state_q, d0_state_q;

  // Latched miss request state: Channel I
  logic [15:0] i_req_gen_q;
  logic [1:0]  i_l2_seq_q;
  logic [63:0] i_va_q;
  logic [1:0]  i_priv_q, i_va_width_q, i_g_va_width_q;
  logic        i_v_q, i_vs_paged_q, i_g_paged_q;
  logic [15:0] i_asid_q;
  logic [13:0] i_vmid_q;
  logic        i_tid_q, i_pg16k_q, i_g_pg16k_q;
  logic        i_sum_q, i_mxr_q, i_vs_sum_q, i_vs_mxr_q;
  logic        i_pbmte_q, i_vs_pbmte_q, i_sse_en_q, i_vs_sse_en_q, i_bypass_pbmt_q;

  // Latched miss request state: Channel D0
  logic [15:0] d0_req_gen_q;
  logic [1:0]  d0_l2_seq_q;
  logic [63:0] d0_va_q;
  logic [1:0]  d0_kind_q, d0_perm_kind_q, d0_priv_q, d0_va_width_q, d0_g_va_width_q;
  logic        d0_v_q, d0_vs_paged_q, d0_g_paged_q;
  logic [15:0] d0_asid_q;
  logic [13:0] d0_vmid_q;
  logic        d0_tid_q, d0_pg16k_q, d0_g_pg16k_q;
  logic        d0_sum_q, d0_mxr_q, d0_vs_sum_q, d0_vs_mxr_q;
  logic        d0_pbmte_q, d0_vs_pbmte_q, d0_sse_en_q, d0_vs_sse_en_q, d0_bypass_pbmt_q;

  // Registered response buffers: Channel I and Channel D0
  logic [63:0] i_rsp_pa_q, i_rsp_tval_q, i_rsp_htval_q, i_rsp_htinst_q;
  logic        i_rsp_fault_q, i_rsp_bare_q, i_rsp_pte_ss_q, i_rsp_guest_q;
  logic [4:0]  i_rsp_cause_q;
  logic [1:0]  i_rsp_pbmt_q, i_rsp_hit_level_q;
  logic [3:0]  i_rsp_perms_q;
  logic [2:0]  i_rsp_pg_sz_q;
  logic [1:0]  i_rsp_va_width_q;
  logic        i_rsp_pmp_known_q, i_rsp_pmp_allow_q;

  logic [63:0] d0_rsp_pa_q, d0_rsp_tval_q, d0_rsp_htval_q, d0_rsp_htinst_q;
  logic        d0_rsp_fault_q, d0_rsp_bare_q, d0_rsp_pte_ss_q, d0_rsp_guest_q;
  logic [4:0]  d0_rsp_cause_q;
  logic [1:0]  d0_rsp_pbmt_q, d0_rsp_hit_level_q;
  logic [3:0]  d0_rsp_perms_q;
  logic [2:0]  d0_rsp_pg_sz_q;
  logic [1:0]  d0_rsp_va_width_q;
  logic        d0_rsp_pmp_known_q, d0_rsp_pmp_allow_q;

  // PTW ownership & round-robin arbiter
  logic        ptw_busy_q;
  logic        ptw_owner_q;      // 0 = I, 1 = D0
  logic        ptw_arb_last_q;
  logic [31:0] ptw_walk_ctr_q, stale_drop_ctr_q, cancel_ctr_q, sfence_ctr_q;

  // ------------------------------------------------ L1-ITLB (32-entry 1-port)
  logic        l1i_comb_hit, l1i_comb_miss, l1i_comb_perm_fault;
  logic        l1i_comb_noncanon, l1i_comb_bypass;
  logic [63:0] l1i_comb_pa;
  logic [4:0]  l1i_comb_cause;
  logic [1:0]  l1i_comb_pbmt;
  logic [3:0]  l1i_comb_perms;
  logic        l1i_comb_pte_ss;
  logic [2:0]  l1i_comb_pg_sz;
  logic        l1i_comb_pmp_known, l1i_comb_pmp_allow;
  logic [L1I_ENTRIES-1:0] l1i_valid_vec;

  logic        l1i_fill_valid_c;
  logic [46:0] l1i_fill_vpn_c, l1i_fill_gpa_c;
  logic [43:0] l1i_fill_ppn_c;
  logic [2:0]  l1i_fill_pg_sz_c, l1i_fill_g_pg_sz_c;
  logic        l1i_fill_v_c, l1i_fill_vs_paged_c, l1i_fill_g_paged_c;
  logic [1:0]  l1i_fill_va_width_c, l1i_fill_g_va_width_c;
  logic [15:0] l1i_fill_asid_c;
  logic [13:0] l1i_fill_vmid_c;
  logic        l1i_fill_g_c, l1i_fill_tid_c, l1i_fill_vs_pg16k_c, l1i_fill_g_pg16k_c;
  logic [3:0]  l1i_fill_perms_c, l1i_fill_g_perms_c;
  logic        l1i_fill_a_c, l1i_fill_d_c, l1i_fill_g_a_c, l1i_fill_g_d_c;
  logic [1:0]  l1i_fill_pbmt_c, l1i_fill_g_pbmt_c;
  logic        l1i_fill_pmp_valid_c, l1i_fill_pmp_l_c, l1i_fill_pmp_m_c;
  logic [2:0]  l1i_fill_pmp_rwx_c;

  logic i_accept_c;
  assign i_req_ready_o = !invalidate_any_c &&
                         ((i_state_q == CH_IDLE) || ((i_state_q == CH_RSP) && i_rsp_ready_i));
  assign i_accept_c    = i_req_valid_i && i_req_ready_o && !i_cancel_i;

  /* verilator lint_off PINCONNECTEMPTY */
  mosaic_l1_tlb #(
      .ENTRIES       (L1I_ENTRIES),
      .DUAL_PORT     (1'b0),
      .PMP_IN_TLB_EN (PMP_IN_TLB_EN),
      .HAS_PMP       (HAS_PMP),
      .ENABLE_PG16K  (ENABLE_PG16K)
  ) u_l1_itlb (
      .clk                      (clk),
      .rst                      (rst),
      .p0_req_valid_i           (i_accept_c),
      .p0_va_i                  (i_va_i),
      .p0_kind_i                (HTLB_KIND_FETCH),
      .p0_perm_kind_i           (HTLB_KIND_FETCH),
      .p0_priv_i                (i_priv_i),
      .p0_v_i                   (i_v_i),
      .p0_vs_paged_i            (i_vs_paged_i),
      .p0_g_paged_i             (i_g_paged_i),
      .p0_va_width_i            (i_va_width_i),
      .p0_g_va_width_i          (i_g_va_width_i),
      .p0_asid_i                (i_asid_i),
      .p0_vmid_i                (i_vmid_i),
      .p0_tid_i                 (i_tid_i),
      .p0_pg16k_i               (i_pg16k_i),
      .p0_g_pg16k_i             (i_g_pg16k_i),
      .p0_sum_i                 (i_sum_i),
      .p0_mxr_i                 (i_mxr_i),
      .p0_vs_sum_i              (i_vs_sum_i),
      .p0_vs_mxr_i              (i_vs_mxr_i),
      .p0_pbmte_i               (i_pbmte_i),
      .p0_vs_pbmte_i            (i_vs_pbmte_i),
      .p0_sse_en_i              (i_sse_en_i),
      .p0_vs_sse_en_i           (i_vs_sse_en_i),
      .p0_bypass_pbmt_chk_i     (i_bypass_pbmt_chk_i),
      .p0_comb_hit_o            (l1i_comb_hit),
      .p0_comb_miss_o           (l1i_comb_miss),
      .p0_comb_perm_fault_o     (l1i_comb_perm_fault),
      .p0_comb_noncanon_o       (l1i_comb_noncanon),
      .p0_comb_bypass_o         (l1i_comb_bypass),
      .p0_comb_pa_o             (l1i_comb_pa),
      .p0_comb_cause_o          (l1i_comb_cause),
      .p0_comb_pbmt_o           (l1i_comb_pbmt),
      .p0_comb_perms_o          (l1i_comb_perms),
      .p0_comb_pte_ss_o         (l1i_comb_pte_ss),
      .p0_comb_pg_sz_o          (l1i_comb_pg_sz),
      .p0_comb_pmp_known_o      (l1i_comb_pmp_known),
      .p0_comb_pmp_allow_o      (l1i_comb_pmp_allow),
      .p0_rsp_valid_o           (),
      .p0_rsp_hit_o             (),
      .p0_rsp_miss_o            (),
      .p0_rsp_perm_fault_o      (),
      .p0_rsp_noncanon_o        (),
      .p0_rsp_bypass_o          (),
      .p0_rsp_pa_o              (),
      .p0_rsp_cause_o           (),
      .p0_rsp_pbmt_o            (),
      .p0_rsp_perms_o           (),
      .p0_rsp_pte_ss_o          (),
      .p0_rsp_pg_sz_o           (),
      .p0_rsp_pmp_known_o       (),
      .p0_rsp_pmp_allow_o       (),
      .p1_req_valid_i           (1'b0),
      .p1_va_i                  (64'd0),
      .p1_kind_i                (HTLB_KIND_LOAD),
      .p1_perm_kind_i           (2'b11),
      .p1_priv_i                (HTLB_PRIV_U),
      .p1_v_i                   (1'b0),
      .p1_vs_paged_i            (1'b0),
      .p1_g_paged_i             (1'b0),
      .p1_va_width_i            (VA_W_39B),
      .p1_g_va_width_i          (VA_W_39B),
      .p1_asid_i                (16'd0),
      .p1_vmid_i                (14'd0),
      .p1_tid_i                 (1'b0),
      .p1_pg16k_i               (1'b0),
      .p1_g_pg16k_i             (1'b0),
      .p1_sum_i                 (1'b0),
      .p1_mxr_i                 (1'b0),
      .p1_vs_sum_i              (1'b0),
      .p1_vs_mxr_i              (1'b0),
      .p1_pbmte_i               (1'b0),
      .p1_vs_pbmte_i            (1'b0),
      .p1_sse_en_i              (1'b0),
      .p1_vs_sse_en_i           (1'b0),
      .p1_bypass_pbmt_chk_i     (1'b0),
      .p1_comb_hit_o            (),
      .p1_comb_miss_o           (),
      .p1_comb_perm_fault_o     (),
      .p1_comb_noncanon_o       (),
      .p1_comb_bypass_o         (),
      .p1_comb_pa_o             (),
      .p1_comb_cause_o          (),
      .p1_comb_pbmt_o           (),
      .p1_comb_perms_o          (),
      .p1_comb_pte_ss_o         (),
      .p1_comb_pg_sz_o          (),
      .p1_comb_pmp_known_o      (),
      .p1_comb_pmp_allow_o      (),
      .p1_rsp_valid_o           (),
      .p1_rsp_hit_o             (),
      .p1_rsp_miss_o            (),
      .p1_rsp_perm_fault_o      (),
      .p1_rsp_noncanon_o        (),
      .p1_rsp_bypass_o          (),
      .p1_rsp_pa_o              (),
      .p1_rsp_cause_o           (),
      .p1_rsp_pbmt_o            (),
      .p1_rsp_perms_o           (),
      .p1_rsp_pte_ss_o          (),
      .p1_rsp_pg_sz_o           (),
      .p1_rsp_pmp_known_o       (),
      .p1_rsp_pmp_allow_o       (),
      .fill_valid_i             (l1i_fill_valid_c),
      .fill_vpn_i               (l1i_fill_vpn_c),
      .fill_gpa_i               (l1i_fill_gpa_c),
      .fill_ppn_i               (l1i_fill_ppn_c),
      .fill_pg_sz_i             (l1i_fill_pg_sz_c),
      .fill_g_pg_sz_i           (l1i_fill_g_pg_sz_c),
      .fill_v_i                 (l1i_fill_v_c),
      .fill_vs_paged_i          (l1i_fill_vs_paged_c),
      .fill_g_paged_i           (l1i_fill_g_paged_c),
      .fill_va_width_i          (l1i_fill_va_width_c),
      .fill_g_va_width_i        (l1i_fill_g_va_width_c),
      .fill_asid_i              (l1i_fill_asid_c),
      .fill_vmid_i              (l1i_fill_vmid_c),
      .fill_g_i                 (l1i_fill_g_c),
      .fill_tid_i               (l1i_fill_tid_c),
      .fill_vs_pg16k_i          (l1i_fill_vs_pg16k_c),
      .fill_g_pg16k_i           (l1i_fill_g_pg16k_c),
      .fill_perms_i             (l1i_fill_perms_c),
      .fill_a_i                 (l1i_fill_a_c),
      .fill_d_i                 (l1i_fill_d_c),
      .fill_pbmt_i              (l1i_fill_pbmt_c),
      .fill_g_perms_i           (l1i_fill_g_perms_c),
      .fill_g_a_i               (l1i_fill_g_a_c),
      .fill_g_d_i               (l1i_fill_g_d_c),
      .fill_g_pbmt_i            (l1i_fill_g_pbmt_c),
      .fill_pmp_valid_i         (l1i_fill_pmp_valid_c),
      .fill_pmp_rwx_i           (l1i_fill_pmp_rwx_c),
      .fill_pmp_l_i             (l1i_fill_pmp_l_c),
      .fill_pmp_m_i             (l1i_fill_pmp_m_c),
      .tid_tag_en_i             (tid_tag_en_i),
      .sfence_valid_i           (sfence_valid_i),
      .sfence_va_i              (sfence_va_i),
      .sfence_has_va_i          (sfence_has_va_i),
      .sfence_asid_i            (sfence_asid_i),
      .sfence_has_asid_i        (sfence_has_asid_i),
      .sfence_va_width_i        (sfence_va_width_i),
      .hfence_vvma_valid_i      (hfence_vvma_valid_i),
      .hfence_vvma_va_i         (hfence_vvma_va_i),
      .hfence_vvma_has_va_i     (hfence_vvma_has_va_i),
      .hfence_vvma_asid_i       (hfence_vvma_asid_i),
      .hfence_vvma_has_asid_i   (hfence_vvma_has_asid_i),
      .hfence_vvma_vmid_i       (hfence_vvma_vmid_i),
      .hfence_vvma_va_width_i   (hfence_vvma_va_width_i),
      .hfence_gvma_valid_i      (hfence_gvma_valid_i),
      .hfence_gvma_gpa_i        (hfence_gvma_gpa_i),
      .hfence_gvma_has_gpa_i    (hfence_gvma_has_gpa_i),
      .hfence_gvma_vmid_i       (hfence_gvma_vmid_i),
      .hfence_gvma_has_vmid_i   (hfence_gvma_has_vmid_i),
      .hfence_gvma_va_width_i   (hfence_gvma_va_width_i),
      .satp_write_i             (satp_write_i),
      .pmp_csr_flush_i          (pmp_csr_flush_i),
      .tid_flush_valid_i        (tid_flush_valid_i),
      .tid_flush_id_i           (tid_flush_id_i),
      .flush_all_i              (flush_all_i),
      .non_rv_guest_i           (non_rv_guest_i),
      .x86_wp_bypass_i          (x86_wp_bypass_i),
      .la_mode_i                (la_mode_i),
      .o_valid_vec              (l1i_valid_vec),
      .o_hit_ctr                (o_l1i_hit_ctr),
      .o_miss_ctr               (),
      .o_fill_ctr               (),
      .o_evict_ctr              ()
  );

  // ------------------------------------------------ L1-DTLB (32-entry 2-port)
  logic        l1d_comb_hit, l1d_comb_miss, l1d_comb_perm_fault;
  logic        l1d_comb_noncanon, l1d_comb_bypass;
  logic [63:0] l1d_comb_pa;
  logic [4:0]  l1d_comb_cause;
  logic [1:0]  l1d_comb_pbmt;
  logic [3:0]  l1d_comb_perms;
  logic        l1d_comb_pte_ss;
  logic [2:0]  l1d_comb_pg_sz;
  logic        l1d_comb_pmp_known, l1d_comb_pmp_allow;
  logic [L1D_ENTRIES-1:0] l1d_valid_vec;

  logic        l1d_fill_valid_c;
  logic [46:0] l1d_fill_vpn_c, l1d_fill_gpa_c;
  logic [43:0] l1d_fill_ppn_c;
  logic [2:0]  l1d_fill_pg_sz_c, l1d_fill_g_pg_sz_c;
  logic        l1d_fill_v_c, l1d_fill_vs_paged_c, l1d_fill_g_paged_c;
  logic [1:0]  l1d_fill_va_width_c, l1d_fill_g_va_width_c;
  logic [15:0] l1d_fill_asid_c;
  logic [13:0] l1d_fill_vmid_c;
  logic        l1d_fill_g_c, l1d_fill_tid_c, l1d_fill_vs_pg16k_c, l1d_fill_g_pg16k_c;
  logic [3:0]  l1d_fill_perms_c, l1d_fill_g_perms_c;
  logic        l1d_fill_a_c, l1d_fill_d_c, l1d_fill_g_a_c, l1d_fill_g_d_c;
  logic [1:0]  l1d_fill_pbmt_c, l1d_fill_g_pbmt_c;
  logic        l1d_fill_pmp_valid_c, l1d_fill_pmp_l_c, l1d_fill_pmp_m_c;
  logic [2:0]  l1d_fill_pmp_rwx_c;

  logic d0_accept_c;
  assign d0_req_ready_o = !invalidate_any_c &&
                          ((d0_state_q == CH_IDLE) || ((d0_state_q == CH_RSP) && d0_rsp_ready_i));
  assign d0_accept_c    = d0_req_valid_i && d0_req_ready_o && !d0_cancel_i;

  mosaic_l1_tlb #(
      .ENTRIES       (L1D_ENTRIES),
      .DUAL_PORT     (1'b1),
      .PMP_IN_TLB_EN (PMP_IN_TLB_EN),
      .HAS_PMP       (HAS_PMP),
      .ENABLE_PG16K  (ENABLE_PG16K)
  ) u_l1_dtlb (
      .clk                      (clk),
      .rst                      (rst),
      .p0_req_valid_i           (d0_accept_c),
      .p0_va_i                  (d0_va_i),
      .p0_kind_i                (d0_kind_i),
      .p0_perm_kind_i           (d0_perm_kind_i),
      .p0_priv_i                (d0_priv_i),
      .p0_v_i                   (d0_v_i),
      .p0_vs_paged_i            (d0_vs_paged_i),
      .p0_g_paged_i             (d0_g_paged_i),
      .p0_va_width_i            (d0_va_width_i),
      .p0_g_va_width_i          (d0_g_va_width_i),
      .p0_asid_i                (d0_asid_i),
      .p0_vmid_i                (d0_vmid_i),
      .p0_tid_i                 (d0_tid_i),
      .p0_pg16k_i               (d0_pg16k_i),
      .p0_g_pg16k_i             (d0_g_pg16k_i),
      .p0_sum_i                 (d0_sum_i),
      .p0_mxr_i                 (d0_mxr_i),
      .p0_vs_sum_i              (d0_vs_sum_i),
      .p0_vs_mxr_i              (d0_vs_mxr_i),
      .p0_pbmte_i               (d0_pbmte_i),
      .p0_vs_pbmte_i            (d0_vs_pbmte_i),
      .p0_sse_en_i              (d0_sse_en_i),
      .p0_vs_sse_en_i           (d0_vs_sse_en_i),
      .p0_bypass_pbmt_chk_i     (d0_bypass_pbmt_chk_i),
      .p0_comb_hit_o            (l1d_comb_hit),
      .p0_comb_miss_o           (l1d_comb_miss),
      .p0_comb_perm_fault_o     (l1d_comb_perm_fault),
      .p0_comb_noncanon_o       (l1d_comb_noncanon),
      .p0_comb_bypass_o         (l1d_comb_bypass),
      .p0_comb_pa_o             (l1d_comb_pa),
      .p0_comb_cause_o          (l1d_comb_cause),
      .p0_comb_pbmt_o           (l1d_comb_pbmt),
      .p0_comb_perms_o          (l1d_comb_perms),
      .p0_comb_pte_ss_o         (l1d_comb_pte_ss),
      .p0_comb_pg_sz_o          (l1d_comb_pg_sz),
      .p0_comb_pmp_known_o      (l1d_comb_pmp_known),
      .p0_comb_pmp_allow_o      (l1d_comb_pmp_allow),
      .p0_rsp_valid_o           (),
      .p0_rsp_hit_o             (),
      .p0_rsp_miss_o            (),
      .p0_rsp_perm_fault_o      (),
      .p0_rsp_noncanon_o        (),
      .p0_rsp_bypass_o          (),
      .p0_rsp_pa_o              (),
      .p0_rsp_cause_o           (),
      .p0_rsp_pbmt_o            (),
      .p0_rsp_perms_o           (),
      .p0_rsp_pte_ss_o          (),
      .p0_rsp_pg_sz_o           (),
      .p0_rsp_pmp_known_o       (),
      .p0_rsp_pmp_allow_o       (),
      .p1_req_valid_i           (d1_req_valid_i),
      .p1_va_i                  (d1_va_i),
      .p1_kind_i                (d1_kind_i),
      .p1_perm_kind_i           (d1_perm_kind_i),
      .p1_priv_i                (d1_priv_i),
      .p1_v_i                   (d1_v_i),
      .p1_vs_paged_i            (d1_vs_paged_i),
      .p1_g_paged_i             (d1_g_paged_i),
      .p1_va_width_i            (d1_va_width_i),
      .p1_g_va_width_i          (d1_g_va_width_i),
      .p1_asid_i                (d1_asid_i),
      .p1_vmid_i                (d1_vmid_i),
      .p1_tid_i                 (d1_tid_i),
      .p1_pg16k_i               (d1_pg16k_i),
      .p1_g_pg16k_i             (d1_g_pg16k_i),
      .p1_sum_i                 (d1_sum_i),
      .p1_mxr_i                 (d1_mxr_i),
      .p1_vs_sum_i              (d1_vs_sum_i),
      .p1_vs_mxr_i              (d1_vs_mxr_i),
      .p1_pbmte_i               (d1_pbmte_i),
      .p1_vs_pbmte_i            (d1_vs_pbmte_i),
      .p1_sse_en_i              (d1_sse_en_i),
      .p1_vs_sse_en_i           (d1_vs_sse_en_i),
      .p1_bypass_pbmt_chk_i     (d1_bypass_pbmt_chk_i),
      .p1_comb_hit_o            (d1_comb_hit_o),
      .p1_comb_miss_o           (),
      .p1_comb_perm_fault_o     (d1_comb_perm_fault_o),
      .p1_comb_noncanon_o       (d1_comb_noncanon_o),
      .p1_comb_bypass_o         (),
      .p1_comb_pa_o             (d1_comb_pa_o),
      .p1_comb_cause_o          (),
      .p1_comb_pbmt_o           (d1_comb_pbmt_o),
      .p1_comb_perms_o          (),
      .p1_comb_pte_ss_o         (),
      .p1_comb_pg_sz_o          (),
      .p1_comb_pmp_known_o      (d1_comb_pmp_known_o),
      .p1_comb_pmp_allow_o      (d1_comb_pmp_allow_o),
      .p1_rsp_valid_o           (d1_rsp_valid_o),
      .p1_rsp_hit_o             (d1_rsp_hit_o),
      .p1_rsp_miss_o            (d1_rsp_miss_o),
      .p1_rsp_perm_fault_o      (d1_rsp_perm_fault_o),
      .p1_rsp_noncanon_o        (d1_rsp_noncanon_o),
      .p1_rsp_bypass_o          (d1_rsp_bypass_o),
      .p1_rsp_pa_o              (d1_rsp_pa_o),
      .p1_rsp_cause_o           (d1_rsp_cause_o),
      .p1_rsp_pbmt_o            (d1_rsp_pbmt_o),
      .p1_rsp_perms_o           (d1_rsp_perms_o),
      .p1_rsp_pte_ss_o          (d1_rsp_pte_ss_o),
      .p1_rsp_pg_sz_o           (d1_rsp_pg_sz_o),
      .p1_rsp_pmp_known_o       (d1_rsp_pmp_known_o),
      .p1_rsp_pmp_allow_o       (d1_rsp_pmp_allow_o),
      .fill_valid_i             (l1d_fill_valid_c),
      .fill_vpn_i               (l1d_fill_vpn_c),
      .fill_gpa_i               (l1d_fill_gpa_c),
      .fill_ppn_i               (l1d_fill_ppn_c),
      .fill_pg_sz_i             (l1d_fill_pg_sz_c),
      .fill_g_pg_sz_i           (l1d_fill_g_pg_sz_c),
      .fill_v_i                 (l1d_fill_v_c),
      .fill_vs_paged_i          (l1d_fill_vs_paged_c),
      .fill_g_paged_i           (l1d_fill_g_paged_c),
      .fill_va_width_i          (l1d_fill_va_width_c),
      .fill_g_va_width_i        (l1d_fill_g_va_width_c),
      .fill_asid_i              (l1d_fill_asid_c),
      .fill_vmid_i              (l1d_fill_vmid_c),
      .fill_g_i                 (l1d_fill_g_c),
      .fill_tid_i               (l1d_fill_tid_c),
      .fill_vs_pg16k_i          (l1d_fill_vs_pg16k_c),
      .fill_g_pg16k_i           (l1d_fill_g_pg16k_c),
      .fill_perms_i             (l1d_fill_perms_c),
      .fill_a_i                 (l1d_fill_a_c),
      .fill_d_i                 (l1d_fill_d_c),
      .fill_pbmt_i              (l1d_fill_pbmt_c),
      .fill_g_perms_i           (l1d_fill_g_perms_c),
      .fill_g_a_i               (l1d_fill_g_a_c),
      .fill_g_d_i               (l1d_fill_g_d_c),
      .fill_g_pbmt_i            (l1d_fill_g_pbmt_c),
      .fill_pmp_valid_i         (l1d_fill_pmp_valid_c),
      .fill_pmp_rwx_i           (l1d_fill_pmp_rwx_c),
      .fill_pmp_l_i             (l1d_fill_pmp_l_c),
      .fill_pmp_m_i             (l1d_fill_pmp_m_c),
      .tid_tag_en_i             (tid_tag_en_i),
      .sfence_valid_i           (sfence_valid_i),
      .sfence_va_i              (sfence_va_i),
      .sfence_has_va_i          (sfence_has_va_i),
      .sfence_asid_i            (sfence_asid_i),
      .sfence_has_asid_i        (sfence_has_asid_i),
      .sfence_va_width_i        (sfence_va_width_i),
      .hfence_vvma_valid_i      (hfence_vvma_valid_i),
      .hfence_vvma_va_i         (hfence_vvma_va_i),
      .hfence_vvma_has_va_i     (hfence_vvma_has_va_i),
      .hfence_vvma_asid_i       (hfence_vvma_asid_i),
      .hfence_vvma_has_asid_i   (hfence_vvma_has_asid_i),
      .hfence_vvma_vmid_i       (hfence_vvma_vmid_i),
      .hfence_vvma_va_width_i   (hfence_vvma_va_width_i),
      .hfence_gvma_valid_i      (hfence_gvma_valid_i),
      .hfence_gvma_gpa_i        (hfence_gvma_gpa_i),
      .hfence_gvma_has_gpa_i    (hfence_gvma_has_gpa_i),
      .hfence_gvma_vmid_i       (hfence_gvma_vmid_i),
      .hfence_gvma_has_vmid_i   (hfence_gvma_has_vmid_i),
      .hfence_gvma_va_width_i   (hfence_gvma_va_width_i),
      .satp_write_i             (satp_write_i),
      .pmp_csr_flush_i          (pmp_csr_flush_i),
      .tid_flush_valid_i        (tid_flush_valid_i),
      .tid_flush_id_i           (tid_flush_id_i),
      .flush_all_i              (flush_all_i),
      .non_rv_guest_i           (non_rv_guest_i),
      .x86_wp_bypass_i          (x86_wp_bypass_i),
      .la_mode_i                (la_mode_i),
      .o_valid_vec              (l1d_valid_vec),
      .o_hit_ctr                (o_l1d_hit_ctr),
      .o_miss_ctr               (),
      .o_fill_ctr               (),
      .o_evict_ctr              ()
  );

  // ------------------------------------------------ Shared L2-STLB (512 + 16)
  logic        l2_c0_req_valid, l2_c0_req_ready;
  logic        l2_c1_req_valid, l2_c1_req_ready;
  logic        l2_rsp_valid, l2_rsp_client;
  logic [1:0]  l2_rsp_id;
  logic        l2_rsp_hit, l2_rsp_miss, l2_rsp_perm_fault, l2_rsp_from_sup;
  logic [63:0] l2_rsp_pa;
  logic [4:0]  l2_rsp_cause;
  logic [1:0]  l2_rsp_pbmt;
  logic [3:0]  l2_rsp_perms;
  logic        l2_rsp_pte_ss, l2_rsp_pmp_known, l2_rsp_pmp_allow;
  logic [46:0] l2_rsp_ent_vpn, l2_rsp_ent_gpa;
  logic [43:0] l2_rsp_ent_ppn;
  logic [2:0]  l2_rsp_ent_pg_sz, l2_rsp_ent_g_pg_sz;
  logic        l2_rsp_ent_v, l2_rsp_ent_vs_paged, l2_rsp_ent_g_paged;
  logic [1:0]  l2_rsp_ent_va_width, l2_rsp_ent_g_va_width;
  logic [15:0] l2_rsp_ent_asid;
  logic [13:0] l2_rsp_ent_vmid;
  logic        l2_rsp_ent_g, l2_rsp_ent_tid, l2_rsp_ent_vs_pg16k, l2_rsp_ent_g_pg16k;
  logic [3:0]  l2_rsp_ent_perms, l2_rsp_ent_g_perms;
  logic        l2_rsp_ent_a, l2_rsp_ent_d, l2_rsp_ent_g_a, l2_rsp_ent_g_d;
  logic [1:0]  l2_rsp_ent_pbmt, l2_rsp_ent_g_pbmt;
  logic        l2_rsp_ent_pmp_valid, l2_rsp_ent_pmp_l, l2_rsp_ent_pmp_m;
  logic [2:0]  l2_rsp_ent_pmp_rwx;

  logic        l2_fill_valid_c, l2_fill_ready;
  logic [46:0] l2_fill_vpn_c, l2_fill_gpa_c;
  logic [43:0] l2_fill_ppn_c;
  logic [2:0]  l2_fill_pg_sz_c, l2_fill_g_pg_sz_c;
  logic        l2_fill_v_c, l2_fill_vs_paged_c, l2_fill_g_paged_c;
  logic [1:0]  l2_fill_va_width_c, l2_fill_g_va_width_c;
  logic [15:0] l2_fill_asid_c;
  logic [13:0] l2_fill_vmid_c;
  logic        l2_fill_g_c, l2_fill_tid_c, l2_fill_vs_pg16k_c, l2_fill_g_pg16k_c;
  logic [3:0]  l2_fill_perms_c, l2_fill_g_perms_c;
  logic        l2_fill_a_c, l2_fill_d_c, l2_fill_g_a_c, l2_fill_g_d_c;
  logic [1:0]  l2_fill_pbmt_c, l2_fill_g_pbmt_c;
  logic        l2_fill_pmp_valid_c, l2_fill_pmp_l_c, l2_fill_pmp_m_c;
  logic [2:0]  l2_fill_pmp_rwx_c;

  assign l2_c0_req_valid = (i_state_q  == CH_L2_REQ) && !i_cancel_i;
  assign l2_c1_req_valid = (d0_state_q == CH_L2_REQ) && !d0_cancel_i;

  mosaic_l2_stlb #(
      .SETS          (L2_SETS),
      .WAYS          (L2_WAYS),
      .SUP_ENTRIES   (L2_SUP_ENTRIES),
      .USE_HARD_SRAM (USE_HARD_SRAM),
      .PMP_IN_TLB_EN (PMP_IN_TLB_EN),
      .HAS_PMP       (HAS_PMP),
      .ENABLE_PG16K  (ENABLE_PG16K)
  ) u_l2_stlb (
      .clk                     (clk),
      .rst                     (rst),
      .c0_req_valid_i          (l2_c0_req_valid),
      .c0_req_ready_o          (l2_c0_req_ready),
      .c0_req_id_i             (i_l2_seq_q),
      .c0_va_i                 (i_va_q),
      .c0_kind_i               (HTLB_KIND_FETCH),
      .c0_perm_kind_i          (HTLB_KIND_FETCH),
      .c0_priv_i               (i_priv_q),
      .c0_v_i                  (i_v_q),
      .c0_vs_paged_i           (i_vs_paged_q),
      .c0_g_paged_i            (i_g_paged_q),
      .c0_va_width_i           (i_va_width_q),
      .c0_g_va_width_i         (i_g_va_width_q),
      .c0_asid_i               (i_asid_q),
      .c0_vmid_i               (i_vmid_q),
      .c0_tid_i                (i_tid_q),
      .c0_pg16k_i              (i_pg16k_q),
      .c0_g_pg16k_i            (i_g_pg16k_q),
      .c0_sum_i                (i_sum_q),
      .c0_mxr_i                (i_mxr_q),
      .c0_vs_sum_i             (i_vs_sum_q),
      .c0_vs_mxr_i             (i_vs_mxr_q),
      .c0_pbmte_i              (i_pbmte_q),
      .c0_vs_pbmte_i           (i_vs_pbmte_q),
      .c0_sse_en_i             (i_sse_en_q),
      .c0_vs_sse_en_i          (i_vs_sse_en_q),
      .c0_bypass_pbmt_chk_i    (i_bypass_pbmt_q),
      .c1_req_valid_i          (l2_c1_req_valid),
      .c1_req_ready_o          (l2_c1_req_ready),
      .c1_req_id_i             (d0_l2_seq_q),
      .c1_va_i                 (d0_va_q),
      .c1_kind_i               (d0_kind_q),
      .c1_perm_kind_i          (d0_perm_kind_q),
      .c1_priv_i               (d0_priv_q),
      .c1_v_i                  (d0_v_q),
      .c1_vs_paged_i           (d0_vs_paged_q),
      .c1_g_paged_i            (d0_g_paged_q),
      .c1_va_width_i           (d0_va_width_q),
      .c1_g_va_width_i         (d0_g_va_width_q),
      .c1_asid_i               (d0_asid_q),
      .c1_vmid_i               (d0_vmid_q),
      .c1_tid_i                (d0_tid_q),
      .c1_pg16k_i              (d0_pg16k_q),
      .c1_g_pg16k_i            (d0_g_pg16k_q),
      .c1_sum_i                (d0_sum_q),
      .c1_mxr_i                (d0_mxr_q),
      .c1_vs_sum_i             (d0_vs_sum_q),
      .c1_vs_mxr_i             (d0_vs_mxr_q),
      .c1_pbmte_i              (d0_pbmte_q),
      .c1_vs_pbmte_i           (d0_vs_pbmte_q),
      .c1_sse_en_i             (d0_sse_en_q),
      .c1_vs_sse_en_i          (d0_vs_sse_en_q),
      .c1_bypass_pbmt_chk_i    (d0_bypass_pbmt_q),
      .rsp_valid_o             (l2_rsp_valid),
      .rsp_ready_i             (1'b1),
      .rsp_client_o            (l2_rsp_client),
      .rsp_id_o                (l2_rsp_id),
      .rsp_hit_o               (l2_rsp_hit),
      .rsp_miss_o              (l2_rsp_miss),
      .rsp_perm_fault_o        (l2_rsp_perm_fault),
      .rsp_from_sup_o          (l2_rsp_from_sup),
      .rsp_pa_o                (l2_rsp_pa),
      .rsp_cause_o             (l2_rsp_cause),
      .rsp_pbmt_o              (l2_rsp_pbmt),
      .rsp_perms_o             (l2_rsp_perms),
      .rsp_pte_ss_o            (l2_rsp_pte_ss),
      .rsp_pmp_known_o         (l2_rsp_pmp_known),
      .rsp_pmp_allow_o         (l2_rsp_pmp_allow),
      .rsp_ent_vpn_o           (l2_rsp_ent_vpn),
      .rsp_ent_gpa_o           (l2_rsp_ent_gpa),
      .rsp_ent_ppn_o           (l2_rsp_ent_ppn),
      .rsp_ent_pg_sz_o         (l2_rsp_ent_pg_sz),
      .rsp_ent_g_pg_sz_o       (l2_rsp_ent_g_pg_sz),
      .rsp_ent_v_o             (l2_rsp_ent_v),
      .rsp_ent_vs_paged_o      (l2_rsp_ent_vs_paged),
      .rsp_ent_g_paged_o       (l2_rsp_ent_g_paged),
      .rsp_ent_va_width_o      (l2_rsp_ent_va_width),
      .rsp_ent_g_va_width_o    (l2_rsp_ent_g_va_width),
      .rsp_ent_asid_o          (l2_rsp_ent_asid),
      .rsp_ent_vmid_o          (l2_rsp_ent_vmid),
      .rsp_ent_g_o             (l2_rsp_ent_g),
      .rsp_ent_tid_o           (l2_rsp_ent_tid),
      .rsp_ent_vs_pg16k_o      (l2_rsp_ent_vs_pg16k),
      .rsp_ent_g_pg16k_o       (l2_rsp_ent_g_pg16k),
      .rsp_ent_perms_o         (l2_rsp_ent_perms),
      .rsp_ent_a_o             (l2_rsp_ent_a),
      .rsp_ent_d_o             (l2_rsp_ent_d),
      .rsp_ent_pbmt_o          (l2_rsp_ent_pbmt),
      .rsp_ent_g_perms_o       (l2_rsp_ent_g_perms),
      .rsp_ent_g_a_o           (l2_rsp_ent_g_a),
      .rsp_ent_g_d_o           (l2_rsp_ent_g_d),
      .rsp_ent_g_pbmt_o        (l2_rsp_ent_g_pbmt),
      .rsp_ent_pmp_valid_o     (l2_rsp_ent_pmp_valid),
      .rsp_ent_pmp_rwx_o       (l2_rsp_ent_pmp_rwx),
      .rsp_ent_pmp_l_o         (l2_rsp_ent_pmp_l),
      .rsp_ent_pmp_m_o         (l2_rsp_ent_pmp_m),
      .fill_valid_i            (l2_fill_valid_c),
      .fill_ready_o            (l2_fill_ready),
      .fill_vpn_i              (l2_fill_vpn_c),
      .fill_gpa_i              (l2_fill_gpa_c),
      .fill_ppn_i              (l2_fill_ppn_c),
      .fill_pg_sz_i            (l2_fill_pg_sz_c),
      .fill_g_pg_sz_i          (l2_fill_g_pg_sz_c),
      .fill_v_i                (l2_fill_v_c),
      .fill_vs_paged_i         (l2_fill_vs_paged_c),
      .fill_g_paged_i          (l2_fill_g_paged_c),
      .fill_va_width_i         (l2_fill_va_width_c),
      .fill_g_va_width_i       (l2_fill_g_va_width_c),
      .fill_asid_i             (l2_fill_asid_c),
      .fill_vmid_i             (l2_fill_vmid_c),
      .fill_g_i                (l2_fill_g_c),
      .fill_tid_i              (l2_fill_tid_c),
      .fill_vs_pg16k_i         (l2_fill_vs_pg16k_c),
      .fill_g_pg16k_i          (l2_fill_g_pg16k_c),
      .fill_perms_i            (l2_fill_perms_c),
      .fill_a_i                (l2_fill_a_c),
      .fill_d_i                (l2_fill_d_c),
      .fill_pbmt_i             (l2_fill_pbmt_c),
      .fill_g_perms_i          (l2_fill_g_perms_c),
      .fill_g_a_i              (l2_fill_g_a_c),
      .fill_g_d_i              (l2_fill_g_d_c),
      .fill_g_pbmt_i           (l2_fill_g_pbmt_c),
      .fill_pmp_valid_i        (l2_fill_pmp_valid_c),
      .fill_pmp_rwx_i          (l2_fill_pmp_rwx_c),
      .fill_pmp_l_i            (l2_fill_pmp_l_c),
      .fill_pmp_m_i            (l2_fill_pmp_m_c),
      .tid_tag_en_i            (tid_tag_en_i),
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
      .tid_flush_valid_i       (tid_flush_valid_i),
      .tid_flush_id_i          (tid_flush_id_i),
      .flush_all_i             (flush_all_i),
      .non_rv_guest_i          (non_rv_guest_i),
      .x86_wp_bypass_i         (x86_wp_bypass_i),
      .la_mode_i               (la_mode_i),
      .o_inv_busy              (o_inv_busy),
      .o_hit_ctr               (o_l2_hit_ctr),
      .o_sup_hit_ctr           (o_l2_sup_hit_ctr),
      .o_miss_ctr              (o_l2_miss_ctr),
      .o_fill_ctr              (),
      .o_sup_fill_ctr          (),
      .o_sweep_ctr             ()
  );
  /* verilator lint_on PINCONNECTEMPTY */

  // --------------------------------------------- PTW Arbitration & Refill Mux
  logic i_wants_ptw_c, d0_wants_ptw_c;
  logic ptw_grant_valid_c, ptw_grant_is_data_c;
  logic ptw_owner_cancel_c;
  logic ptw_rsp_for_i_c, ptw_rsp_for_d0_c;
  logic ptw_owner_gen_ok_c;
  logic ptw_install_want_c, ptw_install_ok_c, ptw_rsp_take_c;
  logic l2_rsp_for_i_c, l2_rsp_for_d0_c;
  logic i_l2_refill_ok_c, d0_l2_refill_ok_c;

  assign i_wants_ptw_c  = (i_state_q  == CH_PTW_REQ) && !i_cancel_i;
  assign d0_wants_ptw_c = (d0_state_q == CH_PTW_REQ) && !d0_cancel_i;

  always_comb begin : comb_ptw_arb
    ptw_grant_valid_c   = 1'b0;
    ptw_grant_is_data_c = 1'b0;
    if (!ptw_busy_q) begin
      if (i_wants_ptw_c && d0_wants_ptw_c) begin
        ptw_grant_valid_c   = 1'b1;
        ptw_grant_is_data_c = ~ptw_arb_last_q;
      end else if (i_wants_ptw_c) begin
        ptw_grant_valid_c   = 1'b1;
        ptw_grant_is_data_c = 1'b0;
      end else if (d0_wants_ptw_c) begin
        ptw_grant_valid_c   = 1'b1;
        ptw_grant_is_data_c = 1'b1;
      end
    end
  end

  // Hold PTW request payload stable on active owner throughout the walk
  logic ptw_sel_is_data_c;
  assign ptw_sel_is_data_c    = ptw_busy_q ? ptw_owner_q : ptw_grant_is_data_c;

  assign ptw_req_valid_o      = ptw_grant_valid_c;
  assign ptw_req_is_data_o    = ptw_sel_is_data_c;
  assign ptw_req_gen_o        = ptw_sel_is_data_c ? d0_req_gen_q     : i_req_gen_q;
  assign ptw_req_va_o         = ptw_sel_is_data_c ? d0_va_q          : i_va_q;
  assign ptw_req_kind_o       = ptw_sel_is_data_c ? d0_kind_q        : HTLB_KIND_FETCH;
  assign ptw_req_perm_kind_o  = ptw_sel_is_data_c ? d0_perm_kind_q   : HTLB_KIND_FETCH;
  assign ptw_req_priv_o       = ptw_sel_is_data_c ? d0_priv_q        : i_priv_q;
  assign ptw_req_v_o          = ptw_sel_is_data_c ? d0_v_q           : i_v_q;
  assign ptw_req_vs_paged_o   = ptw_sel_is_data_c ? d0_vs_paged_q    : i_vs_paged_q;
  assign ptw_req_g_paged_o    = ptw_sel_is_data_c ? d0_g_paged_q     : i_g_paged_q;
  assign ptw_req_va_width_o   = ptw_sel_is_data_c ? d0_va_width_q    : i_va_width_q;
  assign ptw_req_g_va_width_o = ptw_sel_is_data_c ? d0_g_va_width_q  : i_g_va_width_q;
  assign ptw_req_asid_o       = ptw_sel_is_data_c ? d0_asid_q        : i_asid_q;
  assign ptw_req_vmid_o       = ptw_sel_is_data_c ? d0_vmid_q        : i_vmid_q;
  assign ptw_req_tid_o        = ptw_sel_is_data_c ? d0_tid_q         : i_tid_q;
  assign ptw_req_pg16k_o      = ptw_sel_is_data_c ? d0_pg16k_q       : i_pg16k_q;
  assign ptw_req_g_pg16k_o    = ptw_sel_is_data_c ? d0_g_pg16k_q     : i_g_pg16k_q;
  assign ptw_req_sum_o        = ptw_sel_is_data_c ? d0_sum_q         : i_sum_q;
  assign ptw_req_mxr_o        = ptw_sel_is_data_c ? d0_mxr_q         : i_mxr_q;
  assign ptw_req_vs_sum_o     = ptw_sel_is_data_c ? d0_vs_sum_q      : i_vs_sum_q;
  assign ptw_req_vs_mxr_o     = ptw_sel_is_data_c ? d0_vs_mxr_q      : i_vs_mxr_q;
  assign ptw_req_pbmte_o      = ptw_sel_is_data_c ? d0_pbmte_q       : i_pbmte_q;
  assign ptw_req_vs_pbmte_o   = ptw_sel_is_data_c ? d0_vs_pbmte_q    : i_vs_pbmte_q;
  assign ptw_req_sse_en_o     = ptw_sel_is_data_c ? d0_sse_en_q      : i_sse_en_q;
  assign ptw_req_vs_sse_en_o  = ptw_sel_is_data_c ? d0_vs_sse_en_q   : i_vs_sse_en_q;

  assign ptw_owner_cancel_c   = ptw_busy_q &&
                                (ptw_owner_q ? ((d0_state_q == CH_PTW_WAIT) && d0_cancel_i)
                                             : ((i_state_q  == CH_PTW_WAIT) && i_cancel_i));
  assign ptw_cancel_o         = ptw_owner_cancel_c;

  assign ptw_rsp_for_i_c      = ptw_busy_q && !ptw_owner_q && (i_state_q == CH_PTW_WAIT) &&
                                !i_cancel_i && ptw_rsp_valid_i;
  assign ptw_rsp_for_d0_c     = ptw_busy_q &&  ptw_owner_q && (d0_state_q == CH_PTW_WAIT) &&
                                !d0_cancel_i && ptw_rsp_valid_i;

  assign ptw_owner_gen_ok_c   = !CHECK_STALE_GEN ||
                                (!invalidate_any_c &&
                                 ((ptw_owner_q ? d0_req_gen_q : i_req_gen_q) == gen_q));
  assign ptw_install_want_c   = (ptw_rsp_for_i_c || ptw_rsp_for_d0_c) &&
                                !ptw_rsp_fault_i && !ptw_rsp_bare_i &&
                                !ptw_rsp_no_install_i && ptw_owner_gen_ok_c;
  assign ptw_rsp_ready_o      = !ptw_install_want_c || l2_fill_ready;
  assign ptw_rsp_take_c       = (ptw_rsp_for_i_c || ptw_rsp_for_d0_c) && ptw_rsp_ready_o;
  assign ptw_install_ok_c     = ptw_install_want_c && ptw_rsp_ready_o;

  // L2 response matching per channel (seq-ID protected against cancel races)
  assign l2_rsp_for_i_c   = l2_rsp_valid && (l2_rsp_client == 1'b0) &&
                            (i_state_q == CH_L2_WAIT) && !i_cancel_i &&
                            (l2_rsp_id == i_l2_seq_q);
  assign l2_rsp_for_d0_c  = l2_rsp_valid && (l2_rsp_client == 1'b1) &&
                            (d0_state_q == CH_L2_WAIT) && !d0_cancel_i &&
                            (l2_rsp_id == d0_l2_seq_q);

  assign i_l2_refill_ok_c  = l2_rsp_for_i_c && l2_rsp_hit &&
                             (!CHECK_STALE_GEN || (!invalidate_any_c && (i_req_gen_q == gen_q)));
  assign d0_l2_refill_ok_c = l2_rsp_for_d0_c && l2_rsp_hit &&
                             (!CHECK_STALE_GEN || (!invalidate_any_c && (d0_req_gen_q == gen_q)));

  // L2-STLB fill bus (from PTW walk completion)
  assign l2_fill_valid_c      = ptw_install_want_c;
  assign l2_fill_vpn_c        = ptw_owner_q ? d0_va_q[58:12]      : i_va_q[58:12];
  assign l2_fill_gpa_c        = ptw_rsp_gpa_i[58:12];
  assign l2_fill_ppn_c        = ptw_rsp_pa_i[55:12];
  assign l2_fill_pg_sz_c      = ptw_rsp_pg_sz_i;
  assign l2_fill_g_pg_sz_c    = ptw_rsp_g_pg_sz_i;
  assign l2_fill_v_c          = ptw_owner_q ? d0_v_q              : i_v_q;
  assign l2_fill_vs_paged_c   = ptw_owner_q ? d0_vs_paged_q       : i_vs_paged_q;
  assign l2_fill_g_paged_c    = ptw_owner_q ? d0_g_paged_q        : i_g_paged_q;
  assign l2_fill_va_width_c   = (ptw_rsp_va_width_valid_i && (!l2_fill_v_c || l2_fill_vs_paged_c))
                                ? ptw_rsp_va_width_i
                                : (ptw_owner_q ? d0_va_width_q : i_va_width_q);
  assign l2_fill_g_va_width_c = (ptw_rsp_va_width_valid_i && l2_fill_v_c && !l2_fill_vs_paged_c && l2_fill_g_paged_c)
                                ? ptw_rsp_va_width_i
                                : (ptw_owner_q ? d0_g_va_width_q : i_g_va_width_q);
  assign l2_fill_asid_c       = ptw_owner_q ? d0_asid_q           : i_asid_q;
  assign l2_fill_vmid_c       = ptw_owner_q ? d0_vmid_q           : i_vmid_q;
  assign l2_fill_g_c          = (l2_fill_v_c ? l2_fill_vs_paged_c : 1'b1) && ptw_rsp_attr_i[2];
  assign l2_fill_tid_c        = ptw_owner_q ? d0_tid_q            : i_tid_q;
  assign l2_fill_vs_pg16k_c   = ptw_owner_q ? d0_pg16k_q          : i_pg16k_q;
  assign l2_fill_g_pg16k_c    = ptw_owner_q ? d0_g_pg16k_q        : i_g_pg16k_q;
  assign l2_fill_perms_c      = ptw_rsp_perms_i;
  assign l2_fill_a_c          = ptw_rsp_attr_i[1];
  assign l2_fill_d_c          = ptw_rsp_attr_i[0];
  assign l2_fill_pbmt_c       = ptw_rsp_pbmt_i;
  assign l2_fill_g_perms_c    = ptw_rsp_g_perms_i;
  assign l2_fill_g_a_c        = ptw_rsp_g_attr_i[1];
  assign l2_fill_g_d_c        = ptw_rsp_g_attr_i[0];
  assign l2_fill_g_pbmt_c     = ptw_rsp_g_pbmt_i;
  assign l2_fill_pmp_valid_c  = ptw_rsp_pmp_valid_i;
  assign l2_fill_pmp_rwx_c    = ptw_rsp_pmp_rwx_i;
  assign l2_fill_pmp_l_c      = ptw_rsp_pmp_l_i;
  assign l2_fill_pmp_m_c      = ptw_rsp_pmp_m_i;

  // L1-ITLB fill mux (L2 hit refill OR PTW install for Channel I)
  always_comb begin : comb_l1i_fill
    if (ptw_install_ok_c && !ptw_owner_q) begin
      l1i_fill_valid_c      = 1'b1;
      l1i_fill_vpn_c        = l2_fill_vpn_c;
      l1i_fill_gpa_c        = l2_fill_gpa_c;
      l1i_fill_ppn_c        = l2_fill_ppn_c;
      l1i_fill_pg_sz_c      = l2_fill_pg_sz_c;
      l1i_fill_g_pg_sz_c    = l2_fill_g_pg_sz_c;
      l1i_fill_v_c          = l2_fill_v_c;
      l1i_fill_vs_paged_c   = l2_fill_vs_paged_c;
      l1i_fill_g_paged_c    = l2_fill_g_paged_c;
      l1i_fill_va_width_c   = l2_fill_va_width_c;
      l1i_fill_g_va_width_c = l2_fill_g_va_width_c;
      l1i_fill_asid_c       = l2_fill_asid_c;
      l1i_fill_vmid_c       = l2_fill_vmid_c;
      l1i_fill_g_c          = l2_fill_g_c;
      l1i_fill_tid_c        = l2_fill_tid_c;
      l1i_fill_vs_pg16k_c   = l2_fill_vs_pg16k_c;
      l1i_fill_g_pg16k_c    = l2_fill_g_pg16k_c;
      l1i_fill_perms_c      = l2_fill_perms_c;
      l1i_fill_a_c          = l2_fill_a_c;
      l1i_fill_d_c          = l2_fill_d_c;
      l1i_fill_pbmt_c       = l2_fill_pbmt_c;
      l1i_fill_g_perms_c    = l2_fill_g_perms_c;
      l1i_fill_g_a_c        = l2_fill_g_a_c;
      l1i_fill_g_d_c        = l2_fill_g_d_c;
      l1i_fill_g_pbmt_c     = l2_fill_g_pbmt_c;
      l1i_fill_pmp_valid_c  = l2_fill_pmp_valid_c;
      l1i_fill_pmp_rwx_c    = l2_fill_pmp_rwx_c;
      l1i_fill_pmp_l_c      = l2_fill_pmp_l_c;
      l1i_fill_pmp_m_c      = l2_fill_pmp_m_c;
    end else begin
      l1i_fill_valid_c      = i_l2_refill_ok_c;
      l1i_fill_vpn_c        = l2_rsp_ent_vpn;
      l1i_fill_gpa_c        = l2_rsp_ent_gpa;
      l1i_fill_ppn_c        = l2_rsp_ent_ppn;
      l1i_fill_pg_sz_c      = l2_rsp_ent_pg_sz;
      l1i_fill_g_pg_sz_c    = l2_rsp_ent_g_pg_sz;
      l1i_fill_v_c          = l2_rsp_ent_v;
      l1i_fill_vs_paged_c   = l2_rsp_ent_vs_paged;
      l1i_fill_g_paged_c    = l2_rsp_ent_g_paged;
      l1i_fill_va_width_c   = l2_rsp_ent_va_width;
      l1i_fill_g_va_width_c = l2_rsp_ent_g_va_width;
      l1i_fill_asid_c       = l2_rsp_ent_asid;
      l1i_fill_vmid_c       = l2_rsp_ent_vmid;
      l1i_fill_g_c          = l2_rsp_ent_g;
      l1i_fill_tid_c        = l2_rsp_ent_tid;
      l1i_fill_vs_pg16k_c   = l2_rsp_ent_vs_pg16k;
      l1i_fill_g_pg16k_c    = l2_rsp_ent_g_pg16k;
      l1i_fill_perms_c      = l2_rsp_ent_perms;
      l1i_fill_a_c          = l2_rsp_ent_a;
      l1i_fill_d_c          = l2_rsp_ent_d;
      l1i_fill_pbmt_c       = l2_rsp_ent_pbmt;
      l1i_fill_g_perms_c    = l2_rsp_ent_g_perms;
      l1i_fill_g_a_c        = l2_rsp_ent_g_a;
      l1i_fill_g_d_c        = l2_rsp_ent_g_d;
      l1i_fill_g_pbmt_c     = l2_rsp_ent_g_pbmt;
      l1i_fill_pmp_valid_c  = l2_rsp_ent_pmp_valid;
      l1i_fill_pmp_rwx_c    = l2_rsp_ent_pmp_rwx;
      l1i_fill_pmp_l_c      = l2_rsp_ent_pmp_l;
      l1i_fill_pmp_m_c      = l2_rsp_ent_pmp_m;
    end
  end

  // L1-DTLB fill mux (L2 hit refill OR PTW install for Channel D0)
  always_comb begin : comb_l1d_fill
    if (ptw_install_ok_c && ptw_owner_q) begin
      l1d_fill_valid_c      = 1'b1;
      l1d_fill_vpn_c        = l2_fill_vpn_c;
      l1d_fill_gpa_c        = l2_fill_gpa_c;
      l1d_fill_ppn_c        = l2_fill_ppn_c;
      l1d_fill_pg_sz_c      = l2_fill_pg_sz_c;
      l1d_fill_g_pg_sz_c    = l2_fill_g_pg_sz_c;
      l1d_fill_v_c          = l2_fill_v_c;
      l1d_fill_vs_paged_c   = l2_fill_vs_paged_c;
      l1d_fill_g_paged_c    = l2_fill_g_paged_c;
      l1d_fill_va_width_c   = l2_fill_va_width_c;
      l1d_fill_g_va_width_c = l2_fill_g_va_width_c;
      l1d_fill_asid_c       = l2_fill_asid_c;
      l1d_fill_vmid_c       = l2_fill_vmid_c;
      l1d_fill_g_c          = l2_fill_g_c;
      l1d_fill_tid_c        = l2_fill_tid_c;
      l1d_fill_vs_pg16k_c   = l2_fill_vs_pg16k_c;
      l1d_fill_g_pg16k_c    = l2_fill_g_pg16k_c;
      l1d_fill_perms_c      = l2_fill_perms_c;
      l1d_fill_a_c          = l2_fill_a_c;
      l1d_fill_d_c          = l2_fill_d_c;
      l1d_fill_pbmt_c       = l2_fill_pbmt_c;
      l1d_fill_g_perms_c    = l2_fill_g_perms_c;
      l1d_fill_g_a_c        = l2_fill_g_a_c;
      l1d_fill_g_d_c        = l2_fill_g_d_c;
      l1d_fill_g_pbmt_c     = l2_fill_g_pbmt_c;
      l1d_fill_pmp_valid_c  = l2_fill_pmp_valid_c;
      l1d_fill_pmp_rwx_c    = l2_fill_pmp_rwx_c;
      l1d_fill_pmp_l_c      = l2_fill_pmp_l_c;
      l1d_fill_pmp_m_c      = l2_fill_pmp_m_c;
    end else begin
      l1d_fill_valid_c      = d0_l2_refill_ok_c;
      l1d_fill_vpn_c        = l2_rsp_ent_vpn;
      l1d_fill_gpa_c        = l2_rsp_ent_gpa;
      l1d_fill_ppn_c        = l2_rsp_ent_ppn;
      l1d_fill_pg_sz_c      = l2_rsp_ent_pg_sz;
      l1d_fill_g_pg_sz_c    = l2_rsp_ent_g_pg_sz;
      l1d_fill_v_c          = l2_rsp_ent_v;
      l1d_fill_vs_paged_c   = l2_rsp_ent_vs_paged;
      l1d_fill_g_paged_c    = l2_rsp_ent_g_paged;
      l1d_fill_va_width_c   = l2_rsp_ent_va_width;
      l1d_fill_g_va_width_c = l2_rsp_ent_g_va_width;
      l1d_fill_asid_c       = l2_rsp_ent_asid;
      l1d_fill_vmid_c       = l2_rsp_ent_vmid;
      l1d_fill_g_c          = l2_rsp_ent_g;
      l1d_fill_tid_c        = l2_rsp_ent_tid;
      l1d_fill_vs_pg16k_c   = l2_rsp_ent_vs_pg16k;
      l1d_fill_g_pg16k_c    = l2_rsp_ent_g_pg16k;
      l1d_fill_perms_c      = l2_rsp_ent_perms;
      l1d_fill_a_c          = l2_rsp_ent_a;
      l1d_fill_d_c          = l2_rsp_ent_d;
      l1d_fill_pbmt_c       = l2_rsp_ent_pbmt;
      l1d_fill_g_perms_c    = l2_rsp_ent_g_perms;
      l1d_fill_g_a_c        = l2_rsp_ent_g_a;
      l1d_fill_g_d_c        = l2_rsp_ent_g_d;
      l1d_fill_g_pbmt_c     = l2_rsp_ent_g_pbmt;
      l1d_fill_pmp_valid_c  = l2_rsp_ent_pmp_valid;
      l1d_fill_pmp_rwx_c    = l2_rsp_ent_pmp_rwx;
      l1d_fill_pmp_l_c      = l2_rsp_ent_pmp_l;
      l1d_fill_pmp_m_c      = l2_rsp_ent_pmp_m;
    end
  end

  // Combined two-stage PBMT and PMP-in-TLB check for PTW walk completion (matches L1/L2 hit rule)
  logic [1:0] i_ptw_pbmt_c, d0_ptw_pbmt_c;
  logic       i_ptw_pmp_allow_c, d0_ptw_pmp_allow_c;
  logic       i_ptw_pmp_deny_c,  d0_ptw_pmp_deny_c;
  assign i_ptw_pmp_allow_c  = (!PMP_IN_TLB_EN || !HAS_PMP) ? 1'b1
                              : htlb_pmp_allow(HAS_PMP, ptw_rsp_pmp_m_i, ptw_rsp_pmp_l_i,
                                               ptw_rsp_pmp_rwx_i, HTLB_KIND_FETCH,
                                               HTLB_KIND_FETCH, i_priv_q);
  assign i_ptw_pmp_deny_c   = PMP_IN_TLB_EN && HAS_PMP &&
                              !ptw_rsp_fault_i && !ptw_rsp_bare_i &&
                              ptw_rsp_pmp_valid_i && !i_ptw_pmp_allow_c;
  assign d0_ptw_pmp_allow_c = (!PMP_IN_TLB_EN || !HAS_PMP) ? 1'b1
                              : htlb_pmp_allow(HAS_PMP, ptw_rsp_pmp_m_i, ptw_rsp_pmp_l_i,
                                               ptw_rsp_pmp_rwx_i, d0_kind_q,
                                               (d0_perm_kind_q == 2'b11) ? d0_kind_q
                                                                         : d0_perm_kind_q,
                                               d0_priv_q);
  assign d0_ptw_pmp_deny_c  = PMP_IN_TLB_EN && HAS_PMP &&
                              !ptw_rsp_fault_i && !ptw_rsp_bare_i &&
                              ptw_rsp_pmp_valid_i && !d0_ptw_pmp_allow_c;
  always_comb begin : comb_ptw_pbmt
    if (!i_v_q) begin
      i_ptw_pbmt_c = ptw_rsp_pbmt_i;
    end else if (!i_vs_paged_q) begin
      i_ptw_pbmt_c = i_g_paged_q ? ptw_rsp_g_pbmt_i : 2'd0;
    end else if (!i_g_paged_q) begin
      i_ptw_pbmt_c = ptw_rsp_pbmt_i;
    end else if (non_rv_guest_i) begin
      i_ptw_pbmt_c = htlb_max_pbmt(ptw_rsp_pbmt_i, ptw_rsp_g_pbmt_i);
    end else begin
      i_ptw_pbmt_c = (ptw_rsp_pbmt_i != 2'd0) ? ptw_rsp_pbmt_i : ptw_rsp_g_pbmt_i;
    end

    if (!d0_v_q) begin
      d0_ptw_pbmt_c = ptw_rsp_pbmt_i;
    end else if (!d0_vs_paged_q) begin
      d0_ptw_pbmt_c = d0_g_paged_q ? ptw_rsp_g_pbmt_i : 2'd0;
    end else if (!d0_g_paged_q) begin
      d0_ptw_pbmt_c = ptw_rsp_pbmt_i;
    end else if (non_rv_guest_i) begin
      d0_ptw_pbmt_c = htlb_max_pbmt(ptw_rsp_pbmt_i, ptw_rsp_g_pbmt_i);
    end else begin
      d0_ptw_pbmt_c = (ptw_rsp_pbmt_i != 2'd0) ? ptw_rsp_pbmt_i : ptw_rsp_g_pbmt_i;
    end
  end

  // ------------------------------------------------ Sequential Controller
  always_ff @(posedge clk) begin : ff_hier_ctrl
    if (rst) begin
      gen_q            <= 16'd0;
      i_state_q        <= CH_IDLE;
      d0_state_q       <= CH_IDLE;
      i_req_gen_q      <= 16'd0;
      i_l2_seq_q       <= 2'd0;
      i_va_q           <= 64'd0;
      i_priv_q         <= HTLB_PRIV_U;
      i_va_width_q     <= VA_W_39B;
      i_g_va_width_q   <= VA_W_39B;
      i_v_q            <= 1'b0;
      i_vs_paged_q     <= 1'b0;
      i_g_paged_q      <= 1'b0;
      i_asid_q         <= 16'd0;
      i_vmid_q         <= 14'd0;
      i_tid_q          <= 1'b0;
      i_pg16k_q        <= 1'b0;
      i_g_pg16k_q      <= 1'b0;
      i_sum_q          <= 1'b0;
      i_mxr_q          <= 1'b0;
      i_vs_sum_q       <= 1'b0;
      i_vs_mxr_q       <= 1'b0;
      i_pbmte_q        <= 1'b0;
      i_vs_pbmte_q     <= 1'b0;
      i_sse_en_q       <= 1'b0;
      i_vs_sse_en_q    <= 1'b0;
      i_bypass_pbmt_q  <= 1'b0;

      d0_req_gen_q     <= 16'd0;
      d0_l2_seq_q      <= 2'd0;
      d0_va_q          <= 64'd0;
      d0_kind_q        <= HTLB_KIND_LOAD;
      d0_perm_kind_q   <= 2'b11;
      d0_priv_q        <= HTLB_PRIV_U;
      d0_va_width_q    <= VA_W_39B;
      d0_g_va_width_q  <= VA_W_39B;
      d0_v_q           <= 1'b0;
      d0_vs_paged_q    <= 1'b0;
      d0_g_paged_q     <= 1'b0;
      d0_asid_q        <= 16'd0;
      d0_vmid_q        <= 14'd0;
      d0_tid_q         <= 1'b0;
      d0_pg16k_q       <= 1'b0;
      d0_g_pg16k_q     <= 1'b0;
      d0_sum_q         <= 1'b0;
      d0_mxr_q         <= 1'b0;
      d0_vs_sum_q      <= 1'b0;
      d0_vs_mxr_q      <= 1'b0;
      d0_pbmte_q       <= 1'b0;
      d0_vs_pbmte_q    <= 1'b0;
      d0_sse_en_q      <= 1'b0;
      d0_vs_sse_en_q   <= 1'b0;
      d0_bypass_pbmt_q <= 1'b0;

      i_rsp_pa_q        <= 64'd0;
      i_rsp_fault_q     <= 1'b0;
      i_rsp_cause_q     <= 5'd0;
      i_rsp_tval_q      <= 64'd0;
      i_rsp_pbmt_q      <= 2'd0;
      i_rsp_perms_q     <= 4'd0;
      i_rsp_bare_q      <= 1'b0;
      i_rsp_pte_ss_q    <= 1'b0;
      i_rsp_guest_q     <= 1'b0;
      i_rsp_htval_q     <= 64'd0;
      i_rsp_htinst_q    <= 64'd0;
      i_rsp_pg_sz_q     <= PG_SZ_4K;
      i_rsp_va_width_q  <= VA_W_39B;
      i_rsp_pmp_known_q <= 1'b0;
      i_rsp_pmp_allow_q <= 1'b1;
      i_rsp_hit_level_q <= HIT_LVL_L1;

      d0_rsp_pa_q        <= 64'd0;
      d0_rsp_fault_q     <= 1'b0;
      d0_rsp_cause_q     <= 5'd0;
      d0_rsp_tval_q      <= 64'd0;
      d0_rsp_pbmt_q      <= 2'd0;
      d0_rsp_perms_q     <= 4'd0;
      d0_rsp_bare_q      <= 1'b0;
      d0_rsp_pte_ss_q    <= 1'b0;
      d0_rsp_guest_q     <= 1'b0;
      d0_rsp_htval_q     <= 64'd0;
      d0_rsp_htinst_q    <= 64'd0;
      d0_rsp_pg_sz_q     <= PG_SZ_4K;
      d0_rsp_va_width_q  <= VA_W_39B;
      d0_rsp_pmp_known_q <= 1'b0;
      d0_rsp_pmp_allow_q <= 1'b1;
      d0_rsp_hit_level_q <= HIT_LVL_L1;

      ptw_busy_q       <= 1'b0;
      ptw_owner_q      <= 1'b0;
      ptw_arb_last_q   <= 1'b1;
      ptw_walk_ctr_q   <= 32'd0;
      stale_drop_ctr_q <= 32'd0;
      cancel_ctr_q     <= 32'd0;
      sfence_ctr_q     <= 32'd0;
    end else begin
      // Generation counter bump on every effective invalidation
      if (invalidate_any_c) begin
        gen_q <= gen_q + 16'd1;
      end
      if (sfence_eff_c || hf_vvma_eff_c || hf_gvma_eff_c) begin
        sfence_ctr_q <= sfence_ctr_q + 32'd1;
      end

      // Shared PTW port tracking
      if (ptw_owner_cancel_c) begin
        ptw_busy_q <= 1'b0;
      end else if (ptw_rsp_take_c) begin
        ptw_busy_q <= 1'b0;
        if (!ptw_rsp_fault_i && !ptw_rsp_bare_i && !ptw_rsp_no_install_i && !ptw_owner_gen_ok_c) begin
          stale_drop_ctr_q <= stale_drop_ctr_q + 32'd1;
        end
      end else if (ptw_grant_valid_c && ptw_req_ready_i) begin
        ptw_busy_q     <= 1'b1;
        ptw_owner_q    <= ptw_grant_is_data_c;
        if (i_wants_ptw_c && d0_wants_ptw_c) begin
          ptw_arb_last_q <= ptw_grant_is_data_c;
        end
        ptw_walk_ctr_q <= ptw_walk_ctr_q + 32'd1;
      end

      // --------------------------------------------------- Channel I FSM
      case (i_state_q)
        CH_IDLE, CH_RSP: begin
          if ((i_state_q == CH_RSP) && i_cancel_i) begin
            i_state_q    <= CH_IDLE;
            cancel_ctr_q <= cancel_ctr_q + 32'd1;
          end else if (i_accept_c) begin
            i_req_gen_q     <= gen_q;
            i_va_q          <= i_va_i;
            i_priv_q        <= i_priv_i;
            i_v_q           <= i_v_i;
            i_vs_paged_q    <= i_vs_paged_i;
            i_g_paged_q     <= i_g_paged_i;
            i_va_width_q    <= i_va_width_i;
            i_g_va_width_q  <= i_g_va_width_i;
            i_asid_q        <= i_asid_i;
            i_vmid_q        <= i_vmid_i;
            i_tid_q         <= i_tid_i;
            i_pg16k_q       <= i_pg16k_i;
            i_g_pg16k_q     <= i_g_pg16k_i;
            i_sum_q         <= i_sum_i;
            i_mxr_q         <= i_mxr_i;
            i_vs_sum_q      <= i_vs_sum_i;
            i_vs_mxr_q      <= i_vs_mxr_i;
            i_pbmte_q       <= i_pbmte_i;
            i_vs_pbmte_q    <= i_vs_pbmte_i;
            i_sse_en_q      <= i_sse_en_i;
            i_vs_sse_en_q   <= i_vs_sse_en_i;
            i_bypass_pbmt_q <= i_bypass_pbmt_chk_i;

            if (l1i_comb_bypass) begin
              i_rsp_pa_q        <= i_va_i;
              i_rsp_fault_q     <= 1'b0;
              i_rsp_cause_q     <= 5'd0;
              i_rsp_tval_q      <= i_va_i;
              i_rsp_pbmt_q      <= 2'd0;
              i_rsp_perms_q     <= 4'hF;
              i_rsp_bare_q      <= 1'b1;
              i_rsp_pte_ss_q    <= 1'b0;
              i_rsp_guest_q     <= 1'b0;
              i_rsp_htval_q     <= 64'd0;
              i_rsp_htinst_q    <= 64'd0;
              i_rsp_pg_sz_q     <= PG_SZ_4K;
              i_rsp_va_width_q  <= i_va_width_i;
              i_rsp_pmp_known_q <= 1'b0;
              i_rsp_pmp_allow_q <= 1'b1;
              i_rsp_hit_level_q <= HIT_LVL_BYPASS;
              i_state_q         <= CH_RSP;
            end else if (l1i_comb_noncanon) begin
              i_rsp_pa_q        <= 64'd0;
              i_rsp_fault_q     <= 1'b1;
              i_rsp_cause_q     <= l1i_comb_cause;
              i_rsp_tval_q      <= i_va_i;
              i_rsp_pbmt_q      <= 2'd0;
              i_rsp_perms_q     <= 4'd0;
              i_rsp_bare_q      <= 1'b0;
              i_rsp_pte_ss_q    <= 1'b0;
              i_rsp_guest_q     <= (i_v_i && !i_vs_paged_i && i_g_paged_i);
              i_rsp_htval_q     <= 64'd0;
              i_rsp_htinst_q    <= 64'd0;
              i_rsp_pg_sz_q     <= PG_SZ_4K;
              i_rsp_va_width_q  <= i_va_width_i;
              i_rsp_pmp_known_q <= 1'b0;
              i_rsp_pmp_allow_q <= 1'b0;
              i_rsp_hit_level_q <= HIT_LVL_BYPASS;
              i_state_q         <= CH_RSP;
            end else if (l1i_comb_hit) begin
              i_rsp_pa_q        <= l1i_comb_pa;
              i_rsp_fault_q     <= (PMP_IN_TLB_EN && HAS_PMP &&
                                    l1i_comb_pmp_known && !l1i_comb_pmp_allow);
              i_rsp_cause_q     <= l1i_comb_cause;
              i_rsp_tval_q      <= i_va_i;
              i_rsp_pbmt_q      <= l1i_comb_pbmt;
              i_rsp_perms_q     <= l1i_comb_perms;
              i_rsp_bare_q      <= 1'b0;
              i_rsp_pte_ss_q    <= l1i_comb_pte_ss;
              i_rsp_guest_q     <= 1'b0;
              i_rsp_htval_q     <= 64'd0;
              i_rsp_htinst_q    <= 64'd0;
              i_rsp_pg_sz_q     <= l1i_comb_pg_sz;
              i_rsp_va_width_q  <= i_va_width_i;
              i_rsp_pmp_known_q <= l1i_comb_pmp_known;
              i_rsp_pmp_allow_q <= l1i_comb_pmp_allow;
              i_rsp_hit_level_q <= HIT_LVL_L1;
              i_state_q         <= CH_RSP;
            end else if (l1i_comb_perm_fault) begin
              i_rsp_pa_q        <= 64'd0;
              i_rsp_fault_q     <= 1'b1;
              i_rsp_cause_q     <= l1i_comb_cause;
              i_rsp_tval_q      <= i_va_i;
              i_rsp_pbmt_q      <= 2'd0;
              i_rsp_perms_q     <= 4'd0;
              i_rsp_bare_q      <= 1'b0;
              i_rsp_pte_ss_q    <= 1'b0;
              i_rsp_guest_q     <= 1'b0;
              i_rsp_htval_q     <= 64'd0;
              i_rsp_htinst_q    <= 64'd0;
              i_rsp_pg_sz_q     <= PG_SZ_4K;
              i_rsp_va_width_q  <= i_va_width_i;
              i_rsp_pmp_known_q <= 1'b0;
              i_rsp_pmp_allow_q <= 1'b0;
              i_rsp_hit_level_q <= HIT_LVL_L1;
              i_state_q         <= CH_RSP;
            end else begin
              // L1-ITLB miss -> query shared L2-STLB
              i_state_q <= CH_L2_REQ;
            end
          end else if ((i_state_q == CH_RSP) && i_rsp_ready_i) begin
            i_state_q <= CH_IDLE;
          end
        end

        CH_L2_REQ: begin
          if (i_cancel_i) begin
            i_state_q    <= CH_IDLE;
            cancel_ctr_q <= cancel_ctr_q + 32'd1;
          end else if (l2_c0_req_ready) begin
            i_state_q <= CH_L2_WAIT;
          end
        end

        CH_L2_WAIT: begin
          if (i_cancel_i) begin
            i_l2_seq_q   <= i_l2_seq_q + 2'd1;
            i_state_q    <= CH_IDLE;
            cancel_ctr_q <= cancel_ctr_q + 32'd1;
          end else if (l2_rsp_for_i_c) begin
            i_l2_seq_q <= i_l2_seq_q + 2'd1;
            if (l2_rsp_hit) begin
              i_rsp_pa_q        <= l2_rsp_pa;
              i_rsp_fault_q     <= (PMP_IN_TLB_EN && HAS_PMP &&
                                    l2_rsp_pmp_known && !l2_rsp_pmp_allow);
              i_rsp_cause_q     <= l2_rsp_cause;
              i_rsp_tval_q      <= i_va_q;
              i_rsp_pbmt_q      <= l2_rsp_pbmt;
              i_rsp_perms_q     <= l2_rsp_perms;
              i_rsp_bare_q      <= 1'b0;
              i_rsp_pte_ss_q    <= l2_rsp_pte_ss;
              i_rsp_guest_q     <= 1'b0;
              i_rsp_htval_q     <= 64'd0;
              i_rsp_htinst_q    <= 64'd0;
              i_rsp_pg_sz_q     <= l2_rsp_ent_pg_sz;
              i_rsp_va_width_q  <= l2_rsp_ent_va_width;
              i_rsp_pmp_known_q <= l2_rsp_pmp_known;
              i_rsp_pmp_allow_q <= l2_rsp_pmp_allow;
              i_rsp_hit_level_q <= HIT_LVL_L2;
              i_state_q         <= CH_RSP;
            end else if (l2_rsp_perm_fault) begin
              i_rsp_pa_q        <= 64'd0;
              i_rsp_fault_q     <= 1'b1;
              i_rsp_cause_q     <= l2_rsp_cause;
              i_rsp_tval_q      <= i_va_q;
              i_rsp_pbmt_q      <= 2'd0;
              i_rsp_perms_q     <= 4'd0;
              i_rsp_bare_q      <= 1'b0;
              i_rsp_pte_ss_q    <= 1'b0;
              i_rsp_guest_q     <= 1'b0;
              i_rsp_htval_q     <= 64'd0;
              i_rsp_htinst_q    <= 64'd0;
              i_rsp_pg_sz_q     <= PG_SZ_4K;
              i_rsp_pmp_known_q <= 1'b0;
              i_rsp_pmp_allow_q <= 1'b0;
              i_rsp_hit_level_q <= HIT_LVL_L2;
              i_state_q         <= CH_RSP;
            end else begin
              i_state_q <= CH_PTW_REQ;
            end
          end
        end

        CH_PTW_REQ: begin
          if (i_cancel_i) begin
            i_state_q    <= CH_IDLE;
            cancel_ctr_q <= cancel_ctr_q + 32'd1;
          end else if (ptw_grant_valid_c && !ptw_grant_is_data_c && ptw_req_ready_i) begin
            i_state_q <= CH_PTW_WAIT;
          end
        end

        CH_PTW_WAIT: begin
          if (i_cancel_i) begin
            i_state_q    <= CH_IDLE;
            cancel_ctr_q <= cancel_ctr_q + 32'd1;
          end else if (ptw_rsp_for_i_c && ptw_rsp_ready_o) begin
            i_rsp_pa_q        <= ptw_rsp_pa_i;
            i_rsp_fault_q     <= ptw_rsp_fault_i || i_ptw_pmp_deny_c;
            i_rsp_cause_q     <= ptw_rsp_fault_i  ? ptw_rsp_cause_i :
                                 i_ptw_pmp_deny_c ? htlb_access_cause(HTLB_KIND_FETCH) : 5'd0;
            i_rsp_tval_q      <= ptw_rsp_tval_i;
            i_rsp_pbmt_q      <= i_ptw_pbmt_c;
            i_rsp_perms_q     <= ptw_rsp_perms_i;
            i_rsp_bare_q      <= ptw_rsp_bare_i;
            i_rsp_pte_ss_q    <= !non_rv_guest_i && !ptw_rsp_fault_i && !ptw_rsp_bare_i &&
                                 (!i_v_q || i_vs_paged_q) && (ptw_rsp_perms_i[3:1] == 3'b010);
            i_rsp_guest_q     <= ptw_rsp_guest_i;
            i_rsp_htval_q     <= ptw_rsp_htval_i;
            i_rsp_htinst_q    <= ptw_rsp_htinst_i;
            i_rsp_pg_sz_q     <= ptw_rsp_pg_sz_i;
            i_rsp_va_width_q  <= ptw_rsp_va_width_valid_i ? ptw_rsp_va_width_i : i_va_width_q;
            i_rsp_pmp_known_q <= ptw_rsp_pmp_valid_i;
            i_rsp_pmp_allow_q <= i_ptw_pmp_allow_c;
            i_rsp_hit_level_q <= HIT_LVL_PTW;
            i_state_q         <= CH_RSP;
          end
        end

        default: i_state_q <= CH_IDLE;
      endcase

      // --------------------------------------------------- Channel D0 FSM
      case (d0_state_q)
        CH_IDLE, CH_RSP: begin
          if ((d0_state_q == CH_RSP) && d0_cancel_i) begin
            d0_state_q   <= CH_IDLE;
            cancel_ctr_q <= cancel_ctr_q + 32'd1;
          end else if (d0_accept_c) begin
            d0_req_gen_q     <= gen_q;
            d0_va_q          <= d0_va_i;
            d0_kind_q        <= d0_kind_i;
            d0_perm_kind_q   <= d0_perm_kind_i;
            d0_priv_q        <= d0_priv_i;
            d0_v_q           <= d0_v_i;
            d0_vs_paged_q    <= d0_vs_paged_i;
            d0_g_paged_q     <= d0_g_paged_i;
            d0_va_width_q    <= d0_va_width_i;
            d0_g_va_width_q  <= d0_g_va_width_i;
            d0_asid_q        <= d0_asid_i;
            d0_vmid_q        <= d0_vmid_i;
            d0_tid_q         <= d0_tid_i;
            d0_pg16k_q       <= d0_pg16k_i;
            d0_g_pg16k_q     <= d0_g_pg16k_i;
            d0_sum_q         <= d0_sum_i;
            d0_mxr_q         <= d0_mxr_i;
            d0_vs_sum_q      <= d0_vs_sum_i;
            d0_vs_mxr_q      <= d0_vs_mxr_i;
            d0_pbmte_q       <= d0_pbmte_i;
            d0_vs_pbmte_q    <= d0_vs_pbmte_i;
            d0_sse_en_q      <= d0_sse_en_i;
            d0_vs_sse_en_q   <= d0_vs_sse_en_i;
            d0_bypass_pbmt_q <= d0_bypass_pbmt_chk_i;

            if (l1d_comb_bypass) begin
              d0_rsp_pa_q        <= d0_va_i;
              d0_rsp_fault_q     <= 1'b0;
              d0_rsp_cause_q     <= 5'd0;
              d0_rsp_tval_q      <= d0_va_i;
              d0_rsp_pbmt_q      <= 2'd0;
              d0_rsp_perms_q     <= 4'hF;
              d0_rsp_bare_q      <= 1'b1;
              d0_rsp_pte_ss_q    <= 1'b0;
              d0_rsp_guest_q     <= 1'b0;
              d0_rsp_htval_q     <= 64'd0;
              d0_rsp_htinst_q    <= 64'd0;
              d0_rsp_pg_sz_q     <= PG_SZ_4K;
              d0_rsp_va_width_q  <= d0_va_width_i;
              d0_rsp_pmp_known_q <= 1'b0;
              d0_rsp_pmp_allow_q <= 1'b1;
              d0_rsp_hit_level_q <= HIT_LVL_BYPASS;
              d0_state_q         <= CH_RSP;
            end else if (l1d_comb_noncanon) begin
              d0_rsp_pa_q        <= 64'd0;
              d0_rsp_fault_q     <= 1'b1;
              d0_rsp_cause_q     <= l1d_comb_cause;
              d0_rsp_tval_q      <= d0_va_i;
              d0_rsp_pbmt_q      <= 2'd0;
              d0_rsp_perms_q     <= 4'd0;
              d0_rsp_bare_q      <= 1'b0;
              d0_rsp_pte_ss_q    <= 1'b0;
              d0_rsp_guest_q     <= (d0_v_i && !d0_vs_paged_i && d0_g_paged_i);
              d0_rsp_htval_q     <= 64'd0;
              d0_rsp_htinst_q    <= 64'd0;
              d0_rsp_pg_sz_q     <= PG_SZ_4K;
              d0_rsp_va_width_q  <= d0_va_width_i;
              d0_rsp_pmp_known_q <= 1'b0;
              d0_rsp_pmp_allow_q <= 1'b0;
              d0_rsp_hit_level_q <= HIT_LVL_BYPASS;
              d0_state_q         <= CH_RSP;
            end else if (l1d_comb_hit) begin
              d0_rsp_pa_q        <= l1d_comb_pa;
              d0_rsp_fault_q     <= (PMP_IN_TLB_EN && HAS_PMP &&
                                     l1d_comb_pmp_known && !l1d_comb_pmp_allow);
              d0_rsp_cause_q     <= l1d_comb_cause;
              d0_rsp_tval_q      <= d0_va_i;
              d0_rsp_pbmt_q      <= l1d_comb_pbmt;
              d0_rsp_perms_q     <= l1d_comb_perms;
              d0_rsp_bare_q      <= 1'b0;
              d0_rsp_pte_ss_q    <= l1d_comb_pte_ss;
              d0_rsp_guest_q     <= 1'b0;
              d0_rsp_htval_q     <= 64'd0;
              d0_rsp_htinst_q    <= 64'd0;
              d0_rsp_pg_sz_q     <= l1d_comb_pg_sz;
              d0_rsp_va_width_q  <= d0_va_width_i;
              d0_rsp_pmp_known_q <= l1d_comb_pmp_known;
              d0_rsp_pmp_allow_q <= l1d_comb_pmp_allow;
              d0_rsp_hit_level_q <= HIT_LVL_L1;
              d0_state_q         <= CH_RSP;
            end else if (l1d_comb_perm_fault) begin
              d0_rsp_pa_q        <= 64'd0;
              d0_rsp_fault_q     <= 1'b1;
              d0_rsp_cause_q     <= l1d_comb_cause;
              d0_rsp_tval_q      <= d0_va_i;
              d0_rsp_pbmt_q      <= 2'd0;
              d0_rsp_perms_q     <= 4'd0;
              d0_rsp_bare_q      <= 1'b0;
              d0_rsp_pte_ss_q    <= 1'b0;
              d0_rsp_guest_q     <= 1'b0;
              d0_rsp_htval_q     <= 64'd0;
              d0_rsp_htinst_q    <= 64'd0;
              d0_rsp_pg_sz_q     <= PG_SZ_4K;
              d0_rsp_va_width_q  <= d0_va_width_i;
              d0_rsp_pmp_known_q <= 1'b0;
              d0_rsp_pmp_allow_q <= 1'b0;
              d0_rsp_hit_level_q <= HIT_LVL_L1;
              d0_state_q         <= CH_RSP;
            end else begin
              // L1-DTLB miss -> query shared L2-STLB
              d0_state_q <= CH_L2_REQ;
            end
          end else if ((d0_state_q == CH_RSP) && d0_rsp_ready_i) begin
            d0_state_q <= CH_IDLE;
          end
        end

        CH_L2_REQ: begin
          if (d0_cancel_i) begin
            d0_state_q   <= CH_IDLE;
            cancel_ctr_q <= cancel_ctr_q + 32'd1;
          end else if (l2_c1_req_ready) begin
            d0_state_q <= CH_L2_WAIT;
          end
        end

        CH_L2_WAIT: begin
          if (d0_cancel_i) begin
            d0_l2_seq_q  <= d0_l2_seq_q + 2'd1;
            d0_state_q   <= CH_IDLE;
            cancel_ctr_q <= cancel_ctr_q + 32'd1;
          end else if (l2_rsp_for_d0_c) begin
            d0_l2_seq_q <= d0_l2_seq_q + 2'd1;
            if (l2_rsp_hit) begin
              d0_rsp_pa_q        <= l2_rsp_pa;
              d0_rsp_fault_q     <= (PMP_IN_TLB_EN && HAS_PMP &&
                                     l2_rsp_pmp_known && !l2_rsp_pmp_allow);
              d0_rsp_cause_q     <= l2_rsp_cause;
              d0_rsp_tval_q      <= d0_va_q;
              d0_rsp_pbmt_q      <= l2_rsp_pbmt;
              d0_rsp_perms_q     <= l2_rsp_perms;
              d0_rsp_bare_q      <= 1'b0;
              d0_rsp_pte_ss_q    <= l2_rsp_pte_ss;
              d0_rsp_guest_q     <= 1'b0;
              d0_rsp_htval_q     <= 64'd0;
              d0_rsp_htinst_q    <= 64'd0;
              d0_rsp_pg_sz_q     <= l2_rsp_ent_pg_sz;
              d0_rsp_va_width_q  <= l2_rsp_ent_va_width;
              d0_rsp_pmp_known_q <= l2_rsp_pmp_known;
              d0_rsp_pmp_allow_q <= l2_rsp_pmp_allow;
              d0_rsp_hit_level_q <= HIT_LVL_L2;
              d0_state_q         <= CH_RSP;
            end else if (l2_rsp_perm_fault) begin
              d0_rsp_pa_q        <= 64'd0;
              d0_rsp_fault_q     <= 1'b1;
              d0_rsp_cause_q     <= l2_rsp_cause;
              d0_rsp_tval_q      <= d0_va_q;
              d0_rsp_pbmt_q      <= 2'd0;
              d0_rsp_perms_q     <= 4'd0;
              d0_rsp_bare_q      <= 1'b0;
              d0_rsp_pte_ss_q    <= 1'b0;
              d0_rsp_guest_q     <= 1'b0;
              d0_rsp_htval_q     <= 64'd0;
              d0_rsp_htinst_q    <= 64'd0;
              d0_rsp_pg_sz_q     <= PG_SZ_4K;
              d0_rsp_pmp_known_q <= 1'b0;
              d0_rsp_pmp_allow_q <= 1'b0;
              d0_rsp_hit_level_q <= HIT_LVL_L2;
              d0_state_q         <= CH_RSP;
            end else begin
              d0_state_q <= CH_PTW_REQ;
            end
          end
        end

        CH_PTW_REQ: begin
          if (d0_cancel_i) begin
            d0_state_q   <= CH_IDLE;
            cancel_ctr_q <= cancel_ctr_q + 32'd1;
          end else if (ptw_grant_valid_c && ptw_grant_is_data_c && ptw_req_ready_i) begin
            d0_state_q <= CH_PTW_WAIT;
          end
        end

        CH_PTW_WAIT: begin
          if (d0_cancel_i) begin
            d0_state_q   <= CH_IDLE;
            cancel_ctr_q <= cancel_ctr_q + 32'd1;
          end else if (ptw_rsp_for_d0_c && ptw_rsp_ready_o) begin
            d0_rsp_pa_q        <= ptw_rsp_pa_i;
            d0_rsp_fault_q     <= ptw_rsp_fault_i || d0_ptw_pmp_deny_c;
            d0_rsp_cause_q     <= ptw_rsp_fault_i   ? ptw_rsp_cause_i :
                                  d0_ptw_pmp_deny_c ? htlb_access_cause(d0_kind_q) : 5'd0;
            d0_rsp_tval_q      <= ptw_rsp_tval_i;
            d0_rsp_pbmt_q      <= d0_ptw_pbmt_c;
            d0_rsp_perms_q     <= ptw_rsp_perms_i;
            d0_rsp_bare_q      <= ptw_rsp_bare_i;
            d0_rsp_pte_ss_q    <= !non_rv_guest_i && !ptw_rsp_fault_i && !ptw_rsp_bare_i &&
                                  (!d0_v_q || d0_vs_paged_q) && (ptw_rsp_perms_i[3:1] == 3'b010);
            d0_rsp_guest_q     <= ptw_rsp_guest_i;
            d0_rsp_htval_q     <= ptw_rsp_htval_i;
            d0_rsp_htinst_q    <= ptw_rsp_htinst_i;
            d0_rsp_pg_sz_q     <= ptw_rsp_pg_sz_i;
            d0_rsp_va_width_q  <= ptw_rsp_va_width_valid_i ? ptw_rsp_va_width_i : d0_va_width_q;
            d0_rsp_pmp_known_q <= ptw_rsp_pmp_valid_i;
            d0_rsp_pmp_allow_q <= d0_ptw_pmp_allow_c;
            d0_rsp_hit_level_q <= HIT_LVL_PTW;
            d0_state_q         <= CH_RSP;
          end
        end

        default: d0_state_q <= CH_IDLE;
      endcase
    end
  end

  // Unused local signals
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_hier_c;
  assign unused_hier_c = l1i_comb_miss ^ l1d_comb_miss ^ l2_rsp_miss ^
                         (^l1i_valid_vec) ^ (^l1d_valid_vec);
  /* verilator lint_on UNUSEDSIGNAL */

  // ------------------------------------------------ Response Output Wiring
  assign i_rsp_valid_o      = (i_state_q == CH_RSP);
  assign i_rsp_pa_o         = i_rsp_pa_q;
  assign i_rsp_fault_o      = i_rsp_fault_q;
  assign i_rsp_cause_o      = i_rsp_cause_q;
  assign i_rsp_tval_o       = i_rsp_tval_q;
  assign i_rsp_pbmt_o       = i_rsp_pbmt_q;
  assign i_rsp_perms_o      = i_rsp_perms_q;
  assign i_rsp_bare_o       = i_rsp_bare_q;
  assign i_rsp_pte_ss_o     = i_rsp_pte_ss_q;
  assign i_rsp_guest_o      = i_rsp_guest_q;
  assign i_rsp_htval_o      = i_rsp_htval_q;
  assign i_rsp_htinst_o     = i_rsp_htinst_q;
  assign i_rsp_pg_sz_o      = i_rsp_pg_sz_q;
  assign i_rsp_va_width_o   = i_rsp_va_width_q;
  assign i_rsp_pmp_known_o  = i_rsp_pmp_known_q;
  assign i_rsp_pmp_allow_o  = i_rsp_pmp_allow_q;
  assign i_rsp_hit_level_o  = i_rsp_hit_level_q;
  assign i_comb_hit_o       = (i_state_q == CH_IDLE) && !invalidate_any_c &&
                              l1i_comb_hit && !l1i_comb_bypass &&
                              !l1i_comb_noncanon && !l1i_comb_perm_fault &&
                              (!PMP_IN_TLB_EN || !HAS_PMP || !l1i_comb_pmp_known || l1i_comb_pmp_allow);
  assign i_comb_pa_o        = l1i_comb_pa;
  assign i_comb_pbmt_o      = l1i_comb_pbmt;
  assign i_comb_pmp_known_o = l1i_comb_pmp_known;
  assign i_comb_pmp_allow_o = l1i_comb_pmp_allow;

  assign d0_rsp_valid_o     = (d0_state_q == CH_RSP);
  assign d0_rsp_pa_o        = d0_rsp_pa_q;
  assign d0_rsp_fault_o     = d0_rsp_fault_q;
  assign d0_rsp_cause_o     = d0_rsp_cause_q;
  assign d0_rsp_tval_o      = d0_rsp_tval_q;
  assign d0_rsp_pbmt_o      = d0_rsp_pbmt_q;
  assign d0_rsp_perms_o     = d0_rsp_perms_q;
  assign d0_rsp_bare_o      = d0_rsp_bare_q;
  assign d0_rsp_pte_ss_o    = d0_rsp_pte_ss_q;
  assign d0_rsp_guest_o     = d0_rsp_guest_q;
  assign d0_rsp_htval_o     = d0_rsp_htval_q;
  assign d0_rsp_htinst_o    = d0_rsp_htinst_q;
  assign d0_rsp_pg_sz_o     = d0_rsp_pg_sz_q;
  assign d0_rsp_va_width_o  = d0_rsp_va_width_q;
  assign d0_rsp_pmp_known_o = d0_rsp_pmp_known_q;
  assign d0_rsp_pmp_allow_o = d0_rsp_pmp_allow_q;
  assign d0_rsp_hit_level_o = d0_rsp_hit_level_q;

  assign o_gen              = gen_q;
  assign o_l2_c0_accept     = l2_c0_req_valid && l2_c0_req_ready;
  assign o_l2_c1_accept     = l2_c1_req_valid && l2_c1_req_ready;
  assign o_l2_rsp_valid     = l2_rsp_valid;
  assign o_l2_rsp_client    = l2_rsp_client;
  assign o_l2_rsp_hit       = l2_rsp_hit;
  assign o_l2_rsp_from_sup  = l2_rsp_from_sup;
  assign o_ptw_walk_ctr     = ptw_walk_ctr_q;
  assign o_stale_drop_ctr   = stale_drop_ctr_q;
  assign o_cancel_ctr       = cancel_ctr_q;
  assign o_sfence_ctr       = sfence_ctr_q;

`ifdef MOSAIC_FORMAL_OBS
  assign f_l1i_valid_vec_o  = l1i_valid_vec;
  assign f_l1d_valid_vec_o  = l1d_valid_vec;
  assign f_ptw_install_ok_o = ptw_install_ok_c;
`endif

endmodule : mosaic_hier_mmu

`default_nettype wire
`endif // MOSAIC_HIER_MMU_SV_
