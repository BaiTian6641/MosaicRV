// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_dualcore_coh_xbar -- Synthesizable SWMR Directory-Backed Coherent
// Dual-Core Crossbar wrapping `mosaic_coherence_dir`.
//
// Features (Wave 11D):
//   * Single-Writer / Multiple-Reader (SWMR) directory (`mosaic_coherence_dir`,
//     default 64 lines x 64B = 4KB tracked footprint) shared by Core 0, Core 1,
//     and an optional external DMA write agent.
//   * Deadlock-free WB-L1D snoop-drain FSM:
//       X_IDLE -> [X_EVICT_WAIT] -> X_DIR_REQ -> [X_SNOOP_WAIT] -> X_RAM_REQ -> X_RAM_RSP
//     During `X_EVICT_WAIT` and `X_SNOOP_WAIT`, the crossbar services any
//     snooped target core's downstream RAM beats (in-flight refills AND dirty
//     writeback beats) in-place until `o_coh_snoop_busy == 0` and all beats
//     complete, guaranteeing zero deadlock and zero stale RAM reads.
//   * CPU-side WB-L1D store-hit upgrades (`c{0,1}_coh_wr_*`) are queued into a
//     4-entry per-hart upgrade buffer and arbitrated ahead of bus misses so
//     clean->dirty (`S -> M`) store hits invalidate peers before peer reads.
//   * Directory capacity eviction snoops: replacing a live directory slot with
//     a different tag first snoops & drains the evicted line's sharer/owner.
//   * Bulk tag/upgrade arrays live in dedicated clock-only `always_ff @(posedge clk)`
//     blocks with NO reset branch for Slang `[RegisterHasNoReset]` and Yosys `$mem_v2`.
//   * Wave 15B-1 Pairwise Pod Split/Merge Synchronization (`pod_fused_mode_i`,
//     `pod_flash_inv_i`, both defaulted 1'b0 for 100% compatibility with
//     `mosaic_smt_core` & existing unit tests):
//       - In Split Mode (`pod_fused_mode_i == 0`): full SWMR cross-slice snoop
//         invalidation routes writes from Slice 0 -> Slice 1's Tile-L0/L1D and
//         vice versa.
//       - On Mode Transition (`pod_flash_inv_i == 1`): clears shadow sharer
//         masks & upgrade queues in sync with `mosaic_tile_l0_pod_coh`'s 1-cycle
//         Flash-Invalidate barrier so zero stale sharer bits survive a switch.
//       - In Fused Mode (`pod_fused_mode_i == 1`): Slice 0 and Slice 1 share a
//         unified `pa[6]`-interleaved Tile-L0 under one architectural hart;
//         intra-pod Slice 0 <-> Slice 1 directory ping-pong snoops are bypassed
//         while external coherent DMA writes still invalidate both banks cleanly.
//
// Pedagogical Design Notes (UW-Madison ECE 551 + ECE 552):
//   * Why Synthesis Cannot Invent Coherency & Deadlock-Free Drain (ECE 552):
//     A naive bus arbiter that waits for a snooped core to flush dirty WB-L1D
//     lines while holding the shared RAM bus deadlocks immediately. Factoring
//     explicit `X_EVICT_WAIT`/`X_SNOOP_WAIT` drain states that service the
//     snooped target's RAM beats in-place breaks the circular dependency while
//     preserving strict Single-Writer / Multiple-Reader (SWMR) ordering.
//   * Why Bulk Tags Stay Reset-Free (ECE 551):
//     Keeping `dir_sh_tag_q` and `upg{0,1}_tag_q` in `coh_xbar_sram_ff` without
//     a reset branch avoids resetting ~4k tag flip-flops and keeps `slang-tidy`
//     `[RegisterHasNoReset]` clean while `dir_sh_valid_q` resets in 1 cycle.
//   * Negative-control mutants:
//       - MOSAIC_COH_MUTANT_NO_WB_DRAIN
//       - MOSAIC_COH_MUTANT_DROP_UPGRADE_HIT
//       - MOSAIC_COH_MUTANT_NO_EVICT_SNOOP
// ============================================================================

