// ============================================================================
// Simulation wrapper for CASE=mmu.rva23_extensions (work package I-093, the
// RVA23S64 mandatory MMU additions: Svade, Svpbmt, Svinval, Svnapot).
//
// This wrapper exists so the four extensions can be driven *without* the core:
// it instantiates the page-table walker (`mosaic_ptw`) and the translation
// cache (`mosaic_tlb`) directly, exactly as `sim/tb/unit_sv/mosaic_core_tb.sv` does for
// I-045/I-046, and exposes their ports flat so the C++ driver owns their PTE
// memory. That matters for two reasons:
//
//   * the walker and the cache are where the PTE semantics live, so the directed
//     evidence for Svade/Svpbmt/Svnapot is the walker's own interface and the
//     PTE memory it can read back;
//   * it keeps CASE=mmu.rva23_extensions independent of the core, which is
//     large, shared and being edited concurrently. Its RTL list in the registry
//     is the two modules and `mosaic_pkg` -- nothing else.
//
// It adds no timing of its own: the only logic is the port plumbing.
// ============================================================================

`default_nettype none
`resetall

/* verilator lint_off PINCONNECTEMPTY */
module mosaic_mmu_tb (
    input  logic         clk,
    input  logic         rst,

    // ------------------------------------------------- standalone walker (I-045)
    input  logic         ptw_xl_valid_i,
    output logic         ptw_xl_ready_o,
    input  logic [63:0]  ptw_xl_va_i,
    input  logic [1:0]   ptw_xl_kind_i,
    input  logic [1:0]   ptw_xl_priv_i,
    input  logic [3:0]   ptw_xl_mode_i,
    input  logic [43:0]  ptw_xl_ppn_i,
    input  logic         ptw_xl_sum_i,
    input  logic         ptw_xl_mxr_i,
    input  logic         ptw_xl_pbmte_i,
    input  logic         ptw_xl_cancel_i,
    input  logic         ptw_xl_rsp_ready_i,
    output logic         ptw_xl_rsp_valid_o,
    output logic [63:0]  ptw_xl_pa_o,
    output logic         ptw_xl_fault_o,
    output logic [3:0]   ptw_xl_cause_o,
    output logic [63:0]  ptw_xl_tval_o,
    output logic [3:0]   ptw_xl_perms_o,
    output logic [2:0]   ptw_xl_attr_o,
    output logic [1:0]   ptw_xl_pbmt_o,
    output logic         ptw_xl_bare_o,
    output logic         ptw_mem_req_valid_o,
    input  logic         ptw_mem_req_ready_i,
    output logic         ptw_mem_req_we_o,
    output logic [63:0]  ptw_mem_req_addr_o,
    output logic [63:0]  ptw_mem_req_wdata_o,
    output logic [7:0]   ptw_mem_req_wstrb_o,
    input  logic         ptw_mem_rsp_valid_i,
    output logic         ptw_mem_rsp_ready_o,
    input  logic [63:0]  ptw_mem_rsp_rdata_i,
    input  logic         ptw_mem_rsp_fault_i,
    output logic         o_ptw_busy_o,
    output logic [31:0]  o_ptw_walk_ctr_o,
    output logic [31:0]  o_ptw_leaf_ctr_o,
    output logic [31:0]  o_ptw_fault_ctr_o,
    output logic [31:0]  o_ptw_ad_fault_ctr_o,
    output logic [31:0]  o_ptw_cancel_ctr_o,
    output logic [31:0]  o_ptw_bare_ctr_o,

    // -------------------------------------------------- standalone cache (I-046)
    input  logic         tlb_xl_valid_i,
    output logic         tlb_xl_ready_o,
    input  logic [63:0]  tlb_xl_va_i,
    input  logic [1:0]   tlb_xl_kind_i,
    // The permission kind when it differs from the cause kind (HLVX: load class,
    // execute permission). 2'b11 means "the same as kind".
    input  logic [1:0]   tlb_xl_perm_kind_i,
    input  logic [1:0]   tlb_xl_priv_i,
    input  logic [3:0]   tlb_xl_mode_i,
    input  logic [43:0]  tlb_xl_ppn_i,
    input  logic [15:0]  tlb_xl_asid_i,
    // Two-stage context (hypervisor extension). The existing
    // CASE=mmu.rva23_extensions driver holds these at zero, which is V=0 with
    // both stages Bare and behaves exactly as before this module had them.
    input  logic         tlb_xl_v_i,
    input  logic [3:0]   tlb_xl_vsatp_mode_i,
    input  logic [43:0]  tlb_xl_vsatp_ppn_i,
    input  logic [3:0]   tlb_xl_hgatp_mode_i,
    input  logic [43:0]  tlb_xl_hgatp_ppn_i,
    input  logic         tlb_xl_vs_sum_i,
    input  logic         tlb_xl_vs_mxr_i,
    input  logic         tlb_xl_sum_i,
    input  logic         tlb_xl_mxr_i,
    input  logic         tlb_xl_pbmte_i,
    input  logic         tlb_xl_vs_pbmte_i,
    input  logic         tlb_xl_cancel_i,
    input  logic         tlb_xl_rsp_ready_i,
    output logic         tlb_xl_rsp_valid_o,
    output logic [63:0]  tlb_xl_pa_o,
    output logic         tlb_xl_fault_o,
    output logic [3:0]   tlb_xl_cause_o,
    output logic [63:0]  tlb_xl_tval_o,
    output logic [3:0]   tlb_xl_perms_o,
    output logic [2:0]   tlb_xl_attr_o,
    output logic [1:0]   tlb_xl_pbmt_o,
    output logic         tlb_xl_bare_o,
    output logic         tlb_xl_guest_o,
    output logic [63:0]  tlb_xl_htval_o,
    output logic [63:0]  tlb_xl_htinst_o,
    input  logic         tlb_sfence_valid_i,
    input  logic [63:0]  tlb_sfence_va_i,
    input  logic         tlb_sfence_has_va_i,
    input  logic [15:0]  tlb_sfence_asid_i,
    input  logic         tlb_sfence_has_asid_i,
    input  logic         tlb_satp_write_i,
    output logic         tlb_mem_req_valid_o,
    input  logic         tlb_mem_req_ready_i,
    output logic         tlb_mem_req_we_o,
    output logic [63:0]  tlb_mem_req_addr_o,
    output logic [63:0]  tlb_mem_req_wdata_o,
    output logic [7:0]   tlb_mem_req_wstrb_o,
    input  logic         tlb_mem_rsp_valid_i,
    output logic         tlb_mem_rsp_ready_o,
    input  logic [63:0]  tlb_mem_rsp_rdata_i,
    input  logic         tlb_mem_rsp_fault_i,
    output logic         o_tlb_hit_o,
    output logic [63:0]  o_tlb_hit_pa_o,
    output logic [1:0]   o_tlb_hit_pbmt_o,
    output logic [31:0]  o_tlb_hit_ctr_o,
    output logic [31:0]  o_tlb_miss_ctr_o,
    output logic [31:0]  o_tlb_perm_fault_ctr_o,
    output logic [31:0]  o_tlb_install_ctr_o,
    output logic [31:0]  o_tlb_evict_ctr_o,
    output logic [31:0]  o_tlb_stale_ctr_o,
    output logic [31:0]  o_tlb_sfence_ctr_o,
    output logic [31:0]  o_tlb_satp_flush_ctr_o,
    output logic [31:0]  o_tlb_cancel_ctr_o,
    output logic [15:0]  o_tlb_gen_o,
    output logic [31:0]  o_tlb_walk_ctr_o,
    output logic [31:0]  o_tlb_ad_fault_ctr_o,
    output logic [31:0]  o_tlb_walk_cancel_ctr_o
);

  // --------------------------------------------------------------------------
  // The standalone page-table walker (I-045). Its PTE port is driven directly by
  // the case's physical-memory model, which builds the page tables and reads
  // them back to prove the Svade walker wrote nothing.
  // --------------------------------------------------------------------------
  mosaic_ptw u_ptw (
      .clk             (clk),
      .rst             (rst),
      .xl_req_valid_i  (ptw_xl_valid_i),
      .xl_req_ready_o  (ptw_xl_ready_o),
      .xl_va_i         (ptw_xl_va_i),
      .xl_kind_i       (ptw_xl_kind_i),
      .xl_priv_i       (ptw_xl_priv_i),
      .xl_satp_mode_i  (ptw_xl_mode_i),
      .xl_satp_ppn_i   (ptw_xl_ppn_i),
      .xl_sum_i        (ptw_xl_sum_i),
      .xl_mxr_i        (ptw_xl_mxr_i),
      .xl_pbmte_i      (ptw_xl_pbmte_i),
      .xl_cancel_i     (ptw_xl_cancel_i),
      .xl_rsp_valid_o  (ptw_xl_rsp_valid_o),
      .xl_rsp_ready_i  (ptw_xl_rsp_ready_i),
      .xl_pa_o         (ptw_xl_pa_o),
      .xl_fault_o      (ptw_xl_fault_o),
      .xl_cause_o      (ptw_xl_cause_o),
      .xl_tval_o       (ptw_xl_tval_o),
      .xl_perms_o      (ptw_xl_perms_o),
      .xl_attr_o       (ptw_xl_attr_o),
      .xl_pbmt_o       (ptw_xl_pbmt_o),
      .xl_bare_o       (ptw_xl_bare_o),
      .pte_req_valid_o (ptw_mem_req_valid_o),
      .pte_req_ready_i (ptw_mem_req_ready_i),
      .pte_req_we_o    (ptw_mem_req_we_o),
      .pte_req_addr_o  (ptw_mem_req_addr_o),
      .pte_req_wdata_o (ptw_mem_req_wdata_o),
      .pte_req_wstrb_o (ptw_mem_req_wstrb_o),
      .pte_rsp_valid_i (ptw_mem_rsp_valid_i),
      .pte_rsp_ready_o (ptw_mem_rsp_ready_o),
      .pte_rsp_rdata_i (ptw_mem_rsp_rdata_i),
      .pte_rsp_fault_i (ptw_mem_rsp_fault_i),
      .o_busy          (o_ptw_busy_o),
      .o_walk_ctr      (o_ptw_walk_ctr_o),
      .o_bare_ctr      (o_ptw_bare_ctr_o),
      .o_leaf_ctr      (o_ptw_leaf_ctr_o),
      .o_fault_ctr     (o_ptw_fault_ctr_o),
      .o_ad_fault_ctr  (o_ptw_ad_fault_ctr_o),
      .o_cancel_ctr    (o_ptw_cancel_ctr_o),
      .o_last_fault_cause (),
      .o_last_fault_tval  ()
  );

  // --------------------------------------------------------------------------
  // The standalone translation cache (I-046). It wraps its own walker; the case
  // owns the PTE port, so a hit is proved by the absence of a PTE read. Svpbmt
  // and Svnapot travel through it: the PBMT is cached and returned with the hit,
  // and a NAPOT translation is installed per 4 KiB chunk.
  // --------------------------------------------------------------------------
  logic        tlb_unused_probe_hit, tlb_unused_probe_perm_ok, tlb_unused_probe_a_ok;
  logic [63:0] tlb_unused_probe_pa;
  logic [1:0]  tlb_unused_probe_pbmt;
  mosaic_tlb u_tlb (
      .clk             (clk),
      .rst             (rst),
      .xl_req_valid_i  (tlb_xl_valid_i),
      .xl_req_ready_o  (tlb_xl_ready_o),
      .xl_va_i         (tlb_xl_va_i),
      .xl_kind_i       (tlb_xl_kind_i),
      .xl_perm_kind_i  (tlb_xl_perm_kind_i),
      .xl_priv_i       (tlb_xl_priv_i),
      .xl_satp_mode_i  (tlb_xl_mode_i),
      .xl_satp_ppn_i   (tlb_xl_ppn_i),
      .xl_satp_asid_i  (tlb_xl_asid_i),
      .xl_v_i          (tlb_xl_v_i),
      .xl_vsatp_mode_i (tlb_xl_vsatp_mode_i),
      .xl_vsatp_ppn_i  (tlb_xl_vsatp_ppn_i),
      .xl_hgatp_mode_i (tlb_xl_hgatp_mode_i),
      .xl_hgatp_ppn_i  (tlb_xl_hgatp_ppn_i),
      .xl_vs_sum_i     (tlb_xl_vs_sum_i),
      .xl_vs_mxr_i     (tlb_xl_vs_mxr_i),
      .xl_sum_i        (tlb_xl_sum_i),
      .xl_mxr_i        (tlb_xl_mxr_i),
      .xl_pbmte_i      (tlb_xl_pbmte_i),
      .xl_vs_pbmte_i   (tlb_xl_vs_pbmte_i),
      .xl_cancel_i     (tlb_xl_cancel_i),
      .xl_rsp_valid_o  (tlb_xl_rsp_valid_o),
      .xl_rsp_ready_i  (tlb_xl_rsp_ready_i),
      .xl_pa_o         (tlb_xl_pa_o),
      .xl_fault_o      (tlb_xl_fault_o),
      .xl_cause_o      (tlb_xl_cause_o),
      .xl_tval_o       (tlb_xl_tval_o),
      .xl_perms_o      (tlb_xl_perms_o),
      .xl_attr_o       (tlb_xl_attr_o),
      .xl_pbmt_o       (tlb_xl_pbmt_o),
      .xl_bare_o       (tlb_xl_bare_o),
      .xl_guest_o      (tlb_xl_guest_o),
      .xl_htval_o      (tlb_xl_htval_o),
      .xl_htinst_o     (tlb_xl_htinst_o),
      .sfence_valid_i  (tlb_sfence_valid_i),
      .sfence_va_i     (tlb_sfence_va_i),
      .sfence_has_va_i (tlb_sfence_has_va_i),
      .sfence_asid_i   (tlb_sfence_asid_i),
      .sfence_has_asid_i(tlb_sfence_has_asid_i),
      .satp_write_i    (tlb_satp_write_i),
      .pte_req_valid_o (tlb_mem_req_valid_o),
      .pte_req_ready_i (tlb_mem_req_ready_i),
      .pte_req_we_o    (tlb_mem_req_we_o),
      .pte_req_addr_o  (tlb_mem_req_addr_o),
      .pte_req_wdata_o (tlb_mem_req_wdata_o),
      .pte_req_wstrb_o (tlb_mem_req_wstrb_o),
      .pte_rsp_valid_i (tlb_mem_rsp_valid_i),
      .pte_rsp_ready_o (tlb_mem_rsp_ready_o),
      .pte_rsp_rdata_i (tlb_mem_rsp_rdata_i),
      .pte_rsp_fault_i (tlb_mem_rsp_fault_i),
      .o_busy          (),
      .o_hit           (o_tlb_hit_o),
      .o_hit_pa        (o_tlb_hit_pa_o),
      .o_hit_pbmt      (o_tlb_hit_pbmt_o),
      .o_hit_ctr       (o_tlb_hit_ctr_o),
      .o_miss_ctr      (o_tlb_miss_ctr_o),
      .o_perm_fault_ctr(o_tlb_perm_fault_ctr_o),
      .o_install_ctr   (o_tlb_install_ctr_o),
      .o_evict_ctr     (o_tlb_evict_ctr_o),
      .o_stale_ctr     (o_tlb_stale_ctr_o),
      .o_sfence_ctr    (o_tlb_sfence_ctr_o),
      .o_satp_flush_ctr(o_tlb_satp_flush_ctr_o),
      .o_cancel_ctr    (o_tlb_cancel_ctr_o),
      .o_gen           (o_tlb_gen_o),
      .o_walk_ctr      (o_tlb_walk_ctr_o),
      .o_leaf_ctr      (),
      .o_fault_ctr     (),
      .o_ad_fault_ctr  (o_tlb_ad_fault_ctr_o),
      .o_walk_cancel_ctr(o_tlb_walk_cancel_ctr_o),
      .probe_valid_i   (1'b0),
      .probe_va_i      (64'd0),
      .probe_priv_i    (2'd0),
      .probe_satp_mode_i(4'd0),
      .probe_satp_asid_i(16'd0),
      .probe_sum_i     (1'b0),
      .probe_mxr_i     (1'b0),
      .probe_pbmte_i   (1'b0),
      .probe_hit_o     (tlb_unused_probe_hit),
      .probe_pa_o      (tlb_unused_probe_pa),
      .probe_perm_ok_o (tlb_unused_probe_perm_ok),
      .probe_a_ok_o    (tlb_unused_probe_a_ok),
      .probe_pbmt_o    (tlb_unused_probe_pbmt)
  );

endmodule
/* verilator lint_on PINCONNECTEMPTY */

`default_nettype wire
