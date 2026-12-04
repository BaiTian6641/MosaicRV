// ============================================================================
// mosaic_store_queue -- work package I-034: the speculative store queue and
// store-commit authorisation.
//
// Wave 20B: Zero-shift stationary circular FIFO (`head_q`, `tail_q`, `count_q`,
// `slot_valid_q`, `ent_q[0..ENTRIES-1]`), pre-computed effective address `ea`
// (eliminating per-slot 64-bit `base + imm` adders and storage bloat), parallel
// multi-lane commit-match matrix with O(1) watermark update, and OI-4 pre-gated
// forwarding comparators.
// ============================================================================

`ifndef MOSAIC_STORE_QUEUE_SV_
`define MOSAIC_STORE_QUEUE_SV_

`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */

module mosaic_store_queue #(
    parameter int unsigned COMMIT_LANES = mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH,
    localparam int unsigned ENTRIES     = mosaic_cfg_pkg::MOSAIC_SQ_ENTRIES,
    localparam int unsigned XLEN        = mosaic_cfg_pkg::MOSAIC_XLEN,
    localparam int unsigned ROB_INDEX_W = mosaic_uop_pkg::ROB_INDEX_W,
    localparam int unsigned ROB_GEN_W   = mosaic_uop_pkg::ROB_GEN_W,
    localparam int unsigned ROB_ENTRIES = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES,
    localparam int unsigned OCC_W       = $clog2(ROB_ENTRIES + 1),
    localparam int unsigned ID_W        = $bits(mosaic_uop_pkg::uop_id_t),

    localparam int unsigned CNT_W       = $clog2(ENTRIES + 1),
    localparam int unsigned IDX_W       = (ENTRIES <= 1) ? 1 : $clog2(ENTRIES),

    // Observation layout, least significant field bit first.
    localparam int unsigned OFF_DATA_VALID = 0,
    localparam int unsigned OFF_ADDR_VALID = OFF_DATA_VALID + 1,
    localparam int unsigned OFF_DATA       = OFF_ADDR_VALID + 1,
    localparam int unsigned OFF_SIZE       = OFF_DATA + XLEN,
    localparam int unsigned OFF_IMM        = OFF_SIZE + 3,
    localparam int unsigned OFF_BASE       = OFF_IMM + XLEN,
    localparam int unsigned OFF_ID         = OFF_BASE + XLEN,
    localparam int unsigned ENTRY_W        = OFF_ID + ID_W
) (
    input  logic                          clk,
    input  logic                          rst,

    // ------------------------------------------------------------- allocation
    input  logic                          alloc_valid_i,
    output logic                          alloc_ready_o,
    input  mosaic_uop_pkg::uop_id_t       alloc_id_i,
    input  logic [XLEN-1:0]               alloc_base_i,
    input  logic [XLEN-1:0]               alloc_imm_i,
    input  logic [2:0]                    alloc_size_i,
    input  logic                          alloc_addr_valid_i,
    input  logic [XLEN-1:0]               alloc_data_i,
    input  logic                          alloc_data_valid_i,
    input  logic                          alloc2_valid_i = 1'b0,
    output logic                          alloc2_ready_o,
    input  mosaic_uop_pkg::uop_id_t       alloc2_id_i = '0,
    input  logic [XLEN-1:0]               alloc2_base_i = {XLEN{1'b0}},
    input  logic [XLEN-1:0]               alloc2_imm_i = {XLEN{1'b0}},
    input  logic [2:0]                    alloc2_size_i = 3'd0,
    input  logic                          alloc2_addr_valid_i = 1'b0,
    input  logic [XLEN-1:0]               alloc2_data_i = {XLEN{1'b0}},
    input  logic                          alloc2_data_valid_i = 1'b0,

    // ---------------------------------------------------------- late operand
    input  logic                          fill_valid_i,
    input  mosaic_uop_pkg::uop_id_t       fill_id_i,
    input  logic [XLEN-1:0]               fill_base_i,
    input  logic [XLEN-1:0]               fill_imm_i,
    input  logic                          fill_addr_valid_i,
    input  logic [XLEN-1:0]               fill_data_i,
    input  logic                          fill_data_valid_i,
    output logic                          fill_hit_o,
    output logic                          fill_stale_o,
    input  logic                          fill2_valid_i = 1'b0,
    input  mosaic_uop_pkg::uop_id_t       fill2_id_i = '0,
    input  logic [XLEN-1:0]               fill2_base_i = {XLEN{1'b0}},
    input  logic [XLEN-1:0]               fill2_imm_i = {XLEN{1'b0}},
    input  logic                          fill2_addr_valid_i = 1'b0,
    input  logic [XLEN-1:0]               fill2_data_i = {XLEN{1'b0}},
    input  logic                          fill2_data_valid_i = 1'b0,
    output logic                          fill2_hit_o,
    output logic                          fill2_stale_o,

    // ------------------------------------------------------ commit authorisation
    input  logic                          commit_valid_i [0:COMMIT_LANES-1],
    input  mosaic_uop_pkg::uop_id_t       commit_id_i [0:COMMIT_LANES-1],
    output logic                          commit_ok_o [0:COMMIT_LANES-1],
    output logic                          commit_stale_o [0:COMMIT_LANES-1],

    // ------------------------------------------------------------ squash/flush
    input  logic                          squash_valid_i,
    input  logic                          squash_all_i,
    input  logic [ROB_INDEX_W-1:0]        squash_from_index_i,
    input  logic [ROB_INDEX_W-1:0]        squash_tail_index_i,
    input  logic [ROB_GEN_W-1:0]          squash_gen_i,
    input  logic                          pflush_valid_i = 1'b0,
    input  logic [ROB_INDEX_W-1:0]        pflush_head_i = '0,
    input  logic [OCC_W-1:0]              pflush_keep_i = '0,

    // ------------------------------------------------------- downstream memory
    output logic                          drain_req_valid_o,
    input  logic                          drain_req_ready_i,
    output mosaic_uop_pkg::lsu_req_t      drain_req_o,
    input  logic                          drain_rsp_valid_i,
    output logic                          drain_rsp_ready_o,
    /* verilator lint_off UNUSEDSIGNAL */
    input  mosaic_uop_pkg::lsu_rsp_t      drain_rsp_i,
    /* verilator lint_on UNUSEDSIGNAL */

    // --------------------------------------------------- forwarding query (I-035)
    input  logic [XLEN-1:0]               fwd_query_addr_i,
    input  logic [2:0]                    fwd_query_size_i,
    output logic                          fwd_valid_o,
    output logic [XLEN-1:0]               fwd_data_o,
    output logic                          fwd_blocked_o,

    // -------------------------------------------------------------- status
    output logic                          o_drain_inflight,
    output logic [CNT_W-1:0]              o_count,
    output logic [CNT_W-1:0]              o_auth_cnt,
    output logic [ENTRIES-1:0]            o_occ,
    output logic [ENTRIES-1:0]            o_entry_authorised,
    output logic [31:0]                   o_alloc_ctr,
    output logic [31:0]                   o_fill_ctr,
    output logic [31:0]                   o_fill_stale_ctr,
    output logic [31:0]                   o_commit_ctr,
    output logic [31:0]                   o_commit_stale_ctr,
    output logic [31:0]                   o_drain_ctr,
    output logic [31:0]                   o_fault_ctr,
    output logic [31:0]                   o_squash_ctr,
    output logic [31:0]                   o_squash_spared_ctr,
    output logic [XLEN-1:0]               o_last_fault_tval,
    output logic [XLEN-1:0]               o_last_fault_cause,
    output mosaic_uop_pkg::uop_id_t       o_last_fault_id,

    // -------------------------------------------------------- observation
    output logic [ENTRIES*ENTRY_W-1:0]    o_entry_pay
);

  // ------------------------------------------------------------ elaboration
  localparam bit TOO_FEW_ENTRIES    = (ENTRIES < 2);
  localparam bit TOO_FEW_INDEX_BITS = (ROB_INDEX_W < 2);
  localparam bit POW2_ENTRIES       = ((ENTRIES & (ENTRIES - 1)) == 0);
  localparam int unsigned DBL_ENTRIES = 2 * ENTRIES;
  localparam int unsigned CMT_RK_W    = $clog2(COMMIT_LANES + 1);

  generate
    if (TOO_FEW_ENTRIES) begin : g_bad_entries
      mosaic_store_queue_contract_violation u_entries();
    end
    if (TOO_FEW_INDEX_BITS) begin : g_bad_index_bits
      mosaic_store_queue_contract_violation u_index_bits();
    end
    if (COMMIT_LANES < 1 || COMMIT_LANES > 12) begin : g_bad_commit_lanes
      mosaic_store_queue_contract_violation u_commit_lanes();
    end
  endgenerate

  // ------------------------------------------------------------- mutant knobs
`ifdef MOSAIC_SQ_MUTANT_VISIBLE_BEFORE_COMMIT
  localparam bit DRAIN_NEEDS_AUTH     = 1'b0;
