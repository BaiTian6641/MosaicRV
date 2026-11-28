// Four real rename instances, allocation widths 1..4 and independent commit
// widths 4..1. Padded observation arrays are only the driver transport; each
// instance receives exactly its own allocation/source/commit port shape.
`default_nettype none
`resetall
/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off MODDUP */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on MODDUP */
/* verilator lint_on UNUSEDPARAM */
localparam int unsigned TBN_ENTRIES = mosaic_cfg_pkg::MOSAIC_INT_PRF_ENTRIES;
localparam int unsigned TBN_TAG_W = mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W;
localparam int unsigned TBN_GEN_W = TBN_TAG_W;
localparam int unsigned TBN_ARCH = mosaic_cfg_pkg::MOSAIC_ARCH_INT_REGS;
localparam int unsigned TBN_ROB = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES;
localparam int unsigned TBN_JLEN_W = $clog2(TBN_ROB+1);
localparam int unsigned TBN_MAP_W = TBN_TAG_W + TBN_GEN_W;
module mosaic_rename_width_tb (
    input logic clk, rst,
    input logic alloc_req [0:3][0:3],
    input logic [4:0] alloc_rd [0:3][0:3],
    input logic alloc_is_fp [0:3][0:3],
    output logic alloc_accepted [0:3][0:3], alloc_exhausted [0:3][0:3], alloc_squashed [0:3][0:3], alloc_is_x0 [0:3][0:3],
    output logic alloc_new_valid [0:3][0:3], alloc_old_valid [0:3][0:3],
    output logic [TBN_TAG_W-1:0] alloc_new_tag [0:3][0:3], alloc_old_tag [0:3][0:3],
    output logic [TBN_GEN_W-1:0] alloc_new_gen [0:3][0:3], alloc_old_gen [0:3][0:3],
    input logic [4:0] rs_addr [0:3][0:11],
    input logic rs_is_fp [0:3][0:11],
    output logic rs_is_x0 [0:3][0:11], rs_ready [0:3][0:11], rs_bypass [0:3][0:11],
    output logic [TBN_TAG_W-1:0] rs_tag [0:3][0:11],
    output logic [TBN_GEN_W-1:0] rs_gen [0:3][0:11],
    input logic wb_valid [0:3], free_valid [0:3],
    input logic [TBN_TAG_W-1:0] wb_tag [0:3], free_tag [0:3],
    input logic [TBN_GEN_W-1:0] wb_gen [0:3], free_gen [0:3],
    output logic wb_accepted [0:3], wb_stale [0:3], wb_duplicate [0:3],
    output logic free_accepted [0:3], free_stale [0:3], free_double [0:3],
    input logic commit_valid [0:3][0:3],
    input logic [4:0] commit_rd [0:3][0:3],
    input logic commit_is_fp [0:3][0:3],
    input logic [TBN_TAG_W-1:0] commit_tag [0:3][0:3],
    input logic [TBN_GEN_W-1:0] commit_gen [0:3][0:3],
    output logic commit_accepted [0:3][0:3], commit_x0_dropped [0:3][0:3],
    input logic ckpt_valid [0:3], squash [0:3], flush_restore [0:3],
    input logic [3:0] br_ckpt_take [0:3],
    input logic [7:0] br_ckpt_id [0:3],
    input logic br_rec_valid [0:3],
    input logic [1:0] br_rec_id [0:3],
    output logic squash_accepted [0:3], squash_underflow [0:3], squash_not_committed [0:3], ckpt_committed [0:3], journal_overflow [0:3],
    output logic [TBN_TAG_W:0] free_count [0:3],
    output logic [TBN_JLEN_W-1:0] journal_free_count [0:3], dbg_j_len [0:3],
    output logic [TBN_ENTRIES-1:0] dbg_free_mask [0:3], dbg_gen_valid [0:3], dbg_wb_done [0:3],
    output logic [TBN_ENTRIES*TBN_GEN_W-1:0] dbg_tag_gen [0:3],
    output logic [TBN_ARCH*TBN_MAP_W-1:0] dbg_spec_map [0:3], dbg_cmt_map [0:3], dbg_spec_map_fp [0:3], dbg_cmt_map_fp [0:3],
    output logic [31:0] o_entries, o_arch_regs, o_journal, o_tag_w, o_gen_w
);
  for (genvar w = 0; w < 4; w++) begin : g_width
    localparam int unsigned N = w+1;
    localparam int unsigned C = 4-w;
    /* verilator lint_off PINCONNECTEMPTY */
    /* verilator lint_off UNUSEDSIGNAL */
    logic [3:0] br_take_w;
    logic [7:0] br_id_w;
    assign br_take_w = br_ckpt_take[w];
    assign br_id_w   = br_ckpt_id[w];
    /* verilator lint_on UNUSEDSIGNAL */
    mosaic_rename #(.LANES(N), .COMMIT_LANES(C), .NUM_BR_CKPT(4)) u_ren (
      .clk(clk), .rst(rst), .alloc_req(alloc_req[w][0:N-1]), .alloc_rd(alloc_rd[w][0:N-1]), .alloc_is_fp(alloc_is_fp[w][0:N-1]),
      .alloc_accepted(alloc_accepted[w][0:N-1]), .alloc_exhausted(alloc_exhausted[w][0:N-1]), .alloc_squashed(alloc_squashed[w][0:N-1]),
      .alloc_is_x0(alloc_is_x0[w][0:N-1]), .alloc_new_valid(alloc_new_valid[w][0:N-1]), .alloc_new_tag(alloc_new_tag[w][0:N-1]),
      .alloc_new_gen(alloc_new_gen[w][0:N-1]), .alloc_old_valid(alloc_old_valid[w][0:N-1]), .alloc_old_tag(alloc_old_tag[w][0:N-1]), .alloc_old_gen(alloc_old_gen[w][0:N-1]),
      .alloc_bias_en(1'b0), .alloc_bias_bank('{default:'0}), .rs_addr(rs_addr[w][0:3*N-1]), .rs_is_fp(rs_is_fp[w][0:3*N-1]),
      .rs_is_x0(rs_is_x0[w][0:3*N-1]), .rs_ready(rs_ready[w][0:3*N-1]), .rs_bypass(rs_bypass[w][0:3*N-1]), .rs_tag(rs_tag[w][0:3*N-1]), .rs_gen(rs_gen[w][0:3*N-1]),
      .wb_valid(wb_valid[w]), .wb_tag(wb_tag[w]), .wb_gen(wb_gen[w]), .wb_accepted(wb_accepted[w]), .wb_stale(wb_stale[w]), .wb_duplicate(wb_duplicate[w]),
      .wb1_valid(1'b0), .wb1_tag('0), .wb1_gen('0), .wb1_accepted(), .wb1_stale(), .wb1_duplicate(),
      .wbx_accepted(), .wbx_stale(), .wbx_duplicate(),
      .free_valid(free_valid[w]), .free_tag(free_tag[w]), .free_gen(free_gen[w]), .free_accepted(free_accepted[w]), .free_stale(free_stale[w]), .free_double(free_double[w]),
      .commit_valid(commit_valid[w][0:C-1]), .commit_rd(commit_rd[w][0:C-1]), .commit_is_fp(commit_is_fp[w][0:C-1]), .commit_tag(commit_tag[w][0:C-1]), .commit_gen(commit_gen[w][0:C-1]),
      .commit_accepted(commit_accepted[w][0:C-1]), .commit_x0_dropped(commit_x0_dropped[w][0:C-1]),
      .ckpt_valid(ckpt_valid[w]), .squash(squash[w]), .flush_restore(flush_restore[w]),
      .br_ckpt_take_i(br_take_w[N-1:0]), .br_ckpt_id_i(br_id_w[2*N-1:0]),
      .br_rec_valid_i(br_rec_valid[w]), .br_rec_id_i(br_rec_id[w]),
      .squash_accepted(squash_accepted[w]), .squash_underflow(squash_underflow[w]),
      .squash_not_committed(squash_not_committed[w]), .ckpt_committed(ckpt_committed[w]), .journal_overflow(journal_overflow[w]),
      .free_count(free_count[w]), .journal_free_count(journal_free_count[w]), .dbg_j_len(dbg_j_len[w]), .dbg_free_mask(dbg_free_mask[w]), .dbg_gen_valid(dbg_gen_valid[w]), .dbg_wb_done(dbg_wb_done[w]),
      .dbg_tag_gen(dbg_tag_gen[w]), .dbg_spec_map(dbg_spec_map[w]), .dbg_cmt_map(dbg_cmt_map[w]), .dbg_spec_map_fp(dbg_spec_map_fp[w]), .dbg_cmt_map_fp(dbg_cmt_map_fp[w])
    );
    /* verilator lint_on PINCONNECTEMPTY */
    for (genvar k = N; k < 4; k++) begin : g_unused_alloc
      assign alloc_accepted[w][k] = 1'b0; assign alloc_exhausted[w][k] = 1'b0; assign alloc_squashed[w][k] = 1'b0; assign alloc_is_x0[w][k] = 1'b0;
      assign alloc_new_valid[w][k] = 1'b0; assign alloc_old_valid[w][k] = 1'b0;
      assign alloc_new_tag[w][k] = '0; assign alloc_old_tag[w][k] = '0; assign alloc_new_gen[w][k] = '0; assign alloc_old_gen[w][k] = '0;
    end
    for (genvar s = 3*N; s < 12; s++) begin : g_unused_source
      assign rs_is_x0[w][s] = 1'b0; assign rs_ready[w][s] = 1'b0; assign rs_bypass[w][s] = 1'b0; assign rs_tag[w][s] = '0; assign rs_gen[w][s] = '0;
    end
    for (genvar k = C; k < 4; k++) begin : g_unused_commit
      assign commit_accepted[w][k] = 1'b0; assign commit_x0_dropped[w][k] = 1'b0;
    end
  end
  assign o_entries = 32'(TBN_ENTRIES); assign o_arch_regs = 32'(TBN_ARCH); assign o_journal = 32'(TBN_ROB);
  assign o_tag_w = 32'(TBN_TAG_W); assign o_gen_w = 32'(TBN_GEN_W);
endmodule
`resetall
`default_nettype wire
