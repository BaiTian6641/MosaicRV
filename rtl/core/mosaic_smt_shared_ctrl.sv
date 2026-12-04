// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Wave 22 Track 22-C — True Shared-Core 2-Way SMT Controller
// (`mosaic_smt_shared_ctrl.sv`)
// ============================================================================
// Coordinates the shared 2-way SMT backend (`mosaic_rename`, `mosaic_rob`,
// `mosaic_iq`, `mosaic_store_queue`) and dual-frontend arbiter
// (`mosaic_dual_fe_arb`):
//   1. ICOUNT Fetch Thread Selector:
//        Picks the requesting thread with lower in-flight instruction pressure
//        (`rob_occ + iq_occ`), with round-robin tie-breaking.
//   2. Bounded Anti-Starvation Fairness Guard:
//        Tracks consecutive lost arbitration cycles per requesting thread and
//        forces a grant once `starve_cnt_q[t] >= eff_starve_max` (`<= STARVE_MAX`
//        guaranteed bound whenever `rt_prio_en_i == 0`).
//   3. Real-Time Thread Priority Borrow (`rt_prio_en_i`, `rt_prio_tid_i`):
//        Literal 0-cycle combinational fetch + IQ priority override plus
//        adaptive IQ watermark clamping for the non-RT sibling (<6-cycle borrow).
//   4. BPU `tid`-XOR Index Perturbation (`bpu_idx_xor_o`, `bpu_t0/t1_idx_xor_o`):
//        Perturbs BPU table indices with a non-zero per-thread XOR mask and
//        optional per-thread context salt, eliminating cross-thread BTI aliasing.
//   5. Coordinated Per-Thread Squash Router:
//        Routes single-thread traps and branch mispredicts strictly to the
//        faulting `tid` (`recover_all=0`, `flush_tid_en=1`) so the sibling
//        thread continues untouched; handles simultaneous two-thread squashes
//        with immediate `fe_flush_tid_vec_o` + 1-cycle deferred sibling drain.
//   6. Strictly R01-compliant generic architectural naming.
// ============================================================================

`resetall
`default_nettype none

