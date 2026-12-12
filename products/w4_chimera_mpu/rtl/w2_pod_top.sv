// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// w2_pod_top.sv -- Canonical MosaicRV W2 Pod Top (`2xW1 <-> 1xW2 <-> D=2 DCLS`,
//                  BASE_WIDTH=1, Product ID 0x57325044 "W2PD").
//
// Embedded MCU recursive pairwise morphic Pod assembling ONLY canonical RTL:
//   1. 2x lean `w1_chimera_mcu_top` slices (`VPU_EN=0`, `EXTERNAL_VPU_EN=1`,
//      `NANO_EN=1`, `NANO_UOC_ENTRIES=0`, `TCM_EN=0`) providing RV64IMCB+Zicsr
//      with symmetric swappable RV <-> Chimera-Nano concurrency (`<= 95 kGE`).
//   2. 1x SHARED `mosaic_pod_shared_vpu` (`1x128b` `VLEN=128` `mosaic_vpu_pipe128`,
//      `VEC_FP64_MODE=0` default TRAP) serving BOTH Slice 0 & Slice 1 with
//      strictly isolated per-slice VRF banks & VCSRs (~50% VPU area reduction
//      vs duplicating 2x dedicated VPUs, formally proved in SBY!).
//   3. 1x `mosaic_tile_l0_pod_coh` (`4K+4K <-> 8K` coherent 1RW Tile-L0:
//      2x4 KiB private with SWMR snoop invalidations in SPLIT <-> 1x8 KiB
//      2-bank pa[6]-interleaved unified in FUSED <-> isolated in LOCKSTEP).
//   4. 1x `mosaic_trimode_dcls_ctrl` (Hamming(7,4) d_H>=3 Tri-Mode FSM,
//      D=2 temporal skew staggered resets & responses, pre-publication
//      external store clamp with `dcls_escaped_stores_o == 0`, online BIST).
//
// Zero `$dlatch`, zero `$div`/`$mod`, Verilator `-Wall` and `slang-tidy` clean.
// ============================================================================

`ifndef W2_POD_TOP_SV_
`define W2_POD_TOP_SV_

