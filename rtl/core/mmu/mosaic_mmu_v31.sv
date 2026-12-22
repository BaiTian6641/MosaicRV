// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// rtl/core/mmu/mosaic_mmu_v31.sv -- W4 Chimera-Omni v3.1 Phase 1C Unified MMU
// Subsystem Top.
//
// Integrates:
//   - `u_pmask_i`, `u_pmask_d0`, `u_pmask_d1` (`mosaic_pmask`):
//       Per-channel RVA23 Supm/Ssnpm/Smnpm (PMLEN=0/7/16) and ARMv8-A TBI
//       (PMLEN=8) pointer masking with paged sign-extension vs Bare/GPA
//       zero-extension, preserving BOTH original raw VA and masked canonical
//       VA cleanly for `tval` (RVA23 Zjpm default or ARMv8 FAR_EL1 tag mode).
//   - `u_hier_mmu` (`mosaic_hier_mmu`):
//       32-entry 1-port L1-ITLB + 32-entry 2-port L1-DTLB + shared 512-entry
//       4-way 1RW ICS55 SRAM L2-STLB + 16-entry Superpage Bypass CAM.
//   - `u_ptw2` (`mosaic_ptw2`):
//       Shared descriptor-driven multi-radix two-stage page-table walker
//       supporting RISC-V (Sv39/Sv48/Sv57/PG16K/Svnapot/Svadu/Svpbmt/Zicfiss),
//       x86-64 (PML4/PML5), x86-32 (PAE32), ARMv8-A (4K/16K/64K + TTBR0/TTBR1
//       + AF/DBM), and LoongArch64 (PWCL/PWCH variable-radix), with native
//       8-size superpage clamping `min_pg_sz(VS, G)` and full Svadu CAS port.
//
// Zero hardcoded guest ISA opcodes (R01 == 0).
// ============================================================================

`ifndef MOSAIC_MMU_V31_SV_
`define MOSAIC_MMU_V31_SV_

`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*i_comb_*"
lint_off -rule PINMISSING -file "*" -match "*d1_comb_*"
lint_off -rule PINMISSING -file "*" -match "*o_ptw_pmp_valid*"
`verilog
`endif

`default_nettype none

`include "mosaic_pkg.sv"
`include "mosaic_htlb_pkg.sv"

module mosaic_mmu_v31 #(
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

    // ----------------------------------------- Architectural Translation CSRs
    input  logic [3:0]  satp_mode_i,
    input  logic [43:0] satp_ppn_i,
    input  logic [15:0] satp_asid_i,

    input  logic [3:0]  vsatp_mode_i,
    input  logic [43:0] vsatp_ppn_i,
    input  logic [15:0] vsatp_asid_i,

    input  logic [3:0]  hgatp_mode_i,
    input  logic [43:0] hgatp_ppn_i,
    input  logic [13:0] hgatp_vmid_i,

    input  logic        pg16k_en_i          = 1'b0,
    input  logic        pg16k_split_en_i    = 1'b0,
    input  logic        hs_pg16k_en_i       = 1'b0,
    input  logic        vs_pg16k_en_i       = 1'b0,
    input  logic        g_pg16k_en_i        = 1'b0,

    input  logic        adue_en_i           = 1'b0,
    input  logic        vs_adue_en_i        = 1'b0,
    input  logic        svvptc_en_i         = 1'b1,
    input  logic        sse_en_i            = 1'b0,
    input  logic        vs_sse_en_i         = 1'b0,

    // Multi-radix descriptor configuration (VS/HS stage; G-stage always RV)
    input  logic [1:0]  hptw_guest_fmt_i    = 2'b00,
    input  logic [2:0]  hptw_fmt_ext_i      = 3'd0,
    input  logic        x86_cr0_wp_i        = 1'b1,
    input  logic [1:0]  arm_granule_i       = 2'd0,
    input  logic        arm_ttbr1_en_i      = 1'b0,
    input  logic [43:0] arm_ttbr1_ppn_i     = 44'd0,
    input  logic [5:0]  arm_t0sz_i          = 6'd16,
    input  logic [5:0]  arm_t1sz_i          = 6'd16,
    input  logic [15:0] mem_attr_lut_i      = 16'd0,
    input  logic        mem_attr_lut_en_i   = 1'b0,
    input  logic [31:0] la_pwcl_i           = 32'd0,
    input  logic [31:0] la_pwch_i           = 32'd0,

    // 0 = RVA23 Zjpm masked VA in *_rsp_tval_o; 1 = ARMv8 TBI raw VA in tval
    input  logic        tval_preserve_tag_i = 1'b0,

    // --------------------------------------------------- Channel I (L1-ITLB)
    input  logic        i_req_valid_i,
    output logic        i_req_ready_o,
    input  logic [63:0] i_va_i,
    input  logic [1:0]  i_priv_i,
    input  logic        i_v_i,
    input  logic        i_tid_i,
    input  logic        i_sum_i,
    input  logic        i_mxr_i,
    input  logic        i_vs_sum_i,
    input  logic        i_vs_mxr_i,
    input  logic        i_pbmte_i,
    input  logic        i_vs_pbmte_i,
    input  logic        i_pmask_en_i,
    input  logic [4:0]  i_pmlen_i,
    input  logic        i_cancel_i,

    output logic        i_rsp_valid_o,
    input  logic        i_rsp_ready_i,
    output logic [63:0] i_rsp_pa_o,
    output logic        i_rsp_fault_o,
    output logic [4:0]  i_rsp_cause_o,
    output logic [63:0] i_rsp_tval_o,
    output logic [63:0] i_rsp_raw_va_o,
    output logic [63:0] i_rsp_masked_va_o,
    output logic        i_rsp_va_masked_o,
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
    // 0-cycle combinational L1-ITLB fast-hit outputs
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
    input  logic        d0_tid_i,
    input  logic        d0_sum_i,
    input  logic        d0_mxr_i,
    input  logic        d0_vs_sum_i,
    input  logic        d0_vs_mxr_i,
    input  logic        d0_pbmte_i,
    input  logic        d0_vs_pbmte_i,
    input  logic        d0_ss_op_i,
    input  logic        d0_pmask_en_i,
    input  logic [4:0]  d0_pmlen_i,
    input  logic        d0_cancel_i,

    output logic        d0_rsp_valid_o,
    input  logic        d0_rsp_ready_i,
    output logic [63:0] d0_rsp_pa_o,
    output logic        d0_rsp_fault_o,
    output logic [4:0]  d0_rsp_cause_o,
    output logic [63:0] d0_rsp_tval_o,
    output logic [63:0] d0_rsp_raw_va_o,
    output logic [63:0] d0_rsp_masked_va_o,
    output logic        d0_rsp_va_masked_o,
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
    input  logic        d1_tid_i,
    input  logic        d1_sum_i,
    input  logic        d1_mxr_i,
    input  logic        d1_vs_sum_i,
    input  logic        d1_vs_mxr_i,
    input  logic        d1_pbmte_i,
    input  logic        d1_vs_pbmte_i,
    input  logic        d1_pmask_en_i,
    input  logic [4:0]  d1_pmlen_i,

    output logic        d1_rsp_valid_o,
    output logic        d1_rsp_hit_o,
    output logic        d1_rsp_miss_o,
    output logic        d1_rsp_perm_fault_o,
    output logic        d1_rsp_noncanon_o,
    output logic        d1_rsp_bypass_o,
    output logic [63:0] d1_rsp_pa_o,
    output logic [4:0]  d1_rsp_cause_o,
    output logic [63:0] d1_rsp_tval_o,
    output logic [63:0] d1_rsp_raw_va_o,
    output logic [63:0] d1_rsp_masked_va_o,
    output logic        d1_rsp_va_masked_o,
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

    // ----------------------------------- External PMP-in-TLB Fill Sideband
    output logic        o_ptw_pmp_valid,
    output logic [63:0] o_ptw_pa_for_pmp,
    output logic [2:0]  o_ptw_pg_sz_for_pmp,
    input  logic        pmp_fill_valid_i    = 1'b0,
    input  logic [2:0]  pmp_fill_rwx_i      = 3'b111,
    input  logic        pmp_fill_l_i        = 1'b0,
    input  logic        pmp_fill_m_i        = 1'b0,

    // -------------------------- Shared Physical PTE Port (Full Svadu CAS)
    output logic        pte_req_valid_o,
    input  logic        pte_req_ready_i,
    output logic        pte_req_we_o,
    output logic [63:0] pte_req_addr_o,
    output logic [63:0] pte_req_wdata_o,
    output logic [7:0]  pte_req_wstrb_o,
    input  logic        pte_rsp_valid_i,
    output logic        pte_rsp_ready_o,
    input  logic [63:0] pte_rsp_rdata_i,
    input  logic        pte_rsp_fault_i,
    input  logic        pte_rsp_cas_abort_i = 1'b0,

    // --------------------------------------------------- Shared Invalidations
    input  logic        tid_tag_en_i,
    input  logic        sfence_valid_i,
    input  logic [63:0] sfence_va_i,
    input  logic        sfence_has_va_i,
    input  logic [15:0] sfence_asid_i,
    input  logic        sfence_has_asid_i,

    input  logic        hfence_vvma_valid_i,
    input  logic [63:0] hfence_vvma_va_i,
    input  logic        hfence_vvma_has_va_i,
    input  logic [15:0] hfence_vvma_asid_i,
    input  logic        hfence_vvma_has_asid_i,
    input  logic [13:0] hfence_vvma_vmid_i,

    input  logic        hfence_gvma_valid_i,
    input  logic [63:0] hfence_gvma_gpa_i,
    input  logic        hfence_gvma_has_gpa_i,
    input  logic [13:0] hfence_gvma_vmid_i,
    input  logic        hfence_gvma_has_vmid_i,

    input  logic        satp_write_i,
    input  logic        pmp_csr_flush_i,
    input  logic        tid_flush_valid_i,
    input  logic        tid_flush_id_i,
    input  logic        flush_all_i,

    // ------------------------------------------------------------ Observability
    output logic        o_inv_busy,
    output logic        o_ptw_busy,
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
    output logic [31:0] o_ptw2_walk_ctr,
    output logic [31:0] o_ptw2_leaf_ctr,
    output logic [31:0] o_ptw2_fault_ctr,
    output logic [31:0] o_ptw2_guest_fault_ctr,
    output logic [31:0] o_ptw2_ad_fault_ctr,
    output logic [31:0] o_stale_drop_ctr,
    output logic [31:0] o_cancel_ctr,
    output logic [31:0] o_sfence_ctr