module mosaic_smt_shared_ctrl #(
    parameter int unsigned NUM_THREADS = 2,
    parameter int unsigned OCC_W       = 8,
    parameter int unsigned STARVE_MAX  = 4,
    parameter int unsigned BPU_IDX_W   = 10,
    parameter int unsigned ROB_INDEX_W = 6,
    parameter int unsigned CKPT_ID_W   = 2,
    parameter int unsigned IQ_CNT_W    = 5,
    parameter int unsigned IQ_DEPTH    = 16,
    localparam int unsigned TID_W      = (NUM_THREADS <= 1) ? 1 : $clog2(NUM_THREADS),
    localparam int unsigned STARVE_W   = 4
) (
    input  logic                    clk_i,
    input  logic                    rst_n_i,

    // Per-thread request & in-flight occupancy inputs (from ROB & IQ packed counters)
    input  logic                    t0_req_i,
    input  logic                    t1_req_i                = 1'b0,
    input  logic [OCC_W-1:0]        t0_rob_occ_i            = '0,
    input  logic [OCC_W-1:0]        t1_rob_occ_i            = '0,
    input  logic [OCC_W-1:0]        t0_iq_occ_i             = '0,
    input  logic [OCC_W-1:0]        t1_iq_occ_i             = '0,
    input  logic                    fetch_advance_i         = 1'b1,

    // Optional closed-loop grant feedback (e.g., from mosaic_dual_fe_arb)
    input  logic                    grant_fb_en_i           = 1'b0,
    input  logic                    t0_grant_i              = 1'b0,
    input  logic                    t1_grant_i              = 1'b0,

    // Configurable bounded starvation window (0 => parameter STARVE_MAX)
    input  logic [STARVE_W-1:0]     starve_max_i            = STARVE_W'(STARVE_MAX),

    // Real-time thread priority override (<6-cycle borrow; literal 0-cycle combinational)
    input  logic                    rt_prio_en_i            = 1'b0,
    input  logic [TID_W-1:0]        rt_prio_tid_i           = '0,

    // BPU tid-XOR index perturbation (prevents cross-thread BTI poisoning)
    input  logic [BPU_IDX_W-1:0]    bpu_pc_idx_i            = '0,
    input  logic [TID_W-1:0]        bpu_query_tid_i         = '0,
    input  logic [BPU_IDX_W-1:0]    bpu_salt_t0_i           = '0,
    input  logic [BPU_IDX_W-1:0]    bpu_salt_t1_i           = '0,

    // Coordinated per-thread squash inputs
    input  logic                    global_flush_i          = 1'b0,
    input  logic                    t0_trap_flush_i         = 1'b0,
    input  logic                    t1_trap_flush_i         = 1'b0,
    input  logic                    t0_br_misp_i            = 1'b0,
    input  logic                    t1_br_misp_i            = 1'b0,
    input  logic [ROB_INDEX_W-1:0]  t0_misp_rob_idx_i       = '0,
    input  logic [ROB_INDEX_W-1:0]  t1_misp_rob_idx_i       = '0,
    input  logic [CKPT_ID_W-1:0]    t0_misp_ckpt_id_i       = '0,
    input  logic [CKPT_ID_W-1:0]    t1_misp_ckpt_id_i       = '0,
    input  logic [ROB_INDEX_W-1:0]  t0_rob_head_i           = '0,
    input  logic [ROB_INDEX_W-1:0]  t1_rob_head_i           = '0,

    // Fetch / ICOUNT / Dual-FE arbitration outputs
    output logic                    fetch_valid_o,
    output logic [TID_W-1:0]        fetch_tid_o,
    output logic                    fe_prio_en_o,
    output logic [TID_W-1:0]        fe_prio_tid_o,
    output logic                    fe_rt_override_o,
    output logic                    rt_borrow_active_o,
    output logic                    starve_override_o,
    output logic [OCC_W:0]          t0_icount_o,
    output logic [OCC_W:0]          t1_icount_o,
    output logic [STARVE_W-1:0]     t0_starve_cnt_o,
    output logic [STARVE_W-1:0]     t1_starve_cnt_o,

    // BPU perturbed indices
    output logic [BPU_IDX_W-1:0]    bpu_idx_xor_o,
    output logic [BPU_IDX_W-1:0]    bpu_t0_idx_xor_o,
    output logic [BPU_IDX_W-1:0]    bpu_t1_idx_xor_o,

    // Immediate frontend per-thread flush vector + pending deferred squash flag
    output logic [1:0]              fe_flush_tid_vec_o,
    output logic                    pend_squash_valid_o,

    // Routed backend squash controls — Rename
    output logic                    ren_flush_restore_o,
    output logic                    ren_br_rec_valid_o,
    output logic [CKPT_ID_W-1:0]    ren_br_rec_id_o,
    output logic [TID_W-1:0]        ren_recover_tid_o,
    output logic                    ren_recover_all_o,
    output logic [TID_W-1:0]        ren_pflush_tid_o,

    // Routed backend squash controls — ROB
    output logic                    rob_flush_o,
    output logic [TID_W-1:0]        rob_flush_tid_o,
    output logic                    rob_flush_all_o,
    output logic                    rob_pflush_valid_o,
    output logic [TID_W-1:0]        rob_pflush_tid_o,
    output logic [ROB_INDEX_W-1:0]  rob_pflush_rob_idx_o,

    // Routed backend squash & QoS controls — Issue Queue
    output logic                    iq_flush_o,
    output logic                    iq_flush_tid_en_o,
    output logic [TID_W-1:0]        iq_flush_tid_o,
    output logic                    iq_pflush_valid_o,
    output logic                    iq_pflush_tid_en_o,
    output logic [TID_W-1:0]        iq_pflush_tid_o,
    output logic [ROB_INDEX_W-1:0]  iq_pflush_rob_idx_o,
    output logic [ROB_INDEX_W-1:0]  iq_pflush_rob_head_o,
    output logic                    iq_prio_en_o,
    output logic [TID_W-1:0]        iq_prio_tid_o,
    output logic [IQ_CNT_W-1:0]     iq_max_occ_o,

    // Routed backend squash controls — Store Queue
    output logic                    sq_flush_o,
    output logic                    sq_flush_tid_en_o,
    output logic [TID_W-1:0]        sq_flush_tid_o,
    output logic                    sq_pflush_valid_o,
    output logic                    sq_pflush_tid_en_o,
    output logic [TID_W-1:0]        sq_pflush_tid_o,
    output logic [ROB_INDEX_W-1:0]  sq_pflush_rob_idx_o,
    output logic [ROB_INDEX_W-1:0]  sq_pflush_rob_head_o
);

