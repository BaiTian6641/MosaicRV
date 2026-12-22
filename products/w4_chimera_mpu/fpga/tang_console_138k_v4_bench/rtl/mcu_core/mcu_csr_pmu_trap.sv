// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_csr_pmu_trap.sv -- M/S/U-Mode Privileged CSR Bank, RVV/FP/Chimera CSRs,
// 64-Bit Hardware PMU Counters (incl. L1D & MMU/TLB), I16 Guest Cycle Watchdog,
// & Delegating Trap / IRQ Controller.
//
// Features:
//   * Under `MMU_EN=1`: Full M/S/U privilege modes, `satp`, `sstatus`, `stvec`,
//     `sscratch`, `sepc`, `scause`, `stval`, `sip`, `sie`, `scounteren`,
//     `senvcfg`, `medeleg`, `mideleg`, `mcounteren`, `menvcfg` (`PBMTE` bit 62),
//     `mstatus.{MPRV,SUM,MXR,TVM,TW,TSR,SPP,SPIE,SIE,MPP,MPIE,MIE,SXL,UXL}`,
//     `pmpcfg0`, `pmpaddr0..7`, `SRET`, `MRET` (clears MPRV when MPP != M).
//   * Under `MMU_EN=0`: Exact W1.5 v5.4 M-mode behavior (zero overhead!).
//   * 64-bit Hardware PMU CSRs `0x7E5..0x7EA` for L1D & MMU/TLB counters.
//   * Hardware `I16` Guest Cycle Watchdog Timer (counts ONLY in guest mode).
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
// ============================================================================

`ifndef MCU_CSR_PMU_TRAP_SV_
`define MCU_CSR_PMU_TRAP_SV_