`else
  localparam bit DRAIN_NEEDS_AUTH     = 1'b1;
`endif
`ifdef MOSAIC_SQ_MUTANT_EARLY_VISIBILITY
  localparam bit DRAIN_NEEDS_MATERIAL = 1'b0;
`else
  localparam bit DRAIN_NEEDS_MATERIAL = 1'b1;
`endif
`ifdef MOSAIC_SQ_MUTANT_FULL_FLUSH_DROPS_AUTHORISED
  localparam bit SQUASH_SPARES_AUTHORISED = 1'b0;
`else
  localparam bit SQUASH_SPARES_AUTHORISED = 1'b1;
`endif
`ifdef MOSAIC_SQ_MUTANT_ALLOC_DROP_WHEN_FULL
  localparam bit ALLOC_REQUIRES_ROOM  = 1'b0;
`else
  localparam bit ALLOC_REQUIRES_ROOM  = 1'b1;
`endif
`ifdef MOSAIC_SQ_MUTANT_DRAIN_DUPLICATE
  localparam bit DRAIN_REMOVES_ENTRY  = 1'b0;
`else
  localparam bit DRAIN_REMOVES_ENTRY  = 1'b1;
`endif
`ifdef MOSAIC_SQ_MUTANT_COMMIT_OUT_OF_ORDER
  localparam bit COMMIT_NAMES_NEXT    = 1'b0;
`else
  localparam bit COMMIT_NAMES_NEXT    = 1'b1;
`endif
`ifdef MOSAIC_SQ_MUTANT_DRAIN_OUT_OF_ORDER
  localparam bit DRAIN_OOO_MUTANT     = 1'b1;
