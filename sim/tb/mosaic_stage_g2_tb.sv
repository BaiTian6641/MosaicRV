// ============================================================================
// mosaic_stage_g2_tb.sv -- Standalone Stage G2 verification wrapper for:
//   * V-044 (CASE=compressed.v044_acceptance): C-extension decode, variable-
//     length fetch, cross-line/cross-page fetch, JALR/branch/exception PC &
//     link, instruction-length trace.
//   * V-045 (CASE=amo.v045_acceptance): A-extension AMO atomicity, all 9 AMO
//     ops x W/D widths, signed/unsigned boundaries, .W sign-extension,
//     alignment/PMA faults, aq/rl combinations, competing-agent write defence.
//   * V-046 (CASE=lrsc.v046_acceptance): LR/SC reservation lifecycle, forward
//     progress, external coherence invalidation, VA-to-PA aliasing on physical
//     granule, partial overlap write, trap/context-switch clear.
//   * V-047 (CASE=privilege.v047_acceptance): M/S/U privilege transitions,
//     medeleg/mideleg delegation, S/U CSR traps, MPRV/SUM/MXR, WFI/TW, PMP
//     TOR/NA4/NAPOT/Lock/priority matrix, same-address pre/post switch.
//   * V-048 (CASE=sv39.v048_acceptance): Sv39 4 KiB / 2 MiB / 1 GiB leaf
//     walks, non-canonical VA, invalid/reserved PTE, misaligned superpage,
//     R/W/X/U + SUM/MXR, Svade A=0/D=0 faults, PTE physical access fault,
//     cross-page load/store, PMP vs page-fault priority, satp WARL.
//   * V-049 (CASE=tlb.v049_acceptance): TLB hit/miss, SFENCE.VMA 4 rs1/rs2
//     forms, G=1 global mapping, ASID reuse isolation, late PTW response
//     cancellation across SFENCE.VMA, software-synchronized multi-hart
//     shootdown across dual TLBs (u_tlb0, u_tlb1).
//
// Instantiates the unmodified production RTL modules:
//   mosaic_fetch, mosaic_decoder, mosaic_alu, mosaic_branch_cmp,
//   mosaic_branch_target, mosaic_amo_alu, mosaic_reservation,
//   mosaic_lsu_endpoint, mosaic_csr, mosaic_interrupt, mosaic_pmp,
//   mosaic_ptw, and two mosaic_tlb instances (hart 0 and hart 1).
// ============================================================================

`default_nettype none
`resetall

