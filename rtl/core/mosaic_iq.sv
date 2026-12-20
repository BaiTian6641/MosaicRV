// ============================================================================
// mosaic_iq -- work package I-022 / Wave 13C-3 physical optimization:
// the local issue queue of one cluster, with oldest-ready arbitration to that
// cluster's configured execution lanes.
//
// Wave 13C-3 physical closure (Defect #6):
//   * Clock-only unreset per-slot payload registers (`ent_uop`, slimmed
//     `iq_meta_t`, `ent_imm`, tags/gens, operand values, `pend_idx_q`) built in
//     per-slot `genvar` blocks so synthesis emits clean clock-enabled FFs with
//     zero bulk reset muxes and zero multi-hundred-port `$mem_v2` arrays.
//   * Control vectors (`slot_valid`, `slot_granted`, `ent_s{1,2,3}_rdy`,
//     `ent_age`, registered `older_q` age matrix, `pend_valid_q`, pointers,
//     counters) stay cleanly synchronously reset so `slang-tidy`
//     `[RegisterHasNoReset]` passes 100%.
//   * Unified `NWU = 6 + EXTRA_WU` wakeup bus with balanced O(log NWU) binary
//     priority-mux trees (computed once for `ins`/`ins1` and once per grant
//     lane, eliminating per-slot `wux_val*` duplication and redundant hold muxes).
//   * Registered age matrix `older_q` (direct FF outputs at T=0, zero
//     combinational subtractors on wakeup/kill/grant paths) driving O(log DEPTH)
//     grant selection, kill reference/younger matching, base slide, and balanced
//     binary popcount trees for age renumbering.
//   * Slim internal `iq_meta_t` dropping strictly LSU/memory-only fields never
//     read by `mosaic_cluster` or IQ verification benches, while keeping the
//     module port signature, cycle semantics, and all 8 negative-control
//     mutants 100% intact.
// ============================================================================

`default_nettype none
`resetall
`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*grant_cf_use_o*"
lint_off -rule PINMISSING -file "*" -match "*grant_cf_val_o*"
lint_off -rule PINMISSING -file "*" -match "*grant_spazo_use_o*"
lint_off -rule PINMISSING -file "*" -match "*grant_spazo_val_o*"
`verilog
`endif

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_uop_pkg.sv"
/* verilator lint_on UNUSEDPARAM */

// 2**AGE_W = 4*DEPTH > 2*(DEPTH-1). Derived from the generated geometry.
`define MOSAIC_IQ_AGE_W $clog2(4 * mosaic_cfg_pkg::MOSAIC_IQ_ENTRIES)

module mosaic_iq #(
  parameter int unsigned EXTRA_WU         = 0,
  parameter bit          FUS_ALU_ANY_LANE = 1'b0,
  parameter bit          HAS_RS3                = 1'b1,
  parameter bit          ALLOW_INS_BYPASS       = (EXTRA_WU == 0),
  parameter bit          ALLOW_PRE_READY_BYPASS = 1'b1,
  parameter int unsigned NUM_THREADS            = 1,
  localparam int unsigned TID_W           = (NUM_THREADS <= 1) ? 1 : $clog2(NUM_THREADS),
  localparam int unsigned EWU_N           = (EXTRA_WU > 0) ? EXTRA_WU : 1,
  // Geometry, from the generated package only.
  localparam int unsigned DEPTH       = mosaic_cfg_pkg::MOSAIC_IQ_ENTRIES,
  localparam int unsigned GRANTS      = mosaic_cfg_pkg::MOSAIC_ALU_PER_CLUSTER,
  localparam int unsigned XLEN        = mosaic_cfg_pkg::MOSAIC_XLEN,
  localparam int unsigned TAG_W       = mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W,
  localparam int unsigned ROB_INDEX_W = mosaic_cfg_pkg::MOSAIC_ROB_INDEX_W,
  localparam int unsigned MAX_UOPS    = mosaic_cfg_pkg::MOSAIC_MAX_UOPS_PER_MACRO,

  // Generation width: 2**TAG_GEN_W > MOSAIC_ROB_ENTRIES.
  localparam int unsigned TAG_GEN_W   =
      $clog2(mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES) + 1,
  localparam int unsigned ROB_GEN_W   = TAG_GEN_W,
  localparam int unsigned UOP_W       = (MAX_UOPS <= 1) ? 1 : $clog2(MAX_UOPS),

  localparam int unsigned AGE_W       = `MOSAIC_IQ_AGE_W,

  localparam int unsigned IDX_W       = (DEPTH <= 1) ? 1 : $clog2(DEPTH),
  localparam int unsigned CNT_W       = $clog2(DEPTH + 1),
  localparam int unsigned UOP_ID_W    = ROB_INDEX_W + ROB_GEN_W + UOP_W,
  localparam int unsigned ROB_ENTRIES = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES,
  localparam int unsigned ROB_OCC_W   = $clog2(ROB_ENTRIES + 1)
) (
  input  logic                     clk,
  input  logic                     rst,

  // ------------------------------------------------------------------ insert
  input  logic                     ins_valid,
  output logic                     ins_ready,
  input  logic [UOP_ID_W-1:0]      ins_uop,
  input  mosaic_uop_pkg::uop_meta_t ins_meta,
  input  logic [XLEN-1:0]          ins_imm,
  input  logic [TAG_W-1:0]         ins_src1_tag,
  input  logic [TAG_GEN_W-1:0]     ins_src1_gen,
  input  logic                     ins_src1_ready,
  input  logic [XLEN-1:0]          ins_src1_val,
  input  logic [TAG_W-1:0]         ins_src2_tag,
  input  logic [TAG_GEN_W-1:0]     ins_src2_gen,
  input  logic                     ins_src2_ready,
  input  logic [XLEN-1:0]          ins_src2_val,
  input  logic [TAG_W-1:0]         ins_src3_tag,
  input  logic [TAG_GEN_W-1:0]     ins_src3_gen,
  input  logic                     ins_src3_ready,
  input  logic [XLEN-1:0]          ins_src3_val,
  input  logic [TAG_W-1:0]         ins_dst_tag,
  input  logic [TAG_GEN_W-1:0]     ins_dst_gen,

  // Optional 2nd parallel insert port (default-off for legacy / W1 / W2)
  input  logic                     ins1_valid      = 1'b0,
  output logic                     ins1_ready,
  input  logic [UOP_ID_W-1:0]      ins1_uop        = '0,
  input  mosaic_uop_pkg::uop_meta_t ins1_meta      = '0,
  input  logic [XLEN-1:0]          ins1_imm        = '0,
  input  logic [TAG_W-1:0]         ins1_src1_tag   = '0,
  input  logic [TAG_GEN_W-1:0]     ins1_src1_gen   = '0,
  input  logic                     ins1_src1_ready = 1'b0,
  input  logic [XLEN-1:0]          ins1_src1_val   = '0,
  input  logic [TAG_W-1:0]         ins1_src2_tag   = '0,
  input  logic [TAG_GEN_W-1:0]     ins1_src2_gen   = '0,
  input  logic                     ins1_src2_ready = 1'b0,
  input  logic [XLEN-1:0]          ins1_src2_val   = '0,
  input  logic [TAG_W-1:0]         ins1_src3_tag   = '0,
  input  logic [TAG_GEN_W-1:0]     ins1_src3_gen   = '0,
  input  logic                     ins1_src3_ready = 1'b0,
  input  logic [XLEN-1:0]          ins1_src3_val   = '0,
  input  logic [TAG_W-1:0]         ins1_dst_tag    = '0,
  input  logic [TAG_GEN_W-1:0]     ins1_dst_gen    = '0,

  // ------------------------------------------------------------------ wakeup
  input  logic                     wu_valid,
  input  logic [TAG_W-1:0]         wu_tag,
  input  logic [TAG_GEN_W-1:0]     wu_gen,
  input  logic [XLEN-1:0]          wu_val,

  input  logic                     wu2_valid = 1'b0,
  input  logic [TAG_W-1:0]         wu2_tag   = '0,
  input  logic [TAG_GEN_W-1:0]     wu2_gen   = '0,
  input  logic [XLEN-1:0]          wu2_val   = '0,

  input  logic                     wu3_valid = 1'b0,
  input  logic [TAG_W-1:0]         wu3_tag   = '0,
  input  logic [TAG_GEN_W-1:0]     wu3_gen   = '0,
  input  logic [XLEN-1:0]          wu3_val   = '0,

  input  logic                     wu4_valid = 1'b0,
  input  logic [TAG_W-1:0]         wu4_tag   = '0,
  input  logic [TAG_GEN_W-1:0]     wu4_gen   = '0,
  input  logic [XLEN-1:0]          wu4_val   = '0,

  input  logic                     wu5_valid = 1'b0,
  input  logic [TAG_W-1:0]         wu5_tag   = '0,
  input  logic [TAG_GEN_W-1:0]     wu5_gen   = '0,
  input  logic [XLEN-1:0]          wu5_val   = '0,

  input  logic                     wu6_valid = 1'b0,
  input  logic [TAG_W-1:0]         wu6_tag   = '0,
  input  logic [TAG_GEN_W-1:0]     wu6_gen   = '0,
  input  logic [XLEN-1:0]          wu6_val   = '0,

  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [EWU_N-1:0]           wux_valid = '0,
  input  logic [EWU_N*TAG_W-1:0]     wux_tag   = '0,
  input  logic [EWU_N*TAG_GEN_W-1:0] wux_gen   = '0,
  input  logic [EWU_N*XLEN-1:0]      wux_val   = '0,
  /* verilator lint_on UNUSEDSIGNAL */

  // ------------------------------------------------------------------- grant
  input  logic [GRANTS-1:0]         grant_enable,
  output logic [GRANTS-1:0]         grant_valid,
  input  logic [GRANTS-1:0]         grant_ready,
  output logic [UOP_ID_W-1:0]      grant_uop [GRANTS],
  output mosaic_uop_pkg::uop_meta_t grant_meta [GRANTS],
  output logic [XLEN-1:0]          grant_imm [GRANTS],
  output logic [XLEN-1:0]          grant_a [GRANTS],
  output logic [XLEN-1:0]          grant_b [GRANTS],
  output logic [XLEN-1:0]          grant_c [GRANTS],
  output logic [TAG_W-1:0]         grant_dst_tag [GRANTS],
  output logic [TAG_GEN_W-1:0]     grant_dst_gen [GRANTS],
  output logic [IDX_W-1:0]         grant_index [GRANTS],

  // -------------------------------------------------------------------- kill
  input  logic                     kill_valid,
  input  logic [ROB_INDEX_W-1:0]   kill_rob_index,
  input  logic [ROB_GEN_W-1:0]     kill_rob_gen,
  input  logic                     kill_younger,
  input  logic                     flush_all_i    = 1'b0,
  input  logic                     pflush_valid_i = 1'b0,
  input  logic [ROB_INDEX_W-1:0]   pflush_head_i  = '0,
  input  logic [ROB_OCC_W-1:0]     pflush_keep_i  = '0,

  // ------------------------------------------------------------------ status
  output logic [DEPTH-1:0]         o_occupied,
  output logic [CNT_W-1:0]         o_count,
  output logic                     o_full,
  output logic                     o_dst_conflict,
  output logic [AGE_W-1:0]         o_age_ctr,
  output logic [IDX_W-1:0]         o_alloc_index,

  // ------------------------------------------------------------- observation
  input  logic [IDX_W-1:0]         obs_index,
  output logic                     obs_valid,
  output logic [AGE_W-1:0]         obs_age,
  output logic                     obs_ready,
  output logic                     obs_granted,
  output logic [TAG_W-1:0]         obs_src1_tag,
  output logic [TAG_GEN_W-1:0]     obs_src1_gen,
  output logic [TAG_W-1:0]         obs_src2_tag,
  output logic [TAG_GEN_W-1:0]     obs_src2_gen,
  output logic [TAG_W-1:0]         obs_src3_tag,
  output logic [TAG_GEN_W-1:0]     obs_src3_gen,
  output logic [UOP_ID_W-1:0]      obs_uop,
  output mosaic_uop_pkg::uop_meta_t obs_meta,
  output logic [XLEN-1:0]          obs_imm,
  output logic [TAG_W-1:0]         obs_dst_tag,
  output logic [TAG_GEN_W-1:0]     obs_dst_gen,
  output logic                     obs_src1_ready,
  output logic                     obs_src2_ready,
  output logic [XLEN-1:0]          obs_src1_val,
  output logic [XLEN-1:0]          obs_src2_val,
  output logic                     obs_src3_ready,
  output logic [XLEN-1:0]          obs_src3_val,

  // ---------------------------------------------------------------- counters
  output logic [31:0]              o_ins_total,
  output logic [31:0]              o_grant_total,
  output logic [31:0]              o_kill_total,
  output logic [31:0]              o_wu_total,
  output logic [31:0]              o_wu_matched,
  output logic [31:0]              o_wu_dup,
  output logic [31:0]              o_wu_stale,
  output logic [31:0]              o_wu_miss,
  output logic [31:0]              o_wu2_matched,

  // ---------------------------------------------------------------- SMT hooks
  // Default-valued inputs only: 100% PINMISSING-clean for NUM_THREADS==1 callers.
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [TID_W-1:0]         ins_tid_i         = '0,
  input  logic [TID_W-1:0]         ins1_tid_i        = '0,
  input  logic                     flush_tid_en_i    = 1'b0,
  input  logic [TID_W-1:0]         flush_tid_i       = '0,
  input  logic                     pflush_tid_en_i   = 1'b0,
  input  logic [TID_W-1:0]         pflush_tid_i      = '0,
  input  logic                     smt_prio_en_i     = 1'b0,
  input  logic [TID_W-1:0]         smt_prio_tid_i    = '0,
  input  logic [CNT_W-1:0]         smt_max_occ_i     = '0,
  input  logic                     smt_occ_pack_en_i = 1'b0,
  input  logic                     ins_aux6_use_i    = 1'b0,
  input  logic [5:0]               ins_aux6_tag_i    = 6'd0,
  input  logic                     ins1_aux6_use_i   = 1'b0,
  input  logic [5:0]               ins1_aux6_tag_i   = 6'd0,
  input  logic [63:0]              aux6_rdy_mask_i   = 64'hFFFF_FFFF_FFFF_FFFF,
  // W4 v3.1 Phase 4B: Dual physical flag renaming (CF + SPAZO) 0-bubble IQ wakeup
  // & registered operand bypass (zero combinational loop / 0 UNOPTFLAT).
  input  logic                     dual_flags_en_i   = 1'b0,
  input  logic                     ins_cf_use_i      = 1'b0,
  input  logic [5:0]               ins_cf_tag_i      = 6'd0,
  input  logic                     ins_cf_rdy_i      = 1'b1,
  input  logic                     ins_cf_val_i      = 1'b0,
  input  logic                     ins_spazo_use_i   = 1'b0,
  input  logic [5:0]               ins_spazo_tag_i   = 6'd0,
  input  logic                     ins_spazo_rdy_i   = 1'b1,
  input  logic [4:0]               ins_spazo_val_i   = 5'd0,
  input  logic                     ins1_cf_use_i     = 1'b0,
  input  logic [5:0]               ins1_cf_tag_i     = 6'd0,
  input  logic                     ins1_cf_rdy_i     = 1'b1,
  input  logic                     ins1_cf_val_i     = 1'b0,
  input  logic                     ins1_spazo_use_i  = 1'b0,
  input  logic [5:0]               ins1_spazo_tag_i  = 6'd0,
  input  logic                     ins1_spazo_rdy_i  = 1'b1,
  input  logic [4:0]               ins1_spazo_val_i  = 5'd0,
  input  logic [3:0]               wb_cf_valid_i     = 4'd0,
  input  logic [23:0]              wb_cf_tag_i       = 24'd0,
  input  logic [3:0]               wb_cf_val_i       = 4'd0,
  input  logic [3:0]               wb_spazo_valid_i  = 4'd0,
  input  logic [23:0]              wb_spazo_tag_i    = 24'd0,
  input  logic [19:0]              wb_spazo_val_i    = 20'd0,
  /* verilator lint_on UNUSEDSIGNAL */
  output logic [GRANTS-1:0]        grant_cf_use_o,
  output logic [GRANTS-1:0]        grant_cf_val_o,
  output logic [GRANTS-1:0]        grant_spazo_use_o,
  output logic [GRANTS*5-1:0]      grant_spazo_val_o
);

  // ------------------------------------------------------------------ guards
  localparam bit AGE_MOD_TOO_SMALL   = ((1 << AGE_W) <= 2 * (DEPTH - 1));
  localparam bit IDX_NEVER_TRUNCATES = (DEPTH == (1 << IDX_W));
  localparam bit ROB_POW2            = (ROB_ENTRIES == (1 << ROB_INDEX_W));

  // Unified wakeup port geometry: {wu, wu3, wu2, wu4, wu5, wu6, wux[0..EXTRA_WU-1]}
  localparam int unsigned NWU        = 6 + EXTRA_WU;
  localparam int unsigned WU_LVL     = $clog2(NWU);
  localparam int unsigned WU_P2      = 1 << WU_LVL;
  localparam int unsigned DEPTH_LVL  = (DEPTH <= 1) ? 1 : $clog2(DEPTH);
  localparam int unsigned DEPTH_P2   = 1 << DEPTH_LVL;

  logic [IDX_W-1:0] obs_index_s;

  generate
    if (IDX_NEVER_TRUNCATES) begin : g_idx_never_truncates
      assign obs_index_s = obs_index;
    end else begin : g_idx_may_truncate
      always_comb begin
        obs_index_s = (obs_index < IDX_W'(DEPTH)) ? obs_index : {IDX_W{1'b0}};
      end
    end

    if (AGE_MOD_TOO_SMALL) begin : g_bad_age_modulus
      mosaic_iq_contract_violation u_age_modulus();
    end
    if (DEPTH < 2) begin : g_bad_depth
      mosaic_iq_contract_violation u_depth();
    end
    if (MAX_UOPS < 1) begin : g_bad_uops
      mosaic_iq_contract_violation u_uops();
    end
    if (GRANTS < 1 || GRANTS > DEPTH) begin : g_bad_grants
      mosaic_iq_contract_violation u_grants();
    end
    if (NUM_THREADS < 1 || NUM_THREADS > 2) begin : g_bad_threads
      mosaic_iq_contract_violation u_threads();
    end
  endgenerate

`ifdef MOSAIC_IQ_MUTANT_FLUSH_CLOBBERS_SIBLING
  localparam bit IQ_ISOLATE_TID = 1'b0;
