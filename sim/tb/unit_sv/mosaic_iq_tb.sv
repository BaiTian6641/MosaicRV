// ============================================================================
// mosaic_iq_tb -- unit-test wrapper for CASE=iq.wakeup_insert_select, work
// package I-022.
//
// This is simulation-only glue and it contains no behaviour of its own. It
// instantiates **two** isolated `mosaic_iq` fixture queues:
//
//   c0  the queue under test
//   c1  an identical second queue, driven identically in the directed phases
//       and differently in the randomised phase
//
// Two instances demonstrate local-FU isolation independently of the physical
// Core cluster count: a wakeup aimed at fixture queue 0
// must not make anything ready in cluster 1, and a kill in cluster 0 must not
// free a slot in cluster 1. A single instance cannot demonstrate that, because
// there is no other queue to *not* disturb. And because both instances run the
// same directed stimulus through the same C++ shadow, a defect that depends on
// a particular occupancy is visible in one instance while the other still
// disagrees with its own shadow, so a bug cannot cancel out between them.
//
// --------------------------------------------------------- the meta packet
//
// The DUT carries `mosaic_uop_pkg::uop_meta_t` on `ins_meta`, `grant_meta` and
// `obs_meta`. Verilator exposes a >64-bit packed struct port as a wide vector,
// which is awkward to drive and to compare field by field from C++, so this
// wrapper unpacks it at the boundary: each field of the packet is its own
// top-level port, the wrapper assembles the struct for the insert path and
// unpacks it for the grant and observation paths. The unpacking is straight
// assignment with no logic, and the C++ driver compares every field by name, so
// a field the DUT swaps or truncates is named rather than merely "the packet
// differs".
//
// Everything else is a straight pass-through: every port is driven by
// sim/unit/tb_iq.cpp or comes straight out of a DUT output. There is no clock
// generation, no reset generation and no `$display` in here; the C++ side owns
// the clock, the reset schedule and all result reporting, per
// sim/common/sim_common.h.
// ============================================================================

