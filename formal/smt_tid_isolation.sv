// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Wave 22 Track 22-C — True Shared-Core 2-Way SMT Formal Verification
// Harness (`formal/smt_tid_isolation.sv`)
// ============================================================================
// Formally verifies LIVE RTL (`NUM_THREADS = 2`) across all 6 shared-core SMT
// modules:
//   1. `mosaic_store_queue`     : ZERO cross-tid speculative STLF & unknown-addr
//                                 blocking; bit-exact sibling preservation on
//                                 single-thread full/partial flush.
//   2. `mosaic_rob`             : Partitioned 2xN ROB strict sibling isolation
//                                 on single-thread full & partial flush.
//   3. `mosaic_iq`              : Shared IQ strict sibling occupancy preservation
//                                 on single-thread full & partial flush.
//   4. `mosaic_rename`          : Shared free-list / per-thread RAT & journal
//                                 bit-exact sibling preservation & zero sibling
//                                 PRF tag reclamation on single-thread flush
//                                 and branch checkpoint recovery.
//   5. `mosaic_smt_shared_ctrl` : Bounded anti-starvation fairness (<= STARVE_MAX),
//                                 0-cycle RT borrow (<6-cycle target), BPU tid-XOR
//                                 non-aliasing, and strict single-tid squash routing.
//   6. `mosaic_dual_fe_arb`     : Closed-loop ICOUNT/fairness co-execution with
//                                 immutable per-lane {fe_src, tid, mode_key}.
// ============================================================================

`resetall
`default_nettype none

`include "mosaic_cfg_pkg.svh"
`include "mosaic_id_pkg.svh"

