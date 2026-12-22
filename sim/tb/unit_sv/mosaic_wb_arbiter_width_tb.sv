// Arity matrix for the completion path (work package I-026): four instances of
// the wb pair -- mosaic_wb_arbiter + mosaic_prf, glued exactly as the registered
// case's wrapper glues them -- with completion-source arities 3..6, i.e. the
// cluster counts 1..4 under the core mapping (sources = MOSAIC_CLUSTERS + 2).
//
// The instances are real elaborations, not padded copies of one arity: each
// receives exactly its own `SOURCES` from the wrapper parameter, so the ready
// table, the holding slots, the selection width and the counters are built at
// that instance's own arity. The per-source transport is a fixed
// [instance][source] array whose source bound (6) is the largest arity in the
// matrix; sources past an instance's own arity are the driver's pad lanes --
// driven idle, and their `wb_ready` is tied low so a driver error cannot read a
// grant for a source the instance does not have.
//
// Everything that does not scale with SOURCES -- the rename/ROB answers, the
// three-slot ready-table query, the register file's four banks, the retire
// stash -- is a per-instance array with the same shape as the registered case,
// and the geometry outputs are the shared package constants, exported once, so
// the driver cannot silently assume a different profile than the DUTs read.
`default_nettype none
`resetall
/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */

