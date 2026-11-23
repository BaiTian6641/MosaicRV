// Per-core MUL/DIV engine pool. MOSAIC_MULDIV_UNITS selects real independent
// mosaic_muldiv datapaths, not request/WB port width. One request is admitted
// per cycle; each engine owns its destination until WB consumption or flush.
// Arithmetic, word handling and operand-independent latency remain in the leaf.
`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_cfg_pkg.svh"
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on UNUSEDPARAM */
`include "mosaic_pkg.sv"
`include "mosaic_uop_pkg.sv"

localparam int unsigned MDU_IDX_W  = mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX;
localparam int unsigned MDU_RGEN_W = mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN;
localparam int unsigned MDU_UOP_W  = mosaic_id_pkg::MOSAIC_ID_W_UOP_INDEX;
localparam int unsigned MDU_TAG_W  = mosaic_id_pkg::MOSAIC_ID_W_PRF_TAG;
localparam int unsigned MDU_PGEN_W = mosaic_id_pkg::MOSAIC_ID_W_PRF_GEN;
localparam int unsigned MDU_IGEN_W = mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W;
localparam int unsigned MDU_HART_W = mosaic_id_pkg::MOSAIC_ID_W_HART;

module mosaic_md_unit #(
    parameter int unsigned HART_ID = 0
) (
    input  logic                         clk,
    input  logic                         rst,
    input  logic                         req_valid,
    output logic                         req_ready,
    input  mosaic_pkg::md_op_e           req_op,
    input  logic                         req_w,
    input  logic [63:0]                  req_a,
    input  logic [63:0]                  req_b,
    input  logic [MDU_IDX_W-1:0]         req_rob_index,
    input  logic [MDU_RGEN_W-1:0]        req_rob_gen,
    input  logic [MDU_UOP_W-1:0]         req_uop_index,
    input  logic [MDU_TAG_W-1:0]         req_dst_tag,
    input  logic [MDU_IGEN_W-1:0]        req_dst_gen,
    input  logic                         flush_i,
    output mosaic_uop_pkg::wb_event_t    wb_ev,
    output logic                         wb_valid,
    input  logic                         wb_ready,
    output logic                         o_busy,
    output logic [31:0]                  o_accepted_ctr,
    output logic [31:0]                  o_completed_ctr,
    output logic [31:0]                  o_cancelled_ctr,
    output logic [31:0]                  o_killed_res_ctr,
    input  logic                         fast_mul_en_i = 1'b0
);
  localparam int unsigned MD_ENGINES = mosaic_cfg_pkg::MOSAIC_MULDIV_UNITS;
  localparam int unsigned ENGINE_W = (MD_ENGINES > 1) ? $clog2(MD_ENGINES) : 1;

  typedef struct packed {
    logic [MDU_TAG_W-1:0]  tag;
    logic [MDU_IGEN_W-1:0] gen;
    logic                  x0;
  } destination_t;
  destination_t dst_q [MD_ENGINES];

  // The leaf's state is the ownership bit: IDLE means free, and both executing
  // and DONE mean occupied. No second valid bit can drift from that ownership.
  logic [MD_ENGINES-1:0] md_req_ready, md_req_valid;
  logic [MD_ENGINES-1:0] md_res_valid, md_res_ready, md_busy;
  logic [63:0] md_res_data [MD_ENGINES];
  logic [MDU_IDX_W-1:0] md_res_idx [MD_ENGINES];
  logic [MDU_RGEN_W-1:0] md_res_gen [MD_ENGINES];
  logic [MDU_UOP_W-1:0] md_res_uop [MD_ENGINES];
  logic [31:0] accepted_ctr [MD_ENGINES];
  logic [31:0] completed_ctr [MD_ENGINES];
  logic [31:0] cancelled_ctr [MD_ENGINES];
  logic [31:0] killed_res_ctr [MD_ENGINES];

  logic [ENGINE_W-1:0] req_rr_q, res_rr_q;
  logic [ENGINE_W-1:0] req_sel, res_sel, res_hold_q;
  logic req_sel_valid, res_sel_valid, res_hold_valid_q;
  logic req_fire, wb_fire;

  function automatic logic [ENGINE_W-1:0] next_engine(
      input logic [ENGINE_W-1:0] engine);
    next_engine = (engine == ENGINE_W'(MD_ENGINES - 1)) ?
                  '0 : engine + ENGINE_W'(1);
  endfunction

  // State-only admission: cluster request valid is itself a consumed IQ grant
  // and can depend on ready. Keep valid routing in a separate combinational cone.
  always_comb begin
    req_sel = '0;
    req_sel_valid = 1'b0;
    for (int unsigned offset = 0; offset < MD_ENGINES; offset++) begin
      int unsigned candidate;
      candidate = int'(req_rr_q) + offset;
      if (candidate >= MD_ENGINES) candidate = candidate - MD_ENGINES;
`ifdef MOSAIC_CORE_MUTANT_MD_EXTRA_ENGINE_DISABLED
      // Resource defect: only the real engine 0 is allowed to accept work.
      if (!req_sel_valid && (candidate == 0) && md_req_ready[candidate]) begin
