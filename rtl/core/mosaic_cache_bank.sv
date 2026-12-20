// ============================================================================
// mosaic_cache_bank -- Single-ported synchronous 1RW SRAM cache bank for
// Wave 10D-3 Non-Blocking Multi-Outstanding 2-Bank L1D (`pa[OFFSET_BITS]`).
//
// Key design properties:
//   * Strict 1RW synchronous SRAM for both `tag_mem` and `data_mem` in a
//     dedicated unreset `always_ff @(posedge clk)` block (FPGA BRAM / 14nm
//     single-port SRAM macro friendly, Slang `[RegisterHasNoReset]` clean).
//   * 2-stage S0->S1 hit pipeline: 1-cycle accept-to-complete hit latency
//     with zero combinational dependency from `tag_mem` to `req_ready_o`.
//   * Multi-outstanding bank-local MSHRs (`BANK_MSHRS`), in-order `rd_fifo`
//     (allowing up to `BANK_MSHRS` concurrent line reads when `nb_pipe_en_i=1`),
//     ready-first install/waiter drain, and per-MSHR `e_snooped` tracking.
//   * 1-entry Writeback Buffer (WBB) with snoop-stall coherence so dirty
//     victim evictions overlap refill installation without stale RAM reads.
//   * 2-level 16x16 dirty-bitmap fast-skip flush (`ST_FLUSH_SCAN`).
// ============================================================================

`default_nettype none
`resetall

`ifndef MOSAIC_CACHE_BANK_SV_
`define MOSAIC_CACHE_BANK_SV_

module mosaic_cache_bank #(
  parameter int  CPU_DATA_WIDTH = 64,
  parameter int  LINE_BYTES     = 64,
  parameter int  BANK_SETS      = 128,
  parameter int  WAYS           = 4,
  parameter int  ADDR_WIDTH     = 64,
  parameter int  BANK_MSHRS     = 2,
  parameter int  ID_WIDTH       = 4,
  parameter int  EPOCH_WIDTH    = 1,
  parameter bit  BANK_ID        = 1'b0,
`ifdef MOSAIC_L1_REG_DOUT_DEFAULT_1
  parameter bit  L1_REG_DOUT_EN = 1'b1,
`else
  parameter bit  L1_REG_DOUT_EN = 1'b0,
`endif
  parameter bit  USE_ICS55_HARD_SRAM = 1'b0,
  parameter bit  USE_ICS55_TAG_SRAM  = USE_ICS55_HARD_SRAM,
  localparam int CPU_BYTES      = CPU_DATA_WIDTH / 8,
  localparam int LINE_BITS      = LINE_BYTES * 8,
  localparam int OFFSET_BITS    = $clog2(LINE_BYTES),
  localparam int BANK_IDX_BITS  = (BANK_SETS > 1) ? $clog2(BANK_SETS) : 1,
  localparam int FULL_IDX_BITS  = BANK_IDX_BITS + 1,
  localparam int WAY_BITS       = (WAYS > 1) ? $clog2(WAYS) : 1,
  localparam int TAG_WIDTH      = ADDR_WIDTH - OFFSET_BITS - FULL_IDX_BITS,
  localparam int WORD_BITS      = $clog2(CPU_BYTES),
  localparam int WORD_IDX_BITS  = OFFSET_BITS - WORD_BITS,
  localparam int WORDS_PER_LINE = LINE_BYTES / CPU_BYTES,
  localparam int ENT_IDX_BITS   = (BANK_MSHRS > 1) ? $clog2(BANK_MSHRS) : 1,
  localparam int ENT_CNT_BITS   = $clog2(BANK_MSHRS + 1),
  localparam int W              = (BANK_MSHRS < 3) ? 4 : (1 << $clog2(BANK_MSHRS + 1)),
  localparam int WIDX_BITS      = $clog2(W),
  localparam int WCNT_BITS      = $clog2(W + 1)
) (
  input  logic                        clk,
  input  logic                        rst,
  input  logic                        nb_pipe_en_i,

  // ------------------------------------------------------------ CPU bank port
  input  logic                        req_valid_i,
  input  logic                        req_we_i,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [ADDR_WIDTH-1:0]       req_addr_i,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [CPU_DATA_WIDTH-1:0]   req_wdata_i,
  input  logic [CPU_BYTES-1:0]        req_wmask_i,
  input  logic [ID_WIDTH-1:0]         req_id_i,
  input  logic [EPOCH_WIDTH-1:0]      req_epoch_i,
  // Wave 3.0 Lever L8: optional hit-only full-line probe (0 = normal, 1 = L1D-hit-only full line, 0 MSHR/L2 side effect)
  input  logic                        req_hit_only_i = 1'b0,
  output logic                        req_ready_o,

  output logic                        resp_valid_o,
  output logic [CPU_DATA_WIDTH-1:0]   resp_rdata_o,
  output logic                        resp_fault_o,
  output logic [ID_WIDTH-1:0]         resp_id_o,
  output logic [EPOCH_WIDTH-1:0]      resp_epoch_o,
  output logic                        resp_line_valid_o,
  output logic [LINE_BITS-1:0]        resp_line_o,
  output logic [ADDR_WIDTH-1:0]       resp_line_pa_o,

  // ----------------------------------------------------------- install grant
  output logic                        inst_req_o,
  input  logic                        inst_grant_i,

  // ----------------------------------------------------------- memory port
  output logic                        mem_req_valid_o,
  output logic                        mem_req_we_o,
  output logic                        mem_req_urgent_o,
  output logic [ADDR_WIDTH-1:0]       mem_req_addr_o,
  output logic [LINE_BITS-1:0]        mem_req_wdata_o,
  input  logic                        mem_req_ready_i,
  input  logic                        mem_resp_valid_i,
  input  logic [LINE_BITS-1:0]        mem_resp_rdata_i,
  input  logic                        mem_resp_fault_i,

  // --------------------------------------------------- snoop / inv / cbo / flush
  input  logic                        snoop_valid_i,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [ADDR_WIDTH-1:0]       snoop_addr_i,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic                        snoop_all_i,

  input  logic                        inv_valid_i,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [ADDR_WIDTH-1:0]       inv_addr_i,
  /* verilator lint_on UNUSEDSIGNAL */

  input  logic                        cbo_valid_i,
  output logic                        cbo_ready_o,
  input  logic [1:0]                  cbo_op_i,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [ADDR_WIDTH-1:0]       cbo_addr_i,
  /* verilator lint_on UNUSEDSIGNAL */
  output logic                        cbo_done_o,

  input  logic                        flush_valid_i,
  output logic                        flush_ready_o,
  output logic                        flush_done_o,
  output logic                        flush_busy_o,

  // -------------------------------------------------------- debug / events
  input  logic [BANK_IDX_BITS-1:0]    dbg_index_i,
  input  logic [WAY_BITS-1:0]         dbg_way_i,
  output logic                        dbg_valid_o,
  output logic                        dbg_dirty_o,
  output logic                        ev_hit_o,
  output logic                        ev_miss_o,
  output logic                        ev_coalesce_o,
  output logic                        ev_refill_o,
  output logic                        ev_writeback_o,
  output logic                        ev_fault_o,
  output logic                        ev_evict_o,
  output logic [ADDR_WIDTH-1:0]       ev_evict_pa_o,
  output logic                        o_st_wr_valid,
  output logic [ADDR_WIDTH-1:0]       o_st_wr_pa,
  output logic [ENT_CNT_BITS-1:0]     o_outstanding
`ifdef TOP0_L1D_BANK_FORMAL_OBS
  ,
  output logic [3:0]                       f_state_o,
  output logic [BANK_MSHRS-1:0]            f_e_valid_o,
  output logic [BANK_MSHRS-1:0]            f_e_issued_o,
  output logic [BANK_MSHRS-1:0]            f_e_ready_o,
  output logic [BANK_MSHRS-1:0]            f_e_installed_o,
  output logic [BANK_MSHRS-1:0]            f_e_has_store_o,
  output logic [BANK_MSHRS-1:0]            f_e_snooped_o,
  output logic [BANK_MSHRS*ADDR_WIDTH-1:0] f_e_line_flat_o,
  output logic [ENT_IDX_BITS-1:0]          f_inst_idx_o,
  output logic                             f_inst_fire_o,
  output logic                             f_inst_snoop_abort_o
`endif
);

  typedef int unsigned bank_uint_t;

  localparam logic [1:0] CBO_INVAL = 2'd0;
  localparam logic [1:0] CBO_CLEAN = 2'd1;
  localparam logic [1:0] CBO_FLUSH = 2'd2;
  localparam logic [1:0] CBO_ZERO  = 2'd3;

`ifdef MOSAIC_CACHE_MUTANT_CBO_INVAL_AS_CLEAN
  localparam bit CboInvalAsClean = 1'b1;
`else
  localparam bit CboInvalAsClean = 1'b0;
`endif
`ifdef MOSAIC_CACHE_MUTANT_CBO_ZERO_NOP
  localparam bit CboZeroNop = 1'b1;
`else
  localparam bit CboZeroNop = 1'b0;
`endif

  // Elaboration checks
  generate
    if ((1 << OFFSET_BITS) != LINE_BYTES) begin : g_bad_line_bytes
      mosaic_cache_bank_contract_violation u_line_bytes ();
    end
    if ((BANK_SETS < 2) || ((1 << BANK_IDX_BITS) != BANK_SETS)) begin : g_bad_sets
      mosaic_cache_bank_contract_violation u_sets ();
    end
    if ((TAG_WIDTH < 1) || ((1 << WORD_BITS) != CPU_BYTES)) begin : g_bad_tag
      mosaic_cache_bank_contract_violation u_tag ();
    end
    if ((WAYS < 1) || ((WAYS > 1) && ((1 << WAY_BITS) != WAYS))) begin : g_bad_ways
      mosaic_cache_bank_contract_violation u_ways ();
    end
    if (BANK_MSHRS < 1) begin : g_bad_mshrs
      mosaic_cache_bank_contract_violation u_mshrs ();
    end
    // Build-time hard-SRAM elaboration guard (Wave 27.2A): forbid silent 0-macro
    // behavioral fallback when USE_ICS55_HARD_SRAM=1 is requested on unsupported
    // set/way/line/width geometries. Supported official ICsprout55 mappings are
    // BANK_SETS=128 (256 total sets across 2 banks), LINE_BYTES=64,
    // CPU_DATA_WIDTH=64, WAYS in {2,4} (32 KiB 2-way or 64 KiB 4-way), and
    // TAG_WIDTH<=64 when USE_ICS55_TAG_SRAM=1.
    if (USE_ICS55_HARD_SRAM &&
        ((BANK_SETS != 128) || (LINE_BYTES != 64) || (CPU_DATA_WIDTH != 64) ||
         ((WAYS != 2) && (WAYS != 4)) ||
         (USE_ICS55_TAG_SRAM && (TAG_WIDTH > 64)))) begin : g_bad_ics55_hard_sram_geom
      $error("mosaic_cache_bank: USE_ICS55_HARD_SRAM=1 forbids silent behavioral fallback; requires BANK_SETS=128, LINE_BYTES=64, CPU_DATA_WIDTH=64, WAYS in {2,4}, TAG_WIDTH<=64 (got BANK_SETS=%0d LINE_BYTES=%0d CPU_DATA_WIDTH=%0d WAYS=%0d TAG_WIDTH=%0d USE_ICS55_TAG_SRAM=%0d)",
             BANK_SETS, LINE_BYTES, CPU_DATA_WIDTH, WAYS, TAG_WIDTH, USE_ICS55_TAG_SRAM);
      mosaic_cache_bank_contract_violation u_ics55_hard_sram_geom ();
`ifndef SYNTHESIS
      initial begin
        $fatal(1, "mosaic_cache_bank: unsupported USE_ICS55_HARD_SRAM=1 geometry BANK_SETS=%0d LINE_BYTES=%0d CPU_DATA_WIDTH=%0d WAYS=%0d TAG_WIDTH=%0d USE_ICS55_TAG_SRAM=%0d",
               BANK_SETS, LINE_BYTES, CPU_DATA_WIDTH, WAYS, TAG_WIDTH, USE_ICS55_TAG_SRAM);
      end
