// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_core_mmu_pmp_subsys -- Hierarchical MMU v3.1 / Legacy Dual-TLB, PTW2 & Shared 16-Entry PMP Engine
//
// Pure structural modularization (zero behavioral, cycle, or timing changes).
// ============================================================================

`default_nettype none

`include "mosaic_core_internal_pkg.sv"
`ifndef VERILATOR
`ifndef MOSAIC_ICG_SV_
`include "mosaic_icg.sv"
`endif
`ifndef MOSAIC_WCB_SV_
`include "mosaic_wcb.sv"
`default_nettype none
`endif
`endif

module mosaic_core_mmu_pmp_subsys
  import mosaic_core_internal_pkg::*;
#(
    parameter bit                    VEC_ENABLE = 1'b0,
    parameter bit                    ENABLE_PG16K = 1'b0,
    parameter bit                    ENABLE_W22_CSRS = 1'b0,
    parameter int unsigned           CORE_NUM_THREADS = 1,
    parameter bit                    USE_ICS55_HARD_SRAM = 1'b0,
    parameter int unsigned           CORE_TLB_SETS = 1,
    parameter int unsigned           CORE_TLB_WAYS = 1,
    parameter bit                    HIER_MMU_V31_EN = 1'b0,
    parameter int unsigned           FE_PREFUS_W = 1,
    parameter bit                    CORE_WCB_ACT_EN = 1'b0
) (
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                              cache_en_i,
    input  logic [1:0]                        cas_q_prep_q,
    input  logic [1:0]                        cfi_mem_op_q,
    input  logic [63:0]                       cfi_mem_pa_q,
    input  logic                              cfi_ord_store_ss_fault_c,
    input  logic                              cfi_pmp_need_c,
    input  logic                              clk,
    input  logic [11:0]                       csr_addr,
    input  logic [63:0]                       csr_henvcfg,
    input  logic [63:0]                       csr_hgatp,
    input  logic [63:0]                       csr_hgatp_prev_q,
    input  logic [63:0]                       csr_hptw_cfg,
    input  logic [1:0]                        csr_hptw_guest_fmt,
    input  logic [63:0]                       csr_hptw_la_pwc,
    input  logic [63:0]                       csr_hptw_ttbr1,
    input  logic [63:0]                       csr_menvcfg,
    input  logic [63:0]                       csr_mseccfg,
    input  logic                              csr_pmp_or_sec_we_c,
    input  logic [63:0]                       csr_pmp_wdata,
    input  logic                              csr_pmp_we,
    input  logic [1:0]                        csr_priv,
    input  logic [63:0]                       csr_satp,
    input  logic [63:0]                       csr_senvcfg,
    input  logic                              csr_v,
    input  logic                              csr_v_xl,
    input  logic [63:0]                       csr_vsatp,
    input  logic [63:0]                       csr_vsatp_prev_q,
    input  logic [63:0]                       csr_vsstatus,
    input  logic                              cvm_active_c,
    input  logic                              cvm_itlb_cancel_c,
    input  logic [63:0]                       cvm_itlb_req_va_c,
    input  logic                              cvm_itlb_req_valid_c,
    input  logic [63:0]                       cvm_pmp_addr_c,
    input  logic [3:0]                        cvm_pmp_bytes_c,
    input  logic                              cvm_pmp_need_c,
    input  logic                              cvm_smc_replay_pend_w,
    input  logic                              data_v_xl,
    input  mosaic_uop_pkg::mem_req_t          dc_cpu_req,
    input  logic                              dc_cpu_req_ready,
    input  logic                              dc_cpu_req_valid,
    input  logic                              dcache_flush,
    input  logic                              dcache_flush_complete_c,
    input  logic                              desc_is_store [0:CORE_RET_N-1],
    input  logic                              fe_cross_pg_q,
    input  logic                              fe_fast_fetch_en_i,
    input  logic                              fe_lbuf_pmp_any_en_c,
    input  logic                              fe_p_cur_hit_c,
    input  logic [7:0]                        fe_p_cur_wmask_c,
    input  logic                              fe_p_lo_rvc_c,
    input  logic [5:0]                        fe_p_off0_c,
    input  logic [2:0]                        fe_p_w0_c,
    input  logic [FE_PREFUS_W-1:0]            fe_pkt_pmp_c,
    input  logic                              fe_pkt_push_fire_c,
    input  logic [3:0]                        fe_pmp_f1_bytes_c,
    input  logic                              fe_q_xl_fault_seen_c,
    input  logic [CORE_XLEN-1:0]              fetch_pc_q,
    input  logic                              fetch_pmp_deny_c,
    input  logic                              fetch_xl_cancel_c,
    input  logic                              fetch_xl_match_c,
    input  logic [63:0]                       fetch_xl_pa_c,
    input  logic [3:0]                        fetch_xl_pmp_q,
    input  logic [1:0]                        fetch_xl_state_q,
    input  logic [63:0]                       fetch_xl_va_c,
    input  logic                              fetch_xl_want_c,
    input  logic                              fus_defuse_st_arm_c,
    input  logic                              fus_defuse_store_q,
    input  logic                              g_pg16k_eff_c,
    input  logic [1:0]                        h_cbo_cf_verdict,
    input  logic [1:0]                        h_cbo_inval_verdict,
    input  logic [1:0]                        h_cbo_zero_verdict,
    input  logic                              h_exec_mem [0:CORE_ROB_N-1],
    input  logic                              h_guest_mem [0:CORE_ROB_N-1],
    input  logic [1:0]                        h_guest_pmm,
    input  logic [1:0]                        h_guest_priv,
    input  logic                              h_guest_vs_active,
    input  logic                              h_pbmte_s,
    input  logic                              h_pbmte_vs,
    input  logic [1:0]                        h_vm_verdict,
    input  logic                              hs_pg16k_eff_c,
    input  logic                              iptw_cas_abort_rsp_q,
    input  logic                              iptw_is_cas_c,
    input  logic                              iptw_mem_fault,
    input  logic [63:0]                       iptw_mem_rdata,
    input  logic                              iptw_mem_req_ready,
    input  logic                              iptw_mem_rsp_valid,
    input  logic                              itlb_xl_req_valid,
    input  logic                              itlb_xl_rsp_ready,
    input  logic                              lq_bypass_c,
    input  logic                              lq_exec_q,
    input  logic [63:0]                       lq_hold_pa_hi_q,
    input  logic [3:0]                        lq_hold_pmp_q,
    input  mosaic_uop_pkg::lsu_req_t          lq_hold_q,
    input  logic [63:0]                       lq_hold_tval_q,
    input  logic [1:0]                        lq_priv_q,
    input  mosaic_uop_pkg::lsu_req_t          lq_req,
    input  logic                              lq_req_valid,
    input  logic [2:0]                        lq_stg_state_q,
    input  mosaic_uop_pkg::lsu_req_t          lq_tx_req,
    input  logic                              lq_udtlb_hit_c,
    input  logic                              lq_v_q,
    input  logic [3:0]                        lq_vs_mode_q,
    input  logic [63:0]                       lsu_req_addr_c,
    input  logic [2:0]                        mem_owner_q,
    input  logic [CORE_XLEN-1:0]              o_csr_mstatus,
    input  logic [3:0]                        pg16k_cfg_c,
    input  logic [3:0]                        pg16k_cfg_prev_q,
    input  logic                              pg16k_eff_c,
    input  logic                              pg16k_pmp_eff_c,
    input  logic                              pg16k_split_en_c,
    input  logic [63:0]                       pmp_f2_req_addr_c,
    input  logic [3:0]                        pmp_f2_req_bytes_c,
    input  logic                              pmp_smepmp_active_c,
    input  logic                              ptw_busy_q,
    input  logic                              ptw_cas_abort_rsp_q,
    input  logic [1:0]                        ptw_cas_lock_q,
    input  logic                              ptw_is_cas_c,
    input  logic                              ptw_mem_fault,
    input  logic [63:0]                       ptw_mem_rdata,
    input  logic                              ptw_mem_req_ready,
    input  logic                              ptw_mem_rsp_valid,
    input  logic [1:0]                        ptw_owner_q,
    input  logic                              ptw_sel_lq_c,
    input  logic                              ptw_sel_st_c,
    input  logic                              ptw_xl_cancel,
    input  logic [3:0]                        ptw_xl_hg_mode,
    input  logic [43:0]                       ptw_xl_hg_ppn,
    input  logic [1:0]                        ptw_xl_kind,
    input  logic [3:0]                        ptw_xl_mode,
    input  logic                              ptw_xl_mxr,
    input  logic                              ptw_xl_pbmte_c,
    input  logic [1:0]                        ptw_xl_perm_kind_c,
    input  logic [43:0]                       ptw_xl_ppn,
    input  logic [1:0]                        ptw_xl_priv,
    input  logic                              ptw_xl_req_valid,
    input  logic                              ptw_xl_rsp_ready,
    input  logic                              ptw_xl_ss_op_c,
    input  logic                              ptw_xl_sum,
    input  logic                              ptw_xl_v,
    input  logic [63:0]                       ptw_xl_va,
    input  logic [3:0]                        ptw_xl_vs_mode,
    input  logic                              ptw_xl_vs_mxr,
    input  logic                              ptw_xl_vs_pbmte_c,
    input  logic [43:0]                       ptw_xl_vs_ppn,
    input  logic                              ptw_xl_vs_sum,
    input  logic                              redirect_valid,
    input  logic                              ret_req [0:CORE_RET_N-1],
    input  logic [CORE_IDX_W-1:0]             rob_head_index [0:CORE_RET_N-1],
    input  logic                              rob_head_ready [0:CORE_RET_N-1],
    input  logic                              rob_head_valid [0:CORE_RET_N-1],
    input  logic                              rst,
    input  logic [3:0]                        ser_hold_pmp_q,
    input  mosaic_uop_pkg::lsu_req_t          ser_hold_q,
    input  logic                              ser_hold_valid_q,
    input  logic                              ser_out_pa_hi_v_c,
    input  mosaic_uop_pkg::lsu_req_t          ser_req,
    input  logic                              ser_req_valid,
    input  logic                              sq_drain_sel_c,
    input  logic                              sq_drain_valid,
    input  logic                              sq_inflight,
    input  logic [CORE_XLEN-1:0]              sq_pay0_addr,
    input  logic                              sq_pay0_ready,
    input  logic [CORE_SIZE_W-1:0]            sq_pay0_size,
    input  logic                              st_chk_en_c,
    input  logic [1:0]                        st_chk_lane_c,
    input  logic [63:0]                       st_chk_va1_c,
    input  logic [CORE_SQ_CNT_W-1:0]          st_fifo_cnt_q,
    input  logic                              st_hit_cur_c,
    input  logic                              st_lane0_active_c,
    input  logic                              st_lane0_blocks_c,
    input  logic [63:0]                       st_pa_cur_c,
    input  logic [3:0]                        st_pmp_bytes_cur_c,
    input  logic                              st_r0_fault_q,
    input  logic                              st_r0_match_hi_c,
    input  logic                              st_r0_match_lo_c,
    input  logic [3:0]                        st_r0_pmp_q,
    input  logic                              st_udtlb_hit_c,
    input  logic                              st_want_cur_c,
    input  logic                              st_xl_fault_cur_c,
    input  logic                              st_xpg_match_c,
    input  logic                              store0_xl_fault_c,
    input  logic                              store0_xl_fault_now,
    input  logic                              sys_sfence_has_asid_q,
    input  logic                              sys_sfence_has_va_q,
    input  logic [CORE_XLEN-1:0]              sys_src2_q,
    input  logic                              tlb_hfence_gvma_valid,
    input  logic                              tlb_hfence_vvma_valid,
    input  logic                              tlb_satp_write,
    input  logic [15:0]                       tlb_sfence_asid,
    input  logic [63:0]                       tlb_sfence_va,
    input  logic                              tlb_sfence_valid,
    input  logic                              trap_decision,
    input  logic [63:0]                       uc_l0_pa_c,
    input  logic [63:0]                       uc_pmp_probe_pa_c,
    input  logic [63:0]                       uc_tlb_probe_va,
    input  logic                              uc_tlb_probe_valid,
    input  logic [3:0]                        udtlb_ld0_pmp_c,
    input  logic [3:0]                        udtlb_st0_pmp_c,
    input  logic                              v31_smt_itlb_owner_w,
    input  logic                              vec_dc_inflight_q,
    input  logic                              vec_launch_unit,
    input  logic                              vec_lsu_busy,
    input  logic [63:0]                       vec_lsu_mreq_va,
    input  logic                              vec_lsu_mreq_valid,
    input  logic [6:0]                        vec_mem_req_elem,
    input  logic [3:0]                        vec_mem_req_field,
    input  logic                              vec_mem_req_ready,
    input  logic                              vec_mem_req_we,
    input  logic [7:0]                        vec_mem_req_wmask,
    input  logic                              vec_rst_stop,
    input  logic                              vec_xl_req_accepted_c,
    input  logic                              vs_pg16k_eff_c,
    input  logic                              want_imem_req,
    input  logic                              wcb_busy_c,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic                              cas_hi_pmp_wait_c,
    output logic                              cfi_pmp_allow_c,
    output logic [63:0]                       csr_pmp_rdata,
    output logic                              dtlb_busy,
    output logic [3:0]                        dtlb_eff_pmp_c,
    output logic [1:0]                        eff_priv_c,
    output logic                              ep_pmp_deny_c,
    output logic                              ep_pmp_wait_c,
    output logic                              fetch_pmp_page_uni_c,
    output logic                              fetch_pmp_wait_c,
    output logic                              fetch_xlate_active_c,
    output logic                              h_context_paged_c,
    output logic                              h_load_c,
    output logic                              h_store_c,
    output logic [63:0]                       iptw_mem_addr,
    output logic                              iptw_mem_req_valid,
    output logic                              iptw_mem_rsp_ready,
    output logic [63:0]                       iptw_mem_wdata,
    output logic                              iptw_mem_we,
    output logic [7:0]                        iptw_mem_wstrb,
    output logic                              iptw_pmp_fault_rsp_q,
    output logic                              itlb_busy,
    output logic [3:0]                        itlb_eff_pmp_c,
    output logic                              itlb_hit_c,
    output logic [63:0]                       itlb_hit_pa,
    output logic [1:0]                        itlb_hit_pbmt,
    output logic [2:0]                        itlb_unused_attr,
    output logic [63:0]                       itlb_unused_tval,
    output logic [3:0]                        itlb_xl_cause,
    output logic                              itlb_xl_fault,
    output logic                              itlb_xl_guest,
    output logic [63:0]                       itlb_xl_htinst,
    output logic [63:0]                       itlb_xl_htval,
    output logic [63:0]                       itlb_xl_pa,
    output logic [1:0]                        itlb_xl_pbmt,
    output logic                              itlb_xl_req_ready,
    output logic                              itlb_xl_rsp_valid,
    output logic [3:0]                        l0_eff_tlb_pmp_c,
    output logic [63:0]                       mmu_d0_rsp_tval_c,
    output logic                              mmu_v31_d1_comb_pmp_allow,
    output logic                              mmu_v31_d1_comb_pmp_known,
    output logic                              mmu_v31_inv_busy,
    output logic [31:0]                       o_itlb_hit_ctr,
    output logic [31:0]                       o_itlb_install_ctr,
    output logic [31:0]                       o_itlb_sfence_ctr,
    output logic [mosaic_cfg_pkg::MOSAIC_PMP_ENTRY_ADDR_W-1:0] o_pmp_addr,
    output logic [mosaic_cfg_pkg::MOSAIC_PMP_ENTRY_CFG_W-1:0] o_pmp_cfg,
    output logic [15:0]                       o_tlb_gen,
    output logic [31:0]                       o_tlb_hit_ctr,
    output logic [31:0]                       o_tlb_install_ctr,
    output logic [31:0]                       o_tlb_miss_ctr,
    output logic [31:0]                       o_tlb_satp_flush_ctr,
    output logic [31:0]                       o_tlb_sfence_ctr,
    output logic [31:0]                       o_tlb_stale_ctr,
    output logic [31:0]                       o_tlb_walk_ctr,
    output logic                              pmp_data_locked,
    output logic                              pmp_data_matched,
    output logic [31:0]                       pmp_deny_ctr,
    output logic                              pmp_f2_allow,
    output logic                              pmp_f2_lane_allow_c,
    output logic                              pmp_fetch_allow,
    output logic [31:0]                       pmp_fetch_deny_ctr,
    output logic                              pmp_fetch_locked,
    output logic                              pmp_fetch_matched,
    output logic                              pmp_gnt_cfi_c,
    output logic                              pmp_gnt_cvm_c,
    output logic                              pmp_gnt_lq_hi_c,
    output logic [31:0]                       pmp_locked_ctr,
    output logic [31:0]                       pmp_query_ctr,
    output logic                              pmp_shared_allow_w,
    output logic                              pmp_shared_base_uni_w,
    output logic                              pmp_table_active_c,
    output logic                              ptw_dc_flushing_q,
    output logic [63:0]                       ptw_mem_addr,
    output logic                              ptw_mem_req_valid,
    output logic                              ptw_mem_rsp_ready,
    output logic [63:0]                       ptw_mem_wdata,
    output logic                              ptw_mem_we,
    output logic [7:0]                        ptw_mem_wstrb,
    output logic                              ptw_pmp_fault_rsp_q,
    output logic                              ptw_raw_dmem_want_c,
    output logic                              ptw_st_draining_c,
    output logic [3:0]                        ptw_xl_cause,
    output logic                              ptw_xl_fault,
    output logic                              ptw_xl_guest,
    output logic [63:0]                       ptw_xl_htinst,
    output logic [63:0]                       ptw_xl_htval,
    output logic [63:0]                       ptw_xl_pa,
    output logic [1:0]                        ptw_xl_pbmt,
    output logic                              ptw_xl_pte_ss,
    output logic                              ptw_xl_req_ready,
    output logic                              ptw_xl_rsp_valid,
    output logic                              st0_pmp_wait_c,
    output logic                              st_chk_pmp_deny_c,
    output logic                              st_chk_pmp_need_c,
    output logic                              store0_pmp_deny_c,
    output logic [1:0]                        store_env_verdict_c,
    output logic [CORE_XLEN-1:0]              store_pmp_trap_addr_c,
    output logic                              store_pmp_trap_now,
    output logic [2:0]                        tlb_unused_attr,
    output logic                              tlb_unused_bare,
    output logic                              uc_l0_pmp_allow,
    output logic                              uc_pmp_allow_c,
    output logic                              uc_pmp_read_allow_c,
    output logic                              uc_tlb_probe_a_ok,
    output logic                              uc_tlb_probe_hit,
    output logic [63:0]                       uc_tlb_probe_pa,
    output logic [1:0]                        uc_tlb_probe_pbmt,
    output logic                              uc_tlb_probe_perm_ok,
    output logic [63:0]                       vec_fault_va_q,
    output logic                              vec_fault_va_valid_q,
    output logic                              vec_lsu_mreq_ready,
    output logic [63:0]                       vec_mem_req_addr,
    output logic                              vec_mem_req_valid,
    output logic                              vec_xl_busy_c,
    output logic [3:0]                        vec_xl_fault_code_q,
    output logic [6:0]                        vec_xl_fault_elem_q,
    output logic [3:0]                        vec_xl_fault_field_q,
    output logic                              vec_xl_fault_rsp_q,
    output logic [1:0]                        vec_xl_kind_c,
    output logic [1:0]                        vec_xl_pbmt_c,
    output logic                              vec_xl_req_valid_c,
    output logic [63:0]                       vec_xl_va_c,
    output logic                              xlate_active_c
);
  /* verilator lint_off UNUSEDPARAM */
  /* verilator lint_off PINCONNECTEMPTY */

  // Private internal signals moved from mosaic_core
  /* verilator lint_off UNUSEDSIGNAL */
  logic [1:0]                        cbo_env_verdict_c;
  logic                              csr_xl_paged_c;
  logic                              dcache_has_dirty_q;
  logic                              iptw_mem_ready_raw;
  logic                              iptw_mem_req_raw;
  logic [3:0]                        lq_pmp_hi_bytes_c;
  logic                              lq_pmp_hi_need_c;
  logic [3:0]                        lsu_req_bytes_c;
  logic                              lsu_req_r_c;
  logic                              lsu_req_w_c;
  logic                              pmp_data_allow;
  logic [63:0]                       pmp_store_addr_eff_c;
  logic                              pmp_store_allow0_c;
  logic [3:0]                        pmp_store_bytes_eff_c;
  logic                              ptw_dc_hold_c;
  logic                              ptw_mem_ready_raw;
  logic                              ptw_mem_req_raw;
  logic                              uc_itlb_unused_probe_a_ok;
  logic                              uc_itlb_unused_probe_hit;
  logic [63:0]                       uc_itlb_unused_probe_pa;
  logic [1:0]                        uc_itlb_unused_probe_pbmt;
  logic                              uc_itlb_unused_probe_perm_ok;
  /* verilator lint_on UNUSEDSIGNAL */


  // ==========================================================================
  // 14. The memory path (I-033..I-038) at the integration boundary
  // ==========================================================================
  //
  //     dispatch --- allocate ---> load queue ---+
  //                   |                          +--> mosaic_lsu_endpoint --> dmem
  //                   +- allocate ---> store queue+
  //                                        ^
  //     ROB retire -- commit(1,2) ----------+   (authorisation)
  //     redirect ---- squash_all -----------+   (both queues)
  //
  // A load is allocated into the load queue when its base operand is readable; a
  // store is allocated into the store queue when its base *and* payload are, and
  // the store's ROB completion is offered in that same cycle, because a store's
  // work is done the moment its address and data are known -- what remains is an
  // authorisation, not an execution.
  //
  // Both queues share the endpoint's single upstream port. The store drain has
  // priority: it is the side-effecting path and its entries cannot be released
  // any other way (a load that waits costs a cycle, a store that waits costs
  // capacity, and capacity is what the front end stalls on). Neither can starve
  // the other: a store is only ever offered after it has retired, and a load in
  // front of it in the endpoint's queue is served as soon as the drain in
  // progress completes.
  //
  // The endpoint owns the fault boundary and computes `base + imm` once, in one
  // adder, so the strobes, the misalignment test and the reported `tval` cannot
  // disagree about which bytes the access owns.
  //
  // The two queues' offers are muxed here -- the store drain has priority, as
  // above -- and the mux feeds the device serializer below, which is the last
  // point before the endpoint.
  // ===========================================================================
  // 14-pre. Sv39 address translation (I-045)
  // ===========================================================================
  // The translation engine (`mosaic_ptw`) sits here, between the queues and the
  // endpoint, and it is owned in two places because the ISA gives a load and a
  // store different points at which their translation must be resolved:
  //
  //   * a **load** (and an LR/AMO/SC, which the load queue issues) is translated
  //     in the stage below, as it is offered. A translation fault is handed back
  //     to the load queue as an ordinary fault response and the access never
  //     reaches the endpoint -- "a PTE error is not an ordinary cache miss" made
  //     structural.
  //   * a **store** is translated at the commit boundary. A store may reach
  //     memory only after it retires, so a page fault discovered at its drain
  //     would be reported after the instruction had already committed; instead
  //     the store's translation is resolved *before* its retirement, its
  //     physical address is recorded, and a fault suppresses the retirement and
  //     takes the trap at the store's own PC, exactly as the PMP commit check
  //     does. The recorded address is what the drain then writes to.
  //
  // Both share the one serial walker and the one physical `dmem` port. The
  // walker is a plain master of that port: an arbiter gives it the port ahead of
  // the endpoint, and only one of the two can have a transaction outstanding at
  // a time (the endpoint is in a translation stage while the walker reads PTEs,
  // and the walker is idle for the endpoint's data beat).
  //
  // The `satp`-visibility rule (the brief's question, answered without
  // SFENCE.VMA, which is I-046): a translation is performed once, at the access's
  // own point in program order, and the resulting physical address is what the
  // access uses. A later `satp` write therefore cannot retroactively change an
  // access that already executed -- the store address FIFO below is the record
  // that makes this true even for a store whose drain follows the write. A walk
  // in flight when a redirect arrives is cancelled (`lq_flush`), so a stale walk
  // cannot produce a translation for an instruction that was squashed.

  // Which register's paging mode requires the translation depends on V
  // (src/hypervisor.tex "Two-Stage Address Translation", L2466-L2474): "Although
  // there is no option to disable two-stage address translation when V=1, either
  // stage of translation can be effectively disabled by zeroing the
  // corresponding vsatp or hgatp register." So at V=1 the HS-level satp is
  // irrelevant and either non-Bare stage makes the access translated; at V=0 the
  // rule is the one it always was.
  assign csr_xl_paged_c = data_v_xl
                          ? ((csr_vsatp[63:60] != 4'd0) || (csr_hgatp[63:60] != 4'd0))
                          : (csr_satp[63:60] != 4'd0);
  assign xlate_active_c = (eff_priv_c != mosaic_csr_pkg::MOSAIC_PRIV_M) &&
                          csr_xl_paged_c;
  assign fetch_xlate_active_c = (csr_priv != mosaic_csr_pkg::MOSAIC_PRIV_M) &&
                                (csr_v_xl
                                  ? ((csr_vsatp[63:60] != 0) || (csr_hgatp[63:60] != 0))
                                  : csr_satp[63:60] != 0);
  assign h_load_c = lq_req_valid && h_guest_mem[lq_req.id.rob_index];
  assign h_store_c = rob_head_valid[0] && desc_is_store[0] &&
                      h_guest_mem[rob_head_index[0]];
  assign h_context_paged_c = (h_guest_vs_active && csr_vsatp[63:60] != 0) ||
                             csr_hgatp[63:60] != 0;
  always_comb begin
    cbo_env_verdict_c = (sq_pay0_size == 4) ? h_cbo_inval_verdict
                       : (sq_pay0_size == 7) ? h_cbo_zero_verdict : h_cbo_cf_verdict;
    if (csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_U && sq_pay0_size[2] &&
        ((sq_pay0_size == 4 && csr_senvcfg[5:4] == 0) ||
         ((sq_pay0_size == 5 || sq_pay0_size == 6) && !csr_senvcfg[6]) ||
         (sq_pay0_size == 7 && !csr_senvcfg[7])))
      cbo_env_verdict_c = csr_v && cbo_env_verdict_c != 1 ? 2'd2 : 2'd1;
    store_env_verdict_c = h_store_c ? h_vm_verdict
                         : (sq_pay0_size[2] ? cbo_env_verdict_c : 2'd0);
  end

  // -------------------------------------------------- the translation cache
  // I-046 replaces the bare walker with the TLB that wraps it. The request and
  // response interface is the walker's own, plus the ASID for the tag; the PTE
  // port is the walker's unchanged. The fence inputs come from the staged
  // SFENCE.VMA macro, the satp pulse from the committed CSR write, and the
  // counters let a case see a hit without inferring it from a cycle count.
  // Diagnostic-only TLB observation outputs the data side does not read: the
  // fault detail copies (the data path consumes fault/cause/tval through the
  // handshake ports above) and the counter surface. Named exact-width wires
  // (not empty pins) keep the build free of empty-pin warnings without adding
  // hardware. Widths mirror mosaic_tlb's port declarations.
  logic        dtlb_pmp_fill_valid_c, itlb_pmp_fill_valid_c;
  logic                          pmp_shared_sup_uni_w;
  logic [2:0]  pmp_shared_raw_rwx_w;
  logic                          pmp_shared_matched_w, pmp_shared_locked_w;
  logic        dtlb_walk_pmp_valid_q, itlb_walk_pmp_valid_q;
  logic [3:0]  dtlb_walk_pmp_q, itlb_walk_pmp_q;

  logic [63:0] tlb_unused_tval, tlb_unused_hit_pa;
  logic [3:0]  tlb_unused_perms;
  logic                          tlb_unused_hit;
  logic [1:0]  tlb_unused_hit_pbmt;
  logic [31:0] tlb_unused_perm_fault_ctr, tlb_unused_evict_ctr,
               tlb_unused_cancel_ctr, tlb_unused_leaf_ctr, tlb_unused_fault_ctr,
               tlb_unused_ad_fault_ctr, tlb_unused_walk_cancel_ctr;
  logic [3:0]   itlb_unused_perms;
  logic                          itlb_unused_bare;
  logic [15:0]  itlb_unused_gen;
  logic [31:0]  itlb_unused_miss_ctr, itlb_unused_perm_fault_ctr,
                itlb_unused_evict_ctr, itlb_unused_stale_ctr,
                itlb_unused_satp_flush_ctr, itlb_unused_cancel_ctr,
                itlb_unused_walk_ctr, itlb_unused_leaf_ctr,
                itlb_unused_fault_ctr, itlb_unused_ad_fault_ctr,
                itlb_unused_walk_cancel_ctr;
  logic         mmu_v31_ptw_pmp_valid;
  logic [63:0]  mmu_v31_ptw_pa_for_pmp;
  logic [2:0]   mmu_v31_ptw_pg_sz_for_pmp;
  logic         mmu_v31_pmp_fill_valid;
  logic [2:0]   mmu_v31_pmp_fill_rwx;
  logic         mmu_v31_pmp_fill_m, mmu_v31_pmp_fill_l;
  logic         mmu_v31_i_comb_pmp_known, mmu_v31_i_comb_pmp_allow;

  generate
    if (HIER_MMU_V31_EN) begin : g_mmu_v31
      // W4 Chimera-Omni v3.1 Phase 1D Unified Hierarchical MMU:
      // ONE unified u_mmu_v31 (32I + 32D 2-port + 512 4-way SRAM L2-STLB +
      // 16-entry Superpage Bypass CAM + Multi-Radix Two-Stage PTW2 + per-channel
      // RVA23/TBI pointer masking) replacing BOTH legacy u_tlb and u_itlb.
      logic        mmu_i_req_valid_c, mmu_i_cancel_c;
      logic        mmu_i_rsp_pmp_known_w, mmu_i_rsp_pmp_allow_w;
      logic        mmu_d0_rsp_pmp_known_w, mmu_d0_rsp_pmp_allow_w;
      logic        mmu_i_comb_hit_w;
      logic [63:0] mmu_i_comb_pa_w;
      logic [1:0]  mmu_i_comb_pbmt_w;
      logic [3:0]  mmu_vsatp_mode_eff_c;
      logic [1:0]  mmu_d0_pmm_c, mmu_d1_pmm_c;
      logic        mmu_i_pmask_en_c, mmu_d0_pmask_en_c, mmu_d1_pmask_en_c;
      logic [4:0]  mmu_i_pmlen_c, mmu_d0_pmlen_c, mmu_d1_pmlen_c;
      logic [4:0]  mmu_i_rsp_cause_w, mmu_d0_rsp_cause_w;
      logic        mmu_i_rsp_guest_w, mmu_d0_rsp_guest_w;
      logic        mmu_d0_rsp_bare_w, mmu_d0_rsp_pte_ss_w;
      logic        mmu_d1_comb_hit_w, mmu_d1_comb_perm_fault_w;
      logic        mmu_d1_comb_noncanon_w;
      logic [63:0] mmu_d1_comb_pa_w;
      logic [1:0]  mmu_d1_comb_pbmt_w;
      logic        mmu_ptw_busy_w;
      logic [31:0] mmu_l1i_hit_ctr_w, mmu_l1d_hit_ctr_w, mmu_l2_hit_ctr_w;
      logic [31:0] mmu_l2_miss_ctr_w, mmu_ptw_walk_ctr_w, mmu_ptw2_leaf_ctr_w;
      logic [31:0] mmu_stale_drop_ctr_w, mmu_sfence_ctr_w;
      logic [31:0] mmu_satp_flush_ctr_q;
      logic [15:0] mmu_gen_w;
      logic [1:0]  mmu_d1_priv_c;
      logic [5:0]  mmu_arm_t0sz_c, mmu_arm_t1sz_c;

      function automatic logic [4:0] mmu_pmm_to_len(input logic [1:0] pmm_v);
        case (pmm_v)
          2'b01:   mmu_pmm_to_len = 5'd8;   // ARMv8 TBI (8-bit tag)
          2'b10:   mmu_pmm_to_len = 5'd7;   // RVA23 Supm/Ssnpm/Smnpm PMLEN=7
          2'b11:   mmu_pmm_to_len = 5'd16;  // RVA23 PMLEN=16
          default: mmu_pmm_to_len = 5'd0;
        endcase
      endfunction

      // Single-shot Channel-I request valid (FX_IDLE only for native fetch, CVM_ITLB_REQ for Chimera VM / SMT Track B)
      assign mmu_i_req_valid_c = (cvm_active_c || v31_smt_itlb_owner_w)
                               ? cvm_itlb_req_valid_c
                               : ((fetch_xl_state_q == FX_IDLE) && fetch_xlate_active_c &&
                                  !itlb_hit_c && fetch_xl_want_c);
      assign mmu_i_cancel_c    = (cvm_active_c || v31_smt_itlb_owner_w)
                               ? (cvm_itlb_cancel_c || (fetch_xl_state_q == FX_WALK))
                               : (fetch_xl_cancel_c || cvm_itlb_cancel_c || csr_pmp_or_sec_we_c);

      // Hold HLV/HSV !h_guest_vs_active vsatp=Bare cleanly across the entire D0 walk
      assign mmu_vsatp_mode_eff_c =
          (ptw_xl_req_valid && ptw_xl_v)
            ? ptw_xl_vs_mode
            : ((ptw_busy_q && (ptw_owner_q == 2'd0) && lq_v_q)
                 ? lq_vs_mode_q
                 : ((ptw_busy_q && (ptw_owner_q == 2'd1) && h_store_c && !h_guest_vs_active)
                      ? 4'd0 : csr_vsatp[63:60]));

      // Per-channel pointer masking policy (M-mode fetch is NEVER masked; native RVA23
      // fetch is never masked; guest 8-bit TBI via csr_hptw_cfg[9:8]==2'b01).
      assign mmu_d1_priv_c = ((csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_M) &&
                              (o_csr_mstatus[17] == 1'b1))
                           ? o_csr_mstatus[12:11] : csr_priv;

      assign mmu_i_pmask_en_c = (csr_hptw_cfg[9:8] == 2'b01) &&
                                (csr_priv != mosaic_csr_pkg::MOSAIC_PRIV_M);
      assign mmu_i_pmlen_c    = mmu_i_pmask_en_c ? 5'd8 : 5'd0;

      always_comb begin : comb_mmu_v31_pmm
        if (ptw_sel_st_c && h_store_c) begin
          mmu_d0_pmm_c = h_guest_pmm;
        end else if (ptw_sel_lq_c && lq_v_q && !data_v_xl) begin
          mmu_d0_pmm_c = h_guest_pmm;
        end else if ((csr_hptw_cfg[9:8] != 2'b00) &&
                     (ptw_xl_priv != mosaic_csr_pkg::MOSAIC_PRIV_M)) begin
          mmu_d0_pmm_c = csr_hptw_cfg[9:8];
        end else if (ptw_xl_priv == mosaic_csr_pkg::MOSAIC_PRIV_U) begin
          mmu_d0_pmm_c = csr_senvcfg[33:32];
        end else if (ptw_xl_priv == mosaic_csr_pkg::MOSAIC_PRIV_S) begin
          mmu_d0_pmm_c = ptw_xl_v ? csr_henvcfg[33:32] : csr_menvcfg[33:32];
        end else begin
          mmu_d0_pmm_c = ENABLE_W22_CSRS ? csr_mseccfg[33:32] : 2'b00;
        end

        if ((csr_hptw_cfg[9:8] != 2'b00) &&
            (mmu_d1_priv_c != mosaic_csr_pkg::MOSAIC_PRIV_M)) begin
          mmu_d1_pmm_c = csr_hptw_cfg[9:8];
        end else if (mmu_d1_priv_c == mosaic_csr_pkg::MOSAIC_PRIV_U) begin
          mmu_d1_pmm_c = csr_senvcfg[33:32];
        end else if (mmu_d1_priv_c == mosaic_csr_pkg::MOSAIC_PRIV_S) begin
          mmu_d1_pmm_c = data_v_xl ? csr_henvcfg[33:32] : csr_menvcfg[33:32];
        end else begin
          mmu_d1_pmm_c = ENABLE_W22_CSRS ? csr_mseccfg[33:32] : 2'b00;
        end
      end
      assign mmu_d0_pmask_en_c = (mmu_d0_pmm_c != 2'b00);
      assign mmu_d0_pmlen_c    = mmu_pmm_to_len(mmu_d0_pmm_c);
      assign mmu_d1_pmask_en_c = (mmu_d1_pmm_c != 2'b00);
      assign mmu_d1_pmlen_c    = mmu_pmm_to_len(mmu_d1_pmm_c);

      assign mmu_arm_t0sz_c = (csr_hptw_cfg[16:11] == 6'd0) ? 6'd16 : csr_hptw_cfg[16:11];
      assign mmu_arm_t1sz_c = (csr_hptw_cfg[22:17] == 6'd0) ? 6'd16 : csr_hptw_cfg[22:17];

      always_ff @(posedge clk) begin : ff_mmu_v31_satp_ctr
        if (rst) mmu_satp_flush_ctr_q <= 32'd0;
        else if (tlb_satp_write) mmu_satp_flush_ctr_q <= mmu_satp_flush_ctr_q + 32'd1;
      end

      /* verilator lint_off PINCONNECTEMPTY */
      mosaic_mmu_v31 #(
          .L1I_ENTRIES    (32),
          .L1D_ENTRIES    (32),
          .L2_SETS        (128),
          .L2_WAYS        (4),
          .L2_SUP_ENTRIES (16),
          .USE_HARD_SRAM  (USE_ICS55_HARD_SRAM),
          .PMP_IN_TLB_EN  (1'b1),
          .HAS_PMP        (CORE_HAS_PMP),
          .ENABLE_PG16K   (ENABLE_PG16K)
      ) u_mmu_v31 (
          .clk                     (clk),
          .rst                     (rst),
          .satp_mode_i             (csr_satp[63:60]),
          .satp_ppn_i              (csr_satp[43:0]),
          .satp_asid_i             (csr_satp[59:44]),
          .vsatp_mode_i            (mmu_vsatp_mode_eff_c),
          .vsatp_ppn_i             (csr_vsatp[43:0]),
          .vsatp_asid_i            (csr_vsatp[59:44]),
          .hgatp_mode_i            (csr_hgatp[63:60]),
          .hgatp_ppn_i             (csr_hgatp[43:0]),
          .hgatp_vmid_i            (csr_hgatp[57:44]),
          .pg16k_en_i              (pg16k_eff_c),
          .pg16k_split_en_i        (pg16k_split_en_c),
          .hs_pg16k_en_i           (hs_pg16k_eff_c),
          .vs_pg16k_en_i           (vs_pg16k_eff_c),
          .g_pg16k_en_i            (g_pg16k_eff_c),
          .adue_en_i               (csr_menvcfg[61]),
          .vs_adue_en_i            (csr_menvcfg[61] && csr_henvcfg[61]),
          .svvptc_en_i             (1'b1),
          .sse_en_i                (ENABLE_W22_CSRS && csr_menvcfg[3]),
          .vs_sse_en_i             (ENABLE_W22_CSRS && csr_menvcfg[3] && csr_henvcfg[3]),
          .hptw_guest_fmt_i        (csr_hptw_guest_fmt),
          .hptw_fmt_ext_i          (csr_hptw_cfg[2:0]),
          .x86_cr0_wp_i            (~csr_hptw_cfg[3]),
          .arm_granule_i           (csr_hptw_cfg[5:4]),
          .arm_ttbr1_en_i          (csr_hptw_cfg[6]),
          .arm_ttbr1_ppn_i         (csr_hptw_ttbr1[43:0]),
          .arm_t0sz_i              (mmu_arm_t0sz_c),
          .arm_t1sz_i              (mmu_arm_t1sz_c),
          .mem_attr_lut_i          (csr_hptw_cfg[39:24]),
          .mem_attr_lut_en_i       (csr_hptw_cfg[7]),
          .la_pwcl_i               (csr_hptw_la_pwc[31:0]),
          .la_pwch_i               (csr_hptw_la_pwc[63:32]),
          .tval_preserve_tag_i     (csr_hptw_cfg[10]),

          // Channel I (Fetch / Chimera VM ITLB)
          .i_req_valid_i           (mmu_i_req_valid_c),
          .i_req_ready_o           (itlb_xl_req_ready),
          .i_va_i                  ((cvm_active_c || v31_smt_itlb_owner_w) ? cvm_itlb_req_va_c : fetch_xl_va_c),
          .i_priv_i                (csr_priv),
          .i_v_i                   (csr_v_xl),
          .i_tid_i                 (1'b0),
          .i_sum_i                 (o_csr_mstatus[18]),
          .i_mxr_i                 (o_csr_mstatus[19]),
          .i_vs_sum_i              (csr_vsstatus[18]),
          .i_vs_mxr_i              (csr_vsstatus[19]),
          .i_pbmte_i               (h_pbmte_s),
          .i_vs_pbmte_i            (h_pbmte_vs),
          .i_pmask_en_i            (mmu_i_pmask_en_c),
          .i_pmlen_i               (mmu_i_pmlen_c),
          .i_cancel_i              (mmu_i_cancel_c),

          .i_rsp_valid_o           (itlb_xl_rsp_valid),
          .i_rsp_ready_i           (itlb_xl_rsp_ready),
          .i_rsp_pa_o              (itlb_xl_pa),
          .i_rsp_fault_o           (itlb_xl_fault),
          .i_rsp_cause_o           (mmu_i_rsp_cause_w),
          .i_rsp_tval_o            (itlb_unused_tval),
          .i_rsp_raw_va_o          (),
          .i_rsp_masked_va_o       (),
          .i_rsp_va_masked_o       (),
          .i_rsp_pbmt_o            (itlb_xl_pbmt),
          .i_rsp_perms_o           (),
          .i_rsp_bare_o            (itlb_unused_bare),
          .i_rsp_pte_ss_o          (),
          .i_rsp_guest_o           (mmu_i_rsp_guest_w),
          .i_rsp_htval_o           (itlb_xl_htval),
          .i_rsp_htinst_o          (itlb_xl_htinst),
          .i_rsp_pg_sz_o           (),
          .i_rsp_va_width_o        (),
          .i_rsp_pmp_known_o       (mmu_i_rsp_pmp_known_w),
          .i_rsp_pmp_allow_o       (mmu_i_rsp_pmp_allow_w),
          .i_rsp_hit_level_o       (),
          .i_comb_hit_o            (mmu_i_comb_hit_w),
          .i_comb_pa_o             (mmu_i_comb_pa_w),
          .i_comb_pbmt_o           (mmu_i_comb_pbmt_w),
          .i_comb_pmp_known_o      (mmu_v31_i_comb_pmp_known),
          .i_comb_pmp_allow_o      (mmu_v31_i_comb_pmp_allow),

          // Channel D0 (LSU / Store / VecLSU / Zicfiss CFI Main Port)
          .d0_req_valid_i          (ptw_xl_req_valid),
          .d0_req_ready_o          (ptw_xl_req_ready),
          .d0_va_i                 (ptw_xl_va),
          .d0_kind_i               (ptw_xl_kind),
          .d0_perm_kind_i          (ptw_xl_perm_kind_c),
          .d0_priv_i               (ptw_xl_priv),
          .d0_v_i                  (ptw_xl_v),
          .d0_tid_i                (1'b0),
          .d0_sum_i                (ptw_xl_sum),
          .d0_mxr_i                (ptw_xl_mxr),
          .d0_vs_sum_i             (ptw_xl_vs_sum),
          .d0_vs_mxr_i             (ptw_xl_vs_mxr),
          .d0_pbmte_i              (ptw_xl_pbmte_c),
          .d0_vs_pbmte_i           (ptw_xl_vs_pbmte_c),
          .d0_ss_op_i              (ptw_xl_ss_op_c),
          .d0_pmask_en_i           (mmu_d0_pmask_en_c),
          .d0_pmlen_i              (mmu_d0_pmlen_c),
          .d0_cancel_i             (ptw_xl_cancel),

          .d0_rsp_valid_o          (ptw_xl_rsp_valid),
          .d0_rsp_ready_i          (ptw_xl_rsp_ready),
          .d0_rsp_pa_o             (ptw_xl_pa),
          .d0_rsp_fault_o          (ptw_xl_fault),
          .d0_rsp_cause_o          (mmu_d0_rsp_cause_w),
          .d0_rsp_tval_o           (mmu_d0_rsp_tval_c),
          .d0_rsp_raw_va_o         (),
          .d0_rsp_masked_va_o      (),
          .d0_rsp_va_masked_o      (),
          .d0_rsp_pbmt_o           (ptw_xl_pbmt),
          .d0_rsp_perms_o          (),
          .d0_rsp_bare_o           (mmu_d0_rsp_bare_w),
          .d0_rsp_pte_ss_o         (mmu_d0_rsp_pte_ss_w),
          .d0_rsp_guest_o          (mmu_d0_rsp_guest_w),
          .d0_rsp_htval_o          (ptw_xl_htval),
          .d0_rsp_htinst_o         (ptw_xl_htinst),
          .d0_rsp_pg_sz_o          (),
          .d0_rsp_va_width_o       (),
          .d0_rsp_pmp_known_o      (mmu_d0_rsp_pmp_known_w),
          .d0_rsp_pmp_allow_o      (mmu_d0_rsp_pmp_allow_w),
          .d0_rsp_hit_level_o      (),

          // Channel D1 (Parallel L1-DTLB Probe Port 1)
          .d1_req_valid_i          (uc_tlb_probe_valid),
          .d1_va_i                 (uc_tlb_probe_va),
          .d1_kind_i               (2'd0),
          .d1_perm_kind_i          (2'd0),
          .d1_priv_i               (mmu_d1_priv_c),
          .d1_v_i                  (data_v_xl),
          .d1_tid_i                (1'b0),
          .d1_sum_i                (o_csr_mstatus[18]),
          .d1_mxr_i                (o_csr_mstatus[19]),
          .d1_vs_sum_i             (csr_vsstatus[18]),
          .d1_vs_mxr_i             (csr_vsstatus[19]),
          .d1_pbmte_i              (h_pbmte_s),
          .d1_vs_pbmte_i           (h_pbmte_vs),
          .d1_pmask_en_i           (mmu_d1_pmask_en_c),
          .d1_pmlen_i              (mmu_d1_pmlen_c),

          .d1_rsp_valid_o          (),
          .d1_rsp_hit_o            (),
          .d1_rsp_miss_o           (),
          .d1_rsp_perm_fault_o     (),
          .d1_rsp_noncanon_o       (),
          .d1_rsp_bypass_o         (),
          .d1_rsp_pa_o             (),
          .d1_rsp_cause_o          (),
          .d1_rsp_tval_o           (),
          .d1_rsp_raw_va_o         (),
          .d1_rsp_masked_va_o      (),
          .d1_rsp_va_masked_o      (),
          .d1_rsp_pbmt_o           (),
          .d1_rsp_perms_o          (),
          .d1_rsp_pte_ss_o         (),
          .d1_rsp_pg_sz_o          (),
          .d1_rsp_pmp_known_o      (),
          .d1_rsp_pmp_allow_o      (),
          .d1_comb_hit_o           (mmu_d1_comb_hit_w),
          .d1_comb_perm_fault_o    (mmu_d1_comb_perm_fault_w),
          .d1_comb_noncanon_o      (mmu_d1_comb_noncanon_w),
          .d1_comb_pa_o            (mmu_d1_comb_pa_w),
          .d1_comb_pbmt_o          (mmu_d1_comb_pbmt_w),
          .d1_comb_pmp_known_o     (mmu_v31_d1_comb_pmp_known),
          .d1_comb_pmp_allow_o     (mmu_v31_d1_comb_pmp_allow),

          // PMP-in-TLB Fill Sideband (computed via shared u_pmp + pmp_uc below)
          .o_ptw_pmp_valid         (mmu_v31_ptw_pmp_valid),
          .o_ptw_pa_for_pmp        (mmu_v31_ptw_pa_for_pmp),
          .o_ptw_pg_sz_for_pmp     (mmu_v31_ptw_pg_sz_for_pmp),
          .pmp_fill_valid_i        (mmu_v31_pmp_fill_valid),
          .pmp_fill_rwx_i          (mmu_v31_pmp_fill_rwx),
          .pmp_fill_l_i            (mmu_v31_pmp_fill_l),
          .pmp_fill_m_i            (mmu_v31_pmp_fill_m),

          // Unified Shared Physical PTE Port (Full Svadu CAS + Snoop Abort)
          .pte_req_valid_o         (ptw_mem_req_raw),
          .pte_req_ready_i         (ptw_mem_ready_raw),
          .pte_req_we_o            (ptw_mem_we),
          .pte_req_addr_o          (ptw_mem_addr),
          .pte_req_wdata_o         (ptw_mem_wdata),
          .pte_req_wstrb_o         (ptw_mem_wstrb),
          .pte_rsp_valid_i         (ptw_mem_rsp_valid || ptw_pmp_fault_rsp_q || ptw_cas_abort_rsp_q),
          .pte_rsp_ready_o         (ptw_mem_rsp_ready),
          .pte_rsp_rdata_i         ((ptw_pmp_fault_rsp_q || ptw_cas_abort_rsp_q) ? 64'd0 : ptw_mem_rdata),
          .pte_rsp_fault_i         (ptw_cas_abort_rsp_q ? 1'b0 : (ptw_mem_fault || ptw_pmp_fault_rsp_q)),
          .pte_rsp_cas_abort_i     (ptw_cas_abort_rsp_q),

          // Shared Invalidations
          .tid_tag_en_i            (CORE_NUM_THREADS > 1),
          .sfence_valid_i          (tlb_sfence_valid),
          .sfence_va_i             (tlb_sfence_va),
          .sfence_has_va_i         (sys_sfence_has_va_q),
          .sfence_asid_i           (tlb_sfence_asid),
          .sfence_has_asid_i       (sys_sfence_has_asid_q),
          .hfence_vvma_valid_i     (tlb_hfence_vvma_valid),
          .hfence_vvma_va_i        (tlb_sfence_va),
          .hfence_vvma_has_va_i    (sys_sfence_has_va_q),
          .hfence_vvma_asid_i      (tlb_sfence_asid),
          .hfence_vvma_has_asid_i  (sys_sfence_has_asid_q),
          .hfence_vvma_vmid_i      (csr_hgatp[57:44]),
          .hfence_gvma_valid_i     (tlb_hfence_gvma_valid),
          .hfence_gvma_gpa_i       ({tlb_sfence_va[61:0], 2'b00}),
          .hfence_gvma_has_gpa_i   (sys_sfence_has_va_q),
          .hfence_gvma_vmid_i      (sys_src2_q[13:0]),
          .hfence_gvma_has_vmid_i  (sys_sfence_has_asid_q),
          .satp_write_i            (tlb_satp_write),
          .pmp_csr_flush_i         (csr_pmp_or_sec_we_c),
          .tid_flush_valid_i       (1'b0),
          .tid_flush_id_i          (1'b0),
          .flush_all_i             (1'b0),

          // Observability & Counters
          .o_inv_busy              (mmu_v31_inv_busy),
          .o_ptw_busy              (mmu_ptw_busy_w),
          .o_gen                   (mmu_gen_w),
          .o_l2_c0_accept          (),
          .o_l2_c1_accept          (),
          .o_l2_rsp_valid          (),
          .o_l2_rsp_client         (),
          .o_l2_rsp_hit            (),
          .o_l2_rsp_from_sup       (),
          .o_l1i_hit_ctr           (mmu_l1i_hit_ctr_w),
          .o_l1d_hit_ctr           (mmu_l1d_hit_ctr_w),
          .o_l2_hit_ctr            (mmu_l2_hit_ctr_w),
          .o_l2_sup_hit_ctr        (),
          .o_l2_miss_ctr           (mmu_l2_miss_ctr_w),
          .o_ptw_walk_ctr          (mmu_ptw_walk_ctr_w),
          .o_ptw2_walk_ctr         (),
          .o_ptw2_leaf_ctr         (mmu_ptw2_leaf_ctr_w),
          .o_ptw2_fault_ctr        (),
          .o_ptw2_guest_fault_ctr  (),
          .o_ptw2_ad_fault_ctr     (),
          .o_stale_drop_ctr        (mmu_stale_drop_ctr_w),
          .o_cancel_ctr            (),
          .o_sfence_ctr            (mmu_sfence_ctr_w)
      );
      /* verilator lint_on PINCONNECTEMPTY */

      // Map 5-bit architectural cause (20/21/23 when guest=1 -> 12/13/15 + guest=1)
      // to the core's 4-bit cause class + 1-bit guest convention.
      always_comb begin
        if (mmu_d0_rsp_guest_w) begin
          case (mmu_d0_rsp_cause_w)
            5'd20:   ptw_xl_cause = 4'd12;
            5'd21:   ptw_xl_cause = 4'd13;
            5'd23:   ptw_xl_cause = 4'd15;
            default: ptw_xl_cause = mmu_d0_rsp_cause_w[3:0];
          endcase
        end else begin
          ptw_xl_cause = mmu_d0_rsp_cause_w[3:0];
        end
        if (mmu_i_rsp_guest_w) begin
          case (mmu_i_rsp_cause_w)
            5'd20:   itlb_xl_cause = 4'd12;
            5'd21:   itlb_xl_cause = 4'd13;
            5'd23:   itlb_xl_cause = 4'd15;
            default: itlb_xl_cause = mmu_i_rsp_cause_w[3:0];
          endcase
        end else begin
          itlb_xl_cause = mmu_i_rsp_cause_w[3:0];
        end
      end

      assign ptw_xl_guest   = mmu_d0_rsp_guest_w;
      assign ptw_xl_pte_ss  = mmu_d0_rsp_pte_ss_w;
      assign itlb_xl_guest  = mmu_i_rsp_guest_w;

      // Explicit lint-clean sink for legacy-only dual-TLB signals unused when HIER_MMU_V31_EN=1
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_legacy_tlb_sigs_c;
      assign unused_legacy_tlb_sigs_c = &{1'b0,
          itlb_xl_req_valid, iptw_mem_fault,
          ptw_xl_mode, ptw_xl_ppn, ptw_xl_hg_mode, ptw_xl_vs_ppn, ptw_xl_hg_ppn,
          dtlb_pmp_fill_valid_c, itlb_pmp_fill_valid_c, pmp_shared_sup_uni_w};
      /* verilator lint_on UNUSEDSIGNAL */

      // D1 parallel 0-cycle probe mapping (exact match to post-decode MPP timing)
      assign uc_tlb_probe_hit     = mmu_d1_comb_hit_w &&
                                    (!CORE_HAS_PMP || !mmu_v31_d1_comb_pmp_known || mmu_v31_d1_comb_pmp_allow);
      assign uc_tlb_probe_pa      = mmu_d1_comb_pa_w;
      assign uc_tlb_probe_perm_ok = mmu_d1_comb_hit_w && !mmu_d1_comb_perm_fault_w &&
                                    !mmu_d1_comb_noncanon_w;
      assign uc_tlb_probe_a_ok    = mmu_d1_comb_hit_w;
      assign uc_tlb_probe_pbmt    = mmu_d1_comb_pbmt_w;

      // Unused legacy second IPTW bus port (u_mmu_v31 shares single PTE port on ptw_mem_*)
      assign iptw_mem_req_raw   = 1'b0;
      assign iptw_mem_we        = 1'b0;
      assign iptw_mem_addr      = 64'd0;
      assign iptw_mem_wdata     = 64'd0;
      assign iptw_mem_wstrb     = 8'd0;
      assign iptw_mem_rsp_ready = 1'b1;

      // Busy, PMP bypass fallback, 0-cycle ITLB fast-hit, and core counter exports
      assign dtlb_busy            = mmu_ptw_busy_w;
      assign itlb_busy            = 1'b0;
      assign itlb_hit_c           = !cvm_active_c && !v31_smt_itlb_owner_w && mmu_i_comb_hit_w;
      assign itlb_hit_pa          = mmu_i_comb_pa_w;
      assign itlb_hit_pbmt        = mmu_i_comb_pbmt_w;
      assign tlb_unused_tval      = mmu_d0_rsp_tval_c;
      assign tlb_unused_bare      = mmu_d0_rsp_bare_w;
      assign tlb_unused_perms     = (mmu_d0_rsp_pmp_known_w && mmu_d0_rsp_pmp_allow_w && !pmp_smepmp_active_c)
                                  ? 4'b1110 : 4'b0000;
      assign tlb_unused_attr      = 3'd0;
      assign tlb_unused_hit       = 1'b0;
      assign tlb_unused_hit_pa    = 64'd0;
      assign tlb_unused_hit_pbmt  = 2'd0;
      assign tlb_unused_perm_fault_ctr = 32'd0;
      assign tlb_unused_evict_ctr      = 32'd0;
      assign tlb_unused_cancel_ctr     = 32'd0;
      assign tlb_unused_leaf_ctr       = 32'd0;
      assign tlb_unused_fault_ctr      = 32'd0;
      assign tlb_unused_ad_fault_ctr   = 32'd0;
      assign tlb_unused_walk_cancel_ctr = 32'd0;
      assign itlb_unused_perms    = (mmu_i_rsp_pmp_known_w && mmu_i_rsp_pmp_allow_w && !pmp_smepmp_active_c)
                                  ? 4'b1110 : 4'b0000;
      assign itlb_unused_attr     = 3'd0;
      assign itlb_unused_gen      = mmu_gen_w;
      assign itlb_unused_miss_ctr       = 32'd0;
      assign itlb_unused_perm_fault_ctr = 32'd0;
      assign itlb_unused_evict_ctr      = 32'd0;
      assign itlb_unused_stale_ctr      = 32'd0;
      assign itlb_unused_satp_flush_ctr = 32'd0;
      assign itlb_unused_cancel_ctr     = 32'd0;
      assign itlb_unused_walk_ctr       = 32'd0;
      assign itlb_unused_leaf_ctr       = 32'd0;
      assign itlb_unused_fault_ctr      = 32'd0;
      assign itlb_unused_ad_fault_ctr   = 32'd0;
      assign itlb_unused_walk_cancel_ctr = 32'd0;
      assign uc_itlb_unused_probe_hit     = 1'b0;
      assign uc_itlb_unused_probe_pa      = 64'd0;
      assign uc_itlb_unused_probe_perm_ok = 1'b0;
      assign uc_itlb_unused_probe_a_ok    = 1'b0;
      assign uc_itlb_unused_probe_pbmt    = 2'd0;

      assign o_tlb_hit_ctr        = mmu_l1d_hit_ctr_w + mmu_l2_hit_ctr_w;
      assign o_tlb_miss_ctr       = mmu_l2_miss_ctr_w;
      assign o_tlb_install_ctr    = mmu_ptw2_leaf_ctr_w;
      assign o_tlb_stale_ctr      = mmu_stale_drop_ctr_w;
      assign o_tlb_sfence_ctr     = mmu_sfence_ctr_w;
      assign o_tlb_satp_flush_ctr = mmu_satp_flush_ctr_q;
      assign o_tlb_gen            = mmu_gen_w;
      assign o_tlb_walk_ctr       = mmu_ptw_walk_ctr_w;
      assign o_itlb_hit_ctr       = mmu_l1i_hit_ctr_w;
      assign o_itlb_install_ctr   = mmu_ptw2_leaf_ctr_w;
      assign o_itlb_sfence_ctr    = mmu_sfence_ctr_w;
    end else begin : g_legacy_tlb
      assign mmu_v31_inv_busy         = 1'b0;
      assign mmu_d0_rsp_tval_c        = 64'd0;
      assign mmu_v31_ptw_pmp_valid    = 1'b0;
      assign mmu_v31_ptw_pa_for_pmp   = 64'd0;
      assign mmu_v31_ptw_pg_sz_for_pmp = 3'd0;
      assign mmu_v31_i_comb_pmp_known = 1'b0;
      assign mmu_v31_i_comb_pmp_allow = 1'b0;
      assign mmu_v31_d1_comb_pmp_known = 1'b0;
      assign mmu_v31_d1_comb_pmp_allow = 1'b0;
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_mmu_v31_pmp_c;
      assign unused_mmu_v31_pmp_c = &{1'b0, mmu_v31_pmp_fill_valid,
          mmu_v31_pmp_fill_rwx, mmu_v31_pmp_fill_m, mmu_v31_pmp_fill_l};
      /* verilator lint_on UNUSEDSIGNAL */
      mosaic_tlb #(
      .ENABLE_PG16K       (ENABLE_PG16K),
      .PMP_IN_TLB_EN      (1'b1),
      .TLB_SETS           (CORE_TLB_SETS),
      .TLB_WAYS           (CORE_TLB_WAYS)
  ) u_tlb (
      .clk                (clk),
      .rst                (rst),
      .xl_req_valid_i     (ptw_xl_req_valid),
      .xl_req_ready_o     (ptw_xl_req_ready),
      .xl_va_i            (ptw_xl_va),
      .xl_kind_i          (ptw_xl_kind),
      .xl_perm_kind_i     (ptw_xl_perm_kind_c),
      .xl_priv_i          (ptw_xl_priv),
      .xl_satp_mode_i     (ptw_xl_mode),
      .xl_satp_ppn_i      (ptw_xl_ppn),
      .xl_satp_asid_i     (csr_satp[59:44]),
      .xl_v_i             (ptw_xl_v),
      .xl_vsatp_mode_i    (ptw_xl_vs_mode),
      .xl_vsatp_ppn_i     (ptw_xl_vs_ppn),
      .xl_hgatp_mode_i    (ptw_xl_hg_mode),
      .xl_hgatp_ppn_i     (ptw_xl_hg_ppn),
      .xl_vs_sum_i        (ptw_xl_vs_sum),
      .xl_vs_mxr_i        (ptw_xl_vs_mxr),
      .xl_sum_i           (ptw_xl_sum),
      .xl_mxr_i           (ptw_xl_mxr),
      .xl_pbmte_i         (ptw_xl_pbmte_c),
      .xl_vs_pbmte_i      (ptw_xl_vs_pbmte_c),
      .xl_cancel_i        (ptw_xl_cancel),
      .xl_rsp_valid_o     (ptw_xl_rsp_valid),
      .xl_rsp_ready_i     (ptw_xl_rsp_ready),
      .xl_pa_o            (ptw_xl_pa),
      .xl_fault_o         (ptw_xl_fault),
      .xl_cause_o         (ptw_xl_cause),
      .xl_tval_o          (tlb_unused_tval),
      .xl_perms_o         (tlb_unused_perms),
      .xl_attr_o          (tlb_unused_attr),
      .xl_pbmt_o          (ptw_xl_pbmt),
      .xl_bare_o          (tlb_unused_bare),
      .xl_guest_o         (ptw_xl_guest),
      .xl_htval_o         (ptw_xl_htval),
      .xl_htinst_o        (ptw_xl_htinst),
      .sfence_valid_i     (tlb_sfence_valid),
      .sfence_va_i        (tlb_sfence_va),
      .sfence_has_va_i    (sys_sfence_has_va_q),
      .sfence_asid_i      (tlb_sfence_asid),
      .sfence_has_asid_i  (sys_sfence_has_asid_q),
      .satp_write_i       (tlb_satp_write),
      .pte_req_valid_o    (ptw_mem_req_raw),
      .pte_req_ready_i    (ptw_mem_ready_raw),
      .pte_req_we_o       (ptw_mem_we),
      .pte_req_addr_o     (ptw_mem_addr),
      .pte_req_wdata_o    (ptw_mem_wdata),
      .pte_req_wstrb_o    (ptw_mem_wstrb),
      .pte_rsp_valid_i     (ptw_mem_rsp_valid || ptw_pmp_fault_rsp_q || ptw_cas_abort_rsp_q),
      .pte_rsp_ready_o     (ptw_mem_rsp_ready),
      .pte_rsp_rdata_i     ((ptw_pmp_fault_rsp_q || ptw_cas_abort_rsp_q) ? 64'd0 : ptw_mem_rdata),
      .pte_rsp_fault_i     (ptw_cas_abort_rsp_q ? 1'b0 : (ptw_mem_fault || ptw_pmp_fault_rsp_q)),
      .pte_rsp_cas_abort_i (ptw_cas_abort_rsp_q),
      .o_busy             (dtlb_busy),
      .o_hit              (tlb_unused_hit),
      .o_hit_pa           (tlb_unused_hit_pa),
      .o_hit_pbmt         (tlb_unused_hit_pbmt),
      .o_hit_ctr          (o_tlb_hit_ctr),
      .o_miss_ctr         (o_tlb_miss_ctr),
      .o_perm_fault_ctr   (tlb_unused_perm_fault_ctr),
      .o_install_ctr      (o_tlb_install_ctr),
      .o_evict_ctr        (tlb_unused_evict_ctr),
      .o_stale_ctr        (o_tlb_stale_ctr),
      .o_sfence_ctr       (o_tlb_sfence_ctr),
      .o_satp_flush_ctr   (o_tlb_satp_flush_ctr),
      .o_cancel_ctr       (tlb_unused_cancel_ctr),
      .o_gen              (o_tlb_gen),
      .o_walk_ctr         (o_tlb_walk_ctr),
      .o_leaf_ctr         (tlb_unused_leaf_ctr),
      .o_fault_ctr        (tlb_unused_fault_ctr),
      .o_ad_fault_ctr     (tlb_unused_ad_fault_ctr),
      .o_walk_cancel_ctr  (tlb_unused_walk_cancel_ctr),
      .probe_valid_i      (uc_tlb_probe_valid),
      .probe_va_i         (uc_tlb_probe_va),
      .probe_priv_i       (((csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_M) &&
                            (o_csr_mstatus[17] == 1'b1)) ? o_csr_mstatus[12:11] : csr_priv),
      .probe_satp_mode_i  (csr_satp[63:60]),
      .probe_satp_asid_i  (csr_satp[59:44]),
      .probe_sum_i        (o_csr_mstatus[18]),
      .probe_mxr_i        (o_csr_mstatus[19]),
      .probe_pbmte_i      (h_pbmte_s),
      .probe_hit_o        (uc_tlb_probe_hit),
      .probe_pa_o         (uc_tlb_probe_pa),
      .probe_perm_ok_o    (uc_tlb_probe_perm_ok),
      .probe_a_ok_o       (uc_tlb_probe_a_ok),
      .probe_pbmt_o       (uc_tlb_probe_pbmt),
      .pg16k_en_i         (pg16k_eff_c),
      .pmp_active_i       (fe_lbuf_pmp_any_en_c),
      .pmp_csr_flush_i    (csr_pmp_or_sec_we_c),
      .pmp_fill_valid_i   (dtlb_pmp_fill_valid_c),
      .pmp_fill_base_uni_i(!pmp_smepmp_active_c && pmp_shared_base_uni_w),
      .pmp_fill_sup_uni_i (!pmp_smepmp_active_c && pmp_shared_sup_uni_w),
      .pmp_fill_rwx_i     (pmp_shared_raw_rwx_w),
      .pmp_fill_locked_i  (pmp_shared_locked_w),
      .pmp_fill_matched_i (pmp_shared_matched_w),
      .xl_hgatp_vmid_i       (csr_hgatp[57:44]),
      .xl_vsatp_asid_i       (csr_vsatp[59:44]),
      .xl_tid_i              (1'b0),
      .tid_tag_en_i          (CORE_NUM_THREADS > 1),
      .tid_flush_valid_i     (1'b0),
      .tid_flush_id_i        (1'b0),
      .hfence_vvma_valid_i   (tlb_hfence_vvma_valid),
      .hfence_vvma_va_i      (tlb_sfence_va),
      .hfence_vvma_has_va_i  (sys_sfence_has_va_q),
      .hfence_vvma_asid_i    (tlb_sfence_asid),
      .hfence_vvma_has_asid_i(sys_sfence_has_asid_q),
      .hfence_vvma_vmid_i    (csr_hgatp[57:44]),
      .hfence_gvma_valid_i   (tlb_hfence_gvma_valid),
      .hfence_gvma_gpa_i     ({tlb_sfence_va[61:0], 2'b00}),
      .hfence_gvma_has_gpa_i (sys_sfence_has_va_q),
      .hfence_gvma_vmid_i    (sys_src2_q[13:0]),
      .hfence_gvma_has_vmid_i(sys_sfence_has_asid_q),
      .pg16k_split_en_i      (pg16k_split_en_c),
      .hs_pg16k_en_i         (hs_pg16k_eff_c),
      .vs_pg16k_en_i         (vs_pg16k_eff_c),
      .g_pg16k_en_i          (g_pg16k_eff_c),
      .adue_en_i             (csr_menvcfg[61]),
      .vs_adue_en_i          (csr_menvcfg[61] && csr_henvcfg[61]),
      .svvptc_en_i           (1'b1),
      .sse_en_i              (ENABLE_W22_CSRS && csr_menvcfg[3]),
      .vs_sse_en_i           (ENABLE_W22_CSRS && csr_menvcfg[3] && csr_henvcfg[3]),
      .xl_ss_op_i            (ptw_xl_ss_op_c),
      .xl_pte_ss_pack_en_i   (1'b1),
      .probe_v_i             (csr_v_xl),
      .probe_vmid_i          (csr_hgatp[57:44]),
      .probe_tid_i           (1'b0),
      .hptw_guest_fmt_i      (csr_hptw_guest_fmt)
  );
  assign ptw_xl_pte_ss = tlb_unused_tval[0];

  logic itlb_leg_hit_raw_w;
  assign itlb_hit_c = !cvm_active_c && !v31_smt_itlb_owner_w && itlb_leg_hit_raw_w;

  mosaic_tlb #(
      .ENABLE_PG16K       (ENABLE_PG16K),
      .PMP_IN_TLB_EN      (1'b1),
      .TLB_SETS           (CORE_TLB_SETS),
      .TLB_WAYS           (CORE_TLB_WAYS)
  ) u_itlb (
      .clk                (clk),
      .rst                (rst),
      .xl_req_valid_i     ((cvm_active_c || v31_smt_itlb_owner_w) ? cvm_itlb_req_valid_c : itlb_xl_req_valid),
      .xl_req_ready_o     (itlb_xl_req_ready),
      .xl_va_i            ((cvm_active_c || v31_smt_itlb_owner_w) ? cvm_itlb_req_va_c    : fetch_xl_va_c),
      .xl_kind_i          (2'd2),                 // KIND_FETCH
      .xl_priv_i          (csr_priv),
      .xl_satp_mode_i     (csr_satp[63:60]),
      .xl_satp_ppn_i      (csr_satp[43:0]),
      .xl_satp_asid_i     (csr_satp[59:44]),
      .xl_v_i             (csr_v_xl),
      .xl_vsatp_mode_i    (csr_vsatp[63:60]),
      .xl_vsatp_ppn_i     (csr_vsatp[43:0]),
      .xl_hgatp_mode_i    (csr_hgatp[63:60]),
      .xl_hgatp_ppn_i     (csr_hgatp[43:0]),
      .xl_vs_sum_i        (csr_vsstatus[18]),
      .xl_vs_mxr_i        (csr_vsstatus[19]),
      .xl_sum_i           (o_csr_mstatus[18]),
      .xl_mxr_i           (o_csr_mstatus[19]),
      .xl_pbmte_i         (h_pbmte_s),
      .xl_vs_pbmte_i      (h_pbmte_vs),
      .xl_cancel_i        ((cvm_active_c || v31_smt_itlb_owner_w) ? cvm_itlb_cancel_c    : fetch_xl_cancel_c),
      .xl_rsp_valid_o     (itlb_xl_rsp_valid),
      .xl_rsp_ready_i     (itlb_xl_rsp_ready),
      .xl_pa_o            (itlb_xl_pa),
      .xl_fault_o         (itlb_xl_fault),
      .xl_cause_o         (itlb_xl_cause),
      .xl_tval_o          (itlb_unused_tval),
      .xl_perms_o         (itlb_unused_perms),
      .xl_attr_o          (itlb_unused_attr),
      .xl_pbmt_o          (itlb_xl_pbmt),
      .xl_bare_o          (itlb_unused_bare),
      .xl_guest_o         (itlb_xl_guest),
      .xl_htval_o         (itlb_xl_htval),
      .xl_htinst_o        (itlb_xl_htinst),
      .sfence_valid_i     (tlb_sfence_valid),
      .sfence_va_i        (tlb_sfence_va),
      .sfence_has_va_i    (sys_sfence_has_va_q),
      .sfence_asid_i      (tlb_sfence_asid),
      .sfence_has_asid_i  (sys_sfence_has_asid_q),
      .satp_write_i       (tlb_satp_write),
      .pte_req_valid_o    (iptw_mem_req_raw),
      .pte_req_ready_i    (iptw_mem_ready_raw),
      .pte_req_we_o       (iptw_mem_we),
      .pte_req_addr_o     (iptw_mem_addr),
      .pte_req_wdata_o    (iptw_mem_wdata),
      .pte_req_wstrb_o    (iptw_mem_wstrb),
      .pte_rsp_valid_i     (iptw_mem_rsp_valid || iptw_pmp_fault_rsp_q || iptw_cas_abort_rsp_q),
      .pte_rsp_ready_o     (iptw_mem_rsp_ready),
      .pte_rsp_rdata_i     ((iptw_pmp_fault_rsp_q || iptw_cas_abort_rsp_q) ? 64'd0 : iptw_mem_rdata),
      .pte_rsp_fault_i     (iptw_cas_abort_rsp_q ? 1'b0 : (iptw_mem_fault || iptw_pmp_fault_rsp_q)),
      .pte_rsp_cas_abort_i (iptw_cas_abort_rsp_q),
      .o_busy             (itlb_busy),
      .o_hit              (itlb_leg_hit_raw_w),
      .o_hit_pa           (itlb_hit_pa),
      .o_hit_pbmt         (itlb_hit_pbmt),
      .o_hit_ctr          (o_itlb_hit_ctr),
      .o_miss_ctr         (itlb_unused_miss_ctr),
      .o_perm_fault_ctr   (itlb_unused_perm_fault_ctr),
      .o_install_ctr      (o_itlb_install_ctr),
      .o_evict_ctr        (itlb_unused_evict_ctr),
      .o_stale_ctr        (itlb_unused_stale_ctr),
      .o_sfence_ctr       (o_itlb_sfence_ctr),
      .o_satp_flush_ctr   (itlb_unused_satp_flush_ctr),
      .o_cancel_ctr       (itlb_unused_cancel_ctr),
      .o_gen              (itlb_unused_gen),
      .o_walk_ctr         (itlb_unused_walk_ctr),
      .o_leaf_ctr         (itlb_unused_leaf_ctr),
      .o_fault_ctr        (itlb_unused_fault_ctr),
      .o_ad_fault_ctr     (itlb_unused_ad_fault_ctr),
      .o_walk_cancel_ctr  (itlb_unused_walk_cancel_ctr),
      .probe_valid_i      (1'b0),
      .probe_va_i         (64'd0),
      .probe_priv_i       (2'd0),
      .probe_satp_mode_i  (4'd0),
      .probe_satp_asid_i  (16'd0),
      .probe_sum_i        (1'b0),
      .probe_mxr_i        (1'b0),
      .probe_pbmte_i      (1'b0),
      .probe_hit_o        (uc_itlb_unused_probe_hit),
      .probe_pa_o         (uc_itlb_unused_probe_pa),
      .probe_perm_ok_o    (uc_itlb_unused_probe_perm_ok),
      .probe_a_ok_o       (uc_itlb_unused_probe_a_ok),
      .probe_pbmt_o       (uc_itlb_unused_probe_pbmt),
      .pg16k_en_i         (pg16k_eff_c),
      .pmp_active_i       (fe_lbuf_pmp_any_en_c),
      .pmp_csr_flush_i    (csr_pmp_or_sec_we_c),
      .pmp_fill_valid_i   (itlb_pmp_fill_valid_c),
      .pmp_fill_base_uni_i(!pmp_smepmp_active_c && pmp_shared_base_uni_w),
      .pmp_fill_sup_uni_i (!pmp_smepmp_active_c && pmp_shared_sup_uni_w),
      .pmp_fill_rwx_i     (pmp_shared_raw_rwx_w),
      .pmp_fill_locked_i  (pmp_shared_locked_w),
      .pmp_fill_matched_i (pmp_shared_matched_w),
      .xl_hgatp_vmid_i       (csr_hgatp[57:44]),
      .xl_vsatp_asid_i       (csr_vsatp[59:44]),
      .xl_tid_i              (1'b0),
      .tid_tag_en_i          (CORE_NUM_THREADS > 1),
      .tid_flush_valid_i     (1'b0),
      .tid_flush_id_i        (1'b0),
      .hfence_vvma_valid_i   (tlb_hfence_vvma_valid),
      .hfence_vvma_va_i      (tlb_sfence_va),
      .hfence_vvma_has_va_i  (sys_sfence_has_va_q),
      .hfence_vvma_asid_i    (tlb_sfence_asid),
      .hfence_vvma_has_asid_i(sys_sfence_has_asid_q),
      .hfence_vvma_vmid_i    (csr_hgatp[57:44]),
      .hfence_gvma_valid_i   (tlb_hfence_gvma_valid),
      .hfence_gvma_gpa_i     ({tlb_sfence_va[61:0], 2'b00}),
      .hfence_gvma_has_gpa_i (sys_sfence_has_va_q),
      .hfence_gvma_vmid_i    (sys_src2_q[13:0]),
      .hfence_gvma_has_vmid_i(sys_sfence_has_asid_q),
      .pg16k_split_en_i      (pg16k_split_en_c),
      .hs_pg16k_en_i         (hs_pg16k_eff_c),
      .vs_pg16k_en_i         (vs_pg16k_eff_c),
      .g_pg16k_en_i          (g_pg16k_eff_c),
      .adue_en_i             (csr_menvcfg[61]),
      .vs_adue_en_i          (csr_menvcfg[61] && csr_henvcfg[61]),
      .svvptc_en_i           (1'b1),
      .sse_en_i              (ENABLE_W22_CSRS && csr_menvcfg[3]),
      .vs_sse_en_i           (ENABLE_W22_CSRS && csr_menvcfg[3] && csr_henvcfg[3]),
      .probe_v_i             (1'b0),
      .probe_vmid_i          (14'd0),
      .probe_tid_i           (1'b0),
      .hptw_guest_fmt_i      (csr_hptw_guest_fmt)
  );
    end
  endgenerate


  // ==========================================================================
  // 14b. Physical memory protection (I-044)
  // ==========================================================================
  // One unit, two questions per cycle. The entries and their WARL/lock rules
  // live in mosaic_pmp; this section states only what an access *is* -- which
  // privilege it executes at and whether it reads or writes -- and what a refusal
  // means on each side.
  //
  // The effective privilege comes from mstatus: "When MPRV=1, load and store
  // memory addresses are translated and protected ... as though the current
  // privilege mode were set to MPP", and it applies to loads and stores only
  // ("Instruction address-translation and protection are unaffected by the
  // setting of MPRV"), which is why the fetch query is given the current mode.
  //
  // The class of the access is the specification's, not a guess: "Attempting to
  // execute a load or load-reserved instruction ... without read permissions
  // raises a load access-fault exception. Attempting to execute a store,
  // store-conditional, or AMO instruction ... without write permissions raises a
  // store access-fault exception". Those five instruction forms are exactly the
  // five this endpoint carries, and the same predicate the endpoint uses to pick
  // the cause (we || is_amo || is_sc) picks the class here.
  // A cache-block operation's `size` is the operation, not a byte count: the
  // block it operates on is a whole cache line, which does not fit this port's
  // four bits, so the PMP question is asked of the eight bytes that contain the
  // effective address. That is the permitted answer when a block's PMP bits are
  // not uniform across it (cmo.adoc norm:cbo_rsv makes that UNSPECIFIED), and it
  // is exact whenever the block lies inside one entry -- the ordinary case. The
  // access is store-class (`lsu_req_w_c` below), which is what makes the refusal
  // a store access fault, as norm:cbm_unperm_fault / norm:cbz_unperm_fault
  // require.
  logic [2:0] ser_req_addr_lo_c;
  assign ser_req_addr_lo_c = ser_req.base[2:0] + ser_req.imm[2:0];
  assign lsu_req_bytes_c   = ser_req.size[2] ? 4'd8
                           : (ser_out_pa_hi_v_c
                              ? (4'd8 - {1'b0, ser_req_addr_lo_c})
                              : 4'(mosaic_uop_pkg::size_bytes(ser_req.size)));
  assign lsu_req_w_c     = ser_req.we | ser_req.is_amo | ser_req.is_sc;
  assign lsu_req_r_c     = ~lsu_req_w_c;
  assign eff_priv_c      = ((csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_M) &&
                            (o_csr_mstatus[17] == 1'b1))
                           ? o_csr_mstatus[12:11] : csr_priv;

  assign ep_pmp_deny_c = ser_req_valid && !pmp_data_allow;

  // --------------------------------------------------- store-commit PMP check
  // D5. The endpoint's refusal is a fact about a transaction; the ISA's store
  // access fault is a fact about the *instruction*, and it is precise only if
  // the store has not retired when it is taken. So the permission question is
  // asked here, in the cycle the ROB is about to authorise the store, when the
  // CSR state that answers it is committed: `req_priv` is `eff_priv_c`, the same
  // MPRV-adjusted privilege the endpoint uses, and the entries are the
  // committed ones because every older instruction -- including any PMP CSR
  // write -- has retired.
  //
  // The address and size are the store queue's own view of the entry at the
  // authorisation watermark, the same `base + imm` and size the retire event
  // publishes; the check cannot describe a different access from the one that
  // would reach memory. The questions are asked of the PMP unit's store-commit
  // port, which is separate from the endpoint's data port because a younger
  // load can be using that one in the same cycle.
  //
  // Only the head store can authorise. It is the first unauthorised SQ entry
  // at the watermark; every younger store is held before retirement and gets
  // this same translation/PMP service once it becomes head.
  logic first_store_c;
  assign first_store_c = ret_req[0] && rob_head_valid[0] && rob_head_ready[0] &&
                         desc_is_store[0] && sq_pay0_ready;

  assign st_chk_pmp_deny_c = st_chk_en_c &&
                             ((st_chk_lane_c != 2'd0) || (store_env_verdict_c == 0)) &&
                             !pmp_store_allow0_c && !st_want_cur_c &&
                             !st_chk_pmp_need_c && !st_xl_fault_cur_c;
`ifdef MOSAIC_PMP_MUTANT_STORE_DENY_NOT_TAKEN
  // NEGATIVE CONTROL for D5: the commit-path check is removed, so a store is
  // authorised on its retirement exactly as it was before the fix and the
  // endpoint's post-retirement refusal is counted and dropped. The store then
  // retires and the program's trailing instruction is what traps -- the defect
  // the fix exists to remove. CASE=privilege.permission_matrix's
  // `s-store-deny-w` must fail on it.
  assign store0_pmp_deny_c = 1'b0;
