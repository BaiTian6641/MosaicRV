// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// verify/formal_w15_v58/w15_vpu_linux_chimera_iso_v58.sv
// SymbiYosys Real-RTL Formal Harnesses for Lake Wingra v5.8:
//   1. `formal_v58_csr_linux_iso` (REAL `mcu_csr_pmu_trap.sv`, MMU_EN=1, PMP_EN=1,
//      CHIMERA_V32_NANO_EN=1):
//      - `MISA.D == 0` and `MISA.V == 0` universal invariant (`FP64_INSNS == 0`
//        and honest `Zve64f` + `Zvl128b` DTS advertisement).
//      - `sstatus.VS == 2'b00` (Off) strictly blocks ALL 7 RVV CSRs
//        (`vstart/vxsat/vxrm/vcsr/vl/vtype/vlenb`) with `csr_legal_o == 1'b0`
//        and zero vector CSR state mutation (Linux lazy VPU context-switch safety).
//      - `sstatus.FS == 2'b00` (Off) strictly blocks ALL 3 FP CSRs
//        (`fflags/frm/fcsr`) with `csr_legal_o == 1'b0`.
//      - `[P0-CORE-VFP-FS]`: non-zero vector `vpu_fflags_i` transitions `mstatus.FS`
//        to `Dirty (2'b11)` and raises `sstatus.SD`.
//      - `[P1-CORE-VS-DIRTY]`: `vpu_ops_inc_i` alone (vector store / `vmv.x.s`
//        when `vstart == 0` and `vs_dirty_i == 0`) does NOT spuriously dirty `VS`.
//      - `U`-mode write/access isolation (`priv_o == 2'b00`): ALL M/S CSRs
//        (`CSR_CHIM_MODE`, `USTATE`, `SP_BOUND`, `PATCH_CTRL`, `LINMEM_BASE/LIM`,
//        `WDT_QUOTA`, `MSTATUS`, `SSTATUS`, `SATP`, `MEDELEG`, `MIDELEG`, `MIE`,
//        `MTVEC`, `STVEC`, `PMPCFG0`, `PMPADDR0..7`) + read-only `CSR_TIME`
//        strictly return `csr_legal_o == 1'b0` and NEVER mutate protected state.
//      - `[P2-CORE-UCSR-SANDBOX]`: U-mode writes to `0x805..0x808` are blocked
//        whenever `chim_mode_key_o != 8'd0`, and `0x806` (`CSR_CHIM_U_HELPER_BASE`)
//        is additionally blocked when M-mode lock bit `chim_cfg_lock_o[0]` is set.
//      - RISC-V Priv Spec 3.1.9 `mip.SEIP` separation (`mip[9] == seip_q | irq_seip_i`,
//        while `CSRRC` on `mip` operates on `seip_q` without external pin corruption).
//   2. `formal_v58_vpu_fp64_trap` (REAL `mcu_vpu_128.sv`, `ICG_EN=0`):
//      - Any vector FP request with `req_fp_fmt_i == FP_FMT_D` (emitted by
//        `mcu_id_rf_stage.sv:1283` for all RVV `SEW=64` FP ops) accepted at
//        `VST_IDLE` traps on the very next cycle (`rsp_valid_o && rsp_illegal_o &&
//        rsp_fp64_trap_o`) with ZERO VRF write (`!int_vrf_we_c`).
//      - Whenever `rsp_illegal_o` is asserted, `int_vrf_we_c == 1'b0` universally.
//      - Zero-Dark-Silicon clock-gate: when `!rst_i && !mstatus_fs_on_i &&
//        !mstatus_vs_on_i && !vpu_any_active_c`, `vpu_fp_clken_o == 1'b0`.
//   3. `formal_v58_nano_fp64_zero` (REAL `mcu_chimera_v32_nano_wrap.sv`, `UOC_KB=8,
//      OUT_W=2` with symbolic `mosaic_chimera_v32_fe_top_anyseq`):
//      - Universal `FP64_INSNS == 0` over ALL 2^112 uops on EVERY output lane
//        AND UOC path: zero RV64D opcode (`FLD/FSD/OP-FP/FMA` with `fmt==2'b01`)
//        can escape, and `pmu_fp64_insns_o == 32'd0` universally.
// ============================================================================

`resetall
`default_nettype none

