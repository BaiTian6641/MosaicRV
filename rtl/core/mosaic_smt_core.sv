// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_smt_core -- Synthesizable 2-thread Adaptive SMT core complex.
//
// Integrates two live RV64 `mosaic_core` thread contexts (`u_h0`, `u_h1`)
// under live `mosaic_personality_ctrl` (`u_pers`) and `mosaic_hart_borrow`
// (`u_borrow`):
//   * `u_pers` orchestrates dynamic STOP_ADMIT -> DRAIN -> ACK -> PUBLISH
//     transitions between SCALAR (0), SMT (1), BORROW (2), and RVV (3).
//   * `ext_admit_hold_i` freezes per-thread allocation cleanly during drain
//     windows and while Thread 1 is parked in SCALAR/RVV personalities.
//   * `u_borrow` arbitrates exclusive/borrowed/static FU access with strict
//     per-hart flush isolation (`{h1_trap_valid, h0_trap_valid}`) and home
//     writeback/credit accounting.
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

localparam int unsigned SMT_XLEN     = mosaic_cfg_pkg::MOSAIC_XLEN;
localparam int unsigned SMT_HART_W   = mosaic_id_pkg::MOSAIC_ID_W_HART;
localparam int unsigned SMT_FETCH_N  = mosaic_cfg_pkg::MOSAIC_FETCH_OUTSTANDING;
localparam int unsigned SMT_REQ_ID_W = (SMT_FETCH_N <= 1) ? 1 : $clog2(SMT_FETCH_N);
localparam int unsigned SMT_EPOCH_W  = ((mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES <= 1)
                                        ? 2 : $clog2(mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES) + 1);
localparam int unsigned SMT_RET_N     = mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH;
localparam int unsigned SMT_RD_W      = 5;
localparam int unsigned SMT_ROB_IDX_W = mosaic_cfg_pkg::MOSAIC_ROB_INDEX_W;
localparam int unsigned SMT_PRD_W     = mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W;
localparam int unsigned SMT_VEC_SLOTS = mosaic_cfg_pkg::MOSAIC_VEC_UNITS *
                                        mosaic_cfg_pkg::MOSAIC_VEC_LANES;
localparam int unsigned SMT_DECODE_W  = mosaic_cfg_pkg::MOSAIC_DECODE_WIDTH;
localparam int unsigned SMT_GRP_CNT_W = (SMT_DECODE_W <= 1) ? 1 : $clog2(SMT_DECODE_W + 1);
localparam int unsigned SMT_CTL_W     = $bits(mosaic_pkg::decode_ctl_t);