`else
  // Lane 0's store, refused. With paging on, the check runs on the translated
  // physical address (`pmp_store_addr0_c` on the store-commit port below) and it
  // is suppressed while the translation is unresolved or has itself faulted: a
  // page fault is decided by the translation, not by the PMP.
  assign store0_pmp_deny_c = first_store_c && st_lane0_active_c &&
                             st_chk_pmp_deny_c && !store0_xl_fault_c;
`endif

  // The trap the commit path takes: the lane-0 store's own exception, at its
  // own PC (the trap controller's synchronous epc is the ROB head) with the
  // access address as tval. It is latched only when no other trap is being
  // decided in the same cycle, so an interrupt at the same boundary wins and the
  // store is simply re-fetched and checked again after the handler returns.
  assign store_pmp_trap_now    = (store0_pmp_deny_c || store0_xl_fault_now) &&
                                 !trap_decision && !cvm_smc_replay_pend_w &&
                                 !fus_defuse_st_arm_c && !fus_defuse_store_q;
  assign store_pmp_trap_addr_c = store_env_verdict_c != 0 ? 64'd0
                               : ((st_xpg_match_c && (!store0_xl_fault_c || st_r0_fault_q))
                                  ? st_chk_va1_c : sq_pay0_addr);

  // ===========================================================================
  // Wave 20A: PMP-in-TLB + 4-entry Bare Page-Uniform PMP Micro-Cache +
  //           P0-NEW-2 (PTW/IPTW PMP check) + P0-NEW-1 (VecLSU MMU+PMP) +
  //           Single Shared 16-entry PMP Comparator (-125 kGE / +75 MHz SS)
  // ===========================================================================
  // core_pmp_pfn / core_pmp_cross_base_page / core_next_base_page imported from mosaic_core_internal_pkg

  function automatic logic core_pmp_perm_allow(
      input logic       matched,
      input logic       locked,
      input logic [2:0] rwx,
      input logic       req_r,
      input logic       req_w,
      input logic       req_x,
      input logic [1:0] priv
  );
    logic perm_ok_v;
    perm_ok_v = (!req_r || rwx[0]) && (!req_w || rwx[1]) && (!req_x || rwx[2]);
    if (!CORE_HAS_PMP) begin
      core_pmp_perm_allow = 1'b1;
    end else begin
