// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Chimera v3.2 -- Unified Microstate Engine: K=4/8 GPR ToS Window,
// Wrap-Safe [guest_sp] Spill/Fill, Extracted-Key Branch/Pred/Delay-Slot (C5),
// 1-Cycle Safepoint Poll, Context-Tagged 16-Entry BTC, & Architectural USTATE
// (`rtl/core/chimera/mosaic_chimera_microstate_v32.sv`)
// ============================================================================
// Seals `CN-P0-04`, `CO-P0-04`, `CO-P1-01`, `CN-P1-01`, `CN-P1-06`, AND all
// Red-Team findings (`P0-MS-1` context-tagged BTC + in-place update, `P0-MS-2`
// multi-lane spill/fill serialization + UOC-miss canonical spill/fill + paced
// step-by-step ToS flush drain, `P1-MS-3` 5b signed ToS check).
//
// Active negative-control mutant (NEVER set in shipping builds):
//   - `V32_MUTANT_CLAMP_SP_NO_TRAP`: clamps stack pointer silently on overflow
//     instead of raising `sp_trap_valid_o` (reproduces `CN-P0-04` for formal).
//
// Strictly R01 == 0, zero `$dlatch`, zero `$div/$mod`, Verilator `-Wall` and
// `slang -Werror` clean.
// ============================================================================

`ifndef MOSAIC_CHIMERA_MICROSTATE_V32_SV_
`define MOSAIC_CHIMERA_MICROSTATE_V32_SV_

`resetall
`default_nettype none

module mosaic_chimera_microstate_v32
  import mosaic_chimera_v32_pkg::*;