// ----------------------------------------------------------------------------
// 1. Real `mcu_csr_pmu_trap.sv` Linux-RT VS/FS Lazy Switch + U-Mode Isolation
// ----------------------------------------------------------------------------
`ifdef V58_ISO_CSR
module formal_v58_csr_linux_iso (
  input  logic                    clk_i,
  input  logic                    rst_i,
  input  logic                    irq_msip_i,
  input  logic                    irq_mtip_i,
  input  logic                    irq_meip_i,
  input  logic                    irq_seip_i,
  input  logic [63:0]             mtime_i,
  input  logic [11:0]             csr_addr_i,
  input  mosaic_pkg::csr_op_e     csr_op_i,
  input  logic                    csr_imm_form_i,
  input  logic [4:0]              csr_rs1_idx_i,
  input  logic [63:0]             csr_rs1_val_i,
  input  logic                    csr_wr_en_i,
  input  logic                    csr_writes_i,
  input  mcu_core_pkg::trap_req_t trap_req_i,
  input  logic                    mret_en_i,
  input  logic                    sret_en_i,
  input  logic                    vpu_ops_inc_i,
  input  logic                    vpu_flags_we_i,
  input  logic [4:0]              vpu_fflags_i,
  input  logic                    vpu_vxsat_i,
  input  logic                    vset_we_i,
  input  logic [63:0]             vset_vtype_i,
  input  logic [7:0]              vset_vl_i,
  input  logic                    vstart_clr_i,
  input  logic                    fp_flags_we_i,
  input  logic [4:0]              fp_fflags_i,
  input  logic                    fp_dirty_i,
  input  logic                    vs_dirty_i,
  input  logic                    g_linmem_grow_we_i,
  input  logic [63:0]             g_linmem_grow_lim_i,
  input  logic                    v32_bail_fire_i,
  input  logic                    v32_resume_fire_i,
  input  logic [7:0]              v32_resume_pack_id_i
);
  import mosaic_pkg::*;
  import mcu_core_pkg::*;

  reg f_past_valid = 1'b0;
  always @(posedge clk_i) f_past_valid <= 1'b1;
  always @(*) begin
    if (!f_past_valid) assume (rst_i);
    // Core architectural contract (`mcu_core_top.sv:1963-1964`):
    // `csr_wr_en_i` only fires when `csr_writes_i` is asserted.
    assume (!csr_wr_en_i || csr_writes_i);
    // Valid RISC-V CSR encoding: CSRRW always writes; CSRRS/CSRRC write iff rs1 != 0.
    assume ((csr_op_i == CSR_RW) || (csr_op_i == CSR_RS) || (csr_op_i == CSR_RC));
    // Mutual exclusion of commit events in a single cycle (single-issue CSR/trap stage)
    assume (!(mret_en_i && sret_en_i));
    assume (!(trap_req_i.valid && (mret_en_i || sret_en_i)));
  end

  logic        irq_pending_w, irq_take_w, wdt_exp_w;
  logic [63:0] irq_cause_w;
  logic [63:0] csr_rdata_w, csr_wdata_w;
  logic        csr_legal_w, pmp_csr_we_w, stb_bus_err_clr_w;
  logic [1:0]  priv_w, d_priv_w;
  logic [63:0] mtvec_w, mepc_w, stvec_w, sepc_w, medeleg_w, mideleg_w;
  logic [3:0]  satp_mode_w;
  logic [43:0] satp_ppn_w;
  logic [15:0] satp_asid_w;
  logic        mstatus_sum_w, mstatus_mxr_w, mstatus_tvm_w, mstatus_tw_w, mstatus_tsr_w;
  logic        menvcfg_pbmte_w, satp_write_w;
  logic        mstatus_fs_on_w, mstatus_vs_on_w;
  logic [2:0]  frm_w;
  logic [7:0]  vl_w;
  logic [63:0] vtype_w;
  logic [6:0]  vstart_w;
  logic [63:0] mcycle_w, minstret_w;
  logic [7:0]  chim_mode_key_w, chim_saved_mode_w, chim_cond_pop_op_w, chim_cfg_idx_w;
  logic        chim_bailout_active_w, chim_op_byte_sel_w;
  logic [1:0]  chim_cfg_lock_w, chim_cfg_op_w;
  logic [63:0] chim_linmem_base_w, chim_linmem_lim_w;
  logic [31:0] chim_linmem_max_w, chim_vloc_mask_w, chim_ret_sentinel_w;
  logic [6:0]  chim_local_idx_w;
  logic [63:0] chim_code_base_w, chim_cf_base_w;
  logic [31:0] chim_code_lim_w, chim_cf_lim_w;
  logic        chim_code_bounds_wr_w;
  logic        chim_xcmd_v_w, chim_cfg_v_w, chim_cstack_flush_w, chim_guest_flush_w;
  logic [2:0]  chim_xcmd_op_w;
  logic [63:0] chim_xcmd_arg_w, chim_cfg_data_w, chim_oob_traps_w, chim_cstack_ops_w;
  logic [63:0] v32_mode_csr_w, v32_ustate_wdata_w, v32_sp_bound_w, v32_sp_hi_bound_w;
  logic [63:0] v32_vm_ctx_w, v32_helper_base_w, v32_ic_fill_data_w, v32_safepoint_w;
  logic        v32_ustate_we_w, v32_helper_base_we_w, v32_ic_fill_we_w, v32_ic_inv_w;
  logic        v32_safepoint_we_w, v32_trap_ret_w;
  logic [4:0]  v32_cfg_op_w;
  logic [10:0] v32_cfg_idx_w;

  mcu_csr_pmu_trap #(
    .MMU_EN              (1'b1),
    .PMP_EN              (1'b1),
    .CHIMERA_V32_NANO_EN (1'b1)
  ) u_csr (
    .clk_i                 (clk_i),
    .rst_i                 (rst_i),
    .irq_msip_i            (irq_msip_i),
    .irq_mtip_i            (irq_mtip_i),
    .irq_meip_i            (irq_meip_i),
    .irq_seip_i            (irq_seip_i),
    .mtime_i               (mtime_i),
    .irq_pending_o         (irq_pending_w),
    .irq_take_o            (irq_take_w),
    .irq_cause_o           (irq_cause_w),
    .wdt_exp_o             (wdt_exp_w),
    .csr_addr_i            (csr_addr_i),
    .csr_op_i              (csr_op_i),
    .csr_imm_form_i        (csr_imm_form_i),
    .csr_rs1_idx_i         (csr_rs1_idx_i),
    .csr_rs1_val_i         (csr_rs1_val_i),
    .csr_wr_en_i           (csr_wr_en_i),
    .csr_writes_i          (csr_writes_i),
    .csr_rdata_o           (csr_rdata_w),
    .csr_wdata_o           (csr_wdata_w),
    .csr_legal_o           (csr_legal_w),
    .trap_req_i            (trap_req_i),
    .mret_en_i             (mret_en_i),
    .sret_en_i             (sret_en_i),
    .pmp_csr_rdata_i       (64'd0),
    .pmp_csr_we_o          (pmp_csr_we_w),
    .retire_cnt_i          (4'd0),
    .guest_retire_cnt_i    (4'd0),
    .vpu_ops_inc_i         (vpu_ops_inc_i),
    .vpu_flags_we_i        (vpu_flags_we_i),
    .vpu_fflags_i          (vpu_fflags_i),
    .vpu_vxsat_i           (vpu_vxsat_i),
    .vset_we_i             (vset_we_i),
    .vset_vtype_i          (vset_vtype_i),
    .vset_vl_i             (vset_vl_i),
    .vstart_clr_i          (vstart_clr_i),
    .fp_flags_we_i         (fp_flags_we_i),
    .fp_fflags_i           (fp_fflags_i),
    .fp_dirty_i            (fp_dirty_i),
    .vs_dirty_i            (vs_dirty_i),
    .fp_ops_inc_i          (2'd0),
    .fp_dual2_inc_i        (1'b0),
    .fp_dual_mix_inc_i     (1'b0),
    .vpu_fp_clken_i        (1'b0),
    .sram_sleep_en_i       (1'b0),
    .l0_dtcm_en_i          (1'b0),
    .stb_bus_err_clr_o     (stb_bus_err_clr_w),
    .g_linmem_grow_we_i    (g_linmem_grow_we_i),
    .g_linmem_grow_lim_i   (g_linmem_grow_lim_i),
    .nano_native_bypass_i  (1'b1),
    .nano_warm_clk_en_i    (1'b0),
    .nano_pack_state_i     (3'd0),
    .nano_active_valid_i   (1'b0),
    .nano_active_hash_i    (32'd0),
    .nano_decode_epoch_i   (8'd0),
    .nano_crc32c_live_i    (32'd0),
    .nano_cfg_wr_cnt_i     (16'd0),
    .nano_cstack_depth_i   (5'd0),
    .nano_xcmd_ok_i        (1'b0),
    .nano_xcmd_reject_i    (1'b0),
    .nano_xcmd_fault_i     (8'd0),
    .nano_pmu_uoc_hits_i   (32'd0),
    .nano_pmu_uoc_misses_i (32'd0),
    .nano_pmu_cstack_ops_i (32'd0),
    .nano_pmu_oob_traps_i  (32'd0),
    .bsram_uoc_hits_i      (64'd0),
    .gcstk_ops_i           (64'd0),
    .bpu_pmu_preds_i       (64'd0),
    .bpu_pmu_mispreds_i    (64'd0),
    .g_local_rdata_i       (64'd0),
    .g_osp_i               (9'd0),
    .g_gcsp_i              (8'd0),
    .g_itbl_len_i          (16'd0),
    .g_greg_flags_i        (4'd0),
    .g_vsp_i               (5'd0),
    .g_cf_valid_i          (16'd0),
    .priv_o                (priv_w),
    .d_priv_o              (d_priv_w),
    .mtvec_o               (mtvec_w),
    .mepc_o                (mepc_w),
    .stvec_o               (stvec_w),
    .sepc_o                (sepc_w),
    .medeleg_o             (medeleg_w),
    .mideleg_o             (mideleg_w),
    .satp_mode_o           (satp_mode_w),
    .satp_ppn_o            (satp_ppn_w),
    .satp_asid_o           (satp_asid_w),
    .mstatus_sum_o         (mstatus_sum_w),
    .mstatus_mxr_o         (mstatus_mxr_w),
    .mstatus_tvm_o         (mstatus_tvm_w),
    .mstatus_tw_o          (mstatus_tw_w),
    .mstatus_tsr_o         (mstatus_tsr_w),
    .menvcfg_pbmte_o       (menvcfg_pbmte_w),
    .satp_write_o          (satp_write_w),
    .mstatus_fs_on_o       (mstatus_fs_on_w),
    .mstatus_vs_on_o       (mstatus_vs_on_w),
    .frm_o                 (frm_w),
    .vl_o                  (vl_w),
    .vtype_o               (vtype_w),
    .vstart_o              (vstart_w),
    .mcycle_o              (mcycle_w),
    .minstret_o            (minstret_w),
    .chim_mode_key_o       (chim_mode_key_w),
    .chim_saved_mode_o     (chim_saved_mode_w),
    .chim_bailout_active_o (chim_bailout_active_w),
    .chim_cond_pop_op_o    (chim_cond_pop_op_w),
    .chim_cfg_lock_o       (chim_cfg_lock_w),
    .chim_op_byte_sel_o    (chim_op_byte_sel_w),
    .chim_cfg_op_o         (chim_cfg_op_w),
    .chim_cfg_idx_o        (chim_cfg_idx_w),
    .chim_linmem_base_o    (chim_linmem_base_w),
    .chim_linmem_lim_o     (chim_linmem_lim_w),
    .chim_linmem_max_o     (chim_linmem_max_w),
    .chim_local_idx_o      (chim_local_idx_w),
    .chim_vloc_mask_o      (chim_vloc_mask_w),
    .chim_ret_sentinel_o   (chim_ret_sentinel_w),
    .chim_code_base_o      (chim_code_base_w),
    .chim_code_lim_o       (chim_code_lim_w),
    .chim_cf_base_o        (chim_cf_base_w),
    .chim_cf_lim_o         (chim_cf_lim_w),
    .chim_code_bounds_wr_o (chim_code_bounds_wr_w),
    .chim_xcmd_v_o         (chim_xcmd_v_w),
    .chim_xcmd_op_o        (chim_xcmd_op_w),
    .chim_xcmd_arg_o       (chim_xcmd_arg_w),
    .chim_cfg_v_o          (chim_cfg_v_w),
    .chim_cfg_data_o       (chim_cfg_data_w),
    .chim_cstack_flush_o   (chim_cstack_flush_w),
    .chim_guest_flush_o    (chim_guest_flush_w),
    .chim_oob_traps_o      (chim_oob_traps_w),
    .chim_cstack_ops_o     (chim_cstack_ops_w),
    .v32_bail_fire_i       (v32_bail_fire_i),
    .v32_resume_fire_i     (v32_resume_fire_i),
    .v32_resume_pack_id_i  (v32_resume_pack_id_i),
    .v32_mode_csr_o        (v32_mode_csr_w),
    .v32_ustate_we_o       (v32_ustate_we_w),
    .v32_ustate_wdata_o    (v32_ustate_wdata_w),
    .v32_sp_bound_o        (v32_sp_bound_w),
    .v32_sp_hi_bound_o     (v32_sp_hi_bound_w),
    .v32_vm_ctx_o          (v32_vm_ctx_w),
    .v32_helper_base_o     (v32_helper_base_w),
    .v32_helper_base_we_o  (v32_helper_base_we_w),
    .v32_ic_fill_we_o      (v32_ic_fill_we_w),
    .v32_ic_fill_data_o    (v32_ic_fill_data_w),
    .v32_ic_inv_o          (v32_ic_inv_w),
    .v32_safepoint_o       (v32_safepoint_w),
    .v32_safepoint_we_o    (v32_safepoint_we_w),
    .v32_cfg_op_o          (v32_cfg_op_w),
    .v32_cfg_idx_o         (v32_cfg_idx_w),
    .v32_trap_ret_o        (v32_trap_ret_w)
  );

  wire is_vec_csr_c = (csr_addr_i == CSR_VSTART) || (csr_addr_i == CSR_VXSAT) ||
                      (csr_addr_i == CSR_VXRM)   || (csr_addr_i == CSR_VCSR)  ||
                      (csr_addr_i == CSR_VL)     || (csr_addr_i == CSR_VTYPE) ||
                      (csr_addr_i == CSR_VLENB);
  wire is_fp_csr_c  = (csr_addr_i == CSR_FFLAGS) || (csr_addr_i == CSR_FRM)   ||
                      (csr_addr_i == CSR_FCSR);
  wire is_ms_chim_or_priv_c = (csr_addr_i[9:8] != 2'b00);
  wire is_u_chim_csr_c = (csr_addr_i == CSR_CHIM_U_VM_CTX)      ||
                         (csr_addr_i == CSR_CHIM_U_HELPER_BASE) ||
                         (csr_addr_i == CSR_CHIM_U_IC_FILL)     ||
                         (csr_addr_i == CSR_CHIM_U_IC_INV);

  // Inductive privilege well-formedness invariants (priv_q and MPP != 2'b10 reserved encoding)
  always @(posedge clk_i) begin
    if (!rst_i) begin
      assert (priv_w != 2'b10);
      assert (u_csr.mstatus_q[12:11] != 2'b10);

      // (1) MISA strictly clears D (bit 3, no FP64) and V (bit 21, honest Zve64f+Zvl128b)
      if (csr_addr_i == CSR_MISA) begin
        assert (csr_rdata_w[3]  == 1'b0);
        assert (csr_rdata_w[21] == 1'b0);
      end

      // (2) Exact sstatus.VS & sstatus.FS <-> mstatus_vs_on_o / mstatus_fs_on_o equivalence
      assert (mstatus_vs_on_w == (u_csr.sstatus_rd_c[10:9]  != 2'b00));
      assert (mstatus_fs_on_w == (u_csr.sstatus_rd_c[14:13] != 2'b00));
      assert (u_csr.sstatus_rd_c[63] == ((u_csr.mstatus_q[14:13] == 2'b11) ||
                                         (u_csr.mstatus_q[10:9]  == 2'b11)));

      // (3) Linux lazy VPU/FP context-switch safety: VS==Off / FS==Off strictly illegal
      if (!mstatus_vs_on_w && is_vec_csr_c) begin
        assert (csr_legal_w == 1'b0);
      end
      if (!mstatus_fs_on_w && is_fp_csr_c) begin
        assert (csr_legal_w == 1'b0);
      end

      // (4) U-mode write/access isolation on ALL M/S CSRs (incl. CHIM_MODE, USTATE,
      //     SP_BOUND, PATCH_CTRL, SATP, PMP, MSTATUS, SSTATUS) and read-only CSR_TIME
      if (priv_w == PRIV_U) begin
        if (is_ms_chim_or_priv_c) begin
          assert (csr_legal_w == 1'b0);
        end
        if ((csr_addr_i == CSR_CHIM_MODE)       || (csr_addr_i == CSR_CHIM_USTATE)     ||
            (csr_addr_i == CSR_CHIM_SP_BOUND)   || (csr_addr_i == CSR_CHIM_PATCH_CTRL) ||
            (csr_addr_i == CSR_CHIM_LINMEM_BASE)|| (csr_addr_i == CSR_CHIM_LINMEM_LIM) ||
            (csr_addr_i == CSR_SATP)            || (csr_addr_i == CSR_MSTATUS)         ||
            (csr_addr_i == CSR_SSTATUS)         || (csr_addr_i == CSR_PMPCFG0)         ||
            ((csr_addr_i >= CSR_PMPADDR0) && (csr_addr_i <= CSR_PMPADDR7))) begin
          assert (csr_legal_w == 1'b0);
        end
        assert (pmp_csr_we_w == 1'b0);
        assert (satp_write_w == 1'b0);

        // Read-only CSR_TIME (0xC01) rejects writes in U-mode
        if ((csr_addr_i == CSR_TIME) && csr_writes_i) begin
          assert (csr_legal_w == 1'b0);
        end

        // [P2-CORE-UCSR-SANDBOX]: U-mode Chimera runtime CSRs 0x805..0x808
        if (csr_writes_i && (chim_mode_key_w != 8'd0) && is_u_chim_csr_c) begin
          assert (csr_legal_w == 1'b0);
        end
        if (csr_writes_i && chim_cfg_lock_w[0] && (csr_addr_i == CSR_CHIM_U_HELPER_BASE)) begin
          assert (csr_legal_w == 1'b0);
        end
      end

      // (5) Priv Spec 3.1.9 mip.SEIP combinational OR view
      assert (u_csr.mip64_c[9] == (u_csr.seip_q | irq_seip_i));

      // Temporal invariants (1-cycle next-state checks)
      if (f_past_valid && !$past(rst_i)) begin
        // VS==Off blocks CSR mutation of vstart/vxsat/vxrm/vl/vtype
        if ($past(!mstatus_vs_on_w && !vset_we_i && !vstart_clr_i && !vpu_flags_we_i &&
                  !(csr_wr_en_i && csr_legal_w && (csr_addr_i == CSR_CHIM_MODE)))) begin
          assert (vstart_w == $past(vstart_w));
          assert (vl_w     == $past(vl_w));
          assert (vtype_w  == $past(vtype_w));
        end

        // [P0-CORE-VFP-FS]: Non-zero vector FP fflags dirty mstatus.FS and set sstatus.SD
        if ($past(mstatus_fs_on_w && vpu_flags_we_i && (vpu_fflags_i != 5'd0) &&
                  !trap_req_i.valid && !mret_en_i && !sret_en_i &&
                  !(csr_wr_en_i && csr_legal_w &&
                    ((csr_addr_i == CSR_MSTATUS) || (csr_addr_i == CSR_SSTATUS))))) begin
          assert (u_csr.mstatus_q[14:13] == 2'b11);
          assert (u_csr.sstatus_rd_c[63] == 1'b1);
        end

        // [P1-CORE-VS-DIRTY]: vpu_ops_inc_i alone (vse*/vs1r.v/vmv.x.s with vstart==0)
        // does NOT spuriously dirty Clean mstatus.VS
        if ($past((u_csr.mstatus_q[10:9] == 2'b10) && vpu_ops_inc_i && !vs_dirty_i &&
                  !vset_we_i && !vstart_clr_i && !vpu_flags_we_i &&
                  !trap_req_i.valid && !mret_en_i && !sret_en_i &&
                  !(csr_wr_en_i && csr_legal_w &&
                    ((csr_addr_i == CSR_MSTATUS) || (csr_addr_i == CSR_SSTATUS) ||
                     (csr_addr_i == CSR_VSTART)  || (csr_addr_i == CSR_VXSAT)   ||
                     (csr_addr_i == CSR_VXRM)    || (csr_addr_i == CSR_VCSR))))) begin
          assert (u_csr.mstatus_q[10:9] == 2'b10);
        end

        // U-mode architectural non-mutation of ALL M/S CSRs & locked U-CSRs
        if ($past((priv_w == PRIV_U) && !trap_req_i.valid && !mret_en_i && !sret_en_i &&
                  !g_linmem_grow_we_i && !v32_bail_fire_i && !v32_resume_fire_i)) begin
          assert (chim_mode_key_w    == $past(chim_mode_key_w));
          assert (v32_mode_csr_w     == $past(v32_mode_csr_w));
          assert (v32_sp_bound_w     == $past(v32_sp_bound_w));
          assert (chim_linmem_base_w == $past(chim_linmem_base_w));
          assert (chim_linmem_lim_w  == $past(chim_linmem_lim_w));
          assert (satp_mode_w        == $past(satp_mode_w));
          assert (satp_ppn_w         == $past(satp_ppn_w));
          assert (mtvec_w            == $past(mtvec_w));
          assert (stvec_w            == $past(stvec_w));
          assert (medeleg_w          == $past(medeleg_w));
          assert (mideleg_w          == $past(mideleg_w));
          assert (v32_ustate_we_w    == 1'b0);
          assert (chim_xcmd_v_w      == 1'b0);
          assert (chim_cfg_v_w       == 1'b0);
          if ($past(chim_mode_key_w != 8'd0)) begin
            assert (v32_vm_ctx_w      == $past(v32_vm_ctx_w));
            assert (v32_helper_base_w == $past(v32_helper_base_w));
            assert (v32_ic_fill_we_w  == 1'b0);
            assert (v32_ic_inv_w      == 1'b0);
          end
          if ($past(chim_cfg_lock_w[0])) begin
            assert (v32_helper_base_w == $past(v32_helper_base_w));
          end
        end

        // Priv Spec 3.1.9: CSRRC on mip with rs1[9]==0 leaves software seip_q==0 even when irq_seip_i==1
        if ($past(!trap_req_i.valid && !mret_en_i && !sret_en_i && (priv_w == PRIV_M) &&
                  csr_wr_en_i && csr_legal_w && (csr_addr_i == CSR_MIP) &&
                  (csr_op_i == CSR_RC) && !csr_imm_form_i &&
                  (csr_rs1_val_i[9] == 1'b0) && (u_csr.seip_q == 1'b0) && irq_seip_i)) begin
          assert (u_csr.seip_q == 1'b0);
        end
      end

`ifdef FORMAL_COVER
      cover ((priv_w == PRIV_U) && !mstatus_vs_on_w && (csr_addr_i == CSR_VSTART) && !csr_legal_w);
      cover ((priv_w == PRIV_U) && (csr_addr_i == CSR_CHIM_MODE) && csr_writes_i && !csr_legal_w);
      cover ((priv_w == PRIV_U) && (chim_mode_key_w != 8'd0) &&
             (csr_addr_i == CSR_CHIM_U_VM_CTX) && csr_writes_i && !csr_legal_w);
      cover (f_past_valid && !$past(rst_i) &&
             ($past(u_csr.mstatus_q[14:13]) == 2'b10) &&
             $past(vpu_flags_we_i && (vpu_fflags_i != 5'd0)) &&
             (u_csr.mstatus_q[14:13] == 2'b11));
      cover (f_past_valid && !$past(rst_i) &&
             ($past(u_csr.mstatus_q[10:9]) == 2'b10) &&
             $past(vpu_ops_inc_i && !vs_dirty_i && !vset_we_i && !vstart_clr_i && !vpu_flags_we_i) &&
             (u_csr.mstatus_q[10:9] == 2'b10));
`endif
    end
  end
endmodule
`endif

// ----------------------------------------------------------------------------
// 2. Real `mcu_vpu_128.sv` FP64 (`SEW=64` / `FP_FMT_D`) Trap & VRF Safety
// ----------------------------------------------------------------------------
`ifdef V58_ISO_VPU
module formal_v58_vpu_fp64_trap (
  input  logic        clk_i,
  input  logic        rst_i,
  input  logic        mstatus_fs_on_i,
  input  logic        mstatus_vs_on_i,
  input  logic        req_valid_i,
  input  logic [2:0]  req_aux_class_i,
  input  logic [2:0]  req_aux_sub_i,
  input  logic        req_is_fp_i,
  input  logic        req_is_packed128_i,
  input  logic [1:0]  req_fp_fmt_i,
  input  logic [5:0]  req_op_i,
  input  logic [1:0]  req_form_i,
  input  logic [2:0]  req_vsew_i,
  input  logic [2:0]  req_vlmul_i,
  input  logic        req_vta_i,
  input  logic        req_vma_i,
  input  logic [1:0]  req_vxrm_i,
  input  logic [2:0]  req_frm_i,
  input  logic [6:0]  req_vstart_i,
  input  logic [7:0]  req_vl_i,
  input  logic        req_mask_en_i,
  input  logic [4:0]  req_vd_i,
  input  logic [4:0]  req_vs1_i,
  input  logic [4:0]  req_vs2_i,
  input  logic [4:0]  req_vsrc3_i,
  input  logic        req_need_vs1_i,
  input  logic        req_need_src3_i,
  input  logic [63:0] req_scalar_i
);
  import mcu_core_pkg::*;

  reg f_past_valid = 1'b0;
  always @(posedge clk_i) f_past_valid <= 1'b1;
  always @(*) begin
    if (!f_past_valid) assume (rst_i);
    // Exact `mcu_id_rf_stage.sv:1283` RVV decoder contract: SEW=64 (3'd3) maps to FP_FMT_D (2'd0).
    if (req_is_fp_i && (req_vsew_i == 3'd3)) begin
      assume (req_fp_fmt_i == 2'd0);
    end
  end

  logic        vpu_fp_clken_w, req_ready_w, fp_pipe_busy_w;
  logic        rsp_valid_w, rsp_illegal_w, rsp_fp64_trap_w, rsp_has_scalar_w, rsp_vxsat_w;
  logic [63:0] rsp_scalar_w;
  logic [4:0]  rsp_fflags_w;
  logic        sca_lanes_ready_w, scad_ready_w;
  fp_lane_rsp_t sca0_rsp_w, sca1_rsp_w;
  fp_ds_rsp_t   scad_rsp_w;
  logic [127:0] ext_vrf_rdata_w, v0_mask_w, mbist_dout_w;
  logic [15:0]  vrf_init_lo16_w;

  fp_lane_req_t sca_zero_req;
  fp_ds_req_t   scad_zero_req;
  assign sca_zero_req  = '0;
  assign scad_zero_req = '0;

  mcu_vpu_128 #(
    .ICG_EN (1'b0)
  ) u_vpu (
    .clk_i              (clk_i),
    .rst_i              (rst_i),
    .dft_scan_en_i      (1'b0),
    .mstatus_fs_on_i    (mstatus_fs_on_i),
    .mstatus_vs_on_i    (mstatus_vs_on_i),
    .guest_fp_req_i     (1'b0),
    .chim_guest_flush_i (1'b0),
    .vrf_clr_lo16_i     (1'b0),
    .vrf_clr_mask_i     (16'd0),
    .vpu_fp_clken_o     (vpu_fp_clken_w),
    .sca_s1_squash_i    (1'b0),
    .sca_ds_flush_i     (1'b0),
    .sca0_req_i         (sca_zero_req),
    .sca0_rsp_o         (sca0_rsp_w),
    .sca1_req_i         (sca_zero_req),
    .sca1_rsp_o         (sca1_rsp_w),
    .scad_req_i         (scad_zero_req),
    .scad_ready_o       (scad_ready_w),
    .scad_rsp_o         (scad_rsp_w),
    .scad_rsp_ready_i   (1'b1),
    .sca_lanes_ready_o  (sca_lanes_ready_w),
    .fp_pipe_busy_o     (fp_pipe_busy_w),
    .req_valid_i        (req_valid_i),
    .req_ready_o        (req_ready_w),
    .req_aux_class_i    (req_aux_class_i),
    .req_aux_sub_i      (req_aux_sub_i),
    .req_is_fp_i        (req_is_fp_i),
    .req_is_packed128_i (req_is_packed128_i),
    .req_fp_fmt_i       (req_fp_fmt_i),
    .req_op_i           (req_op_i),
    .req_form_i         (req_form_i),
    .req_vsew_i         (req_vsew_i),
    .req_vlmul_i        (req_vlmul_i),
    .req_vta_i          (req_vta_i),
    .req_vma_i          (req_vma_i),
    .req_vxrm_i         (req_vxrm_i),
    .req_frm_i          (req_frm_i),
    .req_vstart_i       (req_vstart_i),
    .req_vl_i           (req_vl_i),
    .req_mask_en_i      (req_mask_en_i),
    .req_vd_i           (req_vd_i),
    .req_vs1_i          (req_vs1_i),
    .req_vs2_i          (req_vs2_i),
    .req_vsrc3_i        (req_vsrc3_i),
    .req_need_vs1_i     (req_need_vs1_i),
    .req_need_src3_i    (req_need_src3_i),
    .req_scalar_i       (req_scalar_i),
    .rsp_valid_o        (rsp_valid_w),
    .rsp_illegal_o      (rsp_illegal_w),
    .rsp_fp64_trap_o    (rsp_fp64_trap_w),
    .rsp_has_scalar_o   (rsp_has_scalar_w),
    .rsp_scalar_o       (rsp_scalar_w),
    .rsp_fflags_o       (rsp_fflags_w),
    .rsp_vxsat_o        (rsp_vxsat_w),
    .ext_vrf_we_i       (1'b0),
    .ext_vrf_waddr_i    (5'd0),
    .ext_vrf_wdata_i    (128'd0),
    .ext_vrf_re_i       (1'b0),
    .ext_vrf_raddr_i    (5'd0),
    .ext_vrf_rdata_o    (ext_vrf_rdata_w),
    .v0_mask_o          (v0_mask_w),
    .vrf_init_lo16_o    (vrf_init_lo16_w),
    .mbist_dout_o       (mbist_dout_w)
  );

  always @(posedge clk_i) begin
    if (!rst_i) begin
      // (1) Illegal response NEVER writes to the VRF!
      if (rsp_illegal_w) begin
        assert (u_vpu.int_vrf_we_c == 1'b0);
      end
      // (2) Zero-Dark-Silicon clock-gating contract
      if (!mstatus_fs_on_i && !mstatus_vs_on_i && !u_vpu.vpu_any_active_c) begin
        assert (vpu_fp_clken_w == 1'b0);
      end
      // (3) Universal 1-cycle FP64 / SEW=64 vector trap with zero VRF mutation
      if (f_past_valid && !$past(rst_i) &&
          $past(req_ready_w && req_valid_i && req_is_fp_i &&
                ((req_fp_fmt_i == 2'd0) || (req_vsew_i == 3'd3)))) begin
        assert (rsp_valid_w     == 1'b1);
        assert (rsp_illegal_w   == 1'b1);
        assert (rsp_fp64_trap_w == 1'b1);
        assert (u_vpu.int_vrf_we_c == 1'b0);
      end
      // (4) Unconditional widening illegal check (SEW > 32 or non-fractional LMUL traps cleanly)
      if (f_past_valid && !$past(rst_i) &&
          $past(req_ready_w && req_valid_i && u_vpu.req_wide_illegal_c)) begin
        assert (rsp_valid_w   == 1'b1);
        assert (rsp_illegal_w == 1'b1);
        assert (u_vpu.int_vrf_we_c == 1'b0);
      end

`ifdef FORMAL_COVER
      // Prove non-vacuity: reach SEW=64 FP64 trap AND reach Zero-Dark-Silicon clock-gate off!
      cover (f_past_valid && !$past(rst_i) &&
             $past(req_ready_w && req_valid_i && req_is_fp_i && (req_vsew_i == 3'd3)) &&
             rsp_valid_w && rsp_illegal_w && rsp_fp64_trap_w);
      cover (!mstatus_fs_on_i && !mstatus_vs_on_i && !vpu_fp_clken_w);
`endif
    end
  end
endmodule
`endif

// ----------------------------------------------------------------------------
// 3. Real `mcu_chimera_v32_nano_wrap.sv` Universal `FP64_INSNS == 0` Proof
// ----------------------------------------------------------------------------
`ifdef V58_ISO_NANO
module formal_v58_nano_fp64_zero
  import mosaic_chimera_v32_pkg::*;
(
  input  logic        clk_i,
  input  logic        rst_i,
  input  logic        flush_i,
  input  logic        smc_inv_valid_i,
  input  logic [1:0]  priv_cur_i,
  input  logic [7:0]  asid_i,
  input  logic [63:0] csr_chim_mode_i,
  input  logic [63:0] csr_sp_lo_bound_i,
  input  logic [63:0] csr_sp_hi_bound_i,
  input  logic [63:0] csr_vm_ctx_i,
  input  logic [63:0] csr_helper_base_i,
  input  logic        csr_helper_base_we_i,
  input  logic        csr_ustate_we_i,
  input  logic [63:0] csr_ustate_wdata_i,
  input  logic        cfg_valid_i,
  input  logic [4:0]  cfg_op_i,
  input  logic [10:0] cfg_idx_i,
  input  logic [63:0] cfg_data_i,
  input  logic        xcmd_valid_i,
  input  logic [2:0]  xcmd_op_i,
  input  logic [63:0] xcmd_arg_i,
  input  logic        s0_valid_i,
  input  logic [31:0] s0_insn_i,
  input  logic [63:0] s0_pc_i,
  input  logic [1:0]  s0_priv_i,
  input  logic        irq_pend_i,
  input  logic        fault_pend_i,
  input  logic        trap_ret_i,
  input  logic        xip_fill_valid_i,
  input  logic [63:0] xip_fill_pc_i,
  input  logic [63:0] xip_fill_data_i,
  input  logic        xip_fill_pmp_x_ok_i,
  input  logic        uoc_lk_valid_i,
  input  logic [63:0] uoc_lk_pc_i,
  input  logic        uoc_lk_pmp_x_i
);
  localparam int unsigned OUT_W = 2;

  function automatic logic is_rv64d_fp64(input logic [31:0] insn);
    logic [6:0] opc;
    logic [2:0] f3;
    logic [1:0] fmt;
    opc = insn[6:0];
    f3  = insn[14:12];
    fmt = insn[26:25];
    if (((opc == 7'h07) || (opc == 7'h27)) && (f3 == 3'd3)) return 1'b1;
    if (((opc == 7'h53) || (opc == 7'h43) || (opc == 7'h47) ||
         (opc == 7'h4B) || (opc == 7'h4F)) && (fmt == 2'b01)) return 1'b1;
    return 1'b0;
  endfunction

  logic [OUT_W-1:0]       out_valid_w;
  logic [OUT_W-1:0][31:0] out_insn32_w;
  logic                   fp64_blocked_trap_w;
  logic                   ext_reg_blocked_trap_w;
  logic                   uoc_hit_w;
  logic [31:0]            uoc_insn32_w;
  logic [31:0]            pmu_fp64_insns_w;

  mcu_chimera_v32_nano_wrap #(
    .UOC_KB (8),
    .OUT_W  (OUT_W)
  ) u_nano (
    .clk_i                  (clk_i),
    .rst_i                  (rst_i),
    .flush_i                (flush_i),
    .smc_inv_valid_i        (smc_inv_valid_i),
    .priv_cur_i             (priv_cur_i),
    .asid_i                 (asid_i),
    .csr_chim_mode_i        (csr_chim_mode_i),
    .csr_sp_lo_bound_i      (csr_sp_lo_bound_i),
    .csr_sp_hi_bound_i      (csr_sp_hi_bound_i),
    .csr_vm_ctx_i           (csr_vm_ctx_i),
    .csr_helper_base_i      (csr_helper_base_i),
    .csr_helper_base_we_i   (csr_helper_base_we_i),
    .csr_ustate_we_i        (csr_ustate_we_i),
    .csr_ustate_wdata_i     (csr_ustate_wdata_i),
    .cfg_valid_i            (cfg_valid_i),
    .cfg_op_i               (cfg_op_i),
    .cfg_idx_i              (cfg_idx_i),
    .cfg_data_i             (cfg_data_i),
    .xcmd_valid_i           (xcmd_valid_i),
    .xcmd_op_i              (xcmd_op_i),
    .xcmd_arg_i             (xcmd_arg_i),
    .s0_valid_i             (s0_valid_i),
    .s0_insn_i              (s0_insn_i),
    .s0_pc_i                (s0_pc_i),
    .s0_priv_i              (s0_priv_i),
    .irq_pend_i             (irq_pend_i),
    .fault_pend_i           (fault_pend_i),
    .trap_ret_i             (trap_ret_i),
    .xip_fill_valid_i       (xip_fill_valid_i),
    .xip_fill_pc_i          (xip_fill_pc_i),
    .xip_fill_data_i        (xip_fill_data_i),
    .xip_fill_pmp_x_ok_i    (xip_fill_pmp_x_ok_i),
    .uoc_lk_valid_i         (uoc_lk_valid_i),
    .uoc_lk_pc_i            (uoc_lk_pc_i),
    .uoc_lk_pmp_x_i         (uoc_lk_pmp_x_i),
    .uoc_hit_o              (uoc_hit_w),
    .uoc_insn32_o           (uoc_insn32_w),
    .linmem_en_i            (1'b0),
    .linmem_base_i          (64'd0),
    .linmem_limit_i         (64'd0),
    .linmem_chk_valid_i     (1'b0),
    .linmem_eff_off_i       (64'd0),
    .linmem_static_off33_i  (33'd0),
    .linmem_access_sz_i     (5'd0),
    .out_accept_cnt_i       (2'd2),
    .out_valid_o            (out_valid_w),
    .out_insn32_o           (out_insn32_w),
    .fp64_blocked_trap_o    (fp64_blocked_trap_w),
    .ext_reg_blocked_trap_o (ext_reg_blocked_trap_w),
    .pmu_fp64_insns_o       (pmu_fp64_insns_w)
  );

  always @(*) begin
    // Universal FP64_INSNS == 0 across ALL 2^112 symbolic uops on EVERY lane & UOC!
    assert (pmu_fp64_insns_w == 32'd0);
    for (int k = 0; k < OUT_W; k++) begin
      if (out_valid_w[k]) begin
        assert (!is_rv64d_fp64(out_insn32_w[k]));
        // Fail-closed: a non-trap FP64-marked uop NEVER passes through as a valid native uop!
        if (!u_nano.fe_out_meta_w[k][13]) begin
          assert (!u_nano.fe_out_uop_w[k][38]);
        end
      end
      if (u_nano.fe_out_valid_w[k] && !u_nano.fe_out_meta_w[k][13] && u_nano.fe_out_uop_w[k][38]) begin
        assert (!out_valid_w[k]);
        assert (fp64_blocked_trap_w);
      end
    end
    if (uoc_hit_w) begin
      assert (!is_rv64d_fp64(uoc_insn32_w));
    end
`ifdef FORMAL_COVER
    cover (out_valid_w[0] && !is_rv64d_fp64(out_insn32_w[0]));
    cover (fp64_blocked_trap_w);
    cover (uoc_hit_w);
`endif
  end
endmodule
`endif
