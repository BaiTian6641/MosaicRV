// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV — Speculatively Renamed `aux6` Condition-Flag Register File
// (`rtl/core/backend/mosaic_aux6_rename.sv`)
// ============================================================================
// Strictly R01-compliant generic 6-bit condition-flag renamer for Chimera v2.5:
//   * Parameterized `PHYS_AUX_N` (default 16, supports 6..32), `BR_CKPTS`
//     (default 8), `NUM_THREADS` (1 or 2 SMT threads), `ALLOC_W` (default 4),
//     `RET_W` (default 4), and `WB_PORTS` (default 1, scalable to 2/4).
//   * 4-wide intra-bundle rename forwarding: allocates distinct physical tags
//     for flag-writing uops (`wr_aux6`) and supplies youngest older tag to
//     flag-reading uops (`rd_aux6` / conditional select / branch).
//   * 1-cycle exact branch-mispredict rollback (`ckpt_restore_i`) via per-
//     checkpoint younger-tag bitmasks: reclaims every younger speculative tag
//     back to `free_mask_q` in 1 cycle with ZERO tag leaks even when older
//     retirements occur between checkpoint save and mispredict, and ZERO
//     cross-thread interference under `NUM_THREADS = 2`.
//   * Multi-lane in-order retirement (`ret_valid_i`, `ret_wr_aux6_i`, `ret_tag_i`)
//     advancing per-thread `arch_tag_q[tid]` and `arch_aux6_q[tid]` while
//     freeing overwritten architectural physical tags.
//   * S-mode context-switch CSR port (`csr_saux6_rdata_o`, `csr_saux6_we_i`,
//     `csr_saux6_wdata_i[5:0]`) with per-thread selector (`csr_saux6_tid_i`).
//   * Zero latches, zero `$mod`/`$div`, 100% synchronous reset, clean under
//     lint (`-Wall`, `slang-tidy`), Yosys synthesis, and SymbiYosys k-ind.
//
// Active negative-control mutants (disabled in shipping build):
//   - MOSAIC_AUX6_MUTANT_NO_CKPT_RESTORE
//   - MOSAIC_AUX6_MUTANT_LEAK_FREE_TAG
// ============================================================================

`resetall
`default_nettype none