`endif
    end
  endgenerate

  // ------------------------------------------------------------------ storage
  // Per-way 1D synchronous 1RW SRAM read-out wires (storage instantiated in
  // `g_way[w]` below with clock-only unreset `always_ff @(posedge clk)`).
  logic [WAYS-1:0][LINE_BITS-1:0] sram_rdata_w;
  logic [WAYS-1:0][TAG_WIDTH-1:0] sram_rtag_w;

  logic [LINE_BITS-1:0]          e_data     [BANK_MSHRS];
  logic [CPU_DATA_WIDTH-1:0]     wdata      [BANK_MSHRS][W];
  logic [ADDR_WIDTH-1:0]         wbb_addr_q;
  logic [LINE_BITS-1:0]          wbb_data_q;
  logic [CPU_DATA_WIDTH-1:0]     s1_wdata_q;

  // Compact control / validity / metadata registers (reset on `rst`).
  logic [BANK_SETS-1:0][WAYS-1:0]     valid;
  logic [BANK_SETS-1:0][WAYS-1:0]     dirty;
  logic [BANK_SETS-1:0][WAY_BITS-1:0] rr;

  logic                          e_valid     [BANK_MSHRS];
  logic [ADDR_WIDTH-1:0]         e_line      [BANK_MSHRS];
  logic                          e_issued    [BANK_MSHRS];
  logic                          e_ready     [BANK_MSHRS];
  logic                          e_fault     [BANK_MSHRS];
  logic                          e_installed [BANK_MSHRS];
  logic                          e_has_store [BANK_MSHRS];
  logic                          e_snooped   [BANK_MSHRS];
  logic [WIDX_BITS-1:0]          whead       [BANK_MSHRS];
  logic [WCNT_BITS-1:0]          wcnt        [BANK_MSHRS];
  logic [WORD_IDX_BITS-1:0]      wword       [BANK_MSHRS][W];
  logic                          wwe         [BANK_MSHRS][W];
  logic [CPU_BYTES-1:0]          wmask       [BANK_MSHRS][W];
  logic [ID_WIDTH-1:0]           wid         [BANK_MSHRS][W];
  logic [EPOCH_WIDTH-1:0]        wepoch      [BANK_MSHRS][W];

  // In-order read-in-flight FIFO for multi-outstanding reads
  logic [ENT_IDX_BITS-1:0]       rd_fifo_idx_q [BANK_MSHRS];
  logic [ENT_IDX_BITS-1:0]       rd_fifo_head_q, rd_fifo_tail_q;
  logic [ENT_CNT_BITS-1:0]       rd_fifo_cnt_q;

  // 1-entry Writeback Buffer (WBB) control
  logic                          wbb_valid_q;
  logic                          wbb_from_cbo_q;
  logic                          wbb_from_inv_q;
  logic                          wbb_is_zero_q;

  // S1 pipeline stage registers (output of S0 synchronous 1RW SRAM read)
  logic                          s1_valid_q;
  logic                          s1_we_q;
  logic                          s1_full_line_q;
  logic                          s1_hit_only_q;
  logic [BANK_IDX_BITS-1:0]      s1_set_q;
  logic [TAG_WIDTH-1:0]          s1_tag_q;
  logic [WORD_IDX_BITS-1:0]      s1_word_q;
  logic [ADDR_WIDTH-1:0]         s1_line_q;
  logic [CPU_BYTES-1:0]          s1_wmask_q;
  logic [ID_WIDTH-1:0]           s1_id_q;
  logic [EPOCH_WIDTH-1:0]        s1_epoch_q;

  // Optional S2 registered-DOUT response stage (active when L1_REG_DOUT_EN == 1)
  logic                          resp_valid_q;
  logic                          resp_fault_q;
  logic [CPU_DATA_WIDTH-1:0]     resp_rdata_q;
  logic [ID_WIDTH-1:0]           resp_id_q;
  logic [EPOCH_WIDTH-1:0]        resp_epoch_q;
  logic                          resp_line_valid_q;
  logic [LINE_BITS-1:0]          resp_line_q;
  logic [ADDR_WIDTH-1:0]         resp_line_pa_q;

  typedef enum logic [3:0] {
    ST_RUN          = 4'd0,
    ST_INST_WB_CAP  = 4'd1,  // captured dirty victim from sync read; push WBB + install
    ST_INST_CLEAN   = 4'd2,  // captured clean victim tag from sync read; install
    ST_FLUSH_SCAN   = 4'd3,  // 2-level dirty bitmap scan
    ST_FLUSH_RD     = 4'd4,  // sync read of dirty line -> push WBB
    ST_FLUSH_WAIT   = 4'd5,  // wait for last WBB accept
    ST_FLUSH_DONE   = 4'd6,
    ST_INV_RD       = 4'd7,  // sync read for invalidate
    ST_INV_ACT      = 4'd8,  // invalidate hit check / push WBB / wait WBB
    ST_CBO_RD       = 4'd9,  // sync read for CBO
    ST_CBO_ACT      = 4'd10, // CBO execute / push WBB
    ST_CBO_WAIT_WB  = 4'd11  // wait for CBO WBB accept
  } state_e;

  state_e                        state_q;
  logic [ENT_IDX_BITS-1:0]       inst_idx_q;
  logic [WAY_BITS-1:0]           inst_way_q;
  logic [BANK_IDX_BITS-1:0]      inst_set_q;
  logic [BANK_IDX_BITS-1:0]      flush_set_q;
  logic [WAY_BITS-1:0]           flush_way_q;

  logic                          inv_pending_q;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [ADDR_WIDTH-1:0]         inv_addr_q;
  logic [ADDR_WIDTH-1:0]         cbo_addr_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic                          inv_wait_wb_q;

  logic                          cbo_pending_q;
  logic [1:0]                    cbo_op_q;

  // --------------------------------------------------------- S0 request decode
  logic [BANK_IDX_BITS-1:0]      s0_set_c;
  logic [TAG_WIDTH-1:0]          s0_tag_c;
  logic [WORD_IDX_BITS-1:0]      s0_word_c;
  logic [ADDR_WIDTH-1:0]         s0_line_c;
  assign s0_set_c  = req_addr_i[OFFSET_BITS + 1 + BANK_IDX_BITS - 1 : OFFSET_BITS + 1];
  assign s0_tag_c  = req_addr_i[ADDR_WIDTH - 1 : OFFSET_BITS + 1 + BANK_IDX_BITS];
  assign s0_word_c = req_addr_i[OFFSET_BITS - 1 : WORD_BITS];
  assign s0_line_c = {req_addr_i[ADDR_WIDTH - 1 : OFFSET_BITS], {OFFSET_BITS{1'b0}}};

  logic [ADDR_WIDTH-1:0]         snoop_line_c;
  assign snoop_line_c = {snoop_addr_i[ADDR_WIDTH - 1 : OFFSET_BITS], {OFFSET_BITS{1'b0}}};

  // --------------------------------------------------------- S1 tag compare
  logic [WAYS-1:0]               s1_way_hit_c;
  logic                          s1_hit_c;
  logic [WAY_BITS-1:0]           s1_hit_way_c;
  always_comb begin
    s1_way_hit_c = '0;
    for (int unsigned w = 0; w < WAYS; w++) begin
      if (valid[s1_set_q][w] && (sram_rtag_w[w] == s1_tag_q)) begin
        s1_way_hit_c[w] = 1'b1;
      end
    end
    s1_hit_c     = |s1_way_hit_c;
    s1_hit_way_c = '0;
    for (int unsigned w = 0; w < WAYS; w++) begin
      if (s1_way_hit_c[w]) s1_hit_way_c = w[WAY_BITS-1:0];
    end
  end

  logic s1_ld_hit_c, s1_st_hit_wr_c, s1_miss_c;
  assign s1_ld_hit_c    = s1_valid_q && s1_hit_c && !s1_we_q;
  assign s1_st_hit_wr_c = s1_valid_q && s1_hit_c && s1_we_q;
  assign s1_miss_c      = s1_valid_q && !s1_hit_c && !s1_hit_only_q;

  // --------------------------------------------------------- MSHR lookups (S1 & S0)
  logic                          s1_dup_found_c, s1_free_found_c;
  logic [ENT_IDX_BITS-1:0]       s1_dup_idx_c, s1_free_idx_c;
  logic                          s0_dup_found_c;
  logic [ENT_IDX_BITS-1:0]       s0_dup_idx_c;
  logic                          mshr_any_valid_c;
  logic [ENT_CNT_BITS-1:0]       mshr_free_cnt_c;
  logic [ENT_CNT_BITS-1:0]       mshr_occ_cnt_c;

  always_comb begin
    logic [ENT_CNT_BITS:0] occ_v;
    s1_dup_found_c   = 1'b0;
    s1_dup_idx_c     = '0;
    s1_free_found_c  = 1'b0;
    s1_free_idx_c    = '0;
    s0_dup_found_c   = 1'b0;
    s0_dup_idx_c     = '0;
    mshr_any_valid_c = 1'b0;
    occ_v            = '0;
    for (int unsigned i = 0; i < BANK_MSHRS; i++) begin
      if (e_valid[i]) begin
        mshr_any_valid_c = 1'b1;
        occ_v = occ_v + {{ENT_CNT_BITS{1'b0}}, 1'b1};
        if (!s1_dup_found_c && !e_installed[i] && !e_fault[i] && (e_line[i] == s1_line_q)) begin
          s1_dup_found_c = 1'b1;
          s1_dup_idx_c   = i[ENT_IDX_BITS-1:0];
        end
        if (!s0_dup_found_c && !e_installed[i] && !e_fault[i] && (e_line[i] == s0_line_c)) begin
          s0_dup_found_c = 1'b1;
          s0_dup_idx_c   = i[ENT_IDX_BITS-1:0];
        end
      end else if (!s1_free_found_c) begin
        s1_free_found_c = 1'b1;
        s1_free_idx_c   = i[ENT_IDX_BITS-1:0];
      end
    end
    mshr_occ_cnt_c  = occ_v[ENT_CNT_BITS-1:0];
    mshr_free_cnt_c = ENT_CNT_BITS'(BANK_MSHRS) - mshr_occ_cnt_c;
  end

  assign o_outstanding = mshr_occ_cnt_c;

  logic s1_dup_room_c, s1_alloc_mshr_c;
  assign s1_dup_room_c   = s1_dup_found_c && (wcnt[s1_dup_idx_c] != WCNT_BITS'(W));
  assign s1_alloc_mshr_c = s1_miss_c && !s1_dup_room_c && s1_free_found_c;

  logic [WIDX_BITS-1:0] s1_ap_slot_c;
  assign s1_ap_slot_c = whead[s1_dup_idx_c] + wcnt[s1_dup_idx_c][WIDX_BITS-1:0];

  // --------------------------------------------------------- install & drain selection
  // Wave 24 P0-4: Never start or commit an MSHR install (load-miss or store-miss)
  // when a matching peer snoop arrives on the same cycle; discard the stale
  // pre-snoop refill and re-fetch before merging any pending store bytes.
  logic                    inst_avail_c;
  logic [ENT_IDX_BITS-1:0] inst_cand_idx_c;
  logic                    inst_snoop_abort_c;
  always_comb begin
    inst_avail_c    = 1'b0;
    inst_cand_idx_c = '0;
    for (int unsigned i = 0; i < BANK_MSHRS; i++) begin
      logic mshr_snoop_hit_v;
`ifdef MOSAIC_CACHE_MUTANT_P0_4_SNOOP_ST_INSTALL
      // NEGATIVE CONTROL (P0-4): allow MSHR install to race a same-cycle peer snoop.
      mshr_snoop_hit_v = 1'b0;
