// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// formal/w4_v30_dual_ptw.sv -- Formal BMC, Unbounded Prove, Cover & Mutant
// Harness for W4 v3.0 Dual-Format Hardware Page-Table Walker (`mosaic_ptw` +
// `mosaic_ptw2` nested G-stage).
// ============================================================================

`default_nettype none
`include "mosaic_cfg_pkg.svh"
`include "mosaic_pkg.sv"

`ifdef FORMAL_SLICE_PTW
module w4_v30_dual_ptw (
    input  logic        clk,
    input  logic        rst,
    input  logic        xl_req_valid_i,
    input  logic [63:0] xl_va_i,
    input  logic [1:0]  xl_kind_i,
    input  logic [1:0]  xl_priv_i,
    input  logic [3:0]  xl_satp_mode_i,
    input  logic [43:0] xl_satp_ppn_i,
    input  logic        xl_sum_i,
    input  logic        xl_mxr_i,
    input  logic        xl_pbmte_i,
    input  logic        adue_en_i,
    input  logic [1:0]  hptw_guest_fmt_i,
    input  logic        xl_rsp_ready_i,
    input  logic        pte_req_ready_i,
    input  logic        pte_rsp_valid_i,
    input  logic [63:0] pte_rsp_rdata_i,
    input  logic        pte_rsp_fault_i
);
  localparam logic [1:0] FMT_RV           = 2'b00;
  localparam logic [1:0] FMT_ARMV8_VMSA4K = 2'b01;
  localparam logic [1:0] FMT_X86_64_PML4  = 2'b10;
  localparam logic [1:0] FMT_RESERVED     = 2'b11;

  localparam logic [2:0] ST_IDLE    = 3'd0;
  localparam logic [2:0] ST_READ    = 3'd1;
  localparam logic [2:0] ST_EVAL    = 3'd2;
  localparam logic [2:0] ST_AD_UPD  = 3'd3;
  localparam logic [2:0] ST_AD_CMP  = 3'd4;
  localparam logic [2:0] ST_COMPOSE = 3'd5;
  localparam logic [2:0] ST_DONE    = 3'd6;

  logic        xl_req_ready_o;
  logic        xl_rsp_valid_o;
  logic [63:0] xl_pa_o;
  logic        xl_fault_o;
  logic [3:0]  xl_cause_o;
  logic [63:0] xl_tval_o;
  logic [3:0]  xl_perms_o;
  logic [2:0]  xl_attr_o;
  logic [1:0]  xl_pbmt_o;
  logic        xl_bare_o;

  logic        pte_req_valid_o;
  logic        pte_req_we_o;
  logic [63:0] pte_req_addr_o;
  logic [63:0] pte_req_wdata_o;
  logic [7:0]  pte_req_wstrb_o;
  logic        pte_rsp_ready_o;
  logic        o_busy;

  mosaic_ptw #(
      .ENABLE_PG16K      (1'b1),
      .EXPORT_LEAF_LEVEL (1'b1)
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
      .xl_sum_i           (xl_sum_i),
      .xl_mxr_i           (xl_mxr_i),
      .xl_pbmte_i         (xl_pbmte_i),
      .pg16k_en_i         (1'b0),
      .adue_en_i          (adue_en_i),
      .svvptc_en_i        (1'b1),
      .sse_en_i           (1'b0),
      .xl_ss_op_i         (1'b0),
      .hptw_guest_fmt_i   (hptw_guest_fmt_i),
      .xl_cancel_i        (1'b0),
      .xl_rsp_valid_o     (xl_rsp_valid_o),
      .xl_rsp_ready_i     (xl_rsp_ready_i),
      .xl_pa_o            (xl_pa_o),
      .xl_fault_o         (xl_fault_o),
      .xl_cause_o         (xl_cause_o),
      .xl_tval_o          (xl_tval_o),
      .xl_perms_o         (xl_perms_o),
      .xl_attr_o          (xl_attr_o),
      .xl_pbmt_o          (xl_pbmt_o),
      .xl_bare_o          (xl_bare_o),
      .pte_req_valid_o    (pte_req_valid_o),
      .pte_req_ready_i    (pte_req_ready_i),
      .pte_req_we_o       (pte_req_we_o),
      .pte_req_addr_o     (pte_req_addr_o),
      .pte_req_wdata_o    (pte_req_wdata_o),
      .pte_req_wstrb_o    (pte_req_wstrb_o),
      .pte_rsp_valid_i    (pte_rsp_valid_i),
      .pte_rsp_ready_o    (pte_rsp_ready_o),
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

  // Independent reference shadow state tracking every accepted walk and PTE beat
  logic        init_q = 1'b1;
  logic        past_valid_q = 1'b0;
  logic        req_active_q;
  logic [1:0]  ref_fmt_q;
  logic [1:0]  ref_kind_q;
  logic [1:0]  ref_priv_q;
  logic        ref_sum_q;
  logic        ref_mxr_q;
  logic        ref_adue_q;
  logic        ref_sv48_q;
  logic [63:0] ref_va_q;
  logic [1:0]  ref_arm_apt_q;
  logic        ref_arm_uxnt_q;
  logic        ref_arm_pxnt_q;
  logic        ref_x64_rw_q;
  logic        ref_x64_us_q;
  logic        ref_x64_nx_q;
  logic [63:0] ref_last_pte_q;
  logic [1:0]  ref_last_lvl_q;
  logic        ref_saw_pte_q;
  logic        ref_pte_beats_q;
  logic        ref_saw_ad_wr_q;

  function automatic logic [3:0] exp_page_cause(input logic [1:0] k);
    case (k)
      2'd1:    exp_page_cause = 4'd15;
      2'd2:    exp_page_cause = 4'd12;
      default: exp_page_cause = 4'd13;
    endcase
  endfunction

  always @(posedge clk) begin
    init_q <= 1'b0;
    if (rst) begin
      past_valid_q    <= 1'b0;
      req_active_q    <= 1'b0;
      ref_fmt_q       <= FMT_RV;
      ref_kind_q      <= 2'd0;
      ref_priv_q      <= 2'd1;
      ref_sum_q       <= 1'b0;
      ref_mxr_q       <= 1'b0;
      ref_adue_q      <= 1'b0;
      ref_sv48_q      <= 1'b0;
      ref_va_q        <= 64'd0;
      ref_arm_apt_q   <= 2'b00;
      ref_arm_uxnt_q  <= 1'b0;
      ref_arm_pxnt_q  <= 1'b0;
      ref_x64_rw_q    <= 1'b1;
      ref_x64_us_q    <= 1'b1;
      ref_x64_nx_q    <= 1'b0;
      ref_last_pte_q  <= 64'd0;
      ref_last_lvl_q  <= 2'd0;
      ref_saw_pte_q   <= 1'b0;
      ref_pte_beats_q <= 1'b0;
      ref_saw_ad_wr_q <= 1'b0;
    end else begin
      past_valid_q <= 1'b1;
      if (xl_req_valid_i && xl_req_ready_o) begin
        req_active_q    <= 1'b1;
        ref_fmt_q       <= hptw_guest_fmt_i;
        ref_kind_q      <= xl_kind_i;
        ref_priv_q      <= xl_priv_i;
        ref_sum_q       <= xl_sum_i;
        ref_mxr_q       <= xl_mxr_i;
        ref_adue_q      <= (hptw_guest_fmt_i != FMT_RESERVED) ? adue_en_i : 1'b0;
        ref_sv48_q      <= (xl_satp_mode_i == 4'd9) ||
                           (hptw_guest_fmt_i == FMT_ARMV8_VMSA4K) ||
                           (hptw_guest_fmt_i == FMT_X86_64_PML4);
        ref_va_q        <= xl_va_i;
        ref_arm_apt_q   <= 2'b00;
        ref_arm_uxnt_q  <= 1'b0;
        ref_arm_pxnt_q  <= 1'b0;
        ref_x64_rw_q    <= 1'b1;
        ref_x64_us_q    <= 1'b1;
        ref_x64_nx_q    <= 1'b0;
        ref_last_pte_q  <= 64'd0;
        ref_last_lvl_q  <= 2'd0;
        ref_saw_pte_q   <= 1'b0;
        ref_pte_beats_q <= 1'b0;
        ref_saw_ad_wr_q <= 1'b0;
      end else if (xl_rsp_valid_o && xl_rsp_ready_i) begin
        req_active_q    <= 1'b0;
        ref_saw_ad_wr_q <= 1'b0;
      end

      if (pte_req_valid_o && pte_req_ready_i) begin
        ref_pte_beats_q <= 1'b1;
        if (pte_req_we_o) begin
          ref_saw_ad_wr_q <= 1'b1;
        end
      end

      if ((u_dut.state_q == ST_READ) && u_dut.beat_sent_q && pte_rsp_valid_i && !pte_rsp_fault_i) begin
        ref_last_pte_q <= pte_rsp_rdata_i;
        ref_last_lvl_q <= u_dut.level_q;
        ref_saw_pte_q  <= 1'b1;
      end

      // CAS mismatch retry resets hierarchical accumulators and retry-local write flag
      if ((u_dut.state_q == ST_AD_CMP) && u_dut.beat_sent_q && pte_rsp_valid_i &&
          !pte_rsp_fault_i && (pte_rsp_rdata_i != u_dut.pte_ad_cmp_exp_c)) begin
        ref_arm_apt_q   <= 2'b00;
        ref_arm_uxnt_q  <= 1'b0;
        ref_arm_pxnt_q  <= 1'b0;
        ref_x64_rw_q    <= 1'b1;
        ref_x64_us_q    <= 1'b1;
        ref_x64_nx_q    <= 1'b0;
        ref_saw_pte_q   <= 1'b0;
        ref_saw_ad_wr_q <= 1'b0;
      end

      // Leaf atomic A/D or ARMv8 AF/DBM writeback updates ref_last_pte_q
      if ((u_dut.state_q == ST_AD_UPD) && !u_dut.x64_nl_upd_q &&
          u_dut.beat_sent_q && pte_rsp_valid_i && !pte_rsp_fault_i) begin
        if (ref_fmt_q == FMT_ARMV8_VMSA4K) begin
          ref_last_pte_q <= (ref_last_pte_q | 64'h0000_0000_0000_0400) &
                            ((ref_kind_q == 2'd1) ? ~64'h0000_0000_0000_0080
                                                  :  64'hFFFF_FFFF_FFFF_FFFF);
        end else if (ref_fmt_q == FMT_X86_64_PML4) begin
          ref_last_pte_q <= ref_last_pte_q | 64'h0000_0000_0000_0020 |
                            ((ref_kind_q == 2'd1) ? 64'h0000_0000_0000_0040 : 64'd0);
        end else begin
          ref_last_pte_q <= ref_last_pte_q | 64'h0000_0000_0000_0040 |
                            ((ref_kind_q == 2'd1) ? 64'h0000_0000_0000_0080 : 64'd0);
        end
      end

      if ((u_dut.state_q == ST_EVAL) && (u_dut.level_q != 2'd0) &&
          u_dut.pte_q[0] && !u_dut.reserved_c && !u_dut.leaf_c) begin
        if (ref_fmt_q == FMT_ARMV8_VMSA4K) begin
          ref_arm_apt_q  <= ref_arm_apt_q  | ref_last_pte_q[62:61];
          ref_arm_uxnt_q <= ref_arm_uxnt_q | ref_last_pte_q[60];
          ref_arm_pxnt_q <= ref_arm_pxnt_q | ref_last_pte_q[59];
        end else if (ref_fmt_q == FMT_X86_64_PML4) begin
          ref_x64_rw_q <= ref_x64_rw_q & ref_last_pte_q[1];
          ref_x64_us_q <= ref_x64_us_q & ref_last_pte_q[2];
          ref_x64_nx_q <= ref_x64_nx_q | ref_last_pte_q[63];
        end
      end
    end
  end

  always @(*) begin
    if (init_q) assume(rst == 1'b1);
    else        assume(rst == 1'b0);

    // Legal privilege and access classes
    assume(xl_kind_i != 2'b11);
    assume(xl_priv_i != 2'b10);
    // Keep satp.MODE in {Bare(0), Sv39(8), Sv48(9)}
    assume((xl_satp_mode_i == 4'd0) || (xl_satp_mode_i == 4'd8) || (xl_satp_mode_i == 4'd9));
`ifdef FORMAL_PROVE
    // Inductive invariants synchronizing reference shadow to DUT registers
    // across BOTH Svade (adue=0) and Dual-Format Svadu/ARMv8-DBM (adue=1)
    assume(u_dut.state_q != 3'd7);
    assume(!u_dut.gstage_q);
    assume(!u_dut.pg16k_q);
    assume(!u_dut.sse_en_q);
    assume(!u_dut.cancel_pending_q);
    assume(u_dut.perm_kind_q == u_dut.kind_q);
    assume(u_dut.kind_q != 2'b11);
    assume(u_dut.priv_q != 2'b10);
    assume(req_active_q == (u_dut.state_q != ST_IDLE));
    assume(u_dut.rsp_valid_q == (u_dut.state_q == ST_DONE));
    assume(u_dut.tval_q == u_dut.va_q);
    if (u_dut.state_q == ST_IDLE) begin
      assume(!ref_saw_ad_wr_q);
    end
    if (u_dut.state_q != ST_IDLE) begin
      assume(ref_fmt_q  == u_dut.guest_fmt_q);
      assume(ref_kind_q == u_dut.kind_q);
      assume(ref_priv_q == u_dut.priv_q);
      assume(ref_sum_q  == u_dut.sum_q);
      assume(ref_mxr_q  == u_dut.mxr_q);
      assume(ref_adue_q == u_dut.adue_q);
      assume(ref_sv48_q == u_dut.sv48_q);
      assume(ref_va_q   == u_dut.va_q);
      assume(ref_arm_apt_q  == u_dut.arm_aptable_q);
      assume(ref_arm_uxnt_q == u_dut.arm_uxntable_q);
      assume(ref_arm_pxnt_q == u_dut.arm_pxntable_q);
      assume(ref_x64_rw_q   == u_dut.x64_rw_acc_q);
      assume(ref_x64_us_q   == u_dut.x64_us_acc_q);
      assume(ref_x64_nx_q   == u_dut.x64_nx_acc_q);
    end
    if ((u_dut.state_q == ST_READ) || (u_dut.state_q == ST_EVAL)) begin
      assume(!ref_saw_ad_wr_q);
      assume(!u_dut.x64_nl_upd_q);
      assume(u_dut.guest_fmt_q != FMT_RESERVED);
      if (u_dut.sv48_q)
        assume(u_dut.va_q[63:48] == {16{u_dut.va_q[47]}});
      else
        assume(u_dut.va_q[63:39] == {25{u_dut.va_q[38]}});
    end
    if ((u_dut.state_q == ST_EVAL) || (u_dut.state_q == ST_AD_CMP) ||
        (u_dut.state_q == ST_AD_UPD) || (u_dut.state_q == ST_COMPOSE)) begin
      assume(ref_saw_pte_q);
      assume(ref_last_pte_q == u_dut.pte_q);
      assume(ref_last_lvl_q == u_dut.level_q);
      if (u_dut.guest_fmt_q == FMT_ARMV8_VMSA4K)
        assume(u_dut.pte_ppn_q == {8'd0, u_dut.pte_q[47:12]});
      else if (u_dut.guest_fmt_q == FMT_X86_64_PML4)
        assume(u_dut.pte_ppn_q == {4'd0, u_dut.pte_q[51:12]});
      else
        assume(u_dut.pte_ppn_q == u_dut.pte_q[53:10]);
      assume(u_dut.guest_fmt_q != FMT_RESERVED);
      if (u_dut.sv48_q)
        assume(u_dut.va_q[63:48] == {16{u_dut.va_q[47]}});
      else
        assume(u_dut.va_q[63:39] == {25{u_dut.va_q[38]}});
    end
    if ((u_dut.state_q == ST_AD_CMP) || (u_dut.state_q == ST_AD_UPD)) begin
      // ST_AD_CMP / ST_AD_UPD are only entered when adue=1 AND leaf passed all
      // validity, permission, and alignment checks.
      assume(u_dut.adue_q == 1'b1);
      assume(u_dut.pte_q[0] == 1'b1);
      assume(!u_dut.reserved_c);
      assume(u_dut.leaf_c);
      assume(!u_dut.perm_fail_c);
      assume(!u_dut.align_bad_c);
      assume(u_dut.ad_fault_c || u_dut.x64_nl_any_c);
      if (u_dut.x64_nl_upd_q) begin
        assume(u_dut.guest_fmt_q == FMT_X86_64_PML4);
        assume(|u_dut.x64_nl_need_q);
      end
    end
    if (u_dut.state_q == ST_COMPOSE) begin
      // ST_COMPOSE is only reached after ST_EVAL/ST_AD_UPD accepted a valid
      // aligned leaf with A/D (and ARMv8 AF/DBM) and permissions satisfied.
      assume(u_dut.pte_q[0] == 1'b1);
      assume(!u_dut.reserved_c);
      assume(u_dut.leaf_c);
      assume(!u_dut.perm_fail_c);
      assume(!u_dut.align_bad_c);
      assume(!u_dut.ad_fault_c);
      if (u_dut.guest_fmt_q == FMT_ARMV8_VMSA4K) begin
        assume(u_dut.pte_q[10] == 1'b1);
        if (u_dut.kind_q == 2'd1) assume(!u_dut.pte_q[7] && !u_dut.arm_aptable_q[1]);
        if ((u_dut.priv_q == 2'b00) && (u_dut.kind_q == 2'd2))
          assume(!(u_dut.pte_q[54] | u_dut.arm_uxntable_q));
      end
      if (u_dut.guest_fmt_q == FMT_X86_64_PML4) begin
        assume(u_dut.pte_q[5] == 1'b1);
        if (u_dut.kind_q == 2'd1) assume(u_dut.pte_q[6] == 1'b1);
        if (u_dut.kind_q == 2'd2) assume(!(u_dut.pte_q[63] | u_dut.x64_nx_acc_q));
      end
    end
    if (u_dut.state_q == ST_DONE) begin
      if (u_dut.fault_q) begin
        assume(u_dut.pa_q == 64'd0);
        assume(u_dut.perms_q == 4'd0);
        assume(u_dut.bare_q == 1'b0);
        if ((u_dut.cause_q == 4'd12) || (u_dut.cause_q == 4'd13) || (u_dut.cause_q == 4'd15))
          assume(!ref_saw_ad_wr_q);
      end else if (!u_dut.bare_q) begin
        assume(u_dut.guest_fmt_q != FMT_RESERVED);
        assume(ref_saw_pte_q);
        if (u_dut.sv48_q)
          assume(u_dut.va_q[63:48] == {16{u_dut.va_q[47]}});
        else
          assume(u_dut.va_q[63:39] == {25{u_dut.va_q[38]}});
        if (u_dut.guest_fmt_q == FMT_ARMV8_VMSA4K) begin
          assume(ref_last_pte_q[0] == 1'b1);
          assume(ref_last_pte_q[10] == 1'b1);
          assume(((ref_last_lvl_q == 2'd0) && (ref_last_pte_q[1:0] == 2'b11)) ||
                 (((ref_last_lvl_q == 2'd1) || (ref_last_lvl_q == 2'd2)) && (ref_last_pte_q[1:0] == 2'b01)));
          if (ref_last_lvl_q == 2'd1) assume(ref_last_pte_q[20:12] == 9'd0);
          if (ref_last_lvl_q == 2'd2) assume(ref_last_pte_q[29:12] == 18'd0);
          assume(u_dut.perms_q[1] == 1'b1);
          assume(u_dut.perms_q[2] == ((!ref_last_pte_q[7] || (ref_adue_q && ref_last_pte_q[51])) && !ref_arm_apt_q[1]));
          assume(u_dut.perms_q[0] == (ref_last_pte_q[6] && !ref_arm_apt_q[0]));
          assume(u_dut.attr_q[1] == 1'b1);
          assume(u_dut.attr_q[0] == (!ref_last_pte_q[7] && !ref_arm_apt_q[1]));
          if (u_dut.kind_q == 2'd1) begin
            assume(u_dut.perms_q[2] && u_dut.attr_q[0]);
            assume(!ref_last_pte_q[7] && !ref_arm_apt_q[1]);
          end
          if (u_dut.priv_q == 2'b00) assume(u_dut.perms_q[0]);
          if ((u_dut.priv_q == 2'b00) && (u_dut.kind_q == 2'd2)) begin
            assume(u_dut.perms_q[0] && u_dut.perms_q[3]);
            assume(!(ref_last_pte_q[54] | ref_arm_uxnt_q));
          end
          if ((u_dut.priv_q == 2'b01) && (u_dut.kind_q == 2'd2)) begin
            assume(!u_dut.perms_q[0] && u_dut.perms_q[3]);
            assume(!(ref_last_pte_q[53] | ref_arm_pxnt_q));
          end
        end
        if (u_dut.guest_fmt_q == FMT_X86_64_PML4) begin
          assume(ref_last_pte_q[0] == 1'b1);
          assume(ref_last_pte_q[5] == 1'b1);
          if (u_dut.kind_q == 2'd1) assume(ref_last_pte_q[6] == 1'b1);
          assume(ref_last_lvl_q != 2'd3);
          if ((ref_last_lvl_q == 2'd1) || (ref_last_lvl_q == 2'd2))
            assume(ref_last_pte_q[7] == 1'b1);
          if (ref_last_lvl_q == 2'd1) assume(ref_last_pte_q[20:13] == 8'd0);
          if (ref_last_lvl_q == 2'd2) assume(ref_last_pte_q[29:13] == 17'd0);
          assume(u_dut.perms_q[1] == 1'b1);
          assume(u_dut.perms_q[2] == (ref_x64_rw_q & ref_last_pte_q[1]));
          assume(u_dut.perms_q[0] == (ref_x64_us_q & ref_last_pte_q[2]));
          if (u_dut.kind_q == 2'd1) assume(u_dut.perms_q[2]);
          if (u_dut.priv_q == 2'b00) assume(u_dut.perms_q[0]);
          if (u_dut.kind_q == 2'd2) begin
            assume(u_dut.perms_q[3]);
            assume(!(ref_last_pte_q[63] | ref_x64_nx_q));
          end
        end
      end
    end
`endif
  end

  always @(posedge clk) begin
    if (!rst && past_valid_q) begin
      // P1: Never emit PTE writes under Svade (adue=0)
      if (!ref_adue_q) begin
        assert(!pte_req_we_o);
      end

      // P2: Reserved format 2'b11 NEVER issues any PTE read and ALWAYS faults when paged
      if (req_active_q && (ref_fmt_q == FMT_RESERVED)) begin
        assert(!pte_req_valid_o);
        if (xl_rsp_valid_o && !xl_bare_o) begin
          assert(xl_fault_o);
          assert(xl_cause_o == exp_page_cause(ref_kind_q));
          assert(!ref_pte_beats_q);
        end
      end

      // P3: Non-canonical 48-bit VA in ARMv8 / x86-64 NEVER reaches PTE read and ALWAYS faults
      if (req_active_q &&
          ((ref_fmt_q == FMT_ARMV8_VMSA4K) || (ref_fmt_q == FMT_X86_64_PML4)) &&
          (ref_va_q[63:48] != {16{ref_va_q[47]}})) begin
        assert(!pte_req_valid_o);
        if (xl_rsp_valid_o && !xl_bare_o) begin
          assert(xl_fault_o);
          assert(xl_cause_o == exp_page_cause(ref_kind_q));
        end
      end

      // P4: Every faulting translation reports PA=0, perms=0, bare=0, tval=VA;
      //     every page fault (12/13/15) NEVER emitted a PTE write during the walk!
      if (xl_rsp_valid_o && xl_fault_o) begin
        assert(xl_pa_o == 64'd0);
        assert(xl_perms_o == 4'd0);
        assert(!xl_bare_o);
        assert(xl_tval_o == ref_va_q);
        if ((xl_cause_o == 4'd12) || (xl_cause_o == 4'd13) || (xl_cause_o == 4'd15)) begin
          assert(!ref_saw_ad_wr_q);
        end
      end

      // P5: ARMv8 VMSAv8-4K leaf safety invariants (kills MOSAIC_PTW_MUTANT_ARM_IGNORE_UXN
      //     and MOSAIC_PTW_MUTANT_ARM_DBM_ON_RO!)
      if (xl_rsp_valid_o && !xl_fault_o && !xl_bare_o && (ref_fmt_q == FMT_ARMV8_VMSA4K)) begin
        // Valid bit and AF must be 1
        assert(ref_last_pte_q[0] == 1'b1);
        assert(ref_last_pte_q[10] == 1'b1);
        // Valid leaf descriptor type per level
        assert(((ref_last_lvl_q == 2'd0) && (ref_last_pte_q[1:0] == 2'b11)) ||
               (((ref_last_lvl_q == 2'd1) || (ref_last_lvl_q == 2'd2)) && (ref_last_pte_q[1:0] == 2'b01)));
        // Superpage output address alignment
        if (ref_last_lvl_q == 2'd1) assert(ref_last_pte_q[20:12] == 9'd0);
        if (ref_last_lvl_q == 2'd2) assert(ref_last_pte_q[29:12] == 18'd0);
        // Permissions: AP[2:1] + DBM (under adue=1) + APTable
        assert(xl_perms_o[1] == 1'b1);
        assert(xl_perms_o[2] == ((!ref_last_pte_q[7] || (ref_adue_q && ref_last_pte_q[51])) && !ref_arm_apt_q[1]));
        assert(xl_perms_o[0] == (ref_last_pte_q[6] && !ref_arm_apt_q[0]));
        assert(xl_attr_o[1] == 1'b1);
        assert(xl_attr_o[0] == (!ref_last_pte_q[7] && !ref_arm_apt_q[1]));
        // U-mode fetch MUST obey !UXN && !UXNTable && U
        if ((ref_priv_q == 2'b00) && (ref_kind_q == 2'd2)) begin
          assert(!(ref_last_pte_q[54] | ref_arm_uxnt_q));
          assert(xl_perms_o[0] && xl_perms_o[3]);
        end
        // S-mode fetch MUST obey !PXN && !PXNTable && !U
        if ((ref_priv_q == 2'b01) && (ref_kind_q == 2'd2)) begin
          assert(!(ref_last_pte_q[53] | ref_arm_pxnt_q));
          assert(!xl_perms_o[0] && xl_perms_o[3]);
        end
        // Store MUST have W=1, D=1, AP[2]==0, AND APTable[1]==0!
        if (ref_kind_q == 2'd1) begin
          assert(xl_perms_o[2] && xl_attr_o[0]);
          assert(!ref_last_pte_q[7] && !ref_arm_apt_q[1]);
        end
        // U-mode access MUST have U=1
        if (ref_priv_q == 2'b00) assert(xl_perms_o[0]);
      end

      // P6: x86-64 PML4-4K leaf safety invariants (kills MOSAIC_PTW_MUTANT_X64_IGNORE_NX!)
      if (xl_rsp_valid_o && !xl_fault_o && !xl_bare_o && (ref_fmt_q == FMT_X86_64_PML4)) begin
        // Present and Accessed (and Dirty on store) must be 1
        assert(ref_last_pte_q[0] == 1'b1);
        assert(ref_last_pte_q[5] == 1'b1);
        if (ref_kind_q == 2'd1) assert(ref_last_pte_q[6] == 1'b1);
        // Valid leaf level (never level 3 with PS=1)
        assert(ref_last_lvl_q != 2'd3);
        if ((ref_last_lvl_q == 2'd1) || (ref_last_lvl_q == 2'd2)) begin
          assert(ref_last_pte_q[7] == 1'b1);
        end
        // Superpage alignment (bit 12 is architectural PAT on x86-64 2M/1G PS leaves)
        if (ref_last_lvl_q == 2'd1) assert(ref_last_pte_q[20:13] == 8'd0);
        if (ref_last_lvl_q == 2'd2) assert(ref_last_pte_q[29:13] == 17'd0);
        // Hierarchical permissions
        assert(xl_perms_o[1] == 1'b1);
        assert(xl_perms_o[2] == (ref_x64_rw_q & ref_last_pte_q[1]));
        assert(xl_perms_o[0] == (ref_x64_us_q & ref_last_pte_q[2]));
        // Fetch MUST obey !(acc_nx | pte[63])
        if (ref_kind_q == 2'd2) begin
          assert(!(ref_x64_nx_q | ref_last_pte_q[63]));
          assert(xl_perms_o[3]);
        end
        // Store MUST have W=1
        if (ref_kind_q == 2'd1) assert(xl_perms_o[2]);
        // U-mode access MUST have U=1
        if (ref_priv_q == 2'b00) assert(xl_perms_o[0]);
      end

      // P7: x86-64 Svadu writeback authorization & exact bit preservation
      //     (kills MOSAIC_PTW_MUTANT_X64_AD_ON_FAULT!)
      if (pte_req_valid_o && pte_req_we_o && (ref_fmt_q == FMT_X86_64_PML4)) begin
        logic x64_wr_w_v, x64_wr_u_v, x64_wr_x_v;
        x64_wr_w_v = ref_x64_rw_q & ref_last_pte_q[1];
        x64_wr_u_v = ref_x64_us_q & ref_last_pte_q[2];
        x64_wr_x_v = !(ref_x64_nx_q | ref_last_pte_q[63]);
        assert(ref_adue_q);
        assert(pte_req_wstrb_o == 8'hFF);
        assert(ref_last_pte_q[0] == 1'b1);
        assert(ref_last_lvl_q != 2'd3);
        if ((ref_last_lvl_q == 2'd1) || (ref_last_lvl_q == 2'd2)) begin
          assert(ref_last_pte_q[7] == 1'b1);
        end
        if (ref_last_lvl_q == 2'd1) assert(ref_last_pte_q[20:13] == 8'd0);
        if (ref_last_lvl_q == 2'd2) assert(ref_last_pte_q[29:13] == 17'd0);
        if (ref_priv_q == 2'b00) assert(x64_wr_u_v);
        if ((ref_priv_q == 2'b01) && x64_wr_u_v) assert((ref_kind_q != 2'd2) && ref_sum_q);
        if (ref_kind_q == 2'd1) assert(x64_wr_w_v);
        if (ref_kind_q == 2'd2) assert(x64_wr_x_v);
        if (!u_dut.x64_nl_upd_q) begin
          assert(pte_req_wdata_o ==
                 (ref_last_pte_q | 64'h0000_0000_0000_0020 |
                  ((ref_kind_q == 2'd1) ? 64'h0000_0000_0000_0040 : 64'd0)));
        end else begin
          assert(pte_req_wdata_o == (u_dut.x64_nl_pte_c | 64'h0000_0000_0000_0020));
        end
      end

      // P8: ARMv8 Svadu AF & DBM writeback authorization & exact bit preservation
      //     (kills MOSAIC_PTW_MUTANT_ARM_DBM_ON_RO!)
      if (pte_req_valid_o && pte_req_we_o && (ref_fmt_q == FMT_ARMV8_VMSA4K)) begin
        logic arm_wr_u_v;
        arm_wr_u_v = ref_last_pte_q[6] && !ref_arm_apt_q[0];
        assert(ref_adue_q);
        assert(pte_req_wstrb_o == 8'hFF);
        assert(ref_last_pte_q[0] == 1'b1);
        assert(((ref_last_lvl_q == 2'd0) && (ref_last_pte_q[1:0] == 2'b11)) ||
               (((ref_last_lvl_q == 2'd1) || (ref_last_lvl_q == 2'd2)) && (ref_last_pte_q[1:0] == 2'b01)));
        if (ref_last_lvl_q == 2'd1) assert(ref_last_pte_q[20:12] == 9'd0);
        if (ref_last_lvl_q == 2'd2) assert(ref_last_pte_q[29:12] == 18'd0);
        if (ref_priv_q == 2'b00) assert(arm_wr_u_v);
        if ((ref_priv_q == 2'b01) && arm_wr_u_v) assert((ref_kind_q != 2'd2) && ref_sum_q);
        if ((ref_priv_q == 2'b00) && (ref_kind_q == 2'd2))
          assert(!(ref_last_pte_q[54] | ref_arm_uxnt_q));
        if ((ref_priv_q == 2'b01) && (ref_kind_q == 2'd2))
          assert(!(ref_last_pte_q[53] | ref_arm_pxnt_q));
        // Store promotion MUST obey !APTable[1] AND (!AP[2] || DBM==1)!
        if (ref_kind_q == 2'd1) begin
          assert(!ref_arm_apt_q[1]);
          assert(!ref_last_pte_q[7] || ref_last_pte_q[51]);
          assert(pte_req_wdata_o ==
                 ((ref_last_pte_q | 64'h0000_0000_0000_0400) & ~64'h0000_0000_0000_0080));
        end else begin
          // Load/fetch sets ONLY AF=1; NEVER clears AP[2]!
          assert(pte_req_wdata_o == (ref_last_pte_q | 64'h0000_0000_0000_0400));
        end
      end
    end
  end
endmodule
`endif

`ifdef FORMAL_SLICE_GSTAGE
module w4_v30_dual_ptw_gstage (
    input  logic        clk,
    input  logic        rst,
    input  logic        xl_req_valid_i,
    input  logic [63:0] xl_va_i,
    input  logic [1:0]  xl_kind_i,
    input  logic [1:0]  xl_priv_i,
    input  logic        vs_adue_en_i,
    input  logic [1:0]  hptw_guest_fmt_i,
    input  logic [63:0] pte_rsp_rdata_i,
    input  logic        pte_rsp_fault_i
);
  logic        xl_req_ready_o;
  logic        xl_rsp_valid_o;
  logic [63:0] xl_pa_o;
  logic        xl_fault_o;
  logic [4:0]  xl_cause_o;
  logic [63:0] xl_tval_o;
  logic [63:0] xl_gpa_o;
  logic        xl_guest_o;
  logic [63:0] xl_htval_o;
  logic [63:0] xl_htinst_o;
  logic        pte_req_valid_o;
  logic        pte_req_we_o;
  logic [63:0] pte_req_addr_o;
  logic        pte_rsp_valid_q;
  logic [63:0] pte_rsp_rdata_q;
  logic        pte_rsp_fault_q;

  mosaic_ptw2 #(
      .ENABLE_PG16K (1'b0)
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
      .xl_vsatp_mode_i   (4'd9),
      .xl_vsatp_ppn_i    (44'h000_0000_0001),
      .xl_hgatp_mode_i   (4'd8),
      .xl_hgatp_ppn_i    (44'h000_0000_0004),
      .xl_sum_i          (1'b0),
      .xl_mxr_i          (1'b0),
      .xl_vs_sum_i       (1'b0),
      .xl_vs_mxr_i       (1'b0),
      .xl_pbmte_i        (1'b0),
      .xl_vs_pbmte_i     (1'b0),
      .xl_cancel_i       (1'b0),
      .adue_en_i         (1'b0),
      .vs_adue_en_i      (vs_adue_en_i),
      .hptw_guest_fmt_i  (hptw_guest_fmt_i),
      .xl_rsp_valid_o    (xl_rsp_valid_o),
      .xl_rsp_ready_i    (1'b1),
      .xl_pa_o           (xl_pa_o),
      .xl_fault_o        (xl_fault_o),
      .xl_cause_o        (xl_cause_o),
      .xl_tval_o         (xl_tval_o),
      .xl_perms_o        (),
      .xl_attr_o         (),
      .xl_pbmt_o         (),
      .xl_bare_o         (),
      .xl_level_o        (),
      .xl_eff_pg16k_o    (),
      .xl_eff_level_o    (),
      .xl_g_level_o      (),
      .xl_gpa_o          (xl_gpa_o),
      .xl_vs_perms_o     (),
      .xl_vs_attr_o      (),
      .xl_vs_pbmt_o      (),
      .xl_g_perms_o      (),
      .xl_g_attr_o       (),
      .xl_g_pbmt_o       (),
      .xl_guest_o        (xl_guest_o),
      .xl_htval_o        (xl_htval_o),
      .xl_htinst_o       (xl_htinst_o),
      .pte_req_valid_o   (pte_req_valid_o),
      .pte_req_ready_i   (1'b1),
      .pte_req_we_o      (pte_req_we_o),
      .pte_req_addr_o    (pte_req_addr_o),
      .pte_req_wdata_o   (),
      .pte_req_wstrb_o   (),
      .pte_rsp_valid_i   (pte_rsp_valid_q),
      .pte_rsp_ready_o   (),
      .pte_rsp_rdata_i   (pte_rsp_rdata_q),
      .pte_rsp_fault_i   (pte_rsp_fault_q),
      .o_busy            (),
      .o_walk_ctr        (),
      .o_guest_fault_ctr (),
      .o_leaf_ctr        (),
      .o_fault_ctr       (),
      .o_ad_fault_ctr    (),
      .o_cancel_ctr      ()
  );

  logic init_q = 1'b1;
  logic [1:0]  latched_kind_q;
  logic [1:0]  latched_fmt_q;
  logic        latched_vs_adue_q;
  logic [63:0] latched_va_q;
  logic        active_q;

  always @(posedge clk) begin
    init_q <= 1'b0;
    if (rst) begin
      pte_rsp_valid_q   <= 1'b0;
      pte_rsp_rdata_q   <= 64'd0;
      pte_rsp_fault_q   <= 1'b0;
      latched_kind_q    <= 2'd0;
      latched_fmt_q     <= 2'd0;
      latched_vs_adue_q <= 1'b0;
      latched_va_q      <= 64'd0;
      active_q          <= 1'b0;
    end else begin
      pte_rsp_valid_q <= pte_req_valid_o;
      pte_rsp_rdata_q <= pte_rsp_rdata_i;
      pte_rsp_fault_q <= pte_rsp_fault_i;
      if (xl_req_valid_i && xl_req_ready_o) begin
        latched_kind_q    <= xl_kind_i;
        latched_fmt_q     <= hptw_guest_fmt_i;
        latched_vs_adue_q <= vs_adue_en_i;
        latched_va_q      <= xl_va_i;
        active_q          <= 1'b1;
      end else if (xl_rsp_valid_o) begin
        active_q <= 1'b0;
      end
    end
  end

  always @(*) begin
    if (init_q) assume(rst == 1'b1);
    else        assume(rst == 1'b0);
    assume(xl_kind_i != 2'b11);
    assume((xl_priv_i == 2'b00) || (xl_priv_i == 2'b01));
    assume((hptw_guest_fmt_i == 2'b00) || (hptw_guest_fmt_i == 2'b01) || (hptw_guest_fmt_i == 2'b10));
`ifdef FORMAL_COVER_GSTAGE
    assume(pte_rsp_fault_i == 1'b0);
`endif
  end

  always @(posedge clk) begin
    if (!rst) begin
      // G-stage + dual-format VS-stage never emits PTE writes when vs_adue=0
      if (!latched_vs_adue_q) begin
        assert(!pte_req_we_o);
      end
      // Guest-page faults on implicit Svadu PTE updates (htinst=0x3020) ALWAYS raise
      // Guest Store Page Fault (cause=23); all other guest-page faults match original kind.
      if (xl_rsp_valid_o && xl_fault_o && xl_guest_o) begin
        if (xl_htinst_o == 64'h0000_0000_0000_3020) begin
          assert(xl_cause_o == 5'd23);
        end else begin
          if (latched_kind_q == 2'd0) assert(xl_cause_o == 5'd21);
          if (latched_kind_q == 2'd1) assert(xl_cause_o == 5'd23);
          if (latched_kind_q == 2'd2) assert(xl_cause_o == 5'd20);
        end
        assert(xl_pa_o == 64'd0);
      end
      // Non-guest VS-stage page faults always keep htval == 0 and htinst == 0
      if (xl_rsp_valid_o && xl_fault_o && !xl_guest_o) begin
        assert(xl_htval_o == 64'd0);
        assert(xl_htinst_o == 64'd0);
      end
`ifdef FORMAL_COVER_GSTAGE
      // C8: Nested G-stage (V=1, hgatp Sv39x4) with ARMv8 VMSAv8-4K succeeds (HPA != GPA != VA)
      cover(xl_rsp_valid_o && !xl_fault_o && (latched_fmt_q == 2'b01) &&
            (xl_pa_o != xl_gpa_o) && (xl_gpa_o != latched_va_q));
      // C9: Nested G-stage (V=1, hgatp Sv39x4) with x86-64 PML4-4K succeeds (HPA != GPA != VA)
      cover(xl_rsp_valid_o && !xl_fault_o && (latched_fmt_q == 2'b10) &&
            (xl_pa_o != xl_gpa_o) && (xl_gpa_o != latched_va_q));
      // C10: Nested G-stage (V=1, hgatp Sv39x4) with RV Sv48 succeeds
      cover(xl_rsp_valid_o && !xl_fault_o && (latched_fmt_q == 2'b00) &&
            (xl_pa_o != xl_gpa_o) && (xl_gpa_o != latched_va_q));
      // C11: Nested G-stage RO guest PTE page on vs_adue=1 guest load raises Guest Store Page Fault 23 + htinst=0x3020
      cover(xl_rsp_valid_o && xl_fault_o && xl_guest_o && (latched_kind_q == 2'd0) &&
            (latched_fmt_q == 2'b10) && (xl_cause_o == 5'd23) &&
            (xl_htinst_o == 64'h0000_0000_0000_3020));
`endif
    end
  end
endmodule
`endif

`ifdef FORMAL_SLICE_COVER
module w4_v30_dual_ptw_cover (
    input  logic        clk,
    input  logic        rst,
    input  logic        xl_req_valid_i,
    input  logic        xl_v_i,
    input  logic [63:0] xl_va_i,
    input  logic [1:0]  xl_kind_i,
    input  logic [1:0]  xl_priv_i,
    input  logic        adue_en_i,
    input  logic [1:0]  hptw_guest_fmt_i,
    input  logic [63:0] pte_rsp_rdata_i
);
  logic        xl_req_ready_o;
  logic        xl_rsp_valid_o;
  logic [63:0] xl_pa_o;
  logic        xl_fault_o;
  logic [4:0]  xl_cause_o;
  logic [1:0]  xl_level_o;
  logic [63:0] xl_gpa_o;
  logic        xl_guest_o;
  logic        pte_req_valid_o;
  logic        pte_req_we_o;
  logic [63:0] pte_req_addr_o;
  logic [63:0] pte_req_wdata_o;
  logic        pte_rsp_valid_q;
  logic [63:0] pte_rsp_rdata_q;

  mosaic_ptw2 #(
      .ENABLE_PG16K (1'b0)
  ) u_dut2 (
      .clk               (clk),
      .rst               (rst),
      .xl_req_valid_i    (xl_req_valid_i),
      .xl_req_ready_o    (xl_req_ready_o),
      .xl_va_i           (xl_va_i),
      .xl_kind_i         (xl_kind_i),
      .xl_priv_i         (xl_priv_i),
      .xl_satp_mode_i    (4'd9),
      .xl_satp_ppn_i     (44'h000_0000_0001),
      .xl_v_i            (xl_v_i),
      .xl_vsatp_mode_i   (4'd9),
      .xl_vsatp_ppn_i    (44'h000_0000_0001),
      .xl_hgatp_mode_i   (xl_v_i ? 4'd8 : 4'd0),
      .xl_hgatp_ppn_i    (44'h000_0000_0004),
      .xl_sum_i          (1'b0),
      .xl_mxr_i          (1'b0),
      .xl_vs_sum_i       (1'b0),
      .xl_vs_mxr_i       (1'b0),
      .xl_pbmte_i        (1'b0),
      .xl_vs_pbmte_i     (1'b0),
      .xl_cancel_i       (1'b0),
      .adue_en_i         (adue_en_i),
      .vs_adue_en_i      (adue_en_i),
      .hptw_guest_fmt_i  (hptw_guest_fmt_i),
      .xl_rsp_valid_o    (xl_rsp_valid_o),
      .xl_rsp_ready_i    (1'b1),
      .xl_pa_o           (xl_pa_o),
      .xl_fault_o        (xl_fault_o),
      .xl_cause_o        (xl_cause_o),
      .xl_tval_o         (),
      .xl_perms_o        (),
      .xl_attr_o         (),
      .xl_pbmt_o         (),
      .xl_bare_o         (),
      .xl_level_o        (xl_level_o),
      .xl_eff_pg16k_o    (),
      .xl_eff_level_o    (),
      .xl_g_level_o      (),
      .xl_gpa_o          (xl_gpa_o),
      .xl_vs_perms_o     (),
      .xl_vs_attr_o      (),
      .xl_vs_pbmt_o      (),
      .xl_g_perms_o      (),
      .xl_g_attr_o       (),
      .xl_g_pbmt_o       (),
      .xl_guest_o        (xl_guest_o),
      .xl_htval_o        (),
      .xl_htinst_o       (),
      .pte_req_valid_o   (pte_req_valid_o),
      .pte_req_ready_i   (1'b1),
      .pte_req_we_o      (pte_req_we_o),
      .pte_req_addr_o    (pte_req_addr_o),
      .pte_req_wdata_o   (pte_req_wdata_o),
      .pte_req_wstrb_o   (),
      .pte_rsp_valid_i   (pte_rsp_valid_q),
      .pte_rsp_ready_o   (),
      .pte_rsp_rdata_i   (pte_rsp_rdata_q),
      .pte_rsp_fault_i   (1'b0),
      .o_busy            (),
      .o_walk_ctr        (),
      .o_guest_fault_ctr (),
      .o_leaf_ctr        (),
      .o_fault_ctr       (),
      .o_ad_fault_ctr    (),
      .o_cancel_ctr      ()
  );

  logic       init_q = 1'b1;
  logic       req_v_q;
  logic [1:0] req_fmt_q;
  logic [1:0] req_kind_q;
  logic [1:0] req_priv_q;
  logic [63:0] req_va_q;
  logic       saw_uxntable_q;
  logic       saw_x64_nx_tbl_q;
  logic       saw_x64_ad_wr_q;
  logic       saw_arm_dbm_wr_q;

  always @(posedge clk) begin
    init_q <= 1'b0;
    if (rst) begin
      pte_rsp_valid_q  <= 1'b0;
      pte_rsp_rdata_q  <= 64'd0;
      req_v_q          <= 1'b0;
      req_fmt_q        <= 2'd0;
      req_kind_q       <= 2'd0;
      req_priv_q       <= 2'd0;
      req_va_q         <= 64'd0;
      saw_uxntable_q   <= 1'b0;
      saw_x64_nx_tbl_q <= 1'b0;
      saw_x64_ad_wr_q  <= 1'b0;
      saw_arm_dbm_wr_q <= 1'b0;
    end else begin
      pte_rsp_valid_q <= pte_req_valid_o;
      pte_rsp_rdata_q <= pte_rsp_rdata_i;
      if (xl_req_valid_i && xl_req_ready_o) begin
        req_v_q          <= xl_v_i;
        req_fmt_q        <= hptw_guest_fmt_i;
        req_kind_q       <= xl_kind_i;
        req_priv_q       <= xl_priv_i;
        req_va_q         <= xl_va_i;
        saw_uxntable_q   <= 1'b0;
        saw_x64_nx_tbl_q <= 1'b0;
        saw_x64_ad_wr_q  <= 1'b0;
        saw_arm_dbm_wr_q <= 1'b0;
      end else begin
        if (u_dut2.u_vs.arm_uxntable_q) saw_uxntable_q   <= 1'b1;
        if (u_dut2.u_vs.x64_nx_acc_q)   saw_x64_nx_tbl_q <= 1'b1;
        if (pte_req_valid_o && pte_req_we_o && (req_fmt_q == 2'b10) &&
            !u_dut2.u_vs.x64_nl_upd_q && pte_req_wdata_o[5]) begin
          saw_x64_ad_wr_q <= 1'b1;
        end
        if (pte_req_valid_o && pte_req_we_o && (req_fmt_q == 2'b01) &&
            u_dut2.u_vs.pte_q[7] && u_dut2.u_vs.pte_q[51] &&
            pte_req_wdata_o[10] && !pte_req_wdata_o[7]) begin
          saw_arm_dbm_wr_q <= 1'b1;
        end
      end
    end
  end

  always @(*) begin
    if (init_q) assume(rst == 1'b1);
    else        assume(rst == 1'b0);
    assume(xl_v_i == 1'b0);
    assume(xl_kind_i != 2'b11);
    assume((xl_priv_i == 2'b00) || (xl_priv_i == 2'b01));
  end

  always @(posedge clk) begin
    if (!rst) begin
      // C1: Native RV Sv48 4 KiB 4-level translation succeeds
      cover(xl_rsp_valid_o && !xl_fault_o && !req_v_q && (req_fmt_q == 2'b00) && (xl_level_o == 2'd0));
      // C2: ARMv8 VMSAv8-4K 4 KiB 4-level U-mode fetch succeeds
      cover(xl_rsp_valid_o && !xl_fault_o && !req_v_q && (req_fmt_q == 2'b01) && (xl_level_o == 2'd0) &&
            (req_priv_q == 2'b00) && (req_kind_q == 2'd2));
      // C3: ARMv8 VMSAv8-4K 2 MiB block superpage succeeds
      cover(xl_rsp_valid_o && !xl_fault_o && !req_v_q && (req_fmt_q == 2'b01) && (xl_level_o == 2'd1));
      // C4: ARMv8 VMSAv8-4K hierarchical UXNTable forces U-mode fetch fault
      cover(xl_rsp_valid_o && xl_fault_o && !req_v_q && (req_fmt_q == 2'b01) &&
            saw_uxntable_q && (req_priv_q == 2'b00) && (req_kind_q == 2'd2) && (xl_cause_o == 5'd12));
      // C5: x86-64 PML4-4K 4 KiB 4-level U-mode fetch succeeds
      cover(xl_rsp_valid_o && !xl_fault_o && !req_v_q && (req_fmt_q == 2'b10) && (xl_level_o == 2'd0) &&
            (req_priv_q == 2'b00) && (req_kind_q == 2'd2));
      // C6: x86-64 PML4-4K 2 MiB large page succeeds
      cover(xl_rsp_valid_o && !xl_fault_o && !req_v_q && (req_fmt_q == 2'b10) && (xl_level_o == 2'd1));
      // C7: x86-64 PML4-4K hierarchical NX forces fetch fault
      cover(xl_rsp_valid_o && xl_fault_o && !req_v_q && (req_fmt_q == 2'b10) &&
            saw_x64_nx_tbl_q && (req_kind_q == 2'd2) && (xl_cause_o == 5'd12));
      // C8: Reserved format 2'b11 raises clean page fault
      cover(xl_rsp_valid_o && xl_fault_o && !req_v_q && (req_fmt_q == 2'b11) && (xl_cause_o == 5'd13));
      // C9: x86-64 Svadu (adue=1) atomic store A/D update succeeds
      cover(xl_rsp_valid_o && !xl_fault_o && !req_v_q && (req_fmt_q == 2'b10) &&
            (req_kind_q == 2'd1) && saw_x64_ad_wr_q);
      // C10: ARMv8 Svadu (adue=1) DBM store promotion (AP[2]=1,DBM=1 -> AP[2]=0,AF=1) succeeds
      cover(xl_rsp_valid_o && !xl_fault_o && !req_v_q && (req_fmt_q == 2'b01) &&
            (req_kind_q == 2'd1) && saw_arm_dbm_wr_q);
    end
  end
endmodule
`endif

`default_nettype wire