#(
    parameter bit          PROFILE_NANO = 1'b0,
    parameter int unsigned LANES        = PROFILE_NANO ? 1 : 4,
    parameter int unsigned K_TOS        = PROFILE_NANO ? 4 : 8,
    parameter int unsigned NUM_CKPT     = 4,
    parameter int unsigned BTC_ENTRIES  = 16,
    localparam int unsigned CKPT_W      = (NUM_CKPT <= 1) ? 1 : $clog2(NUM_CKPT),
    localparam int unsigned BTC_IDX_W   = (BTC_ENTRIES <= 1) ? 1 : $clog2(BTC_ENTRIES)
) (
    input  logic                            clk_i,
    input  logic                            rst_n_i,
    input  logic                            flush_i,
    input  logic                            advance_i              = 1'b1,

    // Context Isolation Tags (P0-MS-1: tags BTC entries to block cross-container hijack!)
    input  logic [7:0]                      pack_id_i              = 8'd0,
    input  logic [7:0]                      asid_i                 = 8'd0,
    input  logic [7:0]                      vmid_i                 = 8'd0,
    input  logic                            patch_inv_i            = 1'b0,

    // Mode & Stack Guard Configuration
    input  logic                            tos_en_i               = 1'b0,
    input  logic                            has_delay_slot_i       = 1'b0,
    input  logic                            sp_bound_en_i          = 1'b0,
    input  logic                            sp_bound_split32_i     = 1'b0,
    input  logic [63:0]                     sp_lo_bound_i          = 64'd0,
    input  logic [63:0]                     sp_hi_bound_i          = 64'd0,
    input  logic [5:0]                      guest_sp_reg_i         = 6'd2,
    input  logic [63:0]                     guest_sp_val_i         = 64'd0,
    input  logic                            guest_sp_sync_we_i     = 1'b0,

    // Architectural CSR_CHIM_USTATE Save/Restore Port (32B RTOS Context Switch)
    input  logic                            ustate_csr_we_i        = 1'b0,
    input  logic [63:0]                     ustate_csr_wdata_i     = 64'd0,
    input  logic [3:0]                      ext_upc_i              = 4'd0,
    input  logic                            ext_in_hook_seq_i      = 1'b0,
    input  logic [4:0]                      ext_hook_idx_i         = 5'd0,
    output logic [63:0]                     ustate_csr_o,

    // O(1) Branch Checkpoint Save / Restore
    input  logic                            ckpt_save_i            = 1'b0,
    input  logic [CKPT_W-1:0]               ckpt_save_id_i         = '0,
    input  logic                            ckpt_restore_i         = 1'b0,
    input  logic [CKPT_W-1:0]               ckpt_restore_id_i      = '0,

    // 1-Cycle Backward-Branch & Call Safepoint Poll
    input  logic                            safepoint_en_i         = 1'b0,
    input  logic                            irq_pend_i             = 1'b0,
    input  logic                            gc_safepoint_req_i     = 1'b0,
    input  logic                            wdt_quota_en_i         = 1'b0,
    input  logic                            wdt_reload_we_i        = 1'b0,
    input  logic [15:0]                     wdt_reload_val_i       = 16'd0,
    output logic                            safepoint_pend_o,
    output logic                            safepoint_fire_o,

    // Extracted-Key C5 Rule Matcher Config (8 programmable rules over {map_id, op_key})
    input  logic                            c5_rule_we_i           = 1'b0,
    input  logic [2:0]                      c5_rule_idx_i          = 3'd0,
    input  logic [23:0]                     c5_rule_data_i         = 24'd0,

    // External ToS flush request from dyn_engine_v32 BAILOUT_HELPER + spill/fill drain ack
    input  logic                            bail_flush_tos_req_i   = 1'b0,
    input  logic                            sf_ack_i               = 1'b1,

    // Per-Lane Inputs
    input  logic [LANES-1:0]                lane_valid_i,
    input  logic [LANES-1:0][1:0]           lane_map_id_i          = '0,
    input  logic [LANES-1:0][7:0]           lane_op_key_i          = '0,
    input  logic [LANES-1:0][2:0]           lane_tos_pop_i         = '0,
    input  logic [LANES-1:0][1:0]           lane_tos_push_i        = '0,
    input  logic [LANES-1:0]                lane_force_tos_flush_i = '0,
    input  logic [LANES-1:0]                lane_is_branch_i       = '0,
    input  logic [LANES-1:0]                lane_is_back_br_i      = '0,
    input  logic [LANES-1:0]                lane_pred_load_i       = '0,
    input  logic [LANES-1:0][2:0]           lane_pred_cnt_i        = '0,
    input  logic [LANES-1:0][7:0]           lane_pred_mask_i       = '0,
    input  logic [LANES-1:0][3:0]           lane_pred_cond_i       = '0,

    // Live ToS-Relative L1-UOC Hit Qualification & State Advance Port
    input  logic                            uoc_hit_fire_i         = 1'b0,
    input  logic [11:0]                     uoc_tos_hdr_i          = 12'd0,
    output logic                            uoc_tos_fast_ok_o,
    output logic                            uoc_tos_need_fill_o,
    output logic                            uoc_tos_need_spill_o,

    // Per-Lane Outputs
    output logic [LANES-1:0]                lane_accepted_mask_o, // P0-MS-2: exact lanes admitted this cycle
    output logic [LANES-1:0][2:0]           out_lane_tos_head_o,  // P0-TOP-3: per-lane pre-op ToS head
    output logic [LANES-1:0]                out_is_branch_o,
    output logic [LANES-1:0]                out_pred_en_o,
    output logic [LANES-1:0][3:0]           out_pred_cond_o,
    output logic [LANES-1:0]                out_pred_pol_o,
    output logic [LANES-1:0]                out_bd_slot_o,
    output logic [LANES-1:0]                out_bd_illegal_slot_o,

    // Virtual ToS Window State & Automatic Hysteresis Spill/Fill Request
    output logic [2:0]                      tos_head_o,
    output logic [3:0]                      tos_depth_o,
    output logic [63:0]                     guest_sp_cur_o,
    output logic                            spill_fill_valid_o,
    output logic                            spill_fill_is_store_o,
    output logic [5:0]                      spill_fill_reg_o,
    output logic [5:0]                      spill_fill_sp_reg_o,
    output logic [63:0]                     spill_fill_addr_o,
    output logic [3:0]                      spill_fill_cnt_o,
    output logic                            sp_trap_valid_o,
    output logic [7:0]                      sp_trap_cause_o,

    // 16-Entry Context-Tagged Hardware Block-Target Cache (BTC, CN-P1-01 & P0-MS-1)
    input  logic                            btc_inv_i              = 1'b0,
    input  logic                            btc_wr_en_i            = 1'b0,
    input  logic [63:0]                     btc_wr_src_pc_i        = 64'd0,
    input  logic [63:0]                     btc_wr_tgt_pc_i        = 64'd0,
    input  logic                            btc_lk_en_i            = 1'b0,
    input  logic [63:0]                     btc_lk_src_pc_i        = 64'd0,
    output logic                            btc_lk_hit_o,
    output logic [63:0]                     btc_lk_tgt_pc_o
);

  localparam logic [3:0] K_LIM4     = 4'(K_TOS);
  // P0-MS-2: max ToS slots flushed per cycle (1 on 1W Nano, 2 on 2L2S Omni paired store)
  localparam logic [3:0] FLUSH_STEP = PROFILE_NANO ? 4'd1 : 4'd2;

  // --------------------------------------------------------------------------
  // 1. Architectural Microstate Registers & 4-Slot O(1) Checkpoints
  // --------------------------------------------------------------------------
  logic [2:0]  tos_head_q;
  logic [3:0]  tos_depth_q;
  logic [63:0] guest_sp_q;
  logic [2:0]  pred_cnt_q;
  logic [3:0]  pred_cond_q;
  logic [7:0]  pred_mask_q;
  logic        bd_pend_q;
  logic [15:0] wdt_cnt_q;

  logic [2:0]  ckpt_tos_head_q  [0:NUM_CKPT-1];
  logic [3:0]  ckpt_tos_depth_q [0:NUM_CKPT-1];
  logic [63:0] ckpt_guest_sp_q  [0:NUM_CKPT-1];
  logic [2:0]  ckpt_pred_cnt_q  [0:NUM_CKPT-1];
  logic [3:0]  ckpt_pred_cond_q [0:NUM_CKPT-1];
  logic [7:0]  ckpt_pred_mask_q [0:NUM_CKPT-1];
  logic        ckpt_bd_pend_q   [0:NUM_CKPT-1];

  logic [23:0] c5_rules_q [0:7];

  logic [63:0] eff_sp_lo_c;
  logic [63:0] eff_sp_hi_c;
  assign eff_sp_lo_c = sp_bound_split32_i ? {32'd0, sp_lo_bound_i[31:0]}  : sp_lo_bound_i;
  assign eff_sp_hi_c = sp_bound_split32_i ? {32'd0, sp_lo_bound_i[63:32]} : sp_hi_bound_i;

  // --------------------------------------------------------------------------
  // 2. Extracted-Key C5 Matcher & Safepoint Poll
  // --------------------------------------------------------------------------
  logic [LANES-1:0] c5_br_c;
  logic [LANES-1:0] c5_back_br_c;
  logic [LANES-1:0] c5_call_ret_c;

  always_comb begin : comb_c5_match
    logic [23:0] rl;
    logic        m_ok, k_ok;
    rl            = 24'd0;
    m_ok          = 1'b0;
    k_ok          = 1'b0;
    c5_br_c       = lane_is_branch_i;
    c5_back_br_c  = lane_is_back_br_i;
    c5_call_ret_c = lane_force_tos_flush_i;
    for (int unsigned l = 0; l < LANES; l = l + 1) begin
      if (lane_valid_i[l]) begin
        for (int unsigned r = 0; r < 8; r = r + 1) begin
          rl   = c5_rules_q[r];
          m_ok = (((lane_map_id_i[l] ^ rl[20:19]) & rl[22:21]) == 2'd0);
          k_ok = (((lane_op_key_i[l] ^ rl[10:3])  & rl[18:11]) == 8'd0);
          if (rl[23] && m_ok && k_ok) begin
            c5_br_c[l]       = c5_br_c[l]       | rl[2];
            c5_back_br_c[l]  = c5_back_br_c[l]  | rl[1];
            c5_call_ret_c[l] = c5_call_ret_c[l] | rl[0];
          end
        end
      end
    end
  end

  assign out_is_branch_o  = c5_br_c;
  assign safepoint_pend_o = safepoint_en_i &&
                            (irq_pend_i || gc_safepoint_req_i || (wdt_quota_en_i && (wdt_cnt_q == 16'd0)));
  assign safepoint_fire_o = safepoint_pend_o && (|(lane_valid_i & (c5_back_br_c | c5_call_ret_c)));

  // --------------------------------------------------------------------------
  // 3. Virtual ToS Window Hysteresis Spill/Fill, UOC Canonicalization & Flush
  // --------------------------------------------------------------------------
  v32_uoc_tos_hdr_t uoc_hdr_c;
  assign uoc_hdr_c = v32_uoc_tos_hdr_t'(uoc_tos_hdr_i);

  assign uoc_tos_fast_ok_o    = !tos_en_i || v32_uoc_tos_hdr_ok(tos_depth_q, uoc_hdr_c, K_LIM4);
  assign uoc_tos_need_fill_o  = tos_en_i &&
                                (uoc_hdr_c.min_tos_depth <= K_LIM4) &&
                                (tos_depth_q < uoc_hdr_c.min_tos_depth);
  assign uoc_tos_need_spill_o = tos_en_i && !uoc_tos_need_fill_o &&
                                (tos_depth_q > 4'd0) &&
                                (uoc_hdr_c.max_tos_push_headroom <= K_LIM4) &&
                                (({1'b0, tos_depth_q} + {1'b0, uoc_hdr_c.max_tos_push_headroom}) > {1'b0, K_LIM4});

  logic [LANES-1:0] acc_mask_c;
  logic [2:0]       n_tos_head_c;
  logic [3:0]       n_tos_depth_c;
  logic [63:0]      n_guest_sp_c;
  logic             sf_valid_c;
  logic             sf_is_store_c;
  logic [5:0]       sf_reg_c;
  logic [63:0]      sf_addr_c;
  logic [3:0]       sf_cnt_c;
  logic             sp_trap_v_c;
  logic [7:0]       sp_trap_c_c;

  always_comb begin : comb_tos_window
    logic [2:0]  hd;
    logic [3:0]  dp;
    logic [63:0] sp;
    logic [3:0]  step_cnt;
    logic [6:0]  bytes7;
    logic        is_oob;
    logic [2:0]  slot_idx3;
    logic        stop_lanes;
    logic [3:0]  raw_need;
    logic [4:0]  over5;
    logic [3:0]  pop4;
    logic [3:0]  push4;
    logic [4:0]  post_dp5;
    logic [3:0]  need_f;
    logic [3:0]  need_s;

    hd            = tos_head_q;
    dp            = tos_depth_q;
    sp            = guest_sp_q;
    acc_mask_c    = '0;
    for (int unsigned l = 0; l < LANES; l = l + 1) begin
      out_lane_tos_head_o[l] = PROFILE_NANO ? {1'b0, tos_head_q[1:0]} : tos_head_q;
    end
    sf_valid_c    = 1'b0;
    sf_is_store_c = 1'b0;
    sf_reg_c      = 6'd0;
    sf_addr_c     = sp;
    sf_cnt_c      = 4'd0;
    sp_trap_v_c   = 1'b0;
    sp_trap_c_c   = V32_FAULT_NONE;
    step_cnt      = 4'd0;
    bytes7        = 7'd0;
    is_oob        = 1'b0;
    slot_idx3     = 3'd0;
    stop_lanes    = 1'b0;
    raw_need      = 4'd0;
    over5         = 5'd0;
    pop4          = 4'd0;
    push4         = 4'd0;
    post_dp5      = 5'd0;
    need_f        = 4'd0;
    need_s        = 4'd0;

    if (!tos_en_i) begin
      acc_mask_c = lane_valid_i;
    end else if ((bail_flush_tos_req_i || safepoint_fire_o) && (dp != 4'd0)) begin
      step_cnt = (dp >= FLUSH_STEP) ? FLUSH_STEP : dp;
      bytes7   = {step_cnt, 3'b000};
      is_oob   = v32_sp_spill_oob(sp_bound_en_i, sp, bytes7, eff_sp_lo_c, eff_sp_hi_c);
`ifdef V32_MUTANT_CLAMP_SP_NO_TRAP
      sf_valid_c    = 1'b1;
      sf_is_store_c = 1'b1;
      slot_idx3     = hd - dp[2:0];
      sf_reg_c      = v32_resolve_tos_reg({V32_TOS_TOK_PREFIX, slot_idx3}, 3'd0, PROFILE_NANO);
      sf_addr_c     = is_oob ? eff_sp_lo_c : (sp - 64'd8);
      sf_cnt_c      = step_cnt;
      if (sf_ack_i) begin
        sp = is_oob ? eff_sp_lo_c : (sp - {57'd0, bytes7});
        dp = dp - step_cnt;
      end
`else
      if (is_oob) begin
        sp_trap_v_c = 1'b1;
        sp_trap_c_c = V32_FAULT_STACK_OVF;
      end else begin
        sf_valid_c    = 1'b1;
        sf_is_store_c = 1'b1;
        slot_idx3     = hd - dp[2:0];
        sf_reg_c      = v32_resolve_tos_reg({V32_TOS_TOK_PREFIX, slot_idx3}, 3'd0, PROFILE_NANO);
        sf_addr_c     = sp - 64'd8;
        sf_cnt_c      = step_cnt;
        if (sf_ack_i) begin
          sp = sp - {57'd0, bytes7};
          dp = dp - step_cnt;
        end
      end
`endif
    end else if (uoc_hit_fire_i && !bail_flush_tos_req_i && !safepoint_fire_o) begin
      if (uoc_tos_fast_ok_o) begin
        hd = hd + uoc_hdr_c.net_tos_delta[2:0];
        dp = v32_uoc_tos_next_depth(dp, uoc_hdr_c, K_LIM4);
      end else if (uoc_tos_need_fill_o) begin
        raw_need = uoc_hdr_c.min_tos_depth - dp;
        step_cnt = (raw_need >= FLUSH_STEP) ? FLUSH_STEP : raw_need;
        bytes7   = {step_cnt, 3'b000};
        is_oob   = v32_sp_fill_oob(sp_bound_en_i, sp, bytes7, eff_sp_lo_c, eff_sp_hi_c);
        if (is_oob) begin
          sp_trap_v_c = 1'b1;
          sp_trap_c_c = V32_FAULT_STACK_UDF;
        end else begin
          sf_valid_c    = 1'b1;
          sf_is_store_c = 1'b0;
          slot_idx3     = hd - dp[2:0] - 3'd1;
          sf_reg_c      = v32_resolve_tos_reg({V32_TOS_TOK_PREFIX, slot_idx3}, 3'd0, PROFILE_NANO);
          sf_addr_c     = sp;
          sf_cnt_c      = step_cnt;
          if (sf_ack_i) begin
            sp = sp + {57'd0, bytes7};
            dp = dp + step_cnt;
          end
        end
      end else if (uoc_tos_need_spill_o) begin
        over5    = ({1'b0, dp} + {1'b0, uoc_hdr_c.max_tos_push_headroom}) - {1'b0, K_LIM4};
        step_cnt = (over5 >= {1'b0, FLUSH_STEP}) ? FLUSH_STEP : over5[3:0];
        if (step_cnt > dp) begin
          step_cnt = dp;
        end
        bytes7   = {step_cnt, 3'b000};
        is_oob   = v32_sp_spill_oob(sp_bound_en_i, sp, bytes7, eff_sp_lo_c, eff_sp_hi_c);
`ifdef V32_MUTANT_CLAMP_SP_NO_TRAP
        sf_valid_c    = 1'b1;
        sf_is_store_c = 1'b1;
        slot_idx3     = hd - dp[2:0];
        sf_reg_c      = v32_resolve_tos_reg({V32_TOS_TOK_PREFIX, slot_idx3}, 3'd0, PROFILE_NANO);
        sf_addr_c     = is_oob ? eff_sp_lo_c : (sp - 64'd8);
        sf_cnt_c      = step_cnt;
        if (sf_ack_i) begin
          sp = is_oob ? eff_sp_lo_c : (sp - {57'd0, bytes7});
          dp = dp - step_cnt;
        end
`else
        if (is_oob) begin
          sp_trap_v_c = 1'b1;
          sp_trap_c_c = V32_FAULT_STACK_OVF;
        end else begin
          sf_valid_c    = 1'b1;
          sf_is_store_c = 1'b1;
          slot_idx3     = hd - dp[2:0];
          sf_reg_c      = v32_resolve_tos_reg({V32_TOS_TOK_PREFIX, slot_idx3}, 3'd0, PROFILE_NANO);
          sf_addr_c     = sp - 64'd8;
          sf_cnt_c      = step_cnt;
          if (sf_ack_i) begin
            sp = sp - {57'd0, bytes7};
            dp = dp - step_cnt;
          end
        end
`endif
      end else begin
        // Malformed UOC header (min_tos_depth > K or headroom > K): fail-closed!
        sp_trap_v_c = 1'b1;
        sp_trap_c_c = V32_FAULT_STACK_OVF;
      end
    end else begin
      for (int unsigned l = 0; l < LANES; l = l + 1) begin
        if (lane_valid_i[l] && !stop_lanes && !sp_trap_v_c) begin
          pop4  = {1'b0, lane_tos_pop_i[l]};
          push4 = {2'b00, lane_tos_push_i[l]};

          if (c5_call_ret_c[l] && (dp != 4'd0)) begin
            // P0-TOP-4: If older lanes already admitted this cycle, emit them alone first
            // so lane `l` triggers its ToS flush cleanly next cycle with zero double-count!
            stop_lanes = 1'b1;
            if (acc_mask_c == '0) begin
              step_cnt = (dp >= FLUSH_STEP) ? FLUSH_STEP : dp;
              bytes7   = {step_cnt, 3'b000};
              is_oob   = v32_sp_spill_oob(sp_bound_en_i, sp, bytes7, eff_sp_lo_c, eff_sp_hi_c);
`ifdef V32_MUTANT_CLAMP_SP_NO_TRAP
              sf_valid_c    = 1'b1;
              sf_is_store_c = 1'b1;
              slot_idx3     = hd - dp[2:0];
              sf_reg_c      = v32_resolve_tos_reg({V32_TOS_TOK_PREFIX, slot_idx3}, 3'd0, PROFILE_NANO);
              sf_addr_c     = is_oob ? eff_sp_lo_c : (sp - 64'd8);
              sf_cnt_c      = step_cnt;
              if (sf_ack_i) begin
                sp = is_oob ? eff_sp_lo_c : (sp - {57'd0, bytes7});
                dp = dp - step_cnt;
              end
`else
              if (is_oob) begin
                sp_trap_v_c = 1'b1;
                sp_trap_c_c = V32_FAULT_STACK_OVF;
              end else begin
                sf_valid_c    = 1'b1;
                sf_is_store_c = 1'b1;
                slot_idx3     = hd - dp[2:0];
                sf_reg_c      = v32_resolve_tos_reg({V32_TOS_TOK_PREFIX, slot_idx3}, 3'd0, PROFILE_NANO);
                sf_addr_c     = sp - 64'd8;
                sf_cnt_c      = step_cnt;
                if (sf_ack_i) begin
                  sp = sp - {57'd0, bytes7};
                  dp = dp - step_cnt;
                end
              end
`endif
            end
          end else if (pop4 > K_LIM4) begin
            // Fail-closed: single uop cannot pop more than K_TOS window capacity
            stop_lanes = 1'b1;
            if (acc_mask_c == '0) begin
              sp_trap_v_c = 1'b1;
              sp_trap_c_c = V32_FAULT_STACK_UDF;
            end
          end else if (dp < pop4) begin
            stop_lanes = 1'b1;
            if (acc_mask_c == '0) begin
              need_f     = pop4 - dp;
              step_cnt   = (need_f >= FLUSH_STEP) ? FLUSH_STEP : need_f;
              bytes7     = {step_cnt, 3'b000};
              is_oob     = v32_sp_fill_oob(sp_bound_en_i, sp, bytes7, eff_sp_lo_c, eff_sp_hi_c);
              if (is_oob) begin
                sp_trap_v_c = 1'b1;
                sp_trap_c_c = V32_FAULT_STACK_UDF;
              end else begin
                sf_valid_c    = 1'b1;
                sf_is_store_c = 1'b0;
                slot_idx3     = hd - dp[2:0] - 3'd1;
                sf_reg_c      = v32_resolve_tos_reg({V32_TOS_TOK_PREFIX, slot_idx3}, 3'd0, PROFILE_NANO);
                sf_addr_c     = sp;
                sf_cnt_c      = step_cnt;
                if (sf_ack_i) begin
                  sp = sp + {57'd0, bytes7};
                  dp = dp + step_cnt;
                end
              end
            end
          end else begin
            post_dp5 = ({1'b0, dp} - {1'b0, pop4}) + {1'b0, push4};
            if (post_dp5 > {1'b0, K_LIM4}) begin
              stop_lanes = 1'b1;
              if (acc_mask_c == '0) begin
                need_s     = 4'(post_dp5 - {1'b0, K_LIM4});
                step_cnt   = (need_s >= FLUSH_STEP) ? FLUSH_STEP : need_s;
                if (step_cnt > dp) begin
                  step_cnt = dp;
                end
                bytes7     = {step_cnt, 3'b000};
                is_oob     = v32_sp_spill_oob(sp_bound_en_i, sp, bytes7, eff_sp_lo_c, eff_sp_hi_c);
                if (step_cnt == 4'd0) begin
                  sp_trap_v_c = 1'b1;
                  sp_trap_c_c = V32_FAULT_STACK_OVF;
                end else begin
`ifdef V32_MUTANT_CLAMP_SP_NO_TRAP
                  sf_valid_c    = 1'b1;
                  sf_is_store_c = 1'b1;
                  slot_idx3     = hd - dp[2:0];
                  sf_reg_c      = v32_resolve_tos_reg({V32_TOS_TOK_PREFIX, slot_idx3}, 3'd0, PROFILE_NANO);
                  sf_addr_c     = is_oob ? eff_sp_lo_c : (sp - 64'd8);
                  sf_cnt_c      = step_cnt;
                  if (sf_ack_i) begin
                    sp = is_oob ? eff_sp_lo_c : (sp - {57'd0, bytes7});
                    dp = dp - step_cnt;
                  end
`else
                  if (is_oob) begin
                    sp_trap_v_c = 1'b1;
                    sp_trap_c_c = V32_FAULT_STACK_OVF;
                  end else begin
                    sf_valid_c    = 1'b1;
                    sf_is_store_c = 1'b1;
                    slot_idx3     = hd - dp[2:0];
                    sf_reg_c      = v32_resolve_tos_reg({V32_TOS_TOK_PREFIX, slot_idx3}, 3'd0, PROFILE_NANO);
                    sf_addr_c     = sp - 64'd8;
                    sf_cnt_c      = step_cnt;
                    if (sf_ack_i) begin
                      sp = sp - {57'd0, bytes7};
                      dp = dp - step_cnt;
                    end
                  end
`endif
                end
              end
            end else begin
              // P0-TOP-3: record exact pre-op head for lane `l` before advancing `hd`!
              out_lane_tos_head_o[l] = PROFILE_NANO ? {1'b0, hd[1:0]} : hd;
              acc_mask_c[l]          = 1'b1;
              dp                     = post_dp5[3:0];
              hd                     = hd - pop4[2:0] + push4[2:0];
            end
          end
        end
      end
    end

    if (PROFILE_NANO) begin
      hd[2] = 1'b0;
    end

    n_tos_head_c  = hd;
    n_tos_depth_c = dp;
    n_guest_sp_c  = sp;
  end

  assign lane_accepted_mask_o  = acc_mask_c;
  assign tos_head_o            = tos_head_q;
  assign tos_depth_o           = tos_depth_q;
  assign guest_sp_cur_o        = guest_sp_q;
  assign spill_fill_valid_o    = sf_valid_c;
  assign spill_fill_is_store_o = sf_is_store_c;
  assign spill_fill_reg_o      = sf_reg_c;
  assign spill_fill_sp_reg_o   = guest_sp_reg_i;
  assign spill_fill_addr_o     = sf_addr_c;
  assign spill_fill_cnt_o      = sf_cnt_c;
  assign sp_trap_valid_o       = sp_trap_v_c;
  assign sp_trap_cause_o       = sp_trap_c_c;

  // --------------------------------------------------------------------------
  // 4. Predicate Shift Register & Delay-Slot Evaluation (Strictly on Admitted Lanes!)
  // --------------------------------------------------------------------------
  logic [2:0] n_pred_cnt_c;
  logic [3:0] n_pred_cond_c;
  logic [7:0] n_pred_mask_c;
  logic       n_bd_pend_c;

  function automatic logic [7:0] mask_pred_bits(input logic [7:0] m, input logic [2:0] cnt);
    logic [7:0] res;
    res = 8'd0;
    for (int unsigned b = 0; b < 8; b = b + 1) begin
      if (4'(b) < {1'b0, cnt}) begin
        res[b] = m[b];
      end
    end
    return res;
  endfunction

  always_comb begin : comb_pred_bd
    logic [2:0] pcnt;
    logic [3:0] pcond;
    logic [7:0] pmask;
    logic       bdp;

    pcnt  = pred_cnt_q;
    pcond = pred_cond_q;
    pmask = pred_mask_q;
    bdp   = bd_pend_q;

    out_pred_en_o         = '0;
    out_pred_cond_o       = '0;
    out_pred_pol_o        = '0;
    out_bd_slot_o         = '0;
    out_bd_illegal_slot_o = '0;

    for (int unsigned l = 0; l < LANES; l = l + 1) begin
      if (acc_mask_c[l]) begin
        if (lane_pred_load_i[l]) begin
          pcnt  = lane_pred_cnt_i[l];
          pcond = (lane_pred_cnt_i[l] == 3'd0) ? 4'd0 : lane_pred_cond_i[l];
          pmask = mask_pred_bits(lane_pred_mask_i[l], lane_pred_cnt_i[l]);
        end else if (pcnt != 3'd0) begin
          out_pred_en_o[l]   = 1'b1;
          out_pred_cond_o[l] = pcond;
          out_pred_pol_o[l]  = pmask[0];
          pcnt               = pcnt - 3'd1;
          pmask              = {1'b0, pmask[7:1]};
          if (pcnt == 3'd0) begin
            pcond = 4'd0;
            pmask = 8'd0;
          end
        end

        if (has_delay_slot_i) begin
          if (bdp) begin
            out_bd_slot_o[l] = 1'b1;
            if (c5_br_c[l]) begin
              out_bd_illegal_slot_o[l] = 1'b1;
            end
            bdp = 1'b0;
          end else if (c5_br_c[l]) begin
            bdp = 1'b1;
          end
        end else begin
          bdp = 1'b0;
        end
      end
    end

    n_pred_cnt_c  = pcnt;
    n_pred_cond_c = pcond;
    n_pred_mask_c = pmask;
    n_bd_pend_c   = bdp;
  end

  v32_chim_ustate_t ustate_out_c;
  always_comb begin : comb_ustate_pack
    ustate_out_c                 = '0;
    ustate_out_c.upc             = ext_upc_i;
    ustate_out_c.pred_cnt        = pred_cnt_q;
    ustate_out_c.pred_cond       = pred_cond_q;
    ustate_out_c.pred_mask       = pred_mask_q;
    ustate_out_c.tos_head        = tos_head_q;
    ustate_out_c.tos_depth       = tos_depth_q;
    ustate_out_c.bd_pend         = bd_pend_q;
    ustate_out_c.in_hook_seq     = ext_in_hook_seq_i;
    ustate_out_c.active_hook_idx = ext_hook_idx_i;
  end
  assign ustate_csr_o = ustate_out_c;

  // --------------------------------------------------------------------------
  // 5. 16-Entry Context-Tagged Hardware Block-Target Cache (BTC, P0-MS-1!)
  // --------------------------------------------------------------------------
  logic [23:0] cur_ctx_tag_c;
  assign cur_ctx_tag_c = {vmid_i, asid_i, pack_id_i};

  logic [BTC_ENTRIES-1:0]       btc_valid_q;
  logic [BTC_ENTRIES-1:0][23:0] btc_ctx_q;
  logic [BTC_ENTRIES-1:0][63:0] btc_src_q;
  logic [BTC_ENTRIES-1:0][63:0] btc_tgt_q;
  logic [BTC_IDX_W-1:0]         btc_wr_ptr_q;

  always_comb begin : comb_btc_lk
    btc_lk_hit_o    = 1'b0;
    btc_lk_tgt_pc_o = 64'd0;
    if (btc_lk_en_i) begin
      for (int unsigned i = 0; i < BTC_ENTRIES; i = i + 1) begin
        if (!btc_lk_hit_o && btc_valid_q[i] &&
            (btc_ctx_q[i] == cur_ctx_tag_c) &&
            (btc_src_q[i] == btc_lk_src_pc_i)) begin
          btc_lk_hit_o    = 1'b1;
          btc_lk_tgt_pc_o = btc_tgt_q[i];
        end
      end
    end
  end

  // --------------------------------------------------------------------------
  // 6. Sequential Microstate, Checkpoint, C5 Rule, WDT, & BTC Updates
  // --------------------------------------------------------------------------
  always_ff @(posedge clk_i) begin : ff_microstate
    if (!rst_n_i) begin
      tos_head_q   <= 3'd0;
      tos_depth_q  <= 4'd0;
      guest_sp_q   <= 64'd0;
      pred_cnt_q   <= 3'd0;
      pred_cond_q  <= 4'd0;
      pred_mask_q  <= 8'd0;
      bd_pend_q    <= 1'b0;
      wdt_cnt_q    <= 16'hFFFF;
      btc_valid_q  <= '0;
      btc_wr_ptr_q <= '0;
      for (int unsigned r = 0; r < 8; r = r + 1) begin
        c5_rules_q[r] <= 24'd0;
      end
    end else begin
      if (c5_rule_we_i) begin
        c5_rules_q[c5_rule_idx_i] <= c5_rule_data_i;
      end

      if (wdt_reload_we_i) begin
        wdt_cnt_q <= wdt_reload_val_i;
      end else if (wdt_quota_en_i && (wdt_cnt_q != 16'd0)) begin
        wdt_cnt_q <= wdt_cnt_q - 16'd1;
      end

      // P0-MS-1: BTC invalidates on btc_inv_i or patch_inv_i, and updates matching entries in place!
      if (btc_inv_i || patch_inv_i) begin
        btc_valid_q  <= '0;
        btc_wr_ptr_q <= '0;
      end else if (btc_wr_en_i) begin
        logic                hit_exist;
        logic [BTC_IDX_W-1:0] hit_idx;
        hit_exist = 1'b0;
        hit_idx   = btc_wr_ptr_q;
        for (int unsigned i = 0; i < BTC_ENTRIES; i = i + 1) begin
          if (!hit_exist && btc_valid_q[i] &&
              (btc_ctx_q[i] == cur_ctx_tag_c) &&
              (btc_src_q[i] == btc_wr_src_pc_i)) begin
            hit_exist = 1'b1;
            hit_idx   = BTC_IDX_W'(i);
          end
        end
        btc_valid_q[hit_idx] <= 1'b1;
        btc_ctx_q[hit_idx]   <= cur_ctx_tag_c;
        btc_src_q[hit_idx]   <= btc_wr_src_pc_i;
        btc_tgt_q[hit_idx]   <= btc_wr_tgt_pc_i;
        if (!hit_exist) begin
          btc_wr_ptr_q <= btc_wr_ptr_q + BTC_IDX_W'(1);
        end
      end

      if (ckpt_save_i) begin
        ckpt_tos_head_q[ckpt_save_id_i]  <= advance_i ? n_tos_head_c  : tos_head_q;
        ckpt_tos_depth_q[ckpt_save_id_i] <= advance_i ? n_tos_depth_c : tos_depth_q;
        ckpt_guest_sp_q[ckpt_save_id_i]  <= advance_i ? n_guest_sp_c  : guest_sp_q;
        ckpt_pred_cnt_q[ckpt_save_id_i]  <= advance_i ? n_pred_cnt_c  : pred_cnt_q;
        ckpt_pred_cond_q[ckpt_save_id_i] <= advance_i ? n_pred_cond_c : pred_cond_q;
        ckpt_pred_mask_q[ckpt_save_id_i] <= advance_i ? n_pred_mask_c : pred_mask_q;
        ckpt_bd_pend_q[ckpt_save_id_i]   <= advance_i ? n_bd_pend_c   : bd_pend_q;
      end

      if (ustate_csr_we_i) begin
        /* verilator lint_off UNUSEDSIGNAL */
        v32_chim_ustate_t uw;
        /* verilator lint_on UNUSEDSIGNAL */
        uw          = v32_chim_ustate_t'(ustate_csr_wdata_i);
        tos_head_q  <= PROFILE_NANO ? {1'b0, uw.tos_head[1:0]} : uw.tos_head;
        tos_depth_q <= (uw.tos_depth <= K_LIM4) ? uw.tos_depth : K_LIM4;
        pred_cnt_q  <= uw.pred_cnt;
        pred_cond_q <= (uw.pred_cnt == 3'd0) ? 4'd0 : uw.pred_cond;
        pred_mask_q <= mask_pred_bits(uw.pred_mask, uw.pred_cnt);
        bd_pend_q   <= uw.bd_pend;
      end else if (ckpt_restore_i) begin
        tos_head_q  <= ckpt_tos_head_q[ckpt_restore_id_i];
        tos_depth_q <= ckpt_tos_depth_q[ckpt_restore_id_i];
        guest_sp_q  <= ckpt_guest_sp_q[ckpt_restore_id_i];
        pred_cnt_q  <= ckpt_pred_cnt_q[ckpt_restore_id_i];
        pred_cond_q <= ckpt_pred_cond_q[ckpt_restore_id_i];
        pred_mask_q <= ckpt_pred_mask_q[ckpt_restore_id_i];
        bd_pend_q   <= ckpt_bd_pend_q[ckpt_restore_id_i];
      end else if (flush_i) begin
        pred_cnt_q  <= 3'd0;
        pred_cond_q <= 4'd0;
        pred_mask_q <= 8'd0;
        bd_pend_q   <= 1'b0;
      end else if (advance_i && !sp_trap_v_c) begin
        tos_head_q  <= n_tos_head_c;
        tos_depth_q <= n_tos_depth_c;
        guest_sp_q  <= n_guest_sp_c;
        pred_cnt_q  <= n_pred_cnt_c;
        pred_cond_q <= n_pred_cond_c;
        pred_mask_q <= n_pred_mask_c;
        bd_pend_q   <= n_bd_pend_c;
      end

      if (guest_sp_sync_we_i) begin
        guest_sp_q <= guest_sp_val_i;
      end
    end
  end

endmodule : mosaic_chimera_microstate_v32

`default_nettype wire
`endif // MOSAIC_CHIMERA_MICROSTATE_V32_SV_