`include "mosaic_cfg_pkg.svh"

/* verilator lint_off PINCONNECTEMPTY */
/* verilator lint_off UNUSEDSIGNAL */
module mosaic_stage_g2_tb #(
    parameter int unsigned ID_W = (mosaic_cfg_pkg::MOSAIC_FETCH_OUTSTANDING <= 1)
                                  ? 1 : $clog2(mosaic_cfg_pkg::MOSAIC_FETCH_OUTSTANDING),
    parameter int unsigned CNT_W = $clog2(mosaic_cfg_pkg::MOSAIC_FETCH_OUTSTANDING + 1),
    parameter int unsigned EPOCH_W = (mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES <= 1)
                                     ? 2 : $clog2(mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES) + 1,
    parameter int unsigned RETIRE_COUNT_W = $clog2(mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH + 1)
) (
    input  logic        clk,
    input  logic        rst,

    // ========================================================================
    // 1. V-044: Fetch + Decoder + ALU + Branch Compare + Branch Target
    // ========================================================================
    input  logic        fe_req_valid_i,
    input  logic [63:0] fe_req_pc_i,
    output logic        fe_req_ready_o,
    output logic [ID_W-1:0]    fe_req_id_o,
    output logic [EPOCH_W-1:0] fe_req_epoch_o,

    input  logic        fe_rsp_valid_i,
    output logic        fe_rsp_ready_o,
    output logic        fe_rsp_squashed_o,
    input  logic [ID_W-1:0]    fe_rsp_id_i,
    input  logic [EPOCH_W-1:0] fe_rsp_epoch_i,
    input  logic [31:0] fe_rsp_data_i,
    input  logic [2:0]  fe_rsp_len_i,
    input  logic        fe_rsp_fault_i,

    input  logic        fe_redirect_valid_i,
    input  logic [63:0] fe_redirect_pc_i,
    input  logic        fe_flush_i,

    output logic        fe_out_valid_o,
    input  logic        fe_out_ready_i,
    output logic [63:0] fe_out_pc_o,
    output logic [31:0] fe_out_bits_o,
    output logic [2:0]  fe_out_len_o,
    output logic        fe_out_illegal_o,
    output logic        fe_out_fault_o,
    output logic [63:0] fe_out_cause_o,
    output logic [63:0] fe_fetch_pc_o,
    output logic [31:0] fe_delivered_ctr_o,
    output logic [31:0] fe_fault_ctr_o,
    output logic [31:0] fe_illegal_ctr_o,
    output logic        fe_rsp_live_o,
    output logic [2:0]  fe_rsp_len_o,

    // Decoder + execution datapath
    input  logic        dec_from_fetch_i,
    input  logic [31:0] dec_insn_i,
    input  logic        dec_insn16_i,
    input  logic [63:0] ex_pc_i,
    input  logic [2:0]  ex_len_i,
    input  logic [63:0] ex_rs1_val_i,
    input  logic [63:0] ex_rs2_val_i,

    output logic        dec_valid_o,
    output logic        dec_illegal_o,
    output logic        dec_uses_rs1_o,
    output logic        dec_uses_rs2_o,
    output logic        dec_uses_imm_o,
    output logic [4:0]  dec_rs1_o,
    output logic [4:0]  dec_rs2_o,
    output logic [4:0]  dec_rd_o,
    output logic [63:0] dec_imm_o,
    output logic [5:0]  dec_alu_op_o,
    output logic        dec_uses_alu_o,
    output logic        dec_reg_write_o,
    output logic [2:0]  dec_mem_kind_o,
    output logic [2:0]  dec_mem_size_o,
    output logic        dec_mem_signed_o,
    output logic [3:0]  dec_amo_op_o,
    output logic        dec_amo_aq_o,
    output logic        dec_amo_rl_o,
    output logic        dec_is_lr_o,
    output logic        dec_is_sc_o,
    output logic        dec_is_branch_o,
    output logic [2:0]  dec_branch_funct_o,
    output logic        dec_is_jal_o,
    output logic        dec_is_jalr_o,
    output logic        dec_is_auipc_o,
    output logic        dec_writes_link_o,
    output logic        dec_is_system_o,
    output logic        dec_is_ecall_o,
    output logic        dec_is_ebreak_o,
    output logic        dec_is_mret_o,
    output logic        dec_is_sret_o,
    output logic        dec_is_fp_o,

    output logic [63:0] ex_alu_result_o,
    output logic        ex_alu_zero_o,
    output logic        ex_br_cmp_taken_o,
    output logic [63:0] ex_br_link_o,
    output logic [63:0] ex_br_target_o,
    output logic        ex_br_is_taken_o,

    // ========================================================================
    // 2. V-045 & V-046: AMO ALU + LSU Endpoint + Reservation Station
    // ========================================================================
    // Standalone combinational AMO ALU
    input  logic [3:0]  amo_op_i,
    input  logic [2:0]  amo_size_i,
    input  logic [2:0]  amo_lane_i,
    input  logic [63:0] amo_old_win_i,
    input  logic [63:0] amo_operand_i,
    output logic [63:0] amo_new_win_o,

    // LSU Endpoint upstream
    input  logic        lsu_req_valid_i,
    output logic        lsu_req_ready_o,
    input  logic [31:0] lsu_req_id_i,
    input  logic        lsu_req_we_i,
    input  logic [63:0] lsu_req_base_i,
    input  logic [63:0] lsu_req_imm_i,
    input  logic [2:0]  lsu_req_size_i,
    input  logic        lsu_req_signed_i,
    input  logic [63:0] lsu_req_store_data_i,
    input  logic        lsu_req_dev_i,
    input  logic        lsu_req_is_amo_i,
    input  logic [3:0]  lsu_req_amo_op_i,
    input  logic        lsu_req_aq_i,
    input  logic        lsu_req_rl_i,
    input  logic        lsu_req_is_lr_i,
    input  logic        lsu_req_is_sc_i,
    input  logic        lsu_pmp_deny_i,
    input  logic [63:0] lsu_req_tval_i,
    input  logic        lsu_flush_i,

    output logic        lsu_rsp_valid_o,
    input  logic        lsu_rsp_ready_i,
    output logic [31:0] lsu_rsp_id_o,
    output logic        lsu_rsp_fault_o,
    output logic [63:0] lsu_rsp_cause_o,
    output logic [63:0] lsu_rsp_tval_o,
    output logic [63:0] lsu_rsp_data_o,

    // LSU Endpoint downstream memory port
    output logic        lsu_mem_req_valid_o,
    input  logic        lsu_mem_req_ready_i,
    output logic        lsu_mem_req_we_o,
    output logic [63:0] lsu_mem_req_addr_o,
    output logic [2:0]  lsu_mem_req_size_o,
    output logic [7:0]  lsu_mem_req_wstrb_o,
    output logic [63:0] lsu_mem_req_wdata_o,
    output logic        lsu_mem_req_amo_o,
    output logic [3:0]  lsu_mem_req_amo_op_o,
    output logic        lsu_mem_req_aq_o,
    output logic        lsu_mem_req_rl_o,

    input  logic        lsu_mem_rsp_valid_i,
    output logic        lsu_mem_rsp_ready_o,
    input  logic [63:0] lsu_mem_rsp_rdata_i,
    input  logic        lsu_mem_rsp_fault_i,

    // Reservation station external snoop & flush
    input  logic        res_flush_i,
    input  logic        ext_write_valid_i,
    input  logic [63:0] ext_write_addr_i,
    input  logic [3:0]  ext_write_bytes_i,

    // LSU & Reservation observability
    output logic        lsu_busy_o,
    output logic [31:0] lsu_load_ctr_o,
    output logic [31:0] lsu_store_ctr_o,
    output logic [31:0] lsu_txn_ctr_o,
    output logic [31:0] lsu_misaligned_ctr_o,
    output logic [31:0] lsu_access_fault_ctr_o,
    output logic [31:0] lsu_rsp_ctr_o,
    output logic [63:0] lsu_last_fault_cause_o,
    output logic [63:0] lsu_last_fault_tval_o,
    output logic [63:0] lsu_inflight_addr_o,
    output logic [1:0]  lsu_txn_kind_o,
    output logic        lsu_txn_dev_o,
    output logic [31:0] lsu_lr_ctr_o,
    output logic [31:0] lsu_sc_ok_ctr_o,
    output logic [31:0] lsu_sc_fail_ctr_o,

    output logic        res_valid_o,
    output logic [63:0] res_granule_o,
    output logic [31:0] res_set_ctr_o,
    output logic [31:0] res_clear_ctr_o,
    output logic [31:0] res_ext_inval_ctr_o,
    output logic [31:0] res_hit_ctr_o,
    output logic [31:0] res_miss_ctr_o,

    // ========================================================================
    // 3. V-047: CSR + Interrupt + PMP Subsystem
    // ========================================================================
    input  logic [11:0] csr_addr_i,
    input  logic        csr_we_i,
    input  logic [1:0]  csr_op_i,
    input  logic [63:0] csr_wdata_i,
    input  logic        cnt_cycle_i,
    input  logic [RETIRE_COUNT_W-1:0] cnt_instret_i,
    input  logic        trap_valid_i,
    input  logic [63:0] trap_cause_i,
    input  logic [63:0] trap_tval_i,
    input  logic [63:0] trap_epc_i,
    input  logic        mret_valid_i,
    input  logic        sret_valid_i,
    input  logic [63:0] mtime_i,

    // Interrupt & WFI inputs
    input  logic        irq_soft_i,
    input  logic        irq_timer_i,
    input  logic        irq_ext_i,
    input  logic        core_can_trap_i,
    input  logic        wfi_valid_i,

    // PMP query ports (data, fetch, store-commit)
    input  logic [63:0] pmp_req_addr_i,
    input  logic [3:0]  pmp_req_bytes_i,
    input  logic        pmp_req_r_i,
    input  logic        pmp_req_w_i,
    input  logic        pmp_req_x_i,
    input  logic [1:0]  pmp_req_priv_i,
    input  logic        pmp_use_eff_priv_i,
    input  logic [63:0] pmp_f_req_addr_i,
    input  logic [3:0]  pmp_f_req_bytes_i,
    input  logic [1:0]  pmp_f_req_priv_i,

    output logic [63:0] csr_rdata_o,
    output logic        csr_illegal_o,
    output logic        csr_wr_illegal_o,
    output logic        trap_commit_o,
    output logic [63:0] trap_target_o,
    output logic        mret_commit_o,
    output logic [63:0] mret_target_o,
    output logic        sret_commit_o,
    output logic [63:0] sret_target_o,
    output logic        mret_illegal_o,
    output logic        sret_illegal_o,
    output logic        wfi_illegal_o,
    output logic [1:0]  o_priv_o,
    output logic [1:0]  o_eff_data_priv_o,
    output logic        o_mprv_o,
    output logic        o_sum_o,
    output logic        o_mxr_o,
    output logic [63:0] o_mstatus_o,
    output logic [63:0] o_mtvec_o,
    output logic [63:0] o_mepc_o,
    output logic [63:0] o_mcause_o,
    output logic [63:0] o_mtval_o,
    output logic [63:0] o_mscratch_o,
    output logic [63:0] o_mie_o,
    output logic [63:0] o_mip_o,
    output logic [63:0] o_medeleg_o,
    output logic [63:0] o_mideleg_o,
    output logic [63:0] o_sstatus_o,
    output logic [63:0] o_stvec_o,
    output logic [63:0] o_sepc_o,
    output logic [63:0] o_scause_o,
    output logic [63:0] o_stval_o,
    output logic [63:0] o_sscratch_o,
    output logic [63:0] o_sie_o,
    output logic [63:0] o_sip_o,
    output logic [63:0] o_satp_o,
    output logic [31:0] o_csr_wr_ctr_o,
    output logic [31:0] o_csr_illegal_wr_ctr_o,
    output logic [31:0] o_csr_trap_ctr_o,
    output logic [31:0] o_csr_mret_ctr_o,
    output logic [31:0] o_csr_sret_ctr_o,
    output logic [31:0] o_csr_trap_s_ctr_o,
    output logic [31:0] o_csr_priv_illegal_ctr_o,
    output logic [31:0] o_csr_priv_change_ctr_o,

    output logic        irq_valid_o,
    output logic [63:0] irq_cause_o,
    output logic        wfi_halt_o,
    output logic [7:0]  o_irq_ctr_o,
    output logic [7:0]  o_halt_cycles_o,
    output logic [7:0]  o_wake_ctr_o,
    output logic [7:0]  o_spurious_wake_ctr_o,

    output logic        pmp_allow_o,
    output logic        pmp_matched_o,
    output logic        pmp_locked_o,
    output logic        pmp_f_allow_o,
    output logic        pmp_f_matched_o,
    output logic        pmp_f_locked_o,
    output logic [31:0] pmp_query_ctr_o,
    output logic [31:0] pmp_deny_ctr_o,
    output logic [31:0] pmp_locked_ctr_o,
    output logic [31:0] pmp_fetch_deny_ctr_o,

    // ========================================================================
    // 4. V-048 & V-049: Standalone PTW + Dual Hart TLBs (u_tlb0, u_tlb1)
    // ========================================================================
    // Standalone PTW
    input  logic        ptw_xl_valid_i,
    output logic        ptw_xl_ready_o,
    input  logic [63:0] ptw_xl_va_i,
    input  logic [1:0]  ptw_xl_kind_i,
    input  logic [1:0]  ptw_xl_priv_i,
    input  logic [3:0]  ptw_xl_mode_i,
    input  logic [43:0] ptw_xl_ppn_i,
    input  logic        ptw_xl_sum_i,
    input  logic        ptw_xl_mxr_i,
    input  logic        ptw_xl_pbmte_i,
    input  logic        ptw_xl_cancel_i,
    input  logic        ptw_xl_rsp_ready_i,
    output logic        ptw_xl_rsp_valid_o,
    output logic [63:0] ptw_xl_pa_o,
    output logic        ptw_xl_fault_o,
    output logic [3:0]  ptw_xl_cause_o,
    output logic [63:0] ptw_xl_tval_o,
    output logic [3:0]  ptw_xl_perms_o,
    output logic [2:0]  ptw_xl_attr_o,
    output logic [1:0]  ptw_xl_pbmt_o,
    output logic        ptw_xl_bare_o,
    output logic        ptw_mem_req_valid_o,
    input  logic        ptw_mem_req_ready_i,
    output logic        ptw_mem_req_we_o,
    output logic [63:0] ptw_mem_req_addr_o,
    output logic [63:0] ptw_mem_req_wdata_o,
    output logic [7:0]  ptw_mem_req_wstrb_o,
    input  logic        ptw_mem_rsp_valid_i,
    output logic        ptw_mem_rsp_ready_o,
    input  logic [63:0] ptw_mem_rsp_rdata_i,
    input  logic        ptw_mem_rsp_fault_i,
    output logic        o_ptw_busy_o,
    output logic [31:0] o_ptw_walk_ctr_o,
    output logic [31:0] o_ptw_leaf_ctr_o,
    output logic [31:0] o_ptw_fault_ctr_o,
    output logic [31:0] o_ptw_ad_fault_ctr_o,
    output logic [31:0] o_ptw_cancel_ctr_o,
    output logic [31:0] o_ptw_bare_ctr_o,

    // Hart 0 TLB (u_tlb0)
    input  logic        tlb0_xl_valid_i,
    output logic        tlb0_xl_ready_o,
    input  logic [63:0] tlb0_xl_va_i,
    input  logic [1:0]  tlb0_xl_kind_i,
    input  logic [1:0]  tlb0_xl_priv_i,
    input  logic [3:0]  tlb0_xl_mode_i,
    input  logic [43:0] tlb0_xl_ppn_i,
    input  logic [15:0] tlb0_xl_asid_i,
    input  logic        tlb0_xl_sum_i,
    input  logic        tlb0_xl_mxr_i,
    input  logic        tlb0_xl_cancel_i,
    input  logic        tlb0_xl_rsp_ready_i,
    output logic        tlb0_xl_rsp_valid_o,
    output logic [63:0] tlb0_xl_pa_o,
    output logic        tlb0_xl_fault_o,
    output logic [3:0]  tlb0_xl_cause_o,
    output logic [63:0] tlb0_xl_tval_o,
    output logic [3:0]  tlb0_xl_perms_o,
    output logic [2:0]  tlb0_xl_attr_o,
    output logic [1:0]  tlb0_xl_pbmt_o,
    output logic        tlb0_xl_bare_o,
    input  logic        tlb0_sfence_valid_i,
    input  logic [63:0] tlb0_sfence_va_i,
    input  logic        tlb0_sfence_has_va_i,
    input  logic [15:0] tlb0_sfence_asid_i,
    input  logic        tlb0_sfence_has_asid_i,
    input  logic        tlb0_satp_write_i,
    output logic        tlb0_mem_req_valid_o,
    input  logic        tlb0_mem_req_ready_i,
    output logic        tlb0_mem_req_we_o,
    output logic [63:0] tlb0_mem_req_addr_o,
    output logic [63:0] tlb0_mem_req_wdata_o,
    output logic [7:0]  tlb0_mem_req_wstrb_o,
    input  logic        tlb0_mem_rsp_valid_i,
    output logic        tlb0_mem_rsp_ready_o,
    input  logic [63:0] tlb0_mem_rsp_rdata_i,
    input  logic        tlb0_mem_rsp_fault_i,
    output logic        o_tlb0_hit_o,
    output logic [31:0] o_tlb0_hit_ctr_o,
    output logic [31:0] o_tlb0_miss_ctr_o,
    output logic [31:0] o_tlb0_perm_fault_ctr_o,
    output logic [31:0] o_tlb0_install_ctr_o,
    output logic [31:0] o_tlb0_evict_ctr_o,
    output logic [31:0] o_tlb0_stale_ctr_o,
    output logic [31:0] o_tlb0_sfence_ctr_o,
    output logic [31:0] o_tlb0_satp_flush_ctr_o,
    output logic [31:0] o_tlb0_cancel_ctr_o,
    output logic [15:0] o_tlb0_gen_o,
    output logic [31:0] o_tlb0_walk_ctr_o,
    output logic [31:0] o_tlb0_ad_fault_ctr_o,

    // Hart 1 TLB (u_tlb1) for multi-hart shootdown (V-049)
    input  logic        tlb1_xl_valid_i,
    output logic        tlb1_xl_ready_o,
    input  logic [63:0] tlb1_xl_va_i,
    input  logic [1:0]  tlb1_xl_kind_i,
    input  logic [1:0]  tlb1_xl_priv_i,
    input  logic [3:0]  tlb1_xl_mode_i,
    input  logic [43:0] tlb1_xl_ppn_i,
    input  logic [15:0] tlb1_xl_asid_i,
    input  logic        tlb1_xl_sum_i,
    input  logic        tlb1_xl_mxr_i,
    input  logic        tlb1_xl_cancel_i,
    input  logic        tlb1_xl_rsp_ready_i,
    output logic        tlb1_xl_rsp_valid_o,
    output logic [63:0] tlb1_xl_pa_o,
    output logic        tlb1_xl_fault_o,
    output logic [3:0]  tlb1_xl_cause_o,
    output logic [63:0] tlb1_xl_tval_o,
    output logic [3:0]  tlb1_xl_perms_o,
    output logic [2:0]  tlb1_xl_attr_o,
    output logic [1:0]  tlb1_xl_pbmt_o,
    output logic        tlb1_xl_bare_o,
    input  logic        tlb1_sfence_valid_i,
    input  logic [63:0] tlb1_sfence_va_i,
    input  logic        tlb1_sfence_has_va_i,
    input  logic [15:0] tlb1_sfence_asid_i,
    input  logic        tlb1_sfence_has_asid_i,
    input  logic        tlb1_satp_write_i,
    output logic        tlb1_mem_req_valid_o,
    input  logic        tlb1_mem_req_ready_i,
    output logic        tlb1_mem_req_we_o,
    output logic [63:0] tlb1_mem_req_addr_o,
    output logic [63:0] tlb1_mem_req_wdata_o,
    output logic [7:0]  tlb1_mem_req_wstrb_o,
    input  logic        tlb1_mem_rsp_valid_i,
    output logic        tlb1_mem_rsp_ready_o,
    input  logic [63:0] tlb1_mem_rsp_rdata_i,
    input  logic        tlb1_mem_rsp_fault_i,
    output logic        o_tlb1_hit_o,
    output logic [31:0] o_tlb1_hit_ctr_o,
    output logic [31:0] o_tlb1_miss_ctr_o,
    output logic [31:0] o_tlb1_perm_fault_ctr_o,
    output logic [31:0] o_tlb1_install_ctr_o,
    output logic [31:0] o_tlb1_evict_ctr_o,
    output logic [31:0] o_tlb1_stale_ctr_o,
    output logic [31:0] o_tlb1_sfence_ctr_o,
    output logic [31:0] o_tlb1_satp_flush_ctr_o,
    output logic [31:0] o_tlb1_cancel_ctr_o,
    output logic [15:0] o_tlb1_gen_o,
    output logic [31:0] o_tlb1_walk_ctr_o,
    output logic [31:0] o_tlb1_ad_fault_ctr_o
);

  // ==========================================================================
  // 1. Fetch + Decoder + ALU + Branch Compare + Branch Target (V-044)
  // ==========================================================================
  mosaic_fetch #(
      .ID_W    (ID_W),
      .CNT_W   (CNT_W),
      .EPOCH_W (EPOCH_W)
  ) u_fetch (
      .clk                 (clk),
      .rst                 (rst),
      .req_valid           (fe_req_valid_i),
      .req_pc              (fe_req_pc_i),
      .req_ready           (fe_req_ready_o),
      .req_id              (fe_req_id_o),
      .req_epoch           (fe_req_epoch_o),
      .rsp_valid           (fe_rsp_valid_i),
      .rsp_ready           (fe_rsp_ready_o),
      .rsp_squashed        (fe_rsp_squashed_o),
      .rsp_id              (fe_rsp_id_i),
      .rsp_epoch           (fe_rsp_epoch_i),
      .rsp_data            (fe_rsp_data_i),
      .rsp_len             (fe_rsp_len_i),
      .rsp_fault           (fe_rsp_fault_i),
      .redirect_valid      (fe_redirect_valid_i),
      .redirect_pc         (fe_redirect_pc_i),
      .pred_valid          (1'b0),
      .pred_pc             (64'd0),
      .pred_is_branch      (1'b0),
      .pred_is_jump        (1'b0),
      .pred_is_return      (1'b0),
      .upd_valid           (1'b0),
      .upd_pc              (64'd0),
      .upd_is_branch       (1'b0),
      .upd_is_jump         (1'b0),
      .upd_is_call         (1'b0),
      .upd_is_return       (1'b0),
      .upd_is_taken        (1'b0),
      .upd_target          (64'd0),
      .ckpt_valid          (1'b0),
      .flush               (fe_flush_i),
      .pred_next_valid     (),
      .pred_next_pc        (),
      .pred_squashed       (),
      .pred_taken          (),
      .pred_btb_hit        (),
      .pred_btb_miss       (),
      .pred_ras_valid      (),
      .pred_ras_underflow  (),
      .ras_overflow        (),
      .ras_underflow       (),
      .out_valid           (fe_out_valid_o),
      .out_ready           (fe_out_ready_i),
      .out_pc              (fe_out_pc_o),
      .out_bits            (fe_out_bits_o),
      .out_len             (fe_out_len_o),
      .out_illegal         (fe_out_illegal_o),
      .out_fault           (fe_out_fault_o),
      .out_cause           (fe_out_cause_o),
      .outstanding_count   (),
      .cancel_pending      (),
      .epoch_now           (),
      .issued_count        (),
      .accept_count        (),
      .drop_count          (),
      .stale_drop_count    (),
      .squashed_drop_count (),
      .credit_drop_count   (),
      .delivered_count     (fe_delivered_ctr_o),
      .fault_count         (fe_fault_ctr_o),
      .illegal_count       (fe_illegal_ctr_o),
      .deny_count          (),
      .cancel_count        (),
      .fetch_pc            (),
      .o_dbg_state         (),
      .o_rsp_live          (fe_rsp_live_o),
      .o_rsp_len           (fe_rsp_len_o)
  );

  // Sequential fetch PC tracker (matching mosaic_core.sv §1a lines 2543-2583)
  logic [63:0] seq_fetch_pc_q;
  always_ff @(posedge clk) begin
    if (rst) begin
      seq_fetch_pc_q <= mosaic_cfg_pkg::MOSAIC_RESET_VECTOR;
    end else if (fe_redirect_valid_i) begin
      seq_fetch_pc_q <= fe_redirect_pc_i;
    end else if (fe_rsp_live_o) begin
`ifdef MOSAIC_CORE_MUTANT_FETCH_PC_PLUS4
      seq_fetch_pc_q <= seq_fetch_pc_q + 64'd4;
