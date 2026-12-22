// ============================================================================
// mosaic_cluster -- one execution cluster (work package I-023).
//
// A configured-width issue queue, independent integer ALUs, branch resolution,
// and a single fair result drain. Lane zero also routes branch/FP/MD operations;
// additional lanes select ALUs only. Every ALU can accept a different ready uop
// on the same edge, and each lane owns its result until the WB arbiter accepts.
//
// ------------------------------------------------------------- class routing
//
//   UOP_ALU     the ALU consumes it (combinational) and the result is captured
//               into the result register at that edge.
//   UOP_BRANCH  the comparator and the target unit consume it in the same cycle.
//               The link value (PC+4) is the result when the instruction writes
//               one, and the resolution is raised as a *request* on the redirect
//               port -- the cluster never redirects fetch itself.
//   UOP_MULDIV  the request is handed to the shared iterative unit (one per
//               core, reachable from this cluster's issue queue); the result
//               comes back out of band and is assembled by the core top, not
//               here.
//   anything else is refused and counted. Dispatch does not send the memory or
//   system classes in this package (see mosaic_dispatch.sv), so the refusal is a
//   guard rather than a path: the alternative -- issuing a uop whose unit cannot
//   complete it -- is the silent half-execution the card names.
//
// ------------------------------------------------------- the redirect request
//
// A resolution is registered and held until the redirect arbiter acknowledges
// it. It is emitted for every branch, taken or not: a not-taken branch still has
// to be *accounted* as resolved, and the arbiter's acknowledgement is what
// clears the slot. The request names its macro by the {rob_index, generation}
// the issue queue carries, which is the same identity the ROB knows.
//
// ------------------------------------------------------------ the flush path
//
// A redirect discards this cluster's queue, but `mosaic_iq`'s kill port removes
// *named* macros and everything younger -- there is no "empty yourself" command.
// So the cluster scans its own observation view for a present entry, kills that
// entry's macro with `kill_younger`, and repeats until the queue reports empty.
// Each pass removes at least the named entry and strictly shrinks the queue, so
// the purge terminates. While it runs, the cluster grants nothing.
// ============================================================================

`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
`include "mosaic_pkg.sv"

localparam int unsigned CL_XLEN    = mosaic_cfg_pkg::MOSAIC_XLEN;
localparam int unsigned CL_DEPTH   = mosaic_cfg_pkg::MOSAIC_IQ_ENTRIES;
localparam int unsigned CL_IDX_W   = mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX;
localparam int unsigned CL_RGEN_W  = mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN;
localparam int unsigned CL_TAG_W   = mosaic_id_pkg::MOSAIC_ID_W_PRF_TAG;
localparam int unsigned CL_IGEN_W  = mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W;
localparam int unsigned CL_UOP_W   = 3;
localparam int unsigned CL_UOP_ID_W = CL_IDX_W + CL_RGEN_W + CL_UOP_W;
localparam int unsigned CL_IDX_L    = (CL_DEPTH <= 1) ? 1 : $clog2(CL_DEPTH);
localparam int unsigned CL_ALU_PER_CLUSTER =
    mosaic_cfg_pkg::MOSAIC_ALU_PER_CLUSTER;
localparam int unsigned CL_ROB_N = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES;
localparam int unsigned CL_OCC_W = $clog2(CL_ROB_N + 1);
localparam int unsigned CL_LANE_W = (CL_ALU_PER_CLUSTER <= 1) ? 1 :
                                   $clog2(CL_ALU_PER_CLUSTER);
// I-064: the hart field width of the completion identity, from the frozen
// identity package rather than re-derived.
localparam int unsigned CL_HART_W   = mosaic_id_pkg::MOSAIC_ID_W_HART;

