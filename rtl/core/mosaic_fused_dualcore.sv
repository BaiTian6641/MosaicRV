// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_fused_dualcore -- Synthesizable Live Dual-Core Fusion complex.
//
// Integrates two live RV64 `mosaic_core` instances (`u_c0`, `u_c1`) with
// `mosaic_core_fusion` (`u_fusion`) and `mosaic_distributed_rob` (`u_drob`):
//   * Enforces explicit OS/software-cooperative FUSE/SPLIT handshake
//     (`FS_INDEPENDENT -> FS_STOP_ADMIT -> FS_DRAIN_EXPORT -> FS_FUSED_RUN ->
//      FS_SPLIT_DRAIN -> FS_RESTORE -> FS_INDEPENDENT`) including ASID match
//     and fault/IRQ split recovery with saved architectural PCs intact.
//   * Tracks live global retirement order across Core 0 (segment 0) and Core 1
//     (segment 1) in `u_drob` when `drob_ext_en_i == 0`, while allowing direct
//     external out-of-order cross-segment completion/fault stimulus when
//     `drob_ext_en_i == 1`.
// ============================================================================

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

module mosaic_fused_dualcore #(
    parameter logic [63:0] CORE0_RESET_PC = mosaic_cfg_pkg::MOSAIC_RESET_VECTOR,
    parameter logic [63:0] CORE1_RESET_PC = mosaic_cfg_pkg::MOSAIC_RESET_VECTOR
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
    output logic [31:0]                   o_coh_upg_ctr_o
);

  localparam int unsigned FUS_HART0_PARAM = int'(FUS_HART_W'(0));
  localparam int unsigned FUS_HART1_PARAM = int'(FUS_HART_W'(1));

  assign o_geom_hart_w_o = 32'(FUS_HART_W);
  assign o_geom_ret_n_o  = 32'(FUS_RET_N);

  /* verilator lint_off SYNCASYNCNET */
  wire rst_n_c = !rst;
  /* verilator lint_on SYNCASYNCNET */

  // Packed struct adapters for Core 0 and Core 1 memory interfaces
  /* verilator lint_off UNUSEDSIGNAL */
  mosaic_uop_pkg::mem_req_t c0_imem_req_s, c0_dmem_req_s;
  mosaic_uop_pkg::mem_req_t c1_imem_req_s, c1_dmem_req_s;
  /* verilator lint_on UNUSEDSIGNAL */
  mosaic_uop_pkg::mem_rsp_t c0_imem_rsp_s, c0_dmem_rsp_s;
  mosaic_uop_pkg::mem_rsp_t c1_imem_rsp_s, c1_dmem_rsp_s;

  logic        c0_core_dmem_req_valid, c1_core_dmem_req_valid;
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

  assign c0_imem_req_addr_o = c0_imem_req_s.addr;
  assign c0_imem_req_size_o = c0_imem_req_s.size;
  assign c1_imem_req_addr_o = c1_imem_req_s.addr;
  assign c1_imem_req_size_o = c1_imem_req_s.size;

  assign c0_dmem_req_valid_o    = coh_xbar_en_i ? 1'b0 : c0_core_dmem_req_valid;
  assign c0_dmem_rsp_ready_o    = coh_xbar_en_i ? 1'b0 : c0_core_dmem_rsp_ready;
  assign c0_core_dmem_req_ready = coh_xbar_en_i ? xbar_c0_dmem_req_ready : c0_dmem_req_ready_i;
  assign c0_core_dmem_rsp_valid = coh_xbar_en_i ? xbar_c0_dmem_rsp_valid : c0_dmem_rsp_valid_i;

  assign c1_dmem_req_valid_o    = coh_xbar_en_i ? 1'b0 : c1_core_dmem_req_valid;
  assign c1_dmem_rsp_ready_o    = coh_xbar_en_i ? 1'b0 : c1_core_dmem_rsp_ready;
  assign c1_core_dmem_req_ready = coh_xbar_en_i ? xbar_c1_dmem_req_ready : c1_dmem_req_ready_i;
  assign c1_core_dmem_rsp_valid = coh_xbar_en_i ? xbar_c1_dmem_rsp_valid : c1_dmem_rsp_valid_i;

  always_comb begin
    c0_imem_rsp_s       = '0;
    c0_imem_rsp_s.rdata = c0_imem_rsp_rdata_i;
    c0_imem_rsp_s.fault = c0_imem_rsp_fault_i;

    c1_imem_rsp_s       = '0;
    c1_imem_rsp_s.rdata = c1_imem_rsp_rdata_i;
    c1_imem_rsp_s.fault = c1_imem_rsp_fault_i;

    c0_dmem_rsp_s       = '0;
    c0_dmem_rsp_s.rdata = coh_xbar_en_i ? xbar_c0_dmem_rsp_rdata : c0_dmem_rsp_rdata_i;
    c0_dmem_rsp_s.fault = coh_xbar_en_i ? xbar_c0_dmem_rsp_fault : c0_dmem_rsp_fault_i;

    c1_dmem_rsp_s       = '0;
    c1_dmem_rsp_s.rdata = coh_xbar_en_i ? xbar_c1_dmem_rsp_rdata : c1_dmem_rsp_rdata_i;
    c1_dmem_rsp_s.fault = coh_xbar_en_i ? xbar_c1_dmem_rsp_fault : c1_dmem_rsp_fault_i;
  end

  assign c0_dmem_req_we_o     = c0_dmem_req_s.we;
  assign c0_dmem_req_addr_o   = c0_dmem_req_s.addr;
  assign c0_dmem_req_size_o   = c0_dmem_req_s.size;
  assign c0_dmem_req_wstrb_o  = c0_dmem_req_s.wstrb;
  assign c0_dmem_req_wdata_o  = c0_dmem_req_s.wdata;
  assign c0_dmem_req_amo_o    = c0_dmem_req_s.amo;
  assign c0_dmem_req_amo_op_o = 4'(c0_dmem_req_s.amo_op);
  assign c0_dmem_req_aq_o     = c0_dmem_req_s.aq;
  assign c0_dmem_req_rl_o     = c0_dmem_req_s.rl;

  assign c1_dmem_req_we_o     = c1_dmem_req_s.we;
  assign c1_dmem_req_addr_o   = c1_dmem_req_s.addr;
  assign c1_dmem_req_size_o   = c1_dmem_req_s.size;
  assign c1_dmem_req_wstrb_o  = c1_dmem_req_s.wstrb;
  assign c1_dmem_req_wdata_o  = c1_dmem_req_s.wdata;
  assign c1_dmem_req_amo_o    = c1_dmem_req_s.amo;
  assign c1_dmem_req_amo_op_o = 4'(c1_dmem_req_s.amo_op);
  assign c1_dmem_req_aq_o     = c1_dmem_req_s.aq;
  assign c1_dmem_req_rl_o     = c1_dmem_req_s.rl;

  // Fusion orchestration wires
  logic                    c0_inflight_busy, c1_inflight_busy;
  logic [FUS_XLEN-1:0]     c0_arch_pc, c1_arch_pc;
  logic [15:0]             c0_arch_asid, c1_arch_asid;
  logic                    c0_trap_valid, c1_trap_valid;

  logic [FUS_RET_N-1:0]          c0_ev_valid, c1_ev_valid;
  logic [FUS_RET_N-1:0]          c0_ev_trap, c1_ev_trap;
  logic [FUS_RET_N*FUS_XLEN-1:0] c0_ev_pc, c1_ev_pc;
  logic [FUS_RET_N*FUS_RD_W-1:0] c0_ev_rd, c1_ev_rd;
  logic [FUS_RET_N*FUS_XLEN-1:0] c0_ev_value, c1_ev_value;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [FUS_RET_N*FUS_XLEN-1:0] c0_ev_trap_cause, c1_ev_trap_cause;
  /* verilator lint_on UNUSEDSIGNAL */

  assign o_c0_ev_valid_o      = c0_ev_valid;
  assign o_c0_ev_trap_o       = c0_ev_trap;
  assign o_c0_ev_pc_o         = c0_ev_pc;
  assign o_c0_ev_rd_o         = c0_ev_rd;
  assign o_c0_ev_value_o      = c0_ev_value;
  assign o_c0_ev_trap_cause_o = c0_ev_trap_cause;
  assign o_c0_arch_pc_o       = c0_arch_pc;
  assign o_c0_arch_asid_o     = c0_arch_asid;
  assign o_c0_inflight_busy_o = c0_inflight_busy;
  assign o_c0_trap_valid_o    = c0_trap_valid;

  assign o_c1_ev_valid_o      = c1_ev_valid;
  assign o_c1_ev_trap_o       = c1_ev_trap;
  assign o_c1_ev_pc_o         = c1_ev_pc;
  assign o_c1_ev_rd_o         = c1_ev_rd;
  assign o_c1_ev_value_o      = c1_ev_value;
  assign o_c1_ev_trap_cause_o = c1_ev_trap_cause;
  assign o_c1_arch_pc_o       = c1_arch_pc;
  assign o_c1_arch_asid_o     = c1_arch_asid;
  assign o_c1_inflight_busy_o = c1_inflight_busy;
  assign o_c1_trap_valid_o    = c1_trap_valid;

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

  logic [2:0] fusion_state;
  logic       fusion_active;
  logic       fusion_trans_hold;
  logic       c0_admit_hold, c1_admit_hold;

  assign o_fusion_state_o  = fusion_state;
  assign o_fusion_active_o = fusion_active;

  // Hold admission during FS_STOP_ADMIT(1), FS_DRAIN_EXPORT(2), FS_SPLIT_DRAIN(4), FS_RESTORE(5)
  assign fusion_trans_hold = (fusion_state == 3'd1) || (fusion_state == 3'd2) ||
                             (fusion_state == 3'd4) || (fusion_state == 3'd5);
  assign c0_admit_hold     = fusion_trans_hold || !core_en_i[0];
  assign c1_admit_hold     = fusion_trans_hold || !core_en_i[1] ||
                             (fusion_active && !fused_donor_exec_en_i);

  mosaic_core_fusion #(
      .RECONFIG_CYCLES (4),
      .BASE_WIDTH      (FUS_RET_N)
  ) u_fusion (
      .clk                      (clk),
      .rst_n                    (rst_n_c),
      .fuse_req_i               (fuse_req_i),
      .split_req_i              (split_req_i),
      .sw_coop_ack_i            (sw_coop_ack_i),
      .h0_inflight_busy_i       (c0_inflight_busy),
      .h1_inflight_busy_i       (c1_inflight_busy),
      .pending_obligations_i    (pending_obligations_i),
      .h0_pc_i                  (c0_arch_pc),
      .h1_pc_i                  (c1_arch_pc),
      .h0_asid_i                (asid_override_en_i ? c0_asid_override_i : c0_arch_asid),
      .h1_asid_i                (asid_override_en_i ? c1_asid_override_i : c1_arch_asid),
      .step_valid_i             ((c0_retire_cnt != {FUS_CNT_W{1'b0}}) ||
                                 (c1_retire_cnt != {FUS_CNT_W{1'b0}})),
      .step_uops_i              (step_uops_c),
      .step_remote_op_i         (fusion_active && (c1_retire_cnt != {FUS_CNT_W{1'b0}})),
      .fault_or_irq_i           (c0_trap_valid || c1_trap_valid || fault_or_irq_i),
      .fusion_state_o           (fusion_state),
      .fused_active_o           (fusion_active),
      .protocol_reject_o        (o_fusion_protocol_reject_o),
      .effective_width_o        (o_fusion_effective_width_o),
      .h0_saved_pc_o            (o_fusion_h0_saved_pc_o),
      .h1_saved_pc_o            (o_fusion_h1_saved_pc_o),
      .remaining_obligations_o  (o_fusion_remaining_obligations_o),
      .reconfig_cost_cycles_o   (o_fusion_reconfig_cost_cycles_o),
      .remote_op_cost_cycles_o  (o_fusion_remote_op_cost_cycles_o),
      .rob_ineff_cycles_o       (o_fusion_rob_ineff_cycles_o),
      .retired_ops_o            (o_fusion_retired_ops_o)
  );

  // =========================================================================
  // Live Distributed ROB Tracking Queue (when `drob_ext_en_i == 0`) + Mux
  // =========================================================================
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

  logic                    drob_alloc_ready_w;
  logic [7:0]              drob_alloc_seq_w;
  logic [DROB_CNT_W-1:0]   drob_live_count_w;

  assign o_drob_alloc_ready_o = drob_alloc_ready_w;
  assign o_drob_alloc_seq_o   = drob_alloc_seq_w;
  assign o_drob_live_count_o  = 7'(drob_live_count_w);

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
      .retire_pc_o         (o_drob_retire_pc_o),
      .retire_rd_o         (o_drob_retire_rd_o),
      .retire_value_o      (o_drob_retire_value_o),
      .retire_cause_o      (o_drob_retire_cause_o),
      .seg_flush_mask_o    (o_drob_seg_flush_mask_o),
      .head_seq_o          (o_drob_head_seq_o),
      .tail_seq_o          (o_drob_tail_seq_o),
      .token_owner_seg_o   (o_drob_token_owner_seg_o),
      .token_fault_stall_o (o_drob_token_fault_stall_o),
      .live_count_o        (drob_live_count_w)
  );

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
  logic        c0_coh_snoop_busy, c1_coh_snoop_busy;

  // Wave 11D: SWMR Directory-Backed Coherent Dual-Core Crossbar (active when coh_xbar_en_i == 1)
  mosaic_dualcore_coh_xbar #(
      .NUM_LINES  (64),
      .LINE_WORDS (8)
  ) u_coh_xbar (
      .clk                     (clk),
      .rst                     (rst),
      .coh_xbar_en_i           (coh_xbar_en_i),
      .c0_dmem_req_valid_i     (coh_xbar_en_i && c0_core_dmem_req_valid),
      .c0_dmem_req_ready_o     (xbar_c0_dmem_req_ready),
      .c0_dmem_req_we_i        (c0_dmem_req_s.we),
      .c0_dmem_req_addr_i      (c0_dmem_req_s.addr),
      .c0_dmem_req_size_i      (c0_dmem_req_s.size),
      .c0_dmem_req_wstrb_i     (c0_dmem_req_s.wstrb),
      .c0_dmem_req_wdata_i     (c0_dmem_req_s.wdata),
      .c0_dmem_req_amo_i       (c0_dmem_req_s.amo),
      .c0_dmem_req_amo_op_i    (4'(c0_dmem_req_s.amo_op)),
      .c0_dmem_req_aq_i        (c0_dmem_req_s.aq),
      .c0_dmem_req_rl_i        (c0_dmem_req_s.rl),
      .c0_dmem_rsp_valid_o     (xbar_c0_dmem_rsp_valid),
      .c0_dmem_rsp_ready_i     (c0_core_dmem_rsp_ready),
      .c0_dmem_rsp_rdata_o     (xbar_c0_dmem_rsp_rdata),
      .c0_dmem_rsp_fault_o     (xbar_c0_dmem_rsp_fault),
      .c1_dmem_req_valid_i     (coh_xbar_en_i && c1_core_dmem_req_valid),
      .c1_dmem_req_ready_o     (xbar_c1_dmem_req_ready),
      .c1_dmem_req_we_i        (c1_dmem_req_s.we),
      .c1_dmem_req_addr_i      (c1_dmem_req_s.addr),
      .c1_dmem_req_size_i      (c1_dmem_req_s.size),
      .c1_dmem_req_wstrb_i     (c1_dmem_req_s.wstrb),
      .c1_dmem_req_wdata_i     (c1_dmem_req_s.wdata),
      .c1_dmem_req_amo_i       (c1_dmem_req_s.amo),
      .c1_dmem_req_amo_op_i    (4'(c1_dmem_req_s.amo_op)),
      .c1_dmem_req_aq_i        (c1_dmem_req_s.aq),
      .c1_dmem_req_rl_i        (c1_dmem_req_s.rl),
      .c1_dmem_rsp_valid_o     (xbar_c1_dmem_rsp_valid),
      .c1_dmem_rsp_ready_i     (c1_core_dmem_rsp_ready),
      .c1_dmem_rsp_rdata_o     (xbar_c1_dmem_rsp_rdata),
      .c1_dmem_rsp_fault_o     (xbar_c1_dmem_rsp_fault),
      .c0_coh_wr_valid_i       (c0_coh_wr_valid),
      .c0_coh_wr_addr_i        (c0_coh_wr_addr),
      .c0_coh_wr_bytes_i       (c0_coh_wr_bytes),
      .c0_coh_wr_all_i         (c0_coh_wr_all),
      .c0_coh_snoop_busy_i     (c0_coh_snoop_busy),
      .c1_coh_wr_valid_i       (c1_coh_wr_valid),
      .c1_coh_wr_addr_i        (c1_coh_wr_addr),
      .c1_coh_wr_bytes_i       (c1_coh_wr_bytes),
      .c1_coh_wr_all_i         (c1_coh_wr_all),
      .c1_coh_snoop_busy_i     (c1_coh_snoop_busy),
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
      .o_coh_upg_ctr_o         (o_coh_upg_ctr_o)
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
      c0_dmem_wr_valid_q <= c0_dmem_req_valid_o && c0_dmem_req_ready_i &&
                            (c0_dmem_req_s.we || c0_dmem_req_s.amo);
      c0_dmem_wr_addr_q  <= c0_dmem_req_s.addr;
      c0_dmem_wr_bytes_q <= c0_dmem_req_s.size[2] ? 4'd8 : 4'(1 << c0_dmem_req_s.size[1:0]);
      c1_dmem_wr_valid_q <= c1_dmem_req_valid_o && c1_dmem_req_ready_i &&
                            (c1_dmem_req_s.we || c1_dmem_req_s.amo);
      c1_dmem_wr_addr_q  <= c1_dmem_req_s.addr;
      c1_dmem_wr_bytes_q <= c1_dmem_req_s.size[2] ? 4'd8 : 4'(1 << c1_dmem_req_s.size[1:0]);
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

`ifdef MOSAIC_FUS_MUTANT_NO_WB_L1D_SNOOP
  // NEGATIVE CONTROL: pre-Wave-10E blind spot -- ignore CPU-side WB-L1D store commits
  assign c0_peer_wr_v_c     = c1_dmem_wr_valid_q;
  assign c0_peer_wr_addr_c  = c1_dmem_wr_addr_q;
  assign c0_peer_wr_bytes_c = c1_dmem_wr_bytes_q;
  assign c0_peer_wr_all_c   = 1'b0;
  assign c1_peer_wr_v_c     = c0_dmem_wr_valid_q;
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
  assign c0_peer_wr_v_c     = c1_coh_wr_valid || c1_dmem_wr_valid_q;
  assign c0_peer_wr_addr_c  = c1_coh_wr_valid ? c1_coh_wr_addr  : c1_dmem_wr_addr_q;
  assign c0_peer_wr_bytes_c = c1_coh_wr_valid ? c1_coh_wr_bytes : c1_dmem_wr_bytes_q;
  assign c0_peer_wr_all_c   = c1_coh_wr_all ||
                              (c1_coh_wr_valid && c1_dmem_wr_valid_q &&
                               (c1_coh_wr_addr[63:6] != c1_dmem_wr_addr_q[63:6]));
  assign c1_peer_wr_v_c     = c0_coh_wr_valid || c0_dmem_wr_valid_q;
  assign c1_peer_wr_addr_c  = c0_coh_wr_valid ? c0_coh_wr_addr  : c0_dmem_wr_addr_q;
  assign c1_peer_wr_bytes_c = c0_coh_wr_valid ? c0_coh_wr_bytes : c0_dmem_wr_bytes_q;
  assign c1_peer_wr_all_c   = c0_coh_wr_all ||
                              (c0_coh_wr_valid && c0_dmem_wr_valid_q &&
                               (c0_coh_wr_addr[63:6] != c0_dmem_wr_addr_q[63:6]));
`endif

  assign c0_ext_wr_valid_c = coh_xbar_en_i ? xbar_c0_snoop_valid : (c0_ext_write_valid_i || c0_peer_wr_v_c);
  assign c0_ext_wr_addr_c  = coh_xbar_en_i ? xbar_c0_snoop_addr  : (c0_ext_write_valid_i ? c0_ext_write_addr_i : c0_peer_wr_addr_c);
  assign c0_ext_wr_bytes_c = coh_xbar_en_i ? xbar_c0_snoop_bytes : (c0_ext_write_valid_i ? c0_ext_write_bytes_i : c0_peer_wr_bytes_c);
  assign c0_snoop_coll_c   = coh_xbar_en_i ? xbar_c0_snoop_all   : (c0_peer_wr_all_c ||
                             (c0_ext_write_valid_i && c0_peer_wr_v_c &&
                              (c0_ext_write_addr_i[63:6] != c0_peer_wr_addr_c[63:6])));

  assign c1_ext_wr_valid_c = coh_xbar_en_i ? xbar_c1_snoop_valid : (c1_ext_write_valid_i || c1_peer_wr_v_c);
  assign c1_ext_wr_addr_c  = coh_xbar_en_i ? xbar_c1_snoop_addr  : (c1_ext_write_valid_i ? c1_ext_write_addr_i : c1_peer_wr_addr_c);
  assign c1_ext_wr_bytes_c = coh_xbar_en_i ? xbar_c1_snoop_bytes : (c1_ext_write_valid_i ? c1_ext_write_bytes_i : c1_peer_wr_bytes_c);
  assign c1_snoop_coll_c   = coh_xbar_en_i ? xbar_c1_snoop_all   : (c1_peer_wr_all_c ||
                             (c1_ext_write_valid_i && c1_peer_wr_v_c &&
                              (c1_ext_write_addr_i[63:6] != c1_peer_wr_addr_c[63:6])));

  mosaic_core #(
      .HART_ID  (FUS_HART0_PARAM),
      .RESET_PC (CORE0_RESET_PC)
  ) u_c0 (
      .clk                  (clk),
      .rst                  (rst),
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
      .imem_req_valid       (c0_imem_req_valid_o),
      .imem_req             (c0_imem_req_s),
      .imem_req_ready       (c0_imem_req_ready_i),
      .imem_req_id          (c0_imem_req_id_o),
      .imem_req_epoch       (c0_imem_req_epoch_o),
      .imem_rsp_valid       (c0_imem_rsp_valid_i),
      .imem_rsp_ready       (c0_imem_rsp_ready_o),
      .imem_rsp             (c0_imem_rsp_s),
      .imem_rsp_id          (c0_imem_rsp_id_i),
      .imem_rsp_epoch       (c0_imem_rsp_epoch_i),
      .imem_rsp_len         (c0_imem_rsp_len_i),
      .dmem_req_valid       (c0_core_dmem_req_valid),
      .dmem_req             (c0_dmem_req_s),
      .dmem_req_ready       (c0_core_dmem_req_ready),
      .dmem_rsp_valid       (c0_core_dmem_rsp_valid),
      .dmem_rsp_ready       (c0_core_dmem_rsp_ready),
      .dmem_rsp             (c0_dmem_rsp_s),
      .ext_write_valid      (c0_ext_wr_valid_c),
      .ext_write_addr       (c0_ext_wr_addr_c),
      .ext_write_bytes      (c0_ext_wr_bytes_c),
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
      .ev_reg_we            (o_c0_ev_reg_we_o),
      .ev_rd                (c0_ev_rd),
      .ev_value             (c0_ev_value),
      .ev_store             (o_c0_ev_store_o),
      .ev_store_addr        (o_c0_ev_store_addr_o),
      .ev_store_data        (o_c0_ev_store_data_o),
      .ev_store_size        (),
      .ev_csr_we            (),
      .ev_csr_addr          (),
      .ev_csr_value         (),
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
      .o_commit_ctr         (o_c0_commit_ctr_o),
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
      .irq_soft_i           (1'b0),
      .irq_timer_i          (1'b0),
      .irq_ext_i            (1'b0),
      .mtime_i              (64'd0),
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
      .o_trap_cause         (),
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
      .o_unconv_l0_hit_cnt      (o_c0_unconv_l0_hit_cnt_o),
      .o_unconv_l0_inv_cnt      (o_c0_unconv_l0_inv_cnt_o),
      .o_unconv_shadow_pf_cnt   (),
      .o_unconv_vrep_comp_cnt   (),
      .o_unconv_bctrl_mode      (),
      .ext_admit_hold_i         (c0_admit_hold),
      .ext_borrow_wb_valid_i    (1'b0),
      .ext_borrow_wb_ev_i       ('0),
      .ext_borrow_wb_ready_o    (),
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
      .o_fe_lb_multibr_hit_ctr  ()
  );

  mosaic_core #(
      .HART_ID  (FUS_HART1_PARAM),
      .RESET_PC (CORE1_RESET_PC)
  ) u_c1 (
      .clk                  (clk),
      .rst                  (rst),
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
      .imem_req_valid       (c1_imem_req_valid_o),
      .imem_req             (c1_imem_req_s),
      .imem_req_ready       (c1_imem_req_ready_i),
      .imem_req_id          (c1_imem_req_id_o),
      .imem_req_epoch       (c1_imem_req_epoch_o),
      .imem_rsp_valid       (c1_imem_rsp_valid_i),
      .imem_rsp_ready       (c1_imem_rsp_ready_o),
      .imem_rsp             (c1_imem_rsp_s),
      .imem_rsp_id          (c1_imem_rsp_id_i),
      .imem_rsp_epoch       (c1_imem_rsp_epoch_i),
      .imem_rsp_len         (c1_imem_rsp_len_i),
      .dmem_req_valid       (c1_core_dmem_req_valid),
      .dmem_req             (c1_dmem_req_s),
      .dmem_req_ready       (c1_core_dmem_req_ready),
      .dmem_rsp_valid       (c1_core_dmem_rsp_valid),
      .dmem_rsp_ready       (c1_core_dmem_rsp_ready),
      .dmem_rsp             (c1_dmem_rsp_s),
      .ext_write_valid      (c1_ext_wr_valid_c),
      .ext_write_addr       (c1_ext_wr_addr_c),
      .ext_write_bytes      (c1_ext_wr_bytes_c),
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
      .ev_reg_we            (o_c1_ev_reg_we_o),
      .ev_rd                (c1_ev_rd),
      .ev_value             (c1_ev_value),
      .ev_store             (o_c1_ev_store_o),
      .ev_store_addr        (o_c1_ev_store_addr_o),
      .ev_store_data        (o_c1_ev_store_data_o),
      .ev_store_size        (),
      .ev_csr_we            (),
      .ev_csr_addr          (),
      .ev_csr_value         (),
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
      .o_commit_ctr         (o_c1_commit_ctr_o),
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
      .irq_soft_i           (1'b0),
      .irq_timer_i          (1'b0),
      .irq_ext_i            (1'b0),
      .mtime_i              (64'd0),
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
      .o_trap_cause         (),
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
      .o_unconv_l0_hit_cnt      (o_c1_unconv_l0_hit_cnt_o),
      .o_unconv_l0_inv_cnt      (o_c1_unconv_l0_inv_cnt_o),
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
      .o_fe_lb_multibr_hit_ctr  ()
  );
  /* verilator lint_on PINCONNECTEMPTY */

endmodule : mosaic_fused_dualcore

`default_nettype wire
