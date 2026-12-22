// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// w2_chimera_mcu_top.sv -- Canonical MosaicRV W2-MCU Product Top
//                          (MR-MCU-2, Product ID 0x57324D43 "W2MC").
//
// High-performance 2-wide Out-of-Order MCU core wrapping canonical
// `rtl/core/backend/mosaic_core.sv` (`p2` W2 balanced geometry: 2-wide decode/rename/
// dispatch/retire, ROB=64, PRF=96, 2x8 IQ, compact 1x128b VPU) with:
//   1. Elaboration-enforced MANDATORY VLEN=128 VPU (`VEC_ENABLE == 1` AND
//      `VLEN >= 128` AND `MOSAIC_VEC_VLEN >= 128` -> compile-time `$error` if
//      violated!).
//   2. Lean MCU pruning (`VEC_COMPACT_PIPE128=1`, `GENERATE_UNCONV=0`,
//      `ENABLE_CHIMERA_VM_FETCH=0`, `ENABLE_W22_CSRS=0`, `ENABLE_AUX6_RENAME=0`,
//      `ENABLE_PG16K=0`, `PMM_PMLEN16_EN=0`, `OMNI_EN=0`).
//   3. Always-included side-by-side ultra-lean `Chimera-Nano`
//      (`mosaic_chimera_nano_mcu_fe`, `EMIT_W=2`, `UOC_ENTRIES=32`, 50.83 kGE
//      55 nm stdcell + 2x 256x64 hard SRAMs) wired into `mosaic_core`'s
//      `chimera_inj_*` ports with literal 0-cycle native bypass (`mode_key==0`)
//      and root warm ICG clock gate.
//
// Zero edits to `rtl/core/backend/mosaic_core.sv`. Verilator `-Wall` clean.
// ============================================================================

`ifndef W2_CHIMERA_MCU_TOP_SV_
`define W2_CHIMERA_MCU_TOP_SV_

`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*dmem_req_pbmt_o*"
lint_off -rule PINMISSING -file "*" -match "*coh_cmo_*"
`verilog
`endif

`default_nettype none

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
`include "mosaic_pkg.sv"
`include "mosaic_uop_pkg.sv"

