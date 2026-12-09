// Per-core MUL/DIV engine pool. MOSAIC_MULDIV_UNITS selects real independent
// mosaic_muldiv datapaths, not request/WB port width. One request is admitted
// per cycle; when fast_mul_en_i=1, each engine pipelines up to 3 in-flight
// II=1 multiplies aligned to M1..M3 with per-entry pflush younger-ROB
// cancellation, while DIV/REM and legacy fast_mul_en_i=0 ops retain exact
// single-in-flight ownership. Arithmetic, word handling and DIEL latency
// remain in the leaf.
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
localparam int unsigned MDU_ROB_N  = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES;
localparam int unsigned MDU_OCC_W  = $clog2(MDU_ROB_N + 1);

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
    input  logic                         fast_mul_en_i = 1'b0,
    input  logic                         pflush_valid_i = 1'b0,
    input  logic [MDU_IDX_W-1:0]         pflush_head_i = '0,
    input  logic [MDU_OCC_W-1:0]         pflush_keep_i = '0,
    // Wave 12C-2: Optional MAC fusion (1-dest & 2-dest mul/mulw + add/addw)
    input  logic                         req_mac_valid_i = 1'b0,
    input  logic                         req_mac_addw_i = 1'b0,
    input  logic                         req_mac_dst2_v_i = 1'b0,
    input  logic [63:0]                  req_mac_c_i = 64'd0,
    input  logic [MDU_TAG_W-1:0]         req_dst2_tag_i = '0,
    input  logic [MDU_IGEN_W-1:0]        req_dst2_gen_i = '0,
    output logic                         wb2_valid_o,
    output mosaic_uop_pkg::wb_event_t    wb2_ev_o,
    input  logic                         wb2_ready_i = 1'b1
);
  localparam int unsigned MD_ENGINES = mosaic_cfg_pkg::MOSAIC_MULDIV_UNITS;
  localparam int unsigned ENGINE_W = (MD_ENGINES > 1) ? $clog2(MD_ENGINES) : 1;

  typedef struct packed {
    logic [MDU_TAG_W-1:0]  tag;
    logic [MDU_IGEN_W-1:0] gen;
    logic [MDU_IDX_W-1:0]  rob_index;
    logic                  x0;
  } destination_t;

  typedef struct packed {
    logic                  mac_v;
    logic                  mac_addw;
    logic                  dst2_v;
    logic [63:0]           c_val;
    logic [MDU_TAG_W-1:0]  dst2_tag;
    logic [MDU_IGEN_W-1:0] dst2_gen;
    logic                  dst2_x0;
  } mac_info_t;

  // Iterative (DIV/REM or legacy MUL) single-entry tracking per engine
  destination_t dst_q [MD_ENGINES];
  mac_info_t    mac_q [MD_ENGINES];
  logic [MD_ENGINES-1:0] dst_valid_q;

  // Wave 26 W26-2: 3-stage II=1 pipelined MUL tracking aligned to M1..M3
  //   slot 0 = M1, slot 1 = M2, slot 2 = M3 (presentation/output stage)
  destination_t p_dst_q [MD_ENGINES][3];
  mac_info_t    p_mac_q [MD_ENGINES][3];
  logic [2:0]   p_v_q   [MD_ENGINES];

  function automatic logic MduRobIsYounger(input logic [MDU_IDX_W-1:0] idx);
    logic [MDU_OCC_W-1:0] dist_v;
    if (idx >= pflush_head_i) dist_v = MDU_OCC_W'(idx) - MDU_OCC_W'(pflush_head_i);
    else                      dist_v = (MDU_OCC_W'(MDU_ROB_N) - MDU_OCC_W'(pflush_head_i)) + MDU_OCC_W'(idx);
    MduRobIsYounger = pflush_valid_i && (dist_v >= pflush_keep_i);
  endfunction

  logic                  req_is_mul_c, req_is_pipe_mul_c;
  assign req_is_mul_c      = (req_op == mosaic_pkg::MD_MUL)    ||
                             (req_op == mosaic_pkg::MD_MULH)   ||
                             (req_op == mosaic_pkg::MD_MULHSU) ||
                             (req_op == mosaic_pkg::MD_MULHU);
  assign req_is_pipe_mul_c = fast_mul_en_i && req_is_mul_c;

  logic [MD_ENGINES-1:0] md_req_ready, md_req_valid;
  logic [MD_ENGINES-1:0] md_res_valid, md_res_ready, md_busy;
  logic [MD_ENGINES-1:0] iter_pflush, eng_out_pflush;
  logic [2:0]            eng_pipe_kill [MD_ENGINES];
  logic [MD_ENGINES-1:0] eng_pipe_adv;
  destination_t          eng_out_dst [MD_ENGINES];
  mac_info_t             eng_out_mac [MD_ENGINES];

  logic [63:0]           md_res_data [MD_ENGINES];
  logic [MDU_IDX_W-1:0]  md_res_idx [MD_ENGINES];
  logic [MDU_RGEN_W-1:0] md_res_gen [MD_ENGINES];
  logic [MDU_UOP_W-1:0]  md_res_uop [MD_ENGINES];
  logic [31:0]           accepted_ctr [MD_ENGINES];
  logic [31:0]           completed_ctr [MD_ENGINES];
  logic [31:0]           cancelled_ctr [MD_ENGINES];
  logic [31:0]           killed_res_ctr [MD_ENGINES];

  logic [ENGINE_W-1:0] req_rr_q, res_rr_q;
  logic [ENGINE_W-1:0] req_sel, res_sel, res_hold_q;
  logic req_sel_valid, res_sel_valid, res_hold_valid_q;
  logic res_sent1_q, res_sent2_q;
  logic is_dual_mac_c, done1_c, done2_c, md_eng_done_c;
  logic req_fire, wb_fire, wb2_fire;

  function automatic logic [ENGINE_W-1:0] next_engine(
      input logic [ENGINE_W-1:0] engine);
    next_engine = (engine == ENGINE_W'(MD_ENGINES - 1)) ?
                  '0 : engine + ENGINE_W'(1);
  endfunction

  // Incoming destination & MAC records constructed once for all engines
  destination_t new_dst_c;
  mac_info_t    new_mac_c;
  always_comb begin
    new_dst_c.tag       = req_dst_tag;
    new_dst_c.gen       = req_dst_gen;
    new_dst_c.rob_index = req_rob_index;
    new_dst_c.x0        = (req_dst_tag == '0);
    new_mac_c.mac_v     = req_mac_valid_i;
    new_mac_c.mac_addw  = req_mac_addw_i;
    new_mac_c.dst2_v    = req_mac_dst2_v_i;
    new_mac_c.c_val     = req_mac_c_i;
    new_mac_c.dst2_tag  = req_dst2_tag_i;
    new_mac_c.dst2_gen  = req_dst2_gen_i;
    new_mac_c.dst2_x0   = (req_dst2_tag_i == '0);
  end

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
  assign req_ready = req_sel_valid && !rst && !flush_i && !pflush_valid_i;
  assign req_fire = req_valid && req_ready;

  // Lock a stalled WB winner. A later completion cannot replace its payload,
  // including when it precedes the winner in the rotating arbitration order.
  always_comb begin
    int unsigned candidate;
    candidate = 0;
    res_sel = res_hold_q;
    res_sel_valid = 1'b0;
    if (res_hold_valid_q) begin
      res_sel_valid = md_res_valid[res_hold_q] && !eng_out_pflush[res_hold_q];
    end else begin
      res_sel = '0;
      for (int unsigned offset = 0; offset < MD_ENGINES; offset++) begin
        candidate = int'(res_rr_q) + offset;
        if (candidate >= MD_ENGINES) candidate = candidate - MD_ENGINES;
        if (!res_sel_valid && md_res_valid[candidate] && !eng_out_pflush[candidate]) begin
          res_sel = ENGINE_W'(candidate);
          res_sel_valid = 1'b1;
        end
      end
    end
  end
  assign is_dual_mac_c = res_sel_valid && eng_out_mac[res_sel].mac_v && eng_out_mac[res_sel].dst2_v;
  assign wb_valid      = res_sel_valid && !rst && !flush_i && !res_sent1_q;
  assign wb2_valid_o   = is_dual_mac_c && !rst && !flush_i && !res_sent2_q;
  assign wb_fire       = wb_valid && wb_ready;
  assign wb2_fire      = wb2_valid_o && wb2_ready_i;
  assign done1_c       = res_sent1_q || wb_fire;
  assign done2_c       = !is_dual_mac_c || res_sent2_q || wb2_fire;
  assign md_eng_done_c = res_sel_valid && !rst && !flush_i && done1_c && done2_c;
  assign o_busy        = |md_busy;

  generate
    if ((MD_ENGINES < 1) || (MD_ENGINES > 4) ||
        (MD_ENGINES > mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES)) begin : g_bad_md_count
      mosaic_md_unit_contract_violation u_count();
    end
    for (genvar engine = 0; engine < MD_ENGINES; engine++) begin : g_md
      logic eng_accept_c, eng_pipe_accept_c, eng_iter_accept_c;
      logic eng_pipe_earlyout_c;

      assign iter_pflush[engine] = dst_valid_q[engine] &&
                                   MduRobIsYounger(dst_q[engine].rob_index);
      for (genvar stg = 0; stg < 3; stg++) begin : g_pkill
        assign eng_pipe_kill[engine][stg] = p_v_q[engine][stg] &&
                                            MduRobIsYounger(p_dst_q[engine][stg].rob_index);
      end
      assign eng_out_pflush[engine] = dst_valid_q[engine]
                                      ? iter_pflush[engine]
                                      : eng_pipe_kill[engine][2];
      assign eng_out_dst[engine]    = dst_valid_q[engine] ? dst_q[engine] : p_dst_q[engine][2];
      assign eng_out_mac[engine]    = dst_valid_q[engine] ? mac_q[engine] : p_mac_q[engine][2];

      assign md_req_valid[engine] = req_valid && !rst && !flush_i && !pflush_valid_i &&
                                   req_sel_valid && (req_sel == ENGINE_W'(engine));
      // Ready does not depend on WB valid. An idle leaf ignores ready; a DONE/M3
      // leaf is released only once every required WB port (1 or 2 for dual-dest MAC) accepts.
      assign md_res_ready[engine] = !rst && !flush_i && !eng_out_pflush[engine] &&
                                    (res_sel == ENGINE_W'(engine)) && done1_c && done2_c;

      assign eng_accept_c      = md_req_valid[engine] && md_req_ready[engine];
      assign eng_pipe_accept_c = eng_accept_c &&  req_is_pipe_mul_c;
      assign eng_iter_accept_c = eng_accept_c && !req_is_pipe_mul_c;
      // Lockstep advance condition matching mosaic_muldiv's internal pipe_adv_c
      assign eng_pipe_adv[engine] = !p_v_q[engine][2] || eng_pipe_kill[engine][2] || md_res_ready[engine];

`ifdef MOSAIC_MULDIV_MUTANT_DATA_EARLYOUT
      logic [63:0] mdu_a_eff, mdu_b_eff;
      assign mdu_a_eff = req_w ? {32'd0, req_a[31:0]} : req_a;
      assign mdu_b_eff = req_w ? {32'd0, req_b[31:0]} : req_b;
      assign eng_pipe_earlyout_c = eng_pipe_accept_c && !p_v_q[engine][0] && !p_v_q[engine][1] &&
                                   ((mdu_a_eff == 64'd0) || (mdu_b_eff == 64'd0));
`elsif MOSAIC_FAST_MUL_MUTANT_EARLYOUT
      logic [63:0] mdu_a_eff, mdu_b_eff;
      assign mdu_a_eff = req_w ? {32'd0, req_a[31:0]} : req_a;
      assign mdu_b_eff = req_w ? {32'd0, req_b[31:0]} : req_b;
      assign eng_pipe_earlyout_c = eng_pipe_accept_c && !p_v_q[engine][0] && !p_v_q[engine][1] &&
                                   ((mdu_a_eff == 64'd0) || (mdu_b_eff == 64'd0));
`else
      assign eng_pipe_earlyout_c = 1'b0;
`endif

/* verilator lint_off PINCONNECTEMPTY */
      mosaic_muldiv #(.PIPE_MUL_EN(1'b1)) u_muldiv (
          .clk_i(clk), .rst_i(rst),
          .req_valid_i(md_req_valid[engine]), .req_ready_o(md_req_ready[engine]),
          .req_op_i(req_op), .req_w_i(req_w), .req_a_i(req_a), .req_b_i(req_b),
          .req_rob_index_i(req_rob_index), .req_rob_gen_i(req_rob_gen),
          .req_uop_index_i(req_uop_index), .flush_i(flush_i || iter_pflush[engine]),
          .res_valid_o(md_res_valid[engine]), .res_ready_i(md_res_ready[engine]),
          .res_data_o(md_res_data[engine]), .res_rob_index_o(md_res_idx[engine]),
          .res_rob_gen_o(md_res_gen[engine]), .res_uop_index_o(md_res_uop[engine]),
          .o_busy(md_busy[engine]), .o_iter(),
          .o_accepted_ctr(accepted_ctr[engine]), .o_completed_ctr(completed_ctr[engine]),
          .o_cancelled_ctr(cancelled_ctr[engine]), .o_killed_res_ctr(killed_res_ctr[engine]),
          .fast_mul_en_i(fast_mul_en_i),
          .pipe_kill_i(eng_pipe_kill[engine])
      );
/* verilator lint_on PINCONNECTEMPTY */

      // Iterative destination valid & payload tracking (DIV/REM & fast_mul_en_i=0)
      always_ff @(posedge clk) begin : ff_iter_dst_v
        if (rst || flush_i) begin
          dst_valid_q[engine] <= 1'b0;
        end else if (eng_iter_accept_c) begin
          dst_valid_q[engine] <= 1'b1;
        end else if (iter_pflush[engine] || (dst_valid_q[engine] && md_res_valid[engine] && md_res_ready[engine])) begin
          dst_valid_q[engine] <= 1'b0;
        end
      end

      always_ff @(posedge clk) begin : ff_iter_dst_data
        if (eng_iter_accept_c) begin
          dst_q[engine] <= new_dst_c;
          mac_q[engine] <= new_mac_c;
        end
      end

      // 3-stage II=1 pipelined MUL destination + MAC tracking aligned to M1..M3
      always_ff @(posedge clk) begin : ff_pipe_dst_v
        if (rst || flush_i) begin
          p_v_q[engine] <= 3'b000;
        end else if (eng_pipe_adv[engine]) begin
          if (eng_pipe_earlyout_c) begin
            p_v_q[engine][2] <= 1'b1;
            p_v_q[engine][1] <= 1'b0;
            p_v_q[engine][0] <= 1'b0;
          end else begin
            p_v_q[engine][2] <= p_v_q[engine][1] && !eng_pipe_kill[engine][1];
            p_v_q[engine][1] <= p_v_q[engine][0] && !eng_pipe_kill[engine][0];
            p_v_q[engine][0] <= eng_pipe_accept_c;
          end
        end else begin
          p_v_q[engine][2] <= 1'b1;
          p_v_q[engine][1] <= p_v_q[engine][1] && !eng_pipe_kill[engine][1];
          p_v_q[engine][0] <= p_v_q[engine][0] && !eng_pipe_kill[engine][0];
        end
      end

      always_ff @(posedge clk) begin : ff_pipe_dst_data
        if (!rst && !flush_i && eng_pipe_adv[engine]) begin
          if (eng_pipe_accept_c && !eng_pipe_earlyout_c) begin
            p_dst_q[engine][0] <= new_dst_c;
            p_mac_q[engine][0] <= new_mac_c;
          end
          if (p_v_q[engine][0] && !eng_pipe_kill[engine][0]) begin
            p_dst_q[engine][1] <= p_dst_q[engine][0];
            p_mac_q[engine][1] <= p_mac_q[engine][0];
          end
          if (eng_pipe_earlyout_c) begin
            p_dst_q[engine][2] <= new_dst_c;
            p_mac_q[engine][2] <= new_mac_c;
          end else if (p_v_q[engine][1] && !eng_pipe_kill[engine][1]) begin
            p_dst_q[engine][2] <= p_dst_q[engine][1];
            p_mac_q[engine][2] <= p_mac_q[engine][1];
          end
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
      res_sent1_q      <= 1'b0;
      res_sent2_q      <= 1'b0;
    end else begin
      if (req_fire) req_rr_q <= next_engine(req_sel);
      if (md_eng_done_c || (res_hold_valid_q && eng_out_pflush[res_hold_q])) begin
        if (md_eng_done_c) res_rr_q <= next_engine(res_sel);
        res_hold_valid_q <= 1'b0;
        res_sent1_q      <= 1'b0;
        res_sent2_q      <= 1'b0;
      end else if (res_sel_valid) begin
        res_hold_q       <= res_sel;
        res_hold_valid_q <= 1'b1;
        if (wb_fire)  res_sent1_q <= 1'b1;
        if (wb2_fire) res_sent2_q <= 1'b1;
      end
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  destination_t wb_dst;
  mac_info_t    wb_mac;
  /* verilator lint_on UNUSEDSIGNAL */
  always_comb begin
    logic [63:0] mac_sum64_v;
    logic [63:0] mac_sum_v;
`ifdef MOSAIC_CORE_MUTANT_MD_RESULT_IDENTITY
    // Arbitration defect: a nonzero winner carries engine 0's PRF identity.
    wb_dst = eng_out_dst[0];
`else
    wb_dst = eng_out_dst[res_sel];
`endif
    wb_mac      = eng_out_mac[res_sel];
    mac_sum64_v = md_res_data[res_sel] + wb_mac.c_val;
    mac_sum_v   = wb_mac.mac_addw ? {{32{mac_sum64_v[31]}}, mac_sum64_v[31:0]}
                                  : mac_sum64_v;
    wb_ev  = '0;
    wb2_ev_o = '0;
    if (wb_valid) begin
      wb_ev.id.hart      = MDU_HART_W'(HART_ID);
      wb_ev.id.rob_index = md_res_idx[res_sel];
      wb_ev.id.rob_gen   = md_res_gen[res_sel];
      wb_ev.id.uop_index = md_res_uop[res_sel];
      wb_ev.dst.tag      = wb_dst.tag;
      wb_ev.dst.gen      = {{(MDU_PGEN_W - MDU_IGEN_W){1'b0}}, wb_dst.gen};
      wb_ev.dst.x0       = wb_dst.x0;
      wb_ev.value_valid  = !wb_dst.x0;
      wb_ev.value        = (wb_mac.mac_v && !wb_mac.dst2_v) ? mac_sum_v : md_res_data[res_sel];
    end
    if (wb2_valid_o) begin
      wb2_ev_o.id.hart      = MDU_HART_W'(HART_ID);
      wb2_ev_o.id.rob_index = md_res_idx[res_sel];
      wb2_ev_o.id.rob_gen   = md_res_gen[res_sel];
      wb2_ev_o.id.uop_index = MDU_UOP_W'(1);
      wb2_ev_o.dst.tag      = wb_mac.dst2_tag;
      wb2_ev_o.dst.gen      = {{(MDU_PGEN_W - MDU_IGEN_W){1'b0}}, wb_mac.dst2_gen};
      wb2_ev_o.dst.x0       = wb_mac.dst2_x0;
      wb2_ev_o.value_valid  = !wb_mac.dst2_x0;
      wb2_ev_o.value        = mac_sum_v;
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
