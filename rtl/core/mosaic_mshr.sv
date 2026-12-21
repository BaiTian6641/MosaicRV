// ============================================================================
// mosaic_mshr -- a non-blocking L1 read path with an outstanding-miss table.
// Work package I-043 / Wave 20B Track 4 synchronous 1RW SRAM upgrade.
// CASE=cache.mshr_nonblocking.
//
// Storage architecture:
//   * Per-way 1D clock-only unreset synchronous 1RW `$mem_v2` SRAMs for data
//     (`way_data_q[SETS]`) and tag (`way_tag_q[SETS]` when `SYNC_TAG_EN=1`),
//     gated strictly by `CE = way_we_c || (req_valid && req_ready)` so idle,
//     stalled, and line-buffer-hit cycles incur zero SRAM bitline switching.
//   * `SYNC_TAG_EN = 1'b1` (enabled by `mosaic_l1_cache_path` on L1I): clean
//     S0->S1 synchronous 1RW Tag + Data SRAM pipeline (1-cycle hit when
//     `L1_REG_DOUT_EN = 1'b0`; 2-cycle registered-DOUT hit when
//     `L1_REG_DOUT_EN = 1'b1` for slow 130nm SRAM `t_ck2q`).
//   * `SYNC_TAG_EN = 1'b0` (default for standalone `SETS=8` unit testbench):
//     preserves 0-cycle tag inspect for 1-cycle `CancelBeforeIssue`/`TryIssue`
//     unit checks while still using synchronous 1RW `way_data_q` SRAM reads.
// ============================================================================

`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*inv_ready_o*"
lint_off -rule PINMISSING -file "*" -match "*inv_done_o*"
lint_off -rule PINMISSING -file "*" -match "*resp_line_way_o*"
lint_off -rule PINMISSING -file "*" -match "*mem_req_way_o*"
lint_off -rule PINMISSING -file "*" -match "*install_valid_o*"
lint_off -rule PINMISSING -file "*" -match "*install_set_o*"
lint_off -rule PINMISSING -file "*" -match "*install_way_o*"
lint_off -rule PINMISSING -file "*" -match "*inv_hit_valid_o*"
lint_off -rule PINMISSING -file "*" -match "*inv_hit_set_o*"
lint_off -rule PINMISSING -file "*" -match "*inv_hit_way_o*"
`verilog
`endif

`default_nettype none
`resetall

module mosaic_mshr #(
  parameter int CPU_DATA_WIDTH = 64,    // bits per CPU access (a word)
  parameter int LINE_BYTES     = 32,    // bytes per line, power of two
  parameter int SETS           = 8,     // sets
  parameter int WAYS           = 1,     // associativity (1 = direct-mapped)
  parameter int ADDR_WIDTH     = 32,    // physical address width
  parameter int MSHR_ENTRIES   = 4,     // outstanding-miss entries
  parameter int ID_WIDTH       = 3,     // request id bits (1 << ID_WIDTH ids)
  parameter bit SYNC_TAG_EN         = 1'b0,  // 1 = S0->S1 sync 1RW tag + data SRAM
  parameter bit L1_REG_DOUT_EN      = 1'b0,  // 1 = register S1 hit DOUT (2-cycle hit)
  parameter bit USE_ICS55_HARD_SRAM = 1'b0,  // 1 = bind official ICsprout55 55nm macros
  // Derived, and therefore not overridable.
  localparam int CPU_BYTES      = CPU_DATA_WIDTH / 8,
  localparam int LINE_BITS      = LINE_BYTES * 8,
  localparam int WORDS_PER_LINE = LINE_BYTES / CPU_BYTES,
  localparam int OFFSET_BITS    = $clog2(LINE_BYTES),
  localparam int INDEX_BITS     = $clog2(SETS),
  localparam int WAY_BITS       = (WAYS > 1) ? $clog2(WAYS) : 1,
  localparam int TAG_WIDTH      = ADDR_WIDTH - OFFSET_BITS - INDEX_BITS,
  localparam int WORD_BITS      = $clog2(CPU_BYTES),          // byte-in-word bits
  localparam int WORD_IDX_BITS  = OFFSET_BITS - WORD_BITS,    // word-in-line bits
  localparam int IDS            = 1 << ID_WIDTH,
  localparam int ENT_IDX_BITS   = (MSHR_ENTRIES > 1) ? $clog2(MSHR_ENTRIES) : 1,
  localparam int ENT_CNT_BITS   = $clog2(MSHR_ENTRIES + 1),
  localparam int WT_CNT_BITS    = $clog2(MSHR_ENTRIES * IDS + 1)
) (
  input  logic                        clk,
  input  logic                        rst,

  // ------------------------------------------------------------ CPU request
  input  logic                        req_valid,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [ADDR_WIDTH-1:0]       req_addr,   // byte address, word aligned
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [ID_WIDTH-1:0]         req_id,
  output logic                        req_ready,

  // --------------------------------------------------- cancellation of one id
  input  logic                        cancel_valid,
  input  logic [ID_WIDTH-1:0]         cancel_id,

  // ----------------------------------------------------------- CPU response
  output logic                        resp_valid,
  output logic [ID_WIDTH-1:0]         resp_id,
  output logic [CPU_DATA_WIDTH-1:0]   resp_rdata,
  output logic                        resp_fault,
  output logic                        resp_line_valid_o,
  output logic [LINE_BITS-1:0]        resp_line_o,

  // ----------------------------------------------------------------- flush
  input  logic                        flush_valid,
  output logic                        flush_ready,
  output logic                        flush_done,
  output logic                        flush_busy,

  // ------------------------------------------------------ single-line invalidate
  input  logic                        inv_valid_i = 1'b0,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [ADDR_WIDTH-1:0]       inv_addr_i  = {ADDR_WIDTH{1'b0}},
  /* verilator lint_on UNUSEDSIGNAL */
  output logic                        inv_ready_o,
  output logic                        inv_done_o,

  // ----------------------------------------------------------- memory port
  output logic                        mem_req_valid,
  output logic [ADDR_WIDTH-1:0]       mem_req_addr,   // line aligned
  input  logic                        mem_req_ready,
  input  logic                        mem_resp_valid,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [ADDR_WIDTH-1:0]       mem_resp_addr,  // line aligned
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [LINE_BITS-1:0]        mem_resp_rdata,
  input  logic                        mem_resp_fault,

  // -------------------------------------------------------- state inspection
  input  logic [INDEX_BITS-1:0]       dbg_index,
  input  logic [WAY_BITS-1:0]         dbg_way,
  output logic                        dbg_valid,
  output logic [TAG_WIDTH-1:0]        dbg_tag,
  output logic [LINE_BITS-1:0]        dbg_data,
  output logic [ENT_CNT_BITS-1:0]     dbg_outstanding,
  output logic [WT_CNT_BITS-1:0]      dbg_waiters,

  // ------------------------------------------------------------ trace events
  output logic                        ev_hit,
  output logic                        ev_miss,
  output logic                        ev_coalesce,
  output logic                        ev_refill,
  output logic                        ev_fault,
  output logic                        ev_cancel,
  output logic                        ev_drop,

  // ----------------------------------------- W4 v3.1 physical way co-indexing
  output logic [WAY_BITS-1:0]         resp_line_way_o,
  output logic [WAY_BITS-1:0]         mem_req_way_o,
  output logic                        install_valid_o,
  output logic [INDEX_BITS-1:0]       install_set_o,
  output logic [WAY_BITS-1:0]         install_way_o,
  output logic                        inv_hit_valid_o,
  output logic [INDEX_BITS-1:0]       inv_hit_set_o,
  output logic [WAY_BITS-1:0]         inv_hit_way_o
);

  // Elaboration guards
  generate
    if ((1 << OFFSET_BITS) != LINE_BYTES) begin : g_bad_line_bytes
      mosaic_mshr_contract_violation i_line_bytes ();
    end
    if ((1 << INDEX_BITS) != SETS) begin : g_bad_sets
      mosaic_mshr_contract_violation i_sets ();
    end
    if ((TAG_WIDTH < 1) || ((1 << WORD_BITS) != CPU_BYTES)) begin : g_bad_tag
      mosaic_mshr_contract_violation i_tag ();
    end
    if ((MSHR_ENTRIES < 1) || (IDS < 2)) begin : g_bad_entries
      mosaic_mshr_contract_violation i_entries ();
    end
    // Build-time hard-SRAM elaboration guard (Wave 27.2A): forbid silent 0-macro
    // behavioral fallback when USE_ICS55_HARD_SRAM=1 is requested on unsupported
    // set/way/line/tag geometries. Supported official ICsprout55 mappings are
    // SETS=256, LINE_BITS=512, WAYS in {2,4} (32 KiB 2-way or 64 KiB 4-way),
    // SYNC_TAG_EN=1, TAG_WIDTH<=64.
    if (USE_ICS55_HARD_SRAM &&
        ((SETS != 256) || (LINE_BITS != 512) || ((WAYS != 2) && (WAYS != 4)) ||
         !SYNC_TAG_EN || (TAG_WIDTH > 64))) begin : g_bad_ics55_hard_sram_geom
      $error("mosaic_mshr: USE_ICS55_HARD_SRAM=1 forbids silent behavioral fallback; requires SETS=256, LINE_BITS=512, WAYS in {2,4}, SYNC_TAG_EN=1, TAG_WIDTH<=64 (got SETS=%0d LINE_BITS=%0d WAYS=%0d SYNC_TAG_EN=%0d TAG_WIDTH=%0d)",
             SETS, LINE_BITS, WAYS, SYNC_TAG_EN, TAG_WIDTH);
      mosaic_mshr_contract_violation i_ics55_hard_sram_geom ();
`ifndef SYNTHESIS
      initial begin
        $fatal(1, "mosaic_mshr: unsupported USE_ICS55_HARD_SRAM=1 geometry SETS=%0d LINE_BITS=%0d WAYS=%0d SYNC_TAG_EN=%0d TAG_WIDTH=%0d",
               SETS, LINE_BITS, WAYS, SYNC_TAG_EN, TAG_WIDTH);
      end
