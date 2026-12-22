// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_rob_pc_comp.sv
// Page-Table-Factored + XOR-Delta Compressed 128-Entry ROB PC & Branch
// Checkpoint Store.
//
// STATUS: DO NOT INTEGRATE INTO `W4_STD_PROD` (Standalone Research Prototype).
// Production `rtl/core/backend/mosaic_rob.sv` already implements banked `FTQ_SLOTS`
// page-base compression (`8`/`16` x 52b CAM-deduplicated page bases with
// `O(FTQ_SLOTS)` oldest/youngest watermarks and zero O(ROB_ENTRIES) rollback
// popcount scans — `87.4k um^2 / ~15 ns` for the full 64-entry ROB), which
// strictly outperforms this standalone PC-only prototype.
//
// Microarchitecture:
//   - Factors `128 x 64-bit` ROB PCs (8,192 FFs uncompressed) into:
//       1. `NUM_PAGES = 8` Active Page Base Table (`8 x 52b` base pages +
//          exact ref-counts),
//       2. `ROB_ENTRIES = 128` compact entries (`3b page_idx + 12b offset +
//          1b fallback_flag` = 16b/entry -> ~2,500 total FFs, ~-69% PC FF
//          reduction vs uncompressed 8,192 FFs!),
//       3. `NUM_FB_PAGES = 2` graceful full-table fallback overflow pages +
//          lossless `alloc_ready_o` backpressure when >10 distinct 4 KiB
//          pages are simultaneously live in the ROB window (0 data loss,
//          0 deadlock!),
//       4. `NUM_CKPTS = 8` XOR-delta compressed branch checkpoints storing
//          `{ckpt_tail, ckpt_page_idx, ckpt_xor_delta[11:0]}` against a
//          shared epoch anchor offset, plus an `8 x 8` wrap-free checkpoint
//          age matrix `ckpt_older_q` so same-tail checkpoint rollbacks squash
//          strictly younger checkpoints cleanly.
//   - Operations:
//       * 4-wide atomic allocate (handles multiple distinct new pages/cycle)
//       * 4-wide in-order retire with exact reconstructed 64-bit PCs
//       * Arbitrary out-of-order exception PC readback (`exc_rd_idx_i`)
//       * 1-cycle branch rollback to any live checkpoint (`rollback_valid_i`)
//         with exact surviving-entry reference-count recomputation
//       * 1-cycle full flush (`flush_i`)
//
// Negative-Control Mutant (NEVER defined in production):
//   - `MUTANT_ROB_PC_BAD_PAGE_IDX`: flips bit 0 of page index on exception read.
// ============================================================================

`ifndef MOSAIC_ROB_PC_COMP_SV_
`define MOSAIC_ROB_PC_COMP_SV_

