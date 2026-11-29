// Configured-count cluster consumer harness; all execution is in the DUT.
`include "mosaic_uop_pkg.sv"
`default_nettype none

localparam int unsigned CT_XLEN = mosaic_cfg_pkg::MOSAIC_XLEN;
localparam int unsigned CT_LANES = mosaic_cfg_pkg::MOSAIC_ALU_PER_CLUSTER;
localparam int unsigned CT_TAG_W = mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W;
localparam int unsigned CT_GEN_W = $clog2(mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES) + 1;
localparam int unsigned CT_ROB_W = mosaic_cfg_pkg::MOSAIC_ROB_INDEX_W;
localparam int unsigned CT_UOP_W = 3;
localparam int unsigned CT_ID_W = CT_ROB_W + CT_GEN_W + CT_UOP_W;

module mosaic_cluster_tb (
    input logic clk, rst,
    input logic ins_valid,
    output logic ins_ready,
    input logic [CT_ID_W-1:0] ins_uop,
    input logic [2:0] ins_class,
    input logic [5:0] ins_alu_op,
    input logic [CT_XLEN-1:0] ins_pc, ins_imm,
    input logic [2:0] ins_br_funct,
    input logic ins_is_jal, ins_is_jalr, ins_writes_link,
    input logic [CT_TAG_W-1:0] ins_src1_tag, ins_src2_tag, ins_dst_tag,
    input logic [CT_GEN_W-1:0] ins_src1_gen, ins_src2_gen, ins_dst_gen,
    input logic ins_src1_ready, ins_src2_ready,
    input logic [CT_XLEN-1:0] ins_src1_val, ins_src2_val,
    input logic wu_valid,
    input logic [CT_TAG_W-1:0] wu_tag,
    input logic [CT_GEN_W-1:0] wu_gen,
    input logic [CT_XLEN-1:0] wu_val,
    input logic flush,
    output logic flush_busy,
    output logic wb_valid,
    input logic wb_ready,
    output logic [CT_ID_W-1:0] wb_uop,
    output logic [mosaic_id_pkg::MOSAIC_ID_W_HART-1:0] wb_hart,
    output logic [CT_TAG_W-1:0] wb_dst_tag,
    output logic [mosaic_uop_pkg::GEN_W-1:0] wb_dst_gen,
    output logic [CT_XLEN-1:0] wb_value,
    output logic wb_value_valid, wb_x0, wb_exc,
    output logic redir_valid,
    input logic redir_ack,
    output logic [CT_XLEN-1:0] redir_pc,
    output logic [CT_ROB_W-1:0] redir_rob_index,
    output logic [CT_GEN_W-1:0] redir_rob_gen,
    output logic redir_taken,
    input logic md_ready, fp_ready,
    output logic md_valid, fp_valid,
    input logic fab_dyn,
    output logic [31:0] count, ins_total, grant_total, kill_total, alu_total,
    output logic [CT_LANES-1:0] exec_mask,
    output logic [CT_ID_W-1:0] exec_uop [CT_LANES],
    output logic [CT_XLEN-1:0] exec_value [CT_LANES],
    output logic [31:0] physical_alus
);
  mosaic_uop_pkg::uop_meta_t meta;
  mosaic_uop_pkg::wb_event_t wb;
  always_comb begin
    meta = '0;
    meta.class_ = mosaic_uop_pkg::uop_class_e'(ins_class);
    meta.alu_op = mosaic_pkg::alu_op_e'(ins_alu_op);
    meta.pc = ins_pc;
    meta.insn_len = 3'd4;
    meta.br_funct = ins_br_funct;
    meta.is_jal = ins_is_jal;
    meta.is_jalr = ins_is_jalr;
    meta.writes_link = ins_writes_link;
  end
  /* verilator lint_off UNUSEDSIGNAL */
  logic [mosaic_cfg_pkg::MOSAIC_IQ_ENTRIES-1:0] occupied;
  logic full, dst_conflict, grant_valid;
  logic [CT_ID_W-1:0] grant_uop;
  logic [31:0] branch_total, md_total, refuse_total, purge_total, wu_miss;
  logic [31:0] wu2_matched, bp_captured, bp_unauth, bp_flush;
  mosaic_pkg::md_op_e md_op;
  logic md_w;
  logic [CT_XLEN-1:0] md_a, md_b;
  logic [CT_ROB_W-1:0] md_rob_index;
  logic [CT_GEN_W-1:0] md_rob_gen, md_dst_gen;
  logic [CT_UOP_W-1:0] md_uop_index;
  logic [CT_TAG_W-1:0] md_dst_tag;
  mosaic_pkg::fp_op_e fp_op;
  logic fp_fmt, fp_dst_fp, fp_src1_fp, fp_src2_fp, fp_iw, fp_is;
  logic [2:0] fp_rm;
  logic [CT_XLEN-1:0] fp_a, fp_b;
  logic [CT_XLEN-1:0] unused_fp_c;
  logic [CT_ROB_W-1:0] fp_rob_index;
  logic [CT_GEN_W-1:0] fp_rob_gen, fp_dst_gen;
  logic [CT_UOP_W-1:0] fp_uop_index;
  logic [CT_TAG_W-1:0] fp_dst_tag;
  mosaic_uop_pkg::wb_event_t unused_wb1_ev;
  logic                      unused_wb1_valid;
  /* verilator lint_on UNUSEDSIGNAL */

  mosaic_cluster #(.HART_ID(1)) u_cluster (
      .clk(clk), .rst(rst), .ins_valid(ins_valid), .ins_ready(ins_ready),
      .ins_uop(ins_uop), .ins_meta(meta), .ins_imm(ins_imm),
      .ins_src1_tag(ins_src1_tag), .ins_src1_gen(ins_src1_gen),
      .ins_src1_ready(ins_src1_ready), .ins_src1_val(ins_src1_val),
      .ins_src2_tag(ins_src2_tag), .ins_src2_gen(ins_src2_gen),
      .ins_src2_ready(ins_src2_ready), .ins_src2_val(ins_src2_val),
      .ins_src3_tag('0), .ins_src3_gen('0), .ins_src3_ready(1'b1), .ins_src3_val('0),
      .ins_dst_tag(ins_dst_tag), .ins_dst_gen(ins_dst_gen),
      .ins1_ready(),
      .wu_valid(wu_valid), .wu_tag(wu_tag), .wu_gen(wu_gen), .wu_val(wu_val),
      .wu3_valid(1'b0), .wu3_tag('0), .wu3_gen('0), .wu3_val('0),
      .flush(flush), .flush_busy(flush_busy),
      .wb_ev(wb), .wb_valid(wb_valid), .wb_ready(wb_ready),
      .wb1_ev(unused_wb1_ev), .wb1_valid(unused_wb1_valid),
      .fus_wb_ev_o(), .fus_wb_valid_o(),
      .fus_wb1_ev_o(), .fus_wb1_valid_o(),
      .redir_req_valid(redir_valid), .redir_req_pc(redir_pc),
      .redir_req_rob_index(redir_rob_index), .redir_req_rob_gen(redir_rob_gen),
      .redir_req_taken(redir_taken), .redir_req_ack(redir_ack),
      .md_req_valid(md_valid), .md_req_ready(md_ready), .md_req_op(md_op),
      .md_req_w(md_w), .md_req_a(md_a), .md_req_b(md_b),
      .md_req_rob_index(md_rob_index), .md_req_rob_gen(md_rob_gen),
      .md_req_uop_index(md_uop_index), .md_req_dst_tag(md_dst_tag), .md_req_dst_gen(md_dst_gen),
      .md_req_mac_valid_o(), .md_req_mac_addw_o(), .md_req_mac_dst2_v_o(),
      .md_req_mac_c_o(), .md_req_dst2_tag_o(), .md_req_dst2_gen_o(),
      .fp_req_valid(fp_valid), .fp_req_ready(fp_ready), .fp_req_op(fp_op),
      .fp_req_fmt(fp_fmt), .fp_req_rm(fp_rm), .fp_req_dst_fp(fp_dst_fp),
      .fp_req_src1_fp(fp_src1_fp), .fp_req_src2_fp(fp_src2_fp),
      .fp_req_iw(fp_iw), .fp_req_is(fp_is), .fp_req_a(fp_a), .fp_req_b(fp_b),
      .fp_req_c(unused_fp_c),
      .fp_req_rob_index(fp_rob_index), .fp_req_rob_gen(fp_rob_gen),
      .fp_req_uop_index(fp_uop_index), .fp_req_dst_tag(fp_dst_tag), .fp_req_dst_gen(fp_dst_gen),
      .o_occupied(occupied), .o_count(count), .o_full(full), .o_dst_conflict(dst_conflict),
      .o_ins_total(ins_total), .o_grant_total(grant_total), .o_kill_total(kill_total),
      .o_grant_valid(grant_valid), .o_grant_uop(grant_uop), .o_alu_ctr(alu_total),
      .o_branch_ctr(branch_total), .o_md_ctr(md_total), .o_refuse_ctr(refuse_total),
      .o_purge_ctr(purge_total), .o_wu_miss_ctr(wu_miss), .fab_dyn(fab_dyn),
      .o_wu2_matched(wu2_matched), .o_bp_captured_ctr(bp_captured),
      .o_bp_unauth_ctr(bp_unauth), .o_bp_flush_ctr(bp_flush)
  );
  assign wb_uop = {wb.id.rob_index, wb.id.rob_gen, wb.id.uop_index};
  assign wb_hart = wb.id.hart;
  assign wb_dst_tag = wb.dst.tag;
  assign wb_dst_gen = wb.dst.gen;
  assign wb_value = wb.value;
  assign wb_value_valid = wb.value_valid;
  assign wb_x0 = wb.dst.x0;
  assign wb_exc = wb.exc.valid;
  // Diagnostic taps observe real accepted execution and the ALU datapath, not
  // architectural RetireEvent fields or a fabricated resource counter.
  assign exec_mask = u_cluster.grant_fire & u_cluster.is_alu;
  for (genvar lane = 0; lane < CT_LANES; lane++) begin : g_exec
    assign exec_uop[lane] = u_cluster.iq_grant_uop[lane];
    assign exec_value[lane] = u_cluster.g_alu[lane].u_alu.result;
  end
  assign physical_alus = 32'(CT_LANES);
endmodule
`default_nettype wire