`endif
    end
  endgenerate

  // ------------------------------------------------------------------ metadata
  logic [SETS-1:0][WAYS-1:0]     valid;
  logic [SETS-1:0][WAY_BITS-1:0] rr;      // round-robin victim pointer per set

  logic [WAYS-1:0][LINE_BITS-1:0] sram_rdata_w;
  logic [WAYS-1:0][TAG_WIDTH-1:0] sram_rtag_w;

  // ------------------------------------------------------------------ MSHR
  logic                     e_valid   [MSHR_ENTRIES];
  logic [ADDR_WIDTH-1:0]    e_line    [MSHR_ENTRIES];
  logic                     e_issued  [MSHR_ENTRIES];
  logic                     e_ready   [MSHR_ENTRIES];
  logic                     e_fault   [MSHR_ENTRIES];
  logic                     e_served  [MSHR_ENTRIES];
  logic [IDS-1:0]           e_waiters [MSHR_ENTRIES];
  logic [WORD_IDX_BITS-1:0] e_word    [MSHR_ENTRIES][IDS];
  logic [LINE_BITS-1:0]     e_data    [MSHR_ENTRIES];

  // Hit response registers
  logic                      hit_resp_valid_r;
  logic [ID_WIDTH-1:0]       hit_resp_id_r;
  logic [WAY_BITS-1:0]       hit_resp_way_r;
  logic [WORD_IDX_BITS-1:0]  hit_resp_word_r;
  logic [CPU_DATA_WIDTH-1:0] hit_resp_data_r;
  logic [LINE_BITS-1:0]      hit_resp_line_r;

  // S1 lookup pipeline registers (used when SYNC_TAG_EN == 1)
  logic                      s1_valid_q;
  logic [INDEX_BITS-1:0]     s1_set_q;
  logic [TAG_WIDTH-1:0]      s1_tag_q;
  logic [WORD_IDX_BITS-1:0]  s1_word_q;
  logic [ADDR_WIDTH-1:0]     s1_line_q;
  logic [ID_WIDTH-1:0]       s1_id_q;

  logic                      flushing_q;
  logic                      flush_done_r;
  logic                      inv_busy_q;
  logic                      inv_done_r;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [INDEX_BITS-1:0]     inv_set_q;
  logic [TAG_WIDTH-1:0]      inv_tag_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [INDEX_BITS-1:0]     inv_req_set_c;
  logic [TAG_WIDTH-1:0]      inv_req_tag_c;
  logic                      inv_accept_c;
  assign inv_req_set_c = inv_addr_i[OFFSET_BITS + INDEX_BITS - 1 : OFFSET_BITS];
  assign inv_req_tag_c = inv_addr_i[ADDR_WIDTH - 1 : OFFSET_BITS + INDEX_BITS];

  // --------------------------------------------------------- S0 request decode
  logic [INDEX_BITS-1:0]    req_index;
  logic [TAG_WIDTH-1:0]     req_tag;
  logic [WORD_IDX_BITS-1:0] req_word;
  logic [ADDR_WIDTH-1:0]    req_line;
  assign req_index = req_addr[OFFSET_BITS + INDEX_BITS - 1 : OFFSET_BITS];
  assign req_tag   = req_addr[ADDR_WIDTH - 1 : OFFSET_BITS + INDEX_BITS];
  assign req_word  = req_addr[OFFSET_BITS - 1 : WORD_BITS];
  assign req_line  = {req_addr[ADDR_WIDTH - 1 : OFFSET_BITS], {OFFSET_BITS{1'b0}}};

`ifdef MOSAIC_MSHR_MUTANT_NO_COALESCE
  localparam bit COALESCE_EN = 1'b0;