`default_nettype none

module mosaic_rob_pc_comp #(
    parameter int unsigned ROB_ENTRIES  = 128, // Power-of-2 (128 shipping; 16 for unbounded prove)
    parameter int unsigned NUM_PAGES    = 8,   // Active 52-bit Page Base Table
    parameter int unsigned NUM_FB_PAGES = 2,   // Graceful overflow page cache (>8 live pages)
    parameter int unsigned NUM_CKPTS    = 8,   // XOR-delta compressed branch checkpoints
    parameter int unsigned XLEN         = 64,
    localparam int unsigned IDX_W       = $clog2(ROB_ENTRIES),
    localparam int unsigned PTR_W       = IDX_W + 1, // Wrap bit + circular index
    localparam int unsigned PAGE_W      = $clog2(NUM_PAGES),
    localparam int unsigned FB_W        = (NUM_FB_PAGES <= 1) ? 1 : $clog2(NUM_FB_PAGES),
    localparam int unsigned CKPT_W      = $clog2(NUM_CKPTS)
) (
    input  logic                    clk_i,
    input  logic                    rst_i,

    // -------------------------------------------------------- 4-Wide Allocate
    input  logic                    alloc_valid_i,
    input  logic [2:0]              alloc_count_i, // 0..4
    input  logic [4*XLEN-1:0]       alloc_pc_i,
    output logic                    alloc_ready_o,
    output logic [4*IDX_W-1:0]      alloc_idx_o,

    // ---------------------------------------------------------- 4-Wide Retire
    input  logic                    retire_valid_i,
    input  logic [2:0]              retire_count_i, // 0..4
    output logic [3:0]              retire_ok_o,
    output logic [4*XLEN-1:0]       retire_pc_o,

    // ----------------------------------------- Arbitrary OOO Exception PC Read
    input  logic [IDX_W-1:0]        exc_rd_idx_i,
    output logic                    exc_rd_valid_o,
    output logic [XLEN-1:0]         exc_rd_pc_o,

    // ---------------------------------- XOR-Delta Branch Checkpoint & Rollback
    input  logic                    ckpt_alloc_valid_i,
    input  logic [CKPT_W-1:0]       ckpt_alloc_id_i,
    input  logic [XLEN-1:0]         ckpt_alloc_rec_pc_i,
    output logic                    ckpt_alloc_ready_o,

    input  logic                    ckpt_free_valid_i,
    input  logic [CKPT_W-1:0]       ckpt_free_id_i,

    input  logic                    rollback_valid_i,
    input  logic [CKPT_W-1:0]       rollback_ckpt_id_i,
    output logic                    rollback_ok_o,
    output logic [XLEN-1:0]         rollback_rec_pc_o,

    input  logic                    flush_i,

    // ------------------------------------------------------ Status & Telemetry
    output logic [PTR_W-1:0]        occupancy_o,
    output logic [PAGE_W:0]         active_pages_o,
    output logic [31:0]             stat_total_allocs_o,
    output logic [31:0]             stat_page_hits_o,
    output logic [31:0]             stat_fallback_allocs_o,
    output logic [31:0]             stat_table_stalls_o
);

  // -------------------------------------------------------------------------
  // Elaboration Guards
  // -------------------------------------------------------------------------
  generate
    if (NUM_PAGES < NUM_FB_PAGES) begin : g_err_pages_fb
      $error("mosaic_rob_pc_comp: NUM_PAGES (%0d) must be >= NUM_FB_PAGES (%0d)", NUM_PAGES, NUM_FB_PAGES);
    end
    if ((ROB_ENTRIES < 4) || ((ROB_ENTRIES & (ROB_ENTRIES - 1)) != 0)) begin : g_err_rob
      $error("mosaic_rob_pc_comp: ROB_ENTRIES (%0d) must be a power of 2 >= 4", ROB_ENTRIES);
    end
    if ((NUM_PAGES < 2) || ((NUM_PAGES & (NUM_PAGES - 1)) != 0)) begin : g_err_pages
      $error("mosaic_rob_pc_comp: NUM_PAGES (%0d) must be a power of 2 >= 2", NUM_PAGES);
    end
    if (NUM_FB_PAGES < 1) begin : g_err_fb
      $error("mosaic_rob_pc_comp: NUM_FB_PAGES (%0d) must be >= 1", NUM_FB_PAGES);
    end
    if ((NUM_CKPTS < 2) || ((NUM_CKPTS & (NUM_CKPTS - 1)) != 0)) begin : g_err_ckpts
      $error("mosaic_rob_pc_comp: NUM_CKPTS (%0d) must be a power of 2 >= 2", NUM_CKPTS);
    end
    if (XLEN < 16) begin : g_err_xlen
      $error("mosaic_rob_pc_comp: XLEN (%0d) must be >= 16", XLEN);
    end
  endgenerate

  // -------------------------------------------------------------------------
  // Core Compressed ROB PC Storage
  // -------------------------------------------------------------------------
  // 1. Active Page Base Table (`NUM_PAGES x 52b` + exact ref-counts)
  logic [NUM_PAGES-1:0]     page_valid_q;
  logic [XLEN-13:0]         page_base_q   [0:NUM_PAGES-1];
  logic [PTR_W-1:0]         page_refcnt_q [0:NUM_PAGES-1];

  // 2. Graceful Full-Table Fallback Page Cache (`NUM_FB_PAGES x 52b`)
  logic [NUM_FB_PAGES-1:0]  fb_valid_q;
  logic [XLEN-13:0]         fb_base_q     [0:NUM_FB_PAGES-1];
  logic [PTR_W-1:0]         fb_refcnt_q   [0:NUM_FB_PAGES-1];

  // 3. Per-ROB-Entry Compact Descriptor (`page_idx` + `12b offset` + `is_fb`)
  logic [ROB_ENTRIES-1:0]   ent_valid_q;
  logic [ROB_ENTRIES-1:0]   ent_is_fb_q;
  logic [PAGE_W-1:0]        ent_pidx_q    [0:ROB_ENTRIES-1];
  logic [11:0]              ent_off_q     [0:ROB_ENTRIES-1];

  // Circular head/tail pointers with MSB wrap bit
  logic [PTR_W-1:0]         head_ptr_q;
  logic [PTR_W-1:0]         tail_ptr_q;

  // 4. XOR-Delta Compressed Branch Checkpoints (`NUM_CKPTS` entries)
  //    Plus wrap-free age matrix `ckpt_older_q[a][b]` (1 iff live ckpt `a` was
  //    allocated strictly earlier than live ckpt `b`, resolving same-tail ties!).
  logic [NUM_CKPTS-1:0]     ckpt_valid_q;
  logic [NUM_CKPTS-1:0]     ckpt_is_fb_q;
  logic [PTR_W-1:0]         ckpt_tail_q      [0:NUM_CKPTS-1];
  logic [PAGE_W-1:0]        ckpt_pidx_q      [0:NUM_CKPTS-1];
  logic [11:0]              ckpt_xor_delta_q [0:NUM_CKPTS-1];
  logic [NUM_CKPTS-1:0]     ckpt_older_q     [0:NUM_CKPTS-1];
  logic [11:0]              ckpt_anchor_off_q;

  // Telemetry counters
  logic [31:0] stat_total_allocs_q;
  logic [31:0] stat_page_hits_q;
  logic [31:0] stat_fallback_allocs_q;
  logic [31:0] stat_table_stalls_q;

  // -------------------------------------------------------------------------
  // Helper: Circular Age Distance from head_ptr_q
  // -------------------------------------------------------------------------
  function automatic logic [PTR_W-1:0] circ_dist(
      input logic [PTR_W-1:0] a,
      input logic [PTR_W-1:0] b
  );
    begin
      circ_dist = a - b;
    end
  endfunction

  // -------------------------------------------------------------------------
  // Combinational Readback, Checkpoint Pinning, and 4-Wide Page Allocation
  // -------------------------------------------------------------------------
  logic [PTR_W-1:0] occ_c;
  logic [PTR_W-1:0] free_entries_c;
  logic [2:0]       alloc_cnt_clamped;
  logic [2:0]       retire_cnt_clamped;
  logic [2:0]       eff_retire_c;

  // Checkpoint pin bitmasks (prevent evicting a page referenced by any live ckpt)
  logic [NUM_PAGES-1:0]    ckpt_page_pin_c;
  logic [NUM_FB_PAGES-1:0] ckpt_fb_pin_c;

  // Working page-table state during atomic 4-wide allocate + optional ckpt alloc
  logic [NUM_PAGES-1:0]    w_page_valid;
  logic [XLEN-13:0]        w_page_base   [0:NUM_PAGES-1];
  logic [PTR_W-1:0]        w_page_ref    [0:NUM_PAGES-1];
  logic [NUM_FB_PAGES-1:0] w_fb_valid;
  logic [XLEN-13:0]        w_fb_base     [0:NUM_FB_PAGES-1];
  logic [PTR_W-1:0]        w_fb_ref      [0:NUM_FB_PAGES-1];

  logic [3:0]              lane_is_fb_c;
  logic [PAGE_W-1:0]       lane_pidx_c   [0:3];
  logic [11:0]             lane_off_c    [0:3];
  logic [3:0]              lane_was_hit_c;
  logic                    alloc_pages_ok_c;
  logic                    alloc_space_ok_c;
  logic                    do_alloc_c;

  // Checkpoint allocation lookup results
  logic                    ckpt_alloc_ok_c;
  logic                    ckpt_sel_is_fb_c;
  logic [PAGE_W-1:0]       ckpt_sel_pidx_c;
  logic                    ckpt_uses_new_anchor_c;
  logic [11:0]             ckpt_eff_anchor_c;

  // Rollback working signals
  logic                    do_rollback_c;
  logic [PTR_W-1:0]        rb_tail_c;
  logic [ROB_ENTRIES-1:0]  rb_surv_valid_c;
  logic [PTR_W-1:0]        rb_page_ref_c [0:NUM_PAGES-1];
  logic [PTR_W-1:0]        rb_fb_ref_c   [0:NUM_FB_PAGES-1];
  logic [NUM_CKPTS-1:0]    rb_ckpt_keep_c;

  always_comb begin : comb_all
    logic [PAGE_W-1:0]       rd_pidx;
    logic [XLEN-13:0]        rd_base;
    logic [IDX_W-1:0]        ridx;
    logic [XLEN-13:0]        rbase;
    logic [XLEN-13:0]        ck_base;
    logic [11:0]             ck_off;
    logic [PTR_W-1:0]        rb_occ;
    logic [IDX_W-1:0]        off_from_head;
    logic [PTR_W-1:0]        c_occ;
    logic [XLEN-13:0]        l_page;
    logic                    found;
    logic [XLEN-13:0]        ck_page;
    logic                    ck_found;
    logic [NUM_PAGES-1:0]    c_pv;
    logic [XLEN-13:0]        c_pb [0:NUM_PAGES-1];
    logic [PTR_W-1:0]        c_pr [0:NUM_PAGES-1];
    logic [NUM_FB_PAGES-1:0] c_fv;
    logic [XLEN-13:0]        c_fb [0:NUM_FB_PAGES-1];
    logic [PTR_W-1:0]        c_fr [0:NUM_FB_PAGES-1];

    rd_pidx       = '0;
    rd_base       = '0;
    ridx          = '0;
    rbase         = '0;
    ck_base       = '0;
    ck_off        = 12'd0;
    rb_occ        = '0;
    off_from_head = '0;
    c_occ         = '0;
    l_page        = '0;
    found         = 1'b0;
    ck_page       = '0;
    ck_found      = 1'b0;
    c_pv          = '0;
    c_fv          = '0;
    for (int p = 0; p < int'(NUM_PAGES); p++) begin
      c_pb[p] = '0;
      c_pr[p] = '0;
    end
    for (int f = 0; f < int'(NUM_FB_PAGES); f++) begin
      c_fb[f] = '0;
      c_fr[f] = '0;
    end

    occ_c          = circ_dist(tail_ptr_q, head_ptr_q);
    free_entries_c = PTR_W'(ROB_ENTRIES) - occ_c;

    alloc_cnt_clamped  = (alloc_count_i > 3'd4)  ? 3'd4 : alloc_count_i;
    retire_cnt_clamped = (retire_count_i > 3'd4) ? 3'd4 : retire_count_i;
    eff_retire_c       = (!retire_valid_i || flush_i || rollback_valid_i) ? 3'd0 :
                         (({{(PTR_W-3){1'b0}}, retire_cnt_clamped} > occ_c) ? occ_c[2:0] : retire_cnt_clamped);

    // -----------------------------------------------------------------------
    // 1. Arbitrary Out-of-Order Exception PC Readback
    // -----------------------------------------------------------------------
    exc_rd_valid_o = ent_valid_q[exc_rd_idx_i];
    rd_pidx = ent_pidx_q[exc_rd_idx_i];
`ifdef MUTANT_ROB_PC_BAD_PAGE_IDX
    rd_pidx = rd_pidx ^ PAGE_W'(1);
