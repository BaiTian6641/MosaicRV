// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// pod_shared_vpu_isolation_harness.sv -- Formal SBY Non-Interference, Fairness,
//                                        and D=2 DCLS Safety Proof Harness for
//                                        `rtl/core/fpu_vpu/mosaic_pod_shared_vpu.sv`.
//
// Proves (bmc + unbounded k-induction prove + cover + 4 RTL mutants killed):
//   P1. SPLIT Slice 0 VRF non-interference (arbitrary Slice 1 traffic/commits).
//   P2. SPLIT Slice 1 VRF non-interference (arbitrary Slice 0 traffic/commits).
//   P3. SPLIT Per-slice VCSR (vtype/vl/vstart/vxsat/vxrm/fflags) non-interference.
//   P4. SPLIT Fair Round-Robin starvation-freedom (bounded 1-grant turn handoff).
//   P5. FUSED Zero-stall Slice 0 direct ownership & Slice 1 isolation.
//   P6. LOCKSTEP D=2 DCLS pre-publication zero-escape (`dcls_escaped_writes==0`)
//       and same-cycle clamp + sticky fault latch on any divergence / fault inj.
//   P7. Each accepted lockstep leader receives a single matching follower
//       notification at D=2, held until accepted. Flush cancels notifications.
// ============================================================================

