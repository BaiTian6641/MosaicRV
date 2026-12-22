// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Chimera v3.2 -- Formal Verification Harness for Suite 2:
//   1. Width-Agnostic Elastic Uop Queue (`mosaic_chimera_elastic_q_v32`) across
//      1W/1.5W/2W (`IN=2,OUT=1`), 4W (`IN=4,OUT=4`), and 8W Pod (`IN=4,OUT=8`)
//      proving ZERO dropped uops, ZERO duplicated uops, strict FIFO order
//      under arbitrary `accept_cnt_i` (`CN-P0-03` & `CO-P0-06` closed!).
//   2. Virtual ToS Window & Stack Conservation (`mosaic_chimera_microstate_v32`)
//      on BOTH Nano (`K=4`, `FLUSH_STEP=1`) and Omni (`K=8`, `FLUSH_STEP=2`):
//      exact `MemStack ++ RegWindow` conservation across cold ops, paced
//      hysteresis spill/fill with arbitrary `sf_ack_i`, ABI/bailout flushes,
//      and UOC fast/spill/fill; strict 65-bit wrap-safe `CSR_CHIM_SP_BOUND`
//      overflow & underflow traps (`CN-P0-04` closed!); and `I09` zero
//      PRF/ROB/epoch fields in ToS-relative UOC lines!
// ============================================================================