`endif
    if (ent_is_fb_q[exc_rd_idx_i]) begin
      rd_base = fb_base_q[rd_pidx[FB_W-1:0]];
    end else begin
      rd_base = page_base_q[rd_pidx];
    end
    exc_rd_pc_o = {rd_base, ent_off_q[exc_rd_idx_i]};

    // -----------------------------------------------------------------------
    // 2. 4-Wide In-Order Retire PC Readback
    // -----------------------------------------------------------------------
    retire_ok_o = 4'b0000;
    retire_pc_o = '0;
    for (int k = 0; k < 4; k++) begin
      ridx = head_ptr_q[IDX_W-1:0] + IDX_W'(k);
      if (k < int'(eff_retire_c)) begin
        retire_ok_o[k] = ent_valid_q[ridx];
        if (ent_is_fb_q[ridx]) begin
          rbase = fb_base_q[ent_pidx_q[ridx][FB_W-1:0]];
        end else begin
          rbase = page_base_q[ent_pidx_q[ridx]];
        end
        retire_pc_o[k*XLEN +: XLEN] = {rbase, ent_off_q[ridx]};
      end
    end

    // -----------------------------------------------------------------------
    // 3. Checkpoint Page Pinning & Rollback Recovery PC Readback
    // -----------------------------------------------------------------------
    ckpt_page_pin_c = '0;
    ckpt_fb_pin_c   = '0;
    for (int c = 0; c < int'(NUM_CKPTS); c++) begin
      if (ckpt_valid_q[c]) begin
        if (ckpt_is_fb_q[c]) begin
          ckpt_fb_pin_c[ckpt_pidx_q[c][FB_W-1:0]] = 1'b1;
        end else begin
          ckpt_page_pin_c[ckpt_pidx_q[c]] = 1'b1;
        end
      end
    end

    do_rollback_c = rollback_valid_i && !flush_i && ckpt_valid_q[rollback_ckpt_id_i];
    rollback_ok_o = do_rollback_c;
    rb_tail_c     = ckpt_tail_q[rollback_ckpt_id_i];
    if (ckpt_is_fb_q[rollback_ckpt_id_i]) begin
      ck_base = fb_base_q[ckpt_pidx_q[rollback_ckpt_id_i][FB_W-1:0]];
    end else begin
      ck_base = page_base_q[ckpt_pidx_q[rollback_ckpt_id_i]];
    end
    ck_off = ckpt_xor_delta_q[rollback_ckpt_id_i] ^ ckpt_anchor_off_q;
    rollback_rec_pc_o = {ck_base, ck_off};

    // Surviving ROB entries & exact recomputed page refcounts on 1-cycle rollback
    rb_surv_valid_c = '0;
    rb_occ = circ_dist(rb_tail_c, head_ptr_q);
    // Guard against rolling back past head_ptr_q if caller freed late
    if (rb_occ > occ_c) begin
      rb_occ    = occ_c;
      rb_tail_c = tail_ptr_q;
    end
    for (int i = 0; i < int'(ROB_ENTRIES); i++) begin
      off_from_head = IDX_W'(i) - head_ptr_q[IDX_W-1:0];
      rb_surv_valid_c[i] = ent_valid_q[i] && ({1'b0, off_from_head} < rb_occ);
    end
    for (int p = 0; p < int'(NUM_PAGES); p++) begin
      rb_page_ref_c[p] = '0;
      for (int i = 0; i < int'(ROB_ENTRIES); i++) begin
        if (rb_surv_valid_c[i] && !ent_is_fb_q[i] && (ent_pidx_q[i] == PAGE_W'(p))) begin
          rb_page_ref_c[p] = rb_page_ref_c[p] + PTR_W'(1);
        end
      end
    end
    for (int f = 0; f < int'(NUM_FB_PAGES); f++) begin
      rb_fb_ref_c[f] = '0;
      for (int i = 0; i < int'(ROB_ENTRIES); i++) begin
        if (rb_surv_valid_c[i] && ent_is_fb_q[i] && (ent_pidx_q[i][FB_W-1:0] == FB_W'(f))) begin
          rb_fb_ref_c[f] = rb_fb_ref_c[f] + PTR_W'(1);
        end
      end
    end
    // Free the rolled-back checkpoint and any checkpoints younger than it
    // (including strictly younger checkpoints sharing the exact same tail!)
    for (int c = 0; c < int'(NUM_CKPTS); c++) begin
      c_occ = circ_dist(ckpt_tail_q[c], head_ptr_q);
      rb_ckpt_keep_c[c] = ckpt_valid_q[c] &&
                          (CKPT_W'(c) != rollback_ckpt_id_i) &&
                          ckpt_older_q[c][rollback_ckpt_id_i] &&
                          (c_occ <= rb_occ);
    end

    // -----------------------------------------------------------------------
    // 4. Atomic 4-Wide Page-Table Lookup / Allocation + Fallback
    // -----------------------------------------------------------------------
    w_page_valid = page_valid_q;
    w_fb_valid   = fb_valid_q;
    for (int p = 0; p < int'(NUM_PAGES); p++) begin
      w_page_base[p] = page_base_q[p];
      w_page_ref[p]  = page_refcnt_q[p];
    end
    for (int f = 0; f < int'(NUM_FB_PAGES); f++) begin
      w_fb_base[f] = fb_base_q[f];
      w_fb_ref[f]  = fb_refcnt_q[f];
    end

    alloc_pages_ok_c = 1'b1;
    lane_is_fb_c     = 4'b0000;
    lane_was_hit_c   = 4'b0000;
    for (int k = 0; k < 4; k++) begin
      lane_pidx_c[k] = '0;
      lane_off_c[k]  = alloc_pc_i[k*XLEN +: 12];
      alloc_idx_o[k*IDX_W +: IDX_W] = tail_ptr_q[IDX_W-1:0] + IDX_W'(k);
    end

    for (int k = 0; k < 4; k++) begin
      if (k < int'(alloc_cnt_clamped)) begin
        l_page = alloc_pc_i[(k*XLEN + 12) +: (XLEN-12)];
        found  = 1'b0;

        // (a) Check primary Active Page Base Table
        for (int p = 0; p < int'(NUM_PAGES); p++) begin
          if (!found && w_page_valid[p] && (w_page_base[p] == l_page)) begin
            found             = 1'b1;
            lane_is_fb_c[k]   = 1'b0;
            lane_pidx_c[k]    = PAGE_W'(p);
            lane_was_hit_c[k] = 1'b1;
            w_page_ref[p]     = w_page_ref[p] + PTR_W'(1);
          end
        end

        // (b) Check fallback page cache
        for (int f = 0; f < int'(NUM_FB_PAGES); f++) begin
          if (!found && w_fb_valid[f] && (w_fb_base[f] == l_page)) begin
            found             = 1'b1;
            lane_is_fb_c[k]   = 1'b1;
            lane_pidx_c[k]    = PAGE_W'(f);
            lane_was_hit_c[k] = 1'b1;
            w_fb_ref[f]       = w_fb_ref[f] + PTR_W'(1);
          end
        end

        // (c) Allocate into free primary page slot (invalid first, then refcnt==0 & unpinned)
        for (int p = 0; p < int'(NUM_PAGES); p++) begin
          if (!found && !w_page_valid[p]) begin
            found           = 1'b1;
            lane_is_fb_c[k] = 1'b0;
            lane_pidx_c[k]  = PAGE_W'(p);
            w_page_valid[p] = 1'b1;
            w_page_base[p]  = l_page;
            w_page_ref[p]   = PTR_W'(1);
          end
        end
        for (int p = 0; p < int'(NUM_PAGES); p++) begin
          if (!found && (w_page_ref[p] == '0) && !ckpt_page_pin_c[p]) begin
            found           = 1'b1;
            lane_is_fb_c[k] = 1'b0;
            lane_pidx_c[k]  = PAGE_W'(p);
            w_page_valid[p] = 1'b1;
            w_page_base[p]  = l_page;
            w_page_ref[p]   = PTR_W'(1);
          end
        end

        // (d) Graceful full-table fallback into NUM_FB_PAGES overflow cache
        for (int f = 0; f < int'(NUM_FB_PAGES); f++) begin
          if (!found && !w_fb_valid[f]) begin
            found           = 1'b1;
            lane_is_fb_c[k] = 1'b1;
            lane_pidx_c[k]  = PAGE_W'(f);
            w_fb_valid[f]   = 1'b1;
            w_fb_base[f]    = l_page;
            w_fb_ref[f]     = PTR_W'(1);
          end
        end
        for (int f = 0; f < int'(NUM_FB_PAGES); f++) begin
          if (!found && (w_fb_ref[f] == '0) && !ckpt_fb_pin_c[f]) begin
            found           = 1'b1;
            lane_is_fb_c[k] = 1'b1;
            lane_pidx_c[k]  = PAGE_W'(f);
            w_fb_valid[f]   = 1'b1;
            w_fb_base[f]    = l_page;
            w_fb_ref[f]     = PTR_W'(1);
          end
        end

        // (e) All primary + fallback pages simultaneously live -> clean stall
        if (!found) begin
          alloc_pages_ok_c = 1'b0;
        end
      end
    end

    alloc_space_ok_c = (free_entries_c >= {{(PTR_W-3){1'b0}}, alloc_cnt_clamped});
    alloc_ready_o    = !flush_i && !rollback_valid_i && alloc_space_ok_c && alloc_pages_ok_c;
    do_alloc_c       = alloc_valid_i && (alloc_cnt_clamped != 3'd0) && alloc_ready_o;

    // -----------------------------------------------------------------------
    // 5. Optional Same-Cycle Checkpoint Allocation (XOR-Delta Compressed)
    // -----------------------------------------------------------------------
    // Use post-alloc working tables ONLY when `do_alloc_c` actually commits!
    ckpt_alloc_ok_c        = 1'b0;
    ckpt_sel_is_fb_c       = 1'b0;
    ckpt_sel_pidx_c        = '0;
    ckpt_uses_new_anchor_c = (ckpt_valid_q == '0);
    ckpt_eff_anchor_c      = ckpt_uses_new_anchor_c ? ckpt_alloc_rec_pc_i[11:0] : ckpt_anchor_off_q;

    if (!flush_i && !rollback_valid_i) begin
      c_pv = do_alloc_c ? w_page_valid : page_valid_q;
      c_fv = do_alloc_c ? w_fb_valid   : fb_valid_q;
      for (int p = 0; p < int'(NUM_PAGES); p++) begin
        c_pb[p] = do_alloc_c ? w_page_base[p] : page_base_q[p];
        c_pr[p] = do_alloc_c ? w_page_ref[p]  : page_refcnt_q[p];
      end
      for (int f = 0; f < int'(NUM_FB_PAGES); f++) begin
        c_fb[f] = do_alloc_c ? w_fb_base[f] : fb_base_q[f];
        c_fr[f] = do_alloc_c ? w_fb_ref[f]  : fb_refcnt_q[f];
      end

      ck_page  = ckpt_alloc_rec_pc_i[12 +: (XLEN-12)];
      ck_found = 1'b0;

      // Search active page tables (including committed same-cycle allocs)
      for (int p = 0; p < int'(NUM_PAGES); p++) begin
        if (!ck_found && c_pv[p] && (c_pb[p] == ck_page)) begin
          ck_found         = 1'b1;
          ckpt_sel_is_fb_c = 1'b0;
          ckpt_sel_pidx_c  = PAGE_W'(p);
        end
      end
      for (int f = 0; f < int'(NUM_FB_PAGES); f++) begin
        if (!ck_found && c_fv[f] && (c_fb[f] == ck_page)) begin
          ck_found         = 1'b1;
          ckpt_sel_is_fb_c = 1'b1;
          ckpt_sel_pidx_c  = PAGE_W'(f);
        end
      end
      // Otherwise claim a free primary or fallback page slot for the checkpoint
      for (int p = 0; p < int'(NUM_PAGES); p++) begin
        if (!ck_found && !c_pv[p]) begin
          ck_found         = 1'b1;
          ckpt_sel_is_fb_c = 1'b0;
          ckpt_sel_pidx_c  = PAGE_W'(p);
        end
      end
      for (int p = 0; p < int'(NUM_PAGES); p++) begin
        if (!ck_found && (c_pr[p] == '0) && !ckpt_page_pin_c[p]) begin
          ck_found         = 1'b1;
          ckpt_sel_is_fb_c = 1'b0;
          ckpt_sel_pidx_c  = PAGE_W'(p);
        end
      end
      for (int f = 0; f < int'(NUM_FB_PAGES); f++) begin
        if (!ck_found && !c_fv[f]) begin
          ck_found         = 1'b1;
          ckpt_sel_is_fb_c = 1'b1;
          ckpt_sel_pidx_c  = PAGE_W'(f);
        end
      end
      for (int f = 0; f < int'(NUM_FB_PAGES); f++) begin
        if (!ck_found && (c_fr[f] == '0) && !ckpt_fb_pin_c[f]) begin
          ck_found         = 1'b1;
          ckpt_sel_is_fb_c = 1'b1;
          ckpt_sel_pidx_c  = PAGE_W'(f);
        end
      end
      ckpt_alloc_ok_c = ck_found;
    end
    ckpt_alloc_ready_o = ckpt_alloc_ok_c;

    // Count currently live primary pages
    active_pages_o = '0;
    for (int p = 0; p < int'(NUM_PAGES); p++) begin
      if (page_refcnt_q[p] != '0) begin
        active_pages_o = active_pages_o + {{PAGE_W{1'b0}}, 1'b1};
      end
    end
  end

  // -------------------------------------------------------------------------
  // Sequential State Updates
  // -------------------------------------------------------------------------
  always_ff @(posedge clk_i) begin : ff_rob_pc
    if (rst_i) begin
      head_ptr_q             <= '0;
      tail_ptr_q             <= '0;
      ent_valid_q            <= '0;
      ent_is_fb_q            <= '0;
      page_valid_q           <= '0;
      fb_valid_q             <= '0;
      ckpt_valid_q           <= '0;
      ckpt_is_fb_q           <= '0;
      ckpt_anchor_off_q      <= 12'd0;
      stat_total_allocs_q    <= 32'd0;
      stat_page_hits_q       <= 32'd0;
      stat_fallback_allocs_q <= 32'd0;
      stat_table_stalls_q    <= 32'd0;
      for (int p = 0; p < int'(NUM_PAGES); p++) begin
        page_base_q[p]   <= '0;
        page_refcnt_q[p] <= '0;
      end
      for (int f = 0; f < int'(NUM_FB_PAGES); f++) begin
        fb_base_q[f]   <= '0;
        fb_refcnt_q[f] <= '0;
      end
      for (int c = 0; c < int'(NUM_CKPTS); c++) begin
        ckpt_tail_q[c]      <= '0;
        ckpt_pidx_q[c]      <= '0;
        ckpt_xor_delta_q[c] <= 12'd0;
        ckpt_older_q[c]     <= '0;
      end
    end else if (flush_i) begin
      head_ptr_q   <= '0;
      tail_ptr_q   <= '0;
      ent_valid_q  <= '0;
      ckpt_valid_q <= '0;
      for (int c = 0; c < int'(NUM_CKPTS); c++) begin
        ckpt_older_q[c] <= '0;
      end
      for (int p = 0; p < int'(NUM_PAGES); p++) begin
        page_refcnt_q[p] <= '0;
      end
      for (int f = 0; f < int'(NUM_FB_PAGES); f++) begin
        fb_refcnt_q[f] <= '0;
      end
    end else if (do_rollback_c) begin
      // 1-Cycle Branch Rollback: rewind tail, clear squashed valid bits,
      // and load exact surviving page refcounts.
      tail_ptr_q   <= rb_tail_c;
      ent_valid_q  <= rb_surv_valid_c;
      ckpt_valid_q <= rb_ckpt_keep_c;
      for (int p = 0; p < int'(NUM_PAGES); p++) begin
        page_refcnt_q[p] <= rb_page_ref_c[p];
      end
      for (int f = 0; f < int'(NUM_FB_PAGES); f++) begin
        fb_refcnt_q[f] <= rb_fb_ref_c[f];
      end
    end else begin
      // Normal cycle: simultaneous 4-wide retire + 4-wide allocate + ckpt alloc/free
      logic [PTR_W-1:0] next_page_ref [0:NUM_PAGES-1];
      logic [PTR_W-1:0] next_fb_ref   [0:NUM_FB_PAGES-1];
      logic [PTR_W-1:0] next_tail;

      // Start from working post-alloc refcounts (if allocating) else current
      for (int p = 0; p < int'(NUM_PAGES); p++) begin
        next_page_ref[p] = do_alloc_c ? w_page_ref[p] : page_refcnt_q[p];
      end
      for (int f = 0; f < int'(NUM_FB_PAGES); f++) begin
        next_fb_ref[f] = do_alloc_c ? w_fb_ref[f] : fb_refcnt_q[f];
      end

      // Apply retire decrements & clear retired valid bits
      for (int k = 0; k < 4; k++) begin
        if (k < int'(eff_retire_c)) begin
          logic [IDX_W-1:0] ridx;
          ridx = head_ptr_q[IDX_W-1:0] + IDX_W'(k);
          if (ent_valid_q[ridx]) begin
            ent_valid_q[ridx] <= 1'b0;
            if (ent_is_fb_q[ridx]) begin
              next_fb_ref[ent_pidx_q[ridx][FB_W-1:0]] =
                  next_fb_ref[ent_pidx_q[ridx][FB_W-1:0]] - PTR_W'(1);
            end else begin
              next_page_ref[ent_pidx_q[ridx]] =
                  next_page_ref[ent_pidx_q[ridx]] - PTR_W'(1);
            end
          end
        end
      end
      head_ptr_q <= head_ptr_q + {{(PTR_W-3){1'b0}}, eff_retire_c};

      // Apply 4-wide allocate
      next_tail = tail_ptr_q;
      if (do_alloc_c) begin
        logic [2:0] hit_inc;
        logic [2:0] fb_inc;
        hit_inc = 3'd0;
        fb_inc  = 3'd0;
        for (int p = 0; p < int'(NUM_PAGES); p++) begin
          page_valid_q[p] <= w_page_valid[p];
          page_base_q[p]  <= w_page_base[p];
        end
        for (int f = 0; f < int'(NUM_FB_PAGES); f++) begin
          fb_valid_q[f] <= w_fb_valid[f];
          fb_base_q[f]  <= w_fb_base[f];
        end
        for (int k = 0; k < 4; k++) begin
          if (k < int'(alloc_cnt_clamped)) begin
            logic [IDX_W-1:0] widx;
            widx = tail_ptr_q[IDX_W-1:0] + IDX_W'(k);
            ent_valid_q[widx] <= 1'b1;
            ent_is_fb_q[widx] <= lane_is_fb_c[k];
            ent_pidx_q[widx]  <= lane_pidx_c[k];
            ent_off_q[widx]   <= lane_off_c[k];
            if (lane_was_hit_c[k]) hit_inc = hit_inc + 3'd1;
            if (lane_is_fb_c[k])   fb_inc  = fb_inc + 3'd1;
          end
        end
        next_tail = tail_ptr_q + {{(PTR_W-3){1'b0}}, alloc_cnt_clamped};
        tail_ptr_q             <= next_tail;
        stat_total_allocs_q    <= stat_total_allocs_q + {29'd0, alloc_cnt_clamped};
        stat_page_hits_q       <= stat_page_hits_q + {29'd0, hit_inc};
        stat_fallback_allocs_q <= stat_fallback_allocs_q + {29'd0, fb_inc};
      end else if (alloc_valid_i && (alloc_cnt_clamped != 3'd0) && alloc_space_ok_c && !alloc_pages_ok_c) begin
        stat_table_stalls_q <= stat_table_stalls_q + 32'd1;
      end

      // Commit updated refcounts
      for (int p = 0; p < int'(NUM_PAGES); p++) begin
        page_refcnt_q[p] <= next_page_ref[p];
      end
      for (int f = 0; f < int'(NUM_FB_PAGES); f++) begin
        fb_refcnt_q[f] <= next_fb_ref[f];
      end

      // Checkpoint free
      if (ckpt_free_valid_i) begin
        ckpt_valid_q[ckpt_free_id_i] <= 1'b0;
      end

      // Checkpoint allocate (XOR-delta compressed recovery PC + age matrix)
      if (ckpt_alloc_valid_i && ckpt_alloc_ok_c) begin
        if (ckpt_uses_new_anchor_c) begin
          ckpt_anchor_off_q <= ckpt_alloc_rec_pc_i[11:0];
        end
        ckpt_valid_q[ckpt_alloc_id_i]     <= 1'b1;
        ckpt_is_fb_q[ckpt_alloc_id_i]     <= ckpt_sel_is_fb_c;
        ckpt_tail_q[ckpt_alloc_id_i]      <= next_tail;
        ckpt_pidx_q[ckpt_alloc_id_i]      <= ckpt_sel_pidx_c;
        ckpt_xor_delta_q[ckpt_alloc_id_i] <= ckpt_alloc_rec_pc_i[11:0] ^ ckpt_eff_anchor_c;
        for (int c = 0; c < int'(NUM_CKPTS); c++) begin
          if (CKPT_W'(c) == ckpt_alloc_id_i) begin
            ckpt_older_q[c][ckpt_alloc_id_i] <= 1'b0;
          end else begin
            logic c_still_valid;
            c_still_valid = ckpt_valid_q[c] && !(ckpt_free_valid_i && (CKPT_W'(c) == ckpt_free_id_i));
            ckpt_older_q[c][ckpt_alloc_id_i] <= c_still_valid;
            ckpt_older_q[ckpt_alloc_id_i][c] <= 1'b0;
          end
        end
        if (ckpt_sel_is_fb_c) begin
          fb_valid_q[ckpt_sel_pidx_c[FB_W-1:0]] <= 1'b1;
          fb_base_q[ckpt_sel_pidx_c[FB_W-1:0]]  <= ckpt_alloc_rec_pc_i[12 +: (XLEN-12)];
        end else begin
          page_valid_q[ckpt_sel_pidx_c] <= 1'b1;
          page_base_q[ckpt_sel_pidx_c]  <= ckpt_alloc_rec_pc_i[12 +: (XLEN-12)];
        end
      end
    end
  end

  assign occupancy_o            = occ_c;
  assign stat_total_allocs_o    = stat_total_allocs_q;
  assign stat_page_hits_o       = stat_page_hits_q;
  assign stat_fallback_allocs_o = stat_fallback_allocs_q;
  assign stat_table_stalls_o    = stat_table_stalls_q;

endmodule : mosaic_rob_pc_comp

`default_nettype wire
`endif // MOSAIC_ROB_PC_COMP_SV_
