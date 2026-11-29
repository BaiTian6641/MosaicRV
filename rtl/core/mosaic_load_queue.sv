// Ordered load queue with issue-time forwarding snapshots and tagged completion.
// Wave 13B-1a: word-aligned even/odd dword CAM + 8-bit byte masks, O(N log N)
// Banyan compaction, O(log N) priority/popcount trees, and unreset bulk payload FFs.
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
    localparam int unsigned SQ_IDX_W = (SQ_ENTRIES <= 1) ? 1 : $clog2(SQ_ENTRIES),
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

  // Compact forwarding-source age identifier (omits unused hart field).
  typedef struct packed {
    logic [ROB_INDEX_W-1:0] rob_index;
    logic [ROB_GEN_W-1:0]   rob_gen;
    logic [UOP_INDEX_W-1:0] uop_index;
  } fwd_src_t;
  localparam int unsigned SRC_ID_W = $bits(fwd_src_t);
  localparam int unsigned DW_W     = XLEN - 3;
  localparam int unsigned HALF_DW_W = DW_W - 1;

  // Entry storage: `data` holds forwarded bytes while (issued && !done) and final
  // completion/fault data once (done == 1) — mutually exclusive in time.
  // `fwd_src_lane` is indexed by dword byte-lane p = (ea[2:0] + b) mod 8.
  typedef struct packed {
    mosaic_uop_pkg::uop_id_t id;
    logic [XLEN-1:0]         base, imm, ea;
    logic [2:0]              size;
    logic                    signed_;
    logic                    is_dev;
    logic                    is_cacheable;
    logic [TAG_W-1:0]        dst_tag;
    logic [IGEN_W-1:0]       dst_gen;
    logic                    dst_x0, issued, done, serial, result_sent;
    logic [BYTES-1:0]        fwd_mask;
    logic [XLEN-1:0]         data;
    logic [BYTES*SRC_ID_W-1:0] fwd_src_lane;
    logic [XLEN-1:0]         resp_cause, resp_tval;
    logic                    resp_fault;
  } entry_t;

  // Compact reset-clean speculative-disambiguation control bits (3*ENTRIES FFs).
  // Kept separate from unreset bulk payload `ent_q` so `slang-tidy` passes
  // [RegisterHasNoReset] AND synthesis constant-propagates spec_en_i==0 cleanly.
  typedef struct packed {
    logic replayed;
    logic replay_pending;
    logic spec_bypassed;
  } spec_ctrl_t;

  typedef struct packed {
    mosaic_uop_pkg::uop_id_t id;
    logic [TAG_W-1:0]        dst_tag;
    logic [IGEN_W-1:0]       dst_gen;
    logic                    dst_x0, fault;
    logic [XLEN-1:0]         data, cause, tval;
    logic [BYTES-1:0]        fwd_mask;
  } result_t;

  entry_t ent_q [ENTRIES], ent_rsp_d [ENTRIES], ent_pre_d [ENTRIES], ent_post_d [ENTRIES], ent_d [ENTRIES];
  spec_ctrl_t spec_q [ENTRIES], spec_rsp_d [ENTRIES], spec_pre_d [ENTRIES], spec_d [ENTRIES];
  /* verilator lint_off UNUSEDSIGNAL */
  entry_t res0_next_c, res1_next_c;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [CNT_W-1:0] count_q, count_d;
  logic issue_found_c, issue2_found_c, rsp_found_c, rsp2_found_c;
  logic [IDX_W-1:0] issue_idx_c, issue2_idx_c, rsp_idx_c, rsp2_idx_c;
  logic [XLEN-1:0] issue_addr_c, issue2_addr_c;
  logic issue_atomic_c, issue_device_c, blocked_c, older_addr_unknown_c, head_older_addr_unknown_c;
  logic issue2_atomic_c, issue2_device_c, blocked2_c, older2_addr_unknown_c, head1_older_addr_unknown_c;
  logic [BYTES-1:0] fwd_mask_c, missing_c, fwd2_mask_c, missing2_c;
  logic [XLEN-1:0] fwd_data_c, fwd2_data_c;
  logic [BYTES*SRC_ID_W-1:0] fwd_src_lane_c, fwd2_src_lane_c;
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

  // ------------------------------------------------------------- helpers
  function automatic logic older(input logic [ROB_GEN_W-1:0] store_gen, load_gen,
                                 input logic [UOP_INDEX_W-1:0] store_uop, load_uop);
    logic [ROB_GEN_W-1:0] gap;
    begin
      gap = load_gen - store_gen;
      older = (store_gen == load_gen)
          ? (store_uop < load_uop)
          : ((gap != '0) && !gap[ROB_GEN_W-1]);
    end
  endfunction

  function automatic logic [ROB_OCC_W-1:0] lq_rob_dist(input logic [ROB_INDEX_W-1:0] idx);
    begin
      if (((ROB_ENTRIES & (ROB_ENTRIES - 1)) == 0) && (ROB_ENTRIES == (1 << ROB_INDEX_W))) begin
        lq_rob_dist = {1'b0, (idx - pflush_head_i)};
      end else if (idx >= pflush_head_i) begin
        lq_rob_dist = ROB_OCC_W'(idx) - ROB_OCC_W'(pflush_head_i);
      end else begin
        lq_rob_dist = (ROB_OCC_W'(ROB_ENTRIES) - ROB_OCC_W'(pflush_head_i)) + ROB_OCC_W'(idx);
      end
    end
  endfunction

  function automatic logic sq_is_older_dist(
      input logic [SQ_CNT_W-1:0]    sq_pos,
      input logic [ROB_OCC_W-1:0]   s_dist,
      input logic [ROB_GEN_W-1:0]   store_gen,
      input logic [UOP_INDEX_W-1:0] store_uop,
      input logic [ROB_OCC_W-1:0]   l_dist,
      input logic [ROB_GEN_W-1:0]   load_gen,
      input logic [UOP_INDEX_W-1:0] load_uop
  );
    begin
      if (!use_rob_age_i) begin
        sq_is_older_dist = older(store_gen, load_gen, store_uop, load_uop);
      end else if (sq_pos < sq_auth_cnt_i) begin
        // Retired/authorised stores in SQ are strictly older than every speculative load in LQ.
        sq_is_older_dist = 1'b1;
      end else begin
        sq_is_older_dist = (s_dist < l_dist) || ((s_dist == l_dist) && (store_uop < load_uop));
      end
    end
  endfunction

  function automatic logic lq_pflush_drop(input logic [ROB_INDEX_W-1:0] idx);
    lq_pflush_drop = pflush_valid_i && !flush_valid_i && (lq_rob_dist(idx) >= pflush_keep_i);
  endfunction

  function automatic logic [BYTES-1:0] size_byte_mask(input logic [2:0] size);
    begin
      case (size)
        mosaic_pkg::SZ_BYTE: size_byte_mask = 8'h01;
        mosaic_pkg::SZ_HALF: size_byte_mask = 8'h03;
        mosaic_pkg::SZ_WORD: size_byte_mask = 8'h0f;
        default:             size_byte_mask = 8'hff;
      endcase
    end
  endfunction

  // 2-dword byte coverage mask: bits [7:0] cover dw_lo = ea[63:3],
  // bits [15:8] cover dw_hi = dw_lo + 1 when crossing an 8B boundary.
  function automatic logic [15:0] lq_access_masks(input logic [2:0] off,
                                                  input logic [2:0] sz,
                                                  input logic       at_max_dw);
    logic [15:0] shifted;
    begin
      shifted = {8'd0, size_byte_mask(sz)} << off;
      lq_access_masks = {at_max_dw ? 8'd0 : shifted[15:8], shifted[7:0]};
    end
  endfunction

  // Cyclic 8-byte / 8-bit lane rotators for O(1) store->lane->load byte alignment.
  function automatic logic [XLEN-1:0] rotl_bytes(input logic [XLEN-1:0] val, input logic [2:0] sh);
    begin
      case (sh)
        3'd0: rotl_bytes = val;
        3'd1: rotl_bytes = {val[55:0], val[63:56]};
        3'd2: rotl_bytes = {val[47:0], val[63:48]};
        3'd3: rotl_bytes = {val[39:0], val[63:40]};
        3'd4: rotl_bytes = {val[31:0], val[63:32]};
        3'd5: rotl_bytes = {val[23:0], val[63:24]};
        3'd6: rotl_bytes = {val[15:0], val[63:16]};
        3'd7: rotl_bytes = {val[7:0],  val[63:8]};
      endcase
    end
  endfunction

  function automatic logic [XLEN-1:0] rotr_bytes(input logic [XLEN-1:0] val, input logic [2:0] sh);
    begin
      case (sh)
        3'd0: rotr_bytes = val;
        3'd1: rotr_bytes = {val[7:0],  val[63:8]};
        3'd2: rotr_bytes = {val[15:0], val[63:16]};
        3'd3: rotr_bytes = {val[23:0], val[63:24]};
        3'd4: rotr_bytes = {val[31:0], val[63:32]};
        3'd5: rotr_bytes = {val[39:0], val[63:40]};
        3'd6: rotr_bytes = {val[47:0], val[63:48]};
        3'd7: rotr_bytes = {val[55:0], val[63:56]};
      endcase
    end
  endfunction

  function automatic logic [BYTES-1:0] rotl_mask8(input logic [BYTES-1:0] m, input logic [2:0] sh);
    begin
      case (sh)
        3'd0: rotl_mask8 = m;
        3'd1: rotl_mask8 = {m[6:0], m[7]};
        3'd2: rotl_mask8 = {m[5:0], m[7:6]};
        3'd3: rotl_mask8 = {m[4:0], m[7:5]};
        3'd4: rotl_mask8 = {m[3:0], m[7:4]};
        3'd5: rotl_mask8 = {m[2:0], m[7:3]};
        3'd6: rotl_mask8 = {m[1:0], m[7:2]};
        3'd7: rotl_mask8 = {m[0],   m[7:1]};
      endcase
    end
  endfunction

  function automatic logic [BYTES-1:0] rotr_mask8(input logic [BYTES-1:0] m, input logic [2:0] sh);
    begin
      case (sh)
        3'd0: rotr_mask8 = m;
        3'd1: rotr_mask8 = {m[0],   m[7:1]};
        3'd2: rotr_mask8 = {m[1:0], m[7:2]};
        3'd3: rotr_mask8 = {m[2:0], m[7:3]};
        3'd4: rotr_mask8 = {m[3:0], m[7:4]};
        3'd5: rotr_mask8 = {m[4:0], m[7:5]};
        3'd6: rotr_mask8 = {m[5:0], m[7:6]};
        3'd7: rotr_mask8 = {m[6:0], m[7]};
      endcase
    end
  endfunction

  function automatic logic [3:0] popcount8(input logic [BYTES-1:0] m);
    logic [1:0] p0, p1, p2, p3;
    logic [2:0] q0, q1;
    begin
      p0 = {1'b0, m[0]} + {1'b0, m[1]};
      p1 = {1'b0, m[2]} + {1'b0, m[3]};
      p2 = {1'b0, m[4]} + {1'b0, m[5]};
      p3 = {1'b0, m[6]} + {1'b0, m[7]};
      q0 = {1'b0, p0}   + {1'b0, p1};
      q1 = {1'b0, p2}   + {1'b0, p3};
      popcount8 = {1'b0, q0} + {1'b0, q1};
    end
  endfunction

  function automatic logic [XLEN-1:0] extend_value(input logic [XLEN-1:0] value,
                                                   input logic [2:0] size,
                                                   input logic sign_);
    begin
      case (size)
        mosaic_pkg::SZ_BYTE: extend_value = sign_ ? {{56{value[7]}},value[7:0]} : {56'd0,value[7:0]};
        mosaic_pkg::SZ_HALF: extend_value = sign_ ? {{48{value[15]}},value[15:0]} : {48'd0,value[15:0]};
        mosaic_pkg::SZ_WORD: extend_value = sign_ ? {{32{value[31]}},value[31:0]} : {32'd0,value[31:0]};
        default: extend_value = value;
      endcase
    end
  endfunction

  // Balanced O(log2 ENTRIES) priority encoders and popcount.
  function automatic void lq_pick_first(
      input  logic [ENTRIES-1:0] mask,
      output logic               found,
      output logic [IDX_W-1:0]   idx
  );
    localparam int unsigned N_POW2 = 1 << IDX_W;
    logic [N_POW2-1:0] lvl_v;
    logic [IDX_W-1:0]  lvl_i [0:N_POW2-1];
    begin
      lvl_v = '0;
      for (int unsigned k = 0; k < N_POW2; k++) begin
        if (k < ENTRIES) begin
          lvl_v[k] = mask[k];
          lvl_i[k] = IDX_W'(k);
        end else begin
          lvl_v[k] = 1'b0;
          lvl_i[k] = '0;
        end
      end
      for (int unsigned s = 0; s < IDX_W; s++) begin
        int unsigned step;
        step = 1 << s;
        for (int unsigned k = 0; k < N_POW2; k += (2 * step)) begin
          if (!lvl_v[k] && lvl_v[k + step]) begin
            lvl_v[k] = 1'b1;
            lvl_i[k] = lvl_i[k + step];
          end
        end
      end
      found = lvl_v[0];
      idx   = lvl_i[0];
    end
  endfunction

  function automatic void lq_pick_last(
      input  logic [ENTRIES-1:0] mask,
      output logic               found,
      output logic [IDX_W-1:0]   idx
  );
    localparam int unsigned N_POW2 = 1 << IDX_W;
    logic [N_POW2-1:0] lvl_v;
    logic [IDX_W-1:0]  lvl_i [0:N_POW2-1];
    begin
      lvl_v = '0;
      for (int unsigned k = 0; k < N_POW2; k++) begin
        if (k < ENTRIES) begin
          lvl_v[k] = mask[k];
          lvl_i[k] = IDX_W'(k);
        end else begin
          lvl_v[k] = 1'b0;
          lvl_i[k] = '0;
        end
      end
      for (int unsigned s = 0; s < IDX_W; s++) begin
        int unsigned step;
        step = 1 << s;
        for (int unsigned k = 0; k < N_POW2; k += (2 * step)) begin
          if (lvl_v[k + step]) begin
            lvl_v[k] = 1'b1;
            lvl_i[k] = lvl_i[k + step];
          end
        end
      end
      found = lvl_v[0];
      idx   = lvl_i[0];
    end
  endfunction

  function automatic logic [CNT_W-1:0] lq_popcount(input logic [ENTRIES-1:0] bits);
    localparam int unsigned N_POW2 = 1 << IDX_W;
    logic [CNT_W-1:0] lvl [0:N_POW2-1];
    begin
      for (int unsigned k = 0; k < N_POW2; k++) begin
        lvl[k] = (k < ENTRIES) ? CNT_W'(bits[k]) : {CNT_W{1'b0}};
      end
      for (int unsigned s = 0; s < IDX_W; s++) begin
        int unsigned step;
        step = 1 << s;
        for (int unsigned k = 0; k < N_POW2; k += (2 * step)) begin
          lvl[k] = lvl[k] + lvl[k + step];
        end
      end
      lq_popcount = lvl[0];
    end
  endfunction

  function automatic logic [IDX_W-1:0] lq_popcount_idx(input logic [ENTRIES-1:0] bits);
    localparam int unsigned N_POW2 = 1 << IDX_W;
    logic [IDX_W-1:0] lvl [0:N_POW2-1];
    begin
      for (int unsigned k = 0; k < N_POW2; k++) begin
        lvl[k] = (k < ENTRIES) ? IDX_W'(bits[k]) : {IDX_W{1'b0}};
      end
      for (int unsigned s = 0; s < IDX_W; s++) begin
        int unsigned step;
        step = 1 << s;
        for (int unsigned k = 0; k < N_POW2; k += (2 * step)) begin
          lvl[k] = lvl[k] + lvl[k + step];
        end
      end
      lq_popcount_idx = lvl[0];
    end
  endfunction

  // Balanced O(log2 SQ_ENTRIES) highest-index-wins priority encoder.
  function automatic void sq_pick_last(
      input  logic [SQ_ENTRIES-1:0] mask,
      output logic                  found,
      output logic [SQ_IDX_W-1:0]   idx
  );
    localparam int unsigned N_POW2 = 1 << SQ_IDX_W;
    logic [N_POW2-1:0]   lvl_v;
    logic [SQ_IDX_W-1:0] lvl_i [0:N_POW2-1];
    begin
      lvl_v = '0;
      for (int unsigned k = 0; k < N_POW2; k++) begin
        if (k < SQ_ENTRIES) begin
          lvl_v[k] = mask[k];
          lvl_i[k] = SQ_IDX_W'(k);
        end else begin
          lvl_v[k] = 1'b0;
          lvl_i[k] = '0;
        end
      end
      for (int unsigned s = 0; s < SQ_IDX_W; s++) begin
        int unsigned step;
        step = 1 << s;
        for (int unsigned k = 0; k < N_POW2; k += (2 * step)) begin
          if (lvl_v[k + step]) begin
            lvl_v[k] = 1'b1;
            lvl_i[k] = lvl_i[k + step];
          end
        end
      end
      found = lvl_v[0];
      idx   = lvl_i[0];
    end
  endfunction

  // --------------------------------------------------- precomputed SQ view
  // Compute each SQ entry's effective address, device flag, word-aligned
  // even/odd dword tags & byte masks, lane-aligned store data, and ROB distance
  // ONCE per SQ slot instead of repeating inside ENTRIES x SQ_ENTRIES x BYTES!
  logic [DW_W-1:0]      sq_dw_c        [0:SQ_ENTRIES-1];
  logic [2:0]           sq_off_c       [0:SQ_ENTRIES-1];
  logic [HALF_DW_W-1:0] sq_even_tag_c  [0:SQ_ENTRIES-1];
  logic [HALF_DW_W-1:0] sq_odd_tag_c   [0:SQ_ENTRIES-1];
  logic [BYTES-1:0]     sq_even_mask_c [0:SQ_ENTRIES-1];
  logic [BYTES-1:0]     sq_odd_mask_c  [0:SQ_ENTRIES-1];
  logic [15:0]          sq_raw_mask_c  [0:SQ_ENTRIES-1];
  logic [XLEN-1:0]      sq_data_c      [0:SQ_ENTRIES-1];
  logic [XLEN-1:0]      sq_lane_data_c [0:SQ_ENTRIES-1];
  logic [2:0]           sq_size_c      [0:SQ_ENTRIES-1];
  logic [SQ_ENTRIES-1:0] sq_valid_c, sq_av_c, sq_dv_c, sq_is_dev_c;
  logic [ROB_INDEX_W-1:0] sq_ridx_c    [0:SQ_ENTRIES-1];
  logic [ROB_GEN_W-1:0]   sq_gen_c     [0:SQ_ENTRIES-1];
  logic [UOP_INDEX_W-1:0] sq_uop_c     [0:SQ_ENTRIES-1];
  logic [ROB_OCC_W-1:0]   sq_dist_c    [0:SQ_ENTRIES-1];
  fwd_src_t               sq_src_c     [0:SQ_ENTRIES-1];

  always_comb begin
    for (int unsigned j = 0; j < SQ_ENTRIES; j++) begin
      logic [XLEN-1:0]      ea_v;
      logic [DW_W-1:0]      dw_v;
      logic [HALF_DW_W-1:0] dw_hi1_v;
      logic [15:0]          raw_m_v;
      logic [BYTES-1:0]     eff_lo_v, eff_hi_v;
      ea_v            = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_BASE +: XLEN] +
                        sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_IMM  +: XLEN];
      dw_v            = ea_v[XLEN-1:3];
      dw_hi1_v        = dw_v[DW_W-1:1] + {{(HALF_DW_W-1){1'b0}}, 1'b1};
      sq_dw_c[j]      = dw_v;
      sq_off_c[j]     = ea_v[2:0];
      sq_data_c[j]    = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_DATA +: XLEN];
      sq_lane_data_c[j] = rotl_bytes(sq_data_c[j], ea_v[2:0]);
      sq_size_c[j]    = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_SIZE +: 3];
      sq_av_c[j]      = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_ADDR_VALID];
      sq_dv_c[j]      = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_DATA_VALID];
      sq_is_dev_c[j]  = mosaic_uop_pkg::is_device_addr(ea_v);
      sq_valid_c[j]   = (SQ_CNT_W'(j) < sq_count_i) && !sq_is_dev_c[j];
      sq_ridx_c[j]    = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_ID+UOP_INDEX_W+ROB_GEN_W +: ROB_INDEX_W];
      sq_gen_c[j]     = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_ID+UOP_INDEX_W +: ROB_GEN_W];
      sq_uop_c[j]     = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_ID +: UOP_INDEX_W];
      sq_dist_c[j]    = lq_rob_dist(sq_ridx_c[j]);
      sq_src_c[j]     = '{rob_index: sq_ridx_c[j], rob_gen: sq_gen_c[j], uop_index: sq_uop_c[j]};

      raw_m_v          = lq_access_masks(ea_v[2:0], sq_size_c[j], &dw_v);
      sq_raw_mask_c[j] = raw_m_v;
