// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// w4_pod_top.sv -- Canonical MosaicRV W4 Pod Product Top
//                  (2xW2 Split <-> 1xW4 Fused <-> D=2 MR-S-DCLS Lockstep).
//
// Instantiates canonical `rtl/core/backend/mosaic_fused_dualcore.sv` in True Hardware
// Pod mode (`TRUE_POD_EN = 1'b1`, `ENABLE_TRIMODE_DCLS = 1'b1`,
// `L0_XOR_BANK_HASH = 1'b1`, `L0_SYNC_TAG_RD = 1'b1`, `DCLS_TIME_SKEW = 2`)
// with two live RVA23 `mosaic_core` slices, coherent Split/Merge Tile-L0
// (`4 KiB + 4 KiB` SWMR <-> unified `8 KiB` `pa[6]^pa[12]` 2-bank 1RW SRAMs),
// WB-L1D transition drain-flush barrier, and full `RET_W=4` DCLS lockstep
// safety controller with pre-publication external store clamp
// (`dcls_escaped_stores_o == 0`).
//
// Zero duplicated core RTL; zero hierarchical references; zero `$mod`/`$div`.
// Lint-clean under Verilator -Wall and slang-tidy.
// ============================================================================

`ifndef W4_POD_TOP_SV_
`define W4_POD_TOP_SV_

