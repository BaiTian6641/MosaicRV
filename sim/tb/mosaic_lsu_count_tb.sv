// Consumer bench: actual queues, physical endpoints and one central reservation.
`include "mosaic_cfg_pkg.svh"
module mosaic_lsu_count_tb #(
  localparam int N = mosaic_cfg_pkg::MOSAIC_LSU_UNITS,
  localparam int PW = N <= 1 ? 1 : $clog2(N),
  localparam int LN = mosaic_cfg_pkg::MOSAIC_LQ_ENTRIES,
  localparam int SN = mosaic_cfg_pkg::MOSAIC_SQ_ENTRIES,
  localparam int LC = $clog2(LN+1), SC = $clog2(SN+1),
  localparam int IW = $bits(mosaic_uop_pkg::uop_id_t),
  localparam int SW = IW + 3*64 + 3 + 2
) (
  input logic clk, rst, flush,
  input logic load_valid,
  output logic load_ready,
  input logic [31:0] load_gen,
  input logic [63:0] load_addr,
  input logic store_valid,
  output logic store_ready,
  input logic [31:0] store_gen,
  input logic [63:0] store_addr, store_data,
  input logic store_commit,
  input logic [31:0] commit_gen,
  input logic atomic_valid,
  input logic [31:0] atomic_gen,
  input logic atomic_lr, atomic_sc,
  input logic result_ready,
  output logic result_valid, result_fault,
  output logic [31:0] result_gen, result_tag, result_dst_gen,
  output logic [63:0] result_data, result_cause, result_tval,
  output logic [7:0] result_mask,
  output logic mem_valid,
  input logic mem_ready,
  output logic [31:0] mem_id,
  output logic mem_we,
  output logic [63:0] mem_addr, mem_data,
  output logic [7:0] mem_strb,
  input logic rsp_valid,
  output logic rsp_ready,
  input logic [31:0] rsp_id,
  input logic [63:0] rsp_data,
  input logic rsp_fault,
  output logic [31:0] pipes, busy_mask, live_mask, sq_count, lq_inflight,
  output logic sq_inflight, reservation_valid, reservation_consume,
  output logic [31:0] reservation_sets
);
  function automatic mosaic_uop_pkg::uop_id_t identity(input logic [31:0] gen_);
    mosaic_uop_pkg::uop_id_t id_;
    id_ = '0;
    id_.rob_gen = mosaic_uop_pkg::ROB_GEN_W'(gen_);
    id_.rob_index = mosaic_uop_pkg::ROB_INDEX_W'(gen_);
    return id_;
  endfunction
  logic lv, lr, sv, sr, pv, pr, po;
  logic lrr, srr;
  mosaic_uop_pkg::lsu_req_t lreq, sreq, preq;
  mosaic_uop_pkg::lsu_rsp_t presp;
  mosaic_uop_pkg::mem_req_t mreq;
  mosaic_uop_pkg::mem_rsp_t mrsp;
  mosaic_uop_pkg::uop_id_t rid;
  logic [SN*SW-1:0] sq_pay;
  logic [SC-1:0] sq_cnt;
  logic [LC-1:0] inflight;
  logic [63:0] query_addr, query_data;
  logic [2:0] query_size;
  logic query_valid, query_blocked;
  logic cv [1];
  mosaic_uop_pkg::uop_id_t ci [1];
  logic [PW-1:0] mid;
  logic [N-1:0] busy, live;
  logic set_valid, check_valid, own_valid, hit;
  logic [63:0] set_addr, check_addr, own_addr;
  logic [3:0] own_bytes;
  logic [mosaic_uop_pkg::TAG_W-1:0] rtag;
  logic [mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W-1:0] rgen;
  assign cv[0] = store_commit;
  assign ci[0] = identity(commit_gen);
  assign pv = sv || lv;
  always_comb begin
    preq = sv ? sreq : lreq;
    if (!sv && atomic_valid && mosaic_uop_pkg::uop_id_eq(lreq.id, identity(atomic_gen))) begin
      preq.is_lr = atomic_lr;
      preq.is_sc = atomic_sc;
      preq.store_data = store_data;
    end
  end
  assign sr = pr;
  assign lr = pr && !sv && !sq_inflight;
  assign mrsp.rdata = rsp_data;
  assign mrsp.fault = rsp_fault;
  assign mem_id = 32'(mid);
  assign mem_we = mreq.we;
  assign mem_addr = mreq.addr;
  assign mem_data = mreq.wdata;
  assign mem_strb = mreq.wstrb;
  assign pipes = 32'(N);
  assign busy_mask = 32'(busy);
  assign live_mask = 32'(live);
  assign sq_count = 32'(sq_cnt);
  assign lq_inflight = 32'(inflight);
  assign result_gen = 32'(rid.rob_gen);
  assign result_tag = 32'(rtag);
  assign result_dst_gen = 32'(rgen);

  mosaic_load_queue u_lq (
    .clk(clk), .rst(rst), .alloc_valid_i(load_valid), .alloc_ready_o(load_ready),
    .alloc_id_i(identity(load_gen)), .alloc_base_i(load_addr), .alloc_imm_i(64'd0),
    .alloc_size_i(3'd3), .alloc_signed_i(1'b0),
    .alloc_dst_tag_i(mosaic_uop_pkg::TAG_W'(load_gen)),
    .alloc_dst_gen_i(mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W'(load_gen+1)), .alloc_dst_x0_i(1'b0),
    .atomic_id_i(identity(atomic_gen)), .atomic_valid_i(atomic_valid), .flush_valid_i(flush),
    .spec_en_i(1'b0),
    .sq_entry_pay_i(sq_pay), .sq_count_i(sq_cnt), .sq_inflight_i(sq_inflight),
    .sq_query_addr_o(query_addr), .sq_query_size_o(query_size), .sq_query_valid_i(query_valid),
    .sq_query_data_i(query_data), .sq_query_blocked_i(query_blocked),
    .req_valid_o(lv), .req_ready_i(lr), .req_o(lreq), .rsp_valid_i(po && !pr_owner),
    .rsp_ready_o(lrr), .rsp_i(presp), .result_valid_o(result_valid), .result_ready_i(result_ready),
    .result_id_o(rid), .result_dst_tag_o(rtag), .result_dst_gen_o(rgen), .result_dst_x0_o(),
    .result_data_o(result_data), .result_cause_o(result_cause), .result_tval_o(result_tval),
    .result_fault_o(result_fault), .result_fwd_mask_o(result_mask),
    .violation_valid_o(), .violation_id_o(), .o_inflight_count(inflight),
    .o_count(), .o_occ(), .o_alloc_ctr(), .o_issue_ctr(), .o_rsp_ctr(), .o_done_ctr(),
    .o_blocked_ctr(), .o_fwd_byte_ctr(), .o_mem_byte_ctr(), .o_fault_ctr(),
    .o_query_mismatch_ctr(), .o_replay_ctr(), .o_last_fault_cause(), .o_last_fault_tval(),
    .fast_lq_en_i(1'b0), .fast_sq_fwd_ok_i(1'b0), .o_entry_pay(),
    .alloc2_ready_o(), .req2_valid_o(), .req2_o(), .rsp2_ready_o(),
    .result2_valid_o(), .result2_id_o(), .result2_dst_tag_o(), .result2_dst_gen_o(),
    .result2_dst_x0_o(), .result2_data_o(), .result2_cause_o(), .result2_tval_o(),
    .result2_fault_o(), .result2_fwd_mask_o()
  );
  mosaic_store_queue #(.COMMIT_LANES(1)) u_sq (
    .clk(clk), .rst(rst), .alloc_valid_i(store_valid), .alloc_ready_o(store_ready),
    .alloc_id_i(identity(store_gen)), .alloc_base_i(store_addr), .alloc_imm_i(64'd0),
    .alloc_size_i(3'd3), .alloc_addr_valid_i(1'b1), .alloc_data_i(store_data), .alloc_data_valid_i(1'b1), .alloc2_ready_o(),
    .fill_valid_i(1'b0), .fill_id_i('0), .fill_base_i(64'd0), .fill_imm_i(64'd0),
    .fill_addr_valid_i(1'b0), .fill_data_i(64'd0), .fill_data_valid_i(1'b0), .fill_hit_o(), .fill_stale_o(),
    .fill2_hit_o(), .fill2_stale_o(),
    .commit_valid_i(cv), .commit_id_i(ci), .commit_ok_o(), .commit_stale_o(),
    .squash_valid_i(flush), .squash_all_i(1'b1), .squash_from_index_i('0),
    .squash_tail_index_i('0), .squash_gen_i('0),
    .drain_req_valid_o(sv), .drain_req_ready_i(sr), .drain_req_o(sreq),
    .drain_rsp_valid_i(po && pr_owner), .drain_rsp_ready_o(srr), .drain_rsp_i(presp),
    .fwd_query_addr_i(query_addr), .fwd_query_size_i(query_size), .fwd_valid_o(query_valid),
    .fwd_data_o(query_data), .fwd_blocked_o(query_blocked), .o_drain_inflight(sq_inflight),
    .o_count(sq_cnt), .o_auth_cnt(), .o_occ(), .o_entry_authorised(),
    .o_alloc_ctr(), .o_fill_ctr(), .o_fill_stale_ctr(), .o_commit_ctr(), .o_commit_stale_ctr(),
    .o_drain_ctr(), .o_fault_ctr(), .o_squash_ctr(), .o_squash_spared_ctr(),
    .o_last_fault_tval(), .o_last_fault_cause(), .o_last_fault_id(), .o_entry_pay(sq_pay)
  );
  logic pr_owner;
  mosaic_lsu_pool u_pool (
    .clk(clk), .rst(rst), .flush_i(flush), .req_valid_i(pv && (sv || !sq_inflight)),
    .req_ready_o(pr), .req_i(preq), .req_dev_i(mosaic_uop_pkg::is_device_addr(preq.base)),
    .req_serial_i(preq.is_lr || preq.is_sc || preq.is_amo || preq.aq || preq.rl ||
                  mosaic_uop_pkg::is_device_addr(preq.base)), .owner_i(sv),
    .req_tval_i(preq.base), .pmp_deny_i(1'b0), .o_req_addr_o(),
    .req_pbmt_i(2'd0), .mem_req_pbmt_o(), .o_mem_vpn(), .o_mem_rob_index(),
    .rsp_valid_o(po), .rsp_ready_o(pr_owner ? srr : lrr), .rsp_o(presp), .owner_o(pr_owner),
    .mem_req_valid_o(mem_valid), .mem_req_ready_i(mem_ready), .mem_req_o(mreq), .mem_req_id_o(mid),
    .mem_rsp_valid_i(rsp_valid), .mem_rsp_ready_o(rsp_ready), .mem_rsp_i(mrsp), .mem_rsp_id_i(PW'(rsp_id)),
    .res_hit_i(hit), .res_set_valid_o(set_valid), .res_set_addr_o(set_addr),
    .res_check_valid_o(check_valid), .res_check_addr_o(check_addr), .res_consume_o(reservation_consume),
    .res_own_write_valid_o(own_valid), .res_own_write_addr_o(own_addr), .res_own_write_bytes_o(own_bytes),
    .o_busy(), .o_load_busy(), .o_pipe_busy(busy), .o_pipe_live(live),
    .o_pipe_txn_id(), .o_pipe_txn_dev(), .o_pipe_txn_kind(),
    .o_txn_ctr(), .o_misaligned_ctr(), .o_access_fault_ctr(), .o_lr_ctr(), .o_sc_ok_ctr(), .o_sc_fail_ctr()
  );
  mosaic_reservation u_res (
    .clk(clk), .rst(rst), .set_valid_i(set_valid), .set_addr_i(set_addr),
    .check_addr_i(check_addr), .check_valid_i(check_valid), .hit_o(hit),
    .own_write_valid_i(own_valid), .own_write_addr_i(own_addr), .own_write_bytes_i(own_bytes),
    .ext_write_valid_i(1'b0), .ext_write_addr_i(64'd0), .ext_write_bytes_i(4'd0),
    .flush_valid_i(flush), .consume_valid_i(reservation_consume), .valid_o(reservation_valid),
    .granule_o(), .set_ctr_o(reservation_sets), .clear_ctr_o(), .clear_ext_ctr_o(), .hit_ctr_o(), .miss_ctr_o()
  );
endmodule