`else
  localparam bit IQ_ISOLATE_TID = 1'b1;
`endif
  localparam int unsigned SMT_DEF_CAP   = (DEPTH >= 4) ? (DEPTH - 2) : (DEPTH - 1);
  localparam int unsigned ROB_PART_E    = ROB_ENTRIES / 2;
  localparam int unsigned ROB_PART_W    = (ROB_INDEX_W > 1) ? (ROB_INDEX_W - 1) : 1;
  localparam bit          ROB_PART_POW2 = (ROB_PART_E == (1 << ROB_PART_W));

  // -------------------------------------------------- slimmed IQ metadata
  // Drops strictly LSU/memory-only fields never read by `mosaic_cluster` or
  // IQ verification benches, saving 36 FFs and mux bits per slot.
  typedef struct packed {
    logic                              uses_rs3;
    mosaic_uop_pkg::uop_class_e        class_;
    logic [XLEN-1:0]                   pc;
    logic [2:0]                        insn_len;
    mosaic_pkg::alu_op_e               alu_op;
    mosaic_pkg::md_op_e                md_op;
    logic                              md_w;
    logic [2:0]                        br_funct;
    logic                              is_jal;
    logic                              is_jalr;
    logic                              writes_link;
    logic [2:0]                        mem_size;
    logic                              mem_signed;
    logic                              is_lr;
    logic                              is_sc;
    logic                              is_fence;
    logic                              is_fence_i;
    mosaic_pkg::fp_op_e                fp_op;
    logic                              fp_fmt;
    logic [2:0]                        fp_rm;
    logic                              fp_dst_fp;
    logic                              fp_src1_fp;
    logic                              fp_src2_fp;
    logic                              fp_iw;
    logic                              fp_is;
    logic                              fus_cmpbr;
    logic                              fus_cmp_swap;
    logic                              fus_cmp_free;
    logic                              fus_indep_br;
    logic                              fus_alu_j;
    logic [11:0]                       fus_aux_imm12;
    logic                              fus_dst2_v;
    logic [mosaic_uop_pkg::TAG_W-1:0]  fus_dst2_tag;
    logic [mosaic_uop_pkg::GEN_W-1:0]  fus_dst2_gen;
    logic                              fus_mac;
    logic                              fus_mac_addw;
    logic                              fus_alu2;
    logic                              fus_alu1_use_imm;
    logic [5:0]                        fus_alu2_op;
    logic [1:0]                        fus_alu2_s1_sel;
    logic [1:0]                        fus_alu2_s2_sel;
    logic                              fus_alu2_dep_s1;
    logic                              fus_alu2_dep_s2;
    logic [11:0]                       fus_alu2_imm12;
  } iq_meta_t;

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic iq_meta_t PackIqMeta(input mosaic_uop_pkg::uop_meta_t m);
    iq_meta_t r;
    r                  = '0;
    r.uses_rs3         = HAS_RS3 ? m.uses_rs3 : 1'b0;
    r.class_           = m.class_;
    r.pc               = m.pc;
    r.insn_len         = m.insn_len;
    r.alu_op           = m.alu_op;
    r.md_op            = m.md_op;
    r.md_w             = m.md_w;
    r.br_funct         = m.br_funct;
    r.is_jal           = m.is_jal;
    r.is_jalr          = m.is_jalr;
    r.writes_link      = m.writes_link;
    r.mem_size         = m.mem_size;
    r.mem_signed       = m.mem_signed;
    r.is_lr            = m.is_lr;
    r.is_sc            = m.is_sc;
    r.is_fence         = m.is_fence;
    r.is_fence_i       = m.is_fence_i;
    r.fp_op            = m.fp_op;
    r.fp_fmt           = m.fp_fmt;
    r.fp_rm            = m.fp_rm;
    r.fp_dst_fp        = m.fp_dst_fp;
    r.fp_src1_fp       = m.fp_src1_fp;
    r.fp_src2_fp       = m.fp_src2_fp;
    r.fp_iw            = m.fp_iw;
    r.fp_is            = m.fp_is;
    r.fus_cmpbr        = m.fus_cmpbr;
    r.fus_cmp_swap     = m.fus_cmp_swap;
    r.fus_cmp_free     = m.fus_cmp_free;
    r.fus_indep_br     = m.fus_indep_br;
    r.fus_alu_j        = m.fus_alu_j;
    r.fus_aux_imm12    = m.fus_aux_imm12;
    r.fus_dst2_v       = m.fus_dst2_v;
    r.fus_dst2_tag     = m.fus_dst2_tag;
    r.fus_dst2_gen     = m.fus_dst2_gen;
    r.fus_mac          = m.fus_mac;
    r.fus_mac_addw     = m.fus_mac_addw;
    r.fus_alu2         = m.fus_alu2;
    r.fus_alu1_use_imm = m.fus_alu1_use_imm;
    r.fus_alu2_op      = m.fus_alu2_op;
    r.fus_alu2_s1_sel  = m.fus_alu2_s1_sel;
    r.fus_alu2_s2_sel  = m.fus_alu2_s2_sel;
    r.fus_alu2_dep_s1  = m.fus_alu2_dep_s1;
    r.fus_alu2_dep_s2  = m.fus_alu2_dep_s2;
    r.fus_alu2_imm12   = m.fus_alu2_imm12;
    return r;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  function automatic mosaic_uop_pkg::uop_meta_t UnpackIqMeta(input iq_meta_t m);
    mosaic_uop_pkg::uop_meta_t r;
    r                  = '0;
    r.uses_rs3         = HAS_RS3 ? m.uses_rs3 : 1'b0;
    r.class_           = m.class_;
    r.pc               = m.pc;
    r.insn_len         = m.insn_len;
    r.alu_op           = m.alu_op;
    r.md_op            = m.md_op;
    r.md_w             = m.md_w;
    r.br_funct         = m.br_funct;
    r.is_jal           = m.is_jal;
    r.is_jalr          = m.is_jalr;
    r.writes_link      = m.writes_link;
    r.mem_size         = m.mem_size;
    r.mem_signed       = m.mem_signed;
    r.is_lr            = m.is_lr;
    r.is_sc            = m.is_sc;
    r.is_fence         = m.is_fence;
    r.is_fence_i       = m.is_fence_i;
    r.fp_op            = m.fp_op;
    r.fp_fmt           = m.fp_fmt;
    r.fp_rm            = m.fp_rm;
    r.fp_dst_fp        = m.fp_dst_fp;
    r.fp_src1_fp       = m.fp_src1_fp;
    r.fp_src2_fp       = m.fp_src2_fp;
    r.fp_iw            = m.fp_iw;
    r.fp_is            = m.fp_is;
    r.fus_cmpbr        = m.fus_cmpbr;
    r.fus_cmp_swap     = m.fus_cmp_swap;
    r.fus_cmp_free     = m.fus_cmp_free;
    r.fus_indep_br     = m.fus_indep_br;
    r.fus_alu_j        = m.fus_alu_j;
    r.fus_aux_imm12    = m.fus_aux_imm12;
    r.fus_dst2_v       = m.fus_dst2_v;
    r.fus_dst2_tag     = m.fus_dst2_tag;
    r.fus_dst2_gen     = m.fus_dst2_gen;
    r.fus_mac          = m.fus_mac;
    r.fus_mac_addw     = m.fus_mac_addw;
    r.fus_alu2         = m.fus_alu2;
    r.fus_alu1_use_imm = m.fus_alu1_use_imm;
    r.fus_alu2_op      = m.fus_alu2_op;
    r.fus_alu2_s1_sel  = m.fus_alu2_s1_sel;
    r.fus_alu2_s2_sel  = m.fus_alu2_s2_sel;
    r.fus_alu2_dep_s1  = m.fus_alu2_dep_s1;
    r.fus_alu2_dep_s2  = m.fus_alu2_dep_s2;
    r.fus_alu2_imm12   = m.fus_alu2_imm12;
    return r;
  endfunction

  // --------------------------------------------------------------- helpers