`default_nettype none

module elastic_q_checker #(
    parameter int unsigned IN_W    = 4,
    parameter int unsigned OUT_W   = 4,
    parameter int unsigned Q_DEPTH = 8,
    parameter int unsigned UOP_W   = 16,
    parameter int unsigned PC_W    = 8,
    parameter int unsigned META_W  = 4,
    localparam int unsigned OUT_CNT_W = $clog2(OUT_W + 1),
    localparam int unsigned OCC_W     = $clog2(Q_DEPTH + 1),
    localparam int unsigned PTR_W     = $clog2(Q_DEPTH)
) (
    input  logic                        clk_i,
    input  logic                        rst_n_i,
    input  logic                        flush_i,
    input  logic [IN_W-1:0]             in_valid_i,
    input  logic [IN_W-1:0][UOP_W-1:0]  in_uop_i,
    input  logic [IN_W-1:0][PC_W-1:0]   in_pc_i,
    input  logic [IN_W-1:0][META_W-1:0] in_meta_i,
    input  logic [OUT_CNT_W-1:0]        accept_cnt_i
);
  logic                        in_ready_o;
  logic [OUT_W-1:0]            out_valid_o;
  logic [OUT_CNT_W-1:0]        out_avail_cnt_o;
  logic [OUT_W-1:0][UOP_W-1:0] out_uop_o;
  logic [OUT_W-1:0][PC_W-1:0]  out_pc_o;
  logic [OUT_W-1:0][META_W-1:0] out_meta_o;
  logic [OCC_W-1:0]            occ_o;
  logic                        empty_o;
  logic                        full_o;

  mosaic_chimera_elastic_q_v32 #(
      .IN_W    (IN_W),
      .OUT_W   (OUT_W),
      .Q_DEPTH (Q_DEPTH),
      .UOP_W   (UOP_W),
      .PC_W    (PC_W),
      .META_W  (META_W)
  ) dut (
      .clk_i           (clk_i),
      .rst_n_i         (rst_n_i),
      .flush_i         (flush_i),
      .in_valid_i      (in_valid_i),
      .in_uop_i        (in_uop_i),
      .in_pc_i         (in_pc_i),
      .in_meta_i       (in_meta_i),
      .in_ready_o      (in_ready_o),
      .accept_cnt_i    (accept_cnt_i),
      .out_valid_o     (out_valid_o),
      .out_avail_cnt_o (out_avail_cnt_o),
      .out_uop_o       (out_uop_o),
      .out_pc_o        (out_pc_o),
      .out_meta_o      (out_meta_o),
      .occ_o           (occ_o),
      .empty_o         (empty_o),
      .full_o          (full_o)
  );

  // Independent Golden FIFO Reference Model
  reg [UOP_W-1:0]  ref_uop_q  [0:Q_DEPTH-1];
  reg [PC_W-1:0]   ref_pc_q   [0:Q_DEPTH-1];
  reg [META_W-1:0] ref_meta_q [0:Q_DEPTH-1];
  reg [PTR_W-1:0]  ref_rd_q;
  reg [PTR_W-1:0]  ref_wr_q;
  reg [OCC_W-1:0]  ref_occ_q;
  reg [15:0]       ref_pushed_tot_q;
  reg [15:0]       ref_popped_tot_q;
  reg              cov_saw_full_q;
  reg              cov_saw_wrap_q;

  logic [OUT_CNT_W-1:0] ref_avail_c;
  logic [OUT_CNT_W-1:0] ref_pop_c;
  logic [OCC_W-1:0]     ref_push_c;

  always_comb begin
    int unsigned cnt;
    cnt = 0;
    for (int unsigned i = 0; i < IN_W; i = i + 1) begin
      if (in_valid_i[i]) cnt = cnt + 1;
    end
    ref_push_c  = in_ready_o ? OCC_W'(cnt) : '0;
    ref_avail_c = (ref_occ_q >= OCC_W'(OUT_W)) ? OUT_CNT_W'(OUT_W) : OUT_CNT_W'(ref_occ_q);
    ref_pop_c   = (accept_cnt_i <= ref_avail_c) ? accept_cnt_i : ref_avail_c;
  end

  always @(posedge clk_i) begin
    if (!rst_n_i || flush_i) begin
      ref_rd_q         <= '0;
      ref_wr_q         <= '0;
      ref_occ_q        <= '0;
      ref_pushed_tot_q <= 16'd0;
      ref_popped_tot_q <= 16'd0;
      if (!rst_n_i) begin
        cov_saw_full_q <= 1'b0;
        cov_saw_wrap_q <= 1'b0;
      end
    end else begin
      int unsigned dst;
      dst = 0;
      if (in_ready_o) begin
        for (int unsigned i = 0; i < IN_W; i = i + 1) begin
          if (in_valid_i[i]) begin
            ref_uop_q[ref_wr_q + PTR_W'(dst)]  <= in_uop_i[i];
            ref_pc_q[ref_wr_q + PTR_W'(dst)]   <= in_pc_i[i];
            ref_meta_q[ref_wr_q + PTR_W'(dst)] <= in_meta_i[i];
            dst = dst + 1;
          end
        end
      end
      if (({1'b0, ref_wr_q} + {1'b0, PTR_W'(ref_push_c)}) >= (PTR_W+1)'(Q_DEPTH)) begin
        cov_saw_wrap_q <= 1'b1;
      end
      ref_wr_q         <= ref_wr_q + PTR_W'(ref_push_c);
      ref_rd_q         <= ref_rd_q + PTR_W'(ref_pop_c);
      ref_occ_q        <= ref_occ_q + ref_push_c - OCC_W'(ref_pop_c);
      ref_pushed_tot_q <= ref_pushed_tot_q + 16'(ref_push_c);
      ref_popped_tot_q <= ref_popped_tot_q + 16'(ref_pop_c);
      if (full_o) cov_saw_full_q <= 1'b1;
    end
  end

  always @(posedge clk_i) begin
    if (rst_n_i) begin
      // Core structural & conservation invariants
      assert(ref_occ_q <= OCC_W'(Q_DEPTH));
      assert(occ_o == ref_occ_q);
      assert(dut.rd_ptr_q == ref_rd_q);
      assert(dut.wr_ptr_q == ref_wr_q);
      assert((ref_wr_q - ref_rd_q) == ref_occ_q[PTR_W-1:0]);
      assert(empty_o == (ref_occ_q == '0));
      assert(full_o  == (ref_occ_q == OCC_W'(Q_DEPTH)));
      assert(in_ready_o == (ref_occ_q <= OCC_W'(Q_DEPTH - IN_W)));
      assert(out_avail_cnt_o == ref_avail_c);
      assert((ref_pushed_tot_q - ref_popped_tot_q) == 16'(occ_o));

      // Exact per-slot FIFO order & zero corruption across all live slots
      for (int unsigned j = 0; j < Q_DEPTH; j = j + 1) begin
        if (OCC_W'(j) < ref_occ_q) begin
          logic [PTR_W-1:0] sidx;
          sidx = ref_rd_q + PTR_W'(j);
          assert(dut.q_uop_q[sidx]  == ref_uop_q[sidx]);
          assert(dut.q_pc_q[sidx]   == ref_pc_q[sidx]);
          assert(dut.q_meta_q[sidx] == ref_meta_q[sidx]);
        end
      end

      // Exact consumer lane visibility (0..OUT_W-1)
      for (int unsigned k = 0; k < OUT_W; k = k + 1) begin
        logic [PTR_W-1:0] ridx;
        ridx = ref_rd_q + PTR_W'(k);
        assert(out_valid_o[k] == (OUT_CNT_W'(k) < ref_avail_c));
        if (OUT_CNT_W'(k) < ref_avail_c) begin
          assert(out_uop_o[k]  == ref_uop_q[ridx]);
          assert(out_pc_o[k]   == ref_pc_q[ridx]);
          assert(out_meta_o[k] == ref_meta_q[ridx]);
        end
      end

`ifdef FORMAL_COVER
      if (OUT_W >= 2) begin
        cover(!flush_i && (ref_avail_c >= 2) && (accept_cnt_i > 0) &&
              (accept_cnt_i < ref_avail_c) && in_ready_o && (|in_valid_i));
      end else begin
        cover(!flush_i && (ref_occ_q >= 2) && (accept_cnt_i == 1'b1) &&
              in_ready_o && (&in_valid_i));
      end
      cover(cov_saw_full_q && cov_saw_wrap_q && empty_o && (ref_popped_tot_q >= 16'(Q_DEPTH)));
`endif
    end
  end
endmodule

module tos_microstate_checker
  import mosaic_chimera_v32_pkg::*;
#(
    parameter bit          PROFILE_NANO = 1'b1,
    parameter int unsigned K_TOS        = PROFILE_NANO ? 4 : 8
) (
    input  logic        clk_i,
    input  logic        rst_n_i,
    input  logic        flush_i,
    input  logic        advance_i,
    input  logic        sf_ack_i,
    input  logic        bail_flush_tos_req_i,
    input  logic        tos_en_i,
    input  logic        sp_bound_en_i,
    input  logic        sp_bound_split32_i,
    input  logic [63:0] sp_lo_bound_i,
    input  logic [63:0] sp_hi_bound_i,
    input  logic [63:0] guest_sp_val_i,
    input  logic        guest_sp_sync_we_i,
    input  logic        lane_valid_i,
    input  logic [2:0]  lane_tos_pop_i,
    input  logic [1:0]  lane_tos_push_i,
    input  logic        lane_force_tos_flush_i,
    input  logic        uoc_hit_fire_i,
    input  logic [11:0] uoc_tos_hdr_i,
    input  logic [5:0]  probe_tos_tok_i
);
  localparam logic [3:0] K_LIM4     = 4'(K_TOS);
  localparam logic [3:0] FLUSH_STEP = PROFILE_NANO ? 4'd1 : 4'd2;

  logic [63:0] ustate_csr_o;
  logic        safepoint_pend_o, safepoint_fire_o;
  logic        uoc_tos_fast_ok_o, uoc_tos_need_fill_o, uoc_tos_need_spill_o;
  logic [0:0]  lane_accepted_mask_o;
  logic [0:0]  out_is_branch_o, out_pred_en_o, out_pred_pol_o, out_bd_slot_o, out_bd_illegal_slot_o;
  logic [0:0][3:0] out_pred_cond_o;
  logic [2:0]  tos_head_o;
  logic [3:0]  tos_depth_o;
  logic [63:0] guest_sp_cur_o;
  logic        spill_fill_valid_o, spill_fill_is_store_o;
  logic [5:0]  spill_fill_reg_o, spill_fill_sp_reg_o;
  logic [63:0] spill_fill_addr_o;
  logic [3:0]  spill_fill_cnt_o;
  logic        sp_trap_valid_o;
  logic [7:0]  sp_trap_cause_o;
  logic        btc_lk_hit_o;
  logic [63:0] btc_lk_tgt_pc_o;

  mosaic_chimera_microstate_v32 #(
      .PROFILE_NANO (PROFILE_NANO),
      .LANES        (1),
      .K_TOS        (K_TOS),
      .NUM_CKPT     (2),
      .BTC_ENTRIES  (4)
  ) dut (
      .clk_i                  (clk_i),
      .rst_n_i                (rst_n_i),
      .flush_i                (flush_i),
      .advance_i              (advance_i),
      .sf_ack_i               (sf_ack_i),
      .bail_flush_tos_req_i   (bail_flush_tos_req_i),
      .vmid_i                 (8'd0),
      .asid_i                 (8'd0),
      .pack_id_i              (8'd1),
      .tos_en_i               (tos_en_i),
      .has_delay_slot_i       (1'b0),
      .sp_bound_en_i          (sp_bound_en_i),
      .sp_bound_split32_i     (sp_bound_split32_i),
      .sp_lo_bound_i          (sp_lo_bound_i),
      .sp_hi_bound_i          (sp_hi_bound_i),
      .guest_sp_reg_i         (6'd2),
      .guest_sp_val_i         (guest_sp_val_i),
      .guest_sp_sync_we_i     (guest_sp_sync_we_i),
      .ustate_csr_we_i        (1'b0),
      .ustate_csr_wdata_i     (64'd0),
      .ext_upc_i              (4'd0),
      .ext_in_hook_seq_i      (1'b0),
      .ext_hook_idx_i         (5'd0),
      .ustate_csr_o           (ustate_csr_o),
      .ckpt_save_i            (1'b0),
      .ckpt_save_id_i         (1'b0),
      .ckpt_restore_i         (1'b0),
      .ckpt_restore_id_i      (1'b0),
      .safepoint_en_i         (1'b0),
      .irq_pend_i             (1'b0),
      .gc_safepoint_req_i     (1'b0),
      .wdt_quota_en_i         (1'b0),
      .wdt_reload_we_i        (1'b0),
      .wdt_reload_val_i       (16'd0),
      .safepoint_pend_o       (safepoint_pend_o),
      .safepoint_fire_o       (safepoint_fire_o),
      .c5_rule_we_i           (1'b0),
      .c5_rule_idx_i          (3'd0),
      .c5_rule_data_i         (24'd0),
      .lane_valid_i           (lane_valid_i),
      .lane_map_id_i          (2'd0),
      .lane_op_key_i          (8'd0),
      .lane_tos_pop_i         (lane_tos_pop_i),
      .lane_tos_push_i        (lane_tos_push_i),
      .lane_force_tos_flush_i (lane_force_tos_flush_i),
      .lane_is_branch_i       (1'b0),
      .lane_is_back_br_i      (1'b0),
      .lane_pred_load_i       (1'b0),
      .lane_pred_cnt_i        (3'd0),
      .lane_pred_mask_i       (8'd0),
      .lane_pred_cond_i       (4'd0),
      .uoc_hit_fire_i         (uoc_hit_fire_i),
      .uoc_tos_hdr_i          (uoc_tos_hdr_i),
      .uoc_tos_fast_ok_o      (uoc_tos_fast_ok_o),
      .uoc_tos_need_fill_o    (uoc_tos_need_fill_o),
      .uoc_tos_need_spill_o   (uoc_tos_need_spill_o),
      .lane_accepted_mask_o   (lane_accepted_mask_o),
      .out_is_branch_o        (out_is_branch_o),
      .out_pred_en_o          (out_pred_en_o),
      .out_pred_cond_o        (out_pred_cond_o),
      .out_pred_pol_o         (out_pred_pol_o),
      .out_bd_slot_o          (out_bd_slot_o),
      .out_bd_illegal_slot_o  (out_bd_illegal_slot_o),
      .tos_head_o             (tos_head_o),
      .tos_depth_o            (tos_depth_o),
      .guest_sp_cur_o         (guest_sp_cur_o),
      .spill_fill_valid_o     (spill_fill_valid_o),
      .spill_fill_is_store_o  (spill_fill_is_store_o),
      .spill_fill_reg_o       (spill_fill_reg_o),
      .spill_fill_sp_reg_o    (spill_fill_sp_reg_o),
      .spill_fill_addr_o      (spill_fill_addr_o),
      .spill_fill_cnt_o       (spill_fill_cnt_o),
      .sp_trap_valid_o        (sp_trap_valid_o),
      .sp_trap_cause_o        (sp_trap_cause_o),
      .btc_inv_i              (1'b0),
      .btc_wr_en_i            (1'b0),
      .btc_wr_src_pc_i        (64'd0),
      .btc_wr_tgt_pc_i        (64'd0),
      .btc_lk_en_i            (1'b0),
      .btc_lk_src_pc_i        (64'd0),
      .btc_lk_hit_o           (btc_lk_hit_o),
      .btc_lk_tgt_pc_o        (btc_lk_tgt_pc_o)
  );

  // Independent Architectural Stack Conservation & Bounds Checker
  reg        prev_step_valid_q;
  reg        prev_trapped_q;
  reg [63:0] prev_arch_top_q;
  reg [63:0] prev_exp_arch_top_q;
  reg [3:0]  prev_tos_depth_q;
  reg [2:0]  prev_tos_head_q;
  reg [63:0] prev_guest_sp_q;
  reg        cov_saw_spill_q;
  reg        cov_saw_fill_q;

  wire [63:0] cur_arch_top_c = guest_sp_cur_o - {57'd0, tos_depth_o, 3'b000};
  wire [63:0] eff_lo_c       = sp_bound_split32_i ? {32'd0, sp_lo_bound_i[31:0]}  : sp_lo_bound_i;
  wire [63:0] eff_hi_raw_c   = sp_bound_split32_i ? {32'd0, sp_lo_bound_i[63:32]} : sp_hi_bound_i;
  wire [63:0] eff_hi_c       = (eff_hi_raw_c == 64'd0) ? 64'hFFFF_FFFF_FFFF_FFFF : eff_hi_raw_c;
  v32_uoc_tos_hdr_t hdr_c;
  assign hdr_c = v32_uoc_tos_hdr_t'(uoc_tos_hdr_i);

  always @(posedge clk_i) begin
    if (!rst_n_i) begin
      prev_step_valid_q   <= 1'b0;
      prev_trapped_q      <= 1'b0;
      prev_arch_top_q     <= 64'd0;
      prev_exp_arch_top_q <= 64'd0;
      prev_tos_depth_q    <= 4'd0;
      prev_tos_head_q     <= 3'd0;
      prev_guest_sp_q     <= 64'd0;
      cov_saw_spill_q     <= 1'b0;
      cov_saw_fill_q      <= 1'b0;
    end else begin
      // ----------------------------------------------------------------------
      // P1: Bounded ToS Window & Architectural GPR Mapping (I09)
      // ----------------------------------------------------------------------
      assert(tos_depth_o <= K_LIM4);
      for (int unsigned cr = 0; cr < 8; cr = cr + 1) begin
        assert(dut.c5_rules_q[cr] == 24'd0);
      end
      if (PROFILE_NANO) begin
        assert(tos_head_o[2] == 1'b0);
      end
      // I09: ToS-relative UOC header is strictly 12b (zero PRF/ROB/epoch fields!)
      assert($bits(v32_uoc_tos_hdr_t) == 12);
      // I09: Any ToS-relative token 6'b111_xxx maps strictly to arch GPR x28..31 / x24..31
      if (probe_tos_tok_i[5:3] == V32_TOS_TOK_PREFIX) begin
        logic [5:0] resolved_r;
        resolved_r = v32_resolve_tos_reg(probe_tos_tok_i, tos_head_o, PROFILE_NANO);
        if (PROFILE_NANO) begin
          assert((resolved_r >= 6'd28) && (resolved_r <= 6'd31));
        end else begin
          assert((resolved_r >= 6'd24) && (resolved_r <= 6'd31));
        end
      end
      if (spill_fill_valid_o) begin
        if (PROFILE_NANO) begin
          assert((spill_fill_reg_o >= 6'd28) && (spill_fill_reg_o <= 6'd31));
        end else begin
          assert((spill_fill_reg_o >= 6'd24) && (spill_fill_reg_o <= 6'd31));
        end
      end

      // ----------------------------------------------------------------------
      // P2: 5-Bit Wrap-Safe ToS-Relative UOC Qualification (CO-P0-04 / P1-MS-3)
      // ----------------------------------------------------------------------
      if (tos_en_i) begin
        logic signed [4:0] ref_d_sum;
        logic              exp_fast_ok;
        ref_d_sum   = $signed({1'b0, tos_depth_o}) + $signed({hdr_c.net_tos_delta[3], hdr_c.net_tos_delta});
        exp_fast_ok = (tos_depth_o >= hdr_c.min_tos_depth) &&
                      (({1'b0, tos_depth_o} + {1'b0, hdr_c.max_tos_push_headroom}) <= {1'b0, K_LIM4}) &&
                      (ref_d_sum >= 5'sd0) && (ref_d_sum <= $signed({1'b0, K_LIM4}));
        assert(uoc_tos_fast_ok_o == exp_fast_ok);
        assert(!(uoc_tos_fast_ok_o && (uoc_tos_need_fill_o || uoc_tos_need_spill_o)));
        assert(!(uoc_tos_need_fill_o && uoc_tos_need_spill_o));
      end

      // ----------------------------------------------------------------------
      // P3: Strict 65-Bit Wrap-Safe CSR_CHIM_SP_BOUND Overflow & Underflow Trap
      //     (Kills V32_MUTANT_CLAMP_SP_NO_TRAP / CN-P0-04!)
      // ----------------------------------------------------------------------
      if (tos_en_i && sp_bound_en_i) begin
        if (bail_flush_tos_req_i && (tos_depth_o != 4'd0)) begin
          logic [3:0]  step;
          logic [6:0]  fbytes;
          logic [64:0] fsub65;
          logic        exp_ovf;
          step    = (tos_depth_o >= FLUSH_STEP) ? FLUSH_STEP : tos_depth_o;
          fbytes  = {step, 3'b000};
          fsub65  = {1'b0, guest_sp_cur_o} - {58'd0, fbytes};
          exp_ovf = fsub65[64] || (fsub65[63:0] < eff_lo_c) || (guest_sp_cur_o > eff_hi_c);
          if (exp_ovf) begin
            assert(sp_trap_valid_o && (sp_trap_cause_o == V32_FAULT_STACK_OVF));
            assert(!spill_fill_valid_o);
          end else begin
            assert(!sp_trap_valid_o);
            assert(spill_fill_valid_o && spill_fill_is_store_o);
            assert(spill_fill_cnt_o == step);
            assert(lane_accepted_mask_o == 1'b0);
          end
        end else if (uoc_hit_fire_i && !bail_flush_tos_req_i) begin
          if (!uoc_tos_fast_ok_o && uoc_tos_need_fill_o) begin
            logic [3:0]  need_f, step;
            logic [6:0]  ibytes;
            logic [64:0] iadd65;
            logic        exp_udf;
            need_f  = hdr_c.min_tos_depth - tos_depth_o;
            step    = (need_f >= FLUSH_STEP) ? FLUSH_STEP : need_f;
            ibytes  = {step, 3'b000};
            iadd65  = {1'b0, guest_sp_cur_o} + {58'd0, ibytes};
            exp_udf = iadd65[64] || (iadd65[63:0] > eff_hi_c) || (guest_sp_cur_o < eff_lo_c);
            if (exp_udf) begin
              assert(sp_trap_valid_o && (sp_trap_cause_o == V32_FAULT_STACK_UDF));
              assert(!spill_fill_valid_o);
            end else begin
              assert(!sp_trap_valid_o);
              assert(spill_fill_valid_o && !spill_fill_is_store_o);
            end
          end else if (!uoc_tos_fast_ok_o && uoc_tos_need_spill_o) begin
            logic [4:0]  over5;
            logic [3:0]  step;
            logic [6:0]  sbytes;
            logic [64:0] ssub65;
            logic        exp_ovf;
            over5   = ({1'b0, tos_depth_o} + {1'b0, hdr_c.max_tos_push_headroom}) - {1'b0, K_LIM4};
            step    = (over5 >= {1'b0, FLUSH_STEP}) ? FLUSH_STEP : over5[3:0];
            if (step > tos_depth_o) step = tos_depth_o;
            sbytes  = {step, 3'b000};
            ssub65  = {1'b0, guest_sp_cur_o} - {58'd0, sbytes};
            exp_ovf = ssub65[64] || (ssub65[63:0] < eff_lo_c) || (guest_sp_cur_o > eff_hi_c);
            if (exp_ovf) begin
              assert(sp_trap_valid_o && (sp_trap_cause_o == V32_FAULT_STACK_OVF));
              assert(!spill_fill_valid_o);
            end else begin
              assert(!sp_trap_valid_o);
              assert(spill_fill_valid_o && spill_fill_is_store_o);
            end
          end
        end else if (lane_valid_i && !bail_flush_tos_req_i) begin
          logic [3:0] pop4, push4;
          pop4  = {1'b0, lane_tos_pop_i};
          push4 = {2'b00, lane_tos_push_i};
          if (lane_force_tos_flush_i && (tos_depth_o != 4'd0)) begin
            logic [3:0]  step;
            logic [6:0]  fbytes;
            logic [64:0] fsub65;
            logic        exp_ovf;
            step    = (tos_depth_o >= FLUSH_STEP) ? FLUSH_STEP : tos_depth_o;
            fbytes  = {step, 3'b000};
            fsub65  = {1'b0, guest_sp_cur_o} - {58'd0, fbytes};
            exp_ovf = fsub65[64] || (fsub65[63:0] < eff_lo_c) || (guest_sp_cur_o > eff_hi_c);
            assert(lane_accepted_mask_o == 1'b0);
            if (exp_ovf) begin
              assert(sp_trap_valid_o && (sp_trap_cause_o == V32_FAULT_STACK_OVF));
              assert(!spill_fill_valid_o);
            end else begin
              assert(!sp_trap_valid_o);
              assert(spill_fill_valid_o && spill_fill_is_store_o);
              assert(spill_fill_cnt_o == step);
            end
          end else if (pop4 > K_LIM4) begin
            assert(sp_trap_valid_o && (sp_trap_cause_o == V32_FAULT_STACK_UDF));
            assert(!spill_fill_valid_o);
            assert(lane_accepted_mask_o == 1'b0);
          end else if (tos_depth_o < pop4) begin
            logic [3:0]  need_f, step;
            logic [6:0]  ibytes;
            logic [64:0] iadd65;
            logic        exp_udf;
            need_f  = pop4 - tos_depth_o;
            step    = (need_f >= FLUSH_STEP) ? FLUSH_STEP : need_f;
            ibytes  = {step, 3'b000};
            iadd65  = {1'b0, guest_sp_cur_o} + {58'd0, ibytes};
            exp_udf = iadd65[64] || (iadd65[63:0] > eff_hi_c) || (guest_sp_cur_o < eff_lo_c);
            assert(lane_accepted_mask_o == 1'b0);
            if (exp_udf) begin
              assert(sp_trap_valid_o && (sp_trap_cause_o == V32_FAULT_STACK_UDF));
              assert(!spill_fill_valid_o);
            end else begin
              assert(!sp_trap_valid_o);
              assert(spill_fill_valid_o && !spill_fill_is_store_o);
              assert(spill_fill_cnt_o == step);
            end
          end else if (({1'b0, tos_depth_o} - {1'b0, pop4} + {1'b0, push4}) > {1'b0, K_LIM4}) begin
            logic [3:0]  need_s, step;
            logic [6:0]  sbytes;
            logic [64:0] ssub65;
            logic        exp_ovf;
            need_s  = 4'(({1'b0, tos_depth_o} - {1'b0, pop4} + {1'b0, push4}) - {1'b0, K_LIM4});
            step    = (need_s >= FLUSH_STEP) ? FLUSH_STEP : need_s;
            sbytes  = {step, 3'b000};
            ssub65  = {1'b0, guest_sp_cur_o} - {58'd0, sbytes};
            exp_ovf = ssub65[64] || (ssub65[63:0] < eff_lo_c) || (guest_sp_cur_o > eff_hi_c);
            assert(lane_accepted_mask_o == 1'b0);
            if (exp_ovf) begin
              assert(sp_trap_valid_o && (sp_trap_cause_o == V32_FAULT_STACK_OVF));
              assert(!spill_fill_valid_o);
            end else begin
              assert(!sp_trap_valid_o);
              assert(spill_fill_valid_o && spill_fill_is_store_o);
              assert(spill_fill_cnt_o == step);
            end
          end else begin
            assert(!sp_trap_valid_o);
            assert(!spill_fill_valid_o);
            assert(lane_accepted_mask_o == 1'b1);
          end
        end
      end

      // ----------------------------------------------------------------------
      // P4: Exact Architectural Stack Conservation (`MemStack ++ RegWindow`)
      //     Across Cold Ops, Paced Spill/Fill, Stalled sf_ack_i, & UOC Hits!
      // ----------------------------------------------------------------------
      if (prev_step_valid_q) begin
        if (prev_trapped_q) begin
          assert(tos_depth_o    == prev_tos_depth_q);
          assert(tos_head_o     == prev_tos_head_q);
          assert(guest_sp_cur_o == prev_guest_sp_q);
          assert(cur_arch_top_c == prev_arch_top_q);
        end else begin
          assert(cur_arch_top_c == prev_exp_arch_top_q);
        end
      end

      prev_tos_depth_q <= tos_depth_o;
      prev_tos_head_q  <= tos_head_o;
      prev_guest_sp_q  <= guest_sp_cur_o;
      prev_arch_top_q  <= cur_arch_top_c;
      prev_trapped_q   <= sp_trap_valid_o;

      if (tos_en_i && advance_i && !flush_i && !guest_sp_sync_we_i) begin
        if (bail_flush_tos_req_i && (tos_depth_o != 4'd0)) begin
          // Paced ToS flush conserves MemStack ++ RegWindow identically!
          prev_step_valid_q   <= 1'b1;
          prev_exp_arch_top_q <= cur_arch_top_c;
        end else if (uoc_hit_fire_i && !bail_flush_tos_req_i) begin
          if (uoc_tos_fast_ok_o) begin
            prev_step_valid_q   <= 1'b1;
            prev_exp_arch_top_q <= cur_arch_top_c - ({{60{hdr_c.net_tos_delta[3]}}, hdr_c.net_tos_delta} << 3);
          end else begin
            // UOC canonical spill/fill conserves MemStack ++ RegWindow identically!
            prev_step_valid_q   <= 1'b1;
            prev_exp_arch_top_q <= cur_arch_top_c;
          end
        end else if (lane_accepted_mask_o[0]) begin
          // Admitted cold op changes arch stack by exactly +8*pop - 8*push!
          prev_step_valid_q   <= 1'b1;
          prev_exp_arch_top_q <= cur_arch_top_c + ({61'd0, lane_tos_pop_i} << 3) - ({62'd0, lane_tos_push_i} << 3);
        end else begin
          // Held lane doing paced spill/fill (or idle) conserves MemStack ++ RegWindow!
          prev_step_valid_q   <= 1'b1;
          prev_exp_arch_top_q <= cur_arch_top_c;
        end
      end else begin
        prev_step_valid_q <= 1'b0;
      end

      if (spill_fill_valid_o && spill_fill_is_store_o)  cov_saw_spill_q <= 1'b1;
      if (spill_fill_valid_o && !spill_fill_is_store_o) cov_saw_fill_q  <= 1'b1;

`ifdef FORMAL_COVER
      cover(cov_saw_spill_q && cov_saw_fill_q && !sp_trap_valid_o);
      cover(tos_en_i && sp_bound_en_i && sp_trap_valid_o && (sp_trap_cause_o == V32_FAULT_STACK_OVF));
      cover(tos_en_i && sp_bound_en_i && sp_trap_valid_o && (sp_trap_cause_o == V32_FAULT_STACK_UDF));
      cover(tos_en_i && uoc_hit_fire_i && uoc_tos_fast_ok_o && hdr_c.net_tos_delta[3]);
      cover(tos_en_i && bail_flush_tos_req_i && (tos_depth_o == K_LIM4) && spill_fill_valid_o);
`endif
    end
  end
endmodule

module elastic_q_and_tos_v32_tb
  import mosaic_chimera_v32_pkg::*;
(
    input  logic        clk_i,
    input  logic        rst_n_i,
    input  logic        flush_i,

    // Elastic queue 1W/2W stimulus (IN=2, OUT=1, Q=4)
    input  logic [1:0]        eq1_in_valid_i,
    input  logic [1:0][15:0]  eq1_in_uop_i,
    input  logic [1:0][7:0]   eq1_in_pc_i,
    input  logic [1:0][3:0]   eq1_in_meta_i,
    input  logic [0:0]        eq1_accept_cnt_i,

    // Elastic queue 4W stimulus (IN=4, OUT=4, Q=8)
    input  logic [3:0]        eq4_in_valid_i,
    input  logic [3:0][15:0]  eq4_in_uop_i,
    input  logic [3:0][7:0]   eq4_in_pc_i,
    input  logic [3:0][3:0]   eq4_in_meta_i,
    input  logic [2:0]        eq4_accept_cnt_i,

    // Elastic queue 8W Pod stimulus (IN=4, OUT=8, Q=8)
    input  logic [3:0]        eq8_in_valid_i,
    input  logic [3:0][15:0]  eq8_in_uop_i,
    input  logic [3:0][7:0]   eq8_in_pc_i,
    input  logic [3:0][3:0]   eq8_in_meta_i,
    input  logic [3:0]        eq8_accept_cnt_i,

    // Microstate ToS stimulus (Nano K=4 & Omni K=8)
    input  logic        ms_advance_i,
    input  logic        ms_sf_ack_i,
    input  logic        ms_bail_flush_tos_req_i,
    input  logic        ms_tos_en_i,
    input  logic        ms_sp_bound_en_i,
    input  logic        ms_sp_bound_split32_i,
    input  logic [63:0] ms_sp_lo_bound_i,
    input  logic [63:0] ms_sp_hi_bound_i,
    input  logic [63:0] ms_guest_sp_val_i,
    input  logic        ms_guest_sp_sync_we_i,
    input  logic        ms_lane_valid_i,
    input  logic [2:0]  ms_lane_tos_pop_i,
    input  logic [1:0]  ms_lane_tos_push_i,
    input  logic        ms_lane_force_tos_flush_i,
    input  logic        ms_uoc_hit_fire_i,
    input  logic [11:0] ms_uoc_tos_hdr_i,
    input  logic [5:0]  ms_probe_tos_tok_i
);
  reg f_init_done = 1'b0;
  always @(posedge clk_i) begin
    f_init_done <= 1'b1;
    if (!f_init_done) begin
      assume(!rst_n_i);
    end
  end

  elastic_q_checker #(.IN_W(2), .OUT_W(1), .Q_DEPTH(4)) u_chk_1w2w (
      .clk_i        (clk_i),
      .rst_n_i      (rst_n_i),
      .flush_i      (flush_i),
      .in_valid_i   (eq1_in_valid_i),
      .in_uop_i     (eq1_in_uop_i),
      .in_pc_i      (eq1_in_pc_i),
      .in_meta_i    (eq1_in_meta_i),
      .accept_cnt_i (eq1_accept_cnt_i)
  );

  elastic_q_checker #(.IN_W(4), .OUT_W(4), .Q_DEPTH(8)) u_chk_4w (
      .clk_i        (clk_i),
      .rst_n_i      (rst_n_i),
      .flush_i      (flush_i),
      .in_valid_i   (eq4_in_valid_i),
      .in_uop_i     (eq4_in_uop_i),
      .in_pc_i      (eq4_in_pc_i),
      .in_meta_i    (eq4_in_meta_i),
      .accept_cnt_i (eq4_accept_cnt_i)
  );

  elastic_q_checker #(.IN_W(4), .OUT_W(8), .Q_DEPTH(8)) u_chk_8w (
      .clk_i        (clk_i),
      .rst_n_i      (rst_n_i),
      .flush_i      (flush_i),
      .in_valid_i   (eq8_in_valid_i),
      .in_uop_i     (eq8_in_uop_i),
      .in_pc_i      (eq8_in_pc_i),
      .in_meta_i    (eq8_in_meta_i),
      .accept_cnt_i (eq8_accept_cnt_i)
  );

  tos_microstate_checker #(.PROFILE_NANO(1'b1), .K_TOS(4)) u_tos_nano (
      .clk_i                  (clk_i),
      .rst_n_i                (rst_n_i),
      .flush_i                (flush_i),
      .advance_i              (ms_advance_i),
      .sf_ack_i               (ms_sf_ack_i),
      .bail_flush_tos_req_i   (ms_bail_flush_tos_req_i),
      .tos_en_i               (ms_tos_en_i),
      .sp_bound_en_i          (ms_sp_bound_en_i),
      .sp_bound_split32_i     (ms_sp_bound_split32_i),
      .sp_lo_bound_i          (ms_sp_lo_bound_i),
      .sp_hi_bound_i          (ms_sp_hi_bound_i),
      .guest_sp_val_i         (ms_guest_sp_val_i),
      .guest_sp_sync_we_i     (ms_guest_sp_sync_we_i),
      .lane_valid_i           (ms_lane_valid_i),
      .lane_tos_pop_i         (ms_lane_tos_pop_i),
      .lane_tos_push_i        (ms_lane_tos_push_i),
      .lane_force_tos_flush_i (ms_lane_force_tos_flush_i),
      .uoc_hit_fire_i         (ms_uoc_hit_fire_i),
      .uoc_tos_hdr_i          (ms_uoc_tos_hdr_i),
      .probe_tos_tok_i        (ms_probe_tos_tok_i)
  );

  tos_microstate_checker #(.PROFILE_NANO(1'b0), .K_TOS(8)) u_tos_omni (
      .clk_i                  (clk_i),
      .rst_n_i                (rst_n_i),
      .flush_i                (flush_i),
      .advance_i              (ms_advance_i),
      .sf_ack_i               (ms_sf_ack_i),
      .bail_flush_tos_req_i   (ms_bail_flush_tos_req_i),
      .tos_en_i               (ms_tos_en_i),
      .sp_bound_en_i          (ms_sp_bound_en_i),
      .sp_bound_split32_i     (ms_sp_bound_split32_i),
      .sp_lo_bound_i          (ms_sp_lo_bound_i),
      .sp_hi_bound_i          (ms_sp_hi_bound_i),
      .guest_sp_val_i         (ms_guest_sp_val_i),
      .guest_sp_sync_we_i     (ms_guest_sp_sync_we_i),
      .lane_valid_i           (ms_lane_valid_i),
      .lane_tos_pop_i         (ms_lane_tos_pop_i),
      .lane_tos_push_i        (ms_lane_tos_push_i),
      .lane_force_tos_flush_i (ms_lane_force_tos_flush_i),
      .uoc_hit_fire_i         (ms_uoc_hit_fire_i),
      .uoc_tos_hdr_i          (ms_uoc_tos_hdr_i),
      .probe_tos_tok_i        (ms_probe_tos_tok_i)
  );
endmodule

`default_nettype wire