module mosaic_aux6_rename #(
    parameter int unsigned PHYS_AUX_N     = 16,
    parameter int unsigned BR_CKPTS       = 8,
    parameter int unsigned NUM_THREADS    = 1,
    parameter int unsigned ALLOC_W        = 4,
    parameter int unsigned RET_W          = 4,
    parameter int unsigned WB_PORTS       = 1,
    parameter bit          PIPE_FREE_HEAD = 1'b0,
    localparam int unsigned TAG_W      = (PHYS_AUX_N <= 1)  ? 1 : $clog2(PHYS_AUX_N),
    localparam int unsigned CKPT_W     = (BR_CKPTS <= 1)    ? 1 : $clog2(BR_CKPTS),
    localparam int unsigned TID_W      = (NUM_THREADS <= 1) ? 1 : $clog2(NUM_THREADS),
    localparam int unsigned ALLOC_ID_W = (ALLOC_W <= 1)     ? 1 : $clog2(ALLOC_W),
    localparam int unsigned FCNT_W     = $clog2(PHYS_AUX_N + 1)
) (
    input  logic                            clk_i,
    input  logic                            rst_n_i,

    // 4-wide speculative rename allocation & source lookup port
    input  logic [ALLOC_W-1:0]              alloc_valid_i,
    input  logic [ALLOC_W-1:0]              alloc_wr_aux6_i,
    input  logic [ALLOC_W-1:0]              alloc_rd_aux6_i,
    input  logic [TID_W-1:0]                alloc_tid_i             = '0,
    output logic                            alloc_ready_o,
    output logic [ALLOC_W-1:0]              alloc_wr_valid_o,
    output logic [ALLOC_W*TAG_W-1:0]        alloc_wr_tag_o,
    output logic [ALLOC_W*TAG_W-1:0]        alloc_wr_old_tag_o,
    output logic [ALLOC_W*TAG_W-1:0]        alloc_rd_tag_o,
    output logic [ALLOC_W-1:0]              alloc_rd_ready_o,
    output logic [ALLOC_W*6-1:0]            alloc_rd_val_o,

    // Execute / ALU completion writeback port(s)
    input  logic [WB_PORTS-1:0]             wb_valid_i              = '0,
    input  logic [WB_PORTS*TAG_W-1:0]       wb_tag_i                = '0,
    input  logic [WB_PORTS*6-1:0]           wb_aux6_i               = '0,

    // Direct execute-stage physical aux6 read ports (with same-cycle WB bypass)
    input  logic [TAG_W-1:0]                exec_rd0_tag_i          = '0,
    output logic [5:0]                      exec_rd0_val_o,
    output logic                            exec_rd0_ready_o,
    input  logic [TAG_W-1:0]                exec_rd1_tag_i          = '0,
    output logic [5:0]                      exec_rd1_val_o,
    output logic                            exec_rd1_ready_o,

    // Branch checkpoint save & 1-cycle mispredict restore port
    input  logic                            ckpt_save_i             = 1'b0,
    input  logic [CKPT_W-1:0]               ckpt_save_id_i          = '0,
    input  logic [TID_W-1:0]                ckpt_save_tid_i         = '0,
    input  logic                            ckpt_save_at_lane_en_i  = 1'b0,
    input  logic [ALLOC_ID_W-1:0]           ckpt_save_lane_i        = '0,
    input  logic                            ckpt_restore_i          = 1'b0,
    input  logic [CKPT_W-1:0]               ckpt_restore_id_i       = '0,
    input  logic [BR_CKPTS-1:0]             ckpt_release_mask_i     = '0,

    // Full per-thread (or all-thread) pipeline flush to architectural state
    input  logic                            flush_i                 = 1'b0,
    input  logic [TID_W-1:0]                flush_tid_i             = '0,
    input  logic                            flush_all_i             = 1'b1,

    // Multi-lane retirement port
    input  logic [RET_W-1:0]                ret_valid_i             = '0,
    input  logic [RET_W-1:0]                ret_wr_aux6_i           = '0,
    input  logic [RET_W*TAG_W-1:0]          ret_tag_i               = '0,
    input  logic [RET_W*TID_W-1:0]          ret_tid_i               = '0,

    // S-mode context-switch CSR port (`saux6`)
    input  logic [TID_W-1:0]                csr_saux6_tid_i         = '0,
    output logic [5:0]                      csr_saux6_rdata_o,
    input  logic                            csr_saux6_we_i          = 1'b0,
    input  logic [5:0]                      csr_saux6_wdata_i       = 6'd0,

    // Status & formal observability outputs
    output logic [NUM_THREADS*6-1:0]        arch_aux6_o,
    output logic [NUM_THREADS*TAG_W-1:0]    arch_tag_o,
    output logic [NUM_THREADS*TAG_W-1:0]    spec_tag_o,
    output logic [PHYS_AUX_N-1:0]           free_mask_o,
    output logic [FCNT_W-1:0]               free_count_o,
    output logic [BR_CKPTS-1:0]             ckpt_valid_o,
    output logic [NUM_THREADS*PHYS_AUX_N-1:0] thread_spec_mask_o,
    output logic [PHYS_AUX_N-1:0]           prf_ready_mask_o
`ifdef FORMAL
    ,
    output logic [PHYS_AUX_N-1:0]           f_prf_ready_o,
    output logic [PHYS_AUX_N*6-1:0]         f_prf_val_o,
    output logic [BR_CKPTS*TID_W-1:0]       f_ckpt_tid_o,
    output logic [BR_CKPTS*TAG_W-1:0]       f_ckpt_spec_tag_o,
    output logic [BR_CKPTS*PHYS_AUX_N-1:0]  f_ckpt_younger_mask_o,
    output logic [BR_CKPTS*BR_CKPTS-1:0]    f_ckpt_younger_ckpts_o,
    output logic                            f_do_restore_o,
    output logic [TID_W-1:0]                f_restore_tid_o,
    output logic [PHYS_AUX_N-1:0]           f_restore_ytags_o,
    output logic [BR_CKPTS-1:0]             f_restore_yckpts_o,
    output logic [NUM_THREADS-1:0]          f_flush_t_mask_o,
    output logic [NUM_THREADS*PHYS_AUX_N-1:0] f_ret_promoted_mask_o,
    output logic                            f_alloc_fire_o,
    output logic [TAG_W-1:0]                f_alloc_post_spec_o,
    output logic [ALLOC_W*TAG_W-1:0]        f_lane_post_spec_o
`endif
);

`ifdef MOSAIC_AUX6_MUTANT_NO_CKPT_RESTORE
    localparam bit MUT_NO_CKPT_RESTORE = 1'b1;
`else
    localparam bit MUT_NO_CKPT_RESTORE = 1'b0;
`endif

`ifdef MOSAIC_AUX6_MUTANT_LEAK_FREE_TAG
    localparam bit MUT_LEAK_FREE_TAG = 1'b1;
`else
    localparam bit MUT_LEAK_FREE_TAG = 1'b0;
`endif

`ifdef MOSAIC_AUX6_MUTANT_DUP_HEAD_TAG
    localparam bit MUT_DUP_HEAD_TAG = 1'b1;
`else
    localparam bit MUT_DUP_HEAD_TAG = 1'b0;
