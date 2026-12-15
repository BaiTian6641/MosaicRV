// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// verify/formal_w15_mmu_a0/w15_mmu_wrap_a0.sv -- Gate 1 SymbiYosys Formal
// Proof Harness directly instantiating `mcu_mmu_wrap.sv` (wrapping canonical
// `mosaic_tlb` + `mosaic_ptw2` + `mosaic_ptw` + 2x `mosaic_pmp`) and canonical
// `mosaic_tile_l0.sv`.
//
// Proves:
//   1. `mcu_mmu_wrap` Bare / M-mode 0-cycle combinational passthrough:
//      - `MMU_EN=0` instance: permanent 0-cycle bypass on I & D, zero PTW/uITLB.
//      - `MMU_EN=1, PMP_EN=1` instance: exact 0-cycle combinational equivalence
//        to `MMU_EN=0` whenever `satp.MODE == Bare` or effective priv == M.
//   2. `mcu_mmu_wrap` 1-entry micro-ITLB & 4-entry micro-DTLB flush safety:
//      - Zero stale uITLB / uDTLB hit on `SFENCE.VMA`, `satp_write_i`,
//        `pmp_csr_we_i`, `priv_change` (uITLB), `satp` PPN/mode change, or
//        exit from Sv39.
//      - Non-canonical Sv39 I/D-VA, wrong ASID (when G=0), D=0 store,
//        permission mismatch (U/S/SUM/MXR), PBMTE=0 with pbmt!=0, or AMO
//        NEVER hits uDTLB; faulting responses NEVER install.
//      - PTW read strictly gated by `stb_empty_i` (zero PTW read while STB busy).
//   3. Zero transient data & zero `Tile-L0` fill on `Sv39` / `Svade` / `PMP`
//      fault AND `Svpbmt NC/IO` (`pbmt != 0`) bypass through BOTH `mcu_mmu_wrap`
//      TLB response path AND 4-entry `uDTLB` fast path.
// ============================================================================

`default_nettype none

`include "mosaic_cfg_pkg.svh"
`include "mosaic_csr_pkg.svh"
`include "mosaic_pkg.sv"

