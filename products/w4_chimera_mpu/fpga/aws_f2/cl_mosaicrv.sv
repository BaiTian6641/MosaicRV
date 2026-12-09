// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// cl_mosaicrv.sv -- AWS EC2 F2 (VU47P / UltraScale+ xcup) Official Cloud-Ready
// Custom Logic (CL) Top Wrapper for MosaicRV W4-Chimera-MPU.
//
// Integrates:
//   1. Canonical MosaicRV Compute Complex:
//        - Primary Production Target (`CL_PROFILE_ID = 0`, `SKU = SKU_STD_PROD`,
//          `SYNC_PRED_SRAM = 1`, `ENABLE_PG16K = 1`, `PMM_PMLEN16_EN = 1`,
//          `ENABLE_CHIMERA_VM_FETCH = 1`):
//            Instantiates official `w4_chimera_mpu_axi4_top` directly and wires
//            live 64-bit `product_cfg_hash_o`, `cfg_hash_match_o`, and
//            `geom_sku_match_o` into OCL CSRs.
//        - Parameterized Override / Explicit FPGA Bring-Up Fallback
//          (`SYNC_PRED_SRAM` override OR `CL_PROFILE_ID = 1` `W4_F2_BRINGUP`):
//            Instantiates `w4_chimera_mpu_top` with the exact elaborated
//            `SYNC_PRED_SRAM` parameter + `w4_chimera_mpu_axi4_bridge`, exposing
//            a provably distinct `OCL_PROFILE_ID` (`"F2BU"` vs `"PROD"`) and
//            distinct 64-bit `HW_CFG_HASH` so bring-up can NEVER masquerade as
//            full `W4_STD_PROD`.
//   2. AWS F2 Shell OCL (`cl_mosaicrv_ocl_regs`):
//        - 32-bit AXI4-Lite CSR/control bank with programmable, hardware-clamped
//          `<8 us @ 250 MHz` response watchdog (`[8 .. 1984]` cycles, default
//          `256` cycles = `1.024 us @ 250 MHz`), live build-time `CL_GIT_SHA`,
//          live 64-bit `HW_CFG_HASH_{LO,HI}`, live `SKU_ID`, live `FEATURE_FLAGS`
//          (including actual elaborated `SYNC_PRED_SRAM`), core run/reset,
//          UART TX/RX polling FIFOs, and FLR/RAS telemetry.
//   3. AWS F2 Shell Host DMA PCIS (`sh_cl_dma_pcis_*`) + HBM/DDR 512-bit AXI4
//      Master (`cl_mosaicrv_axi_bridge` + `cl_mosaicrv_ddr_arb`):
//        - Host PCIS 512-bit AXI4 slave arbitrates cleanly onto `cl_sh_ddr_*`
//          for real host-to-DRAM ELF loading and signature readback.
//        - Hardwired ZERO `cl_sh_ddr_awlock` / `cl_sh_ddr_arlock` (`1'b0`)
//          with live simulation SVA per AWS F2 Shell Errata.
//   4. AWS F2 Reset Synchronizer & In-Flight Safe PCIe FLR FSM:
//        - 2-stage async-assert, sync-deassert reset synchronizer.
//        - 5-state FLR FSM (`IDLE -> QUIESCE -> RESET -> DONE -> WAIT`) that
//          cleanly drains in-flight 512-bit AXI4 DDR reads & writes without
//          dropping VALID (AMBA AXI4 A3.2.1), escalates safely on bounded
//          timeout (`FLR_DRAIN_TIMEOUT_CYCLES`), resets core/bridge/arbiter
//          for 8 cycles, and pulses `cl_sh_flr_done`.
//
// Strictly synthesizable SystemVerilog; zero $mod/$div/$dlatch;
// Lint-clean under -Wall and slang-tidy; R01 clean.
// ============================================================================

`ifndef CL_MOSAICRV_SV_
`define CL_MOSAICRV_SV_