`ifdef MOSAIC_PMP_MUTANT_M_MODE_ENFORCED
      core_pmp_perm_allow = matched && perm_ok_v;
`else
      if (!matched)                                core_pmp_perm_allow = (priv == mosaic_csr_pkg::MOSAIC_PRIV_M);
      else if (!locked && (priv == mosaic_csr_pkg::MOSAIC_PRIV_M)) core_pmp_perm_allow = 1'b1;
      else                                         core_pmp_perm_allow = perm_ok_v;
`endif
    end
  endfunction

`ifdef MOSAIC_PMP_MUTANT_M_MODE_ENFORCED
  localparam bit CORE_PMP_M_ENF = 1'b1;
`else
  localparam bit CORE_PMP_M_ENF = 1'b0;
`endif
  assign pmp_table_active_c = CORE_HAS_PMP && (fe_lbuf_pmp_any_en_c || CORE_PMP_M_ENF);

  // 4-entry Bare-mode / Physical Page-Uniform PMP Micro-Cache (flushed on CSR write)
  logic [3:0]  pmp_uc_valid_q, pmp_uc_m_q, pmp_uc_l_q;
  logic [43:0] pmp_uc_pfn_q [0:3];
  logic [2:0]  pmp_uc_rwx_q [0:3];
  logic [1:0]  pmp_uc_rr_q;

  function automatic logic [5:0] core_pmp_uc_lookup(
      input logic [63:0]              addr,
      input logic [3:0]               bytes,
      input logic                     pg16k,
      input logic [3:0]               uc_valid,
      input logic [43:0]              uc_pfn0,
      input logic [43:0]              uc_pfn1,
      input logic [43:0]              uc_pfn2,
      input logic [43:0]              uc_pfn3,
      input logic [2:0]               uc_rwx0,
      input logic [2:0]               uc_rwx1,
      input logic [2:0]               uc_rwx2,
      input logic [2:0]               uc_rwx3,
      input logic [3:0]               uc_m,
      input logic [3:0]               uc_l
  );
    logic [43:0] pfn_v;
    logic        cross_v;
    pfn_v   = core_pmp_pfn(addr, pg16k);
    cross_v = (addr[63:56] != 8'd0) || core_pmp_cross_base_page(addr, bytes, pg16k);
    core_pmp_uc_lookup = 6'd0;
    if (!cross_v) begin
      if (uc_valid[0] && (uc_pfn0 == pfn_v))      core_pmp_uc_lookup = {1'b1, uc_rwx0, uc_m[0], uc_l[0]};
      else if (uc_valid[1] && (uc_pfn1 == pfn_v)) core_pmp_uc_lookup = {1'b1, uc_rwx1, uc_m[1], uc_l[1]};
      else if (uc_valid[2] && (uc_pfn2 == pfn_v)) core_pmp_uc_lookup = {1'b1, uc_rwx2, uc_m[2], uc_l[2]};
      else if (uc_valid[3] && (uc_pfn3 == pfn_v)) core_pmp_uc_lookup = {1'b1, uc_rwx3, uc_m[3], uc_l[3]};
    end
  endfunction

  // D-TLB & I-TLB walk PMP-fill completion bypass
  assign dtlb_eff_pmp_c = dtlb_walk_pmp_valid_q ? dtlb_walk_pmp_q : tlb_unused_perms;
  assign itlb_eff_pmp_c = itlb_walk_pmp_valid_q ? itlb_walk_pmp_q : itlb_unused_perms;

  // Phase 1D u_mmu_v31 PMP-in-TLB micro-cache lookup (combined with shared u_pmp
  // cold-fill arbitration below so every page-uniform 4K/16K PTW install populates
  // PMP-in-TLB directly on its fill cycle; non-uniform/superpage/Smepmp fall through
  // to canonical shared u_pmp).
  logic [5:0] mmu_v31_pmp_uc_c;
  logic       mmu_v31_pmp_base_pg_c;
  assign mmu_v31_pmp_base_pg_c  = pg16k_pmp_eff_c ? (mmu_v31_ptw_pg_sz_for_pmp == 3'd1)
                                                  : (mmu_v31_ptw_pg_sz_for_pmp == 3'd0);
  assign mmu_v31_pmp_uc_c       = core_pmp_uc_lookup(
                                      mmu_v31_ptw_pa_for_pmp, 4'd8, pg16k_pmp_eff_c,
                                      pmp_uc_valid_q, pmp_uc_pfn_q[0], pmp_uc_pfn_q[1],
                                      pmp_uc_pfn_q[2], pmp_uc_pfn_q[3],
                                      pmp_uc_rwx_q[0], pmp_uc_rwx_q[1],
                                      pmp_uc_rwx_q[2], pmp_uc_rwx_q[3],
                                      pmp_uc_m_q, pmp_uc_l_q);

  // ---------------------------------------------------------------------------
  // P0-NEW-2: D-PTW & I-PTW implicit PTE read PMP check (`PRIV_S`, 8B, R=1)
  // ---------------------------------------------------------------------------
  logic       ptw_pmp_ok_q, ptw_pmp_deny_q, ptw_pmp_need_c;
  logic       iptw_pmp_ok_q, iptw_pmp_deny_q, iptw_pmp_need_c;
  logic [5:0] ptw_uc_res_c, iptw_uc_res_c;
  logic       ptw_uc_allow_c, iptw_uc_allow_c;
  logic       ptw_allow_now_c, ptw_deny_now_c;
  logic       iptw_allow_now_c, iptw_deny_now_c;

  logic ptw_pmp_w_c, iptw_pmp_w_c;
  assign ptw_pmp_w_c    = ptw_mem_we || ptw_is_cas_c;
  assign iptw_pmp_w_c   = iptw_mem_we || iptw_is_cas_c;
  assign ptw_uc_res_c   = core_pmp_uc_lookup(ptw_mem_addr, 4'd8, pg16k_pmp_eff_c,
                              pmp_uc_valid_q, pmp_uc_pfn_q[0], pmp_uc_pfn_q[1], pmp_uc_pfn_q[2], pmp_uc_pfn_q[3],
                              pmp_uc_rwx_q[0], pmp_uc_rwx_q[1], pmp_uc_rwx_q[2], pmp_uc_rwx_q[3],
                              pmp_uc_m_q, pmp_uc_l_q);
  assign ptw_uc_allow_c = core_pmp_perm_allow(ptw_uc_res_c[1], ptw_uc_res_c[0], ptw_uc_res_c[4:2],
                              !ptw_pmp_w_c, ptw_pmp_w_c, 1'b0, mosaic_csr_pkg::MOSAIC_PRIV_S);
  assign ptw_allow_now_c = !CORE_HAS_PMP ||
                           (pmp_table_active_c && ((ptw_uc_res_c[5] && ptw_uc_allow_c) || ptw_pmp_ok_q));
  assign ptw_deny_now_c  = CORE_HAS_PMP &&
                           (!pmp_table_active_c || (ptw_uc_res_c[5] && !ptw_uc_allow_c) || ptw_pmp_deny_q);
  assign ptw_pmp_need_c  = ptw_mem_req_raw && !ptw_allow_now_c && !ptw_deny_now_c && !ptw_pmp_fault_rsp_q;
  assign iptw_uc_res_c   = core_pmp_uc_lookup(iptw_mem_addr, 4'd8, pg16k_pmp_eff_c,
                               pmp_uc_valid_q, pmp_uc_pfn_q[0], pmp_uc_pfn_q[1], pmp_uc_pfn_q[2], pmp_uc_pfn_q[3],
                               pmp_uc_rwx_q[0], pmp_uc_rwx_q[1], pmp_uc_rwx_q[2], pmp_uc_rwx_q[3],
                               pmp_uc_m_q, pmp_uc_l_q);
  assign iptw_uc_allow_c = core_pmp_perm_allow(iptw_uc_res_c[1], iptw_uc_res_c[0], iptw_uc_res_c[4:2],
                               !iptw_pmp_w_c, iptw_pmp_w_c, 1'b0, mosaic_csr_pkg::MOSAIC_PRIV_S);
  assign iptw_allow_now_c = !CORE_HAS_PMP ||
                            (pmp_table_active_c && ((iptw_uc_res_c[5] && iptw_uc_allow_c) || iptw_pmp_ok_q));
  assign iptw_deny_now_c  = CORE_HAS_PMP &&
                            (!pmp_table_active_c || (iptw_uc_res_c[5] && !iptw_uc_allow_c) || iptw_pmp_deny_q);
  assign iptw_pmp_need_c  = iptw_mem_req_raw && !iptw_allow_now_c && !iptw_deny_now_c && !iptw_pmp_fault_rsp_q;

  // Wave 23 (P0-1): Coherent Dirty-L1D + Store-Drain Fence before PTW / IPTW (`Svadu`) dmem beats.
  // Guarantees cached `sd` updates to PTEs and sibling PTEs on the same 64B line are always
  // flushed cleanly to memory before a PTW/IPTW read or Svadu A/D writeback touches `dmem`.
  assign ptw_raw_dmem_want_c = (ptw_mem_req_raw && ptw_allow_now_c) ||
                               (iptw_mem_req_raw && iptw_allow_now_c);
  assign ptw_st_draining_c   = sq_drain_valid || sq_inflight ||
                               (st_fifo_cnt_q != {CORE_SQ_CNT_W{1'b0}}) ||
                               (CORE_WCB_ACT_EN && wcb_busy_c);
  assign ptw_dc_hold_c       = ptw_st_draining_c || dcache_flush ||
                               (cache_en_i && dcache_has_dirty_q);

  always_ff @(posedge clk) begin : p_ptw_dc_coh_ff
    if (rst) begin
      dcache_has_dirty_q <= 1'b0;
      ptw_dc_flushing_q  <= 1'b0;
    end else begin
      if (cache_en_i && dc_cpu_req_valid && dc_cpu_req_ready &&
          (dc_cpu_req.we || dc_cpu_req.amo || dc_cpu_req.size[2])) begin
        dcache_has_dirty_q <= 1'b1;
      end else if (dcache_flush_complete_c) begin
        dcache_has_dirty_q <= 1'b0;
      end

      if (ptw_dc_flushing_q) begin
        if (dcache_flush_complete_c) ptw_dc_flushing_q <= 1'b0;
      end else if (cache_en_i && ptw_raw_dmem_want_c && !ptw_st_draining_c &&
                   dcache_has_dirty_q && !dcache_flush) begin
        ptw_dc_flushing_q <= 1'b1;
      end
    end
  end

  logic ptw_hold_eff_c, iptw_hold_eff_c;
  assign ptw_hold_eff_c     = ptw_dc_hold_c && (ptw_cas_lock_q != 2'd1);
  assign iptw_hold_eff_c    = ptw_dc_hold_c && (ptw_cas_lock_q != 2'd2);
  assign ptw_mem_req_valid  = ptw_mem_req_raw && ptw_allow_now_c && !ptw_hold_eff_c;
  assign ptw_mem_ready_raw  = ptw_allow_now_c ? (ptw_mem_req_ready && !ptw_hold_eff_c)
                            : (ptw_deny_now_c ? !ptw_pmp_fault_rsp_q : 1'b0);
  assign iptw_mem_req_valid = iptw_mem_req_raw && iptw_allow_now_c && !iptw_hold_eff_c;
  assign iptw_mem_ready_raw = iptw_allow_now_c ? (iptw_mem_req_ready && !iptw_hold_eff_c)
                            : (iptw_deny_now_c ? !iptw_pmp_fault_rsp_q : 1'b0);

  // ---------------------------------------------------------------------------
  // P0-NEW-1: RVV-LSU Virtual Address Translation + PMP Check (`g_vec_mmu`)
  // ---------------------------------------------------------------------------
  logic        vec_pmp_need_c, vec_pmp_grant_c;
  logic [63:0] vec_pmp_addr_c;
  logic [3:0]  vec_pmp_bytes_c;

  generate
    if (VEC_ENABLE) begin : g_vec_mmu
      localparam logic [1:0] VXL_IDLE  = 2'd0;
      localparam logic [1:0] VXL_TLB   = 2'd1;
      localparam logic [1:0] VXL_PMP   = 2'd2;
      localparam logic [1:0] VXL_ISSUE = 2'd3;

      logic [1:0]  vxl_state_q;
      logic        vxl_tlb_wait_q;
      logic [63:3] vxl_pa_q;
      logic [1:0]  vxl_pbmt_q;
      logic        vec_tlc_valid_q, vec_tlc_we_q, vec_tlc_pmp_v_q, vec_tlc_pmp_allow_q;
      logic [35:0] vec_tlc_vpn_q;
      logic [43:0] vec_tlc_ppn_q;
      logic [1:0]  vec_tlc_pbmt_q;
      logic [2:0]  vec_first_lane_c;
      logic [3:0]  vec_elem_bytes_c;
      logic [63:0] vec_elem_va_c;
      logic        vec_xl_need_c, vec_pmp_chk_c, vec_bypass_fast_c, vec_drain_idle_c;
      logic        vec_tlc_hit_c;
      logic [63:3] vec_tlc_pa_c;
      logic [5:0]  vec_bare_uc_c;
      logic        vec_bare_uc_allow_c;

      always_comb begin
        vec_first_lane_c = 3'd0;
        vec_elem_bytes_c = 4'd0;
        for (int unsigned b = 0; b < 8; b++) begin
          if (vec_mem_req_wmask[b]) vec_elem_bytes_c = vec_elem_bytes_c + 4'd1;
        end
        for (int b = 7; b >= 0; b--) begin
          if (vec_mem_req_wmask[b]) vec_first_lane_c = 3'(b);
        end
        if (vec_elem_bytes_c == 4'd0) vec_elem_bytes_c = 4'd1;
        vec_elem_va_c = {vec_lsu_mreq_va[63:3], vec_first_lane_c};
      end

      assign vec_xl_need_c     = xlate_active_c || data_v_xl;
      assign vec_pmp_chk_c     = CORE_HAS_PMP &&
                                 (pmp_table_active_c || (eff_priv_c != mosaic_csr_pkg::MOSAIC_PRIV_M));
      assign vec_bypass_fast_c = !vec_xl_need_c && !vec_pmp_chk_c &&
                                 (vxl_state_q == VXL_IDLE) && !vec_xl_fault_rsp_q;
      assign vec_drain_idle_c  = !vec_dc_inflight_q && (mem_owner_q != MEM_OWN_VEC);

      assign vec_tlc_hit_c = vec_tlc_valid_q && (vec_tlc_we_q == vec_mem_req_we) &&
                             !data_v_xl &&
                             (csr_satp[63:60] != 4'd10) &&
                             (csr_hptw_guest_fmt == 2'd0) &&
                             (csr_hptw_cfg[2:0] == 3'd0) &&
                             (csr_hptw_cfg[9:8] == 2'd0) &&
                             (pg16k_pmp_eff_c ? (vec_tlc_vpn_q[35:2] == vec_elem_va_c[47:14])
                                              : (vec_tlc_vpn_q       == vec_elem_va_c[47:12])) &&
                             (vec_xl_need_c && ((csr_satp[63:60] == 4'd9)
                                ? (vec_elem_va_c[63:48] == {16{vec_elem_va_c[47]}})
                                : (vec_elem_va_c[63:39] == {25{vec_elem_va_c[38]}})));
      assign vec_tlc_pa_c  = pg16k_pmp_eff_c ? {8'd0, vec_tlc_ppn_q[43:2], vec_elem_va_c[13:3]}
                                             : {8'd0, vec_tlc_ppn_q,       vec_elem_va_c[11:3]};

      assign vec_bare_uc_c = core_pmp_uc_lookup(vec_elem_va_c, vec_elem_bytes_c, pg16k_pmp_eff_c,
                                 pmp_uc_valid_q, pmp_uc_pfn_q[0], pmp_uc_pfn_q[1], pmp_uc_pfn_q[2], pmp_uc_pfn_q[3],
                                 pmp_uc_rwx_q[0], pmp_uc_rwx_q[1], pmp_uc_rwx_q[2], pmp_uc_rwx_q[3],
                                 pmp_uc_m_q, pmp_uc_l_q);
      assign vec_bare_uc_allow_c = core_pmp_perm_allow(vec_bare_uc_c[1], vec_bare_uc_c[0], vec_bare_uc_c[4:2],
                                       !vec_mem_req_we, vec_mem_req_we, 1'b0, eff_priv_c);

      assign vec_xl_req_valid_c = (vxl_state_q == VXL_TLB) && !vxl_tlb_wait_q;
      assign vec_xl_va_c        = vec_elem_va_c;
      assign vec_xl_kind_c      = vec_mem_req_we ? 2'd1 : 2'd0;
      assign vec_xl_pbmt_c      = vec_bypass_fast_c ? 2'd0 : vxl_pbmt_q;
      assign vec_xl_busy_c      = (vxl_state_q != VXL_IDLE) || vec_xl_fault_rsp_q;
      assign vec_pmp_need_c     = (vxl_state_q == VXL_PMP);
      assign vec_pmp_addr_c     = {vxl_pa_q[63:3], vec_first_lane_c};
      assign vec_pmp_bytes_c    = vec_elem_bytes_c;

      assign vec_mem_req_valid  = vec_bypass_fast_c ? vec_lsu_mreq_valid
                                                    : (vxl_state_q == VXL_ISSUE);
      assign vec_mem_req_addr   = vec_bypass_fast_c ? vec_lsu_mreq_va
                                                    : {vxl_pa_q[63:3], 3'b000};

      logic vxl_fault_ack_c;
      always_comb begin
        vxl_fault_ack_c = 1'b0;
        if (!vec_bypass_fast_c && !redirect_valid && vec_lsu_mreq_valid && !vec_xl_fault_rsp_q) begin
          if ((vxl_state_q == VXL_IDLE) && vec_drain_idle_c && !vec_rst_stop) begin
            if (!vec_xl_need_c && vec_pmp_chk_c && !pmp_table_active_c &&
                (eff_priv_c != mosaic_csr_pkg::MOSAIC_PRIV_M)) begin
              vxl_fault_ack_c = 1'b1;
            end else if (!vec_xl_need_c && pmp_table_active_c &&
                         vec_bare_uc_c[5] && !vec_bare_uc_allow_c) begin
              vxl_fault_ack_c = 1'b1;
            end else if (vec_xl_need_c && vec_tlc_hit_c && vec_tlc_pmp_v_q && !vec_tlc_pmp_allow_q) begin
              vxl_fault_ack_c = 1'b1;
            end
          end else if ((vxl_state_q == VXL_TLB) && vxl_tlb_wait_q &&
                       ptw_xl_rsp_valid && ptw_xl_rsp_ready && (ptw_owner_q == 2'd2)) begin
            if (ptw_xl_fault || cfi_ord_store_ss_fault_c ||
                (dtlb_eff_pmp_c[3] && !core_pmp_cross_base_page(vec_elem_va_c, vec_elem_bytes_c, pg16k_pmp_eff_c) &&
                 !dtlb_eff_pmp_c[2])) begin
              vxl_fault_ack_c = 1'b1;
            end
          end else if ((vxl_state_q == VXL_PMP) && vec_pmp_grant_c && !pmp_shared_allow_w) begin
            vxl_fault_ack_c = 1'b1;
          end
        end
      end

      assign vec_lsu_mreq_ready = vec_bypass_fast_c ? vec_mem_req_ready
                                : ((vxl_state_q == VXL_ISSUE) ? vec_mem_req_ready : vxl_fault_ack_c);

      always_ff @(posedge clk) begin
        if (rst) begin
          vxl_state_q          <= VXL_IDLE;
          vxl_tlb_wait_q       <= 1'b0;
          vxl_pa_q             <= 61'd0;
          vxl_pbmt_q           <= 2'd0;
          vec_tlc_valid_q      <= 1'b0;
          vec_tlc_we_q         <= 1'b0;
          vec_tlc_pmp_v_q      <= 1'b0;
          vec_tlc_pmp_allow_q  <= 1'b0;
          vec_tlc_vpn_q        <= 36'd0;
          vec_tlc_ppn_q        <= 44'd0;
          vec_tlc_pbmt_q       <= 2'd0;
          vec_fault_va_valid_q <= 1'b0;
          vec_fault_va_q       <= 64'd0;
          vec_xl_fault_rsp_q   <= 1'b0;
          vec_xl_fault_code_q  <= 4'd0;
          vec_xl_fault_elem_q  <= 7'd0;
          vec_xl_fault_field_q <= 4'd0;
        end else begin
          vec_xl_fault_rsp_q <= 1'b0;
          if (vec_launch_unit || redirect_valid) begin
            if (vec_launch_unit) vec_fault_va_valid_q <= 1'b0;
          end
          if (redirect_valid || tlb_satp_write || tlb_sfence_valid ||
              tlb_hfence_vvma_valid || tlb_hfence_gvma_valid ||
              (csr_vsatp != csr_vsatp_prev_q) || (csr_hgatp != csr_hgatp_prev_q) ||
              csr_pmp_or_sec_we_c || vec_launch_unit || (pg16k_cfg_c != pg16k_cfg_prev_q)) begin
            vec_tlc_valid_q <= 1'b0;
          end
          if (redirect_valid || !vec_lsu_busy) begin
            vxl_state_q    <= VXL_IDLE;
            vxl_tlb_wait_q <= 1'b0;
          end else begin
            case (vxl_state_q)
              VXL_IDLE: begin
                vxl_tlb_wait_q <= 1'b0;
                if (!vec_bypass_fast_c && vec_lsu_mreq_valid && !vec_xl_fault_rsp_q &&
                    vec_drain_idle_c && !vec_rst_stop) begin
                  if (vxl_fault_ack_c) begin
                    vec_xl_fault_rsp_q   <= 1'b1;
                    vec_xl_fault_code_q  <= 4'd2;
                    vec_xl_fault_elem_q  <= vec_mem_req_elem;
                    vec_xl_fault_field_q <= vec_mem_req_field;
                    vec_fault_va_valid_q <= 1'b1;
                    vec_fault_va_q       <= vec_elem_va_c;
                  end else if (vec_xl_need_c) begin
                    if (vec_tlc_hit_c) begin
                      vxl_pa_q   <= vec_tlc_pa_c;
                      vxl_pbmt_q <= vec_tlc_pbmt_q;
                      if (vec_tlc_pmp_v_q && !core_pmp_cross_base_page(vec_elem_va_c, vec_elem_bytes_c, pg16k_pmp_eff_c)) begin
                        vxl_state_q <= VXL_ISSUE;
                      end else begin
                        vxl_state_q <= VXL_PMP;
                      end
                    end else begin
                      vxl_state_q <= VXL_TLB;
                    end
                  end else begin
                    vxl_pa_q   <= vec_elem_va_c[63:3];
                    vxl_pbmt_q <= 2'd0;
                    if (!pmp_table_active_c || vec_bare_uc_c[5]) begin
                      vxl_state_q <= VXL_ISSUE;
                    end else begin
                      vxl_state_q <= VXL_PMP;
                    end
                  end
                end
              end
              VXL_TLB: begin
                if (csr_pmp_or_sec_we_c) begin
                  vxl_tlb_wait_q <= 1'b0;
                  vxl_state_q    <= VXL_IDLE;
                end else if (!vxl_tlb_wait_q) begin
                  if (vec_xl_req_accepted_c) vxl_tlb_wait_q <= 1'b1;
                end else if (ptw_xl_rsp_valid && ptw_xl_rsp_ready && (ptw_owner_q == 2'd2)) begin
                  vxl_tlb_wait_q <= 1'b0;
                  if (ptw_xl_fault || cfi_ord_store_ss_fault_c) begin
                    vec_xl_fault_rsp_q   <= 1'b1;
                    vec_xl_fault_code_q  <= (cfi_ord_store_ss_fault_c ||
                                             (ptw_xl_cause == 4'd13) || (ptw_xl_cause == 4'd15)) ? 4'd1 : 4'd2;
                    vec_xl_fault_elem_q  <= vec_mem_req_elem;
                    vec_xl_fault_field_q <= vec_mem_req_field;
                    vec_fault_va_valid_q <= 1'b1;
                    vec_fault_va_q       <= vec_elem_va_c;
                    vxl_state_q          <= VXL_IDLE;
                  end else begin
                    vxl_pa_q            <= ptw_xl_pa[63:3];
                    vxl_pbmt_q          <= ptw_xl_pbmt;
                    if (!data_v_xl) begin
                      vec_tlc_valid_q     <= 1'b1;
                      vec_tlc_we_q        <= vec_mem_req_we;
                      vec_tlc_vpn_q       <= vec_elem_va_c[47:12];
                      vec_tlc_ppn_q       <= ptw_xl_pa[55:12];
                      vec_tlc_pbmt_q      <= ptw_xl_pbmt;
                      vec_tlc_pmp_v_q     <= dtlb_eff_pmp_c[3];
                      vec_tlc_pmp_allow_q <= dtlb_eff_pmp_c[2];
                    end
                    if (dtlb_eff_pmp_c[3] && !core_pmp_cross_base_page(vec_elem_va_c, vec_elem_bytes_c, pg16k_pmp_eff_c)) begin
                      if (dtlb_eff_pmp_c[2]) begin
                        vxl_state_q <= VXL_ISSUE;
                      end else begin
                        vec_xl_fault_rsp_q   <= 1'b1;
                        vec_xl_fault_code_q  <= 4'd2;
                        vec_xl_fault_elem_q  <= vec_mem_req_elem;
                        vec_xl_fault_field_q <= vec_mem_req_field;
                        vec_fault_va_valid_q <= 1'b1;
                        vec_fault_va_q       <= vec_elem_va_c;
                        vxl_state_q          <= VXL_IDLE;
                      end
                    end else begin
                      vxl_state_q <= VXL_PMP;
                    end
                  end
                end
              end
              VXL_PMP: begin
                if (csr_pmp_or_sec_we_c) begin
                  vxl_state_q <= VXL_IDLE;
                end else if (vec_pmp_grant_c) begin
                  if (pmp_shared_allow_w) begin
                    vxl_state_q <= VXL_ISSUE;
                  end else begin
                    vec_xl_fault_rsp_q   <= 1'b1;
                    vec_xl_fault_code_q  <= 4'd2;
                    vec_xl_fault_elem_q  <= vec_mem_req_elem;
                    vec_xl_fault_field_q <= vec_mem_req_field;
                    vec_fault_va_valid_q <= 1'b1;
                    vec_fault_va_q       <= vec_elem_va_c;
                    vxl_state_q          <= VXL_IDLE;
                  end
                end
              end
              VXL_ISSUE: begin
                if (vec_mem_req_ready) begin
                  vxl_state_q <= VXL_IDLE;
                end
              end
              default: vxl_state_q <= VXL_IDLE;
            endcase
          end
        end
      end
    end else begin : g_no_vec_mmu
      assign vec_mem_req_valid    = 1'b0;
      assign vec_mem_req_addr     = 64'd0;
      assign vec_lsu_mreq_ready   = 1'b0;
      assign vec_xl_pbmt_c        = 2'd0;
      assign vec_xl_req_valid_c   = 1'b0;
      assign vec_xl_va_c          = 64'd0;
      assign vec_xl_kind_c        = 2'd0;
      assign vec_xl_busy_c        = 1'b0;
      assign vec_pmp_need_c       = 1'b0;
      assign vec_pmp_addr_c       = 64'd0;
      assign vec_pmp_bytes_c      = 4'd1;
      assign vec_fault_va_valid_q = 1'b0;
      assign vec_fault_va_q       = 64'd0;
      assign vec_xl_fault_rsp_q   = 1'b0;
      assign vec_xl_fault_code_q  = 4'd0;
      assign vec_xl_fault_elem_q  = 7'd0;
      assign vec_xl_fault_field_q = 4'd0;
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_no_vec_mmu;
      assign unused_no_vec_mmu = vec_lsu_mreq_valid ^ (^vec_lsu_mreq_va) ^
                                 vec_xl_req_accepted_c ^ vec_pmp_grant_c;
      /* verilator lint_on UNUSEDSIGNAL */
    end
  endgenerate

  // ---------------------------------------------------------------------------
  // Fast-hit + 1-cycle registered slow-path resolution for Store-Commit,
  // `amocas.q` hi-64b, LSU Endpoint, Tile-L0/NB-L1D, and Fetch
  // ---------------------------------------------------------------------------
  logic [1:0]  st0_priv_c, ep_priv_c;
  logic        ep_req_x_c;
  assign st0_priv_c = h_store_c ? h_guest_priv : eff_priv_c;
  assign ep_req_x_c = !ser_req.we && h_guest_mem[ser_req.id.rob_index] &&
                      h_exec_mem[ser_req.id.rob_index];
  assign ep_priv_c  = (!ser_req.we && h_guest_mem[ser_req.id.rob_index])
                    ? h_guest_priv : eff_priv_c;

  // 1. Store-Commit (`pmp_store_allow0_c`, `st0_pmp_wait_c`)
  logic        st0_res_valid_q, st0_res_allow_q, st0_res_m_q, st0_res_l_q;
  logic [63:0] st0_res_addr_q;
  logic [3:0]  st0_res_bytes_q;
  logic [1:0]  st0_res_priv_q;
  logic [5:0]  st0_uc_c;
  logic        st0_uc_allow_c, st0_tlb_hit_c, st0_res_match_c;
  logic        st0_pmp_need_c, st0_pmp_matched_c, st0_pmp_locked_c;

  assign pmp_store_addr_eff_c  = st_pa_cur_c;
  assign pmp_store_bytes_eff_c = st_pmp_bytes_cur_c;

  assign st0_uc_c = core_pmp_uc_lookup(pmp_store_addr_eff_c, pmp_store_bytes_eff_c, pg16k_pmp_eff_c,
                        pmp_uc_valid_q, pmp_uc_pfn_q[0], pmp_uc_pfn_q[1], pmp_uc_pfn_q[2], pmp_uc_pfn_q[3],
                        pmp_uc_rwx_q[0], pmp_uc_rwx_q[1], pmp_uc_rwx_q[2], pmp_uc_rwx_q[3],
                        pmp_uc_m_q, pmp_uc_l_q);
  assign st0_uc_allow_c  = core_pmp_perm_allow(st0_uc_c[1], st0_uc_c[0], st0_uc_c[4:2],
                               1'b0, 1'b1, 1'b0, st0_priv_c);
  logic [3:0] st0_tlb_pmp_c;
  assign st0_tlb_pmp_c   = (st_xpg_match_c ? st_r0_match_hi_c : st_r0_match_lo_c)
                         ? st_r0_pmp_q
                         : (st_udtlb_hit_c ? udtlb_st0_pmp_c : 4'd0);
  assign st0_tlb_hit_c   = st_chk_en_c && st_hit_cur_c &&
                           st0_tlb_pmp_c[3] &&
                           !pmp_smepmp_active_c &&
                           !core_pmp_cross_base_page(pmp_store_addr_eff_c, pmp_store_bytes_eff_c, pg16k_pmp_eff_c);
  assign st0_res_match_c = st0_res_valid_q && (st0_res_addr_q == pmp_store_addr_eff_c) &&
                           (st0_res_bytes_q == pmp_store_bytes_eff_c) && (st0_res_priv_q == st0_priv_c);
`ifdef MOSAIC_PMP_MUTANT_STORE_COMMIT_UNGATED
  assign st0_pmp_wait_c     = 1'b0;
  assign pmp_store_allow0_c = 1'b1;
  assign st0_pmp_matched_c  = 1'b0;
  assign st0_pmp_locked_c   = 1'b0;
  assign st_chk_pmp_need_c  = 1'b0;
  assign st0_pmp_need_c     = 1'b0;
`else
  assign st_chk_pmp_need_c = pmp_table_active_c && st_chk_en_c &&
                             ((st_chk_lane_c != 2'd0) || (store_env_verdict_c == 0)) &&
                             !st_want_cur_c && !st_xl_fault_cur_c &&
                             !st0_tlb_hit_c && !st0_uc_c[5] && !st0_res_match_c;
  assign st0_pmp_need_c    = st_lane0_active_c && st_chk_pmp_need_c;
  assign st0_pmp_wait_c    = st0_pmp_need_c;
  assign pmp_store_allow0_c = !CORE_HAS_PMP ? 1'b1
                            : !pmp_table_active_c ? (st0_priv_c == mosaic_csr_pkg::MOSAIC_PRIV_M)
                            : st0_tlb_hit_c ? st0_tlb_pmp_c[2]
                            : st0_uc_c[5] ? st0_uc_allow_c
                            : st0_res_match_c ? st0_res_allow_q : 1'b0;
  assign st0_pmp_matched_c  = !pmp_table_active_c ? 1'b0
                            : st0_tlb_hit_c ? st0_tlb_pmp_c[1]
                            : st0_uc_c[5] ? st0_uc_c[1]
                            : st0_res_match_c ? st0_res_m_q : 1'b0;
  assign st0_pmp_locked_c   = !pmp_table_active_c ? 1'b0
                            : st0_tlb_hit_c ? st0_tlb_pmp_c[0]
                            : st0_uc_c[5] ? st0_uc_c[0]
                            : st0_res_match_c ? st0_res_l_q : 1'b0;
`endif

  // 2. `amocas.q` hi-64b & UC preview (`uc_pmp_allow_c`, `cas_hi_pmp_wait_c`)
  logic [63:0] cas_hi_addr_c;
  logic [5:0]  cas_hi_uc_c, uc_prev_uc_c;
  logic        cas_hi_uc_allow_c, uc_prev_uc_allow_c;
  logic        cas_hi_res_valid_q, cas_hi_res_allow_q;
  logic [63:0] cas_hi_res_addr_q;
  logic [1:0]  cas_hi_res_priv_q;
  logic        cas_hi_res_match_c, cas_hi_pmp_need_c;

  assign cas_hi_addr_c = ser_hold_q.base + ser_hold_q.imm + 64'd8;
  assign cas_hi_uc_c   = core_pmp_uc_lookup(cas_hi_addr_c, 4'd8, pg16k_pmp_eff_c,
                             pmp_uc_valid_q, pmp_uc_pfn_q[0], pmp_uc_pfn_q[1], pmp_uc_pfn_q[2], pmp_uc_pfn_q[3],
                             pmp_uc_rwx_q[0], pmp_uc_rwx_q[1], pmp_uc_rwx_q[2], pmp_uc_rwx_q[3],
                             pmp_uc_m_q, pmp_uc_l_q);
  assign cas_hi_uc_allow_c = core_pmp_perm_allow(cas_hi_uc_c[1], cas_hi_uc_c[0], cas_hi_uc_c[4:2],
                                 1'b0, 1'b1, 1'b0, eff_priv_c);
  assign cas_hi_res_match_c = cas_hi_res_valid_q && (cas_hi_res_addr_q == cas_hi_addr_c) &&
                              (cas_hi_res_priv_q == eff_priv_c);
  assign cas_hi_pmp_need_c  = (cas_q_prep_q == 2'd2) && pmp_table_active_c &&
                              !cas_hi_uc_c[5] && !cas_hi_res_match_c;
  assign cas_hi_pmp_wait_c  = cas_hi_pmp_need_c;

  assign uc_prev_uc_c = core_pmp_uc_lookup(uc_pmp_probe_pa_c, 4'd8, pg16k_pmp_eff_c,
                            pmp_uc_valid_q, pmp_uc_pfn_q[0], pmp_uc_pfn_q[1], pmp_uc_pfn_q[2], pmp_uc_pfn_q[3],
                            pmp_uc_rwx_q[0], pmp_uc_rwx_q[1], pmp_uc_rwx_q[2], pmp_uc_rwx_q[3],
                            pmp_uc_m_q, pmp_uc_l_q);
  assign uc_prev_uc_allow_c = core_pmp_perm_allow(uc_prev_uc_c[1], uc_prev_uc_c[0], uc_prev_uc_c[4:2],
                                  1'b0, 1'b1, 1'b0, eff_priv_c);
  /* verilator lint_off UNUSEDSIGNAL */
  logic                          uc_prev_uc_read_allow_c;
  /* verilator lint_on UNUSEDSIGNAL */
  assign uc_prev_uc_read_allow_c = core_pmp_perm_allow(uc_prev_uc_c[1], uc_prev_uc_c[0], uc_prev_uc_c[4:2],
                                       1'b1, 1'b0, 1'b0, eff_priv_c);
  assign uc_pmp_read_allow_c = !CORE_HAS_PMP ? 1'b1
                             : !pmp_table_active_c ? (eff_priv_c == mosaic_csr_pkg::MOSAIC_PRIV_M)
                             : (uc_prev_uc_c[5] && uc_prev_uc_read_allow_c);
  assign uc_pmp_allow_c = !CORE_HAS_PMP ? 1'b1
                        : !pmp_table_active_c ? (eff_priv_c == mosaic_csr_pkg::MOSAIC_PRIV_M)
                        : (cas_q_prep_q == 2'd2)
                          ? (cas_hi_uc_c[5] ? cas_hi_uc_allow_c : (cas_hi_res_match_c ? cas_hi_res_allow_q : 1'b0))
                          : (uc_prev_uc_c[5] && uc_prev_uc_allow_c);

  // 3. LSU Endpoint (`pmp_data_allow`, `pmp_data_matched`, `pmp_data_locked`, `ep_pmp_wait_c`)
  logic [3:0]  ep_tlb_pmp_c;
  logic        ep_tlb_hit_c;
  logic [5:0]  ep_uc_c;
  logic        ep_uc_allow_c;
  logic        ep_res_valid_q, ep_res_allow_q, ep_res_m_q, ep_res_l_q;
  logic [63:0] ep_res_addr_q;
  logic [3:0]  ep_res_bytes_q;
  logic [4:0]  ep_res_attr_q, ep_req_attr_c;
  logic        ep_res_match_c, ep_pmp_need_c;

  assign l0_eff_tlb_pmp_c = lq_udtlb_hit_c ? udtlb_ld0_pmp_c : (!lq_bypass_c ? lq_hold_pmp_q : 4'd0);

  assign ep_tlb_pmp_c = ser_hold_valid_q ? ser_hold_pmp_q
                      : (!sq_drain_sel_c ? l0_eff_tlb_pmp_c : 4'd0);
  assign ep_tlb_hit_c = ep_tlb_pmp_c[3] && !ep_req_x_c && !pmp_smepmp_active_c &&
                        !core_pmp_cross_base_page(lsu_req_addr_c, lsu_req_bytes_c, pg16k_pmp_eff_c);
  assign ep_uc_c      = core_pmp_uc_lookup(lsu_req_addr_c, lsu_req_bytes_c, pg16k_pmp_eff_c,
                            pmp_uc_valid_q, pmp_uc_pfn_q[0], pmp_uc_pfn_q[1], pmp_uc_pfn_q[2], pmp_uc_pfn_q[3],
                            pmp_uc_rwx_q[0], pmp_uc_rwx_q[1], pmp_uc_rwx_q[2], pmp_uc_rwx_q[3],
                            pmp_uc_m_q, pmp_uc_l_q);
  assign ep_uc_allow_c  = core_pmp_perm_allow(ep_uc_c[1], ep_uc_c[0], ep_uc_c[4:2],
                              lsu_req_r_c, lsu_req_w_c, ep_req_x_c, ep_priv_c);
  assign ep_req_attr_c  = {lsu_req_r_c, lsu_req_w_c, ep_req_x_c, ep_priv_c};
  assign ep_res_match_c = ep_res_valid_q && (ep_res_addr_q == lsu_req_addr_c) &&
                          (ep_res_bytes_q == lsu_req_bytes_c) && (ep_res_attr_q == ep_req_attr_c);
  assign ep_pmp_need_c  = ser_req_valid && pmp_table_active_c &&
                          !ep_tlb_hit_c && !ep_uc_c[5] && !ep_res_match_c;
  assign ep_pmp_wait_c  = ep_pmp_need_c;
  assign pmp_data_allow   = !CORE_HAS_PMP ? 1'b1
                          : !pmp_table_active_c ? (ep_priv_c == mosaic_csr_pkg::MOSAIC_PRIV_M)
                          : ep_tlb_hit_c ? ep_tlb_pmp_c[2]
                          : ep_uc_c[5] ? ep_uc_allow_c
                          : ep_res_match_c ? ep_res_allow_q : 1'b0;
  assign pmp_data_matched = !pmp_table_active_c ? 1'b0
                          : ep_tlb_hit_c ? ep_tlb_pmp_c[1]
                          : ep_uc_c[5] ? ep_uc_c[1]
                          : ep_res_match_c ? ep_res_m_q : 1'b0;
  assign pmp_data_locked  = !pmp_table_active_c ? 1'b0
                          : ep_tlb_hit_c ? ep_tlb_pmp_c[0]
                          : ep_uc_c[5] ? ep_uc_c[0]
                          : ep_res_match_c ? ep_res_l_q : 1'b0;

  // 4. Tile-L0 & NB-L1D Port-0 Fast Load (`uc_l0_pmp_allow`)
  logic [3:0] l0_bytes_c;
  logic [5:0] l0_uc_c;
  logic       l0_uc_allow_c, l0_tlb_hit_c;
  assign l0_bytes_c    = 4'd1 << lq_tx_req.size[1:0];
  assign l0_tlb_hit_c  = l0_eff_tlb_pmp_c[3] && !pmp_smepmp_active_c &&
                         !h_guest_mem[lq_tx_req.id.rob_index] &&
                         !core_pmp_cross_base_page(uc_l0_pa_c, l0_bytes_c, pg16k_pmp_eff_c);
  assign l0_uc_c       = core_pmp_uc_lookup(uc_l0_pa_c, l0_bytes_c, pg16k_pmp_eff_c,
                             pmp_uc_valid_q, pmp_uc_pfn_q[0], pmp_uc_pfn_q[1], pmp_uc_pfn_q[2], pmp_uc_pfn_q[3],
                             pmp_uc_rwx_q[0], pmp_uc_rwx_q[1], pmp_uc_rwx_q[2], pmp_uc_rwx_q[3],
                             pmp_uc_m_q, pmp_uc_l_q);
  assign l0_uc_allow_c = core_pmp_perm_allow(l0_uc_c[1], l0_uc_c[0], l0_uc_c[4:2],
                             1'b1, 1'b0, 1'b0, eff_priv_c);
  assign uc_l0_pmp_allow = !CORE_HAS_PMP ? 1'b1
                         : !pmp_table_active_c ? (eff_priv_c == mosaic_csr_pkg::MOSAIC_PRIV_M)
                         : l0_tlb_hit_c ? l0_eff_tlb_pmp_c[2]
                         : (l0_uc_c[5] && l0_uc_allow_c);

  // 5. Fetch (`pmp_fetch_allow`, `pmp_fetch_matched`, `pmp_fetch_locked`,
  //           `pmp_f2_allow`, `pmp_f2_lane_allow_c`, `fetch_pmp_page_uni_c`, `fetch_pmp_wait_c`)
  logic [3:0]  fe_f1_bytes_req_c;
  logic        fe_xl_resolved_c, fe_tlb_fast_hit_c, fe_tlb_rdy_hit_c;
  logic [5:0]  fe_uc_c;
  logic        fe_uc_allow_c, fe_fast_uni_c;
  logic        fe_res_valid_q, fe_res_allow_q, fe_res_m_q, fe_res_l_q;
  logic [63:0] fe_res_pa_q;
  logic [3:0]  fe_res_bytes_q;
  logic [1:0]  fe_res_priv_q;
  logic        fe_f2_valid_q, fe_f2_allow_q;
  logic [63:0] fe_f2_pa_q;
  logic [1:0]  fe_f2_priv_q;
  logic        fe_res_match_c, fe_need_f2_c, fe_f2_match_c;
  logic        fe_pmp_f1_need_c, fe_pmp_f2_need_c;

  assign fe_f1_bytes_req_c = fe_fast_fetch_en_i ? fe_pmp_f1_bytes_c : 4'd4;
  assign fe_xl_resolved_c  = (!fetch_xlate_active_c && (fetch_xl_state_q == FX_IDLE)) ||
                             ( fetch_xlate_active_c &&
                               (((fetch_xl_state_q == FX_READY) && fetch_xl_match_c) ||
                                ((fetch_xl_state_q == FX_IDLE) && itlb_hit_c)));
  assign fe_tlb_fast_hit_c = fetch_xlate_active_c && (fetch_xl_state_q == FX_IDLE) && itlb_hit_c &&
                             (!HIER_MMU_V31_EN || (mmu_v31_i_comb_pmp_known && mmu_v31_i_comb_pmp_allow)) &&
                             !pmp_smepmp_active_c &&
                             !core_pmp_cross_base_page(fetch_xl_pa_c, fe_f1_bytes_req_c, pg16k_pmp_eff_c);
  assign fe_tlb_rdy_hit_c  = fetch_xlate_active_c && (fetch_xl_state_q == FX_READY) &&
                             fetch_xl_match_c && fetch_xl_pmp_q[3] && !pmp_smepmp_active_c &&
                             !core_pmp_cross_base_page(fetch_xl_pa_c, fe_f1_bytes_req_c, pg16k_pmp_eff_c);
  assign fe_uc_c           = core_pmp_uc_lookup(fetch_xl_pa_c, fe_f1_bytes_req_c, pg16k_pmp_eff_c,
                                 pmp_uc_valid_q, pmp_uc_pfn_q[0], pmp_uc_pfn_q[1], pmp_uc_pfn_q[2], pmp_uc_pfn_q[3],
                                 pmp_uc_rwx_q[0], pmp_uc_rwx_q[1], pmp_uc_rwx_q[2], pmp_uc_rwx_q[3],
                                 pmp_uc_m_q, pmp_uc_l_q);
  assign fe_uc_allow_c     = core_pmp_perm_allow(fe_uc_c[1], fe_uc_c[0], fe_uc_c[4:2],
                                 1'b0, 1'b0, 1'b1, csr_priv);
  assign fe_fast_uni_c     = !CORE_HAS_PMP || !pmp_table_active_c ||
                             fe_tlb_fast_hit_c || fe_tlb_rdy_hit_c || fe_uc_c[5];
  assign fetch_pmp_page_uni_c = fe_fast_uni_c;

  assign fe_res_match_c = fe_res_valid_q && (fe_res_pa_q == fetch_xl_pa_c) &&
                          (fe_res_bytes_q == fe_f1_bytes_req_c) && (fe_res_priv_q == csr_priv);
  assign fe_need_f2_c   = fe_fast_fetch_en_i && !fe_cross_pg_q && (fe_p_off0_c == 6'd62) &&
                          (fetch_pc_q[11:0] < 12'hFFE) && fe_p_cur_hit_c &&
                          fe_p_cur_wmask_c[fe_p_w0_c] && !fe_p_lo_rvc_c;
  assign fe_f2_match_c  = fe_f2_valid_q && (fe_f2_pa_q == pmp_f2_req_addr_c) &&
                          (fe_f2_priv_q == csr_priv);

  assign fe_pmp_f1_need_c = want_imem_req && fe_xl_resolved_c && !fe_fast_uni_c && !fe_res_match_c;
  assign fe_pmp_f2_need_c = want_imem_req && fe_xl_resolved_c && !fe_fast_uni_c &&
                            fe_res_match_c && fe_res_allow_q && fe_need_f2_c && !fe_f2_match_c;
  assign fetch_pmp_wait_c = fe_pmp_f1_need_c || fe_pmp_f2_need_c;

  assign pmp_fetch_allow   = !CORE_HAS_PMP ? 1'b1
                           : !pmp_table_active_c ? (csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_M)
                           : fe_tlb_fast_hit_c ? 1'b1
                           : fe_tlb_rdy_hit_c ? fetch_xl_pmp_q[2]
                           : fe_uc_c[5] ? fe_uc_allow_c
                           : fe_res_match_c ? fe_res_allow_q : 1'b0;
  assign pmp_fetch_matched = !pmp_table_active_c ? 1'b0
                           : fe_tlb_fast_hit_c ? 1'b1
                           : fe_tlb_rdy_hit_c ? fetch_xl_pmp_q[1]
                           : fe_uc_c[5] ? fe_uc_c[1]
                           : fe_res_match_c ? fe_res_m_q : 1'b0;
  assign pmp_fetch_locked  = !pmp_table_active_c ? 1'b0
                           : fe_tlb_fast_hit_c ? 1'b0
                           : fe_tlb_rdy_hit_c ? fetch_xl_pmp_q[0]
                           : fe_uc_c[5] ? fe_uc_c[0]
                           : fe_res_match_c ? fe_res_l_q : 1'b0;
  assign pmp_f2_allow      = fe_fast_uni_c ? pmp_fetch_allow
                           : (fe_f2_match_c ? fe_f2_allow_q : 1'b0);
  assign pmp_f2_lane_allow_c = fe_fast_uni_c && pmp_fetch_allow;

  // ---------------------------------------------------------------------------
  // Single Shared 16-entry PMP Arbiter
  // Priority: D-PTW > D-TLB-fill > I-PTW > I-TLB-fill > Store0 > CAS-hi > LSU-EP > VecLSU > CFI > Fetch
  // ---------------------------------------------------------------------------
  logic        dtlb_fill_want_c, itlb_fill_want_c;
  logic        pmp_gnt_ptw_c, pmp_gnt_dtlb_c, pmp_gnt_iptw_c, pmp_gnt_itlb_c;
  logic        pmp_gnt_st0_c, pmp_gnt_cas_c, pmp_gnt_ep_c, pmp_gnt_vec_c;
  logic        pmp_gnt_fe1_c, pmp_gnt_fe2_c, pmp_arb_valid_c;
  logic [63:0] pmp_mux_addr_c;
  logic [3:0]  pmp_mux_bytes_c;
  logic        pmp_mux_r_c, pmp_mux_w_c, pmp_mux_x_c;
  logic [1:0]  pmp_mux_priv_c, pmp_mux_sup_lvl_c;
  logic        pmp_raw_r_w, pmp_raw_w_w, pmp_raw_x_w;
  logic        pmp_cnt_data_matched_c, pmp_cnt_data_deny_c, pmp_cnt_data_locked_c, pmp_cnt_fetch_deny_c;
  logic        unused_pmp_f2_l0_w;

  assign dtlb_fill_want_c = HIER_MMU_V31_EN
                          ? (CORE_HAS_PMP && fe_lbuf_pmp_any_en_c && !pmp_smepmp_active_c &&
                             mmu_v31_ptw_pmp_valid && mmu_v31_pmp_base_pg_c && !mmu_v31_pmp_uc_c[5] &&
                             (mmu_v31_ptw_pa_for_pmp[63:56] == 8'd0))
                          : (CORE_HAS_PMP && fe_lbuf_pmp_any_en_c &&
                             ptw_xl_rsp_valid && tlb_unused_attr[2]);
  assign itlb_fill_want_c = !HIER_MMU_V31_EN && CORE_HAS_PMP && fe_lbuf_pmp_any_en_c &&
                            itlb_xl_rsp_valid && itlb_unused_attr[2];

  assign lq_pmp_hi_need_c  = (lq_stg_state_q == LS_PMP_HI);
  assign lq_pmp_hi_bytes_c = 4'(mosaic_uop_pkg::size_bytes(lq_hold_q.size)) -
                             (4'd8 - {1'b0, lq_hold_tval_q[2:0]});

  always_comb begin
    pmp_gnt_ptw_c     = 1'b0;
    pmp_gnt_dtlb_c    = 1'b0;
    pmp_gnt_iptw_c    = 1'b0;
    pmp_gnt_itlb_c    = 1'b0;
    pmp_gnt_st0_c     = 1'b0;
    pmp_gnt_cas_c     = 1'b0;
    pmp_gnt_ep_c      = 1'b0;
    pmp_gnt_lq_hi_c   = 1'b0;
    pmp_gnt_vec_c     = 1'b0;
    pmp_gnt_cfi_c     = 1'b0;
    pmp_gnt_fe1_c     = 1'b0;
    pmp_gnt_fe2_c     = 1'b0;
    pmp_gnt_cvm_c     = 1'b0;
    pmp_mux_addr_c    = lsu_req_addr_c;
    pmp_mux_bytes_c   = lsu_req_bytes_c;
    pmp_mux_r_c       = lsu_req_r_c;
    pmp_mux_w_c       = lsu_req_w_c;
    pmp_mux_x_c       = ep_req_x_c;
    pmp_mux_priv_c    = ep_priv_c;
    pmp_mux_sup_lvl_c = 2'd0;

    if (ptw_pmp_need_c) begin
      pmp_gnt_ptw_c   = 1'b1;
      pmp_mux_addr_c  = ptw_mem_addr;
      pmp_mux_bytes_c = 4'd8;
      pmp_mux_r_c     = !ptw_pmp_w_c;
      pmp_mux_w_c     = ptw_pmp_w_c;
      pmp_mux_x_c     = 1'b0;
      pmp_mux_priv_c  = mosaic_csr_pkg::MOSAIC_PRIV_S;
    end else if (dtlb_fill_want_c) begin
      pmp_gnt_dtlb_c    = 1'b1;
      pmp_mux_addr_c    = HIER_MMU_V31_EN
                        ? {mmu_v31_ptw_pa_for_pmp[63:14], pg16k_pmp_eff_c ? 2'b00 : mmu_v31_ptw_pa_for_pmp[13:12], 12'd0}
                        : {ptw_xl_pa[63:14], pg16k_pmp_eff_c ? 2'b00 : ptw_xl_pa[13:12], 12'd0};
      pmp_mux_bytes_c   = 4'd8;
      pmp_mux_r_c       = (ptw_xl_perm_kind_c == 2'd0);
      pmp_mux_w_c       = (ptw_xl_kind == 2'd1);
      pmp_mux_x_c       = (ptw_xl_perm_kind_c == 2'd2);
      pmp_mux_priv_c    = ptw_xl_priv;
      pmp_mux_sup_lvl_c = tlb_unused_attr[1:0];
    end else if (iptw_pmp_need_c) begin
      pmp_gnt_iptw_c  = 1'b1;
      pmp_mux_addr_c  = iptw_mem_addr;
      pmp_mux_bytes_c = 4'd8;
      pmp_mux_r_c     = !iptw_pmp_w_c;
      pmp_mux_w_c     = iptw_pmp_w_c;
      pmp_mux_x_c     = 1'b0;
      pmp_mux_priv_c  = mosaic_csr_pkg::MOSAIC_PRIV_S;
    end else if (itlb_fill_want_c) begin
      pmp_gnt_itlb_c    = 1'b1;
      pmp_mux_addr_c    = {itlb_xl_pa[63:14], pg16k_pmp_eff_c ? 2'b00 : itlb_xl_pa[13:12], 12'd0};
      pmp_mux_bytes_c   = 4'd8;
      pmp_mux_r_c       = 1'b0;
      pmp_mux_w_c       = 1'b0;
      pmp_mux_x_c       = 1'b1;
      pmp_mux_priv_c    = csr_priv;
      pmp_mux_sup_lvl_c = itlb_unused_attr[1:0];
    end else if (st_chk_pmp_need_c) begin
      pmp_gnt_st0_c   = 1'b1;
      pmp_mux_addr_c  = pmp_store_addr_eff_c;
      pmp_mux_bytes_c = pmp_store_bytes_eff_c;
      pmp_mux_r_c     = 1'b0;
      pmp_mux_w_c     = 1'b1;
      pmp_mux_x_c     = 1'b0;
      pmp_mux_priv_c  = st0_priv_c;
    end else if (cas_hi_pmp_need_c) begin
      pmp_gnt_cas_c   = 1'b1;
      pmp_mux_addr_c  = cas_hi_addr_c;
      pmp_mux_bytes_c = 4'd8;
      pmp_mux_r_c     = 1'b0;
      pmp_mux_w_c     = 1'b1;
      pmp_mux_x_c     = 1'b0;
      pmp_mux_priv_c  = eff_priv_c;
    end else if (ep_pmp_need_c) begin
      pmp_gnt_ep_c    = 1'b1;
      pmp_mux_addr_c  = lsu_req_addr_c;
      pmp_mux_bytes_c = lsu_req_bytes_c;
      pmp_mux_r_c     = lsu_req_r_c;
      pmp_mux_w_c     = lsu_req_w_c;
      pmp_mux_x_c     = ep_req_x_c;
      pmp_mux_priv_c  = ep_priv_c;
    end else if (lq_pmp_hi_need_c) begin
      pmp_gnt_lq_hi_c = 1'b1;
      pmp_mux_addr_c  = lq_hold_pa_hi_q;
      pmp_mux_bytes_c = lq_pmp_hi_bytes_c;
      pmp_mux_r_c     = !lq_exec_q;
      pmp_mux_w_c     = 1'b0;
      pmp_mux_x_c     = lq_exec_q;
      pmp_mux_priv_c  = lq_priv_q;
    end else if (vec_pmp_need_c) begin
      pmp_gnt_vec_c   = 1'b1;
      pmp_mux_addr_c  = vec_pmp_addr_c;
      pmp_mux_bytes_c = vec_pmp_bytes_c;
      pmp_mux_r_c     = !vec_mem_req_we;
      pmp_mux_w_c     = vec_mem_req_we;
      pmp_mux_x_c     = 1'b0;
      pmp_mux_priv_c  = eff_priv_c;
    end else if (cfi_pmp_need_c) begin
      pmp_gnt_cfi_c   = 1'b1;
      pmp_mux_addr_c  = cfi_mem_pa_q;
      pmp_mux_bytes_c = 4'd8;
      pmp_mux_r_c     = (cfi_mem_op_q != 2'd1);
      pmp_mux_w_c     = (cfi_mem_op_q != 2'd0);
      pmp_mux_x_c     = 1'b0;
      pmp_mux_priv_c  = eff_priv_c;
    end else if (fe_pmp_f1_need_c) begin
      pmp_gnt_fe1_c   = 1'b1;
      pmp_mux_addr_c  = fetch_xl_pa_c;
      pmp_mux_bytes_c = fe_f1_bytes_req_c;
      pmp_mux_r_c     = 1'b0;
      pmp_mux_w_c     = 1'b0;
      pmp_mux_x_c     = 1'b1;
      pmp_mux_priv_c  = csr_priv;
    end else if (fe_pmp_f2_need_c) begin
      pmp_gnt_fe2_c   = 1'b1;
      pmp_mux_addr_c  = pmp_f2_req_addr_c;
      pmp_mux_bytes_c = 4'd2;
      pmp_mux_r_c     = 1'b0;
      pmp_mux_w_c     = 1'b0;
      pmp_mux_x_c     = 1'b1;
      pmp_mux_priv_c  = csr_priv;
    end else if (cvm_pmp_need_c) begin
      pmp_gnt_cvm_c   = 1'b1;
      pmp_mux_addr_c  = cvm_pmp_addr_c;
      pmp_mux_bytes_c = cvm_pmp_bytes_c;
      pmp_mux_r_c     = 1'b0;
      pmp_mux_w_c     = 1'b0;
      pmp_mux_x_c     = 1'b1;
      pmp_mux_priv_c  = csr_priv;
    end
  end

  assign dtlb_pmp_fill_valid_c = pmp_gnt_dtlb_c;
  assign itlb_pmp_fill_valid_c = pmp_gnt_itlb_c;
  assign vec_pmp_grant_c       = pmp_gnt_vec_c;
  assign cfi_pmp_allow_c       = pmp_shared_allow_w;
  assign pmp_arb_valid_c       = pmp_gnt_ptw_c || pmp_gnt_dtlb_c || pmp_gnt_iptw_c ||
                                 pmp_gnt_itlb_c || pmp_gnt_st0_c || pmp_gnt_cas_c ||
                                 pmp_gnt_ep_c || pmp_gnt_lq_hi_c || pmp_gnt_vec_c || pmp_gnt_cfi_c ||
                                 pmp_gnt_fe1_c || pmp_gnt_fe2_c || pmp_gnt_cvm_c;
  assign pmp_shared_raw_rwx_w  = {pmp_raw_x_w, pmp_raw_w_w, pmp_raw_r_w};
  assign mmu_v31_pmp_fill_valid = HIER_MMU_V31_EN && CORE_HAS_PMP && fe_lbuf_pmp_any_en_c &&
                                  !pmp_smepmp_active_c && mmu_v31_pmp_base_pg_c &&
                                  (mmu_v31_pmp_uc_c[5] || (pmp_gnt_dtlb_c && pmp_shared_base_uni_w));
  assign mmu_v31_pmp_fill_rwx   = mmu_v31_pmp_uc_c[5] ? mmu_v31_pmp_uc_c[4:2] : pmp_shared_raw_rwx_w;
  assign mmu_v31_pmp_fill_m     = mmu_v31_pmp_uc_c[5] ? mmu_v31_pmp_uc_c[1]   : pmp_shared_matched_w;
  assign mmu_v31_pmp_fill_l     = mmu_v31_pmp_uc_c[5] ? mmu_v31_pmp_uc_c[0]   : pmp_shared_locked_w;

  always_ff @(posedge clk) begin
    if (rst || csr_pmp_or_sec_we_c || (pg16k_cfg_c != pg16k_cfg_prev_q)) begin
      pmp_uc_valid_q        <= 4'd0;
      pmp_uc_m_q            <= 4'd0;
      pmp_uc_l_q            <= 4'd0;
      pmp_uc_rr_q           <= 2'd0;
      for (int unsigned k = 0; k < 4; k++) begin
        pmp_uc_pfn_q[k] <= 44'd0;
        pmp_uc_rwx_q[k] <= 3'd0;
      end
      dtlb_walk_pmp_valid_q <= 1'b0;
      dtlb_walk_pmp_q       <= 4'd0;
      itlb_walk_pmp_valid_q <= 1'b0;
      itlb_walk_pmp_q       <= 4'd0;
      ptw_pmp_ok_q          <= 1'b0;
      ptw_pmp_deny_q        <= 1'b0;
      ptw_pmp_fault_rsp_q   <= 1'b0;
      iptw_pmp_ok_q         <= 1'b0;
      iptw_pmp_deny_q       <= 1'b0;
      iptw_pmp_fault_rsp_q  <= 1'b0;
      st0_res_valid_q       <= 1'b0;
      st0_res_allow_q       <= 1'b0;
      st0_res_m_q           <= 1'b0;
      st0_res_l_q           <= 1'b0;
      st0_res_addr_q        <= 64'd0;
      st0_res_bytes_q       <= 4'd0;
      st0_res_priv_q        <= 2'd0;
      cas_hi_res_valid_q    <= 1'b0;
      cas_hi_res_allow_q    <= 1'b0;
      cas_hi_res_addr_q     <= 64'd0;
      cas_hi_res_priv_q     <= 2'd0;
      ep_res_valid_q        <= 1'b0;
      ep_res_allow_q        <= 1'b0;
      ep_res_m_q            <= 1'b0;
      ep_res_l_q            <= 1'b0;
      ep_res_addr_q         <= 64'd0;
      ep_res_bytes_q        <= 4'd0;
      ep_res_attr_q         <= 5'd0;
      fe_res_valid_q        <= 1'b0;
      fe_res_allow_q        <= 1'b0;
      fe_res_m_q            <= 1'b0;
      fe_res_l_q            <= 1'b0;
      fe_res_pa_q           <= 64'd0;
      fe_res_bytes_q        <= 4'd0;
      fe_res_priv_q         <= 2'd0;
      fe_f2_valid_q         <= 1'b0;
      fe_f2_allow_q         <= 1'b0;
      fe_f2_pa_q            <= 64'd0;
      fe_f2_priv_q          <= 2'd0;
    end else begin
      ptw_pmp_fault_rsp_q  <= 1'b0;
      iptw_pmp_fault_rsp_q <= 1'b0;

      // Populate 4-entry Page-Uniform Micro-Cache whenever a base-uniform page is queried
      // (bypassed under Smepmp MML/MMWP so canonical u_pmp evaluates M-mode rules directly)
      if (!pmp_smepmp_active_c && pmp_arb_valid_c && pmp_shared_base_uni_w && (pmp_mux_addr_c[63:56] == 8'd0)) begin
        logic [43:0] fill_pfn_v;
        logic [1:0]  fill_way_v;
        logic        dup_v;
        fill_pfn_v = core_pmp_pfn(pmp_mux_addr_c, pg16k_pmp_eff_c);
        dup_v      = 1'b0;
        fill_way_v = pmp_uc_rr_q;
        for (int unsigned k = 0; k < 4; k++) begin
          if (pmp_uc_valid_q[k] && (pmp_uc_pfn_q[k] == fill_pfn_v)) begin
            dup_v      = 1'b1;
            fill_way_v = k[1:0];
          end
        end
        pmp_uc_valid_q[fill_way_v] <= 1'b1;
        pmp_uc_pfn_q[fill_way_v]   <= fill_pfn_v;
        pmp_uc_rwx_q[fill_way_v]   <= pmp_shared_raw_rwx_w;
        pmp_uc_m_q[fill_way_v]     <= pmp_shared_matched_w;
        pmp_uc_l_q[fill_way_v]     <= pmp_shared_locked_w;
        if (!dup_v) pmp_uc_rr_q <= pmp_uc_rr_q + 2'd1;
      end

      // D-TLB & I-TLB walk PMP-fill latches (legacy dual-TLB only)
      if (ptw_xl_cancel || (ptw_xl_rsp_valid && ptw_xl_rsp_ready)) begin
        dtlb_walk_pmp_valid_q <= 1'b0;
      end else if (!HIER_MMU_V31_EN && pmp_gnt_dtlb_c) begin
        dtlb_walk_pmp_valid_q <= 1'b1;
        dtlb_walk_pmp_q       <= (!pmp_smepmp_active_c && pmp_shared_base_uni_w)
                               ? {1'b1, pmp_shared_allow_w, pmp_shared_matched_w, pmp_shared_locked_w}
                               : 4'b0000;
      end

      if (fetch_xl_cancel_c || (itlb_xl_rsp_valid && itlb_xl_rsp_ready)) begin
        itlb_walk_pmp_valid_q <= 1'b0;
      end else if (!HIER_MMU_V31_EN && pmp_gnt_itlb_c) begin
        itlb_walk_pmp_valid_q <= 1'b1;
        itlb_walk_pmp_q       <= (!pmp_smepmp_active_c && pmp_shared_base_uni_w)
                               ? {1'b1, pmp_shared_allow_w, pmp_shared_matched_w, pmp_shared_locked_w}
                               : 4'b0000;
      end

      // D-PTW PMP gate
      if (!ptw_mem_req_raw) begin
        ptw_pmp_ok_q   <= 1'b0;
        ptw_pmp_deny_q <= 1'b0;
      end else if (ptw_mem_ready_raw) begin
        ptw_pmp_ok_q   <= 1'b0;
        ptw_pmp_deny_q <= 1'b0;
        if (ptw_deny_now_c) ptw_pmp_fault_rsp_q <= 1'b1;
      end else if (pmp_gnt_ptw_c) begin
        if (pmp_shared_allow_w) ptw_pmp_ok_q   <= 1'b1;
        else                    ptw_pmp_deny_q <= 1'b1;
      end

      // I-PTW PMP gate
      if (!iptw_mem_req_raw) begin
        iptw_pmp_ok_q   <= 1'b0;
        iptw_pmp_deny_q <= 1'b0;
      end else if (iptw_mem_ready_raw) begin
        iptw_pmp_ok_q   <= 1'b0;
        iptw_pmp_deny_q <= 1'b0;
        if (iptw_deny_now_c) iptw_pmp_fault_rsp_q <= 1'b1;
      end else if (pmp_gnt_iptw_c) begin
        if (pmp_shared_allow_w) iptw_pmp_ok_q   <= 1'b1;
        else                    iptw_pmp_deny_q <= 1'b1;
      end

      // Slow-path resolution registers
      if (pmp_gnt_st0_c) begin
        st0_res_valid_q <= 1'b1;
        st0_res_addr_q  <= pmp_store_addr_eff_c;
        st0_res_bytes_q <= pmp_store_bytes_eff_c;
        st0_res_priv_q  <= st0_priv_c;
        st0_res_allow_q <= pmp_shared_allow_w;
        st0_res_m_q     <= pmp_shared_matched_w;
        st0_res_l_q     <= pmp_shared_locked_w;
      end
      if (pmp_gnt_cas_c) begin
        cas_hi_res_valid_q <= 1'b1;
        cas_hi_res_addr_q  <= cas_hi_addr_c;
        cas_hi_res_priv_q  <= eff_priv_c;
        cas_hi_res_allow_q <= pmp_shared_allow_w;
      end
      if (pmp_gnt_ep_c) begin
        ep_res_valid_q <= 1'b1;
        ep_res_addr_q  <= lsu_req_addr_c;
        ep_res_bytes_q <= lsu_req_bytes_c;
        ep_res_attr_q  <= ep_req_attr_c;
        ep_res_allow_q <= pmp_shared_allow_w;
        ep_res_m_q     <= pmp_shared_matched_w;
        ep_res_l_q     <= pmp_shared_locked_w;
      end
      if (pmp_gnt_fe1_c) begin
        fe_res_valid_q <= 1'b1;
        fe_res_pa_q    <= fetch_xl_pa_c;
        fe_res_bytes_q <= fe_f1_bytes_req_c;
        fe_res_priv_q  <= csr_priv;
        fe_res_allow_q <= pmp_shared_allow_w;
        fe_res_m_q     <= pmp_shared_matched_w;
        fe_res_l_q     <= pmp_shared_locked_w;
      end
      if (pmp_gnt_fe2_c) begin
        fe_f2_valid_q <= 1'b1;
        fe_f2_pa_q    <= pmp_f2_req_addr_c;
        fe_f2_priv_q  <= csr_priv;
        fe_f2_allow_q <= pmp_shared_allow_w;
      end
    end
  end

  assign pmp_cnt_data_matched_c = (ser_req_valid && !ep_pmp_wait_c && pmp_data_matched) ||
                                  (first_store_c && desc_is_store[0] && !st_lane0_blocks_c &&
                                   !store0_xl_fault_c && st0_pmp_matched_c) ||
                                  (pmp_arb_valid_c && pmp_shared_matched_w);
  assign pmp_cnt_data_deny_c    = (ser_req_valid && !ep_pmp_wait_c && !pmp_data_allow) ||
                                  store0_pmp_deny_c ||
                                  ((pmp_gnt_ptw_c || pmp_gnt_iptw_c || pmp_gnt_lq_hi_c || pmp_gnt_vec_c || pmp_gnt_cfi_c) && !pmp_shared_allow_w);
  assign pmp_cnt_data_locked_c  = (ser_req_valid && !ep_pmp_wait_c && pmp_data_locked) ||
                                  (first_store_c && desc_is_store[0] && !st_lane0_blocks_c &&
                                   !store0_xl_fault_c && st0_pmp_locked_c) ||
                                  (pmp_arb_valid_c && pmp_shared_locked_w);
  assign pmp_cnt_fetch_deny_c   = fetch_pmp_deny_c ||
                                  (fe_fast_fetch_en_i && fe_pkt_push_fire_c &&
                                   fe_pkt_pmp_c[0] && !fe_q_xl_fault_seen_c) ||
                                  (pmp_gnt_cvm_c && !pmp_shared_allow_w);

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_pmp_l0_w;
  logic pmp_unused_legacy_inputs;
  assign pmp_unused_legacy_inputs = (^pmp_f2_req_bytes_c) ^ unused_pmp_f2_l0_w ^ unused_pmp_l0_w;
  /* verilator lint_on UNUSEDSIGNAL */

  mosaic_pmp u_pmp (
      .clk_i              (clk),
      .rst_i              (rst),
      .csr_addr_i         (csr_addr),
      .csr_rdata_o        (csr_pmp_rdata),
      .csr_we_i           (csr_pmp_we),
      .csr_wdata_i        (csr_pmp_wdata),
      .req_addr_i         (pmp_mux_addr_c),
      .req_bytes_i        (pmp_mux_bytes_c),
      .req_r_i            (pmp_mux_r_c),
      .req_w_i            (pmp_mux_w_c),
      .req_x_i            (pmp_mux_x_c),
      .req_priv_i         (pmp_mux_priv_c),
      .allow_o            (pmp_shared_allow_w),
      .matched_o          (pmp_shared_matched_w),
      .locked_o           (pmp_shared_locked_w),
      .f_req_addr_i       (64'd0),
      .f_req_bytes_i      (4'd4),
      .f_req_priv_i       (2'd0),
      .f_allow_o          (pmp_shared_base_uni_w),
      .f_matched_o        (pmp_shared_sup_uni_w),
      .f_locked_o         (pmp_raw_x_w),
      .f2_req_addr_i      (64'd0),
      .f2_req_bytes_i     (4'd4),
      .f2_allow_o         (unused_pmp_f2_l0_w),
      .l0_req_addr_i      (64'd0),
      .l0_req_bytes_i     (4'd4),
      .l0_req_priv_i      (2'd0),
      .l0_allow_o         (unused_pmp_l0_w),
      .sc_req_addr0_i     (64'd0),
      .sc_req_bytes0_i    (4'd4),
      .sc_req_priv0_i     (2'd0),
      .sc_req_addr1_i     (64'd0),
      .sc_req_bytes1_i    (4'd4),
      .sc_req_priv1_i     (2'd0),
      .sc_allow0_o        (pmp_raw_r_w),
      .sc_allow1_o        (pmp_raw_w_w),
      .o_query_ctr        (pmp_query_ctr),
      .o_deny_ctr         (pmp_deny_ctr),
      .o_locked_ctr       (pmp_locked_ctr),
      .o_fetch_deny_ctr   (pmp_fetch_deny_ctr),
      .o_entry_cfg_o      (o_pmp_cfg),
      .o_entry_addr_o     (o_pmp_addr),
      .shared_mode_i      (1'b1),
      .pg16k_en_i         (pg16k_pmp_eff_c),
      .fill_sup_lvl_i     (pmp_mux_sup_lvl_c),
      .cnt_data_matched_i (pmp_cnt_data_matched_c),
      .cnt_data_deny_i    (pmp_cnt_data_deny_c),
      .cnt_data_locked_i  (pmp_cnt_data_locked_c),
      .cnt_fetch_deny_i   (pmp_cnt_fetch_deny_c),
      .mseccfg_i          (csr_mseccfg[2:0])
  );


  /* verilator lint_on PINCONNECTEMPTY */
  /* verilator lint_on UNUSEDPARAM */
endmodule : mosaic_core_mmu_pmp_subsys

`default_nettype wire
