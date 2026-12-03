// Ordered load queue with issue-time forwarding snapshots and tagged completion.
// Wave 20B: Zero-shift stationary circular ring (`head_q`, `tail_q`, `count_q`,
// `slot_valid_q`), slimmed ~200b partitioned storage (single `ea`, shared
// oldest-fault register, compact 16b `fwd_src`), direct consumption of SQ's
// pre-computed `ea` (zero 64b SQ adders inside LQ), OI-4 pre-gated 2-port
// newly-resolved-store late-alias snoop CAM, and parallel `lq_pick_first2`
// dual-slot issue & OOO-WB arbiters.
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
    localparam int unsigned BYTES = XLEN >> 3,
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
    /* verilator lint_off UNUSEDSIGNAL */
    input logic [SQ_ENTRIES*SQ_ENTRY_W-1:0] sq_entry_pay_i,
    /* verilator lint_on UNUSEDSIGNAL */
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
    // Wave 12E-1: Zero-bubble registered-response bypass
    input  logic                   rsp_bypass_en_i = 1'b0
);
  generate
    if (ENTRIES < 2 || SQ_ENTRIES < 2) begin : g_bad_entries
      mosaic_load_queue_contract_violation u_entries();
    end
  endgenerate

  localparam bit          POW2_ENTRIES = ((ENTRIES & (ENTRIES - 1)) == 0);
  localparam int unsigned DBL_ENTRIES  = 2 * ENTRIES;
  localparam int unsigned DW_W         = XLEN - 3;
  localparam int unsigned HALF_DW_W    = DW_W - 1;
  localparam int unsigned AGE_TAG_W    = (ROB_INDEX_W > ROB_GEN_W) ? ROB_INDEX_W : ROB_GEN_W;
  localparam int unsigned LANE_SRC_W   = AGE_TAG_W + UOP_INDEX_W;

  // Compact muxed per-byte forwarding-source age vector (`8 x 9b = 72b` on 64-ROB,
  // `8 x 10b = 80b` on 128-ROB; replaces 8x16b = 128b per-lane bloat while keeping
  // 100% byte-exact non-transitive `rob_gen` and `rob_index` snapshot semantics).
  typedef logic [BYTES*LANE_SRC_W-1:0] fwd_src_t;

  // Partition 1: Alloc-only static descriptor (~102b/slot, written ONLY on alloc!).
  typedef struct packed {
    mosaic_uop_pkg::uop_id_t id;
    logic [XLEN-1:0]         ea;
    logic [2:0]              size;
    logic                    signed_;
    logic                    is_dev;
    logic                    is_cacheable;
    logic [TAG_W-1:0]        dst_tag;
    logic [IGEN_W-1:0]       dst_gen;
    logic                    dst_x0;
  } alloc_desc_t;

  // Observation slice rotated for `o_entry_pay` (~85b/slot).
  typedef struct packed {
    mosaic_uop_pkg::uop_id_t id;
    logic [XLEN-1:0]         ea;
    logic                    signed_;
    logic [2:0]              size;
  } obs_slice_t;

  // Partition 2: Dynamic data & mask payload (~77b/slot, written on alloc/issue/rsp).
  typedef struct packed {
    logic [XLEN-1:0]  data;
    logic [BYTES-1:0] fwd_mask;
    logic [4:0]       fault_code;
  } dyn_pay_t;

  // Partition 3: Reset-clean per-slot control & speculation state (8b/slot).
  typedef struct packed {
    logic issued;
    logic done;
    logic serial;
    logic result_sent;
    logic resp_fault;
    logic replayed;
    logic replay_pending;
    logic spec_bypassed;
  } slot_ctrl_t;

  typedef struct packed {
    mosaic_uop_pkg::uop_id_t id;
    logic [TAG_W-1:0]        dst_tag;
    logic [IGEN_W-1:0]       dst_gen;
    logic                    dst_x0, fault;
    logic [XLEN-1:0]         data, cause, tval;
    logic [BYTES-1:0]        fwd_mask;
  } result_t;

  // Stationary ring storage & pointers
  alloc_desc_t        alloc_desc_q [0:ENTRIES-1];
  dyn_pay_t           dyn_pay_q    [0:ENTRIES-1];
  fwd_src_t           fwd_src_q    [0:ENTRIES-1];
  slot_ctrl_t         ctrl_q       [0:ENTRIES-1];
  slot_ctrl_t         ctrl_rsp_d   [0:ENTRIES-1];
  slot_ctrl_t         ctrl_pre_d   [0:ENTRIES-1];
  slot_ctrl_t         ctrl_post_d  [0:ENTRIES-1];
  slot_ctrl_t         ctrl_d       [0:ENTRIES-1];
  dyn_pay_t           dyn_rsp_d    [0:ENTRIES-1];
  dyn_pay_t           dyn_pre_d    [0:ENTRIES-1];

  logic [IDX_W-1:0]   head_q, tail_q, head_d, tail_d;
  logic [CNT_W-1:0]   count_q, count_d;
  logic [ENTRIES-1:0] slot_valid_q, slot_valid_d;
  logic [IDX_W-1:0]   head0_phys_c, head1_phys_c;

  // Single shared oldest-fault register (replaces 16/32 x 128b per-slot cause/tval FFs)
  logic               lq_fault_v_q, lq_fault_v_d;
  logic [IDX_W-1:0]   lq_fault_idx_q, lq_fault_idx_d;
  logic [XLEN-1:0]    lq_fault_cause_q, lq_fault_cause_d;
  logic [XLEN-1:0]    lq_fault_tval_q, lq_fault_tval_d;

  // Event-driven newly-resolved / address-updated store tracker (SQ logical slot
  // + head-move guard; immune to multi-uop ROB-index sharing and catches both
  // `av: 0->1` fills and `av: 1->1` address updates).
  logic [SQ_ENTRIES-1:0]       prev_sq_v_q, prev_sq_v_d;
  mosaic_uop_pkg::uop_id_t     prev_sq_id0_q, prev_sq_id0_d;
  logic [SQ_ENTRIES-1:0]       prev_sq_unk_q, prev_sq_unk_d;
  logic [11:0]                 prev_sq_ahash_q [0:SQ_ENTRIES-1];

  logic               issue_found_c, issue2_found_c, rsp_found_c, rsp2_found_c;
  logic [IDX_W-1:0]   issue_phys_idx_c, issue2_phys_idx_c, rsp_phys_idx_c, rsp2_phys_idx_c;
  logic [XLEN-1:0]    issue_addr_c, issue2_addr_c;
  logic               issue_atomic_c, issue_device_c, blocked_c, older_addr_unknown_c, head_older_addr_unknown_c;
  logic               issue2_atomic_c, issue2_device_c, blocked2_c, older2_addr_unknown_c, head1_older_addr_unknown_c;
  logic [BYTES-1:0]   fwd_mask_c, missing_c, fwd2_mask_c, missing2_c;
  logic [XLEN-1:0]    fwd_data_c, fwd2_data_c;
  fwd_src_t           fwd_src0_c, fwd_src1_c;
  logic [ENTRIES-1:0] phys_raw_violation_c, phys_violation_c;
  logic [7:0]         replay_inc_c, rollback_fwd_bytes_c, rollback_mem_bytes_c;
  logic               q_valid_c, q_blocked_c, q_mismatch_c;
  logic [XLEN-1:0]    q_data_c;
  logic               issue_accept_c, issue2_accept_c, complete_c, complete2_c, handoff_c, handoff0_c, handoff1_c;
  logic               l0_direct0_c, l0_direct1_c;
  logic               res0_bypass_v, res1_bypass_v;
  logic [XLEN-1:0]    l0_merged0_c, l0_ext0_c, l0_merged1_c, l0_ext1_c;
  logic [3:0]         l0_fwd0_bytes_c, l0_mem0_bytes_c, l0_fwd1_bytes_c, l0_mem1_bytes_c;
  logic               ooo_byp0_v, ooo_byp1_v;
  logic [IDX_W-1:0]   ooo_byp0_phys_idx, ooo_byp1_phys_idx;
  logic               ooo_sel0_v, ooo_sel1_v;
  logic [IDX_W-1:0]   ooo_sel0_phys_idx, ooo_sel1_phys_idx;
  logic               pop0_eff_c, pop1_eff_c, res0_fire_c, res1_fire_c;
  logic               fast_head_complete_c, fast_head2_complete_c, fast_sq_fwd_c, fast_sq_fwd_ooo_c;
  logic               fast_sq_fwd2_ooo_c, all_bytes_fwd_c, all_bytes_fwd2_c, issue_aligned_c, issue2_aligned_c;
  logic [XLEN-1:0]    fast_sq_data_c, fast_sq_data2_c;
  logic [XLEN-1:0]    merged_c, extended_c, merged2_c, extended2_c;
  logic [BYTES-1:0]   response_mask_c, response2_mask_c;
  logic [3:0]         fwd_bytes_c, mem_bytes_c, fwd2_bytes_c, mem2_bytes_c;
  logic               result_valid_q, result2_valid_q;
  result_t            result_q, result2_q;
  logic               offer_q;

  // ------------------------------------------------------------- helpers
  function automatic logic [IDX_W-1:0] LqNextIdx(input logic [IDX_W-1:0] idx);
    begin
      if (POW2_ENTRIES) begin
        LqNextIdx = idx + IDX_W'(1);
      end else begin
        LqNextIdx = (idx == IDX_W'(ENTRIES - 1)) ? {IDX_W{1'b0}} : (idx + IDX_W'(1));
      end
    end
  endfunction

  function automatic logic [IDX_W-1:0] LqWrapSum(
      input logic [IDX_W-1:0] base_idx,
      input logic [CNT_W-1:0] delta
  );
    logic [CNT_W:0] sum_v;
    begin
      if (POW2_ENTRIES) begin
        LqWrapSum = base_idx + delta[IDX_W-1:0];
      end else begin
        sum_v     = {1'b0, CNT_W'(base_idx)} + {1'b0, delta};
        LqWrapSum = (sum_v >= (CNT_W + 1)'(ENTRIES))
                    ? IDX_W'(sum_v - (CNT_W + 1)'(ENTRIES))
                    : sum_v[IDX_W-1:0];
      end
    end
  endfunction

  function automatic logic [IDX_W-1:0] LqDistFromHead(
      input logic [IDX_W-1:0] phys_idx,
      input logic [IDX_W-1:0] h_idx
  );
    begin
      if (POW2_ENTRIES) begin
        LqDistFromHead = phys_idx - h_idx;
      end else if (phys_idx >= h_idx) begin
        LqDistFromHead = phys_idx - h_idx;
      end else begin
        LqDistFromHead = IDX_W'(CNT_W'(ENTRIES) - CNT_W'(h_idx) + CNT_W'(phys_idx));
      end
    end
  endfunction

  function automatic logic [ENTRIES-1:0] LqRotMaskByHead(
      input logic [ENTRIES-1:0] phys_m,
      input logic [IDX_W-1:0]   h_idx
  );
    logic [DBL_ENTRIES-1:0] stg_v, nxt_v;
    int unsigned step;
    begin
      step = 0;
      for (int unsigned k = 0; k < DBL_ENTRIES; k++) begin
        stg_v[k] = (k < ENTRIES) ? phys_m[k] : phys_m[k - ENTRIES];
      end
      for (int unsigned s = 0; s < IDX_W; s++) begin
        step = 1 << s;
        for (int unsigned k = 0; k < DBL_ENTRIES; k++) begin
          if (h_idx[s]) begin
            nxt_v[k] = ((k + step) < DBL_ENTRIES) ? stg_v[k + step] : 1'b0;
          end else begin
            nxt_v[k] = stg_v[k];
          end
        end
        stg_v = nxt_v;
      end
      LqRotMaskByHead = stg_v[ENTRIES-1:0];
    end
  endfunction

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

  function automatic logic [15:0] lq_access_masks(input logic [2:0] off,
                                                  input logic [2:0] sz,
                                                  input logic       at_max_dw);
    logic [15:0] shifted;
    begin
      shifted = {8'd0, size_byte_mask(sz)} << off;
      lq_access_masks = {at_max_dw ? 8'd0 : shifted[15:8], shifted[7:0]};
    end
  endfunction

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

  // Balanced O(log2 ENTRIES) priority encoders, dual-winner encoder, and popcount.
  function automatic void lq_pick_first(
      input  logic [ENTRIES-1:0] mask,
      output logic               found,
      output logic [IDX_W-1:0]   idx
  );
    localparam int unsigned N_POW2 = 1 << IDX_W;
    logic [N_POW2-1:0] lvl_v;
    logic [IDX_W-1:0]  lvl_i [0:N_POW2-1];
    int unsigned step;
    begin
      lvl_v = '0;
      step  = 0;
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

  // Single O(log2 ENTRIES) tournament tree returning BOTH lowest & second-lowest set bits.
  function automatic void lq_pick_first2(
      input  logic [ENTRIES-1:0] mask,
      output logic               found0,
      output logic [IDX_W-1:0]   idx0,
      output logic               found1,
      output logic [IDX_W-1:0]   idx1
  );
    localparam int unsigned N_POW2 = 1 << IDX_W;
    logic [N_POW2-1:0] v0, v1;
    logic [IDX_W-1:0]  i0 [0:N_POW2-1];
    logic [IDX_W-1:0]  i1 [0:N_POW2-1];
    int unsigned       step;
    logic              lv0, lv1, rv0, rv1;
    logic [IDX_W-1:0]  li0, li1, ri0, ri1;
    begin
      v0   = '0;
      v1   = '0;
      step = 0;
      lv0  = 1'b0; lv1 = 1'b0; rv0 = 1'b0; rv1 = 1'b0;
      li0  = '0;   li1 = '0;   ri0 = '0;   ri1 = '0;
      for (int unsigned k = 0; k < N_POW2; k++) begin
        if (k < ENTRIES) begin
          v0[k] = mask[k];
          i0[k] = IDX_W'(k);
        end else begin
          v0[k] = 1'b0;
          i0[k] = '0;
        end
        v1[k] = 1'b0;
        i1[k] = '0;
      end
      for (int unsigned s = 0; s < IDX_W; s++) begin
        step = 1 << s;
        for (int unsigned k = 0; k < N_POW2; k += (2 * step)) begin
          lv0 = v0[k];        li0 = i0[k];
          lv1 = v1[k];        li1 = i1[k];
          rv0 = v0[k + step]; ri0 = i0[k + step];
          rv1 = v1[k + step]; ri1 = i1[k + step];

          v0[k] = lv0 || rv0;
          i0[k] = lv0 ? li0 : ri0;
          v1[k] = lv1 || (lv0 && rv0) || (!lv0 && rv1);
          i1[k] = lv1 ? li1 : (lv0 ? ri0 : ri1);
        end
      end
      found0 = v0[0];
      idx0   = i0[0];
      found1 = v1[0];
      idx1   = i1[0];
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
    int unsigned step;
    begin
      lvl_v = '0;
      step  = 0;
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
    int unsigned step;
    begin
      step = 0;
      for (int unsigned k = 0; k < N_POW2; k++) begin
        lvl[k] = (k < ENTRIES) ? CNT_W'(bits[k]) : {CNT_W{1'b0}};
      end
      for (int unsigned s = 0; s < IDX_W; s++) begin
        step = 1 << s;
        for (int unsigned k = 0; k < N_POW2; k += (2 * step)) begin
          lvl[k] = lvl[k] + lvl[k + step];
        end
      end
      lq_popcount = lvl[0];
    end
  endfunction

  // Balanced O(log2 SQ_ENTRIES) lowest/highest-index priority encoders.
  function automatic void sq_pick_first_sq(
      input  logic [SQ_ENTRIES-1:0] mask,
      output logic                  found,
      output logic [SQ_IDX_W-1:0]   idx
  );
    localparam int unsigned N_POW2 = 1 << SQ_IDX_W;
    logic [N_POW2-1:0]   lvl_v;
    logic [SQ_IDX_W-1:0] lvl_i [0:N_POW2-1];
    int unsigned step;
    begin
      lvl_v = '0;
      step  = 0;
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

  function automatic void sq_pick_last(
      input  logic [SQ_ENTRIES-1:0] mask,
      output logic                  found,
      output logic [SQ_IDX_W-1:0]   idx
  );
    localparam int unsigned N_POW2 = 1 << SQ_IDX_W;
    logic [N_POW2-1:0]   lvl_v;
    logic [SQ_IDX_W-1:0] lvl_i [0:N_POW2-1];
    int unsigned step;
    begin
      lvl_v = '0;
      step  = 0;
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

  assign head0_phys_c = head_q;
  assign head1_phys_c = LqNextIdx(head_q);

  // --------------------------------------------------- precomputed SQ view
  // Directly consumes SQ's pre-computed `ea` at `SQ_OFF_BASE` (zero 64-bit adders!).
  logic [DW_W-1:0]        sq_dw_c        [0:SQ_ENTRIES-1];
  logic [2:0]             sq_off_c       [0:SQ_ENTRIES-1];
  logic [HALF_DW_W-1:0]   sq_even_tag_c  [0:SQ_ENTRIES-1];
  logic [HALF_DW_W-1:0]   sq_odd_tag_c   [0:SQ_ENTRIES-1];
  logic [BYTES-1:0]       sq_even_mask_c [0:SQ_ENTRIES-1];
  logic [BYTES-1:0]       sq_odd_mask_c  [0:SQ_ENTRIES-1];
  logic [15:0]            sq_raw_mask_c  [0:SQ_ENTRIES-1];
  logic [XLEN-1:0]        sq_data_c      [0:SQ_ENTRIES-1];
  logic [XLEN-1:0]        sq_lane_data_c [0:SQ_ENTRIES-1];
  logic [2:0]             sq_size_c      [0:SQ_ENTRIES-1];
  logic [SQ_ENTRIES-1:0]  sq_res_raw_c, sq_valid_c, sq_av_c, sq_dv_c, sq_is_dev_c;
  logic [ROB_INDEX_W-1:0]      sq_ridx_c      [0:SQ_ENTRIES-1];
  logic [ROB_GEN_W-1:0]        sq_gen_c       [0:SQ_ENTRIES-1];
  logic [UOP_INDEX_W-1:0]      sq_uop_c       [0:SQ_ENTRIES-1];
  logic [ROB_OCC_W-1:0]        sq_dist_c      [0:SQ_ENTRIES-1];
  mosaic_uop_pkg::uop_id_t     sq_id_c        [0:SQ_ENTRIES-1];
  logic [LANE_SRC_W-1:0]       sq_lane_src_c  [0:SQ_ENTRIES-1];
  logic [11:0]                 sq_ahash_c     [0:SQ_ENTRIES-1];

  always_comb begin : p_sq_view
    for (int unsigned j = 0; j < SQ_ENTRIES; j++) begin
      logic [XLEN-1:0]      ea_v;
      logic [DW_W-1:0]      dw_v;
      logic [HALF_DW_W-1:0] dw_hi1_v;
      logic [15:0]          raw_m_v;
      logic [BYTES-1:0]     eff_lo_v, eff_hi_v;
      ea_v              = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_BASE +: XLEN];
      dw_v              = ea_v[XLEN-1:3];
      dw_hi1_v          = dw_v[DW_W-1:1] + {{(HALF_DW_W-1){1'b0}}, 1'b1};
      sq_dw_c[j]        = dw_v;
      sq_off_c[j]       = ea_v[2:0];
      sq_ahash_c[j]     = ea_v[11:0] ^ ea_v[23:12] ^ ea_v[35:24] ^
                          ea_v[47:36] ^ {4'd0, ea_v[55:48]} ^ {4'd0, ea_v[63:56]};
      sq_data_c[j]      = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_DATA +: XLEN];
      sq_lane_data_c[j] = rotl_bytes(sq_data_c[j], ea_v[2:0]);
      sq_size_c[j]      = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_SIZE +: 3];
      sq_av_c[j]        = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_ADDR_VALID];
      sq_dv_c[j]        = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_DATA_VALID];
      sq_is_dev_c[j]    = mosaic_uop_pkg::is_device_addr(ea_v);
      sq_res_raw_c[j]   = (SQ_CNT_W'(j) < sq_count_i);
      sq_valid_c[j]     = sq_res_raw_c[j] && !sq_is_dev_c[j];
      sq_id_c[j]        = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_ID +: ID_W];
      sq_ridx_c[j]      = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_ID+UOP_INDEX_W+ROB_GEN_W +: ROB_INDEX_W];
      sq_gen_c[j]       = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_ID+UOP_INDEX_W +: ROB_GEN_W];
      sq_uop_c[j]       = sq_entry_pay_i[j*SQ_ENTRY_W+SQ_OFF_ID +: UOP_INDEX_W];
      sq_dist_c[j]      = lq_rob_dist(sq_ridx_c[j]);
      sq_lane_src_c[j]  = {use_rob_age_i ? AGE_TAG_W'(sq_ridx_c[j]) : AGE_TAG_W'(sq_gen_c[j]), sq_uop_c[j]};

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

  // Track which SQ slots were resident / unresolved in the previous cycle.
  always_comb begin : p_unk_sq_next
    prev_sq_id0_d = sq_id_c[0];
    prev_sq_v_d   = '0;
    prev_sq_unk_d = '0;
    if (!flush_valid_i) begin
      for (int unsigned j = 0; j < SQ_ENTRIES; j++) begin
        prev_sq_v_d[j]   = sq_res_raw_c[j];
        prev_sq_unk_d[j] = sq_res_raw_c[j] && !sq_av_c[j];
      end
    end
  end

  // --------------------------------------------------- precomputed LQ view
  // Zero 60-bit incrementers per LQ slot (computed only on the 2 issue ports & 2 snoop ports!).
  logic [15:0]          lq_raw_mask_c   [0:ENTRIES-1];
  logic [ROB_OCC_W-1:0] lq_dist_c       [0:ENTRIES-1];
  logic [ENTRIES-1:0]   lq_atomic_c, lq_serial_eff_c;

  always_comb begin : p_lq_view
    for (int unsigned p = 0; p < ENTRIES; p++) begin
      logic [DW_W-1:0] dw_v;
      dw_v               = alloc_desc_q[p].ea[XLEN-1:3];
      lq_raw_mask_c[p]   = lq_access_masks(alloc_desc_q[p].ea[2:0], alloc_desc_q[p].size, &dw_v);
      lq_dist_c[p]       = lq_rob_dist(alloc_desc_q[p].id.rob_index);
      lq_atomic_c[p]     = atomic_valid_i && mosaic_uop_pkg::uop_id_eq(alloc_desc_q[p].id, atomic_id_i);
      lq_serial_eff_c[p] = ctrl_q[p].serial || alloc_desc_q[p].is_dev || lq_atomic_c[p];
    end
  end

  // ------------------------------------------------ issue & response select
  // Parallel `lq_pick_first2` selects BOTH issue0 and issue1 in a single
  // O(log2 ENTRIES) tournament tree over 1-bit rotated masks.
  always_comb begin : p_issue_rsp_select
    logic [ENTRIES-1:0] phys_inflight_m, phys_uniss_raw_m, phys_ser_m, phys_rsp_m, phys_rsp2_m;
    logic [ENTRIES-1:0] log_uniss_raw_m, log_ser_m, log_uniss_m, log_rsp_m, log_rsp2_m;
    logic               older_ser_v;
    logic               iss0_v, iss1_raw_v, rsp0_v, rsp1_v;
    logic [IDX_W-1:0]   iss0_log_idx, iss1_log_idx, rsp0_log_idx, rsp1_log_idx;
    logic [IDX_W-1:0]   iss1_phys_cand;

    for (int unsigned p = 0; p < ENTRIES; p++) begin
      phys_inflight_m[p]  = slot_valid_q[p] && ctrl_q[p].issued && !ctrl_q[p].done;
      phys_uniss_raw_m[p] = slot_valid_q[p] && !ctrl_q[p].issued;
      phys_ser_m[p]       = slot_valid_q[p] && lq_serial_eff_c[p];
      phys_rsp_m[p]       = phys_inflight_m[p] &&
                            mosaic_uop_pkg::uop_id_eq(alloc_desc_q[p].id, rsp_i.id);
      phys_rsp2_m[p]      = dual_lq_en_i && rsp2_valid_i && phys_inflight_m[p] &&
                            mosaic_uop_pkg::uop_id_eq(alloc_desc_q[p].id, rsp2_i.id);
    end
    o_inflight_count = lq_popcount(phys_inflight_m);

    log_uniss_raw_m = LqRotMaskByHead(phys_uniss_raw_m, head_q);
    log_ser_m       = LqRotMaskByHead(phys_ser_m,       head_q);
    log_rsp_m       = LqRotMaskByHead(phys_rsp_m,       head_q);
    log_rsp2_m      = LqRotMaskByHead(phys_rsp2_m,      head_q);

    older_ser_v = 1'b0;
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      log_uniss_m[i] = log_uniss_raw_m[i] && !older_ser_v;
      if (log_ser_m[i]) older_ser_v = 1'b1;
    end

    lq_pick_first2(log_uniss_m, iss0_v, iss0_log_idx, iss1_raw_v, iss1_log_idx);
    issue_found_c     = iss0_v;
    issue_phys_idx_c  = LqWrapSum(head_q, CNT_W'(iss0_log_idx));
    iss1_phys_cand    = LqWrapSum(head_q, CNT_W'(iss1_log_idx));
    issue2_found_c    = dual_lq_en_i && iss0_v && iss1_raw_v && !lq_serial_eff_c[iss1_phys_cand];
    issue2_phys_idx_c = iss1_phys_cand;

    lq_pick_last(log_rsp_m,  rsp0_v, rsp0_log_idx);
    lq_pick_last(log_rsp2_m, rsp1_v, rsp1_log_idx);
    rsp_found_c     = rsp0_v;
    rsp_phys_idx_c  = LqWrapSum(head_q, CNT_W'(rsp0_log_idx));
    rsp2_found_c    = rsp1_v;
    rsp2_phys_idx_c = LqWrapSum(head_q, CNT_W'(rsp1_log_idx));
`ifdef MOSAIC_LQ_MUTANT_RESPONSE_HEAD
    rsp_phys_idx_c  = head0_phys_c;
`endif
  end

  assign issue_addr_c    = alloc_desc_q[issue_phys_idx_c].ea;
  assign issue_atomic_c  = lq_atomic_c[issue_phys_idx_c];
  assign issue_device_c  = alloc_desc_q[issue_phys_idx_c].is_dev;
  // OI-4: Clamp query outputs to 0 when no unissued load exists to suppress spurious SQ CAM toggles.
  assign sq_query_addr_o = issue_found_c ? issue_addr_c : {XLEN{1'b0}};
  assign sq_query_size_o = issue_found_c ? alloc_desc_q[issue_phys_idx_c].size : 3'd0;
  assign issue2_addr_c   = alloc_desc_q[issue2_phys_idx_c].ea;
  assign issue2_atomic_c = lq_atomic_c[issue2_phys_idx_c];
  assign issue2_device_c = alloc_desc_q[issue2_phys_idx_c].is_dev;

  // ------------------------------------------------ issue-time SQ forwarding
  always_comb begin : p_issue_stlf
    logic [SQ_ENTRIES-1:0] q_match_m, q_blk_m;
    logic [SQ_ENTRIES-1:0] unk0_m, unk1_m, unk_h0_m, unk_h1_m;
    logic [BYTES-1:0]      ov_lane0 [0:SQ_ENTRIES-1];
    logic [BYTES-1:0]      ov_lane1 [0:SQ_ENTRIES-1];
    logic [BYTES-1:0]      lane_fwd0_m, lane_miss0_m, lane_fwd1_m, lane_miss1_m;
    logic [XLEN-1:0]       lane_data0_v, lane_data1_v;
    logic [LANE_SRC_W-1:0] lane_src0_v [0:BYTES-1];
    logic [LANE_SRC_W-1:0] lane_src1_v [0:BYTES-1];
    logic [SQ_IDX_W-1:0]   q_win_idx;
    logic                  q_win_v;
    logic [XLEN-1:0]       q_addr_eff_v;
    logic [2:0]            q_size_eff_v;
    logic [DW_W-1:0]       q_dw_v, iss0_dw_v, iss1_dw_v;
    logic [HALF_DW_W-1:0]  iss0_hi1_v, iss1_hi1_v;
    logic [2:0]            iss0_off_v, iss1_off_v;
    logic [15:0]           q_raw_m_v, iss0_raw_m_v, iss1_raw_m_v;
    logic [HALF_DW_W-1:0]  iss0_ev_tag_v, iss0_od_tag_v, iss1_ev_tag_v, iss1_od_tag_v;
    logic [BYTES-1:0]      iss0_ev_m_v, iss0_od_m_v, iss1_ev_m_v, iss1_od_m_v;

    q_addr_eff_v  = sq_query_addr_o;
    q_size_eff_v  = sq_query_size_o;
    q_dw_v        = q_addr_eff_v[XLEN-1:3];
    q_raw_m_v     = lq_access_masks(q_addr_eff_v[2:0], q_size_eff_v, &q_dw_v);

    iss0_dw_v     = issue_addr_c[XLEN-1:3];
    iss0_hi1_v    = iss0_dw_v[DW_W-1:1] + {{(HALF_DW_W-1){1'b0}}, 1'b1};
    iss0_off_v    = issue_addr_c[2:0];
    iss0_raw_m_v  = lq_raw_mask_c[issue_phys_idx_c];
    iss0_ev_tag_v = iss0_dw_v[0] ? iss0_hi1_v : iss0_dw_v[DW_W-1:1];
    iss0_od_tag_v = iss0_dw_v[DW_W-1:1];
    iss0_ev_m_v   = iss0_dw_v[0] ? iss0_raw_m_v[15:8] : iss0_raw_m_v[7:0];
    iss0_od_m_v   = iss0_dw_v[0] ? iss0_raw_m_v[7:0]  : iss0_raw_m_v[15:8];

    iss1_dw_v     = issue2_addr_c[XLEN-1:3];
    iss1_hi1_v    = iss1_dw_v[DW_W-1:1] + {{(HALF_DW_W-1){1'b0}}, 1'b1};
    iss1_off_v    = issue2_addr_c[2:0];
    iss1_raw_m_v  = lq_raw_mask_c[issue2_phys_idx_c];
    iss1_ev_tag_v = iss1_dw_v[0] ? iss1_hi1_v : iss1_dw_v[DW_W-1:1];
    iss1_od_tag_v = iss1_dw_v[DW_W-1:1];
    iss1_ev_m_v   = iss1_dw_v[0] ? iss1_raw_m_v[15:8] : iss1_raw_m_v[7:0];
    iss1_od_m_v   = iss1_dw_v[0] ? iss1_raw_m_v[7:0]  : iss1_raw_m_v[15:8];

    for (int unsigned j = 0; j < SQ_ENTRIES; j++) begin
      logic             is_older, is_older2, is_older_head, is_older_head1;
      logic             elig0_v, elig1_v;
      logic [HALF_DW_W-1:0] sq_ev_g0, sq_od_g0, lq_ev_g0, lq_od_g0;
      logic [HALF_DW_W-1:0] sq_ev_g1, sq_od_g1, lq_ev_g1, lq_od_g1;
      logic [BYTES-1:0] ov0_ev_v, ov0_od_v, ov1_ev_v, ov1_od_v;
`ifdef MOSAIC_LQ_MUTANT_YOUNGER_FORWARDS
      is_older       = 1'b1;
      is_older2      = 1'b1;
      is_older_head  = 1'b1;
      is_older_head1 = 1'b1;
`else
      is_older = sq_is_older_dist(SQ_CNT_W'(j), sq_dist_c[j], sq_gen_c[j], sq_uop_c[j],
                                  lq_dist_c[issue_phys_idx_c], alloc_desc_q[issue_phys_idx_c].id.rob_gen,
                                  alloc_desc_q[issue_phys_idx_c].id.uop_index);
      is_older2 = sq_is_older_dist(SQ_CNT_W'(j), sq_dist_c[j], sq_gen_c[j], sq_uop_c[j],
                                   lq_dist_c[issue2_phys_idx_c], alloc_desc_q[issue2_phys_idx_c].id.rob_gen,
                                   alloc_desc_q[issue2_phys_idx_c].id.uop_index);
      is_older_head = sq_is_older_dist(SQ_CNT_W'(j), sq_dist_c[j], sq_gen_c[j], sq_uop_c[j],
                                       lq_dist_c[head0_phys_c], alloc_desc_q[head0_phys_c].id.rob_gen,
                                       alloc_desc_q[head0_phys_c].id.uop_index);
      is_older_head1 = sq_is_older_dist(SQ_CNT_W'(j), sq_dist_c[j], sq_gen_c[j], sq_uop_c[j],
                                        lq_dist_c[head1_phys_c], alloc_desc_q[head1_phys_c].id.rob_gen,
                                        alloc_desc_q[head1_phys_c].id.uop_index);
`endif
      q_blk_m[j]  = sq_valid_c[j] && !sq_av_c[j];
      unk0_m[j]   = q_blk_m[j] && is_older;
      unk1_m[j]   = q_blk_m[j] && is_older2;
      unk_h0_m[j] = q_blk_m[j] && is_older_head;
      unk_h1_m[j] = q_blk_m[j] && is_older_head1;

      q_match_m[j] = sq_valid_c[j] && sq_av_c[j] && sq_dv_c[j] && !sq_size_c[j][2] &&
                     (sq_dw_c[j] == q_dw_v) &&
                     ((q_raw_m_v & ~sq_raw_mask_c[j]) == 16'd0);

      // OI-4 pre-gating on STLF comparators
      elig0_v  = issue_found_c && sq_valid_c[j] && sq_av_c[j] && is_older &&
                 !issue_atomic_c && !issue_device_c;
      sq_ev_g0 = elig0_v ? sq_even_tag_c[j] : '0;
      sq_od_g0 = elig0_v ? sq_odd_tag_c[j]  : '0;
      lq_ev_g0 = elig0_v ? iss0_ev_tag_v    : '0;
      lq_od_g0 = elig0_v ? iss0_od_tag_v    : '0;
      ov0_ev_v = (sq_ev_g0 == lq_ev_g0) ? (iss0_ev_m_v & sq_even_mask_c[j]) : 8'd0;
      ov0_od_v = (sq_od_g0 == lq_od_g0) ? (iss0_od_m_v & sq_odd_mask_c[j])  : 8'd0;
      ov_lane0[j] = elig0_v ? (ov0_ev_v | ov0_od_v) : 8'd0;

      elig1_v  = dual_lq_en_i && issue2_found_c && sq_valid_c[j] && sq_av_c[j] && is_older2 &&
                 !issue2_atomic_c && !issue2_device_c;
      sq_ev_g1 = elig1_v ? sq_even_tag_c[j] : '0;
      sq_od_g1 = elig1_v ? sq_odd_tag_c[j]  : '0;
      lq_ev_g1 = elig1_v ? iss1_ev_tag_v    : '0;
      lq_od_g1 = elig1_v ? iss1_od_tag_v    : '0;
      ov1_ev_v = (sq_ev_g1 == lq_ev_g1) ? (iss1_ev_m_v & sq_even_mask_c[j]) : 8'd0;
      ov1_od_v = (sq_od_g1 == lq_od_g1) ? (iss1_od_m_v & sq_odd_mask_c[j])  : 8'd0;
      ov_lane1[j] = elig1_v ? (ov1_ev_v | ov1_od_v) : 8'd0;
    end

    q_blocked_c                = |q_blk_m;
    older_addr_unknown_c       = |unk0_m;
    older2_addr_unknown_c      = |unk1_m;
    head_older_addr_unknown_c  = |unk_h0_m;
    head1_older_addr_unknown_c = |unk_h1_m;

    sq_pick_last(q_match_m, q_win_v, q_win_idx);
    q_valid_c = q_win_v;
    q_data_c  = q_win_v ? (sq_data_c[q_win_idx] << {sq_off_c[q_win_idx], 3'b000}) : {XLEN{1'b0}};

    lane_fwd0_m  = '0;
    lane_miss0_m = '0;
    lane_data0_v = '0;
    lane_fwd1_m  = '0;
    lane_miss1_m = '0;
    lane_data1_v = '0;
    for (int unsigned b = 0; b < BYTES; b++) begin
      lane_src0_v[b] = '0;
      lane_src1_v[b] = '0;
    end

    for (int unsigned b = 0; b < BYTES; b++) begin
      logic [SQ_ENTRIES-1:0] hit0_vec, hit1_vec;
      logic                  win0_v, win1_v;
      logic [SQ_IDX_W-1:0]   win0_j, win1_j;
      for (int unsigned j = 0; j < SQ_ENTRIES; j++) begin
        hit0_vec[j] = ov_lane0[j][b];
        hit1_vec[j] = ov_lane1[j][b];
      end
      sq_pick_last(hit0_vec, win0_v, win0_j);
      if (win0_v) begin
        lane_fwd0_m[b]         = sq_dv_c[win0_j] && !sq_size_c[win0_j][2];
        lane_miss0_m[b]        = !sq_dv_c[win0_j] || sq_size_c[win0_j][2];
        lane_data0_v[b*8 +: 8] = sq_lane_data_c[win0_j][b*8 +: 8];
        lane_src0_v[b]         = sq_lane_src_c[win0_j];
      end
      sq_pick_last(hit1_vec, win1_v, win1_j);
      if (win1_v) begin
        lane_fwd1_m[b]         = sq_dv_c[win1_j] && !sq_size_c[win1_j][2];
        lane_miss1_m[b]        = !sq_dv_c[win1_j] || sq_size_c[win1_j][2];
        lane_data1_v[b*8 +: 8] = sq_lane_data_c[win1_j][b*8 +: 8];
        lane_src1_v[b]         = sq_lane_src_c[win1_j];
      end
    end

    for (int unsigned lb = 0; lb < BYTES; lb++) begin
      logic [2:0] dl0_v, dl1_v;
      dl0_v = 3'(lb) + iss0_off_v;
      dl1_v = 3'(lb) + iss1_off_v;
      fwd_src0_c[lb*LANE_SRC_W +: LANE_SRC_W] = lane_src0_v[dl0_v];
      fwd_src1_c[lb*LANE_SRC_W +: LANE_SRC_W] = lane_src1_v[dl1_v];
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
  assign blocked_c = (spec_en_i && !ctrl_q[issue_phys_idx_c].replayed)
      ? (|missing_c)
      : ((spec_en_i ? older_addr_unknown_c : sq_query_blocked_i) || (|missing_c));
  assign blocked2_c = (spec_en_i && !ctrl_q[issue2_phys_idx_c].replayed)
      ? (|missing2_c)
      : (older2_addr_unknown_c || (|missing2_c));
`endif
  assign q_mismatch_c = sq_query_valid_i != q_valid_c || sq_query_blocked_i != q_blocked_c ||
                        (q_valid_c && sq_query_data_i != q_data_c);

  // --------------------------- 2-port newly-resolved-store violation snoop CAM
  // Replaces the ENTRIES x SQ_ENTRIES x 2 combinational CAM + 128x sq_pick_last
  // trees with an OI-4 pre-gated 2-port snoop checking ONLY stores whose
  // `addr_valid` transitioned 0 -> 1 on the last clock edge (at most 2 fills).
  always_comb begin : p_late_alias_snoop
    logic                  sq_head_moved_v;
    logic [SQ_ENTRIES-1:0] sq_newly_res_m;
    logic                  snp_v    [0:1];
    logic [SQ_IDX_W-1:0]   snp_j    [0:1];
    logic                  snp1_raw_v;
    logic [DW_W-1:0]       snp_dw   [0:1];
    logic [DW_W-1:0]       snp_dw_p1[0:1];
    logic [DW_W-1:0]       snp_dw_m1[0:1];
    logic [15:0]           snp_rm   [0:1];
    logic [ROB_OCC_W-1:0]  snp_dist [0:1];
    logic [ROB_GEN_W-1:0]  snp_gen  [0:1];
    logic [UOP_INDEX_W-1:0]snp_uop  [0:1];
    logic [ENTRIES-1:0]    log_raw_viol_m;
    logic                  viol_found_v;
    logic [IDX_W-1:0]      viol_log_idx_v, viol_phys_idx_v;

    sq_head_moved_v = prev_sq_v_q[0] &&
                      (!sq_res_raw_c[0] || !mosaic_uop_pkg::uop_id_eq(prev_sq_id0_q, sq_id_c[0]));
    for (int unsigned j = 0; j < SQ_ENTRIES; j++) begin
      logic        was_v_j, was_unk_j;
      logic [11:0] prev_ah_j;
      was_v_j           = sq_head_moved_v ? (((j + 1) < SQ_ENTRIES) ? prev_sq_v_q[j + 1]     : 1'b0)
                                          : prev_sq_v_q[j];
      was_unk_j         = sq_head_moved_v ? (((j + 1) < SQ_ENTRIES) ? prev_sq_unk_q[j + 1]   : 1'b0)
                                          : prev_sq_unk_q[j];
      prev_ah_j         = sq_head_moved_v ? (((j + 1) < SQ_ENTRIES) ? prev_sq_ahash_q[j + 1] : 12'd0)
                                          : prev_sq_ahash_q[j];
      sq_newly_res_m[j] = sq_valid_c[j] && sq_av_c[j] && was_v_j &&
                          (was_unk_j || (sq_ahash_c[j] != prev_ah_j));
    end
    sq_pick_first_sq(sq_newly_res_m, snp_v[0],   snp_j[0]);
    sq_pick_last    (sq_newly_res_m, snp1_raw_v, snp_j[1]);
    snp_v[1] = snp_v[0] && snp1_raw_v && (snp_j[1] != snp_j[0]);

    for (int unsigned k = 0; k < 2; k++) begin
      snp_dw[k]    = sq_dw_c[snp_j[k]];
      snp_dw_p1[k] = sq_dw_c[snp_j[k]] + {{(DW_W-1){1'b0}}, 1'b1};
      snp_dw_m1[k] = sq_dw_c[snp_j[k]] - {{(DW_W-1){1'b0}}, 1'b1};
      snp_rm[k]    = sq_raw_mask_c[snp_j[k]];
      snp_dist[k]  = sq_dist_c[snp_j[k]];
      snp_gen[k]   = sq_gen_c[snp_j[k]];
      snp_uop[k]   = sq_uop_c[snp_j[k]];
    end

    phys_raw_violation_c = '0;
    phys_violation_c     = '0;
    violation_valid_o    = 1'b0;
    violation_id_o       = '0;
    replay_inc_c         = '0;
    rollback_fwd_bytes_c = '0;
    rollback_mem_bytes_c = '0;

    for (int unsigned p = 0; p < ENTRIES; p++) begin
      logic                 can_viol_v;
      logic [BYTES-1:0]     fwd_m_v;
      logic [DW_W-1:0]      l_dw_v;
      logic [15:0]          l_rm_v;
      logic                 slot_viol_v;

      can_viol_v  = slot_valid_q[p] && ctrl_q[p].issued && ctrl_q[p].spec_bypassed &&
                    !ctrl_q[p].replay_pending && !ctrl_q[p].serial &&
                    !flush_valid_i && !pflush_valid_i;
      fwd_m_v     = dyn_pay_q[p].fwd_mask;
      l_dw_v      = alloc_desc_q[p].ea[XLEN-1:3];
      l_rm_v      = lq_raw_mask_c[p];
      slot_viol_v = 1'b0;

      for (int unsigned k = 0; k < 2; k++) begin
        logic             is_older_st_v, sq_ok_v;
        logic [DW_W-1:0]  l_dw_g, s_dw0_g, s_dwp1_g, s_dwm1_g;
        logic             eq_same_v, eq_p1_v, eq_m1_v;
        logic [BYTES-1:0] ov_lo_v, ov_hi_v, ov_load_m_v;

        is_older_st_v = sq_is_older_dist(SQ_CNT_W'(snp_j[k]), snp_dist[k], snp_gen[k], snp_uop[k],
                                         lq_dist_c[p], alloc_desc_q[p].id.rob_gen,
                                         alloc_desc_q[p].id.uop_index);
        sq_ok_v  = can_viol_v && snp_v[k] && is_older_st_v;
        l_dw_g   = sq_ok_v ? l_dw_v       : '0;
        s_dw0_g  = sq_ok_v ? snp_dw[k]    : '0;
        s_dwp1_g = sq_ok_v ? snp_dw_p1[k] : '0;
        s_dwm1_g = sq_ok_v ? snp_dw_m1[k] : '0;

        eq_same_v = sq_ok_v && (l_dw_g == s_dw0_g);
        eq_p1_v   = sq_ok_v && (|snp_rm[k][15:8]) && (!(&snp_dw[k])) && (l_dw_g == s_dwp1_g);
        eq_m1_v   = sq_ok_v && (|l_rm_v[15:8])    && (|snp_dw[k])    && (l_dw_g == s_dwm1_g);

        ov_lo_v    = (eq_same_v ? (l_rm_v[7:0]  & snp_rm[k][7:0])  : 8'd0) |
                     (eq_p1_v   ? (l_rm_v[7:0]  & snp_rm[k][15:8]) : 8'd0);
        ov_hi_v    = (eq_same_v ? (l_rm_v[15:8] & snp_rm[k][15:8]) : 8'd0) |
                     (eq_m1_v   ? (l_rm_v[15:8] & snp_rm[k][7:0])  : 8'd0);
`ifdef MOSAIC_LQ_MUTANT_ALWAYS_REPLAY_LATE
        ov_load_m_v = sq_ok_v ? size_byte_mask(alloc_desc_q[p].size) : 8'd0;
`elsif MOSAIC_LQ_MUTANT_ALIAS_BYTE0_ONLY
        ov_load_m_v = 8'({ov_hi_v, ov_lo_v} >> alloc_desc_q[p].ea[2:0]) & 8'h01;
`else
        ov_load_m_v = 8'({ov_hi_v, ov_lo_v} >> alloc_desc_q[p].ea[2:0]);
`endif
        for (int unsigned lb = 0; lb < BYTES; lb++) begin
          logic [LANE_SRC_W-1:0] snap_tag_v;
          logic [ROB_OCC_W-1:0]  snap_dist_v;
          logic                  snap_older_b;
          snap_tag_v  = fwd_src_q[p][lb*LANE_SRC_W +: LANE_SRC_W];
          snap_dist_v = lq_rob_dist(snap_tag_v[UOP_INDEX_W +: ROB_INDEX_W]);
          if (use_rob_age_i) begin
            snap_older_b = {snap_dist_v, snap_tag_v[UOP_INDEX_W-1:0]} < {snp_dist[k], snp_uop[k]};
          end else begin
            snap_older_b = older(snap_tag_v[UOP_INDEX_W +: ROB_GEN_W], snp_gen[k],
                                 snap_tag_v[UOP_INDEX_W-1:0], snp_uop[k]);
          end
          if (ov_load_m_v[lb] && (!fwd_m_v[lb] || snap_older_b)) begin
            slot_viol_v = 1'b1;
          end
        end
      end
      phys_raw_violation_c[p] = slot_viol_v;
`ifdef MOSAIC_LQ_MUTANT_NO_LATE_ALIAS_REPLAY
      phys_raw_violation_c[p] = 1'b0;
`endif
    end

    log_raw_viol_m = LqRotMaskByHead(phys_raw_violation_c, head_q);
    lq_pick_first(log_raw_viol_m, viol_found_v, viol_log_idx_v);
    viol_phys_idx_v   = LqWrapSum(head_q, CNT_W'(viol_log_idx_v));
    violation_valid_o = viol_found_v;
    violation_id_o    = viol_found_v ? alloc_desc_q[viol_phys_idx_v].id : '0;

    for (int unsigned p = 0; p < ENTRIES; p++) begin
      logic [BYTES-1:0] sz_m_v;
      logic [IDX_W-1:0] p_age_v;
      sz_m_v  = size_byte_mask(alloc_desc_q[p].size);
      p_age_v = LqDistFromHead(IDX_W'(p), head_q);
      if (phys_raw_violation_c[p]) begin
        phys_violation_c[p] = 1'b1;
      end else if (viol_found_v && (p_age_v > viol_log_idx_v) &&
                   slot_valid_q[p] && ctrl_q[p].issued &&
                   !ctrl_q[p].replay_pending && !ctrl_q[p].serial &&
                   !flush_valid_i && !pflush_valid_i) begin
`ifndef MOSAIC_LQ_MUTANT_REPLAY_LOAD_ONLY
        phys_violation_c[p] = 1'b1;
`endif
      end
      if (phys_violation_c[p] && ctrl_q[p].done && !ctrl_q[p].resp_fault) begin
        rollback_fwd_bytes_c = rollback_fwd_bytes_c + 8'(popcount8(sz_m_v &  dyn_pay_q[p].fwd_mask));
        rollback_mem_bytes_c = rollback_mem_bytes_c + 8'(popcount8(sz_m_v & ~dyn_pay_q[p].fwd_mask));
      end
    end
    replay_inc_c = 8'(lq_popcount(phys_violation_c));
  end

  // ------------------------------------------------ fast SQ forward checks
  // Note: `!ctrl_q[...].issued` already implies `!phys_violation_c[...]`, so
  // `fast_sq_fwd*` and `req*_valid_o` are 100% decoupled from the violation CAM!
  always_comb begin : p_fast_sq_fwd_prep
    logic [BYTES-1:0] iss0_sz_m, iss1_sz_m;
    iss0_sz_m       = size_byte_mask(alloc_desc_q[issue_phys_idx_c].size);
    all_bytes_fwd_c = !alloc_desc_q[issue_phys_idx_c].size[2] && ((iss0_sz_m & ~fwd_mask_c) == 8'd0);
    case (alloc_desc_q[issue_phys_idx_c].size)
      mosaic_pkg::SZ_BYTE: issue_aligned_c = 1'b1;
      mosaic_pkg::SZ_HALF: issue_aligned_c = (issue_addr_c[0]   == 1'b0);
      mosaic_pkg::SZ_WORD: issue_aligned_c = (issue_addr_c[1:0] == 2'b00);
      mosaic_pkg::SZ_DBL:  issue_aligned_c = (issue_addr_c[2:0] == 3'b000);
      default:             issue_aligned_c = 1'b0;
    endcase
    fast_sq_data_c = extend_value(fwd_data_c, alloc_desc_q[issue_phys_idx_c].size,
                                  alloc_desc_q[issue_phys_idx_c].signed_);

    iss1_sz_m        = size_byte_mask(alloc_desc_q[issue2_phys_idx_c].size);
    all_bytes_fwd2_c = !alloc_desc_q[issue2_phys_idx_c].size[2] && ((iss1_sz_m & ~fwd2_mask_c) == 8'd0);
    case (alloc_desc_q[issue2_phys_idx_c].size)
      mosaic_pkg::SZ_BYTE: issue2_aligned_c = 1'b1;
      mosaic_pkg::SZ_HALF: issue2_aligned_c = (issue2_addr_c[0]   == 1'b0);
      mosaic_pkg::SZ_WORD: issue2_aligned_c = (issue2_addr_c[1:0] == 2'b00);
      mosaic_pkg::SZ_DBL:  issue2_aligned_c = (issue2_addr_c[2:0] == 3'b000);
      default:             issue2_aligned_c = 1'b0;
    endcase
    fast_sq_data2_c = extend_value(fwd2_data_c, alloc_desc_q[issue2_phys_idx_c].size,
                                   alloc_desc_q[issue2_phys_idx_c].signed_);
  end

  assign fast_sq_fwd_c = fast_sq_fwd_ok_i && issue_found_c && (issue_phys_idx_c == head0_phys_c) &&
                         !ctrl_q[head0_phys_c].done && !ctrl_q[head0_phys_c].issued &&
                         !issue_atomic_c && !issue_device_c &&
                         !blocked_c && !older_addr_unknown_c && !offer_q &&
                         !flush_valid_i && !pflush_valid_i &&
                         (!result_valid_q || result_ready_i) &&
                         all_bytes_fwd_c && issue_aligned_c &&
                         alloc_desc_q[head0_phys_c].is_cacheable;

  assign fast_sq_fwd_ooo_c = fast_sq_fwd_ok_i && issue_found_c && (issue_phys_idx_c != head0_phys_c) &&
                             !ctrl_q[issue_phys_idx_c].done && !ctrl_q[issue_phys_idx_c].issued &&
                             !issue_atomic_c && !issue_device_c &&
                             !blocked_c && !older_addr_unknown_c && !offer_q &&
                             !flush_valid_i && !pflush_valid_i &&
                             all_bytes_fwd_c && issue_aligned_c &&
                             alloc_desc_q[issue_phys_idx_c].is_cacheable;

  assign fast_sq_fwd2_ooo_c = dual_lq_en_i && fast_sq_fwd_ok_i && issue2_found_c &&
                              !ctrl_q[issue2_phys_idx_c].done && !ctrl_q[issue2_phys_idx_c].issued &&
                              !issue2_atomic_c && !issue2_device_c &&
                              !blocked2_c && !older2_addr_unknown_c &&
                              !flush_valid_i && !pflush_valid_i &&
                              all_bytes_fwd2_c && issue2_aligned_c &&
                              alloc_desc_q[issue2_phys_idx_c].is_cacheable;

  // ----------------------------------------- draining-store overlap check
  logic sqi_exact_ov0_c, sqi_exact_ov1_c;
  always_comb begin : p_sqi_overlap
    logic [DW_W-1:0]  sqi_dw_v, sqi_dw_p1_v, sqi_dw_m1_v, d0_v, d1_v;
    logic [15:0]      sqi_m_v, m0_v, m1_v;
    sqi_dw_v    = sq_inflight_pa_i[XLEN-1:3];
    sqi_dw_p1_v = sqi_dw_v + {{(DW_W-1){1'b0}}, 1'b1};
    sqi_dw_m1_v = sqi_dw_v - {{(DW_W-1){1'b0}}, 1'b1};
    sqi_m_v     = lq_access_masks(sq_inflight_pa_i[2:0], sq_inflight_size_i, &sqi_dw_v);

    d0_v = issue_addr_c[XLEN-1:3];
    m0_v = lq_raw_mask_c[issue_phys_idx_c];
    sqi_exact_ov0_c = alloc_desc_q[issue_phys_idx_c].size[2] || sq_inflight_size_i[2] ||
                      ((d0_v == sqi_dw_v) && (|(m0_v[7:0] & sqi_m_v[7:0]) || |(m0_v[15:8] & sqi_m_v[15:8]))) ||
                      ((|sqi_m_v[15:8]) && (!(&sqi_dw_v)) && (d0_v == sqi_dw_p1_v) && |(m0_v[7:0]  & sqi_m_v[15:8])) ||
                      ((|m0_v[15:8])    && (|sqi_dw_v)    && (d0_v == sqi_dw_m1_v) && |(m0_v[15:8] & sqi_m_v[7:0]));

    d1_v = issue2_addr_c[XLEN-1:3];
    m1_v = lq_raw_mask_c[issue2_phys_idx_c];
    sqi_exact_ov1_c = alloc_desc_q[issue2_phys_idx_c].size[2] || sq_inflight_size_i[2] ||
                      ((d1_v == sqi_dw_v) && (|(m1_v[7:0] & sqi_m_v[7:0]) || |(m1_v[15:8] & sqi_m_v[15:8]))) ||
                      ((|sqi_m_v[15:8]) && (!(&sqi_dw_v)) && (d1_v == sqi_dw_p1_v) && |(m1_v[7:0]  & sqi_m_v[15:8])) ||
                      ((|m1_v[15:8])    && (|sqi_dw_v)    && (d1_v == sqi_dw_m1_v) && |(m1_v[15:8] & sqi_m_v[7:0]));
  end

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
       (!(issue_atomic_c || issue_device_c) || (issue_phys_idx_c == head0_phys_c && o_inflight_count == '0))));
  always_comb begin : p_req0_out
    req_o         = '0;
    req_o.id      = alloc_desc_q[issue_phys_idx_c].id;
    req_o.base    = alloc_desc_q[issue_phys_idx_c].ea;
    req_o.imm     = {XLEN{1'b0}};
    req_o.size    = alloc_desc_q[issue_phys_idx_c].size;
    req_o.signed_ = alloc_desc_q[issue_phys_idx_c].signed_;
    req_o.amo_op  = mosaic_pkg::AMO_ADD;
  end
  assign req2_valid_o = dual_lq_en_i && issue2_found_c && !flush_valid_i && !pflush_valid_i &&
                        !fast_sq_fwd2_ooo_c && !blocked2_c && !sq_inflight_blk2_c &&
                        !issue2_atomic_c && !issue2_device_c;
  always_comb begin : p_req1_out
    req2_o         = '0;
    req2_o.id      = alloc_desc_q[issue2_phys_idx_c].id;
    req2_o.base    = alloc_desc_q[issue2_phys_idx_c].ea;
    req2_o.imm     = {XLEN{1'b0}};
    req2_o.size    = alloc_desc_q[issue2_phys_idx_c].size;
    req2_o.signed_ = alloc_desc_q[issue2_phys_idx_c].signed_;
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

  // ------------------------------------------------ byte merge & tallying
  always_comb begin : p_byte_merge
    logic [BYTES-1:0] sz_iss0_m, sz_iss1_m, sz_rsp0_m, sz_rsp1_m;
    sz_iss0_m = size_byte_mask(alloc_desc_q[issue_phys_idx_c].size);
    sz_iss1_m = size_byte_mask(alloc_desc_q[issue2_phys_idx_c].size);
    sz_rsp0_m = size_byte_mask(alloc_desc_q[rsp_phys_idx_c].size);
    sz_rsp1_m = size_byte_mask(alloc_desc_q[rsp2_phys_idx_c].size);

    l0_merged0_c = l0_data0_i;
    for (int unsigned b = 0; b < BYTES; b++) begin
      if (fwd_mask_c[b]) l0_merged0_c[b*8 +: 8] = fwd_data_c[b*8 +: 8];
    end
    l0_fwd0_bytes_c = popcount8(sz_iss0_m &  fwd_mask_c);
    l0_mem0_bytes_c = popcount8(sz_iss0_m & ~fwd_mask_c);
    l0_ext0_c       = extend_value(l0_merged0_c, alloc_desc_q[issue_phys_idx_c].size,
                                   alloc_desc_q[issue_phys_idx_c].signed_);

    l0_merged1_c = l0_data1_i;
    for (int unsigned b = 0; b < BYTES; b++) begin
      if (fwd2_mask_c[b]) l0_merged1_c[b*8 +: 8] = fwd2_data_c[b*8 +: 8];
    end
    l0_fwd1_bytes_c = popcount8(sz_iss1_m &  fwd2_mask_c);
    l0_mem1_bytes_c = popcount8(sz_iss1_m & ~fwd2_mask_c);
    l0_ext1_c       = extend_value(l0_merged1_c, alloc_desc_q[issue2_phys_idx_c].size,
                                   alloc_desc_q[issue2_phys_idx_c].signed_);

    response_mask_c = dyn_pay_q[rsp_phys_idx_c].fwd_mask;
    merged_c        = rsp_i.data;
`ifdef MOSAIC_LQ_MUTANT_COMPLETION_FORWARD
    response_mask_c = fwd_mask_c;
`endif
    for (int unsigned b = 0; b < BYTES; b++) begin
      if (response_mask_c[b]) begin
`ifdef MOSAIC_LQ_MUTANT_COMPLETION_FORWARD
        merged_c[b*8 +: 8] = fwd_data_c[b*8 +: 8];
`else
        merged_c[b*8 +: 8] = dyn_pay_q[rsp_phys_idx_c].data[b*8 +: 8];
`endif
      end
    end
    extended_c  = extend_value(merged_c, alloc_desc_q[rsp_phys_idx_c].size,
                               alloc_desc_q[rsp_phys_idx_c].signed_);
    fwd_bytes_c = popcount8(sz_rsp0_m &  response_mask_c);
    mem_bytes_c = popcount8(sz_rsp0_m & ~response_mask_c);

    response2_mask_c = dyn_pay_q[rsp2_phys_idx_c].fwd_mask;
    merged2_c        = rsp2_i.data;
    for (int unsigned b = 0; b < BYTES; b++) begin
      if (response2_mask_c[b]) begin
        merged2_c[b*8 +: 8] = dyn_pay_q[rsp2_phys_idx_c].data[b*8 +: 8];
      end
    end
    extended2_c  = extend_value(merged2_c, alloc_desc_q[rsp2_phys_idx_c].size,
                                alloc_desc_q[rsp2_phys_idx_c].signed_);
    fwd2_bytes_c = popcount8(sz_rsp1_m &  response2_mask_c);
    mem2_bytes_c = popcount8(sz_rsp1_m & ~response2_mask_c);
  end

  // Registered-response-only overlay (`ctrl_rsp_d` + `dyn_rsp_d`).
  always_comb begin : p_rsp_overlay
    for (int unsigned p = 0; p < ENTRIES; p++) begin
      logic hit_rsp0_v, hit_rsp1_v;
      hit_rsp0_v    = complete_c  && (rsp_phys_idx_c  == IDX_W'(p));
      hit_rsp1_v    = complete2_c && (rsp2_phys_idx_c == IDX_W'(p));
      ctrl_rsp_d[p] = ctrl_q[p];
      dyn_rsp_d[p]  = dyn_pay_q[p];
      if (phys_violation_c[p]) begin
`ifndef MOSAIC_LQ_MUTANT_REPLAY_NO_THROTTLE
        ctrl_rsp_d[p].replayed = 1'b1;
`endif
        if (ctrl_q[p].done || hit_rsp0_v || hit_rsp1_v) begin
          ctrl_rsp_d[p].issued         = 1'b0;
          ctrl_rsp_d[p].done           = 1'b0;
          ctrl_rsp_d[p].result_sent    = 1'b0;
          ctrl_rsp_d[p].replay_pending = 1'b0;
          ctrl_rsp_d[p].spec_bypassed  = 1'b0;
        end else begin
          ctrl_rsp_d[p].replay_pending = 1'b1;
        end
      end
      if (hit_rsp0_v) begin
        if (ctrl_q[p].replay_pending || phys_violation_c[p]) begin
          ctrl_rsp_d[p].issued         = 1'b0;
          ctrl_rsp_d[p].done           = 1'b0;
          ctrl_rsp_d[p].result_sent    = 1'b0;
          ctrl_rsp_d[p].replay_pending = 1'b0;
          ctrl_rsp_d[p].spec_bypassed  = 1'b0;
        end else begin
          ctrl_rsp_d[p].done         = 1'b1;
          ctrl_rsp_d[p].resp_fault   = rsp_i.fault;
          dyn_rsp_d[p].fault_code    = rsp_i.fault ? rsp_i.cause[4:0] : 5'd0;
          dyn_rsp_d[p].data          = rsp_i.fault ? rsp_i.data : extended_c;
          dyn_rsp_d[p].fwd_mask      = rsp_i.fault ? '0 : response_mask_c;
        end
      end
      if (hit_rsp1_v) begin
        if (ctrl_q[p].replay_pending || phys_violation_c[p]) begin
          ctrl_rsp_d[p].issued         = 1'b0;
          ctrl_rsp_d[p].done           = 1'b0;
          ctrl_rsp_d[p].result_sent    = 1'b0;
          ctrl_rsp_d[p].replay_pending = 1'b0;
          ctrl_rsp_d[p].spec_bypassed  = 1'b0;
        end else begin
          ctrl_rsp_d[p].done         = 1'b1;
          ctrl_rsp_d[p].resp_fault   = rsp2_i.fault;
          dyn_rsp_d[p].fault_code    = rsp2_i.fault ? rsp2_i.cause[4:0] : 5'd0;
          dyn_rsp_d[p].data          = rsp2_i.fault ? rsp2_i.data : extended2_c;
          dyn_rsp_d[p].fwd_mask      = rsp2_i.fault ? '0 : response2_mask_c;
        end
      end
    end
  end

  // Issue / L0-direct / fast-SQ-fwd overlay (`ctrl_pre_d` + `dyn_pre_d`).
  always_comb begin : p_pre_overlay
    for (int unsigned p = 0; p < ENTRIES; p++) begin
      logic hit_iss0_v, hit_iss1_v;
      hit_iss0_v    = (issue_phys_idx_c  == IDX_W'(p));
      hit_iss1_v    = (issue2_phys_idx_c == IDX_W'(p));
      ctrl_pre_d[p] = ctrl_rsp_d[p];
      dyn_pre_d[p]  = dyn_rsp_d[p];
      if (issue_accept_c && hit_iss0_v) begin
        ctrl_pre_d[p].issued        = 1'b1;
        dyn_pre_d[p].fwd_mask       = fwd_mask_c;
        dyn_pre_d[p].data           = l0_direct0_c ? l0_ext0_c : fwd_data_c;
        ctrl_pre_d[p].spec_bypassed = spec_en_i && older_addr_unknown_c;
        ctrl_pre_d[p].serial        = issue_atomic_c || issue_device_c;
        if (l0_direct0_c) begin
          ctrl_pre_d[p].done       = 1'b1;
          ctrl_pre_d[p].resp_fault = 1'b0;
          dyn_pre_d[p].fault_code  = 5'd0;
        end
      end else if (fast_sq_fwd_ooo_c && hit_iss0_v) begin
        ctrl_pre_d[p].issued     = 1'b1;
        ctrl_pre_d[p].done       = 1'b1;
        dyn_pre_d[p].fwd_mask    = fwd_mask_c;
        ctrl_pre_d[p].resp_fault = 1'b0;
        dyn_pre_d[p].fault_code  = 5'd0;
        dyn_pre_d[p].data        = fast_sq_data_c;
      end else if (fast_sq_fwd_c && (IDX_W'(p) == head0_phys_c)) begin
        ctrl_pre_d[p].issued     = 1'b1;
        ctrl_pre_d[p].done       = 1'b1;
        dyn_pre_d[p].fwd_mask    = fwd_mask_c;
        ctrl_pre_d[p].resp_fault = 1'b0;
        dyn_pre_d[p].fault_code  = 5'd0;
        dyn_pre_d[p].data        = fast_sq_data_c;
      end
      if (issue2_accept_c && hit_iss1_v) begin
        ctrl_pre_d[p].issued        = 1'b1;
        dyn_pre_d[p].fwd_mask       = fwd2_mask_c;
        dyn_pre_d[p].data           = l0_direct1_c ? l0_ext1_c : fwd2_data_c;
        ctrl_pre_d[p].spec_bypassed = spec_en_i && older2_addr_unknown_c;
        ctrl_pre_d[p].serial        = 1'b0;
        if (l0_direct1_c) begin
          ctrl_pre_d[p].done       = 1'b1;
          ctrl_pre_d[p].resp_fault = 1'b0;
          dyn_pre_d[p].fault_code  = 5'd0;
        end
      end else if (fast_sq_fwd2_ooo_c && hit_iss1_v) begin
        ctrl_pre_d[p].issued     = 1'b1;
        ctrl_pre_d[p].done       = 1'b1;
        dyn_pre_d[p].fwd_mask    = fwd2_mask_c;
        ctrl_pre_d[p].resp_fault = 1'b0;
        dyn_pre_d[p].fault_code  = 5'd0;
        dyn_pre_d[p].data        = fast_sq_data2_c;
      end
    end
  end

  // Parallel OOO-WB bypass selection (`p_ooo_byp_arb`) strictly decoupled from
  // `ctrl_pre_d` (`req_ready_i`/`req2_ready_i`) and `result_ready_i` so zero
  // combinational loop can exist through core writeback/L0 bypass networks.
  always_comb begin : p_ooo_byp_arb
    logic [ENTRIES-1:0] phys_byp_m, log_byp_m;
    logic               byp0_lv, byp1_lv;
    logic [IDX_W-1:0]   byp0_lidx, byp1_lidx;
    logic               older_unk_v, is_h0_v, is_h1_v;

    for (int unsigned p = 0; p < ENTRIES; p++) begin
      is_h0_v     = (IDX_W'(p) == head0_phys_c);
      is_h1_v     = (count_q >= CNT_W'(2)) && (IDX_W'(p) == head1_phys_c);
      older_unk_v = is_h0_v ? head_older_addr_unknown_c
                  : (is_h1_v ? head1_older_addr_unknown_c : 1'b1);

      phys_byp_m[p] = ooo_wb_en_i && !flush_valid_i && !pflush_valid_i &&
                      slot_valid_q[p] && ctrl_rsp_d[p].done &&
                      !ctrl_rsp_d[p].result_sent && !ctrl_rsp_d[p].replay_pending &&
                      !phys_violation_c[p] && !(ctrl_rsp_d[p].spec_bypassed && older_unk_v) &&
                      (is_h0_v || (!ctrl_rsp_d[p].resp_fault && !ctrl_rsp_d[p].serial));
    end

    log_byp_m = LqRotMaskByHead(phys_byp_m, head_q);
    lq_pick_first2(log_byp_m, byp0_lv, byp0_lidx, byp1_lv, byp1_lidx);

    ooo_byp0_v        = byp0_lv;
    ooo_byp0_phys_idx = LqWrapSum(head_q, CNT_W'(byp0_lidx));
    ooo_byp1_v        = dual_lq_en_i && byp0_lv && byp1_lv;
    ooo_byp1_phys_idx = LqWrapSum(head_q, CNT_W'(byp1_lidx));

    res0_bypass_v = rsp_bypass_en_i && ooo_wb_en_i && !flush_valid_i && !pflush_valid_i &&
                    !result_valid_q && ooo_byp0_v;
    res1_bypass_v = dual_lq_en_i && rsp_bypass_en_i && ooo_wb_en_i &&
                    !flush_valid_i && !pflush_valid_i &&
                    !result_valid_q && !result2_valid_q && ooo_byp1_v;
  end

  // Next-cycle registered result-slot selection (`p_ooo_sel_arb`).
  always_comb begin : p_ooo_sel_arb
    logic [ENTRIES-1:0] phys_elig_m, log_elig_m;
    logic               elig0_lv, elig1_lv;
    logic [IDX_W-1:0]   elig0_lidx, elig1_lidx;
    logic [IDX_W-1:0]   elig0_pidx, elig1_pidx;
    logic               port0_free_v, port1_free_v;
    logic               older_unk_v, is_h0_v, is_h1_v;

    for (int unsigned p = 0; p < ENTRIES; p++) begin
      is_h0_v     = (IDX_W'(p) == head0_phys_c);
      is_h1_v     = (count_q >= CNT_W'(2)) && (IDX_W'(p) == head1_phys_c);
      older_unk_v = is_h0_v ? head_older_addr_unknown_c
                  : (is_h1_v ? head1_older_addr_unknown_c : 1'b1);

      phys_elig_m[p] = slot_valid_q[p] && ctrl_pre_d[p].done &&
                       !ctrl_pre_d[p].result_sent && !ctrl_pre_d[p].replay_pending &&
                       !phys_violation_c[p] && !(ctrl_pre_d[p].spec_bypassed && older_unk_v) &&
                       (is_h0_v || (!ctrl_pre_d[p].resp_fault && !ctrl_pre_d[p].serial));
    end

    log_elig_m = LqRotMaskByHead(phys_elig_m, head_q);
    lq_pick_first2(log_elig_m, elig0_lv, elig0_lidx, elig1_lv, elig1_lidx);

    port0_free_v = ooo_wb_en_i && !flush_valid_i && !pflush_valid_i &&
                   (!result_valid_q || result_ready_i);
    port1_free_v = dual_lq_en_i && ooo_wb_en_i && !flush_valid_i && !pflush_valid_i &&
                   (!result2_valid_q || result2_ready_i);

    elig0_pidx = LqWrapSum(head_q, CNT_W'(elig0_lidx));
    elig1_pidx = LqWrapSum(head_q, CNT_W'(elig1_lidx));

    if (res0_bypass_v) begin
      ooo_sel0_v        = 1'b1;
      ooo_sel0_phys_idx = ooo_byp0_phys_idx;
      if (res1_bypass_v) begin
        ooo_sel1_v        = 1'b1;
        ooo_sel1_phys_idx = ooo_byp1_phys_idx;
      end else if (port1_free_v) begin
        if (elig0_lv && (elig0_pidx != ooo_byp0_phys_idx)) begin
          ooo_sel1_v        = 1'b1;
          ooo_sel1_phys_idx = elig0_pidx;
        end else begin
          ooo_sel1_v        = elig1_lv;
          ooo_sel1_phys_idx = elig1_pidx;
        end
      end else begin
        ooo_sel1_v        = 1'b0;
        ooo_sel1_phys_idx = '0;
      end
    end else begin
      ooo_sel0_v        = port0_free_v && elig0_lv;
      ooo_sel0_phys_idx = elig0_pidx;
      if (port1_free_v) begin
        if (port0_free_v && elig0_lv) begin
          ooo_sel1_v        = elig1_lv;
          ooo_sel1_phys_idx = elig1_pidx;
        end else begin
          ooo_sel1_v        = elig0_lv;
          ooo_sel1_phys_idx = elig0_pidx;
        end
      end else begin
        ooo_sel1_v        = 1'b0;
        ooo_sel1_phys_idx = '0;
      end
    end

    for (int unsigned p = 0; p < ENTRIES; p++) begin
      ctrl_post_d[p] = ctrl_pre_d[p];
      if ((ooo_sel0_v && (ooo_sel0_phys_idx == IDX_W'(p))) ||
          (ooo_sel1_v && (ooo_sel1_phys_idx == IDX_W'(p)))) begin
        ctrl_post_d[p].result_sent = 1'b1;
      end
    end
  end

  assign handoff_c = (count_q != '0) && ctrl_q[head0_phys_c].done && !phys_violation_c[head0_phys_c] &&
                     !ctrl_q[head0_phys_c].replay_pending &&
                     !(ctrl_q[head0_phys_c].spec_bypassed && head_older_addr_unknown_c) &&
                     (!result_valid_q || result_ready_i) && !flush_valid_i && !pflush_valid_i;
  assign fast_head_complete_c = fast_lq_en_i && (count_q != '0) && !ctrl_q[head0_phys_c].done &&
                                complete_c && (rsp_phys_idx_c == head0_phys_c) &&
                                !ctrl_q[head0_phys_c].replay_pending && !phys_violation_c[head0_phys_c] &&
                                !(ctrl_q[head0_phys_c].spec_bypassed && head_older_addr_unknown_c) &&
                                (!result_valid_q || result_ready_i) && !flush_valid_i && !pflush_valid_i;
  assign fast_head2_complete_c = dual_lq_en_i && fast_lq_en_i && (count_q != '0) && !ctrl_q[head0_phys_c].done &&
                                 complete2_c && (rsp2_phys_idx_c == head0_phys_c) &&
                                 !ctrl_q[head0_phys_c].replay_pending && !phys_violation_c[head0_phys_c] &&
                                 !(ctrl_q[head0_phys_c].spec_bypassed && head_older_addr_unknown_c) &&
                                 (!result_valid_q || result_ready_i) && !flush_valid_i && !pflush_valid_i;
  assign handoff0_c = handoff_c || fast_head_complete_c || fast_head2_complete_c || fast_sq_fwd_c;

  logic [IDX_W-1:0] res0_src_phys_c, res1_src_phys_c;
  assign res0_src_phys_c = ooo_wb_en_i ? ooo_sel0_phys_idx : head0_phys_c;
  assign res1_src_phys_c = ooo_wb_en_i ? ooo_sel1_phys_idx : head1_phys_c;

  assign handoff1_c = dual_lq_en_i && handoff0_c && (count_q >= CNT_W'(2)) &&
                      (ctrl_q[head1_phys_c].done || fast_lq_en_i) &&
                      ctrl_pre_d[head1_phys_c].done && !ctrl_pre_d[head1_phys_c].replay_pending &&
                      !phys_violation_c[head1_phys_c] &&
                      !(ctrl_pre_d[head1_phys_c].spec_bypassed && head1_older_addr_unknown_c) &&
                      !ctrl_pre_d[head1_phys_c].resp_fault && !ctrl_pre_d[head1_phys_c].serial &&
                      (!result2_valid_q || result2_ready_i) && !flush_valid_i && !pflush_valid_i;

  assign pop0_eff_c = ooo_wb_en_i
                    ? ((count_q != '0) && !flush_valid_i && !pflush_valid_i &&
                       ctrl_post_d[head0_phys_c].done && ctrl_post_d[head0_phys_c].result_sent &&
                       !ctrl_pre_d[head0_phys_c].replay_pending && !phys_violation_c[head0_phys_c] &&
                       !(ctrl_pre_d[head0_phys_c].spec_bypassed && head_older_addr_unknown_c))
                    : handoff0_c;
  assign pop1_eff_c = ooo_wb_en_i
                    ? (dual_lq_en_i && pop0_eff_c && (count_q >= CNT_W'(2)) &&
                       ctrl_post_d[head1_phys_c].done && ctrl_post_d[head1_phys_c].result_sent &&
                       !ctrl_pre_d[head1_phys_c].replay_pending && !phys_violation_c[head1_phys_c] &&
                       !(ctrl_pre_d[head1_phys_c].spec_bypassed && head1_older_addr_unknown_c))
                    : handoff1_c;
  assign res0_fire_c = ooo_wb_en_i ? ooo_sel0_v : handoff0_c;
  assign res1_fire_c = ooo_wb_en_i ? ooo_sel1_v : handoff1_c;

  // ---------------------- shared oldest-fault register & head0 fault readout
  logic [XLEN-1:0] head0_fault_cause_c, head0_fault_tval_c;
  logic            c0_ok_c, c1_ok_c;
  assign c0_ok_c = complete_c  && !(ctrl_q[rsp_phys_idx_c].replay_pending  || phys_violation_c[rsp_phys_idx_c]);
  assign c1_ok_c = complete2_c && !(ctrl_q[rsp2_phys_idx_c].replay_pending || phys_violation_c[rsp2_phys_idx_c]);

  always_comb begin : p_oldest_fault
    logic             f_surv_v, inc0_v, inc1_v, inc_v, take0_v;
    logic [IDX_W-1:0] inc_idx_v;
    logic [XLEN-1:0]  inc_cause_v, inc_tval_v;

    if (c0_ok_c && (rsp_phys_idx_c == head0_phys_c) && rsp_i.fault) begin
      head0_fault_cause_c = rsp_i.cause;
      head0_fault_tval_c  = rsp_i.tval;
    end else if (c1_ok_c && (rsp2_phys_idx_c == head0_phys_c) && rsp2_i.fault) begin
      head0_fault_cause_c = rsp2_i.cause;
      head0_fault_tval_c  = rsp2_i.tval;
    end else if (lq_fault_v_q && (lq_fault_idx_q == head0_phys_c)) begin
      head0_fault_cause_c = lq_fault_cause_q;
      head0_fault_tval_c  = lq_fault_tval_q;
    end else begin
      head0_fault_cause_c = {{(XLEN-5){1'b0}}, dyn_pay_q[head0_phys_c].fault_code};
      head0_fault_tval_c  = alloc_desc_q[head0_phys_c].ea;
    end

    f_surv_v = lq_fault_v_q && slot_valid_q[lq_fault_idx_q] &&
               !flush_valid_i &&
               !lq_pflush_drop(alloc_desc_q[lq_fault_idx_q].id.rob_index) &&
               !phys_violation_c[lq_fault_idx_q] &&
               !(pop0_eff_c && (lq_fault_idx_q == head0_phys_c)) &&
               !(pop0_eff_c && pop1_eff_c && (lq_fault_idx_q == head1_phys_c));

    inc0_v  = c0_ok_c && rsp_i.fault  && !(pop0_eff_c && (rsp_phys_idx_c  == head0_phys_c));
    inc1_v  = c1_ok_c && rsp2_i.fault && !(pop0_eff_c && (rsp2_phys_idx_c == head0_phys_c));
    inc_v   = inc0_v || inc1_v;
    take0_v = inc0_v && (!inc1_v ||
              (LqDistFromHead(rsp_phys_idx_c, head_q) <= LqDistFromHead(rsp2_phys_idx_c, head_q)));

    inc_idx_v   = take0_v ? rsp_phys_idx_c : rsp2_phys_idx_c;
    inc_cause_v = take0_v ? rsp_i.cause    : rsp2_i.cause;
    inc_tval_v  = take0_v ? rsp_i.tval     : rsp2_i.tval;

    lq_fault_v_d     = f_surv_v;
    lq_fault_idx_d   = lq_fault_idx_q;
    lq_fault_cause_d = lq_fault_cause_q;
    lq_fault_tval_d  = lq_fault_tval_q;
    if (flush_valid_i) begin
      lq_fault_v_d = 1'b0;
    end else if (inc_v && (!f_surv_v ||
                 (LqDistFromHead(inc_idx_v, head_q) <= LqDistFromHead(lq_fault_idx_q, head_q)))) begin
      lq_fault_v_d     = 1'b1;
      lq_fault_idx_d   = inc_idx_v;
      lq_fault_cause_d = inc_cause_v;
      lq_fault_tval_d  = inc_tval_v;
    end
  end

  // ---------------------------- zero-shift circular ring allocation & update
  alloc_desc_t alloc_desc1_c, alloc_desc2_c;
  always_comb begin : p_alloc_desc_prep
    logic [XLEN-1:0] ea1_v, ea2_v;
    ea1_v                      = alloc_base_i + alloc_imm_i;
    alloc_desc1_c.id           = alloc_id_i;
    alloc_desc1_c.ea           = ea1_v;
    alloc_desc1_c.size         = alloc_size_i;
    alloc_desc1_c.signed_      = alloc_signed_i;
    alloc_desc1_c.is_dev       = mosaic_uop_pkg::is_device_addr(ea1_v);
    alloc_desc1_c.is_cacheable = mosaic_cfg_pkg::mosaic_pa_cacheable(ea1_v);
    alloc_desc1_c.dst_tag      = alloc_dst_tag_i;
    alloc_desc1_c.dst_gen      = alloc_dst_gen_i;
    alloc_desc1_c.dst_x0       = alloc_dst_x0_i;

    ea2_v                      = alloc2_base_i + alloc2_imm_i;
    alloc_desc2_c.id           = alloc2_id_i;
    alloc_desc2_c.ea           = ea2_v;
    alloc_desc2_c.size         = alloc2_size_i;
    alloc_desc2_c.signed_      = alloc2_signed_i;
    alloc_desc2_c.is_dev       = mosaic_uop_pkg::is_device_addr(ea2_v);
    alloc_desc2_c.is_cacheable = mosaic_cfg_pkg::mosaic_pa_cacheable(ea2_v);
    alloc_desc2_c.dst_tag      = alloc2_dst_tag_i;
    alloc_desc2_c.dst_gen      = alloc2_dst_gen_i;
    alloc_desc2_c.dst_x0       = alloc2_dst_x0_i;
  end

  assign alloc_ready_o  = (count_q < CNT_W'(ENTRIES)) && !flush_valid_i && !pflush_valid_i;
  assign alloc2_ready_o = dual_lq_en_i && (count_q < CNT_W'(ENTRIES - 1)) && !flush_valid_i && !pflush_valid_i;

  logic               a1_fire_c, a2_fire_c;
  logic [IDX_W-1:0]   a1_phys_c, a2_phys_c;
  logic [ENTRIES-1:0] alloc_we_c, dyn_we_c, fwd_src_we_c;
  alloc_desc_t        alloc_wdata_c   [0:ENTRIES-1];
  dyn_pay_t           dyn_wdata_c     [0:ENTRIES-1];
  fwd_src_t           fwd_src_wdata_c [0:ENTRIES-1];

  assign a1_fire_c = alloc_valid_i && alloc_ready_o;
  assign a2_fire_c = dual_lq_en_i && alloc2_valid_i && alloc2_ready_o;
  assign a1_phys_c = tail_q;
  assign a2_phys_c = a1_fire_c ? LqNextIdx(tail_q) : tail_q;

  always_comb begin : p_ring_update
    logic [ENTRIES-1:0] pflush_keep_m;
    logic [CNT_W-1:0]   pflush_kept_cnt_v;
    logic [1:0]         pop_cnt_v, alloc_cnt_v;
    logic               is_a1_v, is_a2_v, is_iss0_v, is_iss1_v, is_rsp0_v, is_rsp1_v;

    for (int unsigned p = 0; p < ENTRIES; p++) begin
      pflush_keep_m[p] = slot_valid_q[p] && !(lq_dist_c[p] >= pflush_keep_i);
    end
    pflush_kept_cnt_v = lq_popcount(pflush_keep_m);
    pop_cnt_v         = {1'b0, pop0_eff_c} + {1'b0, (pop0_eff_c && pop1_eff_c)};
    alloc_cnt_v       = {1'b0, a1_fire_c}  + {1'b0, a2_fire_c};

    if (flush_valid_i) begin
      head_d       = {IDX_W{1'b0}};
      tail_d       = {IDX_W{1'b0}};
      count_d      = {CNT_W{1'b0}};
      slot_valid_d = {ENTRIES{1'b0}};
    end else if (pflush_valid_i) begin
      head_d       = head_q;
      tail_d       = LqWrapSum(head_q, pflush_kept_cnt_v);
      count_d      = pflush_kept_cnt_v;
      slot_valid_d = pflush_keep_m;
    end else begin
      head_d       = LqWrapSum(head_q, CNT_W'(pop_cnt_v));
      tail_d       = LqWrapSum(tail_q, CNT_W'(alloc_cnt_v));
      count_d      = count_q - CNT_W'(pop_cnt_v) + CNT_W'(alloc_cnt_v);
      slot_valid_d = slot_valid_q;
      if (pop0_eff_c)               slot_valid_d[head0_phys_c] = 1'b0;
      if (pop0_eff_c && pop1_eff_c) slot_valid_d[head1_phys_c] = 1'b0;
      if (a1_fire_c)                slot_valid_d[a1_phys_c]    = 1'b1;
      if (a2_fire_c)                slot_valid_d[a2_phys_c]    = 1'b1;
    end

    alloc_we_c   = '0;
    dyn_we_c     = '0;
    fwd_src_we_c = '0;
    is_a1_v      = 1'b0;
    is_a2_v      = 1'b0;
    is_iss0_v    = 1'b0;
    is_iss1_v    = 1'b0;
    is_rsp0_v    = 1'b0;
    is_rsp1_v    = 1'b0;
    for (int unsigned p = 0; p < ENTRIES; p++) begin
      is_a1_v   = a1_fire_c && (a1_phys_c == IDX_W'(p));
      is_a2_v   = a2_fire_c && (a2_phys_c == IDX_W'(p));
      is_iss0_v = (issue_accept_c || fast_sq_fwd_ooo_c || fast_sq_fwd_c) &&
                  ((fast_sq_fwd_c ? head0_phys_c : issue_phys_idx_c) == IDX_W'(p));
      is_iss1_v = (issue2_accept_c || fast_sq_fwd2_ooo_c) && (issue2_phys_idx_c == IDX_W'(p));
      is_rsp0_v = complete_c  && (rsp_phys_idx_c  == IDX_W'(p));
      is_rsp1_v = complete2_c && (rsp2_phys_idx_c == IDX_W'(p));

      alloc_we_c[p]   = is_a1_v || is_a2_v;
      alloc_wdata_c[p]= is_a1_v ? alloc_desc1_c : alloc_desc2_c;

      dyn_we_c[p]     = is_a1_v || is_a2_v || is_iss0_v || is_iss1_v || is_rsp0_v || is_rsp1_v;
      dyn_wdata_c[p]  = (is_a1_v || is_a2_v) ? '0 : dyn_pre_d[p];

      fwd_src_we_c[p]    = (issue_accept_c  && (issue_phys_idx_c  == IDX_W'(p))) ||
                           (issue2_accept_c && (issue2_phys_idx_c == IDX_W'(p)));
      fwd_src_wdata_c[p] = (issue_accept_c  && (issue_phys_idx_c  == IDX_W'(p)))
                           ? fwd_src0_c : fwd_src1_c;

      if (is_a1_v || is_a2_v || !slot_valid_d[p]) begin
        ctrl_d[p] = '0;
      end else begin
        ctrl_d[p] = ctrl_post_d[p];
      end
    end
  end

  // ------------------------------------------------ sequential state
  // Clock-only unreset bulk payload partitions with explicit per-slot write enables.
  always_ff @(posedge clk) begin : ff_alloc_desc_storage
    for (int unsigned p = 0; p < ENTRIES; p++) begin
      if (alloc_we_c[p]) alloc_desc_q[p] <= alloc_wdata_c[p];
    end
  end

  always_ff @(posedge clk) begin : ff_dyn_pay_storage
    for (int unsigned p = 0; p < ENTRIES; p++) begin
      if (dyn_we_c[p])     dyn_pay_q[p] <= dyn_wdata_c[p];
      if (fwd_src_we_c[p]) fwd_src_q[p] <= fwd_src_wdata_c[p];
    end
    for (int unsigned j = 0; j < SQ_ENTRIES; j++) begin
      if (sq_res_raw_c[j]) prev_sq_ahash_q[j] <= sq_ahash_c[j];
    end
  end

  always_ff @(posedge clk) begin : ff_ctrl_and_counters
    if (rst) begin
      head_q             <= '0;
      tail_q             <= '0;
      count_q            <= '0;
      slot_valid_q       <= '0;
      prev_sq_v_q        <= '0;
      prev_sq_id0_q      <= '0;
      prev_sq_unk_q      <= '0;
      lq_fault_v_q       <= 1'b0;
      lq_fault_idx_q     <= '0;
      lq_fault_cause_q   <= '0;
      lq_fault_tval_q    <= '0;
      for (int unsigned p = 0; p < ENTRIES; p++) ctrl_q[p] <= '0;
      result_valid_q     <= 1'b0;
      result_q           <= '0;
      result2_valid_q    <= 1'b0;
      result2_q          <= '0;
      offer_q            <= 1'b0;
      o_alloc_ctr        <= '0; o_issue_ctr <= '0; o_rsp_ctr <= '0; o_done_ctr <= '0;
      o_blocked_ctr      <= '0; o_fwd_byte_ctr <= '0; o_mem_byte_ctr <= '0;
      o_fault_ctr        <= '0; o_query_mismatch_ctr <= '0; o_replay_ctr <= '0;
      o_last_fault_cause <= '0; o_last_fault_tval <= '0;
    end else begin
      head_q           <= head_d;
      tail_q           <= tail_d;
      count_q          <= count_d;
      slot_valid_q     <= slot_valid_d;
      prev_sq_v_q      <= prev_sq_v_d;
      prev_sq_id0_q    <= prev_sq_id0_d;
      prev_sq_unk_q    <= prev_sq_unk_d;
      lq_fault_v_q     <= lq_fault_v_d;
      lq_fault_idx_q   <= lq_fault_idx_d;
      lq_fault_cause_q <= lq_fault_cause_d;
      lq_fault_tval_q  <= lq_fault_tval_d;
      for (int unsigned p = 0; p < ENTRIES; p++) ctrl_q[p] <= ctrl_d[p];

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
          result_q.id       <= alloc_desc_q[res0_src_phys_c].id;
          result_q.dst_tag  <= alloc_desc_q[res0_src_phys_c].dst_tag;
          result_q.dst_gen  <= alloc_desc_q[res0_src_phys_c].dst_gen;
          result_q.dst_x0   <= alloc_desc_q[res0_src_phys_c].dst_x0;
          result_q.data     <= dyn_pre_d[res0_src_phys_c].data;
          result_q.fault    <= ctrl_pre_d[res0_src_phys_c].resp_fault;
          result_q.cause    <= ctrl_pre_d[res0_src_phys_c].resp_fault ? head0_fault_cause_c : {XLEN{1'b0}};
          result_q.tval     <= ctrl_pre_d[res0_src_phys_c].resp_fault ? head0_fault_tval_c  : {XLEN{1'b0}};
          result_q.fwd_mask <= dyn_pre_d[res0_src_phys_c].fwd_mask;
          result_valid_q    <= 1'b1;
        end
        if (res1_fire_c && !(res1_bypass_v && result2_ready_i)) begin
          result2_q.id       <= alloc_desc_q[res1_src_phys_c].id;
          result2_q.dst_tag  <= alloc_desc_q[res1_src_phys_c].dst_tag;
          result2_q.dst_gen  <= alloc_desc_q[res1_src_phys_c].dst_gen;
          result2_q.dst_x0   <= alloc_desc_q[res1_src_phys_c].dst_x0;
          result2_q.data     <= dyn_pre_d[res1_src_phys_c].data;
          result2_q.fault    <= 1'b0;
          result2_q.cause    <= {XLEN{1'b0}};
          result2_q.tval     <= {XLEN{1'b0}};
          result2_q.fwd_mask <= dyn_pre_d[res1_src_phys_c].fwd_mask;
          result2_valid_q    <= 1'b1;
        end
        if (res0_fire_c || res1_fire_c) begin
          o_done_ctr <= o_done_ctr + 32'(res0_fire_c) + 32'(res1_fire_c);
        end
        if (a1_fire_c || a2_fire_c) begin
          o_alloc_ctr <= o_alloc_ctr + 32'(a1_fire_c) + 32'(a2_fire_c);
        end
        if (issue_accept_c || issue2_accept_c) begin
          o_issue_ctr <= o_issue_ctr + 32'(issue_accept_c) + 32'(issue2_accept_c);
        end
        if (issue_found_c && blocked_c) o_blocked_ctr <= o_blocked_ctr + 32'd1;
`ifndef MOSAIC_LQ_MUTANT_NO_REPLAY_CTR
        if (|phys_violation_c) o_replay_ctr <= o_replay_ctr + 32'(replay_inc_c);
`endif
        begin
          logic [31:0] sq_fwd_bytes_v, sq_fwd2_bytes_v;
          logic [31:0] l0_fwd0_v, l0_mem0_v, l0_fwd1_v, l0_mem1_v;
          logic [31:0] c0_fwd_v, c0_mem_v, c1_fwd_v, c1_mem_v;
          sq_fwd_bytes_v  = (fast_sq_fwd_c || fast_sq_fwd_ooo_c)
                            ? 32'(mosaic_uop_pkg::size_bytes(alloc_desc_q[issue_phys_idx_c].size)) : 32'd0;
          sq_fwd2_bytes_v = fast_sq_fwd2_ooo_c
                            ? 32'(mosaic_uop_pkg::size_bytes(alloc_desc_q[issue2_phys_idx_c].size)) : 32'd0;
          l0_fwd0_v = l0_direct0_c ? 32'(l0_fwd0_bytes_c) : 32'd0;
          l0_mem0_v = l0_direct0_c ? 32'(l0_mem0_bytes_c) : 32'd0;
          l0_fwd1_v = l0_direct1_c ? 32'(l0_fwd1_bytes_c) : 32'd0;
          l0_mem1_v = l0_direct1_c ? 32'(l0_mem1_bytes_c) : 32'd0;
          c0_fwd_v  = (c0_ok_c && !rsp_i.fault)  ? 32'(fwd_bytes_c)  : 32'd0;
          c0_mem_v  = (c0_ok_c && !rsp_i.fault)  ? 32'(mem_bytes_c)  : 32'd0;
          c1_fwd_v  = (c1_ok_c && !rsp2_i.fault) ? 32'(fwd2_bytes_c) : 32'd0;
          c1_mem_v  = (c1_ok_c && !rsp2_i.fault) ? 32'(mem2_bytes_c) : 32'd0;
          if (c0_ok_c && rsp_i.fault) begin
            o_fault_ctr        <= o_fault_ctr + 32'd1;
            o_last_fault_cause <= rsp_i.cause;
            o_last_fault_tval  <= rsp_i.tval;
          end else if (c1_ok_c && rsp2_i.fault) begin
            o_fault_ctr        <= o_fault_ctr + 32'd1;
            o_last_fault_cause <= rsp2_i.cause;
            o_last_fault_tval  <= rsp2_i.tval;
          end
          if (c0_ok_c || c1_ok_c || (|phys_violation_c) || l0_direct0_c || l0_direct1_c ||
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

  // Narrow bypass extraction
  result_t byp0_res_c, byp1_res_c;
  always_comb begin : p_byp_res_out
    byp0_res_c.id       = alloc_desc_q[ooo_byp0_phys_idx].id;
    byp0_res_c.dst_tag  = alloc_desc_q[ooo_byp0_phys_idx].dst_tag;
    byp0_res_c.dst_gen  = alloc_desc_q[ooo_byp0_phys_idx].dst_gen;
    byp0_res_c.dst_x0   = alloc_desc_q[ooo_byp0_phys_idx].dst_x0;
    byp0_res_c.data     = dyn_rsp_d[ooo_byp0_phys_idx].data;
    byp0_res_c.fault    = ctrl_rsp_d[ooo_byp0_phys_idx].resp_fault;
    byp0_res_c.cause    = ctrl_rsp_d[ooo_byp0_phys_idx].resp_fault ? head0_fault_cause_c : {XLEN{1'b0}};
    byp0_res_c.tval     = ctrl_rsp_d[ooo_byp0_phys_idx].resp_fault ? head0_fault_tval_c  : {XLEN{1'b0}};
    byp0_res_c.fwd_mask = dyn_rsp_d[ooo_byp0_phys_idx].fwd_mask;

    byp1_res_c.id       = alloc_desc_q[ooo_byp1_phys_idx].id;
    byp1_res_c.dst_tag  = alloc_desc_q[ooo_byp1_phys_idx].dst_tag;
    byp1_res_c.dst_gen  = alloc_desc_q[ooo_byp1_phys_idx].dst_gen;
    byp1_res_c.dst_x0   = alloc_desc_q[ooo_byp1_phys_idx].dst_x0;
    byp1_res_c.data     = dyn_rsp_d[ooo_byp1_phys_idx].data;
    byp1_res_c.fault    = 1'b0;
    byp1_res_c.cause    = {XLEN{1'b0}};
    byp1_res_c.tval     = {XLEN{1'b0}};
    byp1_res_c.fwd_mask = dyn_rsp_d[ooo_byp1_phys_idx].fwd_mask;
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

  // IDX_W-stage barrel rotator on narrow 85b observation slice for `o_entry_pay`.
  always_comb begin : p_obs_pay
    obs_slice_t stg_o [0:DBL_ENTRIES-1];
    obs_slice_t nxt_o [0:DBL_ENTRIES-1];
    int unsigned step;
    step = 0;
    for (int unsigned k = 0; k < DBL_ENTRIES; k++) begin
      logic [IDX_W-1:0] pk;
      pk = (k < ENTRIES) ? IDX_W'(k) : IDX_W'(k - ENTRIES);
      stg_o[k] = '{
        id:      alloc_desc_q[pk].id,
        ea:      alloc_desc_q[pk].ea,
        signed_: alloc_desc_q[pk].signed_,
        size:    alloc_desc_q[pk].size
      };
    end
    for (int unsigned s = 0; s < IDX_W; s++) begin
      step = 1 << s;
      for (int unsigned k = 0; k < DBL_ENTRIES; k++) begin
        if (head_q[s]) begin
          nxt_o[k] = ((k + step) < DBL_ENTRIES) ? stg_o[k + step] : '0;
        end else begin
          nxt_o[k] = stg_o[k];
        end
      end
      for (int unsigned k = 0; k < DBL_ENTRIES; k++) begin
        stg_o[k] = nxt_o[k];
      end
    end
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      o_occ[i]                          = (CNT_W'(i) < count_q);
      o_entry_pay[i*ENTRY_W +: ENTRY_W] = {ENTRY_W{1'b0}};
      if (o_occ[i]) begin
        o_entry_pay[i*ENTRY_W+OFF_SIZE +: 3]    = stg_o[i].size;
        o_entry_pay[i*ENTRY_W+OFF_SIGNED]       = stg_o[i].signed_;
        o_entry_pay[i*ENTRY_W+OFF_IMM +: XLEN]  = {XLEN{1'b0}};
        o_entry_pay[i*ENTRY_W+OFF_BASE +: XLEN] = stg_o[i].ea;
        o_entry_pay[i*ENTRY_W+OFF_ID +: ID_W]   = stg_o[i].id;
      end
    end
  end
endmodule
`default_nettype wire
`endif