module mosaic_wb_arbiter_width_tb #(
    parameter int unsigned RET_LANES = mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH
) (
    input  logic        clk,
    input  logic        rst,

    // ================================================================ producers
    // [arity slot 0..3][source 0..5]; slot a carries SOURCES = a + 3.
    input  logic        wb_valid_i       [0:3][0:5],
    input  logic [31:0] wb_rob_index_i   [0:3][0:5],
    input  logic [31:0] wb_rob_gen_i     [0:3][0:5],
    input  logic [31:0] wb_uop_index_i   [0:3][0:5],
    input  logic [31:0] wb_tag_i         [0:3][0:5],
    input  logic [31:0] wb_gen_i         [0:3][0:5],
    input  logic        wb_x0_i          [0:3][0:5],
    input  logic        wb_value_valid_i [0:3][0:5],
    input  logic [63:0] wb_value_i       [0:3][0:5],
    input  logic        wb_exc_valid_i   [0:3][0:5],
    input  logic        wb_is_store_i    [0:3][0:5],
    input  logic        wb_is_load_i     [0:3][0:5],
    output logic        wb_ready_o       [0:3][0:5],

    // ----------------------------------------------------- rename writeback
    input  logic        ren_wb_accepted_i  [0:3],
    input  logic        ren_wb_stale_i     [0:3],
    input  logic        ren_wb_duplicate_i [0:3],

    // ------------------------------------------------------- ROB completion
    input  logic        rob_cmp_accepted_i  [0:3],
    input  logic        rob_cmp_duplicate_i [0:3],
    input  logic        rob_cmp_stale_i     [0:3],
    input  logic        rob_cmp_bad_uop_i   [0:3],

    // ------------------------------------------------------- ready-table query
    input  logic [2:0]  q_valid_i [0:3],
    input  logic [31:0] q_tag0_i [0:3],
    input  logic [31:0] q_tag1_i [0:3],
    input  logic [31:0] q_tag2_i [0:3],
    input  logic [31:0] q_gen0_i [0:3],
    input  logic [31:0] q_gen1_i [0:3],
    input  logic [31:0] q_gen2_i [0:3],
    output logic [2:0]  q_written_o [0:3],

    // ------------------------------------------------- durable value stash (read)
    input  logic [31:0] stash_rd_i    [0:3][0:RET_LANES-1],
    output logic        stash_valid_o [0:3][0:RET_LANES-1],
    output logic [63:0] stash_value_o [0:3][0:RET_LANES-1],

    // --------------------------------------------------- register-file read ports
    input  logic [3:0]  prf_rd_valid_i [0:3],
    input  logic [31:0] prf_rd_tag0_i [0:3],
    input  logic [31:0] prf_rd_tag1_i [0:3],
    input  logic [31:0] prf_rd_tag2_i [0:3],
    input  logic [31:0] prf_rd_tag3_i [0:3],
    input  logic [31:0] prf_rd_gen0_i [0:3],
    input  logic [31:0] prf_rd_gen1_i [0:3],
    input  logic [31:0] prf_rd_gen2_i [0:3],
    input  logic [31:0] prf_rd_gen3_i [0:3],

    // ================================================================ observe
    output logic        prf_wr_en0_o [0:3],
    output logic        prf_wr_en1_o [0:3],
    output logic        prf_wr_en2_o [0:3],
    output logic        prf_wr_en3_o [0:3],
    output logic        prf_wr_gen_valid0_o [0:3],
    output logic        prf_wr_gen_valid1_o [0:3],
    output logic        prf_wr_gen_valid2_o [0:3],
    output logic        prf_wr_gen_valid3_o [0:3],
    output logic [31:0] prf_wr_tag0_o [0:3],
    output logic [31:0] prf_wr_tag1_o [0:3],
    output logic [31:0] prf_wr_tag2_o [0:3],
    output logic [31:0] prf_wr_tag3_o [0:3],
    output logic [31:0] prf_wr_gen0_o [0:3],
    output logic [31:0] prf_wr_gen1_o [0:3],
    output logic [31:0] prf_wr_gen2_o [0:3],
    output logic [31:0] prf_wr_gen3_o [0:3],
    output logic [63:0] prf_wr_data0_o [0:3],
    output logic [63:0] prf_wr_data1_o [0:3],
    output logic [63:0] prf_wr_data2_o [0:3],
    output logic [63:0] prf_wr_data3_o [0:3],

    output logic        ren_wb_valid_o [0:3],
    output logic [31:0] ren_wb_tag_o [0:3],
    output logic [31:0] ren_wb_gen_o [0:3],

    output logic        rob_cmp_valid_o [0:3],
    output logic [31:0] rob_cmp_index_o [0:3],
    output logic [31:0] rob_cmp_gen_o [0:3],
    output logic [31:0] rob_cmp_uop_o [0:3],
    output logic        rob_cmp_exc_o [0:3],

    output logic        wu_valid_o [0:3],
    output logic [31:0] wu_tag_o [0:3],
    output logic [31:0] wu_gen_o [0:3],
    output logic [63:0] wu_val_o [0:3],

    output logic [31:0] o_wr_ctr_o [0:3],
    output logic [31:0] o_wake_ctr_o [0:3],
    output logic [31:0] o_stale_ctr_o [0:3],
    output logic [31:0] o_dup_ctr_o [0:3],
    output logic [31:0] o_rob_stale_ctr_o [0:3],
    output logic [31:0] o_rob_dup_ctr_o [0:3],
    output logic [31:0] o_rob_ok_ctr_o [0:3],
    output logic [31:0] o_collision_ctr_o [0:3],
    output logic [31:0] o_drop_ctr_o [0:3],
    output logic [31:0] o_pub_ctr_o [0:3],
    output logic [31:0] o_wide_gen_ctr_o [0:3],
    output logic [31:0] o_rob_bad_ctr_o [0:3],
    output logic [31:0] o_store_ctr_o [0:3],
    output logic [31:0] o_load_ctr_o [0:3],

    output logic        o_pub_valid_o [0:3],
    output logic [31:0] o_pub_index_o [0:3],
    output logic [31:0] o_pub_gen_o [0:3],
    output logic [63:0] o_pub_value_o [0:3],

    // ------------------------------------------------- register-file read side
    output logic [3:0]  prf_rd_ready_o [0:3],
    output logic [3:0]  prf_rsp_valid_o [0:3],
    output logic [31:0] prf_rsp_tag0_o [0:3],
    output logic [31:0] prf_rsp_tag1_o [0:3],
    output logic [31:0] prf_rsp_tag2_o [0:3],
    output logic [31:0] prf_rsp_tag3_o [0:3],
    output logic [31:0] prf_rsp_gen0_o [0:3],
    output logic [31:0] prf_rsp_gen1_o [0:3],
    output logic [31:0] prf_rsp_gen2_o [0:3],
    output logic [31:0] prf_rsp_gen3_o [0:3],
    output logic [63:0] prf_rsp_data0_o [0:3],
    output logic [63:0] prf_rsp_data1_o [0:3],
    output logic [63:0] prf_rsp_data2_o [0:3],
    output logic [63:0] prf_rsp_data3_o [0:3],
    output logic [3:0]  prf_rsp_gen_mismatch_o [0:3],
    output logic [3:0]  prf_rsp_never_written_o [0:3],

    output logic [31:0] prf_o_wr_ctr_o [0:3],
    output logic [31:0] prf_o_rd_ctr_o [0:3],
    output logic [31:0] prf_o_conflict_ctr_o [0:3],
    output logic [31:0] prf_o_mismatch_ctr_o [0:3],
    output logic [31:0] prf_o_invalid_ctr_o [0:3],
    output logic        prf_o_busy_o [0:3],

    // ---------------------------------------------------------------- geometry
    // Identical across the instances (they read the same generated packages);
    // exported once from slot 0's own constants.
    output logic [31:0] o_banks_o,
    output logic [31:0] o_prf_entries_o,
    output logic [31:0] o_prf_tag_w_o,
    output logic [31:0] o_prf_gen_w_o,
    output logic [31:0] o_igen_w_o,
    output logic [31:0] o_xlen_o,
    output logic [31:0] o_rob_entries_o,
    output logic [31:0] o_rob_index_w_o,
    output logic [31:0] o_rob_gen_w_o,
    output logic [31:0] o_uop_w_o,
    // The arity each slot elaborated, so the driver cannot silently assume a
    // different one than it drives.
    output logic [31:0] o_sources_o [0:3]
);

  localparam int unsigned kMaxSources = 6;  // the largest arity in the matrix

  for (genvar a = 0; a < 4; a++) begin : g_arity
    localparam int unsigned SOURCES_A = 3 + a;

    // Shared geometry is published once below; per-instance geometry outputs
    // are intentionally unused, while source arity comes from the real pair.
    /* verilator lint_off PINCONNECTEMPTY */
    mosaic_wb_arbiter_tb #(
        .RET_LANES(RET_LANES),
        .SOURCES  (SOURCES_A)
    ) u_pair (
        .clk                 (clk),
        .rst                 (rst),

        .wb_valid_i          (wb_valid_i[a][0:SOURCES_A-1]),
        .wb_rob_index_i      (wb_rob_index_i[a][0:SOURCES_A-1]),
        .wb_rob_gen_i        (wb_rob_gen_i[a][0:SOURCES_A-1]),
        .wb_uop_index_i      (wb_uop_index_i[a][0:SOURCES_A-1]),
        .wb_tag_i            (wb_tag_i[a][0:SOURCES_A-1]),
        .wb_gen_i            (wb_gen_i[a][0:SOURCES_A-1]),
        .wb_x0_i             (wb_x0_i[a][0:SOURCES_A-1]),
        .wb_value_valid_i    (wb_value_valid_i[a][0:SOURCES_A-1]),
        .wb_value_i          (wb_value_i[a][0:SOURCES_A-1]),
        .wb_exc_valid_i      (wb_exc_valid_i[a][0:SOURCES_A-1]),
        .wb_is_store_i       (wb_is_store_i[a][0:SOURCES_A-1]),
        .wb_is_load_i        (wb_is_load_i[a][0:SOURCES_A-1]),
        .wb_ready_o          (wb_ready_o[a][0:SOURCES_A-1]),

        .ren_wb_accepted_i   (ren_wb_accepted_i[a]),
        .ren_wb_stale_i      (ren_wb_stale_i[a]),
        .ren_wb_duplicate_i  (ren_wb_duplicate_i[a]),

        .rob_cmp_accepted_i  (rob_cmp_accepted_i[a]),
        .rob_cmp_duplicate_i (rob_cmp_duplicate_i[a]),
        .rob_cmp_stale_i     (rob_cmp_stale_i[a]),
        .rob_cmp_bad_uop_i   (rob_cmp_bad_uop_i[a]),

        .q_valid_i           (q_valid_i[a]),
        .q_tag0_i            (q_tag0_i[a]),
        .q_tag1_i            (q_tag1_i[a]),
        .q_tag2_i            (q_tag2_i[a]),
        .q_gen0_i            (q_gen0_i[a]),
        .q_gen1_i            (q_gen1_i[a]),
        .q_gen2_i            (q_gen2_i[a]),
        .q_written_o         (q_written_o[a]),

        .stash_rd_i          (stash_rd_i[a]),
        .stash_valid_o       (stash_valid_o[a]),
        .stash_value_o       (stash_value_o[a]),

        .prf_rd_valid_i      (prf_rd_valid_i[a]),
        .prf_rd_tag0_i       (prf_rd_tag0_i[a]),
        .prf_rd_tag1_i       (prf_rd_tag1_i[a]),
        .prf_rd_tag2_i       (prf_rd_tag2_i[a]),
        .prf_rd_tag3_i       (prf_rd_tag3_i[a]),
        .prf_rd_gen0_i       (prf_rd_gen0_i[a]),
        .prf_rd_gen1_i       (prf_rd_gen1_i[a]),
        .prf_rd_gen2_i       (prf_rd_gen2_i[a]),
        .prf_rd_gen3_i       (prf_rd_gen3_i[a]),

        .prf_wr_en0_o        (prf_wr_en0_o[a]),
        .prf_wr_en1_o        (prf_wr_en1_o[a]),
        .prf_wr_en2_o        (prf_wr_en2_o[a]),
        .prf_wr_en3_o        (prf_wr_en3_o[a]),
        .prf_wr_gen_valid0_o (prf_wr_gen_valid0_o[a]),
        .prf_wr_gen_valid1_o (prf_wr_gen_valid1_o[a]),
        .prf_wr_gen_valid2_o (prf_wr_gen_valid2_o[a]),
        .prf_wr_gen_valid3_o (prf_wr_gen_valid3_o[a]),
        .prf_wr_tag0_o       (prf_wr_tag0_o[a]),
        .prf_wr_tag1_o       (prf_wr_tag1_o[a]),
        .prf_wr_tag2_o       (prf_wr_tag2_o[a]),
        .prf_wr_tag3_o       (prf_wr_tag3_o[a]),
        .prf_wr_gen0_o       (prf_wr_gen0_o[a]),
        .prf_wr_gen1_o       (prf_wr_gen1_o[a]),
        .prf_wr_gen2_o       (prf_wr_gen2_o[a]),
        .prf_wr_gen3_o       (prf_wr_gen3_o[a]),
        .prf_wr_data0_o      (prf_wr_data0_o[a]),
        .prf_wr_data1_o      (prf_wr_data1_o[a]),
        .prf_wr_data2_o      (prf_wr_data2_o[a]),
        .prf_wr_data3_o      (prf_wr_data3_o[a]),

        .ren_wb_valid_o      (ren_wb_valid_o[a]),
        .ren_wb_tag_o        (ren_wb_tag_o[a]),
        .ren_wb_gen_o        (ren_wb_gen_o[a]),

        .rob_cmp_valid_o     (rob_cmp_valid_o[a]),
        .rob_cmp_index_o     (rob_cmp_index_o[a]),
        .rob_cmp_gen_o       (rob_cmp_gen_o[a]),
        .rob_cmp_uop_o       (rob_cmp_uop_o[a]),
        .rob_cmp_exc_o       (rob_cmp_exc_o[a]),

        .wu_valid_o          (wu_valid_o[a]),
        .wu_tag_o            (wu_tag_o[a]),
        .wu_gen_o            (wu_gen_o[a]),
        .wu_val_o            (wu_val_o[a]),

        .o_wr_ctr_o          (o_wr_ctr_o[a]),
        .o_wake_ctr_o        (o_wake_ctr_o[a]),
        .o_stale_ctr_o       (o_stale_ctr_o[a]),
        .o_dup_ctr_o         (o_dup_ctr_o[a]),
        .o_rob_stale_ctr_o   (o_rob_stale_ctr_o[a]),
        .o_rob_dup_ctr_o     (o_rob_dup_ctr_o[a]),
        .o_rob_ok_ctr_o      (o_rob_ok_ctr_o[a]),
        .o_collision_ctr_o   (o_collision_ctr_o[a]),
        .o_drop_ctr_o        (o_drop_ctr_o[a]),
        .o_pub_ctr_o         (o_pub_ctr_o[a]),
        .o_wide_gen_ctr_o    (o_wide_gen_ctr_o[a]),
        .o_rob_bad_ctr_o     (o_rob_bad_ctr_o[a]),
        .o_store_ctr_o       (o_store_ctr_o[a]),
        .o_load_ctr_o        (o_load_ctr_o[a]),

        .o_pub_valid_o       (o_pub_valid_o[a]),
        .o_pub_index_o       (o_pub_index_o[a]),
        .o_pub_gen_o         (o_pub_gen_o[a]),
        .o_pub_value_o       (o_pub_value_o[a]),

        .prf_rd_ready_o          (prf_rd_ready_o[a]),
        .prf_rsp_valid_o         (prf_rsp_valid_o[a]),
        .prf_rsp_tag0_o          (prf_rsp_tag0_o[a]),
        .prf_rsp_tag1_o          (prf_rsp_tag1_o[a]),
        .prf_rsp_tag2_o          (prf_rsp_tag2_o[a]),
        .prf_rsp_tag3_o          (prf_rsp_tag3_o[a]),
        .prf_rsp_gen0_o          (prf_rsp_gen0_o[a]),
        .prf_rsp_gen1_o          (prf_rsp_gen1_o[a]),
        .prf_rsp_gen2_o          (prf_rsp_gen2_o[a]),
        .prf_rsp_gen3_o          (prf_rsp_gen3_o[a]),
        .prf_rsp_data0_o         (prf_rsp_data0_o[a]),
        .prf_rsp_data1_o         (prf_rsp_data1_o[a]),
        .prf_rsp_data2_o         (prf_rsp_data2_o[a]),
        .prf_rsp_data3_o         (prf_rsp_data3_o[a]),
        .prf_rsp_gen_mismatch_o  (prf_rsp_gen_mismatch_o[a]),
        .prf_rsp_never_written_o (prf_rsp_never_written_o[a]),

        .prf_o_wr_ctr_o       (prf_o_wr_ctr_o[a]),
        .prf_o_rd_ctr_o       (prf_o_rd_ctr_o[a]),
        .prf_o_conflict_ctr_o (prf_o_conflict_ctr_o[a]),
        .prf_o_mismatch_ctr_o (prf_o_mismatch_ctr_o[a]),
        .prf_o_invalid_ctr_o  (prf_o_invalid_ctr_o[a]),
        .prf_o_busy_o         (prf_o_busy_o[a]),

        .o_sources_o          (o_sources_o[a]),
        .o_banks_o            (),
        .o_prf_entries_o      (),
        .o_prf_tag_w_o        (),
        .o_prf_gen_w_o        (),
        .o_igen_w_o           (),
        .o_xlen_o             (),
        .o_rob_entries_o      (),
        .o_rob_index_w_o      (),
        .o_rob_gen_w_o        (),
        .o_uop_w_o            ()
    );
    /* verilator lint_on PINCONNECTEMPTY */

    // Pad lanes: sources past this instance's own arity are driven idle and
    // their ready is tied low, so no driver can read a grant for a source the
    // instance does not have.
    for (genvar s = SOURCES_A; s < kMaxSources; s++) begin : g_pad
      assign wb_ready_o[a][s] = 1'b0;
    end
  end

  assign o_banks_o       = 32'(mosaic_cfg_pkg::MOSAIC_PRF_BANKS);
  assign o_prf_entries_o = 32'(mosaic_cfg_pkg::MOSAIC_INT_PRF_ENTRIES);
  assign o_prf_tag_w_o   = 32'(mosaic_id_pkg::MOSAIC_ID_W_PRF_TAG);
  assign o_prf_gen_w_o   = 32'(mosaic_id_pkg::MOSAIC_ID_W_PRF_GEN);
  assign o_igen_w_o      = 32'(mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W);
  assign o_xlen_o        = 32'(mosaic_cfg_pkg::MOSAIC_XLEN);
  assign o_rob_entries_o = 32'(mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES);
  assign o_rob_index_w_o = 32'(mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX);
  assign o_rob_gen_w_o   = 32'(mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN);
  assign o_uop_w_o       = 32'(mosaic_id_pkg::MOSAIC_ID_W_UOP_INDEX);

endmodule : mosaic_wb_arbiter_width_tb

`resetall
`default_nettype wire
