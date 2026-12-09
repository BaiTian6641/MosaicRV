// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_pod_shared_vpu.sv -- Shared Single 1x128-bit VLEN=128 Pod VPU Arbiter
//                             (SPLIT / FUSED / D=2 DCLS LOCKSTEP).
//
// Wraps EXACTLY ONE canonical `mosaic_vpu_pipe128` (`VPU_LANES=1, VLEN=128,
// ELEN=64, INTERNAL_VRF=0`) shared across Slice 0 and Slice 1 of a `W2 Pod`
// (`2xW1 <-> 1xW2 <-> D=2 DCLS`), delivering ~50% VPU datapath area reduction
// versus duplicating two dedicated VPUs while enforcing hardware-isolated
// per-slice vector state:
//   * Two strictly isolated 32x128-bit per-slice VRF banks (`s0_vrf_q`,
//     `s1_vrf_q`) and two strictly isolated per-slice architectural VCSR sets
//     (`vtype`, `vl`, `vstart`, `vxsat`, `vxrm`, `fflags`).
//   * MODE_SPLIT (2'd0): Starvation-free fair round-robin arbiter serving
//     concurrent Slice 0 and Slice 1 vector streams with deterministic tag-based
//     response routing and zero cross-slice VRF/VCSR leakage.
//   * MODE_FUSED (2'd1): Zero-stall direct Slice 0 ownership (no arbitration
//     overhead; Slice 1 gated).
//   * MODE_LOCKSTEP (2'd2): D=2 temporal-skew DCLS lockstep comparator checking
//     Slice 0 (delayed by DCLS_SKEW cycles) against Slice 1 (live) BEFORE
//     dispatching to the shared VPU or committing any VRF write, clamping
//     immediately on any mismatch (`dcls_escaped_writes == 0`).
//
// Active negative-control mutants (NONE defined in shipping builds):
//   - MOSAIC_SHARED_VPU_MUTANT_CROSS_WRITE
//   - MOSAIC_SHARED_VPU_MUTANT_STARVE_S1
//   - MOSAIC_SHARED_VPU_MUTANT_SKIP_DCLS
//   - MOSAIC_SHARED_VPU_MUTANT_EARLY_FOLLOWER
//
// Zero `$dlatch`, zero `$div`/`$mod`, Verilator `-Wall` and `slang-tidy` clean.
// ============================================================================

`ifndef MOSAIC_POD_SHARED_VPU_SV_
`define MOSAIC_POD_SHARED_VPU_SV_