`default_nettype none

module w2_pod_top #(
    parameter logic [31:0] PRODUCT_ID           = 32'h5732_5044, // ASCII "W2PD"
    parameter logic [63:0] CORE0_RESET_PC       = 64'h0000_0000_8000_0000,
    parameter logic [63:0] CORE1_RESET_PC       = 64'h0000_0000_8000_0000,
    parameter int unsigned BASE_WIDTH           = 1,
    parameter int unsigned DCLS_TIME_SKEW       = 2,
    parameter int unsigned VEC_FP64_MODE        = 0,    // 0: TRAP (zero FP64 HW); 1: SPLIT_2PHASE
    parameter int unsigned POD_L0_BANK_LINES    = 64,   // 64 x 64B = 4 KiB/bank -> 4K+4K <-> 8K
    parameter bit          USE_ICS55_HARD_SRAM  = 1'b0,
    parameter bit          USE_IHP130_HARD_SRAM = 1'b0,
    parameter bit          ICG_EN               = 1'b1,
    localparam int unsigned XLEN                = 64
) (
    input  logic                 clk_i,
    input  logic                 rst_ni,
    input  logic                 dft_scan_en_i         = 1'b0,

    // --------------------------------------------------- Tri-Mode & DCLS Control
    input  logic                 fuse_req_i            = 1'b0,
    input  logic                 split_req_i           = 1'b0,
    input  logic                 lockstep_req_i        = 1'b0,
    input  logic                 lockstep_exit_req_i   = 1'b0,
    input  logic                 lockstep_hard_lock_i  = 1'b0,
    input  logic                 sw_coop_ack_i         = 1'b1,
    input  logic                 ecc_dbe_i             = 1'b0,
    input  logic                 dcls_selftest_en_i    = 1'b0,
    input  logic                 dcls_inj_err_i        = 1'b0,
    input  logic [2:0]           dcls_inj_field_sel_i  = 3'd0,
    input  logic                 dcls_inj_fsm_seu_i    = 1'b0,
    input  logic                 vpu_dcls_inj_err_i    = 1'b0,

    // --------------------------------------------------- Slice 0 Native I/D Bus
    output logic                 s0_imem_req_valid_o,
    input  logic                 s0_imem_req_ready_i,
    output logic [XLEN-1:0]      s0_imem_req_addr_o,
    input  logic                 s0_imem_rsp_valid_i,
    input  logic [63:0]          s0_imem_rsp_rdata_i,
    input  logic                 s0_imem_rsp_fault_i   = 1'b0,

    output logic                 s0_dmem_req_valid_o,
    input  logic                 s0_dmem_req_ready_i,
    output logic                 s0_dmem_req_we_o,
    output logic [XLEN-1:0]      s0_dmem_req_addr_o,
    output logic [2:0]           s0_dmem_req_size_o,
    output logic [7:0]           s0_dmem_req_wstrb_o,
    output logic [XLEN-1:0]      s0_dmem_req_wdata_o,
    input  logic                 s0_dmem_rsp_valid_i,
    input  logic [XLEN-1:0]      s0_dmem_rsp_rdata_i,
    input  logic                 s0_dmem_rsp_fault_i   = 1'b0,

    // --------------------------------------------------- Slice 1 Native I/D Bus
    output logic                 s1_imem_req_valid_o,
    input  logic                 s1_imem_req_ready_i,
    output logic [XLEN-1:0]      s1_imem_req_addr_o,
    input  logic                 s1_imem_rsp_valid_i,
    input  logic [63:0]          s1_imem_rsp_rdata_i,
    input  logic                 s1_imem_rsp_fault_i   = 1'b0,

    output logic                 s1_dmem_req_valid_o,
    input  logic                 s1_dmem_req_ready_i,
    output logic                 s1_dmem_req_we_o,
    output logic [XLEN-1:0]      s1_dmem_req_addr_o,
    output logic [2:0]           s1_dmem_req_size_o,
    output logic [7:0]           s1_dmem_req_wstrb_o,
    output logic [XLEN-1:0]      s1_dmem_req_wdata_o,
    input  logic                 s1_dmem_rsp_valid_i,
    input  logic [XLEN-1:0]      s1_dmem_rsp_rdata_i,
    input  logic                 s1_dmem_rsp_fault_i   = 1'b0,

    // --------------------------------------------------- Interrupts & Timer
    input  logic [15:0]          pod_irq_vec_i         = 16'd0,
    input  logic [63:0]          pod_mtime_i           = 64'd0,

    // ----------------------------------- Per-Slice Chimera-Nano Control Ports
    input  logic [7:0]           s0_chim_mode_key_i    = 8'd0,
    input  logic                 s0_chim_cfg_valid_i   = 1'b0,
    input  logic [1:0]           s0_chim_cfg_op_i      = 2'd0,
    input  logic [7:0]           s0_chim_cfg_idx_i     = 8'd0,
    input  logic [63:0]          s0_chim_cfg_data_i    = 64'd0,
    input  logic                 s0_chim_xcmd_valid_i  = 1'b0,
    input  logic [2:0]           s0_chim_xcmd_op_i     = 3'd0,
    input  logic [63:0]          s0_chim_xcmd_arg_i    = 64'd0,
    output logic                 s0_chim_active_o,
    output logic [4:0]           s0_chim_cstack_depth_o,

    input  logic [7:0]           s1_chim_mode_key_i    = 8'd0,
    input  logic                 s1_chim_cfg_valid_i   = 1'b0,
    input  logic [1:0]           s1_chim_cfg_op_i      = 2'd0,
    input  logic [7:0]           s1_chim_cfg_idx_i     = 8'd0,
    input  logic [63:0]          s1_chim_cfg_data_i    = 64'd0,
    input  logic                 s1_chim_xcmd_valid_i  = 1'b0,
    input  logic [2:0]           s1_chim_xcmd_op_i     = 3'd0,
    input  logic [63:0]          s1_chim_xcmd_arg_i    = 64'd0,
    output logic                 s1_chim_active_o,
    output logic [4:0]           s1_chim_cstack_depth_o,

    // ------------------------------ Shared VPU Direct VRF Load/Peek (Per-Slice)
    input  logic                 s0_vrf_ext_wr_en_i    = 1'b0,
    input  logic [4:0]           s0_vrf_ext_wr_addr_i  = 5'd0,
    input  logic [127:0]         s0_vrf_ext_wr_data_i  = 128'd0,
    input  logic [4:0]           s0_vrf_ext_rd_addr_i  = 5'd0,
    output logic [127:0]         s0_vrf_ext_rd_data_o,

    input  logic                 s1_vrf_ext_wr_en_i    = 1'b0,
    input  logic [4:0]           s1_vrf_ext_wr_addr_i  = 5'd0,
    input  logic [127:0]         s1_vrf_ext_wr_data_i  = 128'd0,
    input  logic [4:0]           s1_vrf_ext_rd_addr_i  = 5'd0,
    output logic [127:0]         s1_vrf_ext_rd_data_o,

    // ------------------------------- Tile-L0 Coherent Fill / Lookup Sideband
    input  logic                 l0_s0_fill_valid_i    = 1'b0,
    input  logic [63:0]          l0_s0_fill_pa_i       = 64'd0,
    input  logic [511:0]         l0_s0_fill_data_i     = 512'd0,
    input  logic                 l0_s0_lk_valid_i      = 1'b0,
    input  logic [63:0]          l0_s0_lk_pa_i         = 64'd0,
    output logic                 l0_s0_rsp_valid_o,
    output logic [63:0]          l0_s0_rsp_rdata_o,
    output logic                 l0_s0_req_hit_o,

    input  logic                 l0_s1_fill_valid_i    = 1'b0,
    input  logic [63:0]          l0_s1_fill_pa_i       = 64'd0,
    input  logic [511:0]         l0_s1_fill_data_i     = 512'd0,
    input  logic                 l0_s1_lk_valid_i      = 1'b0,
    input  logic [63:0]          l0_s1_lk_pa_i         = 64'd0,
    output logic                 l0_s1_rsp_valid_o,
    output logic [63:0]          l0_s1_rsp_rdata_o,
    output logic                 l0_s1_req_hit_o,

    // ----------------------------------------- Pre-Publication Gated Store Bus
    // Authoritative product-boundary DCLS-gated side-effect port (POD-02):
    //   - In LOCKSTEP (`ext_store_auth_active_o == 1`), raw Slice 0/1 DMEM store
    //     writes are suppressed at the product boundary; external devices and
    //     memory MUST commit side effects exclusively on `ext_store_valid_o &&
    //     ext_store_ready_i`.
    //   - Supports arbitrary downstream backpressure (`ext_store_ready_i`) via an
    //     internal 4-entry verified publication FIFO with combinational fault clamp.
    output logic                 ext_store_valid_o,
    input  logic                 ext_store_ready_i     = 1'b1,
    output logic [XLEN-1:0]      ext_store_addr_o,
    output logic [XLEN-1:0]      ext_store_data_o,
    output logic [7:0]           ext_store_strb_o,
    output logic                 ext_store_auth_active_o,
    output logic [31:0]          dcls_raw_store_escape_o,
    output logic [7:0]           pending_obligations_o,
    output logic                 s1_fused_parked_o,

    // ------------------------------------ Product ID, Tri-Mode & Safety Status
    output logic [31:0]          product_id_o,
    output logic [1:0]           active_mode_o,        // 0=SPLIT, 1=FUSED, 2=LOCKSTEP, 3=SAFE_FAULT
    output logic [2:0]           fusion_state_o,
    output logic [4:0]           effective_width_o,    // 1 or 2
    output logic [6:0]           dcls_fsm_state_code_o,
    output logic                 dcls_bus_clamp_o,
    output logic                 dcls_safe_fault_o,
    output logic                 dcls_lockstep_locked_o,
    output logic [1:0]           dcls_err_dr_o,
    output logic [7:0]           dcls_fault_cause_mask_o,
    output logic [31:0]          dcls_lockstep_cyc_o,
    output logic [31:0]          dcls_fault_cnt_o,
    output logic [31:0]          dcls_escaped_stores_o,

    // ----------------------------------------- Shared VPU & Tile-L0 Telemetry
    output logic                 vpu_dcls_fault_o,
    output logic [31:0]          vpu_s0_grants_o,
    output logic [31:0]          vpu_s1_grants_o,
    output logic [31:0]          vpu_pipe_retires_o,
    output logic                 l0_mode_fused_o,
    output logic                 l0_barrier_clean_o,
    output logic                 l0_lockstep_mode_o,
    output logic [31:0]          l0_s0_hit_cnt_o,
    output logic [31:0]          l0_s1_hit_cnt_o,
    output logic [31:0]          l0_dual_bank_hit_cnt_o,
    output logic [31:0]          l0_snoop_inv_cnt_o,
    output logic [31:0]          l0_flash_inv_cnt_o,

    // ------------------------------------------------ Per-Slice Execution Info
    output logic [XLEN-1:0]      s0_arch_pc_o,
    output logic [31:0]          s0_commit_ctr_o,
    output logic [31:0]          s0_vpu_retire_cnt_o,
    output logic [XLEN-1:0]      s1_arch_pc_o,
    output logic [31:0]          s1_commit_ctr_o,
    output logic [31:0]          s1_vpu_retire_cnt_o,
    input  logic [4:0]           dbg_reg_addr_i        = 5'd0,
    output logic [XLEN-1:0]      s0_dbg_reg_data_o,
    output logic [XLEN-1:0]      s1_dbg_reg_data_o
);

  assign product_id_o = PRODUCT_ID;

  // =========================================================================
  // 1. Tri-Mode & D=2 DCLS Safety Controller (`mosaic_trimode_dcls_ctrl`)
  // =========================================================================
  logic        s0_inflight_w, s1_inflight_w;
  logic        s0_ret_v_w, s1_ret_v_w;
  logic [63:0] s0_ret_pc_w, s1_ret_pc_w;
  logic [4:0]  s0_ret_rd_w, s1_ret_rd_w;
  logic [63:0] s0_ret_val_w, s1_ret_val_w;
  logic        s0_st_v_w, s1_st_v_w;
  logic [63:0] s0_st_a_w, s1_st_a_w;
  logic [63:0] s0_st_d_w, s1_st_d_w;
  logic [7:0]  s0_st_s_w, s1_st_s_w;
  logic        s0_csr_we_w, s1_csr_we_w;
  logic [11:0] s0_csr_a_w, s1_csr_a_w;
  logic [63:0] s0_csr_v_w, s1_csr_v_w;
  logic        s0_trap_v_w, s1_trap_v_w;
  logic [5:0]  s0_trap_c_w, s1_trap_c_w;
  logic        s0_oob_w, s1_oob_w;

  logic [15:0] s0_irq_w, s1_irq_w;
  logic [63:0] s0_mtime_w, s1_mtime_w;
  logic        s0_imem_rsp_v_dcls_w, s1_imem_rsp_v_dcls_w;
  logic [63:0] s0_imem_rsp_d_dcls_w, s1_imem_rsp_d_dcls_w;
  logic        s0_dmem_rsp_v_dcls_w, s1_dmem_rsp_v_dcls_w;
  logic [63:0] s0_dmem_rsp_d_dcls_w, s1_dmem_rsp_d_dcls_w;

  logic        admit_hold_w, s0_admit_hold_w, s1_admit_hold_w;
  logic        s0_uarch_rst_w, s1_uarch_rst_w;
  logic        irq_mask_w, l0_flash_inv_w, l0_snoop_en_w;
  logic        pred_clear_w, proto_reject_w;
  logic [1:0]  state_mode_w;
  logic        vpu_busy_w;

  // Controller pre-publication store output (fed into POD-02 backpressure-safe FIFO)
  logic        ctrl_ext_st_v_w;
  logic [XLEN-1:0] ctrl_ext_st_a_w, ctrl_ext_st_d_w;
  logic [7:0]  ctrl_ext_st_s_w;

  // POD-02 / POD-03 live obligation & lockstep store-hold tracking
  logic        s0_imem_pend_q, s0_dmem_pend_q, s0_vpu_pend_q;
  logic        s1_imem_pend_q, s1_dmem_pend_q, s1_vpu_pend_q;
  logic        lockstep_st_ack_q;
  logic [2:0]  lockstep_st_inflight_q;
  logic [2:0]  auth_st_cnt_q;
  logic        in_lockstep_c;
  logic        s0_eff_inflight_c, s1_eff_inflight_c;
  logic [7:0]  pending_obligations_c;
  logic        pre_trans_hold_c;
  logic        s1_fused_park_c;

  wire auth_st_pend_c = (auth_st_cnt_q != 3'd0) || (lockstep_st_inflight_q != 3'd0) || lockstep_st_ack_q;
  assign s0_eff_inflight_c = s0_inflight_w || s0_imem_pend_q || s0_dmem_pend_q || s0_vpu_pend_q ||
                             (in_lockstep_c && auth_st_pend_c);
  assign s1_eff_inflight_c = s1_inflight_w || s1_imem_pend_q || s1_dmem_pend_q || s1_vpu_pend_q;
  assign pending_obligations_c = {7'd0, s0_imem_pend_q} + {7'd0, s0_dmem_pend_q} + {7'd0, s0_vpu_pend_q} +
                                 {7'd0, s1_imem_pend_q} + {7'd0, s1_dmem_pend_q} + {7'd0, s1_vpu_pend_q} +
                                 {7'd0, s0_inflight_w}  + {7'd0, s1_inflight_w}  + {7'd0, vpu_busy_w}     +
                                 {5'd0, auth_st_cnt_q}  + {5'd0, lockstep_st_inflight_q};
  assign pending_obligations_o = pending_obligations_c;

  // Pre-transition drain hold (POD-03): when SPLIT receives a cooperative FUSED
  // or LOCKSTEP request while obligations are still draining, halt new fetches
  // on both slices so all in-flight LSU/VPU/IMEM ops finish cleanly to zero.
  assign pre_trans_hold_c = (state_mode_w == 2'd0) && (fusion_state_o == 3'd0) &&
                            ((fuse_req_i && sw_coop_ack_i) || lockstep_req_i) &&
                            (pending_obligations_c != 8'd0);
  // FUSED residency park (POD-03): keep Slice 1 parked throughout FUSED mode
  // (`FS_DRAIN_EXPORT`, `FS_FUSED_RUN`, `FS_SPLIT_DRAIN`) so it never issues
  // new fetches or hits the disabled FUSED Slice-1 VPU port, preserving full
  // architectural PC/GPR/VRF state to resume retiring after FUSED -> SPLIT.
  assign s1_fused_park_c   = (state_mode_w == 2'd1);
  assign s1_fused_parked_o = s1_fused_park_c && !s1_eff_inflight_c;

  // POD-02: Local lockstep store ack merges into pod_dmem_rsp_v_i (auto-staggered to S1!)
  wire pod_dmem_rsp_v_eff_c = s0_dmem_rsp_valid_i || (in_lockstep_c && lockstep_st_ack_q);

  mosaic_trimode_dcls_ctrl #(
      .TIME_SKEW (DCLS_TIME_SKEW),
      .IRQ_W     (16),
      .XLEN      (XLEN),
      .RET_W     (1),
      .STATE_MODE_OUTPUT (1'b1)
  ) u_dcls_ctrl (
      .clk_i                 (clk_i),
      .safety_rst_n_i        (rst_ni),
      .fuse_req_i            (fuse_req_i),
      .split_req_i           (split_req_i),
      .lockstep_req_i        (lockstep_req_i),
      .lockstep_exit_req_i   (lockstep_exit_req_i),
      .lockstep_hard_lock_i  (lockstep_hard_lock_i),
      .sw_coop_ack_i         (sw_coop_ack_i),
      .pending_obligations_i (pending_obligations_c),
      .h0_asid_i             (16'd0),
      .h1_asid_i             (16'd0),
      .s0_inflight_busy_i    (s0_eff_inflight_c),
      .s1_inflight_busy_i    (s1_eff_inflight_c),
      .sync_state_done_i     (1'b1),
      .pod_irq_vec_i         (pod_irq_vec_i),
      .pod_mtime_i           (pod_mtime_i),
      .pod_imem_rsp_v_i      (s0_imem_rsp_valid_i),
      .pod_imem_rsp_data_i   (s0_imem_rsp_rdata_i),
      .pod_dmem_rsp_v_i      (pod_dmem_rsp_v_eff_c),
      .pod_dmem_rsp_data_i   (s0_dmem_rsp_rdata_i),
      .s0_irq_vec_o          (s0_irq_w),
      .s0_mtime_o            (s0_mtime_w),
      .s0_imem_rsp_v_o       (s0_imem_rsp_v_dcls_w),
      .s0_imem_rsp_data_o    (s0_imem_rsp_d_dcls_w),
      .s0_dmem_rsp_v_o       (s0_dmem_rsp_v_dcls_w),
      .s0_dmem_rsp_data_o    (s0_dmem_rsp_d_dcls_w),
      .s1_irq_vec_o          (s1_irq_w),
      .s1_mtime_o            (s1_mtime_w),
      .s1_imem_rsp_v_o       (s1_imem_rsp_v_dcls_w),
      .s1_imem_rsp_data_o    (s1_imem_rsp_d_dcls_w),
      .s1_dmem_rsp_v_o       (s1_dmem_rsp_v_dcls_w),
      .s1_dmem_rsp_data_o    (s1_dmem_rsp_d_dcls_w),
      .s0_retire_valid_i     (s0_ret_v_w),
      .s0_retire_pc_i        (s0_ret_pc_w),
      .s0_retire_rd_i        (s0_ret_rd_w),
      .s0_retire_val_i       (s0_ret_val_w),
      .s0_store_valid_i      (s0_st_v_w),
      .s0_store_addr_i       (s0_st_a_w),
      .s0_store_data_i       (s0_st_d_w),
      .s0_store_strb_i       (s0_st_s_w),
      .s0_store_dirty_wb_i   (1'b0),
      .s0_csr_we_i           (s0_csr_we_w),
      .s0_csr_addr_i         (s0_csr_a_w),
      .s0_csr_val_i          (s0_csr_v_w),
      .s0_trap_valid_i       (s0_trap_v_w),
      .s0_trap_cause_i       (s0_trap_c_w),
      .s0_chimera_oob_i      (s0_oob_w),
      .s1_retire_valid_i     (s1_ret_v_w),
      .s1_retire_pc_i        (s1_ret_pc_w),
      .s1_retire_rd_i        (s1_ret_rd_w),
      .s1_retire_val_i       (s1_ret_val_w),
      .s1_store_valid_i      (s1_st_v_w),
      .s1_store_addr_i       (s1_st_a_w),
      .s1_store_data_i       (s1_st_d_w),
      .s1_store_strb_i       (s1_st_s_w),
      .s1_store_dirty_wb_i   (1'b0),
      .s1_csr_we_i           (s1_csr_we_w),
      .s1_csr_addr_i         (s1_csr_a_w),
      .s1_csr_val_i          (s1_csr_v_w),
      .s1_trap_valid_i       (s1_trap_v_w),
      .s1_trap_cause_i       (s1_trap_c_w),
      .s1_chimera_oob_i      (s1_oob_w),
      // Cause bit 6 is the external monitor channel. The sticky VPU port
      // distinguishes a vector mismatch from an external memory ECC alarm.
      .ecc_dbe_i             (ecc_dbe_i || vpu_dcls_fault_o),
      .selftest_en_i         (dcls_selftest_en_i),
      .inj_err_i             (dcls_inj_err_i),
      .inj_field_sel_i       (dcls_inj_field_sel_i),
      .inj_fsm_seu_i         (dcls_inj_fsm_seu_i),
      .ext_store_valid_o     (ctrl_ext_st_v_w),
      .ext_store_addr_o      (ctrl_ext_st_a_w),
      .ext_store_data_o      (ctrl_ext_st_d_w),
      .ext_store_strb_o      (ctrl_ext_st_s_w),
      .fsm_state_code_o      (dcls_fsm_state_code_o),
      .legacy_fusion_state_o (fusion_state_o),
      .active_mode_o         (state_mode_w),
      .admit_hold_o          (admit_hold_w),
      .s0_admit_hold_o       (s0_admit_hold_w),
      .s1_admit_hold_o       (s1_admit_hold_w),
      .s0_uarch_rst_o        (s0_uarch_rst_w),
      .s1_uarch_rst_o        (s1_uarch_rst_w),
      .irq_mask_o            (irq_mask_w),
      .l0_flash_inv_o        (l0_flash_inv_w),
      .l0_snoop_en_o         (l0_snoop_en_w),
      .l0_lockstep_mode_o    (l0_lockstep_mode_o),
      .pred_lockstep_clear_o (pred_clear_w),
      .bus_clamp_o           (dcls_bus_clamp_o),
      .safe_fault_o          (dcls_safe_fault_o),
      .lockstep_locked_o     (dcls_lockstep_locked_o),
      .protocol_reject_o     (proto_reject_w),
      .err_dr_o              (dcls_err_dr_o),
      .fault_cause_mask_o    (dcls_fault_cause_mask_o),
      .o_lockstep_cyc_o      (dcls_lockstep_cyc_o),
      .o_fault_cnt_o         (dcls_fault_cnt_o)
  );

  assign active_mode_o = dcls_safe_fault_o ? 2'd3 : state_mode_w;
  assign effective_width_o = (active_mode_o == 2'd1) ? 5'(BASE_WIDTH * 2) : 5'(BASE_WIDTH);

  // Synchronized active-low reset for synchronous core/VPU/Tile-L0 domains
  // (avoids mixing async `safety_rst_n_i` with synchronous FF resets).
  logic [1:0] rst_sync_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin : ff_pod_rst_sync
    if (!rst_ni) rst_sync_q <= 2'b00;
    else         rst_sync_q <= {rst_sync_q[0], 1'b1};
  end
  logic rst_sync_n_c;
  assign rst_sync_n_c = rst_sync_q[1];

  // =========================================================================
  // 1b. POD-02 Backpressure-Safe DCLS-Authorized Side-Effect Publication Port
  //     & Raw Lockstep DMEM Store Suppression + POD-03 Obligation Trackers
  // =========================================================================
  assign in_lockstep_c           = l0_lockstep_mode_o && !pred_clear_w;
  assign ext_store_auth_active_o = in_lockstep_c;

  logic            auth_st_clamped_c;
  logic            auth_st_enq_c, auth_st_bypass_c, auth_st_push_c, auth_st_pop_c;
  logic [XLEN-1:0] auth_st_addr_q [0:3];
  logic [XLEN-1:0] auth_st_data_q [0:3];
  logic [7:0]      auth_st_strb_q [0:3];
  logic [1:0]      auth_st_wr_q, auth_st_rd_q;

  assign auth_st_clamped_c = dcls_bus_clamp_o || dcls_safe_fault_o;
  assign auth_st_enq_c     = ctrl_ext_st_v_w && !auth_st_clamped_c;
  assign auth_st_bypass_c  = (auth_st_cnt_q == 3'd0) && auth_st_enq_c;

  assign ext_store_valid_o = !auth_st_clamped_c && ((auth_st_cnt_q != 3'd0) || auth_st_enq_c);
  assign ext_store_addr_o  = (auth_st_cnt_q != 3'd0) ? auth_st_addr_q[auth_st_rd_q] : ctrl_ext_st_a_w;
  assign ext_store_data_o  = (auth_st_cnt_q != 3'd0) ? auth_st_data_q[auth_st_rd_q] : ctrl_ext_st_d_w;
  assign ext_store_strb_o  = (auth_st_cnt_q != 3'd0) ? auth_st_strb_q[auth_st_rd_q] : ctrl_ext_st_s_w;

  assign auth_st_push_c    = auth_st_enq_c && !(auth_st_bypass_c && ext_store_ready_i) && (auth_st_cnt_q < 3'd4);
  assign auth_st_pop_c     = !auth_st_clamped_c && (auth_st_cnt_q != 3'd0) && ext_store_ready_i;

  // Internal per-slice master request wires prior to product-boundary POD-02 gating
  logic s0_imem_req_v_int_w, s0_dmem_req_v_int_w, s0_dmem_req_we_int_w;
  logic s1_imem_req_v_int_w, s1_dmem_req_v_int_w, s1_dmem_req_we_int_w;

  wire ls_st_can_accept_c = !lockstep_st_ack_q && (lockstep_st_inflight_q < 3'd3) && (auth_st_cnt_q < 3'd3);
  wire ls_ld_can_issue_c  = (lockstep_st_inflight_q == 3'd0) && (auth_st_cnt_q == 3'd0);

  logic s0_dmem_req_ready_int_c;
  logic ls_st_local_acc_c;

  assign s0_imem_req_valid_o = s0_imem_req_v_int_w && !auth_st_clamped_c;
`ifdef MOSAIC_W2_POD_MUTANT_RAW_STORE_ESCAPE
  // NEGATIVE CONTROL MUTANT (POD-02): leaks raw unverified Slice 0 DMEM stores in LOCKSTEP!
  assign s0_dmem_req_valid_o     = s0_dmem_req_v_int_w;
  assign s0_dmem_req_we_o        = s0_dmem_req_we_int_w;
  assign s0_dmem_req_ready_int_c = s0_dmem_req_ready_i;
  assign ls_st_local_acc_c       = 1'b0;
`else
  assign s0_dmem_req_valid_o     = auth_st_clamped_c ? 1'b0
                                 : (in_lockstep_c
                                    ? (s0_dmem_req_v_int_w && !s0_dmem_req_we_int_w && ls_ld_can_issue_c)
                                    : s0_dmem_req_v_int_w);
  assign s0_dmem_req_we_o        = (auth_st_clamped_c || in_lockstep_c) ? 1'b0 : s0_dmem_req_we_int_w;
  assign s0_dmem_req_ready_int_c = auth_st_clamped_c ? 1'b0
                                 : (in_lockstep_c
                                    ? (s0_dmem_req_we_int_w ? ls_st_can_accept_c : (ls_ld_can_issue_c && s0_dmem_req_ready_i))
                                    : s0_dmem_req_ready_i);
  assign ls_st_local_acc_c       = in_lockstep_c && !auth_st_clamped_c &&
                                   s0_dmem_req_v_int_w && s0_dmem_req_we_int_w && ls_st_can_accept_c;
`endif

  // Slice 1 is shadow-checked in LOCKSTEP and parked in FUSED -> suppress raw external bus reqs in LOCKSTEP/FAULT
  assign s1_imem_req_valid_o = (in_lockstep_c || auth_st_clamped_c) ? 1'b0 : s1_imem_req_v_int_w;
  assign s1_dmem_req_valid_o = (in_lockstep_c || auth_st_clamped_c) ? 1'b0 : s1_dmem_req_v_int_w;
  assign s1_dmem_req_we_o    = (in_lockstep_c || auth_st_clamped_c) ? 1'b0 : s1_dmem_req_we_int_w;

  wire ls_st_pub_done_c = in_lockstep_c && ext_store_valid_o && ext_store_ready_i;

  // Track escaped external stores under safety clamp & raw lockstep DMEM store escapes (must remain 0!)
  logic [31:0] escaped_stores_q;
  logic [31:0] raw_store_escape_q;
  always_ff @(posedge clk_i) begin : ff_escaped_and_auth_fifo
    if (!rst_sync_n_c) begin
      escaped_stores_q       <= 32'd0;
      raw_store_escape_q     <= 32'd0;
      auth_st_wr_q           <= 2'd0;
      auth_st_rd_q           <= 2'd0;
      auth_st_cnt_q          <= 3'd0;
      lockstep_st_ack_q      <= 1'b0;
      lockstep_st_inflight_q <= 3'd0;
      for (int unsigned k = 0; k < 4; k = k + 1) begin
        auth_st_addr_q[k] <= '0;
        auth_st_data_q[k] <= '0;
        auth_st_strb_q[k] <= 8'd0;
      end
    end else begin
      if (dcls_bus_clamp_o && ext_store_valid_o) begin
        escaped_stores_q <= escaped_stores_q + 32'd1;
      end
      if ((in_lockstep_c || auth_st_clamped_c) &&
          ((s0_dmem_req_valid_o && s0_dmem_req_we_o) ||
           (s1_dmem_req_valid_o && s1_dmem_req_we_o))) begin
        raw_store_escape_q <= raw_store_escape_q + 32'd1;
      end

      if (auth_st_clamped_c) begin
        auth_st_wr_q           <= 2'd0;
        auth_st_rd_q           <= 2'd0;
        auth_st_cnt_q          <= 3'd0;
        lockstep_st_ack_q      <= 1'b0;
        lockstep_st_inflight_q <= 3'd0;
      end else begin
        if (auth_st_push_c) begin
          auth_st_addr_q[auth_st_wr_q] <= ctrl_ext_st_a_w;
          auth_st_data_q[auth_st_wr_q] <= ctrl_ext_st_d_w;
          auth_st_strb_q[auth_st_wr_q] <= ctrl_ext_st_s_w;
          auth_st_wr_q                 <= auth_st_wr_q + 2'd1;
        end
        if (auth_st_pop_c) begin
          auth_st_rd_q <= auth_st_rd_q + 2'd1;
        end
        case ({auth_st_push_c, auth_st_pop_c})
          2'b10:   auth_st_cnt_q <= auth_st_cnt_q + 3'd1;
          2'b01:   auth_st_cnt_q <= auth_st_cnt_q - 3'd1;
          default: ;
        endcase

        lockstep_st_ack_q <= ls_st_local_acc_c;
        if (!in_lockstep_c) begin
          lockstep_st_inflight_q <= 3'd0;
        end else begin
          case ({ls_st_local_acc_c, ls_st_pub_done_c})
            2'b10:   if (lockstep_st_inflight_q < 3'd7) lockstep_st_inflight_q <= lockstep_st_inflight_q + 3'd1;
            2'b01:   if (lockstep_st_inflight_q > 3'd0) lockstep_st_inflight_q <= lockstep_st_inflight_q - 3'd1;
            default: ;
          endcase
        end
      end
    end
  end
  assign dcls_escaped_stores_o   = escaped_stores_q;
  assign dcls_raw_store_escape_o = raw_store_escape_q;

  // =========================================================================
  // 2. Two Lean `W1` MCU Slices (Symmetric `Chimera-Nano`, External Shared VPU)
  // =========================================================================
  // Shared VPU interconnect wires
  logic        s0_vpu_req_v_w, s0_vpu_req_r_w, s1_vpu_req_v_w, s1_vpu_req_r_w;
  logic        s0_vpu_is_fp_w, s1_vpu_is_fp_w;
  logic        s0_vpu_is_wasm_w, s1_vpu_is_wasm_w;
  logic [1:0]  s0_vpu_fp_fmt_w, s1_vpu_fp_fmt_w;
  logic [5:0]  s0_vpu_op_w, s1_vpu_op_w;
  logic [1:0]  s0_vpu_form_w, s1_vpu_form_w;
  logic [2:0]  s0_vpu_frm_w, s1_vpu_frm_w;
  logic        s0_vpu_mken_w, s1_vpu_mken_w;
  logic [4:0]  s0_vpu_vd_w, s0_vpu_vs1_w, s0_vpu_vs2_w;
  logic [4:0]  s1_vpu_vd_w, s1_vpu_vs1_w, s1_vpu_vs2_w;
  logic [63:0] s0_vpu_scalar_w, s1_vpu_scalar_w;
  logic [6:0]  s0_vpu_tag_w, s1_vpu_tag_w;
  logic        s0_vcsr_we_w, s1_vcsr_we_w;
  logic [63:0] s0_vtype_wd_w, s1_vtype_wd_w;
  logic [7:0]  s0_vl_wd_w, s1_vl_wd_w;
  logic [6:0]  s0_vstart_wd_w, s1_vstart_wd_w;
  logic [1:0]  s0_vxrm_wd_w, s1_vxrm_wd_w;
  logic        s0_vpu_rsp_v_w, s0_vpu_rsp_r_w, s1_vpu_rsp_v_w, s1_vpu_rsp_r_w;
  logic        s0_vpu_rsp_ill_w, s1_vpu_rsp_ill_w;
  logic        s0_vpu_fp64_tr_w, s1_vpu_fp64_tr_w;
  logic [4:0]  s0_vpu_fflg_w, s1_vpu_fflg_w;
  logic        s0_vpu_vxsat_w, s1_vpu_vxsat_w;

  // LOCKSTEP_SYNC first holds new admissions and drains the old independent
  // slices. Their last memory/VPU responses still belong to SPLIT. The
  // controller begins staggered uarch resets only after both slices are idle.
  logic        s0_eff_imem_rsp_v_c, s1_eff_imem_rsp_v_c;
  logic [63:0] s0_eff_imem_rsp_d_c, s1_eff_imem_rsp_d_c;
  logic        s0_eff_dmem_rsp_v_c, s1_eff_dmem_rsp_v_c;
  logic [63:0] s0_eff_dmem_rsp_d_c, s1_eff_dmem_rsp_d_c;

  assign s0_eff_imem_rsp_v_c = in_lockstep_c ? s0_imem_rsp_v_dcls_w : s0_imem_rsp_valid_i;
  assign s0_eff_imem_rsp_d_c = in_lockstep_c ? s0_imem_rsp_d_dcls_w : s0_imem_rsp_rdata_i;
  assign s0_eff_dmem_rsp_v_c = in_lockstep_c ? s0_dmem_rsp_v_dcls_w : s0_dmem_rsp_valid_i;
  assign s0_eff_dmem_rsp_d_c = in_lockstep_c ? s0_dmem_rsp_d_dcls_w : s0_dmem_rsp_rdata_i;

  assign s1_eff_imem_rsp_v_c = in_lockstep_c ? s1_imem_rsp_v_dcls_w : s1_imem_rsp_valid_i;
  assign s1_eff_imem_rsp_d_c = in_lockstep_c ? s1_imem_rsp_d_dcls_w : s1_imem_rsp_rdata_i;
  assign s1_eff_dmem_rsp_v_c = in_lockstep_c ? s1_dmem_rsp_v_dcls_w : s1_dmem_rsp_valid_i;
  assign s1_eff_dmem_rsp_d_c = in_lockstep_c ? s1_dmem_rsp_d_dcls_w : s1_dmem_rsp_rdata_i;

  // POD-03: Track exact outstanding per-slice IMEM, DMEM, and Shared-VPU obligations
  logic vpu_flush_c;
  always_ff @(posedge clk_i) begin : ff_pod_obligations
    if (!rst_sync_n_c) begin
      s0_imem_pend_q <= 1'b0;
      s0_dmem_pend_q <= 1'b0;
      s0_vpu_pend_q  <= 1'b0;
      s1_imem_pend_q <= 1'b0;
      s1_dmem_pend_q <= 1'b0;
      s1_vpu_pend_q  <= 1'b0;
    end else begin
      if (s0_uarch_rst_w || auth_st_clamped_c) begin
        s0_imem_pend_q <= 1'b0;
        s0_dmem_pend_q <= 1'b0;
        s0_vpu_pend_q  <= 1'b0;
      end else begin
        if (s0_imem_req_valid_o && s0_imem_req_ready_i)      s0_imem_pend_q <= 1'b1;
        else if (s0_eff_imem_rsp_v_c)                        s0_imem_pend_q <= 1'b0;

        if ((s0_dmem_req_valid_o && s0_dmem_req_ready_i) || ls_st_local_acc_c) s0_dmem_pend_q <= 1'b1;
        else if (s0_eff_dmem_rsp_v_c)                                          s0_dmem_pend_q <= 1'b0;

        if (vpu_flush_c)                                     s0_vpu_pend_q <= 1'b0;
        else if (s0_vpu_req_v_w && s0_vpu_req_r_w)           s0_vpu_pend_q <= 1'b1;
        else if (s0_vpu_rsp_v_w && s0_vpu_rsp_r_w)           s0_vpu_pend_q <= 1'b0;
      end

      if (s1_uarch_rst_w || auth_st_clamped_c) begin
        s1_imem_pend_q <= 1'b0;
        s1_dmem_pend_q <= 1'b0;
        s1_vpu_pend_q  <= 1'b0;
      end else begin
        if (in_lockstep_c)                                   s1_imem_pend_q <= 1'b0;
        else if (s1_imem_req_valid_o && s1_imem_req_ready_i) s1_imem_pend_q <= 1'b1;
        else if (s1_eff_imem_rsp_v_c)                        s1_imem_pend_q <= 1'b0;

        if (in_lockstep_c)                                   s1_dmem_pend_q <= 1'b0;
        else if (s1_dmem_req_valid_o && s1_dmem_req_ready_i) s1_dmem_pend_q <= 1'b1;
        else if (s1_eff_dmem_rsp_v_c)                        s1_dmem_pend_q <= 1'b0;

        if (vpu_flush_c)                                     s1_vpu_pend_q <= 1'b0;
        else if (s1_vpu_req_v_w && s1_vpu_req_r_w)           s1_vpu_pend_q <= 1'b1;
        else if (s1_vpu_rsp_v_w && s1_vpu_rsp_r_w)           s1_vpu_pend_q <= 1'b0;
      end
    end
  end

  /* verilator lint_off PINCONNECTEMPTY */
  w1_chimera_mcu_top #(
      .HART_ID              (0),
      .RESET_PC             (CORE0_RESET_PC),
      .TCM_EN               (1'b0),
      .VPU_EN               (1'b0),
      .EXTERNAL_VPU_EN      (1'b1),
      .VEC_FP64_MODE        (VEC_FP64_MODE),
      .NANO_EN              (1'b1),
      .NANO_UOC_ENTRIES     (0),
      .USE_ICS55_HARD_SRAM  (USE_ICS55_HARD_SRAM),
      .USE_IHP130_HARD_SRAM (USE_IHP130_HARD_SRAM),
      .ICG_EN               (ICG_EN)
  ) u_slice0 (
      .clk_i                 (clk_i),
      .rst_ni                (rst_sync_n_c && !s0_uarch_rst_w),
      .dft_scan_en_i         (dft_scan_en_i),
      .admit_hold_i          (s0_admit_hold_w || pre_trans_hold_c || dcls_safe_fault_o),
      .imem_req_valid_o      (s0_imem_req_v_int_w),
      .imem_req_ready_i      (s0_imem_req_ready_i && !auth_st_clamped_c),
      .imem_req_addr_o       (s0_imem_req_addr_o),
      .imem_rsp_valid_i      (s0_eff_imem_rsp_v_c),
      .imem_rsp_rdata_i      (s0_eff_imem_rsp_d_c),
      .imem_rsp_fault_i      (s0_imem_rsp_fault_i),
      .dmem_req_valid_o      (s0_dmem_req_v_int_w),
      .dmem_req_ready_i      (s0_dmem_req_ready_int_c),
      .dmem_req_we_o         (s0_dmem_req_we_int_w),
      .dmem_req_addr_o       (s0_dmem_req_addr_o),
      .dmem_req_size_o       (s0_dmem_req_size_o),
      .dmem_req_wstrb_o      (s0_dmem_req_wstrb_o),
      .dmem_req_wdata_o      (s0_dmem_req_wdata_o),
      .dmem_rsp_valid_i      (s0_eff_dmem_rsp_v_c),
      .dmem_rsp_rdata_i      (s0_eff_dmem_rsp_d_c),
      .dmem_rsp_fault_i      (s0_dmem_rsp_fault_i),
      .irq_msip_i            (s0_irq_w[0]),
      .irq_mtip_i            (s0_irq_w[1]),
      .irq_meip_i            (s0_irq_w[2]),
      .mtime_i               (s0_mtime_w),
      .chim_mode_key_i       (in_lockstep_c ? 8'd0 : s0_chim_mode_key_i),
      .chim_cfg_valid_i      (s0_chim_cfg_valid_i),
      .chim_cfg_ready_o      (),
      .chim_cfg_op_i         (s0_chim_cfg_op_i),
      .chim_cfg_idx_i        (s0_chim_cfg_idx_i),
      .chim_cfg_data_i       (s0_chim_cfg_data_i),
      .chim_cfg_reject_o     (),
      .chim_xcmd_valid_i     (s0_chim_xcmd_valid_i),
      .chim_xcmd_ready_o     (),
      .chim_xcmd_op_i        (s0_chim_xcmd_op_i),
      .chim_xcmd_arg_i       (s0_chim_xcmd_arg_i),
      .chim_xcmd_ok_o        (),
      .chim_xcmd_reject_o    (),
      .chim_xcmd_fault_o     (),
      .chim_pack_state_o     (),
      .chim_active_o         (s0_chim_active_o),
      .chim_decode_epoch_o   (),
      .chim_native_bypass_o  (),
      .chim_warm_clk_en_o    (),
      .chim_cstack_depth_o   (s0_chim_cstack_depth_o),
      .chim_pmu_cstack_ops_o (),
      .chim_pmu_oob_traps_o  (),
      .chim_linmem_oob_o     (),
      .vrf_ext_rd_valid_o    (),
      .vrf_ext_rd_data_o     (),
      .ext_vpu_req_valid_o   (s0_vpu_req_v_w),
      .ext_vpu_req_ready_i   (s0_vpu_req_r_w),
      .ext_vpu_req_is_fp_o   (s0_vpu_is_fp_w),
      .ext_vpu_req_is_wasm_o (s0_vpu_is_wasm_w),
      .ext_vpu_req_fp_fmt_o  (s0_vpu_fp_fmt_w),
      .ext_vpu_req_op_o      (s0_vpu_op_w),
      .ext_vpu_req_form_o    (s0_vpu_form_w),
      .ext_vpu_req_frm_o     (s0_vpu_frm_w),
      .ext_vpu_req_mask_en_o (s0_vpu_mken_w),
      .ext_vpu_req_vd_o      (s0_vpu_vd_w),
      .ext_vpu_req_vs1_o     (s0_vpu_vs1_w),
      .ext_vpu_req_vs2_o     (s0_vpu_vs2_w),
      .ext_vpu_req_scalar_o  (s0_vpu_scalar_w),
      .ext_vpu_req_tag_o     (s0_vpu_tag_w),
      .ext_vpu_vcsr_wr_en_o  (s0_vcsr_we_w),
      .ext_vpu_vtype_wdata_o (s0_vtype_wd_w),
      .ext_vpu_vl_wdata_o    (s0_vl_wd_w),
      .ext_vpu_vstart_wdata_o(s0_vstart_wd_w),
      .ext_vpu_vxrm_wdata_o  (s0_vxrm_wd_w),
      .ext_vpu_rsp_valid_i   (s0_vpu_rsp_v_w),
      .ext_vpu_rsp_ready_o   (s0_vpu_rsp_r_w),
      .ext_vpu_rsp_illegal_i (s0_vpu_rsp_ill_w),
      .ext_vpu_fp64_trap_i   (s0_vpu_fp64_tr_w),
      .ext_vpu_rsp_fflags_i  (s0_vpu_fflg_w),
      .ext_vpu_rsp_vxsat_i   (s0_vpu_vxsat_w),
      .product_id_o          (),
      .arch_pc_o             (s0_arch_pc_o),
      .commit_ctr_o          (s0_commit_ctr_o),
      .cycle_ctr_o           (),
      .wfi_halt_o            (),
      .inflight_busy_o       (s0_inflight_w),
      .vpu_fp64_trap_seen_o  (),
      .vpu_retire_cnt_o      (s0_vpu_retire_cnt_o),
      .ret_valid_o           (s0_ret_v_w),
      .ret_pc_o              (s0_ret_pc_w),
      .ret_rd_o              (s0_ret_rd_w),
      .ret_val_o             (s0_ret_val_w),
      .ret_store_valid_o     (s0_st_v_w),
      .ret_store_addr_o      (s0_st_a_w),
      .ret_store_data_o      (s0_st_d_w),
      .ret_store_strb_o      (s0_st_s_w),
      .ret_csr_we_o          (s0_csr_we_w),
      .ret_csr_addr_o        (s0_csr_a_w),
      .ret_csr_val_o         (s0_csr_v_w),
      .ret_trap_valid_o      (s0_trap_v_w),
      .ret_trap_cause_o      (s0_trap_c_w),
      .ret_chimera_oob_o     (s0_oob_w),
      .dbg_reg_addr_i        (dbg_reg_addr_i),
      .dbg_reg_data_o        (s0_dbg_reg_data_o)
  );

  w1_chimera_mcu_top #(
      .HART_ID              (1),
      .RESET_PC             (CORE1_RESET_PC),
      .TCM_EN               (1'b0),
      .VPU_EN               (1'b0),
      .EXTERNAL_VPU_EN      (1'b1),
      .VEC_FP64_MODE        (VEC_FP64_MODE),
      .NANO_EN              (1'b1),
      .NANO_UOC_ENTRIES     (0),
      .USE_ICS55_HARD_SRAM  (USE_ICS55_HARD_SRAM),
      .USE_IHP130_HARD_SRAM (USE_IHP130_HARD_SRAM),
      .ICG_EN               (ICG_EN)
  ) u_slice1 (
      .clk_i                 (clk_i),
      .rst_ni                (rst_sync_n_c && !s1_uarch_rst_w),
      .dft_scan_en_i         (dft_scan_en_i),
      .admit_hold_i          (s1_admit_hold_w || pre_trans_hold_c || s1_fused_park_c || dcls_safe_fault_o),
      .imem_req_valid_o      (s1_imem_req_v_int_w),
      .imem_req_ready_i      (in_lockstep_c ? 1'b1 : (s1_imem_req_ready_i && !auth_st_clamped_c)),
      .imem_req_addr_o       (s1_imem_req_addr_o),
      .imem_rsp_valid_i      (s1_eff_imem_rsp_v_c),
      .imem_rsp_rdata_i      (s1_eff_imem_rsp_d_c),
      .imem_rsp_fault_i      (in_lockstep_c ? 1'b0 : s1_imem_rsp_fault_i),
      .dmem_req_valid_o      (s1_dmem_req_v_int_w),
      .dmem_req_ready_i      (in_lockstep_c ? 1'b1 : (s1_dmem_req_ready_i && !auth_st_clamped_c)),
      .dmem_req_we_o         (s1_dmem_req_we_int_w),
      .dmem_req_addr_o       (s1_dmem_req_addr_o),
      .dmem_req_size_o       (s1_dmem_req_size_o),
      .dmem_req_wstrb_o      (s1_dmem_req_wstrb_o),
      .dmem_req_wdata_o      (s1_dmem_req_wdata_o),
      .dmem_rsp_valid_i      (s1_eff_dmem_rsp_v_c),
      .dmem_rsp_rdata_i      (s1_eff_dmem_rsp_d_c),
      .dmem_rsp_fault_i      (in_lockstep_c ? 1'b0 : s1_dmem_rsp_fault_i),
      .irq_msip_i            (s1_irq_w[0]),
      .irq_mtip_i            (s1_irq_w[1]),
      .irq_meip_i            (s1_irq_w[2]),
      .mtime_i               (s1_mtime_w),
      .chim_mode_key_i       (in_lockstep_c ? 8'd0 : s1_chim_mode_key_i),
      .chim_cfg_valid_i      (s1_chim_cfg_valid_i),
      .chim_cfg_ready_o      (),
      .chim_cfg_op_i         (s1_chim_cfg_op_i),
      .chim_cfg_idx_i        (s1_chim_cfg_idx_i),
      .chim_cfg_data_i       (s1_chim_cfg_data_i),
      .chim_cfg_reject_o     (),
      .chim_xcmd_valid_i     (s1_chim_xcmd_valid_i),
      .chim_xcmd_ready_o     (),
      .chim_xcmd_op_i        (s1_chim_xcmd_op_i),
      .chim_xcmd_arg_i       (s1_chim_xcmd_arg_i),
      .chim_xcmd_ok_o        (),
      .chim_xcmd_reject_o    (),
      .chim_xcmd_fault_o     (),
      .chim_pack_state_o     (),
      .chim_active_o         (s1_chim_active_o),
      .chim_decode_epoch_o   (),
      .chim_native_bypass_o  (),
      .chim_warm_clk_en_o    (),
      .chim_cstack_depth_o   (s1_chim_cstack_depth_o),
      .chim_pmu_cstack_ops_o (),
      .chim_pmu_oob_traps_o  (),
      .chim_linmem_oob_o     (),
      .vrf_ext_rd_valid_o    (),
      .vrf_ext_rd_data_o     (),
      .ext_vpu_req_valid_o   (s1_vpu_req_v_w),
      .ext_vpu_req_ready_i   (s1_vpu_req_r_w),
      .ext_vpu_req_is_fp_o   (s1_vpu_is_fp_w),
      .ext_vpu_req_is_wasm_o (s1_vpu_is_wasm_w),
      .ext_vpu_req_fp_fmt_o  (s1_vpu_fp_fmt_w),
      .ext_vpu_req_op_o      (s1_vpu_op_w),
      .ext_vpu_req_form_o    (s1_vpu_form_w),
      .ext_vpu_req_frm_o     (s1_vpu_frm_w),
      .ext_vpu_req_mask_en_o (s1_vpu_mken_w),
      .ext_vpu_req_vd_o      (s1_vpu_vd_w),
      .ext_vpu_req_vs1_o     (s1_vpu_vs1_w),
      .ext_vpu_req_vs2_o     (s1_vpu_vs2_w),
      .ext_vpu_req_scalar_o  (s1_vpu_scalar_w),
      .ext_vpu_req_tag_o     (s1_vpu_tag_w),
      .ext_vpu_vcsr_wr_en_o  (s1_vcsr_we_w),
      .ext_vpu_vtype_wdata_o (s1_vtype_wd_w),
      .ext_vpu_vl_wdata_o    (s1_vl_wd_w),
      .ext_vpu_vstart_wdata_o(s1_vstart_wd_w),
      .ext_vpu_vxrm_wdata_o  (s1_vxrm_wd_w),
      .ext_vpu_rsp_valid_i   (s1_vpu_rsp_v_w),
      .ext_vpu_rsp_ready_o   (s1_vpu_rsp_r_w),
      .ext_vpu_rsp_illegal_i (s1_vpu_rsp_ill_w),
      .ext_vpu_fp64_trap_i   (s1_vpu_fp64_tr_w),
      .ext_vpu_rsp_fflags_i  (s1_vpu_fflg_w),
      .ext_vpu_rsp_vxsat_i   (s1_vpu_vxsat_w),
      .product_id_o          (),
      .arch_pc_o             (s1_arch_pc_o),
      .commit_ctr_o          (s1_commit_ctr_o),
      .cycle_ctr_o           (),
      .wfi_halt_o            (),
      .inflight_busy_o       (s1_inflight_w),
      .vpu_fp64_trap_seen_o  (),
      .vpu_retire_cnt_o      (s1_vpu_retire_cnt_o),
      .ret_valid_o           (s1_ret_v_w),
      .ret_pc_o              (s1_ret_pc_w),
      .ret_rd_o              (s1_ret_rd_w),
      .ret_val_o             (s1_ret_val_w),
      .ret_store_valid_o     (s1_st_v_w),
      .ret_store_addr_o      (s1_st_a_w),
      .ret_store_data_o      (s1_st_d_w),
      .ret_store_strb_o      (s1_st_s_w),
      .ret_csr_we_o          (s1_csr_we_w),
      .ret_csr_addr_o        (s1_csr_a_w),
      .ret_csr_val_o         (s1_csr_v_w),
      .ret_trap_valid_o      (s1_trap_v_w),
      .ret_trap_cause_o      (s1_trap_c_w),
      .ret_chimera_oob_o     (s1_oob_w),
      .dbg_reg_addr_i        (dbg_reg_addr_i),
      .dbg_reg_data_o        (s1_dbg_reg_data_o)
  );
  /* verilator lint_on PINCONNECTEMPTY */

  // =========================================================================
  // 3. SINGLE Shared 1x128-bit VLEN=128 Pod VPU (`mosaic_pod_shared_vpu`)
  // =========================================================================
  logic [1:0] vpu_pod_mode_c;
  // The comparator keeps seeing LOCKSTEP on its own fault cycle. It clamps
  // the consumers immediately and retains the source for software diagnosis.
  assign vpu_pod_mode_c = pred_clear_w ? 2'd0 : state_mode_w;
  assign vpu_flush_c = (state_mode_w == 2'd3) || (dcls_safe_fault_o && !vpu_dcls_fault_o) ||
                       (pred_clear_w ? s0_uarch_rst_w : l0_flash_inv_w);

  /* verilator lint_off PINCONNECTEMPTY */
  mosaic_pod_shared_vpu #(
      .VLEN                 (128),
      .ELEN                 (64),
      .VEC_FP64_MODE        (VEC_FP64_MODE),
      .DCLS_SKEW            (DCLS_TIME_SKEW),
      .FORMAL_ABSTRACT_PIPE (1'b0)
  ) u_shared_vpu (
      .clk_i                 (clk_i),
      .rst_ni                (rst_sync_n_c),
      .flush_i               (vpu_flush_c),
      .pod_mode_i            (vpu_pod_mode_c),
      .dcls_inj_err_i        (vpu_dcls_inj_err_i),
      .dcls_fault_o          (vpu_dcls_fault_o),
      .dcls_clamp_o          (),
      .dcls_fault_cnt_o      (),
      .dcls_escaped_writes_o (),

      .s0_req_valid_i        (s0_vpu_req_v_w),
      .s0_req_ready_o        (s0_vpu_req_r_w),
      .s0_req_is_fp_i        (s0_vpu_is_fp_w),
      .s0_req_is_wasm_i      (s0_vpu_is_wasm_w),
      .s0_req_fp_fmt_i       (s0_vpu_fp_fmt_w),
      .s0_req_op_i           (s0_vpu_op_w),
      .s0_req_form_i         (s0_vpu_form_w),
      .s0_req_frm_i          (s0_vpu_frm_w),
      .s0_req_mask_en_i      (s0_vpu_mken_w),
      .s0_req_vd_i           (s0_vpu_vd_w),
      .s0_req_vs1_i          (s0_vpu_vs1_w),
      .s0_req_vs2_i          (s0_vpu_vs2_w),
      .s0_req_scalar_i       (s0_vpu_scalar_w),
      .s0_req_tag_i          (s0_vpu_tag_w),
      .s0_vcsr_wr_en_i       (s0_vcsr_we_w),
      .s0_vtype_wdata_i      (s0_vtype_wd_w),
      .s0_vl_wdata_i         (s0_vl_wd_w),
      .s0_vstart_wdata_i     (s0_vstart_wd_w),
      .s0_vxrm_wdata_i       (s0_vxrm_wd_w),
      .s0_vrf_ext_wr_en_i    (s0_vrf_ext_wr_en_i),
      .s0_vrf_ext_wr_addr_i  (s0_vrf_ext_wr_addr_i),
      .s0_vrf_ext_wr_data_i  (s0_vrf_ext_wr_data_i),
      .s0_vrf_ext_rd_addr_i  (s0_vrf_ext_rd_addr_i),
      .s0_vrf_ext_rd_data_o  (s0_vrf_ext_rd_data_o),
      .s0_rsp_valid_o        (s0_vpu_rsp_v_w),
      .s0_rsp_ready_i        (s0_vpu_rsp_r_w),
      .s0_rsp_data_o         (),
      .s0_rsp_mask_o         (),
      .s0_rsp_is_mask_o      (),
      .s0_rsp_fflags_o       (s0_vpu_fflg_w),
      .s0_rsp_vxsat_o        (s0_vpu_vxsat_w),
      .s0_rsp_illegal_o      (s0_vpu_rsp_ill_w),
      .s0_fp64_trap_o        (s0_vpu_fp64_tr_w),
      .s0_rsp_tag_o          (),
      .s0_rsp_vd_o           (),
      .s0_vtype_o            (),
      .s0_vl_o               (),
      .s0_vstart_o           (),
      .s0_vxsat_o            (),
      .s0_vxrm_o             (),
      .s0_fflags_o           (),

      .s1_req_valid_i        (s1_vpu_req_v_w),
      .s1_req_ready_o        (s1_vpu_req_r_w),
      .s1_req_is_fp_i        (s1_vpu_is_fp_w),
      .s1_req_is_wasm_i      (s1_vpu_is_wasm_w),
      .s1_req_fp_fmt_i       (s1_vpu_fp_fmt_w),
      .s1_req_op_i           (s1_vpu_op_w),
      .s1_req_form_i         (s1_vpu_form_w),
      .s1_req_frm_i          (s1_vpu_frm_w),
      .s1_req_mask_en_i      (s1_vpu_mken_w),
      .s1_req_vd_i           (s1_vpu_vd_w),
      .s1_req_vs1_i          (s1_vpu_vs1_w),
      .s1_req_vs2_i          (s1_vpu_vs2_w),
      .s1_req_scalar_i       (s1_vpu_scalar_w),
      .s1_req_tag_i          (s1_vpu_tag_w),
      .s1_vcsr_wr_en_i       (s1_vcsr_we_w),
      .s1_vtype_wdata_i      (s1_vtype_wd_w),
      .s1_vl_wdata_i         (s1_vl_wd_w),
      .s1_vstart_wdata_i     (s1_vstart_wd_w),
      .s1_vxrm_wdata_i       (s1_vxrm_wd_w),
      .s1_vrf_ext_wr_en_i    (s1_vrf_ext_wr_en_i),
      .s1_vrf_ext_wr_addr_i  (s1_vrf_ext_wr_addr_i),
      .s1_vrf_ext_wr_data_i  (s1_vrf_ext_wr_data_i),
      .s1_vrf_ext_rd_addr_i  (s1_vrf_ext_rd_addr_i),
      .s1_vrf_ext_rd_data_o  (s1_vrf_ext_rd_data_o),
      .s1_rsp_valid_o        (s1_vpu_rsp_v_w),
      .s1_rsp_ready_i        (s1_vpu_rsp_r_w),
      .s1_rsp_data_o         (),
      .s1_rsp_mask_o         (),
      .s1_rsp_is_mask_o      (),
      .s1_rsp_fflags_o       (s1_vpu_fflg_w),
      .s1_rsp_vxsat_o        (s1_vpu_vxsat_w),
      .s1_rsp_illegal_o      (s1_vpu_rsp_ill_w),
      .s1_fp64_trap_o        (s1_vpu_fp64_tr_w),
      .s1_rsp_tag_o          (),
      .s1_rsp_vd_o           (),
      .s1_vtype_o            (),
      .s1_vl_o               (),
      .s1_vstart_o           (),
      .s1_vxsat_o            (),
      .s1_vxrm_o             (),
      .s1_fflags_o           (),

      .o_busy_o              (vpu_busy_w),
      .o_rr_turn_o           (),
      .o_s0_grants_o         (vpu_s0_grants_o),
      .o_s1_grants_o         (vpu_s1_grants_o),
      .o_pipe_issues_o       (),
      .o_pipe_retires_o      (vpu_pipe_retires_o)
  );
  /* verilator lint_on PINCONNECTEMPTY */

  // =========================================================================
  // 4. Coherent `4K+4K <-> 8K` 1RW Tile-L0 (`mosaic_tile_l0_pod_coh`)
  // =========================================================================
  logic        l0_s0_snoop_v_w, l0_s1_snoop_v_w;
  logic [63:0] l0_s0_snoop_pa_w, l0_s1_snoop_pa_w;

  /* verilator lint_off PINCONNECTEMPTY */
  mosaic_tile_l0_pod_coh #(
      .PA_W          (XLEN),
      .BANK_LINES    (POD_L0_BANK_LINES),
      .LINE_WORDS    (8),
      .SYNC_DATA_RD  (1'b1),
      .XOR_BANK_HASH (1'b1),
      .SYNC_TAG_RD   (1'b1)
  ) u_tile_l0 (
      .clk_i                    (clk_i),
      .rst_i                    (!rst_sync_n_c),
      .fusion_state_i           (fusion_state_o),
      .flash_inv_i              (l0_flash_inv_w),
      .lockstep_mode_i          (l0_lockstep_mode_o),
      .mode_fused_o             (l0_mode_fused_o),
      .barrier_clean_o          (l0_barrier_clean_o),
      .s0_req_valid_i           (l0_s0_lk_valid_i),
      .s0_req_pa_i              (l0_s0_lk_pa_i),
      .s0_req_ready_o           (),
      .s0_req_hit_o             (l0_s0_req_hit_o),
      .s0_rsp_valid_o           (l0_s0_rsp_valid_o),
      .s0_rsp_rdata_o           (l0_s0_rsp_rdata_o),
      .s0_bank_conflict_o       (),
      .s1_req_valid_i           (l0_s1_lk_valid_i),
      .s1_req_pa_i              (l0_s1_lk_pa_i),
      .s1_req_ready_o           (),
      .s1_req_hit_o             (l0_s1_req_hit_o),
      .s1_rsp_valid_o           (l0_s1_rsp_valid_o),
      .s1_rsp_rdata_o           (l0_s1_rsp_rdata_o),
      .s1_bank_conflict_o       (),
      .s0_fill_valid_i          (l0_s0_fill_valid_i),
      .s0_fill_pa_i             (l0_s0_fill_pa_i),
      .s0_fill_data_i           (l0_s0_fill_data_i),
      .s0_fill_accepted_o       (),
      .s1_fill_valid_i          (l0_s1_fill_valid_i),
      .s1_fill_pa_i             (l0_s1_fill_pa_i),
      .s1_fill_data_i           (l0_s1_fill_data_i),
      .s1_fill_accepted_o       (),
      .s0_wr_valid_i            (s0_st_v_w && l0_snoop_en_w),
      .s0_wr_pa_i               (s0_st_a_w),
      .s1_wr_valid_i            (s1_st_v_w && l0_snoop_en_w),
      .s1_wr_pa_i               (s1_st_a_w),
      .xbar_s0_snoop_valid_i    (l0_s1_snoop_v_w && l0_snoop_en_w),
      .xbar_s0_snoop_pa_i       (l0_s1_snoop_pa_w),
      .xbar_s0_snoop_all_i      (1'b0),
      .xbar_s1_snoop_valid_i    (l0_s0_snoop_v_w && l0_snoop_en_w),
      .xbar_s1_snoop_pa_i       (l0_s0_snoop_pa_w),
      .xbar_s1_snoop_all_i      (1'b0),
      .s0_to_xbar_snoop_valid_o (l0_s0_snoop_v_w),
      .s0_to_xbar_snoop_pa_o    (l0_s0_snoop_pa_w),
      .s1_to_xbar_snoop_valid_o (l0_s1_snoop_v_w),
      .s1_to_xbar_snoop_pa_o    (l0_s1_snoop_pa_w),
      .dual_bank_hit_o          (),
      .o_s0_hit_cnt_o           (l0_s0_hit_cnt_o),
      .o_s1_hit_cnt_o           (l0_s1_hit_cnt_o),
      .o_dual_bank_hit_cnt_o    (l0_dual_bank_hit_cnt_o),
      .o_snoop_inv_cnt_o        (l0_snoop_inv_cnt_o),
      .o_flash_inv_cnt_o        (l0_flash_inv_cnt_o),
      .o_bank_conflict_cnt_o    (),
      .o_b0_hit_cnt_o           (),
      .o_b1_hit_cnt_o           ()
  );
  /* verilator lint_on PINCONNECTEMPTY */

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_ok_w = &{1'b0,
      s0_irq_w[15:3], s1_irq_w[15:3],
      admit_hold_w, irq_mask_w, pred_clear_w, proto_reject_w};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule

`default_nettype wire
`endif // W2_POD_TOP_SV_