`ifdef MOSAIC_FORMAL_OBS
    ,
    output logic [L1I_ENTRIES-1:0] f_l1i_valid_vec_o,
    output logic [L1D_ENTRIES-1:0] f_l1d_valid_vec_o,
    output logic                   f_ptw_install_ok_o,
    output logic [2:0]             f_ptw_pg_sz_o,
    output logic [1:0]             f_ptw_va_width_o
`endif
);

  import mosaic_htlb_pkg::*;

  localparam logic [3:0] MODE_BARE = 4'd0;
  localparam logic [3:0] MODE_SV48 = 4'd9;
  localparam logic [3:0] MODE_SV57 = 4'd10;

  localparam logic [2:0] UFMT_RV        = 3'd0;
  localparam logic [2:0] UFMT_ARMV8     = 3'd1;
  localparam logic [2:0] UFMT_X64_PML4  = 3'd2;
  localparam logic [2:0] UFMT_X64_PML5  = 3'd3;
  localparam logic [2:0] UFMT_X86_PAE32 = 3'd4;
  localparam logic [2:0] UFMT_LA64      = 3'd5;
  localparam logic [2:0] UFMT_RESERVED  = 3'd7;

  // ----------------------------------------- Active Format & Width Derivation
  logic [2:0] ufmt_c;
  logic       rv_is_any_c;
  logic       arm_is_any_c;
  logic       x86_is_any_c;
  logic       la_is_any_c;
  logic       non_rv_guest_c;
  logic       x86_wp_bypass_c;

  always_comb begin : comb_ufmt
    if (hptw_fmt_ext_i != 3'd0) begin
      case (hptw_fmt_ext_i)
        3'd1:    ufmt_c = UFMT_ARMV8;
        3'd2:    ufmt_c = UFMT_X64_PML4;
        3'd3:    ufmt_c = UFMT_X64_PML5;
        3'd4:    ufmt_c = UFMT_X86_PAE32;
        3'd5:    ufmt_c = UFMT_LA64;
        default: ufmt_c = UFMT_RESERVED;
      endcase
    end else begin
      case (hptw_guest_fmt_i)
        2'b00:   ufmt_c = UFMT_RV;
        2'b01:   ufmt_c = UFMT_ARMV8;
        2'b10:   ufmt_c = UFMT_X64_PML4;
        default: ufmt_c = UFMT_RESERVED;
      endcase
    end
  end

  assign rv_is_any_c     = (ufmt_c == UFMT_RV);
  assign arm_is_any_c    = (ufmt_c == UFMT_ARMV8);
  assign x86_is_any_c    = (ufmt_c == UFMT_X64_PML4) || (ufmt_c == UFMT_X64_PML5) ||
                           (ufmt_c == UFMT_X86_PAE32);
  assign la_is_any_c     = (ufmt_c == UFMT_LA64);
  assign non_rv_guest_c  = !rv_is_any_c;
  assign x86_wp_bypass_c = x86_is_any_c && !x86_cr0_wp_i;

  // LoongArch64 top VA bit width from PWCL/PWCH
  /* verilator lint_off UNUSEDSIGNAL */
  logic [6:0] la_top_bit_c;
  logic       unused_la_hi_c;
  assign unused_la_hi_c = (^la_pwcl_i[31:30]) ^ (^la_pwch_i[31:24]);
  /* verilator lint_on UNUSEDSIGNAL */

  always_comb begin : comb_la_top
    logic [5:0] b0, w0, b1, w1, b2, w2, b3, w3, b4, w4;
    b0 = {1'b0, la_pwcl_i[4:0]};
    w0 = {1'b0, la_pwcl_i[9:5]};
    b1 = {1'b0, la_pwcl_i[14:10]};
    w1 = {1'b0, la_pwcl_i[19:15]};
    b2 = {1'b0, la_pwcl_i[24:20]};
    w2 = {1'b0, la_pwcl_i[29:25]};
    b3 = la_pwch_i[5:0];
    w3 = la_pwch_i[11:6];
    b4 = la_pwch_i[17:12];
    w4 = la_pwch_i[23:18];
    if (w4 != 6'd0)      la_top_bit_c = {1'b0, b4} + {1'b0, w4};
    else if (w3 != 6'd0) la_top_bit_c = {1'b0, b3} + {1'b0, w3};
    else if (w2 != 6'd0) la_top_bit_c = {1'b0, b2} + {1'b0, w2};
    else if (w1 != 6'd0) la_top_bit_c = {1'b0, b1} + {1'b0, w1};
    else                 la_top_bit_c = {1'b0, b0} + {1'b0, w0};
  end

  function automatic logic [1:0] derive_stage_va_width(
      input logic [3:0] mode_v,
      input logic [2:0] ufmt_v,
      input logic       ttbr1_en_v,
      input logic [6:0] la_top_v
  );
    case (ufmt_v)
      UFMT_RV: begin
        if (mode_v == MODE_SV57)      derive_stage_va_width = VA_W_57B;
        else if (mode_v == MODE_SV48) derive_stage_va_width = VA_W_48B;
        else                          derive_stage_va_width = VA_W_39B;
      end
      UFMT_X64_PML4:  derive_stage_va_width = VA_W_48B;
      UFMT_X64_PML5:  derive_stage_va_width = VA_W_57B;
      UFMT_X86_PAE32: derive_stage_va_width = VA_W_32B_U;
      UFMT_ARMV8:     derive_stage_va_width = ttbr1_en_v ? VA_W_57B : VA_W_48B;
      UFMT_LA64: begin
        if (la_top_v <= 7'd39)      derive_stage_va_width = VA_W_39B;
        else if (la_top_v <= 7'd48) derive_stage_va_width = VA_W_48B;
        else                        derive_stage_va_width = VA_W_57B;
      end
      default:        derive_stage_va_width = VA_W_48B;
    endcase
  endfunction

  logic       hs_paged_c, vs_paged_c, g_paged_c;
  logic [1:0] hs_va_width_c, vs_va_width_c, g_va_width_c;
  logic       hier_hs_pg16k_c, hier_vs_pg16k_c, hier_g_pg16k_c;

  assign hs_paged_c    = (satp_mode_i  != MODE_BARE);
  assign vs_paged_c    = (vsatp_mode_i != MODE_BARE);
  assign g_paged_c     = (hgatp_mode_i != MODE_BARE);

  assign hs_va_width_c = derive_stage_va_width(satp_mode_i,  ufmt_c, arm_ttbr1_en_i, la_top_bit_c);
  assign vs_va_width_c = derive_stage_va_width(vsatp_mode_i, ufmt_c, arm_ttbr1_en_i, la_top_bit_c);
  assign g_va_width_c  = (hgatp_mode_i == MODE_SV57) ? VA_W_57B :
                         (hgatp_mode_i == MODE_SV48) ? VA_W_48B : VA_W_39B;

  // Select 16 KiB L2 SRAM base-page indexing for RV PG16K, ARMv8 16K, or LA64 16K
  logic nonrv_16k_base_c;
  assign nonrv_16k_base_c = (arm_is_any_c && (arm_granule_i == 2'd1)) ||
                            (la_is_any_c  && (la_pwcl_i[4:0] == 5'd14));
  assign hier_hs_pg16k_c  = ENABLE_PG16K &&
                            (rv_is_any_c ? (pg16k_split_en_i ? hs_pg16k_en_i : pg16k_en_i)
                                         : nonrv_16k_base_c);
  assign hier_vs_pg16k_c  = ENABLE_PG16K &&
                            (rv_is_any_c ? (pg16k_split_en_i ? vs_pg16k_en_i : pg16k_en_i)
                                         : nonrv_16k_base_c);
  assign hier_g_pg16k_c   = ENABLE_PG16K && (pg16k_split_en_i ? g_pg16k_en_i : pg16k_en_i);

  // -------------------------------------- Per-Channel Pointer Masking Engines
  // Per RVA23 Zjpm / Supm: sign-extend when paged virtual translation is active
  // (S/U with satp!=Bare, or VS/VU with vsatp!=Bare); zero-extend when Bare /
  // physical / guest-physical (vsatp==Bare even if hgatp!=Bare).
  logic        i_pmask_paged_c, d0_pmask_paged_c, d1_pmask_paged_c;
  logic [63:0] i_va_masked_c, d0_va_masked_c, d1_va_masked_c;
  logic        i_va_is_masked_c, d0_va_is_masked_c, d1_va_is_masked_c;

  assign i_pmask_paged_c  = (i_priv_i  != HTLB_PRIV_M) && (i_v_i  ? vs_paged_c : hs_paged_c);
  assign d0_pmask_paged_c = (d0_priv_i != HTLB_PRIV_M) && (d0_v_i ? vs_paged_c : hs_paged_c);
  assign d1_pmask_paged_c = (d1_priv_i != HTLB_PRIV_M) && (d1_v_i ? vs_paged_c : hs_paged_c);

  mosaic_pmask u_pmask_i (
      .va_in_i      (i_va_i),
      .pmlen_i      (i_pmlen_i),
      .paged_mode_i (i_pmask_paged_c),
      .enable_i     (i_pmask_en_i && (i_priv_i != HTLB_PRIV_M)),
      .va_out_o     (i_va_masked_c),
      .masked_o     (i_va_is_masked_c)
  );

  mosaic_pmask u_pmask_d0 (
      .va_in_i      (d0_va_i),
      .pmlen_i      (d0_pmlen_i),
      .paged_mode_i (d0_pmask_paged_c),
      .enable_i     (d0_pmask_en_i),
      .va_out_o     (d0_va_masked_c),
      .masked_o     (d0_va_is_masked_c)
  );

  mosaic_pmask u_pmask_d1 (
      .va_in_i      (d1_va_i),
      .pmlen_i      (d1_pmlen_i),
      .paged_mode_i (d1_pmask_paged_c),
      .enable_i     (d1_pmask_en_i),
      .va_out_o     (d1_va_masked_c),
      .masked_o     (d1_va_is_masked_c)
  );

  // ---------------------------------- Raw / Masked VA & SS-op Tracking Latches
  logic        hier_i_req_ready, hier_d0_req_ready;
  logic        i_accept_c, d0_accept_c;
  logic [63:0] i_raw_va_q,  i_masked_va_q;
  logic        i_was_masked_q;
  logic [63:0] d0_raw_va_q, d0_masked_va_q;
  logic        d0_was_masked_q;
  logic        d0_ss_op_q;
  logic [63:0] d1_raw_va_q, d1_masked_va_q;
  logic        d1_was_masked_q;

  assign i_req_ready_o  = hier_i_req_ready;
  assign d0_req_ready_o = hier_d0_req_ready;
  assign i_accept_c     = i_req_valid_i  && hier_i_req_ready  && !i_cancel_i;
  assign d0_accept_c    = d0_req_valid_i && hier_d0_req_ready && !d0_cancel_i;

  // ----------------------------------------- Internal hier_mmu <-> ptw2 Wires
  logic        hier_ptw_req_valid, hier_ptw_req_ready;
  logic        hier_ptw_req_is_data;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [15:0] hier_ptw_req_gen;
  logic        hier_ptw_req_vs_paged, hier_ptw_req_g_paged;
  logic [1:0]  hier_ptw_req_va_width, hier_ptw_req_g_va_width;
  logic [15:0] hier_ptw_req_asid;
  logic [13:0] hier_ptw_req_vmid;
  logic        hier_ptw_req_tid, hier_ptw_req_pg16k, hier_ptw_req_g_pg16k;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] hier_ptw_req_va;
  logic [1:0]  hier_ptw_req_kind, hier_ptw_req_perm_kind, hier_ptw_req_priv;
  logic        hier_ptw_req_v;
  logic        hier_ptw_req_sum, hier_ptw_req_mxr;
  logic        hier_ptw_req_vs_sum, hier_ptw_req_vs_mxr;
  logic        hier_ptw_req_pbmte, hier_ptw_req_vs_pbmte;
  logic        hier_ptw_req_sse_en, hier_ptw_req_vs_sse_en;
  logic        hier_ptw_cancel;

  logic        hier_ptw_rsp_valid, hier_ptw_rsp_ready;
  logic [63:0] hier_i_rsp_tval, hier_d0_rsp_tval;

  // Walk-active context latch (keeps u_ptw2 inputs rock-solid through V=1 walks
  // and safely drains any in-flight PTE beat on cancellation without deadlock).
  logic        walk_active_q;
  logic        walk_cancelled_q;
  logic        walk_v_q;
  logic        walk_vs_paged_q;
  logic [3:0]  walk_satp_mode_q, walk_vsatp_mode_q, walk_hgatp_mode_q;
  logic [43:0] walk_satp_ppn_q,  walk_vsatp_ppn_q,  walk_hgatp_ppn_q;
  logic        walk_ss_op_q;

  logic        ptw2_xl_req_valid, ptw2_xl_req_ready;
  logic        ptw2_xl_v;
  logic [3:0]  ptw2_xl_satp_mode, ptw2_xl_vsatp_mode, ptw2_xl_hgatp_mode;
  logic [43:0] ptw2_xl_satp_ppn,  ptw2_xl_vsatp_ppn,  ptw2_xl_hgatp_ppn;
  logic        ptw2_xl_ss_op;
  logic        ptw2_xl_cancel;

  logic        ptw2_xl_rsp_valid, ptw2_xl_rsp_ready;
  logic [63:0] ptw2_xl_pa;
  logic        ptw2_xl_fault;
  logic [4:0]  ptw2_xl_cause;
  logic [63:0] ptw2_xl_tval;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [3:0]  ptw2_xl_perms;
  logic [2:0]  ptw2_xl_attr;
  logic [1:0]  ptw2_xl_pbmt;
  /* verilator lint_on UNUSEDSIGNAL */
  logic        ptw2_xl_bare;
  logic [2:0]  ptw2_xl_pg_sz;
  logic [2:0]  ptw2_xl_g_pg_sz;
  logic        ptw2_xl_pg_sz_clamped;
  logic [1:0]  ptw2_xl_va_width;
  logic [63:0] ptw2_xl_gpa;
  logic [3:0]  ptw2_xl_vs_perms, ptw2_xl_g_perms;
  logic [2:0]  ptw2_xl_vs_attr,  ptw2_xl_g_attr;
  logic [1:0]  ptw2_xl_vs_pbmt,  ptw2_xl_g_pbmt;
  logic        ptw2_xl_guest;
  logic [63:0] ptw2_xl_htval, ptw2_xl_htinst;
  logic        ptw2_busy;

  logic        ptw_req_accept_c;
  logic [1:0]  ptw_fill_va_width_c;
  logic        ptw_fill_va_width_valid_c;

  assign hier_ptw_req_ready = !walk_active_q && ptw2_xl_req_ready;
  assign ptw_req_accept_c   = hier_ptw_req_valid && hier_ptw_req_ready && !hier_ptw_cancel;
  assign ptw2_xl_req_valid  = hier_ptw_req_valid && !walk_active_q && !hier_ptw_cancel;

  assign ptw2_xl_v          = walk_active_q ? walk_v_q          : hier_ptw_req_v;
  assign ptw2_xl_satp_mode  = walk_active_q ? walk_satp_mode_q  : satp_mode_i;
  assign ptw2_xl_satp_ppn   = walk_active_q ? walk_satp_ppn_q   : satp_ppn_i;
  assign ptw2_xl_vsatp_mode = walk_active_q ? walk_vsatp_mode_q : vsatp_mode_i;
  assign ptw2_xl_vsatp_ppn  = walk_active_q ? walk_vsatp_ppn_q  : vsatp_ppn_i;
  assign ptw2_xl_hgatp_mode = walk_active_q ? walk_hgatp_mode_q : hgatp_mode_i;
  assign ptw2_xl_hgatp_ppn  = walk_active_q ? walk_hgatp_ppn_q  : hgatp_ppn_i;
  assign ptw2_xl_ss_op      = walk_active_q ? walk_ss_op_q
                                            : (hier_ptw_req_is_data ? d0_ss_op_q : 1'b0);
  assign ptw2_xl_cancel     = walk_cancelled_q || (walk_active_q && hier_ptw_cancel);

  assign hier_ptw_rsp_valid = walk_active_q && !walk_cancelled_q && !hier_ptw_cancel &&
                              ptw2_xl_rsp_valid;
  assign ptw2_xl_rsp_ready  = walk_cancelled_q ? 1'b1 : (walk_active_q && hier_ptw_rsp_ready);

  // Direct propagation of u_ptw2.xl_va_width_o into u_hier_mmu fill/lookup path.
  // Under ARMv8 TTBR1 split, keep VA_W_57B in TLB canonical checks so valid
  // unsigned TTBR0 (bit 47/38=1) and TTBR1 (bit 47/38=0) addresses never trip
  // signed-canonical rejection while out-of-range VAs miss to u_ptw2 and fault.
  assign ptw_fill_va_width_c       = (arm_is_any_c && arm_ttbr1_en_i &&
                                      (!walk_v_q || walk_vs_paged_q))
                                     ? VA_W_57B : ptw2_xl_va_width;
  assign ptw_fill_va_width_valid_c = 1'b1;

  always_ff @(posedge clk) begin : ff_mmu_v31_ctrl
    if (rst) begin
      i_raw_va_q        <= 64'd0;
      i_masked_va_q     <= 64'd0;
      i_was_masked_q    <= 1'b0;
      d0_raw_va_q       <= 64'd0;
      d0_masked_va_q    <= 64'd0;
      d0_was_masked_q   <= 1'b0;
      d0_ss_op_q        <= 1'b0;
      d1_raw_va_q       <= 64'd0;
      d1_masked_va_q    <= 64'd0;
      d1_was_masked_q   <= 1'b0;
      walk_active_q     <= 1'b0;
      walk_cancelled_q  <= 1'b0;
      walk_v_q          <= 1'b0;
      walk_vs_paged_q   <= 1'b0;
      walk_satp_mode_q  <= MODE_BARE;
      walk_vsatp_mode_q <= MODE_BARE;
      walk_hgatp_mode_q <= MODE_BARE;
      walk_satp_ppn_q   <= 44'd0;
      walk_vsatp_ppn_q  <= 44'd0;
      walk_hgatp_ppn_q  <= 44'd0;
      walk_ss_op_q      <= 1'b0;
    end else begin
      if (i_accept_c) begin
        i_raw_va_q     <= i_va_i;
        i_masked_va_q  <= i_va_masked_c;
        i_was_masked_q <= i_va_is_masked_c;
      end
      if (d0_accept_c) begin
        d0_raw_va_q     <= d0_va_i;
        d0_masked_va_q  <= d0_va_masked_c;
        d0_was_masked_q <= d0_va_is_masked_c;
        d0_ss_op_q      <= d0_ss_op_i;
      end
      if (d1_req_valid_i) begin
        d1_raw_va_q     <= d1_va_i;
        d1_masked_va_q  <= d1_va_masked_c;
        d1_was_masked_q <= d1_va_is_masked_c;
      end

      if (walk_cancelled_q) begin
        if (!ptw2_busy) begin
          walk_active_q    <= 1'b0;
          walk_cancelled_q <= 1'b0;
        end
      end else if (walk_active_q && hier_ptw_cancel) begin
        if (!ptw2_busy) begin
          walk_active_q    <= 1'b0;
          walk_cancelled_q <= 1'b0;
        end else begin
          walk_cancelled_q <= 1'b1;
        end
      end else if (hier_ptw_rsp_valid && hier_ptw_rsp_ready) begin
        walk_active_q <= 1'b0;
      end else if (ptw_req_accept_c) begin
        walk_active_q     <= 1'b1;
        walk_cancelled_q  <= 1'b0;
        walk_v_q          <= hier_ptw_req_v;
        walk_vs_paged_q   <= vs_paged_c;
        walk_satp_mode_q  <= satp_mode_i;
        walk_vsatp_mode_q <= vsatp_mode_i;
        walk_hgatp_mode_q <= hgatp_mode_i;
        walk_satp_ppn_q   <= satp_ppn_i;
        walk_vsatp_ppn_q  <= vsatp_ppn_i;
        walk_hgatp_ppn_q  <= hgatp_ppn_i;
        walk_ss_op_q      <= hier_ptw_req_is_data ? d0_ss_op_q : 1'b0;
      end
    end
  end

  // ------------------------------------------------ Hierarchical TLB Subsystem
  mosaic_hier_mmu #(
      .L1I_ENTRIES    (L1I_ENTRIES),
      .L1D_ENTRIES    (L1D_ENTRIES),
      .L2_SETS        (L2_SETS),
      .L2_WAYS        (L2_WAYS),
      .L2_SUP_ENTRIES (L2_SUP_ENTRIES),
      .USE_HARD_SRAM  (USE_HARD_SRAM),
      .PMP_IN_TLB_EN  (PMP_IN_TLB_EN),
      .HAS_PMP        (HAS_PMP),
      .ENABLE_PG16K   (ENABLE_PG16K)
  ) u_hier_mmu (
      .clk                     (clk),
      .rst                     (rst),

      // Channel I
      .i_req_valid_i           (i_req_valid_i),
      .i_req_ready_o           (hier_i_req_ready),
      .i_va_i                  (i_va_masked_c),
      .i_priv_i                (i_priv_i),
      .i_v_i                   (i_v_i),
      .i_vs_paged_i            (i_v_i ? vs_paged_c : hs_paged_c),
      .i_g_paged_i             (i_v_i ? g_paged_c  : 1'b0),
      .i_va_width_i            (i_v_i ? vs_va_width_c : hs_va_width_c),
      .i_g_va_width_i          (g_va_width_c),
      .i_asid_i                (i_v_i ? vsatp_asid_i : satp_asid_i),
      .i_vmid_i                (hgatp_vmid_i),
      .i_tid_i                 (i_tid_i),
      .i_pg16k_i               (i_v_i ? hier_vs_pg16k_c : hier_hs_pg16k_c),
      .i_g_pg16k_i             (hier_g_pg16k_c),
      .i_sum_i                 (la_is_any_c ? 1'b0 : i_sum_i),
      .i_mxr_i                 (i_mxr_i),
      .i_vs_sum_i              (la_is_any_c ? 1'b0 : i_vs_sum_i),
      .i_vs_mxr_i              (i_vs_mxr_i),
      .i_pbmte_i               (i_pbmte_i),
      .i_vs_pbmte_i            (i_vs_pbmte_i),
      .i_sse_en_i              (rv_is_any_c ? sse_en_i    : 1'b0),
      .i_vs_sse_en_i           (rv_is_any_c ? vs_sse_en_i : 1'b0),
      .i_bypass_pbmt_chk_i     (non_rv_guest_c),
      .i_cancel_i              (i_cancel_i),

      .i_rsp_valid_o           (i_rsp_valid_o),
      .i_rsp_ready_i           (i_rsp_ready_i),
      .i_rsp_pa_o              (i_rsp_pa_o),
      .i_rsp_fault_o           (i_rsp_fault_o),
      .i_rsp_cause_o           (i_rsp_cause_o),
      .i_rsp_tval_o            (hier_i_rsp_tval),
      .i_rsp_pbmt_o            (i_rsp_pbmt_o),
      .i_rsp_perms_o           (i_rsp_perms_o),
      .i_rsp_bare_o            (i_rsp_bare_o),
      .i_rsp_pte_ss_o          (i_rsp_pte_ss_o),
      .i_rsp_guest_o           (i_rsp_guest_o),
      .i_rsp_htval_o           (i_rsp_htval_o),
      .i_rsp_htinst_o          (i_rsp_htinst_o),
      .i_rsp_pg_sz_o           (i_rsp_pg_sz_o),
      .i_rsp_va_width_o        (i_rsp_va_width_o),
      .i_rsp_pmp_known_o       (i_rsp_pmp_known_o),
      .i_rsp_pmp_allow_o       (i_rsp_pmp_allow_o),
      .i_rsp_hit_level_o       (i_rsp_hit_level_o),
      .i_comb_hit_o            (i_comb_hit_o),
      .i_comb_pa_o             (i_comb_pa_o),
      .i_comb_pbmt_o           (i_comb_pbmt_o),
      .i_comb_pmp_known_o      (i_comb_pmp_known_o),
      .i_comb_pmp_allow_o      (i_comb_pmp_allow_o),

      // Channel D0
      .d0_req_valid_i          (d0_req_valid_i),
      .d0_req_ready_o          (hier_d0_req_ready),
      .d0_va_i                 (d0_va_masked_c),
      .d0_kind_i               (d0_kind_i),
      .d0_perm_kind_i          (d0_perm_kind_i),
      .d0_priv_i               (d0_priv_i),
      .d0_v_i                  (d0_v_i),
      .d0_vs_paged_i           (d0_v_i ? vs_paged_c : hs_paged_c),
      .d0_g_paged_i            (d0_v_i ? g_paged_c  : 1'b0),
      .d0_va_width_i           (d0_v_i ? vs_va_width_c : hs_va_width_c),
      .d0_g_va_width_i         (g_va_width_c),
      .d0_asid_i               (d0_v_i ? vsatp_asid_i : satp_asid_i),
      .d0_vmid_i               (hgatp_vmid_i),
      .d0_tid_i                (d0_tid_i),
      .d0_pg16k_i              (d0_v_i ? hier_vs_pg16k_c : hier_hs_pg16k_c),
      .d0_g_pg16k_i            (hier_g_pg16k_c),
      .d0_sum_i                (la_is_any_c ? 1'b0 : d0_sum_i),
      .d0_mxr_i                (d0_mxr_i),
      .d0_vs_sum_i             (la_is_any_c ? 1'b0 : d0_vs_sum_i),
      .d0_vs_mxr_i             (d0_vs_mxr_i),
      .d0_pbmte_i              (d0_pbmte_i),
      .d0_vs_pbmte_i           (d0_vs_pbmte_i),
      .d0_sse_en_i             (rv_is_any_c ? sse_en_i    : 1'b0),
      .d0_vs_sse_en_i          (rv_is_any_c ? vs_sse_en_i : 1'b0),
      .d0_bypass_pbmt_chk_i    (non_rv_guest_c),
      .d0_cancel_i             (d0_cancel_i),

      .d0_rsp_valid_o          (d0_rsp_valid_o),
      .d0_rsp_ready_i          (d0_rsp_ready_i),
      .d0_rsp_pa_o             (d0_rsp_pa_o),
      .d0_rsp_fault_o          (d0_rsp_fault_o),
      .d0_rsp_cause_o          (d0_rsp_cause_o),
      .d0_rsp_tval_o           (hier_d0_rsp_tval),
      .d0_rsp_pbmt_o           (d0_rsp_pbmt_o),
      .d0_rsp_perms_o          (d0_rsp_perms_o),
      .d0_rsp_bare_o           (d0_rsp_bare_o),
      .d0_rsp_pte_ss_o         (d0_rsp_pte_ss_o),
      .d0_rsp_guest_o          (d0_rsp_guest_o),
      .d0_rsp_htval_o          (d0_rsp_htval_o),
      .d0_rsp_htinst_o         (d0_rsp_htinst_o),
      .d0_rsp_pg_sz_o          (d0_rsp_pg_sz_o),
      .d0_rsp_va_width_o       (d0_rsp_va_width_o),
      .d0_rsp_pmp_known_o      (d0_rsp_pmp_known_o),
      .d0_rsp_pmp_allow_o      (d0_rsp_pmp_allow_o),
      .d0_rsp_hit_level_o      (d0_rsp_hit_level_o),

      // Channel D1 (parallel 1-cycle L1-DTLB port 1)
      .d1_req_valid_i          (d1_req_valid_i),
      .d1_va_i                 (d1_va_masked_c),
      .d1_kind_i               (d1_kind_i),
      .d1_perm_kind_i          (d1_perm_kind_i),
      .d1_priv_i               (d1_priv_i),
      .d1_v_i                  (d1_v_i),
      .d1_vs_paged_i           (d1_v_i ? vs_paged_c : hs_paged_c),
      .d1_g_paged_i            (d1_v_i ? g_paged_c  : 1'b0),
      .d1_va_width_i           (d1_v_i ? vs_va_width_c : hs_va_width_c),
      .d1_g_va_width_i         (g_va_width_c),
      .d1_asid_i               (d1_v_i ? vsatp_asid_i : satp_asid_i),
      .d1_vmid_i               (hgatp_vmid_i),
      .d1_tid_i                (d1_tid_i),
      .d1_pg16k_i              (d1_v_i ? hier_vs_pg16k_c : hier_hs_pg16k_c),
      .d1_g_pg16k_i            (hier_g_pg16k_c),
      .d1_sum_i                (la_is_any_c ? 1'b0 : d1_sum_i),
      .d1_mxr_i                (d1_mxr_i),
      .d1_vs_sum_i             (la_is_any_c ? 1'b0 : d1_vs_sum_i),
      .d1_vs_mxr_i             (d1_vs_mxr_i),
      .d1_pbmte_i              (d1_pbmte_i),
      .d1_vs_pbmte_i           (d1_vs_pbmte_i),
      .d1_sse_en_i             (rv_is_any_c ? sse_en_i    : 1'b0),
      .d1_vs_sse_en_i          (rv_is_any_c ? vs_sse_en_i : 1'b0),
      .d1_bypass_pbmt_chk_i    (non_rv_guest_c),

      .d1_rsp_valid_o          (d1_rsp_valid_o),
      .d1_rsp_hit_o            (d1_rsp_hit_o),
      .d1_rsp_miss_o           (d1_rsp_miss_o),
      .d1_rsp_perm_fault_o     (d1_rsp_perm_fault_o),
      .d1_rsp_noncanon_o       (d1_rsp_noncanon_o),
      .d1_rsp_bypass_o         (d1_rsp_bypass_o),
      .d1_rsp_pa_o             (d1_rsp_pa_o),
      .d1_rsp_cause_o          (d1_rsp_cause_o),
      .d1_rsp_pbmt_o           (d1_rsp_pbmt_o),
      .d1_rsp_perms_o          (d1_rsp_perms_o),
      .d1_rsp_pte_ss_o         (d1_rsp_pte_ss_o),
      .d1_rsp_pg_sz_o          (d1_rsp_pg_sz_o),
      .d1_rsp_pmp_known_o      (d1_rsp_pmp_known_o),
      .d1_rsp_pmp_allow_o      (d1_rsp_pmp_allow_o),
      .d1_comb_hit_o           (d1_comb_hit_o),
      .d1_comb_perm_fault_o    (d1_comb_perm_fault_o),
      .d1_comb_noncanon_o      (d1_comb_noncanon_o),
      .d1_comb_pa_o            (d1_comb_pa_o),
      .d1_comb_pbmt_o          (d1_comb_pbmt_o),
      .d1_comb_pmp_known_o     (d1_comb_pmp_known_o),
      .d1_comb_pmp_allow_o     (d1_comb_pmp_allow_o),

      // Shared PTW walk port -> u_ptw2
      .ptw_req_valid_o         (hier_ptw_req_valid),
      .ptw_req_ready_i         (hier_ptw_req_ready),
      .ptw_req_is_data_o       (hier_ptw_req_is_data),
      .ptw_req_gen_o           (hier_ptw_req_gen),
      .ptw_req_va_o            (hier_ptw_req_va),
      .ptw_req_kind_o          (hier_ptw_req_kind),
      .ptw_req_perm_kind_o     (hier_ptw_req_perm_kind),
      .ptw_req_priv_o          (hier_ptw_req_priv),
      .ptw_req_v_o             (hier_ptw_req_v),
      .ptw_req_vs_paged_o      (hier_ptw_req_vs_paged),
      .ptw_req_g_paged_o       (hier_ptw_req_g_paged),
      .ptw_req_va_width_o      (hier_ptw_req_va_width),
      .ptw_req_g_va_width_o    (hier_ptw_req_g_va_width),
      .ptw_req_asid_o          (hier_ptw_req_asid),
      .ptw_req_vmid_o          (hier_ptw_req_vmid),
      .ptw_req_tid_o           (hier_ptw_req_tid),
      .ptw_req_pg16k_o         (hier_ptw_req_pg16k),
      .ptw_req_g_pg16k_o       (hier_ptw_req_g_pg16k),
      .ptw_req_sum_o           (hier_ptw_req_sum),
      .ptw_req_mxr_o           (hier_ptw_req_mxr),
      .ptw_req_vs_sum_o        (hier_ptw_req_vs_sum),
      .ptw_req_vs_mxr_o        (hier_ptw_req_vs_mxr),
      .ptw_req_pbmte_o         (hier_ptw_req_pbmte),
      .ptw_req_vs_pbmte_o      (hier_ptw_req_vs_pbmte),
      .ptw_req_sse_en_o        (hier_ptw_req_sse_en),
      .ptw_req_vs_sse_en_o     (hier_ptw_req_vs_sse_en),
      .ptw_cancel_o            (hier_ptw_cancel),

      .ptw_rsp_valid_i         (hier_ptw_rsp_valid),
      .ptw_rsp_ready_o         (hier_ptw_rsp_ready),
      .ptw_rsp_pa_i            (ptw2_xl_pa),
      .ptw_rsp_fault_i         (ptw2_xl_fault),
      .ptw_rsp_cause_i         (ptw2_xl_cause),
      .ptw_rsp_tval_i          (ptw2_xl_tval),
      .ptw_rsp_bare_i          (ptw2_xl_bare),
      .ptw_rsp_pg_sz_i         (ptw2_xl_pg_sz),
      .ptw_rsp_g_pg_sz_i       (ptw2_xl_g_pg_sz),
      .ptw_rsp_va_width_i      (ptw_fill_va_width_c),
      .ptw_rsp_va_width_valid_i(ptw_fill_va_width_valid_c),
      .ptw_rsp_no_install_i    (ptw2_xl_pg_sz_clamped),
      .ptw_rsp_gpa_i           (ptw2_xl_gpa),
      .ptw_rsp_perms_i         (ptw2_xl_vs_perms),
      .ptw_rsp_attr_i          (ptw2_xl_vs_attr),
      .ptw_rsp_pbmt_i          (ptw2_xl_vs_pbmt),
      .ptw_rsp_g_perms_i       (ptw2_xl_g_perms),
      .ptw_rsp_g_attr_i        (ptw2_xl_g_attr),
      .ptw_rsp_g_pbmt_i        (ptw2_xl_g_pbmt),
      .ptw_rsp_guest_i         (ptw2_xl_guest),
      .ptw_rsp_htval_i         (ptw2_xl_htval),
      .ptw_rsp_htinst_i        (ptw2_xl_htinst),
      .ptw_rsp_pmp_valid_i     (pmp_fill_valid_i),
      .ptw_rsp_pmp_rwx_i       (pmp_fill_rwx_i),
      .ptw_rsp_pmp_l_i         (pmp_fill_l_i),
      .ptw_rsp_pmp_m_i         (pmp_fill_m_i),

      // Shared invalidations
      .tid_tag_en_i            (tid_tag_en_i),
      .sfence_valid_i          (sfence_valid_i),
      .sfence_va_i             (sfence_va_i),
      .sfence_has_va_i         (sfence_has_va_i),
      .sfence_asid_i           (sfence_asid_i),
      .sfence_has_asid_i       (sfence_has_asid_i),
      .sfence_va_width_i       (hs_va_width_c),

      .hfence_vvma_valid_i     (hfence_vvma_valid_i),
      .hfence_vvma_va_i        (hfence_vvma_va_i),
      .hfence_vvma_has_va_i    (hfence_vvma_has_va_i),
      .hfence_vvma_asid_i      (hfence_vvma_asid_i),
      .hfence_vvma_has_asid_i  (hfence_vvma_has_asid_i),
      .hfence_vvma_vmid_i      (hfence_vvma_vmid_i),
      .hfence_vvma_va_width_i  (vs_va_width_c),

      .hfence_gvma_valid_i     (hfence_gvma_valid_i),
      .hfence_gvma_gpa_i       (hfence_gvma_gpa_i),
      .hfence_gvma_has_gpa_i   (hfence_gvma_has_gpa_i),
      .hfence_gvma_vmid_i      (hfence_gvma_vmid_i),
      .hfence_gvma_has_vmid_i  (hfence_gvma_has_vmid_i),
      .hfence_gvma_va_width_i  (g_va_width_c),

      .satp_write_i            (satp_write_i),
      .pmp_csr_flush_i         (pmp_csr_flush_i),
      .tid_flush_valid_i       (tid_flush_valid_i),
      .tid_flush_id_i          (tid_flush_id_i),
      .flush_all_i             (flush_all_i),

      .non_rv_guest_i          (non_rv_guest_c),
      .x86_wp_bypass_i         (x86_wp_bypass_c),
      .la_mode_i               (la_is_any_c),

      // Observability
      .o_inv_busy              (o_inv_busy),
      .o_gen                   (o_gen),
      .o_l2_c0_accept          (o_l2_c0_accept),
      .o_l2_c1_accept          (o_l2_c1_accept),
      .o_l2_rsp_valid          (o_l2_rsp_valid),
      .o_l2_rsp_client         (o_l2_rsp_client),
      .o_l2_rsp_hit            (o_l2_rsp_hit),
      .o_l2_rsp_from_sup       (o_l2_rsp_from_sup),
      .o_l1i_hit_ctr           (o_l1i_hit_ctr),
      .o_l1d_hit_ctr           (o_l1d_hit_ctr),
      .o_l2_hit_ctr            (o_l2_hit_ctr),
      .o_l2_sup_hit_ctr        (o_l2_sup_hit_ctr),
      .o_l2_miss_ctr           (o_l2_miss_ctr),
      .o_ptw_walk_ctr          (o_ptw_walk_ctr),
      .o_stale_drop_ctr        (o_stale_drop_ctr),
      .o_cancel_ctr            (o_cancel_ctr),
      .o_sfence_ctr            (o_sfence_ctr)
`ifdef MOSAIC_FORMAL_OBS
      ,
      .f_l1i_valid_vec_o       (f_l1i_valid_vec_o),
      .f_l1d_valid_vec_o       (f_l1d_valid_vec_o),
      .f_ptw_install_ok_o      (f_ptw_install_ok_o)
`endif
  );

  // -------------------------------------- Shared Multi-Radix Two-Stage Walker
  /* verilator lint_off PINCONNECTEMPTY */
  mosaic_ptw2 #(
      .ENABLE_PG16K (ENABLE_PG16K)
  ) u_ptw2 (
      .clk               (clk),
      .rst               (rst),
      .xl_req_valid_i    (ptw2_xl_req_valid),
      .xl_req_ready_o    (ptw2_xl_req_ready),
      .xl_va_i           (hier_ptw_req_va),
      .xl_kind_i         (hier_ptw_req_kind),
      .xl_priv_i         (hier_ptw_req_priv),
      .xl_satp_mode_i    (ptw2_xl_satp_mode),
      .xl_satp_ppn_i     (ptw2_xl_satp_ppn),
      .xl_v_i            (ptw2_xl_v),
      .xl_vsatp_mode_i   (ptw2_xl_vsatp_mode),
      .xl_vsatp_ppn_i    (ptw2_xl_vsatp_ppn),
      .xl_hgatp_mode_i   (ptw2_xl_hgatp_mode),
      .xl_hgatp_ppn_i    (ptw2_xl_hgatp_ppn),
      .xl_sum_i          (hier_ptw_req_sum),
      .xl_mxr_i          (hier_ptw_req_mxr),
      .xl_vs_sum_i       (hier_ptw_req_vs_sum),
      .xl_vs_mxr_i       (hier_ptw_req_vs_mxr),
      .xl_pbmte_i        (hier_ptw_req_pbmte),
      .xl_vs_pbmte_i     (hier_ptw_req_vs_pbmte),
      .xl_cancel_i       (ptw2_xl_cancel),
      .xl_perm_kind_i    (hier_ptw_req_perm_kind),
      .pg16k_en_i        (pg16k_en_i),
      .pg16k_split_en_i  (pg16k_split_en_i),
      .hs_pg16k_en_i     (hs_pg16k_en_i),
      .vs_pg16k_en_i     (vs_pg16k_en_i),
      .g_pg16k_en_i      (g_pg16k_en_i),
      .adue_en_i         (adue_en_i),
      .vs_adue_en_i      (vs_adue_en_i),
      .svvptc_en_i       (svvptc_en_i),
      .sse_en_i          (hier_ptw_req_sse_en),
      .vs_sse_en_i       (hier_ptw_req_vs_sse_en),
      .xl_ss_op_i        (ptw2_xl_ss_op),
      .hptw_guest_fmt_i  (hptw_guest_fmt_i),
      .hptw_fmt_ext_i    (hptw_fmt_ext_i),
      .x86_cr0_wp_i      (x86_cr0_wp_i),
      .arm_granule_i     (arm_granule_i),
      .arm_ttbr1_en_i    (arm_ttbr1_en_i),
      .arm_ttbr1_ppn_i   (arm_ttbr1_ppn_i),
      .arm_t0sz_i        (arm_t0sz_i),
      .arm_t1sz_i        (arm_t1sz_i),
      .mem_attr_lut_i    (mem_attr_lut_i),
      .mem_attr_lut_en_i (mem_attr_lut_en_i),
      .la_pwcl_i         (la_pwcl_i),
      .la_pwch_i         (la_pwch_i),

      .xl_rsp_valid_o    (ptw2_xl_rsp_valid),
      .xl_rsp_ready_i    (ptw2_xl_rsp_ready),
      .xl_pa_o           (ptw2_xl_pa),
      .xl_fault_o        (ptw2_xl_fault),
      .xl_cause_o        (ptw2_xl_cause),
      .xl_tval_o         (ptw2_xl_tval),
      .xl_perms_o        (ptw2_xl_perms),
      .xl_attr_o         (ptw2_xl_attr),
      .xl_pbmt_o         (ptw2_xl_pbmt),
      .xl_bare_o         (ptw2_xl_bare),
      .xl_pg_sz_o         (ptw2_xl_pg_sz),
      .xl_g_pg_sz_o       (ptw2_xl_g_pg_sz),
      .xl_pg_sz_clamped_o (ptw2_xl_pg_sz_clamped),
      .xl_va_width_o      (ptw2_xl_va_width),
      .xl_level_o        (),
      .xl_eff_pg16k_o    (),
      .xl_eff_level_o    (),
      .xl_g_level_o      (),
      .xl_gpa_o          (ptw2_xl_gpa),
      .xl_vs_perms_o     (ptw2_xl_vs_perms),
      .xl_vs_attr_o      (ptw2_xl_vs_attr),
      .xl_vs_pbmt_o      (ptw2_xl_vs_pbmt),
      .xl_g_perms_o      (ptw2_xl_g_perms),
      .xl_g_attr_o       (ptw2_xl_g_attr),
      .xl_g_pbmt_o       (ptw2_xl_g_pbmt),
      .xl_guest_o        (ptw2_xl_guest),
      .xl_htval_o        (ptw2_xl_htval),
      .xl_htinst_o       (ptw2_xl_htinst),

      .pte_req_valid_o   (pte_req_valid_o),
      .pte_req_ready_i   (pte_req_ready_i),
      .pte_req_we_o      (pte_req_we_o),
      .pte_req_addr_o    (pte_req_addr_o),
      .pte_req_wdata_o   (pte_req_wdata_o),
      .pte_req_wstrb_o   (pte_req_wstrb_o),
      .pte_rsp_valid_i   (pte_rsp_valid_i),
      .pte_rsp_ready_o   (pte_rsp_ready_o),
      .pte_rsp_rdata_i     (pte_rsp_rdata_i),
      .pte_rsp_fault_i     (pte_rsp_fault_i),
      .pte_rsp_cas_abort_i (pte_rsp_cas_abort_i),

      .o_busy            (ptw2_busy),
      .o_walk_ctr        (o_ptw2_walk_ctr),
      .o_guest_fault_ctr (o_ptw2_guest_fault_ctr),
      .o_leaf_ctr        (o_ptw2_leaf_ctr),
      .o_fault_ctr       (o_ptw2_fault_ctr),
      .o_ad_fault_ctr    (o_ptw2_ad_fault_ctr),
      .o_cancel_ctr      ()
`ifdef MOSAIC_FORMAL_OBS
      ,
      .f_v_eff_o         (),
      .f_vs_paged_o      (),
      .f_g_paged_o       (),
      .f_vs_pg16k_o      (),
      .f_g_pg16k_o       (),
      .f_vs_level_o      ()
`endif
  );
  /* verilator lint_on PINCONNECTEMPTY */

  // ------------------------------------------- tval & Sideband Output Routing
  assign i_rsp_tval_o       = tval_preserve_tag_i ? i_raw_va_q  : hier_i_rsp_tval;
  assign i_rsp_raw_va_o     = i_raw_va_q;
  assign i_rsp_masked_va_o  = i_masked_va_q;
  assign i_rsp_va_masked_o  = i_was_masked_q;

  assign d0_rsp_tval_o      = tval_preserve_tag_i ? d0_raw_va_q : hier_d0_rsp_tval;
  assign d0_rsp_raw_va_o    = d0_raw_va_q;
  assign d0_rsp_masked_va_o = d0_masked_va_q;
  assign d0_rsp_va_masked_o = d0_was_masked_q;

  assign d1_rsp_tval_o      = tval_preserve_tag_i ? d1_raw_va_q : d1_masked_va_q;
  assign d1_rsp_raw_va_o    = d1_raw_va_q;
  assign d1_rsp_masked_va_o = d1_masked_va_q;
  assign d1_rsp_va_masked_o = d1_was_masked_q;

  assign o_ptw_pmp_valid     = ptw2_xl_rsp_valid && !ptw2_xl_fault && !ptw2_xl_bare;
  assign o_ptw_pa_for_pmp    = ptw2_xl_pa;
  assign o_ptw_pg_sz_for_pmp = ptw2_xl_pg_sz;
  assign o_ptw_busy          = walk_active_q || ptw2_busy;

`ifdef MOSAIC_FORMAL_OBS
  assign f_ptw_pg_sz_o    = ptw2_xl_pg_sz;
  assign f_ptw_va_width_o = ptw2_xl_va_width;
`endif

endmodule : mosaic_mmu_v31

`default_nettype wire
`endif // MOSAIC_MMU_V31_SV_