module mosaic_cluster #(
    // The hart this cluster belongs to (I-064). The completion it produces
    // carries the hart in its identity so a two-hart machine's packets are
    // attributable; default 0 keeps the single-hart machine bit-for-bit.
    parameter int unsigned HART_ID = 0,
    parameter int unsigned EXTRA_WU = 0,
    parameter bit          FUS_ALU_PER_LANE = 1'b0,
    parameter bit          HAS_RS3          = 1'b1,
    parameter int unsigned NUM_THREADS      = 1,
    localparam int unsigned CL_EWU_N = (EXTRA_WU > 0) ? EXTRA_WU : 1,
    localparam int unsigned CL_FUS_LANES = (FUS_ALU_PER_LANE && (CL_ALU_PER_CLUSTER >= 2)) ? CL_ALU_PER_CLUSTER : 1,
    localparam int unsigned CL_FUS_LANE1 = (CL_FUS_LANES >= 2) ? 1 : 0
) (
    input  logic                        clk,
    input  logic                        rst,

    // ------------------------------------------------ dispatch insert (IQ)
    input  logic                        ins_valid,
    output logic                        ins_ready,
    input  logic [CL_UOP_ID_W-1:0]      ins_uop,
    input  mosaic_uop_pkg::uop_meta_t   ins_meta,
    input  logic [CL_XLEN-1:0]          ins_imm,
    input  logic [CL_TAG_W-1:0]         ins_src1_tag,
    input  logic [CL_IGEN_W-1:0]        ins_src1_gen,
    input  logic                        ins_src1_ready,
    input  logic [CL_XLEN-1:0]          ins_src1_val,
    input  logic [CL_TAG_W-1:0]         ins_src2_tag,
    input  logic [CL_IGEN_W-1:0]        ins_src2_gen,
    input  logic                        ins_src2_ready,
    input  logic [CL_XLEN-1:0]          ins_src2_val,
    input  logic [CL_TAG_W-1:0]         ins_src3_tag,
    input  logic [CL_IGEN_W-1:0]        ins_src3_gen,
    input  logic                        ins_src3_ready,
    input  logic [CL_XLEN-1:0]          ins_src3_val,
    input  logic [CL_TAG_W-1:0]         ins_dst_tag,
    input  logic [CL_IGEN_W-1:0]        ins_dst_gen,

    // Optional 2nd parallel dispatch insert (IQ, default-off)
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                        ins1_valid      = 1'b0,
    output logic                        ins1_ready,
    input  logic [CL_UOP_ID_W-1:0]      ins1_uop        = {CL_UOP_ID_W{1'b0}},
    input  mosaic_uop_pkg::uop_meta_t   ins1_meta       = '0,
    input  logic [CL_XLEN-1:0]          ins1_imm        = {CL_XLEN{1'b0}},
    input  logic [CL_TAG_W-1:0]         ins1_src1_tag   = {CL_TAG_W{1'b0}},
    input  logic [CL_IGEN_W-1:0]        ins1_src1_gen   = {CL_IGEN_W{1'b0}},
    input  logic                        ins1_src1_ready = 1'b0,
    input  logic [CL_XLEN-1:0]          ins1_src1_val   = {CL_XLEN{1'b0}},
    input  logic [CL_TAG_W-1:0]         ins1_src2_tag   = {CL_TAG_W{1'b0}},
    input  logic [CL_IGEN_W-1:0]        ins1_src2_gen   = {CL_IGEN_W{1'b0}},
    input  logic                        ins1_src2_ready = 1'b0,
    input  logic [CL_XLEN-1:0]          ins1_src2_val   = {CL_XLEN{1'b0}},
    input  logic [CL_TAG_W-1:0]         ins1_src3_tag   = {CL_TAG_W{1'b0}},
    input  logic [CL_IGEN_W-1:0]        ins1_src3_gen   = {CL_IGEN_W{1'b0}},
    input  logic                        ins1_src3_ready = 1'b0,
    input  logic [CL_XLEN-1:0]          ins1_src3_val   = {CL_XLEN{1'b0}},
    input  logic [CL_TAG_W-1:0]         ins1_dst_tag    = {CL_TAG_W{1'b0}},
    input  logic [CL_IGEN_W-1:0]        ins1_dst_gen    = {CL_IGEN_W{1'b0}},
    /* verilator lint_on UNUSEDSIGNAL */

    // --------------------------------------------- value-visible wakeup in
    input  logic                        wu_valid,
    input  logic [CL_TAG_W-1:0]         wu_tag,
    input  logic [CL_IGEN_W-1:0]        wu_gen,
    input  logic [CL_XLEN-1:0]          wu_val,

    // Optional 2nd durable wakeup (slot 1 of dual-wide writeback)
    input  logic                        wu3_valid = 1'b0,
    input  logic [CL_TAG_W-1:0]         wu3_tag   = {CL_TAG_W{1'b0}},
    input  logic [CL_IGEN_W-1:0]        wu3_gen   = {CL_IGEN_W{1'b0}},
    input  logic [CL_XLEN-1:0]          wu3_val   = {CL_XLEN{1'b0}},
    // Optional registered cross-cluster & LSU wakeups
    input  logic                        wu4_valid = 1'b0,
    input  logic [CL_TAG_W-1:0]         wu4_tag   = {CL_TAG_W{1'b0}},
    input  logic [CL_IGEN_W-1:0]        wu4_gen   = {CL_IGEN_W{1'b0}},
    input  logic [CL_XLEN-1:0]          wu4_val   = {CL_XLEN{1'b0}},
    input  logic                        wu5_valid = 1'b0,
    input  logic [CL_TAG_W-1:0]         wu5_tag   = {CL_TAG_W{1'b0}},
    input  logic [CL_IGEN_W-1:0]        wu5_gen   = {CL_IGEN_W{1'b0}},
    input  logic [CL_XLEN-1:0]          wu5_val   = {CL_XLEN{1'b0}},
    input  logic                        wu6_valid = 1'b0,
    input  logic [CL_TAG_W-1:0]         wu6_tag   = {CL_TAG_W{1'b0}},
    input  logic [CL_IGEN_W-1:0]        wu6_gen   = {CL_IGEN_W{1'b0}},
    input  logic [CL_XLEN-1:0]          wu6_val   = {CL_XLEN{1'b0}},
    input  logic [CL_EWU_N-1:0]           wux_valid = '0,
    input  logic [CL_EWU_N*CL_TAG_W-1:0]  wux_tag   = '0,
    input  logic [CL_EWU_N*CL_IGEN_W-1:0] wux_gen   = '0,
    input  logic [CL_EWU_N*CL_XLEN-1:0]   wux_val   = '0,

    // --------------------------------------------------------- flush (purge)
    input  logic                        flush,
    output logic                        flush_busy,

    // ------------------------------------------------- result to the WB arbiter
    output mosaic_uop_pkg::wb_event_t   wb_ev,
    output logic                        wb_valid,
    input  logic                        wb_ready,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                        wb1_en_i = 1'b0,
    output mosaic_uop_pkg::wb_event_t   wb1_ev,
    output logic                        wb1_valid,
    input  logic                        wb1_ready = 1'b0,
    // Wave 12C-2: Dual-dest ALU+ALU (Pattern 19) secondary WB port(s)
    output mosaic_uop_pkg::wb_event_t   fus_wb_ev_o,
    output logic                        fus_wb_valid_o,
    input  logic                        fus_wb_ready_i = 1'b1,
    output mosaic_uop_pkg::wb_event_t   fus_wb1_ev_o,
    output logic                        fus_wb1_valid_o,
    input  logic                        fus_wb1_ready_i = 1'b1,
    /* verilator lint_on UNUSEDSIGNAL */

    // ------------------------------------- branch resolution request (out)
    output logic                        redir_req_valid,
    output logic [CL_XLEN-1:0]          redir_req_pc,
    output logic [CL_IDX_W-1:0]         redir_req_rob_index,
    output logic [CL_RGEN_W-1:0]        redir_req_rob_gen,
    output logic                        redir_req_taken,
    input  logic                        redir_req_ack,

    // ------------------------------------------- shared MUL/DIV route (out)
    // Only a cluster with `HAS_MULDIV` drives these; the core top connects them
    // to the one shared unit.
    output logic                        md_req_valid,
    input  logic                        md_req_ready,
    output mosaic_pkg::md_op_e          md_req_op,
    output logic                        md_req_w,
    output logic [CL_XLEN-1:0]          md_req_a,
    output logic [CL_XLEN-1:0]          md_req_b,
    output logic [CL_IDX_W-1:0]         md_req_rob_index,
    output logic [CL_RGEN_W-1:0]        md_req_rob_gen,
    output logic [CL_UOP_W-1:0]         md_req_uop_index,
    output logic [CL_TAG_W-1:0]         md_req_dst_tag,
    output logic [CL_IGEN_W-1:0]        md_req_dst_gen,
    output logic                        md_req_mac_valid_o,
    output logic                        md_req_mac_addw_o,
    output logic                        md_req_mac_dst2_v_o,
    output logic [CL_XLEN-1:0]          md_req_mac_c_o,
    output logic [CL_TAG_W-1:0]         md_req_dst2_tag_o,
    output logic [CL_IGEN_W-1:0]        md_req_dst2_gen_o,

    // ------------------------------------------------------------ FP out (I-050)
    // The same grant shape as the MUL/DIV port, to the shared floating-point
    // unit. The operand values are the issue queue's granted source values, which
    // are final: the queue presents only an entry whose sources are ready.
    // `fp_req_dst_fp` says the destination is an f-register, so the FP unit knows
    // whether to NaN-box the result. `fp_req_src1_fp`/`fp_req_src2_fp` say which
    // operands are subject to the single-precision NaN-box rule.
    output logic                        fp_req_valid,
    input  logic                        fp_req_ready,
    output mosaic_pkg::fp_op_e          fp_req_op,
    output logic                        fp_req_fmt,
    output logic [2:0]                  fp_req_rm,
    output logic                        fp_req_dst_fp,
    output logic                        fp_req_src1_fp,
    output logic                        fp_req_src2_fp,
    output logic                        fp_req_iw,
    output logic                        fp_req_is,
    output logic [CL_XLEN-1:0]          fp_req_a,
    output logic [CL_XLEN-1:0]          fp_req_b,
    output logic [CL_XLEN-1:0]          fp_req_c,
    output logic [CL_IDX_W-1:0]         fp_req_rob_index,
    output logic [CL_RGEN_W-1:0]        fp_req_rob_gen,
    output logic [CL_UOP_W-1:0]         fp_req_uop_index,
    output logic [CL_TAG_W-1:0]         fp_req_dst_tag,
    output logic [CL_IGEN_W-1:0]        fp_req_dst_gen,

    // ------------------------------------------------------------ observation
    output logic [CL_DEPTH-1:0]         o_occupied,
    output logic [31:0]                 o_count,
    output logic                        o_full,
    output logic                        o_dst_conflict,
    output logic [31:0]                 o_ins_total,
    output logic [31:0]                 o_grant_total,
    output logic [31:0]                 o_kill_total,
    output logic                        o_grant_valid,
    output logic [CL_UOP_ID_W-1:0]      o_grant_uop,
    output logic [31:0]                 o_alu_ctr,
    output logic [31:0]                 o_branch_ctr,
    output logic [31:0]                 o_md_ctr,
    output logic [31:0]                 o_refuse_ctr,
    output logic [31:0]                 o_purge_ctr,
    output logic [31:0]                 o_wu_miss_ctr,

    // ---------------------------------------------------------- fabric (I-029)
    // The strategy this cluster's local bypass (I-027) is armed with, and what
    // it did. `o_wu2_matched` is the issue queue's own tally of operands the
    // earlier wakeup resolved; the other three are the bypass unit's, with
    // `o_bp_captured_ctr` counting the producers it tapped (the unit has no
    // captured counter of its own because its registered case reads the
    // per-cycle flag instead).
    input  logic                        fab_dyn,
    output logic [31:0]                 o_wu2_matched,
    output logic [31:0]                 o_bp_captured_ctr,
    output logic [31:0]                 o_bp_unauth_ctr,
    output logic [31:0]                 o_bp_flush_ctr,
    input  logic                        fast_flush_i = 1'b0,
    input  logic                        fast_bypass_i = 1'b0,
    input  logic                        pflush_valid_i = 1'b0,
    input  logic [CL_IDX_W-1:0]         pflush_head_i = '0,
    input  logic [CL_OCC_W-1:0]         pflush_keep_i = '0,
    // Wave 22: Per-ALU-lane exact `{C, V, Z, N/S, P, A}` aux6 flag writeback taps
    output logic [CL_ALU_PER_CLUSTER-1:0]          aux6_wb_valid_o,
    output logic [CL_ALU_PER_CLUSTER*CL_IDX_W-1:0] aux6_wb_rob_idx_o,
    output logic [CL_ALU_PER_CLUSTER*6-1:0]        aux6_wb_flags_o,
    output logic [CL_ALU_PER_CLUSTER-1:0]          aux6_grant_valid_o,
    // Wave 23 (P1-6): Speculative renamed aux6 flag execute read inputs
    // (defaulted for 100% backward compatibility with legacy callers).
    input  logic [CL_ALU_PER_CLUSTER-1:0]          aux6_rd_en_i    = '0,
    input  logic [CL_ALU_PER_CLUSTER-1:0]          aux6_rd_ready_i = {CL_ALU_PER_CLUSTER{1'b1}},
    input  logic [CL_ALU_PER_CLUSTER*6-1:0]        aux6_rd_val_i   = '0,
    input  logic                                   cvm_mode_i      = 1'b0,
    input  logic                                   ins_aux6_use_i  = 1'b0,
    input  logic [5:0]                             ins_aux6_tag_i  = 6'd0,
    input  logic                                   ins1_aux6_use_i = 1'b0,
    input  logic [5:0]                             ins1_aux6_tag_i = 6'd0,
    input  logic [63:0]                            aux6_rdy_mask_i = 64'hFFFF_FFFF_FFFF_FFFF,
    // W4 v3.1 Phase 4B: Dual physical flag renaming (CF + SPAZO) direct IQ wakeup/bypass
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                                   dual_flags_en_i  = 1'b0,
    input  logic                                   ins_cf_use_i     = 1'b0,
    input  logic [5:0]                             ins_cf_tag_i     = 6'd0,
    input  logic                                   ins_cf_rdy_i     = 1'b1,
    input  logic                                   ins_cf_val_i     = 1'b0,
    input  logic                                   ins_spazo_use_i  = 1'b0,
    input  logic [5:0]                             ins_spazo_tag_i  = 6'd0,
    input  logic                                   ins_spazo_rdy_i  = 1'b1,
    input  logic [4:0]                             ins_spazo_val_i  = 5'd0,
    input  logic                                   ins1_cf_use_i    = 1'b0,
    input  logic [5:0]                             ins1_cf_tag_i    = 6'd0,
    input  logic                                   ins1_cf_rdy_i    = 1'b1,
    input  logic                                   ins1_cf_val_i    = 1'b0,
    input  logic                                   ins1_spazo_use_i = 1'b0,
    input  logic [5:0]                             ins1_spazo_tag_i = 6'd0,
    input  logic                                   ins1_spazo_rdy_i = 1'b1,
    input  logic [4:0]                             ins1_spazo_val_i = 5'd0,
    input  logic [3:0]                             wb_cf_valid_i    = 4'd0,
    input  logic [23:0]                            wb_cf_tag_i      = 24'd0,
    input  logic [3:0]                             wb_cf_val_i      = 4'd0,
    input  logic [3:0]                             wb_spazo_valid_i = 4'd0,
    input  logic [23:0]                            wb_spazo_tag_i   = 24'd0,
    input  logic [19:0]                            wb_spazo_val_i   = 20'd0
    /* verilator lint_on UNUSEDSIGNAL */
);

  // -------------------------------------------------------------------- IQ
  logic                    iq_ins_ready, iq_ins1_ready;
  logic [CL_ALU_PER_CLUSTER-1:0] iq_grant_valid;
  logic [CL_ALU_PER_CLUSTER-1:0] iq_grant_ready;
  logic [CL_ALU_PER_CLUSTER-1:0] iq_grant_enable;
  logic [CL_UOP_ID_W-1:0] iq_grant_uop [CL_ALU_PER_CLUSTER];
  /* verilator lint_off UNUSEDSIGNAL */
  mosaic_uop_pkg::uop_meta_t iq_grant_meta [CL_ALU_PER_CLUSTER];
  /* verilator lint_on UNUSEDSIGNAL */
  logic [CL_XLEN-1:0] iq_grant_imm [CL_ALU_PER_CLUSTER];
  logic [CL_XLEN-1:0] iq_grant_a [CL_ALU_PER_CLUSTER];
  logic [CL_XLEN-1:0] iq_grant_b [CL_ALU_PER_CLUSTER];
  logic [CL_XLEN-1:0] iq_grant_c [CL_ALU_PER_CLUSTER];
  logic [CL_TAG_W-1:0] iq_grant_dst_tag [CL_ALU_PER_CLUSTER];
  logic [CL_IGEN_W-1:0] iq_grant_dst_gen [CL_ALU_PER_CLUSTER];
  logic [CL_ALU_PER_CLUSTER-1:0]   iq_grant_cf_use;
  logic [CL_ALU_PER_CLUSTER-1:0]   iq_grant_cf_val;
  logic [CL_ALU_PER_CLUSTER-1:0]   iq_grant_spazo_use;
  logic [CL_ALU_PER_CLUSTER*5-1:0] iq_grant_spazo_val;
  logic [CL_ALU_PER_CLUSTER-1:0]   lane_flag_rd_en;
  logic [5:0]                      lane_flag_rd_val [CL_ALU_PER_CLUSTER];
  always_comb begin : p_lane_flag_sel
    for (int unsigned lane = 0; lane < CL_ALU_PER_CLUSTER; lane++) begin
      logic [4:0] sp_v;
      sp_v = iq_grant_spazo_val[lane*5 +: 5];
      if (dual_flags_en_i) begin
        lane_flag_rd_en[lane]  = iq_grant_cf_use[lane] || iq_grant_spazo_use[lane];
        // Map {CF, SPAZO={SF, PF, AF, ZF, OF}} -> {C, V(OF), Z(ZF), N(SF), P(PF), A(AF)}
        lane_flag_rd_val[lane] = {iq_grant_cf_val[lane], sp_v[0], sp_v[1], sp_v[4], sp_v[3], sp_v[2]};
      end else begin
        lane_flag_rd_en[lane]  = aux6_rd_en_i[lane];
        lane_flag_rd_val[lane] = aux6_rd_val_i[lane*6 +: 6];
      end
    end
  end
  logic                    iq_kill_valid;
  logic [CL_IDX_W-1:0]     iq_kill_index;
  logic [CL_RGEN_W-1:0]    iq_kill_gen;
  logic                    iq_kill_younger;
  logic [CL_IDX_L-1:0]     iq_obs_index;
  logic                    iq_obs_valid;
  /* verilator lint_off UNUSEDSIGNAL */
  // The purge path names a macro, so only the {rob_index, rob_gen} prefix is
  // read; the uop_index is the field a kill deliberately does not compare.
  logic [CL_UOP_ID_W-1:0]  iq_obs_uop;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [31:0]             iq_wu_miss;
  logic [$clog2(CL_DEPTH+1)-1:0] iq_count;
  // IQ outputs this cluster does not read. They are the queue's observation and
  // status surface; declaring them (rather than leaving the pins empty) keeps a
  // future consumer a wiring change and keeps the build free of empty-pin
  // warnings.
  logic [CL_IDX_L-1:0] iq_unused_grant_index [CL_ALU_PER_CLUSTER];
  logic [$clog2(4*CL_DEPTH)-1:0] iq_unused_age;
  logic [CL_IDX_L-1:0] iq_unused_alloc_idx;
  logic [31:0]             iq_unused_wu_total;
  logic [31:0]             iq_unused_wu_matched;
  logic [31:0]             iq_unused_wu_dup;
  logic [31:0]             iq_unused_wu_stale;
  logic [$clog2(4*CL_DEPTH)-1:0] iq_unused_obs_age;
  logic                    iq_unused_obs_ready;
  logic                    iq_unused_obs_granted;
  logic [CL_TAG_W-1:0]     iq_unused_obs_s1t;
  logic [CL_TAG_W-1:0]     iq_unused_obs_s2t;
  logic [CL_IGEN_W-1:0]    iq_unused_obs_s1g;
  logic [CL_IGEN_W-1:0]    iq_unused_obs_s2g;
  mosaic_uop_pkg::uop_meta_t iq_unused_obs_meta;
  logic [CL_XLEN-1:0]      iq_unused_obs_imm;
  logic [CL_TAG_W-1:0]     iq_unused_obs_dstt;
  logic [CL_TAG_W-1:0]     iq_unused_obs_dstg;
  logic                    iq_unused_obs_s1r;
  logic                    iq_unused_obs_s2r;
  logic [CL_XLEN-1:0]      iq_unused_obs_s1v;
  logic [CL_XLEN-1:0]      iq_unused_obs_s2v;

  // ------------------------------------------------------------------ purge FSM
  localparam logic [1:0] ST_RUN   = 2'd0;
  localparam logic [1:0] ST_SCAN  = 2'd1;
  localparam logic [1:0] ST_KILL  = 2'd2;

  logic [1:0]          purge_state;
  logic [CL_IDX_L-1:0] scan_i;
  logic [CL_IDX_W-1:0] kill_idx_q;
  logic [CL_RGEN_W-1:0] kill_gen_q;

  logic purge_kill;

  always_comb begin
    iq_obs_index = scan_i;
  end

  assign flush_busy = (purge_state != ST_RUN);

  assign iq_kill_valid   = purge_kill;
  assign iq_kill_index   = kill_idx_q;
  assign iq_kill_gen     = kill_gen_q;
  assign iq_kill_younger = 1'b1;

  // Forward-declared for Wave 22 per-lane aux6 writeback tap
  logic [CL_ALU_PER_CLUSTER-1:0] is_alu, grant_fire;

  // ------------------------------------------------------------------- ALUs
  // Geometry is the generated count, bounded by the number of IQ candidates.
  logic [CL_XLEN-1:0] alu_result [CL_ALU_PER_CLUSTER];
  logic [CL_XLEN-1:0] alu_res_eff [CL_ALU_PER_CLUSTER];
  logic [CL_ALU_PER_CLUSTER-1:0] alu_zero_unused;
  generate
    if (CL_ALU_PER_CLUSTER < 1 || CL_ALU_PER_CLUSTER > CL_DEPTH) begin : g_bad_alu_units
      mosaic_cluster_contract_violation u_alu_units();
    end
    for (genvar lane = 0; lane < CL_ALU_PER_CLUSTER; lane++) begin : g_alu
      logic [CL_XLEN-1:0] alu_b_eff_l;
      logic [5:0]         alu_aux6_l;
      logic [2:0]         alu_amode_l;
      logic [5:0]         alu_raw_op6_l;
      logic               alu_zext32_l, alu_cmov_en_l, alu_cmov_cond_l;
      logic [1:0]         alu_flag_sz_l;
      logic [5:0]         alu_op_eff_l;
      /* verilator lint_off UNUSEDSIGNAL */
      logic               alu_p4a_tg_fail_unused_l;
      logic               alu_p4a_cf_unused_l;
      logic [4:0]         alu_p4a_spazo_unused_l;
      /* verilator lint_on UNUSEDSIGNAL */
      assign alu_b_eff_l = (((lane == 0) && iq_grant_meta[0].fus_indep_br) || iq_grant_meta[lane].fus_alu1_use_imm)
                           ? {{(CL_XLEN-12){iq_grant_meta[lane].fus_aux_imm12[11]}}, iq_grant_meta[lane].fus_aux_imm12}
                           : iq_grant_b[lane];
      always_comb begin : p_alu_p4a_ctrl
        /* verilator lint_off UNUSEDSIGNAL */
        logic [5:0] rf_l;
        /* verilator lint_on UNUSEDSIGNAL */
        rf_l          = lane_flag_rd_val[lane];
        alu_amode_l   = (cvm_mode_i && (iq_grant_meta[lane].class_ == mosaic_uop_pkg::UOP_ALU))
                      ? iq_grant_meta[lane].br_funct
                      : 3'd0;
        alu_raw_op6_l = 6'(iq_grant_meta[lane].alu_op);
        alu_zext32_l  = (alu_amode_l == 3'd4) || (alu_amode_l == 3'd5);
        alu_cmov_en_l = (alu_amode_l == 3'd7) && (alu_raw_op6_l[5:4] == 2'd0);
        case (alu_raw_op6_l[3:0])
          4'd0:    alu_cmov_cond_l =  rf_l[3];
          4'd1:    alu_cmov_cond_l = !rf_l[3];
          4'd2:    alu_cmov_cond_l =  rf_l[5];
          4'd3:    alu_cmov_cond_l = !rf_l[5];
          4'd4:    alu_cmov_cond_l = (rf_l[2] ^ rf_l[4]);
          4'd5:    alu_cmov_cond_l = !(rf_l[2] ^ rf_l[4]);
          4'd6:    alu_cmov_cond_l = rf_l[3] || (rf_l[2] ^ rf_l[4]);
          4'd7:    alu_cmov_cond_l = !rf_l[4];
          4'd8:    alu_cmov_cond_l = !rf_l[3] && !(rf_l[2] ^ rf_l[4]);
          4'd9:    alu_cmov_cond_l = rf_l[5] || rf_l[3];
          4'd10:   alu_cmov_cond_l = !rf_l[5] && !rf_l[3];
          4'd11:   alu_cmov_cond_l = rf_l[5] && !rf_l[3];
          4'd12:   alu_cmov_cond_l = !rf_l[5] || rf_l[3];
          4'd13:   alu_cmov_cond_l =  rf_l[2];
          4'd14:   alu_cmov_cond_l = !rf_l[2];
          default: alu_cmov_cond_l =  rf_l[4];
        endcase
        alu_flag_sz_l = (alu_amode_l == 3'd1) ? 2'd0
                      : ((alu_amode_l == 3'd2) ? 2'd1
                      : (((iq_grant_meta[lane].alu_op == mosaic_pkg::ALU_ADDW) ||
                          (iq_grant_meta[lane].alu_op == mosaic_pkg::ALU_SUBW) ||
                          alu_zext32_l) ? 2'd2 : 2'd3));
        alu_op_eff_l  = alu_cmov_en_l ? 6'(mosaic_pkg::ALU_PASSB) : alu_raw_op6_l;
      end
      mosaic_alu #(.XLEN(CL_XLEN)) u_alu (
          .a                (iq_grant_a[lane]),
          .b                (alu_b_eff_l),
          .op               (alu_op_eff_l),
          .result           (alu_result[lane]),
          .zero             (alu_zero_unused[lane]),
          .zext32_i         (alu_zext32_l),
          .cmov_en_i        (alu_cmov_en_l),
          .cmov_cond_i      (alu_cmov_cond_l),
          .cmov_alt_i       (iq_grant_a[lane]),
          .tag_guard_fail_o (alu_p4a_tg_fail_unused_l),
          .flag_size_i      (alu_flag_sz_l),
          .alu_cf_o         (alu_p4a_cf_unused_l),
          .alu_spazo_o      (alu_p4a_spazo_unused_l)
      );
      // Wave 22 + Wave 23 (P1-6) + v2.6 + v3.1 Phase 4B: Exact `{C, V, Z, N/S, P, A}`
      // flag tap, sub-word (8b/16b/32b) & carry-polarity modes, 32b zero-ext ALU,
      // 1-cycle relational set-0/1, 16-condition CMOV/CSEL via enhanced mosaic_alu,
      // and CF-only CLC/STC flag-set mode.
      always_comb begin : p_lane_aux6
        logic [CL_XLEN:0] sum65_v;
        logic [32:0]      sum33_v;
        logic [16:0]      sum17_v;
        logic [8:0]       sum9_v;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [4:0]       nib5_v;
        logic [5:0]       rd_f_v;
        /* verilator lint_on UNUSEDSIGNAL */
        logic             cin_v;
        logic             sub_cin_v;
        logic             fc_v, fv_v, fz_v, fn_v, fp_v, fa_v;
        logic [2:0]       amode_v;
        logic             zext32_m_v, nborrow_m_v, f8_m_v, f16_m_v;
        logic             rel_32_v, rel_res_v;
        logic             csel_c_v;
        logic             flag_rd_v;
        logic [5:0]       raw_op6_v;
        logic [CL_XLEN-1:0] a_v, b_v, r_v;
        a_v         = iq_grant_a[lane];
        b_v         = alu_b_eff_l;
        flag_rd_v   = lane_flag_rd_en[lane];
        rd_f_v      = lane_flag_rd_val[lane];
        amode_v     = alu_amode_l;
        f8_m_v      = (amode_v == 3'd1);
        f16_m_v     = (amode_v == 3'd2);
        nborrow_m_v = (amode_v == 3'd3) || (amode_v == 3'd5);
        zext32_m_v  = alu_zext32_l;
        raw_op6_v   = alu_raw_op6_l;
        cin_v       = flag_rd_v ? rd_f_v[5] : 1'b0;
        sub_cin_v   = flag_rd_v ? (nborrow_m_v ? rd_f_v[5] : ~rd_f_v[5]) : 1'b1;
        r_v         = alu_result[lane];
        sum65_v     = {1'b0, a_v} + {1'b0, b_v} + {{CL_XLEN{1'b0}}, cin_v};
        sum33_v     = {1'b0, a_v[31:0]} + {1'b0, b_v[31:0]} + {32'd0, cin_v};
        sum17_v     = {1'b0, a_v[15:0]} + {1'b0, b_v[15:0]} + {16'd0, cin_v};
        sum9_v      = {1'b0, a_v[7:0]}  + {1'b0, b_v[7:0]}  + {8'd0,  cin_v};
        nib5_v      = {1'b0, a_v[3:0]}  + {1'b0, b_v[3:0]}  + {4'd0,  cin_v};
        fc_v = 1'b0; fv_v = 1'b0; fa_v = 1'b0; fz_v = 1'b0; fn_v = 1'b0; fp_v = 1'b0;
        rel_32_v = 1'b0; rel_res_v = 1'b0; csel_c_v = alu_cmov_cond_l;

        if (amode_v == 3'd6) begin
          // Generic 1-cycle 32b/64b relational set-0/1
          rel_32_v = raw_op6_v[3];
          case ({raw_op6_v[4], raw_op6_v[2:0]})
            4'd0:    rel_res_v = rel_32_v ? (a_v[31:0] == b_v[31:0]) : (a_v == b_v);
            4'd1:    rel_res_v = rel_32_v ? (a_v[31:0] != b_v[31:0]) : (a_v != b_v);
            4'd2:    rel_res_v = rel_32_v ? ($signed(a_v[31:0]) <  $signed(b_v[31:0])) : ($signed(a_v) <  $signed(b_v));
            4'd3:    rel_res_v = rel_32_v ? (a_v[31:0] <  b_v[31:0]) : (a_v <  b_v);
            4'd4:    rel_res_v = rel_32_v ? ($signed(a_v[31:0]) >= $signed(b_v[31:0])) : ($signed(a_v) >= $signed(b_v));
            4'd5:    rel_res_v = rel_32_v ? (a_v[31:0] >= b_v[31:0]) : (a_v >= b_v);
            4'd6:    rel_res_v = rel_32_v ? ($signed(a_v[31:0]) >  $signed(b_v[31:0])) : ($signed(a_v) >  $signed(b_v));
            4'd7:    rel_res_v = rel_32_v ? (a_v[31:0] >  b_v[31:0]) : (a_v >  b_v);
            4'd8:    rel_res_v = rel_32_v ? ($signed(a_v[31:0]) <= $signed(b_v[31:0])) : ($signed(a_v) <= $signed(b_v));
            4'd9:    rel_res_v = rel_32_v ? (a_v[31:0] <= b_v[31:0]) : (a_v <= b_v);
            4'd10:   rel_res_v = rel_32_v ? (a_v[31:0] == 32'd0) : (a_v == {CL_XLEN{1'b0}});
            default: rel_res_v = rel_32_v ? (a_v[31:0] != 32'd0) : (a_v != {CL_XLEN{1'b0}});
          endcase
          r_v  = {{(CL_XLEN-1){1'b0}}, rel_res_v};
          fz_v = !rel_res_v;
          fn_v = 1'b0;
          fp_v = ~rel_res_v;
        end else if (amode_v == 3'd7) begin
          // Generic 1-cycle 16-condition select (via enhanced mosaic_alu cmov_en_i) / inc / inv / neg
          case (raw_op6_v[5:4])
            2'd0:    r_v = alu_result[lane];
            2'd1:    r_v = csel_c_v ? a_v : (b_v + {{(CL_XLEN-1){1'b0}}, 1'b1});
            2'd2:    r_v = csel_c_v ? a_v : (~b_v);
            default: r_v = csel_c_v ? a_v : (-b_v);
          endcase
          fz_v = (r_v == {CL_XLEN{1'b0}});
          fn_v = r_v[CL_XLEN-1];
          fp_v = ~(^r_v[7:0]);
        end else begin
          case (iq_grant_meta[lane].alu_op)
            mosaic_pkg::ALU_ADD: begin
              if (flag_rd_v) r_v = sum65_v[CL_XLEN-1:0];
              if (f8_m_v) begin
                fc_v = sum9_v[8];
                fv_v = (a_v[7] == b_v[7]) && (sum9_v[7] != a_v[7]);
                fz_v = (sum9_v[7:0] == 8'd0);
                fn_v = sum9_v[7];
                fp_v = ~(^sum9_v[7:0]);
              end else if (f16_m_v) begin
                fc_v = sum17_v[16];
                fv_v = (a_v[15] == b_v[15]) && (sum17_v[15] != a_v[15]);
                fz_v = (sum17_v[15:0] == 16'd0);
                fn_v = sum17_v[15];
                fp_v = ~(^sum17_v[7:0]);
              end else begin
                fc_v = sum65_v[CL_XLEN];
                fv_v = (a_v[CL_XLEN-1] == b_v[CL_XLEN-1]) && (sum65_v[CL_XLEN-1] != a_v[CL_XLEN-1]);
                fz_v = (sum65_v[CL_XLEN-1:0] == {CL_XLEN{1'b0}});
                fn_v = sum65_v[CL_XLEN-1];
                fp_v = ~(^sum65_v[7:0]);
              end
              fa_v = nib5_v[4];
            end
            mosaic_pkg::ALU_SUB: begin
              sum65_v = {1'b0, a_v} + {1'b0, ~b_v} + {{CL_XLEN{1'b0}}, sub_cin_v};
              sum17_v = {1'b0, a_v[15:0]} + {1'b0, ~b_v[15:0]} + {16'd0, sub_cin_v};
              sum9_v  = {1'b0, a_v[7:0]}  + {1'b0, ~b_v[7:0]}  + {8'd0,  sub_cin_v};
              nib5_v  = {1'b0, a_v[3:0]}  + {1'b0, ~b_v[3:0]}  + {4'd0,  sub_cin_v};
              if (flag_rd_v) r_v = sum65_v[CL_XLEN-1:0];
              if (f8_m_v) begin
                fc_v = nborrow_m_v ? sum9_v[8] : ~sum9_v[8];
                fv_v = (a_v[7] == ~b_v[7]) && (sum9_v[7] != a_v[7]);
                fz_v = (sum9_v[7:0] == 8'd0);
                fn_v = sum9_v[7];
                fp_v = ~(^sum9_v[7:0]);
              end else if (f16_m_v) begin
                fc_v = nborrow_m_v ? sum17_v[16] : ~sum17_v[16];
                fv_v = (a_v[15] == ~b_v[15]) && (sum17_v[15] != a_v[15]);
                fz_v = (sum17_v[15:0] == 16'd0);
                fn_v = sum17_v[15];
                fp_v = ~(^sum17_v[7:0]);
              end else begin
                fc_v = nborrow_m_v ? sum65_v[CL_XLEN] : ~sum65_v[CL_XLEN];
                fv_v = (a_v[CL_XLEN-1] == ~b_v[CL_XLEN-1]) && (sum65_v[CL_XLEN-1] != a_v[CL_XLEN-1]);
                fz_v = (sum65_v[CL_XLEN-1:0] == {CL_XLEN{1'b0}});
                fn_v = sum65_v[CL_XLEN-1];
                fp_v = ~(^sum65_v[7:0]);
              end
              fa_v = ~nib5_v[4];
            end
            mosaic_pkg::ALU_ADDW: begin
              if (flag_rd_v) r_v = {{(CL_XLEN-32){sum33_v[31]}}, sum33_v[31:0]};
              fc_v = sum33_v[32];
              fv_v = (a_v[31] == b_v[31]) && (sum33_v[31] != a_v[31]);
              fz_v = (sum33_v[31:0] == 32'd0);
              fn_v = sum33_v[31];
              fp_v = ~(^sum33_v[7:0]);
              fa_v = nib5_v[4];
            end
            mosaic_pkg::ALU_SUBW: begin
              sum33_v = {1'b0, a_v[31:0]} + {1'b0, ~b_v[31:0]} + {32'd0, sub_cin_v};
              nib5_v  = {1'b0, a_v[3:0]}  + {1'b0, ~b_v[3:0]}  + {4'd0,  sub_cin_v};
              if (flag_rd_v) r_v = {{(CL_XLEN-32){sum33_v[31]}}, sum33_v[31:0]};
              fc_v = nborrow_m_v ? sum33_v[32] : ~sum33_v[32];
              fv_v = (a_v[31] == ~b_v[31]) && (sum33_v[31] != a_v[31]);
              fz_v = (sum33_v[31:0] == 32'd0);
              fn_v = sum33_v[31];
              fp_v = ~(^sum33_v[7:0]);
              fa_v = ~nib5_v[4];
            end
            mosaic_pkg::ALU_CZERO_EQZ: begin
              if (flag_rd_v) r_v = rd_f_v[3] ? {CL_XLEN{1'b0}} : a_v;
              fz_v = (r_v == {CL_XLEN{1'b0}});
              fn_v = r_v[CL_XLEN-1];
              fp_v = ~(^r_v[7:0]);
            end
            mosaic_pkg::ALU_CZERO_NEZ: begin
              if (flag_rd_v) r_v = !rd_f_v[3] ? {CL_XLEN{1'b0}} : a_v;
              fz_v = (r_v == {CL_XLEN{1'b0}});
              fn_v = r_v[CL_XLEN-1];
              fp_v = ~(^r_v[7:0]);
            end
            mosaic_pkg::ALU_PASSB: begin
              if (flag_rd_v) r_v = {{(CL_XLEN-6){1'b0}}, rd_f_v};
              else if (f8_m_v) fc_v = b_v[0];
              fz_v = (r_v == {CL_XLEN{1'b0}});
              fn_v = r_v[CL_XLEN-1];
              fp_v = ~(^r_v[7:0]);
            end
            default: begin
              if (f8_m_v) begin
                fz_v = (r_v[7:0] == 8'd0);
                fn_v = r_v[7];
                fp_v = ~(^r_v[7:0]);
              end else if (f16_m_v) begin
                fz_v = (r_v[15:0] == 16'd0);
                fn_v = r_v[15];
                fp_v = ~(^r_v[7:0]);
              end else if (zext32_m_v) begin
                fz_v = (r_v[31:0] == 32'd0);
                fn_v = r_v[31];
                fp_v = ~(^r_v[7:0]);
              end else begin
                fz_v = (r_v == {CL_XLEN{1'b0}});
                fn_v = r_v[CL_XLEN-1];
                fp_v = ~(^r_v[7:0]);
              end
            end
          endcase
          if (zext32_m_v) begin
            r_v = {{(CL_XLEN-32){1'b0}}, r_v[31:0]};
          end
        end
        alu_res_eff[lane] = r_v;
        alu_aux6_l        = {fc_v, fv_v, fz_v, fn_v, fp_v, fa_v};
      end
      assign aux6_wb_valid_o[lane]                          = grant_fire[lane] && is_alu[lane];
      assign aux6_wb_rob_idx_o[lane*CL_IDX_W +: CL_IDX_W]   = iq_grant_uop[lane][CL_UOP_ID_W-1 -: CL_IDX_W];
      assign aux6_wb_flags_o[lane*6 +: 6]                   = alu_aux6_l;
      assign aux6_grant_valid_o[lane]                       = iq_grant_valid[lane];
    end
  endgenerate

  // Wave 12C-2: Secondary fused ALU(s) for Pattern 19 (lane 0 always; all lanes when FUS_ALU_PER_LANE)
  logic [CL_XLEN-1:0] fus_alu2_res_c [CL_FUS_LANES];
  generate
    for (genvar fl = 0; fl < CL_FUS_LANES; fl++) begin : g_alu_fus
      logic               fus_alu2_en_l;
      logic [CL_XLEN-1:0] fus_alu2_a_l, fus_alu2_b_l;
      logic [5:0]         fus_alu2_op_l;
      /* verilator lint_off UNUSEDSIGNAL */
      logic               fus_alu2_zero_l;
      /* verilator lint_on UNUSEDSIGNAL */
      assign fus_alu2_en_l = iq_grant_valid[fl] && iq_grant_meta[fl].fus_alu2;
      always_comb begin
        fus_alu2_a_l  = {CL_XLEN{1'b0}};
        fus_alu2_b_l  = {CL_XLEN{1'b0}};
        fus_alu2_op_l = 6'd0;
        if (fus_alu2_en_l) begin
          fus_alu2_op_l = iq_grant_meta[fl].fus_alu2_op;
          if (iq_grant_meta[fl].fus_alu2_dep_s1) begin
            fus_alu2_a_l = alu_result[fl];
          end else begin
            case (iq_grant_meta[fl].fus_alu2_s1_sel)
              2'd1:    fus_alu2_a_l = iq_grant_a[fl];
              2'd2:    fus_alu2_a_l = iq_grant_b[fl];
              2'd3:    fus_alu2_a_l = iq_grant_c[fl];
              default: fus_alu2_a_l = {CL_XLEN{1'b0}};
            endcase
          end
          if (iq_grant_meta[fl].fus_alu2_dep_s2) begin
            fus_alu2_b_l = alu_result[fl];
          end else begin
            case (iq_grant_meta[fl].fus_alu2_s2_sel)
              2'd1:    fus_alu2_b_l = iq_grant_a[fl];
              2'd2:    fus_alu2_b_l = iq_grant_b[fl];
              2'd3:    fus_alu2_b_l = iq_grant_c[fl];
              default: fus_alu2_b_l = {{(CL_XLEN-12){iq_grant_meta[fl].fus_alu2_imm12[11]}},
                                       iq_grant_meta[fl].fus_alu2_imm12};
            endcase
          end
        end
      end
      /* verilator lint_off UNUSEDSIGNAL */
      logic       fus_alu2_tg_fail_unused;
      logic       fus_alu2_cf_unused;
      logic [4:0] fus_alu2_spazo_unused;
      /* verilator lint_on UNUSEDSIGNAL */
      mosaic_alu #(.XLEN(CL_XLEN)) u_alu_fus (
          .a                (fus_alu2_a_l),
          .b                (fus_alu2_b_l),
          .op               (fus_alu2_op_l),
          .result           (fus_alu2_res_c[fl]),
          .zero             (fus_alu2_zero_l),
          .tag_guard_fail_o (fus_alu2_tg_fail_unused),
          .alu_cf_o         (fus_alu2_cf_unused),
          .alu_spazo_o      (fus_alu2_spazo_unused)
      );
    end
  endgenerate

  // ------------------------------------------------------- branch resolution
  /* verilator lint_off UNUSEDSIGNAL */
  // br_sum[0] is deliberately not read: a JALR's bit 0 is cleared, which is the
  // whole of the alignment rule the unit also implements for its own arm.
  logic [CL_XLEN-1:0] br_sum;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [CL_XLEN-1:0] br_target_eff;
  logic               br_taken;
  logic               fus_cmp_taken_c;
  logic               br_taken_eff;
  logic [CL_XLEN-1:0] br_link;
  logic [CL_XLEN-1:0] br_target;
  logic               br_is_taken;

  mosaic_branch_cmp #(.XLEN(CL_XLEN)) u_bcmp (
      .rs1_value    (iq_grant_meta[0].fus_indep_br ? iq_grant_b[0] : iq_grant_a[0]),
      .rs2_value    (iq_grant_meta[0].fus_indep_br ? iq_grant_c[0] : iq_grant_b[0]),
      .branch_funct (iq_grant_meta[0].br_funct),
      .taken        (br_taken)
  );

  // Wave 10D-4 / Wave 11C: Zero-carry-cascade FUS_CMP_BR compare:
  //   - beq/bne vs x0 or rs3 (XOR+NOR, zero carry)
  //   - blt/bge/bltu/bgeu vs x0 (sign/zero test, zero carry)
  //   - blt/bge/bltu/bgeu vs rs3 ONLY when producer ALU op is carry-free (fus_cmp_free=1)
  logic [CL_XLEN-1:0] fus_cmp_lhs_c, fus_cmp_rhs_c;
  logic               fus_cmp_lt_s_c, fus_cmp_lt_u_c;
  always_comb begin
    fus_cmp_lhs_c  = iq_grant_meta[0].fus_cmp_swap ? iq_grant_c[0] : alu_result[0];
    fus_cmp_rhs_c  = iq_grant_meta[0].fus_cmp_swap ? alu_result[0] : iq_grant_c[0];
    fus_cmp_lt_s_c = ($signed(fus_cmp_lhs_c) < $signed(fus_cmp_rhs_c));
    fus_cmp_lt_u_c = (fus_cmp_lhs_c < fus_cmp_rhs_c);
    case (iq_grant_meta[0].br_funct)
      3'b000:  fus_cmp_taken_c = (alu_result[0] == iq_grant_c[0]);
      3'b001:  fus_cmp_taken_c = (alu_result[0] != iq_grant_c[0]);
      3'b100:  fus_cmp_taken_c = iq_grant_meta[0].fus_cmp_free
                               ? fus_cmp_lt_s_c
                               : (iq_grant_meta[0].fus_cmp_swap
                                  ? (!alu_result[0][CL_XLEN-1] && (alu_result[0] != {CL_XLEN{1'b0}}))
                                  : alu_result[0][CL_XLEN-1]);
      3'b101:  fus_cmp_taken_c = iq_grant_meta[0].fus_cmp_free
                               ? !fus_cmp_lt_s_c
                               : (iq_grant_meta[0].fus_cmp_swap
                                  ? (alu_result[0][CL_XLEN-1] || (alu_result[0] == {CL_XLEN{1'b0}}))
                                  : !alu_result[0][CL_XLEN-1]);
      3'b110:  fus_cmp_taken_c = iq_grant_meta[0].fus_cmp_free
                               ? fus_cmp_lt_u_c
                               : (iq_grant_meta[0].fus_cmp_swap
                                  ? (alu_result[0] != {CL_XLEN{1'b0}})
                                  : 1'b0);
      3'b111:  fus_cmp_taken_c = iq_grant_meta[0].fus_cmp_free
                               ? !fus_cmp_lt_u_c
                               : (iq_grant_meta[0].fus_cmp_swap
                                  ? (alu_result[0] == {CL_XLEN{1'b0}})
                                  : 1'b1);
      default: fus_cmp_taken_c = br_taken;
    endcase
  end
  // Wave 23 (P1-6) + v2.6: Speculative 16-condition aux6 branch resolution (lane 0)
  logic aux6_br_taken_c;
  always_comb begin : p_aux6_br_cond
    logic       fc_b, fv_b, fz_b, fn_b;
    logic [1:0] bop2_b;
    bop2_b = iq_grant_meta[0].alu_op[1:0];
    fc_b   = lane_flag_rd_val[0][5];
    fv_b   = lane_flag_rd_val[0][4];
    fz_b   = lane_flag_rd_val[0][3];
    fn_b   = lane_flag_rd_val[0][2];
    case ({bop2_b[0], iq_grant_meta[0].br_funct})
      4'd0:    aux6_br_taken_c =  fz_b;
      4'd1:    aux6_br_taken_c = !fz_b;
      4'd2:    aux6_br_taken_c =  fc_b;
      4'd3:    aux6_br_taken_c = !fc_b;
      4'd4:    aux6_br_taken_c = (fn_b ^ fv_b);
      4'd5:    aux6_br_taken_c = !(fn_b ^ fv_b);
      4'd6:    aux6_br_taken_c = fz_b || (fn_b ^ fv_b);
      4'd7:    aux6_br_taken_c = !fz_b; // 3'b111: BR_AUX_CC_NZ (legacy compatibility)
      4'd8:    aux6_br_taken_c = !fz_b && !(fn_b ^ fv_b);
      4'd9:    aux6_br_taken_c = fc_b || fz_b;
      4'd10:   aux6_br_taken_c = !fc_b && !fz_b;
      4'd11:   aux6_br_taken_c = fc_b && !fz_b;
      4'd12:   aux6_br_taken_c = !fc_b || fz_b;
      4'd13:   aux6_br_taken_c =  fn_b;
      4'd14:   aux6_br_taken_c = !fn_b;
      default: aux6_br_taken_c = bop2_b[1] ? !fv_b : fv_b;
    endcase
  end
  assign br_taken_eff = iq_grant_meta[0].fus_alu_j    ? 1'b1
                      : (lane_flag_rd_en[0]           ? aux6_br_taken_c
                      : (iq_grant_meta[0].fus_indep_br ? br_taken
                      : (iq_grant_meta[0].fus_cmpbr    ? fus_cmp_taken_c : br_taken)));

  // A JALR's target base is a *register* (rs1), not the PC, and
  // mosaic_branch_target has a single `pc` input that it adds the immediate to
  // and from which it also derives `link = pc + 4`. One input cannot be both,
  // so the unit is fed the instruction's own PC (keeping `link` and the
  // PC-relative arms exactly as documented) and the JALR arm is computed here,
  // where the rs1 operand is; `is_taken` still comes from the unit, because the
  // predicate does not depend on the base.
  mosaic_branch_target #(.XLEN(CL_XLEN)) u_btgt (
      .pc           (iq_grant_meta[0].pc),
      // I-041: the link value and the sequential next PC are `pc + length`, and
      // the length is the delivered instruction's (2 for a compressed jump).
      .insn_len     (iq_grant_meta[0].insn_len),
      .imm          (iq_grant_imm[0]),
      .is_branch    (iq_grant_meta[0].class_ == mosaic_uop_pkg::UOP_BRANCH &&
                     !iq_grant_meta[0].is_jal && !iq_grant_meta[0].is_jalr),
      .is_jal       (iq_grant_meta[0].is_jal),
      .is_jalr      (iq_grant_meta[0].is_jalr),
      .branch_taken (br_taken_eff),
      .link         (br_link),
      .target       (br_target),
      .is_taken     (br_is_taken)
  );

  logic [CL_XLEN-1:0] br_link_eff;
  always_comb begin
    br_sum        = iq_grant_a[0] + iq_grant_imm[0];
    br_target_eff = iq_grant_meta[0].is_jalr
                  ? ((cvm_mode_i && iq_grant_meta[0].br_funct[0]) ? br_sum : {br_sum[CL_XLEN-1:1], 1'b0})
                  : br_target;
    br_link_eff   = (cvm_mode_i &&
                     ((iq_grant_meta[0].is_jal && iq_grant_meta[0].br_funct[0]) ||
                      (iq_grant_meta[0].is_jalr && iq_grant_meta[0].br_funct[1])))
                  ? {br_link[CL_XLEN-1:1], 1'b1}
                  : br_link;
  end

  // ------------------------------------------------------- per-lane results
  function automatic logic ClRobIsYounger(input logic [CL_IDX_W-1:0] idx);
    logic [CL_OCC_W-1:0] dist_v;
    if (idx >= pflush_head_i) dist_v = CL_OCC_W'(idx) - CL_OCC_W'(pflush_head_i);
    else                      dist_v = (CL_OCC_W'(CL_ROB_N) - CL_OCC_W'(pflush_head_i)) + CL_OCC_W'(idx);
    ClRobIsYounger = pflush_valid_i && (dist_v >= pflush_keep_i);
  endfunction

  mosaic_uop_pkg::wb_event_t wb_ev_q [CL_ALU_PER_CLUSTER];
  mosaic_uop_pkg::wb_event_t wb_fus_ev_q [CL_FUS_LANES];
  logic [CL_ALU_PER_CLUSTER-1:0] wb_v_q, wb_lane_kill;
  logic [CL_FUS_LANES-1:0] wb_fus_v_q, wb_fus_kill_c, fus_res_free_c;
  logic [CL_ALU_PER_CLUSTER-1:0] res_free;
  logic [CL_LANE_W-1:0] wb_cursor_q, wb_lock_idx_q, wb_sel;
  logic wb_lock_q, wb_found;

  always_comb begin
    for (int unsigned lane = 0; lane < CL_ALU_PER_CLUSTER; lane++) begin
      wb_lane_kill[lane] = wb_v_q[lane] && ClRobIsYounger(wb_ev_q[lane].id.rob_index);
    end
    for (int unsigned fl = 0; fl < CL_FUS_LANES; fl++) begin
      wb_fus_kill_c[fl]  = wb_fus_v_q[fl] && ClRobIsYounger(wb_fus_ev_q[fl].id.rob_index);
      fus_res_free_c[fl] = !wb_fus_v_q[fl];
    end
    fus_wb_valid_o    = wb_fus_v_q[0] && !wb_fus_kill_c[0] && !rst && !flush && (purge_state == ST_RUN);
    fus_wb_ev_o       = wb_fus_ev_q[0];
    fus_res_free_c[0] = !wb_fus_v_q[0] || (fus_wb_valid_o && fus_wb_ready_i);
    if (CL_FUS_LANES >= 2) begin
      fus_wb1_valid_o              = wb_fus_v_q[CL_FUS_LANE1] && !wb_fus_kill_c[CL_FUS_LANE1] &&
                                     !rst && !flush && (purge_state == ST_RUN);
      fus_wb1_ev_o                 = wb_fus_ev_q[CL_FUS_LANE1];
      fus_res_free_c[CL_FUS_LANE1] = !wb_fus_v_q[CL_FUS_LANE1] || (fus_wb1_valid_o && fus_wb1_ready_i);
    end else begin
      fus_wb1_valid_o = 1'b0;
      fus_wb1_ev_o    = '0;
    end
  end

  localparam int unsigned CL_LANE1 = (CL_ALU_PER_CLUSTER >= 2) ? 1 : 0;
  logic dual_wb_mode_c;
  assign dual_wb_mode_c = (CL_ALU_PER_CLUSTER >= 2) && wb1_en_i;

  // Lock an offered packet under backpressure: a newly filled earlier lane must
  // not replace the packet already presented. Advance only on acceptance.
  always_comb begin
    logic [CL_LANE_W-1:0] probe;
    wb_found = 1'b0;
    wb_sel = wb_cursor_q;
    probe = wb_cursor_q;
    if (dual_wb_mode_c) begin
      wb_found  = wb_v_q[0] && !wb_lane_kill[0];
      wb_sel    = '0;
      wb_valid  = wb_v_q[0] && !wb_lane_kill[0] && !rst && !flush && (purge_state == ST_RUN);
      wb_ev     = wb_ev_q[0];
      wb1_valid = wb_v_q[CL_LANE1] && !wb_lane_kill[CL_LANE1] && !rst && !flush && (purge_state == ST_RUN);
      wb1_ev    = wb_ev_q[CL_LANE1];
    end else begin
      if (wb_lock_q) begin
        wb_found = wb_v_q[wb_lock_idx_q] && !wb_lane_kill[wb_lock_idx_q];
        wb_sel = wb_lock_idx_q;
      end else begin
        for (int unsigned lane = 0; lane < CL_ALU_PER_CLUSTER; lane++) begin
          if (!wb_found && wb_v_q[probe] && !wb_lane_kill[probe]) begin
            wb_found = 1'b1;
            wb_sel = probe;
          end
          probe = (probe == CL_LANE_W'(CL_ALU_PER_CLUSTER-1)) ? '0 :
                   probe + CL_LANE_W'(1);
        end
      end
      wb_valid  = wb_found && !rst && !flush && (purge_state == ST_RUN);
      wb_ev     = wb_ev_q[wb_sel];
      wb1_valid = 1'b0;
      wb1_ev    = '0;
    end
  end

  always_comb begin
    for (int unsigned lane = 0; lane < CL_ALU_PER_CLUSTER; lane++) begin
      if (dual_wb_mode_c) begin
        if (lane == 0) begin
          res_free[lane] = !wb_v_q[lane] || (wb_valid && wb_ready);
        end else if (lane == 1) begin
          res_free[lane] = !wb_v_q[lane] || (wb1_valid && wb1_ready);
        end else begin
          res_free[lane] = !wb_v_q[lane];
        end
      end else begin
        res_free[lane] = !wb_v_q[lane] ||
                        (wb_valid && wb_ready && wb_sel == CL_LANE_W'(lane));
      end
    end
  end

  // ------------------------------------------------------ redirect request reg
  logic              rr_v_q;
  logic [CL_XLEN-1:0] rr_pc_q;
  logic [CL_IDX_W-1:0] rr_idx_q;
  logic [CL_RGEN_W-1:0] rr_gen_q;
  logic              rr_taken_q;

  logic rr_free;
  assign rr_free = !rr_v_q || redir_req_ack;

  assign redir_req_valid     = rr_v_q && !flush && (purge_state == ST_RUN) && !ClRobIsYounger(rr_idx_q);
  assign redir_req_pc        = rr_pc_q;
  assign redir_req_rob_index = rr_idx_q;
  assign redir_req_rob_gen   = rr_gen_q;
  assign redir_req_taken     = rr_taken_q;

  // ----------------------------------------------------------------- routing
  logic is_branch, is_md, is_fp, is_other;
  always_comb begin
    is_branch = iq_grant_meta[0].class_ == mosaic_uop_pkg::UOP_BRANCH;
    is_md = iq_grant_meta[0].class_ == mosaic_uop_pkg::UOP_MULDIV;
    is_fp = iq_grant_meta[0].class_ == mosaic_uop_pkg::UOP_FP;
    for (int unsigned lane = 0; lane < CL_ALU_PER_CLUSTER; lane++) begin
      is_alu[lane] = iq_grant_meta[lane].class_ == mosaic_uop_pkg::UOP_ALU;
      iq_grant_enable[lane] = !flush && !pflush_valid_i && (purge_state == ST_RUN);
      iq_grant_ready[lane] = iq_grant_enable[lane] && is_alu[lane] && res_free[lane] &&
                             (dual_flags_en_i || !aux6_rd_en_i[lane] || aux6_rd_ready_i[lane]) &&
                             ((lane < CL_FUS_LANES)
                              ? (!(iq_grant_meta[lane].fus_alu2 && iq_grant_meta[lane].fus_dst2_v) ||
                                 fus_res_free_c[(lane < CL_FUS_LANES) ? lane : 0])
                              : !iq_grant_meta[lane].fus_alu2);
      if (lane == 0 && iq_grant_enable[lane]) begin
        if (is_branch) iq_grant_ready[lane] = res_free[lane] && rr_free &&
                                              (dual_flags_en_i || !aux6_rd_en_i[0] || aux6_rd_ready_i[0]);
        else if (is_md) iq_grant_ready[lane] = md_req_ready;
        else if (is_fp) iq_grant_ready[lane] = fp_req_ready;
      end
`ifdef MOSAIC_CLUSTER_MUTANT_COLLAPSE_ALUS
      // Real hardware control: extra IQ lanes cannot execute on their ALUs.
      // cluster.alu_parallel_completion must fail its same-edge check.
      if (lane != 0) begin
        iq_grant_enable[lane] = 1'b0;
        iq_grant_ready[lane] = 1'b0;
      end
`endif
    end
    is_other = !(is_alu[0] || is_branch || is_md || is_fp);
  end
  assign grant_fire = iq_grant_valid & iq_grant_ready;
  assign ins_ready  = iq_ins_ready  && !flush && !pflush_valid_i && (purge_state == ST_RUN);
  assign ins1_ready = iq_ins1_ready && !flush && !pflush_valid_i && (purge_state == ST_RUN);

  // ------------------------------------------------------------- shared out
  // Operand isolation (OI-6): clamp shared MulDiv and FP operand buses to 0
  // whenever no valid request is dispatched so integer ALU/branch cycles do
  // not toggle downstream MulDiv/FP unpack and datapath cones.
  assign md_req_valid        = grant_fire[0] && is_md;
  assign md_req_op           = iq_grant_meta[0].md_op;
  assign md_req_w            = iq_grant_meta[0].md_w;
  assign md_req_a            = md_req_valid ? iq_grant_a[0] : {CL_XLEN{1'b0}};
  assign md_req_b            = md_req_valid ? iq_grant_b[0] : {CL_XLEN{1'b0}};
  assign md_req_rob_index    = iq_grant_uop[0][CL_UOP_ID_W-1 -: CL_IDX_W];
  assign md_req_rob_gen      = iq_grant_uop[0][CL_UOP_W +: CL_RGEN_W];
  assign md_req_uop_index    = iq_grant_uop[0][CL_UOP_W-1:0];
  assign md_req_dst_tag      = iq_grant_dst_tag[0];
  assign md_req_dst_gen      = iq_grant_dst_gen[0];
  assign md_req_mac_valid_o  = iq_grant_meta[0].fus_mac;
  assign md_req_mac_addw_o   = iq_grant_meta[0].fus_mac_addw;
  assign md_req_mac_dst2_v_o = iq_grant_meta[0].fus_dst2_v;
  assign md_req_mac_c_o      = (md_req_valid && iq_grant_meta[0].fus_mac)
                               ? iq_grant_c[0] : {CL_XLEN{1'b0}};
  assign md_req_dst2_tag_o   = iq_grant_meta[0].fus_dst2_tag;
  assign md_req_dst2_gen_o   = iq_grant_meta[0].fus_dst2_gen[CL_IGEN_W-1:0];

  assign fp_req_valid     = grant_fire[0] && is_fp;
  assign fp_req_op        = iq_grant_meta[0].fp_op;
  assign fp_req_fmt       = iq_grant_meta[0].fp_fmt;
  assign fp_req_rm        = iq_grant_meta[0].fp_rm;
  assign fp_req_dst_fp    = iq_grant_meta[0].fp_dst_fp;
  assign fp_req_src1_fp   = iq_grant_meta[0].fp_src1_fp;
  assign fp_req_src2_fp   = iq_grant_meta[0].fp_src2_fp;
  assign fp_req_iw        = iq_grant_meta[0].fp_iw;
  assign fp_req_is        = iq_grant_meta[0].fp_is;
  // FLI carries its constant-table index in the decoded immediate.
  assign fp_req_a         = fp_req_valid
                            ? (iq_grant_meta[0].fp_op == mosaic_pkg::FP_FLI
                               ? iq_grant_imm[0] : iq_grant_a[0])
                            : {CL_XLEN{1'b0}};
  assign fp_req_b         = fp_req_valid ? iq_grant_b[0] : {CL_XLEN{1'b0}};
  assign fp_req_c         = fp_req_valid ? iq_grant_c[0] : {CL_XLEN{1'b0}};
  assign fp_req_rob_index = iq_grant_uop[0][CL_UOP_ID_W-1 -: CL_IDX_W];
  assign fp_req_rob_gen   = iq_grant_uop[0][CL_UOP_W +: CL_RGEN_W];
  assign fp_req_uop_index = iq_grant_uop[0][CL_UOP_W-1:0];
  assign fp_req_dst_tag   = iq_grant_dst_tag[0];
  assign fp_req_dst_gen   = iq_grant_dst_gen[0];

  // ------------------------------------------------------------- counters
  logic [31:0] alu_ctr, branch_ctr, md_ctr, refuse_ctr, purge_ctr;
  logic [31:0] alu_issued;
  always_comb begin
    alu_issued = '0;
    for (int unsigned lane = 0; lane < CL_ALU_PER_CLUSTER; lane++) begin
      if (grant_fire[lane] && is_alu[lane]) alu_issued = alu_issued + 32'd1;
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      alu_ctr    <= 32'd0;
      branch_ctr <= 32'd0;
      md_ctr     <= 32'd0;
      refuse_ctr <= 32'd0;
      purge_ctr  <= 32'd0;
    end else begin
      if (alu_issued != 0) alu_ctr <= alu_ctr + alu_issued;
      if (grant_fire[0] && is_branch) branch_ctr <= branch_ctr + 32'd1;
      if (grant_fire[0] && is_md) md_ctr <= md_ctr + 32'd1;
      if (iq_grant_valid[0] && is_other && !flush && (purge_state == ST_RUN))
        refuse_ctr <= refuse_ctr + 32'd1;
      if (purge_kill || (fast_flush_i && flush)) purge_ctr <= purge_ctr + 32'd1;
    end
  end

  // --------------------------------------------------------- result capture
  always_ff @(posedge clk) begin
    if (rst) begin
      wb_v_q <= '0;
      wb_fus_v_q <= '0;
      wb_cursor_q <= '0;
      wb_lock_q <= 1'b0;
      wb_lock_idx_q <= '0;
      rr_v_q  <= 1'b0;
      rr_pc_q <= {CL_XLEN{1'b0}};
      rr_idx_q <= {CL_IDX_W{1'b0}};
      rr_gen_q <= {CL_RGEN_W{1'b0}};
      rr_taken_q <= 1'b0;
    end else begin
      if (flush || (purge_state != ST_RUN)) begin
        wb_v_q <= '0;
        wb_fus_v_q <= '0;
        wb_lock_q <= 1'b0;
        rr_v_q <= 1'b0;
      end else begin
        for (int unsigned fl = 0; fl < CL_FUS_LANES; fl++) begin
          if ((fl == 0) ? (fus_wb_valid_o && fus_wb_ready_i)
                        : (fus_wb1_valid_o && fus_wb1_ready_i)) begin
            wb_fus_v_q[fl] <= 1'b0;
          end
          if (wb_fus_kill_c[fl]) begin
            wb_fus_v_q[fl] <= 1'b0;
          end else if (grant_fire[fl] && is_alu[fl] &&
                       iq_grant_meta[fl].fus_alu2 && iq_grant_meta[fl].fus_dst2_v) begin
            wb_fus_v_q[fl] <= 1'b1;
          end
        end
        if (dual_wb_mode_c) begin
          if (wb_valid && wb_ready)   wb_v_q[0]        <= 1'b0;
          if (wb1_valid && wb1_ready) wb_v_q[CL_LANE1] <= 1'b0;
          wb_lock_q <= 1'b0;
        end else if (wb_valid && wb_ready) begin
          wb_v_q[wb_sel] <= 1'b0;
          wb_cursor_q <= (wb_sel == CL_LANE_W'(CL_ALU_PER_CLUSTER-1)) ? '0 :
                          wb_sel + CL_LANE_W'(1);
          wb_lock_q <= 1'b0;
        end else if (wb_valid) begin
          wb_lock_q <= 1'b1;
          wb_lock_idx_q <= wb_sel;
        end
        for (int unsigned lane = 0; lane < CL_ALU_PER_CLUSTER; lane++) begin
          if (wb_lane_kill[lane]) begin
            wb_v_q[lane] <= 1'b0;
          end else if (grant_fire[lane] && (is_alu[lane] || (lane == 0 && is_branch))) begin
            wb_ev_q[lane].dst.tag <= iq_grant_dst_tag[lane];
            wb_ev_q[lane].dst.gen <= mosaic_uop_pkg::GEN_W'(iq_grant_dst_gen[lane]);
            wb_ev_q[lane].dst.x0 <= iq_grant_dst_tag[lane] == '0;
            wb_ev_q[lane].value_valid <= iq_grant_dst_tag[lane] != '0 &&
                (is_alu[lane] || iq_grant_meta[lane].writes_link ||
                 (lane == 0 && iq_grant_meta[0].fus_cmpbr));
            wb_ev_q[lane].value <= (lane == 0 && is_branch && !iq_grant_meta[0].fus_cmpbr)
                                 ? br_link_eff
                                 : (((lane < CL_FUS_LANES) && is_alu[lane] &&
                                     iq_grant_meta[lane].fus_alu2 && !iq_grant_meta[lane].fus_dst2_v)
                                    ? fus_alu2_res_c[(lane < CL_FUS_LANES) ? lane : 0] : alu_res_eff[lane]);
            wb_ev_q[lane].exc.valid <= 1'b0;
            wb_ev_q[lane].exc.cause <= '0;
            wb_ev_q[lane].exc.tval <= '0;
            wb_ev_q[lane].is_store <= 1'b0;
            wb_ev_q[lane].is_load <= 1'b0;
            wb_ev_q[lane].id.hart <= CL_HART_W'(HART_ID);
            wb_ev_q[lane].id.rob_index <= iq_grant_uop[lane][CL_UOP_ID_W-1 -: CL_IDX_W];
            wb_ev_q[lane].id.rob_gen <= iq_grant_uop[lane][CL_UOP_W +: CL_RGEN_W];
            wb_ev_q[lane].id.uop_index <= iq_grant_uop[lane][CL_UOP_W-1:0];
`ifdef MOSAIC_CLUSTER_MUTANT_DROP_EXTRA_RESULT
            // Real completion loss: the uop executes and leaves the IQ, but its
            // extra-lane result never becomes visible to the WB consumer.
            if (lane == 0) wb_v_q[lane] <= 1'b1;
`else
            wb_v_q[lane] <= 1'b1;
`endif
          end
        end
        if (wb_lock_q && wb_lane_kill[wb_lock_idx_q]) begin
          wb_lock_q <= 1'b0;
        end
      end

      // A branch resolution is always raised (taken or not): the arbiter's
      // acknowledgement is what accounts for it and frees the slot.
      if (rr_v_q && (redir_req_ack || ClRobIsYounger(rr_idx_q))) begin
        rr_v_q <= 1'b0;
      end
      if (grant_fire[0] && is_branch) begin
        rr_pc_q    <= br_target_eff;
        rr_idx_q   <= iq_grant_uop[0][CL_UOP_ID_W-1 -: CL_IDX_W];
        rr_gen_q   <= iq_grant_uop[0][CL_UOP_W +: CL_RGEN_W];
`ifdef MOSAIC_CLUSTER_MUTANT_IGNORE_TAKEN
        // NEGATIVE CONTROL: the resolution is raised as not taken whatever the
        // comparator said. The arbiter then never redirects, the fall-through
        // path keeps running, and the wrong-path instructions retire:
        // CASE=core.corpus_branch must fail on the first instruction after a
        // taken branch. This is the "a branch's resolution is not taken into
        // account" control.
        rr_taken_q <= 1'b0;
`else
        rr_taken_q <= br_is_taken;
`endif
        rr_v_q     <= 1'b1;
      end
    end
  end

  // Wave 12C-2: Clock-only unreset payload register(s) for Pattern 19 dual-dest secondary WB
  always_ff @(posedge clk) begin
    for (int unsigned fl = 0; fl < CL_FUS_LANES; fl++) begin
      if (!flush && (purge_state == ST_RUN) && grant_fire[fl] && is_alu[fl] &&
          iq_grant_meta[fl].fus_alu2 && iq_grant_meta[fl].fus_dst2_v) begin
        wb_fus_ev_q[fl].dst.tag      <= iq_grant_meta[fl].fus_dst2_tag;
        wb_fus_ev_q[fl].dst.gen      <= iq_grant_meta[fl].fus_dst2_gen;
        wb_fus_ev_q[fl].dst.x0       <= (iq_grant_meta[fl].fus_dst2_tag == '0);
        wb_fus_ev_q[fl].value_valid  <= (iq_grant_meta[fl].fus_dst2_tag != '0);
        wb_fus_ev_q[fl].value        <= fus_alu2_res_c[fl];
        wb_fus_ev_q[fl].exc.valid    <= 1'b0;
        wb_fus_ev_q[fl].exc.cause    <= '0;
        wb_fus_ev_q[fl].exc.tval     <= '0;
        wb_fus_ev_q[fl].is_store     <= 1'b0;
        wb_fus_ev_q[fl].is_load      <= 1'b0;
        wb_fus_ev_q[fl].id.hart      <= CL_HART_W'(HART_ID);
        wb_fus_ev_q[fl].id.rob_index <= iq_grant_uop[fl][CL_UOP_ID_W-1 -: CL_IDX_W];
        wb_fus_ev_q[fl].id.rob_gen   <= iq_grant_uop[fl][CL_UOP_W +: CL_RGEN_W];
        wb_fus_ev_q[fl].id.uop_index <= CL_UOP_W'(1);
      end
    end
  end

  // ------------------------------------------------------------ purge FSM
  always_comb begin
    purge_kill = (purge_state == ST_KILL);
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      purge_state <= ST_RUN;
      scan_i      <= {CL_IDX_L{1'b0}};
      kill_idx_q  <= {CL_IDX_W{1'b0}};
      kill_gen_q  <= {CL_RGEN_W{1'b0}};
    end else begin
      case (purge_state)
        ST_RUN: begin
          if (flush && !fast_flush_i) begin
            purge_state <= ST_SCAN;
            scan_i      <= {CL_IDX_L{1'b0}};
          end
        end
        ST_SCAN: begin
          if (iq_obs_valid) begin
            // Latch the identity of the first present entry, then kill it and
            // everything younger on the next cycle.
            kill_idx_q  <= iq_obs_uop[CL_UOP_ID_W-1 -: CL_IDX_W];
            kill_gen_q  <= iq_obs_uop[CL_IGEN_W + CL_UOP_W - 1 -: CL_RGEN_W];
            purge_state <= ST_KILL;
          end else if (scan_i == CL_IDX_L'(CL_DEPTH - 1)) begin
            purge_state <= ST_RUN;   // nothing left: the queue is empty
          end else begin
            scan_i <= scan_i + CL_IDX_L'(1);
          end
        end
        ST_KILL: begin
          // The kill removes at least the named entry, so a rescan strictly
          // shrinks the queue and the loop terminates.
          purge_state <= ST_SCAN;
          scan_i      <= {CL_IDX_L{1'b0}};
        end
        default: purge_state <= ST_RUN;
      endcase
    end
  end

  // ==========================================================================
  // The local bypass (I-027), integrated with I-029 steering
  // ==========================================================================
  // Lane zero retains the singleton local bypass: its ALU or branch result is
  // tapped before the lane's result register and registered in the bypass slot.
  // Extra lanes publish through the durable WB wakeup, preserving the single
  // value-visible bypass port without dropping any completed producer.
  // The bypass slot's identity and value are offered as a second, earlier
  // value-visible wakeup (see mosaic_iq's `wu2_*`). Every rule the unit states
  // is kept: the producer must write a value and not be a squashed macro (a
  // redirect clears the slot before it can forward), and the durable path is
  // untouched -- the later broadcast for the same identity is still delivered
  // and is still the duplicate the issue queue already ignores.
  //
  // Armed by the fabric strategy. With it low the slot is emptied and the wakeup
  // port is idle, so the cluster uses the fixed baseline.
  logic                    bp_p_valid;
  logic                    bp_src_valid;
  logic [CL_TAG_W-1:0]     bp_src_tag;
  // The bypass's generation width is the PRF identity's (8), one bit wider
  // than the issue queue's integer namespace (7); the extra bit is always 0.
  /* verilator lint_off UNUSEDSIGNAL */
  logic [mosaic_id_pkg::MOSAIC_ID_W_PRF_GEN-1:0] bp_src_gen;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [CL_XLEN-1:0]      bp_src_value;
  logic                    bp_wu2_valid;
  logic                    bp_captured;
  logic [31:0]             bp_captured_ctr;
  /* verilator lint_off UNUSEDSIGNAL */
  // The unit's per-candidate operand-resolution ports. This core's issue queue
  // resolves operands from *wakeups*, so the cluster takes the bypass as the
  // earlier wakeup above and does not present a candidate to the per-candidate
  // ports; they remain the module's own contract and CASE=bypass.local_raw_chain
  // is their evidence. The port must be driven, so these are declared and left.
  logic                    bp_s1_hit, bp_s2_hit, bp_fb_s1_sel, bp_fb_s2_sel;
  logic                    bp_s1_rdy, bp_s2_rdy, bp_s1_src, bp_s2_src;
  logic [CL_XLEN-1:0]      bp_s1_val, bp_s2_val;
  logic                    bp_slot_valid;
  logic [CL_TAG_W-1:0]     bp_slot_tag;
  logic [mosaic_id_pkg::MOSAIC_ID_W_PRF_GEN-1:0] bp_slot_gen;
  logic [CL_IDX_W-1:0]     bp_slot_rob_index;
  logic [CL_RGEN_W-1:0]    bp_slot_rob_gen;
  logic [CL_UOP_W-1:0]     bp_slot_uop_index;
  logic                    bp_unauth;
  logic [31:0]             bp_hit_ctr, bp_miss_ctr, bp_id_reject_ctr;
  logic [1:0]              bp_s1_src_n, bp_s2_src_n;
  /* verilator lint_on UNUSEDSIGNAL */

  // The tap: a value-writing ALU or branch macro, in the cycle its functional
  // unit computed it, and before the result register. A branch that writes no
  // link and any uop with no destination contribute nothing.
  assign bp_p_valid = grant_fire[0] &&
                      (iq_grant_dst_tag[0] != {CL_TAG_W{1'b0}}) &&
                      (is_alu[0] || (is_branch && (iq_grant_meta[0].writes_link ||
                                                   iq_grant_meta[0].fus_cmpbr)));

  mosaic_cluster_bypass u_bypass (
      .clk            (clk),
      .rst            (rst),
      .bp_en          (fab_dyn),
      .p_valid        (bp_p_valid),
      // Every grant this cluster issues belongs to an allocated, unsquashed
      // macro: the issue queue removes a killed macro, and a redirect purges
      // the queue before a stale macro can be granted. The unit's identity
      // discipline (a withdrawn grant is never forwarded) is therefore not
      // narrowed here, and its own case drives the refusal directly.
      .p_authorised   (1'b1),
      .p_tag          (iq_grant_dst_tag[0]),
      .p_gen          (mosaic_id_pkg::MOSAIC_ID_W_PRF_GEN'(iq_grant_dst_gen[0])),
      .p_rob_index    (iq_grant_uop[0][CL_UOP_ID_W-1 -: CL_IDX_W]),
      .p_rob_gen      (iq_grant_uop[0][CL_UOP_W +: CL_RGEN_W]),
      .p_uop_index    (iq_grant_uop[0][CL_UOP_W-1:0]),
      .p_value        ((is_branch && !iq_grant_meta[0].fus_cmpbr) ? br_link_eff
                       : ((is_alu[0] && iq_grant_meta[0].fus_alu2 && !iq_grant_meta[0].fus_dst2_v)
                          ? fus_alu2_res_c[0] : alu_res_eff[0])),
      .flush          (flush || (pflush_valid_i && bp_slot_valid && ClRobIsYounger(bp_slot_rob_index))),
      // The durable broadcast, so the unit's own fallback rule is the same one
      // the queue already takes.
      .w_valid        (wu_valid),
      .w_tag          (wu_tag),
      .w_gen          (mosaic_id_pkg::MOSAIC_ID_W_PRF_GEN'(wu_gen)),
      .w_val          (wu_val),
      // No candidate is presented (see the note above).
      .c_valid        (1'b0),
      .c_s1_tag       ({CL_TAG_W{1'b0}}),
      .c_s1_gen       (mosaic_id_pkg::MOSAIC_ID_W_PRF_GEN'(1'b0)),
      .c_s1_need      (1'b0),
      .c_s2_tag       ({CL_TAG_W{1'b0}}),
      .c_s2_gen       (mosaic_id_pkg::MOSAIC_ID_W_PRF_GEN'(1'b0)),
      .c_s2_need      (1'b0),
      .bp_s1_hit      (bp_s1_hit),
      .bp_s2_hit      (bp_s2_hit),
      .fb_s1_sel      (bp_fb_s1_sel),
      .fb_s2_sel      (bp_fb_s2_sel),
      .s1_rdy         (bp_s1_rdy),
      .s2_rdy         (bp_s2_rdy),
      .s1_val         (bp_s1_val),
      .s2_val         (bp_s2_val),
      .s1_src         (bp_s1_src_n),
      .s2_src         (bp_s2_src_n),
      .slot_valid     (bp_slot_valid),
      .slot_tag       (bp_slot_tag),
      .slot_gen       (bp_slot_gen),
      .slot_rob_index (bp_slot_rob_index),
      .slot_rob_gen   (bp_slot_rob_gen),
      .slot_uop_index (bp_slot_uop_index),
      .bp_src_valid   (bp_src_valid),
      .bp_src_tag     (bp_src_tag),
      .bp_src_gen     (bp_src_gen),
      .bp_src_value   (bp_src_value),
      .o_slot_captured(bp_captured),
      .o_unauth       (bp_unauth),
      .o_hit_ctr      (bp_hit_ctr),
      .o_miss_ctr     (bp_miss_ctr),
      .o_unauth_ctr   (o_bp_unauth_ctr),
      .o_id_reject_ctr(bp_id_reject_ctr),
      .o_flush_ctr    (o_bp_flush_ctr)
  );

  logic                    fast_bp_use_wb;
  logic [CL_TAG_W-1:0]     wu2_tag_eff;
  logic [CL_IGEN_W-1:0]    wu2_gen_eff;
  logic [CL_XLEN-1:0]      wu2_val_eff;

  assign fast_bp_use_wb = fast_bypass_i && !bp_src_valid && !flush && !pflush_valid_i &&
                          (purge_state == ST_RUN) && wb_valid && wb_ev.value_valid;
  assign bp_wu2_valid   = (fab_dyn && bp_src_valid) || fast_bp_use_wb;
  assign wu2_tag_eff    = bp_src_valid ? bp_src_tag : wb_ev.dst.tag;
  assign wu2_gen_eff    = bp_src_valid ? bp_src_gen[CL_IGEN_W-1:0] : wb_ev.dst.gen[CL_IGEN_W-1:0];
  assign wu2_val_eff    = bp_src_valid ? bp_src_value : wb_ev.value;

  always_ff @(posedge clk) begin
    if (rst) begin
      bp_captured_ctr <= 32'd0;
    end else if (bp_captured) begin
      bp_captured_ctr <= bp_captured_ctr + 32'd1;
    end
  end
  assign o_bp_captured_ctr = bp_captured_ctr;

  // ------------------------------------------------------------------- IQ
  // mosaic_iq declares its geometry as `localparam` entries in its parameter
  // port list, so it cannot be overridden and is not: the generated package is
  // the only source of the geometry on both sides.
/* verilator lint_off PINCONNECTEMPTY */
  mosaic_iq #(
      .EXTRA_WU        (EXTRA_WU),
      .FUS_ALU_ANY_LANE(FUS_ALU_PER_LANE && (CL_ALU_PER_CLUSTER >= 2)),
      .HAS_RS3         (HAS_RS3),
      .NUM_THREADS     (NUM_THREADS)
  ) u_iq (
      .clk             (clk),
      .rst             (rst),

      .ins_valid       (ins_valid && !flush && !pflush_valid_i && (purge_state == ST_RUN)),
      .ins_ready       (iq_ins_ready),
      .ins_uop         (ins_uop),
      .ins_meta        (ins_meta),
      .ins_imm         (ins_imm),
      .ins_src1_tag    (ins_src1_tag),
      .ins_src1_gen    (ins_src1_gen),
      .ins_src1_ready  (ins_src1_ready),
      .ins_src1_val    (ins_src1_val),
      .ins_src2_tag    (ins_src2_tag),
      .ins_src2_gen    (ins_src2_gen),
      .ins_src2_ready  (ins_src2_ready),
      .ins_src2_val    (ins_src2_val),
      .ins_src3_tag    (ins_src3_tag),
      .ins_src3_gen    (ins_src3_gen),
      .ins_src3_ready  (ins_src3_ready),
      .ins_src3_val    (ins_src3_val),
      .ins_dst_tag     (ins_dst_tag),
      .ins_dst_gen     (ins_dst_gen),
      .ins1_valid      (ins1_valid && !flush && !pflush_valid_i && (purge_state == ST_RUN)),
      .ins1_ready      (iq_ins1_ready),
      .ins1_uop        (ins1_uop),
      .ins1_meta       (ins1_meta),
      .ins1_imm        (ins1_imm),
      .ins1_src1_tag   (ins1_src1_tag),
      .ins1_src1_gen   (ins1_src1_gen),
      .ins1_src1_ready (ins1_src1_ready),
      .ins1_src1_val   (ins1_src1_val),
      .ins1_src2_tag   (ins1_src2_tag),
      .ins1_src2_gen   (ins1_src2_gen),
      .ins1_src2_ready (ins1_src2_ready),
      .ins1_src2_val   (ins1_src2_val),
      .ins1_src3_tag   (ins1_src3_tag),
      .ins1_src3_gen   (ins1_src3_gen),
      .ins1_src3_ready (ins1_src3_ready),
      .ins1_src3_val   (ins1_src3_val),
      .ins1_dst_tag    (ins1_dst_tag),
      .ins1_dst_gen    (ins1_dst_gen),

      .wu_valid        (wu_valid),
      .wu_tag          (wu_tag),
      .wu_gen          (wu_gen),
      .wu_val          (wu_val),

      // The local bypass's earlier wakeup (I-029). Armed by the strategy; the
      // queue applies it with the durable port's own rules, so a later broadcast
      // for the same identity is still the duplicate it already ignores.
      .wu2_valid       (bp_wu2_valid),
      .wu2_tag         (wu2_tag_eff),
      .wu2_gen         (wu2_gen_eff),
      .wu2_val         (wu2_val_eff),

      .wu3_valid       (wu3_valid),
      .wu3_tag         (wu3_tag),
      .wu3_gen         (wu3_gen),
      .wu3_val         (wu3_val),
      .wu4_valid       (wu4_valid),
      .wu4_tag         (wu4_tag),
      .wu4_gen         (wu4_gen),
      .wu4_val         (wu4_val),
      .wu5_valid       (wu5_valid),
      .wu5_tag         (wu5_tag),
      .wu5_gen         (wu5_gen),
      .wu5_val         (wu5_val),
      .wu6_valid       (wu6_valid),
      .wu6_tag         (wu6_tag),
      .wu6_gen         (wu6_gen),
      .wu6_val         (wu6_val),
      .wux_valid       (wux_valid),
      .wux_tag         (wux_tag),
      .wux_gen         (wux_gen),
      .wux_val         (wux_val),

      .grant_enable    (iq_grant_enable),
      .grant_valid     (iq_grant_valid),
      .grant_ready     (iq_grant_ready),
      .grant_uop       (iq_grant_uop),
      .grant_meta      (iq_grant_meta),
      .grant_imm       (iq_grant_imm),
      .grant_a         (iq_grant_a),
      .grant_b         (iq_grant_b),
      .grant_c         (iq_grant_c),
      .grant_dst_tag   (iq_grant_dst_tag),
      .grant_dst_gen   (iq_grant_dst_gen),
      .grant_index     (iq_unused_grant_index),

      .kill_valid      (iq_kill_valid),
      .kill_rob_index  (iq_kill_index),
      .kill_rob_gen    (iq_kill_gen),
      .kill_younger    (iq_kill_younger),
      .flush_all_i     (fast_flush_i && flush),
      .pflush_valid_i  (pflush_valid_i),
      .pflush_head_i   (pflush_head_i),
      .pflush_keep_i   (pflush_keep_i),

      .o_occupied      (o_occupied),
      .o_count         (iq_count),
      .o_full          (o_full),
      .o_dst_conflict  (o_dst_conflict),
      .o_age_ctr       (iq_unused_age),
      .o_alloc_index   (iq_unused_alloc_idx),

      // The per-slot observation view is only read by the purge path, through
      // obs_index/obs_valid/obs_uop. The remaining fields are part of the
      // queue's verification surface and are not consumed here.
      .obs_index       (iq_obs_index),
      .obs_valid       (iq_obs_valid),
      .obs_age         (iq_unused_obs_age),
      .obs_ready       (iq_unused_obs_ready),
      .obs_granted     (iq_unused_obs_granted),
      .obs_src1_tag    (iq_unused_obs_s1t),
      .obs_src1_gen    (iq_unused_obs_s1g),
      .obs_src2_tag    (iq_unused_obs_s2t),
      .obs_src2_gen    (iq_unused_obs_s2g),
      .obs_uop         (iq_obs_uop),
      .obs_meta        (iq_unused_obs_meta),
      .obs_imm         (iq_unused_obs_imm),
      .obs_dst_tag     (iq_unused_obs_dstt),
      .obs_dst_gen     (iq_unused_obs_dstg),
      .obs_src1_ready  (iq_unused_obs_s1r),
      .obs_src2_ready  (iq_unused_obs_s2r),
      .obs_src1_val    (iq_unused_obs_s1v),
      .obs_src2_val    (iq_unused_obs_s2v),
      .obs_src3_tag    (),
      .obs_src3_gen    (),
      .obs_src3_ready  (),
      .obs_src3_val    (),

      .o_ins_total     (o_ins_total),
      .o_grant_total   (o_grant_total),
      .o_kill_total    (o_kill_total),
      .o_wu_total      (iq_unused_wu_total),
      .o_wu_matched    (iq_unused_wu_matched),
      .o_wu_dup        (iq_unused_wu_dup),
      .o_wu_stale      (iq_unused_wu_stale),
      .o_wu_miss       (iq_wu_miss),
      .o_wu2_matched   (o_wu2_matched),
      .ins_aux6_use_i    (ins_aux6_use_i),
      .ins_aux6_tag_i    (ins_aux6_tag_i),
      .ins1_aux6_use_i   (ins1_aux6_use_i),
      .ins1_aux6_tag_i   (ins1_aux6_tag_i),
      .aux6_rdy_mask_i   (aux6_rdy_mask_i),
      .dual_flags_en_i   (dual_flags_en_i),
      .ins_cf_use_i      (ins_cf_use_i),
      .ins_cf_tag_i      (ins_cf_tag_i),
      .ins_cf_rdy_i      (ins_cf_rdy_i),
      .ins_cf_val_i      (ins_cf_val_i),
      .ins_spazo_use_i   (ins_spazo_use_i),
      .ins_spazo_tag_i   (ins_spazo_tag_i),
      .ins_spazo_rdy_i   (ins_spazo_rdy_i),
      .ins_spazo_val_i   (ins_spazo_val_i),
      .ins1_cf_use_i     (ins1_cf_use_i),
      .ins1_cf_tag_i     (ins1_cf_tag_i),
      .ins1_cf_rdy_i     (ins1_cf_rdy_i),
      .ins1_cf_val_i     (ins1_cf_val_i),
      .ins1_spazo_use_i  (ins1_spazo_use_i),
      .ins1_spazo_tag_i  (ins1_spazo_tag_i),
      .ins1_spazo_rdy_i  (ins1_spazo_rdy_i),
      .ins1_spazo_val_i  (ins1_spazo_val_i),
      .wb_cf_valid_i     (wb_cf_valid_i),
      .wb_cf_tag_i       (wb_cf_tag_i),
      .wb_cf_val_i       (wb_cf_val_i),
      .wb_spazo_valid_i  (wb_spazo_valid_i),
      .wb_spazo_tag_i    (wb_spazo_tag_i),
      .wb_spazo_val_i    (wb_spazo_val_i),
      .grant_cf_use_o    (iq_grant_cf_use),
      .grant_cf_val_o    (iq_grant_cf_val),
      .grant_spazo_use_o (iq_grant_spazo_use),
      .grant_spazo_val_o (iq_grant_spazo_val)
  );
/* verilator lint_on PINCONNECTEMPTY */

  assign o_count       = 32'(iq_count);
  assign o_grant_valid = iq_grant_valid[0];
  assign o_grant_uop   = iq_grant_uop[0];
  assign o_alu_ctr     = alu_ctr;
  assign o_branch_ctr  = branch_ctr;
  assign o_md_ctr      = md_ctr;
  assign o_refuse_ctr  = refuse_ctr;
  assign o_purge_ctr   = purge_ctr;
  assign o_wu_miss_ctr = iq_wu_miss;

endmodule : mosaic_cluster

`default_nettype wire
