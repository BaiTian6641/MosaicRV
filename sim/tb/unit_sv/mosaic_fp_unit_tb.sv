// Simulation boundary for CASE=fp.engine_arbitration. No timing or buffering is
// added: the driver observes the FP unit's real request and WB handshakes.
`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
/* verilator lint_off MODDUP */
`include "mosaic_cfg_pkg.svh"
`include "mosaic_id_pkg.svh"
`include "mosaic_pkg.sv"
`include "mosaic_uop_pkg.sv"
/* verilator lint_on MODDUP */
/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on UNUSEDPARAM */

module mosaic_fp_unit_tb (
    input  logic clk,
    input  logic rst,
    input  logic req_valid,
    output logic req_ready,
    input  logic [5:0] req_op,
    input  logic req_fmt,
    input  logic [2:0] req_rm,
    input  logic req_dst_fp,
    input  logic req_src1_fp,
    input  logic req_src2_fp,
    input  logic req_iw,
    input  logic req_is,
    input  logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] req_a,
    input  logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] req_b,
    input  logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] req_c,
    input  logic [mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX-1:0] req_rob_index,
    input  logic [mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN-1:0] req_rob_gen,
    input  logic [mosaic_id_pkg::MOSAIC_ID_W_UOP_INDEX-1:0] req_uop_index,
    input  logic [mosaic_id_pkg::MOSAIC_ID_W_PRF_TAG-1:0] req_dst_tag,
    input  logic [mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W-1:0] req_dst_gen,
    input  logic [2:0] frm,
    input  logic flush,
    output logic wb_valid,
    input  logic wb_ready,
    output logic [mosaic_id_pkg::MOSAIC_ID_W_HART-1:0] wb_hart,
    output logic [mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX-1:0] wb_rob_index,
    output logic [mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN-1:0] wb_rob_gen,
    output logic [mosaic_id_pkg::MOSAIC_ID_W_UOP_INDEX-1:0] wb_uop_index,
    output logic [mosaic_id_pkg::MOSAIC_ID_W_PRF_TAG-1:0] wb_dst_tag,
    output logic [mosaic_id_pkg::MOSAIC_ID_W_PRF_GEN-1:0] wb_dst_gen,
    output logic wb_dst_x0,
    output logic wb_value_valid,
    output logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] wb_value,
    output logic [4:0] wb_fflags,
    output logic wb_modifies_fs,
    output logic wb_exc_valid,
    output logic o_busy,
    output logic [31:0] o_engine_count,
    output logic [31:0] o_hart,
    output logic [31:0] o_rob_index_w,
    output logic [31:0] o_rob_gen_w,
    output logic [31:0] o_uop_index_w,
    output logic [31:0] o_dst_tag_w,
    output logic [31:0] o_dst_gen_w
);
  // Exercise a nonzero hart wherever the generated identity permits it.
  localparam int unsigned TB_HART = mosaic_cfg_pkg::MOSAIC_HARTS - 1;
  mosaic_uop_pkg::wb_event_t wb_ev;

/* verilator lint_off PINCONNECTEMPTY */
  mosaic_fp_unit #(.HART_ID(TB_HART)) u_unit (
      .clk(clk), .rst(rst), .req_valid(req_valid), .req_ready(req_ready),
      .req_op(mosaic_pkg::fp_op_e'(req_op)), .req_fmt(req_fmt), .req_rm(req_rm),
      .req_dst_fp(req_dst_fp), .req_src1_fp(req_src1_fp), .req_src2_fp(req_src2_fp),
      .req_iw(req_iw), .req_is(req_is), .req_a(req_a), .req_b(req_b),
      .req_c(req_c),
      .req_rob_index(req_rob_index), .req_rob_gen(req_rob_gen),
      .req_uop_index(req_uop_index), .req_dst_tag(req_dst_tag), .req_dst_gen(req_dst_gen),
      .frm_i(frm), .flush_i(flush), .wb_ev(wb_ev), .wb_valid(wb_valid),
      .wb_ready(wb_ready), .wb_fflags(wb_fflags), .wb_modifies_fs(wb_modifies_fs),
      .o_busy(o_busy), .o_issue_ctr(), .o_commit_ctr(), .o_flags_ctr()
  );
/* verilator lint_on PINCONNECTEMPTY */

  assign wb_hart = wb_ev.id.hart;
  assign wb_rob_index = wb_ev.id.rob_index;
  assign wb_rob_gen = wb_ev.id.rob_gen;
  assign wb_uop_index = wb_ev.id.uop_index;
  assign wb_dst_tag = wb_ev.dst.tag;
  assign wb_dst_gen = wb_ev.dst.gen;
  assign wb_dst_x0 = wb_ev.dst.x0;
  assign wb_value_valid = wb_ev.value_valid;
  assign wb_value = wb_ev.value;
  assign wb_exc_valid = wb_ev.exc.valid;
  assign o_engine_count = 32'(mosaic_cfg_pkg::MOSAIC_FP_UNITS);
  assign o_hart = 32'(TB_HART);
  assign o_rob_index_w = 32'(mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX);
  assign o_rob_gen_w = 32'(mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN);
  assign o_uop_index_w = 32'(mosaic_id_pkg::MOSAIC_ID_W_UOP_INDEX);
  assign o_dst_tag_w = 32'(mosaic_id_pkg::MOSAIC_ID_W_PRF_TAG);
  assign o_dst_gen_w = 32'(mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W);
endmodule : mosaic_fp_unit_tb

`resetall
`default_nettype wire
