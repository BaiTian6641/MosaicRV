// ============================================================================
// mosaic_dispatch_tb -- standalone allocation-affinity consumer for
// mosaic_dispatch.
//
// The core-level fabric cases observe the affinity through grant evidence two
// stages downstream; this wrapper observes it where it is decided. It
// instantiates the real decoder feeding the real dispatch, answers dispatch's
// rename and ROB requests with accepting stubs (a sequential tag base, an
// always-ready ROB, and a source table whose every entry names the unallocated
// initial mapping, so every source folds to a ready constant and the PRF read
// path stays idle), and exposes exactly three observation surfaces to the
// driver:
//
//   * `alloc_seen` -- dispatch's per-lane allocation request (the offered
//     prefix);
//   * `tgt_hint`/`bank_hint` -- the per-lane pre-allocation cluster target and
//     the home-bank hint derived from it, the ports the core wires to rename's
//     I-032 preference;
//   * `o_cls_fire`/`o_cls_lane` and the memory/system equivalents -- the insert
//     port each queued macro actually leaves through, with the allocation lane
//     recovered from the macro's uop id (the stub makes ROB index == lane).
//
// So the driver can hold dispatch to the whole chain -- allocation hint, stored
// affinity, insert routing -- without instantiating a core.
//
// The shared-class macro in these programs is MUL (`is_muldiv`): this profile's
// decoder refuses the F/D encodings, and the FP lane shares the shared-route
// term (`is_muldiv || is_fp`) and has its own core-level fixtures.
//
// Every stub is an *accepting* one: rename accepts every request, the ROB has
// room, every insert port is ready. The one thing this fixture varies is the
// cluster/bank geometry, which comes from the generated mosaic_cfg_pkg, so a
// scratch package with MOSAIC_CLUSTERS=1..4 and MOSAIC_PRF_BANKS=2..4 tests the
// scalable walk and the bank mapping without touching the shipping build.
// ============================================================================
`default_nettype none
`resetall
/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_off MODDUP */
`include "mosaic_id_pkg.svh"
`include "mosaic_pkg.sv"
`include "mosaic_uop_pkg.sv"
/* verilator lint_on MODDUP */

localparam int unsigned TBA_LANES = (mosaic_cfg_pkg::MOSAIC_RENAME_WIDTH <
                                     mosaic_cfg_pkg::MOSAIC_DISPATCH_WIDTH)
                                   ? mosaic_cfg_pkg::MOSAIC_RENAME_WIDTH
                                   : mosaic_cfg_pkg::MOSAIC_DISPATCH_WIDTH;
localparam int unsigned TBA_CLUSTERS = mosaic_cfg_pkg::MOSAIC_CLUSTERS;
localparam int unsigned TBA_BANKS    = mosaic_cfg_pkg::MOSAIC_PRF_BANKS;
localparam int unsigned TBA_TAG_W    = mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W;
localparam int unsigned TBA_ENTRIES  = mosaic_cfg_pkg::MOSAIC_INT_PRF_ENTRIES;
localparam int unsigned TBA_IDX_W    = mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX;
localparam int unsigned TBA_RGEN_W   = mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN;
// The uop id dispatch carries on the insert buses: ROB index, ROB generation,
// and the three-bit intra-macro uop index (dispatch always writes 0 there).
localparam int unsigned TBA_UOP_ID_W = TBA_IDX_W + TBA_RGEN_W + 3;
// The affinity export widths, derived exactly as mosaic_dispatch derives them.
localparam int unsigned TBA_TGT_W  = (TBA_CLUSTERS <= 1) ? 1 : $clog2(TBA_CLUSTERS);
localparam int unsigned TBA_BANK_W = mosaic_cfg_pkg::MOSAIC_PRF_BANK_W;

module mosaic_dispatch_tb (
    input  logic        clk,
    input  logic        rst,

    // The bundle the driver presents this cycle, decoded by the real decoder.
    input  logic        in_valid [0:TBA_LANES-1],
    input  logic [31:0] in_insn [0:TBA_LANES-1],
    input  logic [63:0] in_pc [0:TBA_LANES-1],

    // Elaborated geometry, so the driver never hardcodes a size.
    output logic [31:0] o_lanes, o_clusters, o_banks, o_tgt_w, o_bank_w,

    // The offered allocation prefix and the per-lane affinity exports: one
    // TBA_TGT_W-bit field per lane, then one TBA_BANK_W-bit field per lane.
    output logic        alloc_seen [0:TBA_LANES-1],
    output logic [TBA_LANES*TBA_TGT_W-1:0]  tgt_hint,
    output logic [TBA_LANES*TBA_BANK_W-1:0] bank_hint,

    // Insert traffic. `o_cls_fire[c]` is cluster c taking a macro this cycle,
    // `o_cls_lane` packs 2*(lane+1) per cluster, and the memory/system slots
    // carry their macro's lane the same way (lane 0 always: those routes are
    // serial, and the stub's ROB index == lane identity makes the lane legible
    // in the uop id).
    output logic [3:0]  o_cls_fire,
    output logic [7:0]  o_cls_lane,
    output logic        o_mem_fire, o_sys_fire
);

  // ------------------------------------------------------------------ decode
  mosaic_pkg::decode_ctl_t dec_ctl [0:TBA_LANES-1];
  for (genvar k = 0; k < TBA_LANES; k++) begin : g_dec
    mosaic_decoder u_dec (
        .insn_raw(in_insn[k]),
        .insn16  (1'b0),
        .ctl     (dec_ctl[k])
    );
  end

  // --------------------------------------------------- accepting rename stub
  logic alloc_req [0:TBA_LANES-1];
  logic [4:0] alloc_rd [0:TBA_LANES-1];
  logic alloc_is_fp [0:TBA_LANES-1];
  logic [TBA_TAG_W-1:0] alloc_new_tag [0:TBA_LANES-1];
  logic [TBA_TAG_W-1:0] alloc_new_gen [0:TBA_LANES-1];
  logic alloc_is_x0 [0:TBA_LANES-1];
  logic alloc_new_valid [0:TBA_LANES-1];

  // The tag base advances once per requested lane. Nothing in this fixture
  // reads a written tag back, so the numbers only have to be in range.
  logic [TBA_TAG_W-1:0] ren_tag_base;
  always_ff @(posedge clk) begin
    if (rst) begin
      ren_tag_base <= '0;
    end else begin
      for (int unsigned k = 0; k < TBA_LANES; k++) begin
        if (alloc_req[k]) ren_tag_base <= ren_tag_base + TBA_TAG_W'(1);
      end
    end
  end

  always_comb begin
    for (int unsigned k = 0; k < TBA_LANES; k++) begin
      alloc_seen[k] = alloc_req[k];
      alloc_new_tag[k] = TBA_TAG_W'(ren_tag_base + 32'(k));
      alloc_new_gen[k] = '0;
    end
  end

  // ------------------------------------------------------- accepting ROB stub
  logic rob_alloc_valid [0:TBA_LANES-1];
  logic rob_alloc_ok [0:TBA_LANES-1];
  logic rob_alloc_refused [0:TBA_LANES-1];
  logic [TBA_IDX_W-1:0] rob_alloc_index [0:TBA_LANES-1];
  logic [TBA_RGEN_W-1:0] rob_alloc_gen [0:TBA_LANES-1];
  always_comb begin
    for (int unsigned k = 0; k < TBA_LANES; k++) begin
      rob_alloc_ok[k] = rob_alloc_valid[k];
      rob_alloc_refused[k] = 1'b0;
      // ROB index == lane, so an insert's uop id names the allocation lane.
      rob_alloc_index[k] = TBA_IDX_W'(k);
      rob_alloc_gen[k] = '0;
    end
  end

  // --------------------------------------------------------- source stubs
  // The stub answers exactly as rename answers: x0 for integer register 0,
  // and -- because `gen_valid` is clear everywhere -- every other source names
  // the unallocated initial mapping, which dispatch folds into a ready
  // constant. No PRF read is ever issued; the responses below are never
  // sampled.
  logic [4:0] rs_addr [0:3*TBA_LANES-1];
  logic rs_is_fp [0:3*TBA_LANES-1];
  logic rs_is_x0 [0:3*TBA_LANES-1];
  logic rs_bypass [0:3*TBA_LANES-1];
  logic [TBA_TAG_W-1:0] rs_tag [0:3*TBA_LANES-1];
  logic [TBA_TAG_W-1:0] rs_gen [0:3*TBA_LANES-1];
  logic [TBA_ENTRIES-1:0] gen_valid;
  assign gen_valid = '0;
  always_comb begin
    for (int unsigned s = 0; s < 3*TBA_LANES; s++) begin
      rs_is_x0[s] = (rs_addr[s] == 5'd0) && !rs_is_fp[s];
      rs_bypass[s] = 1'b0;
      rs_tag[s] = '0;
      rs_gen[s] = '0;
    end
  end
  logic [2:0] rq_valid, rq_written;
  assign rq_written = rq_valid;

  // ------------------------------------------------------------ the DUT
  logic c_ins_valid [0:TBA_CLUSTERS-1];
  logic c_ins_ready [0:TBA_CLUSTERS-1];
  logic [TBA_UOP_ID_W-1:0] c_ins_uop [0:TBA_CLUSTERS-1];
  logic mem_ins_valid, sys_ins_valid;
  logic [TBA_UOP_ID_W-1:0] mem_ins_id, sys_ins_id;
  logic [TBA_TGT_W-1:0] tgt_hint_w [0:TBA_LANES-1];
  logic [TBA_BANK_W-1:0] bank_hint_w [0:TBA_LANES-1];

  /* verilator lint_off PINCONNECTEMPTY */
  mosaic_dispatch #(.LANES(TBA_LANES)) u_disp (
      .clk              (clk),
      .rst              (rst),
      .fab_dyn          (1'b0),
      .fab_sched_mode   (2'b00),
      .lt_steer_en_i    (1'b0),
      .lt_steer_cluster_i('0),
      .rc_rd_hit_i      (1'b0),
      .rc_rd_data_i     (64'd0),
      .fast_disp_en_i   (1'b0),
      .fast_bpu_en_i    (1'b0),
      .wu0_valid_i      (1'b0),
      .wu0_tag_i        ('0),
      .wu0_gen_i        ('0),
      .wu0_val_i        (64'd0),
      .wu1_valid_i      (1'b0),
      .wu1_tag_i        ('0),
      .wu1_gen_i        ('0),
      .wu1_val_i        (64'd0),
      .dec_valid        (in_valid),
      .dec_ctl          (dec_ctl),
      .dec_pc           (in_pc),
      .dec_len          ('{default:3'd4}),
      .dec_bits         (in_insn),
      .rename_free_count((TBA_TAG_W+1)'(TBA_ENTRIES)),
      .rename_journal_free_count($clog2(mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES+1)'(
          mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES)),
      .alloc_req        (alloc_req),
      .alloc_rd         (alloc_rd),
      .alloc_is_fp      (alloc_is_fp),
      .alloc_accepted   (alloc_req),
      .alloc_exhausted  (),
      .alloc_squashed   (),
      .alloc_is_x0      (alloc_is_x0),
      .alloc_new_valid  (alloc_new_valid),
      .alloc_new_tag    (alloc_new_tag),
      .alloc_new_gen    (alloc_new_gen),
      .rs_addr          (rs_addr),
      .rs_is_fp         (rs_is_fp),
      .rs_is_x0         (rs_is_x0),
      .rs_bypass        (rs_bypass),
      .rs_tag           (rs_tag),
      .rs_gen           (rs_gen),
      .gen_valid        (gen_valid),
      .rob_free_count   ($clog2(mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES+1)'(
          mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES)),
      .rob_alloc_valid  (rob_alloc_valid),
      .rob_alloc_tag    (),
      .rob_alloc_pc     (),
      .rob_alloc_num_uops(),
      .rob_alloc_exc    (),
      .rob_alloc_open   (),
      .rob_alloc_ok     (rob_alloc_ok),
      .rob_alloc_refused(rob_alloc_refused),
      .rob_alloc_index  (rob_alloc_index),
      .rob_alloc_gen    (rob_alloc_gen),
      .desc_wr_valid    (),
      .desc_wr_index    (),
      .desc_wr_tag      (),
      .desc_wr_gen      (),
      .desc_wr_rd       (),
      .desc_wr_reg_we   (),
      .desc_wr_is_store (),
      .desc_wr_len      (),
      .desc_wr_insn     (),
      .rq_valid         (rq_valid),
      .rq_tag           (),
      .rq_gen           (),
      .rq_written       (rq_written),
      .rqx_valid_o      (),
      .rqx_tag_o        (),
      .rqx_gen_o        (),
      .prf_rd_valid     (),
      .prf_rd_tag       (),
      .prf_rd_gen       (),
      .prf_rd2_valid    (),
      .prf_rd2_tag      (),
      .prf_rd2_gen      (),
      .prf_rsp_valid    ('0),
      .prf_rsp_gen_mismatch('0),
      .prf_rsp_never_written('0),
      .prf_rsp_data     ('0),
      .mem_ins_valid    (mem_ins_valid),
      .mem_ins_ready    (1'b1),
      .mem_ins_is_store (),
      .mem_ins_is_fp    (),
      .mem_ins_id       (mem_ins_id),
      .mem_ins_base     (),
      .mem_ins_imm      (),
      .mem_ins_size     (),
      .mem_ins_signed   (),
      .mem_ins_is_amo   (),
      .mem_ins_amo_op   (),
      .mem_ins_amo_aq   (),
      .mem_ins_amo_rl   (),
      .mem_ins_is_lr    (),
      .mem_ins_is_sc    (),
      .mem_ins_data     (),
      .mem_ins_dst_tag  (),
      .mem_ins_dst_gen  (),
      .mem_ins_dst_x0   (),
      .mem_ins_data_valid_o(),
      .mem_ins_data_tag_o  (),
      .mem_ins_data_gen_o  (),
      .mem_ins_st_wb_val_o (),
      .mem_ins_br_valid_o  (),
      .mem_ins_br_taken_o  (),
      .mem_ins_aux_wb_valid_o(),
      .mem_ins_aux_wb_tag_o(),
      .mem_ins_aux_wb_gen_o(),
      .mem_ins_aux_wb_val_o(),
      .mem_ins2_valid      (),
      .mem_ins2_is_store   (),
      .mem_ins2_is_fp      (),
      .mem_ins2_id         (),
      .mem_ins2_base       (),
      .mem_ins2_imm        (),
      .mem_ins2_size       (),
      .mem_ins2_signed     (),
      .mem_ins2_data       (),
      .mem_ins2_dst_tag    (),
      .mem_ins2_dst_gen    (),
      .mem_ins2_dst_x0     (),
      .mem_ins2_data_valid_o(),
      .mem_ins2_data_tag_o (),
      .mem_ins2_data_gen_o (),
      .mem_ins2_st_wb_val_o(),
      .mem_ins2_br_valid_o (),
      .mem_ins2_br_taken_o (),
      .sys_ins_valid    (sys_ins_valid),
      .sys_ins_ready    (1'b1),
      .sys_ins_id       (sys_ins_id),
      .sys_ins_csr_addr (),
      .sys_ins_csr_op   (),
      .sys_ins_csr_reads(),
      .sys_ins_csr_writes(),
      .sys_ins_is_ecall (),
      .sys_ins_is_ebreak(),
      .sys_ins_is_mret  (),
      .sys_ins_is_sret  (),
      .sys_ins_is_wfi   (),
      .sys_ins_is_fetch_fault(),
      .sys_ins_fetch_cause(),
      .sys_ins_is_fence (),
      .sys_ins_is_fence_i(),
      .sys_ins_is_sfence_vma(),
      .sys_ins_sfence_has_va(),
      .sys_ins_sfence_has_asid(),
      .sys_ins_is_sinval_vma(),
      .sys_ins_is_sfence_w_inval(),
      .sys_ins_is_sfence_inval_ir(),
      .sys_ins_is_hfence_vvma(),
      .sys_ins_is_hfence_gvma(),
      .sys_ins_is_vec   (),
      .sys_ins_vec      (),
      .sys_ins_src1_val (),
      .sys_ins_src2_val (),
      .sys_ins_dst_tag  (),
      .sys_ins_dst_gen  (),
      .sys_ins_dst_x0   (),
      .c_ins_valid      (c_ins_valid),
      .c_ins_ready      (c_ins_ready),
      .c_ins_uop        (c_ins_uop),
      .c_ins_meta       (),
      .c_ins_imm        (),
      .c_ins_src1_tag   (),
      .c_ins_src1_gen   (),
      .c_ins_src1_ready (),
      .c_ins_src1_val   (),
      .c_ins_src2_tag   (),
      .c_ins_src2_gen   (),
      .c_ins_src2_ready (),
      .c_ins_src2_val   (),
      .c_ins_src3_tag   (),
      .c_ins_src3_gen   (),
      .c_ins_src3_ready (),
      .c_ins_src3_val   (),
      .c_ins_dst_tag    (),
      .c_ins_dst_gen    (),
      .c_ins1_valid     (),
      .c_ins1_uop       (),
      .c_ins1_meta      (),
      .c_ins1_imm       (),
      .c_ins1_src1_tag  (),
      .c_ins1_src1_gen  (),
      .c_ins1_src1_ready(),
      .c_ins1_src1_val  (),
      .c_ins1_src2_tag  (),
      .c_ins1_src2_gen  (),
      .c_ins1_src2_ready(),
      .c_ins1_src2_val  (),
      .c_ins1_src3_tag  (),
      .c_ins1_src3_gen  (),
      .c_ins1_src3_ready(),
      .c_ins1_src3_val  (),
      .c_ins1_dst_tag   (),
      .c_ins1_dst_gen   (),
      .c_count_i        ('{default:'0}),
      .o_alloc_target_cluster(),
      .o_alloc_bias_bank(),
      .recovering       (1'b0),
      .barrier          (1'b0),
      .vec_block_i      (1'b0),
      .branch_in_flight (1'b0),
      .o_pop_count      (),
      .o_alloc_ctr      (),
      .o_alloc_lane_ctr (),
      .o_group_ctr      (),
      .o_insert_group_ctr(),
      .o_occ_sum        (),
      .o_group_offer_ctr(),
      .o_prefix_eligible_ctr(),
      .o_ins_ctr        (),
      .o_illegal_ctr    (),
      .o_exhausted_ctr  (),
      .o_squashed_ctr   (),
      .o_stall_ctr      (),
      .o_src_read_ctr   (),
      .o_src_conflict_ctr(),
      .o_src_bad_ctr    (),
      .o_rob_full_ctr   (),
      .o_queue_stall_ctr(),
      .o_queue_cnt      (),
      .o_queue_full     (),
      .o_qmap_ptr_valid (),
      .o_qmap_ptr_pc    (),
      .o_qmap_ptr_va    (),
      .o_qmap_ptr_size  (),
      .o_qmap_rdy_valid (),
      .o_qmap_rdy_pc    (),
      .o_qmap_rdy_va    (),
      .o_qmap_rdy_size  (),
      .o_fab_unit_issues(),
      .o_fab_reason_ctr (),
      .o_fab_grant_ctr  (),
      .o_fab_stall_ctr  (),
      .o_fab_reject_ctr (),
      .o_fab_units      (),
      .o_fab_classes    (),
      .o_fab_age_w      (),
      .o_fab_occ_w      (),
      .o_fab_unit_w     (),
      .o_fab_reconfig_ctr(),
      .o_head_valid     (),
      .o_head_pc        (),
      .o_head_class     (),
      .o_head_age       (),
      .o_head_s1_v      (),
      .o_head_s1_tag    (),
      .o_head_s1_gen    (),
      .o_head_s2_v      (),
      .o_head_s2_tag    (),
      .o_head_s2_gen    (),
      .o_head_fire      (),
      .o_rc_q_valid     (),
      .o_rc_q_tag       (),
      .o_rc_q_gen       (),
      .o_rc_q_slot      ()
  );
  /* verilator lint_on PINCONNECTEMPTY */

  // The per-lane affinity exports, read back hierarchically (the wrapper is
  // this module's own consumer: reading an output port of a child instance
  // from the parent is plain structural observation).
  for (genvar k = 0; k < TBA_LANES; k++) begin : g_hint
    assign tgt_hint_w[k] = u_disp.o_alloc_target_cluster[k];
    assign bank_hint_w[k] = u_disp.o_alloc_bias_bank[k];
    assign tgt_hint[k*TBA_TGT_W +: TBA_TGT_W] = tgt_hint_w[k];
    assign bank_hint[k*TBA_BANK_W +: TBA_BANK_W] = bank_hint_w[k];
  end

  // Every insert port is always ready, so a fire is a valid.
  always_comb begin
    for (int unsigned c = 0; c < TBA_CLUSTERS; c++) c_ins_ready[c] = 1'b1;
  end

  // ---------------------------------------------------------- observation
  always_comb begin
    o_cls_fire = '0;
    o_cls_lane = '0;
    for (int unsigned c = 0; c < TBA_CLUSTERS; c++) begin
      o_cls_fire[c] = c_ins_valid[c];
      o_cls_lane[2*c +: 2] = 2'(c_ins_uop[c][TBA_UOP_ID_W-1 -: TBA_IDX_W]);
    end
    o_mem_fire = mem_ins_valid;
    o_sys_fire = sys_ins_valid;
  end

  assign o_lanes = 32'(TBA_LANES);
  assign o_clusters = 32'(TBA_CLUSTERS);
  assign o_banks = 32'(TBA_BANKS);
  assign o_tgt_w = 32'(TBA_TGT_W);
  assign o_bank_w = 32'(TBA_BANK_W);

endmodule
`resetall
`default_nettype wire