`else
  localparam bit COALESCE_EN = 1'b1;
`endif

`ifdef MOSAIC_MSHR_MUTANT_CANCEL_IGNORED
  localparam bit CANCEL_APPLY = 1'b0;
`else
  localparam bit CANCEL_APPLY = 1'b1;
`endif

  // -------------------------------------------------------- response matching
  logic [ADDR_WIDTH-1:0]   mem_resp_line;
  logic [MSHR_ENTRIES-1:0] resp_match;
  assign mem_resp_line = {mem_resp_addr[ADDR_WIDTH - 1 : OFFSET_BITS], {OFFSET_BITS{1'b0}}};

  always_comb begin : comb_resp_match
    for (int unsigned i = 0; i < MSHR_ENTRIES; i++) begin
      resp_match[i] = e_valid[i] && e_issued[i] && !e_ready[i] && !e_fault[i] &&
                      (e_line[i] == mem_resp_line);
    end
  end

  // ------------------------------------------------------------ memory issue
  logic                    issue_valid;
  logic [ADDR_WIDTH-1:0]   issue_addr;
  logic [ENT_IDX_BITS-1:0] issue_idx;
  always_comb begin : comb_mem_issue
    issue_valid = 1'b0;
    issue_addr  = '0;
    issue_idx   = '0;
    for (int unsigned i = 0; i < MSHR_ENTRIES; i++) begin
      if (!issue_valid && e_valid[i] && !e_issued[i] && !e_ready[i] && !e_fault[i] &&
          (e_waiters[i] != {IDS{1'b0}})) begin
        issue_valid = 1'b1;
        issue_addr  = e_line[i];
        issue_idx   = i[ENT_IDX_BITS-1:0];
      end
    end
  end
  assign mem_req_valid = issue_valid;
  assign mem_req_addr  = issue_addr;
  assign mem_req_way_o = rr[issue_addr[OFFSET_BITS + INDEX_BITS - 1 : OFFSET_BITS]];

  // ------------------------------------------------------------- drain select
  logic                    drain_cand_c;
  logic [ENT_IDX_BITS-1:0] drain_idx;
  logic [ID_WIDTH-1:0]     drain_id;
  always_comb begin : comb_drain_sel
    drain_cand_c = 1'b0;
    drain_idx    = '0;
    for (int unsigned i = 0; i < MSHR_ENTRIES; i++) begin
      if (!drain_cand_c && e_valid[i] && (e_ready[i] || e_fault[i]) &&
          (e_waiters[i] != {IDS{1'b0}})) begin
        drain_cand_c = 1'b1;
        drain_idx    = i[ENT_IDX_BITS-1:0];
      end
    end
  end
  always_comb begin : comb_drain_id
    drain_id = '0;
    for (int unsigned k = 0; k < IDS; k++) begin
      if (e_waiters[drain_idx][k]) begin
        drain_id = k[ID_WIDTH-1:0];
        break;
      end
    end
  end

  // ------------------------------------------------------ Tag compare & MSHR lookups
  logic [WAYS-1:0]     way_hit_c;
  logic [WAY_BITS-1:0] hit_way_c;
  logic                hit_c;
  logic [TAG_WIDTH-1:0] cmp_tag_c;
  logic [INDEX_BITS-1:0] cmp_set_c;

  assign cmp_tag_c = SYNC_TAG_EN ? s1_tag_q : req_tag;
  assign cmp_set_c = SYNC_TAG_EN ? s1_set_q : req_index;

  always_comb begin : comb_tag_cmp
    logic found_way_v;
    way_hit_c   = '0;
    hit_way_c   = '0;
    found_way_v = 1'b0;
    for (int unsigned w = 0; w < WAYS; w++) begin
      if (valid[cmp_set_c][w] && (sram_rtag_w[w] == cmp_tag_c)) begin
        way_hit_c[w] = 1'b1;
        if (!found_way_v) begin
          found_way_v = 1'b1;
          hit_way_c   = w[WAY_BITS-1:0];
        end
      end
    end
    hit_c = |way_hit_c;
  end

  logic                    alloc_dup_found_c, alloc_free_found_c;
  logic [ENT_IDX_BITS-1:0] alloc_dup_idx_c, alloc_free_idx_c;
  logic                    s0_dup_live_c;
  logic [ENT_CNT_BITS-1:0] mshr_free_cnt_c;
  logic [ENT_CNT_BITS-1:0] outstanding_count;
  logic [ADDR_WIDTH-1:0]   alloc_line_c;

  assign alloc_line_c = SYNC_TAG_EN ? s1_line_q : req_line;

  always_comb begin : comb_mshr_lookup
    logic [ENT_CNT_BITS:0] occ_v;
    alloc_dup_found_c  = 1'b0;
    alloc_dup_idx_c    = '0;
    alloc_free_found_c = 1'b0;
    alloc_free_idx_c   = '0;
    s0_dup_live_c      = 1'b0;
    occ_v              = '0;
    for (int unsigned i = 0; i < MSHR_ENTRIES; i++) begin
      if (e_valid[i]) begin
        occ_v = occ_v + {{ENT_CNT_BITS{1'b0}}, 1'b1};
        if (!alloc_dup_found_c && (!SYNC_TAG_EN || !e_fault[i]) &&
            (e_line[i] == alloc_line_c)) begin
          alloc_dup_found_c = 1'b1;
          alloc_dup_idx_c   = i[ENT_IDX_BITS-1:0];
        end
        if (COALESCE_EN && !e_fault[i] && (e_line[i] == req_line) &&
            !(drain_cand_c && (drain_idx == i[ENT_IDX_BITS-1:0]) &&
              (e_waiters[i] == ({{(IDS-1){1'b0}}, 1'b1} << drain_id)))) begin
          s0_dup_live_c = 1'b1;
        end
      end else if (!alloc_free_found_c) begin
        alloc_free_found_c = 1'b1;
        alloc_free_idx_c   = i[ENT_IDX_BITS-1:0];
      end
    end
    outstanding_count = occ_v[ENT_CNT_BITS-1:0];
    mshr_free_cnt_c   = ENT_CNT_BITS'(MSHR_ENTRIES) - outstanding_count;
  end

  logic alloc_dup_use_c;
  assign alloc_dup_use_c = COALESCE_EN && alloc_dup_found_c;

  // Hit response muxing:
  // - SYNC_TAG_EN=1 && L1_REG_DOUT_EN=0: 1-cycle S1 hit (`s1_fast_hit_c`)
  // - SYNC_TAG_EN=1 && L1_REG_DOUT_EN=1: 2-cycle registered S2 hit (`hit_resp_valid_r`)
  // - SYNC_TAG_EN=0: 1-cycle hit using sync `sram_rdata_w[hit_resp_way_r]` (`hit_resp_valid_r`)
  logic                      s1_cancelled_now_c;
  logic                      s1_fast_hit_c;
  logic                      s1_reg_hit_c;
  logic                      resp_from_hit;
  logic                      drain_valid;
  logic [ID_WIDTH-1:0]       hit_out_id_c;
  logic [CPU_DATA_WIDTH-1:0] s1_hit_word_c, reg_way_word_c, hit_out_word_c, drain_word_c;
  logic [LINE_BITS-1:0]      hit_out_line_c;

  assign s1_cancelled_now_c = SYNC_TAG_EN && s1_valid_q && cancel_valid &&
                              CANCEL_APPLY && (cancel_id == s1_id_q);
  assign s1_fast_hit_c      = SYNC_TAG_EN && !L1_REG_DOUT_EN &&
                              s1_valid_q && hit_c && !s1_cancelled_now_c;
  assign s1_reg_hit_c       = SYNC_TAG_EN && L1_REG_DOUT_EN &&
                              s1_valid_q && hit_c && !s1_cancelled_now_c;

  always_comb begin : comb_word_mux
    s1_hit_word_c  = {CPU_DATA_WIDTH{1'b0}};
    reg_way_word_c = {CPU_DATA_WIDTH{1'b0}};
    drain_word_c   = {CPU_DATA_WIDTH{1'b0}};
    for (int unsigned wd = 0; wd < WORDS_PER_LINE; wd++) begin
      if (s1_word_q == WORD_IDX_BITS'(wd)) begin
        s1_hit_word_c = sram_rdata_w[hit_way_c][wd * CPU_DATA_WIDTH +: CPU_DATA_WIDTH];
      end
      if (hit_resp_word_r == WORD_IDX_BITS'(wd)) begin
        reg_way_word_c = sram_rdata_w[hit_resp_way_r][wd * CPU_DATA_WIDTH +: CPU_DATA_WIDTH];
      end
      if (!e_fault[drain_idx] && (e_word[drain_idx][drain_id] == WORD_IDX_BITS'(wd))) begin
        drain_word_c = e_data[drain_idx][wd * CPU_DATA_WIDTH +: CPU_DATA_WIDTH];
      end
    end
  end

  assign resp_from_hit  = SYNC_TAG_EN
                        ? (L1_REG_DOUT_EN ? hit_resp_valid_r : s1_fast_hit_c)
                        : hit_resp_valid_r;
  assign drain_valid    = drain_cand_c && !resp_from_hit;
  assign hit_out_id_c   = (SYNC_TAG_EN && !L1_REG_DOUT_EN) ? s1_id_q : hit_resp_id_r;
  assign hit_out_word_c = SYNC_TAG_EN
                        ? (L1_REG_DOUT_EN ? hit_resp_data_r : s1_hit_word_c)
                        : (L1_REG_DOUT_EN ? hit_resp_data_r : reg_way_word_c);
  assign hit_out_line_c = SYNC_TAG_EN
                        ? (L1_REG_DOUT_EN ? hit_resp_line_r : sram_rdata_w[hit_way_c])
                        : (L1_REG_DOUT_EN ? hit_resp_line_r : sram_rdata_w[hit_resp_way_r]);

  assign resp_valid        = resp_from_hit || drain_valid;
  assign resp_fault        = resp_from_hit ? 1'b0 : e_fault[drain_idx];
  assign resp_rdata        = resp_from_hit ? hit_out_word_c : drain_word_c;
  assign resp_line_valid_o = resp_from_hit || (drain_valid && !e_fault[drain_idx]);
  assign resp_line_o       = resp_from_hit
                           ? hit_out_line_c
                           : (e_fault[drain_idx] ? {LINE_BITS{1'b0}} : e_data[drain_idx]);
  assign resp_line_way_o   = resp_from_hit
                           ? ((SYNC_TAG_EN && !L1_REG_DOUT_EN) ? hit_way_c : hit_resp_way_r)
                           : rr[e_line[drain_idx][OFFSET_BITS + INDEX_BITS - 1 : OFFSET_BITS]];
`ifdef MOSAIC_MSHR_MUTANT_WRONG_ID
  assign resp_id = resp_from_hit ? hit_out_id_c
                                 : (drain_id ^ {{(ID_WIDTH-1){1'b0}}, 1'b1});
`else
  assign resp_id = resp_from_hit ? hit_out_id_c : drain_id;
`endif

  // ------------------------------------------------------------- next state
  logic                    nx_valid   [MSHR_ENTRIES];
  logic [ADDR_WIDTH-1:0]   nx_line    [MSHR_ENTRIES];
  logic                    nx_issued  [MSHR_ENTRIES];
  logic                    nx_ready   [MSHR_ENTRIES];
  logic                    nx_fault   [MSHR_ENTRIES];
  logic                    nx_served  [MSHR_ENTRIES];
  logic [IDS-1:0]          nx_waiters [MSHR_ENTRIES];

  logic                    install_en;
  logic [ENT_IDX_BITS-1:0] install_idx;
  logic [INDEX_BITS-1:0]   install_set;
  logic [WAY_BITS-1:0]     install_way;
  logic [TAG_WIDTH-1:0]    install_tag_c;
  logic                    install_now;
  logic                    drop_now;

  // Forward declare S0 accept for SYNC_TAG_EN=0
  logic s0_accept_c;
  logic alloc_req_en_c;
  logic [ID_WIDTH-1:0]      alloc_id_c;
  logic [WORD_IDX_BITS-1:0] alloc_word_c;
  logic [IDS-1:0]           alloc_id_bit_c;
  logic [IDS-1:0]           cancel_id_bit;

  assign alloc_req_en_c = SYNC_TAG_EN ? (s1_valid_q && !hit_c && !s1_cancelled_now_c)
                                      : (s0_accept_c && !hit_c);
  assign alloc_id_c     = SYNC_TAG_EN ? s1_id_q   : req_id;
  assign alloc_word_c   = SYNC_TAG_EN ? s1_word_q : req_word;
  assign alloc_id_bit_c = {{(IDS-1){1'b0}}, 1'b1} << alloc_id_c;
  assign cancel_id_bit  = {{(IDS-1){1'b0}}, 1'b1} << cancel_id;

  // Cancel detection
  logic cancel_hit_mshr_c;
  logic cancel_hit_any;
  always_comb begin : comb_cancel_detect
    cancel_hit_mshr_c = 1'b0;
    for (int unsigned i = 0; i < MSHR_ENTRIES; i++) begin
      if (e_valid[i] && e_waiters[i][cancel_id] &&
          !(drain_valid && (drain_idx == i[ENT_IDX_BITS-1:0]) && (drain_id == cancel_id))) begin
        cancel_hit_mshr_c = 1'b1;
      end
    end
    cancel_hit_any = cancel_hit_mshr_c || (s1_cancelled_now_c && !hit_c);
  end

  always_comb begin : comb_mshr_next
    for (int unsigned i = 0; i < MSHR_ENTRIES; i++) begin
      nx_valid[i]   = e_valid[i];
      nx_line[i]    = e_line[i];
      nx_issued[i]  = e_issued[i];
      nx_ready[i]   = e_ready[i];
      nx_fault[i]   = e_fault[i];
      nx_served[i]  = e_served[i];
      nx_waiters[i] = e_waiters[i];
    end

    // R1/R2/R3 -- miss allocation or coalescing
    if (alloc_req_en_c) begin
      if (alloc_dup_use_c) begin
        nx_waiters[alloc_dup_idx_c] = nx_waiters[alloc_dup_idx_c] | alloc_id_bit_c;
      end else if (alloc_free_found_c) begin
        nx_valid[alloc_free_idx_c]   = 1'b1;
        nx_line[alloc_free_idx_c]    = alloc_line_c;
        nx_issued[alloc_free_idx_c]  = 1'b0;
        nx_ready[alloc_free_idx_c]   = 1'b0;
        nx_fault[alloc_free_idx_c]   = 1'b0;
        nx_served[alloc_free_idx_c]  = 1'b0;
        nx_waiters[alloc_free_idx_c] = alloc_id_bit_c;
      end
    end

    // Memory request accepted
    if (issue_valid && mem_req_ready) begin
      nx_issued[issue_idx] = 1'b1;
    end

    // R5 -- match memory response by line address
    if (mem_resp_valid) begin
      for (int unsigned i = 0; i < MSHR_ENTRIES; i++) begin
        if (resp_match[i]) begin
          if (mem_resp_fault) begin
            nx_fault[i] = 1'b1;
          end else begin
            nx_ready[i] = 1'b1;
          end
        end
      end
    end

    // R4 -- answer one waiter of the selected ready/fault entry
    if (drain_valid) begin
      nx_waiters[drain_idx] = nx_waiters[drain_idx] & ~({{(IDS-1){1'b0}}, 1'b1} << drain_id);
      nx_served[drain_idx]  = 1'b1;
    end

    // R6 -- drop one waiter per cancelled id
    if (cancel_valid && cancel_hit_mshr_c && CANCEL_APPLY) begin
      for (int unsigned i = 0; i < MSHR_ENTRIES; i++) begin
        if (nx_valid[i] && nx_waiters[i][cancel_id]) begin
          nx_waiters[i] = nx_waiters[i] & ~cancel_id_bit;
        end
      end
    end

    // R7/R8 -- select at most one completed entry to install, then free done entries
    install_en  = 1'b0;
    install_idx = '0;
    for (int unsigned i = 0; i < MSHR_ENTRIES; i++) begin
      if (!install_en && nx_valid[i] && nx_ready[i] &&
          (nx_waiters[i] == {IDS{1'b0}})) begin
        install_en  = 1'b1;
        install_idx = i[ENT_IDX_BITS-1:0];
      end
    end
    for (int unsigned i = 0; i < MSHR_ENTRIES; i++) begin
      if (nx_valid[i] && (nx_waiters[i] == {IDS{1'b0}})) begin
        if (nx_ready[i]) begin
          if (install_en && (install_idx == i[ENT_IDX_BITS-1:0])) nx_valid[i] = 1'b0;
        end else if (nx_fault[i]) begin
          nx_valid[i] = 1'b0;
        end else if (!nx_issued[i]) begin
          nx_valid[i] = 1'b0;
        end
      end
    end
  end

  assign install_now   = install_en && nx_served[install_idx];
  assign drop_now      = install_en && !nx_served[install_idx];
  assign install_set   = nx_line[install_idx][OFFSET_BITS+INDEX_BITS-1:OFFSET_BITS];
  assign install_way   = rr[install_set];
  assign install_tag_c = nx_line[install_idx][ADDR_WIDTH-1:OFFSET_BITS+INDEX_BITS];
  assign install_valid_o = install_now;
  assign install_set_o   = install_set;
  assign install_way_o   = install_way;

  always_comb begin : comb_inv_hit_export
    inv_hit_valid_o = 1'b0;
    inv_hit_set_o   = '0;
    inv_hit_way_o   = '0;
    if (SYNC_TAG_EN) begin
      if (inv_busy_q) begin
        for (int unsigned w = 0; w < WAYS; w++) begin
          if (!inv_hit_valid_o && valid[inv_set_q][w] && (sram_rtag_w[w] == inv_tag_q)) begin
            inv_hit_valid_o = 1'b1;
            inv_hit_set_o   = inv_set_q;
            inv_hit_way_o   = WAY_BITS'(w);
          end
        end
      end
    end else if (inv_accept_c) begin
      for (int unsigned w = 0; w < WAYS; w++) begin
        if (!inv_hit_valid_o && valid[inv_req_set_c][w] && (sram_rtag_w[w] == inv_req_tag_c)) begin
          inv_hit_valid_o = 1'b1;
          inv_hit_set_o   = inv_req_set_c;
          inv_hit_way_o   = WAY_BITS'(w);
        end
      end
    end
  end

  logic [LINE_BITS-1:0] install_data_c;
  assign install_data_c = (mem_resp_valid && !mem_resp_fault && resp_match[install_idx])
                        ? mem_resp_rdata
                        : e_data[install_idx];

  // ------------------------------------------------ S0 readiness & 1RW SRAM control
  generate
    if (SYNC_TAG_EN) begin : g_rdy_sync
      logic [ENT_CNT_BITS-1:0] mshr_free_eff_c;
      logic                    s0_same_s1_line_c;
      logic                    s0_room_c;
      logic                    s0_s1_hazard_c;

      assign s0_same_s1_line_c = s1_valid_q && (s1_line_q == req_line);
      assign mshr_free_eff_c   = mshr_free_cnt_c - ENT_CNT_BITS'(s1_valid_q);
      assign s0_room_c         = s0_dup_live_c ||
                                 (COALESCE_EN && s0_same_s1_line_c &&
                                  (mshr_free_cnt_c != {ENT_CNT_BITS{1'b0}})) ||
                                 (mshr_free_eff_c != {ENT_CNT_BITS{1'b0}});
      assign s0_s1_hazard_c    = s1_valid_q &&
                                 ((s1_id_q == req_id) || (!COALESCE_EN && s0_same_s1_line_c));
      assign req_ready         = s0_room_c && !install_now && !s0_s1_hazard_c &&
                                 !flush_valid && !flushing_q && !inv_valid_i && !inv_busy_q;
    end else begin : g_rdy_comb
      // Block S0 during single-cycle refill install so `way_data_q` is strictly 1RW!
      logic comb_install_pend_c;
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_sync_rdy_c;
      assign unused_sync_rdy_c = s0_dup_live_c ^ (^mshr_free_cnt_c);
      /* verilator lint_on UNUSEDSIGNAL */
      assign comb_install_pend_c = drain_cand_c && !hit_resp_valid_r &&
                                   e_ready[drain_idx] &&
                                   (e_waiters[drain_idx] == ({{(IDS-1){1'b0}}, 1'b1} << drain_id));
      assign req_ready = (hit_c || alloc_dup_use_c || alloc_free_found_c) &&
                         !comb_install_pend_c &&
                         !(L1_REG_DOUT_EN && hit_resp_valid_r) &&
                         !flush_valid && !flushing_q && !inv_valid_i && !inv_busy_q;
    end
  endgenerate

  assign s0_accept_c  = req_valid && req_ready;
  assign flush_ready  = !flushing_q && !inv_busy_q && !s1_valid_q && !hit_resp_valid_r;
  assign flush_busy   = flushing_q;
  assign flush_done   = flush_done_r;
  assign inv_ready_o  = !flushing_q && !flush_valid && !inv_busy_q && !s1_valid_q &&
                        !hit_resp_valid_r && !install_now &&
                        (outstanding_count == {ENT_CNT_BITS{1'b0}});
  assign inv_accept_c = inv_valid_i && inv_ready_o;
  assign inv_done_o   = inv_done_r;

  // Same-64B-line sequential fetch suppression (`Power #5`): when S1 already read
  // the exact same cache line (`rtag_q` and `rdata_q` hold Set `req_index` with
  // zero intervening install/flush), skip re-asserting 1RW SRAM read enable.
  logic                  sram_same_line_skip_c;
  logic                  sram_re_c;
  logic [INDEX_BITS-1:0] sram_set_c;
  logic                  tag_sram_re_c;
  logic [INDEX_BITS-1:0] tag_sram_set_c;
  assign sram_same_line_skip_c = SYNC_TAG_EN && s1_valid_q && (s1_line_q == req_line);
  assign sram_re_c             = SYNC_TAG_EN ? (s0_accept_c && !sram_same_line_skip_c)
                                             : (s0_accept_c && hit_c);
  assign sram_set_c            = install_now ? install_set : req_index;
  assign tag_sram_re_c         = sram_re_c || (SYNC_TAG_EN && inv_accept_c);
  assign tag_sram_set_c        = install_now ? install_set
                                             : ((SYNC_TAG_EN && inv_accept_c) ? inv_req_set_c : req_index);

  // ------------------------------------------------ 1D per-way synchronous 1RW SRAMs
  // Default `USE_ICS55_HARD_SRAM=0` keeps bit-exact behavioral 1RW `$mem_v2` arrays;
  // `USE_ICS55_HARD_SRAM=1` (SETS=256, LINE_BITS=512, SYNC_TAG_EN=1) binds directly
  // to official ICsprout55 v2 macros: 16x `256x128_m4` data + 4x `256x64_m4_ww` tag.
  for (genvar w = 0; w < WAYS; w++) begin : g_way
    logic way_we_c;
    assign way_we_c = install_now && (install_way == WAY_BITS'(w));

    if (USE_ICS55_HARD_SRAM && (SETS == 256) && (LINE_BITS == 512)) begin : g_ics55_data
      for (genvar sl = 0; sl < 4; sl++) begin : g_slice
        w4_sram_1rw_ics55 #(
          .DEPTH         (256),
          .DATA_W        (128),
          .USE_HARD_SRAM (1'b1)
        ) u_data_256x128 (
          .clk_i   (clk),
          .ce_i    (way_we_c || sram_re_c),
          .we_i    (way_we_c),
          .wmask_i (16'hFFFF),
          .addr_i  (sram_set_c),
          .wdata_i (install_data_c[sl * 128 +: 128]),
          .rdata_o (sram_rdata_w[w][sl * 128 +: 128])
        );
      end
    end else begin : g_behav_data
      (* ram_style = "block" *) logic [LINE_BITS-1:0] way_data_q [SETS];
      logic [LINE_BITS-1:0] rdata_q;

      always_ff @(posedge clk) begin : g_data_sram
        if (way_we_c) begin
          way_data_q[sram_set_c] <= install_data_c;
        end else if (sram_re_c) begin
          rdata_q <= way_data_q[sram_set_c];
        end
      end
      assign sram_rdata_w[w] = rdata_q;
    end

    if (SYNC_TAG_EN) begin : g_sync_tag_sram
      if (USE_ICS55_HARD_SRAM && (SETS == 256) && (TAG_WIDTH <= 64)) begin : g_ics55_tag
        logic [63:0] tag_wdata_pad_c;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [63:0] tag_rdata_pad_w;
        /* verilator lint_on UNUSEDSIGNAL */

        always_comb begin
          tag_wdata_pad_c                = 64'd0;
          tag_wdata_pad_c[TAG_WIDTH-1:0] = install_tag_c;
        end

        w4_sram_1rw_ics55 #(
          .DEPTH         (256),
          .DATA_W        (64),
          .USE_HARD_SRAM (1'b1)
        ) u_tag_256x64 (
          .clk_i   (clk),
          .ce_i    (way_we_c || tag_sram_re_c),
          .we_i    (way_we_c),
          .wmask_i (8'hFF),
          .addr_i  (tag_sram_set_c),
          .wdata_i (tag_wdata_pad_c),
          .rdata_o (tag_rdata_pad_w)
        );
        assign sram_rtag_w[w] = tag_rdata_pad_w[TAG_WIDTH-1:0];
      end else begin : g_behav_tag
        (* ram_style = "block" *) logic [TAG_WIDTH-1:0] way_tag_q [SETS];
        logic [TAG_WIDTH-1:0] rtag_q;

        always_ff @(posedge clk) begin : g_tag_sram
          if (way_we_c) begin
            way_tag_q[tag_sram_set_c] <= install_tag_c;
          end else if (tag_sram_re_c) begin
            rtag_q <= way_tag_q[tag_sram_set_c];
          end
        end
        assign sram_rtag_w[w] = rtag_q;
      end
    end else begin : g_ff_tag_mem
      logic [TAG_WIDTH-1:0] way_tag_ff [SETS];
      always_ff @(posedge clk) begin : g_tag_ff_wr
        if (way_we_c) begin
          way_tag_ff[install_set] <= install_tag_c;
        end
      end
      assign sram_rtag_w[w] = way_tag_ff[inv_accept_c ? inv_req_set_c : req_index];
    end
  end

  // Dedicated unreset clock-only MSHR line buffer & optional L1_REG_DOUT_EN payload
  always_ff @(posedge clk) begin : g_unreset_mshr_payload
    if (mem_resp_valid && !mem_resp_fault) begin
      for (int unsigned i = 0; i < MSHR_ENTRIES; i++) begin
        if (resp_match[i]) begin
          e_data[i] <= mem_resp_rdata;
        end
      end
    end
    if (SYNC_TAG_EN && L1_REG_DOUT_EN && s1_reg_hit_c) begin
      hit_resp_data_r <= s1_hit_word_c;
      hit_resp_line_r <= sram_rdata_w[hit_way_c];
    end else if (!SYNC_TAG_EN && L1_REG_DOUT_EN && hit_resp_valid_r) begin
      hit_resp_data_r <= reg_way_word_c;
      hit_resp_line_r <= sram_rdata_w[hit_resp_way_r];
    end
  end

  // ------------------------------------------------------------ debug view
  assign dbg_valid       = valid[dbg_index][dbg_way];
  assign dbg_tag         = {TAG_WIDTH{1'b0}};
  assign dbg_data        = {LINE_BITS{1'b0}};
  assign dbg_outstanding = outstanding_count;

  logic [WT_CNT_BITS-1:0] waiter_count;
  logic [WT_CNT_BITS:0]   waiter_sum;
  always_comb begin : comb_waiter_cnt
    waiter_sum = '0;
    for (int unsigned i = 0; i < MSHR_ENTRIES; i++) begin
      for (int unsigned k = 0; k < IDS; k++) begin
        if (e_waiters[i][k]) waiter_sum = waiter_sum + {{WT_CNT_BITS{1'b0}}, 1'b1};
      end
    end
    waiter_count = waiter_sum[WT_CNT_BITS-1:0];
  end
  assign dbg_waiters = waiter_count;

  // ------------------------------------------------------------------- FSM
  always_ff @(posedge clk) begin
    ev_hit      <= 1'b0;
    ev_miss     <= 1'b0;
    ev_coalesce <= 1'b0;
    ev_refill   <= 1'b0;
    ev_fault    <= 1'b0;
    ev_cancel   <= 1'b0;
    ev_drop     <= 1'b0;

    if (rst) begin
      valid            <= '0;
      rr               <= '0;
      flushing_q       <= 1'b0;
      flush_done_r     <= 1'b0;
      inv_busy_q       <= 1'b0;
      inv_done_r       <= 1'b0;
      inv_set_q        <= '0;
      inv_tag_q        <= '0;
      hit_resp_valid_r <= 1'b0;
      hit_resp_id_r    <= '0;
      hit_resp_way_r   <= '0;
      hit_resp_word_r  <= '0;
      s1_valid_q       <= 1'b0;
      s1_set_q         <= '0;
      s1_tag_q         <= '0;
      s1_word_q        <= '0;
      s1_line_q        <= '0;
      s1_id_q          <= '0;
      for (int unsigned i = 0; i < MSHR_ENTRIES; i++) begin
        e_valid[i]   <= 1'b0;
        e_line[i]    <= '0;
        e_issued[i]  <= 1'b0;
        e_ready[i]   <= 1'b0;
        e_fault[i]   <= 1'b0;
        e_served[i]  <= 1'b0;
        e_waiters[i] <= {IDS{1'b0}};
        for (int unsigned k = 0; k < IDS; k++) begin
          e_word[i][k] <= '0;
        end
      end
    end else begin
      for (int unsigned i = 0; i < MSHR_ENTRIES; i++) begin
        e_valid[i]   <= nx_valid[i];
        e_line[i]    <= nx_line[i];
        e_issued[i]  <= nx_issued[i];
        e_ready[i]   <= nx_ready[i];
        e_fault[i]   <= nx_fault[i];
        e_served[i]  <= nx_served[i];
        e_waiters[i] <= nx_waiters[i];
      end

      // S0 -> S1 advance (when SYNC_TAG_EN == 1)
      if (SYNC_TAG_EN && s0_accept_c) begin
        s1_valid_q <= 1'b1;
        s1_set_q   <= req_index;
        s1_tag_q   <= req_tag;
        s1_word_q  <= req_word;
        s1_line_q  <= req_line;
        s1_id_q    <= req_id;
      end else begin
        s1_valid_q <= 1'b0;
      end

      // Remember the word each waiter asked for (R4)
      if (alloc_req_en_c) begin
        if (alloc_dup_use_c) begin
          e_word[alloc_dup_idx_c][alloc_id_c] <= alloc_word_c;
        end else if (alloc_free_found_c) begin
          e_word[alloc_free_idx_c][alloc_id_c] <= alloc_word_c;
        end
      end

      // Install refilled line
      if (install_now) begin
        valid[install_set][install_way] <= 1'b1;
        rr[install_set] <= (install_way == WAY_BITS'(WAYS - 1)) ? '0 : (install_way + 1'b1);
        ev_refill       <= 1'b1;
      end
      if (drop_now) ev_drop <= 1'b1;

      // Hit response register control
      if (SYNC_TAG_EN) begin
        if (L1_REG_DOUT_EN && s1_reg_hit_c) begin
          hit_resp_valid_r <= 1'b1;
          hit_resp_id_r    <= s1_id_q;
          hit_resp_way_r   <= hit_way_c;
        end else begin
          hit_resp_valid_r <= 1'b0;
        end
      end else begin
        if (s0_accept_c && hit_c) begin
          hit_resp_valid_r <= 1'b1;
          hit_resp_id_r    <= req_id;
          hit_resp_way_r   <= hit_way_c;
          hit_resp_word_r  <= req_word;
        end else if (hit_resp_valid_r) begin
          hit_resp_valid_r <= 1'b0;
        end
      end

      // Events
      if (SYNC_TAG_EN ? (s1_fast_hit_c || s1_reg_hit_c) : (s0_accept_c && hit_c)) begin
        ev_hit <= 1'b1;
      end
      if (alloc_req_en_c || (s1_cancelled_now_c && !hit_c)) begin
        ev_miss <= 1'b1;
        if (alloc_req_en_c && alloc_dup_use_c) ev_coalesce <= 1'b1;
      end
      if (cancel_valid && cancel_hit_any && CANCEL_APPLY) ev_cancel <= 1'b1;
      if (mem_resp_valid && mem_resp_fault) begin
        for (int unsigned i = 0; i < MSHR_ENTRIES; i++) begin
          if (resp_match[i]) ev_fault <= 1'b1;
        end
      end

      // Flush & Single-Line Invalidate
      flush_done_r <= 1'b0;
      inv_done_r   <= 1'b0;
      if (flush_valid && flush_ready) begin
        flushing_q       <= 1'b1;
        flush_done_r     <= 1'b1;
        inv_busy_q       <= 1'b0;
        valid            <= '0;
        rr               <= '0;
        s1_valid_q       <= 1'b0;
        hit_resp_valid_r <= 1'b0;
        for (int unsigned i = 0; i < MSHR_ENTRIES; i++) begin
          e_valid[i] <= 1'b0;
        end
      end else begin
        if (!flush_valid) begin
          flushing_q <= 1'b0;
        end
        if (SYNC_TAG_EN) begin
          if (inv_busy_q) begin
            for (int unsigned w = 0; w < WAYS; w++) begin
              if (valid[inv_set_q][w] && (sram_rtag_w[w] == inv_tag_q)) begin
                valid[inv_set_q][w] <= 1'b0;
              end
            end
            inv_busy_q <= 1'b0;
            inv_done_r <= 1'b1;
          end else if (inv_accept_c) begin
            inv_busy_q <= 1'b1;
            inv_set_q  <= inv_req_set_c;
            inv_tag_q  <= inv_req_tag_c;
          end
        end else if (inv_accept_c) begin
          for (int unsigned w = 0; w < WAYS; w++) begin
            if (valid[inv_req_set_c][w] && (sram_rtag_w[w] == inv_req_tag_c)) begin
              valid[inv_req_set_c][w] <= 1'b0;
            end
          end
          inv_done_r <= 1'b1;
        end
      end
    end
  end

endmodule

`resetall
