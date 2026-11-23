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
    output logic [ENTRIES*ENTRY_W-1:0] o_entry_pay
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
    logic [XLEN-1:0] base, imm;
    logic [2:0] size;
    logic signed_;
    logic [TAG_W-1:0] dst_tag;
    logic [IGEN_W-1:0] dst_gen;
    logic dst_x0, issued, done, serial;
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
  entry_t ent_q [ENTRIES], ent_d [ENTRIES];
  logic [CNT_W-1:0] count_q, count_d;
  logic issue_found_c, rsp_found_c, older_serial_c;
  logic [IDX_W-1:0] issue_idx_c, rsp_idx_c;
  logic [XLEN-1:0] issue_addr_c;
  logic issue_atomic_c, issue_device_c, blocked_c, older_addr_unknown_c, head_older_addr_unknown_c;
  logic [BYTES-1:0] fwd_mask_c, missing_c;
  logic [XLEN-1:0] fwd_data_c;
  logic [BYTES*ID_W-1:0] fwd_src_id_c;
  logic [ENTRIES-1:0] raw_violation_c, violation_c;
  logic [7:0] replay_inc_c, rollback_fwd_bytes_c, rollback_mem_bytes_c;
  logic q_valid_c, q_blocked_c, q_mismatch_c;
  logic [XLEN-1:0] q_data_c;
  logic issue_accept_c, complete_c, handoff_c;
  logic fast_head_complete_c, fast_sq_fwd_c, all_bytes_fwd_c, issue_aligned_c;
  logic [XLEN-1:0] fast_sq_data_c;
  logic [XLEN-1:0] merged_c, extended_c;
  logic [BYTES-1:0] response_mask_c;
  logic [3:0] fwd_bytes_c, mem_bytes_c;
  logic result_valid_q;
  result_t result_q;
  // In conservative mode (spec_en_i == 0), unavailable store bytes prevent the
  // initial issue. In speculative disambiguation mode (spec_en_i == 1), a load
  // that has not yet replayed may bypass older unknown-address stores and is
  // replayed once if a late store address resolves to alias it.
  logic offer_q;

  function automatic logic older(input logic [ROB_GEN_W-1:0] store_gen, load_gen,
                                 input logic [UOP_INDEX_W-1:0] store_uop, load_uop);
    logic [ROB_GEN_W-1:0] gap;
    gap = load_gen - store_gen;
    return store_gen == load_gen
        ? store_uop < load_uop
        : ((gap != '0) && !gap[ROB_GEN_W-1]);
  endfunction
  function automatic logic covers(input logic [XLEN-1:0] addr,
                                  input logic [2:0] size,
                                  input logic [XLEN-1:0] byte_addr);
`ifdef MOSAIC_LQ_MUTANT_ALIGNED_WORD_ONLY
    return addr[XLEN-1:3] == byte_addr[XLEN-1:3];
`else
    return byte_addr >= addr && byte_addr < addr + mosaic_uop_pkg::size_bytes(size);
`endif
  endfunction
  function automatic logic [XLEN-1:0] extend_value(input logic [XLEN-1:0] value,
                                                   input logic [2:0] size,
                                                   input logic sign_);
    case (size)
      mosaic_pkg::SZ_BYTE: return sign_ ? {{56{value[7]}},value[7:0]} : {56'd0,value[7:0]};
      mosaic_pkg::SZ_HALF: return sign_ ? {{48{value[15]}},value[15:0]} : {48'd0,value[15:0]};
      mosaic_pkg::SZ_WORD: return sign_ ? {{32{value[31]}},value[31:0]} : {32'd0,value[31:0]};
      default: return value;
    endcase
  endfunction

  always_comb begin
    issue_found_c = 1'b0;
    issue_idx_c = '0;
    rsp_found_c = 1'b0;
    rsp_idx_c = '0;
    older_serial_c = 1'b0;
    o_inflight_count = '0;
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      if (CNT_W'(i) < count_q) begin
        if (ent_q[i].issued && !ent_q[i].done)
          o_inflight_count = o_inflight_count + CNT_W'(1);
        if (!ent_q[i].issued && !issue_found_c && !older_serial_c) begin
          issue_idx_c = IDX_W'(i);
          issue_found_c = 1'b1;
        end
        if (ent_q[i].serial || mosaic_uop_pkg::is_device_addr(ent_q[i].base + ent_q[i].imm) ||
            (atomic_valid_i && mosaic_uop_pkg::uop_id_eq(ent_q[i].id, atomic_id_i)))
          older_serial_c = 1'b1;
        if (ent_q[i].issued && !ent_q[i].done &&
            mosaic_uop_pkg::uop_id_eq(ent_q[i].id, rsp_i.id)) begin
          rsp_idx_c = IDX_W'(i);
          rsp_found_c = 1'b1;
        end
      end
    end
`ifdef MOSAIC_LQ_MUTANT_RESPONSE_HEAD
    rsp_idx_c = '0;
`endif
  end
  assign issue_addr_c = ent_q[issue_idx_c].base + ent_q[issue_idx_c].imm;
  assign issue_atomic_c = atomic_valid_i &&
                          mosaic_uop_pkg::uop_id_eq(ent_q[issue_idx_c].id, atomic_id_i);
  assign issue_device_c = mosaic_uop_pkg::is_device_addr(issue_addr_c);
  assign sq_query_addr_o = issue_addr_c;
  assign sq_query_size_o = ent_q[issue_idx_c].size;

  always_comb begin
    fwd_mask_c = '0;
    fwd_data_c = '0;
    fwd_src_id_c = '0;
    missing_c = '0;
    older_addr_unknown_c = 1'b0;
    head_older_addr_unknown_c = 1'b0;
    q_valid_c = 1'b0;
    q_blocked_c = 1'b0;
    q_data_c = '0;
    for (int unsigned j = 0; j < SQ_ENTRIES; j++) begin
      logic [ID_W-1:0] store_id_raw;
      logic [ROB_GEN_W-1:0] store_gen;
      logic [UOP_INDEX_W-1:0] store_uop;
      logic [XLEN-1:0] addr, data_;
      logic [2:0] size_;
      logic av, dv, is_older, is_older_head;
      store_id_raw = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_ID +: ID_W];
      store_gen = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_ID+UOP_INDEX_W +: ROB_GEN_W];
      store_uop = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_ID +: UOP_INDEX_W];
      addr = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_BASE +: XLEN] +
             sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_IMM +: XLEN];
      data_ = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_DATA +: XLEN];
      size_ = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_SIZE +: 3];
      av = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_ADDR_VALID];
      dv = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_DATA_VALID];
`ifdef MOSAIC_LQ_MUTANT_YOUNGER_FORWARDS
      is_older = 1'b1;
      is_older_head = 1'b1;
`else
      is_older = older(store_gen, ent_q[issue_idx_c].id.rob_gen,
                       store_uop, ent_q[issue_idx_c].id.uop_index);
      is_older_head = older(store_gen, ent_q[0].id.rob_gen,
                            store_uop, ent_q[0].id.uop_index);
`endif
      if (SQ_CNT_W'(j) < sq_count_i && !mosaic_uop_pkg::is_device_addr(addr)) begin
        if (!av) begin
          q_blocked_c = 1'b1;
          if (is_older) older_addr_unknown_c = 1'b1;
          if (is_older_head) head_older_addr_unknown_c = 1'b1;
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
        end
      end
    end
`ifdef MOSAIC_LQ_MUTANT_MEMORY_OVER_STORE
    fwd_mask_c = '0;
`endif
  end
`ifdef MOSAIC_LQ_MUTANT_IGNORE_BLOCK
  assign blocked_c = |missing_c;
`else
  assign blocked_c = (spec_en_i && !ent_q[issue_idx_c].replayed)
      ? (|missing_c)
      : ((spec_en_i ? older_addr_unknown_c : sq_query_blocked_i) || (|missing_c));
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
      laddr = ent_q[i].base + ent_q[i].imm;
      for (int unsigned j = 0; j < SQ_ENTRIES; j++) begin
        logic [ROB_GEN_W-1:0] sgen;
        logic [UOP_INDEX_W-1:0] suop;
        logic [XLEN-1:0] saddr;
        logic [2:0] ssize;
        logic sav, is_older_store;
        sgen = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_ID+UOP_INDEX_W +: ROB_GEN_W];
        suop = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_ID +: UOP_INDEX_W];
        saddr = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_BASE +: XLEN] +
                sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_IMM +: XLEN];
        ssize = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_SIZE +: 3];
        sav = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_ADDR_VALID];
        is_older_store = older(sgen, ent_q[i].id.rob_gen, suop, ent_q[i].id.uop_index);
        for (int unsigned b = 0; b < BYTES; b++) begin
          logic byte_cov;
          logic [ROB_GEN_W-1:0] snap_gen;
          logic [UOP_INDEX_W-1:0] snap_uop;
          snap_gen = ent_q[i].fwd_src_id[b*ID_W+UOP_INDEX_W +: ROB_GEN_W];
          snap_uop = ent_q[i].fwd_src_id[b*ID_W +: UOP_INDEX_W];