`default_nettype none

module mosaic_pod_shared_vpu #(
    parameter int unsigned VLEN                 = 128,
    parameter int unsigned ELEN                 = 64,
    parameter int unsigned VEC_FP64_MODE        = 0,    // 0: TRAP (zero FP64 HW); 1: SPLIT_2PHASE
    parameter int unsigned DCLS_SKEW            = 2,    // Temporal skew cycles in LOCKSTEP mode
    parameter bit          FORMAL_ABSTRACT_PIPE = 1'b0, // 0 in ALL sim/synth; 1 ONLY for formal SBY
    localparam int unsigned DATA_W              = 128,
    localparam int unsigned MASK_W              = 16,
    localparam int unsigned VL_W                = $clog2(VLEN) + 1,
    localparam int unsigned IDX_W               = $clog2(VLEN)
) (
    input  logic                clk_i,
    input  logic                rst_ni,
    input  logic                flush_i,

    // --------------------------------------------------- Pod Tri-Mode Control
    input  logic [1:0]          pod_mode_i,         // 0=SPLIT, 1=FUSED, 2=LOCKSTEP
    input  logic                dcls_inj_err_i = 1'b0, // Online BIST fault-injection hook
    output logic                dcls_fault_o,
    output logic                dcls_clamp_o,
    output logic [31:0]         dcls_fault_cnt_o,
    output logic [31:0]         dcls_escaped_writes_o,

    // --------------------------------------------------------- Slice 0 Request
    input  logic                s0_req_valid_i,
    output logic                s0_req_ready_o,
    input  logic                s0_req_is_fp_i,
    input  logic                s0_req_is_wasm_i,
    input  logic [1:0]          s0_req_fp_fmt_i,
    input  logic [5:0]          s0_req_op_i,
    input  logic [1:0]          s0_req_form_i,
    input  logic [2:0]          s0_req_frm_i,
    input  logic                s0_req_mask_en_i,
    input  logic [4:0]          s0_req_vd_i,
    input  logic [4:0]          s0_req_vs1_i,
    input  logic [4:0]          s0_req_vs2_i,
    input  logic [63:0]         s0_req_scalar_i,
    input  logic [6:0]          s0_req_tag_i,

    // Slice 0 VCSR write & external VRF load/store port
    input  logic                s0_vcsr_wr_en_i,
    input  logic [63:0]         s0_vtype_wdata_i,
    input  logic [VL_W-1:0]     s0_vl_wdata_i,
    input  logic [IDX_W-1:0]    s0_vstart_wdata_i,
    input  logic [1:0]          s0_vxrm_wdata_i,
    input  logic                s0_vrf_ext_wr_en_i,
    input  logic [4:0]          s0_vrf_ext_wr_addr_i,
    input  logic [DATA_W-1:0]   s0_vrf_ext_wr_data_i,
    input  logic [4:0]          s0_vrf_ext_rd_addr_i,
    output logic [DATA_W-1:0]   s0_vrf_ext_rd_data_o,

    // Slice 0 Response & VCSR observability
    output logic                s0_rsp_valid_o,
    input  logic                s0_rsp_ready_i,
    output logic [DATA_W-1:0]   s0_rsp_data_o,
    output logic [MASK_W-1:0]   s0_rsp_mask_o,
    output logic                s0_rsp_is_mask_o,
    output logic [4:0]          s0_rsp_fflags_o,
    output logic                s0_rsp_vxsat_o,
    output logic                s0_rsp_illegal_o,
    output logic                s0_fp64_trap_o,
    output logic [6:0]          s0_rsp_tag_o,
    output logic [4:0]          s0_rsp_vd_o,
    output logic [63:0]         s0_vtype_o,
    output logic [VL_W-1:0]     s0_vl_o,
    output logic [IDX_W-1:0]    s0_vstart_o,
    output logic                s0_vxsat_o,
    output logic [1:0]          s0_vxrm_o,
    output logic [4:0]          s0_fflags_o,

    // --------------------------------------------------------- Slice 1 Request
    input  logic                s1_req_valid_i,
    output logic                s1_req_ready_o,
    input  logic                s1_req_is_fp_i,
    input  logic                s1_req_is_wasm_i,
    input  logic [1:0]          s1_req_fp_fmt_i,
    input  logic [5:0]          s1_req_op_i,
    input  logic [1:0]          s1_req_form_i,
    input  logic [2:0]          s1_req_frm_i,
    input  logic                s1_req_mask_en_i,
    input  logic [4:0]          s1_req_vd_i,
    input  logic [4:0]          s1_req_vs1_i,
    input  logic [4:0]          s1_req_vs2_i,
    input  logic [63:0]         s1_req_scalar_i,
    input  logic [6:0]          s1_req_tag_i,

    // Slice 1 VCSR write & external VRF load/store port
    input  logic                s1_vcsr_wr_en_i,
    input  logic [63:0]         s1_vtype_wdata_i,
    input  logic [VL_W-1:0]     s1_vl_wdata_i,
    input  logic [IDX_W-1:0]    s1_vstart_wdata_i,
    input  logic [1:0]          s1_vxrm_wdata_i,
    input  logic                s1_vrf_ext_wr_en_i,
    input  logic [4:0]          s1_vrf_ext_wr_addr_i,
    input  logic [DATA_W-1:0]   s1_vrf_ext_wr_data_i,
    input  logic [4:0]          s1_vrf_ext_rd_addr_i,
    output logic [DATA_W-1:0]   s1_vrf_ext_rd_data_o,

    // Slice 1 Response & VCSR observability
    output logic                s1_rsp_valid_o,
    input  logic                s1_rsp_ready_i,
    output logic [DATA_W-1:0]   s1_rsp_data_o,
    output logic [MASK_W-1:0]   s1_rsp_mask_o,
    output logic                s1_rsp_is_mask_o,
    output logic [4:0]          s1_rsp_fflags_o,
    output logic                s1_rsp_vxsat_o,
    output logic                s1_rsp_illegal_o,
    output logic                s1_fp64_trap_o,
    output logic [6:0]          s1_rsp_tag_o,
    output logic [4:0]          s1_rsp_vd_o,
    output logic [63:0]         s1_vtype_o,
    output logic [VL_W-1:0]     s1_vl_o,
    output logic [IDX_W-1:0]    s1_vstart_o,
    output logic                s1_vxsat_o,
    output logic [1:0]          s1_vxrm_o,
    output logic [4:0]          s1_fflags_o,

    // ----------------------------------------- Abstract Pipe Hooks (Formal Only)
    input  logic                f_pipe_req_ready_i = 1'b1,
    input  logic                f_pipe_rsp_valid_i = 1'b0,
    input  logic [DATA_W-1:0]   f_pipe_rsp_data_i  = '0,
    input  logic [MASK_W-1:0]   f_pipe_rsp_mask_i  = '0,
    input  logic                f_pipe_rsp_ismk_i  = 1'b0,
    input  logic [4:0]          f_pipe_rsp_fflg_i  = 5'd0,
    input  logic                f_pipe_rsp_vxsat_i = 1'b0,
    input  logic                f_pipe_rsp_ill_i   = 1'b0,
    input  logic                f_pipe_fp64_trap_i = 1'b0,

    // ------------------------------------------------------ Shared VPU Counters
    output logic                o_busy_o,
    output logic                o_rr_turn_o,
    output logic [31:0]         o_s0_grants_o,
    output logic [31:0]         o_s1_grants_o,
    output logic [31:0]         o_pipe_issues_o,
    output logic [31:0]         o_pipe_retires_o
);

  // =========================================================================
  // 1. Mode Constants & Parameter Sanity
  // =========================================================================
  localparam logic [1:0] MODE_SPLIT    = 2'd0;
  localparam logic [1:0] MODE_FUSED    = 2'd1;
  localparam logic [1:0] MODE_LOCKSTEP = 2'd2;

  if ((VLEN != 128) || (ELEN != 64)) begin : g_bad_vlen
    $error("mosaic_pod_shared_vpu: VLEN must be 128 and ELEN must be 64");
  end
  if ((DCLS_SKEW < 1) || (DCLS_SKEW > 8)) begin : g_bad_skew
    $error("mosaic_pod_shared_vpu: DCLS_SKEW must be in 1..8");
  end

  // =========================================================================
  // 2. Strictly Isolated Per-Slice VRF Banks (2x 32x128b) & Per-Slice VCSRs
  // =========================================================================
  logic [DATA_W-1:0] s0_vrf_q [0:31];
  logic [DATA_W-1:0] s1_vrf_q [0:31];

  logic [63:0]       s0_vtype_q,  s1_vtype_q;
  logic [VL_W-1:0]   s0_vl_q,     s1_vl_q;
  logic [IDX_W-1:0]  s0_vstart_q, s1_vstart_q;
  logic              s0_vxsat_q,  s1_vxsat_q;
  logic [1:0]        s0_vxrm_q,   s1_vxrm_q;
  logic [4:0]        s0_fflags_q, s1_fflags_q;

  assign s0_vtype_o  = s0_vtype_q;
  assign s0_vl_o     = s0_vl_q;
  assign s0_vstart_o = s0_vstart_q;
  assign s0_vxsat_o  = s0_vxsat_q;
  assign s0_vxrm_o   = s0_vxrm_q;
  assign s0_fflags_o = s0_fflags_q;

  assign s1_vtype_o  = s1_vtype_q;
  assign s1_vl_o     = s1_vl_q;
  assign s1_vstart_o = s1_vstart_q;
  assign s1_vxsat_o  = s1_vxsat_q;
  assign s1_vxrm_o   = s1_vxrm_q;
  assign s1_fflags_o = s1_fflags_q;

  // External debug / LSU readback ports (strictly per-slice)
  assign s0_vrf_ext_rd_data_o = s0_vrf_q[s0_vrf_ext_rd_addr_i];
  assign s1_vrf_ext_rd_data_o = s1_vrf_q[s1_vrf_ext_rd_addr_i];

  // Local slice VRF operand reads (strictly per-slice, zero cross-bank muxing)
  logic [DATA_W-1:0] s0_vs2_val_c, s0_vs1_val_c, s0_vd_old_c;
  logic [MASK_W-1:0] s0_vmask_c;
  logic [DATA_W-1:0] s1_vs2_val_c, s1_vs1_val_c, s1_vd_old_c;
  logic [MASK_W-1:0] s1_vmask_c;

  assign s0_vs2_val_c = s0_vrf_q[s0_req_vs2_i];
  assign s0_vs1_val_c = s0_vrf_q[s0_req_vs1_i];
  assign s0_vd_old_c  = s0_vrf_q[s0_req_vd_i];
  assign s0_vmask_c   = s0_vrf_q[5'd0][MASK_W-1:0];

  assign s1_vs2_val_c = s1_vrf_q[s1_req_vs2_i];
  assign s1_vs1_val_c = s1_vrf_q[s1_req_vs1_i];
  assign s1_vd_old_c  = s1_vrf_q[s1_req_vd_i];
  assign s1_vmask_c   = s1_vrf_q[5'd0][MASK_W-1:0];

  // =========================================================================
  // 3. D=2 DCLS Lockstep Request Skew Buffer & Pre-Publication Comparator
  // =========================================================================
  typedef struct packed {
    logic              valid;
    logic              is_fp;
    logic              is_wasm;
    logic [1:0]        fp_fmt;
    logic [5:0]        op;
    logic [1:0]        form;
    logic [2:0]        vsew;
    logic              vta;
    logic              vma;
    logic [1:0]        vxrm;
    logic [2:0]        frm;
    logic [VL_W-1:0]   vl;
    logic [IDX_W-1:0]  vstart;
    logic              mask_en;
    logic [4:0]        vd;
    logic [4:0]        vs1;
    logic [4:0]        vs2;
    logic [63:0]       scalar;
    logic [DATA_W-1:0] vs2_data;
    logic [DATA_W-1:0] vs1_data;
    logic [DATA_W-1:0] vd_old;
    logic [MASK_W-1:0] vmask;
    logic [6:0]        tag;
  } vpu_req_pkt_t;

  vpu_req_pkt_t s0_pkt_c, s1_pkt_c;

  always_comb begin : comb_pack_pkts
    s0_pkt_c          = '0;
    s0_pkt_c.valid    = s0_req_valid_i;
    s0_pkt_c.is_fp    = s0_req_is_fp_i;
    s0_pkt_c.is_wasm  = s0_req_is_wasm_i;
    s0_pkt_c.fp_fmt   = s0_req_fp_fmt_i;
    s0_pkt_c.op       = s0_req_op_i;
    s0_pkt_c.form     = s0_req_form_i;
    s0_pkt_c.vsew     = s0_vtype_q[5:3];
    s0_pkt_c.vta      = s0_vtype_q[6];
    s0_pkt_c.vma      = s0_vtype_q[7];
    s0_pkt_c.vxrm     = s0_vxrm_q;
    s0_pkt_c.frm      = s0_req_frm_i;
    s0_pkt_c.vl       = s0_vl_q;
    s0_pkt_c.vstart   = s0_vstart_q;
    s0_pkt_c.mask_en  = s0_req_mask_en_i;
    s0_pkt_c.vd       = s0_req_vd_i;
    s0_pkt_c.vs1      = s0_req_vs1_i;
    s0_pkt_c.vs2      = s0_req_vs2_i;
    s0_pkt_c.scalar   = s0_req_scalar_i;
    s0_pkt_c.vs2_data = s0_vs2_val_c;
    s0_pkt_c.vs1_data = s0_vs1_val_c;
    s0_pkt_c.vd_old   = s0_vd_old_c;
    s0_pkt_c.vmask    = s0_vmask_c;
    s0_pkt_c.tag      = s0_req_tag_i;

    s1_pkt_c          = '0;
    s1_pkt_c.valid    = s1_req_valid_i;
    s1_pkt_c.is_fp    = s1_req_is_fp_i;
    s1_pkt_c.is_wasm  = s1_req_is_wasm_i;
    s1_pkt_c.fp_fmt   = s1_req_fp_fmt_i;
    s1_pkt_c.op       = s1_req_op_i;
    s1_pkt_c.form     = s1_req_form_i;
    s1_pkt_c.vsew     = s1_vtype_q[5:3];
    s1_pkt_c.vta      = s1_vtype_q[6];
    s1_pkt_c.vma      = s1_vtype_q[7];
    s1_pkt_c.vxrm     = s1_vxrm_q;
    s1_pkt_c.frm      = s1_req_frm_i;
    s1_pkt_c.vl       = s1_vl_q;
    s1_pkt_c.vstart   = s1_vstart_q;
    s1_pkt_c.mask_en  = s1_req_mask_en_i;
    s1_pkt_c.vd       = s1_req_vd_i;
    s1_pkt_c.vs1      = s1_req_vs1_i;
    s1_pkt_c.vs2      = s1_req_vs2_i;
    s1_pkt_c.scalar   = s1_req_scalar_i;
    s1_pkt_c.vs2_data = s1_vs2_val_c;
    s1_pkt_c.vs1_data = s1_vs1_val_c;
    s1_pkt_c.vd_old   = s1_vd_old_c;
    s1_pkt_c.vmask    = s1_vmask_c;
    s1_pkt_c.tag      = s1_req_tag_i;
  end

  // DCLS skew shift register holding Slice 0 requests for DCLS_SKEW cycles
  vpu_req_pkt_t dcls_s0_pipe_q [0:DCLS_SKEW-1];
  logic         dcls_fault_q;
  logic [31:0]  dcls_fault_cnt_q;
  logic [31:0]  dcls_escaped_q;

  vpu_req_pkt_t dcls_s0_delayed_c;
  assign dcls_s0_delayed_c = dcls_s0_pipe_q[DCLS_SKEW-1];

  logic dcls_any_valid_c;
  logic dcls_raw_mismatch_c;
  logic dcls_mismatch_c;

  assign dcls_any_valid_c = (pod_mode_i == MODE_LOCKSTEP) &&
                            (dcls_s0_delayed_c.valid || s1_pkt_c.valid);
  assign dcls_raw_mismatch_c = (dcls_s0_delayed_c != s1_pkt_c) || dcls_inj_err_i;

`ifdef MOSAIC_SHARED_VPU_MUTANT_SKIP_DCLS
  // NEGATIVE CONTROL MUTANT: suppresses DCLS mismatch detection!
  assign dcls_mismatch_c = 1'b0;
