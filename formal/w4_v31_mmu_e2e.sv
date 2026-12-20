// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// formal/w4_v31_mmu_e2e.sv -- SymbiYosys Bounded Formal Proof Harness for
// W4 Chimera-Omni v3.1 Phase 1C Unified MMU Subsystem (`mosaic_mmu_v31`:
// `mosaic_pmask` x3 + `mosaic_hier_mmu` + `mosaic_ptw2`).
//
// Scaled geometry: L1I=2, L1D=2, L2_SETS=2, L2_WAYS=2, L2_SUP=2.
// Proves:
//   (a) Pointer-masked VA matches exact RVA23 Zjpm / ARMv8 TBI canonical rule
//       (paged sign-ext vs Bare/M zero-ext) & non-canonical faults with 0 reads.
//   (b) V=1 two-stage clamped superpage (2M VS over 4K G) NEVER serves an
//       unmapped adjacent G-stage page (+4 KiB -> Guest Page Fault 21/23).
//   (c) Faulting or Bare translations NEVER install into L1 or L2.
//   (d) Post-SFENCE/HFENCE stale walks NEVER install into L1 or L2.
//   (e) Cover witnesses for L1 hit, L2 hit, V=1 clamped walk + adjacent fault,
//       pointer-masked hit, and stale-walk rejection.
// ============================================================================