`endif

    // Elaboration parameter guards
    if ((NUM_THREADS != 1) && (NUM_THREADS != 2)) begin : g_bad_threads
        mosaic_aux6_rename_bad_num_threads u_bad_threads ();
    end
    if (PHYS_AUX_N < (NUM_THREADS + 2)) begin : g_bad_phys
        mosaic_aux6_rename_bad_phys_n u_bad_phys ();
    end

    // -------------------------------------------------------------------------
    // Resettable Physical File, Per-Thread Maps & Branch Checkpoints
    // -------------------------------------------------------------------------
    logic [PHYS_AUX_N-1:0][5:0]       prf_val_q;
    logic [PHYS_AUX_N-1:0]            prf_ready_q;
    logic [PHYS_AUX_N-1:0]            free_mask_q;

    logic [NUM_THREADS-1:0][5:0]      arch_aux6_q;
    logic [NUM_THREADS-1:0][TAG_W-1:0] arch_tag_q;
    logic [NUM_THREADS-1:0][TAG_W-1:0] spec_tag_q;
    logic [NUM_THREADS-1:0][PHYS_AUX_N-1:0] thread_spec_mask_q;

    logic [BR_CKPTS-1:0]              ckpt_valid_q;
    logic [BR_CKPTS-1:0][TID_W-1:0]   ckpt_tid_q;
    logic [BR_CKPTS-1:0][TAG_W-1:0]   ckpt_spec_tag_q;
    logic [BR_CKPTS-1:0][PHYS_AUX_N-1:0] ckpt_younger_mask_q;
    logic [BR_CKPTS-1:0][BR_CKPTS-1:0]   ckpt_younger_ckpts_q;

    // Registered pre-computed 4-slot free-tag skid head (`PIPE_FREE_HEAD=1`)
    logic [3:0]              head_valid_q;
    logic [3:0][TAG_W-1:0]   head_tag_q;

    // Normalize thread index safely when NUM_THREADS == 1
    function automatic logic [TID_W-1:0] norm_tid(input logic [TID_W-1:0] raw_t);
        if (NUM_THREADS == 1) begin
            norm_tid = '0;
        end else begin
            norm_tid = raw_t;
        end
    endfunction

    // Find-first-set over PHYS_AUX_N free bitmask: returns {found, tag_idx}
    function automatic logic [TAG_W:0] ffs_free(input logic [PHYS_AUX_N-1:0] mask_in);
        logic             found_v;
        logic [TAG_W-1:0] idx_v;
        begin
            found_v = 1'b0;
            idx_v   = '0;
            for (int unsigned p = 0; p < PHYS_AUX_N; p = p + 1) begin
                if (!found_v && mask_in[p]) begin
                    found_v = 1'b1;
                    idx_v   = TAG_W'(p);
                end
            end
            ffs_free = {found_v, idx_v};
        end
    endfunction

    // Find-last-set over PHYS_AUX_N free bitmask (dual-ended 2-level head precompute)
    function automatic logic [TAG_W:0] fls_free(input logic [PHYS_AUX_N-1:0] mask_in);
        logic             found_v;
        logic [TAG_W-1:0] idx_v;
        begin
            found_v = 1'b0;
            idx_v   = '0;
            for (int p = int'(PHYS_AUX_N) - 1; p >= 0; p = p - 1) begin
                if (!found_v && mask_in[p]) begin
                    found_v = 1'b1;
                    idx_v   = TAG_W'(unsigned'(p));
                end
            end
            fls_free = {found_v, idx_v};
        end
    endfunction

    // Same-cycle WB bypass lookup for a physical tag
    function automatic logic [6:0] read_prf_with_wb(
        input logic [TAG_W-1:0]             tag_in,
        input logic [PHYS_AUX_N-1:0][5:0]   val_arr,
        input logic [PHYS_AUX_N-1:0]        rdy_arr,
        input logic [WB_PORTS-1:0]          wb_v,
        input logic [WB_PORTS*TAG_W-1:0]    wb_t,
        input logic [WB_PORTS*6-1:0]        wb_d
    );
        logic       rdy_v;
        logic [5:0] val_v;
        begin
            rdy_v = 1'b0;
            val_v = 6'd0;
            for (int unsigned p = 0; p < PHYS_AUX_N; p = p + 1) begin
                if (tag_in == TAG_W'(p)) begin
                    rdy_v = rdy_arr[p];
                    val_v = val_arr[p];
                end
            end
            for (int unsigned w = 0; w < WB_PORTS; w = w + 1) begin
                if (wb_v[w] && (wb_t[w*TAG_W +: TAG_W] == tag_in)) begin
                    rdy_v = 1'b1;
                    val_v = wb_d[w*6 +: 6];
                end
            end
            read_prf_with_wb = {rdy_v, val_v};
        end
    endfunction

    // -------------------------------------------------------------------------
    // Combinational: Restore / Flush / Allocation / Intra-Bundle Forwarding
    // -------------------------------------------------------------------------
    logic [TID_W-1:0]               eff_alloc_tid_c;
    logic [TID_W-1:0]               eff_save_tid_c;
    logic [TID_W-1:0]               eff_flush_tid_c;
    logic [TID_W-1:0]               eff_csr_tid_c;

    logic                           do_restore_c;
    logic [TID_W-1:0]               restore_tid_c;
    logic [TAG_W-1:0]               restore_spec_tag_c;
    logic [PHYS_AUX_N-1:0]          restore_ytags_c;
    logic [BR_CKPTS-1:0]            restore_yckpts_c;
    logic [NUM_THREADS-1:0]         flush_t_mask_c;

    logic                           alloc_blocked_c;
    logic                           alloc_can_fit_c;
    logic                           alloc_fire_c;
    logic [PHYS_AUX_N-1:0]          alloc_take_mask_c;
    logic [TAG_W-1:0]               alloc_post_spec_c;
    logic [ALLOC_W-1:0][TAG_W-1:0]  lane_post_spec_c;
    logic [ALLOC_W-1:0][PHYS_AUX_N-1:0] lane_after_mask_c;

    logic [ALLOC_W-1:0]             comb_wr_valid_c;
    logic [ALLOC_W*TAG_W-1:0]       comb_wr_tag_c;
    logic [ALLOC_W*TAG_W-1:0]       comb_wr_old_tag_c;
    logic [ALLOC_W*TAG_W-1:0]       comb_rd_tag_c;
    logic [ALLOC_W-1:0]             comb_rd_ready_c;
    logic [ALLOC_W*6-1:0]           comb_rd_val_c;

    assign eff_alloc_tid_c = norm_tid(alloc_tid_i);
    assign eff_save_tid_c  = norm_tid(ckpt_save_tid_i);
    assign eff_flush_tid_c = norm_tid(flush_tid_i);
    assign eff_csr_tid_c   = norm_tid(csr_saux6_tid_i);

    always_comb begin : comb_ctrl_decode
        do_restore_c       = 1'b0;
        restore_tid_c      = '0;
        restore_spec_tag_c = '0;
        restore_ytags_c    = '0;
        restore_yckpts_c   = '0;
        flush_t_mask_c     = '0;

        for (int unsigned t = 0; t < NUM_THREADS; t = t + 1) begin
            flush_t_mask_c[t] = flush_i && (flush_all_i || (eff_flush_tid_c == TID_W'(t)));
        end

        for (int unsigned c = 0; c < BR_CKPTS; c = c + 1) begin
            if (ckpt_restore_i && ckpt_valid_q[c] && (ckpt_restore_id_i == CKPT_W'(c))) begin
                if (!flush_t_mask_c[ckpt_tid_q[c]]) begin
                    do_restore_c       = 1'b1;
                    restore_tid_c      = norm_tid(ckpt_tid_q[c]);
                    restore_spec_tag_c = ckpt_spec_tag_q[c];
                    restore_ytags_c    = ckpt_younger_mask_q[c];
                    restore_yckpts_c   = ckpt_younger_ckpts_q[c];
                end
            end
        end
    end

    // Block allocation for a thread on the cycle that thread is flushing or restoring
    assign alloc_blocked_c = flush_t_mask_c[eff_alloc_tid_c] ||
                             (do_restore_c && (restore_tid_c == eff_alloc_tid_c));

    always_comb begin : comb_alloc
        logic [PHYS_AUX_N-1:0] avail_v;
        logic [TAG_W-1:0]      cur_spec_v;
        logic                  cur_fresh_v;
        logic [TAG_W:0]        ffs_v;
        logic [6:0]            rd_res_v;
        logic                  fit_v;
        logic [PHYS_AUX_N-1:0] take_v;
        logic [ALLOC_W*PHYS_AUX_N-1:0] per_lane_take_v;
        logic [2:0]            head_ord_v;

        logic [6:0]            base_rd_res_v;
        logic                  seen_older_wr_v;

        avail_v           = free_mask_q;
        cur_spec_v        = spec_tag_q[eff_alloc_tid_c];
        cur_fresh_v       = 1'b0;
        seen_older_wr_v   = 1'b0;
        fit_v             = 1'b1;
        take_v            = '0;
        per_lane_take_v   = '0;
        head_ord_v        = 3'd0;
        comb_wr_valid_c   = '0;
        comb_wr_tag_c     = '0;
        comb_wr_old_tag_c = '0;
        comb_rd_tag_c     = '0;
        comb_rd_ready_c   = '0;
        comb_rd_val_c     = '0;
        lane_post_spec_c  = '0;
        lane_after_mask_c = '0;
        ffs_v             = '0;
        rd_res_v          = 7'd0;
        // Pre-compute 16:1 PRF+WB mux ONCE directly from registered spec_tag_q (zero ffs_free dependency!)
        base_rd_res_v     = read_prf_with_wb(spec_tag_q[eff_alloc_tid_c], prf_val_q, prf_ready_q,
                                             wb_valid_i, wb_tag_i, wb_aux6_i);

        for (int unsigned i = 0; i < ALLOC_W; i = i + 1) begin
            // Source read sees youngest older producer (intra-bundle or spec_tag_q)
            if (alloc_rd_aux6_i[i]) begin
                comb_rd_tag_c[i*TAG_W +: TAG_W] = cur_spec_v;
                if (seen_older_wr_v || cur_fresh_v) begin
                    // Newly allocated in an older lane of this same cycle -> not ready yet
                    comb_rd_ready_c[i]      = 1'b0;
                    comb_rd_val_c[i*6 +: 6] = 6'd0;
                end else begin
                    rd_res_v                = base_rd_res_v;
                    comb_rd_ready_c[i]      = rd_res_v[6];
                    comb_rd_val_c[i*6 +: 6] = rd_res_v[5:0];
                end
            end else begin
                comb_rd_tag_c[i*TAG_W +: TAG_W] = '0;
                comb_rd_ready_c[i]              = 1'b1;
                comb_rd_val_c[i*6 +: 6]         = 6'd0;
            end
            if (alloc_valid_i[i] && alloc_wr_aux6_i[i]) begin
                seen_older_wr_v = 1'b1;
            end

            // Destination allocation for flag-writing uop
            if (alloc_valid_i[i] && alloc_wr_aux6_i[i]) begin
                if (PIPE_FREE_HEAD && (ALLOC_W <= 4)) begin
                    if ((head_ord_v < 3'd4) && head_valid_q[head_ord_v[1:0]]) begin
                        ffs_v = {1'b1, head_tag_q[head_ord_v[1:0]]};
                    end else begin
                        ffs_v = '0;
                    end
                    head_ord_v = head_ord_v + 3'd1;
                end else begin
                    ffs_v = ffs_free(avail_v);
                end
                if (ffs_v[TAG_W]) begin
                    comb_wr_valid_c[i]                  = 1'b1;
                    comb_wr_tag_c[i*TAG_W +: TAG_W]     = ffs_v[TAG_W-1:0];
                    comb_wr_old_tag_c[i*TAG_W +: TAG_W] = cur_spec_v;
                    if (!PIPE_FREE_HEAD || (ALLOC_W > 4)) begin
                        avail_v[ffs_v[TAG_W-1:0]]       = 1'b0;
                    end
                    take_v[ffs_v[TAG_W-1:0]]            = 1'b1;
                    per_lane_take_v[i*PHYS_AUX_N +: PHYS_AUX_N] = (PHYS_AUX_N'(1) << ffs_v[TAG_W-1:0]);
                    cur_spec_v                          = ffs_v[TAG_W-1:0];
                    cur_fresh_v                         = 1'b1;
                end else begin
                    fit_v = 1'b0;
                end
            end
            lane_post_spec_c[i] = cur_spec_v;
        end

        // For each lane i, compute bitmask of tags allocated strictly AFTER lane i
        for (int unsigned i = 0; i < ALLOC_W; i = i + 1) begin
            lane_after_mask_c[i] = '0;
            for (int unsigned j = 0; j < ALLOC_W; j = j + 1) begin
                if (j > i) begin
                    lane_after_mask_c[i] = lane_after_mask_c[i] |
                                           per_lane_take_v[j*PHYS_AUX_N +: PHYS_AUX_N];
                end
            end
        end

        alloc_can_fit_c   = fit_v;
        alloc_fire_c      = (|alloc_valid_i) && !alloc_blocked_c && fit_v;
        alloc_take_mask_c = alloc_fire_c ? take_v : '0;
        alloc_post_spec_c = alloc_fire_c ? cur_spec_v : spec_tag_q[eff_alloc_tid_c];
    end

    // -------------------------------------------------------------------------
    // Combinational: Multi-Lane In-Order Retirement
    // -------------------------------------------------------------------------
    logic [NUM_THREADS-1:0][TAG_W-1:0]      ret_arch_tag_c;
    logic [NUM_THREADS-1:0][5:0]            ret_arch_aux6_c;
    logic [NUM_THREADS-1:0][PHYS_AUX_N-1:0] ret_promoted_mask_c;
    logic [PHYS_AUX_N-1:0]                  ret_free_mask_c;

    always_comb begin : comb_retire
        logic [NUM_THREADS*TAG_W-1:0]           atag_v;
        logic [NUM_THREADS*6-1:0]               aval_v;
        logic [NUM_THREADS*PHYS_AUX_N-1:0]      smask_v;
        logic [NUM_THREADS*PHYS_AUX_N-1:0]      prom_v;
        logic [PHYS_AUX_N-1:0]                  fmask_v;
        logic [TID_W-1:0]                       rt_v;
        logic [TAG_W-1:0]                       rtag_v;
        logic [6:0]                             rval_v;
        logic [PHYS_AUX_N-1:0]                  cur_sm_v;
        logic [TAG_W-1:0]                       cur_at_v;
        logic [NUM_THREADS-1:0]                 ret_blocked_v;

        for (int unsigned t = 0; t < NUM_THREADS; t = t + 1) begin
            atag_v[t*TAG_W +: TAG_W]             = arch_tag_q[t];
            aval_v[t*6 +: 6]                     = arch_aux6_q[t];
            smask_v[t*PHYS_AUX_N +: PHYS_AUX_N]  = thread_spec_mask_q[t];
            prom_v[t*PHYS_AUX_N +: PHYS_AUX_N]   = '0;
            ret_blocked_v[t]                     = 1'b0;
        end
        fmask_v  = '0;
        rt_v     = '0;
        rtag_v   = '0;
        rval_v   = 7'd0;
        cur_sm_v = '0;
        cur_at_v = '0;

        for (int unsigned r = 0; r < RET_W; r = r + 1) begin
            if (ret_valid_i[r] && ret_wr_aux6_i[r]) begin
                rt_v   = norm_tid(ret_tid_i[r*TID_W +: TID_W]);
                rtag_v = ret_tag_i[r*TAG_W +: TAG_W];
                rval_v = read_prf_with_wb(rtag_v, prf_val_q, prf_ready_q,
                                          wb_valid_i, wb_tag_i, wb_aux6_i);
                for (int unsigned t = 0; t < NUM_THREADS; t = t + 1) begin
                    if ((rt_v == TID_W'(t)) && !ret_blocked_v[t]) begin
                        cur_sm_v = smask_v[t*PHYS_AUX_N +: PHYS_AUX_N];
                        cur_at_v = atag_v[t*TAG_W +: TAG_W];
                        if (cur_sm_v[rtag_v] && rval_v[6]) begin
                            fmask_v[cur_at_v]                                   = 1'b1;
                            smask_v[t*PHYS_AUX_N +: PHYS_AUX_N]                 = cur_sm_v & ~(PHYS_AUX_N'(1) << rtag_v);
                            prom_v[t*PHYS_AUX_N +: PHYS_AUX_N]                  = prom_v[t*PHYS_AUX_N +: PHYS_AUX_N] | (PHYS_AUX_N'(1) << rtag_v);
                            atag_v[t*TAG_W +: TAG_W]                            = rtag_v;
                            aval_v[t*6 +: 6]                                    = rval_v[5:0];
                        end else begin
                            // Strictly preserve in-order retirement: never promote a younger lane past an unready older lane
                            ret_blocked_v[t] = 1'b1;
                        end
                    end
                end
            end
        end

        for (int unsigned t = 0; t < NUM_THREADS; t = t + 1) begin
            ret_arch_tag_c[t]      = atag_v[t*TAG_W +: TAG_W];
            ret_arch_aux6_c[t]     = aval_v[t*6 +: 6];
            ret_promoted_mask_c[t] = prom_v[t*PHYS_AUX_N +: PHYS_AUX_N];
        end
        ret_free_mask_c = fmask_v;
    end

    // -------------------------------------------------------------------------
    // Combinational: Direct Execute Read Ports & Free Count
    // -------------------------------------------------------------------------
    logic [6:0] exec_rd0_res_c;
    logic [6:0] exec_rd1_res_c;
    logic [FCNT_W-1:0] free_cnt_c;

    assign exec_rd0_res_c = read_prf_with_wb(exec_rd0_tag_i, prf_val_q, prf_ready_q,
                                             wb_valid_i, wb_tag_i, wb_aux6_i);
    assign exec_rd1_res_c = read_prf_with_wb(exec_rd1_tag_i, prf_val_q, prf_ready_q,
                                             wb_valid_i, wb_tag_i, wb_aux6_i);

    always_comb begin : comb_free_cnt
        free_cnt_c = '0;
        for (int unsigned p = 0; p < PHYS_AUX_N; p = p + 1) begin
            free_cnt_c = free_cnt_c + {{(FCNT_W-1){1'b0}}, free_mask_q[p]};
        end
    end

    always_comb begin : comb_prf_rdy_mask
        prf_ready_mask_o = prf_ready_q & ~free_mask_q;
        for (int unsigned w = 0; w < WB_PORTS; w = w + 1) begin
            if (wb_valid_i[w]) begin
                prf_ready_mask_o[wb_tag_i[w*TAG_W +: TAG_W]] = 1'b1;
            end
        end
        prf_ready_mask_o = prf_ready_mask_o & ~free_mask_q;
    end

    // -------------------------------------------------------------------------
    // Sequential State Update (100% Synchronous Reset, Tag-Conservation Exact)
    // -------------------------------------------------------------------------
    always_ff @(posedge clk_i) begin : ff_aux6_rename
        if (!rst_n_i) begin
            prf_val_q            <= '0;
            prf_ready_q          <= '0;
            free_mask_q          <= {PHYS_AUX_N{1'b1}};
            arch_aux6_q          <= '0;
            arch_tag_q           <= '0;
            spec_tag_q           <= '0;
            thread_spec_mask_q   <= '0;
            ckpt_valid_q         <= '0;
            ckpt_tid_q           <= '0;
            ckpt_spec_tag_q      <= '0;
            ckpt_younger_mask_q  <= '0;
            ckpt_younger_ckpts_q <= '0;

            for (int unsigned t = 0; t < NUM_THREADS; t = t + 1) begin
                arch_tag_q[t]         <= TAG_W'(t);
                spec_tag_q[t]         <= TAG_W'(t);
                arch_aux6_q[t]        <= 6'd0;
                prf_val_q[TAG_W'(t)]  <= 6'd0;
                prf_ready_q[TAG_W'(t)]<= 1'b1;
                free_mask_q[TAG_W'(t)]<= 1'b0;
            end
            head_valid_q <= '0;
            head_tag_q   <= '0;
            for (int unsigned k = 0; k < 4; k = k + 1) begin
                if ((NUM_THREADS + k) < PHYS_AUX_N) begin
                    head_valid_q[k] <= 1'b1;
                    head_tag_q[k]   <= TAG_W'(NUM_THREADS + k);
                end
            end
        end else begin
            // 1. Writeback completion updates physical file (before/under reclaim masks)
            for (int unsigned w = 0; w < WB_PORTS; w = w + 1) begin
                if (wb_valid_i[w]) begin
                    for (int unsigned p = 0; p < PHYS_AUX_N; p = p + 1) begin
                        if (wb_tag_i[w*TAG_W +: TAG_W] == TAG_W'(p)) begin
                            prf_val_q[p]   <= wb_aux6_i[w*6 +: 6];
                            prf_ready_q[p] <= 1'b1;
                        end
                    end
                end
            end

            // 2. Compute reclaimed mask from retire, branch restore, and full flush
            begin : blk_state_upd
                logic [PHYS_AUX_N-1:0] reclaim_v;
                logic [PHYS_AUX_N-1:0] next_free_v;
                logic [PHYS_AUX_N-1:0] next_rdy_v;
                logic [TAG_W-1:0]      save_tag_v;
                logic [PHYS_AUX_N-1:0] save_ytags_v;
                logic                  do_save_v;
                logic [PHYS_AUX_N-1:0] ym_v;
                logic [BR_CKPTS-1:0]   yc_v;

                reclaim_v = ret_free_mask_c;

                for (int unsigned t = 0; t < NUM_THREADS; t = t + 1) begin
                    // Apply retirement architectural updates first
                    arch_tag_q[t]  <= ret_arch_tag_c[t];
                    arch_aux6_q[t] <= ret_arch_aux6_c[t];

                    if (flush_t_mask_c[t]) begin
                        // Full flush of thread t -> restore spec_tag to post-retire arch_tag, reclaim all spec tags
                        reclaim_v             = reclaim_v | (thread_spec_mask_q[t] & ~ret_promoted_mask_c[t]);
                        spec_tag_q[t]         <= ret_arch_tag_c[t];
                        thread_spec_mask_q[t] <= '0;
                    end else if (do_restore_c && (restore_tid_c == TID_W'(t))) begin
                        // 1-cycle branch mispredict rollback for thread t
                        if (!MUT_LEAK_FREE_TAG) begin
                            reclaim_v = reclaim_v | (restore_ytags_c & ~ret_promoted_mask_c[t]);
                        end
                        if (!MUT_NO_CKPT_RESTORE) begin
                            spec_tag_q[t] <= restore_spec_tag_c;
                        end
                        thread_spec_mask_q[t] <= (thread_spec_mask_q[t] & ~ret_promoted_mask_c[t]) &
                                                 ~restore_ytags_c;
                    end else begin
                        // Normal progression (+ optional allocation for thread t)
                        if (alloc_fire_c && (eff_alloc_tid_c == TID_W'(t))) begin
                            spec_tag_q[t]         <= alloc_post_spec_c;
                            thread_spec_mask_q[t] <= (thread_spec_mask_q[t] & ~ret_promoted_mask_c[t]) |
                                                     alloc_take_mask_c;
                        end else begin
                            thread_spec_mask_q[t] <= thread_spec_mask_q[t] & ~ret_promoted_mask_c[t];
                        end
                    end
                end

                // Update free_mask_q & prf_ready_q atomically
                next_free_v = (free_mask_q & ~alloc_take_mask_c) | reclaim_v;
                next_rdy_v  = prf_ready_q;
                for (int unsigned w = 0; w < WB_PORTS; w = w + 1) begin
                    if (wb_valid_i[w]) begin
                        next_rdy_v[wb_tag_i[w*TAG_W +: TAG_W]] = 1'b1;
                    end
                end
                next_rdy_v = next_rdy_v & ~alloc_take_mask_c & ~reclaim_v;

                // S-mode context-switch CSR write (`saux6`) updates architectural aux6 & PRF value
                if (csr_saux6_we_i) begin
                    arch_aux6_q[eff_csr_tid_c]             <= csr_saux6_wdata_i;
                    prf_val_q[ret_arch_tag_c[eff_csr_tid_c]] <= csr_saux6_wdata_i;
                    next_rdy_v[ret_arch_tag_c[eff_csr_tid_c]] = 1'b1;
                end

                free_mask_q <= next_free_v;
                prf_ready_q <= next_rdy_v;

                // Pre-compute 4 disjoint free tags for next cycle (`PIPE_FREE_HEAD=1`: 2-level dual-end pick)
                if (PIPE_FREE_HEAD) begin
                    logic [TAG_W:0]        p0_v, p1_v, p2_v, p3_v;
                    logic [PHYS_AUX_N-1:0] rem2_v;
                    logic                  p1_uniq_v, p3_uniq_v;

                    p0_v      = ffs_free(next_free_v);
                    p1_v      = fls_free(next_free_v);
                    p1_uniq_v = p1_v[TAG_W] && (p1_v[TAG_W-1:0] != p0_v[TAG_W-1:0]);
                    rem2_v    = next_free_v &
                                ~(p0_v[TAG_W] ? (PHYS_AUX_N'(1) << p0_v[TAG_W-1:0]) : '0) &
                                ~(p1_uniq_v   ? (PHYS_AUX_N'(1) << p1_v[TAG_W-1:0]) : '0);
                    p2_v      = ffs_free(rem2_v);
                    p3_v      = fls_free(rem2_v);
                    p3_uniq_v = p3_v[TAG_W] && (p3_v[TAG_W-1:0] != p2_v[TAG_W-1:0]);

                    head_valid_q[0] <= p0_v[TAG_W];
                    head_tag_q[0]   <= p0_v[TAG_W-1:0];
                    head_valid_q[1] <= p1_uniq_v;
                    head_tag_q[1]   <= MUT_DUP_HEAD_TAG ? p0_v[TAG_W-1:0] : p1_v[TAG_W-1:0];
                    head_valid_q[2] <= p2_v[TAG_W];
                    head_tag_q[2]   <= p2_v[TAG_W-1:0];
                    head_valid_q[3] <= p3_uniq_v;
                    head_tag_q[3]   <= p3_v[TAG_W-1:0];
                end

                // 3. Branch checkpoint table maintenance
                do_save_v    = ckpt_save_i && !flush_t_mask_c[eff_save_tid_c] &&
                               !(do_restore_c && (restore_tid_c == eff_save_tid_c));
                save_tag_v   = spec_tag_q[eff_save_tid_c];
                save_ytags_v = '0;
                if (alloc_fire_c && (eff_alloc_tid_c == eff_save_tid_c)) begin
                    if (ckpt_save_at_lane_en_i) begin
                        save_tag_v   = lane_post_spec_c[ckpt_save_lane_i];
                        save_ytags_v = lane_after_mask_c[ckpt_save_lane_i];
                    end else begin
                        save_tag_v   = alloc_post_spec_c;
                        save_ytags_v = '0;
                    end
                end

                for (int unsigned c = 0; c < BR_CKPTS; c = c + 1) begin
                    if (do_save_v && (ckpt_save_id_i == CKPT_W'(c))) begin
                        ckpt_valid_q[c]         <= 1'b1;
                        ckpt_tid_q[c]           <= eff_save_tid_c;
                        ckpt_spec_tag_q[c]      <= save_tag_v;
                        ckpt_younger_mask_q[c]  <= save_ytags_v;
                        ckpt_younger_ckpts_q[c] <= '0;
                    end else if (ckpt_valid_q[c]) begin
                        if (flush_t_mask_c[ckpt_tid_q[c]] ||
                            ckpt_release_mask_i[c] ||
                            (do_restore_c && ((ckpt_restore_id_i == CKPT_W'(c)) || restore_yckpts_c[c]))) begin
                            ckpt_valid_q[c]         <= 1'b0;
                            ckpt_younger_mask_q[c]  <= '0;
                            ckpt_younger_ckpts_q[c] <= '0;
                        end else begin
                            // Existing older checkpoint survives: update younger tag & ckpt masks
                            ym_v = ckpt_younger_mask_q[c] & ~ret_promoted_mask_c[ckpt_tid_q[c]];
                            yc_v = ckpt_younger_ckpts_q[c] & ~ckpt_release_mask_i;

                            if (do_restore_c && (restore_tid_c == norm_tid(ckpt_tid_q[c]))) begin
                                ym_v = ym_v & ~restore_ytags_c;
                                yc_v = yc_v & ~restore_yckpts_c;
                                yc_v[ckpt_restore_id_i] = 1'b0;
                            end
                            if (alloc_fire_c && (eff_alloc_tid_c == norm_tid(ckpt_tid_q[c]))) begin
                                ym_v = ym_v | alloc_take_mask_c;
                            end
                            if (do_save_v && (eff_save_tid_c == norm_tid(ckpt_tid_q[c]))) begin
                                yc_v[ckpt_save_id_i] = 1'b1;
                            end
                            ckpt_younger_mask_q[c]  <= ym_v;
                            ckpt_younger_ckpts_q[c] <= yc_v;
                        end
                    end
                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // Outputs
    // -------------------------------------------------------------------------
    assign alloc_ready_o      = !alloc_blocked_c && alloc_can_fit_c;
    assign alloc_wr_valid_o   = alloc_fire_c ? comb_wr_valid_c   : '0;
    assign alloc_wr_tag_o     = alloc_fire_c ? comb_wr_tag_c     : '0;
    assign alloc_wr_old_tag_o = alloc_fire_c ? comb_wr_old_tag_c : '0;
    assign alloc_rd_tag_o     = comb_rd_tag_c;
    assign alloc_rd_ready_o   = comb_rd_ready_c;
    assign alloc_rd_val_o     = comb_rd_val_c;

    assign exec_rd0_ready_o   = exec_rd0_res_c[6];
    assign exec_rd0_val_o     = exec_rd0_res_c[5:0];
    assign exec_rd1_ready_o   = exec_rd1_res_c[6];
    assign exec_rd1_val_o     = exec_rd1_res_c[5:0];

    assign csr_saux6_rdata_o  = arch_aux6_q[eff_csr_tid_c];

    assign free_mask_o        = free_mask_q;
    assign free_count_o       = free_cnt_c;
    assign ckpt_valid_o       = ckpt_valid_q;

    always_comb begin : comb_pack_obs
        for (int unsigned t = 0; t < NUM_THREADS; t = t + 1) begin
            arch_aux6_o[t*6 +: 6]                      = arch_aux6_q[t];
            arch_tag_o[t*TAG_W +: TAG_W]               = arch_tag_q[t];
            spec_tag_o[t*TAG_W +: TAG_W]               = spec_tag_q[t];
            thread_spec_mask_o[t*PHYS_AUX_N +: PHYS_AUX_N] = thread_spec_mask_q[t];
        end
    end

`ifdef FORMAL
    assign f_prf_ready_o      = prf_ready_q;
    assign f_do_restore_o     = do_restore_c;
    assign f_restore_tid_o    = restore_tid_c;
    assign f_restore_ytags_o  = restore_ytags_c;
    assign f_restore_yckpts_o = restore_yckpts_c;
    assign f_flush_t_mask_o   = flush_t_mask_c;
    assign f_alloc_fire_o     = alloc_fire_c;
    assign f_alloc_post_spec_o = alloc_post_spec_c;

    always_comb begin : comb_formal_obs
        for (int unsigned p = 0; p < PHYS_AUX_N; p = p + 1) begin
            f_prf_val_o[p*6 +: 6] = prf_val_q[p];
        end
        for (int unsigned c = 0; c < BR_CKPTS; c = c + 1) begin
            f_ckpt_tid_o[c*TID_W +: TID_W]                  = ckpt_tid_q[c];
            f_ckpt_spec_tag_o[c*TAG_W +: TAG_W]             = ckpt_spec_tag_q[c];
            f_ckpt_younger_mask_o[c*PHYS_AUX_N +: PHYS_AUX_N] = ckpt_younger_mask_q[c];
            f_ckpt_younger_ckpts_o[c*BR_CKPTS +: BR_CKPTS]  = ckpt_younger_ckpts_q[c];
        end
        for (int unsigned t = 0; t < NUM_THREADS; t = t + 1) begin
            f_ret_promoted_mask_o[t*PHYS_AUX_N +: PHYS_AUX_N] = ret_promoted_mask_c[t];
        end
        for (int unsigned l = 0; l < ALLOC_W; l = l + 1) begin
            f_lane_post_spec_o[l*TAG_W +: TAG_W] = lane_post_spec_c[l];
        end
    end
`endif

endmodule : mosaic_aux6_rename

`default_nettype wire