`else
  assign dcls_mismatch_c = dcls_any_valid_c && dcls_raw_mismatch_c;
`endif

  assign dcls_fault_o          = dcls_fault_q || dcls_mismatch_c;
  assign dcls_clamp_o          = (pod_mode_i == MODE_LOCKSTEP) && (dcls_fault_q || dcls_mismatch_c);
  assign dcls_fault_cnt_o      = dcls_fault_cnt_q;
  assign dcls_escaped_writes_o = dcls_escaped_q;

  // =========================================================================
  // 4. Fair Round-Robin Arbiter (SPLIT) / Direct Bypass (FUSED) / DCLS Gate
  // =========================================================================
  logic        rr_turn_q; // 0 = S0 priority, 1 = S1 priority
  logic [31:0] s0_grants_q, s1_grants_q;

  logic        pipe_req_valid_c;
  logic        pipe_req_ready_w;
  logic        grant_s0_c, grant_s1_c, grant_ls_c;
  vpu_req_pkt_t pipe_req_pkt_c;
  logic [7:0]  pipe_req_tag_c;

  always_comb begin : comb_arbiter
    grant_s0_c       = 1'b0;
    grant_s1_c       = 1'b0;
    grant_ls_c       = 1'b0;
    s0_req_ready_o   = 1'b0;
    s1_req_ready_o   = 1'b0;
    pipe_req_valid_c = 1'b0;
    pipe_req_pkt_c   = s0_pkt_c;
    pipe_req_tag_c   = {1'b0, s0_pkt_c.tag};

    unique case (pod_mode_i)
      MODE_SPLIT: begin
        if (s0_req_valid_i && s1_req_valid_i) begin
          if (rr_turn_q == 1'b0) begin
            grant_s0_c       = pipe_req_ready_w;
            s0_req_ready_o   = pipe_req_ready_w;
            pipe_req_valid_c = 1'b1;
            pipe_req_pkt_c   = s0_pkt_c;
            pipe_req_tag_c   = {1'b0, s0_pkt_c.tag};
          end else begin
            grant_s1_c       = pipe_req_ready_w;
            s1_req_ready_o   = pipe_req_ready_w;
            pipe_req_valid_c = 1'b1;
            pipe_req_pkt_c   = s1_pkt_c;
            pipe_req_tag_c   = {1'b1, s1_pkt_c.tag};
          end
        end else if (s0_req_valid_i) begin
          grant_s0_c       = pipe_req_ready_w;
          s0_req_ready_o   = pipe_req_ready_w;
          pipe_req_valid_c = 1'b1;
          pipe_req_pkt_c   = s0_pkt_c;
          pipe_req_tag_c   = {1'b0, s0_pkt_c.tag};
        end else if (s1_req_valid_i) begin
          grant_s1_c       = pipe_req_ready_w;
          s1_req_ready_o   = pipe_req_ready_w;
          pipe_req_valid_c = 1'b1;
          pipe_req_pkt_c   = s1_pkt_c;
          pipe_req_tag_c   = {1'b1, s1_pkt_c.tag};
        end
      end

      MODE_FUSED: begin
        // Zero-stall direct Slice 0 ownership
        grant_s0_c       = s0_req_valid_i && pipe_req_ready_w;
        s0_req_ready_o   = pipe_req_ready_w;
        s1_req_ready_o   = 1'b0;
        pipe_req_valid_c = s0_req_valid_i;
        pipe_req_pkt_c   = s0_pkt_c;
        pipe_req_tag_c   = {1'b0, s0_pkt_c.tag};
      end

      MODE_LOCKSTEP: begin
        // Pre-publication D=2 DCLS check BEFORE dispatch into shared VPU
        s0_req_ready_o = pipe_req_ready_w && !dcls_fault_q && !dcls_mismatch_c;
        s1_req_ready_o = pipe_req_ready_w && !dcls_fault_q && !dcls_mismatch_c;
        if (dcls_s0_delayed_c.valid && s1_pkt_c.valid && !dcls_fault_q && !dcls_mismatch_c) begin
          grant_ls_c       = pipe_req_ready_w;
          pipe_req_valid_c = 1'b1;
          pipe_req_pkt_c   = dcls_s0_delayed_c;
          pipe_req_tag_c   = {1'b0, dcls_s0_delayed_c.tag};
        end
      end

      default: begin
        // Safe idle
      end
    endcase
  end

  assign o_rr_turn_o   = rr_turn_q;
  assign o_s0_grants_o = s0_grants_q;
  assign o_s1_grants_o = s1_grants_q;

  // =========================================================================
  // 5. Single Shared Canonical `mosaic_vpu_pipe128` Execution Pipe
  // =========================================================================
  logic                pipe_rsp_valid_w;
  logic                pipe_rsp_ready_c;
  logic [DATA_W-1:0]   pipe_rsp_data_w;
  logic [MASK_W-1:0]   pipe_rsp_mask_w;
  logic                pipe_rsp_is_mask_w;
  logic [4:0]          pipe_rsp_fflags_w;
  logic                pipe_rsp_vxsat_w;
  logic                pipe_rsp_illegal_w;
  logic                pipe_fp64_trap_w;
  logic [7:0]          pipe_rsp_tag_w;
  logic [4:0]          pipe_rsp_vd_w;
  logic                pipe_busy_w;
  logic [31:0]         pipe_issue_cnt_w;
  logic [31:0]         pipe_retire_cnt_w;

`ifndef FORMAL
  if (!FORMAL_ABSTRACT_PIPE) begin : g_real_vpu_pipe128
    /* verilator lint_off UNUSEDSIGNAL */
    logic         vrf_ext_rd_v_unused_w;
    logic [127:0] vrf_ext_rd_d_unused_w;
    logic [31:0]  fpu_issue_unused_w;
    logic [7:0]   fpu_lat_unused_w;
    /* verilator lint_on UNUSEDSIGNAL */

    mosaic_vpu_pipe128 #(
        .VPU_LANES     (1),
        .VLEN          (VLEN),
        .ELEN          (ELEN),
        .INTERNAL_VRF  (1'b0),
        .VEC_FP64_MODE (VEC_FP64_MODE)
    ) u_shared_vpu_pipe128 (
        .clk_i              (clk_i),
        .rst_i              (!rst_ni),
        .flush_i            (flush_i),
        .req_valid_i        (pipe_req_valid_c),
        .req_ready_o        (pipe_req_ready_w),
        .req_is_fp_i        (pipe_req_pkt_c.is_fp),
        .req_is_wasm_i      (pipe_req_pkt_c.is_wasm),
        .req_fp_fmt_i       (pipe_req_pkt_c.fp_fmt),
        .req_op_i           (pipe_req_pkt_c.op),
        .req_form_i         (pipe_req_pkt_c.form),
        .req_vsew_i         (pipe_req_pkt_c.vsew),
        .req_vta_i          (pipe_req_pkt_c.vta),
        .req_vma_i          (pipe_req_pkt_c.vma),
        .req_vxrm_i         (pipe_req_pkt_c.vxrm),
        .req_frm_i          (pipe_req_pkt_c.frm),
        .req_vl_i           (pipe_req_pkt_c.vl),
        .req_vstart_i       (pipe_req_pkt_c.vstart),
        .req_elem_base_i    ({IDX_W{1'b0}}),
        .req_mask_en_i      (pipe_req_pkt_c.mask_en),
        .req_use_vrf_i      (1'b0),
        .req_vd_i           (pipe_req_pkt_c.vd),
        .req_vs1_i          (pipe_req_pkt_c.vs1),
        .req_vs2_i          (pipe_req_pkt_c.vs2),
        .req_scalar_i       (pipe_req_pkt_c.scalar),
        .req_vs2_data_i     (pipe_req_pkt_c.vs2_data),
        .req_vs1_data_i     (pipe_req_pkt_c.vs1_data),
        .req_vd_old_data_i  (pipe_req_pkt_c.vd_old),
        .req_mask_i         (pipe_req_pkt_c.vmask),
        .req_tag_i          (pipe_req_tag_c),
        .vrf_ext_wr_en_i    (1'b0),
        .vrf_ext_wr_addr_i  (5'd0),
        .vrf_ext_wr_data_i  (128'd0),
        .vrf_ext_rd_en_i    (1'b0),
        .vrf_ext_rd_addr_i  (5'd0),
        .vrf_ext_rd_valid_o (vrf_ext_rd_v_unused_w),
        .vrf_ext_rd_data_o  (vrf_ext_rd_d_unused_w),
        .rsp_valid_o        (pipe_rsp_valid_w),
        .rsp_ready_i        (pipe_rsp_ready_c),
        .rsp_data_o         (pipe_rsp_data_w),
        .rsp_mask_o         (pipe_rsp_mask_w),
        .rsp_is_mask_o      (pipe_rsp_is_mask_w),
        .rsp_fflags_o       (pipe_rsp_fflags_w),
        .rsp_vxsat_o        (pipe_rsp_vxsat_w),
        .rsp_illegal_o      (pipe_rsp_illegal_w),
        .fp64_trap_o        (pipe_fp64_trap_w),
        .rsp_tag_o          (pipe_rsp_tag_w),
        .rsp_vd_o           (pipe_rsp_vd_w),
        .o_busy_o           (pipe_busy_w),
        .o_issue_cnt_o      (pipe_issue_cnt_w),
        .o_retire_cnt_o     (pipe_retire_cnt_w),
        .o_fpu_issue_cnt_o  (fpu_issue_unused_w),
        .o_fpu_latency_o    (fpu_lat_unused_w)
    );
  end else
`endif
  begin : g_formal_abstract_pipe
    // Unconstrained 1-entry tag/vd-preserving abstract pipe for unbounded SBY prove:
    // proves isolation & DCLS properties for ALL arbitrary result data/flags/delays!
    logic        fp_inflight_q;
    logic [7:0]  fp_tag_q;
    logic [4:0]  fp_vd_q;
    logic [31:0] fp_iss_q, fp_ret_q;

    assign pipe_req_ready_w   = (!fp_inflight_q) && f_pipe_req_ready_i;
    assign pipe_rsp_valid_w   = fp_inflight_q && f_pipe_rsp_valid_i;
    assign pipe_rsp_data_w    = f_pipe_rsp_data_i;
    assign pipe_rsp_mask_w    = f_pipe_rsp_mask_i;
    assign pipe_rsp_is_mask_w = f_pipe_rsp_ismk_i;
    assign pipe_rsp_fflags_w  = f_pipe_rsp_fflg_i;
    assign pipe_rsp_vxsat_w   = f_pipe_rsp_vxsat_i;
    assign pipe_rsp_illegal_w = f_pipe_rsp_ill_i;
    assign pipe_fp64_trap_w   = f_pipe_fp64_trap_i;
    assign pipe_rsp_tag_w     = fp_tag_q;
    assign pipe_rsp_vd_w      = fp_vd_q;
    assign pipe_busy_w        = fp_inflight_q;
    assign pipe_issue_cnt_w   = fp_iss_q;
    assign pipe_retire_cnt_w  = fp_ret_q;

    always_ff @(posedge clk_i) begin : ff_formal_pipe
      if (!rst_ni || flush_i) begin
        fp_inflight_q <= 1'b0;
        fp_tag_q      <= 8'd0;
        fp_vd_q       <= 5'd0;
        fp_iss_q      <= 32'd0;
        fp_ret_q      <= 32'd0;
      end else begin
        if (pipe_rsp_valid_w && pipe_rsp_ready_c) begin
          fp_inflight_q <= 1'b0;
          fp_ret_q      <= fp_ret_q + 32'd1;
        end else if (pipe_req_valid_c && pipe_req_ready_w) begin
          fp_inflight_q <= 1'b1;
          fp_tag_q      <= pipe_req_tag_c;
          fp_vd_q       <= pipe_req_pkt_c.vd;
          fp_iss_q      <= fp_iss_q + 32'd1;
        end
      end
    end
  end

  assign o_pipe_issues_o  = pipe_issue_cnt_w;
  assign o_pipe_retires_o = pipe_retire_cnt_w;

  // =========================================================================
  // 6. Strict Owner-Tagged Response Routing & Per-Slice Commit Writeback
  // =========================================================================
  logic rsp_owner_c;
  assign rsp_owner_c = pipe_rsp_tag_w[7];

  typedef struct packed {
    logic [DATA_W-1:0] data;
    logic [MASK_W-1:0] mask;
    logic              is_mask;
    logic [4:0]        fflags;
    logic              vxsat;
    logic              illegal;
    logic              fp64_trap;
    logic [6:0]        tag;
    logic [4:0]        vd;
  } vpu_rsp_pkt_t;

  localparam int unsigned LS_DELAY_W = $clog2(DCLS_SKEW + 1);
  logic [LS_DELAY_W-1:0] ls_delay_q;
  vpu_rsp_pkt_t          pipe_rsp_pkt_c, ls_follower_q, s1_rsp_pkt_c;
  logic                  lockstep_c, rsp_enable_c, ls_pending_c, ls_lead_fire_c;

  assign lockstep_c    = pod_mode_i == MODE_LOCKSTEP;
  assign ls_pending_c  = ls_delay_q != '0;
  assign rsp_enable_c  = rst_ni && !flush_i && !dcls_clamp_o && (pod_mode_i != 2'd3);
  assign o_busy_o      = pipe_busy_w || (lockstep_c && ls_pending_c);
  assign pipe_rsp_pkt_c = {pipe_rsp_data_w, pipe_rsp_mask_w, pipe_rsp_is_mask_w,
                           pipe_rsp_fflags_w, pipe_rsp_vxsat_w, pipe_rsp_illegal_w,
                           pipe_fp64_trap_w, pipe_rsp_tag_w[6:0], pipe_rsp_vd_w};

  // Each W1 has one outstanding vector instruction. In lockstep the head leaves
  // the execution FIFO once, when S0 accepts it. A private copy serves S1
  // DCLS_SKEW clocks later and remains stable through independent backpressure.
  assign pipe_rsp_ready_c = rsp_enable_c &&
      (lockstep_c ? (!ls_pending_c && s0_rsp_ready_i) :
       ((rsp_owner_c == 1'b0) ? s0_rsp_ready_i : s1_rsp_ready_i));
  assign s0_rsp_valid_o = pipe_rsp_valid_w && rsp_enable_c &&
                          (lockstep_c ? !ls_pending_c : !rsp_owner_c);
  assign ls_lead_fire_c = lockstep_c && s0_rsp_valid_o && s0_rsp_ready_i;

  always_ff @(posedge clk_i) begin
    if (!rst_ni || flush_i || !lockstep_c) begin
      ls_delay_q <= '0;
    end else if (ls_lead_fire_c) begin
      ls_delay_q <= LS_DELAY_W'(DCLS_SKEW);
    end else if (ls_delay_q > LS_DELAY_W'(1)) begin
      ls_delay_q <= ls_delay_q - LS_DELAY_W'(1);
    end else if (s1_rsp_valid_o && s1_rsp_ready_i) begin
      ls_delay_q <= '0;
    end
    if (ls_lead_fire_c) ls_follower_q <= pipe_rsp_pkt_c;
  end

  assign s0_rsp_data_o    = pipe_rsp_data_w;
  assign s0_rsp_mask_o    = pipe_rsp_mask_w;
  assign s0_rsp_is_mask_o = pipe_rsp_is_mask_w;
  assign s0_rsp_fflags_o  = pipe_rsp_fflags_w;
  assign s0_rsp_vxsat_o   = pipe_rsp_vxsat_w;
  assign s0_rsp_illegal_o = pipe_rsp_illegal_w;
  assign s0_fp64_trap_o   = pipe_fp64_trap_w;
  assign s0_rsp_tag_o     = pipe_rsp_tag_w[6:0];
  assign s0_rsp_vd_o      = pipe_rsp_vd_w;

  logic ls_follower_due_c;
`ifdef MOSAIC_SHARED_VPU_MUTANT_EARLY_FOLLOWER
  assign ls_follower_due_c = pipe_rsp_valid_w;
`else
  assign ls_follower_due_c = ls_delay_q == LS_DELAY_W'(1);
`endif
  assign s1_rsp_valid_o   = rsp_enable_c &&
      (lockstep_c ? ls_follower_due_c :
       (pipe_rsp_valid_w && (pod_mode_i == MODE_SPLIT) && rsp_owner_c));
  assign s1_rsp_pkt_c     = lockstep_c ? ls_follower_q : pipe_rsp_pkt_c;
  assign s1_rsp_data_o    = s1_rsp_pkt_c.data;
  assign s1_rsp_mask_o    = s1_rsp_pkt_c.mask;
  assign s1_rsp_is_mask_o = s1_rsp_pkt_c.is_mask;
  assign s1_rsp_fflags_o  = s1_rsp_pkt_c.fflags;
  assign s1_rsp_vxsat_o   = s1_rsp_pkt_c.vxsat;
  assign s1_rsp_illegal_o = s1_rsp_pkt_c.illegal;
  assign s1_fp64_trap_o   = s1_rsp_pkt_c.fp64_trap && s1_rsp_valid_o;
  assign s1_rsp_tag_o     = s1_rsp_pkt_c.tag;
  assign s1_rsp_vd_o      = s1_rsp_pkt_c.vd;

  logic s0_pipe_commit_c, s1_pipe_commit_c, ls_flush_commit_c;
  assign s0_pipe_commit_c = s0_rsp_valid_o && s0_rsp_ready_i && !pipe_rsp_illegal_w;
  // A flush cancels outstanding notifications. If the leader already retired a
  // legal result, finish its mirrored architectural write before dropping the
  // notification. W2 ordinarily changes mode only after both slices drain.
  assign ls_flush_commit_c = lockstep_c && ls_pending_c && flush_i && !dcls_clamp_o;
  assign s1_pipe_commit_c = ((s1_rsp_valid_o && s1_rsp_ready_i) || ls_flush_commit_c) &&
                            !s1_rsp_pkt_c.illegal;

  // Compute formatted VRF write data (mask result lives in low MASK_W bits of vd)
  logic [DATA_W-1:0] rsp_vrf_wdata_c, s1_vrf_wdata_c;
  assign rsp_vrf_wdata_c = pipe_rsp_is_mask_w
                         ? {{(DATA_W-MASK_W){1'b0}}, pipe_rsp_mask_w}
                         : pipe_rsp_data_w;
  assign s1_vrf_wdata_c = s1_rsp_pkt_c.is_mask
                        ? {{(DATA_W-MASK_W){1'b0}}, s1_rsp_pkt_c.mask}
                        : s1_rsp_pkt_c.data;

  // =========================================================================
  // 7. Sequential State Updates (Isolated Per-Slice VRFs, VCSRs, RR, DCLS)
  // =========================================================================
  always_ff @(posedge clk_i) begin : ff_shared_vpu_state
    if (!rst_ni) begin
      rr_turn_q        <= 1'b0;
      s0_grants_q      <= 32'd0;
      s1_grants_q      <= 32'd0;
      dcls_fault_q     <= 1'b0;
      dcls_fault_cnt_q <= 32'd0;
      dcls_escaped_q   <= 32'd0;

      for (int unsigned d = 0; d < DCLS_SKEW; d = d + 1) begin
        dcls_s0_pipe_q[d] <= '0;
      end

      s0_vtype_q  <= 64'd0;
      s0_vl_q     <= {VL_W{1'b0}};
      s0_vstart_q <= {IDX_W{1'b0}};
      s0_vxsat_q  <= 1'b0;
      s0_vxrm_q   <= 2'd0;
      s0_fflags_q <= 5'd0;

      s1_vtype_q  <= 64'd0;
      s1_vl_q     <= {VL_W{1'b0}};
      s1_vstart_q <= {IDX_W{1'b0}};
      s1_vxsat_q  <= 1'b0;
      s1_vxrm_q   <= 2'd0;
      s1_fflags_q <= 5'd0;

      for (int unsigned r = 0; r < 32; r = r + 1) begin
        s0_vrf_q[r] <= {DATA_W{1'b0}};
        s1_vrf_q[r] <= {DATA_W{1'b0}};
      end
    end else begin
      // -------------------------------------------- Fair Round-Robin Update
      if (flush_i) begin
        for (int unsigned d = 0; d < DCLS_SKEW; d = d + 1) begin
          dcls_s0_pipe_q[d] <= '0;
        end
      end else begin
        if (pod_mode_i == MODE_SPLIT) begin
          if (grant_s0_c) begin
`ifdef MOSAIC_SHARED_VPU_MUTANT_STARVE_S1
            // NEGATIVE CONTROL MUTANT: fails to hand next turn to Slice 1!
            rr_turn_q <= 1'b0;
`else
            rr_turn_q <= 1'b1;
`endif
            s0_grants_q <= s0_grants_q + 32'd1;
          end else if (grant_s1_c) begin
            rr_turn_q   <= 1'b0;
            s1_grants_q <= s1_grants_q + 32'd1;
          end
        end else if (pod_mode_i == MODE_FUSED) begin
          if (grant_s0_c) begin
            s0_grants_q <= s0_grants_q + 32'd1;
          end
        end else if (pod_mode_i == MODE_LOCKSTEP) begin
          // Advance D=2 skew shift register when downstream pipe is not stalled
          if (pipe_req_ready_w && !dcls_fault_q && !dcls_mismatch_c) begin
            dcls_s0_pipe_q[0] <= s0_pkt_c;
            for (int unsigned d = 1; d < DCLS_SKEW; d = d + 1) begin
              dcls_s0_pipe_q[d] <= dcls_s0_pipe_q[d - 1];
            end
          end
          if (grant_ls_c) begin
            s0_grants_q <= s0_grants_q + 32'd1;
            s1_grants_q <= s1_grants_q + 32'd1;
          end
          if (dcls_mismatch_c && !dcls_fault_q) begin
            dcls_fault_q     <= 1'b1;
            dcls_fault_cnt_q <= dcls_fault_cnt_q + 32'd1;
          end
          // Monitor: would only increment if a raw mismatch ever dispatched to pipe
          if (dcls_any_valid_c && dcls_raw_mismatch_c && pipe_req_valid_c) begin
            dcls_escaped_q <= dcls_escaped_q + 32'd1;
          end
        end
      end

      // ------------------------------------------- Slice 0 VCSR & VRF Writes
      if (s0_vcsr_wr_en_i) begin
        s0_vtype_q  <= s0_vtype_wdata_i;
        s0_vl_q     <= s0_vl_wdata_i;
        s0_vstart_q <= s0_vstart_wdata_i;
        s0_vxrm_q   <= s0_vxrm_wdata_i;
      end
      if (s0_vrf_ext_wr_en_i) begin
        s0_vrf_q[s0_vrf_ext_wr_addr_i] <= s0_vrf_ext_wr_data_i;
      end else if (s0_pipe_commit_c) begin
        s0_vrf_q[pipe_rsp_vd_w] <= rsp_vrf_wdata_c;
        s0_vstart_q             <= {IDX_W{1'b0}};
        s0_vxsat_q              <= s0_vxsat_q | pipe_rsp_vxsat_w;
        s0_fflags_q             <= s0_fflags_q | pipe_rsp_fflags_w;
      end
`ifdef MOSAIC_SHARED_VPU_MUTANT_CROSS_WRITE
      // NEGATIVE CONTROL MUTANT: leaks Slice 1 commit into Slice 0 VRF & fflags!
      if ((pod_mode_i == MODE_SPLIT) && s1_pipe_commit_c) begin
        s0_vrf_q[pipe_rsp_vd_w] <= rsp_vrf_wdata_c;
        s0_fflags_q             <= s0_fflags_q | pipe_rsp_fflags_w;
      end
`endif

      // ------------------------------------------- Slice 1 VCSR & VRF Writes
      if (s1_vcsr_wr_en_i) begin
        s1_vtype_q  <= s1_vtype_wdata_i;
        s1_vl_q     <= s1_vl_wdata_i;
        s1_vstart_q <= s1_vstart_wdata_i;
        s1_vxrm_q   <= s1_vxrm_wdata_i;
      end
      if (s1_vrf_ext_wr_en_i) begin
        s1_vrf_q[s1_vrf_ext_wr_addr_i] <= s1_vrf_ext_wr_data_i;
      end else if (s1_pipe_commit_c) begin
        s1_vrf_q[s1_rsp_vd_o] <= s1_vrf_wdata_c;
        s1_vstart_q             <= {IDX_W{1'b0}};
        s1_vxsat_q              <= s1_vxsat_q | s1_rsp_vxsat_o;
        s1_fflags_q             <= s1_fflags_q | s1_rsp_fflags_o;
      end
    end
  end

  // Narrow unused-signal sink for formal-only hooks in production builds
  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_ok_w = &{1'b0,
      pipe_req_pkt_c.valid, pipe_req_pkt_c.tag,
      f_pipe_req_ready_i, f_pipe_rsp_valid_i, f_pipe_rsp_data_i,
      f_pipe_rsp_mask_i, f_pipe_rsp_ismk_i, f_pipe_rsp_fflg_i,
      f_pipe_rsp_vxsat_i, f_pipe_rsp_ill_i, f_pipe_fp64_trap_i};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule

`default_nettype wire
`endif // MOSAIC_POD_SHARED_VPU_SV_