`else
      seq_fetch_pc_q <= seq_fetch_pc_q + {61'd0, fe_rsp_len_o};
`endif
    end
  end
  assign fe_fetch_pc_o = seq_fetch_pc_q;

  logic [31:0] dec_insn_mux;
  logic        dec_insn16_mux;
  assign dec_insn_mux   = dec_from_fetch_i ? fe_out_bits_o : dec_insn_i;
  assign dec_insn16_mux = dec_from_fetch_i ? (fe_out_len_o == 3'd2) : dec_insn16_i;

  mosaic_pkg::decode_ctl_t dec_ctl_raw;
  mosaic_pkg::decode_ctl_t dec_ctl;
  mosaic_decoder u_dec (
      .insn_raw (dec_insn_mux),
      .insn16   (dec_insn16_mux),
      .ctl      (dec_ctl_raw)
  );

  // Front-end A-extension (OP_AMO) decode overlay, matching mosaic_core.sv §2a
  logic [4:0]          amo_f5_c;
  logic [2:0]          amo_f3_c;
  logic                amo_size_ok_c;
  logic                amo_op_ok_c;
  mosaic_pkg::amo_op_e amo_op_c;
  logic                lr_c;
  logic                sc_c;

  assign amo_f5_c      = dec_insn_mux[31:27];
  assign amo_f3_c      = dec_insn_mux[14:12];
  assign amo_size_ok_c = (amo_f3_c == 3'b010) || (amo_f3_c == 3'b011);
  assign lr_c          = (amo_f5_c == 5'b00010) && (dec_insn_mux[24:20] == 5'd0);
  assign sc_c          = (amo_f5_c == 5'b00011);

  always_comb begin
    amo_op_ok_c = 1'b1;
    amo_op_c    = mosaic_pkg::AMO_ADD;
    case (amo_f5_c)
      5'b00000: amo_op_c = mosaic_pkg::AMO_ADD;
      5'b00001: amo_op_c = mosaic_pkg::AMO_SWAP;
      5'b00100: amo_op_c = mosaic_pkg::AMO_XOR;
      5'b01100: amo_op_c = mosaic_pkg::AMO_AND;
      5'b01000: amo_op_c = mosaic_pkg::AMO_OR;
      5'b10000: amo_op_c = mosaic_pkg::AMO_MIN;
      5'b10100: amo_op_c = mosaic_pkg::AMO_MAX;
      5'b11000: amo_op_c = mosaic_pkg::AMO_MINU;
      5'b11100: amo_op_c = mosaic_pkg::AMO_MAXU;
      default:  amo_op_ok_c = 1'b0;
    endcase

    dec_ctl = dec_ctl_raw;
    if (!dec_insn16_mux && (dec_insn_mux[6:0] == mosaic_pkg::OP_AMO) &&
        (amo_op_ok_c || lr_c || sc_c) && amo_size_ok_c) begin
      dec_ctl.valid      = 1'b1;
      dec_ctl.illegal    = 1'b0;
      dec_ctl.uses_rs1   = 1'b1;
      dec_ctl.uses_rs2   = !lr_c;
      dec_ctl.uses_imm   = 1'b0;
      dec_ctl.rs1        = dec_insn_mux[19:15];
      dec_ctl.rs2        = dec_insn_mux[24:20];
      dec_ctl.rd         = dec_insn_mux[11:7];
      dec_ctl.reg_write  = (dec_insn_mux[11:7] != 5'd0);
      dec_ctl.mem_kind   = lr_c ? mosaic_pkg::MEM_LR
                         : sc_c ? mosaic_pkg::MEM_SC
                         : mosaic_pkg::MEM_AMO;
      dec_ctl.amo_op     = amo_op_c;
      dec_ctl.mem_size   = (amo_f3_c == 3'b010) ? mosaic_pkg::SZ_WORD
                                                : mosaic_pkg::SZ_DBL;
      dec_ctl.mem_signed = !sc_c;
      dec_ctl.amo_aq     = dec_insn_mux[26];
      dec_ctl.amo_rl     = dec_insn_mux[25];
      dec_ctl.is_lr      = lr_c;
      dec_ctl.is_sc      = sc_c;
      dec_ctl.imm        = 64'd0;
    end
  end

  assign dec_valid_o        = dec_ctl.valid;
  assign dec_illegal_o      = dec_ctl.illegal;
  assign dec_uses_rs1_o     = dec_ctl.uses_rs1;
  assign dec_uses_rs2_o     = dec_ctl.uses_rs2;
  assign dec_uses_imm_o     = dec_ctl.uses_imm;
  assign dec_rs1_o          = dec_ctl.rs1;
  assign dec_rs2_o          = dec_ctl.rs2;
  assign dec_rd_o           = dec_ctl.rd;
  assign dec_imm_o          = dec_ctl.imm;
  assign dec_alu_op_o       = dec_ctl.alu_op;
  assign dec_uses_alu_o     = dec_ctl.uses_alu;
  assign dec_reg_write_o    = dec_ctl.reg_write;
  assign dec_mem_kind_o     = dec_ctl.mem_kind;
  assign dec_mem_size_o     = dec_ctl.mem_size;
  assign dec_mem_signed_o   = dec_ctl.mem_signed;
  assign dec_amo_op_o       = dec_ctl.amo_op;
  assign dec_amo_aq_o       = dec_ctl.amo_aq;
  assign dec_amo_rl_o       = dec_ctl.amo_rl;
  assign dec_is_lr_o        = dec_ctl.is_lr;
  assign dec_is_sc_o        = dec_ctl.is_sc;
  assign dec_is_branch_o    = dec_ctl.is_branch;
  assign dec_branch_funct_o = dec_ctl.branch_funct;
  assign dec_is_jal_o       = dec_ctl.is_jal;
  assign dec_is_jalr_o      = dec_ctl.is_jalr;
  assign dec_is_auipc_o     = dec_ctl.is_auipc;
  assign dec_writes_link_o  = dec_ctl.writes_link;
  assign dec_is_system_o    = dec_ctl.is_system;
  assign dec_is_ecall_o     = dec_ctl.is_ecall;
  assign dec_is_ebreak_o    = dec_ctl.is_ebreak;
  assign dec_is_mret_o      = dec_ctl.is_mret;
  assign dec_is_sret_o      = dec_ctl.is_sret;
  assign dec_is_fp_o        = dec_ctl.is_fp;

  logic [63:0] ex_pc_mux;
  logic [2:0]  ex_len_mux;
  assign ex_pc_mux  = dec_from_fetch_i ? fe_out_pc_o  : ex_pc_i;
  assign ex_len_mux = dec_from_fetch_i ? fe_out_len_o : ex_len_i;

  logic [63:0] alu_a_in;
  logic [63:0] alu_b_in;
  assign alu_a_in = dec_ctl.is_auipc ? ex_pc_mux
                  : (dec_ctl.uses_rs1 && (dec_ctl.rs1 != 5'd0)) ? ex_rs1_val_i
                  : 64'd0;
  assign alu_b_in = dec_ctl.uses_imm ? dec_ctl.imm
                  : (dec_ctl.uses_rs2 && (dec_ctl.rs2 != 5'd0)) ? ex_rs2_val_i
                  : 64'd0;

  mosaic_alu u_alu (
      .a      (alu_a_in),
      .b      (alu_b_in),
      .op     (dec_ctl.alu_op),
      .result (ex_alu_result_o),
      .zero   (ex_alu_zero_o)
  );

  mosaic_branch_cmp u_brcmp (
      .rs1_value    (ex_rs1_val_i),
      .rs2_value    (ex_rs2_val_i),
      .branch_funct (dec_ctl.branch_funct),
      .taken        (ex_br_cmp_taken_o)
  );

  logic [63:0] br_pc_target;
  logic [63:0] br_jalr_target;

  mosaic_branch_target u_brtgt (
      .pc           (ex_pc_mux),
      .insn_len     (ex_len_mux),
      .imm          (dec_ctl.imm),
      .is_branch    (dec_ctl.is_branch),
      .is_jal       (dec_ctl.is_jal),
      .is_jalr      (dec_ctl.is_jalr),
      .branch_taken (ex_br_cmp_taken_o),
      .link         (ex_br_link_o),
      .target       (br_pc_target),
      .is_taken     (ex_br_is_taken_o)
  );

  mosaic_branch_target u_brtgt_jalr (
      .pc           (ex_rs1_val_i),
      .insn_len     (ex_len_mux),
      .imm          (dec_ctl.imm),
      .is_branch    (1'b0),
      .is_jal       (1'b0),
      .is_jalr      (dec_ctl.is_jalr),
      .branch_taken (1'b0),
      .link         (),
      .target       (br_jalr_target),
      .is_taken     ()
  );

  assign ex_br_target_o = dec_ctl.is_jalr ? br_jalr_target : br_pc_target;

  // ==========================================================================
  // 2. Standalone AMO ALU + LSU Endpoint + Reservation Station (V-045, V-046)
  // ==========================================================================
  mosaic_amo_alu u_amo_alu (
      .op_i      (mosaic_pkg::amo_op_e'(amo_op_i)),
      .size_i    (amo_size_i),
      .lane_i    (amo_lane_i),
      .old_win_i (amo_old_win_i),
      .operand_i (amo_operand_i),
      .new_win_o (amo_new_win_o)
  );

  localparam int unsigned UOP_ID_W = $bits(mosaic_uop_pkg::uop_id_t);
  mosaic_uop_pkg::lsu_req_t lsu_up_req;
  mosaic_uop_pkg::lsu_rsp_t lsu_up_rsp;
  mosaic_uop_pkg::mem_req_t lsu_dn_req;
  mosaic_uop_pkg::mem_rsp_t lsu_dn_rsp;

  always_comb begin
    lsu_up_req.id         = lsu_req_id_i[UOP_ID_W-1:0];
    lsu_up_req.we         = lsu_req_we_i;
    lsu_up_req.base       = lsu_req_base_i;
    lsu_up_req.imm        = lsu_req_imm_i;
    lsu_up_req.size       = lsu_req_size_i;
    lsu_up_req.signed_    = lsu_req_signed_i;
    lsu_up_req.store_data = lsu_req_store_data_i;
    lsu_up_req.is_amo     = lsu_req_is_amo_i;
    lsu_up_req.amo_op     = mosaic_pkg::amo_op_e'(lsu_req_amo_op_i);
    lsu_up_req.aq         = lsu_req_aq_i;
    lsu_up_req.rl         = lsu_req_rl_i;
    lsu_up_req.is_lr      = lsu_req_is_lr_i;
    lsu_up_req.is_sc      = lsu_req_is_sc_i;
  end

  always_comb begin
    lsu_dn_rsp.rdata = lsu_mem_rsp_rdata_i;
    lsu_dn_rsp.fault = lsu_mem_rsp_fault_i;
  end

  assign lsu_rsp_id_o    = {{(32 - UOP_ID_W){1'b0}}, lsu_up_rsp.id};
  assign lsu_rsp_fault_o = lsu_up_rsp.fault;
  assign lsu_rsp_cause_o = lsu_up_rsp.cause;
  assign lsu_rsp_tval_o  = lsu_up_rsp.tval;
  assign lsu_rsp_data_o  = lsu_up_rsp.data;

  assign lsu_mem_req_we_o     = lsu_dn_req.we;
  assign lsu_mem_req_addr_o   = lsu_dn_req.addr;
  assign lsu_mem_req_size_o   = lsu_dn_req.size;
  assign lsu_mem_req_wstrb_o  = lsu_dn_req.wstrb;
  assign lsu_mem_req_wdata_o  = lsu_dn_req.wdata;
  assign lsu_mem_req_amo_o    = lsu_dn_req.amo;
  assign lsu_mem_req_amo_op_o = lsu_dn_req.amo_op;
  assign lsu_mem_req_aq_o     = lsu_dn_req.aq;
  assign lsu_mem_req_rl_o     = lsu_dn_req.rl;

  logic        res_set, res_check, res_consume, res_write, res_hit;
  logic [63:0] res_set_addr, res_check_addr, res_write_addr;
  logic [3:0]  res_write_bytes;

  mosaic_reservation u_reservation (
      .clk               (clk),
      .rst               (rst),
      .set_valid_i       (res_set),
      .set_addr_i        (res_set_addr),
      .check_addr_i      (res_check_addr),
      .check_valid_i     (res_check),
      .hit_o             (res_hit),
      .consume_valid_i   (res_consume),
      .flush_valid_i     (res_flush_i),
      .own_write_valid_i (res_write),
      .own_write_addr_i  (res_write_addr),
      .own_write_bytes_i (res_write_bytes),
      .ext_write_valid_i (ext_write_valid_i),
      .ext_write_addr_i  (ext_write_addr_i),
      .ext_write_bytes_i (ext_write_bytes_i),
      .valid_o           (res_valid_o),
      .granule_o         (res_granule_o),
      .set_ctr_o         (res_set_ctr_o),
      .clear_ctr_o       (res_clear_ctr_o),
      .clear_ext_ctr_o   (res_ext_inval_ctr_o),
      .hit_ctr_o         (res_hit_ctr_o),
      .miss_ctr_o        (res_miss_ctr_o)
  );

  mosaic_lsu_endpoint u_lsu (
      .clk                   (clk),
      .rst                   (rst),
      .req_valid_i           (lsu_req_valid_i),
      .req_ready_o           (lsu_req_ready_o),
      .req_i                 (lsu_up_req),
      .req_dev_i             (lsu_req_dev_i),
      .o_req_addr_o          (),
      .pmp_deny_i            (lsu_pmp_deny_i),
      .req_tval_i            (lsu_req_tval_i),
      .rsp_valid_o           (lsu_rsp_valid_o),
      .rsp_ready_o           (lsu_rsp_ready_i),
      .rsp_o                 (lsu_up_rsp),
      .mem_req_valid_o       (lsu_mem_req_valid_o),
      .mem_req_ready_i       (lsu_mem_req_ready_i),
      .mem_req_o             (lsu_dn_req),
      .mem_rsp_valid_i       (lsu_mem_rsp_valid_i),
      .mem_rsp_ready_o       (lsu_mem_rsp_ready_o),
      .mem_rsp_i             (lsu_dn_rsp),
      .pipe_id_i             ('0),
      .o_pipe_id             (),
      .o_live                (),
      .res_hit_i             (res_hit),
      .res_set_valid_o       (res_set),
      .res_set_addr_o        (res_set_addr),
      .res_check_valid_o     (res_check),
      .res_check_addr_o      (res_check_addr),
      .res_consume_o         (res_consume),
      .res_own_write_valid_o (res_write),
      .res_own_write_addr_o  (res_write_addr),
      .res_own_write_bytes_o (res_write_bytes),
      .flush_i               (lsu_flush_i),
      .o_busy                (lsu_busy_o),
      .o_load_ctr            (lsu_load_ctr_o),
      .o_store_ctr           (lsu_store_ctr_o),
      .o_txn_ctr             (lsu_txn_ctr_o),
      .o_misaligned_ctr      (lsu_misaligned_ctr_o),
      .o_access_fault_ctr    (lsu_access_fault_ctr_o),
      .o_rsp_ctr             (lsu_rsp_ctr_o),
      .o_last_fault_cause    (lsu_last_fault_cause_o),
      .o_last_fault_tval     (lsu_last_fault_tval_o),
      .o_inflight_addr       (lsu_inflight_addr_o),
      .o_inflight_size       (),
      .o_txn_id              (),
      .o_txn_dev             (lsu_txn_dev_o),
      .o_txn_kind            (lsu_txn_kind_o),
      .o_lr_ctr              (lsu_lr_ctr_o),
      .o_sc_ok_ctr           (lsu_sc_ok_ctr_o),
      .o_sc_fail_ctr         (lsu_sc_fail_ctr_o)
  );

  // ==========================================================================
  // 3. CSR + Interrupt + PMP Subsystem (V-047)
  // ==========================================================================
  logic        pmp_sel_w;
  logic [63:0] pmp_rdata_w;
  logic        pmp_we_w;
  logic [63:0] pmp_wdata_w;
  logic        mip_we_w;
  logic [1:0]  mip_op_w;
  logic [63:0] mip_wdata_w;
  logic [63:0] int_mip_w;
  logic [63:0] csr_hip_w;
  logic [63:0] csr_hie_w;
  logic [63:0] csr_hideleg_w;
  logic [63:0] csr_vsstatus_w;
  logic        csr_v_w;

  mosaic_csr u_csr (
      .clk_i              (clk),
      .rst_i              (rst),
      .csr_addr_i         (csr_addr_i),
      .csr_rdata_o        (csr_rdata_o),
      .csr_illegal_o      (csr_illegal_o),
      .csr_we_i           (csr_we_i),
      .csr_op_i           (mosaic_pkg::csr_op_e'(csr_op_i)),
      .csr_wdata_i        (csr_wdata_i),
      .csr_wr_illegal_o   (csr_wr_illegal_o),
      .cnt_cycle_i        (cnt_cycle_i),
      .cnt_instret_i      (cnt_instret_i),
      .cnt_hpm_i          (5'd0),
      .fp_fs_dirty_i      (1'b0),
      .vec_vs_dirty_i     (1'b0),
      .trap_valid_i       (trap_valid_i),
      .trap_cause_i       (trap_cause_i),
      .trap_tval_i        (trap_tval_i),
      .trap_epc_i         (trap_epc_i),
      .trap_htval_i       (64'd0),
      .trap_htinst_i      (64'd0),
      .trap_gva_i         (1'b0),
      .trap_commit_o      (trap_commit_o),
      .trap_target_o      (trap_target_o),
      .mret_valid_i       (mret_valid_i),
      .mret_commit_o      (mret_commit_o),
      .mret_target_o      (mret_target_o),
      .sret_valid_i       (sret_valid_i),
      .sret_commit_o      (sret_commit_o),
      .sret_target_o      (sret_target_o),
      .mret_illegal_o     (mret_illegal_o),
      .sret_illegal_o     (sret_illegal_o),
      .wfi_illegal_o      (wfi_illegal_o),
      .o_priv_o           (o_priv_o),
      .o_medeleg_o        (o_medeleg_o),
      .o_mideleg_o        (o_mideleg_o),
      .pmp_sel_o          (pmp_sel_w),
      .pmp_rdata_i        (pmp_rdata_w),
      .pmp_we_o           (pmp_we_w),
      .pmp_wdata_o        (pmp_wdata_w),
      .o_v_o              (csr_v_w),
      .o_hstatus_o        (),
      .o_vsstatus_o       (csr_vsstatus_w),
      .o_vsatp_o          (),
      .o_hgatp_o          (),
      .o_hedeleg_o        (),
      .o_hideleg_o        (csr_hideleg_w),
      .o_hie_o            (csr_hie_w),
      .o_hip_o            (csr_hip_w),
      .o_hcounteren_o     (),
      .o_vstvec_o         (),
      .o_htval_o          (),
      .o_vsepc_o          (),
      .o_virtual_insn_o   (),
      .o_sstatus_o        (o_sstatus_o),
      .o_stvec_o          (o_stvec_o),
      .o_sepc_o           (o_sepc_o),
      .o_scause_o         (o_scause_o),
      .o_stval_o          (o_stval_o),
      .o_sscratch_o       (o_sscratch_o),
      .o_sie_o            (o_sie_o),
      .o_sip_o            (o_sip_o),
      .o_satp_o           (o_satp_o),
      .o_senvcfg_o        (),
      .o_scounteren_o     (),
      .o_mcounteren_o     (),
      .o_menvcfg_o        (),
      .o_henvcfg_o        (),
      .o_sret_ctr         (o_csr_sret_ctr_o),
      .o_trap_s_ctr       (o_csr_trap_s_ctr_o),
      .o_priv_illegal_ctr (o_csr_priv_illegal_ctr_o),
      .o_priv_change_ctr  (o_csr_priv_change_ctr_o),
      .mip_i              (int_mip_w),
      .mip_we_o           (mip_we_w),
      .mip_op_o           (mip_op_w),
      .mip_wdata_o        (mip_wdata_w),
      .mtime_i            (mtime_i),
      .o_stimecmp_pending_o (),
      .o_stip_locked_o      (),
      .o_lcofi_req_o        (),
      .o_irq_imminent_o     (),
      .o_mstatus_o        (o_mstatus_o),
      .o_mtvec_o          (o_mtvec_o),
      .o_mepc_o           (o_mepc_o),
      .o_mcause_o         (o_mcause_o),
      .o_mtval_o          (o_mtval_o),
      .o_mscratch_o       (o_mscratch_o),
      .o_mie_o            (o_mie_o),
      .o_mip_o            (o_mip_o),
      .o_misa_o           (),
      .o_mcycle_o         (),
      .o_minstret_o       (),
      .o_fcsr_o           (),
      .o_fflags_o         (),
      .o_frm_o            (),
      .o_wr_ctr           (o_csr_wr_ctr_o),
      .o_illegal_wr_ctr   (o_csr_illegal_wr_ctr_o),
      .o_trap_ctr         (o_csr_trap_ctr_o),
      .o_mret_ctr         (o_csr_mret_ctr_o),
      .o_ztso_en_o        ()
  );

  // Effective privilege for data accesses (MPRV rule, Priv v1.12 3.1.6.3):
  // when mstatus.MPRV (bit 17) is 1 and the access is not instruction fetch,
  // data loads/stores use mstatus.MPP (bits 12:11) as effective privilege.
  assign o_mprv_o          = o_mstatus_o[17];
  assign o_sum_o           = o_mstatus_o[18];
  assign o_mxr_o           = o_mstatus_o[19];
  assign o_eff_data_priv_o = o_mstatus_o[17] ? o_mstatus_o[12:11] : o_priv_o;

  logic [1:0] pmp_data_priv_mux;
  assign pmp_data_priv_mux = pmp_use_eff_priv_i ? o_eff_data_priv_o : pmp_req_priv_i;

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_f2_allow, unused_l0_allow;
  /* verilator lint_on UNUSEDSIGNAL */

  mosaic_pmp u_pmp (
      .clk_i            (clk),
      .rst_i            (rst),
      .csr_addr_i       (csr_addr_i),
      .csr_rdata_o      (pmp_rdata_w),
      .csr_we_i         (pmp_sel_w && pmp_we_w),
      .csr_wdata_i      (pmp_wdata_w),
      .req_addr_i       (pmp_req_addr_i),
      .req_bytes_i      (pmp_req_bytes_i),
      .req_r_i          (pmp_req_r_i),
      .req_w_i          (pmp_req_w_i),
      .req_x_i          (pmp_req_x_i),
      .req_priv_i       (pmp_data_priv_mux),
      .allow_o          (pmp_allow_o),
      .matched_o        (pmp_matched_o),
      .locked_o         (pmp_locked_o),
      .f_req_addr_i     (pmp_f_req_addr_i),
      .f_req_bytes_i    (pmp_f_req_bytes_i),
      .f_req_priv_i     (pmp_f_req_priv_i),
      .f_allow_o        (pmp_f_allow_o),
      .f_matched_o      (pmp_f_matched_o),
      .f_locked_o       (pmp_f_locked_o),
      .f2_req_addr_i    (64'd0),
      .f2_req_bytes_i   (4'd0),
      .f2_allow_o       (unused_f2_allow),
      .l0_req_addr_i    (64'd0),
      .l0_req_bytes_i   (4'd0),
      .l0_req_priv_i    (2'd3),
      .l0_allow_o       (unused_l0_allow),
      .sc_req_addr0_i   (64'd0),
      .sc_req_bytes0_i  (4'd0),
      .sc_req_priv0_i   (2'd3),
      .sc_req_addr1_i   (64'd0),
      .sc_req_bytes1_i  (4'd0),
      .sc_req_priv1_i   (2'd3),
      .sc_allow0_o      (),
      .sc_allow1_o      (),
      .o_query_ctr      (pmp_query_ctr_o),
      .o_deny_ctr       (pmp_deny_ctr_o),
      .o_locked_ctr     (pmp_locked_ctr_o),
      .o_fetch_deny_ctr (pmp_fetch_deny_ctr_o),
      .o_entry_cfg_o    (),
      .o_entry_addr_o   ()
  );

  mosaic_interrupt u_int (
      .clk_i               (clk),
      .rst_i               (rst),
      .irq_soft_i          (irq_soft_i),
      .irq_timer_i         (irq_timer_i),
      .irq_ext_i           (irq_ext_i),
      .mie_i               (o_mie_o),
      .mideleg_i           (o_mideleg_o),
      .mstatus_mie_i       (o_mstatus_o[3]),
      .priv_i              (o_priv_o),
      .mstatus_sie_i       (o_mstatus_o[1]),
      .hip_i               (csr_hip_w),
      .hie_i               (csr_hie_w),
      .hideleg_i           (csr_hideleg_w),
      .vsstatus_sie_i      (csr_vsstatus_w[1]),
      .v_i                 (csr_v_w),
      .mip_we_i            (mip_we_w),
      .mip_op_i            (mosaic_pkg::csr_op_e'(mip_op_w)),
      .mip_wdata_i         (mip_wdata_w),
      .mip_o               (int_mip_w),
      .stimecmp_pending_i  (1'b0),
      .stip_locked_i       (1'b0),
      .lcofi_req_i         (1'b0),
      .core_can_trap_i     (core_can_trap_i),
      .irq_valid_o         (irq_valid_o),
      .irq_cause_o         (irq_cause_o),
      .irq_timer_pending_o (),
      .o_irq_soft_pending  (),
      .o_irq_ext_pending   (),
      .wfi_valid_i         (wfi_valid_i),
      .wfi_halt_o          (wfi_halt_o),
      .o_irq_ctr           (o_irq_ctr_o),
      .o_halt_cycles       (o_halt_cycles_o),
      .o_wake_ctr          (o_wake_ctr_o),
      .o_spurious_wake_ctr (o_spurious_wake_ctr_o)
  );

  // ==========================================================================
  // 4. Standalone PTW + Dual Hart TLBs (V-048, V-049)
  // ==========================================================================
  mosaic_ptw u_ptw (
      .clk               (clk),
      .rst               (rst),
      .xl_req_valid_i    (ptw_xl_valid_i),
      .xl_req_ready_o    (ptw_xl_ready_o),
      .xl_va_i           (ptw_xl_va_i),
      .xl_kind_i         (ptw_xl_kind_i),
      .xl_priv_i         (ptw_xl_priv_i),
      .xl_satp_mode_i    (ptw_xl_mode_i),
      .xl_satp_ppn_i     (ptw_xl_ppn_i),
      .xl_sum_i          (ptw_xl_sum_i),
      .xl_mxr_i          (ptw_xl_mxr_i),
      .xl_pbmte_i        (ptw_xl_pbmte_i),
      .xl_cancel_i       (ptw_xl_cancel_i),
      .xl_rsp_valid_o    (ptw_xl_rsp_valid_o),
      .xl_rsp_ready_i    (ptw_xl_rsp_ready_i),
      .xl_pa_o           (ptw_xl_pa_o),
      .xl_fault_o        (ptw_xl_fault_o),
      .xl_cause_o        (ptw_xl_cause_o),
      .xl_tval_o         (ptw_xl_tval_o),
      .xl_perms_o        (ptw_xl_perms_o),
      .xl_attr_o         (ptw_xl_attr_o),
      .xl_pbmt_o         (ptw_xl_pbmt_o),
      .xl_bare_o         (ptw_xl_bare_o),
      .pte_req_valid_o   (ptw_mem_req_valid_o),
      .pte_req_ready_i   (ptw_mem_req_ready_i),
      .pte_req_we_o      (ptw_mem_req_we_o),
      .pte_req_addr_o    (ptw_mem_req_addr_o),
      .pte_req_wdata_o   (ptw_mem_req_wdata_o),
      .pte_req_wstrb_o   (ptw_mem_req_wstrb_o),
      .pte_rsp_valid_i   (ptw_mem_rsp_valid_i),
      .pte_rsp_ready_o   (ptw_mem_rsp_ready_o),
      .pte_rsp_rdata_i   (ptw_mem_rsp_rdata_i),
      .pte_rsp_fault_i   (ptw_mem_rsp_fault_i),
      .o_busy            (o_ptw_busy_o),
      .o_walk_ctr        (o_ptw_walk_ctr_o),
      .o_bare_ctr        (o_ptw_bare_ctr_o),
      .o_leaf_ctr        (o_ptw_leaf_ctr_o),
      .o_fault_ctr       (o_ptw_fault_ctr_o),
      .o_ad_fault_ctr    (o_ptw_ad_fault_ctr_o),
      .o_cancel_ctr      (o_ptw_cancel_ctr_o),
      .o_last_fault_cause(),
      .o_last_fault_tval ()
  );

  logic        tlb0_unused_probe_hit, tlb0_unused_probe_perm_ok, tlb0_unused_probe_a_ok;
  logic [63:0] tlb0_unused_probe_pa;
  logic [1:0]  tlb0_unused_probe_pbmt;
  logic        tlb1_unused_probe_hit, tlb1_unused_probe_perm_ok, tlb1_unused_probe_a_ok;
  logic [63:0] tlb1_unused_probe_pa;
  logic [1:0]  tlb1_unused_probe_pbmt;

  mosaic_tlb u_tlb0 (
      .clk              (clk),
      .rst              (rst),
      .xl_req_valid_i   (tlb0_xl_valid_i),
      .xl_req_ready_o   (tlb0_xl_ready_o),
      .xl_va_i          (tlb0_xl_va_i),
      .xl_kind_i        (tlb0_xl_kind_i),
      .xl_perm_kind_i   (2'b11),
      .xl_priv_i        (tlb0_xl_priv_i),
      .xl_satp_mode_i   (tlb0_xl_mode_i),
      .xl_satp_ppn_i    (tlb0_xl_ppn_i),
      .xl_satp_asid_i   (tlb0_xl_asid_i),
      .xl_v_i           (1'b0),
      .xl_vsatp_mode_i  (4'd0),
      .xl_vsatp_ppn_i   (44'd0),
      .xl_hgatp_mode_i  (4'd0),
      .xl_hgatp_ppn_i   (44'd0),
      .xl_vs_sum_i      (1'b0),
      .xl_vs_mxr_i      (1'b0),
      .xl_sum_i         (tlb0_xl_sum_i),
      .xl_mxr_i         (tlb0_xl_mxr_i),
      .xl_pbmte_i       (1'b1),
      .xl_vs_pbmte_i    (1'b1),
      .xl_cancel_i      (tlb0_xl_cancel_i),
      .xl_rsp_valid_o   (tlb0_xl_rsp_valid_o),
      .xl_rsp_ready_i   (tlb0_xl_rsp_ready_i),
      .xl_pa_o          (tlb0_xl_pa_o),
      .xl_fault_o       (tlb0_xl_fault_o),
      .xl_cause_o       (tlb0_xl_cause_o),
      .xl_tval_o        (tlb0_xl_tval_o),
      .xl_perms_o       (tlb0_xl_perms_o),
      .xl_attr_o        (tlb0_xl_attr_o),
      .xl_pbmt_o        (tlb0_xl_pbmt_o),
      .xl_bare_o        (tlb0_xl_bare_o),
      .xl_guest_o       (),
      .xl_htval_o       (),
      .xl_htinst_o      (),
      .sfence_valid_i   (tlb0_sfence_valid_i),
      .sfence_va_i      (tlb0_sfence_va_i),
      .sfence_has_va_i  (tlb0_sfence_has_va_i),
      .sfence_asid_i    (tlb0_sfence_asid_i),
      .sfence_has_asid_i(tlb0_sfence_has_asid_i),
      .satp_write_i     (tlb0_satp_write_i),
      .pte_req_valid_o  (tlb0_mem_req_valid_o),
      .pte_req_ready_i  (tlb0_mem_req_ready_i),
      .pte_req_we_o     (tlb0_mem_req_we_o),
      .pte_req_addr_o   (tlb0_mem_req_addr_o),
      .pte_req_wdata_o  (tlb0_mem_req_wdata_o),
      .pte_req_wstrb_o  (tlb0_mem_req_wstrb_o),
      .pte_rsp_valid_i  (tlb0_mem_rsp_valid_i),
      .pte_rsp_ready_o  (tlb0_mem_rsp_ready_o),
      .pte_rsp_rdata_i  (tlb0_mem_rsp_rdata_i),
      .pte_rsp_fault_i  (tlb0_mem_rsp_fault_i),
      .o_busy           (),
      .o_hit            (o_tlb0_hit_o),
      .o_hit_pa         (),
      .o_hit_pbmt       (),
      .o_hit_ctr        (o_tlb0_hit_ctr_o),
      .o_miss_ctr       (o_tlb0_miss_ctr_o),
      .o_perm_fault_ctr (o_tlb0_perm_fault_ctr_o),
      .o_install_ctr    (o_tlb0_install_ctr_o),
      .o_evict_ctr      (o_tlb0_evict_ctr_o),
      .o_stale_ctr      (o_tlb0_stale_ctr_o),
      .o_sfence_ctr     (o_tlb0_sfence_ctr_o),
      .o_satp_flush_ctr (o_tlb0_satp_flush_ctr_o),
      .o_cancel_ctr     (o_tlb0_cancel_ctr_o),
      .o_gen            (o_tlb0_gen_o),
      .o_walk_ctr       (o_tlb0_walk_ctr_o),
      .o_leaf_ctr       (),
      .o_fault_ctr      (),
      .o_ad_fault_ctr   (o_tlb0_ad_fault_ctr_o),
      .o_walk_cancel_ctr(),
      .probe_valid_i    (1'b0),
      .probe_va_i       (64'd0),
      .probe_priv_i     (2'd0),
      .probe_satp_mode_i(4'd0),
      .probe_satp_asid_i(16'd0),
      .probe_sum_i      (1'b0),
      .probe_mxr_i      (1'b0),
      .probe_pbmte_i    (1'b0),
      .probe_hit_o      (tlb0_unused_probe_hit),
      .probe_pa_o       (tlb0_unused_probe_pa),
      .probe_perm_ok_o  (tlb0_unused_probe_perm_ok),
      .probe_a_ok_o     (tlb0_unused_probe_a_ok),
      .probe_pbmt_o     (tlb0_unused_probe_pbmt)
  );

  mosaic_tlb u_tlb1 (
      .clk              (clk),
      .rst              (rst),
      .xl_req_valid_i   (tlb1_xl_valid_i),
      .xl_req_ready_o   (tlb1_xl_ready_o),
      .xl_va_i          (tlb1_xl_va_i),
      .xl_kind_i        (tlb1_xl_kind_i),
      .xl_perm_kind_i   (2'b11),
      .xl_priv_i        (tlb1_xl_priv_i),
      .xl_satp_mode_i   (tlb1_xl_mode_i),
      .xl_satp_ppn_i    (tlb1_xl_ppn_i),
      .xl_satp_asid_i   (tlb1_xl_asid_i),
      .xl_v_i           (1'b0),
      .xl_vsatp_mode_i  (4'd0),
      .xl_vsatp_ppn_i   (44'd0),
      .xl_hgatp_mode_i  (4'd0),
      .xl_hgatp_ppn_i   (44'd0),
      .xl_vs_sum_i      (1'b0),
      .xl_vs_mxr_i      (1'b0),
      .xl_sum_i         (tlb1_xl_sum_i),
      .xl_mxr_i         (tlb1_xl_mxr_i),
      .xl_pbmte_i       (1'b1),
      .xl_vs_pbmte_i    (1'b1),
      .xl_cancel_i      (tlb1_xl_cancel_i),
      .xl_rsp_valid_o   (tlb1_xl_rsp_valid_o),
      .xl_rsp_ready_i   (tlb1_xl_rsp_ready_i),
      .xl_pa_o          (tlb1_xl_pa_o),
      .xl_fault_o       (tlb1_xl_fault_o),
      .xl_cause_o       (tlb1_xl_cause_o),
      .xl_tval_o        (tlb1_xl_tval_o),
      .xl_perms_o       (tlb1_xl_perms_o),
      .xl_attr_o        (tlb1_xl_attr_o),
      .xl_pbmt_o        (tlb1_xl_pbmt_o),
      .xl_bare_o        (tlb1_xl_bare_o),
      .xl_guest_o       (),
      .xl_htval_o       (),
      .xl_htinst_o      (),
      .sfence_valid_i   (tlb1_sfence_valid_i),
      .sfence_va_i      (tlb1_sfence_va_i),
      .sfence_has_va_i  (tlb1_sfence_has_va_i),
      .sfence_asid_i    (tlb1_sfence_asid_i),
      .sfence_has_asid_i(tlb1_sfence_has_asid_i),
      .satp_write_i     (tlb1_satp_write_i),
      .pte_req_valid_o  (tlb1_mem_req_valid_o),
      .pte_req_ready_i  (tlb1_mem_req_ready_i),
      .pte_req_we_o     (tlb1_mem_req_we_o),
      .pte_req_addr_o   (tlb1_mem_req_addr_o),
      .pte_req_wdata_o  (tlb1_mem_req_wdata_o),
      .pte_req_wstrb_o  (tlb1_mem_req_wstrb_o),
      .pte_rsp_valid_i  (tlb1_mem_rsp_valid_i),
      .pte_rsp_ready_o  (tlb1_mem_rsp_ready_o),
      .pte_rsp_rdata_i  (tlb1_mem_rsp_rdata_i),
      .pte_rsp_fault_i  (tlb1_mem_rsp_fault_i),
      .o_busy           (),
      .o_hit            (o_tlb1_hit_o),
      .o_hit_pa         (),
      .o_hit_pbmt       (),
      .o_hit_ctr        (o_tlb1_hit_ctr_o),
      .o_miss_ctr       (o_tlb1_miss_ctr_o),
      .o_perm_fault_ctr (o_tlb1_perm_fault_ctr_o),
      .o_install_ctr    (o_tlb1_install_ctr_o),
      .o_evict_ctr      (o_tlb1_evict_ctr_o),
      .o_stale_ctr      (o_tlb1_stale_ctr_o),
      .o_sfence_ctr     (o_tlb1_sfence_ctr_o),
      .o_satp_flush_ctr (o_tlb1_satp_flush_ctr_o),
      .o_cancel_ctr     (o_tlb1_cancel_ctr_o),
      .o_gen            (o_tlb1_gen_o),
      .o_walk_ctr       (o_tlb1_walk_ctr_o),
      .o_leaf_ctr       (),
      .o_fault_ctr      (),
      .o_ad_fault_ctr   (o_tlb1_ad_fault_ctr_o),
      .o_walk_cancel_ctr(),
      .probe_valid_i    (1'b0),
      .probe_va_i       (64'd0),
      .probe_priv_i     (2'd0),
      .probe_satp_mode_i(4'd0),
      .probe_satp_asid_i(16'd0),
      .probe_sum_i      (1'b0),
      .probe_mxr_i      (1'b0),
      .probe_pbmte_i    (1'b0),
      .probe_hit_o      (tlb1_unused_probe_hit),
      .probe_pa_o       (tlb1_unused_probe_pa),
      .probe_perm_ok_o  (tlb1_unused_probe_perm_ok),
      .probe_a_ok_o     (tlb1_unused_probe_a_ok),
      .probe_pbmt_o     (tlb1_unused_probe_pbmt)
  );

endmodule : mosaic_stage_g2_tb
/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on PINCONNECTEMPTY */

`resetall
`default_nettype wire
