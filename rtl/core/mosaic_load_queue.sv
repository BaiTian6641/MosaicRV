// Ordered load queue with issue-time forwarding snapshots and tagged completion.
`ifndef MOSAIC_LOAD_QUEUE_SV_
`define MOSAIC_LOAD_QUEUE_SV_
`default_nettype none
`include "mosaic_cfg_pkg.svh"
module mosaic_load_queue #(
    localparam int unsigned ENTRIES = mosaic_cfg_pkg::MOSAIC_LQ_ENTRIES,
    localparam int unsigned SQ_ENTRIES = mosaic_cfg_pkg::MOSAIC_SQ_ENTRIES,
    localparam int unsigned XLEN = mosaic_cfg_pkg::MOSAIC_XLEN,
    localparam int unsigned ROB_GEN_W = mosaic_uop_pkg::ROB_GEN_W,
    localparam int unsigned ROB_INDEX_W = mosaic_uop_pkg::ROB_INDEX_W,
    localparam int unsigned ROB_ENTRIES = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES,
    localparam int unsigned ROB_OCC_W = $clog2(ROB_ENTRIES + 1),
    localparam int unsigned UOP_INDEX_W = mosaic_uop_pkg::UOP_INDEX_W,
    localparam int unsigned ID_W = $bits(mosaic_uop_pkg::uop_id_t),
    localparam int unsigned CNT_W = $clog2(ENTRIES + 1),
    localparam int unsigned IDX_W = (ENTRIES <= 1) ? 1 : $clog2(ENTRIES),
    localparam int unsigned SQ_CNT_W = $clog2(SQ_ENTRIES + 1),
    localparam int unsigned BYTES = XLEN / 8,
    localparam int unsigned TAG_W = mosaic_uop_pkg::TAG_W,
    localparam int unsigned IGEN_W = mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W,
    localparam int unsigned SQ_OFF_DATA_VALID = 0,
    localparam int unsigned SQ_OFF_ADDR_VALID = 1,
    localparam int unsigned SQ_OFF_DATA = 2,
    localparam int unsigned SQ_OFF_SIZE = SQ_OFF_DATA + XLEN,
    localparam int unsigned SQ_OFF_IMM = SQ_OFF_SIZE + 3,
    localparam int unsigned SQ_OFF_BASE = SQ_OFF_IMM + XLEN,
    localparam int unsigned SQ_OFF_ID = SQ_OFF_BASE + XLEN,
    localparam int unsigned SQ_ENTRY_W = SQ_OFF_ID + ID_W,
    localparam int unsigned OFF_SIZE = 0,
    localparam int unsigned OFF_SIGNED = 3,
    localparam int unsigned OFF_IMM = 4,
    localparam int unsigned OFF_BASE = OFF_IMM + XLEN,
    localparam int unsigned OFF_ID = OFF_BASE + XLEN,
    localparam int unsigned ENTRY_W = OFF_ID + ID_W
) (
    input logic clk, rst,
    input logic alloc_valid_i,
    output logic alloc_ready_o,
    input mosaic_uop_pkg::uop_id_t alloc_id_i,
    input logic [XLEN-1:0] alloc_base_i, alloc_imm_i,
    input logic [2:0] alloc_size_i,
    input logic alloc_signed_i,
    input logic [TAG_W-1:0] alloc_dst_tag_i,
    input logic [IGEN_W-1:0] alloc_dst_gen_i,
    input logic alloc_dst_x0_i,
    input mosaic_uop_pkg::uop_id_t atomic_id_i,
    input logic atomic_valid_i, flush_valid_i,
    input logic spec_en_i,
    input logic [SQ_ENTRIES*SQ_ENTRY_W-1:0] sq_entry_pay_i,
    input logic [SQ_CNT_W-1:0] sq_count_i,
    input logic sq_inflight_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input logic [XLEN-1:0] sq_inflight_pa_i = {XLEN{1'b0}},
    /* verilator lint_on UNUSEDSIGNAL */
    input logic sq_inflight_blk_all_i = 1'b1,
    output logic [XLEN-1:0] sq_query_addr_o,
    output logic [2:0] sq_query_size_o,
    input logic sq_query_valid_i,
    input logic [XLEN-1:0] sq_query_data_i,
    input logic sq_query_blocked_i,
    output logic req_valid_o,
    input logic req_ready_i,
    output mosaic_uop_pkg::lsu_req_t req_o,
    input logic rsp_valid_i,
    output logic rsp_ready_o,
    input mosaic_uop_pkg::lsu_rsp_t rsp_i,
    output logic result_valid_o,
    input logic result_ready_i,
    output mosaic_uop_pkg::uop_id_t result_id_o,
    output logic [TAG_W-1:0] result_dst_tag_o,
    output logic [IGEN_W-1:0] result_dst_gen_o,
    output logic result_dst_x0_o,
    output logic [XLEN-1:0] result_data_o, result_cause_o, result_tval_o,
    output logic result_fault_o,
    output logic [BYTES-1:0] result_fwd_mask_o,
    output logic violation_valid_o,
    output mosaic_uop_pkg::uop_id_t violation_id_o,
    output logic [CNT_W-1:0] o_count, o_inflight_count,
    output logic [ENTRIES-1:0] o_occ,
    output logic [31:0] o_alloc_ctr, o_issue_ctr, o_rsp_ctr, o_done_ctr,
    output logic [31:0] o_blocked_ctr, o_fwd_byte_ctr, o_mem_byte_ctr,
    output logic [31:0] o_fault_ctr, o_query_mismatch_ctr, o_replay_ctr,
    output logic [XLEN-1:0] o_last_fault_cause, o_last_fault_tval,
    input  logic fast_lq_en_i = 1'b0,
    input  logic fast_sq_fwd_ok_i = 1'b0,
    output logic [ENTRIES*ENTRY_W-1:0] o_entry_pay,
    // Optional dual-port LQ extension (default-off for legacy/W1/W2 bit-exactness)
    input  logic dual_lq_en_i = 1'b0,
    input  logic alloc2_valid_i = 1'b0,
    output logic alloc2_ready_o,
    input  mosaic_uop_pkg::uop_id_t alloc2_id_i = '0,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [XLEN-1:0] alloc2_base_i = {XLEN{1'b0}}, alloc2_imm_i = {XLEN{1'b0}},
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [2:0] alloc2_size_i = 3'd0,
    input  logic alloc2_signed_i = 1'b0,
    input  logic [TAG_W-1:0] alloc2_dst_tag_i = {TAG_W{1'b0}},
    input  logic [IGEN_W-1:0] alloc2_dst_gen_i = {IGEN_W{1'b0}},
    input  logic alloc2_dst_x0_i = 1'b0,
    output logic req2_valid_o,
    input  logic req2_ready_i = 1'b0,
    output mosaic_uop_pkg::lsu_req_t req2_o,
    input  logic rsp2_valid_i = 1'b0,
    output logic rsp2_ready_o,
    input  mosaic_uop_pkg::lsu_rsp_t rsp2_i = '0,
    output logic result2_valid_o,
    input  logic result2_ready_i = 1'b0,
    output mosaic_uop_pkg::uop_id_t result2_id_o,
    output logic [TAG_W-1:0] result2_dst_tag_o,
    output logic [IGEN_W-1:0] result2_dst_gen_o,
    output logic result2_dst_x0_o,
    output logic [XLEN-1:0] result2_data_o, result2_cause_o, result2_tval_o,
    output logic result2_fault_o,
    output logic [BYTES-1:0] result2_fwd_mask_o,
    input  logic [2:0] sq_inflight_size_i = 3'd3,
    input  logic       sq_inflight_exact_en_i = 1'b0,
    input  logic                   pflush_valid_i = 1'b0,
    input  logic [ROB_INDEX_W-1:0] pflush_head_i  = '0,
    input  logic [ROB_OCC_W-1:0]   pflush_keep_i  = '0,
    input  logic                   use_rob_age_i  = 1'b0,
    input  logic [SQ_CNT_W-1:0]    sq_auth_cnt_i  = '0,
    // Wave 12A: Out-of-order result handoff + zero-bubble Tile-L0 hit completion
    input  logic                   ooo_wb_en_i    = 1'b0,
    input  logic                   l0_hit0_i      = 1'b0,
    input  logic [XLEN-1:0]        l0_data0_i     = '0,
    input  logic                   l0_hit1_i      = 1'b0,
    input  logic [XLEN-1:0]        l0_data1_i     = '0,
    // Wave 12E-1: Zero-bubble registered-response bypass (eliminates result_q bubble on SYNC_DATA_RD=1 L0/L1D hits)
    input  logic                   rsp_bypass_en_i = 1'b0
);
  generate
    if (ENTRIES < 2 || SQ_ENTRIES < 2) begin : g_bad_entries
      mosaic_load_queue_contract_violation u_entries();
    end
  endgenerate
  typedef struct packed {
    logic [XLEN-1:0] data, cause, tval;
    logic fault;
  } completion_t;
  typedef struct packed {
    mosaic_uop_pkg::uop_id_t id;
    logic [XLEN-1:0] base, imm, ea;
    logic [2:0] size;
    logic signed_;
    logic [TAG_W-1:0] dst_tag;
    logic [IGEN_W-1:0] dst_gen;
    logic dst_x0, issued, done, serial, result_sent;
    logic replayed, replay_pending, spec_bypassed;
    logic [BYTES-1:0] fwd_mask;
    logic [XLEN-1:0] fwd_data;
    logic [BYTES*ID_W-1:0] fwd_src_id;
    completion_t response;
  } entry_t;
  typedef struct packed {
    mosaic_uop_pkg::uop_id_t id;
    logic [TAG_W-1:0] dst_tag;
    logic [IGEN_W-1:0] dst_gen;
    logic dst_x0, fault;
    logic [XLEN-1:0] data, cause, tval;
    logic [BYTES-1:0] fwd_mask;
  } result_t;
  entry_t ent_q [ENTRIES], ent_rsp_d [ENTRIES], ent_pre_d [ENTRIES], ent_post_d [ENTRIES], ent_d [ENTRIES];
  /* verilator lint_off UNUSEDSIGNAL */
  entry_t res0_next_c, res1_next_c;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [CNT_W-1:0] count_q, count_d;
  logic issue_found_c, issue2_found_c, rsp_found_c, rsp2_found_c, older_serial_c;
  logic [IDX_W-1:0] issue_idx_c, issue2_idx_c, rsp_idx_c, rsp2_idx_c;
  logic [XLEN-1:0] issue_addr_c, issue2_addr_c;
  logic issue_atomic_c, issue_device_c, blocked_c, older_addr_unknown_c, head_older_addr_unknown_c;
  logic issue2_atomic_c, issue2_device_c, blocked2_c, older2_addr_unknown_c, head1_older_addr_unknown_c;
  logic [BYTES-1:0] fwd_mask_c, missing_c, fwd2_mask_c, missing2_c;
  logic [XLEN-1:0] fwd_data_c, fwd2_data_c;
  logic [BYTES*ID_W-1:0] fwd_src_id_c, fwd2_src_id_c;
  logic [ENTRIES-1:0] raw_violation_c, violation_c;
  logic [7:0] replay_inc_c, rollback_fwd_bytes_c, rollback_mem_bytes_c;
  logic q_valid_c, q_blocked_c, q_mismatch_c;
  logic [XLEN-1:0] q_data_c;
  logic issue_accept_c, issue2_accept_c, complete_c, complete2_c, handoff_c, handoff0_c, handoff1_c;
  logic l0_direct0_c, l0_direct1_c;
  logic res0_bypass_v, res1_bypass_v;
  logic [XLEN-1:0] l0_merged0_c, l0_ext0_c, l0_merged1_c, l0_ext1_c;
  logic [3:0] l0_fwd0_bytes_c, l0_mem0_bytes_c, l0_fwd1_bytes_c, l0_mem1_bytes_c;
  logic [ENTRIES-1:0] ooo_elig_c;
  logic ooo_byp0_v, ooo_byp1_v;
  logic [IDX_W-1:0] ooo_byp0_idx, ooo_byp1_idx;
  logic ooo_sel0_v, ooo_sel1_v;
  logic [IDX_W-1:0] ooo_sel0_idx, ooo_sel1_idx;
  logic pop0_eff_c, pop1_eff_c, res0_fire_c, res1_fire_c;
  logic fast_head_complete_c, fast_head2_complete_c, fast_sq_fwd_c, fast_sq_fwd_ooo_c;
  logic fast_sq_fwd2_ooo_c, all_bytes_fwd_c, all_bytes_fwd2_c, issue_aligned_c, issue2_aligned_c;
  logic [XLEN-1:0] fast_sq_data_c, fast_sq_data2_c;
  logic [XLEN-1:0] merged_c, extended_c, merged2_c, extended2_c;
  logic [BYTES-1:0] response_mask_c, response2_mask_c;
  logic [3:0] fwd_bytes_c, mem_bytes_c, fwd2_bytes_c, mem2_bytes_c;
  logic result_valid_q, result2_valid_q;
  result_t result_q, result2_q;
  // In conservative mode (spec_en_i == 0), unavailable store bytes prevent the
  // initial issue. In speculative disambiguation mode (spec_en_i == 1), a load
  // that has not yet replayed may bypass older unknown-address stores and is
  // replayed once if a late store address resolves to alias it.
  logic offer_q;

  function automatic logic older(input logic [ROB_GEN_W-1:0] store_gen, load_gen,
                                 input logic [UOP_INDEX_W-1:0] store_uop, load_uop);
    logic [ROB_GEN_W-1:0] gap;
    gap = load_gen - store_gen;
    older = store_gen == load_gen
        ? store_uop < load_uop
        : ((gap != '0) && !gap[ROB_GEN_W-1]);
  endfunction
  function automatic logic [ROB_OCC_W-1:0] lq_rob_dist(input logic [ROB_INDEX_W-1:0] idx);
    if (idx >= pflush_head_i) lq_rob_dist = ROB_OCC_W'(idx) - ROB_OCC_W'(pflush_head_i);
    else                      lq_rob_dist = (ROB_OCC_W'(ROB_ENTRIES) - ROB_OCC_W'(pflush_head_i)) + ROB_OCC_W'(idx);
  endfunction
  function automatic logic sq_is_older(
      input logic [SQ_CNT_W-1:0]    sq_pos,
      input logic [ROB_INDEX_W-1:0] store_ridx,
      input logic [ROB_GEN_W-1:0]   store_gen,
      input logic [UOP_INDEX_W-1:0] store_uop,
      input logic [ROB_INDEX_W-1:0] load_ridx,
      input logic [ROB_GEN_W-1:0]   load_gen,
      input logic [UOP_INDEX_W-1:0] load_uop
  );
    logic [ROB_OCC_W-1:0] s_dist, l_dist;
    if (!use_rob_age_i) begin
      sq_is_older = older(store_gen, load_gen, store_uop, load_uop);
    end else if (sq_pos < sq_auth_cnt_i) begin
      // Retired/authorised stores in SQ are strictly older than every speculative load in LQ.
      sq_is_older = 1'b1;
    end else begin
      s_dist = lq_rob_dist(store_ridx);
      l_dist = lq_rob_dist(load_ridx);
      sq_is_older = (s_dist < l_dist) || ((s_dist == l_dist) && (store_uop < load_uop));
    end
  endfunction
  function automatic logic lq_pflush_drop(input logic [ROB_INDEX_W-1:0] idx);
    lq_pflush_drop = pflush_valid_i && !flush_valid_i && (lq_rob_dist(idx) >= pflush_keep_i);
  endfunction
  function automatic logic covers(input logic [XLEN-1:0] addr,
                                  input logic [2:0] size,
                                  input logic [XLEN-1:0] byte_addr);
`ifdef MOSAIC_LQ_MUTANT_ALIGNED_WORD_ONLY
    covers = addr[XLEN-1:3] == byte_addr[XLEN-1:3];
`else
    covers = byte_addr >= addr && byte_addr < addr + mosaic_uop_pkg::size_bytes(size);
`endif
  endfunction
  function automatic logic [XLEN-1:0] extend_value(input logic [XLEN-1:0] value,
                                                   input logic [2:0] size,
                                                   input logic sign_);
    case (size)
      mosaic_pkg::SZ_BYTE: extend_value = sign_ ? {{56{value[7]}},value[7:0]} : {56'd0,value[7:0]};
      mosaic_pkg::SZ_HALF: extend_value = sign_ ? {{48{value[15]}},value[15:0]} : {48'd0,value[15:0]};
      mosaic_pkg::SZ_WORD: extend_value = sign_ ? {{32{value[31]}},value[31:0]} : {32'd0,value[31:0]};
      default: extend_value = value;
    endcase
  endfunction

  // Pre-compute each SQ entry's effective address once (SQ_ENTRIES adders
  // total instead of repeating base+imm inside ENTRIES x SQ_ENTRIES loops).
  logic [XLEN-1:0] sq_ea_c [0:SQ_ENTRIES-1];
  always_comb begin
    for (int unsigned j = 0; j < SQ_ENTRIES; j++) begin
      sq_ea_c[j] = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_BASE +: XLEN] +
                   sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_IMM +: XLEN];
    end
  end

  always_comb begin
    issue_found_c = 1'b0;
    issue_idx_c = '0;
    issue2_found_c = 1'b0;
    issue2_idx_c = '0;
    rsp_found_c = 1'b0;
    rsp_idx_c = '0;
    rsp2_found_c = 1'b0;
    rsp2_idx_c = '0;
    older_serial_c = 1'b0;
    o_inflight_count = '0;
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      if (CNT_W'(i) < count_q) begin
        if (ent_q[i].issued && !ent_q[i].done)
          o_inflight_count = o_inflight_count + CNT_W'(1);
        if (!ent_q[i].issued && !older_serial_c) begin
          if (!issue_found_c) begin
            issue_idx_c = IDX_W'(i);
            issue_found_c = 1'b1;
          end else if (dual_lq_en_i && !issue2_found_c &&
                       !ent_q[i].serial &&
                       !mosaic_uop_pkg::is_device_addr(ent_q[i].ea) &&
                       !(atomic_valid_i && mosaic_uop_pkg::uop_id_eq(ent_q[i].id, atomic_id_i))) begin
            issue2_idx_c = IDX_W'(i);
            issue2_found_c = 1'b1;
          end
        end
        if (ent_q[i].serial || mosaic_uop_pkg::is_device_addr(ent_q[i].ea) ||
            (atomic_valid_i && mosaic_uop_pkg::uop_id_eq(ent_q[i].id, atomic_id_i)))
          older_serial_c = 1'b1;
        if (ent_q[i].issued && !ent_q[i].done &&
            mosaic_uop_pkg::uop_id_eq(ent_q[i].id, rsp_i.id)) begin
          rsp_idx_c = IDX_W'(i);
          rsp_found_c = 1'b1;
        end
        if (dual_lq_en_i && rsp2_valid_i && ent_q[i].issued && !ent_q[i].done &&
            mosaic_uop_pkg::uop_id_eq(ent_q[i].id, rsp2_i.id)) begin
          rsp2_idx_c = IDX_W'(i);
          rsp2_found_c = 1'b1;
        end
      end
    end
`ifdef MOSAIC_LQ_MUTANT_RESPONSE_HEAD
    rsp_idx_c = '0;
`endif
  end
  assign issue_addr_c = ent_q[issue_idx_c].ea;
  assign issue_atomic_c = atomic_valid_i &&
                          mosaic_uop_pkg::uop_id_eq(ent_q[issue_idx_c].id, atomic_id_i);
  assign issue_device_c = mosaic_uop_pkg::is_device_addr(issue_addr_c);
  assign sq_query_addr_o = issue_addr_c;
  assign sq_query_size_o = ent_q[issue_idx_c].size;
  assign issue2_addr_c = ent_q[issue2_idx_c].ea;
  assign issue2_atomic_c = atomic_valid_i &&
                           mosaic_uop_pkg::uop_id_eq(ent_q[issue2_idx_c].id, atomic_id_i);
  assign issue2_device_c = mosaic_uop_pkg::is_device_addr(issue2_addr_c);

  always_comb begin
    fwd_mask_c = '0;
    fwd_data_c = '0;
    fwd_src_id_c = '0;
    missing_c = '0;
    fwd2_mask_c = '0;
    fwd2_data_c = '0;
    fwd2_src_id_c = '0;
    missing2_c = '0;
    older_addr_unknown_c = 1'b0;
    older2_addr_unknown_c = 1'b0;
    head_older_addr_unknown_c = 1'b0;
    head1_older_addr_unknown_c = 1'b0;
    q_valid_c = 1'b0;
    q_blocked_c = 1'b0;
    q_data_c = '0;
    for (int unsigned j = 0; j < SQ_ENTRIES; j++) begin
      logic [ID_W-1:0] store_id_raw;
      logic [ROB_INDEX_W-1:0] store_ridx;
      logic [ROB_GEN_W-1:0] store_gen;
      logic [UOP_INDEX_W-1:0] store_uop;
      logic [XLEN-1:0] addr, data_;
      logic [2:0] size_;
      logic av, dv, is_older, is_older2, is_older_head, is_older_head1;
      store_id_raw = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_ID +: ID_W];
      store_ridx = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_ID+UOP_INDEX_W+ROB_GEN_W +: ROB_INDEX_W];
      store_gen = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_ID+UOP_INDEX_W +: ROB_GEN_W];
      store_uop = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_ID +: UOP_INDEX_W];
      addr = sq_ea_c[j];
      data_ = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_DATA +: XLEN];
      size_ = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_SIZE +: 3];
      av = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_ADDR_VALID];
      dv = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_DATA_VALID];
`ifdef MOSAIC_LQ_MUTANT_YOUNGER_FORWARDS
      is_older = 1'b1;
      is_older2 = 1'b1;
      is_older_head = 1'b1;
      is_older_head1 = 1'b1;
`else
      is_older = sq_is_older(SQ_CNT_W'(j), store_ridx, store_gen, store_uop,
                             ent_q[issue_idx_c].id.rob_index, ent_q[issue_idx_c].id.rob_gen, ent_q[issue_idx_c].id.uop_index);
      is_older2 = sq_is_older(SQ_CNT_W'(j), store_ridx, store_gen, store_uop,
                              ent_q[issue2_idx_c].id.rob_index, ent_q[issue2_idx_c].id.rob_gen, ent_q[issue2_idx_c].id.uop_index);
      is_older_head = sq_is_older(SQ_CNT_W'(j), store_ridx, store_gen, store_uop,
                                  ent_q[0].id.rob_index, ent_q[0].id.rob_gen, ent_q[0].id.uop_index);
      is_older_head1 = sq_is_older(SQ_CNT_W'(j), store_ridx, store_gen, store_uop,
                                   ent_q[1].id.rob_index, ent_q[1].id.rob_gen, ent_q[1].id.uop_index);
`endif
      if (SQ_CNT_W'(j) < sq_count_i && !mosaic_uop_pkg::is_device_addr(addr)) begin
        if (!av) begin
          q_blocked_c = 1'b1;
          if (is_older) older_addr_unknown_c = 1'b1;
          if (is_older2) older2_addr_unknown_c = 1'b1;
          if (is_older_head) head_older_addr_unknown_c = 1'b1;
          if (is_older_head1) head1_older_addr_unknown_c = 1'b1;
        end
        if (av && dv && !size_[2] && addr[XLEN-1:3] == issue_addr_c[XLEN-1:3] &&
            {1'b0,addr[2:0]} <= {1'b0,issue_addr_c[2:0]} &&
            4'({1'b0,issue_addr_c[2:0]}) + 4'(mosaic_uop_pkg::size_bytes(ent_q[issue_idx_c].size)) <=
            4'({1'b0,addr[2:0]}) + 4'(mosaic_uop_pkg::size_bytes(size_))) begin
          q_valid_c = 1'b1;
          q_data_c = data_ << {addr[2:0],3'b000};
        end
        for (int unsigned b = 0; b < BYTES; b++) begin
          if (av && is_older && covers(addr,size_,issue_addr_c + XLEN'(b)) &&
              64'(b) < mosaic_uop_pkg::size_bytes(ent_q[issue_idx_c].size) &&
              !issue_atomic_c && !issue_device_c) begin
            fwd_mask_c[b] = dv && !size_[2];
            missing_c[b] = !dv || size_[2];
            fwd_data_c[b*8 +: 8] =
                8'(data_ >> {3'(issue_addr_c + XLEN'(b) - addr), 3'b000});
            fwd_src_id_c[b*ID_W +: ID_W] = store_id_raw;
          end
          if (dual_lq_en_i && av && is_older2 && covers(addr,size_,issue2_addr_c + XLEN'(b)) &&
              64'(b) < mosaic_uop_pkg::size_bytes(ent_q[issue2_idx_c].size) &&
              !issue2_atomic_c && !issue2_device_c) begin
            fwd2_mask_c[b] = dv && !size_[2];
            missing2_c[b] = !dv || size_[2];
            fwd2_data_c[b*8 +: 8] =
                8'(data_ >> {3'(issue2_addr_c + XLEN'(b) - addr), 3'b000});
            fwd2_src_id_c[b*ID_W +: ID_W] = store_id_raw;
          end
        end
      end
    end
`ifdef MOSAIC_LQ_MUTANT_MEMORY_OVER_STORE
    fwd_mask_c  = '0;
    fwd2_mask_c = '0;
`endif
  end
`ifdef MOSAIC_LQ_MUTANT_IGNORE_BLOCK
  assign blocked_c  = |missing_c;
  assign blocked2_c = |missing2_c;
`else
  assign blocked_c = (spec_en_i && !ent_q[issue_idx_c].replayed)
      ? (|missing_c)
      : ((spec_en_i ? older_addr_unknown_c : sq_query_blocked_i) || (|missing_c));
  assign blocked2_c = (spec_en_i && !ent_q[issue2_idx_c].replayed)
      ? (|missing2_c)
      : (older2_addr_unknown_c || (|missing2_c));
`endif
  assign q_mismatch_c = sq_query_valid_i != q_valid_c || sq_query_blocked_i != q_blocked_c ||
                        (q_valid_c && sq_query_data_i != q_data_c);

  always_comb begin
    raw_violation_c = '0;
    violation_c = '0;
    violation_valid_o = 1'b0;
    violation_id_o = '0;
    replay_inc_c = '0;
    rollback_fwd_bytes_c = '0;
    rollback_mem_bytes_c = '0;
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      logic [XLEN-1:0] laddr;
      laddr = ent_q[i].ea;
      for (int unsigned j = 0; j < SQ_ENTRIES; j++) begin
        logic [ROB_INDEX_W-1:0] sridx;
        logic [ROB_GEN_W-1:0] sgen;
        logic [UOP_INDEX_W-1:0] suop;
        logic [XLEN-1:0] saddr;
        logic [2:0] ssize;
        logic sav, is_older_store;
        sridx = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_ID+UOP_INDEX_W+ROB_GEN_W +: ROB_INDEX_W];
        sgen = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_ID+UOP_INDEX_W +: ROB_GEN_W];
        suop = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_ID +: UOP_INDEX_W];
        saddr = sq_ea_c[j];
        ssize = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_SIZE +: 3];
        sav = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_ADDR_VALID];
        is_older_store = sq_is_older(SQ_CNT_W'(j), sridx, sgen, suop,
                                     ent_q[i].id.rob_index, ent_q[i].id.rob_gen, ent_q[i].id.uop_index);
        for (int unsigned b = 0; b < BYTES; b++) begin
          logic byte_cov;
          logic [ROB_INDEX_W-1:0] snap_ridx;
          logic [ROB_GEN_W-1:0] snap_gen;
          logic [UOP_INDEX_W-1:0] snap_uop;
          logic snap_older;
          snap_ridx = ent_q[i].fwd_src_id[b*ID_W+UOP_INDEX_W+ROB_GEN_W +: ROB_INDEX_W];
          snap_gen = ent_q[i].fwd_src_id[b*ID_W+UOP_INDEX_W +: ROB_GEN_W];
          snap_uop = ent_q[i].fwd_src_id[b*ID_W +: UOP_INDEX_W];
          snap_older = 1'b0;
`ifdef MOSAIC_LQ_MUTANT_ALWAYS_REPLAY_LATE
          byte_cov = 1'b1;
`elsif MOSAIC_LQ_MUTANT_ALIAS_BYTE0_ONLY
          byte_cov = (b == 0) && covers(saddr, ssize, laddr);
`else
          byte_cov = covers(saddr, ssize, laddr + XLEN'(b));
`endif
          if (CNT_W'(i) < count_q && ent_q[i].issued && ent_q[i].spec_bypassed &&
              !ent_q[i].replay_pending && !ent_q[i].serial && !flush_valid_i && !pflush_valid_i &&
              SQ_CNT_W'(j) < sq_count_i && sav && is_older_store &&
              !mosaic_uop_pkg::is_device_addr(saddr) &&
              byte_cov && 64'(b) < mosaic_uop_pkg::size_bytes(ent_q[i].size)) begin
            if (use_rob_age_i) begin
              snap_older = (lq_rob_dist(snap_ridx) < lq_rob_dist(sridx)) ||
                           ((lq_rob_dist(snap_ridx) == lq_rob_dist(sridx)) && (snap_uop < suop));
            end else begin
              snap_older = older(snap_gen, sgen, snap_uop, suop);
            end
            if (!ent_q[i].fwd_mask[b] || snap_older) begin
              raw_violation_c[i] = 1'b1;
            end
          end
        end
      end
`ifdef MOSAIC_LQ_MUTANT_NO_LATE_ALIAS_REPLAY
      raw_violation_c[i] = 1'b0;
`endif
      if (raw_violation_c[i] && !violation_valid_o) begin
        violation_valid_o = 1'b1;
        violation_id_o = ent_q[i].id;
      end
      if (raw_violation_c[i]) begin
        violation_c[i] = 1'b1;
      end else if (violation_valid_o && CNT_W'(i) < count_q && ent_q[i].issued &&
                   !ent_q[i].replay_pending && !ent_q[i].serial &&
                   !flush_valid_i && !pflush_valid_i) begin
`ifndef MOSAIC_LQ_MUTANT_REPLAY_LOAD_ONLY
        violation_c[i] = 1'b1;
`endif
      end
      if (violation_c[i]) begin
        replay_inc_c = replay_inc_c + 8'd1;
        if (ent_q[i].done && !ent_q[i].response.fault) begin
          for (int unsigned b = 0; b < BYTES; b++) begin
            if (64'(b) < mosaic_uop_pkg::size_bytes(ent_q[i].size)) begin
              if (ent_q[i].fwd_mask[b]) rollback_fwd_bytes_c = rollback_fwd_bytes_c + 8'd1;
              else rollback_mem_bytes_c = rollback_mem_bytes_c + 8'd1;
            end
          end
        end
      end
    end
  end

  always_comb begin
    all_bytes_fwd_c = !ent_q[issue_idx_c].size[2];
    for (int unsigned b = 0; b < BYTES; b++) begin
      if ((64'(b) < mosaic_uop_pkg::size_bytes(ent_q[issue_idx_c].size)) && !fwd_mask_c[b]) begin
        all_bytes_fwd_c = 1'b0;
      end
    end
    case (ent_q[issue_idx_c].size)
      mosaic_pkg::SZ_BYTE:   issue_aligned_c = 1'b1;
      mosaic_pkg::SZ_HALF:   issue_aligned_c = (issue_addr_c[0]   == 1'b0);
      mosaic_pkg::SZ_WORD:   issue_aligned_c = (issue_addr_c[1:0] == 2'b00);
      mosaic_pkg::SZ_DBL:    issue_aligned_c = (issue_addr_c[2:0] == 3'b000);
      default:               issue_aligned_c = 1'b0;
    endcase
    fast_sq_data_c = extend_value(fwd_data_c, ent_q[issue_idx_c].size, ent_q[issue_idx_c].signed_);

    all_bytes_fwd2_c = !ent_q[issue2_idx_c].size[2];
    for (int unsigned b = 0; b < BYTES; b++) begin
      if ((64'(b) < mosaic_uop_pkg::size_bytes(ent_q[issue2_idx_c].size)) && !fwd2_mask_c[b]) begin
        all_bytes_fwd2_c = 1'b0;
      end
    end
    case (ent_q[issue2_idx_c].size)
      mosaic_pkg::SZ_BYTE:   issue2_aligned_c = 1'b1;
      mosaic_pkg::SZ_HALF:   issue2_aligned_c = (issue2_addr_c[0]   == 1'b0);
      mosaic_pkg::SZ_WORD:   issue2_aligned_c = (issue2_addr_c[1:0] == 2'b00);
      mosaic_pkg::SZ_DBL:    issue2_aligned_c = (issue2_addr_c[2:0] == 3'b000);
      default:               issue2_aligned_c = 1'b0;
    endcase
    fast_sq_data2_c = extend_value(fwd2_data_c, ent_q[issue2_idx_c].size, ent_q[issue2_idx_c].signed_);
  end

  assign fast_sq_fwd_c = fast_sq_fwd_ok_i && issue_found_c && (issue_idx_c == '0) &&
                         !ent_q[0].done && !ent_q[0].issued &&
                         !issue_atomic_c && !issue_device_c &&
                         !blocked_c && !older_addr_unknown_c && !offer_q &&
                         !flush_valid_i && !pflush_valid_i && !violation_c[0] &&
                         (!result_valid_q || result_ready_i) &&
                         all_bytes_fwd_c && issue_aligned_c &&
                         mosaic_cfg_pkg::mosaic_pa_cacheable(issue_addr_c);

  assign fast_sq_fwd_ooo_c = fast_sq_fwd_ok_i && issue_found_c && (issue_idx_c != '0) &&
                             !ent_q[issue_idx_c].done && !ent_q[issue_idx_c].issued &&
                             !issue_atomic_c && !issue_device_c &&
                             !blocked_c && !older_addr_unknown_c && !offer_q &&
                             !flush_valid_i && !pflush_valid_i && !violation_c[issue_idx_c] &&
                             all_bytes_fwd_c && issue_aligned_c &&
                             mosaic_cfg_pkg::mosaic_pa_cacheable(issue_addr_c);

  assign fast_sq_fwd2_ooo_c = dual_lq_en_i && fast_sq_fwd_ok_i && issue2_found_c &&
                              !ent_q[issue2_idx_c].done && !ent_q[issue2_idx_c].issued &&
                              !issue2_atomic_c && !issue2_device_c &&
                              !blocked2_c && !older2_addr_unknown_c &&
                              !flush_valid_i && !pflush_valid_i && !violation_c[issue2_idx_c] &&
                              all_bytes_fwd2_c && issue2_aligned_c &&
                              mosaic_cfg_pkg::mosaic_pa_cacheable(issue2_addr_c);

  // Ordinary non-overlapping loads may offer during sq_inflight_i (so unrelated
  // Tile-L0 fast hits complete without stalling), while atomic/device or line-
  // overlapping loads still wait for the draining store.
  function automatic logic byte_overlap(
      input logic [XLEN-1:0] a_addr,
      input logic [2:0]      a_size,
      input logic [XLEN-1:0] b_addr,
      input logic [2:0]      b_size
  );
    logic [XLEN:0] a0, a1, b0, b1;
    begin
      if (a_size[2] || b_size[2]) begin
        byte_overlap = 1'b1;
      end else begin
        a0 = {1'b0, a_addr};
        b0 = {1'b0, b_addr};
        a1 = a0 + ({{(XLEN){1'b0}}, 1'b1} << a_size[1:0]);
        b1 = b0 + ({{(XLEN){1'b0}}, 1'b1} << b_size[1:0]);
        byte_overlap = (a0 < b1) && (b0 < a1);
      end
    end
  endfunction

  logic sq_inflight_blk_c, sq_inflight_blk2_c;
  assign sq_inflight_blk_c = sq_inflight_i &&
                             (sq_inflight_blk_all_i || issue_atomic_c || issue_device_c ||
                              (sq_inflight_exact_en_i
                               ? byte_overlap(issue_addr_c, ent_q[issue_idx_c].size,
                                              sq_inflight_pa_i, sq_inflight_size_i)
                               : ((issue_addr_c[XLEN-1:6] == sq_inflight_pa_i[XLEN-1:6]) ||
                                  ((({1'b0, issue_addr_c[5:0]} + 7'd8) > 7'd64) &&
                                   ((issue_addr_c[XLEN-1:6] + {{(XLEN-7){1'b0}}, 1'b1}) == sq_inflight_pa_i[XLEN-1:6])))));
  assign sq_inflight_blk2_c = sq_inflight_i &&
                              (sq_inflight_blk_all_i || issue2_atomic_c || issue2_device_c ||
                               (sq_inflight_exact_en_i
                                ? byte_overlap(issue2_addr_c, ent_q[issue2_idx_c].size,
                                               sq_inflight_pa_i, sq_inflight_size_i)
                                : ((issue2_addr_c[XLEN-1:6] == sq_inflight_pa_i[XLEN-1:6]) ||
                                   ((({1'b0, issue2_addr_c[5:0]} + 7'd8) > 7'd64) &&
                                    ((issue2_addr_c[XLEN-1:6] + {{(XLEN-7){1'b0}}, 1'b1}) == sq_inflight_pa_i[XLEN-1:6])))));

  assign req_valid_o = issue_found_c && !flush_valid_i && !pflush_valid_i && !fast_sq_fwd_c && !fast_sq_fwd_ooo_c &&
      (!blocked_c || issue_atomic_c || issue_device_c) &&
      (offer_q || (!sq_inflight_blk_c &&
       (!(issue_atomic_c || issue_device_c) || (issue_idx_c == '0 && o_inflight_count == '0))));
  always_comb begin
    req_o = '0;
    req_o.id = ent_q[issue_idx_c].id;
    req_o.base = ent_q[issue_idx_c].base;
    req_o.imm = ent_q[issue_idx_c].imm;
    req_o.size = ent_q[issue_idx_c].size;
    req_o.signed_ = ent_q[issue_idx_c].signed_;
    req_o.amo_op = mosaic_pkg::AMO_ADD;
  end
  assign req2_valid_o = dual_lq_en_i && issue2_found_c && !flush_valid_i && !pflush_valid_i &&
                        !fast_sq_fwd2_ooo_c && !blocked2_c && !sq_inflight_blk2_c &&
                        !issue2_atomic_c && !issue2_device_c;
  always_comb begin
    req2_o = '0;
    req2_o.id = ent_q[issue2_idx_c].id;
    req2_o.base = ent_q[issue2_idx_c].base;
    req2_o.imm = ent_q[issue2_idx_c].imm;
    req2_o.size = ent_q[issue2_idx_c].size;
    req2_o.signed_ = ent_q[issue2_idx_c].signed_;
    req2_o.amo_op = mosaic_pkg::AMO_ADD;
  end
  assign rsp_ready_o = 1'b1;
  assign rsp2_ready_o = 1'b1;
  assign issue_accept_c = req_valid_o && req_ready_i;
  assign issue2_accept_c = req2_valid_o && req2_ready_i;
  assign l0_direct0_c = ooo_wb_en_i && issue_accept_c && l0_hit0_i && !issue_atomic_c && !issue_device_c;
  assign l0_direct1_c = dual_lq_en_i && ooo_wb_en_i && issue2_accept_c && l0_hit1_i && !issue2_atomic_c && !issue2_device_c;
  assign complete_c = rsp_valid_i && rsp_ready_o && rsp_found_c && !flush_valid_i;
  assign complete2_c = dual_lq_en_i && rsp2_valid_i && rsp2_ready_o && rsp2_found_c && !flush_valid_i;
  assign handoff_c = count_q != '0 && ent_q[0].done && !violation_c[0] &&
                     !ent_q[0].replay_pending &&
                     !(ent_q[0].spec_bypassed && head_older_addr_unknown_c) &&
                     (!result_valid_q || result_ready_i) && !flush_valid_i && !pflush_valid_i;
  assign fast_head_complete_c = fast_lq_en_i && (count_q != '0) && !ent_q[0].done &&
                                complete_c && (rsp_idx_c == '0) &&
                                !ent_q[0].replay_pending && !violation_c[0] &&
                                !(ent_q[0].spec_bypassed && head_older_addr_unknown_c) &&
                                (!result_valid_q || result_ready_i) && !flush_valid_i && !pflush_valid_i;
  assign fast_head2_complete_c = dual_lq_en_i && fast_lq_en_i && (count_q != '0) && !ent_q[0].done &&
                                 complete2_c && (rsp2_idx_c == '0) &&
                                 !ent_q[0].replay_pending && !violation_c[0] &&
                                 !(ent_q[0].spec_bypassed && head_older_addr_unknown_c) &&
                                 (!result_valid_q || result_ready_i) && !flush_valid_i && !pflush_valid_i;
  assign handoff0_c = handoff_c || fast_head_complete_c || fast_head2_complete_c || fast_sq_fwd_c;
  assign handoff1_c = dual_lq_en_i && handoff0_c && (count_q >= CNT_W'(2)) &&
                      (ent_q[1].done || fast_lq_en_i) &&
                      res1_next_c.done && !res1_next_c.replay_pending && !violation_c[1] &&
                      !(res1_next_c.spec_bypassed && head1_older_addr_unknown_c) &&
                      (!result2_valid_q || result2_ready_i) && !flush_valid_i && !pflush_valid_i;

  always_comb begin
    l0_merged0_c = l0_data0_i;
    l0_fwd0_bytes_c = '0;
    l0_mem0_bytes_c = '0;
    for (int unsigned b = 0; b < BYTES; b++) begin
      if (fwd_mask_c[b]) l0_merged0_c[b*8 +: 8] = fwd_data_c[b*8 +: 8];
      if (64'(b) < mosaic_uop_pkg::size_bytes(ent_q[issue_idx_c].size)) begin
        if (fwd_mask_c[b]) l0_fwd0_bytes_c = l0_fwd0_bytes_c + 4'd1;
        else l0_mem0_bytes_c = l0_mem0_bytes_c + 4'd1;
      end
    end
    l0_ext0_c = extend_value(l0_merged0_c, ent_q[issue_idx_c].size, ent_q[issue_idx_c].signed_);

    l0_merged1_c = l0_data1_i;
    l0_fwd1_bytes_c = '0;
    l0_mem1_bytes_c = '0;
    for (int unsigned b = 0; b < BYTES; b++) begin
      if (fwd2_mask_c[b]) l0_merged1_c[b*8 +: 8] = fwd2_data_c[b*8 +: 8];
      if (64'(b) < mosaic_uop_pkg::size_bytes(ent_q[issue2_idx_c].size)) begin
        if (fwd2_mask_c[b]) l0_fwd1_bytes_c = l0_fwd1_bytes_c + 4'd1;
        else l0_mem1_bytes_c = l0_mem1_bytes_c + 4'd1;
      end
    end
    l0_ext1_c = extend_value(l0_merged1_c, ent_q[issue2_idx_c].size, ent_q[issue2_idx_c].signed_);

    response_mask_c = ent_q[rsp_idx_c].fwd_mask;
    merged_c = rsp_i.data;
`ifdef MOSAIC_LQ_MUTANT_COMPLETION_FORWARD
    response_mask_c = fwd_mask_c;
`endif
    for (int unsigned b = 0; b < BYTES; b++) begin
      if (response_mask_c[b]) begin
`ifdef MOSAIC_LQ_MUTANT_COMPLETION_FORWARD
        merged_c[b*8 +: 8] = fwd_data_c[b*8 +: 8];
`else
        merged_c[b*8 +: 8] = ent_q[rsp_idx_c].fwd_data[b*8 +: 8];
`endif
      end
    end
    extended_c = extend_value(merged_c,ent_q[rsp_idx_c].size,ent_q[rsp_idx_c].signed_);
    fwd_bytes_c = '0;
    mem_bytes_c = '0;
    for (int unsigned b = 0; b < BYTES; b++) begin
      if (64'(b) < mosaic_uop_pkg::size_bytes(ent_q[rsp_idx_c].size)) begin
        if (response_mask_c[b]) fwd_bytes_c = fwd_bytes_c + 4'd1;
        else mem_bytes_c = mem_bytes_c + 4'd1;
      end
    end

    response2_mask_c = ent_q[rsp2_idx_c].fwd_mask;
    merged2_c = rsp2_i.data;
    for (int unsigned b = 0; b < BYTES; b++) begin
      if (response2_mask_c[b]) begin
        merged2_c[b*8 +: 8] = ent_q[rsp2_idx_c].fwd_data[b*8 +: 8];
      end
    end
    extended2_c = extend_value(merged2_c, ent_q[rsp2_idx_c].size, ent_q[rsp2_idx_c].signed_);
    fwd2_bytes_c = '0;
    mem2_bytes_c = '0;
    for (int unsigned b = 0; b < BYTES; b++) begin
      if (64'(b) < mosaic_uop_pkg::size_bytes(ent_q[rsp2_idx_c].size)) begin
        if (response2_mask_c[b]) fwd2_bytes_c = fwd2_bytes_c + 4'd1;
        else mem2_bytes_c = mem2_bytes_c + 4'd1;
      end
    end
  end
  // Wave 12E-1: Registered-response-only entry overlay (`ent_rsp_d`) carries ONLY
  // `ent_q` + `violation_c` + `complete_c` + `complete2_c` (strictly independent of
  // issue-time combinational `l0_direct*` and `fast_sq_fwd*`) so bypassed load
  // results onto `result*_o` cannot form any combinational loop with upstream paths.
  always_comb begin
    for (int unsigned i = 0; i < ENTRIES; i++) ent_rsp_d[i] = ent_q[i];
    if (!flush_valid_i) begin
      for (int unsigned i = 0; i < ENTRIES; i++) begin
        if (violation_c[i]) begin
`ifndef MOSAIC_LQ_MUTANT_REPLAY_NO_THROTTLE
          ent_rsp_d[i].replayed = 1'b1;
`endif
          if (ent_q[i].done || (complete_c && rsp_idx_c == IDX_W'(i)) ||
              (complete2_c && rsp2_idx_c == IDX_W'(i))) begin
            ent_rsp_d[i].issued = 1'b0;
            ent_rsp_d[i].done = 1'b0;
            ent_rsp_d[i].result_sent = 1'b0;
            ent_rsp_d[i].replay_pending = 1'b0;
            ent_rsp_d[i].spec_bypassed = 1'b0;
          end else begin
            ent_rsp_d[i].replay_pending = 1'b1;
          end
        end
      end
      if (complete_c) begin
        if (ent_q[rsp_idx_c].replay_pending || violation_c[rsp_idx_c]) begin
          ent_rsp_d[rsp_idx_c].issued = 1'b0;
          ent_rsp_d[rsp_idx_c].done = 1'b0;
          ent_rsp_d[rsp_idx_c].result_sent = 1'b0;
          ent_rsp_d[rsp_idx_c].replay_pending = 1'b0;
          ent_rsp_d[rsp_idx_c].spec_bypassed = 1'b0;
        end else begin
          ent_rsp_d[rsp_idx_c].done = 1'b1;
          ent_rsp_d[rsp_idx_c].response.cause = rsp_i.cause;
          ent_rsp_d[rsp_idx_c].response.tval = rsp_i.tval;
          ent_rsp_d[rsp_idx_c].response.fault = rsp_i.fault;
          ent_rsp_d[rsp_idx_c].response.data = rsp_i.fault ? rsp_i.data : extended_c;
          ent_rsp_d[rsp_idx_c].fwd_mask = rsp_i.fault ? '0 : response_mask_c;
        end
      end
      if (complete2_c) begin
        if (ent_q[rsp2_idx_c].replay_pending || violation_c[rsp2_idx_c]) begin
          ent_rsp_d[rsp2_idx_c].issued = 1'b0;
          ent_rsp_d[rsp2_idx_c].done = 1'b0;
          ent_rsp_d[rsp2_idx_c].result_sent = 1'b0;
          ent_rsp_d[rsp2_idx_c].replay_pending = 1'b0;
          ent_rsp_d[rsp2_idx_c].spec_bypassed = 1'b0;
        end else begin
          ent_rsp_d[rsp2_idx_c].done = 1'b1;
          ent_rsp_d[rsp2_idx_c].response.cause = rsp2_i.cause;
          ent_rsp_d[rsp2_idx_c].response.tval = rsp2_i.tval;
          ent_rsp_d[rsp2_idx_c].response.fault = rsp2_i.fault;
          ent_rsp_d[rsp2_idx_c].response.data = rsp2_i.fault ? rsp2_i.data : extended2_c;
          ent_rsp_d[rsp2_idx_c].fwd_mask = rsp2_i.fault ? '0 : response2_mask_c;
        end
      end
    end
  end
  // Full next-state entry overlay adds same-cycle issue / l0_direct / fast_sq_fwd.
  always_comb begin
    for (int unsigned i = 0; i < ENTRIES; i++) ent_pre_d[i] = ent_rsp_d[i];
    if (!flush_valid_i) begin
      if (issue_accept_c) begin
        ent_pre_d[issue_idx_c].issued = 1'b1;
        ent_pre_d[issue_idx_c].fwd_mask = fwd_mask_c;
        ent_pre_d[issue_idx_c].fwd_data = fwd_data_c;
        ent_pre_d[issue_idx_c].fwd_src_id = fwd_src_id_c;
        ent_pre_d[issue_idx_c].spec_bypassed = spec_en_i && older_addr_unknown_c;
        ent_pre_d[issue_idx_c].serial = issue_atomic_c || issue_device_c;
        if (l0_direct0_c) begin
          ent_pre_d[issue_idx_c].done           = 1'b1;
          ent_pre_d[issue_idx_c].response.fault = 1'b0;
          ent_pre_d[issue_idx_c].response.cause = '0;
          ent_pre_d[issue_idx_c].response.tval  = '0;
          ent_pre_d[issue_idx_c].response.data  = l0_ext0_c;
        end
      end else if (fast_sq_fwd_ooo_c) begin
        ent_pre_d[issue_idx_c].issued         = 1'b1;
        ent_pre_d[issue_idx_c].done           = 1'b1;
        ent_pre_d[issue_idx_c].fwd_mask       = fwd_mask_c;
        ent_pre_d[issue_idx_c].response.fault = 1'b0;
        ent_pre_d[issue_idx_c].response.cause = '0;
        ent_pre_d[issue_idx_c].response.tval  = '0;
        ent_pre_d[issue_idx_c].response.data  = fast_sq_data_c;
      end else if (fast_sq_fwd_c) begin
        ent_pre_d[0].issued         = 1'b1;
        ent_pre_d[0].done           = 1'b1;
        ent_pre_d[0].fwd_mask       = fwd_mask_c;
        ent_pre_d[0].response.fault = 1'b0;
        ent_pre_d[0].response.cause = '0;
        ent_pre_d[0].response.tval  = '0;
        ent_pre_d[0].response.data  = fast_sq_data_c;
      end
      if (issue2_accept_c) begin
        ent_pre_d[issue2_idx_c].issued        = 1'b1;
        ent_pre_d[issue2_idx_c].fwd_mask      = fwd2_mask_c;
        ent_pre_d[issue2_idx_c].fwd_data      = fwd2_data_c;
        ent_pre_d[issue2_idx_c].fwd_src_id    = fwd2_src_id_c;
        ent_pre_d[issue2_idx_c].spec_bypassed = spec_en_i && older2_addr_unknown_c;
        ent_pre_d[issue2_idx_c].serial        = 1'b0;
        if (l0_direct1_c) begin
          ent_pre_d[issue2_idx_c].done           = 1'b1;
          ent_pre_d[issue2_idx_c].response.fault = 1'b0;
          ent_pre_d[issue2_idx_c].response.cause = '0;
          ent_pre_d[issue2_idx_c].response.tval  = '0;
          ent_pre_d[issue2_idx_c].response.data  = l0_ext1_c;
        end
      end else if (fast_sq_fwd2_ooo_c) begin
        ent_pre_d[issue2_idx_c].issued         = 1'b1;
        ent_pre_d[issue2_idx_c].done           = 1'b1;
        ent_pre_d[issue2_idx_c].fwd_mask       = fwd2_mask_c;
        ent_pre_d[issue2_idx_c].response.fault = 1'b0;
        ent_pre_d[issue2_idx_c].response.cause = '0;
        ent_pre_d[issue2_idx_c].response.tval  = '0;
        ent_pre_d[issue2_idx_c].response.data  = fast_sq_data2_c;
      end
    end
  end
  // Registered-completion bypass candidate selection (reads ONLY `ent_rsp_d`,
  // independent of `result*_ready_i`, `l0_direct*`, and `fast_sq_fwd*`).
  always_comb begin
    ooo_byp0_v   = 1'b0;
    ooo_byp0_idx = '0;
    ooo_byp1_v   = 1'b0;
    ooo_byp1_idx = '0;
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      logic older_unk_v, byp_elig_v;
      older_unk_v = (i == 0) ? head_older_addr_unknown_c :
                    ((i == 1) ? head1_older_addr_unknown_c : 1'b1);
      byp_elig_v  = (CNT_W'(i) < count_q) && ent_rsp_d[i].done &&
                    !ent_rsp_d[i].result_sent && !ent_rsp_d[i].replay_pending &&
                    !violation_c[i] && !(ent_rsp_d[i].spec_bypassed && older_unk_v) &&
                    ((i == 0) || (!ent_rsp_d[i].response.fault && !ent_rsp_d[i].serial));
      if (ooo_wb_en_i && !flush_valid_i && !pflush_valid_i && byp_elig_v) begin
        if (!ooo_byp0_v) begin
          ooo_byp0_v   = 1'b1;
          ooo_byp0_idx = IDX_W'(i);
        end else if (dual_lq_en_i && !ooo_byp1_v) begin
          ooo_byp1_v   = 1'b1;
          ooo_byp1_idx = IDX_W'(i);
        end
      end
    end
  end
  assign res0_bypass_v = rsp_bypass_en_i && ooo_wb_en_i && !flush_valid_i && !pflush_valid_i &&
                         !result_valid_q && ooo_byp0_v;
  assign res1_bypass_v = dual_lq_en_i && rsp_bypass_en_i && ooo_wb_en_i &&
                         !flush_valid_i && !pflush_valid_i &&
                         !result_valid_q && !result2_valid_q && ooo_byp1_v;
  // Ready-qualified slot commit selection (feeds only registered next-state;
  // locks onto res0_bypass_v / res1_bypass_v whenever bypass is active).
  always_comb begin
    ooo_sel0_v   = 1'b0;
    ooo_sel0_idx = '0;
    ooo_sel1_v   = 1'b0;
    ooo_sel1_idx = '0;
    if (res0_bypass_v) begin
      ooo_sel0_v   = 1'b1;
      ooo_sel0_idx = ooo_byp0_idx;
    end
    if (res1_bypass_v) begin
      ooo_sel1_v   = 1'b1;
      ooo_sel1_idx = ooo_byp1_idx;
    end
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      logic older_unk_v;
      older_unk_v = (i == 0) ? head_older_addr_unknown_c :
                    ((i == 1) ? head1_older_addr_unknown_c : 1'b1);
      ooo_elig_c[i] = (CNT_W'(i) < count_q) && ent_pre_d[i].done &&
                      !ent_pre_d[i].result_sent && !ent_pre_d[i].replay_pending &&
                      !violation_c[i] && !(ent_pre_d[i].spec_bypassed && older_unk_v) &&
                      ((i == 0) || (!ent_pre_d[i].response.fault && !ent_pre_d[i].serial));
      if (ooo_wb_en_i && !flush_valid_i && !pflush_valid_i && ooo_elig_c[i]) begin
        if ((!result_valid_q || result_ready_i) && !ooo_sel0_v &&
            (!ooo_sel1_v || (IDX_W'(i) != ooo_sel1_idx))) begin
          ooo_sel0_v   = 1'b1;
          ooo_sel0_idx = IDX_W'(i);
        end else if (dual_lq_en_i && (!result2_valid_q || result2_ready_i) && !ooo_sel1_v &&
                     (!ooo_sel0_v || (IDX_W'(i) != ooo_sel0_idx))) begin
          ooo_sel1_v   = 1'b1;
          ooo_sel1_idx = IDX_W'(i);
        end
      end
      ent_post_d[i] = ent_pre_d[i];
    end
    if (ooo_sel0_v) ent_post_d[ooo_sel0_idx].result_sent = 1'b1;
    if (ooo_sel1_v) ent_post_d[ooo_sel1_idx].result_sent = 1'b1;
  end
  assign pop0_eff_c = ooo_wb_en_i
                    ? ((count_q != '0) && !flush_valid_i && !pflush_valid_i &&
                       ent_post_d[0].done && ent_post_d[0].result_sent &&
                       !ent_post_d[0].replay_pending && !violation_c[0] &&
                       !(ent_post_d[0].spec_bypassed && head_older_addr_unknown_c))
                    : handoff0_c;
  assign pop1_eff_c = ooo_wb_en_i
                    ? (dual_lq_en_i && pop0_eff_c && (count_q >= CNT_W'(2)) &&
                       ent_post_d[1].done && ent_post_d[1].result_sent &&
                       !ent_post_d[1].replay_pending && !violation_c[1] &&
                       !(ent_post_d[1].spec_bypassed && head1_older_addr_unknown_c))
                    : handoff1_c;
  assign res0_fire_c = ooo_wb_en_i ? ooo_sel0_v : handoff0_c;
  assign res1_fire_c = ooo_wb_en_i ? ooo_sel1_v : handoff1_c;
  assign res0_next_c = ooo_wb_en_i ? ent_pre_d[ooo_sel0_idx] : ent_pre_d[0];
  assign res1_next_c = ooo_wb_en_i ? ent_pre_d[ooo_sel1_idx] : ent_pre_d[1];
  always_comb begin
    for (int unsigned i = 0; i < ENTRIES; i++) ent_d[i] = ent_post_d[i];
    count_d = count_q;
    if (flush_valid_i) count_d = '0;
    else if (pflush_valid_i) begin
      count_d = '0;
      for (int unsigned i = 0; i < ENTRIES; i++) begin
        if ((CNT_W'(i) < count_q) && !lq_pflush_drop(ent_pre_d[i].id.rob_index)) begin
          ent_d[count_d[IDX_W-1:0]] = ent_pre_d[i];
          count_d = count_d + CNT_W'(1);
        end
      end
    end else begin
      if (pop0_eff_c && pop1_eff_c) begin
        for (int unsigned i = 0; i < ENTRIES-2; i++) ent_d[i] = ent_post_d[i+2];
        count_d = count_d - CNT_W'(2);
      end else if (pop0_eff_c) begin
        for (int unsigned i = 0; i < ENTRIES-1; i++) ent_d[i] = ent_post_d[i+1];
        count_d = count_d - CNT_W'(1);
      end
      if (alloc_valid_i && alloc_ready_o) begin
        ent_d[count_d[IDX_W-1:0]] = '0;
        ent_d[count_d[IDX_W-1:0]].id = alloc_id_i;
        ent_d[count_d[IDX_W-1:0]].base = alloc_base_i;
        ent_d[count_d[IDX_W-1:0]].imm = alloc_imm_i;
        ent_d[count_d[IDX_W-1:0]].ea = alloc_base_i + alloc_imm_i;
        ent_d[count_d[IDX_W-1:0]].size = alloc_size_i;
        ent_d[count_d[IDX_W-1:0]].signed_ = alloc_signed_i;
        ent_d[count_d[IDX_W-1:0]].dst_tag = alloc_dst_tag_i;
        ent_d[count_d[IDX_W-1:0]].dst_gen = alloc_dst_gen_i;
        ent_d[count_d[IDX_W-1:0]].dst_x0 = alloc_dst_x0_i;
        count_d = count_d + CNT_W'(1);
      end
      if (dual_lq_en_i && alloc2_valid_i && alloc2_ready_o) begin
        ent_d[count_d[IDX_W-1:0]] = '0;
        ent_d[count_d[IDX_W-1:0]].id = alloc2_id_i;
        ent_d[count_d[IDX_W-1:0]].base = alloc2_base_i;
        ent_d[count_d[IDX_W-1:0]].imm = alloc2_imm_i;
        ent_d[count_d[IDX_W-1:0]].ea = alloc2_base_i + alloc2_imm_i;
        ent_d[count_d[IDX_W-1:0]].size = alloc2_size_i;
        ent_d[count_d[IDX_W-1:0]].signed_ = alloc2_signed_i;
        ent_d[count_d[IDX_W-1:0]].dst_tag = alloc2_dst_tag_i;
        ent_d[count_d[IDX_W-1:0]].dst_gen = alloc2_dst_gen_i;
        ent_d[count_d[IDX_W-1:0]].dst_x0 = alloc2_dst_x0_i;
        count_d = count_d + CNT_W'(1);
      end
    end
  end
  assign alloc_ready_o  = count_q < CNT_W'(ENTRIES) && !flush_valid_i && !pflush_valid_i;
  assign alloc2_ready_o = dual_lq_en_i && (count_q < CNT_W'(ENTRIES - 1)) && !flush_valid_i && !pflush_valid_i;
  always_ff @(posedge clk) begin
    if (rst) begin
      count_q <= '0;
      result_valid_q <= 1'b0;
      result_q <= '0;
      result2_valid_q <= 1'b0;
      result2_q <= '0;
      offer_q <= 1'b0;
      o_alloc_ctr <= '0; o_issue_ctr <= '0; o_rsp_ctr <= '0; o_done_ctr <= '0;
      o_blocked_ctr <= '0; o_fwd_byte_ctr <= '0; o_mem_byte_ctr <= '0;
      o_fault_ctr <= '0; o_query_mismatch_ctr <= '0; o_replay_ctr <= '0;
      o_last_fault_cause <= '0; o_last_fault_tval <= '0;
    end else begin
      count_q <= count_d;
      for (int unsigned i = 0; i < ENTRIES; i++) ent_q[i] <= ent_d[i];
      if (flush_valid_i) begin
        result_valid_q <= 1'b0;
        result2_valid_q <= 1'b0;
        offer_q <= 1'b0;
      end else begin
        if (pflush_valid_i) begin
          offer_q <= 1'b0;
        end else begin
          if (req_valid_o && !req_ready_i) offer_q <= 1'b1;
          if (issue_accept_c || (blocked_c && !issue_atomic_c && !issue_device_c)) offer_q <= 1'b0;
        end
        if (result_valid_q && (result_ready_i || lq_pflush_drop(result_q.id.rob_index))) result_valid_q <= 1'b0;
        if (result2_valid_q && (result2_ready_i || lq_pflush_drop(result2_q.id.rob_index))) result2_valid_q <= 1'b0;
        if (res0_fire_c && !(res0_bypass_v && result_ready_i)) begin
          result_q.id       <= res0_next_c.id;
          result_q.dst_tag  <= res0_next_c.dst_tag;
          result_q.dst_gen  <= res0_next_c.dst_gen;
          result_q.dst_x0   <= res0_next_c.dst_x0;
          result_q.data     <= res0_next_c.response.data;
          result_q.cause    <= res0_next_c.response.cause;
          result_q.tval     <= res0_next_c.response.tval;
          result_q.fault    <= res0_next_c.response.fault;
          result_q.fwd_mask <= res0_next_c.fwd_mask;
          result_valid_q    <= 1'b1;
        end
        if (res1_fire_c && !(res1_bypass_v && result2_ready_i)) begin
          result2_q.id       <= res1_next_c.id;
          result2_q.dst_tag  <= res1_next_c.dst_tag;
          result2_q.dst_gen  <= res1_next_c.dst_gen;
          result2_q.dst_x0   <= res1_next_c.dst_x0;
          result2_q.data     <= res1_next_c.response.data;
          result2_q.cause    <= res1_next_c.response.cause;
          result2_q.tval     <= res1_next_c.response.tval;
          result2_q.fault    <= res1_next_c.response.fault;
          result2_q.fwd_mask <= res1_next_c.fwd_mask;
          result2_valid_q    <= 1'b1;
        end
        if (res0_fire_c || res1_fire_c) begin
          o_done_ctr <= o_done_ctr + 32'(res0_fire_c) + 32'(res1_fire_c);
        end
        if ((alloc_valid_i && alloc_ready_o) || (dual_lq_en_i && alloc2_valid_i && alloc2_ready_o)) begin
          o_alloc_ctr <= o_alloc_ctr + 32'(alloc_valid_i && alloc_ready_o) +
                         32'(dual_lq_en_i && alloc2_valid_i && alloc2_ready_o);
        end
        if (issue_accept_c || issue2_accept_c) begin
          o_issue_ctr <= o_issue_ctr + 32'(issue_accept_c) + 32'(issue2_accept_c);
        end
        if (issue_found_c && blocked_c) o_blocked_ctr <= o_blocked_ctr + 32'd1;
`ifndef MOSAIC_LQ_MUTANT_NO_REPLAY_CTR
        if (|violation_c) o_replay_ctr <= o_replay_ctr + 32'(replay_inc_c);
`endif
        begin
          logic [31:0] sq_fwd_bytes_v, sq_fwd2_bytes_v;
          logic [31:0] l0_fwd0_v, l0_mem0_v, l0_fwd1_v, l0_mem1_v;
          logic [31:0] c0_fwd_v, c0_mem_v, c1_fwd_v, c1_mem_v;
          logic        c0_ok_v, c1_ok_v;
          sq_fwd_bytes_v  = (fast_sq_fwd_c || fast_sq_fwd_ooo_c)
                            ? 32'(mosaic_uop_pkg::size_bytes(ent_q[issue_idx_c].size)) : 32'd0;
          sq_fwd2_bytes_v = fast_sq_fwd2_ooo_c
                            ? 32'(mosaic_uop_pkg::size_bytes(ent_q[issue2_idx_c].size)) : 32'd0;
          l0_fwd0_v = l0_direct0_c ? 32'(l0_fwd0_bytes_c) : 32'd0;
          l0_mem0_v = l0_direct0_c ? 32'(l0_mem0_bytes_c) : 32'd0;
          l0_fwd1_v = l0_direct1_c ? 32'(l0_fwd1_bytes_c) : 32'd0;
          l0_mem1_v = l0_direct1_c ? 32'(l0_mem1_bytes_c) : 32'd0;
          c0_ok_v  = complete_c && !(ent_q[rsp_idx_c].replay_pending || violation_c[rsp_idx_c]);
          c1_ok_v  = complete2_c && !(ent_q[rsp2_idx_c].replay_pending || violation_c[rsp2_idx_c]);
          c0_fwd_v = (c0_ok_v && !rsp_i.fault) ? 32'(fwd_bytes_c) : 32'd0;
          c0_mem_v = (c0_ok_v && !rsp_i.fault) ? 32'(mem_bytes_c) : 32'd0;
          c1_fwd_v = (c1_ok_v && !rsp2_i.fault) ? 32'(fwd2_bytes_c) : 32'd0;
          c1_mem_v = (c1_ok_v && !rsp2_i.fault) ? 32'(mem2_bytes_c) : 32'd0;
          if (c0_ok_v && rsp_i.fault) begin
            o_fault_ctr <= o_fault_ctr + 32'd1;
            o_last_fault_cause <= rsp_i.cause;
            o_last_fault_tval <= rsp_i.tval;
          end else if (c1_ok_v && rsp2_i.fault) begin
            o_fault_ctr <= o_fault_ctr + 32'd1;
            o_last_fault_cause <= rsp2_i.cause;
            o_last_fault_tval <= rsp2_i.tval;
          end
          if (c0_ok_v || c1_ok_v || (|violation_c) || l0_direct0_c || l0_direct1_c ||
              fast_sq_fwd_c || fast_sq_fwd_ooo_c || fast_sq_fwd2_ooo_c) begin
            o_fwd_byte_ctr <= o_fwd_byte_ctr + sq_fwd_bytes_v + sq_fwd2_bytes_v +
                              l0_fwd0_v + l0_fwd1_v +
                              c0_fwd_v + c1_fwd_v - 32'(rollback_fwd_bytes_c);
            o_mem_byte_ctr <= o_mem_byte_ctr + l0_mem0_v + l0_mem1_v +
                              c0_mem_v + c1_mem_v - 32'(rollback_mem_bytes_c);
          end
        end
      end
      if ((rsp_valid_i && rsp_ready_o) || (dual_lq_en_i && rsp2_valid_i && rsp2_ready_o)) begin
        o_rsp_ctr <= o_rsp_ctr + 32'(rsp_valid_i && rsp_ready_o) +
                     32'(dual_lq_en_i && rsp2_valid_i && rsp2_ready_o);
      end
      if (issue_found_c && q_mismatch_c) o_query_mismatch_ctr <= o_query_mismatch_ctr + 32'd1;
    end
  end
  assign result_valid_o     = result_valid_q || res0_bypass_v;
  assign result_id_o        = res0_bypass_v ? ent_rsp_d[ooo_byp0_idx].id             : result_q.id;
  assign result_dst_tag_o   = res0_bypass_v ? ent_rsp_d[ooo_byp0_idx].dst_tag        : result_q.dst_tag;
  assign result_dst_gen_o   = res0_bypass_v ? ent_rsp_d[ooo_byp0_idx].dst_gen        : result_q.dst_gen;
  assign result_dst_x0_o    = res0_bypass_v ? ent_rsp_d[ooo_byp0_idx].dst_x0         : result_q.dst_x0;
  assign result_data_o      = res0_bypass_v ? ent_rsp_d[ooo_byp0_idx].response.data  : result_q.data;
  assign result_cause_o     = res0_bypass_v ? ent_rsp_d[ooo_byp0_idx].response.cause : result_q.cause;
  assign result_tval_o      = res0_bypass_v ? ent_rsp_d[ooo_byp0_idx].response.tval  : result_q.tval;
  assign result_fault_o     = res0_bypass_v ? ent_rsp_d[ooo_byp0_idx].response.fault : result_q.fault;
  assign result_fwd_mask_o  = res0_bypass_v ? ent_rsp_d[ooo_byp0_idx].fwd_mask       : result_q.fwd_mask;
  assign result2_valid_o    = result2_valid_q || res1_bypass_v;
  assign result2_id_o       = res1_bypass_v ? ent_rsp_d[ooo_byp1_idx].id             : result2_q.id;
  assign result2_dst_tag_o  = res1_bypass_v ? ent_rsp_d[ooo_byp1_idx].dst_tag        : result2_q.dst_tag;
  assign result2_dst_gen_o  = res1_bypass_v ? ent_rsp_d[ooo_byp1_idx].dst_gen        : result2_q.dst_gen;
  assign result2_dst_x0_o   = res1_bypass_v ? ent_rsp_d[ooo_byp1_idx].dst_x0         : result2_q.dst_x0;
  assign result2_data_o     = res1_bypass_v ? ent_rsp_d[ooo_byp1_idx].response.data  : result2_q.data;
  assign result2_cause_o    = res1_bypass_v ? ent_rsp_d[ooo_byp1_idx].response.cause : result2_q.cause;
  assign result2_tval_o     = res1_bypass_v ? ent_rsp_d[ooo_byp1_idx].response.tval  : result2_q.tval;
  assign result2_fault_o    = res1_bypass_v ? ent_rsp_d[ooo_byp1_idx].response.fault : result2_q.fault;
  assign result2_fwd_mask_o = res1_bypass_v ? ent_rsp_d[ooo_byp1_idx].fwd_mask       : result2_q.fwd_mask;
  assign o_count = count_q;
  always_comb begin
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      o_occ[i] = CNT_W'(i) < count_q;
      if (o_occ[i]) begin
        o_entry_pay[i*ENTRY_W +: ENTRY_W]       = {ENTRY_W{1'b0}};
        o_entry_pay[i*ENTRY_W+OFF_SIZE +: 3]    = ent_q[i].size;
        o_entry_pay[i*ENTRY_W+OFF_SIGNED]       = ent_q[i].signed_;
        o_entry_pay[i*ENTRY_W+OFF_IMM +: XLEN]  = ent_q[i].imm;
        o_entry_pay[i*ENTRY_W+OFF_BASE +: XLEN] = ent_q[i].base;
        o_entry_pay[i*ENTRY_W+OFF_ID +: ID_W]   = ent_q[i].id;
      end else begin
        o_entry_pay[i*ENTRY_W +: ENTRY_W]       = {ENTRY_W{1'b0}};
      end
    end
  end
endmodule
`default_nettype wire
`endif