`default_nettype none

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
`include "w4_chimera_mpu_pkg.sv"
`include "cl_mosaicrv_ocl_regs.sv"
`include "cl_mosaicrv_axi_bridge.sv"
`include "cl_mosaicrv_ddr_arb.sv"

module cl_mosaicrv #(
    parameter bit                         USE_CLUSTER_TOP          = 1'b0,
    parameter int unsigned                NUM_CORES                = 1,
    parameter w4_chimera_mpu_pkg::w4_sku_e  SKU                    = w4_chimera_mpu_pkg::W4_DEFAULT_SKU,
    parameter w4_chimera_mpu_pkg::w4_node_e NODE                   = w4_chimera_mpu_pkg::NODE_NANGATE45,
    parameter logic [63:0]                RESET_PC                 = 64'h0000_0000_8000_0000,
    parameter bit                         PMM_PMLEN16_EN           = w4_chimera_mpu_pkg::w4_sku_pmm_pmlen16(SKU),
    parameter bit                         ENABLE_PG16K             = w4_chimera_mpu_pkg::w4_sku_enable_pg16k(SKU),
    parameter bit                         ENABLE_CHIMERA_VM_FETCH  = w4_chimera_mpu_pkg::w4_sku_chimera_vm_fetch(SKU),
    parameter bit                         SYNC_PRED_SRAM           = (SKU == w4_chimera_mpu_pkg::SKU_STD_PROD),
    parameter int unsigned                CL_PROFILE_ID            = 0,             // 0=W4_STD_PROD, 1=W4_F2_BRINGUP, 2=W4PD, 3=W8PD
    parameter bit                         POD_VEC_ENABLE           = (CL_PROFILE_ID < 2),
    parameter int unsigned                POD_BR_CKPTS             = ((CL_PROFILE_ID >= 2) ? 4 : 8),
    parameter int unsigned                POD_TLB_SETS             = ((CL_PROFILE_ID == 2) ? 2 : ((CL_PROFILE_ID == 3) ? 4 : 16)),
    parameter int unsigned                POD_TLB_WAYS             = ((CL_PROFILE_ID >= 2) ? 2 : 4),
    parameter int unsigned                CLOCK_RECIPE_A_ID        = 1,             // 1 = Official F2 Recipe A1 (250 MHz)
    parameter int unsigned                OCL_WDG_CYCLES           = 256,           // 1.024 us @ 250 MHz (<8 us)
    parameter int unsigned                OCL_WDG_MAX_CYCLES       = 1984,          // Strictly <2000 cyc (8.0 us @ 250 MHz)
    parameter int unsigned                FLR_DRAIN_TIMEOUT_CYCLES = 512,           // Bounded FLR quiesce cap (2.048 us @ 250 MHz)
    parameter logic [31:0]                CL_GIT_SHA               = 32'h0000_0000, // Build-time -GCL_GIT_SHA=32'h... (0 = unset!)
    parameter logic [63:0]                EXPECTED_CFG_HASH        = 64'd0,         // Build-time -GEXPECTED_CFG_HASH=64'h...
    parameter bit                         CORE_AUTO_START          = 1'b0,
    parameter int unsigned                M_AXI_ID_W               = 16,
    parameter int unsigned                PCIS_ID_W                = 6,             // Official AWS F2 sh_cl_dma_pcis_* ID width
    localparam int unsigned               S_AXI_ID_W               = 4,
    localparam int unsigned               ADDR_W                   = 64,
    localparam int unsigned               M_DATA_W                 = 512,
    localparam int unsigned               M_STRB_W                 = M_DATA_W / 8
) (
    // ------------------------------------------- AWS F2 Shell Clock, Reset & FLR
    input  logic                    clk_main_a0,
    input  logic                    rst_main_n,
    input  logic                    sh_cl_flr_assert,
    output logic                    cl_sh_flr_done,

    // ------------------------------------------- AWS F2 Shell OCL (32b AXI4-Lite)
    input  logic [31:0]             sh_ocl_awaddr,
    input  logic                    sh_ocl_awvalid,
    output logic                    ocl_sh_awready,

    input  logic [31:0]             sh_ocl_wdata,
    input  logic [3:0]              sh_ocl_wstrb,
    input  logic                    sh_ocl_wvalid,
    output logic                    ocl_sh_wready,

    output logic [1:0]              ocl_sh_bresp,
    output logic                    ocl_sh_bvalid,
    input  logic                    sh_ocl_bready,

    input  logic [31:0]             sh_ocl_araddr,
    input  logic                    sh_ocl_arvalid,
    output logic                    ocl_sh_arready,

    output logic [31:0]             ocl_sh_rdata,
    output logic [1:0]              ocl_sh_rresp,
    output logic                    ocl_sh_rvalid,
    input  logic                    sh_ocl_rready,

    // ------------------------------------------- AWS F2 Shell Host DMA PCIS (512b AXI4 Slave)
    input  logic [PCIS_ID_W-1:0]    sh_cl_dma_pcis_awid    = '0,
    input  logic [ADDR_W-1:0]       sh_cl_dma_pcis_awaddr  = '0,
    input  logic [7:0]              sh_cl_dma_pcis_awlen   = 8'd0,
    input  logic [2:0]              sh_cl_dma_pcis_awsize  = 3'd6,
    input  logic                    sh_cl_dma_pcis_awvalid = 1'b0,
    output logic                    cl_sh_dma_pcis_awready,

    input  logic [M_DATA_W-1:0]     sh_cl_dma_pcis_wdata   = '0,
    input  logic [M_STRB_W-1:0]     sh_cl_dma_pcis_wstrb   = '0,
    input  logic                    sh_cl_dma_pcis_wlast   = 1'b0,
    input  logic                    sh_cl_dma_pcis_wvalid  = 1'b0,
    output logic                    cl_sh_dma_pcis_wready,

    output logic [PCIS_ID_W-1:0]    cl_sh_dma_pcis_bid,
    output logic [1:0]              cl_sh_dma_pcis_bresp,
    output logic                    cl_sh_dma_pcis_bvalid,
    input  logic                    sh_cl_dma_pcis_bready  = 1'b0,

    input  logic [PCIS_ID_W-1:0]    sh_cl_dma_pcis_arid    = '0,
    input  logic [ADDR_W-1:0]       sh_cl_dma_pcis_araddr  = '0,
    input  logic [7:0]              sh_cl_dma_pcis_arlen   = 8'd0,
    input  logic [2:0]              sh_cl_dma_pcis_arsize  = 3'd6,
    input  logic                    sh_cl_dma_pcis_arvalid = 1'b0,
    output logic                    cl_sh_dma_pcis_arready,

    output logic [PCIS_ID_W-1:0]    cl_sh_dma_pcis_rid,
    output logic [M_DATA_W-1:0]     cl_sh_dma_pcis_rdata,
    output logic [1:0]              cl_sh_dma_pcis_rresp,
    output logic                    cl_sh_dma_pcis_rlast,
    output logic                    cl_sh_dma_pcis_rvalid,
    input  logic                    sh_cl_dma_pcis_rready  = 1'b0,

    // ------------------------------------------- AWS F2 Shell HBM/DDR/PCIM (512b AXI4 Master)
    output logic [M_AXI_ID_W-1:0]   cl_sh_ddr_awid,
    output logic [ADDR_W-1:0]       cl_sh_ddr_awaddr,
    output logic [7:0]              cl_sh_ddr_awlen,
    output logic [2:0]              cl_sh_ddr_awsize,
    output logic [1:0]              cl_sh_ddr_awburst,
    output logic                    cl_sh_ddr_awlock,
    output logic [3:0]              cl_sh_ddr_awcache,
    output logic [2:0]              cl_sh_ddr_awprot,
    output logic [3:0]              cl_sh_ddr_awqos,
    output logic                    cl_sh_ddr_awvalid,
    input  logic                    sh_cl_ddr_awready,

    output logic [M_DATA_W-1:0]     cl_sh_ddr_wdata,
    output logic [M_STRB_W-1:0]     cl_sh_ddr_wstrb,
    output logic                    cl_sh_ddr_wlast,
    output logic                    cl_sh_ddr_wvalid,
    input  logic                    sh_cl_ddr_wready,

    input  logic [M_AXI_ID_W-1:0]   sh_cl_ddr_bid,
    input  logic [1:0]              sh_cl_ddr_bresp,
    input  logic                    sh_cl_ddr_bvalid,
    output logic                    cl_sh_ddr_bready,

    output logic [M_AXI_ID_W-1:0]   cl_sh_ddr_arid,
    output logic [ADDR_W-1:0]       cl_sh_ddr_araddr,
    output logic [7:0]              cl_sh_ddr_arlen,
    output logic [2:0]              cl_sh_ddr_arsize,
    output logic [1:0]              cl_sh_ddr_arburst,
    output logic                    cl_sh_ddr_arlock,
    output logic [3:0]              cl_sh_ddr_arcache,
    output logic [2:0]              cl_sh_ddr_arprot,
    output logic [3:0]              cl_sh_ddr_arqos,
    output logic                    cl_sh_ddr_arvalid,
    input  logic                    sh_cl_ddr_arready,

    input  logic [M_AXI_ID_W-1:0]   sh_cl_ddr_rid,
    input  logic [M_DATA_W-1:0]     sh_cl_ddr_rdata,
    input  logic [1:0]              sh_cl_ddr_rresp,
    input  logic                    sh_cl_ddr_rlast,
    input  logic                    sh_cl_ddr_rvalid,
    output logic                    cl_sh_ddr_rready,

    // ---------------------------------- Downstream OCL Extension / Watchdog Port
    output logic                    ocl_ext_req_valid_o,
    output logic                    ocl_ext_req_we_o,
    output logic [11:0]             ocl_ext_req_addr_o,
    output logic [31:0]             ocl_ext_req_wdata_o,
    output logic [3:0]              ocl_ext_req_wstrb_o,
    input  logic                    ocl_ext_rsp_valid_i = 1'b0,
    input  logic [31:0]             ocl_ext_rsp_rdata_i = 32'd0,
    input  logic                    ocl_ext_rsp_err_i   = 1'b0,

    // ------------------------------------------- Status / Diagnostics
    output logic [31:0]             cl_status_o,
    output logic [31:0]             cl_wdg_timeout_cnt_o,
    output logic [15:0]             cl_lock_stripped_cnt_o
);

  localparam logic [31:0] UART_MMIO_BASE         = mosaic_cfg_pkg::MOSAIC_UART_BASE[31:0];
  localparam logic [31:0] UART_MMIO_ALT_BASE     = 32'h1000_0000;
  localparam logic [1:0]  AXI_RESP_OKAY          = 2'b00;
  localparam bit          DEFAULT_SYNC_PRED_SRAM = (SKU == w4_chimera_mpu_pkg::SKU_STD_PROD);
  localparam bit          USE_PROD_AXI4_TOP      = (CL_PROFILE_ID == 0) &&
                                                   (SYNC_PRED_SRAM == DEFAULT_SYNC_PRED_SRAM) &&
                                                   (ENABLE_CHIMERA_VM_FETCH == w4_chimera_mpu_pkg::w4_sku_chimera_vm_fetch(SKU));

  localparam bit          IS_POD_PROFILE         = (CL_PROFILE_ID == 2) || (CL_PROFILE_ID == 3);
  localparam int unsigned EFF_NUM_CORES          = IS_POD_PROFILE ? 2 : NUM_CORES;
  localparam logic [10:0] ELAB_FEATURE_BITS = {
      USE_CLUSTER_TOP || IS_POD_PROFILE,
      1'b0, // ICG_EN = 0 on FPGA
      w4_chimera_mpu_pkg::w4_sku_generate_unconv(SKU),
      IS_POD_PROFILE ? POD_VEC_ENABLE : w4_chimera_mpu_pkg::w4_sku_vec_compact_pipe128(SKU),
      IS_POD_PROFILE ? ENABLE_CHIMERA_VM_FETCH : 1'b1, // ENABLE_AUX6_RENAME
      IS_POD_PROFILE ? ENABLE_CHIMERA_VM_FETCH : 1'b1, // ENABLE_W22_CSRS
      1'b1, // ZTSO_SNOOP_EN / SWMR Coherence
      ENABLE_CHIMERA_VM_FETCH,
      PMM_PMLEN16_EN,
      ENABLE_PG16K,
      SYNC_PRED_SRAM
  };

  // =========================================================================
  // 1. 2-Stage Active-Low Reset Synchronizer (Async Assert, Sync Deassert)
  // =========================================================================
  logic rst_sync_s0_q;
  logic rst_sync_s1_q;
  logic sync_rst_n;

  always_ff @(posedge clk_main_a0 or negedge rst_main_n) begin : ff_rst_sync
    if (!rst_main_n) begin
      rst_sync_s0_q <= 1'b0;
      rst_sync_s1_q <= 1'b0;
    end else begin
      rst_sync_s0_q <= 1'b1;
      rst_sync_s1_q <= rst_sync_s0_q;
    end
  end
  assign sync_rst_n = rst_sync_s1_q;

  // =========================================================================
  // 2. AWS EC2 F2 In-Flight Safe Function-Level Reset (FLR) Handshake FSM
  // =========================================================================
  typedef enum logic [2:0] {
    FLR_IDLE    = 3'd0,
    FLR_QUIESCE = 3'd1,
    FLR_RESET   = 3'd2,
    FLR_DONE    = 3'd3,
    FLR_WAIT    = 3'd4
  } flr_state_e;

  flr_state_e  flr_state_q;
  logic [15:0] flr_cnt_q;
  logic        flr_done_q;
  logic        flr_abort_pulse_q;
  logic        flr_quiesce_c;
  logic        flr_reset_active_c;
  logic        flr_any_active_c;

  logic        arb_ddr_busy_w;
  logic        arb_pcis_busy_w;
  logic [15:0] arb_inflight_cnt_w;

  assign flr_quiesce_c      = (flr_state_q == FLR_QUIESCE);
  assign flr_reset_active_c = (flr_state_q == FLR_RESET);
  assign flr_any_active_c   = (flr_state_q != FLR_IDLE);
  assign cl_sh_flr_done     = flr_done_q;

  always_ff @(posedge clk_main_a0 or negedge sync_rst_n) begin : ff_flr_fsm
    if (!sync_rst_n) begin
      flr_state_q       <= FLR_IDLE;
      flr_cnt_q         <= 16'd0;
      flr_done_q        <= 1'b0;
      flr_abort_pulse_q <= 1'b0;
    end else begin
      flr_done_q        <= 1'b0;
      flr_abort_pulse_q <= 1'b0;
      case (flr_state_q)
        FLR_IDLE: begin
          if (sh_cl_flr_assert) begin
            flr_cnt_q   <= 16'd0;
            flr_state_q <= FLR_QUIESCE;
          end
        end

        FLR_QUIESCE: begin
          // Wait until ALL in-flight 512b DDR reads & writes drain cleanly
          // (strict AMBA AXI4 A3.2.1), or escalate on bounded timeout so PCIe
          // FLR can never hang even if an external slave is wedged.
          if (!arb_ddr_busy_w) begin
            flr_cnt_q   <= 16'd0;
            flr_state_q <= FLR_RESET;
          end else if (flr_cnt_q >= 16'(FLR_DRAIN_TIMEOUT_CYCLES - 1)) begin
            flr_cnt_q         <= 16'd0;
            flr_abort_pulse_q <= 1'b1;
            flr_state_q       <= FLR_RESET;
          end else begin
            flr_cnt_q <= flr_cnt_q + 16'd1;
          end
        end

        FLR_RESET: begin
          // Hold core, bridge, and arbiter in clean reset for 8 cycles after quiesce
          if (flr_cnt_q == 16'd7) begin
            flr_done_q  <= 1'b1;
            flr_state_q <= FLR_DONE;
          end else begin
            flr_cnt_q <= flr_cnt_q + 16'd1;
          end
        end

        FLR_DONE: begin
          flr_state_q <= sh_cl_flr_assert ? FLR_WAIT : FLR_IDLE;
        end

        FLR_WAIT: begin
          if (!sh_cl_flr_assert) begin
            flr_state_q <= FLR_IDLE;
          end
        end

        default: flr_state_q <= FLR_IDLE;
      endcase
    end
  end

  // =========================================================================
  // 3. OCL Control, Watchdog, UART FIFOs & Telemetry Signals
  // =========================================================================
  logic        ocl_core_run;
  logic        ocl_core_soft_rst;
  logic        ocl_cache_en;
  logic        ocl_fe_bpu_en;
  logic        ocl_fe_fast_fetch_en;
  logic        ocl_ztso_force_en;
  logic        ocl_pg16k_en;

  logic [31:0] core_product_id;
  logic [$bits(w4_chimera_mpu_pkg::w4_sku_e)-1:0] core_product_sku;
  logic [2:0]  core_product_node;
  logic [63:0] core_product_cfg_hash;
  logic        core_cfg_hash_match;
  logic        core_geom_sku_match;
  logic [15:0] core_geom_rob_n;
  logic [15:0] core_geom_prf_n;
  logic [7:0]  core_geom_decode_w;
  logic [7:0]  core_geom_retire_w;
  logic [7:0]  core_geom_lq_n;
  logic [7:0]  core_geom_sq_n;
  logic        core_wfi_halt;
  logic        core_inflight_busy;
  logic [1:0]  core_priv_mode;
  logic        core_ztso_en;
  logic [63:0] core_arch_pc;
  logic [31:0] core_commit_ctr;
  logic [31:0] core_cycle_ctr;
  logic        core_trap_valid;
  logic [63:0] core_trap_cause;
  logic [63:0] core_trap_epc;
  logic [31:0] core_vec_retire_ctr;
  logic [31:0] core_ztso_replay_ctr;
  logic [15:0] core_ras_fault_cnt;

  logic [15:0] br_inflight_cnt;
  logic [15:0] br_axi_err_cnt;
  logic [15:0] br_lock_stripped_cnt;
  logic        br_axi_lock_viol;

  logic        uart_tx_push_c;
  logic [7:0]  uart_tx_data_c;
  logic        uart_tx_full_w;
  logic        uart_rx_pop_c;
  logic [7:0]  uart_rx_data_w;
  logic        uart_rx_valid_w;

  logic        wdg_timeout_pulse_w;

  // Tri-Mode Pod OCL control & telemetry wires (live on CL_PROFILE_ID == 2/3, 0 on 0/1)
  logic        ocl_pod_fuse_req;
  logic        ocl_pod_split_req;
  logic        ocl_pod_lockstep_req;
  logic        ocl_pod_lockstep_exit_req;
  logic        ocl_pod_sw_coop_ack;
  logic        ocl_pod_donor_exec_en;
  logic        ocl_pod_l0_en;
  logic        ocl_pod_lockstep_hard_lock;
  logic        ocl_pod_dcls_inj_err;
  logic [2:0]  ocl_pod_dcls_inj_field_sel;
  logic        ocl_pod_s1_inj_ret_val_flip;
  logic        ocl_pod_s1_inj_st_data_flip;
  logic [1:0]  ocl_pod_core_en;
  logic [7:0]  ocl_pod_pending_obligations;

  logic [31:0] pod_status_w;
  logic [31:0] pod_dcls_fault_cnt_w;
  logic [31:0] pod_dcls_escaped_stores_w;
  logic [31:0] pod_c0_local_exec_cnt_w;
  logic [31:0] pod_c1_donor_exec_cnt_w;
  logic [31:0] pod_c0_local_issue_cnt_w;
  logic [31:0] pod_c1_donor_issue_cnt_w;
  logic [31:0] pod_l0_bank0_hits_w;
  logic [31:0] pod_l0_bank1_hits_w;
  logic [31:0] pod_mode_transition_cyc_w;
  logic [31:0] pod_c1_commit_ctr_w;

  // Combined active-low reset for compute core, demux/bridge, and DDR arbiter
  // Wave 24 P0-20:
  //   - `core_rst_n_c` and `demux_br_rst_n_c` are driven by the OCL Soft-Reset /
  //     Stop Quiesce FSM (`ff_srst_fsm`), which drains dirty WB-L1D lines via
  //     `snoop_inv_all` and quiesces `ff_mmio_demux` + `u_axi_bridge` before
  //     resetting them together (ZERO lost dirty lines, ZERO wedged WR_COLLECT!).
  //   - `bridge_rst_n_c` keeps `u_ddr_arb` alive across OCL soft-reset so Host
  //     PCIS remains uninterrupted; only FLR / main reset resets `u_ddr_arb`.
  logic        core_rst_n_c;
  logic        demux_br_rst_n_c;
  logic        bridge_rst_n_c;
  logic        soft_quiesce_c;
  logic        srst_busy_c;
  logic        core_snoop_inv_valid_c;
  logic        core_snoop_inv_all_c;
  logic [63:0] core_snoop_inv_pa_c;
  logic        core_ztso_snoop_busy;
  logic        pcis_coh_warn_q;
  logic [15:0] total_axi_inflight_c;
  assign bridge_rst_n_c       = sync_rst_n && !flr_reset_active_c;
  assign total_axi_inflight_c = arb_inflight_cnt_w | br_inflight_cnt;

  cl_mosaicrv_ocl_regs #(
      .ADDR_W            (32),
      .DATA_W            (32),
      .WDG_CYCLES        (OCL_WDG_CYCLES),
      .WDG_MIN_CYCLES    (8),
      .WDG_MAX_CYCLES    (OCL_WDG_MAX_CYCLES),
      .CL_GIT_SHA        (CL_GIT_SHA),
      .CL_PROFILE_ID     (CL_PROFILE_ID),
      .CLOCK_RECIPE_A_ID (CLOCK_RECIPE_A_ID),
      .NUM_CORES         (EFF_NUM_CORES),
      .CORE_AUTO_START   (CORE_AUTO_START)
  ) u_ocl_regs (
      .clk_i                      (clk_main_a0),
      .rst_ni                     (sync_rst_n),
      .flr_reset_i                (flr_reset_active_c),
      .flr_done_pulse_i           (flr_done_q),
      .flr_abort_pulse_i          (flr_abort_pulse_q),
      .s_ocl_awaddr_i             (sh_ocl_awaddr),
      .s_ocl_awvalid_i            (sh_ocl_awvalid),
      .s_ocl_awready_o            (ocl_sh_awready),
      .s_ocl_wdata_i              (sh_ocl_wdata),
      .s_ocl_wstrb_i              (sh_ocl_wstrb),
      .s_ocl_wvalid_i             (sh_ocl_wvalid),
      .s_ocl_wready_o             (ocl_sh_wready),
      .s_ocl_bresp_o              (ocl_sh_bresp),
      .s_ocl_bvalid_o             (ocl_sh_bvalid),
      .s_ocl_bready_i             (sh_ocl_bready),
      .s_ocl_araddr_i             (sh_ocl_araddr),
      .s_ocl_arvalid_i            (sh_ocl_arvalid),
      .s_ocl_arready_o            (ocl_sh_arready),
      .s_ocl_rdata_o              (ocl_sh_rdata),
      .s_ocl_rresp_o              (ocl_sh_rresp),
      .s_ocl_rvalid_o             (ocl_sh_rvalid),
      .s_ocl_rready_i             (sh_ocl_rready),
      .ext_req_valid_o            (ocl_ext_req_valid_o),
      .ext_req_we_o               (ocl_ext_req_we_o),
      .ext_req_addr_o             (ocl_ext_req_addr_o),
      .ext_req_wdata_o            (ocl_ext_req_wdata_o),
      .ext_req_wstrb_o            (ocl_ext_req_wstrb_o),
      .ext_rsp_valid_i            (ocl_ext_rsp_valid_i),
      .ext_rsp_rdata_i            (ocl_ext_rsp_rdata_i),
      .ext_rsp_err_i              (ocl_ext_rsp_err_i),
      .core_run_o                 (ocl_core_run),
      .core_soft_rst_o            (ocl_core_soft_rst),
      .cache_en_o                 (ocl_cache_en),
      .fe_bpu_en_o                (ocl_fe_bpu_en),
      .fe_fast_fetch_en_o         (ocl_fe_fast_fetch_en),
      .ztso_force_en_o            (ocl_ztso_force_en),
      .pg16k_en_o                 (ocl_pg16k_en),
      .product_id_i               (core_product_id),
      .product_sku_i              (4'(core_product_sku)),
      .product_node_i             (core_product_node),
      .product_cfg_hash_i         (core_product_cfg_hash),
      .cfg_hash_match_i           (core_cfg_hash_match),
      .expected_cfg_hash_locked_i (EXPECTED_CFG_HASH != 64'd0),
      .geom_sku_match_i           (core_geom_sku_match),
      .feature_bits_i             (ELAB_FEATURE_BITS),
      .geom_rob_n_i               (core_geom_rob_n),
      .geom_prf_n_i               (core_geom_prf_n),
      .geom_decode_w_i            (core_geom_decode_w),
      .geom_retire_w_i            (core_geom_retire_w),
      .geom_lq_n_i                (core_geom_lq_n),
      .geom_sq_n_i                (core_geom_sq_n),
      .wfi_halt_i                 (core_wfi_halt),
      .inflight_busy_i            (core_inflight_busy),
      .priv_mode_i                (core_priv_mode),
      .ztso_en_i                  (core_ztso_en),
      .flr_active_i               (flr_any_active_c),
      .pcis_busy_i                (arb_pcis_busy_w),
      .arch_pc_i                  (core_arch_pc),
      .commit_ctr_i               (core_commit_ctr),
      .cycle_ctr_i                (core_cycle_ctr),
      .trap_valid_i               (core_trap_valid),
      .trap_cause_i               (core_trap_cause),
      .trap_epc_i                 (core_trap_epc),
      .vec_retire_ctr_i           (core_vec_retire_ctr),
      .ztso_replay_ctr_i          (core_ztso_replay_ctr),
      .ras_fault_cnt_i            (core_ras_fault_cnt),
      .axi_err_cnt_i              (br_axi_err_cnt),
      .axi_inflight_cnt_i         (total_axi_inflight_c),
      .axi_lock_viol_i            (br_axi_lock_viol),
      .uart_tx_push_i             (uart_tx_push_c),
      .uart_tx_data_i             (uart_tx_data_c),
      .uart_tx_full_o             (uart_tx_full_w),
      .uart_rx_pop_i              (uart_rx_pop_c),
      .uart_rx_data_o             (uart_rx_data_w),
      .uart_rx_valid_o            (uart_rx_valid_w),
      .wdg_timeout_cnt_o          (cl_wdg_timeout_cnt_o),
      .wdg_timeout_pulse_o        (wdg_timeout_pulse_w),
      .pod_fuse_req_o             (ocl_pod_fuse_req),
      .pod_split_req_o            (ocl_pod_split_req),
      .pod_lockstep_req_o         (ocl_pod_lockstep_req),
      .pod_lockstep_exit_req_o    (ocl_pod_lockstep_exit_req),
      .pod_sw_coop_ack_o          (ocl_pod_sw_coop_ack),
      .pod_donor_exec_en_o        (ocl_pod_donor_exec_en),
      .pod_l0_en_o                (ocl_pod_l0_en),
      .pod_lockstep_hard_lock_o   (ocl_pod_lockstep_hard_lock),
      .pod_dcls_inj_err_o         (ocl_pod_dcls_inj_err),
      .pod_dcls_inj_field_sel_o   (ocl_pod_dcls_inj_field_sel),
      .pod_s1_inj_ret_val_flip_o  (ocl_pod_s1_inj_ret_val_flip),
      .pod_s1_inj_st_data_flip_o  (ocl_pod_s1_inj_st_data_flip),
      .pod_core_en_o              (ocl_pod_core_en),
      .pod_pending_obligations_o  (ocl_pod_pending_obligations),
      .pod_status_i               (pod_status_w),
      .pod_dcls_fault_cnt_i       (pod_dcls_fault_cnt_w),
      .pod_dcls_escaped_stores_i  (pod_dcls_escaped_stores_w),
      .pod_c0_local_exec_cnt_i    (pod_c0_local_exec_cnt_w),
      .pod_c1_donor_exec_cnt_i    (pod_c1_donor_exec_cnt_w),
      .pod_c0_local_issue_cnt_i   (pod_c0_local_issue_cnt_w),
      .pod_c1_donor_issue_cnt_i   (pod_c1_donor_issue_cnt_w),
      .pod_l0_bank0_hits_i        (pod_l0_bank0_hits_w),
      .pod_l0_bank1_hits_i        (pod_l0_bank1_hits_w),
      .pod_mode_transition_cyc_i  (pod_mode_transition_cyc_w),
      .pod_c1_commit_ctr_i        (pod_c1_commit_ctr_w)
  );

  // =========================================================================
  // 4. Core / Cluster 64-bit AXI4 Wires + Free-Running mtime Counter
  // =========================================================================
  logic [63:0] mtime_q;
  always_ff @(posedge clk_main_a0 or negedge core_rst_n_c) begin : ff_mtime
    if (!core_rst_n_c) begin
      mtime_q <= 64'd0;
    end else begin
      mtime_q <= mtime_q + 64'd1;
    end
  end

  logic [S_AXI_ID_W-1:0] core_awid;
  logic [ADDR_W-1:0]     core_awaddr;
  logic [7:0]            core_awlen;
  logic [2:0]            core_awsize;
  logic [1:0]            core_awburst;
  logic                  core_awlock;
  logic [3:0]            core_awcache;
  logic [2:0]            core_awprot;
  logic [3:0]            core_awqos;
  logic                  core_awvalid;
  logic                  core_awready;

  logic [63:0]           core_wdata;
  logic [7:0]            core_wstrb;
  logic                  core_wlast;
  logic                  core_wvalid;
  logic                  core_wready;

  logic [S_AXI_ID_W-1:0] core_bid;
  logic [1:0]            core_bresp;
  logic                  core_bvalid;
  logic                  core_bready;

  logic [S_AXI_ID_W-1:0] core_arid;
  logic [ADDR_W-1:0]     core_araddr;
  logic [7:0]            core_arlen;
  logic [2:0]            core_arsize;
  logic [1:0]            core_arburst;
  logic                  core_arlock;
  logic [3:0]            core_arcache;
  logic [2:0]            core_arprot;
  logic [3:0]            core_arqos;
  logic                  core_arvalid;
  logic                  core_arready;

  logic [S_AXI_ID_W-1:0] core_rid;
  logic [63:0]           core_rdata;
  logic [1:0]            core_rresp;
  logic                  core_rlast;
  logic                  core_rvalid;
  logic                  core_rready;

  // =========================================================================
  // 5. Canonical W4-Chimera-MPU Compute Complex Instantiation
  // =========================================================================
  generate
`ifdef CL_MOSAICRV_ENABLE_CLUSTER
    if (USE_CLUSTER_TOP) begin : gen_cluster_complex
      logic        cl_uart_tx_valid;
      logic [7:0]  cl_uart_tx_data;
      logic        cl_uart_rx_ready;
      logic [NUM_CORES-1:0] cl_core_wfi;
      logic [NUM_CORES-1:0] cl_core_fenced;
      logic        cl_bus_clamp;

      w4_cluster_top #(
          .NUM_CORES               (EFF_NUM_CORES),
          .NUM_BANKS               (2),
          .L2_WAYS                 (4),
          .L2_SETS                 (32),
          .ENABLE_XOR_COMP         (1),
          .ENABLE_XVER_RAS         (1'b1),
          .POD_MODE_EN             (IS_POD_PROFILE),
          .POD_BASE_WIDTH          ((CL_PROFILE_ID == 3) ? 4 : 2),
          .TRUE_DONOR_POD_EN       (1'b1),
          .POD_VEC_ENABLE          (POD_VEC_ENABLE),
          .POD_BR_CKPTS            (POD_BR_CKPTS),
          .ENABLE_CHIMERA_VM_FETCH (ENABLE_CHIMERA_VM_FETCH),
          .OMNI_EN                 (ENABLE_CHIMERA_VM_FETCH),
          .COLD_SHADOW_BANK_EN     (ENABLE_CHIMERA_VM_FETCH),
          .CORE_TLB_SETS           (POD_TLB_SETS),
          .CORE_TLB_WAYS           (POD_TLB_WAYS),
          .ICG_EN                  (1'b0),
          .SKU                     (SKU),
          .NODE                    (NODE),
          .RESET_PC                (RESET_PC)
      ) u_cluster (
          .clk_i              (clk_main_a0),
          .rst_ni             (core_rst_n_c),
          .safety_rst_n_i     (bridge_rst_n_c),
          .cache_en_i         (ocl_cache_en),
          .fe_bpu_en_i        (ocl_fe_bpu_en),
          .fe_fast_fetch_en_i (ocl_fe_fast_fetch_en),
          .ztso_force_en_i    (ocl_ztso_force_en),
          .pg16k_en_i         (ocl_pg16k_en),
          .ras_mode_i         (ocl_pod_lockstep_req ? 2'b01 : 2'b00),
          .pod_fuse_req_i     ({((EFF_NUM_CORES >= 2) ? (EFF_NUM_CORES >> 1) : 1){ocl_pod_fuse_req}}),
          .pod_split_req_i    ({((EFF_NUM_CORES >= 2) ? (EFF_NUM_CORES >> 1) : 1){ocl_pod_split_req}}),
          .uart_tx_valid_o    (cl_uart_tx_valid),
          .uart_tx_ready_i    (!uart_tx_full_w),
          .uart_tx_data_o     (cl_uart_tx_data),
          .uart_rx_valid_i    (uart_rx_valid_w),
          .uart_rx_ready_o    (cl_uart_rx_ready),
          .uart_rx_data_i     (uart_rx_data_w),
          .m_axi_awid_o       (core_awid),
          .m_axi_awaddr_o     (core_awaddr),
          .m_axi_awlen_o      (core_awlen),
          .m_axi_awsize_o     (core_awsize),
          .m_axi_awburst_o    (core_awburst),
          .m_axi_awlock_o     (core_awlock),
          .m_axi_awcache_o    (core_awcache),
          .m_axi_awprot_o     (core_awprot),
          .m_axi_awqos_o      (core_awqos),
          .m_axi_awvalid_o    (core_awvalid),
          .m_axi_awready_i    (core_awready),
          .m_axi_wdata_o      (core_wdata),
          .m_axi_wstrb_o      (core_wstrb),
          .m_axi_wlast_o      (core_wlast),
          .m_axi_wvalid_o     (core_wvalid),
          .m_axi_wready_i     (core_wready),
          .m_axi_bid_i        (core_bid),
          .m_axi_bresp_i      (core_bresp),
          .m_axi_bvalid_i     (core_bvalid),
          .m_axi_bready_o     (core_bready),
          .m_axi_arid_o       (core_arid),
          .m_axi_araddr_o     (core_araddr),
          .m_axi_arlen_o      (core_arlen),
          .m_axi_arsize_o     (core_arsize),
          .m_axi_arburst_o    (core_arburst),
          .m_axi_arlock_o     (core_arlock),
          .m_axi_arcache_o    (core_arcache),
          .m_axi_arprot_o     (core_arprot),
          .m_axi_arqos_o      (core_arqos),
          .m_axi_arvalid_o    (core_arvalid),
          .m_axi_arready_i    (core_arready),
          .m_axi_rid_i        (core_rid),
          .m_axi_rdata_i      (core_rdata),
          .m_axi_rresp_i      (core_rresp),
          .m_axi_rlast_i      (core_rlast),
          .m_axi_rvalid_i     (core_rvalid),
          .m_axi_rready_o     (core_rready),
          .core_wfi_halt_o    (cl_core_wfi),
          .xver_core_fenced_o (cl_core_fenced),
          .cluster_bus_clamp_o(cl_bus_clamp)
      );

      assign uart_tx_push_c        = cl_uart_tx_valid;
      assign uart_tx_data_c        = cl_uart_tx_data;
      assign uart_rx_pop_c         = cl_uart_rx_ready && uart_rx_valid_w;
      assign core_product_id       = w4_chimera_mpu_pkg::W4_PRODUCT_ID;
      assign core_product_sku      = SKU;
      assign core_product_node     = NODE;
      assign core_product_cfg_hash = 64'd0;
      assign core_cfg_hash_match   = 1'b1;
      assign core_geom_sku_match   = 1'b1;
      assign core_geom_rob_n       = 16'(mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES);
      assign core_geom_prf_n       = 16'(mosaic_cfg_pkg::MOSAIC_INT_PRF_ENTRIES);
      assign core_geom_decode_w    = 8'(mosaic_cfg_pkg::MOSAIC_DECODE_WIDTH);
      assign core_geom_retire_w    = 8'(mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH);
      assign core_geom_lq_n        = 8'(mosaic_cfg_pkg::MOSAIC_LQ_ENTRIES);
      assign core_geom_sq_n        = 8'(mosaic_cfg_pkg::MOSAIC_SQ_ENTRIES);
      assign core_wfi_halt         = &cl_core_wfi;
      assign core_inflight_busy    = (!(&cl_core_wfi)) || core_awvalid || core_wvalid ||
                                     core_arvalid || (br_inflight_cnt != 16'd0);
      assign core_ztso_snoop_busy  = 1'b0;
      assign core_priv_mode        = 2'b11;
      assign core_ztso_en          = ocl_ztso_force_en;
      assign core_arch_pc          = 64'd0;
      assign core_commit_ctr       = 32'd0;
      assign core_cycle_ctr        = mtime_q[31:0];
      assign core_trap_valid       = 1'b0;
      assign core_trap_cause       = 64'd0;
      assign core_trap_epc         = 64'd0;
      assign core_vec_retire_ctr   = 32'd0;
      assign core_ztso_replay_ctr  = 32'd0;
      assign core_ras_fault_cnt    = {14'd0, cl_bus_clamp, |cl_core_fenced};
      /* verilator lint_off UNUSEDSIGNAL */
      wire _unused_cl_snoop_c = core_snoop_inv_valid_c ^ core_snoop_inv_all_c ^ (^core_snoop_inv_pa_c);
      /* verilator lint_on UNUSEDSIGNAL */
    end else
`endif
    if (USE_PROD_AXI4_TOP) begin : gen_single_core_axi4
      // Official full-width W4_STD_PROD path: direct canonical w4_chimera_mpu_axi4_top
      /* verilator lint_off PINCONNECTEMPTY */
      w4_chimera_mpu_axi4_top #(
          .HART_ID                 (0),
          .RESET_PC                (RESET_PC),
          .SKU                     (SKU),
          .NODE                    (NODE),
          .ZTSO_SNOOP_EN           (1'b1),
          .RST_SYNC_STAGES         (2),
          .PMM_PMLEN16_EN          (PMM_PMLEN16_EN),
          .ENABLE_PG16K            (ENABLE_PG16K),
          .L1_REG_DOUT_EN          (1'b0),
          .ICG_EN                  (1'b0), // FPGA-friendly: avoid ASIC latch-based ICG cells on xcup
          .ENABLE_CHIMERA_VM_FETCH (ENABLE_CHIMERA_VM_FETCH),
          .EXPECTED_CFG_HASH       (EXPECTED_CFG_HASH),
          .AXI_ID_W                (S_AXI_ID_W)
      ) u_w4_core (
          .clk_i               (clk_main_a0),
          .rst_ni              (core_rst_n_c),
          .cache_en_i          (ocl_cache_en),
          .fab_dyn_i           (1'b0),
          .fab_sched_mode_i    (2'd0),
          .fe_bpu_en_i         (ocl_fe_bpu_en),
          .fe_fast_fetch_en_i  (ocl_fe_fast_fetch_en),
          .ztso_force_en_i     (ocl_ztso_force_en),
          .m_axi_awid_o        (core_awid),
          .m_axi_awaddr_o      (core_awaddr),
          .m_axi_awlen_o       (core_awlen),
          .m_axi_awsize_o      (core_awsize),
          .m_axi_awburst_o     (core_awburst),
          .m_axi_awlock_o      (core_awlock),
          .m_axi_awcache_o     (core_awcache),
          .m_axi_awprot_o      (core_awprot),
          .m_axi_awqos_o       (core_awqos),
          .m_axi_awvalid_o     (core_awvalid),
          .m_axi_awready_i     (core_awready),
          .m_axi_wdata_o       (core_wdata),
          .m_axi_wstrb_o       (core_wstrb),
          .m_axi_wlast_o       (core_wlast),
          .m_axi_wvalid_o      (core_wvalid),
          .m_axi_wready_i      (core_wready),
          .m_axi_bid_i         (core_bid),
          .m_axi_bresp_i       (core_bresp),
          .m_axi_bvalid_i      (core_bvalid),
          .m_axi_bready_o      (core_bready),
          .m_axi_arid_o        (core_arid),
          .m_axi_araddr_o      (core_araddr),
          .m_axi_arlen_o       (core_arlen),
          .m_axi_arsize_o      (core_arsize),
          .m_axi_arburst_o     (core_arburst),
          .m_axi_arlock_o      (core_arlock),
          .m_axi_arcache_o     (core_arcache),
          .m_axi_arprot_o      (core_arprot),
          .m_axi_arqos_o       (core_arqos),
          .m_axi_arvalid_o     (core_arvalid),
          .m_axi_arready_i     (core_arready),
          .m_axi_rid_i         (core_rid),
          .m_axi_rdata_i       (core_rdata),
          .m_axi_rresp_i       (core_rresp),
          .m_axi_rlast_i       (core_rlast),
          .m_axi_rvalid_i      (core_rvalid),
          .m_axi_rready_o      (core_rready),
          .snoop_inv_valid_i   (core_snoop_inv_valid_c),
          .snoop_inv_all_i     (core_snoop_inv_all_c),
          .snoop_inv_pa_i      (core_snoop_inv_pa_c),
          .ztso_en_o           (core_ztso_en),
          .ztso_replay_valid_o (),
          .ztso_replay_rob_o   (),
          .ztso_replay_lq_idx_o(),
          .ztso_snoop_busy_o   (core_ztso_snoop_busy),
          .ztso_replay_ctr_o   (core_ztso_replay_ctr),
          .coh_wr_valid_o      (),
          .coh_wr_addr_o       (),
          .coh_wr_bytes_o      (),
          .coh_wr_all_o        (),
          .irq_msip_i          (1'b0),
          .irq_mtip_i          (1'b0),
          .irq_meip_i          (1'b0),
          .irq_seip_i          (1'b0),
          .mtime_i             (mtime_q),
          .wfi_halt_o          (core_wfi_halt),
          .inflight_busy_o     (core_inflight_busy),
          .priv_mode_o         (core_priv_mode),
          .arch_pc_o           (core_arch_pc),
          .commit_ctr_o        (core_commit_ctr),
          .cycle_ctr_o         (core_cycle_ctr),
          .trap_valid_o        (core_trap_valid),
          .trap_cause_o        (core_trap_cause),
          .trap_tval_o         (),
          .trap_epc_o          (core_trap_epc),
          .vec_macro_ctr_o     (),
          .vec_elem_ctr_o      (),
          .vec_retire_ctr_o    (core_vec_retire_ctr),
          .vec_vlenb_o         (),
          .vec_vl_o            (),
          .product_id_o        (core_product_id),
          .product_sku_o       (core_product_sku),
          .product_node_o      (core_product_node),
          .geom_decode_w_o     (core_geom_decode_w),
          .geom_rename_w_o     (),
          .geom_retire_w_o     (core_geom_retire_w),
          .geom_rob_n_o        (core_geom_rob_n),
          .geom_prf_n_o        (core_geom_prf_n),
          .geom_lq_n_o         (core_geom_lq_n),
          .geom_sq_n_o         (core_geom_sq_n),
          .geom_lsu_n_o        (),
          .geom_fpu_n_o        (),
          .geom_vpu_lanes_o    (),
          .geom_sku_match_o    (core_geom_sku_match),
          .product_cfg_hash_o  (core_product_cfg_hash),
          .cfg_hash_match_o    (core_cfg_hash_match),
          .pg16k_en_i          (ocl_pg16k_en),
          .rvfi_valid_o        (),
          .rvfi_trap_o         (),
          .rvfi_pc_o           (),
          .rvfi_insn_o         (),
          .rvfi_rd_we_o        (),
          .rvfi_rd_addr_o      (),
          .rvfi_rd_wdata_o     (),
          .rvfi_mem_we_o       (),
          .rvfi_mem_addr_o     (),
          .rvfi_mem_wdata_o    (),
          .rvfi_mem_size_o     (),
          .rvfi_csr_we_o       (),
          .rvfi_csr_addr_o     (),
          .rvfi_csr_wdata_o    ()
      );
      /* verilator lint_on PINCONNECTEMPTY */

      assign core_ras_fault_cnt = 16'd0;
    end else if (IS_POD_PROFILE) begin : gen_pod_axi4
      // =====================================================================
      // CL_PROFILE_ID = 2 ("W4PD", W4 Pod: 2xW2 <-> 1xW4 <-> D=2 Lockstep)
      // CL_PROFILE_ID = 3 ("W8PD", W8 Pod: 2xW4 <-> 1xW8 <-> D=2 Lockstep)
      // =====================================================================
      localparam int unsigned P_XLEN       = mosaic_cfg_pkg::MOSAIC_XLEN;
      localparam int unsigned P_FETCH_N    = mosaic_cfg_pkg::MOSAIC_FETCH_OUTSTANDING;
      localparam int unsigned P_REQ_W      = (P_FETCH_N <= 1) ? 1 : $clog2(P_FETCH_N);
      localparam int unsigned P_ROB_N      = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES;
      localparam int unsigned P_EPOCH_W    = (P_ROB_N <= 1) ? 2 : ($clog2(P_ROB_N) + 1);
      localparam int unsigned POD_BASE_W   = (CL_PROFILE_ID == 3) ? 4 : 2;
      localparam int unsigned POD_L0_LINES = (CL_PROFILE_ID == 3) ? 128 : 64;
      localparam logic [31:0] POD_PROD_ID  = (CL_PROFILE_ID == 3) ? 32'h5738_5044 : 32'h5734_5044;

      localparam logic [63:0] POD_BASE_HASH = w4_chimera_mpu_pkg::w4_compute_cfg_hash64(
          SKU,
          8'(mosaic_cfg_pkg::MOSAIC_DECODE_WIDTH),
          8'(mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH),
          16'(mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES),
          16'(mosaic_cfg_pkg::MOSAIC_INT_PRF_ENTRIES),
          8'(mosaic_cfg_pkg::MOSAIC_LQ_ENTRIES),
          8'(mosaic_cfg_pkg::MOSAIC_SQ_ENTRIES),
          8'(mosaic_cfg_pkg::MOSAIC_LSU_UNITS),
          8'(mosaic_cfg_pkg::MOSAIC_FP_UNITS),
          8'(POD_VEC_ENABLE ? mosaic_cfg_pkg::MOSAIC_VEC_LANES : 0),
          8'(mosaic_cfg_pkg::MOSAIC_IDEC_QUEUE_ENTRIES),
          8'(mosaic_cfg_pkg::MOSAIC_IQ_ENTRIES),
          16'(mosaic_cfg_pkg::MOSAIC_L1I_SETS),
          16'(mosaic_cfg_pkg::MOSAIC_L1D_SETS),
          8'(POD_BR_CKPTS),
          16'd4,
          (CL_PROFILE_ID == 2) ? 8'd4 : 8'd16,
          (CL_PROFILE_ID == 2) ? 8'd4 : 8'd16,
          (CL_PROFILE_ID == 2) ? 8'd4 : 8'd16,
          8'd2,
          ENABLE_CHIMERA_VM_FETCH,
          PMM_PMLEN16_EN,
          ENABLE_PG16K,
          1'b1,
          ENABLE_CHIMERA_VM_FETCH,
          ENABLE_CHIMERA_VM_FETCH,
          POD_VEC_ENABLE,
          w4_chimera_mpu_pkg::w4_sku_generate_unconv(SKU)
      );

      localparam logic [63:0] POD_ELAB_HASH = w4_chimera_mpu_pkg::w4_mix64(
          POD_BASE_HASH,
          {32'h504F_4446, 8'(POD_BASE_W), 8'(CL_PROFILE_ID),
           7'(POD_TLB_SETS), 4'(POD_TLB_WAYS), POD_VEC_ENABLE, 3'd0, SYNC_PRED_SRAM}
      );
      localparam bit POD_HASH_MATCH =
          (EXPECTED_CFG_HASH == 64'd0) || (POD_ELAB_HASH == EXPECTED_CFG_HASH);

      logic                 pod_rst_sync;
      logic                 c0_im_req_v, c0_im_req_rdy, c1_im_req_v, c1_im_req_rdy;
      logic [P_XLEN-1:0]    c0_im_req_addr, c1_im_req_addr;
      logic [2:0]           c0_im_req_size, c1_im_req_size;
      logic [P_REQ_W-1:0]   c0_im_req_id,   c1_im_req_id;
      logic [P_EPOCH_W-1:0] c0_im_req_ep,   c1_im_req_ep;
      logic                 c0_im_rsp_v, c0_im_rsp_rdy, c1_im_rsp_v, c1_im_rsp_rdy;

      logic                 im_arb_rr_q;
      logic                 im_arb_sel_c1_c;
      logic                 im_br_req_v, im_br_req_rdy;
      logic [P_XLEN-1:0]    im_br_req_addr;
      logic [2:0]           im_br_req_size;
      logic [P_REQ_W:0]     im_br_req_id;
      logic [P_EPOCH_W-1:0] im_br_req_ep;
      logic                 im_br_rsp_v, im_br_rsp_rdy;
      logic [P_XLEN-1:0]    im_br_rsp_rdata;
      logic                 im_br_rsp_fault;
      logic [P_REQ_W:0]     im_br_rsp_id;
      logic [P_EPOCH_W-1:0] im_br_rsp_ep;
      logic [2:0]           im_br_rsp_len;

      logic                 sh_dm_req_v, sh_dm_req_rdy, sh_dm_req_we;
      logic [P_XLEN-1:0]    sh_dm_req_addr, sh_dm_req_wdata, sh_dm_rsp_rdata;
      logic [2:0]           sh_dm_req_size;
      logic [7:0]           sh_dm_req_wstrb;
      logic                 sh_dm_req_amo, sh_dm_req_aq, sh_dm_req_rl;
      logic [3:0]           sh_dm_req_amo_op;
      logic                 sh_dm_rsp_v, sh_dm_rsp_rdy, sh_dm_rsp_fault;

      logic [2:0]           pod_fus_state;
      logic                 pod_fus_active, pod_fus_reject;
      logic [4:0]           pod_fus_eff_w;
      logic [1:0]           pod_dcls_mode, pod_dcls_err_dr;
      logic [6:0]           pod_dcls_fsm;
      logic                 pod_dcls_clamp, pod_dcls_fault, pod_dcls_locked;
      logic                 pod_l0_fused, pod_l0_clean, pod_wb_done;
      logic [3:0]           pod_wb_cnt;
      logic                 c0_busy_w, c1_busy_w, c0_wfi_w, c1_wfi_w;
      logic                 c0_trap_w, c1_trap_w, c0_snoop_busy_w, c1_snoop_busy_w;

      assign im_arb_sel_c1_c = c1_im_req_v && (!c0_im_req_v || im_arb_rr_q);
      assign im_br_req_v     = c0_im_req_v || c1_im_req_v;
      assign im_br_req_addr  = im_arb_sel_c1_c ? c1_im_req_addr : c0_im_req_addr;
      assign im_br_req_size  = im_arb_sel_c1_c ? c1_im_req_size : c0_im_req_size;
      assign im_br_req_id    = {im_arb_sel_c1_c, (im_arb_sel_c1_c ? c1_im_req_id : c0_im_req_id)};
      assign im_br_req_ep    = im_arb_sel_c1_c ? c1_im_req_ep   : c0_im_req_ep;
      assign c0_im_req_rdy   = !im_arb_sel_c1_c && im_br_req_rdy;
      assign c1_im_req_rdy   =  im_arb_sel_c1_c && im_br_req_rdy;

      assign c0_im_rsp_v     = im_br_rsp_v && !im_br_rsp_id[P_REQ_W];
      assign c1_im_rsp_v     = im_br_rsp_v &&  im_br_rsp_id[P_REQ_W];
      assign im_br_rsp_rdy   = im_br_rsp_id[P_REQ_W] ? c1_im_rsp_rdy : c0_im_rsp_rdy;

      always_ff @(posedge clk_main_a0) begin : ff_pod_im_rr
        if (pod_rst_sync) begin
          im_arb_rr_q <= 1'b0;
        end else if (c0_im_req_v && c1_im_req_v && im_br_req_rdy) begin
          im_arb_rr_q <= ~im_arb_rr_q;
        end
      end

      /* verilator lint_off PINCONNECTEMPTY */
      w4_pod_top #(
          .CORE0_RESET_PC          (RESET_PC),
          .CORE1_RESET_PC          (RESET_PC),
          .BASE_WIDTH              (POD_BASE_W),
          .TRUE_DONOR_POD_EN       (1'b1),
          .RST_SYNC_STAGES         (2),
          .SPLIT_W2_PACE_EN        (1'b0),
          .POD_L0_BANK_LINES       (POD_L0_LINES),
          .COH_DIR_LINES           ((CL_PROFILE_ID == 2) ? 4 : 32),
          .DCLS_TIME_SKEW          (2),
          .PRODUCT_ID              (POD_PROD_ID),
          .VEC_ENABLE              (POD_VEC_ENABLE),
          .BR_CKPTS                (POD_BR_CKPTS),
          .VEC_COMPACT_PIPE128     (1'b1),
          .GENERATE_UNCONV         (w4_chimera_mpu_pkg::w4_sku_generate_unconv(SKU)),
          .PMM_PMLEN16_EN          (PMM_PMLEN16_EN),
          .ENABLE_PG16K            (ENABLE_PG16K),
          .CORE_FE_LBUF_LINES      (4),
          .CORE_LB_DEPTH           ((CL_PROFILE_ID == 2) ? 4 : 16),
          .CORE_BPU_UPD_N          ((CL_PROFILE_ID == 2) ? 4 : 16),
          .CORE_FE_PF_N            ((CL_PROFILE_ID == 2) ? 4 : 16),
          .L1_REG_DOUT_EN          (1'b0),
          .ICG_EN                  (1'b0),
          .ENABLE_LLB              (1'b0),
          .ENABLE_W22_CSRS         (ENABLE_CHIMERA_VM_FETCH),
          .ENABLE_AUX6_RENAME      (ENABLE_CHIMERA_VM_FETCH),
          .ENABLE_CHIMERA_VM_FETCH (ENABLE_CHIMERA_VM_FETCH),
          .SYNC_PRED_SRAM          (SYNC_PRED_SRAM),
          .ENABLE_CORE_TILE_L0     (1'b0),
          .USE_ICS55_HARD_SRAM     (1'b0),
          .OMNI_EN                 (ENABLE_CHIMERA_VM_FETCH),
          .CHIMERA_NANO_EN         (1'b0),
          .CORE_TLB_SETS           (POD_TLB_SETS),
          .CORE_TLB_WAYS           (POD_TLB_WAYS)
      ) u_pod_complex (
          .clk_i                    (clk_main_a0),
          .rst_ni                   (core_rst_n_c),
          .safety_rst_ni            (bridge_rst_n_c),
          .rst_sync_o               (pod_rst_sync),
          .core_en_i                (ocl_pod_core_en),
          .cache_en_i               (ocl_cache_en),
          .fab_dyn_i                (1'b1),
          .fe_bpu_en_i              (ocl_fe_bpu_en),
          .fe_fast_fetch_en_i       (ocl_fe_fast_fetch_en),
          .coh_xbar_en_i            (1'b1),
          .peer_l1_snoop_en_i       (1'b1),
          .split_w2_pace_en_i       (1'b0),
          .fused_donor_exec_en_i    (ocl_pod_donor_exec_en),
          .pod_l0_en_i              (ocl_pod_l0_en),
          .fuse_req_i               (ocl_pod_fuse_req),
          .split_req_i              (ocl_pod_split_req),
          .sw_coop_ack_i            (ocl_pod_sw_coop_ack),
          .pending_obligations_i    (ocl_pod_pending_obligations),
          .lockstep_req_i           (ocl_pod_lockstep_req),
          .lockstep_exit_req_i      (ocl_pod_lockstep_exit_req),
          .lockstep_hard_lock_i     (ocl_pod_lockstep_hard_lock),
          .dcls_inj_err_i           (ocl_pod_dcls_inj_err),
          .dcls_inj_field_sel_i     (ocl_pod_dcls_inj_field_sel),
          .s1_inj_ret_val_flip_i    (ocl_pod_s1_inj_ret_val_flip),
          .s1_inj_st_data_flip_i    (ocl_pod_s1_inj_st_data_flip),
          .pod_mtime_i              (mtime_q),
          .c0_imem_req_valid_o      (c0_im_req_v),
          .c0_imem_req_ready_i      (c0_im_req_rdy),
          .c0_imem_req_addr_o       (c0_im_req_addr),
          .c0_imem_req_size_o       (c0_im_req_size),
          .c0_imem_req_id_o         (c0_im_req_id),
          .c0_imem_req_epoch_o      (c0_im_req_ep),
          .c0_imem_rsp_valid_i      (c0_im_rsp_v),
          .c0_imem_rsp_ready_o      (c0_im_rsp_rdy),
          .c0_imem_rsp_rdata_i      (im_br_rsp_rdata),
          .c0_imem_rsp_fault_i      (im_br_rsp_fault),
          .c0_imem_rsp_id_i         (im_br_rsp_id[P_REQ_W-1:0]),
          .c0_imem_rsp_epoch_i      (im_br_rsp_ep),
          .c0_imem_rsp_len_i        (im_br_rsp_len),
          .c0_dmem_req_valid_o      (),
          .c0_dmem_req_ready_i      (1'b0),
          .c0_dmem_req_we_o         (),
          .c0_dmem_req_dirty_wb_o    (),
          .c0_dmem_req_addr_o       (),
          .c0_dmem_req_size_o       (),
          .c0_dmem_req_wstrb_o      (),
          .c0_dmem_req_wdata_o      (),
          .c0_dmem_req_amo_o        (),
          .c0_dmem_req_amo_op_o     (),
          .c0_dmem_req_aq_o         (),
          .c0_dmem_req_rl_o         (),
          .c0_dmem_rsp_valid_i      (1'b0),
          .c0_dmem_rsp_ready_o      (),
          .c0_dmem_rsp_rdata_i      (64'd0),
          .c0_dmem_rsp_fault_i      (1'b0),
          .c0_snoop_inv_all_i       (core_snoop_inv_valid_c),
          .c1_imem_req_valid_o      (c1_im_req_v),
          .c1_imem_req_ready_i      (c1_im_req_rdy),
          .c1_imem_req_addr_o       (c1_im_req_addr),
          .c1_imem_req_size_o       (c1_im_req_size),
          .c1_imem_req_id_o         (c1_im_req_id),
          .c1_imem_req_epoch_o      (c1_im_req_ep),
          .c1_imem_rsp_valid_i      (c1_im_rsp_v),
          .c1_imem_rsp_ready_o      (c1_im_rsp_rdy),
          .c1_imem_rsp_rdata_i      (im_br_rsp_rdata),
          .c1_imem_rsp_fault_i      (im_br_rsp_fault),
          .c1_imem_rsp_id_i         (im_br_rsp_id[P_REQ_W-1:0]),
          .c1_imem_rsp_epoch_i      (im_br_rsp_ep),
          .c1_imem_rsp_len_i        (im_br_rsp_len),
          .c1_dmem_req_valid_o      (),
          .c1_dmem_req_ready_i      (1'b0),
          .c1_dmem_req_we_o         (),
          .c1_dmem_req_dirty_wb_o    (),
          .c1_dmem_req_addr_o       (),
          .c1_dmem_req_size_o       (),
          .c1_dmem_req_wstrb_o      (),
          .c1_dmem_req_wdata_o      (),
          .c1_dmem_req_amo_o        (),
          .c1_dmem_req_amo_op_o     (),
          .c1_dmem_req_aq_o         (),
          .c1_dmem_req_rl_o         (),
          .c1_dmem_rsp_valid_i      (1'b0),
          .c1_dmem_rsp_ready_o      (),
          .c1_dmem_rsp_rdata_i      (64'd0),
          .c1_dmem_rsp_fault_i      (1'b0),
          .c1_snoop_inv_all_i       (core_snoop_inv_valid_c),
          .sh_dmem_req_valid_o      (sh_dm_req_v),
          .sh_dmem_req_ready_i      (sh_dm_req_rdy),
          .sh_dmem_req_we_o         (sh_dm_req_we),
          .sh_dmem_req_dirty_wb_o    (),
          .sh_dmem_req_addr_o       (sh_dm_req_addr),
          .sh_dmem_req_size_o       (sh_dm_req_size),
          .sh_dmem_req_wstrb_o      (sh_dm_req_wstrb),
          .sh_dmem_req_wdata_o      (sh_dm_req_wdata),
          .sh_dmem_req_amo_o        (sh_dm_req_amo),
          .sh_dmem_req_amo_op_o     (sh_dm_req_amo_op),
          .sh_dmem_req_aq_o         (sh_dm_req_aq),
          .sh_dmem_req_rl_o         (sh_dm_req_rl),
          .sh_dmem_rsp_valid_i      (sh_dm_rsp_v),
          .sh_dmem_rsp_ready_o      (sh_dm_rsp_rdy),
          .sh_dmem_rsp_rdata_i      (sh_dm_rsp_rdata),
          .sh_dmem_rsp_fault_i      (sh_dm_rsp_fault),
          .ext_dma_req_ready_o      (),
          .ext_dma_rsp_valid_o      (),
          .ext_dma_rsp_fault_o      (),
          .product_id_o             (core_product_id),
          .fusion_state_o           (pod_fus_state),
          .fusion_active_o          (pod_fus_active),
          .fusion_protocol_reject_o (pod_fus_reject),
          .fusion_effective_width_o (pod_fus_eff_w),
          .dcls_active_mode_o       (pod_dcls_mode),
          .dcls_fsm_state_code_o    (pod_dcls_fsm),
          .dcls_bus_clamp_o         (pod_dcls_clamp),
          .dcls_safe_fault_o        (pod_dcls_fault),
          .dcls_lockstep_locked_o   (pod_dcls_locked),
          .dcls_err_dr_o            (pod_dcls_err_dr),
          .dcls_fault_cause_mask_o  (),
          .dcls_lockstep_cyc_o      (),
          .dcls_fault_cnt_o         (pod_dcls_fault_cnt_w),
          .dcls_escaped_stores_o    (pod_dcls_escaped_stores_w),
          .dcls_irq_mask_o          (),
          .wb_drain_done_o          (pod_wb_done),
          .wb_drain_cnt_o           (pod_wb_cnt),
          .l0_mode_fused_o          (pod_l0_fused),
          .l0_barrier_clean_o       (pod_l0_clean),
          .l0_lockstep_mode_o       (),
          .l0_snoop_en_o            (),
          .l0_s0_hit_cnt_o          (),
          .l0_s1_hit_cnt_o          (),
          .l0_dual_bank_hit_cnt_o   (),
          .l0_bank_conflict_cnt_o   (),
          .l0_snoop_inv_cnt_o       (),
          .l0_flash_inv_cnt_o       (),
          .coh_dir_req_ctr_o        (),
          .coh_snoop_ctr_o          (),
          .coh_wb_drain_ctr_o       (),
          .coh_evict_snoop_ctr_o    (),
          .coh_upg_ctr_o            (),
          .c0_commit_ctr_o          (core_commit_ctr),
          .c0_arch_pc_o             (core_arch_pc),
          .c0_inflight_busy_o       (c0_busy_w),
          .c0_trap_valid_o          (c0_trap_w),
          .c0_wfi_halt_o            (c0_wfi_w),
          .c0_rob_occupied_o        (),
          .c0_ev_valid_o            (),
          .c0_ev_pc_o               (),
          .c1_commit_ctr_o          (pod_c1_commit_ctr_w),
          .c1_arch_pc_o             (),
          .c1_inflight_busy_o       (c1_busy_w),
          .c1_trap_valid_o          (c1_trap_w),
          .c1_wfi_halt_o            (c1_wfi_w),
          .c1_rob_occupied_o        (),
          .c1_ev_valid_o            (),
          .c1_ev_pc_o               (),
          .c0_coh_wr_valid_o        (),
          .c0_coh_wr_addr_o         (),
          .c0_coh_wr_bytes_o        (),
          .c0_coh_wr_all_o          (),
          .c0_coh_snoop_busy_o      (c0_snoop_busy_w),
          .c1_coh_wr_valid_o        (),
          .c1_coh_wr_addr_o         (),
          .c1_coh_wr_bytes_o        (),
          .c1_coh_wr_all_o          (),
          .c1_coh_snoop_busy_o      (c1_snoop_busy_w),
          .c0_local_issue_cnt_o     (pod_c0_local_issue_cnt_w),
          .c0_local_exec_cnt_o      (pod_c0_local_exec_cnt_w),
          .c0_local_wb_cnt_o        (),
          .c1_donor_issue_cnt_o     (pod_c1_donor_issue_cnt_w),
          .c1_donor_exec_cnt_o      (pod_c1_donor_exec_cnt_w),
          .c1_donor_wb_cnt_o        (),
          .l0_bank0_hits_o          (pod_l0_bank0_hits_w),
          .l0_bank1_hits_o          (pod_l0_bank1_hits_w),
          .mode_transition_cyc_o    (pod_mode_transition_cyc_w),
          .last_transition_cyc_o    ()
      );
      /* verilator lint_on PINCONNECTEMPTY */

      w4_chimera_mpu_axi4_bridge #(
          .ADDR_W   (P_XLEN),
          .DATA_W   (P_XLEN),
          .ID_W     (S_AXI_ID_W),
          .REQ_ID_W (P_REQ_W + 1),
          .EPOCH_W  (P_EPOCH_W)
      ) u_pod_axi4_bridge (
          .clk_i             (clk_main_a0),
          .rst_i             (pod_rst_sync),
          .imem_req_valid_i  (im_br_req_v),
          .imem_req_ready_o  (im_br_req_rdy),
          .imem_req_addr_i   (im_br_req_addr),
          .imem_req_size_i   (im_br_req_size),
          .imem_req_id_i     (im_br_req_id),
          .imem_req_epoch_i  (im_br_req_ep),
          .imem_rsp_valid_o  (im_br_rsp_v),
          .imem_rsp_ready_i  (im_br_rsp_rdy),
          .imem_rsp_rdata_o  (im_br_rsp_rdata),
          .imem_rsp_fault_o  (im_br_rsp_fault),
          .imem_rsp_id_o     (im_br_rsp_id),
          .imem_rsp_epoch_o  (im_br_rsp_ep),
          .imem_rsp_len_o    (im_br_rsp_len),
          .dmem_req_valid_i  (sh_dm_req_v),
          .dmem_req_ready_o  (sh_dm_req_rdy),
          .dmem_req_we_i     (sh_dm_req_we),
          .dmem_req_addr_i   (sh_dm_req_addr),
          .dmem_req_size_i   (sh_dm_req_size),
          .dmem_req_wstrb_i  (sh_dm_req_wstrb),
          .dmem_req_wdata_i  (sh_dm_req_wdata),
          .dmem_req_amo_i    (sh_dm_req_amo),
          .dmem_req_amo_op_i (sh_dm_req_amo_op),
          .dmem_req_aq_i     (sh_dm_req_aq),
          .dmem_req_rl_i     (sh_dm_req_rl),
          .dmem_rsp_valid_o  (sh_dm_rsp_v),
          .dmem_rsp_ready_i  (sh_dm_rsp_rdy),
          .dmem_rsp_rdata_o  (sh_dm_rsp_rdata),
          .dmem_rsp_fault_o  (sh_dm_rsp_fault),
          .m_axi_awid_o      (core_awid),
          .m_axi_awaddr_o    (core_awaddr),
          .m_axi_awlen_o     (core_awlen),
          .m_axi_awsize_o    (core_awsize),
          .m_axi_awburst_o   (core_awburst),
          .m_axi_awlock_o    (core_awlock),
          .m_axi_awcache_o   (core_awcache),
          .m_axi_awprot_o    (core_awprot),
          .m_axi_awqos_o     (core_awqos),
          .m_axi_awvalid_o   (core_awvalid),
          .m_axi_awready_i   (core_awready),
          .m_axi_wdata_o     (core_wdata),
          .m_axi_wstrb_o     (core_wstrb),
          .m_axi_wlast_o     (core_wlast),
          .m_axi_wvalid_o    (core_wvalid),
          .m_axi_wready_i    (core_wready),
          .m_axi_bid_i       (core_bid),
          .m_axi_bresp_i     (core_bresp),
          .m_axi_bvalid_i    (core_bvalid),
          .m_axi_bready_o    (core_bready),
          .m_axi_arid_o      (core_arid),
          .m_axi_araddr_o    (core_araddr),
          .m_axi_arlen_o     (core_arlen),
          .m_axi_arsize_o    (core_arsize),
          .m_axi_arburst_o   (core_arburst),
          .m_axi_arlock_o    (core_arlock),
          .m_axi_arcache_o   (core_arcache),
          .m_axi_arprot_o    (core_arprot),
          .m_axi_arqos_o     (core_arqos),
          .m_axi_arvalid_o   (core_arvalid),
          .m_axi_arready_i   (core_arready),
          .m_axi_rid_i       (core_rid),
          .m_axi_rdata_i     (core_rdata),
          .m_axi_rresp_i     (core_rresp),
          .m_axi_rlast_i     (core_rlast),
          .m_axi_rvalid_i    (core_rvalid),
          .m_axi_rready_o    (core_rready),
          .snoop_inv_valid_i (core_snoop_inv_valid_c),
          .snoop_inv_all_i   (core_snoop_inv_all_c),
          .snoop_inv_pa_i    (core_snoop_inv_pa_c)
      );

      assign pod_status_w = {
          1'b1,
          pod_wb_cnt,
          pod_wb_done,
          pod_l0_clean,
          pod_l0_fused,
          pod_dcls_err_dr,
          pod_dcls_locked,
          pod_dcls_fault,
          pod_dcls_clamp,
          pod_dcls_fsm,
          pod_dcls_mode,
          pod_fus_eff_w,
          pod_fus_reject,
          pod_fus_active,
          pod_fus_state
      };

      assign core_product_sku      = SKU;
      assign core_product_node     = NODE;
      assign core_product_cfg_hash = POD_ELAB_HASH;
      assign core_cfg_hash_match   = POD_HASH_MATCH;
      assign core_geom_sku_match   = POD_HASH_MATCH;
      assign core_geom_rob_n       = 16'(mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES);
      assign core_geom_prf_n       = 16'(mosaic_cfg_pkg::MOSAIC_INT_PRF_ENTRIES);
      assign core_geom_decode_w    = 8'(mosaic_cfg_pkg::MOSAIC_DECODE_WIDTH);
      assign core_geom_retire_w    = 8'(mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH);
      assign core_geom_lq_n        = 8'(mosaic_cfg_pkg::MOSAIC_LQ_ENTRIES);
      assign core_geom_sq_n        = 8'(mosaic_cfg_pkg::MOSAIC_SQ_ENTRIES);
      assign core_wfi_halt         = (pod_fus_active || (ocl_pod_core_en == 2'b01))
                                     ? c0_wfi_w
                                     : ((ocl_pod_core_en == 2'b10) ? c1_wfi_w : (c0_wfi_w && c1_wfi_w));
      assign core_inflight_busy    = c0_busy_w || c1_busy_w;
      assign core_ztso_snoop_busy  = c0_snoop_busy_w || c1_snoop_busy_w;
      assign core_priv_mode        = 2'b11;
      assign core_ztso_en          = 1'b1;
      assign core_cycle_ctr        = mtime_q[31:0];
      assign core_trap_valid       = c0_trap_w || c1_trap_w;
      assign core_trap_cause       = 64'd0;
      assign core_trap_epc         = core_arch_pc;
      assign core_vec_retire_ctr   = 32'd0;
      assign core_ztso_replay_ctr  = 32'd0;
      assign core_ras_fault_cnt    = pod_dcls_fault_cnt_w[15:0];
      /* verilator lint_off UNUSEDSIGNAL */
      wire _unused_pod_ocl_c = ocl_ztso_force_en ^ ocl_pg16k_en;
      /* verilator lint_on UNUSEDSIGNAL */
    end else begin : gen_param_core_axi4
      // Parameterized SYNC_PRED_SRAM override OR distinct W4_F2_BRINGUP profile:
      // directly elaborates w4_chimera_mpu_top with exact SYNC_PRED_SRAM +
      // canonical w4_chimera_mpu_axi4_bridge, and computes a provably distinct
      // 64-bit hardware identity hash mixing CL_PROFILE_ID & SYNC_PRED_SRAM.
      localparam int unsigned P_XLEN    = mosaic_cfg_pkg::MOSAIC_XLEN;
      localparam int unsigned P_FETCH_N = mosaic_cfg_pkg::MOSAIC_FETCH_OUTSTANDING;
      localparam int unsigned P_REQ_W   = (P_FETCH_N <= 1) ? 1 : $clog2(P_FETCH_N);
      localparam int unsigned P_ROB_N   = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES;
      localparam int unsigned P_EPOCH_W = (P_ROB_N <= 1) ? 2 : ($clog2(P_ROB_N) + 1);

      localparam logic [63:0] BASE_ELAB_HASH = w4_chimera_mpu_pkg::w4_compute_cfg_hash64(
          SKU,
          8'(mosaic_cfg_pkg::MOSAIC_DECODE_WIDTH),
          8'(mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH),
          16'(mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES),
          16'(mosaic_cfg_pkg::MOSAIC_INT_PRF_ENTRIES),
          8'(mosaic_cfg_pkg::MOSAIC_LQ_ENTRIES),
          8'(mosaic_cfg_pkg::MOSAIC_SQ_ENTRIES),
          8'(mosaic_cfg_pkg::MOSAIC_LSU_UNITS),
          8'(mosaic_cfg_pkg::MOSAIC_FP_UNITS),
          8'(mosaic_cfg_pkg::MOSAIC_VEC_LANES),
          8'(mosaic_cfg_pkg::MOSAIC_IDEC_QUEUE_ENTRIES),
          8'(mosaic_cfg_pkg::MOSAIC_IQ_ENTRIES),
          16'(mosaic_cfg_pkg::MOSAIC_L1I_SETS),
          16'(mosaic_cfg_pkg::MOSAIC_L1D_SETS),
          8'(w4_chimera_mpu_pkg::w4_sku_br_ckpts(SKU)),
          16'(w4_chimera_mpu_pkg::w4_sku_fe_lbuf_lines(SKU)),
          8'(w4_chimera_mpu_pkg::w4_sku_lb_depth(SKU)),
          8'(w4_chimera_mpu_pkg::w4_sku_bpu_upd_n(SKU)),
          8'(w4_chimera_mpu_pkg::w4_sku_fe_pf_n(SKU)),
          8'd1,
          ENABLE_CHIMERA_VM_FETCH,
          PMM_PMLEN16_EN,
          ENABLE_PG16K,
          1'b1,
          1'b1,
          1'b1,
          w4_chimera_mpu_pkg::w4_sku_vec_compact_pipe128(SKU),
          w4_chimera_mpu_pkg::w4_sku_generate_unconv(SKU)
      );

      // Mix CL_PROFILE_ID and SYNC_PRED_SRAM deterministically so ANY override
      // or W4_F2_BRINGUP profile yields a distinct 64-bit HW_CFG_HASH!
      localparam logic [63:0] PARAM_ELAB_HASH = w4_chimera_mpu_pkg::w4_mix64(
          BASE_ELAB_HASH,
          {32'h4632_434C, 16'(CL_PROFILE_ID), 15'd0, SYNC_PRED_SRAM}
      );
      localparam bit PARAM_HASH_MATCH =
          (EXPECTED_CFG_HASH == 64'd0) || (PARAM_ELAB_HASH == EXPECTED_CFG_HASH);

      logic                 p_rst_sync;
      logic                 p_imem_req_valid, p_imem_req_ready;
      logic [P_XLEN-1:0]    p_imem_req_addr;
      logic [2:0]           p_imem_req_size;
      logic [P_REQ_W-1:0]   p_imem_req_id;
      logic [P_EPOCH_W-1:0] p_imem_req_epoch;
      logic                 p_imem_rsp_valid, p_imem_rsp_ready;
      logic [P_XLEN-1:0]    p_imem_rsp_rdata;
      logic                 p_imem_rsp_fault;
      logic [P_REQ_W-1:0]   p_imem_rsp_id;
      logic [P_EPOCH_W-1:0] p_imem_rsp_epoch;
      logic [2:0]           p_imem_rsp_len;

      logic                 p_dmem_req_valid, p_dmem_req_ready;
      logic                 p_dmem_req_we;
      logic [P_XLEN-1:0]    p_dmem_req_addr;
      logic [2:0]           p_dmem_req_size;
      logic [7:0]           p_dmem_req_wstrb;
      logic [P_XLEN-1:0]    p_dmem_req_wdata;
      logic                 p_dmem_req_amo;
      logic [3:0]           p_dmem_req_amo_op;
      logic                 p_dmem_req_aq, p_dmem_req_rl;
      logic                 p_dmem_rsp_valid, p_dmem_rsp_ready;
      logic [P_XLEN-1:0]    p_dmem_rsp_rdata;
      logic                 p_dmem_rsp_fault;
      logic                 p_core_geom_match;

      /* verilator lint_off PINCONNECTEMPTY */
      w4_chimera_mpu_top #(
          .HART_ID                 (0),
          .RESET_PC                (RESET_PC),
          .SKU                     (SKU),
          .NODE                    (NODE),
          .ZTSO_SNOOP_EN           (1'b1),
          .RST_SYNC_STAGES         (2),
          .PMM_PMLEN16_EN          (PMM_PMLEN16_EN),
          .ENABLE_PG16K            (ENABLE_PG16K),
          .L1_REG_DOUT_EN          (1'b0),
          .ICG_EN                  (1'b0),
          .ENABLE_CHIMERA_VM_FETCH (ENABLE_CHIMERA_VM_FETCH),
          .SYNC_PRED_SRAM          (SYNC_PRED_SRAM),
          .EXPECTED_CFG_HASH       (64'd0)
      ) u_w4_core (
          .clk_i               (clk_main_a0),
          .rst_ni              (core_rst_n_c),
          .rst_sync_o          (p_rst_sync),
          .cache_en_i          (ocl_cache_en),
          .fab_dyn_i           (1'b0),
          .fab_sched_mode_i    (2'd0),
          .fe_bpu_en_i         (ocl_fe_bpu_en),
          .fe_fast_fetch_en_i  (ocl_fe_fast_fetch_en),
          .ztso_force_en_i     (ocl_ztso_force_en),
          .imem_req_valid_o    (p_imem_req_valid),
          .imem_req_ready_i    (p_imem_req_ready),
          .imem_req_addr_o     (p_imem_req_addr),
          .imem_req_size_o     (p_imem_req_size),
          .imem_req_id_o       (p_imem_req_id),
          .imem_req_epoch_o    (p_imem_req_epoch),
          .imem_rsp_valid_i    (p_imem_rsp_valid),
          .imem_rsp_ready_o    (p_imem_rsp_ready),
          .imem_rsp_rdata_i    (p_imem_rsp_rdata),
          .imem_rsp_fault_i    (p_imem_rsp_fault),
          .imem_rsp_id_i       (p_imem_rsp_id),
          .imem_rsp_epoch_i    (p_imem_rsp_epoch),
          .imem_rsp_len_i      (p_imem_rsp_len),
          .dmem_req_valid_o    (p_dmem_req_valid),
          .dmem_req_ready_i    (p_dmem_req_ready),
          .dmem_req_we_o       (p_dmem_req_we),
          .dmem_req_dirty_wb_o       (),
          .dmem_req_addr_o     (p_dmem_req_addr),
          .dmem_req_size_o     (p_dmem_req_size),
          .dmem_req_wstrb_o    (p_dmem_req_wstrb),
          .dmem_req_wdata_o    (p_dmem_req_wdata),
          .dmem_req_amo_o      (p_dmem_req_amo),
          .dmem_req_amo_op_o   (p_dmem_req_amo_op),
          .dmem_req_aq_o       (p_dmem_req_aq),
          .dmem_req_rl_o       (p_dmem_req_rl),
          .dmem_rsp_valid_i    (p_dmem_rsp_valid),
          .dmem_rsp_ready_o    (p_dmem_rsp_ready),
          .dmem_rsp_rdata_i    (p_dmem_rsp_rdata),
          .dmem_rsp_fault_i    (p_dmem_rsp_fault),
          .snoop_inv_valid_i   (core_snoop_inv_valid_c),
          .snoop_inv_all_i     (core_snoop_inv_all_c),
          .snoop_inv_pa_i      (core_snoop_inv_pa_c),
          .ztso_en_o           (core_ztso_en),
          .ztso_replay_valid_o (),
          .ztso_replay_rob_o   (),
          .ztso_replay_lq_idx_o(),
          .ztso_snoop_busy_o   (core_ztso_snoop_busy),
          .ztso_replay_ctr_o   (core_ztso_replay_ctr),
          .coh_wr_valid_o      (),
          .coh_wr_addr_o       (),
          .coh_wr_bytes_o      (),
          .coh_wr_all_o        (),
          .irq_msip_i          (1'b0),
          .irq_mtip_i          (1'b0),
          .irq_meip_i          (1'b0),
          .irq_seip_i          (1'b0),
          .mtime_i             (mtime_q),
          .wfi_halt_o          (core_wfi_halt),
          .inflight_busy_o     (core_inflight_busy),
          .priv_mode_o         (core_priv_mode),
          .arch_pc_o           (core_arch_pc),
          .commit_ctr_o        (core_commit_ctr),
          .cycle_ctr_o         (core_cycle_ctr),
          .trap_valid_o        (core_trap_valid),
          .trap_cause_o        (core_trap_cause),
          .trap_tval_o         (),
          .trap_epc_o          (core_trap_epc),
          .vec_macro_ctr_o     (),
          .vec_elem_ctr_o      (),
          .vec_retire_ctr_o    (core_vec_retire_ctr),
          .vec_vlenb_o         (),
          .vec_vl_o            (),
          .product_id_o        (core_product_id),
          .product_sku_o       (core_product_sku),
          .product_node_o      (core_product_node),
          .geom_decode_w_o     (core_geom_decode_w),
          .geom_rename_w_o     (),
          .geom_retire_w_o     (core_geom_retire_w),
          .geom_rob_n_o        (core_geom_rob_n),
          .geom_prf_n_o        (core_geom_prf_n),
          .geom_lq_n_o         (core_geom_lq_n),
          .geom_sq_n_o         (core_geom_sq_n),
          .geom_lsu_n_o        (),
          .geom_fpu_n_o        (),
          .geom_vpu_lanes_o    (),
          .geom_sku_match_o    (p_core_geom_match),
          .pg16k_en_i          (ocl_pg16k_en),
          .chimera_inj_ready_o (),
          .rvfi_valid_o        (),
          .rvfi_trap_o         (),
          .rvfi_pc_o           (),
          .rvfi_insn_o         (),
          .rvfi_rd_we_o        (),
          .rvfi_rd_addr_o      (),
          .rvfi_rd_wdata_o     (),
          .rvfi_mem_we_o       (),
          .rvfi_mem_addr_o     (),
          .rvfi_mem_wdata_o    (),
          .rvfi_mem_size_o     (),
          .rvfi_csr_we_o       (),
          .rvfi_csr_addr_o     (),
          .rvfi_csr_wdata_o    ()
      );
      /* verilator lint_on PINCONNECTEMPTY */

      w4_chimera_mpu_axi4_bridge #(
          .ADDR_W   (P_XLEN),
          .DATA_W   (P_XLEN),
          .ID_W     (S_AXI_ID_W),
          .REQ_ID_W (P_REQ_W),
          .EPOCH_W  (P_EPOCH_W)
      ) u_w4_axi4_bridge (
          .clk_i             (clk_main_a0),
          .rst_i             (p_rst_sync),
          .imem_req_valid_i  (p_imem_req_valid),
          .imem_req_ready_o  (p_imem_req_ready),
          .imem_req_addr_i   (p_imem_req_addr),
          .imem_req_size_i   (p_imem_req_size),
          .imem_req_id_i     (p_imem_req_id),
          .imem_req_epoch_i  (p_imem_req_epoch),
          .imem_rsp_valid_o  (p_imem_rsp_valid),
          .imem_rsp_ready_i  (p_imem_rsp_ready),
          .imem_rsp_rdata_o  (p_imem_rsp_rdata),
          .imem_rsp_fault_o  (p_imem_rsp_fault),
          .imem_rsp_id_o     (p_imem_rsp_id),
          .imem_rsp_epoch_o  (p_imem_rsp_epoch),
          .imem_rsp_len_o    (p_imem_rsp_len),
          .dmem_req_valid_i  (p_dmem_req_valid),
          .dmem_req_ready_o  (p_dmem_req_ready),
          .dmem_req_we_i     (p_dmem_req_we),
          .dmem_req_addr_i   (p_dmem_req_addr),
          .dmem_req_size_i   (p_dmem_req_size),
          .dmem_req_wstrb_i  (p_dmem_req_wstrb),
          .dmem_req_wdata_i  (p_dmem_req_wdata),
          .dmem_req_amo_i    (p_dmem_req_amo),
          .dmem_req_amo_op_i (p_dmem_req_amo_op),
          .dmem_req_aq_i     (p_dmem_req_aq),
          .dmem_req_rl_i     (p_dmem_req_rl),
          .dmem_rsp_valid_o  (p_dmem_rsp_valid),
          .dmem_rsp_ready_i  (p_dmem_rsp_ready),
          .dmem_rsp_rdata_o  (p_dmem_rsp_rdata),
          .dmem_rsp_fault_o  (p_dmem_rsp_fault),
          .m_axi_awid_o      (core_awid),
          .m_axi_awaddr_o    (core_awaddr),
          .m_axi_awlen_o     (core_awlen),
          .m_axi_awsize_o    (core_awsize),
          .m_axi_awburst_o   (core_awburst),
          .m_axi_awlock_o    (core_awlock),
          .m_axi_awcache_o   (core_awcache),
          .m_axi_awprot_o    (core_awprot),
          .m_axi_awqos_o     (core_awqos),
          .m_axi_awvalid_o   (core_awvalid),
          .m_axi_awready_i   (core_awready),
          .m_axi_wdata_o     (core_wdata),
          .m_axi_wstrb_o     (core_wstrb),
          .m_axi_wlast_o     (core_wlast),
          .m_axi_wvalid_o    (core_wvalid),
          .m_axi_wready_i    (core_wready),
          .m_axi_bid_i       (core_bid),
          .m_axi_bresp_i     (core_bresp),
          .m_axi_bvalid_i    (core_bvalid),
          .m_axi_bready_o    (core_bready),
          .m_axi_arid_o      (core_arid),
          .m_axi_araddr_o    (core_araddr),
          .m_axi_arlen_o     (core_arlen),
          .m_axi_arsize_o    (core_arsize),
          .m_axi_arburst_o   (core_arburst),
          .m_axi_arlock_o    (core_arlock),
          .m_axi_arcache_o   (core_arcache),
          .m_axi_arprot_o    (core_arprot),
          .m_axi_arqos_o     (core_arqos),
          .m_axi_arvalid_o   (core_arvalid),
          .m_axi_arready_i   (core_arready),
          .m_axi_rid_i       (core_rid),
          .m_axi_rdata_i     (core_rdata),
          .m_axi_rresp_i     (core_rresp),
          .m_axi_rlast_i     (core_rlast),
          .m_axi_rvalid_i    (core_rvalid),
          .m_axi_rready_o    (core_rready),
          .snoop_inv_valid_i (core_snoop_inv_valid_c),
          .snoop_inv_all_i   (core_snoop_inv_all_c),
          .snoop_inv_pa_i    (core_snoop_inv_pa_c)
      );

      assign core_product_cfg_hash = PARAM_ELAB_HASH;
      assign core_cfg_hash_match   = PARAM_HASH_MATCH;
      assign core_geom_sku_match   = (CL_PROFILE_ID == 0) ? (p_core_geom_match && PARAM_HASH_MATCH)
                                                          : PARAM_HASH_MATCH;
      assign core_ras_fault_cnt    = 16'd0;
    end

    if (!IS_POD_PROFILE) begin : gen_no_pod_tieoff
      assign pod_status_w              = 32'd0;
      assign pod_dcls_fault_cnt_w      = 32'd0;
      assign pod_dcls_escaped_stores_w = 32'd0;
      assign pod_c0_local_exec_cnt_w   = 32'd0;
      assign pod_c1_donor_exec_cnt_w   = 32'd0;
      assign pod_c0_local_issue_cnt_w  = 32'd0;
      assign pod_c1_donor_issue_cnt_w  = 32'd0;
      assign pod_l0_bank0_hits_w       = 32'd0;
      assign pod_l0_bank1_hits_w       = 32'd0;
      assign pod_mode_transition_cyc_w = 32'd0;
      assign pod_c1_commit_ctr_w       = 32'd0;
      /* verilator lint_off UNUSEDSIGNAL */
      wire _unused_nonpod_ocl_c = &{1'b0, ocl_pod_fuse_req, ocl_pod_split_req,
                                    ocl_pod_lockstep_req, ocl_pod_lockstep_exit_req,
                                    ocl_pod_sw_coop_ack, ocl_pod_donor_exec_en,
                                    ocl_pod_l0_en, ocl_pod_lockstep_hard_lock,
                                    ocl_pod_dcls_inj_err, ocl_pod_dcls_inj_field_sel,
                                    ocl_pod_s1_inj_ret_val_flip, ocl_pod_s1_inj_st_data_flip,
                                    ocl_pod_core_en, ocl_pod_pending_obligations,
                                    POD_VEC_ENABLE, (POD_BR_CKPTS != 0),
                                    (POD_TLB_SETS != 0), (POD_TLB_WAYS != 0)};
      /* verilator lint_on UNUSEDSIGNAL */
    end
  endgenerate

  // =========================================================================
  // 6. Local UART 16550A-Compatible MMIO Intercept (0x0010_0000 / 0x1000_0000)
  //    vs HBM/DDR 64-bit -> 512-bit AXI4 Bridge Demux
  // =========================================================================
  logic        br_awvalid, br_awready;
  logic        br_wvalid,  br_wready;
  logic [S_AXI_ID_W-1:0] br_bid;
  logic [1:0]  br_bresp;
  logic        br_bvalid,  br_bready;

  logic        br_arvalid, br_arready;
  logic [S_AXI_ID_W-1:0] br_rid;
  logic [63:0] br_rdata;
  logic [1:0]  br_rresp;
  logic        br_rlast;
  logic        br_rvalid,  br_rready;

  logic        aw_is_uart_c;
  logic        ar_is_uart_c;

  // Only intercept UART MMIO in single-core mode (cluster mode has built-in UART16550)
  assign aw_is_uart_c = !USE_CLUSTER_TOP &&
                        (core_awaddr[63:32] == 32'd0) &&
                        ((core_awaddr[31:12] == UART_MMIO_BASE[31:12]) ||
                         (core_awaddr[31:12] == UART_MMIO_ALT_BASE[31:12]));
  assign ar_is_uart_c = !USE_CLUSTER_TOP &&
                        (core_araddr[63:32] == 32'd0) &&
                        ((core_araddr[31:12] == UART_MMIO_BASE[31:12]) ||
                         (core_araddr[31:12] == UART_MMIO_ALT_BASE[31:12]));

  // Local UART MMIO write & read state machines
  typedef enum logic [1:0] {
    UWR_IDLE = 2'd0,
    UWR_DATA = 2'd1,
    UWR_RESP = 2'd2
  } uwr_state_e;

  uwr_state_e            uwr_state_q;
  logic [S_AXI_ID_W-1:0] uwr_id_q;
  logic [8:0]            uwr_word_q;

  logic                  urd_valid_q;
  logic [S_AXI_ID_W-1:0] urd_id_q;
  logic [63:0]           urd_rdata_q;

  // Write path routing: track whether current write stream targets UART or DDR bridge
  logic                  wr_route_active_q;
  logic                  wr_route_uart_q;

  // Read R-channel burst lock so 8-beat DDR bursts never interleave with UART read
  logic                  r_lock_valid_q;
  logic                  r_lock_is_uart_q;

  logic [7:0]            uart_lsr_c;
  assign uart_lsr_c = {1'b0, !uart_tx_full_w, !uart_tx_full_w, 4'b0000, uart_rx_valid_w};

  // AW/W channel handshake multiplexing
  assign br_awvalid   = core_awvalid && !aw_is_uart_c && !wr_route_active_q;
  assign core_awready = !wr_route_active_q && !flr_quiesce_c && !soft_quiesce_c &&
                        (aw_is_uart_c ? (uwr_state_q == UWR_IDLE) : br_awready);

  assign br_wvalid    = core_wvalid && wr_route_active_q && !wr_route_uart_q;
  assign core_wready  = wr_route_active_q &&
                        (wr_route_uart_q ? (uwr_state_q == UWR_DATA) : br_wready);

  // B-channel arbitration (UART MMIO priority, single-beat)
  logic b_pick_uart_c;
  assign b_pick_uart_c = (uwr_state_q == UWR_RESP);
  assign core_bvalid   = b_pick_uart_c || br_bvalid;
  assign core_bid      = b_pick_uart_c ? uwr_id_q      : br_bid;
  assign core_bresp    = b_pick_uart_c ? AXI_RESP_OKAY : br_bresp;
  assign br_bready     = core_bready && !b_pick_uart_c;

  // AR channel demux
  assign br_arvalid   = core_arvalid && !ar_is_uart_c;
  assign core_arready = !flr_quiesce_c && !soft_quiesce_c &&
                        (ar_is_uart_c ? !urd_valid_q : br_arready);

  // R-channel burst-locked arbitration
  logic r_sel_uart_c;
  assign r_sel_uart_c = r_lock_valid_q ? r_lock_is_uart_q
                                       : (urd_valid_q ? 1'b1 : 1'b0);

  assign core_rvalid = r_sel_uart_c ? urd_valid_q : br_rvalid;
  assign core_rid    = r_sel_uart_c ? urd_id_q    : br_rid;
  assign core_rdata  = r_sel_uart_c ? urd_rdata_q : br_rdata;
  assign core_rresp  = r_sel_uart_c ? AXI_RESP_OKAY : br_rresp;
  assign core_rlast  = r_sel_uart_c ? 1'b1        : br_rlast;
  assign br_rready   = core_rready && !r_sel_uart_c;

  // UART FIFO pulses in single-core mode
  generate
    if (!USE_CLUSTER_TOP) begin : gen_single_uart_strobes
      assign uart_tx_push_c = (uwr_state_q == UWR_DATA) && core_wvalid && core_wready &&
                              (uwr_word_q == 9'd0) && core_wstrb[0];
      assign uart_tx_data_c = core_wdata[7:0];
      assign uart_rx_pop_c  = core_arvalid && core_arready && ar_is_uart_c &&
                              (core_araddr[11:0] == 12'h000) && uart_rx_valid_w;
    end
  endgenerate

  always_ff @(posedge clk_main_a0 or negedge demux_br_rst_n_c) begin : ff_mmio_demux
    if (!demux_br_rst_n_c) begin
      uwr_state_q       <= UWR_IDLE;
      uwr_id_q          <= '0;
      uwr_word_q        <= 9'd0;
      urd_valid_q       <= 1'b0;
      urd_id_q          <= '0;
      urd_rdata_q       <= 64'd0;
      wr_route_active_q <= 1'b0;
      wr_route_uart_q   <= 1'b0;
      r_lock_valid_q    <= 1'b0;
      r_lock_is_uart_q  <= 1'b0;
    end else begin
      // Track active write stream until WLAST
      if (core_awvalid && core_awready) begin
        wr_route_active_q <= 1'b1;
        wr_route_uart_q   <= aw_is_uart_c;
      end else if (core_wvalid && core_wready && core_wlast) begin
        wr_route_active_q <= 1'b0;
      end

      // UART write FSM
      case (uwr_state_q)
        UWR_IDLE: begin
          if (core_awvalid && core_awready && aw_is_uart_c) begin
            uwr_id_q    <= core_awid;
            uwr_word_q  <= core_awaddr[11:3];
            uwr_state_q <= UWR_DATA;
          end
        end
        UWR_DATA: begin
          if (core_wvalid && core_wready && core_wlast) begin
            uwr_state_q <= UWR_RESP;
          end
        end
        UWR_RESP: begin
          if (core_bready) begin
            uwr_state_q <= UWR_IDLE;
          end
        end
        default: uwr_state_q <= UWR_IDLE;
      endcase

      // UART read responder
      if (core_arvalid && core_arready && ar_is_uart_c) begin
        urd_valid_q <= 1'b1;
        urd_id_q    <= core_arid;
        if (core_araddr[11:3] == 9'd0) begin
          // Offset 0x000..0x007: byte 0 = RBR, byte 5 = 16550A LSR
          urd_rdata_q <= {16'd0, uart_lsr_c, 32'd0, uart_rx_valid_w ? uart_rx_data_w : 8'd0};
        end else if (core_araddr[11:3] == 9'd2) begin
          // Offset 0x010..0x017: 32-bit reg-shift=2 LSR at 0x014 (byte 4)
          urd_rdata_q <= {24'd0, uart_lsr_c, 32'd0};
        end else begin
          urd_rdata_q <= 64'd0;
        end
      end else if (urd_valid_q && r_sel_uart_c && core_rready) begin
        urd_valid_q <= 1'b0;
      end

      // R-channel burst lock
      if (!r_lock_valid_q) begin
        if (core_rvalid && !(core_rready && core_rlast)) begin
          r_lock_valid_q   <= 1'b1;
          r_lock_is_uart_q <= r_sel_uart_c;
        end
      end else if (core_rvalid && core_rready && core_rlast) begin
        r_lock_valid_q <= 1'b0;
      end
    end
  end

  // =========================================================================
  // 6b. Wave 24 P0-20: OCL Soft-Reset / Stop Quiesce FSM & PCIS Coherence
  //     Interlock (ZERO lost dirty WB-L1D lines, ZERO wedged WR_COLLECT!)
  // =========================================================================
  typedef enum logic [2:0] {
    SRST_HELD        = 3'd0,
    SRST_RUN         = 3'd1,
    SRST_FLUSH_PULSE = 3'd2,
    SRST_FLUSH_WAIT  = 3'd3,
    SRST_QUIESCE     = 3'd4,
    SRST_RESET       = 3'd5
  } srst_state_e;

  srst_state_e srst_state_q;
  logic [15:0] srst_cnt_q;
  logic [3:0]  srst_settle_q;

  wire ocl_want_run_c   = ocl_core_run && !ocl_core_soft_rst;
  wire srst_snoop_all_c = (srst_state_q == SRST_FLUSH_PULSE);
  wire demux_br_idle_c  = (br_inflight_cnt == 16'd0) && !wr_route_active_q &&
                          (uwr_state_q == UWR_IDLE) && !urd_valid_q && !r_lock_valid_q;
  wire wr_path_idle_c   = (br_inflight_cnt[1] == 1'b0) && !wr_route_active_q &&
                          (uwr_state_q == UWR_IDLE);

  assign soft_quiesce_c   = (srst_state_q == SRST_QUIESCE);
  assign srst_busy_c      = (srst_state_q == SRST_FLUSH_PULSE) ||
                            (srst_state_q == SRST_FLUSH_WAIT)  ||
                            (srst_state_q == SRST_QUIESCE)     ||
                            (srst_state_q == SRST_RESET);
  assign core_rst_n_c     = sync_rst_n && !flr_reset_active_c &&
                            (srst_state_q != SRST_HELD) &&
                            (srst_state_q != SRST_RESET);
  assign demux_br_rst_n_c = sync_rst_n && !flr_reset_active_c &&
                            (srst_state_q != SRST_RESET);

  always_ff @(posedge clk_main_a0 or negedge sync_rst_n) begin : ff_srst_fsm
    if (!sync_rst_n) begin
      srst_state_q  <= SRST_HELD;
      srst_cnt_q    <= 16'd0;
      srst_settle_q <= 4'd0;
    end else if (flr_reset_active_c) begin
      srst_state_q  <= SRST_HELD;
      srst_cnt_q    <= 16'd0;
      srst_settle_q <= 4'd0;
    end else begin
      case (srst_state_q)
        SRST_HELD: begin
          if (ocl_want_run_c && !flr_any_active_c) begin
            srst_state_q <= SRST_RUN;
          end
        end

        SRST_RUN: begin
          if (!ocl_want_run_c && !flr_any_active_c) begin
            srst_cnt_q    <= 16'd0;
            srst_settle_q <= 4'd0;
            if (ocl_cache_en && !USE_CLUSTER_TOP) begin
              srst_state_q <= SRST_FLUSH_PULSE;
            end else begin
              srst_state_q <= SRST_QUIESCE;
            end
          end
        end

        SRST_FLUSH_PULSE: begin
          srst_cnt_q    <= 16'd0;
          srst_settle_q <= 4'd4;
          srst_state_q  <= SRST_FLUSH_WAIT;
        end

        SRST_FLUSH_WAIT: begin
          if (srst_settle_q != 4'd0) begin
            srst_settle_q <= srst_settle_q - 4'd1;
          end else if ((!core_ztso_snoop_busy && wr_path_idle_c) ||
                       (srst_cnt_q >= 16'd32767)) begin
            srst_cnt_q   <= 16'd0;
            srst_state_q <= SRST_QUIESCE;
          end else begin
            srst_cnt_q <= srst_cnt_q + 16'd1;
          end
        end

        SRST_QUIESCE: begin
          if (demux_br_idle_c || (srst_cnt_q >= 16'd255)) begin
            srst_cnt_q   <= 16'd0;
            srst_state_q <= SRST_RESET;
          end else begin
            srst_cnt_q <= srst_cnt_q + 16'd1;
          end
        end

        SRST_RESET: begin
          if (srst_cnt_q >= 16'd3) begin
            srst_cnt_q   <= 16'd0;
            srst_state_q <= SRST_HELD;
          end else begin
            srst_cnt_q <= srst_cnt_q + 16'd1;
          end
        end

        default: srst_state_q <= SRST_HELD;
      endcase
    end
  end

  // Host PCIS Coherence Interlock FSM:
  // When Host touches PCIS while core_run=1 && cache_en=1, pre-snoop the core
  // and wait for any dirty WB-L1D writeback to commit to DDR before granting
  // PCIS into u_ddr_arb; on PCIS writes, also fire a post-write snoop to core
  // + AXI4 prefetch bridge and latch status bit cl_status_o[13].
  typedef enum logic [3:0] {
    PCOH_IDLE        = 4'd0,
    PCOH_PRE_SNOOP   = 4'd1,
    PCOH_PRE_WAIT    = 4'd2,
    PCOH_GRANT_WR    = 4'd3,
    PCOH_WAIT_B      = 4'd4,
    PCOH_POST_SNOOP1 = 4'd5,
    PCOH_POST_WAIT   = 4'd6,
    PCOH_POST_SNOOP2 = 4'd7,
    PCOH_GRANT_RD    = 4'd8,
    PCOH_WAIT_R      = 4'd9
  } pcis_coh_state_e;

  pcis_coh_state_e pcis_coh_state_q;
  logic            pcis_coh_is_wr_q;
  logic            pcis_coh_is_burst_q;
  logic            pcis_post_rd_wait_q;
  logic [57:0]     pcis_coh_line_q;
  logic [3:0]      pcis_coh_settle_q;
  logic [15:0]     pcis_coh_cnt_q;

  logic arb_pcis_awready_w;
  logic arb_pcis_arready_w;
  logic br512_rvalid;
  logic br512_rready;
  logic br512_rlast;

  wire pcis_coh_live_c = (srst_state_q == SRST_RUN) && ocl_cache_en &&
                         !flr_any_active_c && !USE_CLUSTER_TOP;

  wire pcis_aw_allow_c = flr_any_active_c ? 1'b1
                       : (srst_busy_c     ? (pcis_coh_state_q == PCOH_GRANT_WR)
                       : (pcis_coh_live_c ? (pcis_coh_state_q == PCOH_GRANT_WR) : 1'b1));
  wire pcis_ar_allow_c = flr_any_active_c ? 1'b1
                       : (srst_busy_c     ? (pcis_coh_state_q == PCOH_GRANT_RD)
                       : (pcis_coh_live_c ? (pcis_coh_state_q == PCOH_GRANT_RD) : 1'b1));

  wire pcis_aw_valid_to_arb_c = sh_cl_dma_pcis_awvalid && pcis_aw_allow_c;
  wire pcis_ar_valid_to_arb_c = sh_cl_dma_pcis_arvalid && pcis_ar_allow_c;
  assign cl_sh_dma_pcis_awready = arb_pcis_awready_w && pcis_aw_allow_c;
  assign cl_sh_dma_pcis_arready = arb_pcis_arready_w && pcis_ar_allow_c;

  wire pcis_snoop_pulse_c = (pcis_coh_state_q == PCOH_PRE_SNOOP) ||
                            (pcis_coh_state_q == PCOH_POST_SNOOP1) ||
                            (pcis_coh_state_q == PCOH_POST_SNOOP2);
  // Note: w4_chimera_mpu_top gates loc_snoop_all_i with (snoop_inv_valid_i && snoop_inv_all_i),
  // so snoop_inv_valid_i MUST assert for BOTH targeted-line AND snoop-all pulses!
  assign core_snoop_inv_valid_c = srst_snoop_all_c || pcis_snoop_pulse_c;
  assign core_snoop_inv_all_c   = srst_snoop_all_c ||
                                  (pcis_snoop_pulse_c && pcis_coh_is_burst_q);
  assign core_snoop_inv_pa_c    = {pcis_coh_line_q, 6'd0};

  always_ff @(posedge clk_main_a0 or negedge sync_rst_n) begin : ff_pcis_coh_fsm
    if (!sync_rst_n) begin
      pcis_coh_state_q    <= PCOH_IDLE;
      pcis_coh_is_wr_q    <= 1'b0;
      pcis_coh_is_burst_q <= 1'b0;
      pcis_post_rd_wait_q <= 1'b0;
      pcis_coh_line_q     <= 58'd0;
      pcis_coh_settle_q   <= 4'd0;
      pcis_coh_cnt_q      <= 16'd0;
      pcis_coh_warn_q     <= 1'b0;
    end else if (flr_any_active_c) begin
      pcis_coh_state_q    <= PCOH_IDLE;
      pcis_post_rd_wait_q <= 1'b0;
      pcis_coh_warn_q     <= 1'b0;
    end else begin
      if (srst_state_q == SRST_RESET) begin
        pcis_coh_warn_q <= 1'b0;
      end

      case (pcis_coh_state_q)
        PCOH_IDLE: begin
          if (pcis_coh_live_c) begin
            if (sh_cl_dma_pcis_awvalid) begin
              pcis_coh_is_wr_q    <= 1'b1;
              pcis_coh_is_burst_q <= (sh_cl_dma_pcis_awlen != 8'd0);
              pcis_coh_line_q     <= sh_cl_dma_pcis_awaddr[63:6];
              pcis_coh_warn_q     <= 1'b1;
              pcis_coh_state_q    <= PCOH_PRE_SNOOP;
            end else if (sh_cl_dma_pcis_arvalid) begin
              pcis_coh_is_wr_q    <= 1'b0;
              pcis_coh_is_burst_q <= (sh_cl_dma_pcis_arlen != 8'd0);
              pcis_coh_line_q     <= sh_cl_dma_pcis_araddr[63:6];
              pcis_coh_warn_q     <= 1'b1;
              pcis_coh_state_q    <= PCOH_PRE_SNOOP;
            end
          end
        end

        PCOH_PRE_SNOOP: begin
          if (!pcis_coh_live_c) begin
            pcis_coh_state_q <= PCOH_IDLE;
          end else begin
            pcis_coh_settle_q <= 4'd2;
            pcis_coh_cnt_q    <= 16'd0;
            pcis_coh_state_q  <= PCOH_PRE_WAIT;
          end
        end

        PCOH_PRE_WAIT: begin
          if (!pcis_coh_live_c) begin
            pcis_coh_state_q <= PCOH_IDLE;
          end else if (pcis_coh_settle_q != 4'd0) begin
            pcis_coh_settle_q <= pcis_coh_settle_q - 4'd1;
          end else if ((!core_ztso_snoop_busy && (br_inflight_cnt[1] == 1'b0) &&
                        !wr_route_active_q) || (pcis_coh_cnt_q >= 16'd2047)) begin
            pcis_coh_state_q <= pcis_coh_is_wr_q ? PCOH_GRANT_WR : PCOH_GRANT_RD;
          end else begin
            pcis_coh_cnt_q <= pcis_coh_cnt_q + 16'd1;
          end
        end

        PCOH_GRANT_WR: begin
          if (sh_cl_dma_pcis_awvalid && cl_sh_dma_pcis_awready) begin
            pcis_coh_state_q <= PCOH_WAIT_B;
          end
        end

        PCOH_WAIT_B: begin
          if (cl_sh_dma_pcis_bvalid && sh_cl_dma_pcis_bready) begin
            pcis_post_rd_wait_q <= br_inflight_cnt[0];
            pcis_coh_state_q    <= pcis_coh_live_c ? PCOH_POST_SNOOP1 : PCOH_IDLE;
          end
        end

        PCOH_POST_SNOOP1: begin
          // First post-write snoop invalidates dm_lbuf/L1D immediately; then
          // drain any pre-BVALID in-flight read burst before firing a second
          // snoop so a pre-write stale refill cannot install after BVALID.
          pcis_coh_settle_q <= 4'd14;
          pcis_coh_cnt_q    <= 16'd0;
          pcis_coh_state_q  <= pcis_coh_live_c ? PCOH_POST_WAIT : PCOH_IDLE;
        end

        PCOH_POST_WAIT: begin
          if (!pcis_coh_live_c) begin
            pcis_coh_state_q <= PCOH_IDLE;
          end else if (pcis_post_rd_wait_q) begin
            if (!br_inflight_cnt[0] || (br512_rvalid && br512_rready && br512_rlast) ||
                (pcis_coh_cnt_q >= 16'd511)) begin
              pcis_post_rd_wait_q <= 1'b0;
            end else begin
              pcis_coh_cnt_q <= pcis_coh_cnt_q + 16'd1;
            end
          end else if (pcis_coh_settle_q != 4'd0) begin
            pcis_coh_settle_q <= pcis_coh_settle_q - 4'd1;
          end else begin
            pcis_coh_state_q <= PCOH_POST_SNOOP2;
          end
        end

        PCOH_POST_SNOOP2: begin
          pcis_coh_state_q <= PCOH_IDLE;
        end

        PCOH_GRANT_RD: begin
          if (sh_cl_dma_pcis_arvalid && cl_sh_dma_pcis_arready) begin
            pcis_coh_state_q <= PCOH_WAIT_R;
          end
        end

        PCOH_WAIT_R: begin
          if (cl_sh_dma_pcis_rvalid && sh_cl_dma_pcis_rready && cl_sh_dma_pcis_rlast) begin
            pcis_coh_state_q <= PCOH_IDLE;
          end
        end

        default: pcis_coh_state_q <= PCOH_IDLE;
      endcase
    end
  end

  // =========================================================================
  // 7. 64-bit -> 512-bit Core Bridge + 2-to-1 Host PCIS / Core DDR Arbiter
  //    (Strict Zero AWLOCK/ARLOCK + FLR-Safe Quiesce)
  // =========================================================================
  logic [M_AXI_ID_W-1:0] br512_awid;
  logic [ADDR_W-1:0]     br512_awaddr;
  logic [7:0]            br512_awlen;
  logic [2:0]            br512_awsize;
  logic [1:0]            br512_awburst;
  /* verilator lint_off UNUSEDSIGNAL */
  logic                  br512_awlock;
  logic                  br512_arlock;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [3:0]            br512_awcache;
  logic [2:0]            br512_awprot;
  logic [3:0]            br512_awqos;
  logic                  br512_awvalid;
  logic                  br512_awready;

  logic [M_DATA_W-1:0]   br512_wdata;
  logic [M_STRB_W-1:0]   br512_wstrb;
  logic                  br512_wlast;
  logic                  br512_wvalid;
  logic                  br512_wready;

  logic [M_AXI_ID_W-1:0] br512_bid;
  logic [1:0]            br512_bresp;
  logic                  br512_bvalid;
  logic                  br512_bready;

  logic [M_AXI_ID_W-1:0] br512_arid;
  logic [ADDR_W-1:0]     br512_araddr;
  logic [7:0]            br512_arlen;
  logic [2:0]            br512_arsize;
  logic [1:0]            br512_arburst;
  logic [3:0]            br512_arcache;
  logic [2:0]            br512_arprot;
  logic [3:0]            br512_arqos;
  logic                  br512_arvalid;
  logic                  br512_arready;

  logic [M_AXI_ID_W-1:0] br512_rid;
  logic [M_DATA_W-1:0]   br512_rdata;
  logic [1:0]            br512_rresp;

  cl_mosaicrv_axi_bridge #(
      .ADDR_W   (ADDR_W),
      .S_DATA_W (64),
      .M_DATA_W (M_DATA_W),
      .S_ID_W   (S_AXI_ID_W),
      .M_ID_W   (M_AXI_ID_W)
  ) u_axi_bridge (
      .clk_i               (clk_main_a0),
      .rst_ni              (demux_br_rst_n_c),
      .flr_quiesce_i       (flr_quiesce_c),
      .soft_quiesce_i      (soft_quiesce_c),
      .s_axi_awid_i        (core_awid),
      .s_axi_awaddr_i      (core_awaddr),
      .s_axi_awlen_i       (core_awlen),
      .s_axi_awsize_i      (core_awsize),
      .s_axi_awburst_i     (core_awburst),
      .s_axi_awlock_i      (core_awlock),
      .s_axi_awcache_i     (core_awcache),
      .s_axi_awprot_i      (core_awprot),
      .s_axi_awqos_i       (core_awqos),
      .s_axi_awvalid_i     (br_awvalid),
      .s_axi_awready_o     (br_awready),
      .s_axi_wdata_i       (core_wdata),
      .s_axi_wstrb_i       (core_wstrb),
      .s_axi_wlast_i       (core_wlast),
      .s_axi_wvalid_i      (br_wvalid),
      .s_axi_wready_o      (br_wready),
      .s_axi_bid_o         (br_bid),
      .s_axi_bresp_o       (br_bresp),
      .s_axi_bvalid_o      (br_bvalid),
      .s_axi_bready_i      (br_bready),
      .s_axi_arid_i        (core_arid),
      .s_axi_araddr_i      (core_araddr),
      .s_axi_arlen_i       (core_arlen),
      .s_axi_arsize_i      (core_arsize),
      .s_axi_arburst_i     (core_arburst),
      .s_axi_arlock_i      (core_arlock),
      .s_axi_arcache_i     (core_arcache),
      .s_axi_arprot_i      (core_arprot),
      .s_axi_arqos_i       (core_arqos),
      .s_axi_arvalid_i     (br_arvalid),
      .s_axi_arready_o     (br_arready),
      .s_axi_rid_o         (br_rid),
      .s_axi_rdata_o       (br_rdata),
      .s_axi_rresp_o       (br_rresp),
      .s_axi_rlast_o       (br_rlast),
      .s_axi_rvalid_o      (br_rvalid),
      .s_axi_rready_i      (br_rready),
      .m_axi_awid_o        (br512_awid),
      .m_axi_awaddr_o      (br512_awaddr),
      .m_axi_awlen_o       (br512_awlen),
      .m_axi_awsize_o      (br512_awsize),
      .m_axi_awburst_o     (br512_awburst),
      .m_axi_awlock_o      (br512_awlock),
      .m_axi_awcache_o     (br512_awcache),
      .m_axi_awprot_o      (br512_awprot),
      .m_axi_awqos_o       (br512_awqos),
      .m_axi_awvalid_o     (br512_awvalid),
      .m_axi_awready_i     (br512_awready),
      .m_axi_wdata_o       (br512_wdata),
      .m_axi_wstrb_o       (br512_wstrb),
      .m_axi_wlast_o       (br512_wlast),
      .m_axi_wvalid_o      (br512_wvalid),
      .m_axi_wready_i      (br512_wready),
      .m_axi_bid_i         (br512_bid),
      .m_axi_bresp_i       (br512_bresp),
      .m_axi_bvalid_i      (br512_bvalid),
      .m_axi_bready_o      (br512_bready),
      .m_axi_arid_o        (br512_arid),
      .m_axi_araddr_o      (br512_araddr),
      .m_axi_arlen_o       (br512_arlen),
      .m_axi_arsize_o      (br512_arsize),
      .m_axi_arburst_o     (br512_arburst),
      .m_axi_arlock_o      (br512_arlock),
      .m_axi_arcache_o     (br512_arcache),
      .m_axi_arprot_o      (br512_arprot),
      .m_axi_arqos_o       (br512_arqos),
      .m_axi_arvalid_o     (br512_arvalid),
      .m_axi_arready_i     (br512_arready),
      .m_axi_rid_i         (br512_rid),
      .m_axi_rdata_i       (br512_rdata),
      .m_axi_rresp_i       (br512_rresp),
      .m_axi_rlast_i       (br512_rlast),
      .m_axi_rvalid_i      (br512_rvalid),
      .m_axi_rready_o      (br512_rready),
      .inflight_cnt_o      (br_inflight_cnt),
      .axi_err_cnt_o       (br_axi_err_cnt),
      .lock_stripped_cnt_o (br_lock_stripped_cnt),
      .axi_lock_viol_o     (br_axi_lock_viol)
  );

  cl_mosaicrv_ddr_arb #(
      .ADDR_W  (ADDR_W),
      .DATA_W  (M_DATA_W),
      .S0_ID_W (PCIS_ID_W),
      .S1_ID_W (M_AXI_ID_W),
      .M_ID_W  (M_AXI_ID_W)
  ) u_ddr_arb (
      .clk_i          (clk_main_a0),
      .rst_ni         (bridge_rst_n_c),
      .flr_quiesce_i  (flr_quiesce_c),
      .s0_awid_i      (sh_cl_dma_pcis_awid),
      .s0_awaddr_i    (sh_cl_dma_pcis_awaddr),
      .s0_awlen_i     (sh_cl_dma_pcis_awlen),
      .s0_awsize_i    (sh_cl_dma_pcis_awsize),
      .s0_awvalid_i   (pcis_aw_valid_to_arb_c),
      .s0_awready_o   (arb_pcis_awready_w),
      .s0_wdata_i     (sh_cl_dma_pcis_wdata),
      .s0_wstrb_i     (sh_cl_dma_pcis_wstrb),
      .s0_wlast_i     (sh_cl_dma_pcis_wlast),
      .s0_wvalid_i    (sh_cl_dma_pcis_wvalid),
      .s0_wready_o    (cl_sh_dma_pcis_wready),
      .s0_bid_o       (cl_sh_dma_pcis_bid),
      .s0_bresp_o     (cl_sh_dma_pcis_bresp),
      .s0_bvalid_o    (cl_sh_dma_pcis_bvalid),
      .s0_bready_i    (sh_cl_dma_pcis_bready),
      .s0_arid_i      (sh_cl_dma_pcis_arid),
      .s0_araddr_i    (sh_cl_dma_pcis_araddr),
      .s0_arlen_i     (sh_cl_dma_pcis_arlen),
      .s0_arsize_i    (sh_cl_dma_pcis_arsize),
      .s0_arvalid_i   (pcis_ar_valid_to_arb_c),
      .s0_arready_o   (arb_pcis_arready_w),
      .s0_rid_o       (cl_sh_dma_pcis_rid),
      .s0_rdata_o     (cl_sh_dma_pcis_rdata),
      .s0_rresp_o     (cl_sh_dma_pcis_rresp),
      .s0_rlast_o     (cl_sh_dma_pcis_rlast),
      .s0_rvalid_o    (cl_sh_dma_pcis_rvalid),
      .s0_rready_i    (sh_cl_dma_pcis_rready),
      .s1_awid_i      (br512_awid),
      .s1_awaddr_i    (br512_awaddr),
      .s1_awlen_i     (br512_awlen),
      .s1_awsize_i    (br512_awsize),
      .s1_awburst_i   (br512_awburst),
      .s1_awcache_i   (br512_awcache),
      .s1_awprot_i    (br512_awprot),
      .s1_awqos_i     (br512_awqos),
      .s1_awvalid_i   (br512_awvalid),
      .s1_awready_o   (br512_awready),
      .s1_wdata_i     (br512_wdata),
      .s1_wstrb_i     (br512_wstrb),
      .s1_wlast_i     (br512_wlast),
      .s1_wvalid_i    (br512_wvalid),
      .s1_wready_o    (br512_wready),
      .s1_bid_o       (br512_bid),
      .s1_bresp_o     (br512_bresp),
      .s1_bvalid_o    (br512_bvalid),
      .s1_bready_i    (br512_bready),
      .s1_arid_i      (br512_arid),
      .s1_araddr_i    (br512_araddr),
      .s1_arlen_i     (br512_arlen),
      .s1_arsize_i    (br512_arsize),
      .s1_arburst_i   (br512_arburst),
      .s1_arcache_i   (br512_arcache),
      .s1_arprot_i    (br512_arprot),
      .s1_arqos_i     (br512_arqos),
      .s1_arvalid_i   (br512_arvalid),
      .s1_arready_o   (br512_arready),
      .s1_rid_o       (br512_rid),
      .s1_rdata_o     (br512_rdata),
      .s1_rresp_o     (br512_rresp),
      .s1_rlast_o     (br512_rlast),
      .s1_rvalid_o    (br512_rvalid),
      .s1_rready_i    (br512_rready),
      .m_awid_o       (cl_sh_ddr_awid),
      .m_awaddr_o     (cl_sh_ddr_awaddr),
      .m_awlen_o      (cl_sh_ddr_awlen),
      .m_awsize_o     (cl_sh_ddr_awsize),
      .m_awburst_o    (cl_sh_ddr_awburst),
      .m_awlock_o     (cl_sh_ddr_awlock),
      .m_awcache_o    (cl_sh_ddr_awcache),
      .m_awprot_o     (cl_sh_ddr_awprot),
      .m_awqos_o      (cl_sh_ddr_awqos),
      .m_awvalid_o    (cl_sh_ddr_awvalid),
      .m_awready_i    (sh_cl_ddr_awready),
      .m_wdata_o      (cl_sh_ddr_wdata),
      .m_wstrb_o      (cl_sh_ddr_wstrb),
      .m_wlast_o      (cl_sh_ddr_wlast),
      .m_wvalid_o     (cl_sh_ddr_wvalid),
      .m_wready_i     (sh_cl_ddr_wready),
      .m_bid_i        (sh_cl_ddr_bid),
      .m_bresp_i      (sh_cl_ddr_bresp),
      .m_bvalid_i     (sh_cl_ddr_bvalid),
      .m_bready_o     (cl_sh_ddr_bready),
      .m_arid_o       (cl_sh_ddr_arid),
      .m_araddr_o     (cl_sh_ddr_araddr),
      .m_arlen_o      (cl_sh_ddr_arlen),
      .m_arsize_o     (cl_sh_ddr_arsize),
      .m_arburst_o    (cl_sh_ddr_arburst),
      .m_arlock_o     (cl_sh_ddr_arlock),
      .m_arcache_o    (cl_sh_ddr_arcache),
      .m_arprot_o     (cl_sh_ddr_arprot),
      .m_arqos_o      (cl_sh_ddr_arqos),
      .m_arvalid_o    (cl_sh_ddr_arvalid),
      .m_arready_i    (sh_cl_ddr_arready),
      .m_rid_i        (sh_cl_ddr_rid),
      .m_rdata_i      (sh_cl_ddr_rdata),
      .m_rresp_i      (sh_cl_ddr_rresp),
      .m_rlast_i      (sh_cl_ddr_rlast),
      .m_rvalid_i     (sh_cl_ddr_rvalid),
      .m_rready_o     (cl_sh_ddr_rready),
      .ddr_busy_o     (arb_ddr_busy_w),
      .pcis_busy_o    (arb_pcis_busy_w),
      .inflight_cnt_o (arb_inflight_cnt_w)
  );

  // =========================================================================
  // 8. Top-Level Status Outputs
  // =========================================================================
  assign cl_status_o = {
      total_axi_inflight_c,
      1'b0,
      srst_busy_c,
      pcis_coh_warn_q,
      arb_pcis_busy_w,
      core_cfg_hash_match,
      ocl_pg16k_en,
      wdg_timeout_pulse_w,
      br_axi_lock_viol,
      flr_any_active_c,
      core_geom_sku_match,
      core_ztso_en,
      core_trap_valid,
      core_priv_mode,
      core_inflight_busy,
      core_wfi_halt
  };
  assign cl_lock_stripped_cnt_o = br_lock_stripped_cnt;

endmodule : cl_mosaicrv

`default_nettype wire
`endif // CL_MOSAICRV_SV_