`default_nettype none

module mcu_csr_pmu_trap #(
    parameter logic [63:0] RESET_PC            = 64'h0000_0000_8000_0000,
    parameter bit          MMU_EN              = 1'b1,
    parameter bit          PMP_EN              = 1'b1,
    parameter bit          CHIMERA_V32_NANO_EN = 1'b1
) (
    input  logic                    clk_i,
    input  logic                    rst_i,

    // Interrupts & Wall-Clock Time
    input  logic                    irq_msip_i,
    input  logic                    irq_mtip_i,
    input  logic                    irq_meip_i,
    input  logic                    irq_seip_i        = 1'b0,
    input  logic [63:0]             mtime_i,

    output logic                    irq_pending_o,
    output logic                    irq_take_o,
    output logic [63:0]             irq_cause_o,
    output logic                    wdt_exp_o,

    // CSR Read/Write Interface (from CORE_EXEC)
    input  logic [11:0]             csr_addr_i,
    input  mosaic_pkg::csr_op_e     csr_op_i,
    input  logic                    csr_imm_form_i,
    input  logic [4:0]              csr_rs1_idx_i,
    input  logic [63:0]             csr_rs1_val_i,
    input  logic                    csr_wr_en_i,
    input  logic                    csr_writes_i      = 1'b0,

    output logic [63:0]             csr_rdata_o,
    output logic [63:0]             csr_wdata_o,
    output logic                    csr_legal_o,

    // Trap, MRET & SRET Commit Ports
    input  mcu_core_pkg::trap_req_t trap_req_i,
    input  logic                    mret_en_i,
    input  logic                    sret_en_i         = 1'b0,

    // External Canonical `mosaic_pmp` CSR Bridge (pmpcfg0 / pmpaddr0..7)
    input  logic [63:0]             pmp_csr_rdata_i   = 64'd0,
    output logic                    pmp_csr_we_o,

    // v5.5 L1D & MMU/TLB 64-Bit Hardware PMU Inputs
    input  logic [63:0]             l1d_pmu_hits_i    = 64'd0,
    input  logic [63:0]             l1d_pmu_misses_i  = 64'd0,
    input  logic [63:0]             mmu_pmu_hits_i    = 64'd0,
    input  logic [63:0]             mmu_pmu_misses_i  = 64'd0,
    input  logic [63:0]             mmu_pmu_walks_i   = 64'd0,
    input  logic [63:0]             mmu_pmu_faults_i  = 64'd0,

    // Retire, VSET & VPU Updates (supports up to 4-wide guest + native dual-retire!)
    input  logic [3:0]              retire_cnt_i,
    input  logic [3:0]              guest_retire_cnt_i,
    input  logic                    vpu_ops_inc_i,
    input  logic                    vpu_flags_we_i,
    input  logic [4:0]              vpu_fflags_i,
    input  logic                    vpu_vxsat_i,
    input  logic                    vset_we_i,
    input  logic [63:0]             vset_vtype_i,
    input  logic [7:0]              vset_vl_i,
    input  logic                    vstart_clr_i,
    // Disaggregated Scalar FPU & Power-Gating Telemetry Inputs
    input  logic                    fp_flags_we_i,
    input  logic [4:0]              fp_fflags_i,
    input  logic                    fp_dirty_i,
    input  logic                    vs_dirty_i,
    input  logic [1:0]              fp_ops_inc_i,      // 0, 1, or 2 scalar FP ops completing
    input  logic                    fp_dual2_inc_i,    // 2x FP/cyc dual-lane dispatch
    input  logic                    fp_dual_mix_inc_i, // Int/LSU + FP dual-issue dispatch
    input  logic                    vpu_fp_clken_i,
    input  logic                    sram_sleep_en_i,   // Active-high SRAM CEB standby
    input  logic                    l0_dtcm_en_i,
    // Posted Store-Buffer Asynchronous Bus-Error Sticky Telemetry (`[A0-P1-03]`)
    input  logic                    stb_bus_err_i     = 1'b0,
    input  logic [63:0]             stb_bus_err_adr_i = 64'd0,
    output logic                    stb_bus_err_clr_o,

    // Guest Dynamic Memory Grow Update
    input  logic                    g_linmem_grow_we_i,
    input  logic [63:0]             g_linmem_grow_lim_i,

    // Canonical Frontend & Guest Pipe Status / 64-Bit PMU Inputs
    input  logic                    nano_native_bypass_i,
    input  logic                    nano_warm_clk_en_i,
    input  logic [2:0]              nano_pack_state_i,
    input  logic                    nano_active_valid_i,
    input  logic [31:0]             nano_active_hash_i,
    input  logic [7:0]              nano_decode_epoch_i,
    input  logic [31:0]             nano_crc32c_live_i,
    input  logic [15:0]             nano_cfg_wr_cnt_i,
    input  logic [4:0]              nano_cstack_depth_i,
    input  logic                    nano_xcmd_ok_i,
    input  logic                    nano_xcmd_reject_i,
    input  logic [7:0]              nano_xcmd_fault_i,
    input  logic [31:0]             nano_pmu_uoc_hits_i,
    input  logic [31:0]             nano_pmu_uoc_misses_i,
    input  logic [31:0]             nano_pmu_cstack_ops_i,
    input  logic [31:0]             nano_pmu_oob_traps_i,
    input  logic [63:0]             bsram_uoc_hits_i,
    input  logic [63:0]             gcstk_ops_i,
    input  logic [63:0]             bpu_pmu_preds_i,
    input  logic [63:0]             bpu_pmu_mispreds_i,

    input  logic [63:0]             g_local_rdata_i,
    input  logic [8:0]              g_osp_i,
    input  logic [7:0]              g_gcsp_i,
    input  logic [15:0]             g_itbl_len_i,
    input  logic [3:0]              g_greg_flags_i,
    input  logic [4:0]              g_vsp_i,
    input  logic [15:0]             g_cf_valid_i,

    // Exported Architectural Privilege, MMU & Chimera Supervisor State
    output logic [1:0]              priv_o,
    output logic [1:0]              d_priv_o,
    output logic [63:0]             mtvec_o,
    output logic [63:0]             mepc_o,
    output logic [63:0]             stvec_o,
    output logic [63:0]             sepc_o,
    output logic [63:0]             medeleg_o,
    output logic [63:0]             mideleg_o,
    output logic [3:0]              satp_mode_o,
    output logic [43:0]             satp_ppn_o,
    output logic [15:0]             satp_asid_o,
    output logic                    mstatus_sum_o,
    output logic                    mstatus_mxr_o,
    output logic                    mstatus_tvm_o,
    output logic                    mstatus_tw_o,
    output logic                    mstatus_tsr_o,
    output logic                    menvcfg_pbmte_o,
    output logic                    satp_write_o,

    output logic                    mstatus_fs_on_o,
    output logic                    mstatus_vs_on_o,
    output logic [2:0]              frm_o,
    output logic [7:0]              vl_o,
    output logic [63:0]             vtype_o,
    output logic [6:0]              vstart_o,
    output logic [63:0]             mcycle_o,
    output logic [63:0]             minstret_o,
    output logic [7:0]              chim_mode_key_o,
    output logic [7:0]              chim_saved_mode_o,
    output logic                    chim_bailout_active_o,
    output logic [7:0]              chim_cond_pop_op_o,
    output logic [1:0]              chim_cfg_lock_o,
    output logic                    chim_op_byte_sel_o,
    output logic [1:0]              chim_cfg_op_o,
    output logic [7:0]              chim_cfg_idx_o,
    output logic [63:0]             chim_linmem_base_o,
    output logic [63:0]             chim_linmem_lim_o,
    output logic [31:0]             chim_linmem_max_o,
    output logic [6:0]              chim_local_idx_o,
    output logic [31:0]             chim_vloc_mask_o,
    output logic [31:0]             chim_ret_sentinel_o,
    output logic [63:0]             chim_code_base_o,
    output logic [31:0]             chim_code_lim_o,
    output logic [63:0]             chim_cf_base_o,
    output logic [31:0]             chim_cf_lim_o,
    output logic                    chim_code_bounds_wr_o,

    // Glitch-Free Registered 1-Cycle Command Pulses to Chimera-Nano
    output logic                    chim_xcmd_v_o,
    output logic [2:0]              chim_xcmd_op_o,
    output logic [63:0]             chim_xcmd_arg_o,
    output logic                    chim_cfg_v_o,
    output logic [63:0]             chim_cfg_data_o,
    output logic                    chim_cstack_flush_o,
    output logic                    chim_guest_flush_o,

    // Top-Level Telemetry Sideband
    output logic [63:0]             chim_oob_traps_o,
    output logic [63:0]             chim_cstack_ops_o,

    // Chimera-Nano v3.2 Compact 4-CSR RTOS Block (0x7C0, 0x7C7..0x7C9) & Hook/Patch Bridge
    input  logic [63:0]             v32_ustate_i        = 64'd0,
    input  logic                    v32_pack_ready_i    = 1'b0,
    input  logic                    v32_patch_locked_i  = 1'b0,
    input  logic                    v32_crc_ok_i        = 1'b0,
    input  logic [7:0]              v32_patch_epoch_i   = 8'd0,
    input  logic                    v32_hook_active_i   = 1'b0,
    input  logic                    v32_bail_fire_i     = 1'b0,
    input  logic                    v32_resume_fire_i   = 1'b0,
    input  logic [7:0]              v32_resume_pack_id_i= 8'd0,
    input  logic [63:0]             v32_obj_cfg_i       = 64'd0,
    input  logic [63:0]             v32_tag_cfg0_i      = 64'd0,
    input  logic [63:0]             v32_tag_cfg1_i      = 64'd0,
    input  logic [63:0]             v32_tag_cfg2_i      = 64'd0,
    input  logic [63:0]             v32_tag_cfg3_i      = 64'd0,
    output logic [63:0]             v32_mode_csr_o,
    output logic                    v32_ustate_we_o,
    output logic [63:0]             v32_ustate_wdata_o,
    output logic [63:0]             v32_sp_bound_o,
    output logic [63:0]             v32_sp_hi_bound_o,
    output logic [63:0]             v32_vm_ctx_o,
    output logic [63:0]             v32_helper_base_o,
    output logic                    v32_helper_base_we_o,
    output logic                    v32_ic_fill_we_o,
    output logic [63:0]             v32_ic_fill_data_o,
    output logic                    v32_ic_inv_o,
    output logic [63:0]             v32_safepoint_o,
    output logic                    v32_safepoint_we_o,
    output logic [4:0]              v32_cfg_op_o,
    output logic [10:0]             v32_cfg_idx_o,
    output logic                    v32_trap_ret_o
);

  import mcu_core_pkg::*;

  // =========================================================================
  // 1. Architectural CSR Registers (M-Mode + Optional S/U-Mode & Sv39)
  // =========================================================================
  logic [1:0]  priv_q;
  logic [63:0] mstatus_q, mie_q, mtvec_q, mscratch_q, mepc_q, mcause_q, mtval_q;
  logic [63:0] medeleg_q, mideleg_q, mcounteren_q, menvcfg_q;
  logic [63:0] stvec_q, sscratch_q, sepc_q, scause_q, stval_q, scounteren_q, senvcfg_q, satp_q;
  logic        ssip_q, stip_q, seip_q;

  logic [63:0] mcycle_q, minstret_q;
  logic [4:0]  fflags_q;
  logic [2:0]  frm_q;
  logic [6:0]  vstart_q;
  logic        vxsat_q;
  logic [1:0]  vxrm_q;
  logic [7:0]  vl_q;
`ifdef GOWIN_FPGA_FIT
  logic        vtype_vill_q;
  logic [8:0]  vtype_lo_q;
  wire  [63:0] vtype_q = {vtype_vill_q, 54'd0, vtype_lo_q};
  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_vtype_fit_w = &{1'b0, vset_vtype_i[62:9]};
  /* verilator lint_on UNUSEDSIGNAL */
`else
  logic [63:0] vtype_q;
`endif
`ifdef GOWIN_FPGA_FIT
  localparam int unsigned CSR_PMU_W = 32;
`else
  localparam int unsigned CSR_PMU_W = 64;
`endif
  logic [CSR_PMU_W-1:0] vpu_ops_cnt_q;
  logic [CSR_PMU_W-1:0] fp_ops_cnt_q;
  logic [31:0] fp_dual2_cnt_q;
  logic [31:0] fp_dual_mix_cnt_q;

  // 64-bit wrap extension for canonical 32-bit frontend PMUs
`ifndef GOWIN_FPGA_FIT
  logic [31:0] nano_uoc_hits_hi_q, nano_uoc_miss_hi_q, nano_cstack_hi_q, nano_oob_hi_q;
  logic        nano_uoc_hits_msb_q, nano_uoc_miss_msb_q, nano_cstack_msb_q, nano_oob_msb_q;
`endif

  // Chimera-Nano Supervisor CSRs
  logic [7:0]  chim_mode_key_q;
  logic [7:0]  chim_saved_mode_q;
  logic [7:0]  chim_cond_pop_op_q;
  logic [1:0]  chim_cfg_lock_q;
  logic        chim_op_byte_sel_q;
  logic [1:0]  chim_cfg_op_q;
  logic [7:0]  chim_cfg_idx_q;
  logic [63:0] chim_linmem_base_q;
  logic [63:0] chim_linmem_lim_q;
  logic [31:0] chim_linmem_max_q;
  logic [31:0] chim_wdt_cnt_q;
  logic        chim_wdt_eq1_q;
  logic [6:0]  chim_local_idx_q;
  logic [CSR_PMU_W-1:0] chim_guest_cnt_q;
  logic [31:0] chim_vloc_mask_q;
  logic [31:0] chim_ret_sentinel_q;
  logic [63:0] chim_code_base_q;
  logic [31:0] chim_code_lim_q;
  logic [63:0] chim_cf_base_q;
  logic [31:0] chim_cf_lim_q;
  logic        chim_code_bounds_wr_q;
  logic        stb_bus_err_clr_q;

  logic        chim_xcmd_v_q;
  logic [2:0]  chim_xcmd_op_q;
  logic [63:0] chim_xcmd_arg_q;
  logic        chim_cfg_v_q;
  logic [63:0] chim_cfg_data_q;
  logic        chim_cstack_flush_q;
  logic        chim_guest_flush_q;

  logic        chim_xcmd_ok_lat_q;
  logic        chim_xcmd_rej_lat_q;
  logic [7:0]  chim_xcmd_fault_lat_q;
  logic [7:0]  chim_last_trap_q;
  logic        chim_guest_ret_seen_q;
  logic        chim_oob_trap_seen_q;
  logic        chim_wdt_trap_seen_q;

  // Chimera-Nano v3.2 compact 4-CSR RTOS context + Hook/Patch/Dynamic CSR registers
  logic [47:0] v32_mode_hi_q;       // Upper bits [63:16] of 0x7C0 CSR_CHIM_MODE
  logic [63:0] v32_sp_bound_q;      // 0x7C8 CSR_CHIM_SP_BOUND
  logic [63:0] v32_sp_hi_bound_q;   // 0x7D3 CSR_CHIM_SP_HI_BOUND
  logic [63:0] v32_vm_ctx_q;        // 0x7C9 CSR_CHIM_VM_CTX
  logic [63:0] v32_helper_base_q;   // 0x7CA CSR_CHIM_HELPER_BASE
  logic [63:0] v32_safepoint_q;     // 0x7D2 CSR_CHIM_SAFEPOINT
  logic [63:0] v32_patch_ctrl_q;    // 0x7D4 CSR_CHIM_PATCH_CTRL
  logic [63:0] v32_patch_idx_q;     // 0x7D6 CSR_CHIM_PATCH_IDX
  logic        chim_bailout_active_q; // CSR_CHIM_MODE[48]: 1 while executing native BAILOUT_HELPER
  logic [4:0]  v32_cfg_op_q;        // Full 5-bit v32_cfg_op_e from 0x7C2
  logic [10:0] v32_cfg_idx_q;       // Full 11-bit cfg_idx from 0x7C2
  logic        v32_ustate_we_q;
  logic [63:0] v32_ustate_wdata_q;
  logic        v32_helper_base_we_q;
  logic        v32_ic_fill_we_q;
  logic [63:0] v32_ic_fill_data_q;
  logic        v32_ic_inv_q;
  logic        v32_trap_ret_q;
  logic        v32_safepoint_we_q;

  // 64-bit composed PMUs
`ifdef GOWIN_FPGA_FIT
  wire [63:0] nano_uoc_hits64_c    = {32'd0, nano_pmu_uoc_hits_i};
  wire [63:0] nano_uoc_miss64_c    = {32'd0, nano_pmu_uoc_misses_i};
  wire [63:0] nano_cstack64_c      = {32'd0, nano_pmu_cstack_ops_i};
  wire [63:0] nano_oob64_c         = {32'd0, nano_pmu_oob_traps_i};
`else
  wire [63:0] nano_uoc_hits64_c    = {nano_uoc_hits_hi_q, nano_pmu_uoc_hits_i};
  wire [63:0] nano_uoc_miss64_c    = {nano_uoc_miss_hi_q, nano_pmu_uoc_misses_i};
  wire [63:0] nano_cstack64_c      = {nano_cstack_hi_q,   nano_pmu_cstack_ops_i};
  wire [63:0] nano_oob64_c         = {nano_oob_hi_q,      nano_pmu_oob_traps_i};
`endif
  wire [63:0] total_uoc_hits64_c   = nano_uoc_hits64_c + bsram_uoc_hits_i;
  wire [63:0] total_cstack_ops64_c = nano_cstack64_c   + gcstk_ops_i;

  wire [1:0]  eff_priv_c           = MMU_EN ? priv_q : PRIV_M;
  wire [1:0]  eff_d_priv_c         = (MMU_EN && (priv_q == PRIV_M) && mstatus_q[17])
                                   ? mstatus_q[12:11] : eff_priv_c;

  // Interrupt priority encoder & mstatus/sstatus status views
  wire        mstatus_fs_on_c = (mstatus_q[14:13] != 2'b00);
  wire        mstatus_vs_on_c = (mstatus_q[10:9]  != 2'b00);
  wire        mstatus_sd_c    = (mstatus_q[14:13] == 2'b11) || (mstatus_q[10:9] == 2'b11);
  wire [63:0] mstatus_rd_c    = MMU_EN
                              ? {mstatus_sd_c, 27'd0, 2'b10, 2'b10, 9'd0,
                                 mstatus_q[22:17], 2'd0, mstatus_q[14:13], mstatus_q[12:11],
                                 mstatus_q[10:9], mstatus_q[8], mstatus_q[7], 1'b0,
                                 mstatus_q[5], 1'b0, mstatus_q[3], 1'b0, mstatus_q[1], 1'b0}
                              : {mstatus_sd_c, mstatus_q[62:0]};
  wire [63:0] sstatus_rd_c    = {mstatus_sd_c, 29'd0, 2'b10, 12'd0,
                                 mstatus_q[19:18], 3'd0, mstatus_q[14:13], 2'd0,
                                 mstatus_q[10:9], mstatus_q[8], 2'd0, mstatus_q[5],
                                 3'd0, mstatus_q[1], 1'b0};
  // RISC-V Priv Spec 3.1.9: mip.SEIP reads (sw_seip_q | ext_irq_seip_i);
  // CSRRS/CSRRC on mip operates on the software-writable seip_q latch, NOT the external pin!
  wire        seip_eff_c      = seip_q | irq_seip_i;
  wire [63:0] mip64_c         = MMU_EN
                              ? {52'd0, irq_meip_i, 1'b0, seip_eff_c, 1'b0,
                                 irq_mtip_i, 1'b0, stip_q, 1'b0,
                                 irq_msip_i, 1'b0, ssip_q, 1'b0}
                              : {52'd0, irq_meip_i, 3'd0, irq_mtip_i, 3'd0, irq_msip_i, 3'd0};
  wire [63:0] irq_raw_pend_c  = mip64_c & mie_q;
  wire [63:0] m_irq_pend_c    = MMU_EN ? (irq_raw_pend_c & ~mideleg_q) : irq_raw_pend_c;
  wire [63:0] s_irq_pend_c    = MMU_EN ? (irq_raw_pend_c &  mideleg_q) : 64'd0;
  wire        m_irq_en_c      = MMU_EN ? ((eff_priv_c != PRIV_M) || mstatus_q[3]) : mstatus_q[3];
  wire        s_irq_en_c      = MMU_EN && ((eff_priv_c == PRIV_U) || ((eff_priv_c == PRIV_S) && mstatus_q[1]));
  wire        m_irq_take_c    = m_irq_en_c && (m_irq_pend_c != 64'd0);
  wire        s_irq_take_c    = s_irq_en_c && (s_irq_pend_c != 64'd0);

  assign irq_pending_o   = (irq_raw_pend_c != 64'd0);
  assign irq_take_o      = m_irq_take_c || s_irq_take_c;
  assign wdt_exp_o       = (chim_mode_key_q != 8'd0) && chim_wdt_eq1_q;
  assign mstatus_fs_on_o = mstatus_fs_on_c;
  assign mstatus_vs_on_o = mstatus_vs_on_c;

  always_comb begin : comb_irq_prio
    if (m_irq_take_c) begin
      if (m_irq_pend_c[11])     irq_cause_o = IRQ_CAUSE_MEI;
      else if (m_irq_pend_c[3]) irq_cause_o = IRQ_CAUSE_MSI;
      else if (m_irq_pend_c[7]) irq_cause_o = IRQ_CAUSE_MTI;
      else if (m_irq_pend_c[9]) irq_cause_o = IRQ_CAUSE_SEI;
      else if (m_irq_pend_c[1]) irq_cause_o = IRQ_CAUSE_SSI;
      else                      irq_cause_o = IRQ_CAUSE_STI;
    end else if (s_irq_take_c) begin
      if (s_irq_pend_c[9])      irq_cause_o = IRQ_CAUSE_SEI;
      else if (s_irq_pend_c[1]) irq_cause_o = IRQ_CAUSE_SSI;
      else                      irq_cause_o = IRQ_CAUSE_STI;
    end else begin
      irq_cause_o = IRQ_CAUSE_MTI;
    end
  end

  wire is_pmp_csr_c = MMU_EN && PMP_EN &&
                      ((csr_addr_i == CSR_PMPCFG0) ||
                       ((csr_addr_i >= CSR_PMPADDR0) && (csr_addr_i <= CSR_PMPADDR7)));

  // =========================================================================
  // 2. Combinational CSR Legality (Pure FF-Fed, Zero False Loops!) & Read/RMW
  // =========================================================================
  always_comb begin : comb_csr_legal
    logic priv_ok_v;
    logic ro_wr_bad_v;
    csr_legal_o = 1'b1;
    priv_ok_v   = !MMU_EN || (eff_priv_c >= csr_addr_i[9:8]);
    ro_wr_bad_v = (MMU_EN || (csr_addr_i == CSR_CHIM_PATCH_STAT)) &&
                  csr_writes_i && (csr_addr_i[11:10] == 2'b11);

    if (!priv_ok_v || ro_wr_bad_v) begin
      csr_legal_o = 1'b0;
    end else if (is_pmp_csr_c) begin
      csr_legal_o = 1'b1;
    end else begin
      case (csr_addr_i)
        CSR_FFLAGS, CSR_FRM, CSR_FCSR:
          csr_legal_o = mstatus_fs_on_c;
        CSR_VSTART, CSR_VXSAT, CSR_VXRM, CSR_VCSR, CSR_VL, CSR_VTYPE, CSR_VLENB:
          csr_legal_o = mstatus_vs_on_c;
        CSR_SSTATUS, CSR_SIE, CSR_STVEC, CSR_SCOUNTEREN, CSR_SENVCFG,
        CSR_SSCRATCH, CSR_SEPC, CSR_SCAUSE, CSR_STVAL, CSR_SIP,
        CSR_MEDELEG, CSR_MIDELEG, CSR_MCOUNTEREN, CSR_MENVCFG:
          csr_legal_o = MMU_EN;
        CSR_SATP:
          csr_legal_o = MMU_EN && !((eff_priv_c == PRIV_S) && mstatus_q[20]);
        CSR_CYCLE:
          csr_legal_o = !(MMU_EN && (((eff_priv_c == PRIV_S) && !mcounteren_q[0]) ||
                                     ((eff_priv_c == PRIV_U) && (!mcounteren_q[0] || !scounteren_q[0]))));
        CSR_TIME:
          csr_legal_o = !(MMU_EN && (((eff_priv_c == PRIV_S) && !mcounteren_q[1]) ||
                                     ((eff_priv_c == PRIV_U) && (!mcounteren_q[1] || !scounteren_q[1]))));
        CSR_INSTRET:
          csr_legal_o = !(MMU_EN && (((eff_priv_c == PRIV_S) && !mcounteren_q[2]) ||
                                     ((eff_priv_c == PRIV_U) && (!mcounteren_q[2] || !scounteren_q[2]))));
        CSR_MSTATUS, CSR_MISA, CSR_MIE, CSR_MTVEC, CSR_MCOUNTINHIBIT, CSR_MSCRATCH, CSR_MEPC,
        CSR_MCAUSE, CSR_MTVAL, CSR_MIP, CSR_MCYCLE, CSR_MINSTRET,
        CSR_MVENDORID, CSR_MARCHID, CSR_MIMPID, CSR_MHARTID, CSR_MCONFIGPTR,
        CSR_CHIM_MODE, CSR_CHIM_XCMD, CSR_CHIM_CFG_ADDR, CSR_CHIM_CFG_DATA,
        CSR_CHIM_LINMEM_BASE, CSR_CHIM_LINMEM_LIM, CSR_CHIM_WDT_QUOTA,
        CSR_CHIM_STATUS, CSR_CHIM_LOCAL_IDX, CSR_CHIM_LOCAL_DATA,
        CSR_CHIM_TRAP_INFO, CSR_CHIM_CRC_LIVE, CSR_CHIM_GUEST_CNT,
        CSR_CHIM_PMU_UOC, CSR_CHIM_PMU_SEC, CSR_CHIM_CF_TBL,
        CSR_CHIM_GSUB_CFG, CSR_CHIM_VSUB_CFG, CSR_CHIM_VLOC_MASK,
        CSR_CHIM_RET_SENT, CSR_CHIM_VPU_PMU, CSR_CHIM_UOC_HITS64,
        CSR_CHIM_UOC_MISS64, CSR_CHIM_CSTACK_OPS64, CSR_CHIM_OOB_TRAPS64,
        CSR_BPU_PREDS64, CSR_BPU_MISPREDS64, CSR_CHIM_CODE_BASE,
        CSR_CHIM_CF_BASE, CSR_CHIM_FTBL_WR, CSR_CHIM_ITBL_WR,
        CSR_MCU_PWR_STAT, CSR_FP_OPS64, CSR_FP_DUAL64,
        CSR_CHIM_CODE_LIM, CSR_CHIM_CF_LIM, CSR_MCU_BUS_ERR,
        CSR_L1D_PMU_HITS64, CSR_L1D_PMU_MISS64,
        CSR_MMU_PMU_HITS64, CSR_MMU_PMU_MISS64,
        CSR_MMU_PMU_WALKS64, CSR_MMU_PMU_FAULT64,
        CSR_CHIM_PATCH_STAT:
          csr_legal_o = 1'b1;
        CSR_CHIM_U_VM_CTX, CSR_CHIM_U_IC_FILL, CSR_CHIM_U_IC_INV:
          // [P2-CORE-UCSR-SANDBOX]: Deny untrusted U-mode writes while inside an active guest container!
          csr_legal_o = CHIMERA_V32_NANO_EN &&
                        !(MMU_EN && (eff_priv_c == PRIV_U) && csr_writes_i && (chim_mode_key_q != 8'd0));
        CSR_CHIM_U_HELPER_BASE:
          // [P2-CORE-UCSR-SANDBOX]: Deny U-mode helper retargeting during active guest mode OR when M-mode lock bit [26] is set!
          csr_legal_o = CHIMERA_V32_NANO_EN &&
                        !(MMU_EN && (eff_priv_c == PRIV_U) && csr_writes_i &&
                          ((chim_mode_key_q != 8'd0) || chim_cfg_lock_q[0]));
        default:
          csr_legal_o = 1'b0;
      endcase
    end
  end

  always_comb begin : comb_csr_rdata
    logic [63:0] op_v;
    csr_rdata_o = 64'd0;

    if (is_pmp_csr_c) begin
      csr_rdata_o = pmp_csr_rdata_i;
    end else begin
      case (csr_addr_i)
        CSR_FFLAGS:          csr_rdata_o = {59'd0, fflags_q};
        CSR_FRM:             csr_rdata_o = {61'd0, frm_q};
        CSR_FCSR:            csr_rdata_o = {56'd0, frm_q, fflags_q};
        CSR_VSTART:          csr_rdata_o = {57'd0, vstart_q};
        CSR_VXSAT:           csr_rdata_o = {63'd0, vxsat_q};
        CSR_VXRM:            csr_rdata_o = {62'd0, vxrm_q};
        CSR_VCSR:            csr_rdata_o = {61'd0, vxrm_q, vxsat_q};
        CSR_VL:              csr_rdata_o = {56'd0, vl_q};
        CSR_VTYPE:           csr_rdata_o = vtype_q;
        CSR_VLENB:           csr_rdata_o = 64'd16;

        // S-Mode Supervisor CSRs (enabled under MMU_EN=1)
        CSR_SSTATUS:         csr_rdata_o = MMU_EN ? sstatus_rd_c                                      : 64'd0;
        CSR_SIE:             csr_rdata_o = MMU_EN ? (mie_q & mideleg_q & 64'h0000_0000_0000_0222)     : 64'd0;
        CSR_STVEC:           csr_rdata_o = MMU_EN ? stvec_q                                           : 64'd0;
        CSR_SCOUNTEREN:      csr_rdata_o = MMU_EN ? scounteren_q                                      : 64'd0;
        CSR_SENVCFG:         csr_rdata_o = MMU_EN ? senvcfg_q                                         : 64'd0;
        CSR_SSCRATCH:        csr_rdata_o = MMU_EN ? sscratch_q                                        : 64'd0;
        CSR_SEPC:            csr_rdata_o = MMU_EN ? sepc_q                                            : 64'd0;
        CSR_SCAUSE:          csr_rdata_o = MMU_EN ? scause_q                                          : 64'd0;
        CSR_STVAL:           csr_rdata_o = MMU_EN ? stval_q                                           : 64'd0;
        CSR_SIP:             csr_rdata_o = MMU_EN ? (mip64_c & mideleg_q & 64'h0000_0000_0000_0222)   : 64'd0;
        CSR_SATP:            csr_rdata_o = MMU_EN ? satp_q                                            : 64'd0;

        // M-Mode Standard CSRs
        CSR_MSTATUS:         csr_rdata_o = mstatus_rd_c;
        CSR_MISA:            csr_rdata_o = MMU_EN ? MISA_VAL_MMU : MISA_VAL;
        CSR_MEDELEG:         csr_rdata_o = MMU_EN ? medeleg_q    : 64'd0;
        CSR_MIDELEG:         csr_rdata_o = MMU_EN ? mideleg_q    : 64'd0;
        CSR_MIE:             csr_rdata_o = mie_q;
        CSR_MTVEC:           csr_rdata_o = mtvec_q;
        CSR_MCOUNTEREN:      csr_rdata_o = MMU_EN ? mcounteren_q : 64'd0;
        CSR_MENVCFG:         csr_rdata_o = MMU_EN ? menvcfg_q    : 64'd0;
        CSR_MCOUNTINHIBIT:   csr_rdata_o = 64'd0;
        CSR_MSCRATCH:        csr_rdata_o = mscratch_q;
        CSR_MEPC:            csr_rdata_o = mepc_q;
        CSR_MCAUSE:          csr_rdata_o = mcause_q;
        CSR_MTVAL:           csr_rdata_o = mtval_q;
        CSR_MIP:             csr_rdata_o = mip64_c;
        CSR_MCYCLE:          csr_rdata_o = mcycle_q;
        CSR_MINSTRET:        csr_rdata_o = minstret_q;
        CSR_CYCLE:           csr_rdata_o = mcycle_q;
        CSR_TIME:            csr_rdata_o = mtime_i;
        CSR_INSTRET:         csr_rdata_o = minstret_q;
        CSR_MVENDORID:       csr_rdata_o = 64'h0000_0000_4D53_5256; // "MSRV"
        CSR_MARCHID:         csr_rdata_o = 64'h0000_0000_0000_0004; // v4
        CSR_MIMPID:          csr_rdata_o = 64'h0000_0000_4E41_4E34; // "NAN4"
        CSR_MHARTID:         csr_rdata_o = 64'd0;
        CSR_MCONFIGPTR:      csr_rdata_o = 64'd0;

        CSR_CHIM_MODE:       csr_rdata_o = CHIMERA_V32_NANO_EN
                                         ? {v32_mode_hi_q[47:33], chim_bailout_active_q,
                                            v32_mode_hi_q[31:0], chim_saved_mode_q, chim_mode_key_q}
                                         : {nano_pmu_cstack_ops_i, 1'b0,
                                            nano_warm_clk_en_i, nano_native_bypass_i,
                                            chim_op_byte_sel_q, chim_cfg_lock_q, 2'd0,
                                            chim_cond_pop_op_q, chim_saved_mode_q, chim_mode_key_q};
        CSR_CHIM_XCMD:       csr_rdata_o = {15'd0, g_osp_i[5:0], nano_cstack_depth_i,
                                            nano_cfg_wr_cnt_i, nano_decode_epoch_i,
                                            chim_xcmd_fault_lat_q,
                                            chim_xcmd_rej_lat_q, chim_xcmd_ok_lat_q,
                                            nano_active_valid_i, nano_pack_state_i};
        CSR_CHIM_CFG_ADDR:   csr_rdata_o = CHIMERA_V32_NANO_EN
                                         ? {45'd0, v32_cfg_idx_q, 3'd0, v32_cfg_op_q}
                                         : {48'd0, chim_cfg_idx_q, 6'd0, chim_cfg_op_q};
        CSR_CHIM_CFG_DATA:   csr_rdata_o = {nano_active_hash_i, nano_crc32c_live_i};
        CSR_CHIM_LINMEM_BASE:csr_rdata_o = chim_linmem_base_q;
        CSR_CHIM_LINMEM_LIM: csr_rdata_o = chim_linmem_lim_q;
        CSR_CHIM_WDT_QUOTA:  csr_rdata_o = {32'd0, chim_wdt_cnt_q};
        CSR_CHIM_STATUS:     csr_rdata_o = CHIMERA_V32_NANO_EN
                                         ? v32_ustate_i
                                         : {nano_oob64_c[15:0],
                                            total_cstack_ops64_c[15:0],
                                            total_uoc_hits64_c[15:0],
                                            nano_uoc_miss64_c[15:0]};
        CSR_CHIM_LOCAL_IDX:  csr_rdata_o = CHIMERA_V32_NANO_EN ? v32_sp_bound_q : {57'd0, chim_local_idx_q};
        CSR_CHIM_LOCAL_DATA: csr_rdata_o = CHIMERA_V32_NANO_EN ? v32_vm_ctx_q   : g_local_rdata_i;
        CSR_CHIM_TRAP_INFO:  csr_rdata_o = CHIMERA_V32_NANO_EN
                                         ? v32_helper_base_q
                                         : {53'd0, chim_wdt_trap_seen_q, chim_oob_trap_seen_q,
                                            chim_guest_ret_seen_q, chim_last_trap_q};
        CSR_CHIM_CRC_LIVE:   csr_rdata_o = CHIMERA_V32_NANO_EN ? v32_obj_cfg_i  : {nano_active_hash_i, nano_crc32c_live_i};
        CSR_CHIM_GUEST_CNT:  csr_rdata_o = CHIMERA_V32_NANO_EN ? v32_tag_cfg0_i : 64'(chim_guest_cnt_q);
        CSR_CHIM_PMU_UOC:    csr_rdata_o = CHIMERA_V32_NANO_EN ? v32_tag_cfg1_i : {nano_uoc_miss64_c[31:0], total_uoc_hits64_c[31:0]};
        CSR_CHIM_PMU_SEC:    csr_rdata_o = CHIMERA_V32_NANO_EN ? v32_tag_cfg2_i : {nano_oob64_c[31:0], total_cstack_ops64_c[31:0]};
        CSR_CHIM_CF_TBL:     csr_rdata_o = CHIMERA_V32_NANO_EN ? v32_tag_cfg3_i : {48'd0, g_cf_valid_i};
        CSR_CHIM_GSUB_CFG:   csr_rdata_o = {60'd0, g_greg_flags_i};
        CSR_CHIM_VSUB_CFG:   csr_rdata_o = {59'd0, g_vsp_i};
        CSR_CHIM_VLOC_MASK:  csr_rdata_o = CHIMERA_V32_NANO_EN ? v32_safepoint_q   : {32'd0, chim_vloc_mask_q};
        CSR_CHIM_RET_SENT:   csr_rdata_o = CHIMERA_V32_NANO_EN ? v32_sp_hi_bound_q : {32'd0, chim_ret_sentinel_q};
        CSR_CHIM_VPU_PMU:    csr_rdata_o = CHIMERA_V32_NANO_EN ? v32_patch_ctrl_q  : 64'(vpu_ops_cnt_q);
        CSR_CHIM_UOC_HITS64: csr_rdata_o = total_uoc_hits64_c;
        CSR_CHIM_UOC_MISS64: csr_rdata_o = CHIMERA_V32_NANO_EN ? v32_patch_idx_q   : nano_uoc_miss64_c;
        CSR_CHIM_PATCH_STAT: csr_rdata_o = {nano_crc32c_live_i, 16'd0, v32_patch_epoch_i,
                                            3'd0, v32_hook_active_i, v32_crc_ok_i,
                                            v32_patch_locked_i, v32_pack_ready_i,
                                            (chim_mode_key_q != 8'd0)};
        CSR_CHIM_CSTACK_OPS64:csr_rdata_o= total_cstack_ops64_c;
        CSR_CHIM_OOB_TRAPS64:csr_rdata_o = nano_oob64_c;
        CSR_BPU_PREDS64:     csr_rdata_o = bpu_pmu_preds_i;
        CSR_BPU_MISPREDS64:  csr_rdata_o = bpu_pmu_mispreds_i;
        CSR_CHIM_CODE_BASE:  csr_rdata_o = chim_code_base_q;
        CSR_CHIM_CF_BASE:    csr_rdata_o = chim_cf_base_q;
        CSR_CHIM_FTBL_WR:    csr_rdata_o = {56'd0, g_gcsp_i};
        CSR_CHIM_ITBL_WR:    csr_rdata_o = {16'd0, chim_linmem_max_q, g_itbl_len_i};
        CSR_MCU_PWR_STAT:    csr_rdata_o = {48'd0, 8'h45, mstatus_q[10:9], mstatus_q[14:13],
                                            l0_dtcm_en_i, sram_sleep_en_i, vpu_fp_clken_i, nano_warm_clk_en_i};
        CSR_FP_OPS64:        csr_rdata_o = 64'(fp_ops_cnt_q);
        CSR_FP_DUAL64:       csr_rdata_o = {fp_dual2_cnt_q, fp_dual_mix_cnt_q};
        CSR_CHIM_CODE_LIM:   csr_rdata_o = {32'd0, chim_code_lim_q};
        CSR_CHIM_CF_LIM:     csr_rdata_o = {32'd0, chim_cf_lim_q};
        CSR_MCU_BUS_ERR:     csr_rdata_o = {stb_bus_err_i, stb_bus_err_adr_i[62:0]};
        // v5.5 L1D & MMU/TLB 64-Bit PMU CSRs (0x7E5..0x7EA)
        CSR_L1D_PMU_HITS64:  csr_rdata_o = l1d_pmu_hits_i;
        CSR_L1D_PMU_MISS64:  csr_rdata_o = l1d_pmu_misses_i;
        CSR_MMU_PMU_HITS64:  csr_rdata_o = mmu_pmu_hits_i;
        CSR_MMU_PMU_MISS64:  csr_rdata_o = mmu_pmu_misses_i;
        CSR_MMU_PMU_WALKS64: csr_rdata_o = mmu_pmu_walks_i;
        CSR_MMU_PMU_FAULT64: csr_rdata_o = mmu_pmu_faults_i;
        // v3.2 U/S/M Runtime CSR Aliases (0x805..0x808)
        CSR_CHIM_U_VM_CTX:      csr_rdata_o = CHIMERA_V32_NANO_EN ? v32_vm_ctx_q      : 64'd0;
        CSR_CHIM_U_HELPER_BASE: csr_rdata_o = CHIMERA_V32_NANO_EN ? v32_helper_base_q : 64'd0;
        CSR_CHIM_U_IC_FILL:     csr_rdata_o = 64'd0;
        CSR_CHIM_U_IC_INV:      csr_rdata_o = 64'd0;
        default:             csr_rdata_o = 64'd0;
      endcase
    end

    op_v = csr_imm_form_i ? {59'd0, csr_rs1_idx_i} : csr_rs1_val_i;
    case (csr_op_i)
      mosaic_pkg::CSR_RW: csr_wdata_o = op_v;
      mosaic_pkg::CSR_RS: csr_wdata_o = csr_rdata_o | op_v;
      mosaic_pkg::CSR_RC: csr_wdata_o = csr_rdata_o & ~op_v;
      default:            csr_wdata_o = csr_rdata_o;
    endcase
  end

  // Exact Priv Spec 3.1.9 next software SEIP latch value (independent of external irq_seip_i pin!)
  wire        csr_op_b9_c      = csr_imm_form_i ? 1'b0 : csr_rs1_val_i[9];
  wire        seip_next_c      = (csr_op_i == mosaic_pkg::CSR_RW) ? csr_op_b9_c
                               : (csr_op_i == mosaic_pkg::CSR_RS) ? (seip_q |  csr_op_b9_c)
                               : (csr_op_i == mosaic_pkg::CSR_RC) ? (seip_q & ~csr_op_b9_c)
                                                                  : seip_q;
  wire        mepc_allow_odd_c = CHIMERA_V32_NANO_EN && ((chim_mode_key_q != 8'd0) || (chim_saved_mode_q != 8'd0));

  assign pmp_csr_we_o = !trap_req_i.valid && !mret_en_i && !(MMU_EN && sret_en_i) &&
                        csr_wr_en_i && csr_legal_o && is_pmp_csr_c;
  wire satp_mode_ok_c = (csr_wdata_o[63:60] == 4'd0) || (csr_wdata_o[63:60] == 4'd8);
  assign satp_write_o = MMU_EN && !trap_req_i.valid && !mret_en_i && !sret_en_i &&
                        csr_wr_en_i && csr_legal_o && (csr_addr_i == CSR_SATP) && satp_mode_ok_c;

  // =========================================================================
  // 3. Sequential CSR / Privilege / PMU / WDT / Trap Commit
  // =========================================================================
`ifdef GOWIN_FPGA_FIT
  // GW5AST-138B FPGA-Fit: reset-free 64b CSR payload registers (704 FFs off rst_i -> clean DFFE CE packing!)
  wire csr_trap_del_c = trap_req_i.valid &&
                        trap_is_delegated(MMU_EN, eff_priv_c, trap_req_i.cause, medeleg_q, mideleg_q);
  wire csr_trap_m_c   = trap_req_i.valid && !csr_trap_del_c;
  wire csr_wr_ok_c    = !trap_req_i.valid && !mret_en_i && !(MMU_EN && sret_en_i) &&
                        csr_wr_en_i && csr_legal_o;

  always_ff @(posedge clk_i) begin : ff_csr_data_fit
    if (csr_trap_del_c) begin
      sepc_q   <= trap_req_i.epc;
      scause_q <= trap_req_i.cause;
      stval_q  <= trap_req_i.tval;
    end else if (csr_wr_ok_c && MMU_EN) begin
      if (csr_addr_i == CSR_SEPC)   sepc_q   <= {csr_wdata_o[63:1], 1'b0};
      if (csr_addr_i == CSR_SCAUSE) scause_q <= csr_wdata_o;
      if (csr_addr_i == CSR_STVAL)  stval_q  <= csr_wdata_o;
    end
    if (csr_trap_m_c) begin
      mepc_q   <= trap_req_i.epc;
      mcause_q <= trap_req_i.cause;
      mtval_q  <= trap_req_i.tval;
    end else if (csr_wr_ok_c) begin
      if (csr_addr_i == CSR_MEPC)   mepc_q   <= {csr_wdata_o[63:1], mepc_allow_odd_c ? csr_wdata_o[0] : 1'b0};
      if (csr_addr_i == CSR_MCAUSE) mcause_q <= csr_wdata_o;
      if (csr_addr_i == CSR_MTVAL)  mtval_q  <= csr_wdata_o;
    end
    if (csr_wr_ok_c) begin
      if (csr_addr_i == CSR_MSCRATCH)                mscratch_q         <= csr_wdata_o;
      if (MMU_EN && (csr_addr_i == CSR_SSCRATCH))    sscratch_q         <= csr_wdata_o;
      if (MMU_EN && (csr_addr_i == CSR_STVEC))       stvec_q            <= {csr_wdata_o[63:2], 2'b00};
      if (csr_addr_i == CSR_CHIM_XCMD)               chim_xcmd_arg_q    <= {8'd0, csr_wdata_o[63:8]};
      if (csr_addr_i == CSR_CHIM_CFG_DATA)           chim_cfg_data_q    <= csr_wdata_o;
      if (CHIMERA_V32_NANO_EN && (eff_priv_c == PRIV_M) && (csr_addr_i == CSR_CHIM_VPU_PMU))
        chim_xcmd_arg_q <= {8'd0, csr_wdata_o[63:8]};
      if (CHIMERA_V32_NANO_EN && (eff_priv_c == PRIV_M) && (csr_addr_i == CSR_CHIM_UOC_HITS64))
        chim_cfg_data_q <= csr_wdata_o;
      if (csr_addr_i == CSR_CHIM_LINMEM_BASE)        chim_linmem_base_q <= csr_wdata_o;
      if (csr_addr_i == CSR_CHIM_CODE_BASE)          chim_code_base_q   <= csr_wdata_o;
      if (csr_addr_i == CSR_CHIM_CF_BASE)            chim_cf_base_q     <= csr_wdata_o;
    end
  end
`endif

  always_ff @(posedge clk_i) begin : ff_csr_pmu
    if (rst_i) begin
      priv_q                <= PRIV_M;
      mstatus_q             <= MMU_EN ? MSTATUS_RESET_MMU : MSTATUS_RESET;
      mie_q                 <= 64'd0;
      mtvec_q               <= RESET_PC;
`ifndef GOWIN_FPGA_FIT
      mscratch_q            <= 64'd0;
      mepc_q                <= 64'd0;
      mcause_q              <= 64'd0;
      mtval_q               <= 64'd0;
`endif
      medeleg_q             <= 64'd0;
      mideleg_q             <= 64'd0;
      mcounteren_q          <= 64'd0;
      menvcfg_q             <= 64'd0;
`ifndef GOWIN_FPGA_FIT
      stvec_q               <= 64'd0;
      sscratch_q            <= 64'd0;
      sepc_q                <= 64'd0;
      scause_q              <= 64'd0;
      stval_q               <= 64'd0;
`endif
      scounteren_q          <= 64'd0;
      senvcfg_q             <= 64'd0;
      satp_q                <= 64'd0;
      ssip_q                <= 1'b0;
      stip_q                <= 1'b0;
      seip_q                <= 1'b0;

      mcycle_q              <= 64'd0;
      minstret_q            <= 64'd0;
      fflags_q              <= 5'd0;
      frm_q                 <= 3'd0;
      vstart_q              <= 7'd0;
      vxsat_q               <= 1'b0;
      vxrm_q                <= 2'd0;
      vl_q                  <= 8'd4;
`ifdef GOWIN_FPGA_FIT
      vtype_vill_q          <= 1'b0;
      vtype_lo_q            <= 9'h010;
`else
      vtype_q               <= 64'h0000_0000_0000_0010;
`endif
      vpu_ops_cnt_q         <= '0;
      fp_ops_cnt_q          <= '0;
      fp_dual2_cnt_q        <= 32'd0;
      fp_dual_mix_cnt_q     <= 32'd0;

`ifndef GOWIN_FPGA_FIT
      nano_uoc_hits_hi_q    <= 32'd0;
      nano_uoc_miss_hi_q    <= 32'd0;
      nano_cstack_hi_q      <= 32'd0;
      nano_oob_hi_q         <= 32'd0;
      nano_uoc_hits_msb_q   <= 1'b0;
      nano_uoc_miss_msb_q   <= 1'b0;
      nano_cstack_msb_q     <= 1'b0;
      nano_oob_msb_q        <= 1'b0;
`endif

      chim_mode_key_q       <= 8'd0;
      chim_saved_mode_q     <= 8'd0;
      chim_cond_pop_op_q    <= 8'hFF;
      chim_cfg_lock_q       <= 2'b00;
      chim_op_byte_sel_q    <= 1'b0;
      chim_cfg_op_q         <= 2'd0;
      chim_cfg_idx_q        <= 8'd0;
`ifndef GOWIN_FPGA_FIT
      chim_linmem_base_q    <= 64'd0;
`endif
      chim_linmem_lim_q     <= 64'd0;
      chim_linmem_max_q     <= 32'h0001_0000;
      chim_wdt_cnt_q        <= 32'd0;
      chim_wdt_eq1_q        <= 1'b0;
      chim_local_idx_q      <= 7'd0;
      chim_guest_cnt_q      <= '0;
      chim_vloc_mask_q      <= 32'd0;
      chim_ret_sentinel_q   <= 32'hFFFF_FFFE;
`ifndef GOWIN_FPGA_FIT
      chim_code_base_q      <= 64'd0;
`endif
      chim_code_lim_q       <= 32'd0;
`ifndef GOWIN_FPGA_FIT
      chim_cf_base_q        <= 64'd0;
`endif
      chim_cf_lim_q         <= 32'd0;
      chim_code_bounds_wr_q <= 1'b0;
      stb_bus_err_clr_q     <= 1'b0;

      chim_xcmd_v_q         <= 1'b0;
      chim_xcmd_op_q        <= 3'd0;
`ifndef GOWIN_FPGA_FIT
      chim_xcmd_arg_q       <= 64'd0;
`endif
      chim_cfg_v_q          <= 1'b0;
`ifndef GOWIN_FPGA_FIT
      chim_cfg_data_q       <= 64'd0;
`endif
      chim_cstack_flush_q   <= 1'b0;
      chim_guest_flush_q    <= 1'b0;

      chim_xcmd_ok_lat_q    <= 1'b0;
      chim_xcmd_rej_lat_q   <= 1'b0;
      chim_xcmd_fault_lat_q <= 8'd0;
      chim_last_trap_q      <= 8'd0;
      chim_guest_ret_seen_q <= 1'b0;
      chim_oob_trap_seen_q  <= 1'b0;
      chim_wdt_trap_seen_q  <= 1'b0;

      v32_mode_hi_q         <= 48'd0;
      v32_sp_bound_q        <= 64'd0;
      v32_sp_hi_bound_q     <= 64'd0;
      v32_vm_ctx_q          <= 64'd0;
      v32_helper_base_q     <= 64'd0;
      v32_safepoint_q       <= 64'd0;
      v32_patch_ctrl_q      <= 64'd0;
      v32_patch_idx_q       <= 64'd0;
      chim_bailout_active_q <= 1'b0;
      v32_cfg_op_q          <= 5'd0;
      v32_cfg_idx_q         <= 11'd0;
      v32_ustate_we_q       <= 1'b0;
      v32_ustate_wdata_q    <= 64'd0;
      v32_helper_base_we_q  <= 1'b0;
      v32_ic_fill_we_q      <= 1'b0;
      v32_ic_fill_data_q    <= 64'd0;
      v32_ic_inv_q          <= 1'b0;
      v32_trap_ret_q        <= 1'b0;
      v32_safepoint_we_q    <= 1'b0;
    end else begin
      mcycle_q              <= mcycle_q + 64'd1;
      chim_xcmd_v_q         <= 1'b0;
      chim_cfg_v_q          <= 1'b0;
      chim_cstack_flush_q   <= 1'b0;
      chim_guest_flush_q    <= 1'b0;
      v32_ustate_we_q       <= 1'b0;
      v32_helper_base_we_q  <= 1'b0;
      v32_ic_fill_we_q      <= 1'b0;
      v32_ic_inv_q          <= 1'b0;
      v32_trap_ret_q        <= 1'b0;
      v32_safepoint_we_q    <= 1'b0;
      chim_code_bounds_wr_q <= 1'b0;
      stb_bus_err_clr_q     <= 1'b0;

      if (retire_cnt_i != 4'd0)
        minstret_q       <= minstret_q + {60'd0, retire_cnt_i};
      if (guest_retire_cnt_i != 4'd0)
        chim_guest_cnt_q <= chim_guest_cnt_q + CSR_PMU_W'(guest_retire_cnt_i);
      if (vpu_ops_inc_i)      vpu_ops_cnt_q    <= vpu_ops_cnt_q + CSR_PMU_W'(1);
      if (fp_ops_inc_i != 2'd0) fp_ops_cnt_q   <= fp_ops_cnt_q + CSR_PMU_W'(fp_ops_inc_i);
      if (fp_dual2_inc_i)     fp_dual2_cnt_q   <= fp_dual2_cnt_q + 32'd1;
      if (fp_dual_mix_inc_i)  fp_dual_mix_cnt_q<= fp_dual_mix_cnt_q + 32'd1;
      if (vstart_clr_i)       vstart_q         <= 7'd0;

      if (vpu_flags_we_i || fp_flags_we_i) begin
        fflags_q <= fflags_q | (vpu_flags_we_i ? vpu_fflags_i : 5'd0) | (fp_flags_we_i ? fp_fflags_i : 5'd0);
      end
      if (vpu_flags_we_i) begin
        vxsat_q  <= vxsat_q  | vpu_vxsat_i;
        vstart_q <= 7'd0;
      end
      // [P0-CORE-VFP-FS]: Dirty mstatus.FS on scalar FP OR vector FP modifying fflags!
      if ((fp_dirty_i || (vpu_flags_we_i && (vpu_fflags_i != 5'd0))) && mstatus_fs_on_c)
        mstatus_q[14:13] <= 2'b11;
      // [P1-CORE-VS-DIRTY]: Decouple mstatus.VS dirty from vpu_ops_inc_i so vector stores (vse*/vs1r.v)
      // and vmv.x.s do NOT spuriously dirty VS when vstart == 0!
      if ((vs_dirty_i || vset_we_i || (vstart_clr_i && (vstart_q != 7'd0)) ||
           (vpu_flags_we_i && (vpu_vxsat_i || (vstart_q != 7'd0)))) && mstatus_vs_on_c)
        mstatus_q[10:9] <= 2'b11;
      if (vset_we_i) begin
`ifdef GOWIN_FPGA_FIT
        vtype_vill_q <= vset_vtype_i[63];
        vtype_lo_q   <= vset_vtype_i[8:0];
`else
        vtype_q  <= vset_vtype_i;
`endif
        vl_q     <= vset_vl_i;
        vstart_q <= 7'd0;
      end

`ifndef GOWIN_FPGA_FIT
      // 64-bit MSB-wrap extension for unmodified canonical 32-bit counters
      nano_uoc_hits_msb_q <= nano_pmu_uoc_hits_i[31];
      nano_uoc_miss_msb_q <= nano_pmu_uoc_misses_i[31];
      nano_cstack_msb_q   <= nano_pmu_cstack_ops_i[31];
      nano_oob_msb_q      <= nano_pmu_oob_traps_i[31];
      if (nano_uoc_hits_msb_q && !nano_pmu_uoc_hits_i[31])   nano_uoc_hits_hi_q <= nano_uoc_hits_hi_q + 32'd1;
      if (nano_uoc_miss_msb_q && !nano_pmu_uoc_misses_i[31]) nano_uoc_miss_hi_q <= nano_uoc_miss_hi_q + 32'd1;
      if (nano_cstack_msb_q   && !nano_pmu_cstack_ops_i[31]) nano_cstack_hi_q   <= nano_cstack_hi_q   + 32'd1;
      if (nano_oob_msb_q      && !nano_pmu_oob_traps_i[31])  nano_oob_hi_q      <= nano_oob_hi_q      + 32'd1;
`endif

      // Latch Chimera-Nano XCMD status
      if (nano_xcmd_ok_i) begin
        chim_xcmd_ok_lat_q    <= 1'b1;
        chim_xcmd_rej_lat_q   <= 1'b0;
        chim_xcmd_fault_lat_q <= 8'd0;
      end else if (nano_xcmd_reject_i) begin
        chim_xcmd_ok_lat_q    <= 1'b0;
        chim_xcmd_rej_lat_q   <= 1'b1;
        chim_xcmd_fault_lat_q <= nano_xcmd_fault_i;
      end

      // Hardware I16 Cycle Watchdog (counts down ONLY while in guest mode!)
      if ((chim_mode_key_q != 8'd0) && (chim_wdt_cnt_q > 32'd1)) begin
        chim_wdt_cnt_q <= chim_wdt_cnt_q - 32'd1;
        chim_wdt_eq1_q <= (chim_wdt_cnt_q == 32'd2);
      end

      if (g_linmem_grow_we_i) begin
        chim_linmem_lim_q <= g_linmem_grow_lim_i;
      end

      // Authoritative Trap / MRET / SRET / CSR Write Priority
      if (trap_req_i.valid) begin
        if (trap_is_delegated(MMU_EN, eff_priv_c, trap_req_i.cause, medeleg_q, mideleg_q)) begin
`ifndef GOWIN_FPGA_FIT
          sepc_q       <= trap_req_i.epc;
          scause_q     <= trap_req_i.cause;
          stval_q      <= trap_req_i.tval;
`endif
          mstatus_q[5] <= mstatus_q[1];
          mstatus_q[1] <= 1'b0;
          mstatus_q[8] <= eff_priv_c[0]; // SPP: 0=U, 1=S
          priv_q       <= PRIV_S;
        end else begin
`ifndef GOWIN_FPGA_FIT
          mepc_q            <= trap_req_i.epc;
          mcause_q          <= trap_req_i.cause;
          mtval_q           <= trap_req_i.tval;
`endif
          mstatus_q[7]      <= mstatus_q[3];
          mstatus_q[3]      <= 1'b0;
          if (MMU_EN) begin
            mstatus_q[12:11] <= eff_priv_c;
            priv_q           <= PRIV_M;
          end
        end
        if (CHIMERA_V32_NANO_EN && (chim_mode_key_q == 8'd0) && chim_bailout_active_q) begin
          // Preempted/trapped inside native C BAILOUT_HELPER: preserve saved_pack_id & bailout flag!
          chim_saved_mode_q     <= chim_saved_mode_q;
          chim_bailout_active_q <= 1'b1;
        end else begin
          chim_saved_mode_q     <= trap_req_i.save_guest_mode ? chim_mode_key_q : 8'd0;
          chim_bailout_active_q <= 1'b0;
        end
        chim_mode_key_q   <= 8'd0;
        if (trap_req_i.clear_wdt) begin
          chim_wdt_cnt_q <= 32'd0;
          chim_wdt_eq1_q <= 1'b0;
        end
        if (trap_req_i.set_oob_seen)  chim_oob_trap_seen_q  <= 1'b1;
        if (trap_req_i.set_wdt_seen)  chim_wdt_trap_seen_q  <= 1'b1;
        if (trap_req_i.set_ret_seen)  chim_guest_ret_seen_q <= 1'b1;
        if (trap_req_i.set_last_trap) chim_last_trap_q      <= trap_req_i.last_trap;
      end else if (CHIMERA_V32_NANO_EN && v32_bail_fire_i) begin
        // 2-3c BAILOUT_HELPER / SOFT_FP64_BAILOUT: save active pack_id, enter native caller priv!
        chim_saved_mode_q     <= chim_mode_key_q;
        chim_mode_key_q       <= 8'd0;
        chim_bailout_active_q <= 1'b1;
      end else if (CHIMERA_V32_NANO_EN && v32_resume_fire_i) begin
        // Hardened CHIMERA.RESUME: atomically restore saved pack_id in caller privilege!
        chim_mode_key_q       <= v32_resume_pack_id_i;
        chim_saved_mode_q     <= 8'd0;
        chim_bailout_active_q <= 1'b0;
      end else if (mret_en_i) begin
        mstatus_q[3] <= mstatus_q[7];
        mstatus_q[7] <= 1'b1;
        if (MMU_EN) begin
          priv_q           <= mstatus_q[12:11];
          mstatus_q[12:11] <= PRIV_U;
          if (mstatus_q[12:11] != PRIV_M) mstatus_q[17] <= 1'b0; // Clear MPRV when MPP != M
        end
        if (CHIMERA_V32_NANO_EN) begin
          // Only enter guest mode when NOT returning to a preempted native C BAILOUT_HELPER!
          if (!chim_bailout_active_q && (chim_saved_mode_q != 8'd0)) begin
            chim_mode_key_q   <= chim_saved_mode_q;
            chim_saved_mode_q <= 8'd0;
          end
        end else begin
          chim_mode_key_q <= chim_saved_mode_q;
        end
        v32_trap_ret_q  <= 1'b1;
      end else if (MMU_EN && sret_en_i) begin
        priv_q          <= {1'b0, mstatus_q[8]}; // SPP: 0=U, 1=S
        mstatus_q[1]    <= mstatus_q[5];
        mstatus_q[5]    <= 1'b1;
        mstatus_q[8]    <= 1'b0;
        mstatus_q[17]   <= 1'b0; // SRET always clears MPRV
        if (CHIMERA_V32_NANO_EN && !chim_bailout_active_q && (chim_saved_mode_q != 8'd0)) begin
          chim_mode_key_q   <= chim_saved_mode_q;
          chim_saved_mode_q <= 8'd0;
        end
        v32_trap_ret_q  <= 1'b1;
      end else if (csr_wr_en_i && csr_legal_o) begin
        case (csr_addr_i)
          CSR_FFLAGS:   begin fflags_q <= csr_wdata_o[4:0]; mstatus_q[14:13] <= 2'b11; end
          CSR_FRM:      begin frm_q    <= csr_wdata_o[2:0]; mstatus_q[14:13] <= 2'b11; end
          CSR_FCSR:     begin fflags_q <= csr_wdata_o[4:0]; frm_q <= csr_wdata_o[7:5]; mstatus_q[14:13] <= 2'b11; end
          CSR_VSTART:   begin vstart_q <= csr_wdata_o[6:0]; mstatus_q[10:9]  <= 2'b11; end
          CSR_VXSAT:    begin vxsat_q  <= csr_wdata_o[0];   mstatus_q[10:9]  <= 2'b11; end
          CSR_VXRM:     begin vxrm_q   <= csr_wdata_o[1:0]; mstatus_q[10:9]  <= 2'b11; end
          CSR_VCSR:     begin vxsat_q  <= csr_wdata_o[0];   vxrm_q <= csr_wdata_o[2:1]; mstatus_q[10:9] <= 2'b11; end

          // S-Mode Supervisor CSR Writes (MMU_EN=1)
          CSR_SSTATUS: begin
            if (MMU_EN) begin
              mstatus_q[1]     <= csr_wdata_o[1];
              mstatus_q[5]     <= csr_wdata_o[5];
              mstatus_q[8]     <= csr_wdata_o[8];
              mstatus_q[10:9]  <= csr_wdata_o[10:9];
              mstatus_q[14:13] <= csr_wdata_o[14:13];
              mstatus_q[18]    <= csr_wdata_o[18];
              mstatus_q[19]    <= csr_wdata_o[19];
            end
          end
          CSR_SIE: begin
            if (MMU_EN) begin
              logic [63:0] s_mask_v;
              s_mask_v = mideleg_q & 64'h0000_0000_0000_0222;
              mie_q   <= (mie_q & ~s_mask_v) | (csr_wdata_o & s_mask_v);
            end
          end
`ifndef GOWIN_FPGA_FIT
          CSR_STVEC:      if (MMU_EN) stvec_q      <= {csr_wdata_o[63:2], 2'b00};
`endif
          CSR_SCOUNTEREN: if (MMU_EN) scounteren_q <= {61'd0, csr_wdata_o[2:0]};
          CSR_SENVCFG:    if (MMU_EN) senvcfg_q    <= {63'd0, csr_wdata_o[0]};
`ifndef GOWIN_FPGA_FIT
          CSR_SSCRATCH:   if (MMU_EN) sscratch_q   <= csr_wdata_o;
          CSR_SEPC:       if (MMU_EN) sepc_q       <= {csr_wdata_o[63:1], 1'b0};
          CSR_SCAUSE:     if (MMU_EN) scause_q     <= csr_wdata_o;
          CSR_STVAL:      if (MMU_EN) stval_q      <= csr_wdata_o;
`endif
          CSR_SIP: begin
            if (MMU_EN && mideleg_q[1]) ssip_q <= csr_wdata_o[1];
          end
          CSR_SATP: begin
            if (MMU_EN && satp_mode_ok_c) begin
              satp_q <= csr_wdata_o;
            end
          end

          // M-Mode Standard CSR Writes
          CSR_MSTATUS: begin
            if (MMU_EN) begin
              logic [1:0] next_mpp_v;
              next_mpp_v = (csr_wdata_o[12:11] == 2'b10) ? mstatus_q[12:11] : csr_wdata_o[12:11];
              mstatus_q  <= {28'd0, 2'b10, 2'b10, 9'd0,
                             csr_wdata_o[22:17], 2'd0, csr_wdata_o[14:13], next_mpp_v,
                             csr_wdata_o[10:9], csr_wdata_o[8], csr_wdata_o[7], 1'b0,
                             csr_wdata_o[5], 1'b0, csr_wdata_o[3], 1'b0, csr_wdata_o[1], 1'b0};
            end else begin
              mstatus_q  <= {49'd0, csr_wdata_o[14:13], 2'b11, csr_wdata_o[10:9], 1'b0,
                             csr_wdata_o[7], 3'd0, csr_wdata_o[3], 3'd0};
            end
          end
          CSR_MEDELEG:    if (MMU_EN) medeleg_q    <= csr_wdata_o & 64'h0000_0000_0000_B3FF;
          CSR_MIDELEG:    if (MMU_EN) mideleg_q    <= csr_wdata_o & 64'h0000_0000_0000_0222;
          CSR_MIE:        mie_q        <= csr_wdata_o & (MMU_EN ? 64'h0000_0000_0000_0AAA : 64'h0000_0000_0000_0888);
          CSR_MTVEC:      mtvec_q      <= {csr_wdata_o[63:2], 2'b00};
          CSR_MCOUNTEREN: if (MMU_EN) mcounteren_q <= {61'd0, csr_wdata_o[2:0]};
          CSR_MENVCFG:    if (MMU_EN) menvcfg_q    <= csr_wdata_o & 64'h4000_0000_0000_0001;
`ifndef GOWIN_FPGA_FIT
          CSR_MSCRATCH:   mscratch_q   <= csr_wdata_o;
          CSR_MEPC:       mepc_q       <= {csr_wdata_o[63:1], mepc_allow_odd_c ? csr_wdata_o[0] : 1'b0};
          CSR_MCAUSE:     mcause_q     <= csr_wdata_o;
          CSR_MTVAL:      mtval_q      <= csr_wdata_o;
`endif
          CSR_MIP: begin
            if (MMU_EN) begin
              ssip_q <= csr_wdata_o[1];
              stip_q <= csr_wdata_o[5];
              seip_q <= seip_next_c;
            end
          end

          CSR_CHIM_MODE: begin
            chim_mode_key_q       <= csr_wdata_o[7:0];
            chim_saved_mode_q     <= csr_wdata_o[15:8];
            v32_mode_hi_q         <= csr_wdata_o[63:16];
            chim_bailout_active_q <= csr_wdata_o[48];
            chim_cond_pop_op_q    <= csr_wdata_o[23:16];
            if (!CHIMERA_V32_NANO_EN && csr_wdata_o[24]) chim_cstack_flush_q <= 1'b1;
            if (!CHIMERA_V32_NANO_EN && csr_wdata_o[25]) begin
              chim_guest_flush_q <= 1'b1;
              fflags_q           <= 5'd0;
              vxsat_q            <= 1'b0;
            end
            chim_cfg_lock_q    <= csr_wdata_o[27:26];
            chim_op_byte_sel_q <= csr_wdata_o[28];
          end
          CSR_CHIM_XCMD: begin
            if (eff_priv_c == PRIV_M) begin
              chim_xcmd_v_q   <= 1'b1;
              chim_xcmd_op_q  <= csr_wdata_o[2:0];
`ifndef GOWIN_FPGA_FIT
              chim_xcmd_arg_q <= {8'd0, csr_wdata_o[63:8]};
`endif
            end
          end
          CSR_CHIM_CFG_ADDR: begin
            if (eff_priv_c == PRIV_M) begin
              chim_cfg_op_q  <= csr_wdata_o[1:0];
              chim_cfg_idx_q <= csr_wdata_o[15:8];
              v32_cfg_op_q   <= csr_wdata_o[4:0];
              v32_cfg_idx_q  <= csr_wdata_o[18:8];
            end
          end
          CSR_CHIM_CFG_DATA: begin
            if (eff_priv_c == PRIV_M) begin
              chim_cfg_v_q    <= 1'b1;
`ifndef GOWIN_FPGA_FIT
              chim_cfg_data_q <= csr_wdata_o;
`endif
              if (CHIMERA_V32_NANO_EN && (v32_cfg_op_q == 5'd11) && (v32_cfg_idx_q[3:0] == 4'd5))
                v32_helper_base_q <= csr_wdata_o;
            end
          end
          CSR_CHIM_STATUS: begin
            if (CHIMERA_V32_NANO_EN) begin
              v32_ustate_we_q    <= 1'b1;
              v32_ustate_wdata_q <= csr_wdata_o;
            end
          end
          CSR_CHIM_LINMEM_BASE: begin
`ifndef GOWIN_FPGA_FIT
            chim_linmem_base_q <= csr_wdata_o;
`endif
            if (chim_code_lim_q == 32'd0) chim_code_bounds_wr_q <= 1'b1;
          end
          CSR_CHIM_LINMEM_LIM: begin
            chim_linmem_lim_q <= csr_wdata_o;
            if (chim_code_lim_q == 32'd0) chim_code_bounds_wr_q <= 1'b1;
          end
          CSR_CHIM_WDT_QUOTA: begin
            chim_wdt_cnt_q <= csr_wdata_o[31:0];
            chim_wdt_eq1_q <= (csr_wdata_o[31:0] == 32'd1);
          end
          CSR_CHIM_LOCAL_IDX: begin
            chim_local_idx_q <= csr_wdata_o[6:0];
            v32_sp_bound_q   <= csr_wdata_o;
          end
          CSR_CHIM_LOCAL_DATA: begin
            v32_vm_ctx_q <= csr_wdata_o;
          end
          CSR_CHIM_TRAP_INFO: begin
            if (CHIMERA_V32_NANO_EN) begin
              v32_helper_base_q    <= csr_wdata_o;
              v32_helper_base_we_q <= 1'b1;
            end
          end
          CSR_CHIM_GSUB_CFG: begin
            if (CHIMERA_V32_NANO_EN) begin
              v32_ic_fill_we_q   <= 1'b1;
              v32_ic_fill_data_q <= csr_wdata_o;
            end
          end
          CSR_CHIM_VSUB_CFG: begin
            if (CHIMERA_V32_NANO_EN) begin
              v32_ic_inv_q <= 1'b1;
            end
          end
          CSR_CHIM_VLOC_MASK: begin
            chim_vloc_mask_q   <= csr_wdata_o[31:0];
            v32_safepoint_q    <= csr_wdata_o;
            v32_safepoint_we_q <= CHIMERA_V32_NANO_EN;
          end
          CSR_CHIM_RET_SENT: begin
            chim_ret_sentinel_q <= csr_wdata_o[31:0];
            v32_sp_hi_bound_q   <= csr_wdata_o;
          end
          CSR_CHIM_VPU_PMU: begin
            if (CHIMERA_V32_NANO_EN && (eff_priv_c == PRIV_M)) begin
              // 0x7D4 CSR_CHIM_PATCH_CTRL triggers M-mode patch XCMD / lock pulse
              v32_patch_ctrl_q <= csr_wdata_o;
              chim_xcmd_v_q    <= 1'b1;
              chim_xcmd_op_q   <= csr_wdata_o[2:0];
`ifndef GOWIN_FPGA_FIT
              chim_xcmd_arg_q  <= {8'd0, csr_wdata_o[63:8]};
`endif
            end
          end
          CSR_CHIM_UOC_HITS64: begin
            if (CHIMERA_V32_NANO_EN && (eff_priv_c == PRIV_M)) begin
              // 0x7D5 CSR_CHIM_PATCH_DATA streams hook/patch cfg write using 0x7D6 index/op
              chim_cfg_v_q    <= 1'b1;
`ifndef GOWIN_FPGA_FIT
              chim_cfg_data_q <= csr_wdata_o;
`endif
              if ((v32_cfg_op_q == 5'd11) && (v32_cfg_idx_q[3:0] == 4'd5))
                v32_helper_base_q <= csr_wdata_o;
            end
          end
          CSR_CHIM_UOC_MISS64: begin
            if (CHIMERA_V32_NANO_EN && (eff_priv_c == PRIV_M)) begin
              // 0x7D6 CSR_CHIM_PATCH_IDX selects {cfg_idx[10:0], 3'd0, cfg_op[4:0]}
              v32_patch_idx_q <= csr_wdata_o;
              v32_cfg_op_q    <= csr_wdata_o[4:0];
              v32_cfg_idx_q   <= csr_wdata_o[18:8];
            end
          end
          CSR_CHIM_CODE_BASE: begin
`ifndef GOWIN_FPGA_FIT
            chim_code_base_q      <= csr_wdata_o;
`endif
            chim_code_bounds_wr_q <= 1'b1;
          end
          CSR_CHIM_CODE_LIM: begin
            chim_code_lim_q       <= csr_wdata_o[31:0];
            chim_code_bounds_wr_q <= 1'b1;
          end
          CSR_CHIM_CF_BASE: begin
`ifndef GOWIN_FPGA_FIT
            chim_cf_base_q        <= csr_wdata_o;
`endif
            chim_code_bounds_wr_q <= 1'b1;
          end
          CSR_CHIM_CF_LIM: begin
            chim_cf_lim_q         <= csr_wdata_o[31:0];
            chim_code_bounds_wr_q <= 1'b1;
          end
          CSR_MCU_BUS_ERR: begin
            if (!csr_wdata_o[63]) stb_bus_err_clr_q <= 1'b1;
          end
          CSR_CHIM_ITBL_WR: begin
            if (csr_wdata_o[63]) chim_linmem_max_q <= csr_wdata_o[47:16];
          end
          CSR_CHIM_U_VM_CTX: begin
            if (CHIMERA_V32_NANO_EN) v32_vm_ctx_q <= csr_wdata_o;
          end
          CSR_CHIM_U_HELPER_BASE: begin
            if (CHIMERA_V32_NANO_EN) begin
              v32_helper_base_q    <= csr_wdata_o;
              v32_helper_base_we_q <= 1'b1;
            end
          end
          CSR_CHIM_U_IC_FILL: begin
            if (CHIMERA_V32_NANO_EN) begin
              v32_ic_fill_we_q   <= 1'b1;
              v32_ic_fill_data_q <= csr_wdata_o;
            end
          end
          CSR_CHIM_U_IC_INV: begin
            if (CHIMERA_V32_NANO_EN) v32_ic_inv_q <= 1'b1;
          end
          default: ;
        endcase
      end
    end
  end

  // Exported State Assignments
  assign priv_o              = eff_priv_c;
  assign d_priv_o            = eff_d_priv_c;
  assign mtvec_o             = mtvec_q;
  assign mepc_o              = mepc_q;
  assign stvec_o             = stvec_q;
  assign sepc_o              = sepc_q;
  assign medeleg_o           = medeleg_q;
  assign mideleg_o           = mideleg_q;
  assign satp_mode_o         = MMU_EN ? satp_q[63:60] : 4'd0;
  assign satp_ppn_o          = MMU_EN ? satp_q[43:0]  : 44'd0;
  assign satp_asid_o         = MMU_EN ? satp_q[59:44] : 16'd0;
  assign mstatus_sum_o       = MMU_EN && mstatus_q[18];
  assign mstatus_mxr_o       = MMU_EN && mstatus_q[19];
  assign mstatus_tvm_o       = MMU_EN && mstatus_q[20];
  assign mstatus_tw_o        = MMU_EN && mstatus_q[21];
  assign mstatus_tsr_o       = MMU_EN && mstatus_q[22];
  assign menvcfg_pbmte_o     = MMU_EN && menvcfg_q[62];

  assign frm_o               = frm_q;
  assign vl_o                = vl_q;
  assign vtype_o             = vtype_q;
  assign vstart_o            = vstart_q;
  assign mcycle_o            = mcycle_q;
  assign minstret_o          = minstret_q;
  assign chim_mode_key_o       = chim_mode_key_q;
  assign chim_saved_mode_o     = chim_saved_mode_q;
  assign chim_bailout_active_o = chim_bailout_active_q;
  assign chim_cond_pop_op_o    = chim_cond_pop_op_q;
  assign chim_cfg_lock_o     = chim_cfg_lock_q;
  assign chim_op_byte_sel_o  = chim_op_byte_sel_q;
  assign chim_cfg_op_o       = chim_cfg_op_q;
  assign chim_cfg_idx_o      = chim_cfg_idx_q;
  assign chim_linmem_base_o  = chim_linmem_base_q;
  assign chim_linmem_lim_o   = chim_linmem_lim_q;
  assign chim_linmem_max_o   = chim_linmem_max_q;
  assign chim_local_idx_o    = chim_local_idx_q;
  assign chim_vloc_mask_o    = chim_vloc_mask_q;
  assign chim_ret_sentinel_o = chim_ret_sentinel_q;
  assign chim_code_base_o    = chim_code_base_q;
  assign chim_code_lim_o     = chim_code_lim_q;
  assign chim_cf_base_o      = chim_cf_base_q;
  assign chim_cf_lim_o       = chim_cf_lim_q;
  assign chim_code_bounds_wr_o = chim_code_bounds_wr_q;
  assign stb_bus_err_clr_o   = stb_bus_err_clr_q;

  assign chim_xcmd_v_o       = chim_xcmd_v_q;
  assign chim_xcmd_op_o      = chim_xcmd_op_q;
  assign chim_xcmd_arg_o     = chim_xcmd_arg_q;
  assign chim_cfg_v_o        = chim_cfg_v_q;
  assign chim_cfg_data_o     = chim_cfg_data_q;
  assign chim_cstack_flush_o = chim_cstack_flush_q;
  assign chim_guest_flush_o  = chim_guest_flush_q;

  assign chim_oob_traps_o    = nano_oob64_c;
  assign chim_cstack_ops_o   = total_cstack_ops64_c;

  // Export Chimera-Nano v3.2 4-CSR RTOS Context & Patch Bridge
  assign v32_mode_csr_o       = {v32_mode_hi_q[47:33], chim_bailout_active_q,
                                 v32_mode_hi_q[31:0], chim_saved_mode_q, chim_mode_key_q};
  assign v32_ustate_we_o      = v32_ustate_we_q;
  assign v32_ustate_wdata_o   = v32_ustate_wdata_q;
  assign v32_sp_bound_o       = v32_sp_bound_q;
  assign v32_sp_hi_bound_o    = v32_sp_hi_bound_q;
  assign v32_vm_ctx_o         = v32_vm_ctx_q;
  assign v32_helper_base_o    = v32_helper_base_q;
  assign v32_helper_base_we_o = v32_helper_base_we_q;
  assign v32_ic_fill_we_o     = v32_ic_fill_we_q;
  assign v32_ic_fill_data_o   = v32_ic_fill_data_q;
  assign v32_ic_inv_o         = v32_ic_inv_q;
  assign v32_safepoint_o      = v32_safepoint_q;
  assign v32_safepoint_we_o   = v32_safepoint_we_q;
  assign v32_cfg_op_o         = v32_cfg_op_q;
  assign v32_cfg_idx_o        = v32_cfg_idx_q;
  assign v32_trap_ret_o       = v32_trap_ret_q;

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_csr_ok_w = &{1'b0, g_osp_i[8:6], mstatus_q[63:23], mstatus_q[16:15],
                           mstatus_q[6], mstatus_q[4], mstatus_q[2], mstatus_q[0],
                           stb_bus_err_adr_i[63], menvcfg_q[63], menvcfg_q[61:0],
                           pmp_csr_rdata_i, v32_mode_hi_q[32], v32_bail_fire_i, v32_resume_fire_i, v32_resume_pack_id_i,
                           v32_obj_cfg_i, v32_tag_cfg0_i, v32_tag_cfg1_i, v32_tag_cfg2_i, v32_tag_cfg3_i};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : mcu_csr_pmu_trap

`default_nettype wire
`endif // MCU_CSR_PMU_TRAP_SV_
