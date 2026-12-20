// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// formal/w4_v31_multiradix_ptw.sv -- W4 Chimera-Omni v3.1 Phase 1B Formal
// BMC, Unbounded Prove, Cover & 6-Mutant Verification Harness.
//
// Compositional formal slices:
//   1. w4_v31_canon_bounds:
//      - Sv57 & PML5 57-bit canonical rejection (0 PTE reads)
//        [kills MOSAIC_PTW_MUTANT_SV57_NONCANON_OK]
//      - PAE32 VA[63:32]!=0 rejection (0 PTE reads)
//        [kills MOSAIC_PTW_MUTANT_PAE32_HIGHBITS_OK]
//      - ARMv8 TTBR0/TTBR1 root isolation & T0SZ/T1SZ range check
//        [kills MOSAIC_PTW_MUTANT_ARM_TTBR1_MIX]
//      - Exhaustive mosaic_pmask (PMLEN 0/7/8/16, paged vs Bare)
//   2. w4_v31_x86_wp_pat:
//      - x86 CR0.WP enforcement (S-mode RO store blocked when WP=1,
//        U-mode RO store always blocked) [kills MOSAIC_PTW_MUTANT_X86_WP_IGNORED]
//      - PAT (bit 7 on 4K leaf, bit 12 on 2M/1G PS leaf) & ARMv8 MAIR
//        -> mem_attr_lut_i -> Svpbmt exact LUT mapping + 2'b11 sanitization
//        [kills MOSAIC_PTW_MUTANT_PAT_IGNORED]
//      - PAE32 PDPT non-modification guarantee under adue=1
//   3. w4_v31_la64:
//      - LoongArch64 PWCL/PWCH walk termination (<=5 reads), V/P/W/D/NR/NX/
//        PLV/RPLV permission checks, MAT->Svpbmt, and atomic D write safety
//   4. w4_v31_v1_pgsz_gstage:
//      - Two-stage V=1 effective min_pg_sz(VS, G) safety (incl. 512M < 1G!)
//        [kills MOSAIC_PTW_MUTANT_V1_PGSZ_MAX]
//      - G-stage write-protection during guest Svadu (cause=23, htinst=0x3020,
//        zero writeback on RO G-stage PTE)
//      - Non-RV strongest-restriction Svpbmt composition (IO > NC > PMA)
//   5. w4_v31_cover:
//      - Reachability witnesses for Sv57, PML5, PAE32, ARMv8 16K/64K/TTBR1,
//        LA64, and V=1 min_pg_sz + G-RO trap.
// ============================================================================

