// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_fused_dualcore -- Synthesizable Live Dual-Core & Power-of-2 Pairwise
// Pod Fusion Complex (`W2 Pod`: 2xW1 <-> W2, `W4 Pod`: 2xW2 <-> W4,
// `W8 Pod`: 2xW4 <-> W8).
//
// Integrates:
//   * Two live RV64 `mosaic_core` instances (`u_c0`, `u_c1`) for full legacy
//     unit compatibility (`pod_exec_en_i == 0`).
//   * Wave 15B-1 Live Power-of-2 Pairwise Pod RV64IM Execution Engine
//     (`pod_exec_en_i == 1`, parameterized by `BASE_WIDTH = 1, 2, 4`):
//       - Split Mode (`FS_INDEPENDENT`): Slice 0 & Slice 1 execute independent
//         RV64IM harts at `BASE_WIDTH` each over private `4 KiB` Tile-L0 banks
//         with cross-slice SWMR snoop invalidations routed via `u_coh_xbar`.
//       - Fused Mode (`FS_FUSED_RUN`): Collective `2 * BASE_WIDTH` fetch/steer/
//         execute across Slice 0 and Slice 1:
//           * Producer-Consumer Co-Steering (`pod_steer_c`): tracks last-writer
//             slice (`rd_slice_q[0:31]`) and 1-cycle pod-ring freshness
//             (`rd_fresh_q[0:31]`) so short dependent ALU chains stay local on
//             one slice (0-cycle intra-slice bypass) while independent ops
//             spread evenly across Slice 0 and Slice 1 without 1-cycle cross-
//             slice forwarding bubbles.
//           * Joint Cross-Slice LSQ Bridge (`pod_lsq_bridge`): 8-entry store
//             queue tagged with global `u_drob` age order providing 0-cycle
//             same-slice & cross-slice byte-exact store-to-load forwarding,
//             partial-overlap ordering stalls, and full drain before split.
//           * Split/Merge Tile-L0 Coherency (`u_tile_l0_coh`,
//             `mosaic_tile_l0_pod_coh`): 1-cycle Flash-Invalidate on mode
//             transitions + automatic `pa[6]` bank-interleaving (`8 KiB` 2-bank)
//             feeding both slices' LSUs in parallel with zero 3-port SRAM.
//   * `mosaic_core_fusion` (`u_fusion`), `mosaic_distributed_rob` (`u_drob`),
//     and `mosaic_dualcore_coh_xbar` (`u_coh_xbar`).
//
// Pedagogical Design Notes (UW-Madison ECE 551 + ECE 552):
//   1. Why Synthesis Cannot Invent Cross-Slice Co-Steering (ECE 552):
//        A naive round-robin steerer bounces dependent ALU chains across the
//        1-cycle inter-slice ring on every instruction, destroying fused IPC.
//        Tracking `rd_slice_q` + `rd_fresh_q` in `pod_steer_c` exploits dataflow
//        locality (0-cycle local bypass vs 1-cycle peer ring) while still
//        load-balancing independent ILP chains across both slices.
//   2. Why Joint Cross-Slice LSQ Ordering Matters (ECE 552):
//        When Slice 0 issues an older store and Slice 1 issues a younger load
//        in `FS_FUSED_RUN`, independent private store buffers would return stale
//        RAM data. Tagging all active stores in `pod_lsq_bridge` with global
//        `u_drob`-synchronized sequence ages enables byte-exact cross-slice
//        forwarding and strict partial-overlap serialization.
//   3. Silicon Hygiene (ECE 551):
//        All bulk pod arrays (`pod_s{0,1}_rf_q`, `pod_s{0,1}_fq_q`,
//        `pod_sq_*_q`) reside in a clock-only unreset `always_ff @(posedge clk)`
//        block paired with tiny resettable valid vectors (`[RegisterHasNoReset]`
//        clean, `0` `$mod`/`$div`/`$dlatch`).
// ============================================================================

`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*o_c0_local_*_cnt_o*"
lint_off -rule PINMISSING -file "*" -match "*o_c1_donor_*_cnt_o*"
lint_off -rule PINMISSING -file "*" -match "*o_l0_bank*_hits_o*"
lint_off -rule PINMISSING -file "*" -match "*o_mode_transition_cyc_o*"
lint_off -rule PINMISSING -file "*" -match "*o_last_transition_cyc_o*"
lint_off -rule PINMISSING -file "*" -match "*tma_pmu_*"
lint_off -rule PINMISSING -file "*" -match "*tma_diag_pmu_*"
lint_off -rule PINMISSING -file "*" -match "*chimera_*"
`verilog
`endif

`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_pkg.sv"
`include "mosaic_uop_pkg.sv"
`include "mosaic_csr_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */

localparam int unsigned FUS_XLEN     = mosaic_cfg_pkg::MOSAIC_XLEN;
localparam int unsigned FUS_HART_W   = mosaic_id_pkg::MOSAIC_ID_W_HART;
localparam int unsigned FUS_FETCH_N  = mosaic_cfg_pkg::MOSAIC_FETCH_OUTSTANDING;
localparam int unsigned FUS_REQ_ID_W = (FUS_FETCH_N <= 1) ? 1 : $clog2(FUS_FETCH_N);
localparam int unsigned FUS_EPOCH_W  = ((mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES <= 1)
                                        ? 2 : $clog2(mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES) + 1);
localparam int unsigned FUS_RET_N        = mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH;
localparam int unsigned FUS_CNT_W        = $clog2(FUS_RET_N + 1);
localparam int unsigned FUS_SUM_W        = $clog2(2 * FUS_RET_N + 1);
localparam int unsigned FUS_RD_W         = 5;
localparam int unsigned DROB_SEG_ENTRIES = (FUS_RET_N <= 2) ? 4 : ((FUS_RET_N <= 4) ? 8 : 16);
localparam int unsigned DROB_TOTAL_CAP   = 4 * DROB_SEG_ENTRIES;
localparam int unsigned DROB_CNT_W       = $clog2(DROB_TOTAL_CAP + 1);
localparam int unsigned DROB_Q_N         = (FUS_RET_N <= 2) ? 16 : ((FUS_RET_N <= 4) ? 64 : 128);
localparam int unsigned DROB_Q_PTR_W     = $clog2(DROB_Q_N);
localparam int unsigned DROB_Q_CNT_W     = $clog2(DROB_Q_N + 1);
`ifdef MOSAIC_VEC_ENABLE
localparam bit          FUS_VEC_ENABLE_DEF = (`MOSAIC_VEC_ENABLE != 0);
`else
localparam bit          FUS_VEC_ENABLE_DEF = 1'b1;
`endif

module mosaic_fused_dualcore #(
    parameter logic [63:0] CORE0_RESET_PC       = mosaic_cfg_pkg::MOSAIC_RESET_VECTOR,
    parameter logic [63:0] CORE1_RESET_PC       = mosaic_cfg_pkg::MOSAIC_RESET_VECTOR,
    parameter int unsigned BASE_WIDTH           = FUS_RET_N,
    parameter bit          ENABLE_TRIMODE_DCLS  = 1'b0,
    // Wave 21 P0-POD-0: True Dual-W2 W4 Pod Hardware Execution + Full DCLS
    //   TRUE_POD_EN      : 1 = run real compiled RVA23 ELFs on u_c0/u_c1 in all 3 modes
    //                      (prunes legacy synthetic RV64IM engine cleanly);
    //                      0 = preserve 100% bit-exact legacy compatibility.
    //   SPLIT_W2_PACE_EN : 1 = enforce symmetric 2W+2W <= 4W admission pacing in SPLIT mode.
    //   L0_XOR_BANK_HASH : 1 = enable pa[6]^pa[12] Fused bank hash in u_tile_l0_coh.
    //   L0_SYNC_TAG_RD   : 1 = pure synchronous 1RW $mem_v2 tag+data SRAMs in u_tile_l0_coh.
    //   DCLS_TIME_SKEW   : Temporal diversity skew (cycles) in u_trimode_dcls.
    parameter bit          TRUE_POD_EN          = 1'b0,
    parameter bit          TRUE_DONOR_POD_EN    = 1'b0,
    parameter bit          SPLIT_W2_PACE_EN     = 1'b0,
    parameter bit          L0_XOR_BANK_HASH     = 1'b0,
    parameter bit          L0_SYNC_TAG_RD       = 1'b0,
    parameter int unsigned POD_L0_BANK_LINES    = 64,
    parameter int unsigned COH_DIR_LINES        = 64,
    parameter bit          ENABLE_LEGACY_DROB   = !TRUE_POD_EN,
    parameter int unsigned DCLS_TIME_SKEW       = 2,
    // Canonical mosaic_core SKU forwarding parameters (defaults match mosaic_core exactly)
    parameter bit          VEC_ENABLE           = FUS_VEC_ENABLE_DEF,
    parameter int unsigned BR_CKPTS             = 16,
    parameter bit          VEC_COMPACT_PIPE128  = 1'b0,
    parameter bit          GENERATE_UNCONV      = 1'b1,
    parameter bit          PMM_PMLEN16_EN       = 1'b0,
    parameter bit          ENABLE_PG16K         = 1'b1,
    parameter int unsigned CORE_FE_LBUF_LINES   = 0,
    parameter int unsigned CORE_LB_DEPTH        = 0,
    parameter int unsigned CORE_BPU_UPD_N       = 0,
    parameter int unsigned CORE_FE_PF_N         = 0,
    parameter bit          L1_REG_DOUT_EN       = 1'b0,
    parameter bit          ICG_EN               = 1'b1,
    // Wave 25 full-stack & lean F2 parameter synchronization
    parameter bit          ENABLE_LLB              = GENERATE_UNCONV,
    parameter bit          ENABLE_W22_CSRS         = 1'b1,
    parameter bit          ENABLE_AUX6_RENAME      = (mosaic_cfg_pkg::MOSAIC_DISPATCH_WIDTH >= 4),
    parameter bit          ENABLE_CHIMERA_VM_FETCH = 1'b0,
    parameter bit          SYNC_PRED_SRAM          = 1'b0,
    parameter bit          ENABLE_CORE_TILE_L0     = GENERATE_UNCONV,
    parameter bit          USE_ICS55_HARD_SRAM     = 1'b0,
    parameter bit          OMNI_EN                 = 1'b0,
    parameter bit          COLD_SHADOW_BANK_EN     = OMNI_EN,
    parameter bit          CHIMERA_NANO_EN         = 1'b0,
    parameter int unsigned CORE_TLB_SETS           = 16,
    parameter int unsigned CORE_TLB_WAYS           = 4,
    /* verilator lint_off UNUSEDPARAM */
    parameter bit          ENABLE_TMA_PMU          = 1'b0,
    parameter int unsigned POD_STEER_MODE          = 1,
    parameter int unsigned POD_STEER_BIAS          = 2
    /* verilator lint_on UNUSEDPARAM */
) (
    input  logic                          clk,
    input  logic                          rst,

    // Core enables & Wave 5 runtime core controls
    input  logic [1:0]                    core_en_i,
    input  logic                          fe_fast_fetch_en_i,
    input  logic                          fe_bpu_en_i,
    input  logic                          fab_dyn_i,
    input  logic                          cache_en_i,

    // OS / cooperative FUSE / SPLIT protocol inputs
    input  logic                          fuse_req_i,
    input  logic                          split_req_i,
    input  logic                          sw_coop_ack_i,
    input  logic [7:0]                    pending_obligations_i,
    input  logic                          fused_donor_exec_en_i,
    input  logic                          asid_override_en_i,
    input  logic [15:0]                   c0_asid_override_i,
    input  logic [15:0]                   c1_asid_override_i,
    input  logic                          fault_or_irq_i,

    // Distributed ROB external control/mux inputs (0 = track live u_c0/u_c1 retires)
    input  logic                          drob_ext_en_i,
    input  logic                          drob_alloc_valid_i,
    input  logic [1:0]                    drob_alloc_seg_i,
    input  logic [63:0]                   drob_alloc_pc_i,
    input  logic [4:0]                    drob_alloc_rd_i,
    input  logic                          drob_comp_valid_i,
    input  logic [7:0]                    drob_comp_seq_i,
    input  logic [63:0]                   drob_comp_value_i,
    input  logic                          drob_comp_fault_i,
    input  logic [5:0]                    drob_comp_cause_i,
    input  logic                          drob_inject_lost_token_i,
    input  logic                          drob_recover_token_i,

    // Core 0 IMEM / DMEM / Ext-write
    output logic                          c0_imem_req_valid_o,
    input  logic                          c0_imem_req_ready_i,
    output logic [FUS_XLEN-1:0]           c0_imem_req_addr_o,
    output logic [2:0]                    c0_imem_req_size_o,
    output logic [FUS_REQ_ID_W-1:0]       c0_imem_req_id_o,
    output logic [FUS_EPOCH_W-1:0]        c0_imem_req_epoch_o,
    input  logic                          c0_imem_rsp_valid_i,
    output logic                          c0_imem_rsp_ready_o,
    input  logic [FUS_XLEN-1:0]           c0_imem_rsp_rdata_i,
    input  logic                          c0_imem_rsp_fault_i,
    input  logic [FUS_REQ_ID_W-1:0]       c0_imem_rsp_id_i,
    input  logic [FUS_EPOCH_W-1:0]        c0_imem_rsp_epoch_i,
    input  logic [2:0]                    c0_imem_rsp_len_i,

    output logic                          c0_dmem_req_valid_o,
    input  logic                          c0_dmem_req_ready_i,
    output logic                          c0_dmem_req_we_o,
    output logic                          c0_dmem_req_dirty_wb_o,
    output logic [FUS_XLEN-1:0]           c0_dmem_req_addr_o,
    output logic [2:0]                    c0_dmem_req_size_o,
    output logic [FUS_XLEN/8-1:0]         c0_dmem_req_wstrb_o,
    output logic [FUS_XLEN-1:0]           c0_dmem_req_wdata_o,
    output logic                          c0_dmem_req_amo_o,
    output logic [3:0]                    c0_dmem_req_amo_op_o,
    output logic                          c0_dmem_req_aq_o,
    output logic                          c0_dmem_req_rl_o,
    input  logic                          c0_dmem_rsp_valid_i,
    output logic                          c0_dmem_rsp_ready_o,
    input  logic [FUS_XLEN-1:0]           c0_dmem_rsp_rdata_i,
    input  logic                          c0_dmem_rsp_fault_i,
    input  logic                          c0_ext_write_valid_i,
    input  logic [63:0]                   c0_ext_write_addr_i,
    input  logic [3:0]                    c0_ext_write_bytes_i,

    // Core 1 IMEM / DMEM / Ext-write
    output logic                          c1_imem_req_valid_o,
    input  logic                          c1_imem_req_ready_i,
    output logic [FUS_XLEN-1:0]           c1_imem_req_addr_o,
    output logic [2:0]                    c1_imem_req_size_o,
    output logic [FUS_REQ_ID_W-1:0]       c1_imem_req_id_o,
    output logic [FUS_EPOCH_W-1:0]        c1_imem_req_epoch_o,
    input  logic                          c1_imem_rsp_valid_i,
    output logic                          c1_imem_rsp_ready_o,
    input  logic [FUS_XLEN-1:0]           c1_imem_rsp_rdata_i,
    input  logic                          c1_imem_rsp_fault_i,
    input  logic [FUS_REQ_ID_W-1:0]       c1_imem_rsp_id_i,
    input  logic [FUS_EPOCH_W-1:0]        c1_imem_rsp_epoch_i,
    input  logic [2:0]                    c1_imem_rsp_len_i,

    output logic                          c1_dmem_req_valid_o,
    input  logic                          c1_dmem_req_ready_i,
    output logic                          c1_dmem_req_we_o,
    output logic                          c1_dmem_req_dirty_wb_o,
    output logic [FUS_XLEN-1:0]           c1_dmem_req_addr_o,
    output logic [2:0]                    c1_dmem_req_size_o,
    output logic [FUS_XLEN/8-1:0]         c1_dmem_req_wstrb_o,
    output logic [FUS_XLEN-1:0]           c1_dmem_req_wdata_o,
    output logic                          c1_dmem_req_amo_o,
    output logic [3:0]                    c1_dmem_req_amo_op_o,
    output logic                          c1_dmem_req_aq_o,
    output logic                          c1_dmem_req_rl_o,
    input  logic                          c1_dmem_rsp_valid_i,
    output logic                          c1_dmem_rsp_ready_o,
    input  logic [FUS_XLEN-1:0]           c1_dmem_rsp_rdata_i,
    input  logic                          c1_dmem_rsp_fault_i,
    input  logic                          c1_ext_write_valid_i,
    input  logic [63:0]                   c1_ext_write_addr_i,
    input  logic [3:0]                    c1_ext_write_bytes_i,

    // Fusion protocol & telemetry outputs
    output logic [2:0]                    o_fusion_state_o,
    output logic                          o_fusion_active_o,
    output logic                          o_fusion_protocol_reject_o,
    output logic [4:0]                    o_fusion_effective_width_o,
    output logic [63:0]                   o_fusion_h0_saved_pc_o,
    output logic [63:0]                   o_fusion_h1_saved_pc_o,
    output logic [7:0]                    o_fusion_remaining_obligations_o,
    output logic [15:0]                   o_fusion_reconfig_cost_cycles_o,
    output logic [15:0]                   o_fusion_remote_op_cost_cycles_o,
    output logic [15:0]                   o_fusion_rob_ineff_cycles_o,
    output logic [15:0]                   o_fusion_retired_ops_o,

    // Distributed ROB outputs
    output logic                          o_drob_alloc_ready_o,
    output logic [7:0]                    o_drob_alloc_seq_o,
    output logic                          o_drob_retire_valid_o,
    output logic                          o_drob_retire_trap_o,
    output logic [7:0]                    o_drob_retire_seq_o,
    output logic [1:0]                    o_drob_retire_seg_o,
    output logic [63:0]                   o_drob_retire_pc_o,
    output logic [4:0]                    o_drob_retire_rd_o,
    output logic [63:0]                   o_drob_retire_value_o,
    output logic [5:0]                    o_drob_retire_cause_o,
    output logic [3:0]                    o_drob_seg_flush_mask_o,
    output logic [7:0]                    o_drob_head_seq_o,
    output logic [7:0]                    o_drob_tail_seq_o,
    output logic [1:0]                    o_drob_token_owner_seg_o,
    output logic                          o_drob_token_fault_stall_o,
    output logic [6:0]                    o_drob_live_count_o,

    // Geometry metadata
    output logic [31:0]                   o_geom_hart_w_o,
    output logic [31:0]                   o_geom_ret_n_o,

    // Per-core architectural event stream & status (Core 0)
    output logic [31:0]                   o_c0_commit_ctr_o,
    output logic [FUS_RET_N-1:0]          o_c0_ev_valid_o,
    output logic [FUS_RET_N-1:0]          o_c0_ev_trap_o,
    output logic [FUS_RET_N*FUS_XLEN-1:0] o_c0_ev_pc_o,
    output logic [FUS_RET_N-1:0]          o_c0_ev_reg_we_o,
    output logic [FUS_RET_N*FUS_RD_W-1:0] o_c0_ev_rd_o,
    output logic [FUS_RET_N*FUS_XLEN-1:0] o_c0_ev_value_o,
    output logic [FUS_RET_N-1:0]          o_c0_ev_store_o,
    output logic [FUS_RET_N*FUS_XLEN-1:0] o_c0_ev_store_addr_o,
    output logic [FUS_RET_N*FUS_XLEN-1:0] o_c0_ev_store_data_o,
    output logic [FUS_RET_N*FUS_XLEN-1:0] o_c0_ev_trap_cause_o,
    output logic [FUS_XLEN-1:0]           o_c0_arch_pc_o,
    output logic [15:0]                   o_c0_arch_asid_o,
    output logic                          o_c0_inflight_busy_o,
    output logic                          o_c0_trap_valid_o,
    output logic                          o_c0_wfi_halt_o,
    output logic [31:0]                   o_c0_rob_occupied_o,

    // Per-core architectural event stream & status (Core 1)
    output logic [31:0]                   o_c1_commit_ctr_o,
    output logic [FUS_RET_N-1:0]          o_c1_ev_valid_o,
    output logic [FUS_RET_N-1:0]          o_c1_ev_trap_o,
    output logic [FUS_RET_N*FUS_XLEN-1:0] o_c1_ev_pc_o,
    output logic [FUS_RET_N-1:0]          o_c1_ev_reg_we_o,
    output logic [FUS_RET_N*FUS_RD_W-1:0] o_c1_ev_rd_o,
    output logic [FUS_RET_N*FUS_XLEN-1:0] o_c1_ev_value_o,
    output logic [FUS_RET_N-1:0]          o_c1_ev_store_o,
    output logic [FUS_RET_N*FUS_XLEN-1:0] o_c1_ev_store_addr_o,
    output logic [FUS_RET_N*FUS_XLEN-1:0] o_c1_ev_store_data_o,
    output logic [FUS_RET_N*FUS_XLEN-1:0] o_c1_ev_trap_cause_o,
    output logic [FUS_XLEN-1:0]           o_c1_arch_pc_o,
    output logic [15:0]                   o_c1_arch_asid_o,
    output logic                          o_c1_inflight_busy_o,
    output logic                          o_c1_trap_valid_o,
    output logic                          o_c1_wfi_halt_o,
    output logic [31:0]                   o_c1_rob_occupied_o,

    // Wave 10E: Optional coherent Tile-L0 fast-path & LR/SC reservation observability
    input  logic                          unconv_mpp_en_i = 1'b0,
    output logic [31:0]                   o_c0_unconv_l0_hit_cnt_o,
    output logic [31:0]                   o_c0_unconv_l0_inv_cnt_o,
    output logic [31:0]                   o_c1_unconv_l0_hit_cnt_o,
    output logic [31:0]                   o_c1_unconv_l0_inv_cnt_o,
    output logic                          o_c0_mem_res_valid_o,
    output logic                          o_c1_mem_res_valid_o,

    // Wave 11D: Optional SWMR directory-backed coherent shared-RAM crossbar (default-off)
    input  logic                          coh_xbar_en_i = 1'b0,
    output logic                          sh_dmem_req_valid_o,
    input  logic                          sh_dmem_req_ready_i = 1'b0,
    output logic                          sh_dmem_req_we_o,
    output logic                          sh_dmem_req_dirty_wb_o,
    output logic [FUS_XLEN-1:0]           sh_dmem_req_addr_o,
    output logic [2:0]                    sh_dmem_req_size_o,
    output logic [FUS_XLEN/8-1:0]         sh_dmem_req_wstrb_o,
    output logic [FUS_XLEN-1:0]           sh_dmem_req_wdata_o,
    output logic                          sh_dmem_req_amo_o,
    output logic [3:0]                    sh_dmem_req_amo_op_o,
    output logic                          sh_dmem_req_aq_o,
    output logic                          sh_dmem_req_rl_o,
    input  logic                          sh_dmem_rsp_valid_i = 1'b0,
    output logic                          sh_dmem_rsp_ready_o,
    input  logic [FUS_XLEN-1:0]           sh_dmem_rsp_rdata_i = '0,
    input  logic                          sh_dmem_rsp_fault_i = 1'b0,
    input  logic                          ext_dma_req_valid_i = 1'b0,
    output logic                          ext_dma_req_ready_o,
    input  logic [63:0]                   ext_dma_req_addr_i = 64'd0,
    input  logic [63:0]                   ext_dma_req_wdata_i = 64'd0,
    input  logic [7:0]                    ext_dma_req_wstrb_i = 8'd0,
    output logic                          ext_dma_rsp_valid_o,
    output logic                          ext_dma_rsp_fault_o,
    output logic [31:0]                   o_coh_dir_req_ctr_o,
    output logic [31:0]                   o_coh_snoop_ctr_o,
    output logic [31:0]                   o_coh_wb_drain_ctr_o,
    output logic [31:0]                   o_coh_evict_snoop_ctr_o,
    output logic [31:0]                   o_coh_upg_ctr_o,

    // Wave 15B-1: Live Power-of-2 Pairwise Pod execution mode, co-steering
    // ablation control, & GPR debug index (default-valued inputs ONLY so every
    // unmodified legacy caller such as `sim/tb/unit_sv/mosaic_wave10e_tb.sv` compiles
    // with 0 Verilator `-Wall` PINMISSING warnings!).
    input  logic                          pod_exec_en_i        = 1'b0,
    input  logic                          pod_steer_en_i       = 1'b1,
    input  logic [4:0]                    pod_dbg_reg_idx_i    = 5'd0,
    // Wave 20A ARCH-P0-14: Optional Tri-Mode DCLS Lockstep Control Hooks (default 0)
    input  logic                          lockstep_req_i       = 1'b0,
    input  logic                          lockstep_exit_req_i  = 1'b0,
    input  logic                          lockstep_hard_lock_i = 1'b0,
    input  logic                          safety_rst_n_i       = 1'b1,
    // Wave 20B.2 RDC / DFT scan-reset bypass hooks (default 0/1 = legacy sync `rst` compat)
    input  logic                          dft_rst_bypass_i       = 1'b0,
    input  logic                          dft_rst_ni             = 1'b1,
    // Wave 21 P0-POD-0: Full Tri-Mode DCLS, True Pod Pacing, Fault Injection & Telemetry
    // (default-valued inputs ONLY to maintain 0 PINMISSING on all legacy callers)
    input  logic                          dcls_selftest_en_i     = 1'b0,
    input  logic                          dcls_inj_err_i         = 1'b0,
    input  logic [2:0]                    dcls_inj_field_sel_i   = 3'd0,
    input  logic                          dcls_inj_fsm_seu_i     = 1'b0,
    input  logic                          dcls_ecc_dbe_i         = 1'b0,
    input  logic                          dcls_sync_state_done_i = 1'b1,
    input  logic                          dcls_obs_en_i          = 1'b0,
    input  logic [15:0]                   pod_irq_vec_i          = 16'd0,
    input  logic [63:0]                   pod_mtime_i            = 64'd0,
    input  logic                          split_w2_pace_en_i     = SPLIT_W2_PACE_EN,
    input  logic [1:0]                    split_w2_pace_mode_i   = 2'd0,
    input  logic                          peer_l1_snoop_en_i     = 1'b1,
    input  logic                          s1_inj_ret_val_flip_i  = 1'b0,
    input  logic                          s1_inj_ret_pc_flip_i   = 1'b0,
    input  logic                          s1_inj_st_data_flip_i  = 1'b0,
    input  logic                          s1_inj_st_addr_flip_i  = 1'b0,
    // Wave 24 P0-9: External full-cache snoop-invalidate-all hooks (default 0)
    input  logic                          c0_snoop_inv_all_i     = 1'b0,
    input  logic                          c1_snoop_inv_all_i     = 1'b0,
    // Wave 25 Track B/C: Pod Tile-L0 runtime enable & True Dual-Backend Pod PMU exports
    input  logic                          pod_l0_en_i            = 1'b1,
    output logic [31:0]                   o_c0_local_issue_cnt_o,
    output logic [31:0]                   o_c0_local_exec_cnt_o,
    output logic [31:0]                   o_c0_local_wb_cnt_o,
    output logic [31:0]                   o_c1_donor_issue_cnt_o,
    output logic [31:0]                   o_c1_donor_exec_cnt_o,
    output logic [31:0]                   o_c1_donor_wb_cnt_o,
    output logic [31:0]                   o_l0_bank0_hits_o,
    output logic [31:0]                   o_l0_bank1_hits_o,
    output logic [31:0]                   o_mode_transition_cyc_o,
    output logic [31:0]                   o_last_transition_cyc_o,
    output logic [28*32-1:0]              o_c0_tma_pmu_flat_o,
    output logic [8*32-1:0]               o_pod_tma_pmu_flat_o,
    // Wave 27 (P1-PMU-01): Orthogonal Core-0 diagnostic TMA PMU exports
    output logic [24*32-1:0]              o_c0_tma_diag_pmu_flat_o,
    // Wave 27 (P0-POD-PACK-01): Per-hart external Chimera pack-load & handshake ports
    // (all inputs default to 0 so all legacy callers remain 100% PINMISSING clean)
    input  logic                          c0_chimera_cfg_valid_i   = 1'b0,
    input  logic [2:0]                    c0_chimera_cfg_op_i      = 3'd0,
    input  logic [9:0]                    c0_chimera_cfg_idx_i     = 10'd0,
    input  logic [2:0]                    c0_chimera_cfg_subword_i = 3'd0,
    input  logic [63:0]                   c0_chimera_cfg_data_i    = 64'd0,
    output logic                          c0_chimera_cfg_ready_o,
    output logic                          c0_chimera_cfg_reject_o,
    input  logic                          c0_chimera_xcmd_valid_i  = 1'b0,
    input  logic [2:0]                    c0_chimera_xcmd_op_i     = 3'd0,
    input  logic [63:0]                   c0_chimera_xcmd_arg_i    = 64'd0,
    output logic                          c0_chimera_xcmd_ready_o,
    output logic                          c0_chimera_xcmd_ok_o,
    output logic                          c0_chimera_xcmd_reject_o,
    output logic [7:0]                    c0_chimera_xcmd_fault_code_o,
    output logic [2:0]                    c0_chimera_pack_state_o,
    output logic [31:0]                   c0_chimera_pack_hash_o,
    input  logic                          c1_chimera_cfg_valid_i   = 1'b0,
    input  logic [2:0]                    c1_chimera_cfg_op_i      = 3'd0,
    input  logic [9:0]                    c1_chimera_cfg_idx_i     = 10'd0,
    input  logic [2:0]                    c1_chimera_cfg_subword_i = 3'd0,
    input  logic [63:0]                   c1_chimera_cfg_data_i    = 64'd0,
    output logic                          c1_chimera_cfg_ready_o,
    output logic                          c1_chimera_cfg_reject_o,
    input  logic                          c1_chimera_xcmd_valid_i  = 1'b0,
    input  logic [2:0]                    c1_chimera_xcmd_op_i     = 3'd0,
    input  logic [63:0]                   c1_chimera_xcmd_arg_i    = 64'd0,
    output logic                          c1_chimera_xcmd_ready_o,
    output logic                          c1_chimera_xcmd_ok_o,
    output logic                          c1_chimera_xcmd_reject_o,
    output logic [7:0]                    c1_chimera_xcmd_fault_code_o,
    output logic [2:0]                    c1_chimera_pack_state_o,
    output logic [31:0]                   c1_chimera_pack_hash_o
);

  localparam int unsigned FUS_HART0_PARAM = 32'd0;
  localparam int unsigned FUS_HART1_PARAM = 32'd1;
  localparam int unsigned POD_W           = (BASE_WIDTH >= 2) ? 2 : 1;
  localparam int unsigned POD_MAX_W       = 2 * POD_W;
  localparam int unsigned POD_FQ_N        = 8;
  localparam int unsigned POD_SQ_N        = 8;
  localparam int unsigned EFF_DCLS_SKEW   = (DCLS_TIME_SKEW >= 1) ? DCLS_TIME_SKEW : 1;
  localparam int unsigned DCLS_SKEW_W     = (EFF_DCLS_SKEW <= 1) ? 1 : $clog2(EFF_DCLS_SKEW + 1);

  // Hamming(7,4) safe FSM codewords matching mosaic_trimode_dcls_ctrl.sv
  localparam logic [6:0] DCLS_FS_INDEPENDENT   = 7'b0000_000;
  localparam logic [6:0] DCLS_FS_STOP_ADMIT    = 7'b0001_011;
  localparam logic [6:0] DCLS_FS_SPLIT_DRAIN   = 7'b0100_110;
  localparam logic [6:0] DCLS_FS_LOCKSTEP_SYNC = 7'b0110_011;
  localparam logic [6:0] DCLS_FS_LOCKSTEP_RUN  = 7'b0111_000;
  localparam logic [6:0] DCLS_FS_LOCKSTEP_EXIT = 7'b1000_111;
  localparam logic [6:0] DCLS_FS_SAFE_FAULT    = 7'b1111_111;

  // Legacy RV64IM synthetic pod engine is active ONLY when TRUE_POD_EN == 0 && pod_exec_en_i == 1
  wire use_legacy_pod_c = (!TRUE_POD_EN) && pod_exec_en_i;

  assign o_geom_hart_w_o = 32'(FUS_HART_W);
  assign o_geom_ret_n_o  = 32'(BASE_WIDTH);

  // Wave 20B.2 RDC / DFT Reset Hygiene:
  // `u_fusion` (`mosaic_core_fusion`) and `u_drob` (`mosaic_distributed_rob`)
  // retain async `negedge rst_n` sensitivity and require 0-cycle post-reset
  // release (`tb_fusion_live` Phases 1a & 3). In DFT/ATPG scan mode
  // (`dft_rst_bypass_i == 1`), `dft_rst_ni` cleanly bypasses the `!rst`
  // inverter so async clear pins remain 100% scan-controllable.
  /* verilator lint_off SYNCASYNCNET */
  wire rst_n_c   = dft_rst_bypass_i ? dft_rst_ni : !rst;
  wire pod_rst_c = rst || !safety_rst_n_i;
  /* verilator lint_on SYNCASYNCNET */

  // Packed struct adapters for Core 0 and Core 1 memory interfaces
  /* verilator lint_off UNUSEDSIGNAL */
  mosaic_uop_pkg::mem_req_t c0_imem_req_s, c0_dmem_req_s;
  mosaic_uop_pkg::mem_req_t c1_imem_req_s, c1_dmem_req_s;
  /* verilator lint_on UNUSEDSIGNAL */
  mosaic_uop_pkg::mem_rsp_t c0_imem_rsp_s, c0_dmem_rsp_s;
  mosaic_uop_pkg::mem_rsp_t c1_imem_rsp_s, c1_dmem_rsp_s;

  // u_c0 / u_c1 IMEM & telemetry wires
  logic                     c0_core_imem_req_valid, c1_core_imem_req_valid;
  logic [FUS_REQ_ID_W-1:0]  c0_core_imem_req_id,    c1_core_imem_req_id;
  logic [FUS_EPOCH_W-1:0]   c0_core_imem_req_epoch, c1_core_imem_req_epoch;
  logic                     c0_core_imem_rsp_ready, c1_core_imem_rsp_ready;
  logic [31:0]              c0_core_commit_ctr,     c1_core_commit_ctr;
  logic [31:0]              c0_core_l0_hit_cnt,     c1_core_l0_hit_cnt;
  logic [31:0]              c0_core_l0_inv_cnt,     c1_core_l0_inv_cnt;

  // Legacy Wave 15B-1 Pairwise Pod engine IMEM / DMEM / Tile-L0 / Status wires
  logic                     pod_c0_imem_req_valid, pod_c1_imem_req_valid;
  logic [63:0]              pod_c0_imem_req_addr,  pod_c1_imem_req_addr;
  logic [2:0]               pod_c0_imem_req_size,  pod_c1_imem_req_size;
  logic                     pod_c0_imem_rsp_ready, pod_c1_imem_rsp_ready;

  logic                     pod_c0_dmem_req_valid, pod_c1_dmem_req_valid;
  logic                     pod_c0_dmem_req_we,    pod_c1_dmem_req_we;
  logic [63:0]              pod_c0_dmem_req_addr,  pod_c1_dmem_req_addr;
  logic [2:0]               pod_c0_dmem_req_size,  pod_c1_dmem_req_size;
  logic [7:0]               pod_c0_dmem_req_wstrb, pod_c1_dmem_req_wstrb;
  logic [63:0]              pod_c0_dmem_req_wdata, pod_c1_dmem_req_wdata;
  logic                     pod_c0_dmem_rsp_ready, pod_c1_dmem_rsp_ready;

  logic                     pod_l0_mode_fused_w;
  logic                     pod_l0_barrier_clean_w;
  logic                     pod_l0_s0_to_xbar_valid_w, pod_l0_s1_to_xbar_valid_w;
  logic [63:0]              pod_l0_s0_to_xbar_pa_w,    pod_l0_s1_to_xbar_pa_w;
  logic [31:0]              pod_l0_s0_hit_cnt_w,       pod_l0_s1_hit_cnt_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [31:0]              pod_l0_dual_bank_hit_cnt_w;
  logic [31:0]              pod_l0_snoop_inv_cnt_w;
  logic [31:0]              pod_l0_flash_inv_cnt_w;
  logic [31:0]              pod_l0_bank_conflict_cnt_w;
  /* verilator lint_on UNUSEDSIGNAL */

  logic [63:0]              pod_s0_pc_q, pod_s1_pc_q;
  logic                     pod_s0_busy_c, pod_s1_busy_c;
  logic [4:0]               pod_step_uops_c;
  logic                     pod_step_remote_c;
  logic                     pod_trap_pulse_c;
  logic [31:0]              pod_s0_retire_cnt_q, pod_s1_retire_cnt_q;
  logic                     pod_s0_halted_q,     pod_s1_halted_q;

  // Legacy hierarchical observability wires (kept at module scope for tb_pod_fusion_w2_w4_top)
  logic [63:0]              pod_s0_dbg_reg_w, pod_s1_dbg_reg_w;
  logic [31:0]              pod_co_steered_cnt_q;
  logic [31:0]              pod_local_bypass_cnt_q;
  logic [31:0]              pod_remote_stall_cnt_q;
  logic [31:0]              pod_lsq_fwd_cnt_q;
  logic [31:0]              pod_lsq_stall_cnt_q;

  // Pod retired event wires feeding u_drob when use_legacy_pod_c == 1
  /* verilator lint_off UNUSEDSIGNAL */
  logic [POD_MAX_W-1:0]     pod_ev_valid_c;
  logic [1:0]               pod_ev_seg_c   [0:POD_MAX_W-1];
  logic [63:0]              pod_ev_pc_c    [0:POD_MAX_W-1];
  logic [4:0]               pod_ev_rd_c    [0:POD_MAX_W-1];
  logic [63:0]              pod_ev_val_c   [0:POD_MAX_W-1];
  logic                     pod_ev_fault_c [0:POD_MAX_W-1];
  logic [5:0]               pod_ev_cause_c [0:POD_MAX_W-1];
  /* verilator lint_on UNUSEDSIGNAL */

  // Core DMEM, Xbar, and True-Pod Tile-L0 Accelerator (l0a) wires
  logic        c0_core_dmem_req_valid, c1_core_dmem_req_valid;
  logic        c0_core_dmem_req_dirty_wb, c1_core_dmem_req_dirty_wb;
  logic        c0_core_dmem_req_ready, c1_core_dmem_req_ready;
  logic        c0_core_dmem_rsp_valid, c1_core_dmem_rsp_valid;
  logic        c0_core_dmem_rsp_ready, c1_core_dmem_rsp_ready;
  logic        xbar_c0_dmem_req_ready, xbar_c1_dmem_req_ready;
  logic        xbar_c0_dmem_rsp_valid, xbar_c1_dmem_rsp_valid;
  logic [63:0] xbar_c0_dmem_rsp_rdata, xbar_c1_dmem_rsp_rdata;
  logic        xbar_c0_dmem_rsp_fault, xbar_c1_dmem_rsp_fault;
  logic        xbar_c0_snoop_valid,    xbar_c1_snoop_valid;
  logic [63:0] xbar_c0_snoop_addr,     xbar_c1_snoop_addr;
  logic [3:0]  xbar_c0_snoop_bytes,    xbar_c1_snoop_bytes;
  logic        xbar_c0_snoop_all,      xbar_c1_snoop_all;

  // Unified downstream DMEM request/response channel (shared by direct RAM & u_coh_xbar)
  logic                     dn0_req_valid_c, dn1_req_valid_c;
  logic                     dn0_dirty_wb_c, dn1_dirty_wb_c;
  mosaic_uop_pkg::mem_req_t dn0_req_s_c,     dn1_req_s_c;
  logic                     dn0_rsp_ready_c, dn1_rsp_ready_c;
  wire                      dn0_req_ready_c = coh_xbar_en_i ? xbar_c0_dmem_req_ready : c0_dmem_req_ready_i;
  wire                      dn0_rsp_valid_c = coh_xbar_en_i ? xbar_c0_dmem_rsp_valid : c0_dmem_rsp_valid_i;
  wire [63:0]               dn0_rsp_rdata_c = coh_xbar_en_i ? xbar_c0_dmem_rsp_rdata : c0_dmem_rsp_rdata_i;
  wire                      dn0_rsp_fault_c = coh_xbar_en_i ? xbar_c0_dmem_rsp_fault : c0_dmem_rsp_fault_i;
  wire                      dn1_req_ready_c = coh_xbar_en_i ? xbar_c1_dmem_req_ready : c1_dmem_req_ready_i;
  wire                      dn1_rsp_valid_c = coh_xbar_en_i ? xbar_c1_dmem_rsp_valid : c1_dmem_rsp_valid_i;
  wire [63:0]               dn1_rsp_rdata_c = coh_xbar_en_i ? xbar_c1_dmem_rsp_rdata : c1_dmem_rsp_rdata_i;
  wire                      dn1_rsp_fault_c = coh_xbar_en_i ? xbar_c1_dmem_rsp_fault : c1_dmem_rsp_fault_i;

  // True-Pod Tile-L0 Data Accelerator (l0a) interface wires
  logic                     l0a0_dn_req_valid_c, l0a1_dn_req_valid_c;
  logic                     l0a0_core_req_ready_c, l0a1_core_req_ready_c;
  logic                     l0a0_core_rsp_valid_c, l0a1_core_rsp_valid_c;
  logic [63:0]              l0a0_core_rsp_rdata_c, l0a1_core_rsp_rdata_c;
  logic                     l0a0_core_rsp_fault_c, l0a1_core_rsp_fault_c;
  logic                     l0a0_dn_rsp_ready_c,   l0a1_dn_rsp_ready_c;
  logic                     l0a0_l0_req_valid_c,   l0a1_l0_req_valid_c;
  logic [63:0]              l0a0_l0_req_pa_c,      l0a1_l0_req_pa_c;
  logic                     l0a0_l0_fill_valid_c,  l0a1_l0_fill_valid_c;
  logic [63:0]              l0a0_l0_fill_pa_c,     l0a1_l0_fill_pa_c;
  logic [511:0]             l0a0_l0_fill_data_c,   l0a1_l0_fill_data_c;
  logic                     l0a_busy_c;
  logic                     tf_busy_c;

  // Full Tri-Mode DCLS wires
  logic [6:0]               dcls_fsm_state_code_w;
  logic [2:0]               dcls_legacy_fusion_state_w;
  logic [1:0]               dcls_active_mode_w;
  logic                     dcls_s0_admit_hold_w;
  logic                     dcls_s1_admit_hold_w;
  logic                     dcls_s0_uarch_rst_w;
  logic                     dcls_s1_uarch_rst_w;
  logic                     dcls_irq_mask_w;
  logic                     dcls_l0_flash_inv_w;
  logic                     dcls_l0_snoop_en_w;
  logic                     dcls_l0_lockstep_mode_w;
  logic                     dcls_bus_clamp_w;
  logic                     dcls_safe_fault_w;
  logic                     dcls_lockstep_locked_w;
  logic                     dcls_protocol_reject_w;
  logic [1:0]               dcls_err_dr_w;
  logic [7:0]               dcls_fault_cause_mask_w;
  logic [31:0]              dcls_lockstep_cyc_w;
  logic [31:0]              dcls_fault_cnt_w;
  logic                     dcls_ext_store_valid_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [FUS_XLEN-1:0]      dcls_ext_store_addr_w;
  logic [FUS_XLEN-1:0]      dcls_ext_store_data_w;
  logic [7:0]               dcls_ext_store_strb_w;
  /* verilator lint_on UNUSEDSIGNAL */
  /* verilator lint_off UNUSEDSIGNAL */
  logic [15:0]              dcls_s0_irq_vec_w, dcls_s1_irq_vec_w;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0]              dcls_s0_mtime_w,   dcls_s1_mtime_w;

  // P0-13: Keep dcls_in_sync_c deasserted while tf_busy_c drains dirty WB-L1D
  // lines before entering lockstep, avoiding dmem_route_comb zeroing deadlock!
  wire dcls_in_sync_raw_c     = ENABLE_TRIMODE_DCLS && (dcls_fsm_state_code_w == DCLS_FS_LOCKSTEP_SYNC);
  wire dcls_in_sync_c         = dcls_in_sync_raw_c && !tf_busy_c;
  wire dcls_in_exit_c         = ENABLE_TRIMODE_DCLS && (dcls_fsm_state_code_w == DCLS_FS_LOCKSTEP_EXIT);
  wire dcls_lockstep_active_c = ENABLE_TRIMODE_DCLS &&
                                ((dcls_fsm_state_code_w == DCLS_FS_LOCKSTEP_RUN) ||
                                 dcls_in_exit_c);
  wire dcls_in_lockstep_c     = dcls_in_sync_c || dcls_lockstep_active_c;
  wire dcls_latched_fault_c   = ENABLE_TRIMODE_DCLS && (dcls_fsm_state_code_w == DCLS_FS_SAFE_FAULT);

  // DCLS Pre-Publication External Store Gate FSM (`escaped_stores == 0`)
  typedef enum logic [2:0] {
    DST_IDLE     = 3'd0,
    DST_WAIT_CHK = 3'd1,
    DST_EXT_REQ  = 3'd2,
    DST_EXT_RSP  = 3'd3,
    DST_CLAMPED  = 3'd4
  } dcls_st_e;

  dcls_st_e                 dcls_st_q;
  logic [DCLS_SKEW_W-1:0]   dcls_st_cnt_q;
  mosaic_uop_pkg::mem_req_t dcls_st_req_q;
  logic                     dcls_st_dirty_wb_q;
  logic [4:0]               dcls_rd_out_q;
  logic [31:0]              dcls_escaped_stores_q;

  // DCLS Temporal Stagger Delay Lines for u_c1 (IMEM, DMEM, External Snoop)
  localparam int unsigned DCLS_IM_PKT_W = 1 + 1 + FUS_XLEN + 1 + FUS_REQ_ID_W + FUS_EPOCH_W + 3;
  localparam int unsigned DCLS_DM_PKT_W = 1 + 1 + FUS_XLEN + 1;
  localparam int unsigned DCLS_EW_PKT_W = 1 + 64 + 4 + 1;

  logic [DCLS_IM_PKT_W-1:0] dcls_imem_pipe_q  [0:EFF_DCLS_SKEW-1];
  logic [DCLS_DM_PKT_W-1:0] dcls_dmem_pipe_q  [0:EFF_DCLS_SKEW-1];
  logic [DCLS_EW_PKT_W-1:0] dcls_extwr_pipe_q [0:EFF_DCLS_SKEW-1];

  logic                     c0_imem_req_ready_to_core_c;
  logic                     c0_imem_rsp_valid_to_core_c;
  logic                     c1_imem_req_ready_to_core_c;
  logic                     c1_imem_rsp_valid_to_core_c;
  logic [FUS_XLEN-1:0]      c1_imem_rsp_rdata_to_core_c;
  logic                     c1_imem_rsp_fault_to_core_c;
  logic [FUS_REQ_ID_W-1:0]  c1_imem_rsp_id_to_core_c;
  logic [FUS_EPOCH_W-1:0]   c1_imem_rsp_epoch_to_core_c;
  logic [2:0]               c1_imem_rsp_len_to_core_c;

  logic                     dcls_s1_dm_req_ready_c;
  logic                     dcls_s1_dm_rsp_valid_c;
  logic [FUS_XLEN-1:0]      dcls_s1_dm_rsp_rdata_c;
  logic                     dcls_s1_dm_rsp_fault_c;

  logic                     dcls_s1_ew_valid_c;
  logic [63:0]              dcls_s1_ew_addr_c;
  logic [3:0]               dcls_s1_ew_bytes_c;
  logic                     dcls_s1_ew_all_c;

  wire c0_req_is_wr_c      = c0_dmem_req_s.we || c0_dmem_req_s.amo;
  wire c1_req_is_wr_c      = c1_dmem_req_s.we || c1_dmem_req_s.amo;
  wire dcls_s0_st_accept_c = dcls_lockstep_active_c && !dcls_bus_clamp_w &&
                             (dcls_st_q == DST_IDLE) && (dcls_rd_out_q == 5'd0) &&
                             c0_core_dmem_req_valid && c0_req_is_wr_c;

  // IMEM Bus Routing (supports Legacy Pod, Lockstep Stagger, and True Dual-Core)
  assign c0_imem_req_valid_o = use_legacy_pod_c
                               ? pod_c0_imem_req_valid
                               : ((dcls_bus_clamp_w || dcls_in_sync_c) ? 1'b0 : c0_core_imem_req_valid);
  assign c0_imem_req_addr_o  = use_legacy_pod_c ? pod_c0_imem_req_addr  : c0_imem_req_s.addr;
  assign c0_imem_req_size_o  = use_legacy_pod_c ? pod_c0_imem_req_size  : c0_imem_req_s.size;
  assign c0_imem_req_id_o    = use_legacy_pod_c ? {FUS_REQ_ID_W{1'b0}}  : c0_core_imem_req_id;
  assign c0_imem_req_epoch_o = use_legacy_pod_c ? {FUS_EPOCH_W{1'b0}}   : c0_core_imem_req_epoch;
  assign c0_imem_rsp_ready_o = use_legacy_pod_c ? pod_c0_imem_rsp_ready : c0_core_imem_rsp_ready;

  assign c1_imem_req_valid_o = use_legacy_pod_c
                               ? pod_c1_imem_req_valid
                               : ((dcls_in_lockstep_c || dcls_safe_fault_w || dcls_bus_clamp_w)
                                  ? 1'b0 : c1_core_imem_req_valid);
  assign c1_imem_req_addr_o  = use_legacy_pod_c ? pod_c1_imem_req_addr  : c1_imem_req_s.addr;
  assign c1_imem_req_size_o  = use_legacy_pod_c ? pod_c1_imem_req_size  : c1_imem_req_s.size;
  assign c1_imem_req_id_o    = use_legacy_pod_c ? {FUS_REQ_ID_W{1'b0}}  : c1_core_imem_req_id;
  assign c1_imem_req_epoch_o = use_legacy_pod_c ? {FUS_EPOCH_W{1'b0}}   : c1_core_imem_req_epoch;
  assign c1_imem_rsp_ready_o = use_legacy_pod_c ? pod_c1_imem_rsp_ready
                               : ((dcls_in_lockstep_c || dcls_latched_fault_c) ? 1'b0 : c1_core_imem_rsp_ready);

  assign c0_imem_req_ready_to_core_c = !use_legacy_pod_c && !dcls_latched_fault_c && !dcls_in_sync_c && c0_imem_req_ready_i;
  assign c0_imem_rsp_valid_to_core_c = !use_legacy_pod_c && !dcls_latched_fault_c && !dcls_in_sync_c && c0_imem_rsp_valid_i;

  assign {c1_imem_req_ready_to_core_c, c1_imem_rsp_valid_to_core_c,
          c1_imem_rsp_rdata_to_core_c, c1_imem_rsp_fault_to_core_c,
          c1_imem_rsp_id_to_core_c,    c1_imem_rsp_epoch_to_core_c,
          c1_imem_rsp_len_to_core_c} =
      dcls_in_sync_c         ? {DCLS_IM_PKT_W{1'b0}} :
      dcls_lockstep_active_c ? dcls_imem_pipe_q[EFF_DCLS_SKEW - 1] :
      {(!use_legacy_pod_c && !dcls_latched_fault_c && c1_imem_req_ready_i),
       (!use_legacy_pod_c && !dcls_latched_fault_c && c1_imem_rsp_valid_i),
       c1_imem_rsp_rdata_i, c1_imem_rsp_fault_i,
       c1_imem_rsp_id_i, c1_imem_rsp_epoch_i, c1_imem_rsp_len_i};

  assign {dcls_s1_dm_req_ready_c, dcls_s1_dm_rsp_valid_c,
          dcls_s1_dm_rsp_rdata_c, dcls_s1_dm_rsp_fault_c} =
      dcls_in_sync_c ? {DCLS_DM_PKT_W{1'b0}} : dcls_dmem_pipe_q[EFF_DCLS_SKEW - 1];

  assign {dcls_s1_ew_valid_c, dcls_s1_ew_addr_c, dcls_s1_ew_bytes_c, dcls_s1_ew_all_c} =
      dcls_in_sync_c ? {DCLS_EW_PKT_W{1'b0}} : dcls_extwr_pipe_q[EFF_DCLS_SKEW - 1];

  // Unified Downstream DMEM Routing (Legacy Pod / DCLS Pre-Pub Gate / True Pod L0A / Direct Core)
  always_comb begin : dmem_route_comb
    dn0_dirty_wb_c         = 1'b0;
    dn1_dirty_wb_c         = 1'b0;
    dn0_req_valid_c        = 1'b0;
    dn0_req_s_c            = '0;
    dn0_rsp_ready_c        = 1'b0;
    dn1_req_valid_c        = 1'b0;
    dn1_req_s_c            = '0;
    dn1_rsp_ready_c        = 1'b0;

    c0_core_dmem_req_ready = 1'b0;
    c0_core_dmem_rsp_valid = 1'b0;
    c1_core_dmem_req_ready = 1'b0;
    c1_core_dmem_rsp_valid = 1'b0;

    c0_dmem_rsp_s          = '0;
    c1_dmem_rsp_s          = '0;

    if (use_legacy_pod_c) begin
      dn0_req_valid_c        = pod_c0_dmem_req_valid;
      dn0_req_s_c.we         = pod_c0_dmem_req_we;
      dn0_req_s_c.addr       = pod_c0_dmem_req_addr;
      dn0_req_s_c.size       = pod_c0_dmem_req_size;
      dn0_req_s_c.wstrb      = pod_c0_dmem_req_wstrb;
      dn0_req_s_c.wdata      = pod_c0_dmem_req_wdata;
      dn0_rsp_ready_c        = pod_c0_dmem_rsp_ready;

      dn1_req_valid_c        = pod_c1_dmem_req_valid;
      dn1_req_s_c.we         = pod_c1_dmem_req_we;
      dn1_req_s_c.addr       = pod_c1_dmem_req_addr;
      dn1_req_s_c.size       = pod_c1_dmem_req_size;
      dn1_req_s_c.wstrb      = pod_c1_dmem_req_wstrb;
      dn1_req_s_c.wdata      = pod_c1_dmem_req_wdata;
      dn1_rsp_ready_c        = pod_c1_dmem_rsp_ready;
    end else if (dcls_in_lockstep_c || dcls_latched_fault_c) begin
      // Lockstep Pre-Publication Store Gate (`escaped_stores == 0`):
      //   - Reads pass through while dcls_st_q == DST_IDLE && !dcls_bus_clamp_w.
      //   - Writes/AMOs are held in dcls_st_req_q for EFF_DCLS_SKEW cycles and
      //     released ONLY after u_trimode_dcls validates bit-exact S0 == S1 match!
      //   - Slice 1 never drives external DMEM; receives skewed S0 responses.
      if (!dcls_bus_clamp_w && !dcls_in_sync_c) begin
        if (dcls_st_q == DST_EXT_REQ) begin
          dn0_req_valid_c = 1'b1;
          dn0_req_s_c     = dcls_st_req_q;
          dn0_dirty_wb_c  = dcls_st_dirty_wb_q;
        end else if ((dcls_st_q == DST_IDLE) && c0_core_dmem_req_valid && !c0_req_is_wr_c) begin
          dn0_req_valid_c = 1'b1;
          dn0_req_s_c     = c0_dmem_req_s;
        end
        dn0_rsp_ready_c = c0_core_dmem_rsp_ready;

        if (dcls_s0_st_accept_c) begin
          c0_core_dmem_req_ready = 1'b1;
        end else if ((dcls_st_q == DST_IDLE) && !c0_req_is_wr_c) begin
          c0_core_dmem_req_ready = dn0_req_ready_c;
        end

        if (dcls_st_q == DST_EXT_RSP) begin
          c0_core_dmem_rsp_valid = dn0_rsp_valid_c;
        end else if (dcls_st_q == DST_IDLE) begin
          c0_core_dmem_rsp_valid = (dcls_rd_out_q != 5'd0) && dn0_rsp_valid_c;
        end
      end
      c0_dmem_rsp_s.rdata    = dn0_rsp_rdata_c;
      c0_dmem_rsp_s.fault    = dn0_rsp_fault_c;

      c1_core_dmem_req_ready = dcls_s1_dm_req_ready_c;
      c1_core_dmem_rsp_valid = dcls_s1_dm_rsp_valid_c;
      c1_dmem_rsp_s.rdata    = dcls_s1_dm_rsp_rdata_c;
      c1_dmem_rsp_s.fault    = dcls_s1_dm_rsp_fault_c;
    end else if (TRUE_POD_EN) begin
      // True Pod Mode (SPLIT / FUSED) with live coherent Tile-L0 data accelerator (l0a)
      dn0_req_valid_c        = dcls_bus_clamp_w ? 1'b0 : l0a0_dn_req_valid_c;
      dn0_req_s_c            = c0_dmem_req_s;
      dn0_dirty_wb_c         = c0_core_dmem_req_dirty_wb;
      dn0_rsp_ready_c        = l0a0_dn_rsp_ready_c;
      c0_core_dmem_req_ready = dcls_latched_fault_c ? 1'b0 : l0a0_core_req_ready_c;
      c0_core_dmem_rsp_valid = l0a0_core_rsp_valid_c;
      c0_dmem_rsp_s.rdata    = l0a0_core_rsp_rdata_c;
      c0_dmem_rsp_s.fault    = l0a0_core_rsp_fault_c;

      dn1_req_valid_c        = dcls_bus_clamp_w ? 1'b0 : l0a1_dn_req_valid_c;
      dn1_req_s_c            = c1_dmem_req_s;
      dn1_dirty_wb_c         = c1_core_dmem_req_dirty_wb;
      dn1_rsp_ready_c        = l0a1_dn_rsp_ready_c;
      c1_core_dmem_req_ready = dcls_latched_fault_c ? 1'b0 : l0a1_core_req_ready_c;
      c1_core_dmem_rsp_valid = l0a1_core_rsp_valid_c;
      c1_dmem_rsp_s.rdata    = l0a1_core_rsp_rdata_c;
      c1_dmem_rsp_s.fault    = l0a1_core_rsp_fault_c;
    end else begin
      // Legacy Dual-Core Mode (TRUE_POD_EN == 0, pod_exec_en_i == 0)
      dn0_req_valid_c        = dcls_bus_clamp_w ? 1'b0 : c0_core_dmem_req_valid;
      dn0_req_s_c            = c0_dmem_req_s;
      dn0_dirty_wb_c         = c0_core_dmem_req_dirty_wb;
      dn0_rsp_ready_c        = c0_core_dmem_rsp_ready;
      c0_core_dmem_req_ready = dcls_latched_fault_c ? 1'b0 : dn0_req_ready_c;
      c0_core_dmem_rsp_valid = dn0_rsp_valid_c;
      c0_dmem_rsp_s.rdata    = dn0_rsp_rdata_c;
      c0_dmem_rsp_s.fault    = dn0_rsp_fault_c;

      dn1_req_valid_c        = dcls_bus_clamp_w ? 1'b0 : c1_core_dmem_req_valid;
      dn1_req_s_c            = c1_dmem_req_s;
      dn1_dirty_wb_c         = c1_core_dmem_req_dirty_wb;
      dn1_rsp_ready_c        = c1_core_dmem_rsp_ready;
      c1_core_dmem_req_ready = dcls_latched_fault_c ? 1'b0 : dn1_req_ready_c;
      c1_core_dmem_rsp_valid = dn1_rsp_valid_c;
      c1_dmem_rsp_s.rdata    = dn1_rsp_rdata_c;
      c1_dmem_rsp_s.fault    = dn1_rsp_fault_c;
    end
  end

  always_comb begin
    c0_imem_rsp_s       = '0;
    c0_imem_rsp_s.rdata = c0_imem_rsp_rdata_i;
    c0_imem_rsp_s.fault = c0_imem_rsp_fault_i;

    c1_imem_rsp_s       = '0;
    c1_imem_rsp_s.rdata = c1_imem_rsp_rdata_to_core_c;
    c1_imem_rsp_s.fault = c1_imem_rsp_fault_to_core_c;
  end

  assign c0_dmem_req_valid_o  = coh_xbar_en_i ? 1'b0 : dn0_req_valid_c;
  assign c0_dmem_rsp_ready_o  = coh_xbar_en_i ? 1'b0 : dn0_rsp_ready_c;
  assign c0_dmem_req_we_o     = dn0_req_s_c.we;
  assign c0_dmem_req_dirty_wb_o = c0_dmem_req_valid_o && dn0_dirty_wb_c;
  assign c0_dmem_req_addr_o   = dn0_req_s_c.addr;
  assign c0_dmem_req_size_o   = dn0_req_s_c.size;
  assign c0_dmem_req_wstrb_o  = dn0_req_s_c.wstrb;
  assign c0_dmem_req_wdata_o  = dn0_req_s_c.wdata;
  assign c0_dmem_req_amo_o    = dn0_req_s_c.amo;
  assign c0_dmem_req_amo_op_o = 4'(dn0_req_s_c.amo_op);
  assign c0_dmem_req_aq_o     = dn0_req_s_c.aq;
  assign c0_dmem_req_rl_o     = dn0_req_s_c.rl;

  assign c1_dmem_req_valid_o  = coh_xbar_en_i ? 1'b0 : dn1_req_valid_c;
  assign c1_dmem_rsp_ready_o  = coh_xbar_en_i ? 1'b0 : dn1_rsp_ready_c;
  assign c1_dmem_req_we_o     = dn1_req_s_c.we;
  assign c1_dmem_req_dirty_wb_o = c1_dmem_req_valid_o && dn1_dirty_wb_c;
  assign c1_dmem_req_addr_o   = dn1_req_s_c.addr;
  assign c1_dmem_req_size_o   = dn1_req_s_c.size;
  assign c1_dmem_req_wstrb_o  = dn1_req_s_c.wstrb;
  assign c1_dmem_req_wdata_o  = dn1_req_s_c.wdata;
  assign c1_dmem_req_amo_o    = dn1_req_s_c.amo;
  assign c1_dmem_req_amo_op_o = 4'(dn1_req_s_c.amo_op);
  assign c1_dmem_req_aq_o     = dn1_req_s_c.aq;
  assign c1_dmem_req_rl_o     = dn1_req_s_c.rl;

  // Fusion orchestration & live retire/CSR/trap wires
  logic                    c0_inflight_busy, c1_inflight_busy;
  logic [FUS_XLEN-1:0]     c0_arch_pc, c1_arch_pc;
  logic [15:0]             c0_arch_asid, c1_arch_asid;
  logic                    c0_trap_valid, c1_trap_valid;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [FUS_XLEN-1:0]     c0_trap_cause_w, c1_trap_cause_w;
  /* verilator lint_on UNUSEDSIGNAL */

  logic [FUS_RET_N-1:0]          c0_ev_valid, c1_ev_valid;
  logic [FUS_RET_N-1:0]          c0_ev_trap, c1_ev_trap;
  logic [FUS_RET_N*FUS_XLEN-1:0] c0_ev_pc, c1_ev_pc;
  logic [FUS_RET_N-1:0]          c0_ev_reg_we_w, c1_ev_reg_we_w;
  logic [FUS_RET_N*FUS_RD_W-1:0] c0_ev_rd, c1_ev_rd;
  logic [FUS_RET_N*FUS_XLEN-1:0] c0_ev_value, c1_ev_value;
  logic [FUS_RET_N-1:0]          c0_ev_store_w, c1_ev_store_w;
  logic [FUS_RET_N*FUS_XLEN-1:0] c0_ev_store_addr_w, c1_ev_store_addr_w;
  logic [FUS_RET_N*FUS_XLEN-1:0] c0_ev_store_data_w, c1_ev_store_data_w;
  logic [FUS_RET_N-1:0]          c0_ev_csr_we_w, c1_ev_csr_we_w;
  logic [FUS_RET_N*12-1:0]       c0_ev_csr_addr_w, c1_ev_csr_addr_w;
  logic [FUS_RET_N*FUS_XLEN-1:0] c0_ev_csr_value_w, c1_ev_csr_value_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [FUS_RET_N*FUS_XLEN-1:0] c0_ev_trap_cause, c1_ev_trap_cause;
  /* verilator lint_on UNUSEDSIGNAL */

  assign o_c0_ev_valid_o          = c0_ev_valid;
  assign o_c0_ev_trap_o           = c0_ev_trap;
  assign o_c0_ev_pc_o             = c0_ev_pc;
  assign o_c0_ev_reg_we_o         = c0_ev_reg_we_w;
  assign o_c0_ev_rd_o             = c0_ev_rd;
  assign o_c0_ev_value_o          = c0_ev_value;
  assign o_c0_ev_store_o          = c0_ev_store_w;
  assign o_c0_ev_store_addr_o     = c0_ev_store_addr_w;
  assign o_c0_ev_store_data_o     = c0_ev_store_data_w;
  assign o_c0_ev_trap_cause_o     = c0_ev_trap_cause;
  assign o_c0_arch_pc_o           = use_legacy_pod_c ? pod_s0_pc_q            : c0_arch_pc;
  assign o_c0_arch_asid_o         = c0_arch_asid;
  assign o_c0_inflight_busy_o     = use_legacy_pod_c ? pod_s0_busy_c          : c0_inflight_busy;
  assign o_c0_trap_valid_o        = use_legacy_pod_c ? pod_trap_pulse_c       : c0_trap_valid;
  assign o_c0_commit_ctr_o        = use_legacy_pod_c ? pod_s0_retire_cnt_q    : c0_core_commit_ctr;
  assign o_c0_unconv_l0_hit_cnt_o = (use_legacy_pod_c || TRUE_POD_EN) ? pod_l0_s0_hit_cnt_w    : c0_core_l0_hit_cnt;
  assign o_c0_unconv_l0_inv_cnt_o = (use_legacy_pod_c || TRUE_POD_EN) ? pod_l0_snoop_inv_cnt_w : c0_core_l0_inv_cnt;

  assign o_c1_ev_valid_o          = c1_ev_valid;
  assign o_c1_ev_trap_o           = c1_ev_trap;
  assign o_c1_ev_pc_o             = c1_ev_pc;
  assign o_c1_ev_reg_we_o         = c1_ev_reg_we_w;
  assign o_c1_ev_rd_o             = c1_ev_rd;
  assign o_c1_ev_value_o          = c1_ev_value;
  assign o_c1_ev_store_o          = c1_ev_store_w;
  assign o_c1_ev_store_addr_o     = c1_ev_store_addr_w;
  assign o_c1_ev_store_data_o     = c1_ev_store_data_w;
  assign o_c1_ev_trap_cause_o     = c1_ev_trap_cause;
  assign o_c1_arch_pc_o           = use_legacy_pod_c ? pod_s1_pc_q            : c1_arch_pc;
  assign o_c1_arch_asid_o         = c1_arch_asid;
  assign o_c1_inflight_busy_o     = use_legacy_pod_c ? pod_s1_busy_c          : c1_inflight_busy;
  assign o_c1_trap_valid_o        = use_legacy_pod_c ? 1'b0                   : c1_trap_valid;
  assign o_c1_commit_ctr_o        = use_legacy_pod_c ? pod_s1_retire_cnt_q    : c1_core_commit_ctr;
  assign o_c1_unconv_l0_hit_cnt_o = (use_legacy_pod_c || TRUE_POD_EN) ? pod_l0_s1_hit_cnt_w    : c1_core_l0_hit_cnt;
  assign o_c1_unconv_l0_inv_cnt_o = TRUE_POD_EN                       ? pod_l0_flash_inv_cnt_w
                                    : (use_legacy_pod_c               ? pod_l0_snoop_inv_cnt_w : c1_core_l0_inv_cnt);

  logic [FUS_CNT_W-1:0] c0_retire_cnt, c1_retire_cnt;
  logic [4:0]           step_uops_sum_c, step_uops_c;
  always_comb begin
    c0_retire_cnt = {FUS_CNT_W{1'b0}};
    c1_retire_cnt = {FUS_CNT_W{1'b0}};
    for (int unsigned l = 0; l < FUS_RET_N; l++) begin
      if (c0_ev_valid[l]) c0_retire_cnt = c0_retire_cnt + FUS_CNT_W'(1);
      if (c1_ev_valid[l]) c1_retire_cnt = c1_retire_cnt + FUS_CNT_W'(1);
    end
    step_uops_sum_c = 5'(c0_retire_cnt) + 5'(c1_retire_cnt);
    step_uops_c     = (step_uops_sum_c > 5'(2 * FUS_RET_N)) ? 5'(2 * FUS_RET_N) : step_uops_sum_c;
  end

  // -------------------------------------------------------------------------
  // Authoritative Fusion / Tri-Mode State, WB-L1D Drain-Flush Sequencer, &
  // Symmetric 2xW2 Split Admission Pacing (`TRUE_POD_EN == 1`)
  // -------------------------------------------------------------------------
  logic [2:0]  fusion_state_u;
  logic        fusion_active_u;
  logic        fusion_reject_u;
  logic [4:0]  fusion_eff_w_u;
  logic [63:0] fusion_h0_saved_pc_u;
  logic [63:0] fusion_h1_saved_pc_u;
  logic [15:0] fusion_reconfig_cost_u;
  logic [15:0] fusion_remote_cost_u;
  logic [15:0] fusion_rob_ineff_u;

  wire         dcls_authoritative_c = TRUE_POD_EN && ENABLE_TRIMODE_DCLS;
  logic [2:0]  fusion_state;
  logic        fusion_active;
  logic        fusion_trans_hold;
  logic        c0_admit_hold, c1_admit_hold;
  logic        l2f_coop_reject_q;

  assign fusion_state  = dcls_authoritative_c ? dcls_legacy_fusion_state_w : fusion_state_u;
  assign fusion_active = dcls_authoritative_c
                         ? ((dcls_active_mode_w == 2'd1) && (dcls_legacy_fusion_state_w == 3'd3))
                         : fusion_active_u;

  assign o_fusion_state_o           = fusion_state;
  assign o_fusion_active_o          = fusion_active;
  assign o_fusion_protocol_reject_o = dcls_authoritative_c
                                      ? (dcls_protocol_reject_w || l2f_coop_reject_q)
                                      : fusion_reject_u;
  assign o_fusion_effective_width_o = dcls_authoritative_c
                                      ? ((dcls_active_mode_w == 2'd3) ? 5'd0
                                         : (fusion_active ? 5'(2 * BASE_WIDTH) : 5'(BASE_WIDTH)))
                                      : fusion_eff_w_u;
  assign o_fusion_remote_op_cost_cycles_o = dcls_obs_en_i ? pod_l0_dual_bank_hit_cnt_w[15:0] : fusion_remote_cost_u;
  assign o_fusion_rob_ineff_cycles_o      = dcls_obs_en_i ? pod_l0_bank_conflict_cnt_w[15:0] : fusion_rob_ineff_u;

  // WB-L1D Transition Drain-Flush Sequencer (`TRUE_POD_EN == 1`):
  // Guarantees ZERO lost committed stores across SPLIT <-> FUSED <-> DCLS
  // transitions by draining both cores' pipelines, flushing u_c0 WB-L1D then
  // u_c1 WB-L1D to RAM via loc_snoop_all_i, and waiting for complete writeback
  // before releasing `both_idle_c` to u_trimode_dcls / u_fusion.
  typedef enum logic [2:0] {
    TF_IDLE           = 3'd0,
    TF_WAIT_PIPE      = 3'd1,
    TF_FLUSH_C0_PULSE = 3'd2,
    TF_FLUSH_C0_WAIT  = 3'd3,
    TF_FLUSH_C1_PULSE = 3'd4,
    TF_FLUSH_C1_WAIT  = 3'd5,
    TF_DONE           = 3'd6
  } tf_drain_e;

  localparam logic [3:0] TF_EXIT_QUIET_CYC  = 4'(EFF_DCLS_SKEW + 2);
  localparam logic [3:0] TF_EXIT_SETTLE_CYC = 4'(EFF_DCLS_SKEW + 3);

  tf_drain_e   tf_st_q;
  logic [3:0]  tf_settle_q;
  logic [3:0]  tf_wb_drain_cnt_q;
  logic        c0_coh_snoop_busy, c1_coh_snoop_busy;
  logic        donor_drain_busy_c;

  // P0-13: Include DCLS_FS_LOCKSTEP_EXIT so lockstep exit flushes u_c0's dirty
  // WB-L1D to RAM (DCLS-verified in lockstep via skewed loc_snoop_all_i to u_c1)
  // and invalidates both cores' L1Ds cleanly before returning to SPLIT!
  wire tf_need_drain_c = TRUE_POD_EN &&
                         (ENABLE_TRIMODE_DCLS
                          ? ((dcls_fsm_state_code_w == DCLS_FS_STOP_ADMIT) ||
                             (dcls_fsm_state_code_w == DCLS_FS_SPLIT_DRAIN) ||
                             (dcls_fsm_state_code_w == DCLS_FS_LOCKSTEP_SYNC) ||
                             (dcls_fsm_state_code_w == DCLS_FS_LOCKSTEP_EXIT))
                          : ((fusion_state_u == 3'd1) || (fusion_state_u == 3'd4)));

  assign tf_busy_c        = tf_need_drain_c && (tf_st_q != TF_DONE);
  wire tf_wb_drain_done_c = !tf_busy_c;
  wire tf_c0_flush_all_c  = TRUE_POD_EN && (tf_st_q == TF_FLUSH_C0_PULSE);
  wire tf_c1_flush_all_c  = TRUE_POD_EN && (tf_st_q == TF_FLUSH_C1_PULSE);

  always_ff @(posedge clk) begin : ff_tf_wb_drain
    if (pod_rst_c) begin
      tf_st_q           <= TF_IDLE;
      tf_settle_q       <= 4'd0;
      tf_wb_drain_cnt_q <= 4'd0;
    end else if (!TRUE_POD_EN || !tf_need_drain_c) begin
      tf_st_q     <= TF_IDLE;
      tf_settle_q <= 4'd0;
    end else begin
      case (tf_st_q)
        TF_IDLE: begin
          tf_st_q     <= TF_WAIT_PIPE;
          tf_settle_q <= dcls_in_exit_c ? TF_EXIT_QUIET_CYC : 4'd0;
        end
        TF_WAIT_PIPE: begin
          if (c0_inflight_busy || c1_inflight_busy || l0a_busy_c || donor_drain_busy_c ||
              (dcls_st_q != DST_IDLE) || (dcls_rd_out_q != 5'd0)) begin
            tf_settle_q <= dcls_in_exit_c ? TF_EXIT_QUIET_CYC : 4'd0;
          end else if (tf_settle_q != 4'd0) begin
            tf_settle_q <= tf_settle_q - 4'd1;
          end else begin
            if (cache_en_i) begin
              tf_st_q <= TF_FLUSH_C0_PULSE;
            end else begin
              tf_st_q           <= TF_DONE;
              tf_wb_drain_cnt_q <= tf_wb_drain_cnt_q + 4'd1;
            end
          end
        end
        TF_FLUSH_C0_PULSE: begin
          tf_st_q     <= TF_FLUSH_C0_WAIT;
          tf_settle_q <= dcls_in_exit_c ? TF_EXIT_SETTLE_CYC : 4'd2;
        end
        TF_FLUSH_C0_WAIT: begin
          if (tf_settle_q != 4'd0) begin
            tf_settle_q <= tf_settle_q - 4'd1;
          end else if (dcls_in_exit_c) begin
            // In DCLS_FS_LOCKSTEP_EXIT, u_c1 receives the identical loc_snoop_all_i
            // skewed by EFF_DCLS_SKEW cycles via dcls_extwr_pipe_q, so both WB-L1Ds
            // flush in lockstep (DCLS-checked, single writeback via dn0) and invalidate!
            if (!c0_coh_snoop_busy && !c1_coh_snoop_busy &&
                !c0_inflight_busy && !c1_inflight_busy && !l0a_busy_c &&
                (dcls_st_q == DST_IDLE) && (dcls_rd_out_q == 5'd0)) begin
              tf_st_q           <= TF_DONE;
              tf_wb_drain_cnt_q <= tf_wb_drain_cnt_q + 4'd1;
            end
          end else if (!c0_coh_snoop_busy && !c0_inflight_busy && !l0a_busy_c) begin
            tf_st_q <= TF_FLUSH_C1_PULSE;
          end
        end
        TF_FLUSH_C1_PULSE: begin
          tf_st_q     <= TF_FLUSH_C1_WAIT;
          tf_settle_q <= 4'd2;
        end
        TF_FLUSH_C1_WAIT: begin
          if (tf_settle_q != 4'd0) begin
            tf_settle_q <= tf_settle_q - 4'd1;
          end else if (!c1_coh_snoop_busy && !c1_inflight_busy &&
                       !c0_coh_snoop_busy && !c0_inflight_busy && !l0a_busy_c) begin
            tf_st_q           <= TF_DONE;
            tf_wb_drain_cnt_q <= tf_wb_drain_cnt_q + 4'd1;
          end
        end
        TF_DONE: begin
          tf_st_q <= TF_DONE;
        end
        default: tf_st_q <= TF_IDLE;
      endcase
    end
  end

  // Symmetric 2xW2 Split Admission Pacing (DISABLED when TRUE_DONOR_POD_EN == 1 so
  // physical half-width SPLIT slices run 100% unthrottled on every clock cycle!)
  logic [1:0] split_pace_q;
  logic       split_s0_pace_hold_c, split_s1_pace_hold_c;
  wire        eff_split_pace_en_c = split_w2_pace_en_i && !TRUE_DONOR_POD_EN;
  wire        in_true_split_run_c = TRUE_POD_EN && !fusion_active && !fusion_trans_hold &&
                                    !dcls_in_lockstep_c && !dcls_latched_fault_c &&
                                    core_en_i[0] && core_en_i[1];

  always_ff @(posedge clk) begin : ff_split_pace
    if (rst || !in_true_split_run_c || !eff_split_pace_en_c) begin
      split_pace_q <= 2'd0;
    end else begin
      case (split_w2_pace_mode_i)
        2'd0:    split_pace_q <= (split_pace_q == 2'd1) ? 2'd0 : 2'd1;
        2'd1,
        2'd3:    split_pace_q <= (split_pace_q == 2'd2) ? 2'd0 : (split_pace_q + 2'd1);
        default: split_pace_q <= split_pace_q + 2'd1;
      endcase
    end
  end

  always_comb begin : comb_split_pace
    split_s0_pace_hold_c = 1'b0;
    split_s1_pace_hold_c = 1'b0;
    if (in_true_split_run_c && eff_split_pace_en_c) begin
      case (split_w2_pace_mode_i)
        2'd0: begin // 1-of-2 alternating (strict 2W+2W <= 4W budget)
          split_s0_pace_hold_c = (split_pace_q == 2'd1);
          split_s1_pace_hold_c = (split_pace_q == 2'd0);
        end
        2'd1: begin // 2-of-3 staggered
          split_s0_pace_hold_c = (split_pace_q == 2'd2);
          split_s1_pace_hold_c = (split_pace_q == 2'd0);
        end
        2'd2: begin // 3-of-4 staggered
          split_s0_pace_hold_c = (split_pace_q == 2'd3);
          split_s1_pace_hold_c = (split_pace_q == 2'd0);
        end
        default: begin // 1-of-3 low-power budget
          split_s0_pace_hold_c = (split_pace_q != 2'd0);
          split_s1_pace_hold_c = (split_pace_q != 2'd1);
        end
      endcase
    end
  end

  // Hold admission during FS_STOP_ADMIT(1), FS_DRAIN_EXPORT(2), FS_SPLIT_DRAIN(4), FS_RESTORE(5)
  assign fusion_trans_hold = (fusion_state == 3'd1) || (fusion_state == 3'd2) ||
                             (fusion_state == 3'd4) || (fusion_state == 3'd5);
  assign c0_admit_hold     = fusion_trans_hold || !core_en_i[0] || use_legacy_pod_c ||
                             dcls_s0_admit_hold_w || split_s0_pace_hold_c;
  assign c1_admit_hold     = fusion_trans_hold || !core_en_i[1] ||
                             (fusion_active && (!fused_donor_exec_en_i || TRUE_POD_EN)) ||
                             use_legacy_pod_c || dcls_s1_admit_hold_w || split_s1_pace_hold_c;

  // -------------------------------------------------------------------------
  // Directed 6-Transition Tri-Mode Auto-Sequencer & Transition Cycle Telemetry
  //   Supports direct pulse or level requests across all 6 mode edges:
  //     1. SPLIT -> FUSED       2. FUSED -> SPLIT
  //     3. SPLIT -> LOCKSTEP    4. LOCKSTEP -> SPLIT
  //     5. FUSED -> LOCKSTEP    6. LOCKSTEP -> FUSED (unlocked cooperative)
  // -------------------------------------------------------------------------
  logic        pend_f2l_q, pend_l2f_q;
  logic        pend_l2f_ack_q;
  logic [31:0] mode_trans_cyc_q, last_trans_cyc_q, cur_trans_span_q;
  wire [15:0]  eff_h0_asid_c = asid_override_en_i ? c0_asid_override_i : c0_arch_asid;
  wire [15:0]  eff_h1_asid_c = asid_override_en_i ? c1_asid_override_i : c1_arch_asid;
  wire         in_dcls_run_c = ENABLE_TRIMODE_DCLS && (dcls_fsm_state_code_w == DCLS_FS_LOCKSTEP_RUN);
  wire         in_dcls_ind_c = ENABLE_TRIMODE_DCLS && (dcls_fsm_state_code_w == DCLS_FS_INDEPENDENT);
  wire         dcls_unlocked_c = !dcls_lockstep_locked_w && !lockstep_hard_lock_i;
  wire         can_start_l2f_c = in_dcls_run_c && dcls_unlocked_c && !dcls_safe_fault_w &&
                                 fuse_req_i && !lockstep_req_i && !split_req_i &&
                                 sw_coop_ack_i && (pending_obligations_i == 8'd0) &&
                                 (eff_h0_asid_c == eff_h1_asid_c);
  wire         in_mode_transition_c = ENABLE_TRIMODE_DCLS
                                      ? ((dcls_fsm_state_code_w != DCLS_FS_INDEPENDENT) &&
                                         (dcls_fsm_state_code_w != 7'b0011_101) &&
                                         (dcls_fsm_state_code_w != DCLS_FS_LOCKSTEP_RUN) &&
                                         (dcls_fsm_state_code_w != DCLS_FS_SAFE_FAULT))
                                      : fusion_trans_hold;

  always_ff @(posedge clk) begin : ff_trimode_autoseq
    if (pod_rst_c) begin
      pend_f2l_q        <= 1'b0;
      pend_l2f_q        <= 1'b0;
      pend_l2f_ack_q    <= 1'b0;
      l2f_coop_reject_q <= 1'b0;
      mode_trans_cyc_q  <= 32'd0;
      last_trans_cyc_q  <= 32'd0;
      cur_trans_span_q  <= 32'd0;
    end else begin
      l2f_coop_reject_q <= in_dcls_run_c && dcls_unlocked_c && !dcls_safe_fault_w &&
                           fuse_req_i && !lockstep_req_i && !split_req_i &&
                           !can_start_l2f_c && !pend_l2f_q;

      // FUSED -> LOCKSTEP pulse/level continuation latch
      if (dcls_safe_fault_w || split_req_i || fuse_req_i ||
          (dcls_fsm_state_code_w == DCLS_FS_LOCKSTEP_SYNC) ||
          (dcls_fsm_state_code_w == DCLS_FS_LOCKSTEP_RUN)) begin
        pend_f2l_q <= 1'b0;
      end else if (ENABLE_TRIMODE_DCLS && (dcls_active_mode_w == 2'd1) && lockstep_req_i) begin
        pend_f2l_q <= 1'b1;
      end

      // LOCKSTEP -> FUSED unlocked cooperative auto-sequencer latch
      if (dcls_safe_fault_w || !dcls_unlocked_c || split_req_i || lockstep_req_i ||
          (dcls_fsm_state_code_w == DCLS_FS_STOP_ADMIT) ||
          (dcls_fsm_state_code_w == 7'b0011_101)) begin
        pend_l2f_q     <= 1'b0;
        pend_l2f_ack_q <= 1'b0;
      end else if (can_start_l2f_c) begin
        pend_l2f_q     <= 1'b1;
        pend_l2f_ack_q <= sw_coop_ack_i;
      end

      if (in_mode_transition_c || pend_f2l_q || pend_l2f_q) begin
        mode_trans_cyc_q <= mode_trans_cyc_q + 32'd1;
        cur_trans_span_q <= cur_trans_span_q + 32'd1;
      end else if (cur_trans_span_q != 32'd0) begin
        last_trans_cyc_q <= cur_trans_span_q;
        cur_trans_span_q <= 32'd0;
      end
    end
  end

  wire eff_dcls_fuse_req_c     = (in_dcls_run_c && (can_start_l2f_c || pend_l2f_q))
                                 ? 1'b0
                                 : (fuse_req_i || (in_dcls_ind_c && pend_l2f_q));
  wire eff_dcls_split_req_c    = split_req_i;
  wire eff_dcls_lockstep_req_c = lockstep_req_i || pend_f2l_q;
  wire eff_dcls_exit_req_c     = lockstep_exit_req_i ||
                                 (in_dcls_run_c && split_req_i && !lockstep_req_i) ||
                                 (in_dcls_run_c && !dcls_unlocked_c && fuse_req_i && !lockstep_req_i) ||
                                 (in_dcls_run_c && (can_start_l2f_c || pend_l2f_q));
  wire eff_dcls_sw_coop_ack_c  = sw_coop_ack_i || (in_dcls_ind_c && pend_l2f_q && pend_l2f_ack_q);

  assign o_mode_transition_cyc_o = mode_trans_cyc_q;
  assign o_last_transition_cyc_o = (cur_trans_span_q != 32'd0) ? cur_trans_span_q : last_trans_cyc_q;

  // -------------------------------------------------------------------------
  // Full RET_W = FUS_RET_N Safety Comparison Taps for u_trimode_dcls
  // -------------------------------------------------------------------------
  logic [FUS_RET_N-1:0]          dcls_s0_ret_v_c,   dcls_s1_ret_v_c;
  logic [FUS_RET_N*FUS_XLEN-1:0] dcls_s0_ret_pc_c,  dcls_s1_ret_pc_c;
  logic [FUS_RET_N*5-1:0]        dcls_s0_ret_rd_c,  dcls_s1_ret_rd_c;
  logic [FUS_RET_N*FUS_XLEN-1:0] dcls_s0_ret_val_c, dcls_s1_ret_val_c;
  logic                          dcls_s0_csr_we_c,  dcls_s1_csr_we_c;
  logic [11:0]                   dcls_s0_csr_addr_c, dcls_s1_csr_addr_c;
  logic [FUS_XLEN-1:0]           dcls_s0_csr_val_c,  dcls_s1_csr_val_c;
  logic                          dcls_s0_st_v_c,    dcls_s1_st_v_c;
  logic [FUS_XLEN-1:0]           dcls_s0_st_addr_c, dcls_s1_st_addr_c;
  logic [FUS_XLEN-1:0]           dcls_s0_st_data_c, dcls_s1_st_data_c;
  logic [7:0]                    dcls_s0_st_strb_c, dcls_s1_st_strb_c;

  always_comb begin : comb_dcls_taps
    dcls_s0_ret_v_c    = c0_ev_valid;
    dcls_s1_ret_v_c    = c1_ev_valid;
    dcls_s0_ret_pc_c   = c0_ev_pc;
    dcls_s1_ret_pc_c   = c1_ev_pc;
    dcls_s0_ret_rd_c   = '0;
    dcls_s1_ret_rd_c   = '0;
    dcls_s0_ret_val_c  = '0;
    dcls_s1_ret_val_c  = '0;

    for (int unsigned l = 0; l < FUS_RET_N; l++) begin
      dcls_s0_ret_rd_c[l*5 +: 5] = c0_ev_reg_we_w[l] ? c0_ev_rd[l*FUS_RD_W +: 5] : 5'd0;
      dcls_s1_ret_rd_c[l*5 +: 5] = c1_ev_reg_we_w[l] ? c1_ev_rd[l*FUS_RD_W +: 5] : 5'd0;
      dcls_s0_ret_val_c[l*FUS_XLEN +: FUS_XLEN] =
          c0_ev_reg_we_w[l] ? c0_ev_value[l*FUS_XLEN +: FUS_XLEN] :
          (c0_ev_store_w[l] ? (c0_ev_store_addr_w[l*FUS_XLEN +: FUS_XLEN] ^
                               c0_ev_store_data_w[l*FUS_XLEN +: FUS_XLEN]) : {FUS_XLEN{1'b0}});
      dcls_s1_ret_val_c[l*FUS_XLEN +: FUS_XLEN] =
          c1_ev_reg_we_w[l] ? c1_ev_value[l*FUS_XLEN +: FUS_XLEN] :
          (c1_ev_store_w[l] ? (c1_ev_store_addr_w[l*FUS_XLEN +: FUS_XLEN] ^
                               c1_ev_store_data_w[l*FUS_XLEN +: FUS_XLEN]) : {FUS_XLEN{1'b0}});
    end

    // Live single-cycle Slice-1 fault injection taps (for DCLS verification)
    if (s1_inj_ret_val_flip_i) begin
      dcls_s1_ret_val_c[0] = ~dcls_s1_ret_val_c[0];
    end
    if (s1_inj_ret_pc_flip_i) begin
      dcls_s1_ret_pc_c[2] = ~dcls_s1_ret_pc_c[2];
    end

    dcls_s0_csr_we_c   = 1'b0;
    dcls_s0_csr_addr_c = 12'd0;
    dcls_s0_csr_val_c  = {FUS_XLEN{1'b0}};
    dcls_s1_csr_we_c   = 1'b0;
    dcls_s1_csr_addr_c = 12'd0;
    dcls_s1_csr_val_c  = {FUS_XLEN{1'b0}};
    for (int unsigned l = 0; l < FUS_RET_N; l++) begin
      if (c0_ev_csr_we_w[l] && !dcls_s0_csr_we_c) begin
        dcls_s0_csr_we_c   = 1'b1;
        dcls_s0_csr_addr_c = c0_ev_csr_addr_w[l*12 +: 12];
        dcls_s0_csr_val_c  = c0_ev_csr_value_w[l*FUS_XLEN +: FUS_XLEN];
      end
      if (c1_ev_csr_we_w[l] && !dcls_s1_csr_we_c) begin
        dcls_s1_csr_we_c   = 1'b1;
        dcls_s1_csr_addr_c = c1_ev_csr_addr_w[l*12 +: 12];
        dcls_s1_csr_val_c  = c1_ev_csr_value_w[l*FUS_XLEN +: FUS_XLEN];
      end
    end

    dcls_s0_st_v_c    = dcls_lockstep_active_c
                        ? dcls_s0_st_accept_c
                        : (c0_core_dmem_req_valid && c0_req_is_wr_c);
    dcls_s0_st_addr_c = c0_dmem_req_s.addr;
    dcls_s0_st_data_c = c0_dmem_req_s.wdata;
    dcls_s0_st_strb_c = c0_dmem_req_s.wstrb;

    dcls_s1_st_v_c    = dcls_lockstep_active_c &&
                        c1_core_dmem_req_valid && c1_req_is_wr_c && dcls_s1_dm_req_ready_c;
    dcls_s1_st_addr_c = c1_dmem_req_s.addr ^
                        (s1_inj_st_addr_flip_i ? 64'h0000_0000_0000_0008 : 64'd0);
    dcls_s1_st_data_c = c1_dmem_req_s.wdata ^
                        (s1_inj_st_data_flip_i ? 64'h0000_0000_0000_0001 : 64'd0);
    dcls_s1_st_strb_c = c1_dmem_req_s.wstrb;
  end

  // Register core busy signals feeding u_trimode_dcls to cut all combinational
  // paths from u_c{0,1}.o_inflight_busy -> u_trimode_dcls -> admit_hold/l0_flash_inv.
  logic s0_busy_dcls_q, s1_busy_dcls_q;
  wire  dcls_gate_busy_c  = (dcls_st_q != DST_IDLE) && (dcls_st_q != DST_CLAMPED);
  wire  s0_busy_raw_c     = use_legacy_pod_c ? pod_s0_busy_c
                            : (c0_inflight_busy || l0a_busy_c || donor_drain_busy_c ||
                               dcls_gate_busy_c || (dcls_rd_out_q != 5'd0));
  wire  s1_busy_raw_c     = use_legacy_pod_c ? pod_s1_busy_c
                            : (c1_inflight_busy || l0a_busy_c || donor_drain_busy_c);
  always_ff @(posedge clk) begin : ff_dcls_busy_reg
    if (pod_rst_c) begin
      s0_busy_dcls_q <= 1'b1;
      s1_busy_dcls_q <= 1'b1;
    end else begin
      s0_busy_dcls_q <= s0_busy_raw_c;
      s1_busy_dcls_q <= s1_busy_raw_c;
    end
  end
  wire s0_busy_for_fsm_c  = s0_busy_dcls_q || tf_busy_c;
  wire s1_busy_for_fsm_c  = s1_busy_dcls_q || tf_busy_c;

  // DCLS Pre-Publication Store Gate + Stagger Delay Lines + Escaped-Store Monitor
  logic c0_ext_wr_valid_raw_c, c0_snoop_coll_raw_c;
  logic [63:0] c0_ext_wr_addr_raw_c;
  logic [3:0]  c0_ext_wr_bytes_raw_c;

  if (ENABLE_TRIMODE_DCLS) begin : g_trimode_dcls
    always_ff @(posedge clk) begin : ff_dcls_gate_and_pipes
      logic dcls_rd_fire_v, dcls_rd_rsp_v;
      logic [DCLS_IM_PKT_W-1:0] im_pkt_v;
      logic [DCLS_DM_PKT_W-1:0] dm_pkt_v;
      logic [DCLS_EW_PKT_W-1:0] ew_pkt_v;

      if (pod_rst_c) begin
        dcls_st_q             <= DST_IDLE;
        dcls_st_cnt_q         <= {DCLS_SKEW_W{1'b0}};
        dcls_st_req_q         <= '0;
        dcls_st_dirty_wb_q    <= 1'b0;
        dcls_rd_out_q         <= 5'd0;
        dcls_escaped_stores_q <= 32'd0;
        for (int unsigned d = 0; d < EFF_DCLS_SKEW; d++) begin
          dcls_imem_pipe_q[d]  <= {DCLS_IM_PKT_W{1'b0}};
          dcls_dmem_pipe_q[d]  <= {DCLS_DM_PKT_W{1'b0}};
          dcls_extwr_pipe_q[d] <= {DCLS_EW_PKT_W{1'b0}};
        end
      end else begin
        // Monitor any external store emitted during clamp/fault (mathematically 0 in clean RTL)
        if ((dcls_bus_clamp_w || dcls_safe_fault_w) &&
            ((dn0_req_valid_c && (dn0_req_s_c.we || dn0_req_s_c.amo)) ||
             (dn1_req_valid_c && (dn1_req_s_c.we || dn1_req_s_c.amo)))) begin
          dcls_escaped_stores_q <= dcls_escaped_stores_q + 32'd1;
        end

        // Stagger delay pipelines cleared during FS_LOCKSTEP_SYNC and shifted in lockstep
        im_pkt_v = {(c0_core_imem_req_valid && c0_imem_req_ready_to_core_c),
                    c0_imem_rsp_valid_to_core_c,
                    c0_imem_rsp_rdata_i, c0_imem_rsp_fault_i,
                    c0_imem_rsp_id_i, c0_imem_rsp_epoch_i, c0_imem_rsp_len_i};
        dm_pkt_v = {(c0_core_dmem_req_valid && c0_core_dmem_req_ready),
                    c0_core_dmem_rsp_valid,
                    c0_dmem_rsp_s.rdata, c0_dmem_rsp_s.fault};
        ew_pkt_v = {c0_ext_wr_valid_raw_c, c0_ext_wr_addr_raw_c,
                    c0_ext_wr_bytes_raw_c,
                    c0_snoop_coll_raw_c || (dcls_in_exit_c && tf_c0_flush_all_c)};

        if (dcls_in_sync_c || !dcls_lockstep_active_c) begin
          for (int unsigned d = 0; d < EFF_DCLS_SKEW; d++) begin
            dcls_imem_pipe_q[d]  <= {DCLS_IM_PKT_W{1'b0}};
            dcls_dmem_pipe_q[d]  <= {DCLS_DM_PKT_W{1'b0}};
            dcls_extwr_pipe_q[d] <= {DCLS_EW_PKT_W{1'b0}};
          end
        end else begin
          dcls_imem_pipe_q[0]  <= im_pkt_v;
          dcls_dmem_pipe_q[0]  <= dm_pkt_v;
          dcls_extwr_pipe_q[0] <= ew_pkt_v;
          for (int unsigned d = 1; d < EFF_DCLS_SKEW; d++) begin
            dcls_imem_pipe_q[d]  <= dcls_imem_pipe_q[d - 1];
            dcls_dmem_pipe_q[d]  <= dcls_dmem_pipe_q[d - 1];
            dcls_extwr_pipe_q[d] <= dcls_extwr_pipe_q[d - 1];
          end
        end

        // Outstanding read beat tracker in lockstep
        dcls_rd_fire_v = dcls_lockstep_active_c && !dcls_bus_clamp_w &&
                         (dcls_st_q == DST_IDLE) && c0_core_dmem_req_valid &&
                         !c0_req_is_wr_c && dn0_req_ready_c;
        dcls_rd_rsp_v  = dcls_lockstep_active_c && !dcls_bus_clamp_w &&
                         (dcls_st_q == DST_IDLE) && (dcls_rd_out_q != 5'd0) &&
                         dn0_rsp_valid_c && c0_core_dmem_rsp_ready;
        if (dcls_in_sync_c || !dcls_lockstep_active_c) begin
          dcls_rd_out_q <= 5'd0;
        end else begin
          dcls_rd_out_q <= dcls_rd_out_q + {4'd0, dcls_rd_fire_v} - {4'd0, dcls_rd_rsp_v};
        end

        // Pre-Publication Store Hold & Release FSM
        if (dcls_bus_clamp_w) begin
          dcls_st_q <= DST_CLAMPED;
        end else if (!dcls_lockstep_active_c) begin
          if (dcls_st_q != DST_CLAMPED) dcls_st_q <= DST_IDLE;
        end else begin
          case (dcls_st_q)
            DST_IDLE: begin
              if (dcls_s0_st_accept_c) begin
                dcls_st_q     <= DST_WAIT_CHK;
                dcls_st_cnt_q <= DCLS_SKEW_W'(EFF_DCLS_SKEW - 1);
                dcls_st_req_q <= c0_dmem_req_s;
                dcls_st_dirty_wb_q <= c0_core_dmem_req_dirty_wb;
              end
            end
            DST_WAIT_CHK: begin
              if (dcls_st_cnt_q != {DCLS_SKEW_W{1'b0}}) begin
                dcls_st_cnt_q <= dcls_st_cnt_q - DCLS_SKEW_W'(1);
              end else if (dcls_ext_store_valid_w) begin
                dcls_st_q <= DST_EXT_REQ;
              end else begin
                dcls_st_q <= DST_CLAMPED;
              end
            end
            DST_EXT_REQ: begin
              if (dn0_req_ready_c) begin
                dcls_st_q <= DST_EXT_RSP;
              end
            end
            DST_EXT_RSP: begin
              if (dn0_rsp_valid_c && c0_core_dmem_rsp_ready) begin
                dcls_st_q <= DST_IDLE;
              end
            end
            default: dcls_st_q <= DST_CLAMPED;
          endcase
        end
      end
    end

    /* verilator lint_off PINCONNECTEMPTY */
    mosaic_trimode_dcls_ctrl #(
        .TIME_SKEW (EFF_DCLS_SKEW),
        .IRQ_W     (16),
        .XLEN      (FUS_XLEN),
        .RET_W     (FUS_RET_N)
    ) u_trimode_dcls (
        .clk_i                 (clk),
        .safety_rst_n_i        (safety_rst_n_i),
        .fuse_req_i            (eff_dcls_fuse_req_c),
        .split_req_i           (eff_dcls_split_req_c),
        .lockstep_req_i        (eff_dcls_lockstep_req_c),
        .lockstep_exit_req_i   (eff_dcls_exit_req_c),
        .lockstep_hard_lock_i  (lockstep_hard_lock_i),
        .sw_coop_ack_i         (eff_dcls_sw_coop_ack_c),
        .pending_obligations_i (pending_obligations_i),
        .h0_asid_i             (asid_override_en_i ? c0_asid_override_i : c0_arch_asid),
        .h1_asid_i             (asid_override_en_i ? c1_asid_override_i : c1_arch_asid),
        .s0_inflight_busy_i    (s0_busy_for_fsm_c),
        .s1_inflight_busy_i    (s1_busy_for_fsm_c),
        .sync_state_done_i     (dcls_sync_state_done_i),
        .pod_irq_vec_i         (pod_irq_vec_i),
        .pod_mtime_i           (pod_mtime_i),
        .pod_imem_rsp_v_i      (c0_imem_rsp_valid_to_core_c),
        .pod_imem_rsp_data_i   (c0_imem_rsp_rdata_i),
        .pod_dmem_rsp_v_i      (dn0_rsp_valid_c),
        .pod_dmem_rsp_data_i   (dn0_rsp_rdata_c),
        .s0_irq_vec_o          (dcls_s0_irq_vec_w),
        .s0_mtime_o            (dcls_s0_mtime_w),
        .s0_imem_rsp_v_o       (),
        .s0_imem_rsp_data_o    (),
        .s0_dmem_rsp_v_o       (),
        .s0_dmem_rsp_data_o    (),
        .s1_irq_vec_o          (dcls_s1_irq_vec_w),
        .s1_mtime_o            (dcls_s1_mtime_w),
        .s1_imem_rsp_v_o       (),
        .s1_imem_rsp_data_o    (),
        .s1_dmem_rsp_v_o       (),
        .s1_dmem_rsp_data_o    (),
        .s0_retire_valid_i     (dcls_s0_ret_v_c),
        .s0_retire_pc_i        (dcls_s0_ret_pc_c),
        .s0_retire_rd_i        (dcls_s0_ret_rd_c),
        .s0_retire_val_i       (dcls_s0_ret_val_c),
        .s0_store_valid_i      (dcls_s0_st_v_c),
        .s0_store_addr_i       (dcls_s0_st_addr_c),
        .s0_store_data_i       (dcls_s0_st_data_c),
        .s0_store_strb_i       (dcls_s0_st_strb_c),
        .s0_store_dirty_wb_i   (c0_core_dmem_req_dirty_wb),
        .s0_csr_we_i           (dcls_s0_csr_we_c),
        .s0_csr_addr_i         (dcls_s0_csr_addr_c),
        .s0_csr_val_i          (dcls_s0_csr_val_c),
        .s0_trap_valid_i       (c0_trap_valid),
        .s0_trap_cause_i       (c0_trap_cause_w[5:0]),
        .s0_chimera_oob_i      (1'b0),
        .s1_retire_valid_i     (dcls_s1_ret_v_c),
        .s1_retire_pc_i        (dcls_s1_ret_pc_c),
        .s1_retire_rd_i        (dcls_s1_ret_rd_c),
        .s1_retire_val_i       (dcls_s1_ret_val_c),
        .s1_store_valid_i      (dcls_s1_st_v_c),
        .s1_store_addr_i       (dcls_s1_st_addr_c),
        .s1_store_data_i       (dcls_s1_st_data_c),
        .s1_store_strb_i       (dcls_s1_st_strb_c),
        .s1_store_dirty_wb_i   (c1_core_dmem_req_dirty_wb),
        .s1_csr_we_i           (dcls_s1_csr_we_c),
        .s1_csr_addr_i         (dcls_s1_csr_addr_c),
        .s1_csr_val_i          (dcls_s1_csr_val_c),
        .s1_trap_valid_i       (c1_trap_valid),
        .s1_trap_cause_i       (c1_trap_cause_w[5:0]),
        .s1_chimera_oob_i      (1'b0),
        .ecc_dbe_i             (dcls_ecc_dbe_i),
        .selftest_en_i         (dcls_selftest_en_i),
        .inj_err_i             (dcls_inj_err_i),
        .inj_field_sel_i       (dcls_inj_field_sel_i),
        .inj_fsm_seu_i         (dcls_inj_fsm_seu_i),
        .ext_store_valid_o     (dcls_ext_store_valid_w),
        .ext_store_addr_o      (dcls_ext_store_addr_w),
        .ext_store_data_o      (dcls_ext_store_data_w),
        .ext_store_strb_o      (dcls_ext_store_strb_w),
        .fsm_state_code_o      (dcls_fsm_state_code_w),
        .legacy_fusion_state_o (dcls_legacy_fusion_state_w),
        .active_mode_o         (dcls_active_mode_w),
        .admit_hold_o          (),
        .s0_admit_hold_o       (dcls_s0_admit_hold_w),
        .s1_admit_hold_o       (dcls_s1_admit_hold_w),
        .s0_uarch_rst_o        (dcls_s0_uarch_rst_w),
        .s1_uarch_rst_o        (dcls_s1_uarch_rst_w),
        .irq_mask_o            (dcls_irq_mask_w),
        .l0_flash_inv_o        (dcls_l0_flash_inv_w),
        .l0_snoop_en_o         (dcls_l0_snoop_en_w),
        .l0_lockstep_mode_o    (dcls_l0_lockstep_mode_w),
        .pred_lockstep_clear_o (),
        .bus_clamp_o           (dcls_bus_clamp_w),
        .safe_fault_o          (dcls_safe_fault_w),
        .lockstep_locked_o     (dcls_lockstep_locked_w),
        .protocol_reject_o     (dcls_protocol_reject_w),
        .err_dr_o              (dcls_err_dr_w),
        .fault_cause_mask_o    (dcls_fault_cause_mask_w),
        .o_lockstep_cyc_o      (dcls_lockstep_cyc_w),
        .o_fault_cnt_o         (dcls_fault_cnt_w)
    );
    /* verilator lint_on PINCONNECTEMPTY */
  end else begin : g_trimode_dcls_off
    assign dcls_fsm_state_code_w      = DCLS_FS_INDEPENDENT;
    assign dcls_legacy_fusion_state_w = 3'd0;
    assign dcls_active_mode_w         = 2'd0;
    assign dcls_s0_admit_hold_w       = 1'b0;
    assign dcls_s1_admit_hold_w       = 1'b0;
    assign dcls_s0_uarch_rst_w        = 1'b0;
    assign dcls_s1_uarch_rst_w        = 1'b0;
    assign dcls_irq_mask_w            = 1'b0;
    assign dcls_l0_flash_inv_w        = 1'b0;
    assign dcls_l0_snoop_en_w         = 1'b1;
    assign dcls_l0_lockstep_mode_w    = 1'b0;
    assign dcls_bus_clamp_w           = 1'b0;
    assign dcls_safe_fault_w          = 1'b0;
    assign dcls_lockstep_locked_w     = 1'b0;
    assign dcls_protocol_reject_w     = 1'b0;
    assign dcls_err_dr_w              = 2'b01;
    assign dcls_fault_cause_mask_w    = 8'd0;
    assign dcls_lockstep_cyc_w        = 32'd0;
    assign dcls_fault_cnt_w           = 32'd0;
    assign dcls_ext_store_valid_w     = 1'b0;
    assign dcls_ext_store_addr_w      = {FUS_XLEN{1'b0}};
    assign dcls_ext_store_data_w      = {FUS_XLEN{1'b0}};
    assign dcls_ext_store_strb_w      = 8'd0;
    assign dcls_s0_irq_vec_w          = pod_irq_vec_i;
    assign dcls_s1_irq_vec_w          = pod_irq_vec_i;
    assign dcls_s0_mtime_w            = pod_mtime_i;
    assign dcls_s1_mtime_w            = pod_mtime_i;
    assign dcls_st_q                  = DST_IDLE;
    assign dcls_st_cnt_q              = {DCLS_SKEW_W{1'b0}};
    assign dcls_st_req_q              = '0;
    assign dcls_st_dirty_wb_q         = 1'b0;
    assign dcls_rd_out_q              = 5'd0;
    assign dcls_escaped_stores_q      = 32'd0;
    for (genvar gd = 0; gd < EFF_DCLS_SKEW; gd++) begin : g_dcls_pipe_off
      assign dcls_imem_pipe_q[gd]  = {DCLS_IM_PKT_W{1'b0}};
      assign dcls_dmem_pipe_q[gd]  = {DCLS_DM_PKT_W{1'b0}};
      assign dcls_extwr_pipe_q[gd] = {DCLS_EW_PKT_W{1'b0}};
    end
    /* verilator lint_off UNUSEDSIGNAL */
    wire _unused_dcls_hooks = &{1'b0, lockstep_req_i, lockstep_exit_req_i,
                                lockstep_hard_lock_i, safety_rst_n_i,
                                eff_dcls_fuse_req_c, eff_dcls_split_req_c,
                                eff_dcls_lockstep_req_c, eff_dcls_exit_req_c,
                                eff_dcls_sw_coop_ack_c,
                                dcls_selftest_en_i, dcls_inj_err_i,
                                dcls_inj_field_sel_i, dcls_inj_fsm_seu_i,
                                dcls_ecc_dbe_i, dcls_sync_state_done_i,
                                dcls_s0_ret_v_c, dcls_s1_ret_v_c,
                                dcls_s0_ret_pc_c, dcls_s1_ret_pc_c,
                                dcls_s0_ret_rd_c, dcls_s1_ret_rd_c,
                                dcls_s0_ret_val_c, dcls_s1_ret_val_c,
                                dcls_s0_csr_we_c, dcls_s1_csr_we_c,
                                dcls_s0_csr_addr_c, dcls_s1_csr_addr_c,
                                dcls_s0_csr_val_c, dcls_s1_csr_val_c,
                                dcls_s0_st_v_c, dcls_s1_st_v_c,
                                dcls_s0_st_addr_c, dcls_s1_st_addr_c,
                                dcls_s0_st_data_c, dcls_s1_st_data_c,
                                dcls_s0_st_strb_c, dcls_s1_st_strb_c,
                                dcls_ext_store_valid_w, dcls_st_cnt_q,
                                c0_ext_wr_valid_raw_c, c0_ext_wr_addr_raw_c,
                                c0_ext_wr_bytes_raw_c, c0_snoop_coll_raw_c,
                                dcls_s1_ew_valid_c, dcls_s1_ew_addr_c,
                                dcls_s1_ew_bytes_c, dcls_s1_ew_all_c,
                                dcls_in_sync_raw_c, dcls_in_exit_c,
                                s0_busy_for_fsm_c, s1_busy_for_fsm_c};
    /* verilator lint_on UNUSEDSIGNAL */
  end

  mosaic_core_fusion #(
      .RECONFIG_CYCLES (4),
      .BASE_WIDTH      (BASE_WIDTH)
  ) u_fusion (
      .clk                      (clk),
      .rst_n                    (rst_n_c),
      .fuse_req_i               (fuse_req_i),
      .split_req_i              (split_req_i),
      .sw_coop_ack_i            (sw_coop_ack_i),
      .h0_inflight_busy_i       (use_legacy_pod_c ? pod_s0_busy_c : c0_inflight_busy),
      .h1_inflight_busy_i       (use_legacy_pod_c ? pod_s1_busy_c : c1_inflight_busy),
      .pending_obligations_i    (pending_obligations_i),
      .h0_pc_i                  (use_legacy_pod_c ? pod_s0_pc_q : c0_arch_pc),
      .h1_pc_i                  (use_legacy_pod_c ? pod_s1_pc_q : c1_arch_pc),
      .h0_asid_i                (asid_override_en_i ? c0_asid_override_i : c0_arch_asid),
      .h1_asid_i                (asid_override_en_i ? c1_asid_override_i : c1_arch_asid),
      .step_valid_i             (use_legacy_pod_c
                                   ? (pod_step_uops_c != 5'd0)
                                   : ((c0_retire_cnt != {FUS_CNT_W{1'b0}}) ||
                                      (c1_retire_cnt != {FUS_CNT_W{1'b0}}))),
      .step_uops_i              (use_legacy_pod_c ? pod_step_uops_c : step_uops_c),
      .step_remote_op_i         (use_legacy_pod_c
                                   ? pod_step_remote_c
                                   : (fusion_active && (c1_retire_cnt != {FUS_CNT_W{1'b0}}))),
      .fault_or_irq_i           (use_legacy_pod_c
                                   ? (pod_trap_pulse_c || fault_or_irq_i)
                                   : (c0_trap_valid || c1_trap_valid || fault_or_irq_i)),
      .l0_barrier_done_i        ((use_legacy_pod_c || TRUE_POD_EN) ? pod_l0_barrier_clean_w : 1'b1),
      .wb_drain_done_i          (TRUE_POD_EN ? tf_wb_drain_done_c : 1'b1),
      .lockstep_active_i        (dcls_in_lockstep_c || dcls_safe_fault_w),
      .fusion_state_o           (fusion_state_u),
      .fused_active_o           (fusion_active_u),
      .protocol_reject_o        (fusion_reject_u),
      .effective_width_o        (fusion_eff_w_u),
      .h0_saved_pc_o            (fusion_h0_saved_pc_u),
      .h1_saved_pc_o            (fusion_h1_saved_pc_u),
      .remaining_obligations_o  (o_fusion_remaining_obligations_o),
      .reconfig_cost_cycles_o   (fusion_reconfig_cost_u),
      .remote_op_cost_cycles_o  (fusion_remote_cost_u),
      .rob_ineff_cycles_o       (fusion_rob_ineff_u),
      .retired_ops_o            (o_fusion_retired_ops_o)
  );

  // =========================================================================
  // Live Distributed ROB Tracking Queue (when `drob_ext_en_i == 0`) + Mux
  // =========================================================================
  logic                    drob_alloc_ready_w;
  logic [7:0]              drob_alloc_seq_w;
  logic [DROB_CNT_W-1:0]   drob_live_count_w;
  logic [63:0]             drob_retire_pc_w;
  logic [63:0]             drob_retire_value_w;

  assign o_drob_alloc_ready_o = drob_alloc_ready_w;
  assign o_drob_alloc_seq_o   = drob_alloc_seq_w;
  assign o_drob_live_count_o  = 7'(drob_live_count_w);

  // Synthesizable packed DCLS + Tile-L0 hardware status/telemetry bus when `dcls_obs_en_i == 1`
  // (keeps mosaic_fused_dualcore 100% PINMISSING-clean for all legacy callers while giving
  // `w4_pod_top.sv` zero-hierarchical-reference synthesizable observability!)
  wire [63:0] dcls_obs_word0_c = {
      dcls_lockstep_cyc_w[31:0],
      tf_wb_drain_cnt_q[3:0],
      tf_wb_drain_done_c,
      dcls_irq_mask_w,
      dcls_l0_snoop_en_w,
      dcls_l0_lockstep_mode_w,
      pod_l0_barrier_clean_w,
      pod_l0_mode_fused_w,
      dcls_fault_cause_mask_w[7:0],
      dcls_err_dr_w[1:0],
      dcls_lockstep_locked_w,
      dcls_safe_fault_w,
      dcls_bus_clamp_w,
      dcls_fsm_state_code_w[6:0],
      dcls_active_mode_w[1:0]
  };
  wire [63:0] dcls_obs_word1_c = {dcls_escaped_stores_q[31:0], dcls_fault_cnt_w[31:0]};

  assign o_drob_retire_value_o = dcls_obs_en_i ? dcls_obs_word0_c : drob_retire_value_w;
  assign o_drob_retire_pc_o    = dcls_obs_en_i ? dcls_obs_word1_c : drob_retire_pc_w;

  if (ENABLE_LEGACY_DROB) begin : g_legacy_drob
    // Bulk queue payloads live in an unreset clock-only block for BRAM/SRAM inference.
    logic [1:0]              live_q_seg_q   [0:DROB_Q_N-1];
    logic [63:0]             live_q_pc_q    [0:DROB_Q_N-1];
    logic [4:0]              live_q_rd_q    [0:DROB_Q_N-1];
    logic [63:0]             live_q_val_q   [0:DROB_Q_N-1];
    logic                    live_q_fault_q [0:DROB_Q_N-1];
    logic [5:0]              live_q_cause_q [0:DROB_Q_N-1];
    logic [DROB_Q_PTR_W-1:0] live_q_head_q, live_q_tail_q;
    logic [DROB_Q_CNT_W-1:0] live_q_cnt_q;

    logic                    live_comp_valid_q;
    logic [7:0]              live_comp_seq_q;
    logic [63:0]             live_comp_val_q;
    logic                    live_comp_fault_q;
    logic [5:0]              live_comp_cause_q;

    logic                    live_alloc_valid_c;
    logic                    live_alloc_fire_c;
    assign live_alloc_valid_c = !drob_ext_en_i && !live_comp_valid_q &&
                                (live_q_cnt_q != {DROB_Q_CNT_W{1'b0}});
    assign live_alloc_fire_c  = live_alloc_valid_c && drob_alloc_ready_w;

    localparam int unsigned IN_EV_IDX_W = (2 * FUS_RET_N <= 1) ? 1 : $clog2(2 * FUS_RET_N);

    logic [1:0]           in_ev_seg_c   [0:2*FUS_RET_N-1];
    logic [63:0]          in_ev_pc_c    [0:2*FUS_RET_N-1];
    logic [4:0]           in_ev_rd_c    [0:2*FUS_RET_N-1];
    logic [63:0]          in_ev_val_c   [0:2*FUS_RET_N-1];
    logic                 in_ev_fault_c [0:2*FUS_RET_N-1];
    logic [5:0]           in_ev_cause_c [0:2*FUS_RET_N-1];
    logic [FUS_SUM_W-1:0] in_ev_cnt_c;

    always_comb begin
      logic [IN_EV_IDX_W-1:0] wr_idx_v;
      wr_idx_v    = '0;
      in_ev_cnt_c = {FUS_SUM_W{1'b0}};
      for (int i = 0; i < 2 * int'(FUS_RET_N); i++) begin
        in_ev_seg_c[i]   = 2'd0;
        in_ev_pc_c[i]    = 64'd0;
        in_ev_rd_c[i]    = 5'd0;
        in_ev_val_c[i]   = 64'd0;
        in_ev_fault_c[i] = 1'b0;
        in_ev_cause_c[i] = 6'd0;
      end
      if (!drob_ext_en_i) begin
        if (use_legacy_pod_c) begin
          for (int unsigned l = 0; l < POD_MAX_W; l++) begin
            if (pod_ev_valid_c[l] && (in_ev_cnt_c < FUS_SUM_W'(2 * FUS_RET_N))) begin
              wr_idx_v                = in_ev_cnt_c[IN_EV_IDX_W-1:0];
              in_ev_seg_c[wr_idx_v]   = pod_ev_seg_c[l];
              in_ev_pc_c[wr_idx_v]    = pod_ev_pc_c[l];
              in_ev_rd_c[wr_idx_v]    = pod_ev_rd_c[l];
              in_ev_val_c[wr_idx_v]   = pod_ev_val_c[l];
              in_ev_fault_c[wr_idx_v] = pod_ev_fault_c[l];
              in_ev_cause_c[wr_idx_v] = pod_ev_cause_c[l];
              in_ev_cnt_c             = in_ev_cnt_c + FUS_SUM_W'(1);
            end
          end
        end else begin
          for (int unsigned l = 0; l < FUS_RET_N; l++) begin
            if (c0_ev_valid[l]) begin
              wr_idx_v                = in_ev_cnt_c[IN_EV_IDX_W-1:0];
              in_ev_seg_c[wr_idx_v]   = 2'd0;
              in_ev_pc_c[wr_idx_v]    = c0_ev_pc[l*FUS_XLEN +: FUS_XLEN];
              in_ev_rd_c[wr_idx_v]    = c0_ev_rd[l*FUS_RD_W +: FUS_RD_W];
              in_ev_val_c[wr_idx_v]   = c0_ev_value[l*FUS_XLEN +: FUS_XLEN];
              in_ev_fault_c[wr_idx_v] = c0_ev_trap[l];
              in_ev_cause_c[wr_idx_v] = c0_ev_trap_cause[l*FUS_XLEN +: 6];
              in_ev_cnt_c             = in_ev_cnt_c + FUS_SUM_W'(1);
            end
          end
          for (int unsigned l = 0; l < FUS_RET_N; l++) begin
            if (c1_ev_valid[l]) begin
              wr_idx_v                = in_ev_cnt_c[IN_EV_IDX_W-1:0];
              in_ev_seg_c[wr_idx_v]   = 2'd1;
              in_ev_pc_c[wr_idx_v]    = c1_ev_pc[l*FUS_XLEN +: FUS_XLEN];
              in_ev_rd_c[wr_idx_v]    = c1_ev_rd[l*FUS_RD_W +: FUS_RD_W];
              in_ev_val_c[wr_idx_v]   = c1_ev_value[l*FUS_XLEN +: FUS_XLEN];
              in_ev_fault_c[wr_idx_v] = c1_ev_trap[l];
              in_ev_cause_c[wr_idx_v] = c1_ev_trap_cause[l*FUS_XLEN +: 6];
              in_ev_cnt_c             = in_ev_cnt_c + FUS_SUM_W'(1);
            end
          end
        end
      end
    end

    // Control pointers and completion latch (reset on `rst || drob_ext_en_i`)
    always_ff @(posedge clk) begin
      if (rst || drob_ext_en_i) begin
        live_q_head_q     <= {DROB_Q_PTR_W{1'b0}};
        live_q_tail_q     <= {DROB_Q_PTR_W{1'b0}};
        live_q_cnt_q      <= {DROB_Q_CNT_W{1'b0}};
        live_comp_valid_q <= 1'b0;
        live_comp_seq_q   <= 8'd0;
        live_comp_val_q   <= 64'd0;
        live_comp_fault_q <= 1'b0;
        live_comp_cause_q <= 6'd0;
      end else begin
        logic [DROB_Q_CNT_W-1:0] next_cnt_v;
        logic [DROB_Q_PTR_W-1:0] next_tail_v;
        next_cnt_v  = live_q_cnt_q;
        next_tail_v = live_q_tail_q;

        if (live_alloc_fire_c) begin
          live_comp_valid_q <= 1'b1;
          live_comp_seq_q   <= drob_alloc_seq_w;
          live_comp_val_q   <= live_q_val_q[live_q_head_q];
          live_comp_fault_q <= live_q_fault_q[live_q_head_q];
          live_comp_cause_q <= live_q_cause_q[live_q_head_q];
          live_q_head_q     <= live_q_head_q + DROB_Q_PTR_W'(1);
          next_cnt_v         = next_cnt_v - DROB_Q_CNT_W'(1);
        end else begin
          live_comp_valid_q <= 1'b0;
        end

        for (int i = 0; i < 2 * int'(FUS_RET_N); i++) begin
          if ((FUS_SUM_W'(i) < in_ev_cnt_c) && (next_cnt_v < DROB_Q_CNT_W'(DROB_Q_N))) begin
            next_tail_v = next_tail_v + DROB_Q_PTR_W'(1);
            next_cnt_v  = next_cnt_v + DROB_Q_CNT_W'(1);
          end
        end

        live_q_tail_q <= next_tail_v;
        live_q_cnt_q  <= next_cnt_v;
      end
    end

    // Unreset bulk payload storage for live DROB tracking queue
    always_ff @(posedge clk) begin
      if (!drob_ext_en_i) begin
        logic [DROB_Q_CNT_W-1:0] pay_cnt_v;
        logic [DROB_Q_PTR_W-1:0] pay_tail_v;
        pay_cnt_v  = live_alloc_fire_c ? (live_q_cnt_q - DROB_Q_CNT_W'(1)) : live_q_cnt_q;
        pay_tail_v = live_q_tail_q;
        for (int i = 0; i < 2 * int'(FUS_RET_N); i++) begin
          if ((FUS_SUM_W'(i) < in_ev_cnt_c) && (pay_cnt_v < DROB_Q_CNT_W'(DROB_Q_N))) begin
            live_q_seg_q[pay_tail_v]   <= in_ev_seg_c[i];
            live_q_pc_q[pay_tail_v]    <= in_ev_pc_c[i];
            live_q_rd_q[pay_tail_v]    <= in_ev_rd_c[i];
            live_q_val_q[pay_tail_v]   <= in_ev_val_c[i];
            live_q_fault_q[pay_tail_v] <= in_ev_fault_c[i];
            live_q_cause_q[pay_tail_v] <= in_ev_cause_c[i];
            pay_tail_v                  = pay_tail_v + DROB_Q_PTR_W'(1);
            pay_cnt_v                   = pay_cnt_v + DROB_Q_CNT_W'(1);
          end
        end
      end
    end

    mosaic_distributed_rob #(
        .NUM_SEGMENTS (4),
        .SEG_ENTRIES  (DROB_SEG_ENTRIES)
    ) u_drob (
        .clk                 (clk),
        .rst_n               (rst_n_c),
        .alloc_valid_i       (drob_ext_en_i ? drob_alloc_valid_i : live_alloc_valid_c),
        .alloc_ready_o       (drob_alloc_ready_w),
        .alloc_seg_i         (drob_ext_en_i ? drob_alloc_seg_i   : live_q_seg_q[live_q_head_q]),
        .alloc_pc_i          (drob_ext_en_i ? drob_alloc_pc_i    : live_q_pc_q[live_q_head_q]),
        .alloc_rd_i          (drob_ext_en_i ? drob_alloc_rd_i    : live_q_rd_q[live_q_head_q]),
        .alloc_seq_o         (drob_alloc_seq_w),
        .comp_valid_i        (drob_ext_en_i ? drob_comp_valid_i  : live_comp_valid_q),
        .comp_seq_i          (drob_ext_en_i ? drob_comp_seq_i    : live_comp_seq_q),
        .comp_value_i        (drob_ext_en_i ? drob_comp_value_i  : live_comp_val_q),
        .comp_fault_i        (drob_ext_en_i ? drob_comp_fault_i  : live_comp_fault_q),
        .comp_cause_i        (drob_ext_en_i ? drob_comp_cause_i  : live_comp_cause_q),
        .inject_lost_token_i (drob_inject_lost_token_i),
        .recover_token_i     (drob_recover_token_i),
        .retire_valid_o      (o_drob_retire_valid_o),
        .retire_trap_o       (o_drob_retire_trap_o),
        .retire_seq_o        (o_drob_retire_seq_o),
        .retire_seg_o        (o_drob_retire_seg_o),
        .retire_pc_o         (drob_retire_pc_w),
        .retire_rd_o         (o_drob_retire_rd_o),
        .retire_value_o      (drob_retire_value_w),
        .retire_cause_o      (o_drob_retire_cause_o),
        .seg_flush_mask_o    (o_drob_seg_flush_mask_o),
        .head_seq_o          (o_drob_head_seq_o),
        .tail_seq_o          (o_drob_tail_seq_o),
        .token_owner_seg_o   (o_drob_token_owner_seg_o),
        .token_fault_stall_o (o_drob_token_fault_stall_o),
        .live_count_o        (drob_live_count_w)
    );
  end else begin : g_no_legacy_drob
    assign drob_alloc_ready_w         = 1'b0;
    assign drob_alloc_seq_w           = 8'd0;
    assign drob_live_count_w          = {DROB_CNT_W{1'b0}};
    assign drob_retire_pc_w           = 64'd0;
    assign drob_retire_value_w        = 64'd0;
    assign o_drob_retire_valid_o      = 1'b0;
    assign o_drob_retire_trap_o       = 1'b0;
    assign o_drob_retire_seq_o        = 8'd0;
    assign o_drob_retire_seg_o        = 2'd0;
    assign o_drob_retire_rd_o         = 5'd0;
    assign o_drob_retire_cause_o      = 6'd0;
    assign o_drob_seg_flush_mask_o    = 4'd0;
    assign o_drob_head_seq_o          = 8'd0;
    assign o_drob_tail_seq_o          = 8'd0;
    assign o_drob_token_owner_seg_o   = 2'd0;
    assign o_drob_token_fault_stall_o = 1'b0;
    /* verilator lint_off UNUSEDSIGNAL */
    wire _unused_drob_in_c = &{1'b0, drob_ext_en_i, drob_alloc_valid_i, drob_alloc_seg_i,
                               drob_alloc_pc_i, drob_alloc_rd_i, drob_comp_valid_i,
                               drob_comp_seq_i, drob_comp_value_i, drob_comp_fault_i,
                               drob_comp_cause_i, drob_inject_lost_token_i, drob_recover_token_i};
    /* verilator lint_on UNUSEDSIGNAL */
  end

  // =========================================================================
  // Core 0 (`u_c0`, HART_ID = 0) and Core 1 (`u_c1`, HART_ID = 1)
  // =========================================================================
  /* verilator lint_off PINCONNECTEMPTY */
  // Peer hardware coherence snoop between c0 and c1 (registered for zero combinational
  // loops with same-cycle Tile-L0 snoop and complete write-back L1D store visibility).
  logic        c0_coh_wr_valid, c1_coh_wr_valid;
  logic [63:0] c0_coh_wr_addr,  c1_coh_wr_addr;
  logic [3:0]  c0_coh_wr_bytes, c1_coh_wr_bytes;
  logic        c0_coh_wr_all,   c1_coh_wr_all;

  // Wave 24 P0-9: Synthesizable per-core coherence export bus when dcls_obs_en_i == 1
  // (keeps mosaic_fused_dualcore 100% PINMISSING-clean for legacy callers while exposing
  // per-core coh_wr_* & coh_snoop_busy cleanly to w4_pod_top.sv!)
  wire [15:0] coh_obs_flags_c = {
      2'd0,
      c1_coh_snoop_busy,
      c1_coh_wr_all,
      c1_coh_wr_bytes[3:0],
      c1_coh_wr_valid,
      c0_coh_snoop_busy,
      c0_coh_wr_all,
      c0_coh_wr_bytes[3:0],
      c0_coh_wr_valid
  };
  assign o_fusion_h0_saved_pc_o         = dcls_obs_en_i ? c0_coh_wr_addr  : fusion_h0_saved_pc_u;
  assign o_fusion_h1_saved_pc_o         = dcls_obs_en_i ? c1_coh_wr_addr  : fusion_h1_saved_pc_u;
  assign o_fusion_reconfig_cost_cycles_o = dcls_obs_en_i ? coh_obs_flags_c : fusion_reconfig_cost_u;

  // Wave 11D + 15B-1 + 21: SWMR Directory-Backed Coherent Dual-Core Crossbar
  mosaic_dualcore_coh_xbar #(
      .NUM_LINES  (COH_DIR_LINES),
      .LINE_WORDS (8)
  ) u_coh_xbar (
      .clk                     (clk),
      .rst                     (rst),
      .coh_xbar_en_i           (coh_xbar_en_i),
      .c0_dmem_req_valid_i     (coh_xbar_en_i && dn0_req_valid_c),
      .c0_dmem_req_ready_o     (xbar_c0_dmem_req_ready),
      .c0_dmem_req_we_i        (dn0_req_s_c.we),
      .c0_dmem_req_dirty_wb_i  (dn0_dirty_wb_c),
      .c0_dmem_req_addr_i      (dn0_req_s_c.addr),
      .c0_dmem_req_size_i      (dn0_req_s_c.size),
      .c0_dmem_req_wstrb_i     (dn0_req_s_c.wstrb),
      .c0_dmem_req_wdata_i     (dn0_req_s_c.wdata),
      .c0_dmem_req_amo_i       (dn0_req_s_c.amo),
      .c0_dmem_req_amo_op_i    (4'(dn0_req_s_c.amo_op)),
      .c0_dmem_req_aq_i        (dn0_req_s_c.aq),
      .c0_dmem_req_rl_i        (dn0_req_s_c.rl),
      .c0_dmem_rsp_valid_o     (xbar_c0_dmem_rsp_valid),
      .c0_dmem_rsp_ready_i     (dn0_rsp_ready_c),
      .c0_dmem_rsp_rdata_o     (xbar_c0_dmem_rsp_rdata),
      .c0_dmem_rsp_fault_o     (xbar_c0_dmem_rsp_fault),
      .c1_dmem_req_valid_i     (coh_xbar_en_i && dn1_req_valid_c),
      .c1_dmem_req_ready_o     (xbar_c1_dmem_req_ready),
      .c1_dmem_req_we_i        (dn1_req_s_c.we),
      .c1_dmem_req_dirty_wb_i  (dn1_dirty_wb_c),
      .c1_dmem_req_addr_i      (dn1_req_s_c.addr),
      .c1_dmem_req_size_i      (dn1_req_s_c.size),
      .c1_dmem_req_wstrb_i     (dn1_req_s_c.wstrb),
      .c1_dmem_req_wdata_i     (dn1_req_s_c.wdata),
      .c1_dmem_req_amo_i       (dn1_req_s_c.amo),
      .c1_dmem_req_amo_op_i    (4'(dn1_req_s_c.amo_op)),
      .c1_dmem_req_aq_i        (dn1_req_s_c.aq),
      .c1_dmem_req_rl_i        (dn1_req_s_c.rl),
      .c1_dmem_rsp_valid_o     (xbar_c1_dmem_rsp_valid),
      .c1_dmem_rsp_ready_i     (dn1_rsp_ready_c),
      .c1_dmem_rsp_rdata_o     (xbar_c1_dmem_rsp_rdata),
      .c1_dmem_rsp_fault_o     (xbar_c1_dmem_rsp_fault),
      .c0_coh_wr_valid_i       (use_legacy_pod_c ? pod_l0_s0_to_xbar_valid_w : c0_coh_wr_valid),
      .c0_coh_wr_addr_i        (use_legacy_pod_c ? pod_l0_s0_to_xbar_pa_w    : c0_coh_wr_addr),
      .c0_coh_wr_bytes_i       (use_legacy_pod_c ? 4'd8                      : c0_coh_wr_bytes),
      .c0_coh_wr_all_i         (use_legacy_pod_c ? 1'b0                      : c0_coh_wr_all),
      .c0_coh_snoop_busy_i     (use_legacy_pod_c ? 1'b0                      : c0_coh_snoop_busy),
      .c1_coh_wr_valid_i       (use_legacy_pod_c ? pod_l0_s1_to_xbar_valid_w : (!dcls_in_lockstep_c && c1_coh_wr_valid)),
      .c1_coh_wr_addr_i        (use_legacy_pod_c ? pod_l0_s1_to_xbar_pa_w    : c1_coh_wr_addr),
      .c1_coh_wr_bytes_i       (use_legacy_pod_c ? 4'd8                      : c1_coh_wr_bytes),
      .c1_coh_wr_all_i         (use_legacy_pod_c ? 1'b0                      : (!dcls_in_lockstep_c && c1_coh_wr_all)),
      .c1_coh_snoop_busy_i     (use_legacy_pod_c ? 1'b0                      : (!dcls_in_lockstep_c && c1_coh_snoop_busy)),
      .c0_snoop_valid_o        (xbar_c0_snoop_valid),
      .c0_snoop_addr_o         (xbar_c0_snoop_addr),
      .c0_snoop_bytes_o        (xbar_c0_snoop_bytes),
      .c0_snoop_all_o          (xbar_c0_snoop_all),
      .c1_snoop_valid_o        (xbar_c1_snoop_valid),
      .c1_snoop_addr_o         (xbar_c1_snoop_addr),
      .c1_snoop_bytes_o        (xbar_c1_snoop_bytes),
      .c1_snoop_all_o          (xbar_c1_snoop_all),
      .ext_dma_req_valid_i     (ext_dma_req_valid_i),
      .ext_dma_req_ready_o     (ext_dma_req_ready_o),
      .ext_dma_req_addr_i      (ext_dma_req_addr_i),
      .ext_dma_req_wdata_i     (ext_dma_req_wdata_i),
      .ext_dma_req_wstrb_i     (ext_dma_req_wstrb_i),
      .ext_dma_rsp_valid_o     (ext_dma_rsp_valid_o),
      .ext_dma_rsp_fault_o     (ext_dma_rsp_fault_o),
      .sh_dmem_req_valid_o     (sh_dmem_req_valid_o),
      .sh_dmem_req_ready_i     (sh_dmem_req_ready_i),
      .sh_dmem_req_we_o        (sh_dmem_req_we_o),
      .sh_dmem_req_dirty_wb_o  (sh_dmem_req_dirty_wb_o),
      .sh_dmem_req_addr_o      (sh_dmem_req_addr_o),
      .sh_dmem_req_size_o      (sh_dmem_req_size_o),
      .sh_dmem_req_wstrb_o     (sh_dmem_req_wstrb_o),
      .sh_dmem_req_wdata_o     (sh_dmem_req_wdata_o),
      .sh_dmem_req_amo_o       (sh_dmem_req_amo_o),
      .sh_dmem_req_amo_op_o    (sh_dmem_req_amo_op_o),
      .sh_dmem_req_aq_o        (sh_dmem_req_aq_o),
      .sh_dmem_req_rl_o        (sh_dmem_req_rl_o),
      .sh_dmem_rsp_valid_i     (sh_dmem_rsp_valid_i),
      .sh_dmem_rsp_ready_o     (sh_dmem_rsp_ready_o),
      .sh_dmem_rsp_rdata_i     (sh_dmem_rsp_rdata_i),
      .sh_dmem_rsp_fault_i     (sh_dmem_rsp_fault_i),
      .o_coh_dir_req_ctr_o     (o_coh_dir_req_ctr_o),
      .o_coh_snoop_ctr_o       (o_coh_snoop_ctr_o),
      .o_coh_wb_drain_ctr_o    (o_coh_wb_drain_ctr_o),
      .o_coh_evict_snoop_ctr_o (o_coh_evict_snoop_ctr_o),
      .o_coh_upg_ctr_o         (o_coh_upg_ctr_o),
      // Keep full WB-L1D directory tracking intact in TRUE_POD_EN so external DMA
      // snoops properly drain dirty WB-L1D lines in both SPLIT and FUSED modes, while
      // suppressing pointless intra-pod c0<->c1 upgrade snoops during FUSED run and
      // clearing stale pre-transition upgrade queues once TF_DONE finishes WB-L1D drain!
      .pod_fused_mode_i        ((use_legacy_pod_c || TRUE_POD_EN) && pod_l0_mode_fused_w),
      .pod_flash_inv_i         ((use_legacy_pod_c && fusion_trans_hold) ||
                                (TRUE_POD_EN && tf_need_drain_c && (tf_st_q == TF_DONE)))
  );

  logic        c0_dmem_wr_valid_q, c1_dmem_wr_valid_q;
  logic [63:0] c0_dmem_wr_addr_q,  c1_dmem_wr_addr_q;
  logic [3:0]  c0_dmem_wr_bytes_q, c1_dmem_wr_bytes_q;

  always_ff @(posedge clk) begin
    if (rst) begin
      c0_dmem_wr_valid_q <= 1'b0;
      c0_dmem_wr_addr_q  <= 64'd0;
      c0_dmem_wr_bytes_q <= 4'd0;
      c1_dmem_wr_valid_q <= 1'b0;
      c1_dmem_wr_addr_q  <= 64'd0;
      c1_dmem_wr_bytes_q <= 4'd0;
    end else begin
      c0_dmem_wr_valid_q <= dn0_req_valid_c && dn0_req_ready_c &&
                            (dn0_req_s_c.we || dn0_req_s_c.amo);
      c0_dmem_wr_addr_q  <= dn0_req_s_c.addr;
      c0_dmem_wr_bytes_q <= dn0_req_s_c.size[2] ? 4'd8 : 4'(1 << dn0_req_s_c.size[1:0]);
      c1_dmem_wr_valid_q <= dn1_req_valid_c && dn1_req_ready_c &&
                            (dn1_req_s_c.we || dn1_req_s_c.amo);
      c1_dmem_wr_addr_q  <= dn1_req_s_c.addr;
      c1_dmem_wr_bytes_q <= dn1_req_s_c.size[2] ? 4'd8 : 4'(1 << dn1_req_s_c.size[1:0]);
    end
  end

  logic        c0_peer_wr_v_c, c1_peer_wr_v_c;
  logic [63:0] c0_peer_wr_addr_c,  c1_peer_wr_addr_c;
  logic [3:0]  c0_peer_wr_bytes_c, c1_peer_wr_bytes_c;
  logic        c0_peer_wr_all_c,   c1_peer_wr_all_c;
  logic        c0_ext_wr_valid_c, c1_ext_wr_valid_c;
  logic [63:0] c0_ext_wr_addr_c,  c1_ext_wr_addr_c;
  logic [3:0]  c0_ext_wr_bytes_c, c1_ext_wr_bytes_c;
  logic        c0_snoop_coll_c,   c1_snoop_coll_c;

  wire peer_snoop_active_c = peer_l1_snoop_en_i && !dcls_in_lockstep_c && !dcls_latched_fault_c;

`ifdef MOSAIC_FUS_MUTANT_NO_WB_L1D_SNOOP
  // NEGATIVE CONTROL: pre-Wave-10E blind spot -- ignore CPU-side WB-L1D store commits
  assign c0_peer_wr_v_c     = peer_snoop_active_c && c1_dmem_wr_valid_q;
  assign c0_peer_wr_addr_c  = c1_dmem_wr_addr_q;
  assign c0_peer_wr_bytes_c = c1_dmem_wr_bytes_q;
  assign c0_peer_wr_all_c   = 1'b0;
  assign c1_peer_wr_v_c     = peer_snoop_active_c && c0_dmem_wr_valid_q;
  assign c1_peer_wr_addr_c  = c0_dmem_wr_addr_q;
  assign c1_peer_wr_bytes_c = c0_dmem_wr_bytes_q;
  assign c1_peer_wr_all_c   = 1'b0;
  /* verilator lint_off UNUSEDSIGNAL */
  logic mut_unused_coh_c;
  assign mut_unused_coh_c = c0_coh_wr_valid ^ c1_coh_wr_valid ^ (^c0_coh_wr_addr) ^
                            (^c1_coh_wr_addr) ^ (^c0_coh_wr_bytes) ^ (^c1_coh_wr_bytes) ^
                            c0_coh_wr_all ^ c1_coh_wr_all;
  /* verilator lint_on UNUSEDSIGNAL */
`else
  assign c0_peer_wr_v_c     = peer_snoop_active_c && (c1_coh_wr_valid || c1_dmem_wr_valid_q);
  assign c0_peer_wr_addr_c  = c1_coh_wr_valid ? c1_coh_wr_addr  : c1_dmem_wr_addr_q;
  assign c0_peer_wr_bytes_c = c1_coh_wr_valid ? c1_coh_wr_bytes : c1_dmem_wr_bytes_q;
  assign c0_peer_wr_all_c   = peer_snoop_active_c && (c1_coh_wr_all ||
                              (c1_coh_wr_valid && c1_dmem_wr_valid_q &&
                               (c1_coh_wr_addr[63:6] != c1_dmem_wr_addr_q[63:6])));
  assign c1_peer_wr_v_c     = peer_snoop_active_c && (c0_coh_wr_valid || c0_dmem_wr_valid_q);
  assign c1_peer_wr_addr_c  = c0_coh_wr_valid ? c0_coh_wr_addr  : c0_dmem_wr_addr_q;
  assign c1_peer_wr_bytes_c = c0_coh_wr_valid ? c0_coh_wr_bytes : c0_dmem_wr_bytes_q;
  assign c1_peer_wr_all_c   = peer_snoop_active_c && (c0_coh_wr_all ||
                              (c0_coh_wr_valid && c0_dmem_wr_valid_q &&
                               (c0_coh_wr_addr[63:6] != c0_dmem_wr_addr_q[63:6])));
`endif

  assign c0_ext_wr_valid_raw_c = coh_xbar_en_i ? xbar_c0_snoop_valid : (c0_ext_write_valid_i || c0_peer_wr_v_c);
  assign c0_ext_wr_addr_raw_c  = coh_xbar_en_i ? xbar_c0_snoop_addr  : (c0_ext_write_valid_i ? c0_ext_write_addr_i : c0_peer_wr_addr_c);
  assign c0_ext_wr_bytes_raw_c = coh_xbar_en_i ? xbar_c0_snoop_bytes : (c0_ext_write_valid_i ? c0_ext_write_bytes_i : c0_peer_wr_bytes_c);
  assign c0_snoop_coll_raw_c   = coh_xbar_en_i ? (xbar_c0_snoop_all || c0_snoop_inv_all_i)
                                 : (c0_snoop_inv_all_i || c0_peer_wr_all_c ||
                                    (c0_ext_write_valid_i && c0_peer_wr_v_c &&
                                     (c0_ext_write_addr_i[63:6] != c0_peer_wr_addr_c[63:6])));

  assign c0_ext_wr_valid_c = dcls_in_sync_c ? 1'b0 : c0_ext_wr_valid_raw_c;
  assign c0_ext_wr_addr_c  = c0_ext_wr_addr_raw_c;
  assign c0_ext_wr_bytes_c = c0_ext_wr_bytes_raw_c;
  assign c0_snoop_coll_c   = (dcls_in_sync_c ? 1'b0 : c0_snoop_coll_raw_c) || tf_c0_flush_all_c;

  assign c1_ext_wr_valid_c = dcls_in_sync_c         ? 1'b0
                           : dcls_lockstep_active_c ? dcls_s1_ew_valid_c
                           : (coh_xbar_en_i ? xbar_c1_snoop_valid : (c1_ext_write_valid_i || c1_peer_wr_v_c));
  assign c1_ext_wr_addr_c  = dcls_lockstep_active_c ? dcls_s1_ew_addr_c
                           : (coh_xbar_en_i ? xbar_c1_snoop_addr  : (c1_ext_write_valid_i ? c1_ext_write_addr_i : c1_peer_wr_addr_c));
  assign c1_ext_wr_bytes_c = dcls_lockstep_active_c ? dcls_s1_ew_bytes_c
                           : (coh_xbar_en_i ? xbar_c1_snoop_bytes : (c1_ext_write_valid_i ? c1_ext_write_bytes_i : c1_peer_wr_bytes_c));
  assign c1_snoop_coll_c   = (dcls_in_sync_c         ? 1'b0
                            : dcls_lockstep_active_c ? dcls_s1_ew_all_c
                            : (coh_xbar_en_i ? (xbar_c1_snoop_all || c1_snoop_inv_all_i)
                               : (c1_snoop_inv_all_i || c1_peer_wr_all_c ||
                                  (c1_ext_write_valid_i && c1_peer_wr_v_c &&
                                   (c1_ext_write_addr_i[63:6] != c1_peer_wr_addr_c[63:6]))))) ||
                             tf_c1_flush_all_c;

  wire c0_rst_c = rst || (ENABLE_TRIMODE_DCLS && dcls_s0_uarch_rst_w);
  wire c1_rst_c = rst || (ENABLE_TRIMODE_DCLS && dcls_s1_uarch_rst_w);

  // =========================================================================
  // Wave 25 Track B/C: True Dual-Backend Pod 1-Cycle Registered Donor Ring,
  // 2-Entry Registered Return WB FIFOs & Mandatory Exit-Fused Drain Interlock
  // =========================================================================
  localparam int unsigned POD_CLUSTERS    = mosaic_cfg_pkg::MOSAIC_CLUSTERS;
  localparam int unsigned POD_HALF_CLU    = (POD_CLUSTERS >= 2) ? (POD_CLUSTERS / 2) : 1;
  localparam int unsigned POD_IQ_DEPTH    = mosaic_cfg_pkg::MOSAIC_IQ_ENTRIES;
  localparam int unsigned POD_TAG_W       = mosaic_id_pkg::MOSAIC_ID_W_PRF_TAG;
  localparam int unsigned POD_IGEN_W      = mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W;
  localparam int unsigned POD_IDX_W       = mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX;
  localparam int unsigned POD_RGEN_W      = mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN;
  localparam int unsigned POD_ROB_N       = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES;
  localparam int unsigned POD_OCC_W       = $clog2(POD_ROB_N + 1);
  localparam int unsigned POD_UOP_ID_W    = POD_IDX_W + POD_RGEN_W + 3;
  localparam int unsigned POD_META_W      = $bits(mosaic_uop_pkg::uop_meta_t);
  localparam int unsigned POD_WB_EV_W     = $bits(mosaic_uop_pkg::wb_event_t);
  localparam int unsigned POD_INS_PAY_W   = POD_UOP_ID_W + POD_META_W + FUS_XLEN +
                                            3 * (POD_TAG_W + POD_IGEN_W + 1 + FUS_XLEN) +
                                            POD_TAG_W + POD_IGEN_W;
  localparam int unsigned POD_MD_PAY_W    = POD_IDX_W + POD_RGEN_W + 3 +
                                            $bits(mosaic_pkg::md_op_e) + 1 + 2 * FUS_XLEN +
                                            POD_TAG_W + POD_IGEN_W +
                                            3 + FUS_XLEN + POD_TAG_W + POD_IGEN_W;
  localparam int unsigned POD_WU_PAY_W    = POD_TAG_W + POD_IGEN_W + FUS_XLEN;
  localparam int unsigned POD_WU_SLOTS    = 5 + 32;
  localparam int unsigned POD_REDIR_PAY_W = POD_IDX_W + POD_RGEN_W + FUS_XLEN + 1;
  localparam int unsigned POD_WB_CHS      = 4 * POD_HALF_CLU;

  function automatic logic PodRobIsYounger(
      input logic                 pf_v,
      input logic [POD_IDX_W-1:0] idx,
      input logic [POD_IDX_W-1:0] pf_head,
      input logic [POD_OCC_W-1:0] pf_keep
  );
    logic [POD_OCC_W-1:0] dist_v;
    if (idx >= pf_head) dist_v = POD_OCC_W'(idx) - POD_OCC_W'(pf_head);
    else                dist_v = (POD_OCC_W'(POD_ROB_N) - POD_OCC_W'(pf_head)) + POD_OCC_W'(idx);
    PodRobIsYounger = pf_v && (dist_v >= pf_keep);
  endfunction

  // Master <-> Ring <-> Worker interface wires
  logic                                     c0_donor_master_en_c;
  logic                                     c1_donor_worker_en_c;
  logic                                     c1_donor_exit_flush_c;
  logic                                     c1_donor_worker_busy_w;

  logic [POD_HALF_CLU-1:0]                  c0_m_ins0_valid_w, c0_m_ins1_valid_w;
  logic [POD_HALF_CLU*POD_INS_PAY_W-1:0]    c0_m_ins0_pay_w,   c0_m_ins1_pay_w;
  logic [POD_HALF_CLU-1:0]                  c0_m_room0_c,      c0_m_room1_c;
  logic [POD_HALF_CLU*8-1:0]                c0_m_iq_cnt_c;
  logic                                     c0_m_md_valid_w;
  logic [POD_MD_PAY_W-1:0]                  c0_m_md_pay_w;
  logic                                     c0_m_md_ready_c;
  logic [POD_WU_SLOTS-1:0]                  c0_m_wu_valid_w;
  logic [POD_WU_SLOTS*POD_WU_PAY_W-1:0]     c0_m_wu_pay_w;
  logic                                     c0_m_flush_w;
  logic                                     c0_m_pflush_v_w;
  logic [POD_IDX_W-1:0]                     c0_m_pflush_head_w;
  logic [POD_OCC_W-1:0]                     c0_m_pflush_keep_w;

  logic [POD_WB_CHS-1:0]                    c0_m_wb_valid_c;
  logic [POD_WB_CHS*POD_WB_EV_W-1:0]        c0_m_wb_ev_c;
  logic [POD_WB_CHS-1:0]                    c0_m_wb_ready_w;
  logic [POD_HALF_CLU-1:0]                  c0_m_redir_valid_c;
  logic [POD_HALF_CLU*POD_REDIR_PAY_W-1:0]  c0_m_redir_pay_c;
  logic [POD_HALF_CLU-1:0]                  c0_m_redir_ack_w;

  logic                                     c0_ext_borrow_wb_valid_c;
  mosaic_uop_pkg::wb_event_t                c0_ext_borrow_wb_ev_c;
  logic                                     c0_ext_borrow_wb_ready_w;

  logic [POD_HALF_CLU-1:0]                  c1_w_ins0_valid_c, c1_w_ins1_valid_c;
  logic [POD_HALF_CLU*POD_INS_PAY_W-1:0]    c1_w_ins0_pay_c,   c1_w_ins1_pay_c;
  logic [POD_HALF_CLU*8-1:0]                c1_w_iq_cnt_w;
  logic [POD_HALF_CLU-1:0]                  c1_w_flush_busy_w;
  logic                                     c1_w_md_valid_c;
  logic [POD_MD_PAY_W-1:0]                  c1_w_md_pay_c;
  logic                                     c1_w_md_ready_w;
  logic [POD_WU_SLOTS-1:0]                  c1_w_wu_valid_c;
  logic [POD_WU_SLOTS*POD_WU_PAY_W-1:0]     c1_w_wu_pay_c;
  logic                                     c1_w_flush_c;
  logic                                     c1_w_pflush_v_c;
  logic [POD_IDX_W-1:0]                     c1_w_pflush_head_c;
  logic [POD_OCC_W-1:0]                     c1_w_pflush_keep_c;

  logic [POD_WB_CHS-1:0]                    c1_w_wb_valid_w;
  logic [POD_WB_CHS*POD_WB_EV_W-1:0]        c1_w_wb_ev_w;
  logic [POD_WB_CHS-1:0]                    c1_w_wb_ready_c;
  logic [POD_HALF_CLU-1:0]                  c1_w_redir_valid_w;
  logic [POD_HALF_CLU*POD_REDIR_PAY_W-1:0]  c1_w_redir_pay_w;
  logic [POD_HALF_CLU-1:0]                  c1_w_redir_ready_c;
  logic                                     c1_w_md_wb_valid_w;
  mosaic_uop_pkg::wb_event_t                c1_w_md_wb_ev_w;
  logic                                     c1_w_md_wb_ready_c;

  logic [3:0]                               c0_local_issue_inc_w;
  logic [3:0]                               c0_local_exec_inc_w;
  logic [3:0]                               c0_local_wb_inc_w;
  logic [3:0]                               c1_worker_exec_inc_w;

`ifndef MOSAIC_CORE_HAS_POD_DONOR
  assign c1_donor_worker_busy_w = 1'b0;
  assign c0_m_ins0_valid_w      = '0;
  assign c0_m_ins0_pay_w        = '0;
  assign c0_m_ins1_valid_w      = '0;
  assign c0_m_ins1_pay_w        = '0;
  assign c0_m_md_valid_w        = 1'b0;
  assign c0_m_md_pay_w          = '0;
  assign c0_m_wu_valid_w        = '0;
  assign c0_m_wu_pay_w          = '0;
  assign c0_m_flush_w           = 1'b0;
  assign c0_m_pflush_v_w        = 1'b0;
  assign c0_m_pflush_head_w     = '0;
  assign c0_m_pflush_keep_w     = '0;
  assign c0_m_wb_ready_w        = '0;
  assign c0_m_redir_ack_w       = '0;
  assign c1_w_iq_cnt_w          = '0;
  assign c1_w_flush_busy_w      = '0;
  assign c1_w_md_ready_w        = 1'b0;
  assign c1_w_wb_valid_w        = '0;
  assign c1_w_wb_ev_w           = '0;
  assign c1_w_redir_valid_w     = '0;
  assign c1_w_redir_pay_w       = '0;
  assign c1_w_md_wb_valid_w     = 1'b0;
  assign c1_w_md_wb_ev_w        = '0;
  assign c0_local_issue_inc_w   = 4'd0;
  assign c0_local_exec_inc_w    = 4'd0;
  assign c0_local_wb_inc_w      = 4'd0;
  assign c1_worker_exec_inc_w   = 4'd0;
  assign o_c0_tma_pmu_flat_o      = '0;
  assign o_c0_tma_diag_pmu_flat_o = '0;
  /* verilator lint_off UNUSEDSIGNAL */
  wire _unused_pod_donor_s1 = &{1'b0, c0_donor_master_en_c, c1_donor_worker_en_c,
                                c1_donor_exit_flush_c, c0_m_room0_c, c0_m_room1_c,
                                c0_m_iq_cnt_c, c0_m_md_ready_c, c0_m_wb_valid_c, c0_m_wb_ev_c,
                                c0_m_redir_valid_c, c0_m_redir_pay_c,
                                c1_w_ins0_valid_c, c1_w_ins0_pay_c,
                                c1_w_ins1_valid_c, c1_w_ins1_pay_c,
                                c1_w_md_valid_c, c1_w_md_pay_c,
                                c1_w_wu_valid_c, c1_w_wu_pay_c,
                                c1_w_flush_c, c1_w_pflush_v_c,
                                c1_w_pflush_head_c, c1_w_pflush_keep_c,
                                c1_w_wb_ready_c, c1_w_redir_ready_c,
                                c1_w_md_wb_ready_c};
  /* verilator lint_on UNUSEDSIGNAL */
`endif

  if (TRUE_POD_EN && TRUE_DONOR_POD_EN) begin : g_true_donor_ring
    typedef enum logic [1:0] {
      DNR_IDLE        = 2'd0,
      DNR_ACTIVE      = 2'd1,
      DNR_WAIT_C0     = 2'd2,
      DNR_EXIT_FLUSH  = 2'd3
    } dnr_st_e;

    dnr_st_e dnr_st_q;
    logic [2:0] dnr_flush_cnt_q;

    // Forward ring resettable valid/control flops
    logic [POD_HALF_CLU-1:0] ring_ins0_v_q, ring_ins1_v_q;
    logic [1:0]              ring_sent_q    [0:POD_HALF_CLU-1];
    logic [1:0]              ring_sent_d1_q [0:POD_HALF_CLU-1];
    logic [7:0]              ring_iq_cnt_q  [0:POD_HALF_CLU-1];
    logic [POD_HALF_CLU-1:0] ring_fbusy_q;
    logic [5:0]              ring_purge_cd_q;
    logic                    ring_md_v_q;
    logic [1:0]              ring_md_cd_q;
    logic                    ring_c1_md_rdy_q;
    logic [POD_WU_SLOTS-1:0] ring_wu_v_q;
    logic                    ring_flush_q;
    logic                    ring_pflush_v_q;
    logic [POD_IDX_W-1:0]    ring_pflush_head_q;
    logic [POD_OCC_W-1:0]    ring_pflush_keep_q;

    // Forward ring unreset bulk payload flops ([RegisterHasNoReset] clean!)
    logic [POD_INS_PAY_W-1:0] ring_ins0_pay_q [0:POD_HALF_CLU-1];
    logic [POD_INS_PAY_W-1:0] ring_ins1_pay_q [0:POD_HALF_CLU-1];
    logic [POD_MD_PAY_W-1:0]  ring_md_pay_q;
    logic [POD_WU_PAY_W-1:0]  ring_wu_pay_q   [0:POD_WU_SLOTS-1];

    // Return 2-slot registered FIFOs: valid/head flops (resettable) + payload arrays (unreset)
    logic [1:0]                  ret_wb_v_q     [0:POD_WB_CHS-1];
    logic [POD_WB_CHS-1:0]       ret_wb_head_q;
    mosaic_uop_pkg::wb_event_t   ret_wb_ev_q    [0:POD_WB_CHS-1][0:1];

    logic [1:0]                  ret_rr_v_q     [0:POD_HALF_CLU-1];
    logic [POD_HALF_CLU-1:0]     ret_rr_head_q;
    logic [POD_REDIR_PAY_W-1:0]  ret_rr_pay_q   [0:POD_HALF_CLU-1][0:1];

    logic [1:0]                  ret_md_v_q;
    logic                        ret_md_head_q;
    mosaic_uop_pkg::wb_event_t   ret_md_ev_q    [0:1];

    // Hardware PMU counters
    logic [31:0] c0_loc_iss_q, c0_loc_exe_q, c0_loc_wb_q;
    logic [31:0] c1_dnr_iss_q, c1_dnr_exe_q, c1_dnr_wb_q;

    logic ret_fifos_nonempty_c;
    always_comb begin
      ret_fifos_nonempty_c = (ret_md_v_q != 2'b00);
      for (int unsigned ch = 0; ch < POD_WB_CHS; ch++) begin
        if (ret_wb_v_q[ch] != 2'b00) ret_fifos_nonempty_c = 1'b1;
      end
      for (int unsigned k = 0; k < POD_HALF_CLU; k++) begin
        if (ret_rr_v_q[k] != 2'b00) ret_fifos_nonempty_c = 1'b1;
      end
    end

    wire dnr_ring_inflight_c = (ring_ins0_v_q != '0) || (ring_ins1_v_q != '0) ||
                               ring_md_v_q || ret_fifos_nonempty_c;
    wire want_donor_fused_c  = fusion_active && fused_donor_exec_en_i &&
                               !dcls_in_lockstep_c && !dcls_latched_fault_c;

    // Keep donor link live across FS_FUSED_RUN AND FS_SPLIT_DRAIN until u_c0's
    // ROB drains (c0_inflight_busy == 0), then pulse mandatory #704 exit flush
    // on u_c1 and wait for !c1_donor_worker_busy_w before releasing drain!
    // Driven strictly from registered `dnr_st_q` to eliminate any combinational
    // path from `u_trimode_dcls` (`fusion_active`) into `u_c0`/`u_c1`.
    assign c0_donor_master_en_c  = (dnr_st_q == DNR_ACTIVE) || (dnr_st_q == DNR_WAIT_C0);
    assign c1_donor_worker_en_c  = (dnr_st_q != DNR_IDLE);
    assign c1_donor_exit_flush_c = (dnr_st_q == DNR_EXIT_FLUSH) && (dnr_flush_cnt_q >= 3'd2);
    assign donor_drain_busy_c    = !fusion_active && (dnr_st_q != DNR_IDLE);

    // Registered credit projection: exact upper bound on u_c1 IQ occupancy upon arrival
    for (genvar gk = 0; gk < POD_HALF_CLU; gk++) begin : g_dnr_credit
      wire [8:0] proj_occ_c = {1'b0, ring_iq_cnt_q[gk]} +
                              {7'd0, ring_sent_d1_q[gk]} +
                              {7'd0, ring_sent_q[gk]};
      wire       clu_ok_c   = (dnr_st_q == DNR_ACTIVE) &&
                              !ring_fbusy_q[gk] && (ring_purge_cd_q == 6'd0);
      assign c0_m_room0_c[gk] = clu_ok_c && ((proj_occ_c + 9'd1) <= 9'(POD_IQ_DEPTH));
      assign c0_m_room1_c[gk] = clu_ok_c && ((proj_occ_c + 9'd2) <= 9'(POD_IQ_DEPTH));
      // Wave 25.5 Fix 3: registered donor IQ projection -> u_c0 steering view
      assign c0_m_iq_cnt_c[gk*8 +: 8] = proj_occ_c[8] ? 8'hFF : proj_occ_c[7:0];

      assign c1_w_ins0_valid_c[gk] = ring_ins0_v_q[gk];
      assign c1_w_ins0_pay_c[gk*POD_INS_PAY_W +: POD_INS_PAY_W] = ring_ins0_pay_q[gk];
      assign c1_w_ins1_valid_c[gk] = ring_ins1_v_q[gk];
      assign c1_w_ins1_pay_c[gk*POD_INS_PAY_W +: POD_INS_PAY_W] = ring_ins1_pay_q[gk];
    end

    assign c0_m_md_ready_c    = (dnr_st_q == DNR_ACTIVE) &&
                                !ring_md_v_q && (ring_md_cd_q == 2'd0) &&
                                (ring_purge_cd_q == 6'd0) && ring_c1_md_rdy_q;
    assign c1_w_md_valid_c    = ring_md_v_q;
    assign c1_w_md_pay_c      = ring_md_pay_q;
    assign c1_w_wu_valid_c    = ring_wu_v_q;
    for (genvar gw = 0; gw < POD_WU_SLOTS; gw++) begin : g_dnr_wu_pack
      assign c1_w_wu_pay_c[gw*POD_WU_PAY_W +: POD_WU_PAY_W] = ring_wu_pay_q[gw];
    end
    assign c1_w_flush_c       = ring_flush_q || c1_donor_exit_flush_c;
    assign c1_w_pflush_v_c    = ring_pflush_v_q;
    assign c1_w_pflush_head_c = ring_pflush_head_q;
    assign c1_w_pflush_keep_c = ring_pflush_keep_q;

    // Return FIFO outputs (registered ready -> u_c1; flush/pflush-masked valid -> u_c0)
    for (genvar gch = 0; gch < POD_WB_CHS; gch++) begin : g_ret_wb_out
      wire h_c = ret_wb_head_q[gch];
      mosaic_uop_pkg::wb_event_t ev_norm_c;
      always_comb begin
        ev_norm_c         = ret_wb_ev_q[gch][h_c];
        ev_norm_c.id.hart = '0;
      end
      assign c1_w_wb_ready_c[gch] = !(ret_wb_v_q[gch][0] && ret_wb_v_q[gch][1]);
      assign c0_m_wb_valid_c[gch] = c0_donor_master_en_c && ret_wb_v_q[gch][h_c] &&
                                    !c0_m_flush_w &&
                                    !PodRobIsYounger(c0_m_pflush_v_w, ev_norm_c.id.rob_index,
                                                     c0_m_pflush_head_w, c0_m_pflush_keep_w);
      assign c0_m_wb_ev_c[gch*POD_WB_EV_W +: POD_WB_EV_W] = ev_norm_c;
    end

    for (genvar gr = 0; gr < POD_HALF_CLU; gr++) begin : g_ret_rr_out
      wire h_c = ret_rr_head_q[gr];
      wire [POD_IDX_W-1:0] ridx_c = ret_rr_pay_q[gr][h_c][POD_REDIR_PAY_W-1 -: POD_IDX_W];
      assign c1_w_redir_ready_c[gr] = !(ret_rr_v_q[gr][0] && ret_rr_v_q[gr][1]);
      assign c0_m_redir_valid_c[gr] = c0_donor_master_en_c && ret_rr_v_q[gr][h_c] &&
                                      !c0_m_flush_w &&
                                      !PodRobIsYounger(c0_m_pflush_v_w, ridx_c,
                                                       c0_m_pflush_head_w, c0_m_pflush_keep_w);
      assign c0_m_redir_pay_c[gr*POD_REDIR_PAY_W +: POD_REDIR_PAY_W] = ret_rr_pay_q[gr][h_c];
    end

    always_comb begin : comb_ret_md_out
      mosaic_uop_pkg::wb_event_t md_norm_v;
      md_norm_v               = ret_md_ev_q[ret_md_head_q];
      md_norm_v.id.hart       = '0;
      c1_w_md_wb_ready_c      = !(ret_md_v_q[0] && ret_md_v_q[1]);
      c0_ext_borrow_wb_valid_c = c0_donor_master_en_c && ret_md_v_q[ret_md_head_q] &&
                                 !c0_m_flush_w &&
                                 !PodRobIsYounger(c0_m_pflush_v_w, md_norm_v.id.rob_index,
                                                  c0_m_pflush_head_w, c0_m_pflush_keep_w);
      c0_ext_borrow_wb_ev_c   = md_norm_v;
    end

    // Resettable control/valid/FIFO/PMU registers
    always_ff @(posedge clk) begin : ff_dnr_ctrl
      logic [3:0] dnr_iss_inc_v, dnr_wb_inc_v;
      if (pod_rst_c || c0_rst_c || c1_rst_c) begin
        dnr_st_q           <= DNR_IDLE;
        dnr_flush_cnt_q    <= 3'd0;
        ring_ins0_v_q      <= '0;
        ring_ins1_v_q      <= '0;
        for (int unsigned k = 0; k < POD_HALF_CLU; k++) begin
          ring_sent_q[k]    <= 2'd0;
          ring_sent_d1_q[k] <= 2'd0;
          ring_iq_cnt_q[k]  <= 8'd0;
          ret_rr_v_q[k]     <= 2'b00;
        end
        ring_fbusy_q       <= '0;
        ring_purge_cd_q    <= 6'd0;
        ring_md_v_q        <= 1'b0;
        ring_md_cd_q       <= 2'd0;
        ring_c1_md_rdy_q   <= 1'b0;
        ring_wu_v_q        <= '0;
        ring_flush_q       <= 1'b0;
        ring_pflush_v_q    <= 1'b0;
        ring_pflush_head_q <= '0;
        ring_pflush_keep_q <= '0;
        for (int unsigned ch = 0; ch < POD_WB_CHS; ch++) begin
          ret_wb_v_q[ch] <= 2'b00;
        end
        ret_wb_head_q      <= '0;
        ret_rr_head_q      <= '0;
        ret_md_v_q         <= 2'b00;
        ret_md_head_q      <= 1'b0;
        c0_loc_iss_q       <= 32'd0;
        c0_loc_exe_q       <= 32'd0;
        c0_loc_wb_q        <= 32'd0;
        c1_dnr_iss_q       <= 32'd0;
        c1_dnr_exe_q       <= 32'd0;
        c1_dnr_wb_q        <= 32'd0;
      end else begin
        dnr_iss_inc_v = 4'd0;
        dnr_wb_inc_v  = 4'd0;

        // Session & mandatory #704 exit-flush state machine
        case (dnr_st_q)
          DNR_IDLE: begin
            dnr_flush_cnt_q <= 3'd0;
            if (want_donor_fused_c) dnr_st_q <= DNR_ACTIVE;
          end
          DNR_ACTIVE: begin
            if (!want_donor_fused_c) dnr_st_q <= DNR_WAIT_C0;
          end
          DNR_WAIT_C0: begin
            if (want_donor_fused_c) begin
              dnr_st_q <= DNR_ACTIVE;
            end else if (!c0_inflight_busy && !dnr_ring_inflight_c && !c1_donor_worker_busy_w) begin
              dnr_st_q        <= DNR_EXIT_FLUSH;
              dnr_flush_cnt_q <= 3'd3;
            end
          end
          DNR_EXIT_FLUSH: begin
            if (dnr_flush_cnt_q != 3'd0) begin
              dnr_flush_cnt_q <= dnr_flush_cnt_q - 3'd1;
            end else if (!c1_donor_worker_busy_w && (c1_w_flush_busy_w == '0)) begin
              dnr_st_q <= DNR_IDLE;
            end
          end
          default: dnr_st_q <= DNR_IDLE;
        endcase

        // Worker status sampling
        ring_fbusy_q     <= c1_w_flush_busy_w;
        ring_c1_md_rdy_q <= c1_w_md_ready_w;
        for (int unsigned k = 0; k < POD_HALF_CLU; k++) begin
          ring_iq_cnt_q[k]  <= c1_w_iq_cnt_w[k*8 +: 8];
          ring_sent_d1_q[k] <= ring_sent_q[k];
        end

        if (c0_m_flush_w || c1_donor_exit_flush_c) begin
          ring_purge_cd_q <= fe_fast_fetch_en_i ? 6'd2 : 6'(POD_IQ_DEPTH + 2);
        end else if (ring_purge_cd_q != 6'd0) begin
          ring_purge_cd_q <= ring_purge_cd_q - 6'd1;
        end

        // Forward ring valid/flush latching
        ring_flush_q       <= c0_donor_master_en_c && c0_m_flush_w;
        ring_pflush_v_q    <= c0_donor_master_en_c && !c0_m_flush_w && c0_m_pflush_v_w;
        ring_pflush_head_q <= c0_m_pflush_head_w;
        ring_pflush_keep_q <= c0_m_pflush_keep_w;
        ring_wu_v_q        <= (c0_donor_master_en_c && !c0_m_flush_w) ? c0_m_wu_valid_w : '0;

        for (int unsigned k = 0; k < POD_HALF_CLU; k++) begin
          logic v0_in_v, v1_in_v;
          logic [POD_IDX_W-1:0] idx0_v, idx1_v;
          idx0_v  = c0_m_ins0_pay_w[(k*POD_INS_PAY_W + POD_INS_PAY_W - 1) -: POD_IDX_W];
          idx1_v  = c0_m_ins1_pay_w[(k*POD_INS_PAY_W + POD_INS_PAY_W - 1) -: POD_IDX_W];
          v0_in_v = c0_donor_master_en_c && !c0_m_flush_w &&
                    c0_m_ins0_valid_w[k] && c0_m_room0_c[k] &&
                    !PodRobIsYounger(c0_m_pflush_v_w, idx0_v, c0_m_pflush_head_w, c0_m_pflush_keep_w);
          v1_in_v = c0_donor_master_en_c && !c0_m_flush_w &&
                    c0_m_ins1_valid_w[k] && c0_m_room1_c[k] &&
                    !PodRobIsYounger(c0_m_pflush_v_w, idx1_v, c0_m_pflush_head_w, c0_m_pflush_keep_w);
          ring_ins0_v_q[k] <= v0_in_v;
          ring_ins1_v_q[k] <= v1_in_v;
          ring_sent_q[k]   <= {1'b0, v0_in_v} + {1'b0, v1_in_v};
          dnr_iss_inc_v     = dnr_iss_inc_v + {3'd0, v0_in_v} + {3'd0, v1_in_v};
        end

        // Shared MulDiv forward ring valid
        if (!c0_donor_master_en_c || c0_m_flush_w) begin
          ring_md_v_q  <= 1'b0;
          ring_md_cd_q <= 2'd0;
        end else begin
          logic md_take_v;
          logic [POD_IDX_W-1:0] md_in_idx_v, md_q_idx_v;
          md_in_idx_v = c0_m_md_pay_w[POD_MD_PAY_W-1 -: POD_IDX_W];
          md_q_idx_v  = ring_md_pay_q[POD_MD_PAY_W-1 -: POD_IDX_W];
          md_take_v   = c0_m_md_valid_w && c0_m_md_ready_c &&
                        !PodRobIsYounger(c0_m_pflush_v_w, md_in_idx_v, c0_m_pflush_head_w, c0_m_pflush_keep_w);
          if (md_take_v) begin
            ring_md_v_q   <= 1'b1;
            ring_md_cd_q  <= 2'd2;
            dnr_iss_inc_v  = dnr_iss_inc_v + 4'd1;
          end else begin
            if (ring_md_v_q &&
                (c1_w_md_ready_w ||
                 PodRobIsYounger(c0_m_pflush_v_w, md_q_idx_v, c0_m_pflush_head_w, c0_m_pflush_keep_w))) begin
              ring_md_v_q <= 1'b0;
            end
            if (ring_md_cd_q != 2'd0) ring_md_cd_q <= ring_md_cd_q - 2'd1;
          end
        end

        // Return 2-slot WB FIFOs
        for (int unsigned ch = 0; ch < POD_WB_CHS; ch++) begin
          if (!c0_donor_master_en_c || c0_m_flush_w) begin
            ret_wb_v_q[ch]    <= 2'b00;
            ret_wb_head_q[ch] <= 1'b0;
          end else begin
            logic v0_v, v1_v, h_v, deq_v, enq_v;
            /* verilator lint_off UNUSEDSIGNAL */
            mosaic_uop_pkg::wb_event_t in_ev_v;
            /* verilator lint_on UNUSEDSIGNAL */
            v0_v    = ret_wb_v_q[ch][0];
            v1_v    = ret_wb_v_q[ch][1];
            h_v     = ret_wb_head_q[ch];
            in_ev_v = c1_w_wb_ev_w[ch*POD_WB_EV_W +: POD_WB_EV_W];
            if (v0_v && PodRobIsYounger(c0_m_pflush_v_w, ret_wb_ev_q[ch][0].id.rob_index,
                                        c0_m_pflush_head_w, c0_m_pflush_keep_w)) v0_v = 1'b0;
            if (v1_v && PodRobIsYounger(c0_m_pflush_v_w, ret_wb_ev_q[ch][1].id.rob_index,
                                        c0_m_pflush_head_w, c0_m_pflush_keep_w)) v1_v = 1'b0;
            deq_v = c0_m_wb_valid_c[ch] && c0_m_wb_ready_w[ch];
            if (deq_v) begin
              if (h_v == 1'b0) v0_v = 1'b0;
              else             v1_v = 1'b0;
              dnr_wb_inc_v = dnr_wb_inc_v + 4'd1;
            end
            if (!v0_v && v1_v)      h_v = 1'b1;
            else if (v0_v && !v1_v) h_v = 1'b0;
            else if (!v0_v && !v1_v) h_v = 1'b0;
            enq_v = c1_donor_worker_en_c && c1_w_wb_valid_w[ch] && c1_w_wb_ready_c[ch] &&
                    !ring_flush_q &&
                    !PodRobIsYounger(c0_m_pflush_v_w, in_ev_v.id.rob_index,
                                     c0_m_pflush_head_w, c0_m_pflush_keep_w);
            if (enq_v) begin
              if (!v0_v && !v1_v) begin
                v0_v = 1'b1;
                h_v  = 1'b0;
              end else if (v0_v && !v1_v) begin
                v1_v = 1'b1;
              end else if (!v0_v && v1_v) begin
                v0_v = 1'b1;
              end
            end
            ret_wb_v_q[ch]    <= {v1_v, v0_v};
            ret_wb_head_q[ch] <= h_v;
          end
        end

        // Return 2-slot Redirect FIFOs
        for (int unsigned k = 0; k < POD_HALF_CLU; k++) begin
          if (!c0_donor_master_en_c || c0_m_flush_w) begin
            ret_rr_v_q[k]    <= 2'b00;
            ret_rr_head_q[k] <= 1'b0;
          end else begin
            logic v0_v, v1_v, h_v, deq_v, enq_v;
            logic [POD_IDX_W-1:0] idx0_v, idx1_v, in_idx_v;
            v0_v     = ret_rr_v_q[k][0];
            v1_v     = ret_rr_v_q[k][1];
            h_v      = ret_rr_head_q[k];
            idx0_v   = ret_rr_pay_q[k][0][POD_REDIR_PAY_W-1 -: POD_IDX_W];
            idx1_v   = ret_rr_pay_q[k][1][POD_REDIR_PAY_W-1 -: POD_IDX_W];
            in_idx_v = c1_w_redir_pay_w[(k*POD_REDIR_PAY_W + POD_REDIR_PAY_W - 1) -: POD_IDX_W];
            if (v0_v && PodRobIsYounger(c0_m_pflush_v_w, idx0_v, c0_m_pflush_head_w, c0_m_pflush_keep_w)) v0_v = 1'b0;
            if (v1_v && PodRobIsYounger(c0_m_pflush_v_w, idx1_v, c0_m_pflush_head_w, c0_m_pflush_keep_w)) v1_v = 1'b0;
            deq_v = c0_m_redir_valid_c[k] && c0_m_redir_ack_w[k];
            if (deq_v) begin
              if (h_v == 1'b0) v0_v = 1'b0;
              else             v1_v = 1'b0;
            end
            if (!v0_v && v1_v)       h_v = 1'b1;
            else if (v0_v && !v1_v)  h_v = 1'b0;
            else if (!v0_v && !v1_v) h_v = 1'b0;
            enq_v = c1_donor_worker_en_c && c1_w_redir_valid_w[k] && c1_w_redir_ready_c[k] &&
                    !ring_flush_q &&
                    !PodRobIsYounger(c0_m_pflush_v_w, in_idx_v, c0_m_pflush_head_w, c0_m_pflush_keep_w);
            if (enq_v) begin
              if (!v0_v && !v1_v) begin
                v0_v = 1'b1;
                h_v  = 1'b0;
              end else if (v0_v && !v1_v) begin
                v1_v = 1'b1;
              end else if (!v0_v && v1_v) begin
                v0_v = 1'b1;
              end
            end
            ret_rr_v_q[k]    <= {v1_v, v0_v};
            ret_rr_head_q[k] <= h_v;
          end
        end

        // Return 2-slot Shared MulDiv WB FIFO -> u_c0.ext_borrow_wb_*
        if (!c0_donor_master_en_c || c0_m_flush_w) begin
          ret_md_v_q    <= 2'b00;
          ret_md_head_q <= 1'b0;
        end else begin
          logic v0_v, v1_v, h_v, deq_v, enq_v;
          v0_v = ret_md_v_q[0];
          v1_v = ret_md_v_q[1];
          h_v  = ret_md_head_q;
          if (v0_v && PodRobIsYounger(c0_m_pflush_v_w, ret_md_ev_q[0].id.rob_index,
                                      c0_m_pflush_head_w, c0_m_pflush_keep_w)) v0_v = 1'b0;
          if (v1_v && PodRobIsYounger(c0_m_pflush_v_w, ret_md_ev_q[1].id.rob_index,
                                      c0_m_pflush_head_w, c0_m_pflush_keep_w)) v1_v = 1'b0;
          deq_v = c0_ext_borrow_wb_valid_c && c0_ext_borrow_wb_ready_w;
          if (deq_v) begin
            if (h_v == 1'b0) v0_v = 1'b0;
            else             v1_v = 1'b0;
            dnr_wb_inc_v = dnr_wb_inc_v + 4'd1;
          end
          if (!v0_v && v1_v)       h_v = 1'b1;
          else if (v0_v && !v1_v)  h_v = 1'b0;
          else if (!v0_v && !v1_v) h_v = 1'b0;
          enq_v = c1_donor_worker_en_c && c1_w_md_wb_valid_w && c1_w_md_wb_ready_c &&
                  !ring_flush_q &&
                  !PodRobIsYounger(c0_m_pflush_v_w, c1_w_md_wb_ev_w.id.rob_index,
                                   c0_m_pflush_head_w, c0_m_pflush_keep_w);
          if (enq_v) begin
            if (!v0_v && !v1_v) begin
              v0_v = 1'b1;
              h_v  = 1'b0;
            end else if (v0_v && !v1_v) begin
              v1_v = 1'b1;
            end else if (!v0_v && v1_v) begin
              v0_v = 1'b1;
            end
          end
          ret_md_v_q    <= {v1_v, v0_v};
          ret_md_head_q <= h_v;
        end

        // Hardware PMU accumulation
        c0_loc_iss_q <= c0_loc_iss_q + {28'd0, c0_local_issue_inc_w};
        c0_loc_exe_q <= c0_loc_exe_q + {28'd0, c0_local_exec_inc_w};
        c0_loc_wb_q  <= c0_loc_wb_q  + {28'd0, c0_local_wb_inc_w};
        c1_dnr_iss_q <= c1_dnr_iss_q + {28'd0, dnr_iss_inc_v};
        if (c1_donor_worker_en_c) begin
          c1_dnr_exe_q <= c1_dnr_exe_q + {28'd0, c1_worker_exec_inc_w};
        end
        c1_dnr_wb_q  <= c1_dnr_wb_q  + {28'd0, dnr_wb_inc_v};
      end
    end

    // Clock-only unreset bulk payload storage ([RegisterHasNoReset] clean!)
    always_ff @(posedge clk) begin : ff_dnr_bulk_pay
      for (int unsigned k = 0; k < POD_HALF_CLU; k++) begin
        if (c0_donor_master_en_c && c0_m_ins0_valid_w[k] && c0_m_room0_c[k]) begin
          ring_ins0_pay_q[k] <= c0_m_ins0_pay_w[k*POD_INS_PAY_W +: POD_INS_PAY_W];
        end
        if (c0_donor_master_en_c && c0_m_ins1_valid_w[k] && c0_m_room1_c[k]) begin
          ring_ins1_pay_q[k] <= c0_m_ins1_pay_w[k*POD_INS_PAY_W +: POD_INS_PAY_W];
        end
      end
      if (c0_donor_master_en_c && c0_m_md_valid_w && c0_m_md_ready_c) begin
        ring_md_pay_q <= c0_m_md_pay_w;
      end
      for (int unsigned w = 0; w < POD_WU_SLOTS; w++) begin
        if (c0_donor_master_en_c && c0_m_wu_valid_w[w]) begin
          ring_wu_pay_q[w] <= c0_m_wu_pay_w[w*POD_WU_PAY_W +: POD_WU_PAY_W];
        end
      end

      for (int unsigned ch = 0; ch < POD_WB_CHS; ch++) begin
        logic v0_v, v1_v, h_v;
        mosaic_uop_pkg::wb_event_t in_ev_v;
        v0_v    = ret_wb_v_q[ch][0];
        v1_v    = ret_wb_v_q[ch][1];
        h_v     = ret_wb_head_q[ch];
        in_ev_v = c1_w_wb_ev_w[ch*POD_WB_EV_W +: POD_WB_EV_W];
        if (v0_v && PodRobIsYounger(c0_m_pflush_v_w, ret_wb_ev_q[ch][0].id.rob_index,
                                    c0_m_pflush_head_w, c0_m_pflush_keep_w)) v0_v = 1'b0;
        if (v1_v && PodRobIsYounger(c0_m_pflush_v_w, ret_wb_ev_q[ch][1].id.rob_index,
                                    c0_m_pflush_head_w, c0_m_pflush_keep_w)) v1_v = 1'b0;
        if (c0_m_wb_valid_c[ch] && c0_m_wb_ready_w[ch]) begin
          if (h_v == 1'b0) v0_v = 1'b0;
          else             v1_v = 1'b0;
        end
        if (c1_donor_worker_en_c && c1_w_wb_valid_w[ch] && c1_w_wb_ready_c[ch] && !ring_flush_q) begin
          if (!v0_v)      ret_wb_ev_q[ch][0] <= in_ev_v;
          else if (!v1_v) ret_wb_ev_q[ch][1] <= in_ev_v;
        end
      end

      for (int unsigned k = 0; k < POD_HALF_CLU; k++) begin
        logic v0_v, v1_v, h_v;
        logic [POD_IDX_W-1:0] idx0_v, idx1_v;
        v0_v   = ret_rr_v_q[k][0];
        v1_v   = ret_rr_v_q[k][1];
        h_v    = ret_rr_head_q[k];
        idx0_v = ret_rr_pay_q[k][0][POD_REDIR_PAY_W-1 -: POD_IDX_W];
        idx1_v = ret_rr_pay_q[k][1][POD_REDIR_PAY_W-1 -: POD_IDX_W];
        if (v0_v && PodRobIsYounger(c0_m_pflush_v_w, idx0_v, c0_m_pflush_head_w, c0_m_pflush_keep_w)) v0_v = 1'b0;
        if (v1_v && PodRobIsYounger(c0_m_pflush_v_w, idx1_v, c0_m_pflush_head_w, c0_m_pflush_keep_w)) v1_v = 1'b0;
        if (c0_m_redir_valid_c[k] && c0_m_redir_ack_w[k]) begin
          if (h_v == 1'b0) v0_v = 1'b0;
          else             v1_v = 1'b0;
        end
        if (c1_donor_worker_en_c && c1_w_redir_valid_w[k] && c1_w_redir_ready_c[k] && !ring_flush_q) begin
          if (!v0_v)      ret_rr_pay_q[k][0] <= c1_w_redir_pay_w[k*POD_REDIR_PAY_W +: POD_REDIR_PAY_W];
          else if (!v1_v) ret_rr_pay_q[k][1] <= c1_w_redir_pay_w[k*POD_REDIR_PAY_W +: POD_REDIR_PAY_W];
        end
      end

      begin
        logic v0_v, v1_v, h_v;
        v0_v = ret_md_v_q[0];
        v1_v = ret_md_v_q[1];
        h_v  = ret_md_head_q;
        if (v0_v && PodRobIsYounger(c0_m_pflush_v_w, ret_md_ev_q[0].id.rob_index,
                                    c0_m_pflush_head_w, c0_m_pflush_keep_w)) v0_v = 1'b0;
        if (v1_v && PodRobIsYounger(c0_m_pflush_v_w, ret_md_ev_q[1].id.rob_index,
                                    c0_m_pflush_head_w, c0_m_pflush_keep_w)) v1_v = 1'b0;
        if (c0_ext_borrow_wb_valid_c && c0_ext_borrow_wb_ready_w) begin
          if (h_v == 1'b0) v0_v = 1'b0;
          else             v1_v = 1'b0;
        end
        if (c1_donor_worker_en_c && c1_w_md_wb_valid_w && c1_w_md_wb_ready_c && !ring_flush_q) begin
          if (!v0_v)      ret_md_ev_q[0] <= c1_w_md_wb_ev_w;
          else if (!v1_v) ret_md_ev_q[1] <= c1_w_md_wb_ev_w;
        end
      end
    end

    assign o_c0_local_issue_cnt_o = c0_loc_iss_q;
    assign o_c0_local_exec_cnt_o  = c0_loc_exe_q;
    assign o_c0_local_wb_cnt_o    = c0_loc_wb_q;
    assign o_c1_donor_issue_cnt_o = c1_dnr_iss_q;
    assign o_c1_donor_exec_cnt_o  = c1_dnr_exe_q;
    assign o_c1_donor_wb_cnt_o    = c1_dnr_wb_q;
  end else begin : g_no_donor_ring
    assign donor_drain_busy_c       = 1'b0;
    assign c0_donor_master_en_c     = 1'b0;
    assign c1_donor_worker_en_c     = 1'b0;
    assign c1_donor_exit_flush_c    = 1'b0;
    assign c0_m_room0_c             = '0;
    assign c0_m_room1_c             = '0;
    assign c0_m_iq_cnt_c            = '0;
    assign c0_m_md_ready_c          = 1'b0;
    assign c0_m_wb_valid_c          = '0;
    assign c0_m_wb_ev_c             = '0;
    assign c0_m_redir_valid_c       = '0;
    assign c0_m_redir_pay_c         = '0;
    assign c0_ext_borrow_wb_valid_c = 1'b0;
    assign c0_ext_borrow_wb_ev_c    = '0;
    assign c1_w_ins0_valid_c        = '0;
    assign c1_w_ins0_pay_c          = '0;
    assign c1_w_ins1_valid_c        = '0;
    assign c1_w_ins1_pay_c          = '0;
    assign c1_w_md_valid_c          = 1'b0;
    assign c1_w_md_pay_c            = '0;
    assign c1_w_wu_valid_c          = '0;
    assign c1_w_wu_pay_c            = '0;
    assign c1_w_flush_c             = 1'b0;
    assign c1_w_pflush_v_c          = 1'b0;
    assign c1_w_pflush_head_c       = '0;
    assign c1_w_pflush_keep_c       = '0;
    assign c1_w_wb_ready_c          = '0;
    assign c1_w_redir_ready_c       = '0;
    assign c1_w_md_wb_ready_c       = 1'b0;
    assign o_c0_local_issue_cnt_o   = 32'd0;
    assign o_c0_local_exec_cnt_o    = 32'd0;
    assign o_c0_local_wb_cnt_o      = 32'd0;
    assign o_c1_donor_issue_cnt_o   = 32'd0;
    assign o_c1_donor_exec_cnt_o    = 32'd0;
    assign o_c1_donor_wb_cnt_o      = 32'd0;
    /* verilator lint_off UNUSEDSIGNAL */
    wire _unused_no_donor_w = &{1'b0, c1_donor_worker_busy_w, c0_m_ins0_valid_w,
                                c0_m_ins0_pay_w, c0_m_ins1_valid_w, c0_m_ins1_pay_w,
                                c0_m_md_valid_w, c0_m_md_pay_w, c0_m_wu_valid_w,
                                c0_m_wu_pay_w, c0_m_flush_w, c0_m_pflush_v_w,
                                c0_m_pflush_head_w, c0_m_pflush_keep_w,
                                c0_m_wb_ready_w, c0_m_redir_ack_w,
                                c0_ext_borrow_wb_ready_w, c1_w_iq_cnt_w,
                                c1_w_flush_busy_w, c1_w_md_ready_w,
                                c1_w_wb_valid_w, c1_w_wb_ev_w,
                                c1_w_redir_valid_w, c1_w_redir_pay_w,
                                c1_w_md_wb_valid_w, c1_w_md_wb_ev_w,
                                c0_local_issue_inc_w, c0_local_exec_inc_w,
                                c0_local_wb_inc_w, c1_worker_exec_inc_w};
    /* verilator lint_on UNUSEDSIGNAL */
  end

  /* verilator lint_off UNUSEDPARAM */
  /* verilator lint_off UNUSEDSIGNAL */
  wire _unused_tlb_params_c = &{1'b0, (CORE_TLB_SETS != 0), (CORE_TLB_WAYS != 0),
                                pod_l0_en_i};
  /* verilator lint_on UNUSEDSIGNAL */
  /* verilator lint_on UNUSEDPARAM */

  // =========================================================================
  // Wave 27 (P0-POD-PACK-01): Mode-Aware Per-Hart Chimera Pack-Load Authority
  // =========================================================================
  //   - SPLIT settled: C0 and C1 load & execute independent Chimera packs.
  //   - FUSED / LOCKSTEP settled: C0 is single-point authority; C1 cfg/xcmd
  //     writes are cleanly gated (u_c1 untouched) and rejected in 1 cycle with
  //     FAULT_CTRL_LOCKED (8'd18) so host callers never hang.
  //   - Mode transition (`pod_chimera_trans_hold_c`): both C0 and C1 backpressure
  //     (`ready_o = 0`, core valid masked) while u_c0/u_c1 drain uncommitted
  //     guest uops, macros, elastic feed queue, and any QUIESCING barrier.
  logic        c0_core_cfg_ready_w,  c0_core_cfg_reject_w;
  logic        c0_core_xcmd_ready_w, c0_core_xcmd_ok_w, c0_core_xcmd_reject_w;
  logic [7:0]  c0_core_xcmd_fault_code_w;
  logic [2:0]  c0_core_pack_state_w;
  logic [31:0] c0_core_pack_hash_w;

  logic        c1_core_cfg_ready_w,  c1_core_cfg_reject_w;
  logic        c1_core_xcmd_ready_w, c1_core_xcmd_ok_w, c1_core_xcmd_reject_w;
  logic [7:0]  c1_core_xcmd_fault_code_w;
  logic [2:0]  c1_core_pack_state_w;
  logic [31:0] c1_core_pack_hash_w;

  logic        c0_core_cfg_valid_c,  c0_core_xcmd_valid_c;
  logic        c1_core_cfg_valid_c,  c1_core_xcmd_valid_c;

  if (ENABLE_CHIMERA_VM_FETCH) begin : g_pod_chimera_ctrl
    localparam logic [6:0] DCLS_FS_FUSED_RUN_C = 7'b0011_110;
    wire pod_dcls_trans_c         = ENABLE_TRIMODE_DCLS &&
                                    (dcls_fsm_state_code_w != DCLS_FS_INDEPENDENT) &&
                                    (dcls_fsm_state_code_w != DCLS_FS_FUSED_RUN_C) &&
                                    (dcls_fsm_state_code_w != DCLS_FS_LOCKSTEP_RUN) &&
                                    (dcls_fsm_state_code_w != DCLS_FS_SAFE_FAULT);
    wire pod_chimera_trans_hold_c = fusion_trans_hold || pod_dcls_trans_c || tf_busy_c;
    wire pod_c1_chimera_gated_c   = fusion_active || c1_donor_worker_en_c || dcls_in_lockstep_c;

    logic c1_gated_cfg_rej_q;
    logic c1_gated_xcmd_rej_q;

    always_ff @(posedge clk) begin : ff_pod_c1_chimera_gate_rej
      if (pod_rst_c) begin
        c1_gated_cfg_rej_q  <= 1'b0;
        c1_gated_xcmd_rej_q <= 1'b0;
      end else begin
        c1_gated_cfg_rej_q  <= !pod_chimera_trans_hold_c && pod_c1_chimera_gated_c &&
                               c1_chimera_cfg_valid_i;
        c1_gated_xcmd_rej_q <= !pod_chimera_trans_hold_c && pod_c1_chimera_gated_c &&
                               c1_chimera_xcmd_valid_i;
      end
    end

    assign c0_core_cfg_valid_c          = !pod_chimera_trans_hold_c && c0_chimera_cfg_valid_i;
    assign c0_core_xcmd_valid_c         = !pod_chimera_trans_hold_c && c0_chimera_xcmd_valid_i;
    assign c0_chimera_cfg_ready_o       = !pod_chimera_trans_hold_c && c0_core_cfg_ready_w;
    assign c0_chimera_cfg_reject_o      = c0_core_cfg_reject_w;
    assign c0_chimera_xcmd_ready_o      = !pod_chimera_trans_hold_c && c0_core_xcmd_ready_w;
    assign c0_chimera_xcmd_ok_o         = c0_core_xcmd_ok_w;
    assign c0_chimera_xcmd_reject_o     = c0_core_xcmd_reject_w;
    assign c0_chimera_xcmd_fault_code_o = c0_core_xcmd_fault_code_w;
    assign c0_chimera_pack_state_o      = c0_core_pack_state_w;
    assign c0_chimera_pack_hash_o       = c0_core_pack_hash_w;

    assign c1_core_cfg_valid_c          = !pod_chimera_trans_hold_c && !pod_c1_chimera_gated_c &&
                                          c1_chimera_cfg_valid_i;
    assign c1_core_xcmd_valid_c         = !pod_chimera_trans_hold_c && !pod_c1_chimera_gated_c &&
                                          c1_chimera_xcmd_valid_i;
    assign c1_chimera_cfg_ready_o       = !pod_chimera_trans_hold_c &&
                                          (pod_c1_chimera_gated_c ? 1'b1 : c1_core_cfg_ready_w);
    assign c1_chimera_cfg_reject_o      = c1_gated_cfg_rej_q || c1_core_cfg_reject_w;
    assign c1_chimera_xcmd_ready_o      = !pod_chimera_trans_hold_c &&
                                          (pod_c1_chimera_gated_c ? 1'b1 : c1_core_xcmd_ready_w);
    assign c1_chimera_xcmd_ok_o         = !c1_gated_xcmd_rej_q && c1_core_xcmd_ok_w;
    assign c1_chimera_xcmd_reject_o     = c1_gated_xcmd_rej_q || c1_core_xcmd_reject_w;
    assign c1_chimera_xcmd_fault_code_o = c1_gated_xcmd_rej_q ? 8'd18 : c1_core_xcmd_fault_code_w;
    assign c1_chimera_pack_state_o      = c1_core_pack_state_w;
    assign c1_chimera_pack_hash_o       = c1_core_pack_hash_w;
  end else begin : g_no_pod_chimera_ctrl
    assign c0_core_cfg_valid_c          = 1'b0;
    assign c0_core_xcmd_valid_c         = 1'b0;
    assign c0_chimera_cfg_ready_o       = 1'b0;
    assign c0_chimera_cfg_reject_o      = 1'b0;
    assign c0_chimera_xcmd_ready_o      = 1'b0;
    assign c0_chimera_xcmd_ok_o         = 1'b0;
    assign c0_chimera_xcmd_reject_o     = 1'b0;
    assign c0_chimera_xcmd_fault_code_o = 8'd0;
    assign c0_chimera_pack_state_o      = 3'd0;
    assign c0_chimera_pack_hash_o       = 32'd0;

    assign c1_core_cfg_valid_c          = 1'b0;
    assign c1_core_xcmd_valid_c         = 1'b0;
    assign c1_chimera_cfg_ready_o       = 1'b0;
    assign c1_chimera_cfg_reject_o      = 1'b0;
    assign c1_chimera_xcmd_ready_o      = 1'b0;
    assign c1_chimera_xcmd_ok_o         = 1'b0;
    assign c1_chimera_xcmd_reject_o     = 1'b0;
    assign c1_chimera_xcmd_fault_code_o = 8'd0;
    assign c1_chimera_pack_state_o      = 3'd0;
    assign c1_chimera_pack_hash_o       = 32'd0;

    /* verilator lint_off UNUSEDSIGNAL */
    wire _unused_pod_chimera_off_c = &{1'b0,
      c0_chimera_cfg_valid_i, c0_chimera_cfg_op_i, c0_chimera_cfg_idx_i,
      c0_chimera_cfg_subword_i, c0_chimera_cfg_data_i,
      c0_chimera_xcmd_valid_i, c0_chimera_xcmd_op_i, c0_chimera_xcmd_arg_i,
      c1_chimera_cfg_valid_i, c1_chimera_cfg_op_i, c1_chimera_cfg_idx_i,
      c1_chimera_cfg_subword_i, c1_chimera_cfg_data_i,
      c1_chimera_xcmd_valid_i, c1_chimera_xcmd_op_i, c1_chimera_xcmd_arg_i,
      c0_core_cfg_ready_w, c0_core_cfg_reject_w,
      c0_core_xcmd_ready_w, c0_core_xcmd_ok_w, c0_core_xcmd_reject_w,
      c0_core_xcmd_fault_code_w, c0_core_pack_state_w, c0_core_pack_hash_w,
      c1_core_cfg_ready_w, c1_core_cfg_reject_w,
      c1_core_xcmd_ready_w, c1_core_xcmd_ok_w, c1_core_xcmd_reject_w,
      c1_core_xcmd_fault_code_w, c1_core_pack_state_w, c1_core_pack_hash_w};
    /* verilator lint_on UNUSEDSIGNAL */
  end

  mosaic_core #(
      .HART_ID                 (FUS_HART0_PARAM),
      .RESET_PC                (CORE0_RESET_PC),
      .VEC_ENABLE              (VEC_ENABLE),
      .BR_CKPTS                (BR_CKPTS),
      .VEC_COMPACT_PIPE128     (VEC_COMPACT_PIPE128),
      .GENERATE_UNCONV         (GENERATE_UNCONV),
      .PMM_PMLEN16_EN          (PMM_PMLEN16_EN),
      .ENABLE_PG16K            (ENABLE_PG16K),
      .CORE_FE_LBUF_LINES      (CORE_FE_LBUF_LINES),
      .CORE_LB_DEPTH           (CORE_LB_DEPTH),
      .CORE_BPU_UPD_N          (CORE_BPU_UPD_N),
      .CORE_FE_PF_N            (CORE_FE_PF_N),
      .L1_REG_DOUT_EN          (L1_REG_DOUT_EN),
      .ICG_EN                  (ICG_EN),
      .ENABLE_LLB              (ENABLE_LLB),
      .ENABLE_W22_CSRS         (ENABLE_W22_CSRS),
      .ENABLE_AUX6_RENAME      (ENABLE_AUX6_RENAME),
      .ENABLE_CHIMERA_VM_FETCH (ENABLE_CHIMERA_VM_FETCH),
      .SYNC_PRED_SRAM          (SYNC_PRED_SRAM),
      .ENABLE_TILE_L0          (ENABLE_CORE_TILE_L0),
      .USE_ICS55_HARD_SRAM     (USE_ICS55_HARD_SRAM),
      .OMNI_EN                 (OMNI_EN),
      .COLD_SHADOW_BANK_EN     (COLD_SHADOW_BANK_EN),
      .CHIMERA_NANO_EN         (CHIMERA_NANO_EN),
      .CORE_TLB_SETS           (CORE_TLB_SETS),
      .CORE_TLB_WAYS           (CORE_TLB_WAYS),
      .ENABLE_TMA_PMU          (ENABLE_TMA_PMU)
`ifdef MOSAIC_CORE_HAS_POD_DONOR
      ,
      .POD_DONOR_CAPABLE       (TRUE_POD_EN && TRUE_DONOR_POD_EN),
      .POD_STEER_MODE          (POD_STEER_MODE),
      .POD_STEER_BIAS          (POD_STEER_BIAS)
`endif
  ) u_c0 (
      .clk                  (clk),
      .rst                  (c0_rst_c),
      .fab_dyn_i            (fab_dyn_i),
      .fab_sched_mode_i     (2'b00),
      .cache_en_i           (cache_en_i),
      .loc_llb_en_i         (1'b0),
      .loc_pf_en_i          (1'b0),
      .loc_pf_conf_thresh_i (2'b0),
      .loc_snoop_all_i      (c0_snoop_coll_c),
      .lane_quota_req_i     (1'b0),
      .lane_quota_val_i     (5'd0),
      .vec_coalesce_dis_i   (1'b0),
      .imem_req_valid       (c0_core_imem_req_valid),
      .imem_req             (c0_imem_req_s),
      .imem_req_ready       (c0_imem_req_ready_to_core_c),
      .imem_req_id          (c0_core_imem_req_id),
      .imem_req_epoch       (c0_core_imem_req_epoch),
      .imem_rsp_valid       (c0_imem_rsp_valid_to_core_c),
      .imem_rsp_ready       (c0_core_imem_rsp_ready),
      .imem_rsp             (c0_imem_rsp_s),
      .imem_rsp_id          (c0_imem_rsp_id_i),
      .imem_rsp_epoch       (c0_imem_rsp_epoch_i),
      .imem_rsp_len         (c0_imem_rsp_len_i),
      .dmem_req_valid       (c0_core_dmem_req_valid),
      .dmem_req_dirty_wb    (c0_core_dmem_req_dirty_wb),
      .dmem_req             (c0_dmem_req_s),
      .dmem_req_ready       (c0_core_dmem_req_ready),
      .dmem_rsp_valid       (c0_core_dmem_rsp_valid),
      .dmem_rsp_ready       (c0_core_dmem_rsp_ready),
      .dmem_rsp             (c0_dmem_rsp_s),
      .ext_write_valid      (c0_ext_wr_valid_c),
      .ext_write_addr       (c0_ext_wr_addr_c),
      .ext_write_bytes      (c0_ext_wr_bytes_c),
      .ext_write_line_i     (1'b1),
      .o_mem_res_valid      (o_c0_mem_res_valid_o),
      .o_mem_res_granule    (),
      .o_mem_lr_ctr         (),
      .o_mem_sc_ok_ctr      (),
      .o_mem_sc_fail_ctr    (),
      .o_mem_res_ext_inval_ctr(),
      .o_mem_dmem_kind      (),
      .o_mem_req_owner      (),
      .o_loc_llb_hit        (),
      .o_loc_llb_miss       (),
      .o_loc_llb_bypass     (),
      .o_loc_llb_fill       (),
      .o_loc_llb_fill_refused(),
      .o_loc_llb_inv        (),
      .o_loc_mem_line       (),
      .o_loc_pf_issued      (),
      .o_loc_pf_useful      (),
      .o_loc_pf_useless     (),
      .o_loc_pf_late        (),
      .o_loc_pf_cancelled   (),
      .o_loc_pf_admitted    (),
      .o_loc_pf_fill        (),
      .o_loc_pf_fill_refused(),
      .o_loc_pf_mem         (),
      .ev_valid             (c0_ev_valid),
      .ev_trap              (c0_ev_trap),
      .ev_seq               (),
      .ev_pc                (c0_ev_pc),
      .ev_len               (),
      .ev_insn              (),
      .ev_id                (),
      .ev_reg_we            (c0_ev_reg_we_w),
      .ev_rd                (c0_ev_rd),
      .ev_value             (c0_ev_value),
      .ev_store             (c0_ev_store_w),
      .ev_store_addr        (c0_ev_store_addr_w),
      .ev_store_data        (c0_ev_store_data_w),
      .ev_store_size        (),
      .ev_csr_we            (c0_ev_csr_we_w),
      .ev_csr_addr          (c0_ev_csr_addr_w),
      .ev_csr_value         (c0_ev_csr_value_w),
      .ev_trap_cause        (c0_ev_trap_cause),
      .ev_trap_tval         (),
      .o_mem_lq_alloc       (),
      .o_mem_lq_issue       (),
      .o_mem_lq_done        (),
      .o_mem_lq_blocked     (),
      .o_mem_lq_fwd_bytes   (),
      .o_mem_lq_mem_bytes   (),
      .o_mem_lq_fault       (),
      .o_mem_lq_query_mismatch(),
      .o_mem_lq_occupied    (),
      .o_mem_sq_alloc       (),
      .o_mem_sq_commit      (),
      .o_mem_sq_commit_stale(),
      .o_mem_sq_drain       (),
      .o_mem_sq_squash      (),
      .o_mem_sq_spared      (),
      .o_mem_sq_occupied    (),
      .o_mem_sq_auth        (),
      .o_mem_sq_fault       (),
      .o_mem_lsu_txn        (),
      .o_mem_lsu_misaligned (),
      .o_mem_lsu_access_fault(),
      .o_mem_lsu_busy       (),
      .o_mem_ins_stall      (),
      .o_mem_squash_valid   (),
      .o_mem_dev_txn        (),
      .o_mem_ram_txn        (),
      .o_mem_dev_wait       (),
      .o_mem_dev_hold       (),
      .o_mem_dmem_dev       (),
      .o_mem_dmem_id        (),
      .o_dbg_mmio           (),
      .o_dbg_alloc_lane_ctr (),
      .o_dbg_group_ctr      (),
      .o_dbg_insert_group_ctr (),
      .o_dbg_barrier_ctr    (),
      .o_dbg_disp_occ_sum   (),
      .o_dbg_fetch_req_ctr  (),
      .o_dbg_fetch_rsp_ctr  (),
      .o_dbg_iq_occ_sum     (),
      .o_dbg_iqueue_occ_sum (),
      .o_dbg_prefix_eligible_ctr (),
      .o_dbg_group_offer_ctr (),
      .o_dbg_recover_ctr    (),
      .o_commit_ctr         (c0_core_commit_ctr),
      .o_illegal_ctr        (),
      .o_redirect_ctr       (),
      .o_recovering_ctr     (),
      .o_cycle_ctr          (),
      .o_c_count            (),
      .o_c_grant_valid      (),
      .o_c_grant_uop        (),
      .o_c_alu_ctr          (),
      .o_c_branch_ctr       (),
      .o_muldiv_ctr         (),
      .o_wb_pub_valid       (),
      .o_wb_pub_index       (),
      .o_wb_pub_gen         (),
      .o_wb_pub_value       (),
      .o_wb_wr_ctr          (),
      .o_wb_wake_ctr        (),
      .o_wb_stale_ctr       (),
      .o_wb_dup_ctr         (),
      .o_wb_collision_ctr   (),
      .o_wb_drop_ctr        (),
      .o_free_count         (),
      .o_squash_not_committed_ctr(),
      .o_squash_underflow_ctr(),
      .o_journal_overflow_ctr(),
      .o_rob_occupied       (o_c0_rob_occupied_o),
      .o_rob_free           (),
      .o_desc_live          (),
      .o_rename_boundary    (),
      .o_redir_act_ctr      (),
      .o_redir_wait_ctr     (),
      .o_redir_dead_ctr     (),
      .o_redirect_valid     (),
      .o_redirect_pc        (),
      .o_fetch_pc           (),
      .o_squash_acc_ctr     (),
      .o_ckpt_ctr           (),
      .o_dbg_redir_bundle   (),
      .o_dbg_fetch_state    (),
      .irq_soft_i           (dcls_s0_irq_vec_w[0]),
      .irq_timer_i          (dcls_s0_irq_vec_w[1]),
      .irq_ext_i            (dcls_s0_irq_vec_w[2]),
      .irq_seip_i           (dcls_s0_irq_vec_w[3]),
      .mtime_i              (dcls_s0_mtime_w),
      .o_csr_mstatus        (),
      .o_csr_mtvec          (),
      .o_csr_mepc           (),
      .o_csr_mcause         (),
      .o_csr_mtval          (),
      .o_csr_mscratch       (),
      .o_csr_mie            (),
      .o_csr_mip            (),
      .o_csr_fcsr           (),
      .o_csr_fflags         (),
      .o_csr_frm            (),
      .o_fp_issue_ctr       (),
      .o_fp_commit_ctr      (),
      .o_fp_flags_ctr       (),
      .o_fp_merge_ctr       (),
      .o_vec_vtype          (),
      .o_vec_vl             (),
      .o_vec_vstart         (),
      .o_vec_vcsr           (),
      .o_vec_vlenb          (),
      .o_vec_vlmax          (),
      .o_vec_vill           (),
      .o_vec_macro_ctr      (),
      .o_vec_elem_ctr       (),
      .o_vec_trap_ctr       (),
      .o_vec_retire_ctr     (),
      .o_vec_fault_ctr      (),
      .o_vec_lsu_req_ctr    (),
      .o_vec_chain_accept_ctr(),
      .o_vec_chain_refuse_ctr(),
      .o_vec_desc_alloc_ctr (),
      .o_vec_desc_release_ctr(),
      .o_vec_alu_elems      (),
      .o_vec_alu_src_rd_ctr (),
      .o_vec_alu_acc        (),
      .o_vec_vrf_rd_ctr     (),
      .o_vec_vrf_wr_ctr     (),
      .o_vec_vrf_bad_ctr    (),
      .o_vec_vrf_rows       (),
      .o_vec_vrf_banks      (),
      .o_vec_dbg0           (),
      .o_vec_dbg1           (),
      .o_vec_dbg2           (),
      .o_lane_quota         (),
      .o_lane_req_quota     (),
      .o_lane_gen           (),
      .o_lane_busy          (),
      .o_lane_stop_admit    (),
      .o_lane_macro_live    (),
      .o_lane_publish_ctr   (),
      .o_lane_ack_req_ctr   (),
      .o_lane_ack_ctr       (),
      .o_lane_req_mid_macro_ctr(),
      .o_lane_pub_mid_macro_ctr(),
      .o_lane_abort_ctr     (),
      .o_lane_elem_ctr      (),
      .o_vec_lsu_merge_ctr  (),
      .o_lane_quota_max     (),
      .o_lane_quota_reset   (),
      .o_geom_prf_banks     (),
      .o_geom_cache_line_bytes(),
      .o_geom_cache_sets    (),
      .o_geom_cache_ways    (),
      .o_csr_wr_ctr         (),
      .o_csr_illegal_wr_ctr (),
      .o_csr_trap_ctr       (),
      .o_csr_mret_ctr       (),
      .o_trap_valid         (c0_trap_valid),
      .o_trap_is_irq        (),
      .o_trap_cause         (c0_trap_cause_w),
      .o_trap_tval          (),
      .o_trap_epc           (),
      .o_trap_target        (),
      .o_mret_valid         (),
      .o_mret_target        (),
      .o_priv               (),
      .o_medeleg            (),
      .o_mideleg            (),
      .o_sret_valid         (),
      .o_sret_target        (),
      .o_sstatus            (),
      .o_stvec              (),
      .o_sepc               (),
      .o_scause             (),
      .o_stval              (),
      .o_sscratch           (),
      .o_satp               (),
      .o_v                  (),
      .o_vsatp              (),
      .o_hgatp              (),
      .o_hstatus            (),
      .o_vsstatus           (),
      .o_vstvec             (),
      .o_vsepc              (),
      .o_hedeleg            (),
      .o_hideleg            (),
      .o_htval              (),
      .o_csr_sret_ctr       (),
      .o_csr_trap_s_ctr     (),
      .o_csr_priv_illegal_ctr(),
      .o_csr_priv_change_ctr(),
      .o_pmp_query_ctr      (),
      .o_pmp_deny_ctr       (),
      .o_pmp_fetch_deny_ctr (),
      .o_pmp_locked_ctr     (),
      .o_pmp_store_deny_ctr (),
      .o_pmp_data_matched   (),
      .o_pmp_data_locked    (),
      .o_pmp_fetch_matched  (),
      .o_pmp_fetch_locked   (),
      .o_csr_pmp_sel        (),
      .o_pmp_cfg            (),
      .o_pmp_addr           (),
      .o_irq_valid          (),
      .o_irq_cause          (),
      .o_irq_ctr            (),
      .o_wfi_halt           (o_c0_wfi_halt_o),
      .o_spurious_wake_ctr  (),
      .o_halt_cycles        (),
      .o_sys_exec_ctr       (),
      .o_exc_capture_ctr    (),
      .o_exc_gen_mismatch_ctr(),
      .o_trap_irq_ctr       (),
      .o_sys_redirect_ctr   (),
      .o_tlb_hit_ctr        (),
      .o_tlb_miss_ctr       (),
      .o_tlb_install_ctr    (),
      .o_tlb_walk_ctr       (),
      .o_tlb_stale_ctr      (),
      .o_tlb_sfence_ctr     (),
      .o_tlb_satp_flush_ctr (),
      .o_tlb_gen            (),
      .o_itlb_sfence_ctr    (),
      .o_itlb_hit_ctr       (),
      .o_itlb_install_ctr   (),
      .o_dbg_deliver_valid  (),
      .o_dbg_deliver_pc     (),
      .o_dbg_deliver_bits   (),
      .o_dbg_head_valid     (),
      .o_dbg_head_complete  (),
      .o_dbg_head_index     (),
      .o_dbg_head_pc        (),
      .o_dbg_desc_rd        (),
      .o_dbg_alloc_ctr      (),
      .o_dbg_ins_ctr        (),
      .o_dbg_spec_map       (),
      .o_dbg_gen_valid      (),
      .o_dbg_wb_done        (),
      .o_fab_unit_issues    (),
      .o_fab_reason_ctr     (),
      .o_fab_grant_ctr      (),
      .o_fab_stall_ctr      (),
      .o_fab_reject_ctr     (),
      .o_fab_units          (),
      .o_fab_classes        (),
      .o_fab_age_w          (),
      .o_fab_occ_w          (),
      .o_fab_unit_w         (),
      .o_fab_alloc_bank     (),
      .o_fab_bp_captured_ctr(),
      .o_fab_bp_hit_ctr     (),
      .o_fab_bp_unauth_ctr  (),
      .o_fab_bp_flush_ctr   (),
      .o_fab_reconfig_ctr   (),
      .o_pmu_uop_insert_ctr     (),
      .o_pmu_uop_issue_ctr      (),
      .o_pmu_uop_kill_ctr       (),
      .o_pmu_dcache_txn_ctr     (),
      .o_pmu_dcache_hit_ctr     (),
      .o_pmu_dcache_miss_ctr    (),
      .o_pmu_dcache_refill_ctr  (),
      .o_pmu_dcache_wb_ctr      (),
      .o_pmu_icache_miss_ctr    (),
      .unconv_lt_en_i           (1'b0),
      .unconv_mpp_en_i          (unconv_mpp_en_i),
      .unconv_shadow_en_i       (1'b0),
      .unconv_vrep_en_i         (1'b0),
      .unconv_bctrl_en_i        (1'b0),
      .unconv_spec_off_i        (!unconv_mpp_en_i),
      .fe_bpu_en_i              (fe_bpu_en_i),
      .fe_fast_fetch_en_i       (fe_fast_fetch_en_i),
      .o_fe_br_total_ctr        (),
      .o_fe_br_mispred_ctr      (),
      .o_fe_fbuf_hit_ctr        (),
      .o_fe_fbuf_miss_ctr       (),
      .o_fe_dual_push_ctr       (),
      .o_fe_empty_cyc_ctr       (),
      .o_unconv_lt_l_cnt        (),
      .o_unconv_lt_t_cnt        (),
      .o_unconv_rc_hit_cnt      (),
      .o_unconv_rc_miss_cnt     (),
      .o_unconv_fusion_pkt_cnt  (),
      .o_unconv_mpp_issued_cnt  (),
      .o_unconv_mpp_drop_cnt    (),
      .o_unconv_tok_val_hit_cnt (),
      .o_unconv_tok_fallback_cnt(),
      .o_unconv_l0_hit_cnt      (c0_core_l0_hit_cnt),
      .o_unconv_l0_inv_cnt      (c0_core_l0_inv_cnt),
      .o_unconv_shadow_pf_cnt   (),
      .o_unconv_vrep_comp_cnt   (),
      .o_unconv_bctrl_mode      (),
      .ext_admit_hold_i         (c0_admit_hold),
      .ext_borrow_wb_valid_i    (c0_ext_borrow_wb_valid_c),
      .ext_borrow_wb_ev_i       (c0_ext_borrow_wb_ev_c),
      .ext_borrow_wb_ready_o    (c0_ext_borrow_wb_ready_w),
      .o_inflight_busy          (c0_inflight_busy),
      .o_arch_pc                (c0_arch_pc),
      .o_arch_asid              (c0_arch_asid),
      .o_coh_wr_valid           (c0_coh_wr_valid),
      .o_coh_wr_addr            (c0_coh_wr_addr),
      .o_coh_wr_bytes           (c0_coh_wr_bytes),
      .o_coh_wr_all             (c0_coh_wr_all),
      .o_coh_snoop_busy         (c0_coh_snoop_busy),
      .fe_policy_ovr_en_i       (1'b0),
      .fe_policy_i              (32'h0001_FFFF),
      .o_fe_policy_eff_o        (),
      .o_fe_fus_ext_ctr         (),
      .o_fe_lb_multibr_hit_ctr  (),
      .chimera_inj_ready_o      (),
      .chimera_cfg_valid_i      (c0_core_cfg_valid_c),
      .chimera_cfg_op_i         (c0_chimera_cfg_op_i),
      .chimera_cfg_idx_i        (c0_chimera_cfg_idx_i),
      .chimera_cfg_subword_i    (c0_chimera_cfg_subword_i),
      .chimera_cfg_data_i       (c0_chimera_cfg_data_i),
      .chimera_cfg_ready_o      (c0_core_cfg_ready_w),
      .chimera_cfg_reject_o     (c0_core_cfg_reject_w),
      .chimera_xcmd_valid_i     (c0_core_xcmd_valid_c),
      .chimera_xcmd_op_i        (c0_chimera_xcmd_op_i),
      .chimera_xcmd_arg_i       (c0_chimera_xcmd_arg_i),
      .chimera_xcmd_ready_o     (c0_core_xcmd_ready_w),
      .chimera_xcmd_ok_o        (c0_core_xcmd_ok_w),
      .chimera_xcmd_reject_o    (c0_core_xcmd_reject_w),
      .chimera_xcmd_fault_code_o(c0_core_xcmd_fault_code_w),
      .chimera_pack_state_o     (c0_core_pack_state_w),
      .chimera_pack_hash_o      (c0_core_pack_hash_w)
`ifdef MOSAIC_CORE_HAS_POD_DONOR
      ,
      .pod_donor_master_en_i    (c0_donor_master_en_c),
      .pod_donor_worker_en_i    (1'b0),
      .pod_donor_exit_flush_i   (1'b0),
      .pod_donor_worker_busy_o  (),
      .pod_donor_m_ins0_valid_o (c0_m_ins0_valid_w),
      .pod_donor_m_ins0_pay_o   (c0_m_ins0_pay_w),
      .pod_donor_m_room0_i      (c0_m_room0_c),
      .pod_donor_m_ins1_valid_o (c0_m_ins1_valid_w),
      .pod_donor_m_ins1_pay_o   (c0_m_ins1_pay_w),
      .pod_donor_m_room1_i      (c0_m_room1_c),
      .pod_donor_m_iq_cnt_i     (c0_m_iq_cnt_c),
      .pod_donor_m_md_valid_o   (c0_m_md_valid_w),
      .pod_donor_m_md_pay_o     (c0_m_md_pay_w),
      .pod_donor_m_md_ready_i   (c0_m_md_ready_c),
      .pod_donor_m_wu_valid_o   (c0_m_wu_valid_w),
      .pod_donor_m_wu_pay_o     (c0_m_wu_pay_w),
      .pod_donor_m_flush_o      (c0_m_flush_w),
      .pod_donor_m_pflush_v_o   (c0_m_pflush_v_w),
      .pod_donor_m_pflush_head_o(c0_m_pflush_head_w),
      .pod_donor_m_pflush_keep_o(c0_m_pflush_keep_w),
      .pod_donor_m_wb_valid_i   (c0_m_wb_valid_c),
      .pod_donor_m_wb_ev_i      (c0_m_wb_ev_c),
      .pod_donor_m_wb_ready_o   (c0_m_wb_ready_w),
      .pod_donor_m_redir_valid_i(c0_m_redir_valid_c),
      .pod_donor_m_redir_pay_i  (c0_m_redir_pay_c),
      .pod_donor_m_redir_ack_o  (c0_m_redir_ack_w),
      .pod_donor_w_iq_cnt_o     (),
      .pod_donor_w_flush_busy_o (),
      .pod_donor_w_md_ready_o   (),
      .pod_donor_w_wb_valid_o   (),
      .pod_donor_w_wb_ev_o      (),
      .pod_donor_w_redir_valid_o(),
      .pod_donor_w_redir_pay_o  (),
      .pod_donor_w_md_wb_valid_o(),
      .pod_donor_w_md_wb_ev_o   (),
      .pod_donor_local_issue_inc_o (c0_local_issue_inc_w),
      .pod_donor_local_exec_inc_o  (c0_local_exec_inc_w),
      .pod_donor_local_wb_inc_o    (c0_local_wb_inc_w),
      .pod_donor_worker_exec_inc_o (),
      .tma_pmu_flat_o              (o_c0_tma_pmu_flat_o),
      .tma_diag_pmu_flat_o         (o_c0_tma_diag_pmu_flat_o)
`endif
  );

  mosaic_core #(
      .HART_ID                 (FUS_HART1_PARAM),
      .RESET_PC                (CORE1_RESET_PC),
      .VEC_ENABLE              (VEC_ENABLE),
      .BR_CKPTS                (BR_CKPTS),
      .VEC_COMPACT_PIPE128     (VEC_COMPACT_PIPE128),
      .GENERATE_UNCONV         (GENERATE_UNCONV),
      .PMM_PMLEN16_EN          (PMM_PMLEN16_EN),
      .ENABLE_PG16K            (ENABLE_PG16K),
      .CORE_FE_LBUF_LINES      (CORE_FE_LBUF_LINES),
      .CORE_LB_DEPTH           (CORE_LB_DEPTH),
      .CORE_BPU_UPD_N          (CORE_BPU_UPD_N),
      .CORE_FE_PF_N            (CORE_FE_PF_N),
      .L1_REG_DOUT_EN          (L1_REG_DOUT_EN),
      .ICG_EN                  (ICG_EN),
      .ENABLE_LLB              (ENABLE_LLB),
      .ENABLE_W22_CSRS         (ENABLE_W22_CSRS),
      .ENABLE_AUX6_RENAME      (ENABLE_AUX6_RENAME),
      .ENABLE_CHIMERA_VM_FETCH (ENABLE_CHIMERA_VM_FETCH),
      .SYNC_PRED_SRAM          (SYNC_PRED_SRAM),
      .ENABLE_TILE_L0          (ENABLE_CORE_TILE_L0),
      .USE_ICS55_HARD_SRAM     (USE_ICS55_HARD_SRAM),
      .OMNI_EN                 (OMNI_EN),
      .COLD_SHADOW_BANK_EN     (COLD_SHADOW_BANK_EN),
      .CHIMERA_NANO_EN         (CHIMERA_NANO_EN),
      .CORE_TLB_SETS           (CORE_TLB_SETS),
      .CORE_TLB_WAYS           (CORE_TLB_WAYS),
      .ENABLE_TMA_PMU          (ENABLE_TMA_PMU)
`ifdef MOSAIC_CORE_HAS_POD_DONOR
      ,
      .POD_DONOR_CAPABLE       (TRUE_POD_EN && TRUE_DONOR_POD_EN)
`endif
  ) u_c1 (
      .clk                  (clk),
      .rst                  (c1_rst_c),
      .fab_dyn_i            (fab_dyn_i),
      .fab_sched_mode_i     (2'b00),
      .cache_en_i           (cache_en_i),
      .loc_llb_en_i         (1'b0),
      .loc_pf_en_i          (1'b0),
      .loc_pf_conf_thresh_i (2'b0),
      .loc_snoop_all_i      (c1_snoop_coll_c),
      .lane_quota_req_i     (1'b0),
      .lane_quota_val_i     (5'd0),
      .vec_coalesce_dis_i   (1'b0),
      .imem_req_valid       (c1_core_imem_req_valid),
      .imem_req             (c1_imem_req_s),
      .imem_req_ready       (c1_imem_req_ready_to_core_c),
      .imem_req_id          (c1_core_imem_req_id),
      .imem_req_epoch       (c1_core_imem_req_epoch),
      .imem_rsp_valid       (c1_imem_rsp_valid_to_core_c),
      .imem_rsp_ready       (c1_core_imem_rsp_ready),
      .imem_rsp             (c1_imem_rsp_s),
      .imem_rsp_id          (c1_imem_rsp_id_to_core_c),
      .imem_rsp_epoch       (c1_imem_rsp_epoch_to_core_c),
      .imem_rsp_len         (c1_imem_rsp_len_to_core_c),
      .dmem_req_valid       (c1_core_dmem_req_valid),
      .dmem_req_dirty_wb    (c1_core_dmem_req_dirty_wb),
      .dmem_req             (c1_dmem_req_s),
      .dmem_req_ready       (c1_core_dmem_req_ready),
      .dmem_rsp_valid       (c1_core_dmem_rsp_valid),
      .dmem_rsp_ready       (c1_core_dmem_rsp_ready),
      .dmem_rsp             (c1_dmem_rsp_s),
      .ext_write_valid      (c1_ext_wr_valid_c),
      .ext_write_addr       (c1_ext_wr_addr_c),
      .ext_write_bytes      (c1_ext_wr_bytes_c),
      .ext_write_line_i     (1'b1),
      .o_mem_res_valid      (o_c1_mem_res_valid_o),
      .o_mem_res_granule    (),
      .o_mem_lr_ctr         (),
      .o_mem_sc_ok_ctr      (),
      .o_mem_sc_fail_ctr    (),
      .o_mem_res_ext_inval_ctr(),
      .o_mem_dmem_kind      (),
      .o_mem_req_owner      (),
      .o_loc_llb_hit        (),
      .o_loc_llb_miss       (),
      .o_loc_llb_bypass     (),
      .o_loc_llb_fill       (),
      .o_loc_llb_fill_refused(),
      .o_loc_llb_inv        (),
      .o_loc_mem_line       (),
      .o_loc_pf_issued      (),
      .o_loc_pf_useful      (),
      .o_loc_pf_useless     (),
      .o_loc_pf_late        (),
      .o_loc_pf_cancelled   (),
      .o_loc_pf_admitted    (),
      .o_loc_pf_fill        (),
      .o_loc_pf_fill_refused(),
      .o_loc_pf_mem         (),
      .ev_valid             (c1_ev_valid),
      .ev_trap              (c1_ev_trap),
      .ev_seq               (),
      .ev_pc                (c1_ev_pc),
      .ev_len               (),
      .ev_insn              (),
      .ev_id                (),
      .ev_reg_we            (c1_ev_reg_we_w),
      .ev_rd                (c1_ev_rd),
      .ev_value             (c1_ev_value),
      .ev_store             (c1_ev_store_w),
      .ev_store_addr        (c1_ev_store_addr_w),
      .ev_store_data        (c1_ev_store_data_w),
      .ev_store_size        (),
      .ev_csr_we            (c1_ev_csr_we_w),
      .ev_csr_addr          (c1_ev_csr_addr_w),
      .ev_csr_value         (c1_ev_csr_value_w),
      .ev_trap_cause        (c1_ev_trap_cause),
      .ev_trap_tval         (),
      .o_mem_lq_alloc       (),
      .o_mem_lq_issue       (),
      .o_mem_lq_done        (),
      .o_mem_lq_blocked     (),
      .o_mem_lq_fwd_bytes   (),
      .o_mem_lq_mem_bytes   (),
      .o_mem_lq_fault       (),
      .o_mem_lq_query_mismatch(),
      .o_mem_lq_occupied    (),
      .o_mem_sq_alloc       (),
      .o_mem_sq_commit      (),
      .o_mem_sq_commit_stale(),
      .o_mem_sq_drain       (),
      .o_mem_sq_squash      (),
      .o_mem_sq_spared      (),
      .o_mem_sq_occupied    (),
      .o_mem_sq_auth        (),
      .o_mem_sq_fault       (),
      .o_mem_lsu_txn        (),
      .o_mem_lsu_misaligned (),
      .o_mem_lsu_access_fault(),
      .o_mem_lsu_busy       (),
      .o_mem_ins_stall      (),
      .o_mem_squash_valid   (),
      .o_mem_dev_txn        (),
      .o_mem_ram_txn        (),
      .o_mem_dev_wait       (),
      .o_mem_dev_hold       (),
      .o_mem_dmem_dev       (),
      .o_mem_dmem_id        (),
      .o_dbg_mmio           (),
      .o_dbg_alloc_lane_ctr (),
      .o_dbg_group_ctr      (),
      .o_dbg_insert_group_ctr (),
      .o_dbg_barrier_ctr    (),
      .o_dbg_disp_occ_sum   (),
      .o_dbg_fetch_req_ctr  (),
      .o_dbg_fetch_rsp_ctr  (),
      .o_dbg_iq_occ_sum     (),
      .o_dbg_iqueue_occ_sum (),
      .o_dbg_prefix_eligible_ctr (),
      .o_dbg_group_offer_ctr (),
      .o_dbg_recover_ctr    (),
      .o_commit_ctr         (c1_core_commit_ctr),
      .o_illegal_ctr        (),
      .o_redirect_ctr       (),
      .o_recovering_ctr     (),
      .o_cycle_ctr          (),
      .o_c_count            (),
      .o_c_grant_valid      (),
      .o_c_grant_uop        (),
      .o_c_alu_ctr          (),
      .o_c_branch_ctr       (),
      .o_muldiv_ctr         (),
      .o_wb_pub_valid       (),
      .o_wb_pub_index       (),
      .o_wb_pub_gen         (),
      .o_wb_pub_value       (),
      .o_wb_wr_ctr          (),
      .o_wb_wake_ctr        (),
      .o_wb_stale_ctr       (),
      .o_wb_dup_ctr         (),
      .o_wb_collision_ctr   (),
      .o_wb_drop_ctr        (),
      .o_free_count         (),
      .o_squash_not_committed_ctr(),
      .o_squash_underflow_ctr(),
      .o_journal_overflow_ctr(),
      .o_rob_occupied       (o_c1_rob_occupied_o),
      .o_rob_free           (),
      .o_desc_live          (),
      .o_rename_boundary    (),
      .o_redir_act_ctr      (),
      .o_redir_wait_ctr     (),
      .o_redir_dead_ctr     (),
      .o_redirect_valid     (),
      .o_redirect_pc        (),
      .o_fetch_pc           (),
      .o_squash_acc_ctr     (),
      .o_ckpt_ctr           (),
      .o_dbg_redir_bundle   (),
      .o_dbg_fetch_state    (),
      .irq_soft_i           (dcls_s1_irq_vec_w[0]),
      .irq_timer_i          (dcls_s1_irq_vec_w[1]),
      .irq_ext_i            (dcls_s1_irq_vec_w[2]),
      .irq_seip_i           (dcls_s1_irq_vec_w[3]),
      .mtime_i              (dcls_s1_mtime_w),
      .o_csr_mstatus        (),
      .o_csr_mtvec          (),
      .o_csr_mepc           (),
      .o_csr_mcause         (),
      .o_csr_mtval          (),
      .o_csr_mscratch       (),
      .o_csr_mie            (),
      .o_csr_mip            (),
      .o_csr_fcsr           (),
      .o_csr_fflags         (),
      .o_csr_frm            (),
      .o_fp_issue_ctr       (),
      .o_fp_commit_ctr      (),
      .o_fp_flags_ctr       (),
      .o_fp_merge_ctr       (),
      .o_vec_vtype          (),
      .o_vec_vl             (),
      .o_vec_vstart         (),
      .o_vec_vcsr           (),
      .o_vec_vlenb          (),
      .o_vec_vlmax          (),
      .o_vec_vill           (),
      .o_vec_macro_ctr      (),
      .o_vec_elem_ctr       (),
      .o_vec_trap_ctr       (),
      .o_vec_retire_ctr     (),
      .o_vec_fault_ctr      (),
      .o_vec_lsu_req_ctr    (),
      .o_vec_chain_accept_ctr(),
      .o_vec_chain_refuse_ctr(),
      .o_vec_desc_alloc_ctr (),
      .o_vec_desc_release_ctr(),
      .o_vec_alu_elems      (),
      .o_vec_alu_src_rd_ctr (),
      .o_vec_alu_acc        (),
      .o_vec_vrf_rd_ctr     (),
      .o_vec_vrf_wr_ctr     (),
      .o_vec_vrf_bad_ctr    (),
      .o_vec_vrf_rows       (),
      .o_vec_vrf_banks      (),
      .o_vec_dbg0           (),
      .o_vec_dbg1           (),
      .o_vec_dbg2           (),
      .o_lane_quota         (),
      .o_lane_req_quota     (),
      .o_lane_gen           (),
      .o_lane_busy          (),
      .o_lane_stop_admit    (),
      .o_lane_macro_live    (),
      .o_lane_publish_ctr   (),
      .o_lane_ack_req_ctr   (),
      .o_lane_ack_ctr       (),
      .o_lane_req_mid_macro_ctr(),
      .o_lane_pub_mid_macro_ctr(),
      .o_lane_abort_ctr     (),
      .o_lane_elem_ctr      (),
      .o_vec_lsu_merge_ctr  (),
      .o_lane_quota_max     (),
      .o_lane_quota_reset   (),
      .o_geom_prf_banks     (),
      .o_geom_cache_line_bytes(),
      .o_geom_cache_sets    (),
      .o_geom_cache_ways    (),
      .o_csr_wr_ctr         (),
      .o_csr_illegal_wr_ctr (),
      .o_csr_trap_ctr       (),
      .o_csr_mret_ctr       (),
      .o_trap_valid         (c1_trap_valid),
      .o_trap_is_irq        (),
      .o_trap_cause         (c1_trap_cause_w),
      .o_trap_tval          (),
      .o_trap_epc           (),
      .o_trap_target        (),
      .o_mret_valid         (),
      .o_mret_target        (),
      .o_priv               (),
      .o_medeleg            (),
      .o_mideleg            (),
      .o_sret_valid         (),
      .o_sret_target        (),
      .o_sstatus            (),
      .o_stvec              (),
      .o_sepc               (),
      .o_scause             (),
      .o_stval              (),
      .o_sscratch           (),
      .o_satp               (),
      .o_v                  (),
      .o_vsatp              (),
      .o_hgatp              (),
      .o_hstatus            (),
      .o_vsstatus           (),
      .o_vstvec             (),
      .o_vsepc              (),
      .o_hedeleg            (),
      .o_hideleg            (),
      .o_htval              (),
      .o_csr_sret_ctr       (),
      .o_csr_trap_s_ctr     (),
      .o_csr_priv_illegal_ctr(),
      .o_csr_priv_change_ctr(),
      .o_pmp_query_ctr      (),
      .o_pmp_deny_ctr       (),
      .o_pmp_fetch_deny_ctr (),
      .o_pmp_locked_ctr     (),
      .o_pmp_store_deny_ctr (),
      .o_pmp_data_matched   (),
      .o_pmp_data_locked    (),
      .o_pmp_fetch_matched  (),
      .o_pmp_fetch_locked   (),
      .o_csr_pmp_sel        (),
      .o_pmp_cfg            (),
      .o_pmp_addr           (),
      .o_irq_valid          (),
      .o_irq_cause          (),
      .o_irq_ctr            (),
      .o_wfi_halt           (o_c1_wfi_halt_o),
      .o_spurious_wake_ctr  (),
      .o_halt_cycles        (),
      .o_sys_exec_ctr       (),
      .o_exc_capture_ctr    (),
      .o_exc_gen_mismatch_ctr(),
      .o_trap_irq_ctr       (),
      .o_sys_redirect_ctr   (),
      .o_tlb_hit_ctr        (),
      .o_tlb_miss_ctr       (),
      .o_tlb_install_ctr    (),
      .o_tlb_walk_ctr       (),
      .o_tlb_stale_ctr      (),
      .o_tlb_sfence_ctr     (),
      .o_tlb_satp_flush_ctr (),
      .o_tlb_gen            (),
      .o_itlb_sfence_ctr    (),
      .o_itlb_hit_ctr       (),
      .o_itlb_install_ctr   (),
      .o_dbg_deliver_valid  (),
      .o_dbg_deliver_pc     (),
      .o_dbg_deliver_bits   (),
      .o_dbg_head_valid     (),
      .o_dbg_head_complete  (),
      .o_dbg_head_index     (),
      .o_dbg_head_pc        (),
      .o_dbg_desc_rd        (),
      .o_dbg_alloc_ctr      (),
      .o_dbg_ins_ctr        (),
      .o_dbg_spec_map       (),
      .o_dbg_gen_valid      (),
      .o_dbg_wb_done        (),
      .o_fab_unit_issues    (),
      .o_fab_reason_ctr     (),
      .o_fab_grant_ctr      (),
      .o_fab_stall_ctr      (),
      .o_fab_reject_ctr     (),
      .o_fab_units          (),
      .o_fab_classes        (),
      .o_fab_age_w          (),
      .o_fab_occ_w          (),
      .o_fab_unit_w         (),
      .o_fab_alloc_bank     (),
      .o_fab_bp_captured_ctr(),
      .o_fab_bp_hit_ctr     (),
      .o_fab_bp_unauth_ctr  (),
      .o_fab_bp_flush_ctr   (),
      .o_fab_reconfig_ctr   (),
      .o_pmu_uop_insert_ctr     (),
      .o_pmu_uop_issue_ctr      (),
      .o_pmu_uop_kill_ctr       (),
      .o_pmu_dcache_txn_ctr     (),
      .o_pmu_dcache_hit_ctr     (),
      .o_pmu_dcache_miss_ctr    (),
      .o_pmu_dcache_refill_ctr  (),
      .o_pmu_dcache_wb_ctr      (),
      .o_pmu_icache_miss_ctr    (),
      .unconv_lt_en_i           (1'b0),
      .unconv_mpp_en_i          (unconv_mpp_en_i),
      .unconv_shadow_en_i       (1'b0),
      .unconv_vrep_en_i         (1'b0),
      .unconv_bctrl_en_i        (1'b0),
      .unconv_spec_off_i        (!unconv_mpp_en_i),
      .fe_bpu_en_i              (fe_bpu_en_i),
      .fe_fast_fetch_en_i       (fe_fast_fetch_en_i),
      .o_fe_br_total_ctr        (),
      .o_fe_br_mispred_ctr      (),
      .o_fe_fbuf_hit_ctr        (),
      .o_fe_fbuf_miss_ctr       (),
      .o_fe_dual_push_ctr       (),
      .o_fe_empty_cyc_ctr       (),
      .o_unconv_lt_l_cnt        (),
      .o_unconv_lt_t_cnt        (),
      .o_unconv_rc_hit_cnt      (),
      .o_unconv_rc_miss_cnt     (),
      .o_unconv_fusion_pkt_cnt  (),
      .o_unconv_mpp_issued_cnt  (),
      .o_unconv_mpp_drop_cnt    (),
      .o_unconv_tok_val_hit_cnt (),
      .o_unconv_tok_fallback_cnt(),
      .o_unconv_l0_hit_cnt      (c1_core_l0_hit_cnt),
      .o_unconv_l0_inv_cnt      (c1_core_l0_inv_cnt),
      .o_unconv_shadow_pf_cnt   (),
      .o_unconv_vrep_comp_cnt   (),
      .o_unconv_bctrl_mode      (),
      .ext_admit_hold_i         (c1_admit_hold),
      .ext_borrow_wb_valid_i    (1'b0),
      .ext_borrow_wb_ev_i       ('0),
      .ext_borrow_wb_ready_o    (),
      .o_inflight_busy          (c1_inflight_busy),
      .o_arch_pc                (c1_arch_pc),
      .o_arch_asid              (c1_arch_asid),
      .o_coh_wr_valid           (c1_coh_wr_valid),
      .o_coh_wr_addr            (c1_coh_wr_addr),
      .o_coh_wr_bytes           (c1_coh_wr_bytes),
      .o_coh_wr_all             (c1_coh_wr_all),
      .o_coh_snoop_busy         (c1_coh_snoop_busy),
      .fe_policy_ovr_en_i       (1'b0),
      .fe_policy_i              (32'h0001_FFFF),
      .o_fe_policy_eff_o        (),
      .o_fe_fus_ext_ctr         (),
      .o_fe_lb_multibr_hit_ctr  (),
      .chimera_inj_ready_o      (),
      .chimera_cfg_valid_i      (c1_core_cfg_valid_c),
      .chimera_cfg_op_i         (c1_chimera_cfg_op_i),
      .chimera_cfg_idx_i        (c1_chimera_cfg_idx_i),
      .chimera_cfg_subword_i    (c1_chimera_cfg_subword_i),
      .chimera_cfg_data_i       (c1_chimera_cfg_data_i),
      .chimera_cfg_ready_o      (c1_core_cfg_ready_w),
      .chimera_cfg_reject_o     (c1_core_cfg_reject_w),
      .chimera_xcmd_valid_i     (c1_core_xcmd_valid_c),
      .chimera_xcmd_op_i        (c1_chimera_xcmd_op_i),
      .chimera_xcmd_arg_i       (c1_chimera_xcmd_arg_i),
      .chimera_xcmd_ready_o     (c1_core_xcmd_ready_w),
      .chimera_xcmd_ok_o        (c1_core_xcmd_ok_w),
      .chimera_xcmd_reject_o    (c1_core_xcmd_reject_w),
      .chimera_xcmd_fault_code_o(c1_core_xcmd_fault_code_w),
      .chimera_pack_state_o     (c1_core_pack_state_w),
      .chimera_pack_hash_o      (c1_core_pack_hash_w)
`ifdef MOSAIC_CORE_HAS_POD_DONOR
      ,
      .pod_donor_master_en_i    (1'b0),
      .pod_donor_worker_en_i    (c1_donor_worker_en_c),
      .pod_donor_exit_flush_i   (c1_donor_exit_flush_c),
      .pod_donor_worker_busy_o  (c1_donor_worker_busy_w),
      .pod_donor_m_ins0_valid_o (),
      .pod_donor_m_ins0_pay_o   (),
      .pod_donor_m_ins1_valid_o (),
      .pod_donor_m_ins1_pay_o   (),
      .pod_donor_m_md_valid_o   (),
      .pod_donor_m_md_pay_o     (),
      .pod_donor_m_wu_valid_o   (),
      .pod_donor_m_wu_pay_o     (),
      .pod_donor_m_flush_o      (),
      .pod_donor_m_pflush_v_o   (),
      .pod_donor_m_pflush_head_o(),
      .pod_donor_m_pflush_keep_o(),
      .pod_donor_m_wb_ready_o   (),
      .pod_donor_m_redir_ack_o  (),
      .pod_donor_w_ins0_valid_i (c1_w_ins0_valid_c),
      .pod_donor_w_ins0_pay_i   (c1_w_ins0_pay_c),
      .pod_donor_w_ins1_valid_i (c1_w_ins1_valid_c),
      .pod_donor_w_ins1_pay_i   (c1_w_ins1_pay_c),
      .pod_donor_w_iq_cnt_o     (c1_w_iq_cnt_w),
      .pod_donor_w_flush_busy_o (c1_w_flush_busy_w),
      .pod_donor_w_md_valid_i   (c1_w_md_valid_c),
      .pod_donor_w_md_pay_i     (c1_w_md_pay_c),
      .pod_donor_w_md_ready_o   (c1_w_md_ready_w),
      .pod_donor_w_wu_valid_i   (c1_w_wu_valid_c),
      .pod_donor_w_wu_pay_i     (c1_w_wu_pay_c),
      .pod_donor_w_flush_i      (c1_w_flush_c),
      .pod_donor_w_pflush_v_i   (c1_w_pflush_v_c),
      .pod_donor_w_pflush_head_i(c1_w_pflush_head_c),
      .pod_donor_w_pflush_keep_i(c1_w_pflush_keep_c),
      .pod_donor_w_wb_valid_o   (c1_w_wb_valid_w),
      .pod_donor_w_wb_ev_o      (c1_w_wb_ev_w),
      .pod_donor_w_wb_ready_i   (c1_w_wb_ready_c),
      .pod_donor_w_redir_valid_o(c1_w_redir_valid_w),
      .pod_donor_w_redir_pay_o  (c1_w_redir_pay_w),
      .pod_donor_w_redir_ready_i(c1_w_redir_ready_c),
      .pod_donor_w_md_wb_valid_o(c1_w_md_wb_valid_w),
      .pod_donor_w_md_wb_ev_o   (c1_w_md_wb_ev_w),
      .pod_donor_w_md_wb_ready_i(c1_w_md_wb_ready_c),
      .pod_donor_local_issue_inc_o (),
      .pod_donor_local_exec_inc_o  (),
      .pod_donor_local_wb_inc_o    (),
      .pod_donor_worker_exec_inc_o (c1_worker_exec_inc_w),
      .tma_pmu_flat_o              (),
      .tma_diag_pmu_flat_o         ()
`endif
  );
  /* verilator lint_on PINCONNECTEMPTY */

  // =========================================================================
  // Split/Merge Tile-L0 Coherency Controller (`u_tile_l0_coh`)
  // =========================================================================
  // Shared by BOTH `TRUE_POD_EN == 1` (live coherent data accelerator for
  // real RVA23 u_c0/u_c1 in 4K+4K Split / 8K XOR-interleaved Fused / isolated
  // Lockstep) AND `TRUE_POD_EN == 0` (legacy Wave 15B-1 synthetic pod engine).
  logic         pod_l0_s0_req_valid_c, pod_l0_s1_req_valid_c;
  logic [63:0]  pod_l0_s0_req_pa_c,    pod_l0_s1_req_pa_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic         pod_l0_s0_req_ready_w, pod_l0_s1_req_ready_w;
  logic         pod_l0_s0_fill_acc_w,  pod_l0_s1_fill_acc_w;
  logic         pod_l0_dual_bank_hit_w;
  /* verilator lint_on UNUSEDSIGNAL */
  logic         pod_l0_s0_req_hit_w,   pod_l0_s1_req_hit_w;
  logic         pod_l0_s0_rsp_valid_w, pod_l0_s1_rsp_valid_w;
  logic [63:0]  pod_l0_s0_rsp_rdata_w, pod_l0_s1_rsp_rdata_w;
  logic         pod_l0_s0_conflict_w,  pod_l0_s1_conflict_w;
  logic         pod_l0_s0_fill_valid_c, pod_l0_s1_fill_valid_c;
  logic [63:0]  pod_l0_s0_fill_pa_c,    pod_l0_s1_fill_pa_c;
  logic [511:0] pod_l0_s0_fill_data_c,  pod_l0_s1_fill_data_c;
  logic         pod_l0_s0_wr_valid_c,   pod_l0_s1_wr_valid_c;
  logic [63:0]  pod_l0_s0_wr_pa_c,      pod_l0_s1_wr_pa_c;

  wire l0a0_dm_wr_fire_c = TRUE_POD_EN && c0_core_dmem_req_valid && c0_req_is_wr_c &&
                           !dcls_in_lockstep_c && !dcls_latched_fault_c;
  wire l0a1_dm_wr_fire_c = TRUE_POD_EN && c1_core_dmem_req_valid && c1_req_is_wr_c &&
                           !dcls_in_lockstep_c && !dcls_latched_fault_c;
  wire l0_xs0_coll_c     = TRUE_POD_EN && (c0_coh_wr_all ||
                           (c0_coh_wr_valid && l0a0_dm_wr_fire_c &&
                            (c0_coh_wr_addr[63:6] != c0_dmem_req_s.addr[63:6])));
  wire l0_xs1_coll_c     = TRUE_POD_EN && (c1_coh_wr_all ||
                           (c1_coh_wr_valid && l0a1_dm_wr_fire_c &&
                            (c1_coh_wr_addr[63:6] != c1_dmem_req_s.addr[63:6])));

  mosaic_tile_l0_pod_coh #(
      .BANK_LINES    (POD_L0_BANK_LINES),
      .LINE_WORDS    (8),
      .PA_W          (64),
      .SYNC_DATA_RD  (1'b1),
      .XOR_BANK_HASH (L0_XOR_BANK_HASH),
      .SYNC_TAG_RD   (L0_SYNC_TAG_RD)
  ) u_tile_l0_coh (
      .clk_i                    (clk),
      .rst_i                    (rst),
      .fusion_state_i           (fusion_state),
      .flash_inv_i              (dcls_l0_flash_inv_w),
      .lockstep_mode_i          (dcls_l0_lockstep_mode_w),
      .mode_fused_o             (pod_l0_mode_fused_w),
      .barrier_clean_o          (pod_l0_barrier_clean_w),
      .s0_req_valid_i           (TRUE_POD_EN ? l0a0_l0_req_valid_c  : (use_legacy_pod_c && pod_l0_s0_req_valid_c)),
      .s0_req_pa_i              (TRUE_POD_EN ? l0a0_l0_req_pa_c     : pod_l0_s0_req_pa_c),
      .s0_req_ready_o           (pod_l0_s0_req_ready_w),
      .s0_req_hit_o             (pod_l0_s0_req_hit_w),
      .s0_rsp_valid_o           (pod_l0_s0_rsp_valid_w),
      .s0_rsp_rdata_o           (pod_l0_s0_rsp_rdata_w),
      .s0_bank_conflict_o       (pod_l0_s0_conflict_w),
      .s1_req_valid_i           (TRUE_POD_EN ? l0a1_l0_req_valid_c  : (use_legacy_pod_c && pod_l0_s1_req_valid_c)),
      .s1_req_pa_i              (TRUE_POD_EN ? l0a1_l0_req_pa_c     : pod_l0_s1_req_pa_c),
      .s1_req_ready_o           (pod_l0_s1_req_ready_w),
      .s1_req_hit_o             (pod_l0_s1_req_hit_w),
      .s1_rsp_valid_o           (pod_l0_s1_rsp_valid_w),
      .s1_rsp_rdata_o           (pod_l0_s1_rsp_rdata_w),
      .s1_bank_conflict_o       (pod_l0_s1_conflict_w),
      .s0_fill_valid_i          (TRUE_POD_EN ? l0a0_l0_fill_valid_c : (use_legacy_pod_c && pod_l0_s0_fill_valid_c)),
      .s0_fill_pa_i             (TRUE_POD_EN ? l0a0_l0_fill_pa_c    : pod_l0_s0_fill_pa_c),
      .s0_fill_data_i           (TRUE_POD_EN ? l0a0_l0_fill_data_c  : pod_l0_s0_fill_data_c),
      .s0_fill_accepted_o       (pod_l0_s0_fill_acc_w),
      .s1_fill_valid_i          (TRUE_POD_EN ? l0a1_l0_fill_valid_c : (use_legacy_pod_c && pod_l0_s1_fill_valid_c)),
      .s1_fill_pa_i             (TRUE_POD_EN ? l0a1_l0_fill_pa_c    : pod_l0_s1_fill_pa_c),
      .s1_fill_data_i           (TRUE_POD_EN ? l0a1_l0_fill_data_c  : pod_l0_s1_fill_data_c),
      .s1_fill_accepted_o       (pod_l0_s1_fill_acc_w),
      .s0_wr_valid_i            (TRUE_POD_EN ? (c0_coh_wr_valid || l0a0_dm_wr_fire_c)
                                             : (use_legacy_pod_c && pod_l0_s0_wr_valid_c)),
      .s0_wr_pa_i               (TRUE_POD_EN ? (c0_coh_wr_valid ? c0_coh_wr_addr : c0_dmem_req_s.addr)
                                             : pod_l0_s0_wr_pa_c),
      .s1_wr_valid_i            (TRUE_POD_EN ? (c1_coh_wr_valid || l0a1_dm_wr_fire_c)
                                             : (use_legacy_pod_c && pod_l0_s1_wr_valid_c)),
      .s1_wr_pa_i               (TRUE_POD_EN ? (c1_coh_wr_valid ? c1_coh_wr_addr : c1_dmem_req_s.addr)
                                             : pod_l0_s1_wr_pa_c),
      .xbar_s0_snoop_valid_i    ((coh_xbar_en_i ? (xbar_c0_snoop_valid || c0_ext_write_valid_i) : c0_ext_write_valid_i) || c0_snoop_inv_all_i || l0_xs0_coll_c),
      .xbar_s0_snoop_pa_i       ((coh_xbar_en_i && xbar_c0_snoop_valid) ? xbar_c0_snoop_addr : c0_ext_write_addr_i),
      .xbar_s0_snoop_all_i      ((coh_xbar_en_i ? (xbar_c0_snoop_all || (xbar_c0_snoop_valid && c0_ext_write_valid_i && (xbar_c0_snoop_addr[63:6] != c0_ext_write_addr_i[63:6]))) : 1'b0) || c0_snoop_inv_all_i || l0_xs0_coll_c),
      .xbar_s1_snoop_valid_i    ((coh_xbar_en_i ? (xbar_c1_snoop_valid || c1_ext_write_valid_i) : c1_ext_write_valid_i) || c1_snoop_inv_all_i || l0_xs1_coll_c),
      .xbar_s1_snoop_pa_i       ((coh_xbar_en_i && xbar_c1_snoop_valid) ? xbar_c1_snoop_addr : c1_ext_write_addr_i),
      .xbar_s1_snoop_all_i      ((coh_xbar_en_i ? (xbar_c1_snoop_all || (xbar_c1_snoop_valid && c1_ext_write_valid_i && (xbar_c1_snoop_addr[63:6] != c1_ext_write_addr_i[63:6]))) : 1'b0) || c1_snoop_inv_all_i || l0_xs1_coll_c),
      .s0_to_xbar_snoop_valid_o (pod_l0_s0_to_xbar_valid_w),
      .s0_to_xbar_snoop_pa_o    (pod_l0_s0_to_xbar_pa_w),
      .s1_to_xbar_snoop_valid_o (pod_l0_s1_to_xbar_valid_w),
      .s1_to_xbar_snoop_pa_o    (pod_l0_s1_to_xbar_pa_w),
      .dual_bank_hit_o          (pod_l0_dual_bank_hit_w),
      .o_s0_hit_cnt_o           (pod_l0_s0_hit_cnt_w),
      .o_s1_hit_cnt_o           (pod_l0_s1_hit_cnt_w),
      .o_dual_bank_hit_cnt_o    (pod_l0_dual_bank_hit_cnt_w),
      .o_snoop_inv_cnt_o        (pod_l0_snoop_inv_cnt_w),
      .o_flash_inv_cnt_o        (pod_l0_flash_inv_cnt_w),
      .o_bank_conflict_cnt_o    (pod_l0_bank_conflict_cnt_w),
      .o_b0_hit_cnt_o           (o_l0_bank0_hits_o),
      .o_b1_hit_cnt_o           (o_l0_bank1_hits_o)
  );

  // =========================================================================
  // Wave 21 P0-POD-0: True Hardware Dual-W2 Pod Coherent Tile-L0 Accelerator
  // (`TRUE_POD_EN == 1`) vs Legacy Synthetic RV64IM Pod Engine (`TRUE_POD_EN == 0`)
  // =========================================================================
  if (TRUE_POD_EN) begin : g_true_pod_l0a
    // Tie off pruned legacy synthetic RV64IM pod wires cleanly
    assign pod_c0_imem_req_valid = 1'b0;
    assign pod_c0_imem_req_addr  = 64'd0;
    assign pod_c0_imem_req_size  = 3'd0;
    assign pod_c0_imem_rsp_ready = 1'b0;
    assign pod_c1_imem_req_valid = 1'b0;
    assign pod_c1_imem_req_addr  = 64'd0;
    assign pod_c1_imem_req_size  = 3'd0;
    assign pod_c1_imem_rsp_ready = 1'b0;

    assign pod_c0_dmem_req_valid = 1'b0;
    assign pod_c0_dmem_req_we    = 1'b0;
    assign pod_c0_dmem_req_addr  = 64'd0;
    assign pod_c0_dmem_req_size  = 3'd0;
    assign pod_c0_dmem_req_wstrb = 8'd0;
    assign pod_c0_dmem_req_wdata = 64'd0;
    assign pod_c0_dmem_rsp_ready = 1'b0;
    assign pod_c1_dmem_req_valid = 1'b0;
    assign pod_c1_dmem_req_we    = 1'b0;
    assign pod_c1_dmem_req_addr  = 64'd0;
    assign pod_c1_dmem_req_size  = 3'd0;
    assign pod_c1_dmem_req_wstrb = 8'd0;
    assign pod_c1_dmem_req_wdata = 64'd0;
    assign pod_c1_dmem_rsp_ready = 1'b0;

    assign pod_s0_pc_q            = 64'd0;
    assign pod_s1_pc_q            = 64'd0;
    assign pod_s0_busy_c          = 1'b0;
    assign pod_s1_busy_c          = 1'b0;
    assign pod_step_uops_c        = 5'd0;
    assign pod_step_remote_c      = 1'b0;
    assign pod_trap_pulse_c       = 1'b0;
    assign pod_s0_retire_cnt_q    = 32'd0;
    assign pod_s1_retire_cnt_q    = 32'd0;
    assign pod_s0_halted_q        = 1'b0;
    assign pod_s1_halted_q        = 1'b0;
    assign pod_s0_dbg_reg_w       = 64'd0;
    assign pod_s1_dbg_reg_w       = 64'd0;
    assign pod_co_steered_cnt_q   = 32'd0;
    assign pod_local_bypass_cnt_q = 32'd0;
    assign pod_remote_stall_cnt_q = 32'd0;
    assign pod_lsq_fwd_cnt_q      = 32'd0;
    assign pod_lsq_stall_cnt_q    = 32'd0;

    assign pod_l0_s0_req_valid_c  = 1'b0;
    assign pod_l0_s0_req_pa_c     = 64'd0;
    assign pod_l0_s1_req_valid_c  = 1'b0;
    assign pod_l0_s1_req_pa_c     = 64'd0;
    assign pod_l0_s0_fill_valid_c = 1'b0;
    assign pod_l0_s0_fill_pa_c    = 64'd0;
    assign pod_l0_s0_fill_data_c  = 512'd0;
    assign pod_l0_s1_fill_valid_c = 1'b0;
    assign pod_l0_s1_fill_pa_c    = 64'd0;
    assign pod_l0_s1_fill_data_c  = 512'd0;
    assign pod_l0_s0_wr_valid_c   = 1'b0;
    assign pod_l0_s0_wr_pa_c      = 64'd0;
    assign pod_l0_s1_wr_valid_c   = 1'b0;
    assign pod_l0_s1_wr_pa_c      = 64'd0;

    assign pod_ev_valid_c = {POD_MAX_W{1'b0}};
    for (genvar gl = 0; gl < POD_MAX_W; gl++) begin : g_true_pod_ev_zero
      assign pod_ev_seg_c[gl]   = 2'd0;
      assign pod_ev_pc_c[gl]    = 64'd0;
      assign pod_ev_rd_c[gl]    = 5'd0;
      assign pod_ev_val_c[gl]   = 64'd0;
      assign pod_ev_fault_c[gl] = 1'b0;
      assign pod_ev_cause_c[gl] = 6'd0;
    end

    // -----------------------------------------------------------------------
    // Live Coherent Tile-L0 Data Accelerator (`l0a`) for u_c0 & u_c1
    //   - Probes `u_tile_l0_coh` (pure sync 1RW SRAMs, XOR bank hash) on beat 0
    //     of cacheable reads.
    //   - On L0 hit: serves 64b word directly from Tile-L0 without RAM traffic.
    //   - On L0 miss: latches `miss_line` so beats 1..7 bypass with 0 added
    //     cycles (<0.15% cold-miss overhead on CoreMark), captures all 8 beats
    //     into an unreset fill buffer guarded by live snoops/writes, and fills
    //     `u_tile_l0_coh` on clean beat-7 completion.
    // -----------------------------------------------------------------------
    typedef enum logic [1:0] {
      L0A_IDLE    = 2'd0,
      L0A_PROBE   = 2'd1,
      L0A_HIT_RSP = 2'd2
    } l0a_st_e;

    l0a_st_e      l0a0_st_q, l0a1_st_q;
    logic [63:0]  l0a0_probe_addr_q, l0a1_probe_addr_q;
    logic [63:0]  l0a0_hit_rdata_q,  l0a1_hit_rdata_q;
    logic         l0a0_miss_v_q,     l0a1_miss_v_q;
    logic [57:0]  l0a0_miss_line_q,  l0a1_miss_line_q;
    logic [6:0]   l0a0_dn_out_q,     l0a1_dn_out_q;

    // Wave 25.5 Fix 1: Parameterized 16..64-entry (2..8 concurrent 64B lines,
    // scaled to MOSAIC_MSHR_ENTRIES x 8 beats) downstream beat tracker + 64B
    // line-capture fill buffer, so non-blocking L1D MSHRs achieve 100% concurrent
    // MLP (0 RDQ stalls) while keeping W4_POD_F2 (MSHR=2) lean <= 65% VU47P LUT6!
    localparam int unsigned L0A_RDQ_N = (mosaic_cfg_pkg::MOSAIC_MSHR_ENTRIES <= 2) ? 16
                                      : ((mosaic_cfg_pkg::MOSAIC_MSHR_ENTRIES <= 4) ? 32 : 64);
    localparam int unsigned L0A_RDQ_W = $clog2(L0A_RDQ_N);
    logic [L0A_RDQ_W-1:0] l0a0_rdq_head_q, l0a0_rdq_tail_q;
    logic [L0A_RDQ_W-1:0] l0a1_rdq_head_q, l0a1_rdq_tail_q;
    logic [L0A_RDQ_N-1:0] l0a0_rdq_iscache_q, l0a1_rdq_iscache_q;
    logic [L0A_RDQ_N-1:0] l0a0_rdq_poison_q,  l0a1_rdq_poison_q;
    logic         l0a0_burst_act_q,   l0a1_burst_act_q;
    logic [2:0]   l0a0_burst_rem_q,   l0a1_burst_rem_q;
    logic         l0a0_fbuf_v_q,     l0a1_fbuf_v_q;
    logic         l0a0_fbuf_dirty_q, l0a1_fbuf_dirty_q;
    logic [57:0]  l0a0_fbuf_line_q,  l0a1_fbuf_line_q;
    logic [7:0]   l0a0_fbuf_mask_q,  l0a1_fbuf_mask_q;
    logic         l0a0_fill_pend_q,  l0a1_fill_pend_q;
    logic [63:0]  l0a0_fill_pa_q,    l0a1_fill_pa_q;

    // Bulk unreset arrays (clock-only always_ff for [RegisterHasNoReset]!)
    logic [60:0]  l0a0_rdq_addr_q [0:L0A_RDQ_N-1];
    logic [60:0]  l0a1_rdq_addr_q [0:L0A_RDQ_N-1];
    logic [511:0] l0a0_fbuf_q,      l0a1_fbuf_q;
    logic [511:0] l0a0_fill_data_q, l0a1_fill_data_q;

    wire l0a_en_c = pod_l0_en_i && !dcls_in_lockstep_c && !dcls_latched_fault_c &&
                    !fusion_trans_hold && !dcls_l0_flash_inv_w;

    wire c0_is_cache_rd_c = c0_core_dmem_req_valid && !c0_req_is_wr_c &&
                            mosaic_cfg_pkg::mosaic_pa_cacheable(c0_dmem_req_s.addr);
    wire c1_is_cache_rd_c = c1_core_dmem_req_valid && !c1_req_is_wr_c &&
                            mosaic_cfg_pkg::mosaic_pa_cacheable(c1_dmem_req_s.addr);

    // P0-14: Declare snoop/invalidation guards before probe/hit/fill-valid gating
    wire l0a0_any_inv_c = fusion_trans_hold || dcls_l0_flash_inv_w || dcls_in_lockstep_c ||
                          c0_coh_wr_valid || l0a0_dm_wr_fire_c ||
                          c1_coh_wr_valid || l0a1_dm_wr_fire_c ||
                          c0_ext_wr_valid_c || c0_snoop_coll_c;
    wire l0a1_any_inv_c = fusion_trans_hold || dcls_l0_flash_inv_w || dcls_in_lockstep_c ||
                          c1_coh_wr_valid || l0a1_dm_wr_fire_c ||
                          c0_coh_wr_valid || l0a0_dm_wr_fire_c ||
                          c1_ext_wr_valid_c || c1_snoop_coll_c;

    // An offered downstream beat keeps its route while ready is low, including
    // when the preceding response drains the last outstanding entry.
    logic l0a0_forward_held_q, l0a1_forward_held_q;
    wire l0a0_can_probe_c = l0a_en_c && !l0a0_forward_held_q && (l0a0_st_q == L0A_IDLE) && (l0a0_dn_out_q == 7'd0) &&
                            c0_is_cache_rd_c && !l0a0_fill_pend_q &&
                            !c0_coh_snoop_busy && !l0a0_any_inv_c &&
                            !(l0a0_miss_v_q && (l0a0_miss_line_q == c0_dmem_req_s.addr[63:6]));
    wire l0a1_can_probe_c = l0a_en_c && !l0a1_forward_held_q && (l0a1_st_q == L0A_IDLE) && (l0a1_dn_out_q == 7'd0) &&
                            c1_is_cache_rd_c && !l0a1_fill_pend_q &&
                            !c1_coh_snoop_busy && !l0a1_any_inv_c &&
                            !(l0a1_miss_v_q && (l0a1_miss_line_q == c1_dmem_req_s.addr[63:6]));

    wire l0a0_probe_hit_c = (l0a0_st_q == L0A_PROBE) && pod_l0_s0_rsp_valid_w &&
                            !c0_coh_snoop_busy && !l0a0_any_inv_c &&
                            c0_core_dmem_req_valid && !c0_req_is_wr_c &&
                            (c0_dmem_req_s.addr == l0a0_probe_addr_q);
    wire l0a1_probe_hit_c = (l0a1_st_q == L0A_PROBE) && pod_l0_s1_rsp_valid_w &&
                            !c1_coh_snoop_busy && !l0a1_any_inv_c &&
                            c1_core_dmem_req_valid && !c1_req_is_wr_c &&
                            (c1_dmem_req_s.addr == l0a1_probe_addr_q);

    assign l0a0_l0_req_valid_c  = l0a0_can_probe_c;
    assign l0a0_l0_req_pa_c     = c0_dmem_req_s.addr;
    assign l0a1_l0_req_valid_c  = l0a1_can_probe_c;
    assign l0a1_l0_req_pa_c     = c1_dmem_req_s.addr;

    assign l0a0_l0_fill_valid_c = l0a_en_c && l0a0_fill_pend_q && !l0a0_any_inv_c;
    assign l0a0_l0_fill_pa_c    = l0a0_fill_pa_q;
    assign l0a0_l0_fill_data_c  = l0a0_fill_data_q;
    assign l0a1_l0_fill_valid_c = l0a_en_c && l0a1_fill_pend_q && !l0a1_any_inv_c;
    assign l0a1_l0_fill_pa_c    = l0a1_fill_pa_q;
    assign l0a1_l0_fill_data_c  = l0a1_fill_data_q;

    wire l0a0_rdq_room_c = (l0a0_dn_out_q < 7'(L0A_RDQ_N));
    wire l0a1_rdq_room_c = (l0a1_dn_out_q < 7'(L0A_RDQ_N));

    always_comb begin : comb_l0a_bus
      // Slice 0 bus steering
      l0a0_dn_req_valid_c   = 1'b0;
      l0a0_core_req_ready_c = 1'b0;
      l0a0_core_rsp_valid_c = dn0_rsp_valid_c;
      l0a0_core_rsp_rdata_c = dn0_rsp_rdata_c;
      l0a0_core_rsp_fault_c = dn0_rsp_fault_c;
      l0a0_dn_rsp_ready_c   = c0_core_dmem_rsp_ready;

      if (l0a0_st_q == L0A_HIT_RSP) begin
        l0a0_dn_req_valid_c   = 1'b0;
        l0a0_core_req_ready_c = 1'b0;
        l0a0_core_rsp_valid_c = 1'b1;
        l0a0_core_rsp_rdata_c = l0a0_hit_rdata_q;
        l0a0_core_rsp_fault_c = 1'b0;
        l0a0_dn_rsp_ready_c   = 1'b0;
      end else if (l0a0_st_q == L0A_PROBE) begin
        if (l0a0_probe_hit_c) begin
          l0a0_dn_req_valid_c   = 1'b0;
          l0a0_core_req_ready_c = 1'b1;
        end else begin
          l0a0_dn_req_valid_c   = l0a0_rdq_room_c && c0_core_dmem_req_valid;
          l0a0_core_req_ready_c = l0a0_rdq_room_c && dn0_req_ready_c;
        end
      end else begin
        if (l0a0_can_probe_c && pod_l0_s0_req_ready_w) begin
          l0a0_dn_req_valid_c   = 1'b0;
          l0a0_core_req_ready_c = 1'b0;
        end else begin
          l0a0_dn_req_valid_c   = l0a0_rdq_room_c && c0_core_dmem_req_valid;
          l0a0_core_req_ready_c = l0a0_rdq_room_c && dn0_req_ready_c;
        end
      end

      // Slice 1 bus steering
      l0a1_dn_req_valid_c   = 1'b0;
      l0a1_core_req_ready_c = 1'b0;
      l0a1_core_rsp_valid_c = dn1_rsp_valid_c;
      l0a1_core_rsp_rdata_c = dn1_rsp_rdata_c;
      l0a1_core_rsp_fault_c = dn1_rsp_fault_c;
      l0a1_dn_rsp_ready_c   = c1_core_dmem_rsp_ready;

      if (l0a1_st_q == L0A_HIT_RSP) begin
        l0a1_dn_req_valid_c   = 1'b0;
        l0a1_core_req_ready_c = 1'b0;
        l0a1_core_rsp_valid_c = 1'b1;
        l0a1_core_rsp_rdata_c = l0a1_hit_rdata_q;
        l0a1_core_rsp_fault_c = 1'b0;
        l0a1_dn_rsp_ready_c   = 1'b0;
      end else if (l0a1_st_q == L0A_PROBE) begin
        if (l0a1_probe_hit_c) begin
          l0a1_dn_req_valid_c   = 1'b0;
          l0a1_core_req_ready_c = 1'b1;
        end else begin
          l0a1_dn_req_valid_c   = l0a1_rdq_room_c && c1_core_dmem_req_valid;
          l0a1_core_req_ready_c = l0a1_rdq_room_c && dn1_req_ready_c;
        end
      end else begin
        if (l0a1_can_probe_c && pod_l0_s1_req_ready_w) begin
          l0a1_dn_req_valid_c   = 1'b0;
          l0a1_core_req_ready_c = 1'b0;
        end else begin
          l0a1_dn_req_valid_c   = l0a1_rdq_room_c && c1_core_dmem_req_valid;
          l0a1_core_req_ready_c = l0a1_rdq_room_c && dn1_req_ready_c;
        end
      end
    end

    wire l0a0_dn_req_fire_c = !dcls_in_lockstep_c && !dcls_latched_fault_c && !dcls_bus_clamp_w &&
                              l0a0_dn_req_valid_c && dn0_req_ready_c;
    wire l0a0_dn_rsp_fire_c = !dcls_in_lockstep_c && !dcls_latched_fault_c &&
                              (l0a0_st_q != L0A_HIT_RSP) && dn0_rsp_valid_c && l0a0_dn_rsp_ready_c;
    wire l0a1_dn_req_fire_c = !dcls_in_lockstep_c && !dcls_latched_fault_c && !dcls_bus_clamp_w &&
                              l0a1_dn_req_valid_c && dn1_req_ready_c;
    wire l0a1_dn_rsp_fire_c = !dcls_in_lockstep_c && !dcls_latched_fault_c &&
                              (l0a1_st_q != L0A_HIT_RSP) && dn1_rsp_valid_c && l0a1_dn_rsp_ready_c;

    logic [511:0] l0a0_fbuf_next_c, l0a1_fbuf_next_c;
    logic [7:0]   l0a0_fmask_next_c, l0a1_fmask_next_c;
    logic [60:0]  l0a0_pop_addr_c, l0a1_pop_addr_c;
    logic         l0a0_pop_cache_c, l0a1_pop_cache_c;
    logic         l0a0_pop_poison_c, l0a1_pop_poison_c;

    assign l0a0_pop_addr_c   = l0a0_rdq_addr_q[l0a0_rdq_head_q];
    assign l0a0_pop_cache_c  = l0a0_rdq_iscache_q[l0a0_rdq_head_q];
    assign l0a0_pop_poison_c = l0a0_rdq_poison_q[l0a0_rdq_head_q];
    assign l0a1_pop_addr_c   = l0a1_rdq_addr_q[l0a1_rdq_head_q];
    assign l0a1_pop_cache_c  = l0a1_rdq_iscache_q[l0a1_rdq_head_q];
    assign l0a1_pop_poison_c = l0a1_rdq_poison_q[l0a1_rdq_head_q];

    always_comb begin : comb_l0a_fbuf
      l0a0_fbuf_next_c  = l0a0_fbuf_q;
      l0a0_fmask_next_c = l0a0_fbuf_mask_q;
      if (l0a0_dn_rsp_fire_c && l0a0_pop_cache_c && !dn0_rsp_fault_c) begin
        if (!l0a0_fbuf_v_q || (l0a0_fbuf_line_q != l0a0_pop_addr_c[60:3])) begin
          l0a0_fbuf_next_c  = 512'd0;
          l0a0_fmask_next_c = 8'h01 << l0a0_pop_addr_c[2:0];
        end else begin
          l0a0_fmask_next_c = l0a0_fbuf_mask_q | (8'h01 << l0a0_pop_addr_c[2:0]);
        end
        l0a0_fbuf_next_c[{l0a0_pop_addr_c[2:0], 6'd0} +: 64] = dn0_rsp_rdata_c;
      end

      l0a1_fbuf_next_c  = l0a1_fbuf_q;
      l0a1_fmask_next_c = l0a1_fbuf_mask_q;
      if (l0a1_dn_rsp_fire_c && l0a1_pop_cache_c && !dn1_rsp_fault_c) begin
        if (!l0a1_fbuf_v_q || (l0a1_fbuf_line_q != l0a1_pop_addr_c[60:3])) begin
          l0a1_fbuf_next_c  = 512'd0;
          l0a1_fmask_next_c = 8'h01 << l0a1_pop_addr_c[2:0];
        end else begin
          l0a1_fmask_next_c = l0a1_fbuf_mask_q | (8'h01 << l0a1_pop_addr_c[2:0]);
        end
        l0a1_fbuf_next_c[{l0a1_pop_addr_c[2:0], 6'd0} +: 64] = dn1_rsp_rdata_c;
      end
    end

    // Unreset bulk payload storage (clock-only always_ff for [RegisterHasNoReset])
    always_ff @(posedge clk) begin : ff_l0a_bulk_mem
      if (l0a0_dn_req_fire_c) begin
        l0a0_rdq_addr_q[l0a0_rdq_tail_q] <= c0_dmem_req_s.addr[63:3];
      end
      if (l0a1_dn_req_fire_c) begin
        l0a1_rdq_addr_q[l0a1_rdq_tail_q] <= c1_dmem_req_s.addr[63:3];
      end
      if (l0a0_dn_rsp_fire_c && l0a0_pop_cache_c && !dn0_rsp_fault_c) begin
        l0a0_fbuf_q <= l0a0_fbuf_next_c;
        if ((&l0a0_fmask_next_c) && l0a0_fbuf_v_q &&
            (l0a0_fbuf_line_q == l0a0_pop_addr_c[60:3]) &&
            !l0a0_fbuf_dirty_q && !l0a0_pop_poison_c && !l0a0_any_inv_c) begin
          l0a0_fill_data_q <= l0a0_fbuf_next_c;
        end
      end
      if (l0a1_dn_rsp_fire_c && l0a1_pop_cache_c && !dn1_rsp_fault_c) begin
        l0a1_fbuf_q <= l0a1_fbuf_next_c;
        if ((&l0a1_fmask_next_c) && l0a1_fbuf_v_q &&
            (l0a1_fbuf_line_q == l0a1_pop_addr_c[60:3]) &&
            !l0a1_fbuf_dirty_q && !l0a1_pop_poison_c && !l0a1_any_inv_c) begin
          l0a1_fill_data_q <= l0a1_fbuf_next_c;
        end
      end
    end

    // Compact resettable L0A control FSM
    always_ff @(posedge clk) begin : ff_l0a_ctl
      if (pod_rst_c) begin
        l0a0_st_q          <= L0A_IDLE;
        l0a0_forward_held_q <= 1'b0;
        l0a0_probe_addr_q  <= 64'd0;
        l0a0_hit_rdata_q   <= 64'd0;
        l0a0_miss_v_q      <= 1'b0;
        l0a0_miss_line_q   <= 58'd0;
        l0a0_dn_out_q      <= 7'd0;
        l0a0_rdq_head_q    <= '0;
        l0a0_rdq_tail_q    <= '0;
        l0a0_rdq_iscache_q <= '0;
        l0a0_rdq_poison_q  <= '0;
        l0a0_burst_act_q   <= 1'b0;
        l0a0_burst_rem_q   <= 3'd0;
        l0a0_fbuf_v_q      <= 1'b0;
        l0a0_fbuf_dirty_q  <= 1'b0;
        l0a0_fbuf_line_q   <= 58'd0;
        l0a0_fbuf_mask_q   <= 8'd0;
        l0a0_fill_pend_q   <= 1'b0;
        l0a0_fill_pa_q     <= 64'd0;

        l0a1_st_q          <= L0A_IDLE;
        l0a1_forward_held_q <= 1'b0;
        l0a1_probe_addr_q  <= 64'd0;
        l0a1_hit_rdata_q   <= 64'd0;
        l0a1_miss_v_q      <= 1'b0;
        l0a1_miss_line_q   <= 58'd0;
        l0a1_dn_out_q      <= 7'd0;
        l0a1_rdq_head_q    <= '0;
        l0a1_rdq_tail_q    <= '0;
        l0a1_rdq_iscache_q <= '0;
        l0a1_rdq_poison_q  <= '0;
        l0a1_burst_act_q   <= 1'b0;
        l0a1_burst_rem_q   <= 3'd0;
        l0a1_fbuf_v_q      <= 1'b0;
        l0a1_fbuf_dirty_q  <= 1'b0;
        l0a1_fbuf_line_q   <= 58'd0;
        l0a1_fbuf_mask_q   <= 8'd0;
        l0a1_fill_pend_q   <= 1'b0;
        l0a1_fill_pa_q     <= 64'd0;
      end else begin
        // Slice 0 L0A state machine
        if (dcls_in_lockstep_c || dcls_safe_fault_w) begin
          l0a0_st_q         <= L0A_IDLE;
          l0a0_forward_held_q <= 1'b0;
          l0a0_miss_v_q     <= 1'b0;
          l0a0_dn_out_q     <= 7'd0;
          l0a0_rdq_head_q   <= '0;
          l0a0_rdq_tail_q   <= '0;
          l0a0_rdq_poison_q <= '0;
          l0a0_burst_act_q  <= 1'b0;
          l0a0_burst_rem_q  <= 3'd0;
          l0a0_fbuf_v_q     <= 1'b0;
          l0a0_fbuf_dirty_q <= 1'b0;
          l0a0_fbuf_mask_q  <= 8'd0;
          l0a0_fill_pend_q  <= 1'b0;
        end else begin
          l0a0_forward_held_q <= l0a0_dn_req_valid_c && !dn0_req_ready_c;
          l0a0_dn_out_q <= l0a0_dn_out_q + {6'd0, l0a0_dn_req_fire_c} - {6'd0, l0a0_dn_rsp_fire_c};
          if (l0a0_dn_req_fire_c) begin
            l0a0_rdq_iscache_q[l0a0_rdq_tail_q] <= c0_is_cache_rd_c;
            l0a0_rdq_poison_q[l0a0_rdq_tail_q]  <= l0a0_any_inv_c;
            l0a0_rdq_tail_q                     <= l0a0_rdq_tail_q + L0A_RDQ_W'(1);
          end
          if (l0a0_any_inv_c) begin
            // P0-14: Poison all in-flight RDQ entries so pre-snoop beats cannot start a clean fill
            l0a0_rdq_poison_q <= '1;
          end
          if (l0a0_dn_rsp_fire_c) begin
            l0a0_rdq_head_q <= l0a0_rdq_head_q + L0A_RDQ_W'(1);
          end

          case (l0a0_st_q)
            L0A_IDLE: begin
              if (l0a0_can_probe_c && pod_l0_s0_req_ready_w) begin
                l0a0_st_q         <= L0A_PROBE;
                l0a0_probe_addr_q <= c0_dmem_req_s.addr;
              end
            end
            L0A_PROBE: begin
              if (l0a0_probe_hit_c) begin
                l0a0_hit_rdata_q <= pod_l0_s0_rsp_rdata_w;
                l0a0_st_q        <= L0A_HIT_RSP;
              end else begin
                l0a0_miss_v_q    <= 1'b1;
                l0a0_miss_line_q <= l0a0_probe_addr_q[63:6];
                l0a0_st_q        <= L0A_IDLE;
              end
            end
            L0A_HIT_RSP: begin
              if (c0_core_dmem_rsp_ready) begin
                l0a0_st_q <= L0A_IDLE;
              end
            end
            default: l0a0_st_q <= L0A_IDLE;
          endcase

          // Fill pulse auto-clears after 1 cycle
          l0a0_fill_pend_q <= 1'b0;
          if (l0a0_any_inv_c) begin
            l0a0_fbuf_v_q     <= 1'b0;
            l0a0_fbuf_mask_q  <= 8'd0;
            l0a0_fbuf_dirty_q <= 1'b1;
            l0a0_miss_v_q     <= 1'b0;
            // Track burst progress even on a same-cycle snoop so dirty stays sticky through the final beat
            if (l0a0_dn_rsp_fire_c && l0a0_pop_cache_c && !dn0_rsp_fault_c) begin
              if (!l0a0_burst_act_q || (l0a0_fbuf_line_q != l0a0_pop_addr_c[60:3])) begin
                l0a0_burst_act_q <= 1'b1;
                l0a0_burst_rem_q <= 3'd6;
                l0a0_fbuf_line_q <= l0a0_pop_addr_c[60:3];
              end else if (l0a0_burst_rem_q == 3'd0) begin
                l0a0_burst_act_q <= 1'b0;
              end else begin
                l0a0_burst_rem_q <= l0a0_burst_rem_q - 3'd1;
              end
            end
          end else if (l0a0_dn_rsp_fire_c && l0a0_pop_cache_c) begin
            if (dn0_rsp_fault_c) begin
              l0a0_burst_act_q  <= 1'b0;
              l0a0_burst_rem_q  <= 3'd0;
              l0a0_fbuf_v_q     <= 1'b0;
              l0a0_fbuf_mask_q  <= 8'd0;
              l0a0_fbuf_dirty_q <= 1'b0;
            end else if (!l0a0_burst_act_q || (l0a0_fbuf_line_q != l0a0_pop_addr_c[60:3])) begin
              l0a0_burst_act_q <= 1'b1;
              l0a0_burst_rem_q <= 3'd6;
              l0a0_fbuf_line_q <= l0a0_pop_addr_c[60:3];
              if (l0a0_pop_poison_c) begin
                // P0-14: Stale pre-snoop beat 0 MUST NOT reset fbuf_dirty_q!
                l0a0_fbuf_v_q     <= 1'b0;
                l0a0_fbuf_dirty_q <= 1'b1;
                l0a0_fbuf_mask_q  <= 8'd0;
              end else begin
                l0a0_fbuf_v_q     <= 1'b1;
                l0a0_fbuf_dirty_q <= 1'b0;
                l0a0_fbuf_mask_q  <= l0a0_fmask_next_c;
              end
            end else if (l0a0_fbuf_dirty_q || l0a0_pop_poison_c) begin
              // Keep fbuf_dirty_q sticky until the final beat of this dirtied burst retires!
              l0a0_fbuf_v_q    <= 1'b0;
              l0a0_fbuf_mask_q <= 8'd0;
              if (l0a0_burst_rem_q == 3'd0) begin
                l0a0_burst_act_q  <= 1'b0;
                l0a0_fbuf_dirty_q <= 1'b0;
              end else begin
                l0a0_burst_rem_q  <= l0a0_burst_rem_q - 3'd1;
                l0a0_fbuf_dirty_q <= 1'b1;
              end
            end else if ((&l0a0_fmask_next_c) && l0a0_fbuf_v_q) begin
              l0a0_fill_pend_q <= 1'b1;
              l0a0_fill_pa_q   <= {l0a0_fbuf_line_q, 6'd0};
              l0a0_fbuf_v_q    <= 1'b0;
              l0a0_fbuf_mask_q <= 8'd0;
              l0a0_burst_act_q <= 1'b0;
              l0a0_burst_rem_q <= 3'd0;
              l0a0_miss_v_q    <= 1'b0;
            end else begin
              l0a0_fbuf_mask_q <= l0a0_fmask_next_c;
              if (l0a0_burst_rem_q == 3'd0) begin
                l0a0_burst_act_q <= 1'b0;
                l0a0_fbuf_v_q    <= 1'b0;
                l0a0_fbuf_mask_q <= 8'd0;
              end else begin
                l0a0_burst_rem_q <= l0a0_burst_rem_q - 3'd1;
              end
            end
          end
        end

        // Slice 1 L0A state machine
        if (dcls_in_lockstep_c || dcls_safe_fault_w) begin
          l0a1_st_q         <= L0A_IDLE;
          l0a1_forward_held_q <= 1'b0;
          l0a1_miss_v_q     <= 1'b0;
          l0a1_dn_out_q     <= 7'd0;
          l0a1_rdq_head_q   <= '0;
          l0a1_rdq_tail_q   <= '0;
          l0a1_rdq_poison_q <= '0;
          l0a1_burst_act_q  <= 1'b0;
          l0a1_burst_rem_q  <= 3'd0;
          l0a1_fbuf_v_q     <= 1'b0;
          l0a1_fbuf_dirty_q <= 1'b0;
          l0a1_fbuf_mask_q  <= 8'd0;
          l0a1_fill_pend_q  <= 1'b0;
        end else begin
          l0a1_forward_held_q <= l0a1_dn_req_valid_c && !dn1_req_ready_c;
          l0a1_dn_out_q <= l0a1_dn_out_q + {6'd0, l0a1_dn_req_fire_c} - {6'd0, l0a1_dn_rsp_fire_c};
          if (l0a1_dn_req_fire_c) begin
            l0a1_rdq_iscache_q[l0a1_rdq_tail_q] <= c1_is_cache_rd_c;
            l0a1_rdq_poison_q[l0a1_rdq_tail_q]  <= l0a1_any_inv_c;
            l0a1_rdq_tail_q                     <= l0a1_rdq_tail_q + L0A_RDQ_W'(1);
          end
          if (l0a1_any_inv_c) begin
            l0a1_rdq_poison_q <= '1;
          end
          if (l0a1_dn_rsp_fire_c) begin
            l0a1_rdq_head_q <= l0a1_rdq_head_q + L0A_RDQ_W'(1);
          end

          case (l0a1_st_q)
            L0A_IDLE: begin
              if (l0a1_can_probe_c && pod_l0_s1_req_ready_w) begin
                l0a1_st_q         <= L0A_PROBE;
                l0a1_probe_addr_q <= c1_dmem_req_s.addr;
              end
            end
            L0A_PROBE: begin
              if (l0a1_probe_hit_c) begin
                l0a1_hit_rdata_q <= pod_l0_s1_rsp_rdata_w;
                l0a1_st_q        <= L0A_HIT_RSP;
              end else begin
                l0a1_miss_v_q    <= 1'b1;
                l0a1_miss_line_q <= l0a1_probe_addr_q[63:6];
                l0a1_st_q        <= L0A_IDLE;
              end
            end
            L0A_HIT_RSP: begin
              if (c1_core_dmem_rsp_ready) begin
                l0a1_st_q <= L0A_IDLE;
              end
            end
            default: l0a1_st_q <= L0A_IDLE;
          endcase

          l0a1_fill_pend_q <= 1'b0;
          if (l0a1_any_inv_c) begin
            l0a1_fbuf_v_q     <= 1'b0;
            l0a1_fbuf_mask_q  <= 8'd0;
            l0a1_fbuf_dirty_q <= 1'b1;
            l0a1_miss_v_q     <= 1'b0;
            if (l0a1_dn_rsp_fire_c && l0a1_pop_cache_c && !dn1_rsp_fault_c) begin
              if (!l0a1_burst_act_q || (l0a1_fbuf_line_q != l0a1_pop_addr_c[60:3])) begin
                l0a1_burst_act_q <= 1'b1;
                l0a1_burst_rem_q <= 3'd6;
                l0a1_fbuf_line_q <= l0a1_pop_addr_c[60:3];
              end else if (l0a1_burst_rem_q == 3'd0) begin
                l0a1_burst_act_q <= 1'b0;
              end else begin
                l0a1_burst_rem_q <= l0a1_burst_rem_q - 3'd1;
              end
            end
          end else if (l0a1_dn_rsp_fire_c && l0a1_pop_cache_c) begin
            if (dn1_rsp_fault_c) begin
              l0a1_burst_act_q  <= 1'b0;
              l0a1_burst_rem_q  <= 3'd0;
              l0a1_fbuf_v_q     <= 1'b0;
              l0a1_fbuf_mask_q  <= 8'd0;
              l0a1_fbuf_dirty_q <= 1'b0;
            end else if (!l0a1_burst_act_q || (l0a1_fbuf_line_q != l0a1_pop_addr_c[60:3])) begin
              l0a1_burst_act_q <= 1'b1;
              l0a1_burst_rem_q <= 3'd6;
              l0a1_fbuf_line_q <= l0a1_pop_addr_c[60:3];
              if (l0a1_pop_poison_c) begin
                l0a1_fbuf_v_q     <= 1'b0;
                l0a1_fbuf_dirty_q <= 1'b1;
                l0a1_fbuf_mask_q  <= 8'd0;
              end else begin
                l0a1_fbuf_v_q     <= 1'b1;
                l0a1_fbuf_dirty_q <= 1'b0;
                l0a1_fbuf_mask_q  <= l0a1_fmask_next_c;
              end
            end else if (l0a1_fbuf_dirty_q || l0a1_pop_poison_c) begin
              l0a1_fbuf_v_q    <= 1'b0;
              l0a1_fbuf_mask_q <= 8'd0;
              if (l0a1_burst_rem_q == 3'd0) begin
                l0a1_burst_act_q  <= 1'b0;
                l0a1_fbuf_dirty_q <= 1'b0;
              end else begin
                l0a1_burst_rem_q  <= l0a1_burst_rem_q - 3'd1;
                l0a1_fbuf_dirty_q <= 1'b1;
              end
            end else if ((&l0a1_fmask_next_c) && l0a1_fbuf_v_q) begin
              l0a1_fill_pend_q <= 1'b1;
              l0a1_fill_pa_q   <= {l0a1_fbuf_line_q, 6'd0};
              l0a1_fbuf_v_q    <= 1'b0;
              l0a1_fbuf_mask_q <= 8'd0;
              l0a1_burst_act_q <= 1'b0;
              l0a1_burst_rem_q <= 3'd0;
              l0a1_miss_v_q    <= 1'b0;
            end else begin
              l0a1_fbuf_mask_q <= l0a1_fmask_next_c;
              if (l0a1_burst_rem_q == 3'd0) begin
                l0a1_burst_act_q <= 1'b0;
                l0a1_fbuf_v_q    <= 1'b0;
                l0a1_fbuf_mask_q <= 8'd0;
              end else begin
                l0a1_burst_rem_q <= l0a1_burst_rem_q - 3'd1;
              end
            end
          end
        end
      end
    end

    assign l0a_busy_c = (l0a0_st_q != L0A_IDLE) || (l0a1_st_q != L0A_IDLE) ||
                        l0a0_forward_held_q || l0a1_forward_held_q ||
                        (l0a0_dn_out_q != 7'd0) || (l0a1_dn_out_q != 7'd0) ||
                        l0a0_fill_pend_q || l0a1_fill_pend_q;

    if (ENABLE_TMA_PMU) begin : g_pod_tma_pmu
      logic [31:0] pod_tma_q [0:7];
      always_ff @(posedge clk) begin : ff_pod_tma_pmu
        if (pod_rst_c) begin
          for (int unsigned i = 0; i < 8; i++) pod_tma_q[i] <= 32'd0;
        end else if (!dcls_in_lockstep_c) begin
          if (!l0a0_rdq_room_c && c0_core_dmem_req_valid) begin
            pod_tma_q[0] <= pod_tma_q[0] + 32'd1;
          end
          if (l0a0_st_q == L0A_PROBE) begin
            if (l0a0_probe_hit_c) begin
              pod_tma_q[1] <= pod_tma_q[1] + 32'd1;
            end else begin
              pod_tma_q[2] <= pod_tma_q[2] + 32'd1;
              pod_tma_q[3] <= pod_tma_q[3] + 32'd1;
            end
          end else if (pod_l0_s0_conflict_w) begin
            pod_tma_q[3] <= pod_tma_q[3] + 32'd1;
          end
          if (c0_donor_master_en_c && ((~(&c0_m_room0_c)) || (~(&c0_m_room1_c)))) begin
            pod_tma_q[4] <= pod_tma_q[4] + 32'd1;
          end
          if (c0_donor_master_en_c && ((|c0_m_wu_valid_w) || (|c0_m_wb_valid_c))) begin
            pod_tma_q[5] <= pod_tma_q[5] + 32'd1;
          end
          if (c0_donor_master_en_c && (|(c0_m_redir_valid_c & c0_m_redir_ack_w))) begin
            pod_tma_q[6] <= pod_tma_q[6] + 32'd1;
          end
          if (32'(l0a0_dn_out_q) > pod_tma_q[7]) begin
            pod_tma_q[7] <= 32'(l0a0_dn_out_q);
          end
        end
      end
      always_comb begin : comb_pack_pod_tma
        for (int unsigned i = 0; i < 8; i++) begin
          o_pod_tma_pmu_flat_o[i*32 +: 32] = pod_tma_q[i];
        end
      end
    end else begin : g_no_pod_tma_pmu
      assign o_pod_tma_pmu_flat_o = '0;
    end

    /* verilator lint_off UNUSEDSIGNAL */
    wire _unused_true_pod_c = &{1'b0, pod_steer_en_i, pod_dbg_reg_idx_i,
                                pod_l0_s0_req_hit_w, pod_l0_s1_req_hit_w,
                                pod_l0_s0_conflict_w, pod_l0_s1_conflict_w,
                                pod_l0_s0_to_xbar_valid_w, pod_l0_s0_to_xbar_pa_w,
                                pod_l0_s1_to_xbar_valid_w, pod_l0_s1_to_xbar_pa_w,
                                pod_l0_s0_fill_acc_w, pod_l0_s1_fill_acc_w,
                                pod_l0_dual_bank_hit_w,
                                pod_s0_dbg_reg_w, pod_s1_dbg_reg_w,
                                pod_co_steered_cnt_q, pod_local_bypass_cnt_q,
                                pod_remote_stall_cnt_q, pod_lsq_fwd_cnt_q,
                                pod_lsq_stall_cnt_q, pod_s0_halted_q, pod_s1_halted_q};
    /* verilator lint_on UNUSEDSIGNAL */
  end else begin : g_legacy_pod_engine
    // Tie off True-Pod L0A wires when running legacy engine (TRUE_POD_EN == 0)
    assign l0a0_dn_req_valid_c   = 1'b0;
    assign l0a1_dn_req_valid_c   = 1'b0;
    assign l0a0_core_req_ready_c = 1'b0;
    assign l0a1_core_req_ready_c = 1'b0;
    assign l0a0_core_rsp_valid_c = 1'b0;
    assign l0a1_core_rsp_valid_c = 1'b0;
    assign l0a0_core_rsp_rdata_c = 64'd0;
    assign l0a1_core_rsp_rdata_c = 64'd0;
    assign l0a0_core_rsp_fault_c = 1'b0;
    assign l0a1_core_rsp_fault_c = 1'b0;
    assign l0a0_dn_rsp_ready_c   = 1'b0;
    assign l0a1_dn_rsp_ready_c   = 1'b0;
    assign l0a0_l0_req_valid_c   = 1'b0;
    assign l0a1_l0_req_valid_c   = 1'b0;
    assign l0a0_l0_req_pa_c      = 64'd0;
    assign l0a1_l0_req_pa_c      = 64'd0;
    assign l0a0_l0_fill_valid_c  = 1'b0;
    assign l0a1_l0_fill_valid_c  = 1'b0;
    assign l0a0_l0_fill_pa_c     = 64'd0;
    assign l0a1_l0_fill_pa_c     = 64'd0;
    assign l0a0_l0_fill_data_c   = 512'd0;
    assign l0a1_l0_fill_data_c   = 512'd0;
    assign l0a_busy_c            = 1'b0;
    assign o_pod_tma_pmu_flat_o  = '0;

  // -------------------------------------------------------------------------
  // Pure Combinational RV64IM Decode, ALU, Branch & Byte-Lane Helpers
  // -------------------------------------------------------------------------
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [63:0] pod_imm_i(input logic [31:0] insn);
    pod_imm_i = {{52{insn[31]}}, insn[31:20]};
  endfunction

  function automatic logic [63:0] pod_imm_s(input logic [31:0] insn);
    pod_imm_s = {{52{insn[31]}}, insn[31:25], insn[11:7]};
  endfunction

  function automatic logic [63:0] pod_imm_b(input logic [31:0] insn);
    pod_imm_b = {{51{insn[31]}}, insn[31], insn[7], insn[30:25], insn[11:8], 1'b0};
  endfunction

  function automatic logic [63:0] pod_imm_u(input logic [31:0] insn);
    pod_imm_u = {{32{insn[31]}}, insn[31:12], 12'd0};
  endfunction

  function automatic logic [63:0] pod_imm_j(input logic [31:0] insn);
    pod_imm_j = {{43{insn[31]}}, insn[31], insn[19:12], insn[20], insn[30:21], 1'b0};
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  function automatic logic [7:0] pod_byte_mask(input logic [1:0] sz, input logic [2:0] off);
    case (sz)
      2'd0:    pod_byte_mask = 8'h01 << off;
      2'd1:    pod_byte_mask = 8'h03 << off;
      2'd2:    pod_byte_mask = 8'h0F << off;
      default: pod_byte_mask = 8'hFF;
    endcase
  endfunction

  function automatic logic [63:0] pod_ld_extract(
      input logic [63:0] word64,
      input logic [2:0]  f3,
      input logic [2:0]  off
  );
    logic [63:0] sh_v;
    sh_v = word64 >> {off, 3'b000};
    case (f3)
      3'd0:    pod_ld_extract = {{56{sh_v[7]}},  sh_v[7:0]};    // LB
      3'd1:    pod_ld_extract = {{48{sh_v[15]}}, sh_v[15:0]};   // LH
      3'd2:    pod_ld_extract = {{32{sh_v[31]}}, sh_v[31:0]};   // LW
      3'd3:    pod_ld_extract = sh_v;                           // LD
      3'd4:    pod_ld_extract = {56'd0, sh_v[7:0]};             // LBU
      3'd5:    pod_ld_extract = {48'd0, sh_v[15:0]};            // LHU
      3'd6:    pod_ld_extract = {32'd0, sh_v[31:0]};            // LWU
      default: pod_ld_extract = sh_v;
    endcase
  endfunction

  function automatic logic pod_br_eval(
      input logic [2:0]  f3,
      input logic [63:0] v1,
      input logic [63:0] v2
  );
    case (f3)
      3'd0:    pod_br_eval = (v1 == v2);
      3'd1:    pod_br_eval = (v1 != v2);
      3'd4:    pod_br_eval = ($signed(v1) <  $signed(v2));
      3'd5:    pod_br_eval = ($signed(v1) >= $signed(v2));
      3'd6:    pod_br_eval = (v1 <  v2);
      3'd7:    pod_br_eval = (v1 >= v2);
      default: pod_br_eval = 1'b0;
    endcase
  endfunction

  function automatic logic [63:0] pod_alu_eval(
      input logic [31:0] insn,
      input logic [63:0] pc,
      input logic [63:0] v1,
      input logic [63:0] v2,
      input logic        hart_id
  );
    logic [6:0]  op_v;
    logic [2:0]  f3_v;
    logic [6:0]  f7_v;
    logic [63:0] imm_v;
    logic [31:0] w32_v;
    op_v  = insn[6:0];
    f3_v  = insn[14:12];
    f7_v  = insn[31:25];
    imm_v = pod_imm_i(insn);
    w32_v = 32'd0;
    pod_alu_eval = 64'd0;

    case (op_v)
      7'h37: pod_alu_eval = pod_imm_u(insn);                                  // LUI
      7'h17: pod_alu_eval = pc + pod_imm_u(insn);                             // AUIPC
      7'h6F, 7'h67: pod_alu_eval = pc + 64'd4;                                // JAL / JALR
      7'h13: begin                                                            // OP-IMM
        case (f3_v)
          3'd0: pod_alu_eval = v1 + imm_v;
          3'd2: pod_alu_eval = ($signed(v1) < $signed(imm_v)) ? 64'd1 : 64'd0;
          3'd3: pod_alu_eval = (v1 < imm_v) ? 64'd1 : 64'd0;
          3'd4: pod_alu_eval = v1 ^ imm_v;
          3'd6: pod_alu_eval = v1 | imm_v;
          3'd7: pod_alu_eval = v1 & imm_v;
          3'd1: pod_alu_eval = v1 << insn[25:20];
          3'd5: pod_alu_eval = insn[30] ? ($signed(v1) >>> insn[25:20]) : (v1 >> insn[25:20]);
          default: pod_alu_eval = 64'd0;
        endcase
      end
      7'h1B: begin                                                            // OP-IMM-32
        case (f3_v)
          3'd0: w32_v = v1[31:0] + imm_v[31:0];
          3'd1: w32_v = v1[31:0] << insn[24:20];
          3'd5: w32_v = insn[30] ? ($signed(v1[31:0]) >>> insn[24:20]) : (v1[31:0] >> insn[24:20]);
          default: w32_v = 32'd0;
        endcase
        pod_alu_eval = {{32{w32_v[31]}}, w32_v};
      end
      7'h33: begin                                                            // OP (RV64IM)
        if (f7_v == 7'h01 && f3_v == 3'd0) begin
          pod_alu_eval = v1 * v2;                                             // MUL
        end else begin
          case (f3_v)
            3'd0: pod_alu_eval = insn[30] ? (v1 - v2) : (v1 + v2);
            3'd1: pod_alu_eval = v1 << v2[5:0];
            3'd2: pod_alu_eval = ($signed(v1) < $signed(v2)) ? 64'd1 : 64'd0;
            3'd3: pod_alu_eval = (v1 < v2) ? 64'd1 : 64'd0;
            3'd4: pod_alu_eval = v1 ^ v2;
            3'd5: pod_alu_eval = insn[30] ? ($signed(v1) >>> v2[5:0]) : (v1 >> v2[5:0]);
            3'd6: pod_alu_eval = v1 | v2;
            3'd7: pod_alu_eval = v1 & v2;
            default: pod_alu_eval = 64'd0;
          endcase
        end
      end
      7'h3B: begin                                                            // OP-32
        case (f3_v)
          3'd0: w32_v = insn[30] ? (v1[31:0] - v2[31:0]) : (v1[31:0] + v2[31:0]);
          3'd1: w32_v = v1[31:0] << v2[4:0];
          3'd5: w32_v = insn[30] ? ($signed(v1[31:0]) >>> v2[4:0]) : (v1[31:0] >> v2[4:0]);
          default: w32_v = 32'd0;
        endcase
        pod_alu_eval = {{32{w32_v[31]}}, w32_v};
      end
      7'h73: begin                                                            // CSRRS mhartid
        if (insn[31:20] == 12'hF14) pod_alu_eval = {63'd0, hart_id};
        else                        pod_alu_eval = 64'd0;
      end
      default: pod_alu_eval = 64'd0;
    endcase
  endfunction

  // -------------------------------------------------------------------------
  // Pod Architectural State, Fetch Queues, Steering & Joint LSQ Bridge State
  // -------------------------------------------------------------------------
  typedef enum logic [2:0] {
    POD_LD_IDLE     = 3'd0,
    POD_LD_RETRY    = 3'd1,
    POD_LD_WAIT_L0  = 3'd2,
    POD_LD_REFILL   = 3'd3,
    POD_LD_UNCACHED = 3'd4,
    POD_LD_DONE     = 3'd5
  } pod_ld_st_e;

  typedef enum logic [1:0] {
    POD_DM_IDLE = 2'd0,
    POD_DM_REQ  = 2'd1,
    POD_DM_RSP  = 2'd2
  } pod_dm_st_e;

  // Bulk unreset arrays (clock-only always_ff for Slang [RegisterHasNoReset]!)
  logic [63:0]  pod_s0_rf_q    [0:31];
  logic [63:0]  pod_s1_rf_q    [0:31];
  logic [31:0]  pod_s0_fq_q    [0:POD_FQ_N-1];
  logic [31:0]  pod_s1_fq_q    [0:POD_FQ_N-1];
  logic [63:0]  pod_sq_addr_q  [0:POD_SQ_N-1];
  logic [63:0]  pod_sq_wdata_q [0:POD_SQ_N-1];
  logic [7:0]   pod_sq_wstrb_q [0:POD_SQ_N-1];
  /* verilator lint_off UNUSEDSIGNAL */
  logic [7:0]   pod_sq_seq_q   [0:POD_SQ_N-1];
  /* verilator lint_on UNUSEDSIGNAL */
  logic         pod_sq_slice_q [0:POD_SQ_N-1];
  logic [511:0] pod_s0_fbuf_q;
  logic [511:0] pod_s1_fbuf_q;

  // Compact resettable architectural & control registers
  logic [31:0]  pod_s0_rf_valid_q, pod_s1_rf_valid_q;
  logic [2:0]   pod_s0_fq_head_q, pod_s0_fq_tail_q;
  logic [3:0]   pod_s0_fq_cnt_q;
  logic [2:0]   pod_s1_fq_head_q, pod_s1_fq_tail_q;
  logic [3:0]   pod_s1_fq_cnt_q;

  logic [63:0]  pod_s0_if_pc_q, pod_s1_if_pc_q;
  logic         pod_s0_if_pend_q, pod_s1_if_pend_q;
  logic         pod_s0_if_kill_q, pod_s1_if_kill_q;
  logic         pod_prev_fused_q;
  logic         pod_prev_trans_q;

  // Producer-Consumer Co-Steering state (`pod_steer_c`)
  logic [31:0]  rd_slice_q;     // Last-writer slice per GPR (0 = Slice 0, 1 = Slice 1)
  logic [31:0]  rd_fresh_q;     // 1-cycle pod-ring freshness (0-cyc local vs 1-cyc peer)
  logic         steer_rr_q;     // Alternating tie-break for independent ops
  logic [7:0]   pod_global_seq_q;

  // Joint Cross-Slice LSQ Bridge (`pod_lsq_bridge`) control registers
  logic [2:0]   pod_sq_head_q, pod_sq_tail_q;
  logic [3:0]   pod_sq_cnt_q;
  logic         pod_sq_draining_q;
  logic         pod_sq_drain_slice_q;

  // Per-slice Load completion & DMEM refill/drain FSMs
  pod_ld_st_e   pod_ld0_st_q, pod_ld1_st_q;
  logic [63:0]  pod_ld0_addr_q, pod_ld1_addr_q;
  logic [2:0]   pod_ld0_beat_q, pod_ld1_beat_q;
  logic [63:0]  pod_ld0_saved_q, pod_ld1_saved_q;
  logic         pod_ld0_refill_dirty_q, pod_ld1_refill_dirty_q;

  // Frozen bundle snapshot while waiting on 1-2 Tile-L0 / refill loads (prevents
  // newly arriving fetch instructions or rd_fresh_q clearing from mutating an in-flight bundle)
  logic [2:0]           pod_f_hold_n_q;
  logic [POD_MAX_W-1:0] pod_f_hold_slice_q;
  logic [2:0]           pod_f_hold_co_q;
  logic [2:0]           pod_f_hold_lb_q;
  logic [1:0]           pod_s0_hold_n_q, pod_s1_hold_n_q;

  pod_dm_st_e   pod_dm0_st_q, pod_dm1_st_q;
  logic         pod_dm0_for_sq_q, pod_dm1_for_sq_q;
  logic         pod_dm0_we_q, pod_dm1_we_q;
  logic [63:0]  pod_dm0_addr_q, pod_dm1_addr_q;
  logic [7:0]   pod_dm0_wstrb_q, pod_dm1_wstrb_q;
  logic [63:0]  pod_dm0_wdata_q, pod_dm1_wdata_q;

  // Architectural GPR readback (x0 always hardwired 0)
  assign pod_s0_dbg_reg_w = ((pod_dbg_reg_idx_i != 5'd0) && pod_s0_rf_valid_q[pod_dbg_reg_idx_i])
                            ? pod_s0_rf_q[pod_dbg_reg_idx_i] : 64'd0;
  assign pod_s1_dbg_reg_w = ((pod_dbg_reg_idx_i != 5'd0) && pod_s1_rf_valid_q[pod_dbg_reg_idx_i])
                            ? pod_s1_rf_q[pod_dbg_reg_idx_i] : 64'd0;

  // Helper RF readers
  function automatic logic [63:0] pod_rf0_rd(input logic [4:0] r);
    pod_rf0_rd = ((r != 5'd0) && pod_s0_rf_valid_q[r]) ? pod_s0_rf_q[r] : 64'd0;
  endfunction

  function automatic logic [63:0] pod_rf1_rd(input logic [4:0] r);
    pod_rf1_rd = ((r != 5'd0) && pod_s1_rf_valid_q[r]) ? pod_s1_rf_q[r] : 64'd0;
  endfunction

  // Downstream DMEM bus handshakes seen by the Pod engine
  wire        pod_c0_dmem_req_ready_c = coh_xbar_en_i ? xbar_c0_dmem_req_ready : c0_dmem_req_ready_i;
  wire        pod_c0_dmem_rsp_valid_c = coh_xbar_en_i ? xbar_c0_dmem_rsp_valid : c0_dmem_rsp_valid_i;
  wire [63:0] pod_c0_dmem_rsp_rdata_c = coh_xbar_en_i ? xbar_c0_dmem_rsp_rdata : c0_dmem_rsp_rdata_i;
  wire        pod_c1_dmem_req_ready_c = coh_xbar_en_i ? xbar_c1_dmem_req_ready : c1_dmem_req_ready_i;
  wire        pod_c1_dmem_rsp_valid_c = coh_xbar_en_i ? xbar_c1_dmem_rsp_valid : c1_dmem_rsp_valid_i;
  wire [63:0] pod_c1_dmem_rsp_rdata_c = coh_xbar_en_i ? xbar_c1_dmem_rsp_rdata : c1_dmem_rsp_rdata_i;

  // Busy flags exported to u_fusion: guarantees all buffered stores, active
  // memory beats, and in-flight fetches drain before FUSE or SPLIT completes!
  assign pod_s0_busy_c = (pod_sq_cnt_q != 4'd0) || (pod_dm0_st_q != POD_DM_IDLE) || pod_s0_if_pend_q;
  assign pod_s1_busy_c = (pod_sq_cnt_q != 4'd0) || (pod_dm1_st_q != POD_DM_IDLE) || pod_s1_if_pend_q;

  // -------------------------------------------------------------------------
  // Combinational Decode, Producer-Consumer Co-Steering (`pod_steer_c`),
  // Joint Cross-Slice LSQ Disambiguation (`pod_lsq_bridge`) & Commit Plan
  // -------------------------------------------------------------------------
  // Fused-mode evaluated bundle signals (up to POD_MAX_W = 2 or 4 ops/cycle)
  logic [2:0]  f_n_c;
  logic        f_commit_now_c;
  logic        f_hold_start_c;
  logic        f_br_taken_c;
  logic [63:0] f_next_pc_c;
  logic        f_halted_c;
  logic        f_trap_c;
  logic        f_remote_stall_c;
  logic [2:0]  f_co_steer_add_c;
  logic [2:0]  f_local_byp_add_c;
  logic [1:0]  f_lsq_fwd_add_c;
  logic        f_lsq_stall_c;
  logic        f_slice_c       [0:POD_MAX_W-1];
  logic        f_reg_we_c      [0:POD_MAX_W-1];
  logic [4:0]  f_rd_c          [0:POD_MAX_W-1];
  logic [63:0] f_res_c         [0:POD_MAX_W-1];
  logic        f_is_ld_c       [0:POD_MAX_W-1];
  logic        f_is_st_c       [0:POD_MAX_W-1];
  logic [63:0] f_mem_addr_c    [0:POD_MAX_W-1];
  logic [63:0] f_st_wdata_c    [0:POD_MAX_W-1];
  logic [7:0]  f_st_wstrb_c    [0:POD_MAX_W-1];
  logic [2:0]  f_mem_f3_c      [0:POD_MAX_W-1];
  logic        f_ld0_need_c, f_ld1_need_c;
  logic [63:0] f_ld0_addr_c, f_ld1_addr_c;
  logic [1:0]  f_ld0_lane_c, f_ld1_lane_c;

  // Split-mode evaluated bundle signals (Slice 0 & Slice 1 independent, POD_W each)
  logic [1:0]  s0_n_c, s1_n_c;
  logic        s0_commit_now_c, s1_commit_now_c;
  logic        s0_hold_start_c, s1_hold_start_c;
  logic        s0_br_taken_c,   s1_br_taken_c;
  logic [63:0] s0_next_pc_c,    s1_next_pc_c;
  logic        s0_halted_c,     s1_halted_c;
  logic        s0_lsq_fwd_c,    s1_lsq_fwd_c;
  logic        s0_lsq_stall_c,  s1_lsq_stall_c;
  logic        s0_reg_we_c [0:POD_W-1], s1_reg_we_c [0:POD_W-1];
  logic [4:0]  s0_rd_c     [0:POD_W-1], s1_rd_c     [0:POD_W-1];
  logic [63:0] s0_res_c    [0:POD_W-1], s1_res_c    [0:POD_W-1];
  logic        s0_is_ld_c  [0:POD_W-1], s1_is_ld_c  [0:POD_W-1];
  logic        s0_is_st_c  [0:POD_W-1], s1_is_st_c  [0:POD_W-1];
  logic [63:0] s0_maddr_c  [0:POD_W-1], s1_maddr_c  [0:POD_W-1];
  logic [63:0] s0_swdata_c [0:POD_W-1], s1_swdata_c [0:POD_W-1];
  logic [7:0]  s0_swstrb_c [0:POD_W-1], s1_swstrb_c [0:POD_W-1];
  logic [2:0]  s0_mf3_c    [0:POD_W-1], s1_mf3_c    [0:POD_W-1];
  logic        s0_ld_need_c, s1_ld_need_c;
  logic [63:0] s0_ld_addr_c, s1_ld_addr_c;
  logic        s0_ld_lane_c, s1_ld_lane_c;

  // Load slot completion availability on the current cycle
  wire pod_dm0_rsp_fire_c = (pod_dm0_st_q == POD_DM_RSP) && pod_c0_dmem_rsp_valid_c;
  wire pod_dm1_rsp_fire_c = (pod_dm1_st_q == POD_DM_RSP) && pod_c1_dmem_rsp_valid_c;

  wire pod_ld0_snoop_hit_c = (pod_l0_s1_wr_valid_c && (pod_l0_s1_wr_pa_c[63:6] == pod_ld0_addr_q[63:6])) ||
                             (coh_xbar_en_i && xbar_c0_snoop_valid &&
                              (xbar_c0_snoop_all || (xbar_c0_snoop_addr[63:6] == pod_ld0_addr_q[63:6])));
  wire pod_ld1_snoop_hit_c = (pod_l0_s0_wr_valid_c && (pod_l0_s0_wr_pa_c[63:6] == pod_ld1_addr_q[63:6])) ||
                             (coh_xbar_en_i && xbar_c1_snoop_valid &&
                              (xbar_c1_snoop_all || (xbar_c1_snoop_addr[63:6] == pod_ld1_addr_q[63:6])));

  wire pod_ld0_refill_done_c = (pod_ld0_st_q == POD_LD_REFILL) && pod_dm0_rsp_fire_c &&
                               !pod_dm0_for_sq_q && (pod_ld0_beat_q == 3'd7) &&
                               !pod_ld0_refill_dirty_q;
  wire pod_ld1_refill_done_c = (pod_ld1_st_q == POD_LD_REFILL) && pod_dm1_rsp_fire_c &&
                               !pod_dm1_for_sq_q && (pod_ld1_beat_q == 3'd7) &&
                               !pod_ld1_refill_dirty_q;
  wire pod_ld0_unc_done_c    = (pod_ld0_st_q == POD_LD_UNCACHED) && pod_dm0_rsp_fire_c && !pod_dm0_for_sq_q;
  wire pod_ld1_unc_done_c    = (pod_ld1_st_q == POD_LD_UNCACHED) && pod_dm1_rsp_fire_c && !pod_dm1_for_sq_q;

  wire pod_ld0_ready_now_c   = (pod_ld0_st_q == POD_LD_IDLE) || (pod_ld0_st_q == POD_LD_DONE) ||
                               ((pod_ld0_st_q == POD_LD_WAIT_L0) && pod_l0_s0_rsp_valid_w) ||
                               pod_ld0_refill_done_c || pod_ld0_unc_done_c;
  wire pod_ld1_ready_now_c   = (pod_ld1_st_q == POD_LD_IDLE) || (pod_ld1_st_q == POD_LD_DONE) ||
                               ((pod_ld1_st_q == POD_LD_WAIT_L0) && pod_l0_s1_rsp_valid_w) ||
                               pod_ld1_refill_done_c || pod_ld1_unc_done_c;

  // Reconstructed 512b refill lines on beat 7 completion
  logic [511:0] pod_s0_fbuf_next_c, pod_s1_fbuf_next_c;
  always_comb begin : pod_fbuf_comb
    pod_s0_fbuf_next_c = pod_s0_fbuf_q;
    pod_s1_fbuf_next_c = pod_s1_fbuf_q;
    if (pod_dm0_rsp_fire_c && !pod_dm0_for_sq_q && (pod_ld0_st_q == POD_LD_REFILL)) begin
      pod_s0_fbuf_next_c[{pod_ld0_beat_q, 6'd0} +: 64] = pod_c0_dmem_rsp_rdata_c;
    end
    if (pod_dm1_rsp_fire_c && !pod_dm1_for_sq_q && (pod_ld1_st_q == POD_LD_REFILL)) begin
      pod_s1_fbuf_next_c[{pod_ld1_beat_q, 6'd0} +: 64] = pod_c1_dmem_rsp_rdata_c;
    end
  end

  // Resolved 64-bit doublewords for held Load Slot 0 & Slot 1
  logic [63:0] pod_ld0_word_c, pod_ld1_word_c;
  always_comb begin : pod_ld_word_comb
    if (pod_ld0_st_q == POD_LD_DONE)          pod_ld0_word_c = pod_ld0_saved_q;
    else if (pod_ld0_st_q == POD_LD_WAIT_L0)  pod_ld0_word_c = pod_l0_s0_rsp_rdata_w;
    else if (pod_ld0_st_q == POD_LD_UNCACHED) pod_ld0_word_c = pod_c0_dmem_rsp_rdata_c;
    else                                      pod_ld0_word_c = pod_s0_fbuf_next_c[{pod_ld0_addr_q[5:3], 6'd0} +: 64];

    if (pod_ld1_st_q == POD_LD_DONE)          pod_ld1_word_c = pod_ld1_saved_q;
    else if (pod_ld1_st_q == POD_LD_WAIT_L0)  pod_ld1_word_c = pod_l0_s1_rsp_rdata_w;
    else if (pod_ld1_st_q == POD_LD_UNCACHED) pod_ld1_word_c = pod_c1_dmem_rsp_rdata_c;
    else                                      pod_ld1_word_c = pod_s1_fbuf_next_c[{pod_ld1_addr_q[5:3], 6'd0} +: 64];
  end

  wire pod_f_holding_c = (pod_ld0_st_q != POD_LD_IDLE) || (pod_ld1_st_q != POD_LD_IDLE);

  // -------------------------------------------------------------------------
  // Fused-Mode (`FS_FUSED_RUN`) Producer-Consumer Co-Steering (`pod_steer_c`)
  // + Joint Cross-Slice LSQ Bridge (`pod_lsq_bridge`) Evaluation
  // -------------------------------------------------------------------------
  always_comb begin : pod_steer_c
    logic [31:0] insn_v;
    logic [63:0] pc_v, v1_v, v2_v, ea_v;
    logic [6:0]  op_v;
    logic [4:0]  rd_v, rs1_v, rs2_v;
    logic [2:0]  f3_v;
    logic        u_rs1_v, u_rs2_v, we_v, is_ld_v, is_st_v, is_br_v, is_jal_v, is_jalr_v;
    logic        is_fence_v, is_trap_v, is_sys_v;
    logic        stop_v;
    logic [31:0] wr_mask_v;
    logic [1:0]  s0_cnt_v, s1_cnt_v;
    logic        s0_mem_v, s1_mem_v;
    logic [2:0]  st_alloc_v;
    logic        f1_v, f2_v, sl1_v, sl2_v, chosen_sl_v;
    logic        co_st_v, loc_byp_v;
    logic [7:0]  ld_m_v, fwd_m_v;
    logic [63:0] fwd_d_v;
    logic        any_ovl_v, full_fwd_v, part_stl_v, fwd_used_v;
    logic [2:0]  sq_idx_v;

    f_n_c             = 3'd0;
    f_commit_now_c    = 1'b0;
    f_hold_start_c    = 1'b0;
    f_br_taken_c      = 1'b0;
    f_next_pc_c       = pod_s0_pc_q;
    f_halted_c        = 1'b0;
    f_trap_c          = 1'b0;
    f_remote_stall_c  = 1'b0;
    f_co_steer_add_c  = 3'd0;
    f_local_byp_add_c = 3'd0;
    f_lsq_fwd_add_c   = 2'd0;
    f_lsq_stall_c     = 1'b0;
    f_ld0_need_c      = 1'b0;
    f_ld1_need_c      = 1'b0;
    f_ld0_addr_c      = 64'd0;
    f_ld1_addr_c      = 64'd0;
    f_ld0_lane_c      = 2'd0;
    f_ld1_lane_c      = 2'd0;

    for (int unsigned k = 0; k < POD_MAX_W; k++) begin
      f_slice_c[k]    = 1'b0;
      f_reg_we_c[k]   = 1'b0;
      f_rd_c[k]       = 5'd0;
      f_res_c[k]      = 64'd0;
      f_is_ld_c[k]    = 1'b0;
      f_is_st_c[k]    = 1'b0;
      f_mem_addr_c[k] = 64'd0;
      f_st_wdata_c[k] = 64'd0;
      f_st_wstrb_c[k] = 8'd0;
      f_mem_f3_c[k]   = 3'd0;
    end

    stop_v      = 1'b0;
    wr_mask_v   = 32'd0;
    s0_cnt_v    = 2'd0;
    s1_cnt_v    = 2'd0;
    s0_mem_v    = 1'b0;
    s1_mem_v    = 1'b0;
    st_alloc_v  = 3'd0;
    insn_v      = 32'd0;
    pc_v        = 64'd0;
    v1_v        = 64'd0;
    v2_v        = 64'd0;
    ea_v        = 64'd0;
    op_v        = 7'd0;
    rd_v        = 5'd0;
    rs1_v       = 5'd0;
    rs2_v       = 5'd0;
    f3_v        = 3'd0;
    u_rs1_v     = 1'b0;
    u_rs2_v     = 1'b0;
    we_v        = 1'b0;
    is_ld_v     = 1'b0;
    is_st_v     = 1'b0;
    is_br_v     = 1'b0;
    is_jal_v    = 1'b0;
    is_jalr_v   = 1'b0;
    is_fence_v  = 1'b0;
    is_trap_v   = 1'b0;
    is_sys_v    = 1'b0;
    f1_v        = 1'b0;
    f2_v        = 1'b0;
    sl1_v       = 1'b0;
    sl2_v       = 1'b0;
    chosen_sl_v = 1'b0;
    co_st_v     = 1'b0;
    loc_byp_v   = 1'b0;
    ld_m_v      = 8'd0;
    fwd_m_v     = 8'd0;
    fwd_d_v     = 64'd0;
    any_ovl_v   = 1'b0;
    full_fwd_v  = 1'b0;
    part_stl_v  = 1'b0;
    fwd_used_v  = 1'b0;
    sq_idx_v    = 3'd0;

    if (pod_exec_en_i && fusion_active && !pod_s0_halted_q && !fault_or_irq_i && !split_req_i) begin
      for (int unsigned k = 0; k < POD_MAX_W; k++) begin
        if (!stop_v && (4'(k) < pod_s0_fq_cnt_q) &&
            (!pod_f_holding_c || (3'(k) < pod_f_hold_n_q))) begin
          insn_v = pod_s0_fq_q[pod_s0_fq_head_q + 3'(k)];
          pc_v   = pod_s0_pc_q + {59'd0, 3'(k), 2'b00};
          op_v   = insn_v[6:0];
          rd_v   = insn_v[11:7];
          f3_v   = insn_v[14:12];
          rs1_v  = insn_v[19:15];
          rs2_v  = insn_v[24:20];

          is_ld_v    = (op_v == 7'h03);
          is_st_v    = (op_v == 7'h23);
          is_br_v    = (op_v == 7'h63);
          is_jal_v   = (op_v == 7'h6F);
          is_jalr_v  = (op_v == 7'h67);
          is_fence_v = (op_v == 7'h0F);
          is_sys_v   = (op_v == 7'h73);
          is_trap_v  = is_sys_v && (f3_v == 3'd0);

          u_rs1_v = (op_v == 7'h13) || (op_v == 7'h1B) || (op_v == 7'h33) ||
                    (op_v == 7'h3B) || is_ld_v || is_st_v || is_br_v || is_jalr_v;
          u_rs2_v = (op_v == 7'h33) || (op_v == 7'h3B) || is_st_v || is_br_v;
          we_v    = ((op_v == 7'h37) || (op_v == 7'h17) || (op_v == 7'h13) ||
                     (op_v == 7'h1B) || (op_v == 7'h33) || (op_v == 7'h3B) ||
                     is_ld_v || is_jal_v || is_jalr_v || (is_sys_v && f3_v != 3'd0)) &&
                    (rd_v != 5'd0);

          // 1. Intra-bundle RAW check (no serial 2xALU chaining inside 1 cycle!)
          if ((u_rs1_v && (rs1_v != 5'd0) && wr_mask_v[rs1_v]) ||
              (u_rs2_v && (rs2_v != 5'd0) && wr_mask_v[rs2_v])) begin
            stop_v = 1'b1;
          end

          // 2. FENCE / TRAP serialization
          if (!stop_v && is_fence_v && ((k > 0) || (pod_sq_cnt_q != 4'd0))) begin
            stop_v = 1'b1;
          end
          if (!stop_v && is_trap_v && (k > 0)) begin
            stop_v = 1'b1;
          end

          // 3. Producer-Consumer Co-Steering (`pod_steer_c`) & 1-cycle ring check
          if (!stop_v) begin
            v1_v  = pod_rf0_rd(rs1_v);
            v2_v  = pod_rf0_rd(rs2_v);
            ea_v  = v1_v + (is_st_v ? pod_imm_s(insn_v) : pod_imm_i(insn_v));
            f1_v  = u_rs1_v && (rs1_v != 5'd0) && rd_fresh_q[rs1_v];
            f2_v  = u_rs2_v && (rs2_v != 5'd0) && rd_fresh_q[rs2_v];
            sl1_v = rd_slice_q[rs1_v];
            sl2_v = rd_slice_q[rs2_v];

            chosen_sl_v = 1'b0;
            co_st_v     = 1'b0;
            loc_byp_v   = 1'b0;

            if (pod_f_holding_c) begin
              // Reuse frozen slice assignment latched at hold start
              chosen_sl_v = pod_f_hold_slice_q[k];
            end else if (pod_steer_en_i) begin
              if (f1_v && f2_v && (sl1_v != sl2_v)) begin
                // Genuine cross-slice operand join: pay honest 1-cycle ring penalty
                stop_v = 1'b1;
                if (k == 0) f_remote_stall_c = 1'b1;
              end else if (f1_v || f2_v) begin
                // Co-steer consumer onto producer's slice for 0-cycle local bypass!
                chosen_sl_v = f1_v ? sl1_v : sl2_v;
                if ((!chosen_sl_v && (s0_cnt_v < 2'(POD_W)) && (!(is_ld_v || is_st_v) || !s0_mem_v)) ||
                    ( chosen_sl_v && (s1_cnt_v < 2'(POD_W)) && (!(is_ld_v || is_st_v) || !s1_mem_v))) begin
                  co_st_v   = 1'b1;
                  loc_byp_v = 1'b1;
                end else begin
                  stop_v = 1'b1;
                end
              end else begin
                // Independent op: spread evenly across Slice 0 & Slice 1 (warm tie-break)
                if (is_ld_v || is_st_v) begin
                  if (!s0_mem_v && !s1_mem_v) begin
                    if (s0_cnt_v < s1_cnt_v)      chosen_sl_v = 1'b0;
                    else if (s1_cnt_v < s0_cnt_v) chosen_sl_v = 1'b1;
                    else                          chosen_sl_v = ea_v[6]; // Align to L0 bank!
                  end else if (!s0_mem_v && (s0_cnt_v < 2'(POD_W))) begin
                    chosen_sl_v = 1'b0;
                  end else if (!s1_mem_v && (s1_cnt_v < 2'(POD_W))) begin
                    chosen_sl_v = 1'b1;
                  end else begin
                    stop_v = 1'b1;
                  end
                end else begin
                  if ((s0_cnt_v < 2'(POD_W)) && (s1_cnt_v < 2'(POD_W))) begin
                    if (s0_cnt_v < s1_cnt_v)      chosen_sl_v = 1'b0;
                    else if (s1_cnt_v < s0_cnt_v) chosen_sl_v = 1'b1;
                    else if (u_rs1_v && (rs1_v != 5'd0)) begin
                      chosen_sl_v = sl1_v;
                      co_st_v     = 1'b1;
                    end else begin
                      chosen_sl_v = steer_rr_q ^ k[0];
                    end
                  end else if (s0_cnt_v < 2'(POD_W)) begin
                    chosen_sl_v = 1'b0;
                  end else if (s1_cnt_v < 2'(POD_W)) begin
                    chosen_sl_v = 1'b1;
                  end else begin
                    stop_v = 1'b1;
                  end
                end
              end
            end else begin
              // Ablation mode (`pod_steer_en_i == 0`): naive alternating round-robin
              chosen_sl_v = steer_rr_q ^ k[0];
              if ((chosen_sl_v == 1'b0 && ((s0_cnt_v >= 2'(POD_W)) || ((is_ld_v || is_st_v) && s0_mem_v))) ||
                  (chosen_sl_v == 1'b1 && ((s1_cnt_v >= 2'(POD_W)) || ((is_ld_v || is_st_v) && s1_mem_v)))) begin
                chosen_sl_v = ~chosen_sl_v;
              end
              if ((chosen_sl_v == 1'b0 && ((s0_cnt_v >= 2'(POD_W)) || ((is_ld_v || is_st_v) && s0_mem_v))) ||
                  (chosen_sl_v == 1'b1 && ((s1_cnt_v >= 2'(POD_W)) || ((is_ld_v || is_st_v) && s1_mem_v)))) begin
                stop_v = 1'b1;
              end else if ((f1_v && (sl1_v != chosen_sl_v)) || (f2_v && (sl2_v != chosen_sl_v))) begin
                stop_v = 1'b1;
                if (k == 0) f_remote_stall_c = 1'b1;
              end else if (f1_v || f2_v) begin
                loc_byp_v = 1'b1;
              end
            end

            // 4. Joint Cross-Slice LSQ Bridge (`pod_lsq_bridge`) check for Loads & Stores
            if (!stop_v && is_st_v && !pod_f_holding_c) begin
              if ((pod_sq_cnt_q + {1'b0, st_alloc_v}) >= 4'(POD_SQ_N)) begin
                stop_v = 1'b1;
                if (k == 0) f_lsq_stall_c = 1'b1;
              end
            end

            fwd_m_v    = 8'h00;
            fwd_d_v    = 64'd0;
            full_fwd_v = 1'b0;
            part_stl_v = 1'b0;
            if (!stop_v && is_ld_v && !pod_f_holding_c) begin
              ld_m_v = pod_byte_mask(f3_v[1:0], ea_v[2:0]);
              // Scan active pod_lsq_bridge store queue oldest -> youngest (BOTH slices!)
              for (int unsigned si = 0; si < POD_SQ_N; si++) begin
                if (4'(si) < pod_sq_cnt_q) begin
                  sq_idx_v = pod_sq_head_q + 3'(si);
                  if (pod_sq_addr_q[sq_idx_v][63:3] == ea_v[63:3]) begin
                    for (int b = 0; b < 8; b++) begin
                      if (pod_sq_wstrb_q[sq_idx_v][b]) begin
                        fwd_m_v[b]        = 1'b1;
                        fwd_d_v[b*8 +: 8] = pod_sq_wdata_q[sq_idx_v][b*8 +: 8];
                      end
                    end
                  end
                end
              end
              // Overlay any older intra-bundle stores (`j < k`) in exact global age order!
              for (int unsigned j = 0; j < POD_MAX_W; j++) begin
                if ((j < k) && f_is_st_c[j] && (f_mem_addr_c[j][63:3] == ea_v[63:3])) begin
                  for (int b = 0; b < 8; b++) begin
                    if (f_st_wstrb_c[j][b]) begin
                      fwd_m_v[b]        = 1'b1;
                      fwd_d_v[b*8 +: 8] = f_st_wdata_c[j][b*8 +: 8];
                    end
                  end
                end
              end
              any_ovl_v  = ((ld_m_v & fwd_m_v) != 8'h00);
              full_fwd_v = any_ovl_v && ((ld_m_v & ~fwd_m_v) == 8'h00);
              part_stl_v = any_ovl_v && !full_fwd_v;
              if (part_stl_v) begin
                // Partial byte overlap with undrained older peer store: stall cleanly!
                stop_v = 1'b1;
                if (k == 0) f_lsq_stall_c = 1'b1;
              end else if ((full_fwd_v && (f_ld0_need_c || f_ld1_need_c)) ||
                           (!full_fwd_v && fwd_used_v)) begin
                // Keep 0-cycle forwarded loads separate from multi-cycle held L0 loads
                stop_v = 1'b1;
              end
            end

            // 5. Accept instruction `k` into this fused bundle prefix!
            if (!stop_v) begin
              f_slice_c[k]    = chosen_sl_v;
              f_reg_we_c[k]   = we_v;
              f_rd_c[k]       = rd_v;
              f_is_ld_c[k]    = is_ld_v;
              f_is_st_c[k]    = is_st_v;
              f_mem_addr_c[k] = ea_v;
              f_mem_f3_c[k]   = f3_v;
              f_st_wstrb_c[k] = pod_byte_mask(f3_v[1:0], ea_v[2:0]);
              f_st_wdata_c[k] = v2_v << {ea_v[2:0], 3'b000};

              if (is_ld_v) begin
                if (full_fwd_v) begin
                  f_res_c[k]      = pod_ld_extract(fwd_d_v, f3_v, ea_v[2:0]);
                  f_lsq_fwd_add_c = f_lsq_fwd_add_c + 2'd1;
                  fwd_used_v      = 1'b1;
                end else if (!chosen_sl_v) begin
                  f_ld0_need_c = 1'b1;
                  f_ld0_addr_c = ea_v;
                  f_ld0_lane_c = 2'(k);
                  f_res_c[k]   = pod_ld_extract(pod_ld0_word_c, f3_v, ea_v[2:0]);
                end else begin
                  f_ld1_need_c = 1'b1;
                  f_ld1_addr_c = ea_v;
                  f_ld1_lane_c = 2'(k);
                  f_res_c[k]   = pod_ld_extract(pod_ld1_word_c, f3_v, ea_v[2:0]);
                end
              end else begin
                f_res_c[k] = pod_alu_eval(insn_v, pc_v, v1_v, v2_v, 1'b0);
              end

              if (we_v) wr_mask_v[rd_v] = 1'b1;
              if (!chosen_sl_v) begin
                s0_cnt_v = s0_cnt_v + 2'd1;
                if (is_ld_v || is_st_v) s0_mem_v = 1'b1;
              end else begin
                s1_cnt_v = s1_cnt_v + 2'd1;
                if (is_ld_v || is_st_v) s1_mem_v = 1'b1;
              end
              if (is_st_v) st_alloc_v = st_alloc_v + 3'd1;
              if (co_st_v)   f_co_steer_add_c  = f_co_steer_add_c + 3'd1;
              if (loc_byp_v) f_local_byp_add_c = f_local_byp_add_c + 3'd1;

              f_n_c       = f_n_c + 3'd1;
              f_next_pc_c = pc_v + 64'd4;

              // Control-flow / trap ends this cycle's bundle prefix cleanly
              if (is_br_v) begin
                if (pod_br_eval(f3_v, v1_v, v2_v)) begin
                  f_br_taken_c = 1'b1;
                  f_next_pc_c  = pc_v + pod_imm_b(insn_v);
                end
                stop_v = 1'b1;
              end else if (is_jal_v) begin
                if (insn_v == 32'h0000_006F) begin
                  f_halted_c   = 1'b1;
                  f_next_pc_c  = pc_v;
                end else begin
                  f_br_taken_c = 1'b1;
                  f_next_pc_c  = pc_v + pod_imm_j(insn_v);
                end
                stop_v = 1'b1;
              end else if (is_jalr_v) begin
                f_br_taken_c = 1'b1;
                f_next_pc_c  = (v1_v + pod_imm_i(insn_v)) & ~64'd1;
                stop_v       = 1'b1;
              end else if (is_trap_v) begin
                f_trap_c    = 1'b1;
                f_next_pc_c = pc_v + 64'd4;
                stop_v      = 1'b1;
              end else if (is_fence_v) begin
                stop_v = 1'b1;
              end
            end
          end
        end
      end

      if (f_n_c != 3'd0) begin
        if (!pod_f_holding_c) begin
          if (!f_ld0_need_c && !f_ld1_need_c) f_commit_now_c = 1'b1;
          else                                f_hold_start_c = 1'b1;
        end else if (pod_ld0_ready_now_c && pod_ld1_ready_now_c) begin
          f_commit_now_c = 1'b1;
        end
      end
    end
  end

  // -------------------------------------------------------------------------
  // Split-Mode (`FS_INDEPENDENT`) Independent Slice 0 & Slice 1 Execution
  // -------------------------------------------------------------------------
  always_comb begin : pod_split_s0_comb
    logic [31:0] insn_v;
    logic [63:0] pc_v, v1_v, v2_v, ea_v;
    logic [6:0]  op_v;
    logic [4:0]  rd_v, rs1_v, rs2_v;
    logic [2:0]  f3_v;
    logic        u_rs1_v, u_rs2_v, we_v, is_ld_v, is_st_v, is_br_v, is_jal_v, is_jalr_v, is_fence_v, is_sys_v;
    logic        stop_v, mem_used_v, peer_haz_v;
    logic [31:0] wr_mask_v;
    logic [7:0]  ld_m_v, fwd_m_v;
    logic [63:0] fwd_d_v;
    logic        any_ovl_v, full_fwd_v;
    logic [2:0]  sq_idx_v;

    s0_n_c          = 2'd0;
    s0_commit_now_c = 1'b0;
    s0_hold_start_c = 1'b0;
    s0_br_taken_c   = 1'b0;
    s0_next_pc_c    = pod_s0_pc_q;
    s0_halted_c     = 1'b0;
    s0_lsq_fwd_c    = 1'b0;
    s0_lsq_stall_c  = 1'b0;
    s0_ld_need_c    = 1'b0;
    s0_ld_addr_c    = 64'd0;
    s0_ld_lane_c    = 1'b0;

    for (int unsigned k = 0; k < POD_W; k++) begin
      s0_reg_we_c[k] = 1'b0;
      s0_rd_c[k]     = 5'd0;
      s0_res_c[k]    = 64'd0;
      s0_is_ld_c[k]  = 1'b0;
      s0_is_st_c[k]  = 1'b0;
      s0_maddr_c[k]  = 64'd0;
      s0_swdata_c[k] = 64'd0;
      s0_swstrb_c[k] = 8'd0;
      s0_mf3_c[k]    = 3'd0;
    end

    stop_v     = 1'b0;
    mem_used_v = 1'b0;
    wr_mask_v  = 32'd0;
    insn_v     = 32'd0;
    pc_v       = 64'd0;
    v1_v       = 64'd0;
    v2_v       = 64'd0;
    ea_v       = 64'd0;
    op_v       = 7'd0;
    rd_v       = 5'd0;
    rs1_v      = 5'd0;
    rs2_v      = 5'd0;
    f3_v       = 3'd0;
    u_rs1_v    = 1'b0;
    u_rs2_v    = 1'b0;
    we_v       = 1'b0;
    is_ld_v    = 1'b0;
    is_st_v    = 1'b0;
    is_br_v    = 1'b0;
    is_jal_v   = 1'b0;
    is_jalr_v  = 1'b0;
    is_fence_v = 1'b0;
    is_sys_v   = 1'b0;
    peer_haz_v = 1'b0;
    ld_m_v     = 8'd0;
    fwd_m_v    = 8'd0;
    fwd_d_v    = 64'd0;
    any_ovl_v  = 1'b0;
    full_fwd_v = 1'b0;
    sq_idx_v   = 3'd0;

    if (pod_exec_en_i && (fusion_state == 3'd0) && core_en_i[0] &&
        !pod_s0_halted_q && !(fuse_req_i && sw_coop_ack_i)) begin
      for (int unsigned k = 0; k < POD_W; k++) begin
        if (!stop_v && (4'(k) < pod_s0_fq_cnt_q) &&
            ((pod_ld0_st_q == POD_LD_IDLE) || (2'(k) < pod_s0_hold_n_q))) begin
          insn_v = pod_s0_fq_q[pod_s0_fq_head_q + 3'(k)];
          pc_v   = pod_s0_pc_q + {59'd0, 3'(k), 2'b00};
          op_v   = insn_v[6:0];
          rd_v   = insn_v[11:7];
          f3_v   = insn_v[14:12];
          rs1_v  = insn_v[19:15];
          rs2_v  = insn_v[24:20];

          is_ld_v    = (op_v == 7'h03);
          is_st_v    = (op_v == 7'h23);
          is_br_v    = (op_v == 7'h63);
          is_jal_v   = (op_v == 7'h6F);
          is_jalr_v  = (op_v == 7'h67);
          is_fence_v = (op_v == 7'h0F);
          is_sys_v   = (op_v == 7'h73);

          u_rs1_v = (op_v == 7'h13) || (op_v == 7'h1B) || (op_v == 7'h33) ||
                    (op_v == 7'h3B) || is_ld_v || is_st_v || is_br_v || is_jalr_v;
          u_rs2_v = (op_v == 7'h33) || (op_v == 7'h3B) || is_st_v || is_br_v;
          we_v    = ((op_v == 7'h37) || (op_v == 7'h17) || (op_v == 7'h13) ||
                     (op_v == 7'h1B) || (op_v == 7'h33) || (op_v == 7'h3B) ||
                     is_ld_v || is_jal_v || is_jalr_v || (is_sys_v && f3_v != 3'd0)) &&
                    (rd_v != 5'd0);

          if ((u_rs1_v && (rs1_v != 5'd0) && wr_mask_v[rs1_v]) ||
              (u_rs2_v && (rs2_v != 5'd0) && wr_mask_v[rs2_v])) stop_v = 1'b1;
          if (!stop_v && (is_ld_v || is_st_v) && mem_used_v)    stop_v = 1'b1;
          if (!stop_v && is_fence_v && ((k > 0) || (pod_sq_cnt_q != 4'd0))) stop_v = 1'b1;
          if (!stop_v && is_st_v && (pod_sq_cnt_q >= 4'(POD_SQ_N - 1))) begin
            stop_v = 1'b1;
            if (k == 0) s0_lsq_stall_c = 1'b1;
          end

          if (!stop_v) begin
            v1_v = pod_rf0_rd(rs1_v);
            v2_v = pod_rf0_rd(rs2_v);
            ea_v = v1_v + (is_st_v ? pod_imm_s(insn_v) : pod_imm_i(insn_v));

            fwd_m_v    = 8'h00;
            fwd_d_v    = 64'd0;
            peer_haz_v = 1'b0;
            full_fwd_v = 1'b0;
            if (is_ld_v && (pod_ld0_st_q == POD_LD_IDLE)) begin
              ld_m_v = pod_byte_mask(f3_v[1:0], ea_v[2:0]);
              for (int unsigned si = 0; si < POD_SQ_N; si++) begin
                if (4'(si) < pod_sq_cnt_q) begin
                  sq_idx_v = pod_sq_head_q + 3'(si);
                  if (pod_sq_addr_q[sq_idx_v][63:3] == ea_v[63:3]) begin
                    if (pod_sq_slice_q[sq_idx_v] == 1'b0) begin
                      for (int b = 0; b < 8; b++) begin
                        if (pod_sq_wstrb_q[sq_idx_v][b]) begin
                          fwd_m_v[b]        = 1'b1;
                          fwd_d_v[b*8 +: 8] = pod_sq_wdata_q[sq_idx_v][b*8 +: 8];
                        end
                      end
                    end else begin
                      // Peer slice store still draining: stall for strict SWMR!
                      peer_haz_v = 1'b1;
                    end
                  end
                end
              end
              any_ovl_v  = ((ld_m_v & fwd_m_v) != 8'h00);
              full_fwd_v = !peer_haz_v && any_ovl_v && ((ld_m_v & ~fwd_m_v) == 8'h00);
              if (peer_haz_v || (any_ovl_v && !full_fwd_v)) begin
                stop_v = 1'b1;
                if (k == 0) s0_lsq_stall_c = 1'b1;
              end
            end

            if (!stop_v) begin
              s0_reg_we_c[k] = we_v;
              s0_rd_c[k]     = rd_v;
              s0_is_ld_c[k]  = is_ld_v;
              s0_is_st_c[k]  = is_st_v;
              s0_maddr_c[k]  = ea_v;
              s0_mf3_c[k]    = f3_v;
              s0_swstrb_c[k] = pod_byte_mask(f3_v[1:0], ea_v[2:0]);
              s0_swdata_c[k] = v2_v << {ea_v[2:0], 3'b000};

              if (is_ld_v) begin
                if (full_fwd_v) begin
                  s0_res_c[k]  = pod_ld_extract(fwd_d_v, f3_v, ea_v[2:0]);
                  s0_lsq_fwd_c = 1'b1;
                end else begin
                  s0_ld_need_c = 1'b1;
                  s0_ld_addr_c = ea_v;
                  s0_ld_lane_c = k[0];
                  s0_res_c[k]  = pod_ld_extract(pod_ld0_word_c, f3_v, ea_v[2:0]);
                end
              end else begin
                s0_res_c[k] = pod_alu_eval(insn_v, pc_v, v1_v, v2_v, 1'b0);
              end

              if (we_v) wr_mask_v[rd_v] = 1'b1;
              if (is_ld_v || is_st_v) mem_used_v = 1'b1;
              s0_n_c       = s0_n_c + 2'd1;
              s0_next_pc_c = pc_v + 64'd4;

              if (is_br_v) begin
                if (pod_br_eval(f3_v, v1_v, v2_v)) begin
                  s0_br_taken_c = 1'b1;
                  s0_next_pc_c  = pc_v + pod_imm_b(insn_v);
                end
                stop_v = 1'b1;
              end else if (is_jal_v) begin
                if (insn_v == 32'h0000_006F) begin
                  s0_halted_c  = 1'b1;
                  s0_next_pc_c = pc_v;
                end else begin
                  s0_br_taken_c = 1'b1;
                  s0_next_pc_c  = pc_v + pod_imm_j(insn_v);
                end
                stop_v = 1'b1;
              end else if (is_jalr_v) begin
                s0_br_taken_c = 1'b1;
                s0_next_pc_c  = (v1_v + pod_imm_i(insn_v)) & ~64'd1;
                stop_v        = 1'b1;
              end else if (is_fence_v || is_sys_v) begin
                stop_v = 1'b1;
              end
            end
          end
        end
      end

      if (s0_n_c != 2'd0) begin
        if (pod_ld0_st_q == POD_LD_IDLE) begin
          if (!s0_ld_need_c) s0_commit_now_c = 1'b1;
          else               s0_hold_start_c = 1'b1;
        end else if (pod_ld0_ready_now_c) begin
          s0_commit_now_c = 1'b1;
        end
      end
    end
  end

  always_comb begin : pod_split_s1_comb
    logic [31:0] insn_v;
    logic [63:0] pc_v, v1_v, v2_v, ea_v;
    logic [6:0]  op_v;
    logic [4:0]  rd_v, rs1_v, rs2_v;
    logic [2:0]  f3_v;
    logic        u_rs1_v, u_rs2_v, we_v, is_ld_v, is_st_v, is_br_v, is_jal_v, is_jalr_v, is_fence_v, is_sys_v;
    logic        stop_v, mem_used_v, peer_haz_v;
    logic [31:0] wr_mask_v;
    logic [7:0]  ld_m_v, fwd_m_v;
    logic [63:0] fwd_d_v;
    logic        any_ovl_v, full_fwd_v;
    logic [2:0]  sq_idx_v;

    s1_n_c          = 2'd0;
    s1_commit_now_c = 1'b0;
    s1_hold_start_c = 1'b0;
    s1_br_taken_c   = 1'b0;
    s1_next_pc_c    = pod_s1_pc_q;
    s1_halted_c     = 1'b0;
    s1_lsq_fwd_c    = 1'b0;
    s1_lsq_stall_c  = 1'b0;
    s1_ld_need_c    = 1'b0;
    s1_ld_addr_c    = 64'd0;
    s1_ld_lane_c    = 1'b0;

    for (int unsigned k = 0; k < POD_W; k++) begin
      s1_reg_we_c[k] = 1'b0;
      s1_rd_c[k]     = 5'd0;
      s1_res_c[k]    = 64'd0;
      s1_is_ld_c[k]  = 1'b0;
      s1_is_st_c[k]  = 1'b0;
      s1_maddr_c[k]  = 64'd0;
      s1_swdata_c[k] = 64'd0;
      s1_swstrb_c[k] = 8'd0;
      s1_mf3_c[k]    = 3'd0;
    end

    stop_v     = 1'b0;
    mem_used_v = 1'b0;
    wr_mask_v  = 32'd0;
    insn_v     = 32'd0;
    pc_v       = 64'd0;
    v1_v       = 64'd0;
    v2_v       = 64'd0;
    ea_v       = 64'd0;
    op_v       = 7'd0;
    rd_v       = 5'd0;
    rs1_v      = 5'd0;
    rs2_v      = 5'd0;
    f3_v       = 3'd0;
    u_rs1_v    = 1'b0;
    u_rs2_v    = 1'b0;
    we_v       = 1'b0;
    is_ld_v    = 1'b0;
    is_st_v    = 1'b0;
    is_br_v    = 1'b0;
    is_jal_v   = 1'b0;
    is_jalr_v  = 1'b0;
    is_fence_v = 1'b0;
    is_sys_v   = 1'b0;
    peer_haz_v = 1'b0;
    ld_m_v     = 8'd0;
    fwd_m_v    = 8'd0;
    fwd_d_v    = 64'd0;
    any_ovl_v  = 1'b0;
    full_fwd_v = 1'b0;
    sq_idx_v   = 3'd0;

    if (pod_exec_en_i && (fusion_state == 3'd0) && core_en_i[1] &&
        !pod_s1_halted_q && !(fuse_req_i && sw_coop_ack_i)) begin
      for (int unsigned k = 0; k < POD_W; k++) begin
        if (!stop_v && (4'(k) < pod_s1_fq_cnt_q) &&
            ((pod_ld1_st_q == POD_LD_IDLE) || (2'(k) < pod_s1_hold_n_q))) begin
          insn_v = pod_s1_fq_q[pod_s1_fq_head_q + 3'(k)];
          pc_v   = pod_s1_pc_q + {59'd0, 3'(k), 2'b00};
          op_v   = insn_v[6:0];
          rd_v   = insn_v[11:7];
          f3_v   = insn_v[14:12];
          rs1_v  = insn_v[19:15];
          rs2_v  = insn_v[24:20];

          is_ld_v    = (op_v == 7'h03);
          is_st_v    = (op_v == 7'h23);
          is_br_v    = (op_v == 7'h63);
          is_jal_v   = (op_v == 7'h6F);
          is_jalr_v  = (op_v == 7'h67);
          is_fence_v = (op_v == 7'h0F);
          is_sys_v   = (op_v == 7'h73);

          u_rs1_v = (op_v == 7'h13) || (op_v == 7'h1B) || (op_v == 7'h33) ||
                    (op_v == 7'h3B) || is_ld_v || is_st_v || is_br_v || is_jalr_v;
          u_rs2_v = (op_v == 7'h33) || (op_v == 7'h3B) || is_st_v || is_br_v;
          we_v    = ((op_v == 7'h37) || (op_v == 7'h17) || (op_v == 7'h13) ||
                     (op_v == 7'h1B) || (op_v == 7'h33) || (op_v == 7'h3B) ||
                     is_ld_v || is_jal_v || is_jalr_v || (is_sys_v && f3_v != 3'd0)) &&
                    (rd_v != 5'd0);

          if ((u_rs1_v && (rs1_v != 5'd0) && wr_mask_v[rs1_v]) ||
              (u_rs2_v && (rs2_v != 5'd0) && wr_mask_v[rs2_v])) stop_v = 1'b1;
          if (!stop_v && (is_ld_v || is_st_v) && mem_used_v)    stop_v = 1'b1;
          if (!stop_v && is_fence_v && ((k > 0) || (pod_sq_cnt_q != 4'd0))) stop_v = 1'b1;
          if (!stop_v && is_st_v && (pod_sq_cnt_q >= 4'(POD_SQ_N - 2))) begin
            stop_v = 1'b1;
            if (k == 0) s1_lsq_stall_c = 1'b1;
          end

          if (!stop_v) begin
            v1_v = pod_rf1_rd(rs1_v);
            v2_v = pod_rf1_rd(rs2_v);
            ea_v = v1_v + (is_st_v ? pod_imm_s(insn_v) : pod_imm_i(insn_v));

            fwd_m_v    = 8'h00;
            fwd_d_v    = 64'd0;
            peer_haz_v = 1'b0;
            full_fwd_v = 1'b0;
            if (is_ld_v && (pod_ld1_st_q == POD_LD_IDLE)) begin
              ld_m_v = pod_byte_mask(f3_v[1:0], ea_v[2:0]);
              for (int unsigned si = 0; si < POD_SQ_N; si++) begin
                if (4'(si) < pod_sq_cnt_q) begin
                  sq_idx_v = pod_sq_head_q + 3'(si);
                  if (pod_sq_addr_q[sq_idx_v][63:3] == ea_v[63:3]) begin
                    if (pod_sq_slice_q[sq_idx_v] == 1'b1) begin
                      for (int b = 0; b < 8; b++) begin
                        if (pod_sq_wstrb_q[sq_idx_v][b]) begin
                          fwd_m_v[b]        = 1'b1;
                          fwd_d_v[b*8 +: 8] = pod_sq_wdata_q[sq_idx_v][b*8 +: 8];
                        end
                      end
                    end else begin
                      peer_haz_v = 1'b1;
                    end
                  end
                end
              end
              any_ovl_v  = ((ld_m_v & fwd_m_v) != 8'h00);
              full_fwd_v = !peer_haz_v && any_ovl_v && ((ld_m_v & ~fwd_m_v) == 8'h00);
              if (peer_haz_v || (any_ovl_v && !full_fwd_v)) begin
                stop_v = 1'b1;
                if (k == 0) s1_lsq_stall_c = 1'b1;
              end
            end

            if (!stop_v) begin
              s1_reg_we_c[k] = we_v;
              s1_rd_c[k]     = rd_v;
              s1_is_ld_c[k]  = is_ld_v;
              s1_is_st_c[k]  = is_st_v;
              s1_maddr_c[k]  = ea_v;
              s1_mf3_c[k]    = f3_v;
              s1_swstrb_c[k] = pod_byte_mask(f3_v[1:0], ea_v[2:0]);
              s1_swdata_c[k] = v2_v << {ea_v[2:0], 3'b000};

              if (is_ld_v) begin
                if (full_fwd_v) begin
                  s1_res_c[k]  = pod_ld_extract(fwd_d_v, f3_v, ea_v[2:0]);
                  s1_lsq_fwd_c = 1'b1;
                end else begin
                  s1_ld_need_c = 1'b1;
                  s1_ld_addr_c = ea_v;
                  s1_ld_lane_c = k[0];
                  s1_res_c[k]  = pod_ld_extract(pod_ld1_word_c, f3_v, ea_v[2:0]);
                end
              end else begin
                s1_res_c[k] = pod_alu_eval(insn_v, pc_v, v1_v, v2_v, 1'b1);
              end

              if (we_v) wr_mask_v[rd_v] = 1'b1;
              if (is_ld_v || is_st_v) mem_used_v = 1'b1;
              s1_n_c       = s1_n_c + 2'd1;
              s1_next_pc_c = pc_v + 64'd4;

              if (is_br_v) begin
                if (pod_br_eval(f3_v, v1_v, v2_v)) begin
                  s1_br_taken_c = 1'b1;
                  s1_next_pc_c  = pc_v + pod_imm_b(insn_v);
                end
                stop_v = 1'b1;
              end else if (is_jal_v) begin
                if (insn_v == 32'h0000_006F) begin
                  s1_halted_c  = 1'b1;
                  s1_next_pc_c = pc_v;
                end else begin
                  s1_br_taken_c = 1'b1;
                  s1_next_pc_c  = pc_v + pod_imm_j(insn_v);
                end
                stop_v = 1'b1;
              end else if (is_jalr_v) begin
                s1_br_taken_c = 1'b1;
                s1_next_pc_c  = (v1_v + pod_imm_i(insn_v)) & ~64'd1;
                stop_v        = 1'b1;
              end else if (is_fence_v || is_sys_v) begin
                stop_v = 1'b1;
              end
            end
          end
        end
      end

      if (s1_n_c != 2'd0) begin
        if (pod_ld1_st_q == POD_LD_IDLE) begin
          if (!s1_ld_need_c) s1_commit_now_c = 1'b1;
          else               s1_hold_start_c = 1'b1;
        end else if (pod_ld1_ready_now_c) begin
          s1_commit_now_c = 1'b1;
        end
      end
    end
  end

  // -------------------------------------------------------------------------
  // Tile-L0 Lookup, Refill Install, Store Coherence & DROB Event Wiring
  // -------------------------------------------------------------------------
  wire pod_f_ld0_probe_c = f_hold_start_c && f_ld0_need_c && mosaic_cfg_pkg::mosaic_pa_cacheable(f_ld0_addr_c);
  wire pod_f_ld1_probe_c = f_hold_start_c && f_ld1_need_c && mosaic_cfg_pkg::mosaic_pa_cacheable(f_ld1_addr_c);
  wire pod_s_ld0_probe_c = s0_hold_start_c && s0_ld_need_c && mosaic_cfg_pkg::mosaic_pa_cacheable(s0_ld_addr_c);
  wire pod_s_ld1_probe_c = s1_hold_start_c && s1_ld_need_c && mosaic_cfg_pkg::mosaic_pa_cacheable(s1_ld_addr_c);

  logic        pod_l0_s0_wr_next_c, pod_l0_s1_wr_next_c;
  logic [63:0] pod_l0_s0_wr_pa_next_c, pod_l0_s1_wr_pa_next_c;
  logic        pod_l0_s0_wr_q, pod_l0_s1_wr_q;
  logic [63:0] pod_l0_s0_wr_pa_q, pod_l0_s1_wr_pa_q;

  always_comb begin : pod_l0_io_comb
    pod_l0_s0_req_valid_c  = 1'b0;
    pod_l0_s0_req_pa_c     = 64'd0;
    pod_l0_s1_req_valid_c  = 1'b0;
    pod_l0_s1_req_pa_c     = 64'd0;
    pod_l0_s0_fill_valid_c = pod_ld0_refill_done_c;
    pod_l0_s0_fill_pa_c    = {pod_ld0_addr_q[63:6], 6'd0};
    pod_l0_s0_fill_data_c  = pod_s0_fbuf_next_c;
    pod_l0_s1_fill_valid_c = pod_ld1_refill_done_c;
    pod_l0_s1_fill_pa_c    = {pod_ld1_addr_q[63:6], 6'd0};
    pod_l0_s1_fill_data_c  = pod_s1_fbuf_next_c;
    pod_l0_s0_wr_next_c    = 1'b0;
    pod_l0_s0_wr_pa_next_c = 64'd0;
    pod_l0_s1_wr_next_c    = 1'b0;
    pod_l0_s1_wr_pa_next_c = 64'd0;

    // Lookup probes (fresh hold start OR post-bank-conflict retry)
    if (fusion_active) begin
      if (pod_ld0_st_q == POD_LD_RETRY) begin
        pod_l0_s0_req_valid_c = 1'b1;
        pod_l0_s0_req_pa_c    = pod_ld0_addr_q;
      end else if (pod_f_ld0_probe_c) begin
        pod_l0_s0_req_valid_c = 1'b1;
        pod_l0_s0_req_pa_c    = f_ld0_addr_c;
      end
      if (pod_ld1_st_q == POD_LD_RETRY) begin
        pod_l0_s1_req_valid_c = 1'b1;
        pod_l0_s1_req_pa_c    = pod_ld1_addr_q;
      end else if (pod_f_ld1_probe_c) begin
        pod_l0_s1_req_valid_c = 1'b1;
        pod_l0_s1_req_pa_c    = f_ld1_addr_c;
      end
      // Store invalidations on atomic bundle commit (registered 1 cycle so an
      // older load in the same bundle never races a younger store and zero
      // combinational loop exists with mosaic_tile_l0_pod_coh.s{0,1}_rsp_inv_c)
      if (f_commit_now_c) begin
        for (int unsigned k = 0; k < POD_MAX_W; k++) begin
          if ((3'(k) < f_n_c) && f_is_st_c[k]) begin
            if (!f_slice_c[k]) begin
              pod_l0_s0_wr_next_c    = 1'b1;
              pod_l0_s0_wr_pa_next_c = f_mem_addr_c[k];
            end else begin
              pod_l0_s1_wr_next_c    = 1'b1;
              pod_l0_s1_wr_pa_next_c = f_mem_addr_c[k];
            end
          end
        end
      end
    end else if (fusion_state == 3'd0) begin
      if (pod_s_ld0_probe_c) begin
        pod_l0_s0_req_valid_c = 1'b1;
        pod_l0_s0_req_pa_c    = s0_ld_addr_c;
      end
      if (pod_s_ld1_probe_c) begin
        pod_l0_s1_req_valid_c = 1'b1;
        pod_l0_s1_req_pa_c    = s1_ld_addr_c;
      end
      if (s0_commit_now_c) begin
        for (int unsigned k = 0; k < POD_W; k++) begin
          if ((2'(k) < s0_n_c) && s0_is_st_c[k]) begin
            pod_l0_s0_wr_next_c    = 1'b1;
            pod_l0_s0_wr_pa_next_c = s0_maddr_c[k];
          end
        end
      end
      if (s1_commit_now_c) begin
        for (int unsigned k = 0; k < POD_W; k++) begin
          if ((2'(k) < s1_n_c) && s1_is_st_c[k]) begin
            pod_l0_s1_wr_next_c    = 1'b1;
            pod_l0_s1_wr_pa_next_c = s1_maddr_c[k];
          end
        end
      end
    end
  end

  always_ff @(posedge clk) begin : ff_pod_l0_wr_reg
    if (rst) begin
      pod_l0_s0_wr_q    <= 1'b0;
      pod_l0_s0_wr_pa_q <= 64'd0;
      pod_l0_s1_wr_q    <= 1'b0;
      pod_l0_s1_wr_pa_q <= 64'd0;
    end else begin
      pod_l0_s0_wr_q    <= pod_l0_s0_wr_next_c;
      pod_l0_s0_wr_pa_q <= pod_l0_s0_wr_pa_next_c;
      pod_l0_s1_wr_q    <= pod_l0_s1_wr_next_c;
      pod_l0_s1_wr_pa_q <= pod_l0_s1_wr_pa_next_c;
    end
  end

  assign pod_l0_s0_wr_valid_c = pod_l0_s0_wr_q;
  assign pod_l0_s0_wr_pa_c    = pod_l0_s0_wr_pa_q;
  assign pod_l0_s1_wr_valid_c = pod_l0_s1_wr_q;
  assign pod_l0_s1_wr_pa_c    = pod_l0_s1_wr_pa_q;

  // Fusion step telemetry & DROB retirement feed
  localparam int unsigned POD_EV_W = (POD_MAX_W <= 1) ? 1 : $clog2(POD_MAX_W);

  always_comb begin : pod_drob_ev_comb
    logic [2:0]          idx_v;
    logic [POD_EV_W-1:0] ev_i_v;
    pod_step_uops_c   = 5'd0;
    pod_step_remote_c = 1'b0;
    pod_trap_pulse_c  = 1'b0;
    pod_ev_valid_c    = {POD_MAX_W{1'b0}};
    idx_v             = 3'd0;
    ev_i_v            = {POD_EV_W{1'b0}};
    for (int unsigned k = 0; k < POD_MAX_W; k++) begin
      pod_ev_seg_c[k]   = 2'd0;
      pod_ev_pc_c[k]    = 64'd0;
      pod_ev_rd_c[k]    = 5'd0;
      pod_ev_val_c[k]   = 64'd0;
      pod_ev_fault_c[k] = 1'b0;
      pod_ev_cause_c[k] = 6'd0;
    end

    if (pod_exec_en_i) begin
      if (fusion_active) begin
        pod_step_remote_c = f_remote_stall_c;
        if (f_commit_now_c) begin
          pod_step_uops_c  = {2'd0, f_n_c};
          pod_trap_pulse_c = f_trap_c;
          for (int unsigned k = 0; k < POD_MAX_W; k++) begin
            if (3'(k) < f_n_c) begin
              pod_ev_valid_c[k] = 1'b1;
              pod_ev_seg_c[k]   = {1'b0, f_slice_c[k]};
              pod_ev_pc_c[k]    = pod_s0_pc_q + {59'd0, 3'(k), 2'b00};
              pod_ev_rd_c[k]    = f_reg_we_c[k] ? f_rd_c[k] : 5'd0;
              pod_ev_val_c[k]   = f_res_c[k];
              pod_ev_fault_c[k] = f_trap_c && (3'(k) + 3'd1 == f_n_c);
              pod_ev_cause_c[k] = 6'd3;
            end
          end
        end
      end else if (fusion_state == 3'd0) begin
        pod_step_uops_c = (s0_commit_now_c ? {3'd0, s0_n_c} : 5'd0) +
                          (s1_commit_now_c ? {3'd0, s1_n_c} : 5'd0);
        if (s0_commit_now_c) begin
          for (int unsigned k = 0; k < POD_W; k++) begin
            if (2'(k) < s0_n_c) begin
              ev_i_v                 = idx_v[POD_EV_W-1:0];
              pod_ev_valid_c[ev_i_v] = 1'b1;
              pod_ev_seg_c[ev_i_v]   = 2'd0;
              pod_ev_pc_c[ev_i_v]    = pod_s0_pc_q + {59'd0, 3'(k), 2'b00};
              pod_ev_rd_c[ev_i_v]    = s0_reg_we_c[k] ? s0_rd_c[k] : 5'd0;
              pod_ev_val_c[ev_i_v]   = s0_res_c[k];
              idx_v                  = idx_v + 3'd1;
            end
          end
        end
        if (s1_commit_now_c) begin
          for (int unsigned k = 0; k < POD_W; k++) begin
            if (2'(k) < s1_n_c) begin
              ev_i_v                 = idx_v[POD_EV_W-1:0];
              pod_ev_valid_c[ev_i_v] = 1'b1;
              pod_ev_seg_c[ev_i_v]   = 2'd1;
              pod_ev_pc_c[ev_i_v]    = pod_s1_pc_q + {59'd0, 3'(k), 2'b00};
              pod_ev_rd_c[ev_i_v]    = s1_reg_we_c[k] ? s1_rd_c[k] : 5'd0;
              pod_ev_val_c[ev_i_v]   = s1_res_c[k];
              idx_v                  = idx_v + 3'd1;
            end
          end
        end
      end
    end
  end

  // -------------------------------------------------------------------------
  // Pod IMEM Fetch & DMEM Bus Request Outputs (Pipelined II=1 Streaming!)
  // -------------------------------------------------------------------------
  wire pod_f_flush_c  = fusion_active && ((f_commit_now_c && (f_br_taken_c || f_trap_c)) ||
                                          fault_or_irq_i || split_req_i);
  wire pod_s0_flush_c = (fusion_state == 3'd0) && s0_commit_now_c && s0_br_taken_c;
  wire pod_s1_flush_c = (fusion_state == 3'd0) && s1_commit_now_c && s1_br_taken_c;

  // Lockstep response pop in Fused mode; independent pop in Split mode
  wire pod_f_rsp_both_c = pod_s0_if_pend_q && pod_s1_if_pend_q &&
                          c0_imem_rsp_valid_i && c1_imem_rsp_valid_i;
  wire pod_s0_rsp_pop_c = fusion_active ? pod_f_rsp_both_c
                                        : (pod_s0_if_pend_q && c0_imem_rsp_valid_i);
  wire pod_s1_rsp_pop_c = fusion_active ? pod_f_rsp_both_c
                                        : (pod_s1_if_pend_q && c1_imem_rsp_valid_i);

  assign pod_c0_imem_rsp_ready = pod_exec_en_i && pod_s0_rsp_pop_c;
  assign pod_c1_imem_rsp_ready = pod_exec_en_i && pod_s1_rsp_pop_c;

  wire [3:0] pod_s0_fq_after_pop_c = pod_s0_fq_cnt_q
                                   - (fusion_active ? (f_commit_now_c ? {1'b0, f_n_c} : 4'd0)
                                                    : (s0_commit_now_c ? {2'd0, s0_n_c} : 4'd0))
                                   + ((pod_s0_rsp_pop_c && !pod_s0_if_kill_q && !fusion_trans_hold)
                                      ? (fusion_active ? 4'(POD_MAX_W) : 4'(POD_W)) : 4'd0);
  wire [3:0] pod_s1_fq_after_pop_c = pod_s1_fq_cnt_q
                                   - (s1_commit_now_c ? {2'd0, s1_n_c} : 4'd0)
                                   + ((pod_s1_rsp_pop_c && !pod_s1_if_kill_q && !fusion_trans_hold && !fusion_active)
                                      ? 4'(POD_W) : 4'd0);

  wire pod_f_issue_pair_c = pod_exec_en_i && fusion_active && !pod_s0_halted_q &&
                            !pod_f_flush_c && !pod_prev_trans_q &&
                            (!pod_s0_if_pend_q || pod_f_rsp_both_c) &&
                            (!pod_s1_if_pend_q || pod_f_rsp_both_c) &&
                            (pod_s0_fq_after_pop_c <= 4'(POD_FQ_N - POD_MAX_W));
  wire pod_s0_issue_c     = pod_exec_en_i && (fusion_state == 3'd0) && core_en_i[0] &&
                            !pod_s0_halted_q && !pod_s0_flush_c && !pod_prev_trans_q &&
                            (!pod_s0_if_pend_q || pod_s0_rsp_pop_c) &&
                            (pod_s0_fq_after_pop_c <= 4'(POD_FQ_N - POD_W));
  wire pod_s1_issue_c     = pod_exec_en_i && (fusion_state == 3'd0) && core_en_i[1] &&
                            !pod_s1_halted_q && !pod_s1_flush_c && !pod_prev_trans_q &&
                            (!pod_s1_if_pend_q || pod_s1_rsp_pop_c) &&
                            (pod_s1_fq_after_pop_c <= 4'(POD_FQ_N - POD_W));

  assign pod_c0_imem_req_valid = fusion_active ? (pod_f_issue_pair_c && c1_imem_req_ready_i) : pod_s0_issue_c;
  assign pod_c1_imem_req_valid = fusion_active ? (pod_f_issue_pair_c && c0_imem_req_ready_i) : pod_s1_issue_c;
  assign pod_c0_imem_req_addr  = pod_s0_if_pc_q;
  assign pod_c1_imem_req_addr  = fusion_active ? (pod_s0_if_pc_q + 64'(POD_W * 4)) : pod_s1_if_pc_q;
  assign pod_c0_imem_req_size  = (POD_W == 2) ? 3'd3 : 3'd2;
  assign pod_c1_imem_req_size  = (POD_W == 2) ? 3'd3 : 3'd2;

  assign pod_c0_dmem_req_valid = (pod_dm0_st_q == POD_DM_REQ);
  assign pod_c0_dmem_req_we    = pod_dm0_we_q;
  assign pod_c0_dmem_req_addr  = pod_dm0_addr_q;
  assign pod_c0_dmem_req_size  = 3'd3;
  assign pod_c0_dmem_req_wstrb = pod_dm0_wstrb_q;
  assign pod_c0_dmem_req_wdata = pod_dm0_wdata_q;
  assign pod_c0_dmem_rsp_ready = (pod_dm0_st_q == POD_DM_RSP);

  assign pod_c1_dmem_req_valid = (pod_dm1_st_q == POD_DM_REQ);
  assign pod_c1_dmem_req_we    = pod_dm1_we_q;
  assign pod_c1_dmem_req_addr  = pod_dm1_addr_q;
  assign pod_c1_dmem_req_size  = 3'd3;
  assign pod_c1_dmem_req_wstrb = pod_dm1_wstrb_q;
  assign pod_c1_dmem_req_wdata = pod_dm1_wdata_q;
  assign pod_c1_dmem_rsp_ready = (pod_dm1_st_q == POD_DM_RSP);

  // -------------------------------------------------------------------------
  // Unreset Clock-Only Bulk Storage Writes (Slang `[RegisterHasNoReset]` clean)
  // -------------------------------------------------------------------------
  always_ff @(posedge clk) begin : pod_bulk_sram_ff
    logic [2:0] fq0_t_v, fq1_t_v, sq_t_v;
    logic [7:0] seq_v;
    if (pod_exec_en_i) begin
      // 1. Refill line buffers
      if (pod_dm0_rsp_fire_c && !pod_dm0_for_sq_q && (pod_ld0_st_q == POD_LD_REFILL)) begin
        pod_s0_fbuf_q[{pod_ld0_beat_q, 6'd0} +: 64] <= pod_c0_dmem_rsp_rdata_c;
      end
      if (pod_dm1_rsp_fire_c && !pod_dm1_for_sq_q && (pod_ld1_st_q == POD_LD_REFILL)) begin
        pod_s1_fbuf_q[{pod_ld1_beat_q, 6'd0} +: 64] <= pod_c1_dmem_rsp_rdata_c;
      end

      // 2. Fetch Queue payload pushes
      fq0_t_v = pod_s0_fq_tail_q;
      fq1_t_v = pod_s1_fq_tail_q;
      if (fusion_active) begin
        if (pod_f_rsp_both_c && !pod_s0_if_kill_q && !pod_f_flush_c && !fusion_trans_hold) begin
          pod_s0_fq_q[fq0_t_v] <= c0_imem_rsp_rdata_i[31:0];
          fq0_t_v               = fq0_t_v + 3'd1;
          if (POD_W == 2) begin
            pod_s0_fq_q[fq0_t_v] <= c0_imem_rsp_rdata_i[63:32];
            fq0_t_v               = fq0_t_v + 3'd1;
          end
          pod_s0_fq_q[fq0_t_v] <= c1_imem_rsp_rdata_i[31:0];
          fq0_t_v               = fq0_t_v + 3'd1;
          if (POD_W == 2) begin
            pod_s0_fq_q[fq0_t_v] <= c1_imem_rsp_rdata_i[63:32];
          end
        end
      end else if (fusion_state == 3'd0) begin
        if (pod_s0_rsp_pop_c && !pod_s0_if_kill_q && !pod_s0_flush_c) begin
          pod_s0_fq_q[fq0_t_v] <= c0_imem_rsp_rdata_i[31:0];
          if (POD_W == 2) pod_s0_fq_q[fq0_t_v + 3'd1] <= c0_imem_rsp_rdata_i[63:32];
        end
        if (pod_s1_rsp_pop_c && !pod_s1_if_kill_q && !pod_s1_flush_c) begin
          pod_s1_fq_q[fq1_t_v] <= c1_imem_rsp_rdata_i[31:0];
          if (POD_W == 2) pod_s1_fq_q[fq1_t_v + 3'd1] <= c1_imem_rsp_rdata_i[63:32];
        end
      end

      // 3. Architectural GPR & Joint LSQ Store Queue payload writes
      sq_t_v = pod_sq_tail_q;
      seq_v  = pod_global_seq_q;
      if (fusion_active && f_commit_now_c) begin
        for (int unsigned k = 0; k < POD_MAX_W; k++) begin
          if (3'(k) < f_n_c) begin
            if (f_reg_we_c[k]) pod_s0_rf_q[f_rd_c[k]] <= f_res_c[k];
            if (f_is_st_c[k]) begin
              pod_sq_addr_q[sq_t_v]  <= {f_mem_addr_c[k][63:3], 3'd0};
              pod_sq_wdata_q[sq_t_v] <= f_st_wdata_c[k];
              pod_sq_wstrb_q[sq_t_v] <= f_st_wstrb_c[k];
              pod_sq_seq_q[sq_t_v]   <= seq_v + 8'(k);
              pod_sq_slice_q[sq_t_v] <= f_slice_c[k];
              sq_t_v                  = sq_t_v + 3'd1;
            end
          end
        end
      end else if (fusion_state == 3'd0) begin
        if (s0_commit_now_c) begin
          for (int unsigned k = 0; k < POD_W; k++) begin
            if (2'(k) < s0_n_c) begin
              if (s0_reg_we_c[k]) pod_s0_rf_q[s0_rd_c[k]] <= s0_res_c[k];
              if (s0_is_st_c[k]) begin
                pod_sq_addr_q[sq_t_v]  <= {s0_maddr_c[k][63:3], 3'd0};
                pod_sq_wdata_q[sq_t_v] <= s0_swdata_c[k];
                pod_sq_wstrb_q[sq_t_v] <= s0_swstrb_c[k];
                pod_sq_seq_q[sq_t_v]   <= seq_v;
                pod_sq_slice_q[sq_t_v] <= 1'b0;
                sq_t_v                  = sq_t_v + 3'd1;
              end
            end
          end
        end
        if (s1_commit_now_c) begin
          for (int unsigned k = 0; k < POD_W; k++) begin
            if (2'(k) < s1_n_c) begin
              if (s1_reg_we_c[k]) pod_s1_rf_q[s1_rd_c[k]] <= s1_res_c[k];
              if (s1_is_st_c[k]) begin
                pod_sq_addr_q[sq_t_v]  <= {s1_maddr_c[k][63:3], 3'd0};
                pod_sq_wdata_q[sq_t_v] <= s1_swdata_c[k];
                pod_sq_wstrb_q[sq_t_v] <= s1_swstrb_c[k];
                pod_sq_seq_q[sq_t_v]   <= seq_v + 8'd1;
                pod_sq_slice_q[sq_t_v] <= 1'b1;
                sq_t_v                  = sq_t_v + 3'd1;
              end
            end
          end
        end
      end
    end
  end

  // -------------------------------------------------------------------------
  // Resettable Pairwise Pod Control, Steering, LSQ Drain & Fetch/Load FSMs
  // -------------------------------------------------------------------------
  always_ff @(posedge clk) begin : pod_ctl_ff
    logic [3:0]  sq_cnt_v;
    logic [2:0]  sq_head_v, sq_tail_v;
    logic [31:0] fresh_next_v;
    logic        sq_pop_v;
    logic        f_fire_if_v;
    logic        s0_fire_if_v, s1_fire_if_v;

    if (rst) begin
      pod_s0_pc_q            <= CORE0_RESET_PC;
      pod_s1_pc_q            <= CORE1_RESET_PC;
      pod_s0_rf_valid_q      <= 32'd0;
      pod_s1_rf_valid_q      <= 32'd0;
      pod_s0_fq_head_q       <= 3'd0;
      pod_s0_fq_tail_q       <= 3'd0;
      pod_s0_fq_cnt_q        <= 4'd0;
      pod_s1_fq_head_q       <= 3'd0;
      pod_s1_fq_tail_q       <= 3'd0;
      pod_s1_fq_cnt_q        <= 4'd0;
      pod_s0_if_pc_q         <= CORE0_RESET_PC;
      pod_s1_if_pc_q         <= CORE1_RESET_PC;
      pod_s0_if_pend_q       <= 1'b0;
      pod_s1_if_pend_q       <= 1'b0;
      pod_s0_if_kill_q       <= 1'b0;
      pod_s1_if_kill_q       <= 1'b0;
      pod_prev_fused_q       <= 1'b0;
      pod_prev_trans_q       <= 1'b0;
      rd_slice_q             <= 32'd0;
      rd_fresh_q             <= 32'd0;
      steer_rr_q             <= 1'b0;
      pod_global_seq_q       <= 8'd0;
      pod_sq_head_q          <= 3'd0;
      pod_sq_tail_q          <= 3'd0;
      pod_sq_cnt_q           <= 4'd0;
      pod_sq_draining_q      <= 1'b0;
      pod_sq_drain_slice_q   <= 1'b0;
      pod_ld0_st_q           <= POD_LD_IDLE;
      pod_ld1_st_q           <= POD_LD_IDLE;
      pod_ld0_addr_q         <= 64'd0;
      pod_ld1_addr_q         <= 64'd0;
      pod_ld0_beat_q         <= 3'd0;
      pod_ld1_beat_q         <= 3'd0;
      pod_ld0_saved_q        <= 64'd0;
      pod_ld1_saved_q        <= 64'd0;
      pod_ld0_refill_dirty_q <= 1'b0;
      pod_ld1_refill_dirty_q <= 1'b0;
      pod_f_hold_n_q         <= 3'd0;
      pod_f_hold_slice_q     <= {POD_MAX_W{1'b0}};
      pod_f_hold_co_q        <= 3'd0;
      pod_f_hold_lb_q        <= 3'd0;
      pod_s0_hold_n_q        <= 2'd0;
      pod_s1_hold_n_q        <= 2'd0;
      pod_dm0_st_q           <= POD_DM_IDLE;
      pod_dm1_st_q           <= POD_DM_IDLE;
      pod_dm0_for_sq_q       <= 1'b0;
      pod_dm1_for_sq_q       <= 1'b0;
      pod_dm0_we_q           <= 1'b0;
      pod_dm1_we_q           <= 1'b0;
      pod_dm0_addr_q         <= 64'd0;
      pod_dm1_addr_q         <= 64'd0;
      pod_dm0_wstrb_q        <= 8'd0;
      pod_dm1_wstrb_q        <= 8'd0;
      pod_dm0_wdata_q        <= 64'd0;
      pod_dm1_wdata_q        <= 64'd0;
      pod_s0_retire_cnt_q    <= 32'd0;
      pod_s1_retire_cnt_q    <= 32'd0;
      pod_s0_halted_q        <= 1'b0;
      pod_s1_halted_q        <= 1'b0;
      pod_co_steered_cnt_q   <= 32'd0;
      pod_local_bypass_cnt_q <= 32'd0;
      pod_remote_stall_cnt_q <= 32'd0;
      pod_lsq_fwd_cnt_q      <= 32'd0;
      pod_lsq_stall_cnt_q    <= 32'd0;
    end else if (pod_exec_en_i) begin
      pod_prev_fused_q <= fusion_active;
      pod_prev_trans_q <= fusion_trans_hold;

      // ---------------------------------------------------------------------
      // 1. DMEM Bus FSMs (Slice 0 & Slice 1) + Joint LSQ FIFO Drain
      // ---------------------------------------------------------------------
      sq_pop_v  = 1'b0;
      sq_cnt_v  = pod_sq_cnt_q;
      sq_head_v = pod_sq_head_q;
      sq_tail_v = pod_sq_tail_q;

      // Slice 0 DMEM channel
      unique case (pod_dm0_st_q)
        POD_DM_REQ: begin
          if (pod_c0_dmem_req_ready_c) pod_dm0_st_q <= POD_DM_RSP;
        end
        POD_DM_RSP: begin
          if (pod_c0_dmem_rsp_valid_c) begin
            pod_dm0_st_q <= POD_DM_IDLE;
            if (pod_dm0_for_sq_q) begin
              sq_pop_v          = 1'b1;
              pod_sq_draining_q <= 1'b0;
            end
          end
        end
        default: ;
      endcase

      // Slice 1 DMEM channel
      unique case (pod_dm1_st_q)
        POD_DM_REQ: begin
          if (pod_c1_dmem_req_ready_c) pod_dm1_st_q <= POD_DM_RSP;
        end
        POD_DM_RSP: begin
          if (pod_c1_dmem_rsp_valid_c) begin
            pod_dm1_st_q <= POD_DM_IDLE;
            if (pod_dm1_for_sq_q) begin
              sq_pop_v          = 1'b1;
              pod_sq_draining_q <= 1'b0;
            end
          end
        end
        default: ;
      endcase

      if (sq_pop_v) begin
        sq_head_v = sq_head_v + 3'd1;
        sq_cnt_v  = sq_cnt_v - 4'd1;
      end

      // Launch next DMEM transaction: SQ drain ALWAYS takes priority over refill
      // so shared RAM is 100% up-to-date before any Tile-L0 miss refills!
      if (!pod_sq_draining_q && !sq_pop_v && (sq_cnt_v != 4'd0)) begin
        if (!pod_sq_slice_q[sq_head_v] && (pod_dm0_st_q == POD_DM_IDLE)) begin
          pod_sq_draining_q    <= 1'b1;
          pod_sq_drain_slice_q <= 1'b0;
          pod_dm0_st_q         <= POD_DM_REQ;
          pod_dm0_for_sq_q     <= 1'b1;
          pod_dm0_we_q         <= 1'b1;
          pod_dm0_addr_q       <= pod_sq_addr_q[sq_head_v];
          pod_dm0_wstrb_q      <= pod_sq_wstrb_q[sq_head_v];
          pod_dm0_wdata_q      <= pod_sq_wdata_q[sq_head_v];
        end else if (pod_sq_slice_q[sq_head_v] && (pod_dm1_st_q == POD_DM_IDLE)) begin
          pod_sq_draining_q    <= 1'b1;
          pod_sq_drain_slice_q <= 1'b1;
          pod_dm1_st_q         <= POD_DM_REQ;
          pod_dm1_for_sq_q     <= 1'b1;
          pod_dm1_we_q         <= 1'b1;
          pod_dm1_addr_q       <= pod_sq_addr_q[sq_head_v];
          pod_dm1_wstrb_q      <= pod_sq_wstrb_q[sq_head_v];
          pod_dm1_wdata_q      <= pod_sq_wdata_q[sq_head_v];
        end
      end else if (sq_cnt_v == 4'd0) begin
        // Issue Tile-L0 refill or uncached load beats when SQ is completely drained
        if ((pod_dm0_st_q == POD_DM_IDLE) && !fusion_trans_hold) begin
          if (pod_ld0_st_q == POD_LD_REFILL) begin
            pod_dm0_st_q     <= POD_DM_REQ;
            pod_dm0_for_sq_q <= 1'b0;
            pod_dm0_we_q     <= 1'b0;
            pod_dm0_addr_q   <= {pod_ld0_addr_q[63:6], pod_ld0_beat_q, 3'd0};
            pod_dm0_wstrb_q  <= 8'd0;
            pod_dm0_wdata_q  <= 64'd0;
          end else if (pod_ld0_st_q == POD_LD_UNCACHED) begin
            pod_dm0_st_q     <= POD_DM_REQ;
            pod_dm0_for_sq_q <= 1'b0;
            pod_dm0_we_q     <= 1'b0;
            pod_dm0_addr_q   <= {pod_ld0_addr_q[63:3], 3'd0};
            pod_dm0_wstrb_q  <= 8'd0;
            pod_dm0_wdata_q  <= 64'd0;
          end
        end
        if ((pod_dm1_st_q == POD_DM_IDLE) && !fusion_trans_hold) begin
          if (pod_ld1_st_q == POD_LD_REFILL) begin
            pod_dm1_st_q     <= POD_DM_REQ;
            pod_dm1_for_sq_q <= 1'b0;
            pod_dm1_we_q     <= 1'b0;
            pod_dm1_addr_q   <= {pod_ld1_addr_q[63:6], pod_ld1_beat_q, 3'd0};
            pod_dm1_wstrb_q  <= 8'd0;
            pod_dm1_wdata_q  <= 64'd0;
          end else if (pod_ld1_st_q == POD_LD_UNCACHED) begin
            pod_dm1_st_q     <= POD_DM_REQ;
            pod_dm1_for_sq_q <= 1'b0;
            pod_dm1_we_q     <= 1'b0;
            pod_dm1_addr_q   <= {pod_ld1_addr_q[63:3], 3'd0};
            pod_dm1_wstrb_q  <= 8'd0;
            pod_dm1_wdata_q  <= 64'd0;
          end
        end
      end

      // ---------------------------------------------------------------------
      // 2. Mode-Transition Quiescence Barrier (`FS_STOP_ADMIT/DRAIN/SPLIT/RESTORE`)
      // ---------------------------------------------------------------------
      if (fusion_trans_hold) begin
        // Flush fetch queues & resync fetch PCs to exact committed architectural PCs
        pod_s0_fq_head_q <= 3'd0;
        pod_s0_fq_tail_q <= 3'd0;
        pod_s0_fq_cnt_q  <= 4'd0;
        pod_s1_fq_head_q <= 3'd0;
        pod_s1_fq_tail_q <= 3'd0;
        pod_s1_fq_cnt_q  <= 4'd0;
        pod_s0_if_pc_q   <= pod_s0_pc_q;
        pod_s1_if_pc_q   <= pod_s1_pc_q;
        pod_ld0_st_q           <= POD_LD_IDLE;
        pod_ld1_st_q           <= POD_LD_IDLE;
        pod_ld0_refill_dirty_q <= 1'b0;
        pod_ld1_refill_dirty_q <= 1'b0;
        pod_f_hold_n_q         <= 3'd0;
        pod_s0_hold_n_q        <= 2'd0;
        pod_s1_hold_n_q        <= 2'd0;
        rd_slice_q             <= 32'd0;
        rd_fresh_q             <= 32'd0;

        // Drain any remaining in-flight IMEM responses cleanly
        if (pod_s0_if_pend_q && c0_imem_rsp_valid_i && pod_c0_imem_rsp_ready) begin
          pod_s0_if_pend_q <= 1'b0;
          pod_s0_if_kill_q <= 1'b0;
        end else if (pod_s0_if_pend_q) begin
          pod_s0_if_kill_q <= 1'b1;
        end
        if (pod_s1_if_pend_q && c1_imem_rsp_valid_i && pod_c1_imem_rsp_ready) begin
          pod_s1_if_pend_q <= 1'b0;
          pod_s1_if_kill_q <= 1'b0;
        end else if (pod_s1_if_pend_q) begin
          pod_s1_if_kill_q <= 1'b1;
        end
      end else if (fusion_active) begin
        // -------------------------------------------------------------------
        // 3A. FUSED MODE (`FS_FUSED_RUN`) Execution, Steering & Fetch Update
        // -------------------------------------------------------------------
        // 1-cycle pod ring broadcast clears previous cycle's freshness
        fresh_next_v = 32'd0;

        // Telemetry updates
        if (f_remote_stall_c) pod_remote_stall_cnt_q <= pod_remote_stall_cnt_q + 32'd1;
        if (f_lsq_stall_c)    pod_lsq_stall_cnt_q    <= pod_lsq_stall_cnt_q + 32'd1;

        // Load slot FSM updates
        if (f_commit_now_c) begin
          pod_ld0_st_q           <= POD_LD_IDLE;
          pod_ld1_st_q           <= POD_LD_IDLE;
          pod_ld0_refill_dirty_q <= 1'b0;
          pod_ld1_refill_dirty_q <= 1'b0;
          pod_f_hold_n_q         <= 3'd0;
          pod_s0_pc_q            <= f_next_pc_c;
          pod_s0_retire_cnt_q    <= pod_s0_retire_cnt_q + {29'd0, f_n_c};
          pod_global_seq_q       <= pod_global_seq_q + {5'd0, f_n_c};
          pod_co_steered_cnt_q   <= pod_co_steered_cnt_q +
                                    {29'd0, (pod_f_holding_c ? pod_f_hold_co_q : f_co_steer_add_c)};
          pod_local_bypass_cnt_q <= pod_local_bypass_cnt_q +
                                    {29'd0, (pod_f_holding_c ? pod_f_hold_lb_q : f_local_byp_add_c)};
          pod_lsq_fwd_cnt_q      <= pod_lsq_fwd_cnt_q + {30'd0, f_lsq_fwd_add_c};
          steer_rr_q             <= ~steer_rr_q;
          if (f_halted_c) pod_s0_halted_q <= 1'b1;

          for (int unsigned k = 0; k < POD_MAX_W; k++) begin
            if (3'(k) < f_n_c) begin
              if (f_reg_we_c[k]) begin
                pod_s0_rf_valid_q[f_rd_c[k]] <= 1'b1;
                rd_slice_q[f_rd_c[k]]        <= f_slice_c[k];
                fresh_next_v[f_rd_c[k]]       = 1'b1;
              end
              if (f_is_st_c[k]) begin
                sq_tail_v = sq_tail_v + 3'd1;
                sq_cnt_v  = sq_cnt_v + 4'd1;
              end
            end
          end
        end else if (f_hold_start_c) begin
          // Latch frozen bundle length & slice assignment for hold duration
          pod_f_hold_n_q  <= f_n_c;
          pod_f_hold_co_q <= f_co_steer_add_c;
          pod_f_hold_lb_q <= f_local_byp_add_c;
          for (int unsigned k = 0; k < POD_MAX_W; k++) begin
            pod_f_hold_slice_q[k] <= f_slice_c[k];
          end
          // Start waiting on 1 or 2 Tile-L0 / refill loads in parallel!
          if (f_ld0_need_c) begin
            pod_ld0_addr_q         <= f_ld0_addr_c;
            pod_ld0_beat_q         <= 3'd0;
            pod_ld0_refill_dirty_q <= 1'b0;
            if (!mosaic_cfg_pkg::mosaic_pa_cacheable(f_ld0_addr_c)) pod_ld0_st_q <= POD_LD_UNCACHED;
            else if (pod_l0_s0_conflict_w)                          pod_ld0_st_q <= POD_LD_RETRY;
            else if (pod_l0_s0_req_hit_w)                           pod_ld0_st_q <= POD_LD_WAIT_L0;
            else                                                    pod_ld0_st_q <= POD_LD_REFILL;
          end
          if (f_ld1_need_c) begin
            pod_ld1_addr_q         <= f_ld1_addr_c;
            pod_ld1_beat_q         <= 3'd0;
            pod_ld1_refill_dirty_q <= 1'b0;
            if (!mosaic_cfg_pkg::mosaic_pa_cacheable(f_ld1_addr_c)) pod_ld1_st_q <= POD_LD_UNCACHED;
            else if (pod_l0_s1_conflict_w)                          pod_ld1_st_q <= POD_LD_RETRY;
            else if (pod_l0_s1_req_hit_w)                           pod_ld1_st_q <= POD_LD_WAIT_L0;
            else                                                    pod_ld1_st_q <= POD_LD_REFILL;
          end
        end else if (pod_f_holding_c) begin
          // Advance held Slot 0
          unique case (pod_ld0_st_q)
            POD_LD_RETRY: begin
              if (!pod_l0_s0_conflict_w) begin
                if (pod_l0_s0_req_hit_w) pod_ld0_st_q <= POD_LD_WAIT_L0;
                else begin
                  pod_ld0_st_q           <= POD_LD_REFILL;
                  pod_ld0_beat_q         <= 3'd0;
                  pod_ld0_refill_dirty_q <= 1'b0;
                end
              end
            end
            POD_LD_WAIT_L0: begin
              if (pod_l0_s0_rsp_valid_w) begin
                pod_ld0_saved_q <= pod_l0_s0_rsp_rdata_w;
                pod_ld0_st_q    <= POD_LD_DONE;
              end
            end
            POD_LD_REFILL: begin
              if (pod_ld0_snoop_hit_c) pod_ld0_refill_dirty_q <= 1'b1;
              if (pod_dm0_rsp_fire_c && !pod_dm0_for_sq_q) begin
                if (pod_ld0_beat_q == 3'd7) begin
                  if (pod_ld0_refill_dirty_q) begin
                    pod_ld0_beat_q         <= 3'd0;
                    pod_ld0_refill_dirty_q <= 1'b0;
                  end else begin
                    pod_ld0_saved_q <= pod_s0_fbuf_next_c[{pod_ld0_addr_q[5:3], 6'd0} +: 64];
                    pod_ld0_st_q    <= POD_LD_DONE;
                  end
                end else begin
                  pod_ld0_beat_q <= pod_ld0_beat_q + 3'd1;
                end
              end
            end
            POD_LD_UNCACHED: begin
              if (pod_dm0_rsp_fire_c && !pod_dm0_for_sq_q) begin
                pod_ld0_saved_q <= pod_c0_dmem_rsp_rdata_c;
                pod_ld0_st_q    <= POD_LD_DONE;
              end
            end
            default: ;
          endcase

          // Advance held Slot 1
          unique case (pod_ld1_st_q)
            POD_LD_RETRY: begin
              if (!pod_l0_s1_conflict_w) begin
                if (pod_l0_s1_req_hit_w) pod_ld1_st_q <= POD_LD_WAIT_L0;
                else begin
                  pod_ld1_st_q           <= POD_LD_REFILL;
                  pod_ld1_beat_q         <= 3'd0;
                  pod_ld1_refill_dirty_q <= 1'b0;
                end
              end
            end
            POD_LD_WAIT_L0: begin
              if (pod_l0_s1_rsp_valid_w) begin
                pod_ld1_saved_q <= pod_l0_s1_rsp_rdata_w;
                pod_ld1_st_q    <= POD_LD_DONE;
              end
            end
            POD_LD_REFILL: begin
              if (pod_ld1_snoop_hit_c) pod_ld1_refill_dirty_q <= 1'b1;
              if (pod_dm1_rsp_fire_c && !pod_dm1_for_sq_q) begin
                if (pod_ld1_beat_q == 3'd7) begin
                  if (pod_ld1_refill_dirty_q) begin
                    pod_ld1_beat_q         <= 3'd0;
                    pod_ld1_refill_dirty_q <= 1'b0;
                  end else begin
                    pod_ld1_saved_q <= pod_s1_fbuf_next_c[{pod_ld1_addr_q[5:3], 6'd0} +: 64];
                    pod_ld1_st_q    <= POD_LD_DONE;
                  end
                end else begin
                  pod_ld1_beat_q <= pod_ld1_beat_q + 3'd1;
                end
              end
            end
            POD_LD_UNCACHED: begin
              if (pod_dm1_rsp_fire_c && !pod_dm1_for_sq_q) begin
                pod_ld1_saved_q <= pod_c1_dmem_rsp_rdata_c;
                pod_ld1_st_q    <= POD_LD_DONE;
              end
            end
            default: ;
          endcase
        end

        rd_fresh_q <= fresh_next_v;

        // Fused Fetch Queue & Lockstep Dual-Port IMEM Pipeline
        f_fire_if_v = pod_c0_imem_req_valid && c0_imem_req_ready_i &&
                      pod_c1_imem_req_valid && c1_imem_req_ready_i;

        if (pod_f_flush_c) begin
          pod_s0_fq_head_q <= 3'd0;
          pod_s0_fq_tail_q <= 3'd0;
          pod_s0_fq_cnt_q  <= 4'd0;
          pod_s0_if_pc_q   <= f_commit_now_c ? f_next_pc_c : pod_s0_pc_q;
          if (pod_f_rsp_both_c) begin
            pod_s0_if_pend_q <= 1'b0;
            pod_s1_if_pend_q <= 1'b0;
            pod_s0_if_kill_q <= 1'b0;
            pod_s1_if_kill_q <= 1'b0;
          end else if (pod_s0_if_pend_q || pod_s1_if_pend_q) begin
            pod_s0_if_kill_q <= 1'b1;
            pod_s1_if_kill_q <= 1'b1;
          end
        end else begin
          if (f_commit_now_c) begin
            pod_s0_fq_head_q <= pod_s0_fq_head_q + f_n_c;
          end
          if (pod_f_rsp_both_c && !pod_s0_if_kill_q) begin
            pod_s0_fq_tail_q <= pod_s0_fq_tail_q + 3'(POD_MAX_W);
          end
          pod_s0_fq_cnt_q <= pod_s0_fq_after_pop_c;

          if (f_fire_if_v) begin
            pod_s0_if_pc_q   <= pod_s0_if_pc_q + 64'(POD_MAX_W * 4);
            pod_s0_if_pend_q <= 1'b1;
            pod_s1_if_pend_q <= 1'b1;
            pod_s0_if_kill_q <= 1'b0;
            pod_s1_if_kill_q <= 1'b0;
          end else if (pod_f_rsp_both_c) begin
            pod_s0_if_pend_q <= 1'b0;
            pod_s1_if_pend_q <= 1'b0;
            pod_s0_if_kill_q <= 1'b0;
            pod_s1_if_kill_q <= 1'b0;
          end
        end
      end else begin
        // -------------------------------------------------------------------
        // 3B. SPLIT MODE (`FS_INDEPENDENT`) Independent Slice 0 & Slice 1
        // -------------------------------------------------------------------
        rd_fresh_q <= 32'd0;

        // Slice 0 Commit / Load FSM
        if (s0_lsq_stall_c || s1_lsq_stall_c) begin
          pod_lsq_stall_cnt_q <= pod_lsq_stall_cnt_q + 32'd1;
        end
        if (s0_commit_now_c && s0_lsq_fwd_c) begin
          pod_lsq_fwd_cnt_q <= pod_lsq_fwd_cnt_q + 32'd1;
        end
        if (s1_commit_now_c && s1_lsq_fwd_c) begin
          pod_lsq_fwd_cnt_q <= pod_lsq_fwd_cnt_q + 32'd1;
        end

        if (s0_commit_now_c) begin
          pod_ld0_st_q           <= POD_LD_IDLE;
          pod_ld0_refill_dirty_q <= 1'b0;
          pod_s0_hold_n_q        <= 2'd0;
          pod_s0_pc_q            <= s0_next_pc_c;
          pod_s0_retire_cnt_q    <= pod_s0_retire_cnt_q + {30'd0, s0_n_c};
          pod_global_seq_q       <= pod_global_seq_q + {6'd0, s0_n_c};
          if (s0_halted_c) pod_s0_halted_q <= 1'b1;
          for (int unsigned k = 0; k < POD_W; k++) begin
            if (2'(k) < s0_n_c) begin
              if (s0_reg_we_c[k]) pod_s0_rf_valid_q[s0_rd_c[k]] <= 1'b1;
              if (s0_is_st_c[k]) begin
                sq_tail_v = sq_tail_v + 3'd1;
                sq_cnt_v  = sq_cnt_v + 4'd1;
              end
            end
          end
        end else if (s0_hold_start_c) begin
          pod_s0_hold_n_q        <= s0_n_c;
          pod_ld0_addr_q         <= s0_ld_addr_c;
          pod_ld0_beat_q         <= 3'd0;
          pod_ld0_refill_dirty_q <= 1'b0;
          if (!mosaic_cfg_pkg::mosaic_pa_cacheable(s0_ld_addr_c)) pod_ld0_st_q <= POD_LD_UNCACHED;
          else if (pod_l0_s0_req_hit_w)                           pod_ld0_st_q <= POD_LD_WAIT_L0;
          else                                                    pod_ld0_st_q <= POD_LD_REFILL;
        end else if (pod_ld0_st_q == POD_LD_REFILL) begin
          if (pod_ld0_snoop_hit_c) pod_ld0_refill_dirty_q <= 1'b1;
          if (pod_dm0_rsp_fire_c && !pod_dm0_for_sq_q) begin
            if (pod_ld0_beat_q == 3'd7) begin
              pod_ld0_beat_q         <= 3'd0;
              pod_ld0_refill_dirty_q <= 1'b0;
            end else begin
              pod_ld0_beat_q <= pod_ld0_beat_q + 3'd1;
            end
          end
        end

        // Slice 1 Commit / Load FSM (100% independent of Slice 0!)
        if (s1_commit_now_c) begin
          pod_ld1_st_q           <= POD_LD_IDLE;
          pod_ld1_refill_dirty_q <= 1'b0;
          pod_s1_hold_n_q        <= 2'd0;
          pod_s1_pc_q            <= s1_next_pc_c;
          pod_s1_retire_cnt_q    <= pod_s1_retire_cnt_q + {30'd0, s1_n_c};
          if (s1_halted_c) pod_s1_halted_q <= 1'b1;
          for (int unsigned k = 0; k < POD_W; k++) begin
            if (2'(k) < s1_n_c) begin
              if (s1_reg_we_c[k]) pod_s1_rf_valid_q[s1_rd_c[k]] <= 1'b1;
              if (s1_is_st_c[k]) begin
                sq_tail_v = sq_tail_v + 3'd1;
                sq_cnt_v  = sq_cnt_v + 4'd1;
              end
            end
          end
        end else if (s1_hold_start_c) begin
          pod_s1_hold_n_q        <= s1_n_c;
          pod_ld1_addr_q         <= s1_ld_addr_c;
          pod_ld1_beat_q         <= 3'd0;
          pod_ld1_refill_dirty_q <= 1'b0;
          if (!mosaic_cfg_pkg::mosaic_pa_cacheable(s1_ld_addr_c)) pod_ld1_st_q <= POD_LD_UNCACHED;
          else if (pod_l0_s1_req_hit_w)                           pod_ld1_st_q <= POD_LD_WAIT_L0;
          else                                                    pod_ld1_st_q <= POD_LD_REFILL;
        end else if (pod_ld1_st_q == POD_LD_REFILL) begin
          if (pod_ld1_snoop_hit_c) pod_ld1_refill_dirty_q <= 1'b1;
          if (pod_dm1_rsp_fire_c && !pod_dm1_for_sq_q) begin
            if (pod_ld1_beat_q == 3'd7) begin
              pod_ld1_beat_q         <= 3'd0;
              pod_ld1_refill_dirty_q <= 1'b0;
            end else begin
              pod_ld1_beat_q <= pod_ld1_beat_q + 3'd1;
            end
          end
        end

        // Slice 0 Split Fetch Queue
        s0_fire_if_v = pod_c0_imem_req_valid && c0_imem_req_ready_i;
        if (pod_s0_flush_c) begin
          pod_s0_fq_head_q <= 3'd0;
          pod_s0_fq_tail_q <= 3'd0;
          pod_s0_fq_cnt_q  <= 4'd0;
          pod_s0_if_pc_q   <= s0_next_pc_c;
          if (pod_s0_rsp_pop_c) begin
            pod_s0_if_pend_q <= 1'b0;
            pod_s0_if_kill_q <= 1'b0;
          end else if (pod_s0_if_pend_q) begin
            pod_s0_if_kill_q <= 1'b1;
          end
        end else begin
          if (s0_commit_now_c) pod_s0_fq_head_q <= pod_s0_fq_head_q + {1'b0, s0_n_c};
          if (pod_s0_rsp_pop_c && !pod_s0_if_kill_q) pod_s0_fq_tail_q <= pod_s0_fq_tail_q + 3'(POD_W);
          pod_s0_fq_cnt_q <= pod_s0_fq_after_pop_c;
          if (s0_fire_if_v) begin
            pod_s0_if_pc_q   <= pod_s0_if_pc_q + 64'(POD_W * 4);
            pod_s0_if_pend_q <= 1'b1;
            pod_s0_if_kill_q <= 1'b0;
          end else if (pod_s0_rsp_pop_c) begin
            pod_s0_if_pend_q <= 1'b0;
            pod_s0_if_kill_q <= 1'b0;
          end
        end

        // Slice 1 Split Fetch Queue
        s1_fire_if_v = pod_c1_imem_req_valid && c1_imem_req_ready_i;
        if (pod_s1_flush_c) begin
          pod_s1_fq_head_q <= 3'd0;
          pod_s1_fq_tail_q <= 3'd0;
          pod_s1_fq_cnt_q  <= 4'd0;
          pod_s1_if_pc_q   <= s1_next_pc_c;
          if (pod_s1_rsp_pop_c) begin
            pod_s1_if_pend_q <= 1'b0;
            pod_s1_if_kill_q <= 1'b0;
          end else if (pod_s1_if_pend_q) begin
            pod_s1_if_kill_q <= 1'b1;
          end
        end else begin
          if (s1_commit_now_c) pod_s1_fq_head_q <= pod_s1_fq_head_q + {1'b0, s1_n_c};
          if (pod_s1_rsp_pop_c && !pod_s1_if_kill_q) pod_s1_fq_tail_q <= pod_s1_fq_tail_q + 3'(POD_W);
          pod_s1_fq_cnt_q <= pod_s1_fq_after_pop_c;
          if (s1_fire_if_v) begin
            pod_s1_if_pc_q   <= pod_s1_if_pc_q + 64'(POD_W * 4);
            pod_s1_if_pend_q <= 1'b1;
            pod_s1_if_kill_q <= 1'b0;
          end else if (pod_s1_rsp_pop_c) begin
            pod_s1_if_pend_q <= 1'b0;
            pod_s1_if_kill_q <= 1'b0;
          end
        end
      end

      pod_sq_head_q <= sq_head_v;
      pod_sq_tail_q <= sq_tail_v;
      pod_sq_cnt_q  <= sq_cnt_v;
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  wire pod_unused_aux_c = pod_prev_fused_q ^ pod_sq_drain_slice_q ^
                          (^f_ld0_lane_c) ^ (^f_ld1_lane_c) ^ s0_ld_lane_c ^ s1_ld_lane_c ^
                          (^f_mem_f3_c[0]) ^ (^s0_mf3_c[0]) ^ (^s1_mf3_c[0]) ^
                          (^f_is_ld_c[0]) ^ (^s0_is_ld_c[0]) ^ (^s1_is_ld_c[0]) ^
                          (^pod_s0_dbg_reg_w) ^ (^pod_s1_dbg_reg_w) ^
                          (^pod_co_steered_cnt_q) ^ (^pod_local_bypass_cnt_q) ^
                          (^pod_remote_stall_cnt_q) ^ (^pod_lsq_fwd_cnt_q) ^ (^pod_lsq_stall_cnt_q) ^
                          (^pod_l0_dual_bank_hit_cnt_w) ^ (^pod_l0_flash_inv_cnt_w) ^
                          (^pod_l0_bank_conflict_cnt_w);
  /* verilator lint_on UNUSEDSIGNAL */
  end // g_legacy_pod_engine

endmodule : mosaic_fused_dualcore

`default_nettype wire
