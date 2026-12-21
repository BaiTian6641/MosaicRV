// Physical LSU endpoints. Pipe identities are never reused until endpoint DONE
// has drained, including responses to transactions cancelled by a redirect.
`ifndef MOSAIC_LSU_POOL_SV_
`define MOSAIC_LSU_POOL_SV_
`include "mosaic_cfg_pkg.svh"
module mosaic_lsu_pool #(
    localparam int unsigned N = mosaic_cfg_pkg::MOSAIC_LSU_UNITS,
    localparam int unsigned PIPE_ID_W = (N <= 1) ? 1 : $clog2(N)
) (
    input logic clk, rst, flush_i,
    input logic req_valid_i,
    output logic req_ready_o,
    input mosaic_uop_pkg::lsu_req_t req_i,
    input logic req_dev_i, req_serial_i, owner_i,
    input logic [63:0] req_tval_i,
    input logic pmp_deny_i,
    output logic [63:0] o_req_addr_o,
    input logic [1:0] req_pbmt_i,
    output logic [1:0] mem_req_pbmt_o,
    output logic [26:0] o_mem_vpn,
    output logic [mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX-1:0] o_mem_rob_index,
    output logic rsp_valid_o,
    input logic rsp_ready_o,
    output mosaic_uop_pkg::lsu_rsp_t rsp_o,
    output logic owner_o,
    output logic mem_req_valid_o,
    input logic mem_req_ready_i,
    output mosaic_uop_pkg::mem_req_t mem_req_o,
    output logic [PIPE_ID_W-1:0] mem_req_id_o,
    input logic mem_rsp_valid_i,
    output logic mem_rsp_ready_o,
    input mosaic_uop_pkg::mem_rsp_t mem_rsp_i,
    input logic [PIPE_ID_W-1:0] mem_rsp_id_i,
    input logic res_hit_i,
    output logic res_set_valid_o,
    output logic [63:0] res_set_addr_o,
    output logic res_check_valid_o,
    output logic [63:0] res_check_addr_o,
    output logic res_consume_o,
    output logic res_own_write_valid_o,
    output logic [63:0] res_own_write_addr_o,
    output logic [3:0] res_own_write_bytes_o,
    output logic o_busy,
    output logic o_load_busy,
    output logic [N-1:0] o_pipe_busy, o_pipe_live,
    output mosaic_uop_pkg::uop_id_t o_pipe_txn_id [N],
    output logic [N-1:0] o_pipe_txn_dev,
    output logic [1:0] o_pipe_txn_kind [N],
    output logic [31:0] o_txn_ctr, o_misaligned_ctr, o_access_fault_ctr,
    output logic [31:0] o_lr_ctr, o_sc_ok_ctr, o_sc_fail_ctr,
    input  logic        fast_path_en_i = 1'b0,
    input  logic        req_pa_hi_valid_i = 1'b0,
    input  logic [60:0] req_pa_hi_dw_i = 61'd0
);
  logic [N-1:0] req_ready, rsp_valid, rsp_ready;
  logic [N-1:0] mem_valid, mem_ready, mem_rsp_ready;
  logic [N-1:0] set_valid, check_valid, consume, own_valid;
  logic [N-1:0] owner_q, serial_q;
  logic [N-1:0] txn_dev;
  mosaic_uop_pkg::lsu_rsp_t response [N];
  mosaic_uop_pkg::mem_req_t request [N];
  mosaic_uop_pkg::uop_id_t txn_id [N];
  logic [1:0] txn_kind [N];
  logic [63:0] set_addr [N], check_addr [N], own_addr [N];
  logic [3:0] own_bytes [N];
  logic [1:0] pbmt_q [N];
  logic [26:0] vpn_q [N];
  logic [31:0] txn_ctr [N], mis_ctr [N], fault_ctr [N];
  logic [31:0] lr_ctr [N], sc_ok_ctr [N], sc_fail_ctr [N];
  logic alloc_found, mem_found, rsp_found, serial_busy;
  logic [PIPE_ID_W-1:0] alloc_idx, mem_idx, rsp_idx;
  logic mem_hold_q, rsp_hold_q;
  logic [PIPE_ID_W-1:0] mem_hold_idx_q, rsp_hold_idx_q;

  generate
    if (N < 1 || N > 4) begin : g_invalid_count
      mosaic_lsu_pool_requires_one_or_two_pipes u_bad();
    end
    for (genvar p = 0; p < N; p++) begin : g_pipe
/* verilator lint_off PINCONNECTEMPTY */
      mosaic_lsu_endpoint u_endpoint (
        .clk(clk), .rst(rst), .flush_i(flush_i),
        .pipe_id_i(PIPE_ID_W'(p)), .o_pipe_id(), .o_live(o_pipe_live[p]),
        .req_valid_i(req_valid_i && req_ready_o && alloc_idx == PIPE_ID_W'(p)),
        .req_ready_o(req_ready[p]), .req_i(req_i), .req_dev_i(req_dev_i),
        .req_tval_i(req_tval_i), .pmp_deny_i(pmp_deny_i), .o_req_addr_o(),
        .rsp_valid_o(rsp_valid[p]), .rsp_ready_o(rsp_ready[p]), .rsp_o(response[p]),
        .mem_req_valid_o(mem_valid[p]), .mem_req_ready_i(mem_ready[p]), .mem_req_o(request[p]),
        .mem_rsp_valid_i(mem_rsp_valid_i && mem_rsp_id_i == PIPE_ID_W'(p)),
        .mem_rsp_ready_o(mem_rsp_ready[p]), .mem_rsp_i(mem_rsp_i),
        .res_hit_i(res_hit_i), .res_set_valid_o(set_valid[p]), .res_set_addr_o(set_addr[p]),
        .res_check_valid_o(check_valid[p]), .res_check_addr_o(check_addr[p]),
        .res_consume_o(consume[p]), .res_own_write_valid_o(own_valid[p]),
        .res_own_write_addr_o(own_addr[p]), .res_own_write_bytes_o(own_bytes[p]),
        .o_busy(o_pipe_busy[p]), .o_load_ctr(), .o_store_ctr(), .o_txn_ctr(txn_ctr[p]),
        .o_misaligned_ctr(mis_ctr[p]), .o_access_fault_ctr(fault_ctr[p]), .o_rsp_ctr(),
        .o_last_fault_cause(), .o_last_fault_tval(), .o_inflight_addr(), .o_inflight_size(),
        .o_txn_id(txn_id[p]), .o_txn_dev(txn_dev[p]), .o_txn_kind(txn_kind[p]),
        .o_lr_ctr(lr_ctr[p]), .o_sc_ok_ctr(sc_ok_ctr[p]), .o_sc_fail_ctr(sc_fail_ctr[p]),
        .fast_path_en_i(fast_path_en_i),
        .req_pa_hi_valid_i(req_pa_hi_valid_i),
        .req_pa_hi_dw_i(req_pa_hi_dw_i)
      );
/* verilator lint_on PINCONNECTEMPTY */
    end
  endgenerate

  always_comb begin
    alloc_found = 1'b0; alloc_idx = '0;
    mem_found = 1'b0; mem_idx = '0;
    rsp_found = 1'b0; rsp_idx = '0;
    serial_busy = |(serial_q & o_pipe_busy);
    for (int unsigned p = 0; p < N; p++) begin
      if (req_ready[p] && !o_pipe_busy[p] && !alloc_found) begin
        alloc_found = 1'b1; alloc_idx = PIPE_ID_W'(p);
      end
      if (mem_valid[p] && !mem_found) begin
        mem_found = 1'b1; mem_idx = PIPE_ID_W'(p);
      end
      if (rsp_valid[p] && !rsp_found) begin
        rsp_found = 1'b1; rsp_idx = PIPE_ID_W'(p);
      end
    end
    if (mem_hold_q) begin mem_idx = mem_hold_idx_q; mem_found = mem_valid[mem_hold_idx_q]; end
    if (rsp_hold_q) begin rsp_idx = rsp_hold_idx_q; rsp_found = rsp_valid[rsp_hold_idx_q]; end
  end
  // Readiness never participates in resource or completion selection.
  always_comb begin
    mem_ready = '0;
    rsp_ready = '0;
    if (mem_found) mem_ready[mem_idx] = mem_req_ready_i;
    if (rsp_found) rsp_ready[rsp_idx] = rsp_ready_o;
    mem_rsp_ready_o = 1'b0;
    for (int unsigned p = 0; p < N; p++) begin
      if (mem_rsp_id_i == PIPE_ID_W'(p)) mem_rsp_ready_o = mem_rsp_ready[p];
    end
  end
  assign req_ready_o = alloc_found && !flush_i && !serial_busy &&
                       (!req_serial_i || !(|o_pipe_busy));
  assign o_req_addr_o = req_i.base + req_i.imm;
  assign mem_req_valid_o = mem_found;
  assign mem_req_o = request[mem_idx];
  assign mem_req_id_o = mem_idx;
  assign rsp_valid_o = rsp_found;
  assign rsp_o = response[rsp_idx];
  assign owner_o = owner_q[rsp_idx];
  assign o_busy = |o_pipe_busy;
  assign o_load_busy = |(o_pipe_busy & ~owner_q);
  // Locality uses only the selected beat's virtual page and ROB lookup index.
  // Full architectural identities travel on the per-pipe tagged metadata.
  logic fast_pool_sel_c;
  assign fast_pool_sel_c = fast_path_en_i && req_valid_i && req_ready_o &&
                           mem_found && (mem_idx == alloc_idx) && !o_pipe_busy[alloc_idx];
  assign o_mem_rob_index = txn_id[mem_idx].rob_index;
  assign mem_req_pbmt_o = fast_pool_sel_c ? req_pbmt_i : pbmt_q[mem_idx];
  assign o_mem_vpn = fast_pool_sel_c ? req_tval_i[38:12] : vpn_q[mem_idx];
  always_comb begin
    res_set_valid_o = |set_valid;
    res_check_valid_o = |check_valid;
    res_consume_o = |consume;
    res_own_write_valid_o = |own_valid;
    res_set_addr_o = '0; res_check_addr_o = '0; res_own_write_addr_o = '0;
    res_own_write_bytes_o = '0;
    o_txn_ctr = '0; o_misaligned_ctr = '0; o_access_fault_ctr = '0;
    o_lr_ctr = '0; o_sc_ok_ctr = '0; o_sc_fail_ctr = '0;
    for (int unsigned p = 0; p < N; p++) begin
      o_pipe_txn_id[p] = txn_id[p];
      o_pipe_txn_dev[p] = txn_dev[p];
      o_pipe_txn_kind[p] = txn_kind[p];
      if (set_valid[p]) res_set_addr_o = set_addr[p];
      if (check_valid[p]) res_check_addr_o = check_addr[p];
      if (own_valid[p]) begin
        res_own_write_addr_o = own_addr[p];
        res_own_write_bytes_o = own_bytes[p];
      end
      o_txn_ctr = o_txn_ctr + txn_ctr[p];
      o_misaligned_ctr = o_misaligned_ctr + mis_ctr[p];
      o_access_fault_ctr = o_access_fault_ctr + fault_ctr[p];
      o_lr_ctr = o_lr_ctr + lr_ctr[p];
      o_sc_ok_ctr = o_sc_ok_ctr + sc_ok_ctr[p];
      o_sc_fail_ctr = o_sc_fail_ctr + sc_fail_ctr[p];
    end
  end
  always_ff @(posedge clk) begin
    if (rst) begin
      owner_q <= '0; serial_q <= '0;
      mem_hold_q <= 1'b0; rsp_hold_q <= 1'b0;
      mem_hold_idx_q <= '0; rsp_hold_idx_q <= '0;
    end else begin
      if (req_valid_i && req_ready_o) begin
        owner_q[alloc_idx] <= owner_i;
        serial_q[alloc_idx] <= req_serial_i;
        pbmt_q[alloc_idx] <= req_pbmt_i;
        vpn_q[alloc_idx] <= req_tval_i[38:12];
      end
      if (mem_req_valid_o && !mem_req_ready_i) begin
        mem_hold_q <= 1'b1; mem_hold_idx_q <= mem_idx;
      end
`ifdef MOSAIC_LSU_POOL_MUTANT_HOLD_WITHDRAWN
      if (mem_req_valid_o && mem_req_ready_i) mem_hold_q <= 1'b0;
`else
      if ((mem_req_valid_o && mem_req_ready_i) ||
          (mem_hold_q && !mem_valid[mem_hold_idx_q])) mem_hold_q <= 1'b0;
`endif
      if (rsp_valid_o && !rsp_ready_o) begin
        rsp_hold_q <= 1'b1; rsp_hold_idx_q <= rsp_idx;
      end
      if (rsp_valid_o && rsp_ready_o) rsp_hold_q <= 1'b0;
      // Flush alone cannot release an accepted beat's owner. A cancelled,
      // unaccepted request releases memory selection only when it withdraws.
    end
  end
endmodule
`endif