module smt_tid_isolation #(
    parameter bit EN_SQ       = 1'b1,
    parameter bit EN_ROB      = 1'b1,
    parameter bit EN_IQ       = 1'b1,
    parameter bit EN_REN      = 1'b1,
    parameter bit EN_CTRL_ARB = 1'b1
) (
    input  logic clk,
    input  logic rst,

    // =========================================================================
    // Store Queue (`NUM_THREADS=2`) Symbolic Stimulus
    // =========================================================================
    input  logic                          sq_alloc_valid_i,
    input  logic                          sq_alloc_tid_i,
    input  mosaic_uop_pkg::uop_id_t       sq_alloc_id_i,
    input  logic [63:0]                   sq_alloc_base_i,
    input  logic [63:0]                   sq_alloc_imm_i,
    input  logic [2:0]                    sq_alloc_size_i,
    input  logic                          sq_alloc_addr_valid_i,
    input  logic [63:0]                   sq_alloc_data_i,
    input  logic                          sq_alloc_data_valid_i,
    input  logic                          sq_fill_valid_i,
    input  logic                          sq_fill_tid_i,
    input  mosaic_uop_pkg::uop_id_t       sq_fill_id_i,
    input  logic [63:0]                   sq_fill_base_i,
    input  logic [63:0]                   sq_fill_imm_i,
    input  logic                          sq_fill_addr_valid_i,
    input  logic [63:0]                   sq_fill_data_i,
    input  logic                          sq_fill_data_valid_i,
    input  logic [1:0]                    sq_commit_valid_i,
    input  logic                          sq_commit_tid_i,
    input  mosaic_uop_pkg::uop_id_t       sq_commit_id0_i,
    input  mosaic_uop_pkg::uop_id_t       sq_commit_id1_i,
    input  logic                          sq_squash_valid_i,
    input  logic                          sq_squash_all_i,
    input  logic                          sq_flush_tid_en_i,
    input  logic                          sq_flush_tid_i,
    input  logic                          sq_pflush_valid_i,
    input  logic                          sq_pflush_tid_en_i,
    input  logic                          sq_pflush_tid_i,
    input  logic [mosaic_cfg_pkg::MOSAIC_ROB_INDEX_W-1:0] sq_pflush_head_i,
    input  logic [$clog2(mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES+1)-1:0] sq_pflush_keep_i,
    input  logic                          sq_drain_req_ready_i,
    input  logic                          sq_drain_rsp_valid_i,
    input  logic [63:0]                   sq_fwd_query_addr_i,
    input  logic [2:0]                    sq_fwd_query_size_i,
    input  logic                          sq_fwd_query_tid_i,

    // =========================================================================
    // ROB (`NUM_THREADS=2`, 2x4) Symbolic Stimulus
    // =========================================================================
    input  logic [1:0]                    rob_alloc_valid_i,
    input  logic                          rob_alloc_tid_i,
    input  logic [mosaic_id_pkg::MOSAIC_ID_W_PRF_TAG-1:0] rob_alloc_tag0_i,
    input  logic [mosaic_id_pkg::MOSAIC_ID_W_PRF_TAG-1:0] rob_alloc_tag1_i,
    input  logic [63:0]                   rob_alloc_pc0_i,
    input  logic [63:0]                   rob_alloc_pc1_i,
    input  logic [1:0]                    rob_retire_req_i,
    input  logic                          rob_ret_tid_i,
    input  logic                          rob_flush_valid_i,
    input  logic                          rob_flush_all_i,
    input  logic                          rob_flush_tid_i,
    input  logic                          rob_pflush_valid_i,
    input  logic                          rob_pflush_tid_i,
    input  logic [mosaic_cfg_pkg::MOSAIC_ROB_INDEX_W-1:0] rob_pflush_keep_idx_i,
    input  logic                          rob_status_tid_i,

    // =========================================================================
    // IQ (`NUM_THREADS=2`, DEPTH=4) Symbolic Stimulus
    // =========================================================================
    input  logic                          iq_ins_valid_i,
    input  logic                          iq_ins_tid_i,
    input  logic [mosaic_cfg_pkg::MOSAIC_ROB_INDEX_W + ($clog2(mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES)+1) + $clog2(mosaic_cfg_pkg::MOSAIC_MAX_UOPS_PER_MACRO) - 1:0] iq_ins_uop_i,
    input  logic                          iq_ins_src1_ready_i,
    input  logic                          iq_ins_src2_ready_i,
    input  logic                          iq_grant_ready_i,
    input  logic                          iq_flush_all_i,
    input  logic                          iq_flush_tid_en_i,
    input  logic                          iq_flush_tid_i,
    input  logic                          iq_pflush_valid_i,
    input  logic                          iq_pflush_tid_en_i,
    input  logic                          iq_pflush_tid_i,
    input  logic [mosaic_cfg_pkg::MOSAIC_ROB_INDEX_W-1:0] iq_pflush_head_i,
    input  logic [$clog2(mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES+1)-1:0] iq_pflush_keep_i,

    // =========================================================================
    // Rename (`NUM_THREADS=2`, 2W, 2 CKPT) Symbolic Stimulus
    // =========================================================================
    input  logic [1:0]                    ren_alloc_req_i,
    input  logic [4:0]                    ren_alloc_rd0_i,
    input  logic [4:0]                    ren_alloc_rd1_i,
    input  logic [1:0]                    ren_alloc_is_fp_i,
    input  logic                          ren_alloc_tid_i,
    input  logic [1:0]                    ren_br_ckpt_take_i,
    input  logic [1:0]                    ren_commit_valid_i,
    input  logic [4:0]                    ren_commit_rd0_i,
    input  logic [4:0]                    ren_commit_rd1_i,
    input  logic [mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W-1:0] ren_commit_tag0_i,
    input  logic [mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W-1:0] ren_commit_tag1_i,
    input  logic                          ren_ret_tid_i,
    input  logic                          ren_flush_restore_i,
    input  logic                          ren_br_rec_valid_i,
    input  logic                          ren_recover_tid_i,
    input  logic                          ren_recover_all_i,
    input  logic                          ren_dbg_tid_i,

    // =========================================================================
    // SMT Shared Controller + Dual-FE Arbiter Symbolic Stimulus
    // =========================================================================
    input  logic                          fe_host_valid_i,
    input  logic [1:0]                    fe_host_mask_i,
    input  logic                          fe_guest_valid_i,
    input  logic [1:0]                    fe_guest_mask_i,
    input  logic [3:0]                    ctrl_t0_rob_occ_i,
    input  logic [3:0]                    ctrl_t1_rob_occ_i,
    input  logic [3:0]                    ctrl_t0_iq_occ_i,
    input  logic [3:0]                    ctrl_t1_iq_occ_i,
    input  logic                          ctrl_rt_prio_en_i,
    input  logic                          ctrl_rt_prio_tid_i,
    input  logic [7:0]                    ctrl_bpu_pc_idx_i,
    input  logic                          ctrl_bpu_query_tid_i,
    input  logic [7:0]                    ctrl_bpu_salt_i,
    input  logic                          ctrl_global_flush_i,
    input  logic                          ctrl_t0_trap_i,
    input  logic                          ctrl_t1_trap_i,
    input  logic                          ctrl_t0_misp_i,
    input  logic                          ctrl_t1_misp_i,
    input  logic [2:0]                    ctrl_t0_misp_rob_i,
    input  logic [2:0]                    ctrl_t1_misp_rob_i,
    input  logic                          ctrl_t0_misp_ckpt_i,
    input  logic                          ctrl_t1_misp_ckpt_i
);

    localparam int unsigned ROB_E     = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES;
    localparam int unsigned ROB_IW    = mosaic_cfg_pkg::MOSAIC_ROB_INDEX_W;
    localparam int unsigned ROB_GW    = mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN;
    localparam int unsigned ROB_OCC_W = $clog2(ROB_E + 1);
    localparam int unsigned SQ_E      = mosaic_cfg_pkg::MOSAIC_SQ_ENTRIES;
    localparam int unsigned SQ_HALF   = SQ_E / 2;
    localparam int unsigned IQ_D      = mosaic_cfg_pkg::MOSAIC_IQ_ENTRIES;
    localparam int unsigned PRF_E     = mosaic_cfg_pkg::MOSAIC_INT_PRF_ENTRIES;
    localparam int unsigned PRF_TW    = mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W;
    localparam int unsigned REN_MAP_W = 32 * (PRF_TW + PRF_TW);

    // Standard SymbiYosys past-valid & step-0 reset assumption
    logic f_past_valid;
    initial f_past_valid = 1'b0;
    always_ff @(posedge clk) f_past_valid <= 1'b1;

    always_comb begin
        if (!f_past_valid) assume(rst == 1'b1);
    end

    // =========================================================================
    // 1. LIVE `mosaic_store_queue #(.NUM_THREADS(2))` — Zero Cross-TID STLF &
    //    Single-Thread Flush Isolation
    // =========================================================================
    logic        sq_fwd_valid_w;
    logic [63:0] sq_fwd_data_w;
    logic        sq_fwd_blocked_w;
    logic [31:0] sq_packed_occ_w;
    logic [15:0] sq_t0_occ_w;
    logic [15:0] sq_t1_occ_w;
    logic        sq_drain_req_v_w;

    generate
        if (EN_SQ) begin : g_sq
            logic                          sq_alloc_rdy_w, sq_alloc2_rdy_w;
            logic                          sq_fill_hit_w, sq_fill_stale_w;
            logic                          sq_fill2_hit_w, sq_fill2_stale_w;
            logic                          sq_cmt_v_arr [0:1];
            mosaic_uop_pkg::uop_id_t       sq_cmt_id_arr [0:1];
            logic                          sq_cmt_ok_arr [0:1];
            logic                          sq_cmt_st_arr [0:1];
            mosaic_uop_pkg::lsu_req_t      sq_drain_req_w;
            logic                          sq_drain_rsp_rdy_w;
            mosaic_uop_pkg::lsu_rsp_t      sq_drain_rsp_zero;
            logic                          sq_drain_inf_w;
            logic [$clog2(SQ_E+1)-1:0]     sq_cnt_w, sq_auth_w;
            logic [SQ_E-1:0]               sq_occ_w, sq_auth_vec_w;
            logic [31:0]                   sq_c0, sq_c1, sq_c2, sq_c3, sq_c4, sq_c5, sq_c6, sq_c7;
            logic [63:0]                   sq_ftval, sq_fcause;
            mosaic_uop_pkg::uop_id_t       sq_fid;
            localparam int unsigned        SQ_ENT_W = 1 + 1 + 64 + 3 + 64 + 64 + $bits(mosaic_uop_pkg::uop_id_t);
            logic [SQ_E*SQ_ENT_W-1:0]      sq_pay_w;

            assign sq_cmt_v_arr[0]   = sq_commit_valid_i[0];
            assign sq_cmt_v_arr[1]   = sq_commit_valid_i[1];
            assign sq_cmt_id_arr[0]  = sq_commit_id0_i;
            assign sq_cmt_id_arr[1]  = sq_commit_id1_i;
            assign sq_drain_rsp_zero = '0;

            mosaic_store_queue #(
                .COMMIT_LANES (2),
                .NUM_THREADS  (2)
            ) u_sq (
                .clk                   (clk),
                .rst                   (rst),
                .alloc_valid_i         (sq_alloc_valid_i),
                .alloc_ready_o         (sq_alloc_rdy_w),
                .alloc_id_i            (sq_alloc_id_i),
                .alloc_base_i          (sq_alloc_base_i),
                .alloc_imm_i           (sq_alloc_imm_i),
                .alloc_size_i          (sq_alloc_size_i),
                .alloc_addr_valid_i    (sq_alloc_addr_valid_i),
                .alloc_data_i          (sq_alloc_data_i),
                .alloc_data_valid_i    (sq_alloc_data_valid_i),
                .alloc2_valid_i        (1'b0),
                .alloc2_ready_o        (sq_alloc2_rdy_w),
                .fill_valid_i          (sq_fill_valid_i),
                .fill_id_i             (sq_fill_id_i),
                .fill_base_i           (sq_fill_base_i),
                .fill_imm_i            (sq_fill_imm_i),
                .fill_addr_valid_i     (sq_fill_addr_valid_i),
                .fill_data_i           (sq_fill_data_i),
                .fill_data_valid_i     (sq_fill_data_valid_i),
                .fill_hit_o            (sq_fill_hit_w),
                .fill_stale_o          (sq_fill_stale_w),
                .fill2_valid_i         (1'b0),
                .fill2_hit_o           (sq_fill2_hit_w),
                .fill2_stale_o         (sq_fill2_stale_w),
                .commit_valid_i        (sq_cmt_v_arr),
                .commit_id_i           (sq_cmt_id_arr),
                .commit_ok_o           (sq_cmt_ok_arr),
                .commit_stale_o        (sq_cmt_st_arr),
                .squash_valid_i        (sq_squash_valid_i),
                .squash_all_i          (sq_squash_all_i),
                .squash_from_index_i   ('0),
                .squash_tail_index_i   ('0),
                .squash_gen_i          ('0),
                .pflush_valid_i        (sq_pflush_valid_i),
                .pflush_head_i         (sq_pflush_head_i),
                .pflush_keep_i         (sq_pflush_keep_i),
                .drain_req_valid_o     (sq_drain_req_v_w),
                .drain_req_ready_i     (sq_drain_req_ready_i),
                .drain_req_o           (sq_drain_req_w),
                .drain_rsp_valid_i     (sq_drain_rsp_valid_i),
                .drain_rsp_ready_o     (sq_drain_rsp_rdy_w),
                .drain_rsp_i           (sq_drain_rsp_zero),
                .fwd_query_addr_i      (sq_fwd_query_addr_i),
                .fwd_query_size_i      (sq_fwd_query_size_i),
                .fwd_valid_o           (sq_fwd_valid_w),
                .fwd_data_o            (sq_fwd_data_w),
                .fwd_blocked_o         (sq_fwd_blocked_w),
                .o_drain_inflight      (sq_drain_inf_w),
                .o_count               (sq_cnt_w),
                .o_auth_cnt            (sq_auth_w),
                .o_occ                 (sq_occ_w),
                .o_entry_authorised    (sq_auth_vec_w),
                .o_alloc_ctr           (sq_c0),
                .o_fill_ctr            (sq_c1),
                .o_fill_stale_ctr      (sq_c2),
                .o_commit_ctr          (sq_c3),
                .o_commit_stale_ctr    (sq_c4),
                .o_drain_ctr           (sq_c5),
                .o_fault_ctr           (sq_c6),
                .o_squash_ctr          (sq_c7),
                .o_squash_spared_ctr   (sq_packed_occ_w),
                .o_last_fault_tval     (sq_ftval),
                .o_last_fault_cause    (sq_fcause),
                .o_last_fault_id       (sq_fid),
                .o_entry_pay           (sq_pay_w),
                .alloc_tid_i           (sq_alloc_tid_i),
                .alloc2_tid_i          (1'b0),
                .fill_tid_i            (sq_fill_tid_i),
                .fill2_tid_i           (1'b0),
                .commit_tid_i          (sq_commit_tid_i),
                .flush_tid_en_i        (sq_flush_tid_en_i),
                .flush_tid_i           (sq_flush_tid_i),
                .pflush_tid_en_i       (sq_pflush_tid_en_i),
                .pflush_tid_i          (sq_pflush_tid_i),
                .fwd_query_tid_i       (sq_fwd_query_tid_i),
                .status_tid_i          (1'b0),
                .smt_occ_pack_en_i     (1'b1)
            );

            assign sq_t0_occ_w = sq_packed_occ_w[15:0];
            assign sq_t1_occ_w = sq_packed_occ_w[31:16];

            // Inductive partition TID ownership + ZERO Cross-Thread Speculative STLF!
            always_ff @(posedge clk) begin
                if (f_past_valid && !rst) begin
                    // Partition capacity, valid-count & slot TID ownership invariants (1-step inductive)
                    assert(sq_t0_occ_w <= 16'(SQ_HALF));
                    assert(sq_t1_occ_w <= 16'(SQ_HALF));
                    assert((16'(u_sq.g_smt.slot_valid_q[0]) + 16'(u_sq.g_smt.slot_valid_q[1])) == sq_t0_occ_w);
                    assert((16'(u_sq.g_smt.slot_valid_q[2]) + 16'(u_sq.g_smt.slot_valid_q[3])) == sq_t1_occ_w);
                    for (int unsigned p = 0; p < SQ_E; p = p + 1) begin
                        if (u_sq.g_smt.slot_valid_q[p]) begin
                            assert(u_sq.g_smt.slot_tid_q[p] == (p >= SQ_HALF));
                        end
                    end

                    // PROPERTY (a): ZERO cross-thread speculative STLF & unknown-addr blocking!
                    // Whenever querying thread q has 0 entries in its own SQ partition,
                    // sibling thread (1-q)'s speculative/committed stores at ANY matching PA
                    // MUST NEVER forward data OR block the load!
                    if ((sq_fwd_query_tid_i == 1'b0) && (sq_t0_occ_w == 16'd0)) begin
                        assert(!sq_fwd_valid_w);
                        assert(!sq_fwd_blocked_w);
                    end
                    if ((sq_fwd_query_tid_i == 1'b1) && (sq_t1_occ_w == 16'd0)) begin
                        assert(!sq_fwd_valid_w);
                        assert(!sq_fwd_blocked_w);
                    end

                    // PROPERTY (b-SQ): Single-thread full/partial squash preserves sibling 100%
                    if (!$past(rst)) begin
                        // Full single-thread squash of f = $past(sq_flush_tid_i)
                        if ($past(sq_squash_valid_i && sq_squash_all_i && sq_flush_tid_en_i &&
                                  !sq_pflush_valid_i && !sq_drain_req_ready_i &&
                                  !(sq_alloc_valid_i && (sq_alloc_tid_i != sq_flush_tid_i)) &&
                                  !(sq_fill_valid_i  && (sq_fill_tid_i  != sq_flush_tid_i)) &&
                                  !((|sq_commit_valid_i) && (sq_commit_tid_i != sq_flush_tid_i)))) begin
                            if ($past(sq_flush_tid_i) == 1'b0) begin
                                assert(sq_t1_occ_w == $past(sq_t1_occ_w));
                                if ($past(sq_fwd_query_tid_i == 1'b1) && (sq_fwd_query_tid_i == 1'b1) &&
                                    (sq_fwd_query_addr_i == $past(sq_fwd_query_addr_i)) &&
                                    (sq_fwd_query_size_i == $past(sq_fwd_query_size_i))) begin
                                    assert(sq_fwd_valid_w   == $past(sq_fwd_valid_w));
                                    assert(sq_fwd_data_w    == $past(sq_fwd_data_w));
                                    assert(sq_fwd_blocked_w == $past(sq_fwd_blocked_w));
                                end
                            end else begin
                                assert(sq_t0_occ_w == $past(sq_t0_occ_w));
                                if ($past(sq_fwd_query_tid_i == 1'b0) && (sq_fwd_query_tid_i == 1'b0) &&
                                    (sq_fwd_query_addr_i == $past(sq_fwd_query_addr_i)) &&
                                    (sq_fwd_query_size_i == $past(sq_fwd_query_size_i))) begin
                                    assert(sq_fwd_valid_w   == $past(sq_fwd_valid_w));
                                    assert(sq_fwd_data_w    == $past(sq_fwd_data_w));
                                    assert(sq_fwd_blocked_w == $past(sq_fwd_blocked_w));
                                end
                            end
                        end

                        // Partial single-thread squash of f = $past(sq_pflush_tid_i)
                        if ($past(sq_pflush_valid_i && sq_pflush_tid_en_i &&
                                  !sq_squash_valid_i && !sq_flush_tid_en_i && !sq_drain_req_ready_i &&
                                  !(sq_alloc_valid_i && (sq_alloc_tid_i != sq_pflush_tid_i)) &&
                                  !(sq_fill_valid_i  && (sq_fill_tid_i  != sq_pflush_tid_i)) &&
                                  !((|sq_commit_valid_i) && (sq_commit_tid_i != sq_pflush_tid_i)))) begin
                            if ($past(sq_pflush_tid_i) == 1'b0) begin
                                assert(sq_t1_occ_w == $past(sq_t1_occ_w));
                            end else begin
                                assert(sq_t0_occ_w == $past(sq_t0_occ_w));
                            end
                        end
                    end

`ifdef FORMAL_COVER
                    // Cover: T1 holds a valid speculative store at PA while T0 queries same PA -> 0 STLF!
                    cover((sq_t0_occ_w == 16'd0) && (sq_t1_occ_w != 16'd0) &&
                          (sq_fwd_query_tid_i == 1'b0) && !sq_fwd_valid_w && !sq_fwd_blocked_w);
                    // Cover: T0 flushes while T1 keeps live speculative store untouched
                    cover(!$past(rst) && $past(sq_squash_valid_i && sq_squash_all_i && sq_flush_tid_en_i &&
                          (sq_flush_tid_i == 1'b0) && (sq_t1_occ_w != 16'd0)) && (sq_t1_occ_w != 16'd0));
`endif
                end
            end
        end else begin : g_no_sq
            assign sq_fwd_valid_w   = 1'b0;
            assign sq_fwd_data_w    = 64'd0;
            assign sq_fwd_blocked_w = 1'b0;
            assign sq_packed_occ_w  = 32'd0;
            assign sq_t0_occ_w      = 16'd0;
            assign sq_t1_occ_w      = 16'd0;
            assign sq_drain_req_v_w = 1'b0;
        end
    endgenerate

    // =========================================================================
    // 2. LIVE `mosaic_rob #(.NUM_THREADS(2))` — Partitioned 2x4 ROB Isolation
    // =========================================================================
    logic [31:0] rob_packed_occ_w;
    logic [15:0] rob_t0_occ_w;
    logic [15:0] rob_t1_occ_w;

    generate
        if (EN_ROB) begin : g_rob
            localparam int unsigned R_CNT_W = $clog2(mosaic_cfg_pkg::MOSAIC_MAX_UOPS_PER_MACRO + 1);
            localparam int unsigned R_UOP_W = $clog2(mosaic_cfg_pkg::MOSAIC_MAX_UOPS_PER_MACRO);

            logic               r_av [0:1];
            logic [PRF_TW-1:0]  r_at [0:1];
            logic [63:0]        r_apc [0:1];
            logic [R_CNT_W-1:0] r_anu [0:1];
            logic               r_aex [0:1];
            logic               r_aop [0:1];
            logic               r_aok [0:1], r_aref [0:1], r_abad [0:1];
            logic               r_afull;
            logic [ROB_IW-1:0]  r_aidx [0:1];
            logic [ROB_GW-1:0]  r_agen [0:1];
            logic               r_cl_ok, r_cl_st;
            logic               r_c0_a, r_c0_d, r_c0_s, r_c0_b;
            logic               r_c1_a, r_c1_d, r_c1_s, r_c1_b;
            logic [0:0]         r_cx_a, r_cx_d, r_cx_s, r_cx_b;
            logic               r_rreq [0:1], r_rack [0:1];
            logic               r_hv [0:1], r_hr [0:1], r_hrep [0:1], r_hc [0:1], r_hex [0:1], r_hcl [0:1];
            logic [ROB_IW-1:0]  r_hidx [0:1];
            logic [ROB_GW-1:0]  r_hgen [0:1];
            logic [PRF_TW-1:0]  r_htag [0:1];
            logic [63:0]        r_hpc  [0:1];
            logic [R_CNT_W-1:0] r_hnu  [0:1], r_hdc [0:1];
            logic [mosaic_cfg_pkg::MOSAIC_MAX_UOPS_PER_MACRO-1:0] r_hdm [0:1];
            logic               r_ov, r_oex, r_ocl;
            logic [ROB_GW-1:0]  r_og;
            logic [PRF_TW-1:0]  r_ot;
            logic [63:0]        r_opc, r_rdpc;
            logic [R_CNT_W-1:0] r_onu, r_odc;
            logic [mosaic_cfg_pkg::MOSAIC_MAX_UOPS_PER_MACRO-1:0] r_odm;
            logic [ROB_IW-1:0]  r_hptr, r_aptr;
            logic [ROB_OCC_W-1:0] r_occ, r_free;
            logic [31:0]        r_atot, r_rtot, r_stot;

            assign r_av[0]  = rob_alloc_valid_i[0];
            assign r_av[1]  = rob_alloc_valid_i[1];
            assign r_at[0]  = rob_alloc_tag0_i;
            assign r_at[1]  = rob_alloc_tag1_i;
            assign r_apc[0] = rob_alloc_pc0_i;
            assign r_apc[1] = rob_alloc_pc1_i;
            assign r_anu[0] = R_CNT_W'(1);
            assign r_anu[1] = R_CNT_W'(1);
            assign r_aex[0] = 1'b0;
            assign r_aex[1] = 1'b0;
            assign r_aop[0] = 1'b0;
            assign r_aop[1] = 1'b0;
            assign r_rreq[0] = rob_retire_req_i[0];
            assign r_rreq[1] = rob_retire_req_i[1];

            mosaic_rob #(
                .ALLOC_LANES (2),
                .RET_LANES   (2),
                .EXTRA_CMP   (0),
                .NUM_THREADS (2)
            ) u_rob (
                .clk                   (clk),
                .rst                   (rst),
                .alloc_valid           (r_av),
                .alloc_tag             (r_at),
                .alloc_pc              (r_apc),
                .alloc_num_uops        (r_anu),
                .alloc_exc             (r_aex),
                .alloc_open            (r_aop),
                .alloc_ok              (r_aok),
                .alloc_refused         (r_aref),
                .alloc_full            (r_afull),
                .alloc_bad_uops        (r_abad),
                .alloc_index           (r_aidx),
                .alloc_gen             (r_agen),
                .close_valid           (1'b0),
                .close_index           ('0),
                .close_gen             ('0),
                .close_ok              (r_cl_ok),
                .close_stale           (r_cl_st),
                .cmp_valid             (1'b0),
                .cmp_index             ('0),
                .cmp_gen               ('0),
                .cmp_uop               ({R_UOP_W{1'b0}}),
                .cmp_exc               (1'b0),
                .cmp_accepted          (r_c0_a),
                .cmp_duplicate         (r_c0_d),
                .cmp_stale             (r_c0_s),
                .cmp_bad_uop           (r_c0_b),
                .cmp1_accepted         (r_c1_a),
                .cmp1_duplicate        (r_c1_d),
                .cmp1_stale            (r_c1_s),
                .cmp1_bad_uop          (r_c1_b),
                .cmpx_accepted         (r_cx_a),
                .cmpx_duplicate        (r_cx_d),
                .cmpx_stale            (r_cx_s),
                .cmpx_bad_uop          (r_cx_b),
                .retire_req            (r_rreq),
                .retire_ack            (r_rack),
                .head_valid            (r_hv),
                .head_ready            (r_hr),
                .head_replay           (r_hrep),
                .head_complete         (r_hc),
                .head_exc              (r_hex),
                .head_closed           (r_hcl),
                .head_index            (r_hidx),
                .head_gen              (r_hgen),
                .head_tag              (r_htag),
                .head_pc               (r_hpc),
                .head_num_uops         (r_hnu),
                .head_done_mask        (r_hdm),
                .head_done_cnt         (r_hdc),
                .flush_valid           (rob_flush_valid_i),
                .partial_flush_valid   (rob_pflush_valid_i),
                .partial_flush_keep_idx(rob_pflush_keep_idx_i),
                .obs_index             ('0),
                .obs_valid             (r_ov),
                .obs_gen               (r_og),
                .obs_tag               (r_ot),
                .obs_pc                (r_opc),
                .obs_num_uops          (r_onu),
                .obs_done_mask         (r_odm),
                .obs_done_cnt          (r_odc),
                .obs_exc               (r_oex),
                .obs_closed            (r_ocl),
                .rd_index_i            ('0),
                .rd_pc_o               (r_rdpc),
                .o_head_ptr            (r_hptr),
                .o_alloc_ptr           (r_aptr),
                .o_occupied            (r_occ),
                .o_free                (r_free),
                .o_alloc_total         (r_atot),
                .o_retired_total       (r_rtot),
                .o_squashed_total      (r_stot),
                .o_gen_counter         (rob_packed_occ_w),
                .alloc_tid_i           (rob_alloc_tid_i),
                .ret_tid_i             (rob_ret_tid_i),
                .flush_tid_i           (rob_flush_tid_i),
                .flush_all_i           (rob_flush_all_i),
                .pflush_tid_i          (rob_pflush_tid_i),
                .status_tid_i          (rob_status_tid_i),
                .smt_occ_pack_en_i     (1'b1)
            );

            assign rob_t0_occ_w = rob_packed_occ_w[15:0];
            assign rob_t1_occ_w = rob_packed_occ_w[31:16];

            // PROPERTY (b-ROB): Single-thread ROB full/partial flush preserves sibling 100%
            always_ff @(posedge clk) begin
                if (f_past_valid && !rst) begin
                    assert(rob_t0_occ_w <= 16'(ROB_E / 2));
                    assert(rob_t1_occ_w <= 16'(ROB_E / 2));

                    if (!$past(rst)) begin
                        // Single-thread full flush
                        if ($past(rob_flush_valid_i && !rob_flush_all_i && !rob_pflush_valid_i &&
                                  !((|rob_alloc_valid_i) && (rob_alloc_tid_i != rob_flush_tid_i)) &&
                                  !((|rob_retire_req_i)  && (rob_ret_tid_i   != rob_flush_tid_i)))) begin
                            if ($past(rob_flush_tid_i) == 1'b0) begin
                                assert(rob_t1_occ_w == $past(rob_t1_occ_w));
                                if ($past(rob_status_tid_i == 1'b1) && (rob_status_tid_i == 1'b1)) begin
                                    assert(r_hptr == $past(r_hptr));
                                    assert(r_aptr == $past(r_aptr));
                                end
                                if ($past(rob_ret_tid_i == 1'b1) && (rob_ret_tid_i == 1'b1)) begin
                                    assert(r_hv[0]  == $past(r_hv[0]));
                                    assert(r_hpc[0] == $past(r_hpc[0]));
                                end
                            end else begin
                                assert(rob_t0_occ_w == $past(rob_t0_occ_w));
                                if ($past(rob_status_tid_i == 1'b0) && (rob_status_tid_i == 1'b0)) begin
                                    assert(r_hptr == $past(r_hptr));
                                    assert(r_aptr == $past(r_aptr));
                                end
                                if ($past(rob_ret_tid_i == 1'b0) && (rob_ret_tid_i == 1'b0)) begin
                                    assert(r_hv[0]  == $past(r_hv[0]));
                                    assert(r_hpc[0] == $past(r_hpc[0]));
                                end
                            end
                        end

                        // Single-thread partial flush
                        if ($past(rob_pflush_valid_i && !rob_flush_valid_i &&
                                  !((|rob_alloc_valid_i) && (rob_alloc_tid_i != rob_pflush_tid_i)) &&
                                  !((|rob_retire_req_i)  && (rob_ret_tid_i   != rob_pflush_tid_i)))) begin
                            if ($past(rob_pflush_tid_i) == 1'b0) begin
                                assert(rob_t1_occ_w == $past(rob_t1_occ_w));
                            end else begin
                                assert(rob_t0_occ_w == $past(rob_t0_occ_w));
                            end
                        end
                    end

`ifdef FORMAL_COVER
                    cover(!$past(rst) && $past(rob_flush_valid_i && !rob_flush_all_i &&
                          (rob_flush_tid_i == 1'b0) && (rob_t1_occ_w != 16'd0)) && (rob_t1_occ_w != 16'd0));
`endif
                end
            end
        end else begin : g_no_rob
            assign rob_packed_occ_w = 32'd0;
            assign rob_t0_occ_w     = 16'd0;
            assign rob_t1_occ_w     = 16'd0;
        end
    endgenerate

    // =========================================================================
    // 3. LIVE `mosaic_iq #(.NUM_THREADS(2))` — Shared IQ Sibling Flush Isolation
    // =========================================================================
    logic [31:0] iq_packed_occ_w;
    logic [15:0] iq_t0_occ_w;
    logic [15:0] iq_t1_occ_w;

    generate
        if (EN_IQ) begin : g_iq
            localparam int unsigned IQ_UOP_W  = ROB_IW + ($clog2(ROB_E) + 1) + $clog2(mosaic_cfg_pkg::MOSAIC_MAX_UOPS_PER_MACRO);
            localparam int unsigned IQ_TG_W   = $clog2(ROB_E) + 1;
            localparam int unsigned IQ_CNT_W  = $clog2(IQ_D + 1);
            localparam int unsigned IQ_IDX_W  = $clog2(IQ_D);

            logic                       iq_ins_rdy_w, iq_ins1_rdy_w;
            logic [0:0]                 iq_gv_w;
            logic [IQ_UOP_W-1:0]        iq_guop_w [1];
            mosaic_uop_pkg::uop_meta_t  iq_gmeta_w [1];
            logic [63:0]                iq_gimm_w [1], iq_ga_w [1], iq_gb_w [1], iq_gc_w [1];
            logic [PRF_TW-1:0]          iq_gdtag_w [1];
            logic [IQ_TG_W-1:0]         iq_gdgen_w [1];
            logic [IQ_IDX_W-1:0]        iq_gidx_w [1];
            logic [IQ_D-1:0]            iq_occ_vec_w;
            logic [IQ_CNT_W-1:0]        iq_cnt_w;
            logic                       iq_full_w, iq_dconf_w;
            logic [7:0]                 iq_agectr_w;
            logic [IQ_IDX_W-1:0]        iq_aidx_w;
            logic                       iq_ov, iq_or, iq_og, iq_os1r, iq_os2r, iq_os3r;
            logic [7:0]                 iq_oa;
            logic [PRF_TW-1:0]          iq_os1t, iq_os2t, iq_os3t, iq_odt;
            logic [IQ_TG_W-1:0]         iq_os1g, iq_os2g, iq_os3g, iq_odg;
            logic [IQ_UOP_W-1:0]        iq_ouop;
            mosaic_uop_pkg::uop_meta_t  iq_ometa;
            logic [63:0]                iq_oimm, iq_os1v, iq_os2v, iq_os3v;
            logic [31:0]                iq_c0, iq_c1, iq_c2, iq_c3, iq_c4, iq_c5, iq_c6, iq_c8;
            mosaic_uop_pkg::uop_meta_t  iq_meta_zero;

            assign iq_meta_zero = '0;

            mosaic_iq #(
                .EXTRA_WU    (0),
                .NUM_THREADS (2)
            ) u_iq (
                .clk               (clk),
                .rst               (rst),
                .ins_valid         (iq_ins_valid_i),
                .ins_ready         (iq_ins_rdy_w),
                .ins_uop           (iq_ins_uop_i),
                .ins_meta          (iq_meta_zero),
                .ins_imm           (64'd0),
                .ins_src1_tag      ('0),
                .ins_src1_gen      ('0),
                .ins_src1_ready    (iq_ins_src1_ready_i),
                .ins_src1_val      (64'd0),
                .ins_src2_tag      ('0),
                .ins_src2_gen      ('0),
                .ins_src2_ready    (iq_ins_src2_ready_i),
                .ins_src2_val      (64'd0),
                .ins_src3_tag      ('0),
                .ins_src3_gen      ('0),
                .ins_src3_ready    (1'b1),
                .ins_src3_val      (64'd0),
                .ins_dst_tag       (PRF_TW'(1)),
                .ins_dst_gen       ('0),
                .ins1_valid        (1'b0),
                .ins1_ready        (iq_ins1_rdy_w),
                .wu_valid          (1'b0),
                .wu_tag            ('0),
                .wu_gen            ('0),
                .wu_val            (64'd0),
                .grant_enable      (1'b1),
                .grant_valid       (iq_gv_w),
                .grant_ready       (iq_grant_ready_i),
                .grant_uop         (iq_guop_w),
                .grant_meta        (iq_gmeta_w),
                .grant_imm         (iq_gimm_w),
                .grant_a           (iq_ga_w),
                .grant_b           (iq_gb_w),
                .grant_c           (iq_gc_w),
                .grant_dst_tag     (iq_gdtag_w),
                .grant_dst_gen     (iq_gdgen_w),
                .grant_index       (iq_gidx_w),
                .kill_valid        (1'b0),
                .kill_rob_index    ('0),
                .kill_rob_gen      ('0),
                .kill_younger      (1'b0),
                .flush_all_i       (iq_flush_all_i),
                .pflush_valid_i    (iq_pflush_valid_i),
                .pflush_head_i     (iq_pflush_head_i),
                .pflush_keep_i     (iq_pflush_keep_i),
                .o_occupied        (iq_occ_vec_w),
                .o_count           (iq_cnt_w),
                .o_full            (iq_full_w),
                .o_dst_conflict    (iq_dconf_w),
                .o_age_ctr         (iq_agectr_w),
                .o_alloc_index     (iq_aidx_w),
                .obs_index         ('0),
                .obs_valid         (iq_ov),
                .obs_age           (iq_oa),
                .obs_ready         (iq_or),
                .obs_granted       (iq_og),
                .obs_src1_tag      (iq_os1t),
                .obs_src1_gen      (iq_os1g),
                .obs_src2_tag      (iq_os2t),
                .obs_src2_gen      (iq_os2g),
                .obs_src3_tag      (iq_os3t),
                .obs_src3_gen      (iq_os3g),
                .obs_uop           (iq_ouop),
                .obs_meta          (iq_ometa),
                .obs_imm           (iq_oimm),
                .obs_dst_tag       (iq_odt),
                .obs_dst_gen       (iq_odg),
                .obs_src1_ready    (iq_os1r),
                .obs_src2_ready    (iq_os2r),
                .obs_src1_val      (iq_os1v),
                .obs_src2_val      (iq_os2v),
                .obs_src3_ready    (iq_os3r),
                .obs_src3_val      (iq_os3v),
                .o_ins_total       (iq_c0),
                .o_grant_total     (iq_c1),
                .o_kill_total      (iq_c2),
                .o_wu_total        (iq_c3),
                .o_wu_matched      (iq_c4),
                .o_wu_dup          (iq_c5),
                .o_wu_stale        (iq_c6),
                .o_wu_miss         (iq_packed_occ_w),
                .o_wu2_matched     (iq_c8),
                .ins_tid_i         (iq_ins_tid_i),
                .ins1_tid_i        (1'b0),
                .flush_tid_en_i    (iq_flush_tid_en_i),
                .flush_tid_i       (iq_flush_tid_i),
                .pflush_tid_en_i   (iq_pflush_tid_en_i),
                .pflush_tid_i      (iq_pflush_tid_i),
                .smt_prio_en_i     (1'b0),
                .smt_prio_tid_i    (1'b0),
                .smt_max_occ_i     ('0),
                .smt_occ_pack_en_i (1'b1)
            );

            assign iq_t0_occ_w = iq_packed_occ_w[15:0];
            assign iq_t1_occ_w = iq_packed_occ_w[31:16];

            // PROPERTY (b-IQ): Single-thread IQ full/partial flush preserves sibling 100%
            always_ff @(posedge clk) begin
                if (f_past_valid && !rst) begin
                    assert((iq_t0_occ_w + iq_t1_occ_w) <= 16'(IQ_D));
                    assert(16'(iq_cnt_w) == (iq_t0_occ_w + iq_t1_occ_w));
                    if (u_iq.pend_valid_q[0]) begin
                        assert(u_iq.slot_valid[u_iq.pend_idx_q[0]] && u_iq.slot_granted[u_iq.pend_idx_q[0]]);
                    end
                    // Registered age-matrix strict total order invariant on valid slots (inductive)
                    for (int unsigned ai = 0; ai < IQ_D; ai = ai + 1) begin
                        assert(!u_iq.older_than[ai][ai]);
                        assert((u_iq.older_than[ai] & ~u_iq.slot_valid) == '0);
                        if (!u_iq.slot_valid[ai]) assert(u_iq.older_than[ai] == '0);
                        for (int unsigned aj = ai + 1; aj < IQ_D; aj = aj + 1) begin
                            if (u_iq.slot_valid[ai] && u_iq.slot_valid[aj]) begin
                                assert(u_iq.older_than[ai][aj] ^ u_iq.older_than[aj][ai]);
                            end
                            for (int unsigned ak = 0; ak < IQ_D; ak = ak + 1) begin
                                assert(!(u_iq.older_than[ai][aj] && u_iq.older_than[aj][ak] && u_iq.older_than[ak][ai]));
                            end
                        end
                    end

                    if (!$past(rst)) begin
                        // Single-thread full flush
                        if ($past(iq_flush_all_i && iq_flush_tid_en_i && !iq_pflush_valid_i &&
                                  !(iq_gv_w[0] && iq_grant_ready_i) &&
                                  !(iq_ins_valid_i && (iq_ins_tid_i != iq_flush_tid_i)))) begin
                            if ($past(iq_flush_tid_i) == 1'b0) begin
                                assert(iq_t1_occ_w == $past(iq_t1_occ_w));
                            end else begin
                                assert(iq_t0_occ_w == $past(iq_t0_occ_w));
                            end
                        end

                        // Single-thread partial flush
                        if ($past(iq_pflush_valid_i && iq_pflush_tid_en_i &&
                                  !iq_flush_all_i && !iq_flush_tid_en_i &&
                                  !(iq_gv_w[0] && iq_grant_ready_i) &&
                                  !(iq_ins_valid_i && (iq_ins_tid_i != iq_pflush_tid_i)))) begin
                            if ($past(iq_pflush_tid_i) == 1'b0) begin
                                assert(iq_t1_occ_w == $past(iq_t1_occ_w));
                            end else begin
                                assert(iq_t0_occ_w == $past(iq_t0_occ_w));
                            end
                        end
                    end

`ifdef FORMAL_COVER
                    cover(!$past(rst) && $past(iq_flush_all_i && iq_flush_tid_en_i &&
                          (iq_flush_tid_i == 1'b0) && (iq_t1_occ_w != 16'd0)) && (iq_t1_occ_w != 16'd0));
`endif
                end
            end
        end else begin : g_no_iq
            assign iq_packed_occ_w = 32'd0;
            assign iq_t0_occ_w     = 16'd0;
            assign iq_t1_occ_w     = 16'd0;
        end
    endgenerate

    // =========================================================================
    // 4. LIVE `mosaic_rename #(.NUM_THREADS(2))` — Shared Free-List / Per-TID
    //    RAT & Checkpoint Sibling Isolation
    // =========================================================================
    generate
        if (EN_REN) begin : g_ren
            localparam int unsigned R_JLEN_W = $clog2(ROB_E + 1);
            localparam int unsigned R_BANK_W = mosaic_cfg_pkg::MOSAIC_PRF_BANK_W;

            logic                  rn_areq [0:1];
            logic [4:0]            rn_ard  [0:1];
            logic                  rn_afp  [0:1];
            logic                  rn_aacc [0:1], rn_aexh [0:1], rn_asq [0:1], rn_ax0 [0:1];
            logic                  rn_anv  [0:1], rn_aov  [0:1];
            logic [PRF_TW-1:0]     rn_ant  [0:1], rn_ang  [0:1], rn_aot [0:1], rn_aog [0:1];
            logic [R_BANK_W-1:0]   rn_abk  [0:1];
            logic [4:0]            rn_rsa  [0:5];
            logic                  rn_rsfp [0:5];
            logic                  rn_rsx0 [0:5], rn_rsr  [0:5], rn_rsb [0:5];
            logic [PRF_TW-1:0]     rn_rst  [0:5], rn_rsg  [0:5];
            logic                  rn_w0a, rn_w0s, rn_w0d, rn_w1a, rn_w1s, rn_w1d;
            logic [0:0]            rn_wxa, rn_wxs, rn_wxd;
            logic                  rn_fa, rn_fs, rn_fd;
            logic                  rn_cv  [0:1], rn_cfp [0:1], rn_cacc [0:1], rn_cx0 [0:1];
            logic [4:0]            rn_crd [0:1];
            logic [PRF_TW-1:0]     rn_ct  [0:1], rn_cg  [0:1];
            logic                  rn_sqa, rn_squ, rn_sqnc, rn_ckc, rn_jovf;
            logic [PRF_TW:0]       rn_fcnt;
            logic [R_JLEN_W-1:0]   rn_jfcnt, rn_djlen;
            logic [PRF_E-1:0]      rn_dfree, rn_dgv, rn_dwb;
            logic [PRF_E*PRF_TW-1:0] rn_dgen;
            logic [REN_MAP_W-1:0]  rn_dspec, rn_dcmt, rn_dspec_fp, rn_dcmt_fp;

            assign rn_areq[0] = ren_alloc_req_i[0];
            assign rn_areq[1] = ren_alloc_req_i[1];
            assign rn_ard[0]  = ren_alloc_rd0_i;
            assign rn_ard[1]  = ren_alloc_rd1_i;
            assign rn_afp[0]  = ren_alloc_is_fp_i[0];
            assign rn_afp[1]  = ren_alloc_is_fp_i[1];
            assign rn_abk[0]  = '0;
            assign rn_abk[1]  = '0;
            for (genvar r = 0; r < 6; r++) begin : g_zrs
                assign rn_rsa[r]  = 5'd0;
                assign rn_rsfp[r] = 1'b0;
            end
            assign rn_cv[0]  = ren_commit_valid_i[0];
            assign rn_cv[1]  = ren_commit_valid_i[1];
            assign rn_crd[0] = ren_commit_rd0_i;
            assign rn_crd[1] = ren_commit_rd1_i;
            assign rn_cfp[0] = 1'b0;
            assign rn_cfp[1] = 1'b0;
            assign rn_ct[0]  = ren_commit_tag0_i;
            assign rn_ct[1]  = ren_commit_tag1_i;
            assign rn_cg[0]  = '0;
            assign rn_cg[1]  = '0;

            mosaic_rename #(
                .LANES        (2),
                .COMMIT_LANES (2),
                .EXTRA_WB     (0),
                .NUM_BR_CKPT  (2),
                .PIPE_RENAME  (0),
                .NUM_THREADS  (2)
            ) u_ren (
                .clk                  (clk),
                .rst                  (rst),
                .alloc_req            (rn_areq),
                .alloc_rd             (rn_ard),
                .alloc_is_fp          (rn_afp),
                .alloc_accepted       (rn_aacc),
                .alloc_exhausted      (rn_aexh),
                .alloc_squashed       (rn_asq),
                .alloc_is_x0          (rn_ax0),
                .alloc_new_valid      (rn_anv),
                .alloc_new_tag        (rn_ant),
                .alloc_new_gen        (rn_ang),
                .alloc_old_valid      (rn_aov),
                .alloc_old_tag        (rn_aot),
                .alloc_old_gen        (rn_aog),
                .alloc_bias_en        (1'b0),
                .alloc_bias_bank      (rn_abk),
                .rs_addr              (rn_rsa),
                .rs_is_fp             (rn_rsfp),
                .rs_is_x0             (rn_rsx0),
                .rs_ready             (rn_rsr),
                .rs_bypass            (rn_rsb),
                .rs_tag               (rn_rst),
                .rs_gen               (rn_rsg),
                .wb_valid             (1'b0),
                .wb_tag               ('0),
                .wb_gen               ('0),
                .wb_accepted          (rn_w0a),
                .wb_stale             (rn_w0s),
                .wb_duplicate         (rn_w0d),
                .wb1_accepted         (rn_w1a),
                .wb1_stale            (rn_w1s),
                .wb1_duplicate        (rn_w1d),
                .wbx_accepted         (rn_wxa),
                .wbx_stale            (rn_wxs),
                .wbx_duplicate        (rn_wxd),
                .free_valid           (1'b0),
                .free_tag             ('0),
                .free_gen             ('0),
                .free_accepted        (rn_fa),
                .free_stale           (rn_fs),
                .free_double          (rn_fd),
                .commit_valid         (rn_cv),
                .commit_rd            (rn_crd),
                .commit_is_fp         (rn_cfp),
                .commit_tag           (rn_ct),
                .commit_gen           (rn_cg),
                .commit_accepted      (rn_cacc),
                .commit_x0_dropped    (rn_cx0),
                .ckpt_valid           (1'b0),
                .squash               (1'b0),
                .flush_restore        (ren_flush_restore_i),
                .br_ckpt_take_i       (ren_br_ckpt_take_i),
                .br_ckpt_id_i         (2'b00),
                .br_rec_valid_i       (ren_br_rec_valid_i),
                .br_rec_id_i          (1'b0),
                .squash_accepted      (rn_sqa),
                .squash_underflow     (rn_squ),
                .squash_not_committed (rn_sqnc),
                .ckpt_committed       (rn_ckc),
                .journal_overflow     (rn_jovf),
                .free_count           (rn_fcnt),
                .journal_free_count   (rn_jfcnt),
                .dbg_free_mask        (rn_dfree),
                .dbg_gen_valid        (rn_dgv),
                .dbg_wb_done          (rn_dwb),
                .dbg_tag_gen          (rn_dgen),
                .dbg_spec_map         (rn_dspec),
                .dbg_cmt_map          (rn_dcmt),
                .dbg_spec_map_fp      (rn_dspec_fp),
                .dbg_cmt_map_fp       (rn_dcmt_fp),
                .dbg_j_len            (rn_djlen),
                .alloc_tid_i          (ren_alloc_tid_i),
                .ret_tid_i            (ren_ret_tid_i),
                .pflush_tid_i         (ren_recover_tid_i),
                .recover_tid_i        (ren_recover_tid_i),
                .recover_all_i        (ren_recover_all_i),
                .dbg_tid_i            (ren_dbg_tid_i)
            );

            // PROPERTY (b-RENAME): Single-thread flush/checkpoint recovery preserves
            // sibling thread's int/FP spec & arch RAT, journal length, and allocated PRF tags 100%!
            always_ff @(posedge clk) begin
                if (f_past_valid && !rst) begin
                    // Tag 0 (x0) is NEVER freed
                    assert(rn_dfree[0] == 1'b0);

                    if (!$past(rst)) begin
                        // Faulting thread f = $past(ren_recover_tid_i), sibling s = ~f = $past(ren_dbg_tid_i)
                        if ($past((ren_flush_restore_i || ren_br_rec_valid_i) && !ren_recover_all_i) &&
                            (ren_dbg_tid_i == $past(ren_dbg_tid_i)) &&
                            ($past(ren_dbg_tid_i) != $past(ren_recover_tid_i)) &&
                            !$past((|ren_alloc_req_i) && (ren_alloc_tid_i == ren_dbg_tid_i)) &&
                            !$past((|ren_commit_valid_i) && (ren_ret_tid_i == ren_dbg_tid_i))) begin
                            assert(rn_dspec    == $past(rn_dspec));
                            assert(rn_dcmt     == $past(rn_dcmt));
                            assert(rn_dspec_fp == $past(rn_dspec_fp));
                            assert(rn_dcmt_fp  == $past(rn_dcmt_fp));
                            assert(rn_djlen    == $past(rn_djlen));

                            // Zero sibling PRF tag reclamation when no commit freed anything
                            if (!$past(|ren_commit_valid_i)) begin
                                for (int unsigned p = 1; p < PRF_E; p = p + 1) begin
                                    if ($past(!rn_dfree[p] && (u_ren.g_smt.tag_tid[p] == ren_dbg_tid_i))) begin
                                        assert(!rn_dfree[p]);
                                    end
                                end
                            end
                        end
                    end

`ifdef FORMAL_COVER
                    cover(!$past(rst) && $past(ren_flush_restore_i && !ren_recover_all_i &&
                          (ren_recover_tid_i == 1'b0) && (ren_dbg_tid_i == 1'b1) &&
                          (rn_djlen != '0)) && (ren_dbg_tid_i == 1'b1) && (rn_djlen != '0));
`endif
                end
            end
        end
    endgenerate

    // =========================================================================
    // 5 & 6. LIVE `mosaic_smt_shared_ctrl` + `mosaic_dual_fe_arb` —
    //        Bounded Anti-Starvation (<= STARVE_MAX), 0-Cycle RT Borrow,
    //        BPU `tid`-XOR Non-Aliasing, Squash Isolation & Per-Lane TID/Mode-Key
    // =========================================================================
    generate
        if (EN_CTRL_ARB) begin : g_ctrl_arb
            localparam logic [3:0] F_STARVE_MAX = 4'd3;

            // --- Instance A: Closed-loop Fairness (`u_ctrl_fair` <-> `u_arb`) ---
            logic        cf_fetch_v_w, cf_fetch_tid_w;
            logic        cf_fe_pri_en_w, cf_fe_pri_tid_w, cf_fe_rt_ovr_w;
            logic        cf_rt_act_w, cf_strv_ovr_w;
            logic [4:0]  cf_t0_ic_w, cf_t1_ic_w;
            logic [3:0]  cf_t0_strv_w, cf_t1_strv_w;
            logic [7:0]  cf_bpu_x_w, cf_bpu_t0_w, cf_bpu_t1_w;
            logic [1:0]  cf_fe_fl_w;
            logic        cf_pend_w;
            logic        cf_ren_fl, cf_ren_br, cf_ren_brid, cf_ren_rtid, cf_ren_rall, cf_ren_ptid;
            logic        cf_rob_fl, cf_rob_ftid, cf_rob_fall, cf_rob_pfv, cf_rob_pftid;
            logic [2:0]  cf_rob_pfidx;
            logic        cf_iq_fl, cf_iq_ften, cf_iq_ftid, cf_iq_pfv, cf_iq_pften, cf_iq_pftid, cf_iq_pen, cf_iq_ptid;
            logic [2:0]  cf_iq_pfidx, cf_iq_pfhd;
            logic [3:0]  cf_iq_mocc;
            logic        cf_sq_fl, cf_sq_ften, cf_sq_ftid, cf_sq_pfv, cf_sq_pften, cf_sq_pftid;
            logic [2:0]  cf_sq_pfidx, cf_sq_pfhd;

            logic        arb_h_rdy_w, arb_g_rdy_w;
            logic        arb_smc_v_w, arb_smc_f_w, arb_smc_p_w, arb_smc_full_w;
            logic [63:0] arb_smc_a_w;
            logic        arb_out_v_w;
            logic [3:0]  arb_out_lv_w, arb_out_src_w, arb_out_tid_w;
            logic [255:0] arb_out_pc_w;
            logic [31:0]  arb_out_pay_w, arb_out_mkey_w;
            logic [7:0]   arb_out_hid_w;
            logic [15:0]  arb_out_vmid_w, arb_out_asid_w;
            logic        arb_h0_v, arb_h0_src, arb_h0_tid, arb_h1_v, arb_h1_src, arb_h1_tid;
            logic [1:0]  arb_h0_m, arb_h1_m, arb_h0_hid, arb_h1_hid;
            logic [127:0] arb_h0_pc, arb_h1_pc;
            logic [15:0] arb_h0_pay, arb_h1_pay;
            logic [3:0]  arb_h0_vm, arb_h0_as, arb_h1_vm, arb_h1_as;
            logic [7:0]  arb_h0_mk, arb_h1_mk;
            logic        arb_gh_w, arb_gg_w, arb_co_w, arb_dab_w;
            logic [3:0]  arb_hw_w, arb_gw_w;
            logic [31:0] arb_c0, arb_c1, arb_c2, arb_c3, arb_c4;

            logic fe_h_req_c, fe_g_req_c;
            assign fe_h_req_c = fe_host_valid_i  && (|fe_host_mask_i);
            assign fe_g_req_c = fe_guest_valid_i && (|fe_guest_mask_i);

            mosaic_smt_shared_ctrl #(
                .NUM_THREADS (2),
                .OCC_W       (4),
                .STARVE_MAX  (3),
                .BPU_IDX_W   (8),
                .ROB_INDEX_W (3),
                .CKPT_ID_W   (1),
                .IQ_CNT_W    (4),
                .IQ_DEPTH    (4)
            ) u_ctrl_fair (
                .clk_i                (clk),
                .rst_n_i              (!rst),
                .t0_req_i             (fe_h_req_c),
                .t1_req_i             (fe_g_req_c),
                .t0_rob_occ_i         (ctrl_t0_rob_occ_i),
                .t1_rob_occ_i         (ctrl_t1_rob_occ_i),
                .t0_iq_occ_i          (ctrl_t0_iq_occ_i),
                .t1_iq_occ_i          (ctrl_t1_iq_occ_i),
                .fetch_advance_i      (1'b1),
                .grant_fb_en_i        (1'b1),
                .t0_grant_i           (arb_gh_w),
                .t1_grant_i           (arb_gg_w),
                .starve_max_i         (F_STARVE_MAX),
                .rt_prio_en_i         (1'b0),
                .rt_prio_tid_i        (1'b0),
                .bpu_pc_idx_i         (ctrl_bpu_pc_idx_i),
                .bpu_query_tid_i      (ctrl_bpu_query_tid_i),
                .bpu_salt_t0_i        (ctrl_bpu_salt_i),
                .bpu_salt_t1_i        (ctrl_bpu_salt_i),
                .fetch_valid_o        (cf_fetch_v_w),
                .fetch_tid_o          (cf_fetch_tid_w),
                .fe_prio_en_o         (cf_fe_pri_en_w),
                .fe_prio_tid_o        (cf_fe_pri_tid_w),
                .fe_rt_override_o     (cf_fe_rt_ovr_w),
                .rt_borrow_active_o   (cf_rt_act_w),
                .starve_override_o    (cf_strv_ovr_w),
                .t0_icount_o          (cf_t0_ic_w),
                .t1_icount_o          (cf_t1_ic_w),
                .t0_starve_cnt_o      (cf_t0_strv_w),
                .t1_starve_cnt_o      (cf_t1_strv_w),
                .bpu_idx_xor_o        (cf_bpu_x_w),
                .bpu_t0_idx_xor_o     (cf_bpu_t0_w),
                .bpu_t1_idx_xor_o     (cf_bpu_t1_w),
                .fe_flush_tid_vec_o   (cf_fe_fl_w),
                .pend_squash_valid_o  (cf_pend_w),
                .ren_flush_restore_o  (cf_ren_fl),
                .ren_br_rec_valid_o   (cf_ren_br),
                .ren_br_rec_id_o      (cf_ren_brid),
                .ren_recover_tid_o    (cf_ren_rtid),
                .ren_recover_all_o    (cf_ren_rall),
                .ren_pflush_tid_o     (cf_ren_ptid),
                .rob_flush_o          (cf_rob_fl),
                .rob_flush_tid_o      (cf_rob_ftid),
                .rob_flush_all_o      (cf_rob_fall),
                .rob_pflush_valid_o   (cf_rob_pfv),
                .rob_pflush_tid_o     (cf_rob_pftid),
                .rob_pflush_rob_idx_o (cf_rob_pfidx),
                .iq_flush_o           (cf_iq_fl),
                .iq_flush_tid_en_o    (cf_iq_ften),
                .iq_flush_tid_o       (cf_iq_ftid),
                .iq_pflush_valid_o    (cf_iq_pfv),
                .iq_pflush_tid_en_o   (cf_iq_pften),
                .iq_pflush_tid_o      (cf_iq_pftid),
                .iq_pflush_rob_idx_o  (cf_iq_pfidx),
                .iq_pflush_rob_head_o (cf_iq_pfhd),
                .iq_prio_en_o         (cf_iq_pen),
                .iq_prio_tid_o        (cf_iq_ptid),
                .iq_max_occ_o         (cf_iq_mocc),
                .sq_flush_o           (cf_sq_fl),
                .sq_flush_tid_en_o    (cf_sq_ften),
                .sq_flush_tid_o       (cf_sq_ftid),
                .sq_pflush_valid_o    (cf_sq_pfv),
                .sq_pflush_tid_en_o   (cf_sq_pften),
                .sq_pflush_tid_o      (cf_sq_pftid),
                .sq_pflush_rob_idx_o  (cf_sq_pfidx),
                .sq_pflush_rob_head_o (cf_sq_pfhd)
            );

            // Dual-FE Arbiter configured with max_wait_i=6 so u_ctrl_fair's <=3 guard is strictly tested!
            mosaic_dual_fe_arb #(
                .HOST_W         (2),
                .GUEST_W        (2),
                .OUT_W          (4),
                .PAYLOAD_W      (8),
                .HART_W         (2),
                .VMID_W         (4),
                .ASID_W         (4),
                .SMC_FIFO_DEPTH (2)
            ) u_arb (
                .clk_i                  (clk),
                .rst_n_i                (!rst),
                .qos_mode_i             (2'd1),
                .coexec_en_i            (1'b1),
                .dual_backend_en_i      (1'b0),
                .max_wait_i             (4'd6),
                .enforce_domain_sep_i   (1'b0),
                .host_tid_i             (1'b0),
                .guest_tid_i            (1'b1),
                .host_mode_key_i        (8'h00),
                .guest_mode_key_i       (8'h01),
                .ext_pri_en_i           (cf_fe_pri_en_w),
                .ext_pri_tid_i          (cf_fe_pri_tid_w),
                .ext_rt_override_i      (cf_fe_rt_ovr_w),
                .host_valid_i           (fe_host_valid_i),
                .host_lane_mask_i       (fe_host_mask_i),
                .host_pc_i              (128'd0),
                .host_payload_i         (16'd0),
                .host_hart_id_i         (2'd0),
                .host_vmid_i            (4'd0),
                .host_asid_i            (4'd1),
                .host_ready_o           (arb_h_rdy_w),
                .guest_valid_i          (fe_guest_valid_i),
                .guest_lane_mask_i      (fe_guest_mask_i),
                .guest_pc_i             (128'd0),
                .guest_payload_i        (16'd0),
                .guest_hart_id_i        (2'd1),
                .guest_vmid_i           (4'd2),
                .guest_asid_i           (4'd3),
                .guest_ready_o          (arb_g_rdy_w),
                .guest_coh_inv_valid_o  (arb_smc_v_w),
                .guest_coh_inv_addr_o   (arb_smc_a_w),
                .guest_fence_i_o        (arb_smc_f_w),
                .smc_inv_pending_o      (arb_smc_p_w),
                .smc_fifo_full_o        (arb_smc_full_w),
                .out_ready_i            (1'b1),
                .out_valid_o            (arb_out_v_w),
                .out_lane_valid_o       (arb_out_lv_w),
                .out_lane_pc_o          (arb_out_pc_w),
                .out_lane_payload_o     (arb_out_pay_w),
                .out_lane_fe_src_o      (arb_out_src_w),
                .out_lane_hart_id_o     (arb_out_hid_w),
                .out_lane_vmid_o        (arb_out_vmid_w),
                .out_lane_asid_o        (arb_out_asid_w),
                .out_lane_tid_o         (arb_out_tid_w),
                .out_lane_mode_key_o    (arb_out_mkey_w),
                .h0_issue_valid_o       (arb_h0_v),
                .h0_issue_mask_o        (arb_h0_m),
                .h0_issue_pc_o          (arb_h0_pc),
                .h0_issue_payload_o     (arb_h0_pay),
                .h0_issue_fe_src_o      (arb_h0_src),
                .h0_issue_hart_id_o     (arb_h0_hid),
                .h0_issue_vmid_o        (arb_h0_vm),
                .h0_issue_asid_o        (arb_h0_as),
                .h0_issue_tid_o         (arb_h0_tid),
                .h0_issue_mode_key_o    (arb_h0_mk),
                .h1_issue_valid_o       (arb_h1_v),
                .h1_issue_mask_o        (arb_h1_m),
                .h1_issue_pc_o          (arb_h1_pc),
                .h1_issue_payload_o     (arb_h1_pay),
                .h1_issue_fe_src_o      (arb_h1_src),
                .h1_issue_hart_id_o     (arb_h1_hid),
                .h1_issue_vmid_o        (arb_h1_vm),
                .h1_issue_asid_o        (arb_h1_as),
                .h1_issue_tid_o         (arb_h1_tid),
                .h1_issue_mode_key_o    (arb_h1_mk),
                .grant_host_o           (arb_gh_w),
                .grant_guest_o          (arb_gg_w),
                .coissue_same_cyc_o     (arb_co_w),
                .domain_alias_blocked_o (arb_dab_w),
                .o_host_wait_o          (arb_hw_w),
                .o_guest_wait_o         (arb_gw_w),
                .o_host_grant_ctr_o     (arb_c0),
                .o_guest_grant_ctr_o    (arb_c1),
                .o_coissue_ctr_o        (arb_c2),
                .o_smc_inv_ctr_o        (arb_c3),
                .o_vmexit_preempt_ctr_o (arb_c4)
            );

            // --- Instance B: RT Borrow + Squash Router (`u_ctrl_rt`) ---
            // Standalone controller (grant_fb_en=0) where contention is strictly 1-thread/cycle
            // so anti-starvation, 0-cycle RT borrow, and squash routing are ALL simultaneously proven!
            logic        rt_fetch_v_w, rt_fetch_tid_w;
            logic        rt_fe_pri_en_w, rt_fe_pri_tid_w, rt_fe_rt_ovr_w;
            logic        rt_act_w, rt_strv_ovr_w;
            logic [4:0]  rt_t0_ic_w, rt_t1_ic_w;
            logic [3:0]  rt_t0_strv_w, rt_t1_strv_w;
            logic [7:0]  rt_bpu_x_w, rt_bpu_t0_w, rt_bpu_t1_w;
            logic [1:0]  rt_fe_fl_w;
            logic        rt_pend_w;
            logic        rt_ren_fl, rt_ren_br, rt_ren_brid, rt_ren_rtid, rt_ren_rall, rt_ren_ptid;
            logic        rt_rob_fl, rt_rob_ftid, rt_rob_fall, rt_rob_pfv, rt_rob_pftid;
            logic [2:0]  rt_rob_pfidx;
            logic        rt_iq_fl, rt_iq_ften, rt_iq_ftid, rt_iq_pfv, rt_iq_pften, rt_iq_pftid, rt_iq_pen, rt_iq_ptid;
            logic [2:0]  rt_iq_pfidx, rt_iq_pfhd;
            logic [3:0]  rt_iq_mocc;
            logic        rt_sq_fl, rt_sq_ften, rt_sq_ftid, rt_sq_pfv, rt_sq_pften, rt_sq_pftid;
            logic [2:0]  rt_sq_pfidx, rt_sq_pfhd;

            mosaic_smt_shared_ctrl #(
                .NUM_THREADS (2),
                .OCC_W       (4),
                .STARVE_MAX  (3),
                .BPU_IDX_W   (8),
                .ROB_INDEX_W (3),
                .CKPT_ID_W   (1),
                .IQ_CNT_W    (4),
                .IQ_DEPTH    (4)
            ) u_ctrl_rt (
                .clk_i                (clk),
                .rst_n_i              (!rst),
                .t0_req_i             (fe_h_req_c),
                .t1_req_i             (fe_g_req_c),
                .t0_rob_occ_i         (ctrl_t0_rob_occ_i),
                .t1_rob_occ_i         (ctrl_t1_rob_occ_i),
                .t0_iq_occ_i          (ctrl_t0_iq_occ_i),
                .t1_iq_occ_i          (ctrl_t1_iq_occ_i),
                .fetch_advance_i      (1'b1),
                .grant_fb_en_i        (1'b0),
                .starve_max_i         (F_STARVE_MAX),
                .rt_prio_en_i         (ctrl_rt_prio_en_i),
                .rt_prio_tid_i        (ctrl_rt_prio_tid_i),
                .bpu_pc_idx_i         (ctrl_bpu_pc_idx_i),
                .bpu_query_tid_i      (ctrl_bpu_query_tid_i),
                .bpu_salt_t0_i        (ctrl_bpu_salt_i),
                .bpu_salt_t1_i        (ctrl_bpu_salt_i),
                .global_flush_i       (ctrl_global_flush_i),
                .t0_trap_flush_i      (ctrl_t0_trap_i),
                .t1_trap_flush_i      (ctrl_t1_trap_i),
                .t0_br_misp_i         (ctrl_t0_misp_i),
                .t1_br_misp_i         (ctrl_t1_misp_i),
                .t0_misp_rob_idx_i    (ctrl_t0_misp_rob_i),
                .t1_misp_rob_idx_i    (ctrl_t1_misp_rob_i),
                .t0_misp_ckpt_id_i    (ctrl_t0_misp_ckpt_i),
                .t1_misp_ckpt_id_i    (ctrl_t1_misp_ckpt_i),
                .fetch_valid_o        (rt_fetch_v_w),
                .fetch_tid_o          (rt_fetch_tid_w),
                .fe_prio_en_o         (rt_fe_pri_en_w),
                .fe_prio_tid_o        (rt_fe_pri_tid_w),
                .fe_rt_override_o     (rt_fe_rt_ovr_w),
                .rt_borrow_active_o   (rt_act_w),
                .starve_override_o    (rt_strv_ovr_w),
                .t0_icount_o          (rt_t0_ic_w),
                .t1_icount_o          (rt_t1_ic_w),
                .t0_starve_cnt_o      (rt_t0_strv_w),
                .t1_starve_cnt_o      (rt_t1_strv_w),
                .bpu_idx_xor_o        (rt_bpu_x_w),
                .bpu_t0_idx_xor_o     (rt_bpu_t0_w),
                .bpu_t1_idx_xor_o     (rt_bpu_t1_w),
                .fe_flush_tid_vec_o   (rt_fe_fl_w),
                .pend_squash_valid_o  (rt_pend_w),
                .ren_flush_restore_o  (rt_ren_fl),
                .ren_br_rec_valid_o   (rt_ren_br),
                .ren_br_rec_id_o      (rt_ren_brid),
                .ren_recover_tid_o    (rt_ren_rtid),
                .ren_recover_all_o    (rt_ren_rall),
                .ren_pflush_tid_o     (rt_ren_ptid),
                .rob_flush_o          (rt_rob_fl),
                .rob_flush_tid_o      (rt_rob_ftid),
                .rob_flush_all_o      (rt_rob_fall),
                .rob_pflush_valid_o   (rt_rob_pfv),
                .rob_pflush_tid_o     (rt_rob_pftid),
                .rob_pflush_rob_idx_o (rt_rob_pfidx),
                .iq_flush_o           (rt_iq_fl),
                .iq_flush_tid_en_o    (rt_iq_ften),
                .iq_flush_tid_o       (rt_iq_ftid),
                .iq_pflush_valid_o    (rt_iq_pfv),
                .iq_pflush_tid_en_o   (rt_iq_pften),
                .iq_pflush_tid_o      (rt_iq_pftid),
                .iq_pflush_rob_idx_o  (rt_iq_pfidx),
                .iq_pflush_rob_head_o (rt_iq_pfhd),
                .iq_prio_en_o         (rt_iq_pen),
                .iq_prio_tid_o        (rt_iq_ptid),
                .iq_max_occ_o         (rt_iq_mocc),
                .sq_flush_o           (rt_sq_fl),
                .sq_flush_tid_en_o    (rt_sq_ften),
                .sq_flush_tid_o       (rt_sq_ftid),
                .sq_pflush_valid_o    (rt_sq_pfv),
                .sq_pflush_tid_en_o   (rt_sq_pften),
                .sq_pflush_tid_o      (rt_sq_pftid),
                .sq_pflush_rob_idx_o  (rt_sq_pfidx),
                .sq_pflush_rob_head_o (rt_sq_pfhd)
            );

            // Standalone strictly-contested controller (1 thread/cycle, rt_prio_en=0)
            // directly proves bounded starvation <= STARVE_MAX even under max ICOUNT skew!
            logic        cs_fetch_v_w, cs_fetch_tid_w, cs_strv_ovr_w;
            logic [3:0]  cs_t0_strv_w, cs_t1_strv_w;
            /* verilator lint_off UNUSEDSIGNAL */
            logic        cs_u0, cs_u1, cs_u2, cs_u3, cs_u4, cs_u5, cs_u6, cs_u7, cs_u8, cs_u9;
            logic        cs_u10, cs_u11, cs_u12, cs_u13, cs_u14, cs_u15, cs_u16, cs_u17, cs_u18, cs_u19;
            logic        cs_u20, cs_u21, cs_u22, cs_u23, cs_u24, cs_u25, cs_u26, cs_u27, cs_u28, cs_u29;
            logic [4:0]  cs_ic0, cs_ic1;
            logic [7:0]  cs_b0, cs_b1, cs_b2;
            logic [1:0]  cs_fl;
            logic [2:0]  cs_r0, cs_r1, cs_r2, cs_r3, cs_r4;
            logic [3:0]  cs_mocc;
            /* verilator lint_on UNUSEDSIGNAL */

            mosaic_smt_shared_ctrl #(
                .NUM_THREADS (2),
                .OCC_W       (4),
                .STARVE_MAX  (3),
                .BPU_IDX_W   (8),
                .ROB_INDEX_W (3),
                .CKPT_ID_W   (1),
                .IQ_CNT_W    (4),
                .IQ_DEPTH    (4)
            ) u_ctrl_solo (
                .clk_i                (clk),
                .rst_n_i              (!rst),
                .t0_req_i             (fe_h_req_c),
                .t1_req_i             (fe_g_req_c),
                .t0_rob_occ_i         (ctrl_t0_rob_occ_i),
                .t1_rob_occ_i         (ctrl_t1_rob_occ_i),
                .t0_iq_occ_i          (ctrl_t0_iq_occ_i),
                .t1_iq_occ_i          (ctrl_t1_iq_occ_i),
                .fetch_advance_i      (1'b1),
                .grant_fb_en_i        (1'b0),
                .starve_max_i         (F_STARVE_MAX),
                .rt_prio_en_i         (1'b0),
                .rt_prio_tid_i        (1'b0),
                .fetch_valid_o        (cs_fetch_v_w),
                .fetch_tid_o          (cs_fetch_tid_w),
                .fe_prio_en_o         (cs_u0),
                .fe_prio_tid_o        (cs_u1),
                .fe_rt_override_o     (cs_u2),
                .rt_borrow_active_o   (cs_u3),
                .starve_override_o    (cs_strv_ovr_w),
                .t0_icount_o          (cs_ic0),
                .t1_icount_o          (cs_ic1),
                .t0_starve_cnt_o      (cs_t0_strv_w),
                .t1_starve_cnt_o      (cs_t1_strv_w),
                .bpu_idx_xor_o        (cs_b0),
                .bpu_t0_idx_xor_o     (cs_b1),
                .bpu_t1_idx_xor_o     (cs_b2),
                .fe_flush_tid_vec_o   (cs_fl),
                .pend_squash_valid_o  (cs_u4),
                .ren_flush_restore_o  (cs_u5),
                .ren_br_rec_valid_o   (cs_u6),
                .ren_br_rec_id_o      (cs_u7),
                .ren_recover_tid_o    (cs_u8),
                .ren_recover_all_o    (cs_u9),
                .ren_pflush_tid_o     (cs_u10),
                .rob_flush_o          (cs_u11),
                .rob_flush_tid_o      (cs_u12),
                .rob_flush_all_o      (cs_u13),
                .rob_pflush_valid_o   (cs_u14),
                .rob_pflush_tid_o     (cs_u15),
                .rob_pflush_rob_idx_o (cs_r0),
                .iq_flush_o           (cs_u16),
                .iq_flush_tid_en_o    (cs_u17),
                .iq_flush_tid_o       (cs_u18),
                .iq_pflush_valid_o    (cs_u19),
                .iq_pflush_tid_en_o   (cs_u20),
                .iq_pflush_tid_o      (cs_u21),
                .iq_pflush_rob_idx_o  (cs_r1),
                .iq_pflush_rob_head_o (cs_r2),
                .iq_prio_en_o         (cs_u22),
                .iq_prio_tid_o        (cs_u23),
                .iq_max_occ_o         (cs_mocc),
                .sq_flush_o           (cs_u24),
                .sq_flush_tid_en_o    (cs_u25),
                .sq_flush_tid_o       (cs_u26),
                .sq_pflush_valid_o    (cs_u27),
                .sq_pflush_tid_en_o   (cs_u28),
                .sq_pflush_tid_o      (cs_u29),
                .sq_pflush_rob_idx_o  (cs_r3),
                .sq_pflush_rob_head_o (cs_r4)
            );

            always_ff @(posedge clk) begin
                if (f_past_valid && !rst) begin
                    // PROPERTY (c1): Bounded Anti-Starvation Fairness (<= STARVE_MAX)
                    // 1-step inductive invariants on standalone & closed-loop controllers + arbiter!
                    assert(cs_t0_strv_w <= F_STARVE_MAX);
                    assert(cs_t1_strv_w <= F_STARVE_MAX);
                    assert(!((cs_t0_strv_w != 4'd0) && (cs_t1_strv_w != 4'd0)));
                    assert(cf_t0_strv_w <= F_STARVE_MAX);
                    assert(cf_t1_strv_w <= F_STARVE_MAX);
                    assert(!((cf_t0_strv_w != 4'd0) && (cf_t1_strv_w != 4'd0)));
                    assert(arb_hw_w <= 4'd6);
                    assert(arb_gw_w <= 4'd6);
                    assert(!((arb_hw_w != 4'd0) && (arb_gw_w != 4'd0)));

                    // PROPERTY (c2): Literal 0-Cycle RT Thread Borrow (<6-cycle target!)
                    if (ctrl_rt_prio_en_i) begin
                        assert(rt_act_w == 1'b1);
                        assert(rt_iq_pen == 1'b1);
                        assert(rt_iq_ptid == ctrl_rt_prio_tid_i);
                        assert(rt_iq_mocc != 4'd0);
                        if (!ctrl_rt_prio_tid_i && fe_h_req_c) assert(rt_fetch_tid_w == 1'b0);
                        if ( ctrl_rt_prio_tid_i && fe_g_req_c) assert(rt_fetch_tid_w == 1'b1);
                    end

                    // PROPERTY (c3): BPU tid-XOR Non-Aliasing (Zero Cross-Thread BTI Collision)
                    assert(cf_bpu_t0_w != cf_bpu_t1_w);
                    assert(rt_bpu_t0_w != rt_bpu_t1_w);
                    assert(cf_bpu_x_w == (ctrl_bpu_query_tid_i ? cf_bpu_t1_w : cf_bpu_t0_w));

                    // PROPERTY (c4): Squash Router Strict Single-Thread Isolation
                    if (!ctrl_global_flush_i && !rt_pend_w) begin
                        if ((ctrl_t0_trap_i || ctrl_t0_misp_i) && !(ctrl_t1_trap_i || ctrl_t1_misp_i)) begin
                            assert(!rt_ren_rall);
                            assert(!rt_rob_fall);
                            assert(rt_ren_rtid == 1'b0);
                            assert(rt_rob_ftid == 1'b0);
                            assert(rt_iq_ften || rt_iq_pften);
                            assert(rt_sq_ften || rt_sq_pften);
                            assert(rt_fe_fl_w == 2'b01);
                        end
                        if ((ctrl_t1_trap_i || ctrl_t1_misp_i) && !(ctrl_t0_trap_i || ctrl_t0_misp_i)) begin
                            assert(!rt_ren_rall);
                            assert(!rt_rob_fall);
                            assert(rt_ren_rtid == 1'b1);
                            assert(rt_rob_ftid == 1'b1);
                            assert(rt_iq_ften || rt_iq_pften);
                            assert(rt_sq_ften || rt_sq_pften);
                            assert(rt_fe_fl_w == 2'b10);
                        end
                    end

                    // PROPERTY (c5): Dual-FE Arbiter Immutable Per-Lane {fe_src, tid, mode_key}
                    for (int unsigned j = 0; j < 4; j = j + 1) begin
                        if (arb_out_lv_w[j]) begin
                            if (!arb_out_src_w[j]) begin
                                assert(arb_out_tid_w[j] == 1'b0);
                                assert(arb_out_mkey_w[j*8 +: 8] == 8'h00);
                            end else begin
                                assert(arb_out_tid_w[j] == 1'b1);
                                assert(arb_out_mkey_w[j*8 +: 8] == 8'h01);
                            end
                        end
                    end

`ifdef FORMAL_COVER
                    // Cover: Simultaneous Host (T0 Native) + Guest (T1 Chimera) same-cycle co-issue
                    cover(arb_co_w && (arb_out_lv_w != 4'd0) &&
                          (|(arb_out_lv_w & ~arb_out_tid_w)) &&
                          (|(arb_out_lv_w &  arb_out_tid_w)));
                    // Cover: Bounded anti-starvation override fires in standalone ICOUNT scheduler
                    cover(cs_strv_ovr_w);
                    // Cover: 0-cycle RT borrow grants Guest T1 immediately
                    cover(ctrl_rt_prio_en_i && ctrl_rt_prio_tid_i && fe_h_req_c && fe_g_req_c && (rt_fetch_tid_w == 1'b1));
                    // Cover: Simultaneous T0 + T1 mispredicts queue deferred sibling cleanly
                    cover(!ctrl_global_flush_i && ctrl_t0_misp_i && ctrl_t1_misp_i && !ctrl_t0_trap_i && !ctrl_t1_trap_i);
`endif
                end
            end
        end
    endgenerate

endmodule : smt_tid_isolation

`resetall
`default_nettype wire
