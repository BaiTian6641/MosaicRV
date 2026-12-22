// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// formal/w27_271a_w2_hold.sv -- Formal Proof of W2-MCU `g_inj_w1` (DEC_W=1)
//
// Proves directly on the REAL production `w2_chimera_mcu_top.sv` elaborated
// with `MOSAIC_DECODE_WIDTH == 1` (with lightweight formal protocol stubs for
// `mosaic_chimera_nano_mcu_fe` and `mosaic_core`) that:
//   1. `w2_geom_match_o == 0` when `MOSAIC_DECODE_WIDTH == 1`.
//   2. Every non-flushed 2-uop nano emission delivers EXACTLY uop0 on Beat 0
//      and EXACTLY uop1 on Beat 1 with matching guest PC (zero drop!).
//   3. Zero duplicate commit of uop0 or uop1 across arbitrary `core_inj_ready`
//      backpressure, `chim_xcmd_valid_i` pauses, `flush`, `trap`, or `br_redir`.
//   4. Valid/payload stability under core backpressure (`inj_valid && !ready`).
//   5. Flush / trap / branch-redirect / mode-exit immediately suppresses
//      pending uop1 injection and releases nano cleanly without re-emitting uop0.
//   6. 0-uop fold acks nano in 1 cycle with zero core injection.
//   7. 1-uop emission delivers uop0 in 1 beat and never sets pending hold.
// ============================================================================

