// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_core_tma_pmu -- Top-Down TMA L1/L2 Profiler & 24-Counter Orthogonal Diagnostic PMU
//
// Pure structural modularization (zero behavioral, cycle, or timing changes).
// ============================================================================

`default_nettype none

`include "mosaic_core_internal_pkg.sv"
`ifndef VERILATOR
`ifndef MOSAIC_ICG_SV_
`include "mosaic_icg.sv"
`endif
`ifndef MOSAIC_WCB_SV_
`include "mosaic_wcb.sv"
`default_nettype none
`endif
`endif

module mosaic_core_tma_pmu
  import mosaic_core_internal_pkg::*;
#(
    parameter bit                    POD_DONOR_CAPABLE = 1'b0,
    parameter bit                    CORE_FTQ_LBUF = 1'b0,
    parameter bit                    CORE_PIPE_RENAME = 1'b0,
    parameter int unsigned           FTQ_CNT_W = 1,
    parameter int unsigned           CORE_BOT_N = 1,
    parameter int unsigned           CORE_BOT_W = 1
) (
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                              amo_busy,
    input  logic [CORE_BOT_N-1:0]             bot_is_branch_q,
    input  logic [CORE_BOT_N-1:0]             bot_is_jal_q,
    input  logic [CORE_BOT_N-1:0]             bot_is_jalr_q,
    input  logic [CORE_BOT_N-1:0]             bot_is_ret_q,
    input  logic [CORE_BOT_N-1:0]             bot_res_valid_q,
    input  logic [CORE_IDX_W-1:0]             br_ckpt_misp_idx_c,
    input  logic                              br_rec_fire_c,
    input  logic [CORE_OCC_W-1:0]             br_rec_keep_cnt_c,
    input  logic                              c_ins1_ready [0:CORE_CLUSTERS-1],
    input  logic                              c_ins_ready [0:CORE_CLUSTERS-1],
    input  logic [CORE_RGEN_W-1:0]            c_redir_gen [0:CORE_CLUSTERS-1],
    input  logic [CORE_IDX_W-1:0]             c_redir_idx [0:CORE_CLUSTERS-1],
    input  logic                              c_redir_valid [0:CORE_CLUSTERS-1],
    input  logic                              cache_en_i,
    input  logic                              clk,
    input  logic                              cvm_feed_starve_pulse_c,
    input  logic [CORE_DBUF_CNT_W-1:0]        dbuf_occupancy,
    input  logic                              dbuf_valid_disp [0:CORE_ALLOC_N-1],
    input  mosaic_uop_pkg::mem_req_t          dc_cpu_req,
    input  mosaic_uop_pkg::mem_req_t          dc_cpu_req2,
    input  logic                              dc_cpu_req2_ready,
    input  logic                              dc_cpu_req_ready,
    input  mosaic_uop_pkg::mem_req_t          dc_mem_req,
    input  logic                              dc_mem_req_cpu,
    input  logic                              dc_mem_req_ready,
    input  logic                              dc_mem_req_valid,
    input  logic                              dc_miss_p,
    input  logic                              dc_refill_p,
    input  logic                              dc_unused_fault,
    input  logic                              dcache_flush,
    input  logic                              dcache_flush_done,
    input  logic                              desc_is_store [0:CORE_RET_N-1],
    input  logic [31:0]                       disp_exhausted_ctr,
    input  logic                              disp_mem2_is_store,
    input  logic                              disp_mem2_ready,
    input  logic                              disp_mem2_valid,
    input  logic                              disp_mem3_is_store,
    input  logic                              disp_mem3_valid,
    input  logic                              disp_mem_is_atomic,
    input  logic                              disp_mem_is_store,
    input  logic                              disp_mem_ready,
    input  logic                              disp_mem_valid,
    input  logic                              disp_queue_full,
    input  logic [31:0]                       disp_queue_stall_ctr,
    input  logic [31:0]                       disp_rob_full_ctr,
    input  logic [31:0]                       disp_squashed_ctr,
    input  logic [31:0]                       disp_stall_ctr,
    input  logic [6:0]                        dmem_ep_inflight_q,
    input  logic                              fe_bpu_en_i,
    input  logic                              fe_fast_fetch_en_i,
    input  logic                              fe_lb_replay_active_c,
    input  logic                              fe_pkt_push_fire_c,
    input  logic                              fe_pred_btb_miss_w,
    input  logic                              fe_pred_in_valid_c,
    input  logic                              fe_pred_out_btb_hit_c,
    input  logic                              fe_pred_q_valid,
    input  logic                              fe_pred_ras_ovf_w,
    input  logic                              fe_q_is_jalr_c,
    input  logic                              fe_q_is_ret_c,
    input  logic [CORE_BOT_W-1:0]             fe_rob_bot_idx_q [0:CORE_ROB_N-1],
    input  logic [CORE_ROB_N-1:0]             fe_rob_is_ctrl_q,
    input  logic                              fe_sras_ovf_q,
    input  logic [4:0]                        fe_sras_sp_q,
    input  logic                              fence_block_younger2_c,
    input  logic                              fence_block_younger3_c,
    input  logic                              fence_block_younger_c,
    input  logic                              fence_pending,
    input  logic                              fp_req_ready,
    input  logic [FTQ_CNT_W-1:0]              ftq_cnt_q,
    input  logic                              ic_miss_p,
    input  logic                              imem_req_ready,
    input  logic                              imem_req_valid,
    input  logic                              imem_rsp_ready,
    input  logic                              imem_rsp_valid,
    input  logic                              iq_out_valid [0:CORE_ALLOC_N-1],
    input  logic                              lq_alloc2_ready,
    input  logic                              lq_alloc_ready,
    input  logic [CORE_LQ_CNT_W-1:0]          lq_count,
    input  logic [CORE_IDX_W-1:0]             lq_head_rob_idx_c,
    input  logic [$clog2(mosaic_cfg_pkg::MOSAIC_LQ_ENTRIES+1)-1:0] lq_inflight_count,
    input  logic                              lq_query_blocked,
    input  logic                              md0_unit_busy,
    input  logic                              md_req_ready,
    input  logic                              nb_ld0_elig_c,
    input  logic                              nb_ld0_want_p0_w,
    input  logic                              nb_ld0_want_p1_w,
    input  logic                              nb_ld1_want_p1_w,
    input  logic                              nb_ld_any_valid_c,
    input  logic [MC_POD_WB_CHS-1:0]          pod_donor_m_wb_valid_i,
    input  logic                              pod_donor_master_en_i,
    input  logic                              pod_donor_worker_en_i,
    input  logic [CORE_POP_CNT_W-1:0]         r1_cnt_q,
    input  logic                              recovering,
    input  logic                              redirect_valid,
    input  logic                              rob_alloc_ok [0:CORE_ALLOC_N-1],
    input  logic                              rob_alloc_valid [0:CORE_ALLOC_N-1],
    input  logic                              rob_flush_pulse,
    input  logic [CORE_OCC_W-1:0]             rob_free_rob,
    input  logic [CORE_IDX_W-1:0]             rob_head_index [0:CORE_RET_N-1],
    input  logic                              rob_head_ready [0:CORE_RET_N-1],
    input  logic                              rob_head_valid [0:CORE_RET_N-1],
    input  logic [CORE_OCC_W-1:0]             rob_occupied,
    input  logic                              rob_retire_ack [0:CORE_RET_N-1],
    input  logic [CORE_RGEN_W-1:0]            rob_slot_gen_q [0:CORE_ROB_N-1],
    input  logic                              rst,
    input  logic                              sq_alloc2_ready,
    input  logic                              sq_alloc_ready,
    input  logic [CORE_SQ_CNT_W-1:0]          sq_count,
    input  logic                              sq_inflight,
    input  logic                              sq_want1_c,
    input  logic                              sq_want2_c,
    input  logic                              sq_want3_c,
    input  logic [CORE_SQ_CNT_W-1:0]          st_fifo_cnt_q,
    input  logic                              st_fifo_ld_overlap_c,
    input  logic                              vec_q_has_mem_c,
    input  logic                              wfi_halt,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [24*32-1:0]                  tma_diag_pmu_flat_o,
    output logic [28*32-1:0]                  tma_pmu_flat_o
);
  /* verilator lint_off UNUSEDPARAM */
  /* verilator lint_off PINCONNECTEMPTY */



    localparam int unsigned TMA_DC_LINE_OFF  = $clog2(CORE_CACHE_LINE_BYTES);
    localparam int unsigned TMA_DC_MSHR_N    = (CORE_MSHR_ENTRIES >= 1) ? CORE_MSHR_ENTRIES : 1;
    localparam int unsigned TMA_DC_BANK_MSHR = (CORE_L1D_DUAL_BANK && (CORE_MSHR_ENTRIES >= 2))
                                             ? (CORE_MSHR_ENTRIES >> 1) : TMA_DC_MSHR_N;
    localparam int unsigned TMA_DC_PTR_W     = (TMA_DC_MSHR_N <= 1) ? 1 : $clog2(TMA_DC_MSHR_N);
    localparam int unsigned TMA_DC_CNT_W     = $clog2(TMA_DC_MSHR_N + 1);

    logic [31:0]            tma_ctr_q [0:27];
    logic [31:0]            tma_diag_ctr_q [0:23];
    logic [CORE_BOT_N-1:0]  tma_bot_donor_q;
    logic [4:0]             tma_imem_out_q;
    logic                   tma_last_misp_donor_q;
    // Physical L1D MSHR occupancy shadow ring (exact 1:1 with cacheline refill reads/installs)
    logic [TMA_DC_MSHR_N-1:0]                  tma_mshr_v_q;
    logic [63-TMA_DC_LINE_OFF:0]               tma_mshr_line_q [0:TMA_DC_MSHR_N-1];
    logic [TMA_DC_MSHR_N-1:0]                  tma_mshr_bank_q;
    logic [TMA_DC_PTR_W-1:0]                   tma_mshr_head_q, tma_mshr_tail_q;
    logic [TMA_DC_CNT_W-1:0]                   tma_mshr_occ_b_q [0:1];
    logic [TMA_DC_CNT_W-1:0]                   tma_mshr_occ_tot_q;
    /* verilator lint_off UNUSEDSIGNAL */
    wire _unused_disp_ctrs_c = &{1'b0, disp_exhausted_ctr, disp_squashed_ctr,
                                 disp_stall_ctr, disp_rob_full_ctr,
                                 disp_queue_stall_ctr, disp_queue_full};
    /* verilator lint_on UNUSEDSIGNAL */

    always_ff @(posedge clk) begin : ff_tma_pmu
      if (rst) begin
        for (int unsigned i = 0; i < 28; i++) begin
          tma_ctr_q[i] <= 32'd0;
        end
        for (int unsigned i = 0; i < 24; i++) begin
          tma_diag_ctr_q[i] <= 32'd0;
        end
        tma_bot_donor_q       <= '0;
        tma_imem_out_q        <= 5'd0;
        tma_last_misp_donor_q <= 1'b0;
        tma_mshr_v_q          <= '0;
        tma_mshr_bank_q       <= '0;
        tma_mshr_head_q       <= '0;
        tma_mshr_tail_q       <= '0;
        tma_mshr_occ_b_q[0]   <= '0;
        tma_mshr_occ_b_q[1]   <= '0;
        tma_mshr_occ_tot_q    <= '0;
        for (int unsigned mi = 0; mi < TMA_DC_MSHR_N; mi++) begin
          tma_mshr_line_q[mi] <= '0;
        end
      end else begin
        logic [4:0]  eff_w_v, alloc_n_v, ret_n_v, fe_sup_v;
        logic [4:0]  flush_s_v, fe_s_v, be_s_v;
        logic        act_v, is_flush_v, misp_donor_v;
        logic [31:0] sq_uops_v;
        logic        loc_iq_full_v, dnr_iq_full_v, mshr_full_v, rob_full_v, rob_mem_v;
        logic [4:0]  xslice_wu_v;
        // Orthogonal diagnostic PMU variables
        logic        mshr_dup_v, mshr_alloc_v, mshr_free_v, mshr_alloc_b_v, mshr_pop_b_v;
        logic [63-TMA_DC_LINE_OFF:0] mshr_alloc_line_v;
        logic [1:0]  mshr_bank_full_v;
        logic        mshr_any_full_v, mshr_all_full_v;
        logic        phys_sq_full_v, phys_st_fifo_full_v, phys_lq_full_v;
        logic        sq_req_blk_v, lq_req_blk_v, mshr_req_blk_v;
        logic        cmt_blk_store_v, cmt_blk_load_v, cmt_blk_other_v;
        logic        redir_ctrl_v, btb_miss_v, ras_ovf_v, ftq_empty_v;
        logic [CORE_BOT_W-1:0] redir_bot_v;

        // Track in-flight IMEM requests for L1I miss attribution
        tma_imem_out_q <= tma_imem_out_q
                        + {4'd0, (imem_req_valid && imem_req_ready)}
                        - {4'd0, (imem_rsp_valid && imem_rsp_ready)};

        // Physical L1D MSHR occupancy tracker (deduplicates snoop re-fetches)
        mshr_alloc_line_v = dc_mem_req.addr[63:TMA_DC_LINE_OFF];
        mshr_alloc_b_v    = CORE_L1D_DUAL_BANK ? dc_mem_req.addr[TMA_DC_LINE_OFF] : 1'b0;
        mshr_dup_v        = 1'b0;
        for (int unsigned mi = 0; mi < TMA_DC_MSHR_N; mi++) begin
          if (tma_mshr_v_q[mi] && (tma_mshr_line_q[mi] == mshr_alloc_line_v)) begin
            mshr_dup_v = 1'b1;
          end
        end
        mshr_free_v  = cache_en_i && (dc_refill_p || dc_unused_fault) && (tma_mshr_occ_tot_q != '0);
        mshr_pop_b_v = CORE_L1D_DUAL_BANK ? tma_mshr_bank_q[tma_mshr_head_q] : 1'b0;
        mshr_alloc_v = cache_en_i && dc_mem_req_valid && dc_mem_req_ready &&
                       !dc_mem_req_cpu && !dc_mem_req.we &&
                       (dc_mem_req.addr[TMA_DC_LINE_OFF-1:3] == '0) &&
                       !mshr_dup_v &&
                       ((tma_mshr_occ_tot_q < TMA_DC_CNT_W'(TMA_DC_MSHR_N)) || mshr_free_v);

        if (dcache_flush && dcache_flush_done) begin
          tma_mshr_v_q        <= '0;
          tma_mshr_bank_q     <= '0;
          tma_mshr_head_q     <= '0;
          tma_mshr_tail_q     <= '0;
          tma_mshr_occ_b_q[0] <= '0;
          tma_mshr_occ_b_q[1] <= '0;
          tma_mshr_occ_tot_q  <= '0;
        end else begin
          if (mshr_free_v) begin
            tma_mshr_v_q[tma_mshr_head_q] <= 1'b0;
            tma_mshr_head_q <= (tma_mshr_head_q == TMA_DC_PTR_W'(TMA_DC_MSHR_N - 1))
                             ? '0 : (tma_mshr_head_q + TMA_DC_PTR_W'(1));
          end
          if (mshr_alloc_v) begin
            tma_mshr_v_q[tma_mshr_tail_q]    <= 1'b1;
            tma_mshr_line_q[tma_mshr_tail_q] <= mshr_alloc_line_v;
            tma_mshr_bank_q[tma_mshr_tail_q] <= mshr_alloc_b_v;
            tma_mshr_tail_q <= (tma_mshr_tail_q == TMA_DC_PTR_W'(TMA_DC_MSHR_N - 1))
                             ? '0 : (tma_mshr_tail_q + TMA_DC_PTR_W'(1));
          end
          if (mshr_alloc_v || mshr_free_v) begin
            logic inc0_v, dec0_v, inc1_v, dec1_v;
            inc0_v = mshr_alloc_v && !mshr_alloc_b_v;
            dec0_v = mshr_free_v  && !mshr_pop_b_v && (tma_mshr_occ_b_q[0] != '0);
            inc1_v = mshr_alloc_v &&  mshr_alloc_b_v;
            dec1_v = mshr_free_v  &&  mshr_pop_b_v && (tma_mshr_occ_b_q[1] != '0);
            tma_mshr_occ_b_q[0] <= tma_mshr_occ_b_q[0] + TMA_DC_CNT_W'(inc0_v) - TMA_DC_CNT_W'(dec0_v);
            tma_mshr_occ_b_q[1] <= tma_mshr_occ_b_q[1] + TMA_DC_CNT_W'(inc1_v) - TMA_DC_CNT_W'(dec1_v);
            tma_mshr_occ_tot_q  <= tma_mshr_occ_tot_q  + TMA_DC_CNT_W'(mshr_alloc_v) - TMA_DC_CNT_W'(mshr_free_v);
          end
        end

        mshr_bank_full_v[0] = cache_en_i && (tma_mshr_occ_b_q[0] >= TMA_DC_CNT_W'(TMA_DC_BANK_MSHR));
        mshr_bank_full_v[1] = cache_en_i && CORE_L1D_DUAL_BANK &&
                              (tma_mshr_occ_b_q[1] >= TMA_DC_CNT_W'(TMA_DC_BANK_MSHR));
        mshr_any_full_v     = mshr_bank_full_v[0] || mshr_bank_full_v[1];
        mshr_all_full_v     = cache_en_i && (tma_mshr_occ_tot_q >= TMA_DC_CNT_W'(TMA_DC_MSHR_N));

        // Tag each BOT resolution with whether it arrived from a Donor cluster (c >= POD_HALF_CLU)
        if (fe_bpu_en_i && !rob_flush_pulse) begin
          for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
            logic [CORE_BOT_W-1:0] b_v;
            b_v = fe_rob_bot_idx_q[c_redir_idx[c]];
            if (c_redir_valid[c] && !redirect_valid &&
                fe_rob_is_ctrl_q[c_redir_idx[c]] &&
                (rob_slot_gen_q[c_redir_idx[c]] == c_redir_gen[c]) &&
                !bot_res_valid_q[b_v]) begin
              tma_bot_donor_q[b_v] <= (POD_DONOR_CAPABLE && pod_donor_master_en_i && (c >= POD_HALF_CLU));
            end
          end
        end

        eff_w_v = (POD_DONOR_CAPABLE && !pod_donor_master_en_i)
                ? 5'(POD_HALF_ALLOC) : 5'(CORE_ALLOC_N);
        act_v   = !wfi_halt && !(POD_DONOR_CAPABLE && pod_donor_worker_en_i);

        alloc_n_v = 5'd0;
        fe_sup_v  = 5'd0;
        for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
          if (5'(a) < eff_w_v) begin
            if (rob_alloc_valid[a] && rob_alloc_ok[a]) alloc_n_v = alloc_n_v + 5'd1;
            if (dbuf_valid_disp[a])                    fe_sup_v  = fe_sup_v  + 5'd1;
          end
        end
        if (fe_sup_v < alloc_n_v) fe_sup_v = alloc_n_v;

        ret_n_v = 5'd0;
        for (int unsigned l = 0; l < CORE_RET_N; l++) begin
          if (rob_retire_ack[l]) ret_n_v = ret_n_v + 5'd1;
        end

        is_flush_v = recovering || redirect_valid || br_rec_fire_c || rob_flush_pulse;
        if (is_flush_v) begin
          flush_s_v = eff_w_v - alloc_n_v;
          fe_s_v    = 5'd0;
          be_s_v    = 5'd0;
        end else begin
          flush_s_v = 5'd0;
          fe_s_v    = eff_w_v  - fe_sup_v;
          be_s_v    = fe_sup_v - alloc_n_v;
        end

        // Exact local vs Donor-Ring misprediction & squashed-uop attribution
        misp_donor_v = tma_last_misp_donor_q;
        sq_uops_v    = 32'd0;
        if (br_rec_fire_c) begin
          misp_donor_v = fe_bpu_en_i && tma_bot_donor_q[fe_rob_bot_idx_q[br_ckpt_misp_idx_c]];
          tma_last_misp_donor_q <= misp_donor_v;
          if (rob_occupied >= br_rec_keep_cnt_c) begin
            sq_uops_v = 32'(rob_occupied - br_rec_keep_cnt_c);
          end
          if (CORE_PIPE_RENAME) sq_uops_v = sq_uops_v + 32'(r1_cnt_q);
        end else if (redirect_valid) begin
          misp_donor_v = fe_bpu_en_i && rob_head_valid[0] && fe_rob_is_ctrl_q[rob_head_index[0]] &&
                         tma_bot_donor_q[fe_rob_bot_idx_q[rob_head_index[0]]];
          tma_last_misp_donor_q <= misp_donor_v;
          if (32'(rob_occupied) >= {27'd0, ret_n_v}) begin
            sq_uops_v = 32'(rob_occupied) - {27'd0, ret_n_v};
          end
          if (CORE_PIPE_RENAME) sq_uops_v = sq_uops_v + 32'(r1_cnt_q);
        end else if (!recovering) begin
          tma_last_misp_donor_q <= 1'b0;
        end

        loc_iq_full_v = 1'b0;
        dnr_iq_full_v = 1'b0;
        for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
          if (!POD_DONOR_CAPABLE || (c < POD_HALF_CLU)) begin
            if (!c_ins_ready[c]) loc_iq_full_v = 1'b1;
          end else if (pod_donor_master_en_i) begin
            if (!c_ins_ready[c] || (CORE_CLU_DUAL_INS && !c_ins1_ready[c])) dnr_iq_full_v = 1'b1;
          end
        end

        rob_full_v = (POD_DONOR_CAPABLE && !pod_donor_master_en_i)
                   ? (rob_occupied >= CORE_OCC_W'(CORE_ROB_N / 2))
                   : (rob_free_rob == {CORE_OCC_W{1'b0}});
        rob_mem_v  = rob_head_valid[0] && !rob_head_ready[0] &&
                     (desc_is_store[0] ||
                      ((lq_count != '0) &&
                       ((dmem_ep_inflight_q != '0) || nb_ld_any_valid_c || (lq_inflight_count != '0))));

        mshr_full_v = (CORE_L1D_NB_EN && nb_ld0_elig_c && !dc_cpu_req_ready) ||
                      (dc_mem_req_valid && !dc_mem_req_ready);

        xslice_wu_v = 5'd0;
        if (POD_DONOR_CAPABLE && pod_donor_master_en_i) begin
          for (int unsigned ch = 0; ch < MC_POD_WB_CHS; ch++) begin
            if (pod_donor_m_wb_valid_i[ch]) xslice_wu_v = xslice_wu_v + 5'd1;
          end
        end

        tma_ctr_q[1] <= {27'd0, eff_w_v};
        if (act_v) begin
          tma_ctr_q[0] <= tma_ctr_q[0] + 32'd1;
          tma_ctr_q[2] <= tma_ctr_q[2] + {27'd0, eff_w_v};
          tma_ctr_q[3] <= tma_ctr_q[3] + {27'd0, alloc_n_v};
          tma_ctr_q[4] <= tma_ctr_q[4] + {27'd0, ret_n_v};
          tma_ctr_q[5] <= tma_ctr_q[5] + {27'd0, flush_s_v};
          tma_ctr_q[6] <= tma_ctr_q[6] + {27'd0, fe_s_v};
          tma_ctr_q[7] <= tma_ctr_q[7] + {27'd0, be_s_v};

          if (is_flush_v) begin
            if (misp_donor_v) tma_ctr_q[9] <= tma_ctr_q[9] + 32'd1;
            else              tma_ctr_q[8] <= tma_ctr_q[8] + 32'd1;
          end
          if (sq_uops_v != 32'd0) begin
            if (misp_donor_v) tma_ctr_q[11] <= tma_ctr_q[11] + sq_uops_v;
            else              tma_ctr_q[10] <= tma_ctr_q[10] + sq_uops_v;
          end

          // L2 Frontend Bound sub-attribution
          if (!is_flush_v && !iq_out_valid[0]) begin
            tma_ctr_q[12] <= tma_ctr_q[12] + 32'd1;
            if ((tma_imem_out_q != 5'd0) || ic_miss_p) begin
              tma_ctr_q[13] <= tma_ctr_q[13] + 32'd1;
            end else begin
              tma_ctr_q[14] <= tma_ctr_q[14] + 32'd1;
            end
          end else if (ic_miss_p) begin
            tma_ctr_q[13] <= tma_ctr_q[13] + 32'd1;
          end

          // L2 Core Bound sub-attribution
          if (rob_full_v) begin
            if (rob_mem_v) tma_ctr_q[16] <= tma_ctr_q[16] + 32'd1;
            else           tma_ctr_q[15] <= tma_ctr_q[15] + 32'd1;
          end
          if (disp_queue_full) tma_ctr_q[17] <= tma_ctr_q[17] + 32'd1;
          if (loc_iq_full_v)   tma_ctr_q[18] <= tma_ctr_q[18] + 32'd1;
          if (dnr_iq_full_v)   tma_ctr_q[19] <= tma_ctr_q[19] + 32'd1;
          if (!is_flush_v && iq_out_valid[0] && (alloc_n_v == 5'd0) && !rob_full_v && !disp_queue_full) begin
            tma_ctr_q[20] <= tma_ctr_q[20] + 32'd1;
          end
          if (md0_unit_busy || !md_req_ready || !fp_req_ready) begin
            tma_ctr_q[21] <= tma_ctr_q[21] + 32'd1;
          end
          tma_ctr_q[22] <= tma_ctr_q[22] + {27'd0, xslice_wu_v};

          // L2 Memory Bound sub-attribution
          if (!lq_alloc_ready || (lq_count == CORE_LQ_CNT_W'(CORE_LQ_N))) begin
            tma_ctr_q[23] <= tma_ctr_q[23] + 32'd1;
          end
          if (!sq_alloc_ready || (sq_count == CORE_SQ_CNT_W'(CORE_SQ_N)) ||
              (st_fifo_cnt_q == CORE_SQ_CNT_W'(CORE_SQ_N))) begin
            tma_ctr_q[24] <= tma_ctr_q[24] + 32'd1;
          end
          if (dc_miss_p) begin
            tma_ctr_q[25] <= tma_ctr_q[25] + 32'd1;
          end
          if ((dmem_ep_inflight_q != '0) || nb_ld_any_valid_c) begin
            tma_ctr_q[26] <= tma_ctr_q[26] + 32'd1;
          end
          if (mshr_full_v) begin
            tma_ctr_q[27] <= tma_ctr_q[27] + 32'd1;
          end

          // -----------------------------------------------------------------
          // Wave 27 (P1-PMU-01): Orthogonal Diagnostic PMU (`tma_diag_ctr_q[0..23]`)
          // Strictly separates (A) Effective Request Blocked, (B) Physical Queue Full,
          // (C) Commit/Retire Head Blocked, and (D) Branch/BTB/RAS/FTQ/Guest-Feed.
          // -----------------------------------------------------------------
          phys_sq_full_v      = (sq_count == CORE_SQ_CNT_W'(CORE_SQ_N));
          phys_st_fifo_full_v = (st_fifo_cnt_q == CORE_SQ_CNT_W'(CORE_SQ_N));
          phys_lq_full_v      = (lq_count == CORE_LQ_CNT_W'(CORE_LQ_N));

          sq_req_blk_v = !is_flush_v &&
                         ((sq_want1_c && !sq_alloc_ready) ||
                          (sq_want2_c && !(disp_mem_is_store ? sq_alloc2_ready : sq_alloc_ready)) ||
                          (sq_want3_c && !sq_alloc_ready));
          lq_req_blk_v = !is_flush_v &&
                         ((disp_mem_valid && !disp_mem_is_store && !fence_block_younger_c &&
                           !(CORE_VEC_VIQ && vec_q_has_mem_c) &&
                           (!disp_mem_is_atomic || !amo_busy) && !lq_alloc_ready) ||
                          (CORE_DUAL_MEM && disp_mem_valid && disp_mem_ready &&
                           disp_mem2_valid && !disp_mem2_is_store && !fence_block_younger2_c &&
                           !(CORE_VEC_VIQ && vec_q_has_mem_c) &&
                           !(disp_mem_is_store ? lq_alloc_ready : lq_alloc2_ready)) ||
                          (CORE_LSU_2L1S && disp_mem2_valid && disp_mem2_ready &&
                           disp_mem3_valid && !disp_mem3_is_store && !fence_block_younger3_c &&
                           !(CORE_VEC_VIQ && vec_q_has_mem_c) &&
                           (disp_mem_is_store ^ disp_mem2_is_store) && !lq_alloc2_ready));
          mshr_req_blk_v = !is_flush_v && CORE_L1D_NB_EN && cache_en_i &&
                           ((nb_ld0_want_p0_w && !dc_cpu_req_ready &&
                             mshr_bank_full_v[CORE_L1D_DUAL_BANK ? dc_cpu_req.addr[TMA_DC_LINE_OFF] : 1'b0]) ||
                            ((nb_ld0_want_p1_w || nb_ld1_want_p1_w) && !dc_cpu_req2_ready &&
                             mshr_bank_full_v[CORE_L1D_DUAL_BANK ? dc_cpu_req2.addr[TMA_DC_LINE_OFF] : 1'b0]));

          // Group A: Effective Request Blocked (indices 0..5)
          if (!is_flush_v && iq_out_valid[0] && (alloc_n_v == 5'd0) && rob_full_v) begin
            tma_diag_ctr_q[0] <= tma_diag_ctr_q[0] + 32'd1;
          end
          if (sq_req_blk_v && phys_sq_full_v) begin
            tma_diag_ctr_q[1] <= tma_diag_ctr_q[1] + 32'd1;
          end
          if (sq_req_blk_v && phys_st_fifo_full_v) begin
            tma_diag_ctr_q[2] <= tma_diag_ctr_q[2] + 32'd1;
          end
          if (lq_req_blk_v && phys_lq_full_v) begin
            tma_diag_ctr_q[3] <= tma_diag_ctr_q[3] + 32'd1;
          end
          if (mshr_req_blk_v) begin
            tma_diag_ctr_q[4] <= tma_diag_ctr_q[4] + 32'd1;
          end
          if (!is_flush_v && iq_out_valid[0] && (alloc_n_v == 5'd0) && !rob_full_v && disp_queue_full) begin
            tma_diag_ctr_q[5] <= tma_diag_ctr_q[5] + 32'd1;
          end

          // Group B: Physical Queue Full (indices 6..11)
          if (rob_full_v)          tma_diag_ctr_q[6]  <= tma_diag_ctr_q[6]  + 32'd1;
          if (phys_sq_full_v)      tma_diag_ctr_q[7]  <= tma_diag_ctr_q[7]  + 32'd1;
          if (phys_st_fifo_full_v) tma_diag_ctr_q[8]  <= tma_diag_ctr_q[8]  + 32'd1;
          if (phys_lq_full_v)      tma_diag_ctr_q[9]  <= tma_diag_ctr_q[9]  + 32'd1;
          if (mshr_any_full_v)     tma_diag_ctr_q[10] <= tma_diag_ctr_q[10] + 32'd1;
          if (mshr_all_full_v)     tma_diag_ctr_q[11] <= tma_diag_ctr_q[11] + 32'd1;

          // Group C: Commit / Retire Head Blocked (indices 12..14, strictly partitioned)
          cmt_blk_store_v = !is_flush_v && rob_head_valid[0] && !rob_retire_ack[0] &&
                            (desc_is_store[0] ||
                             (((st_fifo_cnt_q != '0) || sq_inflight) &&
                              (fence_pending || st_fifo_ld_overlap_c || lq_query_blocked)));
          cmt_blk_load_v  = !is_flush_v && rob_head_valid[0] && !rob_retire_ack[0] &&
                            !cmt_blk_store_v && !rob_head_ready[0] &&
                            (lq_count != '0) && (lq_head_rob_idx_c == rob_head_index[0]) &&
                            ((tma_mshr_occ_tot_q != '0) || (dmem_ep_inflight_q != '0) || nb_ld_any_valid_c);
          cmt_blk_other_v = !is_flush_v && rob_head_valid[0] && !rob_retire_ack[0] &&
                            !cmt_blk_store_v && !cmt_blk_load_v;
          if (cmt_blk_store_v) tma_diag_ctr_q[12] <= tma_diag_ctr_q[12] + 32'd1;
          if (cmt_blk_load_v)  tma_diag_ctr_q[13] <= tma_diag_ctr_q[13] + 32'd1;
          if (cmt_blk_other_v) tma_diag_ctr_q[14] <= tma_diag_ctr_q[14] + 32'd1;

          // Group D: Branch-Type Redirects, BTB Miss, RAS Overflow, FTQ Empty, Guest Feed Starve (indices 15..23)
          redir_ctrl_v = 1'b0;
          redir_bot_v  = {CORE_BOT_W{1'b0}};
          if (br_rec_fire_c && fe_bpu_en_i) begin
            redir_ctrl_v = 1'b1;
            redir_bot_v  = fe_rob_bot_idx_q[br_ckpt_misp_idx_c];
          end else if (redirect_valid && fe_bpu_en_i && rob_head_valid[0] && fe_rob_is_ctrl_q[rob_head_index[0]]) begin
            redir_ctrl_v = 1'b1;
            redir_bot_v  = fe_rob_bot_idx_q[rob_head_index[0]];
          end
          if (redir_ctrl_v) begin
            if (bot_is_branch_q[redir_bot_v]) begin
              tma_diag_ctr_q[15] <= tma_diag_ctr_q[15] + 32'd1;
            end else if (bot_is_ret_q[redir_bot_v]) begin
              tma_diag_ctr_q[17] <= tma_diag_ctr_q[17] + 32'd1;
            end else if (bot_is_jalr_q[redir_bot_v]) begin
              tma_diag_ctr_q[16] <= tma_diag_ctr_q[16] + 32'd1;
            end else if (bot_is_jal_q[redir_bot_v]) begin
              tma_diag_ctr_q[18] <= tma_diag_ctr_q[18] + 32'd1;
            end
          end

          btb_miss_v = fe_bpu_en_i &&
                       (fe_fast_fetch_en_i
                        ? (fe_pkt_push_fire_c && !fe_lb_replay_active_c && fe_pred_q_valid &&
                           fe_q_is_jalr_c && !(fe_q_is_ret_c && (fe_sras_sp_q != 5'd0)) &&
                           !fe_pred_out_btb_hit_c)
                        : (fe_pred_in_valid_c && fe_pred_btb_miss_w));
          ras_ovf_v  = fe_bpu_en_i && (fe_pred_ras_ovf_w || fe_sras_ovf_q);
          ftq_empty_v = !is_flush_v && (CORE_FTQ_LBUF ? (ftq_cnt_q == {FTQ_CNT_W{1'b0}})
                                                      : (dbuf_occupancy == {CORE_DBUF_CNT_W{1'b0}}));

          if (btb_miss_v)              tma_diag_ctr_q[19] <= tma_diag_ctr_q[19] + 32'd1;
          if (ras_ovf_v)               tma_diag_ctr_q[20] <= tma_diag_ctr_q[20] + 32'd1;
          if (ftq_empty_v)             tma_diag_ctr_q[21] <= tma_diag_ctr_q[21] + 32'd1;
          if (cvm_feed_starve_pulse_c) tma_diag_ctr_q[22] <= tma_diag_ctr_q[22] + 32'd1;
          if (br_rec_fire_c)           tma_diag_ctr_q[23] <= tma_diag_ctr_q[23] + 32'd1;
        end
      end
    end

    always_comb begin : comb_pack_tma_pmu
      for (int unsigned i = 0; i < 28; i++) begin
        tma_pmu_flat_o[i*32 +: 32] = tma_ctr_q[i];
      end
      for (int unsigned i = 0; i < 24; i++) begin
        tma_diag_pmu_flat_o[i*32 +: 32] = tma_diag_ctr_q[i];
      end
    end


  /* verilator lint_on PINCONNECTEMPTY */
  /* verilator lint_on UNUSEDPARAM */
endmodule : mosaic_core_tma_pmu

`default_nettype wire