`ifdef MOSAIC_LQ_MUTANT_ALIGNED_WORD_ONLY
      eff_lo_v = 8'hff;
      eff_hi_v = 8'h00;
`else
      eff_lo_v = raw_m_v[7:0];
      eff_hi_v = raw_m_v[15:8];
`endif
      sq_even_tag_c[j]  = dw_v[0] ? dw_hi1_v : dw_v[DW_W-1:1];
      sq_odd_tag_c[j]   = dw_v[DW_W-1:1];
      sq_even_mask_c[j] = dw_v[0] ? eff_hi_v : eff_lo_v;
      sq_odd_mask_c[j]  = dw_v[0] ? eff_lo_v : eff_hi_v;
    end
  end

  // --------------------------------------------------- precomputed LQ view
  logic [HALF_DW_W-1:0] lq_even_tag_c  [0:ENTRIES-1];
  logic [HALF_DW_W-1:0] lq_odd_tag_c   [0:ENTRIES-1];
  logic [BYTES-1:0]     lq_even_mask_c [0:ENTRIES-1];
  logic [BYTES-1:0]     lq_odd_mask_c  [0:ENTRIES-1];
  logic [15:0]          lq_raw_mask_c  [0:ENTRIES-1];
  logic [ROB_OCC_W-1:0] lq_dist_c      [0:ENTRIES-1];
  logic [ENTRIES-1:0]   lq_atomic_c, lq_serial_eff_c;

  always_comb begin
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      logic [DW_W-1:0]      dw_v;
      logic [HALF_DW_W-1:0] dw_hi1_v;
      logic [15:0]          raw_m_v;
      dw_v              = ent_q[i].ea[XLEN-1:3];
      dw_hi1_v          = dw_v[DW_W-1:1] + {{(HALF_DW_W-1){1'b0}}, 1'b1};
      raw_m_v           = lq_access_masks(ent_q[i].ea[2:0], ent_q[i].size, &dw_v);
      lq_raw_mask_c[i]  = raw_m_v;
      lq_even_tag_c[i]  = dw_v[0] ? dw_hi1_v : dw_v[DW_W-1:1];
      lq_odd_tag_c[i]   = dw_v[DW_W-1:1];
      lq_even_mask_c[i] = dw_v[0] ? raw_m_v[15:8] : raw_m_v[7:0];
      lq_odd_mask_c[i]  = dw_v[0] ? raw_m_v[7:0]  : raw_m_v[15:8];
      lq_dist_c[i]      = lq_rob_dist(ent_q[i].id.rob_index);
      lq_atomic_c[i]    = atomic_valid_i && mosaic_uop_pkg::uop_id_eq(ent_q[i].id, atomic_id_i);
      lq_serial_eff_c[i] = ent_q[i].serial || ent_q[i].is_dev || lq_atomic_c[i];
    end
  end

  // ------------------------------------------------ issue & response select
  always_comb begin
    logic [ENTRIES-1:0] inflight_m, unissued_m, unissued2_m, rsp_m, rsp2_m;
    logic               older_ser_v;
    older_ser_v = 1'b0;
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      logic res_v;
      res_v         = (CNT_W'(i) < count_q);
      inflight_m[i] = res_v && ent_q[i].issued && !ent_q[i].done;
      unissued_m[i] = res_v && !ent_q[i].issued && !older_ser_v;
      if (res_v && lq_serial_eff_c[i]) older_ser_v = 1'b1;
      rsp_m[i]      = inflight_m[i] && mosaic_uop_pkg::uop_id_eq(ent_q[i].id, rsp_i.id);
      rsp2_m[i]     = dual_lq_en_i && rsp2_valid_i && inflight_m[i] &&
                      mosaic_uop_pkg::uop_id_eq(ent_q[i].id, rsp2_i.id);
    end
    o_inflight_count = lq_popcount(inflight_m);
    lq_pick_first(unissued_m, issue_found_c, issue_idx_c);
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      unissued2_m[i] = dual_lq_en_i && issue_found_c && unissued_m[i] &&
                       (IDX_W'(i) != issue_idx_c) && !lq_serial_eff_c[i];
    end
    lq_pick_first(unissued2_m, issue2_found_c, issue2_idx_c);
    lq_pick_last(rsp_m,  rsp_found_c,  rsp_idx_c);
    lq_pick_last(rsp2_m, rsp2_found_c, rsp2_idx_c);
`ifdef MOSAIC_LQ_MUTANT_RESPONSE_HEAD
    rsp_idx_c = '0;