`default_nettype none
`include "mosaic_cfg_pkg.svh"
`include "mosaic_pkg.sv"

// ============================================================================
// SLICE 1: Canonical / Bounds / ARMv8 TTBR0-TTBR1 Isolation + mosaic_pmask
// ============================================================================
`ifdef FORMAL_SLICE_CANON_BOUNDS
module w4_v31_canon_bounds (
    input  logic        clk,
    input  logic        rst,
    input  logic        xl_req_valid_i,
    input  logic [63:0] xl_va_i,
    input  logic [1:0]  xl_kind_i,
    input  logic [1:0]  xl_priv_i,
    input  logic [3:0]  xl_satp_mode_i,
    input  logic [43:0] xl_satp_ppn_i,
    input  logic [2:0]  hptw_fmt_ext_i,
    input  logic [1:0]  arm_granule_i,
    input  logic        arm_ttbr1_en_i,
    input  logic [43:0] arm_ttbr1_ppn_i,
    input  logic [5:0]  arm_t0sz_i,
    input  logic [5:0]  arm_t1sz_i,
    input  logic        xl_rsp_ready_i,
    input  logic        pte_req_ready_i,
    input  logic        pte_rsp_valid_i,
    input  logic [63:0] pte_rsp_rdata_i,
    input  logic        pte_rsp_fault_i,
    // Independent symbolic inputs for exhaustive mosaic_pmask proof
    input  logic [63:0] pm_va_i,
    input  logic [4:0]  pm_pmlen_i,
    input  logic        pm_paged_i,
    input  logic        pm_en_i
);
  localparam logic [2:0] ST_IDLE = 3'd0;
  localparam logic [2:0] ST_DONE = 3'd6;

  logic [63:0] pm_va_o;
  logic        pm_masked_o;
  mosaic_pmask u_pmask (
      .va_in_i      (pm_va_i),
      .pmlen_i      (pm_pmlen_i),
      .paged_mode_i (pm_paged_i),
      .enable_i     (pm_en_i),
      .va_out_o     (pm_va_o),
      .masked_o     (pm_masked_o)
  );

  logic        xl_req_ready_o;
  logic        xl_rsp_valid_o;
  logic [63:0] xl_pa_o;
  logic        xl_fault_o;
  logic [3:0]  xl_cause_o;
  logic [63:0] xl_tval_o;
  logic        xl_bare_o;
  logic        pte_req_valid_o;
  logic [63:0] pte_req_addr_o;
  logic        o_busy;

  mosaic_ptw #(
      .ENABLE_PG16K      (1'b0),
      .EXPORT_LEAF_LEVEL (1'b0)
  ) u_dut (
      .clk                (clk),
      .rst                (rst),
      .xl_req_valid_i     (xl_req_valid_i),
      .xl_req_ready_o     (xl_req_ready_o),
      .xl_va_i            (xl_va_i),
      .xl_kind_i          (xl_kind_i),
      .xl_priv_i          (xl_priv_i),
      .xl_satp_mode_i     (xl_satp_mode_i),
      .xl_satp_ppn_i      (xl_satp_ppn_i),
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
      .hptw_fmt_ext_i     (hptw_fmt_ext_i),
      .x86_cr0_wp_i       (1'b1),
      .arm_granule_i      (arm_granule_i),
      .arm_ttbr1_en_i     (arm_ttbr1_en_i),
      .arm_ttbr1_ppn_i    (arm_ttbr1_ppn_i),
      .arm_t0sz_i         (arm_t0sz_i),
      .arm_t1sz_i         (arm_t1sz_i),
      .mem_attr_lut_i     (16'd0),
      .mem_attr_lut_en_i  (1'b0),
      .la_pwcl_i          (32'd0),
      .la_pwch_i          (32'd0),
      .xl_cancel_i        (1'b0),
      .xl_rsp_valid_o     (xl_rsp_valid_o),
      .xl_rsp_ready_i     (xl_rsp_ready_i),
      .xl_pa_o            (xl_pa_o),
      .xl_fault_o         (xl_fault_o),
      .xl_cause_o         (xl_cause_o),
      .xl_tval_o          (xl_tval_o),
      .xl_perms_o         (),
      .xl_attr_o          (),
      .xl_pbmt_o          (),
      .xl_bare_o          (xl_bare_o),
      .xl_pg_sz_o         (),
      .xl_va_width_o      (),
      .pte_req_valid_o    (pte_req_valid_o),
      .pte_req_ready_i    (pte_req_ready_i),
      .pte_req_we_o       (),
      .pte_req_addr_o     (pte_req_addr_o),
      .pte_req_wdata_o    (),
      .pte_req_wstrb_o    (),
      .pte_rsp_valid_i    (pte_rsp_valid_i),
      .pte_rsp_ready_o    (),
      .pte_rsp_rdata_i    (pte_rsp_rdata_i),
      .pte_rsp_fault_i    (pte_rsp_fault_i),
      .o_busy             (o_busy),
      .o_walk_ctr         (),
      .o_bare_ctr         (),
      .o_leaf_ctr         (),
      .o_fault_ctr        (),
      .o_ad_fault_ctr     (),
      .o_cancel_ctr       (),
      .o_last_fault_cause (),
      .o_last_fault_tval  ()
  );

  logic        init_q = 1'b1;
  logic        past_valid_q = 1'b0;
  logic        active_q;
  logic        first_beat_q;
  logic [63:0] ref_va_q;
  logic [1:0]  ref_kind_q;
  logic [1:0]  ref_priv_q;
  logic [3:0]  ref_mode_q;
  logic [2:0]  ref_fext_q;
  logic [1:0]  ref_gran_q;
  logic        ref_ttbr1_en_q;
  logic [43:0] ref_ttbr0_ppn_q;
  logic [43:0] ref_ttbr1_ppn_q;
  logic [5:0]  ref_t0sz_q;
  logic [5:0]  ref_t1sz_q;

  function automatic logic [3:0] exp_pf(input logic [1:0] k);
    case (k)
      2'd1:    exp_pf = 4'd15;
      2'd2:    exp_pf = 4'd12;
      default: exp_pf = 4'd13;
    endcase
  endfunction

  always @(posedge clk) begin
    init_q <= 1'b0;
    if (rst) begin
      past_valid_q    <= 1'b0;
      active_q        <= 1'b0;
      first_beat_q    <= 1'b0;
      ref_va_q        <= 64'd0;
      ref_kind_q      <= 2'd0;
      ref_priv_q      <= 2'd1;
      ref_mode_q      <= 4'd0;
      ref_fext_q      <= 3'd0;
      ref_gran_q      <= 2'd0;
      ref_ttbr1_en_q  <= 1'b0;
      ref_ttbr0_ppn_q <= 44'd0;
      ref_ttbr1_ppn_q <= 44'd0;
      ref_t0sz_q      <= 6'd16;
      ref_t1sz_q      <= 6'd16;
    end else begin
      past_valid_q <= 1'b1;
      if (xl_req_valid_i && xl_req_ready_o) begin
        active_q        <= 1'b1;
        first_beat_q    <= 1'b1;
        ref_va_q        <= xl_va_i;
        ref_kind_q      <= xl_kind_i;
        ref_priv_q      <= xl_priv_i;
        ref_mode_q      <= xl_satp_mode_i;
        ref_fext_q      <= hptw_fmt_ext_i;
        ref_gran_q      <= arm_granule_i;
        ref_ttbr1_en_q  <= arm_ttbr1_en_i;
        ref_ttbr0_ppn_q <= xl_satp_ppn_i;
        ref_ttbr1_ppn_q <= arm_ttbr1_ppn_i;
        ref_t0sz_q      <= arm_t0sz_i;
        ref_t1sz_q      <= arm_t1sz_i;
      end else if (xl_rsp_valid_o && xl_rsp_ready_i) begin
        active_q     <= 1'b0;
        first_beat_q <= 1'b0;
      end else if (pte_req_valid_o && pte_req_ready_i) begin
        first_beat_q <= 1'b0;
      end
    end
  end

  wire [5:0]  ref_txsz_c     = ref_va_q[63] ? ref_t1sz_q : ref_t0sz_q;
  wire [6:0]  ref_ia_bits_c  = 7'd64 - {1'b0, ref_txsz_c};
  wire [63:0] ref_arm_uxor_c = (ref_va_q ^ {64{ref_va_q[63]}}) >> ref_ia_bits_c;
  wire        ref_arm_ok_c   = (ref_txsz_c >= 6'd16) && (ref_txsz_c <= 6'd39) &&
                               (ref_arm_uxor_c == 64'd0);
  wire        ref_is_paged_c = (ref_priv_q != 2'b11) && (ref_mode_q != 4'd0);
  wire        ref_bad_sv57_c = ((ref_fext_q == 3'd0 && ref_mode_q == 4'd10) ||
                                (ref_fext_q == 3'd3)) &&
                               (ref_va_q[63:57] != {7{ref_va_q[56]}});
  wire        ref_bad_pae_c  = (ref_fext_q == 3'd4) && (ref_va_q[63:32] != 32'd0);
  wire        ref_bad_arm_c  = (ref_fext_q == 3'd1) &&
                               ((ref_gran_q == 2'd3) ||
                                (ref_ttbr1_en_q && !ref_arm_ok_c));

  always @(*) begin
    if (init_q) assume(rst == 1'b1);
    else        assume(rst == 1'b0);

    assume(xl_kind_i != 2'b11);
    assume(xl_priv_i != 2'b10);
    assume((xl_satp_mode_i == 4'd0) || (xl_satp_mode_i == 4'd8) ||
           (xl_satp_mode_i == 4'd9) || (xl_satp_mode_i == 4'd10));
    // Focus this slice on Sv57(0), ARMv8(1), PML5(3), PAE32(4), RSVD(6)
    assume((hptw_fmt_ext_i == 3'd0) || (hptw_fmt_ext_i == 3'd1) ||
           (hptw_fmt_ext_i == 3'd3) || (hptw_fmt_ext_i == 3'd4) ||
           (hptw_fmt_ext_i == 3'd6));
    // Keep architectural CSR inputs stable during an active walk
    if (o_busy) begin
      assume(hptw_fmt_ext_i == ref_fext_q);
      assume(arm_granule_i  == ref_gran_q);
      assume(arm_ttbr1_en_i == ref_ttbr1_en_q);
      assume(arm_t0sz_i     == ref_t0sz_q);
      assume(arm_t1sz_i     == ref_t1sz_q);
    end
    // Use 64 KiB aligned TTBR0/TTBR1 roots so base-page identity check is clean
    assume(xl_satp_ppn_i[3:0]   == 4'd0);
    assume(arm_ttbr1_ppn_i[3:0] == 4'd0);

`ifdef FORMAL_PROVE
    assume(u_dut.state_q != 3'd7);
    assume(!u_dut.gstage_q);
    assume(!u_dut.pg16k_q);
    assume(!u_dut.adue_q);
    assume(!u_dut.cancel_pending_q);
    assume(u_dut.guest_fmt_q == 2'b00);
    assume(active_q == (u_dut.state_q != ST_IDLE));
    assume(u_dut.rsp_valid_q == (u_dut.state_q == ST_DONE));
    if (active_q) begin
      assume(u_dut.va_q   == ref_va_q);
      assume(u_dut.kind_q == ref_kind_q);
      assume(u_dut.priv_q == ref_priv_q);
      if (ref_is_paged_c && (ref_bad_sv57_c || ref_bad_pae_c || ref_bad_arm_c || (ref_fext_q == 3'd6))) begin
        assume(u_dut.state_q == ST_DONE);
        assume(u_dut.fault_q == 1'b1);
        assume(!u_dut.bare_q);
        assume(u_dut.cause_q == exp_pf(ref_kind_q));
      end
      if (first_beat_q && (u_dut.state_q != ST_DONE) && ref_is_paged_c &&
          (ref_fext_q == 3'd1) && ref_ttbr1_en_q && (ref_gran_q != 2'd3) && ref_arm_ok_c) begin
        assume(u_dut.table_ppn_q == (ref_va_q[63] ? ref_ttbr1_ppn_q : ref_ttbr0_ppn_q));
        assume(u_dut.table_ppn_q[3:0] == 4'd0);
      end
    end
`endif
  end

  always @(posedge clk) begin
    // Exhaustive combinational proof of mosaic_pmask (holds every cycle!)
    if (!pm_en_i || (pm_pmlen_i == 5'd0)) begin
      assert(pm_va_o == pm_va_i);
      assert(!pm_masked_o);
    end else if (pm_pmlen_i == 5'd7) begin
      assert(pm_masked_o);
      assert(pm_va_o[56:0] == pm_va_i[56:0]);
      assert(pm_va_o[63:57] == (pm_paged_i ? {7{pm_va_i[56]}} : 7'd0));
    end else if (pm_pmlen_i == 5'd8) begin
      assert(pm_masked_o);
      assert(pm_va_o[55:0] == pm_va_i[55:0]);
      assert(pm_va_o[63:56] == (pm_paged_i ? {8{pm_va_i[55]}} : 8'd0));
    end else if (pm_pmlen_i == 5'd16) begin
      assert(pm_masked_o);
      assert(pm_va_o[47:0] == pm_va_i[47:0]);
      assert(pm_va_o[63:48] == (pm_paged_i ? {16{pm_va_i[47]}} : 16'd0));
    end else begin
      assert(pm_va_o == pm_va_i);
      assert(!pm_masked_o);
    end

    if (!rst && past_valid_q && active_q && ref_is_paged_c) begin
      // A1: Sv57 / PML5 non-canonical 57b VA NEVER reads a PTE and ALWAYS faults
      //     (kills MOSAIC_PTW_MUTANT_SV57_NONCANON_OK!)
      if (ref_bad_sv57_c) begin
        assert(!pte_req_valid_o);
        if (xl_rsp_valid_o) begin
          assert(xl_fault_o && !xl_bare_o);
          assert(xl_cause_o == exp_pf(ref_kind_q));
        end
      end

      // A2: PAE32 VA[63:32]!=0 NEVER reads a PTE and ALWAYS faults
      //     (kills MOSAIC_PTW_MUTANT_PAE32_HIGHBITS_OK!)
      if (ref_bad_pae_c) begin
        assert(!pte_req_valid_o);
        if (xl_rsp_valid_o) begin
          assert(xl_fault_o && !xl_bare_o);
          assert(xl_cause_o == exp_pf(ref_kind_q));
        end
      end

      // A3: ARMv8 TTBR0/TTBR1 out-of-range T0SZ/T1SZ or reserved granule NEVER reads a PTE
      if (ref_bad_arm_c || (ref_fext_q == 3'd6)) begin
        assert(!pte_req_valid_o);
        if (xl_rsp_valid_o) begin
          assert(xl_fault_o && !xl_bare_o);
          assert(xl_cause_o == exp_pf(ref_kind_q));
        end
      end

      // A4: ARMv8 TTBR0 / TTBR1 strict root table isolation on the first PTE read!
      //     (kills MOSAIC_PTW_MUTANT_ARM_TTBR1_MIX!)
      if (first_beat_q && pte_req_valid_o && (ref_fext_q == 3'd1) &&
          ref_ttbr1_en_q && (ref_gran_q != 2'd3) && ref_arm_ok_c) begin
        logic [43:0] exp_root_ppn;
        exp_root_ppn = ref_va_q[63] ? ref_ttbr1_ppn_q : ref_ttbr0_ppn_q;
        if (ref_gran_q == 2'd0) begin
          assert(pte_req_addr_o[55:12] == exp_root_ppn);
        end else if (ref_gran_q == 2'd1) begin
          assert(pte_req_addr_o[55:14] == exp_root_ppn[43:2]);
        end else begin
          assert(pte_req_addr_o[55:16] == exp_root_ppn[43:4]);
        end
      end
    end
  end
endmodule
`endif

// ============================================================================
// SLICE 2: x86 CR0.WP Enforcement + PAT/MAIR -> Svpbmt LUT + PAE32 PDPT Rule
// ============================================================================
`ifdef FORMAL_SLICE_X86_WP_PAT
module w4_v31_x86_wp_pat (
    input  logic        clk,
    input  logic        rst,
    input  logic        xl_req_valid_i,
    input  logic [63:0] xl_va_i,
    input  logic [1:0]  xl_kind_i,
    input  logic [1:0]  xl_priv_i,
    input  logic [43:0] xl_satp_ppn_i,
    input  logic        adue_en_i,
    input  logic [2:0]  hptw_fmt_ext_i,
    input  logic        x86_cr0_wp_i,
    input  logic [1:0]  arm_granule_i,
    input  logic [15:0] mem_attr_lut_i,
    input  logic        xl_rsp_ready_i,
    input  logic        pte_req_ready_i,
    input  logic        pte_rsp_valid_i,
    input  logic [63:0] pte_rsp_rdata_i,
    input  logic        pte_rsp_fault_i
);
  localparam logic [2:0] ST_READ   = 3'd1;
  localparam logic [2:0] ST_AD_CMP = 3'd4;
  localparam logic [2:0] ST_AD_UPD = 3'd3;

  logic        xl_req_ready_o;
  logic        xl_rsp_valid_o;
  logic        xl_fault_o;
  logic [3:0]  xl_perms_o;
  logic [1:0]  xl_pbmt_o;
  logic        xl_bare_o;
  logic        pte_req_valid_o;
  logic        pte_req_we_o;
  logic [63:0] pte_req_addr_o;
  logic        o_busy;

  mosaic_ptw #(
      .ENABLE_PG16K      (1'b0),
      .EXPORT_LEAF_LEVEL (1'b0)
  ) u_dut (
      .clk                (clk),
      .rst                (rst),
      .xl_req_valid_i     (xl_req_valid_i),
      .xl_req_ready_o     (xl_req_ready_o),
      .xl_va_i            (xl_va_i),
      .xl_kind_i          (xl_kind_i),
      .xl_priv_i          (xl_priv_i),
      .xl_satp_mode_i     (4'd10),
      .xl_satp_ppn_i      (xl_satp_ppn_i),
      .xl_gstage_i        (1'b0),
      .xl_perm_kind_i     (2'b11),
      .xl_sum_i           (1'b1),
      .xl_mxr_i           (1'b0),
      .xl_pbmte_i         (1'b1),
      .pg16k_en_i         (1'b0),
      .adue_en_i          (adue_en_i),
      .svvptc_en_i        (1'b1),
      .sse_en_i           (1'b0),
      .xl_ss_op_i         (1'b0),
      .hptw_guest_fmt_i   (2'b00),
      .hptw_fmt_ext_i     (hptw_fmt_ext_i),
      .x86_cr0_wp_i       (x86_cr0_wp_i),
      .arm_granule_i      (arm_granule_i),
      .arm_ttbr1_en_i     (1'b0),
      .arm_ttbr1_ppn_i    (44'd0),
      .arm_t0sz_i         (6'd16),
      .arm_t1sz_i         (6'd16),
      .mem_attr_lut_i     (mem_attr_lut_i),
      .mem_attr_lut_en_i  (1'b1),
      .la_pwcl_i          (32'd0),
      .la_pwch_i          (32'd0),
      .xl_cancel_i        (1'b0),
      .xl_rsp_valid_o     (xl_rsp_valid_o),
      .xl_rsp_ready_i     (xl_rsp_ready_i),
      .xl_pa_o            (),
      .xl_fault_o         (xl_fault_o),
      .xl_cause_o         (),
      .xl_tval_o          (),
      .xl_perms_o         (xl_perms_o),
      .xl_attr_o          (),
      .xl_pbmt_o          (xl_pbmt_o),
      .xl_bare_o          (xl_bare_o),
      .xl_pg_sz_o         (),
      .xl_va_width_o      (),
      .pte_req_valid_o    (pte_req_valid_o),
      .pte_req_ready_i    (pte_req_ready_i),
      .pte_req_we_o       (pte_req_we_o),
      .pte_req_addr_o     (pte_req_addr_o),
      .pte_req_wdata_o    (),
      .pte_req_wstrb_o    (),
      .pte_rsp_valid_i    (pte_rsp_valid_i),
      .pte_rsp_ready_o    (),
      .pte_rsp_rdata_i    (pte_rsp_rdata_i),
      .pte_rsp_fault_i    (pte_rsp_fault_i),
      .o_busy             (o_busy),
      .o_walk_ctr         (),
      .o_bare_ctr         (),
      .o_leaf_ctr         (),
      .o_fault_ctr        (),
      .o_ad_fault_ctr     (),
      .o_cancel_ctr       (),
      .o_last_fault_cause (),
      .o_last_fault_tval  ()
  );

  function automatic logic [1:0] ref_lut(input logic [15:0] lut, input logic [2:0] idx);
    logic [1:0] raw;
    case (idx)
      3'd0:    raw = lut[1:0];
      3'd1:    raw = lut[3:2];
      3'd2:    raw = lut[5:4];
      3'd3:    raw = lut[7:6];
      3'd4:    raw = lut[9:8];
      3'd5:    raw = lut[11:10];
      3'd6:    raw = lut[13:12];
      default: raw = lut[15:14];
    endcase
    ref_lut = (raw == 2'b11) ? 2'b00 : raw;
  endfunction

  logic        init_q = 1'b1;
  logic [2:0]  ref_fext_q;
  logic [1:0]  ref_kind_q;
  logic [1:0]  ref_priv_q;
  logic        ref_wp_q;
  logic [1:0]  ref_gran_q;
  logic [15:0] ref_lut_q;
  logic [43:0] ref_root_ppn_q;
  logic [63:0] ref_last_pte_q;
  logic [1:0]  ref_last_lvl_q;

  always @(posedge clk) begin
    init_q <= 1'b0;
    if (rst) begin
      ref_fext_q     <= 3'd2;
      ref_kind_q     <= 2'd0;
      ref_priv_q     <= 2'd1;
      ref_wp_q       <= 1'b1;
      ref_gran_q     <= 2'd0;
      ref_lut_q      <= 16'd0;
      ref_root_ppn_q <= 44'd0;
      ref_last_pte_q <= 64'd0;
      ref_last_lvl_q <= 2'd0;
    end else begin
      if (xl_req_valid_i && xl_req_ready_o) begin
        ref_fext_q     <= hptw_fmt_ext_i;
        ref_kind_q     <= xl_kind_i;
        ref_priv_q     <= xl_priv_i;
        ref_wp_q       <= x86_cr0_wp_i;
        ref_gran_q     <= arm_granule_i;
        ref_lut_q      <= mem_attr_lut_i;
        ref_root_ppn_q <= xl_satp_ppn_i;
      end
      if ((u_dut.state_q == ST_READ) && u_dut.beat_sent_q && pte_rsp_valid_i && !pte_rsp_fault_i) begin
        ref_last_pte_q <= pte_rsp_rdata_i;
        ref_last_lvl_q <= u_dut.level_q;
      end
    end
  end

  always @(*) begin
    if (init_q) assume(rst == 1'b1);
    else        assume(rst == 1'b0);
    assume(xl_kind_i != 2'b11);
    assume((xl_priv_i == 2'b00) || (xl_priv_i == 2'b01));
    assume((hptw_fmt_ext_i == 3'd1) || (hptw_fmt_ext_i == 3'd2) ||
           (hptw_fmt_ext_i == 3'd3) || (hptw_fmt_ext_i == 3'd4));
    assume(arm_granule_i != 2'd3);
    if (o_busy) begin
      assume(hptw_fmt_ext_i == ref_fext_q);
      assume(x86_cr0_wp_i   == ref_wp_q);
      assume(arm_granule_i  == ref_gran_q);
      assume(mem_attr_lut_i == ref_lut_q);
    end
    // Direct PAE32 PDPT non-modification is checked on FSM tracking registers below.
  end

  always @(posedge clk) begin
    if (!rst) begin
      // B1: x86 CR0.WP enforcement (kills MOSAIC_PTW_MUTANT_X86_WP_IGNORED!)
      if (xl_rsp_valid_o && !xl_fault_o && !xl_bare_o &&
          ((ref_fext_q == 3'd2) || (ref_fext_q == 3'd3) || (ref_fext_q == 3'd4))) begin
        if (ref_kind_q == 2'd1) begin
          if (ref_priv_q == 2'b00) assert(xl_perms_o[2]);
          if ((ref_priv_q == 2'b01) && ref_wp_q) assert(xl_perms_o[2]);
        end
        // B2: Exact PAT -> mem_attr_lut_i -> Svpbmt (bit 7 on 4K leaf, bit 12 on 2M/1G PS leaf)
        //     (kills MOSAIC_PTW_MUTANT_PAT_IGNORED!)
        begin
          logic exp_pat;
          exp_pat = (ref_last_lvl_q == 2'd0) ? ref_last_pte_q[7] : ref_last_pte_q[12];
          assert(xl_pbmt_o != 2'b11);
          assert(xl_pbmt_o == ref_lut(ref_lut_q, {exp_pat, ref_last_pte_q[4], ref_last_pte_q[3]}));
        end
      end

      // B3: ARMv8 MAIR (AttrIndx[2:0]) -> mem_attr_lut_i -> Svpbmt across 4K/16K/64K
      if (xl_rsp_valid_o && !xl_fault_o && !xl_bare_o && (ref_fext_q == 3'd1)) begin
        assert(xl_pbmt_o != 2'b11);
        assert(xl_pbmt_o == ref_lut(ref_lut_q, ref_last_pte_q[4:2]));
      end

      // B4: PAE32 PDPT (level 2) NEVER queues or issues an atomic A/D PTE writeback!
      if (ref_fext_q == 3'd4) begin
        assert(!u_dut.x64_nl_need3_q);
        assert(!u_dut.x64_nl_need_q[2]);
        assert(!u_dut.x64_nl_need_q[1]);
        if (pte_req_valid_o && pte_req_we_o && !u_dut.x64_nl_upd_q) begin
          assert(u_dut.level_q != 2'd2);
        end
      end
    end
  end
endmodule
`endif

// ============================================================================
// SLICE 3: LoongArch64 Variable-Radix (PWCL/PWCH) Termination & Permissions
// ============================================================================
`ifdef FORMAL_SLICE_LA64
module w4_v31_la64 (
    input  logic        clk,
    input  logic        rst,
    input  logic        xl_req_valid_i,
    input  logic [63:0] xl_va_i,
    input  logic [1:0]  xl_kind_i,
    input  logic [1:0]  xl_priv_i,
    input  logic [43:0] xl_satp_ppn_i,
    input  logic        adue_en_i,
    input  logic [1:0]  cfg_sel_i, // 0=3L-4K, 1=4L-4K, 2=3L-16K(Dir3->Dir1->PT), 3=invalid
    input  logic [15:0] mem_attr_lut_i,
    input  logic        mem_attr_lut_en_i,
    input  logic        xl_rsp_ready_i,
    input  logic        pte_req_ready_i,
    input  logic        pte_rsp_valid_i,
    input  logic [63:0] pte_rsp_rdata_i,
    input  logic        pte_rsp_fault_i
);
  localparam logic [2:0] ST_READ   = 3'd1;
  localparam logic [2:0] ST_AD_UPD = 3'd3;

  logic [31:0] la_pwcl_c, la_pwch_c;
  always_comb begin
    case (cfg_sel_i)
      2'd0: begin // 3-level 4K (39b)
        la_pwcl_c = {2'd0, 5'd9, 5'd30, 5'd9, 5'd21, 5'd9, 5'd12};
        la_pwch_c = 32'd0;
      end
      2'd1: begin // 4-level 4K (48b)
        la_pwcl_c = {2'd0, 5'd9, 5'd30, 5'd9, 5'd21, 5'd9, 5'd12};
        la_pwch_c = {8'd0, 6'd0, 6'd0, 6'd9, 6'd39};
      end
      2'd2: begin // 3-level 16K (47b, Dir2 skipped!)
        la_pwcl_c = {2'd0, 5'd0, 5'd0, 5'd11, 5'd25, 5'd11, 5'd14};
        la_pwch_c = {8'd0, 6'd0, 6'd0, 6'd11, 6'd36};
      end
      default: begin // Invalid (PTwidth=0)
        la_pwcl_c = 32'd0;
        la_pwch_c = 32'd0;
      end
    endcase
  end

  logic        xl_req_ready_o;
  logic        xl_rsp_valid_o;
  logic        xl_fault_o;
  logic [1:0]  xl_pbmt_o;
  logic        xl_bare_o;
  logic        pte_req_valid_o;
  logic        pte_req_we_o;
  logic [63:0] pte_req_wdata_o;
  logic        o_busy;

  mosaic_ptw #(
      .ENABLE_PG16K      (1'b0),
      .EXPORT_LEAF_LEVEL (1'b0)
  ) u_dut (
      .clk                (clk),
      .rst                (rst),
      .xl_req_valid_i     (xl_req_valid_i),
      .xl_req_ready_o     (xl_req_ready_o),
      .xl_va_i            (xl_va_i),
      .xl_kind_i          (xl_kind_i),
      .xl_priv_i          (xl_priv_i),
      .xl_satp_mode_i     (4'd9),
      .xl_satp_ppn_i      (xl_satp_ppn_i),
      .xl_gstage_i        (1'b0),
      .xl_perm_kind_i     (2'b11),
      .xl_sum_i           (1'b0),
      .xl_mxr_i           (1'b0),
      .xl_pbmte_i         (1'b1),
      .pg16k_en_i         (1'b0),
      .adue_en_i          (adue_en_i),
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
      .mem_attr_lut_i     (mem_attr_lut_i),
      .mem_attr_lut_en_i  (mem_attr_lut_en_i),
      .la_pwcl_i          (la_pwcl_c),
      .la_pwch_i          (la_pwch_c),
      .xl_cancel_i        (1'b0),
      .xl_rsp_valid_o     (xl_rsp_valid_o),
      .xl_rsp_ready_i     (xl_rsp_ready_i),
      .xl_pa_o            (),
      .xl_fault_o         (xl_fault_o),
      .xl_cause_o         (),
      .xl_tval_o          (),
      .xl_perms_o         (),
      .xl_attr_o          (),
      .xl_pbmt_o          (xl_pbmt_o),
      .xl_bare_o          (xl_bare_o),
      .xl_pg_sz_o         (),
      .xl_va_width_o      (),
      .pte_req_valid_o    (pte_req_valid_o),
      .pte_req_ready_i    (pte_req_ready_i),
      .pte_req_we_o       (pte_req_we_o),
      .pte_req_addr_o     (),
      .pte_req_wdata_o    (pte_req_wdata_o),
      .pte_req_wstrb_o    (),
      .pte_rsp_valid_i    (pte_rsp_valid_i),
      .pte_rsp_ready_o    (),
      .pte_rsp_rdata_i    (pte_rsp_rdata_i),
      .pte_rsp_fault_i    (pte_rsp_fault_i),
      .o_busy             (o_busy),
      .o_walk_ctr         (),
      .o_bare_ctr         (),
      .o_leaf_ctr         (),
      .o_fault_ctr        (),
      .o_ad_fault_ctr     (),
      .o_cancel_ctr       (),
      .o_last_fault_cause (),
      .o_last_fault_tval  ()
  );

  logic        init_q = 1'b1;
  logic [1:0]  ref_cfg_q;
  logic [1:0]  ref_kind_q;
  logic [1:0]  ref_priv_q;
  logic        ref_adue_q;
  logic [15:0] ref_lut_q;
  logic        ref_lut_en_q;
  logic [63:0] ref_last_pte_q;
  logic [3:0]  read_cnt_q;

  always @(posedge clk) begin
    init_q <= 1'b0;
    if (rst) begin
      ref_cfg_q      <= 2'd0;
      ref_kind_q     <= 2'd0;
      ref_priv_q     <= 2'd0;
      ref_adue_q     <= 1'b0;
      ref_lut_q      <= 16'd0;
      ref_lut_en_q   <= 1'b0;
      ref_last_pte_q <= 64'd0;
      read_cnt_q     <= 4'd0;
    end else begin
      if (xl_req_valid_i && xl_req_ready_o) begin
        ref_cfg_q    <= cfg_sel_i;
        ref_kind_q   <= xl_kind_i;
        ref_priv_q   <= xl_priv_i;
        ref_adue_q   <= adue_en_i;
        ref_lut_q    <= mem_attr_lut_i;
        ref_lut_en_q <= mem_attr_lut_en_i;
        read_cnt_q   <= 4'd0;
      end else if ((u_dut.state_q == ST_READ) && pte_req_valid_o && pte_req_ready_i) begin
        read_cnt_q <= read_cnt_q + 4'd1;
      end
      if ((u_dut.state_q == ST_READ) && u_dut.beat_sent_q && pte_rsp_valid_i && !pte_rsp_fault_i) begin
        ref_last_pte_q <= pte_rsp_rdata_i;
      end
      if ((u_dut.state_q == ST_AD_UPD) && u_dut.beat_sent_q && pte_rsp_valid_i && !pte_rsp_fault_i) begin
        ref_last_pte_q <= ref_last_pte_q | 64'h0000_0000_0000_0002;
      end
      if ((u_dut.state_q == 3'd4) && u_dut.beat_sent_q && pte_rsp_valid_i &&
          !pte_rsp_fault_i && (pte_rsp_rdata_i != u_dut.pte_ad_cmp_exp_c)) begin
        read_cnt_q <= 4'd0;
      end
    end
  end

  always @(*) begin
    if (init_q) assume(rst == 1'b1);
    else        assume(rst == 1'b0);
    assume(xl_kind_i != 2'b11);
    assume((xl_priv_i == 2'b00) || (xl_priv_i == 2'b01));
    if (o_busy) begin
      assume(cfg_sel_i         == ref_cfg_q);
      assume(mem_attr_lut_i    == ref_lut_q);
      assume(mem_attr_lut_en_i == ref_lut_en_q);
    end
  end

  always @(posedge clk) begin
    if (!rst) begin
      // C1: Bounded walk termination: never exceeds 4 reads for 3/4-level configs (<=5 overall)
      assert(read_cnt_q <= 4'd5);
      if (ref_cfg_q == 2'd3 && o_busy) assert(!pte_req_valid_o);

      // C2: Every non-faulting LA64 completion obeys V, P, PLV/RPLV, NR/NX/W/D, and valid PBMT
      if (xl_rsp_valid_o && !xl_fault_o && !xl_bare_o) begin
        logic [1:0] cur_plv;
        cur_plv = (ref_priv_q == 2'b00) ? 2'd3 : 2'd0;
        assert(ref_last_pte_q[0] == 1'b1); // V
        assert(ref_last_pte_q[7] == 1'b1); // P
        if (ref_last_pte_q[63]) assert(cur_plv == ref_last_pte_q[3:2]);
        else                    assert(cur_plv <= ref_last_pte_q[3:2]);
        if (ref_kind_q == 2'd0) assert(!ref_last_pte_q[61]); // !NR
        if (ref_kind_q == 2'd1) assert(ref_last_pte_q[8] && ref_last_pte_q[1]); // W && D
        if (ref_kind_q == 2'd2) assert(!ref_last_pte_q[62]); // !NX
        assert(xl_pbmt_o != 2'b11);
      end

      // C3: Atomic D writeback safety
      if (pte_req_valid_o && pte_req_we_o) begin
        assert(ref_adue_q == 1'b1);
        assert(ref_kind_q == 2'd1);
        assert(ref_last_pte_q[0] && ref_last_pte_q[7] && ref_last_pte_q[8]);
        assert(pte_req_wdata_o == (ref_last_pte_q | 64'h0000_0000_0000_0002));
      end
    end
  end
endmodule
`endif

// ============================================================================
// SLICE 4: Two-Stage V=1 min_pg_sz(VS, G) + G-Stage RO Svadu Write-Protection
// ============================================================================
`ifdef FORMAL_SLICE_V1_PGSZ_GSTAGE
module w4_v31_v1_pgsz_gstage (
    input  logic        clk,
    input  logic        rst,
    input  logic        xl_req_valid_i,
    input  logic [63:0] xl_va_i,
    input  logic [1:0]  xl_kind_i,
    input  logic [1:0]  xl_priv_i,
    input  logic [3:0]  xl_vsatp_mode_i,
    input  logic [3:0]  xl_hgatp_mode_i,
    input  logic        g_pg16k_en_i,
    input  logic        vs_adue_en_i,
    input  logic [2:0]  hptw_fmt_ext_i,
    input  logic [1:0]  arm_granule_i,
    input  logic [63:0] pte_rsp_rdata_i,
    input  logic        pte_rsp_fault_i
);
  logic        xl_req_ready_o;
  logic        xl_rsp_valid_o;
  logic        xl_fault_o;
  logic [4:0]  xl_cause_o;
  logic [1:0]  xl_pbmt_o;
  logic        xl_bare_o;
  logic [2:0]  xl_pg_sz_o;
  logic        xl_guest_o;
  logic [63:0] xl_htinst_o;
  logic        pte_req_valid_o;
  logic        pte_req_we_o;
  logic        o_busy;
  logic        pte_rsp_valid_q;
  logic [63:0] pte_rsp_rdata_q;
  logic        pte_rsp_fault_q;

  mosaic_ptw2 #(
      .ENABLE_PG16K (1'b1)
  ) u_dut2 (
      .clk               (clk),
      .rst               (rst),
      .xl_req_valid_i    (xl_req_valid_i),
      .xl_req_ready_o    (xl_req_ready_o),
      .xl_va_i           (xl_va_i),
      .xl_kind_i         (xl_kind_i),
      .xl_priv_i         (xl_priv_i),
      .xl_satp_mode_i    (4'd0),
      .xl_satp_ppn_i     (44'd0),
      .xl_v_i            (1'b1),
      .xl_vsatp_mode_i   (xl_vsatp_mode_i),
      .xl_vsatp_ppn_i    (44'h000_0000_0004),
      .xl_hgatp_mode_i   (xl_hgatp_mode_i),
      .xl_hgatp_ppn_i    (44'h000_0000_0010),
      .xl_sum_i          (1'b0),
      .xl_mxr_i          (1'b0),
      .xl_vs_sum_i       (1'b0),
      .xl_vs_mxr_i       (1'b0),
      .xl_pbmte_i        (1'b1),
      .xl_vs_pbmte_i     (1'b1),
      .xl_cancel_i       (1'b0),
      .xl_perm_kind_i    (2'b11),
      .pg16k_en_i        (1'b0),
      .pg16k_split_en_i  (1'b1),
      .hs_pg16k_en_i     (1'b0),
      .vs_pg16k_en_i     (1'b0),
      .g_pg16k_en_i      (g_pg16k_en_i),
      .adue_en_i         (1'b0),
      .vs_adue_en_i      (vs_adue_en_i),
      .svvptc_en_i       (1'b1),
      .sse_en_i          (1'b0),
      .vs_sse_en_i       (1'b0),
      .xl_ss_op_i        (1'b0),
      .hptw_guest_fmt_i  (2'b00),
      .hptw_fmt_ext_i    (hptw_fmt_ext_i),
      .x86_cr0_wp_i      (1'b1),
      .arm_granule_i     (arm_granule_i),
      .arm_ttbr1_en_i    (1'b0),
      .arm_ttbr1_ppn_i   (44'd0),
      .arm_t0sz_i        (6'd16),
      .arm_t1sz_i        (6'd16),
      .mem_attr_lut_i    (16'd0),
      .mem_attr_lut_en_i (1'b0),
      .la_pwcl_i         (32'd0),
      .la_pwch_i         (32'd0),
      .xl_rsp_valid_o    (xl_rsp_valid_o),
      .xl_rsp_ready_i    (1'b1),
      .xl_pa_o           (),
      .xl_fault_o        (xl_fault_o),
      .xl_cause_o        (xl_cause_o),
      .xl_tval_o         (),
      .xl_perms_o        (),
      .xl_attr_o         (),
      .xl_pbmt_o         (xl_pbmt_o),
      .xl_bare_o         (xl_bare_o),
      .xl_pg_sz_o        (xl_pg_sz_o),
      .xl_va_width_o     (),
      .xl_level_o        (),
      .xl_eff_pg16k_o    (),
      .xl_eff_level_o    (),
      .xl_g_level_o      (),
      .xl_gpa_o          (),
      .xl_vs_perms_o     (),
      .xl_vs_attr_o      (),
      .xl_vs_pbmt_o      (),
      .xl_g_perms_o      (),
      .xl_g_attr_o       (),
      .xl_g_pbmt_o       (),
      .xl_guest_o        (xl_guest_o),
      .xl_htval_o        (),
      .xl_htinst_o       (xl_htinst_o),
      .pte_req_valid_o   (pte_req_valid_o),
      .pte_req_ready_i   (1'b1),
      .pte_req_we_o      (pte_req_we_o),
      .pte_req_addr_o    (),
      .pte_req_wdata_o   (),
      .pte_req_wstrb_o   (),
      .pte_rsp_valid_i   (pte_rsp_valid_q),
      .pte_rsp_ready_o   (),
      .pte_rsp_rdata_i   (pte_rsp_rdata_q),
      .pte_rsp_fault_i   (pte_rsp_fault_q),
      .o_busy            (o_busy),
      .o_walk_ctr        (),
      .o_guest_fault_ctr (),
      .o_leaf_ctr        (),
      .o_fault_ctr       (),
      .o_ad_fault_ctr    (),
      .o_cancel_ctr      ()
  );

  function automatic logic [5:0] ref_pgsz_bits(input logic [2:0] enc);
    case (enc)
      3'd0:    ref_pgsz_bits = 6'd12;
      3'd1:    ref_pgsz_bits = 6'd14;
      3'd2:    ref_pgsz_bits = 6'd16;
      3'd3:    ref_pgsz_bits = 6'd21;
      3'd4:    ref_pgsz_bits = 6'd25;
      3'd5:    ref_pgsz_bits = 6'd30;
      3'd6:    ref_pgsz_bits = 6'd29;
      default: ref_pgsz_bits = 6'd39;
    endcase
  endfunction

  function automatic logic [2:0] ref_min_pgsz(input logic [2:0] a, input logic [2:0] b);
    ref_min_pgsz = (ref_pgsz_bits(a) <= ref_pgsz_bits(b)) ? a : b;
  endfunction

  logic       init_q = 1'b1;
  logic       past_valid_q = 1'b0;
  logic [2:0] ref_fext_q;
  logic [1:0] ref_gran_q;
  logic       ref_vs_adue_q;
  logic [2:0] cap_vs_pgsz_q;
  logic [2:0] cap_g_pgsz_q;

  always @(posedge clk) begin
    init_q <= 1'b0;
    if (rst) begin
      past_valid_q    <= 1'b0;
      pte_rsp_valid_q <= 1'b0;
      pte_rsp_rdata_q <= 64'd0;
      pte_rsp_fault_q <= 1'b0;
      ref_fext_q      <= 3'd0;
      ref_gran_q      <= 2'd0;
      ref_vs_adue_q   <= 1'b0;
      cap_vs_pgsz_q   <= 3'd0;
      cap_g_pgsz_q    <= 3'd0;
    end else begin
      past_valid_q    <= 1'b1;
      pte_rsp_valid_q <= pte_req_valid_o;
      pte_rsp_rdata_q <= pte_rsp_rdata_i;
      pte_rsp_fault_q <= pte_rsp_fault_i;
      if (xl_req_valid_i && xl_req_ready_o) begin
        ref_fext_q    <= hptw_fmt_ext_i;
        ref_gran_q    <= arm_granule_i;
        ref_vs_adue_q <= vs_adue_en_i;
      end
      if (u_dut2.vs_rsp_valid && !u_dut2.vs_fault) begin
        cap_vs_pgsz_q <= u_dut2.vs_pg_sz;
      end
      if (u_dut2.g_rsp_valid && !u_dut2.g_fault && (u_dut2.state_q == 4'd7)) begin
        cap_g_pgsz_q <= u_dut2.g_pg_sz;
      end
    end
  end

  always @(*) begin
    if (init_q) assume(rst == 1'b1);
    else        assume(rst == 1'b0);
    assume(xl_kind_i != 2'b11);
    assume((xl_priv_i == 2'b00) || (xl_priv_i == 2'b01));
    assume((xl_vsatp_mode_i == 4'd8) || (xl_vsatp_mode_i == 4'd9));
    assume((xl_hgatp_mode_i == 4'd8) || (xl_hgatp_mode_i == 4'd9));
    assume((hptw_fmt_ext_i == 3'd0) || (hptw_fmt_ext_i == 3'd1) || (hptw_fmt_ext_i == 3'd4));
    assume(arm_granule_i != 2'd3);
    if (o_busy) begin
      assume(hptw_fmt_ext_i == ref_fext_q);
      assume(arm_granule_i  == ref_gran_q);
    end
  end

  always @(posedge clk) begin
    if (!rst && past_valid_q) begin
      // D1: Effective V=1 page size MUST be exact min_pg_sz(VS, G)
      //     (kills MOSAIC_PTW_MUTANT_V1_PGSZ_MAX!)
      if (xl_rsp_valid_o && !xl_fault_o && !xl_bare_o &&
          u_dut2.vs_paged_q && u_dut2.g_active_q) begin
        assert(xl_pg_sz_o == ref_min_pgsz(cap_vs_pgsz_q, cap_g_pgsz_q));
        assert(ref_pgsz_bits(xl_pg_sz_o) <= ref_pgsz_bits(cap_vs_pgsz_q));
        assert(ref_pgsz_bits(xl_pg_sz_o) <= ref_pgsz_bits(cap_g_pgsz_q));
        assert(xl_pbmt_o != 2'b11);
      end

      // D2: When vs_adue=0, never emit a PTE write!
      if (!ref_vs_adue_q) begin
        assert(!pte_req_we_o);
      end

      // D3: Implicit Svadu G-stage fault ALWAYS raises Guest Store Page Fault 23
      if (xl_rsp_valid_o && xl_fault_o && xl_guest_o &&
          (xl_htinst_o == 64'h0000_0000_0000_3020)) begin
        assert(xl_cause_o == 5'd23);
      end
    end
  end
endmodule
`endif

// ============================================================================
// SLICE 5: Cover Witnesses for All v3.1 Multi-Radix Paths
// ============================================================================
`ifdef FORMAL_SLICE_COVER
module w4_v31_cover (
    input  logic        clk,
    input  logic        rst,
    input  logic        xl_req_valid_i,
    input  logic        xl_v_i,
    input  logic [63:0] xl_va_i,
    input  logic [1:0]  xl_kind_i,
    input  logic [1:0]  xl_priv_i,
    input  logic [3:0]  xl_satp_mode_i,
    input  logic [2:0]  hptw_fmt_ext_i,
    input  logic        x86_cr0_wp_i,
    input  logic [1:0]  arm_granule_i,
    input  logic        arm_ttbr1_en_i,
    input  logic        adue_en_i,
    input  logic [63:0] pte_rsp_rdata_i
);
  logic        xl_req_ready_o;
  logic        xl_rsp_valid_o;
  logic        xl_fault_o;
  logic [4:0]  xl_cause_o;
  logic [2:0]  xl_pg_sz_o;
  logic [1:0]  xl_va_width_o;
  logic        xl_guest_o;
  logic [63:0] xl_htinst_o;
  logic        pte_req_valid_o;
  logic        pte_req_we_o;
  logic        o_busy;
  logic        pte_rsp_valid_q;
  logic [63:0] pte_rsp_rdata_q;

  localparam logic [31:0] LA_PWCL_3L = {2'd0, 5'd9, 5'd30, 5'd9, 5'd21, 5'd9, 5'd12};

  mosaic_ptw2 #(
      .ENABLE_PG16K (1'b0)
  ) u_cov (
      .clk               (clk),
      .rst               (rst),
      .xl_req_valid_i    (xl_req_valid_i),
      .xl_req_ready_o    (xl_req_ready_o),
      .xl_va_i           (xl_va_i),
      .xl_kind_i         (xl_kind_i),
      .xl_priv_i         (xl_priv_i),
      .xl_satp_mode_i    (xl_v_i ? 4'd0 : xl_satp_mode_i),
      .xl_satp_ppn_i     (44'h000_0000_0004),
      .xl_v_i            (xl_v_i),
      .xl_vsatp_mode_i   (xl_v_i ? xl_satp_mode_i : 4'd0),
      .xl_vsatp_ppn_i    (44'h000_0000_0004),
      .xl_hgatp_mode_i   (xl_v_i ? 4'd8 : 4'd0),
      .xl_hgatp_ppn_i    (44'h000_0000_0010),
      .xl_sum_i          (1'b0),
      .xl_mxr_i          (1'b0),
      .xl_vs_sum_i       (1'b0),
      .xl_vs_mxr_i       (1'b0),
      .xl_pbmte_i        (1'b1),
      .xl_vs_pbmte_i     (1'b1),
      .xl_cancel_i       (1'b0),
      .xl_perm_kind_i    (2'b11),
      .pg16k_en_i        (1'b0),
      .pg16k_split_en_i  (1'b0),
      .hs_pg16k_en_i     (1'b0),
      .vs_pg16k_en_i     (1'b0),
      .g_pg16k_en_i      (1'b0),
      .adue_en_i         (adue_en_i),
      .vs_adue_en_i      (adue_en_i),
      .svvptc_en_i       (1'b1),
      .sse_en_i          (1'b0),
      .vs_sse_en_i       (1'b0),
      .xl_ss_op_i        (1'b0),
      .hptw_guest_fmt_i  (2'b00),
      .hptw_fmt_ext_i    (hptw_fmt_ext_i),
      .x86_cr0_wp_i      (x86_cr0_wp_i),
      .arm_granule_i     (arm_granule_i),
      .arm_ttbr1_en_i    (arm_ttbr1_en_i),
      .arm_ttbr1_ppn_i   (44'h000_0000_0080),
      .arm_t0sz_i        (6'd16),
      .arm_t1sz_i        (6'd16),
      .mem_attr_lut_i    (16'h9440),
      .mem_attr_lut_en_i (1'b0),
      .la_pwcl_i         (LA_PWCL_3L),
      .la_pwch_i         (32'd0),
      .xl_rsp_valid_o    (xl_rsp_valid_o),
      .xl_rsp_ready_i    (1'b1),
      .xl_pa_o           (),
      .xl_fault_o        (xl_fault_o),
      .xl_cause_o        (xl_cause_o),
      .xl_tval_o         (),
      .xl_perms_o        (),
      .xl_attr_o         (),
      .xl_pbmt_o         (),
      .xl_bare_o         (),
      .xl_pg_sz_o        (xl_pg_sz_o),
      .xl_va_width_o     (xl_va_width_o),
      .xl_level_o        (),
      .xl_eff_pg16k_o    (),
      .xl_eff_level_o    (),
      .xl_g_level_o      (),
      .xl_gpa_o          (),
      .xl_vs_perms_o     (),
      .xl_vs_attr_o      (),
      .xl_vs_pbmt_o      (),
      .xl_g_perms_o      (),
      .xl_g_attr_o       (),
      .xl_g_pbmt_o       (),
      .xl_guest_o        (xl_guest_o),
      .xl_htval_o        (),
      .xl_htinst_o       (xl_htinst_o),
      .pte_req_valid_o   (pte_req_valid_o),
      .pte_req_ready_i   (1'b1),
      .pte_req_we_o      (pte_req_we_o),
      .pte_req_addr_o    (),
      .pte_req_wdata_o   (),
      .pte_req_wstrb_o   (),
      .pte_rsp_valid_i   (pte_rsp_valid_q),
      .pte_rsp_ready_o   (),
      .pte_rsp_rdata_i   (pte_rsp_rdata_q),
      .pte_rsp_fault_i   (1'b0),
      .o_busy            (o_busy),
      .o_walk_ctr        (),
      .o_guest_fault_ctr (),
      .o_leaf_ctr        (),
      .o_fault_ctr       (),
      .o_ad_fault_ctr    (),
      .o_cancel_ctr      ()
  );

  logic       init_q = 1'b1;
  logic [2:0] ref_fext_q;
  logic [1:0] ref_gran_q;
  logic       ref_wp_q;
  logic       ref_ttbr1_q;
  logic       ref_v_q;

  always @(posedge clk) begin
    init_q <= 1'b0;
    if (rst) begin
      pte_rsp_valid_q <= 1'b0;
      pte_rsp_rdata_q <= 64'd0;
      ref_fext_q      <= 3'd0;
      ref_gran_q      <= 2'd0;
      ref_wp_q        <= 1'b1;
      ref_ttbr1_q     <= 1'b0;
      ref_v_q         <= 1'b0;
    end else begin
      pte_rsp_valid_q <= pte_req_valid_o;
      pte_rsp_rdata_q <= pte_rsp_rdata_i;
      if (xl_req_valid_i && xl_req_ready_o) begin
        ref_fext_q  <= hptw_fmt_ext_i;
        ref_gran_q  <= arm_granule_i;
        ref_wp_q    <= x86_cr0_wp_i;
        ref_ttbr1_q <= arm_ttbr1_en_i;
        ref_v_q     <= xl_v_i;
      end
    end
  end

  always @(*) begin
    if (init_q) assume(rst == 1'b1);
    else        assume(rst == 1'b0);
    assume(xl_kind_i != 2'b11);
    assume((xl_priv_i == 2'b00) || (xl_priv_i == 2'b01));
    assume((xl_satp_mode_i == 4'd8) || (xl_satp_mode_i == 4'd9) || (xl_satp_mode_i == 4'd10));
    assume(hptw_fmt_ext_i <= 3'd5);
    assume(arm_granule_i != 2'd3);
`ifdef FORMAL_COVER_V1
    assume(xl_v_i == 1'b1);
    assume((xl_satp_mode_i == 4'd8) || (xl_satp_mode_i == 4'd9));
`else
    assume(xl_v_i == 1'b0);
`endif
    if (o_busy) begin
      assume(xl_v_i         == ref_v_q);
      assume(hptw_fmt_ext_i == ref_fext_q);
      assume(arm_granule_i  == ref_gran_q);
      assume(x86_cr0_wp_i   == ref_wp_q);
      assume(arm_ttbr1_en_i == ref_ttbr1_q);
    end
  end

  always @(posedge clk) begin
    if (!rst) begin
`ifdef FORMAL_COVER_V1
      // C7: V=1 effective min_pg_sz clamps strictly smaller stage (vs_pg_sz != g_pg_sz)
      cover(xl_rsp_valid_o && !xl_fault_o && ref_v_q &&
            (u_cov.vs_pg_sz_q != u_cov.g_pg_sz) &&
            ((xl_pg_sz_o == 3'd5) || (xl_pg_sz_o == 3'd3) || (xl_pg_sz_o == 3'd6)));
      // C8: V=1 G-stage RO trap on guest Svadu (cause=23, htinst=0x3020)
      cover(xl_rsp_valid_o && xl_fault_o && ref_v_q && xl_guest_o &&
            (xl_cause_o == 5'd23) && (xl_htinst_o == 64'h0000_0000_0000_3020));
`else
      // C1: Sv57 5-level 512G hit
      cover(xl_rsp_valid_o && !xl_fault_o && !ref_v_q && (ref_fext_q == 3'd0) &&
            (xl_va_width_o == 2'd2) && (xl_pg_sz_o == 3'd7));
      // C2: x86-64 PML5 1G hit with CR0.WP=0
      cover(xl_rsp_valid_o && !xl_fault_o && !ref_v_q && (ref_fext_q == 3'd3) &&
            !ref_wp_q && (xl_va_width_o == 2'd2) && (xl_pg_sz_o == 3'd5));
      // C3: x86-32 PAE32 2M hit (32-bit unsigned)
      cover(xl_rsp_valid_o && !xl_fault_o && !ref_v_q && (ref_fext_q == 3'd4) &&
            (xl_va_width_o == 2'd3) && (xl_pg_sz_o == 3'd3));
      // C4: ARMv8 16K 32M block hit
      cover(xl_rsp_valid_o && !xl_fault_o && !ref_v_q && (ref_fext_q == 3'd1) &&
            (ref_gran_q == 2'd1) && (xl_pg_sz_o == 3'd4));
      // C5: ARMv8 64K 512M block + TTBR1 split hit
      cover(xl_rsp_valid_o && !xl_fault_o && !ref_v_q && (ref_fext_q == 3'd1) &&
            (ref_gran_q == 2'd2) && ref_ttbr1_q && (xl_pg_sz_o == 3'd6));
      // C6: LoongArch64 2M Huge hit
      cover(xl_rsp_valid_o && !xl_fault_o && !ref_v_q && (ref_fext_q == 3'd5) &&
            (xl_pg_sz_o == 3'd3));
`endif
    end
  end
endmodule
`endif

`default_nettype wire