module mosaic_smt_core #(
    parameter logic [63:0] HART0_RESET_PC      = mosaic_cfg_pkg::MOSAIC_RESET_VECTOR,
    parameter logic [63:0] HART1_RESET_PC      = mosaic_cfg_pkg::MOSAIC_RESET_VECTOR,
    parameter bit          ENABLE_DUAL_FE_HOOK = 1'b0
) (
    input  logic                          clk,
    input  logic                          rst,

    // Thread enables & Wave 5 runtime core controls
    input  logic [1:0]                    hart_en_i,
    input  logic                          fe_fast_fetch_en_i,
    input  logic                          fe_bpu_en_i,
    input  logic                          fab_dyn_i,
    input  logic                          cache_en_i,

    // Adaptive personality control & live PMU telemetry inputs
    input  logic                          adaptive_enable_i,
    input  logic [2:0]                    explicit_mode_i,
    input  logic [7:0]                    pmu_scalar_crit_i,
    input  logic [7:0]                    pmu_smt_util_i,
    input  logic [7:0]                    pmu_vec_density_i,
    input  logic [7:0]                    pmu_cohort_match_i,

    // Hart 0 IMEM / DMEM / Ext-write
    output logic                          h0_imem_req_valid_o,
    input  logic                          h0_imem_req_ready_i,
    output logic [SMT_XLEN-1:0]           h0_imem_req_addr_o,
    output logic [2:0]                    h0_imem_req_size_o,
    output logic [SMT_REQ_ID_W-1:0]       h0_imem_req_id_o,
    output logic [SMT_EPOCH_W-1:0]        h0_imem_req_epoch_o,
    input  logic                          h0_imem_rsp_valid_i,
    output logic                          h0_imem_rsp_ready_o,
    input  logic [SMT_XLEN-1:0]           h0_imem_rsp_rdata_i,
    input  logic                          h0_imem_rsp_fault_i,
    input  logic [SMT_REQ_ID_W-1:0]       h0_imem_rsp_id_i,
    input  logic [SMT_EPOCH_W-1:0]        h0_imem_rsp_epoch_i,
    input  logic [2:0]                    h0_imem_rsp_len_i,

    output logic                          h0_dmem_req_valid_o,
    input  logic                          h0_dmem_req_ready_i,
    output logic                          h0_dmem_req_we_o,
    output logic [SMT_XLEN-1:0]           h0_dmem_req_addr_o,
    output logic [2:0]                    h0_dmem_req_size_o,
    output logic [SMT_XLEN/8-1:0]         h0_dmem_req_wstrb_o,
    output logic [SMT_XLEN-1:0]           h0_dmem_req_wdata_o,
    output logic                          h0_dmem_req_amo_o,
    output logic [3:0]                    h0_dmem_req_amo_op_o,
    output logic                          h0_dmem_req_aq_o,
    output logic                          h0_dmem_req_rl_o,
    input  logic                          h0_dmem_rsp_valid_i,
    output logic                          h0_dmem_rsp_ready_o,
    input  logic [SMT_XLEN-1:0]           h0_dmem_rsp_rdata_i,
    input  logic                          h0_dmem_rsp_fault_i,
    input  logic                          h0_ext_write_valid_i,
    input  logic [63:0]                   h0_ext_write_addr_i,
    input  logic [3:0]                    h0_ext_write_bytes_i,

    // Hart 1 IMEM / DMEM / Ext-write
    output logic                          h1_imem_req_valid_o,
    input  logic                          h1_imem_req_ready_i,
    output logic [SMT_XLEN-1:0]           h1_imem_req_addr_o,
    output logic [2:0]                    h1_imem_req_size_o,
    output logic [SMT_REQ_ID_W-1:0]       h1_imem_req_id_o,
    output logic [SMT_EPOCH_W-1:0]        h1_imem_req_epoch_o,
    input  logic                          h1_imem_rsp_valid_i,
    output logic                          h1_imem_rsp_ready_o,
    input  logic [SMT_XLEN-1:0]           h1_imem_rsp_rdata_i,
    input  logic                          h1_imem_rsp_fault_i,
    input  logic [SMT_REQ_ID_W-1:0]       h1_imem_rsp_id_i,
    input  logic [SMT_EPOCH_W-1:0]        h1_imem_rsp_epoch_i,
    input  logic [2:0]                    h1_imem_rsp_len_i,

    output logic                          h1_dmem_req_valid_o,
    input  logic                          h1_dmem_req_ready_i,
    output logic                          h1_dmem_req_we_o,
    output logic [SMT_XLEN-1:0]           h1_dmem_req_addr_o,
    output logic [2:0]                    h1_dmem_req_size_o,
    output logic [SMT_XLEN/8-1:0]         h1_dmem_req_wstrb_o,
    output logic [SMT_XLEN-1:0]           h1_dmem_req_wdata_o,
    output logic                          h1_dmem_req_amo_o,
    output logic [3:0]                    h1_dmem_req_amo_op_o,
    output logic                          h1_dmem_req_aq_o,
    output logic                          h1_dmem_req_rl_o,
    input  logic                          h1_dmem_rsp_valid_i,
    output logic                          h1_dmem_rsp_ready_o,
    input  logic [SMT_XLEN-1:0]           h1_dmem_rsp_rdata_i,
    input  logic                          h1_dmem_rsp_fault_i,
    input  logic                          h1_ext_write_valid_i,
    input  logic [63:0]                   h1_ext_write_addr_i,
    input  logic [3:0]                    h1_ext_write_bytes_i,

    // Cross-hart borrow execution request ports
    input  logic                          b_h0_req_valid_i,
    output logic                          o_b_h0_req_ready_o,
    input  logic                          b_h0_prefer_borrowed_i,
    input  logic [2:0]                    b_h0_op_i,
    input  logic [63:0]                   b_h0_rs1_i,
    input  logic [63:0]                   b_h0_rs2_i,
    input  logic [SMT_ROB_IDX_W-1:0]      b_h0_rob_idx_i,
    input  logic [SMT_PRD_W-1:0]          b_h0_prd_i,
    input  logic [7:0]                    b_h0_macro_tag_i,

    input  logic                          b_h1_req_valid_i,
    output logic                          o_b_h1_req_ready_o,
    input  logic [2:0]                    b_h1_op_i,
    input  logic [63:0]                   b_h1_rs1_i,
    input  logic [63:0]                   b_h1_rs2_i,
    input  logic [SMT_ROB_IDX_W-1:0]      b_h1_rob_idx_i,
    input  logic [SMT_PRD_W-1:0]          b_h1_prd_i,
    input  logic [7:0]                    b_h1_macro_tag_i,

    // Personality telemetry outputs
    output logic [2:0]                    o_pers_active_mode_o,
    output logic [2:0]                    o_pers_fsm_state_o,
    output logic [7:0]                    o_pers_owner_gen_o,
    output logic                          o_pers_admit_enable_o,
    output logic [4:0]                    o_pers_lane_quota_h0_o,
    output logic [4:0]                    o_pers_lane_quota_h1_o,
    output logic [15:0]                   o_pers_switch_count_o,
    output logic [15:0]                   o_pers_useful_cycles_o,
    output logic [15:0]                   o_pers_drain_cycles_o,

    // Borrow WB & credit telemetry outputs
    output logic [1:0]                    o_b_active_mode_o,
    output logic [2:0]                    o_b_fsm_state_o,
    output logic [3:0]                    o_b_owner_gen_o,
    output logic                          o_b_h0_wb_valid_o,
    output logic                          o_b_h0_wb_from_borrowed_o,
    output logic [SMT_ROB_IDX_W-1:0]      o_b_h0_wb_rob_idx_o,
    output logic [SMT_PRD_W-1:0]          o_b_h0_wb_prd_o,
    output logic [7:0]                    o_b_h0_wb_macro_tag_o,
    output logic [3:0]                    o_b_h0_wb_owner_gen_o,
    output logic [63:0]                   o_b_h0_wb_data_o,
    output logic                          o_b_h1_wb_valid_o,
    output logic [SMT_ROB_IDX_W-1:0]      o_b_h1_wb_rob_idx_o,
    output logic [SMT_PRD_W-1:0]          o_b_h1_wb_prd_o,
    output logic [7:0]                    o_b_h1_wb_macro_tag_o,
    output logic [3:0]                    o_b_h1_wb_owner_gen_o,
    output logic [63:0]                   o_b_h1_wb_data_o,
    output logic [3:0]                    o_b_h0_credits_o,
    output logic [3:0]                    o_b_h1_credits_o,
    output logic [15:0]                   o_b_borrow_issue_count_o,
    output logic [15:0]                   o_b_transition_cycles_o,

    // Geometry metadata
    output logic [31:0]                   o_geom_hart_w_o,
    output logic [31:0]                   o_geom_ret_n_o,

    // Per-hart architectural event stream & status (Hart 0)
    output logic [31:0]                   o_h0_commit_ctr_o,
    output logic [SMT_RET_N-1:0]          o_h0_ev_valid_o,
    output logic [SMT_RET_N-1:0]          o_h0_ev_trap_o,
    output logic [SMT_RET_N*SMT_XLEN-1:0] o_h0_ev_pc_o,
    output logic [SMT_RET_N-1:0]          o_h0_ev_reg_we_o,
    output logic [SMT_RET_N*SMT_RD_W-1:0] o_h0_ev_rd_o,
    output logic [SMT_RET_N*SMT_XLEN-1:0] o_h0_ev_value_o,
    output logic [SMT_RET_N-1:0]          o_h0_ev_store_o,
    output logic [SMT_RET_N*SMT_XLEN-1:0] o_h0_ev_store_addr_o,
    output logic [SMT_RET_N*SMT_XLEN-1:0] o_h0_ev_store_data_o,
    output logic [SMT_RET_N*SMT_XLEN-1:0] o_h0_ev_trap_cause_o,
    output logic [SMT_XLEN-1:0]           o_h0_arch_pc_o,
    output logic [15:0]                   o_h0_arch_asid_o,
    output logic                          o_h0_inflight_busy_o,
    output logic                          o_h0_trap_valid_o,
    output logic                          o_h0_wfi_halt_o,
    output logic [31:0]                   o_h0_rob_occupied_o,

    // Per-hart architectural event stream & status (Hart 1)
    output logic [31:0]                   o_h1_commit_ctr_o,
    output logic [SMT_RET_N-1:0]          o_h1_ev_valid_o,
    output logic [SMT_RET_N-1:0]          o_h1_ev_trap_o,
    output logic [SMT_RET_N*SMT_XLEN-1:0] o_h1_ev_pc_o,
    output logic [SMT_RET_N-1:0]          o_h1_ev_reg_we_o,
    output logic [SMT_RET_N*SMT_RD_W-1:0] o_h1_ev_rd_o,
    output logic [SMT_RET_N*SMT_XLEN-1:0] o_h1_ev_value_o,
    output logic [SMT_RET_N-1:0]          o_h1_ev_store_o,
    output logic [SMT_RET_N*SMT_XLEN-1:0] o_h1_ev_store_addr_o,
    output logic [SMT_RET_N*SMT_XLEN-1:0] o_h1_ev_store_data_o,
    output logic [SMT_RET_N*SMT_XLEN-1:0] o_h1_ev_trap_cause_o,
    output logic [SMT_XLEN-1:0]           o_h1_arch_pc_o,
    output logic [15:0]                   o_h1_arch_asid_o,
    output logic                          o_h1_inflight_busy_o,
    output logic                          o_h1_trap_valid_o,
    output logic                          o_h1_wfi_halt_o,
    output logic [31:0]                   o_h1_rob_occupied_o,

    // Wave 10E: Live vector lane-quota, WB-L1D coherence snoop & optional Tile-L0 / LR-SC observability
    input  logic                          coh_wb_snoop_en_i = 1'b0,
    input  logic                          unconv_mpp_en_i = 1'b0,
    output logic [4:0]                    o_h0_lane_quota_o,
    output logic [4:0]                    o_h1_lane_quota_o,
    output logic [31:0]                   o_h0_unconv_l0_hit_cnt_o,
    output logic [31:0]                   o_h0_unconv_l0_inv_cnt_o,
    output logic [31:0]                   o_h1_unconv_l0_hit_cnt_o,
    output logic [31:0]                   o_h1_unconv_l0_inv_cnt_o,
    output logic                          o_h0_mem_res_valid_o,
    output logic                          o_h1_mem_res_valid_o,

    // Wave 11D: Autonomous hardware PMU scoring, lane-quota boundary telemetry & SWMR crossbar (default-off)
    input  logic                          pmu_auto_en_i = 1'b0,
    input  logic                          h0_lane_quota_req_ovr_i = 1'b0,
    input  logic [4:0]                    h0_lane_quota_val_ovr_i = 5'd0,
    output logic [31:0]                   o_h0_vec_macro_ctr_o,
    output logic [31:0]                   o_h1_vec_macro_ctr_o,
    output logic [31:0]                   o_h0_pub_mid_macro_ctr_o,
    output logic [31:0]                   o_h1_pub_mid_macro_ctr_o,
    output logic                          o_h0_lane_macro_live_o,
    output logic                          o_h1_lane_macro_live_o,
    input  logic                          coh_xbar_en_i = 1'b0,
    output logic                          sh_dmem_req_valid_o,
    input  logic                          sh_dmem_req_ready_i = 1'b0,
    output logic                          sh_dmem_req_we_o,
    output logic [SMT_XLEN-1:0]           sh_dmem_req_addr_o,
    output logic [2:0]                    sh_dmem_req_size_o,
    output logic [SMT_XLEN/8-1:0]         sh_dmem_req_wstrb_o,
    output logic [SMT_XLEN-1:0]           sh_dmem_req_wdata_o,
    output logic                          sh_dmem_req_amo_o,
    output logic [3:0]                    sh_dmem_req_amo_op_o,
    output logic                          sh_dmem_req_aq_o,
    output logic                          sh_dmem_req_rl_o,
    input  logic                          sh_dmem_rsp_valid_i = 1'b0,
    output logic                          sh_dmem_rsp_ready_o,
    input  logic [SMT_XLEN-1:0]           sh_dmem_rsp_rdata_i = '0,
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

    // Wave 19B D2: Optional Dual-Frontend Co-Execution per-hart Chimera injection
    // & cross-hart SMC invalidation hooks (gated by ENABLE_DUAL_FE_HOOK = 1'b0 default!)
    input  logic                                h0_chimera_inj_en_i    = 1'b0,
    input  logic                                h0_chimera_inj_valid_i = 1'b0,
    input  logic [SMT_GRP_CNT_W-1:0]            h0_chimera_inj_count_i = '0,
    input  logic [SMT_DECODE_W*SMT_XLEN-1:0]    h0_chimera_inj_pc_i    = '0,
    input  logic [SMT_DECODE_W*SMT_CTL_W-1:0]   h0_chimera_inj_ctl_i   = '0,
    input  logic [SMT_DECODE_W*3-1:0]           h0_chimera_inj_len_i   = '0,
    input  logic [SMT_DECODE_W*32-1:0]          h0_chimera_inj_bits_i  = '0,
    output logic                                o_h0_chimera_inj_ready_o,

    input  logic                                h1_chimera_inj_en_i    = 1'b0,
    input  logic                                h1_chimera_inj_valid_i = 1'b0,
    input  logic [SMT_GRP_CNT_W-1:0]            h1_chimera_inj_count_i = '0,
    input  logic [SMT_DECODE_W*SMT_XLEN-1:0]    h1_chimera_inj_pc_i    = '0,
    input  logic [SMT_DECODE_W*SMT_CTL_W-1:0]   h1_chimera_inj_ctl_i   = '0,
    input  logic [SMT_DECODE_W*3-1:0]           h1_chimera_inj_len_i   = '0,
    input  logic [SMT_DECODE_W*32-1:0]          h1_chimera_inj_bits_i  = '0,
    output logic                                o_h1_chimera_inj_ready_o,

    output logic                                o_h0_to_h1_smc_inv_valid_o,
    output logic [63:0]                         o_h0_to_h1_smc_inv_addr_o,
    output logic                                o_h0_to_h1_smc_inv_all_o,
    output logic                                o_h1_to_h0_smc_inv_valid_o,
    output logic [63:0]                         o_h1_to_h0_smc_inv_addr_o,
    output logic                                o_h1_to_h0_smc_inv_all_o,
    // Wave 20A ARCH-P1-04: Per-hart dynamic Chimera Ztso memory-ordering forwarding
    input  logic                                h0_chimera_ztso_en_i   = 1'b0,
    input  logic                                h1_chimera_ztso_en_i   = 1'b0,
    // Wave 20B.2 RDC / DFT scan-reset bypass hooks (default 0/1 = normal functional mode)
    input  logic                                dft_rst_bypass_i       = 1'b0,
    input  logic                                dft_rst_ni             = 1'b1
);

  localparam int unsigned SMT_HART0_PARAM = 32'd0;
  localparam int unsigned SMT_HART1_PARAM = 32'd1;

  assign o_geom_hart_w_o = 32'(SMT_HART_W);
  assign o_geom_ret_n_o  = 32'(SMT_RET_N);

  // Wave 20B.2 RDC / SYNCASYNCNET fix:
  //   - `u_pers` (`mosaic_personality_ctrl`) now uses synchronous active-low reset (`!rst`, 0-cycle release).
  //   - `u_borrow` (`mosaic_hart_borrow`) still uses async `negedge rst_n`; drive it from a
  //     glitch-free registered reset bridge (`rst_n_borrow_q`) with DFT scan-reset bypass
  //     so combinational `!rst` never feeds an async reset pin directly.
  logic rst_n_borrow_q;
  always_ff @(posedge clk) begin : ff_borrow_rst_bridge
    if (rst) rst_n_borrow_q <= 1'b0;
    else     rst_n_borrow_q <= 1'b1;
  end
  wire rst_n_borrow_c = dft_rst_bypass_i ? dft_rst_ni : rst_n_borrow_q;

  // Packed struct adapters for Hart 0 and Hart 1 memory interfaces
  /* verilator lint_off UNUSEDSIGNAL */
  mosaic_uop_pkg::mem_req_t h0_imem_req_s, h0_dmem_req_s;
  mosaic_uop_pkg::mem_req_t h1_imem_req_s, h1_dmem_req_s;
  /* verilator lint_on UNUSEDSIGNAL */
  mosaic_uop_pkg::mem_rsp_t h0_imem_rsp_s, h0_dmem_rsp_s;
  mosaic_uop_pkg::mem_rsp_t h1_imem_rsp_s, h1_dmem_rsp_s;

  logic        h0_core_dmem_req_valid, h1_core_dmem_req_valid;
  logic        h0_core_dmem_dirty_wb, h1_core_dmem_dirty_wb;
  logic        h0_core_dmem_req_ready, h1_core_dmem_req_ready;
  logic        h0_core_dmem_rsp_valid, h1_core_dmem_rsp_valid;
  logic        h0_core_dmem_rsp_ready, h1_core_dmem_rsp_ready;
  logic        xbar_h0_dmem_req_ready, xbar_h1_dmem_req_ready;
  logic        xbar_h0_dmem_rsp_valid, xbar_h1_dmem_rsp_valid;
  logic [63:0] xbar_h0_dmem_rsp_rdata, xbar_h1_dmem_rsp_rdata;
  logic        xbar_h0_dmem_rsp_fault, xbar_h1_dmem_rsp_fault;
  logic        xbar_h0_snoop_valid,    xbar_h1_snoop_valid;
  logic [63:0] xbar_h0_snoop_addr,     xbar_h1_snoop_addr;
  logic [3:0]  xbar_h0_snoop_bytes,    xbar_h1_snoop_bytes;
  logic        xbar_h0_snoop_all,      xbar_h1_snoop_all;

  assign h0_imem_req_addr_o = h0_imem_req_s.addr;
  assign h0_imem_req_size_o = h0_imem_req_s.size;
  assign h1_imem_req_addr_o = h1_imem_req_s.addr;
  assign h1_imem_req_size_o = h1_imem_req_s.size;

  assign h0_dmem_req_valid_o    = coh_xbar_en_i ? 1'b0 : h0_core_dmem_req_valid;
  assign h0_dmem_rsp_ready_o    = coh_xbar_en_i ? 1'b0 : h0_core_dmem_rsp_ready;
  assign h0_core_dmem_req_ready = coh_xbar_en_i ? xbar_h0_dmem_req_ready : h0_dmem_req_ready_i;
  assign h0_core_dmem_rsp_valid = coh_xbar_en_i ? xbar_h0_dmem_rsp_valid : h0_dmem_rsp_valid_i;

  assign h1_dmem_req_valid_o    = coh_xbar_en_i ? 1'b0 : h1_core_dmem_req_valid;
  assign h1_dmem_rsp_ready_o    = coh_xbar_en_i ? 1'b0 : h1_core_dmem_rsp_ready;
  assign h1_core_dmem_req_ready = coh_xbar_en_i ? xbar_h1_dmem_req_ready : h1_dmem_req_ready_i;
  assign h1_core_dmem_rsp_valid = coh_xbar_en_i ? xbar_h1_dmem_rsp_valid : h1_dmem_rsp_valid_i;

  always_comb begin
    h0_imem_rsp_s       = '0;
    h0_imem_rsp_s.rdata = h0_imem_rsp_rdata_i;
    h0_imem_rsp_s.fault = h0_imem_rsp_fault_i;

    h1_imem_rsp_s       = '0;
    h1_imem_rsp_s.rdata = h1_imem_rsp_rdata_i;
    h1_imem_rsp_s.fault = h1_imem_rsp_fault_i;

    h0_dmem_rsp_s       = '0;
    h0_dmem_rsp_s.rdata = coh_xbar_en_i ? xbar_h0_dmem_rsp_rdata : h0_dmem_rsp_rdata_i;
    h0_dmem_rsp_s.fault = coh_xbar_en_i ? xbar_h0_dmem_rsp_fault : h0_dmem_rsp_fault_i;

    h1_dmem_rsp_s       = '0;
    h1_dmem_rsp_s.rdata = coh_xbar_en_i ? xbar_h1_dmem_rsp_rdata : h1_dmem_rsp_rdata_i;
    h1_dmem_rsp_s.fault = coh_xbar_en_i ? xbar_h1_dmem_rsp_fault : h1_dmem_rsp_fault_i;
  end

  assign h0_dmem_req_we_o     = h0_dmem_req_s.we;
  assign h0_dmem_req_addr_o   = h0_dmem_req_s.addr;
  assign h0_dmem_req_size_o   = h0_dmem_req_s.size;
  assign h0_dmem_req_wstrb_o  = h0_dmem_req_s.wstrb;
  assign h0_dmem_req_wdata_o  = h0_dmem_req_s.wdata;
  assign h0_dmem_req_amo_o    = h0_dmem_req_s.amo;
  assign h0_dmem_req_amo_op_o = 4'(h0_dmem_req_s.amo_op);
  assign h0_dmem_req_aq_o     = h0_dmem_req_s.aq;
  assign h0_dmem_req_rl_o     = h0_dmem_req_s.rl;

  assign h1_dmem_req_we_o     = h1_dmem_req_s.we;
  assign h1_dmem_req_addr_o   = h1_dmem_req_s.addr;
  assign h1_dmem_req_size_o   = h1_dmem_req_s.size;
  assign h1_dmem_req_wstrb_o  = h1_dmem_req_s.wstrb;
  assign h1_dmem_req_wdata_o  = h1_dmem_req_s.wdata;
  assign h1_dmem_req_amo_o    = h1_dmem_req_s.amo;
  assign h1_dmem_req_amo_op_o = 4'(h1_dmem_req_s.amo_op);
  assign h1_dmem_req_aq_o     = h1_dmem_req_s.aq;
  assign h1_dmem_req_rl_o     = h1_dmem_req_s.rl;

  // Personality & Borrow orchestration signals
  logic                 h0_inflight_busy, h1_inflight_busy;
  logic                 h0_trap_valid, h1_trap_valid;
  logic                 h0_wfi_halt, h1_wfi_halt;
  logic [SMT_RET_N-1:0] h0_ev_valid, h1_ev_valid;
  logic [31:0]          h0_vec_macro_ctr, h1_vec_macro_ctr;
  logic                 h0_lane_macro_live, h1_lane_macro_live;
  logic [2:0]           pers_active_mode;
  logic                 pers_admit_en;
  logic [1:0]           borrow_target_mode;
  logic                 h0_admit_hold, h1_admit_hold;

  assign o_pers_active_mode_o  = pers_active_mode;
  assign o_pers_admit_enable_o = pers_admit_en;
  assign o_h0_inflight_busy_o  = h0_inflight_busy;
  assign o_h1_inflight_busy_o  = h1_inflight_busy;
  assign o_h0_trap_valid_o     = h0_trap_valid;
  assign o_h1_trap_valid_o     = h1_trap_valid;
  assign o_h0_wfi_halt_o       = h0_wfi_halt;
  assign o_h1_wfi_halt_o       = h1_wfi_halt;
  assign o_h0_ev_valid_o       = h0_ev_valid;
  assign o_h1_ev_valid_o       = h1_ev_valid;
  assign o_h0_vec_macro_ctr_o  = h0_vec_macro_ctr;
  assign o_h1_vec_macro_ctr_o  = h1_vec_macro_ctr;
  assign o_h0_lane_macro_live_o = h0_lane_macro_live;
  assign o_h1_lane_macro_live_o = h1_lane_macro_live;

  assign h0_admit_hold = !pers_admit_en || !hart_en_i[0];
  assign h1_admit_hold = !pers_admit_en || !hart_en_i[1] ||
                         (pers_active_mode == 3'd0) || (pers_active_mode == 3'd3);

  assign borrow_target_mode = (pers_active_mode == 3'd2) ? 2'd2 :
                              ((pers_active_mode == 3'd0) ? 2'd1 : 2'd0);

  logic [4:0] pers_lane_quota_h0, pers_lane_quota_h1;
  assign o_pers_lane_quota_h0_o = pers_lane_quota_h0;
  assign o_pers_lane_quota_h1_o = pers_lane_quota_h1;

  // Wave 11D: Autonomous hardware PMU telemetry generator (`pmu_auto_en_i = 1`)
  // Samples a 32-cycle sliding window of live retirements and RVV macro activity
  // to drive SCALAR <-> SMT <-> BORROW <-> RVV transitions without external PMU stimulus.
  logic [4:0]  pmu_win_cnt_q;
  logic [7:0]  pmu_h0_ret_q, pmu_h1_ret_q;
  logic [5:0]  pmu_h0_vec_q;
  logic [31:0] pmu_h0_vec_prev_q;
  logic [7:0]  auto_scalar_q, auto_smt_q, auto_vec_q, auto_cohort_q;

  logic [4:0]  h0_ret_step_c, h1_ret_step_c;
  always_comb begin
    h0_ret_step_c = 5'd0;
    h1_ret_step_c = 5'd0;
    for (int unsigned l = 0; l < SMT_RET_N; l++) begin
      if (h0_ev_valid[l]) h0_ret_step_c = h0_ret_step_c + 5'd1;
      if (h1_ev_valid[l]) h1_ret_step_c = h1_ret_step_c + 5'd1;
    end
  end

  always_ff @(posedge clk) begin : smt_auto_pmu_ff
    logic       vec_act_v;
    logic       h0_want_v, h1_want_v;
    logic [7:0] r0_v, r1_v;
    logic [5:0] v0_v;
    if (rst) begin
      pmu_win_cnt_q     <= 5'd0;
      pmu_h0_ret_q      <= 8'd0;
      pmu_h1_ret_q      <= 8'd0;
      pmu_h0_vec_q      <= 6'd0;
      pmu_h0_vec_prev_q <= 32'd0;
      auto_scalar_q     <= 8'd30;
      auto_smt_q        <= 8'd80;
      auto_vec_q        <= 8'd0;
      auto_cohort_q     <= 8'd0;
    end else begin
      pmu_h0_vec_prev_q <= h0_vec_macro_ctr;
      vec_act_v          = h0_lane_macro_live || (h0_vec_macro_ctr != pmu_h0_vec_prev_q);
      r0_v               = (pmu_h0_ret_q > 8'd240) ? 8'd240 : (pmu_h0_ret_q + {3'd0, h0_ret_step_c});
      r1_v               = (pmu_h1_ret_q > 8'd240) ? 8'd240 : (pmu_h1_ret_q + {3'd0, h1_ret_step_c});
      v0_v               = pmu_h0_vec_q + {5'd0, vec_act_v};

      if (pmu_win_cnt_q == 5'd31) begin
        h0_want_v     = hart_en_i[0] && !h0_wfi_halt;
        h1_want_v     = hart_en_i[1] && !h1_wfi_halt;
        pmu_win_cnt_q <= 5'd0;
        pmu_h0_ret_q  <= 8'd0;
        pmu_h1_ret_q  <= 8'd0;
        pmu_h0_vec_q  <= 6'd0;
        auto_cohort_q <= 8'd0;

        if (v0_v != 6'd0) begin
          // Active RVV macro traffic on Hart 0 -> expand to full-width PERS_RVV (LANES_MAX)
          auto_vec_q    <= 8'd90;
          auto_scalar_q <= 8'd20;
          auto_smt_q    <= h1_want_v ? 8'd45 : 8'd10;
        end else if (h0_want_v && h1_want_v) begin
          if ((r0_v >= (r1_v + 8'd12)) && (pers_active_mode == 3'd1)) begin
            // Asymmetric load (Hart 0 heavily outpacing Hart 1 in SMT) -> PERS_BORROW (score=37)
            auto_scalar_q <= 8'd24;
            auto_smt_q    <= 8'd10;
            auto_vec_q    <= 8'd0;
          end else begin
            // Dual-thread progress -> balanced PERS_SMT
            auto_scalar_q <= 8'd30;
            auto_smt_q    <= 8'd80;
            auto_vec_q    <= 8'd0;
          end
        end else if (h0_want_v) begin
          // Solo Hart 0 -> PERS_SCALAR
          auto_scalar_q <= 8'd85;
          auto_smt_q    <= 8'd10;
          auto_vec_q    <= 8'd0;
        end else begin
          // Solo Hart 1 -> keep Hart 1 unparked via PERS_SMT
          auto_scalar_q <= 8'd10;
          auto_smt_q    <= 8'd85;
          auto_vec_q    <= 8'd0;
        end
      end else begin
        pmu_win_cnt_q <= pmu_win_cnt_q + 5'd1;
        pmu_h0_ret_q  <= r0_v;
        pmu_h1_ret_q  <= r1_v;
        pmu_h0_vec_q  <= v0_v;
      end
    end
  end

  wire [7:0] pmu_scalar_eff_c = pmu_auto_en_i ? auto_scalar_q : pmu_scalar_crit_i;
  wire [7:0] pmu_smt_eff_c    = pmu_auto_en_i ? auto_smt_q    : pmu_smt_util_i;
  wire [7:0] pmu_vec_eff_c    = pmu_auto_en_i ? auto_vec_q    : pmu_vec_density_i;
  wire [7:0] pmu_cohort_eff_c = pmu_auto_en_i ? auto_cohort_q : pmu_cohort_match_i;

  mosaic_personality_ctrl #(
      .MIN_RESIDENCE (16),
      .HYST_DELTA    (12),
      .LANES_MAX     (SMT_VEC_SLOTS)
  ) u_pers (
      .clk                (clk),
      .rst_n              (!rst),
      .adaptive_enable_i  (adaptive_enable_i),
      .explicit_mode_i    (explicit_mode_i),
      .in_flight_busy_i   (h0_inflight_busy || h1_inflight_busy),
      .pmu_scalar_crit_i  (pmu_scalar_eff_c),
      .pmu_smt_util_i     (pmu_smt_eff_c),
      .pmu_vec_density_i  (pmu_vec_eff_c),
      .pmu_cohort_match_i (pmu_cohort_eff_c),
      .active_mode_o      (pers_active_mode),
      .fsm_state_o        (o_pers_fsm_state_o),
      .owner_gen_o        (o_pers_owner_gen_o),
      .admit_enable_o     (pers_admit_en),
      .lane_quota_h0_o    (pers_lane_quota_h0),
      .lane_quota_h1_o    (pers_lane_quota_h1),
      .switch_count_o     (o_pers_switch_count_o),
      .useful_cycles_o    (o_pers_useful_cycles_o),
      .drain_cycles_o     (o_pers_drain_cycles_o)
  );

  mosaic_hart_borrow #(
      .MAX_CREDITS (8),
      .ROB_IDX_W   (SMT_ROB_IDX_W),
      .PRD_W       (SMT_PRD_W)
  ) u_borrow (
      .clk                    (clk),
      .rst_n                  (rst_n_borrow_c),
      .target_mode_i          (borrow_target_mode),
      .active_mode_o          (o_b_active_mode_o),
      .fsm_state_o            (o_b_fsm_state_o),
      .owner_gen_o            (o_b_owner_gen_o),
      .donor_h1_idle_i        (!h1_inflight_busy),
      .flush_valid_i          ({h1_trap_valid, h0_trap_valid}),
      .h0_req_valid_i         (b_h0_req_valid_i),
      .h0_req_ready_o         (o_b_h0_req_ready_o),
      .h0_prefer_borrowed_i   (b_h0_prefer_borrowed_i),
      .h0_op_i                (b_h0_op_i),
      .h0_rs1_i               (b_h0_rs1_i),
      .h0_rs2_i               (b_h0_rs2_i),
      .h0_rob_idx_i           (b_h0_rob_idx_i),
      .h0_prd_i               (b_h0_prd_i),
      .h0_macro_tag_i         (b_h0_macro_tag_i),
      .h1_req_valid_i         (b_h1_req_valid_i),
      .h1_req_ready_o         (o_b_h1_req_ready_o),
      .h1_op_i                (b_h1_op_i),
      .h1_rs1_i               (b_h1_rs1_i),
      .h1_rs2_i               (b_h1_rs2_i),
      .h1_rob_idx_i           (b_h1_rob_idx_i),
      .h1_prd_i               (b_h1_prd_i),
      .h1_macro_tag_i         (b_h1_macro_tag_i),
      .h0_wb_valid_o          (o_b_h0_wb_valid_o),
      .h0_wb_from_borrowed_o  (o_b_h0_wb_from_borrowed_o),
      .h0_wb_rob_idx_o        (o_b_h0_wb_rob_idx_o),
      .h0_wb_prd_o            (o_b_h0_wb_prd_o),
      .h0_wb_macro_tag_o      (o_b_h0_wb_macro_tag_o),
      .h0_wb_owner_gen_o      (o_b_h0_wb_owner_gen_o),
      .h0_wb_data_o           (o_b_h0_wb_data_o),
      .h1_wb_valid_o          (o_b_h1_wb_valid_o),
      .h1_wb_rob_idx_o        (o_b_h1_wb_rob_idx_o),
      .h1_wb_prd_o            (o_b_h1_wb_prd_o),
      .h1_wb_macro_tag_o      (o_b_h1_wb_macro_tag_o),
      .h1_wb_owner_gen_o      (o_b_h1_wb_owner_gen_o),
      .h1_wb_data_o           (o_b_h1_wb_data_o),
      .h0_credits_o           (o_b_h0_credits_o),
      .h1_credits_o           (o_b_h1_credits_o),
      .borrow_issue_count_o   (o_b_borrow_issue_count_o),
      .transition_cycles_o    (o_b_transition_cycles_o)
  );

  // =========================================================================
  // Thread 0 (`u_h0`, HART_ID = 0) and Thread 1 (`u_h1`, HART_ID = 1)
  // =========================================================================
  /* verilator lint_off PINCONNECTEMPTY */
  // Peer hardware coherence snoop: registered CPU-side WB-L1D store/AMO/CBO/vector
  // + bus writebacks invalidate peer's L0/LLB/L1D/LR-SC with zero combinational loops.
  logic        h0_coh_wr_valid, h1_coh_wr_valid;
  logic [63:0] h0_coh_wr_addr,  h1_coh_wr_addr;
  logic [3:0]  h0_coh_wr_bytes, h1_coh_wr_bytes;
  logic        h0_coh_wr_all,   h1_coh_wr_all;
  logic        h0_coh_snoop_busy, h1_coh_snoop_busy;

  // Wave 11D: SWMR Directory-Backed Coherent Dual-Hart Crossbar (active when coh_xbar_en_i == 1)
  mosaic_dualcore_coh_xbar #(
      .NUM_LINES  (64),
      .LINE_WORDS (8)
  ) u_coh_xbar (
      .clk                     (clk),
      .rst                     (rst),
      .coh_xbar_en_i           (coh_xbar_en_i),
      .c0_dmem_req_valid_i     (coh_xbar_en_i && h0_core_dmem_req_valid),
      .c0_dmem_req_ready_o     (xbar_h0_dmem_req_ready),
      .c0_dmem_req_we_i        (h0_dmem_req_s.we),
      .c0_dmem_req_dirty_wb_i  (h0_core_dmem_dirty_wb),
      .c0_dmem_req_addr_i      (h0_dmem_req_s.addr),
      .c0_dmem_req_size_i      (h0_dmem_req_s.size),
      .c0_dmem_req_wstrb_i     (h0_dmem_req_s.wstrb),
      .c0_dmem_req_wdata_i     (h0_dmem_req_s.wdata),
      .c0_dmem_req_amo_i       (h0_dmem_req_s.amo),
      .c0_dmem_req_amo_op_i    (4'(h0_dmem_req_s.amo_op)),
      .c0_dmem_req_aq_i        (h0_dmem_req_s.aq),
      .c0_dmem_req_rl_i        (h0_dmem_req_s.rl),
      .c0_dmem_rsp_valid_o     (xbar_h0_dmem_rsp_valid),
      .c0_dmem_rsp_ready_i     (h0_core_dmem_rsp_ready),
      .c0_dmem_rsp_rdata_o     (xbar_h0_dmem_rsp_rdata),
      .c0_dmem_rsp_fault_o     (xbar_h0_dmem_rsp_fault),
      .c1_dmem_req_valid_i     (coh_xbar_en_i && h1_core_dmem_req_valid),
      .c1_dmem_req_ready_o     (xbar_h1_dmem_req_ready),
      .c1_dmem_req_we_i        (h1_dmem_req_s.we),
      .c1_dmem_req_dirty_wb_i  (h1_core_dmem_dirty_wb),
      .c1_dmem_req_addr_i      (h1_dmem_req_s.addr),
      .c1_dmem_req_size_i      (h1_dmem_req_s.size),
      .c1_dmem_req_wstrb_i     (h1_dmem_req_s.wstrb),
      .c1_dmem_req_wdata_i     (h1_dmem_req_s.wdata),
      .c1_dmem_req_amo_i       (h1_dmem_req_s.amo),
      .c1_dmem_req_amo_op_i    (4'(h1_dmem_req_s.amo_op)),
      .c1_dmem_req_aq_i        (h1_dmem_req_s.aq),
      .c1_dmem_req_rl_i        (h1_dmem_req_s.rl),
      .c1_dmem_rsp_valid_o     (xbar_h1_dmem_rsp_valid),
      .c1_dmem_rsp_ready_i     (h1_core_dmem_rsp_ready),
      .c1_dmem_rsp_rdata_o     (xbar_h1_dmem_rsp_rdata),
      .c1_dmem_rsp_fault_o     (xbar_h1_dmem_rsp_fault),
      .c0_coh_wr_valid_i       (h0_coh_wr_valid),
      .c0_coh_wr_addr_i        (h0_coh_wr_addr),
      .c0_coh_wr_bytes_i       (h0_coh_wr_bytes),
      .c0_coh_wr_all_i         (h0_coh_wr_all),
      .c0_coh_snoop_busy_i     (h0_coh_snoop_busy),
      .c1_coh_wr_valid_i       (h1_coh_wr_valid),
      .c1_coh_wr_addr_i        (h1_coh_wr_addr),
      .c1_coh_wr_bytes_i       (h1_coh_wr_bytes),
      .c1_coh_wr_all_i         (h1_coh_wr_all),
      .c1_coh_snoop_busy_i     (h1_coh_snoop_busy),
      .c0_snoop_valid_o        (xbar_h0_snoop_valid),
      .c0_snoop_addr_o         (xbar_h0_snoop_addr),
      .c0_snoop_bytes_o        (xbar_h0_snoop_bytes),
      .c0_snoop_all_o          (xbar_h0_snoop_all),
      .c1_snoop_valid_o        (xbar_h1_snoop_valid),
      .c1_snoop_addr_o         (xbar_h1_snoop_addr),
      .c1_snoop_bytes_o        (xbar_h1_snoop_bytes),
      .c1_snoop_all_o          (xbar_h1_snoop_all),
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
      .sh_dmem_req_dirty_wb_o  (),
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

  logic        h0_dmem_wr_valid_q, h1_dmem_wr_valid_q;
  logic [63:0] h0_dmem_wr_addr_q,  h1_dmem_wr_addr_q;
  logic [3:0]  h0_dmem_wr_bytes_q, h1_dmem_wr_bytes_q;

  always_ff @(posedge clk) begin
    if (rst) begin
      h0_dmem_wr_valid_q <= 1'b0;
      h0_dmem_wr_addr_q  <= 64'd0;
      h0_dmem_wr_bytes_q <= 4'd0;
      h1_dmem_wr_valid_q <= 1'b0;
      h1_dmem_wr_addr_q  <= 64'd0;
      h1_dmem_wr_bytes_q <= 4'd0;
    end else begin
      h0_dmem_wr_valid_q <= h0_dmem_req_valid_o && h0_dmem_req_ready_i &&
                            (h0_dmem_req_s.we || h0_dmem_req_s.amo);
      h0_dmem_wr_addr_q  <= h0_dmem_req_s.addr;
      h0_dmem_wr_bytes_q <= h0_dmem_req_s.size[2] ? 4'd8 : 4'(1 << h0_dmem_req_s.size[1:0]);
      h1_dmem_wr_valid_q <= h1_dmem_req_valid_o && h1_dmem_req_ready_i &&
                            (h1_dmem_req_s.we || h1_dmem_req_s.amo);
      h1_dmem_wr_addr_q  <= h1_dmem_req_s.addr;
      h1_dmem_wr_bytes_q <= h1_dmem_req_s.size[2] ? 4'd8 : 4'(1 << h1_dmem_req_s.size[1:0]);
    end
  end

  logic        h0_peer_wr_v_c, h1_peer_wr_v_c;
  logic [63:0] h0_peer_wr_addr_c,  h1_peer_wr_addr_c;
  logic [3:0]  h0_peer_wr_bytes_c, h1_peer_wr_bytes_c;
  logic        h0_peer_wr_all_c,   h1_peer_wr_all_c;
  logic        h0_ext_wr_valid_c, h1_ext_wr_valid_c;
  logic [63:0] h0_ext_wr_addr_c,  h1_ext_wr_addr_c;
  logic [3:0]  h0_ext_wr_bytes_c, h1_ext_wr_bytes_c;
  logic        h0_snoop_coll_c,   h1_snoop_coll_c;

`ifdef MOSAIC_FUS_MUTANT_NO_WB_L1D_SNOOP
  assign h0_peer_wr_v_c     = h1_dmem_wr_valid_q;
  assign h0_peer_wr_addr_c  = h1_dmem_wr_addr_q;
  assign h0_peer_wr_bytes_c = h1_dmem_wr_bytes_q;
  assign h0_peer_wr_all_c   = 1'b0;
  assign h1_peer_wr_v_c     = h0_dmem_wr_valid_q;
  assign h1_peer_wr_addr_c  = h0_dmem_wr_addr_q;
  assign h1_peer_wr_bytes_c = h0_dmem_wr_bytes_q;
  assign h1_peer_wr_all_c   = 1'b0;
  /* verilator lint_off UNUSEDSIGNAL */
  logic mut_smt_unused_coh_c;
  assign mut_smt_unused_coh_c = h0_coh_wr_valid ^ h1_coh_wr_valid ^ (^h0_coh_wr_addr) ^
                                (^h1_coh_wr_addr) ^ (^h0_coh_wr_bytes) ^ (^h1_coh_wr_bytes) ^
                                h0_coh_wr_all ^ h1_coh_wr_all;
  /* verilator lint_on UNUSEDSIGNAL */
`else
  wire h0_coh_wr_en_c = coh_wb_snoop_en_i && h0_coh_wr_valid;
  wire h1_coh_wr_en_c = coh_wb_snoop_en_i && h1_coh_wr_valid;
  assign h0_peer_wr_v_c     = h1_coh_wr_en_c || h1_dmem_wr_valid_q;
  assign h0_peer_wr_addr_c  = h1_coh_wr_en_c ? h1_coh_wr_addr  : h1_dmem_wr_addr_q;
  assign h0_peer_wr_bytes_c = h1_coh_wr_en_c ? h1_coh_wr_bytes : h1_dmem_wr_bytes_q;
  assign h0_peer_wr_all_c   = (coh_wb_snoop_en_i && h1_coh_wr_all) ||
                              (h1_coh_wr_en_c && h1_dmem_wr_valid_q &&
                               (h1_coh_wr_addr[63:6] != h1_dmem_wr_addr_q[63:6]));
  assign h1_peer_wr_v_c     = h0_coh_wr_en_c || h0_dmem_wr_valid_q;
  assign h1_peer_wr_addr_c  = h0_coh_wr_en_c ? h0_coh_wr_addr  : h0_dmem_wr_addr_q;
  assign h1_peer_wr_bytes_c = h0_coh_wr_en_c ? h0_coh_wr_bytes : h0_dmem_wr_bytes_q;
  assign h1_peer_wr_all_c   = (coh_wb_snoop_en_i && h0_coh_wr_all) ||
                              (h0_coh_wr_en_c && h0_dmem_wr_valid_q &&
                               (h0_coh_wr_addr[63:6] != h0_dmem_wr_addr_q[63:6]));
`endif

  assign h0_ext_wr_valid_c = coh_xbar_en_i ? xbar_h0_snoop_valid : (h0_ext_write_valid_i || h0_peer_wr_v_c);
  assign h0_ext_wr_addr_c  = coh_xbar_en_i ? xbar_h0_snoop_addr  : (h0_ext_write_valid_i ? h0_ext_write_addr_i : h0_peer_wr_addr_c);
  assign h0_ext_wr_bytes_c = coh_xbar_en_i ? xbar_h0_snoop_bytes : (h0_ext_write_valid_i ? h0_ext_write_bytes_i : h0_peer_wr_bytes_c);
  assign h0_snoop_coll_c   = coh_xbar_en_i ? xbar_h0_snoop_all   : (h0_peer_wr_all_c ||
                             (h0_ext_write_valid_i && h0_peer_wr_v_c &&
                              (h0_ext_write_addr_i[63:6] != h0_peer_wr_addr_c[63:6])));

  assign h1_ext_wr_valid_c = coh_xbar_en_i ? xbar_h1_snoop_valid : (h1_ext_write_valid_i || h1_peer_wr_v_c);
  assign h1_ext_wr_addr_c  = coh_xbar_en_i ? xbar_h1_snoop_addr  : (h1_ext_write_valid_i ? h1_ext_write_addr_i : h1_peer_wr_addr_c);
  assign h1_ext_wr_bytes_c = coh_xbar_en_i ? xbar_h1_snoop_bytes : (h1_ext_write_valid_i ? h1_ext_write_bytes_i : h1_peer_wr_bytes_c);
  assign h1_snoop_coll_c   = coh_xbar_en_i ? xbar_h1_snoop_all   : (h1_peer_wr_all_c ||
                             (h1_ext_write_valid_i && h1_peer_wr_v_c &&
                              (h1_ext_write_addr_i[63:6] != h1_peer_wr_addr_c[63:6])));

  wire       h0_lane_req_eff_c = h0_lane_quota_req_ovr_i || (pers_lane_quota_h0 != 5'd0);
  wire [4:0] h0_lane_val_eff_c = h0_lane_quota_req_ovr_i ? h0_lane_quota_val_ovr_i : pers_lane_quota_h0;

  // Wave 19B D2: Parameterized Dual-Frontend Co-Execution injection & cross-hart SMC hooks
  logic                                h0_inj_en_eff_c,    h1_inj_en_eff_c;
  logic                                h0_inj_valid_eff_c, h1_inj_valid_eff_c;
  logic [SMT_GRP_CNT_W-1:0]            h0_inj_count_eff_c, h1_inj_count_eff_c;
  logic [SMT_DECODE_W*SMT_XLEN-1:0]    h0_inj_pc_eff_c,    h1_inj_pc_eff_c;
  logic [SMT_DECODE_W*SMT_CTL_W-1:0]   h0_inj_ctl_eff_c,   h1_inj_ctl_eff_c;
  logic [SMT_DECODE_W*3-1:0]           h0_inj_len_eff_c,   h1_inj_len_eff_c;
  logic [SMT_DECODE_W*32-1:0]          h0_inj_bits_eff_c,  h1_inj_bits_eff_c;
  logic                                h0_core_inj_ready_w, h1_core_inj_ready_w;

  if (ENABLE_DUAL_FE_HOOK) begin : g_dual_fe_hook_en
    assign h0_inj_en_eff_c            = h0_chimera_inj_en_i;
    assign h0_inj_valid_eff_c         = h0_chimera_inj_valid_i;
    assign h0_inj_count_eff_c         = h0_chimera_inj_count_i;
    assign h0_inj_pc_eff_c            = h0_chimera_inj_pc_i;
    assign h0_inj_ctl_eff_c           = h0_chimera_inj_ctl_i;
    assign h0_inj_len_eff_c           = h0_chimera_inj_len_i;
    assign h0_inj_bits_eff_c          = h0_chimera_inj_bits_i;
    assign o_h0_chimera_inj_ready_o   = h0_core_inj_ready_w;

    assign h1_inj_en_eff_c            = h1_chimera_inj_en_i;
    assign h1_inj_valid_eff_c         = h1_chimera_inj_valid_i;
    assign h1_inj_count_eff_c         = h1_chimera_inj_count_i;
    assign h1_inj_pc_eff_c            = h1_chimera_inj_pc_i;
    assign h1_inj_ctl_eff_c           = h1_chimera_inj_ctl_i;
    assign h1_inj_len_eff_c           = h1_chimera_inj_len_i;
    assign h1_inj_bits_eff_c          = h1_chimera_inj_bits_i;
    assign o_h1_chimera_inj_ready_o   = h1_core_inj_ready_w;

    assign o_h0_to_h1_smc_inv_valid_o = h0_coh_wr_valid || h0_dmem_wr_valid_q;
    assign o_h0_to_h1_smc_inv_addr_o  = h0_coh_wr_valid ? h0_coh_wr_addr : h0_dmem_wr_addr_q;
    assign o_h0_to_h1_smc_inv_all_o   = h0_coh_wr_all;
    assign o_h1_to_h0_smc_inv_valid_o = h1_coh_wr_valid || h1_dmem_wr_valid_q;
    assign o_h1_to_h0_smc_inv_addr_o  = h1_coh_wr_valid ? h1_coh_wr_addr : h1_dmem_wr_addr_q;
    assign o_h1_to_h0_smc_inv_all_o   = h1_coh_wr_all;
  end else begin : g_dual_fe_hook_off
    assign h0_inj_en_eff_c            = 1'b0;
    assign h0_inj_valid_eff_c         = 1'b0;
    assign h0_inj_count_eff_c         = '0;
    assign h0_inj_pc_eff_c            = '0;
    assign h0_inj_ctl_eff_c           = '0;
    assign h0_inj_len_eff_c           = '0;
    assign h0_inj_bits_eff_c          = '0;
    assign o_h0_chimera_inj_ready_o   = 1'b0;

    assign h1_inj_en_eff_c            = 1'b0;
    assign h1_inj_valid_eff_c         = 1'b0;
    assign h1_inj_count_eff_c         = '0;
    assign h1_inj_pc_eff_c            = '0;
    assign h1_inj_ctl_eff_c           = '0;
    assign h1_inj_len_eff_c           = '0;
    assign h1_inj_bits_eff_c          = '0;
    assign o_h1_chimera_inj_ready_o   = 1'b0;

    assign o_h0_to_h1_smc_inv_valid_o = 1'b0;
    assign o_h0_to_h1_smc_inv_addr_o  = 64'd0;
    assign o_h0_to_h1_smc_inv_all_o   = 1'b0;
    assign o_h1_to_h0_smc_inv_valid_o = 1'b0;
    assign o_h1_to_h0_smc_inv_addr_o  = 64'd0;
    assign o_h1_to_h0_smc_inv_all_o   = 1'b0;

    /* verilator lint_off UNUSEDSIGNAL */
    wire _unused_dual_fe_hook = &{1'b0,
      h0_chimera_inj_en_i, h0_chimera_inj_valid_i, h0_chimera_inj_count_i,
      h0_chimera_inj_pc_i, h0_chimera_inj_ctl_i, h0_chimera_inj_len_i, h0_chimera_inj_bits_i,
      h1_chimera_inj_en_i, h1_chimera_inj_valid_i, h1_chimera_inj_count_i,
      h1_chimera_inj_pc_i, h1_chimera_inj_ctl_i, h1_chimera_inj_len_i, h1_chimera_inj_bits_i,
      h0_core_inj_ready_w, h1_core_inj_ready_w};
    /* verilator lint_on UNUSEDSIGNAL */
  end

  mosaic_core #(
      .HART_ID  (SMT_HART0_PARAM),
      .RESET_PC (HART0_RESET_PC)
  ) u_h0 (
      .clk                  (clk),
      .rst                  (rst),
      .fab_dyn_i            (fab_dyn_i),
      .fab_sched_mode_i     (2'b00),
      .cache_en_i           (cache_en_i),
      .loc_llb_en_i         (1'b0),
      .loc_pf_en_i          (1'b0),
      .loc_pf_conf_thresh_i (2'b0),
      .loc_snoop_all_i      (h0_snoop_coll_c),
      .lane_quota_req_i     (h0_lane_req_eff_c),
      .lane_quota_val_i     (h0_lane_val_eff_c),
      .vec_coalesce_dis_i   (1'b0),
      .imem_req_valid       (h0_imem_req_valid_o),
      .imem_req             (h0_imem_req_s),
      .imem_req_ready       (h0_imem_req_ready_i),
      .imem_req_id          (h0_imem_req_id_o),
      .imem_req_epoch       (h0_imem_req_epoch_o),
      .imem_rsp_valid       (h0_imem_rsp_valid_i),
      .imem_rsp_ready       (h0_imem_rsp_ready_o),
      .imem_rsp             (h0_imem_rsp_s),
      .imem_rsp_id          (h0_imem_rsp_id_i),
      .imem_rsp_epoch       (h0_imem_rsp_epoch_i),
      .imem_rsp_len         (h0_imem_rsp_len_i),
      .dmem_req_valid       (h0_core_dmem_req_valid),
      .dmem_req_dirty_wb    (h0_core_dmem_dirty_wb),
      .dmem_req             (h0_dmem_req_s),
      .dmem_req_ready       (h0_core_dmem_req_ready),
      .dmem_rsp_valid       (h0_core_dmem_rsp_valid),
      .dmem_rsp_ready       (h0_core_dmem_rsp_ready),
      .dmem_rsp             (h0_dmem_rsp_s),
      .ext_write_valid      (h0_ext_wr_valid_c),
      .ext_write_addr       (h0_ext_wr_addr_c),
      .ext_write_bytes      (h0_ext_wr_bytes_c),
      .ext_write_line_i     (1'b1),
      .o_mem_res_valid      (o_h0_mem_res_valid_o),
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
      .ev_valid             (h0_ev_valid),
      .ev_trap              (o_h0_ev_trap_o),
      .ev_seq               (),
      .ev_pc                (o_h0_ev_pc_o),
      .ev_len               (),
      .ev_insn              (),
      .ev_id                (),
      .ev_reg_we            (o_h0_ev_reg_we_o),
      .ev_rd                (o_h0_ev_rd_o),
      .ev_value             (o_h0_ev_value_o),
      .ev_store             (o_h0_ev_store_o),
      .ev_store_addr        (o_h0_ev_store_addr_o),
      .ev_store_data        (o_h0_ev_store_data_o),
      .ev_store_size        (),
      .ev_csr_we            (),
      .ev_csr_addr          (),
      .ev_csr_value         (),
      .ev_trap_cause        (o_h0_ev_trap_cause_o),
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
      .o_commit_ctr         (o_h0_commit_ctr_o),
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
      .o_rob_occupied       (o_h0_rob_occupied_o),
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
      .o_vec_macro_ctr      (h0_vec_macro_ctr),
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
      .o_lane_quota         (o_h0_lane_quota_o),
      .o_lane_req_quota     (),
      .o_lane_gen           (),
      .o_lane_busy          (),
      .o_lane_stop_admit    (),
      .o_lane_macro_live    (h0_lane_macro_live),
      .o_lane_publish_ctr   (),
      .o_lane_ack_req_ctr   (),
      .o_lane_ack_ctr       (),
      .o_lane_req_mid_macro_ctr(),
      .o_lane_pub_mid_macro_ctr(o_h0_pub_mid_macro_ctr_o),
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
      .o_trap_valid         (h0_trap_valid),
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
      .o_wfi_halt           (h0_wfi_halt),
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
      .o_unconv_l0_hit_cnt      (o_h0_unconv_l0_hit_cnt_o),
      .o_unconv_l0_inv_cnt      (o_h0_unconv_l0_inv_cnt_o),
      .o_unconv_shadow_pf_cnt   (),
      .o_unconv_vrep_comp_cnt   (),
      .o_unconv_bctrl_mode      (),
      .ext_admit_hold_i         (h0_admit_hold),
      .ext_borrow_wb_valid_i    (1'b0),
      .ext_borrow_wb_ev_i       ('0),
      .ext_borrow_wb_ready_o    (),
      .o_inflight_busy          (h0_inflight_busy),
      .o_arch_pc                (o_h0_arch_pc_o),
      .o_arch_asid              (o_h0_arch_asid_o),
      .o_coh_wr_valid           (h0_coh_wr_valid),
      .o_coh_wr_addr            (h0_coh_wr_addr),
      .o_coh_wr_bytes           (h0_coh_wr_bytes),
      .o_coh_wr_all             (h0_coh_wr_all),
      .o_coh_snoop_busy         (h0_coh_snoop_busy),
      .fe_policy_ovr_en_i       (1'b0),
      .fe_policy_i              (32'h0001_FFFF),
      .o_fe_policy_eff_o        (),
      .o_fe_fus_ext_ctr         (),
      .o_fe_lb_multibr_hit_ctr  (),
      .chimera_inj_en_i         (h0_inj_en_eff_c),
      .chimera_inj_valid_i      (h0_inj_valid_eff_c),
      .chimera_inj_count_i      (h0_inj_count_eff_c),
      .chimera_inj_pc_i         (h0_inj_pc_eff_c),
      .chimera_inj_ctl_i        (h0_inj_ctl_eff_c),
      .chimera_inj_len_i        (h0_inj_len_eff_c),
      .chimera_inj_bits_i       (h0_inj_bits_eff_c),
      .chimera_inj_ready_o      (h0_core_inj_ready_w),
      .chimera_ztso_en_i        (h0_chimera_ztso_en_i)
  );

  mosaic_core #(
      .HART_ID  (SMT_HART1_PARAM),
      .RESET_PC (HART1_RESET_PC)
  ) u_h1 (
      .clk                  (clk),
      .rst                  (rst),
      .fab_dyn_i            (fab_dyn_i),
      .fab_sched_mode_i     (2'b00),
      .cache_en_i           (cache_en_i),
      .loc_llb_en_i         (1'b0),
      .loc_pf_en_i          (1'b0),
      .loc_pf_conf_thresh_i (2'b0),
      .loc_snoop_all_i      (h1_snoop_coll_c),
      .lane_quota_req_i     (pers_lane_quota_h1 != 5'd0),
      .lane_quota_val_i     (pers_lane_quota_h1),
      .vec_coalesce_dis_i   (1'b0),
      .imem_req_valid       (h1_imem_req_valid_o),
      .imem_req             (h1_imem_req_s),
      .imem_req_ready       (h1_imem_req_ready_i),
      .imem_req_id          (h1_imem_req_id_o),
      .imem_req_epoch       (h1_imem_req_epoch_o),
      .imem_rsp_valid       (h1_imem_rsp_valid_i),
      .imem_rsp_ready       (h1_imem_rsp_ready_o),
      .imem_rsp             (h1_imem_rsp_s),
      .imem_rsp_id          (h1_imem_rsp_id_i),
      .imem_rsp_epoch       (h1_imem_rsp_epoch_i),
      .imem_rsp_len         (h1_imem_rsp_len_i),
      .dmem_req_valid       (h1_core_dmem_req_valid),
      .dmem_req_dirty_wb    (h1_core_dmem_dirty_wb),
      .dmem_req             (h1_dmem_req_s),
      .dmem_req_ready       (h1_core_dmem_req_ready),
      .dmem_rsp_valid       (h1_core_dmem_rsp_valid),
      .dmem_rsp_ready       (h1_core_dmem_rsp_ready),
      .dmem_rsp             (h1_dmem_rsp_s),
      .ext_write_valid      (h1_ext_wr_valid_c),
      .ext_write_addr       (h1_ext_wr_addr_c),
      .ext_write_bytes      (h1_ext_wr_bytes_c),
      .ext_write_line_i     (1'b1),
      .o_mem_res_valid      (o_h1_mem_res_valid_o),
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
      .ev_valid             (h1_ev_valid),
      .ev_trap              (o_h1_ev_trap_o),
      .ev_seq               (),
      .ev_pc                (o_h1_ev_pc_o),
      .ev_len               (),
      .ev_insn              (),
      .ev_id                (),
      .ev_reg_we            (o_h1_ev_reg_we_o),
      .ev_rd                (o_h1_ev_rd_o),
      .ev_value             (o_h1_ev_value_o),
      .ev_store             (o_h1_ev_store_o),
      .ev_store_addr        (o_h1_ev_store_addr_o),
      .ev_store_data        (o_h1_ev_store_data_o),
      .ev_store_size        (),
      .ev_csr_we            (),
      .ev_csr_addr          (),
      .ev_csr_value         (),
      .ev_trap_cause        (o_h1_ev_trap_cause_o),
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
      .o_commit_ctr         (o_h1_commit_ctr_o),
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
      .o_rob_occupied       (o_h1_rob_occupied_o),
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
      .o_vec_macro_ctr      (h1_vec_macro_ctr),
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
      .o_lane_quota         (o_h1_lane_quota_o),
      .o_lane_req_quota     (),
      .o_lane_gen           (),
      .o_lane_busy          (),
      .o_lane_stop_admit    (),
      .o_lane_macro_live    (h1_lane_macro_live),
      .o_lane_publish_ctr   (),
      .o_lane_ack_req_ctr   (),
      .o_lane_ack_ctr       (),
      .o_lane_req_mid_macro_ctr(),
      .o_lane_pub_mid_macro_ctr(o_h1_pub_mid_macro_ctr_o),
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
      .o_trap_valid         (h1_trap_valid),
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
      .o_wfi_halt           (h1_wfi_halt),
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
      .o_unconv_l0_hit_cnt      (o_h1_unconv_l0_hit_cnt_o),
      .o_unconv_l0_inv_cnt      (o_h1_unconv_l0_inv_cnt_o),
      .o_unconv_shadow_pf_cnt   (),
      .o_unconv_vrep_comp_cnt   (),
      .o_unconv_bctrl_mode      (),
      .ext_admit_hold_i         (h1_admit_hold),
      .ext_borrow_wb_valid_i    (1'b0),
      .ext_borrow_wb_ev_i       ('0),
      .ext_borrow_wb_ready_o    (),
      .o_inflight_busy          (h1_inflight_busy),
      .o_arch_pc                (o_h1_arch_pc_o),
      .o_arch_asid              (o_h1_arch_asid_o),
      .o_coh_wr_valid           (h1_coh_wr_valid),
      .o_coh_wr_addr            (h1_coh_wr_addr),
      .o_coh_wr_bytes           (h1_coh_wr_bytes),
      .o_coh_wr_all             (h1_coh_wr_all),
      .o_coh_snoop_busy         (h1_coh_snoop_busy),
      .fe_policy_ovr_en_i       (1'b0),
      .fe_policy_i              (32'h0001_FFFF),
      .o_fe_policy_eff_o        (),
      .o_fe_fus_ext_ctr         (),
      .o_fe_lb_multibr_hit_ctr  (),
      .chimera_inj_en_i         (h1_inj_en_eff_c),
      .chimera_inj_valid_i      (h1_inj_valid_eff_c),
      .chimera_inj_count_i      (h1_inj_count_eff_c),
      .chimera_inj_pc_i         (h1_inj_pc_eff_c),
      .chimera_inj_ctl_i        (h1_inj_ctl_eff_c),
      .chimera_inj_len_i        (h1_inj_len_eff_c),
      .chimera_inj_bits_i       (h1_inj_bits_eff_c),
      .chimera_inj_ready_o      (h1_core_inj_ready_w),
      .chimera_ztso_en_i        (h1_chimera_ztso_en_i)
  );
  /* verilator lint_on PINCONNECTEMPTY */

endmodule : mosaic_smt_core

`default_nettype wire