`ifdef MOSAIC_IQ_MUTANT_NARROW_AGE
  function automatic logic IsOlder(input logic [AGE_W-1:0] a,
                                   input logic [AGE_W-1:0] b);
    logic [AGE_W-1:0] gap;
    gap     = a - b;
    IsOlder = (gap != {AGE_W{1'b0}}) && gap[AGE_W-1];
  endfunction
`endif

  // Balanced O(log DEPTH) binary popcount tree.
  function automatic logic [CNT_W-1:0] PopCountTree(input logic [DEPTH-1:0] mask);
    logic [CNT_W-1:0] lvl [0:DEPTH_P2-1];
    for (int unsigned k = 0; k < DEPTH_P2; k++) begin
      lvl[k] = (k < DEPTH) ? CNT_W'(mask[k]) : {CNT_W{1'b0}};
    end
    for (int unsigned step = 0; step < DEPTH_LVL; step++) begin
      int unsigned stride;
      stride = 1 << step;
      for (int unsigned k = 0; k < DEPTH_P2; k++) begin
        if (((k & ((stride << 1) - 1)) == 0) && ((k + stride) < DEPTH_P2)) begin
          lvl[k] = lvl[k] + lvl[k + stride];
        end
      end
    end
    return lvl[0];
  endfunction

  // Balanced O(log DEPTH) one-hot to binary index encoder.
  function automatic logic [IDX_W-1:0] OneHotToIdx(input logic [DEPTH-1:0] oh);
    logic [IDX_W-1:0] idx_v;
    idx_v = {IDX_W{1'b0}};
    for (int unsigned b = 0; b < IDX_W; b++) begin
      logic [DEPTH-1:0] bit_mask;
      for (int unsigned k = 0; k < DEPTH; k++) begin
        bit_mask[k] = oh[k] && k[b];
      end
      idx_v[b] = |bit_mask;
    end
    return idx_v;
  endfunction

  // Balanced O(log DEPTH) first-set-bit finder (returns lowest index with mask[i]==1).
  function automatic logic [IDX_W-1:0] FirstOneIdx(input logic [DEPTH-1:0] mask);
    logic             v_lvl [0:DEPTH_P2-1];
    logic [IDX_W-1:0] i_lvl [0:DEPTH_P2-1];
    for (int unsigned k = 0; k < DEPTH_P2; k++) begin
      v_lvl[k] = (k < DEPTH) ? mask[k] : 1'b0;
      i_lvl[k] = (k < DEPTH) ? IDX_W'(k) : {IDX_W{1'b0}};
    end
    for (int unsigned step = 0; step < DEPTH_LVL; step++) begin
      int unsigned stride;
      stride = 1 << step;
      for (int unsigned k = 0; k < DEPTH_P2; k++) begin
        if (((k & ((stride << 1) - 1)) == 0) && ((k + stride) < DEPTH_P2)) begin
          if (!v_lvl[k]) begin
            i_lvl[k] = i_lvl[k + stride];
          end
          v_lvl[k] = v_lvl[k] | v_lvl[k + stride];
        end
      end
    end
    return i_lvl[0];
  endfunction

  // Balanced O(log NWU) priority-mux tree over unified wakeup data bus (no fallback).
  // Valid whenever `|hit` is 1; lowest index `p` with `hit[p]==1` wins.
  function automatic logic [XLEN-1:0] MuxWuTreeNoFb(
      input logic [NWU-1:0]      hit,
      input logic [NWU*XLEN-1:0] vals_flat
  );
    logic            h_lvl [0:WU_P2-1];
    logic [XLEN-1:0] d_lvl [0:WU_P2-1];
    for (int unsigned p = 0; p < WU_P2; p++) begin
      if (p < NWU) begin
        h_lvl[p] = hit[p];
        d_lvl[p] = vals_flat[p*XLEN +: XLEN];
      end else begin
        h_lvl[p] = 1'b0;
        d_lvl[p] = {XLEN{1'b0}};
      end
    end
    for (int unsigned step = 0; step < WU_LVL; step++) begin
      int unsigned stride;
      stride = 1 << step;
      for (int unsigned p = 0; p < WU_P2; p++) begin
        if (((p & ((stride << 1) - 1)) == 0) && ((p + stride) < WU_P2)) begin
          d_lvl[p] = h_lvl[p] ? d_lvl[p] : d_lvl[p + stride];
          h_lvl[p] = h_lvl[p] | h_lvl[p + stride];
        end
      end
    end
    return d_lvl[0];
  endfunction

  // Balanced O(log NWU) priority-mux tree with fallback when `hit == '0`.
  function automatic logic [XLEN-1:0] MuxWuTree(
      input logic [NWU-1:0]      hit,
      input logic [NWU*XLEN-1:0] vals_flat,
      input logic [XLEN-1:0]     fallback_val
  );
    return (|hit) ? MuxWuTreeNoFb(hit, vals_flat) : fallback_val;
  endfunction

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic UopIsMacro(input logic [UOP_ID_W-1:0] id,
                                      input logic [ROB_INDEX_W-1:0] index,
                                      input logic [ROB_GEN_W-1:0] gen);
    logic [ROB_GEN_W+ROB_INDEX_W-1:0] expected;
    expected   = {index, gen};
    UopIsMacro = (id[UOP_ID_W-1 -: (ROB_INDEX_W + ROB_GEN_W)] == expected);
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  function automatic logic [ROB_OCC_W-1:0] RobDistFromHead(
      input logic [ROB_INDEX_W-1:0] idx,
      input logic [ROB_INDEX_W-1:0] head
  );
    if (ROB_POW2) begin
      RobDistFromHead = {1'b0, (idx - head)};
    end else begin
      if (idx >= head) RobDistFromHead = ROB_OCC_W'(idx) - ROB_OCC_W'(head);
      else             RobDistFromHead = (ROB_OCC_W'(ROB_ENTRIES) - ROB_OCC_W'(head)) + ROB_OCC_W'(idx);
    end
  endfunction

  function automatic logic [ROB_OCC_W-1:0] RobPartDistFromHead(
      input logic [ROB_PART_W-1:0] idx_lo,
      input logic [ROB_PART_W-1:0] head_lo
  );
    if (ROB_PART_POW2) begin
      RobPartDistFromHead = {{(ROB_OCC_W - ROB_PART_W){1'b0}}, (idx_lo - head_lo)};
    end else begin
      if (idx_lo >= head_lo) RobPartDistFromHead = ROB_OCC_W'(idx_lo) - ROB_OCC_W'(head_lo);
      else                   RobPartDistFromHead = (ROB_OCC_W'(ROB_PART_E) - ROB_OCC_W'(head_lo)) + ROB_OCC_W'(idx_lo);
    end
  endfunction

  // ------------------------------------------------------------------- state
  // Per-slot payload wires (driven by per-slot `genvar` FFs below: zero bulk
  // reset muxes, zero `$mem_v2` arrays).
  logic [UOP_ID_W-1:0]  ent_uop     [0:DEPTH-1];
  iq_meta_t             ent_meta    [0:DEPTH-1];
  logic [XLEN-1:0]      ent_imm     [0:DEPTH-1];
  logic [TAG_W-1:0]     ent_s1_tag  [0:DEPTH-1];
  logic [TAG_W-1:0]     ent_s2_tag  [0:DEPTH-1];
  logic [TAG_W-1:0]     ent_s3_tag  [0:DEPTH-1];
`ifdef MOSAIC_IQ_MUTANT_NO_GEN_CHECK
  /* verilator lint_off UNUSEDSIGNAL */
`endif
  logic [TAG_GEN_W-1:0] ent_s1_gen  [0:DEPTH-1];
  logic [TAG_GEN_W-1:0] ent_s2_gen  [0:DEPTH-1];
  logic [TAG_GEN_W-1:0] ent_s3_gen  [0:DEPTH-1];
`ifdef MOSAIC_IQ_MUTANT_NO_GEN_CHECK
  /* verilator lint_on UNUSEDSIGNAL */
`endif
  logic [XLEN-1:0]      ent_s1_val  [0:DEPTH-1];
  logic [XLEN-1:0]      ent_s2_val  [0:DEPTH-1];
  /* verilator lint_off UNUSEDSIGNAL */
  logic [XLEN-1:0]      ent_s3_val  [0:DEPTH-1];
  /* verilator lint_on UNUSEDSIGNAL */
  logic [TAG_W-1:0]     ent_dst_tag [0:DEPTH-1];
  logic [TAG_GEN_W-1:0] ent_dst_gen [0:DEPTH-1];
`ifdef MOSAIC_IQ_MUTANT_NARROW_AGE
  logic [AGE_W-1:0]     ent_age     [0:DEPTH-1];
`else
  logic [AGE_W-1:0]     base_age_q;
`endif
  logic [IDX_W-1:0]     pend_idx_q  [GRANTS];

  // Cleanly reset control state (valid, ready, granted, age matrix, counters).
  logic [DEPTH-1:0]     slot_valid;
  logic [DEPTH-1:0]     slot_granted;
  logic [DEPTH-1:0]     ent_s1_rdy;
  logic [DEPTH-1:0]     ent_s2_rdy;
  logic [DEPTH-1:0]     ent_s3_rdy;
  logic [DEPTH-1:0]     ent_aux6_use;
  logic [5:0]           ent_aux6_tag [0:DEPTH-1];
  // W4 v3.1 Phase 4B: Registered dual physical flag (CF 1b + SPAZO 5b) per-slot state
  logic [DEPTH-1:0]     ent_cf_use;
  logic [DEPTH-1:0]     ent_cf_rdy;
  logic [5:0]           ent_cf_tag    [0:DEPTH-1];
  logic [DEPTH-1:0]     ent_cf_val;
  logic [DEPTH-1:0]     ent_spazo_use;
  logic [DEPTH-1:0]     ent_spazo_rdy;
  logic [5:0]           ent_spazo_tag [0:DEPTH-1];
  logic [4:0]           ent_spazo_val [0:DEPTH-1];
  logic                 ins0_cf_rdy_eff_c, ins0_cf_val_eff_c;
  logic                 ins0_spazo_rdy_eff_c;
  logic [4:0]           ins0_spazo_val_eff_c;
  logic                 ins1_cf_rdy_eff_c, ins1_cf_val_eff_c;
  logic                 ins1_spazo_rdy_eff_c;
  logic [4:0]           ins1_spazo_val_eff_c;
  logic [DEPTH-1:0]     slot_cf_wb_hit_c, slot_cf_wb_val_c;
  logic [DEPTH-1:0]     slot_spazo_wb_hit_c;
  logic [4:0]           slot_spazo_wb_val_c [0:DEPTH-1];
  logic [GRANTS-1:0]    pend_valid_q;

  always_comb begin : p_dual_flags_wb_match
    logic ins0_cf_hit, ins0_sp_hit, ins1_cf_hit, ins1_sp_hit;
    logic ins0_cf_v, ins1_cf_v;
    logic [4:0] ins0_sp_v, ins1_sp_v;
    ins0_cf_hit = 1'b0; ins0_cf_v = ins_cf_val_i;
    ins0_sp_hit = 1'b0; ins0_sp_v = ins_spazo_val_i;
    ins1_cf_hit = 1'b0; ins1_cf_v = ins1_cf_val_i;
    ins1_sp_hit = 1'b0; ins1_sp_v = ins1_spazo_val_i;
    for (int unsigned w = 0; w < 4; w++) begin
      if (dual_flags_en_i && wb_cf_valid_i[w]) begin
        if (ins_cf_use_i && !ins_cf_rdy_i && (wb_cf_tag_i[w*6 +: 6] == ins_cf_tag_i)) begin
          ins0_cf_hit = 1'b1;
          ins0_cf_v   = wb_cf_val_i[w];
        end
        if (ins1_cf_use_i && !ins1_cf_rdy_i && (wb_cf_tag_i[w*6 +: 6] == ins1_cf_tag_i)) begin
          ins1_cf_hit = 1'b1;
          ins1_cf_v   = wb_cf_val_i[w];
        end
      end
      if (dual_flags_en_i && wb_spazo_valid_i[w]) begin
        if (ins_spazo_use_i && !ins_spazo_rdy_i && (wb_spazo_tag_i[w*6 +: 6] == ins_spazo_tag_i)) begin
          ins0_sp_hit = 1'b1;
          ins0_sp_v   = wb_spazo_val_i[w*5 +: 5];
        end
        if (ins1_spazo_use_i && !ins1_spazo_rdy_i && (wb_spazo_tag_i[w*6 +: 6] == ins1_spazo_tag_i)) begin
          ins1_sp_hit = 1'b1;
          ins1_sp_v   = wb_spazo_val_i[w*5 +: 5];
        end
      end
    end
    ins0_cf_rdy_eff_c    = ins_cf_rdy_i || ins0_cf_hit;
    ins0_cf_val_eff_c    = ins0_cf_v;
    ins0_spazo_rdy_eff_c = ins_spazo_rdy_i || ins0_sp_hit;
    ins0_spazo_val_eff_c = ins0_sp_v;
    ins1_cf_rdy_eff_c    = ins1_cf_rdy_i || ins1_cf_hit;
    ins1_cf_val_eff_c    = ins1_cf_v;
    ins1_spazo_rdy_eff_c = ins1_spazo_rdy_i || ins1_sp_hit;
    ins1_spazo_val_eff_c = ins1_sp_v;

    for (int unsigned i = 0; i < DEPTH; i++) begin
      slot_cf_wb_hit_c[i]    = 1'b0;
      slot_cf_wb_val_c[i]    = ent_cf_val[i];
      slot_spazo_wb_hit_c[i] = 1'b0;
      slot_spazo_wb_val_c[i] = ent_spazo_val[i];
      for (int unsigned w = 0; w < 4; w++) begin
        if (dual_flags_en_i && slot_valid[i] && ent_cf_use[i] && !ent_cf_rdy[i] &&
            wb_cf_valid_i[w] && (wb_cf_tag_i[w*6 +: 6] == ent_cf_tag[i])) begin
          slot_cf_wb_hit_c[i] = 1'b1;
          slot_cf_wb_val_c[i] = wb_cf_val_i[w];
        end
        if (dual_flags_en_i && slot_valid[i] && ent_spazo_use[i] && !ent_spazo_rdy[i] &&
            wb_spazo_valid_i[w] && (wb_spazo_tag_i[w*6 +: 6] == ent_spazo_tag[i])) begin
          slot_spazo_wb_hit_c[i] = 1'b1;
          slot_spazo_wb_val_c[i] = wb_spazo_val_i[w*5 +: 5];
        end
      end
    end
  end

  // Per-slot SMT thread ID & anti-starvation counters (zero FFs when NUM_THREADS==1).
  /* verilator lint_off UNUSEDSIGNAL */
  logic [DEPTH-1:0]     ent_tid;
  logic [3:0]           t0_starve_q, t1_starve_q;
  logic [CNT_W-1:0]     t0_occ_c, t1_occ_c;
  logic [DEPTH-1:0]     cand0_t0_rdy_c, cand0_t1_rdy_c;
  /* verilator lint_on UNUSEDSIGNAL */

  // `older_than[i][j] == 1` iff live slot `j` is strictly older than live slot `i`.
  logic [DEPTH-1:0]     older_than  [0:DEPTH-1];

  logic [IDX_W-1:0]     alloc_ptr;
  logic [CNT_W-1:0]     occ_cnt;
  logic [AGE_W-1:0]     age_ctr;

  logic [31:0]          ins_total_q;
  logic [31:0]          grant_total_q;
  logic [31:0]          kill_total_q;
  logic [31:0]          wu_total_q;
  logic [31:0]          wu_matched_q;
  logic [31:0]          wu_dup_q;
  logic [31:0]          wu_stale_q;
  logic [31:0]          wu_miss_q;
  logic [31:0]          wu2_matched_q;

  assign o_ins_total   = ins_total_q;
  assign o_grant_total = grant_total_q;
  assign o_kill_total  = kill_total_q;
  assign o_wu_total    = wu_total_q;
  assign o_wu_matched  = wu_matched_q;
  assign o_wu_dup      = wu_dup_q;
  assign o_wu_stale    = wu_stale_q;
  assign o_wu_miss     = ((NUM_THREADS > 1) && smt_occ_pack_en_i)
                         ? {16'(t1_occ_c), 16'(t0_occ_c)}
                         : wu_miss_q;
  assign o_wu2_matched = wu2_matched_q;

  // ----------------------------------------------------------------- insert
  assign o_full     = (occ_cnt == CNT_W'(DEPTH));
  if (NUM_THREADS > 1) begin : g_smt_ins_ready
    logic [CNT_W-1:0] eff_tid_cap_c;
    logic [CNT_W-1:0] ins0_t_occ_c, ins1_t_occ_c;
    logic             ins0_tid_ok_c, ins1_tid_ok_c;
    logic             global_flush_c;
    assign t0_occ_c       = PopCountTree(slot_valid & ~ent_tid);
    assign t1_occ_c       = PopCountTree(slot_valid &  ent_tid);
    assign eff_tid_cap_c  = (smt_max_occ_i != {CNT_W{1'b0}}) ? smt_max_occ_i : CNT_W'(SMT_DEF_CAP);
    assign ins0_t_occ_c   = ins_tid_i[0]  ? t1_occ_c : t0_occ_c;
    assign ins1_t_occ_c   = ins1_tid_i[0] ? t1_occ_c : t0_occ_c;
    assign ins0_tid_ok_c  = !(flush_tid_en_i && (ins_tid_i[0] == flush_tid_i[0])) &&
                            (ins0_t_occ_c < eff_tid_cap_c);
    assign ins1_tid_ok_c  = !(flush_tid_en_i && (ins1_tid_i[0] == flush_tid_i[0])) &&
                            ((ins1_tid_i[0] == ins_tid_i[0])
                              ? ((ins1_t_occ_c + CNT_W'(1)) < eff_tid_cap_c)
                              : (ins1_t_occ_c < eff_tid_cap_c));
    assign global_flush_c = flush_all_i && !flush_tid_en_i;
    assign ins_ready      = !rst && !o_full && !global_flush_c && ins0_tid_ok_c;
    assign ins1_ready     = !rst && !global_flush_c && (occ_cnt < CNT_W'(DEPTH - 1)) && ins1_tid_ok_c;
  end else begin : g_st_ins_ready
    assign t0_occ_c   = occ_cnt;
    assign t1_occ_c   = {CNT_W{1'b0}};
    assign ins_ready  = !rst && !o_full && !flush_all_i;
    assign ins1_ready = !rst && !flush_all_i && (occ_cnt < CNT_W'(DEPTH - 1));
  end
  assign o_occupied = slot_valid;
  assign o_count    = occ_cnt;
  assign o_age_ctr  = age_ctr;

  // Balanced O(log DEPTH) free-slot finder starting at `alloc_ptr`.
  logic             alloc_found, alloc_found1;
  logic [IDX_W-1:0] alloc_slot, alloc_slot1;

  generate
    if (IDX_NEVER_TRUNCATES) begin : g_alloc_pow2
      always_comb begin : p_alloc_pow2
        logic [2*DEPTH-1:0] free_dbl;
        logic [DEPTH-1:0]   free_rot;
        logic [DEPTH-1:0]   free_rot_rem;
        logic [IDX_W-1:0]   off0, off1;
        free_dbl     = {~slot_valid, ~slot_valid};
        free_rot     = free_dbl[{1'b0, alloc_ptr} +: DEPTH];
        alloc_found  = |free_rot;
        off0         = FirstOneIdx(free_rot);
        free_rot_rem = free_rot & ~(DEPTH'(1) << off0);
        alloc_found1 = |free_rot_rem;
        off1         = FirstOneIdx(free_rot_rem);
        alloc_slot   = alloc_found  ? (alloc_ptr + off0) : {IDX_W{1'b0}};
        alloc_slot1  = alloc_found1 ? (alloc_ptr + off1) : {IDX_W{1'b0}};
      end
    end else begin : g_alloc_generic
      always_comb begin : p_alloc_generic
        logic [IDX_W-1:0] probe;
        alloc_found  = 1'b0;
        alloc_found1 = 1'b0;
        alloc_slot   = {IDX_W{1'b0}};
        alloc_slot1  = {IDX_W{1'b0}};
        probe        = alloc_ptr;
        for (int unsigned k = 0; k < DEPTH; k++) begin
          if (!slot_valid[probe]) begin
            if (!alloc_found) begin
              alloc_found = 1'b1;
              alloc_slot  = probe;
            end else if (!alloc_found1) begin
              alloc_found1 = 1'b1;
              alloc_slot1  = probe;
            end
          end
          probe = (probe == IDX_W'(DEPTH - 1)) ? {IDX_W{1'b0}} : (probe + IDX_W'(1));
        end
      end
    end
  endgenerate

  logic ins_fire, ins1_fire;
  assign ins_fire      = ins_valid && ins_ready;
  assign ins1_fire     = ins1_valid && ins1_ready;
  assign o_alloc_index = alloc_found ? alloc_slot : alloc_ptr;

  // --------------------------------------------------------- unified wakeup
  // Priority order: 0=wu, 1=wu3, 2=wu2, 3=wu4, 4=wu5, 5=wu6, 6..NWU-1=wux[*]
  logic [NWU-1:0]         wu_v_bus;
  logic [TAG_W-1:0]       wu_t_bus [0:NWU-1];
  logic [TAG_GEN_W-1:0]   wu_g_bus [0:NWU-1];
  logic [NWU*XLEN-1:0]    wu_d_flat;

  assign wu_v_bus[0]               = wu_valid;
  assign wu_t_bus[0]               = wu_tag;
  assign wu_g_bus[0]               = wu_gen;
  assign wu_d_flat[0*XLEN +: XLEN] = wu_val;

  assign wu_v_bus[1]               = wu3_valid;
  assign wu_t_bus[1]               = wu3_tag;
  assign wu_g_bus[1]               = wu3_gen;
  assign wu_d_flat[1*XLEN +: XLEN] = wu3_val;

  assign wu_v_bus[2]               = wu2_valid;
  assign wu_t_bus[2]               = wu2_tag;
  assign wu_g_bus[2]               = wu2_gen;
  assign wu_d_flat[2*XLEN +: XLEN] = wu2_val;

  assign wu_v_bus[3]               = wu4_valid;
  assign wu_t_bus[3]               = wu4_tag;
  assign wu_g_bus[3]               = wu4_gen;
  assign wu_d_flat[3*XLEN +: XLEN] = wu4_val;

  assign wu_v_bus[4]               = wu5_valid;
  assign wu_t_bus[4]               = wu5_tag;
  assign wu_g_bus[4]               = wu5_gen;
  assign wu_d_flat[4*XLEN +: XLEN] = wu5_val;

  assign wu_v_bus[5]               = wu6_valid;
  assign wu_t_bus[5]               = wu6_tag;
  assign wu_g_bus[5]               = wu6_gen;
  assign wu_d_flat[5*XLEN +: XLEN] = wu6_val;

  generate
    if (EXTRA_WU > 0) begin : g_extra_wu_pack
      for (genvar gw = 0; gw < EXTRA_WU; gw++) begin : g_w
        assign wu_v_bus[6 + gw]                  = wux_valid[gw];
        assign wu_t_bus[6 + gw]                  = wux_tag[gw*TAG_W +: TAG_W];
        assign wu_g_bus[6 + gw]                  = wux_gen[gw*TAG_GEN_W +: TAG_GEN_W];
        assign wu_d_flat[(6 + gw)*XLEN +: XLEN]  = wux_val[gw*XLEN +: XLEN];
      end
    end
  endgenerate

  // Per-slot wakeup hit vectors and shared durable-port classification flags.
  logic [NWU-1:0]  s1_wu_raw   [0:DEPTH-1];
  logic [NWU-1:0]  s2_wu_raw   [0:DEPTH-1];
  /* verilator lint_off UNUSEDSIGNAL */
  logic [NWU-1:0]  s3_wu_raw   [0:DEPTH-1];
  logic [DEPTH-1:0] s1_wu_any, s2_wu_any, s3_wu_any;
  logic [DEPTH-1:0] wu0_hit_any, wu2_hit_any;
  logic [DEPTH-1:0] wu0_dup_any, wu_tag_seen;
  logic [XLEN-1:0]  s1_wu_val   [0:DEPTH-1];
  logic [XLEN-1:0]  s2_wu_val   [0:DEPTH-1];
  logic [XLEN-1:0]  s3_wu_val   [0:DEPTH-1];
  /* verilator lint_on UNUSEDSIGNAL */

  always_comb begin : p_slot_wu_cam
    for (int unsigned i = 0; i < DEPTH; i++) begin
      logic s1_t0_eq, s2_t0_eq, s3_t0_eq;
      logic s1_m0, s2_m0, s3_m0;
      s1_t0_eq = (ent_s1_tag[i] == wu_t_bus[0]);
      s2_t0_eq = (ent_s2_tag[i] == wu_t_bus[0]);
      s3_t0_eq = HAS_RS3 && ent_meta[i].uses_rs3 && (ent_s3_tag[i] == wu_t_bus[0]);
`ifdef MOSAIC_IQ_MUTANT_NO_GEN_CHECK
      s1_m0 = s1_t0_eq;
      s2_m0 = s2_t0_eq;
      s3_m0 = s3_t0_eq;
`else
      s1_m0 = s1_t0_eq && (ent_s1_gen[i] == wu_g_bus[0]);
      s2_m0 = s2_t0_eq && (ent_s2_gen[i] == wu_g_bus[0]);
      s3_m0 = HAS_RS3 && s3_t0_eq && (ent_s3_gen[i] == wu_g_bus[0]);
`endif
      s1_wu_raw[i][0] = wu_v_bus[0] && slot_valid[i] && !ent_s1_rdy[i] && s1_m0;
      s2_wu_raw[i][0] = wu_v_bus[0] && slot_valid[i] && !ent_s2_rdy[i] && s2_m0;
      s3_wu_raw[i][0] = HAS_RS3 && wu_v_bus[0] && slot_valid[i] && !ent_s3_rdy[i] && s3_m0;

      wu0_hit_any[i]  = s1_wu_raw[i][0] || s2_wu_raw[i][0] || s3_wu_raw[i][0];
      wu0_dup_any[i]  = wu_v_bus[0] && slot_valid[i] &&
                        ((ent_s1_rdy[i] && s1_m0) ||
                         (ent_s2_rdy[i] && s2_m0) ||
                         (HAS_RS3 && ent_s3_rdy[i] && s3_m0));
      wu_tag_seen[i]  = wu_v_bus[0] && slot_valid[i] && (s1_t0_eq || s2_t0_eq || s3_t0_eq);

      for (int unsigned p = 1; p < NWU; p++) begin
`ifdef MOSAIC_IQ_MUTANT_NO_GEN_CHECK
        s1_wu_raw[i][p] = wu_v_bus[p] && slot_valid[i] && !ent_s1_rdy[i] &&
                          (ent_s1_tag[i] == wu_t_bus[p]);
        s2_wu_raw[i][p] = wu_v_bus[p] && slot_valid[i] && !ent_s2_rdy[i] &&
                          (ent_s2_tag[i] == wu_t_bus[p]);
        s3_wu_raw[i][p] = HAS_RS3 && wu_v_bus[p] && slot_valid[i] && ent_meta[i].uses_rs3 && !ent_s3_rdy[i] &&
                          (ent_s3_tag[i] == wu_t_bus[p]);
`else
        s1_wu_raw[i][p] = wu_v_bus[p] && slot_valid[i] && !ent_s1_rdy[i] &&
                          (ent_s1_tag[i] == wu_t_bus[p]) && (ent_s1_gen[i] == wu_g_bus[p]);
        s2_wu_raw[i][p] = wu_v_bus[p] && slot_valid[i] && !ent_s2_rdy[i] &&
                          (ent_s2_tag[i] == wu_t_bus[p]) && (ent_s2_gen[i] == wu_g_bus[p]);
        s3_wu_raw[i][p] = HAS_RS3 && wu_v_bus[p] && slot_valid[i] && ent_meta[i].uses_rs3 && !ent_s3_rdy[i] &&
                          (ent_s3_tag[i] == wu_t_bus[p]) && (ent_s3_gen[i] == wu_g_bus[p]);
`endif
      end

      wu2_hit_any[i] = s1_wu_raw[i][2] || s2_wu_raw[i][2] || s3_wu_raw[i][2];
      s1_wu_any[i]   = |s1_wu_raw[i];
      s2_wu_any[i]   = |s2_wu_raw[i];
      s3_wu_any[i]   = HAS_RS3 ? (|s3_wu_raw[i]) : 1'b0;

      // Only consumed when `sK_wu_any[i]` is asserted (zero redundant hold muxes).
      s1_wu_val[i]   = MuxWuTreeNoFb(s1_wu_raw[i], wu_d_flat);
      s2_wu_val[i]   = MuxWuTreeNoFb(s2_wu_raw[i], wu_d_flat);
      s3_wu_val[i]   = HAS_RS3 ? MuxWuTreeNoFb(s3_wu_raw[i], wu_d_flat) : {XLEN{1'b0}};
    end
  end

  // Same-cycle insert wakeup resolution: computed ONCE globally for `ins` and `ins1`.
  /* verilator lint_off UNUSEDSIGNAL */
  logic [NWU-1:0]  ins_s1_raw,  ins_s2_raw,  ins_s3_raw;
  logic [NWU-1:0]  ins1_s1_raw, ins1_s2_raw, ins1_s3_raw;
  logic            ins_s1_rdy_eff,  ins_s2_rdy_eff,  ins_s3_rdy_eff;
  logic            ins1_s1_rdy_eff, ins1_s2_rdy_eff, ins1_s3_rdy_eff;
  logic [XLEN-1:0] ins_s1_val_eff,  ins_s2_val_eff,  ins_s3_val_eff;
  logic [XLEN-1:0] ins1_s1_val_eff, ins1_s2_val_eff, ins1_s3_val_eff;
  /* verilator lint_on UNUSEDSIGNAL */
  logic            ins_dup_any, ins1_dup_any;

  always_comb begin : p_ins_wu_cam
    for (int unsigned p = 0; p < NWU; p++) begin
      logic sc_en;
`ifdef MOSAIC_IQ_MUTANT_NO_SAME_CYCLE_WAKEUP
      sc_en = (p >= 2) && (p <= 5);
`else
      sc_en = 1'b1;
`endif
      ins_s1_raw[p]  = sc_en && wu_v_bus[p] && ins_valid && !ins_src1_ready &&
                       (ins_src1_tag == wu_t_bus[p]) && (ins_src1_gen == wu_g_bus[p]);
      ins_s2_raw[p]  = sc_en && wu_v_bus[p] && ins_valid && !ins_src2_ready &&
                       (ins_src2_tag == wu_t_bus[p]) && (ins_src2_gen == wu_g_bus[p]);
      ins_s3_raw[p]  = HAS_RS3 && sc_en && wu_v_bus[p] && ins_valid && ins_meta.uses_rs3 && !ins_src3_ready &&
                       (ins_src3_tag == wu_t_bus[p]) && (ins_src3_gen == wu_g_bus[p]);

      ins1_s1_raw[p] = sc_en && wu_v_bus[p] && ins1_valid && !ins1_src1_ready &&
                       (ins1_src1_tag == wu_t_bus[p]) && (ins1_src1_gen == wu_g_bus[p]);
      ins1_s2_raw[p] = sc_en && wu_v_bus[p] && ins1_valid && !ins1_src2_ready &&
                       (ins1_src2_tag == wu_t_bus[p]) && (ins1_src2_gen == wu_g_bus[p]);
      ins1_s3_raw[p] = HAS_RS3 && sc_en && wu_v_bus[p] && ins1_valid && ins1_meta.uses_rs3 && !ins1_src3_ready &&
                       (ins1_src3_tag == wu_t_bus[p]) && (ins1_src3_gen == wu_g_bus[p]);
    end

    ins_s1_rdy_eff  = ins_src1_ready  || (|ins_s1_raw);
    ins_s2_rdy_eff  = ins_src2_ready  || (|ins_s2_raw);
    ins_s3_rdy_eff  = HAS_RS3 ? (ins_src3_ready  || (|ins_s3_raw))  : 1'b1;
    ins1_s1_rdy_eff = ins1_src1_ready || (|ins1_s1_raw);
    ins1_s2_rdy_eff = ins1_src2_ready || (|ins1_s2_raw);
    ins1_s3_rdy_eff = HAS_RS3 ? (ins1_src3_ready || (|ins1_s3_raw)) : 1'b1;

    ins_s1_val_eff  = MuxWuTree(ins_s1_raw,  wu_d_flat, ins_src1_val);
    ins_s2_val_eff  = MuxWuTree(ins_s2_raw,  wu_d_flat, ins_src2_val);
    ins_s3_val_eff  = HAS_RS3 ? MuxWuTree(ins_s3_raw,  wu_d_flat, ins_src3_val)  : {XLEN{1'b0}};
    ins1_s1_val_eff = MuxWuTree(ins1_s1_raw, wu_d_flat, ins1_src1_val);
    ins1_s2_val_eff = MuxWuTree(ins1_s2_raw, wu_d_flat, ins1_src2_val);
    ins1_s3_val_eff = HAS_RS3 ? MuxWuTree(ins1_s3_raw, wu_d_flat, ins1_src3_val) : {XLEN{1'b0}};

    ins_dup_any  = wu_valid && ins_valid &&
                   ((ins_src1_ready && (ins_src1_tag == wu_tag) && (ins_src1_gen == wu_gen)) ||
                    (ins_src2_ready && (ins_src2_tag == wu_tag) && (ins_src2_gen == wu_gen)) ||
                    (HAS_RS3 && ins_meta.uses_rs3 && ins_src3_ready &&
                     (ins_src3_tag == wu_tag) && (ins_src3_gen == wu_gen)));
    ins1_dup_any = wu_valid && ins1_valid &&
                   ((ins1_src1_ready && (ins1_src1_tag == wu_tag) && (ins1_src1_gen == wu_gen)) ||
                    (ins1_src2_ready && (ins1_src2_tag == wu_tag) && (ins1_src2_gen == wu_gen)) ||
                    (HAS_RS3 && ins1_meta.uses_rs3 && ins1_src3_ready &&
                     (ins1_src3_tag == wu_tag) && (ins1_src3_gen == wu_gen)));
  end

  /* verilator lint_off UNUSEDSIGNAL */
  // Mask out combinational WB-arbiter ports (0=wu, 1=wu3, 6..7=wux[0..1]) so
  // u_wb -> u_iq -> u_alu is 100% severed, while keeping all direct-FF early
  // wakeup ports (2=bp_wu2, 3..5=c0/c1/lq0, 8..NWU-1=alu1/lq1/fpmd/fus_wb).
  function automatic logic [NWU-1:0] FastEarlyWuMask(input logic [NWU-1:0] raw);
    logic [NWU-1:0] m;
    m      = '0;
    m[5:2] = raw[5:2];
    for (int unsigned p = 8; p < NWU; p++) begin
      m[p] = raw[p];
    end
    return m;
  endfunction

  logic [NWU-1:0] ins_fast_s1_raw,  ins_fast_s2_raw,  ins_fast_s3_raw;
  logic [NWU-1:0] ins1_fast_s1_raw, ins1_fast_s2_raw, ins1_fast_s3_raw;
  logic           ins_ready_now, ins1_ready_now;
  logic           ins_fast_s1_rdy, ins_fast_s2_rdy, ins_fast_s3_rdy;
  logic           ins1_fast_s1_rdy, ins1_fast_s2_rdy, ins1_fast_s3_rdy;
  logic           ins_pre_ready_now, ins1_pre_ready_now;
  assign ins_fast_s1_raw    = FastEarlyWuMask(ins_s1_raw);
  assign ins_fast_s2_raw    = FastEarlyWuMask(ins_s2_raw);
  assign ins_fast_s3_raw    = FastEarlyWuMask(ins_s3_raw);
  assign ins1_fast_s1_raw   = FastEarlyWuMask(ins1_s1_raw);
  assign ins1_fast_s2_raw   = FastEarlyWuMask(ins1_s2_raw);
  assign ins1_fast_s3_raw   = FastEarlyWuMask(ins1_s3_raw);
  logic ins0_flag_use_c, ins1_flag_use_c;
  assign ins0_flag_use_c    = dual_flags_en_i ? (ins_cf_use_i  || ins_spazo_use_i)  : ins_aux6_use_i;
  assign ins1_flag_use_c    = dual_flags_en_i ? (ins1_cf_use_i || ins1_spazo_use_i) : ins1_aux6_use_i;
  assign ins_ready_now      = ins_fire  && !ins0_flag_use_c && ins_s1_rdy_eff   && ins_s2_rdy_eff   && (!HAS_RS3 || !ins_meta.uses_rs3  || ins_s3_rdy_eff);
  assign ins1_ready_now     = ins1_fire && !ins1_flag_use_c && ins1_s1_rdy_eff  && ins1_s2_rdy_eff  && (!HAS_RS3 || !ins1_meta.uses_rs3 || ins1_s3_rdy_eff);
  assign ins_fast_s1_rdy    = ins_src1_ready  || (|ins_fast_s1_raw);
  assign ins_fast_s2_rdy    = ins_src2_ready  || (|ins_fast_s2_raw);
  assign ins_fast_s3_rdy    = HAS_RS3 ? (ins_src3_ready  || (|ins_fast_s3_raw))  : 1'b1;
  assign ins1_fast_s1_rdy   = ins1_src1_ready || (|ins1_fast_s1_raw);
  assign ins1_fast_s2_rdy   = ins1_src2_ready || (|ins1_fast_s2_raw);
  assign ins1_fast_s3_rdy   = HAS_RS3 ? (ins1_src3_ready || (|ins1_fast_s3_raw)) : 1'b1;
  assign ins_pre_ready_now  = ins_fire  && !ins0_flag_use_c && ins_fast_s1_rdy  && ins_fast_s2_rdy  &&
                              (!HAS_RS3 || !ins_meta.uses_rs3  || ins_fast_s3_rdy);
  assign ins1_pre_ready_now = ins1_fire && !ins1_flag_use_c && ins1_fast_s1_rdy && ins1_fast_s2_rdy &&
                              (!HAS_RS3 || !ins1_meta.uses_rs3 || ins1_fast_s3_rdy);
  wire unused_rs3_sink_c = !HAS_RS3 &&
      ((^ins_src3_tag) ^ (^ins_src3_gen) ^ ins_src3_ready ^ (^ins_src3_val) ^
       (^ins1_src3_tag) ^ (^ins1_src3_gen) ^ ins1_src3_ready ^ (^ins1_src3_val));
  /* verilator lint_on UNUSEDSIGNAL */

  logic wu_fire, wu_any_hit, wu_any_dup, wu_any_seen, wu2_any_hit;
  assign wu_fire     = wu_valid && !rst;
  assign wu_any_hit  = (|wu0_hit_any) ||
                       (ins_fire  && (ins_s1_raw[0]  || ins_s2_raw[0]  || ins_s3_raw[0])) ||
                       (ins1_fire && (ins1_s1_raw[0] || ins1_s2_raw[0] || ins1_s3_raw[0]));
  assign wu_any_dup  = (|wu0_dup_any) ||
                       (ins_fire  && ins_dup_any) ||
                       (ins1_fire && ins1_dup_any);
  assign wu_any_seen = (|wu_tag_seen);
  assign wu2_any_hit = (|wu2_hit_any) ||
                       (ins_fire  && (ins_s1_raw[2]  || ins_s2_raw[2]  || ins_s3_raw[2])) ||
                       (ins1_fire && (ins1_s1_raw[2] || ins1_s2_raw[2] || ins1_s3_raw[2]));

  // ------------------------------------------------ registered age matrix
  // Shipping build maintains the strict total order directly in registered FFs
  // (`older_than[i][j]`, direct Q outputs at T=0, zero subtractors on wakeup/
  // kill/grant paths). Under `MOSAIC_IQ_MUTANT_NARROW_AGE`, derives ordering
  // from the corrupted modular `ent_age` values so the mutant fails cleanly.
`ifdef MOSAIC_IQ_MUTANT_NARROW_AGE
  always_comb begin : p_age_matrix_mutant
    for (int unsigned i = 0; i < DEPTH; i++) begin
      for (int unsigned j = 0; j < DEPTH; j++) begin
        older_than[i][j] = (i != j) && IsOlder(ent_age[j], ent_age[i]);
      end
    end
  end
`endif

  function automatic logic [DEPTH-1:0] SelectOldestOh(input logic [DEPTH-1:0] cand);
    logic [DEPTH-1:0] oh;
`ifdef MOSAIC_IQ_MUTANT_NARROW_AGE
    logic             v_lvl [0:DEPTH_P2-1];
    logic [IDX_W-1:0] i_lvl [0:DEPTH_P2-1];
    logic [AGE_W-1:0] a_lvl [0:DEPTH_P2-1];
    for (int unsigned k = 0; k < DEPTH_P2; k++) begin
      v_lvl[k] = (k < DEPTH) ? cand[k] : 1'b0;
      i_lvl[k] = (k < DEPTH) ? IDX_W'(k) : {IDX_W{1'b0}};
      a_lvl[k] = (k < DEPTH) ? ent_age[k] : {AGE_W{1'b0}};
    end
    for (int unsigned step = 0; step < DEPTH_LVL; step++) begin
      int unsigned stride;
      stride = 1 << step;
      for (int unsigned k = 0; k < DEPTH_P2; k++) begin
        if (((k & ((stride << 1) - 1)) == 0) && ((k + stride) < DEPTH_P2)) begin
          logic take_r;
          take_r = v_lvl[k + stride] && (!v_lvl[k] || IsOlder(a_lvl[k + stride], a_lvl[k]));
          if (take_r) begin
            i_lvl[k] = i_lvl[k + stride];
            a_lvl[k] = a_lvl[k + stride];
          end
          v_lvl[k] = v_lvl[k] | v_lvl[k + stride];
        end
      end
    end
    oh = v_lvl[0] ? (DEPTH'(1) << i_lvl[0]) : {DEPTH{1'b0}};
`else
    for (int unsigned i = 0; i < DEPTH; i++) begin
      oh[i] = cand[i] && !(|(cand & older_than[i]));
    end
`endif
    return oh;
  endfunction

`ifndef MOSAIC_IQ_MUTANT_NARROW_AGE
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic ExactlyOneBit(input logic [DEPTH-1:0] mask);
    localparam int unsigned NGRP = (DEPTH + 3) / 4;
    logic [NGRP-1:0] grp_zero;
    logic [NGRP-1:0] grp_one;
    logic            hit_v;
    begin
      for (int unsigned g = 0; g < NGRP; g++) begin
        logic [3:0] nib;
        for (int unsigned j = 0; j < 4; j++) begin
          nib[j] = ((4*g + j) < DEPTH) ? mask[4*g + j] : 1'b0;
        end
        grp_zero[g] = (nib == 4'b0000);
        grp_one[g]  = (nib == 4'b0001) || (nib == 4'b0010) ||
                      (nib == 4'b0100) || (nib == 4'b1000);
      end
      hit_v = 1'b0;
      for (int unsigned g = 0; g < NGRP; g++) begin
        logic others_z;
        others_z = 1'b1;
        for (int unsigned q = 0; q < NGRP; q++) begin
          if (q != g) others_z = others_z && grp_zero[q];
        end
        if (grp_one[g] && others_z) hit_v = 1'b1;
      end
      return hit_v;
    end
  endfunction

  function automatic logic [DEPTH-1:0] SelectSecondOldestOh(input logic [DEPTH-1:0] cand);
    logic [DEPTH-1:0] oh;
    for (int unsigned i = 0; i < DEPTH; i++) begin
      oh[i] = cand[i] && ExactlyOneBit(cand & older_than[i]);
    end
    return oh;
  endfunction

  // O(1) 3-gate check for popcount(mask) >= 2 (decouples `found1_second_c`
  // from `SelectSecondOldestOh` + DEPTH-input OR).
  function automatic logic AtLeastTwoBits(input logic [DEPTH-1:0] mask);
    localparam int unsigned NGRP = (DEPTH + 3) / 4;
    logic [NGRP-1:0] grp_any;
    logic [NGRP-1:0] grp_ge2;
    logic            two_grps;
    begin
      for (int unsigned g = 0; g < NGRP; g++) begin
        logic [3:0] nib;
        logic       lo_or, hi_or, lo_and, hi_and;
        for (int unsigned j = 0; j < 4; j++) begin
          nib[j] = ((4*g + j) < DEPTH) ? mask[4*g + j] : 1'b0;
        end
        lo_or      = nib[0] | nib[1];
        hi_or      = nib[2] | nib[3];
        lo_and     = nib[0] & nib[1];
        hi_and     = nib[2] & nib[3];
        grp_any[g] = lo_or | hi_or;
        grp_ge2[g] = lo_and | hi_and | (lo_or & hi_or);
      end
      two_grps = 1'b0;
      for (int unsigned g = 0; g < NGRP; g++) begin
        for (int unsigned q = g + 1; q < NGRP; q++) begin
          if (grp_any[g] && grp_any[q]) two_grps = 1'b1;
        end
      end
      return (|grp_ge2) || two_grps;
    end
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
`endif

  // ------------------------------------------------------------------- kill
  logic [DEPTH-1:0] kill_macro_match;
  logic [DEPTH-1:0] kill_oldest_oh;
  logic [DEPTH-1:0] kill_mask;

  always_comb begin : p_kill
    logic kill_oldest_tid_v;
    for (int unsigned i = 0; i < DEPTH; i++) begin
      kill_macro_match[i] = slot_valid[i] &&
                            UopIsMacro(ent_uop[i], kill_rob_index, kill_rob_gen);
    end
    kill_oldest_oh    = SelectOldestOh(kill_macro_match);
    kill_oldest_tid_v = (NUM_THREADS > 1) ? (|(kill_oldest_oh & ent_tid)) : 1'b0;
    for (int unsigned i = 0; i < DEPTH; i++) begin
      logic [ROB_INDEX_W-1:0] slot_ridx_v;
      logic                   pflush_hit_v;
      logic                   tid_flush_hit_v;
      logic                   same_tid_kill_v;
      logic                   younger_hit_v;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [UOP_ID_W-1:0]    id_tmp_v;
      /* verilator lint_on UNUSEDSIGNAL */
      id_tmp_v        = ent_uop[i];
      slot_ridx_v     = id_tmp_v[UOP_ID_W-1 -: ROB_INDEX_W];
      if (NUM_THREADS > 1) begin
        tid_flush_hit_v = (flush_all_i && !flush_tid_en_i) ||
                          (flush_tid_en_i && (!IQ_ISOLATE_TID || (ent_tid[i] == flush_tid_i[0])));
        pflush_hit_v    = pflush_valid_i &&
                          (!pflush_tid_en_i || !IQ_ISOLATE_TID || (ent_tid[i] == pflush_tid_i[0])) &&
                          (RobPartDistFromHead(slot_ridx_v[ROB_PART_W-1:0],
                                               pflush_head_i[ROB_PART_W-1:0]) >= pflush_keep_i);
        same_tid_kill_v = !IQ_ISOLATE_TID || (ent_tid[i] == kill_oldest_tid_v);
      end else begin
        tid_flush_hit_v = flush_all_i;
        pflush_hit_v    = pflush_valid_i && (RobDistFromHead(slot_ridx_v, pflush_head_i) >= pflush_keep_i);
        same_tid_kill_v = 1'b1;
      end
      younger_hit_v   = |(kill_oldest_oh & older_than[i]);
      kill_mask[i]    = slot_valid[i] &&
                        (tid_flush_hit_v || pflush_hit_v ||
                         (kill_valid &&
                          (kill_macro_match[i] || (kill_younger && younger_hit_v && same_tid_kill_v))));
    end
  end

  // -------------------------------------------------------------- selection
  logic [DEPTH-1:0] entry_ready;
  logic [DEPTH-1:0] entry_alu_lane_ok;

  always_comb begin : p_ready_and_class
    for (int unsigned i = 0; i < DEPTH; i++) begin
      logic flag_rdy_i;
      flag_rdy_i = dual_flags_en_i
                   ? ((!ent_cf_use[i] || ent_cf_rdy[i]) && (!ent_spazo_use[i] || ent_spazo_rdy[i]))
                   : (!ent_aux6_use[i] || aux6_rdy_mask_i[ent_aux6_tag[i]]);
      entry_ready[i] = slot_valid[i] &&
                       (ent_s1_rdy[i] || s1_wu_any[i]) &&
                       (ent_s2_rdy[i] || s2_wu_any[i]) &&
                       (!HAS_RS3 || !ent_meta[i].uses_rs3 || ent_s3_rdy[i] || s3_wu_any[i]) &&
                       flag_rdy_i;
      entry_alu_lane_ok[i] = (ent_meta[i].class_ == mosaic_uop_pkg::UOP_ALU) &&
                             (FUS_ALU_ANY_LANE || !ent_meta[i].fus_alu2);
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  logic ins0_alu_lane_ok, ins1_alu_lane_ok;
  /* verilator lint_on UNUSEDSIGNAL */
  assign ins0_alu_lane_ok = (ins_meta.class_  == mosaic_uop_pkg::UOP_ALU) &&
                            (FUS_ALU_ANY_LANE || !ins_meta.fus_alu2);
  assign ins1_alu_lane_ok = (ins1_meta.class_ == mosaic_uop_pkg::UOP_ALU) &&
                            (FUS_ALU_ANY_LANE || !ins1_meta.fus_alu2);

  logic [GRANTS-1:0] grant_from_ins;
  logic [GRANTS-1:0] grant_from_ins1;
  logic [IDX_W-1:0]  grant_idx_arb [GRANTS];
  logic [DEPTH-1:0]  grant_win_oh  [GRANTS];
  logic [IDX_W-1:0]  grant_idx     [GRANTS];
  logic [GRANTS-1:0] grant_fire;
  logic [GRANTS-1:0] grant_taken;
  logic [GRANTS-1:0] lane_rm_c;
  logic [DEPTH-1:0]  grant_present_mask;
  logic              ins_present, ins1_present;
  logic              ins_taken, ins1_taken;
  logic [IDX_W-1:0]  alloc_slot1_eff;
  logic [DEPTH-1:0]  grant_rm_mask;
  logic [CNT_W-1:0]  grant_rm_cnt;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [CNT_W-1:0]  grant_count;
  /* verilator lint_on UNUSEDSIGNAL */

  // Parallel 2-lane oldest + 2nd-oldest picker (eliminates serial Lane0 -> Lane1
  // `SelectOldestOh` + `OneHotToIdx` cascade!) and `ALLOW_INS_BYPASS` gating.
  always_comb begin : p_grant_arb
    logic [DEPTH-1:0] cand0_base, cand0_eff, cand1_base, cand1_rem;
    logic [DEPTH-1:0] win0_oh_c;
    logic [IDX_W-1:0] idx0_c;
    logic             found0_c;
    logic             smt_both_rdy_v;
`ifndef MOSAIC_IQ_MUTANT_NARROW_AGE
    /* verilator lint_off UNUSEDSIGNAL */
    logic [DEPTH-1:0] win1_first_oh_c, win1_second_oh_c, win1_smt_oh_c;
    logic [IDX_W-1:0] idx1_first_c, idx1_second_c, idx1_smt_c;
    logic             found1_first_c, found1_second_c, found1_smt_c, lane0_uses_c1_c;
    /* verilator lint_on UNUSEDSIGNAL */
`endif
    logic [DEPTH-1:0] reserved;
    logic             insert_reserved, insert1_reserved;

    cand0_base     = entry_ready & ~slot_granted & ~kill_mask;
    cand0_t0_rdy_c = (NUM_THREADS > 1) ? (cand0_base & ~ent_tid) : cand0_base;
    cand0_t1_rdy_c = (NUM_THREADS > 1) ? (cand0_base &  ent_tid) : {DEPTH{1'b0}};
    smt_both_rdy_v = (NUM_THREADS > 1) && (|cand0_t0_rdy_c) && (|cand0_t1_rdy_c);

    // Anti-starvation watermark + RT priority override on Lane 0 when both threads are ready.
    if (smt_both_rdy_v) begin
      if (t0_starve_q >= 4'd4) begin
        cand0_eff = cand0_t0_rdy_c;
      end else if (t1_starve_q >= 4'd4) begin
        cand0_eff = cand0_t1_rdy_c;
      end else if (smt_prio_en_i) begin
        cand0_eff = smt_prio_tid_i[0] ? cand0_t1_rdy_c : cand0_t0_rdy_c;
      end else begin
        cand0_eff = cand0_base;
      end
    end else begin
      cand0_eff = cand0_base;
    end

    cand1_base = cand0_base & entry_alu_lane_ok;
    win0_oh_c  = SelectOldestOh(cand0_eff);
    idx0_c     = OneHotToIdx(win0_oh_c);
    found0_c   = |cand0_eff;
`ifndef MOSAIC_IQ_MUTANT_NARROW_AGE
    win1_first_oh_c  = SelectOldestOh(cand1_base);
    win1_second_oh_c = SelectSecondOldestOh(cand1_base);
    idx1_first_c     = OneHotToIdx(win1_first_oh_c);
    idx1_second_c    = OneHotToIdx(win1_second_oh_c);
    found1_first_c   = |cand1_base;
    // Total order on live slots guarantees a 2nd-oldest iff >= 2 candidates
    // exist, decoupling `grant_valid[1]` from `SelectSecondOldestOh` + OR-tree.
    found1_second_c  = AtLeastTwoBits(cand1_base);
    lane0_uses_c1_c  = (!pend_valid_q[0] && grant_enable[0]) && |(win0_oh_c & entry_alu_lane_ok);
    cand1_rem        = cand1_base & ~(lane0_uses_c1_c ? win0_oh_c : {DEPTH{1'b0}});
    win1_smt_oh_c    = SelectOldestOh(cand1_rem);
    idx1_smt_c       = OneHotToIdx(win1_smt_oh_c);
    found1_smt_c     = |cand1_rem;
`else
    cand1_rem        = {DEPTH{1'b0}};
`endif

    reserved         = slot_granted;
    insert_reserved  = 1'b0;
    insert1_reserved = 1'b0;
    grant_valid      = '0;
    grant_from_ins   = '0;
    grant_from_ins1  = '0;
    for (int unsigned lane = 0; lane < GRANTS; lane++) begin
      logic [DEPTH-1:0] lane_cand;
      logic [DEPTH-1:0] win_oh;
      logic [IDX_W-1:0] win_idx;
      logic             found;
      lane_cand           = {DEPTH{1'b0}};
      win_oh              = {DEPTH{1'b0}};
      win_idx             = alloc_slot;
      found               = 1'b0;
      grant_idx_arb[lane] = alloc_slot;
      grant_win_oh[lane]  = {DEPTH{1'b0}};
      if (pend_valid_q[lane]) begin
        grant_idx_arb[lane] = pend_idx_q[lane];
        grant_win_oh[lane]  = (DEPTH'(1) << pend_idx_q[lane]);
        grant_valid[lane]   = !rst && !kill_mask[pend_idx_q[lane]];
      end else if (grant_enable[lane]) begin
        if (lane == 0) begin
          found   = found0_c;
          win_oh  = win0_oh_c;
          win_idx = idx0_c;
        end else begin
`ifdef MOSAIC_IQ_MUTANT_NARROW_AGE
          lane_cand = entry_ready & ~reserved & ~kill_mask & entry_alu_lane_ok;
          found     = |lane_cand;
          win_oh    = SelectOldestOh(lane_cand);
          win_idx   = OneHotToIdx(win_oh);
`else
          if (lane == 1) begin
            if (NUM_THREADS > 1) begin
              found   = found1_smt_c;
              win_oh  = win1_smt_oh_c;
              win_idx = idx1_smt_c;
            end else begin
              found   = lane0_uses_c1_c ? found1_second_c : found1_first_c;
              win_oh  = lane0_uses_c1_c ? win1_second_oh_c : win1_first_oh_c;
              win_idx = lane0_uses_c1_c ? idx1_second_c : idx1_first_c;
            end
          end else begin
            lane_cand = entry_ready & ~reserved & ~kill_mask & entry_alu_lane_ok;
            found     = |lane_cand;
            win_oh    = SelectOldestOh(lane_cand);
            win_idx   = OneHotToIdx(win_oh);
          end
`endif
        end
        if (found) begin
          grant_idx_arb[lane] = win_idx;
          grant_win_oh[lane]  = win_oh;
          reserved            = reserved | win_oh;
          grant_valid[lane]   = !rst;
        end else if ((ALLOW_INS_BYPASS ? ins_ready_now : (ALLOW_PRE_READY_BYPASS && ins_pre_ready_now)) &&
                     !insert_reserved && ((lane == 0) || ins0_alu_lane_ok)) begin
          grant_from_ins[lane] = 1'b1;
          insert_reserved      = 1'b1;
          grant_valid[lane]    = !rst;
        end else if ((ALLOW_INS_BYPASS ? ins1_ready_now : (ALLOW_PRE_READY_BYPASS && ins1_pre_ready_now)) &&
                     !insert1_reserved && ((lane == 0) || ins1_alu_lane_ok)) begin
          grant_from_ins1[lane] = 1'b1;
          insert1_reserved      = 1'b1;
          grant_valid[lane]     = !rst;
        end
      end
`ifdef MOSAIC_IQ_MUTANT_UNSTABLE_GRANT
      if (lane == 0 && ins_ready_now) grant_from_ins[lane] = 1'b1;
`endif
    end
  end

  assign grant_fire = grant_valid & grant_ready;
`ifdef MOSAIC_IQ_MUTANT_DROP_ON_GRANT
  assign grant_taken = grant_fire | grant_valid;
`else
  assign grant_taken = grant_fire;
`endif

  always_comb begin : p_grant_masks
    grant_rm_mask      = '0;
    grant_present_mask = '0;
    ins_present        = 1'b0;
    ins1_present       = 1'b0;
    ins_taken          = 1'b0;
    ins1_taken         = 1'b0;
    lane_rm_c          = '0;
    grant_rm_cnt       = '0;
    grant_count        = '0;
    for (int unsigned lane = 0; lane < GRANTS; lane++) begin
      if (grant_valid[lane]) begin
        if (grant_from_ins[lane])       ins_present  = 1'b1;
        else if (grant_from_ins1[lane]) ins1_present = 1'b1;
        else                            grant_present_mask = grant_present_mask | grant_win_oh[lane];
      end
      if (grant_taken[lane]) begin
        grant_count = grant_count + CNT_W'(1);
        if (grant_from_ins[lane])       ins_taken  = ins_fire;
        else if (grant_from_ins1[lane]) ins1_taken = ins1_fire;
        else begin
          lane_rm_c[lane] = 1'b1;
          grant_rm_cnt    = grant_rm_cnt + CNT_W'(1);
          grant_rm_mask   = grant_rm_mask | grant_win_oh[lane];
        end
      end
    end
  end

  logic ins_wr, ins1_wr;
  assign ins_wr          = ins_fire  && !ins_taken;
  assign ins1_wr         = ins1_fire && !ins1_taken;
  assign alloc_slot1_eff = ins_wr ? alloc_slot1 : alloc_slot;

  always_comb begin
    for (int unsigned lane = 0; lane < GRANTS; lane++) begin
      grant_idx[lane] = grant_from_ins1[lane] ? alloc_slot1_eff : grant_idx_arb[lane];
    end
  end

  // Because killed slots are excluded from both pending and fresh grants,
  // `grant_rm_mask` and `kill_mask` are structurally disjoint; `kill_only_count`
  // runs completely in parallel with wakeup/grant arbitration.
  logic [DEPTH-1:0] rm_mask;
  assign rm_mask = grant_rm_mask | kill_mask;

  logic [CNT_W-1:0] kill_only_count;
  assign kill_only_count = PopCountTree(kill_mask);

  // ---------------------------------------------------------------- the ages
  // Wave 20B Timing & Area Closure: Delete per-slot `ent_age` compaction &
  // `DEPTH x PopCountTree(rm_mask & older_than[i])` subtractors from the
  // shipping critical path! Live slot ages form a gap-free contiguous range
  // `[base_age_q, base_age_q + occ_cnt - 1]`, so `obs_age` derives directly on
  // the non-critical observation port from `base_age_q + PopCount(older_than)`.
  logic [DEPTH-1:0] oldest_oh;
  logic             base_killed;
  logic             base_rm_by_grant;
  logic             base_removed;
  assign oldest_oh        = SelectOldestOh(slot_valid);
  assign base_killed      = |(oldest_oh & kill_mask);
  assign base_rm_by_grant = |(oldest_oh & grant_rm_mask);
  assign base_removed     = base_killed || base_rm_by_grant;

  logic             ins_adv;
`ifdef MOSAIC_IQ_MUTANT_REFUSED_INSERT_ADVANCES
  assign ins_adv = ins_wr || (ins_valid && !ins_ready);
`else
  assign ins_adv = ins_wr;
`endif

`ifdef MOSAIC_IQ_MUTANT_NARROW_AGE
  logic [CNT_W-1:0] rm_count;
  assign rm_count = kill_only_count + grant_rm_cnt;
  logic [AGE_W-1:0] ent_age_next [0:DEPTH-1];
  always_comb begin : p_age_next
    for (int unsigned i = 0; i < DEPTH; i++) begin
      logic [CNT_W-1:0] older_removed;
      older_removed   = PopCountTree(rm_mask & older_than[i]);
      ent_age_next[i] = ent_age[i] - AGE_W'(older_removed);
    end
  end
  logic [AGE_W-1:0] ins_age, ins1_age;
  assign ins_age  = age_ctr - AGE_W'(rm_count) + AGE_W'(base_removed);
  assign ins1_age = ins_age + AGE_W'(ins_wr ? 1 : 0);
`endif

  // Speculative carry-select updates for `age_ctr`, `occ_cnt`, and
  // `grant_total_q`: pre-compute all offsets from the early kill-only bases
  // in parallel with wakeup/grant, then mux with the late 1-bit grant flags
  // (eliminating `PopCountTree(rm_mask)` + chained adders after `grant_taken`).
  logic [AGE_W-1:0] age_base_c;
  logic [CNT_W-1:0] occ_base_c;
  logic [AGE_W-1:0] age_ctr_next;
  logic [CNT_W-1:0] occ_cnt_next;
  logic [31:0]      grant_total_next;
  assign age_base_c = age_ctr - AGE_W'(kill_only_count) + AGE_W'(base_killed);
  assign occ_base_c = occ_cnt - kill_only_count;

  always_comb begin : p_age_occ_csel
    logic [2:0]  grant_rm_cnt3;
    logic [2:0]  age_didx_v, occ_didx_v;
    logic [31:0] gt_p1, gt_p2;
    grant_rm_cnt3 = 3'd0;
    for (int unsigned l = 0; l < GRANTS; l++) begin
      grant_rm_cnt3 = grant_rm_cnt3 + 3'(lane_rm_c[l]);
    end
    if (GRANTS <= 2) begin
      age_didx_v = 3'd2 + 3'(ins_adv) + 3'(ins1_wr) + 3'(base_rm_by_grant) - grant_rm_cnt3;
      case (age_didx_v)
        3'd0:    age_ctr_next = age_base_c - AGE_W'(2);
        3'd1:    age_ctr_next = age_base_c - AGE_W'(1);
        3'd2:    age_ctr_next = age_base_c;
        3'd3:    age_ctr_next = age_base_c + AGE_W'(1);
        default: age_ctr_next = age_base_c + AGE_W'(2);
      endcase
      occ_didx_v = 3'd2 + 3'(ins_wr) + 3'(ins1_wr) - grant_rm_cnt3;
      case (occ_didx_v)
        3'd0:    occ_cnt_next = occ_base_c - CNT_W'(2);
        3'd1:    occ_cnt_next = occ_base_c - CNT_W'(1);
        3'd2:    occ_cnt_next = occ_base_c;
        3'd3:    occ_cnt_next = occ_base_c + CNT_W'(1);
        default: occ_cnt_next = occ_base_c + CNT_W'(2);
      endcase
    end else begin
      age_ctr_next = age_base_c - AGE_W'(grant_rm_cnt) + AGE_W'(base_rm_by_grant) +
                     AGE_W'(ins_adv) + AGE_W'(ins1_wr);
      occ_cnt_next = occ_base_c - grant_rm_cnt + CNT_W'(ins_wr) + CNT_W'(ins1_wr);
    end

    gt_p1 = grant_total_q + 32'd1;
    gt_p2 = grant_total_q + 32'd2;
    if (GRANTS <= 2) begin
      logic [1:0] g2_cnt_v;
      g2_cnt_v = 2'd0;
      for (int unsigned l = 0; l < GRANTS; l++) begin
        g2_cnt_v = g2_cnt_v + 2'(grant_taken[l]);
      end
      case (g2_cnt_v)
        2'd1:    grant_total_next = gt_p1;
        2'd2:    grant_total_next = gt_p2;
        default: grant_total_next = grant_total_q;
      endcase
    end else begin
      grant_total_next = (grant_count != '0) ? (grant_total_q + 32'(grant_count)) : grant_total_q;
    end
  end

  logic [IDX_W-1:0] obs_meta_idx;
`ifdef MOSAIC_IQ_MUTANT_META_SWAP
  assign obs_meta_idx = obs_index_s ^ IDX_W'(1);
`else
  assign obs_meta_idx = obs_index_s;
`endif

  // ---------------------------------------------------------- grant payload
  always_comb begin : p_grant_payload
    for (int unsigned lane = 0; lane < GRANTS; lane++) begin
      logic [IDX_W-1:0] gidx;
      logic [IDX_W-1:0] meta_idx;
      gidx = grant_idx_arb[lane];
`ifdef MOSAIC_IQ_MUTANT_META_SWAP
      meta_idx = gidx ^ IDX_W'(1);
`else
      meta_idx = gidx;
`endif
      if ((ALLOW_INS_BYPASS || ALLOW_PRE_READY_BYPASS) && grant_from_ins[lane]) begin
        grant_uop[lane]     = ins_uop;
        grant_meta[lane]    = ins_meta;
        grant_imm[lane]     = ins_imm;
        grant_a[lane]       = ALLOW_INS_BYPASS ? ins_s1_val_eff : MuxWuTree(ins_fast_s1_raw, wu_d_flat, ins_src1_val);
        grant_b[lane]       = ALLOW_INS_BYPASS ? ins_s2_val_eff : MuxWuTree(ins_fast_s2_raw, wu_d_flat, ins_src2_val);
        grant_c[lane]       = (HAS_RS3 && ins_meta.uses_rs3)
                            ? (ALLOW_INS_BYPASS ? ins_s3_val_eff : MuxWuTree(ins_fast_s3_raw, wu_d_flat, ins_src3_val))
                            : {XLEN{1'b0}};
        grant_dst_tag[lane] = ins_dst_tag;
        grant_dst_gen[lane] = ins_dst_gen;
        grant_cf_use_o[lane]             = 1'b0;
        grant_cf_val_o[lane]             = 1'b0;
        grant_spazo_use_o[lane]          = 1'b0;
        grant_spazo_val_o[lane*5 +: 5]   = 5'd0;
      end else if ((ALLOW_INS_BYPASS || ALLOW_PRE_READY_BYPASS) && grant_from_ins1[lane]) begin
        grant_uop[lane]     = ins1_uop;
        grant_meta[lane]    = ins1_meta;
        grant_imm[lane]     = ins1_imm;
        grant_a[lane]       = ALLOW_INS_BYPASS ? ins1_s1_val_eff : MuxWuTree(ins1_fast_s1_raw, wu_d_flat, ins1_src1_val);
        grant_b[lane]       = ALLOW_INS_BYPASS ? ins1_s2_val_eff : MuxWuTree(ins1_fast_s2_raw, wu_d_flat, ins1_src2_val);
        grant_c[lane]       = (HAS_RS3 && ins1_meta.uses_rs3)
                            ? (ALLOW_INS_BYPASS ? ins1_s3_val_eff : MuxWuTree(ins1_fast_s3_raw, wu_d_flat, ins1_src3_val))
                            : {XLEN{1'b0}};
        grant_dst_tag[lane] = ins1_dst_tag;
        grant_dst_gen[lane] = ins1_dst_gen;
        grant_cf_use_o[lane]             = 1'b0;
        grant_cf_val_o[lane]             = 1'b0;
        grant_spazo_use_o[lane]          = 1'b0;
        grant_spazo_val_o[lane*5 +: 5]   = 5'd0;
      end else begin
        grant_uop[lane]     = ent_uop[gidx];
        grant_meta[lane]    = UnpackIqMeta(ent_meta[meta_idx]);
        grant_imm[lane]     = ent_imm[gidx];
        grant_a[lane]       = MuxWuTree(s1_wu_raw[gidx], wu_d_flat, ent_s1_val[gidx]);
        grant_b[lane]       = MuxWuTree(s2_wu_raw[gidx], wu_d_flat, ent_s2_val[gidx]);
        grant_c[lane]       = (HAS_RS3 && ent_meta[gidx].uses_rs3)
                            ? MuxWuTree(s3_wu_raw[gidx], wu_d_flat, ent_s3_val[gidx])
                            : {XLEN{1'b0}};
        grant_dst_tag[lane] = ent_dst_tag[gidx];
        grant_dst_gen[lane] = ent_dst_gen[gidx];
        grant_cf_use_o[lane]             = dual_flags_en_i && ent_cf_use[gidx];
        grant_cf_val_o[lane]             = dual_flags_en_i && ent_cf_val[gidx];
        grant_spazo_use_o[lane]          = dual_flags_en_i && ent_spazo_use[gidx];
        grant_spazo_val_o[lane*5 +: 5]   = dual_flags_en_i ? ent_spazo_val[gidx] : 5'd0;
      end
    end
  end

  always_comb begin
    for (int unsigned lane = 0; lane < GRANTS; lane++) begin
      grant_index[lane] = grant_valid[lane] ? grant_idx[lane] : alloc_ptr;
    end
  end

  // -------------------------------------------------- duplicate destinations
  logic dst_conflict;
  always_comb begin : p_dst_conflict
    logic [DEPTH-1:0] pair_hit;
    logic [DEPTH-1:0] ins0_hit;
    logic [DEPTH-1:0] ins1_hit;
    logic             ins01_hit;
    pair_hit = '0;
    for (int unsigned i = 0; i < DEPTH; i++) begin
      for (int unsigned j = i + 1; j < DEPTH; j++) begin
        if (slot_valid[i] && slot_valid[j] &&
            (ent_dst_tag[i] == ent_dst_tag[j]) &&
            (ent_dst_gen[i] == ent_dst_gen[j])) begin
          pair_hit[i] = 1'b1;
        end
      end
      ins0_hit[i] = ins_fire && slot_valid[i] &&
                    (ent_dst_tag[i] == ins_dst_tag) &&
                    (ent_dst_gen[i] == ins_dst_gen);
      ins1_hit[i] = ins1_fire && slot_valid[i] &&
                    (ent_dst_tag[i] == ins1_dst_tag) &&
                    (ent_dst_gen[i] == ins1_dst_gen);
    end
    ins01_hit    = ins_fire && ins1_fire &&
                   (ins_dst_tag == ins1_dst_tag) &&
                   (ins_dst_gen == ins1_dst_gen);
    dst_conflict = (|pair_hit) || (|ins0_hit) || (|ins1_hit) || ins01_hit;
  end

`ifdef MOSAIC_IQ_MUTANT_NO_DST_CHECK
  assign o_dst_conflict = dst_conflict && 1'b0;
`else
  assign o_dst_conflict = dst_conflict;
`endif

  // ----------------------------------------------------------- observation
  assign obs_valid      = slot_valid[obs_index_s];
`ifdef MOSAIC_IQ_MUTANT_NARROW_AGE
  assign obs_age        = ent_age[obs_index_s];
`else
  assign obs_age        = slot_valid[obs_index_s]
                        ? (base_age_q + AGE_W'(PopCountTree(older_than[obs_index_s])))
                        : {AGE_W{1'b0}};
`endif
  assign obs_ready      = ent_s1_rdy[obs_index_s] && ent_s2_rdy[obs_index_s] &&
                          (!HAS_RS3 || !ent_meta[obs_index_s].uses_rs3 || ent_s3_rdy[obs_index_s]) &&
                          (dual_flags_en_i
                           ? ((!ent_cf_use[obs_index_s] || ent_cf_rdy[obs_index_s]) &&
                              (!ent_spazo_use[obs_index_s] || ent_spazo_rdy[obs_index_s]))
                           : (!ent_aux6_use[obs_index_s] || aux6_rdy_mask_i[ent_aux6_tag[obs_index_s]]));
  assign obs_granted    = slot_granted[obs_index_s];
  assign obs_src1_tag   = ent_s1_tag[obs_index_s];
  assign obs_src1_gen   = ent_s1_gen[obs_index_s];
  assign obs_src2_tag   = ent_s2_tag[obs_index_s];
  assign obs_src2_gen   = ent_s2_gen[obs_index_s];
  assign obs_uop        = ent_uop[obs_index_s];
  assign obs_meta       = UnpackIqMeta(ent_meta[obs_meta_idx]);
  assign obs_imm        = ent_imm[obs_index_s];
  assign obs_dst_tag    = ent_dst_tag[obs_index_s];
  assign obs_dst_gen    = ent_dst_gen[obs_index_s];
  assign obs_src1_ready = ent_s1_rdy[obs_index_s];
  assign obs_src2_ready = ent_s2_rdy[obs_index_s];
  assign obs_src1_val   = ent_s1_val[obs_index_s];
  assign obs_src2_val   = ent_s2_val[obs_index_s];
  assign obs_src3_tag   = (HAS_RS3 && ent_meta[obs_index_s].uses_rs3) ? ent_s3_tag[obs_index_s] : {TAG_W{1'b0}};
  assign obs_src3_gen   = (HAS_RS3 && ent_meta[obs_index_s].uses_rs3) ? ent_s3_gen[obs_index_s] : {TAG_GEN_W{1'b0}};
  assign obs_src3_ready = !HAS_RS3 || !ent_meta[obs_index_s].uses_rs3 || ent_s3_rdy[obs_index_s];
  assign obs_src3_val   = (HAS_RS3 && ent_meta[obs_index_s].uses_rs3) ? ent_s3_val[obs_index_s] : {XLEN{1'b0}};

  // ----------------------------------------- clock-only unreset slot storage
  logic [DEPTH-1:0] slot_ins0_wr;
  logic [DEPTH-1:0] slot_ins1_wr;
  logic [DEPTH-1:0] slot_survive;
  iq_meta_t         ins0_meta_packed;
  iq_meta_t         ins1_meta_packed;

  assign ins0_meta_packed = PackIqMeta(ins_meta);
  assign ins1_meta_packed = PackIqMeta(ins1_meta);
  assign slot_survive     = slot_valid & ~rm_mask;

  always_comb begin : p_slot_wr_decode
    slot_ins0_wr = ins_wr  ? (DEPTH'(1) << alloc_slot)      : {DEPTH{1'b0}};
    slot_ins1_wr = ins1_wr ? (DEPTH'(1) << alloc_slot1_eff) : {DEPTH{1'b0}};
  end

  // Per-slot `genvar` storage: zero `$mem_v2`, zero reset muxes on payloads.
  for (genvar gi = 0; gi < DEPTH; gi++) begin : g_slot
    logic [UOP_ID_W-1:0]  uop_q;
    iq_meta_t             meta_q;
    logic [XLEN-1:0]      imm_q;
    logic [TAG_W-1:0]     s1_tag_q;
    logic [TAG_GEN_W-1:0] s1_gen_q;
    logic [TAG_W-1:0]     s2_tag_q;
    logic [TAG_GEN_W-1:0] s2_gen_q;
    logic [TAG_W-1:0]     dst_tag_q;
    logic [TAG_GEN_W-1:0] dst_gen_q;
    logic [XLEN-1:0]      s1_val_q;
    logic [XLEN-1:0]      s2_val_q;

    // Write-once-on-insert descriptor payload (clock-only, unreset).
    always_ff @(posedge clk) begin : p_slot_desc_ff
      if (slot_ins0_wr[gi]) begin
        uop_q     <= ins_uop;
        meta_q    <= ins0_meta_packed;
        imm_q     <= ins_imm;
        s1_tag_q  <= ins_src1_tag;
        s1_gen_q  <= ins_src1_gen;
        s2_tag_q  <= ins_src2_tag;
        s2_gen_q  <= ins_src2_gen;
        dst_tag_q <= ins_dst_tag;
        dst_gen_q <= ins_dst_gen;
      end else if (slot_ins1_wr[gi]) begin
        uop_q     <= ins1_uop;
        meta_q    <= ins1_meta_packed;
        imm_q     <= ins1_imm;
        s1_tag_q  <= ins1_src1_tag;
        s1_gen_q  <= ins1_src1_gen;
        s2_tag_q  <= ins1_src2_tag;
        s2_gen_q  <= ins1_src2_gen;
        dst_tag_q <= ins1_dst_tag;
        dst_gen_q <= ins1_dst_gen;
      end
    end

    // Operand value payload (clock-only, unreset; written on insert or wakeup).
    always_ff @(posedge clk) begin : p_slot_val_ff
      if (slot_ins0_wr[gi]) begin
        s1_val_q <= ins_s1_val_eff;
        s2_val_q <= ins_s2_val_eff;
      end else if (slot_ins1_wr[gi]) begin
        s1_val_q <= ins1_s1_val_eff;
        s2_val_q <= ins1_s2_val_eff;
      end else begin
        if (s1_wu_any[gi]) s1_val_q <= s1_wu_val[gi];
        if (s2_wu_any[gi]) s2_val_q <= s2_wu_val[gi];
      end
    end

    if (HAS_RS3) begin : g_has_rs3
      logic [TAG_W-1:0]     s3_tag_q;
      logic [TAG_GEN_W-1:0] s3_gen_q;
      logic [XLEN-1:0]      s3_val_q;

      always_ff @(posedge clk) begin : p_slot_rs3_ff
        if (slot_ins0_wr[gi]) begin
          if (ins_meta.uses_rs3) begin
            s3_tag_q <= ins_src3_tag;
            s3_gen_q <= ins_src3_gen;
            s3_val_q <= ins_s3_val_eff;
          end
        end else if (slot_ins1_wr[gi]) begin
          if (ins1_meta.uses_rs3) begin
            s3_tag_q <= ins1_src3_tag;
            s3_gen_q <= ins1_src3_gen;
            s3_val_q <= ins1_s3_val_eff;
          end
        end else if (s3_wu_any[gi]) begin
          s3_val_q <= s3_wu_val[gi];
        end
      end
      assign ent_s3_tag[gi] = s3_tag_q;
      assign ent_s3_gen[gi] = s3_gen_q;
      assign ent_s3_val[gi] = s3_val_q;
    end else begin : g_no_rs3
      assign ent_s3_tag[gi] = {TAG_W{1'b0}};
      assign ent_s3_gen[gi] = {TAG_GEN_W{1'b0}};
      assign ent_s3_val[gi] = {XLEN{1'b0}};
    end

`ifdef MOSAIC_IQ_MUTANT_NARROW_AGE
    logic [AGE_W-1:0] age_q;
    always_ff @(posedge clk) begin : p_slot_age_ff
      if (rst) begin
        age_q <= {AGE_W{1'b0}};
      end else if (slot_ins0_wr[gi]) begin
        age_q <= ins_age;
      end else if (slot_ins1_wr[gi]) begin
        age_q <= ins1_age;
      end else if (slot_survive[gi]) begin
        age_q <= ent_age_next[gi];
      end
    end
    assign ent_age[gi] = age_q;
`else
    // Cleanly reset per-slot row of the registered age matrix.
    // Bit `j` is 1 iff live slot `j` is strictly older than slot `gi`.
    logic [DEPTH-1:0] older_row_q;
    always_ff @(posedge clk) begin : p_slot_older_ff
      if (rst) begin
        older_row_q <= {DEPTH{1'b0}};
      end else if (slot_ins0_wr[gi]) begin
        older_row_q <= slot_survive & ~(DEPTH'(1) << gi);
      end else if (slot_ins1_wr[gi]) begin
        older_row_q <= (slot_survive | slot_ins0_wr) & ~(DEPTH'(1) << gi);
      end else if (rm_mask[gi]) begin
        older_row_q <= {DEPTH{1'b0}};
      end else begin
        older_row_q <= older_row_q & ~rm_mask;
      end
    end
    assign older_than[gi] = older_row_q;
`endif

    assign ent_uop[gi]     = uop_q;
    assign ent_meta[gi]    = meta_q;
    assign ent_imm[gi]     = imm_q;
    assign ent_s1_tag[gi]  = s1_tag_q;
    assign ent_s1_gen[gi]  = s1_gen_q;
    assign ent_s2_tag[gi]  = s2_tag_q;
    assign ent_s2_gen[gi]  = s2_gen_q;
    assign ent_dst_tag[gi] = dst_tag_q;
    assign ent_dst_gen[gi] = dst_gen_q;
    assign ent_s1_val[gi]  = s1_val_q;
    assign ent_s2_val[gi]  = s2_val_q;
  end

  // Per-lane pending grant index payload (clock-only, unreset; guarded by `pend_valid_q`).
  for (genvar gl = 0; gl < GRANTS; gl++) begin : g_pend_lane
    logic [IDX_W-1:0] pidx_q;
    always_ff @(posedge clk) begin : p_pend_idx_ff
      if (grant_valid[gl]) begin
        pidx_q <= grant_idx[gl];
      end
    end
    assign pend_idx_q[gl] = pidx_q;
  end

  // ------------------------------------------------ cleanly reset SMT FFs
  if (NUM_THREADS > 1) begin : g_smt_ff
    logic t0_granted_c, t1_granted_c;
    assign t0_granted_c = (|(grant_rm_mask & ~ent_tid)) ||
                          (ins_taken  && !ins_tid_i[0]) ||
                          (ins1_taken && !ins1_tid_i[0]);
    assign t1_granted_c = (|(grant_rm_mask &  ent_tid)) ||
                          (ins_taken  &&  ins_tid_i[0]) ||
                          (ins1_taken &&  ins1_tid_i[0]);

    always_ff @(posedge clk) begin : p_smt_tid_ff
      if (rst) begin
        ent_tid     <= {DEPTH{1'b0}};
        t0_starve_q <= 4'd0;
        t1_starve_q <= 4'd0;
      end else begin
        for (int unsigned i = 0; i < DEPTH; i++) begin
          if (slot_ins0_wr[i])      ent_tid[i] <= ins_tid_i[0];
          else if (slot_ins1_wr[i]) ent_tid[i] <= ins1_tid_i[0];
        end
        if (t0_granted_c || !(|cand0_t0_rdy_c)) begin
          t0_starve_q <= 4'd0;
        end else if (t1_granted_c) begin
          t0_starve_q <= (t0_starve_q == 4'hF) ? 4'hF : (t0_starve_q + 4'd1);
        end
        if (t1_granted_c || !(|cand0_t1_rdy_c)) begin
          t1_starve_q <= 4'd0;
        end else if (t0_granted_c) begin
          t1_starve_q <= (t1_starve_q == 4'hF) ? 4'hF : (t1_starve_q + 4'd1);
        end
      end
    end
  end else begin : g_st_ff
    assign ent_tid     = {DEPTH{1'b0}};
    assign t0_starve_q = 4'd0;
    assign t1_starve_q = 4'd0;
  end

  // ------------------------------------------------ cleanly reset control FFs
  always_ff @(posedge clk) begin : p_ctrl_ff
    if (rst) begin
      slot_valid    <= {DEPTH{1'b0}};
      slot_granted  <= {DEPTH{1'b0}};
      ent_s1_rdy    <= {DEPTH{1'b0}};
      ent_s2_rdy    <= {DEPTH{1'b0}};
      ent_s3_rdy    <= {DEPTH{1'b0}};
      ent_aux6_use  <= {DEPTH{1'b0}};
      ent_cf_use    <= {DEPTH{1'b0}};
      ent_cf_rdy    <= {DEPTH{1'b1}};
      ent_cf_val    <= {DEPTH{1'b0}};
      ent_spazo_use <= {DEPTH{1'b0}};
      ent_spazo_rdy <= {DEPTH{1'b1}};
      for (int unsigned k = 0; k < DEPTH; k++) begin
        ent_aux6_tag[k]  <= 6'd0;
        ent_cf_tag[k]    <= 6'd0;
        ent_spazo_tag[k] <= 6'd0;
        ent_spazo_val[k] <= 5'd0;
      end
      pend_valid_q  <= '0;
      occ_cnt       <= {CNT_W{1'b0}};
      alloc_ptr     <= {IDX_W{1'b0}};
      age_ctr       <= {AGE_W{1'b0}};
`ifndef MOSAIC_IQ_MUTANT_NARROW_AGE
      base_age_q    <= {AGE_W{1'b0}};
`endif
      ins_total_q   <= 32'd0;
      grant_total_q <= 32'd0;
      kill_total_q  <= 32'd0;
      wu_total_q    <= 32'd0;
      wu_matched_q  <= 32'd0;
      wu_dup_q      <= 32'd0;
      wu_stale_q    <= 32'd0;
      wu_miss_q     <= 32'd0;
      wu2_matched_q <= 32'd0;
    end else begin
      for (int unsigned i = 0; i < DEPTH; i++) begin
        if (slot_ins0_wr[i]) begin
          ent_s1_rdy[i]   <= ins_s1_rdy_eff;
          ent_s2_rdy[i]   <= ins_s2_rdy_eff;
          if (HAS_RS3 && ins_meta.uses_rs3) ent_s3_rdy[i] <= ins_s3_rdy_eff;
          ent_aux6_use[i] <= ins_aux6_use_i;
          ent_aux6_tag[i] <= ins_aux6_tag_i;
          ent_cf_use[i]    <= dual_flags_en_i && ins_cf_use_i;
          ent_cf_tag[i]    <= ins_cf_tag_i;
          ent_cf_rdy[i]    <= dual_flags_en_i ? ins0_cf_rdy_eff_c : 1'b1;
          ent_cf_val[i]    <= ins0_cf_val_eff_c;
          ent_spazo_use[i] <= dual_flags_en_i && ins_spazo_use_i;
          ent_spazo_tag[i] <= ins_spazo_tag_i;
          ent_spazo_rdy[i] <= dual_flags_en_i ? ins0_spazo_rdy_eff_c : 1'b1;
          ent_spazo_val[i] <= ins0_spazo_val_eff_c;
        end else if (slot_ins1_wr[i]) begin
          ent_s1_rdy[i]   <= ins1_s1_rdy_eff;
          ent_s2_rdy[i]   <= ins1_s2_rdy_eff;
          if (HAS_RS3 && ins1_meta.uses_rs3) ent_s3_rdy[i] <= ins1_s3_rdy_eff;
          ent_aux6_use[i] <= ins1_aux6_use_i;
          ent_aux6_tag[i] <= ins1_aux6_tag_i;
          ent_cf_use[i]    <= dual_flags_en_i && ins1_cf_use_i;
          ent_cf_tag[i]    <= ins1_cf_tag_i;
          ent_cf_rdy[i]    <= dual_flags_en_i ? ins1_cf_rdy_eff_c : 1'b1;
          ent_cf_val[i]    <= ins1_cf_val_eff_c;
          ent_spazo_use[i] <= dual_flags_en_i && ins1_spazo_use_i;
          ent_spazo_tag[i] <= ins1_spazo_tag_i;
          ent_spazo_rdy[i] <= dual_flags_en_i ? ins1_spazo_rdy_eff_c : 1'b1;
          ent_spazo_val[i] <= ins1_spazo_val_eff_c;
        end else begin
          if (s1_wu_any[i]) ent_s1_rdy[i] <= 1'b1;
          if (s2_wu_any[i]) ent_s2_rdy[i] <= 1'b1;
          if (HAS_RS3 && s3_wu_any[i]) ent_s3_rdy[i] <= 1'b1;
          if (slot_cf_wb_hit_c[i]) begin
            ent_cf_rdy[i] <= 1'b1;
            ent_cf_val[i] <= slot_cf_wb_val_c[i];
          end
          if (slot_spazo_wb_hit_c[i]) begin
            ent_spazo_rdy[i] <= 1'b1;
            ent_spazo_val[i] <= slot_spazo_wb_val_c[i];
          end
        end

        if (rm_mask[i]) begin
          slot_valid[i]   <= 1'b0;
          slot_granted[i] <= 1'b0;
        end else if (slot_ins0_wr[i]) begin
          slot_valid[i]   <= 1'b1;
          slot_granted[i] <= ins_present;
        end else if (slot_ins1_wr[i]) begin
          slot_valid[i]   <= 1'b1;
          slot_granted[i] <= ins1_present;
        end else if (grant_present_mask[i]) begin
          slot_granted[i] <= 1'b1;
        end
      end

      for (int unsigned lane = 0; lane < GRANTS; lane++) begin
        if (pend_valid_q[lane] && kill_mask[pend_idx_q[lane]]) begin
          pend_valid_q[lane] <= 1'b0;
        end else if (grant_valid[lane]) begin
          pend_valid_q[lane] <= !grant_taken[lane];
        end
      end

      occ_cnt <= occ_cnt_next;

      if (ins1_wr) begin
        alloc_ptr <= (alloc_slot1_eff == IDX_W'(DEPTH - 1)) ? {IDX_W{1'b0}}
                                                            : (alloc_slot1_eff + IDX_W'(1));
      end else if (ins_adv) begin
        alloc_ptr <= (alloc_slot == IDX_W'(DEPTH - 1)) ? {IDX_W{1'b0}}
                                                       : (alloc_slot + IDX_W'(1));
      end
      age_ctr <= age_ctr_next;
`ifndef MOSAIC_IQ_MUTANT_NARROW_AGE
      if (base_removed) begin
        base_age_q <= base_age_q + AGE_W'(1);
      end
`endif

      if (ins_fire || ins1_fire) ins_total_q <= ins_total_q + 32'(ins_fire) + 32'(ins1_fire);
      grant_total_q <= grant_total_next;
      if (kill_mask != {DEPTH{1'b0}}) begin
        kill_total_q <= kill_total_q + 32'(kill_only_count);
      end
      if (wu2_valid && !rst && wu2_any_hit) begin
        wu2_matched_q <= wu2_matched_q + 32'd1;
      end
      if (wu_fire) begin
        wu_total_q <= wu_total_q + 32'd1;
        if (wu_any_hit)       wu_matched_q <= wu_matched_q + 32'd1;
        else if (wu_any_dup)  wu_dup_q     <= wu_dup_q     + 32'd1;
        else if (wu_any_seen) wu_stale_q   <= wu_stale_q   + 32'd1;
        else                  wu_miss_q    <= wu_miss_q    + 32'd1;
      end
    end
  end

endmodule : mosaic_iq

`resetall
`default_nettype wire