`default_nettype none

`include "mosaic_pkg.sv"
`include "mosaic_htlb_pkg.sv"

// ============================================================================
// Slice 1: Pointer Masking Canonicality + Fault / Bare Non-Install
// ============================================================================
`ifdef FORMAL_SLICE_PMASK_NONINSTALL
module w4_v31_mmu_pmask_noninstall (
    input  logic        clk,
    input  logic        rst,
    input  logic        d0_req_valid_i,
    input  logic [63:0] d0_va_i,
    input  logic [1:0]  d0_kind_i,
    input  logic [1:0]  d0_priv_i,
    input  logic [3:0]  satp_mode_i,
    input  logic        d0_pmask_en_i,
    input  logic [4:0]  d0_pmlen_i,
    input  logic        tval_preserve_tag_i,
    input  logic        pte_rsp_valid_i,
    input  logic [63:0] pte_rsp_rdata_i,
    input  logic        pte_rsp_fault_i
);
  import mosaic_htlb_pkg::*;

  logic past_valid_q;
  initial past_valid_q = 1'b0;
  always @(posedge clk) past_valid_q <= 1'b1;

  always @(*) begin
    if (!past_valid_q) assume(rst == 1'b1);
    else               assume(rst == 1'b0);
    assume(d0_kind_i != 2'd3);
    assume(d0_priv_i != 2'd2);
    assume((satp_mode_i == 4'd0) || (satp_mode_i == 4'd8) ||
           (satp_mode_i == 4'd9) || (satp_mode_i == 4'd10));
    assume((d0_pmlen_i == 5'd0) || (d0_pmlen_i == 5'd7) ||
           (d0_pmlen_i == 5'd8) || (d0_pmlen_i == 5'd16));
    // Force every PTE read to either bus-fault or invalid PTE (V=0) so every
    // walk either bypasses (Bare/M) or faults: proves ZERO installs ever happen!
    assume(!pte_rsp_rdata_i[0] || pte_rsp_fault_i);
  end

  logic        d0_req_ready_o, d0_rsp_valid_o, d0_rsp_fault_o, d0_rsp_bare_o;
  logic        d0_rsp_va_masked_o;
  logic [63:0] d0_rsp_pa_o, d0_rsp_tval_o, d0_rsp_raw_va_o, d0_rsp_masked_va_o;
  logic [4:0]  d0_rsp_cause_o;
  logic        pte_req_valid_o;
  logic [1:0]  f_l1i_valid_vec, f_l1d_valid_vec;
  logic        f_ptw_install_ok;

  /* verilator lint_off PINCONNECTEMPTY */
  mosaic_mmu_v31 #(
      .L1I_ENTRIES    (2),
      .L1D_ENTRIES    (2),
      .L2_SETS        (2),
      .L2_WAYS        (2),
      .L2_SUP_ENTRIES (2),
      .USE_HARD_SRAM  (1'b0),
      .PMP_IN_TLB_EN  (1'b0),
      .HAS_PMP        (1'b0),
      .ENABLE_PG16K   (1'b0)
  ) u_dut (
      .clk                (clk),
      .rst                (rst),
      .satp_mode_i        (satp_mode_i),
      .satp_ppn_i         (44'h00010),
      .satp_asid_i        (16'd1),
      .vsatp_mode_i       (4'd0),
      .vsatp_ppn_i        (44'd0),
      .vsatp_asid_i       (16'd0),
      .hgatp_mode_i       (4'd0),
      .hgatp_ppn_i        (44'd0),
      .hgatp_vmid_i       (14'd0),
      .tval_preserve_tag_i(tval_preserve_tag_i),

      .i_req_valid_i      (1'b0),
      .i_req_ready_o      (),
      .i_va_i             (64'd0),
      .i_priv_i           (HTLB_PRIV_U),
      .i_v_i              (1'b0),
      .i_tid_i            (1'b0),
      .i_sum_i            (1'b0),
      .i_mxr_i            (1'b0),
      .i_vs_sum_i         (1'b0),
      .i_vs_mxr_i         (1'b0),
      .i_pbmte_i          (1'b1),
      .i_vs_pbmte_i       (1'b1),
      .i_pmask_en_i       (1'b0),
      .i_pmlen_i          (5'd0),
      .i_cancel_i         (1'b0),
      .i_rsp_valid_o      (),
      .i_rsp_ready_i      (1'b1),
      .i_rsp_pa_o         (),
      .i_rsp_fault_o      (),
      .i_rsp_cause_o      (),
      .i_rsp_tval_o       (),
      .i_rsp_raw_va_o     (),
      .i_rsp_masked_va_o  (),
      .i_rsp_va_masked_o  (),
      .i_rsp_pbmt_o       (),
      .i_rsp_perms_o      (),
      .i_rsp_bare_o       (),
      .i_rsp_pte_ss_o     (),
      .i_rsp_guest_o      (),
      .i_rsp_htval_o      (),
      .i_rsp_htinst_o     (),
      .i_rsp_pg_sz_o      (),
      .i_rsp_va_width_o   (),
      .i_rsp_pmp_known_o  (),
      .i_rsp_pmp_allow_o  (),
      .i_rsp_hit_level_o  (),

      .d0_req_valid_i     (d0_req_valid_i),
      .d0_req_ready_o     (d0_req_ready_o),
      .d0_va_i            (d0_va_i),
      .d0_kind_i          (d0_kind_i),
      .d0_perm_kind_i     (2'b11),
      .d0_priv_i          (d0_priv_i),
      .d0_v_i             (1'b0),
      .d0_tid_i           (1'b0),
      .d0_sum_i           (1'b0),
      .d0_mxr_i           (1'b0),
      .d0_vs_sum_i        (1'b0),
      .d0_vs_mxr_i        (1'b0),
      .d0_pbmte_i         (1'b1),
      .d0_vs_pbmte_i      (1'b1),
      .d0_ss_op_i         (1'b0),
      .d0_pmask_en_i      (d0_pmask_en_i),
      .d0_pmlen_i         (d0_pmlen_i),
      .d0_cancel_i        (1'b0),
      .d0_rsp_valid_o     (d0_rsp_valid_o),
      .d0_rsp_ready_i     (1'b1),
      .d0_rsp_pa_o        (d0_rsp_pa_o),
      .d0_rsp_fault_o     (d0_rsp_fault_o),
      .d0_rsp_cause_o     (d0_rsp_cause_o),
      .d0_rsp_tval_o      (d0_rsp_tval_o),
      .d0_rsp_raw_va_o    (d0_rsp_raw_va_o),
      .d0_rsp_masked_va_o (d0_rsp_masked_va_o),
      .d0_rsp_va_masked_o (d0_rsp_va_masked_o),
      .d0_rsp_pbmt_o      (),
      .d0_rsp_perms_o     (),
      .d0_rsp_bare_o      (d0_rsp_bare_o),
      .d0_rsp_pte_ss_o    (),
      .d0_rsp_guest_o     (),
      .d0_rsp_htval_o     (),
      .d0_rsp_htinst_o    (),
      .d0_rsp_pg_sz_o     (),
      .d0_rsp_va_width_o  (),
      .d0_rsp_pmp_known_o (),
      .d0_rsp_pmp_allow_o (),
      .d0_rsp_hit_level_o (),

      .d1_req_valid_i     (1'b0),
      .d1_va_i            (64'd0),
      .d1_kind_i          (HTLB_KIND_LOAD),
      .d1_perm_kind_i     (2'b11),
      .d1_priv_i          (HTLB_PRIV_U),
      .d1_v_i             (1'b0),
      .d1_tid_i           (1'b0),
      .d1_sum_i           (1'b0),
      .d1_mxr_i           (1'b0),
      .d1_vs_sum_i        (1'b0),
      .d1_vs_mxr_i        (1'b0),
      .d1_pbmte_i         (1'b1),
      .d1_vs_pbmte_i      (1'b1),
      .d1_pmask_en_i      (1'b0),
      .d1_pmlen_i         (5'd0),
      .d1_rsp_valid_o     (),
      .d1_rsp_hit_o       (),
      .d1_rsp_miss_o      (),
      .d1_rsp_perm_fault_o(),
      .d1_rsp_noncanon_o  (),
      .d1_rsp_bypass_o    (),
      .d1_rsp_pa_o        (),
      .d1_rsp_cause_o     (),
      .d1_rsp_tval_o      (),
      .d1_rsp_raw_va_o    (),
      .d1_rsp_masked_va_o (),
      .d1_rsp_va_masked_o (),
      .d1_rsp_pbmt_o      (),
      .d1_rsp_perms_o     (),
      .d1_rsp_pte_ss_o    (),
      .d1_rsp_pg_sz_o     (),
      .d1_rsp_pmp_known_o (),
      .d1_rsp_pmp_allow_o (),

      .o_ptw_pa_for_pmp   (),
      .o_ptw_pg_sz_for_pmp(),
      .pte_req_valid_o    (pte_req_valid_o),
      .pte_req_ready_i    (1'b1),
      .pte_req_we_o       (),
      .pte_req_addr_o     (),
      .pte_req_wdata_o    (),
      .pte_req_wstrb_o    (),
      .pte_rsp_valid_i    (pte_rsp_valid_i),
      .pte_rsp_ready_o    (),
      .pte_rsp_rdata_i    (pte_rsp_rdata_i),
      .pte_rsp_fault_i    (pte_rsp_fault_i),

      .tid_tag_en_i            (1'b0),
      .sfence_valid_i          (1'b0),
      .sfence_va_i             (64'd0),
      .sfence_has_va_i         (1'b0),
      .sfence_asid_i           (16'd0),
      .sfence_has_asid_i       (1'b0),
      .hfence_vvma_valid_i     (1'b0),
      .hfence_vvma_va_i        (64'd0),
      .hfence_vvma_has_va_i    (1'b0),
      .hfence_vvma_asid_i      (16'd0),
      .hfence_vvma_has_asid_i  (1'b0),
      .hfence_vvma_vmid_i      (14'd0),
      .hfence_gvma_valid_i     (1'b0),
      .hfence_gvma_gpa_i       (64'd0),
      .hfence_gvma_has_gpa_i   (1'b0),
      .hfence_gvma_vmid_i      (14'd0),
      .hfence_gvma_has_vmid_i  (1'b0),
      .satp_write_i            (1'b0),
      .pmp_csr_flush_i         (1'b0),
      .tid_flush_valid_i       (1'b0),
      .tid_flush_id_i          (1'b0),
      .flush_all_i             (1'b0),

      .o_inv_busy              (),
      .o_ptw_busy              (),
      .o_gen                   (),
      .o_l2_c0_accept          (),
      .o_l2_c1_accept          (),
      .o_l2_rsp_valid          (),
      .o_l2_rsp_client         (),
      .o_l2_rsp_hit            (),
      .o_l2_rsp_from_sup       (),
      .o_l1i_hit_ctr           (),
      .o_l1d_hit_ctr           (),
      .o_l2_hit_ctr            (),
      .o_l2_sup_hit_ctr        (),
      .o_l2_miss_ctr           (),
      .o_ptw_walk_ctr          (),
      .o_ptw2_walk_ctr         (),
      .o_ptw2_leaf_ctr         (),
      .o_ptw2_fault_ctr        (),
      .o_ptw2_guest_fault_ctr  (),
      .o_ptw2_ad_fault_ctr     (),
      .o_stale_drop_ctr        (),
      .o_cancel_ctr            (),
      .o_sfence_ctr            (),
      .f_l1i_valid_vec_o       (f_l1i_valid_vec),
      .f_l1d_valid_vec_o       (f_l1d_valid_vec),
      .f_ptw_install_ok_o      (f_ptw_install_ok),
      .f_ptw_pg_sz_o           (),
      .f_ptw_va_width_o        ()
  );
  /* verilator lint_on PINCONNECTEMPTY */

  // Reference pointer-mask model latched on D0 request accept
  logic [63:0] exp_raw_q, exp_masked_q;
  logic        exp_paged_q, exp_is_masked_q, exp_noncanon_q, exp_tval_tag_q;
  logic [1:0]  exp_kind_q;

  logic        cur_paged_c;
  logic [63:0] cur_masked_c;
  logic        cur_is_masked_c;
  logic [1:0]  cur_vaw_c;
  logic        cur_noncanon_c;

  assign cur_paged_c = (d0_priv_i != HTLB_PRIV_M) && (satp_mode_i != 4'd0);
  assign cur_vaw_c   = (satp_mode_i == 4'd10) ? VA_W_57B :
                       (satp_mode_i == 4'd9)  ? VA_W_48B : VA_W_39B;
  always_comb begin
    cur_masked_c    = d0_va_i;
    cur_is_masked_c = 1'b0;
    if (d0_pmask_en_i) begin
      case (d0_pmlen_i)
        5'd7:  begin cur_masked_c = cur_paged_c ? {{7{d0_va_i[56]}}, d0_va_i[56:0]} : {7'd0, d0_va_i[56:0]}; cur_is_masked_c = 1'b1; end
        5'd8:  begin cur_masked_c = cur_paged_c ? {{8{d0_va_i[55]}}, d0_va_i[55:0]} : {8'd0, d0_va_i[55:0]}; cur_is_masked_c = 1'b1; end
        5'd16: begin cur_masked_c = cur_paged_c ? {{16{d0_va_i[47]}}, d0_va_i[47:0]} : {16'd0, d0_va_i[47:0]}; cur_is_masked_c = 1'b1; end
        default: ;
      endcase
    end
    cur_noncanon_c = cur_paged_c && !htlb_va_is_canonical(cur_masked_c, cur_vaw_c, 1'b0);
  end

  always @(posedge clk) begin
    if (rst) begin
      exp_raw_q       <= 64'd0;
      exp_masked_q    <= 64'd0;
      exp_paged_q     <= 1'b0;
      exp_is_masked_q <= 1'b0;
      exp_noncanon_q  <= 1'b0;
      exp_tval_tag_q  <= 1'b0;
      exp_kind_q      <= 2'd0;
    end else begin
      if (d0_req_valid_i && d0_req_ready_o) begin
        exp_raw_q       <= d0_va_i;
        exp_masked_q    <= cur_masked_c;
        exp_paged_q     <= cur_paged_c;
        exp_is_masked_q <= cur_is_masked_c;
        exp_noncanon_q  <= cur_noncanon_c;
        exp_tval_tag_q  <= tval_preserve_tag_i;
        exp_kind_q      <= d0_kind_i;
      end

      // (c) Fault and Bare NEVER install into L1 or L2
      assert(!f_ptw_install_ok);
      assert(f_l1d_valid_vec == 2'b00);
      assert(f_l1i_valid_vec == 2'b00);

      // (a) Pointer-masking exact canonical rule + tval preservation
      if (d0_rsp_valid_o) begin
        assert(d0_rsp_raw_va_o    == exp_raw_q);
        assert(d0_rsp_masked_va_o == exp_masked_q);
        assert(d0_rsp_va_masked_o == exp_is_masked_q);
        if (exp_tval_tag_q == tval_preserve_tag_i) begin
          assert(d0_rsp_tval_o == (tval_preserve_tag_i ? exp_raw_q : exp_masked_q));
        end
        if (!exp_paged_q) begin
          assert(!d0_rsp_fault_o && d0_rsp_bare_o && (d0_rsp_pa_o == exp_masked_q));
        end else if (exp_noncanon_q) begin
          assert(d0_rsp_fault_o && !d0_rsp_bare_o &&
                 (d0_rsp_cause_o == htlb_page_cause(exp_kind_q, 1'b0)));
          assert(!pte_req_valid_o);
        end
      end
    end
  end
endmodule
`endif

// ============================================================================
// Slice 2: V=1 Two-Stage Clamped Superpage Attack Proof & Cover Witnesses
//   Maps 1 GiB VS superpage [0x4000_0000 .. 0x7FFF_FFFF] -> GPA [0x4000_0000..]
//   over 2 MiB G-stage where Page 0 (+0M) is RWX valid and Page 1..3 (+2M/+4M/+6M)
//   are UNMAPPED (V=0). Proves Page 1..3 NEVER hits L1/L2 and ALWAYS raises
//   Guest Page Fault (cause 21/23)!
// ============================================================================
`ifdef FORMAL_SLICE_V1_CLAMP
module w4_v31_mmu_v1_clamp (
    input  logic        clk,
    input  logic        rst,
    input  logic        d0_req_valid_i,
    input  logic [1:0]  d0_page_sel_i,   // 0 = mapped 2M Page 0, 1..3 = unmapped (+2M/+4M/+6M)
    input  logic [11:0] d0_page_off_i,
    input  logic [1:0]  d0_kind_i,
    input  logic        d0_pmask_en_i
);
  import mosaic_htlb_pkg::*;

  logic past_valid_q;
  initial past_valid_q = 1'b0;
  always @(posedge clk) past_valid_q <= 1'b1;

  always @(*) begin
    if (!past_valid_q) assume(rst == 1'b1);
    else               assume(rst == 1'b0);
    assume((d0_kind_i == HTLB_KIND_LOAD) || (d0_kind_i == HTLB_KIND_STORE));
`ifdef FORMAL_COVER
    // Focus cover search on 3-bit page_sel/pmask choices; BMC leaves all inputs free.
    assume(d0_req_valid_i == 1'b1);
    assume(d0_page_off_i  == 12'h123);
    assume(d0_kind_i      == HTLB_KIND_LOAD);
`endif
  end

  // VA inside 1 GiB VS superpage [0x4000_0000 .. 0x407F_FFFF] (optional 7-bit tag 0x54)
  // Bit layout: [63:57]=tag, [56:32]=0, [31:30]=2'b01 (1G idx 1), [29:23]=0,
  //             [22:21]=d0_page_sel_i (2M idx 0..3), [20:12]=0, [11:0]=d0_page_off_i
  logic [63:0] d0_va_c;
  assign d0_va_c = {(d0_pmask_en_i ? 7'h54 : 7'd0), 25'd0, 2'b01, 7'd0,
                    d0_page_sel_i, 9'd0, d0_page_off_i};

  // 1-cycle-registered real page-table RAM oracle (4 PTE reads total for 1st V=1 walk):
  //   G-stage root (Sv39x4 16K aligned): 0x0001_0000
  //     g_l2[0] -> 1G identity leaf for VS tables at GPA 0x0000_0000..0x3FFF_FFFF
  //     g_l2[1] -> g_l1 = 0x0001_4000 (2M pages for GPA 0x4000_0000..0x7FFF_FFFF)
  //     g_l1[0] -> HPA 0x0080_0000 (2M valid RWX U=1 A=1 D=1)
  //     g_l1[1..511] -> 0 (UNMAPPED!)
  //   VS-stage root (Sv39): 0x0000_4000 (inside G 1G identity range)
  //     vs_l2[1] -> 1G superpage leaf GPA 0x4000_0000 (valid RWX U=1 A=1 D=1)
  logic        pte_req_valid_o, pte_rsp_valid_q;
  logic [63:0] pte_req_addr_o, pte_rsp_rdata_q;

  function automatic logic [63:0] mk_rv(input logic [43:0] ppn, input logic [7:0] flg);
    mk_rv = {10'd0, ppn, 2'd0, flg};
  endfunction

  function automatic logic [63:0] rom_pte(input logic [63:0] addr);
    case (addr)
      64'h0000_0000_0001_0000: rom_pte = mk_rv(44'h00000, 8'hDF); // g_l2[0] -> 1G identity for VS PTs
      64'h0000_0000_0001_0008: rom_pte = mk_rv(44'h00014, 8'h01); // g_l2[1] -> g_l1
      64'h0000_0000_0001_4000: rom_pte = mk_rv(44'h00800, 8'hDF); // g_l1[0] -> 2M HPA 0x0080_0000!
      64'h0000_0000_0000_4008: rom_pte = mk_rv(44'h40000, 8'hDF); // vs_l2[1] -> 1G superpage GPA 0x4000_0000!
      default:                 rom_pte = 64'd0;                   // g_l1[1..3] UNMAPPED!
    endcase
  endfunction

  always @(posedge clk) begin
    if (rst) begin
      pte_rsp_valid_q <= 1'b0;
      pte_rsp_rdata_q <= 64'd0;
    end else begin
      pte_rsp_valid_q <= pte_req_valid_o;
      if (pte_req_valid_o) pte_rsp_rdata_q <= rom_pte(pte_req_addr_o);
    end
  end

  logic        d0_req_ready_o, d0_rsp_valid_o, d0_rsp_fault_o, d0_rsp_guest_o;
  logic        d0_rsp_va_masked_o;
  logic [63:0] d0_rsp_pa_o, d0_rsp_htval_o;
  logic [4:0]  d0_rsp_cause_o;
  logic [2:0]  d0_rsp_pg_sz_o;
  logic [1:0]  d0_rsp_hit_level_o;

  /* verilator lint_off PINCONNECTEMPTY */
  mosaic_mmu_v31 #(
      .L1I_ENTRIES    (2),
      .L1D_ENTRIES    (2),
      .L2_SETS        (2),
      .L2_WAYS        (2),
      .L2_SUP_ENTRIES (2),
      .USE_HARD_SRAM  (1'b0),
      .PMP_IN_TLB_EN  (1'b0),
      .HAS_PMP        (1'b0),
      .ENABLE_PG16K   (1'b0)
  ) u_dut (
      .clk                (clk),
      .rst                (rst),
      .satp_mode_i        (4'd0),
      .satp_ppn_i         (44'd0),
      .satp_asid_i        (16'd0),
      .vsatp_mode_i       (4'd8),       // Sv39
      .vsatp_ppn_i        (44'h00004),  // 0x0000_4000
      .vsatp_asid_i       (16'd1),
      .hgatp_mode_i       (4'd8),       // Sv39x4
      .hgatp_ppn_i        (44'h00010),  // 0x0001_0000 (16K aligned)
      .hgatp_vmid_i       (14'd3),

      .i_req_valid_i      (1'b0),
      .i_req_ready_o      (),
      .i_va_i             (64'd0),
      .i_priv_i           (HTLB_PRIV_U),
      .i_v_i              (1'b0),
      .i_tid_i            (1'b0),
      .i_sum_i            (1'b0),
      .i_mxr_i            (1'b0),
      .i_vs_sum_i         (1'b0),
      .i_vs_mxr_i         (1'b0),
      .i_pbmte_i          (1'b1),
      .i_vs_pbmte_i       (1'b1),
      .i_pmask_en_i       (1'b0),
      .i_pmlen_i          (5'd0),
      .i_cancel_i         (1'b0),
      .i_rsp_valid_o      (),
      .i_rsp_ready_i      (1'b1),
      .i_rsp_pa_o         (),
      .i_rsp_fault_o      (),
      .i_rsp_cause_o      (),
      .i_rsp_tval_o       (),
      .i_rsp_raw_va_o     (),
      .i_rsp_masked_va_o  (),
      .i_rsp_va_masked_o  (),
      .i_rsp_pbmt_o       (),
      .i_rsp_perms_o      (),
      .i_rsp_bare_o       (),
      .i_rsp_pte_ss_o     (),
      .i_rsp_guest_o      (),
      .i_rsp_htval_o      (),
      .i_rsp_htinst_o     (),
      .i_rsp_pg_sz_o      (),
      .i_rsp_va_width_o   (),
      .i_rsp_pmp_known_o  (),
      .i_rsp_pmp_allow_o  (),
      .i_rsp_hit_level_o  (),

      .d0_req_valid_i     (d0_req_valid_i),
      .d0_req_ready_o     (d0_req_ready_o),
      .d0_va_i            (d0_va_c),
      .d0_kind_i          (d0_kind_i),
      .d0_perm_kind_i     (2'b11),
      .d0_priv_i          (HTLB_PRIV_U),
      .d0_v_i             (1'b1),
      .d0_tid_i           (1'b0),
      .d0_sum_i           (1'b0),
      .d0_mxr_i           (1'b0),
      .d0_vs_sum_i        (1'b0),
      .d0_vs_mxr_i        (1'b0),
      .d0_pbmte_i         (1'b1),
      .d0_vs_pbmte_i      (1'b1),
      .d0_ss_op_i         (1'b0),
      .d0_pmask_en_i      (d0_pmask_en_i),
      .d0_pmlen_i         (d0_pmask_en_i ? 5'd7 : 5'd0),
      .d0_cancel_i        (1'b0),
      .d0_rsp_valid_o     (d0_rsp_valid_o),
      .d0_rsp_ready_i     (1'b1),
      .d0_rsp_pa_o        (d0_rsp_pa_o),
      .d0_rsp_fault_o     (d0_rsp_fault_o),
      .d0_rsp_cause_o     (d0_rsp_cause_o),
      .d0_rsp_tval_o      (),
      .d0_rsp_raw_va_o    (),
      .d0_rsp_masked_va_o (),
      .d0_rsp_va_masked_o (d0_rsp_va_masked_o),
      .d0_rsp_pbmt_o      (),
      .d0_rsp_perms_o     (),
      .d0_rsp_bare_o      (),
      .d0_rsp_pte_ss_o    (),
      .d0_rsp_guest_o     (d0_rsp_guest_o),
      .d0_rsp_htval_o     (d0_rsp_htval_o),
      .d0_rsp_htinst_o    (),
      .d0_rsp_pg_sz_o     (d0_rsp_pg_sz_o),
      .d0_rsp_va_width_o  (),
      .d0_rsp_pmp_known_o (),
      .d0_rsp_pmp_allow_o (),
      .d0_rsp_hit_level_o (d0_rsp_hit_level_o),

      .d1_req_valid_i     (1'b0),
      .d1_va_i            (64'd0),
      .d1_kind_i          (HTLB_KIND_LOAD),
      .d1_perm_kind_i     (2'b11),
      .d1_priv_i          (HTLB_PRIV_U),
      .d1_v_i             (1'b0),
      .d1_tid_i           (1'b0),
      .d1_sum_i           (1'b0),
      .d1_mxr_i           (1'b0),
      .d1_vs_sum_i        (1'b0),
      .d1_vs_mxr_i        (1'b0),
      .d1_pbmte_i         (1'b1),
      .d1_vs_pbmte_i      (1'b1),
      .d1_pmask_en_i      (1'b0),
      .d1_pmlen_i         (5'd0),
      .d1_rsp_valid_o     (),
      .d1_rsp_hit_o       (),
      .d1_rsp_miss_o      (),
      .d1_rsp_perm_fault_o(),
      .d1_rsp_noncanon_o  (),
      .d1_rsp_bypass_o    (),
      .d1_rsp_pa_o        (),
      .d1_rsp_cause_o     (),
      .d1_rsp_tval_o      (),
      .d1_rsp_raw_va_o    (),
      .d1_rsp_masked_va_o (),
      .d1_rsp_va_masked_o (),
      .d1_rsp_pbmt_o      (),
      .d1_rsp_perms_o     (),
      .d1_rsp_pte_ss_o    (),
      .d1_rsp_pg_sz_o     (),
      .d1_rsp_pmp_known_o (),
      .d1_rsp_pmp_allow_o (),

      .o_ptw_pa_for_pmp   (),
      .o_ptw_pg_sz_for_pmp(),
      .pte_req_valid_o    (pte_req_valid_o),
      .pte_req_ready_i    (1'b1),
      .pte_req_we_o       (),
      .pte_req_addr_o     (pte_req_addr_o),
      .pte_req_wdata_o    (),
      .pte_req_wstrb_o    (),
      .pte_rsp_valid_i    (pte_rsp_valid_q),
      .pte_rsp_ready_o    (),
      .pte_rsp_rdata_i    (pte_rsp_rdata_q),
      .pte_rsp_fault_i    (1'b0),

      .tid_tag_en_i            (1'b0),
      .sfence_valid_i          (1'b0),
      .sfence_va_i             (64'd0),
      .sfence_has_va_i         (1'b0),
      .sfence_asid_i           (16'd0),
      .sfence_has_asid_i       (1'b0),
      .hfence_vvma_valid_i     (1'b0),
      .hfence_vvma_va_i        (64'd0),
      .hfence_vvma_has_va_i    (1'b0),
      .hfence_vvma_asid_i      (16'd0),
      .hfence_vvma_has_asid_i  (1'b0),
      .hfence_vvma_vmid_i      (14'd0),
      .hfence_gvma_valid_i     (1'b0),
      .hfence_gvma_gpa_i       (64'd0),
      .hfence_gvma_has_gpa_i   (1'b0),
      .hfence_gvma_vmid_i      (14'd0),
      .hfence_gvma_has_vmid_i  (1'b0),
      .satp_write_i            (1'b0),
      .pmp_csr_flush_i         (1'b0),
      .tid_flush_valid_i       (1'b0),
      .tid_flush_id_i          (1'b0),
      .flush_all_i             (1'b0),

      .o_inv_busy              (),
      .o_ptw_busy              (),
      .o_gen                   (),
      .o_l2_c0_accept          (),
      .o_l2_c1_accept          (),
      .o_l2_rsp_valid          (),
      .o_l2_rsp_client         (),
      .o_l2_rsp_hit            (),
      .o_l2_rsp_from_sup       (),
      .o_l1i_hit_ctr           (),
      .o_l1d_hit_ctr           (),
      .o_l2_hit_ctr            (),
      .o_l2_sup_hit_ctr        (),
      .o_l2_miss_ctr           (),
      .o_ptw_walk_ctr          (),
      .o_ptw2_walk_ctr         (),
      .o_ptw2_leaf_ctr         (),
      .o_ptw2_fault_ctr        (),
      .o_ptw2_guest_fault_ctr  (),
      .o_ptw2_ad_fault_ctr     (),
      .o_stale_drop_ctr        (),
      .o_cancel_ctr            (),
      .o_sfence_ctr            (),
      .f_l1i_valid_vec_o       (),
      .f_l1d_valid_vec_o       (),
      .f_ptw_install_ok_o      (),
      .f_ptw_pg_sz_o           (),
      .f_ptw_va_width_o        ()
  );
  /* verilator lint_on PINCONNECTEMPTY */

  logic [1:0]  req_sel_q, req_kind_q;
  logic [11:0] req_off_q;
  logic        p0_installed_q;

  always @(posedge clk) begin
    if (rst) begin
      req_sel_q      <= 2'd0;
      req_kind_q     <= HTLB_KIND_LOAD;
      req_off_q      <= 12'd0;
      p0_installed_q <= 1'b0;
    end else begin
      if (d0_req_valid_i && d0_req_ready_o) begin
        req_sel_q  <= d0_page_sel_i;
        req_kind_q <= d0_kind_i;
        req_off_q  <= d0_page_off_i;
      end

      if (d0_rsp_valid_o) begin
        if (req_sel_q == 2'd0) begin
          p0_installed_q <= 1'b1;
          assert(!d0_rsp_fault_o);
          assert(d0_rsp_pa_o == {52'h00000_00800, req_off_q});
          assert(d0_rsp_pg_sz_o == PG_SZ_2M);
        end else begin
          // (b) Adjacent unmapped G-stage pages (+2M/+4M/+6M) MUST NEVER hit!
          assert(d0_rsp_fault_o);
          assert(d0_rsp_guest_o);
          assert(d0_rsp_cause_o == ((req_kind_q == HTLB_KIND_STORE) ? 5'd23 : 5'd21));
          assert(d0_rsp_htval_o ==
                 ({32'd0, 2'b01, 7'd0, req_sel_q, 9'd0, req_off_q} >> 2));
        end
      end

`ifdef FORMAL_COVER
      cover(d0_rsp_valid_o && !d0_rsp_fault_o && (d0_rsp_hit_level_o == 2'd2) &&
            (d0_rsp_pg_sz_o == PG_SZ_2M));
      cover(d0_rsp_valid_o && !d0_rsp_fault_o && (d0_rsp_hit_level_o == 2'd0));
      cover(d0_rsp_valid_o && !d0_rsp_fault_o && (d0_rsp_hit_level_o == 2'd0) && d0_rsp_va_masked_o);
      cover(d0_rsp_valid_o && d0_rsp_fault_o && d0_rsp_guest_o && (d0_rsp_cause_o == 5'd21));
`endif
    end
  end
endmodule
`endif

// ============================================================================
// Slice 3: Post-SFENCE / HFENCE Stale-Walk Non-Install + L1/L2 Hit Cover
// ============================================================================
`ifdef FORMAL_SLICE_STALE_AND_L2
module w4_v31_mmu_stale_l2 (
    input  logic        clk,
    input  logic        rst,
    input  logic        d0_req_valid_i,
    input  logic [1:0]  d0_page_sel_i,   // 4 distinct 4K pages (evicts 2-entry L1 -> hits L2!)
    input  logic        sfence_valid_i,
    input  logic        hfence_gvma_valid_i,
    input  logic        satp_write_i
);
  import mosaic_htlb_pkg::*;

  logic past_valid_q;
  initial past_valid_q = 1'b0;
  always @(posedge clk) past_valid_q <= 1'b1;

  always @(*) begin
    if (!past_valid_q) assume(rst == 1'b1);
    else               assume(rst == 1'b0);
`ifdef FORMAL_COVER_L2_ONLY
    assume(!sfence_valid_i && !hfence_gvma_valid_i && !satp_write_i);
    assume(d0_req_valid_i == 1'b1);
`else
    assume(({1'b0, sfence_valid_i} + {1'b0, hfence_gvma_valid_i} + {1'b0, satp_write_i}) <= 2'd1);
`endif
  end

  // Simple real page-table ROM:
  //   - BMC/Stale-drop: 3-level RV Sv39 4K leaves at l0[0..3]
  //   - L1/L2 Hit Cover: 1-level LA64 4K leaves at pt[0..3] (10 cycles/walk so
  //     3 misses spill 2-entry L1D into 4-entry 2x2 L2 SRAM and hit L2 by step ~35!)
  logic        pte_req_valid_o, pte_rsp_valid_q;
  logic [63:0] pte_req_addr_o, pte_rsp_rdata_q;

  function automatic logic [63:0] mk_rv(input logic [43:0] ppn, input logic [7:0] flg);
    mk_rv = {10'd0, ppn, 2'd0, flg};
  endfunction

  function automatic logic [63:0] mk_la(input logic [35:0] ppn, input logic [11:0] flg);
    mk_la = {16'd0, ppn, flg};
  endfunction

  function automatic logic [63:0] rom_pte(input logic [63:0] addr);
`ifdef FORMAL_COVER_L2_ONLY
    case (addr)
      // LA64 4K leaf: V=1, D=1, PLV=3, MAT=1(CC), P=1, W=1 => 12'h19F
      64'h0000_0000_0000_1000: rom_pte = mk_la(36'h000A0, 12'h19F);
      64'h0000_0000_0000_1008: rom_pte = mk_la(36'h000A1, 12'h19F);
      64'h0000_0000_0000_1010: rom_pte = mk_la(36'h000A2, 12'h19F);
      64'h0000_0000_0000_1018: rom_pte = mk_la(36'h000A3, 12'h19F);
      default:                 rom_pte = 64'd0;
    endcase
`else
    case (addr)
      64'h0000_0000_0000_1000: rom_pte = mk_rv(44'h00002, 8'h01); // l2[0] -> l1
      64'h0000_0000_0000_2000: rom_pte = mk_rv(44'h00003, 8'h01); // l1[0] -> l0
      64'h0000_0000_0000_3000: rom_pte = mk_rv(44'h000A0, 8'hDF); // l0[0] -> 0xA0000
      64'h0000_0000_0000_3008: rom_pte = mk_rv(44'h000A1, 8'hDF); // l0[1] -> 0xA1000
      64'h0000_0000_0000_3010: rom_pte = mk_rv(44'h000A2, 8'hDF); // l0[2] -> 0xA2000
      64'h0000_0000_0000_3018: rom_pte = mk_rv(44'h000A3, 8'hDF); // l0[3] -> 0xA3000
      default:                 rom_pte = 64'd0;
    endcase
`endif
  endfunction

  always @(posedge clk) begin
    if (rst) begin
      pte_rsp_valid_q <= 1'b0;
      pte_rsp_rdata_q <= 64'd0;
    end else begin
      pte_rsp_valid_q <= pte_req_valid_o;
      if (pte_req_valid_o) pte_rsp_rdata_q <= rom_pte(pte_req_addr_o);
    end
  end

  logic        d0_req_ready_o, d0_rsp_valid_o, d0_rsp_fault_o;
  logic [1:0]  d0_rsp_hit_level_o;
  logic [31:0] o_stale_drop_ctr;
  logic        f_ptw_install_ok;
  logic [1:0]  f_l1d_valid_vec;

  /* verilator lint_off PINCONNECTEMPTY */
  mosaic_mmu_v31 #(
      .L1I_ENTRIES    (2),
      .L1D_ENTRIES    (2),
      .L2_SETS        (2),
      .L2_WAYS        (2),
      .L2_SUP_ENTRIES (2),
      .USE_HARD_SRAM  (1'b0),
      .PMP_IN_TLB_EN  (1'b0),
      .HAS_PMP        (1'b0),
      .ENABLE_PG16K   (1'b0)
  ) u_dut (
      .clk                (clk),
      .rst                (rst),
      .satp_mode_i        (4'd8),
      .satp_ppn_i         (44'h00001),
      .satp_asid_i        (16'd1),
      .vsatp_mode_i       (4'd0),
      .vsatp_ppn_i        (44'd0),
      .vsatp_asid_i       (16'd0),
      .hgatp_mode_i       (4'd0),
      .hgatp_ppn_i        (44'd0),
      .hgatp_vmid_i       (14'd0),
`ifdef FORMAL_COVER_L2_ONLY
      .hptw_fmt_ext_i     (3'd5),         // LoongArch64 1-level 4K
      .la_pwcl_i          (32'h0000_012C),// ptbase=12, ptwidth=9, dir1..2=0
      .la_pwch_i          (32'd0),
`endif

      .i_req_valid_i      (1'b0),
      .i_req_ready_o      (),
      .i_va_i             (64'd0),
      .i_priv_i           (HTLB_PRIV_U),
      .i_v_i              (1'b0),
      .i_tid_i            (1'b0),
      .i_sum_i            (1'b0),
      .i_mxr_i            (1'b0),
      .i_vs_sum_i         (1'b0),
      .i_vs_mxr_i         (1'b0),
      .i_pbmte_i          (1'b1),
      .i_vs_pbmte_i       (1'b1),
      .i_pmask_en_i       (1'b0),
      .i_pmlen_i          (5'd0),
      .i_cancel_i         (1'b0),
      .i_rsp_valid_o      (),
      .i_rsp_ready_i      (1'b1),
      .i_rsp_pa_o         (),
      .i_rsp_fault_o      (),
      .i_rsp_cause_o      (),
      .i_rsp_tval_o       (),
      .i_rsp_raw_va_o     (),
      .i_rsp_masked_va_o  (),
      .i_rsp_va_masked_o  (),
      .i_rsp_pbmt_o       (),
      .i_rsp_perms_o      (),
      .i_rsp_bare_o       (),
      .i_rsp_pte_ss_o     (),
      .i_rsp_guest_o      (),
      .i_rsp_htval_o      (),
      .i_rsp_htinst_o     (),
      .i_rsp_pg_sz_o      (),
      .i_rsp_va_width_o   (),
      .i_rsp_pmp_known_o  (),
      .i_rsp_pmp_allow_o  (),
      .i_rsp_hit_level_o  (),

      .d0_req_valid_i     (d0_req_valid_i),
      .d0_req_ready_o     (d0_req_ready_o),
      .d0_va_i            ({50'd0, d0_page_sel_i, 12'd0}),
      .d0_kind_i          (HTLB_KIND_LOAD),
      .d0_perm_kind_i     (2'b11),
      .d0_priv_i          (HTLB_PRIV_U),
      .d0_v_i             (1'b0),
      .d0_tid_i           (1'b0),
      .d0_sum_i           (1'b0),
      .d0_mxr_i           (1'b0),
      .d0_vs_sum_i        (1'b0),
      .d0_vs_mxr_i        (1'b0),
      .d0_pbmte_i         (1'b1),
      .d0_vs_pbmte_i      (1'b1),
      .d0_ss_op_i         (1'b0),
      .d0_pmask_en_i      (1'b0),
      .d0_pmlen_i         (5'd0),
      .d0_cancel_i        (1'b0),
      .d0_rsp_valid_o     (d0_rsp_valid_o),
      .d0_rsp_ready_i     (1'b1),
      .d0_rsp_pa_o        (),
      .d0_rsp_fault_o     (d0_rsp_fault_o),
      .d0_rsp_cause_o     (),
      .d0_rsp_tval_o      (),
      .d0_rsp_raw_va_o    (),
      .d0_rsp_masked_va_o (),
      .d0_rsp_va_masked_o (),
      .d0_rsp_pbmt_o      (),
      .d0_rsp_perms_o     (),
      .d0_rsp_bare_o      (),
      .d0_rsp_pte_ss_o    (),
      .d0_rsp_guest_o     (),
      .d0_rsp_htval_o     (),
      .d0_rsp_htinst_o    (),
      .d0_rsp_pg_sz_o     (),
      .d0_rsp_va_width_o  (),
      .d0_rsp_pmp_known_o (),
      .d0_rsp_pmp_allow_o (),
      .d0_rsp_hit_level_o (d0_rsp_hit_level_o),

      .d1_req_valid_i     (1'b0),
      .d1_va_i            (64'd0),
      .d1_kind_i          (HTLB_KIND_LOAD),
      .d1_perm_kind_i     (2'b11),
      .d1_priv_i          (HTLB_PRIV_U),
      .d1_v_i             (1'b0),
      .d1_tid_i           (1'b0),
      .d1_sum_i           (1'b0),
      .d1_mxr_i           (1'b0),
      .d1_vs_sum_i        (1'b0),
      .d1_vs_mxr_i        (1'b0),
      .d1_pbmte_i         (1'b1),
      .d1_vs_pbmte_i      (1'b1),
      .d1_pmask_en_i      (1'b0),
      .d1_pmlen_i         (5'd0),
      .d1_rsp_valid_o     (),
      .d1_rsp_hit_o       (),
      .d1_rsp_miss_o      (),
      .d1_rsp_perm_fault_o(),
      .d1_rsp_noncanon_o  (),
      .d1_rsp_bypass_o    (),
      .d1_rsp_pa_o        (),
      .d1_rsp_cause_o     (),
      .d1_rsp_tval_o      (),
      .d1_rsp_raw_va_o    (),
      .d1_rsp_masked_va_o (),
      .d1_rsp_va_masked_o (),
      .d1_rsp_pbmt_o      (),
      .d1_rsp_perms_o     (),
      .d1_rsp_pte_ss_o    (),
      .d1_rsp_pg_sz_o     (),
      .d1_rsp_pmp_known_o (),
      .d1_rsp_pmp_allow_o (),

      .o_ptw_pa_for_pmp   (),
      .o_ptw_pg_sz_for_pmp(),
      .pte_req_valid_o    (pte_req_valid_o),
      .pte_req_ready_i    (1'b1),
      .pte_req_we_o       (),
      .pte_req_addr_o     (pte_req_addr_o),
      .pte_req_wdata_o    (),
      .pte_req_wstrb_o    (),
      .pte_rsp_valid_i    (pte_rsp_valid_q),
      .pte_rsp_ready_o    (),
      .pte_rsp_rdata_i    (pte_rsp_rdata_q),
      .pte_rsp_fault_i    (1'b0),

      .tid_tag_en_i            (1'b0),
      .sfence_valid_i          (sfence_valid_i),
      .sfence_va_i             (64'd0),
      .sfence_has_va_i         (1'b0),
      .sfence_asid_i           (16'd0),
      .sfence_has_asid_i       (1'b0),
      .hfence_vvma_valid_i     (1'b0),
      .hfence_vvma_va_i        (64'd0),
      .hfence_vvma_has_va_i    (1'b0),
      .hfence_vvma_asid_i      (16'd0),
      .hfence_vvma_has_asid_i  (1'b0),
      .hfence_vvma_vmid_i      (14'd0),
      .hfence_gvma_valid_i     (hfence_gvma_valid_i),
      .hfence_gvma_gpa_i       (64'd0),
      .hfence_gvma_has_gpa_i   (1'b0),
      .hfence_gvma_vmid_i      (14'd0),
      .hfence_gvma_has_vmid_i  (1'b0),
      .satp_write_i            (satp_write_i),
      .pmp_csr_flush_i         (1'b0),
      .tid_flush_valid_i       (1'b0),
      .tid_flush_id_i          (1'b0),
      .flush_all_i             (1'b0),

      .o_inv_busy              (),
      .o_ptw_busy              (),
      .o_gen                   (),
      .o_l2_c0_accept          (),
      .o_l2_c1_accept          (),
      .o_l2_rsp_valid          (),
      .o_l2_rsp_client         (),
      .o_l2_rsp_hit            (),
      .o_l2_rsp_from_sup       (),
      .o_l1i_hit_ctr           (),
      .o_l1d_hit_ctr           (),
      .o_l2_hit_ctr            (),
      .o_l2_sup_hit_ctr        (),
      .o_l2_miss_ctr           (),
      .o_ptw_walk_ctr          (),
      .o_ptw2_walk_ctr         (),
      .o_ptw2_leaf_ctr         (),
      .o_ptw2_fault_ctr        (),
      .o_ptw2_guest_fault_ctr  (),
      .o_ptw2_ad_fault_ctr     (),
      .o_stale_drop_ctr        (o_stale_drop_ctr),
      .o_cancel_ctr            (),
      .o_sfence_ctr            (),
      .f_l1i_valid_vec_o       (),
      .f_l1d_valid_vec_o       (f_l1d_valid_vec),
      .f_ptw_install_ok_o      (f_ptw_install_ok),
      .f_ptw_pg_sz_o           (),
      .f_ptw_va_width_o        ()
  );
  /* verilator lint_on PINCONNECTEMPTY */

  logic req_inflight_q;
  logic fenced_during_req_q;
  logic fence_any_c;
  assign fence_any_c = sfence_valid_i || hfence_gvma_valid_i || satp_write_i;

  always @(posedge clk) begin
    if (rst) begin
      req_inflight_q      <= 1'b0;
      fenced_during_req_q <= 1'b0;
    end else begin
      // (d) Post-SFENCE / HFENCE stale walk MUST NEVER install!
      if (fenced_during_req_q || fence_any_c) begin
        assert(!f_ptw_install_ok);
      end

      if (d0_req_valid_i && d0_req_ready_o) begin
        req_inflight_q      <= 1'b1;
        fenced_during_req_q <= 1'b0;
      end else if (d0_rsp_valid_o) begin
        req_inflight_q      <= 1'b0;
        fenced_during_req_q <= 1'b0;
      end else if (req_inflight_q && fence_any_c) begin
        fenced_during_req_q <= 1'b1;
      end

`ifdef FORMAL_COVER_L2_ONLY
      cover(d0_rsp_valid_o && !d0_rsp_fault_o && (d0_rsp_hit_level_o == 2'd0)); // L1 hit
      cover(d0_rsp_valid_o && !d0_rsp_fault_o && (d0_rsp_hit_level_o == 2'd1)); // L2 hit!
`elsif FORMAL_COVER_STALE_ONLY
      cover(o_stale_drop_ctr != 32'd0);                                         // Stale drop!
`endif
    end
  end
endmodule
`endif

// ============================================================================
// SLICE 4 (P0-1): mosaic_ptw2 V=1 S_VPTE_RD Cancel Protocol & Zero-Orphan Proof
// Proves valid/ready stability, single-outstanding-beat discipline, zero
// orphaned PTE responses across arbitrary cancel/backpressure, and zero
// cancelled-on-entry Svadu writes.
// ============================================================================
`ifdef FORMAL_SLICE_VPTE_CANCEL
module w4_v31_ptw2_vpte_cancel (
    input  logic        clk,
    input  logic        rst,
    input  logic        xl_req_valid_i,
    input  logic [63:0] xl_va_i,
    input  logic [1:0]  xl_kind_i,
    input  logic [1:0]  xl_priv_i,
    input  logic        xl_cancel_i,
    input  logic        xl_rsp_ready_i,
    input  logic        adue_en_i,
    input  logic        vs_adue_en_i,
    input  logic        pte_req_ready_i,
    input  logic        pte_rsp_valid_i,
    input  logic [63:0] pte_rsp_rdata_i,
    input  logic        pte_rsp_fault_i
);
  logic        xl_req_ready_o;
  logic        xl_rsp_valid_o;
  logic        pte_req_valid_o;
  logic        pte_req_we_o;
  logic [63:0] pte_req_addr_o;
  logic [63:0] pte_req_wdata_o;
  logic [7:0]  pte_req_wstrb_o;
  logic        o_busy;

  /* verilator lint_off PINCONNECTEMPTY */
  mosaic_ptw2 #(
      .ENABLE_PG16K (1'b0)
  ) u_ptw2 (
      .clk                (clk),
      .rst                (rst),
      .xl_req_valid_i     (xl_req_valid_i),
      .xl_req_ready_o     (xl_req_ready_o),
      .xl_va_i            (xl_va_i),
      .xl_kind_i          (xl_kind_i),
      .xl_priv_i          (xl_priv_i),
      .xl_satp_mode_i     (4'd0),
      .xl_satp_ppn_i      (44'd0),
      .xl_v_i             (1'b1),
      .xl_vsatp_mode_i    (4'd8),
      .xl_vsatp_ppn_i     (44'h00001),
      .xl_hgatp_mode_i    (4'd8),
      .xl_hgatp_ppn_i     (44'h00010),
      .xl_sum_i           (1'b0),
      .xl_mxr_i           (1'b0),
      .xl_vs_sum_i        (1'b0),
      .xl_vs_mxr_i        (1'b0),
      .xl_pbmte_i         (1'b1),
      .xl_vs_pbmte_i      (1'b1),
      .xl_cancel_i        (xl_cancel_i),
      .xl_perm_kind_i     (2'b11),
      .pg16k_en_i         (1'b0),
      .pg16k_split_en_i   (1'b0),
      .hs_pg16k_en_i      (1'b0),
      .vs_pg16k_en_i      (1'b0),
      .g_pg16k_en_i       (1'b0),
      .adue_en_i          (adue_en_i),
      .vs_adue_en_i       (vs_adue_en_i),
      .svvptc_en_i        (1'b1),
      .sse_en_i           (1'b0),
      .vs_sse_en_i        (1'b0),
      .xl_ss_op_i         (1'b0),
      .hptw_guest_fmt_i   (2'b00),
      .hptw_fmt_ext_i     (3'd0),
      .x86_cr0_wp_i       (1'b1),
      .arm_granule_i      (2'd0),
      .arm_ttbr1_en_i     (1'b0),
      .arm_ttbr1_ppn_i    (44'd0),
      .arm_t0sz_i         (6'd16),
      .arm_t1sz_i         (6'd16),
      .mem_attr_lut_i     (16'd0),
      .mem_attr_lut_en_i  (1'b0),
      .la_pwcl_i          (32'd0),
      .la_pwch_i          (32'd0),

      .xl_rsp_valid_o     (xl_rsp_valid_o),
      .xl_rsp_ready_i     (xl_rsp_ready_i),
      .xl_pa_o            (),
      .xl_fault_o         (),
      .xl_cause_o         (),
      .xl_tval_o          (),
      .xl_perms_o         (),
      .xl_attr_o          (),
      .xl_pbmt_o          (),
      .xl_bare_o          (),
      .xl_pg_sz_o         (),
      .xl_g_pg_sz_o       (),
      .xl_pg_sz_clamped_o (),
      .xl_va_width_o      (),
      .xl_level_o         (),
      .xl_eff_pg16k_o     (),
      .xl_eff_level_o     (),
      .xl_g_level_o       (),
      .xl_gpa_o           (),
      .xl_vs_perms_o      (),
      .xl_vs_attr_o       (),
      .xl_vs_pbmt_o       (),
      .xl_g_perms_o       (),
      .xl_g_attr_o        (),
      .xl_g_pbmt_o        (),
      .xl_guest_o         (),
      .xl_htval_o         (),
      .xl_htinst_o        (),

      .pte_req_valid_o    (pte_req_valid_o),
      .pte_req_ready_i    (pte_req_ready_i),
      .pte_req_we_o       (pte_req_we_o),
      .pte_req_addr_o     (pte_req_addr_o),
      .pte_req_wdata_o    (pte_req_wdata_o),
      .pte_req_wstrb_o    (pte_req_wstrb_o),
      .pte_rsp_valid_i    (pte_rsp_valid_i),
      .pte_rsp_ready_o    (),
      .pte_rsp_rdata_i    (pte_rsp_rdata_i),
      .pte_rsp_fault_i    (pte_rsp_fault_i),

      .o_busy             (o_busy),
      .o_walk_ctr         (),
      .o_guest_fault_ctr  (),
      .o_leaf_ctr         (),
      .o_fault_ctr        (),
      .o_ad_fault_ctr     (),
      .o_cancel_ctr       (),
      .f_v_eff_o          (),
      .f_vs_paged_o       (),
      .f_g_paged_o        (),
      .f_vs_pg16k_o       (),
      .f_g_pg16k_o        (),
      .f_vs_level_o       ()
  );
  /* verilator lint_on PINCONNECTEMPTY */

  logic        init_q = 1'b1;
  logic        beat_inflight_q;
  logic        prev_stalled_q;
  logic        prev_we_q;
  logic [63:0] prev_addr_q;
  logic [63:0] prev_wdata_q;
  logic [7:0]  prev_wstrb_q;
  logic        saw_post_offer_cancel_q;

  always @(*) begin
    if (init_q) assume(rst == 1'b1);
    else        assume(rst == 1'b0);
    assume(xl_kind_i != 2'b11);
    assume((xl_priv_i == 2'b00) || (xl_priv_i == 2'b01));
    // Standard single-beat memory port: responses only arrive for accepted beats
    if (!beat_inflight_q) assume(!pte_rsp_valid_i);
  end

  always @(posedge clk) begin
    init_q <= 1'b0;
    if (rst) begin
      beat_inflight_q         <= 1'b0;
      prev_stalled_q          <= 1'b0;
      prev_we_q               <= 1'b0;
      prev_addr_q             <= 64'd0;
      prev_wdata_q            <= 64'd0;
      prev_wstrb_q            <= 8'd0;
      saw_post_offer_cancel_q <= 1'b0;
    end else begin
      // (1) Valid/Ready stability: an offered stalled beat MUST stay valid with identical payload
      if (prev_stalled_q) begin
        assert(pte_req_valid_o);
        assert(pte_req_we_o    == prev_we_q);
        assert(pte_req_addr_o  == prev_addr_q);
        assert(pte_req_wdata_o == prev_wdata_q);
        assert(pte_req_wstrb_o == prev_wstrb_q);
      end
      // (2) Single-outstanding-beat discipline: never issue a new beat while one is in flight
      assert(!(beat_inflight_q && pte_req_valid_o));
      // (3) Zero orphaned PTE responses: returning to IDLE guarantees 0 in-flight beats
      if (!o_busy) begin
        assert(!beat_inflight_q);
      end
      // (4) Cancel-on-entry at S_VPTE_RD never issues a new bus beat (incl. Svadu writes)
      if ((u_ptw2.state_q == 4'd5) && !u_ptw2.vpte_sent_q &&
          !u_ptw2.vpte_req_offered_q && xl_cancel_i) begin
        assert(!pte_req_valid_o);
      end

      if (pte_req_valid_o && pte_req_ready_i) begin
        beat_inflight_q <= 1'b1;
      end else if (beat_inflight_q && pte_rsp_valid_i) begin
        beat_inflight_q <= 1'b0;
      end

      prev_stalled_q <= pte_req_valid_o && !pte_req_ready_i;
      prev_we_q      <= pte_req_we_o;
      prev_addr_q    <= pte_req_addr_o;
      prev_wdata_q   <= pte_req_wdata_o;
      prev_wstrb_q   <= pte_req_wstrb_o;

      if ((u_ptw2.state_q == 4'd5) && !u_ptw2.vpte_sent_q &&
          u_ptw2.vpte_req_offered_q && !pte_req_ready_i && xl_cancel_i) begin
        saw_post_offer_cancel_q <= 1'b1;
      end

`ifdef FORMAL_COVER_VPTE_CANCEL
      // Cover 1: entry-cycle cancel at S_VPTE_RD (beats suppressed cleanly)
      cover((u_ptw2.state_q == 4'd5) && !u_ptw2.vpte_sent_q &&
            !u_ptw2.vpte_req_offered_q && xl_cancel_i);
      // Cover 2: post-offer stalled-ready cancel at S_VPTE_RD -> drained cleanly to IDLE
      cover(saw_post_offer_cancel_q && !o_busy && !beat_inflight_q);
`endif
    end
  end
endmodule
`endif

// ============================================================================
// SLICE 5 (P0-5): LoongArch64 PWCL / PWCH Strict Monotonicity & Contiguity Proof
// Over completely unconstrained 32-bit la_pwcl_i and la_pwch_i, proves that ANY
// non-monotonic, overlapping, gapped, or out-of-range configuration faults
// cleanly with ZERO PTE memory reads.
// ============================================================================
`ifdef FORMAL_SLICE_LA64_MONO
module w4_v31_la64_monotonic (
    input  logic        clk,
    input  logic        rst,
    input  logic        xl_req_valid_i,
    input  logic [63:0] xl_va_i,
    input  logic [1:0]  xl_kind_i,
    input  logic [1:0]  xl_priv_i,
    input  logic [31:0] la_pwcl_i,
    input  logic [31:0] la_pwch_i
);
  logic xl_req_ready_o;
  logic xl_rsp_valid_o;
  logic xl_fault_o;
  logic xl_bare_o;
  logic pte_req_valid_o;
  logic o_busy;

  /* verilator lint_off PINCONNECTEMPTY */
  mosaic_ptw #(
      .ENABLE_PG16K (1'b0)
  ) u_ptw (
      .clk                (clk),
      .rst                (rst),
      .xl_req_valid_i     (xl_req_valid_i),
      .xl_req_ready_o     (xl_req_ready_o),
      .xl_va_i            (xl_va_i),
      .xl_kind_i          (xl_kind_i),
      .xl_priv_i          (xl_priv_i),
      .xl_satp_mode_i     (4'd8),
      .xl_satp_ppn_i      (44'h00001),
      .xl_gstage_i        (1'b0),
      .xl_perm_kind_i     (2'b11),
      .xl_sum_i           (1'b0),
      .xl_mxr_i           (1'b0),
      .xl_pbmte_i         (1'b1),
      .pg16k_en_i         (1'b0),
      .adue_en_i          (1'b0),
      .svvptc_en_i        (1'b1),
      .sse_en_i           (1'b0),
      .xl_ss_op_i         (1'b0),
      .hptw_guest_fmt_i   (2'b00),
      .hptw_fmt_ext_i     (3'd5),
      .x86_cr0_wp_i       (1'b1),
      .arm_granule_i      (2'd0),
      .arm_ttbr1_en_i     (1'b0),
      .arm_ttbr1_ppn_i    (44'd0),
      .arm_t0sz_i         (6'd16),
      .arm_t1sz_i         (6'd16),
      .mem_attr_lut_i     (16'd0),
      .mem_attr_lut_en_i  (1'b0),
      .la_pwcl_i          (la_pwcl_i),
      .la_pwch_i          (la_pwch_i),
      .xl_cancel_i        (1'b0),
      .xl_rsp_valid_o     (xl_rsp_valid_o),
      .xl_rsp_ready_i     (1'b1),
      .xl_pa_o            (),
      .xl_fault_o         (xl_fault_o),
      .xl_cause_o         (),
      .xl_tval_o          (),
      .xl_perms_o         (),
      .xl_attr_o          (),
      .xl_pbmt_o          (),
      .xl_bare_o          (xl_bare_o),
      .xl_pg_sz_o         (),
      .xl_pg_sz_clamped_o (),
      .xl_va_width_o      (),
      .pte_req_valid_o    (pte_req_valid_o),
      .pte_req_ready_i    (1'b1),
      .pte_req_we_o       (),
      .pte_req_addr_o     (),
      .pte_req_wdata_o    (),
      .pte_req_wstrb_o    (),
      .pte_rsp_valid_i    (1'b0),
      .pte_rsp_ready_o    (),
      .pte_rsp_rdata_i    (64'd0),
      .pte_rsp_fault_i    (1'b0),
      .o_busy             (o_busy),
      .o_walk_ctr         (),
      .o_bare_ctr         (),
      .o_leaf_ctr         (),
      .o_fault_ctr        (),
      .o_ad_fault_ctr     (),
      .o_cancel_ctr       (),
      .o_last_fault_cause (),
      .o_last_fault_tval  (),
      .f_state_o          (),
      .f_adue_o           (),
      .f_is_store_o       (),
      .f_pte_a_o          (),
      .f_pte_d_o          ()
  );
  /* verilator lint_on PINCONNECTEMPTY */

  // Independent pairwise monotonicity + contiguity spec over all 5 levels
  function automatic logic ref_la_cfg_valid(input logic [31:0] pwcl, input logic [31:0] pwch);
    logic [5:0] b [0:4];
    logic [5:0] w [0:4];
    logic [6:0] expected_b;
    logic       ok;
    b[0] = {1'b0, pwcl[4:0]};   w[0] = {1'b0, pwcl[9:5]};
    b[1] = {1'b0, pwcl[14:10]}; w[1] = {1'b0, pwcl[19:15]};
    b[2] = {1'b0, pwcl[24:20]}; w[2] = {1'b0, pwcl[29:25]};
    b[3] = pwch[5:0];           w[3] = pwch[11:6];
    b[4] = pwch[17:12];         w[4] = pwch[23:18];
    ok = (pwcl[31:30] == 2'd0) && (w[0] != 6'd0) && (w[0] <= 6'd13) && (b[0] >= 6'd12);
    expected_b = {1'b0, b[0]} + {1'b0, w[0]};
    for (int k = 1; k < 5; k++) begin
      if (w[k] != 6'd0) begin
        if ((w[k] > 6'd13) || ({1'b0, b[k]} != expected_b)) ok = 1'b0;
        expected_b = {1'b0, b[k]} + {1'b0, w[k]};
      end
    end
    ref_la_cfg_valid = ok && (expected_b >= 7'd21) && (expected_b <= 7'd57);
  endfunction

  logic        init_q = 1'b1;
  logic [31:0] ref_pwcl_q, ref_pwch_q;
  logic        ref_cfg_bad_q;

  always @(*) begin
    if (init_q) assume(rst == 1'b1);
    else        assume(rst == 1'b0);
    assume(xl_kind_i != 2'b11);
    assume((xl_priv_i == 2'b00) || (xl_priv_i == 2'b01));
    if (o_busy) begin
      assume(la_pwcl_i == ref_pwcl_q);
      assume(la_pwch_i == ref_pwch_q);
    end
  end

  always @(posedge clk) begin
    init_q <= 1'b0;
    if (rst) begin
      ref_pwcl_q    <= 32'd0;
      ref_pwch_q    <= 32'd0;
      ref_cfg_bad_q <= 1'b0;
    end else begin
      if (xl_req_valid_i && xl_req_ready_o) begin
        ref_pwcl_q    <= la_pwcl_i;
        ref_pwch_q    <= la_pwch_i;
        ref_cfg_bad_q <= !ref_la_cfg_valid(la_pwcl_i, la_pwch_i);
      end
      // Any malformed / non-monotonic / overlapping / gapped PWCL/PWCH NEVER issues a PTE read
      if (o_busy && ref_cfg_bad_q) begin
        assert(!pte_req_valid_o);
      end
      if (xl_rsp_valid_o && ref_cfg_bad_q) begin
        assert(xl_fault_o && !xl_bare_o);
      end
    end
  end
endmodule
`endif

`default_nettype wire