`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */

module mosaic_dualcore_coh_xbar #(
    parameter int unsigned NUM_LINES  = 64,
    parameter int unsigned LINE_WORDS = 8
) (
    input  logic        clk,
    input  logic        rst,

    input  logic        coh_xbar_en_i,

    // Core 0 DMEM port
    input  logic        c0_dmem_req_valid_i,
    output logic        c0_dmem_req_ready_o,
    input  logic        c0_dmem_req_we_i,
    input  logic        c0_dmem_req_dirty_wb_i = 1'b0,
    input  logic [63:0] c0_dmem_req_addr_i,
    input  logic [2:0]  c0_dmem_req_size_i,
    input  logic [7:0]  c0_dmem_req_wstrb_i,
    input  logic [63:0] c0_dmem_req_wdata_i,
    input  logic        c0_dmem_req_amo_i,
    input  logic [3:0]  c0_dmem_req_amo_op_i,
    input  logic        c0_dmem_req_aq_i,
    input  logic        c0_dmem_req_rl_i,
    output logic        c0_dmem_rsp_valid_o,
    input  logic        c0_dmem_rsp_ready_i,
    output logic [63:0] c0_dmem_rsp_rdata_o,
    output logic        c0_dmem_rsp_fault_o,

    // Core 1 DMEM port
    input  logic        c1_dmem_req_valid_i,
    output logic        c1_dmem_req_ready_o,
    input  logic        c1_dmem_req_we_i,
    input  logic        c1_dmem_req_dirty_wb_i = 1'b0,
    input  logic [63:0] c1_dmem_req_addr_i,
    input  logic [2:0]  c1_dmem_req_size_i,
    input  logic [7:0]  c1_dmem_req_wstrb_i,
    input  logic [63:0] c1_dmem_req_wdata_i,
    input  logic        c1_dmem_req_amo_i,
    input  logic [3:0]  c1_dmem_req_amo_op_i,
    input  logic        c1_dmem_req_aq_i,
    input  logic        c1_dmem_req_rl_i,
    output logic        c1_dmem_rsp_valid_o,
    input  logic        c1_dmem_rsp_ready_i,
    output logic [63:0] c1_dmem_rsp_rdata_o,
    output logic        c1_dmem_rsp_fault_o,

    // Core 0 / Core 1 WB-L1D CPU-side write broadcast & snoop-drain busy status
    input  logic        c0_coh_wr_valid_i,
    input  logic [63:0] c0_coh_wr_addr_i,
    input  logic [3:0]  c0_coh_wr_bytes_i,
    input  logic        c0_coh_wr_all_i,
    input  logic        c0_coh_snoop_busy_i,

    input  logic        c1_coh_wr_valid_i,
    input  logic [63:0] c1_coh_wr_addr_i,
    input  logic [3:0]  c1_coh_wr_bytes_i,
    input  logic        c1_coh_wr_all_i,
    input  logic        c1_coh_snoop_busy_i,

    // Targeted directory snoop invalidation pulses to Core 0 & Core 1
    output logic        c0_snoop_valid_o,
    output logic [63:0] c0_snoop_addr_o,
    output logic [3:0]  c0_snoop_bytes_o,
    output logic        c0_snoop_all_o,

    output logic        c1_snoop_valid_o,
    output logic [63:0] c1_snoop_addr_o,
    output logic [3:0]  c1_snoop_bytes_o,
    output logic        c1_snoop_all_o,

    // External DMA coherent write port
    input  logic        ext_dma_req_valid_i,
    output logic        ext_dma_req_ready_o,
    input  logic [63:0] ext_dma_req_addr_i,
    input  logic [63:0] ext_dma_req_wdata_i,
    input  logic [7:0]  ext_dma_req_wstrb_i,
    output logic        ext_dma_rsp_valid_o,
    output logic        ext_dma_rsp_fault_o,

    // Shared downstream RAM port
    output logic        sh_dmem_req_valid_o,
    input  logic        sh_dmem_req_ready_i,
    output logic        sh_dmem_req_we_o,
    output logic        sh_dmem_req_dirty_wb_o,
    output logic [63:0] sh_dmem_req_addr_o,
    output logic [2:0]  sh_dmem_req_size_o,
    output logic [7:0]  sh_dmem_req_wstrb_o,
    output logic [63:0] sh_dmem_req_wdata_o,
    output logic        sh_dmem_req_amo_o,
    output logic [3:0]  sh_dmem_req_amo_op_o,
    output logic        sh_dmem_req_aq_o,
    output logic        sh_dmem_req_rl_o,
    input  logic        sh_dmem_rsp_valid_i,
    output logic        sh_dmem_rsp_ready_o,
    input  logic [63:0] sh_dmem_rsp_rdata_i,
    input  logic        sh_dmem_rsp_fault_i,

    // Telemetry counters
    output logic [31:0] o_coh_dir_req_ctr_o,
    output logic [31:0] o_coh_snoop_ctr_o,
    output logic [31:0] o_coh_wb_drain_ctr_o,
    output logic [31:0] o_coh_evict_snoop_ctr_o,
    output logic [31:0] o_coh_upg_ctr_o,

    // Wave 15B-1: Optional pairwise pod mode & Flash-Invalidate synchronization
    // (default-0 inputs preserve 100% PINMISSING-clean compatibility with
    // `mosaic_smt_core` and all Wave 11D unit suites).
    input  logic        pod_fused_mode_i = 1'b0,
    input  logic        pod_flash_inv_i  = 1'b0
);

  localparam int unsigned IDX_W = (NUM_LINES > 1) ? $clog2(NUM_LINES) : 1;

  localparam logic [2:0] OP_GETS      = 3'd0;
  localparam logic [2:0] OP_GETM      = 3'd1;
  localparam logic [2:0] OP_DMA_WRITE = 3'd3;
  localparam logic [2:0] OP_EVICT_WB  = 3'd4;

  typedef enum logic [2:0] {
    X_IDLE       = 3'd0,
    X_EVICT_WAIT = 3'd1,
    X_DIR_REQ    = 3'd2,
    X_DIR_WAIT   = 3'd3,
    X_SNOOP_WAIT = 3'd4,
    X_RAM_REQ    = 3'd5,
    X_RAM_RSP    = 3'd6,
    X_HOLD_RSP   = 3'd7
  } xbar_state_e;

  /* verilator lint_off SYNCASYNCNET */
  wire rst_n_c = !rst;
  /* verilator lint_on SYNCASYNCNET */

  // -------------------------------------------------------------------------
  // Unreset bulk arrays (clock-only always_ff for Slang [RegisterHasNoReset]
  // and Yosys $mem_v2 inference)
  // -------------------------------------------------------------------------
  logic [57:0] dir_sh_tag_q [0:NUM_LINES-1];
  logic [57:0] upg0_tag_q   [0:3];
  logic [57:0] upg1_tag_q   [0:3];

  // Compact resettable shadow directory metadata
  logic [NUM_LINES-1:0] dir_sh_valid_q;
  logic [NUM_LINES-1:0] dir_sh_h0_q;
  logic [NUM_LINES-1:0] dir_sh_h1_q;

  // Per-hart 4-entry CPU-side WB-L1D store-hit upgrade queues
  logic [1:0] upg0_head_q, upg0_tail_q;
  logic [2:0] upg0_cnt_q;
  logic       upg0_all_q;
  logic [1:0] upg1_head_q, upg1_tail_q;
  logic [2:0] upg1_cnt_q;
  logic       upg1_all_q;

  // Main crossbar FSM & latched transaction
  xbar_state_e state_q;
  logic        rr_core_q;
  logic        rr_upg_q;
  logic        drain_rr_q;

  logic [1:0]  cur_src_q;       // 0=c0, 1=c1, 2=dma
  logic        cur_is_upg_q;
  logic        cur_is_all_q;
  logic [2:0]  cur_dir_op_q;
  logic        cur_we_q;
  logic        cur_dirty_wb_q;
  logic [63:0] cur_addr_q;
  logic [2:0]  cur_size_q;
  logic [7:0]  cur_wstrb_q;
  logic [63:0] cur_wdata_q;
  logic        cur_amo_q;
  logic [3:0]  cur_amo_op_q;
  logic        cur_aq_q;
  logic        cur_rl_q;

  // Snoop drain sub-state
  logic [1:0]  snoop_targets_q;
  logic [1:0]  snoop_settle_q;
  logic        drain_ram_req_q;
  logic        drain_ram_rsp_q;
  logic        drain_src_q;     // 0=c0, 1=c1
  logic        drain_wb_seen_q;
  logic        drain_we_q;
  logic        drain_dirty_wb_q;
  logic [63:0] drain_addr_q;
  logic [2:0]  drain_size_q;
  logic [7:0]  drain_wstrb_q;
  logic [63:0] drain_wdata_q;
  logic        drain_amo_q;
  logic [3:0]  drain_amo_op_q;
  logic        drain_aq_q;
  logic        drain_rl_q;
  logic        drain_hold_rsp_q;
  logic [63:0] drain_rsp_rdata_q;
  logic        drain_rsp_fault_q;
  // Track any cacheable read-refill beats serviced in-place during drain states
  // so untracked lines are flushed/dropped on drain exit (strict dir inclusion).
  logic        drain_c0_rd_pend_q, drain_c1_rd_pend_q;
  logic [63:0] drain_c0_rd_addr_q, drain_c1_rd_addr_q;
  logic        drain_c0_rd_all_q,  drain_c1_rd_all_q;

  // Held primary response latch (in case core rsp_ready is low)
  logic [63:0] hold_rsp_rdata_q;
  logic        hold_rsp_fault_q;

  // Registered targeted snoop outputs to cores (1-cycle pulses)
  logic        c0_snoop_v_q, c1_snoop_v_q;
  logic [63:0] c0_snoop_addr_q, c1_snoop_addr_q;
  logic        c0_snoop_all_q, c1_snoop_all_q;

  // Telemetry counters
  logic [31:0] coh_dir_req_ctr_q;
  logic [31:0] coh_snoop_ctr_q;
  logic [31:0] coh_wb_drain_ctr_q;
  logic [31:0] coh_evict_snoop_ctr_q;
  logic [31:0] coh_upg_ctr_q;

  // Directory interface signals
  logic        dir_req_valid_c;
  logic        dir_req_ready_w;
  logic        dir_snoop_inv_valid_w;
  logic [1:0]  dir_snoop_inv_targets_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        dir_snoop_need_wb_w;
  logic        dir_llb_inv_valid_w;
  logic [63:0] dir_llb_inv_addr_w;
  logic        dir_resp_hart_w;
  logic [2:0]  dir_resp_op_w;
  logic [63:0] dir_resp_addr_w;
  logic [63:0] dir_resp_rdata_w;
  logic [15:0] dir_resp_version_w;
  logic [1:0]  dir_resp_state_w;
  logic        dir_resp_owner_w;
  logic        dir_resp_dirty_w;
  logic        dir_transient_busy_w;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] dir_snoop_inv_addr_w;
  logic        dir_snoop_ack_c;
  logic        dir_resp_valid_w;
  logic [1:0]  dir_resp_sharers_w;

  mosaic_coherence_dir #(
      .NUM_LINES  (NUM_LINES),
      .LINE_WORDS (LINE_WORDS)
  ) u_dir (
      .clk                 (clk),
      .rst_n               (rst_n_c),
      .req_valid_i         (dir_req_valid_c),
      .req_ready_o         (dir_req_ready_w),
      .req_hart_i          (cur_src_q[0]),
      .req_op_i            (cur_dir_op_q),
      .req_addr_i          (cur_addr_q),
      .req_wdata_i         (cur_wdata_q),
      .req_wstrb_i         (cur_wstrb_q),
      .snoop_inv_valid_o   (dir_snoop_inv_valid_w),
      .snoop_inv_targets_o (dir_snoop_inv_targets_w),
      .snoop_need_wb_o     (dir_snoop_need_wb_w),
      .snoop_inv_addr_o    (dir_snoop_inv_addr_w),
      .snoop_ack_i         (dir_snoop_ack_c && dir_snoop_inv_valid_w),
      .snoop_wb_valid_i    (drain_wb_seen_q),
      .snoop_wb_word_idx_i (3'd0),
      .snoop_wb_data_i     (64'd0),
      .llb_inv_valid_o     (dir_llb_inv_valid_w),
      .llb_inv_addr_o      (dir_llb_inv_addr_w),
      .resp_valid_o        (dir_resp_valid_w),
      .resp_hart_o         (dir_resp_hart_w),
      .resp_op_o           (dir_resp_op_w),
      .resp_addr_o         (dir_resp_addr_w),
      .resp_rdata_o        (dir_resp_rdata_w),
      .resp_version_o      (dir_resp_version_w),
      .resp_state_o        (dir_resp_state_w),
      .resp_sharers_o      (dir_resp_sharers_w),
      .resp_owner_o        (dir_resp_owner_w),
      .resp_dirty_o        (dir_resp_dirty_w),
      .transient_busy_o    (dir_transient_busy_w)
  );

  // -------------------------------------------------------------------------
  // Combinational arbitration, snoop-drain readiness & bus routing
  // -------------------------------------------------------------------------
  // In Fused Mode (`pod_fused_mode_i == 1`), Slice 0 and Slice 1 share one
  // bank-interleaved Tile-L0 under a single hart, so intra-pod Slice 0 <-> 1
  // upgrade snoops are suppressed while Split Mode retains full SWMR upgrades.
  wire c0_upg_en_c = coh_xbar_en_i && !pod_fused_mode_i && !pod_flash_inv_i &&
                     c0_coh_wr_valid_i &&
                     (c0_coh_wr_all_i || mosaic_cfg_pkg::mosaic_pa_cacheable(c0_coh_wr_addr_i));
  wire c1_upg_en_c = coh_xbar_en_i && !pod_fused_mode_i && !pod_flash_inv_i &&
                     c1_coh_wr_valid_i &&
                     (c1_coh_wr_all_i || mosaic_cfg_pkg::mosaic_pa_cacheable(c1_coh_wr_addr_i));

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_coh_bytes_c = (^c0_coh_wr_bytes_i) ^ (^c1_coh_wr_bytes_i);
  /* verilator lint_on UNUSEDSIGNAL */

  wire in_drain_state_c = (state_q == X_EVICT_WAIT) || (state_q == X_SNOOP_WAIT);
  wire drain_bus_idle_c = !drain_ram_req_q && !drain_ram_rsp_q && !drain_hold_rsp_q;
  wire target_busy_c    = (snoop_targets_q[0] && c0_coh_snoop_busy_i) ||
                          (snoop_targets_q[1] && c1_coh_snoop_busy_i);

  logic drain_pick_c0_c, drain_pick_c1_c;
  always_comb begin
    logic c0_elig_v, c1_elig_v;
    c0_elig_v       = 1'b0;
    c1_elig_v       = 1'b0;
    drain_pick_c0_c = 1'b0;
    drain_pick_c1_c = 1'b0;
    if (coh_xbar_en_i && in_drain_state_c && drain_bus_idle_c) begin
      c0_elig_v = snoop_targets_q[0] && c0_coh_snoop_busy_i && c0_dmem_req_valid_i;
      c1_elig_v = snoop_targets_q[1] && c1_coh_snoop_busy_i && c1_dmem_req_valid_i;
      if (c0_elig_v && c1_elig_v) begin
        drain_pick_c0_c = !drain_rr_q;
        drain_pick_c1_c =  drain_rr_q;
      end else if (c0_elig_v) begin
        drain_pick_c0_c = 1'b1;
      end else if (c1_elig_v) begin
        drain_pick_c1_c = 1'b1;
      end
    end
  end

  wire snoop_drain_done_c = (snoop_settle_q >= 2'd2) && !target_busy_c && drain_bus_idle_c &&
                            !drain_pick_c0_c && !drain_pick_c1_c;

  // Primary X_IDLE arbitration:
  //   1. If exactly one core has a deferred snoop drain busy (`c{0,1}_coh_snoop_busy_i`),
  //      service that core's bus beats first so its dirty WB finishes before the peer reads.
  //   2. Otherwise: ext_dma > upgrade_queue > c0/c1 bus req (round-robin).
  logic idle_pick_dma_c, idle_pick_upg0_c, idle_pick_upg1_c;
  logic idle_pick_c0_c, idle_pick_c1_c;
  always_comb begin
    logic u0_v, u1_v;
    logic c0_gate_v, c1_gate_v;
    u0_v             = !pod_flash_inv_i && !pod_fused_mode_i &&
                       ((upg0_cnt_q != 3'd0) || upg0_all_q);
    u1_v             = !pod_flash_inv_i && !pod_fused_mode_i &&
                       ((upg1_cnt_q != 3'd0) || upg1_all_q);
    c0_gate_v        = c0_dmem_req_valid_i && !(c1_coh_snoop_busy_i && !c0_coh_snoop_busy_i);
    c1_gate_v        = c1_dmem_req_valid_i && !(c0_coh_snoop_busy_i && !c1_coh_snoop_busy_i);
    idle_pick_dma_c  = 1'b0;
    idle_pick_upg0_c = 1'b0;
    idle_pick_upg1_c = 1'b0;
    idle_pick_c0_c   = 1'b0;
    idle_pick_c1_c   = 1'b0;
    if (coh_xbar_en_i && (state_q == X_IDLE)) begin
      if (c0_coh_snoop_busy_i && !c1_coh_snoop_busy_i && c0_dmem_req_valid_i) begin
        idle_pick_c0_c = 1'b1;
      end else if (c1_coh_snoop_busy_i && !c0_coh_snoop_busy_i && c1_dmem_req_valid_i) begin
        idle_pick_c1_c = 1'b1;
      end else if (ext_dma_req_valid_i && !c0_coh_snoop_busy_i && !c1_coh_snoop_busy_i) begin
        idle_pick_dma_c = 1'b1;
      end else if ((u0_v || u1_v) && !c0_coh_snoop_busy_i && !c1_coh_snoop_busy_i) begin
        if (u0_v && u1_v) begin
          idle_pick_upg0_c = !rr_upg_q;
          idle_pick_upg1_c =  rr_upg_q;
        end else if (u0_v) begin
          idle_pick_upg0_c = 1'b1;
        end else begin
          idle_pick_upg1_c = 1'b1;
        end
      end else if (c0_gate_v && c1_gate_v) begin
        idle_pick_c0_c = !rr_core_q;
        idle_pick_c1_c =  rr_core_q;
      end else if (c0_gate_v) begin
        idle_pick_c0_c = 1'b1;
      end else if (c1_gate_v) begin
        idle_pick_c1_c = 1'b1;
      end
    end
  end

  assign ext_dma_req_ready_o = idle_pick_dma_c;
  assign c0_dmem_req_ready_o = idle_pick_c0_c || drain_pick_c0_c;
  assign c1_dmem_req_ready_o = idle_pick_c1_c || drain_pick_c1_c;

  // Directory request / snoop ack
  assign dir_req_valid_c = coh_xbar_en_i && (state_q == X_DIR_REQ) && dir_req_ready_w;
`ifdef MOSAIC_COH_MUTANT_NO_WB_DRAIN
  // NEGATIVE CONTROL: acknowledge directory snoop immediately without waiting
  // for snooped core WB-L1D dirty writeback drain (`o_coh_snoop_busy == 0`).
  assign dir_snoop_ack_c = coh_xbar_en_i && (state_q == X_SNOOP_WAIT) &&
                           (1'b1 || snoop_drain_done_c);
`else
  assign dir_snoop_ack_c = coh_xbar_en_i && (state_q == X_SNOOP_WAIT) && snoop_drain_done_c;
`endif

  // Downstream shared RAM request mux (drain beats take priority during drain states)
  always_comb begin
    sh_dmem_req_valid_o  = 1'b0;
    sh_dmem_req_we_o     = 1'b0;
    sh_dmem_req_dirty_wb_o = 1'b0;
    sh_dmem_req_addr_o   = 64'd0;
    sh_dmem_req_size_o   = 3'd3;
    sh_dmem_req_wstrb_o  = 8'hFF;
    sh_dmem_req_wdata_o  = 64'd0;
    sh_dmem_req_amo_o    = 1'b0;
    sh_dmem_req_amo_op_o = 4'd0;
    sh_dmem_req_aq_o     = 1'b0;
    sh_dmem_req_rl_o     = 1'b0;
    if (coh_xbar_en_i) begin
      if (in_drain_state_c && drain_ram_req_q) begin
        sh_dmem_req_valid_o  = 1'b1;
        sh_dmem_req_we_o     = drain_we_q;
        sh_dmem_req_dirty_wb_o = drain_dirty_wb_q;
        sh_dmem_req_addr_o   = drain_addr_q;
        sh_dmem_req_size_o   = drain_size_q;
        sh_dmem_req_wstrb_o  = drain_wstrb_q;
        sh_dmem_req_wdata_o  = drain_wdata_q;
        sh_dmem_req_amo_o    = drain_amo_q;
        sh_dmem_req_amo_op_o = drain_amo_op_q;
        sh_dmem_req_aq_o     = drain_aq_q;
        sh_dmem_req_rl_o     = drain_rl_q;
      end else if (state_q == X_RAM_REQ) begin
        sh_dmem_req_valid_o  = 1'b1;
        sh_dmem_req_we_o     = cur_we_q;
        sh_dmem_req_dirty_wb_o = cur_dirty_wb_q;
        sh_dmem_req_addr_o   = cur_addr_q;
        sh_dmem_req_size_o   = cur_size_q;
        sh_dmem_req_wstrb_o  = cur_wstrb_q;
        sh_dmem_req_wdata_o  = cur_wdata_q;
        sh_dmem_req_amo_o    = cur_amo_q;
        sh_dmem_req_amo_op_o = cur_amo_op_q;
        sh_dmem_req_aq_o     = cur_aq_q;
        sh_dmem_req_rl_o     = cur_rl_q;
      end
    end
  end

  // Downstream shared RAM response routing
  always_comb begin
    c0_dmem_rsp_valid_o = 1'b0;
    c0_dmem_rsp_rdata_o = 64'd0;
    c0_dmem_rsp_fault_o = 1'b0;
    c1_dmem_rsp_valid_o = 1'b0;
    c1_dmem_rsp_rdata_o = 64'd0;
    c1_dmem_rsp_fault_o = 1'b0;
    ext_dma_rsp_valid_o = 1'b0;
    ext_dma_rsp_fault_o = 1'b0;
    sh_dmem_rsp_ready_o = 1'b0;

    if (coh_xbar_en_i) begin
      if (in_drain_state_c) begin
        if (drain_hold_rsp_q) begin
          if (!drain_src_q) begin
            c0_dmem_rsp_valid_o = 1'b1;
            c0_dmem_rsp_rdata_o = drain_rsp_rdata_q;
            c0_dmem_rsp_fault_o = drain_rsp_fault_q;
          end else begin
            c1_dmem_rsp_valid_o = 1'b1;
            c1_dmem_rsp_rdata_o = drain_rsp_rdata_q;
            c1_dmem_rsp_fault_o = drain_rsp_fault_q;
          end
        end else if (drain_ram_rsp_q) begin
          sh_dmem_rsp_ready_o = 1'b1;
          if (sh_dmem_rsp_valid_i) begin
            if (!drain_src_q) begin
              c0_dmem_rsp_valid_o = 1'b1;
              c0_dmem_rsp_rdata_o = sh_dmem_rsp_rdata_i;
              c0_dmem_rsp_fault_o = sh_dmem_rsp_fault_i;
            end else begin
              c1_dmem_rsp_valid_o = 1'b1;
              c1_dmem_rsp_rdata_o = sh_dmem_rsp_rdata_i;
              c1_dmem_rsp_fault_o = sh_dmem_rsp_fault_i;
            end
          end
        end
      end else if (state_q == X_RAM_RSP) begin
        sh_dmem_rsp_ready_o = 1'b1;
        if (sh_dmem_rsp_valid_i) begin
          if (cur_src_q == 2'd0) begin
            c0_dmem_rsp_valid_o = 1'b1;
            c0_dmem_rsp_rdata_o = sh_dmem_rsp_rdata_i;
            c0_dmem_rsp_fault_o = sh_dmem_rsp_fault_i;
          end else if (cur_src_q == 2'd1) begin
            c1_dmem_rsp_valid_o = 1'b1;
            c1_dmem_rsp_rdata_o = sh_dmem_rsp_rdata_i;
            c1_dmem_rsp_fault_o = sh_dmem_rsp_fault_i;
          end else begin
            ext_dma_rsp_valid_o = 1'b1;
            ext_dma_rsp_fault_o = sh_dmem_rsp_fault_i;
          end
        end
      end else if (state_q == X_HOLD_RSP) begin
        if (cur_src_q == 2'd0) begin
          c0_dmem_rsp_valid_o = 1'b1;
          c0_dmem_rsp_rdata_o = hold_rsp_rdata_q;
          c0_dmem_rsp_fault_o = hold_rsp_fault_q;
        end else if (cur_src_q == 2'd1) begin
          c1_dmem_rsp_valid_o = 1'b1;
          c1_dmem_rsp_rdata_o = hold_rsp_rdata_q;
          c1_dmem_rsp_fault_o = hold_rsp_fault_q;
        end
      end
    end
  end

  assign c0_snoop_valid_o       = c0_snoop_v_q;
  assign c0_snoop_addr_o        = c0_snoop_addr_q;
  assign c0_snoop_bytes_o       = 4'd8;
  assign c0_snoop_all_o         = c0_snoop_all_q;
  assign c1_snoop_valid_o       = c1_snoop_v_q;
  assign c1_snoop_addr_o        = c1_snoop_addr_q;
  assign c1_snoop_bytes_o       = 4'd8;
  assign c1_snoop_all_o         = c1_snoop_all_q;

  assign o_coh_dir_req_ctr_o     = coh_dir_req_ctr_q;
  assign o_coh_snoop_ctr_o       = coh_snoop_ctr_q;
  assign o_coh_wb_drain_ctr_o    = coh_wb_drain_ctr_q;
  assign o_coh_evict_snoop_ctr_o = coh_evict_snoop_ctr_q;
  assign o_coh_upg_ctr_o         = coh_upg_ctr_q;

  // Helper combinational signals for upgrade enqueue and shadow dir tag write
  logic upg0_push_c, upg1_push_c;
  logic dir_sh_tag_we_c;
  logic [IDX_W-1:0] dir_sh_tag_widx_c;
  logic [57:0]      dir_sh_tag_wval_c;

`ifdef MOSAIC_COH_MUTANT_DROP_UPGRADE_HIT
  // NEGATIVE CONTROL: drop CPU-side WB-L1D store-hit upgrade notifications
  assign upg0_push_c = 1'b0 && c0_upg_en_c;
  assign upg1_push_c = 1'b0 && c1_upg_en_c;
`else
  assign upg0_push_c = c0_upg_en_c && !c0_coh_wr_all_i && (upg0_cnt_q < 3'd4);
  assign upg1_push_c = c1_upg_en_c && !c1_coh_wr_all_i && (upg1_cnt_q < 3'd4);
`endif

  assign dir_sh_tag_we_c   = coh_xbar_en_i && dir_resp_valid_w;
  assign dir_sh_tag_widx_c = dir_resp_addr_w[6 +: IDX_W];
  assign dir_sh_tag_wval_c = dir_resp_addr_w[63:6];

  // Unreset clock-only bulk storage writes (Slang [RegisterHasNoReset] clean)
  always_ff @(posedge clk) begin : coh_xbar_sram_ff
    if (upg0_push_c) upg0_tag_q[upg0_tail_q] <= c0_coh_wr_addr_i[63:6];
    if (upg1_push_c) upg1_tag_q[upg1_tail_q] <= c1_coh_wr_addr_i[63:6];
    if (dir_sh_tag_we_c) dir_sh_tag_q[dir_sh_tag_widx_c] <= dir_sh_tag_wval_c;
  end

  // Main resettable FSM & control state
  always_ff @(posedge clk) begin : coh_xbar_ctl_ff
    logic             upg0_pop_v, upg1_pop_v;
    logic [IDX_W-1:0] ridx_v;
    logic             take_v;
    logic             is_upg_v, is_all_v, is_cache_v;
    logic [1:0]       src_v;
    logic [2:0]       dop_v;
    logic [63:0]      addr_v;
    logic [IDX_W-1:0] idx_v;
    logic [57:0]      tag_v;
    logic             evict_need_v;
    logic             peer_has_v;
    logic [1:0]       ev_t_v, ev_wait_v;

    if (rst) begin
      state_q               <= X_IDLE;
      rr_core_q             <= 1'b0;
      rr_upg_q              <= 1'b0;
      drain_rr_q            <= 1'b0;
      dir_sh_valid_q        <= {NUM_LINES{1'b0}};
      dir_sh_h0_q           <= {NUM_LINES{1'b0}};
      dir_sh_h1_q           <= {NUM_LINES{1'b0}};
      upg0_head_q           <= 2'd0;
      upg0_tail_q           <= 2'd0;
      upg0_cnt_q            <= 3'd0;
      upg0_all_q            <= 1'b0;
      upg1_head_q           <= 2'd0;
      upg1_tail_q           <= 2'd0;
      upg1_cnt_q            <= 3'd0;
      upg1_all_q            <= 1'b0;
      cur_src_q             <= 2'd0;
      cur_is_upg_q          <= 1'b0;
      cur_is_all_q          <= 1'b0;
      cur_dir_op_q          <= OP_GETS;
      cur_we_q              <= 1'b0;
      cur_dirty_wb_q        <= 1'b0;
      cur_addr_q            <= 64'd0;
      cur_size_q            <= 3'd3;
      cur_wstrb_q           <= 8'hFF;
      cur_wdata_q           <= 64'd0;
      cur_amo_q             <= 1'b0;
      cur_amo_op_q          <= 4'd0;
      cur_aq_q              <= 1'b0;
      cur_rl_q              <= 1'b0;
      snoop_targets_q       <= 2'b00;
      snoop_settle_q        <= 2'd0;
      drain_ram_req_q       <= 1'b0;
      drain_ram_rsp_q       <= 1'b0;
      drain_src_q           <= 1'b0;
      drain_wb_seen_q       <= 1'b0;
      drain_we_q            <= 1'b0;
      drain_dirty_wb_q      <= 1'b0;
      drain_addr_q          <= 64'd0;
      drain_size_q          <= 3'd3;
      drain_wstrb_q         <= 8'hFF;
      drain_wdata_q         <= 64'd0;
      drain_amo_q           <= 1'b0;
      drain_amo_op_q        <= 4'd0;
      drain_aq_q            <= 1'b0;
      drain_rl_q            <= 1'b0;
      drain_hold_rsp_q      <= 1'b0;
      drain_rsp_rdata_q     <= 64'd0;
      drain_rsp_fault_q     <= 1'b0;
      drain_c0_rd_pend_q    <= 1'b0;
      drain_c1_rd_pend_q    <= 1'b0;
      drain_c0_rd_addr_q    <= 64'd0;
      drain_c1_rd_addr_q    <= 64'd0;
      drain_c0_rd_all_q     <= 1'b0;
      drain_c1_rd_all_q     <= 1'b0;
      hold_rsp_rdata_q      <= 64'd0;
      hold_rsp_fault_q      <= 1'b0;
      c0_snoop_v_q          <= 1'b0;
      c0_snoop_addr_q       <= 64'd0;
      c0_snoop_all_q        <= 1'b0;
      c1_snoop_v_q          <= 1'b0;
      c1_snoop_addr_q       <= 64'd0;
      c1_snoop_all_q        <= 1'b0;
      coh_dir_req_ctr_q     <= 32'd0;
      coh_snoop_ctr_q       <= 32'd0;
      coh_wb_drain_ctr_q    <= 32'd0;
      coh_evict_snoop_ctr_q <= 32'd0;
      coh_upg_ctr_q         <= 32'd0;
    end else begin
      // Default 1-cycle snoop pulses
      c0_snoop_v_q   <= 1'b0;
      c0_snoop_all_q <= 1'b0;
      c1_snoop_v_q   <= 1'b0;
      c1_snoop_all_q <= 1'b0;

      if (!coh_xbar_en_i) begin
        state_q <= X_IDLE;
      end else begin
        // Wave 15B-1: On pod mode-transition Flash-Invalidate barrier, clear
        // stale Split-mode upgrade queues (and shadow sharers when idle) so
        // no obsolete Split upgrade can fire during/after mode transition.
        if (pod_flash_inv_i) begin
          if (state_q == X_IDLE) begin
            dir_sh_h0_q <= {NUM_LINES{1'b0}};
            dir_sh_h1_q <= {NUM_LINES{1'b0}};
          end
          upg0_head_q <= 2'd0;
          upg0_tail_q <= 2'd0;
          upg0_cnt_q  <= 3'd0;
          upg0_all_q  <= 1'b0;
          upg1_head_q <= 2'd0;
          upg1_tail_q <= 2'd0;
          upg1_cnt_q  <= 3'd0;
          upg1_all_q  <= 1'b0;
        end else begin
          // -----------------------------------------------------------------
          // Upgrade queue push / pop bookkeeping
          // -----------------------------------------------------------------
          upg0_pop_v = idle_pick_upg0_c && !upg0_all_q && (upg0_cnt_q != 3'd0);
          upg1_pop_v = idle_pick_upg1_c && !upg1_all_q && (upg1_cnt_q != 3'd0);

`ifndef MOSAIC_COH_MUTANT_DROP_UPGRADE_HIT
          if (c0_upg_en_c && (c0_coh_wr_all_i || (upg0_cnt_q == 3'd4))) begin
            upg0_all_q <= 1'b1;
          end else if (idle_pick_upg0_c && upg0_all_q) begin
            upg0_all_q <= 1'b0;
          end
          if (c1_upg_en_c && (c1_coh_wr_all_i || (upg1_cnt_q == 3'd4))) begin
            upg1_all_q <= 1'b1;
          end else if (idle_pick_upg1_c && upg1_all_q) begin
            upg1_all_q <= 1'b0;
          end
`endif
          if (upg0_push_c) upg0_tail_q <= upg0_tail_q + 2'd1;
          if (upg0_pop_v)  upg0_head_q <= upg0_head_q + 2'd1;
          upg0_cnt_q <= upg0_cnt_q + 3'(upg0_push_c) - 3'(upg0_pop_v);

          if (upg1_push_c) upg1_tail_q <= upg1_tail_q + 2'd1;
          if (upg1_pop_v)  upg1_head_q <= upg1_head_q + 2'd1;
          upg1_cnt_q <= upg1_cnt_q + 3'(upg1_push_c) - 3'(upg1_pop_v);
        end

        // -------------------------------------------------------------------
        // Update shadow directory metadata whenever u_dir responds
        // -------------------------------------------------------------------
        if (dir_resp_valid_w) begin
          ridx_v                 = dir_resp_addr_w[6 +: IDX_W];
          dir_sh_valid_q[ridx_v] <= 1'b1;
          dir_sh_h0_q[ridx_v]    <= dir_resp_sharers_w[0];
          dir_sh_h1_q[ridx_v]    <= dir_resp_sharers_w[1];
        end

        // -------------------------------------------------------------------
        // Main Crossbar FSM
        // -------------------------------------------------------------------
        unique case (state_q)
          X_IDLE: begin
            take_v       = 1'b0;
            is_upg_v     = 1'b0;
            is_all_v     = 1'b0;
            is_cache_v   = 1'b0;
            src_v        = 2'd0;
            dop_v        = OP_GETS;
            addr_v       = 64'd0;
            evict_need_v = 1'b0;
            peer_has_v   = 1'b0;
            ev_t_v       = 2'b00;
            ev_wait_v    = 2'b00;

            if (idle_pick_dma_c) begin
              take_v     = 1'b1;
              src_v      = 2'd2;
              is_cache_v = mosaic_cfg_pkg::mosaic_pa_cacheable(ext_dma_req_addr_i);
              dop_v      = OP_DMA_WRITE;
              addr_v     = ext_dma_req_addr_i;
              cur_we_q   <= 1'b1;
              cur_size_q <= 3'd3;
              cur_wstrb_q<= ext_dma_req_wstrb_i;
              cur_wdata_q<= ext_dma_req_wdata_i;
              cur_amo_q  <= 1'b0;
              cur_amo_op_q <= 4'd0;
              cur_aq_q   <= 1'b0;
              cur_rl_q   <= 1'b0;
            end else if (idle_pick_upg0_c) begin
              take_v     = 1'b1;
              src_v      = 2'd0;
              is_upg_v   = 1'b1;
              is_all_v   = upg0_all_q;
              is_cache_v = 1'b1;
              dop_v      = OP_GETM;
              addr_v     = {upg0_tag_q[upg0_head_q], 6'd0};
              rr_upg_q   <= 1'b1;
              cur_we_q   <= 1'b1;
              cur_size_q <= 3'd3;
              cur_wstrb_q<= 8'hFF;
              cur_wdata_q<= 64'd0;
              cur_amo_q  <= 1'b0;
              coh_upg_ctr_q <= coh_upg_ctr_q + 32'd1;
            end else if (idle_pick_upg1_c) begin
              take_v     = 1'b1;
              src_v      = 2'd1;
              is_upg_v   = 1'b1;
              is_all_v   = upg1_all_q;
              is_cache_v = 1'b1;
              dop_v      = OP_GETM;
              addr_v     = {upg1_tag_q[upg1_head_q], 6'd0};
              rr_upg_q   <= 1'b0;
              cur_we_q   <= 1'b1;
              cur_size_q <= 3'd3;
              cur_wstrb_q<= 8'hFF;
              cur_wdata_q<= 64'd0;
              cur_amo_q  <= 1'b0;
              coh_upg_ctr_q <= coh_upg_ctr_q + 32'd1;
            end else if (idle_pick_c0_c) begin
              take_v     = 1'b1;
              src_v      = 2'd0;
              rr_core_q  <= 1'b1;
              addr_v     = c0_dmem_req_addr_i;
              is_cache_v = mosaic_cfg_pkg::mosaic_pa_cacheable(c0_dmem_req_addr_i);
              idx_v      = c0_dmem_req_addr_i[6 +: IDX_W];
              tag_v      = c0_dmem_req_addr_i[63:6];
              peer_has_v = dir_sh_valid_q[idx_v] && (dir_sh_tag_q[idx_v] == tag_v) &&
                           dir_sh_h1_q[idx_v];
              if (c0_dmem_req_amo_i) dop_v = OP_GETM;
              else if (c0_dmem_req_we_i) dop_v = peer_has_v ? OP_GETM : OP_EVICT_WB;
              else dop_v = OP_GETS;
              cur_we_q     <= c0_dmem_req_we_i;
              cur_size_q   <= c0_dmem_req_size_i;
              cur_wstrb_q  <= c0_dmem_req_wstrb_i;
              cur_wdata_q  <= c0_dmem_req_wdata_i;
              cur_amo_q    <= c0_dmem_req_amo_i;
              cur_amo_op_q <= c0_dmem_req_amo_op_i;
              cur_aq_q     <= c0_dmem_req_aq_i;
              cur_rl_q     <= c0_dmem_req_rl_i;
            end else if (idle_pick_c1_c) begin
              take_v     = 1'b1;
              src_v      = 2'd1;
              rr_core_q  <= 1'b0;
              addr_v     = c1_dmem_req_addr_i;
              is_cache_v = mosaic_cfg_pkg::mosaic_pa_cacheable(c1_dmem_req_addr_i);
              idx_v      = c1_dmem_req_addr_i[6 +: IDX_W];
              tag_v      = c1_dmem_req_addr_i[63:6];
              peer_has_v = dir_sh_valid_q[idx_v] && (dir_sh_tag_q[idx_v] == tag_v) &&
                           dir_sh_h0_q[idx_v];
              if (c1_dmem_req_amo_i) dop_v = OP_GETM;
              else if (c1_dmem_req_we_i) dop_v = peer_has_v ? OP_GETM : OP_EVICT_WB;
              else dop_v = OP_GETS;
              cur_we_q     <= c1_dmem_req_we_i;
              cur_size_q   <= c1_dmem_req_size_i;
              cur_wstrb_q  <= c1_dmem_req_wstrb_i;
              cur_wdata_q  <= c1_dmem_req_wdata_i;
              cur_amo_q    <= c1_dmem_req_amo_i;
              cur_amo_op_q <= c1_dmem_req_amo_op_i;
              cur_aq_q     <= c1_dmem_req_aq_i;
              cur_rl_q     <= c1_dmem_req_rl_i;
            end

            if (take_v) begin
              cur_src_q    <= src_v;
              cur_dirty_wb_q <= (idle_pick_c0_c && c0_dmem_req_dirty_wb_i) ||
                                (idle_pick_c1_c && c1_dmem_req_dirty_wb_i);
              cur_is_upg_q <= is_upg_v;
              cur_is_all_q <= is_all_v;
              cur_dir_op_q <= dop_v;
              cur_addr_q   <= addr_v;

              idx_v = addr_v[6 +: IDX_W];
              tag_v = addr_v[63:6];
`ifdef MOSAIC_COH_MUTANT_NO_EVICT_SNOOP
              // NEGATIVE CONTROL: skip capacity eviction snoop on directory tag conflict
              evict_need_v = 1'b0 && dir_sh_valid_q[idx_v] && (dir_sh_tag_q[idx_v] != tag_v);
`elsif MOSAIC_COH_MUTANT_EVICT_WB_BYPASS
              // NEGATIVE CONTROL (P0-15): pre-fix OP_EVICT_WB bypass skips eviction snoop
              evict_need_v = is_cache_v && !is_all_v && (dop_v != OP_EVICT_WB) &&
                             dir_sh_valid_q[idx_v] && (dir_sh_tag_q[idx_v] != tag_v) &&
                             (dir_sh_h0_q[idx_v] || dir_sh_h1_q[idx_v]);
`else
              // P0-15: Do NOT let OP_EVICT_WB overwrite a foreign dirty/shared tag in
              // direct-mapped u_dir without first snooping & draining the colliding slot!
              evict_need_v = is_cache_v && !is_all_v &&
                             dir_sh_valid_q[idx_v] && (dir_sh_tag_q[idx_v] != tag_v) &&
                             (dir_sh_h0_q[idx_v] || dir_sh_h1_q[idx_v]);
`endif
              if (is_all_v) begin
                // Multi-line upgrade overflow: flush peer's entire L1D & Tile-L0 cleanly
                snoop_targets_q <= (src_v == 2'd0) ? 2'b10 : 2'b01;
                snoop_settle_q  <= 2'd0;
                drain_wb_seen_q <= 1'b0;
                if (src_v == 2'd0) begin
                  c1_snoop_v_q    <= 1'b1;
                  c1_snoop_all_q  <= 1'b1;
                  dir_sh_h1_q     <= {NUM_LINES{1'b0}};
                end else begin
                  c0_snoop_v_q    <= 1'b1;
                  c0_snoop_all_q  <= 1'b1;
                  dir_sh_h0_q     <= {NUM_LINES{1'b0}};
                end
                coh_snoop_ctr_q <= coh_snoop_ctr_q + 32'd1;
                state_q         <= X_EVICT_WAIT;
              end else if (!is_cache_v) begin
                state_q <= X_RAM_REQ;
              end else if (pod_fused_mode_i && (src_v != 2'd2)) begin
                // Fused Mode (unified single hart on pa[6]-interleaved Tile-L0):
                // bypass intra-pod Slice 0 <-> Slice 1 directory ping-pong snoops
                // while still keeping external DMA writes (src_v == 2) coherent.
                state_q <= is_upg_v ? X_IDLE : X_RAM_REQ;
              end else if (pod_fused_mode_i && (src_v == 2'd2)) begin
                // P0-15: External DMA write in Fused Mode: snoop BOTH cores/banks and
                // wait in X_SNOOP_WAIT until both cores finish WB-L1D drain before RAM write!
                snoop_targets_q <= 2'b11;
                snoop_settle_q  <= 2'd0;
                drain_wb_seen_q <= 1'b0;
                c0_snoop_v_q    <= 1'b1;
                c0_snoop_addr_q <= {addr_v[63:6], 6'd0};
                c1_snoop_v_q    <= 1'b1;
                c1_snoop_addr_q <= {addr_v[63:6], 6'd0};
                coh_snoop_ctr_q <= coh_snoop_ctr_q + 32'd1;
`ifdef MOSAIC_COH_MUTANT_FUSED_DMA_NO_WAIT
                state_q         <= X_RAM_REQ;
`else
                state_q         <= X_SNOOP_WAIT;
`endif
              end else if (evict_need_v) begin
                // Directory capacity eviction: snoop & drain old sharers/owner before replacing slot.
                // Never synchronously wait on the requesting core's own bus miss (it latches the
                // snoop and drains immediately once its refill completes, prioritized in X_IDLE).
                ev_t_v = {dir_sh_h1_q[idx_v], dir_sh_h0_q[idx_v]};
                if (is_upg_v || (src_v == 2'd2)) begin
                  ev_wait_v = ev_t_v;
                end else if (src_v == 2'd0) begin
                  ev_wait_v = ev_t_v & 2'b10;
                end else begin
                  ev_wait_v = ev_t_v & 2'b01;
                end
                snoop_targets_q <= ev_wait_v;
                snoop_settle_q  <= 2'd0;
                drain_wb_seen_q <= 1'b0;
                if (ev_t_v[0]) begin
                  c0_snoop_v_q    <= 1'b1;
                  c0_snoop_addr_q <= {dir_sh_tag_q[idx_v], 6'd0};
                end
                if (ev_t_v[1]) begin
                  c1_snoop_v_q    <= 1'b1;
                  c1_snoop_addr_q <= {dir_sh_tag_q[idx_v], 6'd0};
                end
                dir_sh_h0_q[idx_v]    <= 1'b0;
                dir_sh_h1_q[idx_v]    <= 1'b0;
                coh_snoop_ctr_q       <= coh_snoop_ctr_q + 32'd1;
                coh_evict_snoop_ctr_q <= coh_evict_snoop_ctr_q + 32'd1;
                state_q               <= (ev_wait_v != 2'b00) ? X_EVICT_WAIT : X_DIR_REQ;
              end else begin
                state_q <= X_DIR_REQ;
              end
            end
          end

          X_EVICT_WAIT, X_SNOOP_WAIT: begin
            if (snoop_settle_q < 2'd3) begin
              snoop_settle_q <= snoop_settle_q + 2'd1;
            end

            // Service any snooped core's RAM beats (refill or dirty WB) in-place!
            if (drain_hold_rsp_q) begin
              if ((!drain_src_q && c0_dmem_rsp_ready_i) ||
                  ( drain_src_q && c1_dmem_rsp_ready_i)) begin
                drain_hold_rsp_q <= 1'b0;
              end
            end else if (drain_ram_rsp_q) begin
              if (sh_dmem_rsp_valid_i) begin
                drain_ram_rsp_q <= 1'b0;
                if ((!drain_src_q && !c0_dmem_rsp_ready_i) ||
                    ( drain_src_q && !c1_dmem_rsp_ready_i)) begin
                  drain_hold_rsp_q  <= 1'b1;
                  drain_rsp_rdata_q <= sh_dmem_rsp_rdata_i;
                  drain_rsp_fault_q <= sh_dmem_rsp_fault_i;
                end
              end
            end else if (drain_ram_req_q) begin
              if (sh_dmem_req_ready_i) begin
                drain_ram_req_q <= 1'b0;
                drain_ram_rsp_q <= 1'b1;
              end
            end else if (drain_pick_c0_c) begin
              drain_ram_req_q <= 1'b1;
              drain_src_q     <= 1'b0;
              drain_rr_q      <= 1'b1;
              drain_we_q      <= c0_dmem_req_we_i;
              drain_dirty_wb_q <= c0_dmem_req_dirty_wb_i;
              drain_addr_q    <= c0_dmem_req_addr_i;
              drain_size_q    <= c0_dmem_req_size_i;
              drain_wstrb_q   <= c0_dmem_req_wstrb_i;
              drain_wdata_q   <= c0_dmem_req_wdata_i;
              drain_amo_q     <= c0_dmem_req_amo_i;
              drain_amo_op_q  <= c0_dmem_req_amo_op_i;
              drain_aq_q      <= c0_dmem_req_aq_i;
              drain_rl_q      <= c0_dmem_req_rl_i;
              if (c0_dmem_req_we_i) begin
                drain_wb_seen_q    <= 1'b1;
                coh_wb_drain_ctr_q <= coh_wb_drain_ctr_q + 32'd1;
              end else if (mosaic_cfg_pkg::mosaic_pa_cacheable(c0_dmem_req_addr_i)) begin
                if (!drain_c0_rd_pend_q) begin
                  drain_c0_rd_pend_q <= 1'b1;
                  drain_c0_rd_addr_q <= {c0_dmem_req_addr_i[63:6], 6'd0};
                end else if (drain_c0_rd_addr_q[63:6] != c0_dmem_req_addr_i[63:6]) begin
                  drain_c0_rd_all_q  <= 1'b1;
                end
              end
            end else if (drain_pick_c1_c) begin
              drain_ram_req_q <= 1'b1;
              drain_src_q     <= 1'b1;
              drain_rr_q      <= 1'b0;
              drain_we_q      <= c1_dmem_req_we_i;
              drain_dirty_wb_q <= c1_dmem_req_dirty_wb_i;
              drain_addr_q    <= c1_dmem_req_addr_i;
              drain_size_q    <= c1_dmem_req_size_i;
              drain_wstrb_q   <= c1_dmem_req_wstrb_i;
              drain_wdata_q   <= c1_dmem_req_wdata_i;
              drain_amo_q     <= c1_dmem_req_amo_i;
              drain_amo_op_q  <= c1_dmem_req_amo_op_i;
              drain_aq_q      <= c1_dmem_req_aq_i;
              drain_rl_q      <= c1_dmem_req_rl_i;
              if (c1_dmem_req_we_i) begin
                drain_wb_seen_q    <= 1'b1;
                coh_wb_drain_ctr_q <= coh_wb_drain_ctr_q + 32'd1;
              end else if (mosaic_cfg_pkg::mosaic_pa_cacheable(c1_dmem_req_addr_i)) begin
                if (!drain_c1_rd_pend_q) begin
                  drain_c1_rd_pend_q <= 1'b1;
                  drain_c1_rd_addr_q <= {c1_dmem_req_addr_i[63:6], 6'd0};
                end else if (drain_c1_rd_addr_q[63:6] != c1_dmem_req_addr_i[63:6]) begin
                  drain_c1_rd_all_q  <= 1'b1;
                end
              end
            end else if (state_q == X_EVICT_WAIT) begin
              if (snoop_drain_done_c) begin
                if (drain_c0_rd_pend_q) begin
                  c0_snoop_v_q       <= 1'b1;
                  c0_snoop_addr_q    <= drain_c0_rd_addr_q;
                  c0_snoop_all_q     <= drain_c0_rd_all_q;
                  drain_c0_rd_pend_q <= 1'b0;
                  drain_c0_rd_all_q  <= 1'b0;
                end
                if (drain_c1_rd_pend_q) begin
                  c1_snoop_v_q       <= 1'b1;
                  c1_snoop_addr_q    <= drain_c1_rd_addr_q;
                  c1_snoop_all_q     <= drain_c1_rd_all_q;
                  drain_c1_rd_pend_q <= 1'b0;
                  drain_c1_rd_all_q  <= 1'b0;
                end
                state_q <= cur_is_all_q ? X_IDLE : X_DIR_REQ;
              end
            end else begin
              // X_SNOOP_WAIT: dir_snoop_ack_c completes u_dir on this clock edge!
              if (dir_snoop_ack_c) begin
                if (drain_c0_rd_pend_q) begin
                  c0_snoop_v_q       <= 1'b1;
                  c0_snoop_addr_q    <= drain_c0_rd_addr_q;
                  c0_snoop_all_q     <= drain_c0_rd_all_q;
                  drain_c0_rd_pend_q <= 1'b0;
                  drain_c0_rd_all_q  <= 1'b0;
                end
                if (drain_c1_rd_pend_q) begin
                  c1_snoop_v_q       <= 1'b1;
                  c1_snoop_addr_q    <= drain_c1_rd_addr_q;
                  c1_snoop_all_q     <= drain_c1_rd_all_q;
                  drain_c1_rd_pend_q <= 1'b0;
                  drain_c1_rd_all_q  <= 1'b0;
                end
                state_q <= cur_is_upg_q ? X_IDLE : X_RAM_REQ;
              end
            end
          end

          X_DIR_REQ: begin
            if (dir_req_ready_w) begin
              coh_dir_req_ctr_q <= coh_dir_req_ctr_q + 32'd1;
              state_q           <= X_DIR_WAIT;
            end
          end

          X_DIR_WAIT: begin
            if (dir_snoop_inv_valid_w) begin
              snoop_targets_q <= dir_snoop_inv_targets_w;
              snoop_settle_q  <= 2'd0;
              drain_wb_seen_q <= 1'b0;
              if (dir_snoop_inv_targets_w[0]) begin
                c0_snoop_v_q    <= 1'b1;
                c0_snoop_addr_q <= dir_snoop_inv_addr_w;
              end
              if (dir_snoop_inv_targets_w[1]) begin
                c1_snoop_v_q    <= 1'b1;
                c1_snoop_addr_q <= dir_snoop_inv_addr_w;
              end
              coh_snoop_ctr_q <= coh_snoop_ctr_q + 32'd1;
              state_q         <= X_SNOOP_WAIT;
            end else if (dir_resp_valid_w) begin
              state_q <= cur_is_upg_q ? X_IDLE : X_RAM_REQ;
            end
          end

          X_RAM_REQ: begin
            if (sh_dmem_req_ready_i) begin
              state_q <= X_RAM_RSP;
            end
          end

          X_RAM_RSP: begin
            if (sh_dmem_rsp_valid_i) begin
              if ((cur_src_q == 2'd0 && !c0_dmem_rsp_ready_i) ||
                  (cur_src_q == 2'd1 && !c1_dmem_rsp_ready_i)) begin
                hold_rsp_rdata_q <= sh_dmem_rsp_rdata_i;
                hold_rsp_fault_q <= sh_dmem_rsp_fault_i;
                state_q          <= X_HOLD_RSP;
              end else begin
                state_q <= X_IDLE;
              end
            end
          end

          X_HOLD_RSP: begin
            if ((cur_src_q == 2'd0 && c0_dmem_rsp_ready_i) ||
                (cur_src_q == 2'd1 && c1_dmem_rsp_ready_i) ||
                (cur_src_q == 2'd2)) begin
              state_q <= X_IDLE;
            end
          end

          default: state_q <= X_IDLE;
        endcase
      end
    end
  end

endmodule : mosaic_dualcore_coh_xbar

`default_nettype wire