`else
      mshr_snoop_hit_v = (snoop_valid_i || snoop_all_i) &&
                         (snoop_all_i || (e_line[i] == snoop_line_c));
`endif
      if (!inst_avail_c && e_valid[i] && e_ready[i] && !e_installed[i] && !e_snooped[i] &&
          !mshr_snoop_hit_v) begin
        inst_avail_c    = 1'b1;
        inst_cand_idx_c = i[ENT_IDX_BITS-1:0];
      end
    end
  end

`ifdef MOSAIC_CACHE_MUTANT_P0_4_SNOOP_ST_INSTALL
  assign inst_snoop_abort_c = 1'b0;
`else
  assign inst_snoop_abort_c = ((state_q == ST_INST_WB_CAP) || (state_q == ST_INST_CLEAN)) &&
                              (!e_ready[inst_idx_q] || e_snooped[inst_idx_q] ||
                               ((snoop_valid_i || snoop_all_i) &&
                                (snoop_all_i || (e_line[inst_idx_q] == snoop_line_c))));
`endif

  logic [BANK_IDX_BITS-1:0] inst_cand_set_c;
  logic [WAY_BITS-1:0]      inst_cand_way_c;
  logic                     inst_cand_dirty_c, inst_cand_valid_c;
  assign inst_cand_set_c   = e_line[inst_cand_idx_c][OFFSET_BITS + 1 + BANK_IDX_BITS - 1 : OFFSET_BITS + 1];
  assign inst_cand_way_c   = rr[inst_cand_set_c];
  assign inst_cand_valid_c = valid[inst_cand_set_c][inst_cand_way_c];
  assign inst_cand_dirty_c = inst_cand_valid_c && dirty[inst_cand_set_c][inst_cand_way_c];

  // 1-entry deferred store-hit write buffer (eliminates 1RW S1 write bubble on S0 demand loads)
  logic                      swb_valid_q;
  logic [BANK_IDX_BITS-1:0]  swb_set_q;
  logic [WAY_BITS-1:0]       swb_way_q;
  logic [WORD_IDX_BITS-1:0]  swb_word_q;
  logic [CPU_BYTES-1:0]      swb_wmask_q;
  logic [ADDR_WIDTH-1:0]     swb_line_q;
  logic [CPU_DATA_WIDTH-1:0] swb_wdata_q;

  // Install needs WBB free if victim is dirty, and cannot collide with S1 store-hit write or SWB.
  // Under L1_REG_DOUT_EN=1, gate conservatively on `s1_valid_q && s1_we_q` (zero `s1_hit_c` feedback).
  logic inst_can_start_c, inst_fire_c;
  assign inst_can_start_c = (state_q == ST_RUN) && inst_avail_c &&
                            !(L1_REG_DOUT_EN ? (s1_valid_q && s1_we_q) : s1_st_hit_wr_c) &&
                            !swb_valid_q && !(inst_cand_dirty_c && wbb_valid_q);
  assign inst_req_o       = inst_can_start_c;
  assign inst_fire_c      = inst_can_start_c && inst_grant_i;

  // Ready-first waiter drain (no HOL blocking across MSHRs).
  logic                    drain_cand_c, drain_valid_c, drain_fault_c, drain_free_c;
  logic [ENT_IDX_BITS-1:0] drain_idx_c;
  logic [WIDX_BITS-1:0]    drain_slot_c;
  always_comb begin
    drain_cand_c = 1'b0;
    drain_idx_c  = '0;
    for (int unsigned i = 0; i < BANK_MSHRS; i++) begin
      if (!drain_cand_c && e_valid[i] && (e_fault[i] || e_installed[i]) &&
          (wcnt[i] != {WCNT_BITS{1'b0}})) begin
        drain_cand_c = 1'b1;
        drain_idx_c  = i[ENT_IDX_BITS-1:0];
      end
    end
  end
  // S1 hit (or hit-only miss) wins the response port; drained waiter waits 1 cycle cleanly.
  assign drain_valid_c = drain_cand_c && !(s1_valid_q && (s1_hit_c || s1_hit_only_q));
  assign drain_fault_c = e_fault[drain_idx_c];
  assign drain_slot_c  = whead[drain_idx_c];
  assign drain_free_c  = drain_valid_c && (wcnt[drain_idx_c] == WCNT_BITS'(1));

  // --------------------------------------------------------- install line data merge
  logic [ENT_IDX_BITS-1:0] inst_merge_idx_c;
  assign inst_merge_idx_c = (state_q == ST_RUN) ? inst_cand_idx_c : inst_idx_q;

  logic [LINE_BITS-1:0] inst_line_data_c;
  logic                 inst_dirty_c;
  logic [W-1:0]         inst_waiter_st_c;
  always_comb begin
    inst_waiter_st_c = '0;
    inst_dirty_c     = 1'b0;
    for (int unsigned k = 0; k < W; k++) begin
      if (((k[WIDX_BITS-1:0] - whead[inst_merge_idx_c]) < wcnt[inst_merge_idx_c][WIDX_BITS-1:0]) &&
          wwe[inst_merge_idx_c][k]) begin
        inst_waiter_st_c[k] = 1'b1;
        inst_dirty_c        = 1'b1;
      end
    end
    for (int unsigned wd = 0; wd < WORDS_PER_LINE; wd++) begin
      logic [CPU_DATA_WIDTH-1:0] wd_v;
      wd_v = e_data[inst_merge_idx_c][wd * CPU_DATA_WIDTH +: CPU_DATA_WIDTH];
      for (int unsigned k = 0; k < W; k++) begin
        if (inst_waiter_st_c[k] && (wword[inst_merge_idx_c][k] == WORD_IDX_BITS'(wd))) begin
          for (int unsigned b = 0; b < CPU_BYTES; b++) begin
            if (wmask[inst_merge_idx_c][k][b]) begin
              wd_v[8*b +: 8] = wdata[inst_merge_idx_c][k][8*b +: 8];
            end
          end
        end
      end
      inst_line_data_c[wd * CPU_DATA_WIDTH +: CPU_DATA_WIDTH] = wd_v;
    end
  end

  // --------------------------------------------------------- S0 readiness & hazards
  logic s0_wbb_hit_c;
`ifdef MOSAIC_CACHE_NB_MUTANT_SKIP_WBB_SNOOP
  // NEGATIVE CONTROL: ignore live WBB on S0 miss -> re-load of evicted dirty
  // line reads stale RAM before WBB finishes writing.
  assign s0_wbb_hit_c = 1'b0;
`else
  assign s0_wbb_hit_c = wbb_valid_q && (wbb_addr_q == s0_line_c);
`endif

  logic s0_mshr_conflict_c;
