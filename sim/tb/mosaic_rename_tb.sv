// Integer ownership consumer at two allocation/commit lanes. Wide and FP
// behavior is exercised by mosaic_rename_width_tb without legacy scalar pins.
`default_nettype none
`resetall
/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off MODDUP */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on MODDUP */
/* verilator lint_on UNUSEDPARAM */
localparam int unsigned TB_ENTRIES = mosaic_cfg_pkg::MOSAIC_INT_PRF_ENTRIES;
localparam int unsigned TB_TAG_W = mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W;
localparam int unsigned TB_GEN_W = TB_TAG_W;
localparam int unsigned TB_ARCH_REGS = mosaic_cfg_pkg::MOSAIC_ARCH_INT_REGS;
localparam int unsigned TB_BANKS = mosaic_cfg_pkg::MOSAIC_PRF_BANKS;
localparam int unsigned TB_BANK_W = mosaic_cfg_pkg::MOSAIC_PRF_BANK_W;
localparam int unsigned TB_JOURNAL = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES;
localparam int unsigned TB_MAP_W = TB_TAG_W + TB_GEN_W;
localparam int unsigned TB_JLEN_W = $clog2(TB_JOURNAL+1);
module mosaic_rename_tb (
    input logic clk, rst,
    input logic alloc_req [0:1],
    input logic [4:0] alloc_rd [0:1],
    output logic alloc_accepted [0:1], alloc_exhausted [0:1], alloc_squashed [0:1], alloc_is_x0 [0:1],
    output logic alloc_new_valid [0:1], alloc_old_valid [0:1],
    output logic [TB_TAG_W-1:0] alloc_new_tag [0:1], alloc_old_tag [0:1],
    output logic [TB_GEN_W-1:0] alloc_new_gen [0:1], alloc_old_gen [0:1],
    input logic alloc_bias_en,
    input logic [TB_BANK_W-1:0] alloc_bias_bank [0:1],
    input logic [4:0] rs_addr [0:5],
    output logic rs_is_x0 [0:5], rs_ready [0:5], rs_bypass [0:5],
    output logic [TB_TAG_W-1:0] rs_tag [0:5],
    output logic [TB_GEN_W-1:0] rs_gen [0:5],
    input logic wb_valid,
    input logic [TB_TAG_W-1:0] wb_tag,
    input logic [TB_GEN_W-1:0] wb_gen,
    output logic wb_accepted, wb_stale, wb_duplicate,
    input logic free_valid,
    input logic [TB_TAG_W-1:0] free_tag,
    input logic [TB_GEN_W-1:0] free_gen,
    output logic free_accepted, free_stale, free_double,
    input logic commit_valid [0:1],
    input logic [4:0] commit_rd [0:1],
    input logic [TB_TAG_W-1:0] commit_tag [0:1],
    input logic [TB_GEN_W-1:0] commit_gen [0:1],
    output logic commit_accepted [0:1], commit_x0_dropped [0:1],
    input logic ckpt_valid, squash, flush_restore,
    output logic squash_accepted, squash_underflow, squash_not_committed, ckpt_committed, journal_overflow,
    output logic [TB_TAG_W:0] free_count,
    output logic [TB_ENTRIES-1:0] dbg_free_mask, dbg_gen_valid, dbg_wb_done,
    output logic [TB_ENTRIES*TB_GEN_W-1:0] dbg_tag_gen,
    output logic [TB_ARCH_REGS*TB_MAP_W-1:0] dbg_spec_map, dbg_cmt_map,
    output logic [TB_JLEN_W-1:0] dbg_j_len,
    output logic [31:0] o_entries, o_tag_w, o_gen_w, o_arch_regs, o_banks, o_bank_rows, o_journal, o_jlen_w
);
  logic alloc_is_fp [0:1], rs_is_fp [0:5], commit_is_fp [0:1];
  assign alloc_is_fp = '{default:1'b0};
  assign rs_is_fp = '{default:1'b0};
  assign commit_is_fp = '{default:1'b0};
/* verilator lint_off PINCONNECTEMPTY */
  mosaic_rename #(.LANES(2), .COMMIT_LANES(2)) u_ren (
      .clk(clk), .rst(rst), .alloc_req(alloc_req), .alloc_rd(alloc_rd), .alloc_is_fp(alloc_is_fp),
      .alloc_accepted(alloc_accepted), .alloc_exhausted(alloc_exhausted), .alloc_squashed(alloc_squashed),
      .alloc_is_x0(alloc_is_x0), .alloc_new_valid(alloc_new_valid), .alloc_new_tag(alloc_new_tag),
      .alloc_new_gen(alloc_new_gen), .alloc_old_valid(alloc_old_valid), .alloc_old_tag(alloc_old_tag), .alloc_old_gen(alloc_old_gen),
      .alloc_bias_en(alloc_bias_en), .alloc_bias_bank(alloc_bias_bank),
      .rs_addr(rs_addr), .rs_is_fp(rs_is_fp), .rs_is_x0(rs_is_x0), .rs_ready(rs_ready), .rs_bypass(rs_bypass), .rs_tag(rs_tag), .rs_gen(rs_gen),
      .wb_valid(wb_valid), .wb_tag(wb_tag), .wb_gen(wb_gen), .wb_accepted(wb_accepted), .wb_stale(wb_stale), .wb_duplicate(wb_duplicate),
      .wb1_valid(1'b0), .wb1_tag('0), .wb1_gen('0), .wb1_accepted(), .wb1_stale(), .wb1_duplicate(),
      .wbx_accepted(), .wbx_stale(), .wbx_duplicate(),
      .free_valid(free_valid), .free_tag(free_tag), .free_gen(free_gen), .free_accepted(free_accepted), .free_stale(free_stale), .free_double(free_double),
      .commit_valid(commit_valid), .commit_rd(commit_rd), .commit_is_fp(commit_is_fp), .commit_tag(commit_tag), .commit_gen(commit_gen),
      .commit_accepted(commit_accepted), .commit_x0_dropped(commit_x0_dropped),
      .ckpt_valid(ckpt_valid), .squash(squash), .flush_restore(flush_restore), .squash_accepted(squash_accepted),
      .squash_underflow(squash_underflow), .squash_not_committed(squash_not_committed), .ckpt_committed(ckpt_committed), .journal_overflow(journal_overflow),
      .free_count(free_count), .journal_free_count(), .dbg_free_mask(dbg_free_mask), .dbg_gen_valid(dbg_gen_valid), .dbg_wb_done(dbg_wb_done),
      .dbg_tag_gen(dbg_tag_gen), .dbg_spec_map(dbg_spec_map), .dbg_cmt_map(dbg_cmt_map), .dbg_spec_map_fp(), .dbg_cmt_map_fp(), .dbg_j_len(dbg_j_len)
  );
/* verilator lint_on PINCONNECTEMPTY */
  assign o_entries = 32'(TB_ENTRIES);
  assign o_tag_w = 32'(TB_TAG_W);
  assign o_gen_w = 32'(TB_GEN_W);
  assign o_arch_regs = 32'(TB_ARCH_REGS);
  assign o_banks = 32'(TB_BANKS);
  assign o_bank_rows = 32'(TB_ENTRIES/TB_BANKS);
  assign o_journal = 32'(TB_JOURNAL);
  assign o_jlen_w = 32'(TB_JLEN_W);
endmodule
`resetall
`default_nettype wire