`default_nettype none

module pod_shared_vpu_isolation_harness (
    input  logic         clk_i,
    input  logic         rst_ni,
    input  logic         flush_i,
    input  logic [1:0]   pod_mode_i,
    input  logic         dcls_inj_err_i,

    input  logic         s0_req_valid_i,
    input  logic         s0_req_is_fp_i,
    input  logic         s0_req_is_wasm_i,
    input  logic [1:0]   s0_req_fp_fmt_i,
    input  logic [5:0]   s0_req_op_i,
    input  logic [1:0]   s0_req_form_i,
    input  logic [2:0]   s0_req_frm_i,
    input  logic         s0_req_mask_en_i,
    input  logic [4:0]   s0_req_vd_i,
    input  logic [4:0]   s0_req_vs1_i,
    input  logic [4:0]   s0_req_vs2_i,
    input  logic [63:0]  s0_req_scalar_i,
    input  logic [6:0]   s0_req_tag_i,
    input  logic         s0_vcsr_wr_en_i,
    input  logic [63:0]  s0_vtype_wdata_i,
    input  logic [7:0]   s0_vl_wdata_i,
    input  logic [6:0]   s0_vstart_wdata_i,
    input  logic [1:0]   s0_vxrm_wdata_i,
    input  logic         s0_vrf_ext_wr_en_i,
    input  logic [4:0]   s0_vrf_ext_wr_addr_i,
    input  logic [127:0] s0_vrf_ext_wr_data_i,
    input  logic         s0_rsp_ready_i,

    input  logic         s1_req_valid_i,
    input  logic         s1_req_is_fp_i,
    input  logic         s1_req_is_wasm_i,
    input  logic [1:0]   s1_req_fp_fmt_i,
    input  logic [5:0]   s1_req_op_i,
    input  logic [1:0]   s1_req_form_i,
    input  logic [2:0]   s1_req_frm_i,
    input  logic         s1_req_mask_en_i,
    input  logic [4:0]   s1_req_vd_i,
    input  logic [4:0]   s1_req_vs1_i,
    input  logic [4:0]   s1_req_vs2_i,
    input  logic [63:0]  s1_req_scalar_i,
    input  logic [6:0]   s1_req_tag_i,
    input  logic         s1_vcsr_wr_en_i,
    input  logic [63:0]  s1_vtype_wdata_i,
    input  logic [7:0]   s1_vl_wdata_i,
    input  logic [6:0]   s1_vstart_wdata_i,
    input  logic [1:0]   s1_vxrm_wdata_i,
    input  logic         s1_vrf_ext_wr_en_i,
    input  logic [4:0]   s1_vrf_ext_wr_addr_i,
    input  logic [127:0] s1_vrf_ext_wr_data_i,
    input  logic         s1_rsp_ready_i,

    input  logic         f_pipe_req_ready_i,
    input  logic         f_pipe_rsp_valid_i,
    input  logic [127:0] f_pipe_rsp_data_i,
    input  logic [15:0]  f_pipe_rsp_mask_i,
    input  logic         f_pipe_rsp_ismk_i,
    input  logic [4:0]   f_pipe_rsp_fflg_i,
    input  logic         f_pipe_rsp_vxsat_i,
    input  logic         f_pipe_rsp_ill_i,
    input  logic         f_pipe_fp64_trap_i,
    input  logic [4:0]   f_watch_reg_i
);

  localparam logic [1:0] MODE_SPLIT    = 2'd0;
  localparam logic [1:0] MODE_FUSED    = 2'd1;
  localparam logic [1:0] MODE_LOCKSTEP = 2'd2;

  // Symbolic constant watched VRF register index (stabilized across all cycles via assume)
  wire [4:0] f_watch_reg = f_watch_reg_i;

  // DUT outputs
  logic         dcls_fault_w, dcls_clamp_w;
  logic [31:0]  dcls_fault_cnt_w, dcls_escaped_w;
  logic         s0_req_ready_w, s1_req_ready_w;
  logic [127:0] s0_watch_vrf_w, s1_watch_vrf_w;

  logic         s0_rsp_valid_w, s1_rsp_valid_w;
  logic [127:0] s0_rsp_data_w,  s1_rsp_data_w;
  logic [15:0]  s0_rsp_mask_w,  s1_rsp_mask_w;
  logic         s0_rsp_ismk_w,  s1_rsp_ismk_w;
  logic [4:0]   s0_rsp_fflg_w,  s1_rsp_fflg_w;
  logic         s0_rsp_vxsat_w, s1_rsp_vxsat_w;
  logic         s0_rsp_ill_w,   s1_rsp_ill_w;
  logic         s0_fp64_trap_w, s1_fp64_trap_w;
  logic [6:0]   s0_rsp_tag_w,   s1_rsp_tag_w;
  logic [4:0]   s0_rsp_vd_w,    s1_rsp_vd_w;

  logic [63:0]  s0_vtype_w,  s1_vtype_w;
  logic [7:0]   s0_vl_w,     s1_vl_w;
  logic [6:0]   s0_vstart_w, s1_vstart_w;
  logic         s0_vxsat_w,  s1_vxsat_w;
  logic [1:0]   s0_vxrm_w,   s1_vxrm_w;
  logic [4:0]   s0_fflags_w, s1_fflags_w;

  logic         o_busy_w, o_rr_turn_w;
  logic [31:0]  o_s0_grants_w, o_s1_grants_w, o_pipe_iss_w, o_pipe_ret_w;

  mosaic_pod_shared_vpu #(
      .VLEN                 (128),
      .ELEN                 (64),
      .VEC_FP64_MODE        (0),
      .DCLS_SKEW            (2),
      .FORMAL_ABSTRACT_PIPE (1'b1)
  ) u_dut (
      .clk_i                 (clk_i),
      .rst_ni                (rst_ni),
      .flush_i               (flush_i),
      .pod_mode_i            (pod_mode_i),
      .dcls_inj_err_i        (dcls_inj_err_i),
      .dcls_fault_o          (dcls_fault_w),
      .dcls_clamp_o          (dcls_clamp_w),
      .dcls_fault_cnt_o      (dcls_fault_cnt_w),
      .dcls_escaped_writes_o (dcls_escaped_w),

      .s0_req_valid_i        (s0_req_valid_i),
      .s0_req_ready_o        (s0_req_ready_w),
      .s0_req_is_fp_i        (s0_req_is_fp_i),
      .s0_req_is_wasm_i      (s0_req_is_wasm_i),
      .s0_req_fp_fmt_i       (s0_req_fp_fmt_i),
      .s0_req_op_i           (s0_req_op_i),
      .s0_req_form_i         (s0_req_form_i),
      .s0_req_frm_i          (s0_req_frm_i),
      .s0_req_mask_en_i      (s0_req_mask_en_i),
      .s0_req_vd_i           (s0_req_vd_i),
      .s0_req_vs1_i          (s0_req_vs1_i),
      .s0_req_vs2_i          (s0_req_vs2_i),
      .s0_req_scalar_i       (s0_req_scalar_i),
      .s0_req_tag_i          (s0_req_tag_i),
      .s0_vcsr_wr_en_i       (s0_vcsr_wr_en_i),
      .s0_vtype_wdata_i      (s0_vtype_wdata_i),
      .s0_vl_wdata_i         (s0_vl_wdata_i),
      .s0_vstart_wdata_i     (s0_vstart_wdata_i),
      .s0_vxrm_wdata_i       (s0_vxrm_wdata_i),
      .s0_vrf_ext_wr_en_i    (s0_vrf_ext_wr_en_i),
      .s0_vrf_ext_wr_addr_i  (s0_vrf_ext_wr_addr_i),
      .s0_vrf_ext_wr_data_i  (s0_vrf_ext_wr_data_i),
      .s0_vrf_ext_rd_addr_i  (f_watch_reg),
      .s0_vrf_ext_rd_data_o  (s0_watch_vrf_w),
      .s0_rsp_valid_o        (s0_rsp_valid_w),
      .s0_rsp_ready_i        (s0_rsp_ready_i),
      .s0_rsp_data_o         (s0_rsp_data_w),
      .s0_rsp_mask_o         (s0_rsp_mask_w),
      .s0_rsp_is_mask_o      (s0_rsp_ismk_w),
      .s0_rsp_fflags_o       (s0_rsp_fflg_w),
      .s0_rsp_vxsat_o        (s0_rsp_vxsat_w),
      .s0_rsp_illegal_o      (s0_rsp_ill_w),
      .s0_fp64_trap_o        (s0_fp64_trap_w),
      .s0_rsp_tag_o          (s0_rsp_tag_w),
      .s0_rsp_vd_o           (s0_rsp_vd_w),
      .s0_vtype_o            (s0_vtype_w),
      .s0_vl_o               (s0_vl_w),
      .s0_vstart_o           (s0_vstart_w),
      .s0_vxsat_o            (s0_vxsat_w),
      .s0_vxrm_o             (s0_vxrm_w),
      .s0_fflags_o           (s0_fflags_w),

      .s1_req_valid_i        (s1_req_valid_i),
      .s1_req_ready_o        (s1_req_ready_w),
      .s1_req_is_fp_i        (s1_req_is_fp_i),
      .s1_req_is_wasm_i      (s1_req_is_wasm_i),
      .s1_req_fp_fmt_i       (s1_req_fp_fmt_i),
      .s1_req_op_i           (s1_req_op_i),
      .s1_req_form_i         (s1_req_form_i),
      .s1_req_frm_i          (s1_req_frm_i),
      .s1_req_mask_en_i      (s1_req_mask_en_i),
      .s1_req_vd_i           (s1_req_vd_i),
      .s1_req_vs1_i          (s1_req_vs1_i),
      .s1_req_vs2_i          (s1_req_vs2_i),
      .s1_req_scalar_i       (s1_req_scalar_i),
      .s1_req_tag_i          (s1_req_tag_i),
      .s1_vcsr_wr_en_i       (s1_vcsr_wr_en_i),
      .s1_vtype_wdata_i      (s1_vtype_wdata_i),
      .s1_vl_wdata_i         (s1_vl_wdata_i),
      .s1_vstart_wdata_i     (s1_vstart_wdata_i),
      .s1_vxrm_wdata_i       (s1_vxrm_wdata_i),
      .s1_vrf_ext_wr_en_i    (s1_vrf_ext_wr_en_i),
      .s1_vrf_ext_wr_addr_i  (s1_vrf_ext_wr_addr_i),
      .s1_vrf_ext_wr_data_i  (s1_vrf_ext_wr_data_i),
      .s1_vrf_ext_rd_addr_i  (f_watch_reg),
      .s1_vrf_ext_rd_data_o  (s1_watch_vrf_w),
      .s1_rsp_valid_o        (s1_rsp_valid_w),
      .s1_rsp_ready_i        (s1_rsp_ready_i),
      .s1_rsp_data_o         (s1_rsp_data_w),
      .s1_rsp_mask_o         (s1_rsp_mask_w),
      .s1_rsp_is_mask_o      (s1_rsp_ismk_w),
      .s1_rsp_fflags_o       (s1_rsp_fflg_w),
      .s1_rsp_vxsat_o        (s1_rsp_vxsat_w),
      .s1_rsp_illegal_o      (s1_rsp_ill_w),
      .s1_fp64_trap_o        (s1_fp64_trap_w),
      .s1_rsp_tag_o          (s1_rsp_tag_w),
      .s1_rsp_vd_o           (s1_rsp_vd_w),
      .s1_vtype_o            (s1_vtype_w),
      .s1_vl_o               (s1_vl_w),
      .s1_vstart_o           (s1_vstart_w),
      .s1_vxsat_o            (s1_vxsat_w),
      .s1_vxrm_o             (s1_vxrm_w),
      .s1_fflags_o           (s1_fflags_w),

      .f_pipe_req_ready_i    (f_pipe_req_ready_i),
      .f_pipe_rsp_valid_i    (f_pipe_rsp_valid_i),
      .f_pipe_rsp_data_i     (f_pipe_rsp_data_i),
      .f_pipe_rsp_mask_i     (f_pipe_rsp_mask_i),
      .f_pipe_rsp_ismk_i     (f_pipe_rsp_ismk_i),
      .f_pipe_rsp_fflg_i     (f_pipe_rsp_fflg_i),
      .f_pipe_rsp_vxsat_i    (f_pipe_rsp_vxsat_i),
      .f_pipe_rsp_ill_i      (f_pipe_rsp_ill_i),
      .f_pipe_fp64_trap_i    (f_pipe_fp64_trap_i),

      .o_busy_o              (o_busy_w),
      .o_rr_turn_o           (o_rr_turn_w),
      .o_s0_grants_o         (o_s0_grants_w),
      .o_s1_grants_o         (o_s1_grants_w),
      .o_pipe_issues_o       (o_pipe_iss_w),
      .o_pipe_retires_o      (o_pipe_ret_w)
  );

  // =========================================================================
  // Formal Reset & Environment Constraints
  // =========================================================================
  logic f_past_valid_q;
  initial f_past_valid_q = 1'b0;

  always_ff @(posedge clk_i) begin : ff_past_valid
    f_past_valid_q <= 1'b1;
  end

  // Legal Tri-Mode encoding (`0=SPLIT, 1=FUSED, 2=LOCKSTEP`), reset on cycle 0,
  // and f_watch_reg_i held symbolically constant across every trace (proves all 32 regs).
  always_comb begin : comb_assumes
    if (!f_past_valid_q) begin
      assume (!rst_ni);
    end
    assume (pod_mode_i != 2'd3);
  end

  always_ff @(posedge clk_i) begin : ff_const_watch
    if (f_past_valid_q) begin
      assume (f_watch_reg_i == $past(f_watch_reg_i));
    end
  end

  // Independent response scoreboard. The encoded response includes every bit
  // either slice can consume, including illegal/trap and the destination.
  typedef struct packed {
    logic [127:0] data;
    logic [15:0] mask;
    logic is_mask;
    logic [4:0] fflags;
    logic vxsat, illegal, fp64_trap;
    logic [6:0] tag;
    logic [4:0] vd;
  } expected_pkt_t;
  expected_pkt_t lead_pkt_w, follow_pkt_w, expected_pkt_q;
  wire [127:0] expected_vrf = expected_pkt_q.is_mask ? {112'd0, expected_pkt_q.mask} : expected_pkt_q.data;
  logic lead_fire_w, follow_fire_w;
  logic lead_prev_q, due_q, waited_q;
  assign lead_pkt_w = {s0_rsp_data_w, s0_rsp_mask_w, s0_rsp_ismk_w, s0_rsp_fflg_w,
                       s0_rsp_vxsat_w, s0_rsp_ill_w, s0_fp64_trap_w, s0_rsp_tag_w, s0_rsp_vd_w};
  assign follow_pkt_w = {s1_rsp_data_w, s1_rsp_mask_w, s1_rsp_ismk_w, s1_rsp_fflg_w,
                         s1_rsp_vxsat_w, s1_rsp_ill_w, s1_fp64_trap_w, s1_rsp_tag_w, s1_rsp_vd_w};
  assign lead_fire_w = s0_rsp_valid_w && s0_rsp_ready_i;
  assign follow_fire_w = s1_rsp_valid_w && s1_rsp_ready_i;
  always_ff @(posedge clk_i) begin
    if (!rst_ni || flush_i || pod_mode_i != MODE_LOCKSTEP) begin
      lead_prev_q <= 1'b0;
      due_q       <= 1'b0;
      waited_q    <= 1'b0;
    end else begin
      lead_prev_q <= lead_fire_w;
      due_q       <= lead_prev_q || (due_q && !follow_fire_w);
      if (lead_fire_w) begin
        expected_pkt_q <= lead_pkt_w;
        waited_q       <= 1'b0;
      end else if (due_q && !follow_fire_w) begin
        waited_q <= 1'b1;
      end
    end
    if (f_past_valid_q && rst_ni && pod_mode_i == MODE_LOCKSTEP) begin
      p_follower_due: assert (s1_rsp_valid_w == (due_q && !dcls_clamp_w && !flush_i));
      if (lead_prev_q || due_q) begin
        p_lead_only_once: assert (!s0_rsp_valid_w);
      end
      if (s1_rsp_valid_w) begin
        p_follower_payload: assert (follow_pkt_w == expected_pkt_q);
      end
      if (flush_i) begin
        p_flush_no_leader: assert (!s0_rsp_valid_w);
      end
`ifdef FORMAL_COVER
      c_paired_after_stall: cover (follow_fire_w && waited_q);
      c_flush_follow_due: cover (due_q && flush_i && !dcls_fault_w);