`else
      if (!req_sel_valid && md_req_ready[candidate]) begin
`endif
        req_sel = ENGINE_W'(candidate);
        req_sel_valid = 1'b1;
      end
    end
  end
  assign req_ready = req_sel_valid && !rst && !flush_i;
  assign req_fire = req_valid && req_ready;

  // Lock a stalled WB winner. A later completion cannot replace its payload,
  // including when it precedes the winner in the rotating arbitration order.
  always_comb begin
    int unsigned candidate;
    candidate = 0;
    res_sel = res_hold_q;
    res_sel_valid = 1'b0;
    if (res_hold_valid_q) begin
      res_sel_valid = md_res_valid[res_hold_q];
    end else begin
      res_sel = '0;
      for (int unsigned offset = 0; offset < MD_ENGINES; offset++) begin
        candidate = int'(res_rr_q) + offset;
        if (candidate >= MD_ENGINES) candidate = candidate - MD_ENGINES;
        if (!res_sel_valid && md_res_valid[candidate]) begin
          res_sel = ENGINE_W'(candidate);
          res_sel_valid = 1'b1;
        end
      end
    end
  end
  assign wb_valid = res_sel_valid && !rst && !flush_i;
  assign wb_fire = wb_valid && wb_ready;
  assign o_busy = |md_busy;

  generate
    if ((MD_ENGINES < 1) || (MD_ENGINES > 4) ||
        (MD_ENGINES > mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES)) begin : g_bad_md_count
      mosaic_md_unit_contract_violation u_count();
    end
    for (genvar engine = 0; engine < MD_ENGINES; engine++) begin : g_md
      assign md_req_valid[engine] = req_valid && !rst && !flush_i &&
                                   req_sel_valid && (req_sel == ENGINE_W'(engine));
      // Ready does not depend on WB valid. An idle leaf ignores ready; a DONE
      // leaf is released only if it is the selected consumer's engine.
      assign md_res_ready[engine] = wb_ready && !rst && !flush_i &&
                                   (res_sel == ENGINE_W'(engine));
/* verilator lint_off PINCONNECTEMPTY */
      mosaic_muldiv u_muldiv (
          .clk_i(clk), .rst_i(rst),
          .req_valid_i(md_req_valid[engine]), .req_ready_o(md_req_ready[engine]),
          .req_op_i(req_op), .req_w_i(req_w), .req_a_i(req_a), .req_b_i(req_b),
          .req_rob_index_i(req_rob_index), .req_rob_gen_i(req_rob_gen),
          .req_uop_index_i(req_uop_index), .flush_i(flush_i),
          .res_valid_o(md_res_valid[engine]), .res_ready_i(md_res_ready[engine]),
          .res_data_o(md_res_data[engine]), .res_rob_index_o(md_res_idx[engine]),
          .res_rob_gen_o(md_res_gen[engine]), .res_uop_index_o(md_res_uop[engine]),
          .o_busy(md_busy[engine]), .o_iter(),
          .o_accepted_ctr(accepted_ctr[engine]), .o_completed_ctr(completed_ctr[engine]),
          .o_cancelled_ctr(cancelled_ctr[engine]), .o_killed_res_ctr(killed_res_ctr[engine]),
          .fast_mul_en_i(fast_mul_en_i)
      );
/* verilator lint_on PINCONNECTEMPTY */

      // Destination payload needs no reset: it is overwritten at acceptance
      // before a result can be valid. Flush resets the leaf's owner and WB lock.
      always_ff @(posedge clk) begin
        if (md_req_valid[engine] && md_req_ready[engine]) begin
          dst_q[engine].tag <= req_dst_tag;
          dst_q[engine].gen <= req_dst_gen;
          dst_q[engine].x0  <= (req_dst_tag == '0);
        end
      end
    end
  endgenerate

  always_ff @(posedge clk) begin
    if (rst || flush_i) begin
      req_rr_q         <= '0;
      res_rr_q         <= '0;
      res_hold_q       <= '0;
      res_hold_valid_q <= 1'b0;
    end else begin
      if (req_fire) req_rr_q <= next_engine(req_sel);
      if (wb_fire) begin
        res_rr_q         <= next_engine(res_sel);
        res_hold_valid_q <= 1'b0;
      end else if (wb_valid) begin
        res_hold_q       <= res_sel;
        res_hold_valid_q <= 1'b1;
      end
    end
  end

  destination_t wb_dst;
  always_comb begin
`ifdef MOSAIC_CORE_MUTANT_MD_RESULT_IDENTITY
    // Arbitration defect: a nonzero winner carries engine 0's PRF identity.
    wb_dst = dst_q[0];
`else
    wb_dst = dst_q[res_sel];
`endif
    wb_ev = '0;
    if (wb_valid) begin
      wb_ev.id.hart      = MDU_HART_W'(HART_ID);
      wb_ev.id.rob_index = md_res_idx[res_sel];
      wb_ev.id.rob_gen   = md_res_gen[res_sel];
      wb_ev.id.uop_index = md_res_uop[res_sel];
      wb_ev.dst.tag      = wb_dst.tag;
      wb_ev.dst.gen      = {{(MDU_PGEN_W - MDU_IGEN_W){1'b0}}, wb_dst.gen};
      wb_ev.dst.x0       = wb_dst.x0;
      wb_ev.value_valid  = !wb_dst.x0;
      wb_ev.value        = md_res_data[res_sel];
    end
  end

  // Actual leaf events summed modulo 2^32: completed means consumed WB, and
  // cancelled includes both executing and held operations destroyed by flush.
  // No engine is counted merely because it was generated or reported busy.
  always_comb begin
    o_accepted_ctr   = '0;
    o_completed_ctr  = '0;
    o_cancelled_ctr  = '0;
    o_killed_res_ctr = '0;
    for (int unsigned engine = 0; engine < MD_ENGINES; engine++) begin
      o_accepted_ctr   = o_accepted_ctr + accepted_ctr[engine];
      o_completed_ctr  = o_completed_ctr + completed_ctr[engine];
      o_cancelled_ctr  = o_cancelled_ctr + cancelled_ctr[engine];
      o_killed_res_ctr = o_killed_res_ctr + killed_res_ctr[engine];
    end
  end
endmodule : mosaic_md_unit

`resetall
`default_nettype wire