`default_nettype none

// Lightweight formal contract stub for `mosaic_chimera_nano_mcu_fe`
// Models exact FSM_EMIT protocol of rtl/core/chimera/mosaic_chimera_nano_mcu_fe.sv:1169-1316
module mosaic_chimera_nano_mcu_fe #(
    parameter int unsigned XLEN                 = 64,
    parameter int unsigned EMIT_W               = 2,
    parameter int unsigned UOC_ENTRIES          = 32,
    parameter int unsigned CSTACK_DEPTH         = 16,
    parameter bit          USE_ICS55_HARD_SRAM  = 1'b0,
    parameter bit          USE_IHP130_HARD_SRAM = 1'b0,
    parameter bit          ICG_EN               = 1'b1
) (
    input  logic                     clk_i,
    input  logic                     rst_ni,
    input  logic                     dft_scan_en_i,
    input  logic [7:0]               mode_key_i,
    input  logic [31:0]              hw_caps_i,
    input  logic [1:0]               cfg_lock_i,
    input  logic                     macro_inflight_i,
    output logic                     native_bypass_o,
    output logic                     warm_clk_en_o,
    input  logic                     cfg_valid_i,
    output logic                     cfg_ready_o,
    input  logic [1:0]               cfg_op_i,
    input  logic [7:0]               cfg_idx_i,
    input  logic [63:0]              cfg_data_i,
    output logic                     cfg_reject_o,
    input  logic                     xcmd_valid_i,
    output logic                     xcmd_ready_o,
    input  logic [2:0]               xcmd_op_i,
    input  logic [63:0]              xcmd_arg_i,
    output logic                     xcmd_ok_o,
    output logic                     xcmd_reject_o,
    output logic [7:0]               xcmd_fault_code_o,
    output logic [2:0]               pack_state_o,
    output logic                     active_valid_o,
    output logic [31:0]              active_pack_hash_o,
    output logic [7:0]               decode_epoch_o,
    output logic [31:0]              crc32c_live_o,
    output logic [15:0]              cfg_wr_cnt_o,
    input  logic                     guest_req_valid_i,
    output logic                     guest_req_ready_o,
    input  logic [63:0]              guest_pc_i,
    input  logic [63:0]              guest_bytes_i,
    input  logic                     branch_cond_i,
    input  logic                     cstack_flush_i,
    output logic                     emit_valid_o,
    input  logic                     emit_ready_i,
    output logic [1:0]               emit_count_o,
    output logic [EMIT_W*32-1:0]     emit_bits_o,
    output logic [63:0]              emit_guest_pc_o,
    output logic [3:0]               emit_guest_len_o,
    output logic [63:0]              emit_next_guest_pc_o,
    output logic                     emit_is_cstack_o,
    output logic                     emit_cstack_taken_o,
    output logic                     emit_is_vec128_o,
    output logic                     emit_is_mem_o,
    output logic [3:0]               emit_mem_sz_o,
    output logic                     emit_uoc_hit_o,
    output logic [4:0]               cstack_depth_o,
    output logic [39:0]              cstack_top_pc_o,
    output logic [5:0]               cstack_top_meta_o,
    input  logic [63:0]              linmem_base_i,
    input  logic [63:0]              linmem_limit_i,
    input  logic                     linmem_check_valid_i,
    input  logic [63:0]              linmem_eff_off_i,
    input  logic [31:0]              linmem_static_off_i,
    input  logic [3:0]               linmem_access_sz_i,
    output logic                     linmem_oob_trap_o,
    output logic [63:0]              linmem_host_addr_o,
    output logic                     trap_valid_o,
    output logic [7:0]               trap_cause_o,
    output logic [63:0]              trap_pc_o,
    output logic [31:0]              pmu_uoc_hits_o,
    output logic [31:0]              pmu_uoc_misses_o,
    output logic [31:0]              pmu_cstack_ops_o,
    output logic [31:0]              pmu_oob_traps_o
);
  wire        sym_launch = w27_271a_w2_hold.sym_launch_i;
  wire [1:0]  sym_cnt    = w27_271a_w2_hold.sym_cnt_i;
  wire [63:0] sym_bits   = w27_271a_w2_hold.sym_bits_i;
  wire [63:0] sym_gpc    = w27_271a_w2_hold.sym_gpc_i;

  logic        fsm_emit_q;
  logic [1:0]  cnt_q;
  logic [63:0] bits_q;
  logic [63:0] gpc_q;
  logic        active_q;

  assign native_bypass_o = (mode_key_i == 8'd0);
  assign active_valid_o  = active_q;
  assign pack_state_o    = active_q ? 3'd3 : 3'd0;
  assign warm_clk_en_o   = !native_bypass_o;
  assign guest_req_ready_o = !fsm_emit_q && active_q && !native_bypass_o;

  assign emit_valid_o    = (!native_bypass_o) && fsm_emit_q;
  assign emit_count_o    = cnt_q;
  assign emit_bits_o     = bits_q[EMIT_W*32-1:0];
  assign emit_guest_pc_o = gpc_q;

  // Constant-0 unused telemetry
  assign cfg_ready_o = 1'b1; assign cfg_reject_o = 1'b0;
  assign xcmd_ready_o = 1'b1; assign xcmd_ok_o = 1'b1;
  assign xcmd_reject_o = 1'b0; assign xcmd_fault_code_o = 8'd0;
  assign active_pack_hash_o = 32'd0; assign decode_epoch_o = 8'd1;
  assign crc32c_live_o = 32'd0; assign cfg_wr_cnt_o = 16'd0;
  assign emit_guest_len_o = 4'd1; assign emit_next_guest_pc_o = gpc_q + 64'd1;
  assign emit_is_cstack_o = 1'b0; assign emit_cstack_taken_o = 1'b0;
  assign emit_is_vec128_o = 1'b0; assign emit_is_mem_o = 1'b0;
  assign emit_mem_sz_o = 4'd0; assign emit_uoc_hit_o = 1'b0;
  assign cstack_depth_o = 5'd0; assign cstack_top_pc_o = 40'd0; assign cstack_top_meta_o = 6'd0;
  assign linmem_oob_trap_o = 1'b0; assign linmem_host_addr_o = 64'd0;
  assign trap_valid_o = 1'b0; assign trap_cause_o = 8'd0; assign trap_pc_o = 64'd0;
  assign pmu_uoc_hits_o = 32'd0; assign pmu_uoc_misses_o = 32'd0;
  assign pmu_cstack_ops_o = 32'd0; assign pmu_oob_traps_o = 32'd0;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      fsm_emit_q <= 1'b0;
      cnt_q      <= 2'd0;
      bits_q     <= 64'd0;
      gpc_q      <= 64'd0;
      active_q   <= 1'b1;
    end else begin
      if (xcmd_valid_i) begin
        // Exact destructive xcmd semantics matching mosaic_chimera_nano_mcu_fe.sv:
        // XCMD_LEAVE(5) -> fsm IDLE (active stays); XCMD_INVALIDATE(6)/STAGE(1) -> fsm IDLE & inactive;
        // Other xcmds -> ignore emit_ready_i and keep fsm_emit_q unchanged!
        if (xcmd_op_i == 3'd5) begin
          fsm_emit_q <= 1'b0;
        end else if ((xcmd_op_i == 3'd6) || (xcmd_op_i == 3'd1)) begin
          fsm_emit_q <= 1'b0;
          active_q   <= 1'b0;
        end else if (xcmd_op_i == 3'd3) begin
          active_q   <= 1'b1;
        end
      end else if (!native_bypass_o) begin
        if (fsm_emit_q) begin
          if (emit_ready_i) begin
            fsm_emit_q <= 1'b0;
          end
        end else if (active_q && sym_launch && (sym_cnt <= 2'd2)) begin
          fsm_emit_q <= 1'b1;
          cnt_q      <= sym_cnt;
          bits_q     <= sym_bits;
          gpc_q      <= sym_gpc;
        end
      end
    end
  end
endmodule

// Lightweight formal contract stub for `mosaic_core`
module mosaic_core #(
    parameter int unsigned HART_ID                 = 0,
    parameter logic [63:0] RESET_PC                = 64'h8000_0000,
    parameter bit          VEC_ENABLE              = 1'b1,
    parameter int unsigned BR_CKPTS                = 4,
    parameter bit          VEC_COMPACT_PIPE128     = 1'b1,
    parameter bit          GENERATE_UNCONV         = 1'b0,
    parameter bit          PMM_PMLEN16_EN          = 1'b0,
    parameter bit          ENABLE_PG16K            = 1'b0,
    parameter bit          L1_REG_DOUT_EN          = 1'b0,
    parameter bit          ICG_EN                  = 1'b1,
    parameter bit          ZTSO_OBS_EXPORT         = 1'b0,
    parameter bit          ENABLE_W22_CSRS         = 1'b0,
    parameter bit          ENABLE_AUX6_RENAME      = 1'b0,
    parameter bit          ENABLE_CHIMERA_VM_FETCH = 1'b0,
    parameter int unsigned CORE_NUM_THREADS        = 1,
    parameter bit          SYNC_PRED_SRAM          = 1'b0,
    parameter bit          ENABLE_TILE_L0          = 1'b0,
    parameter bit          USE_ICS55_HARD_SRAM     = 1'b0,
    parameter bit          OMNI_EN                 = 1'b0,
    parameter bit          CHIMERA_NANO_EN         = 1'b0,
    parameter bit          WARM_ONLY_EN            = 1'b0,
    localparam int unsigned XLEN     = mosaic_cfg_pkg::MOSAIC_XLEN,
    localparam int unsigned FETCH_N  = mosaic_cfg_pkg::MOSAIC_FETCH_OUTSTANDING,
    localparam int unsigned REQ_ID_W = (FETCH_N <= 1) ? 1 : $clog2(FETCH_N),
    localparam int unsigned ROB_N    = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES,
    localparam int unsigned EPOCH_W  = (ROB_N <= 1) ? 2 : ($clog2(ROB_N) + 1),
    localparam int unsigned RET_N    = mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH,
    localparam int unsigned DEC_W    = mosaic_cfg_pkg::MOSAIC_DECODE_WIDTH,
    localparam int unsigned GRP_W    = (DEC_W <= 1) ? 1 : $clog2(DEC_W + 1),
    localparam int unsigned CTL_W    = $bits(mosaic_pkg::decode_ctl_t)
) (
    input  logic                        clk,
    input  logic                        rst,
    input  logic                        fab_dyn_i,
    input  logic [1:0]                  fab_sched_mode_i,
    input  logic                        cache_en_i,
    input  logic                        loc_llb_en_i,
    input  logic                        loc_pf_en_i,
    input  logic [1:0]                  loc_pf_conf_thresh_i,
    input  logic                        loc_snoop_all_i,
    input  logic                        lane_quota_req_i,
    input  logic [4:0]                  lane_quota_val_i,
    input  logic                        vec_coalesce_dis_i,
    output logic                        imem_req_valid,
    output mosaic_uop_pkg::mem_req_t    imem_req,
    input  logic                        imem_req_ready,
    output logic [REQ_ID_W-1:0]         imem_req_id,
    output logic [EPOCH_W-1:0]          imem_req_epoch,
    input  logic                        imem_rsp_valid,
    output logic                        imem_rsp_ready,
    input  mosaic_uop_pkg::mem_rsp_t    imem_rsp,
    input  logic [REQ_ID_W-1:0]         imem_rsp_id,
    input  logic [EPOCH_W-1:0]          imem_rsp_epoch,
    input  logic [2:0]                  imem_rsp_len,
    output logic                        dmem_req_valid,
    output logic                        dmem_req_dirty_wb,
    output mosaic_uop_pkg::mem_req_t    dmem_req,
    input  logic                        dmem_req_ready,
    input  logic                        dmem_rsp_valid,
    output logic                        dmem_rsp_ready,
    input  mosaic_uop_pkg::mem_rsp_t    dmem_rsp,
    input  logic                        ext_write_valid,
    input  logic [63:0]                 ext_write_addr,
    input  logic [3:0]                  ext_write_bytes,
    input  logic                        ext_write_line_i,
    output logic [RET_N-1:0]            ev_valid,
    output logic [RET_N-1:0]            ev_trap,
    output logic [RET_N*64-1:0]         ev_seq,
    output logic [RET_N*XLEN-1:0]       ev_pc,
    output logic [RET_N*3-1:0]          ev_len,
    output logic [RET_N*32-1:0]         ev_insn,
    output logic [RET_N*8-1:0]          ev_id,
    output logic [RET_N-1:0]            ev_reg_we,
    output logic [RET_N*5-1:0]          ev_rd,
    output logic [RET_N*XLEN-1:0]       ev_value,
    output logic [RET_N-1:0]            ev_store,
    output logic [RET_N*XLEN-1:0]       ev_store_addr,
    output logic [RET_N*XLEN-1:0]       ev_store_data,
    output logic [RET_N*4-1:0]          ev_store_size,
    output logic [RET_N-1:0]            ev_csr_we,
    output logic [RET_N*12-1:0]         ev_csr_addr,
    output logic [RET_N*XLEN-1:0]       ev_csr_value,
    output logic [RET_N*XLEN-1:0]       ev_trap_cause,
    output logic [RET_N*XLEN-1:0]       ev_trap_tval,
    output logic [31:0]                 o_commit_ctr,
    output logic [31:0]                 o_cycle_ctr,
    input  logic                        irq_soft_i,
    input  logic                        irq_timer_i,
    input  logic                        irq_ext_i,
    input  logic                        irq_seip_i,
    input  logic [XLEN-1:0]             mtime_i,
    output logic [XLEN-1:0]             o_vec_vl,
    output logic [XLEN-1:0]             o_vec_vlenb,
    output logic [31:0]                 o_vec_macro_ctr,
    output logic [31:0]                 o_vec_elem_ctr,
    output logic [31:0]                 o_vec_retire_ctr,
    output logic                        o_trap_valid,
    output logic [XLEN-1:0]             o_trap_cause,
    output logic [XLEN-1:0]             o_trap_epc,
    output logic [1:0]                  o_priv,
    output logic                        o_wfi_halt,
    input  logic                        unconv_lt_en_i,
    input  logic                        unconv_mpp_en_i,
    input  logic                        unconv_shadow_en_i,
    input  logic                        unconv_vrep_en_i,
    input  logic                        unconv_bctrl_en_i,
    input  logic                        unconv_spec_off_i,
    input  logic                        fe_bpu_en_i,
    input  logic                        fe_fast_fetch_en_i,
    output logic [31:0]                 o_fe_br_mispred_ctr,
    input  logic                        ext_admit_hold_i,
    input  logic                        ext_borrow_wb_valid_i,
    input  mosaic_uop_pkg::wb_event_t   ext_borrow_wb_ev_i,
    output logic                        ext_borrow_wb_ready_o,
    output logic                        o_inflight_busy,
    output logic [XLEN-1:0]             o_arch_pc,
    input  logic                        fe_policy_ovr_en_i,
    input  logic [31:0]                 fe_policy_i,
    input  logic                        chimera_inj_en_i,
    input  logic                        chimera_inj_valid_i,
    input  logic [GRP_W-1:0]            chimera_inj_count_i,
    input  logic [DEC_W*XLEN-1:0]       chimera_inj_pc_i,
    input  logic [DEC_W*CTL_W-1:0]      chimera_inj_ctl_i,
    input  logic [DEC_W*3-1:0]          chimera_inj_len_i,
    input  logic [DEC_W*32-1:0]         chimera_inj_bits_i,
    output logic                        chimera_inj_ready_o
);
  wire sym_inj_ready   = w27_271a_w2_hold.sym_inj_ready_i;
  wire sym_trap_valid  = w27_271a_w2_hold.sym_trap_valid_i;
  wire sym_br_misp_inc = w27_271a_w2_hold.sym_br_misp_inc_i;
  logic [31:0] br_misp_q;

  always_ff @(posedge clk) begin
    if (rst) br_misp_q <= 32'd0;
    else if (sym_br_misp_inc) br_misp_q <= br_misp_q + 32'd1;
  end

  assign chimera_inj_ready_o = chimera_inj_en_i && sym_inj_ready;
  assign o_trap_valid        = !rst && sym_trap_valid;
  assign o_trap_cause        = 64'd2;
  assign o_trap_epc          = 64'h1000;
  assign o_fe_br_mispred_ctr = br_misp_q;
  assign o_inflight_busy     = 1'b0;
  assign o_wfi_halt          = 1'b0;
  assign o_priv              = 2'd3;
  assign o_arch_pc           = RESET_PC;
  assign imem_req_valid      = 1'b0; assign imem_req = '0; assign imem_req_id = '0; assign imem_req_epoch = '0;
  assign imem_rsp_ready      = 1'b1;
  assign dmem_req_valid      = 1'b0; assign dmem_req_dirty_wb = 1'b0; assign dmem_req = '0;
  assign dmem_rsp_ready      = 1'b1;
  assign ev_valid = '0; assign ev_trap = '0; assign ev_seq = '0; assign ev_pc = '0;
  assign ev_len = '0; assign ev_insn = '0; assign ev_id = '0; assign ev_reg_we = '0;
  assign ev_rd = '0; assign ev_value = '0; assign ev_store = '0; assign ev_store_addr = '0;
  assign ev_store_data = '0; assign ev_store_size = '0; assign ev_csr_we = '0;
  assign ev_csr_addr = '0; assign ev_csr_value = '0; assign ev_trap_cause = '0; assign ev_trap_tval = '0;
  assign o_commit_ctr = 32'd0; assign o_cycle_ctr = 32'd0;
  assign o_vec_vl = 64'd0; assign o_vec_vlenb = 64'd16;
  assign o_vec_macro_ctr = 32'd0; assign o_vec_elem_ctr = 32'd0; assign o_vec_retire_ctr = 32'd0;
  assign ext_borrow_wb_ready_o = 1'b1;
endmodule

module w27_271a_w2_hold (
    input logic        clk_i,
    input logic        rst_ni,
    input logic [7:0]  chim_mode_key_i,
    input logic        chim_xcmd_valid_i,
    input logic [2:0]  chim_xcmd_op_i,
    input logic        chim_cstack_flush_i,
    input logic        sym_launch_i,
    input logic [1:0]  sym_cnt_i,
    input logic [63:0] sym_bits_i,
    input logic [63:0] sym_gpc_i,
    input logic        sym_inj_ready_i,
    input logic        sym_trap_valid_i,
    input logic        sym_br_misp_inc_i
);
  logic w2_geom_match_w;
  logic rst_sync_w;
  logic trap_valid_w;
  logic chim_active_w;
  logic chim_native_bypass_w;
  logic chim_guest_ready_w;

  w2_chimera_mcu_top #(
      .VEC_ENABLE      (1'b1),
      .VLEN            (128),
      .RST_SYNC_STAGES (1)
  ) u_dut (
      .clk_i               (clk_i),
      .rst_ni              (rst_ni),
      .rst_sync_o          (rst_sync_w),
      .imem_req_ready_i    (1'b0),
      .imem_rsp_valid_i    (1'b0),
      .imem_rsp_rdata_i    (64'd0),
      .imem_rsp_fault_i    (1'b0),
      .imem_rsp_id_i       ('0),
      .imem_rsp_epoch_i    ('0),
      .imem_rsp_len_i      (3'd4),
      .dmem_req_ready_i    (1'b1),
      .dmem_rsp_valid_i    (1'b0),
      .dmem_rsp_rdata_i    (64'd0),
      .dmem_rsp_fault_i    (1'b0),
      .chim_mode_key_i     (chim_mode_key_i),
      .chim_xcmd_valid_i   (chim_xcmd_valid_i),
      .chim_xcmd_op_i      (chim_xcmd_op_i),
      .chim_cstack_flush_i (chim_cstack_flush_i),
      .chim_active_o       (chim_active_w),
      .chim_native_bypass_o(chim_native_bypass_w),
      .chim_guest_ready_o  (chim_guest_ready_w),
      .w2_geom_match_o     (w2_geom_match_w),
      .trap_valid_o        (trap_valid_w)
  );

  // Reset assumption: hold rst_ni=0 on cycles 0..1 so rst_sync_c resets both core & nano cleanly
  logic [1:0] init_cnt_q;
  initial init_cnt_q = 2'd0;
  always_ff @(posedge clk_i) begin
    if (init_cnt_q < 2'd3) init_cnt_q <= init_cnt_q + 2'd1;
  end
  wire past_v_q = (init_cnt_q >= 2'd3);

  always_comb begin
    if (init_cnt_q < 2'd2) assume (!rst_ni);
    else                   assume (rst_ni);
  end

  // Reference scoreboard tracking nano emission lifecycle
  logic        sb_has_bundle_q;
  logic [1:0]  sb_cnt_q;
  logic [31:0] sb_uop0_q;
  logic [31:0] sb_uop1_q;
  logic [63:0] sb_pc_q;
  logic [1:0]  sb_sent_q; // 0=none, 1=uop0 sent, 2=uop0+uop1 sent
  logic        prev_inj_stall_q;
  logic [31:0] prev_inj_bits_q;
  logic [63:0] prev_inj_pc_q;

  wire inj_fire_w  = u_dut.inj_valid_c && u_dut.core_inj_ready_w;
  wire nano_exit_w = u_dut.nano_emit_v_w && !chim_xcmd_valid_i && u_dut.nano_emit_ready_c;

  always_ff @(posedge clk_i) begin
    if (rst_sync_w) begin
      sb_has_bundle_q  <= 1'b0;
      sb_cnt_q         <= 2'd0;
      sb_uop0_q        <= 32'd0;
      sb_uop1_q        <= 32'd0;
      sb_pc_q          <= 64'd0;
      sb_sent_q        <= 2'd0;
      prev_inj_stall_q <= 1'b0;
      prev_inj_bits_q  <= 32'd0;
      prev_inj_pc_q    <= 64'd0;
    end else begin
      // Track backpressure stability
      if (u_dut.inj_valid_c && !u_dut.core_inj_ready_w) begin
        prev_inj_stall_q <= 1'b1;
        prev_inj_bits_q  <= u_dut.inj_bits_c;
        prev_inj_pc_q    <= u_dut.inj_pc_c;
      end else begin
        prev_inj_stall_q <= 1'b0;
      end

      // Track active bundle in nano
      if (!u_dut.nano_emit_v_w) begin
        sb_has_bundle_q <= 1'b0;
        sb_sent_q       <= 2'd0;
      end else if (nano_exit_w || (chim_xcmd_valid_i && (chim_xcmd_op_i == 3'd5 || chim_xcmd_op_i == 3'd6 || chim_xcmd_op_i == 3'd1))) begin
        sb_has_bundle_q <= 1'b0;
        sb_sent_q       <= 2'd0;
      end else begin
        sb_has_bundle_q <= 1'b1;
        sb_cnt_q        <= u_dut.nano_emit_cnt_w;
        sb_uop0_q       <= u_dut.nano_emit_bits_w[31:0];
        sb_uop1_q       <= u_dut.nano_emit_bits_w[63:32];
        sb_pc_q         <= u_dut.nano_emit_gpc_w;
        if (inj_fire_w) begin
          sb_sent_q <= sb_sent_q + 2'd1;
        end
      end
    end
  end

  always_comb begin
    // P1: Geometry indicator MUST be 0 when DEC_W == 1!
    assert (!w2_geom_match_w);

    if (past_v_q && !rst_sync_w) begin
      // P2: Hold register state matches scoreboard beat tracking when nano is valid
      if (u_dut.nano_emit_v_w && sb_has_bundle_q) begin
        assert (u_dut.g_inj_w1.pend_uop1_v_q == (sb_sent_q == 2'd1));
        if (u_dut.g_inj_w1.pend_uop1_v_q) begin
          assert (sb_cnt_q == 2'd2);
          assert (u_dut.g_inj_w1.pend_uop1_bits_q == sb_uop1_q);
          assert (u_dut.g_inj_w1.pend_uop1_pc_q   == sb_pc_q);
        end
      end

      // P3: Every core injection carries exact uop0 (Beat 0) or uop1 (Beat 1), zero duplicates!
      if (u_dut.inj_valid_c) begin
        assert (u_dut.nano_emit_v_w);
        assert (!chim_xcmd_valid_i);
        assert (!u_dut.g_inj_w1.inj_flush_c);
        assert (u_dut.nano_emit_cnt_w != 2'd0);
        if (u_dut.g_inj_w1.pend_uop1_v_q) begin
          // Beat 1: MUST be uop1, and nano MUST be acked if core accepts!
          assert (u_dut.inj_bits_c == u_dut.nano_emit_bits_w[63:32]);
          assert (u_dut.inj_pc_c   == u_dut.nano_emit_gpc_w);
          assert (u_dut.nano_emit_ready_c == u_dut.core_inj_ready_w);
        end else begin
          // Beat 0: MUST be uop0!
          assert (u_dut.inj_bits_c == u_dut.nano_emit_bits_w[31:0]);
          assert (u_dut.inj_pc_c   == u_dut.nano_emit_gpc_w);
          // If 2-uop op, MUST backpressure nano on Beat 0!
          if (u_dut.nano_emit_cnt_w == 2'd2) begin
            assert (!u_dut.nano_emit_ready_c);
          end else begin
            assert (u_dut.nano_emit_ready_c == u_dut.core_inj_ready_w);
          end
        end
      end

      // P4: Never inject more than 1 uop on cnt==1 or more than 2 uops on cnt==2
      if (sb_has_bundle_q && u_dut.nano_emit_v_w) begin
        assert (sb_sent_q <= sb_cnt_q);
        if (sb_cnt_q == 2'd1) assert (sb_sent_q == 2'd0);
        if (sb_cnt_q == 2'd2) assert (sb_sent_q <= 2'd1);
      end

      // P5: 0-uop fold never injects into core and acks nano in 1 cycle when not paused
      if (!u_dut.g_inj_w1.pend_uop1_v_q && u_dut.nano_emit_v_w &&
          !chim_xcmd_valid_i && (u_dut.nano_emit_cnt_w == 2'd0)) begin
        assert (!u_dut.inj_valid_c);
        assert (u_dut.nano_emit_ready_c);
      end

      // P6: Backpressure stability (if stalled last cycle & not flushed/paused/exited, payload holds!)
      if (prev_inj_stall_q && u_dut.nano_emit_v_w && !chim_xcmd_valid_i &&
          !u_dut.g_inj_w1.inj_flush_c && !u_dut.g_inj_w1.pend_flush_q) begin
        assert (u_dut.inj_valid_c);
        assert (u_dut.inj_bits_c == prev_inj_bits_q);
        assert (u_dut.inj_pc_c   == prev_inj_pc_q);
      end

      // P7: Flush immediately suppresses Beat-1 injection
      if (u_dut.g_inj_w1.pend_uop1_v_q && u_dut.g_inj_w1.inj_flush_c) begin
        assert (!u_dut.inj_valid_c);
      end

      // Reachability covers
      cover (u_dut.g_inj_w1.pend_uop1_v_q && inj_fire_w);                          // 2-uop Beat-1 commit!
      cover (u_dut.g_inj_w1.pend_uop1_v_q && u_dut.inj_valid_c && !u_dut.core_inj_ready_w); // Beat-1 backpressure!
      cover (u_dut.g_inj_w1.pend_uop1_v_q && u_dut.g_inj_w1.inj_flush_c && !chim_xcmd_valid_i); // Beat-1 flush!
      cover (u_dut.g_inj_w1.pend_uop1_v_q && chim_xcmd_valid_i && u_dut.g_inj_w1.inj_flush_c);  // Flush + xcmd race!
      cover (!u_dut.g_inj_w1.pend_uop1_v_q && u_dut.nano_emit_v_w && (u_dut.nano_emit_cnt_w == 2'd0) && u_dut.nano_emit_ready_c); // 0-uop fold!
    end
  end
endmodule
`default_nettype wire