module w2_chimera_mcu_top #(
    parameter int unsigned HART_ID              = 0,
    parameter logic [63:0] RESET_PC             = mosaic_cfg_pkg::MOSAIC_RESET_VECTOR,
    parameter bit          VEC_ENABLE           = 1'b1,  // MANDATORY = 1 (compile-time $error if 0!)
    parameter int unsigned VLEN                 = 128,   // MANDATORY >= 128 (compile-time $error if <128!)
    parameter bit          VEC_COMPACT_PIPE128  = 1'b1,
    parameter int unsigned BR_CKPTS             = 4,
    parameter int unsigned NANO_UOC_ENTRIES     = 32,    // 32-entry 2-wide warm UOC (50.83 kGE 55nm)
    parameter bit          USE_ICS55_HARD_SRAM  = 1'b0,
    parameter bit          USE_IHP130_HARD_SRAM = 1'b0,
    parameter bit          ICG_EN               = 1'b1,
    parameter int unsigned RST_SYNC_STAGES      = 2,
    localparam int unsigned XLEN                = mosaic_cfg_pkg::MOSAIC_XLEN,
    localparam int unsigned FETCH_N             = mosaic_cfg_pkg::MOSAIC_FETCH_OUTSTANDING,
    localparam int unsigned REQ_ID_W            = (FETCH_N <= 1) ? 1 : $clog2(FETCH_N),
    localparam int unsigned ROB_N               = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES,
    localparam int unsigned EPOCH_W             = (ROB_N <= 1) ? 2 : ($clog2(ROB_N) + 1),
    localparam int unsigned RET_N               = mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH,
    localparam int unsigned DEC_W               = mosaic_cfg_pkg::MOSAIC_DECODE_WIDTH,
    localparam int unsigned GRP_CNT_W           = (DEC_W <= 1) ? 1 : $clog2(DEC_W + 1),
    localparam int unsigned CTL_W               = $bits(mosaic_pkg::decode_ctl_t)
) (
    input  logic                          clk_i,
    input  logic                          rst_ni,
    input  logic                          dft_scan_en_i      = 1'b0,
    output logic                          rst_sync_o,

    // --------------------------------------------------------- Runtime Controls
    input  logic                          cache_en_i         = 1'b1,
    input  logic                          fab_dyn_i          = 1'b0,
    input  logic [1:0]                    fab_sched_mode_i   = 2'd0,
    input  logic                          fe_bpu_en_i        = 1'b1,
    input  logic                          fe_fast_fetch_en_i = 1'b1,

    // --------------------------------------------------- Native IMEM Master Bus
    output logic                          imem_req_valid_o,
    input  logic                          imem_req_ready_i,
    output logic [XLEN-1:0]               imem_req_addr_o,
    output logic [2:0]                    imem_req_size_o,
    output logic [REQ_ID_W-1:0]           imem_req_id_o,
    output logic [EPOCH_W-1:0]            imem_req_epoch_o,
    input  logic                          imem_rsp_valid_i,
    output logic                          imem_rsp_ready_o,
    input  logic [XLEN-1:0]               imem_rsp_rdata_i,
    input  logic                          imem_rsp_fault_i,
    input  logic [REQ_ID_W-1:0]           imem_rsp_id_i,
    input  logic [EPOCH_W-1:0]            imem_rsp_epoch_i,
    input  logic [2:0]                    imem_rsp_len_i,

    // --------------------------------------------------- Native DMEM Master Bus
    output logic                          dmem_req_valid_o,
    input  logic                          dmem_req_ready_i,
    output logic                          dmem_req_we_o,
    output logic [XLEN-1:0]               dmem_req_addr_o,
    output logic [2:0]                    dmem_req_size_o,
    output logic [7:0]                    dmem_req_wstrb_o,
    output logic [XLEN-1:0]               dmem_req_wdata_o,
    output logic                          dmem_req_amo_o,
    output logic [3:0]                    dmem_req_amo_op_o,
    output logic                          dmem_req_aq_o,
    output logic                          dmem_req_rl_o,
    input  logic                          dmem_rsp_valid_i,
    output logic                          dmem_rsp_ready_o,
    input  logic [XLEN-1:0]               dmem_rsp_rdata_i,
    input  logic                          dmem_rsp_fault_i,

    // --------------------------------------------------- Interrupts & Timer
    input  logic                          irq_msip_i         = 1'b0,
    input  logic                          irq_mtip_i         = 1'b0,
    input  logic                          irq_meip_i         = 1'b0,
    input  logic                          irq_seip_i         = 1'b0,
    input  logic [XLEN-1:0]               mtime_i            = 64'd0,

    // ------------------------------------------- Chimera-Nano Control & Guest
    input  logic [7:0]                    chim_mode_key_i    = 8'd0,
    input  logic [31:0]                   chim_hw_caps_i     = 32'h0000_00FF,
    input  logic [1:0]                    chim_cfg_lock_i    = 2'b00,
    input  logic                          chim_cfg_valid_i   = 1'b0,
    output logic                          chim_cfg_ready_o,
    input  logic [1:0]                    chim_cfg_op_i      = 2'd0,
    input  logic [7:0]                    chim_cfg_idx_i     = 8'd0,
    input  logic [63:0]                   chim_cfg_data_i    = 64'd0,
    output logic                          chim_cfg_reject_o,
    input  logic                          chim_xcmd_valid_i  = 1'b0,
    output logic                          chim_xcmd_ready_o,
    input  logic [2:0]                    chim_xcmd_op_i     = 3'd0,
    input  logic [63:0]                   chim_xcmd_arg_i    = 64'd0,
    output logic                          chim_xcmd_ok_o,
    output logic                          chim_xcmd_reject_o,
    output logic [7:0]                    chim_xcmd_fault_o,
    input  logic                          chim_guest_valid_i = 1'b0,
    output logic                          chim_guest_ready_o,
    input  logic [63:0]                   chim_guest_pc_i    = 64'd0,
    input  logic [63:0]                   chim_guest_bytes_i = 64'd0,
    input  logic                          chim_branch_cond_i = 1'b0,
    input  logic                          chim_cstack_flush_i= 1'b0,
    input  logic [63:0]                   chim_linmem_base_i = 64'd0,
    input  logic [63:0]                   chim_linmem_limit_i= 64'd0,
    input  logic                          chim_linmem_chk_v_i= 1'b0,
    input  logic [63:0]                   chim_linmem_eff_i  = 64'd0,
    input  logic [31:0]                   chim_linmem_stat_i = 32'd0,
    input  logic [3:0]                    chim_linmem_sz_i   = 4'd0,
    output logic                          chim_linmem_oob_o,
    output logic [2:0]                    chim_pack_state_o,
    output logic                          chim_active_o,
    output logic [7:0]                    chim_decode_epoch_o,
    output logic                          chim_native_bypass_o,
    output logic                          chim_warm_clk_en_o,
    output logic [4:0]                    chim_cstack_depth_o,
    output logic [63:0]                   chim_next_guest_pc_o,
    output logic [31:0]                   chim_pmu_uoc_hits_o,
    output logic [31:0]                   chim_pmu_cstack_ops_o,
    output logic [31:0]                   chim_pmu_oob_traps_o,

    // ------------------------------- Product ID, Core, Vector & RVFI Telemetry
    output logic [31:0]                   product_id_o,
    output logic                          w2_geom_match_o,
    output logic                          wfi_halt_o,
    output logic                          inflight_busy_o,
    output logic [1:0]                    priv_mode_o,
    output logic [XLEN-1:0]               arch_pc_o,
    output logic [31:0]                   commit_ctr_o,
    output logic [31:0]                   cycle_ctr_o,
    output logic [XLEN-1:0]               vec_vl_o,
    output logic [XLEN-1:0]               vec_vlenb_o,
    output logic [31:0]                   vec_macro_ctr_o,
    output logic [31:0]                   vec_elem_ctr_o,
    output logic [31:0]                   vec_retire_ctr_o,
    output logic                          trap_valid_o,
    output logic [XLEN-1:0]               trap_cause_o,
    output logic [XLEN-1:0]               trap_epc_o,
    output logic [RET_N-1:0]              rvfi_valid_o,
    output logic [RET_N*XLEN-1:0]         rvfi_pc_o,
    output logic [RET_N*32-1:0]           rvfi_insn_o,
    output logic [RET_N-1:0]              rvfi_rd_we_o,
    output logic [RET_N*5-1:0]            rvfi_rd_addr_o,
    output logic [RET_N*XLEN-1:0]         rvfi_rd_wdata_o
);

  // =========================================================================
  // 1. Elaboration-Enforced Mandatory Vector Guard (Compile-Time `$error`!)
  // =========================================================================
  if (!VEC_ENABLE) begin : g_err_w2_vec_mandatory
    $error("w2_chimera_mcu_top: W2-MCU REQUIRES mandatory VPU (VEC_ENABLE must be 1)");
  end
  if (VLEN < 128) begin : g_err_w2_vlen_mandatory
    $error("w2_chimera_mcu_top: W2-MCU REQUIRES VLEN >= 128 (got VLEN=%0d)", VLEN);
  end
  if (mosaic_cfg_pkg::MOSAIC_VEC_VLEN < 128) begin : g_err_w2_cfg_vlen_mandatory
    $error("w2_chimera_mcu_top: mosaic_cfg_pkg::MOSAIC_VEC_VLEN must be >= 128 (got %0d)",
           mosaic_cfg_pkg::MOSAIC_VEC_VLEN);
  end

  localparam logic [31:0] W2_MCU_PRODUCT_ID = 32'h5732_4D43; // ASCII "W2MC"
  assign product_id_o = W2_MCU_PRODUCT_ID;

  assign w2_geom_match_o =
      (mosaic_cfg_pkg::MOSAIC_DECODE_WIDTH   >= 2) &&
      (mosaic_cfg_pkg::MOSAIC_RENAME_WIDTH   == 2) &&
      (mosaic_cfg_pkg::MOSAIC_DISPATCH_WIDTH == 2) &&
      (mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES    == 64) &&
      (mosaic_cfg_pkg::MOSAIC_VEC_VLEN       >= 128) &&
      VEC_ENABLE;

  // =========================================================================
  // 2. Active-Low Reset Synchronizer (Async Assert, Sync Deassert)
  // =========================================================================
  logic rst_sync_c;
  if (RST_SYNC_STAGES <= 1) begin : g_rst_sync_1
    logic rst_pipe_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin : ff_rst_1
      if (!rst_ni) rst_pipe_q <= 1'b1;
      else         rst_pipe_q <= 1'b0;
    end
    assign rst_sync_c = rst_pipe_q;
  end else begin : g_rst_sync_n
    logic [RST_SYNC_STAGES-1:0] rst_pipe_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin : ff_rst_n
      if (!rst_ni) rst_pipe_q <= {RST_SYNC_STAGES{1'b1}};
      else         rst_pipe_q <= {rst_pipe_q[RST_SYNC_STAGES-2:0], 1'b0};
    end
    assign rst_sync_c = rst_pipe_q[RST_SYNC_STAGES-1];
  end
  assign rst_sync_o = rst_sync_c;

  // =========================================================================
  // 3. Side-by-Side Ultra-Lean `Chimera-Nano` (EMIT_W=2, UOC=32) + 2x Decoder
  // =========================================================================
  logic        nano_emit_v_w;
  logic [1:0]  nano_emit_cnt_w;
  logic [63:0] nano_emit_bits_w;
  logic [63:0] nano_emit_gpc_w;
  logic [3:0]  nano_emit_glen_w;
  logic        nano_emit_is_cs_w, nano_emit_cs_taken_w;
  logic        nano_emit_is_v128_w, nano_emit_is_mem_w;
  logic [3:0]  nano_emit_msz_w;
  logic        nano_emit_uoc_hit_w;
  logic [39:0] nano_cs_top_pc_w;
  logic [5:0]  nano_cs_top_meta_w;
  logic [63:0] nano_linmem_host_w;
  logic        nano_trap_v_w;
  logic [7:0]  nano_trap_cause_w;
  logic [63:0] nano_trap_pc_w;
  logic [31:0] nano_pack_hash_w, nano_crc_live_w, nano_uoc_misses_w;
  logic [15:0] nano_wr_cnt_w;
  logic        core_inj_ready_w;
  logic        nano_emit_ready_c;
  logic        nano_hold_busy_c;
  logic [31:0] dec1_insn_c;
  logic [31:0] core_fe_br_mispred_ctr_w;

  mosaic_chimera_nano_mcu_fe #(
      .XLEN                 (XLEN),
      .EMIT_W               (2),
      .UOC_ENTRIES          (NANO_UOC_ENTRIES),
      .CSTACK_DEPTH         (16),
      .USE_ICS55_HARD_SRAM  (USE_ICS55_HARD_SRAM),
      .USE_IHP130_HARD_SRAM (USE_IHP130_HARD_SRAM),
      .ICG_EN               (ICG_EN)
  ) u_chimera_nano (
      .clk_i                (clk_i),
      .rst_ni               (!rst_sync_c),
      .dft_scan_en_i        (dft_scan_en_i),
      .mode_key_i           (chim_mode_key_i),
      .hw_caps_i            (chim_hw_caps_i),
      .cfg_lock_i           (chim_cfg_lock_i),
      .macro_inflight_i     ((inflight_busy_o && !wfi_halt_o) || nano_hold_busy_c),
      .native_bypass_o      (chim_native_bypass_o),
      .warm_clk_en_o        (chim_warm_clk_en_o),
      .cfg_valid_i          (chim_cfg_valid_i),
      .cfg_ready_o          (chim_cfg_ready_o),
      .cfg_op_i             (chim_cfg_op_i),
      .cfg_idx_i            (chim_cfg_idx_i),
      .cfg_data_i           (chim_cfg_data_i),
      .cfg_reject_o         (chim_cfg_reject_o),
      .xcmd_valid_i         (chim_xcmd_valid_i),
      .xcmd_ready_o         (chim_xcmd_ready_o),
      .xcmd_op_i            (chim_xcmd_op_i),
      .xcmd_arg_i           (chim_xcmd_arg_i),
      .xcmd_ok_o            (chim_xcmd_ok_o),
      .xcmd_reject_o        (chim_xcmd_reject_o),
      .xcmd_fault_code_o    (chim_xcmd_fault_o),
      .pack_state_o         (chim_pack_state_o),
      .active_valid_o       (chim_active_o),
      .active_pack_hash_o   (nano_pack_hash_w),
      .decode_epoch_o       (chim_decode_epoch_o),
      .crc32c_live_o        (nano_crc_live_w),
      .cfg_wr_cnt_o         (nano_wr_cnt_w),
      .guest_req_valid_i    (chim_guest_valid_i),
      .guest_req_ready_o    (chim_guest_ready_o),
      .guest_pc_i           (chim_guest_pc_i),
      .guest_bytes_i        (chim_guest_bytes_i),
      .branch_cond_i        (chim_branch_cond_i),
      .cstack_flush_i       (chim_cstack_flush_i),
      .emit_valid_o         (nano_emit_v_w),
      .emit_ready_i         (nano_emit_ready_c),
      .emit_count_o         (nano_emit_cnt_w),
      .emit_bits_o          (nano_emit_bits_w),
      .emit_guest_pc_o      (nano_emit_gpc_w),
      .emit_guest_len_o     (nano_emit_glen_w),
      .emit_next_guest_pc_o (chim_next_guest_pc_o),
      .emit_is_cstack_o     (nano_emit_is_cs_w),
      .emit_cstack_taken_o  (nano_emit_cs_taken_w),
      .emit_is_vec128_o     (nano_emit_is_v128_w),
      .emit_is_mem_o        (nano_emit_is_mem_w),
      .emit_mem_sz_o        (nano_emit_msz_w),
      .emit_uoc_hit_o       (nano_emit_uoc_hit_w),
      .cstack_depth_o       (chim_cstack_depth_o),
      .cstack_top_pc_o      (nano_cs_top_pc_w),
      .cstack_top_meta_o    (nano_cs_top_meta_w),
      .linmem_base_i        (chim_linmem_base_i),
      .linmem_limit_i       (chim_linmem_limit_i),
      .linmem_check_valid_i (chim_linmem_chk_v_i),
      .linmem_eff_off_i     (chim_linmem_eff_i),
      .linmem_static_off_i  (chim_linmem_stat_i),
      .linmem_access_sz_i   (chim_linmem_sz_i),
      .linmem_oob_trap_o    (chim_linmem_oob_o),
      .linmem_host_addr_o   (nano_linmem_host_w),
      .trap_valid_o         (nano_trap_v_w),
      .trap_cause_o         (nano_trap_cause_w),
      .trap_pc_o            (nano_trap_pc_w),
      .pmu_uoc_hits_o       (chim_pmu_uoc_hits_o),
      .pmu_uoc_misses_o     (nano_uoc_misses_w),
      .pmu_cstack_ops_o     (chim_pmu_cstack_ops_o),
      .pmu_oob_traps_o      (chim_pmu_oob_traps_o)
  );

  // Decode 2 emitted native instructions into canonical `mosaic_core` chimera_inj_* bus
  mosaic_pkg::decode_ctl_t nano_ctl0_w, nano_ctl1_w;
  mosaic_decoder u_nano_dec0 (.insn_raw(nano_emit_bits_w[31:0]), .insn16(1'b0), .ctl(nano_ctl0_w));
  mosaic_decoder u_nano_dec1 (.insn_raw(dec1_insn_c),            .insn16(1'b0), .ctl(nano_ctl1_w));

  logic                       inj_en_c, inj_valid_c;
  logic [GRP_CNT_W-1:0]       inj_count_c;
  logic [DEC_W*XLEN-1:0]      inj_pc_c;
  logic [DEC_W*CTL_W-1:0]     inj_ctl_c;
  logic [DEC_W*3-1:0]         inj_len_c;
  logic [DEC_W*32-1:0]        inj_bits_c;

  assign inj_en_c = !chim_native_bypass_o;

  if (DEC_W == 1) begin : g_inj_w1
    // W27 P0-W2-01 defense-in-depth: 1-entry pending-uop1 hold register with
    // nano emit_ready backpressure and flush/redirect/trap/reset clear so a
    // DEC_W=1 instantiation delivers BOTH uop0 and uop1 across 2 beats with
    // zero drop and zero duplicate commit.
    logic        pend_uop1_v_q;
    logic        pend_flush_q;
    logic [63:0] pend_uop1_pc_q;
    logic [31:0] pend_uop1_bits_q;
    logic [31:0] prev_br_misp_ctr_q;
    logic        br_redir_evt_c;
    logic        inj_flush_c;
    logic        xcmd_pause_c;

    assign br_redir_evt_c   = (core_fe_br_mispred_ctr_w != prev_br_misp_ctr_q);
    assign inj_flush_c      = chim_native_bypass_o || !chim_active_o ||
                              chim_cstack_flush_i || trap_valid_o || br_redir_evt_c;
    assign xcmd_pause_c     = chim_xcmd_valid_i;
    assign nano_hold_busy_c = pend_uop1_v_q;
    assign dec1_insn_c      = pend_uop1_bits_q;
    assign inj_count_c      = 1'b1;
    assign inj_len_c        = 3'd4;

    always_comb begin : comb_inj_w1
      inj_valid_c       = 1'b0;
      inj_pc_c          = nano_emit_gpc_w;
      inj_ctl_c         = nano_ctl0_w;
      inj_bits_c        = nano_emit_bits_w[31:0];
      nano_emit_ready_c = 1'b0;

      if (pend_uop1_v_q) begin
        inj_pc_c   = pend_uop1_pc_q;
        inj_ctl_c  = nano_ctl1_w;
        inj_bits_c = pend_uop1_bits_q;
        if (!nano_emit_v_w) begin
          inj_valid_c       = 1'b0;
          nano_emit_ready_c = 1'b0;
        end else if (xcmd_pause_c) begin
          inj_valid_c       = 1'b0;
          nano_emit_ready_c = 1'b0;
        end else if (inj_flush_c || pend_flush_q) begin
          inj_valid_c       = 1'b0;
          nano_emit_ready_c = 1'b1;
        end else begin
          inj_valid_c       = inj_en_c;
          nano_emit_ready_c = core_inj_ready_w;
        end
      end else if (nano_emit_v_w && !xcmd_pause_c) begin
        if (nano_emit_cnt_w == 2'd0) begin
          inj_valid_c       = 1'b0;
          nano_emit_ready_c = 1'b1;
        end else if (inj_flush_c) begin
          inj_valid_c       = 1'b0;
          nano_emit_ready_c = 1'b1;
        end else if (nano_emit_cnt_w == 2'd1) begin
          inj_valid_c       = inj_en_c;
          nano_emit_ready_c = core_inj_ready_w;
        end else begin
          inj_valid_c       = inj_en_c;
          nano_emit_ready_c = 1'b0;
        end
      end
    end

    always_ff @(posedge clk_i) begin : ff_inj_w1_hold
      if (rst_sync_c) begin
        pend_uop1_v_q      <= 1'b0;
        pend_flush_q       <= 1'b0;
        pend_uop1_pc_q     <= 64'd0;
        pend_uop1_bits_q   <= 32'd0;
        prev_br_misp_ctr_q <= 32'd0;
      end else begin
        prev_br_misp_ctr_q <= core_fe_br_mispred_ctr_w;
        if (pend_uop1_v_q) begin
          if (!nano_emit_v_w) begin
            pend_uop1_v_q <= 1'b0;
            pend_flush_q  <= 1'b0;
          end else if (xcmd_pause_c) begin
            if (inj_flush_c) pend_flush_q <= 1'b1;
          end else if (inj_flush_c || pend_flush_q || (inj_valid_c && core_inj_ready_w)) begin
            pend_uop1_v_q <= 1'b0;
            pend_flush_q  <= 1'b0;
          end
        end else begin
          pend_flush_q <= 1'b0;
          if (nano_emit_v_w && !xcmd_pause_c && !inj_flush_c &&
              (nano_emit_cnt_w >= 2'd2) && inj_valid_c && core_inj_ready_w) begin
            pend_uop1_v_q    <= 1'b1;
            pend_uop1_pc_q   <= nano_emit_gpc_w;
            pend_uop1_bits_q <= nano_emit_bits_w[63:32];
          end
        end
      end
    end
  end else begin : g_inj_w2p
    assign nano_hold_busy_c  = 1'b0;
    assign dec1_insn_c       = nano_emit_bits_w[63:32];
    assign inj_valid_c       = inj_en_c && chim_active_o && nano_emit_v_w &&
                               !chim_xcmd_valid_i && (nano_emit_cnt_w != 2'd0);
    assign nano_emit_ready_c = (!chim_xcmd_valid_i && chim_active_o && nano_emit_v_w)
                               ? ((nano_emit_cnt_w == 2'd0) ? 1'b1 : core_inj_ready_w)
                               : 1'b0;
    assign inj_count_c       = GRP_CNT_W'(nano_emit_cnt_w);
    always_comb begin : comb_pack_inj
      inj_pc_c                 = '0;
      inj_ctl_c                = '0;
      inj_len_c                = '0;
      inj_bits_c               = '0;
      inj_pc_c[0 +: XLEN]      = nano_emit_gpc_w;
      inj_ctl_c[0 +: CTL_W]    = nano_ctl0_w;
      inj_len_c[0 +: 3]        = 3'd4;
      inj_bits_c[0 +: 32]      = nano_emit_bits_w[31:0];
      inj_pc_c[XLEN +: XLEN]   = nano_emit_gpc_w;
      inj_ctl_c[CTL_W +: CTL_W]= nano_ctl1_w;
      inj_len_c[3 +: 3]        = 3'd4;
      inj_bits_c[32 +: 32]     = nano_emit_bits_w[63:32];
    end
  end

  // =========================================================================
  // 4. Canonical `mosaic_core` (W2 2-Wide OoO + Mandatory VLEN=128 VPU)
  // =========================================================================
  mosaic_uop_pkg::mem_req_t core_imem_req;
  mosaic_uop_pkg::mem_rsp_t core_imem_rsp;
  mosaic_uop_pkg::mem_req_t core_dmem_req;
  mosaic_uop_pkg::mem_rsp_t core_dmem_rsp;

  assign imem_req_addr_o     = core_imem_req.addr;
  assign imem_req_size_o     = core_imem_req.size;
  assign core_imem_rsp.rdata = imem_rsp_rdata_i;
  assign core_imem_rsp.fault = imem_rsp_fault_i;

  assign dmem_req_we_o       = core_dmem_req.we;
  assign dmem_req_addr_o     = core_dmem_req.addr;
  assign dmem_req_size_o     = core_dmem_req.size;
  assign dmem_req_wstrb_o    = core_dmem_req.wstrb;
  assign dmem_req_wdata_o    = core_dmem_req.wdata;
  assign dmem_req_amo_o      = core_dmem_req.amo;
  assign dmem_req_amo_op_o   = core_dmem_req.amo_op;
  assign dmem_req_aq_o       = core_dmem_req.aq;
  assign dmem_req_rl_o       = core_dmem_req.rl;
  assign core_dmem_rsp.rdata = dmem_rsp_rdata_i;
  assign core_dmem_rsp.fault = dmem_rsp_fault_i;

  /* verilator lint_off PINCONNECTEMPTY */
  /* verilator lint_off PINMISSING */
  mosaic_core #(
      .HART_ID                 (HART_ID),
      .RESET_PC                (RESET_PC),
      .VEC_ENABLE              (VEC_ENABLE),
      .BR_CKPTS                (BR_CKPTS),
      .VEC_COMPACT_PIPE128     (VEC_COMPACT_PIPE128),
      .GENERATE_UNCONV         (1'b0),
      .PMM_PMLEN16_EN          (1'b0),
      .ENABLE_PG16K            (1'b0),
      .L1_REG_DOUT_EN          (1'b0),
      .ICG_EN                  (ICG_EN),
      .ZTSO_OBS_EXPORT         (1'b0),
      .ENABLE_W22_CSRS         (1'b0),
      .ENABLE_AUX6_RENAME      (1'b0),
      .ENABLE_CHIMERA_VM_FETCH (1'b0),
      .CORE_NUM_THREADS        (1),
      .SYNC_PRED_SRAM          (1'b0),
      .ENABLE_TILE_L0          (1'b0),
      .USE_ICS55_HARD_SRAM     (USE_ICS55_HARD_SRAM),
      .OMNI_EN                 (1'b0),
      .CHIMERA_NANO_EN         (1'b0),
      .WARM_ONLY_EN            (1'b0)
  ) u_core (
      .clk                  (clk_i),
      .rst                  (rst_sync_c),
      .fab_dyn_i            (fab_dyn_i),
      .fab_sched_mode_i     (fab_sched_mode_i),
      .cache_en_i           (cache_en_i),
      .loc_llb_en_i         (1'b0),
      .loc_pf_en_i          (1'b0),
      .loc_pf_conf_thresh_i (2'd0),
      .loc_snoop_all_i      (1'b0),
      .lane_quota_req_i     (1'b0),
      .lane_quota_val_i     (5'd0),
      .vec_coalesce_dis_i   (1'b0),

      .imem_req_valid       (imem_req_valid_o),
      .imem_req             (core_imem_req),
      .imem_req_ready       (imem_req_ready_i),
      .imem_req_id          (imem_req_id_o),
      .imem_req_epoch       (imem_req_epoch_o),
      .imem_rsp_valid       (imem_rsp_valid_i),
      .imem_rsp_ready       (imem_rsp_ready_o),
      .imem_rsp             (core_imem_rsp),
      .imem_rsp_id          (imem_rsp_id_i),
      .imem_rsp_epoch       (imem_rsp_epoch_i),
      .imem_rsp_len         (imem_rsp_len_i),

      .dmem_req_valid       (dmem_req_valid_o),
      .dmem_req_dirty_wb    (),
      .dmem_req             (core_dmem_req),
      .dmem_req_ready       (dmem_req_ready_i),
      .dmem_rsp_valid       (dmem_rsp_valid_i),
      .dmem_rsp_ready       (dmem_rsp_ready_o),
      .dmem_rsp             (core_dmem_rsp),

      .ext_write_valid      (1'b0),
      .ext_write_addr       (64'd0),
      .ext_write_bytes      (4'd0),
      .ext_write_line_i     (1'b0),

      .ev_valid             (rvfi_valid_o),
      .ev_trap              (),
      .ev_seq               (),
      .ev_pc                (rvfi_pc_o),
      .ev_len               (),
      .ev_insn              (rvfi_insn_o),
      .ev_id                (),
      .ev_reg_we            (rvfi_rd_we_o),
      .ev_rd                (rvfi_rd_addr_o),
      .ev_value             (rvfi_rd_wdata_o),
      .ev_store             (),
      .ev_store_addr        (),
      .ev_store_data        (),
      .ev_store_size        (),
      .ev_csr_we            (),
      .ev_csr_addr          (),
      .ev_csr_value         (),
      .ev_trap_cause        (),
      .ev_trap_tval         (),

      .o_commit_ctr         (commit_ctr_o),
      .o_cycle_ctr          (cycle_ctr_o),
      .irq_soft_i           (irq_msip_i),
      .irq_timer_i          (irq_mtip_i),
      .irq_ext_i            (irq_meip_i),
      .irq_seip_i           (irq_seip_i),
      .mtime_i              (mtime_i),

      .o_vec_vl             (vec_vl_o),
      .o_vec_vlenb          (vec_vlenb_o),
      .o_vec_macro_ctr      (vec_macro_ctr_o),
      .o_vec_elem_ctr       (vec_elem_ctr_o),
      .o_vec_retire_ctr     (vec_retire_ctr_o),

      .o_trap_valid         (trap_valid_o),
      .o_trap_cause         (trap_cause_o),
      .o_trap_epc           (trap_epc_o),
      .o_priv               (priv_mode_o),
      .o_wfi_halt           (wfi_halt_o),

      .unconv_lt_en_i       (1'b0),
      .unconv_mpp_en_i      (1'b0),
      .unconv_shadow_en_i   (1'b0),
      .unconv_vrep_en_i     (1'b0),
      .unconv_bctrl_en_i    (1'b0),
      .unconv_spec_off_i    (1'b1),
      .fe_bpu_en_i          (fe_bpu_en_i),
      .fe_fast_fetch_en_i   (fe_fast_fetch_en_i),
      .o_fe_br_mispred_ctr  (core_fe_br_mispred_ctr_w),
      .ext_admit_hold_i     (1'b0),
      .ext_borrow_wb_valid_i(1'b0),
      .ext_borrow_wb_ev_i   ('0),
      .ext_borrow_wb_ready_o(),
      .o_inflight_busy      (inflight_busy_o),
      .o_arch_pc            (arch_pc_o),
      .fe_policy_ovr_en_i   (1'b0),
      .fe_policy_i          (32'h0001_FFFF),

      .chimera_inj_en_i     (inj_en_c),
      .chimera_inj_valid_i  (inj_valid_c),
      .chimera_inj_count_i  (inj_count_c),
      .chimera_inj_pc_i     (inj_pc_c),
      .chimera_inj_ctl_i    (inj_ctl_c),
      .chimera_inj_len_i    (inj_len_c),
      .chimera_inj_bits_i   (inj_bits_c),
      .chimera_inj_ready_o  (core_inj_ready_w)
  );
  /* verilator lint_on PINMISSING */
  /* verilator lint_on PINCONNECTEMPTY */

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_ok_w = &{1'b0,
      nano_ctl1_w, nano_emit_bits_w[63:32], core_fe_br_mispred_ctr_w,
      core_imem_req.we, core_imem_req.wstrb, core_imem_req.wdata,
      core_imem_req.amo, core_imem_req.amo_op, core_imem_req.aq, core_imem_req.rl,
      nano_emit_glen_w, nano_emit_is_cs_w, nano_emit_cs_taken_w,
      nano_emit_is_v128_w, nano_emit_is_mem_w, nano_emit_msz_w, nano_emit_uoc_hit_w,
      nano_cs_top_pc_w, nano_cs_top_meta_w, nano_linmem_host_w,
      nano_trap_v_w, nano_trap_cause_w, nano_trap_pc_w,
      nano_pack_hash_w, nano_crc_live_w, nano_wr_cnt_w, nano_uoc_misses_w};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule

`default_nettype wire
`endif // W2_CHIMERA_MCU_TOP_SV_