`ifdef MOSAIC_CACHE_NB_MUTANT_ST_COALESCE_OLD_LD
  // NEGATIVE CONTROL: allow store to coalesce onto active load-MSHR and merge
  // into inst_line_data before older load waiter drains.
  assign s0_mshr_conflict_c = s0_dup_found_c &&
                              (e_has_store[s0_dup_idx_c] ||
                               (wcnt[s0_dup_idx_c] >= WCNT_BITS'(W - 1)));
`else
  assign s0_mshr_conflict_c = s0_dup_found_c &&
                              (req_we_i || e_has_store[s0_dup_idx_c] ||
                               (wcnt[s0_dup_idx_c] >= WCNT_BITS'(W - 1)));
`endif

  // Avoid S0 vs S1/SWB same-word store hazard, S1-miss same-line race, or
  // back-to-back store while SWB occupied. When L1_REG_DOUT_EN == 1, use a
  // conservative same-set S0/S1 hazard + SWB-deferred store write so `req_ready_o`,
  // `s0_accept_c`, and next-cycle SRAM inputs have ZERO dependency on `s1_hit_c`.
  logic s0_s1_hazard_c;
  assign s0_s1_hazard_c = L1_REG_DOUT_EN
                        ? ((s1_valid_q && ((s1_set_q == s0_set_c) ||
                                           (s1_we_q && (swb_valid_q || req_we_i)))) ||
                           (swb_valid_q && (req_we_i || (swb_set_q == s0_set_c))))
                        : ((s1_valid_q && (s1_line_q == s0_line_c) &&
                            (s1_we_q ? (!s1_hit_c || (s1_word_q == s0_word_c) || req_we_i)
                                     : (!s1_hit_c && req_we_i))) ||
                           (swb_valid_q && (req_we_i ||
                                            ((swb_line_q == s0_line_c) && (swb_word_q == s0_word_c)))));

  // Guaranteed free MSHR room if S0 misses (accounting for S1's own allocation this cycle).
  logic [ENT_CNT_BITS-1:0] mshr_free_eff_c;
  assign mshr_free_eff_c = mshr_free_cnt_c -
                           ENT_CNT_BITS'(L1_REG_DOUT_EN ? s1_valid_q : s1_alloc_mshr_c);
  logic s0_mshr_room_c;
  assign s0_mshr_room_c = L1_REG_DOUT_EN
                        ? (s0_dup_found_c || (mshr_free_eff_c != {ENT_CNT_BITS{1'b0}}))
                        : (s0_dup_found_c ||
                           (s1_valid_q && !s1_hit_c && !s1_hit_only_q && !s1_we_q && !req_we_i && (s1_line_q == s0_line_c)) ||
                           (mshr_free_eff_c != {ENT_CNT_BITS{1'b0}}));

  // Block S0 when bank SRAM is needed by install/flush/inv/CBO, or when S1 store-hit cannot defer.
  assign req_ready_o = (state_q == ST_RUN) &&
                       !flush_valid_i && !inv_pending_q && !cbo_pending_q &&
                       !((L1_REG_DOUT_EN ? (s1_valid_q && s1_we_q) : s1_st_hit_wr_c) &&
                         (swb_valid_q || req_we_i)) &&
                       !(swb_valid_q && inst_avail_c) &&
                       !inst_fire_c &&
                       !s0_wbb_hit_c && !s0_mshr_conflict_c && !s0_s1_hazard_c &&
                       s0_mshr_room_c;

  logic s0_accept_c, s1_st_defer_c, s1_st_wr_now_c, swb_drain_c;
  assign s0_accept_c    = req_valid_i && req_ready_o;
  assign s1_st_defer_c  = L1_REG_DOUT_EN ? s1_st_hit_wr_c : (s1_st_hit_wr_c && s0_accept_c);
  assign s1_st_wr_now_c = L1_REG_DOUT_EN ? 1'b0           : (s1_st_hit_wr_c && !s0_accept_c);
  assign swb_drain_c    = swb_valid_q && (state_q == ST_RUN) &&
                          !(L1_REG_DOUT_EN ? (s1_valid_q && s1_we_q) : s1_st_hit_wr_c) &&
                          !inst_fire_c && !s0_accept_c;

  // --------------------------------------------------------- 2-level 16x16 dirty scan tree
  localparam int FL_GROUPS = (BANK_SETS + 15) / 16;
  logic [BANK_SETS-1:0]     set_has_dirty_c;
  logic [FL_GROUPS-1:0]     grp_has_dirty_c;
  logic [3:0]               grp_first_off_c [FL_GROUPS];
  logic                     bank_any_dirty_c;
  logic [BANK_IDX_BITS-1:0] next_dirty_set_c;
  logic [WAY_BITS-1:0]      next_dirty_way_c;

  always_comb begin
    for (int unsigned s = 0; s < BANK_SETS; s++) begin
      set_has_dirty_c[s] = |(valid[s] & dirty[s]);
    end
    for (int unsigned g = 0; g < FL_GROUPS; g++) begin
      grp_has_dirty_c[g] = 1'b0;
      grp_first_off_c[g] = 4'd0;
      for (int k = 15; k >= 0; k--) begin
        if ((g * 16 + bank_uint_t'(k)) < BANK_SETS) begin
          if (set_has_dirty_c[g * 16 + bank_uint_t'(k)]) begin
            grp_has_dirty_c[g] = 1'b1;
            grp_first_off_c[g] = k[3:0];
          end
        end
      end
    end
    bank_any_dirty_c = |grp_has_dirty_c;
    next_dirty_set_c = '0;
    for (int g = FL_GROUPS - 1; g >= 0; g--) begin
      if (grp_has_dirty_c[g]) begin
        next_dirty_set_c = BANK_IDX_BITS'((g * 16) + int'(grp_first_off_c[g]));
      end
    end
    next_dirty_way_c = '0;
    for (int w = WAYS - 1; w >= 0; w--) begin
      if (valid[next_dirty_set_c][w] && dirty[next_dirty_set_c][w]) begin
        next_dirty_way_c = w[WAY_BITS-1:0];
      end
    end
  end

  // --------------------------------------------------------- INV & CBO decode
  logic [BANK_IDX_BITS-1:0] inv_set_c, cbo_set_c;
  logic [TAG_WIDTH-1:0]     inv_tag_c, cbo_tag_c;
  logic [ADDR_WIDTH-1:0]    cbo_line_c;
  assign inv_set_c  = inv_addr_q[OFFSET_BITS + 1 + BANK_IDX_BITS - 1 : OFFSET_BITS + 1];
  assign inv_tag_c  = inv_addr_q[ADDR_WIDTH - 1 : OFFSET_BITS + 1 + BANK_IDX_BITS];
  assign cbo_set_c  = cbo_addr_q[OFFSET_BITS + 1 + BANK_IDX_BITS - 1 : OFFSET_BITS + 1];
  assign cbo_tag_c  = cbo_addr_q[ADDR_WIDTH - 1 : OFFSET_BITS + 1 + BANK_IDX_BITS];
  assign cbo_line_c = {cbo_addr_q[ADDR_WIDTH - 1 : OFFSET_BITS], {OFFSET_BITS{1'b0}}};

  logic [WAYS-1:0]     inv_way_hit_c, cbo_way_hit_c;
  logic                inv_hit_c, cbo_hit_c;
  logic [WAY_BITS-1:0] inv_way_c, cbo_way_c;
  always_comb begin
    inv_way_hit_c = '0;
    cbo_way_hit_c = '0;
    for (int unsigned w = 0; w < WAYS; w++) begin
      if (valid[inv_set_c][w] && (sram_rtag_w[w] == inv_tag_c)) inv_way_hit_c[w] = 1'b1;
      if (valid[cbo_set_c][w] && (sram_rtag_w[w] == cbo_tag_c)) cbo_way_hit_c[w] = 1'b1;
    end
    inv_hit_c = |inv_way_hit_c;
    cbo_hit_c = |cbo_way_hit_c;
    inv_way_c = '0;
    cbo_way_c = '0;
    for (int unsigned w = 0; w < WAYS; w++) begin
      if (inv_way_hit_c[w]) inv_way_c = w[WAY_BITS-1:0];
      if (cbo_way_hit_c[w]) cbo_way_c = w[WAY_BITS-1:0];
    end
  end

  logic quiescent_c;
  assign quiescent_c = (state_q == ST_RUN) && !mshr_any_valid_c &&
                       (rd_fifo_cnt_q == {ENT_CNT_BITS{1'b0}}) &&
                       !wbb_valid_q && !swb_valid_q && !s1_valid_q &&
                       !(L1_REG_DOUT_EN && resp_valid_q) &&
                       !inv_pending_q && !cbo_pending_q;

  assign cbo_ready_o   = quiescent_c && !flush_valid_i;
  assign flush_ready_o = quiescent_c;
  assign flush_busy_o  = (state_q == ST_FLUSH_SCAN) || (state_q == ST_FLUSH_RD) ||
                         (state_q == ST_FLUSH_WAIT);

  // --------------------------------------------------------- memory request issue
  logic                    rd_issue_valid_c;
  logic [ADDR_WIDTH-1:0]   rd_issue_addr_c;
  logic [ENT_IDX_BITS-1:0] rd_issue_idx_c;
  logic [ENT_CNT_BITS-1:0] rd_max_c;
`ifdef MOSAIC_CACHE_NB_MUTANT_SINGLE_BANK_MSHR
  assign rd_max_c = ENT_CNT_BITS'(1);
`else
  assign rd_max_c = nb_pipe_en_i ? ENT_CNT_BITS'(BANK_MSHRS) : ENT_CNT_BITS'(1);
`endif
  always_comb begin
    rd_issue_valid_c = 1'b0;
    rd_issue_addr_c  = '0;
    rd_issue_idx_c   = '0;
    if (rd_fifo_cnt_q < rd_max_c) begin
      for (int unsigned i = 0; i < BANK_MSHRS; i++) begin
        if (!rd_issue_valid_c && e_valid[i] && !e_issued[i] && !e_ready[i] && !e_fault[i] &&
            (wcnt[i] != {WCNT_BITS{1'b0}})) begin
          rd_issue_valid_c = 1'b1;
          rd_issue_addr_c  = e_line[i];
          rd_issue_idx_c   = i[ENT_IDX_BITS-1:0];
        end
      end
    end
  end

  // WBB drains eagerly when no read needs the bus, or takes strict priority
  // when blocking an install, snoop-matching a request, or flushing/CBO/inv.
  logic wbb_urgent_c;
  assign wbb_urgent_c = wbb_valid_q &&
                        ((req_valid_i && s0_wbb_hit_c) ||
                         (inst_avail_c && inst_cand_dirty_c) ||
                         flush_valid_i || flush_busy_o ||
                         wbb_from_cbo_q || wbb_from_inv_q ||
                         inv_pending_q || cbo_pending_q);

  logic mem_pick_wbb_c;
  assign mem_pick_wbb_c   = wbb_valid_q && (wbb_urgent_c || !rd_issue_valid_c);
  assign mem_req_valid_o  = wbb_valid_q || rd_issue_valid_c;
  assign mem_req_we_o     = mem_pick_wbb_c;
  assign mem_req_urgent_o = wbb_urgent_c;
  assign mem_req_addr_o   = mem_pick_wbb_c ? wbb_addr_q : rd_issue_addr_c;
  assign mem_req_wdata_o  = (mem_pick_wbb_c && !wbb_is_zero_q) ? wbb_data_q : {LINE_BITS{1'b0}};

  // --------------------------------------------------------- response output
  logic [LINE_BITS-1:0]      s1_hit_line_c;
  logic [CPU_DATA_WIDTH-1:0] s1_hit_word_c, drain_word_c;
  always_comb begin
    s1_hit_line_c = sram_rdata_w[s1_hit_way_c];
    if (swb_valid_q && (swb_line_q == s1_line_q)) begin
      for (int unsigned wd = 0; wd < WORDS_PER_LINE; wd++) begin
        if (swb_word_q == WORD_IDX_BITS'(wd)) begin
          for (int unsigned b = 0; b < CPU_BYTES; b++) begin
            if (swb_wmask_q[b]) begin
              s1_hit_line_c[(wd * CPU_BYTES + b) * 8 +: 8] = swb_wdata_q[8*b +: 8];
            end
          end
        end
      end
    end
  end
  always_comb begin
    s1_hit_word_c = {CPU_DATA_WIDTH{1'b0}};
    drain_word_c  = {CPU_DATA_WIDTH{1'b0}};
    for (int unsigned wd = 0; wd < WORDS_PER_LINE; wd++) begin
      if (s1_word_q == WORD_IDX_BITS'(wd)) begin
        s1_hit_word_c = sram_rdata_w[s1_hit_way_c][wd * CPU_DATA_WIDTH +: CPU_DATA_WIDTH];
      end
      if (!drain_fault_c && (wword[drain_idx_c][drain_slot_c] == WORD_IDX_BITS'(wd))) begin
        drain_word_c = e_data[drain_idx_c][wd * CPU_DATA_WIDTH +: CPU_DATA_WIDTH];
      end
    end
  end

  logic                      s1_comb_resp_valid_c;
  logic                      s1_comb_resp_fault_c;
  logic [CPU_DATA_WIDTH-1:0] s1_comb_resp_rdata_c;
  logic [ID_WIDTH-1:0]       s1_comb_resp_id_c;
  logic [EPOCH_WIDTH-1:0]    s1_comb_resp_epoch_c;
  logic                      s1_comb_resp_line_valid_c;
  logic [LINE_BITS-1:0]      s1_comb_resp_line_c;
  logic [ADDR_WIDTH-1:0]     s1_comb_resp_line_pa_c;

  logic                      s1_resp_now_c;
  assign s1_resp_now_c             = s1_valid_q && (s1_hit_c || s1_hit_only_q);
  assign s1_comb_resp_valid_c      = s1_resp_now_c || drain_valid_c;
  assign s1_comb_resp_fault_c      = s1_resp_now_c ? 1'b0 : drain_fault_c;
  assign s1_comb_resp_rdata_c      = s1_resp_now_c ? (s1_hit_c ? s1_hit_word_c : {CPU_DATA_WIDTH{1'b0}}) : drain_word_c;
  assign s1_comb_resp_id_c         = s1_resp_now_c ? s1_id_q : wid[drain_idx_c][drain_slot_c];
  assign s1_comb_resp_epoch_c      = s1_resp_now_c ? s1_epoch_q : wepoch[drain_idx_c][drain_slot_c];
  // Only advertise a valid full 512-bit line on S1 load hits when all word
  // subbanks were actually read (`s1_full_line_q == 1`); 1-word subbank
  // power-gated hits leave the other 7 word subbank outputs stale/zero and
  // must NEVER poison Tile-L0 line fills. Full-line MSHR refill drains always
  // deliver all 512 bits cleanly from `e_data[drain_idx_c]`.
  assign s1_comb_resp_line_valid_c = s1_resp_now_c
                                   ? (s1_ld_hit_c && s1_full_line_q)
                                   : (drain_valid_c && !drain_fault_c && !wwe[drain_idx_c][drain_slot_c] &&
                                      !e_snooped[drain_idx_c]);
  assign s1_comb_resp_line_c       = s1_resp_now_c ? s1_hit_line_c : e_data[drain_idx_c];
  assign s1_comb_resp_line_pa_c    = s1_resp_now_c ? s1_line_q : e_line[drain_idx_c];

  assign resp_valid_o      = L1_REG_DOUT_EN ? resp_valid_q      : s1_comb_resp_valid_c;
  assign resp_fault_o      = L1_REG_DOUT_EN ? resp_fault_q      : s1_comb_resp_fault_c;
  assign resp_rdata_o      = L1_REG_DOUT_EN ? resp_rdata_q      : s1_comb_resp_rdata_c;
  assign resp_id_o         = L1_REG_DOUT_EN ? resp_id_q         : s1_comb_resp_id_c;
  assign resp_epoch_o      = L1_REG_DOUT_EN ? resp_epoch_q      : s1_comb_resp_epoch_c;
  assign resp_line_valid_o = L1_REG_DOUT_EN ? resp_line_valid_q : s1_comb_resp_line_valid_c;
  assign resp_line_o       = L1_REG_DOUT_EN ? resp_line_q       : s1_comb_resp_line_c;
  assign resp_line_pa_o    = L1_REG_DOUT_EN ? resp_line_pa_q    : s1_comb_resp_line_pa_c;

  // --------------------------------------------------------- single 1RW SRAM control
  // Pre-merged full 64b store write word: sub-word stores read ONLY their
  // target 64b word subbank in S0 and merge bytes in S1 so every SRAM data
  // write is a single unmasked full-word 1RW write (eliminating per-byte
  // multi-write-port `$memwr_v2` fanout without needing quadratic `memory_share`).
  logic [CPU_DATA_WIDTH-1:0]    s1_merged_wdata_c;
  always_comb begin
    for (int unsigned b = 0; b < CPU_BYTES; b++) begin
      s1_merged_wdata_c[b*8 +: 8] = s1_wmask_q[b] ? s1_wdata_q[b*8 +: 8]
                                                  : s1_hit_word_c[b*8 +: 8];
    end
  end

  logic                         sram_we_c;
  logic                         sram_tag_re_c;
  logic [WORDS_PER_LINE-1:0]    word_re_c;
  logic [BANK_IDX_BITS-1:0]     sram_set_c;
  logic [WAY_BITS-1:0]          sram_way_c;
  logic                         sram_wr_tag_c;
  logic [TAG_WIDTH-1:0]         sram_wtag_c;
  logic [LINE_BITS-1:0]         sram_wdata_c;
  logic [WORDS_PER_LINE-1:0]    sram_word_we_c;
  logic                         sram_cbo_zero_c;

  assign sram_cbo_zero_c = (state_q == ST_CBO_ACT) && (cbo_op_q == CBO_ZERO) && !CboZeroNop && cbo_hit_c;
  assign sram_wdata_c    = s1_st_wr_now_c  ? {WORDS_PER_LINE{s1_merged_wdata_c}}
                         : swb_drain_c     ? {WORDS_PER_LINE{swb_wdata_q}}
                         : sram_cbo_zero_c ? {LINE_BITS{1'b0}}
                         :                   inst_line_data_c;

  always_comb begin
    sram_we_c      = 1'b0;
    sram_tag_re_c  = 1'b0;
    word_re_c      = {WORDS_PER_LINE{1'b0}};
    sram_set_c     = s0_set_c;
    sram_way_c     = '0;
    sram_wr_tag_c  = 1'b0;
    sram_wtag_c    = e_line[inst_merge_idx_c][ADDR_WIDTH - 1 : OFFSET_BITS + 1 + BANK_IDX_BITS];
    sram_word_we_c = {WORDS_PER_LINE{1'b0}};

    if (s1_st_wr_now_c) begin
      // S1 store hit: explicit single-port full-word write into hit way
      sram_we_c  = |s1_wmask_q;
      sram_set_c = s1_set_q;
      sram_way_c = s1_hit_way_c;
      for (int unsigned wd = 0; wd < WORDS_PER_LINE; wd++) begin
        if ((s1_word_q == WORD_IDX_BITS'(wd)) && (|s1_wmask_q)) begin
          sram_word_we_c[wd] = 1'b1;
        end
      end
    end else if (swb_drain_c) begin
      // Deferred store-hit write buffer drain (already byte-merged in S1)
      sram_we_c  = |swb_wmask_q;
      sram_set_c = swb_set_q;
      sram_way_c = swb_way_q;
      for (int unsigned wd = 0; wd < WORDS_PER_LINE; wd++) begin
        if ((swb_word_q == WORD_IDX_BITS'(wd)) && (|swb_wmask_q)) begin
          sram_word_we_c[wd] = 1'b1;
        end
      end
    end else if ((state_q == ST_INST_WB_CAP || state_q == ST_INST_CLEAN) && !inst_snoop_abort_c) begin
      // Write newly refilled line + tag
      sram_we_c      = 1'b1;
      sram_wr_tag_c  = 1'b1;
      sram_set_c     = inst_set_q;
      sram_way_c     = inst_way_q;
      sram_word_we_c = {WORDS_PER_LINE{1'b1}};
    end else if (state_q == ST_RUN && inst_fire_c) begin
      if (!inst_cand_valid_c) begin
        // Invalid victim way: install directly in 1 cycle
        sram_we_c      = 1'b1;
        sram_wr_tag_c  = 1'b1;
        sram_set_c     = inst_cand_set_c;
        sram_way_c     = inst_cand_way_c;
        sram_word_we_c = {WORDS_PER_LINE{1'b1}};
      end else begin
        // Valid victim: read tag always; read all 8 word subbanks only if victim is dirty.
        sram_tag_re_c = 1'b1;
        word_re_c     = {WORDS_PER_LINE{inst_cand_dirty_c}};
        sram_set_c    = inst_cand_set_c;
      end
    end else if (state_q == ST_FLUSH_SCAN && bank_any_dirty_c && !wbb_valid_q) begin
      sram_tag_re_c = 1'b1;
      word_re_c     = {WORDS_PER_LINE{1'b1}};
      sram_set_c    = next_dirty_set_c;
    end else if (state_q == ST_INV_RD) begin
      sram_tag_re_c = 1'b1;
      word_re_c     = {WORDS_PER_LINE{1'b1}};
      sram_set_c    = inv_set_c;
    end else if (state_q == ST_CBO_RD) begin
      sram_tag_re_c = 1'b1;
      word_re_c     = {WORDS_PER_LINE{1'b1}};
      sram_set_c    = cbo_set_c;
    end else if (sram_cbo_zero_c) begin
      sram_we_c      = 1'b1;
      sram_set_c     = cbo_set_c;
      sram_way_c     = cbo_way_c;
      sram_word_we_c = {WORDS_PER_LINE{1'b1}};
    end else if (s0_accept_c) begin
      // Store-Skip + 64-bit Word-Subbank Read Enable (`word_re_c[7:0]`):
      // Full-word stores skip data SRAM reads completely; loads and partial-word
      // stores enable ONLY the addressed 64-bit word subbank (-87.5% switching).
      sram_tag_re_c = 1'b1;
      if (!req_we_i && req_hit_only_i) begin
        word_re_c = {WORDS_PER_LINE{1'b1}};
      end else if (!req_we_i || ((|req_wmask_i) && !(&req_wmask_i))) begin
        word_re_c = ({{(WORDS_PER_LINE-1){1'b0}}, 1'b1} << s0_word_c);
      end
      sram_set_c = s0_set_c;
    end
  end

  // ----------------------------------------- 1D 64b Word-Subbanked 1RW SRAMs
  // Explicit single-write-port / single-read-port (1RW) per word subbank and
  // per tag array so flat synthesis infers clean `$mem_v2` 1RW blocks directly
  // (default `USE_ICS55_HARD_SRAM=0`), or binds directly to official ICsprout55
  // 55nm hard SRAM macros (`USE_ICS55_HARD_SRAM=1`: 32x 128x64_m4_vt2 data +
  // optional 8x 128x32_m4_ww tag per bank).
  for (genvar w = 0; w < WAYS; w++) begin : g_way
    logic                 way_data_we_c;
    logic                 way_tag_we_c;

    assign way_data_we_c = sram_we_c && (sram_way_c == WAY_BITS'(w));
    assign way_tag_we_c  = way_data_we_c && sram_wr_tag_c;

    for (genvar wd = 0; wd < WORDS_PER_LINE; wd++) begin : g_word
      logic                      word_we_c;
      assign word_we_c = way_data_we_c && sram_word_we_c[wd];

      if (USE_ICS55_HARD_SRAM && (BANK_SETS == 128) && (CPU_DATA_WIDTH == 64)) begin : g_ics55_word
        logic [CPU_DATA_WIDTH-1:0] word_rdata_w;
        w4_sram_1rw_ics55 #(
          .DEPTH         (128),
          .DATA_W        (64),
          .USE_HARD_SRAM (1'b1)
        ) u_word_sram (
          .clk_i   (clk),
          .ce_i    (word_we_c || word_re_c[wd]),
          .we_i    (word_we_c),
          .wmask_i ({CPU_BYTES{1'b1}}),
          .addr_i  (sram_set_c),
          .wdata_i (sram_wdata_c[wd * CPU_DATA_WIDTH +: CPU_DATA_WIDTH]),
          .rdata_o (word_rdata_w)
        );
        assign sram_rdata_w[w][wd * CPU_DATA_WIDTH +: CPU_DATA_WIDTH] = word_rdata_w;
      end else begin : g_behav_word
        (* ram_style = "block" *) logic [CPU_DATA_WIDTH-1:0] word_data_q [BANK_SETS];
        logic [CPU_DATA_WIDTH-1:0] word_rdata_q;

        always_ff @(posedge clk) begin : g_word_sram
          if (word_we_c) begin
            word_data_q[sram_set_c] <= sram_wdata_c[wd * CPU_DATA_WIDTH +: CPU_DATA_WIDTH];
          end else if (word_re_c[wd]) begin
            word_rdata_q <= word_data_q[sram_set_c];
          end
        end

        assign sram_rdata_w[w][wd * CPU_DATA_WIDTH +: CPU_DATA_WIDTH] = word_rdata_q;
      end
    end

    if (USE_ICS55_HARD_SRAM && USE_ICS55_TAG_SRAM && (BANK_SETS == 128) && (TAG_WIDTH <= 64)) begin : g_ics55_tag
      logic [63:0] tag_wdata_pad_c;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [63:0] tag_rdata_pad_w;
      /* verilator lint_on UNUSEDSIGNAL */

      always_comb begin
        tag_wdata_pad_c                = 64'd0;
        tag_wdata_pad_c[TAG_WIDTH-1:0] = sram_wtag_c;
      end

      w4_sram_1rw_ics55 #(
        .DEPTH         (128),
        .DATA_W        (32),
        .USE_HARD_SRAM (1'b1)
      ) u_tag_sram_lo (
        .clk_i   (clk),
        .ce_i    (way_tag_we_c || sram_tag_re_c),
        .we_i    (way_tag_we_c),
        .wmask_i (4'hF),
        .addr_i  (sram_set_c),
        .wdata_i (tag_wdata_pad_c[31:0]),
        .rdata_o (tag_rdata_pad_w[31:0])
      );

      w4_sram_1rw_ics55 #(
        .DEPTH         (128),
        .DATA_W        (32),
        .USE_HARD_SRAM (1'b1)
      ) u_tag_sram_hi (
        .clk_i   (clk),
        .ce_i    (way_tag_we_c || sram_tag_re_c),
        .we_i    (way_tag_we_c),
        .wmask_i (4'hF),
        .addr_i  (sram_set_c),
        .wdata_i (tag_wdata_pad_c[63:32]),
        .rdata_o (tag_rdata_pad_w[63:32])
      );

      assign sram_rtag_w[w] = tag_rdata_pad_w[TAG_WIDTH-1:0];
    end else begin : g_behav_tag
      (* ram_style = "block" *) logic [TAG_WIDTH-1:0] way_tag_q [BANK_SETS];
      logic [TAG_WIDTH-1:0] rtag_q;

      always_ff @(posedge clk) begin : g_tag_sram
        if (way_tag_we_c) begin
          way_tag_q[sram_set_c] <= sram_wtag_c;
        end else if (sram_tag_re_c) begin
          rtag_q <= way_tag_q[sram_set_c];
        end
      end

      assign sram_rtag_w[w] = rtag_q;
    end
  end

  // Single shared WBB capture way/set mux (avoids 4x redundant 512b way muxes)
  logic                     wbb_cap_en_c;
  logic                     wbb_cap_zero_c;
  logic [BANK_IDX_BITS-1:0] wbb_cap_set_c;
  logic [WAY_BITS-1:0]      wbb_cap_way_c;
  always_comb begin
    wbb_cap_en_c   = 1'b0;
    wbb_cap_zero_c = 1'b0;
    wbb_cap_set_c  = inst_set_q;
    wbb_cap_way_c  = inst_way_q;
    if ((state_q == ST_INST_WB_CAP) && !inst_snoop_abort_c) begin
      wbb_cap_en_c  = 1'b1;
      wbb_cap_set_c = inst_set_q;
      wbb_cap_way_c = inst_way_q;
    end else if (state_q == ST_FLUSH_RD) begin
      wbb_cap_en_c  = 1'b1;
      wbb_cap_set_c = flush_set_q;
      wbb_cap_way_c = flush_way_q;
    end else if (state_q == ST_INV_ACT && !inv_wait_wb_q && inv_hit_c && dirty[inv_set_c][inv_way_c]) begin
      wbb_cap_en_c  = 1'b1;
      wbb_cap_set_c = inv_set_c;
      wbb_cap_way_c = inv_way_c;
    end else if (state_q == ST_CBO_ACT) begin
      if ((cbo_op_q == CBO_ZERO) && !CboZeroNop && !cbo_hit_c) begin
        wbb_cap_en_c   = 1'b1;
        wbb_cap_zero_c = 1'b1;
      end else if (cbo_hit_c && dirty[cbo_set_c][cbo_way_c] &&
                   ((cbo_op_q == CBO_CLEAN) || (cbo_op_q == CBO_FLUSH) ||
                    ((cbo_op_q == CBO_INVAL) && CboInvalAsClean))) begin
        wbb_cap_en_c  = 1'b1;
        wbb_cap_set_c = cbo_set_c;
        wbb_cap_way_c = cbo_way_c;
      end
    end
  end

  // Single decoded write port for valid/dirty/rr metadata arrays (eliminates
  // ~45k mux-bits from multi-branch packed array updates across FSM states).
  logic                     meta_clr_all_c;
  logic                     meta_val_we_c, meta_val_d_c;
  logic                     meta_dir_we_c, meta_dir_d_c;
  logic                     meta_rr_we_c;
  logic [WAY_BITS-1:0]      meta_rr_d_c;
  logic [BANK_IDX_BITS-1:0] meta_set_c;
  logic [WAY_BITS-1:0]      meta_way_c;
  always_comb begin
    meta_clr_all_c = 1'b0;
    meta_val_we_c  = 1'b0;
    meta_val_d_c   = 1'b0;
    meta_dir_we_c  = 1'b0;
    meta_dir_d_c   = 1'b0;
    meta_rr_we_c   = 1'b0;
    meta_rr_d_c    = '0;
    meta_set_c     = s1_set_q;
    meta_way_c     = s1_hit_way_c;

    if (s1_st_hit_wr_c) begin
      meta_dir_we_c = 1'b1;
      meta_dir_d_c  = 1'b1;
      meta_set_c    = s1_set_q;
      meta_way_c    = s1_hit_way_c;
    end else begin
      case (state_q)
        ST_RUN: begin
          if (inst_fire_c && !inst_cand_valid_c &&
              !(inv_pending_q && !mshr_any_valid_c && (rd_fifo_cnt_q == {ENT_CNT_BITS{1'b0}}) && !wbb_valid_q && !s1_valid_q) &&
              !(cbo_pending_q && !mshr_any_valid_c && (rd_fifo_cnt_q == {ENT_CNT_BITS{1'b0}}) && !wbb_valid_q && !s1_valid_q)) begin
            meta_val_we_c = 1'b1;
            meta_val_d_c  = 1'b1;
            meta_dir_we_c = 1'b1;
            meta_dir_d_c  = inst_dirty_c;
            meta_rr_we_c  = 1'b1;
            meta_rr_d_c   = (inst_cand_way_c == WAY_BITS'(WAYS - 1))
                          ? '0 : (inst_cand_way_c + WAY_BITS'(1));
            meta_set_c    = inst_cand_set_c;
            meta_way_c    = inst_cand_way_c;
          end
        end
        ST_INST_WB_CAP, ST_INST_CLEAN: begin
          if (!inst_snoop_abort_c) begin
            meta_val_we_c = 1'b1;
            meta_val_d_c  = 1'b1;
            meta_dir_we_c = 1'b1;
            meta_dir_d_c  = inst_dirty_c;
            meta_rr_we_c  = 1'b1;
            meta_rr_d_c   = (inst_way_q == WAY_BITS'(WAYS - 1))
                          ? '0 : (inst_way_q + WAY_BITS'(1));
            meta_set_c    = inst_set_q;
            meta_way_c    = inst_way_q;
          end
        end
        ST_FLUSH_SCAN: begin
          if (!bank_any_dirty_c) begin
            meta_clr_all_c = 1'b1;
          end
        end
        ST_FLUSH_RD: begin
          meta_val_we_c = 1'b1;
          meta_val_d_c  = 1'b0;
          meta_dir_we_c = 1'b1;
          meta_dir_d_c  = 1'b0;
          meta_set_c    = flush_set_q;
          meta_way_c    = flush_way_q;
        end
        ST_INV_ACT: begin
          if (!inv_wait_wb_q && inv_hit_c) begin
            meta_val_we_c = 1'b1;
            meta_val_d_c  = 1'b0;
            meta_dir_we_c = 1'b1;
            meta_dir_d_c  = 1'b0;
            meta_set_c    = inv_set_c;
            meta_way_c    = inv_way_c;
          end
        end
        ST_CBO_ACT: begin
          meta_set_c = cbo_set_c;
          meta_way_c = cbo_way_c;
          case (cbo_op_q)
            CBO_INVAL: begin
              if (CboInvalAsClean) begin
                if (cbo_hit_c && dirty[cbo_set_c][cbo_way_c]) begin
                  meta_dir_we_c = 1'b1;
                  meta_dir_d_c  = 1'b0;
                end
              end else if (cbo_hit_c) begin
                meta_val_we_c = 1'b1;
                meta_val_d_c  = 1'b0;
                meta_dir_we_c = 1'b1;
                meta_dir_d_c  = 1'b0;
              end
            end
            CBO_CLEAN: begin
              if (cbo_hit_c && dirty[cbo_set_c][cbo_way_c]) begin
                meta_dir_we_c = 1'b1;
                meta_dir_d_c  = 1'b0;
              end
            end
            CBO_FLUSH: begin
              if (cbo_hit_c) begin
                meta_val_we_c = 1'b1;
                meta_val_d_c  = 1'b0;
                meta_dir_we_c = 1'b1;
                meta_dir_d_c  = 1'b0;
              end
            end
            CBO_ZERO: begin
              if (!CboZeroNop && cbo_hit_c) begin
                meta_dir_we_c = 1'b1;
                meta_dir_d_c  = 1'b1;
              end
            end
          endcase
        end
        default: ;
      endcase
    end
  end

  // Dedicated UNRESET always_ff for bulk MSHR & WBB data buffers (Slang clean)
  always_ff @(posedge clk) begin : g_unreset_sram_and_bufs
    if (s0_accept_c) begin
      s1_wdata_q <= req_wdata_i;
    end
    if (s1_st_defer_c) begin
      swb_wdata_q <= s1_merged_wdata_c;
    end

    // MSHR bulk data buffers
    if (s1_miss_c) begin
      if (s1_dup_room_c) begin
        wdata[s1_dup_idx_c][s1_ap_slot_c] <= s1_wdata_q;
      end else if (s1_free_found_c) begin
        wdata[s1_free_idx_c][0] <= s1_wdata_q;
      end
    end

    if (mem_resp_valid_i && (rd_fifo_cnt_q != {ENT_CNT_BITS{1'b0}})) begin
      logic [ENT_IDX_BITS-1:0] ridx_v;
      ridx_v = rd_fifo_idx_q[rd_fifo_head_q];
      if (!mem_resp_fault_i && !e_snooped[ridx_v]) begin
        e_data[ridx_v] <= mem_resp_rdata_i;
      end
    end

    if ((state_q == ST_RUN && inst_fire_c && !inst_cand_valid_c) ||
        ((state_q == ST_INST_WB_CAP || state_q == ST_INST_CLEAN) && !inst_snoop_abort_c)) begin
      e_data[inst_merge_idx_c] <= inst_line_data_c;
    end

    // WBB data/addr capture (single shared way/set mux)
    if (wbb_cap_en_c) begin
      wbb_addr_q <= wbb_cap_zero_c
                  ? cbo_line_c
                  : {sram_rtag_w[wbb_cap_way_c], wbb_cap_set_c, BANK_ID, {OFFSET_BITS{1'b0}}};
      wbb_data_q <= wbb_cap_zero_c
                  ? {LINE_BITS{1'b0}}
                  : sram_rdata_w[wbb_cap_way_c];
    end

    // Optional L1_REG_DOUT_EN S2 response data/line payload capture (unreset)
    if (L1_REG_DOUT_EN && s1_comb_resp_valid_c) begin
      resp_rdata_q   <= s1_comb_resp_rdata_c;
      resp_line_q    <= s1_comb_resp_line_c;
      resp_line_pa_q <= s1_comb_resp_line_pa_c;
    end
  end

  // Debug view
  assign dbg_valid_o = valid[dbg_index_i][dbg_way_i];
  assign dbg_dirty_o = dirty[dbg_index_i][dbg_way_i];

`ifdef TOP0_L1D_BANK_FORMAL_OBS
  assign f_state_o            = state_q;
  assign f_inst_idx_o         = inst_idx_q;
  assign f_inst_fire_o        = inst_fire_c;
  assign f_inst_snoop_abort_o = inst_snoop_abort_c;
  always_comb begin
    for (int unsigned i = 0; i < BANK_MSHRS; i++) begin
      f_e_valid_o[i]                                 = e_valid[i];
      f_e_issued_o[i]                                = e_issued[i];
      f_e_ready_o[i]                                 = e_ready[i];
      f_e_installed_o[i]                             = e_installed[i];
      f_e_has_store_o[i]                             = e_has_store[i];
      f_e_snooped_o[i]                               = e_snooped[i];
      f_e_line_flat_o[i * ADDR_WIDTH +: ADDR_WIDTH]  = e_line[i];
    end
  end
`endif

  // --------------------------------------------------------- Control & FSM (reset)
  always_ff @(posedge clk) begin
    ev_hit_o       <= 1'b0;
    ev_miss_o      <= 1'b0;
    ev_coalesce_o  <= 1'b0;
    ev_refill_o    <= 1'b0;
    ev_writeback_o <= 1'b0;
    ev_fault_o     <= 1'b0;
    ev_evict_o     <= 1'b0;
    ev_evict_pa_o  <= '0;
    o_st_wr_valid  <= 1'b0;
    o_st_wr_pa     <= '0;
    flush_done_o   <= 1'b0;
    cbo_done_o     <= 1'b0;

    if (rst) begin
      state_q        <= ST_RUN;
      valid          <= '0;
      dirty          <= '0;
      rr             <= '0;
      rd_fifo_head_q <= '0;
      rd_fifo_tail_q <= '0;
      rd_fifo_cnt_q  <= '0;
      for (int unsigned i = 0; i < BANK_MSHRS; i++) begin
        rd_fifo_idx_q[i] <= '0;
        e_valid[i]       <= 1'b0;
        e_line[i]        <= '0;
        e_issued[i]      <= 1'b0;
        e_ready[i]       <= 1'b0;
        e_fault[i]       <= 1'b0;
        e_installed[i]   <= 1'b0;
        e_has_store[i]   <= 1'b0;
        e_snooped[i]     <= 1'b0;
        whead[i]         <= '0;
        wcnt[i]          <= '0;
        for (int unsigned k = 0; k < W; k++) begin
          wword[i][k]  <= '0;
          wwe[i][k]    <= 1'b0;
          wmask[i][k]  <= '0;
          wid[i][k]    <= '0;
          wepoch[i][k] <= '0;
        end
      end
      wbb_valid_q    <= 1'b0;
      wbb_from_cbo_q <= 1'b0;
      wbb_from_inv_q <= 1'b0;
      wbb_is_zero_q  <= 1'b0;
      swb_valid_q    <= 1'b0;
      swb_set_q      <= '0;
      swb_way_q      <= '0;
      swb_word_q     <= '0;
      swb_wmask_q    <= '0;
      swb_line_q     <= '0;
      s1_valid_q     <= 1'b0;
      s1_we_q        <= 1'b0;
      s1_full_line_q <= 1'b0;
      s1_hit_only_q  <= 1'b0;
      s1_set_q       <= '0;
      s1_tag_q       <= '0;
      s1_word_q      <= '0;
      s1_line_q      <= '0;
      s1_wmask_q     <= '0;
      s1_id_q        <= '0;
      s1_epoch_q     <= '0;
      resp_valid_q      <= 1'b0;
      resp_fault_q      <= 1'b0;
      resp_id_q         <= '0;
      resp_epoch_q      <= '0;
      resp_line_valid_q <= 1'b0;
      inst_idx_q     <= '0;
      inst_way_q     <= '0;
      inst_set_q     <= '0;
      flush_set_q    <= '0;
      flush_way_q    <= '0;
      inv_pending_q  <= 1'b0;
      inv_addr_q     <= '0;
      inv_wait_wb_q  <= 1'b0;
      cbo_pending_q  <= 1'b0;
      cbo_op_q       <= 2'd0;
      cbo_addr_q     <= '0;
    end else begin
      logic rd_push_v, rd_pop_v;
      rd_push_v = mem_req_valid_o && mem_req_ready_i && !mem_req_we_o;
      rd_pop_v  = mem_resp_valid_i && (rd_fifo_cnt_q != {ENT_CNT_BITS{1'b0}});

      // S0 -> S1 advance
      if (s0_accept_c) begin
        s1_valid_q     <= 1'b1;
        s1_we_q        <= req_we_i;
        s1_full_line_q <= (&word_re_c);
        s1_hit_only_q  <= req_hit_only_i && !req_we_i;
        s1_set_q       <= s0_set_c;
        s1_tag_q       <= s0_tag_c;
        s1_word_q      <= s0_word_c;
        s1_line_q      <= s0_line_c;
        s1_wmask_q     <= req_wmask_i;
        s1_id_q        <= req_id_i;
        s1_epoch_q     <= req_epoch_i;
      end else begin
        s1_valid_q     <= 1'b0;
        s1_hit_only_q  <= 1'b0;
      end

      // Optional S1 -> S2 registered response control (L1_REG_DOUT_EN == 1)
      if (L1_REG_DOUT_EN && s1_comb_resp_valid_c) begin
        resp_valid_q      <= 1'b1;
        resp_fault_q      <= s1_comb_resp_fault_c;
        resp_id_q         <= s1_comb_resp_id_c;
        resp_epoch_q      <= s1_comb_resp_epoch_c;
        resp_line_valid_q <= s1_comb_resp_line_valid_c &&
                             !(snoop_valid_i || snoop_all_i || inv_valid_i || flush_valid_i);
      end else begin
        resp_valid_q      <= 1'b0;
        resp_line_valid_q <= 1'b0;
      end

      // S1 hit events & store-hit dirty/snoop hook
      if (swb_drain_c) begin
        swb_valid_q <= 1'b0;
      end
      if (s1_st_defer_c) begin
        swb_valid_q <= 1'b1;
        swb_set_q   <= s1_set_q;
        swb_way_q   <= s1_hit_way_c;
        swb_word_q  <= s1_word_q;
        swb_wmask_q <= s1_wmask_q;
        swb_line_q  <= s1_line_q;
      end
      // Single-port metadata array update (valid / dirty / rr)
      if (meta_clr_all_c) begin
        valid <= '0;
        dirty <= '0;
      end else begin
        if (meta_val_we_c) valid[meta_set_c][meta_way_c] <= meta_val_d_c;
        if (meta_dir_we_c) dirty[meta_set_c][meta_way_c] <= meta_dir_d_c;
      end
      if (meta_rr_we_c) rr[meta_set_c] <= meta_rr_d_c;

      if (s1_valid_q && s1_hit_c && !s1_hit_only_q) begin
        ev_hit_o <= 1'b1;
        if (s1_we_q) begin
          o_st_wr_valid <= 1'b1;
          o_st_wr_pa    <= s1_line_q;
        end
      end

      // S1 miss allocation / coalescing
      if (s1_miss_c) begin
        ev_miss_o <= 1'b1;
        if (s1_dup_room_c) begin
          ev_coalesce_o                   <= 1'b1;
          wword[s1_dup_idx_c][s1_ap_slot_c]  <= s1_word_q;
          wwe[s1_dup_idx_c][s1_ap_slot_c]    <= s1_we_q;
          wmask[s1_dup_idx_c][s1_ap_slot_c]  <= s1_wmask_q;
          wid[s1_dup_idx_c][s1_ap_slot_c]    <= s1_id_q;
          wepoch[s1_dup_idx_c][s1_ap_slot_c] <= s1_epoch_q;
          wcnt[s1_dup_idx_c]                 <= wcnt[s1_dup_idx_c] + WCNT_BITS'(1);
          if (s1_we_q) e_has_store[s1_dup_idx_c] <= 1'b1;
        end else if (s1_free_found_c) begin
          e_valid[s1_free_idx_c]     <= 1'b1;
          e_line[s1_free_idx_c]      <= s1_line_q;
          e_issued[s1_free_idx_c]    <= 1'b0;
          e_ready[s1_free_idx_c]     <= 1'b0;
          e_fault[s1_free_idx_c]     <= 1'b0;
          e_installed[s1_free_idx_c] <= 1'b0;
          e_has_store[s1_free_idx_c] <= s1_we_q;
          e_snooped[s1_free_idx_c]   <= 1'b0;
          whead[s1_free_idx_c]       <= '0;
          wcnt[s1_free_idx_c]        <= WCNT_BITS'(1);
          wword[s1_free_idx_c][0]    <= s1_word_q;
          wwe[s1_free_idx_c][0]      <= s1_we_q;
          wmask[s1_free_idx_c][0]    <= s1_wmask_q;
          wid[s1_free_idx_c][0]      <= s1_id_q;
          wepoch[s1_free_idx_c][0]   <= s1_epoch_q;
        end
      end

      // Waiter drain & MSHR free
      if (drain_valid_c) begin
        whead[drain_idx_c] <= whead[drain_idx_c] + WIDX_BITS'(1);
        wcnt[drain_idx_c]  <= wcnt[drain_idx_c] - WCNT_BITS'(1);
        if (drain_free_c) begin
          e_valid[drain_idx_c] <= 1'b0;
        end
      end

      // External snoop marks in-flight MSHRs to discard & re-fetch
      if (snoop_valid_i || snoop_all_i) begin
        for (int unsigned i = 0; i < BANK_MSHRS; i++) begin
          if (e_valid[i] && !e_installed[i] && !e_fault[i] &&
              (snoop_all_i || (e_line[i] == snoop_line_c))) begin
            if (e_ready[i]) begin
              // Already received pre-snoop line before install: re-issue fresh read
              e_ready[i]   <= 1'b0;
              e_issued[i]  <= 1'b0;
              e_snooped[i] <= 1'b0;
            end else if (e_issued[i]) begin
              e_snooped[i] <= 1'b1;
            end
          end
        end
      end

      // Memory read FIFO push/pop
      if (rd_push_v) begin
        rd_fifo_idx_q[rd_fifo_tail_q] <= rd_issue_idx_c;
        rd_fifo_tail_q <= (rd_fifo_tail_q == ENT_IDX_BITS'(BANK_MSHRS - 1))
                          ? '0 : (rd_fifo_tail_q + ENT_IDX_BITS'(1));
        e_issued[rd_issue_idx_c] <= 1'b1;
`ifndef MOSAIC_CACHE_MUTANT_P0_4_SNOOP_ST_INSTALL
        if ((snoop_valid_i || snoop_all_i) &&
            (snoop_all_i || (e_line[rd_issue_idx_c] == snoop_line_c))) begin
          e_snooped[rd_issue_idx_c] <= 1'b1;
        end
`endif
      end
      if (rd_pop_v) begin
        logic [ENT_IDX_BITS-1:0] ridx_v;
        logic                    snoop_hit_ridx_v;
        ridx_v = rd_fifo_idx_q[rd_fifo_head_q];
        snoop_hit_ridx_v = e_snooped[ridx_v] ||
                           ((snoop_valid_i || snoop_all_i) &&
                            (snoop_all_i || (e_line[ridx_v] == snoop_line_c)));
        rd_fifo_head_q <= (rd_fifo_head_q == ENT_IDX_BITS'(BANK_MSHRS - 1))
                          ? '0 : (rd_fifo_head_q + ENT_IDX_BITS'(1));
        if (snoop_hit_ridx_v) begin
          // Discard pre-snoop refill data and re-issue cleanly
          e_issued[ridx_v]  <= 1'b0;
          e_snooped[ridx_v] <= 1'b0;
        end else if (mem_resp_fault_i) begin
          e_fault[ridx_v] <= 1'b1;
          ev_fault_o      <= 1'b1;
        end else begin
          e_ready[ridx_v] <= 1'b1;
        end
      end
      rd_fifo_cnt_q <= rd_fifo_cnt_q + ENT_CNT_BITS'(rd_push_v) - ENT_CNT_BITS'(rd_pop_v);

      // WBB drain acceptance by memory bridge
      if (mem_req_valid_o && mem_req_ready_i && mem_req_we_o) begin
        wbb_valid_q    <= 1'b0;
        wbb_from_cbo_q <= 1'b0;
        wbb_from_inv_q <= 1'b0;
        wbb_is_zero_q  <= 1'b0;
        if (!wbb_is_zero_q) ev_writeback_o <= 1'b1;
      end

      // Latch invalidate & CBO requests
      if (inv_valid_i && !inv_pending_q) begin
        inv_pending_q <= 1'b1;
        inv_addr_q    <= inv_addr_i;
      end
      if (cbo_valid_i && cbo_ready_o) begin
        cbo_pending_q <= 1'b1;
        cbo_op_q      <= cbo_op_i;
        cbo_addr_q    <= cbo_addr_i;
      end

      // Main Bank FSM
      case (state_q)
        ST_RUN: begin
          if (inv_pending_q && !mshr_any_valid_c && (rd_fifo_cnt_q == {ENT_CNT_BITS{1'b0}}) &&
              !wbb_valid_q && !swb_valid_q && !s1_valid_q && !(L1_REG_DOUT_EN && resp_valid_q)) begin
            state_q       <= ST_INV_RD;
            inv_wait_wb_q <= 1'b0;
          end else if (cbo_pending_q && !mshr_any_valid_c && (rd_fifo_cnt_q == {ENT_CNT_BITS{1'b0}}) &&
                       !wbb_valid_q && !swb_valid_q && !s1_valid_q && !(L1_REG_DOUT_EN && resp_valid_q)) begin
            state_q <= ST_CBO_RD;
          end else if (inst_fire_c) begin
            inst_idx_q <= inst_cand_idx_c;
            inst_way_q <= inst_cand_way_c;
            inst_set_q <= inst_cand_set_c;
            if (!inst_cand_valid_c) begin
              // Direct 1-cycle install into invalid way
              e_installed[inst_cand_idx_c] <= 1'b1;
              ev_refill_o <= 1'b1;
              if (inst_dirty_c) begin
                o_st_wr_valid <= 1'b1;
                o_st_wr_pa    <= e_line[inst_cand_idx_c];
              end
            end else if (inst_cand_dirty_c) begin
              state_q <= ST_INST_WB_CAP;
            end else begin
              state_q <= ST_INST_CLEAN;
            end
          end else if (flush_valid_i && !mshr_any_valid_c && (rd_fifo_cnt_q == {ENT_CNT_BITS{1'b0}}) &&
                       !wbb_valid_q && !swb_valid_q && !s1_valid_q &&
                       !(L1_REG_DOUT_EN && resp_valid_q) &&
                       !inv_pending_q && !cbo_pending_q) begin
            state_q <= ST_FLUSH_SCAN;
          end
        end

        ST_INST_WB_CAP: begin
          // Victim tag/data captured into WBB in unreset block; install new line
          // unless a matching peer snoop aborted the stale pre-snoop refill (P0-4).
          if (!inst_snoop_abort_c) begin
            wbb_valid_q    <= 1'b1;
            wbb_from_cbo_q <= 1'b0;
            wbb_from_inv_q <= 1'b0;
            wbb_is_zero_q  <= 1'b0;
            ev_evict_o     <= 1'b1;
            ev_evict_pa_o  <= {sram_rtag_w[inst_way_q], inst_set_q, BANK_ID, {OFFSET_BITS{1'b0}}};
            e_installed[inst_idx_q] <= 1'b1;
            ev_refill_o <= 1'b1;
            if (inst_dirty_c) begin
              o_st_wr_valid <= 1'b1;
              o_st_wr_pa    <= e_line[inst_idx_q];
            end
          end
          state_q <= ST_RUN;
        end

        ST_INST_CLEAN: begin
          if (!inst_snoop_abort_c) begin
            ev_evict_o     <= 1'b1;
            ev_evict_pa_o  <= {sram_rtag_w[inst_way_q], inst_set_q, BANK_ID, {OFFSET_BITS{1'b0}}};
            e_installed[inst_idx_q] <= 1'b1;
            ev_refill_o <= 1'b1;
            if (inst_dirty_c) begin
              o_st_wr_valid <= 1'b1;
              o_st_wr_pa    <= e_line[inst_idx_q];
            end
          end
          state_q <= ST_RUN;
        end

        ST_FLUSH_SCAN: begin
          if (!bank_any_dirty_c) begin
            // 1-cycle fast clean termination (Tile-L0 already invalidated via inv_all)
            state_q <= wbb_valid_q ? ST_FLUSH_WAIT : ST_FLUSH_DONE;
          end else if (!wbb_valid_q) begin
            flush_set_q <= next_dirty_set_c;
            flush_way_q <= next_dirty_way_c;
            state_q     <= ST_FLUSH_RD;
          end
        end

        ST_FLUSH_RD: begin
          wbb_valid_q    <= 1'b1;
          wbb_from_cbo_q <= 1'b0;
          wbb_from_inv_q <= 1'b0;
          wbb_is_zero_q  <= 1'b0;
          ev_evict_o     <= 1'b1;
          ev_evict_pa_o  <= {sram_rtag_w[flush_way_q], flush_set_q, BANK_ID, {OFFSET_BITS{1'b0}}};
          state_q <= ST_FLUSH_SCAN;
        end

        ST_FLUSH_WAIT: begin
          if (!wbb_valid_q) begin
            state_q <= ST_FLUSH_DONE;
          end
        end

        ST_FLUSH_DONE: begin
          flush_done_o <= 1'b1;
          state_q      <= ST_RUN;
        end

        ST_INV_RD: begin
          state_q <= ST_INV_ACT;
        end

        ST_INV_ACT: begin
          if (!inv_wait_wb_q) begin
            if (inv_hit_c) begin
              ev_evict_o    <= 1'b1;
              ev_evict_pa_o <= {sram_rtag_w[inv_way_c], inv_set_c, BANK_ID, {OFFSET_BITS{1'b0}}};
              if (dirty[inv_set_c][inv_way_c]) begin
                wbb_valid_q    <= 1'b1;
                wbb_from_inv_q <= 1'b1;
                wbb_is_zero_q  <= 1'b0;
                inv_wait_wb_q  <= 1'b1;
              end else begin
                inv_pending_q <= 1'b0;
                state_q       <= ST_RUN;
              end
            end else begin
              inv_pending_q <= 1'b0;
              state_q       <= ST_RUN;
            end
          end else if (!wbb_valid_q) begin
            inv_wait_wb_q <= 1'b0;
            inv_pending_q <= 1'b0;
            state_q       <= ST_RUN;
          end
        end

        ST_CBO_RD: begin
          state_q <= ST_CBO_ACT;
        end

        ST_CBO_ACT: begin
          case (cbo_op_q)
            CBO_INVAL: begin
              if (CboInvalAsClean) begin
                if (cbo_hit_c && dirty[cbo_set_c][cbo_way_c]) begin
                  wbb_valid_q    <= 1'b1;
                  wbb_from_cbo_q <= 1'b1;
                  wbb_is_zero_q  <= 1'b0;
                  state_q <= ST_CBO_WAIT_WB;
                end else begin
                  cbo_pending_q <= 1'b0;
                  cbo_done_o    <= 1'b1;
                  state_q       <= ST_RUN;
                end
              end else begin
                if (cbo_hit_c) begin
                  ev_evict_o    <= 1'b1;
                  ev_evict_pa_o <= {sram_rtag_w[cbo_way_c], cbo_set_c, BANK_ID, {OFFSET_BITS{1'b0}}};
                end
                cbo_pending_q <= 1'b0;
                cbo_done_o    <= 1'b1;
                state_q       <= ST_RUN;
              end
            end
            CBO_CLEAN: begin
              if (cbo_hit_c && dirty[cbo_set_c][cbo_way_c]) begin
                wbb_valid_q    <= 1'b1;
                wbb_from_cbo_q <= 1'b1;
                wbb_is_zero_q  <= 1'b0;
                state_q <= ST_CBO_WAIT_WB;
              end else begin
                cbo_pending_q <= 1'b0;
                cbo_done_o    <= 1'b1;
                state_q       <= ST_RUN;
              end
            end
            CBO_FLUSH: begin
              if (cbo_hit_c) begin
                ev_evict_o    <= 1'b1;
                ev_evict_pa_o <= {sram_rtag_w[cbo_way_c], cbo_set_c, BANK_ID, {OFFSET_BITS{1'b0}}};
                if (dirty[cbo_set_c][cbo_way_c]) begin
                  wbb_valid_q    <= 1'b1;
                  wbb_from_cbo_q <= 1'b1;
                  wbb_is_zero_q  <= 1'b0;
                  state_q <= ST_CBO_WAIT_WB;
                end else begin
                  cbo_pending_q <= 1'b0;
                  cbo_done_o    <= 1'b1;
                  state_q       <= ST_RUN;
                end
              end else begin
                cbo_pending_q <= 1'b0;
                cbo_done_o    <= 1'b1;
                state_q       <= ST_RUN;
              end
            end
            CBO_ZERO: begin
              if (CboZeroNop) begin
                cbo_pending_q <= 1'b0;
                cbo_done_o    <= 1'b1;
                state_q       <= ST_RUN;
              end else if (cbo_hit_c) begin
                ev_evict_o    <= 1'b1;
                ev_evict_pa_o <= cbo_line_c;
                o_st_wr_valid <= 1'b1;
                o_st_wr_pa    <= cbo_line_c;
                cbo_pending_q <= 1'b0;
                cbo_done_o    <= 1'b1;
                state_q       <= ST_RUN;
              end else begin
                wbb_valid_q    <= 1'b1;
                wbb_from_cbo_q <= 1'b1;
                wbb_is_zero_q  <= 1'b1;
                ev_evict_o     <= 1'b1;
                ev_evict_pa_o  <= cbo_line_c;
                state_q        <= ST_CBO_WAIT_WB;
              end
            end
          endcase
        end

        ST_CBO_WAIT_WB: begin
          if (!wbb_valid_q) begin
            cbo_pending_q <= 1'b0;
            cbo_done_o    <= 1'b1;
            state_q       <= ST_RUN;
          end
        end

        default: state_q <= ST_RUN;
      endcase
    end
  end

endmodule

`endif  // MOSAIC_CACHE_BANK_SV_
`resetall