module w15_mmu_wrap_a0 (
    input  logic        clk,
    input  logic        rst,

    // Architectural CSR & Privilege Context
    input  logic [1:0]  priv_i,
    input  logic [1:0]  d_priv_i,
    input  logic [3:0]  satp_mode_i,
    input  logic [43:0] satp_ppn_i,
    input  logic [15:0] satp_asid_i,
    input  logic        sum_i,
    input  logic        mxr_i,
    input  logic        pbmte_i,

    // Invalidation & PMP CSR Write Stimuli
    input  logic        sfence_valid_i,
    input  logic [63:0] sfence_va_i,
    input  logic        sfence_has_va_i,
    input  logic [15:0] sfence_asid_i,
    input  logic        sfence_has_asid_i,
    input  logic        satp_write_i,
    input  logic [11:0] pmp_csr_addr_i,
    input  logic        pmp_csr_we_i,
    input  logic [63:0] pmp_csr_wdata_i,
    input  logic        stb_empty_i,

    // I-Side Translation Stimuli
    input  logic [63:0] i_va_i,
    input  logic [3:0]  i_bytes_i,
    input  logic        i_req_valid_i,
    input  logic        i_cancel_i,
    input  logic        i_uitlb_hit_inc_i,

    // D-Side Translation Stimuli
    input  logic        d_req_valid_i,
    input  logic [63:0] d_va_i,
    input  logic [1:0]  d_kind_i,
    input  logic        d_is_amo_i,
    input  logic [3:0]  d_bytes_i,
    input  logic        d_cancel_i,

    // PTW Physical Read Bus Responses
    input  logic        ptw_rd_ready_i,
    input  logic        ptw_rd_rsp_valid_i,
    input  logic [63:0] ptw_rd_rsp_data_i,
    input  logic        ptw_rd_rsp_err_i,

    // Tile-L0 Stimuli (gated by mcu_mmu_wrap outputs)
    input  logic        l0_fill_try_i,
    input  logic        l0_req_try_i,
    input  logic [3:0]  l0_fill_smask_i,
    input  logic [511:0] l0_fill_data_i,
    input  logic [1:0]  l0_req_size_i
);

  localparam logic [1:0] PRIV_U    = 2'b00;
  localparam logic [1:0] PRIV_S    = 2'b01;
  localparam logic [1:0] PRIV_M    = 2'b11;
  localparam logic [3:0] MODE_BARE = 4'd0;
  localparam logic [3:0] MODE_SV39 = 4'd8;

  // =========================================================================
  // 1. Instance A: `mcu_mmu_wrap` with `MMU_EN=0, PMP_EN=0` (Bypass Reference)
  // =========================================================================
  logic        off_i_hit_o, off_i_bare_o, off_i_pmp_ok_o, off_i_rsp_valid_o, off_i_rsp_fault_o;
  logic [63:0] off_i_pa_o, off_i_rsp_pa_o, off_i_rsp_tval_o;
  logic [1:0]  off_i_pbmt_o, off_i_rsp_pbmt_o;
  logic [3:0]  off_i_rsp_cause_o;
  logic        off_d_bare_o, off_d_bypass_pmp_ok_o, off_d_rsp_valid_o, off_d_rsp_fault_o;
  logic        off_d_udtlb_hit_o, off_d_udtlb_pmp_ok_o;
  logic [63:0] off_d_bypass_pa_o, off_d_udtlb_pa_o, off_d_rsp_pa_o, off_d_rsp_tval_o;
  logic [1:0]  off_d_udtlb_pbmt_o, off_d_rsp_pbmt_o;
  logic [3:0]  off_d_rsp_cause_o;
  logic        off_ptw_rd_valid_o, off_obs_uitlb_valid_o, off_obs_tlb_busy_o;
  logic [3:0]  off_obs_udtlb_valid_o;
  logic [21:0] off_obs_udtlb_hit_meta_o;
  logic [63:0] off_ptw_rd_addr_o;

  mcu_mmu_wrap #(
      .MMU_EN   (1'b0),
      .PMP_EN   (1'b0),
      .TLB_SETS (8),
      .TLB_WAYS (2)
  ) u_wrap_off (
      .clk_i                (clk),
      .rst_i                (rst),
      .priv_i               (priv_i),
      .d_priv_i             (d_priv_i),
      .satp_mode_i          (satp_mode_i),
      .satp_ppn_i           (satp_ppn_i),
      .satp_asid_i          (satp_asid_i),
      .sum_i                (sum_i),
      .mxr_i                (mxr_i),
      .pbmte_i              (pbmte_i),
      .sfence_valid_i       (sfence_valid_i),
      .sfence_va_i          (sfence_va_i),
      .sfence_has_va_i      (sfence_has_va_i),
      .sfence_asid_i        (sfence_asid_i),
      .sfence_has_asid_i    (sfence_has_asid_i),
      .satp_write_i         (satp_write_i),
      .pmp_csr_addr_i       (pmp_csr_addr_i),
      .pmp_csr_we_i         (pmp_csr_we_i),
      .pmp_csr_wdata_i      (pmp_csr_wdata_i),
      .pmp_csr_rdata_o      (),
      .pmp_any_locked_o     (),
      .stb_empty_i          (stb_empty_i),
      .i_va_i               (i_va_i),
      .i_bytes_i            (i_bytes_i),
      .i_req_valid_i        (i_req_valid_i),
      .i_cancel_i           (i_cancel_i),
      .i_uitlb_hit_inc_i    (i_uitlb_hit_inc_i),
      .i_hit_o              (off_i_hit_o),
      .i_pa_o               (off_i_pa_o),
      .i_pbmt_o             (off_i_pbmt_o),
      .i_bare_o             (off_i_bare_o),
      .i_pmp_ok_o           (off_i_pmp_ok_o),
      .i_pmp_uni_o          (),
      .i_rsp_valid_o        (off_i_rsp_valid_o),
      .i_rsp_pa_o           (off_i_rsp_pa_o),
      .i_rsp_pbmt_o         (off_i_rsp_pbmt_o),
      .i_rsp_fault_o        (off_i_rsp_fault_o),
      .i_rsp_cause_o        (off_i_rsp_cause_o),
      .i_rsp_tval_o         (off_i_rsp_tval_o),
      .d_req_valid_i        (d_req_valid_i),
      .d_va_i               (d_va_i),
      .d_kind_i             (d_kind_i),
      .d_is_amo_i           (d_is_amo_i),
      .d_bytes_i            (d_bytes_i),
      .d_cancel_i           (d_cancel_i),
      .d_udtlb_hit_inc_i    (1'b0),
      .d_udtlb_fault_inc_i  (1'b0),
      .d_bare_o             (off_d_bare_o),
      .d_bypass_pa_o        (off_d_bypass_pa_o),
      .d_bypass_pmp_ok_o    (off_d_bypass_pmp_ok_o),
      .d_udtlb_hit_o        (off_d_udtlb_hit_o),
      .d_udtlb_pa_o         (off_d_udtlb_pa_o),
      .d_udtlb_pbmt_o       (off_d_udtlb_pbmt_o),
      .d_udtlb_pmp_ok_o     (off_d_udtlb_pmp_ok_o),
      .d_rsp_valid_o        (off_d_rsp_valid_o),
      .d_rsp_pa_o           (off_d_rsp_pa_o),
      .d_rsp_pbmt_o         (off_d_rsp_pbmt_o),
      .d_rsp_fault_o        (off_d_rsp_fault_o),
      .d_rsp_cause_o        (off_d_rsp_cause_o),
      .d_rsp_tval_o         (off_d_rsp_tval_o),
      .ptw_rd_valid_o       (off_ptw_rd_valid_o),
      .ptw_rd_ready_i       (ptw_rd_ready_i),
      .ptw_rd_addr_o        (off_ptw_rd_addr_o),
      .ptw_rd_rsp_valid_i   (ptw_rd_rsp_valid_i),
      .ptw_rd_rsp_data_i    (ptw_rd_rsp_data_i),
      .ptw_rd_rsp_err_i     (ptw_rd_rsp_err_i),
      .pmp_bare_fault_inc_i (1'b0),
      .mmu_pmu_hits_o       (),
      .mmu_pmu_misses_o     (),
      .mmu_pmu_walks_o      (),
      .mmu_pmu_faults_o     (),
      .obs_uitlb_valid_o    (off_obs_uitlb_valid_o),
      .obs_uitlb_vpn_o      (),
      .obs_uitlb_ppn_o      (),
      .obs_uitlb_pbmt_o     (),
      .obs_udtlb_valid_o    (off_obs_udtlb_valid_o),
      .obs_udtlb_hit_meta_o (off_obs_udtlb_hit_meta_o),
      .obs_tlb_busy_o       (off_obs_tlb_busy_o),
      .obs_tlb_gen_o        ()
  );

  // =========================================================================
  // 2. Instance B: `mcu_mmu_wrap` with `MMU_EN=1, PMP_EN=1` (Full W1.5 v5.5)
  // =========================================================================
  logic        on_i_hit_o, on_i_bare_o, on_i_pmp_ok_o, on_i_rsp_valid_o, on_i_rsp_fault_o;
  logic [63:0] on_i_pa_o, on_i_rsp_pa_o, on_i_rsp_tval_o;
  logic [1:0]  on_i_pbmt_o, on_i_rsp_pbmt_o;
  logic [3:0]  on_i_rsp_cause_o;
  logic        on_d_bare_o, on_d_bypass_pmp_ok_o, on_d_rsp_valid_o, on_d_rsp_fault_o;
  logic        on_d_udtlb_hit_o, on_d_udtlb_pmp_ok_o;
  logic [63:0] on_d_bypass_pa_o, on_d_udtlb_pa_o, on_d_rsp_pa_o, on_d_rsp_tval_o;
  logic [1:0]  on_d_udtlb_pbmt_o, on_d_rsp_pbmt_o;
  logic [3:0]  on_d_rsp_cause_o;
  logic        on_ptw_rd_valid_o;
  logic [63:0] on_ptw_rd_addr_o;
  logic        on_obs_uitlb_valid_o, on_obs_tlb_busy_o;
  logic [26:0] on_obs_uitlb_vpn_o;
  logic [43:0] on_obs_uitlb_ppn_o;
  logic [1:0]  on_obs_uitlb_pbmt_o;
  logic [3:0]  on_obs_udtlb_valid_o;
  logic [21:0] on_obs_udtlb_hit_meta_o;
  logic [15:0] on_obs_tlb_gen_o;

  mcu_mmu_wrap #(
      .MMU_EN   (1'b1),
      .PMP_EN   (1'b1),
      .TLB_SETS (8),
      .TLB_WAYS (2)
  ) u_wrap_on (
      .clk_i                (clk),
      .rst_i                (rst),
      .priv_i               (priv_i),
      .d_priv_i             (d_priv_i),
      .satp_mode_i          (satp_mode_i),
      .satp_ppn_i           (satp_ppn_i),
      .satp_asid_i          (satp_asid_i),
      .sum_i                (sum_i),
      .mxr_i                (mxr_i),
      .pbmte_i              (pbmte_i),
      .sfence_valid_i       (sfence_valid_i),
      .sfence_va_i          (sfence_va_i),
      .sfence_has_va_i      (sfence_has_va_i),
      .sfence_asid_i        (sfence_asid_i),
      .sfence_has_asid_i    (sfence_has_asid_i),
      .satp_write_i         (satp_write_i),
      .pmp_csr_addr_i       (pmp_csr_addr_i),
      .pmp_csr_we_i         (pmp_csr_we_i),
      .pmp_csr_wdata_i      (pmp_csr_wdata_i),
      .pmp_csr_rdata_o      (),
      .pmp_any_locked_o     (),
      .stb_empty_i          (stb_empty_i),
      .i_va_i               (i_va_i),
      .i_bytes_i            (i_bytes_i),
      .i_req_valid_i        (i_req_valid_i),
      .i_cancel_i           (i_cancel_i),
      .i_uitlb_hit_inc_i    (i_uitlb_hit_inc_i),
      .i_hit_o              (on_i_hit_o),
      .i_pa_o               (on_i_pa_o),
      .i_pbmt_o             (on_i_pbmt_o),
      .i_bare_o             (on_i_bare_o),
      .i_pmp_ok_o           (on_i_pmp_ok_o),
      .i_pmp_uni_o          (),
      .i_rsp_valid_o        (on_i_rsp_valid_o),
      .i_rsp_pa_o           (on_i_rsp_pa_o),
      .i_rsp_pbmt_o         (on_i_rsp_pbmt_o),
      .i_rsp_fault_o        (on_i_rsp_fault_o),
      .i_rsp_cause_o        (on_i_rsp_cause_o),
      .i_rsp_tval_o         (on_i_rsp_tval_o),
      .d_req_valid_i        (d_req_valid_i),
      .d_va_i               (d_va_i),
      .d_kind_i             (d_kind_i),
      .d_is_amo_i           (d_is_amo_i),
      .d_bytes_i            (d_bytes_i),
      .d_cancel_i           (d_cancel_i),
      .d_udtlb_hit_inc_i    (on_d_udtlb_hit_o && on_d_udtlb_pmp_ok_o),
      .d_udtlb_fault_inc_i  (on_d_udtlb_hit_o && !on_d_udtlb_pmp_ok_o),
      .d_bare_o             (on_d_bare_o),
      .d_bypass_pa_o        (on_d_bypass_pa_o),
      .d_bypass_pmp_ok_o    (on_d_bypass_pmp_ok_o),
      .d_udtlb_hit_o        (on_d_udtlb_hit_o),
      .d_udtlb_pa_o         (on_d_udtlb_pa_o),
      .d_udtlb_pbmt_o       (on_d_udtlb_pbmt_o),
      .d_udtlb_pmp_ok_o     (on_d_udtlb_pmp_ok_o),
      .d_rsp_valid_o        (on_d_rsp_valid_o),
      .d_rsp_pa_o           (on_d_rsp_pa_o),
      .d_rsp_pbmt_o         (on_d_rsp_pbmt_o),
      .d_rsp_fault_o        (on_d_rsp_fault_o),
      .d_rsp_cause_o        (on_d_rsp_cause_o),
      .d_rsp_tval_o         (on_d_rsp_tval_o),
      .ptw_rd_valid_o       (on_ptw_rd_valid_o),
      .ptw_rd_ready_i       (ptw_rd_ready_i),
      .ptw_rd_addr_o        (on_ptw_rd_addr_o),
      .ptw_rd_rsp_valid_i   (ptw_rd_rsp_valid_i),
      .ptw_rd_rsp_data_i    (ptw_rd_rsp_data_i),
      .ptw_rd_rsp_err_i     (ptw_rd_rsp_err_i),
      .pmp_bare_fault_inc_i (1'b0),
      .mmu_pmu_hits_o       (),
      .mmu_pmu_misses_o     (),
      .mmu_pmu_walks_o      (),
      .mmu_pmu_faults_o     (),
      .obs_uitlb_valid_o    (on_obs_uitlb_valid_o),
      .obs_uitlb_vpn_o      (on_obs_uitlb_vpn_o),
      .obs_uitlb_ppn_o      (on_obs_uitlb_ppn_o),
      .obs_uitlb_pbmt_o     (on_obs_uitlb_pbmt_o),
      .obs_udtlb_valid_o    (on_obs_udtlb_valid_o),
      .obs_udtlb_hit_meta_o (on_obs_udtlb_hit_meta_o),
      .obs_tlb_busy_o       (on_obs_tlb_busy_o),
      .obs_tlb_gen_o        (on_obs_tlb_gen_o)
  );

  // =========================================================================
  // 3. Canonical `mosaic_tile_l0` Gated by `mcu_mmu_wrap` D-Side Outputs
  //    (Models exact LSU gating: allow Tile-L0 fill/lookup ONLY on non-fault,
  //     PMP-allowed, PBMT==PMA (0) access on EITHER TLB rsp OR 4-entry uDTLB!)
  // =========================================================================
  wire        d_udtlb_ok_c   = !on_d_bare_o && on_d_udtlb_hit_o && on_d_udtlb_pmp_ok_o && (on_d_udtlb_pbmt_o == 2'b00);
  wire        d_sv39_rsp_ok_c = on_d_rsp_valid_o && !on_d_rsp_fault_o && (on_d_rsp_pbmt_o == 2'b00);
  wire        d_sv39_ok_c    = d_sv39_rsp_ok_c || d_udtlb_ok_c;
  wire        d_bare_ok_c    = on_d_bare_o && d_req_valid_i && !d_cancel_i && on_d_bypass_pmp_ok_o;
  wire        d_l0_allow_c   = on_d_bare_o ? d_bare_ok_c : d_sv39_ok_c;
  wire [63:0] d_l0_pa_c      = on_d_bare_o    ? on_d_bypass_pa_o
                             : d_udtlb_ok_c   ? on_d_udtlb_pa_o
                                              : on_d_rsp_pa_o;

  wire        l0_fill_valid_c = l0_fill_try_i && d_l0_allow_c;
  wire        l0_req_valid_c  = l0_req_try_i  && d_l0_allow_c;

  logic        l0_req_hit_o;
  logic        l0_req_fallback_o;
  logic [63:0] l0_req_data_o;
  logic        l0_fill_installed_o;
  logic        l0_fill_rejected_o;
  logic [31:0] l0_fill_ctr_o;

  mosaic_tile_l0 #(
      .SETS      (4),
      .WAYS      (2),
      .BANKED_EN (1'b0)
  ) u_l0 (
      .clk_i                (clk),
      .rst_i                (rst),
      .page_mode_i          (1'b0),
      .st_upd_en_i          (1'b0),
      .req_valid_i          (l0_req_valid_c),
      .req_pa_i             (d_l0_pa_c),
      .req_size_i           (l0_req_size_i),
      .req_line_inst_gen_i  (16'd1),
      .req_line_ver_i       (16'd1),
      .req_perm_gen_i       (16'd1),
      .req_asid_i           (satp_asid_i),
      .req_owner_gen_i      (16'd1),
      .req_hart_id_i        (2'd0),
      .req_priv_i           (d_priv_i),
      .req_virt_i           (1'b0),
      .req_vmid_i           (14'd0),
      .req_pin_i            (1'b0),
      .req_hit_o            (l0_req_hit_o),
      .req_fallback_o       (l0_req_fallback_o),
      .req_data_o           (l0_req_data_o),
      .req_rdata_q_o        (),
      .req_hit_way_o        (),
      .req2_hit_o           (),
      .req2_fallback_o      (),
      .req2_data_o          (),
      .req2_rdata_q_o       (),
      .req2_hit_way_o       (),
      .fill_valid_i         (l0_fill_valid_c),
      .fill_clean_ok_i      (d_l0_allow_c),
      .fill_conf_i          (2'd3),
      .fill_pa_i            (d_l0_pa_c),
      .fill_sector_mask_i   (l0_fill_smask_i),
      .fill_data_i          (l0_fill_data_i),
      .fill_line_inst_gen_i (16'd1),
      .fill_line_ver_i      (16'd1),
      .fill_perm_gen_i      (16'd1),
      .fill_asid_i          (satp_asid_i),
      .fill_owner_gen_i     (16'd1),
      .fill_hart_id_i       (2'd0),
      .fill_priv_i          (d_priv_i),
      .fill_virt_i          (1'b0),
      .fill_vmid_i          (14'd0),
      .fill_spec_i          (1'b0),
      .fill_installed_o     (l0_fill_installed_o),
      .fill_rejected_o      (l0_fill_rejected_o),
      .evict_valid_o        (),
      .evict_pa_line_o      (),
      .evict_inst_gen_o     (),
      .evict_ppn_o          (),
      .evict_refused_o      (),
      .fill2_installed_o    (),
      .fill2_rejected_o     (),
      .inv_store_i          (1'b0),
      .inv_store_pa_i       (64'd0),
      .inv_amo_i            (1'b0),
      .inv_amo_pa_i         (64'd0),
      .inv_snoop_i          (1'b0),
      .inv_snoop_pa_i       (64'd0),
      .inv_cmo_i            (1'b0),
      .inv_cmo_pa_i         (64'd0),
      .inv_context_i        (satp_write_i),
      .inv_context_by_asid_i(sfence_valid_i && sfence_has_asid_i),
      .inv_context_asid_i   (sfence_asid_i),
      .inv_all_i            (sfence_valid_i && !sfence_has_asid_i),
      .dbg_set_i            (4'd0),
      .dbg_way_i            (1'b0),
      .dbg_valid_o          (),
      .dbg_pa_line_o        (),
      .dbg_sector_valid_o   (),
      .dbg_line_inst_gen_o  (),
      .dbg_line_ver_o       (),
      .dbg_data_w0_o        (),
      .dbg_spec_o           (),
      .dbg_scrub_pend_o     (),
      .hit_ctr_o            (),
      .miss_ctr_o           (),
      .fill_ctr_o           (l0_fill_ctr_o),
      .fill_refused_ctr_o   (),
      .inv_ctr_o            (),
      .race_refuse_ctr_o    (),
      .scrub_ctr_o          (),
      .evict_refused_ctr_o  ()
  );

  // Gated Tile-L0 data return (models LSU zero-transient-data boundary)
  wire        l0_data_ret_valid_c = l0_req_valid_c && l0_req_hit_o;
  wire [63:0] l0_data_ret_data_c  = l0_data_ret_valid_c ? l0_req_data_o : 64'd0;

  // =========================================================================
  // 4. Formal Reset, Architectural Assumptions & Tracking Registers
  // =========================================================================
  logic f_past_valid_q;
  logic f_past2_valid_q;
  logic [1:0] f_priv_prev_q;
  logic [3:0] f_satp_mode_prev_q;
  logic [43:0] f_satp_ppn_prev_q;
  logic [15:0] f_satp_asid_prev_q;

  initial begin
    f_past_valid_q     = 1'b0;
    f_past2_valid_q    = 1'b0;
    f_priv_prev_q      = PRIV_M;
    f_satp_mode_prev_q = MODE_BARE;
    f_satp_ppn_prev_q  = 44'd0;
    f_satp_asid_prev_q = 16'd0;
  end

  always_ff @(posedge clk) begin
    f_past_valid_q  <= 1'b1;
    f_past2_valid_q <= f_past_valid_q;
    if (rst) begin
      f_priv_prev_q      <= PRIV_M;
      f_satp_mode_prev_q <= MODE_BARE;
      f_satp_ppn_prev_q  <= 44'd0;
      f_satp_asid_prev_q <= 16'd0;
    end else begin
      f_priv_prev_q      <= priv_i;
      f_satp_mode_prev_q <= satp_mode_i;
      f_satp_ppn_prev_q  <= satp_ppn_i;
      f_satp_asid_prev_q <= satp_asid_i;
    end
  end

  // Architectural interface assumptions (RISC-V Sv39 / M,S,U / legal CSR & access sizes)
  always_comb begin
    if (!f_past_valid_q) begin
      assume (rst == 1'b1);
    end else begin
      assume (rst == 1'b0);
    end
    assume (priv_i   != 2'b10); // No H-mode in W1.5 v5.5
    assume (d_priv_i != 2'b10);
    assume ((satp_mode_i == MODE_BARE) || (satp_mode_i == MODE_SV39));
    assume ((d_kind_i == 2'd0) || (d_kind_i == 2'd1)); // LOAD or STORE
    assume ((i_bytes_i == 4'd2) || (i_bytes_i == 4'd4));
    assume ((d_bytes_i == 4'd1) || (d_bytes_i == 4'd2) || (d_bytes_i == 4'd4) || (d_bytes_i == 4'd8));
    assume (l0_fill_smask_i != 4'd0);
  end

  // =========================================================================
  // 5. Formal Properties (ALL Inductive-Safe for `prove_wrap` + `bmc_wrap`!)
  // =========================================================================
  wire i_va_noncanon_c = (i_va_i[63:39] != {25{i_va_i[38]}});
  wire d_va_noncanon_c = (d_va_i[63:39] != {25{d_va_i[38]}});
  wire i_is_bare_c     = (satp_mode_i == MODE_BARE) || (priv_i == PRIV_M);
  wire d_is_bare_c     = (satp_mode_i == MODE_BARE) || (d_priv_i == PRIV_M);
  wire [15:0] udtlb_hit_asid_c  = on_obs_udtlb_hit_meta_o[21:6];
  wire        udtlb_hit_g_c     = on_obs_udtlb_hit_meta_o[5];
  wire        udtlb_hit_d_c     = on_obs_udtlb_hit_meta_o[4];
  wire [3:0]  udtlb_hit_perms_c = on_obs_udtlb_hit_meta_o[3:0];

  always_comb begin
    // -----------------------------------------------------------------------
    // Property 1A: `MMU_EN=0` 0-Cycle Combinational Passthrough (Always!)
    // -----------------------------------------------------------------------
    assert (off_i_bare_o == 1'b1);
    assert (off_i_hit_o == 1'b1);
    assert (off_i_pa_o == i_va_i);
    assert (off_i_pbmt_o == 2'b00);
    assert (off_i_pmp_ok_o == 1'b1);
    assert (off_i_rsp_valid_o == 1'b0);
    assert (off_i_rsp_fault_o == 1'b0);

    assert (off_d_bare_o == 1'b1);
    assert (off_d_bypass_pa_o == d_va_i);
    assert (off_d_bypass_pmp_ok_o == 1'b1);
    assert (off_d_udtlb_hit_o == 1'b0);
    assert (off_d_udtlb_pa_o == 64'd0);
    assert (off_d_udtlb_pbmt_o == 2'b00);
    assert (off_d_udtlb_pmp_ok_o == 1'b1);
    assert (off_d_rsp_valid_o == 1'b0);
    assert (off_d_rsp_fault_o == 1'b0);

    assert (off_ptw_rd_valid_o == 1'b0);
    assert (off_obs_uitlb_valid_o == 1'b0);
    assert (off_obs_udtlb_valid_o == 4'd0);
    assert (off_obs_udtlb_hit_meta_o == 22'd0);
    assert (off_obs_tlb_busy_o == 1'b0);

    // -----------------------------------------------------------------------
    // Property 1B: `MMU_EN=1` Bare / M-Mode 0-Cycle Combinational Equivalence
    // -----------------------------------------------------------------------
    assert (on_i_bare_o == i_is_bare_c);
    assert (on_d_bare_o == d_is_bare_c);

    if (i_is_bare_c) begin
      assert (on_i_hit_o == off_i_hit_o);
      assert (on_i_pa_o == off_i_pa_o);
      assert (on_i_pbmt_o == off_i_pbmt_o);
    end

    if (d_is_bare_c) begin
      assert (on_d_bypass_pa_o == off_d_bypass_pa_o);
      assert (on_d_udtlb_hit_o == 1'b0);
      assert (on_d_udtlb_pa_o == 64'd0);
      assert (on_d_udtlb_pbmt_o == 2'b00);
    end

    // -----------------------------------------------------------------------
    // Property 2A: Combinational uITLB + 4-Entry uDTLB Safety & PTW STB-Drain
    // -----------------------------------------------------------------------
    // Non-canonical Sv39 I-VA MUST NEVER hit the 1-entry uITLB!
    if (!i_is_bare_c && i_va_noncanon_c) begin
      assert (!on_i_hit_o);
    end
    // Non-canonical Sv39 D-VA or AMO MUST NEVER hit the 4-entry uDTLB!
    if (d_va_noncanon_c || d_is_amo_i) begin
      assert (!on_d_udtlb_hit_o);
    end
    // Concurrent SFENCE.VMA, satp_write_i, pmp_csr_we_i, or non-Sv39 MUST suppress hits!
    if (sfence_valid_i || satp_write_i || pmp_csr_we_i || (satp_mode_i != MODE_SV39)) begin
      assert (!on_d_udtlb_hit_o);
      if (!i_is_bare_c) begin
        assert (!on_i_hit_o);
      end
    end
    // Any uDTLB hit MUST strictly satisfy Sv39 ASID/G, D-bit, leaf_perm_ok, PBMTE, and 4 KiB PA offset!
    if (on_d_udtlb_hit_o) begin
      assert (!d_is_bare_c);
      assert (!d_va_noncanon_c);
      assert (!d_is_amo_i);
      assert ((udtlb_hit_asid_c == satp_asid_i) || udtlb_hit_g_c);
      assert ((d_kind_i != 2'd1) || udtlb_hit_d_c);
      assert (mosaic_pkg::leaf_perm_ok(udtlb_hit_perms_c, d_kind_i, d_kind_i, d_priv_i, sum_i, mxr_i));
      assert (udtlb_hit_perms_c[3:1] != 3'b010);
      assert (pbmte_i || (on_d_udtlb_pbmt_o == 2'b00));
      assert (on_d_udtlb_pa_o[11:0] == d_va_i[11:0]);
      assert (on_d_udtlb_pa_o[63:56] == 8'd0);
      // uDTLB hit & live TLB D-side rsp are mutually exclusive (shared u_pmp_d arbitration!)
      assert (!on_d_rsp_valid_o);
    end
    // PTW physical read MUST NEVER issue while Posted STB is non-empty!
    if (!stb_empty_i) begin
      assert (!on_ptw_rd_valid_o);
    end

    // -----------------------------------------------------------------------
    // Property 3A: Zero Transient Data & Zero Tile-L0 Fill on Sv39/Svade/PMP
    //              Fault and on Svpbmt NC/IO (`pbmt != 0`) Bypass!
    // -----------------------------------------------------------------------
    if (on_d_rsp_valid_o && on_d_rsp_fault_o) begin
      assert (on_d_rsp_pa_o == 64'd0);
      assert (on_d_rsp_pbmt_o == 2'b00);
      if (!on_d_bare_o) begin
        assert (!l0_fill_valid_c);
        assert (!l0_req_valid_c);
        assert (!l0_fill_installed_o);
        assert (!l0_data_ret_valid_c);
        assert (l0_data_ret_data_c == 64'd0);
      end
    end

    if (on_i_rsp_valid_o && on_i_rsp_fault_o) begin
      assert (on_i_rsp_pa_o == 64'd0);
      assert (on_i_rsp_pbmt_o == 2'b00);
    end

    // Bare/M-mode PMP deny MUST block Tile-L0 fill & return zero data!
    if (on_d_bare_o && !on_d_bypass_pmp_ok_o) begin
      assert (!l0_fill_valid_c);
      assert (!l0_req_valid_c);
      assert (!l0_fill_installed_o);
      assert (!l0_data_ret_valid_c);
      assert (l0_data_ret_data_c == 64'd0);
    end

    // Svpbmt NC (1) / IO (2) MUST bypass Tile-L0 completely (BOTH TLB rsp AND uDTLB fast path)!
    if (!on_d_bare_o && on_d_rsp_valid_o && !on_d_rsp_fault_o && (on_d_rsp_pbmt_o != 2'b00)) begin
      assert (!l0_fill_valid_c);
      assert (!l0_req_valid_c);
      assert (!l0_fill_installed_o);
      assert (!l0_data_ret_valid_c);
      assert (l0_data_ret_data_c == 64'd0);
    end
    if (!on_d_bare_o && on_d_udtlb_hit_o && (!on_d_udtlb_pmp_ok_o || (on_d_udtlb_pbmt_o != 2'b00))) begin
      assert (!l0_fill_valid_c);
      assert (!l0_req_valid_c);
      assert (!l0_fill_installed_o);
      assert (!l0_data_ret_valid_c);
      assert (l0_data_ret_data_c == 64'd0);
    end

    // Any Tile-L0 fill installation MUST be strictly authorized (never fault, never NC/IO, never PMP-denied)
    if (l0_fill_installed_o) begin
      assert (d_l0_allow_c);
      if (on_d_bare_o) begin
        assert (on_d_bypass_pmp_ok_o);
      end else begin
        assert ((on_d_rsp_valid_o && !on_d_rsp_fault_o && (on_d_rsp_pbmt_o == 2'b00)) ||
                (on_d_udtlb_hit_o && on_d_udtlb_pmp_ok_o && (on_d_udtlb_pbmt_o == 2'b00)));
      end
    end
  end

  // Sequential properties (1-step & 2-step safe for k-induction!)
  always_ff @(posedge clk) begin
    if (f_past_valid_q && !rst && !$past(rst)) begin
      // ---------------------------------------------------------------------
      // Property 2B: 1-Entry Micro-ITLB Flush Safety on ALL 4 Invalidation
      //              Triggers (SFENCE.VMA, satp_write_i, priv_change, pmp_csr_we)
      //              plus satp field change & non-Sv39 mode!
      // ---------------------------------------------------------------------
      if ($past(sfence_valid_i) ||
          $past(satp_write_i)   ||
          $past(pmp_csr_we_i)   ||
          ($past(satp_mode_i) != MODE_SV39)) begin
        assert (on_obs_uitlb_valid_o == 1'b0);
        assert (on_obs_udtlb_valid_o == 4'd0);
        assert (on_d_udtlb_hit_o == 1'b0);
        if (!on_i_bare_o) begin
          assert (on_i_hit_o == 1'b0);
        end
      end

      // Privilege or SATP context change (compares prev cycle input vs wrapper's tracked prev)
      if (f_past2_valid_q &&
          (($past(priv_i)      != $past(f_priv_prev_q))      ||
           ($past(satp_mode_i) != $past(f_satp_mode_prev_q)) ||
           ($past(satp_ppn_i)  != $past(f_satp_ppn_prev_q))  ||
           ($past(satp_asid_i) != $past(f_satp_asid_prev_q)))) begin
        assert (on_obs_uitlb_valid_o == 1'b0);
        if (!on_i_bare_o) begin
          assert (on_i_hit_o == 1'b0);
        end
      end

      // SATP mode or PPN change flushes all 4 uDTLB entries!
      if (f_past2_valid_q &&
          (($past(satp_mode_i) != $past(f_satp_mode_prev_q)) ||
           ($past(satp_ppn_i)  != $past(f_satp_ppn_prev_q)))) begin
        assert (on_obs_udtlb_valid_o == 4'd0);
        assert (on_d_udtlb_hit_o == 1'b0);
      end

      // Faulting I/D-side translation response MUST NEVER install into uITLB / uDTLB!
      if ($past(on_i_rsp_valid_o && on_i_rsp_fault_o) && !$past(on_obs_uitlb_valid_o)) begin
        assert (on_obs_uitlb_valid_o == 1'b0);
      end
      if ($past(on_d_rsp_valid_o && on_d_rsp_fault_o) && ($past(on_obs_udtlb_valid_o) == 4'd0)) begin
        assert (on_obs_udtlb_valid_o == 4'd0);
      end

      // Tile-L0 fill counter MUST NOT advance on faulted or NC/IO cycle!
      if ($past(!d_l0_allow_c)) begin
        assert (l0_fill_ctr_o == $past(l0_fill_ctr_o));
      end

`ifndef FORMAL_PROVE
      // Architectural cause codes (bounded BMC check from reset)
      if (on_d_rsp_valid_o && on_d_rsp_fault_o) begin
        assert ((on_d_rsp_cause_o == 4'd5)  || // Load access fault (PMP)
                (on_d_rsp_cause_o == 4'd7)  || // Store/AMO access fault (PMP)
                (on_d_rsp_cause_o == 4'd13) || // Load page fault (Sv39/Svade)
                (on_d_rsp_cause_o == 4'd15));  // Store/AMO page fault (Sv39/Svade)
      end
      if (on_i_rsp_valid_o && on_i_rsp_fault_o) begin
        assert ((on_i_rsp_cause_o == 4'd1) ||  // Insn access fault (PMP)
                (on_i_rsp_cause_o == 4'd12));  // Insn page fault (Sv39/Svade)
      end
`endif

`ifdef FORMAL_COVER
      // Reachability covers proving every property is genuinely exercised
      // C1: Bare/M-mode 0-cycle passthrough parity
      cover (on_i_bare_o && on_d_bare_o && (on_i_pa_o == i_va_i) && (on_d_bypass_pa_o == d_va_i) && (i_va_i != 64'd0));
      // C2: Sv39 I-side walk installs uITLB -> subsequent 0-cycle uITLB hit
      cover (!on_i_bare_o && on_obs_uitlb_valid_o && on_i_hit_o);
      // C3: uITLB flushed by SFENCE.VMA
      cover ($past(on_obs_uitlb_valid_o) && $past(sfence_valid_i) && !on_obs_uitlb_valid_o);
      // C4: uITLB flushed by satp_write_i
      cover ($past(on_obs_uitlb_valid_o) && $past(satp_write_i) && !on_obs_uitlb_valid_o);
      // C5: uITLB flushed by priv_change
      cover (f_past2_valid_q && $past(on_obs_uitlb_valid_o) && ($past(priv_i) != $past(f_priv_prev_q)) && !on_obs_uitlb_valid_o);
      // C6: uITLB flushed by pmp_csr_we_i
      cover ($past(on_obs_uitlb_valid_o) && $past(pmp_csr_we_i) && !on_obs_uitlb_valid_o);
      // C7: Sv39 D-side translation (PBMT=PMA) installs into Tile-L0
      cover (!on_d_bare_o && on_d_rsp_valid_o && !on_d_rsp_fault_o && (on_d_rsp_pbmt_o == 2'b00) && l0_fill_installed_o);
      // C8: Sv39 D-side Svpbmt NC/IO bypasses Tile-L0
      cover (!on_d_bare_o && on_d_rsp_valid_o && !on_d_rsp_fault_o && (on_d_rsp_pbmt_o != 2'b00) && l0_fill_try_i && !l0_fill_installed_o);
      // C9: Sv39/Svade D-side page fault (cause 13 or 15) blocks Tile-L0
      cover (!on_d_bare_o && on_d_rsp_valid_o && on_d_rsp_fault_o && ((on_d_rsp_cause_o == 4'd13) || (on_d_rsp_cause_o == 4'd15)) && l0_fill_try_i);
      // C10: PMP D-side access fault after Sv39 translation (cause 5 or 7) blocks Tile-L0
      cover (!on_d_bare_o && on_d_rsp_valid_o && on_d_rsp_fault_o && ((on_d_rsp_cause_o == 4'd5) || (on_d_rsp_cause_o == 4'd7)) && l0_fill_try_i);
      // C11: PTW read deferred by !stb_empty_i then issued when stb_empty_i == 1
      cover ($past(!stb_empty_i && !on_ptw_rd_valid_o) && stb_empty_i && on_ptw_rd_valid_o);
      // C12: Sv39 D-side walk installs uDTLB -> 0-cycle uDTLB hit installs into Tile-L0
      cover (!on_d_bare_o && (on_obs_udtlb_valid_o != 4'd0) && on_d_udtlb_hit_o && on_d_udtlb_pmp_ok_o && (on_d_udtlb_pbmt_o == 2'b00) && l0_fill_installed_o);
      // C13: uDTLB hit with live PMP deny blocks Tile-L0 fill
      cover (!on_d_bare_o && on_d_udtlb_hit_o && !on_d_udtlb_pmp_ok_o && l0_fill_try_i && !l0_fill_installed_o);
      // C14: uDTLB hit with Svpbmt NC/IO bypasses Tile-L0 fill
      cover (!on_d_bare_o && on_d_udtlb_hit_o && on_d_udtlb_pmp_ok_o && (on_d_udtlb_pbmt_o != 2'b00) && l0_fill_try_i && !l0_fill_installed_o);
      // C15: uDTLB flushed by SFENCE.VMA
      cover (($past(on_obs_udtlb_valid_o) != 4'd0) && $past(sfence_valid_i) && (on_obs_udtlb_valid_o == 4'd0));
      // C16: uDTLB flushed by satp_write_i
      cover (($past(on_obs_udtlb_valid_o) != 4'd0) && $past(satp_write_i) && (on_obs_udtlb_valid_o == 4'd0));
      // C17: uDTLB flushed by pmp_csr_we_i
      cover (($past(on_obs_udtlb_valid_o) != 4'd0) && $past(pmp_csr_we_i) && (on_obs_udtlb_valid_o == 4'd0));
`endif
    end
  end

endmodule : w15_mmu_wrap_a0

`default_nettype wire
