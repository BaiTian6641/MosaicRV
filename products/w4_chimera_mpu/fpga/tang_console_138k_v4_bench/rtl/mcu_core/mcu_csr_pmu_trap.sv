// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_csr_pmu_trap.sv -- M-Mode / RVV / Chimera Supervisor CSR Bank, 64-Bit
// Hardware PMU Counters, I16 Guest Cycle Watchdog, & Trap / IRQ Controller.
//
// Features:
//   * Full M-mode (`mstatus`, `mie`, `mtvec`, `mscratch`, `mepc`, `mcause`,
//     `mtval`, `mip`, `mcycle`, `minstret`), FP (`fflags`, `frm`, `fcsr`),
//     RVV 1.0 (`vstart`, `vxsat`, `vxrm`, `vcsr`, `vl`, `vtype`, `vlenb`),
//     and Chimera-Nano Supervisor CSRs (`0x7C0..0x7DE`).
//   * 64-bit MSB-wrap extension around unmodified canonical frontend 32-bit
//     PMU counters (`UOC_HITS`, `UOC_MISS`, `CSTACK_OPS`, `OOB_TRAPS`) plus
//     native 64-bit `VPU_OPS`, `BPU_PREDS`, `BPU_MISPREDS`.
//   * Hardware `I16` Guest Cycle Watchdog Timer (counts ONLY in guest mode).
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
// ============================================================================

`ifndef MCU_CSR_PMU_TRAP_SV_
`define MCU_CSR_PMU_TRAP_SV_