`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*c0_local_*_cnt_o*"
lint_off -rule PINMISSING -file "*" -match "*c1_donor_*_cnt_o*"
lint_off -rule PINMISSING -file "*" -match "*l0_bank*_hits_o*"
lint_off -rule PINMISSING -file "*" -match "*mode_transition_cyc_o*"
lint_off -rule PINMISSING -file "*" -match "*last_transition_cyc_o*"
lint_off -rule PINMISSING -file "*" -match "*tma_pmu_*"
lint_off -rule PINMISSING -file "*" -match "*tma_diag_pmu_*"
lint_off -rule PINMISSING -file "*" -match "*chimera_*"
lint_off -rule UNDRIVEN -file "*/rtl/core/backend/mosaic_core.sv" -match "*vec_*_busy*"
lint_off -rule UNUSEDSIGNAL -file "*/rtl/core/backend/mosaic_core.sv" -match "*vec_*"
lint_off -rule UNDRIVEN -file "*/rtl/core/fpu_vpu/mosaic_core_vec_subsys.sv" -match "*vec_*_busy*"
lint_off -rule UNUSEDSIGNAL -file "*/rtl/core/fpu_vpu/mosaic_core_vec_subsys.sv" -match "*vec_*"
lint_off -rule SYNCASYNCNET -file "*/rtl/core/backend/mosaic_cfi_unit.sv" -match "*rst_n*"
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

module w4_pod_top #(
    parameter logic [63:0] CORE0_RESET_PC          = mosaic_cfg_pkg::MOSAIC_RESET_VECTOR,
    parameter logic [63:0] CORE1_RESET_PC          = mosaic_cfg_pkg::MOSAIC_RESET_VECTOR,
    parameter int unsigned BASE_WIDTH              = 2,
    parameter bit          TRUE_DONOR_POD_EN       = 1'b1,
    parameter int unsigned RST_SYNC_STAGES         = 2,
    parameter bit          SPLIT_W2_PACE_EN        = 1'b0,
    parameter int unsigned POD_L0_BANK_LINES       = (BASE_WIDTH >= 4) ? 128 : 64,
    parameter int unsigned COH_DIR_LINES           = 64,
    parameter int unsigned DCLS_TIME_SKEW          = 2,
    parameter logic [31:0] PRODUCT_ID              = (BASE_WIDTH == 4) ? 32'h5738_5044 : 32'h5734_5044,
    // Canonical W4_STD_PROD SKU parameters forwarded to both mosaic_core slices
    parameter bit          VEC_ENABLE              = 1'b1,
    parameter int unsigned BR_CKPTS                = 8,
    parameter bit          VEC_COMPACT_PIPE128     = 1'b1,
    parameter bit          GENERATE_UNCONV         = 1'b0,
    parameter bit          PMM_PMLEN16_EN          = 1'b0,
    parameter bit          ENABLE_PG16K            = 1'b1,
    parameter int unsigned CORE_FE_LBUF_LINES      = 4,
    parameter int unsigned CORE_LB_DEPTH           = 16,
    parameter int unsigned CORE_BPU_UPD_N          = 16,
    parameter int unsigned CORE_FE_PF_N            = 16,
    parameter bit          L1_REG_DOUT_EN          = 1'b0,
    parameter bit          ICG_EN                  = 1'b1,
    // Wave 25 full-stack & lean F2 parameter synchronization
    parameter bit          ENABLE_LLB              = GENERATE_UNCONV,
    parameter bit          ENABLE_W22_CSRS         = 1'b1,
    parameter bit          ENABLE_AUX6_RENAME      = 1'b1,
    parameter bit          ENABLE_CHIMERA_VM_FETCH = 1'b0,
    parameter bit          SYNC_PRED_SRAM          = 1'b1,
    parameter bit          ENABLE_CORE_TILE_L0     = GENERATE_UNCONV,
    parameter bit          USE_ICS55_HARD_SRAM     = 1'b0,
    parameter bit          OMNI_EN                 = ENABLE_CHIMERA_VM_FETCH,
    parameter bit          COLD_SHADOW_BANK_EN     = OMNI_EN,
    parameter bit          CHIMERA_NANO_EN         = 1'b0,
    parameter int unsigned CORE_TLB_SETS           = 16,
    parameter int unsigned CORE_TLB_WAYS           = 4,
    parameter bit          ENABLE_TMA_PMU          = 1'b0,
    parameter int unsigned POD_STEER_MODE          = 1,
    parameter int unsigned POD_STEER_BIAS          = 2,
    // Derived geometry widths
    localparam int unsigned XLEN                = mosaic_cfg_pkg::MOSAIC_XLEN,
    localparam int unsigned FETCH_N             = mosaic_cfg_pkg::MOSAIC_FETCH_OUTSTANDING,
    localparam int unsigned REQ_ID_W            = (FETCH_N <= 1) ? 1 : $clog2(FETCH_N),
    localparam int unsigned ROB_N               = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES,
    localparam int unsigned EPOCH_W             = (ROB_N <= 1) ? 2 : ($clog2(ROB_N) + 1),
    localparam int unsigned RET_N               = mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH
) (
    // --------------------------------------------------- Clock & Resets
    input  logic                          clk_i,
    input  logic                          rst_ni,           // Active-low warm reset
    input  logic                          safety_rst_ni,    // Active-low cold safety reset
    output logic                          rst_sync_o,       // Active-high synchronized reset
    input  logic                          dft_rst_bypass_i  = 1'b0,
    input  logic                          dft_rst_ni        = 1'b1,

    // ------------------------------------------------- Runtime Controls
    input  logic [1:0]                    core_en_i,
    input  logic                          cache_en_i,
    input  logic                          fab_dyn_i,
    input  logic                          fe_bpu_en_i,
    input  logic                          fe_fast_fetch_en_i,
    input  logic                          coh_xbar_en_i,
    input  logic                          peer_l1_snoop_en_i    = 1'b1,
    input  logic                          split_w2_pace_en_i    = SPLIT_W2_PACE_EN,
    input  logic [1:0]                    split_w2_pace_mode_i  = 2'd0,
    input  logic                          fused_donor_exec_en_i = 1'b1,
    input  logic                          pod_l0_en_i           = 1'b1,

    // ------------------------------------- Tri-Mode Pod & DCLS Requests
    input  logic                          fuse_req_i,
    input  logic                          split_req_i,
    input  logic                          sw_coop_ack_i,
    input  logic [7:0]                    pending_obligations_i,
    input  logic                          asid_override_en_i    = 1'b0,
    input  logic [15:0]                   c0_asid_override_i    = 16'd0,
    input  logic [15:0]                   c1_asid_override_i    = 16'd0,
    input  logic                          fault_or_irq_i        = 1'b0,
    input  logic                          lockstep_req_i        = 1'b0,
    input  logic                          lockstep_exit_req_i   = 1'b0,
    input  logic                          lockstep_hard_lock_i  = 1'b0,
    input  logic                          dcls_sync_state_done_i = 1'b1,
    input  logic                          dcls_ecc_dbe_i        = 1'b0,

    // ------------------------------- Online BIST & Slice-1 Fault Inject
    input  logic                          dcls_selftest_en_i    = 1'b0,
    input  logic                          dcls_inj_err_i        = 1'b0,
    input  logic [2:0]                    dcls_inj_field_sel_i  = 3'd0,
    input  logic                          dcls_inj_fsm_seu_i    = 1'b0,
    input  logic                          s1_inj_ret_val_flip_i = 1'b0,
    input  logic                          s1_inj_ret_pc_flip_i  = 1'b0,
    input  logic                          s1_inj_st_data_flip_i = 1'b0,
    input  logic                          s1_inj_st_addr_flip_i = 1'b0,

    // ----------------------------------------- Pod Interrupts & Counter
    input  logic [15:0]                   pod_irq_vec_i         = 16'd0,
    input  logic [63:0]                   pod_mtime_i           = 64'd0,

    // ---------------------------------------- Core 0 Native IMEM / DMEM
    output logic                          c0_imem_req_valid_o,
    input  logic                          c0_imem_req_ready_i,
    output logic [XLEN-1:0]               c0_imem_req_addr_o,
    output logic [2:0]                    c0_imem_req_size_o,
    output logic [REQ_ID_W-1:0]           c0_imem_req_id_o,
    output logic [EPOCH_W-1:0]            c0_imem_req_epoch_o,
    input  logic                          c0_imem_rsp_valid_i,
    output logic                          c0_imem_rsp_ready_o,
    input  logic [XLEN-1:0]               c0_imem_rsp_rdata_i,
    input  logic                          c0_imem_rsp_fault_i,
    input  logic [REQ_ID_W-1:0]           c0_imem_rsp_id_i,
    input  logic [EPOCH_W-1:0]            c0_imem_rsp_epoch_i,
    input  logic [2:0]                    c0_imem_rsp_len_i,

    output logic                          c0_dmem_req_valid_o,
    input  logic                          c0_dmem_req_ready_i,
    output logic                          c0_dmem_req_we_o,
    output logic                          c0_dmem_req_dirty_wb_o,
    output logic [XLEN-1:0]               c0_dmem_req_addr_o,
    output logic [2:0]                    c0_dmem_req_size_o,
    output logic [7:0]                    c0_dmem_req_wstrb_o,
    output logic [XLEN-1:0]               c0_dmem_req_wdata_o,
    output logic                          c0_dmem_req_amo_o,
    output logic [3:0]                    c0_dmem_req_amo_op_o,
    output logic                          c0_dmem_req_aq_o,
    output logic                          c0_dmem_req_rl_o,
    input  logic                          c0_dmem_rsp_valid_i,
    output logic                          c0_dmem_rsp_ready_o,
    input  logic [XLEN-1:0]               c0_dmem_rsp_rdata_i,
    input  logic                          c0_dmem_rsp_fault_i,
    input  logic                          c0_ext_write_valid_i  = 1'b0,
    input  logic [63:0]                   c0_ext_write_addr_i   = 64'd0,
    input  logic [3:0]                    c0_ext_write_bytes_i  = 4'd0,
    input  logic                          c0_snoop_inv_all_i    = 1'b0,

    // ---------------------------------------- Core 1 Native IMEM / DMEM
    output logic                          c1_imem_req_valid_o,
    input  logic                          c1_imem_req_ready_i,
    output logic [XLEN-1:0]               c1_imem_req_addr_o,
    output logic [2:0]                    c1_imem_req_size_o,
    output logic [REQ_ID_W-1:0]           c1_imem_req_id_o,
    output logic [EPOCH_W-1:0]            c1_imem_req_epoch_o,
    input  logic                          c1_imem_rsp_valid_i,
    output logic                          c1_imem_rsp_ready_o,
    input  logic [XLEN-1:0]               c1_imem_rsp_rdata_i,
    input  logic                          c1_imem_rsp_fault_i,
    input  logic [REQ_ID_W-1:0]           c1_imem_rsp_id_i,
    input  logic [EPOCH_W-1:0]            c1_imem_rsp_epoch_i,
    input  logic [2:0]                    c1_imem_rsp_len_i,

    output logic                          c1_dmem_req_valid_o,
    input  logic                          c1_dmem_req_ready_i,
    output logic                          c1_dmem_req_we_o,
    output logic                          c1_dmem_req_dirty_wb_o,
    output logic [XLEN-1:0]               c1_dmem_req_addr_o,
    output logic [2:0]                    c1_dmem_req_size_o,
    output logic [7:0]                    c1_dmem_req_wstrb_o,
    output logic [XLEN-1:0]               c1_dmem_req_wdata_o,
    output logic                          c1_dmem_req_amo_o,
    output logic [3:0]                    c1_dmem_req_amo_op_o,
    output logic                          c1_dmem_req_aq_o,
    output logic                          c1_dmem_req_rl_o,
    input  logic                          c1_dmem_rsp_valid_i,
    output logic                          c1_dmem_rsp_ready_o,
    input  logic [XLEN-1:0]               c1_dmem_rsp_rdata_i,
    input  logic                          c1_dmem_rsp_fault_i,
    input  logic                          c1_ext_write_valid_i  = 1'b0,
    input  logic [63:0]                   c1_ext_write_addr_i   = 64'd0,
    input  logic [3:0]                    c1_ext_write_bytes_i  = 4'd0,
    input  logic                          c1_snoop_inv_all_i    = 1'b0,

    // ------------------------------- Shared Coherent RAM & External DMA
    output logic                          sh_dmem_req_valid_o,
    input  logic                          sh_dmem_req_ready_i   = 1'b0,
    output logic                          sh_dmem_req_we_o,
    output logic                          sh_dmem_req_dirty_wb_o,
    output logic [XLEN-1:0]               sh_dmem_req_addr_o,
    output logic [2:0]                    sh_dmem_req_size_o,
    output logic [7:0]                    sh_dmem_req_wstrb_o,
    output logic [XLEN-1:0]               sh_dmem_req_wdata_o,
    output logic                          sh_dmem_req_amo_o,
    output logic [3:0]                    sh_dmem_req_amo_op_o,
    output logic                          sh_dmem_req_aq_o,
    output logic                          sh_dmem_req_rl_o,
    input  logic                          sh_dmem_rsp_valid_i   = 1'b0,
    output logic                          sh_dmem_rsp_ready_o,
    input  logic [XLEN-1:0]               sh_dmem_rsp_rdata_i   = '0,
    input  logic                          sh_dmem_rsp_fault_i   = 1'b0,

    input  logic                          ext_dma_req_valid_i   = 1'b0,
    output logic                          ext_dma_req_ready_o,
    input  logic [63:0]                   ext_dma_req_addr_i    = 64'd0,
    input  logic [63:0]                   ext_dma_req_wdata_i   = 64'd0,
    input  logic [7:0]                    ext_dma_req_wstrb_i   = 8'd0,
    output logic                          ext_dma_rsp_valid_o,
    output logic                          ext_dma_rsp_fault_o,

    // ------------------------------ Product ID, Tri-Mode & DCLS Safety
    output logic [31:0]                   product_id_o,
    output logic [2:0]                    fusion_state_o,
    output logic                          fusion_active_o,
    output logic                          fusion_protocol_reject_o,
    output logic [4:0]                    fusion_effective_width_o,
    output logic [1:0]                    dcls_active_mode_o,
    output logic [6:0]                    dcls_fsm_state_code_o,
    output logic                          dcls_bus_clamp_o,
    output logic                          dcls_safe_fault_o,
    output logic                          dcls_lockstep_locked_o,
    output logic [1:0]                    dcls_err_dr_o,
    output logic [7:0]                    dcls_fault_cause_mask_o,
    output logic [31:0]                   dcls_lockstep_cyc_o,
    output logic [31:0]                   dcls_fault_cnt_o,
    output logic [31:0]                   dcls_escaped_stores_o,
    output logic                          dcls_irq_mask_o,
    output logic                          wb_drain_done_o,
    output logic [3:0]                    wb_drain_cnt_o,

    // ------------------------------- Tile-L0 & Coherence Observability
    output logic                          l0_mode_fused_o,
    output logic                          l0_barrier_clean_o,
    output logic                          l0_lockstep_mode_o,
    output logic                          l0_snoop_en_o,
    output logic [31:0]                   l0_s0_hit_cnt_o,
    output logic [31:0]                   l0_s1_hit_cnt_o,
    output logic [15:0]                   l0_dual_bank_hit_cnt_o,
    output logic [15:0]                   l0_bank_conflict_cnt_o,
    output logic [31:0]                   l0_snoop_inv_cnt_o,
    output logic [31:0]                   l0_flash_inv_cnt_o,
    output logic [31:0]                   coh_dir_req_ctr_o,
    output logic [31:0]                   coh_snoop_ctr_o,
    output logic [31:0]                   coh_wb_drain_ctr_o,
    output logic [31:0]                   coh_evict_snoop_ctr_o,
    output logic [31:0]                   coh_upg_ctr_o,

    // -------------------------------- Per-Hart Execution Observability
    output logic [31:0]                   c0_commit_ctr_o,
    output logic [XLEN-1:0]               c0_arch_pc_o,
    output logic                          c0_inflight_busy_o,
    output logic                          c0_trap_valid_o,
    output logic                          c0_wfi_halt_o,
    output logic [31:0]                   c0_rob_occupied_o,
    output logic [RET_N-1:0]              c0_ev_valid_o,
    output logic [RET_N*XLEN-1:0]         c0_ev_pc_o,

    output logic [31:0]                   c1_commit_ctr_o,
    output logic [XLEN-1:0]               c1_arch_pc_o,
    output logic                          c1_inflight_busy_o,
    output logic                          c1_trap_valid_o,
    output logic                          c1_wfi_halt_o,
    output logic [31:0]                   c1_rob_occupied_o,
    output logic [RET_N-1:0]              c1_ev_valid_o,
    output logic [RET_N*XLEN-1:0]         c1_ev_pc_o,

    // ------------------------------- Wave 24 P0-9 Per-Core Coherence Exports
    output logic                          c0_coh_wr_valid_o,
    output logic [63:0]                   c0_coh_wr_addr_o,
    output logic [3:0]                    c0_coh_wr_bytes_o,
    output logic                          c0_coh_wr_all_o,
    output logic                          c0_coh_snoop_busy_o,
    output logic                          c1_coh_wr_valid_o,
    output logic [63:0]                   c1_coh_wr_addr_o,
    output logic [3:0]                    c1_coh_wr_bytes_o,
    output logic                          c1_coh_wr_all_o,
    output logic                          c1_coh_snoop_busy_o,

    // ------------------------------- Wave 25 True Dual-Backend Pod PMU Exports
    output logic [31:0]                   c0_local_issue_cnt_o,
    output logic [31:0]                   c0_local_exec_cnt_o,
    output logic [31:0]                   c0_local_wb_cnt_o,
    output logic [31:0]                   c1_donor_issue_cnt_o,
    output logic [31:0]                   c1_donor_exec_cnt_o,
    output logic [31:0]                   c1_donor_wb_cnt_o,
    output logic [31:0]                   l0_bank0_hits_o,
    output logic [31:0]                   l0_bank1_hits_o,
    output logic [31:0]                   mode_transition_cyc_o,
    output logic [31:0]                   last_transition_cyc_o,
    output logic [28*32-1:0]              c0_tma_pmu_flat_o,
    output logic [8*32-1:0]               pod_tma_pmu_flat_o,
    // Wave 27 (P1-PMU-01): Orthogonal Core-0 diagnostic TMA PMU exports
    output logic [24*32-1:0]              c0_tma_diag_pmu_flat_o,
    // Wave 27 (P0-POD-PACK-01): Per-hart external Chimera pack-load & handshake ports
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

  // Canonical Pod Product ID: ASCII "W4PD" (`0x5734_5044`) or "W8PD" (`0x5738_5044`)
  assign product_id_o = PRODUCT_ID;

  // ------------------------------------------------ Reset Synchronizer (2-FF)
  // Asynchronous assert on rst_ni == 0, synchronous deassert after RST_SYNC_STAGES
  // rising clock edges; DFT bypass supported via dft_rst_bypass_i/dft_rst_ni.
  logic rst_sync_c;
  if (RST_SYNC_STAGES == 0) begin : g_rst_bypass
    assign rst_sync_c = !rst_ni;
  end else if (RST_SYNC_STAGES == 1) begin : g_rst_sync_1
    logic rst_pipe_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin : ff_rst_sync_1
      if (!rst_ni) rst_pipe_q <= 1'b1;
      else         rst_pipe_q <= 1'b0;
    end
    assign rst_sync_c = rst_pipe_q;
  end else begin : g_rst_sync
    logic [RST_SYNC_STAGES-1:0] rst_pipe_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin : ff_rst_sync
      if (!rst_ni) rst_pipe_q <= {RST_SYNC_STAGES{1'b1}};
      else         rst_pipe_q <= {rst_pipe_q[RST_SYNC_STAGES-2:0], 1'b0};
    end
    assign rst_sync_c = rst_pipe_q[RST_SYNC_STAGES-1];
  end

  assign rst_sync_o = dft_rst_bypass_i ? !dft_rst_ni : rst_sync_c;

  // Synthesizable DCLS/Tile-L0 telemetry bus unpacked from i_pod (`dcls_obs_en_i = 1'b1`)
  logic [63:0] dcls_obs_word0_w;
  logic [63:0] dcls_obs_word1_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [15:0] coh_obs_flags_w;
  /* verilator lint_on UNUSEDSIGNAL */

  assign c0_coh_wr_valid_o   = coh_obs_flags_w[0];
  assign c0_coh_wr_bytes_o   = coh_obs_flags_w[4:1];
  assign c0_coh_wr_all_o     = coh_obs_flags_w[5];
  assign c0_coh_snoop_busy_o = coh_obs_flags_w[6];
  assign c1_coh_wr_valid_o   = coh_obs_flags_w[7];
  assign c1_coh_wr_bytes_o   = coh_obs_flags_w[11:8];
  assign c1_coh_wr_all_o     = coh_obs_flags_w[12];
  assign c1_coh_snoop_busy_o = coh_obs_flags_w[13];

  assign dcls_active_mode_o      = dcls_obs_word0_w[1:0];
  assign dcls_fsm_state_code_o   = dcls_obs_word0_w[8:2];
  assign dcls_bus_clamp_o        = dcls_obs_word0_w[9];
  assign dcls_safe_fault_o       = dcls_obs_word0_w[10];
  assign dcls_lockstep_locked_o  = dcls_obs_word0_w[11];
  assign dcls_err_dr_o           = dcls_obs_word0_w[13:12];
  assign dcls_fault_cause_mask_o = dcls_obs_word0_w[21:14];
  assign l0_mode_fused_o         = dcls_obs_word0_w[22];
  assign l0_barrier_clean_o      = dcls_obs_word0_w[23];
  assign l0_lockstep_mode_o      = dcls_obs_word0_w[24];
  assign l0_snoop_en_o           = dcls_obs_word0_w[25];
  assign dcls_irq_mask_o         = dcls_obs_word0_w[26];
  assign wb_drain_done_o         = dcls_obs_word0_w[27];
  assign wb_drain_cnt_o          = dcls_obs_word0_w[31:28];
  assign dcls_lockstep_cyc_o     = dcls_obs_word0_w[63:32];

  assign dcls_fault_cnt_o        = dcls_obs_word1_w[31:0];
  assign dcls_escaped_stores_o   = dcls_obs_word1_w[63:32];

  /* verilator lint_off PINCONNECTEMPTY */
  mosaic_fused_dualcore #(
      .CORE0_RESET_PC          (CORE0_RESET_PC),
      .CORE1_RESET_PC          (CORE1_RESET_PC),
      .BASE_WIDTH              (BASE_WIDTH),
      .ENABLE_TRIMODE_DCLS     (1'b1),
      .TRUE_POD_EN             (1'b1),
      .TRUE_DONOR_POD_EN       (TRUE_DONOR_POD_EN),
      .SPLIT_W2_PACE_EN        (SPLIT_W2_PACE_EN),
      .L0_XOR_BANK_HASH        (1'b1),
      .L0_SYNC_TAG_RD          (1'b1),
      .POD_L0_BANK_LINES       (POD_L0_BANK_LINES),
      .COH_DIR_LINES           (COH_DIR_LINES),
      .DCLS_TIME_SKEW          (DCLS_TIME_SKEW),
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
      .ENABLE_CORE_TILE_L0     (ENABLE_CORE_TILE_L0),
      .USE_ICS55_HARD_SRAM     (USE_ICS55_HARD_SRAM),
      .OMNI_EN                 (OMNI_EN),
      .COLD_SHADOW_BANK_EN     (COLD_SHADOW_BANK_EN),
      .CHIMERA_NANO_EN         (CHIMERA_NANO_EN),
      .CORE_TLB_SETS           (CORE_TLB_SETS),
      .CORE_TLB_WAYS           (CORE_TLB_WAYS),
      .ENABLE_TMA_PMU          (ENABLE_TMA_PMU),
      .POD_STEER_MODE          (POD_STEER_MODE),
      .POD_STEER_BIAS          (POD_STEER_BIAS)
  ) i_pod (
      .clk                              (clk_i),
      .rst                              (rst_sync_o),
      .core_en_i                        (core_en_i),
      .fe_fast_fetch_en_i               (fe_fast_fetch_en_i),
      .fe_bpu_en_i                      (fe_bpu_en_i),
      .fab_dyn_i                        (fab_dyn_i),
      .cache_en_i                       (cache_en_i),
      .fuse_req_i                       (fuse_req_i),
      .split_req_i                      (split_req_i),
      .sw_coop_ack_i                    (sw_coop_ack_i),
      .pending_obligations_i            (pending_obligations_i),
      .fused_donor_exec_en_i            (fused_donor_exec_en_i),
      .asid_override_en_i               (asid_override_en_i),
      .c0_asid_override_i               (c0_asid_override_i),
      .c1_asid_override_i               (c1_asid_override_i),
      .fault_or_irq_i                   (fault_or_irq_i),
      .drob_ext_en_i                    (1'b0),
      .drob_alloc_valid_i               (1'b0),
      .drob_alloc_seg_i                 (2'd0),
      .drob_alloc_pc_i                  (64'd0),
      .drob_alloc_rd_i                  (5'd0),
      .drob_comp_valid_i                (1'b0),
      .drob_comp_seq_i                  (8'd0),
      .drob_comp_value_i                (64'd0),
      .drob_comp_fault_i                (1'b0),
      .drob_comp_cause_i                (6'd0),
      .drob_inject_lost_token_i         (1'b0),
      .drob_recover_token_i             (1'b0),

      .c0_imem_req_valid_o              (c0_imem_req_valid_o),
      .c0_imem_req_ready_i              (c0_imem_req_ready_i),
      .c0_imem_req_addr_o               (c0_imem_req_addr_o),
      .c0_imem_req_size_o               (c0_imem_req_size_o),
      .c0_imem_req_id_o                 (c0_imem_req_id_o),
      .c0_imem_req_epoch_o              (c0_imem_req_epoch_o),
      .c0_imem_rsp_valid_i              (c0_imem_rsp_valid_i),
      .c0_imem_rsp_ready_o              (c0_imem_rsp_ready_o),
      .c0_imem_rsp_rdata_i              (c0_imem_rsp_rdata_i),
      .c0_imem_rsp_fault_i              (c0_imem_rsp_fault_i),
      .c0_imem_rsp_id_i                 (c0_imem_rsp_id_i),
      .c0_imem_rsp_epoch_i              (c0_imem_rsp_epoch_i),
      .c0_imem_rsp_len_i                (c0_imem_rsp_len_i),

      .c0_dmem_req_valid_o              (c0_dmem_req_valid_o),
      .c0_dmem_req_ready_i              (c0_dmem_req_ready_i),
      .c0_dmem_req_we_o                 (c0_dmem_req_we_o),
      .c0_dmem_req_dirty_wb_o           (c0_dmem_req_dirty_wb_o),
      .c0_dmem_req_addr_o               (c0_dmem_req_addr_o),
      .c0_dmem_req_size_o               (c0_dmem_req_size_o),
      .c0_dmem_req_wstrb_o              (c0_dmem_req_wstrb_o),
      .c0_dmem_req_wdata_o              (c0_dmem_req_wdata_o),
      .c0_dmem_req_amo_o                (c0_dmem_req_amo_o),
      .c0_dmem_req_amo_op_o             (c0_dmem_req_amo_op_o),
      .c0_dmem_req_aq_o                 (c0_dmem_req_aq_o),
      .c0_dmem_req_rl_o                 (c0_dmem_req_rl_o),
      .c0_dmem_rsp_valid_i              (c0_dmem_rsp_valid_i),
      .c0_dmem_rsp_ready_o              (c0_dmem_rsp_ready_o),
      .c0_dmem_rsp_rdata_i              (c0_dmem_rsp_rdata_i),
      .c0_dmem_rsp_fault_i              (c0_dmem_rsp_fault_i),
      .c0_ext_write_valid_i             (c0_ext_write_valid_i),
      .c0_ext_write_addr_i              (c0_ext_write_addr_i),
      .c0_ext_write_bytes_i             (c0_ext_write_bytes_i),

      .c1_imem_req_valid_o              (c1_imem_req_valid_o),
      .c1_imem_req_ready_i              (c1_imem_req_ready_i),
      .c1_imem_req_addr_o               (c1_imem_req_addr_o),
      .c1_imem_req_size_o               (c1_imem_req_size_o),
      .c1_imem_req_id_o                 (c1_imem_req_id_o),
      .c1_imem_req_epoch_o              (c1_imem_req_epoch_o),
      .c1_imem_rsp_valid_i              (c1_imem_rsp_valid_i),
      .c1_imem_rsp_ready_o              (c1_imem_rsp_ready_o),
      .c1_imem_rsp_rdata_i              (c1_imem_rsp_rdata_i),
      .c1_imem_rsp_fault_i              (c1_imem_rsp_fault_i),
      .c1_imem_rsp_id_i                 (c1_imem_rsp_id_i),
      .c1_imem_rsp_epoch_i              (c1_imem_rsp_epoch_i),
      .c1_imem_rsp_len_i                (c1_imem_rsp_len_i),

      .c1_dmem_req_valid_o              (c1_dmem_req_valid_o),
      .c1_dmem_req_ready_i              (c1_dmem_req_ready_i),
      .c1_dmem_req_we_o                 (c1_dmem_req_we_o),
      .c1_dmem_req_dirty_wb_o           (c1_dmem_req_dirty_wb_o),
      .c1_dmem_req_addr_o               (c1_dmem_req_addr_o),
      .c1_dmem_req_size_o               (c1_dmem_req_size_o),
      .c1_dmem_req_wstrb_o              (c1_dmem_req_wstrb_o),
      .c1_dmem_req_wdata_o              (c1_dmem_req_wdata_o),
      .c1_dmem_req_amo_o                (c1_dmem_req_amo_o),
      .c1_dmem_req_amo_op_o             (c1_dmem_req_amo_op_o),
      .c1_dmem_req_aq_o                 (c1_dmem_req_aq_o),
      .c1_dmem_req_rl_o                 (c1_dmem_req_rl_o),
      .c1_dmem_rsp_valid_i              (c1_dmem_rsp_valid_i),
      .c1_dmem_rsp_ready_o              (c1_dmem_rsp_ready_o),
      .c1_dmem_rsp_rdata_i              (c1_dmem_rsp_rdata_i),
      .c1_dmem_rsp_fault_i              (c1_dmem_rsp_fault_i),
      .c1_ext_write_valid_i             (c1_ext_write_valid_i),
      .c1_ext_write_addr_i              (c1_ext_write_addr_i),
      .c1_ext_write_bytes_i             (c1_ext_write_bytes_i),

      .o_fusion_state_o                 (fusion_state_o),
      .o_fusion_active_o                (fusion_active_o),
      .o_fusion_protocol_reject_o       (fusion_protocol_reject_o),
      .o_fusion_effective_width_o       (fusion_effective_width_o),
      .o_fusion_h0_saved_pc_o           (c0_coh_wr_addr_o),
      .o_fusion_h1_saved_pc_o           (c1_coh_wr_addr_o),
      .o_fusion_remaining_obligations_o (),
      .o_fusion_reconfig_cost_cycles_o  (coh_obs_flags_w),
      .o_fusion_remote_op_cost_cycles_o (l0_dual_bank_hit_cnt_o),
      .o_fusion_rob_ineff_cycles_o      (l0_bank_conflict_cnt_o),
      .o_fusion_retired_ops_o           (),

      .o_drob_alloc_ready_o             (),
      .o_drob_alloc_seq_o               (),
      .o_drob_retire_valid_o            (),
      .o_drob_retire_trap_o             (),
      .o_drob_retire_seq_o              (),
      .o_drob_retire_seg_o              (),
      .o_drob_retire_pc_o               (dcls_obs_word1_w),
      .o_drob_retire_rd_o               (),
      .o_drob_retire_value_o            (dcls_obs_word0_w),
      .o_drob_retire_cause_o            (),
      .o_drob_seg_flush_mask_o          (),
      .o_drob_head_seq_o                (),
      .o_drob_tail_seq_o                (),
      .o_drob_token_owner_seg_o         (),
      .o_drob_token_fault_stall_o       (),
      .o_drob_live_count_o              (),

      .o_geom_hart_w_o                  (),
      .o_geom_ret_n_o                   (),

      .o_c0_commit_ctr_o                (c0_commit_ctr_o),
      .o_c0_ev_valid_o                  (c0_ev_valid_o),
      .o_c0_ev_trap_o                   (),
      .o_c0_ev_pc_o                     (c0_ev_pc_o),
      .o_c0_ev_reg_we_o                 (),
      .o_c0_ev_rd_o                     (),
      .o_c0_ev_value_o                  (),
      .o_c0_ev_store_o                  (),
      .o_c0_ev_store_addr_o             (),
      .o_c0_ev_store_data_o             (),
      .o_c0_ev_trap_cause_o             (),
      .o_c0_arch_pc_o                   (c0_arch_pc_o),
      .o_c0_arch_asid_o                 (),
      .o_c0_inflight_busy_o             (c0_inflight_busy_o),
      .o_c0_trap_valid_o                (c0_trap_valid_o),
      .o_c0_wfi_halt_o                  (c0_wfi_halt_o),
      .o_c0_rob_occupied_o              (c0_rob_occupied_o),

      .o_c1_commit_ctr_o                (c1_commit_ctr_o),
      .o_c1_ev_valid_o                  (c1_ev_valid_o),
      .o_c1_ev_trap_o                   (),
      .o_c1_ev_pc_o                     (c1_ev_pc_o),
      .o_c1_ev_reg_we_o                 (),
      .o_c1_ev_rd_o                     (),
      .o_c1_ev_value_o                  (),
      .o_c1_ev_store_o                  (),
      .o_c1_ev_store_addr_o             (),
      .o_c1_ev_store_data_o             (),
      .o_c1_ev_trap_cause_o             (),
      .o_c1_arch_pc_o                   (c1_arch_pc_o),
      .o_c1_arch_asid_o                 (),
      .o_c1_inflight_busy_o             (c1_inflight_busy_o),
      .o_c1_trap_valid_o                (c1_trap_valid_o),
      .o_c1_wfi_halt_o                  (c1_wfi_halt_o),
      .o_c1_rob_occupied_o              (c1_rob_occupied_o),

      .unconv_mpp_en_i                  (1'b0),
      .o_c0_unconv_l0_hit_cnt_o         (l0_s0_hit_cnt_o),
      .o_c0_unconv_l0_inv_cnt_o         (l0_snoop_inv_cnt_o),
      .o_c1_unconv_l0_hit_cnt_o         (l0_s1_hit_cnt_o),
      .o_c1_unconv_l0_inv_cnt_o         (l0_flash_inv_cnt_o),
      .o_c0_mem_res_valid_o             (),
      .o_c1_mem_res_valid_o             (),

      .coh_xbar_en_i                    (coh_xbar_en_i),
      .sh_dmem_req_valid_o              (sh_dmem_req_valid_o),
      .sh_dmem_req_ready_i              (sh_dmem_req_ready_i),
      .sh_dmem_req_we_o                 (sh_dmem_req_we_o),
      .sh_dmem_req_dirty_wb_o           (sh_dmem_req_dirty_wb_o),
      .sh_dmem_req_addr_o               (sh_dmem_req_addr_o),
      .sh_dmem_req_size_o               (sh_dmem_req_size_o),
      .sh_dmem_req_wstrb_o              (sh_dmem_req_wstrb_o),
      .sh_dmem_req_wdata_o              (sh_dmem_req_wdata_o),
      .sh_dmem_req_amo_o                (sh_dmem_req_amo_o),
      .sh_dmem_req_amo_op_o             (sh_dmem_req_amo_op_o),
      .sh_dmem_req_aq_o                 (sh_dmem_req_aq_o),
      .sh_dmem_req_rl_o                 (sh_dmem_req_rl_o),
      .sh_dmem_rsp_valid_i              (sh_dmem_rsp_valid_i),
      .sh_dmem_rsp_ready_o              (sh_dmem_rsp_ready_o),
      .sh_dmem_rsp_rdata_i              (sh_dmem_rsp_rdata_i),
      .sh_dmem_rsp_fault_i              (sh_dmem_rsp_fault_i),

      .ext_dma_req_valid_i              (ext_dma_req_valid_i),
      .ext_dma_req_ready_o              (ext_dma_req_ready_o),
      .ext_dma_req_addr_i               (ext_dma_req_addr_i),
      .ext_dma_req_wdata_i              (ext_dma_req_wdata_i),
      .ext_dma_req_wstrb_i              (ext_dma_req_wstrb_i),
      .ext_dma_rsp_valid_o              (ext_dma_rsp_valid_o),
      .ext_dma_rsp_fault_o              (ext_dma_rsp_fault_o),

      .o_coh_dir_req_ctr_o              (coh_dir_req_ctr_o),
      .o_coh_snoop_ctr_o                (coh_snoop_ctr_o),
      .o_coh_wb_drain_ctr_o             (coh_wb_drain_ctr_o),
      .o_coh_evict_snoop_ctr_o          (coh_evict_snoop_ctr_o),
      .o_coh_upg_ctr_o                  (coh_upg_ctr_o),

      .pod_exec_en_i                    (1'b0),
      .pod_steer_en_i                   (1'b1),
      .pod_dbg_reg_idx_i                (5'd0),
      .lockstep_req_i                   (lockstep_req_i),
      .lockstep_exit_req_i              (lockstep_exit_req_i),
      .lockstep_hard_lock_i             (lockstep_hard_lock_i),
      .safety_rst_n_i                   (safety_rst_ni),
      .dft_rst_bypass_i                 (dft_rst_bypass_i),
      .dft_rst_ni                       (dft_rst_ni),
      .dcls_selftest_en_i               (dcls_selftest_en_i),
      .dcls_inj_err_i                   (dcls_inj_err_i),
      .dcls_inj_field_sel_i             (dcls_inj_field_sel_i),
      .dcls_inj_fsm_seu_i               (dcls_inj_fsm_seu_i),
      .dcls_ecc_dbe_i                   (dcls_ecc_dbe_i),
      .dcls_sync_state_done_i           (dcls_sync_state_done_i),
      .dcls_obs_en_i                    (1'b1),
      .pod_irq_vec_i                    (pod_irq_vec_i),
      .pod_mtime_i                      (pod_mtime_i),
      .split_w2_pace_en_i               (split_w2_pace_en_i),
      .split_w2_pace_mode_i             (split_w2_pace_mode_i),
      .peer_l1_snoop_en_i               (peer_l1_snoop_en_i),
      .s1_inj_ret_val_flip_i            (s1_inj_ret_val_flip_i),
      .s1_inj_ret_pc_flip_i             (s1_inj_ret_pc_flip_i),
      .s1_inj_st_data_flip_i            (s1_inj_st_data_flip_i),
      .s1_inj_st_addr_flip_i            (s1_inj_st_addr_flip_i),
      .c0_snoop_inv_all_i               (c0_snoop_inv_all_i),
      .c1_snoop_inv_all_i               (c1_snoop_inv_all_i),
      .pod_l0_en_i                      (pod_l0_en_i),
      .o_c0_local_issue_cnt_o           (c0_local_issue_cnt_o),
      .o_c0_local_exec_cnt_o            (c0_local_exec_cnt_o),
      .o_c0_local_wb_cnt_o              (c0_local_wb_cnt_o),
      .o_c1_donor_issue_cnt_o           (c1_donor_issue_cnt_o),
      .o_c1_donor_exec_cnt_o            (c1_donor_exec_cnt_o),
      .o_c1_donor_wb_cnt_o              (c1_donor_wb_cnt_o),
      .o_l0_bank0_hits_o                (l0_bank0_hits_o),
      .o_l0_bank1_hits_o                (l0_bank1_hits_o),
      .o_mode_transition_cyc_o          (mode_transition_cyc_o),
      .o_last_transition_cyc_o          (last_transition_cyc_o),
      .o_c0_tma_pmu_flat_o              (c0_tma_pmu_flat_o),
      .o_pod_tma_pmu_flat_o             (pod_tma_pmu_flat_o),
      .o_c0_tma_diag_pmu_flat_o         (c0_tma_diag_pmu_flat_o),
      .c0_chimera_cfg_valid_i           (c0_chimera_cfg_valid_i),
      .c0_chimera_cfg_op_i              (c0_chimera_cfg_op_i),
      .c0_chimera_cfg_idx_i             (c0_chimera_cfg_idx_i),
      .c0_chimera_cfg_subword_i         (c0_chimera_cfg_subword_i),
      .c0_chimera_cfg_data_i            (c0_chimera_cfg_data_i),
      .c0_chimera_cfg_ready_o           (c0_chimera_cfg_ready_o),
      .c0_chimera_cfg_reject_o          (c0_chimera_cfg_reject_o),
      .c0_chimera_xcmd_valid_i          (c0_chimera_xcmd_valid_i),
      .c0_chimera_xcmd_op_i             (c0_chimera_xcmd_op_i),
      .c0_chimera_xcmd_arg_i            (c0_chimera_xcmd_arg_i),
      .c0_chimera_xcmd_ready_o          (c0_chimera_xcmd_ready_o),
      .c0_chimera_xcmd_ok_o             (c0_chimera_xcmd_ok_o),
      .c0_chimera_xcmd_reject_o         (c0_chimera_xcmd_reject_o),
      .c0_chimera_xcmd_fault_code_o     (c0_chimera_xcmd_fault_code_o),
      .c0_chimera_pack_state_o          (c0_chimera_pack_state_o),
      .c0_chimera_pack_hash_o           (c0_chimera_pack_hash_o),
      .c1_chimera_cfg_valid_i           (c1_chimera_cfg_valid_i),
      .c1_chimera_cfg_op_i              (c1_chimera_cfg_op_i),
      .c1_chimera_cfg_idx_i             (c1_chimera_cfg_idx_i),
      .c1_chimera_cfg_subword_i         (c1_chimera_cfg_subword_i),
      .c1_chimera_cfg_data_i            (c1_chimera_cfg_data_i),
      .c1_chimera_cfg_ready_o           (c1_chimera_cfg_ready_o),
      .c1_chimera_cfg_reject_o          (c1_chimera_cfg_reject_o),
      .c1_chimera_xcmd_valid_i          (c1_chimera_xcmd_valid_i),
      .c1_chimera_xcmd_op_i             (c1_chimera_xcmd_op_i),
      .c1_chimera_xcmd_arg_i            (c1_chimera_xcmd_arg_i),
      .c1_chimera_xcmd_ready_o          (c1_chimera_xcmd_ready_o),
      .c1_chimera_xcmd_ok_o             (c1_chimera_xcmd_ok_o),
      .c1_chimera_xcmd_reject_o         (c1_chimera_xcmd_reject_o),
      .c1_chimera_xcmd_fault_code_o     (c1_chimera_xcmd_fault_code_o),
      .c1_chimera_pack_state_o          (c1_chimera_pack_state_o),
      .c1_chimera_pack_hash_o           (c1_chimera_pack_hash_o)
  );
  /* verilator lint_on PINCONNECTEMPTY */

endmodule : w4_pod_top

`default_nettype wire
`endif
