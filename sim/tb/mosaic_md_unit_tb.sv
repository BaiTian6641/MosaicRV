// Simulation boundary for CASE=muldiv.engine_arbitration. The consumer sees
// the pool's real admission and ordinary WB event, without extra buffering.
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

module mosaic_md_unit_tb (
    input  logic clk,
    input  logic rst,
    input  logic req_valid,
    output logic req_ready,
    input  logic [2:0] req_op,
    input  logic req_w,
    input  logic [63:0] req_a,
    input  logic [63:0] req_b,
    input  logic [mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX-1:0] req_rob_index,
    input  logic [mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN-1:0] req_rob_gen,
    input  logic [mosaic_id_pkg::MOSAIC_ID_W_UOP_INDEX-1:0] req_uop_index,
    input  logic [mosaic_id_pkg::MOSAIC_ID_W_PRF_TAG-1:0] req_dst_tag,
    input  logic [mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W-1:0] req_dst_gen,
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
    output logic [63:0] wb_value,
    output logic wb_exc_valid,
    output logic [63:0] wb_exc_cause,
    output logic [63:0] wb_exc_tval,
    output logic wb_is_store,
    output logic wb_is_load,
    output logic o_busy,
    output logic [31:0] o_accepted_ctr,
    output logic [31:0] o_completed_ctr,
    output logic [31:0] o_cancelled_ctr,
    output logic [31:0] o_killed_res_ctr,
    output logic [31:0] o_hart,
    output logic [31:0] o_rob_entries,
    output logic [31:0] o_rob_index_w,
    output logic [31:0] o_rob_gen_w,
    output logic [31:0] o_uop_index_w,
    output logic [31:0] o_dst_tag_w,
    output logic [31:0] o_dst_gen_w
);
  localparam int unsigned TB_HART = mosaic_cfg_pkg::MOSAIC_HARTS - 1;
  mosaic_uop_pkg::wb_event_t wb_ev;

  /* verilator lint_off PINCONNECTEMPTY */
  mosaic_md_unit #(.HART_ID(TB_HART)) u_unit (
      .clk(clk), .rst(rst), .req_valid(req_valid), .req_ready(req_ready),
      .req_op(mosaic_pkg::md_op_e'(req_op)), .req_w(req_w), .req_a(req_a), .req_b(req_b),
      .req_rob_index(req_rob_index), .req_rob_gen(req_rob_gen),
      .req_uop_index(req_uop_index), .req_dst_tag(req_dst_tag), .req_dst_gen(req_dst_gen),
      .flush_i(flush), .wb_ev(wb_ev), .wb_valid(wb_valid), .wb_ready(wb_ready),
      .o_busy(o_busy), .o_accepted_ctr(o_accepted_ctr), .o_completed_ctr(o_completed_ctr),
      .o_cancelled_ctr(o_cancelled_ctr), .o_killed_res_ctr(o_killed_res_ctr),
      .wb2_valid_o(), .wb2_ev_o()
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
  assign wb_exc_cause = wb_ev.exc.cause;
  assign wb_exc_tval = wb_ev.exc.tval;
  assign wb_is_store = wb_ev.is_store;
  assign wb_is_load = wb_ev.is_load;
  assign o_hart = 32'(TB_HART);
  assign o_rob_entries = 32'(mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES);
  assign o_rob_index_w = 32'(mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX);
  assign o_rob_gen_w = 32'(mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN);
  assign o_uop_index_w = 32'(mosaic_id_pkg::MOSAIC_ID_W_UOP_INDEX);
  assign o_dst_tag_w = 32'(mosaic_id_pkg::MOSAIC_ID_W_PRF_TAG);
  assign o_dst_gen_w = 32'(mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W);
endmodule : mosaic_md_unit_tb

`resetall
`default_nettype wire