`endif
  end

  assign issue_addr_c    = ent_q[issue_idx_c].ea;
  assign issue_atomic_c  = lq_atomic_c[issue_idx_c];
  assign issue_device_c  = ent_q[issue_idx_c].is_dev;
  assign sq_query_addr_o = issue_addr_c;
  assign sq_query_size_o = ent_q[issue_idx_c].size;
  assign issue2_addr_c   = ent_q[issue2_idx_c].ea;
  assign issue2_atomic_c = lq_atomic_c[issue2_idx_c];
  assign issue2_device_c = ent_q[issue2_idx_c].is_dev;

  // ------------------------------------------------ issue-time SQ forwarding
  // Word-aligned even/odd dword compare + 8-bit lane masks; lane winner selected
  // via O(log2 SQ_ENTRIES) tree and rotated ONCE at output by load offset.
  always_comb begin
    logic [SQ_ENTRIES-1:0] q_match_m, q_blk_m;
    logic [SQ_ENTRIES-1:0] unk0_m, unk1_m, unk_h0_m, unk_h1_m;
    logic [BYTES-1:0]      ov_lane0 [0:SQ_ENTRIES-1];
    logic [BYTES-1:0]      ov_lane1 [0:SQ_ENTRIES-1];
    logic [BYTES-1:0]      lane_fwd0_m, lane_miss0_m, lane_fwd1_m, lane_miss1_m;
    logic [XLEN-1:0]       lane_data0_v, lane_data1_v;
    logic [SQ_IDX_W-1:0]   q_win_idx;
    logic                  q_win_v;
    logic [DW_W-1:0]       iss0_dw_v;
    logic [2:0]            iss0_off_v, iss1_off_v;
    logic [15:0]           iss0_raw_m_v;
    logic [HALF_DW_W-1:0]  iss0_ev_tag_v, iss0_od_tag_v, iss1_ev_tag_v, iss1_od_tag_v;
    logic [BYTES-1:0]      iss0_ev_m_v, iss0_od_m_v, iss1_ev_m_v, iss1_od_m_v;

    iss0_dw_v     = issue_addr_c[XLEN-1:3];
    iss0_off_v    = issue_addr_c[2:0];
    iss0_raw_m_v  = lq_raw_mask_c[issue_idx_c];
    iss0_ev_tag_v = lq_even_tag_c[issue_idx_c];
    iss0_od_tag_v = lq_odd_tag_c[issue_idx_c];
    iss0_ev_m_v   = lq_even_mask_c[issue_idx_c];
    iss0_od_m_v   = lq_odd_mask_c[issue_idx_c];

    iss1_off_v    = issue2_addr_c[2:0];
    iss1_ev_tag_v = lq_even_tag_c[issue2_idx_c];
    iss1_od_tag_v = lq_odd_tag_c[issue2_idx_c];
    iss1_ev_m_v   = lq_even_mask_c[issue2_idx_c];
    iss1_od_m_v   = lq_odd_mask_c[issue2_idx_c];

    for (int unsigned j = 0; j < SQ_ENTRIES; j++) begin
      logic is_older, is_older2, is_older_head, is_older_head1;
      logic [BYTES-1:0] ov0_ev_v, ov0_od_v, ov1_ev_v, ov1_od_v;
`ifdef MOSAIC_LQ_MUTANT_YOUNGER_FORWARDS
      is_older       = 1'b1;
      is_older2      = 1'b1;
      is_older_head  = 1'b1;
      is_older_head1 = 1'b1;