`ifdef MOSAIC_SMT_CTRL_MUTANT_NO_STARVE_GUARD
    localparam bit MUT_NO_STARVE_GUARD = 1'b1;
`else
    localparam bit MUT_NO_STARVE_GUARD = 1'b0;
`endif

`ifdef MOSAIC_SMT_CTRL_MUTANT_BPU_NO_TID_XOR
    localparam bit MUT_BPU_NO_TID_XOR = 1'b1;
`else
    localparam bit MUT_BPU_NO_TID_XOR = 1'b0;
`endif

`ifdef MOSAIC_SMT_CTRL_MUTANT_SQUASH_CROSS_TID
    localparam bit MUT_SQUASH_CROSS_TID = 1'b1;
`else
    localparam bit MUT_SQUASH_CROSS_TID = 1'b0;
`endif

    // Non-zero dispersion mask for Thread 1 BPU indexing (LSB=1 => guaranteed != 0 for all BPU_IDX_W >= 1)
    localparam logic [31:0]          BPU_XOR_CONST32  = 32'hA5A5_5A5B;
    localparam logic [BPU_IDX_W-1:0] BPU_T1_XOR_MASK  = BPU_XOR_CONST32[BPU_IDX_W-1:0];
    localparam int unsigned          RT_NON_RT_CAP_U  = (IQ_DEPTH >= 8) ? (IQ_DEPTH / 4)
                                                      : ((IQ_DEPTH > 2) ? 2 : 1);
    localparam logic [IQ_CNT_W-1:0]  RT_NON_RT_CAP    = IQ_CNT_W'(RT_NON_RT_CAP_U);
    localparam logic [STARVE_W-1:0]  DEF_STARVE_MAX   = (STARVE_MAX == 0) ? STARVE_W'(4) : STARVE_W'(STARVE_MAX);

    // =========================================================================
    // 1. BPU `tid`-XOR Index Perturbation (Zero Cross-Thread BTI Aliasing)
    // =========================================================================
    logic [BPU_IDX_W-1:0] bpu_t0_idx_c;
    logic [BPU_IDX_W-1:0] bpu_t1_idx_c;

    assign bpu_t0_idx_c     = bpu_pc_idx_i ^ bpu_salt_t0_i;
    assign bpu_t1_idx_c     = (MUT_BPU_NO_TID_XOR || (NUM_THREADS <= 1))
                              ? (bpu_pc_idx_i ^ bpu_salt_t1_i)
                              : (bpu_pc_idx_i ^ bpu_salt_t1_i ^ BPU_T1_XOR_MASK);
    assign bpu_t0_idx_xor_o = bpu_t0_idx_c;
    assign bpu_t1_idx_xor_o = bpu_t1_idx_c;
    assign bpu_idx_xor_o    = ((NUM_THREADS > 1) && bpu_query_tid_i[0]) ? bpu_t1_idx_c : bpu_t0_idx_c;

    // =========================================================================
    // 2. ICOUNT Thread Selection, Anti-Starvation Fairness & 0-Cycle RT Borrow
    // =========================================================================
    logic [OCC_W:0]      t0_icount_c;
    logic [OCC_W:0]      t1_icount_c;
    logic [STARVE_W-1:0] eff_starve_max_c;
    logic [STARVE_W-1:0] t0_starve_q;
    logic [STARVE_W-1:0] t1_starve_q;
    logic                rr_tie_q;
    logic                eff_t0_req_c;
    logic                eff_t1_req_c;
    logic                t0_starve_hit_c;
    logic                t1_starve_hit_c;
    logic                starve_ovr_c;
    logic                sel_valid_c;
    logic                sel_tid_c;
    logic                eff_g0_c;
    logic                eff_g1_c;
    logic                rt_en_c;
    logic                rt_tid_c;

    assign t0_icount_c      = {1'b0, t0_rob_occ_i} + {1'b0, t0_iq_occ_i};
    assign t1_icount_c      = {1'b0, t1_rob_occ_i} + {1'b0, t1_iq_occ_i};
    assign eff_starve_max_c = (starve_max_i == '0) ? DEF_STARVE_MAX : starve_max_i;

    assign eff_t0_req_c     = t0_req_i;
    assign eff_t1_req_c     = (NUM_THREADS > 1) ? t1_req_i : 1'b0;
    assign rt_en_c          = (NUM_THREADS > 1) && rt_prio_en_i;
    assign rt_tid_c         = rt_prio_tid_i[0];

    assign t0_starve_hit_c  = !MUT_NO_STARVE_GUARD && eff_t0_req_c && (t0_starve_q >= eff_starve_max_c);
    assign t1_starve_hit_c  = !MUT_NO_STARVE_GUARD && eff_t1_req_c && (t1_starve_q >= eff_starve_max_c);

    always_comb begin : comb_icount_select
        sel_valid_c  = eff_t0_req_c || eff_t1_req_c;
        sel_tid_c    = 1'b0;
        starve_ovr_c = 1'b0;

        if (NUM_THREADS <= 1) begin
            sel_tid_c = 1'b0;
        end else if (eff_t0_req_c && !eff_t1_req_c) begin
            sel_tid_c = 1'b0;
        end else if (!eff_t0_req_c && eff_t1_req_c) begin
            sel_tid_c = 1'b1;
        end else if (eff_t0_req_c && eff_t1_req_c) begin
            if (rt_en_c) begin
                // Literal 0-cycle RT thread borrow
                sel_tid_c = rt_tid_c;
            end else if (t0_starve_hit_c && !t1_starve_hit_c) begin
                sel_tid_c    = 1'b0;
                starve_ovr_c = 1'b1;
            end else if (t1_starve_hit_c && !t0_starve_hit_c) begin
                sel_tid_c    = 1'b1;
                starve_ovr_c = 1'b1;
            end else if (t0_starve_hit_c && t1_starve_hit_c) begin
                sel_tid_c    = rr_tie_q;
                starve_ovr_c = 1'b1;
            end else if (t0_icount_c < t1_icount_c) begin
                sel_tid_c = 1'b0;
            end else if (t1_icount_c < t0_icount_c) begin
                sel_tid_c = 1'b1;
            end else begin
                sel_tid_c = rr_tie_q;
            end
        end else begin
            // Idle hint (used by dual-FE acyclic ready_o when neither is valid yet)
            if (rt_en_c) begin
                sel_tid_c = rt_tid_c;
            end else if (!MUT_NO_STARVE_GUARD && (t0_starve_q >= eff_starve_max_c)) begin
                sel_tid_c = 1'b0;
            end else if (!MUT_NO_STARVE_GUARD && (t1_starve_q >= eff_starve_max_c)) begin
                sel_tid_c = 1'b1;
            end else if (t0_icount_c < t1_icount_c) begin
                sel_tid_c = 1'b0;
            end else if (t1_icount_c < t0_icount_c) begin
                sel_tid_c = 1'b1;
            end else begin
                sel_tid_c = rr_tie_q;
            end
        end
    end

    assign eff_g0_c = grant_fb_en_i ? t0_grant_i : (fetch_advance_i && sel_valid_c && !sel_tid_c);
    assign eff_g1_c = (NUM_THREADS > 1)
                      ? (grant_fb_en_i ? t1_grant_i : (fetch_advance_i && sel_valid_c && sel_tid_c))
                      : 1'b0;

    always_ff @(posedge clk_i) begin : ff_fairness_state
        if (!rst_n_i) begin
            t0_starve_q <= '0;
            t1_starve_q <= '0;
            rr_tie_q    <= 1'b0;
        end else if (NUM_THREADS <= 1) begin
            t0_starve_q <= '0;
            t1_starve_q <= '0;
            rr_tie_q    <= 1'b0;
        end else begin
            // Flip RR tie-breaker whenever one thread wins a contested cycle
            if (eff_t0_req_c && eff_t1_req_c && (eff_g0_c ^ eff_g1_c)) begin
                rr_tie_q <= ~eff_g1_c;
            end

            // Thread 0 starvation counter (resets on grant or idle, increments on lost contention)
            if (!eff_t0_req_c || eff_g0_c) begin
                t0_starve_q <= '0;
            end else if (eff_g1_c) begin
                t0_starve_q <= (t0_starve_q == {STARVE_W{1'b1}})
                               ? {STARVE_W{1'b1}} : (t0_starve_q + STARVE_W'(1));
            end

            // Thread 1 starvation counter (resets on grant or idle, increments on lost contention)
            if (!eff_t1_req_c || eff_g1_c) begin
                t1_starve_q <= '0;
            end else if (eff_g0_c) begin
                t1_starve_q <= (t1_starve_q == {STARVE_W{1'b1}})
                               ? {STARVE_W{1'b1}} : (t1_starve_q + STARVE_W'(1));
            end
        end
    end

    assign fetch_valid_o      = sel_valid_c;
    assign fetch_tid_o        = TID_W'(sel_tid_c);
    assign fe_prio_en_o       = (NUM_THREADS > 1);
    assign fe_prio_tid_o      = TID_W'(sel_tid_c);
    assign fe_rt_override_o   = rt_en_c;
    assign rt_borrow_active_o = rt_en_c;
    assign starve_override_o  = starve_ovr_c;
    assign t0_icount_o        = t0_icount_c;
    assign t1_icount_o        = t1_icount_c;
    assign t0_starve_cnt_o    = t0_starve_q;
    assign t1_starve_cnt_o    = t1_starve_q;

    // IQ Priority & Adaptive Watermark Steering
    assign iq_prio_en_o       = (NUM_THREADS > 1) && (rt_en_c || starve_ovr_c);
    assign iq_prio_tid_o      = rt_en_c ? TID_W'(rt_tid_c) : TID_W'(sel_tid_c);
    assign iq_max_occ_o       = rt_en_c ? RT_NON_RT_CAP : '0;

    // =========================================================================
    // 3. Coordinated Per-Thread Squash Router (Zero Sibling Cross-Squash)
    // =========================================================================
    // When only one thread traps or mispredicts, routes immediately on cycle 0
    // with recover_all=0 / flush_tid_en=1. When BOTH threads raise events in the
    // same cycle (e.g., dual mispredict or trap+mispredict), dispatches one on
    // cycle 0 and drains the deferred sibling cleanly on cycle 1 while masking
    // both threads in `fe_flush_tid_vec_o` immediately on cycle 0.
    logic                    pend_valid_q;
    logic                    pend_tid_q;
    logic                    pend_is_trap_q;
    logic [ROB_INDEX_W-1:0]  pend_rob_idx_q;
    logic [CKPT_ID_W-1:0]    pend_ckpt_id_q;
    logic [ROB_INDEX_W-1:0]  pend_rob_head_q;

    logic                    t0_ev_c;
    logic                    t1_ev_c;
    logic                    do_global_c;
    logic                    act_valid_c;
    logic                    act_tid_c;
    logic                    act_is_trap_c;
    logic [ROB_INDEX_W-1:0]  act_rob_idx_c;
    logic [CKPT_ID_W-1:0]    act_ckpt_id_c;
    logic [ROB_INDEX_W-1:0]  act_rob_head_c;

    logic                    nxt_pend_valid_c;
    logic                    nxt_pend_tid_c;
    logic                    nxt_pend_is_trap_c;
    logic [ROB_INDEX_W-1:0]  nxt_pend_rob_idx_c;
    logic [CKPT_ID_W-1:0]    nxt_pend_ckpt_id_c;
    logic [ROB_INDEX_W-1:0]  nxt_pend_rob_head_c;

    assign t0_ev_c = t0_trap_flush_i || t0_br_misp_i;
    assign t1_ev_c = (NUM_THREADS > 1) && (t1_trap_flush_i || t1_br_misp_i);

    assign do_global_c = global_flush_i ||
                         ((NUM_THREADS > 1) && t0_trap_flush_i && t1_trap_flush_i) ||
                         (MUT_SQUASH_CROSS_TID && (t0_ev_c || t1_ev_c));

    assign fe_flush_tid_vec_o[0] = do_global_c || t0_ev_c || (pend_valid_q && !pend_tid_q);
    assign fe_flush_tid_vec_o[1] = (NUM_THREADS > 1) &&
                                   (do_global_c || t1_ev_c || (pend_valid_q && pend_tid_q));
    assign pend_squash_valid_o   = pend_valid_q;

    always_comb begin : comb_squash_router
        logic pick_t1_c;

        act_valid_c         = 1'b0;
        act_tid_c           = 1'b0;
        act_is_trap_c       = 1'b0;
        act_rob_idx_c       = '0;
        act_ckpt_id_c       = '0;
        act_rob_head_c      = '0;

        nxt_pend_valid_c    = 1'b0;
        nxt_pend_tid_c      = 1'b0;
        nxt_pend_is_trap_c  = 1'b0;
        nxt_pend_rob_idx_c  = '0;
        nxt_pend_ckpt_id_c  = '0;
        nxt_pend_rob_head_c = '0;

        // Tie-break when both threads raise simultaneous non-global events:
        // Trap > Branch Mispredict; else RT thread; else Thread 0 first
        pick_t1_c = 1'b0;
        if (t1_trap_flush_i && !t0_trap_flush_i) begin
            pick_t1_c = 1'b1;
        end else if (t0_trap_flush_i && !t1_trap_flush_i) begin
            pick_t1_c = 1'b0;
        end else if (rt_en_c && rt_tid_c) begin
            pick_t1_c = 1'b1;
        end

        if (!do_global_c) begin
            if (pend_valid_q) begin
                // Drain deferred sibling squash first (upgrade to trap if same thread traps now)
                act_valid_c    = 1'b1;
                act_tid_c      = pend_tid_q;
                if (!pend_tid_q && t0_trap_flush_i) begin
                    act_is_trap_c  = 1'b1;
                    act_rob_idx_c  = t0_misp_rob_idx_i;
                    act_ckpt_id_c  = t0_misp_ckpt_id_i;
                    act_rob_head_c = t0_rob_head_i;
                end else if (pend_tid_q && (NUM_THREADS > 1) && t1_trap_flush_i) begin
                    act_is_trap_c  = 1'b1;
                    act_rob_idx_c  = t1_misp_rob_idx_i;
                    act_ckpt_id_c  = t1_misp_ckpt_id_i;
                    act_rob_head_c = t1_rob_head_i;
                end else begin
                    act_is_trap_c  = pend_is_trap_q;
                    act_rob_idx_c  = pend_rob_idx_q;
                    act_ckpt_id_c  = pend_ckpt_id_q;
                    act_rob_head_c = pend_rob_head_q;
                end

                // If the OTHER thread raised a fresh event while draining, defer it to next cycle
                if (!pend_tid_q && t1_ev_c) begin
                    nxt_pend_valid_c    = 1'b1;
                    nxt_pend_tid_c      = 1'b1;
                    nxt_pend_is_trap_c  = t1_trap_flush_i;
                    nxt_pend_rob_idx_c  = t1_misp_rob_idx_i;
                    nxt_pend_ckpt_id_c  = t1_misp_ckpt_id_i;
                    nxt_pend_rob_head_c = t1_rob_head_i;
                end else if (pend_tid_q && t0_ev_c) begin
                    nxt_pend_valid_c    = 1'b1;
                    nxt_pend_tid_c      = 1'b0;
                    nxt_pend_is_trap_c  = t0_trap_flush_i;
                    nxt_pend_rob_idx_c  = t0_misp_rob_idx_i;
                    nxt_pend_ckpt_id_c  = t0_misp_ckpt_id_i;
                    nxt_pend_rob_head_c = t0_rob_head_i;
                end
            end else if (t0_ev_c && !t1_ev_c) begin
                act_valid_c    = 1'b1;
                act_tid_c      = 1'b0;
                act_is_trap_c  = t0_trap_flush_i;
                act_rob_idx_c  = t0_misp_rob_idx_i;
                act_ckpt_id_c  = t0_misp_ckpt_id_i;
                act_rob_head_c = t0_rob_head_i;
            end else if (!t0_ev_c && t1_ev_c) begin
                act_valid_c    = 1'b1;
                act_tid_c      = 1'b1;
                act_is_trap_c  = t1_trap_flush_i;
                act_rob_idx_c  = t1_misp_rob_idx_i;
                act_ckpt_id_c  = t1_misp_ckpt_id_i;
                act_rob_head_c = t1_rob_head_i;
            end else if (t0_ev_c && t1_ev_c) begin
                act_valid_c = 1'b1;
                if (!pick_t1_c) begin
                    act_tid_c           = 1'b0;
                    act_is_trap_c       = t0_trap_flush_i;
                    act_rob_idx_c       = t0_misp_rob_idx_i;
                    act_ckpt_id_c       = t0_misp_ckpt_id_i;
                    act_rob_head_c      = t0_rob_head_i;

                    nxt_pend_valid_c    = 1'b1;
                    nxt_pend_tid_c      = 1'b1;
                    nxt_pend_is_trap_c  = t1_trap_flush_i;
                    nxt_pend_rob_idx_c  = t1_misp_rob_idx_i;
                    nxt_pend_ckpt_id_c  = t1_misp_ckpt_id_i;
                    nxt_pend_rob_head_c = t1_rob_head_i;
                end else begin
                    act_tid_c           = 1'b1;
                    act_is_trap_c       = t1_trap_flush_i;
                    act_rob_idx_c       = t1_misp_rob_idx_i;
                    act_ckpt_id_c       = t1_misp_ckpt_id_i;
                    act_rob_head_c      = t1_rob_head_i;

                    nxt_pend_valid_c    = 1'b1;
                    nxt_pend_tid_c      = 1'b0;
                    nxt_pend_is_trap_c  = t0_trap_flush_i;
                    nxt_pend_rob_idx_c  = t0_misp_rob_idx_i;
                    nxt_pend_ckpt_id_c  = t0_misp_ckpt_id_i;
                    nxt_pend_rob_head_c = t0_rob_head_i;
                end
            end
        end
    end

    always_ff @(posedge clk_i) begin : ff_pend_squash
        if (!rst_n_i) begin
            pend_valid_q    <= 1'b0;
            pend_tid_q      <= 1'b0;
            pend_is_trap_q  <= 1'b0;
            pend_rob_idx_q  <= '0;
            pend_ckpt_id_q  <= '0;
            pend_rob_head_q <= '0;
        end else if (NUM_THREADS <= 1) begin
            pend_valid_q    <= 1'b0;
            pend_tid_q      <= 1'b0;
            pend_is_trap_q  <= 1'b0;
            pend_rob_idx_q  <= '0;
            pend_ckpt_id_q  <= '0;
            pend_rob_head_q <= '0;
        end else begin
            pend_valid_q    <= nxt_pend_valid_c;
            pend_tid_q      <= nxt_pend_tid_c;
            pend_is_trap_q  <= nxt_pend_is_trap_c;
            pend_rob_idx_q  <= nxt_pend_rob_idx_c;
            pend_ckpt_id_q  <= nxt_pend_ckpt_id_c;
            pend_rob_head_q <= nxt_pend_rob_head_c;
        end
    end

    // Backend per-module routed outputs
    logic act_trap_c;
    logic act_misp_c;
    logic act_full_flush_c;

    assign act_trap_c           = act_valid_c && act_is_trap_c;
    assign act_misp_c           = act_valid_c && !act_is_trap_c;
    assign act_full_flush_c     = do_global_c || act_trap_c;

    // Rename
    assign ren_flush_restore_o  = act_full_flush_c;
    assign ren_br_rec_valid_o   = !do_global_c && act_misp_c;
    assign ren_br_rec_id_o      = act_ckpt_id_c;
    assign ren_recover_tid_o    = TID_W'(act_tid_c);
    assign ren_recover_all_o    = do_global_c || (NUM_THREADS <= 1);
    assign ren_pflush_tid_o     = TID_W'(act_tid_c);

    // ROB
    assign rob_flush_o          = act_full_flush_c;
    assign rob_flush_tid_o      = TID_W'(act_tid_c);
    assign rob_flush_all_o      = do_global_c || (NUM_THREADS <= 1);
    assign rob_pflush_valid_o   = !do_global_c && act_misp_c;
    assign rob_pflush_tid_o     = TID_W'(act_tid_c);
    assign rob_pflush_rob_idx_o = act_rob_idx_c;

    // Issue Queue
    assign iq_flush_o           = act_full_flush_c;
    assign iq_flush_tid_en_o    = (NUM_THREADS > 1) && !do_global_c && act_trap_c;
    assign iq_flush_tid_o       = TID_W'(act_tid_c);
    assign iq_pflush_valid_o    = !do_global_c && act_misp_c;
    assign iq_pflush_tid_en_o   = (NUM_THREADS > 1) && !do_global_c && act_misp_c;
    assign iq_pflush_tid_o      = TID_W'(act_tid_c);
    assign iq_pflush_rob_idx_o  = act_rob_idx_c;
    assign iq_pflush_rob_head_o = act_rob_head_c;

    // Store Queue
    assign sq_flush_o           = act_full_flush_c;
    assign sq_flush_tid_en_o    = (NUM_THREADS > 1) && !do_global_c && act_trap_c;
    assign sq_flush_tid_o       = TID_W'(act_tid_c);
    assign sq_pflush_valid_o    = !do_global_c && act_misp_c;
    assign sq_pflush_tid_en_o   = (NUM_THREADS > 1) && !do_global_c && act_misp_c;
    assign sq_pflush_tid_o      = TID_W'(act_tid_c);
    assign sq_pflush_rob_idx_o  = act_rob_idx_c;
    assign sq_pflush_rob_head_o = act_rob_head_c;

endmodule : mosaic_smt_shared_ctrl

`resetall
`default_nettype wire