`else
  localparam bit DRAIN_OOO_MUTANT     = 1'b0;
`endif

  // ----------------------------------------------------------------- entry
  // Pre-computes and stores `ea = base + imm` once at alloc/fill, saving 64 FFs
  // per slot and eliminating 16/24x 64-bit adders in SQ and LQ forwarding paths.
  typedef struct packed {
    mosaic_uop_pkg::uop_id_t id;
    logic [XLEN-1:0]         ea;
    logic [2:0]              size;
    logic [XLEN-1:0]         data;
    logic                    addr_valid;
    logic                    data_valid;
    logic                    is_dev;
  } sq_entry_t;

  // ------------------------------------------------------- ring index helpers
  function automatic logic [IDX_W-1:0] SqNextIdx(input logic [IDX_W-1:0] idx);
    begin
      if (POW2_ENTRIES) begin
        SqNextIdx = idx + IDX_W'(1);
      end else begin
        SqNextIdx = (idx == IDX_W'(ENTRIES - 1)) ? {IDX_W{1'b0}} : (idx + IDX_W'(1));
      end
    end
  endfunction

  function automatic logic [IDX_W-1:0] SqWrapSum(
      input logic [IDX_W-1:0] base_idx,
      input logic [CNT_W-1:0] delta
  );
    logic [CNT_W:0] sum_v;
    begin
      if (POW2_ENTRIES) begin
        SqWrapSum = base_idx + delta[IDX_W-1:0];
      end else begin
        sum_v     = {1'b0, CNT_W'(base_idx)} + {1'b0, delta};
        SqWrapSum = (sum_v >= (CNT_W + 1)'(ENTRIES))
                    ? IDX_W'(sum_v - (CNT_W + 1)'(ENTRIES))
                    : sum_v[IDX_W-1:0];
      end
    end
  endfunction

  function automatic logic [IDX_W-1:0] SqDistFromHead(
      input logic [IDX_W-1:0] p_idx,
      input logic [IDX_W-1:0] h_idx
  );
    begin
      if (POW2_ENTRIES) begin
        SqDistFromHead = p_idx - h_idx;
      end else if (p_idx >= h_idx) begin
        SqDistFromHead = p_idx - h_idx;
      end else begin
        SqDistFromHead = IDX_W'((CNT_W'(ENTRIES) - CNT_W'(h_idx)) + CNT_W'(p_idx));
      end
    end
  endfunction

  // Balanced O(log2 N) inclusive prefix-OR (out[p] = |m[p:0]).
  function automatic logic [ENTRIES-1:0] sq_prefix_or_incl(
      input logic [ENTRIES-1:0] m
  );
    logic [ENTRIES-1:0] stg_v;
    begin
      stg_v = m;
      for (int unsigned s = 0; s < IDX_W; s++) begin
        int unsigned step;
        step  = 1 << s;
        stg_v = stg_v | (stg_v << step);
      end
      sq_prefix_or_incl = stg_v;
    end
  endfunction

  function automatic logic [ENTRIES-1:0] SqRotMaskByHead(
      input logic [ENTRIES-1:0] phys_m,
      input logic [IDX_W-1:0]   h_idx
  );
    logic [DBL_ENTRIES-1:0] stg_v, nxt_v;
    begin
      for (int unsigned k = 0; k < DBL_ENTRIES; k++) begin
        stg_v[k] = (k < ENTRIES) ? phys_m[k] : phys_m[k - ENTRIES];
      end
      for (int unsigned s = 0; s < IDX_W; s++) begin
        int unsigned step;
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
      SqRotMaskByHead = stg_v[ENTRIES-1:0];
    end
  endfunction

  // Word-aligned 2-dword byte-coverage mask.
  function automatic logic [15:0] sq_access_masks(input logic [2:0] off,
                                                  input logic [2:0] sz);
    logic [7:0] base_m;
    begin
      case (sz)
        mosaic_pkg::SZ_BYTE: base_m = 8'h01;
        mosaic_pkg::SZ_HALF: base_m = 8'h03;
        mosaic_pkg::SZ_WORD: base_m = 8'h0f;
        default:             base_m = 8'hff;
      endcase
      sq_access_masks = {8'd0, base_m} << off;
    end
  endfunction

  // Balanced O(log2 N) lowest-index-wins priority encoder.
  function automatic void sq_pick_first(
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

  // Balanced O(log2 N) highest-index-wins priority encoder.
  function automatic void sq_pick_last(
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

  // Circular oldest-first picker directly on stationary physical indices using
  // the registered `ge_head_q` thermometer (no rotator, no wrap adder).
  function automatic void sq_pick_first_circ(
      input  logic [ENTRIES-1:0] phys_m,
      input  logic [ENTRIES-1:0] ge_head_m,
      output logic               found,
      output logic [IDX_W-1:0]   phys_idx
  );
    logic             hi_f, lo_f;
    logic [IDX_W-1:0] hi_i, lo_i;
    begin
      sq_pick_first(phys_m & ge_head_m,  hi_f, hi_i);
      sq_pick_first(phys_m & ~ge_head_m, lo_f, lo_i);
      found    = hi_f || lo_f;
      phys_idx = hi_f ? hi_i : lo_i;
    end
  endfunction

  // Circular youngest-first picker directly on stationary physical indices.
  function automatic void sq_pick_last_circ(
      input  logic [ENTRIES-1:0] phys_m,
      input  logic [ENTRIES-1:0] ge_head_m,
      output logic               found,
      output logic [IDX_W-1:0]   phys_idx
  );
    logic             hi_f, lo_f;
    logic [IDX_W-1:0] hi_i, lo_i;
    begin
      sq_pick_last(phys_m & ~ge_head_m, lo_f, lo_i);
      sq_pick_last(phys_m & ge_head_m,  hi_f, hi_i);
      found    = lo_f || hi_f;
      phys_idx = lo_f ? lo_i : hi_i;
    end
  endfunction

  // Balanced O(log2 N) popcount over ENTRIES bits.
  function automatic logic [CNT_W-1:0] sq_popcount(input logic [ENTRIES-1:0] bits);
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
      sq_popcount = lvl[0];
    end
  endfunction

  // ------------------------------------------------------------------ state
  sq_entry_t          ent_q [0:ENTRIES-1];
  logic [IDX_W-1:0]   head_q, head1_q, tail_q;
  logic [ENTRIES-1:0] head_oh_q;
  logic [ENTRIES-1:0] ge_head_q;
  logic [CNT_W-1:0]   count_q;
  logic [CNT_W-1:0]   auth_cnt_q;
  logic [ENTRIES-1:0] slot_valid_q;
  logic [ENTRIES-1:0] auth_phys_q;

  logic                    drain_inflight_q;
  mosaic_uop_pkg::uop_id_t drain_id_q;
  logic                    drain_slot_free_c;
`ifdef MOSAIC_SQ_MUTANT_INFLIGHT_LIMIT_OFF
  assign drain_slot_free_c = 1'b1;
`else
  assign drain_slot_free_c = !drain_inflight_q;
`endif
  assign o_drain_inflight = drain_inflight_q;

  // ------------------------------------------------------------- counters
  logic [31:0]             alloc_ctr_q, fill_ctr_q, fill_stale_ctr_q;
  logic [31:0]             commit_ctr_q, commit_stale_ctr_q;
  logic [31:0]             drain_ctr_q, fault_ctr_q;
  logic [31:0]             squash_ctr_q, squash_spared_ctr_q;
  logic [XLEN-1:0]         last_fault_tval_q, last_fault_cause_q;
  mosaic_uop_pkg::uop_id_t last_fault_id_q;

  // ----------------------------------------- logical barrel-rotated readout
  // Explicit IDX_W-stage barrel rotator maps stationary `ent_q` into logical
  // oldest-first order (`0 .. count_q - 1`) in O(N log N) 2:1 muxes without
  // ever shifting `ent_q` FFs on drain, alloc, or suffix squash.
  sq_entry_t          log_ent_c [0:ENTRIES-1];
  logic [ENTRIES-1:0] resident_c;
  logic [ENTRIES-1:0] auth_c;

  always_comb begin : p_log_barrel_rot
    sq_entry_t stg_e [0:DBL_ENTRIES-1];
    sq_entry_t nxt_e [0:DBL_ENTRIES-1];
    for (int unsigned k = 0; k < DBL_ENTRIES; k++) begin
      stg_e[k] = (k < ENTRIES) ? ent_q[k] : ent_q[k - ENTRIES];
    end
    for (int unsigned s = 0; s < IDX_W; s++) begin
      int unsigned step;
      step = 1 << s;
      for (int unsigned k = 0; k < DBL_ENTRIES; k++) begin
        if (head_q[s]) begin
          nxt_e[k] = ((k + step) < DBL_ENTRIES) ? stg_e[k + step] : '0;
        end else begin
          nxt_e[k] = stg_e[k];
        end
      end
      for (int unsigned k = 0; k < DBL_ENTRIES; k++) begin
        stg_e[k] = nxt_e[k];
      end
    end
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      log_ent_c[i]  = stg_e[i];
      resident_c[i] = (CNT_W'(i) < count_q);
      auth_c[i]     = (CNT_W'(i) < auth_cnt_q);
    end
  end

  // -------------------------------------------------------------- the squash
  logic [ROB_INDEX_W-1:0] squash_win_len_c;
  assign squash_win_len_c = squash_tail_index_i - squash_from_index_i;

  function automatic logic [OCC_W-1:0] SqRobDistFromHead(
      input logic [ROB_INDEX_W-1:0] idx,
      input logic [ROB_INDEX_W-1:0] head
  );
    begin
      if (((ROB_ENTRIES & (ROB_ENTRIES - 1)) == 0) && (ROB_ENTRIES == (1 << ROB_INDEX_W))) begin
        SqRobDistFromHead = {1'b0, (idx - head)};
      end else if (idx >= head) begin
        SqRobDistFromHead = OCC_W'(idx) - OCC_W'(head);
      end else begin
        SqRobDistFromHead = (OCC_W'(ROB_ENTRIES) - OCC_W'(head)) + OCC_W'(idx);
      end
    end
  endfunction

  // Evaluate squash/pflush directly on stationary physical `ent_q[p].id` and
  // `auth_phys_q[p]` to avoid waiting on the 152b `p_log_barrel_rot` rotator.
  logic [ENTRIES-1:0] squash_match_phys_c;
  logic [ENTRIES-1:0] squash_spared_phys_c;
  logic [ENTRIES-1:0] squash_drop_phys_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [ENTRIES-1:0] squash_drop_c;
  /* verilator lint_on UNUSEDSIGNAL */
  always_comb begin : p_squash_eval
    for (int unsigned p = 0; p < ENTRIES; p++) begin
      squash_match_phys_c[p] = slot_valid_q[p] &&
                               ((squash_valid_i &&
                                 (squash_all_i ||
                                  ((ent_q[p].id.rob_gen == squash_gen_i) &&
                                   ((ent_q[p].id.rob_index - squash_from_index_i) <
                                    squash_win_len_c)))) ||
                                (pflush_valid_i &&
                                 (SqRobDistFromHead(ent_q[p].id.rob_index, pflush_head_i) >=
                                  pflush_keep_i)));
      squash_spared_phys_c[p] = SQUASH_SPARES_AUTHORISED &&
                                squash_match_phys_c[p] && auth_phys_q[p];
      squash_drop_phys_c[p]   = squash_match_phys_c[p] && !squash_spared_phys_c[p];
    end
    // Logical-order drop mask (consumed only by non-shipping mutant fallbacks;
    // pruned automatically in shipping synthesis).
    squash_drop_c = SqRotMaskByHead(squash_drop_phys_c, head_q);
  end

  logic [CNT_W-1:0] squash_drop_cnt_c;
  logic [CNT_W-1:0] squash_spared_cnt_c;
  assign squash_drop_cnt_c   = sq_popcount(squash_drop_phys_c);
  assign squash_spared_cnt_c = sq_popcount(squash_spared_phys_c);

  // ------------------------------------------------------- allocation accept
  logic alloc_room_c, alloc2_room_c;
  assign alloc_room_c   = (count_q < CNT_W'(ENTRIES)) || !ALLOC_REQUIRES_ROOM;
  assign alloc2_room_c  = (count_q < CNT_W'(ENTRIES - 1)) || !ALLOC_REQUIRES_ROOM;
  assign alloc_ready_o  = alloc_room_c && !pflush_valid_i;
  assign alloc2_ready_o = alloc2_room_c && !pflush_valid_i;
  logic alloc_ok_c, alloc2_ok_c;
  assign alloc_ok_c  = alloc_valid_i && alloc_room_c && !pflush_valid_i;
  assign alloc2_ok_c = alloc2_valid_i && alloc2_room_c && !pflush_valid_i;

  sq_entry_t alloc_entry_c, alloc2_entry_c;
  always_comb begin : p_alloc_entry
    logic [XLEN-1:0] a1_ea_v, a2_ea_v;
    a1_ea_v                  = alloc_base_i + alloc_imm_i;
    alloc_entry_c.id         = alloc_id_i;
    alloc_entry_c.ea         = a1_ea_v;
    alloc_entry_c.size       = alloc_size_i;
    alloc_entry_c.data       = alloc_data_i;
    alloc_entry_c.addr_valid = alloc_addr_valid_i;
    alloc_entry_c.data_valid = alloc_data_valid_i;
    alloc_entry_c.is_dev     = mosaic_uop_pkg::is_device_addr(a1_ea_v);

    a2_ea_v                   = alloc2_base_i + alloc2_imm_i;
    alloc2_entry_c.id         = alloc2_id_i;
    alloc2_entry_c.ea         = a2_ea_v;
    alloc2_entry_c.size       = alloc2_size_i;
    alloc2_entry_c.data       = alloc2_data_i;
    alloc2_entry_c.addr_valid = alloc2_addr_valid_i;
    alloc2_entry_c.data_valid = alloc2_data_valid_i;
    alloc2_entry_c.is_dev     = mosaic_uop_pkg::is_device_addr(a2_ea_v);
  end

  // ------------------------------------------------------------------ the fill
  // Evaluate ID matches directly in physical `ent_q` slots and resolve circular
  // oldest-first priority using registered `ge_head_q` (no rotator/wrap adder).
  logic             fill_found_c, fill2_found_c;
  logic [IDX_W-1:0] fill_phys_idx_c, fill2_phys_idx_c;
  always_comb begin : p_fill_match
    logic [ENTRIES-1:0] phys_any1_m, phys_need1_m, phys_any2_m, phys_need2_m;
    logic               fill_need_found_v, fill2_need_found_v;
    logic [IDX_W-1:0]   fill_need_idx_v, fill2_need_idx_v;
    logic               fill_any_found_v, fill2_any_found_v;
    logic [IDX_W-1:0]   fill_any_idx_v, fill2_any_idx_v;
    for (int unsigned p = 0; p < ENTRIES; p++) begin
      logic m1_v, m2_v;
      m1_v            = slot_valid_q[p] && mosaic_uop_pkg::uop_id_eq(ent_q[p].id, fill_id_i);
      m2_v            = slot_valid_q[p] && mosaic_uop_pkg::uop_id_eq(ent_q[p].id, fill2_id_i);
      phys_any1_m[p]  = m1_v;
      phys_need1_m[p] = m1_v && ((fill_addr_valid_i && !ent_q[p].addr_valid) ||
                                 (fill_data_valid_i && !ent_q[p].data_valid));
      phys_any2_m[p]  = m2_v;
      phys_need2_m[p] = m2_v && ((fill2_addr_valid_i && !ent_q[p].addr_valid) ||
                                 (fill2_data_valid_i && !ent_q[p].data_valid));
    end

    sq_pick_first_circ(phys_need1_m, ge_head_q, fill_need_found_v,  fill_need_idx_v);
    sq_pick_first_circ(phys_any1_m,  ge_head_q, fill_any_found_v,   fill_any_idx_v);
    sq_pick_first_circ(phys_need2_m, ge_head_q, fill2_need_found_v, fill2_need_idx_v);
    sq_pick_first_circ(phys_any2_m,  ge_head_q, fill2_any_found_v,  fill2_any_idx_v);

    fill_found_c     = fill_need_found_v  ? 1'b1             : fill_any_found_v;
    fill_phys_idx_c  = fill_need_found_v  ? fill_need_idx_v  : fill_any_idx_v;
    fill2_found_c    = fill2_need_found_v ? 1'b1             : fill2_any_found_v;
    fill2_phys_idx_c = fill2_need_found_v ? fill2_need_idx_v : fill2_any_idx_v;
  end

  assign fill_hit_o    = fill_valid_i && fill_found_c;
  assign fill_stale_o  = fill_valid_i && !fill_found_c;
  assign fill2_hit_o   = fill2_valid_i && fill2_found_c;
  assign fill2_stale_o = fill2_valid_i && !fill2_found_c;
  logic fill_apply_c, fill2_apply_c;
  assign fill_apply_c  = fill_valid_i && fill_found_c;
  assign fill2_apply_c = fill2_valid_i && fill2_found_c;

  logic [XLEN-1:0] fill_ea_c, fill2_ea_c;
  logic            fill_is_dev_c, fill2_is_dev_c;
  assign fill_ea_c      = fill_base_i  + fill_imm_i;
  assign fill_is_dev_c  = mosaic_uop_pkg::is_device_addr(fill_ea_c);
  assign fill2_ea_c     = fill2_base_i + fill2_imm_i;
  assign fill2_is_dev_c = mosaic_uop_pkg::is_device_addr(fill2_ea_c);

  sq_entry_t ent_filled_phys_c [0:ENTRIES-1];
  always_comb begin : p_ent_filled_phys
    for (int unsigned p = 0; p < ENTRIES; p++) begin
      ent_filled_phys_c[p] = ent_q[p];
      if (fill_apply_c && (fill_phys_idx_c == IDX_W'(p))) begin
        if (fill_addr_valid_i) begin
          ent_filled_phys_c[p].ea     = fill_ea_c;
          ent_filled_phys_c[p].is_dev = fill_is_dev_c;
        end
        if (fill_data_valid_i) begin
          ent_filled_phys_c[p].data = fill_data_i;
        end
        ent_filled_phys_c[p].addr_valid = ent_q[p].addr_valid || fill_addr_valid_i;
        ent_filled_phys_c[p].data_valid = ent_q[p].data_valid || fill_data_valid_i;
      end
      if (fill2_apply_c && (fill2_phys_idx_c == IDX_W'(p))) begin
        if (fill2_addr_valid_i) begin
          ent_filled_phys_c[p].ea     = fill2_ea_c;
          ent_filled_phys_c[p].is_dev = fill2_is_dev_c;
        end
        if (fill2_data_valid_i) begin
          ent_filled_phys_c[p].data = fill2_data_i;
        end
        ent_filled_phys_c[p].addr_valid = ent_filled_phys_c[p].addr_valid || fill2_addr_valid_i;
        ent_filled_phys_c[p].data_valid = ent_filled_phys_c[p].data_valid || fill2_data_valid_i;
      end
    end
  end

  // ---------------------------------------------------------------- the drain
  logic             drain_found_c;
  logic [IDX_W-1:0] drain_log_idx_c;
  /* verilator lint_off UNUSEDSIGNAL */
  sq_entry_t        drain_ent_c;
  /* verilator lint_on UNUSEDSIGNAL */
`ifdef MOSAIC_SQ_MUTANT_DRAIN_OUT_OF_ORDER
  always_comb begin
    drain_found_c   = 1'b0;
    drain_log_idx_c = {IDX_W{1'b0}};
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      if (resident_c[i] && auth_c[i] && log_ent_c[i].addr_valid && log_ent_c[i].data_valid) begin
        drain_found_c   = 1'b1;
        drain_log_idx_c = IDX_W'(i);
      end
    end
    drain_ent_c = log_ent_c[drain_log_idx_c];
  end
  assign drain_req_valid_o = drain_found_c && !squash_drop_c[drain_log_idx_c] && drain_slot_free_c;
`else
  logic [ENTRIES-1:0] phys_mat_ready_c;
  always_comb begin : p_phys_mat_ready
    for (int unsigned p = 0; p < ENTRIES; p++) begin
      phys_mat_ready_c[p] = ent_q[p].addr_valid && ent_q[p].data_valid;
    end
  end
  logic head_mat_ready_c, head_squash_drop_c;
  assign head_mat_ready_c  = |(head_oh_q & phys_mat_ready_c);
  assign head_squash_drop_c = |(head_oh_q & squash_drop_phys_c);
  assign drain_found_c     = (count_q != {CNT_W{1'b0}});
  assign drain_log_idx_c   = {IDX_W{1'b0}};
  assign drain_ent_c       = ent_q[head_q];
  assign drain_req_valid_o = drain_found_c &&
                             (DRAIN_NEEDS_AUTH
                                ? (auth_cnt_q != {CNT_W{1'b0}})
                                : 1'b1) &&
                             (DRAIN_NEEDS_MATERIAL
                                ? head_mat_ready_c
                                : 1'b1) &&
                             !head_squash_drop_c && drain_slot_free_c;
`endif

  always_comb begin : p_drain_req
    drain_req_o.id         = drain_ent_c.id;
    drain_req_o.we         = 1'b1;
    drain_req_o.base       = drain_ent_c.ea;
    drain_req_o.imm        = {XLEN{1'b0}};
    drain_req_o.size       = drain_ent_c.size;
    drain_req_o.signed_    = 1'b0;
    drain_req_o.store_data = drain_ent_c.data;
    drain_req_o.is_amo     = 1'b0;
    drain_req_o.amo_op     = mosaic_pkg::AMO_ADD;
    drain_req_o.aq         = 1'b0;
    drain_req_o.rl         = 1'b0;
    drain_req_o.is_lr      = 1'b0;
    drain_req_o.is_sc      = 1'b0;
  end

  logic drain_accept_c;
  assign drain_accept_c = drain_req_valid_o && drain_req_ready_i;

  logic drain_removes_c;
  assign drain_removes_c = DRAIN_REMOVES_ENTRY && drain_accept_c;

  assign drain_rsp_ready_o = 1'b1;
  logic drain_rsp_c;
  assign drain_rsp_c = drain_rsp_valid_i && drain_rsp_ready_o && drain_inflight_q &&
                       mosaic_uop_pkg::uop_id_eq(drain_id_q, drain_rsp_i.id);

  // -------------------------------------- parallel commit-authorisation matrix
  // Pre-fetches the `COMMIT_LANES` consecutive candidate IDs at `auth_cnt_q + s`
  // directly from `ent_q`, evaluates the `COMMIT_LANES x COMMIT_LANES` match
  // matrix in parallel, and resolves lane acceptance with 1-bit selectors.
  localparam int unsigned CMT_MAT_W = 1 << CMT_RK_W;
  logic                    commit_ok_c [0:COMMIT_LANES-1];
  /* verilator lint_off UNUSEDSIGNAL */
  logic [IDX_W-1:0]        commit_idx_c [0:COMMIT_LANES-1];
  logic [CNT_W-1:0]        commit_watermark_c;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [CMT_RK_W-1:0]     commit_inc_c;
  logic [31:0]             commit_count_c;
  logic [31:0]             commit_stale_count_c;
  logic [COMMIT_LANES-1:0] cand_v_c;
  logic [COMMIT_LANES-1:0] cand_drop_c;

  always_comb begin : p_commit_matrix
    mosaic_uop_pkg::uop_id_t cand_id_v [0:COMMIT_LANES-1];
    logic [CMT_MAT_W-1:0]    match_mat [0:COMMIT_LANES-1];
    logic [CMT_RK_W-1:0]     rk_v;
    logic                    found_v;

    cand_v_c    = '0;
    cand_drop_c = '0;
    found_v     = 1'b0;
    for (int unsigned s = 0; s < COMMIT_LANES; s++) begin
      logic [CNT_W:0]   c_pos_v;
      logic [IDX_W-1:0] c_phys_v;
      c_pos_v       = {1'b0, auth_cnt_q} + (CNT_W + 1)'(s);
      cand_v_c[s]   = (c_pos_v < {1'b0, count_q});
      c_phys_v      = SqWrapSum(head_q, cand_v_c[s] ? c_pos_v[CNT_W-1:0] : {CNT_W{1'b0}});
      cand_id_v[s]  = ent_q[c_phys_v].id;
      cand_drop_c[s]= cand_v_c[s] &&
                      (squash_drop_phys_c[c_phys_v] ||
                       (drain_removes_c && (c_pos_v[IDX_W-1:0] == drain_log_idx_c)));
    end

    for (int unsigned lane = 0; lane < COMMIT_LANES; lane++) begin
      match_mat[lane] = '0;
      for (int unsigned s = 0; s <= lane; s++) begin
        match_mat[lane][s] = commit_valid_i[lane] && cand_v_c[s] &&
                             mosaic_uop_pkg::uop_id_eq(cand_id_v[s], commit_id_i[lane]);
      end
    end

    rk_v                 = '0;
    commit_watermark_c   = auth_cnt_q;
    commit_count_c       = 32'd0;
    commit_stale_count_c = 32'd0;
    for (int unsigned lane = 0; lane < COMMIT_LANES; lane++) begin
      commit_ok_c[lane]  = 1'b0;
      commit_idx_c[lane] = '0;
      if (COMMIT_NAMES_NEXT) begin
        commit_ok_c[lane]  = match_mat[lane][rk_v];
        commit_idx_c[lane] = IDX_W'(auth_cnt_q + CNT_W'(rk_v));
        if (commit_ok_c[lane]) begin
          rk_v = rk_v + CMT_RK_W'(1);
        end
      end else begin
        found_v = 1'b0;
        for (int unsigned i = 0; i < ENTRIES; i++) begin
          if (!found_v && resident_c[i] &&
              (CNT_W'(i) >= commit_watermark_c) &&
              mosaic_uop_pkg::uop_id_eq(log_ent_c[i].id, commit_id_i[lane])) begin
            found_v            = 1'b1;
            commit_idx_c[lane] = IDX_W'(i);
          end
        end
        commit_ok_c[lane] = commit_valid_i[lane] && found_v;
      end
      commit_ok_o[lane]    = commit_ok_c[lane];
      commit_stale_o[lane] = commit_valid_i[lane] && !commit_ok_c[lane];
      if (commit_ok_c[lane]) begin
        commit_watermark_c = commit_watermark_c + CNT_W'(1);
        commit_count_c     = commit_count_c + 32'd1;
      end
      if (commit_stale_o[lane]) begin
        commit_stale_count_c = commit_stale_count_c + 32'd1;
      end
    end
    commit_inc_c = rk_v;
  end

  // ------------------------------------------------------------- next state
  logic [CNT_W-1:0]   kept_cnt_c;
  logic [CNT_W-1:0]   next_count_c;
  logic [CNT_W-1:0]   next_auth_cnt_c;
  logic [IDX_W-1:0]   head_next_c;
  logic [IDX_W-1:0]   head1_next_c;
  logic [ENTRIES-1:0] head_oh_next_c;
  logic [ENTRIES-1:0] ge_head_next_c;
  logic [IDX_W-1:0]   tail_next_c;
  logic [ENTRIES-1:0] slot_valid_next_c;
  logic [ENTRIES-1:0] auth_phys_next_c;
  logic [ENTRIES-1:0] ent_we_c;
  sq_entry_t          ent_wdata_c [0:ENTRIES-1];

  always_comb begin : p_ring_next
    logic               head_adv_c;
    logic               any_non_head_drop_c;
    logic [CNT_W-1:0]   kept_no_drain_v;
    logic [CNT_W-1:0]   next_cnt_nodrn_v;
    logic [IDX_W-1:0]   tail_after_keep_v;
    logic [IDX_W-1:0]   alloc_base_ptr_v;
    logic               a1_en_v, a2_en_v;
    logic [CNT_W-1:0]   cnt_after_a1_v;
    logic [IDX_W-1:0]   a1_phys_v, a2_phys_v;
    logic [CNT_W-1:0]   old_auth_kept_v, new_auth_kept_v;
    logic [ENTRIES-1:0] keep_log_v;
    logic [ENTRIES-1:0] auth_next_m, lead_auth_m;
    logic               earlier_unauth_v;
    logic [ENTRIES-1:0] ge_head1_m;
    logic [IDX_W-1:0]   dist_next_c [0:ENTRIES-1];
    logic [IDX_W-1:0]   drain_phys_idx_v;
    logic [ENTRIES-1:0] hole_phys_m;
    logic [ENTRIES-1:0] hi_pref_m, lo_pref_m;
    logic               hi_any_v;
    logic [ENTRIES-1:0] hole_seen_phys_m;
    logic [ENTRIES-1:0] shift_pull_phys_m;
    logic               is_a1_v, is_a2_v, is_f1_v, is_f2_v, is_sh_v;

    // Drain always targets a resident, non-squashed entry, so kept_cnt_c is
    // exact without waiting on `drain_removes_c -> keep_log -> sq_popcount`.
    kept_no_drain_v = count_q - squash_drop_cnt_c;
    kept_cnt_c      = drain_removes_c ? (kept_no_drain_v - CNT_W'(1)) : kept_no_drain_v;

    // Advance head_q only when logical entry 0 drains normally; when the queue
    // empties via squash, rewinding tail_q onto head_q resets the ring cleanly.
    head_adv_c     = drain_removes_c && (drain_log_idx_c == {IDX_W{1'b0}});
    head_next_c    = head_adv_c ? head1_q : head_q;
    head1_next_c   = head_adv_c ? SqNextIdx(head1_q) : head1_q;
    head_oh_next_c = head_adv_c ? {head_oh_q[ENTRIES-2:0], head_oh_q[ENTRIES-1]} : head_oh_q;
    for (int unsigned p = 0; p < ENTRIES; p++) begin
      ge_head1_m[p]  = (IDX_W'(p) >= head1_q);
      dist_next_c[p] = head_adv_c ? SqDistFromHead(IDX_W'(p), head1_q)
                                  : SqDistFromHead(IDX_W'(p), head_q);
    end
    ge_head_next_c = head_adv_c ? ge_head1_m : ge_head_q;

    if (!DRAIN_OOO_MUTANT) begin
      // When head_adv_c=1: head_next_c=head_q+1 and kept_cnt_c=kept_no_drain_v-1,
      // so (head_next_c + kept_cnt_c) mod ENTRIES == (head_q + kept_no_drain_v) mod ENTRIES.
      tail_after_keep_v = SqWrapSum(head_q, kept_no_drain_v);
    end else begin
      tail_after_keep_v = SqWrapSum(head_next_c, kept_cnt_c);
    end
    any_non_head_drop_c = squash_valid_i || pflush_valid_i || DRAIN_OOO_MUTANT;
    alloc_base_ptr_v    = any_non_head_drop_c ? tail_after_keep_v : tail_q;

    cnt_after_a1_v   = '0;
    next_cnt_nodrn_v = '0;
    if (ALLOC_REQUIRES_ROOM) begin
      a1_en_v          = alloc_ok_c;
      a2_en_v          = alloc2_ok_c;
      next_cnt_nodrn_v = kept_no_drain_v + CNT_W'(a1_en_v) + CNT_W'(a2_en_v);
      next_count_c     = drain_removes_c ? (next_cnt_nodrn_v - CNT_W'(1)) : next_cnt_nodrn_v;
    end else begin
      a1_en_v        = alloc_ok_c  && (kept_cnt_c < CNT_W'(ENTRIES));
      cnt_after_a1_v = kept_cnt_c  + CNT_W'(a1_en_v);
      a2_en_v        = alloc2_ok_c && (cnt_after_a1_v < CNT_W'(ENTRIES));
      next_count_c   = cnt_after_a1_v + CNT_W'(a2_en_v);
    end

    a1_phys_v   = alloc_base_ptr_v;
    a2_phys_v   = a1_en_v ? SqNextIdx(alloc_base_ptr_v) : alloc_base_ptr_v;
    tail_next_c = a2_en_v ? SqNextIdx(a2_phys_v)
                : (a1_en_v ? SqNextIdx(a1_phys_v) : tail_after_keep_v);

    // O(1) leading-authorised watermark update in shipping configuration.
    old_auth_kept_v  = auth_cnt_q - CNT_W'(head_adv_c && (auth_cnt_q != {CNT_W{1'b0}}));
    new_auth_kept_v  = '0;
    keep_log_v       = '0;
    auth_next_m      = '0;
    lead_auth_m      = '0;
    earlier_unauth_v = 1'b0;
    if (COMMIT_NAMES_NEXT && SQUASH_SPARES_AUTHORISED && !DRAIN_OOO_MUTANT) begin
      for (int unsigned s = 0; s < COMMIT_LANES; s++) begin
        if ((CMT_RK_W'(s) < commit_inc_c) && !cand_drop_c[s]) begin
          new_auth_kept_v = new_auth_kept_v + CNT_W'(1);
        end
      end
      next_auth_cnt_c = old_auth_kept_v + new_auth_kept_v;
    end else begin
      for (int unsigned i = 0; i < ENTRIES; i++) begin
        keep_log_v[i] = resident_c[i] && !squash_drop_c[i] &&
                        !(drain_removes_c && (IDX_W'(i) == drain_log_idx_c));
        if (COMMIT_NAMES_NEXT) begin
          auth_next_m[i] = (CNT_W'(i) < commit_watermark_c);
        end else begin
          auth_next_m[i] = auth_c[i];
          for (int unsigned lane = 0; lane < COMMIT_LANES; lane++) begin
            auth_next_m[i] = auth_next_m[i] ||
                             (commit_ok_c[lane] && (IDX_W'(i) == commit_idx_c[lane]));
          end
        end
        lead_auth_m[i] = keep_log_v[i] && auth_next_m[i] && !earlier_unauth_v;
        if (keep_log_v[i] && !auth_next_m[i]) earlier_unauth_v = 1'b1;
      end
      next_auth_cnt_c = sq_popcount(lead_auth_m);
    end

    // Detect single-slot interior hole in O(log2 N) using circular prefix-OR
    // on physical slots (replaces the 16-stage linear ripple + scatter mux).
    drain_phys_idx_v  = DRAIN_OOO_MUTANT ? SqWrapSum(head_q, CNT_W'(drain_log_idx_c)) : head_q;
    hole_phys_m       = '0;
    hi_pref_m         = '0;
    lo_pref_m         = '0;
    hi_any_v          = 1'b0;
    hole_seen_phys_m  = '0;
    shift_pull_phys_m = '0;
    if ((squash_valid_i && !squash_all_i) || DRAIN_OOO_MUTANT) begin
      for (int unsigned p = 0; p < ENTRIES; p++) begin
        hole_phys_m[p] = squash_drop_phys_c[p] ||
                         (DRAIN_OOO_MUTANT && drain_removes_c && !head_adv_c &&
                          (IDX_W'(p) == drain_phys_idx_v));
      end
      hi_pref_m = sq_prefix_or_incl(hole_phys_m & ge_head_q);
      lo_pref_m = sq_prefix_or_incl(hole_phys_m & ~ge_head_q);
      hi_any_v  = hi_pref_m[ENTRIES-1];
      for (int unsigned p = 0; p < ENTRIES; p++) begin
        hole_seen_phys_m[p]  = ge_head_q[p] ? hi_pref_m[p] : (hi_any_v || lo_pref_m[p]);
        shift_pull_phys_m[p] = hole_seen_phys_m[p] && (CNT_W'(dist_next_c[p]) < kept_cnt_c);
      end
    end

    if (!any_non_head_drop_c) begin
      slot_valid_next_c = slot_valid_q;
      if (head_adv_c) slot_valid_next_c[head_q]    = 1'b0;
      if (a1_en_v)    slot_valid_next_c[a1_phys_v] = 1'b1;
      if (a2_en_v)    slot_valid_next_c[a2_phys_v] = 1'b1;
    end else begin
      for (int unsigned p = 0; p < ENTRIES; p++) begin
        slot_valid_next_c[p] = (CNT_W'(dist_next_c[p]) < next_count_c);
      end
    end
    for (int unsigned p = 0; p < ENTRIES; p++) begin
      auth_phys_next_c[p] = (CNT_W'(dist_next_c[p]) < next_auth_cnt_c);
    end

    ent_we_c = '0;
    is_a1_v  = 1'b0;
    is_a2_v  = 1'b0;
    is_f1_v  = 1'b0;
    is_f2_v  = 1'b0;
    is_sh_v  = 1'b0;
    for (int unsigned p = 0; p < ENTRIES; p++) begin
      is_a1_v = a1_en_v && (a1_phys_v == IDX_W'(p));
      is_a2_v = a2_en_v && (a2_phys_v == IDX_W'(p));
      is_f1_v = fill_apply_c  && (fill_phys_idx_c  == IDX_W'(p));
      is_f2_v = fill2_apply_c && (fill2_phys_idx_c == IDX_W'(p));
      is_sh_v = shift_pull_phys_m[p];

      ent_we_c[p] = is_a1_v || is_a2_v || is_sh_v || is_f1_v || is_f2_v;
      if (is_a1_v) begin
        ent_wdata_c[p] = alloc_entry_c;
      end else if (is_a2_v) begin
        ent_wdata_c[p] = alloc2_entry_c;
      end else if (is_sh_v) begin
        ent_wdata_c[p] = ent_filled_phys_c[SqNextIdx(IDX_W'(p))];
      end else begin
        ent_wdata_c[p] = ent_filled_phys_c[p];
      end
    end
  end

  // ------------------------------------------------------------- outputs
  assign o_count    = count_q;
  assign o_auth_cnt = auth_cnt_q;

  always_comb begin : p_occ_out
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      o_occ[i]              = resident_c[i];
      o_entry_authorised[i] = resident_c[i] && auth_c[i];
    end
  end

  assign o_alloc_ctr         = alloc_ctr_q;
  assign o_fill_ctr          = fill_ctr_q;
  assign o_fill_stale_ctr    = fill_stale_ctr_q;
  assign o_commit_ctr        = commit_ctr_q;
  assign o_commit_stale_ctr  = commit_stale_ctr_q;
  assign o_drain_ctr         = drain_ctr_q;
  assign o_fault_ctr         = fault_ctr_q;
  assign o_squash_ctr        = squash_ctr_q;
  assign o_squash_spared_ctr = squash_spared_ctr_q;
  assign o_last_fault_tval   = last_fault_tval_q;
  assign o_last_fault_cause  = last_fault_cause_q;
  assign o_last_fault_id     = last_fault_id_q;

  always_comb begin : p_obs_pay
    for (int unsigned i = 0; i < ENTRIES; i++) begin
      o_entry_pay[i*ENTRY_W +: ENTRY_W] = {ENTRY_W{1'b0}};
      if (resident_c[i]) begin
        o_entry_pay[i*ENTRY_W + OFF_DATA_VALID +: 1] = log_ent_c[i].data_valid;
        o_entry_pay[i*ENTRY_W + OFF_ADDR_VALID +: 1] = log_ent_c[i].addr_valid;
        o_entry_pay[i*ENTRY_W + OFF_DATA +: XLEN]    = log_ent_c[i].data;
        o_entry_pay[i*ENTRY_W + OFF_SIZE +: 3]       = log_ent_c[i].size;
        o_entry_pay[i*ENTRY_W + OFF_IMM +: XLEN]     = {XLEN{1'b0}};
        o_entry_pay[i*ENTRY_W + OFF_BASE +: XLEN]    = log_ent_c[i].ea;
        o_entry_pay[i*ENTRY_W + OFF_ID +: ID_W]      = log_ent_c[i].id;
      end
    end
  end

  // ------------------------------------------------------------ forwarding
  // OI-4 pre-gated dword comparators directly on stationary physical `ent_q[p]`
  // (zero 64-bit EA adders; empty/unready slots clamped to 0 before compare).
  logic [XLEN-4:0] fwd_q_dw_c;
  logic [15:0]     fwd_q_mask_c;
  assign fwd_q_dw_c   = fwd_query_addr_i[XLEN-1:3];
  assign fwd_q_mask_c = sq_access_masks(fwd_query_addr_i[2:0], fwd_query_size_i);

  logic             fwd_found_c;
  logic [IDX_W-1:0] fwd_phys_idx_c;
  logic             fwd_blocked_c;
  always_comb begin : p_fwd_query
    logic [ENTRIES-1:0] phys_match_m;
    logic [ENTRIES-1:0] phys_blk_m;
    for (int unsigned p = 0; p < ENTRIES; p++) begin
      logic            elig_v;
      logic [XLEN-4:0] e_dw_g, q_dw_g;
      logic [15:0]     e_mask_v;
      elig_v          = slot_valid_q[p] && !ent_q[p].is_dev && !ent_q[p].size[2] &&
                        ent_q[p].addr_valid && ent_q[p].data_valid;
      e_dw_g          = elig_v ? ent_q[p].ea[XLEN-1:3] : {(XLEN-3){1'b0}};
      q_dw_g          = elig_v ? fwd_q_dw_c            : {(XLEN-3){1'b0}};
      e_mask_v        = sq_access_masks(ent_q[p].ea[2:0], ent_q[p].size);
      phys_blk_m[p]   = slot_valid_q[p] && !ent_q[p].is_dev && !ent_q[p].addr_valid;
      phys_match_m[p] = elig_v && (e_dw_g == q_dw_g) &&
                        ((fwd_q_mask_c & ~e_mask_v) == 16'd0);
    end
    fwd_blocked_c = |phys_blk_m;
    sq_pick_last_circ(phys_match_m, ge_head_q, fwd_found_c, fwd_phys_idx_c);
  end

  assign fwd_valid_o   = fwd_found_c;
  assign fwd_data_o    = ent_q[fwd_phys_idx_c].data << {ent_q[fwd_phys_idx_c].ea[2:0], 3'b000};
  assign fwd_blocked_o = fwd_blocked_c;

  // -------------------------------------------------------------- the edge
  // Stationary unreset bulk payload array with explicit per-slot write enables.
  always_ff @(posedge clk) begin : ff_ent_storage
    for (int unsigned p = 0; p < ENTRIES; p++) begin
      if (ent_we_c[p]) begin
        ent_q[p] <= ent_wdata_c[p];
      end
    end
  end

  always_ff @(posedge clk) begin : ff_ctrl_and_counters
    if (rst) begin
      drain_inflight_q    <= 1'b0;
      drain_id_q          <= '0;
      head_q              <= {IDX_W{1'b0}};
      head1_q             <= IDX_W'(1);
      head_oh_q           <= {{(ENTRIES-1){1'b0}}, 1'b1};
      ge_head_q           <= {ENTRIES{1'b1}};
      tail_q              <= {IDX_W{1'b0}};
      count_q             <= {CNT_W{1'b0}};
      auth_cnt_q          <= {CNT_W{1'b0}};
      slot_valid_q        <= {ENTRIES{1'b0}};
      auth_phys_q         <= {ENTRIES{1'b0}};
      alloc_ctr_q         <= 32'd0;
      fill_ctr_q          <= 32'd0;
      fill_stale_ctr_q    <= 32'd0;
      commit_ctr_q        <= 32'd0;
      commit_stale_ctr_q  <= 32'd0;
      drain_ctr_q         <= 32'd0;
      fault_ctr_q         <= 32'd0;
      squash_ctr_q        <= 32'd0;
      squash_spared_ctr_q <= 32'd0;
      last_fault_tval_q   <= {XLEN{1'b0}};
      last_fault_cause_q  <= {XLEN{1'b0}};
      last_fault_id_q     <= {ID_W{1'b0}};
    end else begin
      if (drain_rsp_c) drain_inflight_q <= 1'b0;
      if (drain_accept_c) begin
        drain_inflight_q <= 1'b1;
        drain_id_q       <= drain_req_o.id;
      end
      head_q       <= head_next_c;
      head1_q      <= head1_next_c;
      head_oh_q    <= head_oh_next_c;
      ge_head_q    <= ge_head_next_c;
      tail_q       <= tail_next_c;
      count_q      <= next_count_c;
      auth_cnt_q   <= next_auth_cnt_c;
      slot_valid_q <= slot_valid_next_c;
      auth_phys_q  <= auth_phys_next_c;

      if (alloc_ok_c || alloc2_ok_c)
        alloc_ctr_q <= alloc_ctr_q + 32'(alloc_ok_c) + 32'(alloc2_ok_c);
      if (fill_apply_c || fill2_apply_c)
        fill_ctr_q <= fill_ctr_q + 32'(fill_apply_c) + 32'(fill2_apply_c);
      if (fill_stale_o || fill2_stale_o)
        fill_stale_ctr_q <= fill_stale_ctr_q + 32'(fill_stale_o) + 32'(fill2_stale_o);
      commit_ctr_q       <= commit_ctr_q + commit_count_c;
      commit_stale_ctr_q <= commit_stale_ctr_q + commit_stale_count_c;
      if (drain_accept_c) drain_ctr_q <= drain_ctr_q + 32'd1;
      if (squash_drop_cnt_c != {CNT_W{1'b0}}) begin
        squash_ctr_q <= squash_ctr_q + 32'(squash_drop_cnt_c);
      end
      if (squash_spared_cnt_c != {CNT_W{1'b0}}) begin
        squash_spared_ctr_q <= squash_spared_ctr_q + 32'(squash_spared_cnt_c);
      end

      if (drain_rsp_c && drain_rsp_i.fault) begin
        fault_ctr_q        <= fault_ctr_q + 32'd1;
        last_fault_tval_q  <= drain_rsp_i.tval;
        last_fault_cause_q <= drain_rsp_i.cause;
        last_fault_id_q    <= drain_rsp_i.id;
      end
    end
  end

endmodule : mosaic_store_queue

`resetall
`default_nettype wire

`endif  // MOSAIC_STORE_QUEUE_SV_