`default_nettype none

module mcu_csr_pmu_trap #(
    parameter logic [63:0] RESET_PC = 64'h0000_0000_8000_0000
) (
    input  logic                    clk_i,
    input  logic                    rst_i,

    // Interrupts & Wall-Clock Time
    input  logic                    irq_msip_i,
    input  logic                    irq_mtip_i,
    input  logic                    irq_meip_i,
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

    output logic [63:0]             csr_rdata_o,
    output logic [63:0]             csr_wdata_o,
    output logic                    csr_legal_o,

    // Trap & MRET Commit Ports
    input  mcu_core_pkg::trap_req_t trap_req_i,
    input  logic                    mret_en_i,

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
    input  logic                    sram_sleep_en_i, // Active-high SRAM CEB standby (`sram_ceb_standby` when guest idle)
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

    // Exported Architectural / Chimera Supervisor State
    output logic [63:0]             mtvec_o,
    output logic [63:0]             mepc_o,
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
    output logic [63:0]             chim_cstack_ops_o
);

  import mcu_core_pkg::*;

  // =========================================================================
  // 1. Architectural CSR Registers
  // =========================================================================
  logic [63:0] mstatus_q, mie_q, mtvec_q, mscratch_q, mepc_q, mcause_q, mtval_q;
  logic [63:0] mcycle_q, minstret_q;
  logic [4:0]  fflags_q;
  logic [2:0]  frm_q;
  logic [6:0]  vstart_q;
  logic        vxsat_q;
  logic [1:0]  vxrm_q;
  logic [7:0]  vl_q;
  logic [63:0] vtype_q;
  logic [63:0] vpu_ops_cnt_q;
  logic [63:0] fp_ops_cnt_q;
  logic [31:0] fp_dual2_cnt_q;
  logic [31:0] fp_dual_mix_cnt_q;

  // 64-bit wrap extension for canonical 32-bit frontend PMUs
  logic [31:0] nano_uoc_hits_hi_q, nano_uoc_miss_hi_q, nano_cstack_hi_q, nano_oob_hi_q;
  logic        nano_uoc_hits_msb_q, nano_uoc_miss_msb_q, nano_cstack_msb_q, nano_oob_msb_q;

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
  logic [63:0] chim_guest_cnt_q;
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

  // 64-bit composed PMUs
  wire [63:0] nano_uoc_hits64_c    = {nano_uoc_hits_hi_q, nano_pmu_uoc_hits_i};
  wire [63:0] nano_uoc_miss64_c    = {nano_uoc_miss_hi_q, nano_pmu_uoc_misses_i};
  wire [63:0] nano_cstack64_c      = {nano_cstack_hi_q,   nano_pmu_cstack_ops_i};
  wire [63:0] nano_oob64_c         = {nano_oob_hi_q,      nano_pmu_oob_traps_i};
  wire [63:0] total_uoc_hits64_c   = nano_uoc_hits64_c + bsram_uoc_hits_i;
  wire [63:0] total_cstack_ops64_c = nano_cstack64_c   + gcstk_ops_i;

  // Interrupt priority encoder & mstatus.FS/VS/SD status
  wire        mstatus_fs_on_c = (mstatus_q[14:13] != 2'b00);
  wire        mstatus_vs_on_c = (mstatus_q[10:9]  != 2'b00);
  wire        mstatus_sd_c    = (mstatus_q[14:13] == 2'b11) || (mstatus_q[10:9] == 2'b11);
  wire [63:0] mstatus_rd_c    = {mstatus_sd_c, mstatus_q[62:0]};
  wire [63:0] mip64_c = {52'd0, irq_meip_i, 3'd0, irq_mtip_i, 3'd0, irq_msip_i, 3'd0};
  assign irq_pending_o   = ((mip64_c & mie_q) != 64'd0);
  assign irq_take_o      = mstatus_q[3] && irq_pending_o;
  assign wdt_exp_o       = (chim_mode_key_q != 8'd0) && chim_wdt_eq1_q;
  assign mstatus_fs_on_o = mstatus_fs_on_c;
  assign mstatus_vs_on_o = mstatus_vs_on_c;

  always_comb begin : comb_irq_prio
    if (mip64_c[11] && mie_q[11])    irq_cause_o = IRQ_CAUSE_MEI;
    else if (mip64_c[3] && mie_q[3]) irq_cause_o = IRQ_CAUSE_MSI;
    else                             irq_cause_o = IRQ_CAUSE_MTI;
  end

  // =========================================================================
  // 2. Combinational CSR Read & RMW Evaluator
  // =========================================================================
  always_comb begin : comb_csr
    logic [63:0] op_v;
    csr_rdata_o = 64'd0;
    csr_legal_o = 1'b1;

    case (csr_addr_i)
      CSR_FFLAGS:          begin csr_rdata_o = {59'd0, fflags_q};       if (!mstatus_fs_on_c) csr_legal_o = 1'b0; end
      CSR_FRM:             begin csr_rdata_o = {61'd0, frm_q};          if (!mstatus_fs_on_c) csr_legal_o = 1'b0; end
      CSR_FCSR:            begin csr_rdata_o = {56'd0, frm_q, fflags_q};if (!mstatus_fs_on_c) csr_legal_o = 1'b0; end
      CSR_VSTART:          begin csr_rdata_o = {57'd0, vstart_q};       if (!mstatus_vs_on_c) csr_legal_o = 1'b0; end
      CSR_VXSAT:           begin csr_rdata_o = {63'd0, vxsat_q};        if (!mstatus_vs_on_c) csr_legal_o = 1'b0; end
      CSR_VXRM:            begin csr_rdata_o = {62'd0, vxrm_q};         if (!mstatus_vs_on_c) csr_legal_o = 1'b0; end
      CSR_VCSR:            begin csr_rdata_o = {61'd0, vxrm_q, vxsat_q};if (!mstatus_vs_on_c) csr_legal_o = 1'b0; end
      CSR_VL:              begin csr_rdata_o = {56'd0, vl_q};           if (!mstatus_vs_on_c) csr_legal_o = 1'b0; end
      CSR_VTYPE:           begin csr_rdata_o = vtype_q;                 if (!mstatus_vs_on_c) csr_legal_o = 1'b0; end
      CSR_VLENB:           begin csr_rdata_o = 64'd16;                  if (!mstatus_vs_on_c) csr_legal_o = 1'b0; end
      CSR_MSTATUS:         csr_rdata_o = mstatus_rd_c;
      CSR_MISA:            csr_rdata_o = MISA_VAL;
      CSR_MIE:             csr_rdata_o = mie_q;
      CSR_MTVEC:           csr_rdata_o = mtvec_q;
      CSR_MSCRATCH:        csr_rdata_o = mscratch_q;
      CSR_MEPC:            csr_rdata_o = mepc_q;
      CSR_MCAUSE:          csr_rdata_o = mcause_q;
      CSR_MTVAL:           csr_rdata_o = mtval_q;
      CSR_MIP:             csr_rdata_o = mip64_c;
      CSR_MCYCLE,
      CSR_CYCLE:           csr_rdata_o = mcycle_q;
      CSR_MINSTRET,
      CSR_INSTRET:         csr_rdata_o = minstret_q;
      CSR_TIME:            csr_rdata_o = mtime_i;
      CSR_MVENDORID:       csr_rdata_o = 64'h0000_0000_4D53_5256; // "MSRV"
      CSR_MARCHID:         csr_rdata_o = 64'h0000_0000_0000_0004; // v4
      CSR_MIMPID:          csr_rdata_o = 64'h0000_0000_4E41_4E34; // "NAN4"
      CSR_MHARTID:         csr_rdata_o = 64'd0;

      CSR_CHIM_MODE:       csr_rdata_o = {nano_pmu_cstack_ops_i, 1'b0,
                                          nano_warm_clk_en_i, nano_native_bypass_i,
                                          chim_op_byte_sel_q, chim_cfg_lock_q, 2'd0,
                                          chim_cond_pop_op_q, chim_saved_mode_q, chim_mode_key_q};
      CSR_CHIM_XCMD:       csr_rdata_o = {15'd0, g_osp_i[5:0], nano_cstack_depth_i,
                                          nano_cfg_wr_cnt_i, nano_decode_epoch_i,
                                          chim_xcmd_fault_lat_q,
                                          chim_xcmd_rej_lat_q, chim_xcmd_ok_lat_q,
                                          nano_active_valid_i, nano_pack_state_i};
      CSR_CHIM_CFG_ADDR:   csr_rdata_o = {48'd0, chim_cfg_idx_q, 6'd0, chim_cfg_op_q};
      CSR_CHIM_CFG_DATA:   csr_rdata_o = {nano_active_hash_i, nano_crc32c_live_i};
      CSR_CHIM_LINMEM_BASE:csr_rdata_o = chim_linmem_base_q;
      CSR_CHIM_LINMEM_LIM: csr_rdata_o = chim_linmem_lim_q;
      CSR_CHIM_WDT_QUOTA:  csr_rdata_o = {32'd0, chim_wdt_cnt_q};
      CSR_CHIM_STATUS:     csr_rdata_o = {nano_oob64_c[15:0],
                                          total_cstack_ops64_c[15:0],
                                          total_uoc_hits64_c[15:0],
                                          nano_uoc_miss64_c[15:0]};
      CSR_CHIM_LOCAL_IDX:  csr_rdata_o = {57'd0, chim_local_idx_q};
      CSR_CHIM_LOCAL_DATA: csr_rdata_o = g_local_rdata_i;
      CSR_CHIM_TRAP_INFO:  csr_rdata_o = {53'd0, chim_wdt_trap_seen_q, chim_oob_trap_seen_q,
                                          chim_guest_ret_seen_q, chim_last_trap_q};
      CSR_CHIM_CRC_LIVE:   csr_rdata_o = {nano_active_hash_i, nano_crc32c_live_i};
      CSR_CHIM_GUEST_CNT:  csr_rdata_o = chim_guest_cnt_q;
      CSR_CHIM_PMU_UOC:    csr_rdata_o = {nano_uoc_miss64_c[31:0], total_uoc_hits64_c[31:0]};
      CSR_CHIM_PMU_SEC:    csr_rdata_o = {nano_oob64_c[31:0], total_cstack_ops64_c[31:0]};
      CSR_CHIM_CF_TBL:     csr_rdata_o = {48'd0, g_cf_valid_i};
      CSR_CHIM_GSUB_CFG:   csr_rdata_o = {60'd0, g_greg_flags_i};
      CSR_CHIM_VSUB_CFG:   csr_rdata_o = {59'd0, g_vsp_i};
      CSR_CHIM_VLOC_MASK:  csr_rdata_o = {32'd0, chim_vloc_mask_q};
      CSR_CHIM_RET_SENT:   csr_rdata_o = {32'd0, chim_ret_sentinel_q};
      CSR_CHIM_VPU_PMU:    csr_rdata_o = vpu_ops_cnt_q;
      CSR_CHIM_UOC_HITS64: csr_rdata_o = total_uoc_hits64_c;
      CSR_CHIM_UOC_MISS64: csr_rdata_o = nano_uoc_miss64_c;
      CSR_CHIM_CSTACK_OPS64:csr_rdata_o= total_cstack_ops64_c;
      CSR_CHIM_OOB_TRAPS64:csr_rdata_o = nano_oob64_c;
      CSR_BPU_PREDS64:     csr_rdata_o = bpu_pmu_preds_i;
      CSR_BPU_MISPREDS64:  csr_rdata_o = bpu_pmu_mispreds_i;
      CSR_CHIM_CODE_BASE:  csr_rdata_o = chim_code_base_q;
      CSR_CHIM_CF_BASE:    csr_rdata_o = chim_cf_base_q;
      CSR_CHIM_FTBL_WR:    csr_rdata_o = {56'd0, g_gcsp_i};
      CSR_CHIM_ITBL_WR:    csr_rdata_o = {16'd0, chim_linmem_max_q, g_itbl_len_i};
      // [2] sram_sleep_en_i reports SRAM CEB standby (`sram_ceb_standby`: CEB=1 clock-off standby
      //     when guest frontend is idle; ECOS 55nm macros tie dedicated .PWD/.RET/.NAP pins to 0).
      CSR_MCU_PWR_STAT:    csr_rdata_o = {48'd0, 8'h45, mstatus_q[10:9], mstatus_q[14:13],
                                          l0_dtcm_en_i, sram_sleep_en_i, vpu_fp_clken_i, nano_warm_clk_en_i};
      CSR_FP_OPS64:        csr_rdata_o = fp_ops_cnt_q;
      CSR_FP_DUAL64:       csr_rdata_o = {fp_dual2_cnt_q, fp_dual_mix_cnt_q};
      CSR_CHIM_CODE_LIM:   csr_rdata_o = {32'd0, chim_code_lim_q};
      CSR_CHIM_CF_LIM:     csr_rdata_o = {32'd0, chim_cf_lim_q};
      CSR_MCU_BUS_ERR:     csr_rdata_o = {stb_bus_err_i, stb_bus_err_adr_i[62:0]};
      default:             csr_legal_o = 1'b0;
    endcase

    op_v = csr_imm_form_i ? {59'd0, csr_rs1_idx_i} : csr_rs1_val_i;
    case (csr_op_i)
      mosaic_pkg::CSR_RW: csr_wdata_o = op_v;
      mosaic_pkg::CSR_RS: csr_wdata_o = csr_rdata_o | op_v;
      mosaic_pkg::CSR_RC: csr_wdata_o = csr_rdata_o & ~op_v;
      default:            csr_wdata_o = csr_rdata_o;
    endcase
  end

  // =========================================================================
  // 3. Sequential CSR / PMU / WDT / Trap Commit
  // =========================================================================
  always_ff @(posedge clk_i) begin : ff_csr_pmu
    if (rst_i) begin
      mstatus_q             <= MSTATUS_RESET;
      mie_q                 <= 64'd0;
      mtvec_q               <= RESET_PC;
      mscratch_q            <= 64'd0;
      mepc_q                <= 64'd0;
      mcause_q              <= 64'd0;
      mtval_q               <= 64'd0;
      mcycle_q              <= 64'd0;
      minstret_q            <= 64'd0;
      fflags_q              <= 5'd0;
      frm_q                 <= 3'd0;
      vstart_q              <= 7'd0;
      vxsat_q               <= 1'b0;
      vxrm_q                <= 2'd0;
      vl_q                  <= 8'd4;
      vtype_q               <= 64'h0000_0000_0000_0010;
      vpu_ops_cnt_q         <= 64'd0;
      fp_ops_cnt_q          <= 64'd0;
      fp_dual2_cnt_q        <= 32'd0;
      fp_dual_mix_cnt_q     <= 32'd0;

      nano_uoc_hits_hi_q    <= 32'd0;
      nano_uoc_miss_hi_q    <= 32'd0;
      nano_cstack_hi_q      <= 32'd0;
      nano_oob_hi_q         <= 32'd0;
      nano_uoc_hits_msb_q   <= 1'b0;
      nano_uoc_miss_msb_q   <= 1'b0;
      nano_cstack_msb_q     <= 1'b0;
      nano_oob_msb_q        <= 1'b0;

      chim_mode_key_q       <= 8'd0;
      chim_saved_mode_q     <= 8'd0;
      chim_cond_pop_op_q    <= 8'hFF;
      chim_cfg_lock_q       <= 2'b00;
      chim_op_byte_sel_q    <= 1'b0;
      chim_cfg_op_q         <= 2'd0;
      chim_cfg_idx_q        <= 8'd0;
      chim_linmem_base_q    <= 64'd0;
      chim_linmem_lim_q     <= 64'd0;
      chim_linmem_max_q     <= 32'h0001_0000;
      chim_wdt_cnt_q        <= 32'd0;
      chim_wdt_eq1_q        <= 1'b0;
      chim_local_idx_q      <= 7'd0;
      chim_guest_cnt_q      <= 64'd0;
      chim_vloc_mask_q      <= 32'd0;
      chim_ret_sentinel_q   <= 32'hFFFF_FFFE;
      chim_code_base_q      <= 64'd0;
      chim_code_lim_q       <= 32'd0;
      chim_cf_base_q        <= 64'd0;
      chim_cf_lim_q         <= 32'd0;
      chim_code_bounds_wr_q <= 1'b0;
      stb_bus_err_clr_q     <= 1'b0;

      chim_xcmd_v_q         <= 1'b0;
      chim_xcmd_op_q        <= 3'd0;
      chim_xcmd_arg_q       <= 64'd0;
      chim_cfg_v_q          <= 1'b0;
      chim_cfg_data_q       <= 64'd0;
      chim_cstack_flush_q   <= 1'b0;
      chim_guest_flush_q    <= 1'b0;

      chim_xcmd_ok_lat_q    <= 1'b0;
      chim_xcmd_rej_lat_q   <= 1'b0;
      chim_xcmd_fault_lat_q <= 8'd0;
      chim_last_trap_q      <= 8'd0;
      chim_guest_ret_seen_q <= 1'b0;
      chim_oob_trap_seen_q  <= 1'b0;
      chim_wdt_trap_seen_q  <= 1'b0;
    end else begin
      mcycle_q            <= mcycle_q + 64'd1;
      chim_xcmd_v_q       <= 1'b0;
      chim_cfg_v_q        <= 1'b0;
      chim_cstack_flush_q   <= 1'b0;
      chim_guest_flush_q    <= 1'b0;
      chim_code_bounds_wr_q <= 1'b0;
      stb_bus_err_clr_q     <= 1'b0;

      if (retire_cnt_i != 4'd0)
        minstret_q       <= minstret_q + {60'd0, retire_cnt_i};
      if (guest_retire_cnt_i != 4'd0)
        chim_guest_cnt_q <= chim_guest_cnt_q + {60'd0, guest_retire_cnt_i};
      if (vpu_ops_inc_i)      vpu_ops_cnt_q    <= vpu_ops_cnt_q + 64'd1;
      if (fp_ops_inc_i != 2'd0) fp_ops_cnt_q   <= fp_ops_cnt_q + {62'd0, fp_ops_inc_i};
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
      if (fp_dirty_i && mstatus_fs_on_c) mstatus_q[14:13] <= 2'b11;
      if ((vs_dirty_i || vpu_ops_inc_i || vset_we_i) && mstatus_vs_on_c) mstatus_q[10:9] <= 2'b11;
      if (vset_we_i) begin
        vtype_q  <= vset_vtype_i;
        vl_q     <= vset_vl_i;
        vstart_q <= 7'd0;
      end

      // 64-bit MSB-wrap extension for unmodified canonical 32-bit counters
      nano_uoc_hits_msb_q <= nano_pmu_uoc_hits_i[31];
      nano_uoc_miss_msb_q <= nano_pmu_uoc_misses_i[31];
      nano_cstack_msb_q   <= nano_pmu_cstack_ops_i[31];
      nano_oob_msb_q      <= nano_pmu_oob_traps_i[31];
      if (nano_uoc_hits_msb_q && !nano_pmu_uoc_hits_i[31])   nano_uoc_hits_hi_q <= nano_uoc_hits_hi_q + 32'd1;
      if (nano_uoc_miss_msb_q && !nano_pmu_uoc_misses_i[31]) nano_uoc_miss_hi_q <= nano_uoc_miss_hi_q + 32'd1;
      if (nano_cstack_msb_q   && !nano_pmu_cstack_ops_i[31]) nano_cstack_hi_q   <= nano_cstack_hi_q   + 32'd1;
      if (nano_oob_msb_q      && !nano_pmu_oob_traps_i[31])  nano_oob_hi_q      <= nano_oob_hi_q      + 32'd1;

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

      // Authoritative Trap / MRET / CSR Write Priority
      if (trap_req_i.valid) begin
        mepc_q            <= trap_req_i.epc;
        mcause_q          <= trap_req_i.cause;
        mtval_q           <= trap_req_i.tval;
        mstatus_q[7]      <= mstatus_q[3];
        mstatus_q[3]      <= 1'b0;
        chim_saved_mode_q <= trap_req_i.save_guest_mode ? chim_mode_key_q : 8'd0;
        chim_mode_key_q   <= 8'd0;
        if (trap_req_i.clear_wdt) begin
          chim_wdt_cnt_q <= 32'd0;
          chim_wdt_eq1_q <= 1'b0;
        end
        if (trap_req_i.set_oob_seen)  chim_oob_trap_seen_q  <= 1'b1;
        if (trap_req_i.set_wdt_seen)  chim_wdt_trap_seen_q  <= 1'b1;
        if (trap_req_i.set_ret_seen)  chim_guest_ret_seen_q <= 1'b1;
        if (trap_req_i.set_last_trap) chim_last_trap_q      <= trap_req_i.last_trap;
      end else if (mret_en_i) begin
        mstatus_q[3]    <= mstatus_q[7];
        mstatus_q[7]    <= 1'b1;
        chim_mode_key_q <= chim_saved_mode_q;
      end else if (csr_wr_en_i && csr_legal_o) begin
        case (csr_addr_i)
          CSR_FFLAGS:   begin fflags_q <= csr_wdata_o[4:0]; mstatus_q[14:13] <= 2'b11; end
          CSR_FRM:      begin frm_q    <= csr_wdata_o[2:0]; mstatus_q[14:13] <= 2'b11; end
          CSR_FCSR:     begin fflags_q <= csr_wdata_o[4:0]; frm_q <= csr_wdata_o[7:5]; mstatus_q[14:13] <= 2'b11; end
          CSR_VSTART:   begin vstart_q <= csr_wdata_o[6:0]; mstatus_q[10:9]  <= 2'b11; end
          CSR_VXSAT:    begin vxsat_q  <= csr_wdata_o[0];   mstatus_q[10:9]  <= 2'b11; end
          CSR_VXRM:     begin vxrm_q   <= csr_wdata_o[1:0]; mstatus_q[10:9]  <= 2'b11; end
          CSR_VCSR:     begin vxsat_q  <= csr_wdata_o[0];   vxrm_q <= csr_wdata_o[2:1]; mstatus_q[10:9] <= 2'b11; end
          CSR_MSTATUS:  mstatus_q  <= {49'd0, csr_wdata_o[14:13], 2'b11, csr_wdata_o[10:9], 1'b0,
                                       csr_wdata_o[7], 3'd0, csr_wdata_o[3], 3'd0};
          CSR_MIE:      mie_q      <= csr_wdata_o & 64'h0000_0000_0000_0888;
          CSR_MTVEC:    mtvec_q    <= {csr_wdata_o[63:2], 2'b00};
          CSR_MSCRATCH: mscratch_q <= csr_wdata_o;
          CSR_MEPC:     mepc_q     <= csr_wdata_o;
          CSR_MCAUSE:   mcause_q   <= csr_wdata_o;
          CSR_MTVAL:    mtval_q    <= csr_wdata_o;

          CSR_CHIM_MODE: begin
            chim_mode_key_q    <= csr_wdata_o[7:0];
            chim_saved_mode_q  <= csr_wdata_o[15:8];
            chim_cond_pop_op_q <= csr_wdata_o[23:16];
            if (csr_wdata_o[24]) chim_cstack_flush_q <= 1'b1;
            if (csr_wdata_o[25]) begin
              chim_guest_flush_q <= 1'b1;
              fflags_q           <= 5'd0;
              vxsat_q            <= 1'b0;
            end
            chim_cfg_lock_q    <= csr_wdata_o[27:26];
            chim_op_byte_sel_q <= csr_wdata_o[28];
          end
          CSR_CHIM_XCMD: begin
            chim_xcmd_v_q   <= 1'b1;
            chim_xcmd_op_q  <= csr_wdata_o[2:0];
            chim_xcmd_arg_q <= {8'd0, csr_wdata_o[63:8]};
          end
          CSR_CHIM_CFG_ADDR: begin
            chim_cfg_op_q  <= csr_wdata_o[1:0];
            chim_cfg_idx_q <= csr_wdata_o[15:8];
          end
          CSR_CHIM_CFG_DATA: begin
            chim_cfg_v_q    <= 1'b1;
            chim_cfg_data_q <= csr_wdata_o;
          end
          CSR_CHIM_LINMEM_BASE: begin
            chim_linmem_base_q <= csr_wdata_o;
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
          CSR_CHIM_LOCAL_IDX:   chim_local_idx_q    <= csr_wdata_o[6:0];
          CSR_CHIM_VLOC_MASK:   chim_vloc_mask_q    <= csr_wdata_o[31:0];
          CSR_CHIM_RET_SENT:    chim_ret_sentinel_q <= csr_wdata_o[31:0];
          CSR_CHIM_CODE_BASE: begin
            chim_code_base_q      <= csr_wdata_o;
            chim_code_bounds_wr_q <= 1'b1;
          end
          CSR_CHIM_CODE_LIM: begin
            chim_code_lim_q       <= csr_wdata_o[31:0];
            chim_code_bounds_wr_q <= 1'b1;
          end
          CSR_CHIM_CF_BASE: begin
            chim_cf_base_q        <= csr_wdata_o;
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
          default: ;
        endcase
      end
    end
  end

  // Exported State Assignments
  assign mtvec_o             = mtvec_q;
  assign mepc_o              = mepc_q;
  assign frm_o               = frm_q;
  assign vl_o                = vl_q;
  assign vtype_o             = vtype_q;
  assign vstart_o            = vstart_q;
  assign mcycle_o            = mcycle_q;
  assign minstret_o          = minstret_q;
  assign chim_mode_key_o     = chim_mode_key_q;
  assign chim_saved_mode_o   = chim_saved_mode_q;
  assign chim_cond_pop_op_o  = chim_cond_pop_op_q;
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
  assign chim_code_base_o      = chim_code_base_q;
  assign chim_code_lim_o       = chim_code_lim_q;
  assign chim_cf_base_o        = chim_cf_base_q;
  assign chim_cf_lim_o         = chim_cf_lim_q;
  assign chim_code_bounds_wr_o = chim_code_bounds_wr_q;
  assign stb_bus_err_clr_o     = stb_bus_err_clr_q;

  assign chim_xcmd_v_o       = chim_xcmd_v_q;
  assign chim_xcmd_op_o      = chim_xcmd_op_q;
  assign chim_xcmd_arg_o     = chim_xcmd_arg_q;
  assign chim_cfg_v_o        = chim_cfg_v_q;
  assign chim_cfg_data_o     = chim_cfg_data_q;
  assign chim_cstack_flush_o = chim_cstack_flush_q;
  assign chim_guest_flush_o  = chim_guest_flush_q;

  assign chim_oob_traps_o    = nano_oob64_c;
  assign chim_cstack_ops_o   = total_cstack_ops64_c;

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_csr_ok_w = &{1'b0, g_osp_i[8:6], mstatus_q[63], stb_bus_err_adr_i[63]};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : mcu_csr_pmu_trap

`default_nettype wire
`endif // MCU_CSR_PMU_TRAP_SV_