`ifdef MOSAIC_LQ_MUTANT_ALWAYS_REPLAY_LATE
          byte_cov = 1'b1;
`elsif MOSAIC_LQ_MUTANT_ALIAS_BYTE0_ONLY
          byte_cov = (b == 0) && covers(saddr, ssize, laddr);
`else
          byte_cov = covers(saddr, ssize, laddr + XLEN'(b));
`endif
          if (CNT_W'(i) < count_q && ent_q[i].issued && ent_q[i].spec_bypassed &&
              !ent_q[i].replay_pending && !ent_q[i].serial && !flush_valid_i &&
              SQ_CNT_W'(j) < sq_count_i && sav && is_older_store &&
              !mosaic_uop_pkg::is_device_addr(saddr) &&
              byte_cov && 64'(b) < mosaic_uop_pkg::size_bytes(ent_q[i].size)) begin
            if (!ent_q[i].fwd_mask[b] || older(snap_gen, sgen, snap_uop, suop)) begin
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
                   !ent_q[i].replay_pending && !ent_q[i].serial && !flush_valid_i) begin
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
    all_bytes_fwd_c = !ent_q[0].size[2];
    for (int unsigned b = 0; b < BYTES; b++) begin
      if ((64'(b) < mosaic_uop_pkg::size_bytes(ent_q[0].size)) && !fwd_mask_c[b]) begin
        all_bytes_fwd_c = 1'b0;
      end
    end
    case (ent_q[0].size)
      mosaic_pkg::SZ_BYTE:   issue_aligned_c = 1'b1;
      mosaic_pkg::SZ_HALF:   issue_aligned_c = (issue_addr_c[0]   == 1'b0);
      mosaic_pkg::SZ_WORD:   issue_aligned_c = (issue_addr_c[1:0] == 2'b00);
      mosaic_pkg::SZ_DBL:    issue_aligned_c = (issue_addr_c[2:0] == 3'b000);
      default:               issue_aligned_c = 1'b0;
    endcase
    fast_sq_data_c = extend_value(fwd_data_c, ent_q[0].size, ent_q[0].signed_);
  end

  assign fast_sq_fwd_c = fast_sq_fwd_ok_i && issue_found_c && (issue_idx_c == '0) &&
                         !ent_q[0].done && !ent_q[0].issued &&
                         !issue_atomic_c && !issue_device_c &&
                         !blocked_c && !older_addr_unknown_c && !offer_q &&
                         !flush_valid_i && !violation_c[0] &&
                         (!result_valid_q || result_ready_i) &&
                         all_bytes_fwd_c && issue_aligned_c &&
                         mosaic_cfg_pkg::mosaic_pa_cacheable(issue_addr_c);

  // Ordinary entries can issue past older issued entries, but not a serial
  // operation. Serial entries are only offered at position zero after drain.
  assign req_valid_o = issue_found_c && !flush_valid_i && !fast_sq_fwd_c &&
      (!blocked_c || issue_atomic_c || issue_device_c) &&
      (offer_q || (!sq_inflight_i &&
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
  assign rsp_ready_o = 1'b1;
  assign issue_accept_c = req_valid_o && req_ready_i;
  assign complete_c = rsp_valid_i && rsp_ready_o && rsp_found_c && !flush_valid_i;
  assign handoff_c = count_q != '0 && ent_q[0].done && !violation_c[0] &&
                     !ent_q[0].replay_pending &&
                     !(ent_q[0].spec_bypassed && head_older_addr_unknown_c) &&
                     (!result_valid_q || result_ready_i) && !flush_valid_i;
  assign fast_head_complete_c = fast_lq_en_i && (count_q != '0) && !ent_q[0].done &&
                                complete_c && (rsp_idx_c == '0) &&
                                !ent_q[0].replay_pending && !violation_c[0] &&
                                !(ent_q[0].spec_bypassed && head_older_addr_unknown_c) &&
                                (!result_valid_q || result_ready_i) && !flush_valid_i;

  always_comb begin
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
  end
  always_comb begin
    for (int unsigned i = 0; i < ENTRIES; i++) ent_d[i] = ent_q[i];
    count_d = count_q;
    if (flush_valid_i) count_d = '0;
    else begin
      if (issue_accept_c) begin
        ent_d[issue_idx_c].issued = 1'b1;
        ent_d[issue_idx_c].fwd_mask = fwd_mask_c;
        ent_d[issue_idx_c].fwd_data = fwd_data_c;
        ent_d[issue_idx_c].fwd_src_id = fwd_src_id_c;
        ent_d[issue_idx_c].spec_bypassed = spec_en_i && older_addr_unknown_c;
        ent_d[issue_idx_c].serial = issue_atomic_c || issue_device_c;
      end
      for (int unsigned i = 0; i < ENTRIES; i++) begin
        if (violation_c[i]) begin
`ifndef MOSAIC_LQ_MUTANT_REPLAY_NO_THROTTLE
          ent_d[i].replayed = 1'b1;
`endif
          if (ent_q[i].done || (complete_c && rsp_idx_c == IDX_W'(i))) begin
            ent_d[i].issued = 1'b0;
            ent_d[i].done = 1'b0;
            ent_d[i].replay_pending = 1'b0;
            ent_d[i].spec_bypassed = 1'b0;
          end else begin
            ent_d[i].replay_pending = 1'b1;
          end
        end
      end
      if (complete_c) begin
        if (ent_q[rsp_idx_c].replay_pending || violation_c[rsp_idx_c]) begin
          ent_d[rsp_idx_c].issued = 1'b0;
          ent_d[rsp_idx_c].done = 1'b0;
          ent_d[rsp_idx_c].replay_pending = 1'b0;
          ent_d[rsp_idx_c].spec_bypassed = 1'b0;
        end else begin
          ent_d[rsp_idx_c].done = 1'b1;
          ent_d[rsp_idx_c].response.cause = rsp_i.cause;
          ent_d[rsp_idx_c].response.tval = rsp_i.tval;
          ent_d[rsp_idx_c].response.fault = rsp_i.fault;
          ent_d[rsp_idx_c].response.data = rsp_i.fault ? rsp_i.data : extended_c;
          ent_d[rsp_idx_c].fwd_mask = rsp_i.fault ? '0 : response_mask_c;
        end
      end
      if (handoff_c || fast_head_complete_c || fast_sq_fwd_c) begin
        for (int unsigned i = 0; i < ENTRIES-1; i++) ent_d[i] = ent_d[i+1];
        count_d = count_d - CNT_W'(1);
      end
      if (alloc_valid_i && alloc_ready_o) begin
        ent_d[count_d[IDX_W-1:0]] = '0;
        ent_d[count_d[IDX_W-1:0]].id = alloc_id_i;
        ent_d[count_d[IDX_W-1:0]].base = alloc_base_i;
        ent_d[count_d[IDX_W-1:0]].imm = alloc_imm_i;
        ent_d[count_d[IDX_W-1:0]].size = alloc_size_i;
        ent_d[count_d[IDX_W-1:0]].signed_ = alloc_signed_i;
        ent_d[count_d[IDX_W-1:0]].dst_tag = alloc_dst_tag_i;
        ent_d[count_d[IDX_W-1:0]].dst_gen = alloc_dst_gen_i;
        ent_d[count_d[IDX_W-1:0]].dst_x0 = alloc_dst_x0_i;
        count_d = count_d + CNT_W'(1);
      end
    end
  end
  assign alloc_ready_o = count_q < CNT_W'(ENTRIES) && !flush_valid_i;
  always_ff @(posedge clk) begin
    if (rst) begin
      count_q <= '0;
      result_valid_q <= 1'b0;
      result_q <= '0;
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
        offer_q <= 1'b0;
      end else begin
        if (req_valid_o && !req_ready_i) offer_q <= 1'b1;
        if (issue_accept_c || (blocked_c && !issue_atomic_c && !issue_device_c)) offer_q <= 1'b0;
        if (result_valid_q && result_ready_i) result_valid_q <= 1'b0;
        if (handoff_c) begin
          result_q.id <= ent_q[0].id;
          result_q.dst_tag <= ent_q[0].dst_tag;
          result_q.dst_gen <= ent_q[0].dst_gen;
          result_q.dst_x0 <= ent_q[0].dst_x0;
          result_q.data <= ent_q[0].response.data;
          result_q.cause <= ent_q[0].response.cause;
          result_q.tval <= ent_q[0].response.tval;
          result_q.fault <= ent_q[0].response.fault;
          result_q.fwd_mask <= ent_q[0].fwd_mask;
          result_valid_q <= 1'b1;
          o_done_ctr <= o_done_ctr + 32'd1;
        end else if (fast_head_complete_c) begin
          result_q.id <= ent_q[0].id;
          result_q.dst_tag <= ent_q[0].dst_tag;
          result_q.dst_gen <= ent_q[0].dst_gen;
          result_q.dst_x0 <= ent_q[0].dst_x0;
          result_q.data <= rsp_i.fault ? rsp_i.data : extended_c;
          result_q.cause <= rsp_i.cause;
          result_q.tval <= rsp_i.tval;
          result_q.fault <= rsp_i.fault;
          result_q.fwd_mask <= rsp_i.fault ? '0 : response_mask_c;
          result_valid_q <= 1'b1;
          o_done_ctr <= o_done_ctr + 32'd1;
        end else if (fast_sq_fwd_c) begin
          result_q.id <= ent_q[0].id;
          result_q.dst_tag <= ent_q[0].dst_tag;
          result_q.dst_gen <= ent_q[0].dst_gen;
          result_q.dst_x0 <= ent_q[0].dst_x0;
          result_q.data <= fast_sq_data_c;
          result_q.cause <= '0;
          result_q.tval <= '0;
          result_q.fault <= 1'b0;
          result_q.fwd_mask <= fwd_mask_c;
          result_valid_q <= 1'b1;
          o_done_ctr <= o_done_ctr + 32'd1;
        end
        if (alloc_valid_i && alloc_ready_o) o_alloc_ctr <= o_alloc_ctr + 32'd1;
        if (issue_accept_c) o_issue_ctr <= o_issue_ctr + 32'd1;
        if (issue_found_c && blocked_c) o_blocked_ctr <= o_blocked_ctr + 32'd1;
`ifndef MOSAIC_LQ_MUTANT_NO_REPLAY_CTR
        if (|violation_c) o_replay_ctr <= o_replay_ctr + 32'(replay_inc_c);
`endif
        begin
          logic [31:0] sq_fwd_bytes_v;
          sq_fwd_bytes_v = fast_sq_fwd_c ? 32'(mosaic_uop_pkg::size_bytes(ent_q[0].size)) : 32'd0;
          if (complete_c && !(ent_q[rsp_idx_c].replay_pending || violation_c[rsp_idx_c])) begin
            if (rsp_i.fault) begin
              o_fault_ctr <= o_fault_ctr + 32'd1;
              o_last_fault_cause <= rsp_i.cause;
              o_last_fault_tval <= rsp_i.tval;
              o_fwd_byte_ctr <= o_fwd_byte_ctr + sq_fwd_bytes_v - 32'(rollback_fwd_bytes_c);
              o_mem_byte_ctr <= o_mem_byte_ctr - 32'(rollback_mem_bytes_c);
            end else begin
              o_fwd_byte_ctr <= o_fwd_byte_ctr + sq_fwd_bytes_v + 32'(fwd_bytes_c) - 32'(rollback_fwd_bytes_c);
              o_mem_byte_ctr <= o_mem_byte_ctr + 32'(mem_bytes_c) - 32'(rollback_mem_bytes_c);
            end
          end else if ((|violation_c) || fast_sq_fwd_c) begin
            o_fwd_byte_ctr <= o_fwd_byte_ctr + sq_fwd_bytes_v - 32'(rollback_fwd_bytes_c);
            o_mem_byte_ctr <= o_mem_byte_ctr - 32'(rollback_mem_bytes_c);
          end
        end
      end
      if (rsp_valid_i && rsp_ready_o) o_rsp_ctr <= o_rsp_ctr + 32'd1;
      if (issue_found_c && q_mismatch_c) o_query_mismatch_ctr <= o_query_mismatch_ctr + 32'd1;
    end
  end
  assign result_valid_o = result_valid_q;
  assign result_id_o = result_q.id;
  assign result_dst_tag_o = result_q.dst_tag;
  assign result_dst_gen_o = result_q.dst_gen;
  assign result_dst_x0_o = result_q.dst_x0;
  assign result_data_o = result_q.data;
  assign result_cause_o = result_q.cause;
  assign result_tval_o = result_q.tval;
  assign result_fault_o = result_q.fault;
  assign result_fwd_mask_o = result_q.fwd_mask;
  assign o_count = count_q;
  always_comb begin
    o_entry_pay = '0;
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      o_occ[i] = CNT_W'(i) < count_q;
      if (o_occ[i]) begin
        o_entry_pay[i*ENTRY_W+OFF_SIZE +: 3] = ent_q[i].size;
        o_entry_pay[i*ENTRY_W+OFF_SIGNED] = ent_q[i].signed_;
        o_entry_pay[i*ENTRY_W+OFF_IMM +: XLEN] = ent_q[i].imm;
        o_entry_pay[i*ENTRY_W+OFF_BASE +: XLEN] = ent_q[i].base;
        o_entry_pay[i*ENTRY_W+OFF_ID +: ID_W] = ent_q[i].id;
      end
    end
  end
endmodule
`default_nettype wire
`endif