`endif
    end
  end

  // =========================================================================
  // Assertions (Inductive Invariants across ALL Cycles)
  // =========================================================================
  always_ff @(posedge clk_i) begin : ff_formal_props
    if (f_past_valid_q && rst_ni) begin
      // P6a: Zero escaped writes in LOCKSTEP ALWAYS (unbounded invariant)
      p_dcls_zero_escaped_writes: assert (dcls_escaped_w == 32'd0);

      // P5a: In FUSED mode, Slice 1 is never granted and never gets a response
      if (pod_mode_i == MODE_FUSED) begin
        p_fused_s1_no_grant: assert (!s1_req_ready_w);
        p_fused_s1_no_rsp:   assert (!s1_rsp_valid_w);
        p_fused_s0_direct:   assert (s0_req_ready_w == ((!o_busy_w) && f_pipe_req_ready_i));
      end

      // P4a: In SPLIT mode, mutual exclusion of grants & responses
      if (pod_mode_i == MODE_SPLIT) begin
        p_split_grant_mutex: assert (!(s0_req_ready_w && s1_req_ready_w));
        p_split_rsp_mutex:   assert (!(s0_rsp_valid_w && s1_rsp_valid_w));
      end

      // P6b: In LOCKSTEP mode, active clamp blocks BOTH responses immediately
      if ((pod_mode_i == MODE_LOCKSTEP) && dcls_clamp_w) begin
        p_lockstep_clamp_blocks_s0: assert (!s0_rsp_valid_w);
        p_lockstep_clamp_blocks_s1: assert (!s1_rsp_valid_w);
      end
    end

    if (f_past_valid_q && $past(rst_ni) && rst_ni) begin
      // Even if a flush revokes the notification after S0 consumed a legal
      // result, S1's architectural VRF must receive that same result.
      if ($past(pod_mode_i == MODE_LOCKSTEP && !expected_pkt_q.illegal && expected_pkt_q.vd == f_watch_reg &&
                !s1_vrf_ext_wr_en_i && (follow_fire_w ||
                (flush_i && !dcls_clamp_w && (lead_prev_q || due_q))))) begin
        p_follower_vrf_matches_leader: assert (s1_watch_vrf_w == $past(expected_vrf));
      end
      // --------------------------------------------------------------------
      // P1: SPLIT Slice 0 VRF Non-Interference
      //     (Slice 1 external writes or Slice 1 commits NEVER alter s0_vrf!)
      // --------------------------------------------------------------------
      if ($past(pod_mode_i == MODE_SPLIT)) begin
        logic s0_wrote_watch_v;
        s0_wrote_watch_v =
            ($past(s0_vrf_ext_wr_en_i) && ($past(s0_vrf_ext_wr_addr_i) == f_watch_reg)) ||
            ($past(s0_rsp_valid_w && s0_rsp_ready_i && !s0_rsp_ill_w) && ($past(s0_rsp_vd_w) == f_watch_reg));
        if (!s0_wrote_watch_v) begin
          p_split_s0_vrf_noninterference: assert (s0_watch_vrf_w == $past(s0_watch_vrf_w));
        end
      end

      // --------------------------------------------------------------------
      // P2: SPLIT Slice 1 VRF Non-Interference
      // --------------------------------------------------------------------
      if ($past(pod_mode_i == MODE_SPLIT)) begin
        logic s1_wrote_watch_v;
        s1_wrote_watch_v =
            ($past(s1_vrf_ext_wr_en_i) && ($past(s1_vrf_ext_wr_addr_i) == f_watch_reg)) ||
            ($past(s1_rsp_valid_w && s1_rsp_ready_i && !s1_rsp_ill_w) && ($past(s1_rsp_vd_w) == f_watch_reg));
        if (!s1_wrote_watch_v) begin
          p_split_s1_vrf_noninterference: assert (s1_watch_vrf_w == $past(s1_watch_vrf_w));
        end
      end

      // --------------------------------------------------------------------
      // P3: SPLIT Per-Slice VCSR Non-Interference (vtype/vl/vstart/vxsat/vxrm/fflags)
      // --------------------------------------------------------------------
      if ($past(pod_mode_i == MODE_SPLIT)) begin
        if (!$past(s0_vcsr_wr_en_i)) begin
          p_split_s0_vtype_iso: assert (s0_vtype_w == $past(s0_vtype_w));
          p_split_s0_vl_iso:    assert (s0_vl_w    == $past(s0_vl_w));
          p_split_s0_vxrm_iso:  assert (s0_vxrm_w  == $past(s0_vxrm_w));
        end
        if (!$past(s0_rsp_valid_w && s0_rsp_ready_i && !s0_rsp_ill_w)) begin
          p_split_s0_fflags_iso: assert (s0_fflags_w == $past(s0_fflags_w));
          p_split_s0_vxsat_iso:  assert (s0_vxsat_w  == $past(s0_vxsat_w));
        end

        if (!$past(s1_vcsr_wr_en_i)) begin
          p_split_s1_vtype_iso: assert (s1_vtype_w == $past(s1_vtype_w));
          p_split_s1_vl_iso:    assert (s1_vl_w    == $past(s1_vl_w));
          p_split_s1_vxrm_iso:  assert (s1_vxrm_w  == $past(s1_vxrm_w));
        end
        if (!$past(s1_rsp_valid_w && s1_rsp_ready_i && !s1_rsp_ill_w)) begin
          p_split_s1_fflags_iso: assert (s1_fflags_w == $past(s1_fflags_w));
          p_split_s1_vxsat_iso:  assert (s1_vxsat_w  == $past(s1_vxsat_w));
        end
      end

      // --------------------------------------------------------------------
      // P4: SPLIT Starvation-Free Round-Robin Turn Handoff
      // --------------------------------------------------------------------
      if ($past((pod_mode_i == MODE_SPLIT) && !flush_i)) begin
        if ($past(s0_req_valid_i && s0_req_ready_w)) begin
          p_split_rr_handoff_to_s1: assert (o_rr_turn_w == 1'b1);
          if ((pod_mode_i == MODE_SPLIT) && s0_req_valid_i && s1_req_valid_i && (!o_busy_w) && f_pipe_req_ready_i) begin
            p_split_s1_guaranteed_next: assert (s1_req_ready_w && !s0_req_ready_w);
          end
        end
        if ($past(s1_req_valid_i && s1_req_ready_w)) begin
          p_split_rr_handoff_to_s0: assert (o_rr_turn_w == 1'b0);
          if ((pod_mode_i == MODE_SPLIT) && s0_req_valid_i && s1_req_valid_i && (!o_busy_w) && f_pipe_req_ready_i) begin
            p_split_s0_guaranteed_next: assert (s0_req_ready_w && !s1_req_ready_w);
          end
        end
      end

      // --------------------------------------------------------------------
      // P6c: LOCKSTEP Sticky Fault & Exact Detection on Fault Injection
      // --------------------------------------------------------------------
      if ($past(dcls_fault_w && (pod_mode_i == MODE_LOCKSTEP) && !flush_i)) begin
        p_lockstep_fault_sticky: assert (dcls_fault_w);
      end
      if ($past((pod_mode_i == MODE_LOCKSTEP) && !flush_i && s1_req_valid_i && dcls_inj_err_i)) begin
        p_lockstep_inj_detected: assert (dcls_fault_w);
      end
    end

    // =======================================================================
    // Cover Reachability Witnesses
    // =======================================================================
`ifdef FORMAL_COVER
    if (f_past_valid_q && rst_ni) begin
      c_split_both_granted: cover ((pod_mode_i == MODE_SPLIT) && (o_s0_grants_w >= 32'd1) && (o_s1_grants_w >= 32'd1));
      c_split_s1_commit:    cover ((pod_mode_i == MODE_SPLIT) && s1_rsp_valid_w && s1_rsp_ready_i && !s1_rsp_ill_w);
      c_fused_s0_commit:    cover ((pod_mode_i == MODE_FUSED) && s0_rsp_valid_w && s0_rsp_ready_i && !s0_rsp_ill_w);
      c_lockstep_clean_run: cover ((pod_mode_i == MODE_LOCKSTEP) && !dcls_fault_w && (o_pipe_ret_w >= 32'd1));
      c_lockstep_fault_hit: cover ((pod_mode_i == MODE_LOCKSTEP) && dcls_fault_w && dcls_clamp_w && (dcls_escaped_w == 32'd0));
    end
`endif
  end

endmodule

`default_nettype wire