/* verilator lint_off UNUSEDPARAM */
// `mosaic_uop_pkg` carries the frozen metadata packet. It has an include guard
// (the generated `mosaic_cfg_pkg.svh` it pulls in does not), so a second include
// in one compilation unit is harmless -- which is why the packet type can be
// named here without a second transcription of its fields.
`include "mosaic_uop_pkg.sv"
/* verilator lint_on UNUSEDPARAM */

`default_nettype none
`resetall
localparam int unsigned TB_GRANTS = mosaic_cfg_pkg::MOSAIC_ALU_PER_CLUSTER;
localparam int unsigned TB_DEPTH = mosaic_cfg_pkg::MOSAIC_IQ_ENTRIES;
localparam int unsigned TB_XLEN = mosaic_cfg_pkg::MOSAIC_XLEN;
localparam int unsigned TB_TAG_W = mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W;
localparam int unsigned TB_ROB_W = mosaic_cfg_pkg::MOSAIC_ROB_INDEX_W;
localparam int unsigned TB_GEN_W = $clog2(mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES) + 1;
localparam int unsigned TB_UOP_W = (mosaic_cfg_pkg::MOSAIC_MAX_UOPS_PER_MACRO <= 1)
    ? 1 : $clog2(mosaic_cfg_pkg::MOSAIC_MAX_UOPS_PER_MACRO);
localparam int unsigned TB_ID_W = TB_ROB_W + TB_GEN_W + TB_UOP_W;
localparam int unsigned TB_AGE_W = $clog2(4 * TB_DEPTH);
localparam int unsigned TB_IDX_W = (TB_DEPTH <= 1) ? 1 : $clog2(TB_DEPTH);
localparam int unsigned TB_CNT_W = $clog2(TB_DEPTH + 1);


module mosaic_iq_tb (
  input  logic clk,
  input  logic rst,

  // ================= cluster 0: insert =======================================
  input  logic         c0_ins_valid,
  output logic         c0_ins_ready,
  input  logic [TB_ID_W-1:0]  c0_ins_uop,
  input  logic [2:0]   c0_ins_meta_class,
  input  logic [TB_XLEN-1:0]  c0_ins_meta_pc,
  input  logic [5:0]   c0_ins_meta_alu_op,
  input  logic [2:0]   c0_ins_meta_md_op,
  input  logic         c0_ins_meta_md_w,
  input  logic [2:0]   c0_ins_meta_br_funct,
  input  logic         c0_ins_meta_is_jal,
  input  logic         c0_ins_meta_is_jalr,
  input  logic         c0_ins_meta_writes_link,
  input  logic [2:0]   c0_ins_meta_mem_size,
  input  logic         c0_ins_meta_mem_signed,
  input  logic         c0_ins_meta_is_fence,
  input  logic         c0_ins_meta_is_fence_i,
  input  logic [TB_XLEN-1:0]  c0_ins_imm,
  input  logic [TB_TAG_W-1:0]   c0_ins_src1_tag,
  input  logic [TB_GEN_W-1:0]   c0_ins_src1_gen,
  input  logic         c0_ins_src1_ready,
  input  logic [TB_XLEN-1:0]  c0_ins_src1_val,
  input  logic [TB_TAG_W-1:0]   c0_ins_src2_tag,
  input  logic [TB_GEN_W-1:0]   c0_ins_src2_gen,
  input  logic         c0_ins_src2_ready,
  input  logic [TB_XLEN-1:0]  c0_ins_src2_val,
  input  logic [TB_TAG_W-1:0]   c0_ins_dst_tag,
  input  logic [TB_GEN_W-1:0]   c0_ins_dst_gen,

  // ================= cluster 0: wakeup =======================================
  input  logic         c0_wu_valid,
  input  logic [TB_TAG_W-1:0]   c0_wu_tag,
  input  logic [TB_GEN_W-1:0]   c0_wu_gen,
  input  logic [TB_XLEN-1:0]  c0_wu_val,

  // ================= cluster 0: grant ========================================
  input  logic [TB_GRANTS-1:0] c0_grant_enable,
  output logic [TB_GRANTS-1:0] c0_grant_valid,
  input  logic [TB_GRANTS-1:0] c0_grant_ready,
  output logic [TB_ID_W-1:0] c0_grant_uop [TB_GRANTS],
  output logic [2:0] c0_grant_meta_class [TB_GRANTS],
  output logic [TB_XLEN-1:0] c0_grant_meta_pc [TB_GRANTS],
  output logic [5:0] c0_grant_meta_alu_op [TB_GRANTS],
  output logic [2:0] c0_grant_meta_md_op [TB_GRANTS],
  output logic c0_grant_meta_md_w [TB_GRANTS],
  output logic [2:0] c0_grant_meta_br_funct [TB_GRANTS],
  output logic c0_grant_meta_is_jal [TB_GRANTS],
  output logic c0_grant_meta_is_jalr [TB_GRANTS],
  output logic c0_grant_meta_writes_link [TB_GRANTS],
  output logic [2:0] c0_grant_meta_mem_size [TB_GRANTS],
  output logic c0_grant_meta_mem_signed [TB_GRANTS],
  output logic c0_grant_meta_is_fence [TB_GRANTS],
  output logic c0_grant_meta_is_fence_i [TB_GRANTS],
  output logic [TB_XLEN-1:0] c0_grant_imm [TB_GRANTS],
  output logic [TB_XLEN-1:0] c0_grant_a [TB_GRANTS],
  output logic [TB_XLEN-1:0] c0_grant_b [TB_GRANTS],
  output logic [TB_TAG_W-1:0] c0_grant_dst_tag [TB_GRANTS],
  output logic [TB_GEN_W-1:0] c0_grant_dst_gen [TB_GRANTS],
  output logic [TB_IDX_W-1:0] c0_grant_index [TB_GRANTS],

  // ================= cluster 0: kill ========================================
  input  logic         c0_kill_valid,
  input  logic [TB_ROB_W-1:0]   c0_kill_rob_index,
  input  logic [TB_GEN_W-1:0]   c0_kill_rob_gen,
  input  logic         c0_kill_younger,

  // ================= cluster 0: status ======================================
  output logic [TB_DEPTH-1:0]   c0_occupied,
  output logic [TB_CNT_W-1:0]   c0_count,
  output logic         c0_full,
  output logic         c0_dst_conflict,
  output logic [TB_AGE_W-1:0]   c0_age_ctr,
  output logic [TB_IDX_W-1:0]   c0_alloc_index,

  // ================= cluster 0: observation ================================
  input  logic [TB_IDX_W-1:0]   c0_obs_index,
  output logic         c0_obs_valid,
  output logic [TB_AGE_W-1:0]   c0_obs_age,
  output logic         c0_obs_ready,
  output logic         c0_obs_granted,
  output logic [TB_TAG_W-1:0]   c0_obs_src1_tag,
  output logic [TB_GEN_W-1:0]   c0_obs_src1_gen,
  output logic [TB_TAG_W-1:0]   c0_obs_src2_tag,
  output logic [TB_GEN_W-1:0]   c0_obs_src2_gen,
  output logic [TB_ID_W-1:0]  c0_obs_uop,
  output logic [2:0]   c0_obs_meta_class,
  output logic [TB_XLEN-1:0]  c0_obs_meta_pc,
  output logic [5:0]   c0_obs_meta_alu_op,
  output logic [2:0]   c0_obs_meta_md_op,
  output logic         c0_obs_meta_md_w,
  output logic [2:0]   c0_obs_meta_br_funct,
  output logic         c0_obs_meta_is_jal,
  output logic         c0_obs_meta_is_jalr,
  output logic         c0_obs_meta_writes_link,
  output logic [2:0]   c0_obs_meta_mem_size,
  output logic         c0_obs_meta_mem_signed,
  output logic         c0_obs_meta_is_fence,
  output logic         c0_obs_meta_is_fence_i,
  output logic [TB_XLEN-1:0]  c0_obs_imm,
  output logic [TB_TAG_W-1:0]   c0_obs_dst_tag,
  output logic [TB_GEN_W-1:0]   c0_obs_dst_gen,
  output logic         c0_obs_src1_ready,
  output logic         c0_obs_src2_ready,
  output logic [TB_XLEN-1:0]  c0_obs_src1_val,
  output logic [TB_XLEN-1:0]  c0_obs_src2_val,

  // ================= cluster 0: counters ====================================
  output logic [31:0]  c0_ins_total,
  output logic [31:0]  c0_grant_total,
  output logic [31:0]  c0_kill_total,
  output logic [31:0]  c0_wu_total,
  output logic [31:0]  c0_wu_matched,
  output logic [31:0]  c0_wu_dup,
  output logic [31:0]  c0_wu_stale,
  output logic [31:0]  c0_wu_miss,

  // ================= cluster 1: insert ======================================
  input  logic         c1_ins_valid,
  output logic         c1_ins_ready,
  input  logic [TB_ID_W-1:0]  c1_ins_uop,
  input  logic [2:0]   c1_ins_meta_class,
  input  logic [TB_XLEN-1:0]  c1_ins_meta_pc,
  input  logic [5:0]   c1_ins_meta_alu_op,
  input  logic [2:0]   c1_ins_meta_md_op,
  input  logic         c1_ins_meta_md_w,
  input  logic [2:0]   c1_ins_meta_br_funct,
  input  logic         c1_ins_meta_is_jal,
  input  logic         c1_ins_meta_is_jalr,
  input  logic         c1_ins_meta_writes_link,
  input  logic [2:0]   c1_ins_meta_mem_size,
  input  logic         c1_ins_meta_mem_signed,
  input  logic         c1_ins_meta_is_fence,
  input  logic         c1_ins_meta_is_fence_i,
  input  logic [TB_XLEN-1:0]  c1_ins_imm,
  input  logic [TB_TAG_W-1:0]   c1_ins_src1_tag,
  input  logic [TB_GEN_W-1:0]   c1_ins_src1_gen,
  input  logic         c1_ins_src1_ready,
  input  logic [TB_XLEN-1:0]  c1_ins_src1_val,
  input  logic [TB_TAG_W-1:0]   c1_ins_src2_tag,
  input  logic [TB_GEN_W-1:0]   c1_ins_src2_gen,
  input  logic         c1_ins_src2_ready,
  input  logic [TB_XLEN-1:0]  c1_ins_src2_val,
  input  logic [TB_TAG_W-1:0]   c1_ins_dst_tag,
  input  logic [TB_GEN_W-1:0]   c1_ins_dst_gen,

  // ================= cluster 1: wakeup ======================================
  input  logic         c1_wu_valid,
  input  logic [TB_TAG_W-1:0]   c1_wu_tag,
  input  logic [TB_GEN_W-1:0]   c1_wu_gen,
  input  logic [TB_XLEN-1:0]  c1_wu_val,

  // ================= cluster 1: grant =======================================
  input  logic [TB_GRANTS-1:0] c1_grant_enable,
  output logic [TB_GRANTS-1:0] c1_grant_valid,
  input  logic [TB_GRANTS-1:0] c1_grant_ready,
  output logic [TB_ID_W-1:0] c1_grant_uop [TB_GRANTS],
  output logic [2:0] c1_grant_meta_class [TB_GRANTS],
  output logic [TB_XLEN-1:0] c1_grant_meta_pc [TB_GRANTS],
  output logic [5:0] c1_grant_meta_alu_op [TB_GRANTS],
  output logic [2:0] c1_grant_meta_md_op [TB_GRANTS],
  output logic c1_grant_meta_md_w [TB_GRANTS],
  output logic [2:0] c1_grant_meta_br_funct [TB_GRANTS],
  output logic c1_grant_meta_is_jal [TB_GRANTS],
  output logic c1_grant_meta_is_jalr [TB_GRANTS],
  output logic c1_grant_meta_writes_link [TB_GRANTS],
  output logic [2:0] c1_grant_meta_mem_size [TB_GRANTS],
  output logic c1_grant_meta_mem_signed [TB_GRANTS],
  output logic c1_grant_meta_is_fence [TB_GRANTS],
  output logic c1_grant_meta_is_fence_i [TB_GRANTS],
  output logic [TB_XLEN-1:0] c1_grant_imm [TB_GRANTS],
  output logic [TB_XLEN-1:0] c1_grant_a [TB_GRANTS],
  output logic [TB_XLEN-1:0] c1_grant_b [TB_GRANTS],
  output logic [TB_TAG_W-1:0] c1_grant_dst_tag [TB_GRANTS],
  output logic [TB_GEN_W-1:0] c1_grant_dst_gen [TB_GRANTS],
  output logic [TB_IDX_W-1:0] c1_grant_index [TB_GRANTS],

  // ================= cluster 1: kill =======================================
  input  logic         c1_kill_valid,
  input  logic [TB_ROB_W-1:0]   c1_kill_rob_index,
  input  logic [TB_GEN_W-1:0]   c1_kill_rob_gen,
  input  logic         c1_kill_younger,

  // ================= cluster 1: status =====================================
  output logic [TB_DEPTH-1:0]   c1_occupied,
  output logic [TB_CNT_W-1:0]   c1_count,
  output logic         c1_full,
  output logic         c1_dst_conflict,
  output logic [TB_AGE_W-1:0]   c1_age_ctr,
  output logic [TB_IDX_W-1:0]   c1_alloc_index,

  // ================= cluster 1: observation ================================
  input  logic [TB_IDX_W-1:0]   c1_obs_index,
  output logic         c1_obs_valid,
  output logic [TB_AGE_W-1:0]   c1_obs_age,
  output logic         c1_obs_ready,
  output logic         c1_obs_granted,
  output logic [TB_TAG_W-1:0]   c1_obs_src1_tag,
  output logic [TB_GEN_W-1:0]   c1_obs_src1_gen,
  output logic [TB_TAG_W-1:0]   c1_obs_src2_tag,
  output logic [TB_GEN_W-1:0]   c1_obs_src2_gen,
  output logic [TB_ID_W-1:0]  c1_obs_uop,
  output logic [2:0]   c1_obs_meta_class,
  output logic [TB_XLEN-1:0]  c1_obs_meta_pc,
  output logic [5:0]   c1_obs_meta_alu_op,
  output logic [2:0]   c1_obs_meta_md_op,
  output logic         c1_obs_meta_md_w,
  output logic [2:0]   c1_obs_meta_br_funct,
  output logic         c1_obs_meta_is_jal,
  output logic         c1_obs_meta_is_jalr,
  output logic         c1_obs_meta_writes_link,
  output logic [2:0]   c1_obs_meta_mem_size,
  output logic         c1_obs_meta_mem_signed,
  output logic         c1_obs_meta_is_fence,
  output logic         c1_obs_meta_is_fence_i,
  output logic [TB_XLEN-1:0]  c1_obs_imm,
  output logic [TB_TAG_W-1:0]   c1_obs_dst_tag,
  output logic [TB_GEN_W-1:0]   c1_obs_dst_gen,
  output logic         c1_obs_src1_ready,
  output logic         c1_obs_src2_ready,
  output logic [TB_XLEN-1:0]  c1_obs_src1_val,
  output logic [TB_XLEN-1:0]  c1_obs_src2_val,

  // ================= cluster 1: counters ====================================
  output logic [31:0]  c1_ins_total,
  output logic [31:0]  c1_grant_total,
  output logic [31:0]  c1_kill_total,
  output logic [31:0]  c1_wu_total,
  output logic [31:0]  c1_wu_matched,
  output logic [31:0]  c1_wu_dup,
  output logic [31:0]  c1_wu_stale,
  output logic [31:0]  c1_wu_miss
);


  // Two isolated fixture queues, independent of configured Core cluster count.
  localparam int unsigned TB_CLUSTERS = 2;

  // A generate loop rather than two hand-written instances, so the selector
  // wiring is written once and the instance list cannot drift from it. The
  // `c == 0` / `else` split inside is what maps the loop index onto the
  // per-cluster top-level pin groups.
  for (genvar c = 0; c < TB_CLUSTERS; c++) begin : g_cluster

    // Selector for the current cluster: driven from the top-level pins of the
    // matching prefix by the two assign blocks below.
    logic ins_valid_s, ins_ready_s;
    logic [TB_ID_W-1:0] ins_uop_s;
    mosaic_uop_pkg::uop_meta_t ins_meta_s;
    logic [TB_XLEN-1:0] ins_imm_s;
    logic [TB_TAG_W-1:0] ins_src1_tag_s, ins_src2_tag_s, ins_dst_tag_s;
    logic [TB_GEN_W-1:0] ins_src1_gen_s, ins_src2_gen_s, ins_dst_gen_s;
    logic ins_src1_ready_s, ins_src2_ready_s;
    logic [TB_XLEN-1:0] ins_src1_val_s, ins_src2_val_s;

    logic wu_valid_s;
    logic [TB_TAG_W-1:0] wu_tag_s;
    logic [TB_GEN_W-1:0] wu_gen_s;
    logic [TB_XLEN-1:0] wu_val_s;

    logic [TB_GRANTS-1:0] grant_enable_s, grant_valid_s, grant_ready_s;
    logic [TB_ID_W-1:0] grant_uop_s [TB_GRANTS];
    mosaic_uop_pkg::uop_meta_t grant_meta_s [TB_GRANTS];
    logic [TB_XLEN-1:0] grant_imm_s [TB_GRANTS], grant_a_s [TB_GRANTS], grant_b_s [TB_GRANTS];
    logic [TB_XLEN-1:0] unused_grant_c_s [TB_GRANTS];
    logic [TB_TAG_W-1:0] grant_dst_tag_s [TB_GRANTS];
    logic [TB_GEN_W-1:0] grant_dst_gen_s [TB_GRANTS];
    logic [TB_IDX_W-1:0] grant_index_s [TB_GRANTS];

    logic kill_valid_s, kill_younger_s;
    logic [TB_ROB_W-1:0] kill_rob_index_s;
    logic [TB_GEN_W-1:0] kill_rob_gen_s;

    logic [TB_DEPTH-1:0] occupied_s;
    logic [TB_CNT_W-1:0] count_s;
    logic full_s, dst_conflict_s;
    logic [TB_AGE_W-1:0] age_ctr_s;
    logic [TB_IDX_W-1:0] alloc_index_s;

    logic [TB_IDX_W-1:0] obs_index_s;
    logic obs_valid_s, obs_ready_s, obs_granted_s;
    logic [TB_TAG_W-1:0] obs_src1_tag_s, obs_src2_tag_s;
    logic [TB_GEN_W-1:0] obs_src1_gen_s, obs_src2_gen_s;
    logic [TB_AGE_W-1:0] obs_age_s;
    logic [TB_ID_W-1:0] obs_uop_s;
    mosaic_uop_pkg::uop_meta_t obs_meta_s;
    logic [TB_XLEN-1:0] obs_imm_s;
    logic [TB_TAG_W-1:0] obs_dst_tag_s;
    logic [TB_GEN_W-1:0] obs_dst_gen_s;
    logic obs_src1_ready_s, obs_src2_ready_s;
    logic [TB_XLEN-1:0] obs_src1_val_s, obs_src2_val_s;

    logic [31:0] ins_total_s, grant_total_s, kill_total_s;
    logic [31:0] wu_total_s, wu_matched_s, wu_dup_s, wu_stale_s, wu_miss_s;
    // The second (earlier) wakeup port's tally (I-029). The port itself is
    // left at its inactive default by this wrapper, so the case exercises the
    // durable path exactly as before.
    logic [31:0] wu2_matched_s;

    if (c == 0) begin : g_c0
      assign ins_valid_s    = c0_ins_valid;
      assign ins_uop_s      = c0_ins_uop;
      always_comb begin
        ins_meta_s = '0;
        ins_meta_s.class_      = mosaic_uop_pkg::uop_class_e'(c0_ins_meta_class);
        ins_meta_s.pc          = c0_ins_meta_pc;
        ins_meta_s.alu_op      = mosaic_pkg::alu_op_e'(c0_ins_meta_alu_op);
        ins_meta_s.md_op       = mosaic_pkg::md_op_e'(c0_ins_meta_md_op);
        ins_meta_s.md_w        = c0_ins_meta_md_w;
        ins_meta_s.br_funct    = c0_ins_meta_br_funct;
        ins_meta_s.is_jal      = c0_ins_meta_is_jal;
        ins_meta_s.is_jalr     = c0_ins_meta_is_jalr;
        ins_meta_s.writes_link = c0_ins_meta_writes_link;
        ins_meta_s.mem_size    = c0_ins_meta_mem_size;
        ins_meta_s.mem_signed  = c0_ins_meta_mem_signed;
        ins_meta_s.is_fence    = c0_ins_meta_is_fence;
        ins_meta_s.is_fence_i  = c0_ins_meta_is_fence_i;
        // I-040: the IQ case is about entry storage and wakeup, and its
        // driver never presents an atomic macro. The fields are driven
        // (not left undriven) so the packet the DUT stores is defined.
        ins_meta_s.is_lr       = 1'b0;
        ins_meta_s.is_sc       = 1'b0;
      end
      assign ins_imm_s      = c0_ins_imm;
      assign ins_src1_tag_s = c0_ins_src1_tag;
      assign ins_src1_gen_s = c0_ins_src1_gen;
      assign ins_src1_ready_s = c0_ins_src1_ready;
      assign ins_src1_val_s = c0_ins_src1_val;
      assign ins_src2_tag_s = c0_ins_src2_tag;
      assign ins_src2_gen_s = c0_ins_src2_gen;
      assign ins_src2_ready_s = c0_ins_src2_ready;
      assign ins_src2_val_s = c0_ins_src2_val;
      assign ins_dst_tag_s  = c0_ins_dst_tag;
      assign ins_dst_gen_s  = c0_ins_dst_gen;
      assign wu_valid_s     = c0_wu_valid;
      assign wu_tag_s       = c0_wu_tag;
      assign wu_gen_s       = c0_wu_gen;
      assign wu_val_s       = c0_wu_val;
      assign grant_ready_s  = c0_grant_ready;
      assign grant_enable_s = c0_grant_enable;
      assign kill_valid_s   = c0_kill_valid;
      assign kill_rob_index_s = c0_kill_rob_index;
      assign kill_rob_gen_s = c0_kill_rob_gen;
      assign kill_younger_s = c0_kill_younger;
      assign obs_index_s    = c0_obs_index;
      assign c0_ins_ready   = ins_ready_s;
      assign c0_grant_valid = grant_valid_s;
      assign c0_grant_uop   = grant_uop_s;
      for (genvar lane = 0; lane < TB_GRANTS; lane++) begin : g_meta
        assign c0_grant_meta_class[lane] = grant_meta_s[lane].class_;
        assign c0_grant_meta_pc[lane] = grant_meta_s[lane].pc;
        assign c0_grant_meta_alu_op[lane] = grant_meta_s[lane].alu_op;
        assign c0_grant_meta_md_op[lane] = grant_meta_s[lane].md_op;
        assign c0_grant_meta_md_w[lane] = grant_meta_s[lane].md_w;
        assign c0_grant_meta_br_funct[lane] = grant_meta_s[lane].br_funct;
        assign c0_grant_meta_is_jal[lane] = grant_meta_s[lane].is_jal;
        assign c0_grant_meta_is_jalr[lane] = grant_meta_s[lane].is_jalr;
        assign c0_grant_meta_writes_link[lane] = grant_meta_s[lane].writes_link;
        assign c0_grant_meta_mem_size[lane] = grant_meta_s[lane].mem_size;
        assign c0_grant_meta_mem_signed[lane] = grant_meta_s[lane].mem_signed;
        assign c0_grant_meta_is_fence[lane] = grant_meta_s[lane].is_fence;
        assign c0_grant_meta_is_fence_i[lane] = grant_meta_s[lane].is_fence_i;
      end
      assign c0_grant_imm   = grant_imm_s;
      assign c0_grant_a     = grant_a_s;
      assign c0_grant_b     = grant_b_s;
      assign c0_grant_dst_tag = grant_dst_tag_s;
      assign c0_grant_dst_gen = grant_dst_gen_s;
      assign c0_grant_index = grant_index_s;
      assign c0_occupied    = occupied_s;
      assign c0_count       = count_s;
      assign c0_full        = full_s;
      assign c0_dst_conflict= dst_conflict_s;
      assign c0_age_ctr     = age_ctr_s;
      assign c0_alloc_index = alloc_index_s;
      assign c0_obs_valid   = obs_valid_s;
      assign c0_obs_age     = obs_age_s;
      assign c0_obs_ready   = obs_ready_s;
      assign c0_obs_granted = obs_granted_s;
      assign c0_obs_src1_tag = obs_src1_tag_s;
      assign c0_obs_src1_gen = obs_src1_gen_s;
      assign c0_obs_src2_tag = obs_src2_tag_s;
      assign c0_obs_src2_gen = obs_src2_gen_s;
      assign c0_obs_uop     = obs_uop_s;
      assign c0_obs_meta_class      = obs_meta_s.class_;
      assign c0_obs_meta_pc         = obs_meta_s.pc;
      assign c0_obs_meta_alu_op     = obs_meta_s.alu_op;
      assign c0_obs_meta_md_op      = obs_meta_s.md_op;
      assign c0_obs_meta_md_w       = obs_meta_s.md_w;
      assign c0_obs_meta_br_funct   = obs_meta_s.br_funct;
      assign c0_obs_meta_is_jal     = obs_meta_s.is_jal;
      assign c0_obs_meta_is_jalr    = obs_meta_s.is_jalr;
      assign c0_obs_meta_writes_link= obs_meta_s.writes_link;
      assign c0_obs_meta_mem_size   = obs_meta_s.mem_size;
      assign c0_obs_meta_mem_signed = obs_meta_s.mem_signed;
      assign c0_obs_meta_is_fence   = obs_meta_s.is_fence;
      assign c0_obs_meta_is_fence_i = obs_meta_s.is_fence_i;
      assign c0_obs_imm     = obs_imm_s;
      assign c0_obs_dst_tag = obs_dst_tag_s;
      assign c0_obs_dst_gen = obs_dst_gen_s;
      assign c0_obs_src1_ready = obs_src1_ready_s;
      assign c0_obs_src2_ready = obs_src2_ready_s;
      assign c0_obs_src1_val = obs_src1_val_s;
      assign c0_obs_src2_val = obs_src2_val_s;
      assign c0_ins_total   = ins_total_s;
      assign c0_grant_total = grant_total_s;
      assign c0_kill_total  = kill_total_s;
      assign c0_wu_total    = wu_total_s;
      assign c0_wu_matched  = wu_matched_s;
      assign c0_wu_dup      = wu_dup_s;
      assign c0_wu_stale    = wu_stale_s;
      assign c0_wu_miss     = wu_miss_s;
    end else begin : g_c1
      assign ins_valid_s    = c1_ins_valid;
      assign ins_uop_s      = c1_ins_uop;
      always_comb begin
        ins_meta_s = '0;
        ins_meta_s.class_      = mosaic_uop_pkg::uop_class_e'(c1_ins_meta_class);
        ins_meta_s.pc          = c1_ins_meta_pc;
        ins_meta_s.alu_op      = mosaic_pkg::alu_op_e'(c1_ins_meta_alu_op);
        ins_meta_s.md_op       = mosaic_pkg::md_op_e'(c1_ins_meta_md_op);
        ins_meta_s.md_w        = c1_ins_meta_md_w;
        ins_meta_s.br_funct    = c1_ins_meta_br_funct;
        ins_meta_s.is_jal      = c1_ins_meta_is_jal;
        ins_meta_s.is_jalr     = c1_ins_meta_is_jalr;
        ins_meta_s.writes_link = c1_ins_meta_writes_link;
        ins_meta_s.mem_size    = c1_ins_meta_mem_size;
        ins_meta_s.mem_signed  = c1_ins_meta_mem_signed;
        ins_meta_s.is_fence    = c1_ins_meta_is_fence;
        ins_meta_s.is_fence_i  = c1_ins_meta_is_fence_i;
        // I-040: the IQ case is about entry storage and wakeup, and its
        // driver never presents an atomic macro. The fields are driven
        // (not left undriven) so the packet the DUT stores is defined.
        ins_meta_s.is_lr       = 1'b0;
        ins_meta_s.is_sc       = 1'b0;
      end
      assign ins_imm_s      = c1_ins_imm;
      assign ins_src1_tag_s = c1_ins_src1_tag;
      assign ins_src1_gen_s = c1_ins_src1_gen;
      assign ins_src1_ready_s = c1_ins_src1_ready;
      assign ins_src1_val_s = c1_ins_src1_val;
      assign ins_src2_tag_s = c1_ins_src2_tag;
      assign ins_src2_gen_s = c1_ins_src2_gen;
      assign ins_src2_ready_s = c1_ins_src2_ready;
      assign ins_src2_val_s = c1_ins_src2_val;
      assign ins_dst_tag_s  = c1_ins_dst_tag;
      assign ins_dst_gen_s  = c1_ins_dst_gen;
      assign wu_valid_s     = c1_wu_valid;
      assign wu_tag_s       = c1_wu_tag;
      assign wu_gen_s       = c1_wu_gen;
      assign wu_val_s       = c1_wu_val;
      assign grant_ready_s  = c1_grant_ready;
      assign grant_enable_s = c1_grant_enable;
      assign kill_valid_s   = c1_kill_valid;
      assign kill_rob_index_s = c1_kill_rob_index;
      assign kill_rob_gen_s = c1_kill_rob_gen;
      assign kill_younger_s = c1_kill_younger;
      assign obs_index_s    = c1_obs_index;
      assign c1_ins_ready   = ins_ready_s;
      assign c1_grant_valid = grant_valid_s;
      assign c1_grant_uop   = grant_uop_s;
      for (genvar lane = 0; lane < TB_GRANTS; lane++) begin : g_meta
        assign c1_grant_meta_class[lane] = grant_meta_s[lane].class_;
        assign c1_grant_meta_pc[lane] = grant_meta_s[lane].pc;
        assign c1_grant_meta_alu_op[lane] = grant_meta_s[lane].alu_op;
        assign c1_grant_meta_md_op[lane] = grant_meta_s[lane].md_op;
        assign c1_grant_meta_md_w[lane] = grant_meta_s[lane].md_w;
        assign c1_grant_meta_br_funct[lane] = grant_meta_s[lane].br_funct;
        assign c1_grant_meta_is_jal[lane] = grant_meta_s[lane].is_jal;
        assign c1_grant_meta_is_jalr[lane] = grant_meta_s[lane].is_jalr;
        assign c1_grant_meta_writes_link[lane] = grant_meta_s[lane].writes_link;
        assign c1_grant_meta_mem_size[lane] = grant_meta_s[lane].mem_size;
        assign c1_grant_meta_mem_signed[lane] = grant_meta_s[lane].mem_signed;
        assign c1_grant_meta_is_fence[lane] = grant_meta_s[lane].is_fence;
        assign c1_grant_meta_is_fence_i[lane] = grant_meta_s[lane].is_fence_i;
      end
      assign c1_grant_imm   = grant_imm_s;
      assign c1_grant_a     = grant_a_s;
      assign c1_grant_b     = grant_b_s;
      assign c1_grant_dst_tag = grant_dst_tag_s;
      assign c1_grant_dst_gen = grant_dst_gen_s;
      assign c1_grant_index = grant_index_s;
      assign c1_occupied    = occupied_s;
      assign c1_count       = count_s;
      assign c1_full        = full_s;
      assign c1_dst_conflict= dst_conflict_s;
      assign c1_age_ctr     = age_ctr_s;
      assign c1_alloc_index = alloc_index_s;
      assign c1_obs_valid   = obs_valid_s;
      assign c1_obs_age     = obs_age_s;
      assign c1_obs_ready   = obs_ready_s;
      assign c1_obs_granted = obs_granted_s;
      assign c1_obs_src1_tag = obs_src1_tag_s;
      assign c1_obs_src1_gen = obs_src1_gen_s;
      assign c1_obs_src2_tag = obs_src2_tag_s;
      assign c1_obs_src2_gen = obs_src2_gen_s;
      assign c1_obs_uop     = obs_uop_s;
      assign c1_obs_meta_class      = obs_meta_s.class_;
      assign c1_obs_meta_pc         = obs_meta_s.pc;
      assign c1_obs_meta_alu_op     = obs_meta_s.alu_op;
      assign c1_obs_meta_md_op      = obs_meta_s.md_op;
      assign c1_obs_meta_md_w       = obs_meta_s.md_w;
      assign c1_obs_meta_br_funct   = obs_meta_s.br_funct;
      assign c1_obs_meta_is_jal     = obs_meta_s.is_jal;
      assign c1_obs_meta_is_jalr    = obs_meta_s.is_jalr;
      assign c1_obs_meta_writes_link= obs_meta_s.writes_link;
      assign c1_obs_meta_mem_size   = obs_meta_s.mem_size;
      assign c1_obs_meta_mem_signed = obs_meta_s.mem_signed;
      assign c1_obs_meta_is_fence   = obs_meta_s.is_fence;
      assign c1_obs_meta_is_fence_i = obs_meta_s.is_fence_i;
      assign c1_obs_imm     = obs_imm_s;
      assign c1_obs_dst_tag = obs_dst_tag_s;
      assign c1_obs_dst_gen = obs_dst_gen_s;
      assign c1_obs_src1_ready = obs_src1_ready_s;
      assign c1_obs_src2_ready = obs_src2_ready_s;
      assign c1_obs_src1_val = obs_src1_val_s;
      assign c1_obs_src2_val = obs_src2_val_s;
      assign c1_ins_total   = ins_total_s;
      assign c1_grant_total = grant_total_s;
      assign c1_kill_total  = kill_total_s;
      assign c1_wu_total    = wu_total_s;
      assign c1_wu_matched  = wu_matched_s;
      assign c1_wu_dup      = wu_dup_s;
      assign c1_wu_stale    = wu_stale_s;
      assign c1_wu_miss     = wu_miss_s;
    end

/* verilator lint_off PINCONNECTEMPTY */
    mosaic_iq u_iq (
      .clk           (clk),
      .rst           (rst),
      .ins_valid     (ins_valid_s),
      .ins_ready     (ins_ready_s),
      .ins_uop       (ins_uop_s),
      .ins_meta      (ins_meta_s),
      .ins_imm       (ins_imm_s),
      .ins_src1_tag  (ins_src1_tag_s),
      .ins_src1_gen  (ins_src1_gen_s),
      .ins_src1_ready(ins_src1_ready_s),
      .ins_src1_val  (ins_src1_val_s),
      .ins_src2_tag  (ins_src2_tag_s),
      .ins_src2_gen  (ins_src2_gen_s),
      .ins_src2_ready(ins_src2_ready_s),
      .ins_src2_val  (ins_src2_val_s),
      .ins_src3_tag  ('0),
      .ins_src3_gen  ('0),
      .ins_src3_ready(1'b1),
      .ins_src3_val  ('0),
      .ins_dst_tag   (ins_dst_tag_s),
      .ins_dst_gen   (ins_dst_gen_s),
      .ins1_ready    (),
      .wu_valid      (wu_valid_s),
      .wu_tag        (wu_tag_s),
      .wu_gen        (wu_gen_s),
      .wu_val        (wu_val_s),
      .wu3_valid     (1'b0),
      .wu3_tag       ('0),
      .wu3_gen       ('0),
      .wu3_val       ('0),
      .grant_enable (grant_enable_s),
      .grant_valid   (grant_valid_s),
      .grant_ready   (grant_ready_s),
      .grant_uop     (grant_uop_s),
      .grant_meta    (grant_meta_s),
      .grant_imm     (grant_imm_s),
      .grant_a       (grant_a_s),
      .grant_b       (grant_b_s),
      .grant_c       (unused_grant_c_s),
      .grant_dst_tag (grant_dst_tag_s),
      .grant_dst_gen (grant_dst_gen_s),
      .grant_index   (grant_index_s),
      .kill_valid    (kill_valid_s),
      .kill_rob_index(kill_rob_index_s),
      .kill_rob_gen  (kill_rob_gen_s),
      .kill_younger  (kill_younger_s),
      .o_occupied    (occupied_s),
      .o_count       (count_s),
      .o_full        (full_s),
      .o_dst_conflict(dst_conflict_s),
      .o_age_ctr     (age_ctr_s),
      .o_alloc_index (alloc_index_s),
      .obs_index     (obs_index_s),
      .obs_valid     (obs_valid_s),
      .obs_age       (obs_age_s),
      .obs_ready     (obs_ready_s),
      .obs_granted   (obs_granted_s),
      .obs_src1_tag  (obs_src1_tag_s),
      .obs_src1_gen  (obs_src1_gen_s),
      .obs_src2_tag  (obs_src2_tag_s),
      .obs_src2_gen  (obs_src2_gen_s),
      .obs_uop       (obs_uop_s),
      .obs_meta      (obs_meta_s),
      .obs_imm       (obs_imm_s),
      .obs_dst_tag   (obs_dst_tag_s),
      .obs_dst_gen   (obs_dst_gen_s),
      .obs_src1_ready(obs_src1_ready_s),
      .obs_src2_ready(obs_src2_ready_s),
      .obs_src1_val  (obs_src1_val_s),
      .obs_src2_val  (obs_src2_val_s),
      .obs_src3_tag  (),
      .obs_src3_gen  (),
      .obs_src3_ready(),
      .obs_src3_val  (),
      .o_ins_total   (ins_total_s),
      .o_grant_total (grant_total_s),
      .o_kill_total  (kill_total_s),
      .o_wu_total    (wu_total_s),
      .o_wu_matched  (wu_matched_s),
      .o_wu_dup      (wu_dup_s),
      .o_wu_stale    (wu_stale_s),
      .o_wu_miss     (wu_miss_s),
      .o_wu2_matched (wu2_matched_s)
    );
/* verilator lint_on PINCONNECTEMPTY */
  end


endmodule : mosaic_iq_tb

`resetall
`default_nettype wire