`else
      is_older = sq_is_older_dist(SQ_CNT_W'(j), sq_dist_c[j], sq_gen_c[j], sq_uop_c[j],
                                  lq_dist_c[issue_idx_c], ent_q[issue_idx_c].id.rob_gen, ent_q[issue_idx_c].id.uop_index);
      is_older2 = sq_is_older_dist(SQ_CNT_W'(j), sq_dist_c[j], sq_gen_c[j], sq_uop_c[j],
                                   lq_dist_c[issue2_idx_c], ent_q[issue2_idx_c].id.rob_gen, ent_q[issue2_idx_c].id.uop_index);
      is_older_head = sq_is_older_dist(SQ_CNT_W'(j), sq_dist_c[j], sq_gen_c[j], sq_uop_c[j],
                                       lq_dist_c[0], ent_q[0].id.rob_gen, ent_q[0].id.uop_index);
      is_older_head1 = sq_is_older_dist(SQ_CNT_W'(j), sq_dist_c[j], sq_gen_c[j], sq_uop_c[j],
                                        lq_dist_c[1], ent_q[1].id.rob_gen, ent_q[1].id.uop_index);
`endif
      q_blk_m[j]  = sq_valid_c[j] && !sq_av_c[j];
      unk0_m[j]   = q_blk_m[j] && is_older;
      unk1_m[j]   = q_blk_m[j] && is_older2;
      unk_h0_m[j] = q_blk_m[j] && is_older_head;
      unk_h1_m[j] = q_blk_m[j] && is_older_head1;

      q_match_m[j] = sq_valid_c[j] && sq_av_c[j] && sq_dv_c[j] && !sq_size_c[j][2] &&
                     (sq_dw_c[j] == iss0_dw_v) &&
                     ((iss0_raw_m_v & ~sq_raw_mask_c[j]) == 16'd0);

      ov0_ev_v = (sq_even_tag_c[j] == iss0_ev_tag_v) ? (iss0_ev_m_v & sq_even_mask_c[j]) : 8'd0;
      ov0_od_v = (sq_odd_tag_c[j]  == iss0_od_tag_v) ? (iss0_od_m_v & sq_odd_mask_c[j])  : 8'd0;
      ov_lane0[j] = (sq_valid_c[j] && sq_av_c[j] && is_older &&
                     !issue_atomic_c && !issue_device_c)
                    ? (ov0_ev_v | ov0_od_v) : 8'd0;

      ov1_ev_v = (sq_even_tag_c[j] == iss1_ev_tag_v) ? (iss1_ev_m_v & sq_even_mask_c[j]) : 8'd0;
      ov1_od_v = (sq_odd_tag_c[j]  == iss1_od_tag_v) ? (iss1_od_m_v & sq_odd_mask_c[j])  : 8'd0;
      ov_lane1[j] = (dual_lq_en_i && sq_valid_c[j] && sq_av_c[j] && is_older2 &&
                     !issue2_atomic_c && !issue2_device_c)
                    ? (ov1_ev_v | ov1_od_v) : 8'd0;
    end

    q_blocked_c                = |q_blk_m;
    older_addr_unknown_c       = |unk0_m;
    older2_addr_unknown_c      = |unk1_m;
    head_older_addr_unknown_c  = |unk_h0_m;
    head1_older_addr_unknown_c = |unk_h1_m;

    sq_pick_last(q_match_m, q_win_v, q_win_idx);
    q_valid_c = q_win_v;
    q_data_c  = q_win_v ? (sq_data_c[q_win_idx] << {sq_off_c[q_win_idx], 3'b000}) : {XLEN{1'b0}};

    lane_fwd0_m    = '0;
    lane_miss0_m   = '0;
    lane_data0_v   = '0;
    fwd_src_lane_c = '0;
    lane_fwd1_m    = '0;
    lane_miss1_m   = '0;
    lane_data1_v   = '0;
    fwd2_src_lane_c = '0;

    for (int unsigned p = 0; p < BYTES; p++) begin
      logic [SQ_ENTRIES-1:0] hit0_vec, hit1_vec;
      logic                  win0_v, win1_v;
      logic [SQ_IDX_W-1:0]   win0_j, win1_j;
      for (int unsigned j = 0; j < SQ_ENTRIES; j++) begin
        hit0_vec[j] = ov_lane0[j][p];
        hit1_vec[j] = ov_lane1[j][p];
      end
      sq_pick_last(hit0_vec, win0_v, win0_j);
      if (win0_v) begin
        lane_fwd0_m[p]                      = sq_dv_c[win0_j] && !sq_size_c[win0_j][2];
        lane_miss0_m[p]                     = !sq_dv_c[win0_j] || sq_size_c[win0_j][2];
        lane_data0_v[p*8 +: 8]              = sq_lane_data_c[win0_j][p*8 +: 8];
        fwd_src_lane_c[p*SRC_ID_W +: SRC_ID_W] = sq_src_c[win0_j];
      end
      sq_pick_last(hit1_vec, win1_v, win1_j);
      if (win1_v) begin
        lane_fwd1_m[p]                       = sq_dv_c[win1_j] && !sq_size_c[win1_j][2];
        lane_miss1_m[p]                      = !sq_dv_c[win1_j] || sq_size_c[win1_j][2];
        lane_data1_v[p*8 +: 8]               = sq_lane_data_c[win1_j][p*8 +: 8];
        fwd2_src_lane_c[p*SRC_ID_W +: SRC_ID_W] = sq_src_c[win1_j];
      end
    end

    fwd_mask_c  = rotr_mask8(lane_fwd0_m,  iss0_off_v);
    missing_c   = rotr_mask8(lane_miss0_m, iss0_off_v);
    fwd_data_c  = rotr_bytes(lane_data0_v, iss0_off_v);
    fwd2_mask_c = rotr_mask8(lane_fwd1_m,  iss1_off_v);
    missing2_c  = rotr_mask8(lane_miss1_m, iss1_off_v);
    fwd2_data_c = rotr_bytes(lane_data1_v, iss1_off_v);
`ifdef MOSAIC_LQ_MUTANT_MEMORY_OVER_STORE
    fwd_mask_c  = '0;
    fwd2_mask_c = '0;
`endif
  end

`ifdef MOSAIC_LQ_MUTANT_IGNORE_BLOCK
  assign blocked_c  = |missing_c;
  assign blocked2_c = |missing2_c;
`else
  assign blocked_c = (spec_en_i && !spec_q[issue_idx_c].replayed)
      ? (|missing_c)
      : ((spec_en_i ? older_addr_unknown_c : sq_query_blocked_i) || (|missing_c));
  assign blocked2_c = (spec_en_i && !spec_q[issue2_idx_c].replayed)
      ? (|missing2_c)
      : (older2_addr_unknown_c || (|missing2_c));
`endif
  assign q_mismatch_c = sq_query_valid_i != q_valid_c || sq_query_blocked_i != q_blocked_c ||
                        (q_valid_c && sq_query_data_i != q_data_c);

  // Compact mode-selected age key per SQ entry so late-alias snap_older does
  // ONE narrow mux per (i, lane) instead of three separate wide $bmux trees.
  localparam int unsigned AGE_KEY_HI_W = (ROB_OCC_W > ROB_GEN_W) ? ROB_OCC_W : ROB_GEN_W;
  localparam int unsigned AGE_KEY_W    = AGE_KEY_HI_W + UOP_INDEX_W;
  logic [AGE_KEY_W-1:0] sq_age_key_c [0:SQ_ENTRIES-1];
  always_comb begin
    for (int unsigned j = 0; j < SQ_ENTRIES; j++) begin
      if (use_rob_age_i) begin
        sq_age_key_c[j] = {AGE_KEY_HI_W'(sq_dist_c[j]), sq_uop_c[j]};
      end else begin
        sq_age_key_c[j] = {AGE_KEY_HI_W'(sq_gen_c[j]), sq_uop_c[j]};
      end
    end
  end

  // ------------------------------------------------ late-alias violation CAM
  // Word-aligned even/odd dword CAM per (i, j) + O(log2 SQ_ENTRIES) youngest-
  // aliasing-store reduction per dword lane (reduces snap_older from
  // ENTRIES*SQ_ENTRIES*BYTES to ENTRIES*BYTES while staying 100% bit-exact!).
  always_comb begin
    logic [IDX_W-1:0] viol_idx_v;
    logic             viol_found_v;
    raw_violation_c      = '0;
    violation_c          = '0;
    violation_valid_o    = 1'b0;
    violation_id_o       = '0;
    replay_inc_c         = '0;
    rollback_fwd_bytes_c = '0;
    rollback_mem_bytes_c = '0;

    for (int unsigned i = 0; i < ENTRIES; i++) begin
      logic                  can_viol_v;
      logic [BYTES-1:0]      fwd_lane_m_v;
      logic [BYTES-1:0]      alias_lane_j [0:SQ_ENTRIES-1];
      logic [BYTES-1:0]      any_alias_lane_v;
      logic [BYTES-1:0]      snap_viol_lane_v;
      can_viol_v   = (CNT_W'(i) < count_q) && ent_q[i].issued && spec_q[i].spec_bypassed &&
                     !spec_q[i].replay_pending && !ent_q[i].serial &&
                     !flush_valid_i && !pflush_valid_i;
      fwd_lane_m_v = rotl_mask8(ent_q[i].fwd_mask, ent_q[i].ea[2:0]);
      any_alias_lane_v = '0;

      for (int unsigned j = 0; j < SQ_ENTRIES; j++) begin
        logic             is_older_st_v, sq_ok_v;
        logic [BYTES-1:0] ev_ov_v, od_ov_v, ov_lane_v;
        is_older_st_v = sq_is_older_dist(SQ_CNT_W'(j), sq_dist_c[j], sq_gen_c[j], sq_uop_c[j],
                                         lq_dist_c[i], ent_q[i].id.rob_gen, ent_q[i].id.uop_index);
        sq_ok_v = can_viol_v && sq_valid_c[j] && sq_av_c[j] && is_older_st_v;
        ev_ov_v = (lq_even_tag_c[i] == sq_even_tag_c[j]) ? (lq_even_mask_c[i] & sq_even_mask_c[j]) : 8'd0;
        od_ov_v = (lq_odd_tag_c[i]  == sq_odd_tag_c[j])  ? (lq_odd_mask_c[i]  & sq_odd_mask_c[j])  : 8'd0;
`ifdef MOSAIC_LQ_MUTANT_ALWAYS_REPLAY_LATE
        ov_lane_v = lq_even_mask_c[i] | lq_odd_mask_c[i];
`elsif MOSAIC_LQ_MUTANT_ALIAS_BYTE0_ONLY
        ov_lane_v = (ev_ov_v | od_ov_v) & (8'd1 << ent_q[i].ea[2:0]);
`else
        ov_lane_v = ev_ov_v | od_ov_v;
`endif
        alias_lane_j[j]  = sq_ok_v ? ov_lane_v : 8'd0;
        any_alias_lane_v = any_alias_lane_v | alias_lane_j[j];
      end

      snap_viol_lane_v = '0;
      for (int unsigned p = 0; p < BYTES; p++) begin
        logic [SQ_ENTRIES-1:0]  p_hits_v;
        logic                   p_any_v;
        logic [SQ_IDX_W-1:0]    p_win_j;
        fwd_src_t               snap_v;
        logic [ROB_OCC_W-1:0]   snap_dist_v;
        logic [AGE_KEY_W-1:0]   win_key_v;
        logic [ROB_OCC_W-1:0]   win_dist_v;
        logic [ROB_GEN_W-1:0]   win_gen_v;
        logic [UOP_INDEX_W-1:0] win_uop_v;
        logic                   snap_older_v;
        for (int unsigned j = 0; j < SQ_ENTRIES; j++) begin
          p_hits_v[j] = alias_lane_j[j][p];
        end
        sq_pick_last(p_hits_v, p_any_v, p_win_j);
        win_key_v   = sq_age_key_c[p_win_j];
        win_uop_v   = win_key_v[UOP_INDEX_W-1:0];
        win_dist_v  = win_key_v[UOP_INDEX_W +: ROB_OCC_W];
        win_gen_v   = win_key_v[UOP_INDEX_W +: ROB_GEN_W];
        snap_v      = ent_q[i].fwd_src_lane[p*SRC_ID_W +: SRC_ID_W];
        snap_dist_v = lq_rob_dist(snap_v.rob_index);
        if (use_rob_age_i) begin
          snap_older_v = {snap_dist_v, snap_v.uop_index} < {win_dist_v, win_uop_v};
        end else begin
          snap_older_v = older(snap_v.rob_gen, win_gen_v, snap_v.uop_index, win_uop_v);
        end
        snap_viol_lane_v[p] = p_any_v && snap_older_v;
      end

      raw_violation_c[i] = |(any_alias_lane_v & ~fwd_lane_m_v) ||
                           |(snap_viol_lane_v &  fwd_lane_m_v);
`ifdef MOSAIC_LQ_MUTANT_NO_LATE_ALIAS_REPLAY
      raw_violation_c[i] = 1'b0;
`endif
    end

    lq_pick_first(raw_violation_c, viol_found_v, viol_idx_v);
    violation_valid_o = viol_found_v;
    violation_id_o    = viol_found_v ? ent_q[viol_idx_v].id : '0;

    for (int unsigned i = 0; i < ENTRIES; i++) begin
      logic [BYTES-1:0] sz_m_v;
      sz_m_v = size_byte_mask(ent_q[i].size);
      if (raw_violation_c[i]) begin
        violation_c[i] = 1'b1;
      end else if (viol_found_v && (IDX_W'(i) > viol_idx_v) &&
                   (CNT_W'(i) < count_q) && ent_q[i].issued &&
                   !spec_q[i].replay_pending && !ent_q[i].serial &&
                   !flush_valid_i && !pflush_valid_i) begin
`ifndef MOSAIC_LQ_MUTANT_REPLAY_LOAD_ONLY
        violation_c[i] = 1'b1;
`endif
      end
      if (violation_c[i] && ent_q[i].done && !ent_q[i].resp_fault) begin
        rollback_fwd_bytes_c = rollback_fwd_bytes_c + 8'(popcount8(sz_m_v &  ent_q[i].fwd_mask));
        rollback_mem_bytes_c = rollback_mem_bytes_c + 8'(popcount8(sz_m_v & ~ent_q[i].fwd_mask));
      end
    end
    replay_inc_c = 8'(lq_popcount(violation_c));
  end

  // ------------------------------------------------ fast SQ forward checks
  always_comb begin
    logic [BYTES-1:0] iss0_sz_m, iss1_sz_m;
    iss0_sz_m       = size_byte_mask(ent_q[issue_idx_c].size);
    all_bytes_fwd_c = !ent_q[issue_idx_c].size[2] && ((iss0_sz_m & ~fwd_mask_c) == 8'd0);
    case (ent_q[issue_idx_c].size)
      mosaic_pkg::SZ_BYTE:   issue_aligned_c = 1'b1;
      mosaic_pkg::SZ_HALF:   issue_aligned_c = (issue_addr_c[0]   == 1'b0);
      mosaic_pkg::SZ_WORD:   issue_aligned_c = (issue_addr_c[1:0] == 2'b00);
      mosaic_pkg::SZ_DBL:    issue_aligned_c = (issue_addr_c[2:0] == 3'b000);
      default:               issue_aligned_c = 1'b0;
    endcase
    fast_sq_data_c = extend_value(fwd_data_c, ent_q[issue_idx_c].size, ent_q[issue_idx_c].signed_);

    iss1_sz_m        = size_byte_mask(ent_q[issue2_idx_c].size);
    all_bytes_fwd2_c = !ent_q[issue2_idx_c].size[2] && ((iss1_sz_m & ~fwd2_mask_c) == 8'd0);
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
                         ent_q[0].is_cacheable;

  assign fast_sq_fwd_ooo_c = fast_sq_fwd_ok_i && issue_found_c && (issue_idx_c != '0) &&
                             !ent_q[issue_idx_c].done && !ent_q[issue_idx_c].issued &&
                             !issue_atomic_c && !issue_device_c &&
                             !blocked_c && !older_addr_unknown_c && !offer_q &&
                             !flush_valid_i && !pflush_valid_i && !violation_c[issue_idx_c] &&
                             all_bytes_fwd_c && issue_aligned_c &&
                             ent_q[issue_idx_c].is_cacheable;

  assign fast_sq_fwd2_ooo_c = dual_lq_en_i && fast_sq_fwd_ok_i && issue2_found_c &&
                              !ent_q[issue2_idx_c].done && !ent_q[issue2_idx_c].issued &&
                              !issue2_atomic_c && !issue2_device_c &&
                              !blocked2_c && !older2_addr_unknown_c &&
                              !flush_valid_i && !pflush_valid_i && !violation_c[issue2_idx_c] &&
                              all_bytes_fwd2_c && issue2_aligned_c &&
                              ent_q[issue2_idx_c].is_cacheable;

  // ----------------------------------------- draining-store overlap check
  // Word-aligned even/odd dword + byte-mask overlap check against draining store.
  logic [HALF_DW_W-1:0] sqi_even_tag_c, sqi_odd_tag_c;
  logic [BYTES-1:0]     sqi_even_mask_c, sqi_odd_mask_c;
  always_comb begin
    logic [DW_W-1:0]      dw_v;
    logic [HALF_DW_W-1:0] dw_hi1_v;
    logic [15:0]          m_v;
    dw_v            = sq_inflight_pa_i[XLEN-1:3];
    dw_hi1_v        = dw_v[DW_W-1:1] + {{(HALF_DW_W-1){1'b0}}, 1'b1};
    m_v             = lq_access_masks(sq_inflight_pa_i[2:0], sq_inflight_size_i, &dw_v);
    sqi_even_tag_c  = dw_v[0] ? dw_hi1_v : dw_v[DW_W-1:1];
    sqi_odd_tag_c   = dw_v[DW_W-1:1];
    sqi_even_mask_c = dw_v[0] ? m_v[15:8] : m_v[7:0];
    sqi_odd_mask_c  = dw_v[0] ? m_v[7:0]  : m_v[15:8];
  end

  logic sqi_exact_ov0_c, sqi_exact_ov1_c;
  assign sqi_exact_ov0_c = ent_q[issue_idx_c].size[2] || sq_inflight_size_i[2] ||
                           ((lq_even_tag_c[issue_idx_c] == sqi_even_tag_c) &&
                            |(lq_even_mask_c[issue_idx_c] & sqi_even_mask_c)) ||
                           ((lq_odd_tag_c[issue_idx_c] == sqi_odd_tag_c) &&
                            |(lq_odd_mask_c[issue_idx_c] & sqi_odd_mask_c));
  assign sqi_exact_ov1_c = ent_q[issue2_idx_c].size[2] || sq_inflight_size_i[2] ||
                           ((lq_even_tag_c[issue2_idx_c] == sqi_even_tag_c) &&
                            |(lq_even_mask_c[issue2_idx_c] & sqi_even_mask_c)) ||
                           ((lq_odd_tag_c[issue2_idx_c] == sqi_odd_tag_c) &&
                            |(lq_odd_mask_c[issue2_idx_c] & sqi_odd_mask_c));

  logic sq_inflight_blk_c, sq_inflight_blk2_c;
  assign sq_inflight_blk_c = sq_inflight_i &&
                             (sq_inflight_blk_all_i || issue_atomic_c || issue_device_c ||
                              (sq_inflight_exact_en_i
                               ? sqi_exact_ov0_c
                               : ((issue_addr_c[XLEN-1:6] == sq_inflight_pa_i[XLEN-1:6]) ||
                                  ((({1'b0, issue_addr_c[5:0]} + 7'd8) > 7'd64) &&
                                   ((issue_addr_c[XLEN-1:6] + {{(XLEN-7){1'b0}}, 1'b1}) == sq_inflight_pa_i[XLEN-1:6])))));
  assign sq_inflight_blk2_c = sq_inflight_i &&
                              (sq_inflight_blk_all_i || issue2_atomic_c || issue2_device_c ||
                               (sq_inflight_exact_en_i
                                ? sqi_exact_ov1_c
                                : ((issue2_addr_c[XLEN-1:6] == sq_inflight_pa_i[XLEN-1:6]) ||
                                   ((({1'b0, issue2_addr_c[5:0]} + 7'd8) > 7'd64) &&
                                    ((issue2_addr_c[XLEN-1:6] + {{(XLEN-7){1'b0}}, 1'b1}) == sq_inflight_pa_i[XLEN-1:6])))));

  // ------------------------------------------------ downstream memory ports
  assign req_valid_o = issue_found_c && !flush_valid_i && !pflush_valid_i && !fast_sq_fwd_c && !fast_sq_fwd_ooo_c &&
      (!blocked_c || issue_atomic_c || issue_device_c) &&
      (offer_q || (!sq_inflight_blk_c &&
       (!(issue_atomic_c || issue_device_c) || (issue_idx_c == '0 && o_inflight_count == '0))));
  always_comb begin
    req_o         = '0;
    req_o.id      = ent_q[issue_idx_c].id;
    req_o.base    = ent_q[issue_idx_c].base;
    req_o.imm     = ent_q[issue_idx_c].imm;
    req_o.size    = ent_q[issue_idx_c].size;
    req_o.signed_ = ent_q[issue_idx_c].signed_;
    req_o.amo_op  = mosaic_pkg::AMO_ADD;
  end
  assign req2_valid_o = dual_lq_en_i && issue2_found_c && !flush_valid_i && !pflush_valid_i &&
                        !fast_sq_fwd2_ooo_c && !blocked2_c && !sq_inflight_blk2_c &&
                        !issue2_atomic_c && !issue2_device_c;
  always_comb begin
    req2_o         = '0;
    req2_o.id      = ent_q[issue2_idx_c].id;
    req2_o.base    = ent_q[issue2_idx_c].base;
    req2_o.imm     = ent_q[issue2_idx_c].imm;
    req2_o.size    = ent_q[issue2_idx_c].size;
    req2_o.signed_ = ent_q[issue2_idx_c].signed_;
    req2_o.amo_op  = mosaic_pkg::AMO_ADD;
  end
  assign rsp_ready_o     = 1'b1;
  assign rsp2_ready_o    = 1'b1;
  assign issue_accept_c  = req_valid_o && req_ready_i;
  assign issue2_accept_c = req2_valid_o && req2_ready_i;
  assign l0_direct0_c    = ooo_wb_en_i && issue_accept_c && l0_hit0_i && !issue_atomic_c && !issue_device_c;
  assign l0_direct1_c    = dual_lq_en_i && ooo_wb_en_i && issue2_accept_c && l0_hit1_i && !issue2_atomic_c && !issue2_device_c;
  assign complete_c      = rsp_valid_i && rsp_ready_o && rsp_found_c && !flush_valid_i;
  assign complete2_c     = dual_lq_en_i && rsp2_valid_i && rsp2_ready_o && rsp2_found_c && !flush_valid_i;
  assign handoff_c       = count_q != '0 && ent_q[0].done && !violation_c[0] &&
                           !spec_q[0].replay_pending &&
                           !(spec_q[0].spec_bypassed && head_older_addr_unknown_c) &&
                           (!result_valid_q || result_ready_i) && !flush_valid_i && !pflush_valid_i;
  assign fast_head_complete_c = fast_lq_en_i && (count_q != '0) && !ent_q[0].done &&
                                complete_c && (rsp_idx_c == '0) &&
                                !spec_q[0].replay_pending && !violation_c[0] &&
                                !(spec_q[0].spec_bypassed && head_older_addr_unknown_c) &&
                                (!result_valid_q || result_ready_i) && !flush_valid_i && !pflush_valid_i;
  assign fast_head2_complete_c = dual_lq_en_i && fast_lq_en_i && (count_q != '0) && !ent_q[0].done &&
                                 complete2_c && (rsp2_idx_c == '0) &&
                                 !spec_q[0].replay_pending && !violation_c[0] &&
                                 !(spec_q[0].spec_bypassed && head_older_addr_unknown_c) &&
                                 (!result_valid_q || result_ready_i) && !flush_valid_i && !pflush_valid_i;
  assign handoff0_c = handoff_c || fast_head_complete_c || fast_head2_complete_c || fast_sq_fwd_c;
  assign handoff1_c = dual_lq_en_i && handoff0_c && (count_q >= CNT_W'(2)) &&
                      (ent_q[1].done || fast_lq_en_i) &&
                      res1_next_c.done && !spec_pre_d[1].replay_pending && !violation_c[1] &&
                      !(spec_pre_d[1].spec_bypassed && head1_older_addr_unknown_c) &&
                      (!result2_valid_q || result2_ready_i) && !flush_valid_i && !pflush_valid_i;

  // ------------------------------------------------ byte merge & tallying
  always_comb begin
    logic [BYTES-1:0] sz_iss0_m, sz_iss1_m, sz_rsp0_m, sz_rsp1_m;
    sz_iss0_m = size_byte_mask(ent_q[issue_idx_c].size);
    sz_iss1_m = size_byte_mask(ent_q[issue2_idx_c].size);
    sz_rsp0_m = size_byte_mask(ent_q[rsp_idx_c].size);
    sz_rsp1_m = size_byte_mask(ent_q[rsp2_idx_c].size);

    l0_merged0_c = l0_data0_i;
    for (int unsigned b = 0; b < BYTES; b++) begin
      if (fwd_mask_c[b]) l0_merged0_c[b*8 +: 8] = fwd_data_c[b*8 +: 8];
    end
    l0_fwd0_bytes_c = popcount8(sz_iss0_m &  fwd_mask_c);
    l0_mem0_bytes_c = popcount8(sz_iss0_m & ~fwd_mask_c);
    l0_ext0_c       = extend_value(l0_merged0_c, ent_q[issue_idx_c].size, ent_q[issue_idx_c].signed_);

    l0_merged1_c = l0_data1_i;
    for (int unsigned b = 0; b < BYTES; b++) begin
      if (fwd2_mask_c[b]) l0_merged1_c[b*8 +: 8] = fwd2_data_c[b*8 +: 8];
    end
    l0_fwd1_bytes_c = popcount8(sz_iss1_m &  fwd2_mask_c);
    l0_mem1_bytes_c = popcount8(sz_iss1_m & ~fwd2_mask_c);
    l0_ext1_c       = extend_value(l0_merged1_c, ent_q[issue2_idx_c].size, ent_q[issue2_idx_c].signed_);

    response_mask_c = ent_q[rsp_idx_c].fwd_mask;
    merged_c        = rsp_i.data;
`ifdef MOSAIC_LQ_MUTANT_COMPLETION_FORWARD
    response_mask_c = fwd_mask_c;
`endif
    for (int unsigned b = 0; b < BYTES; b++) begin
      if (response_mask_c[b]) begin
`ifdef MOSAIC_LQ_MUTANT_COMPLETION_FORWARD
        merged_c[b*8 +: 8] = fwd_data_c[b*8 +: 8];
`else
        merged_c[b*8 +: 8] = ent_q[rsp_idx_c].data[b*8 +: 8];
`endif
      end
    end
    extended_c  = extend_value(merged_c, ent_q[rsp_idx_c].size, ent_q[rsp_idx_c].signed_);
    fwd_bytes_c = popcount8(sz_rsp0_m &  response_mask_c);
    mem_bytes_c = popcount8(sz_rsp0_m & ~response_mask_c);

    response2_mask_c = ent_q[rsp2_idx_c].fwd_mask;
    merged2_c        = rsp2_i.data;
    for (int unsigned b = 0; b < BYTES; b++) begin
      if (response2_mask_c[b]) begin
        merged2_c[b*8 +: 8] = ent_q[rsp2_idx_c].data[b*8 +: 8];
      end
    end
    extended2_c  = extend_value(merged2_c, ent_q[rsp2_idx_c].size, ent_q[rsp2_idx_c].signed_);
    fwd2_bytes_c = popcount8(sz_rsp1_m &  response2_mask_c);
    mem2_bytes_c = popcount8(sz_rsp1_m & ~response2_mask_c);
  end

  // Wave 12E-1: Registered-response-only entry overlay (`ent_rsp_d`) carries ONLY
  // `ent_q` + `violation_c` + `complete_c` + `complete2_c` (strictly independent of
  // issue-time combinational `l0_direct*` and `fast_sq_fwd*`) so bypassed load
  // results onto `result*_o` cannot form any combinational loop with upstream paths.
  // Wave 13B-1a: Static per-slot loops replace dynamic-index array field writes
  // to eliminate 60x full-array $demux/$bwmux trees (>250 kGE on W4-MCU!).
  always_comb begin
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      logic hit_rsp0_v, hit_rsp1_v;
      // Note: violation_c, complete_c, and complete2_c are already gated by !flush_valid_i.
      hit_rsp0_v    = complete_c  && (rsp_idx_c  == IDX_W'(i));
      hit_rsp1_v    = complete2_c && (rsp2_idx_c == IDX_W'(i));
      ent_rsp_d[i]  = ent_q[i];
      spec_rsp_d[i] = spec_q[i];
      if (violation_c[i]) begin
`ifndef MOSAIC_LQ_MUTANT_REPLAY_NO_THROTTLE
        spec_rsp_d[i].replayed = 1'b1;
`endif
        if (ent_q[i].done || hit_rsp0_v || hit_rsp1_v) begin
          ent_rsp_d[i].issued          = 1'b0;
          ent_rsp_d[i].done            = 1'b0;
          ent_rsp_d[i].result_sent     = 1'b0;
          spec_rsp_d[i].replay_pending = 1'b0;
          spec_rsp_d[i].spec_bypassed  = 1'b0;
        end else begin
          spec_rsp_d[i].replay_pending = 1'b1;
        end
      end
      if (hit_rsp0_v) begin
        if (spec_q[i].replay_pending || violation_c[i]) begin
          ent_rsp_d[i].issued          = 1'b0;
          ent_rsp_d[i].done            = 1'b0;
          ent_rsp_d[i].result_sent     = 1'b0;
          spec_rsp_d[i].replay_pending = 1'b0;
          spec_rsp_d[i].spec_bypassed  = 1'b0;
        end else begin
          ent_rsp_d[i].done       = 1'b1;
          ent_rsp_d[i].resp_cause = rsp_i.cause;
          ent_rsp_d[i].resp_tval  = rsp_i.tval;
          ent_rsp_d[i].resp_fault = rsp_i.fault;
          ent_rsp_d[i].data       = rsp_i.fault ? rsp_i.data : extended_c;
          ent_rsp_d[i].fwd_mask   = rsp_i.fault ? '0 : response_mask_c;
        end
      end
      if (hit_rsp1_v) begin
        if (spec_q[i].replay_pending || violation_c[i]) begin
          ent_rsp_d[i].issued          = 1'b0;
          ent_rsp_d[i].done            = 1'b0;
          ent_rsp_d[i].result_sent     = 1'b0;
          spec_rsp_d[i].replay_pending = 1'b0;
          spec_rsp_d[i].spec_bypassed  = 1'b0;
        end else begin
          ent_rsp_d[i].done       = 1'b1;
          ent_rsp_d[i].resp_cause = rsp2_i.cause;
          ent_rsp_d[i].resp_tval  = rsp2_i.tval;
          ent_rsp_d[i].resp_fault = rsp2_i.fault;
          ent_rsp_d[i].data       = rsp2_i.fault ? rsp2_i.data : extended2_c;
          ent_rsp_d[i].fwd_mask   = rsp2_i.fault ? '0 : response2_mask_c;
        end
      end
    end
  end

  // Full next-state entry overlay adds same-cycle issue / l0_direct / fast_sq_fwd.
  // Note: issue_accept_c, issue2_accept_c, fast_sq_fwd* are already gated by !flush_valid_i.
  always_comb begin
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      logic hit_iss0_v, hit_iss1_v;
      hit_iss0_v    = (issue_idx_c  == IDX_W'(i));
      hit_iss1_v    = (issue2_idx_c == IDX_W'(i));
      ent_pre_d[i]  = ent_rsp_d[i];
      spec_pre_d[i] = spec_rsp_d[i];
      if (issue_accept_c && hit_iss0_v) begin
        ent_pre_d[i].issued         = 1'b1;
        ent_pre_d[i].fwd_mask       = fwd_mask_c;
        ent_pre_d[i].data           = l0_direct0_c ? l0_ext0_c : fwd_data_c;
        ent_pre_d[i].fwd_src_lane   = fwd_src_lane_c;
        spec_pre_d[i].spec_bypassed = spec_en_i && older_addr_unknown_c;
        ent_pre_d[i].serial         = issue_atomic_c || issue_device_c;
        if (l0_direct0_c) begin
          ent_pre_d[i].done       = 1'b1;
          ent_pre_d[i].resp_fault = 1'b0;
          ent_pre_d[i].resp_cause = '0;
          ent_pre_d[i].resp_tval  = '0;
        end
      end else if (fast_sq_fwd_ooo_c && hit_iss0_v) begin
        ent_pre_d[i].issued     = 1'b1;
        ent_pre_d[i].done       = 1'b1;
        ent_pre_d[i].fwd_mask   = fwd_mask_c;
        ent_pre_d[i].resp_fault = 1'b0;
        ent_pre_d[i].resp_cause = '0;
        ent_pre_d[i].resp_tval  = '0;
        ent_pre_d[i].data       = fast_sq_data_c;
      end else if (fast_sq_fwd_c && (i == 0)) begin
        ent_pre_d[i].issued     = 1'b1;
        ent_pre_d[i].done       = 1'b1;
        ent_pre_d[i].fwd_mask   = fwd_mask_c;
        ent_pre_d[i].resp_fault = 1'b0;
        ent_pre_d[i].resp_cause = '0;
        ent_pre_d[i].resp_tval  = '0;
        ent_pre_d[i].data       = fast_sq_data_c;
      end
      if (issue2_accept_c && hit_iss1_v) begin
        ent_pre_d[i].issued         = 1'b1;
        ent_pre_d[i].fwd_mask       = fwd2_mask_c;
        ent_pre_d[i].data           = l0_direct1_c ? l0_ext1_c : fwd2_data_c;
        ent_pre_d[i].fwd_src_lane   = fwd2_src_lane_c;
        spec_pre_d[i].spec_bypassed = spec_en_i && older2_addr_unknown_c;
        ent_pre_d[i].serial         = 1'b0;
        if (l0_direct1_c) begin
          ent_pre_d[i].done       = 1'b1;
          ent_pre_d[i].resp_fault = 1'b0;
          ent_pre_d[i].resp_cause = '0;
          ent_pre_d[i].resp_tval  = '0;
        end
      end else if (fast_sq_fwd2_ooo_c && hit_iss1_v) begin
        ent_pre_d[i].issued     = 1'b1;
        ent_pre_d[i].done       = 1'b1;
        ent_pre_d[i].fwd_mask   = fwd2_mask_c;
        ent_pre_d[i].resp_fault = 1'b0;
        ent_pre_d[i].resp_cause = '0;
        ent_pre_d[i].resp_tval  = '0;
        ent_pre_d[i].data       = fast_sq_data2_c;
      end
    end
  end

  // Registered-completion bypass candidate selection (reads ONLY `ent_rsp_d`,
  // independent of `result*_ready_i`, `l0_direct*`, and `fast_sq_fwd*`).
  always_comb begin
    logic [ENTRIES-1:0] byp0_m, byp1_m;
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      logic older_unk_v;
      older_unk_v = (i == 0) ? head_older_addr_unknown_c :
                    ((i == 1) ? head1_older_addr_unknown_c : 1'b1);
      byp0_m[i]   = ooo_wb_en_i && !flush_valid_i && !pflush_valid_i &&
                    (CNT_W'(i) < count_q) && ent_rsp_d[i].done &&
                    !ent_rsp_d[i].result_sent && !spec_rsp_d[i].replay_pending &&
                    !violation_c[i] && !(spec_rsp_d[i].spec_bypassed && older_unk_v) &&
                    ((i == 0) || (!ent_rsp_d[i].resp_fault && !ent_rsp_d[i].serial));
    end
    lq_pick_first(byp0_m, ooo_byp0_v, ooo_byp0_idx);
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      byp1_m[i] = dual_lq_en_i && ooo_byp0_v && byp0_m[i] && (IDX_W'(i) != ooo_byp0_idx);
    end
    lq_pick_first(byp1_m, ooo_byp1_v, ooo_byp1_idx);
  end

  assign res0_bypass_v = rsp_bypass_en_i && ooo_wb_en_i && !flush_valid_i && !pflush_valid_i &&
                         !result_valid_q && ooo_byp0_v;
  assign res1_bypass_v = dual_lq_en_i && rsp_bypass_en_i && ooo_wb_en_i &&
                         !flush_valid_i && !pflush_valid_i &&
                         !result_valid_q && !result2_valid_q && ooo_byp1_v;

  // Ready-qualified slot commit selection (feeds only registered next-state;
  // locks onto res0_bypass_v / res1_bypass_v whenever bypass is active).
  always_comb begin
    logic [ENTRIES-1:0] sel0_cand_m, sel1_cand_m;
    logic               pick0_v, pick1_v;
    logic [IDX_W-1:0]   pick0_idx, pick1_idx;
    logic               port0_free_v, port1_free_v;
    port0_free_v = ooo_wb_en_i && !flush_valid_i && !pflush_valid_i &&
                   (!result_valid_q || result_ready_i);
    port1_free_v = dual_lq_en_i && ooo_wb_en_i && !flush_valid_i && !pflush_valid_i &&
                   (!result2_valid_q || result2_ready_i);
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      logic older_unk_v;
      older_unk_v = (i == 0) ? head_older_addr_unknown_c :
                    ((i == 1) ? head1_older_addr_unknown_c : 1'b1);
      ooo_elig_c[i] = (CNT_W'(i) < count_q) && ent_pre_d[i].done &&
                      !ent_pre_d[i].result_sent && !spec_pre_d[i].replay_pending &&
                      !violation_c[i] && !(spec_pre_d[i].spec_bypassed && older_unk_v) &&
                      ((i == 0) || (!ent_pre_d[i].resp_fault && !ent_pre_d[i].serial));
      sel0_cand_m[i] = port0_free_v && !res0_bypass_v && ooo_elig_c[i] &&
                       (!res1_bypass_v || (IDX_W'(i) != ooo_byp1_idx));
    end
    lq_pick_first(sel0_cand_m, pick0_v, pick0_idx);
    if (res0_bypass_v) begin
      ooo_sel0_v   = 1'b1;
      ooo_sel0_idx = ooo_byp0_idx;
    end else begin
      ooo_sel0_v   = pick0_v;
      ooo_sel0_idx = pick0_idx;
    end
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      sel1_cand_m[i] = port1_free_v && !res1_bypass_v && ooo_elig_c[i] &&
                       (!ooo_sel0_v || (IDX_W'(i) != ooo_sel0_idx));
    end
    lq_pick_first(sel1_cand_m, pick1_v, pick1_idx);
    if (res1_bypass_v) begin
      ooo_sel1_v   = 1'b1;
      ooo_sel1_idx = ooo_byp1_idx;
    end else begin
      ooo_sel1_v   = pick1_v;
      ooo_sel1_idx = pick1_idx;
    end
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      ent_post_d[i] = ent_pre_d[i];
      if ((ooo_sel0_v && (ooo_sel0_idx == IDX_W'(i))) ||
          (ooo_sel1_v && (ooo_sel1_idx == IDX_W'(i)))) begin
        ent_post_d[i].result_sent = 1'b1;
      end
    end
  end

  assign pop0_eff_c = ooo_wb_en_i
                    ? ((count_q != '0) && !flush_valid_i && !pflush_valid_i &&
                       ent_post_d[0].done && ent_post_d[0].result_sent &&
                       !spec_pre_d[0].replay_pending && !violation_c[0] &&
                       !(spec_pre_d[0].spec_bypassed && head_older_addr_unknown_c))
                    : handoff0_c;
  assign pop1_eff_c = ooo_wb_en_i
                    ? (dual_lq_en_i && pop0_eff_c && (count_q >= CNT_W'(2)) &&
                       ent_post_d[1].done && ent_post_d[1].result_sent &&
                       !spec_pre_d[1].replay_pending && !violation_c[1] &&
                       !(spec_pre_d[1].spec_bypassed && head1_older_addr_unknown_c))
                    : handoff1_c;
  assign res0_fire_c = ooo_wb_en_i ? ooo_sel0_v : handoff0_c;
  assign res1_fire_c = ooo_wb_en_i ? ooo_sel1_v : handoff1_c;
  assign res0_next_c = ooo_wb_en_i ? ent_pre_d[ooo_sel0_idx] : ent_pre_d[0];
  assign res1_next_c = ooo_wb_en_i ? ent_pre_d[ooo_sel1_idx] : ent_pre_d[1];

  // ------------------------------------------------ unified Banyan compactor
  // Precompute new allocation payloads once outside slot muxes.
  entry_t alloc_ent_c, alloc2_ent_c;
  always_comb begin
    alloc_ent_c              = '0;
    alloc_ent_c.id           = alloc_id_i;
    alloc_ent_c.base         = alloc_base_i;
    alloc_ent_c.imm          = alloc_imm_i;
    alloc_ent_c.ea           = alloc_base_i + alloc_imm_i;
    alloc_ent_c.size         = alloc_size_i;
    alloc_ent_c.signed_      = alloc_signed_i;
    alloc_ent_c.is_dev       = mosaic_uop_pkg::is_device_addr(alloc_ent_c.ea);
    alloc_ent_c.is_cacheable = mosaic_cfg_pkg::mosaic_pa_cacheable(alloc_ent_c.ea);
    alloc_ent_c.dst_tag      = alloc_dst_tag_i;
    alloc_ent_c.dst_gen      = alloc_dst_gen_i;
    alloc_ent_c.dst_x0       = alloc_dst_x0_i;

    alloc2_ent_c              = '0;
    alloc2_ent_c.id           = alloc2_id_i;
    alloc2_ent_c.base         = alloc2_base_i;
    alloc2_ent_c.imm          = alloc2_imm_i;
    alloc2_ent_c.ea           = alloc2_base_i + alloc2_imm_i;
    alloc2_ent_c.size         = alloc2_size_i;
    alloc2_ent_c.signed_      = alloc2_signed_i;
    alloc2_ent_c.is_dev       = mosaic_uop_pkg::is_device_addr(alloc2_ent_c.ea);
    alloc2_ent_c.is_cacheable = mosaic_cfg_pkg::mosaic_pa_cacheable(alloc2_ent_c.ea);
    alloc2_ent_c.dst_tag      = alloc2_dst_tag_i;
    alloc2_ent_c.dst_gen      = alloc2_dst_gen_i;
    alloc2_ent_c.dst_x0       = alloc2_dst_x0_i;
  end

  assign alloc_ready_o  = count_q < CNT_W'(ENTRIES) && !flush_valid_i && !pflush_valid_i;
  assign alloc2_ready_o = dual_lq_en_i && (count_q < CNT_W'(ENTRIES - 1)) && !flush_valid_i && !pflush_valid_i;

  always_comb begin
    logic [ENTRIES-1:0] keep_m, cur_v, nxt_v;
    logic [IDX_W-1:0]   cur_sh [0:ENTRIES-1];
    logic [IDX_W-1:0]   nxt_sh [0:ENTRIES-1];
    entry_t             cur_ent [0:ENTRIES-1];
    entry_t             nxt_ent [0:ENTRIES-1];
    spec_ctrl_t         cur_spec [0:ENTRIES-1];
    spec_ctrl_t         nxt_spec [0:ENTRIES-1];
    logic [CNT_W-1:0]   kept_cnt_v, cnt_after_a1_v;
    logic               a1_fire_v, a2_fire_v;

    for (int unsigned i = 0; i < ENTRIES; i++) begin
      logic res_v;
      res_v = (CNT_W'(i) < count_q);
      if (flush_valid_i) begin
        keep_m[i] = 1'b0;
      end else if (pflush_valid_i) begin
        keep_m[i] = res_v && !(lq_dist_c[i] >= pflush_keep_i);
      end else begin
        keep_m[i] = res_v && !(pop0_eff_c && (i == 0)) && !(pop0_eff_c && pop1_eff_c && (i == 1));
      end
      cur_v[i]    = keep_m[i];
      cur_ent[i]  = ent_post_d[i];
      cur_spec[i] = spec_pre_d[i];
    end

    // Parallel prefix drop counts (balanced O(log2 ENTRIES) depth).
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      logic [ENTRIES-1:0] drop_before_m;
      drop_before_m = '0;
      for (int unsigned m = 0; m < i; m++) begin
        drop_before_m[m] = !keep_m[m];
      end
      cur_sh[i] = keep_m[i] ? lq_popcount_idx(drop_before_m) : {IDX_W{1'b0}};
    end
    kept_cnt_v = lq_popcount(keep_m);

    // LSB-first log2(ENTRIES)-stage collision-free Banyan compaction network.
    for (int unsigned s = 0; s < IDX_W; s++) begin
      int unsigned stride;
      stride = 1 << s;
      for (int unsigned p = 0; p < ENTRIES; p++) begin
        logic take_right_v;
        if ((p + stride) < ENTRIES) begin
          take_right_v = cur_v[p + stride] && cur_sh[p + stride][0];
        end else begin
          take_right_v = 1'b0;
        end
        if (take_right_v && ((p + stride) < ENTRIES)) begin
          nxt_v[p]    = 1'b1;
          nxt_sh[p]   = cur_sh[p + stride] >> 1;
          nxt_ent[p]  = cur_ent[p + stride];
          nxt_spec[p] = cur_spec[p + stride];
        end else begin
          nxt_v[p]    = cur_v[p] && !cur_sh[p][0];
          nxt_sh[p]   = cur_sh[p] >> 1;
          nxt_ent[p]  = cur_ent[p];
          nxt_spec[p] = cur_spec[p];
        end
      end
      cur_v = nxt_v;
      for (int unsigned p = 0; p < ENTRIES; p++) begin
        cur_sh[p]   = nxt_sh[p];
        cur_ent[p]  = nxt_ent[p];
        cur_spec[p] = nxt_spec[p];
      end
    end

    a1_fire_v      = alloc_valid_i && alloc_ready_o;
    a2_fire_v      = dual_lq_en_i && alloc2_valid_i && alloc2_ready_o;
    cnt_after_a1_v = kept_cnt_v + CNT_W'(a1_fire_v);
    count_d        = flush_valid_i ? {CNT_W{1'b0}} : (cnt_after_a1_v + CNT_W'(a2_fire_v));

    for (int unsigned p = 0; p < ENTRIES; p++) begin
      if (a1_fire_v && (kept_cnt_v == CNT_W'(p))) begin
        ent_d[p]  = alloc_ent_c;
        spec_d[p] = '0;
      end else if (a2_fire_v && (cnt_after_a1_v == CNT_W'(p))) begin
        ent_d[p]  = alloc2_ent_c;
        spec_d[p] = '0;
      end else begin
        ent_d[p]  = cur_ent[p];
        spec_d[p] = cur_v[p] ? cur_spec[p] : '0;
      end
    end
  end

  // ------------------------------------------------ sequential state
  // Bulk entry payload array sits in a clock-only unreset always_ff block
  // (guarded by reset-clean `count_q`), eliminating thousands of reset muxes.
  always_ff @(posedge clk) begin : ff_ent_storage
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      ent_q[i] <= ent_d[i];
    end
  end

  always_ff @(posedge clk) begin : ff_ctrl_and_counters
    if (rst) begin
      count_q <= '0;
      for (int unsigned i = 0; i < ENTRIES; i++) spec_q[i] <= '0;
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
      for (int unsigned i = 0; i < ENTRIES; i++) spec_q[i] <= spec_d[i];
      if (flush_valid_i) begin
        result_valid_q  <= 1'b0;
        result2_valid_q <= 1'b0;
        offer_q         <= 1'b0;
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
          result_q.data     <= res0_next_c.data;
          result_q.cause    <= res0_next_c.resp_cause;
          result_q.tval     <= res0_next_c.resp_tval;
          result_q.fault    <= res0_next_c.resp_fault;
          result_q.fwd_mask <= res0_next_c.fwd_mask;
          result_valid_q    <= 1'b1;
        end
        if (res1_fire_c && !(res1_bypass_v && result2_ready_i)) begin
          result2_q.id       <= res1_next_c.id;
          result2_q.dst_tag  <= res1_next_c.dst_tag;
          result2_q.dst_gen  <= res1_next_c.dst_gen;
          result2_q.dst_x0   <= res1_next_c.dst_x0;
          result2_q.data     <= res1_next_c.data;
          result2_q.cause    <= res1_next_c.resp_cause;
          result2_q.tval     <= res1_next_c.resp_tval;
          result2_q.fault    <= res1_next_c.resp_fault;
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
          c0_ok_v  = complete_c && !(spec_q[rsp_idx_c].replay_pending || violation_c[rsp_idx_c]);
          c1_ok_v  = complete2_c && !(spec_q[rsp2_idx_c].replay_pending || violation_c[rsp2_idx_c]);
          c0_fwd_v = (c0_ok_v && !rsp_i.fault) ? 32'(fwd_bytes_c) : 32'd0;
          c0_mem_v = (c0_ok_v && !rsp_i.fault) ? 32'(mem_bytes_c) : 32'd0;
          c1_fwd_v = (c1_ok_v && !rsp2_i.fault) ? 32'(fwd2_bytes_c) : 32'd0;
          c1_mem_v = (c1_ok_v && !rsp2_i.fault) ? 32'(mem2_bytes_c) : 32'd0;
          if (c0_ok_v && rsp_i.fault) begin
            o_fault_ctr        <= o_fault_ctr + 32'd1;
            o_last_fault_cause <= rsp_i.cause;
            o_last_fault_tval  <= rsp_i.tval;
          end else if (c1_ok_v && rsp2_i.fault) begin
            o_fault_ctr        <= o_fault_ctr + 32'd1;
            o_last_fault_cause <= rsp2_i.cause;
            o_last_fault_tval  <= rsp2_i.tval;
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

  // Narrow result-only extraction avoids muxing unused entry_t fields (base/imm/ea/fwd_src).
  result_t byp0_res_c, byp1_res_c;
  always_comb begin
    byp0_res_c.id       = ent_rsp_d[ooo_byp0_idx].id;
    byp0_res_c.dst_tag  = ent_rsp_d[ooo_byp0_idx].dst_tag;
    byp0_res_c.dst_gen  = ent_rsp_d[ooo_byp0_idx].dst_gen;
    byp0_res_c.dst_x0   = ent_rsp_d[ooo_byp0_idx].dst_x0;
    byp0_res_c.data     = ent_rsp_d[ooo_byp0_idx].data;
    byp0_res_c.cause    = ent_rsp_d[ooo_byp0_idx].resp_cause;
    byp0_res_c.tval     = ent_rsp_d[ooo_byp0_idx].resp_tval;
    byp0_res_c.fault    = ent_rsp_d[ooo_byp0_idx].resp_fault;
    byp0_res_c.fwd_mask = ent_rsp_d[ooo_byp0_idx].fwd_mask;

    byp1_res_c.id       = ent_rsp_d[ooo_byp1_idx].id;
    byp1_res_c.dst_tag  = ent_rsp_d[ooo_byp1_idx].dst_tag;
    byp1_res_c.dst_gen  = ent_rsp_d[ooo_byp1_idx].dst_gen;
    byp1_res_c.dst_x0   = ent_rsp_d[ooo_byp1_idx].dst_x0;
    byp1_res_c.data     = ent_rsp_d[ooo_byp1_idx].data;
    byp1_res_c.cause    = ent_rsp_d[ooo_byp1_idx].resp_cause;
    byp1_res_c.tval     = ent_rsp_d[ooo_byp1_idx].resp_tval;
    byp1_res_c.fault    = ent_rsp_d[ooo_byp1_idx].resp_fault;
    byp1_res_c.fwd_mask = ent_rsp_d[ooo_byp1_idx].fwd_mask;
  end

  assign result_valid_o     = result_valid_q || res0_bypass_v;
  assign result_id_o        = res0_bypass_v ? byp0_res_c.id       : result_q.id;
  assign result_dst_tag_o   = res0_bypass_v ? byp0_res_c.dst_tag  : result_q.dst_tag;
  assign result_dst_gen_o   = res0_bypass_v ? byp0_res_c.dst_gen  : result_q.dst_gen;
  assign result_dst_x0_o    = res0_bypass_v ? byp0_res_c.dst_x0   : result_q.dst_x0;
  assign result_data_o      = res0_bypass_v ? byp0_res_c.data     : result_q.data;
  assign result_cause_o     = res0_bypass_v ? byp0_res_c.cause    : result_q.cause;
  assign result_tval_o      = res0_bypass_v ? byp0_res_c.tval     : result_q.tval;
  assign result_fault_o     = res0_bypass_v ? byp0_res_c.fault    : result_q.fault;
  assign result_fwd_mask_o  = res0_bypass_v ? byp0_res_c.fwd_mask : result_q.fwd_mask;
  assign result2_valid_o    = result2_valid_q || res1_bypass_v;
  assign result2_id_o       = res1_bypass_v ? byp1_res_c.id       : result2_q.id;
  assign result2_dst_tag_o  = res1_bypass_v ? byp1_res_c.dst_tag  : result2_q.dst_tag;
  assign result2_dst_gen_o  = res1_bypass_v ? byp1_res_c.dst_gen  : result2_q.dst_gen;
  assign result2_dst_x0_o   = res1_bypass_v ? byp1_res_c.dst_x0   : result2_q.dst_x0;
  assign result2_data_o     = res1_bypass_v ? byp1_res_c.data     : result2_q.data;
  assign result2_cause_o    = res1_bypass_v ? byp1_res_c.cause    : result2_q.cause;
  assign result2_tval_o     = res1_bypass_v ? byp1_res_c.tval     : result2_q.tval;
  assign result2_fault_o    = res1_bypass_v ? byp1_res_c.fault    : result2_q.fault;
  assign result2_fwd_mask_o = res1_bypass_v ? byp1_res_c.fwd_mask : result2_q.fwd_mask;
  assign o_count            = count_q;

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
